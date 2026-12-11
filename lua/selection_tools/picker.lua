local api = vim.api
local ns = api.nvim_create_namespace("selection_tools")
local selection_ns = api.nvim_create_namespace("selection_tools_selection")
local count_ns = api.nvim_create_namespace("selection_tools_count")
local position_ns = api.nvim_create_namespace("selection_tools_preview_position")
local active
local empty_ranges = {}

---@class selection_tools.Picker
---@field input_buf integer
---@field list_buf integer
---@field input_win integer
---@field list_win integer
---@field closed boolean
---@field query string
---@field loading boolean
---@field syntax_pending boolean|nil
---@field entries table[]
---@field matches table[]
local Picker = {}
Picker.__index = Picker

local function notify(err)
  vim.notify("selection-tools: " .. tostring(err), vim.log.levels.ERROR)
end

local function single_line(value)
  return tostring(value):gsub("\r", "\\r"):gsub("\n", "\\n"):gsub("\t", "  "):gsub("%z", "\\0")
end

local function clip_cells(text, cells)
  if cells <= 0 then
    return ""
  end
  if vim.fn.strdisplaywidth(text) <= cells then
    return text
  end
  local count = vim.fn.strchars(text, true)
  repeat
    count = count - 1
    text = vim.fn.strcharpart(text, 0, count, true)
  until vim.fn.strdisplaywidth(text .. "…") <= cells or count == 0
  return text .. "…"
end

function Picker:owns_window(win)
  return win ~= nil
    and (win == self.input_win or win == self.list_win or win == self.preview_win or win == self.detail_win)
end

function Picker.for_window(win)
  win = win or api.nvim_get_current_win()
  local picker = active
  while picker do
    if not picker.closed and picker:owns_window(win) then
      return picker
    end
    picker = picker.parent
  end
end

function Picker:_defer_update(callback)
  if self.child then
    self.pending_updates = self.pending_updates or {}
    self.pending_updates[#self.pending_updates + 1] = callback
    return true
  end
  return false
end

function Picker:_resume_updates()
  local updates = self.pending_updates or {}
  self.pending_updates = nil
  if #updates > 0 then
    self.restore_pending = self.child_saved
    self.resuming = true
    for _, callback in ipairs(updates) do
      if self.closed then
        break
      end
      local ok, err = pcall(callback)
      if not ok then
        notify(err)
      end
    end
    self.resuming = nil
  end
  self.child_saved = nil
  if not self.closed then
    self:_apply_restore()
    self:_render()
  end
end

function Picker:_layout()
  self.resolved = require("selection_tools.layout").resolve(self.opts)
  for _, name in ipairs({ "frame", "input", "list", "preview" }) do
    if self.resolved[name] then
      self.resolved[name].zindex = self.resolved[name].zindex + (self.depth or 0) * 20
    end
  end
  self.height = self.resolved.height
  return self.resolved
end

function Picker:_draw_frame()
  if self.child or not self.frame_buf or not api.nvim_buf_is_valid(self.frame_buf) then
    return
  end
  local title, alignment = require("selection_tools.border_labels").resolve(self, "top", self.opts.prompt or "Select")
  if self.opts.layout.border ~= "none" then
    api.nvim_win_set_config(self.frame_win, {
      title = title and (" " .. single_line(title) .. " ") or "",
      title_pos = alignment,
    })
  end
  local lines = {}
  for i = 1, self.resolved.total_height do
    lines[i] = ""
  end
  for _, row in ipairs(self.resolved.separators) do
    lines[row + 1] = string.rep("─", self.resolved.width)
  end
  vim.bo[self.frame_buf].modifiable = true
  api.nvim_buf_set_lines(self.frame_buf, 0, -1, false, lines)
  vim.bo[self.frame_buf].modifiable = false
  api.nvim_buf_clear_namespace(self.frame_buf, ns, 0, -1)
  for _, row in ipairs(self.resolved.separators) do
    api.nvim_buf_set_extmark(self.frame_buf, ns, row, 0, { line_hl_group = "SelectionToolsBorder" })
  end
  self:_draw_separators()
  self:_draw_count()
end

function Picker:_draw_count()
  local marked = vim.tbl_count(self.marks)
  local status = self.error and "Error" or nil
  local current = self.matches[self.index] and self.index or 0
  local count = (" %d/%d%s%s "):format(
    current,
    #self.matches,
    status and (" · " .. status) or "",
    (marked > 0 and (" · " .. marked .. " selected") or "") .. (self.truncated and " · Limit reached" or "")
  )
  count = vim.fn.strcharpart(count, 0, self.resolved.width - 1)
  local input_width = self.resolved.width - vim.fn.strdisplaywidth(count)
  if api.nvim_win_get_width(self.input_win) ~= input_width then
    api.nvim_win_set_config(self.input_win, { width = input_width })
  end
  local input_row = self.opts.layout.input_position == "bottom" and self.resolved.total_height - 1 or 0
  api.nvim_buf_set_extmark(self.frame_buf, count_ns, input_row, 0, {
    id = 1,
    virt_text = { { count, "SelectionToolsCount" } },
    virt_text_pos = "right_align",
  })
end

local function scratch(filetype)
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  -- Completion plugins must not replace picker navigation or confirmation keys.
  vim.b[buf].completion = false
  -- Private UI buffers need no filetype plugins. A FileType handler can redraw
  -- Neovim's temporary buffer-call window over the source while we prepare it.
  api.nvim_buf_call(buf, function()
    vim.cmd("noautocmd setlocal filetype=" .. filetype)
  end)
  vim.bo[buf].swapfile = false
  return buf
end

function Picker:_draw_separators()
  if self.child then
    return
  end
  -- Native float borders cannot change their side character on individual rows.
  -- Overlay each divider across the sides as well, so the tee joints are continuous.
  local border = api.nvim_win_get_config(self.frame_win).border or {}
  local function char(index)
    local value = border[index]
    return type(value) == "table" and value[1] or (value or "")
  end
  local left, right = char(8), char(4)
  local joints = { ["│"] = { "├", "┤" }, ["║"] = { "╠", "╣" }, ["┃"] = { "┣", "┫" } }
  local horizontal = (left == "║" or right == "║") and "═"
    or ((left == "┃" or right == "┃") and "━" or "─")
  if not self.separator_buf or not api.nvim_buf_is_valid(self.separator_buf) then
    self.separator_buf = scratch("selection_tools_separator")
    self.separator_wins = {}
  end
  vim.bo[self.separator_buf].modifiable = true
  local lines, positions = {}, {}
  local progress = self.preview and self.preview.scroll:update()
  local preview_row = self.opts.layout.input_position == "bottom" and self.resolved.separators[1]
    or self.resolved.separators[#self.resolved.separators]
  local input_row = self.opts.layout.input_position == "bottom" and self.resolved.separators[#self.resolved.separators]
    or self.resolved.separators[1]
  local path = self.opts.cwd and vim.fn.fnamemodify(self.opts.cwd, ":~")
  local filters = self.opts.search_options and require("selection_tools.search_options").label(self.opts)
  for i, row in ipairs(self.resolved.separators) do
    local title, position
    if self.preview_win and row == preview_row then
      if self.opts.preview.title and self.preview_title then
        title, position = self.preview_title, "left"
      else
        title, position = path, self.opts.layout.title_pos
      end
    end
    if row == input_row then
      title, position = filters, self.opts.layout.title_pos
      if not self.preview_win and path then
        title = path .. (filters and (" · " .. filters) or "")
      end
    end
    local slot = i == #self.resolved.separators and "bottom" or "middle"
    title, position = require("selection_tools.border_labels").resolve(self, slot, title, position)
    local width, suffix = self.resolved.width, ""
    if self.preview_win and row == preview_row and progress then
      local text = clip_cells(progress, width - 4)
      if text ~= "" then
        suffix = " " .. text .. " " .. horizontal
        width = width - vim.fn.strdisplaywidth(suffix)
      end
    end
    local body = string.rep(horizontal, width)
    if title and width >= 4 then
      title = single_line(title)
      title = clip_cells(title, width - 4)
      local label = " " .. title .. " "
      local available = width - vim.fn.strdisplaywidth(label)
      local before = position == "center" and math.floor(available / 2)
        or (position == "right" and (available - 1) or 1)
      body = string.rep(horizontal, before) .. label .. string.rep(horizontal, available - before)
    end
    local start = joints[left] and joints[left][1] or left
    if suffix ~= "" then
      positions[i] = { #start + #body, #start + #body + #suffix - #horizontal }
    end
    lines[i] = start .. body .. suffix .. (joints[right] and joints[right][2] or right)
  end
  api.nvim_buf_set_lines(self.separator_buf, 0, -1, false, lines)
  vim.bo[self.separator_buf].modifiable = false
  api.nvim_buf_clear_namespace(self.separator_buf, position_ns, 0, -1)
  for i, range in pairs(positions) do
    api.nvim_buf_set_extmark(self.separator_buf, position_ns, i - 1, range[1], {
      end_col = range[2],
      hl_group = "SelectionToolsCount",
      priority = 110,
    })
  end
  for i in ipairs(lines) do
    api.nvim_buf_set_extmark(self.separator_buf, ns, i - 1, 0, { id = i, line_hl_group = "SelectionToolsBorder" })
  end
  for i, row in ipairs(self.resolved.separators) do
    local config = {
      relative = "editor",
      style = "minimal",
      border = "none",
      row = self.resolved.frame.row + row + (char(2) ~= "" and 1 or 0),
      col = self.resolved.frame.col,
      width = vim.fn.strdisplaywidth(lines[i]),
      height = 1,
      zindex = self.resolved.frame.zindex + 2,
      focusable = false,
      hide = self.mounting == true,
    }
    local win = self.separator_wins[i]
    if win and api.nvim_win_is_valid(win) then
      api.nvim_win_set_config(win, config)
    else
      win = api.nvim_open_win(self.separator_buf, false, vim.tbl_extend("force", config, { noautocmd = true }))
      self.separator_wins[i] = win
      vim.wo[win].wrap = false
      vim.wo[win].winhighlight = "Normal:NormalFloat,FloatBorder:SelectionToolsBorder"
    end
    api.nvim_win_set_cursor(win, { i, 0 })
  end
  for i = #self.separator_wins, #self.resolved.separators + 1, -1 do
    local win = table.remove(self.separator_wins, i)
    if api.nvim_win_is_valid(win) then
      api.nvim_win_close(win, true)
    end
  end
end

function Picker:_entry(item, index)
  if self.components then
    return self.components:entry(item, index)
  end
  local raw = tostring(self.opts.format_item and self.opts.format_item(item) or item)
  local display = single_line(raw)
  return {
    item = item,
    index = index,
    text = display,
    raw_text = (self.opts.highlight_item or self.opts.syntax.enabled) and raw ~= display and raw or nil,
  }
end

function Picker:_set_items(items)
  self.confirmation = nil
  assert(type(items) == "table", "finder results must be a list")
  local entries = {}
  for index, item in ipairs(items) do
    entries[index] = self:_entry(item, index)
  end
  self.entries, self.marks = entries, {}
  self.matcher:set_entries(entries)
  if self.list_buf then
    self:_filter()
  else
    self.matches = entries
  end
end

-- Stable priority groups retain each matcher's relevance order and positions.
function Picker:_rank_matches(matches, positions)
  if not self.opts.match_priority then
    return matches, positions
  end
  local ranked = {}
  for index, entry in ipairs(matches) do
    local priority = self.opts.match_priority(entry.item, entry.index)
    assert(
      type(priority) == "number" and priority == priority and math.abs(priority) < math.huge,
      "selection-tools: match_priority must return a finite number"
    )
    ranked[index] = { entry = entry, priority = priority, order = index }
  end
  table.sort(ranked, function(a, b)
    return a.priority < b.priority or a.priority == b.priority and a.order < b.order
  end)
  local ordered, highlights = {}, {}
  for index, value in ipairs(ranked) do
    ordered[index], highlights[index] = value.entry, positions[value.order]
  end
  return ordered, highlights
end

function Picker:_filter()
  if self.closed then
    return
  end
  if self.query == "" or self.opts.match == false or #self.entries == 0 then
    self.matcher:cancel()
    self.matching, self.match_backend = false, "none"
    self.positions, self.index, self.offset = {}, 1, 0
    self.matches, self.positions = self:_rank_matches(self.entries, {})
    self:_render()
    return
  end
  local query, generation = self.query, self.generation
  self.matcher.opts.case = self.opts.case
  local backend = self.matcher:select(self.query)
  self.matching, self.match_backend = backend == "skim", backend
  if self.matching then
    -- Keep the displayed rows, selection and preview until matching completes.
    self:_draw_frame()
  end
  self.matcher:run(self.query, backend, function(matches, positions, used)
    if self.closed then
      return
    end
    local function publish()
      if self.closed or self.query ~= query or self.generation ~= generation then
        return
      end
      local ordered, highlights = self:_rank_matches(matches, positions)
      self.matching, self.match_backend = false, used
      self.matches, self.positions, self.index, self.offset = ordered, highlights, 1, 0
      self:_apply_restore()
      self:_render()
    end
    if not self:_defer_update(publish) then
      publish()
    end
  end)
end

function Picker:_icon(entry)
  if self.components and not self.components.automatic_icon then
    return
  end
  local config = self.opts.item_icons
  if config == false or (type(config) == "table" and config.enabled == false) then
    return
  end
  local item = entry.item
  if
    not self.opts.format_icon and not (type(item) == "table" and (item.file or item.dir or item.bufnr or item.buf))
  then
    return
  end
  if not self.icon_resolver then
    self.icon_resolver = require("selection_tools.item_icons").new(self.opts)
  end
  return self.icon_resolver(entry)
end

local function map_ranges(entry, ranges)
  local highlights = {}
  local raw = entry.raw_text or entry.text
  local boundaries = {}
  for _, range in ipairs(type(ranges) == "table" and ranges or {}) do
    if type(range) == "table" and type(range[1]) == "number" and type(range[2]) == "number" then
      local first = math.max(0, math.min(#raw, math.floor(range[1])))
      local last = math.max(0, math.min(#raw, math.floor(range[2])))
      if first < last then
        highlights[#highlights + 1] = { first, last, hl = range.hl, priority = range.priority }
        boundaries[first], boundaries[last] = first, last
      end
    end
  end
  if entry.raw_text then
    local offsets = vim.tbl_keys(boundaries)
    table.sort(offsets)
    local controls = raw:gmatch("()[\r\n\t%z]")
    local next_control, added = controls(), 0
    for _, offset in ipairs(offsets) do
      while next_control and next_control <= offset do
        added, next_control = added + 1, controls()
      end
      boundaries[offset] = offset + added
    end
    for _, range in ipairs(highlights) do
      range[1], range[2] = boundaries[range[1]], boundaries[range[2]]
    end
  end
  return highlights
end

-- Source ranges use zero-based byte offsets in the formatted label. Resolve only
-- visible entries and account for the renderer escaping tabs and control bytes.
function Picker:_highlights(entry)
  if entry.highlights then
    return entry.highlights
  end
  entry.highlights = {}
  if not self.opts.highlight_item then
    return entry.highlights
  end
  local ok, ranges = pcall(self.opts.highlight_item, entry.item, entry.index)
  if not ok then
    if not self.highlight_warned then
      self.highlight_warned = true
      vim.notify("selection-tools: item highlighter failed: " .. tostring(ranges), vim.log.levels.WARN)
    end
    return entry.highlights
  end
  entry.highlights = map_ranges(entry, ranges)
  return entry.highlights
end

-- Matchers return character positions. Convert each consecutive run once, and
-- share the byte intervals between clipping and painting. The cache is pruned
-- to visible entries after each published frame.
function Picker:_match_ranges(entry, index)
  local positions = self.positions[index]
  if not positions and self.match_backend == "skim" then
    local query = self.opts.case == "ignore" and vim.fn.tolower(self.query) or self.query
    positions = vim.fn.matchfuzzypos({ entry.text }, query, { matchseq = 1 })[2][1] or {}
    self.positions[index] = positions
  end
  self.match_range_cache = self.match_range_cache or {}
  local cached = self.match_range_cache[entry]
  if cached and cached.query == self.query and cached.positions == positions then
    return cached.ranges
  end
  -- Older native fuzzy matchers may scatter a word across distant context even
  -- when an exact occurrence exists. Keep clipping and painting on that word.
  local query = self.query
  local first_byte, last_byte
  if query ~= "" and positions and #positions > 0 then
    first_byte, last_byte = entry.text:find(query, 1, true)
    if
      not first_byte
      and (self.opts.case == "ignore" or self.opts.case ~= "sensitive" and vim.fn.tolower(query) == query)
    then
      local folded = vim.fn.tolower(entry.text)
      if #folded == #entry.text then
        first_byte, last_byte = folded:find(vim.fn.tolower(query), 1, true)
      end
    end
  end
  if first_byte then
    local ranges = { { first_byte - 1, last_byte } }
    self.match_range_cache[entry] = { query = query, positions = positions, ranges = ranges }
    return ranges
  end
  local ranges, first, last = {}, nil, nil
  local function append()
    if first then
      local a, b = vim.fn.byteidx(entry.text, first), vim.fn.byteidx(entry.text, last + 1)
      if a >= 0 and b > a then
        ranges[#ranges + 1] = { a, b }
      end
    end
  end
  for _, pos in ipairs(positions or empty_ranges) do
    if last and pos == last + 1 then
      last = pos
    else
      append()
      first, last = pos, pos
    end
  end
  append()
  self.match_range_cache[entry] = { query = self.query, positions = positions, ranges = ranges }
  return ranges
end

function Picker:_focus_ranges(entry, index)
  local ranges = self:_match_ranges(entry, index)
  local cached = self.match_range_cache[entry]
  local highlights = self:_highlights(entry)
  if cached.focus_source ~= highlights then
    local focus = {}
    for _, range in ipairs(highlights) do
      if range.hl == nil or range.hl == "SelectionToolsMatch" then
        focus[#focus + 1] = range
      end
    end
    cached.focus_source, cached.focus = highlights, #focus > 0 and focus or ranges
  end
  return cached.focus
end

function Picker:_syntax(entry)
  if self.components and not self.components.syntax_code then
    return empty_ranges
  end
  local item = entry.item
  if
    not self.opts.syntax.enabled
    or type(item) ~= "table"
    or not item.file
    or not item.pos
    or not item.code
    or not (self.components or item.content_offset)
  then
    return empty_ranges
  end
  if not self.syntax then
    self.syntax = require("selection_tools.syntax").new(self)
  end
  local spans = self.syntax:highlights(item)
  if not spans then
    return
  end
  if self.components then
    return spans
  end
  if entry.syntax_source ~= spans then
    local ranges = {}
    for _, span in ipairs(spans) do
      ranges[#ranges + 1] =
        { item.content_offset + span[1], item.content_offset + span[2], hl = span.hl, priority = span.priority }
    end
    entry.syntax_source, entry.syntax_ranges = spans, map_ranges(entry, ranges)
  end
  return entry.syntax_ranges
end

function Picker:_paint_selection(row)
  if row then
    -- Keep selection separate from content so moving it does not invalidate
    -- syntax, source or query highlights. Priority stays below query matches.
    api.nvim_buf_set_extmark(self.list_buf, selection_ns, row - 1, 0, {
      id = 1,
      end_row = row,
      end_col = 0,
      hl_group = "SelectionToolsSelected",
      hl_eol = true,
      priority = 90,
    })
    api.nvim_win_set_cursor(self.list_win, { row, 0 })
  else
    api.nvim_buf_clear_namespace(self.list_buf, selection_ns, 0, -1)
  end
end

function Picker:_can_select(count, reverse, show_marks)
  local frame = self.painted_frame
  if
    not frame
    or self.matching
    or self.finder_pending
    or self.syntax_pending
    or frame.matches ~= self.matches
    or frame.positions ~= self.positions
    or frame.count ~= count
    or frame.query ~= self.query
    or frame.generation ~= self.generation
    or frame.offset ~= self.offset
    or frame.resolved ~= self.resolved
    or frame.reverse ~= reverse
    or frame.show_marks ~= show_marks
    or frame.marks ~= self.marks
    or frame.ambiwidth ~= vim.o.ambiwidth
    or frame.syntax_enabled ~= self.opts.syntax.enabled
    or frame.tick ~= api.nvim_buf_get_changedtick(self.list_buf)
  then
    return false
  end
  local row = reverse and (self.height - (self.index - self.offset) + 1) or (self.index - self.offset)
  if self.row_to_index[row] ~= self.index then
    return false
  end
  -- Loaded buffers can change outside the picker. Recheck syntax snapshots even
  -- on selection-only updates, allowing pending/new spans to take the full path.
  if self.opts.syntax.enabled then
    for visible_row, index in pairs(self.row_to_index) do
      if self:_syntax(self.matches[index]) ~= frame.syntax[visible_row] then
        return false
      end
    end
  end
  return row
end

function Picker:_after_render(selection_only)
  self.rendering = false
  local dynamic = false
  for _, label in pairs(self.opts.layout.labels or {}) do
    dynamic = dynamic or type(label.text) == "function"
  end
  local frame = self.painted_frame
  if selection_only and not dynamic and frame.prompt == self.opts.prompt and frame.cwd == self.opts.cwd then
    self:_draw_count()
  else
    self:_draw_frame()
  end
  if self.preview and self.preview_win then
    self.preview:update(self:current())
    self:_restore_preview()
  end
  if self.opts.on_change and not self.matching and not self.finder_pending then
    local item, index = self:current()
    if not self.change_notified or item ~= self.change_item or index ~= self.change_index then
      self.change_notified, self.change_item, self.change_index = true, item, index
      local ok, err = pcall(self.opts.on_change, item, index, self)
      if not ok then
        notify(err)
      end
      if not self.closed then
        self:_setup_highlights()
      end
    end
  end
end

function Picker:_render(selection_only)
  if self.closed or self.child or self.resuming or not self.list_buf or not api.nvim_buf_is_valid(self.list_buf) then
    return
  end
  -- A completed syntax job must not publish a superseded, never-displayed list.
  if self.syntax_pending and (self.finder_pending or self.matching) then
    return
  end
  if self.confirmation and self.confirmation.is_cancelled() then
    self.confirmation = nil
  end
  local count = #self.matches
  self.offset = math.max(0, math.min(self.offset, math.max(0, count - self.height)))
  if self.index <= self.offset then
    self.offset = self.index - 1
  elseif self.index > self.offset + self.height then
    self.offset = self.index - self.height
  end
  local reverse = self.opts.layout.reverse
  local show_marks = self.opts.multi and next(self.marks) ~= nil
  local selected_row = selection_only and self:_can_select(count, reverse, show_marks)
  if selected_row then
    self.rendering = true
    self:_paint_selection(selected_row)
    self:_after_render(true)
    return
  end
  local lines = {}
  local row_to_index, syntax, pending = {}, {}, false
  local mark_width = show_marks and vim.fn.strdisplaywidth("○ │ ") or 0
  local icons, icon_width, rows = {}, 0, {}
  local columns = not self.components and self.opts.result_layout == "grep" and require("selection_tools.grep_row")
    or nil
  local undo = not self.components and self.opts.result_layout == "undo" and require("selection_tools.undo_row") or nil
  local component_chunks = {}
  local wanted_file, wanted_position = 0, 0
  if reverse and count > 0 then
    for row = 1, self.height do
      lines[row] = ""
    end
  end
  for i = self.offset + 1, math.min(count, self.offset + self.height) do
    local row = reverse and (self.height - (i - self.offset) + 1) or (i - self.offset)
    local entry = self.matches[i]
    row_to_index[row] = i
    syntax[row] = self:_syntax(entry)
    pending = pending or syntax[row] == nil
    local icon = self:_icon(entry)
    if icon then
      icons[row] = icon
      icon_width = math.max(icon_width, vim.fn.strdisplaywidth(icon.text))
    end
    if self.components then
      component_chunks[row] = self.components:prepare(entry, icon)
    end
    if columns then
      local info = columns.info(entry)
      wanted_file = math.max(wanted_file, info.file_width)
      wanted_position = math.max(wanted_position, info.position_width)
    end
  end
  self.syntax_pending = pending
  if pending then
    -- Publish text, syntax, query highlights and preview as one ready frame.
    return
  end
  self.row_to_index = row_to_index
  local component_prefix = not show_marks
      and self.components
      and self.components.automatic_icon
      and icon_width > 0
      and " "
    or ""
  local component_widths = self.components
    and self.components:widths(component_chunks, math.max(0, self.resolved.width - mark_width - #component_prefix))
  wanted_file = wanted_file + 2 + wanted_position + (icon_width > 0 and icon_width + 1 or 0)
  local file_cells = columns and columns.file_width(self.resolved.width - mark_width, wanted_file) or 0
  for row, index in pairs(self.row_to_index) do
    local entry = self.matches[index]
    local prefix = show_marks and ((self.marks[entry.index] and "●" or "○") .. " │ ") or ""
    if columns or self.components then
      local focus = (columns or self.components.needs_focus) and self:_focus_ranges(entry, index) or empty_ranges
      if self.components then
        rows[row] = self.components:render(entry, component_widths, prefix .. component_prefix, focus, syntax[row])
      else
        rows[row] =
          columns.render(entry, self.resolved.width, file_cells, prefix, icons[row], focus, icon_width, wanted_position)
      end
    elseif undo then
      rows[row] = undo.render(entry, self.resolved.width, prefix, reverse)
    else
      if icon_width > 0 and not show_marks then
        prefix = " "
      end
      local icon_start = #prefix
      if icon_width > 0 then
        local glyph = icons[row] and icons[row].text or ""
        prefix = prefix .. glyph .. string.rep(" ", icon_width - vim.fn.strdisplaywidth(glyph) + 1)
      end
      rows[row] = {
        text = prefix .. entry.text,
        segments = { { 0, #entry.text, #prefix } },
        icon = icons[row] and { first = icon_start, last = icon_start + #icons[row].text, hl = icons[row].hl },
      }
    end
    lines[row] = rows[row].text
  end
  if count == 0 then
    lines[1] = self.error and ("Error: " .. single_line(self.error))
      or ((self.loading or self.matching) and "" or "No results")
  end
  if self.components then
    self.components:retain(self.row_to_index, self.matches)
  end
  local visible_ranges = {}
  self.rendering = true
  vim.bo[self.list_buf].modifiable = true
  api.nvim_buf_set_lines(self.list_buf, 0, -1, false, lines)
  vim.bo[self.list_buf].modifiable = false
  api.nvim_buf_clear_namespace(self.list_buf, ns, 0, -1)
  if count > 0 then
    for row, index in pairs(self.row_to_index) do
      local display = rows[row]
      if show_marks then
        api.nvim_buf_set_extmark(self.list_buf, ns, row - 1, 0, {
          end_col = #"○",
          hl_group = self.marks[self.matches[index].index] and "SelectionToolsMarked" or "SelectionToolsUnmarked",
          priority = 120,
        })
        api.nvim_buf_set_extmark(self.list_buf, ns, row - 1, #"○ ", {
          end_col = #"○ │",
          hl_group = "SelectionToolsMarkSeparator",
          priority = 120,
        })
      end
      local function highlight(first, last, group, priority)
        for _, segment in ipairs(display.segments) do
          local start, finish = math.max(first, segment[1]), math.min(last, segment[2])
          if start < finish then
            api.nvim_buf_set_extmark(self.list_buf, ns, row - 1, segment[3] + start - segment[1], {
              end_col = segment[3] + finish - segment[1],
              hl_group = group,
              priority = priority,
            })
          end
        end
      end
      local icon = display.icon
      for _, range in ipairs(display.highlights or {}) do
        api.nvim_buf_set_extmark(self.list_buf, ns, row - 1, range[1], {
          end_col = range[2],
          hl_group = range.hl,
          priority = range.priority,
        })
      end
      if icon then
        api.nvim_buf_set_extmark(self.list_buf, ns, row - 1, icon.first, {
          end_col = icon.last,
          hl_group = icon.hl,
          priority = 120,
        })
      end
      if display.file then
        api.nvim_buf_set_extmark(self.list_buf, ns, row - 1, display.file[1], {
          end_col = display.file[2],
          hl_group = "SelectionToolsFileLocation",
          priority = 100,
        })
      end
      for _, span in ipairs(not self.components and syntax[row] or {}) do
        highlight(span[1], span[2], span.hl, span.priority)
      end
      for _, range in ipairs(self:_highlights(self.matches[index])) do
        highlight(range[1], range[2], range.hl or "SelectionToolsMatch", range.priority or 110)
      end
      for _, range in ipairs(self:_match_ranges(self.matches[index], index)) do
        highlight(range[1], range[2], "SelectionToolsMatch", 110)
      end
      visible_ranges[self.matches[index]] = self.match_range_cache[self.matches[index]]
    end
    local row = reverse and (self.height - (self.index - self.offset) + 1) or (self.index - self.offset)
    self:_paint_selection(row)
  else
    self:_paint_selection(nil)
    api.nvim_buf_set_extmark(self.list_buf, ns, 0, 0, { line_hl_group = "Comment" })
  end
  self.match_range_cache = visible_ranges
  self.painted_frame = {
    matches = self.matches,
    positions = self.positions,
    count = count,
    query = self.query,
    generation = self.generation,
    offset = self.offset,
    resolved = self.resolved,
    reverse = reverse,
    show_marks = show_marks,
    marks = self.marks,
    ambiwidth = vim.o.ambiwidth,
    syntax_enabled = self.opts.syntax.enabled,
    syntax = syntax,
    tick = api.nvim_buf_get_changedtick(self.list_buf),
    prompt = self.opts.prompt,
    cwd = self.opts.cwd,
  }
  self:_after_render(false)
end

function Picker:_cancel_finder()
  self.generation = self.generation + 1
  local cancel = self.cancel_finder
  self.cancel_finder = nil
  if cancel then
    local ok, err = pcall(cancel)
    if not ok then
      notify(err)
    end
  end
end

function Picker:_find()
  self:_cancel_finder()
  local generation = self.generation
  self.loading, self.error, self.truncated = true, nil, nil
  self.finder_pending = true
  self.matcher:cancel()
  self.matching = false
  -- The previous generation remains visible until the first replacement batch.
  if #self.matches == 0 then
    self:_render()
  else
    self:_draw_frame()
  end
  local function current()
    return not self.closed and self.generation == generation
  end
  local function deliver(callback)
    vim.schedule(function()
      if current() and not self:_defer_update(callback) then
        callback()
      end
    end)
  end
  local ctx = {
    query = self.query,
    cwd = self.opts.cwd or vim.fn.getcwd(),
    opts = self.opts,
    is_cancelled = function()
      return not current()
    end,
  }
  -- Scheduled delivery makes these safe from vim.system/libuv callbacks.
  ctx.set_items = function(items)
    deliver(function()
      if current() then
        if self.finder_pending and type(items) == "table" and #items == 0 then
          return
        end
        self.finder_pending = false
        local ok, err = pcall(self._set_items, self, items)
        if not ok then
          ctx.fail(err)
        end
      end
    end)
  end
  ctx.append_items = function(items)
    deliver(function()
      if not current() then
        return
      end
      local ok, err = pcall(function()
        assert(type(items) == "table", "finder results must be a list")
        if #items == 0 then
          return
        end
        if self.finder_pending then
          self.finder_pending = false
          self:_set_items(items)
          return
        end
        for _, item in ipairs(items) do
          self.entries[#self.entries + 1] = self:_entry(item, #self.entries + 1)
        end
        self.matcher:set_entries(self.entries)
        if self.opts.match == false then
          self.matches, self.positions = self:_rank_matches(self.entries, {})
          self:_render()
        else
          self:_filter()
        end
      end)
      if not ok then
        ctx.fail(err)
      end
    end)
  end
  ctx.done = function(status)
    deliver(function()
      if current() then
        self.loading = false
        self.truncated = status and status.truncated
        if self.finder_pending then
          self.finder_pending = false
          self:_set_items({})
        end
        self:_apply_restore()
        self:_render()
      end
    end)
  end
  ctx.fail = function(err)
    deliver(function()
      if current() then
        self.loading, self.error = false, tostring(err)
        if self.finder_pending then
          self.finder_pending = false
          self:_set_items({})
        end
        self:_render()
        notify(err)
      end
    end)
  end
  local ok, cancel = pcall(self.opts.finder, ctx)
  if not ok then
    ctx.fail(cancel)
  elseif type(cancel) == "function" then
    if current() then
      self.cancel_finder = cancel
    else
      pcall(cancel)
    end
  end
end

---Replace the current candidate list, preserving original item values.
function Picker:set_items(items)
  if not self.closed then
    local function publish()
      if not self.closed then
        self:_set_items(items)
      end
    end
    if not self:_defer_update(publish) then
      publish()
    end
  end
end

---Update the search input. Live sources restart; static sources filter locally.
function Picker:set_search_options(changes)
  return require("selection_tools.search_options").set(self, changes)
end

function Picker:set_query(query)
  if self.closed then
    return
  end
  if not api.nvim_buf_is_valid(self.input_buf) then
    self:close()
    return
  end
  query = tostring(query):gsub("[\r\n]", " ")
  local lines = api.nvim_buf_get_lines(self.input_buf, 0, -1, false)
  if #lines ~= 1 or lines[1] ~= query then
    api.nvim_buf_set_lines(self.input_buf, 0, -1, false, { query })
  end
  if self.query == query then
    return
  end
  self.query = query
  self.confirmation = nil
  if not self.navigating_history then
    self.history_cursor, self.history_draft = #self.history + 1, query
  end
  if self.opts.live and self.opts.finder then
    self:_find()
  else
    self:_filter()
  end
end

function Picker:move(delta)
  if not self.closed and #self.matches > 0 then
    self.index = ((self.index - 1 + delta) % #self.matches) + 1
    self:_render(true)
  end
end

---Move in screen coordinates, respecting a reversed result list.
function Picker:move_visual(delta)
  self:move(self.opts.layout.reverse and -delta or delta)
end

function Picker:scroll_list(direction)
  if self.closed or #self.matches == 0 then
    return
  end
  local delta = direction * math.max(1, math.floor(self.height / 2))
  if self.opts.layout.reverse then
    delta = -delta
  end
  self.index = math.max(1, math.min(#self.matches, self.index + delta))
  self:_render(true)
end

function Picker:scroll_preview(direction, lines)
  if self.closed or not self.preview_win or not api.nvim_win_is_valid(self.preview_win) then
    return
  end
  local amount = lines or math.max(1, math.floor(api.nvim_win_get_height(self.preview_win) / 2))
  api.nvim_win_call(self.preview_win, function()
    local key = lines and (direction > 0 and "\005" or "\025") or (direction > 0 and "\004" or "\021")
    vim.cmd("normal! " .. amount .. key)
  end)
  self:_draw_separators()
end

function Picker:toggle()
  if self.closed or self.syntax_pending or not self.opts.multi then
    return
  end
  local entry = self.matches[self.index]
  if entry then
    self.marks[entry.index] = not self.marks[entry.index] or nil
    self:_render()
  end
end

---Return marked items in source order, optionally falling back to the cursor.
function Picker:selected(opts)
  local items = {}
  for _, entry in ipairs(self.entries) do
    if self.marks[entry.index] then
      items[#items + 1] = entry.item
    end
  end
  if #items == 0 and opts and opts.fallback then
    local item, index = self:current()
    if index then
      items[1] = item
    end
  end
  return items
end

function Picker:history_move(direction)
  if self.closed or #self.history == 0 then
    return
  end
  if self.history_cursor == #self.history + 1 then
    self.history_draft = self.query
  end
  self.history_cursor = math.max(1, math.min(#self.history + 1, self.history_cursor + direction))
  self.navigating_history = true
  self:set_query(self.history[self.history_cursor] or self.history_draft)
  self.navigating_history = false
end

---@return any item
---@return integer|nil original_index
function Picker:current()
  local entry = not self.closed and self.matches[self.index] or nil
  if entry then
    return entry.item, entry.index
  end
end

---Report the backend used for the current query and any fallback error.
function Picker:matcher_status()
  return { backend = self.match_backend or "none", pending = self.matching == true, error = self.matcher.last_error }
end

function Picker:_restore_preview()
  if self.restore_view and self.preview and self.preview_win and self.preview.displayed_item == self:current() then
    api.nvim_win_call(self.preview_win, function()
      vim.fn.winrestview(self.restore_view)
    end)
    self.restore_view = nil
    self:_draw_separators()
  end
end

function Picker:_apply_restore()
  local saved = self.restore_pending
  if not saved or self.loading or self.matching then
    return
  end
  local state = require("selection_tools.state")
  self.restore_pending = nil
  self.marks = {}
  for _, entry in ipairs(self.entries) do
    if
      (saved.refreshed and saved.marked_keys[state.key(entry)]) or (not saved.refreshed and saved.marks[entry.index])
    then
      self.marks[entry.index] = true
    end
  end
  for index, entry in ipairs(self.matches) do
    if (saved.refreshed and state.key(entry) == saved.key) or (not saved.refreshed and entry.index == saved.index) then
      self.index, self.offset, self.restore_view = index, saved.offset, saved.view
      break
    end
  end
end

function Picker:restore(saved)
  if self.closed then
    return
  end
  self.restore_pending = saved
  self:_apply_restore()
  self:_render()
end

function Picker:confirm()
  -- A terminal can deliver text and Enter in one batch, before the scheduled
  -- on_lines callback updates the query. Confirm against the visible input.
  if not self.closed and api.nvim_buf_is_valid(self.input_buf) then
    self:set_query(table.concat(api.nvim_buf_get_lines(self.input_buf, 0, -1, false), " "))
  end
  if self.closed or self.matching or self.finder_pending or self.syntax_pending or self.confirmation then
    return
  end
  local item, index = self:current()
  if not index then
    return
  end
  local query, selected = self.query, self:selected({ fallback = true })
  local ctx = { picker = self, item = item, index = index, selected = selected }
  self.confirmation = ctx
  ctx.is_cancelled = function()
    local current, current_index = self:current()
    return self.closed
      or self.confirmation ~= ctx
      or self.matching
      or self.finder_pending
      or self.syntax_pending
      or current ~= item
      or current_index ~= index
      or self.query ~= query
  end
  ctx.reject = function(message)
    if self.confirmation == ctx then
      self.confirmation = nil
      if message then
        notify(tostring(message))
      end
    end
  end
  ctx.accept = function()
    if ctx.is_cancelled() then
      ctx.reject()
      return false
    end
    self.confirmation = nil
    self:close(item, index, selected, { reason = "confirm" })
    return true
  end
  if not self.opts.before_confirm then
    ctx.accept()
    return
  end
  local ok, result, message = pcall(self.opts.before_confirm, ctx)
  if not ok then
    ctx.reject(result)
  elseif result == true then
    ctx.accept()
  elseif result == false then
    ctx.reject(message)
  elseif result ~= nil then
    ctx.reject("before_confirm must return true, false or nil")
  end
end

---Close and call on_choice exactly once. No arguments means cancellation.
function Picker:close(item, index, selected, outcome)
  if self.closed then
    return
  end
  self.closed = true
  self.pending_updates, self.child_saved = nil, nil
  if self.child then
    self.child:close(nil, nil, nil, { reason = "parent_closed" })
  end
  require("selection_tools.state").remember(self)
  self.confirmation = nil
  outcome = outcome or { reason = index and "confirm" or "cancel" }
  self.matching = false
  self.matcher:cancel()
  if self.syntax then
    self.syntax:close()
  end
  self:_cancel_finder()
  if self.preview then
    self.preview:cancel()
    self.preview.scroll:close()
  end
  require("selection_tools.history").add(self.history_key, self.query, self.opts.history)
  if self.group then
    api.nvim_del_augroup_by_id(self.group)
  end
  local focused = api.nvim_get_current_win()
  local owns_focus = focused == self.input_win
    or focused == self.list_win
    or focused == self.preview_win
    or focused == self.detail_win
  if self.detail_win then
    require("selection_tools.details").close(self)
  end
  if owns_focus then
    vim.cmd.stopinsert()
  end
  for _, win in ipairs(self.separator_wins or {}) do
    if api.nvim_win_is_valid(win) then
      api.nvim_win_close(win, true)
    end
  end
  for _, field in ipairs({ "input_win", "list_win", "preview_win", "frame_win" }) do
    local win = self[field]
    if win and api.nvim_win_is_valid(win) then
      api.nvim_win_close(win, true)
    end
  end
  for _, field in ipairs({ "input_buf", "list_buf", "preview_buf", "frame_buf", "separator_buf" }) do
    local buf = self[field]
    if buf and api.nvim_buf_is_valid(buf) then
      api.nvim_buf_delete(buf, { force = true })
    end
  end
  if owns_focus and api.nvim_win_is_valid(self.origin_win) then
    api.nvim_set_current_win(self.origin_win)
  end
  local parent = self.parent
  if parent and parent.child == self then
    parent.child = nil
  end
  if active == self then
    active = parent and not parent.closed and parent or nil
  end
  if parent and not parent.closed then
    parent:_resume_updates()
    local saved = self.return_state
    if owns_focus and saved then
      vim.schedule(function()
        if
          parent.closed
          or active ~= parent
          or api.nvim_get_current_win() ~= saved.win
          or not api.nvim_win_is_valid(saved.win)
          or api.nvim_win_get_buf(saved.win) ~= saved.buf
        then
          return
        end
        api.nvim_win_set_cursor(saved.win, saved.cursor)
        if saved.mode:sub(1, 1) == "i" then
          local line = api.nvim_buf_get_lines(saved.buf, saved.cursor[1] - 1, saved.cursor[1], false)[1]
          vim.cmd.startinsert({ bang = saved.cursor[2] >= #line })
        end
      end)
    end
  end
  if self.opts.on_close then
    local ok, err = pcall(self.opts.on_close, self, outcome)
    if not ok then
      notify(err)
    end
  end
  if self.opts.on_choice then
    self.opts.on_choice(item, index, selected)
  end
end

function Picker:resize()
  local ok, resolved = pcall(self._layout, self)
  if not ok then
    self:close()
    return
  end
  if self.preview_win and not resolved.preview then
    local win = self.preview_win
    self.preview_win = nil
    self.preview:cancel()
    api.nvim_win_close(win, true)
  elseif resolved.preview and not self.preview_win then
    self.preview_win = api.nvim_open_win(self.preview_buf, false, resolved.preview)
    self.preview.initialized = false
    vim.wo[self.preview_win].wrap = false
    vim.wo[self.preview_win].list = false
    vim.wo[self.preview_win].foldenable = false
    vim.wo[self.preview_win].scrolloff = 0
    vim.wo[self.preview_win].number = true
    vim.wo[self.preview_win].relativenumber = false
    vim.wo[self.preview_win].winhighlight = "Normal:NormalFloat,FloatBorder:SelectionToolsBorder"
  end
  for _, name in ipairs({ "frame", "input", "list", "preview" }) do
    if resolved[name] then
      -- Reapplying style=minimal resets window options on Neovim 0.10.
      -- Initial creation already set the style; resizing preserves owner options.
      local config = vim.tbl_extend("force", {}, resolved[name])
      config.style = nil
      api.nvim_win_set_config(self[name .. "_win"], config)
    end
  end
  self:_render()
  if self.preview and self.preview_win then
    self.preview:resize()
  end
  self:_draw_separators()
end

function Picker:expand_preview()
  if self.closed or not self.preview or not self.preview_win then
    return
  end
  if self.normal_preview_height then
    self.opts.layout.preview_height = self.normal_preview_height
    self.normal_preview_height = nil
  else
    self.normal_preview_height = self.opts.layout.preview_height
    self.opts.layout.preview_height = 1
  end
  self:resize()
end

function Picker:_events()
  self.group = api.nvim_create_augroup("SelectionTools" .. self.input_buf, { clear = true })
  api.nvim_buf_attach(self.input_buf, false, {
    on_lines = function()
      vim.schedule(function()
        if not self.closed and api.nvim_buf_is_valid(self.input_buf) then
          self:set_query(table.concat(api.nvim_buf_get_lines(self.input_buf, 0, -1, false), " "))
        end
      end)
    end,
    on_detach = function()
      vim.schedule(function()
        self:close()
      end)
    end,
  })
  api.nvim_create_autocmd("WinClosed", {
    group = self.group,
    callback = function(ev)
      if
        tonumber(ev.match) == self.input_win
        or tonumber(ev.match) == self.list_win
        or tonumber(ev.match) == self.preview_win
        or tonumber(ev.match) == self.frame_win
      then
        vim.schedule(function()
          self:close()
        end)
      end
    end,
  })
  api.nvim_create_autocmd("WinLeave", {
    group = self.group,
    callback = function()
      vim.schedule(function()
        local win = api.nvim_get_current_win()
        if self.closed or self.child or self.prompting or self:owns_window(win) then
          return
        end
        vim.cmd.stopinsert()
        local ancestor = self.parent
        while ancestor do
          if ancestor:owns_window(win) then
            ancestor.child:close(nil, nil, nil, { reason = "focus" })
            return
          end
          ancestor = ancestor.parent
        end
        local root = self
        while root.parent do
          root = root.parent
        end
        root:close(nil, nil, nil, { reason = "outside" })
      end)
    end,
  })
  api.nvim_create_autocmd("ColorScheme", {
    group = self.group,
    callback = function()
      self:_setup_highlights()
    end,
  })
  api.nvim_create_autocmd("User", {
    group = self.group,
    pattern = { "ThemeToolsIconsChanged", "ThemeToolsReady" },
    callback = function()
      for _, entry in ipairs(self.entries) do
        entry.icon_resolved, entry.icon = nil, nil
      end
      self.icon_resolver = nil
      self:_render()
    end,
  })
  api.nvim_create_autocmd("VimResized", {
    group = self.group,
    callback = function()
      self:resize()
    end,
  })
  api.nvim_create_autocmd("CursorMoved", {
    group = self.group,
    buffer = self.list_buf,
    callback = function()
      local index = self.row_to_index[api.nvim_win_get_cursor(self.list_win)[1]]
      if not self.rendering and not self.syntax_pending and index and index ~= self.index then
        self.index = index
        self:_render(true)
      end
    end,
  })
  local actions = {
    confirm = function()
      self:confirm()
    end,
    close = function()
      self:close()
    end,
    next = function()
      self:move_visual(1)
    end,
    previous = function()
      self:move_visual(-1)
    end,
  }
  actions.select_previous = function()
    self:toggle()
    self:move(-1)
  end
  actions.select_next = function()
    self:toggle()
    self:move(1)
  end
  actions.history_back = function()
    self:history_move(-1)
  end
  actions.history_forward = function()
    self:history_move(1)
  end
  actions.preview_up = function()
    self:scroll_preview(-1)
  end
  actions.preview_down = function()
    self:scroll_preview(1)
  end
  actions.list_up = function()
    self:scroll_list(-1)
  end
  actions.list_down = function()
    self:scroll_list(1)
  end
  actions.copy = function()
    require("selection_tools.actions").copy(self)
  end
  actions.system_open = function()
    require("selection_tools.actions").open(self)
  end
  for _, mode in ipairs({ "split", "vsplit", "tab" }) do
    actions[mode] = function()
      require("selection_tools.actions").edit(self, mode)
    end
  end
  for _, name in ipairs({ "quickfix", "quickfix_all", "loclist", "loclist_all" }) do
    actions[name] = function()
      require("selection_tools.actions").export(self, name:match("^loclist") ~= nil, name:match("_all$") ~= nil)
    end
  end
  for _, name in ipairs({ "regex", "case", "hidden", "ignored", "scope", "globs" }) do
    actions["search_" .. name] = function()
      require("selection_tools.search_options").action(self, name)
    end
  end
  actions.preview_expand = function()
    self:expand_preview()
  end
  actions.details = function()
    require("selection_tools.details").open(self)
  end
  actions.ignore = function() end
  for name, action in pairs(self.opts.actions or {}) do
    actions[name] = function()
      action(self)
    end
  end
  local descriptions = {
    confirm = "Confirm selection",
    close = "Close picker",
    next = "Next result",
    previous = "Previous result",
    select_previous = "Toggle selection and move to previous result",
    select_next = "Toggle selection and move to next result",
    history_back = "Previous search history",
    history_forward = "Next search history",
    preview_up = "Scroll preview up",
    preview_down = "Scroll preview down",
    list_up = "Scroll results up",
    list_down = "Scroll results down",
    copy = "Copy selection",
    system_open = "Open selection with system application",
    split = "Open selection in horizontal split",
    vsplit = "Open selection in vertical split",
    tab = "Open selection in new tab",
    quickfix = "Send selection to quickfix",
    quickfix_all = "Send all results to quickfix",
    loclist = "Send selection to location list",
    loclist_all = "Send all results to location list",
    search_regex = "Toggle regular expression search",
    search_case = "Change search case sensitivity",
    search_hidden = "Toggle hidden files",
    search_ignored = "Toggle ignored files",
    search_scope = "Change search directory",
    search_globs = "Change search file globs",
    preview_expand = "Expand or restore preview",
    details = "Show result details",
    ignore = "Ignore key",
  }
  require("selection_tools.mouse").setup(self)
  for action, keys in pairs(self.opts.keys) do
    assert(actions[action], "selection-tools: unknown key action: " .. action)
    for _, key in ipairs(keys) do
      for _, buf in ipairs({ self.input_buf, self.list_buf, self.preview_buf }) do
        local desc = (self.opts.action_descriptions or {})[action] or descriptions[action] or action:gsub("_", " ")
        vim.keymap.set({ "i", "n" }, key, actions[action], {
          buffer = buf,
          nowait = true,
          silent = true,
          desc = "[Picker] " .. desc,
        })
      end
    end
  end
  vim.keymap.set("n", "j", actions.next, { buffer = self.list_buf, desc = "[Picker] Next result" })
  vim.keymap.set("n", "k", actions.previous, { buffer = self.list_buf, desc = "[Picker] Previous result" })
  vim.keymap.set("n", "/", function()
    api.nvim_set_current_win(self.input_win)
    vim.cmd.startinsert({ bang = true })
  end, { buffer = self.list_buf, desc = "[Picker] Edit search query" })
end

function Picker:_setup_highlights()
  require("selection_tools.theme").setup()
  local function default_highlight(name, value)
    require("selection_tools.theme").define(name, value, true)
  end
  default_highlight("SelectionToolsBorder", { link = "FloatBorder" })
  default_highlight("SelectionToolsSelected", { link = "Visual" })
  default_highlight("SelectionToolsMatch", { link = "Search" })
  default_highlight("SelectionToolsMarked", { link = "Special" })
  default_highlight("SelectionToolsUnmarked", { link = "Comment" })
  default_highlight("SelectionToolsMarkSeparator", { link = "Comment" })
  local count_hl = api.nvim_get_hl(0, { name = "Comment", link = false })
  count_hl.italic = false
  if count_hl.cterm then
    count_hl.cterm.italic = false
  end
  default_highlight("SelectionToolsCount", count_hl)
  default_highlight("SelectionToolsFileIcon", { link = "Comment" })
  default_highlight("SelectionToolsDirectoryIcon", { link = "Directory" })
  if self.components then
    -- A NormalFloat background would cover the selected-row background.
    local normal = api.nvim_get_hl(0, { name = "NormalFloat", link = false })
    local fallback_normal = api.nvim_get_hl(0, { name = "Normal", link = false })
    default_highlight("SelectionToolsText", {
      fg = normal.fg or fallback_normal.fg,
      ctermfg = normal.ctermfg or fallback_normal.ctermfg,
    })
    for name, link in pairs({ Path = "Directory", Position = "Comment", Time = "Number" }) do
      default_highlight("SelectionTools" .. name, { link = link })
    end
  end
  local file_color = api.nvim_get_hl(0, { name = "Comment", link = false })
  default_highlight("SelectionToolsFileLocation", {
    fg = file_color.fg,
    ctermfg = file_color.ctermfg,
    italic = false,
  })
  default_highlight("SelectionToolsPreviewLine", { link = "CursorLine" })
  default_highlight("SelectionToolsPreviewMatch", { link = "Search" })
  default_highlight("SelectionToolsPreviewTrack", { link = "SelectionToolsBorder" })
  default_highlight("SelectionToolsPreviewThumb", { link = "Title" })
end

function Picker:_mount(resolved)
  -- Autocommands and option changes can redraw synchronously. Prepare every
  -- pane off-screen so those redraws keep showing the source, not an empty box.
  self.mounting = true
  local function open(buf, config)
    return api.nvim_open_win(buf, false, vim.tbl_extend("force", config, { hide = true, noautocmd = true }))
  end
  self.frame_buf = scratch("selection_tools_frame")
  self.input_buf, self.list_buf = scratch("selection_tools_input"), scratch("selection_tools_list")
  api.nvim_buf_set_lines(self.input_buf, 0, -1, false, { self.query })
  self.frame_win = open(self.frame_buf, resolved.frame)
  self.list_win = open(self.list_buf, resolved.list)
  if self.opts.preview.enabled then
    self.preview_buf = scratch("selection_tools_preview")
    -- A preview_item provider may temporarily display its own buffer in this pane.
    vim.bo[self.preview_buf].bufhidden = "hide"
    if resolved.preview then
      self.preview_win = open(self.preview_buf, resolved.preview)
    end
    self.preview = require("selection_tools.preview").new(self, self.preview_buf)
  end
  self.input_win = open(self.input_buf, resolved.input)
  for _, name in ipairs({ "frame", "list", "input", "preview" }) do
    local win = self[name .. "_win"]
    if win then
      vim.wo[win].wrap = false
      vim.wo[win].cursorline = false
      vim.wo[win].winhighlight = "Normal:NormalFloat,FloatBorder:SelectionToolsBorder"
      vim.wo[win].scrolloff = 0
      vim.wo[win].sidescrolloff = 0
      vim.wo[win].list = false
      vim.wo[win].foldenable = false
      if name == "preview" then
        vim.wo[win].number = true
        vim.wo[win].relativenumber = false
      end
    end
  end
  self:_setup_highlights()
  self:_events()
  active = self
  self.started = true
  self.loading = self.opts.finder ~= nil
  self:_draw_frame()
  self:_filter()
  if self.closed then
    return
  end
  self.mounting = false
  for _, name in ipairs({ "frame", "list", "input", "preview" }) do
    local win = self[name .. "_win"]
    if win then
      api.nvim_win_set_config(win, { hide = false })
    end
  end
  for _, win in ipairs(self.separator_wins) do
    api.nvim_win_set_config(win, { hide = false })
  end
  if self.preview and self.preview.scroll.win then
    api.nvim_win_set_config(self.preview.scroll.win, { hide = false })
  end
  api.nvim_set_current_win(self.input_win)
  if self.opts.finder then
    self:_find()
  end
  if self.closed then
    return
  end
  api.nvim_win_set_cursor(self.input_win, { 1, #self.query })
  vim.cmd.startinsert({ bang = true })
end

function Picker.new(opts)
  assert(
    opts.components == nil or opts.components == false or type(opts.components) == "table",
    "selection-tools: components must be a list or false"
  )
  assert(
    opts.match_text == nil or type(opts.match_text) == "function",
    "selection-tools: match_text must be a function"
  )
  assert(not opts.match_text or opts.components, "selection-tools: match_text requires components")
  local components = opts.components and require("selection_tools.component_row").new(opts)
  assert(opts.nested == nil or type(opts.nested) == "boolean", "selection-tools: nested must be boolean")
  local parent = opts.nested and Picker.for_window() or nil
  assert(
    not opts.nested or parent == active and parent ~= nil,
    "selection-tools: nested picker needs a focused active parent"
  )
  assert(
    opts.action_descriptions == nil or type(opts.action_descriptions) == "table",
    "selection-tools: action_descriptions must be a table"
  )
  for _, desc in pairs(opts.action_descriptions or {}) do
    assert(type(desc) == "string", "selection-tools: action descriptions must be strings")
  end
  assert(
    opts.match_priority == nil or type(opts.match_priority) == "function",
    "selection-tools: match_priority must be a function"
  )
  assert(opts.on_change == nil or type(opts.on_change) == "function", "selection-tools: on_change must be a function")
  assert(
    opts.before_confirm == nil or type(opts.before_confirm) == "function",
    "selection-tools: before_confirm must be a function"
  )
  assert(
    opts.highlight_item == nil or type(opts.highlight_item) == "function",
    "selection-tools: highlight_item must be a function"
  )
  assert(
    opts.format_icon == nil or type(opts.format_icon) == "function",
    "selection-tools: format_icon must be a function"
  )
  assert(type(opts.items) == "table" or type(opts.finder) == "function", "selection-tools: supply items or finder")
  local self = setmetatable({
    opts = opts,
    components = components,
    parent = parent,
    depth = parent and parent.depth + 1 or 0,
    closed = false,
    query = tostring(opts.query or ""):gsub("[\r\n]", " "),
    entries = {},
    matches = {},
    positions = {},
    row_to_index = {},
    index = 1,
    offset = 0,
    generation = 0,
    marks = {},
  }, Picker)
  self.matcher = require("selection_tools.matcher").new(opts.matcher)
  local resolved = self:_layout()
  -- Validate formatting before opening windows or dismissing an existing picker.
  if opts.items then
    self:_set_items(opts.items)
  end
  if parent then
    local win = api.nvim_get_current_win()
    self.return_state = {
      win = win,
      buf = api.nvim_win_get_buf(win),
      cursor = api.nvim_win_get_cursor(win),
      mode = api.nvim_get_mode().mode,
    }
    local state = require("selection_tools.state")
    local entry = parent.matches[parent.index]
    local marked_keys = {}
    for _, candidate in ipairs(parent.entries) do
      if parent.marks[candidate.index] then
        marked_keys[state.key(candidate)] = true
      end
    end
    parent.child_saved = {
      refreshed = true,
      key = entry and state.key(entry),
      marked_keys = marked_keys,
      offset = parent.offset,
      view = parent.preview_win and api.nvim_win_call(parent.preview_win, vim.fn.winsaveview) or nil,
    }
    parent.child = self
  elseif active then
    local root = active
    while root.parent do
      root = root.parent
    end
    root:close()
  end
  self.history_key = opts.source or opts.kind or opts.prompt or "select"
  self.history = require("selection_tools.history").get(self.history_key, opts.history)
  self.history_cursor, self.history_draft = #self.history + 1, self.query
  self.origin_win = api.nvim_get_current_win()
  local ok, err = pcall(self._mount, self, resolved)
  if not ok then
    -- Failed construction has no selection lifecycle and must not leak UI.
    self.opts.on_choice = nil
    self:close()
    error(err, 0)
  end
  return self
end

function Picker.dispose()
  if active then
    local root = active
    while root.parent do
      root = root.parent
    end
    root:close(nil, nil, nil, { reason = "dispose" })
  end
end

return Picker
