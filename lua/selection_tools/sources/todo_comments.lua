local util = require("selection_tools.sources.util")
local kinds = {
  TODO = "Todo",
  FIX = "Fix",
  FIXME = "Fix",
  BUG = "Fix",
  FIXIT = "Fix",
  ISSUE = "Fix",
  HACK = "Hack",
  WARN = "Warn",
  WARNING = "Warn",
  PERF = "Perf",
  OPTIM = "Perf",
  OPTIMIZE = "Perf",
  NOTE = "Note",
  INFO = "Note",
  TEST = "Test",
  TESTING = "Test",
  PASSED = "Test",
  FAILED = "Fix",
}

return function(opts)
  require("selection_tools.theme").todo_highlights()
  local keywords = opts.keywords
  if not keywords then
    local config = package.loaded["todo-comments.config"]
    local definitions = config and config.options and config.options.keywords
    keywords = {}
    if definitions then
      for name, definition in pairs(definitions) do
        keywords[#keywords + 1] = name
        vim.list_extend(keywords, definition.alt or {})
      end
    else
      keywords = {
        "TODO",
        "FIX",
        "FIXME",
        "BUG",
        "FIXIT",
        "ISSUE",
        "HACK",
        "WARN",
        "WARNING",
        "PERF",
        "OPTIM",
        "OPTIMIZE",
        "NOTE",
        "INFO",
        "TEST",
        "TESTING",
        "PASSED",
        "FAILED",
      }
    end
  end
  local escaped, keyword_width = {}, 0
  for _, keyword in ipairs(keywords) do
    assert(keyword:match("^[%w_%-]+$"), "selection-tools: invalid TODO keyword")
    escaped[#escaped + 1] = keyword
    keyword_width = math.max(keyword_width, #keyword)
  end
  table.sort(escaped)
  return {
    prompt = "TODO comments",
    cwd = vim.fn.fnamemodify(opts.cwd or vim.fn.getcwd(), ":p"),
    multi = true,
    preview = { enabled = true },
    syntax = { enabled = true },
    components = not opts.format_item and {
      {
        kind = "text",
        searchable = false,
        priority = 110,
        get = function(item)
          return " " .. item.keyword .. string.rep(" ", keyword_width - #item.keyword + 1)
        end,
        highlights = function(item)
          return { { 0, keyword_width + 2, hl = "SelectionToolsTodo" .. (kinds[item.keyword] or "Todo") } }
        end,
      },
      { kind = "text", field = "code", grow = 1, truncate = "match" },
      { kind = "path", path_format = ":t", grow = 0, max_width = 40, align = "right" },
      { kind = "position", align = "right" },
      { kind = "icon" },
    } or nil,
    format_item = util.format,
    finder = function(ctx)
      if #escaped == 0 then
        ctx.set_items({})
        ctx.done()
        return
      end
      local search = vim.tbl_extend("force", {}, opts, { regex = true })
      return util.rg(search, ctx, "\\b(" .. table.concat(escaped, "|") .. ")\\s*:", function(item)
        item.keyword = item.match_text:match("^([%w_%-]+)")
        return item
      end)
    end,
    on_choice = util.jump,
  }
end
