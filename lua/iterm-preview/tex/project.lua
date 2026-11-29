local M = {}

local SUBFILE_ERR = "this looks like a subfile; add `% !TEX root = main.tex`"
local SAVE_ERR = "save the buffer before previewing"
local ENGINES = { pdflatex = true, xelatex = true, lualatex = true }
local XELATEX_PKGS = { fontspec = true, xeCJK = true, ctex = true }
local CTEX_CLASSES = {
  ctexart = true,
  ctexrep = true,
  ctexbook = true,
  ctexbeamer = true,
}

-- Collapse "." / ".." and repeated slashes before ":p". fnamemodify(":p") leaves
-- those segments in missing paths, and resolving ".." itself rewrites /var to
-- /private/var on macOS, so a magic root would not match the path on disk.
local function collapse(path)
  local absolute = path:sub(1, 1) == "/"
  local parts = {}
  for part in path:gmatch("[^/]+") do
    if part ~= "." then
      if part == ".." then
        if #parts > 0 and parts[#parts] ~= ".." then
          parts[#parts] = nil
        elseif not absolute then
          parts[#parts + 1] = ".."
        end
      else
        parts[#parts + 1] = part
      end
    end
  end
  local joined = table.concat(parts, "/")
  if absolute then return "/" .. joined end
  if joined == "" then return "." end
  return joined
end

function M.normalize(path)
  local abs = vim.fn.fnamemodify(collapse(path), ":p")
  if abs ~= "/" then abs = abs:gsub("/+$", "") end
  return abs
end

local function read_lines(path)
  local fd = io.open(path, "r")
  if not fd then return nil end
  local lines = {}
  for line in fd:lines() do
    lines[#lines + 1] = line
  end
  fd:close()
  return lines
end

-- Drop an unescaped "%" and the rest of the line. A "%" preceded by an odd
-- number of backslashes is kept (\%); an even run (\\%) is an escaped
-- backslash plus a real comment. Magic comments are read from the raw line.
local function strip_comment(line)
  local i = 1
  while i <= #line do
    local pct = line:find("%", i, true)
    if not pct then return line end
    local slashes = 0
    local j = pct - 1
    while j > 0 and line:sub(j, j) == "\\" do
      slashes = slashes + 1
      j = j - 1
    end
    if slashes % 2 == 0 then return line:sub(1, pct - 1) end
    i = pct + 1
  end
  return line
end

local function has_documentclass(lines)
  for _, line in ipairs(lines) do
    if strip_comment(line):find("\\documentclass", 1, true) then return true end
  end
  return false
end

local function magic_root(lines)
  local limit = math.min(20, #lines)
  for i = 1, limit do
    local rel = lines[i]:match("%%%s*!T[Ee]X%s+root%s*=%s*(.-)%s*$")
    if rel and rel ~= "" then return rel end
  end
  return nil
end

local function magic_engine(lines)
  local limit = math.min(20, #lines)
  for i = 1, limit do
    local line = lines[i]
    local name = line:match("%%%s*!T[Ee]X%s+TS%-program%s*=%s*(%S+)")
      or line:match("%%%s*!T[Ee]X%s+program%s*=%s*(%S+)")
    if name and ENGINES[string.lower(name)] then return string.lower(name) end
  end
  return nil
end

local function list_has_xelatex(list)
  for pkg in list:gmatch("[^,%s]+") do
    if XELATEX_PKGS[pkg] then return true end
  end
  return false
end

local function command_loads_xelatex(text, command)
  local needle = "\\" .. command
  local i = 1
  while true do
    local _, finish = text:find(needle, i, true)
    if not finish then return false end
    local rest = text:sub(finish + 1)
    local list = rest:match("^%s*%b[]%s*{([^}]*)}") or rest:match("^%s*{([^}]*)}")
    if list and list_has_xelatex(list) then return true end
    i = finish + 1
  end
end

local function documentclass_is_ctex(text)
  local needle = "\\documentclass"
  local i = 1
  while true do
    local _, finish = text:find(needle, i, true)
    if not finish then return false end
    local rest = text:sub(finish + 1)
    local name = rest:match("^%s*%b[]%s*{([^}]*)}") or rest:match("^%s*{([^}]*)}")
    if name then
      name = name:match("^%s*([^,%s]+)")
      if name and CTEX_CLASSES[name] then return true end
    end
    i = finish + 1
  end
end

local function preamble_text(lines)
  local chunks = {}
  for _, line in ipairs(lines) do
    local code = strip_comment(line)
    local stop = code:find("\\begin%s*{document}")
    if stop then
      chunks[#chunks + 1] = code:sub(1, stop - 1)
      break
    end
    chunks[#chunks + 1] = code
  end
  return table.concat(chunks, "\n")
end

local function preamble_wants_xelatex(lines)
  local text = preamble_text(lines)
  return command_loads_xelatex(text, "usepackage")
    or command_loads_xelatex(text, "RequirePackage")
    or documentclass_is_ctex(text)
end

local function has_latexmkrc(root)
  local dir = vim.fn.fnamemodify(root, ":h")
  return vim.fn.filereadable(dir .. "/.latexmkrc") == 1
    or vim.fn.filereadable(dir .. "/latexmkrc") == 1
end

function M.find_root(file)
  if type(file) ~= "string" or file == "" then return nil, SAVE_ERR end
  local abs = M.normalize(file)
  local lines = read_lines(abs)
  if not lines then return nil, "cannot read " .. abs end
  local rel = magic_root(lines)
  local root = abs
  if rel then
    local joined = rel
    if rel:sub(1, 1) ~= "/" then
      local dir = abs:match("^(.*)/") or ""
      joined = (dir ~= "" and (dir .. "/") or "") .. rel
    end
    root = M.normalize(joined)
    lines = read_lines(root)
    if not lines then
      local base = root:match("([^/]+)$") or ""
      if not base:find(".", 1, true) then
        local alt = root .. ".tex"
        lines = read_lines(alt)
        if lines then root = alt end
      end
    end
    if not lines then
      return nil, string.format("TeX root %s not found (from %% !TEX root in %s)", root, abs)
    end
  end
  if not has_documentclass(lines) then return nil, SUBFILE_ERR end
  return root
end

function M.detect_engine(root, configured)
  if configured ~= nil and configured ~= "auto" then return configured end
  local lines = read_lines(root) or {}
  local magic = magic_engine(lines)
  if magic then return magic end
  if has_latexmkrc(root) then return "rc" end
  if preamble_wants_xelatex(lines) then return "xelatex" end
  return "pdflatex"
end

function M.resolve(file, tex_opts)
  if type(file) ~= "string" or file == "" then return nil, SAVE_ERR end
  tex_opts = tex_opts or {}
  local root, err = M.find_root(file)
  if not root then return nil, err end
  local dir = M.normalize(vim.fn.fnamemodify(root, ":h"))
  local jobname = vim.fn.fnamemodify(root, ":t:r")
  local engine = M.detect_engine(root, tex_opts.engine or "auto")
  local out_dir
  if type(tex_opts.out_dir) == "string" and tex_opts.out_dir ~= "" then
    out_dir = M.normalize(tex_opts.out_dir)
  else
    local hash = vim.fn.sha256(root):sub(1, 12)
    out_dir = M.normalize(vim.fn.stdpath("cache") .. "/iterm-preview/tex/" .. hash)
  end
  local pdf = out_dir .. "/" .. jobname .. ".pdf"
  local synctex = out_dir .. "/" .. jobname .. ".synctex.gz"
  local view_dir = out_dir .. "/view"
  return {
    root = root,
    dir = dir,
    jobname = jobname,
    engine = engine,
    out_dir = out_dir,
    pdf = pdf,
    synctex = synctex,
    view_dir = view_dir,
    view_pdf = view_dir .. "/" .. jobname .. ".pdf",
    view_synctex = view_dir .. "/" .. jobname .. ".synctex.gz",
  }
end

function M.contains(proj, path)
  local norm = M.normalize(path)
  local prefix = proj.dir .. "/"
  return norm:sub(1, #prefix) == prefix
end

return M
