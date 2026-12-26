-- Co-op UI overlays: remote cursor, player colors and hero ownership markers.

local M = {}

local ownership = require("mod.coop.ownership")
local gold = require("mod.coop.gold")
local hero = require("mod.coop.hero")
local util = require("mod.util")

M.enabled = false
M.local_player_id = 1
M.player_count = 2

-- Player colors, 0-255 (Love 0.10.2). Up to 8 players.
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

M.remote_cursor = {
  target_x = 0,
  target_y = 0,
  display_x = 0,
  display_y = 0,
  visible = false,
  last_update = 0,
  player_id = 2,
}

M.CURSOR_TIMEOUT = 2.0  -- seconds

-- Cursor smoothing factor (0-1, lower = smoother but more lag)
M.CURSOR_SMOOTHING = 0.15

local _logger = require("mod.logger").get("UI")
local function log(fmt, ...)
  pcall(_logger.info, fmt, ...)
end

function M.update_remote_cursor(x, y, player_id)
  M.remote_cursor.target_x = x
  M.remote_cursor.target_y = y
  M.remote_cursor.player_id = player_id or M.get_remote_player_id()
  M.remote_cursor.last_update = os.clock()

  -- If cursor just became visible, snap to position immediately
  if not M.remote_cursor.visible then
    M.remote_cursor.display_x = x
    M.remote_cursor.display_y = y
  end
  M.remote_cursor.visible = true
end

function M.update_cursor_smoothing()
  if not M.remote_cursor.visible then return end

  local dx = M.remote_cursor.target_x - M.remote_cursor.display_x
  local dy = M.remote_cursor.target_y - M.remote_cursor.display_y

  M.remote_cursor.display_x = M.remote_cursor.display_x + dx * M.CURSOR_SMOOTHING
  M.remote_cursor.display_y = M.remote_cursor.display_y + dy * M.CURSOR_SMOOTHING
end

function M.hide_remote_cursor()
  M.remote_cursor.visible = false
end

function M.get_remote_player_id()
  return M.local_player_id == 1 and 2 or 1
end

function M.draw_remote_cursor()
  if not M.remote_cursor.visible then return end

  local now = os.clock()
  if now - M.remote_cursor.last_update > M.CURSOR_TIMEOUT then
    M.remote_cursor.visible = false
    return
  end

  M.update_cursor_smoothing()

  local wx = M.remote_cursor.display_x
  local wy = M.remote_cursor.display_y
  local x, y = world_to_screen(wx, wy)
  local pid = M.remote_cursor.player_id
  local color = M.PLAYER_COLORS[pid] or {255, 255, 255}

  love.graphics.setColor(color[1], color[2], color[3], 200)

  love.graphics.circle("line", x, y, 15)

  love.graphics.line(x - 20, y, x - 8, y)
  love.graphics.line(x + 8, y, x + 20, y)
  love.graphics.line(x, y - 20, x, y - 8)
  love.graphics.line(x, y + 8, x, y + 20)

  love.graphics.setColor(color[1], color[2], color[3], 255)
  love.graphics.print("P" .. pid, x + 18, y - 8)

  love.graphics.setColor(255, 255, 255, 255)
end

function M.owns_hero(hero_slot)
  if not M.enabled then return true end
  return hero.owns_hero_slot(hero_slot)
end

function M.get_hero_owner(hero_slot)
  return hero.get_hero_owner(hero_slot)
end

function M.draw_hero_indicators()
  if not M.enabled then return end

  local ok = pcall(function()
    local game_gui = package.loaded["game_gui"]
    if not game_gui then return end

    local store = nil
    if game_gui.game and game_gui.game.store then
      store = game_gui.game.store
    end

    if not store or not store.entities then return end

    local hero_idx = 0
    for id, entity in util.sorted_entity_pairs(store.entities) do
      if entity.hero then
        hero_idx = hero_idx + 1
        local owner = M.get_hero_owner(hero_idx)
        local color = M.PLAYER_COLORS[owner] or {255, 255, 255}

        if entity.pos then
          love.graphics.setColor(color[1], color[2], color[3], 150)
          love.graphics.circle("line", entity.pos.x, entity.pos.y - 30, 20)
          love.graphics.setColor(color[1], color[2], color[3], 80)
          love.graphics.circle("fill", entity.pos.x, entity.pos.y - 30, 18)

          love.graphics.setColor(255, 255, 255, 255)
          love.graphics.print("P" .. owner, entity.pos.x - 8, entity.pos.y - 55)
        end
      end
    end

    love.graphics.setColor(255, 255, 255, 255)
  end)
end

function M.draw_connection_indicator(connected, player_id, peer_connected)
  if not M.enabled then return end

  local w = love.graphics.getWidth()
  local color = connected and {100, 255, 100} or {255, 100, 100}

  love.graphics.setColor(color[1], color[2], color[3], 200)
  love.graphics.circle("fill", w - 15, 15, 5)

  if peer_connected then
    love.graphics.setColor(100, 255, 100, 200)
    love.graphics.circle("fill", w - 30, 15, 5)
  end

  love.graphics.setColor(255, 255, 255, 255)
end

function M.draw()
  if not M.enabled then return end

  -- Push/pop OUTSIDE pcall so pop is guaranteed even if drawing errors
  love.graphics.push()
  love.graphics.origin()
  love.graphics.setScissor()

  pcall(function()
    M.draw_remote_cursor()

    gold.draw_overlay()
  end)

  love.graphics.pop()
end

local function screen_to_world(sx, sy)
  local wx, wy = sx, sy
  pcall(function()
    local game_gui = package.loaded["all-desktop.game_gui"] or package.loaded["game_gui"]
    if game_gui and game_gui.game then
      local game = game_gui.game
      local scale = game.game_scale or 1
      local ox = game.game_ref_origin and game.game_ref_origin.x or 0
      local oy = game.game_ref_origin and game.game_ref_origin.y or 0
      local ref_h = game.ref_h or 1080
      -- Screen to world: world_x = (screen_x - origin_x) / scale
      wx = (sx - ox) / scale
      wy = ref_h - (sy - oy) / scale  -- y is flipped (ref_h - world_y)
    end
  end)
  return wx, wy
end

local function world_to_screen(wx, wy)
  local sx, sy = wx, wy
  pcall(function()
    local game_gui = package.loaded["all-desktop.game_gui"] or package.loaded["game_gui"]
    if game_gui and game_gui.game then
      local game = game_gui.game
      local scale = game.game_scale or 1
      local ox = game.game_ref_origin and game.game_ref_origin.x or 0
      local oy = game.game_ref_origin and game.game_ref_origin.y or 0
      local ref_h = game.ref_h or 1080
      sx = wx * scale + ox
      sy = (ref_h - wy) * scale + oy
    end
  end)
  return sx, sy
end

function M.get_local_cursor()
  local x, y = 0, 0
  pcall(function()
    x, y = love.mouse.getPosition()
  end)
  -- Convert to world coords so it's resolution/camera independent
  return screen_to_world(x, y)
end

M._last_cursor_broadcast = 0
M.CURSOR_BROADCAST_INTERVAL = 0.1  -- seconds

function M.should_broadcast_cursor()
  local now = os.clock()
  if now - M._last_cursor_broadcast >= M.CURSOR_BROADCAST_INTERVAL then
    M._last_cursor_broadcast = now
    return true
  end
  return false
end

function M.init(local_player_id, player_count)
  M.local_player_id = local_player_id or 1
  M.player_count = player_count or 2
  M.enabled = true

  M.remote_cursor = {
    target_x = 0,
    target_y = 0,
    display_x = 0,
    display_y = 0,
    visible = false,
    last_update = 0,
    player_id = M.get_remote_player_id(),
  }

  ownership.init(local_player_id, player_count)
  gold.init(local_player_id)
  hero.init(local_player_id)

  log("Initialized for player %d of %d", M.local_player_id, M.player_count)
end

function M.set_player_count(count)
  M.player_count = count
  ownership.set_player_count(count)
  log("Player count updated to %d", count)
end

function M.reset_level()
  M.remote_cursor.visible = false
  ownership.ownership_computed = false
  gold.reset_level()
  hero.reset_level()
  log("Reset for new level")
end

function M.disable()
  M.enabled = false
  ownership.disable()
  gold.disable()
  hero.disable()
  log("Disabled")
end

return M
