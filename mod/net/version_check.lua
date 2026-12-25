-- mod/net/version_check.lua — build identity for the join handshake (TASK-258)
--
-- Both installers (tools/inject_mod.py and the launcher's installer) write a
-- generated mod/version.lua:  return {v = "0.3.0", b = "<12 hex>", g = "<12 hex>"}
--   v  release version, or "dev" (display only)
--   b  build id: first 12 hex of SHA-256 over the payload pins
--   g  game build: first 12 hex of the game main.lua bytecode SHA-256
-- The mod adds at start:
--   a  Rules addons that loaded: mod/coop/addons.lua rules_string()
--      (TASK-259), id@version#hash8 sorted by id, "" when there are none
--   s  "1" when a file in the save folder shadows the mod (mod/**, main.lua,
--      conf.lua) or a game module (S259-9: require finds it before the
--      game's own copy, like a root director.lua; S259-10: _assets Lua too;
--      S259-11: modules the exe doesn't ship, like debug_eval; S259-13: boot
--      modules in love's boot identity folder), or when the check hit a cap
--      or failed (S259-12), else "0"
--   c  game content (TASK-287): 12 hex over the game's own .lua files outside
--      mod/ and _assets/ (C_ROOT_FILES and the C_DIR_PATTERNS folders), read
--      through love.filesystem so a save-folder copy counts too. main.lua (g)
--      and version.lua (the multi-instance patch) stay out, and _assets/ is
--      Look, so a reskin still matches. Two lanes of 32 bits (FNV-1a, sdbm)
--      over path, length and bytes of each file in sorted order: it tells a
--      changed file from the vanilla one, it is no defence against a peer
--      that lies (none of these fields are). Hashed a slice a frame from
--      transport.update (C_STEP_S), finished at once if a handshake needs it
--      first; capped at C_MAX_FILES / C_MAX_BYTES.
--   cs the game's custom_script (TASK-287): "" when none, else
--      "<name>#<12 hex of its file>", or CS_UNKNOWN when one runs that this
--      side can't hash (never matches). Only the file the name loads is
--      hashed, not plugins that it loads in turn.
--   x  cross-game content (TASK-291b): mod/content/xgame_loader.lua's
--      content_id(), "" when Frontiers isn't loaded, else "kr2#<12 hex>" (a
--      hash of the Frontiers files it read). Read through package.loaded only
--      (the loader requires this module lazily for hash_string, so no require
--      cycle, and this never loads Frontiers code). Loaded but not installed
--      yet: X_NOT_READY, joins refused as bad until it is. A value of a bad
--      shape from our own loader: X_UNKNOWN, never matches.
--      TASK-616 (One Kingdom with two of the games): a set with Origins and
--      no Frontiers sends the loader's towers_id() instead, "kr1#<12 hex>"
--      over the blade's and the paladin's instance ids (TOWERS_X_ID); a set
--      with neither sends "". valid() ties x's prefix to the set (x_fits).
--      A ported tower live on our side that neither x nor o names (a
--      failed fold, a game dropped after install) makes x X_UNKNOWN
--      (TASK-616 r2, x_names_towers): check() refuses such a host always.
--   set the session's campaigns (TASK-388, docs/design/fuse.md J1): bits,
--      1 Frontiers, 2 Origins, both from mod/coop/fuse.lua (TASK-616: not
--      from x; Origins' id is o); 0 = a single game. A joiner's set is what
--      it has loaded, the host's is the session; check() refuses
--      missing=<ids> or version=<id> (J2) and compares x when the host's set
--      holds Frontiers (C3), or Origins without Frontiers and the joiner's
--      set lacks Frontiers too (TASK-616: a joiner with Frontiers has no
--      towers id; o and c cover the blade and the paladin then). An accepted
--      joiner takes the host's set into fuse.configure (follow_host, C1),
--      and each loader whose game the host's set lacks goes off.
--   o  Origins (TASK-509, S505-1): "" unless our set holds Origins (TASK-616:
--      with or without Frontiers), else "kr3#<12 hex>" over O_FILES, the Origins files whose
--      contents decide the Frontiers loader's pass in an Origins level
--      (TASK-505: ref_kro frames and frame names, sound ids and source
--      groups, tower menus (TASK-510), templates and the scripts
--      KR12_SCRIPTS falls back for). Read through
--      xgame.origins_read (allowlist, the mounted Origins exe, size cap); a
--      file it can't read is hashed as "!unread", so the same files give the
--      same id at any texture size. O_UNKNOWN (never matches) with no reader
--      or when the hash throws. TASK-616 r2: with a loader instance live, o
--      also hashes each live instance's game and id and, with the paladin,
--      its KR1 files (mix_towers). Hashed once, in compute(): x is final only
--      after the loader's install, which runs after the Origins mount
--      (mod/init.lua mount_and_install). Compared when the host's set holds
--      Origins (version=kr3); nil, "" and O_UNKNOWN never match there.
-- Without mod/version.lua (an old injector) v="dev", b=g="unpinned": two
-- unpinned sides match each other, never a pinned one.
--
-- check(joiner, host) compares the joiner's fields with the host's, from the
-- joiner's side, so the host can send the reason back as it is. Every field
-- from a peer is checked by shape first; anything else is "bad".

local M = {}

local log_obj = nil
pcall(function() log_obj = require("mod.logger").get("VERSION") end)

local function log(fmt, ...)
  if log_obj then log_obj.info(fmt, ...) end
end

M.DEV = "dev"
M.UNPINNED = "unpinned"
M.MAX_V_LEN = 16
M.HASH_LEN = 12
M.MAX_A_LEN = 512
M.MAX_SEMVER_PART_DIGITS = 4
M.HINT_FILE = "rally-update-hint.txt"
M.SHADOW_ROOT = "mod"
M.SHADOW_TOP_FILES = { "main.lua", "conf.lua" }
M.MAX_SHADOW_SCAN = 4096          -- mod/ entries looked at, at most
-- S259-9: the desktop require path (tools/game_src/main.lua:70-84, ppref ""
-- and apref "_assets/"), for an fs that can't report it, and the
-- save-folder files that are the game's own (all/storage.lua:21-23), never
-- shadows.
M.REQUIRE_PATH = "?.lua;?/init.lua;kr1-desktop/?.lua;kr1/?.lua;all-desktop/?.lua;all/?.lua;"
  .. "lib/?.lua;lib/?/init.lua;_assets/kr1-desktop/?.lua;_assets/all-desktop/?.lua"
M.SHADOW_EXEMPT = { "^settings%.lua$", "^global%.lua$", "^slot_[^/]*%.lua$" }
-- S259-12: lookups for the exe's own files, at most (vanilla KR1 needs about
-- 3,200: 1,140 for c's files, 2,060 for _assets), and save-folder entries
-- under _assets. Past either, s=1. Addon files are looked up without
-- counting (the addon loader caps them, addons.lua MAX_FILES/MAX_ENTRIES),
-- so an accepted addon never trips a cap (WARDEN-179).
M.MAX_MODULE_LOOKUPS = 8192
M.ASSET_ROOT = "_assets"
M.ASSET_MAX_SCAN = 4096
-- S259-11: modules the game may require that the exe doesn't ship
-- (main.lua:3 and :135, args :310-314 and localuser :389 under DEBUG; lfs
-- and bit32 only from lib/klua/lfs.lua:3, klua/shell.lua:4 and
-- lib/md5.lua:16, which KR1 desktop never requires). Of these only
-- SHADOW_PRELOADED runs before mod and addon code, so only it counts when
-- already in package.loaded (an addon may load a bit32 shim, S259-15).
M.SHADOW_EXTRA_MODULES = { "debug_eval", "lfs", "log_levels_debug", "bit32", "args",
  "localuser" }
M.SHADOW_PRELOADED = "debug_eval"
-- S259-13: modules main.lua:1-162 loads (with every require in their files)
-- while love's boot identity folder, <appdata>/<exe name>, is still searched
-- before the exe. That folder is gone from love.filesystem by the time this
-- runs, so it is probed with io.open.
M.BOOT_MODULES = { "debug_eval", "main_globals", "klua.log", "klua.table", "klua.dump",
  "version", "constants", "log_levels_release", "log_levels_debug", "features", "storage",
  "klove.font_db", "main_utils", "i18n", "game_settings", "hump.signal", "klua.macros",
  "klua.persistence", "klua.string", "klua.plist", "klua.dotnet_bfds", "storage_mappings",
  "dotnet_slot_parser", "xmlSimple", "data.slot_template" }
M.BOOT_LABEL = "(boot folder) "   -- shadow_path prefix for a boot-folder hit
M.BOOT_MAX_NAMES = 512            -- module names probed there, at most (S259-18)
M.MAX_ERROR_SHOWN = 200           -- bytes of a scan error at debug (S259-16)
M.SHADOW_CAPPED = "(too many files to check)"   -- the s=1 path past a cap
M.SHADOW_FAILED = "(the check failed)"          -- the s=1 path when it threw
-- c (TASK-287): what is hashed, and its bounds.
M.C_ROOT_FILES = { "conf.lua", "features.lua", "log_levels_release.lua", "main_globals.lua" }
M.C_DIR_PATTERNS = { "^kr%d$", "^kr%d%-desktop$", "^all$", "^all%-desktop$", "^lib$" }
-- W17A (SH-R14): mod data files hashed into c as well, so two dev (unpinned)
-- builds with different shop item tables cannot pass check(). Skipped while
-- absent, the same rule as C_ROOT_FILES.
M.C_MOD_FILES = { "mod/content/shop_catalog.lua", "mod/content/shop_kro_atlas.lua" }
M.C_MAX_FILES = 2048              -- the 2026 exes hold 310-326
M.C_MAX_BYTES = 32 * 1024 * 1024  -- they hold 5.7-6.9 MB
M.C_MAX_SCAN = 8192               -- directory entries looked at, at most
M.C_STEP_S = 0.004                -- hashing time per transport.update
M.C_SLICE = 65536                 -- bytes hashed between two clock reads
M.CS_MAX_NAME = 32
M.CS_MAX_BYTES = 4 * 1024 * 1024  -- the custom_script file, hashed up to this
M.CS_UNKNOWN = "!unknown"
M.C_FAILED = "!failed"            -- c when the hash threw: never matches (S287-3)
M.X_NOT_READY = "!not-ready"      -- x before the loader's install ran (fails valid)
M.X_UNKNOWN = "!unknown"          -- x our loader gave in a bad shape: never matches
M.MAX_X_LEN = 16                  -- "kr2#" + 12 hex
M.MAX_CS_LEN = M.CS_MAX_NAME + 1 + 12
-- set (TASK-388): campaign bits in release order (fuse.lua BITS), the mask,
-- and the bit whose content id is x.
M.SET_CAMPAIGNS = { { id = "kr2", bit = 1 }, { id = "kr3", bit = 2 } }
M.SET_MAX = 3
M.SET_X_BIT = 1
M.SET_X_ID = "kr2"
-- TASK-616: x's game part for a set with Origins and no Frontiers
-- (xgame_loader towers_id, its TOWERS_ID_GAME).
M.TOWERS_X_ID = "kr1"
-- o (TASK-509): the Origins bit, its id, and the files hashed, in order.
M.SET_O_BIT = 2
M.SET_O_ID = "kr3"
M.O_FILES = {
  "kro/_assets/kr3-desktop/images/fullhd/go_towers.lua",
  "kro/_assets/kr3-desktop/images/fullhd/gui_common.lua",
  -- TASK-603 (S603-1): the blade pass's portrait atlas, both sizes.
  "kro/_assets/kr3-desktop/images/fullhd/gui_portraits.lua",
  "kro/_assets/kr3-desktop/images/ipad/go_towers.lua",
  "kro/_assets/kr3-desktop/images/ipad/gui_common.lua",
  "kro/_assets/kr3-desktop/images/ipad/gui_portraits.lua",
  "kro/_assets/kr3-desktop/sounds/sounds.lua",
  "kro/kr3/game_scripts.lua",
  "kro/kr3/game_templates.lua",
  -- TASK-510 (S509-1): add_menus' wheels, the sound ids extra.lua adds and
  -- the source groups settings.lua names.
  "kro/kr3/data/tower_menus_data.lua",
  "kro/_assets/kr3-desktop/sounds/extra.lua",
  "kro/_assets/kr3-desktop/sounds/settings.lua",
  -- TASK-603: the rest of the Origins tower loader's pass (xgame_loader
  -- M.ORIGINS: the blade in KR1 and Frontiers levels), read through the
  -- same allowlist.
  "kro/all/components.lua",
  "kro/all/templates.lua",
  "kro/kr3/data/game_animations.lua",
  -- TASK-617: the arcane archer's decals (its arrows' miss decals, the
  -- burst's ground), both sizes.
  "kro/_assets/kr3-desktop/images/fullhd/go_decals.lua",
  "kro/_assets/kr3-desktop/images/ipad/go_decals.lua",
}
M.O_MAX_BYTES = 2 * 1024 * 1024   -- per file (xgame.MAX_CHUNK_BYTES)
M.O_UNKNOWN = "!unknown"          -- o with no reader or a failed hash: never matches
-- xs (TASK-436a): the cross-game hero sets this side has loaded
-- (xgame_loader.set_list(), e.g. "alric"), sent beside the fields in
-- p2p_hello / p2p_welcome but not one of them: never compared by check(),
-- never refuses a join (a peer without a set only greys that hero out in
-- the lobby). Both sides send only, and keep only, names of their own
-- xgame_heroes.ROSTER sets, at most XS_MAX, one each.
-- TASK-443v: 48 holds the 16 Frontiers sets plus every Origins hero with
-- room. Work stays O(XS_MAX) table lookups (a longer list is refused on one
-- index), and a pid-less hello is decoded only up to
-- transport.HANDSHAKE_DECODE_MAX (2048 B): 48 names of 24 characters make a
-- 1.5 KB hello, so an honest full list still gets through.
M.XS_MAX = 48
-- fps (TASK-460): the game's fps setting, DRAW_FPS. The 2026 game takes the
-- tick length from it (main_utils.lua apply_params: TICK_LENGTH = 1 /
-- DRAW_FPS; game:init and game:restart hand TICK_LENGTH to simulation:init,
-- and klove.animation_db copies it at load). The settings screen offers 60
-- and 30 (all-desktop/screen_settings.lua:301-311). Sent beside the fields
-- in p2p_hello / p2p_welcome like xs, never compared by check(), never
-- refuses a join: an accepted joiner takes the host's value (follow_fps),
-- so its next level steps at the host's tick length. The integer goes on
-- the wire, not 1 / fps, so both sides divide to the same double. Only the
-- settings screen's own values count (S460-2); anything else is ignored.
M.FPS_VALUES = { [30] = true, [60] = true }
M.ANIM_DB = "klove.animation_db"
-- ru (TASK-710 spec 3.2): the ruleset, "okr" (One Kingdom Rebalanced, the
-- default) or "classic" (Classic Co-op), read live from mod/coop/fuse.lua
-- (ruleset_id) through package.loaded only; okr without fuse. One of the
-- fields (not `rs`: a host_authority packet field). check() refuses any other
-- value, a missing one too, as "bad"; two valid values never refuse: the
-- host's is the session's, the accepted joiner adopts it (follow_host,
-- through mod/coop/classic_rules.adopt, else fuse.set_ruleset) and gets its
-- own back in restore_session. Never written to the settings file.
M.RULESET_DEFAULT = "okr"
M.RULESET_NAMES = { okr = "One Kingdom Rebalanced", classic = "Classic Co-op" }

-- Reason codes, from the joiner's side.
M.REASONS = {
  bad = true,      -- a field is missing or the wrong shape
  shadow = true,   -- the joiner has shadow files
  host_shadow = true, -- the host has shadow files
  older = true,    -- builds differ and the joiner's v is lower
  newer = true,    -- builds differ and the joiner's v is higher
  game = true,     -- g differs
  build = true,    -- b differs (same or non-release v)
  addons = true,   -- a differs
  content = true,  -- c differs: the game's own files (another mod in the exe)
  custom_script = true, -- cs differs, or a side runs one it can't hash
  -- TASK-388 (J2), sent as "missing=kr2,kr3" / "version=kr2": the joiner
  -- lacks a campaign of the host's set, or its content id differs.
  missing = true,
  version = true,
  -- W15d fix-now 1 (TASK-710): a Classic joiner lacks an okr host's set
  -- because Classic boots without the One Kingdom content (fuse
  -- campaign_joined is off, version_check caches set/x/o at boot), so
  -- adopting the host's ru at the handshake can't load it. Named, not
  -- "missing=": the fix is the joiner's Ruleset setting, then a restart.
  ruleset = true,
}
M.RULESET_REFUSAL_TEXT = "Your friend plays One Kingdom Rebalanced and you started in "
  .. "Classic Co-op.\nSwitch Ruleset to One Kingdom in the Launcher Settings, then start again."

--------------------------------------------------------------------------------
-- Field shapes
--------------------------------------------------------------------------------

local function valid_v(v)
  return type(v) == "string" and #v >= 1 and #v <= M.MAX_V_LEN
    and v:match("^[%w%.%-]+$") ~= nil
end

local function valid_hash(h)
  if h == M.UNPINNED then return true end
  return type(h) == "string" and #h == M.HASH_LEN and h:match("^[0-9a-f]+$") ~= nil
end

local function valid_a(a)
  return type(a) == "string" and #a <= M.MAX_A_LEN
    and (a == "" or a:match("^[%w%-%.@#,]+$") ~= nil)
end

local function valid_s(s)
  return s == "0" or s == "1"
end

local function valid_c(c)
  if c == M.C_FAILED then return true end
  return type(c) == "string" and #c == M.HASH_LEN and c:match("^[0-9a-f]+$") ~= nil
end

local function valid_cs_name(n)
  return type(n) == "string" and #n >= 1 and #n <= M.CS_MAX_NAME
    and n:match("^[%a_][%w_%.%-]*$") ~= nil
end

local function valid_cs(cs)
  if cs == "" or cs == M.CS_UNKNOWN then return true end
  if type(cs) ~= "string" or #cs > M.MAX_CS_LEN then return false end
  local name, h = cs:match("^(.+)#(%x+)$")
  return valid_cs_name(name) and valid_c(h)
end

-- x: "", X_UNKNOWN, or "kr<digit>#<12 lowercase hex>".
local function valid_x(x)
  if x == "" or x == M.X_UNKNOWN then return true end
  return type(x) == "string" and #x <= M.MAX_X_LEN and x:match("^kr%d#[0-9a-f]+$") ~= nil
    and #x == 4 + M.HASH_LEN
end

-- o: nil, "", O_UNKNOWN, or "kr3#<12 lowercase hex>".
local function valid_o(o)
  if o == nil or o == "" or o == M.O_UNKNOWN then return true end
  return type(o) == "string" and #o == #M.SET_O_ID + 1 + M.HASH_LEN
    and o:match("^" .. M.SET_O_ID .. "#[0-9a-f]+$") ~= nil
end

-- ru: exactly "okr" or "classic" (a string compare: no other type passes).
local function valid_ru(ru)
  return ru == "okr" or ru == "classic"
end
M.valid_ru = valid_ru

-- The name part of a valid cs ("" for none, nil for CS_UNKNOWN), for messages.
function M.cs_name(cs)
  if not valid_cs(cs) or cs == M.CS_UNKNOWN then return nil end
  return cs == "" and "" or cs:match("^(.+)#")
end

-- set: an integer 0..SET_MAX (NaN and inf fail the range).
local function valid_set(set)
  return type(set) == "number" and set >= 0 and set <= M.SET_MAX and set == math.floor(set)
end

local function has_bit(set, b)
  return bit.band(set, b) ~= 0
end

-- TASK-616: x (valid_x) for set (valid_set): "" or X_UNKNOWN with any set,
-- else the content id of a set with Frontiers ("kr2#") or the towers id of
-- one with Origins and no Frontiers ("kr1#"); a set with neither sends "".
local function x_fits(x, set)
  if x == "" or x == M.X_UNKNOWN then return true end
  local game = x:match("^(%w+)#")
  if has_bit(set, M.SET_X_BIT) then return game == M.SET_X_ID end
  return has_bit(set, M.SET_O_BIT) and game == M.TOWERS_X_ID
end

-- True when t holds v, b, g, a, s, c, cs, x and set of the right shapes, and
-- x fits the set (TASK-388, TASK-616), and o, when there, has its shape
-- (TASK-509).
function M.valid(t)
  return type(t) == "table" and valid_v(t.v) and valid_hash(t.b) and valid_hash(t.g)
    and valid_a(t.a) and valid_s(t.s) and valid_c(t.c) and valid_cs(t.cs) and valid_x(t.x)
    and valid_set(t.set) and x_fits(t.x, t.set) and valid_o(t.o)
end

-- "1.2.3" -> {1, 2, 3}, each part at most MAX_SEMVER_PART_DIGITS digits; else nil.
local function semver(v)
  if type(v) ~= "string" then return nil end
  local x, y, z = v:match("^(%d+)%.(%d+)%.(%d+)$")
  if not x then return nil end
  local n = M.MAX_SEMVER_PART_DIGITS
  if #x > n or #y > n or #z > n then return nil end
  return { tonumber(x), tonumber(y), tonumber(z) }
end
M.semver = semver

-- -1, 0 or 1 for release versions a and b; nil when either isn't one.
local function compare_semver(a, b)
  local pa, pb = semver(a), semver(b)
  if not pa or not pb then return nil end
  for i = 1, 3 do
    if pa[i] < pb[i] then return -1 end
    if pa[i] > pb[i] then return 1 end
  end
  return 0
end

--------------------------------------------------------------------------------
-- Our own fields
--------------------------------------------------------------------------------

local cached = nil

-- First save-folder file that shadows the mod, or nil. Paths are relative to
-- the save folder (never the folder itself: info lines go to the peer).
-- SHADOW_CAPPED when mod/ has more than MAX_SHADOW_SCAN entries (S259-12).
local function find_shadow()
  local fs = love and love.filesystem
  if type(fs) ~= "table" or type(fs.getRealDirectory) ~= "function"
      or type(fs.getSaveDirectory) ~= "function" then
    return nil
  end
  local save = fs.getSaveDirectory()
  if type(save) ~= "string" or save == "" then return nil end
  local function in_save(path)
    local ok, dir = pcall(fs.getRealDirectory, path)
    return ok and dir == save
  end
  for _, name in ipairs(M.SHADOW_TOP_FILES) do
    if fs.isFile(name) and in_save(name) then return name end
  end
  if not fs.isDirectory(M.SHADOW_ROOT) then return nil end
  local seen = 0
  local stack = { M.SHADOW_ROOT }
  while #stack > 0 do
    local dir = stack[#stack]
    stack[#stack] = nil
    local items = fs.getDirectoryItems(dir) or {}
    table.sort(items)
    for _, item in ipairs(items) do
      seen = seen + 1
      if seen > M.MAX_SHADOW_SCAN then
        log("VERSION shadow scan stopped at %d mod/ entries", M.MAX_SHADOW_SCAN)
        return M.SHADOW_CAPPED
      end
      local path = dir .. "/" .. item
      if fs.isDirectory(path) then
        stack[#stack + 1] = path
      elseif in_save(path) then
        return path
      end
    end
  end
  return nil
end

-- Test mode only: the autotest config can claim another b or v (the rig's
-- "wrong build" and "older version" cases). runner.cfg exists only in
-- autotest runs.
local function test_overrides(f)
  local runner = package.loaded["mod.autotest.runner"]
  local cfg = type(runner) == "table" and runner.cfg or nil
  if type(cfg) ~= "table" then return end
  if cfg.fake_build_id ~= nil then
    if valid_hash(cfg.fake_build_id) then
      f.b = cfg.fake_build_id
      log("VERSION test override b=%s", f.b)
    else
      log("VERSION test override fake_build_id ignored (not 12 hex)")
    end
  end
  if cfg.fake_version ~= nil then
    if valid_v(cfg.fake_version) then
      f.v = cfg.fake_version
      log("VERSION test override v=%s", f.v)
    else
      log("VERSION test override fake_version ignored (bad shape)")
    end
  end
end

--------------------------------------------------------------------------------
-- c and cs (TASK-287)
--------------------------------------------------------------------------------

local byte, bxor, lshift, tobit, tohex = string.byte, bit.bxor, bit.lshift, bit.tobit, bit.tohex
local FNV_BASIS, SDBM_BASIS = tobit(2166136261), 0

-- The two lanes over s[i..j]. FNV-1a's prime 16777619 = 2^24 + 403, so the
-- product is exact in doubles before tobit wraps it.
local function mix(h1, h2, s, i, j)
  for k = i, j do
    local b = byte(s, k)
    h1 = bxor(h1, b)
    h1 = tobit(lshift(h1, 24) + h1 * 403)
    h2 = tobit(b + lshift(h2, 6) + lshift(h2, 16) - h2)
  end
  return h1, h2
end

local function hex12(h1, h2)
  return tohex(h1, 8) .. tohex(h2, 4)
end

-- 12 hex of one string (tests, and the custom_script file).
function M.hash_string(s)
  local h1, h2 = mix(FNV_BASIS, SDBM_BASIS, s, 1, #s)
  return hex12(h1, h2)
end

local function clock()
  local t = love and love.timer
  if type(t) == "table" and type(t.getTime) == "function" then return t.getTime() end
  return os.clock()
end

-- The sorted list of game .lua files to hash, and the entries looked at.
local function content_files(fs)
  local files, seen = {}, 0
  for _, name in ipairs(M.C_ROOT_FILES) do
    if fs.isFile(name) then files[#files + 1] = name end
  end
  for _, name in ipairs(M.C_MOD_FILES) do
    if fs.isFile(name) then files[#files + 1] = name end
  end
  local tops = fs.getDirectoryItems("") or {}
  table.sort(tops)
  local stack = {}
  for i = #tops, 1, -1 do
    for _, pat in ipairs(M.C_DIR_PATTERNS) do
      if tops[i]:match(pat) and fs.isDirectory(tops[i]) then
        stack[#stack + 1] = tops[i]
        break
      end
    end
  end
  while #stack > 0 and seen < M.C_MAX_SCAN do
    local dir = stack[#stack]
    stack[#stack] = nil
    local items = fs.getDirectoryItems(dir) or {}
    table.sort(items)
    for i = #items, 1, -1 do
      seen = seen + 1
      if seen > M.C_MAX_SCAN then break end
      local path = dir .. "/" .. items[i]
      if fs.isDirectory(path) then
        stack[#stack + 1] = path
      elseif path:sub(-4) == ".lua" then
        files[#files + 1] = path
      end
    end
  end
  table.sort(files)
  return files, seen
end

-- S259-10: the sorted .lua files under _assets in the merged view, each
-- one's real directory (path -> dir), and the entries walked; nil when more
-- than ASSET_MAX_SCAN of the entries are in the save folder. An entry is
-- walked whenever it lists anything, not by isDirectory: PhysFS answers that
-- from the first layer, so a save-folder file named like an exe folder says
-- false while the folder still lists (and loads) the exe's files (S259-14).
local function asset_files(fs, save)
  local files, dirs, seen, in_save = {}, {}, 0, 0
  local stack = { { M.ASSET_ROOT, fs.getDirectoryItems(M.ASSET_ROOT) or {} } }
  while #stack > 0 do
    local dir, items = stack[#stack][1], stack[#stack][2]
    stack[#stack] = nil
    for _, item in ipairs(items) do
      seen = seen + 1
      local path = dir .. "/" .. item
      local ok, real = pcall(fs.getRealDirectory, path)
      if ok and real == save then
        in_save = in_save + 1
        if in_save > M.ASSET_MAX_SCAN then return nil, nil, seen end
      end
      local below = fs.getDirectoryItems(path) or {}
      if #below > 0 then
        stack[#stack + 1] = { path, below }
      elseif path:sub(-4) == ".lua" then
        files[#files + 1] = path
        dirs[path] = ok and real or nil
      end
    end
  end
  table.sort(files)
  return files, dirs, seen
end

-- S259-9: the require path's templates in order ({pre, post} around the ?),
-- each once.
local function require_templates(fs)
  local path = nil
  if type(fs.getRequirePath) == "function" then
    local ok, p = pcall(fs.getRequirePath)
    if ok and type(p) == "string" then path = p end
  end
  local out, seen = {}, {}
  for t in (path or M.REQUIRE_PATH):gmatch("[^;]+") do
    local pre, post = t:match("^([^?]*)%?([^?]*)$")
    if pre and not seen[t] then
      seen[t] = true
      out[#out + 1] = { pre = pre, post = post }
    end
  end
  return out
end

-- S259-9..12: first save-folder file that require (or the atlas loader)
-- runs instead of a game module's own copy, or nil (relative path). The save
-- folder is searched before the exe and the require path starts with "?.lua"
-- (main.lua:84, 272), so a root director.lua replaces all/director.lua, and
-- c, which reads only the game's own paths, can't see it. Looked up, for
-- each file c lists and each .lua under _assets (S259-10), every earlier
-- template's file of the same name; for SHADOW_EXTRA_MODULES (S259-11),
-- every template's. A .lua under _assets that is itself in the save folder
-- counts too (lib/klove/image_db.lua:377-383 runs atlas files by path), and
-- so does an extra module already in package.loaded (debug_eval runs at
-- main.lua:3, before the save folder is ours to look at). Past
-- MAX_MODULE_LOOKUPS or ASSET_MAX_SCAN: SHADOW_CAPPED (S259-12). The
-- custom_script file is cs's. t0: clock() when the shadow step began.
local function find_module_shadow(t0)
  local fs = love and love.filesystem
  if type(fs) ~= "table" or type(fs.getRealDirectory) ~= "function"
      or type(fs.getSaveDirectory) ~= "function" or type(fs.getDirectoryItems) ~= "function" then
    return nil
  end
  local save = fs.getSaveDirectory()
  if type(save) ~= "string" or save == "" then return nil end
  local main_t = rawget(_G, "main")
  local params = type(main_t) == "table" and main_t.params or nil
  local cs_name = type(params) == "table" and params.custom_script or nil
  local cs_base = valid_cs_name(cs_name) and cs_name:gsub("%.", "/") or nil
  local function exempt(path)
    if cs_base and (path == cs_base .. ".lua" or path == cs_base .. "/init.lua") then
      return true
    end
    for _, pat in ipairs(M.SHADOW_EXEMPT) do
      if path:match(pat) then return true end
    end
    return false
  end
  local templates = require_templates(fs)
  -- The exe's own files resolve where main.lua does (mod/init.lua's loader
  -- guard and tools/stub/main.lua use the same reference). Unknown: count all.
  local rok, exe = pcall(fs.getRealDirectory, "main.lua")
  exe = rok and exe or nil
  local looked, extra, done = 0, 0, {}
  -- path, SHADOW_CAPPED, or nil: one lookup, counted toward the cap when
  -- `counted` (the source is one of the exe's own files).
  local function look(cand, counted)
    if done[cand] then return nil end
    done[cand] = true
    if counted then
      looked = looked + 1
      if looked > M.MAX_MODULE_LOOKUPS then return M.SHADOW_CAPPED end
    else
      extra = extra + 1
    end
    if exempt(cand) or not fs.isFile(cand) then return nil end
    local ok, dir = pcall(fs.getRealDirectory, cand)
    if ok and dir == save then return cand end
    return nil
  end
  -- look() over every earlier template's file for the module at path, whose
  -- real directory is src.
  local function look_before(path, src)
    local counted = exe == nil or src == exe
    for i, t in ipairs(templates) do
      local name = path:sub(#t.pre + 1, #path - #t.post)
      if name ~= "" and not name:find(".", 1, true) and path:sub(1, #t.pre) == t.pre
          and (t.post == "" or path:sub(-#t.post) == t.post) then
        for j = 1, i - 1 do
          local hit = look(templates[j].pre .. name .. templates[j].post, counted)
          if hit then return hit end
        end
      end
    end
    return nil
  end
  local hit = nil
  for _, path in ipairs((content_files(fs))) do
    local ok, src = pcall(fs.getRealDirectory, path)
    hit = look_before(path, ok and src or nil)
    if hit then break end
  end
  for _, name in ipairs(M.SHADOW_EXTRA_MODULES) do
    if hit then break end
    if name == M.SHADOW_PRELOADED and package.loaded[name] ~= nil then
      hit = name .. " (already loaded)"
      break
    end
    for _, t in ipairs(templates) do
      hit = look(t.pre .. name .. t.post, true)
      if hit then break end
    end
  end
  local entries = 0
  if not hit then
    local assets, dirs
    assets, dirs, entries = asset_files(fs, save)
    if not assets then
      log("VERSION shadow scan stopped at %d save-folder _assets entries", M.ASSET_MAX_SCAN)
      return M.SHADOW_CAPPED
    end
    for _, path in ipairs(assets) do
      if dirs[path] == save then
        hit = path
      else
        hit = look_before(path, dirs[path])
      end
      if hit then break end
    end
  end
  if hit == M.SHADOW_CAPPED then
    log("VERSION module shadow scan stopped at %d lookups", M.MAX_MODULE_LOOKUPS)
  elseif not hit then
    log("VERSION module shadow scan: %d lookups, %d for addon files, %d _assets entries, "
      .. "%.0f ms", looked, extra, entries, (clock() - t0) * 1000)
  end
  return hit
end

-- S259-13: love's boot identity folder, <appdata>/<exe name without its
-- extension> (love's boot.lua, fused), or nil.
local function boot_dir(fs)
  for _, f in ipairs({ "getAppdataDirectory", "getSource", "isFused" }) do
    if type(fs[f]) ~= "function" then return nil end
  end
  local ok_f, fused = pcall(fs.isFused)
  local ok_a, appdata = pcall(fs.getAppdataDirectory)
  local ok_s, src = pcall(fs.getSource)
  if not (ok_f and fused and ok_a and ok_s) or type(appdata) ~= "string"
      or type(src) ~= "string" then
    return nil
  end
  local leaf = src:match("([^/\\]+)$")
  leaf = leaf and leaf:gsub("^%.+", ""):gsub("%.[^%.]+$", ""):gsub("%.", "_")
  if not leaf or leaf == "" or appdata == "" then return nil end
  return appdata .. "/" .. leaf
end

-- S259-13: first BOOT_MODULES file in the boot identity folder, under any
-- require template (that folder is searched before the exe, so the exe's
-- own path counts too), as BOOT_LABEL .. relative path, or nil. Read only.
-- Names: BOOT_MODULES, then every other package.loaded name (S259-18: the
-- stub runs mod/init.lua inside require("main"), so whatever loaded during
-- boot is in there), at most BOOT_MAX_NAMES. One fixed-text info line either
-- way, never the path (WARDEN-179 r11). io.open is the C runtime's fopen,
-- which can't open a UTF-8 path with non-ASCII bytes, so such a profile is
-- skipped with the same line (S259-19).
local function find_boot_shadow()
  local fs = love and love.filesystem
  local dir = type(fs) == "table" and type(io) == "table" and type(io.open) == "function"
    and boot_dir(fs) or nil
  if not dir or dir:find("[\128-\255]") then
    log("VERSION boot folder probe skipped (no boot folder or path not openable)")
    return nil
  end
  local names, seen, loaded = {}, {}, {}
  for _, name in ipairs(M.BOOT_MODULES) do
    seen[name] = true
    names[#names + 1] = name
  end
  for name in pairs(package.loaded) do
    if type(name) == "string" and not seen[name] and name:match("^[%w_.]+$")
        and name:sub(1, 4) ~= "mod." then
      loaded[#loaded + 1] = name
    end
  end
  table.sort(loaded)
  for i = 1, math.min(#loaded, M.BOOT_MAX_NAMES - #names) do names[#names + 1] = loaded[i] end
  local t0, opens, hit = clock(), 0, nil
  -- S259-20: no template that climbs out or names a drive, and no Windows
  -- device name as a path part (fopen("con.lua") opens the console).
  local templates = {}
  for _, t in ipairs(require_templates(fs)) do
    local s = t.pre .. t.post
    if not s:find("..", 1, true) and not s:find(":", 1, true) then
      templates[#templates + 1] = t
    end
  end
  local function device(base)
    for part in base:gmatch("[^/]+") do
      local p = part:lower()
      if p == "con" or p == "prn" or p == "aux" or p == "nul" or p:match("^com[1-9]$")
          or p:match("^lpt[1-9]$") then
        return true
      end
    end
    return false
  end
  for _, name in ipairs(names) do
    local base = name:gsub("%.", "/")
    for _, t in ipairs(device(base) and {} or templates) do
      local rel = t.pre .. base .. t.post
      opens = opens + 1
      local ok, f = pcall(io.open, dir .. "/" .. rel, "rb")
      if ok and f then
        pcall(f.close, f)
        hit = M.BOOT_LABEL .. rel
        break
      end
    end
    if hit then break end
  end
  log("VERSION boot folder probe: %d names%s, %d opens, %.0f ms", #names,
    #M.BOOT_MODULES + #loaded > #names and " (capped)" or "", opens, (clock() - t0) * 1000)
  return hit
end

local job = nil   -- the c computation: {files, i, data, pos, h1, h2, bytes, spent, done, c}

local function job_start()
  local fs = love and love.filesystem
  job = { files = {}, i = 1, pos = 1, h1 = FNV_BASIS, h2 = SDBM_BASIS, bytes = 0,
    spent = 0, n = 0, capped = false }
  if type(fs) ~= "table" or type(fs.getDirectoryItems) ~= "function" then
    job.done, job.c = true, hex12(job.h1, job.h2)
    log("VERSION c: no love.filesystem, empty content hash")
    return
  end
  local t0 = clock()
  local ok, files, seen = pcall(content_files, fs)
  if not ok then
    log("VERSION c: the file list could not be read")
    files, seen = {}, 0
  end
  job.fs, job.files, job.seen = fs, files, seen
  job.spent = clock() - t0
end

-- Hashes until `budget` seconds have passed (nil: to the end). Bounded by
-- C_MAX_FILES and C_MAX_BYTES; a cut is hashed in, so both sides agree.
local function job_run(budget)
  local t0 = clock()
  local h1, h2 = job.h1, job.h2
  while not job.done do
    local data = job.data
    if not data then
      local path = job.files[job.i]
      if not path or job.n >= M.C_MAX_FILES or job.bytes >= M.C_MAX_BYTES then
        job.capped = path ~= nil or job.cut == true
        if job.capped then h1, h2 = mix(h1, h2, "\0!cap\0", 1, 6) end
        job.done = true
        break
      end
      -- The size first, and never more than the cap left read (S287-1).
      local room = M.C_MAX_BYTES - job.bytes
      local sok, size = pcall(job.fs.getSize, path)
      if not sok or type(size) ~= "number" or size < 0 or size ~= math.floor(size) then
        size = nil
      end
      local want = size and math.min(size, room) or room
      local read = nil
      if want > 0 then
        local ok, got = pcall(job.fs.read, path, want)
        if ok and type(got) == "string" then read = got:sub(1, want) end
      end
      local mark
      if size then
        mark = (read or size == 0) and tostring(size) or "!unread"
      else
        mark = read and ("~" .. #read) or "!unread"   -- no size: what was read
      end
      local head = path .. "\0" .. mark .. "\0"
      h1, h2 = mix(h1, h2, head, 1, #head)
      job.n = job.n + 1
      job.i = job.i + 1
      if read and #read > 0 then
        job.data, job.pos = read, 1
        job.bytes = job.bytes + #read
      end
      if (size and size > room) or (not size and read and #read >= room) then
        job.bytes, job.cut = M.C_MAX_BYTES, true   -- cut: the next file is the cap
      end
      -- Empty and unread files count against the frame budget too (S287-1).
      if not job.data and budget and clock() - t0 >= budget then break end
    else
      local j = math.min(#data, job.pos + M.C_SLICE - 1)
      h1, h2 = mix(h1, h2, data, job.pos, j)
      job.pos = j + 1
      if job.pos > #data then job.data = nil end
      if budget and clock() - t0 >= budget then break end
    end
  end
  job.h1, job.h2 = h1, h2
  job.spent = job.spent + (clock() - t0)
  if job.done and not job.c then
    job.c = hex12(h1, h2)
    log("VERSION c=%s: %d files, %d bytes, %.0f ms%s", job.c, job.n, job.bytes,
      job.spent * 1000, job.capped and " (capped)" or "")
  end
end

-- Per frame (transport.update): a slice of the c hash, after love.load.
-- A slice that throws drops the half-done job (its lanes were not saved),
-- so the next call starts over (S287-3).
function M.step()
  if job and job.done then return end
  local ad = package.loaded["mod.coop.addons"]
  if type(ad) == "table" and ad._installed and not ad.off and not ad.ran then return end
  if not job then job_start() end
  if not job.done then
    local ok, err = pcall(job_run, M.C_STEP_S)
    if not ok then
      job = nil
      error(err, 0)
    end
  end
end

-- c, finishing the hash now when the frames have not yet. C_FAILED (never
-- matches) when the hash throws (S287-3).
function M.content_hash()
  if not job then job_start() end
  if not job.done then
    local ok = pcall(job_run, nil)
    if not ok then
      job = nil
      log("VERSION c: the hash failed; joins are refused as content")
      return M.C_FAILED
    end
  end
  return job.c
end

-- The cs field: the game's custom_script (tools/game_src/main.lua:392-399).
local function custom_script_cs()
  local main_t = rawget(_G, "main")
  local params = type(main_t) == "table" and main_t.params or nil
  local name = type(params) == "table" and params.custom_script or nil
  local running = rawget(_G, "custom_script") ~= nil
  if name == nil then
    if running then log("VERSION cs: a custom_script runs with no name in settings") end
    return running and M.CS_UNKNOWN or ""
  end
  if not valid_cs_name(name) then
    log("VERSION cs: the custom_script name has a shape this build can't send")
    return M.CS_UNKNOWN
  end
  local fs = love and love.filesystem
  if type(fs) ~= "table" then return M.CS_UNKNOWN end
  local base = name:gsub("%.", "/")
  for _, path in ipairs({ base .. ".lua", base .. "/init.lua" }) do
    local ok, is = pcall(fs.isFile, path)
    if ok and is then
      local rok, data = pcall(fs.read, path, M.CS_MAX_BYTES + 1)   -- S287-1
      if rok and type(data) == "string" then
        if #data > M.CS_MAX_BYTES then data = data:sub(1, M.CS_MAX_BYTES) .. "\0!cap" end
        return name .. "#" .. M.hash_string(data)
      end
    end
  end
  log("VERSION cs: custom_script %s is not a file the game can read", name)
  return M.CS_UNKNOWN
end
M._custom_script_cs = custom_script_cs

-- The a field from mod/coop/addons.lua (TASK-259). Returns a, final. Fails
-- closed: until love.load has returned and the addon step ran (addons.ran)
-- it is A_NOT_READY, and a rules_string that errors or isn't a valid a is
-- A_INVALID. Both fail valid_a, so a join is refused as "bad" both ways and
-- never compared as "". With no addon loader, or addons off this session,
-- nothing is mounted: "".
M.A_NOT_READY = "!not-ready"
M.A_INVALID = "!invalid"

local function addons_a()
  local ad = package.loaded["mod.coop.addons"]
  if type(ad) ~= "table" then
    local ok, mod = pcall(require, "mod.coop.addons")
    ad = ok and type(mod) == "table" and mod or nil
  end
  if not ad or ad.off or not ad._installed then return "", true end
  if not ad.ran then return M.A_NOT_READY, false end
  local ok, a = pcall(ad.rules_string)
  if ok and valid_a(a) then return a, true end
  log("VERSION a refused: the Rules addon list %s", ok and "has a bad shape or is too long"
    or "could not be read")
  return M.A_INVALID, true
end

-- TASK-616: the loader instances after the module (xgame_loader
-- instances()[2..], each a source game's towers: .GAME "kr3" the blade,
-- "kr1" the paladin), at most INSTANCES_MAX; {} without a loader or on error.
-- Second value (TASK-616 r2, S616-4): true when the list is not known in
-- full (instances() threw or gave no table, or more than INSTANCES_MAX):
-- our x and o then never match (fail closed at the join).
M.INSTANCES_MAX = 8
local function loader_instances(l)
  local out = {}
  if type(l) ~= "table" or type(l.instances) ~= "function" then return out, false end
  local ok, list = pcall(l.instances)
  if not ok or type(list) ~= "table" then return out, true end
  for i = 2, M.INSTANCES_MAX + 1 do
    local inst = list[i]
    if type(inst) ~= "table" then break end
    out[#out + 1] = inst
  end
  return out, list[M.INSTANCES_MAX + 2] ~= nil
end

-- TASK-616: the set bit of a campaign id (SET_CAMPAIGNS), nil for any other
-- (KR1, the home game, is in every session).
local function campaign_bit(id)
  for _, e in ipairs(M.SET_CAMPAIGNS) do
    if e.id == id then return e.bit end
  end
  return nil
end

-- TASK-616 r2 (S616-1, S616-3): x ("" included) must name every ported
-- tower live on our side, else it is X_UNKNOWN (check: a host with it
-- admits nobody). The module: a content id. An instance of a campaign: Origins
-- only (the blade), in our set: o names it (mix_towers) for every host that
-- keeps it; a host without Origins turns it off (loader_follow). The paladin (no
-- campaign bit): a content id's fold (xgame_loader fold_kr1_id) when our set
-- holds Frontiers (a KR1 + Frontiers host compares x only), else Origins
-- (o); in a set of none it has no level to show in.
-- So "" means: no tower that the set's other fields don't name.
local function x_names_towers(l, id, set)
  local insts, unknown = loader_instances(l)
  if unknown then return false end
  local fold = has_bit(set, M.SET_X_BIT) and id ~= ""
  if l.enabled == true and not fold then return false end
  for _, inst in ipairs(insts) do
    if inst.enabled == true then
      local b = campaign_bit(inst.GAME)
      if b and not (b == M.SET_O_BIT and has_bit(set, b)) then return false end
      if not b and set ~= 0
          and not (fold or has_bit(set, M.SET_O_BIT) and not has_bit(set, M.SET_X_BIT)) then
        return false
      end
    end
  end
  return true
end

local function x_checked(l, id, set)
  if x_names_towers(l, id, set) then return id, true end
  log("VERSION x: a ported tower is live that x doesn't name; joins are refused")
  return M.X_UNKNOWN, true
end

-- The x field for our set and whether it is final (see the header).
-- TASK-616: content_id() with Frontiers, towers_id() with Origins only.
local function xgame_x(set)
  local loader = package.loaded["mod.content.xgame_loader"]
  if type(loader) ~= "table" then return "", true end
  if loader.installed ~= true then return M.X_NOT_READY, false end
  local get = nil
  if has_bit(set, M.SET_X_BIT) then get = loader.content_id
  elseif has_bit(set, M.SET_O_BIT) then get = loader.towers_id
  else return x_checked(loader, "", set) end
  local ok, id = pcall(get)
  if ok and valid_x(id) and id ~= M.X_UNKNOWN and x_fits(id, set) then
    return x_checked(loader, id, set)
  end
  log("VERSION x: the cross-game content id has a shape this build can't send")
  return M.X_UNKNOWN, true
end
M._xgame_x = xgame_x

-- Each of files read through read(path, max) (its allowlist checks every
-- name), mixed as path "\0" size or "!unread" "\0" bytes. Returns h1, h2 and
-- how many were read.
local function mix_files(h1, h2, read, files, max)
  local n = 0
  for _, path in ipairs(files) do
    local rok, data = pcall(read, path, max)
    if not (rok and type(data) == "string") then data = nil end
    local head = path .. "\0" .. (data and tostring(#data) or "!unread") .. "\0"
    h1, h2 = mix(h1, h2, head, 1, #head)
    if data then
      h1, h2 = mix(h1, h2, data, 1, #data)
      n = n + 1
    end
  end
  return h1, h2, n
end

-- TASK-616 r2 (S616-1, S616-2): the towers part of o, mixed after O_FILES
-- when an instance is live: each live loader instance's GAME and id
-- (sorted), then with the KR1 instance (the paladin) live, the loader's
-- kr1_id_files through xgame.kr1_read (the files its fold reads). So o
-- names the blade's and the paladin's outcome whenever a set holds Origins,
-- two games or three. Nothing live: o as before. Throws (o O_UNKNOWN) when
-- the instance list is not known in full or the KR1 files can't be listed.
M.KR1_INSTANCE_GAME = "kr1"   -- xgame_loader M.KR1.GAME
local function mix_towers(h1, h2, xg)
  local l = package.loaded["mod.content.xgame_loader"]
  local insts, unknown = loader_instances(l)
  assert(not unknown, "instances not known")
  local live, kr1 = {}, false
  for _, inst in ipairs(insts) do
    if inst.enabled == true then
      live[#live + 1] = tostring(inst.GAME) .. "\0" .. tostring(inst.id)
      kr1 = kr1 or inst.GAME == M.KR1_INSTANCE_GAME
    end
  end
  if #live == 0 then return h1, h2 end
  table.sort(live)
  local s = "towers\0" .. table.concat(live, "\n") .. "\0"
  h1, h2 = mix(h1, h2, s, 1, #s)
  if kr1 then
    assert(type(xg.kr1_read) == "function" and type(l.kr1_id_files) == "function"
      and type(l.MAX_DATA_BYTES) == "number", "no KR1 reader")
    local files = l.kr1_id_files()
    assert(type(files) == "table", "no KR1 files")
    h1, h2 = mix_files(h1, h2, xg.kr1_read, files, l.MAX_DATA_BYTES)
  end
  return h1, h2
end

-- The o field (see the header) for our set. The xgame module through
-- package.loaded only; its origins_read checks every name.
local function origins_o(set)
  if not has_bit(set, M.SET_O_BIT) then return "" end   -- TASK-616: Frontiers or not
  local xg = package.loaded["mod.content.xgame"]
  if type(xg) ~= "table" or type(xg.origins_read) ~= "function" then
    log("VERSION o: no Origins reader; joins with Origins are refused")
    return M.O_UNKNOWN
  end
  local t0 = clock()
  local ok, h, n = pcall(function()
    local h1, h2, read = mix_files(FNV_BASIS, SDBM_BASIS, xg.origins_read, M.O_FILES,
      M.O_MAX_BYTES)
    h1, h2 = mix_towers(h1, h2, xg)
    return hex12(h1, h2), read
  end)
  if not ok then
    log("VERSION o: the Origins hash failed; joins with Origins are refused")
    return M.O_UNKNOWN
  end
  local o = M.SET_O_ID .. "#" .. h
  log("VERSION o=%s: %d of %d Origins files read, %.0f ms", o, n, #M.O_FILES,
    (clock() - t0) * 1000)
  return o
end
M._origins_o = origins_o

-- Our set (see the header), read through package.loaded only. TASK-616:
-- every bit from fuse, Frontiers too (a two-game x is not "").
local function session_set()
  local set = 0
  local fuse = package.loaded["mod.coop.fuse"]
  if type(fuse) == "table" and type(fuse.campaign_joined) == "function" then
    for _, e in ipairs(M.SET_CAMPAIGNS) do
      local ok, on = pcall(fuse.campaign_joined, e.id)
      if ok and on == true then set = set + e.bit end
    end
  end
  return set
end

-- Our ru now (TASK-710): fuse's ruleset_id, okr without fuse or on error.
function M.own_ruleset()
  local fuse = package.loaded["mod.coop.fuse"]
  if type(fuse) == "table" and type(fuse.ruleset_id) == "function" then
    local ok, ru = pcall(fuse.ruleset_id)
    if ok and valid_ru(ru) then return ru end
  end
  return M.RULESET_DEFAULT
end

local function compute(a, x, set)
  local f = { v = M.DEV, b = M.UNPINNED, g = M.UNPINNED, a = a, s = "0", x = x,
    set = set }
  f.o = origins_o(f.set)   -- TASK-509
  local hok, c = pcall(M.content_hash)
  f.c = hok and valid_c(c) and c or M.C_FAILED
  local cok, cs = pcall(custom_script_cs)
  f.cs = cok and cs or M.CS_UNKNOWN
  local ok, pinned = pcall(require, "mod.version")
  if ok and type(pinned) == "table" and valid_v(pinned.v) and valid_hash(pinned.b)
      and valid_hash(pinned.g) then
    f.v, f.b, f.g = pinned.v, pinned.b, pinned.g
  else
    log("VERSION unpinned (%s)", ok and "mod/version.lua has a bad shape"
      or "no mod/version.lua")
  end
  local t0 = clock()
  local sok, shadow = pcall(find_shadow)
  if sok and not shadow then sok, shadow = pcall(find_module_shadow, t0) end
  if sok and not shadow then sok, shadow = pcall(find_boot_shadow) end
  if not sok then
    -- The error can name a file or the save folder (S258-1): debug only.
    log("VERSION shadow scan failed (error at debug)")
    if log_obj then
      log_obj.debug("VERSION shadow scan error: %s", tostring(shadow):sub(1, M.MAX_ERROR_SHOWN))
    end
    shadow = M.SHADOW_FAILED   -- fail closed (S259-12)
  end
  if shadow then
    f.s = "1"
    M.shadow_path = shadow
    -- The file name stays local (S258-1): info lines go to the peer.
    log("VERSION shadow file in the save folder (name at debug)")
    if log_obj then log_obj.debug("VERSION shadow file: %s", shadow) end
  end
  test_overrides(f)
  log("VERSION mine v=%s b=%s g=%s a=%s s=%s c=%s cs=%s x=%s set=%d o=%s", f.v, f.b, f.g,
    f.a, f.s, f.c, f.cs == "" and "none" or f.cs, f.x == "" and "none" or f.x, f.set,
    f.o == "" and "none" or f.o)
  return f
end

M.shadow_path = nil   -- first shadow file (relative), for the R3 message

-- Our fields: a fresh copy of {v, b, g, a, s, c, cs, x, set, o}, computed once per process,
-- and not before love.load has returned (WARDEN-105): until then nothing is
-- read or cached (the save folder isn't set yet) and a is A_NOT_READY.
function M.fields()
  if not cached then
    local a, final = addons_a()
    if not final then
      if not M._not_ready_logged then
        M._not_ready_logged = true
        log("VERSION fields asked before love.load returned: joins refused until then")
      end
      return { v = M.DEV, b = M.UNPINNED, g = M.UNPINNED, a = a, s = "0" }
    end
    local set = session_set()
    local x, x_final = xgame_x(set)
    if not x_final then
      if not M._x_not_ready_logged then
        M._x_not_ready_logged = true
        log("VERSION fields asked before the cross-game loader installed: joins refused until then")
      end
      return { v = M.DEV, b = M.UNPINNED, g = M.UNPINNED, a = a, s = "0", x = x }
    end
    cached = compute(a, x, set)
  end
  return { v = cached.v, b = cached.b, g = cached.g, a = cached.a, s = cached.s,
    c = cached.c, cs = cached.cs, x = cached.x, set = cached.set, o = cached.o,
    ru = M.own_ruleset() }   -- TASK-710: live, never cached
end

-- Tests: forget the cached fields.
function M._reset()
  cached = nil
  job = nil
  M.shadow_path = nil
  M._not_ready_logged = nil
  M._x_not_ready_logged = nil
  M._own_session = nil
  M._fps_session = nil
  M._fps_restore = nil
  M._own_ru = nil
end

-- Copies the ten fields of t into a new table (for packets and storage).
-- Fields of the wrong shape come out as nil.
function M.pick(t)
  if type(t) ~= "table" then return {} end
  return {
    v = valid_v(t.v) and t.v or nil,
    b = valid_hash(t.b) and t.b or nil,
    g = valid_hash(t.g) and t.g or nil,
    a = valid_a(t.a) and t.a or nil,
    s = valid_s(t.s) and t.s or nil,
    c = valid_c(t.c) and t.c or nil,
    cs = valid_cs(t.cs) and t.cs or nil,
    x = valid_x(t.x) and t.x or nil,
    set = valid_set(t.set) and t.set or nil,
    o = valid_o(t.o) and t.o or nil,
    ru = valid_ru(t.ru) and t.ru or nil,   -- TASK-710
  }
end

--------------------------------------------------------------------------------
-- Cross-game hero sets (TASK-436a)
--------------------------------------------------------------------------------

-- The set names of our own xgame_heroes.ROSTER (name -> true), read
-- through package.loaded only: none when the module isn't loaded.
local function known_sets()
  local out = {}
  local h = package.loaded["mod.content.xgame_heroes"]
  if type(h) ~= "table" or type(h.ROSTER) ~= "table" then return out end
  for _, row in ipairs(h.ROSTER) do
    if type(row) == "table" and type(row.set) == "string" then out[row.set] = true end
  end
  return out
end

-- Copies at most XS_MAX names of list[1..] that are known ROSTER sets, each
-- once, into a new array. Looks at indexes 1..XS_MAX only.
local function known_names(list)
  local out, seen, known = {}, {}, known_sets()
  for i = 1, M.XS_MAX do
    local n = list[i]
    if n == nil then break end
    if type(n) == "string" and known[n] and not seen[n] then
      seen[n] = true
      out[#out + 1] = n
    end
  end
  return out
end

-- Our xs: the loader's set_list() now (sets that failed at a level are out),
-- known names only. {} without a loader, when it is off, or on error.
function M.own_sets()
  local l = package.loaded["mod.content.xgame_loader"]
  if type(l) ~= "table" or type(l.set_list) ~= "function" then return {} end
  local ok, names = pcall(l.set_list)
  if not ok or type(names) ~= "table" then return {} end
  return known_names(names)
end

-- A peer's xs: an array of our known set names, and nil or why it is
-- empty. Not a table: {} ("none" when absent, else "bad"). More than
-- XS_MAX entries: {} and "too many" (the whole list is refused). Other
-- names and repeats are dropped. Nothing of the packet is kept or logged.
function M.pick_sets(xs)
  if xs == nil then return {}, "none" end
  if type(xs) ~= "table" then return {}, "bad" end
  if xs[M.XS_MAX + 1] ~= nil then return {}, "too many" end
  return known_names(xs)
end

--------------------------------------------------------------------------------
-- The check
--------------------------------------------------------------------------------

-- May joiner join host? Returns true, or false + reason (a M.REASONS key, or
-- "missing=<ids>" / "version=<id>", from the joiner's side), checked in the
-- order set, x, o, g, b, a, c, cs (J2). The
-- match rule: the host's set inside the joiner's, x equal when the host's
-- set holds Frontiers (or Origins alone, joiner without Frontiers: TASK-616),
-- o equal when it holds Origins, b, g, a,
-- c and cs equal, s "0" on both, no CS_UNKNOWN, C_FAILED, X_UNKNOWN or
-- O_UNKNOWN.
function M.check(joiner, host)
  if not M.valid(joiner) or not M.valid(host) then return false, "bad" end
  if joiner.s == "1" then return false, "shadow" end
  if host.s == "1" then return false, "host_shadow" end
  local missing = nil
  for _, e in ipairs(M.SET_CAMPAIGNS) do
    if has_bit(host.set, e.bit) and not has_bit(joiner.set, e.bit) then
      missing = (missing and missing .. "," or "") .. e.id
    end
  end
  if missing then
    -- W15d fix-now 1: a Classic joiner under an okr host lacks the set
    -- because of its ruleset, not its games (an okr joiner, or a classic
    -- host, keeps missing=).
    if joiner.ru == "classic" and host.ru == "okr" then return false, "ruleset" end
    return false, "missing=" .. missing
  end
  if has_bit(host.set, M.SET_X_BIT) and (joiner.x ~= host.x or joiner.x == M.X_UNKNOWN) then
    return false, "version=" .. M.SET_X_ID
  end
  -- TASK-616: Origins without Frontiers: the towers id, when the joiner's
  -- set has no Frontiers either (one with it sends its content id).
  if not has_bit(host.set, M.SET_X_BIT) and has_bit(host.set, M.SET_O_BIT)
      and not has_bit(joiner.set, M.SET_X_BIT)
      and (joiner.x ~= host.x or joiner.x == M.X_UNKNOWN) then
    return false, "version=" .. M.SET_O_ID
  end
  -- TASK-509: o with Origins (TASK-616: with or without Frontiers).
  if has_bit(host.set, M.SET_O_BIT)
      and (joiner.o ~= host.o or type(joiner.o) ~= "string" or joiner.o == ""
        or joiner.o == M.O_UNKNOWN) then
    return false, "version=" .. M.SET_O_ID
  end
  -- TASK-616 r2: a host's X_UNKNOWN (a live tower x doesn't name,
  -- x_names_towers) refuses whatever the sets. A joiner's is refused where x
  -- is compared above; elsewhere follow_host turns off what the host lacks.
  if host.x == M.X_UNKNOWN then
    return false, "version=" .. (has_bit(host.set, M.SET_O_BIT) and M.SET_O_ID or M.SET_X_ID)
  end
  if joiner.b ~= host.b then
    local c = compare_semver(joiner.v, host.v)
    if c == -1 then return false, "older" end
    if c == 1 then return false, "newer" end
  end
  -- An unpinned side knows no game build, so it differs as a build, not a game.
  if joiner.g ~= host.g and joiner.g ~= M.UNPINNED and host.g ~= M.UNPINNED then
    return false, "game"
  end
  if joiner.b ~= host.b then return false, "build" end
  -- a before c: a Rules addon mounts at "/" and its .lua files land in c, so
  -- an addon difference must be named as one (WARDEN-129).
  if joiner.a ~= host.a then return false, "addons" end
  if joiner.c ~= host.c or joiner.c == M.C_FAILED then return false, "content" end
  if joiner.cs ~= host.cs or joiner.cs == M.CS_UNKNOWN then return false, "custom_script" end
  -- TASK-710: ru of the allowlist on both sides (absent too is bad); two
  -- different valid values pass, the host's wins (follow_host).
  if not valid_ru(joiner.ru) or not valid_ru(host.ru) then return false, "bad" end
  return true
end

-- One log-safe line of fields that passed valid().
function M.describe(t)
  if not M.valid(t) then return "v=? b=? g=? a=? c=? cs=? x=? (bad)" end
  return string.format("v=%s b=%s g=%s a=%s c=%s cs=%s x=%s set=%d o=%s ru=%s", t.v, t.b,
    t.g, t.a, t.c, t.cs == "" and "none" or t.cs, t.x == "" and "none" or t.x, t.set,
    (t.o == nil or t.o == "") and "none" or t.o, valid_ru(t.ru) and t.ru or "?")
end

-- N-408-1 (TASK-412): the Frontiers loader's switch (enabled, id,
-- off_reason). Every content path reads enabled at call time (towers,
-- heroes, buff lists, level wraps). nil without a loader.
M.LOADER_OFF_REASON = "not in the host's session"

local function loader_switch()
  local l = package.loaded["mod.content.xgame_loader"]
  if type(l) ~= "table" then return nil end
  local insts = {}   -- TASK-616: each instance's switch too
  for i, inst in ipairs(loader_instances(l)) do
    insts[i] = { inst = inst, enabled = inst.enabled, id = inst.id,
      off_reason = inst.off_reason }
  end
  return { enabled = l.enabled, id = l.id, off_reason = l.off_reason, instances = insts }
end

-- A host set without Frontiers turns our loader off through its own off()
-- (TASK-412b), which also takes the crossbow out of the cached build menu
-- (else selecting a level 3 archer tower throws, game_gui.lua:6756). Ours
-- only: the host's set holds Frontiers only when check() matched our own x.
-- TASK-616: each instance whose source game the host's set lacks goes off
-- the same way (a joiner with all three keeps no blade in a host's KR1 +
-- Frontiers session).
local function loader_follow(host)
  local l = package.loaded["mod.content.xgame_loader"]
  if type(l) ~= "table" then return end
  if not has_bit(host.set, M.SET_X_BIT) and l.enabled == true
      and type(l.off) == "function" then
    local ok = pcall(l.off, M.LOADER_OFF_REASON)
    log("VERSION Frontiers content off: %s (%s)", M.LOADER_OFF_REASON,
      ok and "applied" or "off failed")
  end
  for _, inst in ipairs(loader_instances(l)) do
    local b = campaign_bit(inst.GAME)
    if b and not has_bit(host.set, b) and inst.enabled == true
        and type(inst.off) == "function" then
      local ok = pcall(inst.off, M.LOADER_OFF_REASON)
      log("VERSION %s towers off: %s (%s)", inst.GAME, M.LOADER_OFF_REASON,
        ok and "applied" or "off failed")
    end
  end
end

-- TASK-460: an fps value the game offers (S460-2: 30 or 60 only). A table
-- read is safe for any key (nil, NaN, strings, tables).
function M.valid_fps(f)
  return M.FPS_VALUES[f] == true
end

-- Our fps setting now (DRAW_FPS), or nil when it isn't 30 or 60 (a
-- hand-edited setting is then neither sent nor put back).
function M.own_fps()
  local f = rawget(_G, "DRAW_FPS")
  if M.valid_fps(f) then return f end
  if log_obj then log_obj.debug("TICK our fps setting is not 30 or 60: not used") end
  return nil
end

-- The joiner's fps session (S460-3): {own = our own setting or nil}, set
-- by the first follow_fps of a session and cleared only by end_fps_session
-- (restore_session). It alone gates follow_fps, with or without fuse, so a
-- replayed welcome never changes the tick length mid-level.
M._fps_session = nil
-- Our own setting waiting to come back after a session (S460-1), or nil.
-- fps_step puts it back between levels only, never mid-level.
M._fps_restore = nil

-- The three places the game reads the fps setting: DRAW_FPS for the
-- level's frame cap (director.lua:494), TICK_LENGTH for simulation:init,
-- animation_db's copy for animation runs.
local function set_fps(fps)
  DRAW_FPS = fps
  TICK_LENGTH = 1 / fps
  local adb = package.loaded[M.ANIM_DB]
  if type(adb) == "table" then adb.tick_length = TICK_LENGTH end
end

-- Joiner, from follow_host, once a session: the host's fps becomes ours.
-- Joins happen outside a level, so the next game:init takes all three
-- together. A missing or bad value keeps ours. Returns true when ours
-- changed.
function M.follow_fps(fps)
  if M._fps_session then return false end
  local now = M.own_fps()
  -- A put-back still waiting is our own setting; now is the last host's.
  local mine = M._fps_restore or now
  M._fps_session = { own = mine }
  local shown = mine and string.format("%d", mine) or "?"
  if not M.valid_fps(fps) then
    log("TICK host fps missing or bad: ours kept (%s)", shown)
    return false
  end
  M._fps_restore = nil
  if fps == now then
    log("TICK tick length 1/%d s, same as the host", fps)
    return false
  end
  set_fps(fps)
  log("TICK tick length 1/%d s: following the host (our fps setting %s)", fps, shown)
  return true
end

-- Leaving a session (restore_session): our own setting waits for fps_step.
-- Returns true when a put-back is due.
function M.end_fps_session()
  local s = M._fps_session
  M._fps_session = nil
  if not (s and s.own) or s.own == M.own_fps() then return false end
  M._fps_restore = s.own
  log("TICK our fps setting %d comes back before the next level", s.own)
  return true
end

-- True when no level runs or loads: the director (main.handler) has no
-- item queued or named next, and its active item has no simulation and no
-- game_item (the comic before a level: the director read DRAW_FPS for the
-- level's frame cap when it queued it, director.lua:494/546, and the comic
-- hands its game_item on next, :301). A level's game:init runs on a queued
-- item (:699), so a put-back here lands before both reads of a level.
local function between_levels()
  local main = rawget(_G, "main")
  local d = type(main) == "table" and main.handler or nil
  if type(d) ~= "table" or d.queued_item ~= nil or d.next_item_name ~= nil then
    return false
  end
  local ai = d.active_item
  return type(ai) == "table" and ai.simulation == nil and ai.game_item == nil
end

-- Every frame (transport.update): a due put-back of our own setting lands
-- between levels. O(1). Returns true when it landed.
function M.fps_step()
  local f = M._fps_restore
  if not f or not between_levels() then return false end
  M._fps_restore = nil
  set_fps(f)
  log("TICK tick length 1/%d s: our own fps setting back", f)
  return true
end

-- Joiner, once the host's fields passed check() (C1, C3): the host's set
-- becomes our session in mod/coop/fuse.lua, 0 = vanilla, and a set without
-- Frontiers turns our loader off (TASK-412). Our own set stays cached in
-- fields(); our own session and loader switch are kept for restore_session.
-- Returns true when fuse took it.
M._own_session = nil   -- {joined = fuse.joined, loader = loader_switch()}
                       -- before the first follow, or nil

-- TASK-710: [RULESET] session line when classic_rules is not loaded.
local function ruleset_line(ru, role, adopted)
  log("[RULESET] session=%s role=%s adopted=%s", M.RULESET_NAMES[ru] or "?", role,
    adopted and "yes" or "no")
end

-- Host, each join it accepts (transport, loopback): the session's ruleset
-- line, ours. Never throws. Returns our ru.
function M.note_host_ruleset()
  local ru = M.own_ruleset()
  local cr = package.loaded["mod.coop.classic_rules"]
  local ok = type(cr) == "table" and type(cr.adopt) == "function"
    and pcall(cr.adopt, ru, "host")
  if not ok then ruleset_line(ru, "host", false) end
  return ru
end

-- Joiner, from follow_host (TASK-710, spec 3.2 "host wins"): the host's ru
-- becomes ours for this session; our own is kept for restore_session. A
-- value off the allowlist changes nothing (check() refused it already).
-- True when the session's ruleset is the host's.
M._own_ru = nil   -- {ru, src} before the first adopt of a session, or nil
function M.follow_ruleset(ru)
  if not valid_ru(ru) then
    log("[RULESET] host ruleset not adopted: not okr or classic")
    return false
  end
  local fuse = package.loaded["mod.coop.fuse"]
  local own = M.own_ruleset()
  if M._own_ru == nil then
    M._own_ru = { ru = own, src = type(fuse) == "table" and fuse.ruleset_src or nil }
  end
  local cr = package.loaded["mod.coop.classic_rules"]
  if type(cr) == "table" and type(cr.adopt) == "function" then
    local ok, took = pcall(cr.adopt, ru, "client")
    return ok and took == true and M.own_ruleset() == ru
  end
  local took = own == ru
  if not took and type(fuse) == "table" and type(fuse.set_ruleset) == "function" then
    local ok, r = pcall(fuse.set_ruleset, ru, "host")
    took = ok and r == true and M.own_ruleset() == ru
  end
  if took then
    ruleset_line(ru, "client", own ~= ru)
  else
    log("[RULESET] host ruleset %s not adopted: no fuse ruleset", ru)
  end
  return took
end

-- restore_session: our own ruleset back (TASK-710). True when it was put back.
local function restore_ruleset()
  local own = M._own_ru
  M._own_ru = nil
  if not own or M.own_ruleset() == own.ru then return false end
  local fuse = package.loaded["mod.coop.fuse"]
  local ok, r = false, false
  if type(fuse) == "table" and type(fuse.set_ruleset) == "function" then
    ok, r = pcall(fuse.set_ruleset, own.ru, own.src)
  end
  log("[RULESET] session ended: local=%s (%s)", own.ru, ok and r == true and "applied"
    or "no fuse")
  return ok and r == true
end

function M.follow_host(host)
  if not M.valid(host) then return false end
  M.follow_fps(host.fps)   -- TASK-460
  local fuse = package.loaded["mod.coop.fuse"]
  local ok = false
  if type(fuse) == "table" and type(fuse.configure) == "function" then
    if not M._own_session then
      M._own_session = { joined = fuse.joined, loader = loader_switch() }
    end
    loader_follow(host)
    local session = nil
    if host.set ~= 0 then
      session = { [fuse.HOME_GAME or "kr1"] = true }
      for _, e in ipairs(M.SET_CAMPAIGNS) do
        if has_bit(host.set, e.bit) then session[e.id] = true end
      end
    end
    ok = pcall(fuse.configure, session and { fuse = session } or nil)
  end
  log("VERSION session follows the host: set=%d (%s)", host.set, ok and "applied" or "no fuse")
  -- TASK-710, after the set: classic_rules.adopt may require fuse itself.
  M.follow_ruleset(host.ru)   -- TASK-710
  return ok
end

-- Leaving a session (transport disconnect, or the next host_game / join):
-- our own session from before follow_host comes back. Returns true when
-- fuse took it; false when nothing was followed.
function M.restore_session()
  M.end_fps_session()   -- TASK-460 (S460-1), with or without fuse
  restore_ruleset()     -- TASK-710, with or without a followed set
  local own = M._own_session
  if not own then return false end
  M._own_session = nil
  -- TASK-412: back on only when our own boot had it on and the off was
  -- ours (S412-1: another reason to be off stays off). The next level's
  -- E:load wrap puts the crossbow back in the build menu.
  local l, mine = package.loaded["mod.content.xgame_loader"], own.loader
  if mine and mine.enabled == true and type(l) == "table" and l.enabled ~= true
      and l.off_reason == M.LOADER_OFF_REASON then
    l.enabled, l.id, l.off_reason = true, mine.id, mine.off_reason
    log("VERSION Frontiers content back on: our own session")
  end
  -- TASK-616: each instance by the same rule.
  for _, s in ipairs(mine and mine.instances or {}) do
    local inst = s.inst
    if s.enabled == true and inst.enabled ~= true and inst.off_reason == M.LOADER_OFF_REASON then
      inst.enabled, inst.id, inst.off_reason = true, s.id, s.off_reason
      log("VERSION %s towers back on: our own session", tostring(inst.GAME))
    end
  end
  local fuse = package.loaded["mod.coop.fuse"]
  local ok = type(fuse) == "table" and type(fuse.configure) == "function"
    and pcall(fuse.configure, own.joined and { fuse = own.joined } or nil)
  log("VERSION session restored: %s (%s)", own.joined and "One Kingdom" or "vanilla",
    ok and "applied" or "no fuse")
  return ok == true
end

--------------------------------------------------------------------------------
-- Update note for the launcher (R1.3)
--------------------------------------------------------------------------------

-- Writes the host's release version into HINT_FILE in the save folder, so the
-- launcher checks for an update at once. Only a release version is written.
-- Returns true when written.
function M.write_update_hint(v)
  if not semver(v) then
    log("VERSION update note not written (not a release version)")
    return false
  end
  local ok, res = pcall(function() return love.filesystem.write(M.HINT_FILE, v) end)
  if not ok or not res then
    log("VERSION update note write failed: %s", tostring(res))
    return false
  end
  log("VERSION update note written: v%s", v)
  return true
end

return M
