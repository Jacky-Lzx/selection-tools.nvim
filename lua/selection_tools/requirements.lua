local M = {}
local required_base_tools = "^0.1.17"

function M.check()
  if vim.fn.has("nvim-0.12") == 0 then
    return nil, "Neovim 0.12+ is required"
  end

  local ok, dependency = pcall(function()
    require("base_tools")
    return require("base_tools.dependency")
  end)
  if not ok then
    return nil, ("Could not load base-tools.nvim %s. %s"):format(required_base_tools, dependency)
  end

  local version, err = dependency.check("base_tools", required_base_tools)
  if not version then
    return nil, "base-tools.nvim " .. err
  end
  return version
end

return M
