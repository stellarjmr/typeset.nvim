-- Source blocks -> typst (through pandoc) -> one PNG per block.
-- Every PNG is exactly `cols` cells wide and a whole number of rows tall, so
-- it maps 1:1 onto terminal cells without scaling.
local term = require("typeset.term")

local M = {}
local uv = vim.uv
local SEP = "TSBLKSEP7Q"
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":h:h:h")
local filter = root .. "/filters/typeset.lua"
local cache = vim.fn.stdpath("cache") .. "/typeset"
local jobn = 0

M.failed = {} ---@type table<string, string> block key -> typst error
M.last_error = nil ---@type string?

---@param key string
local function png(key)
  return cache .. "/" .. key .. ".png"
end

---@param names string[]
---@param fallback string
local function fg(names, fallback)
  for _, name in ipairs(names) do
    local ok, hl = pcall(vim.api.nvim_get_hl, 0, { name = name, link = false })
    if ok and hl and hl.fg then
      return ("#%06x"):format(hl.fg)
    end
  end
  return fallback
end

---@param list string[]
local function fonts(list)
  local out = {}
  for _, f in ipairs(list) do
    out[#out + 1] = ('"%s"'):format(f)
  end
  return "(" .. table.concat(out, ", ") .. ",)"
end

local template = [=[
#let CW = ${cw}pt
#let CH = ${ch}pt
#let W = ${cols} * CW
#let FG = rgb("${fg}")
#let DIM = rgb("${dim}")
#let ACC = rgb("${link}")
#set page(width: W, height: auto, margin: 0pt, fill: none)
// Body text is the terminal's own font at the terminal's own size, and a line
// is exactly one cell high, so a typeset paragraph sits on the terminal grid.
#set text(font: ${font}, size: ${size}pt, weight: ${weight}, fill: FG, top-edge: 0.8em, bottom-edge: -0.2em)
#set par(leading: ${leading}pt, spacing: ${spacing}pt, justify: ${justify})
#set text(hyphenate: false)
#show math.equation: set text(font: ${math}, weight: 450)
#show raw: set text(font: ${mono}, fill: rgb("${raw}"))
#show raw.where(block: false): box.with(fill: FG.transparentize(90%), inset: (x: 0.2em), outset: (y: 0.1em), radius: 0.2em)
#show strong: set text(weight: "bold", fill: rgb("${strong}"))
#show link: set text(fill: ACC)
#show heading: set block(above: 0pt, below: 0pt)
#show heading: set text(weight: "bold")
#show heading.where(level: 1): set text(size: 1.6em, fill: rgb("${h1}"))
#show heading.where(level: 2): set text(size: 1.35em, fill: rgb("${h2}"))
#show heading.where(level: 3): set text(size: 1.15em, fill: rgb("${h3}"))
#show heading.where(level: 4): set text(size: 1em, fill: rgb("${h4}"))
#show heading.where(level: 5): set text(size: 1em, fill: rgb("${h5}"))
#show heading.where(level: 6): set text(size: 1em, fill: rgb("${h6}"))
#set table(inset: (x: 0.9em, y: 0.42em), stroke: (_, y) => (top: if y == 0 { 0.09em + FG } else if y == 1 { 0.05em + FG } else { 0.03em + DIM.transparentize(50%) }))
#set table.hline(stroke: 0pt)
#show table.cell.where(y: 0): strong
#show table: it => box(stroke: (bottom: 0.09em + FG), it)
#set figure(numbering: none, gap: 0.5em)
#show figure.caption: set text(size: 0.9em, fill: DIM)
${imgcap}
#show quote.where(block: true): it => block(stroke: (left: 0.18em + DIM), inset: (left: 0.9em, y: 0.25em), text(fill: rgb("${quote}"), it.body))
#set list(indent: 0.3em, body-indent: 0.6em)
#set enum(indent: 0.3em, body-indent: 0.6em)
#set terms(hanging-indent: 1.5em)
#set footnote.entry(separator: line(length: 20%, stroke: 0.04em + DIM))
#let horizontalrule = line(length: 100%, stroke: 0.06em + DIM)
#let divider() = line(length: 100%, stroke: 0.06em + DIM)
#let blk(body) = context {
  let h = measure(width: W, body).height
  let rows = calc.max(1, calc.ceil(h / CH - 0.02))
  block(width: W, height: rows * CH, breakable: false, align(horizon, body))
}
]=]

---@class typeset.Style
---@field sig string
---@field preamble string
---@field cw integer
---@field ch integer
---@field cols integer

-- terminal font --------------------------------------------------------

local weights = { thin = 100, extralight = 200, light = 300, regular = 400, medium = 500, semibold = 600, bold = 700, extrabold = 800, black = 900 }
local term_font ---@type {families: string[], size?: number, weight?: integer}|false|nil
local known ---@type table<string, string>? lower-case family name -> the name typst knows
local advances = {} ---@type table<string, number>

---@param stdout string output of `ghostty +show-config`
local function parse_ghostty(stdout)
  local out = { families = {} }
  for line in stdout:gmatch("[^\n]+") do
    local key, value = line:match("^([%w-]+)%s*=%s*(.-)%s*$")
    if key == "font-family" then
      if value == "" then
        out.families = {}
      else
        out.families[#out.families + 1] = value:gsub('^"(.*)"$', "%1")
      end
    elseif key == "font-size" then
      out.size = tonumber(value)
    elseif key == "font-style" then
      out.weight = weights[value:lower():gsub("[%s-]", "")]
    end
  end
  return #out.families > 0 and out or false
end

---@param cfg table
local function uses_ghostty(cfg)
  return vim.env.TERM_PROGRAM == "ghostty" and vim.fn.executable(cfg.ghostty) == 1
end

--- Font families, size (pt) and weight of the terminal, read from Ghostty.
---@param cfg table
local function terminal_font(cfg)
  if term_font == nil then
    term_font = false
    if uses_ghostty(cfg) then
      local res = vim.system({ cfg.ghostty, "+show-config" }, { text = true }):wait(3000)
      term_font = res.code == 0 and parse_ghostty(res.stdout or "") or false
    end
  end
  return term_font or nil
end

---@param stdout string output of `typst fonts`
local function parse_fonts(stdout)
  local out = {}
  for name in stdout:gmatch("[^\n]+") do
    out[name:lower()] = name
  end
  return out
end

--- Keep the families typst can find. Typst may know a family by a shorter
--- name than the terminal does ("Maple Mono NF CN" is "Maple Mono NF").
---@param list string[]
---@param cfg table
---@return string[]
local function resolve(list, cfg)
  if not known then
    local res = vim.system({ cfg.typst, "fonts" }, { text = true }):wait(5000)
    known = parse_fonts((res.code == 0 and res.stdout) or "")
  end
  local out, seen = {}, {}
  for _, family in ipairs(list) do
    local name = family
    while name and not known[name:lower()] do
      name = name:match("^(.+)%s+%S+$")
    end
    name = name and known[name:lower()]
    if name and not seen[name] then
      seen[name] = true
      out[#out + 1] = name
    end
  end
  return out
end

--- The body font: the terminal's, unless the user names another.
---@param cfg table
---@return string typst array of families
local function body_font(cfg)
  local tf = terminal_font(cfg)
  local families = resolve(cfg.font or (tf and tf.families) or cfg.mono_font, cfg)
  -- DejaVu Sans Mono is built into typst, so the list is never empty
  for _, extra in ipairs(resolve(vim.list_extend(vim.deepcopy(cfg.fallback_font or {}), { "DejaVu Sans Mono" }), cfg)) do
    if not vim.tbl_contains(families, extra) then
      families[#families + 1] = extra
    end
  end
  if #families == 0 then
    families = { "DejaVu Sans Mono" }
  end
  return fonts(families)
end

---@param list string typst array of families
---@param cfg table
---@return string[][] commands that print the advance width of a character at 100pt
local function advance_commands(list, cfg)
  local file = cache .. "/advance.typ"
  vim.fn.mkdir(cache, "p")
  local f = assert(io.open(file, "w"))
  f:write(("#context [#metadata(measure(text(font: %s, size: 100pt)[M]).width.pt()) <adv>]\n"):format(list))
  f:close()
  return {
    { cfg.typst, "eval", "query(<adv>).first().value", "--in", file },
    { cfg.typst, "query", file, "<adv>", "--field", "value", "--one" }, -- typst before 0.15
  }
end

---@param res vim.SystemCompleted
---@return number? fraction of an em
local function parse_advance(res)
  local value = res.code == 0 and tonumber(vim.trim(res.stdout or "")) or nil
  return (value and value > 20 and value < 120) and value / 100 or nil
end

--- Advance width of one character of the first font, as a fraction of an em.
---@param list string typst array of families
---@param cfg table
---@return number
local function advance(list, cfg)
  if not advances[list] then
    for _, cmd in ipairs(advance_commands(list, cfg)) do
      advances[list] = parse_advance(vim.system(cmd, { text = true }):wait(5000))
      if advances[list] then
        break
      end
    end
    advances[list] = advances[list] or 0.6
  end
  return advances[list]
end

local prepared, waiting = false, nil ---@type boolean, fun()[]?

---@return boolean
function M.is_prepared()
  return prepared
end

--- Look up the terminal font, typst's fonts and the font's width without
--- blocking the editor; `style` then finds them ready.
---@param cfg table
---@param cb fun()
function M.prepare(cfg, cb)
  if prepared then
    return cb()
  end
  if waiting then
    waiting[#waiting + 1] = cb
    return
  end
  waiting = { cb }
  local function finish()
    prepared = true
    local list = waiting or {}
    waiting = nil
    for _, fn in ipairs(list) do
      fn()
    end
  end
  local pending = 2
  local function step()
    pending = pending - 1
    if pending > 0 then
      return
    end
    local list = body_font(cfg)
    if advances[list] or cfg.font_size then
      return finish()
    end
    local cmds = advance_commands(list, cfg)
    local function try(i)
      if not cmds[i] then
        advances[list] = 0.6
        return finish()
      end
      vim.system(cmds[i], { text = true }, vim.schedule_wrap(function(res)
        advances[list] = parse_advance(res)
        if advances[list] then
          finish()
        else
          try(i + 1)
        end
      end))
    end
    try(1)
  end
  if term_font ~= nil or not uses_ghostty(cfg) then
    term_font = term_font or false
    step()
  else
    vim.system({ cfg.ghostty, "+show-config" }, { text = true }, vim.schedule_wrap(function(res)
      term_font = res.code == 0 and parse_ghostty(res.stdout or "") or false
      step()
    end))
  end
  if known then
    step()
  else
    vim.system({ cfg.typst, "fonts" }, { text = true }, vim.schedule_wrap(function(res)
      known = parse_fonts((res.code == 0 and res.stdout) or "")
      step()
    end))
  end
end

---@param color string "#rrggbb"
---@param toward integer 0 or 255
---@param amount number
local function shift(color, toward, amount)
  local r, g, b = color:match("#(%x%x)(%x%x)(%x%x)")
  local function mix(c)
    local v = tonumber(c, 16)
    return math.floor(v + (toward - v) * amount + 0.5)
  end
  return ("#%02x%02x%02x"):format(mix(r), mix(g), mix(b))
end

---@param cfg table
---@param cols integer
---@return typeset.Style
function M.style(cfg, cols)
  local cell = term.cell(cfg.cell)
  local cw, ch = math.floor(cell.w + 0.5), math.floor(cell.h + 0.5)
  local dark = vim.o.background == "dark"
  local normal = fg({ "Normal" }, dark and "#d4d4d4" or "#24292e")
  local function heading(n)
    return fg({ "@markup.heading." .. n .. ".markdown", "@markup.heading." .. n, "markdownH" .. n, "Title" }, normal)
  end

  local tf = terminal_font(cfg)
  local body = body_font(cfg)
  -- the terminal's size: the one at which a character is one cell wide
  local size = cfg.font_size
  if not size then
    local adv = advance(body, cfg)
    size = cw / adv
    if tf and tf.size then
      local best
      for _, k in ipairs({ 1, 1.25, 1.5, 1.75, 2, 2.5, 3, 4 }) do
        local off = math.abs(tf.size * k * adv - cw)
        if off <= 0.04 * cw + 0.5 and (not best or off < best.off) then
          best = { off = off, size = tf.size * k }
        end
      end
      size = best and best.size or size
    end
  end
  size = size * cfg.scale
  local leading = cfg.leading and cfg.leading * size or math.max(ch - size, 0)

  local vars = {
    cw = cw,
    ch = ch,
    cols = cols,
    fg = normal,
    dim = fg({ "Comment" }, dark and "#808080" or "#6a737d"),
    link = fg({ "@markup.link.url", "@markup.link", "Underlined" }, dark and "#7aa2f7" or "#0366d6"),
    quote = fg({ "@markup.quote", "Comment" }, normal),
    raw = fg({ "@markup.raw.markdown_inline", "@markup.raw" }, normal),
    strong = fg({ "@markup.strong" }, shift(normal, dark and 255 or 0, 0.45)),
    h1 = heading(1),
    h2 = heading(2),
    h3 = heading(3),
    h4 = heading(4),
    h5 = heading(5),
    h6 = heading(6),
    font = body,
    math = fonts(cfg.math_font),
    mono = body,
    size = ("%.2f"):format(size),
    weight = cfg.weight or (tf and tf.weight) or 400,
    leading = ("%.2f"):format(leading),
    spacing = ("%.2f"):format(leading + ch),
    justify = cfg.justify and "true" or "false",
    imgcap = cfg.image_max_rows
        and ([[#show image: it => context {
  let m = measure(it)
  if m.height > %d * CH { box(height: %d * CH, it) } else { it }
}]]):format(cfg.image_max_rows, cfg.image_max_rows)
      or "",
  }
  local preamble = template:gsub("%${(%w+)}", function(k)
    return tostring(vars[k])
  end)
  if cfg.preamble then
    preamble = preamble .. cfg.preamble .. "\n"
  end
  return { sig = vim.fn.sha256(preamble), preamble = preamble, cw = cw, ch = ch, cols = cols }
end

---@param path string
---@return integer? width, integer? height
local function png_size(path)
  local f = io.open(path, "rb")
  if not f then
    return
  end
  local head = f:read(24)
  f:close()
  if not head or #head < 24 or head:sub(2, 4) ~= "PNG" then
    return
  end
  local function u32(i)
    local a, b, c, d = head:byte(i, i + 3)
    return ((a * 256 + b) * 256 + c) * 256 + d
  end
  return u32(17), u32(21)
end

---@param items {key: string, seg: string}[]
---@param style typeset.Style
---@param cfg table
---@param cb fun(ok: boolean, err?: string)
local function compile(items, style, cfg, cb)
  jobn = jobn + 1
  local dir = ("%s/job-%d-%d"):format(cache, uv.os_getpid(), jobn)
  vim.fn.mkdir(dir, "p")
  local parts = { style.preamble }
  for i, it in ipairs(items) do
    if i > 1 then
      parts[#parts + 1] = "#pagebreak()"
    end
    parts[#parts + 1] = "#blk[\n" .. it.seg .. "\n]"
  end
  local f = assert(io.open(dir .. "/job.typ", "w"))
  f:write(table.concat(parts, "\n"))
  f:close()
  vim.system(
    { cfg.typst, "compile", "--root", "/", "--format", "png", "--ppi", "72", dir .. "/job.typ", dir .. "/p-{p}.png" },
    { text = true },
    vim.schedule_wrap(function(res)
      local ok = res.code == 0
      if ok then
        for i, it in ipairs(items) do
          if not uv.fs_rename(("%s/p-%d.png"):format(dir, i), png(it.key)) then
            ok = false
          end
        end
      end
      vim.fn.delete(dir, "rf")
      cb(ok, ok and nil or (res.stderr ~= "" and res.stderr or "typst produced an unexpected number of pages"))
    end)
  )
end

--- Insert a separator paragraph after every block, so that one pandoc run
--- converts the whole document and the output can be cut back into blocks.
--- pandoc swallows a LaTeX abstract and \maketitle into metadata. Rename
--- them (in the copy pandoc reads, never in the buffer) so they stay in the
--- body; the filter turns them into page content.
---@param line string
local function keep_in_body(line)
  if line:find("\\ce", 1, true) then
    -- mhchem: pandoc drops \ce{...} altogether. Write the formula as upright
    -- math with its digits as subscripts, which is how it prints.
    line = line:gsub("\\ce%s*(%b{})", function(arg)
      local formula = arg:sub(2, -2):gsub("%->", "\\rightarrow "):gsub("([%a%)%]])(%d+)", "%1_{%2}")
      return "\\ensuremath{\\mathrm{" .. formula .. "}}"
    end)
  end
  if not line:find("abstract", 1, true) and not line:find("maketitle", 1, true) then
    return line
  end
  return (
    line
      :gsub("\\begin%s*{abstract}", "\\begin{typesetabstract}")
      :gsub("\\end%s*{abstract}", "\\end{typesetabstract}")
      :gsub("\\maketitle%f[%A]", "\\begin{typesetmaketitle}\\end{typesetmaketitle}")
  )
end

---@param lines string[]
---@param blocks typeset.Block[]
---@param latex? boolean
local function with_separators(lines, blocks, latex)
  if latex then
    lines = vim.tbl_map(keep_in_body, lines)
  end
  local out, at = {}, 0
  for _, b in ipairs(blocks) do
    for i = at, b.e do
      out[#out + 1] = lines[i + 1]
    end
    out[#out + 1] = ""
    out[#out + 1] = SEP
    out[#out + 1] = ""
    at = b.e + 1
  end
  for i = at, #lines - 1 do
    out[#out + 1] = lines[i + 1]
  end
  return table.concat(out, "\n") .. "\n"
end

---@param typ string
---@return string[]
local function split(typ)
  local segs, cur = {}, {}
  for line in (typ .. "\n"):gmatch("(.-)\n") do
    if vim.trim(line) == SEP then
      segs[#segs + 1] = table.concat(cur, "\n")
      cur = {}
    else
      cur[#cur + 1] = line
    end
  end
  segs[#segs + 1] = table.concat(cur, "\n")
  return segs
end

---@class typeset.Job
---@field lines string[]
---@field blocks typeset.Block[]
---@field format string pandoc input format
---@field dir string directory that relative image paths start from
---@field bufdir? string the edited file's own directory, when it differs
---@field graphicspath? string[] LaTeX \graphicspath entries
---@field style typeset.Style
---@field cfg table

--- Fill `img` on every block that could be typeset, then call back.
---@param job typeset.Job
---@param cb fun(ok: boolean, err?: string)
function M.run(job, cb)
  vim.fn.mkdir(cache, "p")
  local style, cfg = job.style, job.cfg
  vim.system(
    { cfg.pandoc, "-f", job.format, "-t", "typst", "--wrap=none", "--lua-filter", filter },
    {
      stdin = with_separators(job.lines, job.blocks, job.format:match("^latex") ~= nil),
      text = true,
      env = {
        TYPESET_DIR = job.dir,
        TYPESET_BUFDIR = job.bufdir or job.dir,
        TYPESET_GRAPHICSPATH = table.concat(job.graphicspath or {}, "\n"),
        TYPESET_IMAGE_WIDTH = cfg.image_width and ("%g"):format(math.max(0.05, math.min(cfg.image_width, 1)) * 100) or "",
      },
    },
    vim.schedule_wrap(function(res)
      if res.code ~= 0 then
        return cb(false, "pandoc: " .. vim.trim(res.stderr or ""))
      end
      local segs = split(res.stdout or "")
      if #segs ~= #job.blocks + 1 then
        -- e.g. an unclosed code fence swallowed the separators: keep the old view
        return cb(false, "the document did not split into its blocks (unclosed fence or environment?)")
      end
      local todo, queued = {}, {}
      for i, b in ipairs(job.blocks) do
        local seg = segs[i]:gsub("^%s*\n", ""):gsub("%s+$", "")
        if b.render and seg ~= "" then
          b.typ = seg
          -- a figure that was regenerated on disk must be typeset again
          local stamp = {}
          for file in seg:gmatch('image%("([^"]+)"') do
            local st = uv.fs_stat(file)
            stamp[#stamp + 1] = st and (st.mtime.sec .. ":" .. st.size) or "-"
          end
          b.key = vim.fn.sha256(style.sig .. "\n" .. seg .. "\n" .. table.concat(stamp, ",")):sub(1, 40)
          if not M.failed[b.key] and not queued[b.key] and not uv.fs_stat(png(b.key)) then
            queued[b.key] = true
            todo[#todo + 1] = { key = b.key, seg = seg }
          end
        end
      end
      local function finish()
        for _, b in ipairs(job.blocks) do
          if b.key and not M.failed[b.key] then
            local w, h = png_size(png(b.key))
            if w and h then
              b.img = {
                key = b.key,
                path = png(b.key),
                cols = math.min(style.cols, math.ceil(w / style.cw - 0.01)),
                rows = math.max(1, math.floor(h / style.ch + 0.5)),
              }
            end
          end
        end
        cb(true)
      end
      if #todo == 0 then
        return finish()
      end
      compile(todo, style, cfg, function(ok, err)
        if ok then
          return finish()
        end
        M.last_error = err
        if #todo == 1 then
          M.failed[todo[1].key] = err or "?"
          return finish()
        end
        -- one bad block must not hide the rest: compile them one by one
        local next_i, running, left = 1, 0, #todo
        local function pump()
          while running < 6 and next_i <= #todo do
            local it = todo[next_i]
            next_i, running = next_i + 1, running + 1
            compile({ it }, style, cfg, function(ok2, err2)
              if not ok2 then
                M.failed[it.key] = err2 or "?"
              end
              running, left = running - 1, left - 1
              if left == 0 then
                finish()
              else
                pump()
              end
            end)
          end
        end
        pump()
      end)
    end)
  )
end

--- The plain text of every block, for copying. Runs pandoc and waits for it.
---@param job {lines: string[], blocks: typeset.Block[], format: string, cfg: table}
---@return string[]? texts one per block, nil when pandoc failed
---@return string? err
function M.plain(job)
  local res = vim
    .system({
      job.cfg.pandoc,
      "-f",
      job.format,
      "-t",
      "plain",
      "--wrap=none",
      "--lua-filter",
      root .. "/filters/plain.lua",
    }, { stdin = with_separators(job.lines, job.blocks, job.format:match("^latex") ~= nil), text = true })
    :wait(8000)
  if res.code ~= 0 then
    return nil, vim.trim(res.stderr or "")
  end
  local segs = split(res.stdout or "")
  if #segs ~= #job.blocks + 1 then
    return nil, "the document did not split into its blocks"
  end
  for i, seg in ipairs(segs) do
    segs[i] = seg:gsub("^%s*\n", ""):gsub("%s+$", "")
  end
  segs[#segs] = nil
  return segs
end

--- Drop cached pages that have not been used for a while.
---@param days integer
function M.prune(days)
  local limit = os.time() - days * 86400
  local fd = uv.fs_scandir(cache)
  while fd do
    local name = uv.fs_scandir_next(fd)
    if not name then
      break
    end
    local st = uv.fs_stat(cache .. "/" .. name)
    if st and st.atime.sec < limit and st.mtime.sec < limit then
      vim.fn.delete(cache .. "/" .. name, "rf")
    end
  end
end

return M
