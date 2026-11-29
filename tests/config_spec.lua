local config = require("iterm-preview.config")

describe("config.merge", function()
  it("returns defaults when user opts is nil", function()
    local opts = config.merge(nil)
    assert.are.equal("8089", opts.port)
    assert.are.equal("right", opts.split.direction)
    assert.are.equal("Browser", opts.profile)
    assert.is_true(opts.auto_close)
  end)

  it("deep-merges user overrides while preserving siblings", function()
    local opts = config.merge({ split = { direction = "below" } })
    assert.are.equal("below", opts.split.direction)
    assert.are.equal("Browser", opts.profile)
  end)

  it("coerces port to string", function()
    local opts = config.merge({ port = 9000 })
    assert.are.equal("9000", opts.port)
  end)

  it("rejects invalid split direction", function()
    assert.has_error(function() config.merge({ split = { direction = "diagonal" } }) end)
  end)

  it("rejects wrong-typed options", function()
    assert.has_error(function() config.merge({ auto_close = "yes" }) end)
    assert.has_error(function() config.merge({ iterm_app = 42 }) end)
    assert.has_error(function() config.merge({ filetypes = "markdown" }) end)
  end)

  it("accepts a custom_script function", function()
    local opts = config.merge({ custom_script = function(url) return url end })
    assert.is_function(opts.custom_script)
  end)

  it("defaults tex.engine, tex.port, and tex.forward_sync", function()
    local opts = config.merge(nil)
    assert.are.equal("auto", opts.tex.engine)
    assert.are.equal(0, opts.tex.port)
    assert.is_true(opts.tex.forward_sync)
  end)

  it("keeps tex.filetypes when engine is overridden", function()
    local opts = config.merge({ tex = { engine = "xelatex" } })
    assert.are.equal("xelatex", opts.tex.engine)
    assert.are.same({ "tex", "plaintex" }, opts.tex.filetypes)
  end)

  it("rejects an unknown tex.engine", function()
    assert.has_error(
      function() config.merge({ tex = { engine = "context" } }) end,
      "tex.engine: expected one of auto|pdflatex|xelatex|lualatex, got context"
    )
  end)

  it("rejects tex.port below 0 or above 65535", function()
    assert.has_error(function() config.merge({ tex = { port = -1 } }) end)
    assert.has_error(function() config.merge({ tex = { port = 70000 } }) end)
  end)

  it("rejects a string tex.latexmk_args", function()
    assert.has_error(function() config.merge({ tex = { latexmk_args = "-shell-escape" } }) end)
  end)

  it("rejects a numeric tex.out_dir", function()
    assert.has_error(function() config.merge({ tex = { out_dir = 3 } }) end)
  end)

  it("rejects a string tex.enabled", function()
    assert.has_error(function() config.merge({ tex = { enabled = "yes" } }) end)
  end)
end)
