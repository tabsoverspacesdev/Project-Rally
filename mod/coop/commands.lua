-- coop/commands.lua — Command capture and replay for multiplayer
-- Phase 2: Actual hook implementation
--
-- This module intercepts game commands and routes them through the
-- lockstep system for multiplayer synchronization.

local M = {}

-- Dependencies (will be set during initialization)
local main_hook = nil  -- Reference to main_hook module

-- Command type constants
M.CMD_TOWER_BUILD    = 1
M.CMD_TOWER_UPGRADE  = 2
M.CMD_TOWER_SELL     = 3
M.CMD_TOWER_POWER    = 4
M.CMD_RALLY_POINT    = 5
M.CMD_HERO_MOVE      = 6
M.CMD_CALL_WAVE      = 7
M.CMD_RAIN_OF_FIRE   = 8
M.CMD_REINFORCEMENT  = 9
M.CMD_HERO_ABILITY   = 10

-- Player ID for this client (1 or 2)
M.local_player_id = 1

-- Hook state
M.hooks_installed = false

-- Original function references (saved before patching)
M._originals = {}

--------------------------------------------------------------------------------
-- Command struct constructors
--------------------------------------------------------------------------------

function M.cmd_tower_build(holder_id, tower_type)
  return {
    type = M.CMD_TOWER_BUILD,
    pid = M.local_player_id,
    holder_id = holder_id,
    tower_type = tower_type,
  }
end

function M.cmd_tower_upgrade(tower_id, upgrade_to)
  return {
    type = M.CMD_TOWER_UPGRADE,
    pid = M.local_player_id,
    tower_id = tower_id,
    upgrade_to = upgrade_to,
  }
end

function M.cmd_tower_sell(tower_id)
  return {
    type = M.CMD_TOWER_SELL,
    pid = M.local_player_id,
    tower_id = tower_id,
  }
end

function M.cmd_tower_power(tower_id, power_name)
  return {
    type = M.CMD_TOWER_POWER,
    pid = M.local_player_id,
    tower_id = tower_id,
    power_name = power_name,
  }
end

function M.cmd_rally_point(entity_id, x, y)
  return {
    type = M.CMD_RALLY_POINT,
    pid = M.local_player_id,
    entity_id = entity_id,
    x = x,
    y = y,
  }
end

function M.cmd_hero_move(hero_id, x, y)
  return {
    type = M.CMD_HERO_MOVE,
    pid = M.local_player_id,
    hero_id = hero_id,
    x = x,
    y = y,
  }
end

function M.cmd_call_wave()
  return {
    type = M.CMD_CALL_WAVE,
    pid = M.local_player_id,
  }
end

function M.cmd_rain_of_fire(x, y)
  return {
    type = M.CMD_RAIN_OF_FIRE,
    pid = M.local_player_id,
    x = x,
    y = y,
  }
end

function M.cmd_reinforcement(x, y)
  return {
    type = M.CMD_REINFORCEMENT,
    pid = M.local_player_id,
    x = x,
    y = y,
  }
end

function M.cmd_hero_ability(hero_id, ability, x, y)
  return {
    type = M.CMD_HERO_ABILITY,
    pid = M.local_player_id,
    hero_id = hero_id,
    ability = ability,
    x = x,
    y = y,
  }
end

--------------------------------------------------------------------------------
-- Command Queueing
--------------------------------------------------------------------------------

-- Queue a command through main_hook
local function queue_command(cmd)
  if main_hook and main_hook.enabled then
    main_hook.queue_local_command(cmd)
  end
end

--------------------------------------------------------------------------------
-- Hook Implementations
-- These wrap game functions to capture commands
--------------------------------------------------------------------------------

-- Check if multiplayer is enabled
local function is_mp_enabled()
  return main_hook and main_hook.enabled and main_hook.in_game
end

-- Hook: Tower menu button callback (handles build, upgrade, sell, power)
-- Location: TowerMenu:button_callback in game_gui.lua
local function hook_tower_menu_callback(original_fn)
  return function(self, button, item, entity, mouse_button, x, y)
    if not is_mp_enabled() then
      return original_fn(self, button, item, entity, mouse_button, x, y)
    end

    local action = item.action
    local cmd = nil

    if action == "tw_upgrade" or action == "tw_unblock" then
      -- Tower build (from holder) or upgrade (from tower)
      if entity.tower_holder then
        -- Building new tower
        cmd = M.cmd_tower_build(entity.tower.holder_id, item.action_arg)
      else
        -- Upgrading existing tower
        cmd = M.cmd_tower_upgrade(entity.id, item.action_arg)
      end
    elseif action == "tw_sell" then
      cmd = M.cmd_tower_sell(entity.id)
    elseif action == "upgrade_power" then
      cmd = M.cmd_tower_power(entity.id, item.action_arg)
    end

    if cmd then
      queue_command(cmd)
      -- In lockstep mode, we'd queue and wait. For now, execute immediately.
    end

    return original_fn(self, button, item, entity, mouse_button, x, y)
  end
end

-- Hook: Next wave button click
-- Location: NextWaveButton:on_click and related in game_gui.lua
local function hook_send_next_wave(store)
  if not is_mp_enabled() then
    return true  -- Allow the action
  end

  local cmd = M.cmd_call_wave()
  queue_command(cmd)

  -- For now, allow the action immediately
  -- In full lockstep: would queue and block until synced
  return true
end

-- Hook: Power 1 (Rain of Fire) fire
-- Location: Power1Button:fire in game_gui.lua
local function hook_power1_fire(original_fn)
  return function(self, wx, wy)
    if is_mp_enabled() then
      local cmd = M.cmd_rain_of_fire(wx, wy)
      queue_command(cmd)
    end
    return original_fn(self, wx, wy)
  end
end

-- Hook: Power 2 (Reinforcement) fire
-- Location: Power2Button:fire in game_gui.lua
local function hook_power2_fire(original_fn)
  return function(self, wx, wy)
    if is_mp_enabled() then
      local cmd = M.cmd_reinforcement(wx, wy)
      queue_command(cmd)
    end
    return original_fn(self, wx, wy)
  end
end

-- Hook: Power 3 (Hero ability) fire
-- Location: Power3Button:fire in game_gui.lua
local function hook_power3_fire(original_fn)
  return function(self, wx, wy)
    if is_mp_enabled() then
      local game_gui = rawget(_G, "game_gui")
      local hero_id = nil
      if game_gui and game_gui.heroes and game_gui.heroes[1] then
        hero_id = game_gui.heroes[1].hero_id
      end
      local cmd = M.cmd_hero_ability(hero_id, "ultimate", wx, wy)
      queue_command(cmd)
    end
    return original_fn(self, wx, wy)
  end
end

-- Hook: Rally point change (for barracks)
local function hook_rally_change(entity, new_pos)
  if not is_mp_enabled() then return end

  local cmd = M.cmd_rally_point(entity.id, new_pos.x, new_pos.y)
  queue_command(cmd)
end

-- Hook: Hero move (nav_rally.new = true)
local function hook_hero_move(entity, new_pos)
  if not is_mp_enabled() then return end

  if entity.hero then
    local cmd = M.cmd_hero_move(entity.id, new_pos.x, new_pos.y)
    queue_command(cmd)
  end
end

--------------------------------------------------------------------------------
-- Command Execution
-- These functions apply commands to the game state
--------------------------------------------------------------------------------

-- Execute a single command
function M.execute_command(cmd, store, simulation)
  if not store or not simulation then
    return false, "No game state"
  end

  local E = rawget(_G, "E") or require("entity_db")

  if cmd.type == M.CMD_TOWER_BUILD then
    -- Find the tower holder and set upgrade_to
    for _, entity in pairs(store.entities or {}) do
      if entity.tower and entity.tower.holder_id == cmd.holder_id then
        entity.tower.upgrade_to = cmd.tower_type
        return true
      end
    end
    return false, "Tower holder not found"

  elseif cmd.type == M.CMD_TOWER_UPGRADE then
    local entity = store.entities[cmd.tower_id]
    if entity and entity.tower then
      entity.tower.upgrade_to = cmd.upgrade_to
      return true
    end
    return false, "Tower not found"

  elseif cmd.type == M.CMD_TOWER_SELL then
    local entity = store.entities[cmd.tower_id]
    if entity and entity.tower then
      entity.tower.sell = true
      return true
    end
    return false, "Tower not found"

  elseif cmd.type == M.CMD_TOWER_POWER then
    local entity = store.entities[cmd.tower_id]
    if entity and entity.powers and entity.powers[cmd.power_name] then
      local power = entity.powers[cmd.power_name]
      if power.level < power.max_level then
        power.level = power.level + 1
        power.changed = true
        -- Gold deduction happens in the original callback
      end
      return true
    end
    return false, "Tower or power not found"

  elseif cmd.type == M.CMD_RALLY_POINT then
    local entity = store.entities[cmd.entity_id]
    if entity and entity.barrack then
      entity.barrack.rally_pos = {x = cmd.x, y = cmd.y}
      entity.barrack.rally_new = true
      return true
    elseif entity and entity.nav_rally then
      entity.nav_rally.pos = {x = cmd.x, y = cmd.y}
      entity.nav_rally.new = true
      return true
    end
    return false, "Entity not found"

  elseif cmd.type == M.CMD_HERO_MOVE then
    local entity = store.entities[cmd.hero_id]
    if entity and entity.nav_rally then
      entity.nav_rally.pos = {x = cmd.x, y = cmd.y}
      entity.nav_rally.new = true
      return true
    end
    return false, "Hero not found"

  elseif cmd.type == M.CMD_CALL_WAVE then
    store.send_next_wave = true
    return true

  elseif cmd.type == M.CMD_RAIN_OF_FIRE then
    local e = E:create_entity("user_power_1")
    e.pos.x, e.pos.y = cmd.x, cmd.y
    simulation:insert_entity(e)
    return true

  elseif cmd.type == M.CMD_REINFORCEMENT then
    for i = 1, 2 do
      local idx = math.random(1, 3)
      local e = E:create_entity("re_current_" .. idx)
      local offset = i == 1 and 10 or -10
      e.pos.x = cmd.x + offset
      e.pos.y = cmd.y + (i == 1 and -10 or 10)
      e.nav_rally.center = {x = cmd.x, y = cmd.y}
      e.nav_rally.pos = {x = e.pos.x, y = e.pos.y}
      simulation:insert_entity(e)
    end
    return true

  elseif cmd.type == M.CMD_HERO_ABILITY then
    local hero = store.entities[cmd.hero_id]
    if hero and hero.hero and hero.hero.skills and hero.hero.skills.ultimate then
      local u = hero.hero.skills.ultimate
      local e = E:create_entity(u.controller_name)
      e.pos.x, e.pos.y = cmd.x, cmd.y
      e.owner = hero
      e.level = u.level
      simulation:insert_entity(e)
      return true
    end
    return false, "Hero or ability not found"
  end

  return false, "Unknown command type"
end

--------------------------------------------------------------------------------
-- Hook Installation
--------------------------------------------------------------------------------

-- Install all command capture hooks
function M.install_hooks(hook_module)
  if M.hooks_installed then
    return true
  end

  main_hook = hook_module

  -- Try to hook into game_gui classes
  -- Note: These hooks need to be installed when the game classes are loaded
  -- For now, we use a polling approach in main_hook to detect game state

  -- Store originals for restoration
  M._originals = {}

  -- Hook into global game_gui if it exists
  local ok = pcall(function()
    local game_gui = rawget(_G, "game_gui")
    if game_gui then
      -- Hook TowerMenu if it exists
      if game_gui.towermenu and game_gui.towermenu.button_callback then
        M._originals.tower_menu_callback = game_gui.towermenu.button_callback
        game_gui.towermenu.button_callback = hook_tower_menu_callback(M._originals.tower_menu_callback)
      end
    end
  end)

  M.hooks_installed = true
  return true
end

-- Remove all command capture hooks
function M.remove_hooks()
  if not M.hooks_installed then
    return true
  end

  -- Restore originals
  local ok = pcall(function()
    local game_gui = rawget(_G, "game_gui")
    if game_gui and M._originals.tower_menu_callback then
      game_gui.towermenu.button_callback = M._originals.tower_menu_callback
    end
  end)

  M._originals = {}
  M.hooks_installed = false
  main_hook = nil

  return true
end

--------------------------------------------------------------------------------
-- Debug
--------------------------------------------------------------------------------

-- Get command type name
function M.get_command_name(cmd_type)
  local names = {
    [M.CMD_TOWER_BUILD] = "TOWER_BUILD",
    [M.CMD_TOWER_UPGRADE] = "TOWER_UPGRADE",
    [M.CMD_TOWER_SELL] = "TOWER_SELL",
    [M.CMD_TOWER_POWER] = "TOWER_POWER",
    [M.CMD_RALLY_POINT] = "RALLY_POINT",
    [M.CMD_HERO_MOVE] = "HERO_MOVE",
    [M.CMD_CALL_WAVE] = "CALL_WAVE",
    [M.CMD_RAIN_OF_FIRE] = "RAIN_OF_FIRE",
    [M.CMD_REINFORCEMENT] = "REINFORCEMENT",
    [M.CMD_HERO_ABILITY] = "HERO_ABILITY",
  }
  return names[cmd_type] or "UNKNOWN"
end

-- Format command for logging
function M.format_command(cmd)
  local name = M.get_command_name(cmd.type)
  local details = ""

  if cmd.type == M.CMD_TOWER_BUILD then
    details = string.format("holder=%s tower=%s", cmd.holder_id, cmd.tower_type)
  elseif cmd.type == M.CMD_TOWER_UPGRADE then
    details = string.format("tower=%s upgrade=%s", cmd.tower_id, cmd.upgrade_to)
  elseif cmd.type == M.CMD_TOWER_SELL then
    details = string.format("tower=%s", cmd.tower_id)
  elseif cmd.type == M.CMD_TOWER_POWER then
    details = string.format("tower=%s power=%s", cmd.tower_id, cmd.power_name)
  elseif cmd.type == M.CMD_RALLY_POINT or cmd.type == M.CMD_HERO_MOVE then
    details = string.format("entity=%s pos=%.0f,%.0f", cmd.entity_id or cmd.hero_id, cmd.x, cmd.y)
  elseif cmd.type == M.CMD_RAIN_OF_FIRE or cmd.type == M.CMD_REINFORCEMENT then
    details = string.format("pos=%.0f,%.0f", cmd.x, cmd.y)
  elseif cmd.type == M.CMD_HERO_ABILITY then
    details = string.format("hero=%s ability=%s pos=%.0f,%.0f", cmd.hero_id, cmd.ability, cmd.x, cmd.y)
  end

  return string.format("[P%d] %s: %s", cmd.pid or 0, name, details)
end

return M
