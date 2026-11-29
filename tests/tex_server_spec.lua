local server = require("iterm-preview.tex.server")

local CURL = "/usr/bin/curl"
local TOKEN = "0123456789abcdef0123456789abcdef"
local INDEX_HTML = "<!DOCTYPE html><title>tex-preview</title>\n"
local APP_MJS = "export const app = 1;\n"
local WASM = "\0asm-preview"
local HELLO = { version = 4, status = "compiling", message = "tick" }

local parents = {}
local servers = {}
local jobs = {}
local root
local pdf_path

local function write_file(path, contents)
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  local fd = assert(io.open(path, "wb"))
  fd:write(contents)
  fd:close()
end

local function read_file(path)
  local fd = io.open(path, "rb")
  if not fd then return "" end
  local data = fd:read("*a")
  fd:close()
  return data or ""
end

local function sha256_file(path) return vim.fn.sha256(read_file(path)) end

local function make_root()
  local parent = vim.fn.tempname()
  vim.fn.delete(parent, "rf")
  vim.fn.mkdir(parent .. "/vendor", "p")
  write_file(parent .. "/index.html", INDEX_HTML)
  write_file(parent .. "/app.mjs", APP_MJS)
  write_file(parent .. "/vendor/x.wasm", WASM)
  parents[#parents + 1] = parent
  return parent
end

local function track(job)
  jobs[#jobs + 1] = job
  return job
end

local function run(cmd, timeout)
  local job = track(vim.system(cmd, { text = true }))
  local result = job:wait(timeout or 10000)
  if not result then
    job:kill(9)
    job:wait(2000)
    error("timed out: " .. table.concat(cmd, " "))
  end
  return result
end

local function http(method, url, opts)
  opts = opts or {}
  local stamp = tostring(vim.uv.hrtime())
  local hdr = root .. "/hdr-" .. stamp
  local body_path = root .. "/body-" .. stamp
  local cmd = {
    CURL,
    "-sS",
    "--max-time",
    tostring(opts.max_time or 5),
    "-D",
    hdr,
    "-o",
    body_path,
    "-w",
    "%{http_code}",
  }
  if opts.path_as_is then cmd[#cmd + 1] = "--path-as-is" end
  if method ~= "GET" then
    cmd[#cmd + 1] = "-X"
    cmd[#cmd + 1] = method
  end
  if opts.body ~= nil or opts.body_file ~= nil then
    cmd[#cmd + 1] = "-H"
    cmd[#cmd + 1] = "Content-Type: application/json"
    cmd[#cmd + 1] = "--data-binary"
    cmd[#cmd + 1] = opts.body_file and ("@" .. opts.body_file) or opts.body
  end
  cmd[#cmd + 1] = url
  local result = run(cmd, (opts.max_time or 5) * 1000 + 3000)
  return {
    status = result.stdout or "",
    exit = result.code,
    stderr = result.stderr or "",
    headers = read_file(hdr),
    body = read_file(body_path),
  }
end

local function assert_status(res, code)
  assert.are.equal(code, res.status, (res.stderr or "") .. "\n" .. (res.headers or ""))
end

local function header_has(res, text) assert.is_not_nil(res.headers:find(text, 1, true), res.headers) end

local function origin_of(srv) return assert(srv.url:match("^(http://127%.0%.0%.1:%d+)/"), srv.url) end

local function start_server(overrides)
  local opts = {
    host = "127.0.0.1",
    port = 0,
    token = TOKEN,
    static_root = root,
    get_pdf_path = function() return pdf_path end,
    get_hello = function() return HELLO end,
    on_inverse = function() end,
  }
  if overrides then opts = vim.tbl_extend("force", opts, overrides) end
  local srv, err = server.start(opts)
  if not srv then error("server.start failed: " .. tostring(err)) end
  servers[#servers + 1] = srv
  return srv
end

local function spawn_events(url, sink, max_time)
  return track(vim.system({ CURL, "-N", "-sS", "--max-time", tostring(max_time or 8), url }, {
    text = true,
    stdout = function(_, data)
      if data then sink[#sink + 1] = data end
    end,
  }))
end

describe("tex server", function()
  before_each(function()
    pdf_path = nil
    root = make_root()
  end)

  after_each(function()
    for _, srv in ipairs(servers) do
      srv:stop()
    end
    servers = {}
    for _, job in ipairs(jobs) do
      pcall(function() job:kill(9) end)
      pcall(function() job:wait(2000) end)
    end
    jobs = {}
    for _, parent in ipairs(parents) do
      vim.fn.delete(parent, "rf")
    end
    parents = {}
  end)

  describe("mime", function()
    it("maps viewer extensions and falls back to application/octet-stream", function()
      assert.are.equal("text/html", server.mime("index.html"))
      assert.are.equal("text/javascript", server.mime("static/viewer.js"))
      assert.are.equal("text/javascript", server.mime("static/app.mjs"))
      assert.are.equal("text/css", server.mime("static/viewer.css"))
      assert.are.equal("application/json", server.mime("a.json"))
      assert.are.equal("application/json", server.mime("a.map"))
      assert.are.equal("application/pdf", server.mime("x.pdf"))
      assert.are.equal("application/wasm", server.mime("static/vendor/pdfjs/wasm/qcms_bg.wasm"))
      assert.are.equal(
        "application/octet-stream",
        server.mime("static/vendor/pdfjs/cmaps/UniJIS-UTF16-H.bcmap")
      )
      assert.are.equal("application/octet-stream", server.mime("no-extension"))
    end)
  end)

  describe("routes", function()
    it("GET /<token>/ returns index.html", function()
      local srv = start_server()
      local res = http("GET", srv.url)
      assert_status(res, "200")
      assert.are.equal(INDEX_HTML, res.body)
      header_has(res, "Content-Type: text/html")
    end)

    it("GET /<token>/static/app.mjs is text/javascript", function()
      local srv = start_server()
      local res = http("GET", srv.url .. "static/app.mjs")
      assert_status(res, "200")
      assert.are.equal(APP_MJS, res.body)
      header_has(res, "Content-Type: text/javascript")
    end)

    it("GET /<token>/static/vendor/x.wasm is application/wasm", function()
      local srv = start_server()
      local res = http("GET", srv.url .. "static/vendor/x.wasm")
      assert_status(res, "200")
      assert.are.equal(WASM, res.body)
      header_has(res, "Content-Type: application/wasm")
    end)

    it("GET /<token>/static/index.html is 200", function()
      local srv = start_server()
      local res = http("GET", srv.url .. "static/index.html")
      assert_status(res, "200")
      assert.are.equal(INDEX_HTML, res.body)
      header_has(res, "Content-Type: text/html")
    end)

    it("GET /<token>/static/../../etc/passwd is 404", function()
      local srv = start_server()
      local res = http("GET", srv.url .. "static/../../etc/passwd", { path_as_is = true })
      assert_status(res, "404")
      assert.is_nil(res.body:find("root:", 1, true))
    end)

    it("GET /wrongtoken/ and GET / are 404", function()
      local srv = start_server()
      local origin = origin_of(srv)
      local wrong = http("GET", origin .. "/wrongtoken/")
      assert_status(wrong, "404")
      local bare = http("GET", origin .. "/")
      assert_status(bare, "404")
    end)
  end)

  describe("pdf", function()
    it("GET /<token>/pdf is 404 until a pdf exists, then 200 no-store", function()
      local srv = start_server()
      local missing = http("GET", srv.url .. "pdf")
      assert_status(missing, "404")

      local bytes = "%PDF-1.4\n%tiny\n"
      pdf_path = root .. "/view.pdf"
      write_file(pdf_path, bytes)
      local res = http("GET", srv.url .. "pdf")
      assert_status(res, "200")
      assert.are.equal(bytes, res.body)
      header_has(res, "Content-Type: application/pdf")
      header_has(res, "Cache-Control: no-store")
    end)

    it("GET /<token>/pdf?v=7 is 200 once a PDF exists", function()
      local bytes = "%PDF-1.4\n%cache-bust\n"
      pdf_path = root .. "/view.pdf"
      write_file(pdf_path, bytes)
      local srv = start_server()
      local res = http("GET", srv.url .. "pdf?v=7")
      assert_status(res, "200")
      assert.are.equal(bytes, res.body)
      header_has(res, "Content-Type: application/pdf")
      header_has(res, "Cache-Control: no-store")
    end)

    it("serves a 5 MB pdf byte-exact", function()
      local size = 5 * 1024 * 1024
      local rnd = assert(io.open("/dev/urandom", "rb"))
      local data = assert(rnd:read(size))
      rnd:close()
      assert.are.equal(size, #data)
      pdf_path = root .. "/big.pdf"
      write_file(pdf_path, data)
      data = nil
      local expect = sha256_file(pdf_path)

      local srv = start_server()
      local out = root .. "/downloaded.pdf"
      local result = run({
        CURL,
        "-sS",
        "--max-time",
        "15",
        "-o",
        out,
        "-w",
        "%{http_code}",
        srv.url .. "pdf",
      }, 20000)
      assert.are.equal("200", result.stdout, result.stderr or "")
      assert.are.equal(size, #read_file(out))
      assert.are.equal(expect, sha256_file(out))
    end)

    it("GET pdf returns 500 when get_pdf_path throws", function()
      local srv = start_server({
        get_pdf_path = function() error("pdf failed") end,
      })
      local res = http("GET", srv.url .. "pdf", { max_time = 2 })
      assert_status(res, "500")
      header_has(res, "Connection: close")
    end)
  end)

  describe("inverse", function()
    it("POST /<token>/inverse returns 204 for {page,x,y} and 400 for {page:x}", function()
      local calls = {}
      local srv = start_server({
        on_inverse = function(page, x, y) calls[#calls + 1] = { page = page, x = x, y = y } end,
      })
      local ok_res = http("POST", srv.url .. "inverse", { body = '{"page":2,"x":150,"y":120}' })
      assert_status(ok_res, "204")
      assert.is_true(vim.wait(1000, function() return #calls == 1 end))
      assert.are.same({ page = 2, x = 150, y = 120 }, calls[1])

      local bad = http("POST", srv.url .. "inverse", { body = '{"page":"x"}' })
      assert_status(bad, "400")
      vim.wait(50)
      assert.are.equal(1, #calls)
    end)
  end)

  describe("sse", function()
    it("curl --max-time 1 receives event hello and get_hello() JSON", function()
      local srv = start_server()
      local result = run({
        CURL,
        "-N",
        "-sS",
        "--max-time",
        "1",
        srv.url .. "events",
      }, 5000)
      local out = result.stdout or ""
      assert.is_not_nil(out:find("event: hello", 1, true), out)
      assert.is_not_nil(out:find(vim.json.encode(HELLO), 1, true), out)
    end)

    it("broadcast reload reaches a connected client", function()
      local srv = start_server()
      local chunks = {}
      local job = spawn_events(srv.url .. "events", chunks)
      assert.is_true(
        vim.wait(
          2000,
          function() return table.concat(chunks):find("event: hello", 1, true) ~= nil end
        )
      )
      srv:broadcast("reload", { version = 3 })
      local needle = "event: reload\ndata: " .. vim.json.encode({ version = 3 })
      assert.is_true(
        vim.wait(2000, function() return table.concat(chunks):find(needle, 1, true) ~= nil end)
      )
      job:kill(15)
      job:wait(2000)
    end)

    it("drops dead clients", function()
      local srv = start_server()
      local dead_chunks = {}
      local live_chunks = {}
      local dead = spawn_events(srv.url .. "events", dead_chunks)
      local live = spawn_events(srv.url .. "events", live_chunks)
      assert.is_true(
        vim.wait(
          2000,
          function()
            return table.concat(dead_chunks):find("event: hello", 1, true) ~= nil
              and table.concat(live_chunks):find("event: hello", 1, true) ~= nil
          end
        )
      )
      assert.are.equal(2, srv:client_count())
      dead:kill(9)
      dead:wait(2000)
      assert.is_true(vim.wait(2000, function() return srv:client_count() == 1 end))
      local ok, err = pcall(function() srv:broadcast("reload", { version = 9 }) end)
      assert.is_true(ok, tostring(err))
      local needle = "event: reload\ndata: " .. vim.json.encode({ version = 9 })
      assert.is_true(
        vim.wait(2000, function() return table.concat(live_chunks):find(needle, 1, true) ~= nil end)
      )
      live:kill(15)
      live:wait(2000)
    end)

    it("GET events returns 500 when get_hello throws and the server keeps serving", function()
      local srv = start_server({
        get_hello = function() error("hello failed") end,
      })
      local res = http("GET", srv.url .. "events", { max_time = 2 })
      assert_status(res, "500")
      header_has(res, "Connection: close")
      local again = http("GET", srv.url)
      assert_status(again, "200")
      assert.are.equal(INDEX_HTML, again.body)
    end)
  end)

  describe("lifecycle", function()
    it("second server on the same port returns nil and an error mentioning the port", function()
      local srv = start_server()
      local other, err = server.start({
        host = "127.0.0.1",
        port = srv.port,
        token = TOKEN,
        static_root = root,
        get_pdf_path = function() return nil end,
        get_hello = function() return HELLO end,
        on_inverse = function() end,
      })
      if other then servers[#servers + 1] = other end
      assert.is_nil(other)
      assert.is_not_nil(err)
      assert.is_not_nil(tostring(err):find(tostring(srv.port), 1, true), tostring(err))
    end)

    it("request larger than 64 KiB gets 413 and the server keeps serving", function()
      local big = root .. "/big-body.bin"
      write_file(big, string.rep("a", 64 * 1024 + 1))
      local srv = start_server()
      local res = http("POST", srv.url .. "inverse", { body_file = big, max_time = 10 })
      assert_status(res, "413")
      header_has(res, "Connection: close")
      local again = http("GET", srv.url)
      assert_status(again, "200")
      assert.are.equal(INDEX_HTML, again.body)
    end)

    it("stop closes a connected SSE client and is idempotent", function()
      local srv = start_server()
      local chunks = {}
      local job = spawn_events(srv.url .. "events", chunks)
      assert.is_true(
        vim.wait(
          2000,
          function() return table.concat(chunks):find("event: hello", 1, true) ~= nil end
        )
      )
      assert.are.equal(1, srv:client_count())
      srv:stop()
      local result = job:wait(2000)
      assert.is_not_nil(result, "SSE client still running after stop()")
      srv:stop()
    end)
  end)
end)
