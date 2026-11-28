local M = {}

local MAX_REQUEST = 64 * 1024
local HEARTBEAT_MS = 15000
local CHUNK = 32 * 1024

local MIME = {
  html = "text/html",
  css = "text/css",
  js = "text/javascript",
  mjs = "text/javascript",
  json = "application/json",
  map = "application/json",
  pdf = "application/pdf",
  wasm = "application/wasm",
}

local Server = {}
Server.__index = Server

local drop
local maybe_finish
local queue_writes
local send_body
local write_to_sse

local function trim_slash(path)
  if path ~= "/" then path = path:gsub("/+$", "") end
  return path
end

local function content_length(head)
  for line in head:gmatch("[^\r\n]+") do
    local value = line:match("^[Cc]ontent%-[Ll]ength:%s*(%d+)")
    if value then return tonumber(value) end
  end
  return nil
end

-- Reject ".." (including %2e%2e) and any decoded separator so a static path
-- cannot climb out of static_root. "." is not a file we serve.
local function decode_segment(seg)
  if seg == "" or seg:find("\0", 1, true) then return nil end
  local decoded = seg:gsub("%%(%x%x)", function(hex) return string.char(tonumber(hex, 16)) end)
  if decoded == "" or decoded == "." or decoded == ".." then return nil end
  if decoded:find("\0", 1, true) or decoded:find("/", 1, true) or decoded:find("\\", 1, true) then
    return nil
  end
  return decoded
end

local function route_target(token, target)
  local query = target:find("?", 1, true)
  local path = query and target:sub(1, query - 1) or target
  if path == "" or path:sub(1, 1) ~= "/" then return "deny" end
  local segs = {}
  for seg in path:gmatch("[^/]+") do
    segs[#segs + 1] = seg
  end
  if segs[1] ~= token then return "deny" end
  table.remove(segs, 1)
  if #segs == 0 then return "index" end
  if #segs == 1 and (segs[1] == "pdf" or segs[1] == "events" or segs[1] == "inverse") then
    return segs[1]
  end
  -- URL /<token>/static/<path> is <static_root>/<path>, not <static_root>/static/<path>.
  if segs[1] ~= "static" or #segs < 2 then return "deny" end
  local parts = {}
  for i = 2, #segs do
    local decoded = decode_segment(segs[i])
    if not decoded then return "deny" end
    parts[#parts + 1] = decoded
  end
  return "file", table.concat(parts, "/")
end

-- luv's write() returns nil, err on EPIPE/EBADF and does not run the callback.
local function uv_write(handle, data, callback)
  local ok, ret, err = pcall(function() return handle:write(data, callback) end)
  if not ok or ret == nil then return false, ok and (err or "write failed") or ret end
  return true
end

local function read_file(path)
  local stat = vim.uv.fs_stat(path)
  if type(stat) ~= "table" or stat.type ~= "file" then return nil end
  local fd = io.open(path, "rb")
  if not fd then return nil end
  local data = fd:read("*a")
  fd:close()
  return data or ""
end

local function status_head(status, reason, extra, body)
  local lines = { string.format("HTTP/1.1 %d %s", status, reason) }
  for i = 1, #extra do
    lines[#lines + 1] = extra[i]
  end
  lines[#lines + 1] = "Content-Length: " .. tostring(#(body or ""))
  lines[#lines + 1] = "Connection: close"
  return table.concat(lines, "\r\n") .. "\r\n\r\n"
end

local function sse_frame(event, data)
  return "event: " .. event .. "\ndata: " .. vim.json.encode(data) .. "\n\n"
end

drop = function(server, client)
  if client.dropped then return end
  client.dropped = true
  for i = #server.clients, 1, -1 do
    if server.clients[i] == client then table.remove(server.clients, i) end
  end
  for i = #server.sse, 1, -1 do
    if server.sse[i] == client then table.remove(server.sse, i) end
  end
  if client.handle and not client.handle:is_closing() then client.handle:close() end
end

maybe_finish = function(server, client)
  if client.dropped or client.mode == "sse" or not client.response_done then return end
  if client.mode == "drain" and client.drain_left > 0 and not client.saw_eof then return end
  drop(server, client)
end

queue_writes = function(client, next_chunk, on_done)
  local finished = false
  local function finish(err)
    if finished then return end
    finished = true
    on_done(err)
  end
  local function write_one(chunk)
    if client.dropped or not client.handle or client.handle:is_closing() then
      finish("dropped")
      return
    end
    local queued, werr = uv_write(client.handle, chunk, function(cb_err)
      if client.dropped or cb_err then
        finish(cb_err or "dropped")
        return
      end
      local nxt = next_chunk()
      if not nxt then
        finish(nil)
        return
      end
      write_one(nxt)
    end)
    if not queued then finish(werr or "write failed") end
  end
  local first = next_chunk()
  if not first then
    finish(nil)
    return
  end
  write_one(first)
end

send_body = function(server, client, head, body)
  client.started = true
  body = body or ""
  local sent_head = false
  local pos = 1
  queue_writes(client, function()
    if not sent_head then
      sent_head = true
      return head
    end
    if pos > #body then return nil end
    local last = math.min(pos + CHUNK - 1, #body)
    local part = body:sub(pos, last)
    pos = last + 1
    return part
  end, function(err)
    client.response_done = true
    if err then
      drop(server, client)
      return
    end
    maybe_finish(server, client)
  end)
end

local function send_status(server, client, status, reason, extra, body)
  body = body or reason
  send_body(server, client, status_head(status, reason, extra or {}, body), body)
end

local function send_file(server, client, path, content_type, extra)
  local data = read_file(path)
  if not data then
    send_status(server, client, 404, "Not Found", {}, "Not Found")
    return
  end
  local headers = { "Content-Type: " .. content_type }
  for i = 1, #(extra or {}) do
    headers[#headers + 1] = extra[i]
  end
  send_status(server, client, 200, "OK", headers, data)
end

write_to_sse = function(server, payload)
  local list = {}
  for i = 1, #server.sse do
    list[i] = server.sse[i]
  end
  for _, client in ipairs(list) do
    if not client.dropped and client.handle and not client.handle:is_closing() then
      local queued = uv_write(client.handle, payload, function(werr)
        if werr then drop(server, client) end
      end)
      if not queued then drop(server, client) end
    end
  end
end

local function send_pdf(server, client)
  local path = server.opts.get_pdf_path()
  if type(path) ~= "string" or path == "" then
    send_status(server, client, 404, "Not Found", {}, "Not Found")
    return
  end
  send_file(server, client, path, "application/pdf", { "Cache-Control: no-store" })
end

local function send_events(server, client)
  -- Build the hello payload before marking the client SSE. A throw here must
  -- still be able to send 500; mode = "sse" means bytes may already be out.
  local payload = table.concat({
    "HTTP/1.1 200 OK",
    "Content-Type: text/event-stream",
    "Cache-Control: no-cache",
    "Connection: keep-alive",
    "",
    "",
  }, "\r\n") .. sse_frame("hello", server.opts.get_hello())
  client.mode = "sse"
  client.started = true
  server.sse[#server.sse + 1] = client
  local queued = uv_write(client.handle, payload, function(werr)
    if werr then drop(server, client) end
  end)
  if not queued then drop(server, client) end
end

local function send_inverse(server, client, body)
  local ok, decoded = pcall(vim.json.decode, body)
  if not ok or type(decoded) ~= "table" then
    send_status(server, client, 400, "Bad Request", {}, "Bad Request")
    return
  end
  local page, x, y = decoded.page, decoded.x, decoded.y
  if type(page) ~= "number" or type(x) ~= "number" or type(y) ~= "number" then
    send_status(server, client, 400, "Bad Request", {}, "Bad Request")
    return
  end
  -- Spec: on_inverse runs on the main loop, not inside the socket callback.
  vim.schedule(function() server.opts.on_inverse(page, x, y) end)
  send_body(
    server,
    client,
    table.concat({
      "HTTP/1.1 204 No Content",
      "Content-Length: 0",
      "Connection: close",
      "",
      "",
    }, "\r\n"),
    ""
  )
end

local function dispatch(server, client, raw)
  local header_end = raw:find("\r\n\r\n", 1, true)
  local head = header_end and raw:sub(1, header_end - 1) or raw
  local body = header_end and raw:sub(header_end + 4) or ""
  local request_line = head:match("^[^\r\n]+") or ""
  local method, target = request_line:match("^(%u+)%s+(%S+)%s+HTTP/%d%.%d$")
  if not method then
    send_status(server, client, 400, "Bad Request", {}, "Bad Request")
    return
  end
  local kind, rel = route_target(server.token, target)
  if kind == "index" and method == "GET" then
    send_file(server, client, server.root .. "/index.html", "text/html", nil)
  elseif kind == "file" and method == "GET" then
    send_file(server, client, server.root .. "/" .. rel, M.mime(rel), nil)
  elseif kind == "pdf" and method == "GET" then
    send_pdf(server, client)
  elseif kind == "events" and method == "GET" then
    send_events(server, client)
  elseif kind == "inverse" and method == "POST" then
    send_inverse(server, client, body)
  else
    send_status(server, client, 404, "Not Found", {}, "Not Found")
  end
end

local function begin_413(server, client, drain_left)
  client.handled = true
  client.drain_left = drain_left or 0
  client.mode = client.drain_left > 0 and "drain" or "close"
  client.buf = ""
  local body = "Payload Too Large"
  send_body(
    server,
    client,
    status_head(413, "Payload Too Large", {
      "Content-Type: text/plain",
    }, body),
    body
  )
end

local function on_read(server, client, err, data)
  if client.dropped then return end
  if err or not data then
    client.saw_eof = true
    if client.mode == "sse" or not client.handled then
      drop(server, client)
      return
    end
    maybe_finish(server, client)
    return
  end
  if client.mode == "sse" or client.mode == "close" then return end
  if client.mode == "drain" then
    client.drain_left = client.drain_left - #data
    if client.drain_left <= 0 then
      client.mode = "close"
      maybe_finish(server, client)
    end
    return
  end
  if client.handled then return end

  client.buf = client.buf .. data
  local header_end = client.buf:find("\r\n\r\n", 1, true)
  local headers_bytes = header_end and (header_end + 3) or nil
  local cl = header_end and content_length(client.buf:sub(1, header_end - 1)) or nil
  local request_size = headers_bytes and (headers_bytes + (cl or 0)) or nil
  local overflow = #client.buf > MAX_REQUEST or (request_size ~= nil and request_size > MAX_REQUEST)
  if overflow then
    local have = 0
    if headers_bytes and cl then have = math.max(0, #client.buf - headers_bytes) end
    local drain_left = cl and math.max(0, cl - have) or 0
    begin_413(server, client, drain_left)
    return
  end
  if not request_size or #client.buf < request_size then return end

  local raw = client.buf:sub(1, request_size)
  client.buf = ""
  client.handled = true
  client.mode = "pending"
  -- Reply on this callback. vim.system():wait() pumps libuv but not the
  -- vim.schedule queue, so deferring the response deadlocks curl. Editor API
  -- stays out of this path; on_inverse is scheduled by the inverse handler.
  if client.dropped or server.stopped then return end
  local ok = pcall(dispatch, server, client, raw)
  if ok or client.dropped then return end
  if client.started then
    drop(server, client)
    return
  end
  local sent = pcall(
    function()
      send_status(server, client, 500, "Internal Server Error", {
        "Content-Type: text/plain",
      }, "Internal Server Error")
    end
  )
  if not sent then drop(server, client) end
end

local function accept(server)
  if server.stopped or not server.handle or server.handle:is_closing() then return end
  local handle = vim.uv.new_tcp()
  if not handle then return end
  if server.handle:accept(handle) ~= 0 then
    handle:close()
    return
  end
  handle:nodelay(true)
  local client = {
    handle = handle,
    buf = "",
    mode = "read",
    dropped = false,
    handled = false,
    response_done = false,
    saw_eof = false,
    drain_left = 0,
  }
  server.clients[#server.clients + 1] = client
  local rr = handle:read_start(function(err, data) on_read(server, client, err, data) end)
  if rr ~= 0 then drop(server, client) end
end

function M.mime(path)
  local ext = path:match("%.([^./\\]+)$")
  if not ext then return "application/octet-stream" end
  return MIME[ext:lower()] or "application/octet-stream"
end

function Server:broadcast(event, data) write_to_sse(self, sse_frame(event, data)) end

function Server:client_count()
  local n = 0
  for i = 1, #self.sse do
    if not self.sse[i].dropped then n = n + 1 end
  end
  return n
end

function Server:stop()
  if self.stopped then return end
  self.stopped = true
  if self.timer and not self.timer:is_closing() then
    self.timer:stop()
    self.timer:close()
  end
  self.timer = nil
  local clients = self.clients
  self.clients = {}
  self.sse = {}
  for i = 1, #clients do
    local client = clients[i]
    if not client.dropped then
      client.dropped = true
      if client.handle and not client.handle:is_closing() then client.handle:close() end
    end
  end
  if self.handle and not self.handle:is_closing() then self.handle:close() end
  self.handle = nil
end

function M.start(opts)
  local host = opts.host or "127.0.0.1"
  local port = opts.port or 0
  local handle = vim.uv.new_tcp()
  if not handle then return nil, "tcp handle allocation failed" end
  local bound, bind_err = handle:bind(host, port)
  if bound ~= 0 then
    handle:close()
    return nil, string.format("bind %s:%s failed: %s", host, tostring(port), tostring(bind_err))
  end
  local addr = handle:getsockname()
  if not addr or not addr.port then
    handle:close()
    return nil, string.format("getsockname %s:%s failed", host, tostring(port))
  end
  -- libuv sets SO_REUSEADDR, so on macOS a second bind() succeeds and listen()
  -- is what fails with EADDRINUSE. The error string must name the port.
  local actual = addr.port
  local server = setmetatable({
    handle = handle,
    port = actual,
    url = string.format("http://%s:%d/%s/", host, actual, opts.token),
    token = opts.token,
    root = trim_slash(opts.static_root or ""),
    opts = opts,
    clients = {},
    sse = {},
    stopped = false,
  }, Server)
  local listened, listen_err = handle:listen(128, function(err)
    if err or server.stopped then return end
    accept(server)
  end)
  if listened ~= 0 then
    server.stopped = true
    handle:close()
    return nil, string.format("listen %s:%d failed: %s", host, actual, tostring(listen_err))
  end
  local timer = vim.uv.new_timer()
  server.timer = timer
  timer:start(HEARTBEAT_MS, HEARTBEAT_MS, function()
    if server.stopped then return end
    write_to_sse(server, ": ping\n\n")
  end)
  return server, nil
end

return M
