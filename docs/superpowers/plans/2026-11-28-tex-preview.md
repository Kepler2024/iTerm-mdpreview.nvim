# TeX Preview Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** `:ItermPreview` on a `.tex` buffer compiles with latexmk and shows the PDF in the existing iTerm Browser split, with save-to-reload (position kept), quickfix errors, and SyncTeX both ways.

**Architecture:** The pane layer (`iterm.lua`, `state.lua`, lifecycle in `init.lua`) stays shared; a new `tex/` backend produces a URL just like mkdp does. The backend runs latexmk, snapshots the last good PDF + synctex, serves a PDF.js viewer from a `vim.uv` HTTP server, and pushes reload/status/sync to it over SSE.

**Tech Stack:** Lua (Neovim ≥ 0.10, `vim.uv`, `vim.system`), AppleScript, plenary busted, PDF.js 6.4.299 legacy build (vendored), vanilla ES-module JS/CSS.

**Spec:** `docs/superpowers/specs/2026-11-28-tex-preview-design.md` — every executor reads the spec section(s) named in their task before starting.

## Global Constraints

- Neovim **0.10+** APIs only: no `vim.fs.abspath`, `vim.fs.relpath`, no table-form `vim.validate`.
- macOS only. No new runtime dependencies: only `latexmk` and `synctex` from MacTeX. No Node/Python at runtime.
- HTTP server binds **`127.0.0.1`** only; every route sits under `/<token>/`; token = 16 random bytes as 32 hex chars.
- Viewer loads nothing from the network: PDF.js comes from `viewer/vendor/pdfjs/`.
- Build artifacts never go in the source tree by default: `stdpath("cache") .. "/iterm-preview/tex/" .. vim.fn.sha256(root_abs):sub(1, 12)`.
- External commands are argument lists (no shell strings) so paths with spaces/CJK are safe.
- Style: `stylua.toml` (100 cols, 2 spaces, double quotes, call parentheses). Must pass `stylua --check .` and `luacheck lua plugin --no-unused-args --globals vim`.
- Tests: plenary busted, headless, must pass on a machine **without** TeX (`pending("latexmk not installed")` when `vim.fn.executable("latexmk") ~= 1`).
- Markdown behaviour and the two `CONTRIBUTING.md` invariants are untouched.

### Executor environment notes (owner's Mac)

- `cd` inside zsh can hang on this machine (shell hook). Use absolute paths, `git -C <dir>`, or `/bin/bash -c 'cd <dir> && …'`.
- Run one spec: `/bin/bash -c 'cd <worktree> && nvim --headless -u tests/minimal_init.lua -c "PlenaryBustedDirectory tests/<name>_spec.lua { minimal_init = \"tests/minimal_init.lua\" }"'`. All specs: `make test`.
- stylua: `~/.local/share/nvim/mason/bin/stylua`. luacheck is not installed locally; write code that would pass it (no globals, no unused locals).
- **Do not commit.** Leave changes in the working tree; the coordinator reviews and commits.

## Review Focus

1. **Paths with spaces and CJK** (`…/论文 草稿/main.tex`) must work end to end → tests in Task 1 (`resolve`), Task 2 (`build_cmd`), Task 6 (e2e uses such a dir).
2. **Multi-MB PDFs** must arrive byte-exact through the uv server (partial writes) → Task 4 test `serves a 5 MB pdf byte-exact`.
3. **SSE clients that disconnect** (viewer reload/reconnect) must not break `broadcast` for live clients → Task 4 test `drops dead clients`.
4. **Stop while latexmk is running** must kill it and never call back into torn-down state → Task 2 test `cancel suppresses on_done`; Task 6 e2e `stop during compile`.
5. **Fixed `tex.port` already in use** must fail with a readable message, not a traceback → Task 4 test `second server on same port returns nil, err`.

---

### Task 0: Vendor PDF.js (coordinator)

**Files:**
- Create: `viewer/vendor/pdfjs/pdf.min.mjs`, `viewer/vendor/pdfjs/pdf.worker.min.mjs`, `viewer/vendor/pdfjs/LICENSE`, `viewer/vendor/pdfjs/VERSION` (content `pdfjs-dist 6.4.299 legacy build`)

- [ ] **Step 1:** Copy the three files from the `pdfjs-dist@6.4.299` npm tarball (`package/legacy/build/…`, `package/LICENSE`). Already verified to load, render and receive SSE inside the iTerm Browser pane (WebKit / Safari 26.4).
- [ ] **Step 2:** Commit `chore(viewer): vendor pdf.js 6.4.299 legacy build`.

---

### Task 1: Config, state, project detection — engine: grok

**Files:**
- Modify: `lua/iterm-preview/config.lua`, `lua/iterm-preview/state.lua`
- Create: `lua/iterm-preview/tex/project.lua`
- Test: `tests/config_spec.lua` (extend), `tests/state_spec.lua` (extend), `tests/tex_project_spec.lua`

**Interfaces:**
- Produces:
  - `config.defaults.tex = { enabled = true, filetypes = { "tex" }, engine = "auto", latexmk_args = {}, out_dir = nil, port = 0, forward_sync = true, inverse_sync = true }`
  - `state.set(session_id, url, bufnr, backend)`; `state.backend` (`"markdown"` when `backend` is nil); `state.clear()` also clears `backend`.
  - `project.normalize(path: string) -> string` — collapse `/./` and repeated `/`, then `fnamemodify(":p")`, no trailing `/`.
  - `project.find_root(file: string) -> root_abs|nil, err|nil`
  - `project.detect_engine(root: string, configured: string) -> "pdflatex"|"xelatex"|"lualatex"|"rc"`
  - `project.resolve(file: string, tex_opts: table) -> Project|nil, err|nil` where `Project = { root, dir, jobname, engine, out_dir, pdf, synctex, view_dir, view_pdf, view_synctex }` (all absolute; `view_dir = out_dir .. "/view"`)
  - `project.contains(proj: Project, path: string) -> boolean` (normalised `path` starts with `proj.dir .. "/"`)

- [ ] **Step 1: Write failing tests**
  - `config_spec`: `merge(nil).tex.engine == "auto"`, `.port == 0`, `.forward_sync == true`; `merge({tex={engine="xelatex"}}).tex.filetypes[1] == "tex"`; errors for `tex.engine = "context"`, `tex.port = -1`, `tex.port = 70000`, `tex.latexmk_args = "-shell-escape"`, `tex.out_dir = 3`, `tex.enabled = "yes"`.
  - `state_spec`: `set("w0t0p1","http://x",3,"tex")` → `backend == "tex"`; `set(..., nil)` → `"markdown"`; `clear()` → `backend == nil`.
  - `tex_project_spec` (temp dirs via `vim.fn.tempname()`; one fixture dir named `论文 草稿`):
    - `normalize("/a/./b//c/")` → `"/a/b/c"`.
    - root file with `\documentclass{article}` and no magic → `find_root` returns it.
    - `chapters/a.tex` whose line 1 is `% !TEX root = ../main.tex` → returns `<dir>/main.tex`.
    - magic root pointing at a file without `\documentclass` → `nil` and err containing `"% !TEX root"`.
    - `detect_engine`: `% !TEX program = XeLaTeX` → `"xelatex"`; `% !TEX TS-program = lualatex` → `"lualatex"`; `.latexmkrc` present → `"rc"`; preamble `\usepackage{fontspec}` → `"xelatex"`; `\usepackage{xeCJK}` → `"xelatex"`; plain → `"pdflatex"`; `configured = "lualatex"` wins over everything.
    - `resolve` in `论文 草稿`: `jobname == "main"`, `out_dir` ends with `sha256(root):sub(1,12)`, `view_pdf == out_dir .. "/view/main.pdf"`; `tex_opts.out_dir = "/tmp/x"` is honoured.
    - `resolve("")` → `nil`, err containing `"save"`.
    - `contains`: true for `<dir>/chapters/a.tex`, false for `<dir>-other/a.tex`.
- [ ] **Step 2:** Run the three specs; expect failures (module missing / fields missing).
- [ ] **Step 3:** Implement. Validation messages follow the existing `bad(field, want, got)` style, e.g. `tex.engine: expected one of auto|pdflatex|xelatex|lualatex, got context`. Magic comments are read from the first 20 lines; engine preamble scan stops at `\begin{document}`.
- [ ] **Step 4:** Run the three specs + `make test`; all pass. `stylua --check .` passes.

---

### Task 2: Compiler — engine: grok (parallel with Tasks 3, 4, 5)

**Files:**
- Create: `lua/iterm-preview/tex/compile.lua`
- Test: `tests/tex_compile_spec.lua`, fixtures `tests/fixtures/tex/include_error.log`, `tests/fixtures/tex/undefined_cs.log`

**Interfaces:**
- Consumes: `Project` and `project.normalize` (Task 1).
- Produces:
  - `compile.build_cmd(proj: Project, tex_opts: table, first: boolean) -> string[]` — `{"latexmk", <flag?>, "-interaction=nonstopmode", "-file-line-error", "-synctex=1", "-outdir=" .. proj.out_dir, <"-g" if first>, <latexmk_args…>, <basename of proj.root>}`; flag `-pdf`/`-xelatex`/`-lualatex`, none for `"rc"`.
  - `compile.prepare_dirs(proj: Project) -> nil` — mkdir `out_dir`, `view_dir`, and mirrored subdirs (spec "Compile").
  - `compile.parse_log(text: string, root_dir: string) -> QfItem[]`, `QfItem = { filename, lnum, text, type = "E" }`.
  - `compile.snapshot(proj: Project) -> ok: boolean, err: string|nil` — copy `pdf` → `view_pdf`, `synctex` → `view_synctex`.
  - `compile.new(proj: Project, tex_opts: table, runner?: fun(cmd, opts, on_exit): handle) -> Compiler`
  - `Compiler:run(on_done: fun(result: { ok: boolean, errors: QfItem[], code: integer }))`, `Compiler:busy() -> boolean`, `Compiler:cancel()`.
  - Default runner = `vim.system(cmd, { cwd = proj.dir, text = true }, on_exit)`; handle must support `:kill(15)`.

- [ ] **Step 1: Write failing tests**
  - `build_cmd` for each engine and `"rc"`; `first = true` includes `"-g"`, `false` does not; `latexmk_args = {"-shell-escape"}` appears before the basename; basename for root in `论文 草稿` is `"main.tex"` (one argv element).
  - `prepare_dirs`: source tree with `chapters/a.tex`, `.git/x.tex`, `node_modules/y.tex` → `out_dir/chapters` exists, the other two don't, `view_dir` exists.
  - `parse_log(include_error.log)` (spec appendix excerpt) → exactly 2 items (`I can't write on file…`, `Emergency stop.`), `filename == <root_dir>/main.tex`, `lnum == 5`; the `==> Fatal error occurred` line is dropped.
  - `parse_log(undefined_cs.log)` → item with `text` containing `Undefined control sequence`.
  - log with only `! LaTeX Error: File 'nope.sty' not found.` → one item on root file, `lnum == 1`.
  - Queue (stub runner records calls, test drives `on_exit` manually): `run` twice while busy → runner called once; after first exit → called exactly once more; `on_done` called twice total.
  - `cancel` while running → stub handle `kill` called; `on_done` never called; `busy() == false`.
  - First call passes `-g`, second doesn't.
  - Success path: stub exits 0 after creating fake `pdf`/`synctex` files → `result.ok == true`, both snapshot files exist. Non-zero exit with log file → `ok == false`, `errors` non-empty.
- [ ] **Step 2:** Run spec; expect failures.
- [ ] **Step 3:** Implement. `on_done` is always invoked via `vim.schedule`. Non-zero exit with no parsed items → one item `{ filename = proj.root, lnum = 1, text = "latexmk exited <code>; see " .. <log path> }`.
- [ ] **Step 4:** Spec + `make test` pass; stylua clean.

---

### Task 3: SyncTeX — engine: grok (parallel)

**Files:**
- Create: `lua/iterm-preview/tex/synctex.lua`
- Test: `tests/tex_synctex_spec.lua`

**Interfaces:**
- Consumes: `project.normalize` (Task 1).
- Produces:
  - `synctex.parse_view(stdout: string) -> { page: integer, x: number, y: number }|nil` (first record)
  - `synctex.parse_edit(stdout: string) -> { file: string, line: integer, col: integer }|nil` (`file` normalised; `col = math.max(Column, 0)`)
  - `synctex.forward(pdf, file, line, col, cb, runner?)` — runs `{"synctex","view","-i", line..":"..col..":"..file, "-o", pdf}`; `cb(result|nil)` via `vim.schedule`.
  - `synctex.inverse(pdf, page, x, y, cb, runner?)` — runs `{"synctex","edit","-o", page..":"..x..":"..y..":"..pdf}`.

- [ ] **Step 1: Write failing tests** using the spec appendix samples verbatim: `parse_view` → `{page=2, x=179.153778, y=168.540710}`; `parse_edit` → `{file="<src>/chapters/a.tex" (no "/./"), line=1, col=0}`; garbage / `SyncTeX ERROR: No SyncTeX available…` → `nil`; stub runner receives the exact argv above for a file path containing a space.
- [ ] **Step 2:** Run; expect failures.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Spec + `make test` pass; stylua clean.

---

### Task 4: HTTP + SSE server — engine: grok (parallel)

**Files:**
- Create: `lua/iterm-preview/tex/server.lua`
- Test: `tests/tex_server_spec.lua`

**Interfaces:**
- Produces (spec "HTTP + SSE server" is the contract; one addition):
  - `server.start(opts) -> Server|nil, err|nil` with `opts = { host, port, token, static_root, get_pdf_path: fun(): string|nil, get_hello: fun(): table, on_inverse: fun(page, x, y) }`
  - `Server.url` (`"http://127.0.0.1:<port>/<token>/"`), `Server.port`, `Server:broadcast(event: string, data: table)`, `Server:stop()` (idempotent; closes all sockets and the heartbeat timer).
  - `server.mime(path: string) -> string` (`application/octet-stream` fallback).
  - SSE frame: `"event: " .. name .. "\ndata: " .. vim.json.encode(data) .. "\n\n"`; heartbeat `": ping\n\n"` every 15 s.

- [ ] **Step 1: Write failing tests** (start on `port = 0`, drive with `vim.system({"curl", …}):wait()`; static root = temp dir with `index.html` and `static/app.mjs`):
  - `GET /<token>/` → 200, body = index.html.
  - `GET /<token>/static/app.mjs` → `Content-Type: text/javascript`.
  - `GET /<token>/static/../../etc/passwd` (use `curl --path-as-is`) → 404.
  - `GET /wrongtoken/` → 404; `GET /` → 404.
  - `GET /<token>/pdf` → 404 while `get_pdf_path()` returns nil; 200 + `application/pdf` + `Cache-Control: no-store` afterwards.
  - `serves a 5 MB pdf byte-exact` (random bytes; compare `vim.fn.sha256` of file and of curl output written with `-o`).
  - `POST /<token>/inverse` with `{"page":2,"x":150,"y":120}` → 204 and `on_inverse(2,150,120)` observed (`vim.wait`); body `{"page":"x"}` → 400.
  - SSE: `curl -N --max-time 1 <url>events` output contains `event: hello` and the JSON from `get_hello()`; a `broadcast("reload", {version=3})` issued while a second curl is connected appears in its output.
  - `drops dead clients`: connect one curl, kill it, then `broadcast` raises no error and a live client still receives the event.
  - `second server on same port returns nil, err` (start A on 0, start B on `A.port`) → `nil` and err string mentioning the port.
  - Request > 64 KiB → connection closed / 413, server keeps serving afterwards.
- [ ] **Step 2:** Run; expect failures.
- [ ] **Step 3:** Implement with `vim.uv.new_tcp`. Read files with `vim.uv.fs_*`/`io.open` in binary mode; write in chunks and close after the last write callback for non-SSE responses. Every call into Neovim API from uv callbacks goes through `vim.schedule`.
- [ ] **Step 4:** Spec + `make test` pass; stylua clean.

---

### Task 5: Viewer — engine: agy `gemini-4-neon-xhigh` (parallel, owner's choice)

**Files:**
- Create: `viewer/index.html`, `viewer/viewer.js`, `viewer/viewer.css`
- Uses (read-only): `viewer/vendor/pdfjs/pdf.min.mjs`, `viewer/vendor/pdfjs/pdf.worker.min.mjs` (Task 0)

**Interfaces:**
- Consumes the protocol in spec "Viewer ↔ server protocol" and "Viewer (front end)". The page is served at `/<token>/`; **all URLs in the page are relative** (`static/viewer.js`, `static/viewer.css`, `static/vendor/pdfjs/pdf.min.mjs`, `pdf?v=N`, `events`, `inverse`) so the token is never hard-coded.
- Coordinates: `sync` and `inverse` use PDF points with origin at the **top-left** of the page. With PDF.js: page height `h = page.view[3] - page.view[1]`; to place a sync point use `viewport.convertToViewportPoint(x, h - y)`; for a double-click use `viewport.convertToPdfPoint(cx, cy)` → `[px, py]`, send `{ page, x: px, y: h - py }`.

- [ ] **Step 1:** Build the viewer: continuous scroll, fit-to-width, debounced re-fit on resize, `devicePixelRatio` scaling, lazy page rendering via `IntersectionObserver` with correctly sized placeholders, `prefers-color-scheme` backdrop, status pill / error banner / "Preview stopped" overlay, `reload` that swaps documents only after the new one is loaded and restores page index + fractional offset, `sync` that centres the point and shows a brief marker, `dblclick` → `POST inverse`.
- [ ] **Step 2:** Verify with a **throwaway** mock server written outside the repo (e.g. Node `http` in a temp dir: serves `viewer/`, a multi-page PDF at `pdf`, SSE at `events` with scripted `hello` → `status compiling` → `reload` → `sync` → `status error` → `bye`, logs `POST inverse` bodies). Open it in Safari (same WebKit as the iTerm pane). Check: no console errors; reload keeps position; sync centres the target; double-click logs plausible `{page,x,y}`; 100-page PDF scrolls smoothly. Do **not** commit the mock.
- [ ] **Step 3:** Report what was verified and how, plus any protocol ambiguity found.

---

### Task 6: TeX backend wiring, commands, focus, health — engine: grok (after Tasks 1–5 are merged)

**Files:**
- Create: `lua/iterm-preview/tex/init.lua`, `scripts/focus_session.applescript`, `tests/tex_backend_spec.lua`, `tests/tex_e2e_spec.lua`
- Modify: `lua/iterm-preview/init.lua`, `lua/iterm-preview/iterm.lua`, `lua/iterm-preview/health.lua`, `plugin/iterm-preview.lua`

**Interfaces:**
- Consumes: everything from Tasks 1–4; viewer from Task 5 (served from `<plugin root>/viewer`).
- Produces:
  - `tex.start(buf: integer, opts: table, open_url: fun(url: string, backend: string): boolean) -> boolean`
  - `tex.stop()` (idempotent; kills latexmk, `broadcast("bye", {})`, stops server, deletes augroup `ItermPreviewTex`; does **not** close the pane)
  - `tex.is_active() -> boolean`, `tex.should_close(wiped_buf: integer) -> boolean`, `tex.info() -> { root, engine, out_dir, url }|nil`
  - `init.open_url(url: string, backend?: string) -> boolean` (backend defaults to `"markdown"`; when replacing a session of a different backend, stop that backend: tex → `tex.stop()`, markdown → `pcall(vim.fn["mkdp#util#stop_preview"])`)
  - `init.preview()` dispatches: markdown filetypes → existing path; `opts.tex.enabled` and filetype in `opts.tex.filetypes` → `tex.start(buf, opts, M.open_url)`; else the existing actionable error.
  - `init.stop()`: close pane if any, `state.clear()`, `tex.stop()`, `pcall(mkdp stop)`.
  - auto_close: when `state.backend == "tex"`, close iff `tex.should_close(args.buf)`; markdown keeps the bufnr rule.
  - `iterm.current_session_uuid() -> string|nil` (from `vim.env.ITERM_SESSION_ID`, part after `:`), `iterm.focus_session(uuid: string, opts)` running `scripts/focus_session.applescript <uuid> <app>` (selects window, tab, session; `using terms from application "iTerm"` like the other scripts).
  - Commands: `:ItermPreview`, `:ItermPreviewStop`; `:ItermMdPreview`/`:ItermMdPreviewStop` call the same functions.
  - Health: TeX section per spec.

- [ ] **Step 1: Write failing tests**
  - `tex_backend_spec` (stub `open_url`, stub compiler/server via `package.loaded` injection): `start` on a tex buffer calls `open_url(url, "tex")` with `url` matching `^http://127%.0%.0%.1:%d+/%x+/$`; `open_url` returning false → `is_active() == false`; second `start` stops the first session first; `should_close` false while another project buffer is loaded, true for the last one; `stop()` twice is safe; `BufWritePost` on `<dir>/chapters/a.tex` triggers compile, on a file outside `dir` does not.
  - `init` dispatch: markdown buffer still calls `:MarkdownPreview` path; `open_url(url)` with no backend records `"markdown"`; switching tex → markdown calls `tex.stop()`.
  - `tex_e2e_spec` (`pending` without latexmk/synctex; project dir under a tempdir named `论文 草稿`, `main.tex` + `chapters/a.tex`): real compile succeeds, snapshot exists, `/pdf` returns it; forward sync for `chapters/a.tex:3` yields page 2; inverse on that point yields `chapters/a.tex`; `stop during compile` — `stop()` right after `start` leaves no `latexmk` child (`vim.wait` on `busy() == false`) and no error is logged.
- [ ] **Step 2:** Run; expect failures.
- [ ] **Step 3:** Implement per spec "Lifecycle (TeX)" steps 1–6, forward trigger and inverse handling in spec "SyncTeX".
- [ ] **Step 4:** All specs + `make test` pass; stylua clean; existing markdown specs untouched and green.

---

### Task 7: Docs, manual QA, PR (coordinator)

**Files:**
- Modify: `README.md` (new "TeX preview" section: requirements = MacTeX, commands, config block, SyncTeX gestures), `doc/iterm-preview.txt`, `CHANGELOG.md` (Unreleased → Added), `CONTRIBUTING.md` (QA rows from spec "Testing").

- [ ] **Step 1:** Write the docs.
- [ ] **Step 2:** Manual QA in a real iTerm window with every new QA row; record results in the PR body.
- [ ] **Step 3:** Whole-branch review (`/code-review`-style pass), fix findings, `make test`, `stylua --check .`.
- [ ] **Step 4:** Push `feat/tex-preview`, open PR against `main`.

## Execution order

| Wave | Tasks | Where |
|---|---|---|
| 0 | Task 0 | coordinator, on `feat/tex-preview` |
| 1 | Task 1 (grok) ‖ Task 5 (agy) | Task 1 in the main worktree; Task 5 in its own git worktree |
| 2 | Tasks 2, 3, 4 (grok ×3, parallel) | one git worktree each, branched after Task 1 is committed |
| 3 | Task 6 (grok) | main worktree after merging waves 1–2 |
| 4 | Task 7 | coordinator |

After each task the coordinator reviews the diff against the spec and this plan, runs the task's specs + `make test` + stylua, sends fixes back to the same engine session if needed, then commits.
