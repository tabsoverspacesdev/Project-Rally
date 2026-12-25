-- mod/coop/addons.lua - players' own addons (TASK-259 step 2; design
-- docs/design/addons-and-versions.md R4 and R5; TASK-314 T3: CM4, CM5, CM8,
-- SEC4, SEC6, SEC8, SEC10).
--
-- An addon is a folder <save folder>/rally-addons/<folder>/ with addon.json
-- ({"id", "name", "version"}). The launcher's switches live in
-- rally-addons/enabled.json, a list of the consents it gave (SEC4):
--   [{"id": "<id>", "kind": "look"|"rules", "pin": "<64 hex>", "tested": "1"|"0"}]
-- (grammar E2, TASK-314 Log): exactly these four string members, pin in
-- lower case. An entry that breaks this, or two entries with one id, make
-- the whole file unreadable (every addon off). A folder with no entry stays
-- off. The game reads this file, never writes it.
-- The launcher reads the same folder by the same rules (TASK-259 Log,
-- S259L-1 rule set T, F, E, O, D): both files are UTF-8 with no "\", no BOM,
-- strings only and nothing after the value; two folders with
-- one id are both refused; every sort is byte order; a folder name is plain
-- ASCII (A-Z a-z 0-9 . _ -, 1-64); past 64 folders or 8192 entries in
-- rally-addons every addon is off (rules O4, C1).
-- The files decide the kind:
--   Look     every file is addon.json or a png/jpg/ogg/ttf/otf (the asset
--            types the game itself loads). Never compared.
--   Rules    any other file (addon.lua, an atlas .lua, a .csv ...). Compared
--            with the host's list through version_check's a field:
--            id@version#hash8, sorted by id, hash8 a CRC32 of the files.
--   Refused  a top-level mod/ (it would replace the co-op mod), a top-level
--            rally-addons* folder (it would shadow other addons), a top-level
--            main.lua or conf.lua folder, empty or not (it would answer the
--            game's own lookups of those names; all of these in any letter
--            case, as Windows ignores case), a top-level file other
--            than addon.json / addon.lua (main.lua, conf.lua, or a file that
--            would shadow the player's own save files), a path component
--            outside SEC8 (A-Z a-z 0-9 . _ -, no leading or trailing ".", no
--            Windows device name, 255 bytes at most), two paths equal but for
--            letter case, a file type the game's own exe doesn't hold
--            (SEC10, ALLOWED_EXT) or a file that starts with "MZ". Never
--            mounted.
-- The consent pin (CM4 PIN1, SEC4): SHA-256 over "PIN1\n" and, for each file
-- in byte order of its path, path, 0x00, size in decimal, 0x00, bytes, 0x0A;
-- a Look pin leaves the bytes out. An enabled addon whose kind or pin differs
-- from its entry is refused, so a Look addon that gains a .lua stays off
-- until the launcher asks again. All of it runs in mount_all before the
-- mount (SEC6: the game hashes exactly the set it mounts). The pin is not a
-- security boundary (SEC5): files are read again after hashing.
-- Load order: the game's love.load sets the save folder (setIdentity) and
-- mounts its own asset archives, appended. Right after the last of those
-- (KR_PATH_GAME_TARGET .. ".dat") every enabled addon is mounted at the root
-- ahead of the game's files, lowest id searched first. It can't be earlier:
-- before setIdentity the save folder is another one, and an addon mounted
-- before love.load's exists(KR_PATH_ALL_TARGET) check would make the game
-- skip its own archives. When love.load returns, each Rules addon's
-- addon.lua runs in id order inside pcall; one that errors is unmounted but
-- stays in the a field: a describes what is installed, not what ran (its
-- game Lua may already be loaded). The a field is capped at version_check's
-- MAX_A_LEN, lowest ids kept, so it always passes the handshake's shape check.
-- Callbacks (CM5): addon.lua may return a table t of update, keypressed,
-- mousepressed and game_init, called as the game calls a custom_script
-- (t:update(dt), t:keypressed(key, isrepeat), t:mousepressed(x, y, button,
-- istouch), t:game_init()), in id order inside pcall (update after the game's
-- love.update, the others before, game_init once per new level). An error
-- or a guard it re-wraps (mod/coop/guards.lua, CM8) turns that addon's
-- callbacks off for the session. In a co-op session the guards are compared
-- after each callback and twice per frame; game_hooks' watchdog takes over
-- when this love.update wrapper stops running (S314T3-2).
-- An autotest run uses addons only with --mp-addons-root (a per-side folder
-- next to rally-addons), so a player's own addons never change a test.
-- Info lines go to the peer, so folder names (the player picks them) are
-- logged at debug; ids, versions and kinds at info. The tested flag is local
-- display only and is never in the a field or any packet.

local M = {}

local bit = require("bit")
local ffi = require("ffi")
local log = require("mod.logger").get("ADDON")
local name_filter = require("mod.net.name_filter")

M.ROOT = "rally-addons"
M.ENABLED_FILE = "enabled.json"
M.MANIFEST = "addon.json"
M.ENTRY = "addon.lua"
M.MOUNT_POINT = "/"
M.ROOT_OVERRIDE_PATTERN = "^rally%-addons%-[a-z0-9]+$"   -- --mp-addons-root
M.MAX_ID = 32
M.MAX_NAME = 32
M.MAX_VERSION_PART = 4      -- digits per X.Y.Z part
M.MAX_JSON_BYTES = 65536    -- addon.json and enabled.json
M.MAX_FOLDERS = 64          -- folders in the root; more turns every addon off
M.MAX_RULES = 32            -- Rules addons in the a field
M.MAX_FILES = 4096          -- files per addon
M.MAX_ENTRIES = 8192        -- entries per addon; in the root, more turns all off
M.FOLDER_NAME_PATTERN = "^[A-Za-z0-9%._%-]+$"   -- rule O4, and SEC8 per component
M.MAX_FOLDER_NAME = 64
M.MAX_COMPONENT = 255       -- SEC8, bytes per path component
M.MAX_DEPTH = 16            -- folder depth per addon
M.MAX_HASH_BYTES = 192 * 1024 * 1024   -- per Rules addon (Rally's cap, the same)
M.MAX_SESSION_HASH_BYTES = 256 * 1024 * 1024   -- all Rules addons together
M.LOOK_EXT = { png = true, jpg = true, ogg = true, ttf = true, otf = true }
-- SEC10: the extensions in the vanilla 6.4.46 exe's own entries (lua png ogg
-- ttf otf csv c fbin vbin txt md, read 2026-12-17), plus jpg, which the
-- design names. addon.json is allowed by name.
M.ALLOWED_EXT = { lua = true, png = true, jpg = true, ogg = true, ttf = true, otf = true,
  csv = true, c = true, fbin = true, vbin = true, txt = true, md = true }
M.PROGRAM_MAGIC = "MZ"      -- SEC10: a Windows program's first bytes
M.DEVICE_NAMES = { CON = true, PRN = true, AUX = true, NUL = true }   -- + COM1-9 LPT1-9
M.TOP_FILES_OK = { ["addon.json"] = true, ["addon.lua"] = true }
-- S438a-1: top-level folder names refused, lowercased; a folder named
-- main.lua would answer getRealDirectory("main.lua") ahead of the exe.
M.TOP_FOLDERS_REFUSED = { ["main.lua"] = true, ["conf.lua"] = true }
M.KINDS = { look = true, rules = true }
M.ENTRY_KEYS = { "id", "kind", "pin", "tested" }
M.TESTED = { ["1"] = true, ["0"] = true }
M.PIN_HEADER = "PIN1\n"
M.PIN_HEX = 64
M.CALLBACKS = { "update", "keypressed", "mousepressed", "game_init" }
M.CRC_POLY = 0xEDB88320
M.CRC_HEX = 8

-- State (one load per process)
M.root = M.ROOT
M.off = false               -- true: no addons this session
M.list = {}                 -- every addon looked at, sorted by id
M.mounted = false           -- the mount step ran
M.ran = false               -- the addon.lua step ran
M._installed = false
M._level_store = nil        -- the level store game_init last ran for

--------------------------------------------------------------------------------
-- Helpers
--------------------------------------------------------------------------------

local function filesystem()
  local fs = love and love.filesystem
  if type(fs) ~= "table" then return nil end
  for _, name in ipairs({ "getRealDirectory", "getSaveDirectory", "getDirectoryItems",
      "isDirectory", "isFile", "read", "mount" }) do
    if type(fs[name]) ~= "function" then return nil end
  end
  return fs
end

-- true when path resolves to the save folder itself (not the exe, not the
-- game folder, not a mounted addon).
local function in_save(fs, save, path)
  local ok, dir = pcall(fs.getRealDirectory, path)
  return ok and dir ~= nil and dir == save
end

-- Milliseconds, for the pin timing line.
local function now_ms()
  local timer = love and love.timer
  if type(timer) == "table" and type(timer.getTime) == "function" then
    local ok, t = pcall(timer.getTime)
    if ok and type(t) == "number" then return t * 1000 end
  end
  return os.clock() * 1000
end

local JSON_WS = "^[ \t\r\n]*()"
local BOM = "\239\187\191"

-- Rule T5 string at pos: its bytes and the position after it, or nil.
local function strict_string(text, pos)
  if text:sub(pos, pos) ~= '"' then return nil end
  local close = text:find('"', pos + 1, true)
  if not close then return nil end
  local s = text:sub(pos + 1, close - 1)
  if s:find("[%z\1-\31]") then return nil end
  return s, close + 1
end

-- Rules T1-T6 object at pos: a table of string keys to strings and the
-- position after it, or nil.
local function strict_object(text, pos)
  if text:sub(pos, pos) ~= "{" then return nil end
  pos = text:match(JSON_WS, pos + 1)
  local out = {}
  if text:sub(pos, pos) == "}" then return out, pos + 1 end
  while true do
    local k, v
    k, pos = strict_string(text, pos)
    if not k then return nil end
    pos = text:match(JSON_WS, pos)
    if text:sub(pos, pos) ~= ":" then return nil end
    pos = text:match(JSON_WS, pos + 1)
    v, pos = strict_string(text, pos)
    if v == nil or out[k] ~= nil then return nil end
    out[k] = v
    pos = text:match(JSON_WS, pos)
    local c = text:sub(pos, pos)
    if c == "}" then return out, pos + 1 end
    if c ~= "," then return nil end
    pos = text:match(JSON_WS, pos + 1)
  end
end

-- Rules T1-T6: text -> a table of string keys to strings (want "object") or
-- a list of such tables (want "entries"), or nil when it is unreadable.
local function strict_json(text, want)
  if type(text) ~= "string" or #text > M.MAX_JSON_BYTES then return nil end
  if text:find("\\", 1, true) or text:sub(1, #BOM) == BOM
      or not name_filter.valid_utf8(text) then
    return nil
  end
  local pos = text:match(JSON_WS, 1)
  local out
  if want == "entries" then
    if text:sub(pos, pos) ~= "[" then return nil end
    pos = text:match(JSON_WS, pos + 1)
    out = {}
    if text:sub(pos, pos) == "]" then
      pos = pos + 1
    else
      while true do
        local obj
        obj, pos = strict_object(text, pos)
        if not obj then return nil end
        out[#out + 1] = obj
        pos = text:match(JSON_WS, pos)
        local c = text:sub(pos, pos)
        if c == "]" then
          pos = pos + 1
          break
        elseif c ~= "," then
          return nil
        end
        pos = text:match(JSON_WS, pos + 1)
      end
    end
  else
    out, pos = strict_object(text, pos)
    if not out then return nil end
  end
  if text:match(JSON_WS, pos) ~= #text + 1 then return nil end
  return out
end

local function read_json(fs, path, want)
  local ok, text = pcall(fs.read, path, M.MAX_JSON_BYTES + 1)
  if not ok then return nil end
  return strict_json(text, want)
end

local function valid_version(v)
  if type(v) ~= "string" then return false end
  local a, b, c = v:match("^(%d+)%.(%d+)%.(%d+)$")
  return a ~= nil and #a <= M.MAX_VERSION_PART and #b <= M.MAX_VERSION_PART
    and #c <= M.MAX_VERSION_PART
end

local function valid_id(id)
  return type(id) == "string" and #id >= 1 and #id <= M.MAX_ID
    and id:match("^[a-z0-9%-]+$") ~= nil
end

-- addon.json -> {id, name, version}, or nil. Rule F2 (TASK-563): the name
-- must come back unchanged from the shared name filter, so C0, DEL, C1,
-- bidi, invisible, variation-selector and tag code points, a run of three
-- combining marks, "[unknown]" or nothing but spaces refuse it (not strip).
local function manifest(t)
  if type(t) ~= "table" then return nil end
  local id, name, version = t.id, t.name, t.version
  if not valid_id(id) then return nil end
  if type(name) ~= "string" or #name < 1 or #name > M.MAX_NAME
      or name_filter.sanitize(name, nil, M.MAX_NAME) ~= name then
    return nil
  end
  if not valid_version(version) then return nil end
  return { id = id, name = name, version = version }
end

-- One enabled.json entry (SEC4, grammar E2): exactly id, kind, pin, tested.
local function valid_entry(e)
  local n = 0
  for _ in pairs(e) do n = n + 1 end
  for _, k in ipairs(M.ENTRY_KEYS) do
    if e[k] == nil then return false end
  end
  return n == #M.ENTRY_KEYS and valid_id(e.id) and M.KINDS[e.kind] == true
    and #e.pin == M.PIN_HEX and e.pin:match("^[0-9a-f]+$") ~= nil
    and M.TESTED[e.tested] == true
end

-- enabled.json -> id -> entry (empty when missing or bad)
local function enabled_entries(fs, save, root)
  local path = root .. "/" .. M.ENABLED_FILE
  local set = {}
  if not fs.isFile(path) or not in_save(fs, save, path) then return set end
  local list = read_json(fs, path, "entries")
  local ok = type(list) == "table"
  for _, e in ipairs(ok and list or {}) do
    if not valid_entry(e) or set[e.id] then
      ok = false
      break
    end
    set[e.id] = e
  end
  if not ok then
    log.info("ADDON %s unreadable: no addons on", M.ENABLED_FILE)
    return {}
  end
  return set
end

-- Every file under dir, as sorted paths relative to dir, then nil and the
-- top-level folder names (empty ones too); nil and why when a bound is hit
-- or a file isn't from the save folder.
local function list_files(fs, save, dir)
  local files, tops = {}, {}
  local entries = 0
  local stack = { { rel = "", depth = 0 } }
  while #stack > 0 do
    local top = stack[#stack]
    stack[#stack] = nil
    if top.depth > M.MAX_DEPTH then return nil, "folders too deep" end
    local full = top.rel == "" and dir or (dir .. "/" .. top.rel)
    local ok, items = pcall(fs.getDirectoryItems, full)
    if not ok or type(items) ~= "table" then return nil, "unreadable folder" end
    entries = entries + #items
    if entries > M.MAX_ENTRIES then return nil, "too many folder entries" end
    for _, item in ipairs(items) do
      local rel = top.rel == "" and item or (top.rel .. "/" .. item)
      local path = dir .. "/" .. rel
      if fs.isDirectory(path) then
        if top.rel == "" then tops[#tops + 1] = item end
        stack[#stack + 1] = { rel = rel, depth = top.depth + 1 }
      elseif fs.isFile(path) then
        if not in_save(fs, save, path) then return nil, "a file not from the save folder" end
        files[#files + 1] = rel
        if #files > M.MAX_FILES then return nil, "too many files" end
      end
    end
  end
  table.sort(files)   -- byte order (rule O3)
  return files, nil, tops
end

-- SEC8: true when a path component is one an addon can't use.
local function bad_component(c)
  if #c > M.MAX_COMPONENT or not c:match(M.FOLDER_NAME_PATTERN) then return true end
  if c:sub(1, 1) == "." or c:sub(-1) == "." then return true end
  local base = c:match("^[^.]*"):upper()
  return M.DEVICE_NAMES[base] == true or base:match("^COM[1-9]$") ~= nil
    or base:match("^LPT[1-9]$") ~= nil
end

-- "look" | "rules", or "refused" and why; tops = the top-level folder names
local function classify(files, tops)
  for _, top in ipairs(tops) do
    if M.TOP_FOLDERS_REFUSED[top:lower()] then
      return "refused", "a top-level main.lua or conf.lua folder"
    end
  end
  local rules, folded = false, {}
  for _, rel in ipairs(files) do
    local top, rest = rel:match("^([^/]+)/(.+)$")
    if not top then
      if not M.TOP_FILES_OK[rel] then
        return "refused", "a top-level file other than addon.json / addon.lua"
      end
    elseif top:lower() == "mod" then
      return "refused", "it changes the co-op mod"
    elseif top:lower():sub(1, #M.ROOT) == M.ROOT then
      return "refused", "it holds an addons folder"
    end
    for c in rel:gmatch("[^/]+") do
      if bad_component(c) then return "refused", "a file or folder name add-ons can't use" end
    end
    if folded[rel:lower()] then return "refused", "two files differ only in letter case" end
    folded[rel:lower()] = true
    if rel ~= M.MANIFEST then
      local ext = (rest or rel):match("%.([^./]+)$")
      ext = ext and ext:lower()
      if not (ext and M.ALLOWED_EXT[ext]) then
        return "refused", "a file type add-ons can't hold"
      end
      if not M.LOOK_EXT[ext] then rules = true end
    end
  end
  return rules and "rules" or "look"
end

local crc_table = nil

local function crc_update(crc, s)
  if not crc_table then
    crc_table = {}
    for i = 0, 255 do
      local c = i
      for _ = 1, 8 do
        if bit.band(c, 1) == 1 then
          c = bit.bxor(bit.rshift(c, 1), M.CRC_POLY)
        else
          c = bit.rshift(c, 1)
        end
      end
      crc_table[i] = c
    end
  end
  for i = 1, #s do
    crc = bit.bxor(crc_table[bit.band(bit.bxor(crc, s:byte(i)), 0xFF)], bit.rshift(crc, 8))
  end
  return crc
end

-- CRC32 of a string (tests: crc32("123456789") = cbf43926)
function M.crc32(s)
  return bit.tohex(bit.bnot(crc_update(bit.bnot(0), s)), M.CRC_HEX)
end

--------------------------------------------------------------------------------
-- SHA-256 (FIPS 180-4), for the PIN1 pin. LuaJIT bit ops are 32-bit signed;
-- tobit keeps each sum mod 2^32. Bytes are read through an FFI pointer into
-- the Lua string, which stays referenced while it is read.
--------------------------------------------------------------------------------

local band, bor, bxor, bnot = bit.band, bit.bor, bit.bxor, bit.bnot
local rshift, lshift, ror, tobit = bit.rshift, bit.lshift, bit.ror, bit.tobit
local U8P = ffi.typeof("const uint8_t *")
local SHA_BLOCK = 64

local SHA_K = {
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
  0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
  0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
  0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
  0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
  0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
}
for i = 1, #SHA_K do SHA_K[i] = tobit(SHA_K[i]) end
local SHA_H0 = { 0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
  0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19 }
local sha_w = {}

-- One 64-byte block at p[o .. o + 63] into the state h.
local function sha_block(h, p, o)
  local w = sha_w
  for i = 0, 15 do
    local j = o + i * 4
    w[i] = bor(lshift(p[j], 24), lshift(p[j + 1], 16), lshift(p[j + 2], 8), p[j + 3])
  end
  for i = 16, 63 do
    local w15, w2 = w[i - 15], w[i - 2]
    local s0 = bxor(ror(w15, 7), ror(w15, 18), rshift(w15, 3))
    local s1 = bxor(ror(w2, 17), ror(w2, 19), rshift(w2, 10))
    w[i] = tobit(w[i - 16] + s0 + w[i - 7] + s1)
  end
  local a, b, c, d, e, f, g, hh = h[1], h[2], h[3], h[4], h[5], h[6], h[7], h[8]
  for i = 0, 63 do
    local s1 = bxor(ror(e, 6), ror(e, 11), ror(e, 25))
    local ch = bxor(band(e, f), band(bnot(e), g))
    local t1 = hh + s1 + ch + SHA_K[i + 1] + w[i]
    local s0 = bxor(ror(a, 2), ror(a, 13), ror(a, 22))
    local maj = bxor(band(a, b), band(a, c), band(b, c))
    hh, g, f, e, d, c, b, a = g, f, e, tobit(d + t1), c, b, a, tobit(t1 + s0 + maj)
  end
  h[1], h[2], h[3], h[4] = tobit(h[1] + a), tobit(h[2] + b), tobit(h[3] + c), tobit(h[4] + d)
  h[5], h[6], h[7], h[8] = tobit(h[5] + e), tobit(h[6] + f), tobit(h[7] + g), tobit(h[8] + hh)
end

local function sha_update(st, s)
  local n = #s
  if n == 0 then return end
  st.len = st.len + n
  local pos = 0
  if #st.buf > 0 then
    local need = SHA_BLOCK - #st.buf
    if n < need then
      st.buf = st.buf .. s
      return
    end
    local blk = st.buf .. s:sub(1, need)
    sha_block(st.h, ffi.cast(U8P, blk), 0)
    pos = need
  end
  local p = ffi.cast(U8P, s)
  while n - pos >= SHA_BLOCK do
    sha_block(st.h, p, pos)
    pos = pos + SHA_BLOCK
  end
  st.buf = s:sub(pos + 1)
end

local function be32(x)
  return string.char(band(rshift(x, 24), 255), band(rshift(x, 16), 255),
    band(rshift(x, 8), 255), band(x, 255))
end

-- 64 lowercase hex digits; the state can't be used after this.
local function sha_final(st)
  local bits = st.len * 8
  local tail = st.buf .. "\128"
  tail = tail .. string.rep("\0", (SHA_BLOCK - 8 - #tail) % SHA_BLOCK)
    .. be32(math.floor(bits / 2 ^ 32)) .. be32(bits % 2 ^ 32)
  local p = ffi.cast(U8P, tail)
  for o = 0, #tail - 1, SHA_BLOCK do sha_block(st.h, p, o) end
  local out = {}
  for i = 1, 8 do out[i] = bit.tohex(st.h[i], 8) end
  return table.concat(out)
end

local function sha_new()
  local h = {}
  for i = 1, 8 do h[i] = tobit(SHA_H0[i]) end
  return { h = h, len = 0, buf = "" }
end

-- SHA-256 of a string as 64 lowercase hex digits.
function M.sha256(s)
  local st = sha_new()
  sha_update(st, s)
  return sha_final(st)
end

-- One pass over the files in path order (rule O3): the PIN1 SHA-256 (CM4;
-- a Look pin has names and sizes only, SEC4) and, for a Rules addon, hash8:
-- CRC32 over path, "\n", size, "\n", bytes. Each Rules size is checked
-- against the addon's cap and the session's budget (shared by every addon in
-- one scan: budget.left) before the file is read. A file that starts with
-- "MZ" refuses the addon (SEC10). Returns pin, hash8 (nil for Look) and the
-- bytes the files hold, or nil and why.
local function hash_files(fs, dir, files, rules, budget)
  if type(fs.getSize) ~= "function" then return nil, "unreadable file" end
  local crc = bit.bnot(0)
  local sha = sha_new()
  sha_update(sha, M.PIN_HEADER)
  local total = 0
  local magic = #M.PROGRAM_MAGIC
  for _, rel in ipairs(files) do
    local path = dir .. "/" .. rel
    local sok, size = pcall(fs.getSize, path)
    if not sok or type(size) ~= "number" then return nil, "unreadable file" end
    local bytes, head = "", ""
    if rules then
      if total + size > M.MAX_HASH_BYTES then return nil, "too big to check" end
      if size > budget.left then return nil, "the addons together are too big to check" end
      local ok, b = pcall(fs.read, path)
      if not ok or type(b) ~= "string" then return nil, "unreadable file" end
      bytes, head, size = b, b, #b
      budget.left = budget.left - size
      if total + size > M.MAX_HASH_BYTES or budget.left < 0 then
        return nil, "too big to check"
      end
    elseif size >= magic then
      local ok, h = pcall(fs.read, path, magic)
      if not ok or type(h) ~= "string" then return nil, "unreadable file" end
      head = h
    end
    total = total + size
    if head:sub(1, magic) == M.PROGRAM_MAGIC then return nil, "it holds a program file" end
    if rules then
      crc = crc_update(crc, rel .. "\n" .. size .. "\n")
      crc = crc_update(crc, bytes)
    end
    sha_update(sha, rel .. "\0" .. string.format("%d", size) .. "\0")
    sha_update(sha, bytes)
    sha_update(sha, "\n")
  end
  return sha_final(sha), rules and bit.tohex(bit.bnot(crc), M.CRC_HEX) or nil, total
end

--------------------------------------------------------------------------------
-- Scan
--------------------------------------------------------------------------------

-- One addon folder -> record, or nil (not an addon). Every check that can
-- refuse it runs here, before mount_all mounts anything (SEC6).
local function look_at(fs, save, root, folder, enabled, budget)
  local dir = root .. "/" .. folder
  local mpath = dir .. "/" .. M.MANIFEST
  if not fs.isFile(mpath) or not in_save(fs, save, mpath) then return nil end
  local info = manifest(read_json(fs, mpath, "object"))
  if not info then return nil end
  info.folder = folder
  info.dir = dir
  local consent = enabled[info.id]
  info.enabled = consent ~= nil
  if not info.enabled then return info end
  local files, why, tops = list_files(fs, save, dir)
  if not files then
    info.kind, info.why = "refused", why
    return info
  end
  info.kind, info.why = classify(files, tops)
  if info.kind == "refused" then return info end
  if info.kind ~= consent.kind then
    info.kind, info.why = "refused", "its kind changed since it was turned on"
    return info
  end
  info.has_entry = false
  for _, rel in ipairs(files) do
    if rel == M.ENTRY then info.has_entry = true end
  end
  local start = now_ms()
  local pin, hash, bytes = hash_files(fs, dir, files, info.kind == "rules", budget)
  if not pin then
    info.kind, info.why = "refused", hash
    return info
  end
  log.info("ADDON pin %s: %d files, %d bytes, %d ms", info.id, #files, bytes,
    math.floor(now_ms() - start + 0.5))
  if pin ~= consent.pin then
    info.kind, info.why = "refused", "its files changed since it was turned on"
    return info
  end
  info.pin, info.hash = pin, hash
  info.tested = consent.tested == "1"
  return info
end

-- Every addon folder under the root, sorted by id, the number of folders
-- and the number refused for their names. Past MAX_ENTRIES items or
-- MAX_FOLDERS folders no addon is looked at (rule C1: a truncated window
-- could hold a different twin on each side). A folder whose name isn't
-- plain ASCII is refused unread (rule O4: PhysFS 2.0 hands the game CESU-8
-- names, the launcher sees UTF-8). When two or more folders read as the
-- same id, the one record kept for it is refused, whatever enabled.json
-- says (rule D), and dups counts its folders. Sorts are plain byte order
-- (rule O1: LuaJIT compares strings bytewise, never by locale).
function M.scan(fs, root)
  local list = {}
  local save = fs.getSaveDirectory()
  if type(save) ~= "string" or save == "" then return list, 0 end
  if not fs.isDirectory(root) then return list, 0 end
  if not in_save(fs, save, root) then
    log.info("ADDON folder not in the save folder: no addons")
    return list, 0
  end
  local enabled = enabled_entries(fs, save, root)
  local ok, items = pcall(fs.getDirectoryItems, root)
  if not ok or type(items) ~= "table" then return list, 0 end
  if #items > M.MAX_ENTRIES then
    log.info("ADDON more than %d entries: every addon is off", M.MAX_ENTRIES)
    return list, 0, 0
  end
  table.sort(items)
  local folders = {}
  for _, item in ipairs(items) do
    if fs.isDirectory(root .. "/" .. item) then folders[#folders + 1] = item end
  end
  if #folders > M.MAX_FOLDERS then
    log.info("ADDON more than %d folders: every addon is off", M.MAX_FOLDERS)
    return list, #folders, 0
  end
  local by_id, bad_names = {}, 0
  local budget = { left = M.MAX_SESSION_HASH_BYTES }
  for _, folder in ipairs(folders) do
    local dir = root .. "/" .. folder
    if #folder > M.MAX_FOLDER_NAME or not folder:match(M.FOLDER_NAME_PATTERN) then
      bad_names = bad_names + 1
      log.info("ADDON refused a folder: its name isn't plain ASCII (name at debug)")
      log.debug("ADDON folder name refused: %s", folder)
    elseif in_save(fs, save, dir) then
      local info = look_at(fs, save, root, folder, enabled, budget)
      if not info then
        log.info("ADDON skipped a folder: not an addon (name at debug)")
        log.debug("ADDON not an addon: %s", folder)
      elseif by_id[info.id] then
        local first = by_id[info.id]
        first.dups = (first.dups or 1) + 1
        first.kind, first.why = "refused", "two folders share its id"
      else
        by_id[info.id] = info
        list[#list + 1] = info
      end
    end
  end
  table.sort(list, function(a, b) return a.id < b.id end)
  return list, #folders, bad_names
end

--------------------------------------------------------------------------------
-- Mount and run
--------------------------------------------------------------------------------

-- One Rules addon's part of the a field.
local function rules_entry(a)
  return a.id .. "@" .. a.version .. "#" .. a.hash
end

-- version_check's MAX_A_LEN; 0 (no Rules addon on) when it can't be read.
local function max_a_len()
  local ok, vc = pcall(require, "mod.net.version_check")
  if ok and type(vc) == "table" and type(vc.MAX_A_LEN) == "number" then
    return vc.MAX_A_LEN
  end
  return 0
end

-- Mount every enabled, not refused addon, highest id first: each mount goes
-- ahead of the last, so the lowest id is searched first (R5.5).
function M.mount_all()
  if M.mounted or M.off then return end
  M.mounted = true
  local fs = filesystem()
  if not fs then return end
  local ok, list, found, bad_names = pcall(M.scan, fs, M.root)
  if not ok then
    log.error("ADDON scan failed: %s", tostring(list))
    return
  end
  M.list = list
  local save = fs.getSaveDirectory()
  -- Both caps keep the lowest ids; once one entry doesn't fit, the rest are
  -- refused too, so a is always the lowest ids and never past MAX_A_LEN.
  local rules, length, full, max_a = 0, 0, false, max_a_len()
  for _, a in ipairs(list) do
    if a.enabled and a.kind == "rules" then
      rules = rules + 1
      local add = #rules_entry(a) + (length > 0 and 1 or 0)
      if rules > M.MAX_RULES then
        a.kind, a.why = "refused", "more than " .. M.MAX_RULES .. " Rules addons"
      elseif full or length + add > max_a then
        full = true
        a.kind, a.why = "refused", "the Rules list is too long"
      else
        length = length + add
      end
    end
  end
  local loaded, refused = 0, type(bad_names) == "number" and bad_names or 0
  for i = #list, 1, -1 do
    local a = list[i]
    if a.kind == "refused" and (a.enabled or a.dups) then
      refused = refused + (a.dups or 1)
      log.info("ADDON refused %s: %s", a.id, a.why)
    elseif a.enabled then
      if not in_save(fs, save, a.dir) then
        a.why = "its folder is shadowed"
        log.info("ADDON not mounted %s: %s", a.id, a.why)
      else
        local mok, mounted = pcall(fs.mount, a.dir, M.MOUNT_POINT, false)
        a.mounted = mok and mounted == true
        if a.mounted then
          loaded = loaded + 1
          log.info("ADDON on %s %s %s%s", a.id, a.version, a.kind,
            a.hash and (" #" .. a.hash) or "")
        else
          log.info("ADDON mount failed: %s", a.id)
        end
      end
    end
  end
  found = type(found) == "number" and found or 0
  log.info("ADDON scan: %d found, %d loaded, %d refused, %d skipped", found, loaded,
    refused, math.max(0, found - loaded - refused))
end

-- The CM5 callbacks in what addon.lua returned, or nil.
local function callbacks_of(t)
  if type(t) ~= "table" then return nil end
  local out, any = {}, false
  for _, name in ipairs(M.CALLBACKS) do
    local f = rawget(t, name)
    if type(f) == "function" then
      out[name] = f
      any = true
    end
  end
  return any and out or nil
end

-- Run each mounted Rules addon's addon.lua in id order. One that errors is
-- logged once and unmounted, and stays in the a field.
function M.run_all()
  if M.ran or M.off then return end
  M.ran = true
  local fs = filesystem()
  if not fs or type(fs.load) ~= "function" then return end
  local save = fs.getSaveDirectory()
  for _, a in ipairs(M.list) do
    if a.mounted and a.kind == "rules" and a.has_entry then
      local path = a.dir .. "/" .. M.ENTRY
      local ok, err
      if not in_save(fs, save, path) then
        ok, err = false, "addon.lua is shadowed"
      else
        local lok, chunk = pcall(fs.load, path)
        if lok and type(chunk) == "function" then
          ok, err = pcall(chunk, a.id)
          if ok then a.callbacks, a.callback_self = callbacks_of(err), err end
        else
          ok, err = false, chunk
        end
      end
      if not ok then
        a.failed = true
        log.info("ADDON failed: %s", a.id)
        log.debug("ADDON %s error: %s", a.id, tostring(err))
        if type(fs.unmount) == "function" then
          local uok, gone = pcall(fs.unmount, a.dir)
          if uok and gone == true then a.mounted = false end
        end
      end
    end
  end
end

-- version_check's a field: id@version#hash8 of the Rules addons that were
-- mounted (a failed addon.lua included), sorted by id, joined by ",". ""
-- when there are none. mount_all's cap keeps it within MAX_A_LEN.
function M.rules_string()
  local parts = {}
  for _, a in ipairs(M.list) do
    if (a.mounted or a.failed) and a.kind == "rules" then
      parts[#parts + 1] = rules_entry(a)
    end
  end
  return table.concat(parts, ",")
end

-- The ids in the a field, joined by ", " (the CM8 refusal names them).
function M.rules_ids()
  local ids = {}
  for _, a in ipairs(M.list) do
    if (a.mounted or a.failed) and a.kind == "rules" then ids[#ids + 1] = a.id end
  end
  return table.concat(ids, ", ")
end

--------------------------------------------------------------------------------
-- Callbacks (CM5) and the guard check (CM8)
--------------------------------------------------------------------------------

local function get_guards()
  local ok, guards = pcall(require, "mod.coop.guards")
  return ok and type(guards) == "table" and guards or nil
end

local function mp_on()
  local lockstep = package.loaded["mod.net.lockstep"]
  return type(lockstep) == "table" and lockstep.lobby_ready and true or false
end

-- One addon's callback, then the guards (co-op only): an error or a
-- re-wrapped guard turns its callbacks off for the session.
local function call_back(a, name, ...)
  local cb = a.callbacks and a.callbacks[name]
  if a.callbacks_off or type(cb) ~= "function" then return end
  local ok, err = pcall(cb, a.callback_self, ...)
  if not ok then
    a.callbacks_off = true
    log.info("ADDON failed: %s", a.id)
    log.debug("ADDON %s %s error: %s", a.id, name, tostring(err))
  end
  local guards = get_guards()
  if guards and guards.check(a.id, mp_on()) then a.callbacks_off = true end
end

-- Every addon's callback called name, in id order.
function M.call_all(name, ...)
  for _, a in ipairs(M.list) do
    if a.callbacks then call_back(a, name, ...) end
  end
end

-- Who changed a guard between callbacks: the save-folder custom_script when
-- there is one (the game calls its update itself), else unknown.
local function frame_source()
  return rawget(_G, "custom_script") ~= nil and "custom_script" or "unknown"
end

-- Before the game's love.update: the guards, then each addon's game_init
-- once per new level (game:init has run, all/game.lua:162 and :275), then
-- the level's guard check. from_wrapper: called by the love.update wrapper
-- (game_hooks' watchdog calls it without, when that wrapper stopped).
function M.before_frame(from_wrapper)
  local guards = get_guards()
  if guards and from_wrapper then guards.frame_tick() end
  if guards then guards.check(frame_source(), mp_on()) end
  local store = guards and guards.level_store() or nil
  if store ~= M._level_store then
    M._level_store = store
    if store then M.call_all("game_init") end
  end
  if guards then guards.level_frame(store, mp_on(), M.rules_ids) end
end

-- After the game's love.update (which ran custom_script:update): the guards,
-- then each addon's update.
function M.after_frame(dt)
  local guards = get_guards()
  if guards then guards.check(frame_source(), mp_on()) end
  M.call_all("update", dt)
end

local function frame_step(fn, ...)
  local ok, err = pcall(fn, ...)
  if not ok and not M._frame_error_logged then
    M._frame_error_logged = true
    log.error("ADDON frame step failed: %s", tostring(err))
  end
end

-- love.update, love.keypressed and love.mousepressed, wrapped once. They
-- run with addons off too: the guards still need their per-frame check.
local function install_frame_hooks()
  if type(love) ~= "table" then return end
  if type(love.update) == "function" and not love._mp_addons_update then
    love._mp_addons_update = love.update
    love.update = function(dt)
      frame_step(M.before_frame, true)
      local r = love._mp_addons_update(dt)
      frame_step(M.after_frame, dt)
      return r
    end
  end
  if type(love.keypressed) == "function" and not love._mp_addons_keypressed then
    love._mp_addons_keypressed = love.keypressed
    love.keypressed = function(key, scancode, isrepeat)
      frame_step(M.call_all, "keypressed", key, isrepeat)
      return love._mp_addons_keypressed(key, scancode, isrepeat)
    end
  end
  if type(love.mousepressed) == "function" and not love._mp_addons_mousepressed then
    love._mp_addons_mousepressed = love.mousepressed
    love.mousepressed = function(x, y, button, istouch)
      frame_step(M.call_all, "mousepressed", x, y, button, istouch)
      return love._mp_addons_mousepressed(x, y, button, istouch)
    end
  end
end

--------------------------------------------------------------------------------
-- Install (mod/init.lua, before love.load)
--------------------------------------------------------------------------------

-- opts.autotest: an autotest run; opts.root: its --mp-addons-root, or nil.
function M.install(opts)
  if M._installed then return end
  M._installed = true
  install_frame_hooks()
  opts = opts or {}
  if opts.autotest then
    if type(opts.root) == "string" and opts.root:match(M.ROOT_OVERRIDE_PATTERN) then
      M.root = opts.root
      log.info("ADDON test folder %s", M.root)
    else
      M.off = true
      log.info("ADDON off: autotest run without --mp-addons-root")
      return
    end
  end
  local fs = love and love.filesystem
  if type(fs) ~= "table" or type(fs.mount) ~= "function" then
    M.off = true
    return
  end
  if not fs._mp_original_mount then
    fs._mp_original_mount = fs.mount
    fs.mount = function(archive, mountpoint, append)
      local result = fs._mp_original_mount(archive, mountpoint, append)
      local target = rawget(_G, "KR_PATH_GAME_TARGET")
      if not M.mounted and type(target) == "string" and archive == target .. ".dat" then
        local ok, err = pcall(M.mount_all)
        if not ok then log.error("ADDON mount step failed: %s", tostring(err)) end
      end
      return result
    end
  end
  if type(love.load) == "function" and not love._mp_original_load then
    love._mp_original_load = love.load
    love.load = function(...)
      love._mp_original_load(...)
      if not M.mounted then
        log.info("ADDON mounted after love.load: files the game already loaded stay its own")
      end
      local ok, err = pcall(function()
        M.mount_all()
        M.run_all()
      end)
      if not ok then log.error("ADDON run step failed: %s", tostring(err)) end
    end
  end
end

return M
