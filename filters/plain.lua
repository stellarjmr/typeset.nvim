-- pandoc Lua filter for copying: turn a block into plain text, the way it
-- reads on the page rather than the way it is written in the source.
local symbols = {
  alpha = "α", beta = "β", gamma = "γ", delta = "δ", epsilon = "ϵ", varepsilon = "ε", zeta = "ζ", eta = "η",
  theta = "θ", vartheta = "ϑ", iota = "ι", kappa = "κ", lambda = "λ", mu = "μ", nu = "ν", xi = "ξ", pi = "π",
  rho = "ρ", sigma = "σ", tau = "τ", upsilon = "υ", phi = "ϕ", varphi = "φ", chi = "χ", psi = "ψ", omega = "ω",
  Gamma = "Γ", Delta = "Δ", Theta = "Θ", Lambda = "Λ", Xi = "Ξ", Pi = "Π", Sigma = "Σ", Phi = "Φ", Psi = "Ψ",
  Omega = "Ω", infty = "∞", partial = "∂", nabla = "∇", cdot = "·", cdotp = "·", times = "×", div = "÷",
  pm = "±", mp = "∓", leq = "≤", le = "≤", geq = "≥", ge = "≥", neq = "≠", ne = "≠", approx = "≈", sim = "∼",
  simeq = "≃", equiv = "≡", propto = "∝", ll = "≪", gg = "≫", to = "→", rightarrow = "→", leftarrow = "←",
  leftrightarrow = "↔", Rightarrow = "⇒", Leftarrow = "⇐", Leftrightarrow = "⇔", mapsto = "↦", sum = "∑",
  prod = "∏", int = "∫", oint = "∮", angle = "∠", circ = "∘", ell = "ℓ", hbar = "ℏ", langle = "⟨",
  rangle = "⟩", ldots = "…", cdots = "⋯", dots = "…", ["in"] = "∈", notin = "∉", subset = "⊂", supset = "⊃",
  cup = "∪", cap = "∩", forall = "∀", exists = "∃", ast = "∗", star = "⋆", AA = "Å", deg = "°", degree = "°",
  prime = "′", dagger = "†", otimes = "⊗", oplus = "⊕", perp = "⊥", parallel = "∥", emptyset = "∅",
  lbrace = "{", rbrace = "}", lvert = "|", rvert = "|", vert = "|", mid = "|", quad = " ", qquad = "  ",
}
-- commands whose argument is kept as it is
local wrappers = {
  "text", "textrm", "textit", "textbf", "mathrm", "mathbf", "mathit", "mathsf", "mathcal", "mathbb", "boldsymbol",
  "bm", "operatorname", "mbox", "hat", "bar", "vec", "tilde", "overline", "underline", "ensuremath",
}
local super = { ["0"] = "⁰", ["1"] = "¹", ["2"] = "²", ["3"] = "³", ["4"] = "⁴", ["5"] = "⁵", ["6"] = "⁶", ["7"] = "⁷", ["8"] = "⁸", ["9"] = "⁹", ["+"] = "⁺", ["-"] = "⁻", ["−"] = "⁻" }
local sub = { ["0"] = "₀", ["1"] = "₁", ["2"] = "₂", ["3"] = "₃", ["4"] = "₄", ["5"] = "₅", ["6"] = "₆", ["7"] = "₇", ["8"] = "₈", ["9"] = "₉", ["+"] = "₊", ["-"] = "₋", ["−"] = "₋" }

local function simple(s)
  s = s:gsub("^%s+", ""):gsub("%s+$", "")
  return s:match("^[%w.]+$") ~= nil or s:match("^\\%a+$") ~= nil or #s <= 2
end

--- A superscript or subscript: Unicode for digits and signs, otherwise ^x, _min, ^(a+b).
local function script(mark, map, body)
  body = body:gsub("^%s+", ""):gsub("%s+$", "")
  if body == "" then
    return ""
  end
  if body:match("^[%d+%-]+$") then
    return (body:gsub(".", map))
  end
  if body:match("^%a+$") or #body == 1 or body:match("^[\194-\244][\128-\191]*$") then
    return mark .. body
  end
  return mark .. "(" .. body .. ")"
end

local function math_text(tex)
  local s = " " .. tex .. " "
  s = s:gsub("\\label%s*%b{}", ""):gsub("\\nonumber", ""):gsub("\\notag", "")
  s = s:gsub("\\begin%s*%b{}", " "):gsub("\\end%s*%b{}", " ")
  s = s:gsub("\\left%s*%.", ""):gsub("\\right%s*%.", "")
  s = s:gsub("\\left", ""):gsub("\\right", ""):gsub("\\[bB]igg?[lrm]?", "")
  s = s:gsub("\\\\%s*%b[]", "\n"):gsub("\\\\", "\n"):gsub("&", " ")
  s = s:gsub("\\[,;:!]", " "):gsub("\\ ", " "):gsub("~", " ")
  for _ = 1, 8 do -- nested: innermost first
    local before = s
    for _, name in ipairs(wrappers) do
      s = s:gsub("\\" .. name .. "%s*(%b{})", "%1")
    end
    s = s:gsub("\\[dt]?frac%s*(%b{})%s*(%b{})", function(a, b)
      a, b = a:sub(2, -2), b:sub(2, -2)
      return " " .. (simple(a) and a or "(" .. a .. ")") .. "/" .. (simple(b) and b or "(" .. b .. ")") .. " "
    end)
    s = s:gsub("\\sqrt%s*(%b{})", function(a)
      a = a:sub(2, -2)
      return "√" .. (simple(a) and a or "(" .. a .. ")")
    end)
    if s == before then
      break
    end
  end
  s = s:gsub("\\(%a+)", function(name)
    return symbols[name] or name
  end)
  s = s:gsub("\\(.)", "%1")
  for _ = 1, 6 do
    local before = s
    s = s:gsub("%^%s*(%b{})", function(a)
      return script("^", super, a:sub(2, -2))
    end)
    s = s:gsub("_%s*(%b{})", function(a)
      return script("_", sub, a:sub(2, -2))
    end)
    if s == before then
      break
    end
  end
  s = s:gsub("%^([%d+%-])", super):gsub("_([%d+%-])", sub)
  s = s:gsub("[{}]", ""):gsub("%-", "−")
  s = s:gsub("[ \t]+", " "):gsub(" *\n *", "\n"):gsub("^%s+", ""):gsub("%s+$", "")
  s = s:gsub("%( ", "("):gsub(" %)", ")"):gsub("%[ ", "["):gsub(" %]", "]")
  return s
end

function Math(el)
  local text = math_text(el.text)
  if el.mathtype == "DisplayMath" then
    local out = pandoc.Inlines({})
    local lines = {}
    for l in (text .. "\n"):gmatch("(.-)\n") do
      lines[#lines + 1] = l
    end
    for i, line in ipairs(lines) do
      if i > 1 then
        out:insert(pandoc.LineBreak())
      end
      out:insert(pandoc.Str(line))
    end
    return out
  end
  return pandoc.Str((text:gsub("\n", " ")))
end

local function unwrap(el)
  return el.content
end
Strong, Emph, Underline, Strikeout, SmallCaps = unwrap, unwrap, unwrap, unwrap, unwrap

function Cite(el)
  local ids = {}
  for _, c in ipairs(el.citations) do
    ids[#ids + 1] = c.id
  end
  return pandoc.Str("[" .. table.concat(ids, ", ") .. "]")
end

function Link(el)
  return el.content
end

function Image(el)
  return el.caption
end

function RawInline()
  return {}
end

function RawBlock()
  return {}
end
