if vim.g.loaded_iterm_preview then return end
vim.g.loaded_iterm_preview = 1

local function preview() require("iterm-preview").preview() end

local function stop() require("iterm-preview").stop() end

vim.api.nvim_create_user_command("ItermPreview", preview, {
  desc = "Open a markdown or TeX preview in an iTerm browser split",
})

vim.api.nvim_create_user_command("ItermPreviewStop", stop, {
  desc = "Close the iTerm preview split and stop the preview server",
})

-- Back-compat aliases. Same functions as :ItermPreview / :ItermPreviewStop,
-- so they follow filetype dispatch (markdown or TeX) rather than markdown only.
vim.api.nvim_create_user_command("ItermMdPreview", preview, {
  desc = "Open a markdown or TeX preview in an iTerm browser split",
})

vim.api.nvim_create_user_command("ItermMdPreviewStop", stop, {
  desc = "Close the iTerm preview split and stop the preview server",
})
