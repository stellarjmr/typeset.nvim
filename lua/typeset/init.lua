-- typeset.nvim: edit Markdown and LaTeX on a typeset page.
--
-- Every block the cursor is not in (heading, paragraph, formula, table,
-- figure) is shown as a typeset image in place of its source. The block under
-- the cursor turns back into source, so editing is ordinary Neovim editing.
local term = require("typeset.term")
local render = require("typeset.render")
local blocks = require("typeset.blocks")
local flow = require("typeset.flow")

local M = {}
local ns = vim.api.nvim_create_namespace("typeset")
local ns_track = vim.api.nvim_create_namespace("typeset.track")

M.config = {
  auto = true, -- show the page as soon as a Markdown / LaTeX file is opened
  auto_max_lines = 10000, -- longer files are not opened as a page on their own
  mode = "full", -- "full": every block is typeset; "hybrid": plain prose stays terminal text
  width = nil, -- nil: the page fills the window; or the widest page in cells
  reveal = "insert", -- "insert": source shows only while typing; "cursor": whenever the cursor rests on a block
  reveal_delay = 180, -- with reveal = "cursor": ms before the source opens (0 = at once)
  debounce = 250, -- ms after the last edit before the page is typeset again
  disable_autoformat = true, -- no format-on-save while the page view is on (a formatter would re-wrap the source the view lays out itself)
  reflow = true, -- while typing in a paragraph, show its source across the page width, justified (its lines are joined in the buffer meanwhile and put back afterwards)
  preview = true, -- show the typeset result under a formula, table or figure while editing it
  font = nil, -- nil: the terminal's own font (read from Ghostty); or a list of families
  font_size = nil, -- nil: the terminal's own size; or pixels
  weight = nil, -- nil: the terminal's own weight; or 100..900
  scale = 1, -- multiplies the font size
  leading = nil, -- nil: one text line per terminal row; or space between lines in em
  mono_font = { "Menlo" }, -- used when the terminal's font cannot be read
  fallback_font = { "PingFang SC" }, -- for characters the font lacks
  math_font = { "New Computer Modern Math" },
  justify = true, -- both edges of a paragraph are straight, as in a word processor
  image_width = 0.6, -- share of the page width a figure takes (0..1); nil: the size its source asks for
  image_max_rows = nil, -- nil: no limit; or the tallest a figure may be, in rows (it then gets narrower)
  image_memory = 128, -- MB of decoded images kept in the terminal; pages far from the window are dropped first
  cell = nil, -- { w = , h = } in pixels, when it cannot be detected
  preamble = nil, -- extra typst, appended to the built-in style
  pandoc = "pandoc",
  typst = "typst",
  ghostty = "ghostty",
  filetypes = { markdown = "markdown", tex = "latex", latex = "latex", plaintex = "latex" },
  formats = {
    markdown = "markdown-citations+lists_without_preceding_blankline+autolink_bare_uris",
    latex = "latex",
  },
  keys = { toggle = "<localleader>tt", mode = "<localleader>tm" },
  open_key = "<CR>", -- in normal mode: keep the block under the cursor open as source (press again to close)
}

---@class typeset.State
---@field buf integer
---@field kind "markdown"|"latex"
---@field blocks typeset.Block[]
---@field tick integer changedtick the blocks belong to
---@field revealed? typeset.Block
---@field ids table<string, integer> image key -> terminal image id
---@field cols integer
---@field timer uv.uv_timer_t
---@field reveal_timer uv.uv_timer_t
---@field running boolean
---@field again boolean
---@field group integer
---@field saved table<integer, table>
---@field touched? boolean the user moved or typed since the page view was turned on
---@field pin? boolean the revealed block was opened by hand and stays open until the cursor leaves it
---@field current? typeset.Block the typeset block the cursor is on
---@field flow? typeset.Flow the paragraph whose lines are joined for typing
---@field writing? integer when a save of the buffer started (ms), until it is written
---@field formatting? table the buffer's format-on-save switches before the page view turned them off
---@field selected? table<typeset.Block, boolean> typeset blocks inside the visual selection
---@field ghosts? {lo: integer, hi: integer}[] undo states that hold a joined paragraph nobody is watching
local state = {} ---@type table<integer, typeset.State>
M._state = state -- for tests and debugging

-- positions -------------------------------------------------------------

---@param S typeset.State
---@param b typeset.Block
---@return integer? s, integer? e
local function range(S, b)
  if not b.track then
    return
  end
  local m = vim.api.nvim_buf_get_extmark_by_id(S.buf, ns_track, b.track, { details = true })
  if not m[1] or (m[3] and m[3].invalid) then
    return
  end
  return m[1], m[3] and m[3].end_row or m[1]
end

--- The block that owns `line`; with `hidden`, only one shown as an image.
---@param S typeset.State
---@param line integer
---@param hidden? boolean
---@return typeset.Block?
local function block_at(S, line, hidden)
  for _, b in ipairs(S.blocks) do
    if b.img and (not hidden or b.marks) then
      local s, e = range(S, b)
      if s and line >= s and line <= e then
        return b
      end
    end
  end
end

--- Set the lines a block covers, after they were rewritten.
---@param S typeset.State
---@param b typeset.Block
---@param s integer
---@param e integer
local function set_range(S, b, s, e)
  local last = vim.api.nvim_buf_get_lines(S.buf, e, e + 1, false)[1] or ""
  b.track = vim.api.nvim_buf_set_extmark(S.buf, ns_track, s, 0, {
    id = b.track,
    end_row = e,
    end_col = #last,
    end_right_gravity = true,
  })
end

---@return boolean
local function typing()
  local mode = vim.api.nvim_get_mode().mode
  local first = mode:sub(1, 1)
  -- "ni…" is a single normal-mode command given from insert mode (<C-o>)
  return first == "i" or first == "R" or mode:sub(1, 2) == "ni"
end

-- decorations -----------------------------------------------------------

--- The placeholder cells of a block's image. The image itself is sent to the
--- terminal by `sync`, and only while the block is near a window.
---@param S typeset.State
---@param b typeset.Block
---@param now? boolean send the image right away
local function image(S, b, now)
  local id = S.ids[b.img.key]
  if not id then
    id = term.new_id()
    S.ids[b.img.key] = id
  end
  if now then
    term.send(id, b.img.path, b.img.cols, b.img.rows)
  end
  return term.grid(b.img.cols, b.img.rows), term.hl(id)
end

--- Send the images around the visible part of the buffer; when the terminal
--- holds more than the budget, drop the ones far away. They come back when
--- the window gets near them again.
---@param S typeset.State
local function sync(S)
  local lo, hi
  for _, win in ipairs(vim.fn.win_findbuf(S.buf)) do
    local top, bot = vim.fn.line("w0", win) - 1, vim.fn.line("w$", win) - 1
    lo, hi = math.min(lo or top, top), math.max(hi or bot, bot)
  end
  if not lo then
    return
  end
  local span = math.max(hi - lo + 1, 40)
  local near, far = {}, {}
  for _, b in ipairs(S.blocks) do
    if b.img and (b.marks or b.preview) then
      local s, e = range(S, b)
      local id = S.ids[b.img.key]
      if s and id then
        if e >= lo - 2 * span and s <= hi + 2 * span then
          near[id] = true
          term.send(id, b.img.path, b.img.cols, b.img.rows)
        else
          far[id] = true
        end
      end
    end
  end
  if term.total() > M.config.image_memory * 1e6 then
    for id in pairs(far) do
      if not near[id] then
        term.free(id)
      end
    end
  end
end

---@param S typeset.State
---@param b typeset.Block
local function clear(S, b)
  for _, id in ipairs(b.marks or {}) do
    pcall(vim.api.nvim_buf_del_extmark, S.buf, ns, id)
  end
  b.marks = nil
  if b.preview then
    pcall(vim.api.nvim_buf_del_extmark, S.buf, ns, b.preview)
    b.preview = nil
  end
end

--- Show the image in place of the block's source lines.
---@param S typeset.State
---@param b typeset.Block
local function place(S, b)
  clear(S, b)
  local s, e = range(S, b)
  if not s then
    return
  end
  local grid, hl = image(S, b)
  -- The page is transparent, so a background shows through it: the visual
  -- selection's on selected blocks, the cursor line's on the block the cursor is on.
  local selected = S.selected ~= nil and S.selected[b] == true
  local group = selected and "Visual" or (S.current == b and "CursorLine" or nil)
  if group then
    local ok, def = pcall(vim.api.nvim_get_hl, 0, { name = group, link = false })
    if ok and def and def.bg then
      hl = term.hl(S.ids[b.img.key], def.bg)
    end
  end
  local n, rows = e - s + 1, #grid
  local lines = vim.api.nvim_buf_get_lines(S.buf, s, e + 1, false)
  local marks = {}
  local function mark(row, col, opts)
    marks[#marks + 1] = vim.api.nvim_buf_set_extmark(S.buf, ns, row, col, opts)
  end
  for i = 1, math.min(n, rows) do
    mark(s + i - 1, 0, {
      end_row = s + i - 1,
      end_col = #lines[i],
      conceal = "",
      virt_text = { { grid[i], hl } },
      virt_text_pos = "overlay",
      virt_text_win_col = 0,
      hl_mode = "replace",
      number_hl_group = selected and "Visual" or nil,
      undo_restore = false,
      invalidate = true,
    })
  end
  if rows > n then
    local virt = {}
    for i = n + 1, rows do
      virt[#virt + 1] = { { grid[i], hl } }
    end
    mark(e, 0, { virt_lines = virt, undo_restore = false, invalidate = true })
  elseif rows < n then
    mark(s + rows, 0, { end_row = e, conceal_lines = "", undo_restore = false, invalidate = true })
  end
  b.marks = marks
end

--- Under a block being edited, show what it typesets to.
---@param S typeset.State
---@param b typeset.Block
local function preview(S, b)
  if b.preview then
    pcall(vim.api.nvim_buf_del_extmark, S.buf, ns, b.preview)
    b.preview = nil
  end
  if not (M.config.preview and b.rich and b.img) then
    return
  end
  local _, e = range(S, b)
  if not e then
    return
  end
  local grid, hl = image(S, b, true)
  local virt = {}
  for i = 1, #grid do
    virt[i] = { { grid[i], hl } }
  end
  b.preview = vim.api.nvim_buf_set_extmark(S.buf, ns, e, 0, { virt_lines = virt, undo_restore = false })
end

--- Join the lines of the paragraph being typed in, so that its source runs
--- across the page like the typeset text does.
---@param S typeset.State
---@param b typeset.Block
local function open_flow(S, b)
  if not M.config.reflow or S.flow or S.pin or not typing() then
    return
  end
  -- A save is in progress: other save handlers may let events run before the
  -- file is written, and the paragraph must not be joined again until it is.
  if S.writing and vim.uv.now() - S.writing < 3000 then
    return
  end
  local s, e = range(S, b)
  if s and flow.open(S, b, s, e) then
    set_range(S, b, s, s)
  end
end

--- Put the line breaks of the open paragraph back.
---@param S typeset.State
---@return typeset.Block? owner the block whose lines were restored
local function close_flow(S)
  if not S.flow then
    return
  end
  S.flow_timer:stop()
  local owner = block_at(S, S.flow.row)
  local s, e = flow.close(S)
  if s and owner then
    set_range(S, owner, s, e)
    return owner
  end
end

---@param S typeset.State
---@param b typeset.Block
local function reveal(S, b)
  S.reveal_timer:stop()
  close_flow(S)
  if S.revealed and S.revealed ~= b then
    clear(S, S.revealed)
  end
  clear(S, b)
  if S.current == b then
    S.current = nil
  end
  S.revealed = b
  open_flow(S, b)
  preview(S, b)
end

---@param S typeset.State
---@param force? boolean do not wait for the page of the edited text
local hide
function hide(S, force)
  local b = S.revealed
  if not b then
    return
  end
  if S.flow then
    local current = b.img ~= nil and S.tick == vim.api.nvim_buf_get_changedtick(S.buf)
    if not current and not force then
      -- The page for the edited text is being typeset. Keep the wide source
      -- on screen until it arrives (apply closes the paragraph then), so the
      -- narrow source never shows in between.
      if not S.flow_timer:is_active() then
        S.flow_timer:start(
          1500,
          0,
          vim.schedule_wrap(function()
            if state[S.buf] == S and S.flow and not typing() then
              hide(S, true)
            end
          end)
        )
      end
      return
    end
    -- line breaks do not change what is typeset, so the image stays right
    close_flow(S)
    if current then
      S.tick = vim.api.nvim_buf_get_changedtick(S.buf)
    end
  end
  S.revealed = nil
  clear(S, b)
  -- Only when nothing was edited is the image still right; otherwise the
  -- pending refresh puts the new one in place.
  if b.img and S.tick == vim.api.nvim_buf_get_changedtick(S.buf) then
    place(S, b)
    sync(S)
  end
end

-- cursor ----------------------------------------------------------------

---@param S typeset.State
---@return integer? line 0-indexed cursor line in a window showing the buffer
local function cursor_line(S)
  local win = vim.api.nvim_get_current_win()
  if vim.api.nvim_win_get_buf(win) ~= S.buf then
    win = vim.fn.bufwinid(S.buf)
    if win == -1 then
      return
    end
  end
  return vim.api.nvim_win_get_cursor(win)[1] - 1
end

--- Mark the typeset block the cursor is on.
---@param S typeset.State
---@param b? typeset.Block
local function set_current(S, b)
  local old = S.current
  if old == b then
    return
  end
  S.current = b
  if old and old.marks then
    place(S, old)
  end
  if b and b.marks then
    place(S, b)
  end
end

---@param S typeset.State
local function on_cursor(S)
  local line = cursor_line(S)
  if not line then
    return
  end
  local by_cursor = M.config.reveal == "cursor"
  if S.revealed then
    local s, e = range(S, S.revealed)
    local inside = s ~= nil and line >= s and line <= e
    if inside and (by_cursor or S.pin or typing()) then
      if typing() then
        S.flow_timer:stop()
        open_flow(S, S.revealed) -- again after a save put the line breaks back
      end
      return
    end
    if not inside then
      S.pin = false
    end
    hide(S)
    if S.revealed and not typing() then
      return -- the open paragraph is waiting for its page
    end
  end
  S.reveal_timer:stop()
  local b = block_at(S, line, true)
  set_current(S, b)
  if not b then
    return
  end
  if typing() then
    return reveal(S, b)
  end
  if not by_cursor then
    return
  end
  local s = range(S, b)
  if M.config.reveal_delay == 0 or vim.api.nvim_get_mode().mode:sub(1, 1) ~= "n" or line ~= s then
    return reveal(S, b)
  end
  S.reveal_timer:start(
    M.config.reveal_delay,
    0,
    vim.schedule_wrap(function()
      if state[S.buf] ~= S or not b.marks then
        return
      end
      local now = cursor_line(S)
      local bs, be = range(S, b)
      if now and bs and now >= bs and now <= be then
        reveal(S, b)
      end
    end)
  )
end

-- visual mode -------------------------------------------------------------

---@return boolean
local function visual()
  local mode = vim.api.nvim_get_mode().mode:sub(1, 1)
  return mode == "v" or mode == "V" or mode == "\22"
end

--- The lines of the visual selection, widened so that every typeset block it
--- touches is taken whole: a position inside an image means nothing.
---@param S typeset.State
---@return integer lo, integer hi, typeset.Block[] list the typeset blocks in it
local function selection(S)
  local a, c = vim.fn.line("v") - 1, vim.api.nvim_win_get_cursor(0)[1] - 1
  local lo, hi = math.min(a, c), math.max(a, c)
  local wlo, whi, list = lo, hi, {}
  for _, b in ipairs(S.blocks) do
    if b.img and b.marks then
      local s, e = range(S, b)
      if s and e >= lo and s <= hi then
        list[#list + 1] = b
        wlo, whi = math.min(wlo, s), math.max(whi, e)
      end
    end
  end
  return wlo, whi, list
end

--- Show which typeset blocks the visual selection covers.
---@param S typeset.State
local function update_selection(S)
  local want = {}
  if visual() and vim.api.nvim_get_current_buf() == S.buf then
    local _, _, list = selection(S)
    for _, b in ipairs(list) do
      want[b] = true
    end
  end
  local old = S.selected or {}
  S.selected = want
  for b in pairs(old) do
    if not want[b] and b.marks then
      place(S, b)
    end
  end
  for b in pairs(want) do
    if not old[b] and b.marks then
      place(S, b)
    end
  end
end

--- The selected lines as they read on the page: typeset blocks as plain text
--- (formulas spelled with Unicode, no markup), everything else as it is.
---@param S typeset.State
---@param lo integer
---@param hi integer
---@return string[]?
local function plain_lines(S, lo, hi)
  local all = vim.api.nvim_buf_get_lines(S.buf, 0, -1, false)
  local list = blocks[S.kind](S.buf, all, "full")
  if not list then
    return
  end
  local texts, err = render.plain({ lines = all, blocks = list, format = M.config.formats[S.kind], cfg = M.config })
  if not texts then
    vim.notify("typeset: could not make plain text, copied the source instead (" .. tostring(err) .. ")", vim.log.levels.WARN)
    return
  end
  local out, line = {}, lo
  for i, b in ipairs(list) do
    if b.e >= lo and b.s <= hi then
      while line < b.s do
        out[#out + 1] = all[line + 1]
        line = line + 1
      end
      if b.render and texts[i] ~= "" then
        vim.list_extend(out, vim.split(texts[i], "\n"))
      elseif b.kind == "fenced_code_block" and b.e - b.s >= 2 then
        for l = b.s + 1, b.e - 1 do -- the code without its fence
          out[#out + 1] = all[l + 1]
        end
      else
        for l = math.max(b.s, line), b.e do
          out[#out + 1] = all[l + 1]
        end
      end
      line = math.max(line, b.e + 1)
    end
  end
  while line <= hi do
    out[#out + 1] = all[line + 1]
    line = line + 1
  end
  return out
end

--- y / Y / d in visual mode over typeset blocks.
---@param what "plain"|"source"|"delete"
local function visual_key(what)
  local key = ({ plain = "y", source = "Y", delete = "d" })[what]
  local reg = vim.v.register
  local S = state[vim.api.nvim_get_current_buf()]
  local lo, hi, list
  if S then
    lo, hi, list = selection(S)
  end
  if not S or #list == 0 then
    -- nothing typeset in the selection: the ordinary command
    return vim.api.nvim_feedkeys('"' .. reg .. key, "n", false)
  end
  vim.api.nvim_feedkeys(vim.keycode("<Esc>"), "nx", false)
  if what == "delete" then
    return vim.cmd(("%d,%ddelete %s"):format(lo + 1, hi + 1, reg ~= '"' and reg or ""))
  end
  local lines = what == "plain" and plain_lines(S, lo, hi) or nil
  local plain = lines ~= nil
  lines = lines or vim.api.nvim_buf_get_lines(S.buf, lo, hi + 1, false)
  vim.fn.setreg(reg, lines, "V")
  vim.api.nvim_echo({ { ("%d line%s copied as %s"):format(#lines, #lines == 1 and "" or "s", plain and "plain text" or "source") } }, false, {})
end

--- Normal mode: open the block under the cursor as source and keep it open
--- until the cursor leaves it; on an open block, close it again.
local function toggle_open()
  local S = state[vim.api.nvim_get_current_buf()]
  local line = vim.api.nvim_win_get_cursor(0)[1] - 1
  if S and S.revealed then
    local s, e = range(S, S.revealed)
    if s and line >= s and line <= e then
      S.pin = false
      return on_cursor(S)
    end
  end
  local b = S and block_at(S, line, true)
  if not b then
    return vim.cmd("normal! " .. vim.v.count1 .. "\r")
  end
  S.pin = true
  set_current(S, nil)
  reveal(S, b)
end

--- The typeset block under the cursor, with its line range.
---@return typeset.State?, typeset.Block?, integer?, integer?
local function here()
  local S = state[vim.api.nvim_get_current_buf()]
  if not S then
    return
  end
  local b = block_at(S, vim.api.nvim_win_get_cursor(0)[1] - 1, true)
  if not b then
    return
  end
  local s, e = range(S, b)
  return S, b, s, e
end

--- Pin a block's tracked range after lines were added next to it.
---@param b typeset.Block
---@param s integer
---@param e integer
local function retrack(b, s, e)
  vim.api.nvim_buf_set_extmark(0, ns_track, s, 0, {
    id = b.track,
    end_row = e,
    end_col = #vim.api.nvim_buf_get_lines(0, e, e + 1, false)[1],
    end_right_gravity = true,
  })
end

-- A typeset block is one unit on the page, so the linewise commands that
-- would otherwise hit an unseen source line act on the whole block.
local block_keys = {
  dd = function(s, e)
    vim.cmd(("%d,%ddelete"):format(s + 1, e + 1))
  end,
  yy = function(s, e)
    vim.cmd(("%d,%dyank"):format(s + 1, e + 1))
  end,
  -- a new block after / before this one; list items stay in their list
  o = function(s, e, b)
    local new = b.kind == "list_item" and { "" } or { "", "" }
    vim.api.nvim_buf_set_lines(0, e + 1, e + 1, false, new)
    retrack(b, s, e)
    vim.api.nvim_win_set_cursor(0, { e + 1 + #new, 0 })
    vim.cmd("startinsert")
  end,
  O = function(s, e, b)
    local new = b.kind == "list_item" and { "" } or { "", "" }
    vim.api.nvim_buf_set_lines(0, s, s, false, new)
    retrack(b, s + #new, e + #new)
    vim.api.nvim_win_set_cursor(0, { s + 1, 0 })
    vim.cmd("startinsert")
  end,
  p = function(_, e)
    vim.cmd(("%dput"):format(e + 1))
  end,
  P = function(s)
    vim.cmd(("%dput!"):format(s + 1))
  end,
}

---@param key string
local function block_key(key)
  local _, b, s, e = here()
  local linewise_put = (key ~= "p" and key ~= "P") or vim.fn.getregtype(vim.v.register):sub(1, 1) == "V"
  if b and s and vim.v.count == 0 and vim.v.register == '"' and linewise_put then
    return block_keys[key](s, e, b)
  end
  local reg = vim.v.register ~= '"' and ('"' .. vim.v.register) or ""
  vim.api.nvim_feedkeys(reg .. (vim.v.count > 0 and vim.v.count or "") .. key, "n", false)
end

--- j / k step over a typeset block as if it were one line.
---@param key "j"|"k"
local function step(key)
  local buf = vim.api.nvim_get_current_buf()
  local S = state[buf]
  local dir = key == "j" and 1 or -1
  local count = vim.v.count
  local line = vim.api.nvim_win_get_cursor(0)[1] - 1
  local last = vim.api.nvim_buf_line_count(buf) - 1
  local special = false
  if S then
    for _ = 1, math.max(count, 1) do
      local cur = block_at(S, line, true)
      local target = line + dir
      if cur then
        local s, e = range(S, cur)
        target = dir > 0 and e + 1 or s - 1
      end
      if target < 0 or target > last then
        break
      end
      local dst = block_at(S, target, true)
      if dst then
        target = range(S, dst)
      end
      special = special or cur ~= nil or dst ~= nil
      line = target
    end
  end
  if not special then
    -- nothing typeset on the way: plain motion, by screen line without a count
    return vim.cmd("normal! " .. (count == 0 and ("g" .. key) or (count .. key)))
  end
  vim.cmd("normal! m'")
  vim.api.nvim_win_set_cursor(0, { line + 1, 0 })
end

-- refresh ---------------------------------------------------------------

---@param S typeset.State
---@return integer
local function page_cols(S)
  local cols = M.config.width or term.max_cells
  for _, win in ipairs(vim.fn.win_findbuf(S.buf)) do
    local info = vim.fn.getwininfo(win)[1]
    if info then
      cols = math.min(cols, info.width - info.textoff)
    end
  end
  return math.max(20, math.min(cols, term.max_cells))
end

---@param S typeset.State
local function window_options(S)
  for _, win in ipairs(vim.fn.win_findbuf(S.buf)) do
    if not S.saved[win] then
      S.saved[win] = { conceallevel = vim.wo[win].conceallevel, concealcursor = vim.wo[win].concealcursor }
    end
    vim.wo[win][0].conceallevel = 2
    -- the joined paragraph is the cursor line: its markup must stay visible,
    -- or the row widths the justification counts on would be wrong
    vim.wo[win][0].concealcursor = S.flow and "" or "nvc"
  end
end

---@param S typeset.State
---@param list typeset.Block[]
---@param tick integer
local function apply(S, list, tick)
  local line = cursor_line(S)
  local mode = vim.api.nvim_get_mode().mode:sub(1, 1)
  local was_open = false
  if S.revealed and line then
    local s, e = range(S, S.revealed)
    was_open = s ~= nil and line >= s and line <= e
  end
  vim.api.nvim_buf_clear_namespace(S.buf, ns, 0, -1)
  vim.api.nvim_buf_clear_namespace(S.buf, ns_track, 0, -1)
  S.blocks, S.tick, S.revealed, S.current = list, tick, nil, nil
  S.reveal_timer:stop()
  window_options(S)

  local lines = vim.api.nvim_buf_get_lines(S.buf, 0, -1, false)
  local used = {}
  for _, b in ipairs(list) do
    if b.img and lines[b.e + 1] then
      used[b.img.key] = true
      b.track = vim.api.nvim_buf_set_extmark(S.buf, ns_track, b.s, 0, {
        end_row = b.e,
        end_col = #lines[b.e + 1],
        end_right_gravity = true,
      })
      -- Source shows while typing in the block or while it is held open by
      -- hand; with reveal = "cursor", whenever the cursor is in it (except on
      -- a file that was just opened, which shows as a complete page).
      local inside = line ~= nil and line >= b.s and line <= b.e
      local open = typing() or (S.pin and was_open)
      if M.config.reveal == "cursor" then
        open = open or S.touched or was_open or mode ~= "n" or line ~= b.s
      end
      if inside and open then
        S.revealed = b
        preview(S, b)
      else
        place(S, b)
      end
    end
  end
  for key, id in pairs(S.ids) do
    if not used[key] then
      term.free(id)
      S.ids[key] = nil
    end
  end
  if S.flow then
    if S.revealed and typing() then
      flow.justify(S)
    else
      -- typing is over and the page is ready: give the paragraph its line
      -- breaks back under the image that was just placed
      local owner = close_flow(S)
      S.tick = vim.api.nvim_buf_get_changedtick(S.buf)
      if owner and owner.marks then
        place(S, owner)
      end
    end
  end
  if not S.revealed then
    S.pin = false
    set_current(S, line and block_at(S, line, true) or nil)
  end
  S.selected = nil
  update_selection(S)
  sync(S)
end

--- Where LaTeX looks for figures: paths are relative to the main file (found
--- through vimtex when the buffer is a chapter of a larger document), and
--- \graphicspath may sit in this buffer, the main file, or a preamble file.
---@param buf integer
---@param lines string[]
---@param name string
---@param bufdir string
---@return string dir, string[] graphicspath
local function latex_paths(buf, lines, name, bufdir)
  -- b:vimtex holds funcrefs, so read just the two strings
  local function vimtex(key)
    local ok, value = pcall(vim.api.nvim_buf_call, buf, function()
      return vim.fn.eval(("get(get(b:, 'vimtex', {}), '%s', '')"):format(key))
    end)
    return ok and type(value) == "string" and value ~= "" and value or nil
  end
  local main = vimtex("tex") or name
  local root = vimtex("root") or bufdir
  local found = blocks.graphicspath(lines)
  local function read(path)
    local ok, content = pcall(vim.fn.readfile, path)
    return ok and content or {}
  end
  local main_lines = lines
  if #found == 0 and main ~= name and vim.fn.filereadable(main) == 1 then
    main_lines = read(main)
    found = blocks.graphicspath(main_lines)
  end
  if #found == 0 then
    for _, file in ipairs(blocks.preamble_inputs(main_lines, root)) do
      if vim.fn.filereadable(file) == 1 then
        found = blocks.graphicspath(read(file))
        if #found > 0 then
          break
        end
      end
    end
  end
  return root, found
end

---@param S typeset.State
local refresh
function refresh(S)
  if state[S.buf] ~= S or not vim.api.nvim_buf_is_valid(S.buf) then
    return
  end
  if S.running then
    S.again = true
    return
  end
  if vim.fn.bufwinid(S.buf) == -1 then
    return
  end
  if not render.is_prepared() then
    -- first use: look up the fonts in the background, then come back
    S.running = true
    return render.prepare(M.config, function()
      S.running = false
      refresh(S)
    end)
  end
  local buf = S.buf
  local tick = vim.api.nvim_buf_get_changedtick(buf)
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local list = blocks[S.kind](buf, lines, M.config.mode)
  if not list then
    return vim.notify("typeset: no " .. S.kind .. " parser for this buffer", vim.log.levels.WARN)
  end
  S.cols = page_cols(S)
  local name = vim.api.nvim_buf_get_name(buf)
  local bufdir = name ~= "" and vim.fn.fnamemodify(name, ":p:h") or vim.fn.getcwd()
  local dir, graphicspath = bufdir, nil
  if S.kind == "latex" then
    dir, graphicspath = latex_paths(buf, lines, name, bufdir)
  end
  S.running = true
  render.run({
    lines = lines,
    blocks = list,
    format = M.config.formats[S.kind],
    dir = dir,
    bufdir = bufdir,
    graphicspath = graphicspath,
    style = render.style(M.config, S.cols),
    cfg = M.config,
  }, function(ok, err)
    S.running = false
    if state[buf] ~= S or not vim.api.nvim_buf_is_valid(buf) then
      return
    end
    S.error = not ok and err or nil
    if not ok and S.flow and not typing() then
      hide(S, true)
    end
    if ok and tick == vim.api.nvim_buf_get_changedtick(buf) then
      apply(S, list, tick)
    end
    if S.again or tick ~= vim.api.nvim_buf_get_changedtick(buf) then
      S.again = false
      refresh(S)
    end
  end)
end

---@param S typeset.State
---@param ms? integer
local function schedule(S, ms)
  S.timer:stop()
  S.timer:start(
    ms or M.config.debounce,
    0,
    vim.schedule_wrap(function()
      refresh(S)
    end)
  )
end

-- other renderers of the same buffer -------------------------------------

---@param buf integer
---@param on boolean
local function others(buf, on)
  vim.api.nvim_buf_call(buf, function()
    local ok, rm = pcall(require, "render-markdown")
    if ok and package.loaded["render-markdown"] then
      pcall(on and rm.buf_enable or rm.buf_disable)
    end
  end)
  local snacks = rawget(_G, "Snacks")
  if not (snacks and package.loaded["snacks.image"]) then
    return
  end
  if on then
    vim.b[buf].snacks_image_attached = nil
    pcall(function()
      snacks.image.doc.attach(buf)
    end)
  else
    vim.b[buf].snacks_image_attached = true
    pcall(vim.api.nvim_del_augroup_by_name, "snacks.image.inline." .. buf)
    pcall(function()
      snacks.image.placement.clean(buf)
    end)
  end
end

-- public ----------------------------------------------------------------

---@param buf? integer
function M.enable(buf)
  buf = (buf == nil or buf == 0) and vim.api.nvim_get_current_buf() or buf
  if state[buf] then
    return
  end
  local kind = M.config.filetypes[vim.bo[buf].filetype]
  if not kind then
    return vim.notify("typeset: only Markdown and LaTeX buffers are supported", vim.log.levels.WARN)
  end
  for _, exe in ipairs({ M.config.pandoc, M.config.typst }) do
    if vim.fn.executable(exe) ~= 1 then
      return vim.notify("typeset: `" .. exe .. "` is not on PATH", vim.log.levels.ERROR)
    end
  end
  local S = {
    buf = buf,
    kind = kind,
    blocks = {},
    tick = -1,
    ids = {},
    cols = 0,
    timer = assert(vim.uv.new_timer()),
    reveal_timer = assert(vim.uv.new_timer()),
    flow_timer = assert(vim.uv.new_timer()),
    running = false,
    again = false,
    saved = {},
    group = vim.api.nvim_create_augroup("typeset." .. buf, { clear = true }),
  }
  state[buf] = S
  vim.b[buf].typeset_off = nil
  if M.config.disable_autoformat then
    S.formatting = { autoformat = vim.b[buf].autoformat, disable_autoformat = vim.b[buf].disable_autoformat }
    vim.b[buf].autoformat = false -- LazyVim
    vim.b[buf].disable_autoformat = true -- the usual conform.nvim switch
  end
  others(buf, false)

  local function au(events, fn, opts)
    vim.api.nvim_create_autocmd(
      events,
      vim.tbl_extend("force", { group = S.group, buffer = buf, callback = fn }, opts or {})
    )
  end
  au({ "TextChanged", "TextChangedI" }, function()
    S.touched = true
    if S.flow then
      flow.guard_undo(S)
      flow.justify(S)
    else
      flow.guard_redo(S)
    end
    schedule(S)
  end)
  -- the file on disk never holds a joined paragraph
  au("BufWritePre", function()
    S.writing = vim.uv.now()
    close_flow(S)
  end)
  au("BufWritePost", function()
    S.writing = nil
    vim.schedule(function()
      if state[buf] == S and S.revealed and typing() then
        open_flow(S, S.revealed)
      end
    end)
  end)
  au({ "BufLeave", "BufUnload" }, function()
    close_flow(S)
  end)
  au({ "InsertLeave", "BufWritePost" }, function()
    schedule(S, 20)
  end)
  -- the mode has not changed yet when these fire, so look again right after
  au({ "InsertEnter", "InsertLeave" }, function()
    S.touched = true
    vim.schedule(function()
      if state[buf] == S then
        on_cursor(S)
      end
    end)
  end)
  au({ "CursorMoved", "CursorMovedI" }, function()
    S.touched = true
    on_cursor(S)
    update_selection(S)
  end)
  au("ModeChanged", function()
    if vim.api.nvim_get_current_buf() == buf then
      update_selection(S)
    end
  end, { buffer = nil })
  au("BufWinEnter", function()
    window_options(S)
    schedule(S, 20)
  end)
  au({ "BufDelete", "BufWipeout" }, function()
    M.disable(buf)
  end)
  au({ "VimResized", "WinResized" }, function()
    term.reset_cell()
    if page_cols(S) ~= S.cols or not term.cell(M.config.cell).detected then
      schedule(S)
    end
    flow.justify(S)
  end, { buffer = nil })
  au("WinScrolled", function()
    sync(S)
  end, { buffer = nil })
  au("ColorScheme", function()
    schedule(S)
  end, { buffer = nil })
  au("VimLeavePre", function()
    close_flow(S)
    term.free_all()
  end, { buffer = nil })

  for key, motion in pairs({ j = "j", k = "k", ["<Down>"] = "j", ["<Up>"] = "k" }) do
    vim.keymap.set({ "n", "x" }, key, function()
      step(motion)
    end, { buffer = buf, desc = "typeset: step over typeset blocks" })
  end
  for key, what in pairs({ y = "plain", Y = "source", d = "delete", x = "delete" }) do
    vim.keymap.set("x", key, function()
      visual_key(what)
    end, { buffer = buf, desc = "typeset: " .. what .. " whole typeset blocks" })
  end
  for key, motion in pairs({ ["<Up>"] = "gk", ["<Down>"] = "gj" }) do
    vim.keymap.set("i", key, function()
      return S.flow and ("<C-o>" .. motion) or key
    end, { buffer = buf, expr = true, replace_keycodes = true, desc = "typeset: by screen row in an open paragraph" })
  end
  for key in pairs(block_keys) do
    vim.keymap.set("n", key, function()
      block_key(key)
    end, { buffer = buf, desc = "typeset: " .. key .. " on a whole typeset block" })
  end
  if M.config.open_key then
    vim.keymap.set("n", M.config.open_key, toggle_open, { buffer = buf, desc = "typeset: open / close block source" })
  end

  refresh(S)
  if not M.config.cell then
    term.query(function()
      for _, other in pairs(state) do
        schedule(other, 0)
      end
    end)
  end
end

---@param buf? integer
function M.disable(buf)
  buf = (buf == nil or buf == 0) and vim.api.nvim_get_current_buf() or buf
  local S = state[buf]
  if not S then
    return
  end
  state[buf] = nil
  close_flow(S)
  S.timer:stop()
  S.reveal_timer:stop()
  S.flow_timer:stop()
  S.timer:close()
  S.reveal_timer:close()
  S.flow_timer:close()
  pcall(vim.api.nvim_del_augroup_by_id, S.group)
  for _, id in pairs(S.ids) do
    term.free(id)
  end
  if not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  vim.b[buf].typeset_off = true -- turned off by hand: do not open it as a page again on its own
  if S.formatting then
    vim.b[buf].autoformat = S.formatting.autoformat
    vim.b[buf].disable_autoformat = S.formatting.disable_autoformat
  end
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  vim.api.nvim_buf_clear_namespace(buf, ns_track, 0, -1)
  for _, key in ipairs({ "j", "k", "<Down>", "<Up>", "dd", "yy", "o", "O", "p", "P", M.config.open_key or "" }) do
    pcall(vim.keymap.del, "n", key, { buffer = buf })
  end
  for _, key in ipairs({ "j", "k", "<Down>", "<Up>", "y", "Y", "d", "x" }) do
    pcall(vim.keymap.del, "x", key, { buffer = buf })
  end
  pcall(vim.keymap.del, "i", "<Up>", { buffer = buf })
  pcall(vim.keymap.del, "i", "<Down>", { buffer = buf })
  for win, saved in pairs(S.saved) do
    if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == buf then
      vim.wo[win][0].conceallevel = saved.conceallevel
      vim.wo[win][0].concealcursor = saved.concealcursor
    end
  end
  others(buf, true)
end

---@param buf? integer
function M.toggle(buf)
  buf = (buf == nil or buf == 0) and vim.api.nvim_get_current_buf() or buf
  if state[buf] then
    M.disable(buf)
  else
    M.enable(buf)
  end
end

--- Should this buffer be opened as a page without being asked?
---@param buf integer
---@return boolean
local function wants_page(buf)
  if not M.config.auto or state[buf] or not vim.api.nvim_buf_is_valid(buf) then
    return false
  end
  -- only real files: not hover windows, pickers, previews or scratch buffers
  if not M.config.filetypes[vim.bo[buf].filetype] or vim.bo[buf].buftype ~= "" then
    return false
  end
  if vim.b[buf].typeset_off or vim.api.nvim_buf_get_name(buf) == "" then
    return false
  end
  if vim.api.nvim_buf_line_count(buf) > M.config.auto_max_lines or not term.supported() then
    return false
  end
  if vim.fn.executable(M.config.pandoc) ~= 1 or vim.fn.executable(M.config.typst) ~= 1 then
    return false
  end
  local win = vim.fn.bufwinid(buf)
  return win ~= -1 and vim.api.nvim_win_get_config(win).relative == "" and not vim.wo[win].diff
end

---@param buf integer
local function auto_enable(buf)
  -- after the other FileType handlers, so their renderers can be switched off
  vim.schedule(function()
    if wants_page(buf) then
      M.enable(buf)
    end
  end)
end

--- Turn automatic page view on or off for this session.
---@param on? boolean
function M.auto(on)
  if on == nil then
    on = not M.config.auto
  end
  M.config.auto = on
  if on then
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      auto_enable(vim.api.nvim_win_get_buf(win))
    end
  end
  vim.notify("typeset: automatic page view " .. (on and "on" or "off"))
end

--- Switch between a fully typeset page and typeset-only-what-text-cannot-show.
---@param mode? "full"|"hybrid"
function M.mode(mode)
  M.config.mode = mode or (M.config.mode == "full" and "hybrid" or "full")
  for _, S in pairs(state) do
    schedule(S, 0)
  end
  vim.notify("typeset: " .. M.config.mode)
end

--- Why did a block stay as source? Shows the last conversion errors.
function M.errors()
  local out = {}
  for _, S in pairs(state) do
    if S.error then
      out[#out + 1] = S.error
    end
  end
  if render.last_error then
    out[#out + 1] = render.last_error
  end
  vim.notify(#out > 0 and table.concat(out, "\n\n") or "typeset: no errors", vim.log.levels.INFO)
end

---@param buf integer
---@return boolean
function M.enabled(buf)
  return state[buf] ~= nil
end

---@param opts? table
function M.setup(opts)
  M.config = vim.tbl_deep_extend("force", M.config, opts or {})
  if opts and opts.font then
    M.config.font = opts.font
  end
  local keys = M.config.keys or {}
  if keys.toggle then
    vim.keymap.set("n", keys.toggle, M.toggle, { desc = "Typeset: toggle page view" })
  end
  if keys.mode then
    vim.keymap.set("n", keys.mode, function()
      M.mode()
    end, { desc = "Typeset: full / hybrid" })
  end
  local group = vim.api.nvim_create_augroup("typeset.auto", { clear = true })
  vim.api.nvim_create_autocmd({ "FileType", "BufWinEnter" }, {
    group = group,
    callback = function(ev)
      auto_enable(ev.buf)
    end,
  })
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    auto_enable(vim.api.nvim_win_get_buf(win))
  end
  vim.defer_fn(function()
    render.prune(14)
  end, 3000)
end

return M
