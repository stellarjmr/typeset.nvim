-- pandoc Lua filter: make every block compile on its own page.
--  * image paths become absolute (typst runs with --root /), missing or
--    unsupported images become a visible note instead of a compile error
--  * cross references and citations become plain text, because the label or
--    bibliography they point at is not on the same page
local dir = os.getenv("TYPESET_DIR") or "."
local home = os.getenv("HOME") or ""
local supported = { png = true, jpg = true, jpeg = true, gif = true, svg = true, webp = true, pdf = true }

local function exists(p)
  local f = io.open(p, "rb")
  if f then
    f:close()
    return true
  end
  return false
end

local function note(text)
  return pandoc.Emph({ pandoc.Str("[" .. text .. "]") })
end

-- Where a relative image path may start from: the document's directory (for
-- LaTeX the main file's), then the edited file's own directory, each also
-- combined with every \graphicspath entry.
local bases = {}
do
  local roots, seen = { dir }, { [dir] = true }
  local bufdir = os.getenv("TYPESET_BUFDIR")
  if bufdir and bufdir ~= "" and not seen[bufdir] then
    roots[#roots + 1] = bufdir
  end
  local extra = {}
  for entry in (os.getenv("TYPESET_GRAPHICSPATH") or ""):gmatch("[^\n]+") do
    extra[#extra + 1] = entry
  end
  for _, root in ipairs(roots) do
    bases[#bases + 1] = root .. "/"
    for _, entry in ipairs(extra) do
      if entry:sub(1, 2) == "~/" then
        entry = home .. entry:sub(2)
      end
      local base = entry:sub(1, 1) == "/" and entry or (root .. "/" .. entry)
      bases[#bases + 1] = base:sub(-1) == "/" and base or (base .. "/")
    end
  end
end

-- LaTeX lets \includegraphics drop the extension
local function with_extension(path)
  if exists(path) then
    return path
  end
  for _, ext in ipairs({ "pdf", "png", "jpg", "jpeg", "svg" }) do
    if exists(path .. "." .. ext) then
      return path .. "." .. ext
    end
  end
end

function Image(el)
  local src = el.src:gsub("%%20", " ")
  if src:match("^%a[%w+.-]*://") or src:match("^data:") then
    return note("remote image: " .. el.src)
  end
  local found
  if src:sub(1, 2) == "~/" then
    found = with_extension(home .. src:sub(2))
  elseif src:sub(1, 1) == "/" then
    found = with_extension(src)
  else
    for _, base in ipairs(bases) do
      found = with_extension(base .. src)
      if found then
        break
      end
    end
  end
  if not found then
    return note("image not found: " .. el.src)
  end
  local ext = (found:match("%.(%w+)$") or ""):lower()
  if not supported[ext] then
    return note("image format not shown: " .. el.src)
  end
  el.src = found
  return el
end

-- A figure that stands on its own gets one fixed share of the page width,
-- whatever size its source asks for, so all figures look alike. A figure with
-- several images (subfigures) keeps its own relative widths.
local figure_width = tonumber(os.getenv("TYPESET_IMAGE_WIDTH") or "")

local function resize(img)
  img.attributes.width = ("%g%%"):format(figure_width)
  img.attributes.height = nil
  return img
end

function Figure(fig)
  if not figure_width then
    return nil
  end
  local count = 0
  fig:walk({
    Image = function()
      count = count + 1
    end,
  })
  if count == 1 then
    return fig:walk({ Image = resize })
  end
end

function Para(para)
  if figure_width and #para.content == 1 and para.content[1].t == "Image" then
    para.content[1] = resize(para.content[1])
    return { pandoc.RawBlock("typst", "#align(center)["), para, pandoc.RawBlock("typst", "]") }
  end
end

-- pandoc moves a LaTeX abstract and the title data into the document's
-- metadata, which would leave those blocks untypeset. The plugin renames the
-- abstract environment and \maketitle before pandoc reads them (see
-- render.lua), so they arrive here as Divs and can be put on the page.
function Div(div)
  if div.classes:includes("typesetabstract") then
    local cjk = pandoc.utils.stringify(div):find("[\228-\233][\128-\191][\128-\191]")
    local out = {
      pandoc.RawBlock("typst", ("#align(center)[#strong[%s]]"):format(cjk and "摘要" or "Abstract")),
      pandoc.RawBlock("typst", "#pad(x: 5%)["),
    }
    for _, block in ipairs(div.content) do
      out[#out + 1] = block
    end
    out[#out + 1] = pandoc.RawBlock("typst", "]")
    return out
  end
end

local function inlines(value)
  local kind = pandoc.utils.type(value)
  if kind == "Inlines" then
    return value
  elseif kind == "Blocks" then
    return pandoc.utils.blocks_to_inlines(value)
  elseif value ~= nil then
    return pandoc.Inlines({ pandoc.Str(pandoc.utils.stringify(value)) })
  end
end

function Pandoc(doc)
  local function title_block()
    local out = {}
    local title = inlines(doc.meta.title)
    if title and #title > 0 then
      out[#out + 1] = pandoc.RawBlock("typst", "#align(center)[")
      out[#out + 1] = pandoc.Header(1, title)
    end
    local authors = doc.meta.author
    if authors ~= nil then
      local names = pandoc.Inlines({})
      local list = pandoc.utils.type(authors) == "List" and authors or { authors }
      for i, author in ipairs(list) do
        if i > 1 then
          names:extend({ pandoc.Str(","), pandoc.Space() })
        end
        names:extend(inlines(author) or {})
      end
      if #names > 0 then
        if #out == 0 then
          out[#out + 1] = pandoc.RawBlock("typst", "#align(center)[")
        end
        out[#out + 1] = pandoc.Plain(names)
      end
    end
    if #out > 0 then
      out[#out + 1] = pandoc.RawBlock("typst", "]")
    end
    return out
  end
  doc.blocks = doc.blocks:walk({
    Div = function(div)
      if div.classes:includes("typesetmaketitle") then
        return title_block()
      end
    end,
  })
  return doc
end

function Link(el)
  if el.target:sub(1, 1) == "#" then
    return el.content
  end
end

function Cite(el)
  local ids = {}
  for _, c in ipairs(el.citations) do
    ids[#ids + 1] = c.id
  end
  return pandoc.Str("[" .. table.concat(ids, ", ") .. "]")
end
