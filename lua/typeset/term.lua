-- Terminal side: cell size in pixels, kitty graphics transmission and the
-- unicode placeholder grid that lets an image live inside buffer text.
local M = {}

local PLACEHOLDER = vim.fn.nr2char(0x10EEEE)
-- row/column diacritics from the kitty graphics protocol specification
local diacritics = vim.split("0305,030D,030E,0310,0312,033D,033E,033F,0346,034A,034B,034C,0350,0351,0352,0357,035B,0363,0364,0365,0366,0367,0368,0369,036A,036B,036C,036D,036E,036F,0483,0484,0485,0486,0487,0592,0593,0594,0595,0597,0598,0599,059C,059D,059E,059F,05A0,05A1,05A8,05A9,05AB,05AC,05AF,05C4,0610,0611,0612,0613,0614,0615,0616,0617,0657,0658,0659,065A,065B,065D,065E,06D6,06D7,06D8,06D9,06DA,06DB,06DC,06DF,06E0,06E1,06E2,06E4,06E7,06E8,06EB,06EC,0730,0732,0733,0735,0736,073A,073D,073F,0740,0741,0743,0745,0747,0749,074A,07EB,07EC,07ED,07EE,07EF,07F0,07F1,07F3,0816,0817,0818,0819,081B,081C,081D,081E,081F,0820,0821,0822,0823,0825,0826,0827,0829,082A,082B,082C,082D,0951,0953,0954,0F82,0F83,0F86,0F87,135D,135E,135F,17DD,193A,1A17,1A75,1A76,1A77,1A78,1A79,1A7A,1A7B,1A7C,1B6B,1B6D,1B6E,1B6F,1B70,1B71,1B72,1B73,1CD0,1CD1,1CD2,1CDA,1CDB,1CE0,1DC0,1DC1,1DC3,1DC4,1DC5,1DC6,1DC7,1DC8,1DC9,1DCB,1DCC,1DD1,1DD2,1DD3,1DD4,1DD5,1DD6,1DD7,1DD8,1DD9,1DDA,1DDB,1DDC,1DDD,1DDE,1DDF,1DE0,1DE1,1DE2,1DE3,1DE4,1DE5,1DE6,1DFE,20D0,20D1,20D4,20D5,20D6,20D7,20DB,20DC,20E1,20E7,20E9,20F0,2CEF,2CF0,2CF1,2DE0,2DE1,2DE2,2DE3,2DE4,2DE5,2DE6,2DE7,2DE8,2DE9,2DEA,2DEB,2DEC,2DED,2DEE,2DEF,2DF0,2DF1,2DF2,2DF3,2DF4,2DF5,2DF6,2DF7,2DF8,2DF9,2DFA,2DFB,2DFC,2DFD,2DFE,2DFF,A66F,A67C,A67D,A6F0,A6F1,A8E0,A8E1,A8E2,A8E3,A8E4,A8E5,A8E6,A8E7,A8E8,A8E9,A8EA,A8EB,A8EC,A8ED,A8EE,A8EF,A8F0,A8F1,AAB0,AAB2,AAB3,AAB7,AAB8,AABE,AABF,AAC1,FE20,FE21,FE22,FE23,FE24,FE25,FE26,10A0F,10A38,1D185,1D186,1D187,1D188,1D189,1D1AA,1D1AB,1D1AC,1D1AD,1D242,1D243,1D244", ",")
local marks = setmetatable({}, {
  __index = function(t, k)
    t[k] = vim.fn.nr2char(tonumber(diacritics[k], 16))
    return t[k]
  end,
})
M.max_cells = #diacritics

local in_tmux = vim.env.TMUX ~= nil
local passthrough_set = false

---@param data string
local function write(data)
  if in_tmux then
    if not passthrough_set then
      passthrough_set = true
      pcall(vim.fn.system, { "tmux", "set", "-p", "allow-passthrough", "all" })
    end
    data = "\027Ptmux;" .. data:gsub("\027", "\027\027") .. "\027\\"
  end
  if vim.api.nvim_ui_send then
    vim.api.nvim_ui_send(data)
  else
    io.stdout:write(data)
  end
end

---@param keys string
---@param payload? string
local function gfx(keys, payload)
  write("\027_Gq=2," .. keys .. (payload and (";" .. payload) or "") .. "\027\\")
end

--- Can this terminal show the page? It needs the kitty graphics protocol with
--- Unicode placeholders, and images are passed by file path, so not over SSH.
---@return boolean
function M.supported()
  local env = vim.env
  if #vim.api.nvim_list_uis() == 0 or env.SSH_CONNECTION or env.SSH_CLIENT then
    return false
  end
  local name = (env.TERM or ""):lower()
  return env.TERM_PROGRAM == "ghostty"
    or env.GHOSTTY_RESOURCES_DIR ~= nil
    or env.KITTY_WINDOW_ID ~= nil
    or name:find("kitty", 1, true) ~= nil
    or name:find("ghostty", 1, true) ~= nil
end

local cell ---@type {w: number, h: number, detected: boolean}?
local exact ---@type {w: number, h: number, detected: boolean}? the terminal's own answer

--- Ask the terminal for its cell size (CSI 16 t). The window size from ioctl
--- includes padding, so it is only a first estimate.
---@param changed fun() called when the answer differs from the estimate
function M.query(changed)
  local group = vim.api.nvim_create_augroup("typeset.cell", { clear = true })
  vim.api.nvim_create_autocmd("TermResponse", {
    group = group,
    callback = function(ev)
      local seq = type(ev.data) == "table" and ev.data.sequence or ev.data
      local h, w = tostring(seq or ""):match("%[6;(%d+);(%d+)t")
      if not h then
        return
      end
      local before = exact or cell
      exact = { w = tonumber(w), h = tonumber(h), detected = true }
      if not before or before.w ~= exact.w or before.h ~= exact.h then
        vim.schedule(changed)
      end
    end,
  })
  local data = "\027[16t"
  if vim.api.nvim_ui_send then
    vim.api.nvim_ui_send(data)
  else
    io.stdout:write(data)
  end
end

--- Size of one terminal cell in pixels.
---@param override? {w: number, h: number}
---@return {w: number, h: number, detected: boolean}
function M.cell(override)
  if override then
    return { w = override.w, h = override.h, detected = true }
  end
  if exact then
    return exact
  end
  if cell then
    return cell
  end
  cell = { w = 9, h = 18, detected = false }
  pcall(function()
    local ffi = require("ffi")
    pcall(ffi.cdef, [[
      typedef struct { unsigned short row, col, xpixel, ypixel; } typeset_winsize;
      int ioctl(int, unsigned long, ...);
      int open(const char *, int, ...);
      int close(int);
    ]])
    local TIOCGWINSZ = vim.fn.has("mac") == 1 and 0x40087468 or 0x5413
    local sz = ffi.new("typeset_winsize")
    local function try(fd)
      if ffi.C.ioctl(fd, TIOCGWINSZ, sz) == 0 and sz.col > 0 and sz.row > 0 and sz.xpixel > 0 and sz.ypixel > 0 then
        -- padding only ever adds pixels, so round down
        cell = { w = math.floor(sz.xpixel / sz.col), h = math.floor(sz.ypixel / sz.row), detected = true }
        return true
      end
    end
    if try(1) or try(0) then
      return
    end
    local fd = ffi.C.open("/dev/tty", 0)
    if fd >= 0 then
      try(fd)
      ffi.C.close(fd)
    end
  end)
  return cell
end

function M.reset_cell()
  cell = nil
end

local next_id = 4000 -- stay clear of the ids other image plugins start from
local sent = {} ---@type table<integer, integer> image id -> decoded size in bytes
local total = 0

--- Bytes of decoded image data the terminal currently holds for us.
---@return integer
function M.total()
  return total
end

---@return integer
function M.new_id()
  next_id = next_id + 1
  return next_id
end

--- Send a PNG file to the terminal and create its virtual placement.
---@param id integer
---@param path string
---@param cols integer
---@param rows integer
function M.send(id, path, cols, rows)
  if sent[id] then
    return
  end
  local c = M.cell()
  sent[id] = math.floor(cols * c.w * rows * c.h * 4)
  total = total + sent[id]
  gfx(("a=t,t=f,f=100,i=%d"):format(id), vim.base64.encode(path))
  gfx(("a=p,U=1,i=%d,p=1,C=1,c=%d,r=%d"):format(id, cols, rows))
end

---@param id integer
function M.free(id)
  if sent[id] then
    total = total - sent[id]
    sent[id] = nil
    gfx(("a=d,d=I,i=%d"):format(id))
  end
end

function M.free_all()
  for id in pairs(sent) do
    M.free(id)
  end
end

--- Highlight group whose foreground encodes the image id.
---@param id integer
---@param bg? string|integer
---@return string
function M.hl(id, bg)
  local name = "TypesetImg" .. id .. (bg and ("_" .. tostring(bg):gsub("%W", "")) or "")
  vim.api.nvim_set_hl(0, name, { fg = id, sp = 1, bg = bg, nocombine = true })
  return name
end

--- One string of placeholder cells per image row.
---@param cols integer
---@param rows integer
---@return string[]
function M.grid(cols, rows)
  cols = math.min(cols, M.max_cells)
  rows = math.min(rows, M.max_cells)
  local out = {}
  for r = 1, rows do
    local line = {}
    for c = 1, cols do
      line[#line + 1] = PLACEHOLDER .. marks[r] .. marks[c]
    end
    out[r] = table.concat(line)
  end
  return out
end

return M
