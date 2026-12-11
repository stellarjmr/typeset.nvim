-- Split a buffer into top-level blocks. Each block is a line range that is
-- either shown typeset (an image in place of the source) or left as text.
local M = {}

---@class typeset.Block
---@field s integer first line, 0-indexed
---@field e integer last line, inclusive
---@field kind string
---@field render boolean
---@field rich boolean has math, a table or a figure: worth a live preview while editing

local md_source = {
  fenced_code_block = true,
  indented_code_block = true,
  html_block = true,
  link_reference_definition = true,
  minus_metadata = true,
  plus_metadata = true,
}
local md_always = { atx_heading = true, setext_heading = true, pipe_table = true, thematic_break = true }

---@param lines string[]
---@param s integer
---@param e integer
local function text(lines, s, e)
  return table.concat(lines, "\n", s + 1, e + 1)
end

---@param buf integer
---@param lines string[]
---@param mode "full"|"hybrid"
---@return typeset.Block[]?
function M.markdown(buf, lines, mode)
  local ok, parser = pcall(vim.treesitter.get_parser, buf, "markdown")
  if not ok or not parser then
    return nil
  end
  local tree = parser:parse()[1]
  if not tree then
    return nil
  end
  local blocks = {} ---@type typeset.Block[]
  local function add(node)
    local sr, _, er, ec = node:range()
    if ec == 0 then
      er = er - 1
    end
    er = math.min(er, #lines - 1)
    while er >= sr and lines[er + 1]:match("^%s*$") do
      er = er - 1
    end
    local last = blocks[#blocks]
    if er < sr or (last and sr <= last.e) then
      return
    end
    local kind = node:type()
    local src = text(lines, sr, er)
    local rich = kind == "pipe_table" or src:find("%$") ~= nil or src:find("!%[") ~= nil
    local render = not md_source[kind] and (mode == "full" or md_always[kind] or rich)
    blocks[#blocks + 1] = { s = sr, e = er, kind = kind, render = render, rich = rich }
  end
  local function walk(node)
    for child in node:iter_children() do
      local t = child:type()
      if t == "section" or t == "list" then
        walk(child)
      elseif child:named() then
        add(child)
      end
    end
  end
  walk(tree:root())
  return blocks
end

local tex_heading = {
  part = true,
  chapter = true,
  section = true,
  subsection = true,
  subsubsection = true,
  paragraph = true,
  subparagraph = true,
}

---@param lines string[]
---@param mode "full"|"hybrid"
---@return typeset.Block[]
function M.latex(_, lines, mode)
  local first, last = 0, #lines - 1
  for i, l in ipairs(lines) do
    if l:find("\\begin{document}", 1, true) then
      first = i -- the line after \begin{document}
    elseif l:find("\\end{document}", 1, true) then
      last = i - 2
      break
    end
  end
  local blocks = {} ---@type typeset.Block[]
  local start, depth, display = nil, 0, false
  local function close(e)
    if not start then
      return
    end
    local src = text(lines, start, e)
    local code = src:gsub("%%[^\n]*", "")
    if code:find("%S") then
      local heading = tex_heading[code:match("^%s*\\(%a+)%*?%s*[%[{]") or ""] == true
      heading = heading or code:find("\\maketitle", 1, true) ~= nil
      local rich = code:find("%$") ~= nil
        or code:find("\\%[") ~= nil
        or code:find("\\%(") ~= nil
        or code:find("\\begin{", 1, true) ~= nil
        or code:find("\\includegraphics", 1, true) ~= nil
      local render = mode == "full" or heading or rich
      blocks[#blocks + 1] =
        { s = start, e = e, kind = heading and "heading" or "paragraph", render = render, rich = rich and not heading }
    end
    start = nil
  end
  for i = first, last do
    local l = lines[i + 1]
    local code = l:gsub("\\\\", ""):gsub("\\%%", ""):gsub("%%.*", "")
    local blank = l:match("^%s*$") ~= nil
    local cmd = code:match("^%s*\\(%a+)%*?%s*[%[{]")
    if blank and depth == 0 and not display then
      close(i - 1)
    else
      if cmd and tex_heading[cmd] and depth == 0 and not display then
        close(i - 1)
        start = i
        close(i)
      else
        start = start or i
        for _ in code:gmatch("\\begin%s*{") do
          depth = depth + 1
        end
        for _ in code:gmatch("\\end%s*{") do
          depth = math.max(0, depth - 1)
        end
        for _ in code:gmatch("\\%[") do
          display = true
        end
        for _ in code:gmatch("\\%]") do
          display = false
        end
      end
    end
  end
  close(last)
  return blocks
end

--- The entries of \graphicspath{{a/}{b/}} in LaTeX source, comments ignored.
---@param lines string[]
---@return string[]
function M.graphicspath(lines)
  local code = {}
  for i, l in ipairs(lines) do
    code[i] = l:gsub("\\%%", ""):gsub("%%.*", "")
  end
  local out = {}
  for body in table.concat(code, "\n"):gmatch("\\graphicspath%s*(%b{})") do
    for entry in body:sub(2, -2):gmatch("{%s*([^{}]-)%s*}") do
      if entry ~= "" then
        out[#out + 1] = entry
      end
    end
  end
  return out
end

--- Files the preamble pulls in with \input or \include (they may hold \graphicspath).
---@param lines string[]
---@param root string
---@return string[]
function M.preamble_inputs(lines, root)
  local out = {}
  for _, l in ipairs(lines) do
    if l:find("\\begin{document}", 1, true) then
      break
    end
    local code = l:gsub("\\%%", ""):gsub("%%.*", "")
    for name in code:gmatch("\\in[pc][ul][tu]d?e?%s*{([^{}]+)}") do
      local path = name:sub(1, 1) == "/" and name or (root .. "/" .. name)
      out[#out + 1] = path:match("%.%a+$") and path or (path .. ".tex")
    end
  end
  return out
end

return M
