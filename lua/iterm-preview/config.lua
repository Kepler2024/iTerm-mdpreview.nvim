local M = {}

M.defaults = {
  port = "8089",
  split = {
    direction = "right", -- right | left | below | above
  },
  auto_close = true,
  notify_level = vim.log.levels.INFO,
  iterm_app = "iTerm",
  profile = "Browser",
  filetypes = { "markdown" },
  bridge_html = "/tmp/iterm-preview.html",
  custom_script = nil,
  tex = {
    enabled = true,
    filetypes = { "tex", "plaintex" },
    engine = "auto", -- auto | pdflatex | xelatex | lualatex
    latexmk_args = {}, -- extra args appended to the latexmk command
    out_dir = nil, -- nil → stdpath("cache")/iterm-preview/tex/<hash of root path>
    port = 0, -- 0 → OS picks a free port
    forward_sync = true, -- cursor movement scrolls the PDF
    inverse_sync = true, -- double-click in the PDF jumps Neovim
  },
}

local DIRECTIONS = { right = true, left = true, below = true, above = true }
local TEX_ENGINES = { auto = true, pdflatex = true, xelatex = true, lualatex = true }

-- Hand-rolled validation rather than vim.validate(): the table form of
-- vim.validate is deprecated from Neovim 0.11 and will eventually be removed,
-- and the per-argument form does not exist on 0.10. Plain checks work on every
-- supported version and give equally clear messages.
local function check(opts)
  local function bad(field, want, got)
    error(string.format("%s: expected %s, got %s", field, want, type(got)), 0)
  end

  if type(opts.port) ~= "string" and type(opts.port) ~= "number" then
    bad("port", "string|number", opts.port)
  end
  if type(opts.split) ~= "table" then bad("split", "table", opts.split) end
  if DIRECTIONS[opts.split.direction] ~= true then
    error(
      "split.direction: expected one of right|left|below|above, got "
        .. tostring(opts.split.direction),
      0
    )
  end
  if type(opts.auto_close) ~= "boolean" then bad("auto_close", "boolean", opts.auto_close) end
  if type(opts.notify_level) ~= "number" then bad("notify_level", "number", opts.notify_level) end
  if type(opts.iterm_app) ~= "string" then bad("iterm_app", "string", opts.iterm_app) end
  if opts.profile ~= nil and type(opts.profile) ~= "string" then
    bad("profile", "string|nil", opts.profile)
  end
  if type(opts.filetypes) ~= "table" then bad("filetypes", "table", opts.filetypes) end
  if opts.bridge_html ~= nil and type(opts.bridge_html) ~= "string" then
    bad("bridge_html", "string|nil", opts.bridge_html)
  end
  if opts.custom_script ~= nil and type(opts.custom_script) ~= "function" then
    bad("custom_script", "function|nil", opts.custom_script)
  end

  if type(opts.tex) ~= "table" then bad("tex", "table", opts.tex) end
  if type(opts.tex.enabled) ~= "boolean" then bad("tex.enabled", "boolean", opts.tex.enabled) end
  if type(opts.tex.filetypes) ~= "table" then bad("tex.filetypes", "table", opts.tex.filetypes) end
  for i, ft in ipairs(opts.tex.filetypes) do
    if type(ft) ~= "string" then bad("tex.filetypes[" .. i .. "]", "string", ft) end
  end
  if TEX_ENGINES[opts.tex.engine] ~= true then
    error(
      "tex.engine: expected one of auto|pdflatex|xelatex|lualatex, got "
        .. tostring(opts.tex.engine),
      0
    )
  end
  if type(opts.tex.latexmk_args) ~= "table" then
    bad("tex.latexmk_args", "table", opts.tex.latexmk_args)
  end
  for i, arg in ipairs(opts.tex.latexmk_args) do
    if type(arg) ~= "string" then bad("tex.latexmk_args[" .. i .. "]", "string", arg) end
  end
  if opts.tex.out_dir ~= nil and type(opts.tex.out_dir) ~= "string" then
    bad("tex.out_dir", "string|nil", opts.tex.out_dir)
  end
  local port = opts.tex.port
  if type(port) ~= "number" or port ~= math.floor(port) or port < 0 or port > 65535 then
    error(string.format("tex.port: expected integer 0..65535, got %s", tostring(port)), 0)
  end
  if type(opts.tex.forward_sync) ~= "boolean" then
    bad("tex.forward_sync", "boolean", opts.tex.forward_sync)
  end
  if type(opts.tex.inverse_sync) ~= "boolean" then
    bad("tex.inverse_sync", "boolean", opts.tex.inverse_sync)
  end
end

function M.merge(user)
  local opts = vim.tbl_deep_extend("force", vim.deepcopy(M.defaults), user or {})
  check(opts)
  opts.port = tostring(opts.port)
  return opts
end

return M
