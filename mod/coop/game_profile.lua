-- coop/game_profile.lua — per-game values for the game the mod is injected
-- into (TASK-169; docs/research/per-game-switch.md section 2)
--
-- API:
--   M.game()              "kr1" / "kr2" (Frontiers) / "kr3" (Origins)
--   M.is_kr1()            true in KR1 (and when KR_GAME is unset, as in stub tests)
--   M.last_level()        highest saved level index (GS.last_level)
--   M.max_difficulty()    highest level difficulty (GS.max_difficulty)
--   M.default_hero()      hero template a new save starts with (GS.default_hero)
--   M.hero_list()         {id, name, desc, portrait, icon} per hero (map_data.hero_data)
--   M.upgrade_classes()   upgrade class names in menu order (upgrades.display_order)
--   M.upgrade_order()     this game's six save-slot upgrade classes, fixed per game, in
--                         lockstep's upgrades_text order (a new copy per call)
--   M.upgrade_short(class) the short name upgrades_text prints for a class
--   M.menu_towers()       {[tower name] = true} a build menu can ask for (tower_menus_data);
--                         a new copy per call
--   M.menu_offers(type, level, name)  true when that tower's own build menu offers name
--   M.plot_offers(entity, name)       the same for a plot entity, or the tower it is
--                                     about to become (upgrade_to, a build's build_name)
--   M.build_charge(entity, name, held) what a build_tower costs in all, and the part of
--                                     a same-frame chain's price the swap won't take
--   M.power_1_template()  template name behind user_power_1
--   M.assets_path()       the game's fullhd image folder
--
-- In KR1 every function returns the mod's KR1 constant (the value the mod used
-- before this file), so nothing changes there. In another game the value is
-- read from that game's own tables. KR_GAME comes from the exe's
-- main_globals.lua, which main.lua runs before the mod loads; the game's data
-- modules resolve to the running game's kr<N>/ copy, but only after main.lua
-- sets package.path, which is after the mod loads. So a value is read on first
-- use, from package.loaded only: a require here could fail half way and leave
-- the module's loading sentinel behind, which breaks the game's own require.
-- A value that can't be read yet is tried again on the next call; until then
-- the function returns an inert value (0, nil, an empty table) that lets
-- nothing through, never a KR1 constant.

local M = {}

local log = require("mod.logger").get("PROFILE")

local KR1 = "kr1"
local LEVEL_LIMIT = 99         -- level files are levelNN (command_exec MAX_LEVEL_IDX)
local DIFFICULTY_LIMIT = 9     -- save_sync's record line keeps the difficulty in one digit
local NAME_MAX = 64            -- template names (command_exec MAX_NAME_LEN)
local SPRITE_INDEX_MAX = 9999  -- portrait / icon frames are %04d / %04i
local POWER_1 = "user_power_1" -- the alias the game sets (kr1/game_templates.lua:10405)
local ASSETS_FMT = "_assets/%s-desktop/images/fullhd"
local IMAGES_SUFFIX = "/images/fullhd"

--------------------------------------------------------------------------------
-- KR1 values (the constants the mod used before TASK-169)
--------------------------------------------------------------------------------

local KR1_LAST_LEVEL = 26              -- GS.last_level, kr1/game_settings.lua:25
local KR1_MAX_DIFFICULTY = 3           -- GS.max_difficulty = DIFFICULTY_HARD, :8
local KR1_DEFAULT_HERO = "hero_gerald" -- GS.default_hero is nil in KR1 (:60)
local KR1_POWER_1 = "power_fireball_control" -- kr1/game_templates.lua:10405

-- Ordered as map_data.hero_data (kr1-desktop/data/map_data.lua:328-510).
-- portrait -> heroPortrait_portraits_%04d, icon -> mapButtons_portrait_hero_%04i.
local KR1_HERO_LIST = {
  { id = "hero_gerald",  name = "Gerald",   desc = "Paladin",          portrait = 1,  icon = 1 },
  { id = "hero_alleria", name = "Alleria",  desc = "Archer",           portrait = 3,  icon = 3 },
  { id = "hero_malik",   name = "Malik",    desc = "Reinforcement",    portrait = 2,  icon = 2 },
  { id = "hero_bolin",   name = "Bolin",    desc = "Rifleman",         portrait = 4,  icon = 4 },
  { id = "hero_magnus",  name = "Magnus",   desc = "Mage",             portrait = 5,  icon = 5 },
  { id = "hero_ignus",   name = "Ignus",    desc = "Fire Sorcerer",    portrait = 6,  icon = 6 },
  { id = "hero_denas",   name = "Denas",    desc = "King",             portrait = 7,  icon = 7 },
  { id = "hero_elora",   name = "Elora",    desc = "Frost Sorcerer",   portrait = 8,  icon = 8 },
  { id = "hero_ingvar",  name = "Ingvar",   desc = "Viking",           portrait = 9,  icon = 9 },
  { id = "hero_hacksaw", name = "Hacksaw",  desc = "Robot",            portrait = 11, icon = 11 },
  { id = "hero_oni",     name = "Oni",      desc = "Samurai",          portrait = 10, icon = 12 },
  { id = "hero_thor",    name = "Thor",     desc = "Thunder",          portrait = 12, icon = 13 },
  { id = "hero_10yr",    name = "10yr",     desc = "Master of Masters", portrait = 14, icon = 14 },
}

-- kr1/upgrades.lua:29-36
local KR1_UPGRADE_CLASSES = {
  "archers", "barracks", "mages", "engineers", "rain", "reinforcements",
}

-- The action_arg of each tw_upgrade and tw_unblock item in
-- kr1/data/tower_menus_data.lua (22 names; same in the 2026 exe's copy).
local KR1_MENU_TOWERS = {
  tower_holder = true,  -- tw_unblock
  tower_build_archer = true, tower_build_barrack = true,
  tower_build_mage = true, tower_build_engineer = true,
  tower_archer_2 = true, tower_archer_3 = true,
  tower_barrack_2 = true, tower_barrack_3 = true,
  tower_mage_2 = true, tower_mage_3 = true,
  tower_engineer_2 = true, tower_engineer_3 = true,
  tower_ranger = true, tower_musketeer = true,
  tower_paladin = true, tower_barbarian = true,
  tower_arcane_wizard = true, tower_sorcerer = true,
  tower_bfg = true, tower_tesla = true,
  tower_elf = true,
}

-- The upgrade classes of each game's save slot, in the order lockstep's
-- upgrades_text prints them, and its short names (TASK-225): the same table
-- as mod/net/lockstep.lua:2473-2486 (fed1375), whose sources are KR1
-- kr1/upgrades.lua:23-28, Frontiers the same six, Origins rocks and thunder
-- in place of engineers and rain (2026 kr3/upgrades.lua:18-23). Fixed, not
-- upgrades.display_order: the host's levels can arrive before the game loads
-- its upgrades module. Keep the two tables the same.
-- KR1/KRF stay six (TASK-429b): their thunder column is no slot class. Its
-- level lives in mod/coop/thunder.lua, and the stage uses the lobby's best
-- (cross-game-heroes T4.3), never the host's session_state copy.
local KR1_UPGRADE_ORDER = {
  "reinforcements", "archers", "engineers", "rain", "barracks", "mages",
}
local UPGRADE_ORDER = {
  kr1 = KR1_UPGRADE_ORDER,
  kr2 = KR1_UPGRADE_ORDER,
  kr3 = { "reinforcements", "archers", "rocks", "thunder", "barracks", "mages" },
}
local UPGRADE_SHORT = {
  reinforcements = "reinf", archers = "arch", engineers = "eng", rain = "rain",
  barracks = "bar", mages = "mage", rocks = "rocks", thunder = "thunder",
}

-- Build-menu actions game_hooks sends as build_tower.
local BUILD_ACTIONS = { tw_upgrade = true, tw_unblock = true }
-- tower.type of the construction site a build menu item makes
-- (kr1/game_templates.lua:929-944, tower_build_*: build_name = the tower).
local BUILD_ANIMATION = "build_animation"

--------------------------------------------------------------------------------
-- State (other games only)
--------------------------------------------------------------------------------

M._cache = {}          -- {[key] = value read from the game}
M._hero_list = {}      -- one table, filled in place once map_data is read
M._error_logged = {}   -- {[key] = true} once a reader's error is logged

-- Tests only: forget what was read.
function M._reset()
  M._cache = {}
  M._hero_list = {}
  M._error_logged = {}
end

--------------------------------------------------------------------------------
-- Readers (each returns nil when the value isn't there or isn't valid)
--------------------------------------------------------------------------------

local function whole_in(v, lo, hi)
  return type(v) == "number" and v == math.floor(v) and v >= lo and v <= hi
end

local function is_name(v)
  return type(v) == "string" and #v >= 1 and #v <= NAME_MAX and not v:find("[^%w_]")
end

local function loaded(name)
  local m = package.loaded[name]
  return type(m) == "table" and m or nil
end

local function read_last_level()
  local gs = loaded("game_settings")
  local n = gs and gs.last_level
  return whole_in(n, 1, LEVEL_LIMIT) and n or nil
end

local function read_max_difficulty()
  local gs = loaded("game_settings")
  local n = gs and gs.max_difficulty
  return whole_in(n, 1, DIFFICULTY_LIMIT) and n or nil
end

local function read_default_hero()
  local gs = loaded("game_settings")
  local h = gs and gs.default_hero
  return is_name(h) and h or nil
end

-- Entries with a template name and whole portrait / icon numbers. Display
-- names would come from the game's strings; until then name = the template.
local function read_hero_list()
  local md = loaded("data.map_data")
  local data = md and md.hero_data
  if type(data) ~= "table" then return nil end
  local out = {}
  for _, h in ipairs(data) do
    if type(h) == "table" and is_name(h.name) and whole_in(h.portrait, 1, SPRITE_INDEX_MAX)
        and whole_in(h.icon, 1, SPRITE_INDEX_MAX) then
      out[#out + 1] = { id = h.name, name = h.name, portrait = h.portrait, icon = h.icon }
    end
  end
  return #out > 0 and out or nil
end

local function read_upgrade_classes()
  local up = loaded("upgrades")
  local order = up and up.display_order
  if type(order) ~= "table" then return nil end
  local out = {}
  for _, class in ipairs(order) do
    if is_name(class) then out[#out + 1] = class end
  end
  return #out > 0 and out or nil
end

-- Every table under t (menus nest items in lists per tower and page).
local function collect_build_args(t, out, seen)
  if seen[t] then return end
  seen[t] = true
  if BUILD_ACTIONS[t.action] and is_name(t.action_arg) then out[t.action_arg] = true end
  for _, v in pairs(t) do
    if type(v) == "table" then collect_build_args(v, out, seen) end
  end
end

local function read_menu_towers()
  local menus = loaded("data.tower_menus_data")
  if not menus then return nil end
  local out = {}
  collect_build_args(menus, out, {})
  return next(out) and out or nil
end

-- entity_db:set_template stores the aliased template itself (all/entity_db.lua:207),
-- whose template_name is the real one (:53).
local function read_power_1_template()
  local E = loaded("entity_db")
  local list = E and E.entities
  local t = type(list) == "table" and list[POWER_1] or nil
  local name = type(t) == "table" and t.template_name or nil
  return is_name(name) and name or nil
end

-- The value of key in another game: cached once read, else nil.
local function from_game(key, reader)
  local v = M._cache[key]
  if v ~= nil then return v end
  local ok, got = pcall(reader)
  if not ok then
    if not M._error_logged[key] then   -- callers run per frame
      M._error_logged[key] = true
      log.error("Profile %s: %s not read: %s", M.game(), key, tostring(got))
    end
    return nil
  end
  if got == nil then
    log.debug("Profile %s: %s not readable yet", M.game(), key)
    return nil
  end
  M._cache[key] = got
  log.info("Profile %s: %s read from the game", M.game(), key)
  return got
end

--------------------------------------------------------------------------------
-- API
--------------------------------------------------------------------------------

function M.game()
  local g = rawget(_G, "KR_GAME")
  return type(g) == "string" and g or KR1
end

function M.is_kr1()
  return M.game() == KR1
end

function M.last_level()
  if M.is_kr1() then return KR1_LAST_LEVEL end
  return from_game("last_level", read_last_level) or 0
end

function M.max_difficulty()
  if M.is_kr1() then return KR1_MAX_DIFFICULTY end
  return from_game("max_difficulty", read_max_difficulty) or 0
end

-- nil in another game whose game_settings has no default hero (or not yet read).
function M.default_hero()
  if M.is_kr1() then return KR1_DEFAULT_HERO end
  return from_game("default_hero", read_default_hero)
end

-- The same table on every call, so a module can keep it as a field: KR1's
-- list, or (other games) a table that is empty until map_data is read and
-- then filled in place.
function M.hero_list()
  if M.is_kr1() then return KR1_HERO_LIST end
  local list = M._hero_list
  if #list == 0 then
    local read = from_game("hero_list", read_hero_list)
    for i, h in ipairs(read or {}) do list[i] = h end
  end
  return list
end

function M.upgrade_classes()
  if M.is_kr1() then return KR1_UPGRADE_CLASSES end
  return from_game("upgrade_classes", read_upgrade_classes) or {}
end

-- KR_GAME unset is KR1; an unknown game has none (as lockstep upgrade_order).
function M.upgrade_order()
  local g = rawget(_G, "KR_GAME")
  local list = (g == nil and KR1_UPGRADE_ORDER) or (type(g) == "string" and UPGRADE_ORDER[g])
    or {}
  local out = {}
  for i, class in ipairs(list) do out[i] = class end
  return out
end

function M.upgrade_short(class)
  return UPGRADE_SHORT[class] or tostring(class)
end

-- Cross-game towers this session loaded (TASK-291c; the crossbow) whose
-- template is in the game's entity db right now (security C5, S291a-3: a
-- level can drop it), or none. Read through package.loaded only (mod/init.lua
-- loads the loader). TASK-484: every enabled loader instance
-- (xgame_loader.instances(), the module first), in any game: an instance adds
-- its towers only in its host games, and tower_names is empty elsewhere.
local function xgame_towers()
  local out = {}
  local m = package.loaded["mod.content.xgame_loader"]
  local E = package.loaded["entity_db"]
  if type(m) ~= "table" or type(m.instances) ~= "function"
      or type(E) ~= "table" or type(E.entities) ~= "table" then
    return out
  end
  local okl, list = pcall(m.instances)
  if not okl or type(list) ~= "table" then return out end
  for _, loader in ipairs(list) do
    if type(loader) == "table" and loader.enabled == true
        and type(loader.tower_names) == "function" then
      local ok, names = pcall(loader.tower_names)
      if ok and type(names) == "table" then
        for _, name in ipairs(names) do
          if type(name) == "string" and type(E.entities[name]) == "table" then
            out[#out + 1] = name
          end
        end
      end
    end
  end
  return out
end

-- A copy, so no caller can widen the cached list (security S223-2).
function M.menu_towers()
  local list = M.is_kr1() and KR1_MENU_TOWERS or from_game("menu_towers", read_menu_towers)
  local out = {}
  for name in pairs(list or {}) do out[name] = true end
  for _, name in ipairs(xgame_towers()) do out[name] = true end
  return out
end

-- True when the build menu the game shows for a tower of this type and level
-- offers name as a tw_upgrade / tw_unblock: tower_menus_data[type][level],
-- one list of items, as TowerMenu:show reads it (all-desktop/game_gui.lua:
-- 6600-6612, the same in Frontiers and Origins). Read live in every game,
-- KR1 too (game_gui.lua:61 loads it); false until the menu data is loaded
-- (security S223-1: a name no menu offers on that plot can crash the
-- tower system's soldier copy).
function M.menu_offers(tower_type, level, name)
  local menus = loaded("data.tower_menus_data")
  local levels = menus and type(tower_type) == "string" and menus[tower_type]
  local items = type(levels) == "table" and type(level) == "number" and levels[level]
  if type(items) ~= "table" or not is_name(name) then return false end
  for _, item in pairs(items) do
    if type(item) == "table" and BUILD_ACTIONS[item.action] and item.action_arg == name then
      return true
    end
  end
  return false
end

-- A loaded entity_db template by name, or nil (E.entities, the table
-- entity_db:get_template reads, all/entity_db.lua:189-193; no game log).
local function template(name)
  local E = loaded("entity_db")
  local list = E and E.entities
  local t = is_name(name) and type(list) == "table" and list[name] or nil
  return type(t) == "table" and t or nil
end

-- The template of the tower a plot entity is about to become, or nil:
-- its tower.upgrade_to (a build_tower that ran since the last game tick; sys
-- tower_upgrade swaps it in on the next one, all/systems.lua:689-720), else,
-- for a construction site, its build_name (all/scripts.lua:1494-1503 sets it
-- as upgrade_to when the build ends). A construction site template stands
-- for its build_name (holder -> tower_build_archer -> tower_archer_1).
local function pending_tower(e)
  local t = template(e.tower.upgrade_to)
  if not t and e.tower.type == BUILD_ANIMATION then t = template(e.build_name) end
  local tw = t and t.tower
  if type(tw) == "table" and tw.type == BUILD_ANIMATION then
    t = template(t.build_name)
    tw = t and t.tower
  end
  return type(tw) == "table" and t or nil
end

-- True when the build menu of the plot's tower offers name, or the menu of
-- the tower it is about to become (TASK-223 round 3). Commands that arrive
-- late run one after another with no game tick between (lockstep handle
-- tick_cmds, flush_held_late_cmds), so the second step of a chain the host
-- ran a tick apart (archer_2 then archer_3; a build then its first upgrade
-- while the build still stands) finds the plot not swapped yet. The pending
-- tower got there through a menu too, so a name reaches only what a menu
-- path from the plot's tower reaches: the S223-1 cross-family pairs stay
-- refused.
function M.plot_offers(e, name)
  local tw = type(e) == "table" and e.tower
  if type(tw) ~= "table" then return false end
  if M.menu_offers(tw.type, tw.level, name) then return true end
  local ok, pending = pcall(pending_tower, e)
  return ok and pending ~= nil and M.menu_offers(pending.tower.type, pending.tower.level, name)
end

-- A price field as a number: finite and >= 0, else 0.
local function price_of(v)
  if type(v) ~= "number" or v ~= v or v < 0 or v == math.huge then return 0 end
  return v
end

-- The price of one menu step from src (a live plot or a tower template) to
-- the tower template ne, as sys tower_upgrade charges a plot that is not a
-- construction site (all/systems.lua:722-733): a build costs its
-- build_name's tower, an unblock src's unblock_price, an upgrade ne's price.
-- nil when a build's tower template is not there.
local function step_price(src, ne)
  if ne.tower.type == BUILD_ANIMATION then
    local bt = template(ne.build_name)
    return bt and type(bt.tower) == "table" and price_of(bt.tower.price) or nil
  end
  local th = src.tower_holder
  if type(th) == "table" and price_of(th.unblock_price) > 0 then return th.unblock_price end
  return price_of(ne.tower.price)
end

-- What sys tower_upgrade takes when it swaps the live plot e to ne (0 for
-- no swap): a step's price, but 0 from a construction site to a tower
-- (systems.lua:724-725). nil when unknown.
local function swap_price(e, ne)
  if ne == nil then return 0 end
  if ne.tower.type ~= BUILD_ANIMATION and e.tower.type == BUILD_ANIMATION then return 0 end
  return step_price(e, ne)
end

local function charge_of(e, name, held)
  local tw = e.tower
  local ne = template(name)
  if not (ne and type(ne.tower) == "table") then return nil end
  local up = tw.upgrade_to
  if name == up then return 0, held end
  local swap_new, swap_old = swap_price(e, ne), swap_price(e, template(up))
  if not (swap_new and swap_old) then return nil end
  local pending = pending_tower(e)
  if pending and M.menu_offers(pending.tower.type, pending.tower.level, name) then
    local step = step_price(pending, ne)
    if not step then return nil end
    return step, swap_old + held + step - swap_new
  end
  if M.menu_offers(tw.type, tw.level, name) then
    return swap_new - swap_old - held, 0
  end
  return nil
end

-- How a build_tower of name on the live plot e is charged (TASK-226,
-- security S223-5 / S223-3): every step at the price the menu path charges.
-- sys tower_upgrade charges only the last swap of a same-frame chain (each
-- step overwrites upgrade_to), and 0 from a construction site, so a chain
-- would give the skipped tiers for nothing. held = what is already charged
-- ahead for e's pending chain (0 without one). Returns cost, held_after:
--   cost        what this command costs the team in all: one step's price
--               for a step of the pending tower's menu; for a name of the
--               plot's own menu (no pending, or a choice that replaces the
--               pending one) the swap's price less what the replaced chain
--               would have cost, below 0 for a refund; 0 for the pending
--               name again (it changes nothing)
--   held_after  the part of the chain's price the swap will not take, to be
--               charged ahead now (held_after - held), and held for e
-- nil when the name is offered by neither menu or a price can't be read.
-- Pure: reads e and the loaded templates, writes nothing.
function M.build_charge(e, name, held)
  local tw = type(e) == "table" and e.tower
  if type(tw) ~= "table" or not is_name(name) then return nil end
  if type(held) ~= "number" or held ~= held or held == math.huge or held == -math.huge then
    held = 0
  end
  local ok, cost, after = pcall(charge_of, e, name, held)
  if not ok then return nil end
  return cost, after
end

-- nil in another game until its templates are loaded.
function M.power_1_template()
  if M.is_kr1() then return KR1_POWER_1 end
  return from_game("power_1_template", read_power_1_template)
end

-- KR_PATH_ASSETS_GAME_TARGET (main.lua:94) when set, else built from KR_GAME.
function M.assets_path()
  local base = rawget(_G, "KR_PATH_ASSETS_GAME_TARGET")
  if type(base) == "string" then return base .. IMAGES_SUFFIX end
  return string.format(ASSETS_FMT, M.game())
end

return M
