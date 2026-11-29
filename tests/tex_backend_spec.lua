local project = require("iterm-preview.tex.project")
local state = require("iterm-preview.state")
local iterm = require("iterm-preview.iterm")
local log = require("iterm-preview.log")

local parents = {}
local buffers = {}

local saved_loaded
local saved_open_split
local saved_close_split
local saved_system
local saved_session_env
local saved_log_error
local saved_executable
local latexmk_executable

local compilers
local servers
local forwards
local inverses
local order
local run_count

local tex
local main

local function write_file(path, contents)
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  local fd = assert(io.open(path, "w"))
  fd:write(contents)
  fd:close()
end

local function read_file(path)
  local fd = io.open(path, "r")
  if not fd then return nil end
  local text = fd:read("*a")
  fd:close()
  return text
end

local function install_mkdp_stop()
  if vim.fn.exists("*mkdp#util#stop_preview") == 1 then return end
  local root = vim.fn.tempname()
  vim.fn.delete(root, "rf")
  vim.fn.mkdir(root .. "/autoload/mkdp", "p")
  write_file(
    root .. "/autoload/mkdp/util.vim",
    [[
function! mkdp#util#stop_preview() abort
  let g:iterm_test_mkdp_stop += 1
endfunction
]]
  )
  vim.opt.runtimepath:prepend(root)
  parents[#parents + 1] = root
end

local function make_dir(name)
  local parent = vim.fn.tempname()
  vim.fn.delete(parent, "rf")
  local dir = parent .. "/" .. name
  vim.fn.mkdir(dir, "p")
  parents[#parents + 1] = parent
  return dir
end

local function track_buf(buf)
  buffers[#buffers + 1] = buf
  return buf
end

local function scratch_buf(path, ft)
  local buf = track_buf(vim.api.nvim_create_buf(true, false))
  if path then vim.api.nvim_buf_set_name(buf, path) end
  if ft then vim.bo[buf].filetype = ft end
  return buf
end

local function plugin_root()
  return vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
end

local function reset_fakes()
  compilers = {}
  servers = {}
  forwards = {}
  inverses = {}
  order = {}
  run_count = 0
end

local fake_compile = {
  new = function(proj, tex_opts)
    local compiler = {
      proj = proj,
      tex_opts = tex_opts,
      cancelled = false,
      _busy = false,
      _pending = {},
    }
    function compiler:run(cb)
      run_count = run_count + 1
      self._busy = true
      self._pending[#self._pending + 1] = cb
    end
    function compiler:busy() return self._busy end
    function compiler:cancel()
      self.cancelled = true
      self._busy = false
      self._pending = {}
    end
    function compiler:finish(result)
      local cb = table.remove(self._pending, 1)
      self._busy = #self._pending > 0
      assert.is_function(cb)
      cb(result)
    end
    compilers[#compilers + 1] = compiler
    return compiler
  end,
}

local fake_server = { fail = false }

-- Assigned after the local exists. The table constructor would see a global.
function fake_server.start(opts)
  if fake_server.fail then return nil, "bind failed" end
  local srv = {
    opts = opts,
    url = string.format("http://127.0.0.1:9876/%s/", opts.token),
    stopped = false,
    events = {},
  }
  function srv:broadcast(event, data)
    self.events[#self.events + 1] = { event = event, data = data }
    if event == "bye" then order[#order + 1] = { kind = "bye", url = self.url } end
  end
  function srv:stop()
    self.stopped = true
    order[#order + 1] = { kind = "stop", url = self.url }
  end
  servers[#servers + 1] = srv
  return srv
end

local fake_synctex = {
  hit = nil,
  forward = function(pdf, file, line, col, cb)
    forwards[#forwards + 1] = { pdf = pdf, file = file, line = line, col = col }
    if cb then cb({ page = 2, x = 10.5, y = 20.25 }) end
  end,
}

-- Assigned after the local exists. A method inside the table constructor
-- would see the global fake_synctex, which is still nil.
function fake_synctex.inverse(pdf, page, x, y, cb)
  inverses[#inverses + 1] = { pdf = pdf, page = page, x = x, y = y }
  if cb then cb(fake_synctex.hit) end
end

local function snapshot_loaded()
  return {
    compile = package.loaded["iterm-preview.tex.compile"],
    server = package.loaded["iterm-preview.tex.server"],
    synctex = package.loaded["iterm-preview.tex.synctex"],
    tex = package.loaded["iterm-preview.tex"],
    init = package.loaded["iterm-preview"],
  }
end

local function install_stubs()
  package.loaded["iterm-preview.tex.compile"] = fake_compile
  package.loaded["iterm-preview.tex.server"] = fake_server
  package.loaded["iterm-preview.tex.synctex"] = fake_synctex
  package.loaded["iterm-preview.tex"] = nil
end

local function restore_loaded()
  package.loaded["iterm-preview.tex.compile"] = saved_loaded.compile
  package.loaded["iterm-preview.tex.server"] = saved_loaded.server
  package.loaded["iterm-preview.tex.synctex"] = saved_loaded.synctex
  package.loaded["iterm-preview.tex"] = saved_loaded.tex
  package.loaded["iterm-preview"] = saved_loaded.init
end

local function tex_opts(out_dir)
  return {
    iterm_app = "iTerm",
    split = { direction = "right" },
    auto_close = true,
    notify_level = vim.log.levels.INFO,
    profile = "Browser",
    filetypes = { "markdown" },
    port = "8089",
    bridge_html = vim.fn.tempname(),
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

local function project_files(dir)
  write_file(
    dir .. "/main.tex",
    "\\documentclass{article}\n\\begin{document}\nHi\n\\end{document}\n"
  )
  write_file(dir .. "/chapters/a.tex", "one\ntwo\nthree\n")
end

local function open_recorder(result)
  return function(url, backend)
    order[#order + 1] = { kind = "open", url = url, backend = backend }
    return result
  end
end

local function events_named(srv, name)
  local out = {}
  for _, ev in ipairs(srv.events) do
    if ev.event == name then out[#out + 1] = ev.data end
  end
  return out
end

local function ok_result() return { ok = true, errors = {}, code = 0 } end

local function err_result(text)
  return {
    ok = false,
    code = 1,
    errors = {
      { filename = "/tmp/main.tex", lnum = 1, text = text, type = "E" },
    },
  }
end

describe("tex backend", function()
  before_each(function()
    vim.o.swapfile = false
    vim.o.hidden = true
    vim.o.confirm = false
    reset_fakes()
    fake_synctex.hit = nil
    fake_server.fail = false
    saved_loaded = snapshot_loaded()
    saved_open_split = iterm.open_split
    saved_close_split = iterm.close_split
    saved_system = vim.system
    saved_session_env = vim.env.ITERM_SESSION_ID
    saved_log_error = log.error
    saved_executable = vim.fn.executable
    latexmk_executable = 1
    vim.fn.executable = function(name)
      if name == "latexmk" then return latexmk_executable end
      return saved_executable(name)
    end
    vim.env.ITERM_SESSION_ID = nil
    iterm.open_split = function() return "pane-test" end
    iterm.close_split = function() end
    install_stubs()
    package.loaded["iterm-preview.tex"] = nil
    tex = require("iterm-preview.tex")
    package.loaded["iterm-preview"] = nil
    main = require("iterm-preview")
    state.clear()
  end)

  after_each(function()
    if tex and tex.stop then pcall(tex.stop) end
    vim.system = saved_system
    vim.env.ITERM_SESSION_ID = saved_session_env
    iterm.open_split = saved_open_split
    iterm.close_split = saved_close_split
    log.error = saved_log_error
    vim.fn.executable = saved_executable
    restore_loaded()
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
      if vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_buf_get_name(buf) ~= "" then
        pcall(vim.api.nvim_buf_delete, buf, { force = true })
      end
    end
    buffers = {}
    for _, parent in ipairs(parents) do
      vim.fn.delete(parent, "rf")
    end
    parents = {}
    state.clear()
  end)

  describe("start and stop", function()
    it("opens the viewer url for a tex buffer and reports compiling", function()
      local dir = make_dir("proj")
      local out = make_dir("out")
      project_files(dir)
      local buf = scratch_buf(dir .. "/main.tex", "tex")
      vim.api.nvim_set_current_buf(buf)
      local opts = tex_opts(out)
      local ok = tex.start(buf, opts, open_recorder(true))
      assert.is_true(ok)
      assert.is_true(tex.is_active())
      assert.are.equal(1, #servers)
      assert.are.equal(1, #order)
      assert.are.equal("open", order[1].kind)
      assert.are.equal("tex", order[1].backend)
      assert.is_not_nil(order[1].url:match("^http://127%.0%.0%.1:%d+/%x+/$"))
      assert.are.equal("127.0.0.1", servers[1].opts.host)
      assert.are.equal(32, #servers[1].opts.token)
      assert.is_not_nil(servers[1].opts.token:match("^%x+$"))
      assert.is_truthy(servers[1].opts.static_root:match("/viewer$"))
      assert.are.equal("/", servers[1].opts.static_root:sub(1, 1))
      assert.are.equal(plugin_root() .. "/viewer", servers[1].opts.static_root)
      assert.are.same({ { status = "compiling" } }, events_named(servers[1], "status"))
      assert.are.same({ version = 0, status = "compiling" }, servers[1].opts.get_hello())
      assert.is_nil(servers[1].opts.get_pdf_path())
      assert.are.equal(0, #forwards)
      local info = tex.info()
      assert.are.equal(compilers[1].proj.root, info.root)
      assert.are.equal(compilers[1].proj.engine, info.engine)
      assert.are.equal(compilers[1].proj.out_dir, info.out_dir)
      assert.are.equal(servers[1].url, info.url)
    end)

    it("is inactive when open_url returns false", function()
      local dir = make_dir("proj")
      local out = make_dir("out")
      project_files(dir)
      local buf = scratch_buf(dir .. "/main.tex", "tex")
      local ok = tex.start(buf, tex_opts(out), open_recorder(false))
      assert.is_false(ok)
      assert.is_false(tex.is_active())
      assert.is_nil(tex.info())
      assert.is_true(servers[1].stopped)
      local ok_group = pcall(vim.api.nvim_get_autocmds, { group = "ItermPreviewTex" })
      assert.is_false(ok_group)
    end)

    it("keeps the running preview when the replacement has no root", function()
      local dir = make_dir("proj")
      local out = make_dir("out")
      project_files(dir)
      local buf = scratch_buf(dir .. "/main.tex", "tex")
      local opts = tex_opts(out)
      assert.is_true(tex.start(buf, opts, open_recorder(true)))
      local chapter = dir .. "/chapters/noroot.tex"
      write_file(chapter, "\\section{A}\n")
      local sub = scratch_buf(chapter, "tex")
      assert.is_false(tex.start(sub, opts, open_recorder(true)))
      assert.is_false(servers[1].stopped)
      assert.is_false(compilers[1].cancelled)
      assert.is_true(tex.is_active())
      assert.are.equal(servers[1].url, tex.info().url)
      assert.are.equal(1, #servers)
    end)

    it("keeps the running preview when the new server cannot start", function()
      local dir = make_dir("proj")
      local out = make_dir("out")
      project_files(dir)
      local buf = scratch_buf(dir .. "/main.tex", "tex")
      local opts = tex_opts(out)
      assert.is_true(tex.start(buf, opts, open_recorder(true)))
      fake_server.fail = true
      assert.is_false(tex.start(buf, opts, open_recorder(true)))
      fake_server.fail = false
      assert.is_false(servers[1].stopped)
      assert.is_false(compilers[1].cancelled)
      assert.is_true(compilers[2].cancelled)
      assert.is_true(tex.is_active())
      assert.are.equal(servers[1].url, tex.info().url)
    end)

    it("stops the first session before opening the second", function()
      local dir = make_dir("proj")
      local out = make_dir("out")
      project_files(dir)
      local buf = scratch_buf(dir .. "/main.tex", "tex")
      local opts = tex_opts(out)
      assert.is_true(tex.start(buf, opts, open_recorder(true)))
      assert.is_true(tex.start(buf, opts, open_recorder(true)))
      assert.is_true(compilers[1].cancelled)
      assert.is_true(servers[1].stopped)
      assert.is_false(servers[2].stopped)
      assert.are.same("bye", order[2].kind)
      assert.are.equal(order[1].url, order[2].url)
      assert.are.equal("stop", order[3].kind)
      assert.are.equal(order[1].url, order[3].url)
      assert.are.equal("open", order[4].kind)
      assert.are.equal("tex", order[4].backend)
      assert.are_not.equal(order[1].url, order[4].url)
      assert.is_true(tex.is_active())
    end)

    it("restarts on a fixed port after the previous server is stopped", function()
      package.loaded["iterm-preview.tex.server"] = nil
      local real_server = require("iterm-preview.tex.server")
      local started = {}
      local real_start = real_server.start
      real_server.start = function(opts)
        local srv, err = real_start(opts)
        if srv then started[#started + 1] = srv end
        return srv, err
      end
      package.loaded["iterm-preview.tex"] = nil
      tex = require("iterm-preview.tex")

      local probe = vim.uv.new_tcp()
      assert.is_truthy(probe)
      local bound, bind_err = probe:bind("127.0.0.1", 0)
      assert.are.equal(0, bound, tostring(bind_err))
      local port = probe:getsockname().port
      probe:close()
      vim.uv.run("nowait")

      local dir = make_dir("proj")
      local out = make_dir("out")
      project_files(dir)
      local buf = scratch_buf(dir .. "/main.tex", "tex")
      vim.api.nvim_set_current_buf(buf)
      local opts = tex_opts(out)
      opts.tex.port = port
      local errors = {}
      log.error = function(msg) errors[#errors + 1] = msg end
      assert.is_true(tex.start(buf, opts, open_recorder(true)), table.concat(errors, "\n"))
      local first = tex.info().url
      assert.is_truthy(first:find(":" .. port .. "/", 1, true))
      assert.is_true(tex.start(buf, opts, open_recorder(true)), table.concat(errors, "\n"))
      local second = tex.info().url
      assert.is_truthy(second:find(":" .. port .. "/", 1, true))
      assert.are_not.equal(first, second)
      assert.are.equal(2, #started)
      assert.are.equal(port, started[1].port)
      assert.are.equal(port, started[2].port)
      assert.is_true(started[1].stopped)
      assert.is_false(started[2].stopped)
      assert.is_true(tex.is_active())
      log.error = saved_log_error
    end)

    it("stop is idempotent and does not close the pane", function()
      local dir = make_dir("proj")
      local out = make_dir("out")
      project_files(dir)
      local buf = scratch_buf(dir .. "/main.tex", "tex")
      local closed = 0
      iterm.close_split = function() closed = closed + 1 end
      assert.is_true(tex.start(buf, tex_opts(out), open_recorder(true)))
      tex.stop()
      tex.stop()
      assert.is_false(tex.is_active())
      assert.is_true(compilers[1].cancelled)
      assert.is_true(servers[1].stopped)
      assert.are.same({ {} }, events_named(servers[1], "bye"))
      assert.are.equal(0, closed)
      local ok_group = pcall(vim.api.nvim_get_autocmds, { group = "ItermPreviewTex" })
      assert.is_false(ok_group)
    end)

    it("VimLeavePre stops the session so a detached latexmk does not survive", function()
      local dir = make_dir("proj")
      local out = make_dir("out")
      project_files(dir)
      local buf = scratch_buf(dir .. "/main.tex", "tex")
      assert.is_true(tex.start(buf, tex_opts(out), open_recorder(true)))
      local cmds = vim.api.nvim_get_autocmds({ group = "ItermPreviewTex", event = "VimLeavePre" })
      assert.are.equal(1, #cmds)
      vim.api.nvim_exec_autocmds("VimLeavePre", { group = "ItermPreviewTex" })
      assert.is_false(tex.is_active())
      assert.is_true(compilers[1].cancelled)
      assert.is_true(servers[1].stopped)
    end)

    it("stop twice is safe when nothing is running", function()
      tex.stop()
      tex.stop()
      assert.is_false(tex.is_active())
    end)

    it("refuses to start when latexmk is not on PATH", function()
      latexmk_executable = 0
      local dir = make_dir("proj")
      local out = make_dir("out")
      project_files(dir)
      local buf = scratch_buf(dir .. "/main.tex", "tex")
      local errors = {}
      log.error = function(msg) errors[#errors + 1] = msg end
      assert.is_false(tex.start(buf, tex_opts(out), open_recorder(true)))
      assert.is_false(tex.is_active())
      assert.are.equal(0, #servers)
      assert.are.equal(1, #errors)
      assert.is_truthy(errors[1]:find("latexmk not found on PATH", 1, true))
      assert.is_truthy(errors[1]:find(":checkhealth iterm-preview", 1, true))
    end)

    it("keeps an absolute static root after :cd", function()
      local dir = make_dir("proj")
      local out = make_dir("out")
      project_files(dir)
      local buf = scratch_buf(dir .. "/main.tex", "tex")
      local cwd = vim.fn.getcwd()
      local ok, err = pcall(function()
        assert.is_true(tex.start(buf, tex_opts(out), open_recorder(true)))
        local root = servers[1].opts.static_root
        assert.are.equal("/", root:sub(1, 1))
        vim.cmd("cd /tmp")
        assert.is_true(tex.start(buf, tex_opts(out), open_recorder(true)))
        assert.are.equal(root, servers[2].opts.static_root)
      end)
      vim.cmd("cd " .. vim.fn.fnameescape(cwd))
      if not ok then error(err, 0) end
    end)
  end)

  describe("project buffers", function()
    it("should_close is false while another project buffer is loaded", function()
      local dir = make_dir("proj")
      local out = make_dir("out")
      project_files(dir)
      local buf = scratch_buf(dir .. "/main.tex", "tex")
      assert.is_true(tex.start(buf, tex_opts(out), open_recorder(true)))
      local proj = compilers[1].proj
      local chapter = scratch_buf(proj.dir .. "/chapters/a.tex")
      assert.is_false(tex.should_close(buf))
      assert.is_false(tex.should_close(chapter))
      vim.api.nvim_buf_delete(chapter, { force = true })
      assert.is_true(tex.should_close(buf))
    end)

    it("should_close is false when an unnamed scratch buffer is wiped", function()
      local dir = make_dir("proj")
      local out = make_dir("out")
      project_files(dir)
      local buf = scratch_buf(dir .. "/main.tex", "tex")
      assert.is_true(tex.start(buf, tex_opts(out), open_recorder(true)))
      vim.api.nvim_buf_delete(buf, { force = true })
      local scratch = scratch_buf(nil)
      assert.is_false(tex.should_close(scratch))
    end)

    it("compiles on BufWritePost under the project and ignores files outside it", function()
      local dir = make_dir("proj")
      local out = make_dir("out")
      project_files(dir)
      local buf = scratch_buf(dir .. "/main.tex", "tex")
      vim.api.nvim_set_current_buf(buf)
      assert.is_true(tex.start(buf, tex_opts(out), open_recorder(true)))
      local after_start = run_count
      local proj = compilers[1].proj
      local chapter = scratch_buf(proj.dir .. "/chapters/a.tex")
      vim.api.nvim_set_current_buf(chapter)
      vim.api.nvim_buf_set_lines(chapter, 0, -1, false, { "rewritten" })
      vim.cmd("write!")
      assert.are.equal(after_start + 1, run_count)

      local outside = vim.fn.fnamemodify(proj.dir, ":h") .. "/outside.tex"
      local other = scratch_buf(outside, "tex")
      vim.api.nvim_set_current_buf(other)
      vim.api.nvim_buf_set_lines(other, 0, -1, false, { "nope" })
      vim.cmd("write!")
      assert.are.equal(after_start + 1, run_count)
    end)
  end)

  describe("compile results", function()
    local function started()
      local dir = make_dir("proj")
      local out = make_dir("out")
      project_files(dir)
      local buf = scratch_buf(dir .. "/main.tex", "tex")
      vim.api.nvim_set_current_buf(buf)
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
        "\\documentclass{article}",
        "\\begin{document}",
        "Hello there",
        "\\end{document}",
      })
      vim.api.nvim_win_set_cursor(0, { 1, 0 })
      assert.is_true(tex.start(buf, tex_opts(out), open_recorder(true)))
      return buf
    end

    it("bumps version, serves the snapshot, and syncs the cursor after success", function()
      vim.fn.setqflist({}, "r", {
        title = "user-list",
        items = { { filename = "keep.txt", lnum = 1, text = "keep me", type = "E" } },
      })
      started()
      compilers[1]:finish(ok_result())
      local srv = servers[1]
      local proj = compilers[1].proj
      assert.are.same({ { version = 1 } }, events_named(srv, "reload"))
      assert.are.same({ version = 1, status = "ok" }, srv.opts.get_hello())
      assert.are.equal(proj.view_pdf, srv.opts.get_pdf_path())
      assert.are.equal("user-list", vim.fn.getqflist({ title = 0 }).title)
      assert.are.equal(1, #forwards)
      assert.are.equal(proj.view_pdf, forwards[1].pdf)
      assert.are.equal(project.normalize(vim.api.nvim_buf_get_name(0)), forwards[1].file)
      assert.are.equal(1, forwards[1].line)
      assert.are.equal(1, forwards[1].col)
      assert.are.same({ { page = 2, x = 10.5, y = 20.25 } }, events_named(srv, "sync"))

      local buf = vim.api.nvim_get_current_buf()
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "changed" })
      vim.cmd("write!")
      compilers[1]:finish(ok_result())
      assert.are.equal(2, srv.opts.get_hello().version)
      assert.are.same({ { version = 1 }, { version = 2 } }, events_named(srv, "reload"))
    end)

    it("surfaces a compile error without touching the snapshot", function()
      started()
      local warnings = {}
      local saved_warn = log.warn
      log.warn = function(msg) warnings[#warnings + 1] = msg end
      compilers[1]:finish(err_result("cannot start latexmk: ENOENT"))
      assert.are.equal("1 error — :copen", warnings[1])
      local srv = servers[1]
      assert.is_nil(srv.opts.get_pdf_path())
      assert.are.same({
        version = 0,
        status = "error",
        message = "cannot start latexmk: ENOENT",
      }, srv.opts.get_hello())
      assert.are.same({
        { status = "compiling" },
        { status = "error", message = "cannot start latexmk: ENOENT" },
      }, events_named(srv, "status"))
      assert.are.same({}, events_named(srv, "reload"))
      local qf = vim.fn.getqflist({ title = 0, items = 0 })
      assert.are.equal("iterm-preview: latexmk", qf.title)
      assert.are.equal("cannot start latexmk: ENOENT", qf.items[1].text)
      local buf = vim.api.nvim_get_current_buf()
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "still broken" })
      vim.cmd("write!")
      compilers[1]:finish({
        ok = false,
        code = 1,
        errors = {
          { filename = "/tmp/main.tex", lnum = 1, text = "one", type = "E" },
          { filename = "/tmp/main.tex", lnum = 2, text = "two", type = "E" },
        },
      })
      log.warn = saved_warn
      assert.are.equal("2 errors — :copen", warnings[2])
    end)

    it("keeps the last snapshot when a later compile fails", function()
      started()
      compilers[1]:finish(ok_result())
      local pdf = servers[1].opts.get_pdf_path()
      local buf = vim.api.nvim_get_current_buf()
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "broken" })
      vim.cmd("write!")
      compilers[1]:finish(err_result("undefined control sequence"))
      assert.are.equal(pdf, servers[1].opts.get_pdf_path())
      assert.are.equal(1, servers[1].opts.get_hello().version)
      assert.are.equal("error", servers[1].opts.get_hello().status)
      assert.are.equal("undefined control sequence", servers[1].opts.get_hello().message)
    end)

    it("debounces forward sync and skips it before the first success", function()
      local buf = started()
      vim.api.nvim_exec_autocmds("CursorMoved", { buffer = buf })
      vim.wait(400, function() return false end)
      assert.are.equal(0, #forwards)
      compilers[1]:finish(ok_result())
      assert.are.equal(1, #forwards)

      vim.api.nvim_win_set_cursor(0, { 1, 4 })
      vim.api.nvim_exec_autocmds("CursorMoved", { buffer = buf })
      vim.wait(400, function() return false end)
      assert.are.equal(1, #forwards)

      vim.api.nvim_win_set_cursor(0, { 3, 2 })
      vim.api.nvim_exec_autocmds("CursorMoved", { buffer = buf })
      assert.is_true(vim.wait(1000, function() return #forwards >= 2 end))
      assert.are.equal(3, forwards[2].line)
      assert.are.equal(3, forwards[2].col)
      assert.are.equal(compilers[1].proj.view_pdf, forwards[2].pdf)
    end)

    it("jumps to the inverse-sync file and focuses the iTerm session", function()
      local dir = make_dir("proj")
      local out = make_dir("out")
      project_files(dir)
      local buf = scratch_buf(dir .. "/main.tex", "tex")
      vim.api.nvim_set_current_buf(buf)
      assert.is_true(tex.start(buf, tex_opts(out), open_recorder(true)))
      compilers[1]:finish(ok_result())
      local chapter = compilers[1].proj.dir .. "/chapters/a.tex"
      fake_synctex.hit = { file = chapter, line = 3, col = 1 }
      vim.env.ITERM_SESSION_ID = "w0t1p2:SESSION-UUID"
      local cmd
      vim.system = function(argv)
        cmd = argv
        return {
          wait = function() return { code = 0, stdout = "focused\n", stderr = "" } end,
        }
      end
      servers[1].opts.on_inverse(2, 10.5, 20.25)
      assert.are.equal(1, #inverses)
      assert.are.equal(compilers[1].proj.view_pdf, inverses[1].pdf)
      assert.are.equal(2, inverses[1].page)
      assert.is_truthy(vim.api.nvim_buf_get_name(0):find("chapters/a.tex", 1, true))
      local cursor = vim.api.nvim_win_get_cursor(0)
      assert.are.equal(3, cursor[1])
      assert.are.equal(1, cursor[2])
      assert.is_table(cmd)
      assert.are.equal("osascript", cmd[1])
      assert.is_truthy(cmd[2]:find("focus_session.applescript", 1, true))
      assert.are.equal("SESSION-UUID", cmd[3])
      assert.are.equal("iTerm", cmd[4])
    end)

    it("keeps the user's quickfix list and clears only the latexmk list", function()
      vim.fn.setqflist({}, "f")
      vim.fn.setqflist({}, "r", {
        title = "mine",
        items = { { filename = "keep.txt", lnum = 2, text = "keep me", type = "E" } },
      })
      local mine_id = vim.fn.getqflist({ id = 0 }).id
      local function show_id(id)
        local nr = vim.fn.getqflist({ id = id, nr = 0 }).nr
        vim.cmd("silent " .. nr .. "chistory")
      end
      local function find_title(title)
        local n = vim.fn.getqflist({ nr = "$" }).nr
        for i = 1, n do
          local info = vim.fn.getqflist({ nr = i, id = 0, title = 0, items = 0 })
          if info.title == title then return info end
        end
        return nil
      end

      started()
      compilers[1]:finish(err_result("undefined control sequence"))

      assert.are.equal("iterm-preview: latexmk", vim.fn.getqflist({ title = 0 }).title)
      local mine = vim.fn.getqflist({ id = mine_id, title = 0, items = 0 })
      assert.are.equal("mine", mine.title)
      assert.are.equal("keep me", mine.items[1].text)
      local ours = find_title("iterm-preview: latexmk")
      assert.is_table(ours)
      assert.are_not.equal(mine_id, ours.id)
      assert.are.equal("undefined control sequence", ours.items[1].text)

      -- The next failure updates that list by id. It must become current again.
      show_id(mine_id)
      assert.are.equal("mine", vim.fn.getqflist({ title = 0 }).title)
      local buf = vim.api.nvim_get_current_buf()
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "still broken" })
      vim.cmd("write!")
      compilers[1]:finish(err_result("undefined control sequence"))
      assert.are.equal("iterm-preview: latexmk", vim.fn.getqflist({ title = 0 }).title)
      mine = vim.fn.getqflist({ id = mine_id, title = 0, items = 0 })
      assert.are.equal("keep me", mine.items[1].text)

      -- Success clears our list and does not change which list is current.
      show_id(mine_id)
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "fixed" })
      vim.cmd("write!")
      compilers[1]:finish(ok_result())
      assert.are.equal("mine", vim.fn.getqflist({ title = 0 }).title)
      mine = vim.fn.getqflist({ id = mine_id, title = 0, items = 0 })
      assert.are.equal("mine", mine.title)
      assert.are.equal("keep me", mine.items[1].text)
      ours = find_title("iterm-preview: latexmk")
      assert.is_table(ours)
      assert.are.equal(0, #ours.items)
    end)

    it("warns and still focuses when a modified buffer cannot be abandoned", function()
      local dir = make_dir("proj")
      local out = make_dir("out")
      project_files(dir)
      local buf = scratch_buf(dir .. "/main.tex", "tex")
      vim.api.nvim_set_current_buf(buf)
      assert.is_true(tex.start(buf, tex_opts(out), open_recorder(true)))
      compilers[1]:finish(ok_result())
      vim.bo[buf].modified = true
      vim.o.hidden = false
      local other = compilers[1].proj.dir .. "/chapters/b.tex"
      write_file(other, "not loaded\n")
      fake_synctex.hit = { file = other, line = 1, col = 0 }
      vim.env.ITERM_SESSION_ID = "w0t1p2:SESSION-UUID"
      local cmd
      vim.system = function(argv)
        cmd = argv
        return {
          wait = function() return { code = 0, stdout = "focused\n", stderr = "" } end,
        }
      end
      local warnings = {}
      local saved_warn = log.warn
      log.warn = function(msg) warnings[#warnings + 1] = msg end
      local ok, err = pcall(function() servers[1].opts.on_inverse(1, 1, 1) end)
      log.warn = saved_warn
      assert.is_true(ok, tostring(err))
      assert.are.equal(1, #warnings)
      assert.is_table(cmd)
      assert.are.equal("SESSION-UUID", cmd[3])
      assert.are.equal(buf, vim.api.nvim_get_current_buf())
      assert.is_true(vim.bo[buf].modified)
    end)

    it("focuses iTerm when set_current_win raises", function()
      local dir = make_dir("proj")
      local out = make_dir("out")
      project_files(dir)
      local buf = scratch_buf(dir .. "/main.tex", "tex")
      vim.api.nvim_set_current_buf(buf)
      assert.is_true(tex.start(buf, tex_opts(out), open_recorder(true)))
      compilers[1]:finish(ok_result())
      local chapter = compilers[1].proj.dir .. "/chapters/a.tex"
      local chapter_buf = scratch_buf(chapter, "tex")
      vim.api.nvim_set_current_buf(chapter_buf)
      fake_synctex.hit = { file = chapter, line = 1, col = 0 }
      vim.env.ITERM_SESSION_ID = "w0t1p2:SESSION-UUID"
      local cmd
      vim.system = function(argv)
        cmd = argv
        return {
          wait = function() return { code = 0, stdout = "focused\n", stderr = "" } end,
        }
      end
      local saved_win = vim.api.nvim_set_current_win
      vim.api.nvim_set_current_win = function() error("E11: Invalid in command-line window", 0) end
      local warnings = {}
      local saved_warn = log.warn
      log.warn = function(msg) warnings[#warnings + 1] = msg end
      local ok, err = pcall(function() servers[1].opts.on_inverse(1, 1, 1) end)
      vim.api.nvim_set_current_win = saved_win
      log.warn = saved_warn
      assert.is_true(ok, tostring(err))
      assert.are.equal(1, #warnings)
      assert.is_truthy(warnings[1]:find("E11", 1, true))
      assert.is_table(cmd)
      assert.are.equal("SESSION-UUID", cmd[3])
    end)
  end)

  describe("init dispatch", function()
    it("previews markdown through MarkdownPreview", function()
      local out = make_dir("out")
      main.setup(tex_opts(out))
      vim.cmd("enew")
      local buf = track_buf(vim.api.nvim_get_current_buf())
      vim.bo[buf].filetype = "markdown"
      local called = 0
      vim.api.nvim_create_user_command("MarkdownPreview", function() called = called + 1 end, {
        force = true,
      })
      main.preview()
      assert.are.equal(1, called)
      assert.are.equal(0, #compilers)
    end)

    it("starts the tex backend for a tex buffer", function()
      local dir = make_dir("proj")
      local out = make_dir("out")
      project_files(dir)
      main.setup(tex_opts(out))
      local buf = scratch_buf(dir .. "/main.tex", "tex")
      vim.api.nvim_set_current_buf(buf)
      main.preview()
      assert.are.equal(1, #compilers)
      assert.are.equal(1, #servers)
      assert.are.equal("tex", state.backend)
      assert.is_true(tex.is_active())
    end)

    it("records markdown when open_url is called without a backend", function()
      local out = make_dir("out")
      main.setup(tex_opts(out))
      vim.cmd("enew")
      local buf = track_buf(vim.api.nvim_get_current_buf())
      local got_url
      iterm.open_split = function(url)
        got_url = url
        return "pane-md"
      end
      local ok = main.open_url("http://127.0.0.1:9/abc/")
      assert.is_true(ok)
      assert.are.equal("http://127.0.0.1:9/abc/", got_url)
      assert.are.equal("markdown", state.backend)
      assert.are.equal("pane-md", state.session_id)
      assert.are.equal(buf, state.bufnr)
    end)

    it("stops tex when a markdown preview replaces it", function()
      local dir = make_dir("proj")
      local out = make_dir("out")
      project_files(dir)
      main.setup(tex_opts(out))
      local buf = scratch_buf(dir .. "/main.tex", "tex")
      assert.is_true(tex.start(buf, main.get_opts(), open_recorder(true)))
      state.set("pane-tex", servers[1].url, buf, "tex")
      local closed
      iterm.close_split = function(id) closed = id end
      iterm.open_split = function() return "pane-md" end
      local ok = main.open_url("http://127.0.0.1:9/markdown/")
      assert.is_true(ok)
      assert.are.equal("pane-tex", closed)
      assert.is_true(servers[1].stopped)
      assert.is_false(tex.is_active())
      assert.are.equal("markdown", state.backend)
    end)

    it("stops markdown when a tex preview replaces it", function()
      local out = make_dir("out")
      main.setup(tex_opts(out))
      install_mkdp_stop()
      vim.g.iterm_test_mkdp_stop = 0
      vim.cmd("enew")
      local buf = track_buf(vim.api.nvim_get_current_buf())
      state.set("pane-md", "http://md/", buf, "markdown")
      iterm.open_split = function() return "pane-tex" end
      local ok = main.open_url("http://127.0.0.1:9/aabbccdd/", "tex")
      assert.is_true(ok)
      assert.are.equal(1, vim.g.iterm_test_mkdp_stop)
      assert.are.equal("tex", state.backend)
    end)

    it("does not stop markdown when replacing another markdown preview", function()
      local out = make_dir("out")
      main.setup(tex_opts(out))
      install_mkdp_stop()
      vim.g.iterm_test_mkdp_stop = 0
      vim.cmd("enew")
      local buf = track_buf(vim.api.nvim_get_current_buf())
      state.set("pane-md", "http://md/", buf, "markdown")
      iterm.open_split = function() return "pane-md-2" end
      main.open_url("http://127.0.0.1:9/abc/")
      assert.are.equal(0, vim.g.iterm_test_mkdp_stop)
      assert.are.equal("markdown", state.backend)
    end)

    it(
      "keeps the markdown auto-close bufnr rule and closes tex on the last project buffer",
      function()
        local dir = make_dir("proj")
        local out = make_dir("out")
        project_files(dir)
        local closed = {}
        iterm.close_split = function(id) closed[#closed + 1] = id end
        main.setup(tex_opts(out))

        vim.cmd("enew")
        local md = track_buf(vim.api.nvim_get_current_buf())
        vim.bo[md].filetype = "markdown"
        local other = scratch_buf(nil, "markdown")
        state.set("pane-md", "http://md/", md, "markdown")
        vim.api.nvim_buf_delete(other, { force = true })
        assert.is_true(state.has_session())
        vim.api.nvim_buf_delete(md, { force = true })
        assert.is_false(state.has_session())
        assert.are.same({ "pane-md" }, closed)

        local buf = scratch_buf(dir .. "/main.tex", "tex")
        vim.api.nvim_set_current_buf(buf)
        assert.is_true(tex.start(buf, main.get_opts(), function(url, backend)
          state.set("pane-tex", url, buf, backend)
          return true
        end))
        local chapter = scratch_buf(compilers[1].proj.dir .. "/chapters/a.tex", "tex")
        vim.api.nvim_buf_delete(chapter, { force = true })
        assert.is_true(state.has_session())
        assert.is_true(tex.is_active())
        vim.api.nvim_buf_delete(buf, { force = true })
        assert.is_false(state.has_session())
        assert.is_false(tex.is_active())
        assert.are.same({ "pane-md", "pane-tex" }, closed)
      end
    )

    it("stop closes the pane, clears state, and stops tex", function()
      local dir = make_dir("proj")
      local out = make_dir("out")
      project_files(dir)
      main.setup(tex_opts(out))
      local buf = scratch_buf(dir .. "/main.tex", "tex")
      assert.is_true(tex.start(buf, main.get_opts(), open_recorder(true)))
      state.set("pane-tex", "http://tex/", buf, "tex")
      local closed
      iterm.close_split = function(id) closed = id end
      main.stop()
      assert.are.equal("pane-tex", closed)
      assert.is_false(state.has_session())
      assert.is_false(tex.is_active())
      assert.is_true(servers[1].stopped)
    end)

    it("errors actionably for a buffer that is neither markdown nor tex", function()
      local out = make_dir("out")
      main.setup(tex_opts(out))
      vim.cmd("enew")
      local buf = track_buf(vim.api.nvim_get_current_buf())
      vim.bo[buf].filetype = "lua"
      local messages = {}
      log.error = function(msg) messages[#messages + 1] = msg end
      main.preview()
      assert.are.equal(0, #compilers)
      assert.is_truthy(messages[1]:find("not a preview%-able buffer", 1))
      assert.is_truthy(messages[1]:find("markdown", 1, true))
      assert.is_truthy(messages[1]:find("TeX", 1, true))
    end)

    it("previews a detected plaintex chapter and stays up after main is wiped", function()
      local dir = make_dir("proj")
      local out = make_dir("out")
      write_file(
        dir .. "/main.tex",
        "\\documentclass{article}\n\\begin{document}\n\\include{chapters/a}\n\\end{document}\n"
      )
      local chapter_path = dir .. "/chapters/a.tex"
      write_file(chapter_path, "% !TEX root = ../main.tex\n\\section{A}\n")
      main.setup({ tex = { out_dir = out, engine = "pdflatex" } })
      assert.are.same({ "tex", "plaintex" }, main.get_opts().tex.filetypes)

      vim.cmd("edit " .. vim.fn.fnameescape(chapter_path))
      local chapter = track_buf(vim.api.nvim_get_current_buf())
      vim.cmd("filetype detect")
      assert.are.equal("plaintex", vim.bo[chapter].filetype)
      main.preview()
      assert.is_true(tex.is_active())
      assert.are.equal(1, #compilers)
      assert.are.equal("tex", state.backend)

      vim.cmd("edit " .. vim.fn.fnameescape(dir .. "/main.tex"))
      local main_buf = track_buf(vim.api.nvim_get_current_buf())
      assert.is_false(tex.should_close(main_buf))
      vim.api.nvim_buf_delete(main_buf, { force = true })
      assert.is_true(tex.is_active())
      assert.is_true(state.has_session())
      assert.is_false(tex.should_close(main_buf))
    end)
  end)

  describe("commands", function()
    it("ItermPreview and ItermMdPreview call preview and stop", function()
      local preview_calls = 0
      local stop_calls = 0
      main.preview = function() preview_calls = preview_calls + 1 end
      main.stop = function() stop_calls = stop_calls + 1 end
      vim.cmd("runtime plugin/iterm-preview.lua")
      vim.cmd("ItermPreview")
      vim.cmd("ItermMdPreview")
      vim.cmd("ItermPreviewStop")
      vim.cmd("ItermMdPreviewStop")
      assert.are.equal(2, preview_calls)
      assert.are.equal(2, stop_calls)
    end)
  end)

  describe("iterm focus", function()
    local function script_text()
      return read_file(plugin_root() .. "/scripts/focus_session.applescript")
    end

    it("current_session_uuid returns the part after the colon", function()
      vim.env.ITERM_SESSION_ID = "w0t1p2:6B5E8F3A-89AB"
      assert.are.equal("6B5E8F3A-89AB", iterm.current_session_uuid())
    end)

    it("current_session_uuid is nil when the variable is absent or has no uuid", function()
      vim.env.ITERM_SESSION_ID = nil
      assert.is_nil(iterm.current_session_uuid())
      vim.env.ITERM_SESSION_ID = ""
      assert.is_nil(iterm.current_session_uuid())
      vim.env.ITERM_SESSION_ID = "w0t0p0"
      assert.is_nil(iterm.current_session_uuid())
      vim.env.ITERM_SESSION_ID = "w0t0p0:"
      assert.is_nil(iterm.current_session_uuid())
    end)

    it("focus_session skips silently when ITERM_SESSION_ID is absent", function()
      vim.env.ITERM_SESSION_ID = nil
      local calls = 0
      vim.system = function()
        calls = calls + 1
        return {
          wait = function() return { code = 0, stdout = "", stderr = "" } end,
        }
      end
      iterm.focus_session("ABCDEF", { iterm_app = "iTerm" })
      assert.are.equal(0, calls)
    end)

    it("focus_session runs the applescript with the uuid and app", function()
      vim.env.ITERM_SESSION_ID = "w0t0p0:ABCDEF"
      local cmd
      vim.system = function(argv)
        cmd = argv
        return {
          wait = function() return { code = 0, stdout = "focused\n", stderr = "" } end,
        }
      end
      iterm.focus_session("ABCDEF", { iterm_app = "iTerm2" })
      assert.are.equal("osascript", cmd[1])
      assert.is_truthy(cmd[2]:find("/scripts/focus_session.applescript", 1, true))
      assert.are.equal(1, vim.fn.filereadable(cmd[2]))
      assert.are.equal("ABCDEF", cmd[3])
      assert.are.equal("iTerm2", cmd[4])
      local text = assert(script_text())
      assert.is_truthy(text:find('using terms from application "iTerm"', 1, true))
      assert.is_truthy(text:find("select", 1, true))
    end)
  end)
end)
