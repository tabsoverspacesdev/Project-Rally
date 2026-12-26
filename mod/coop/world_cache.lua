-- The mod's read of the launcher's world fill cache (world.json v 3 / v 4).
-- The cache is untrusted input: every check below is a security boundary.
--
-- Where: os.getenv("LOCALAPPDATA") (pattern-checked) + a fixed tail; only
-- world.json, fill_lod.png and fill_c<c>_r<r>.png are opened, names built
-- from the reader's own integers. world.json goes through a bounded parser
-- for exactly its schema; the layout, canvas, art box and grid must equal
-- the mod's own (world_map.lua). Each file's size equals the stored-block
-- formula, its PNG chunks and zlib blocks are walked and its SHA-256 must
-- equal the index's before anything is decoded; the decoder gets the very
-- FileData that was checked (no second read of the file).
--
-- v 4 (unified world): the same keys and grid,
-- recipe pinned (RECIPE_ID, PORT) and every one of the 16 tiles listed (all
-- opaque: the fill and the player's three maps composited by the launcher).
-- Only a v 4 read is unified(): world_map then reads no other game's whole
-- map or markers, and world_move swaps maps over draw_seamless (no clouds).
-- A v 3 index is still read as the fill under the maps, never unified.
--
-- v3 streams (the 2048x2048 art in 512 tiles, 4x4): fill_lod.png (256x256,
-- the whole art) first and kept for the visit, so nothing under the maps is
-- ever plain sea while tiles load. Then only the tiles that meet the camera
-- rect and are not wholly under one opaque map rect, nearest the camera's
-- centre first, plus at most one tile ahead in the scroll direction. A tile
-- more than one tile outside the camera, or under a map, is dropped (its
-- Image reference; Love 0.10.2 frees it at the next collection, so drops
-- are counted as dead and a bounded GC step runs once the camera rests).
-- At most MAX_RESIDENT tiles; short of low 2 GB memory, no prefetch and
-- only the needed tiles kept. One persistent decode thread per map visit
-- (fuse_strip.THREAD_LOOP_CODE), stopped on release. At most one file read
-- or one texture upload per frame, only while the world map is on screen.
--
-- Any failure: every tile made is dropped, plain sea, no retry for the
-- process, one info line with a constant reason (and at most the reader's
-- own c, r): never a path, an error text or a value from the cache (info
-- lines reach the other player). Nothing of the cache is sent or synced.
-- But a read short of Lua memory (e.g. the joiner right after a game switch)
-- is not the cache's fault: one full collection, one more try of
-- that step in a later frame; failing again it is plain sea for this map
-- visit only and the next visit starts over, MEM_VISITS visits at most.
--
-- By path: a tile is never a Lua string (low 2 GB). The cache
-- folder is mounted read-only at M.MOUNT (PhysFS, once per process); after
-- the open and size check, Love reads the file into a FileData in C, the
-- structure walk and the hash read it through Data:getPointer, and the
-- decode thread gets the same FileData.

local M = {}

local log = require("mod.logger").get("WORLD_CACHE")
local bit = require("bit")

M.TAIL = "\\CoopModLauncher\\world\\current\\"
M.INDEX = "world.json"
M.TILE_NAME = "fill_c%d_r%d.png"
M.LOD_NAME = "fill_lod.png"
M.MAX_BASE = 200                 -- bytes of LOCALAPPDATA
M.MAX_JSON = 16384               -- bytes of world.json
M.MAX_DEPTH = 3                  -- nesting of objects and arrays
M.MAX_ARRAY = 64                 -- items in one array
M.MAX_STRING = 64                -- bytes of one string
M.MAX_TOKEN = 24                 -- chars of one number token
M.MAX_NUM = 1e7                  -- |number| below this
M.MAX_TILES = 64
M.MAX_TOTAL = 64 * 1048576       -- bytes of all listed tiles
M.TILE = 512                     -- tile side in art pixels (contract v3)
M.ART_W, M.ART_H = 2048, 2048    -- the stitched art, stretched over world_map.WORLD
M.LOD_W, M.LOD_H = 256, 256      -- fill_lod.png: the whole art, always resident
-- World units each resident tile's quad reaches past its right and bottom
-- edge where a next tile follows (never at the art's own edge): the next
-- tile, later in grid order, draws over it, so a float-rounded shared edge
-- leaves no hairline of sea or LOD at 1440p (0.67 screen px there). The
-- stretch it costs is 0.5 / 849 of a tile: under 0.3 art px at its edge.
M.TILE_BLEED = 0.5
M.BLOCK = 65535                  -- bytes of a stored block but the last
M.FORMAT, M.V = "rally-world-fill", 4
M.V_OLD = 3                      -- still read: the fill only, never unified()
M.RECIPE_ID, M.PORT = "unified-world-v9-20261221", 5   -- v 4's recipe (v9 art), pinned
M.GAMES = { "kr1", "krf", "kro" }
-- keys[game] of a realm the launcher filled with its own art because the
-- game isn't on this PC (a 2-of-3 build): none of that game's pixels are in
-- the tiles, so it need not be installed here. KR1's key is never this.
M.ABSENT_KEY = string.rep("0", 64)
M.BG_W, M.BG_H = 2560, 1440      -- the launcher's background (never opened here)
M.OCEAN_FROM_Y = 1080            -- layout.json regions.ocean_from_y
M.LAYOUT_EPS = 1e-9
M.PNG_SIG = "\137PNG\r\n\26\n"
M.IHDR_TAIL = "\8\6\0\0\0"       -- depth 8, colour 6, compression, filter, interlace 0
-- Streaming (contract v3): resident tile cap (1 MiB ImageData + 1 MiB VRAM
-- each), drops before a GC step, camera rest before it, its size and bound.
-- 8 (v 4): at most 8 MiB ImageData + 8 MiB VRAM. The camera is in virtual
-- units (screen_utils clamp_window_aspect, base height 1080): every 16:9
-- size, 1080p and 1440p alike, sees 1920 x 1080 units and may meet up to
-- 4 x 3 tiles; the 8 nearest stay resident at any 16:9 resolution.
-- The read and ready_for count only the MAX_RESIDENT tiles in view nearest
-- its centre. 16 (the whole grid, no sharp-vs-blurry LOD cuts) while the low
-- 2 GB is not short; LOW_MAX_RESIDENT once is_low says it is, the extra tiles
-- evicted at the next step.
M.MAX_RESIDENT = 16
M.LOW_MAX_RESIDENT = 8
M.MAX_DEAD = 4
M.IDLE_GC_S = 0.4
M.GC_STEP = 200
-- Dead = 0 only when a step reports the cycle's end (a step that
-- stops short frees nothing yet); GC_STEPS_MAX steps with none: one info line
-- a visit; GC_STEPS_CAP (well past one cycle of the 50-80 MB map heap): the
-- round ends anyway, logged, so loads never wait for good.
M.GC_STEPS_MAX = 50
M.GC_STEPS_CAP = 1500
-- A camera that moves every frame never lets the idle GC run, so dead tiles
-- pile up until the process dies of low 2 GB. With
-- HARD_DEAD or more (or MAX_DEAD and the low 2 GB short) a GC step runs while
-- the camera moves too; with DEAD_CAP or more (HARD_DEAD when short) no new
-- tile load starts until a round ends (GC_STEPS_MAX frames at most).
M.HARD_DEAD = 12
M.DEAD_CAP = 24
-- One GC step a frame is too slow to drain dead tiles: while loads wait on the round (DEAD_CAP, HARD_DEAD when
-- short) up to GC_BURST_MAX steps a frame, none started past GC_BURST_MS
-- (about 4 steps of the 50 MB map heap: a ~17 ms map frame stays under 33).
M.GC_BURST_MAX = 8
M.GC_BURST_MS = 6
-- While a seamless
-- move's go() is owed, a tile read (begin_load) or upload (newImage) at most
-- every MOVE_HEAVY_EVERY frames, and none after a frame over the move's
-- BUDGET_MS - MOVE_SLACK_MS.
M.MOVE_HEAVY_EVERY = 2
M.MOVE_SLACK_MS = 8
-- Short of low 2 GB (world_cache.low2g): no prefetch, only needed tiles.
-- The realm switch's own guard (world_move GC_FREE_MB / GC_LARGEST_MB), so
-- tiles never eat the margin a switch or a level start needs.
M.LOW_FREE_MB, M.LOW_LARGEST_MB = 37, 4.5
M.LOW2G_EVERY = 1.0              -- s between low2g reads for that guard
M.COVER_EPS = 0.01               -- world units: a map edge on a tile edge covers it
M.LOG_EVERY = 2.0                -- s between two "fill: v3 tiles" lines at most
M.CHANNEL = "mp_world_fill"      -- the decode thread's channel names' prefix
-- The two out-of-memory texts in the game's dlls: LuaJIT's
-- thrown error and Love's (newFileData copying the tile).
M.MEM_TEXTS = { "not enough memory", "Out of memory" }
-- Map visits that may end in plain sea for memory before it stays for the
-- process: the switch dip, one more, and a third; a machine short three
-- visits apart is short for good, and each visit costs one collection.
M.MEM_VISITS = 3
-- The cache folder's own PhysFS mount point: no folder of any game's files,
-- the save folder's or another mod mount (krf, kro, kr1) has this name.
M.MOUNT = "mp_world_fill"
M.PREPEND = 0                    -- PHYSFS_mount appendToPath: searched first
M.LOW2G = 2147483648             -- every LuaJIT object lives below this
M.LOW2G_FROM = 65536             -- the first page Windows ever hands out
M.MAX_REGIONS = 4096             -- VirtualQuery calls per low2g line
M.MEM_FREE = 0x10000             -- MEMORY_BASIC_INFORMATION.State: free
M.MB = 1048576
-- The [MEM] level lines (level_line): the regions in use below M.LOW2G by
-- State and Type (MEMORY_BASIC_INFORMATION), and the warning's threshold.
M.MEM_COMMIT, M.MEM_RESERVE = 0x1000, 0x2000
M.MEM_PRIVATE, M.MEM_IMAGE, M.MEM_MAPPED = 0x20000, 0x1000000, 0x40000
M.LOW2G_WARN_MB = 8              -- a largest free block under this: one warning
local LOW2G_CDEF = [[
typedef struct { void *BaseAddress; void *AllocationBase; uint32_t AllocationProtect;
  uint16_t PartitionId; size_t RegionSize; uint32_t State; uint32_t Protect;
  uint32_t Type; } mp_wc_mbi;
size_t VirtualQuery(const void *addr, mp_wc_mbi *buf, size_t len);
]]

local ROOT_KEYS = { "format", "v", "recipe", "games", "layout", "keys", "world_key", "canvas",
  "art", "tile", "cols", "rows", "lod", "tiles", "background" }
local RECIPE_KEYS = { "id", "port" }
local KEY_KEYS = { "kr1", "krf", "kro", "fill" }
local LAYOUT_KEYS = { "kr1", "krf", "kro", "coming_soon", "never_on_screen", "ocean_from_y" }
local MAP_KEYS = { "x", "y", "scale" }
local RECT_KEYS = { "x", "y", "w", "h" }
local CANVAS_KEYS = { "x0", "y0", "w", "h" }
local ART_KEYS = { "w", "h" }
local LOD_KEYS = { "w", "h", "bytes", "sha256" }
local TILE_KEYS = { "c", "r", "w", "h", "bytes", "sha256" }
local BG_KEYS = { "w", "h", "sha256" }

M.io = io                        -- the file opener (tests hand in their own)

-- LOCALAPPDATA as the process has it (io.open takes the ANSI code page).
function M.env()
  return os.getenv("LOCALAPPDATA")
end

--------------------------------------------------------------------------------
-- Pure parts
--------------------------------------------------------------------------------

-- The base folder from LOCALAPPDATA, or nil and "bad base path": a drive
-- absolute path, no "..", no control byte, no byte >= 128, at most MAX_BASE.
function M.base_dir(s)
  if type(s) ~= "string" or #s > M.MAX_BASE or not s:find("^%a:[\\/]")
      or s:find("..", 1, true) or s:find("[%c\128-\255]") then
    return nil, "bad base path"
  end
  return (s:gsub("[\\/]$", ""))
end

-- Exact file size of a w x h tile: stored blocks only (format section 3).
function M.tile_size(w, h)
  local raw = h * (1 + 4 * w)
  return 57 + 2 + 5 * math.ceil(raw / M.BLOCK) + raw + 4
end

-- The canvas (the world box rounded up, as the index has it), the art grid
-- and the art-pixel-to-world scale, from the mod's own layout.
function M.grid(wm)
  local w, h = math.ceil(wm.WORLD.w), math.ceil(wm.WORLD.h)
  return { x0 = wm.WORLD.x, y0 = wm.WORLD.y, w = w, h = h,
    cols = math.ceil(M.ART_W / M.TILE), rows = math.ceil(M.ART_H / M.TILE),
    sx = wm.WORLD.w / M.ART_W, sy = wm.WORLD.h / M.ART_H }
end

-- World rect (x, y, w, h) of the art tile (c, r) of w x h pixels (contract
-- v3 placement: the art stretched over world_map.WORLD).
function M.tile_rect(wm, c, r, w, h)
  local W = wm.WORLD
  local sx, sy = W.w / M.ART_W, W.h / M.ART_H
  return W.x + c * M.TILE * sx, W.y + r * M.TILE * sy, w * sx, h * sy
end

-- world.json as a tree: objects { kind = "obj", map = {}, n = keys },
-- arrays { kind = "arr", n = items, [i] = item }, strings, numbers. Or nil
-- and "json size" / "json grammar". ASCII printable and LF only, no
-- backslash, no literal but strings and plain decimal numbers.
function M.parse(text)
  if type(text) ~= "string" or #text > M.MAX_JSON then return nil, "json size" end
  if text:find("[^\n\32-\126]") or text:find("\\", 1, true) then return nil, "json grammar" end
  local pos, len = 1, #text
  local function skip()
    pos = text:find("[^ \n]", pos) or (len + 1)
  end
  local function str()
    local e = text:find('"', pos + 1, true)
    if not e or e - pos - 1 > M.MAX_STRING then return nil end
    local s = text:sub(pos + 1, e - 1)
    pos = e + 1
    return s
  end
  local function num()
    local s, e = text:find("^[%w%.%+%-]+", pos)
    if not s or e - s + 1 > M.MAX_TOKEN then return nil end
    local tok = text:sub(s, e)
    if not (tok:find("^%-?%d+$") or tok:find("^%-?%d+%.%d+$")) then return nil end
    local x = tonumber(tok)
    if type(x) ~= "number" or x ~= x or math.abs(x) >= M.MAX_NUM then return nil end
    pos = e + 1
    return x
  end
  local value
  local function container(depth, close)
    if depth > M.MAX_DEPTH then return nil end
    local obj = close == "}"
    local t = { kind = obj and "obj" or "arr", map = {}, n = 0 }
    pos = pos + 1
    skip()
    if text:sub(pos, pos) == close then
      pos = pos + 1
      return t
    end
    while true do
      local key = nil
      if obj then
        if text:sub(pos, pos) ~= '"' then return nil end
        key = str()
        if key == nil or t.map[key] ~= nil then return nil end
        skip()
        if text:sub(pos, pos) ~= ":" then return nil end
        pos = pos + 1
        skip()
      end
      local x = value(depth)
      if x == nil then return nil end
      t.n = t.n + 1
      if obj then
        t.map[key] = x
      elseif t.n > M.MAX_ARRAY then
        return nil
      else
        t[t.n] = x
      end
      skip()
      local ch = text:sub(pos, pos)
      pos = pos + 1
      if ch == close then return t end
      if ch ~= "," then return nil end
      skip()
    end
  end
  value = function(depth)
    local ch = text:sub(pos, pos)
    if ch == "{" then return container(depth + 1, "}") end
    if ch == "[" then return container(depth + 1, "]") end
    if ch == '"' then return str() end
    return num()
  end
  skip()
  if text:sub(pos, pos) ~= "{" then return nil, "json grammar" end
  local root = value(0)
  if root == nil then return nil, "json grammar" end
  skip()
  if pos <= len then return nil, "json grammar" end
  return root
end

local function is_obj(t, keys)
  if type(t) ~= "table" or t.kind ~= "obj" or t.n ~= #keys then return false end
  for _, k in ipairs(keys) do
    if t.map[k] == nil then return false end
  end
  return true
end

local function int(x, lo, hi)
  return type(x) == "number" and x == math.floor(x) and x >= lo and x <= hi
end

local function hex(s)
  return type(s) == "string" and #s == 64 and s:find("^[0-9a-f]+$") ~= nil
end

local function nums(t)
  for _, x in pairs(t.map) do
    if type(x) ~= "number" then return false end
  end
  return true
end

local function same(a, b)
  return type(a) == "number" and math.abs(a - b) <= M.LAYOUT_EPS
end

-- The parts that are only compared or carried: recipe, keys, background
-- (Reader 16). True when their shape holds.
local function extras_ok(m)
  local rc = m.recipe
  if not (is_obj(rc, RECIPE_KEYS) and type(rc.map.id) == "string"
      and int(rc.map.port, 0, M.MAX_NUM)) then
    return false
  end
  if not (is_obj(m.keys, KEY_KEYS) and hex(m.world_key)) then return false end
  for _, k in ipairs(KEY_KEYS) do
    if not hex(m.keys.map[k]) then return false end
  end
  local bg = m.background
  return is_obj(bg, BG_KEYS) and bg.map.w == M.BG_W and bg.map.h == M.BG_H
    and hex(bg.map.sha256)
end

-- The layout copy: "json schema" for a wrong shape, "layout differs" when a
-- number is not the mod's own (it never places anything), nil when equal.
local function layout_why(lay, wm)
  if not is_obj(lay, LAYOUT_KEYS) or type(lay.map.ocean_from_y) ~= "number" then
    return "json schema"
  end
  for _, g in ipairs(M.GAMES) do
    local e = lay.map[g]
    if not (is_obj(e, MAP_KEYS) and nums(e)) then return "json schema" end
  end
  local rects = { coming_soon = wm.COMING_SOON, never_on_screen = wm.NEVER_ON_SCREEN }
  for name in pairs(rects) do
    if not (is_obj(lay.map[name], RECT_KEYS) and nums(lay.map[name])) then return "json schema" end
  end
  for _, g in ipairs(M.GAMES) do
    local e, l = lay.map[g].map, wm.LAYOUT[g]
    if not (same(e.x, l.x) and same(e.y, l.y) and same(e.scale, l.s)) then
      return "layout differs"
    end
  end
  for name, own in pairs(rects) do
    local e = lay.map[name].map
    if not (same(e.x, own.x) and same(e.y, own.y) and same(e.w, own.w) and same(e.h, own.h)) then
      return "layout differs"
    end
  end
  if not same(lay.map.ocean_from_y, M.OCEAN_FROM_Y) then return "layout differs" end
  return nil
end

-- One file entry: the reader's own numbers, the index's sha256, the name
-- (from the reader's integers) and the world rect x, y, ww, wh.
local function entry(wm, c, r, w, h, sha, lod)
  local e = { c = c, r = r, w = w, h = h, bytes = M.tile_size(w, h), sha = sha, lod = lod }
  if lod then
    local W = wm.WORLD
    e.name, e.x, e.y, e.ww, e.wh = M.LOD_NAME, W.x, W.y, W.w, W.h
  else
    e.name = string.format(M.TILE_NAME, c, r)
    e.x, e.y, e.ww, e.wh = M.tile_rect(wm, c, r, w, h)
  end
  return e
end

-- The index's grid part (canvas, art, tile, cols, rows, lod): the LOD entry,
-- or nil and a constant reason.
local function grid_why(m, wm, grid)
  local cv, art = m.canvas, m.art
  if not (is_obj(cv, CANVAS_KEYS) and nums(cv) and is_obj(art, ART_KEYS) and nums(art)
      and int(m.tile, 1, M.MAX_NUM) and int(m.cols, 1, M.MAX_NUM)
      and int(m.rows, 1, M.MAX_NUM)) then
    return nil, "json schema"
  end
  if not (same(cv.map.x0, grid.x0) and same(cv.map.y0, grid.y0) and cv.map.w == grid.w
      and cv.map.h == grid.h and art.map.w == M.ART_W and art.map.h == M.ART_H
      and m.tile == M.TILE and m.cols == grid.cols and m.rows == grid.rows) then
    return nil, "grid differs"
  end
  local lod = m.lod
  if not (is_obj(lod, LOD_KEYS) and hex(lod.map.sha256)) then return nil, "json schema" end
  local e = entry(wm, nil, nil, M.LOD_W, M.LOD_H, lod.map.sha256, true)
  if lod.map.w ~= M.LOD_W or lod.map.h ~= M.LOD_H or lod.map.bytes ~= e.bytes then
    return nil, "lod size"
  end
  return e
end

-- The tiles to read, in order, or nil and a constant reason; the world key
-- and the LOD entry. wm: world_map (LAYOUT, WORLD, COMING_SOON,
-- NEVER_ON_SCREEN, installed). Each entry: c, r, w, h, bytes, at (r * cols
-- + c), sha, name and the world rect x, y, ww, wh. Fully clear tiles are
-- left out by the writer, so the list may be shorter than the grid.
function M.check_index(root, wm)
  if type(root) ~= "table" or root.kind ~= "obj" then return nil, "json schema" end
  local m = root.map
  if m.format ~= M.FORMAT or (m.v ~= M.V and m.v ~= M.V_OLD) then return nil, "format" end
  if not is_obj(root, ROOT_KEYS) then return nil, "json schema" end
  local g = m.games
  if type(g) ~= "table" or g.kind ~= "arr" or g.n ~= #M.GAMES then return nil, "games" end
  for i, name in ipairs(M.GAMES) do
    if g[i] ~= name then return nil, "games" end
  end
  if not extras_ok(m) then return nil, "json schema" end
  -- A cache from someone else's art never draws here. A
  -- v 4 realm whose key is ABSENT_KEY holds the launcher's fill, not its
  -- game's art; KR1's never may.
  local absent = {}
  for _, name in ipairs(M.GAMES) do
    if m.v == M.V and m.keys.map[name] == M.ABSENT_KEY and name ~= M.GAMES[1] then
      absent[name] = true
    elseif wm.installed(name) ~= true then
      return nil, "game not installed"
    end
  end
  if m.v == M.V and not (m.recipe.map.id == M.RECIPE_ID and m.recipe.map.port == M.PORT) then
    return nil, "recipe"
  end
  local why = layout_why(m.layout, wm)
  if why then return nil, why end
  local grid = M.grid(wm)
  local lod, gwhy = grid_why(m, wm, grid)
  if not lod then return nil, gwhy end
  local ts = m.tiles
  if type(ts) ~= "table" or ts.kind ~= "arr" or ts.n > math.min(M.MAX_TILES, grid.cols * grid.rows)
  then
    return nil, "json schema"
  end
  local list, last, total = {}, -1, lod.bytes
  for i = 1, ts.n do
    local t = ts[i]
    if not is_obj(t, TILE_KEYS) then return nil, "json schema" end
    local c, r = t.map.c, t.map.r
    if not (int(c, 0, grid.cols - 1) and int(r, 0, grid.rows - 1) and hex(t.map.sha256)) then
      return nil, "json schema"
    end
    -- Item 14: increasing r * cols + c, so no repeats.
    local at = r * grid.cols + c
    if at <= last then return nil, "json schema" end
    last = at
    local w = math.min(M.TILE, M.ART_W - M.TILE * c)
    local h = math.min(M.TILE, M.ART_H - M.TILE * r)
    local e = entry(wm, c, r, w, h, t.map.sha256, nil)
    if t.map.w ~= w or t.map.h ~= h or t.map.bytes ~= e.bytes then return nil, "tile size" end
    total = total + e.bytes
    if total > M.MAX_TOTAL then return nil, "tile size" end
    e.at = at
    list[i] = e
  end
  -- v 4: every tile is opaque, so every grid cell is listed.
  if m.v == M.V and #list ~= grid.cols * grid.rows then return nil, "tile list" end
  return list, nil, m.world_key, lod, m.v, absent
end

local function be32(s, i)
  local a, b, c, d = s:byte(i, i + 3)
  return ((a * 256 + b) * 256 + c) * 256 + d
end

-- True when s is exactly the w x h tile the writer makes: the
-- size, signature, IHDR, one IDAT, IEND last; zlib header, stored blocks
-- only (65535 bytes each but the last), the raw size, 4 Adler bytes. The
-- CRCs and the Adler sum are the decoder's own checks. s: the bytes as a
-- string, or data_view's { byte, sub } over n bytes of a FileData.
function M.check_tile(s, w, h, n)
  local raw = h * (1 + 4 * w)
  local nb = math.ceil(raw / M.BLOCK)
  local idat = 2 + 5 * nb + raw + 4
  if type(s) == "string" then n = #s elseif type(s) ~= "table" then return false end
  if n ~= M.tile_size(w, h) or s:sub(1, 8) ~= M.PNG_SIG then
    return false
  end
  if be32(s, 9) ~= 13 or s:sub(13, 16) ~= "IHDR" or be32(s, 17) ~= w or be32(s, 21) ~= h
      or s:sub(25, 29) ~= M.IHDR_TAIL then
    return false
  end
  if be32(s, 34) ~= idat or s:sub(38, 41) ~= "IDAT" then return false end
  if be32(s, 46 + idat) ~= 0 or s:sub(50 + idat, 53 + idat) ~= "IEND" then return false end
  local cmf, flg = s:byte(42, 43)
  if cmf ~= 0x78 or flg % 64 >= 32 or (cmf * 256 + flg) % 31 ~= 0 then return false end
  local p, left = 44, raw
  for i = 1, nb do
    local last = i == nb
    local hd, l1, l2, n1, n2 = s:byte(p, p + 4)
    local n, nn = l1 + 256 * l2, n1 + 256 * n2
    if hd ~= (last and 1 or 0) or nn ~= 65535 - n then return false end
    if (last and n ~= left) or (not last and n ~= M.BLOCK) then return false end
    left, p = left - n, p + 5 + n
  end
  return left == 0 and p + 4 == 42 + idat
end

--------------------------------------------------------------------------------
-- SHA-256 (FIPS 180-4) over a byte pointer (a FileData's), in 64-byte
-- blocks. Kept as the tests' oracle: the decode thread hashes the tiles
-- (fuse_strip.SHA_CODE). LuaJIT bit ops are 32-bit signed; tobit keeps
-- each sum mod 2^32.
--------------------------------------------------------------------------------

local band, bor, bxor, bnot = bit.band, bit.bor, bit.bxor, bit.bnot
local rshift, lshift, ror, tobit = bit.rshift, bit.lshift, bit.ror, bit.tobit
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

local function sha_new()
  local h = {}
  for i = 1, 8 do h[i] = tobit(SHA_H0[i]) end
  return h
end

-- The 64 lowercase hex digits once every full block before off is in: the
-- tail p[off .. n - 1], 0x80, zeros and the bit length.
local function sha_final(h, p, off, n)
  local ffi = require("ffi")
  local tail = ffi.new("uint8_t[128]")
  local k = n - off
  for i = 0, k - 1 do tail[i] = p[off + i] end
  tail[k] = 0x80
  local total = (k + 9 <= SHA_BLOCK) and SHA_BLOCK or 2 * SHA_BLOCK
  local bits = n * 8
  for i = 0, 7 do
    tail[total - 1 - i] = math.floor(bits / 2 ^ (8 * i)) % 256
  end
  for o = 0, total - 1, SHA_BLOCK do sha_block(h, tail, o) end
  local out = {}
  for i = 1, 8 do out[i] = bit.tohex(h[i], 8) end
  return table.concat(out)
end

-- SHA-256 of n bytes at the pointer p, at once (the tests' oracle; the
-- reader's tiles are hashed on the decode thread).
function M.sha256_ptr(p, n)
  local h, off = sha_new(), 0
  while n - off >= SHA_BLOCK do
    sha_block(h, p, off)
    off = off + SHA_BLOCK
  end
  return sha_final(h, p, off, n)
end

--------------------------------------------------------------------------------
-- Streaming plan (pure): which tiles the camera needs, which one to fetch
-- ahead, which may stay.
--------------------------------------------------------------------------------

-- True when the world rects meet (edges that only touch do not).
local function meets(t, x, y, w, h)
  return t.x < x + w and x < t.x + t.ww and t.y < y + h and y < t.y + t.wh
end

-- True when one rect of rects ({ x, y, w, h } in world units) holds the
-- whole tile t (its world rect x, y, ww, wh).
function M.covered(t, rects)
  local e = M.COVER_EPS
  if not rects then return false end   -- no table made per tile
  for _, q in ipairs(rects) do
    if q.x <= t.x + e and q.y <= t.y + e and q.x + q.w >= t.x + t.ww - e
        and q.y + q.h >= t.y + t.wh - e then
      return true
    end
  end
  return false
end

-- For the camera rect cam { x, y, w, h } (world units, any screen size),
-- the opaque map rects and the scroll direction (dx, dy: -1, 0, +1):
-- need: the tiles that meet cam and are not covered, nearest the camera's
-- centre first; pre: those one tile ahead in the scroll direction (none
-- when low); keep: set of at that may stay resident (need, pre, and when
-- not low every uncovered tile meeting cam grown by one tile each side).
-- out (the reader's own step): { need, pre, keep } emptied and
-- filled again, read only until the next call; nil: new tables.
local sort_cx, sort_cy = 0, 0   -- nearer's camera centre (set before each sort)

local function d2(t)
  return (t.x + t.ww / 2 - sort_cx) ^ 2 + (t.y + t.wh / 2 - sort_cy) ^ 2
end

local function nearer(a, b)
  local da, db = d2(a), d2(b)
  if da ~= db then return da < db end
  return a.at < b.at
end

local function emptied(t)
  for k in pairs(t) do t[k] = nil end
  return t
end

function M.plan(wm, list, cam, opaque, dx, dy, low, out)
  local W = wm.WORLD
  local tw, th = M.TILE * W.w / M.ART_W, M.TILE * W.h / M.ART_H
  local need, pre, keep
  if out then
    need, pre, keep = emptied(out.need), emptied(out.pre), emptied(out.keep)
  else
    need, pre, keep = {}, {}, {}
  end
  local px = cam.x + math.min(dx or 0, 0) * tw
  local py = cam.y + math.min(dy or 0, 0) * th
  local pw, ph = cam.w + math.abs(dx or 0) * tw, cam.h + math.abs(dy or 0) * th
  for _, t in ipairs(list) do
    if not M.covered(t, opaque) then
      if meets(t, cam.x, cam.y, cam.w, cam.h) then
        need[#need + 1] = t
        keep[t.at] = true
      elseif not low and meets(t, px, py, pw, ph) then
        pre[#pre + 1] = t
        keep[t.at] = true
      elseif not low and meets(t, cam.x - tw, cam.y - th, cam.w + 2 * tw, cam.h + 2 * th) then
        keep[t.at] = true
      end
    end
  end
  sort_cx, sort_cy = cam.x + cam.w / 2, cam.y + cam.h / 2
  table.sort(need, nearer)
  table.sort(pre, nearer)
  return need, pre, keep
end

--------------------------------------------------------------------------------
-- The reader (one step per frame on the world map)
--------------------------------------------------------------------------------

M._state = "idle"   -- idle | load (index read, LOD not up) | ready (LOD up) | failed
M._why = nil        -- failed: constant reason (+ own c, r)
M._dir = nil        -- the cache folder (never logged)
M._list = nil       -- check_index's tiles
M._lod = nil        -- check_index's LOD entry
M._key = nil        -- world_key
M._absent = nil     -- check_index's games filled for want of the game ({[game] = true})
M._lod_img = nil    -- the LOD Image (always resident while ready)
M._res = {}         -- at -> { t, image, used } per resident tile
M._n_res = 0
M._job = nil        -- { t, id, phase = decode, file } while one loads
M._thread, M._req, M._resch = nil, nil, nil   -- the visit's decode thread and channels
M._gen = 0          -- channel name serial (names are process-wide)
M._next_id = 0
M._drain = {}       -- { th, ch } of stopped threads whose answer may still land
M._loaded, M._evicted, M._dead, M._gc_steps = 0, 0, 0, 0
M._frame = 0
M._cam_x, M._cam_y, M._still_t = nil, nil, 0
M._dir_x, M._dir_y = 0, 0
M._low, M._low_t = false, nil
M._vis, M._thumb = nil, nil   -- visible() / thumb() tables, rebuilt on change
M._log_t, M._logged = nil, nil
M._t0, M._slow = 0, 0
M._mem = nil        -- a memory retry: "collect" next step, then "retry"
M._mem_used = nil   -- this visit's one memory retry is taken
M._mem_lost = 0     -- visits that ended in plain sea for memory
M._mem_visit = nil  -- failed for this visit only (memory): the next starts over
M._mounted = nil    -- the folder string given to PHYSFS_mount (never logged)
M._low2g_said = nil -- this visit's first low2g line is out
M._heavy_f = nil    -- M._frame of the last tile read or upload
-- The running move's max ms of each piece (move_ms: world_move's one
-- line at the move's end).
M._move_ms = { begin_load = 0, hash = 0, new_image = 0, gc_step = 0 }

local function now()
  local love = rawget(_G, "love")
  local timer = type(love) == "table" and love.timer
  if type(timer) == "table" and type(timer.getTime) == "function" then
    return timer.getTime()
  end
  return os.clock()
end

-- True when a thrown error is one of MEM_TEXTS (the text is never logged).
local function is_mem(err)
  if type(err) ~= "string" then return false end
  for _, text in ipairs(M.MEM_TEXTS) do
    if err:find(text, 1, true) then return true end
  end
  return false
end

-- A Love object's memory freed at once by its release() (Love 11 Object;
-- this game's Love 0.10.2 has none, so the collector frees it): skipped when
-- absent, never throws.
local function free_now(obj)
  if obj == nil then return end
  local ok, fn = pcall(function() return obj.release end)
  if ok and type(fn) == "function" then pcall(fn, obj) end
end

-- True while a cloud move runs (it owns its own collections).
local function move_runs()
  local mv = package.loaded["mod.coop.world_move"]
  return type(mv) == "table" and mv.move ~= nil
end

-- The ms since t0 as the move's max of piece key (only while one runs).
local function took(key, t0)
  local ms = (now() - t0) * 1000
  if ms > M._move_ms[key] and move_runs() then M._move_ms[key] = ms end
end

-- False while a move's go() is owed and a tile read or upload ran
-- under MOVE_HEAVY_EVERY frames ago, or the last frame (world_move's
-- last_ms) took over its BUDGET_MS - MOVE_SLACK_MS; true otherwise.
local function heavy_ok()
  local mv = package.loaded["mod.coop.world_move"]
  local m = type(mv) == "table" and mv.move or nil
  if not (type(m) == "table" and m.go ~= nil) then return true end
  local slow = type(m.last_ms) == "number" and type(mv.BUDGET_MS) == "number"
    and m.last_ms > mv.BUDGET_MS - M.MOVE_SLACK_MS
  return not (slow or (M._heavy_f and M._frame - M._heavy_f < M.MOVE_HEAVY_EVERY))
end

-- The file read whole (size by seek first, at most cap, exactly exact when
-- given), then closed; or nil and "missing" / "size" / "read" / "memory".
-- size_only: the same open and size check, then true without reading.
local function read_file(path, cap, exact, size_only)
  local ok, data, why = pcall(function()
    local f = M.io.open(path, "rb")
    if not f then return nil, "missing" end
    local ok_r, d, w = pcall(function()
      local size = f:seek("end")
      if type(size) ~= "number" then return nil, "read" end
      if size > cap or (exact and size ~= exact) then return nil, "size" end
      if size_only then return true end
      if not f:seek("set", 0) then return nil, "read" end
      local s = size > 0 and f:read(size) or ""
      if type(s) ~= "string" or #s ~= size then return nil, "read" end
      return s
    end)
    pcall(f.close, f)
    if not ok_r then return nil, is_mem(d) and "memory" or "read" end
    return d, w
  end)
  if not ok then return nil, is_mem(data) and "memory" or "read" end
  return data, why
end

-- The visit's decode thread told to stop (requests dropped first). Its
-- result channel is cleared now, or, with a decode in flight whose answer
-- may still land, at the next visit's start (drain_old).
local function stop_thread()
  if M._req then
    pcall(M._req.clear, M._req)
    pcall(M._req.push, M._req, { stop = true })
  end
  if M._resch then
    if M._job and M._job.phase == "decode" then
      M._drain[#M._drain + 1] = { th = M._thread, ch = M._resch }
    else
      pcall(M._resch.clear, M._resch)
    end
  end
  M._thread, M._req, M._resch, M._job = nil, nil, nil, nil
end

-- Stopped threads' late answers dropped once those threads are done.
local function drain_old()
  local keep = {}
  for _, d in ipairs(M._drain) do
    local ok, running = pcall(function() return d.th:isRunning() end)
    pcall(d.ch.clear, d.ch)
    if ok and running then keep[#keep + 1] = d end
  end
  M._drain = keep
end

local function drop_all()
  stop_thread()
  M._list, M._lod, M._lod_img, M._res, M._n_res = nil, nil, nil, {}, 0
  M._vis, M._thumb, M._v, M._absent = nil, nil, nil, nil
end

local function fail(why, c, r)
  local text = c and string.format("%s c%d r%d", why, c, r) or why
  M._state, M._why = "failed", text
  drop_all()
  log.info("WORLD fill not used: %s", text)
end

-- A read short of memory (c, r: the tile, nil for world.json or the LOD).
-- The first in a visit: one collection next step, the same step again after
-- it (the tiles made so far are kept). The second: plain sea for this
-- visit, the next visit starts over; after MEM_VISITS such visits it stays
-- failed.
local function mem_fail(c, r)
  M._job = nil
  if not M._mem_used then
    M._mem_used, M._mem = true, "collect"
    log.info("WORLD fill: memory short%s, one collection and one more try",
      c and string.format(" at c%d r%d", c, r) or "")
    return
  end
  M._mem_lost = M._mem_lost + 1
  fail(string.format("memory lua_mb=%.1f", collectgarbage("count") / 1024))
  if M._mem_lost < M.MEM_VISITS then
    M._mem_visit = true
  else
    log.info("WORLD fill: memory short on %d visits, no more tries", M._mem_lost)
  end
end

local function tex_mb()
  local love = rawget(_G, "love")
  local g = type(love) == "table" and love.graphics
  if type(g) == "table" and type(g.getStats) == "function" then
    local ok, s = pcall(g.getStats)
    if ok and type(s) == "table" and type(s.texturememory) == "number" then
      return s.texturememory / 1048576
    end
  end
  return -1
end

-- The free bytes below M.LOW2G and the largest free block there, in MB,
-- from VirtualQuery (kernel32, read only; at most MAX_REGIONS calls), or
-- nil when the walk did not reach M.LOW2G. Throws when ffi has no
-- VirtualQuery (log_low2g's pcall). Third: the rest in MB, { private,
-- image, mapped } committed by Type and reserved (any Type).
function M.low2g()
  local ffi = require("ffi")
  if not pcall(ffi.typeof, "mp_wc_mbi") then ffi.cdef(LOW2G_CDEF) end
  local mbi = ffi.new("mp_wc_mbi")
  local size = ffi.sizeof(mbi)
  local addr, free, largest = M.LOW2G_FROM, 0, 0
  local use = { private = 0, image = 0, mapped = 0, reserved = 0 }
  local kind = { [M.MEM_PRIVATE] = "private", [M.MEM_IMAGE] = "image",
    [M.MEM_MAPPED] = "mapped" }
  for _ = 1, M.MAX_REGIONS do
    if addr >= M.LOW2G then
      for k, v in pairs(use) do use[k] = v / M.MB end
      return free / M.MB, largest / M.MB, use
    end
    if ffi.C.VirtualQuery(ffi.cast("const void *", addr), mbi, size) == 0 then return nil end
    local base = tonumber(ffi.cast("uintptr_t", mbi.BaseAddress))
    local len = tonumber(mbi.RegionSize)
    if len <= 0 or base + len <= addr then return nil end
    local n = math.min(base + len, M.LOW2G) - math.max(base, addr)
    if mbi.State == M.MEM_FREE then
      free, largest = free + n, math.max(largest, n)
    elseif mbi.State == M.MEM_RESERVE then
      use.reserved = use.reserved + n
    elseif mbi.State == M.MEM_COMMIT and kind[tonumber(mbi.Type)] then
      local k = kind[tonumber(mbi.Type)]
      use[k] = use[k] + n
    end
    addr = base + len
  end
  return nil
end

-- One info line: "low2g<tag> free= largest= tex_mb=" or "low2g<tag> n/a".
local function log_low2g(tag)
  local ok, free, largest = pcall(M.low2g)
  if ok and type(free) == "number" and type(largest) == "number" then
    log.info("low2g%s free=%.1f largest=%.1f tex_mb=%.1f", tag, free, largest, tex_mb())
  else
    log.info("low2g%s n/a", tag)
  end
end

-- True when the low 2 GB is short (free < LOW_FREE_MB or largest <
-- LOW_LARGEST_MB), read at most every LOW2G_EVERY s; an unreadable walk
-- counts as not short.
local function is_low()
  local t = now()
  if M._low_t and t - M._low_t < M.LOW2G_EVERY then return M._low end
  M._low_t = t
  local ok, free, largest = pcall(M.low2g)
  M._low = ok and type(free) == "number" and type(largest) == "number"
    and (free < M.LOW_FREE_MB or largest < M.LOW_LARGEST_MB) or false
  return M._low
end

-- The resident tile cap; low: the low 2 GB is short.
local function max_resident(low)
  if low then return math.min(M.LOW_MAX_RESIDENT, M.MAX_RESIDENT) end
  return M.MAX_RESIDENT
end

-- The low 2 GB at each level's start and
-- end, on each side, plain co-op too: main_hook.on_enter_game ("start",
-- "<game>:<level_idx>") and on_leave_game ("end": won, lost, quit or
-- restart; the level's start id). Two info lines per level (info lines reach
-- the other player, so never per frame) and at most one warning per level
-- when the largest free block is under LOW2G_WARN_MB. Measures only.
local mem_log = require("mod.logger").get("MEM")
M._level = nil         -- the open level's id ("start" line out)
M._level_warned = nil  -- this level's warning is out
function M.level_line(when, id)
  if when == "start" then M._level, M._level_warned = id, nil end
  local lid = tostring(M._level)
  if when == "end" then M._level = nil end
  local ok, free, largest, use = pcall(M.low2g)
  if not (ok and type(free) == "number" and type(largest) == "number"
      and type(use) == "table") then
    mem_log.info("low2g level %s %s n/a", lid, when)
    return
  end
  mem_log.info("low2g level %s %s free=%.1f largest=%.1f lua_mb=%.1f tex_mb=%.1f"
    .. " commit_private=%.1f commit_image=%.1f commit_mapped=%.1f reserved=%.1f", lid, when,
    free, largest, collectgarbage("count") / 1024, tex_mb(), use.private, use.image,
    use.mapped, use.reserved)
  if largest < M.LOW2G_WARN_MB and not M._level_warned then
    M._level_warned = true
    mem_log.info("low2g low: largest=%.1f (level %s %s)", largest, lid, when)
  end
end

-- The cache folder mounted at M.MOUNT through xgame's PhysFS binding, once
-- per process (a second PHYSFS_mount of the same folder is PhysFS's no-op).
-- Prepended: no save folder or game path is searched before it. True, or
-- false: no xgame, no PhysFS, or the mount refused.
local function mount_dir()
  local dir = M._dir:gsub("[\\/]$", "")
  if M._mounted == dir then return true end
  if M._mounted then return false end   -- never a second folder
  local ok_x, x = pcall(require, "mod.content.xgame")
  if not (ok_x and type(x) == "table" and type(x.load_physfs) == "function") then return false end
  local ok_p, physfs = pcall(x.load_physfs)
  if not (ok_p and type(physfs) == "table" and physfs.lib) then return false end
  local ok_m, rc = pcall(function() return physfs.lib.PHYSFS_mount(dir, M.MOUNT, M.PREPEND) end)
  if not ok_m or rc == 0 then return false end
  M._mounted = dir
  return true
end

-- A view { byte, sub, p } of a Love Data's bytes through Data:getPointer
-- (Love 0.10.2's Data API), and its size; nil when there is no pointer.
-- Makes no string longer than the few bytes check_tile compares; p (the
-- const uint8_t pointer) is what the hash reads.
local function data_view(data)
  local ok_f, ffi = pcall(require, "ffi")
  if not ok_f then return nil end
  local ok, ptr = pcall(function() return data:getPointer() end)
  local ok_n, n = pcall(function() return data:getSize() end)
  if not (ok and ok_n and type(n) == "number" and ptr ~= nil) then return nil end
  local ok_c, p = pcall(ffi.cast, "const uint8_t *", ptr)
  if not ok_c or p == nil then return nil end
  local view = { data = data, p = p }   -- holds the FileData while p is used
  local function span(i, j)
    j = j or i
    return math.max(i, 1), math.min(j, n)
  end
  function view.byte(_, i, j)
    local a, b = span(i, j)
    local out = {}
    for k = a, b do out[#out + 1] = p[k - 1] end
    return unpack(out)
  end
  function view.sub(_, i, j)
    local a, b = span(i, j)
    if a > b then return "" end
    return ffi.string(p + a - 1, b - a + 1)
  end
  return view, n
end
M.data_view = data_view   -- exposed for tests

-- The file read by Love in C through the mount (no Lua string), after its
-- open and size check: a FileData of exactly exact bytes that comes from the
-- mounted cache folder, or nil and "tile missing" / "tile size" / "memory".
local function tile_data(name, exact)
  local fs = rawget(_G, "love").filesystem
  local path = M.MOUNT .. "/" .. name
  local ok_r, real = pcall(fs.getRealDirectory, path)
  if not (ok_r and real == M._mounted) then return nil, "tile missing" end
  local ok, file = pcall(fs.newFileData, path)
  if not ok then return nil, is_mem(file) and "memory" or "tile missing" end
  if file == nil then return nil, "tile missing" end
  local ok_s, n = pcall(function() return file:getSize() end)
  if not (ok_s and n == exact) then return nil, "tile size" end
  return file
end

-- A reason for the entry t: the LOD's say "lod" ("tile hash" -> "lod hash",
-- "decode" -> "lod decode"); a tile's carry its c, r (fail).
local function reason(t, why)
  if not t.lod then return why end
  if why:find("^tile") then return (why:gsub("^tile", "lod")) end
  return "lod " .. why
end

-- The visit's decode thread (fuse_strip.THREAD_LOOP_CODE) on fresh channel
-- names; nil and "decode" / "memory" when it cannot start.
local function start_thread()
  local ok_s, strips = pcall(require, "mod.ui.fuse_strip")
  if not (ok_s and type(strips) == "table" and type(strips.THREAD_LOOP_CODE) == "string") then
    return nil, "decode"
  end
  local love = rawget(_G, "love")
  local ok, err = pcall(function()
    M._gen = M._gen + 1
    local req_name = string.format("%s_req_%d", M.CHANNEL, M._gen)
    local res_name = string.format("%s_res_%d", M.CHANNEL, M._gen)
    local req, res = love.thread.getChannel(req_name), love.thread.getChannel(res_name)
    req:clear()
    res:clear()
    local th = love.thread.newThread(strips.THREAD_LOOP_CODE)
    th:start(req_name, res_name)
    M._thread, M._req, M._resch = th, req, res
  end)
  if not ok then return nil, is_mem(err) and "memory" or "decode" end
  return true
end

local function start_index(wm)
  drain_old()
  if not M._low2g_said then
    M._low2g_said = true
    log_low2g("")
  end
  local base, why = M.base_dir(M.env())
  if not base then return fail(why) end
  M._dir = base .. M.TAIL
  local text, rwhy = read_file(M._dir .. M.INDEX, M.MAX_JSON)
  if rwhy == "memory" then return mem_fail() end
  if not text then return fail(rwhy == "size" and "json size" or "no cache") end
  local root, pwhy = M.parse(text)
  if not root then return fail(pwhy) end
  local list, cwhy, key, lod, ver, absent = M.check_index(root, wm)
  if not list then return fail(cwhy) end
  if not mount_dir() then return fail("no mount") end
  local ok, twhy = start_thread()
  if twhy == "memory" then return mem_fail() end
  if not ok then return fail(twhy) end
  M._list, M._lod, M._key, M._v, M._absent = list, lod, key, ver, absent
  M._res, M._n_res, M._vis, M._thumb = {}, 0, nil, nil
  M._state, M._t0, M._slow = "load", now(), 0
end

-- Size-checks, reads (by path, in C) and walks the entry t's file, then
-- sends it to the decode thread with the index's sha and size (the thread
-- hashes it first); the job holds the FileData until the thread answers.
local function begin_load(t)
  local sized, why = read_file(M._dir .. t.name, t.bytes, t.bytes, true)
  if why == "memory" then return mem_fail(t.c, t.r) end
  if not sized then
    return fail(reason(t, why == "size" and "tile size" or "tile missing"), t.c, t.r)
  end
  local file, fwhy = tile_data(t.name, t.bytes)
  if fwhy == "memory" then return mem_fail(t.c, t.r) end
  if not file then return fail(reason(t, fwhy), t.c, t.r) end
  local view, n = data_view(file)
  if not view then return fail("no pointer") end
  if not M.check_tile(view, t.w, t.h, n) then
    return fail(reason(t, "tile structure"), t.c, t.r)
  end
  M._next_id = M._next_id + 1
  local ok, err = pcall(M._req.push, M._req,
    { id = M._next_id, path = file, sha = t.sha, n = n })
  if not ok and is_mem(err) then return mem_fail(t.c, t.r) end
  if not ok then return fail(reason(t, "decode"), t.c, t.r) end
  M._job = { t = t, id = M._next_id, phase = "decode", file = file }
end

local function dirty()
  M._vis = nil
end

-- The decoded image of the entry t uploaded (the only newImage this frame).
local function install(t, img)
  if t.lod then
    M._lod_img, M._thumb = img, nil
    if M._state == "load" then
      M._state = "ready"
      log.info("fill: v%d lod up in %.2f s, %d tiles listed, texture memory %.1f MB",
        M._v or M.V_OLD, now() - M._t0, #M._list, tex_mb())
      log_low2g(" after lod")
    end
    return
  end
  M._res[t.at] = { t = t, image = img, used = M._frame }
  -- A finished load leaves its FileData copies dead too: one toward the GC.
  M._n_res, M._loaded, M._dead = M._n_res + 1, M._loaded + 1, M._dead + 1
  dirty()
end

-- The job's answer from the decode thread, checked and uploaded.
local function collect_job(job)
  local t = job.t
  local res = M._resch:pop()
  if res == nil then
    if M._thread:isRunning() then return end
    res = M._resch:pop()   -- it may have pushed just before it stopped
    if res == nil then return fail(reason(t, "decode"), t.c, t.r) end
  end
  M._job = nil
  if type(res) ~= "table" or res.id ~= job.id then return fail(reason(t, "decode"), t.c, t.r) end
  if res.ok ~= true then
    if is_mem(res.err) then return mem_fail(t.c, t.r) end
    if res.err == "tile hash" then return fail(reason(t, "tile hash"), t.c, t.r) end
    return fail(reason(t, "decode"), t.c, t.r)
  end
  local data = res.data
  res = nil
  local ok_d, w, h = pcall(function() return data:getDimensions() end)
  if not (ok_d and w == t.w and h == t.h) then return fail(reason(t, "decode"), t.c, t.r) end
  local love = rawget(_G, "love")
  local t0 = now()
  M._heavy_f = M._frame
  local ok, img = pcall(love.graphics.newImage, data)
  took("new_image", t0)
  free_now(data)   -- uploaded (or not): the decode's copy is not needed
  data = nil   -- the ImageData goes with the Image
  if not ok and is_mem(img) then return mem_fail(t.c, t.r) end
  if not ok or img == nil then return fail(reason(t, "upload"), t.c, t.r) end
  -- Clamp to edge (never wrap a tile's far edge into its border); 0.10.2's
  -- default, set so no other default can change it.
  local set_wrap = img.setWrap
  if set_wrap then pcall(set_wrap, img, "clamp", "clamp") end
  install(t, img)
end

-- The tile at at dropped: its Image reference goes (freed at a collection,
-- or at once where Love has release). world_map's place_fill gives its view
-- the new set right after this step, before anything draws.
local function evict(at)
  local e = M._res[at]
  M._res[at] = nil
  if e then free_now(e.image) end
  M._n_res, M._evicted, M._dead = M._n_res - 1, M._evicted + 1, M._dead + 1
  dirty()
end

-- The least recently needed resident tile outside need_set dropped; false
-- when every resident tile is needed.
local function evict_lru(need_set)
  local best, best_used = nil, math.huge
  for at, e in pairs(M._res) do
    if not need_set[at] and (e.used < best_used or (e.used == best_used and at < best)) then
      best, best_used = at, e.used
    end
  end
  if best == nil then return false end
  evict(best)
  return true
end

-- The camera's scroll direction (kept while it rests) and when it last moved.
local function track_camera(cam)
  if M._cam_x == cam.x and M._cam_y == cam.y then return end
  if M._cam_x then
    local dx, dy = cam.x - M._cam_x, cam.y - M._cam_y
    M._dir_x = dx > 0 and 1 or (dx < 0 and -1 or 0)
    M._dir_y = dy > 0 and 1 or (dy < 0 and -1 or 0)
  end
  M._cam_x, M._cam_y, M._still_t = cam.x, cam.y, now()
end

-- Dropped tiles are freed only by a collection: with MAX_DEAD or more and
-- the camera at rest IDLE_GC_S, one bounded step a frame until a cycle ends
-- (or GC_STEPS_MAX steps). The camera moving too with HARD_DEAD or more, or
-- the low 2 GB short (low: this step's is_low). Never during a cloud move.
-- With loads held back (step_inner): a burst, GC_BURST_MAX / GC_BURST_MS.
local function gc_step(low)
  if M._dead < M.MAX_DEAD or move_runs() then return end
  local hard = M._dead >= M.HARD_DEAD or low
  if not hard and now() - M._still_t < M.IDLE_GC_S then return end
  local cap = low and M.HARD_DEAD or M.DEAD_CAP
  local most = M._dead >= cap and M.GC_BURST_MAX or 1
  local t0 = now()
  local done, k = false, 0
  repeat
    k = k + 1
    M._gc_steps = M._gc_steps + 1
    done = collectgarbage("step", M.GC_STEP)
  until done or k >= most or M._gc_steps >= M.GC_STEPS_CAP
    or (now() - t0) * 1000 >= M.GC_BURST_MS
  took("gc_step", t0)
  local n = M._gc_steps
  if not done and n >= M.GC_STEPS_MAX and not M._gc_long_said then
    M._gc_long_said = true
    log.info("fill: gc steps=%d dead=%d, no cycle end yet", n, M._dead)
  end
  if done or n >= M.GC_STEPS_CAP then
    if done then
      log.debug("fill: gc steps=%d dead=%d", n, M._dead)
    else
      log.info("fill: gc steps=%d dead=%d, cap with no cycle end", n, M._dead)
    end
    M._dead, M._gc_steps = 0, 0
  end
end

-- A GC cycle ended on another caller's step (world_map's anim_gc_step),
-- so the dead tiles are freed too: the round ends and loads go on.
function M.cycle_ended()
  M._dead, M._gc_steps = 0, 0
end

-- One "fill: v3 tiles" line when the counts changed, at most every
-- LOG_EVERY s (info lines reach the other player); force: now.
local function log_counts(force)
  local key = string.format("resident=%d loaded=%d evicted=%d dead=%d",
    M._n_res, M._loaded, M._evicted, M._dead)
  if key == M._logged then return end
  local t = now()
  if not force and M._log_t and t - M._log_t < M.LOG_EVERY then return end
  M._logged, M._log_t = key, t
  log.info("fill: v%d tiles %s", M._v or M.V_OLD, key)
end

-- step_inner's plan and need set, reused each frame (read in that
-- step only: evict_lru and the loads below).
local plan_out = { need = {}, pre = {}, keep = {} }
local step_need_set = {}

-- begin_load of tile t timed, and this frame's tile read.
local function timed_load(t)
  local t0 = now()
  M._heavy_f = M._frame
  begin_load(t)
  took("begin_load", t0)
end

local function step_inner(wm, cam, opaque)
  if M._state == "idle" then return start_index(wm) end
  M._frame = M._frame + 1
  local W = wm.WORLD
  cam = cam or { x = W.x, y = W.y, w = W.w, h = W.h }
  track_camera(cam)
  local low = M._state == "ready" and is_low()
  local need, pre, keep = M.plan(wm, M._list, cam, opaque, M._dir_x, M._dir_y, low, plan_out)
  local need_set = emptied(step_need_set)
  local cap = max_resident(low)
  local n_need = math.min(#need, cap)   -- the nearest only
  for i = 1, n_need do
    local t = need[i]
    need_set[t.at] = true
    local e = M._res[t.at]
    if e then e.used = M._frame end
  end
  for at in pairs(M._res) do
    if not keep[at] then evict(at) end
  end
  while M._n_res > cap and evict_lru(need_set) do end
  gc_step(low)
  local job = M._job
  if job then
    if not heavy_ok() then return end
    return collect_job(job)
  end
  if not M._lod_img then return begin_load(M._lod) end
  -- Back-pressure: no new tile on the dead ones until a GC round ends.
  -- Never in a cloud move: its seamless view reads on (it owns its collections).
  if not move_runs() and M._dead >= (low and M.HARD_DEAD or M.DEAD_CAP) then return end
  for i = 1, n_need do
    local t = need[i]
    if not M._res[t.at] then
      if not heavy_ok() then return end
      if M._n_res >= cap and not evict_lru(need_set) then return end
      return timed_load(t)
    end
  end
  for _, t in ipairs(pre) do   -- empty when low (plan)
    if not M._res[t.at] and M._n_res < cap then
      if not heavy_ok() then return end
      return timed_load(t)
    end
  end
end

-- One step of the read; called each frame while the world map is on screen
-- and no cloud move runs. cam: the camera rect { x, y, w, h } in world units
-- (nil: the whole world); opaque: the opaque map rects over the fill. Never
-- throws.
function M.step(wm, cam, opaque)
  if M._state == "failed" then return end
  if M._mem == "collect" then
    -- A step of its own: the failed read was the step before, the try is
    -- the step after.
    M._mem = "retry"
    collectgarbage("collect")
    M._dead, M._gc_steps = 0, 0   -- a full cycle freed the dead tiles
    return
  end
  M._mem = nil
  local t = now()
  local ok = pcall(step_inner, wm, cam, opaque)
  if not ok then return fail("reader error") end
  M._slow = math.max(M._slow, now() - t)
  if M._state == "ready" then log_counts(false) end
end

-- The map screen closed (world_map's detach). A visit lost for memory makes
-- the next one start over; every other failure stays for the process (the
-- reader never loops on a bad cache). A retry still owed keeps its visit's.
function M.end_visit()
  M._low2g_said = nil
  if M._mem == nil then M._mem_used = nil end
  if M._mem_visit then
    M._mem_visit, M._state, M._why, M._key = nil, "idle", nil, nil
  end
end

-- The map screen is gone and no move
-- between games runs (world_map's detach), so nothing draws the fill. The
-- decode thread is told to stop, the LOD and every tile reference dropped
-- (world_map's detach collects next) and the next visit reads the cache
-- again, LOD first. A failure stays as it was.
function M.release()
  drain_old()
  if M._state == "failed" then return end
  local had = M._state ~= "idle"
  if had then log_counts(true) end
  local n, loaded, evicted, ver = M._n_res, M._loaded, M._evicted, M._v or M.V_OLD
  drop_all()
  M._state, M._key, M._mem, M._mem_used = "idle", nil, nil, nil
  M._loaded, M._evicted, M._dead, M._gc_steps = 0, 0, 0, 0
  M._gc_long_said = nil
  M._cam_x, M._cam_y, M._dir_x, M._dir_y = nil, nil, 0, 0
  M._low, M._low_t, M._logged, M._log_t = false, nil, nil, nil
  if had then
    log.info("fill: v%d released resident=%d loaded=%d evicted=%d, read again on the next"
      .. " map visit", ver, n, loaded, evicted)
  end
end

-- The LOD as { image, x, y, w, h, pw, ph }: the whole art over the world
-- box (world units; pw, ph its pixels), or nil until it is up. Read only.
function M.thumb()
  if not M._lod_img then return nil end
  if not M._thumb then
    local l = M._lod
    M._thumb = { image = M._lod_img, x = l.x, y = l.y, w = l.ww, h = l.wh, pw = l.w, ph = l.h }
  end
  return M._thumb
end

-- The resident tiles as { c, r, at, image, x, y, w, h, pw, ph } in grid
-- order: x, y, w, h their world rect to draw (the art stretched over
-- world_map.WORLD; w, h TILE_BLEED more where a next tile follows), pw, ph
-- their pixels. Empty when none. Read only.
function M.visible()
  if M._vis then return M._vis end
  local out = {}
  for _, t in ipairs(M._list or {}) do
    local e = M._res[t.at]
    if e then
      local bx = M.TILE * (t.c + 1) < M.ART_W and M.TILE_BLEED or 0
      local by = M.TILE * (t.r + 1) < M.ART_H and M.TILE_BLEED or 0
      out[#out + 1] = { c = t.c, r = t.r, at = t.at, image = e.image, x = t.x, y = t.y,
        w = t.ww + bx, h = t.wh + by, pw = t.w, ph = t.h }
    end
  end
  M._vis = out
  return out
end

-- Lane B / world_map.fill_tiles: visible() once the LOD is up, else nil.
function M.tiles()
  if M._state == "ready" then return M.visible() end
  return nil
end

-- True while this visit's index is v 4 (the unified world: every tile
-- opaque, the three maps in it) and the read has not failed (fail and
-- release drop the version with everything else, drop_all).
function M.unified()
  return M._v == M.V
end

-- True while this visit's v 4 index is read and its key for game is
-- ABSENT_KEY: that realm in the tiles is the launcher's fill (the game isn't
-- on this PC), so the art itself shows it and no grey box is needed.
function M.covers(game)
  return M._v == M.V and type(M._absent) == "table" and M._absent[game] == true
end

-- True once the LOD is up and the MAX_RESIDENT tiles meeting cam nearest
-- its centre (world units; nil: the LOD alone) are resident, none left out
-- as covered: what draw_seamless needs to show cam with no map drawn over
-- it (a tile past the resident cap shows the LOD; only while the low 2 GB is
-- short, LOW_MAX_RESIDENT).
function M.ready_for(wm, cam)
  if M._state ~= "ready" or not M._lod_img then return false end
  if not cam then return true end
  local need = M.plan(wm, M._list, cam, nil, 0, 0, true)
  for i = 1, math.min(#need, max_resident(M._low)) do
    if not M._res[need[i].at] then return false end
  end
  return true
end

-- The max ms of begin_load, hash (one frame's), new_image and gc_step
-- since the last call, while a move ran; the maxima start over.
function M.move_ms()
  local r = M._move_ms
  M._move_ms = { begin_load = 0, hash = 0, new_image = 0, gc_step = 0 }
  return r
end

-- draw_seamless's body: the transform, the under colour, the LOD, then each
-- resident tile meeting the view. The count of tiles drawn.
local function draw_fill(G, cam_x, cam_y, zoom, view_w, view_h, ox, oy, under)
  G.translate(ox or 0, oy or 0)
  G.scale(zoom, zoom)
  G.translate(-cam_x, -cam_y)
  if under then
    G.setColor(under[1], under[2], under[3], under[4] or 255)
    G.rectangle("fill", cam_x, cam_y, view_w, view_h)
  end
  G.setColor(255, 255, 255, 255)
  local th = M.thumb()
  G.draw(th.image, th.x, th.y, 0, th.w / th.pw, th.h / th.ph)
  local n = 0
  for _, e in ipairs(M.visible()) do
    if e.x < cam_x + view_w and cam_x < e.x + e.w and e.y < cam_y + view_h
        and cam_y < e.y + e.h then
      G.draw(e.image, e.x, e.y, 0, e.w / e.pw, e.h / e.ph)
      n = n + 1
    end
  end
  return n
end

-- The fill straight to the screen for a camera: (cam_x, cam_y) its world
-- top-left, zoom screen px per world unit (screen_map.window.scale), view_w
-- x view_h world units, (ox, oy) the window's origin in screen px, under
-- the colour under the art ({r, g, b, a} 0-255, nil: none). world_move's
-- cover item calls it while the director swaps one game's map for another,
-- so the world stays on screen at the same spot. push and pop sit outside
-- the pcall that draws. True and the tiles drawn; false when the LOD is not
-- up or the draw threw (logged once).
function M.draw_seamless(cam_x, cam_y, zoom, view_w, view_h, ox, oy, under)
  local l = rawget(_G, "love")
  local G = type(l) == "table" and l.graphics or nil
  if not (type(G) == "table" and M._lod_img and type(cam_x) == "number"
      and type(cam_y) == "number" and type(zoom) == "number" and zoom > 0
      and type(view_w) == "number" and type(view_h) == "number") then
    return false
  end
  G.push("all")
  local ok, n = pcall(draw_fill, G, cam_x, cam_y, zoom, view_w, view_h, ox, oy, under)
  G.pop()
  if not ok then
    if not M._draw_said then
      M._draw_said = true
      log.error("fill: seamless draw failed: %s", tostring(n):match("^[^\n]*"))
    end
    return false
  end
  return true, n
end

-- state ("loading" / "ready" / "failed"), the reason when failed, tiles
-- resident, tiles listed, the first 8 hex of the world key.
function M.status()
  local state = (M._state == "idle" or M._state == "load") and "loading" or M._state
  local key = type(M._key) == "string" and M._key:sub(1, 8) or "none"
  return state, M._why, M._n_res, M._list and #M._list or 0, key
end

return M
