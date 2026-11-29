local compile = require("iterm-preview.tex.compile")
local project = require("iterm-preview.tex.project")
local server = require("iterm-preview.tex.server")
local synctex = require("iterm-preview.tex.synctex")
local iterm = require("iterm-preview.iterm")
local log = require("iterm-preview.log")

local M = {}

local GROUP = "ItermPreviewTex"
local QF_TITLE = "iterm-preview: latexmk"
local FORWARD_MS = 150
local WRITE_PATTERNS = { "*.tex", "*.bib", "*.sty", "*.cls" }

local session

local begin_compile
local on_inverse

-- Absolute at load time, so a later :cd does not move the viewer files.
local PLUGIN_ROOT = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h:h:h")

local function plugin_root() return PLUGIN_ROOT end

local function random_token()
  local fd, err = io.open("/dev/urandom", "rb")
  if not fd then error("cannot read /dev/urandom: " .. tostring(err)) end
  local bytes = fd:read(16)
  fd:close()
  if type(bytes) ~= "string" or #bytes ~= 16 then error("short read from /dev/urandom") end
  local parts = {}
  for i = 1, 16 do
    parts[i] = string.format("%02x", bytes:byte(i))
  end
  return table.concat(parts)
end

-- Match by path, not filetype. Neovim reports `plaintex` for a chapter whose
-- early lines are a magic root comment and a \section, and that buffer must
-- still keep the preview alive.
local function buffer_in_project(s, buf)
  if not vim.api.nvim_buf_is_valid(buf) or not vim.api.nvim_buf_is_loaded(buf) then return false end
  local name = vim.api.nvim_buf_get_name(buf)
  if name == "" or not project.contains(s.proj, name) then return false end
  return project.normalize(name):sub(-4) == ".tex"
end

local function origin_win(buf)
  if vim.api.nvim_get_current_buf() == buf then return vim.api.nvim_get_current_win() end
  local tab = vim.api.nvim_get_current_tabpage()
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    if vim.api.nvim_win_get_buf(win) == buf then return win end
  end
  return vim.api.nvim_get_current_win()
end

local function qf_live(id)
  if type(id) ~= "number" or id <= 0 then return false end
  local info = vim.fn.getqflist({ id = id, nr = 0 })
  return info.id == id and (info.nr or 0) > 0
end

-- Own quickfix list, addressed by id. Replacing the current list would wipe
-- whatever the user was looking at. Updating by id does not select the list,
-- so :copen would still show the user's list. Select ours only from the
-- failure path. Success must leave the current list where it is.
local function select_qf(s)
  local nr = vim.fn.getqflist({ id = s.qf_id, nr = 0 }).nr
  if type(nr) == "number" and nr > 0 then vim.cmd("silent " .. nr .. "chistory") end
end

local function set_qf(s, errors)
  local what = { title = QF_TITLE, items = errors or {} }
  if qf_live(s.qf_id) then
    what.id = s.qf_id
    vim.fn.setqflist({}, "r", what)
    select_qf(s)
    return
  end
  vim.fn.setqflist({}, " ", what)
  s.qf_id = vim.fn.getqflist({ id = 0 }).id
  select_qf(s)
end

local function clear_qf(s)
  if not qf_live(s.qf_id) then return end
  vim.fn.setqflist({}, "r", { id = s.qf_id, title = QF_TITLE, items = {} })
end

local function broadcast_sync(s, pos)
  if session ~= s or type(pos) ~= "table" or not s.server then return end
  s.server:broadcast("sync", { page = pos.page, x = pos.x, y = pos.y })
end

local function sync_current(s)
  if session ~= s or not s.tex.forward_sync then return end
  if s.version < 1 or s.compiler:busy() then return end
  local file = vim.api.nvim_buf_get_name(0)
  if file == "" or not project.contains(s.proj, file) then return end
  local cursor = vim.api.nvim_win_get_cursor(0)
  s.last_line = cursor[1]
  synctex.forward(
    s.proj.view_pdf,
    project.normalize(file),
    cursor[1],
    cursor[2] + 1,
    function(pos) broadcast_sync(s, pos) end
  )
end

local function fire_forward(s)
  if session ~= s or not s.tex.forward_sync then return end
  if s.version < 1 or s.compiler:busy() then return end
  local file, line, col = s.pending_file, s.pending_line, s.pending_col
  if type(file) ~= "string" or type(line) ~= "number" then return end
  if line == s.last_line or not project.contains(s.proj, file) then return end
  s.last_line = line
  synctex.forward(
    s.proj.view_pdf,
    project.normalize(file),
    line,
    (col or 0) + 1,
    function(pos) broadcast_sync(s, pos) end
  )
end

local function arm_forward(s)
  if session ~= s or not s.tex.forward_sync then return end
  if s.version < 1 or s.compiler:busy() then return end
  local file = vim.api.nvim_buf_get_name(0)
  if file == "" or not project.contains(s.proj, file) then return end
  local cursor = vim.api.nvim_win_get_cursor(0)
  if cursor[1] == s.last_line then return end
  s.pending_file = file
  s.pending_line = cursor[1]
  s.pending_col = cursor[2]
  if not s.timer or s.timer:is_closing() then s.timer = vim.uv.new_timer() end
  s.timer:stop()
  s.timer:start(FORWARD_MS, 0, function()
    vim.schedule(function()
      if session ~= s then return end
      fire_forward(s)
    end)
  end)
end

local function on_result(s, result)
  if session ~= s or type(result) ~= "table" then return end
  if result.ok then
    s.version = s.version + 1
    s.pdf_path = s.proj.view_pdf
    s.status = "ok"
    s.message = nil
    s.server:broadcast("reload", { version = s.version })
    clear_qf(s)
    s.server:broadcast("status", { status = "ok" })
    sync_current(s)
    return
  end
  local errors = result.errors or {}
  local message = (errors[1] and errors[1].text) or "compile failed"
  s.status = "error"
  s.message = message
  set_qf(s, errors)
  local nerr = #errors
  log.warn(string.format("%d %s — :copen", nerr, nerr == 1 and "error" or "errors"))
  s.server:broadcast("status", { status = "error", message = message })
end

begin_compile = function(s)
  if session ~= s then return end
  s.status = "compiling"
  s.message = nil
  if s.server then s.server:broadcast("status", { status = "compiling" }) end
  s.compiler:run(function(result)
    if session ~= s then return end
    on_result(s, result)
  end)
end

local function find_win(file)
  local norm = project.normalize(file)
  local tab = vim.api.nvim_get_current_tabpage()
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    local name = vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(win))
    if name ~= "" and project.normalize(name) == norm then return win end
  end
  return nil
end

local function window_for_origin(s)
  if s.origin_win and vim.api.nvim_win_is_valid(s.origin_win) then return s.origin_win end
  local tab = vim.api.nvim_get_current_tabpage()
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == s.buf then return win end
  end
  return vim.api.nvim_get_current_win()
end

local function find_buf(file)
  local norm = project.normalize(file)
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(buf) then
      local name = vim.api.nvim_buf_get_name(buf)
      if name ~= "" and project.normalize(name) == norm then return buf end
    end
  end
  return nil
end

local function show_hit(s, file)
  local win = find_win(file)
  if win then
    vim.api.nvim_set_current_win(win)
    return true
  end
  vim.api.nvim_set_current_win(window_for_origin(s))
  local existing = find_buf(file)
  if existing then
    local ok, err = pcall(vim.api.nvim_win_set_buf, 0, existing)
    if not ok then return false, err end
    return true
  end
  local ok, err = pcall(vim.cmd, "edit " .. vim.fn.fnameescape(file))
  if not ok then return false, err end
  return true
end

local function place_cursor(hit)
  local count = vim.api.nvim_buf_line_count(0)
  local line = hit.line or 1
  if line < 1 then line = 1 end
  if line > count then line = count end
  local text = vim.api.nvim_buf_get_lines(0, line - 1, line, false)[1] or ""
  local col = hit.col or 0
  if col < 0 then col = 0 end
  if col > #text then col = #text end
  vim.api.nvim_win_set_cursor(0, { line, col })
  vim.cmd("normal! zz")
end

local function focus_after_jump(s)
  local uuid = iterm.current_session_uuid()
  if uuid then iterm.focus_session(uuid, s.opts) end
end

local function jump_to(s, hit)
  local ok, err = pcall(function()
    local shown, show_err = show_hit(s, hit.file)
    if not shown then error(show_err or "edit failed", 0) end
    place_cursor(hit)
  end)
  if not ok then
    local detail = tostring(err):gsub("[%c]+", " ")
    log.warn("could not open " .. hit.file .. ": " .. detail)
  end
  focus_after_jump(s)
end

on_inverse = function(s, page, x, y)
  if session ~= s or not s.tex.inverse_sync or s.version < 1 then return end
  synctex.inverse(s.proj.view_pdf, page, x, y, function(hit)
    if session ~= s or type(hit) ~= "table" or type(hit.file) ~= "string" then return end
    jump_to(s, hit)
  end)
end

-- BufWritePost <afile> can stay on the unresolved /var path while the buffer
-- name and proj.dir are the /private/var realpath. contains() does not
-- resolve symlinks, so either spelling counts as the project file.
local function write_in_project(s, args)
  local names = {}
  if type(args.buf) == "number" and vim.api.nvim_buf_is_valid(args.buf) then
    local name = vim.api.nvim_buf_get_name(args.buf)
    if name ~= "" then names[#names + 1] = name end
  end
  if type(args.file) == "string" and args.file ~= "" then names[#names + 1] = args.file end
  for _, path in ipairs(names) do
    if project.contains(s.proj, path) then return true end
  end
  return false
end

local function register_autocmds(s)
  local group = vim.api.nvim_create_augroup(GROUP, { clear = true })
  vim.api.nvim_create_autocmd("BufWritePost", {
    group = group,
    pattern = WRITE_PATTERNS,
    callback = function(args)
      if session ~= s then return end
      if not write_in_project(s, args) then return end
      begin_compile(s)
    end,
  })
  vim.api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI" }, {
    group = group,
    callback = function()
      if session ~= s then return end
      arm_forward(s)
    end,
  })
  -- Detached latexmk is not killed when Neovim exits. Stop signals its group.
  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = group,
    callback = function() M.stop() end,
  })
end

local function close_timer(s)
  local timer = s.timer
  s.timer = nil
  if timer and not timer:is_closing() then
    timer:stop()
    timer:close()
  end
end

function M.is_active() return session ~= nil end

function M.info()
  local s = session
  if not s then return nil end
  return {
    root = s.proj.root,
    engine = s.proj.engine,
    out_dir = s.proj.out_dir,
    url = s.url,
  }
end

function M.should_close(wiped_buf)
  local s = session
  if not s then return false end
  -- Wiping an unrelated buffer must not close the preview, even when no
  -- project buffer is loaded.
  if not buffer_in_project(s, wiped_buf) then return false end
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if buf ~= wiped_buf and buffer_in_project(s, buf) then return false end
  end
  return true
end

local function release(s)
  if not s then return end
  if s.compiler then s.compiler:cancel() end
  if s.server then
    pcall(function() s.server:broadcast("bye", {}) end)
    pcall(function() s.server:stop() end)
  end
  close_timer(s)
end

function M.stop()
  local s = session
  session = nil
  if not s then
    pcall(vim.api.nvim_del_augroup_by_name, GROUP)
    return
  end
  release(s)
  pcall(vim.api.nvim_del_augroup_by_name, GROUP)
end

function M.start(buf, opts, open_url)
  opts = opts or {}
  if vim.fn.executable("latexmk") ~= 1 then
    log.error("latexmk not found on PATH — install MacTeX or see :checkhealth iterm-preview")
    return false
  end
  local tex_opts = opts.tex or {}
  local name = vim.api.nvim_buf_get_name(buf)
  local proj, err = project.resolve(name, tex_opts)
  if not proj then
    log.error(err or "could not resolve TeX project")
    return false
  end
  -- Port 0 can host the new listener before the old one is released, so a
  -- failed restart keeps the running preview. A fixed port cannot: the old
  -- socket is still bound, and listen fails with EADDRINUSE. Release that
  -- session (tex.stop does not close the pane) before binding. libuv closes
  -- the fd inside uv_close, so the same port can be bound again immediately.
  local port = tex_opts.port
  if port == nil then port = 0 end
  if port ~= 0 and session then M.stop() end
  local previous = session
  local s = {
    buf = buf,
    proj = proj,
    opts = opts,
    tex = tex_opts,
    compiler = compile.new(proj, tex_opts),
    server = nil,
    version = 0,
    status = "compiling",
    message = nil,
    pdf_path = nil,
    url = nil,
    origin_win = origin_win(buf),
    last_line = nil,
    timer = nil,
    pending_file = nil,
    pending_line = nil,
    pending_col = nil,
    qf_id = nil,
  }
  session = s
  local srv, serr = server.start({
    host = "127.0.0.1",
    port = tex_opts.port or 0,
    token = random_token(),
    static_root = plugin_root() .. "/viewer",
    get_pdf_path = function()
      if session ~= s then return nil end
      return s.pdf_path
    end,
    get_hello = function()
      if session ~= s then return { version = 0, status = "ok" } end
      local hello = { version = s.version, status = s.status }
      if s.message ~= nil then hello.message = s.message end
      return hello
    end,
    on_inverse = function(page, x, y)
      if session ~= s then return end
      on_inverse(s, page, x, y)
    end,
  })
  if not srv then
    session = previous
    if s.compiler then s.compiler:cancel() end
    log.error("TeX preview server failed: " .. tostring(serr))
    return false
  end
  if previous then release(previous) end
  s.server = srv
  s.url = srv.url
  register_autocmds(s)
  begin_compile(s)
  local opened = type(open_url) == "function" and open_url(srv.url, "tex") and true or false
  if not opened then
    M.stop()
    return false
  end
  return true
end

return M
