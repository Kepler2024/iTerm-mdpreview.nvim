local project = require("iterm-preview.tex.project")

local M = {}

local function default_runner(cmd, opts, on_exit) return vim.system(cmd, opts, on_exit) end

-- vim.system invokes on_exit on the libuv loop. project.normalize() calls
-- vim.fn, so parsing and the user callback always run via vim.schedule.
local function deliver(parse, cb, result)
  local stdout = type(result) == "table" and result.stdout or nil
  vim.schedule(function()
    if type(stdout) ~= "string" then
      cb(nil)
      return
    end
    cb(parse(stdout))
  end)
end

-- vim.system throws ENOENT before on_exit when synctex is not on PATH.
-- Settle at most once so a runner that calls on_exit and then throws
-- cannot schedule cb a second time.
local function invoke(run, cmd, parse, cb)
  local settled = false
  local function settle(result)
    if settled then return end
    settled = true
    if result == nil then
      vim.schedule(function() cb(nil) end)
      return
    end
    deliver(parse, cb, result)
  end
  local ok = pcall(run, cmd, { text = true }, settle)
  if not ok then settle(nil) end
end

function M.parse_view(stdout)
  if type(stdout) ~= "string" then return nil end
  local page, x, y
  for line in stdout:gmatch("[^\r\n]+") do
    if not page then
      local value = line:match("^Page:(%d+)$")
      if value then page = tonumber(value) end
    end
    if not x then
      local value = line:match("^x:([%+%-]?%d+%.?%d*)$")
      if value then x = tonumber(value) end
    end
    if not y then
      local value = line:match("^y:([%+%-]?%d+%.?%d*)$")
      if value then y = tonumber(value) end
    end
    if page and x and y then return { page = page, x = x, y = y } end
  end
  return nil
end

function M.parse_edit(stdout)
  if type(stdout) ~= "string" then return nil end
  local file, line_no, column
  for line in stdout:gmatch("[^\r\n]+") do
    if not file then
      local value = line:match("^Input:(.+)$")
      if value and value ~= "" then file = value end
    end
    if not line_no then
      local value = line:match("^Line:(%-?%d+)$")
      if value then line_no = tonumber(value) end
    end
    if not column then
      local value = line:match("^Column:(%-?%d+)$")
      if value then column = tonumber(value) end
    end
    if file and line_no and column then
      return {
        file = project.normalize(file),
        line = line_no,
        col = math.max(column, 0),
      }
    end
  end
  return nil
end

function M.forward(pdf, file, line, col, cb, runner)
  local cmd = { "synctex", "view", "-i", line .. ":" .. col .. ":" .. file, "-o", pdf }
  invoke(runner or default_runner, cmd, M.parse_view, cb)
end

function M.inverse(pdf, page, x, y, cb, runner)
  local cmd = { "synctex", "edit", "-o", page .. ":" .. x .. ":" .. y .. ":" .. pdf }
  invoke(runner or default_runner, cmd, M.parse_edit, cb)
end

return M
