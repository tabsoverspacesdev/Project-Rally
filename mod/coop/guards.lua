-- mod/coop/guards.lua - co-op's crash guards must survive a mod.
--
-- A guard is a function a co-op hook built and installed in a game table,
-- kept here as {holder, key, fn}. The installer registers the exact function
-- it built at every (re)install; nothing is ever adopted from the slot.
--   check(source, mp)  co-op only: puts back any guard no longer in place,
--                    before the next game tick. Solo games are left alone.
--   missing()        guards that apply but aren't in place, plus
--                    "frame_check" once the per-frame check has stopped.
--   level_frame()    a co-op level still missing a guard after
--                    LEVEL_GRACE_FRAMES is refused (this side leaves). A level
--                    already running when co-op started is never refused.
--   watchdog()       true once store.tick runs STALL_TICKS past the last
--                    frame_tick. Game ticks are the measure because lockstep
--                    updates also run while the level is held paused.
-- Nothing here relaxes a check on peer packets.

local M = {}

local log = require("mod.logger").get("ADDON")

M.LEVEL_GRACE_FRAMES = 60   -- hooks install in the level's first frames
M.LEAVE_TRIES = 3           -- go_to_map attempts for one refusal, one per frame
M.STALL_TICKS = 60          -- game ticks run with no frame_tick
M.FRAME_CHECK = "frame_check"
M.PING_SOURCE = { custom_script = "A mod (custom_script)", unknown = "A mod" }

-- Guards outside mod/net. dodge_walk (the harasser hang guard) applies while
-- script_utils has the function: without it the hanging walk can't run.
M.APPLIES = {
  { name = "dodge_walk", module = "script_utils", key = "y_enemy_walk_until_blocked" },
}

M._guards = {}          -- name -> {holder, key, fn}
M._order = {}           -- names in register order
M.REQUIRED = {}         -- names from need(), in order
M._required = {}
M._logged = {}          -- name .. "\0" .. source -> true
M._pinged = {}          -- source -> true
M._level_store = nil
M._level_frames = 0
M._level_done = false
M._level_skip = false   -- the store was first seen outside co-op
M._leave_tries = 0
M._leave_failed_logged = false
M.refused = 0           -- levels refused this session
M.frames = 0            -- frame_tick count
M._watch_frames = 0     -- frames at the watchdog's last look
M._watch_store = nil    -- the store and its tick at the last frame_tick seen
M._watch_tick = 0
M.stalled = false

local function ping(text)
  rawset(_G, "_mp_last_ping", text)
  rawset(_G, "_mp_last_ping_frame", rawget(_G, "_mp_frame") or 0)
end

-- Keep fn, the function the caller built, as the guard called name,
-- installed at holder[key].
function M.register(name, holder, key, fn)
  if type(name) ~= "string" or type(holder) ~= "table" or type(key) ~= "string"
      or type(fn) ~= "function" then
    return false
  end
  if not M._guards[name] then M._order[#M._order + 1] = name end
  M._guards[name] = { holder = holder, key = key, fn = fn }
  return true
end

-- A level can't start in co-op until a guard called name is registered.
function M.need(name)
  if type(name) ~= "string" or M._required[name] then return end
  M._required[name] = true
  M.REQUIRED[#M.REQUIRED + 1] = name
end

function M.check(source, mp)
  if not mp then return false end
  source = type(source) == "string" and source or "unknown"
  local changed = false
  for _, name in ipairs(M._order) do
    local g = M._guards[name]
    if rawget(g.holder, g.key) ~= g.fn then
      rawset(g.holder, g.key, g.fn)
      changed = true
      local seen = name .. "\0" .. source
      if not M._logged[seen] then
        M._logged[seen] = true
        log.info("ADDON guard rewrapped: %s by %s", name, source)
      end
    end
  end
  if changed and not M._pinged[source] then
    M._pinged[source] = true
    local who = M.PING_SOURCE[source] or ("An add-on (" .. source .. ")")
    ping(who .. " tried to change part of the game co-op needs. Co-op undid it.")
  end
  return changed
end

function M.missing()
  local out = {}
  for _, w in ipairs(M.APPLIES) do
    local holder = package.loaded[w.module]
    local g = M._guards[w.name]
    if type(holder) == "table" and type(rawget(holder, w.key)) == "function"
        and not (g and g.holder == holder and rawget(holder, w.key) == g.fn) then
      out[#out + 1] = w.name
    end
  end
  for _, name in ipairs(M.REQUIRED) do
    local g = M._guards[name]
    if not (g and rawget(g.holder, g.key) == g.fn) then out[#out + 1] = name end
  end
  if M.stalled then out[#out + 1] = M.FRAME_CHECK end
  return out
end

function M.frame_tick()
  M.frames = M.frames + 1
end

function M.level_store()
  local main_tbl = rawget(_G, "main")
  local ai = type(main_tbl) == "table" and type(main_tbl.handler) == "table"
    and main_tbl.handler.active_item or nil
  if type(ai) == "table" and ai.item_name == "game" and type(ai.store) == "table" then
    return ai.store
  end
  return nil
end

function M.watchdog()
  local store = M.level_store()
  local tick = store and tonumber(store.tick) or 0
  if M.frames ~= M._watch_frames or store ~= M._watch_store then
    M._watch_frames, M._watch_store, M._watch_tick = M.frames, store, tick
    return false
  end
  if store == nil or tick - M._watch_tick < M.STALL_TICKS then return false end
  if not M.stalled then
    M.stalled = true
    log.info("ADDON guard check not running")
  end
  return true
end

-- A refusal is a forced exit, not a quit vote: game_hooks.quit_now sends
-- quit_level to the peer and leaves. True when it ran.
local function leave_level()
  local gg = package.loaded["game_gui"] or package.loaded["all-desktop.game_gui"]
  if type(gg) ~= "table" or type(gg.go_to_map) ~= "function" then
    return false, "no go_to_map"
  end
  local gh = package.loaded["mod.hooks.game_hooks"]
  if type(gh) == "table" and type(gh.quit_now) == "function" then
    local ok, left, _, err = pcall(gh.quit_now, gg, "addon guard refusal")
    if not ok then return false, left end
    return left, err
  end
  return pcall(gg.go_to_map, gg)
end

-- store: the running level's store or nil; mp_on: a co-op session; ids_of:
-- a function giving the Rules addon ids from the a field, joined by ", "
-- ("" when none), called only for a refusal.
function M.level_frame(store, mp_on, ids_of)
  if store ~= M._level_store then
    M._level_store, M._level_frames, M._level_done = store, 0, false
    M._level_skip, M._leave_tries = not mp_on, 0
  end
  if store == nil or M._level_done then return end
  if M._level_skip then
    if mp_on then
      M._level_done = true
      log.info("ADDON guard check skipped: co-op began during this level")
    end
    return
  end
  if not mp_on then return end
  M._level_frames = M._level_frames + 1
  if M._leave_tries == 0 then
    local miss = M.missing()
    if #miss == 0 then
      M._level_done = true
      return
    end
    if M._level_frames < M.LEVEL_GRACE_FRAMES then return end
    M.refused = M.refused + 1
    for _, name in ipairs(miss) do log.info("ADDON guard missing: %s", name) end
    local got, ids = pcall(ids_of)
    if not got then ids = "" end
    local who = (type(ids) == "string" and ids ~= "") and ("an add-on (" .. ids .. ")")
      or "a mod"
    ping("This level can't start in co-op: " .. who .. " replaced part of the game co-op"
      .. " needs to stay stable. Turn it off and "
      .. (M.stalled and "restart the game." or "try again."))
  end
  M._leave_tries = M._leave_tries + 1
  local left, err = leave_level()
  if left or M._leave_tries >= M.LEAVE_TRIES then M._level_done = true end
  if not left and not M._leave_failed_logged then
    M._leave_failed_logged = true
    log.error("ADDON level refusal failed: %s", tostring(err))
  end
end

return M
