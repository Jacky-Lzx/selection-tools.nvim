local selection = require("selection_tools")
local components = require("selection_tools.components")

local function name(item)
  return item.name or item.id
end

---Show command names and descriptions in a vim.ui.select-compatible picker.
return function(items, opts, on_choice)
  local width = 1
  for _, item in ipairs(items) do
    width = math.max(width, vim.fn.strdisplaywidth(name(item)))
  end

  return selection.select(
    items,
    vim.tbl_extend("force", {}, opts or {}, {
      components = {
        components.text({ get = name, width = width, hl = "Identifier" }),
        components.text({ field = "label", grow = 1, priority = 80, truncate = "match", hl = "Comment" }),
      },
      resume = false,
      multi = false,
    }),
    on_choice
  )
end
