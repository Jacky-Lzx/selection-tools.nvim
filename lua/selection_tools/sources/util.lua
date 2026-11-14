local M = {}
local api = vim.api

function M.path(path, cwd)
  if path:match("^[/\\]") or path:match("^%a:[/\\]") then
    return vim.fs.normalize(path)
  end
  return vim.fs.normalize(vim.fs.joinpath(cwd or vim.fn.getcwd(), path))
end

-- Resolve without moving focus: native protection governs replacement, while
-- ordinary editors take precedence over unlocked scratch/start-screen windows.
function M.file_window(preferred)
  local tab = api.nvim_get_current_tabpage()
  local candidates = { api.nvim_get_current_win(), preferred or 0, vim.fn.win_getid(vim.fn.winnr("#")) }
  vim.list_extend(candidates, api.nvim_tabpage_list_wins(tab))
  for _, kind in ipairs({ "", "nofile" }) do
    for _, win in ipairs(candidates) do
      if
        win ~= 0
        and api.nvim_win_is_valid(win)
        and api.nvim_win_get_tabpage(win) == tab
        and api.nvim_win_get_config(win).relative == ""
        and not vim.wo[win].previewwindow
        and not (vim.fn.exists("+winfixbuf") == 1 and vim.wo[win].winfixbuf)
        and vim.bo[api.nvim_win_get_buf(win)].buftype == kind
      then
        return win
      end
    end
  end
end

-- Only confirmation creates a missing editor. Cancelling preserves the sidebar.
function M.focus_file_window(preferred, command)
  local win = M.file_window(preferred)
  if win then
    api.nvim_set_current_win(win)
    if command then
      -- Explicit splits keep the start screen; never clone its scratch buffer
      -- or trigger its leave/cleanup handlers from the new editor window.
      if vim.bo[api.nvim_win_get_buf(win)].buftype ~= "" then
        command = command == "split" and "new" or command == "vsplit" and "vnew" or command
      end
      vim.cmd(command)
    end
  else
    local create = command == "split" and "new" or command == "tabnew" and "tabnew" or "vnew"
    vim.cmd("rightbelow " .. create)
  end
end

function M.jump(item)
  if not item then
    return
  end
  local buf = item.bufnr or (item.file and vim.fn.bufadd(item.file))
  if not buf or not api.nvim_buf_is_valid(buf) then
    return
  end
  M.focus_file_window()
  vim.cmd("normal! m'")
  vim.bo[buf].buflisted = true
  api.nvim_set_current_buf(buf)
  if item.pos then
    local row = math.max(1, math.min(item.pos[1], api.nvim_buf_line_count(buf)))
    local line = api.nvim_buf_get_lines(buf, row - 1, row, false)[1] or ""
    api.nvim_win_set_cursor(0, { row, math.max(0, math.min(item.pos[2] or 0, #line)) })
    vim.cmd("normal! zvzz")
  end
end

function M.format(item)
  return item.text
end

function M.location(file, row, col, text, cwd)
  local prefix = ("%s:%d:%d: "):format(file, row, col + 1)
  local code = (text or ""):gsub("[\r\n]+$", "")
  return {
    file = M.path(file, cwd),
    display_file = file,
    pos = { row, col },
    text = prefix .. code,
    code = code,
    content_offset = #prefix,
  }
end

function M.capture()
  return {
    win = api.nvim_get_current_win(),
    buf = api.nvim_get_current_buf(),
    cursor = api.nvim_win_get_cursor(0),
    tick = api.nvim_buf_get_changedtick(0),
    mode = api.nvim_get_mode().mode,
  }
end

function M.context(origin, fn, unchanged)
  if
    not api.nvim_win_is_valid(origin.win)
    or not api.nvim_buf_is_valid(origin.buf)
    or api.nvim_win_get_buf(origin.win) ~= origin.buf
    or (unchanged and api.nvim_buf_get_changedtick(origin.buf) ~= origin.tick)
  then
    vim.notify("selection-tools: original buffer or window changed", vim.log.levels.WARN)
    return
  end
  return api.nvim_win_call(origin.win, fn)
end

function M.preview(ctx)
  local item = ctx.item
  ctx.set_lines(
    item.lines or vim.split(item.detail or item.text or "", "\n", { plain = true }),
    item.ft or "text",
    item.text
  )
end

function M.definition(callback, sid, lnum, script_name)
  if type(callback) == "function" then
    local info = debug.getinfo(callback, "S")
    if info and info.source:sub(1, 1) == "@" then
      return { file = info.source:sub(2), pos = { math.max(1, info.linedefined), 0 } }
    end
  end
  if sid and sid > 0 then
    if script_name then
      local file = script_name(sid)
      if file then
        return { file = file, pos = { math.max(1, lnum or 1), 0 } }
      end
    else
      for _, script in ipairs(vim.fn.getscriptinfo()) do
        if script.sid == sid and script.name ~= "" then
          return { file = script.name, pos = { math.max(1, lnum or 1), 0 } }
        end
      end
    end
  end
end

-- Keep the script index local to one picker; later pickers see newly loaded scripts.
function M.definitions()
  local scripts
  local function script_name(sid)
    if not scripts then
      scripts = {}
      for _, script in ipairs(vim.fn.getscriptinfo()) do
        if script.name ~= "" then
          scripts[script.sid] = script.name
        end
      end
    end
    return scripts[sid]
  end
  return function(callback, sid, lnum)
    return M.definition(callback, sid, lnum, script_name)
  end
end

function M.show(item)
  vim.cmd("botright new")
  local buf = api.nvim_get_current_buf()
  vim.bo[buf].buftype, vim.bo[buf].bufhidden, vim.bo[buf].swapfile = "nofile", "wipe", false
  vim.bo[buf].buflisted = false
  api.nvim_buf_set_lines(buf, 0, -1, false, item.lines or vim.split(item.detail or item.text, "\n", { plain = true }))
  vim.bo[buf].filetype = item.ft or "text"
  vim.bo[buf].modified, vim.bo[buf].modifiable = false, false
end

-- Defer the first batch until the UI can redraw, then yield between batches.
-- produce(checkpoint) returns candidates; done optionally consumes them internally.
function M.collect(ctx, produce, done)
  local cancelled, timer, deadline, units = false, nil, 0, 0
  local function current()
    return not cancelled and not ctx.is_cancelled()
  end
  local thread = coroutine.create(function()
    return produce(function()
      units = units + 1
      if units >= 2048 or vim.uv.hrtime() >= deadline then
        coroutine.yield()
      end
    end)
  end)
  local step
  step = function()
    timer = nil
    if not current() then
      return
    end
    deadline, units = vim.uv.hrtime() + 2000000, 0
    local ok, result = coroutine.resume(thread)
    if not current() then
      return
    end
    if not ok then
      ctx.fail(result)
    elseif coroutine.status(thread) == "dead" then
      if done then
        done(result)
      else
        ctx.set_items(result)
        ctx.done()
      end
    else
      timer = vim.defer_fn(step, 1)
    end
  end
  timer = vim.defer_fn(step, 1)
  return function()
    cancelled = true
    if timer and not timer:is_closing() then
      timer:stop()
      timer:close()
    end
  end
end

function M.rg(opts, ctx, pattern, transform)
  local process, timer
  local function start()
    timer = nil
    if ctx.is_cancelled() then
      return
    end
    if vim.fn.executable(opts.command or "rg") ~= 1 then
      ctx.fail("search requires ripgrep (rg)")
      return
    end
    local cmd = {
      opts.command or "rg",
      "--json",
      ({ smart = "--smart-case", sensitive = "--case-sensitive", ignore = "--ignore-case" })[opts.case or "ignore"],
      "--color",
      "never",
      "--glob",
      "!.git/**",
    }
    if opts.regex ~= true then
      cmd[#cmd + 1] = "--fixed-strings"
    end
    if opts.hidden then
      cmd[#cmd + 1] = "--hidden"
    end
    if opts.ignored then
      cmd[#cmd + 1] = "--no-ignore"
    end
    for _, glob in ipairs(opts.globs or {}) do
      vim.list_extend(cmd, { "--glob", glob })
    end
    vim.list_extend(cmd, { "-e", pattern, "--", "." })
    process = require("selection_tools.stream").start(cmd, opts, ctx, function(line)
      local event = vim.json.decode(line)
      if event.type ~= "match" then
        return
      end
      local data = event.data
      local function value(field)
        return field.text or vim.base64.decode(field.bytes)
      end
      local sub = data.submatches[1]
      local item = M.location(
        value(data.path):gsub("^%./", ""),
        data.line_number,
        sub and sub.start or 0,
        value(data.lines),
        ctx.cwd
      )
      item.match_text = sub and value(sub.match) or ""
      item.match_ranges, item.line_matches = {}, {}
      for _, match in ipairs(data.submatches) do
        item.line_matches[#item.line_matches + 1] = { match.start, match["end"] }
        item.match_ranges[#item.match_ranges + 1] =
          { item.content_offset + match.start, item.content_offset + match["end"] }
      end
      return transform and transform(item, data) or not transform and item or nil
    end)
  end
  if (opts.debounce_ms or 30) > 0 then
    timer = vim.defer_fn(start, opts.debounce_ms or 30)
  else
    start()
  end
  return function()
    if timer and not timer:is_closing() then
      timer:stop()
      timer:close()
    end
    if process then
      process()
    end
  end
end

return M
