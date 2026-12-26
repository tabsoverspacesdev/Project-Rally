-- Tower plot ownership: plots sorted by holder_id are split into contiguous
-- blocks, one per player.

local M = {}

M.enabled = false
M.local_player_id = 1
M.player_count = 2

M.spot_ownership = {}       -- {[holder_id] = player_id}
M.holder_to_entity = {}     -- {[holder_id] = entity_id} for reverse lookup
M.ownership_computed = false
M.sorted_holders = {}
M.shared_plots = {}         -- {[holder_id] = true}: the level's own towers and camps

-- The level's own towers and camps belong to every player: their plot keeps its
-- place in the split but gets no owner. No game flags them; a plain plot is
-- tower.type "holder" in all three games, so a typed tower at level start came
-- from the level. Taken once per store (the director makes a new store each
-- level load), so towers players build never turn shared.
M._level_store = nil        -- the store the set below was taken from
M._level_shared = {}        -- {[holder_id] = true}

-- A tower the level started with: typed, not a plain or blocked holder.
local function is_level_tower(entity)
  local t = entity.tower
  if type(t.type) ~= "string" or t.type == "holder" then return false end
  return not (type(entity.tower_holder) == "table" and entity.tower_holder.blocked == true)
end

local _logger = require("mod.logger").get("OWNERSHIP")
local function log(fmt, ...)
  pcall(_logger.info, fmt, ...)
end

-- Get the holder_id for an entity (stable across both game instances)
local function get_holder_id(entity)
  if entity and entity.tower and entity.tower.holder_id then
    return entity.tower.holder_id
  end
  return nil
end

function M.get_spot_owner(entity)
  if not M.enabled then
    return nil
  end

  local holder_id = get_holder_id(entity)
  if not holder_id then
    return nil
  end

  return M.spot_ownership[holder_id]
end

function M.can_build_on_spot(entity)
  if not M.enabled then
    return true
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

function M.compute_ownership(store)
  if not store or not store.entities then
    return
  end

  M.spot_ownership = {}
  M.holder_to_entity = {}
  M.sorted_holders = {}
  M.shared_plots = {}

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

  table.sort(holders, function(a, b)
    return a.sort_key < b.sort_key
  end)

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

-- True only for a plot this side's own split marked shared; false while
-- ownership is off or not computed for this level. holder_id is a string, as
-- tower.holder_id holds it.
function M.is_shared_plot(holder_id)
  return M.enabled == true and M.ownership_computed == true
    and M.shared_plots[holder_id] == true
end

function M.get_ownership_summary()
  local counts = {}
  local total = 0

  for holder_id, owner in pairs(M.spot_ownership) do
    counts[owner] = (counts[owner] or 0) + 1
    total = total + 1
  end

  return {
    player_counts = counts,
    total_spots = total,
    player_count = M.player_count,
  }
end

function M.get_player_spots(player_id)
  local spots = {}
  for holder_id, owner in pairs(M.spot_ownership) do
    if owner == player_id then
      table.insert(spots, holder_id)
    end
  end
  table.sort(spots, function(a, b)
    return (tonumber(a) or 0) < (tonumber(b) or 0)
  end)
  return spots
end

function M.get_player_spawn_position(player_id, store)
  if not store or not store.entities then return nil end
  local spots = M.get_player_spots(player_id)
  if #spots == 0 then return nil end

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

M._original_towermenu_can_afford = nil
M._towermenu_hooked = false

function M.hook_tower_menu()
  if not M.enabled then return end
  -- A new towermenu (game:restart or the next level) gets the hook again.
  local gg = package.loaded["all-desktop.game_gui"] or package.loaded["game_gui"]
  local tm = type(gg) == "table" and gg.towermenu or nil
  if M._towermenu_hooked and tm == M._towermenu_obj then return end

  local ok = pcall(function()
    local game_gui = package.loaded["all-desktop.game_gui"]
        or package.loaded["game_gui"]

    if not game_gui or not game_gui.towermenu then
      return
    end

    local orig_show = game_gui.towermenu.show
    if orig_show then
      game_gui.towermenu.show = function(self, ...)
        local entity = game_gui.selected_entity
        if entity then
          local owner = M.get_spot_owner(entity)
          if owner and owner ~= M.local_player_id then
            rawset(_G, "_mp_last_ping", "NOT YOUR SPOT (P" .. owner .. "'s)")
            rawset(_G, "_mp_last_ping_frame", rawget(_G, "_mp_frame") or 0)
            local okp, pulse = pcall(require, "mod.ui.plot_owner_pulse")
            if okp then pcall(pulse.trigger, entity, owner) end
            log("Blocked menu for spot owned by P%d", owner)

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

function M.unhook_tower_menu()
  -- For simplicity, we don't restore - just disable the check
  M._towermenu_hooked = false
end

M.PLAYER_COLORS = {
  [1] = {100, 150, 255},
  [2] = {255, 150, 100},
  [3] = {100, 255, 150},
  [4] = {255, 100, 255},
  [5] = {255, 255, 100},
  [6] = {100, 255, 255},
  [7] = {255, 180, 180},
  [8] = {180, 180, 255},
}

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

        local alpha = (owner == M.local_player_id) and 80 or 40
        local border_alpha = (owner == M.local_player_id) and 120 or 60

        local x, y = entity.pos.x, entity.pos.y

        love.graphics.setColor(base_color[1], base_color[2], base_color[3], alpha)
        love.graphics.circle("fill", x, y, 25)

        love.graphics.setColor(base_color[1], base_color[2], base_color[3], border_alpha)
        love.graphics.circle("line", x, y, 25)
      end
    end

    love.graphics.setColor(255, 255, 255, 255)
  end)
end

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

function M.set_player_count(count)
  if count ~= M.player_count then
    M.player_count = count
    M.ownership_computed = false
    log("Player count changed to %d, will recompute ownership", count)
  end
end

function M.disable()
  M.enabled = false
  M.unhook_tower_menu()
  log("Disabled")
end

function M.update()
  if not M.enabled then return end

  M.hook_tower_menu()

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
