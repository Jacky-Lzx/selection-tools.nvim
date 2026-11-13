-- Optional shared colors; ordinary standard-highlight defaults remain standalone.
local M = {}
local initialized, stop = false, nil

-- Public groups are theme/user-owned; refresh only our private defaults.
function M.define(name, value, fallback)
  local api = vim.api
  local target = "SelectionToolsDefault" .. name:sub(#"SelectionTools" + 1)
  local function empty(group)
    return vim.tbl_isempty(api.nvim_get_hl(0, { name = group, link = true, create = false }))
  end
  if not fallback or empty(target) then
    local definition = vim.deepcopy(value)
    definition.default = nil
    api.nvim_set_hl(0, target, definition)
  end
  api.nvim_set_hl(0, name, { link = target, default = not empty(name) })
end

function M.todo_highlights(c)
  local colors = c and c.palette
    or {
      blue = "#89b4fa",
      red = "#f38ba8",
      yellow = "#f9e2af",
      peach = "#fab387",
      mauve = "#cba6f7",
      green = "#a6e3a1",
      teal = "#94e2d5",
    }
  for kind, color in pairs({
    Todo = "blue",
    Fix = "red",
    Hack = "peach",
    Warn = "yellow",
    Perf = "mauve",
    Note = "teal",
    Test = "green",
  }) do
    M.define("SelectionToolsTodo" .. kind, {
      fg = c and c.ui.float_bg or "#1e1e2e",
      bg = colors[color],
      bold = true,
    }, not c)
  end
end

local function apply(c)
  M.todo_highlights(c)
  local groups = {
    SelectionToolsBorder = { fg = c.ui.border, bg = c.ui.float_bg },
    SelectionToolsSelected = { fg = c.ui.selection_fg, bg = c.ui.selection_bg },
    SelectionToolsMatch = { fg = c.ui.search_fg, bg = c.ui.search_bg },
    SelectionToolsMarked = { fg = c.ui.accent, bold = true },
    SelectionToolsUnmarked = { fg = c.ui.muted },
    SelectionToolsMarkSeparator = { fg = c.ui.subtle },
    SelectionToolsCount = { fg = c.ui.muted, italic = false },
    SelectionToolsFileIcon = { fg = c.ui.muted },
    SelectionToolsDirectoryIcon = { fg = c.palette.blue },
    SelectionToolsFileLocation = { fg = c.ui.muted, italic = false },
    SelectionToolsText = { fg = c.ui.float_fg },
    SelectionToolsPath = { fg = c.palette.blue },
    SelectionToolsPosition = { fg = c.ui.muted, italic = false },
    SelectionToolsTime = { fg = c.palette.yellow },
    SelectionToolsPreviewLine = { bg = c.ui.cursorline_bg },
    SelectionToolsPreviewMatch = { fg = c.ui.search_fg, bg = c.ui.search_bg },
    SelectionToolsPreviewTrack = { fg = c.ui.border, bg = c.ui.float_bg },
    SelectionToolsPreviewThumb = { fg = c.ui.accent, bg = c.ui.float_bg },
  }
  for name, value in pairs(groups) do
    M.define(name, value)
  end
end

local function attach()
  local themes = package.loaded.theme_tools
  if not stop and type(themes) == "table" and type(themes.on_change) == "function" then
    stop = themes.on_change("selection-tools", apply)
  end
end

function M.setup()
  if initialized then
    return
  end
  initialized = true
  local group = vim.api.nvim_create_augroup("SelectionToolsTheme", { clear = true })
  vim.api.nvim_create_autocmd("User", { group = group, pattern = "ThemeToolsReady", callback = attach })
  vim.api.nvim_create_autocmd("ColorScheme", { group = group, callback = attach })
  attach()
end

function M.dispose()
  if stop then
    stop()
    stop = nil
  end
  initialized = false
  pcall(vim.api.nvim_del_augroup_by_name, "SelectionToolsTheme")
end

return M
