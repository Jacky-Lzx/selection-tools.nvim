local util = require("selection_tools.sources.util")

-- Classify by extension without opening every search result. Unknown extensions
-- and extensionless files stay with text, including custom source formats.
local non_text = {}
for extension in
  ([[pdf svg png jpg jpeg gif webp avif heic ico bmp tiff tif
  zip gz bz2 xz zst tar tgz 7z rar
  mp3 mp4 m4a m4v mov mkv wav flac ogg webm avi
  ttf otf woff woff2 eot
  exe dll so dylib a o obj class pyc bin wasm
  doc docx xls xlsx ppt pptx odt ods odp sqlite sqlite3 db]]):gmatch("%S+")
do
  non_text[extension] = true
end

local function file_priority(path)
  local extension = path:match("%.([^./]+)$")
  return extension and non_text[extension:lower()] and 1 or 0
end

return function(opts)
  local target = util.file_window()
  local cwd = vim.fn.fnamemodify(opts.cwd or vim.fn.getcwd(), ":p")
  return {
    prompt = "Files",
    multi = true,
    search_options = true,
    preview = { enabled = true },
    cwd = cwd,
    components = not opts.format_item and {
      require("selection_tools.components").icon(),
      require("selection_tools.components").path({ field = "text", path_format = false }),
    } or nil,
    format_item = function(item)
      return item.text
    end,
    finder = function(ctx)
      local opts, cwd = ctx.opts, ctx.cwd
      local cmd
      if vim.fn.executable("fd") == 1 and #(opts.globs or {}) == 0 then
        cmd = { "fd", "--type", "f", "--color", "never", "--print0", "--exclude", ".git" }
        if opts.hidden then
          cmd[#cmd + 1] = "--hidden"
        end
        if opts.ignored then
          cmd[#cmd + 1] = "--no-ignore"
        end
      elseif vim.fn.executable("rg") == 1 then
        cmd = { "rg", "--files", "--null", "--glob", "!.git/**" }
        if opts.hidden then
          cmd[#cmd + 1] = "--hidden"
        end
        if opts.ignored then
          cmd[#cmd + 1] = "--no-ignore"
        end
      else
        ctx.fail("file search requires fd or ripgrep (rg)")
        return
      end
      for _, glob in ipairs(opts.globs or {}) do
        vim.list_extend(cmd, { "--glob", glob })
      end
      local process = vim.system(cmd, { cwd = cwd }, function(result)
        if ctx.is_cancelled() then
          return
        end
        if result.code ~= 0 and not (result.code == 1 and result.stderr == "") then
          ctx.fail(result.stderr ~= "" and result.stderr or ("file search exited with code " .. result.code))
          return
        end
        local paths = vim.split(result.stdout or "", "\0", { plain = true, trimempty = true })
        -- Both matchers retain input order on equal scores (skim uses index
        -- as its tiebreak). Set that order here, without overriding relevance.
        table.sort(paths, function(a, b)
          local first, second = file_priority(a), file_priority(b)
          return first < second or first == second and a < b
        end)
        local items = {}
        for _, path in ipairs(paths) do
          path = path:gsub("^%./", "")
          items[#items + 1] = { text = path, file = vim.fs.joinpath(cwd, path) }
        end
        ctx.set_items(items)
        ctx.done()
      end)
      return function()
        if not process:is_closing() then
          process:kill(15)
        end
      end
    end,
    on_choice = function(item, _, selected)
      if item then
        -- bufadd avoids Ex parsing for spaces, bars, percent signs and newlines.
        local buffers = {}
        for _, value in ipairs(selected or { item }) do
          local buf = vim.fn.bufadd(value.file)
          vim.bo[buf].buflisted = true
          buffers[#buffers + 1] = buf
        end
        util.focus_file_window(target)
        vim.api.nvim_set_current_buf(buffers[1])
      end
    end,
  }
end
