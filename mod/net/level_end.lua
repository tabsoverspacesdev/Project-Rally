--------------------------------------------------------------------------------
-- Client level end waits for the host's (TASK-362)
--
-- The game ends a level in sys.level:on_update (decompiled all/systems.lua):
-- defeat when store.lives < 1 (:162), victory when the level script is done,
-- the waves are done and LU.has_alive_enemies(store) is false (:205). Enemy
-- copies on the client are not position-corrected, so the last one can walk
-- ahead of the host's and leave the map here first (goal_line, :1432). The
-- client's store is then empty and its own victory check fired 532 ticks
-- before the host's (TASK-345 run, KRF L16, enemy_blacksurge).
--
-- On the client, the level system's own victory check now sees an enemy
-- until the host's victory arrives (host_corrections, applied in
-- host_authority.apply_corrections), or until HOLD_MAX_TICKS of this side's
-- own ticks have passed with the store empty (then it ends alone, as before,
-- with an info line). The bound is local: no host value can extend it.
-- When the host's end comes first (the usual case: the host leads) nothing
-- is held and the game's check decides alone.
--
-- Defeat is not held: on the client goal_line's lives are put back
-- (combat_events LIVES_GUARD), and goal_line is the game's only lives writer
-- (all/systems.lua:1432), so lives reach 0 only from the host's stamped lives
-- correction, at the host's tick.
--
-- Only the call made from sys.level:on_update with no excluded list is held.
-- Level scripts call LU.has_alive_enemies from their coroutine inside the
-- same on_update (data/levels/level01.lua:38), but store.level.run_complete
-- stays false until that coroutine is dead (all/systems.lua:121-138), and the
-- hold needs it true, so a level script never sees the held answer.
-- If sys.level throws, M._in_level_system stays true until the next tick's
-- sys.level call returns; a call from another system in between could
-- be held, but only once the level is otherwise won (the same conditions).
--------------------------------------------------------------------------------

local M = {}

local log = require("mod.logger").get("LEVEL_END")

-- 30 s at the game's 60 ticks per second; the TASK-345 gap was 532 ticks.
M.HOLD_MAX_TICKS = 1800

M._lockstep = nil
M._in_level_system = false

-- Per attempt: keyed on the store (a new one each level) and its
-- restart_count (game:restart keeps the store and adds 1, all/game.lua:187).
local function new_state(store)
  return {store = store, restarts = store and store.restart_count, host_end = nil,
    held_at = nil, timed_out = false, reported = {}}
end
M._state = new_state(nil)

local function state_for(store)
  local st = M._state
  if st.store ~= store or st.restarts ~= store.restart_count then
    st = new_state(store)
    M._state = st
  end
  return st
end

-- A client in a session with a peer (connected_players counts self).
local function client_in_session()
  local ls = M._lockstep
  if type(ls) ~= "table" or ls.is_host or not ls.lobby_ready then return false end
  if type(ls.get_connected_player_count) == "function" then
    local ok, n = pcall(ls.get_connected_player_count)
    if ok and type(n) == "number" and n <= 1 then return false end
  end
  return true
end

-- True while the level system's victory check must wait for the host.
local function hold_victory(store)
  if type(store) ~= "table" or store.game_outcome ~= nil then return false end
  local level = store.level
  if type(level) ~= "table" or not level.run_complete or not store.waves_finished then
    return false
  end
  if not client_in_session() then return false end
  local st = state_for(store)
  if st.host_end or st.timed_out then return false end
  local tick = tonumber(store.tick) or 0
  if st.held_at == nil then
    st.held_at = tick
    log.info("[LEVEL_END] client victory held at tick %d: no enemy left here, waiting for"
      .. " the host's end (up to %d ticks)", tick, M.HOLD_MAX_TICKS)
  end
  if tick - st.held_at >= M.HOLD_MAX_TICKS then
    st.timed_out = true
    log.info("[LEVEL_END] client victory released at tick %d after %d ticks: no host end"
      .. " came (timeout)", tick, tick - st.held_at)
    return false
  end
  return true
end

-- Enemies here again (a late host spawn, a boss after a gap): the timeout
-- counts only an unbroken empty stretch, so a hold that started in an early
-- gap can't release at once when the field next empties (TASK-454: KRF L11,
-- held at 44497, released 4186 ticks later while the host played on 13 s).
local function clear_hold(store)
  local st = M._state
  if st.held_at == nil or st.host_end then return end
  if st.store ~= store or st.restarts ~= store.restart_count then return end
  log.info("[LEVEL_END] client victory hold cleared at tick %s: enemies here again after"
    .. " %d held ticks", tostring(store.tick), (tonumber(store.tick) or 0) - st.held_at)
  st.held_at = nil
end

-- The original's answer with the hold applied to its first value only. Its
-- other values (#store_enemies, #pending_enemies, all/level_utils.lua:554)
-- pass through: KRO level18.lua:49 waits on `select(2, ...)`, and a nil
-- there threw in its level script, so Bram never left `sitting` (TASK-427).
local function with_hold(store, excluded, alive, ...)
  if not M._in_level_system or excluded ~= nil then return alive, ... end
  if alive then
    local ok, err = pcall(clear_hold, store)
    if not ok then log.error("[LEVEL_END] hold clear failed: %s", tostring(err)) end
    return alive, ...
  end
  local ok, hold = pcall(hold_victory, store)
  if not ok then
    log.error("[LEVEL_END] hold check failed: %s", tostring(hold))
    return alive, ...
  end
  return hold or alive, ...
end

local function wrapped_has_alive_enemies(store, excluded, ...)
  local lu = package.loaded["level_utils"]
  local original = type(lu) == "table" and lu._mp_level_end_original
  if type(original) ~= "function" then return false, 0, 0 end
  return with_hold(store, excluded, original(store, excluded, ...))
end

local function wrapped_level_update(self, ...)
  local original = self._mp_level_end_original
  M._in_level_system = true
  local a, b = original(self, ...)
  M._in_level_system = false
  return a, b
end

-- Wraps LU.has_alive_enemies and sys.level:on_update once per process; the
-- originals stay on the game's modules (both outlive a level).
local function install()
  local lu = package.loaded["level_utils"]
  local sys = package.loaded["systems"]
  local level_sys = type(sys) == "table" and sys.level or nil
  if type(lu) ~= "table" or type(level_sys) ~= "table" then return false end
  if type(lu.has_alive_enemies) ~= "function" or type(level_sys.on_update) ~= "function" then
    return false
  end
  if not lu._mp_level_end_original then
    lu._mp_level_end_original = lu.has_alive_enemies
    lu.has_alive_enemies = wrapped_has_alive_enemies
  end
  if not level_sys._mp_level_end_original then
    level_sys._mp_level_end_original = level_sys.on_update
    level_sys.on_update = wrapped_level_update
  end
  return true
end

--- Level entry (host_authority.init). Both sides install; only a client holds.
function M.init(lockstep_ref)
  M._lockstep = lockstep_ref
  M._in_level_system = false
  local ok, done = pcall(install)
  if not ok then
    log.error("[LEVEL_END] not installed: %s", tostring(done))
  elseif not done then
    log.info("[LEVEL_END] not installed: level_utils or systems not loaded")
  end
end

--- Client: the host's victory or defeat arrived (host_authority.apply_corrections).
--- @param kind  string  "victory" or "defeat"
--- @param store table   this side's store
function M.note_host_end(kind, store)
  if (kind ~= "victory" and kind ~= "defeat") or type(store) ~= "table" then return end
  local st = state_for(store)
  -- One "Host reports" line per kind and attempt (S362-3: one packet can
  -- carry thousands of these events).
  if not st.reported[kind] then
    st.reported[kind] = true
    log.info("Host reports %s", kind)
  end
  -- Only a victory releases (WARDEN-236): the host's lives 0 is a stamped
  -- correction held to the host's tick, so a client behind the host would
  -- win with full lives if a defeat released it. Its defeat comes from that
  -- lives correction (sys.level checks lives first), or else the
  -- HOLD_MAX_TICKS timeout releases the hold as usual.
  if kind ~= "victory" or st.host_end then return end
  st.host_end = kind
  if st.held_at then
    log.info("[LEVEL_END] host %s arrived at tick %s; client victory held %d ticks",
      tostring(kind), tostring(store.tick), (tonumber(store.tick) or 0) - st.held_at)
  end
end

return M
