-- coop/hero.lua - per-player hero ownership and selection. Each player owns
-- one hero slot: slot 1 is the host's, slot 2 the guest's.

local M = {}

local profile = require("mod.coop.game_profile")

--------------------------------------------------------------------------------
-- Configuration
--------------------------------------------------------------------------------

M.enabled = false
M.local_player_id = 1

M.player_heroes = {}        -- {[player_id] = template_name}
M.default_hero = profile.default_hero()
M.selection_index = 1       -- 1-based index in the selection UI

M.slot_to_player = {
  [1] = 1,
  [2] = 2,
}

-- Ordered as the game's map_data.hero_data. In another game this table fills
-- in place once the game has loaded map_data.
M.HERO_LIST = profile.hero_list()

-- Read again each call: in another game the list fills after map_data loads.
local function heroes()
  return profile.hero_list()
end

function M.get_hero_info(template_id)
  for _, hero in ipairs(heroes()) do
    if hero.id == template_id then
      return hero
    end
  end
  return { id = template_id, name = template_id, desc = "Unknown hero" }
end

function M.get_hero_by_index(index)
  return heroes()[index] or heroes()[1]
end

function M.get_hero_count()
  return #heroes()
end

function M.next_hero()
  M.selection_index = M.selection_index + 1
  if M.selection_index > #heroes() then
    M.selection_index = 1
  end
  return M.get_hero_by_index(M.selection_index)
end

function M.prev_hero()
  M.selection_index = M.selection_index - 1
  if M.selection_index < 1 then
    M.selection_index = #heroes()
  end
  return M.get_hero_by_index(M.selection_index)
end

function M.get_current_selection()
  return M.get_hero_by_index(M.selection_index)
end

function M.confirm_selection()
  local hero = M.get_hero_by_index(M.selection_index)
  M.set_player_hero(M.local_player_id, hero.id)
  return hero
end

--------------------------------------------------------------------------------
-- Logging
--------------------------------------------------------------------------------

local _logger = require("mod.logger").get("HERO")
local function log(fmt, ...)
  pcall(_logger.info, fmt, ...)
end

--------------------------------------------------------------------------------
-- Hero Selection
--------------------------------------------------------------------------------

-- template_name "none" or nil means no hero. quiet logs at debug.
function M.set_player_hero(player_id, template_name, quiet)
  if not template_name or template_name == "" then
    template_name = "none"
  end
  M.player_heroes[player_id] = template_name
  if quiet then
    pcall(_logger.debug, "Player %d selected hero: %s", player_id, template_name)
  else
    log("Player %d selected hero: %s", player_id, template_name)
  end
end

-- nil when the player picked "none".
function M.get_player_hero(player_id)
  local hero = M.player_heroes[player_id]
  if hero == "none" then return nil end
  return hero
end

-- Keyed by tostring(pid): the packet encoder drops integer keys that are not
-- a gapless list, so {[2] = pick} with no host pick would arrive empty.
function M.get_all_selections()
  return {
    ["1"] = M.get_player_hero(1),
    ["2"] = M.get_player_hero(2),
  }
end

function M.clear_selections()
  M.player_heroes = {}
  log("Cleared hero selections")
end

--------------------------------------------------------------------------------
-- Hero Ownership
--------------------------------------------------------------------------------

function M.get_hero_owner(slot)
  return M.slot_to_player[slot] or slot
end

function M.owns_hero_slot(slot)
  if not M.enabled then
    return true
  end
  return M.get_hero_owner(slot) == M.local_player_id
end

-- Matches template_name against the picks, so no pairs() ordering is involved.
function M.owns_hero_entity(hero_entity, store)
  if not M.enabled then
    return true
  end

  if not hero_entity or not hero_entity.hero then
    return false
  end

  local template = hero_entity.template_name
  if not template then
    return true
  end

  for pid = 1, 2 do
    if M.get_player_hero(pid) == template then
      return pid == M.local_player_id
    end
  end

  return true
end

function M.get_hero_slot(hero_entity, store)
  if not hero_entity or not hero_entity.hero then
    return nil
  end

  local template = hero_entity.template_name
  if not template then
    return 1
  end

  for pid = 1, 2 do
    if M.get_player_hero(pid) == template then
      return pid
    end
  end

  return nil
end

-- Player pid's own HUD portrait, found by owner (template), never by slot.
-- Returns portrait, entity, or nil when pid has no hero or portrait yet.
function M.own_portrait(game_gui, pid)
  local tmpl = M.get_player_hero(pid)
  local list = type(game_gui) == "table" and game_gui.heroes
  local g = type(game_gui) == "table" and game_gui.game
  local sim = type(g) == "table" and g.simulation
  local store = type(sim) == "table" and sim.store
  local ents = type(store) == "table" and store.entities
  if not tmpl or type(list) ~= "table" or type(ents) ~= "table" then return nil end
  -- A ported hero lives under its live key (kr1__hero_alleria in Origins).
  local hs = package.loaded["mod.hooks.hero_spawn"]
  if type(hs) == "table" and type(hs.live_template) == "function" then
    local ok, live = pcall(hs.live_template, tmpl)
    if ok and type(live) == "string" then tmpl = live end
  end
  for _, p in ipairs(list) do
    local e = type(p) == "table" and p.hero_id ~= nil and ents[p.hero_id]
    if type(e) == "table" and e.template_name == tmpl then return p, e end
  end
  return nil
end

--------------------------------------------------------------------------------
-- Hero Spawning
--------------------------------------------------------------------------------

-- {[slot] = {template=..., player_id=..., slot=...}}
function M.get_spawn_data()
  local spawn_data = {}

  for slot = 1, 2 do
    local player_id = M.get_hero_owner(slot)
    local template = M.get_player_hero(player_id)

    spawn_data[slot] = {
      template = template,
      player_id = player_id,
      slot = slot,
    }
  end

  return spawn_data
end

function M.both_selected()
  return M.player_heroes[1] ~= nil and M.player_heroes[2] ~= nil
end

--------------------------------------------------------------------------------
-- Initialization
--------------------------------------------------------------------------------

function M.init(local_player_id)
  M.local_player_id = local_player_id or 1
  M.enabled = true
  M.player_heroes = {}

  log("Initialized for player %d", M.local_player_id)
end

function M.reset_level()
  M.clear_selections()
  log("Reset for new level")
end

function M.disable()
  M.enabled = false
  M.player_heroes = {}
  log("Disabled")
end

return M
