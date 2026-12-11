local file = require("base_tools.file")
local M = {}
local sessions = {}

local function path(opts)
  return opts.path or (vim.fn.stdpath("state") .. "/selection-tools/history.json")
end

function M.get(key, opts)
  local store = opts.persist and path(opts) or "session"
  if not sessions[store] then
    local data = {}
    if opts.persist then
      local ok, value = pcall(function()
        return vim.json.decode(table.concat(vim.fn.readfile(store), "\n"))
      end)
      if ok and type(value) == "table" then
        data = value
      end
    end
    sessions[store] = data
  end
  local ret = {}
  for _, value in ipairs(type(sessions[store][key]) == "table" and sessions[store][key] or {}) do
    if type(value) == "string" then
      ret[#ret + 1] = value
    end
  end
  return ret
end

function M.add(key, query, opts)
  if query == "" then
    return
  end
  local values = M.get(key, opts)
  values = vim.tbl_filter(function(value)
    return value ~= query
  end, values)
  values[#values + 1] = query
  while #values > math.max(1, opts.limit) do
    table.remove(values, 1)
  end
  local store = opts.persist and path(opts) or "session"
  sessions[store][key] = values
  if opts.persist then
    local ok, err = pcall(function()
      vim.fn.mkdir(vim.fs.dirname(store), "p")
      local written, write_error = file.write_atomic(store, vim.json.encode(sessions[store]) .. "\n")
      assert(written, write_error)
    end)
    if not ok then
      vim.notify("selection-tools: could not save history: " .. tostring(err), vim.log.levels.WARN)
    end
  end
end

return M
