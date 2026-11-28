-- Single active preview. session_id is the iTerm session of the preview pane;
-- bufnr is the buffer it was opened for, so auto-close can match the exact
-- buffer instead of firing on any markdown buffer. backend is "markdown" or
-- "tex"; callers that omit it (the markdown path) get "markdown".
local M = {
  session_id = nil,
  last_url = nil,
  bufnr = nil,
  backend = nil,
}

function M.set(session_id, url, bufnr, backend)
  M.session_id = session_id
  M.last_url = url
  M.bufnr = bufnr
  if backend == nil then backend = "markdown" end
  M.backend = backend
end

function M.clear()
  M.session_id = nil
  M.last_url = nil
  M.bufnr = nil
  M.backend = nil
end

function M.has_session() return type(M.session_id) == "string" and M.session_id ~= "" end

return M
