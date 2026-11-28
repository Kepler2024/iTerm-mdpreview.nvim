local synctex = require("iterm-preview.tex.synctex")

-- Appendix samples, verbatim. <src> and <out> are absolute stand-ins; the edit
-- Input keeps the captured "/./" that normalize must collapse.
local SRC = "/Users/harry/synctex-src"
local OUT = "/Users/harry/synctex-out"

local VIEW_STDOUT = ([[
This is SyncTeX command line utility, version 1.5
SyncTeX result begin
Output:<out>/main.pdf
Page:2
x:179.153778
y:168.540710
h:133.768356
v:170.477890
W:343.711060
H:10.046797
before:
offset:-1
middle:
after:
Output:<out>/main.pdf
Page:2
x:280.129425
y:164.925354
...
SyncTeX result end
]]):gsub("<out>", OUT)

local EDIT_STDOUT = ([[
This is SyncTeX command line utility, version 1.5
SyncTeX result begin
Output:<out>/main.pdf
Input:<src>/./chapters/a.tex
Line:1
Column:-1
Offset:0
Context:
SyncTeX result end
]]):gsub("<out>", OUT):gsub("<src>", SRC)

local NO_SYNCTEX = "SyncTeX ERROR: No SyncTeX available…"

describe("tex synctex", function()
  describe("parse_view", function()
    it(
      "returns the first record's page, x, and y",
      function()
        assert.are.same(
          { page = 2, x = 179.153778, y = 168.540710 },
          synctex.parse_view(VIEW_STDOUT)
        )
      end
    )

    it("returns nil for garbage", function() assert.is_nil(synctex.parse_view("garbage")) end)

    it(
      "returns nil for a missing SyncTeX error",
      function() assert.is_nil(synctex.parse_view(NO_SYNCTEX)) end
    )
  end)

  describe("parse_edit", function()
    it(
      "normalises Input and clamps a negative column to zero",
      function()
        assert.are.same({
          file = SRC .. "/chapters/a.tex",
          line = 1,
          col = 0,
        }, synctex.parse_edit(EDIT_STDOUT))
      end
    )

    it("returns nil for garbage", function() assert.is_nil(synctex.parse_edit("garbage")) end)

    it(
      "returns nil for a missing SyncTeX error",
      function() assert.is_nil(synctex.parse_edit(NO_SYNCTEX)) end
    )
  end)

  describe("commands", function()
    it("runs synctex view with a spaced file path as one argument", function()
      local pdf = "/Users/harry/out dir/main.pdf"
      local file = "/Users/harry/my chapter/a.tex"
      local argv, opts
      local done = false
      local got
      synctex.forward(pdf, file, 3, 1, function(result)
        got = result
        done = true
      end, function(cmd, got_opts, on_exit)
        argv = cmd
        opts = got_opts
        on_exit({ code = 0, signal = 0, stdout = VIEW_STDOUT, stderr = "" })
      end)
      assert.are.same({ text = true }, opts)
      assert.are.same({
        "synctex",
        "view",
        "-i",
        "3:1:/Users/harry/my chapter/a.tex",
        "-o",
        "/Users/harry/out dir/main.pdf",
      }, argv)
      assert.is_false(done)
      assert.is_true(vim.wait(1000, function() return done end))
      assert.are.same({ page = 2, x = 179.153778, y = 168.540710 }, got)
    end)

    it("runs synctex edit with a spaced pdf path as one argument", function()
      local pdf = "/Users/harry/out dir/main.pdf"
      local argv, opts
      local done = false
      local got
      synctex.inverse(pdf, 2, 150, 120, function(result)
        got = result
        done = true
      end, function(cmd, got_opts, on_exit)
        argv = cmd
        opts = got_opts
        on_exit({ code = 0, signal = 0, stdout = EDIT_STDOUT, stderr = "" })
      end)
      assert.are.same({ text = true }, opts)
      assert.are.same({
        "synctex",
        "edit",
        "-o",
        "2:150:120:/Users/harry/out dir/main.pdf",
      }, argv)
      assert.is_false(done)
      assert.is_true(vim.wait(1000, function() return done end))
      assert.are.same({
        file = SRC .. "/chapters/a.tex",
        line = 1,
        col = 0,
      }, got)
    end)

    it("calls cb(nil) once, and not synchronously, when the runner throws", function()
      local calls = 0
      local got
      synctex.forward("/tmp/a.pdf", "/tmp/a.tex", 1, 1, function(result)
        calls = calls + 1
        got = result
      end, function() error("ENOENT: synctex") end)
      assert.are.equal(0, calls)
      assert.is_true(vim.wait(1000, function() return calls > 0 end))
      vim.wait(50)
      assert.are.equal(1, calls)
      assert.is_nil(got)
    end)

    it("calls cb once when the runner calls on_exit and then throws", function()
      local calls = 0
      local got
      synctex.forward("/tmp/a.pdf", "/tmp/a.tex", 1, 1, function(result)
        calls = calls + 1
        got = result
      end, function(_, _, on_exit)
        on_exit({ code = 0, signal = 0, stdout = VIEW_STDOUT, stderr = "" })
        error("after on_exit")
      end)
      assert.is_true(vim.wait(1000, function() return calls > 0 end))
      vim.wait(50)
      assert.are.equal(1, calls)
      assert.are.same({ page = 2, x = 179.153778, y = 168.540710 }, got)
    end)
  end)
end)
