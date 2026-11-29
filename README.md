<div align="center">

<picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://img.harrykepler.com/logo/logo-large-dark.png" />
    <source media="(prefers-color-scheme: light)" srcset="https://img.harrykepler.com/logo/logo_large_light.png" />
    <img src="https://img.harrykepler.com/logo/logo_large_light.png" alt="KK logo" width="130" />
</picture>

# iterm-preview.nvim

Live Markdown and LaTeX preview that renders **inside your terminal** !

![CI](https://github.com/Kepler2024/iTerm-preview.nvim/actions/workflows/ci.yml/badge.svg)
![Neovim](https://img.shields.io/badge/Neovim-0.10%2B-57A143?logo=neovim&logoColor=white)
![macOS](https://img.shields.io/badge/macOS-13%2B-000000?logo=apple&logoColor=white)
![License](https://img.shields.io/badge/license-MIT-blue.svg)

</div>

`:MarkdownPreview` is great, until it throws a browser window onto your desktop and your tidy
terminal workflow falls apart. This plugin hijacks the preview hand-off from
[`iamcco/markdown-preview.nvim`](https://github.com/iamcco/markdown-preview.nvim) and routes it into a
right-hand **iTerm2 browser pane** instead. Same live reload, same renderer, but minus the window juggling.

Full `.tex` documents preview in the same pane too: compiled by `latexmk`, refreshed on save, with
SyncTeX jumps in both directions. See [TeX preview](#tex-preview).

<p align="center">
  <img src="assets/preview.gif" alt="Neovim on the left, live Markdown preview in an iTerm2 browser split on the right" width="100%"><br>
  <sub>Neovim on the left, the live preview in an iTerm2 browser split on the right.</sub>
</p>

---

## Showcase

<table>
  <tr>
    <td align="center" width="50%">
      <img src="assets/live-editing.gif" alt="Edits in Neovim reflected live in the preview pane" width="100%"><br>
      <sub><b>Live editing</b> -- type in Neovim, the preview updates instantly.</sub>
    </td>
    <td align="center" width="50%">
      <img src="assets/scroll-in-neovim.gif" alt="Scrolling in Neovim keeps the preview in sync" width="100%"><br>
      <sub><b>Scroll sync</b> -- move through the buffer and the preview follows.</sub>
    </td>
  </tr>
  <tr>
    <td align="center" width="50%">
      <img src="assets/scroll.gif" alt="Scrolling the preview pane" width="100%"><br>
      <sub><b>Scroll the preview</b> -- read long docs right in the split.</sub>
    </td>
    <td align="center" width="50%">
      <img src="assets/stop.gif" alt="Stopping the preview closes the pane and server" width="100%"><br>
      <sub><b>Clean teardown</b> -- close the pane and the server.</sub>
    </td>
  </tr>
</table>

---

## Why you'll like it

- 🪟 **No more stray browser windows.** The preview is a pane, not an app you have to alt-tab to.
- 🎯 **Focus stays in Neovim.** The split opens, then hands the keyboard right back to your editor.
- 🧲 **It travels with your terminal.** Move iTerm across Spaces, go full-screen, tile it, and the preview
  comes along, because it *is* iTerm.
- 🧹 **It cleans up after itself.** `:ItermMdPreviewStop`, or just closing the markdown buffer,
  closes the pane *and* stops the preview server. No orphaned tabs, no zombie node processes.

---

## Requirements

| | |
|---|---|
| OS | macOS 13+ |
| iTerm2 | **3.5.0+** 
| Neovim | 0.10+ 
| Dependency | [`iamcco/markdown-preview.nvim`](https://github.com/iamcco/markdown-preview.nvim) |
| TeX (optional) | [MacTeX](https://tug.org/mactex/): `latexmk` and `synctex` on `PATH`, only for `.tex` preview |
 

---

## Install

### lazy.nvim

```lua
{
  "Kepler2024/iTerm-preview.nvim",
  dependencies = {
    { "iamcco/markdown-preview.nvim", build = "cd app && npm install" },
  },
  ft = "markdown",
  opts = {}, -- defaults work out of the box once the iTerm profile exists
}
```

### packer.nvim

```lua
use {
  "Kepler2024/iTerm-preview.nvim",
  requires = { { "iamcco/markdown-preview.nvim", run = "cd app && npm install" } },
  config = function() require("iterm-preview").setup() end,
}
```

### vim-plug

```vim
Plug 'iamcco/markdown-preview.nvim', { 'do': 'cd app && npm install' }
Plug 'Kepler2024/iTerm-preview.nvim'

" then, after plugins load:
lua require('iterm-preview').setup()
```

---

## One-time iTerm profile setup

The preview pane is just an iTerm **Browser-type** profile. You create it once:

1. **iTerm → Settings → Profiles → `+`** (create new profile).
2. Set **Profile Type → Browser**.
3. Name it **`Browser`** (default).
4. Under **Initial URL**, paste this exact value, with no trailing space or period:

   ```
   file:///tmp/iterm-preview.html
   ```

5. Run **`:checkhealth iterm-preview`** to confirm the profile URL matches.

First `:ItermMdPreview` triggers a one-time macOS Automation prompt. Click **OK** to let your
terminal drive iTerm.

> Not sure you got step 4 right? `:checkhealth iterm-preview` reads the URL your profile
> actually has, compares it to the one the plugin needs, and if they differ it prints the
> exact value to paste. A stray trailing space or period is the usual culprit behind a
> blank pane that never loads.

---

## Usage

```vim
:ItermPreview          " preview the current markdown or TeX buffer in an iTerm split
:ItermPreviewStop      " close the pane and stop the server
```

Keymaps Config:
```lua
vim.keymap.set("n", "<leader>mp", "<cmd>ItermPreview<cr>",     { desc = "Preview in iTerm (markdown / TeX)" })
vim.keymap.set("n", "<leader>ms", "<cmd>ItermPreviewStop<cr>", { desc = "Stop iTerm preview" })
```

| Command | What it does |
|---|---|
| `:ItermPreview` | **Open** the preview in an iTerm split: markdown via mkdp, TeX via latexmk (the command to reach for) |
| `:ItermPreviewStop` | **Close** the split *and* stop the preview server (and any running TeX build) |
| `:ItermMdPreview` / `:ItermMdPreviewStop` | Aliases of the two above, kept for existing configs |
| `:MarkdownPreview` | Alias: mkdp's own command, transparently rerouted into the split |
| `:MarkdownPreviewStop` | Alias: overridden so it closes the split *and* stops the server |
| `:checkhealth iterm-preview` | Diagnose platform, iTerm version, automation permission, profile wiring |

---

## TeX preview

Full `.tex` documents preview in the same split, compiled by a real TeX engine — not KaTeX, not a
lossy TeX→HTML conversion. You see exactly the PDF `latexmk` produces.

```vim
:ItermPreview          " in a .tex buffer: compile with latexmk and show the PDF in the split
:ItermPreviewStop      " close the split, stop the server, kill a running build
```

| | |
|---|---|
| **Refresh** | Every `:w` of a file in the document (`.tex`, `.bib`, `.sty`, `.cls` under the main file's folder) recompiles. The pane reloads in place and then follows your cursor (with `tex.forward_sync = false` it keeps the page you were reading). |
| **Errors** | Go to their own quickfix list (`:copen`), titled `iterm-preview: latexmk`. Your other quickfix lists are left alone. The last good PDF stays on screen with a red banner until the next successful build. |
| **Cursor → PDF** | Moving the cursor scrolls the PDF to the matching spot (SyncTeX). |
| **PDF → cursor** | Double-click in the PDF: Neovim jumps to that source line and the keyboard goes back to Neovim. |
| **Multi-file** | Put `% !TEX root = main.tex` in the first 20 lines of each chapter. Closing one chapter's buffer keeps the preview; it ends when the last buffer of the document is closed. |
| **Engine** | `% !TEX program = xelatex` (or `lualatex`, `pdflatex`) in the main file wins; otherwise a `latexmkrc` in the folder is respected; otherwise `fontspec`, `xeCJK`, `ctex` or a `ctexart`/`ctexbook`/… class selects XeLaTeX; otherwise pdfLaTeX. |
| **Build files** | Go to Neovim's cache dir (`stdpath("cache")/iterm-preview/tex/…`), never next to your sources. |

Compiling takes a second or more, so TeX refreshes on save rather than while you type. It needs
[MacTeX](https://tug.org/mactex/) (`latexmk` and `synctex` on `PATH`; without them `:ItermPreview` says so
and markdown keeps working); the viewer is a bundled copy
of [PDF.js](https://mozilla.github.io/pdf.js/) and works offline. No extra iTerm setup: it uses the
same Browser profile as markdown.

---

## Configuration

Everything below is the default; call `setup()` with only what you want to change.

```lua
require("iterm-preview").setup({
  port = "8089",                              -- mkdp HTTP server port
  split = {
    direction = "right",                      -- right | left | below | above
  },
  auto_close = true,                          -- close the pane when the previewed buffer is closed
  notify_level = vim.log.levels.INFO,
  iterm_app = "iTerm",                        -- AppleScript application name
  profile = "Browser",                        -- iTerm Browser-type profile name
  filetypes = { "markdown" },                 -- forwarded to g:mkdp_filetypes
  bridge_html = "/tmp/iterm-preview.html",  -- meta-refresh bridge; must match the profile's Custom URL
  custom_script = nil,                        -- function(url) -> AppleScript string (full escape hatch)
  tex = {
    enabled = true,
    filetypes = { "tex", "plaintex" },        -- chapters without \documentclass are "plaintex"
    engine = "auto",                          -- auto | pdflatex | xelatex | lualatex
    latexmk_args = {},                        -- extra latexmk args, e.g. { "-shell-escape" }
    out_dir = nil,                            -- nil → stdpath("cache")/iterm-preview/tex/<hash>
    port = 0,                                 -- viewer server port; 0 → pick a free one
    forward_sync = true,                      -- cursor movement scrolls the PDF
    inverse_sync = true,                      -- double-click in the PDF jumps Neovim
  },
})
```

---

## Special thanks

With thanks to the projects this plugin plugs into:

- **[markdown-preview.nvim](https://github.com/iamcco/markdown-preview.nvim)** for the Markdown rendering and live reload.
- **[iTerm2](https://iterm2.com/)** (3.5+) for the Browser-type split the preview runs in.
- **[PDF.js](https://mozilla.github.io/pdf.js/)** (bundled, Apache-2.0) for rendering the TeX preview.
- **[latexmk](https://ctan.org/pkg/latexmk)** and **[SyncTeX](https://github.com/jlaurens/synctex)** for building TeX and jumping between source and PDF.

## Buy me a coffee

If this plugin saves you some alt-tabbing, consider buying me a coffee. Thank you! ☕

<p align="center">
  <img src="assets/donate.png" alt="Donate via PayPal, WeChat, or Alipay" width="100%">
</p>

---

## License

[MIT](./LICENSE).
