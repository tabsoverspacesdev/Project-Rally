-- coop/hero.lua — Per-player hero management for multiplayer
--
-- Handles hero ownership and selection for co-op play:
-- - Each player gets one hero slot (P1 → slot 1, P2 → slot 2)
-- - Tracks which hero template each player selected
-- - Provides ownership checks for hero actions (move, abilities)
--
-- Hero slot assignment:
--   Slot 1 = Player 1's hero (host)
--   Slot 2 = Player 2's hero (guest)

local M = {}

local profile = require("mod.coop.game_profile")

--------------------------------------------------------------------------------
-- Configuration
--------------------------------------------------------------------------------

M.enabled = false           -- Hero system active
M.local_player_id = 1       -- This client's player ID (1 or 2)

-- Hero selection state
M.player_heroes = {}        -- {[player_id] = template_name}
M.default_hero = profile.default_hero()  -- Default if no selection made (KR1: hero_gerald)
M.selection_index = 1       -- Current hero index in selection UI (1-based)

-- Hero slot mapping (slot index → player ID)
-- Slot 1 is always P1's hero, Slot 2 is always P2's hero
M.slot_to_player = {
  [1] = 1,
  [2] = 2,
}

-- Available heroes, ordered as the game's map_data.hero_data (KR1's 13 in KR1;
-- coop/game_profile.lua). One table for the session: in another game it fills
-- in place once the game has loaded map_data.
-- portrait -> heroPortrait_portraits_%04d (large lobby portraits)
-- icon -> mapButtons_portrait_hero_%04i (small map button icons)
M.HERO_LIST = profile.hero_list()

-- M.HERO_LIST, read again first in another game until the game has loaded
-- map_data (the profile fills the same table); KR1's list as is in KR1.
local function heroes()
  return profile.hero_list()
end

-- Get hero info by template id
function M.get_hero_info(template_id)
  for _, hero in ipairs(heroes()) do
    if hero.id == template_id then
      return hero
    end
  end
  return { id = template_id, name = template_id, desc = "Unknown hero" }
end

-- Get hero by index (for UI navigation)
function M.get_hero_by_index(index)
  return heroes()[index] or heroes()[1]
end

-- Get total hero count
function M.get_hero_count()
  return #heroes()
end

-- Cycle to next hero in selection
function M.next_hero()
  M.selection_index = M.selection_index + 1
  if M.selection_index > #heroes() then
    M.selection_index = 1
  end
  return M.get_hero_by_index(M.selection_index)
end

-- Cycle to previous hero in selection
function M.prev_hero()
  M.selection_index = M.selection_index - 1
  if M.selection_index < 1 then
    M.selection_index = #heroes()
  end
  return M.get_hero_by_index(M.selection_index)
end

-- Get currently selected hero for local player
function M.get_current_selection()
  return M.get_hero_by_index(M.selection_index)
end

-- Confirm selection for local player
function M.confirm_selection()
  local hero = M.get_hero_by_index(M.selection_index)
  M.set_player_hero(M.local_player_id, hero.id)
  return hero
end

--------------------------------------------------------------------------------
-- Logging
--------------------------------------------------------------------------------

-- Centralized logger: writes "[HERO HH:MM:SS] ..." to the (per-role) MP log
local _logger = require("mod.logger").get("HERO")
local function log(fmt, ...)
  pcall(_logger.info, fmt, ...)
end

--------------------------------------------------------------------------------
-- Hero Selection
--------------------------------------------------------------------------------

-- Set which hero a player has selected
-- Pass "none" or nil to indicate no hero. quiet logs at debug (a peer's
-- hero_select past command_exec's info cap, S326-1).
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

-- Get the hero template a player selected (returns nil if "none")
function M.get_player_hero(player_id)
  local hero = M.player_heroes[player_id]
  if hero == "none" then return nil end
  return hero
end

-- Get all hero selections as a table, keyed by tostring(pid) like
-- hero_statuses: the packet encoder drops integer keys that are not a
-- gapless list, so {[2] = pick} with no host pick arrived empty (TASK-057).
-- Receivers turn the key back with tonumber.
function M.get_all_selections()
  return {
    ["1"] = M.get_player_hero(1),
    ["2"] = M.get_player_hero(2),
  }
end

-- Clear all selections (for new level)
function M.clear_selections()
  M.player_heroes = {}
  log("Cleared hero selections")
end

--------------------------------------------------------------------------------
-- Hero Ownership
--------------------------------------------------------------------------------

-- Get which player owns a hero slot
function M.get_hero_owner(slot)
  return M.slot_to_player[slot] or slot
end

-- Check if local player owns this hero slot
function M.owns_hero_slot(slot)
  if not M.enabled then
    return true  -- Solo mode, own all heroes
  end
  return M.get_hero_owner(slot) == M.local_player_id
end

-- Check if local player owns a specific hero entity
-- Uses template_name matching against hero selections (deterministic, no pairs() ordering)
function M.owns_hero_entity(hero_entity, store)
  if not M.enabled then
    return true  -- Solo mode, own all
  end

  if not hero_entity or not hero_entity.hero then
    return false
  end

  -- Match by template_name against player hero selections (deterministic)
  local template = hero_entity.template_name
  if not template then
    return true  -- Can't identify, allow (safety fallback)
  end

  for pid = 1, 2 do
    if M.get_player_hero(pid) == template then
      return pid == M.local_player_id
    end
  end

  return true  -- Unknown hero, allow (safety fallback)
end

-- Get the slot number for a hero entity
-- Uses template_name matching against hero selections (deterministic)
function M.get_hero_slot(hero_entity, store)
  if not hero_entity or not hero_entity.hero then
    return nil
  end

  local template = hero_entity.template_name
  if not template then
    return 1  -- Can't identify, assume slot 1
  end

  -- Find which player owns this hero by template match
  for pid = 1, 2 do
    if M.get_player_hero(pid) == template then
      return pid  -- Slot matches player ID (P1 → slot 1, P2 → slot 2)
    end
  end

  return nil
end

-- TASK-361: player pid's own HUD portrait, found by owner, never by slot:
-- the one in game_gui.heroes whose hero (HeroPortrait.hero_id,
-- all-desktop/game_gui.lua:1822; entity_by_id reads the same store, :1094)
-- has pid's template. Returns portrait, entity, or nil when pid has no hero
-- or no portrait yet. Never another player's.
function M.own_portrait(game_gui, pid)
  local tmpl = M.get_player_hero(pid)
  local list = type(game_gui) == "table" and game_gui.heroes
  local g = type(game_gui) == "table" and game_gui.game
  local sim = type(g) == "table" and g.simulation
  local store = type(sim) == "table" and sim.store
  local ents = type(store) == "table" and store.entities
  if not tmpl or type(list) ~= "table" or type(ents) ~= "table" then return nil end
  -- W14e: a ported hero lives under its live key (kr1__hero_alleria in Origins)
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

-- Get hero spawn data for level start
-- Returns table of heroes to spawn: {[slot] = {template=..., player_id=...}}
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

-- Check if both players have selected heroes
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
