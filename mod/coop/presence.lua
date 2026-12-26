-- mod/coop/presence.lua - the game's side of Steam rich presence.
--
-- step() runs once a frame:
--   start  publishes presence once Steam is up, so friends see the menu
--          state before any host or join.
--   level  sets or clears the level presence when the level changes.
--   quit   clears presence from director:quit, which shuts Steam down
--          before love.event.quit, and from love.quit (the close button).
-- Nothing here logs an id, a tag or a name.

local M = {}

local log = require("mod.logger").get("PRESENCE")

M._started = false -- publish_presence ran with Steam up
M._level = nil     -- "<level>:<difficulty>" last given to set_presence_level
M._cleared = false -- the quit clear ran

-- The game's Steam lib and ISteamFriends while its Steam service is up, else
-- nil. friends_api checks the interface pointer (never a call through NULL).
local function friends()
  local svc = package.loaded["platform_services_steam"]
  if type(svc) ~= "table" or not svc.inited then return nil end
  local sl = package.loaded["mod.net.steam_lobby"]
  if type(sl) ~= "table" or type(sl.friends_api) ~= "function" then return nil end
  local ok, lib, iface = pcall(sl.friends_api)
  if not ok or lib == nil then return nil end
  return lib, iface
end

local function start(transport)
  if M._started or type(transport.publish_presence) ~= "function" then return end
  if not friends() then return end
  M._started = true
  if pcall(transport.publish_presence) then
    log.info("presence started")
  else
    log.error("presence not started: publish failed")
  end
end

-- The running level's "<idx>:<difficulty>" and its two numbers, or nil.
local function current_level()
  local d = package.loaded["director"]
  local ai = type(d) == "table" and d.active_item or nil
  if type(ai) ~= "table" or ai.item_name ~= "game" or type(ai.store) ~= "table" then
    return nil
  end
  local idx, diff = tonumber(ai.store.level_idx), tonumber(ai.store.level_difficulty)
  if not idx or not diff then return nil end
  return string.format("%d:%d", idx, diff), idx, diff
end

local function track_level(transport)
  if type(transport.set_presence_level) ~= "function" then return end
  local key, idx, diff = current_level()
  if key == M._level then return end
  M._level = key
  local ok
  if key then
    ok = pcall(transport.set_presence_level, idx, diff)
  else
    ok = pcall(transport.set_presence_level)
  end
  if not ok then log.error("presence level not set") end
end

-- Clears this game's rich presence once, while Steam is up. Never throws.
function M.clear_on_quit()
  if M._cleared then return end
  M._cleared = true
  local ok = pcall(function()
    local lib, iface = friends()
    if not lib then return end
    lib.SteamAPI_ISteamFriends_ClearRichPresence(iface)
    log.info("presence cleared (quit)")
  end)
  if not ok then log.error("presence not cleared at quit") end
end

local function wrap_director_quit()
  local d = package.loaded["director"]
  if type(d) ~= "table" or type(d.quit) ~= "function" or d._mp_presence_original_quit then
    return
  end
  d._mp_presence_original_quit = d.quit
  d.quit = function(...)
    M.clear_on_quit()
    return d._mp_presence_original_quit(...)
  end
end

-- love.quit, once. Its result is kept: true still stops the quit.
function M.install_quit()
  if love._mp_presence_original_quit ~= nil then return end
  local original = love.quit
  love._mp_presence_original_quit = original or false
  love.quit = function(...)
    M.clear_on_quit()
    if original then return original(...) end
  end
end

-- Once a frame. Never throws.
function M.step()
  local ok = pcall(function()
    wrap_director_quit()
    local transport = package.loaded["mod.net.transport"]
    if type(transport) ~= "table" then return end
    start(transport)
    track_level(transport)
  end)
  if not ok and not M._step_failed then
    M._step_failed = true
    log.error("presence step failed")
  end
end

return M
