-- Cross-game content. KR1 reads Frontiers' files from the player's own install, never
-- from files the mod ships: the Frontiers exe (a zip appended to the exe) is
-- mounted at krf/ through PHYSFS_mount in love.dll (LuaJIT FFI; Love's own
-- love.filesystem.mount refuses paths outside the save folder).
--
-- Read-only: a PhysFS search path entry is never written to (writes go only
-- to Love's save folder), and this module only opens one probe file to read
-- its length. The mount stays for the life of the process. Every read under
-- krf/ first checks M.from_frontiers(name).
-- One info line per process, never throws, and never changes how KR1 plays:
--   [XGAME] mount krf rc=<n> templates=<exists> size=<bytes>
--   [XGAME] mount krf skipped: <reason>
-- The Origins exe the same way at kro/ (mount_origins, from_origins),
-- with "mount kro ..." lines.
-- No line names a path (a Steam library path can hold the user name).
local log = require("mod.logger").get("XGAME")

local M = {}

M.MOUNT_POINT = "krf"
M.KRF_DIR = "Kingdom Rush Frontiers"           -- Steam install folder name
M.KRF_EXE = "Kingdom Rush Frontiers.exe"
M.PROBE = "kr2/game_templates.lua"             -- read inside the mount
M.RUNNING_GAME = "kr1"                         -- only KR1 mounts Frontiers

local APPEND_TO_PATH = 1   -- searched after the game's own archives
local ENOENT, EACCES = 2, 13
local MAX_REASON_LEN = 80

local PHYSFS_CDEF = [[
int PHYSFS_mount(const char *newDir, const char *mountPoint, int appendToPath);
const char *PHYSFS_getLastError(void);
int PHYSFS_exists(const char *fname);
void *PHYSFS_openRead(const char *filename);
int64_t PHYSFS_fileLength(void *handle);
int PHYSFS_close(void *handle);
]]

M.done = false     -- one attempt per process
M.result = nil     -- {rc, templates, size} or {skipped = reason}
M.SHADOWED = "krf/ shadowed by another folder"

-- Origins: the same rules, mounted at kro/, for two purposes:
--   One Kingdom  M.mount_origins: the KR1 exe, a One Kingdom whose set holds
--                Origins (mod/coop/fuse.lua). The campaign switch's
--                tree check calls from_origins on every file.
--   thunder      M.want_thunder: the KR1 or Frontiers
--                exe, a lobby where a player has earned the thunderbolt.
--                Reads only through M.origins_read and its allowlist below
--                (the thunder set); from_origins stays false for it, so no
--                other Origins content loads outside a One Kingdom.
-- One PhysFS mount serves both; it stays for the life of the process.
M.KRO_MOUNT_POINT = "kro"
M.KRO_DIR = "Kingdom Rush Origins"
M.KRO_EXE = "Kingdom Rush Origins.exe"
M.KRO_PROBE = "kr3/game_templates.lua"
M.KRO_CAMPAIGN = "kr3"                         -- its id in fuse.lua's set
M.KRO_SHADOWED = "kro/ shadowed by another folder"
M.KRO_NOT_JOINED = "not a One Kingdom session with Origins"
M.origins_done = false
M.origins_result = nil
M.THUNDER_GAMES = {kr1 = true, kr2 = true}     -- exes that may mount for thunder
M.thunder_wanted = false                       -- M.want_thunder's switch
local one_kingdom_ok = false  -- mount_origins' gate passed this process

-- KR1's own files for KR1 towers in Frontiers and Origins levels: the running KR1 exe mounted again
-- at kr1x/, found as the other exes are (its own folder in the same Steam
-- library, a fixed exe name), never read at the root: in a Frontiers or
-- Origins level the root's all/ and Love's save folder ahead of it are not
-- the exe's. Read only through M.kr1_read and the allowlist below. Mounted
-- by mod/content/xgame_loader.lua's install (M.mount_kr1), in the KR1 exe only.
M.KR1_MOUNT_POINT = "kr1x"
M.KR1_DIR = "Kingdom Rush"
M.KR1_EXE = "Kingdom Rush.exe"
M.KR1_PROBE = "kr1/game_templates.lua"
M.KR1_SHADOWED = "kr1x/ shadowed by another folder"
M.kr1_done = false
M.kr1_result = nil

-- Per mount point: path = the exe path given to PHYSFS_mount,
-- real_dir = name -> real directory (love.filesystem in game), fs = getSize /
-- read (love.filesystem in game). Kept local: never in M, never logged.
-- PhysFS hands the same string back as a file's real directory.
local mounts = {}
local fs_api = nil         -- getSize / read for krf/ (love.filesystem in game)

-- The two mounts, read from M at call time. result: the M field that holds
-- the outcome; label: the word in the fixed reasons.
local function krf_spec()
  return {point = M.MOUNT_POINT, dir = M.KRF_DIR, exe = M.KRF_EXE, probe = M.PROBE,
    shadowed = M.SHADOWED, label = "frontiers", result = "result"}
end
local function kro_spec()
  return {point = M.KRO_MOUNT_POINT, dir = M.KRO_DIR, exe = M.KRO_EXE, probe = M.KRO_PROBE,
    shadowed = M.KRO_SHADOWED, label = "origins", result = "origins_result"}
end
local function kr1_spec()
  return {point = M.KR1_MOUNT_POINT, dir = M.KR1_DIR, exe = M.KR1_EXE, probe = M.KR1_PROBE,
    shadowed = M.KR1_SHADOWED, label = "kr1", result = "kr1_result"}
end

-- The only krf/ names that may be read: exact files, and
-- anchored patterns whose variable part is checked against a fixed set. So
-- Frontiers' main.lua / conf.lua, the mod copy an injected Frontiers exe
-- carries, and spellings PhysFS collapses (krf//x) never match.
M.ALLOWED_FILES = {
  ["krf/all/components.lua"] = true,
  ["krf/all/templates.lua"] = true,
  ["krf/kr2/game_scripts.lua"] = true,
  ["krf/kr2/game_templates.lua"] = true,
  ["krf/kr2/upgrades.lua"] = true,          -- the home star tree
  ["krf/kr2/data/game_animations.lua"] = true,
  ["krf/kr2/data/tower_menus_data.lua"] = true,
  ["krf/_assets/kr2-desktop/sounds/sounds.lua"] = true,
  -- The hero room page's data (xgame_loader.load_room).
  ["krf/kr2/data/slot_template.lua"] = true,
  ["krf/kr2-desktop/data/map_data.lua"] = true,
  -- The shared scripts file,
  -- run as kr2 for the KR1/KRF shop items' scripts in an Origins level
  -- (xgame_loader own_scripts; its `if IS_KR1 or IS_KR2` block).
  ["krf/all/scripts.lua"] = true,
}
M.TEXTURE_SIZES = {iphone = true, iphonehd = true, ipad = true, ipadhd = true,
  fullhd = true}
M.LOCALES = {de = true, en = true, es = true, fr = true, ja = true, ko = true,
  pt = true, ru = true, ["zh-Hans"] = true, ["zh-Hant"] = true}
-- The one sound-file name rule per source game: its ogg allowlist
-- rows below are these patterns with the folder put after "^" (ogg_row),
-- and xgame_loader reads the same (sound_file_ok, through its reader).
-- Letters, digits, "_", "-", "[" and "]" (Dante-01a.ogg,
-- krf_toee_saitam_attack[op1].ogg), never ".", "/", "\" or ":"
-- before ".ogg". Every "-" and "+" in a class is escaped: an unescaped one
-- makes a byte range there that lets "/", "." and ":" through.
M.OGG_NAMES = {"^[%w_%-%[%]]+%.ogg$"}
M.KR1_OGG_NAMES = {"^[%w_%-%[%]]+%.ogg$"}
-- Origins only: "+" too (kr3_sfx_forestkeeper_ancientoakspear_LOW_v1+3db.ogg),
-- and one "." between two digits (kr3_sfx_goldenbow_flarehit_v2.5.ogg).
-- Both rows from one class. "'" last, for Reg'son-death_01c.ogg.
M.ORIGINS_OGG_CLASS = "[%w_%-%+%[%]']"
M.ORIGINS_OGG_NAMES = {"^" .. M.ORIGINS_OGG_CLASS .. "+%.ogg$",
  "^" .. M.ORIGINS_OGG_CLASS .. "*%d%.%d" .. M.ORIGINS_OGG_CLASS .. "*%.ogg$"}
local function ogg_row(dir, name)
  return {"^" .. dir .. name:sub(2)}
end
local IMAGES = "^krf/_assets/kr2%-desktop/images/(%l+)/"
M.ALLOWED_PATTERNS = {   -- {pattern, set the one capture must be in}
  {IMAGES .. "go_towers%.lua$", M.TEXTURE_SIZES},
  {IMAGES .. "go_towers%-%d+%.png$", M.TEXTURE_SIZES},
  {IMAGES .. "gui_common%.lua$", M.TEXTURE_SIZES},
  {IMAGES .. "gui_common%-%d+%.png$", M.TEXTURE_SIZES},
  {IMAGES .. "gui_portraits%.lua$", M.TEXTURE_SIZES},
  {IMAGES .. "gui_portraits%-%d+%.png$", M.TEXTURE_SIZES},
  -- The mech's oil slick and tower layers 1-8 (go_decals).
  {IMAGES .. "go_decals%.lua$", M.TEXTURE_SIZES},
  {IMAGES .. "go_decals%-%d+%.png$", M.TEXTURE_SIZES},
  -- Heroes: one fixed hero name per pair of lines.
  {IMAGES .. "go_hero_alric%.lua$", M.TEXTURE_SIZES},
  {IMAGES .. "go_hero_alric%-%d+%.png$", M.TEXTURE_SIZES},
  -- The other fifteen Frontiers heroes (xgame_heroes.lua SETS).
  {IMAGES .. "go_hero_mirage%.lua$", M.TEXTURE_SIZES},
  {IMAGES .. "go_hero_mirage%-%d+%.png$", M.TEXTURE_SIZES},
  {IMAGES .. "go_hero_pirate%.lua$", M.TEXTURE_SIZES},
  {IMAGES .. "go_hero_pirate%-%d+%.png$", M.TEXTURE_SIZES},
  {IMAGES .. "go_hero_wizard%.lua$", M.TEXTURE_SIZES},
  {IMAGES .. "go_hero_wizard%-%d+%.png$", M.TEXTURE_SIZES},
  {IMAGES .. "go_hero_beastmaster%.lua$", M.TEXTURE_SIZES},
  {IMAGES .. "go_hero_beastmaster%-%d+%.png$", M.TEXTURE_SIZES},
  {IMAGES .. "go_hero_voodoo_witch%.lua$", M.TEXTURE_SIZES},
  {IMAGES .. "go_hero_voodoo_witch%-%d+%.png$", M.TEXTURE_SIZES},
  {IMAGES .. "go_hero_priest%.lua$", M.TEXTURE_SIZES},
  {IMAGES .. "go_hero_priest%-%d+%.png$", M.TEXTURE_SIZES},
  {IMAGES .. "go_hero_giant%.lua$", M.TEXTURE_SIZES},
  {IMAGES .. "go_hero_giant%-%d+%.png$", M.TEXTURE_SIZES},
  {IMAGES .. "go_hero_dragon%.lua$", M.TEXTURE_SIZES},
  {IMAGES .. "go_hero_dragon%-%d+%.png$", M.TEXTURE_SIZES},
  {IMAGES .. "go_hero_crab%.lua$", M.TEXTURE_SIZES},
  {IMAGES .. "go_hero_crab%-%d+%.png$", M.TEXTURE_SIZES},
  {IMAGES .. "go_hero_monk%.lua$", M.TEXTURE_SIZES},
  {IMAGES .. "go_hero_monk%-%d+%.png$", M.TEXTURE_SIZES},
  {IMAGES .. "go_hero_van_helsing%.lua$", M.TEXTURE_SIZES},
  {IMAGES .. "go_hero_van_helsing%-%d+%.png$", M.TEXTURE_SIZES},
  {IMAGES .. "go_hero_dracolich%.lua$", M.TEXTURE_SIZES},
  {IMAGES .. "go_hero_dracolich%-%d+%.png$", M.TEXTURE_SIZES},
  {IMAGES .. "go_hero_minotaur%.lua$", M.TEXTURE_SIZES},
  {IMAGES .. "go_hero_minotaur%-%d+%.png$", M.TEXTURE_SIZES},
  {IMAGES .. "go_hero_monkey_god%.lua$", M.TEXTURE_SIZES},
  {IMAGES .. "go_hero_monkey_god%-%d+%.png$", M.TEXTURE_SIZES},
  {IMAGES .. "go_hero_alien%.lua$", M.TEXTURE_SIZES},
  {IMAGES .. "go_hero_alien%-%d+%.png$", M.TEXTURE_SIZES},
  -- The KRF map art the KR1 map edge shows.
  {IMAGES .. "screen_map%.lua$", M.TEXTURE_SIZES},
  {IMAGES .. "screen_map%-%d+%.png$", M.TEXTURE_SIZES},
  -- Frontiers' voice files have "-", "[" and "]"
  -- in their names (Dante-01a.ogg, krf_toee_saitam_attack[op1].ogg). Still
  -- no ".", "/", "\" or ":" before ".ogg" (OGG_NAMES).
  ogg_row("krf/_assets/kr2%-desktop/sounds/files/", M.OGG_NAMES[1]),
  {"^krf/_assets/kr2%-desktop/strings/([%w%-]+)%.lua$", M.LOCALES},
}
M.MAX_CHUNK_BYTES = 2 * 1024 * 1024   -- the largest file P1 reads is 485,187

-- The Frontiers frames the
-- shop, the bag and the KR1/KRF items lend to games that lack them, by atlas
-- file (each file's rows are on the allowlist above). Stems as an atlas
-- spec's: a whole frame name, or a prefix ending in "_". Matched in the 2026
-- exes (fullhd): KR1 and Origins have none of these frames, so they load
-- untagged. gui_common: the bag button and its doors, bag bar, item icons
-- (on and off), item pointers, the gem reward and the 3-slot powers panel.
-- screen_map: the map's shop button and gem hint (map art, not a level's).
M.SHOP_LEND = {
  go_towers = {"atomicBomb_bomb", "atomicBomb_plane", "dynamite", "small_freeze_bomb",
    "small_freeze_explosion_"},
  go_decals = {"atomicBomb_decal", "atomicBomb_shadow", "freeze_decals_", "small_freeze_decal"},
  gui_common = {"power_bag_button_", "bagbar_bg", "bagbar_separator", "backPack_icons_",
    "pointer_bag_item_", "gemsReward_0001", "base_powers_3_bg"},
  screen_map = {"mapButtons-notxt_0013", "mapButtons-notxt_0014", "mapGem"},
}

-- The only kro/ names the thunderbolt may read, by the same rules
-- as krf/. Origins ships two texture sizes and one more locale ("kr").
M.ORIGINS_ALLOWED_FILES = {
  ["kro/all/components.lua"] = true,
  ["kro/all/templates.lua"] = true,
  ["kro/kr3/game_scripts.lua"] = true,
  ["kro/kr3/game_templates.lua"] = true,
  ["kro/kr3/upgrades.lua"] = true,          -- the home star tree
  ["kro/kr3/data/game_animations.lua"] = true,
  ["kro/_assets/kr3-desktop/sounds/sounds.lua"] = true,
  -- The Origins hero room page's data
  -- (xgame_thunder.load_room).
  ["kro/kr3/data/slot_template.lua"] = true,
  ["kro/kr3-desktop/data/map_data.lua"] = true,
  -- Hashed into the join check's Origins id
  -- (mod/net/version_check.lua O_FILES) only, never run: the tower menus
  -- and the sound files beside sounds.lua that sound_db:init loads.
  ["kro/kr3/data/tower_menus_data.lua"] = true,
  ["kro/_assets/kr3-desktop/sounds/extra.lua"] = true,
  ["kro/_assets/kr3-desktop/sounds/settings.lua"] = true,
}
M.ORIGINS_TEXTURE_SIZES = {ipad = true, fullhd = true}
M.ORIGINS_LOCALES = {de = true, en = true, es = true, fr = true, ja = true, ko = true,
  kr = true, pt = true, ru = true, ["zh-Hans"] = true, ["zh-Hant"] = true}
local KRO_IMAGES = "^kro/_assets/kr3%-desktop/images/(%l+)/"
M.ORIGINS_ALLOWED_PATTERNS = {
  {KRO_IMAGES .. "go_towers%.lua$", M.ORIGINS_TEXTURE_SIZES},
  {KRO_IMAGES .. "go_towers%-%d+%.png$", M.ORIGINS_TEXTURE_SIZES},
  {KRO_IMAGES .. "go_decals%.lua$", M.ORIGINS_TEXTURE_SIZES},
  {KRO_IMAGES .. "go_decals%-%d+%.png$", M.ORIGINS_TEXTURE_SIZES},
  {KRO_IMAGES .. "go_enemies_common%.lua$", M.ORIGINS_TEXTURE_SIZES},
  {KRO_IMAGES .. "go_enemies_common%-%d+%.png$", M.ORIGINS_TEXTURE_SIZES},
  {KRO_IMAGES .. "gui_common%.lua$", M.ORIGINS_TEXTURE_SIZES},
  {KRO_IMAGES .. "gui_common%-%d+%.png$", M.ORIGINS_TEXTURE_SIZES},
  -- The Bladesinger's tower and soldier portraits.
  {KRO_IMAGES .. "gui_portraits%.lua$", M.ORIGINS_TEXTURE_SIZES},
  {KRO_IMAGES .. "gui_portraits%-%d+%.png$", M.ORIGINS_TEXTURE_SIZES},
  {KRO_IMAGES .. "screen_map%.lua$", M.ORIGINS_TEXTURE_SIZES},
  {KRO_IMAGES .. "screen_map%-%d+%.png$", M.ORIGINS_TEXTURE_SIZES},
  -- Origins' voice files have "-", "[" and "]" in their names
  -- (Bladesinger_Ready[2]-01b.ogg), as Frontiers'. Still no ".",
  -- "/", "\" or ":" before ".ogg". ORIGINS_OGG_NAMES: "+" and
  -- the dotted form.
  ogg_row("kro/_assets/kr3%-desktop/sounds/files/", M.ORIGINS_OGG_NAMES[1]),
  ogg_row("kro/_assets/kr3%-desktop/sounds/files/", M.ORIGINS_OGG_NAMES[2]),
  {"^kro/_assets/kr3%-desktop/strings/([%w%-]+)%.lua$", M.ORIGINS_LOCALES},
}
-- kr3/game_templates.lua is 670,144 bytes, game_scripts.lua 516,470 (2026 exe).

-- The only kr1x/ names that may be read: the KR1 tower loader's
-- pass and data (xgame_loader M.KR1: the paladin), by the same rules as
-- krf/ and kro/. KR1 ships two texture sizes and ten locales (2026 exe).
-- kr1/game_templates.lua is 346,617 bytes, the largest file read.
M.KR1_ALLOWED_FILES = {
  ["kr1x/all/components.lua"] = true,
  ["kr1x/all/templates.lua"] = true,
  ["kr1x/kr1/game_scripts.lua"] = true,
  ["kr1x/kr1/game_templates.lua"] = true,
  ["kr1x/kr1/upgrades.lua"] = true,         -- the home star tree
  ["kr1x/kr1/data/game_animations.lua"] = true,
  ["kr1x/kr1/data/tower_menus_data.lua"] = true,
  ["kr1x/_assets/kr1-desktop/sounds/sounds.lua"] = true,
  -- KR1's extra sound defs (Ten Shi's 18 TenShi* ids), read
  -- by the set's extra_sound_ids in Frontiers and Origins.
  ["kr1x/_assets/kr1-desktop/sounds/extra.lua"] = true,
  -- KR1's hero room page inside Frontiers
  -- and Origins (mod/content/xgame_kr1_room.lua). Checked in the 2026 KR1
  -- vanilla exe zip: map_data 29,121 bytes, slot_template 782, the template
  -- 11,591 (all LuaJIT bytecode; the template's classes, v x53 and ctx.cjk
  -- x1 equal the 2021 decompile, map_data decompiles to the same text).
  ["kr1x/kr1-desktop/data/map_data.lua"] = true,
  ["kr1x/kr1/data/slot_template.lua"] = true,
  ["kr1x/kr1-desktop/data/kui_templates/hero_room_view.lua"] = true,
}
M.KR1_TEXTURE_SIZES = {ipad = true, fullhd = true}
M.KR1_LOCALES = {de = true, en = true, es = true, fr = true, ja = true, ko = true,
  pt = true, ru = true, ["zh-Hans"] = true, ["zh-Hant"] = true}
local KR1_IMAGES = "^kr1x/_assets/kr1%-desktop/images/(%l+)/"
M.KR1_ALLOWED_PATTERNS = {
  {KR1_IMAGES .. "go_towers%.lua$", M.KR1_TEXTURE_SIZES},
  {KR1_IMAGES .. "go_towers%-%d+%.png$", M.KR1_TEXTURE_SIZES},
  {KR1_IMAGES .. "go_decals%.lua$", M.KR1_TEXTURE_SIZES},
  {KR1_IMAGES .. "go_decals%-%d+%.png$", M.KR1_TEXTURE_SIZES},
  {KR1_IMAGES .. "gui_common%.lua$", M.KR1_TEXTURE_SIZES},
  {KR1_IMAGES .. "gui_common%-%d+%.png$", M.KR1_TEXTURE_SIZES},
  {KR1_IMAGES .. "gui_portraits%.lua$", M.KR1_TEXTURE_SIZES},
  {KR1_IMAGES .. "gui_portraits%-%d+%.png$", M.KR1_TEXTURE_SIZES},
  -- The sorcerer's sheep (sheep_*, sheep_flying_*).
  {KR1_IMAGES .. "go_enemies_common%.lua$", M.KR1_TEXTURE_SIZES},
  {KR1_IMAGES .. "go_enemies_common%-%d+%.png$", M.KR1_TEXTURE_SIZES},
  -- KR1_OGG_NAMES (the same rule as krf/).
  ogg_row("kr1x/_assets/kr1%-desktop/sounds/files/", M.KR1_OGG_NAMES[1]),
  {"^kr1x/_assets/kr1%-desktop/strings/([%w%-]+)%.lua$", M.KR1_LOCALES},
  -- The KR1 hero room's thumbs, lock and back
  -- (screen_map: ipad pages 1-2, fullhd 1-3) and the screen_map_hero_room
  -- atlas (ipad pages 1-3, fullhd 1; one atlas per hero below, page 1, and
  -- 10yr pages 1-2 at fullhd), 2026 KR1 vanilla exe zip. No capture after
  -- the size: allowed_in keeps the first capture only.
  {KR1_IMAGES .. "screen_map%.lua$", M.KR1_TEXTURE_SIZES},
  {KR1_IMAGES .. "screen_map%-%d+%.png$", M.KR1_TEXTURE_SIZES},
  {KR1_IMAGES .. "screen_map_hero_room%.lua$", M.KR1_TEXTURE_SIZES},
  {KR1_IMAGES .. "screen_map_hero_room%-%d+%.png$", M.KR1_TEXTURE_SIZES},
}
-- The 13 per-hero atlases of screen_map_hero_room (2026 exe, both sizes),
-- one fixed row each. Frames per page (ipad = fullhd but 10yr): 10yr 10
-- (fullhd 9 + 1 on page 2), alleria 239, bolin 186, denas 154, elora 782,
-- gerald 25, hacksaw 108, ignus 233, ingvar 155, magnus 102, malik 88,
-- oni 55, thor 23; the main atlas 26 (2,186 frames in all).
M.KR1_ROOM_HEROES = {"10yr", "alleria", "bolin", "denas", "elora", "gerald", "hacksaw",
  "ignus", "ingvar", "magnus", "malik", "oni", "thor"}
-- Each name is checked (letters and digits only) before its row is made.
local KR1_ROOM_HERO_NAME = "^[%l%d]+$"
for _, h in ipairs(M.KR1_ROOM_HEROES) do
  if h:match(KR1_ROOM_HERO_NAME) then
    M.KR1_ALLOWED_PATTERNS[#M.KR1_ALLOWED_PATTERNS + 1] =
      {KR1_IMAGES .. "screen_map_hero_room_" .. h .. "%-%d+%.png$", M.KR1_TEXTURE_SIZES}
  end
end

-- The 13 KR1 heroes in Frontiers and Origins levels. Each hero's
-- own atlas go_hero_<name> (table and pages), one fixed row pair per name.
-- The atlas names are the room names above (KR1 source and the KR1 exe
-- zip, both sizes; ingvar and thor have a fullhd page 2). Portraits sit in
-- gui_portraits, sounds in sounds.lua and files/ (rows above): no new rows.
M.KR1_HERO_ATLASES = {"10yr", "alleria", "bolin", "denas", "elora", "gerald", "hacksaw",
  "ignus", "ingvar", "magnus", "malik", "oni", "thor"}
-- Letters, digits and "_" only, checked before its rows are made (no "/",
-- ".", "%" or "-", so a name can't widen its row).
local HERO_ATLAS_NAME = "^[%l%d_]+$"
local function add_hero_atlases(patterns, images, names, sizes)
  for _, h in ipairs(names) do
    if h:match(HERO_ATLAS_NAME) then
      patterns[#patterns + 1] = {images .. "go_hero_" .. h .. "%.lua$", sizes}
      patterns[#patterns + 1] = {images .. "go_hero_" .. h .. "%-%d+%.png$", sizes}
    end
  end
end
add_hero_atlases(M.KR1_ALLOWED_PATTERNS, KR1_IMAGES, M.KR1_HERO_ATLASES,
  M.KR1_TEXTURE_SIZES)

-- The 16 Origins heroes in KR1 and Frontiers levels, by the same rule
-- (kr3-desktop map_data hero_data). Not go_hero_alleria: that is Origins' stage hero, whose name
-- clashes with KR1's. Portraits sit in gui_portraits, sounds in sounds.lua,
-- extra.lua and files/ (rows above). No ultimate icon: power 3 stays in
-- Origins (no button abroad).
M.ORIGINS_HERO_ATLASES = {"elves_archer", "arivan", "catha", "regson", "elves_denas", "rag",
  "bravebark", "veznan", "xin", "phoenix", "durax", "lynn", "bruce", "lilith", "wilbur",
  "faustus"}
add_hero_atlases(M.ORIGINS_ALLOWED_PATTERNS, KRO_IMAGES, M.ORIGINS_HERO_ATLASES,
  M.ORIGINS_TEXTURE_SIZES)

local function love_real_dir(name)
  return love.filesystem.getRealDirectory(name)
end

local function skip(spec, reason)
  reason = tostring(reason):sub(1, MAX_REASON_LEN)
  M[spec.result] = {skipped = reason}
  log.info("mount %s skipped: %s", spec.point, reason)
  return M[spec.result]
end

local function last_name(path)
  return path and path:match("([^/]+)$")
end

-- Folder of the running exe (fused game only), or nil.
local function running_exe_dir()
  local fs = love and love.filesystem
  if type(fs) ~= "table" or not fs.isFused() then return nil end
  return fs.getSourceBaseDirectory()
end

-- <lib>/steamapps/common/<this game> -> <lib>/steamapps/common/<dir>/<exe>.
-- Returns path or nil, reason. Only a sibling folder in the same Steam library.
local function sibling_exe_path(exe_dir, folder, exe)
  if type(exe_dir) ~= "string" or exe_dir == "" then
    return nil, "game folder unknown"
  end
  local dir = exe_dir:gsub("\\", "/"):gsub("/+$", "")
  local common = dir:match("^(.+)/[^/]+$")
  local steamapps = common and common:match("^(.*)/[^/]+$")
  if not steamapps or last_name(common):lower() ~= "common"
      or (last_name(steamapps) or ""):lower() ~= "steamapps" then
    return nil, "game not in a Steam library"
  end
  return common .. "/" .. folder .. "/" .. exe
end

-- Opens the exe to read and closes it at once. The error text names the path,
-- so only the errno is used. Third result: true when the exe is missing.
local function check_readable(path, open, label)
  local f, _, code = open(path, "rb")
  if f then
    f:close()
    return true
  end
  if code == ENOENT then return false, label .. " not installed", true end
  if code == EACCES then return false, label .. " exe unreadable" end
  return false, label .. " exe not opened (errno " .. tostring(code) .. ")"
end

-- Mount label -> campaign key of mod/coop/hop.lua's GAMES (the Steam app id).
M.STEAM_KEYS = {frontiers = "kr2", origins = "kr3", kr1 = "kr1"}

-- The game in another Steam library: Steam's own install folder for the
-- fixed app id plus the fixed exe name, or nil. Only when Steam says the game
-- is installed (GetAppInstallDir names the default library even when it is
-- not). Drive-letter paths only: no UNC, no "..", no control character.
-- Never log the path (it holds the player's library layout).
local function steam_exe_path(key, exe)
  local ok, transport = pcall(require, "mod.net.transport")
  if not ok or type(transport) ~= "table" or type(transport.game_installed) ~= "function"
      or type(transport.game_install_dir) ~= "function" then
    return nil
  end
  local oki, installed = pcall(transport.game_installed, key)
  if not oki or installed ~= true then return nil end
  local okd, dir = pcall(transport.game_install_dir, key)
  if not okd or type(dir) ~= "string" then return nil end
  if not dir:match("^[A-Za-z]:[\\/]") or dir:find("..", 1, true) or dir:find("%c") then
    return nil
  end
  return (dir:gsub("[\\/]+$", "")) .. "\\" .. exe
end

-- The sibling folder first (one library, rig folder copies), then Steam's
-- folder when the sibling is unknown or missing. Each path is opened once.
-- Returns path (nil when none is known), readable, reason.
local function find_exe_path(exe_dir, folder, exe, key, open, label)
  local path, why = sibling_exe_path(exe_dir, folder, exe)
  if path then
    local readable, rwhy, missing = check_readable(path, open, label)
    if readable or not missing then return path, readable, rwhy end
    why = rwhy
  end
  local steam = key and steam_exe_path(key, exe)
  if not steam then return path, false, why end
  log.debug("%s exe: from its Steam library", key)
  return steam, check_readable(steam, open, label)
end

-- Path or nil, reason (world_map.installed opens it itself).
function M.frontiers_exe_path(exe_dir, open)
  local path, _, why = find_exe_path(exe_dir, M.KRF_DIR, M.KRF_EXE, "kr2",
    open or io.open, "frontiers")
  return path, (not path) and why or nil
end

function M.origins_exe_path(exe_dir, open)
  local path, _, why = find_exe_path(exe_dir, M.KRO_DIR, M.KRO_EXE, "kr3",
    open or io.open, "origins")
  return path, (not path) and why or nil
end

-- One cdef and one ffi.load per process, shared by both mounts. cdef_done on
-- its own: after a failed ffi.load a retry reports that, not the cdef.
local physfs_loaded = nil
local cdef_done = false

-- {lib = love.dll PhysFS, to_string = C string -> Lua string} or nil, reason.
-- In the game love.dll is already loaded, so ffi.load returns that module.
function M.load_physfs()
  if physfs_loaded then return physfs_loaded end
  local ok, ffi = pcall(require, "ffi")
  if not ok or type(ffi) ~= "table" then return nil, "ffi not available" end
  if not cdef_done then
    local ok_def, err = pcall(ffi.cdef, PHYSFS_CDEF)
    if not ok_def then return nil, "ffi cdef failed: " .. tostring(err) end
    cdef_done = true
  end
  local ok_lib, lib = pcall(ffi.load, "love")
  if not ok_lib then return nil, "love.dll not loaded" end
  physfs_loaded = {lib = lib, to_string = ffi.string}
  return physfs_loaded
end

-- True only if <name> under the spec's mount point comes from the exe mounted
-- there.
local function from_exe(spec, name)
  local res, m = M[spec.result], mounts[spec.point]
  if not (res and res.rc == 1 and m) then return false end
  if type(name) ~= "string" or name:sub(1, #spec.point + 1) ~= spec.point .. "/" then
    return false
  end
  local ok, dir = pcall(m.real_dir, name)
  return ok and dir == m.path
end

-- True only if <name> under krf/ comes from the mounted Frontiers exe.
-- Love's save folder and addons sit ahead of it in the search path, so a krf/
-- folder there would be read first. Call before every read under krf/.
function M.from_frontiers(name)
  return from_exe(krf_spec(), name)
end

-- The same for kro/ and the mounted Origins exe, and only once the
-- One Kingdom gate passed: a mount made for the thunderbolt alone is not
-- visible here.
function M.from_origins(name)
  return one_kingdom_ok and from_exe(kro_spec(), name)
end

-- True only for a name in files or matching one of patterns.
local function allowed_in(files, patterns, name)
  if type(name) ~= "string" then return false end
  if files[name] then return true end
  for _, p in ipairs(patterns) do
    local m = name:match(p[1])
    if m and (not p[2] or p[2][m]) then return true end
  end
  return false
end

-- True only for a name on the allowlist above.
function M.allowed(name)
  return allowed_in(M.ALLOWED_FILES, M.ALLOWED_PATTERNS, name)
end

-- Size in bytes of an allowed krf/ file that comes from the Frontiers exe and
-- is at most max_bytes, or nil, fixed reason (size before reading).
function M.size(name, max_bytes)
  if not M.allowed(name) then return nil, "name refused" end
  if not M.from_frontiers(name) then return nil, "not from frontiers" end
  if type(fs_api) ~= "table" then return nil, "no filesystem" end
  local ok, size = pcall(fs_api.getSize, name)
  if not ok or type(size) ~= "number" or size < 0 then return nil, "size unknown" end
  if size > (max_bytes or M.MAX_CHUNK_BYTES) then return nil, "too large" end
  return size
end

-- Why a read did not bring the whole file. Love 0.10.2's
-- love.filesystem.read returns nil and a message naming the file (or a call
-- throws); only the fixed word of the first row found is kept, never text.
M.READ_ERRORS = {
  {"Could not open file", "open"},
  {"Could not read", "read"},          -- "...from file", "...file"
  {"File could not be read", "read"},
  {"Invalid read size", "size"},
  {"Does not exist", "missing"},
  -- Out of memory: LuaJIT 2.0.4 keeps every Lua object in
  -- the low 2 GB, so the one string of a 4.67 MB page can fail. LuaJIT's
  -- text (lua51.dll) comes as a throw; Love's FileData text (love.dll) as
  -- nil plus message.
  {"not enough memory", "memory"},
  {"Out of memory", "memory"},
}
local function read_why(err)
  if type(err) ~= "string" then return "none" end
  local ok, word = pcall(function()
    for _, row in ipairs(M.READ_ERRORS) do
      if err:find(row[1], 1, true) then return row[2] end
    end
  end)
  if ok and type(word) == "string" then return word end
  return "other"
end

-- The file's short name for a log line: the allowlisted name's last part,
-- only if it is plain ([%w_.-], at most 64), else "?". Never a path.
local function short_name(name)
  local s = type(name) == "string" and name:match("([^/\\]+)$")
  if s and #s <= 64 and s:match("^[%w_%.%-]+$") then return s end
  return "?"
end

-- Info lines for failed reads per map entry (screen_map.window; the time
-- off the map counts as one entry until the window changes). Info lines go
-- to the peer: a failed try ends at its first failed read, so fuse_strip
-- makes at most 3 per job; the cap also bounds the other readers.
M.READ_LOG_CAP = 8
local read_log = {entry = nil, n = 0}
local function map_entry()
  local sm = rawget(_G, "screen_map")
  return type(sm) == "table" and sm.window or nil
end

-- The Lua heap in MB with one decimal (collectgarbage "count" is KB).
local function heap_mb()
  return string.format("%.1f", collectgarbage("count") / 1024)
end

-- Love's raw message (or a throw's text) at debug only: it names the file.
-- No word of the text is kept: the fixed word and the length only.
local function raw_text(msg)
  local ok_s, s = pcall(tostring, msg)
  local n = ok_s and type(s) == "string" and #s or 0
  return string.format("%s, %d chars", read_why(msg), n)
end

-- One pcall'd fs.read of size bytes: the data, or nil, the bytes got (a
-- length, or nil when none came as a string), the fixed word, the raw text.
local function read_once(read, name, size)
  local ok, data, err = pcall(read, name, size)
  if ok and type(data) == "string" and #data == size then return data end
  local short = ok and type(data) == "string"
  local msg = err             -- Love's message; a throw's text when not ok
  if not ok then msg = data end
  return nil, short and #data or nil, read_why(msg), msg
end

-- One fs.read of size bytes: the data, or nil and "read short" (a string of
-- another length) or "read error" (a throw, nil or a non-string). Out of
-- memory: one full collection and one more read, never more. One info line
-- per failed read (at most READ_LOG_CAP per map entry, then debug): point
-- (a fixed mount word), short name, bytes got vs expected, fixed words, the
-- Lua heap (before -> after the collection). One info line with the heap at
-- the first read of each map entry, so both sides' heaps are on record.
local function checked_read(point, read, name, size)
  local entry = map_entry()
  if entry ~= read_log.entry then
    read_log.entry, read_log.n = entry, 0
    if entry ~= nil then log.info("lua heap at map entry: %s MB", heap_mb()) end
  end
  local data, got, why, msg = read_once(read, name, size)
  if data then return data end
  local mb, words = heap_mb(), why
  log.debug("%s read raw: %s", point, raw_text(msg))
  if why == "memory" then
    pcall(collectgarbage, "collect")
    mb = mb .. " -> " .. heap_mb()
    data, got, why = read_once(read, name, size)
    words = "memory then " .. (data and "whole" or why)
  end
  read_log.n = read_log.n + 1
  local say = read_log.n <= M.READ_LOG_CAP and log.info or log.debug
  if data then
    say("%s read again: %s got %d of %d bytes, love: %s, lua_mb=%s", point,
      short_name(name), #data, size, words, mb)
    return data
  end
  say("%s read %s: %s got %s of %d bytes, love: %s, lua_mb=%s", point,
    got and "short" or "error", short_name(name),
    got and tostring(got) or "none", size, words, mb)
  return nil, got and "read short" or "read error"
end

-- Bytes of a krf/ file (checked as M.size), or nil, fixed reason.
function M.read(name, max_bytes)
  local size, why = M.size(name, max_bytes)
  if not size then return nil, why end
  return checked_read(M.MOUNT_POINT, fs_api.read, name, size)
end

-- A krf/ Lua chunk compiled under a fixed chunk name, not run, or nil, reason.
-- The caller sets its environment (setfenv) before running it.
function M.load_chunk(name, max_bytes)
  local data, why = M.read(name, max_bytes)
  if not data then return nil, why end
  local fn = loadstring(data, "=" .. name)
  if not fn then return nil, "compile failed" end
  return fn, data
end

-- The same three for kro/: the Origins allowlist, from_origins,
-- the kro/ mount's filesystem, the same caps and reasons.
function M.origins_allowed(name)
  return allowed_in(M.ORIGINS_ALLOWED_FILES, M.ORIGINS_ALLOWED_PATTERNS, name)
end

function M.origins_size(name, max_bytes)
  if not M.origins_allowed(name) then return nil, "name refused" end
  if not from_exe(kro_spec(), name) then return nil, "not from origins" end
  local fs = mounts[M.KRO_MOUNT_POINT].fs
  if type(fs) ~= "table" then return nil, "no filesystem" end
  local ok, size = pcall(fs.getSize, name)
  if not ok or type(size) ~= "number" or size < 0 then return nil, "size unknown" end
  if size > (max_bytes or M.MAX_CHUNK_BYTES) then return nil, "too large" end
  return size
end

function M.origins_read(name, max_bytes)
  local size, why = M.origins_size(name, max_bytes)
  if not size then return nil, why end
  return checked_read(M.KRO_MOUNT_POINT, mounts[M.KRO_MOUNT_POINT].fs.read, name, size)
end

function M.origins_load_chunk(name, max_bytes)
  local data, why = M.origins_read(name, max_bytes)
  if not data then return nil, why end
  local fn = loadstring(data, "=" .. name)
  if not fn then return nil, "compile failed" end
  return fn, data
end

-- The same three for kr1x/: the KR1 allowlist, the running KR1
-- exe mounted at kr1x/ (from_kr1), the same caps and reasons.
function M.kr1_allowed(name)
  return allowed_in(M.KR1_ALLOWED_FILES, M.KR1_ALLOWED_PATTERNS, name)
end

-- True only if <name> under kr1x/ comes from the KR1 exe mounted there.
function M.from_kr1(name)
  return from_exe(kr1_spec(), name)
end

function M.kr1_size(name, max_bytes)
  if not M.kr1_allowed(name) then return nil, "name refused" end
  if not M.from_kr1(name) then return nil, "not from kr1" end
  local fs = mounts[M.KR1_MOUNT_POINT].fs
  if type(fs) ~= "table" then return nil, "no filesystem" end
  local ok, size = pcall(fs.getSize, name)
  if not ok or type(size) ~= "number" or size < 0 then return nil, "size unknown" end
  if size > (max_bytes or M.MAX_CHUNK_BYTES) then return nil, "too large" end
  return size
end

function M.kr1_read(name, max_bytes)
  local size, why = M.kr1_size(name, max_bytes)
  if not size then return nil, why end
  return checked_read(M.KR1_MOUNT_POINT, mounts[M.KR1_MOUNT_POINT].fs.read, name, size)
end

function M.kr1_load_chunk(name, max_bytes)
  local data, why = M.kr1_read(name, max_bytes)
  if not data then return nil, why end
  local fn = loadstring(data, "=" .. name)
  if not fn then return nil, "compile failed" end
  return fn, data
end

-- The map art other games' map screens show (mod/ui/fuse_strip.lua): each
-- game's screen_map atlas table and pages, and MAP_FILES. Each
-- pattern also sits in that game's allowlist above.
-- The world map's other files of each game, by exact name only
-- (the last row looks the whole name up in this set; no pattern): its
-- map_points.lua (the flags and road dots of a map that isn't live). Each
-- name is put on its game's allowlist here too, nothing else. The value is
-- that file's own size cap in bytes; read_map_file uses the lower
-- of it and the caller's.
local MAP_POINTS_CAP = 16 * 1024   -- map_points.lua: 6,399 / 5,905 bytes (2026)
M.MAP_FILES = {
  krf = {["krf/kr2-desktop/data/map_points.lua"] = MAP_POINTS_CAP},
  kro = {["kro/kr3-desktop/data/map_points.lua"] = MAP_POINTS_CAP},
}
for name in pairs(M.MAP_FILES.krf) do M.ALLOWED_FILES[name] = true end
for name in pairs(M.MAP_FILES.kro) do M.ORIGINS_ALLOWED_FILES[name] = true end
M.MAP_PATTERNS = {
  krf = {{IMAGES .. "screen_map%.lua$", M.TEXTURE_SIZES},
    {IMAGES .. "screen_map%-%d+%.png$", M.TEXTURE_SIZES},
    {"^(.+)$", M.MAP_FILES.krf}},
  kro = {{KRO_IMAGES .. "screen_map%.lua$", M.ORIGINS_TEXTURE_SIZES},
    {KRO_IMAGES .. "screen_map%-%d+%.png$", M.ORIGINS_TEXTURE_SIZES},
    {"^(.+)$", M.MAP_FILES.kro}},
}
M.MAX_MAP_BYTES = 8 * 1024 * 1024   -- the largest map page is 4,673,307

-- Bytes of one map file of game ("krf" or "kro"), at most max_bytes (size
-- first), or nil and a fixed reason. The name must match game's MAP_PATTERNS
-- and pass that game's reader: krf through M.read (allowlist, from_frontiers);
-- kro only once the One Kingdom gate passed (M.from_origins), then through
-- M.origins_read (allowlist, the mounted Origins exe). Never throws.
function M.read_map_file(game, name, max_bytes)
  local patterns = type(game) == "string" and M.MAP_PATTERNS[game]
  if not patterns then return nil, "unknown game" end
  if type(max_bytes) ~= "number" or not (max_bytes >= 1 and max_bytes <= M.MAX_MAP_BYTES) then
    return nil, "bad size cap"
  end
  if not allowed_in({}, patterns, name) then return nil, "name refused" end
  local own = M.MAP_FILES[game][name]
  if type(own) == "number" and own < max_bytes then max_bytes = own end
  local ok, data, why
  if game == "krf" then
    ok, data, why = pcall(M.read, name, max_bytes)
  else
    if not M.from_origins(name) then return nil, "not from origins" end
    ok, data, why = pcall(M.origins_read, name, max_bytes)
  end
  if not ok then return nil, "read error" end
  return data, why
end

-- By path: a map page as Love FileData, never as a Lua string. The
-- game's LuaJIT keeps every Lua string in the low 2 GB, where a 4.5 MB block
-- can be missing however small the Lua heap is; Love reads the file in C++
-- (newFileData(path), as font_db.lua:94 does). MAP_HEAD_BYTES: the first
-- bytes copied out through the FileData's pointer, enough for a PNG header.
local MAP_HEAD_BYTES = 32

-- One pcall'd newFileData(name): the FileData, or nil, the bytes it holds
-- (a size, or nil when none), the fixed word, the raw text.
local function filedata_once(new, name, size)
  local ok, fd, err = pcall(new, name)
  if not ok then return nil, nil, read_why(fd), fd end
  if fd == nil then return nil, nil, read_why(err), err end
  local ok_n, n = pcall(function() return fd:getSize() end)
  if not ok_n or type(n) ~= "number" then return nil, nil, "none", n end
  if n ~= size then return nil, n, "none" end
  return fd
end

-- The first bytes of a FileData as a short string, through its pointer
-- (never getString: that copies the whole file into one Lua string).
local function filedata_head(fd, size)
  local ok_f, ffi = pcall(require, "ffi")
  if not ok_f or type(ffi) ~= "table" then return nil end
  local ok, head = pcall(function()
    local p = ffi.cast("const uint8_t *", fd:getPointer())
    return ffi.string(p, math.min(size, MAP_HEAD_BYTES))
  end)
  if ok and type(head) == "string" then return head end
  return nil
end

-- checked_read's rules for a FileData: one more try after one collection on
-- "memory", the same capped info lines with the words "by path".
-- Its lines differ in text from checked_read's on purpose: tests find
-- checked_read's lines by their exact text, once.
local function checked_filedata(point, new, name, size)
  local entry = map_entry()
  if read_log.entry ~= entry then
    read_log.n, read_log.entry = 0, entry
    if entry then log.info("lua heap at map entry: %s MB", heap_mb()) end
  end
  local fd, got, why, msg = filedata_once(new, name, size)
  local head = fd and filedata_head(fd, size)
  if fd and head then return fd, size, head end
  local mb, words = heap_mb(), why
  if fd then fd, why, words = nil, "head", "head" end
  log.debug("%s read raw by path: %s", point, raw_text(msg))
  if why == "memory" then   -- one collection, then one more try
    pcall(collectgarbage, "collect")   -- frees dead FileData and strings
    mb = string.format("%s -> %s", mb, heap_mb())
    fd, got, why = filedata_once(new, name, size)
    head = fd and filedata_head(fd, size)
    if fd and not head then fd, why = nil, "head" end
    words = "memory then " .. (fd and "whole" or why)
  end
  read_log.n = read_log.n + 1
  local say = read_log.n > M.READ_LOG_CAP and log.debug or log.info
  local short = short_name(name)
  if fd then
    say("%s read again by path: %s got %d of %d bytes, love: %s, lua_mb=%s",
      point, short, size, size, words, mb)
    return fd, size, head
  end
  local kind, count = "error", "none"
  if got then kind, count = "short", tostring(got) end
  say("%s read %s by path: %s got %s of %d bytes, love: %s, lua_mb=%s",
    point, kind, short, count, size, words, mb)
  return nil, "read " .. kind
end

-- The size checks of read_map_file's reader for game, then the by-path read
-- from the same mount's filesystem.
local function filedata_by_path(game, name, max_bytes)
  local size, why, fs
  if game == "krf" then
    size, why = M.size(name, max_bytes)
    fs = fs_api
  else
    if not M.from_origins(name) then
      return nil, "not from origins"
    end
    size, why = M.origins_size(name, max_bytes)
    fs = mounts[M.KRO_MOUNT_POINT] and mounts[M.KRO_MOUNT_POINT].fs
  end
  if not size then return nil, why end
  if type(fs) ~= "table" or type(fs.newFileData) ~= "function" then
    return nil, "no filesystem"
  end
  local point = game == "krf" and M.MOUNT_POINT or M.KRO_MOUNT_POINT
  return checked_filedata(point, fs.newFileData, name, size)
end

-- read_map_file by path: the same checks in the same order, all
-- before any read (game, cap, MAP_PATTERNS, the file's own cap, then that
-- game's allowlist, exe and size), then love.filesystem.newFileData(name).
-- Returns the FileData, its size in bytes and its first MAP_HEAD_BYTES bytes
-- as a string (a PNG header for png_size), or nil and a fixed reason:
-- read_map_file's words, "read short", "read error", or "no filesystem".
-- Nothing is kept here: the caller drops the FileData once it is decoded.
-- Never throws.
-- Its check lines differ in text from read_map_file's on purpose: tests
-- find those lines by their exact text, once.
function M.read_map_filedata(game, name, max_bytes)
  local map_patterns = M.MAP_PATTERNS[type(game) == "string" and game or ""]
  if not map_patterns then return nil, "unknown game" end
  local cap_ok = type(max_bytes) == "number" and max_bytes >= 1
    and max_bytes <= M.MAX_MAP_BYTES
  if not cap_ok then return nil, "bad size cap" end
  if not allowed_in({}, map_patterns, name) then
    return nil, "name refused"
  end
  local own_cap = M.MAP_FILES[game][name]
  if type(own_cap) == "number" and own_cap < max_bytes then max_bytes = own_cap end
  local ok, fd, size, head = pcall(filedata_by_path, game, name, max_bytes)
  if not ok then return nil, "read error" end
  return fd, size, head
end

-- Cuts rects out of one atlas page: path is a page the caller
-- already checked (allowlist, exe, size). The page is decoded to ImageData
-- and only the cuts become textures; nothing keeps the page, so the garbage
-- collector frees it (Love 0.10.2 has no Object:release). img: love.image
-- (newImageData), gfx: love.graphics (newImage). rects: {x, y, w, h} each,
-- inside the page. Returns {[i] = {image, w, h}}, bytes kept, page bytes,
-- or nil and a fixed reason. Never throws.
-- A tampered atlas table can't make thousands of page-size cuts. At
-- most MAX_CROP_RECTS rects (real loads cut about 11 from a page), and the
-- cuts together never hold more bytes than the page itself.
-- A hero room page cuts its room's frames, up to 196 from
-- one page (Origins screen_map-4; Frontiers 190): kind "room" allows
-- MAX_ROOM_CROP_RECTS, the byte rule unchanged. Any other kind: the cap.
M.MAX_CROP_RECTS = 64
M.MAX_ROOM_CROP_RECTS = 256
function M.crop_page(img, gfx, path, rects, kind)
  if type(img) ~= "table" or type(gfx) ~= "table" then return nil, "no image module" end
  local cap = kind == "room" and M.MAX_ROOM_CROP_RECTS or M.MAX_CROP_RECTS
  if type(rects) == "table" and #rects > cap then return nil, "too many frames" end
  local ok, page = pcall(img.newImageData, path)
  if not ok or not page then return nil, "page not loaded" end
  local okd, pw, ph = pcall(page.getDimensions, page)
  if not okd or type(pw) ~= "number" or type(ph) ~= "number" then return nil, "page not loaded" end
  local out, kept = {}, 0
  for i, r in ipairs(type(rects) == "table" and rects or {}) do
    if type(r) ~= "table" then return nil, "frame outside its page" end
    for k = 1, 4 do
      if type(r[k]) ~= "number" or r[k] % 1 ~= 0 then return nil, "frame outside its page" end
    end
    local x, y, w, h = r[1], r[2], r[3], r[4]
    if x < 0 or y < 0 or w < 1 or h < 1 or x + w > pw or y + h > ph then
      return nil, "frame outside its page"
    end
    if kept + w * h * 4 > pw * ph * 4 then return nil, "cuts larger than the page" end
    local okc, im = pcall(function()
      local cut = img.newImageData(w, h)
      cut:paste(page, 0, 0, x, y, w, h)
      return gfx.newImage(cut)
    end)
    if not okc or not im then return nil, "frame not cut" end
    out[i] = {im, w, h}
    kept = kept + w * h * 4
  end
  return out, kept, pw * ph * 4
end

-- One KR1 hero room page kept whole, its frames quads into it. Elora's page
-- has 782 frames, over the room cap, and crop_page's caps stay as they are.
-- Only for the hero room page names
-- (screen_map_hero_room-<n>.png, screen_map_hero_room_<hero>-<n>.png) on
-- the kr1x/ allowlist, from the KR1 exe and at most MAX_WHOLE_PAGE_BYTES
-- (checked here too, not only by the caller).
-- quads: {x, y, w, h} each, at most MAX_WHOLE_PAGE_FRAMES; each must fit
-- inside the decoded page, whose sides are at most MAX_WHOLE_PAGE_SIDE (the
-- 2026 pages are 512 to 2048). Returns the page image, its width and
-- height, or nil and a fixed reason. Never throws.
M.MAX_WHOLE_PAGE_SIDE = 4096
M.MAX_WHOLE_PAGE_FRAMES = 1024
M.MAX_WHOLE_PAGE_BYTES = 16 * 1024 * 1024   -- the largest 2026 page is 4,692,022
local function whole_page_name(name)
  if type(name) ~= "string" then return false end
  if name:match("^screen_map_hero_room%-%d+%.png$") then return true end
  for _, h in ipairs(M.KR1_ROOM_HEROES) do
    if h:match(KR1_ROOM_HERO_NAME)
        and name:match("^screen_map_hero_room_" .. h .. "%-%d+%.png$") then
      return true
    end
  end
  return false
end

local function quad_inside(q, pw, ph)
  if type(q) ~= "table" then return false end
  for k = 1, 4 do
    if type(q[k]) ~= "number" or q[k] % 1 ~= 0 then return false end
  end
  local x, y, w, h = q[1], q[2], q[3], q[4]
  return x >= 0 and y >= 0 and w >= 1 and h >= 1 and x + w <= pw and y + h <= ph
end

function M.whole_page(img, gfx, path, quads)
  if type(img) ~= "table" or type(gfx) ~= "table" then return nil, "no image module" end
  if not M.kr1_allowed(path) or not whole_page_name(path:match("([^/]+)$")) then
    return nil, "not a whole page"
  end
  if not M.kr1_size(path, M.MAX_WHOLE_PAGE_BYTES) then return nil, "page not from kr1" end
  if type(quads) ~= "table" or #quads > M.MAX_WHOLE_PAGE_FRAMES then
    return nil, "too many frames"
  end
  local ok, page = pcall(img.newImageData, path)
  if not ok or not page then return nil, "page not loaded" end
  local okd, pw, ph = pcall(page.getDimensions, page)
  if not okd or type(pw) ~= "number" or type(ph) ~= "number" then return nil, "page not loaded" end
  if pw < 1 or ph < 1 or pw > M.MAX_WHOLE_PAGE_SIDE or ph > M.MAX_WHOLE_PAGE_SIDE then
    return nil, "page too large"
  end
  for _, q in ipairs(quads) do
    if not quad_inside(q, pw, ph) then return nil, "frame outside its page" end
  end
  local oki, im = pcall(gfx.newImage, page)
  if not oki or not im then return nil, "page not loaded" end
  return im, pw, ph
end

-- Length of a file inside the PhysFS search path, or -1.
local function probe_size(lib, name)
  local handle = lib.PHYSFS_openRead(name)
  if handle == nil then return -1 end
  local ok, len = pcall(function() return tonumber(lib.PHYSFS_fileLength(handle)) end)
  lib.PHYSFS_close(handle)
  return ok and len or -1
end

-- The game of the running exe. Since the campaign switch KR_GAME
-- names the loaded campaign; mod/coop/fuse_switch.lua keeps KR1's own values
-- in its `home` at the first switch, so that one wins when set.
local function exe_game(opts)
  if opts.game then return opts.game end
  local sw = package.loaded["mod.coop.fuse_switch"]
  local home = type(sw) == "table" and type(sw.home) == "table" and sw.home.KR_GAME
  return home or rawget(_G, "KR_GAME") or M.RUNNING_GAME
end

-- games: the exes that may mount (default: KR1 only).
local function do_mount(spec, opts, games)
  local game = exe_game(opts)
  if not (games or {[M.RUNNING_GAME] = true})[game] then
    return skip(spec, "running game is " .. tostring(game))
  end
  local exe_dir = opts.exe_dir
  if exe_dir == nil then
    local ok, dir = pcall(running_exe_dir)
    exe_dir = ok and dir or nil
  end
  local path, readable, why = find_exe_path(exe_dir, spec.dir, spec.exe,
    M.STEAM_KEYS[spec.label], opts.open or io.open, spec.label)
  if not path or not readable then return skip(spec, why) end
  local physfs, ffi_why = opts.physfs, nil
  if not physfs then physfs, ffi_why = M.load_physfs() end
  if not physfs then return skip(spec, ffi_why) end
  local lib = physfs.lib
  local rc = lib.PHYSFS_mount(path, spec.point, APPEND_TO_PATH)
  if rc == 0 then
    local err = lib.PHYSFS_getLastError()
    return skip(spec, "physfs: " .. (err ~= nil and physfs.to_string(err) or "no error text"))
  end
  mounts[spec.point] = {path = path, real_dir = opts.real_dir or love_real_dir,
    fs = opts.fs or (love and love.filesystem)}
  if spec.point == M.MOUNT_POINT then fs_api = opts.fs or (love and love.filesystem) end
  M[spec.result] = {rc = rc}
  local probe = spec.point .. "/" .. spec.probe
  local exists = lib.PHYSFS_exists(probe) ~= 0
  -- A shadowed probe turns the mount off for the session (the result loses rc).
  if exists and not from_exe(spec, probe) then return skip(spec, spec.shadowed) end
  local size = exists and probe_size(lib, probe) or -1
  M[spec.result] = {rc = rc, templates = exists, size = size}
  log.info("mount %s rc=%d templates=%s size=%d", spec.point, rc, tostring(exists), size)
  return M[spec.result]
end

-- Mounts once per process. opts (tests only): game, exe_dir, open, physfs,
-- real_dir, fs.
function M.mount(opts)
  if M.done then return M.result end
  M.done = true
  local spec = krf_spec()
  local ok, res = pcall(do_mount, spec, opts or {})
  if ok then return res end
  return skip(spec, "error: " .. tostring(res))
end

-- True only in a One Kingdom whose set holds Origins (the fuse gate).
local function origins_joined()
  local ok, joined = pcall(function()
    return require("mod.coop.fuse").campaign_joined(M.KRO_CAMPAIGN)
  end)
  return ok and joined == true
end

-- The one kro/ mount attempt per process (both purposes share it).
local function mount_kro_once(opts, games)
  if M.origins_done then return M.origins_result end
  M.origins_done = true
  local spec = kro_spec()
  local ok, res = pcall(do_mount, spec, opts, games)
  if ok then return res end
  return skip(spec, "error: " .. tostring(res))
end

-- Mounts the Origins exe at kro/, once per process, only in the KR1 exe and
-- in a One Kingdom with Origins. Outside those it mounts nothing, logs at
-- debug and doesn't use up the attempt: a later call may still mount. It may
-- be called while another campaign is loaded (the exe's game decides).
-- Same opts as M.mount (tests only).
function M.mount_origins(opts)
  if M.origins_done and one_kingdom_ok then return M.origins_result end
  opts = opts or {}
  local reason = nil
  local game = exe_game(opts)
  if game ~= M.RUNNING_GAME then
    reason = "running game is " .. tostring(game)
  elseif not origins_joined() then
    reason = M.KRO_NOT_JOINED
  end
  if reason then
    log.debug("mount kro skipped: %s", reason)
    return {skipped = reason}
  end
  one_kingdom_ok = true
  return mount_kro_once(opts)
end

-- The thunderbolt's switch, set by the lobby before a
-- level loads: on in a plain co-op or One Kingdom lobby where a player has
-- earned it. on = true mounts kro/ (once per process) in the KR1 or the
-- Frontiers exe, found as mount_origins finds it (a sibling folder in this
-- game's Steam library); a mount that fails logs one info line with the
-- reason (as M.mount) and leaves the switch off. on = false turns it off; the
-- mount stays (PhysFS keeps it), but mod/content/xgame_thunder.lua adds
-- nothing at the next level. Returns true when on. Never throws.
-- Same opts as M.mount (tests only).
function M.want_thunder(on, opts)
  if on ~= true then
    if M.thunder_wanted then log.info("thunder switch off") end
    M.thunder_wanted = false
    return false
  end
  opts = opts or {}
  local res = mount_kro_once(opts, M.THUNDER_GAMES)
  local was = M.thunder_wanted
  M.thunder_wanted = type(res) == "table" and res.rc == 1
  if M.thunder_wanted and not was then
    log.info("thunder switch on")
  elseif not M.thunder_wanted then
    log.debug("thunder switch stays off: %s", tostring(res and res.skipped))
  end
  return M.thunder_wanted
end

-- Mounts the running KR1 exe at kr1x/, once per process and only
-- in the KR1 exe; one "mount kr1x ..." info line either way, as M.mount.
-- Called by the loader's install, which runs only in a One Kingdom session.
-- Same opts as M.mount (tests only).
function M.mount_kr1(opts)
  if M.kr1_done then return M.kr1_result end
  M.kr1_done = true
  local spec = kr1_spec()
  local ok, res = pcall(do_mount, spec, opts or {})
  if ok then return res end
  return skip(spec, "error: " .. tostring(res))
end

return M
