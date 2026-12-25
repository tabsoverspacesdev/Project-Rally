-- Fuse campaign switch (TASK-397, docs/research/fuse-feasibility.md section 1).
-- Makes the running KR1 process read another game's tree (Frontiers mounted
-- at krf/, Origins at kro/) and back to KR1's:
--   1. KR_GAME and the KR_PATH_* globals that name the game (1.1);
--   2. the three game entries of package.path and Love's require path (1.1);
--   3. the game's data modules refilled in place, so engine files that hold
--      them in file-level locals see the new values (1.2);
--   4. the screens that read KR_GAME / IS_KR* at file load dropped from
--      package.loaded, so the director re-requires them (1.3);
--   5. director.item_props, the KUI template paths, the loaded strings and
--      the sound tables (1.4).
-- Two steps around the director's screen change (mod/coop/fuse_proof.lua):
-- M.prepare (1, 2, 4, and 3/5 loaded but not in place) before the director
-- queues the next screen with its loading screen, so the new screen and its
-- atlases come from the new tree; M.commit (3, 5) after the old screen's
-- unload_item, so the old screen, still drawn while the loading screen
-- closes, unloads by its own tables (1.5). M.switch does both at once.
-- M.prepare first checks the One Kingdom set (mod/coop/fuse.lua, TASK-396)
-- and runs the tree check (S397-1): the game must be a key of
-- the literal M.MOUNTS, and every file under its M.TREES must come from the
-- mounted exe, 1 to MAX_TREE_FILES of them; else it refuses.
-- All-or-nothing: every new module and string table is loaded before any old
-- one changes; a failure in M.prepare puts the globals and paths back and
-- changes nothing. Achievements, remote config, Steam services and the save
-- folder stay KR1's (out of scope, TASK-397).
-- TASK-387: the slot file follows the game. While switched, the storage
-- module's SLOT_FILE_FMT names the campaign's rally save (slot_%d.lua ->
-- rally_krf.lua, an autotest's slot_%d_mp_autotest.lua ->
-- rally_krf_mp_autotest.lua), so every vanilla slot read and write
-- (all/storage.lua:198-320) goes there and KR1's slot files are never
-- opened; back on kr1 the home format returns. M.commit creates a missing
-- rally save from the switched slot template with the home slot's difficulty.
local log = require("mod.logger").get("FUSE")

local M = {}

M.MOUNTS = { kr1 = "", kr2 = "krf/", kr3 = "kro/" }  -- kr1: KR1's own tree
M.GLOBALS = { "KR_GAME", "KR_PATH_GAME", "KR_PATH_GAME_TARGET", "KR_PATH_ASSETS_GAME_TARGET" }

-- Data tables, same module name in every game (1.2), refilled in place.
-- Left KR1's: achievements_handlers, data.achievements_data (blocker 7),
-- data.remote_config_defaults, data.platform_services_ids (blocker 8).
M.DATA_MODULES = {
  "game_settings", "upgrades", "data.tower_menus_data", "data.slot_template",
  "data.game_debug_data", "map_decos_functions", "data.director_data", "data.iap_data",
  "data.map_animations_paths", "data.credits_data", "data.map_points", "data.game_gui_data",
  "data.map_data",
}
-- Refilled at prepare already: the loading screen between the two maps is
-- built at the director's queue (director.lua queue_load_item_named,
-- screen_loading:update_required_textures + init), after prepare set the new
-- game's asset paths and before the commit. It picks its art from
-- data.director_data loading_image_name (screen_loading.lua:17, :32-50), so
-- KR1's table there named loading_grass, an atlas KRF lacks (KImageView
-- set_image, kui.lua:646 nil ss). Only director.lua:41 reads it otherwise,
-- through its own item_props reference (after_commit swaps that).
M.EARLY_MODULES = { "data.director_data" }
-- Re-required by the engine itself on next use (A:load keeps it unless DEBUG).
M.DROP_MODULES = { "data.game_animations" }
-- Screens that read KR_GAME / IS_KR* or hold the data above at file load (1.3).
M.SCREEN_MODULES = { "screen_map", "game", "game_gui", "screen_loading", "screen_slots" }
M.SCREEN_PREFIXES = { "", "all-desktop.", "all." }  -- names the mod looks them up by

-- Trees of a game under its mount (1.1); every file in them must come from
-- the mounted exe before a switch (fuse-feasibility.md section 2, item 2).
-- S400-1: Origins' roots are these literals, never kro/ itself.
M.TREES = {
  kr2 = { "krf/kr2", "krf/kr2-desktop", "krf/_assets/kr2-desktop" },
  kr3 = { "kro/kr3", "kro/kr3-desktop", "kro/_assets/kr3-desktop" },
}
M.MAX_TREE_FILES = 20000   -- a game's tree is ~1,500 Lua files plus its art
-- Every listed name, files and folders (S659S3-1: planted empty folders or
-- chained junctions). The exes hold 1,284 / 1,521 / 1,522 (kr1/kr2/kr3).
M.MAX_TREE_ITEMS = 24000

M.home = nil   -- KR1's own global values, kept at the first switch

-- TASK-387: rally save names by game; "slot_%d" at the start of the home
-- format becomes this name. M.home_fmt: the storage format on kr1, kept at
-- each prepare that leaves kr1.
M.RALLY_NAMES = { kr2 = "rally_krf", kr3 = "rally_kro" }
M.home_fmt = nil
M.DIFFICULTY_MIN, M.DIFFICULTY_MAX = 1, 3   -- easy .. hard (all/constants.lua:348-350)
M.DIFFICULTY_DEFAULT = 2                    -- DIFFICULTY_NORMAL

-- The rally format for game from the home format, or nil, reason.
function M.rally_fmt(fmt, game)
  local name = M.RALLY_NAMES[game]
  if not name then return nil, "no rally save for " .. tostring(game) end
  if type(fmt) ~= "string" or not fmt:find("^slot_%%d") then
    return nil, "slot file format " .. tostring(fmt):sub(1, 40) .. " does not start slot_%d"
  end
  return (fmt:gsub("^slot_%%d", name))
end

local function first_line(s)
  return (tostring(s):match("^[^\n]*"))
end

local function current_values()
  local v = {}
  for _, name in ipairs(M.GLOBALS) do v[name] = rawget(_G, name) end
  return v
end

-- The KR_* values for game, or nil, reason. kr1 is KR1's own (M.home);
-- another game is the same layout under its mount (main.lua:85-94).
function M.values(game)
  local mount = M.MOUNTS[game]
  if not mount then return nil, "unknown game " .. tostring(game) end
  local home = M.home
  if not home then return nil, "not started from kr1" end
  if game == "kr1" then
    local v = {}
    for k, x in pairs(home) do v[k] = x end
    return v
  end
  local target = rawget(_G, "KR_TARGET") or "desktop"
  local root = rawget(_G, "KR_PATH_ROOT") or ""
  return {
    KR_GAME = game,
    KR_PATH_GAME = root .. mount .. game,
    KR_PATH_GAME_TARGET = root .. mount .. game .. "-" .. target,
    KR_PATH_ASSETS_GAME_TARGET = root .. mount .. "_assets/" .. game .. "-" .. target,
  }
end

-- The require-path entries main.lua builds from KR_GAME (main.lua:72-73, :78).
function M.require_entries(v)
  return {
    v.KR_PATH_GAME_TARGET .. "/?.lua",
    v.KR_PATH_GAME .. "/?.lua",
    v.KR_PATH_ASSETS_GAME_TARGET .. "/?.lua",
  }
end

-- path with every entry equal to old[i] replaced by new[i], or nil, reason
-- when one of old is not an entry of path.
function M.swap_entries(path, old, new)
  if type(path) ~= "string" then return nil, "no path" end
  local parts, seen = {}, {}
  for part in (path .. ";"):gmatch("([^;]*);") do
    for i, o in ipairs(old) do
      if part == o then
        part = new[i]
        seen[i] = true
        break
      end
    end
    parts[#parts + 1] = part
  end
  for i, o in ipairs(old) do
    if not seen[i] then return nil, "entry " .. o .. " not on the path" end
  end
  return table.concat(parts, ";")
end

-- Empties old and copies new's fields into it; old stays the table every
-- captured local holds. (prepare calls the local; commit calls M.refill.)
local function refill(old, new)
  for k in pairs(old) do old[k] = nil end
  for k, x in pairs(new) do old[k] = x end
  return old
end
M.refill = refill

-- The module freshly loaded from the current paths; package.loaded keeps
-- the old one. Returns the table or nil, reason.
local function load_fresh(name)
  local old = package.loaded[name]
  package.loaded[name] = nil
  local ok, mod = pcall(require, name)
  package.loaded[name] = old
  if not ok then return nil, first_line(mod) end
  if type(mod) ~= "table" then return nil, "not a table" end
  return mod
end

local function love_fs()
  local l = rawget(_G, "love")
  return type(l) == "table" and l.filesystem or nil
end

local function now()
  local l = rawget(_G, "love")
  if type(l) == "table" and l.timer and l.timer.getTime then return l.timer.getTime() end
  return os.clock()
end

-- TASK-659 steps: the time since t0 as a step of the running world map
-- move (mod/coop/world_move.lua's steps line); nothing without one.
local function step(name, t0)
  local wm = package.loaded["mod.coop.world_move"]
  if type(wm) == "table" and wm.move and type(wm.step) == "function" then
    pcall(wm.step, name, now() - t0)
  end
end

-- The check that a name comes from game's mounted exe, or nil, reason.
-- Frontiers is mounted at boot (xgame.result); Origins here, on first use
-- (TASK-400: xgame.mount_origins, once per process, which mounts nothing
-- outside a One Kingdom that joined Origins).
local function exe_check(game, xgame)
  if game == "kr3" then
    local res = type(xgame.mount_origins) == "function" and xgame.mount_origins() or nil
    if not (type(res) == "table" and res.rc == 1 and type(xgame.from_origins) == "function") then
      return nil, "Origins is not mounted"
    end
    return xgame.from_origins
  end
  if not (xgame.result and xgame.result.rc == 1) then return nil, "Frontiers is not mounted" end
  return xgame.from_frontiers
end

-- Counts the files under each tree of game and how many do not come from the
-- mounted exe (xgame.from_frontiers / from_origins). Returns {files, foreign,
-- ms} or nil, reason. Lists directories only; reads no file; refuses past
-- MAX_TREE_ITEMS listed names (files and folders together).
function M.tree_check(game)
  local trees = M.TREES[game]
  if not trees then return nil, "no tree list for " .. tostring(game) end
  local ok_x, xgame = pcall(require, "mod.content.xgame")
  if not (ok_x and type(xgame) == "table") then
    return nil, (game == "kr3" and "Origins" or "Frontiers") .. " is not mounted"
  end
  local from_exe, why = exe_check(game, xgame)
  if not from_exe then return nil, why end
  local fs = love_fs()
  local t0, files, foreign, items = now(), 0, 0, 0
  local stack = {}
  for i, t in ipairs(trees) do stack[i] = t end
  while #stack > 0 do
    local dir = table.remove(stack)
    for _, item in ipairs(fs.getDirectoryItems(dir)) do
      items = items + 1
      if items > M.MAX_TREE_ITEMS then
        return nil, "more than " .. M.MAX_TREE_ITEMS .. " files and folders"
      end
      local name = dir .. "/" .. item
      if fs.isDirectory(name) then
        stack[#stack + 1] = name
      else
        files = files + 1
        if not from_exe(name) then foreign = foreign + 1 end
        if files > M.MAX_TREE_FILES then
          return nil, "more than " .. M.MAX_TREE_FILES .. " files"
        end
      end
    end
  end
  return { files = files, foreign = foreign, ms = math.floor((now() - t0) * 1000 + 0.5) }
end

-- The switch rule (S397-1/2): game is a key of M.TREES, every file under its
-- trees comes from the mounted exe, and there are 1 to MAX_TREE_FILES of
-- them. Logs one line. Returns the counts or nil, reason.
function M.tree_ok(game)
  local ok, tc, why = pcall(M.tree_check, game)
  if not ok then tc, why = nil, "tree check failed: " .. first_line(tc) end
  if tc and (tc.foreign > 0 or tc.files == 0) then
    tc, why = nil, string.format("tree check %s: %d of %d files not from the mounted exe",
      game, tc.foreign, tc.files)
  end
  if not tc then
    log.error("tree check %s refused: %s", tostring(game), tostring(why))
    return nil, why
  end
  log.info("tree check %s: %d files, all from the mounted exe, ms=%d", game, tc.files, tc.ms)
  return tc
end

local function set_state(values, path, req_path)
  for _, name in ipairs(M.GLOBALS) do rawset(_G, name, values[name]) end
  package.path = path
  local fs = love_fs()
  if req_path and fs and fs.setRequirePath then fs.setRequirePath(req_path) end
end

-- Every new table, before anything changes: {data = {name = new},
-- strings = {locale = new}} or nil, reason.
-- A data module can require another one at file load: Frontiers'
-- kr2-desktop/data/map_data.lua requires map_decos_functions and indexes
-- deco_fn.m1.unlock (its line 240), which KR1's table lacks. So while the
-- list loads, each module already staged is the one package.loaded hands
-- out (DATA_MODULES lists the required ones first); KR1's tables go back
-- into package.loaded before stage returns, on success and on failure.
local function stage()
  local staged = { data = {}, strings = {} }
  local olds = {}
  local function put_back()
    for name, old in pairs(olds) do package.loaded[name] = old end
  end
  for _, name in ipairs(M.DATA_MODULES) do
    if type(package.loaded[name]) == "table" then
      local mod, why = load_fresh(name)
      if not mod then
        put_back()
        return nil, "module " .. name .. ": " .. why
      end
      staged.data[name] = mod
      olds[name] = package.loaded[name]
      package.loaded[name] = mod
    end
  end
  put_back()
  local i18n = package.loaded["i18n"]
  if type(i18n) == "table" and type(i18n.msgs) == "table" then
    for locale in pairs(i18n.msgs) do
      local mod, why = load_fresh("strings." .. locale)
      if not mod then return nil, "strings." .. locale .. ": " .. why end
      staged.strings[locale] = mod
    end
  end
  return staged
end

local function drop_screens()
  local n = 0
  for _, name in ipairs(M.SCREEN_MODULES) do
    for _, prefix in ipairs(M.SCREEN_PREFIXES) do
      if package.loaded[prefix .. name] ~= nil then
        package.loaded[prefix .. name] = nil
        n = n + 1
      end
    end
  end
  for _, name in ipairs(M.DROP_MODULES) do package.loaded[name] = nil end
  return n
end

-- The game's director: main.handler (main.lua:226-230), else the global
-- all/director.lua defines.
function M.director()
  local m = rawget(_G, "main")
  local d = type(m) == "table" and m.handler or nil
  if type(d) == "table" and type(d.queue_load_item_named) == "function" then return d end
  return rawget(_G, "director")
end

-- After the commit: the director's item table, KUI paths, the mod's own
-- per-game cache. Each guarded; none can undo the switch.
-- S21B-2: the per-game cache goes first, in its own pcall, so a throw in a
-- later step (kdb:init) can never leave the last game's hero list on for the
-- new game's slot (save_sync's check prunes the slot against that list).
local function after_commit(v)
  local function guarded(what, ok, err)
    if not ok then
      log.error("switch to %s: %s failed: %s", tostring(v.KR_GAME), what, first_line(err))
    end
  end
  local profile = package.loaded["mod.coop.game_profile"]
  if type(profile) == "table" and type(profile._reset) == "function" then
    guarded("game_profile reset", pcall(profile._reset))
  end
  local dir = M.director()
  local dd = package.loaded["data.director_data"]
  if type(dir) == "table" and type(dd) == "table" and dd.item_props then
    guarded("director item_props", pcall(function() dir.item_props = dd.item_props end))
  end
  local kdb = package.loaded["klove.kui_db"]
  if type(kdb) == "table" and type(kdb.init) == "function" then
    local all = rawget(_G, "KR_PATH_ALL_TARGET") or "all-desktop"
    guarded("KUI templates", pcall(kdb.init, kdb, v.KR_PATH_GAME_TARGET
      .. "/data/kui_templates;" .. all .. "/data/kui_templates", kdb.reload))
  end
  -- The unknown-hero slot check (save_sync) on before the new game's slot
  -- opens; once per storage table, so a run that started in KR1 has it.
  local ss = package.loaded["mod.coop.save_sync"]
  if type(ss) ~= "table" then
    local ok, mod = pcall(require, "mod.coop.save_sync")
    ss = ok and mod or nil
  end
  if type(ss) == "table" and type(ss.install_slot_check) == "function" then
    pcall(ss.install_slot_check)
  end
  -- TASK-387c: the co-op hooks on screen_map / game_gui (the host's
  -- start_level, go_to_map, restart, hero room, wave controls) sit on the
  -- tables just dropped; forget them so the next update hooks the new ones.
  local hooks = package.loaded["mod.hooks.game_hooks"]
  if type(hooks) == "table" and type(hooks.forget_screen_hooks) == "function" then
    guarded("screen hooks", pcall(hooks.forget_screen_hooks))
  end
end

-- F-3 (W17C audit): the shop purse and bag (shop_gems coop_gems / coop_bag)
-- follow the player across a switch in a One Kingdom session, never in
-- Classic. KR1's co-op save is their home (save_sync writes the GEM= / BAG=
-- lines to KR1's record from any game); a rally save only mirrors them:
--   * prepare reads them from the save being left: KR1's, or a rally save
--     this process carried them into (else nothing is carried, so a rally
--     save that never had them can't zero KR1's purse);
--   * commit sets them into the new game's save after its record is in
--     (saved, unless a joiner: its saves are refused);
--   * on a rally save, a fresh copy of the slot (a forced load at a level
--     start, a dropped cache) gets the values the last copy held.
M.shop_live = nil   -- {fmt, tbl}: the rally format carried into, the table holding them

local function shop_gems_mod()
  local sg = package.loaded["mod.coop.shop_gems"]
  if type(sg) ~= "table" then
    local ok, r = pcall(require, "mod.coop.shop_gems")
    sg = ok and r or nil
  end
  if type(sg) == "table" and type(sg.sanitize_gems) == "function"
      and type(sg.sanitize_bag) == "function" then
    return sg
  end
  return nil
end

-- One Kingdom (fuse) and the shop's own fail-closed ruleset gate.
local function shop_carry_on(sg)
  local ok, on = pcall(function()
    local fuse = package.loaded["mod.coop.fuse"]
    return type(fuse) == "table" and type(fuse.is_one_kingdom) == "function"
      and fuse.is_one_kingdom() == true and sg.enabled() == true
  end)
  return ok and on == true
end

-- {gems, bag} of slot, sanitized, or nil.
local function shop_values(sg, slot)
  if type(slot) ~= "table" then return nil end
  local ok, gems, bag = pcall(function()
    return sg.sanitize_gems(rawget(slot, sg.GEMS_KEY)), sg.sanitize_bag(rawget(slot, sg.BAG_KEY))
  end)
  if not ok or type(bag) ~= "table" then return nil end
  return { gems = gems, bag = bag }
end

local function shop_same(a, b)
  if a.gems ~= b.gems then return false end
  for k, n in pairs(a.bag) do if b.bag[k] ~= n then return false end end
  for k, n in pairs(b.bag) do if a.bag[k] ~= n then return false end end
  return true
end

local function shop_set(sg, slot, v)
  local bag = {}
  for k, n in pairs(v.bag) do bag[k] = n end
  slot[sg.GEMS_KEY] = v.gems
  slot[sg.BAG_KEY] = bag
end

-- A load of the active slot in the carried rally format that is not the
-- table holding the values gets them; it holds them from then on.
local function shop_follow(storage, idx, data)
  local live = M.shop_live
  if not live or type(data) ~= "table" or data == live.tbl then return data end
  if storage.SLOT_FILE_FMT ~= live.fmt then return data end
  if idx ~= nil and idx ~= storage.active_slot_idx then return data end
  local sg = shop_gems_mod()
  local v = sg and shop_values(sg, live.tbl)
  if v then
    shop_set(sg, data, v)
    live.tbl = data
  end
  return data
end

-- prepare: the values of the save being left, when they are carried.
local function shop_carry_out(storage, from)
  local sg = shop_gems_mod()
  if not (sg and type(storage) == "table" and shop_carry_on(sg)) then return nil end
  local live = M.shop_live
  if from ~= "kr1" and not (live and storage.SLOT_FILE_FMT == live.fmt) then return nil end
  local ok, slot = pcall(storage.load_slot, storage)
  return ok and shop_values(sg, slot) or nil
end

-- Step 1 of a switch to game ("kr1", "kr2", "kr3"): globals and require
-- paths set, every new table loaded (not yet in place), screens dropped.
-- Run it before the director queues the next screen. Returns {from, to,
-- screens} or nil, reason (nothing changed).
function M.prepare(game)
  if M.staged then return nil, "a switch is waiting for its commit" end
  if M.MOUNTS[game] == nil then return nil, "unknown game " .. tostring(game) end
  if game ~= "kr1" then   -- S397-1: the checks run here, whoever calls
    -- TASK-396 gate: another campaign only in a One Kingdom that joined it.
    local ok_f, fuse = pcall(require, "mod.coop.fuse")
    if not (ok_f and type(fuse) == "table" and fuse.campaign_joined(game)) then
      return nil, "not a One Kingdom session with " .. game
    end
    local t_tree = now()
    local tc, tc_why = M.tree_ok(game)
    step("tree", t_tree)
    if not tc then return nil, tc_why end
  end
  local from = rawget(_G, "KR_GAME")
  if not M.home then
    if from ~= "kr1" then return nil, "not started from kr1" end
    M.home = current_values()
  end
  if from == game then return nil, "already " .. tostring(game) end
  local new_v, why = M.values(game)
  if not new_v then return nil, why end
  -- TASK-387: the slot format of game, before anything changes.
  -- The home slot's difficulty for a new rally save is read here, while the
  -- format is still the home one, so commit reads no slot before its format.
  local storage, slot_fmt, home_diff = package.loaded["storage"], nil, nil
  if type(storage) == "table" then
    if from == "kr1" then M.home_fmt = storage.SLOT_FILE_FMT end
    if game == "kr1" then
      slot_fmt = M.home_fmt
      if not slot_fmt then return nil, "no home slot file format" end
    else
      local fmt_why
      slot_fmt, fmt_why = M.rally_fmt(M.home_fmt, game)
      if not slot_fmt then return nil, fmt_why end
      local ok_h, home = pcall(storage.load_slot, storage)
      home_diff = ok_h and type(home) == "table" and home.difficulty or nil
    end
  end
  local shop_v = shop_carry_out(storage, from)   -- F-3, while the format is from's
  local old_v = current_values()
  local old_e, new_e = M.require_entries(old_v), M.require_entries(new_v)
  local old_path = package.path
  local path, path_why = M.swap_entries(old_path, old_e, new_e)
  if not path then return nil, "package.path: " .. path_why end
  local fs = love_fs()
  local old_req, req = nil, nil
  if fs and fs.getRequirePath then
    old_req = fs.getRequirePath()
    local req_why
    req, req_why = M.swap_entries(old_req, old_e, new_e)
    if not req then return nil, "require path: " .. req_why end
  end

  set_state(new_v, path, req)
  local t_stage = now()
  local staged, stage_why = stage()
  step("stage", t_stage)
  if not staged then
    set_state(old_v, old_path, old_req)
    return nil, stage_why
  end

  staged.values = new_v
  staged.slot_fmt, staged.home_diff = slot_fmt, home_diff
  staged.shop = shop_v
  M.staged = staged
  -- The loading screen is built at the director's queue, before the commit:
  -- refill its tables now (M.EARLY_MODULES; commit refills them again).
  for _, name in ipairs(M.EARLY_MODULES) do
    if staged.data[name] then refill(package.loaded[name], staged.data[name]) end
  end
  local t_drop = now()
  local screens = drop_screens()
  step("drop", t_drop)
  return { from = from, to = game, screens = screens }
end

-- The sound tables of the switched game (sound_db:init, director.lua:46-58),
-- or nil, reason.
local function init_sounds(path)
  local S = package.loaded["sound_db"]
  if type(S) ~= "table" or type(S.init) ~= "function" then return nil, "no sound_db" end
  local fs = love_fs()
  if not (fs and fs.exists and fs.exists(path .. "/sounds.lua")) then
    return nil, "no sounds.lua under the game's assets"
  end
  local ok, err = pcall(S.init, S, path)
  if not ok then return nil, first_line(err) end
  return true
end

-- TASK-387: the rally save, its format already set. A missing one is
-- created (storage:create_slot, all/storage.lua:314, from the slot template
-- just refilled) with the home slot's difficulty (else normal), so the map's
-- difficulty picker (screen_map.lua:787) does not open. Returns "loaded" or
-- "created, difficulty <n>", or nil, reason.
-- TASK-387c: a co-op joiner's rally save is never created: the co-op save
-- sink refuses every slot write while joined (mod/coop/save_sync.lua
-- refuses), and nothing may land in the joiner's save folder. Its own rally
-- file is read as it is; without one the map gets M.memory_slot, a slot
-- made from the template in memory, which storage.load_slot hands out (also
-- a forced load, all/systems.lua:55) while the format is the one it was
-- made for. Cleared at every commit.
M.memory_slot = nil   -- {fmt, data}
-- Keys the game adds to every loaded slot (SLOT_ADDITIONAL_DATA,
-- all/storage.lua:66-69 in the 2026 build).
M.SLOT_ADDITIONAL = { gems = 0, bag = {} }

local function joiner()
  local ss = package.loaded["mod.coop.save_sync"]
  return type(ss) == "table" and type(ss.is_joiner_session) == "function"
    and ss.is_joiner_session() == true
end

-- storage.load_slot wrapped once (original kept on storage).
-- TASK-698 BUG-1: the memory slot only while joined. Once the session is
-- over (save_sync's end takes it back: M.end_memory_slot) a load reads the
-- file; should one still be set then, the file wins as soon as it is there.
local function install_memory_load(storage)
  if storage._mp_fuse_original_load_slot then return end
  storage._mp_fuse_original_load_slot = storage.load_slot
  local function load_inner(self, idx, force)
    local mem = M.memory_slot
    if mem and self.SLOT_FILE_FMT == mem.fmt then
      if joiner() then return mem.data end
      local data = storage._mp_fuse_original_load_slot(self, idx, force)
      if data == nil then return mem.data end
      M.memory_slot = nil
      return data
    end
    return storage._mp_fuse_original_load_slot(self, idx, force)
  end
  storage.load_slot = function(self, idx, force)
    local data = load_inner(self, idx, force)
    local ok, out = pcall(shop_follow, self, idx, data)   -- F-3
    if ok then return out end
    return data
  end
end

-- TASK-698 BUG-1: the session end takes the memory slot back ({fmt, data},
-- or nil when there was none); save_sync then reads or creates the file.
function M.end_memory_slot()
  local mem = M.memory_slot
  M.memory_slot = nil
  return mem
end

-- The joiner's slot in memory. Returns how or nil, reason.
local function memory_rally(storage, diff)
  local slot = storage:new_slot(storage.active_slot_idx)
  if type(slot) ~= "table" then return nil, "no slot template" end
  slot.difficulty = diff
  for k, v in pairs(M.SLOT_ADDITIONAL) do
    if slot[k] == nil then slot[k] = type(v) == "table" and {} or v end
  end
  install_memory_load(storage)
  M.memory_slot = { fmt = storage.SLOT_FILE_FMT, data = slot }
  return "in memory, co-op joiner, difficulty " .. tostring(diff)
end

local function open_rally(storage, home_diff)
  local own = joiner()
  if storage:load_slot() ~= nil then return own and "loaded, co-op joiner" or "loaded" end
  local diff = home_diff
  if not (type(diff) == "number" and diff == math.floor(diff) and diff >= M.DIFFICULTY_MIN
      and diff <= M.DIFFICULTY_MAX) then
    diff = rawget(_G, "DIFFICULTY_NORMAL") or M.DIFFICULTY_DEFAULT
  end
  if own then return memory_rally(storage, diff) end
  local slot = storage:create_slot(storage.active_slot_idx)
  if type(slot) ~= "table" then return nil, "could not create it" end
  slot.difficulty = diff
  storage:save_slot(slot)
  return "created, difficulty " .. tostring(diff)
end

-- TASK-387: the storage slot format of the staged game, set first in the
-- commit (S387a-2: before any step that can throw, so the switched game
-- never reads or writes the other game's slot file; nothing here can
-- throw). Returns the storage module, or nil when there is nothing to set.
local function set_slot_format(fmt)
  local storage = package.loaded["storage"]
  if not fmt or type(storage) ~= "table" then return nil end
  storage.SLOT_FILE_FMT = fmt
  return storage
end

-- TASK-387: after the refill (the slot template is the new game's): the
-- rally save opened or created. Returns how or nil, reason.
local function open_slot_file(storage, home_diff, game)
  M.memory_slot = nil
  if not storage then return nil, "no storage" end
  if game == "kr1" then return "home" end
  local ok, how, why = pcall(open_rally, storage, home_diff)
  if not ok then return nil, first_line(how) end
  return how, why
end

-- F-3: the carried purse and bag (prepare's, nil = none) into the new
-- game's slot, after its record is in.
local function shop_carry_in(storage, v, game)
  M.shop_live = nil
  local sg = shop_gems_mod()
  if not (v and sg and type(storage) == "table") then return end
  local ok, data = pcall(storage.load_slot, storage)
  if not ok or type(data) ~= "table" then
    log.error("[SHOP_CARRY] %s: no save to carry the purse into", tostring(game))
    return
  end
  local have = shop_values(sg, data)
  local changed = not (have and shop_same(have, v))
  if changed then   -- written only when they differ (no save at a plain trip)
    shop_set(sg, data, v)
    if not joiner() then
      local oks, err = pcall(storage.save_slot, storage, data)
      if not oks then log.error("[SHOP_CARRY] %s: save failed: %s", game, first_line(err)) end
    end
  end
  if game ~= "kr1" then
    install_memory_load(storage)
    M.shop_live = { fmt = storage.SLOT_FILE_FMT, tbl = data }
  end
  local n = 0
  for _, c in pairs(v.bag) do n = n + c end
  log.info("[SHOP_CARRY] to %s gems=%d bag_items=%d changed=%s", tostring(game), v.gems, n,
    tostring(changed))
end

-- Step 2: the slot file format (TASK-387), the staged tables in place,
-- strings, director.item_props, KUI paths, the rally save, sounds. Run it
-- after the old screen's director:unload_item (its textures and sound groups
-- unload by the old tables). Returns {modules, sounds = true or reason,
-- slot = how or reason}, or nil, reason when nothing was prepared.
function M.commit()
  local staged = M.staged
  if not staged then return nil, "nothing prepared" end
  M.staged = nil
  local v = staged.values
  local t_part = now()
  local storage = set_slot_format(staged.slot_fmt)
  local modules = 0
  for name, mod in pairs(staged.data) do
    M.refill(package.loaded[name], mod)
    modules = modules + 1
  end
  -- TASK-471: the refill emptied "upgrades", taking the joiner's host
  -- upgrades wrap on set_levels with it (lockstep.install_upgrade_hook).
  -- Wrap the new game's own before its first level start (all/systems.lua:57).
  local ls = package.loaded["mod.net.lockstep"]
  if type(ls) == "table" and type(ls.install_upgrade_hook) == "function" then
    local ok_up, up_err = pcall(ls.install_upgrade_hook)
    if not ok_up then
      log.error("switch to %s: upgrades hook not set: %s", v.KR_GAME, first_line(up_err))
    end
  end
  step("commit:refill", t_part)
  t_part = now()
  local i18n = package.loaded["i18n"]
  for locale, mod in pairs(staged.strings) do
    package.loaded["strings." .. locale] = mod
    i18n.msgs[locale] = mod
  end
  step("commit:strings", t_part)
  t_part = now()
  local ok, err = pcall(after_commit, v)
  if not ok then log.error("switch to %s: director/KUI step failed: %s", v.KR_GAME,
    first_line(err)) end
  step("commit:kui", t_part)
  t_part = now()
  local slot, slot_why = open_slot_file(storage, staged.home_diff, v.KR_GAME)
  step("commit:slot", t_part)
  if slot then
    log.info("slot file %s (%s)", tostring(staged.slot_fmt), slot)
    -- TASK-477 L4, TASK-455 fix 2: this game's pending co-op record (its
    -- won levels, xp, a borrow's xp, skill ranks), now its data and save are
    -- in. One call; save_sync decides how while joined.
    local ss = package.loaded["mod.coop.save_sync"]
    if type(ss) == "table" and type(ss.apply_after_switch) == "function" then
      t_part = now()
      local ok_a, err_a = pcall(ss.apply_after_switch)
      step("commit:save_sync", t_part)
      if not ok_a then log.error("co-op record after the switch: %s", first_line(err_a)) end
    end
    shop_carry_in(storage, staged.shop, v.KR_GAME)
  elseif staged.slot_fmt then
    log.error("slot file %s: %s", tostring(staged.slot_fmt), tostring(slot_why))
  end
  t_part = now()
  local sounds, why = init_sounds(v.KR_PATH_ASSETS_GAME_TARGET .. "/sounds")
  step("commit:sounds", t_part)
  return { modules = modules, sounds = sounds or why, slot = slot or slot_why }
end

-- Both steps at once (no screen between them). Returns {from, to, screens,
-- modules, sounds} or nil, reason.
function M.switch(game)
  local res, why = M.prepare(game)
  if not res then return nil, why end
  local done = M.commit()
  res.modules, res.sounds = done.modules, done.sounds
  return res
end

-- TASK-614: the host's home upgrade tree of a game, read from its One
-- Kingdom save on disk (docs/research/home-upgrade-trees-for-ported-towers.md
-- step 1). kr1 = the co-op slot (save_sync.COOP_SLOT_IDX) in the home slot
-- format; kr2 / kr3 = that format's rally save (M.rally_fmt). The home format
-- is storage.SLOT_FILE_FMT while KR1 runs and it is a slot_%d name, else
-- M.home_fmt (kept at each prepare that leaves kr1).
M.HOME_GAMES = { kr1 = true, kr2 = true, kr3 = true }
M.HOME_FMT_PATTERN = "^slot_%%d[%w_%-]*%.lua$"   -- slot_%d.lua, slot_%d_mp_autotest.lua
M.HOME_SLOT_MAX = 99
M.HOME_SAVE_BYTES_MAX = 1048576   -- a slot file is a few KB
M.HOME_UPGRADES_MAX = 16          -- six classes per game
M.HOME_LEVELS_MAX = 100           -- KR1 has 26 map flags

local function home_slot_fmt(storage)
  local running = rawget(_G, "KR_GAME")
  local fmt = storage.SLOT_FILE_FMT
  if (running == nil or running == "kr1") and type(fmt) == "string"
      and fmt:find(M.HOME_FMT_PATTERN) then
    return fmt
  end
  fmt = M.home_fmt
  if type(fmt) == "string" and fmt:find(M.HOME_FMT_PATTERN) then return fmt end
  return nil
end

-- The save file name of game (a key of M.HOME_GAMES), or nil, why.
local function home_save_name(storage, game)
  local fmt = home_slot_fmt(storage)
  if not fmt then return nil, "no home slot file format" end
  if game ~= "kr1" then return M.rally_fmt(fmt, game) end
  local ss = package.loaded["mod.coop.save_sync"]
  local idx = type(ss) == "table" and ss.COOP_SLOT_IDX or nil
  if not (type(idx) == "number" and idx == math.floor(idx) and idx >= 1
      and idx <= M.HOME_SLOT_MAX) then
    return nil, "no co-op slot index"
  end
  return string.format(fmt, idx)
end

-- String keys with number values of up, at most HOME_UPGRADES_MAX entries.
local function copy_levels(up)
  local out, n = {}, 0
  for k, v in pairs(up) do
    n = n + 1
    if n > M.HOME_UPGRADES_MAX then
      return nil, "more than " .. M.HOME_UPGRADES_MAX .. " upgrades"
    end
    if type(k) == "string" and type(v) == "number" then out[k] = v end
  end
  return out
end

local function read_home_save(game)
  local storage = package.loaded["storage"]
  if type(storage) ~= "table" or type(storage.load_lua) ~= "function" then
    return nil, "no storage"
  end
  local name, why = home_save_name(storage, game)
  if not name then return nil, why end
  local fs = love_fs()
  if not (fs and type(fs.exists) == "function" and type(fs.getSize) == "function") then
    return nil, "no filesystem"
  end
  if not fs.exists(name) then return nil, "no file " .. name end
  local size = fs.getSize(name)
  if type(size) ~= "number" or size > M.HOME_SAVE_BYTES_MAX then
    return nil, "file " .. name .. " size " .. tostring(size)
  end
  local data = storage:load_lua(name)
  if type(data) ~= "table" then return nil, "file " .. name .. " unreadable" end
  return data, name
end

local function read_upgrades(game)
  local data, name = read_home_save(game)
  if not data then return nil, name end
  if type(data.upgrades) ~= "table" then return nil, "file " .. name .. " has no upgrades" end
  return copy_levels(data.upgrades)
end

-- {[i] = {campaign, heroic, iron, stars}} from a slot's levels table
-- (GAME_MODE_CAMPAIGN 1, HEROIC 2, IRON 3, all/constants.lua:344-346), for
-- i in 1..HOME_LEVELS_MAX.
local function copy_saved_levels(levels)
  local out = {}
  for i = 1, M.HOME_LEVELS_MAX do
    local l = levels[i]
    if type(l) == "table" then
      out[i] = { campaign = l[1] and true or false, heroic = l[2] and true or false,
        iron = l[3] and true or false, stars = type(l.stars) == "number" and l.stars or nil }
    end
  end
  return out
end

local function read_levels(game)
  local data, name = read_home_save(game)
  if not data then return nil, name end
  if type(data.levels) ~= "table" then return nil, "file " .. name .. " has no levels" end
  return copy_saved_levels(data.levels)
end

-- TASK-647: a copy of the levels of game's save (the world map's flags of a
-- game that is not live), read as M.read_home_upgrades reads, or nil, why.
function M.read_home_levels(game)
  if type(game) ~= "string" or not M.HOME_GAMES[game] then return nil, "unknown game" end
  local ok, levels, why = pcall(read_levels, game)
  if not ok then return nil, first_line(levels) end
  return levels, why
end

-- Returns a copy of the upgrades table of game's save (string keys with
-- number values; levels not checked, the caller cleans them), or nil, why.
-- Read by storage:load_lua, never load_slot: that deletes a slot without
-- levels, upgrades or heroes and adds keys to the table it returns
-- (all/storage.lua:198-237). Not a forced load: the storage cache can hold
-- the game's own table from its last write, which goes to disk at once
-- (all/storage_io_generic.lua:90-95); forcing would drop it. Changes no file.
function M.read_home_upgrades(game)
  if not (type(game) == "string" and M.HOME_GAMES[game]) then return nil, "unknown game" end
  local ok, up, why = pcall(read_upgrades, game)
  if not ok then return nil, first_line(up) end
  return up, why
end

return M
