local compile = require("iterm-preview.tex.compile")
local project = require("iterm-preview.tex.project")

local parents = {}
local fixture_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":h") .. "/fixtures/tex"

local function make_dir(name)
  local parent = vim.fn.tempname()
  vim.fn.delete(parent)
  local dir = parent .. "/" .. name
  vim.fn.mkdir(dir, "p")
  parents[#parents + 1] = parent
  return dir
end

local function write_file(path, contents)
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  local fd = assert(io.open(path, "w"))
  fd:write(contents)
  fd:close()
end

local function read_file(path)
  local fd = assert(io.open(path, "r"))
  local text = fd:read("*a")
  fd:close()
  return text
end

local function literal_proj(engine)
  return {
    root = "/work/论文 草稿/main.tex",
    dir = "/work/论文 草稿",
    jobname = "main",
    engine = engine,
    out_dir = "/cache/out dir",
    pdf = "/cache/out dir/main.pdf",
    synctex = "/cache/out dir/main.synctex.gz",
    view_dir = "/cache/out dir/view",
    view_pdf = "/cache/out dir/view/main.pdf",
    view_synctex = "/cache/out dir/view/main.synctex.gz",
  }
end

local function resolved_proj(name)
  local src = make_dir(name)
  write_file(
    src .. "/main.tex",
    "\\documentclass{article}\n\\begin{document}\nHi\n\\end{document}\n"
  )
  local out = project.normalize(src .. "-out")
  local proj = assert(project.resolve(src .. "/main.tex", { engine = "pdflatex", out_dir = out }))
  return proj
end

local function exit_result(code) return { code = code, signal = 0, stdout = "", stderr = "" } end

local function flush_schedule()
  local flushed = false
  vim.schedule(function() flushed = true end)
  assert.is_true(vim.wait(2000, function() return flushed end))
end

describe("tex compile", function()
  after_each(function()
    flush_schedule()
    for _, parent in ipairs(parents) do
      vim.fn.delete(parent, "rf")
    end
    parents = {}
  end)

  describe("build_cmd", function()
    it("builds a pdflatex command with -g and latexmk_args before the basename", function()
      local proj = literal_proj("pdflatex")
      local cmd = compile.build_cmd(proj, { latexmk_args = { "-shell-escape" } }, true)
      assert.are.same({
        "latexmk",
        "-pdf",
        "-interaction=nonstopmode",
        "-file-line-error",
        "-synctex=1",
        "-outdir=/cache/out dir",
        "-g",
        "-shell-escape",
        "main.tex",
      }, cmd)
    end)

    it("omits -g when the compile is not the first", function()
      local cmd = compile.build_cmd(literal_proj("pdflatex"), {}, false)
      assert.are.same({
        "latexmk",
        "-pdf",
        "-interaction=nonstopmode",
        "-file-line-error",
        "-synctex=1",
        "-outdir=/cache/out dir",
        "main.tex",
      }, cmd)
    end)

    it("uses -xelatex for xelatex", function()
      local cmd = compile.build_cmd(literal_proj("xelatex"), {}, false)
      assert.are.same({
        "latexmk",
        "-xelatex",
        "-interaction=nonstopmode",
        "-file-line-error",
        "-synctex=1",
        "-outdir=/cache/out dir",
        "main.tex",
      }, cmd)
    end)

    it("uses -lualatex for lualatex", function()
      local cmd = compile.build_cmd(literal_proj("lualatex"), {}, true)
      assert.are.same({
        "latexmk",
        "-lualatex",
        "-interaction=nonstopmode",
        "-file-line-error",
        "-synctex=1",
        "-outdir=/cache/out dir",
        "-g",
        "main.tex",
      }, cmd)
    end)

    it("passes no engine flag for rc", function()
      local cmd =
        compile.build_cmd(literal_proj("rc"), { latexmk_args = { "-shell-escape" } }, true)
      assert.are.same({
        "latexmk",
        "-interaction=nonstopmode",
        "-file-line-error",
        "-synctex=1",
        "-outdir=/cache/out dir",
        "-g",
        "-shell-escape",
        "main.tex",
      }, cmd)
    end)
  end)

  describe("prepare_dirs", function()
    it("mirrors tex subdirectories and skips hidden dirs and node_modules", function()
      local src = make_dir("tree")
      write_file(src .. "/chapters/a.tex", "% chapter\n")
      write_file(src .. "/.git/x.tex", "% git\n")
      write_file(src .. "/node_modules/y.tex", "% dep\n")
      write_file(src .. "/main.tex", "\\documentclass{article}\n")
      local proj = assert(project.resolve(src .. "/main.tex", {
        engine = "pdflatex",
        out_dir = project.normalize(src .. "-out"),
      }))
      compile.prepare_dirs(proj)
      assert.are.equal(1, vim.fn.isdirectory(proj.out_dir .. "/chapters"))
      assert.are.equal(0, vim.fn.isdirectory(proj.out_dir .. "/.git"))
      assert.are.equal(0, vim.fn.isdirectory(proj.out_dir .. "/node_modules"))
      assert.are.equal(1, vim.fn.isdirectory(proj.view_dir))
    end)

    it("does not mirror a tex file nested deeper than 4 directories", function()
      local src = make_dir("deep")
      write_file(src .. "/main.tex", "\\documentclass{article}\n")
      write_file(src .. "/l1/l2/l3/l4/keep.tex", "% depth 4\n")
      write_file(src .. "/l1/l2/l3/l4/l5/deep.tex", "% depth 5\n")
      local proj = assert(project.resolve(src .. "/main.tex", {
        engine = "pdflatex",
        out_dir = project.normalize(src .. "-out"),
      }))
      compile.prepare_dirs(proj)
      assert.are.equal(1, vim.fn.isdirectory(proj.out_dir .. "/l1/l2/l3/l4"))
      assert.are.equal(0, vim.fn.isdirectory(proj.out_dir .. "/l1/l2/l3/l4/l5"))
    end)

    it("does not mirror an out_dir that lives inside the source tree", function()
      local src = make_dir("intree")
      write_file(src .. "/main.tex", "\\documentclass{article}\n")
      write_file(src .. "/chapters/a.tex", "% chapter\n")
      local out = project.normalize(src .. "/build")
      write_file(out .. "/nested/x.tex", "% already under out_dir\n")
      local proj =
        assert(project.resolve(src .. "/main.tex", { engine = "pdflatex", out_dir = out }))
      compile.prepare_dirs(proj)
      assert.are.equal(1, vim.fn.isdirectory(proj.out_dir .. "/chapters"))
      assert.are.equal(0, vim.fn.isdirectory(proj.out_dir .. "/build"))
      assert.are.equal(1, vim.fn.isdirectory(proj.view_dir))
    end)

    it("does not mirror Library or a bundle directory", function()
      local src = make_dir("bundles")
      write_file(src .. "/main.tex", "\\documentclass{article}\n")
      write_file(src .. "/chapters/a.tex", "% chapter\n")
      write_file(src .. "/Library/a.tex", "% library\n")
      write_file(src .. "/Foo.app/a.tex", "% app\n")
      local proj = assert(project.resolve(src .. "/main.tex", {
        engine = "pdflatex",
        out_dir = project.normalize(src .. "-out"),
      }))
      compile.prepare_dirs(proj)
      assert.are.equal(1, vim.fn.isdirectory(proj.out_dir .. "/chapters"))
      assert.are.equal(0, vim.fn.isdirectory(proj.out_dir .. "/Library"))
      assert.are.equal(0, vim.fn.isdirectory(proj.out_dir .. "/Foo.app"))
    end)

    it("treats a scandir type of unknown as a directory when fs_stat says so", function()
      local src = make_dir("unknown-type")
      write_file(src .. "/main.tex", "\\documentclass{article}\n")
      write_file(src .. "/chapters/a.tex", "% chapter\n")
      local saved_next = vim.uv.fs_scandir_next
      vim.uv.fs_scandir_next = function(handle)
        local name, typ = saved_next(handle)
        if name == "chapters" then return name, "unknown" end
        return name, typ
      end
      local proj = assert(project.resolve(src .. "/main.tex", {
        engine = "pdflatex",
        out_dir = project.normalize(src .. "-out"),
      }))
      local ok, err = pcall(compile.prepare_dirs, proj)
      vim.uv.fs_scandir_next = saved_next
      assert.is_true(ok, tostring(err))
      assert.are.equal(1, vim.fn.isdirectory(proj.out_dir .. "/chapters"))
    end)

    it("does not walk when the project directory is home or /", function()
      local src = make_dir("fake-home")
      write_file(src .. "/main.tex", "\\documentclass{article}\n")
      write_file(src .. "/chapters/a.tex", "% chapter\n")
      local proj = assert(project.resolve(src .. "/main.tex", {
        engine = "pdflatex",
        out_dir = project.normalize(src .. "-out"),
      }))
      local scans = 0
      local saved_scan = vim.uv.fs_scandir
      local saved_home = vim.uv.os_homedir
      vim.uv.fs_scandir = function(path)
        scans = scans + 1
        return saved_scan(path)
      end
      vim.uv.os_homedir = function() return proj.dir end
      local ok, err = pcall(compile.prepare_dirs, proj)
      vim.uv.fs_scandir = saved_scan
      vim.uv.os_homedir = saved_home
      assert.is_true(ok, tostring(err))
      assert.are.equal(0, scans)
      assert.are.equal(0, vim.fn.isdirectory(proj.out_dir .. "/chapters"))
      assert.are.equal(1, vim.fn.isdirectory(proj.out_dir))
      assert.are.equal(1, vim.fn.isdirectory(proj.view_dir))

      scans = 0
      vim.uv.fs_scandir = function(path)
        scans = scans + 1
        return saved_scan(path)
      end
      local root_proj = {
        dir = "/",
        out_dir = proj.out_dir .. "-root",
        view_dir = proj.out_dir .. "-root/view",
      }
      ok, err = pcall(compile.prepare_dirs, root_proj)
      vim.uv.fs_scandir = saved_scan
      assert.is_true(ok, tostring(err))
      assert.are.equal(0, scans)
    end)
  end)

  describe("parse_log", function()
    it("keeps the two include errors and drops fatal noise, warnings, and duplicates", function()
      local dir = make_dir("include")
      write_file(dir .. "/main.tex", "\\documentclass{article}\n")
      local root_dir = project.normalize(dir)
      local root_file = root_dir .. "/main.tex"
      local items =
        compile.parse_log(read_file(fixture_dir .. "/include_error.log"), root_dir, root_file)
      assert.are.same({
        {
          filename = root_dir .. "/main.tex",
          lnum = 5,
          text = "I can't write on file `chapters/a.aux'.",
          type = "E",
        },
        {
          filename = root_dir .. "/main.tex",
          lnum = 5,
          text = "Emergency stop.",
          type = "E",
        },
      }, items)
    end)

    it("parses an undefined control sequence from a pdflatex log", function()
      local dir = make_dir("undef")
      write_file(dir .. "/main.tex", "\\documentclass{article}\n")
      local root_dir = project.normalize(dir)
      local root_file = root_dir .. "/main.tex"
      local items =
        compile.parse_log(read_file(fixture_dir .. "/undefined_cs.log"), root_dir, root_file)
      assert.are.equal(1, #items)
      assert.is_not_nil(items[1].text:find("Undefined control sequence", 1, true))
      assert.are.equal(root_dir .. "/main.tex", items[1].filename)
      assert.are.equal(3, items[1].lnum)
      assert.are.equal("E", items[1].type)
    end)

    it("maps a bare bang error onto the given root file at line 1", function()
      local dir = make_dir("bang")
      write_file(dir .. "/thesis.tex", "\\documentclass{article}\n")
      local root_dir = project.normalize(dir)
      local root_file = root_dir .. "/thesis.tex"
      local items =
        compile.parse_log("! LaTeX Error: File 'nope.sty' not found.\n", root_dir, root_file)
      assert.are.equal(0, vim.fn.filereadable(root_dir .. "/main.tex"))
      assert.are.same({
        {
          filename = root_file,
          lnum = 1,
          text = "LaTeX Error: File 'nope.sty' not found.",
          type = "E",
        },
      }, items)
    end)
  end)

  describe("runner", function()
    it("runs one job at a time and queues a single rerun", function()
      local proj = resolved_proj("queue")
      local calls = {}
      local function runner(cmd, opts, on_exit)
        calls[#calls + 1] = { cmd = cmd, opts = opts, on_exit = on_exit }
        return { kill = function() end }
      end
      local compiler = compile.new(proj, {}, runner)
      local dones = 0
      compiler:run(function() dones = dones + 1 end)
      compiler:run(function() dones = dones + 1 end)
      assert.are.equal(1, #calls)
      assert.is_true(compiler:busy())
      assert.are.equal(proj.dir, calls[1].opts.cwd)
      assert.is_true(calls[1].opts.text)
      assert.is_true(calls[1].opts.detach)
      assert.is_true(vim.tbl_contains(calls[1].cmd, "-g"))

      calls[1].on_exit(exit_result(1))
      assert.are.equal(2, #calls)
      assert.is_false(vim.tbl_contains(calls[2].cmd, "-g"))

      calls[2].on_exit(exit_result(1))
      assert.are.equal(0, dones)
      assert.is_true(vim.wait(2000, function() return dones == 2 end))
      assert.is_false(compiler:busy())
    end)

    it("detaches the default runner and cancel signals the process group", function()
      local proj = resolved_proj("detach")
      local saved_system = vim.system
      local saved_kill = vim.uv.kill
      local seen
      local handle_killed
      local signals = {}
      vim.system = function(_, opts)
        seen = opts
        return {
          pid = 4242,
          kill = function() handle_killed = true end,
        }
      end
      vim.uv.kill = function(pid, sig)
        signals[#signals + 1] = { pid = pid, sig = sig }
        return 0
      end
      local ok, err = pcall(function()
        local compiler = compile.new(proj, {})
        compiler:run(function() end)
        assert.is_true(seen.detach)
        assert.is_true(seen.text)
        assert.are.equal(proj.dir, seen.cwd)
        compiler:cancel()
        assert.are.equal(1, #signals)
        assert.are.equal(-4242, signals[1].pid)
        assert.are.equal(15, signals[1].sig)
        assert.is_nil(handle_killed)
        assert.is_false(compiler:busy())
      end)
      vim.system = saved_system
      vim.uv.kill = saved_kill
      if not ok then error(err, 0) end
    end)

    it("cancel kills the job, clears busy, and never calls on_done", function()
      local proj = resolved_proj("cancel")
      local killed
      local on_exit
      local function runner(_, _, cb)
        on_exit = cb
        return {
          kill = function(_, sig) killed = sig end,
        }
      end
      local compiler = compile.new(proj, {}, runner)
      local done = false
      compiler:run(function() done = true end)
      assert.is_true(compiler:busy())
      compiler:cancel()
      assert.are.equal(15, killed)
      assert.is_false(compiler:busy())
      on_exit(exit_result(0))
      flush_schedule()
      assert.is_false(done)
    end)

    it("does not deliver on_done when cancel runs before the scheduled callback", function()
      local proj = resolved_proj("cancel-sched")
      local on_exit
      local function runner(_, _, cb)
        on_exit = cb
        return { kill = function() end }
      end
      local compiler = compile.new(proj, {}, runner)
      local done = false
      compiler:run(function() done = true end)
      on_exit(exit_result(1))
      assert.is_false(done)
      compiler:cancel()
      flush_schedule()
      assert.is_false(done)
    end)

    it("cancel drops a pending rerun", function()
      local proj = resolved_proj("cancel-queue")
      local calls = 0
      local on_exit
      local function runner(_, _, cb)
        calls = calls + 1
        on_exit = cb
        return { kill = function() end }
      end
      local compiler = compile.new(proj, {}, runner)
      local dones = 0
      compiler:run(function() dones = dones + 1 end)
      compiler:run(function() dones = dones + 1 end)
      compiler:cancel()
      assert.are.equal(1, calls)
      assert.is_false(compiler:busy())
      on_exit(exit_result(0))
      flush_schedule()
      assert.are.equal(1, calls)
      assert.are.equal(0, dones)
    end)

    it("recovers when the runner throws before the job starts", function()
      local proj = resolved_proj("throw")
      local calls = 0
      local function runner()
        calls = calls + 1
        if calls == 1 then error("boom", 0) end
        return { kill = function() end }
      end
      local compiler = compile.new(proj, {}, runner)
      local results = {}
      compiler:run(function(got) results[#results + 1] = got end)
      assert.is_false(compiler:busy())
      assert.are.equal(0, #results)
      assert.is_true(vim.wait(2000, function() return #results == 1 end))
      flush_schedule()
      assert.are.equal(1, #results)
      assert.is_false(results[1].ok)
      assert.are.equal(-1, results[1].code)
      assert.are.same({
        {
          filename = proj.root,
          lnum = 1,
          text = "cannot start latexmk: boom",
          type = "E",
        },
      }, results[1].errors)
      compiler:run(function() end)
      assert.are.equal(2, calls)
      assert.is_true(compiler:busy())
    end)

    it("passes -g on the first run only", function()
      local proj = resolved_proj("first")
      local calls = {}
      local function runner(cmd, _, on_exit)
        calls[#calls + 1] = { cmd = cmd, on_exit = on_exit }
        return { kill = function() end }
      end
      local compiler = compile.new(proj, {}, runner)
      compiler:run(function() end)
      assert.is_true(vim.tbl_contains(calls[1].cmd, "-g"))
      calls[1].on_exit(exit_result(1))
      compiler:run(function() end)
      assert.are.equal(2, #calls)
      assert.is_false(vim.tbl_contains(calls[2].cmd, "-g"))
      calls[2].on_exit(exit_result(1))
    end)

    it("snapshots pdf and synctex when latexmk exits 0", function()
      local proj = resolved_proj("ok")
      local on_exit
      local function runner(_, _, cb)
        on_exit = cb
        return { kill = function() end }
      end
      local compiler = compile.new(proj, {}, runner)
      local result
      compiler:run(function(got) result = got end)
      assert.are.equal(1, vim.fn.isdirectory(proj.out_dir))
      assert.are.equal(1, vim.fn.isdirectory(proj.view_dir))
      write_file(proj.pdf, "pdf-bytes")
      write_file(proj.synctex, "synctex-bytes")
      on_exit(exit_result(0))
      assert.is_nil(result)
      assert.is_true(vim.wait(2000, function() return result ~= nil end))
      assert.is_true(result.ok)
      assert.are.equal(0, result.code)
      assert.are.same({}, result.errors)
      assert.are.equal("pdf-bytes", read_file(proj.view_pdf))
      assert.are.equal("synctex-bytes", read_file(proj.view_synctex))
      assert.are.equal(0, vim.fn.filereadable(proj.view_pdf .. ".tmp"))
      assert.are.equal(0, vim.fn.filereadable(proj.view_synctex .. ".tmp"))
      assert.is_false(compiler:busy())
    end)

    it("keeps the previous snapshot when the new synctex is missing", function()
      local proj = resolved_proj("keep-snap")
      write_file(proj.view_pdf, "old-pdf")
      write_file(proj.view_synctex, "old-syn")
      local on_exit
      local function runner(_, _, cb)
        on_exit = cb
        return { kill = function() end }
      end
      local compiler = compile.new(proj, {}, runner)
      local result
      compiler:run(function(got) result = got end)
      write_file(proj.pdf, "new-pdf")
      on_exit(exit_result(0))
      assert.is_nil(result)
      assert.is_true(vim.wait(2000, function() return result ~= nil end))
      assert.is_false(result.ok)
      assert.are.equal(0, result.code)
      assert.are.equal("old-pdf", read_file(proj.view_pdf))
      assert.are.equal("old-syn", read_file(proj.view_synctex))
      assert.are.equal(0, vim.fn.filereadable(proj.view_pdf .. ".tmp"))
      assert.are.equal(0, vim.fn.filereadable(proj.view_synctex .. ".tmp"))
    end)

    it("returns log errors and leaves the snapshot untouched on failure", function()
      local proj = resolved_proj("fail")
      local calls = {}
      local function runner(cmd, _, cb)
        calls[#calls + 1] = { cmd = cmd, on_exit = cb }
        return { kill = function() end }
      end
      local compiler = compile.new(proj, {}, runner)
      local result
      compiler:run(function(got) result = got end)
      local log_path = proj.out_dir .. "/" .. proj.jobname .. ".log"
      write_file(
        log_path,
        "./main.tex:5: I can't write on file `chapters/a.aux'.\n"
          .. "./main.tex:9: I can't write on file `deep/nested/b.aux'.\n"
      )
      calls[1].on_exit(exit_result(12))
      assert.is_nil(result)
      assert.are.equal(2, #calls)
      assert.is_true(vim.tbl_contains(calls[2].cmd, "-g"))
      assert.are.equal(1, vim.fn.isdirectory(proj.out_dir .. "/chapters"))
      assert.are.equal(1, vim.fn.isdirectory(proj.out_dir .. "/deep/nested"))
      calls[2].on_exit(exit_result(12))
      assert.is_true(vim.wait(2000, function() return result ~= nil end))
      assert.are.equal(2, #calls)
      assert.is_false(result.ok)
      assert.are.equal(12, result.code)
      assert.are.equal("I can't write on file `chapters/a.aux'.", result.errors[1].text)
      assert.are.equal(proj.root, result.errors[1].filename)
      assert.are.equal(0, vim.fn.filereadable(proj.view_pdf))
      assert.are.equal(0, vim.fn.filereadable(proj.view_synctex))
    end)

    it("does not walk a home project and retries an aux write once", function()
      local src = make_dir("home-retry")
      write_file(src .. "/main.tex", "\\documentclass{article}\n")
      write_file(src .. "/chapters/a.tex", "% chapter\n")
      local out = project.normalize(src .. "-out")
      local proj =
        assert(project.resolve(src .. "/main.tex", { engine = "pdflatex", out_dir = out }))
      local scans = 0
      local saved_scan = vim.uv.fs_scandir
      local saved_home = vim.uv.os_homedir
      vim.uv.fs_scandir = function(path)
        scans = scans + 1
        return saved_scan(path)
      end
      vim.uv.os_homedir = function() return proj.dir end
      local calls = {}
      local function runner(cmd, _, cb)
        calls[#calls + 1] = { cmd = cmd, on_exit = cb }
        return { kill = function() end }
      end
      local compiler = compile.new(proj, {}, runner)
      local result
      local ok, err = pcall(function()
        compiler:run(function(got) result = got end)
        assert.are.equal(0, scans)
        assert.are.equal(0, vim.fn.isdirectory(proj.out_dir .. "/chapters"))
        write_file(proj.out_dir .. "/main.log", "I can't write on file `chapters/a.aux'.\n")
        calls[1].on_exit(exit_result(1))
        assert.are.equal(1, vim.fn.isdirectory(proj.out_dir .. "/chapters"))
        assert.are.equal(2, #calls)
        assert.is_true(vim.tbl_contains(calls[2].cmd, "-g"))
        assert.are.equal(0, scans)
        calls[2].on_exit(exit_result(1))
        assert.is_true(vim.wait(2000, function() return result ~= nil end))
        assert.are.equal(2, #calls)
        assert.is_false(result.ok)
      end)
      vim.uv.fs_scandir = saved_scan
      vim.uv.os_homedir = saved_home
      if not ok then error(err, 0) end
    end)

    it("reuses the mirror from the first run until the next compiler", function()
      local src = make_dir("mirror-once")
      write_file(src .. "/main.tex", "\\documentclass{article}\n")
      write_file(src .. "/chapters/a.tex", "% chapter\n")
      local out = project.normalize(src .. "-out")
      local proj =
        assert(project.resolve(src .. "/main.tex", { engine = "pdflatex", out_dir = out }))
      local scans = 0
      local saved_scan = vim.uv.fs_scandir
      vim.uv.fs_scandir = function(path)
        scans = scans + 1
        return saved_scan(path)
      end
      local exits = {}
      local function runner(_, _, cb)
        exits[#exits + 1] = cb
        return { kill = function() end }
      end
      local compiler = compile.new(proj, {}, runner)
      local ok, err = pcall(function()
        compiler:run(function() end)
        local after_first = scans
        assert.is_true(after_first > 0)
        assert.are.equal(1, vim.fn.isdirectory(proj.out_dir .. "/chapters"))
        write_file(proj.out_dir .. "/main.log", "no aux path here\n")
        exits[1](exit_result(1))
        write_file(src .. "/newchap/b.tex", "% added later\n")
        compiler:run(function() end)
        assert.are.equal(after_first, scans)
        assert.are.equal(0, vim.fn.isdirectory(proj.out_dir .. "/newchap"))
        local fresh = compile.new(proj, {}, runner)
        fresh:run(function() end)
        assert.is_true(scans > after_first)
        assert.are.equal(1, vim.fn.isdirectory(proj.out_dir .. "/newchap"))
      end)
      vim.uv.fs_scandir = saved_scan
      if not ok then error(err, 0) end
    end)

    it("reports the exit code when a failed log has no parsed errors", function()
      local proj = resolved_proj("empty-log")
      local on_exit
      local function runner(_, _, cb)
        on_exit = cb
        return { kill = function() end }
      end
      local compiler = compile.new(proj, {}, runner)
      local result
      compiler:run(function(got) result = got end)
      local log_path = proj.out_dir .. "/" .. proj.jobname .. ".log"
      write_file(log_path, "This is pdfTeX. No file:line errors here.\n")
      on_exit(exit_result(7))
      assert.is_nil(result)
      assert.is_true(vim.wait(2000, function() return result ~= nil end))
      assert.is_false(result.ok)
      assert.are.equal(7, result.code)
      assert.are.same({
        {
          filename = proj.root,
          lnum = 1,
          text = "latexmk exited 7; see " .. log_path,
          type = "E",
        },
      }, result.errors)
    end)
  end)
end)
