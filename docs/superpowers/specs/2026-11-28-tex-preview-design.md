# TeX preview in the iTerm pane — design

Status: draft for approval · 2026-11-28 · branch `feat/tex-preview`

## Intent

Today the plugin routes `markdown-preview.nvim` (mkdp) into a right-hand iTerm2 Browser pane so the
preview never leaves the terminal. The owner wants **full `.tex` documents** previewed the same way:
same pane, same commands, same teardown, rendered by a real TeX engine (not KaTeX, not a lossy
TeX→HTML conversion). The point of the plugin is "no stray windows"; vimtex + Skim already compiles
TeX well but opens a separate window, which is exactly what this plugin exists to avoid.

Scope agreed with the owner: **tier 2** — save-to-refresh with position kept, compile errors in
Neovim, and SyncTeX in both directions (cursor → PDF, PDF → cursor). Delivered as one PR.

## Goals

1. `:ItermPreview` in a `tex` buffer compiles the document with `latexmk` and shows the PDF in the
   same iTerm split the markdown preview uses.
2. Every `:w` of a file belonging to the document recompiles; the pane reloads **without jumping
   back to page 1**.
3. Compile errors land in the quickfix list; the last good PDF stays visible; the pane shows a small
   error banner until the next successful build.
4. Forward sync: moving the cursor in Neovim scrolls the PDF to the matching spot (like mkdp's
   scroll sync).
5. Inverse sync: double-clicking in the PDF moves Neovim's cursor to the matching source line and
   gives keyboard focus back to the Neovim pane.
6. `:ItermPreviewStop`, closing the previewed buffer (`auto_close`), and switching to a markdown
   preview all tear down the TeX side completely (pane, server, running `latexmk`, autocmds).
7. Markdown behaviour is unchanged.

## Non-goals

- Recompiling while typing (tier 3). Compile is on save only.
- Builders other than `latexmk` (tectonic, arara, raw `xelatex` loops).
- `-shell-escape` / minted by default (users can add it via `tex.latexmk_args`).
- Text selection/copy in the PDF, search inside the PDF, annotations.
- More than one preview at a time (the single-preview model stays).
- vimtex integration; Linux/Windows.

## Anti-goals (failure even if it "works")

- Any regression in markdown preview or in the two invariants in `CONTRIBUTING.md`.
- New runtime dependencies beyond MacTeX (no Node, Python, or Homebrew tools required).
- Loading anything from the network at runtime; the viewer must work offline.
- Writing build artifacts (`.aux`, `.log`, `.pdf`, …) into the user's source tree by default.
- Leaving keyboard focus in the browser pane after opening the preview or after an inverse jump.
- Anything reachable from other local web pages: the HTTP server binds `127.0.0.1` only and every
  route sits behind a per-session random token.

## Constraints (verified on the owner's Mac)

- macOS 26.4, iTerm2 Browser profile (WebKit), Neovim 0.12.2 (plugin supports 0.10+), MacTeX with
  `latexmk` 4.86a, `xelatex`, `lualatex`, `synctex` on PATH via `/Library/TeX/texbin`.
- iTerm's AppleScript cannot navigate an existing Browser session to a new URL. The pane is opened
  via the existing meta-refresh bridge (`iterm.lua: write_bridge`) and **after that the page must
  update itself** — so reloads and sync are pushed from Neovim over Server-Sent Events.
- CI runs `make test` on `macos-latest` **without TeX installed** and lint on Ubuntu
  (`stylua --check`, `luacheck`). Tests that need `latexmk`/`synctex` must `pending()` when the
  binary is missing.
- Neovim's `ITERM_SESSION_ID` env var (`w0t7p0:<UUID>`) identifies the Neovim pane; the UUID part
  is what AppleScript's `id of session` returns. `tell <session> to select` is already how
  `open_split.applescript` hands focus back to Neovim (covered by the existing QA row), so the
  same verb is used to return focus after an inverse jump.
- **No new iTerm setup.** TeX uses the same Browser profile and the same meta-refresh bridge (or
  `custom_script`) as markdown. The bridge only redirects; the viewer page itself is served over
  `http://127.0.0.1:<port>/<token>/`, so its `fetch`/`EventSource` calls are same-origin — the
  same situation mkdp's page is in today.

Verified by probe on the owner's Mac (latexmk 4.86a, SyncTeX 1.5):

- `latexmk -outdir=<dir outside the source>` does **not** create subdirectories for `\include`d
  files: `./main.tex:5: I can't write on file 'chapters/a.aux'` → fatal. Pre-creating
  `<out_dir>/chapters/` fixes it.
- After a failed run, latexmk replays the old error with "Nothing to do … gave an error in previous
  invocation" until a source file changes. Passing `-g` forces a real run.
- `synctex view`/`edit` work against a **copy** of the PDF + `.synctex.gz` placed together in
  another directory (input paths inside the synctex file are absolute).
- `synctex edit` reports `Input:<root dir>/./chapters/a.tex` — the `/./` must be normalised.
- Log errors with `-file-line-error` look like `./main.tex:5: <message>` (relative to the root
  dir, `./` prefix); latexmk also emits `./main.tex:5:  ==> Fatal error occurred, no output PDF
  file produced!`, which is noise and must be dropped.
- A clean 2-file article compiles in ~1 s with pdflatex.

## Approaches considered

| | Approach | Verdict |
|---|---|---|
| **A** | Shared pane layer + new TeX backend: `latexmk` → PDF; a tiny HTTP+SSE server inside Neovim (`vim.uv`) serves a PDF.js viewer page; SyncTeX via the `synctex` CLI. | **Chosen.** Keeps exact TeX output, no new runtime deps, reuses all pane/lifecycle code, and the push channel needed for reload also carries sync. |
| B | Point the pane straight at the PDF (`file://…/doc.pdf`), WebKit's built-in viewer. | Rejected: reload resets to page 1, no scroll API → no forward sync, no click events → no inverse sync. |
| C | Convert `.tex` → HTML with `make4ht` and display it like markdown. | Rejected: lossy (custom layouts, TikZ, templates break), and still runs TeX, so not faster. Defeats "full .tex". |
| D | One engine for both (markdown via pandoc→TeX→PDF). | Rejected: kills markdown's instant live preview and mermaid etc. |
| — | Server via `python3 -m http.server` or mkdp's Node server. | Rejected: extra runtime / coupling to mkdp internals; neither does SSE push for us. |

## Design

### User-facing surface

Commands (filetype dispatch):

| Command | Behaviour |
|---|---|
| `:ItermPreview` | markdown buffer → existing mkdp path; `tex` buffer → TeX backend; else actionable error. |
| `:ItermPreviewStop` | Stop whichever backend is active; close the pane. |
| `:ItermMdPreview` / `:ItermMdPreviewStop` | Kept as aliases of the two above (back-compat). |
| `:MarkdownPreview` / `:MarkdownPreviewStop` | Unchanged. |

New config block (defaults shown):

```lua
tex = {
  enabled = true,
  filetypes = { "tex" },
  engine = "auto",       -- auto | pdflatex | xelatex | lualatex
  latexmk_args = {},     -- extra args appended to the latexmk command
  out_dir = nil,         -- nil → stdpath("cache")/iterm-preview/tex/<hash of root path>
  port = 0,              -- 0 → OS picks a free port
  forward_sync = true,   -- cursor movement scrolls the PDF
  inverse_sync = true,   -- double-click in the PDF jumps Neovim
},
```

Validation follows the existing hand-rolled style in `config.lua` (no `vim.validate` table form).

### Module layout

```
lua/iterm-preview/
  init.lua            modified: dispatch, backend-aware open_url/stop, new commands wiring
  state.lua           modified: + backend ("markdown" | "tex")
  config.lua          modified: + tex block + validation
  health.lua          modified: + TeX section
  iterm.lua           modified: + focus_session(session_uuid, opts)
  mkdp.lua            unchanged
  tex/init.lua        TeX backend: start(buf, opts, open_url), stop(), is_active()
  tex/project.lua     root / engine / out_dir / pdf path detection (pure where possible)
  tex/compile.lua     latexmk runner, queueing, log → quickfix parser
  tex/synctex.lua     forward / inverse via `synctex` CLI + output parsers
  tex/server.lua      vim.uv HTTP + SSE server
plugin/iterm-preview.lua   modified: :ItermPreview, :ItermPreviewStop, aliases
scripts/focus_session.applescript   new
viewer/index.html, viewer/viewer.js, viewer/viewer.css    new (PDF.js front end)
viewer/vendor/pdfjs/  pdf.min.mjs, pdf.worker.min.mjs, LICENSE   vendored, pinned
tests/…_spec.lua      new specs per module (see Testing)
```

### Lifecycle (TeX)

1. `:ItermPreview` in a tex buffer → `tex.start(buf, opts, open_url)`:
   resolve project → start server (token = 16 random bytes hex) → register autocmds →
   kick off first compile → call `open_url(srv.url, "tex")` immediately (the viewer shows
   "Compiling…" until the first `reload`).
2. `init.open_url(url, backend)`: if a session exists, close its pane **and stop its backend**
   (tex → `tex.stop()`, markdown → `mkdp#util#stop_preview`), then open the split as today and
   record `state.set(session_id, url, buf, backend)`. mkdp's vimscript callback passes no backend →
   default `"markdown"`.
3. `BufWritePost` on `*.tex,*.bib,*.sty,*.cls` whose path is under the project root dir →
   `compile.run`. At most one `latexmk` at a time; a save during a compile queues **one** rerun.
   Bibliographies are incidental: latexmk runs bibtex/biber itself; saving a `.bib` recompiles.
4. Compile done:
   - success → copy `jobname.pdf` and `jobname.synctex.gz` into `out_dir/view/` (the
     **snapshot**), bump `version`, broadcast `reload {version}`, clear the quickfix list we own,
     broadcast `status {ok}`, then (if `forward_sync`) send a `sync` for the current cursor.
   - failure → set quickfix (title `iterm-preview: latexmk`), `log.warn("N errors — :copen")`,
     broadcast `status {error, message=<first error>}`; do **not** touch the snapshot.
   The server serves, and SyncTeX queries, **only the snapshot**, so the pane and sync always agree
   with each other even when the latest build failed or left a partial PDF in `out_dir`.
5. `stop()` → kill running `latexmk`, `broadcast("bye")`, stop server, delete the TeX autocmd
   group, close pane, `state.clear()`. Markdown's `:MarkdownPreviewStop` overrides and its augroup
   are left exactly as they are.
6. **auto_close for TeX**: the session ends when the last loaded `tex` buffer under the root dir
   is wiped/deleted — not merely the buffer the preview was started from — so `:bd` on one
   chapter of a multi-file document does not kill the preview. (Markdown keeps its current
   originating-buffer rule.)

### Project detection (`tex/project.lua`)

- **Root**: first 20 lines of the current file, `%\s*!T[Ee]X\s+root\s*=\s*(.-)%s*$` resolved
  relative to the file's dir; else the file itself. If the resolved root has no `\documentclass`,
  error out with "this looks like a subfile; add `% !TEX root = main.tex`".
- **Engine** (`engine = "auto"`), first match wins:
  1. root's first 20 lines: `% !TEX program = <x>` or `% !TEX TS-program = <x>` (x ∈
     pdflatex/xelatex/lualatex, case-insensitive);
  2. `latexmkrc` or `.latexmkrc` in the root dir → pass **no** engine flag (respect the rc);
  3. preamble (up to `\begin{document}`) loads `fontspec` or `xeCJK` → xelatex;
  4. pdflatex.
- **out_dir**: `opts.tex.out_dir` or `stdpath("cache") .. "/iterm-preview/tex/" ..
  vim.fn.sha256(root_abs):sub(1, 12)`. **jobname** = root basename sans `.tex`;
  **pdf** = `out_dir/jobname.pdf`.

### Compile (`tex/compile.lua`)

Command, run with `cwd = root dir` via `vim.system` (async):

```
latexmk <engine flag> -interaction=nonstopmode -file-line-error -synctex=1
        -outdir=<out_dir> <latexmk_args…> <root basename>
```

Engine flag: pdflatex → `-pdf`, xelatex → `-xelatex`, lualatex → `-lualatex`, rc case → none.
The **first** compile of each session adds `-g` (see verified behaviour above); later ones don't.

Before every run, mirror the source tree's directory structure into `out_dir`: for each
subdirectory of the root dir (depth ≤ 4, skipping hidden dirs, `node_modules`, and `out_dir`
itself) that contains a `.tex` file, `mkdir -p` the same relative path under `out_dir`. Verified
necessary — latexmk does not do it.

Log parsing reads `out_dir/jobname.log`: lines matching `^(.-):(%d+): (.+)$` where the file part
(relative to the root dir, usually `./`-prefixed) resolves to an existing file → quickfix error
items (`filename` absolute & normalised, `lnum`, `text`). Drop `==> Fatal error occurred` lines
and exact duplicates. Lines starting with `! ` without a file:line form → an item on the root
file, line 1, only if no file:line item was found. Warnings are not reported in v1.

### SyncTeX (`tex/synctex.lua`)

- Forward: `synctex view -i <line>:<col>:<abs file> -o <pdf>` → first record's `Page`, `x`, `y`
  → `{page, x, y}` (big points, origin **top-left** of the page — synctex's convention).
- Inverse: `synctex edit -o <page>:<x>:<y>:<pdf>` → `Input`, `Line`, `Column` →
  `{file, line, col}`.
- Both run against the snapshot PDF (`out_dir/view/jobname.pdf`).
- Paths: every path coming back from synctex or the log goes through one `normalize(path)`
  helper (collapse `/./` and `//`, then `fnamemodify(":p")`); buffer names are compared through
  the same helper.
- Parsers are pure functions over stdout text and are unit-tested with the captured samples in
  the appendix.
- Forward trigger: `CursorMoved`/`CursorMovedI` in buffers whose file is under the root dir,
  debounced 150 ms, only when the line changed, skipped while compiling and before the first
  successful build. After a failed build it keeps working (against the last good snapshot).
- Inverse handling: if a window in the current tabpage shows the file, focus it; otherwise `:edit`
  the file in the previewed buffer's window; set cursor; `zz`; then
  `iterm.focus_session(<uuid from ITERM_SESSION_ID>)` (skip silently if the var is absent).

### HTTP + SSE server (`tex/server.lua`)

Lua interface:

```lua
local srv, err = server.start({
  host = "127.0.0.1", port = 0, token = "<hex>",
  static_root = "<plugin>/viewer",
  get_pdf_path = function() return path_or_nil end,
  on_inverse = function(page, x, y) end, -- invoked via vim.schedule
})
srv.url                      -- "http://127.0.0.1:<port>/<token>/"
srv:broadcast(event, tbl)    -- SSE to every open /events stream, data = vim.json.encode(tbl)
srv:stop()
```

Routes (anything else → 404; wrong token → 404):

| Method & path | Response |
|---|---|
| `GET /<token>/` | `viewer/index.html` |
| `GET /<token>/static/<path>` | file under `viewer/`; reject `..`; MIME by extension (`.html` text/html, `.js`/`.mjs` text/javascript, `.css` text/css, `.json`/`.map` application/json) |
| `GET /<token>/pdf` | current PDF, `application/pdf`, `Cache-Control: no-store`; 404 before first success |
| `GET /<token>/events` | `text/event-stream`; sends `hello` on connect; `: ping` comment every 15 s |
| `POST /<token>/inverse` | JSON body `{page, x, y}` → 204; calls `on_inverse` |

Requirements: accumulate reads until headers (+ `Content-Length` body) are complete; cap requests
at 64 KiB; `Connection: close` on non-SSE responses; drop SSE clients on write error; all uv
callbacks that touch Neovim API go through `vim.schedule`.

### Viewer ↔ server protocol (SSE events)

| Event | Data | Viewer reaction |
|---|---|---|
| `hello` | `{version, status, message?}` (`version` 0 = no PDF yet; `status` ∈ compiling/ok/error) | load `pdf?v=<version>` if version > 0; show status |
| `reload` | `{version}` | fetch `pdf?v=<version>`, re-render, **keep scroll position** (page index + fractional offset) — swap only after the new document is ready, so no flash |
| `status` | `{status, message?}` | compiling → small "Compiling…" pill; error → red banner "Compile failed — `:copen` in Neovim" + message; ok → clear |
| `sync` | `{page, x, y}` (1-based page, PDF points, top-left origin) | scroll so that point sits at the vertical middle; brief marker at that spot |
| `bye` | `{}` | show "Preview stopped" overlay |

Inverse: on `dblclick` the viewer converts the click to PDF points (top-left origin) and
`POST`s `{page, x, y}` to `inverse`.

### Viewer (front end)

- PDF.js **legacy** build, pinned exact version, vendored under `viewer/vendor/pdfjs/` with its
  Apache-2.0 LICENSE; loaded as ES modules from the local server; no CDN at runtime. The builder
  downloads the pinned `pdfjs-dist` tarball from the npm registry once and commits only the
  files the viewer needs (`legacy/build/pdf.min.mjs`, `legacy/build/pdf.worker.min.mjs`,
  `LICENSE`).
- Continuous vertical scroll, fit-to-width, re-fit on resize (debounced). Canvas only (no text
  layer). HiDPI: scale by `devicePixelRatio`.
- Lazy rendering: placeholders sized per page, render when near the viewport
  (`IntersectionObserver`), so 100+ page documents stay responsive.
- Grey backdrop that follows `prefers-color-scheme`; pages stay white.
- `EventSource` auto-reconnect; after `bye` or a lost connection that does not recover, show the
  "Preview stopped" overlay.

### Health (`:checkhealth iterm-preview`)

New "TeX" section: `latexmk` and `synctex` executables (warn, not error, when missing — markdown
still works), which engines are on PATH, viewer assets present, active TeX session info (root,
engine, out_dir, server URL).

### Testing

Plenary specs, headless, must pass on CI without TeX:

- `config_spec`: tex defaults, merge, validation errors.
- `tex_project_spec`: root magic comment, engine detection order (temp files), out_dir hashing.
- `tex_compile_spec`: log parser on captured log samples; command construction per engine; queue
  semantics with a stubbed runner.
- `tex_synctex_spec`: `view`/`edit` stdout parsers on captured samples.
- `tex_server_spec`: start on port 0, `curl` the routes (index, static MIME, traversal rejected,
  wrong token 404, pdf 404→200, `inverse` 204 + callback, SSE `hello` arrives).
- One end-to-end spec (compile a tiny doc, run forward + inverse sync) that `pending()`s without
  `latexmk`.

Manual QA rows appended to `CONTRIBUTING.md` (open, save-reload keeps page, error banner + quickfix,
forward sync, inverse sync + focus returns, xelatex Chinese doc, `% !TEX root` multi-file, switch
md↔tex, stop/auto_close kill latexmk and server).

### Docs

README (new "TeX preview" section + config table), `doc/iterm-preview.txt`, `CHANGELOG.md`
(Unreleased → Added), `CONTRIBUTING.md` QA rows.

## Calls made by Claude (not discussed with the owner)

- Default build dir in Neovim's cache dir, not next to the source.
- Engine auto-detect order above, including the `fontspec`/`xeCJK` → xelatex heuristic.
- Inverse sync gesture is **double-click** (canvas-only viewer, so it conflicts with nothing).
- Last good PDF stays on screen when a compile fails.
- `:ItermMdPreview` becomes an alias of `:ItermPreview` (so it also works in tex buffers).
- PDF.js legacy build for older WebKit (plugin supports macOS 13+).
- Serve and sync against a snapshot of the last good build (pdf + synctex copied together).
- TeX auto_close ends the session when the last project buffer goes, not the originating one.
- First compile of a session forces `-g`.

## Left to the builder

Exact PDF.js version, internal helper structure, extra test fixtures, wording of messages,
marker styling, debounce fine-tuning within ±100 ms.

## Appendix — captured samples (for parser tests)

`synctex view -i 3:1:<src>/chapters/a.tex -o <out>/main.pdf` (records repeat; use the first):

```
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
```

`synctex edit -o 2:150:120:<out>/main.pdf`:

```
This is SyncTeX command line utility, version 1.5
SyncTeX result begin
Output:<out>/main.pdf
Input:<src>/./chapters/a.tex
Line:1
Column:-1
Offset:0
Context:
SyncTeX result end
```

Failing `\include` log excerpt (`out_dir/main.log`):

```
./main.tex:5: I can't write on file `chapters/a.aux'.
./main.tex:5: Emergency stop.
./main.tex:5:  ==> Fatal error occurred, no output PDF file produced!
```
