-- While a paragraph is open for typing, show its source the way the page
-- shows it: across the whole width, with both edges straight.
--
-- A hard-wrapped paragraph cannot be widened by decoration alone, so its
-- lines are joined in the buffer for as long as it is open, and every line
-- break is put back where it was when it closes. Lines that were not edited
-- come back byte for byte, and the whole visit is one undo step. Justification
-- is decoration only: virtual spaces that make each screen row exactly as wide
-- as the page.
local M = {}

local ns = vim.api.nvim_create_namespace("typeset.flow") -- the joined line and its break points
local ns_pad = vim.api.nvim_create_namespace("typeset.flow.pad") -- justification

---@class typeset.Flow
---@field anchor integer extmark over the joined text
---@field breaks {id: integer, indent: string}[] where the original line breaks were
---@field originals string[]
---@field row integer first line when it was opened
---@field seq integer undo state before the join
---@field modified boolean whether the buffer had unsaved changes before the join
---@field limit number lines longer than this are wrapped when the paragraph closes
---@field saved table window and buffer options to put back

---@param s string
---@return integer
local function width(s)
  return vim.api.nvim_strwidth(s)
end

--- May these lines be joined without changing what they mean?
---@param kind "markdown"|"latex"
---@param block typeset.Block
---@param lines string[]
---@return boolean
function M.prose(kind, block, lines)
  if block.kind ~= "paragraph" then
    return false
  end
  for _, line in ipairs(lines) do
    if line:find("\t", 1, true) or line:match("^%s*$") then
      return false
    end
    if kind == "latex" then
      -- a comment would swallow the rest of the joined line; environments,
      -- display math and forced breaks are laid out by hand
      if
        line:gsub("\\%%", ""):find("%%")
        or line:find("\\\\", 1, true)
        or line:find("\\begin", 1, true)
        or line:find("\\end", 1, true)
        or line:find("\\[", 1, true)
        or line:find("\\]", 1, true)
        or line:find("\\item", 1, true)
      then
        return false
      end
    else
      -- hard breaks, display math, tables and raw HTML depend on their lines
      if line:match("  $") or line:match("\\$") or line:match("^%s*%$%$") or line:match("^%s*[|<]") then
        return false
      end
    end
  end
  return true
end

-- options ----------------------------------------------------------------

---@param S typeset.State
local function set_options(S)
  local flow = S.flow
  for _, win in ipairs(vim.fn.win_findbuf(S.buf)) do
    if not flow.saved.wins[win] then
      flow.saved.wins[win] = {
        wrap = vim.wo[win].wrap,
        linebreak = vim.wo[win].linebreak,
        breakindent = vim.wo[win].breakindent,
        showbreak = vim.wo[win].showbreak,
      }
    end
    -- rows are cut by cell count alone, so the padding decides every break
    vim.wo[win][0].wrap = true
    vim.wo[win][0].linebreak = false
    vim.wo[win][0].breakindent = false
    vim.wo[win][0].showbreak = "NONE"
    vim.wo[win][0].concealcursor = ""
  end
end

---@param S typeset.State
local function restore_options(S)
  local saved = S.flow.saved
  for win, opts in pairs(saved.wins) do
    if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == S.buf then
      for name, value in pairs(opts) do
        vim.wo[win][0][name] = value
      end
      vim.wo[win][0].concealcursor = "nvc"
    end
  end
  if vim.api.nvim_buf_is_valid(S.buf) then
    vim.bo[S.buf].textwidth = saved.textwidth
  end
end

-- justification ----------------------------------------------------------

--- Unbreakable pieces of a line: words, and single wide characters.
---@param text string
---@return {col: integer, w: integer, gap: integer, gapcol: integer, fixed?: boolean}[]
local function units(text)
  local out = {}
  local cur ---@type table?
  for pos, ch in text:gmatch("()([%z\1-\127\194-\244][\128-\191]*)") do
    local col = pos - 1
    if ch == " " then
      if not cur then
        -- leading indent: keeps its width
        cur = { col = col, w = 0, gap = 0, gapcol = col, fixed = true }
        out[#out + 1] = cur
      end
      if cur.fixed then
        cur.w = cur.w + 1
        cur.gapcol = col + 1
      else
        cur.gap = cur.gap + 1
      end
    else
      local w = width(ch)
      if not cur or cur.gap > 0 or cur.fixed or w > 1 or cur.wide then
        cur = { col = col, w = 0, gap = 0, gapcol = col, wide = w > 1 }
        out[#out + 1] = cur
      end
      cur.w = cur.w + w
      cur.gapcol = col + #ch
    end
  end
  return out
end

--- Virtual spaces that make every screen row of `text` exactly `fill` cells
--- wide, with the text spread over `page` cells.
---@param text string
---@param page integer
---@param fill integer
---@return {col: integer, n: integer}[]
local function padding(text, page, fill)
  local list = units(text)
  local pads = {}
  local first, used = 1, 0
  local function finish(last, next_col)
    -- spread the free cells over the gaps inside the row, right-most first
    local gaps = {}
    for i = first, last - 1 do
      if list[i].gap > 0 then
        gaps[#gaps + 1] = list[i]
      end
    end
    local free = page - used
    if free > 0 and #gaps > 0 then
      -- every gap gets the same share; the remainder is spread evenly
      -- along the row instead of piling up at one end
      local each, rest = math.floor(free / #gaps), free % #gaps
      for i, unit in ipairs(gaps) do
        local n = each + ((math.floor(i * rest / #gaps) > math.floor((i - 1) * rest / #gaps)) and 1 or 0)
        if n > 0 then
          pads[#pads + 1] = { col = unit.gapcol, n = n }
        end
      end
      free = 0
    end
    if free + fill - page > 0 then
      pads[#pads + 1] = { col = next_col, n = free + fill - page }
    end
  end
  for i, unit in ipairs(list) do
    local extent = unit.w + unit.gap
    if i > first and used + extent > page then
      finish(i - 1, unit.col)
      first, used = i, 0
    end
    if extent > page then
      -- longer than a row: it is cut by the window, and the row goes on after it
      used = extent % fill
    else
      used = used + extent
    end
  end
  return pads
end

--- Redraw the justification of the open paragraph.
---@param S typeset.State
function M.justify(S)
  local flow = S.flow
  if not flow then
    return
  end
  vim.api.nvim_buf_clear_namespace(S.buf, ns_pad, 0, -1)
  local mark = vim.api.nvim_buf_get_extmark_by_id(S.buf, ns, flow.anchor, { details = true })
  if not mark[1] or (mark[3] and mark[3].invalid) then
    return
  end
  set_options(S)
  local win = vim.fn.bufwinid(S.buf)
  if win == -1 then
    return
  end
  local info = vim.fn.getwininfo(win)[1]
  local fill = info.width - info.textoff
  local page = math.min(S.cols > 0 and S.cols or fill, fill)
  local first, last = mark[1], mark[3].end_row or mark[1]
  local lines = vim.api.nvim_buf_get_lines(S.buf, first, last + 1, false)
  for i, text in ipairs(lines) do
    if not text:find("\t", 1, true) then
      for _, pad in ipairs(padding(text, page, fill)) do
        vim.api.nvim_buf_set_extmark(S.buf, ns_pad, first + i - 1, pad.col, {
          virt_text = { { (" "):rep(pad.n) } },
          virt_text_pos = "inline",
          undo_restore = false,
          invalidate = true,
        })
      end
    end
  end
end

-- open and close ----------------------------------------------------------

---@param S typeset.State
---@return integer
local function undo_seq(S)
  return vim.fn.undotree(S.buf).seq_cur or 0
end

--- Join the paragraph's lines for typing.
---@param S typeset.State
---@param block typeset.Block
---@param s integer
---@param e integer
---@return boolean opened
function M.open(S, block, s, e)
  if S.flow then
    return false
  end
  local buf = S.buf
  local lines = vim.api.nvim_buf_get_lines(buf, s, e + 1, false)
  if #lines == 0 or not M.prose(S.kind, block, lines) then
    return false
  end
  local parts, indents, offsets = {}, {}, {}
  local longest, at = 0, 0
  for i, line in ipairs(lines) do
    longest = math.max(longest, width(line))
    local body = line:gsub("%s+$", "")
    indents[i] = i > 1 and body:match("^%s*") or ""
    parts[i] = body:sub(#indents[i] + 1)
    offsets[i] = at
    at = at + #parts[i] + 1
  end
  local joined = table.concat(parts, " ")

  -- Close the undo block that is open (keys typed just before this ran are
  -- in it), so that "before the join" is a state undo can return to.
  -- Setting 'undolevels', even to itself, is Vim's way to do that.
  pcall(vim.api.nvim_buf_call, buf, function()
    vim.cmd("let &g:undolevels = &g:undolevels")
  end)

  -- where the cursor is in the joined line
  local win = vim.fn.bufwinid(buf)
  local cursor = win ~= -1 and vim.api.nvim_win_get_cursor(win) or nil
  local col
  if cursor and cursor[1] - 1 >= s and cursor[1] - 1 <= e then
    local k = cursor[1] - s
    col = offsets[k] + math.max(0, math.min(cursor[2] - #indents[k], #parts[k]))
  end

  local flow = {
    originals = lines,
    row = s,
    seq = undo_seq(S),
    modified = vim.bo[buf].modified,
    -- a few characters more must not push a word onto a line of its own
    limit = #lines > 1 and math.max(longest, 60) + 8 or math.huge,
    saved = { wins = {}, textwidth = vim.bo[buf].textwidth },
    breaks = {},
  }
  if #lines > 1 then
    vim.api.nvim_buf_set_lines(buf, s, e + 1, false, { joined })
  end
  flow.anchor = vim.api.nvim_buf_set_extmark(buf, ns, s, 0, {
    end_row = s,
    end_col = #joined,
    end_right_gravity = true,
    right_gravity = false,
    invalidate = true,
  })
  -- each break is the space that stands in for it; if that space is deleted
  -- or its line is rewritten by something else, the break is gone
  for i = 2, #lines do
    flow.breaks[#flow.breaks + 1] = {
      id = vim.api.nvim_buf_set_extmark(buf, ns, s, offsets[i] - 1, {
        end_row = s,
        end_col = offsets[i],
        invalidate = true,
      }),
      indent = indents[i],
    }
  end
  S.flow = flow
  vim.bo[buf].textwidth = 0 -- no automatic line breaks while the paragraph is one line
  if col and win ~= -1 then
    vim.api.nvim_win_set_cursor(win, { s + 1, col })
  end
  M.justify(S)
  return true
end

--- Cut the joined lines back at the surviving break points and wrap lines
--- that grew too long.
---@param S typeset.State
---@param first integer
---@param text string[]
---@return string[] lines, {row: integer, start: integer, stop: integer, prefix: integer}[] map
local function split(S, first, text)
  local flow = S.flow
  local cuts = {} ---@type table<integer, {col: integer, indent: string}[]>
  for _, br in ipairs(flow.breaks) do
    local m = vim.api.nvim_buf_get_extmark_by_id(S.buf, ns, br.id, { details = true })
    if m[1] and not (m[3] and m[3].invalid) then
      local line = text[m[1] - first + 1]
      if line and line:sub(m[2] + 1, m[2] + 1) == " " then
        cuts[m[1]] = cuts[m[1]] or {}
        table.insert(cuts[m[1]], { col = m[2], indent = br.indent })
      end
    end
  end
  local out, map = {}, {}
  ---@param row integer source row
  ---@param start integer byte offset in the source line
  ---@param piece string
  ---@param indent string
  local function add(row, start, piece, indent)
    -- wrap a line that outgrew the paragraph's own width
    while width(indent .. piece) > flow.limit do
      local cut
      local w = width(indent)
      for pos, ch in piece:gmatch("()([%z\1-\127\194-\244][\128-\191]*)") do
        w = w + width(ch)
        if w > flow.limit then
          break
        end
        if ch == " " then
          cut = pos
        end
      end
      if not cut then
        break
      end
      out[#out + 1] = indent .. piece:sub(1, cut - 1)
      map[#map + 1] = { row = row, start = start, stop = start + cut - 1, prefix = #indent }
      start = start + cut
      piece = piece:sub(cut + 1)
    end
    out[#out + 1] = indent .. piece
    map[#map + 1] = { row = row, start = start, stop = start + #piece, prefix = #indent }
  end
  for i, line in ipairs(text) do
    local row = first + i - 1
    local list = cuts[row] or {}
    table.sort(list, function(a, b)
      return a.col < b.col
    end)
    local start, indent = 0, ""
    for _, cut in ipairs(list) do
      add(row, start, line:sub(start + 1, cut.col), indent)
      start, indent = cut.col + 1, cut.indent
    end
    add(row, start, line:sub(start + 1), indent)
  end
  return out, map
end

--- Put the line breaks back. Returns the paragraph's new line range, or nil
--- when the joined text is no longer there to be trusted (something else
--- rewrote it), in which case the buffer is left exactly as it is.
---@param S typeset.State
---@return integer? s, integer? e
function M.close(S)
  local flow = S.flow
  if not flow then
    return
  end
  local buf = S.buf
  local function done()
    restore_options(S)
    S.flow = nil
    if vim.api.nvim_buf_is_valid(buf) then
      vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
      vim.api.nvim_buf_clear_namespace(buf, ns_pad, 0, -1)
    end
  end
  if not vim.api.nvim_buf_is_valid(buf) then
    return done()
  end
  local mark = vim.api.nvim_buf_get_extmark_by_id(buf, ns, flow.anchor, { details = true })
  if not mark[1] or (mark[3] and mark[3].invalid) or undo_seq(S) < flow.seq then
    return done()
  end
  local first, last = mark[1], mark[3].end_row or mark[1]
  local text = vim.api.nvim_buf_get_lines(buf, first, last + 1, false)
  local lines, map = split(S, first, text)

  local win = vim.fn.bufwinid(buf)
  local cursor = win ~= -1 and vim.api.nvim_win_get_cursor(win) or nil
  local target
  if cursor then
    for i, seg in ipairs(map) do
      if seg.row == cursor[1] - 1 and cursor[2] >= seg.start and cursor[2] <= seg.stop then
        target = { first + i, seg.prefix + cursor[2] - seg.start }
        break
      end
    end
  end

  -- One undo step for the whole visit: go back to the state before the join
  -- and apply the result from there. Undo and redo then never land on a
  -- joined line, because the joined states are no longer on that path.
  local same = vim.deep_equal(lines, flow.originals)
  local latest = undo_seq(S)
  local collapsed = false
  if latest > flow.seq and #flow.originals > 1 then
    local ok = pcall(vim.api.nvim_buf_call, buf, function()
      vim.cmd("silent undo " .. flow.seq)
    end)
    local now = vim.api.nvim_buf_get_lines(buf, flow.row, flow.row + #flow.originals, false)
    if ok and vim.deep_equal(now, flow.originals) then
      collapsed = true
      if same then
        -- Nothing was typed: the buffer is simply back where it was. Redo
        -- could still walk into the joined states, so remember them; see
        -- `guard_redo`.
        S.ghosts = S.ghosts or {}
        table.insert(S.ghosts, { lo = flow.seq + 1, hi = latest })
      else
        -- a new change takes the joined states off the redo path
        vim.api.nvim_buf_set_lines(buf, flow.row, flow.row + #flow.originals, false, lines)
      end
    elseif ok then
      -- not the state expected: return to the latest one and split in place
      pcall(vim.api.nvim_buf_call, buf, function()
        vim.cmd("silent undo " .. latest)
      end)
    end
  end
  if not collapsed and not vim.deep_equal(lines, text) then
    vim.api.nvim_buf_set_lines(buf, first, last + 1, false, lines)
  end
  local s = collapsed and flow.row or first
  done()
  if target and win ~= -1 then
    local count = vim.api.nvim_buf_line_count(buf)
    local row = math.min(target[1] - first + s, count)
    pcall(vim.api.nvim_win_set_cursor, win, { row, target[2] })
  end
  return s, s + #lines - 1
end

--- Undo must not step behind the join while the paragraph is open: the lines
--- would come apart under the open view. Step forward again.
---@param S typeset.State
function M.guard_undo(S)
  local flow = S.flow
  if not flow then
    return
  end
  local tries = 0
  while undo_seq(S) <= flow.seq and #flow.originals > 1 and tries < 50 do
    tries = tries + 1
    local before = undo_seq(S)
    pcall(vim.api.nvim_buf_call, S.buf, function()
      vim.cmd("silent redo")
    end)
    if undo_seq(S) == before then
      break
    end
  end
end

--- After a visit that changed nothing, redo must not bring the joined lines
--- back with nothing watching them. Step out again.
---@param S typeset.State
function M.guard_redo(S)
  if S.flow or not S.ghosts then
    return
  end
  local cur = undo_seq(S)
  for _, ghost in ipairs(S.ghosts) do
    if cur >= ghost.lo and cur <= ghost.hi then
      pcall(vim.api.nvim_buf_call, S.buf, function()
        vim.cmd("silent undo " .. (ghost.lo - 1))
      end)
      return
    end
  end
end

return M
