-- hooks/pause_sync.lua — Tick-stamped MP pause, resume countdown, notification safety net
--
-- Pause model (TASK-014 option B, chosen by the owner):
--   * ESC / HUD pause / F12 on any side sends a "pause" REQUEST to the host.
--   * The host picks the pause tick T (its current store.tick), and broadcasts
--     the confirmed pause immediately (not tick-synced: no net tick boundary
--     happens while the sim is paused). See lockstep.send_pause_control.
--   * Each side keeps simulating until its own store.tick reaches T, then
--     pauses. A side already past T pauses at once (overshoot, debug log).
--   * Closing the pause view sends a "start_countdown" request. The host
--     confirms it and every side runs a 3 s wall-clock countdown, then
--     unpauses. Everyone resumes from the same tick T.
--   * is_mp_paused() is true while paused or counting down. main_hook uses it
--     (TASK-019) to stop force-unpausing store.paused during an MP pause.
--
-- States: "idle" -> "pending" (confirmed pause, tick T not reached yet)
--         -> "paused" -> "countdown" -> "idle"
--
-- Usage:
--   local pause_sync = require("mod.hooks.pause_sync")
--   pause_sync.init(send_game_command_fn)
--   pause_sync.arm(round_id) / pause_sync.disarm()  -- once per level start
--   lockstep: host_authorize() + apply_control() for pause-control packets
--   -- per-frame:
--   pause_sync.try_hook_pauseview()
--   pause_sync.check_notification_pause()
--   pause_sync.update_countdown()

local M = {}

local log = require("mod.logger").get("PAUSE")

--------------------------------------------------------------------------------
-- Configuration
--------------------------------------------------------------------------------

M.COUNTDOWN_SECONDS = 3          -- Resume countdown length (wall-clock seconds)
M.MAX_COUNTDOWN_SECONDS = 10     -- Clamp for durations received from the network
-- A local request (pause or resume) with no confirmed answer after this many
-- seconds is dropped. A stuck resume falls back to a local countdown.
M.REQUEST_TIMEOUT = 5

--------------------------------------------------------------------------------
-- State
--------------------------------------------------------------------------------

M._state = "idle"                -- idle | pending | paused | countdown
M._pause_seq = 0                 -- Seq of the current confirmed pause (host-assigned)
M._host_seq = 0                  -- Host only: last seq handed out
M._pause_tick = nil              -- Tick T where the sim stops
M._pause_by = nil                -- Player who asked for the pause
M._countdown_after_pause = nil   -- Countdown confirmed while still pending
M._countdown_end_time = 0        -- Wall-clock end of the countdown
M._requested = nil               -- Outstanding local request: "pause" | "resume"
M._request_time = 0

-- Derived flags kept for lockstep.get_status() and older readers
M._mp_paused = false
M._countdown_active = false

M._pauseview_hooked = false
M._original_pauseview_hide = nil
M._original_pauseview_show = nil
M._notification_hooked = false

-- Injected callback to avoid circular require of lockstep
local send_command = nil

-- Armed = multiplayer level with a connected peer. Set by lockstep.init.
M.lobby_ready = false
M.armed_round = nil

--------------------------------------------------------------------------------
-- Helpers
--------------------------------------------------------------------------------

-- Wall-clock seconds. love.timer is real time, independent of frame rate.
local function now()
  local love_ref = rawget(_G, "love")
  if love_ref and love_ref.timer and love_ref.timer.getTime then
    return love_ref.timer.getTime()
  end
  return os.clock()
end

local function find_game_gui()
  return package.loaded["all-desktop.game_gui"] or package.loaded["game_gui"]
end

-- The pauseview shown now. game:restart runs game_gui:init again, which makes
-- a new one (all/game.lua:191; game_gui.lua:520, :772), TASK-292.
local function current_pauseview()
  local gg = find_game_gui()
  return gg and gg.pauseview or nil
end

local function get_store(store)
  if store then return store end
  local gg = find_game_gui()
  return gg and gg.game and gg.game.store or nil
end

local function set_ping(text)
  rawset(_G, "_mp_last_ping", text)
  rawset(_G, "_mp_last_ping_frame", rawget(_G, "_mp_frame") or 0)
end

local function clamp_duration(duration)
  local d = tonumber(duration) or M.COUNTDOWN_SECONDS
  if d < 0 then d = 0 end
  if d > M.MAX_COUNTDOWN_SECONDS then d = M.MAX_COUNTDOWN_SECONDS end
  return d
end

local function set_state(state)
  M._state = state
  M._mp_paused = (state == "paused" or state == "countdown")
  M._countdown_active = (state == "countdown")
  if state ~= "countdown" then rawset(_G, "_mp_resume_countdown", 0) end
end

local function show_pauseview()
  pcall(function()
    local gg = find_game_gui()
    local pv = gg and gg.pauseview
    if not pv or not pv.hidden then return end
    local orig = M._original_pauseview_show or pv._mp_original_show or pv.show
    orig(pv)
  end)
end

local function hide_pauseview()
  pcall(function()
    local gg = find_game_gui()
    local pv = gg and gg.pauseview
    if not pv or pv.hidden then return end
    local orig = M._original_pauseview_hide or pv._mp_original_hide or pv.hide
    orig(pv)
  end)
end

local function begin_countdown(duration)
  M._countdown_after_pause = nil
  M._requested = nil
  M._countdown_end_time = now() + duration
  set_state("countdown")
  set_ping("RESUMING in " .. tostring(duration) .. "...")
end

-- Stop the sim here (we reached or passed tick T)
local function enter_pause(store)
  local tick = store and store.tick or 0
  set_state("paused")
  if store then store.paused = true end
  show_pauseview()
  log.info("pause at tick=%d (local=%d, seq=%d, by P%s)", M._pause_tick or -1, tick,
      M._pause_seq, tostring(M._pause_by))
  if M._pause_tick and tick > M._pause_tick then
    log.debug("pause overshoot: %d ticks past T", tick - M._pause_tick)
  end
  set_ping("PAUSED by P" .. tostring(M._pause_by))
  if M._countdown_after_pause then
    begin_countdown(M._countdown_after_pause)
  end
end

local function finish_countdown(store)
  set_state("idle")
  M._requested = nil
  M._countdown_after_pause = nil
  hide_pauseview()
  store = get_store(store)
  if store then store.paused = false end
  log.info("Countdown finished — resuming from tick=%s", tostring(store and store.tick))
  set_ping("GAME RESUMED!")
end

--------------------------------------------------------------------------------
-- Initialization / arming
--------------------------------------------------------------------------------

-- Accept a send_command callback: fn(cmd_type, cmd_data) -> bool
function M.init(send_game_command_fn)
  send_command = send_game_command_fn
  log.info("pause_sync initialized")
end

-- Arm pause sync for a multiplayer level. Called once per level start.
function M.arm(round_id)
  M.lobby_ready = true
  M.armed_round = round_id
  log.info("pause sync armed (round=%s)", tostring(round_id))
end

-- Disarm (solo level, or no peer connected). Silent: solo must log nothing.
function M.disarm()
  M.lobby_ready = false
  M.armed_round = nil
end

-- Legacy setter, kept for callers that pass a bool.
function M.set_lobby_ready(ready)
  if ready then M.arm(M.armed_round) else M.disarm() end
end

-- True from the moment the local sim stops for an MP pause until the
-- countdown ends. Contract for main_hook (TASK-019).
function M.is_mp_paused()
  return M._state == "paused" or M._state == "countdown"
end

-- True when an extra catch-up tick (TASK-047) may run after the local sim
-- reached `tick`: idle, or a confirmed pause still pending with tick < T. So
-- an extra tick can reach T but never pass it. False while paused, counting
-- down, or pending with no valid T.
function M.extra_tick_allowed(tick)
  if M._state == "idle" then return true end
  if M._state ~= "pending" then return false end
  local pause_tick = M._pause_tick
  return type(tick) == "number" and type(pause_tick) == "number" and tick < pause_tick
end

--------------------------------------------------------------------------------
-- Reset (called on level transitions)
--------------------------------------------------------------------------------

local function clear_pause_state()
  set_state("idle")
  M._pause_seq = 0
  M._host_seq = 0
  M._pause_tick = nil
  M._pause_by = nil
  M._countdown_after_pause = nil
  M._countdown_end_time = 0
  M._requested = nil
end

-- Does NOT touch the armed flag: lockstep.init re-arms each level, and the
-- pending hook reset can run after init on the same frame.
function M.reset_hooks()
  M._pauseview_hooked = false
  M._original_pauseview_hide = nil
  M._original_pauseview_show = nil
  M._notification_hooked = false
  clear_pause_state()
  log.info("Hooks reset")
end

-- Alias for command_exec compatibility (quit_level)
function M.reset()
  clear_pause_state()
end

-- A synced restart (TASK-327a, design V8), on every side before game:restart:
-- idle with no tick T, by, countdown or request, the pause view hidden through
-- the original hide and store.paused false. _pause_seq and _host_seq are kept,
-- so a late pause packet from before the restart fails the seq <= _pause_seq
-- check (apply_control) and the next pause counts on from them.
function M.restart_reset(store)
  local was = M._state
  set_state("idle")
  M._pause_tick = nil
  M._pause_by = nil
  M._countdown_after_pause = nil
  M._countdown_end_time = 0
  M._requested = nil
  M._request_time = 0
  hide_pauseview()
  store = get_store(store)
  if type(store) == "table" then store.paused = false end
  log.info("restart reset: %s -> idle (seq=%d kept)", tostring(was), M._pause_seq)
end

--------------------------------------------------------------------------------
-- Host authority + apply (called from lockstep for pause-control packets)
--------------------------------------------------------------------------------

-- HOST ONLY. Turn a pause-control request into a confirmed command.
-- Returns cmd_type, cmd_data, or nil if the request is redundant.
function M.host_authorize(cmd_type, cmd_data, from_pid, store)
  if not M.lobby_ready then return nil end
  store = get_store(store)

  if cmd_type == "pause" then
    if M._state == "pending" or M._state == "paused" then return nil end
    -- idle, or re-pause during a countdown (cancels it, stays at T)
    M._host_seq = math.max(M._host_seq, M._pause_seq) + 1
    return "pause", {
      seq = M._host_seq,
      tick = store and store.tick or 0,
      by = from_pid,
    }
  end

  if cmd_type == "start_countdown" or cmd_type == "resume" then
    if M._state ~= "paused" and M._state ~= "pending" then return nil end
    if M._countdown_after_pause then return nil end
    return "start_countdown", {
      seq = M._pause_seq,
      tick = M._pause_tick,
      duration = M.COUNTDOWN_SECONDS,
      by = from_pid,
    }
  end

  return nil
end

-- TASK-502 (S495-3): a packet number field. Absent (nil) is ok and returns
-- nil. tonumber("nan") is NaN and "1e999" is inf; NaN passes every min/max
-- clamp, so both are refused explicitly, and `whole` refuses a fraction.
local function net_number(v, whole)
  if v == nil then return true, nil end
  local n = tonumber(v)
  if n == nil or n ~= n or n == math.huge or n == -math.huge then return false end
  if whole and n ~= math.floor(n) then return false end
  return true, n
end

-- ALL SIDES (host included). Apply a host-confirmed pause-control command.
function M.apply_control(cmd_type, cmd_data, from_pid, store)
  cmd_data = cmd_data or {}
  store = get_store(store)
  local ok_seq, seq = net_number(cmd_data.seq, true)
  local ok_tick, tick = net_number(cmd_data.tick, true)
  local ok_dur, duration = net_number(cmd_data.duration, false)
  if not (ok_seq and ok_tick and ok_dur) then
    log.debug("%s refused: seq ok=%s tick ok=%s duration ok=%s", tostring(cmd_type),
        tostring(ok_seq), tostring(ok_tick), tostring(ok_dur))
    return
  end
  seq = seq or 0

  if cmd_type == "pause" then
    if seq <= M._pause_seq then
      log.debug("Duplicate/stale pause seq=%d ignored", seq)
      return
    end
    M._pause_seq = seq
    M._pause_tick = tick or (store and store.tick) or 0
    M._pause_by = cmd_data.by or from_pid
    M._countdown_after_pause = nil
    M._requested = nil
    set_state("pending")
    -- Pause now if we already reached T, else update_countdown() waits for it
    if store and (store.tick or 0) >= M._pause_tick then
      enter_pause(store)
    else
      log.debug("pause pending: T=%d local=%s", M._pause_tick, tostring(store and store.tick))
    end
    return
  end

  if cmd_type == "start_countdown" then
    if seq ~= M._pause_seq then
      log.debug("start_countdown seq=%d does not match pause seq=%d", seq, M._pause_seq)
      return
    end
    duration = clamp_duration(duration)
    log.info("Countdown confirmed (seq=%d, %ss, by P%s)", seq, tostring(duration),
        tostring(cmd_data.by or from_pid))
    if M._state == "pending" then
      M._countdown_after_pause = duration  -- starts when we reach T
    elseif M._state == "paused" then
      begin_countdown(duration)
    end
    return
  end
end

--------------------------------------------------------------------------------
-- Legacy command_exec handlers. Pause control no longer goes through
-- command_exec (lockstep routes it to host_authorize/apply_control).
--------------------------------------------------------------------------------

function M.handle_pause(from_pid)
  log.debug("legacy handle_pause from P%s ignored", tostring(from_pid))
end

function M.handle_resume_legacy(from_pid)
  log.debug("legacy handle_resume from P%s ignored", tostring(from_pid))
end

function M.handle_start_countdown(duration)
  log.debug("legacy handle_start_countdown(%s) ignored", tostring(duration))
end

--------------------------------------------------------------------------------
-- Pauseview hooks (local input -> requests to the host)
--------------------------------------------------------------------------------

local function request(kind, cmd_type, cmd_data)
  if M._requested == kind and now() - M._request_time < M.REQUEST_TIMEOUT then
    return
  end
  M._requested = kind
  M._request_time = now()
  local sent = send_command and send_command(cmd_type, cmd_data or {})
  if not sent then
    -- Host applies synchronously and may have cleared _requested already
    if M._requested == kind then M._requested = nil end
    local main_hook = package.loaded["mod.main_hook"]
    local input_locked = main_hook and main_hook._input_locked
    if kind == "resume" and M._state == "paused" then
      -- Peer/host gone: the remaining side must still be able to resume
      log.info("start_countdown not sent (peer gone?) — local countdown")
      begin_countdown(M.COUNTDOWN_SECONDS)
    elseif kind == "pause" and M._state == "idle" and not input_locked then
      -- Left alone: pause locally at the current tick (resume falls back too)
      local store = get_store(nil)
      log.info("pause not sent (peer gone?) — local pause")
      -- seq is left alone so a later host-confirmed pause is never seen as stale
      M._pause_tick = store and store.tick or 0
      M._pause_by = nil
      M._countdown_after_pause = nil
      enter_pause(store)
    else
      log.info("%s request not sent (input locked or no transport)", cmd_type)
    end
    return
  end
  log.info("%s requested (local)", cmd_type)
end

-- Hook pauseview:show() and :hide(). Originals are stored on the pauseview
-- object so a re-hook of the same instance after reset_hooks() recovers them.
function M.try_hook_pauseview()
  if M._pauseview_hooked and current_pauseview() == M._pauseview_obj then return end
  if not M.lobby_ready then return end

  pcall(function()
    local game_gui = find_game_gui()
    if not game_gui or not game_gui.pauseview then return end

    local pauseview = game_gui.pauseview

    if pauseview._mp_hooked and pauseview._mp_original_show then
      M._original_pauseview_show = pauseview._mp_original_show
      M._original_pauseview_hide = pauseview._mp_original_hide
      M._pauseview_hooked = true
      M._pauseview_obj = pauseview
      log.info("Pauseview hooks re-attached")
      return
    end

    pauseview._mp_original_show = pauseview.show
    pauseview._mp_original_hide = pauseview.hide
    M._original_pauseview_show = pauseview._mp_original_show
    M._original_pauseview_hide = pauseview._mp_original_hide

    -- show(): ESC / HUD pause button / focus loss. In MP the view is only
    -- shown by enter_pause() once the confirmed pause reaches tick T.
    pauseview.show = function(self, ...)
      if not M.lobby_ready then
        return self._mp_original_show(self, ...)
      end
      if M._state == "idle" then
        request("pause", "pause", {})
      end
    end

    -- hide(): ESC / Resume button
    pauseview.hide = function(self, ...)
      if not M.lobby_ready or M._state == "idle" then
        return self._mp_original_hide(self, ...)
      end
      if M._state == "paused" then
        request("resume", "start_countdown", {duration = M.COUNTDOWN_SECONDS})
      end
      -- pending / countdown / request sent: keep the menu up
    end

    pauseview._mp_hooked = true
    M._pauseview_hooked = true
    M._pauseview_obj = pauseview
    log.info("Pauseview show/hide HOOKED!")
  end)
end

--------------------------------------------------------------------------------
-- Per-frame update: reach tick T, hold the pause, run the countdown
--------------------------------------------------------------------------------

function M.update_countdown()
  local state = M._state

  -- Drop stale local requests; a stuck resume counts down locally
  if M._requested and now() - M._request_time > M.REQUEST_TIMEOUT then
    local kind = M._requested
    M._requested = nil
    if kind == "resume" and state == "paused" then
      log.info("No confirmed countdown after %ds — local countdown", M.REQUEST_TIMEOUT)
      begin_countdown(M.COUNTDOWN_SECONDS)
      state = M._state
    end
  end

  if state == "idle" then return end

  local store = get_store(nil)

  if state == "pending" then
    -- Called before the game's update each frame. The normal tick advances
    -- one tick per update, and an extra catch-up tick (TASK-047) only runs
    -- while tick < T (extra_tick_allowed), so we stop exactly at T when T is
    -- ahead.
    if store and (store.tick or 0) >= (M._pause_tick or 0) then
      enter_pause(store)
    end
    return
  end

  -- paused / countdown: keep the sim held (notification hide etc. can clear it)
  if store and not store.paused then store.paused = true end

  if state == "countdown" then
    local remaining = M._countdown_end_time - now()
    rawset(_G, "_mp_resume_countdown", remaining > 0 and remaining or 0)
    if remaining <= 0 then
      finish_countdown(store)
    end
  end
end

-- No longer needed — using hook approach
function M.check_pause_state() end

--------------------------------------------------------------------------------
-- Notification safety net
--------------------------------------------------------------------------------

-- Notification view hooking removed — notifications show naturally in MP.
function M.try_hook_notification_view() end

-- If store.paused got set by anything we didn't control, force unpause.
-- In multiplayer, ONLY lockstep/pause_sync should control store.paused.
function M.check_notification_pause()
  if not M.lobby_ready then return end
  if M._state ~= "idle" and M._state ~= "pending" then return end

  pcall(function()
    -- Sync start holds store.paused = true on purpose every frame; leave it.
    local main_hook = package.loaded["mod.main_hook"]
    if main_hook and main_hook._waiting_for_sync_start then return end

    local store = get_store(nil)
    if not store or not store.paused then return end

    -- Debug level: this can fire every frame and info lines feed debug_logs.
    log.debug("Force-unpausing store (not our pause)")
    store.paused = false
  end)
end

return M
