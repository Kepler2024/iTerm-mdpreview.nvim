local project = require("iterm-preview.tex.project")

local parents = {}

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

describe("tex project", function()
  after_each(function()
    for _, parent in ipairs(parents) do
      vim.fn.delete(parent, "rf")
    end
    parents = {}
  end)

  describe("normalize", function()
    it(
      "collapses dot segments and repeated slashes",
      function() assert.are.equal("/a/b/c", project.normalize("/a/./b//c/")) end
    )
  end)

  describe("find_root", function()
    it("returns a root file that has documentclass and no magic comment", function()
      local dir = make_dir("rootfile")
      local file = dir .. "/main.tex"
      write_file(file, "\\documentclass{article}\n")
      local root, err = project.find_root(file)
      assert.is_nil(err)
      assert.are.equal(file, root)
    end)

    it("follows a first-line % !TEX root comment", function()
      local dir = make_dir("magic")
      write_file(dir .. "/main.tex", "\\documentclass{article}\n")
      local chapter = dir .. "/chapters/a.tex"
      write_file(chapter, "% !TEX root = ../main.tex\n")
      local root, err = project.find_root(chapter)
      assert.is_nil(err)
      assert.are.equal(dir .. "/main.tex", root)
    end)

    it("errors when the magic root has no documentclass", function()
      local dir = make_dir("badmagic")
      write_file(dir .. "/main.tex", "% not a document\n")
      local chapter = dir .. "/chapters/a.tex"
      write_file(chapter, "% !TEX root = ../main.tex\n")
      local root, err = project.find_root(chapter)
      assert.is_nil(root)
      assert.is_not_nil(err:find("% !TEX root", 1, true))
    end)

    it("rejects a chapter whose only documentclass is commented out", function()
      local dir = make_dir("commented-class")
      local file = dir .. "/chapter.tex"
      write_file(file, "% \\documentclass{article}\n")
      local root, err = project.find_root(file)
      assert.is_nil(root)
      assert.is_not_nil(err:find("% !TEX root", 1, true))
    end)

    it("appends .tex when the magic root has no extension", function()
      local dir = make_dir("root-no-ext")
      write_file(dir .. "/main.tex", "\\documentclass{article}\n")
      local chapter = dir .. "/chapters/a.tex"
      write_file(chapter, "% !TEX root = ../main\n")
      local root, err = project.find_root(chapter)
      assert.is_nil(err)
      assert.are.equal(dir .. "/main.tex", root)
    end)

    it("names a missing magic root instead of asking for one", function()
      local dir = make_dir("root-missing")
      local chapter = dir .. "/chapters/a.tex"
      write_file(chapter, "% !TEX root = ../missing.tex\n")
      local root, err = project.find_root(chapter)
      assert.is_nil(root)
      assert.is_truthy(err:find("TeX root ", 1, true))
      assert.is_truthy(err:find("missing.tex", 1, true))
      assert.is_truthy(err:find(chapter, 1, true))
      assert.is_nil(err:find("add `% !TEX root", 1, true))
    end)

    it("ignores a root magic comment past the first 20 lines", function()
      local dir = make_dir("late-magic")
      local lines = { "\\documentclass{article}" }
      for i = 2, 20 do
        lines[i] = "% pad"
      end
      lines[21] = "% !TEX root = ../other.tex"
      local file = dir .. "/main.tex"
      write_file(file, table.concat(lines, "\n") .. "\n")
      write_file(dir .. "/other.tex", "\\documentclass{article}\n")
      local root, err = project.find_root(file)
      assert.is_nil(err)
      assert.are.equal(file, root)
    end)
  end)

  describe("detect_engine", function()
    local function fixture(name, contents, rc)
      local dir = make_dir(name)
      local root = dir .. "/main.tex"
      write_file(root, contents)
      if rc then write_file(dir .. "/.latexmkrc", rc) end
      return root
    end

    it("reads % !TEX program case-insensitively", function()
      local root = fixture("program", "% !TEX program = XeLaTeX\n\\documentclass{article}\n")
      assert.are.equal("xelatex", project.detect_engine(root, "auto"))
    end)

    it("reads % !TEX TS-program", function()
      local root = fixture("ts-program", "% !TEX TS-program = lualatex\n")
      assert.are.equal("lualatex", project.detect_engine(root, "auto"))
    end)

    it("returns rc when .latexmkrc is present", function()
      local root = fixture("rc", "\\documentclass{article}\n", "# rc\n")
      assert.are.equal("rc", project.detect_engine(root, "auto"))
    end)

    it("selects xelatex when the preamble loads fontspec", function()
      local root = fixture("fontspec", "\\documentclass{article}\n\\usepackage{fontspec}\n")
      assert.are.equal("xelatex", project.detect_engine(root, "auto"))
    end)

    it("selects xelatex when the preamble loads xeCJK", function()
      local root = fixture("xecjk", "\\documentclass{article}\n\\usepackage{xeCJK}\n")
      assert.are.equal("xelatex", project.detect_engine(root, "auto"))
    end)

    it("ignores usepackage hidden in a comment", function()
      local spaced =
        fixture("comment-fontspec", "\\documentclass{article}\n% \\usepackage{fontspec}\n")
      assert.are.equal("pdflatex", project.detect_engine(spaced, "auto"))
      local tight = fixture("comment-xecjk", "\\documentclass{article}\n%\\usepackage{xeCJK}\n")
      assert.are.equal("pdflatex", project.detect_engine(tight, "auto"))
    end)

    it("reads a package that sits before a trailing comment", function()
      local root =
        fixture("pkg-comment", "\\documentclass{article}\n\\usepackage{fontspec} % comment\n")
      assert.are.equal("xelatex", project.detect_engine(root, "auto"))
    end)

    it("does not treat an escaped percent as a comment", function()
      local root =
        fixture("escaped-pct", "\\documentclass{article}\n50\\% \\usepackage{fontspec}\n")
      assert.are.equal("xelatex", project.detect_engine(root, "auto"))
    end)

    it("defaults a plain project to pdflatex", function()
      local root =
        fixture("plain", "\\documentclass{article}\n\\begin{document}\nHi\\end{document}\n")
      assert.are.equal("pdflatex", project.detect_engine(root, "auto"))
    end)

    it("lets a configured engine win over magic, latexmkrc, and fontspec", function()
      local root = fixture(
        "override",
        "% !TEX program = XeLaTeX\n\\documentclass{article}\n\\usepackage{fontspec}\n",
        "# rc\n"
      )
      assert.are.equal("lualatex", project.detect_engine(root, "lualatex"))
    end)

    it("prefers a program magic comment over latexmkrc and fontspec", function()
      local root =
        fixture("order-magic", "% !TEX program = lualatex\n\\usepackage{fontspec}\n", "# rc\n")
      assert.are.equal("lualatex", project.detect_engine(root, "auto"))
    end)

    it("prefers latexmkrc over fontspec", function()
      local root = fixture("order-rc", "\\usepackage{fontspec}\n", "# rc\n")
      assert.are.equal("rc", project.detect_engine(root, "auto"))
    end)

    it("ignores fontspec after begin{document}", function()
      local root = fixture(
        "after-begin",
        "\\documentclass{article}\n\\begin{document}\n\\usepackage{fontspec}\n\\end{document}\n"
      )
      assert.are.equal("pdflatex", project.detect_engine(root, "auto"))
    end)

    it("selects xelatex for a ctex class or package", function()
      assert.are.equal(
        "xelatex",
        project.detect_engine(fixture("ctexart", "\\documentclass{ctexart}\n"), "auto")
      )
      assert.are.equal(
        "xelatex",
        project.detect_engine(
          fixture("ctexbook", "\\documentclass[UTF8,a4paper]{ctexbook}\n"),
          "auto"
        )
      )
      assert.are.equal(
        "xelatex",
        project.detect_engine(fixture("ctexrep", "\\documentclass{ctexrep}\n"), "auto")
      )
      assert.are.equal(
        "xelatex",
        project.detect_engine(fixture("ctexbeamer", "\\documentclass{ctexbeamer}\n"), "auto")
      )
      assert.are.equal(
        "xelatex",
        project.detect_engine(fixture("ctex-pkg", "\\usepackage{ctex}\n"), "auto")
      )
      assert.are.equal(
        "xelatex",
        project.detect_engine(fixture("ctex-list", "\\usepackage{amsmath,ctex,geometry}\n"), "auto")
      )
    end)

    it("lets magic, latexmkrc, and a configured engine win over ctex", function()
      assert.are.equal(
        "pdflatex",
        project.detect_engine(
          fixture("ctex-magic", "% !TEX program = pdflatex\n\\documentclass{ctexart}\n"),
          "auto"
        )
      )
      assert.are.equal(
        "rc",
        project.detect_engine(fixture("ctex-rc", "\\documentclass{ctexart}\n", "# rc\n"), "auto")
      )
      assert.are.equal(
        "lualatex",
        project.detect_engine(fixture("ctex-cfg", "\\documentclass{ctexart}\n"), "lualatex")
      )
    end)

    it("ignores a program magic comment past the first 20 lines", function()
      local lines = {}
      for i = 1, 20 do
        lines[i] = "% pad"
      end
      lines[21] = "% !TEX program = xelatex"
      local root = fixture("engine-line-21", table.concat(lines, "\n") .. "\n")
      assert.are.equal("pdflatex", project.detect_engine(root, "auto"))
    end)
  end)

  describe("resolve", function()
    it("builds paths for a project whose directory name has spaces", function()
      local dir = make_dir("论文 草稿")
      local main = dir .. "/main.tex"
      write_file(main, "\\documentclass{article}\n\\begin{document}\n草稿\\end{document}\n")
      local proj, err = project.resolve(main, { engine = "auto" })
      assert.is_nil(err)
      assert.are.equal(main, proj.root)
      assert.are.equal(dir, proj.dir)
      assert.are.equal("main", proj.jobname)
      assert.are.equal("pdflatex", proj.engine)
      local hash = vim.fn.sha256(main):sub(1, 12)
      assert.are.equal(hash, proj.out_dir:sub(-#hash))
      assert.are.equal(vim.fn.stdpath("cache") .. "/iterm-preview/tex/" .. hash, proj.out_dir)
      assert.are.equal(proj.out_dir .. "/main.pdf", proj.pdf)
      assert.are.equal(proj.out_dir .. "/main.synctex.gz", proj.synctex)
      assert.are.equal(proj.out_dir .. "/view", proj.view_dir)
      assert.are.equal(proj.out_dir .. "/view/main.pdf", proj.view_pdf)
      assert.are.equal(proj.out_dir .. "/view/main.synctex.gz", proj.view_synctex)
    end)

    it("honours tex_opts.out_dir", function()
      local dir = make_dir("论文 草稿")
      local main = dir .. "/main.tex"
      write_file(main, "\\documentclass{article}\n")
      local proj, err = project.resolve(main, { engine = "auto", out_dir = "/tmp/x" })
      assert.is_nil(err)
      assert.are.equal("/tmp/x", proj.out_dir)
      assert.are.equal("/tmp/x/view/main.pdf", proj.view_pdf)
    end)

    it("asks to save when the file path is empty", function()
      local proj, err = project.resolve("", { engine = "auto" })
      assert.is_nil(proj)
      assert.is_not_nil(err:find("save", 1, true))
    end)
  end)

  describe("contains", function()
    it("matches files under the project dir and rejects a prefixed sibling", function()
      local dir = make_dir("论文 草稿")
      local main = dir .. "/main.tex"
      write_file(main, "\\documentclass{article}\n")
      local proj = project.resolve(main, { engine = "auto" })
      assert.is_true(project.contains(proj, dir .. "/chapters/a.tex"))
      assert.is_false(project.contains(proj, dir .. "-other/a.tex"))
    end)
  end)
end)
