local project = require("iterm-preview.tex.project")

local CURL = "/usr/bin/curl"
local MAIN = table.concat({
  "\\documentclass{article}",
  "\\begin{document}",
  "First page of the draft.",
  "\\clearpage",
  "\\include{chapters/a}",
  "\\end{document}",
  "",
}, "\n")
local CHAPTER = table.concat({
  "Alpha line one.",
  "Beta line two.",
  "Gamma line three.",
  "",
}, "\n")
-- Long enough that latexmk is still running when the stop test sees it.
local SLOW = table.concat({
  "\\documentclass{article}",
  "\\usepackage{lipsum}",
  "\\begin{document}",
  "\\lipsum[1-150]",
  "\\lipsum[1-150]",
  "\\lipsum[1-150]",
  "\\end{document}",
  "",
}, "\n")

local parents = {}
local jobs = {}
local tex
local compile
local log
local saved_log_error
local saved_new
local instances
local saved_session_env

local function write_file(path, contents)
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  local fd = assert(io.open(path, "w"))
  fd:write(contents)
  fd:close()
end

local function read_file(path)
  local fd = io.open(path, "rb")
  if not fd then return "" end
  local data = fd:read("*a")
  fd:close()
  return data or ""
end

local function make_parent()
  local parent = vim.fn.tempname()
  vim.fn.delete(parent, "rf")
  vim.fn.mkdir(parent, "p")
  parents[#parents + 1] = parent
  return parent
end

local function track(job)
  jobs[#jobs + 1] = job
  return job
end

local function run(cmd, timeout)
  local job = track(vim.system(cmd, { text = true }))
  local result = job:wait(timeout or 15000)
  if not result then
    pcall(function() job:kill(9) end)
    pcall(function() job:wait(2000) end)
    error("timed out: " .. table.concat(cmd, " "))
  end
  return result
end

local function http(method, url, opts)
  opts = opts or {}
  local stamp = tostring(vim.uv.hrtime())
  local parent = parents[#parents]
  local hdr = parent .. "/hdr-" .. stamp
  local body_path = parent .. "/body-" .. stamp
  local cmd = {
    CURL,
    "-sS",
    "--max-time",
    tostring(opts.max_time or 5),
    "-D",
    hdr,
    "-o",
    body_path,
    "-w",
    "%{http_code}",
  }
  if method ~= "GET" then
    cmd[#cmd + 1] = "-X"
    cmd[#cmd + 1] = method
  end
  if opts.body ~= nil then
    cmd[#cmd + 1] = "-H"
    cmd[#cmd + 1] = "Content-Type: application/json"
    cmd[#cmd + 1] = "--data-binary"
    cmd[#cmd + 1] = opts.body
  end
  cmd[#cmd + 1] = url
  local result = run(cmd, (opts.max_time or 5) * 1000 + 3000)
  return {
    status = result.stdout or "",
    body = read_file(body_path),
    headers = read_file(hdr),
    stderr = result.stderr or "",
  }
end

local function has_tool(name) return vim.fn.executable(name) == 1 end

-- plenary pending() only prints. Registering with `it` and then calling
-- pending() lets the body keep running. Skip the body entirely when TeX is absent.
local HAS_TEX = has_tool("latexmk") and has_tool("synctex")
local register = HAS_TEX and it or pending

-- Wide ps so a long `-outdir=` is not truncated. This sandbox returns EPERM
-- for ps; pgrep -f still matches the full command line.
local function ps_lines()
  local ok, lines = pcall(vim.fn.systemlist, { "ps", "-axww", "-o", "pid=,command=" })
  if ok and type(lines) == "table" and vim.v.shell_error == 0 then return lines end
  return nil
end

local function pgrep_fixed(text) return (text:gsub("([%^%$%(%)%%%.%[%]%*%+%-%?%{%}%|%\\])", "\\%1")) end

local function commands_containing(marker)
  local lines = ps_lines()
  if lines then
    local hits = {}
    for _, line in ipairs(lines) do
      local command = line:match("^%s*%d+%s+(.*)$") or line
      if command:find(marker, 1, true) then hits[#hits + 1] = line end
    end
    return hits
  end
  local hits = vim.fn.systemlist({ "pgrep", "-lf", pgrep_fixed(marker) })
  local code = vim.v.shell_error
  if code == 0 or code == 1 then return hits end
  error("ps failed and pgrep failed: " .. tostring(code))
end

local function opts_for(out_dir)
  return {
    iterm_app = "iTerm",
    tex = {
      enabled = true,
      filetypes = { "tex" },
      engine = "pdflatex",
      latexmk_args = {},
      out_dir = out_dir,
      port = 0,
      forward_sync = true,
      inverse_sync = true,
    },
  }
end

local function load_real_tex()
  package.loaded["iterm-preview.tex.compile"] = nil
  package.loaded["iterm-preview.tex.server"] = nil
  package.loaded["iterm-preview.tex.synctex"] = nil
  package.loaded["iterm-preview.tex"] = nil
  compile = require("iterm-preview.tex.compile")
  assert.is_function(compile.build_cmd)
  assert.is_function(compile.parse_log)
  tex = require("iterm-preview.tex")
  log = require("iterm-preview.log")
  instances = {}
  saved_new = compile.new
  compile.new = function(...)
    local compiler = saved_new(...)
    instances[#instances + 1] = compiler
    return compiler
  end
end

describe("tex e2e", function()
  before_each(function()
    vim.o.swapfile = false
    vim.o.hidden = true
    vim.o.confirm = false
    saved_session_env = vim.env.ITERM_SESSION_ID
    vim.env.ITERM_SESSION_ID = nil
    load_real_tex()
    saved_log_error = log.error
  end)

  after_each(function()
    if tex and tex.stop then pcall(tex.stop) end
    if compile and saved_new then compile.new = saved_new end
    if log and saved_log_error then log.error = saved_log_error end
    vim.env.ITERM_SESSION_ID = saved_session_env
    for _, job in ipairs(jobs) do
      pcall(function() job:kill(9) end)
      pcall(function() job:wait(2000) end)
    end
    jobs = {}
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
      if vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_buf_get_name(buf) ~= "" then
        pcall(vim.api.nvim_buf_delete, buf, { force = true })
      end
    end
    local leftovers = {}
    vim.wait(2000, function()
      leftovers = {}
      for _, parent in ipairs(parents) do
        for _, line in ipairs(commands_containing(parent)) do
          leftovers[#leftovers + 1] = line
        end
      end
      return #leftovers == 0
    end)
    if #leftovers > 0 then
      for _, line in ipairs(leftovers) do
        local pid = tonumber(line:match("^%s*(%d+)"))
        if pid and pid ~= vim.uv.os_getpid() then
          pcall(vim.uv.kill, -pid, 9)
          pcall(vim.uv.kill, pid, 9)
        end
      end
      error("orphaned TeX processes after the test:\n" .. table.concat(leftovers, "\n"))
    end
    for _, parent in ipairs(parents) do
      vim.fn.delete(parent, "rf")
    end
    parents = {}
    vim.wait(50, function() return false end)
  end)

  register("compiles a spaced project, serves the snapshot, and syncs both ways", function()
    local parent = make_parent()
    local dir = parent .. "/论文 草稿"
    local out = project.normalize(parent .. "/out dir")
    write_file(dir .. "/main.tex", MAIN)
    write_file(dir .. "/chapters/a.tex", CHAPTER)
    vim.cmd("edit " .. vim.fn.fnameescape(dir .. "/main.tex"))
    vim.bo.filetype = "tex"
    local buf = vim.api.nvim_get_current_buf()
    local url
    local function open_url(got, backend)
      url = got
      assert.are.equal("tex", backend)
      return true
    end
    assert.is_true(tex.start(buf, opts_for(out), open_url))
    assert.is_not_nil(url:match("^http://127%.0%.0%.1:%d+/%x+/$"))
    local proj = assert(project.resolve(dir .. "/main.tex", { engine = "pdflatex", out_dir = out }))
    local compiled = vim.wait(
      60000,
      function() return vim.fn.filereadable(proj.view_pdf) == 1 and not instances[#instances]:busy() end
    )
    if not compiled then
      error(
        "compile did not snapshot\n" .. read_file(proj.out_dir .. "/" .. proj.jobname .. ".log")
      )
    end
    assert.are.equal(1, vim.fn.filereadable(proj.view_synctex))
    local res = http("GET", url .. "pdf")
    assert.are.equal("200", res.status, res.stderr .. res.headers)
    assert.are.equal(vim.fn.sha256(read_file(proj.view_pdf)), vim.fn.sha256(res.body))

    local sink = {}
    track(vim.system({ CURL, "-N", "-sS", "--max-time", "8", url .. "events" }, {
      text = true,
      stdout = function(_, data)
        if data then sink[#sink + 1] = data end
      end,
    }))
    assert.is_true(
      vim.wait(3000, function() return table.concat(sink):find("event: hello", 1, true) ~= nil end)
    )
    local mark = #table.concat(sink)

    vim.cmd("edit " .. vim.fn.fnameescape(dir .. "/chapters/a.tex"))
    vim.api.nvim_win_set_cursor(0, { 3, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = vim.api.nvim_get_current_buf() })
    local synced = vim.wait(
      8000,
      function() return table.concat(sink):find("event: sync", mark + 1, true) ~= nil end
    )
    assert.is_true(synced, "no forward sync event:\n" .. table.concat(sink):sub(mark + 1))
    local payload = table.concat(sink):sub(mark + 1):match("event: sync\ndata: ([^\r\n]+)")
    assert.is_truthy(payload, "sync event had no data:\n" .. table.concat(sink):sub(mark + 1))
    local point = vim.json.decode(payload)
    assert.are.equal(2, point.page)

    vim.cmd("edit " .. vim.fn.fnameescape(dir .. "/main.tex"))
    vim.api.nvim_win_set_cursor(0, { 1, 0 })
    local posted = http(
      "POST",
      url .. "inverse",
      { body = vim.json.encode({ page = point.page, x = point.x, y = point.y }) }
    )
    assert.are.equal("204", posted.status, posted.stderr .. posted.headers)
    assert.is_true(
      vim.wait(
        8000,
        function() return vim.api.nvim_buf_get_name(0):find("chapters/a.tex", 1, true) ~= nil end
      ),
      "inverse did not open chapters/a.tex; buffer is " .. vim.api.nvim_buf_get_name(0)
    )
  end)

  register("stop during compile leaves no process using out_dir and logs no error", function()
    local parent = make_parent()
    local dir = parent .. "/论文 草稿"
    local out = project.normalize(parent .. "/out dir")
    write_file(dir .. "/main.tex", SLOW)
    write_file(dir .. "/chapters/a.tex", CHAPTER)
    vim.cmd("edit " .. vim.fn.fnameescape(dir .. "/main.tex"))
    vim.bo.filetype = "tex"
    local buf = vim.api.nvim_get_current_buf()
    local errors = {}
    log.error = function(msg)
      errors[#errors + 1] = msg
      return saved_log_error(msg)
    end
    local ok = tex.start(buf, opts_for(out), function() return true end)
    assert.is_true(ok, table.concat(errors, "\n"))
    local compiler = instances[#instances]
    local seen = {}
    assert.is_true(
      vim.wait(10000, function()
        seen = commands_containing(out)
        return #seen > 0
      end),
      "no process using " .. out .. " within 10s"
    )
    tex.stop()
    local still = {}
    assert.is_true(
      vim.wait(3000, function()
        still = commands_containing(out)
        return #still == 0
      end),
      "process still using " .. out .. ":\n" .. table.concat(still, "\n")
    )
    assert.is_true(vim.wait(5000, function() return compiler:busy() == false end))
    vim.wait(200, function() return false end)
    assert.are.same({}, errors)
  end)
end)
