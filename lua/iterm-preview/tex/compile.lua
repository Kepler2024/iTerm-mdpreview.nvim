local project = require("iterm-preview.tex.project")

local M = {}

local ENGINE_FLAG = {
  pdflatex = "-pdf",
  xelatex = "-xelatex",
  lualatex = "-lualatex",
}

local FATAL = "==> Fatal error occurred"
local MAX_MIRROR_DEPTH = 4
local MAX_WALK_DIRS = 2000
local BUNDLE_SUFFIXES = {
  ".app",
  ".bundle",
  ".framework",
  ".photoslibrary",
  ".xcodeproj",
  ".xcworkspace",
}

local function read_all(path)
  local fd = io.open(path, "r")
  if not fd then return nil end
  local text = fd:read("*a")
  fd:close()
  return text
end

local function is_warning(msg)
  if msg:find("LaTeX Warning", 1, true) then return true end
  if msg:find("Package", 1, true) and msg:find("Warning", 1, true) then return true end
  if msg:find("Class", 1, true) and msg:find("Warning", 1, true) then return true end
  return false
end

local function resolve_log_file(file, root_dir)
  local path = file
  if path:sub(1, 1) ~= "/" then path = root_dir .. "/" .. path end
  path = project.normalize(path)
  if vim.fn.filereadable(path) == 1 then return path end
  return nil
end

function M.build_cmd(proj, tex_opts, first)
  tex_opts = tex_opts or {}
  local cmd = { "latexmk" }
  local flag = ENGINE_FLAG[proj.engine]
  if flag then cmd[#cmd + 1] = flag end
  cmd[#cmd + 1] = "-interaction=nonstopmode"
  cmd[#cmd + 1] = "-file-line-error"
  cmd[#cmd + 1] = "-synctex=1"
  cmd[#cmd + 1] = "-outdir=" .. proj.out_dir
  if first then cmd[#cmd + 1] = "-g" end
  for _, arg in ipairs(tex_opts.latexmk_args or {}) do
    cmd[#cmd + 1] = arg
  end
  cmd[#cmd + 1] = vim.fn.fnamemodify(proj.root, ":t")
  return cmd
end

local function skipped_dir(name)
  if name:sub(1, 1) == "." or name == "node_modules" or name == "Library" then return true end
  local lower = name:lower()
  for i = 1, #BUNDLE_SUFFIXES do
    local suffix = BUNDLE_SUFFIXES[i]
    if lower:sub(-#suffix) == suffix then return true end
  end
  return false
end

-- Network mounts often report "unknown". fs_stat is the type we can trust.
local function entry_kind(dir, name, typ)
  if typ ~= "unknown" then return typ end
  local stat = vim.uv.fs_stat(dir .. "/" .. name)
  if type(stat) ~= "table" then return nil end
  return stat.type
end

local function unwalkable(dir)
  if dir == "/" then return true end
  local home = vim.uv.os_homedir()
  if type(home) ~= "string" or home == "" then return false end
  return dir == project.normalize(home)
end

-- Relative directories under proj.dir that contain a .tex file, depth <= 4.
-- Empty when the root is $HOME or "/". The caller mkdirs them under out_dir.
local function collect_mirror(proj)
  local out_dir = project.normalize(proj.out_dir)
  local root = project.normalize(proj.dir)
  if unwalkable(root) then return {} end

  local function inside_out(path)
    return path == out_dir or path:sub(1, #out_dir + 1) == out_dir .. "/"
  end

  local function has_tex(dir)
    local handle = vim.uv.fs_scandir(dir)
    if not handle then return false end
    while true do
      local name, typ = vim.uv.fs_scandir_next(handle)
      if not name then return false end
      if entry_kind(dir, name, typ) == "file" and name:sub(-4) == ".tex" then return true end
    end
  end

  local rels = {}
  local seen = 0

  local function walk(abs, rel, depth)
    if seen >= MAX_WALK_DIRS then return end
    seen = seen + 1
    local handle = vim.uv.fs_scandir(abs)
    if not handle then return end
    while true do
      local name, typ = vim.uv.fs_scandir_next(handle)
      if not name then break end
      if entry_kind(abs, name, typ) == "directory" and not skipped_dir(name) then
        local child = project.normalize(abs .. "/" .. name)
        if not inside_out(child) then
          local child_rel = rel == "" and name or (rel .. "/" .. name)
          local child_depth = depth + 1
          if child_depth <= MAX_MIRROR_DEPTH and has_tex(child) then rels[#rels + 1] = child_rel end
          if child_depth < MAX_MIRROR_DEPTH then walk(child, child_rel, child_depth) end
        end
      end
    end
  end

  walk(root, "", 0)
  return rels
end

-- `mirror` is the list from the compiler's first run. Passing it skips the walk.
function M.prepare_dirs(proj, mirror)
  local out_dir = project.normalize(proj.out_dir)
  vim.fn.mkdir(out_dir, "p")
  vim.fn.mkdir(project.normalize(proj.view_dir), "p")
  local rels = mirror or collect_mirror(proj)
  for i = 1, #rels do
    vim.fn.mkdir(out_dir .. "/" .. rels[i], "p")
  end
  return rels
end

-- latexmk: "I can't write on file `chapters/a.aux'." Directory part, any depth.
local function aux_outdir_rels(text)
  local rels = {}
  local seen = {}
  for line in (text or ""):gmatch("[^\r\n]+") do
    local path = line:match("I can't write on file `([^`]+)'")
    if
      path
      and path:sub(-4) == ".aux"
      and path:sub(1, 1) ~= "/"
      and not path:find("%.%.", 1, true)
    then
      local dir = path:match("^(.*)/[^/]+$")
      if dir and dir ~= "" and not seen[dir] then
        seen[dir] = true
        rels[#rels + 1] = dir
      end
    end
  end
  return rels
end

function M.parse_log(text, root_dir, root_file)
  local dir = project.normalize(root_dir)
  -- Bang-only errors name no file. The caller supplies the root file; do not search for one.
  local root = project.normalize(root_file)
  local items = {}
  local seen = {}
  local bangs = {}

  local function add(filename, lnum, msg)
    local key = filename .. "\0" .. lnum .. "\0" .. msg
    if seen[key] then return end
    seen[key] = true
    items[#items + 1] = { filename = filename, lnum = lnum, text = msg, type = "E" }
  end

  for line in (text or ""):gmatch("[^\n]+") do
    if line:sub(-1) == "\r" then line = line:sub(1, -2) end
    local file, lnum, msg = line:match("^(.-):(%d+): (.+)$")
    if file then
      if not msg:find(FATAL, 1, true) and not is_warning(msg) then
        local resolved = resolve_log_file(file, dir)
        if resolved then add(resolved, tonumber(lnum), msg) end
      end
    else
      local bang = line:match("^! (.+)$")
      if bang then bangs[#bangs + 1] = bang end
    end
  end

  if #items == 0 and #bangs > 0 then
    for _, msg in ipairs(bangs) do
      add(root, 1, msg)
    end
  end
  return items
end

-- Stage both files beside the snapshot, then rename them into place. A failed
-- copy removes only the temps, so the last good pair is left untouched.
function M.snapshot(proj)
  if vim.fn.filereadable(proj.pdf) ~= 1 then return false, "missing " .. proj.pdf end
  if vim.fn.filereadable(proj.synctex) ~= 1 then return false, "missing " .. proj.synctex end
  local pdf_tmp = proj.view_pdf .. ".tmp"
  local syn_tmp = proj.view_synctex .. ".tmp"
  local function cleanup()
    vim.fn.delete(pdf_tmp)
    vim.fn.delete(syn_tmp)
  end
  local ok_pdf, err_pdf = vim.uv.fs_copyfile(proj.pdf, pdf_tmp)
  if not ok_pdf then
    cleanup()
    return false, err_pdf or ("failed to copy " .. proj.pdf)
  end
  local ok_syn, err_syn = vim.uv.fs_copyfile(proj.synctex, syn_tmp)
  if not ok_syn then
    cleanup()
    return false, err_syn or ("failed to copy " .. proj.synctex)
  end
  local ok_pdf_rename, err_pdf_rename = vim.uv.fs_rename(pdf_tmp, proj.view_pdf)
  if not ok_pdf_rename then
    cleanup()
    return false, err_pdf_rename or ("failed to replace " .. proj.view_pdf)
  end
  local ok_syn_rename, err_syn_rename = vim.uv.fs_rename(syn_tmp, proj.view_synctex)
  if not ok_syn_rename then
    cleanup()
    return false, err_syn_rename or ("failed to replace " .. proj.view_synctex)
  end
  return true
end

local Compiler = {}
Compiler.__index = Compiler

local function log_path(proj) return proj.out_dir .. "/" .. proj.jobname .. ".log" end

function Compiler:_result(code)
  local proj = self.proj
  if code == 0 then
    local ok, err = M.snapshot(proj)
    if ok then return { ok = true, errors = {}, code = 0 } end
    return {
      ok = false,
      code = 0,
      errors = {
        {
          filename = proj.root,
          lnum = 1,
          text = err or "snapshot failed",
          type = "E",
        },
      },
    }
  end

  local path = log_path(proj)
  local errors = M.parse_log(read_all(path) or "", proj.dir, proj.root)
  if #errors == 0 then
    errors = {
      {
        filename = proj.root,
        lnum = 1,
        text = "latexmk exited " .. tostring(code) .. "; see " .. path,
        type = "E",
      },
    }
  end
  return { ok = false, errors = errors, code = code }
end

function Compiler:_fail_start(on_done, gen, err)
  self._handle = nil
  self._busy = false
  local queued = self._queue
  self._queue = {}
  local result = {
    ok = false,
    code = -1,
    errors = {
      {
        filename = self.proj.root,
        lnum = 1,
        text = "cannot start latexmk: " .. tostring(err),
        type = "E",
      },
    },
  }
  vim.schedule(function()
    if gen ~= self._gen then return end
    on_done(result)
    for _, cb in ipairs(queued) do
      cb(result)
    end
  end)
end

function Compiler:_start(on_done)
  self._busy = true
  local gen = self._gen
  if self._mirror == nil then
    local ok_prep, rels = pcall(M.prepare_dirs, self.proj)
    if not ok_prep then return self:_fail_start(on_done, gen, rels) end
    if gen ~= self._gen then return end
    self._mirror = rels
  else
    local ok_prep, prep_err = pcall(M.prepare_dirs, self.proj, self._mirror)
    if not ok_prep then return self:_fail_start(on_done, gen, prep_err) end
    if gen ~= self._gen then return end
  end

  local first = self._first
  self._first = false
  local cmd = M.build_cmd(self.proj, self.tex_opts, first)
  -- detach: latexmk becomes a process-group leader. Cancel signals the group
  -- so pdflatex/xelatex/lualatex dies with it instead of being reparented.
  local opts = { cwd = self.proj.dir, text = true, detach = true }
  local exited = false
  local handle
  local function on_exit(out)
    exited = true
    if self._handle == handle then self._handle = nil end
    if gen ~= self._gen then return end
    local function finish()
      if gen ~= self._gen then return end
      self:_finish(out, on_done)
    end
    if vim.in_fast_event() then
      vim.schedule(finish)
    else
      finish()
    end
  end
  local ok_run, run_err = pcall(function() handle = self._runner(cmd, opts, on_exit) end)
  if not ok_run then
    self._first = first
    return self:_fail_start(on_done, gen, run_err)
  end
  if not exited then self._handle = handle end
end

function Compiler:_finish(out, on_done)
  local gen = self._gen
  local code = 1
  if out and out.code ~= nil then code = out.code end
  if code ~= 0 and not self._aux_retried then
    local rels = aux_outdir_rels(read_all(log_path(self.proj)) or "")
    if #rels > 0 then
      self._aux_retried = true
      local out_dir = project.normalize(self.proj.out_dir)
      for i = 1, #rels do
        vim.fn.mkdir(out_dir .. "/" .. rels[i], "p")
      end
      if gen ~= self._gen then return end
      -- One forced rebuild so the new directory is used. Do not report yet.
      self._first = true
      self:_start(on_done)
      return
    end
  end
  local result = self:_result(code)
  local queued = self._queue
  self._queue = {}
  if #queued > 0 then
    self:_start(function(rerun)
      if gen ~= self._gen then return end
      for _, cb in ipairs(queued) do
        cb(rerun)
      end
    end)
  else
    self._busy = false
  end
  vim.schedule(function()
    if gen ~= self._gen then return end
    on_done(result)
  end)
end

function Compiler:run(on_done)
  if self._busy then
    self._queue[#self._queue + 1] = on_done
    return
  end
  self:_start(on_done)
end

function Compiler:busy() return self._busy end

function Compiler:cancel()
  self._gen = self._gen + 1
  self._queue = {}
  local handle = self._handle
  self._handle = nil
  self._busy = false
  local pid = handle and handle.pid
  if type(pid) == "number" and pid > 0 then
    -- Negative pid is the process group. The engine is in latexmk's group.
    pcall(vim.uv.kill, -pid, 15)
    return
  end
  if handle then pcall(handle.kill, handle, 15) end
end

function M.new(proj, tex_opts, runner)
  local self = setmetatable({
    proj = proj,
    tex_opts = tex_opts or {},
    _first = true,
    _busy = false,
    _gen = 0,
    _handle = nil,
    _queue = {},
  }, Compiler)
  self._runner = runner
    or function(cmd, run_opts, on_exit) return vim.system(cmd, run_opts, on_exit) end
  return self
end

return M
