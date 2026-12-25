-- coop/ownership.lua — Tower slot ownership for multiplayer
--
-- Assigns tower spots to players by dividing plots evenly:
-- - Collects all tower holder entities by holder_id
-- - Sorts by holder_id (numeric order)
-- - Divides evenly among player count (2, 4, 8 players)
--
-- Example with 12 plots and 2 players:
--   P1 gets plots 1-6, P2 gets plots 7-12
--
-- Example with 12 plots and 4 players:
--   P1 gets 1-3, P2 gets 4-6, P3 gets 7-9, P4 gets 10-12

local M = {}

--------------------------------------------------------------------------------
-- Configuration
--------------------------------------------------------------------------------

M.enabled = false           -- Ownership system active
M.local_player_id = 1       -- This client's player ID (1, 2, 3, ...)
M.player_count = 2          -- Total players in the game

-- Cache of tower spot ownership
M.spot_ownership = {}       -- {[holder_id] = player_id}
M.holder_to_entity = {}     -- {[holder_id] = entity_id} for reverse lookup
M.ownership_computed = false
M.sorted_holders = {}       -- Sorted list of holder_ids for display
M.shared_plots = {}         -- {[holder_id] = true}: the level's own towers and camps

-- The level's own towers and camps are every player's (TASK-141, TASK-296;
-- the owner's rule, 2026-12-17): specials, special holders, prebuilt
-- barracks and towers, mercenary camps, in every game and mode. Their plot
-- keeps its place in the split but gets no owner, so the menu, the tower
-- menu check in game_hooks and the host's plot gate (lockstep plot_admit)
-- pass every player. No game flags them (docs/research/prebuilt-towers-and-
-- camps.md): a plain plot is tower.type "holder" in all three games, so a
-- plot whose tower has another type when the level starts was put there by
-- the level. A blocked plot (KRF tower_holder.blocked) becomes a plain plot
-- once bought and stays split. Taken once per level: the director makes a
-- new store table for every level load (director.lua:470), so a rerun on
-- the same store (a player joining) keeps the set, and towers players built
-- never turn shared. A plot keeps its holder_id through upgrades and sells.
M._level_store = nil        -- the store the set below was taken from
M._level_shared = {}        -- {[holder_id] = true}

-- A tower the level started with: typed, not a plain or blocked holder.
local function is_level_tower(entity)
  local t = entity.tower
  if type(t.type) ~= "string" or t.type == "holder" then return false end
  return not (type(entity.tower_holder) == "table" and entity.tower_holder.blocked == true)
end

--------------------------------------------------------------------------------
-- Logging
--------------------------------------------------------------------------------

-- Centralized logger: writes "[OWNERSHIP HH:MM:SS] ..." to the (per-role) MP log
local _logger = require("mod.logger").get("OWNERSHIP")
local function log(fmt, ...)
  pcall(_logger.info, fmt, ...)
end

--------------------------------------------------------------------------------
-- Ownership Calculation
--------------------------------------------------------------------------------

-- Get the holder_id for an entity (stable across both game instances)
local function get_holder_id(entity)
  if entity and entity.tower and entity.tower.holder_id then
    return entity.tower.holder_id
  end
  return nil
end

-- Determine which player owns a tower spot based on holder_id
function M.get_spot_owner(entity)
  if not M.enabled then
    return nil
  end

  local holder_id = get_holder_id(entity)
  if not holder_id then
    return nil
  end

  -- Look up from computed ownership table
  return M.spot_ownership[holder_id]
end

-- Check if local player can build on this spot
function M.can_build_on_spot(entity)
  if not M.enabled then
    return true  -- Not in multiplayer, allow everything
  end

  if not entity then
    return false
  end

  local owner = M.get_spot_owner(entity)
  if owner == nil then
    return true  -- Unknown spot, allow (safety fallback)
  end

  return owner == M.local_player_id
end

-- Compute ownership for all tower spots in the level
-- Divides plots evenly among players by holder_id order
function M.compute_ownership(store)
  if not store or not store.entities then
    return
  end

  M.spot_ownership = {}
  M.holder_to_entity = {}
  M.sorted_holders = {}
  M.shared_plots = {}

  -- Collect all tower holders
  local holders = {}
  for id, entity in pairs(store.entities) do
    if entity.tower and entity.tower.holder_id then
      local holder_id = entity.tower.holder_id
      if holder_id then
        table.insert(holders, {
          holder_id = holder_id,
          entity_id = id,
          level_tower = is_level_tower(entity),
          -- Parse numeric part for sorting (handles "3", "5", "7" etc.)
          sort_key = tonumber(holder_id) or 0,
        })
        M.holder_to_entity[holder_id] = id
      end
    end
  end

  -- The level's own towers, once per level (a store with no plot yet waits).
  if M._level_store ~= store and #holders > 0 then
    M._level_store = store
    M._level_shared = {}
    for _, h in ipairs(holders) do
      if h.level_tower then M._level_shared[h.holder_id] = true end
    end
  end
  for _, h in ipairs(holders) do
    h.shared = M._level_store == store and M._level_shared[h.holder_id] == true
  end

  -- Sort by holder_id (numeric order)
  table.sort(holders, function(a, b)
    return a.sort_key < b.sort_key
  end)

  -- Store sorted list for display/debug
  for _, h in ipairs(holders) do
    table.insert(M.sorted_holders, h.holder_id)
  end

  local total_spots = #holders
  local player_count = M.player_count
  if player_count < 1 then player_count = 1 end

  -- Balanced contiguous split: every player gets floor(total/N), the first
  -- total%N players one more. Two players match the old ceil split exactly.
  local base = math.floor(total_spots / player_count)
  local extra = total_spots % player_count
  local big_end = extra * (base + 1)  -- last index held by a player with one more

  -- Assign ownership by index
  local player_spot_counts = {}
  for i = 1, player_count do
    player_spot_counts[i] = 0
  end
  local shared_count = 0

  for i, holder in ipairs(holders) do
    -- Blocks of base+1 for P1..P<extra>, then blocks of base (base >= 1
    -- whenever i > big_end, since total_spots > big_end there).
    local player_id
    if i <= big_end then
      player_id = math.floor((i - 1) / (base + 1)) + 1
    else
      player_id = extra + math.floor((i - 1 - big_end) / base) + 1
    end

    -- A shared plot keeps its index, so no ordinary plot changes owner.
    if holder.shared then
      shared_count = shared_count + 1
      M.shared_plots[holder.holder_id] = true
    else
      M.spot_ownership[holder.holder_id] = player_id
      player_spot_counts[player_id] = player_spot_counts[player_id] + 1
    end
  end

  M.ownership_computed = true

  -- Log distribution
  local dist_str = ""
  for pid = 1, player_count do
    if dist_str ~= "" then dist_str = dist_str .. ", " end
    dist_str = dist_str .. string.format("P%d=%d", pid, player_spot_counts[pid] or 0)
  end
  if shared_count > 0 then
    dist_str = dist_str .. string.format(", shared=%d", shared_count)
  end
  log("Computed ownership: %d total spots, %d players: %s", total_spots, player_count, dist_str)
end

-- True only for a plot this side's own split marked shared (the level's own
-- towers, from its own store); false while ownership is off or not computed for this
-- level. holder_id as tower.holder_id holds it (a string): another type is
-- no key, so false. For the host's plot gate (TASK-141 S141-1).
function M.is_shared_plot(holder_id)
  return M.enabled == true and M.ownership_computed == true
    and M.shared_plots[holder_id] == true
end

-- Get ownership summary for display
function M.get_ownership_summary()
  local counts = {}
  local total = 0

  for holder_id, owner in pairs(M.spot_ownership) do
    counts[owner] = (counts[owner] or 0) + 1
    total = total + 1
  end

  return {
    player_counts = counts,  -- {[player_id] = spot_count}
    total_spots = total,
    player_count = M.player_count,
  }
end

-- Get list of holder_ids owned by a specific player
function M.get_player_spots(player_id)
  local spots = {}
  for holder_id, owner in pairs(M.spot_ownership) do
    if owner == player_id then
      table.insert(spots, holder_id)
    end
  end
  -- Sort for consistent display
  table.sort(spots, function(a, b)
    return (tonumber(a) or 0) < (tonumber(b) or 0)
  end)
  return spots
end

-- Get a spawn position near a player's owned tower spots
-- Returns {x, y} near the first owned tower spot, offset below the holder
function M.get_player_spawn_position(player_id, store)
  if not store or not store.entities then return nil end
  local spots = M.get_player_spots(player_id)
  if #spots == 0 then return nil end

  -- Use the middle spot for this player (more spread out than first spot)
  local mid_idx = math.ceil(#spots / 2)
  local holder_id = spots[mid_idx]
  local entity_id = M.holder_to_entity[holder_id]
  local entity = entity_id and store.entities[entity_id]
  if entity and entity.pos then
    -- Offset 30px below tower spot (toward path, avoids overlapping tower UI)
    return {x = entity.pos.x, y = entity.pos.y + 30}
  end
  return nil
end

--------------------------------------------------------------------------------
-- UI Blocking
--------------------------------------------------------------------------------

-- Original tower menu button callback
M._original_towermenu_can_afford = nil
M._towermenu_hooked = false

-- Hook the tower menu to block building on wrong spots
function M.hook_tower_menu()
  if not M.enabled then return end
  -- A new towermenu (game:restart's game_gui:init, all/game.lua:191, or the
  -- next level's) gets the hook again (TASK-292).
  local gg = package.loaded["all-desktop.game_gui"] or package.loaded["game_gui"]
  local tm = type(gg) == "table" and gg.towermenu or nil
  if M._towermenu_hooked and tm == M._towermenu_obj then return end

  local ok = pcall(function()
    local game_gui = package.loaded["all-desktop.game_gui"]
        or package.loaded["game_gui"]

    if not game_gui or not game_gui.towermenu then
      return
    end

    -- Hook the towermenu's show function to gray out blocked spots
    local orig_show = game_gui.towermenu.show
    if orig_show then
      game_gui.towermenu.show = function(self, ...)
        -- Check if selected entity is owned by local player
        local entity = game_gui.selected_entity
        if entity then
          local owner = M.get_spot_owner(entity)
          if owner and owner ~= M.local_player_id then
            -- Not our spot - show a message and don't show menu
            rawset(_G, "_mp_last_ping", "NOT YOUR SPOT (P" .. owner .. "'s)")
            rawset(_G, "_mp_last_ping_frame", rawget(_G, "_mp_frame") or 0)
            local okp, pulse = pcall(require, "mod.ui.plot_owner_pulse")
            if okp then pcall(pulse.trigger, entity, owner) end
            log("Blocked menu for spot owned by P%d", owner)

            -- Deselect and return without showing menu
            if game_gui.deselect_entity then
              game_gui:deselect_entity()
            end
            return
          end
        end

        return orig_show(self, ...)
      end

      M._towermenu_hooked = true
      M._towermenu_obj = game_gui.towermenu
      log("Tower menu hooked for ownership blocking")
    end
  end)
end

-- Unhook tower menu
function M.unhook_tower_menu()
  -- For simplicity, we don't restore - just disable the check
  M._towermenu_hooked = false
end

--------------------------------------------------------------------------------
-- Visual Indicators
--------------------------------------------------------------------------------

-- Player colors (up to 8 players)
M.PLAYER_COLORS = {
  [1] = {100, 150, 255},   -- Blue
  [2] = {255, 150, 100},   -- Orange
  [3] = {100, 255, 150},   -- Green
  [4] = {255, 100, 255},   -- Magenta
  [5] = {255, 255, 100},   -- Yellow
  [6] = {100, 255, 255},   -- Cyan
  [7] = {255, 180, 180},   -- Pink
  [8] = {180, 180, 255},   -- Lavender
}

-- Draw ownership indicators on tower spots
function M.draw_ownership_indicators()
  if not M.enabled then return end
  if not M.ownership_computed then return end

  local ok = pcall(function()
    local game_gui = package.loaded["all-desktop.game_gui"]
        or package.loaded["game_gui"]

    if not game_gui or not game_gui.game or not game_gui.game.store then
      return
    end

    local store = game_gui.game.store

    for holder_id, owner in pairs(M.spot_ownership) do
      local entity_id = M.holder_to_entity[holder_id]
      local entity = entity_id and store.entities[entity_id]

      if entity and entity.pos then
        local base_color = M.PLAYER_COLORS[owner] or {200, 200, 200}

        -- Brighten own spots, dim others
        local alpha = (owner == M.local_player_id) and 80 or 40
        local border_alpha = (owner == M.local_player_id) and 120 or 60

        local x, y = entity.pos.x, entity.pos.y

        -- Draw filled circle
        love.graphics.setColor(base_color[1], base_color[2], base_color[3], alpha)
        love.graphics.circle("fill", x, y, 25)

        -- Draw border
        love.graphics.setColor(base_color[1], base_color[2], base_color[3], border_alpha)
        love.graphics.circle("line", x, y, 25)
      end
    end

    -- Reset color
    love.graphics.setColor(255, 255, 255, 255)
  end)
end

--------------------------------------------------------------------------------
-- Initialization
--------------------------------------------------------------------------------

function M.init(local_player_id, player_count)
  M.local_player_id = local_player_id or 1
  M.player_count = player_count or 2
  M.enabled = true
  M.ownership_computed = false
  M.spot_ownership = {}
  M.holder_to_entity = {}
  M.sorted_holders = {}
  M.shared_plots = {}
  -- _level_store / _level_shared stay: init can run mid-level (a peer's
  -- id update, lockstep.lua:1043), and the set is keyed on the store anyway.

  log("Initialized for player %d of %d", M.local_player_id, M.player_count)
end

-- Update player count (e.g., when more players join)
function M.set_player_count(count)
  if count ~= M.player_count then
    M.player_count = count
    M.ownership_computed = false  -- Force recompute
    log("Player count changed to %d, will recompute ownership", count)
  end
end

function M.disable()
  M.enabled = false
  M.unhook_tower_menu()
  log("Disabled")
end

-- Update function - call each frame
function M.update()
  if not M.enabled then return end

  -- Hook tower menu if not done yet
  M.hook_tower_menu()

  -- Recompute ownership if needed (e.g., level changed or player count changed)
  if not M.ownership_computed then
    local ok = pcall(function()
      local game_gui = package.loaded["all-desktop.game_gui"]
          or package.loaded["game_gui"]
      if game_gui and game_gui.game and game_gui.game.store then
        M.compute_ownership(game_gui.game.store)
      end
    end)
  end
end

return M
