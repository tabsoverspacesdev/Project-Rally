-- main_hook.lua — Monkey-patch love.update/love.draw for multiplayer
-- Phase 4: Lockstep networking with relay server
--
-- Usage: require("mod.main_hook"):install()
--
-- This module intercepts the game loop to:
-- 1. Capture player commands before they're executed
-- 2. Insert lockstep synchronization points
-- 3. Replay commands from both local and remote players
-- 4. Draw multiplayer overlay (peer cursor, connection status)

local M = {}

-- Dependencies (loaded lazily to avoid circular requires)
local lockstep = nil
local transport = nil
local commands = nil

local function load_dependencies()
  if not lockstep then
    lockstep = require("mod.net.lockstep")
    transport = require("mod.net.transport")
    commands = require("mod.coop.commands")
  end
end

-- Module state
M.installed = false
M.enabled = false           -- Toggle multiplayer mode on/off
M.in_game = false           -- True when in gameplay (not menu)
M.connected = false         -- True when connected to relay

-- Original function references (saved before patching)
M._original_love_update = nil
M._original_love_draw = nil

-- Game object references (set when entering gameplay)
M.game = nil                -- The game scene object
M.simulation = nil          -- The simulation object
M.store = nil               -- The store object (game state)

-- Multiplayer state
M.local_player_id = 1       -- This client's player ID (1 or 2)
M.net_tick = 0              -- Current network tick
M.NET_TICK_INTERVAL = 6     -- Game ticks per network tick (tick = 1/60 s, so 100 ms)

-- Fixed step rate (TASK-250): 60 sim steps per real second on every
-- machine in a co-op level. Each frame adds its real dt (times
-- lockstep.step_rate, 1 on the host) to an accumulator and runs as many
-- simulation:do_tick() steps as it owes; the game's own one step per frame
-- (simulation:update) is switched off by store.to. Bounds so a slow PC can't
-- spiral: dt is clamped, the debt is capped, the steps stop at a time budget.
M.MAX_FRAME_DT = 0.25       -- s of real time one frame may add
M.MAX_STEPS_PER_FRAME = 30  -- 0.25 s at 2x (catch-up)
M.STEP_BUDGET_S = 0.1       -- no further step once a frame's steps took this long
M.STEP_SNAP_S = 0.002       -- a step runs when the debt is within this of one step
M.STEP_SHARE_MAX = 0.8      -- steps over this share of a frame's dt: no catch-up next frame
-- S254-1: main_hook's own bounds on lockstep's rate. Exactly 0 (the start
-- hold) or [RATE_MIN, 2], RATE_MIN never under STEP_RATE_FLOOR; anything else
-- is 1. Zero rate for more than ZERO_RATE_MAX_S of wall time in a row: 1 until
-- the level is left.
M.STEP_RATE_FLOOR = 0.8     -- the S238-1 bound (at most 20 % slower)
M.ZERO_RATE_MAX_S = 2.5     -- lockstep's hold is at most 2 s
M.STEPS_LOG_S = 30          -- one STEPS info line per this many s of stepping time
M._step_acc = 0             -- s of sim time owed
-- TASK-254: on the host, the time a frame over MAX_FRAME_DT loses is kept as
-- debt, at most HOST_DEBT_MAX_S, and paid into the accumulator as far as its
-- cap leaves room, so it runs inside the same per-frame step cap and time
-- budget. The host then still averages 60 steps per real second after a
-- hitch. When every frame is slow the debt stops at the cap and the step cap
-- and budget still bound each frame. The client keeps none: its catch-up
-- (lockstep.step_rate) covers its own lost time.
M.HOST_DEBT_MAX_S = 1.0
M._host_debt = 0            -- s of host time lost by long frames, still owed
M._debt_kept = 0            -- this level: s added to the debt
M._debt_dropped = 0         -- this level: s lost at HOST_DEBT_MAX_S
-- Autotest switch (mod/autotest/runner.lua): add one step of time to the
-- accumulator every frame. main_hook's own gates (step_refusal) still apply.
M.force_extra_tick = false
-- Optional fn(store), set by the autotest runner: runs right before each
-- step after a frame's first, while store.tick is the tick reached so far.
M.before_extra_tick = nil
M.extra_ticks_run = 0       -- Steps after a frame's first since the mod loaded (autotest reads it)
-- Autotest switch (TASK-218, mod/autotest/runner.lua): the host's run is over
-- and it waits for a slow client; its sim holds at its end tick (store.paused,
-- as the synced start holds it) so its lead stops growing. lockstep.update and
-- the rest of love.update still run (packets, alive, hash intake).
M.hold_sim = false

-- Connection config
M.lobby_id = nil

-- Command capture buffer (legacy - now delegated to lockstep)
M.local_commands = {}       -- Commands from local player this net tick
M.remote_commands = {}      -- Commands from remote player this net tick
M.command_log = {}          -- Full log for replay/debug

-- Timing
M.last_net_tick_ts = 0      -- Timestamp of last net tick boundary

-- Logging — use centralized logger
local _logger_mod = require("mod.logger")
local _logger = _logger_mod.get("MAIN_HOOK")
local function log(fmt, ...)
  local ok, err = pcall(_logger.info, fmt, ...)
  if not ok then
    -- Fallback: write directly if logger fails (same per-role path as logger)
    pcall(function()
      local f = io.open(_logger_mod.LOG_FILE_PATH, "a")
      if f then
        f:write("[MAIN_HOOK FALLBACK] " .. tostring(fmt) .. "\n")
        f:flush()
        f:close()
      end
    end)
  end
end

local function log_error(fmt, ...)
  log("ERROR: " .. fmt, ...)
end

--------------------------------------------------------------------------------
-- Sync start readiness (TASK-027)
--
-- Per round (armed in on_enter_game): _sync_start_ready_pids[pid] = true once
-- a level_loaded with this round_id arrives from connected peer <pid> (set by
-- command_exec, pid from the transport). _sync_start_replied_pids[pid] = true
-- once we sent our one reply to <pid>. The level starts when at least one
-- peer is ready and every connected peer is.
--------------------------------------------------------------------------------

-- Frames (_mp_frame, one per present) with no level_loaded from a peer
-- before we re-send ours. ~3 s at 60 fps.
M.SYNC_START_RESEND_FRAMES = 180
-- Most re-sends per round (on top of the first send and replies).
M.SYNC_START_MAX_RESENDS = 5

-- Connected peers (sorted, without us) that have not confirmed this round.
local function sync_start_missing_peers()
  local missing = {}
  local ready = M._sync_start_ready_pids or {}
  local me = lockstep and lockstep.local_player_id
  for pid in pairs((lockstep and lockstep.connected_players) or {}) do
    if pid ~= me and pid ~= 0 and not ready[pid] then
      missing[#missing + 1] = pid
    end
  end
  table.sort(missing)
  return missing
end

-- Whether the peer watch reported <pid> silent (lockstep._peer_silent, no
-- packet for PEER_SILENCE_S). No transport drops a gone peer from
-- connected_players (lockstep.lua "Peer watch"), so this is how a peer
-- that left shows up during the synced start (TASK-031).
local function sync_start_peer_silent(pid)
  local silent = lockstep and lockstep._peer_silent
  return type(silent) == "table" and silent[pid] == true
end

-- Whether any peer (not us) is still connected (TASK-031 case 1). With no
-- connected_players table the answer is unknown: treated as yes (keep waiting).
local function sync_start_any_peer()
  local players = lockstep and lockstep.connected_players
  if type(players) ~= "table" then return true end
  local me = lockstep.local_player_id
  for pid in pairs(players) do
    if pid ~= me and pid ~= 0 then return true end
  end
  return false
end

local function sync_start_all_peers_ready()
  if next(M._sync_start_ready_pids or {}) == nil then return false end
  return #sync_start_missing_peers() == 0
end

local function send_level_loaded()
  lockstep.send_game_command("level_loaded", {
    tick = M.store.tick or 0,
    round_id = M._sync_start_round_id,
  }, true)
end

-- After our level_loaded went out: if a peer stays silent for
-- SYNC_START_RESEND_FRAMES, log it once and re-send, at most
-- SYNC_START_MAX_RESENDS times per round.
local function sync_start_maybe_resend(frame)
  if frame - (M._sync_start_last_send_frame or frame) < M.SYNC_START_RESEND_FRAMES then
    return
  end
  local missing = table.concat(sync_start_missing_peers(), ",")
  if M._sync_start_resends >= M.SYNC_START_MAX_RESENDS then
    if not M._sync_start_gave_up_logged then
      M._sync_start_gave_up_logged = true
      log("SYNC START: still no level_loaded from P[%s] after %d re-sends (round_id=%d); not re-sending again",
        missing, M._sync_start_resends, M._sync_start_round_id or 0)
    end
    return
  end
  if not M._sync_start_timeout_logged then
    M._sync_start_timeout_logged = true
    log("SYNC START: no level_loaded from P[%s] for %d frames (round_id=%d); re-sending up to %d times",
      missing, M.SYNC_START_RESEND_FRAMES, M._sync_start_round_id or 0, M.SYNC_START_MAX_RESENDS)
  end
  M._sync_start_resends = M._sync_start_resends + 1
  M._sync_start_last_send_frame = frame
  send_level_loaded()
  log("SYNC START: re-sent level_loaded (%d/%d, round_id=%d)",
    M._sync_start_resends, M.SYNC_START_MAX_RESENDS, M._sync_start_round_id or 0)
end

--------------------------------------------------------------------------------
-- State hash computation (for desync detection)
--------------------------------------------------------------------------------

-- Compute a hash of the current game state
-- Used to detect desyncs between players
function M.compute_state_hash()
  if not M.store then return 0 end

  local h = M.store.tick or 0

  -- Sort entity IDs for deterministic iteration
  local ids = {}
  for id, _ in pairs(M.store.entities or {}) do
    ids[#ids + 1] = id
  end
  table.sort(ids)

  -- Hash first 20 entities by position
  for i = 1, math.min(20, #ids) do
    local ent = M.store.entities[ids[i]]
    if ent and ent.pos then
      h = h + math.floor((ent.pos.x or 0) * 1000 + (ent.pos.y or 0)) * i
    end
  end

  -- Add resource state
  h = h + (M.store.player_gold or 0) * 31
  h = h + (M.store.lives or 0) * 37
  h = h + #ids * 41

  return h
end

--------------------------------------------------------------------------------
-- Command capture
--------------------------------------------------------------------------------

-- Queue a local command (called from hook points)
function M.queue_local_command(cmd)
  if not M.enabled then return end

  load_dependencies()

  cmd.net_tick = M.net_tick
  cmd.local_tick = M.store and M.store.tick or 0

  -- Route through lockstep if networked, otherwise local buffer
  if lockstep and lockstep.enabled then
    lockstep.queue_command(cmd)
  else
    table.insert(M.local_commands, cmd)
  end

  log("Queued command: type=%s tick=%s", tostring(cmd.type or 0), tostring(cmd.net_tick))
end

-- Queue a remote command (called from network receive)
function M.queue_remote_command(cmd)
  if not M.enabled then return end

  table.insert(M.remote_commands, cmd)
  log("Received remote command: type=%s tick=%s", tostring(cmd.type or 0), tostring(cmd.net_tick or 0))
end

-- Flush and return all local commands for the current net tick
function M.flush_local_commands()
  local cmds = M.local_commands
  M.local_commands = {}
  return cmds
end

--------------------------------------------------------------------------------
-- Game state detection
--------------------------------------------------------------------------------

-- Check if we're currently in gameplay (not menu/loading)
local function detect_game_state()
  -- Access the global 'main' and 'director' if available
  local ok, _ = pcall(function()
    if not main or not main.handler then
      M.in_game = false
      return
    end

    local director = main.handler
    local active_item = director.active_item

    if not active_item then
      M.in_game = false
      return
    end

    -- Check if active item is a game scene with simulation
    if active_item.simulation and active_item.simulation.store then
      -- Set references BEFORE calling on_enter_game (it needs M.store/M.simulation)
      M.game = active_item
      M.simulation = active_item.simulation
      M.store = active_item.simulation.store
      if not M.in_game then
        log("Entered gameplay")
        M.on_enter_game(active_item)
      end
      M.in_game = true
    else
      if M.in_game then
        log("Left gameplay")
        M.on_leave_game()
      end
      M.in_game = false
      M.game = nil
      M.simulation = nil
      M.store = nil
    end
  end)

  if not ok then
    M.in_game = false
  end
end

-- Called when entering gameplay
function M.on_enter_game(game)
  log("on_enter_game: level=%s", tostring(game.simulation.store.level_name))
  -- TASK-704: free the KR1, Frontiers and Origins room atlases together.
  pcall(function()
    local h = require("mod.content.xgame_heroes")
    local n = h.release_room_atlas()
    if n and n > 0 then log("room atlases released: %d", n) end
  end)
  -- TASK-647: the low 2 GB at the level's start ([MEM], world_cache).
  pcall(function()
    require("mod.coop.world_cache").level_line("start", string.format("%s:%s",
      tostring(rawget(_G, "KR_GAME") or "kr1"), tostring(game.simulation.store.level_idx)))
  end)

  -- Initialize notification dismiss/restore system for multiplayer.
  -- Notifications show normally (user can read them while waiting for players).
  -- When all players load in, we dismiss and play cinematic, then re-show.
  local mp_active = M.enabled or (lockstep and lockstep.enabled)
  if mp_active then
    pcall(function()
      local hero_spawn = require("mod.hooks.hero_spawn")
      hero_spawn.init_notifications()
    end)
  end

  -- Reset multiplayer state
  M.net_tick = 0
  M.local_commands = {}
  M.remote_commands = {}
  M.last_net_tick_ts = 0
  M._sync_start_off = false   -- TASK-031 M-4: a new level, a new round

  -- Initialize lockstep with game references
  load_dependencies()
  if lockstep then
    lockstep.init(M.store, M.simulation)
  end
  -- W16B: rebalance level start (after level init, heroes queued).
  pcall(function() require("mod.coop.rebal_wire").level_start(M.store, "enter") end)

  -- Inject deterministic random seed if multiplayer is enabled
  local mp_active = M.enabled or (lockstep and lockstep.enabled)
  if mp_active then
    local seed = M.get_shared_seed()
    math.randomseed(seed)
    log("Injected random seed: %s", tostring(seed))

    -- SYNCED START: pause the game immediately and wait for all players
    -- to confirm they've loaded. Both clients unpause at the same time
    -- so they start from identical state with identical RNG.
    -- Only enter sync start if a peer is actually connected (player_count > 1).
    -- Loading solo with lobby open should not freeze the game.
    if lockstep and lockstep.lobby_ready and lockstep.player_count > 1 and M.store then
      M._waiting_for_sync_start = true
      M._sync_start_local_ready = false
      M._sync_start_ready_pids = {}     -- [transport pid] = true, this round
      M._sync_start_replied_pids = {}   -- [transport pid] = true, reply sent
      M._sync_start_resends = 0
      M._sync_start_last_send_frame = nil
      M._sync_start_timeout_logged = false
      M._sync_start_gave_up_logged = false
      M._sync_start_since = nil        -- TASK-031 M-4: wall time of our first send
      M._sync_start_withhold = nil     -- test flag, read on the first waiting frame
      M._sync_start_notice = nil
      M._sync_start_host_quit = false  -- the host's quit_level came this round
      M._sync_start_host_left = false  -- client: the host left this round
      M._input_locked = true  -- Block game commands (build/wave) until sync start completes

      -- Pause immediately — prevent hero from spawning and game from running.
      -- Notifications won't fire (they need simulation to run), but the
      -- dismiss/restore system handles re-showing them after cinematic.
      M.store.paused = true

      -- Round ID prevents stale level_loaded from previous levels triggering early start
      M._sync_start_round_id = lockstep._sync_round_id

      -- Send level_loaded to peer after a short delay (let entities initialize)
      M._sync_start_send_frame = (rawget(_G, "_mp_frame") or 0) + 30  -- ~1 second
      log("SYNC START: waiting for all players to load (round_id=%d)",
        M._sync_start_round_id or 0)
    end
  end
end

-- Called when leaving gameplay
function M.on_leave_game()
  log("on_leave_game")
  -- TASK-647: and at its end (won, lost, quit, restart), before it unloads.
  pcall(function() require("mod.coop.world_cache").level_line("end") end)
  pcall(function() require("mod.coop.rebal_wire").level_end() end)   -- W16B
  M.net_tick = 0
  -- TASK-031 M-4: a called-off round, or a wait the level was left in
  -- (the host's quit_level), ends with the level; its line went with the
  -- level's window.
  if M._sync_start_off or M._waiting_for_sync_start then
    M._sync_start_off = false
    M._waiting_for_sync_start = false
    M._input_locked = false
    M._sync_start_ready_pids, M._sync_start_replied_pids = nil, nil
    M._sync_start_since = nil
  end
  M._sync_start_host_quit = false
  M._sync_start_host_left = false
  M._sync_start_label = nil
  M._sync_start_line_until = nil
end

-- Get a shared random seed (both players must use the same)
function M.get_shared_seed()
  load_dependencies()

  -- In networked mode, use lockstep's shared seed
  if lockstep and lockstep.enabled and lockstep.game_seed then
    return lockstep.game_seed
  end

  -- Fallback: use level index + mode as seed
  if M.store then
    local level_idx = M.store.level_idx or 1
    local level_mode = M.store.level_mode or 1
    return level_idx * 1000 + level_mode * 100 + 42
  end
  return 12345
end

--------------------------------------------------------------------------------
-- Lockstep logic
--------------------------------------------------------------------------------

-- Check if we're at a net tick boundary
local function at_net_tick_boundary()
  if not M.store then return false end
  local tick = M.store.tick or 0
  -- Use lockstep's interval as source of truth when available
  load_dependencies()
  local interval = (lockstep and lockstep.NET_TICK_INTERVAL) or M.NET_TICK_INTERVAL
  return (tick % interval) == 0
end

-- Advance the net tick (called at boundaries)
local function advance_net_tick()
  M.net_tick = M.net_tick + 1
  M.last_net_tick_ts = M.store and M.store.tick_ts or 0

  if M.net_tick % 30 == 0 then  -- Log every ~3 seconds
    local hash = M.compute_state_hash()
    log("Net tick %s, state hash: %s", tostring(M.net_tick), tostring(hash))
  end
end

-- Process commands for the current tick
local function process_tick_commands()
  -- In lockstep mode, we'd wait for remote commands here
  -- For now (local replay), just execute local commands immediately

  -- Log commands for replay
  for _, cmd in ipairs(M.local_commands) do
    table.insert(M.command_log, {
      tick = M.store.tick,
      net_tick = M.net_tick,
      cmd = cmd,
      player = M.local_player_id,
    })
  end

  -- Execute commands (Phase 2: will call into commands.lua)
  -- For now, let the game handle them naturally
end

-- True while pause_sync holds a co-op pause (TASK-014 contract:
-- pause_sync.is_mp_paused()). If the module or function is missing, or the
-- call errors, returns false so the force-unpause below behaves as before.
local function mp_pause_active()
  local pause_sync = package.loaded["mod.hooks.pause_sync"]
  if type(pause_sync) ~= "table" or type(pause_sync.is_mp_paused) ~= "function" then
    return false
  end
  local ok, paused = pcall(pause_sync.is_mp_paused)
  return ok and paused == true
end

-- Net tick boundary handling for the sim tick that just ran (store.tick).
-- Called once after each tick the frame runs, so a boundary is never stepped
-- past when two ticks run in one frame.
local function after_sim_tick()
  if not at_net_tick_boundary() then return end
  local tick = M.store.tick
  -- In networked mode, lockstep handles synchronization
  if lockstep and lockstep.is_lockstep_active and lockstep.is_lockstep_active() then
    local can_advance = lockstep.on_net_tick_boundary(tick)
    if can_advance then
      M.net_tick = lockstep.current_net_tick
    end
    -- If !can_advance, lockstep set game_paused=true.
    -- Next frame, is_waiting() returns true and we skip love.update.
  elseif not (lockstep and lockstep.enabled) then
    -- Local-only mode (no multiplayer)
    advance_net_tick()
    process_tick_commands()
  end
  -- else: lockstep.enabled but not lockstep_active (e.g. on map screen) — skip sync
end

local function now_s()
  if love and love.timer and love.timer.getTime then return love.timer.getTime() end
  return os.clock()
end

-- CLIENT: Clear damage_queue before each step so health system has no local damage to process.
-- All damage comes from host combat events (dmg/die). This prevents client projectiles
-- from double-applying damage and ensures correct combat ordering.
local function clear_client_damage_queue()
  if lockstep and not lockstep.is_host and lockstep.lobby_ready then
    if M.store and M.store.damage_queue then
      M.store.damage_queue = {}
    end
  end
end

-- True when main_hook can run the fixed-rate steps itself (TASK-250). If not
-- (a piece missing), the game keeps its own one step per frame.
local function step_mode_ready()
  if not lockstep then return false end
  if type(M.simulation) ~= "table" or type(M.simulation.do_tick) ~= "function" then
    return false
  end
  local pause_sync = package.loaded["mod.hooks.pause_sync"]
  return type(pause_sync) == "table" and type(pause_sync._state) == "string"
end

-- Why main_hook runs no further step this frame (a short reason), or nil
-- when the next step may run. Checked before every step. `store` is the
-- store the frame started with.
local function step_refusal(store)
  -- quit_level / start_battle ran at a boundary in an earlier step: the
  -- level is being left (the same gate as lockstep.lua catchup_refusal).
  if rawget(_G, "_mp_reset_hooks_pending") then return "level ending" end
  if M.store ~= store or not M.in_game then return "level left" end
  if M._waiting_for_sync_start then return "sync start" end
  -- Paused by pause_sync, the game (defeat, systems.lua:172) or anything else.
  if store.paused then return "paused" end
  -- pause_sync (option B): idle, or pending while still before tick T, so
  -- the steps can reach T but never pass it.
  local pause_sync = package.loaded["mod.hooks.pause_sync"]
  if type(pause_sync) ~= "table" then return "no pause_sync" end
  local state = pause_sync._state
  if state == "pending" then
    local pause_tick = pause_sync._pause_tick
    if type(pause_tick) ~= "number" or (store.tick or 0) >= pause_tick then
      return "pause pending at T"
    end
  elseif state ~= "idle" then
    return "pause " .. tostring(state)
  end
  return nil
end

-- lockstep.step_rate(frame_dt, over_budget): 1 on the host; on the client
-- the whole rate (TASK-250, TASK-254): 0 in the start hold, RATE_MIN (0.8)
-- up to 2 for pacing and catch-up. over_budget (S250-2): the last frame hit
-- the step budget or a cap. Absent, erroring or outside 0 / [RATE_MIN, 2]
-- means 1 (S254-1), and so does a zero rate held past ZERO_RATE_MAX_S.
local function zero_rate_allowed()
  if M._zero_rate_capped then return false end
  local t = now_s()
  M._zero_rate_since = M._zero_rate_since or t
  if t - M._zero_rate_since <= M.ZERO_RATE_MAX_S then return true end
  M._zero_rate_capped = true
  log("STEPS zero step rate for over %.1f s: stepping at 1 until the level is left",
    M.ZERO_RATE_MAX_S)
  return false
end

local function frame_step_rate(frame_dt, over_budget)
  if type(lockstep.step_rate) ~= "function" then return 1 end
  local ok, res = pcall(lockstep.step_rate, frame_dt, over_budget)
  if not ok then
    if not M._step_rate_error_logged then
      M._step_rate_error_logged = true
      log_error("lockstep.step_rate failed (logged once): %s", tostring(res))
    end
    return 1
  end
  res = tonumber(res)
  if res == 0 then return zero_rate_allowed() and 0 or 1 end
  M._zero_rate_since = nil
  local lo = tonumber(lockstep.RATE_MIN) or 1
  if lo ~= lo or lo > 1 then lo = 1 end
  lo = math.max(lo, M.STEP_RATE_FLOOR)
  if res == nil or res ~= res or res < lo or res > 2 then return 1 end
  return res
end

-- STEPS lines (TASK-250). Only stepping frames count (in a level, store not
-- paused); the rate is steps over their summed (clamped) dt. One window line
-- per STEPS_LOG_S of stepping time: frames, steps, steps-per-frame histogram
-- (0 / 1 / 2 / 3-6 / 7+), max, budget cuts, cap hits, step ms. One level
-- total line when the level is left (flush_steps_stats).
local function log_steps_window(st, final)
  log("STEPS%s %d frames, %d steps in %.1f s stepping (%.1f/s, wall %.1f s);"
    .. " per frame 0:%d 1:%d 2:%d 3-6:%d 7+:%d; max %d; budget cuts %d; capped %d;"
    .. " step ms mean %.2f max %.2f",
    final and " (last)" or "", st.frames, st.steps, st.dt_sum,
    st.dt_sum > 0 and st.steps / st.dt_sum or 0, now_s() - st.at,
    st.hist[1], st.hist[2], st.hist[3], st.hist[4], st.hist[5], st.max, st.cuts, st.caps,
    st.steps > 0 and st.s_sum / st.steps * 1000 or 0, st.s_max * 1000)
end

local function note_frame_steps(n, frame_dt, cut, capped, step_s_sum, step_s_max)
  local st = M._steps_stats
  if not st then
    st = { at = now_s(), frames = 0, steps = 0, dt_sum = 0, hist = { 0, 0, 0, 0, 0 },
      max = 0, cuts = 0, caps = 0, s_sum = 0, s_max = 0 }
    M._steps_stats = st
  end
  local lv = M._steps_level
  if not lv then
    lv = { frames = 0, steps = 0, dt_sum = 0, cuts = 0, caps = 0 }
    M._steps_level = lv
  end
  st.frames, st.steps, st.dt_sum = st.frames + 1, st.steps + n, st.dt_sum + frame_dt
  lv.frames, lv.steps, lv.dt_sum = lv.frames + 1, lv.steps + n, lv.dt_sum + frame_dt
  local bin = n >= 7 and 5 or n >= 3 and 4 or n + 1
  st.hist[bin] = st.hist[bin] + 1
  if n > st.max then st.max = n end
  if cut then st.cuts, lv.cuts = st.cuts + 1, lv.cuts + 1 end
  if capped then st.caps, lv.caps = st.caps + 1, lv.caps + 1 end
  st.s_sum = st.s_sum + step_s_sum
  if step_s_max > st.s_max then st.s_max = step_s_max end
  if st.dt_sum < M.STEPS_LOG_S then return end
  log_steps_window(st, false)
  M._steps_stats = nil
end

-- Leaving the level (or its sync start, or the autotest hold): the open
-- window as a last line, then the level total. Nothing when nothing stepped.
local function flush_steps_stats()
  local st, lv = M._steps_stats, M._steps_level
  M._steps_stats, M._steps_level = nil, nil
  M._zero_rate_since, M._zero_rate_capped = nil, nil
  M._steps_over = false
  local kept, dropped = M._debt_kept, M._debt_dropped
  M._host_debt, M._debt_kept, M._debt_dropped = 0, 0, 0
  if st and st.frames > 0 then log_steps_window(st, true) end
  if lv and lv.frames > 0 then
    log("STEPS level total: %d steps in %.1f s stepping (%.1f/s), %d frames,"
      .. " %d capped by the budget, %d by a cap; host debt %.2f s kept, %.2f s over its cap",
      lv.steps, lv.dt_sum, lv.dt_sum > 0 and lv.steps / lv.dt_sum or 0, lv.frames,
      lv.cuts, lv.caps, kept, dropped)
  end
end

-- One frame of fixed-rate steps (TASK-250). Each step goes through the
-- (host_authority-wrapped) simulation:do_tick() and its own boundary check.
-- Not in a pcall: a half-run step must reach the crash handler, not be
-- swallowed. store.to is set so the game's own simulation:update (which
-- adds dt to store.to and steps only past TICK_LENGTH, all/simulation.lua
-- :79-94) never steps this frame; it still advances store.ts.
local function run_frame_steps(dt)
  local store = M.store
  local tl = tonumber(store.tick_length)
  if tl == nil or tl ~= tl or tl <= 0 then tl = 1 / 60 end
  local frame_dt = tonumber(dt) or 0
  if frame_dt ~= frame_dt then frame_dt = 0 end
  local dt_capped = frame_dt > M.MAX_FRAME_DT
  local lost = math.max(frame_dt - M.MAX_FRAME_DT, 0)   -- s lost to the clamp
  if lost == math.huge then lost = M.HOST_DEBT_MAX_S end
  frame_dt = math.min(math.max(frame_dt, 0), M.MAX_FRAME_DT)
  local stepping = not store.paused
  if not stepping then
    M._step_acc = 0
    M._host_debt = 0
  else
    local over_budget = M._steps_over == true or dt_capped
    local acc = M._step_acc + frame_dt * frame_step_rate(frame_dt, over_budget)
    if M.force_extra_tick == true then acc = acc + tl end
    local acc_max = M.MAX_STEPS_PER_FRAME * tl
    M._step_acc = math.min(acc, acc_max)
    if lockstep.is_host == true then
      local want = M._host_debt + lost
      local debt = math.min(want, M.HOST_DEBT_MAX_S)
      M._debt_kept = M._debt_kept + (debt - M._host_debt)
      M._debt_dropped = M._debt_dropped + (want - debt)
      local pay = math.min(debt, acc_max - M._step_acc)
      if pay > 0 then M._step_acc, debt = M._step_acc + pay, debt - pay end
      M._host_debt = debt
    end
  end
  store.to = -(tonumber(dt) or 0)
  local fs = M.frame_split    -- TASK-655: autotest FRAME SPLIT, nil otherwise
  local t0, n, cut, s_sum, s_max = now_s(), 0, false, 0, 0
  while M._step_acc >= tl - M.STEP_SNAP_S and n < M.MAX_STEPS_PER_FRAME do
    if step_refusal(store) then break end
    if n > 0 then
      if now_s() - t0 >= M.STEP_BUDGET_S then
        cut = true
        break
      end
      if type(M.before_extra_tick) == "function" then
        local ok, err = pcall(M.before_extra_tick, store)
        if not ok and not M._before_extra_tick_error_logged then
          M._before_extra_tick_error_logged = true
          log_error("before_extra_tick failed (logged once): %s", tostring(err))
        end
      end
    end
    clear_client_damage_queue()
    local s0 = now_s()
    M.simulation:do_tick()
    local s = now_s() - s0
    s_sum = s_sum + s
    if s > s_max then s_max = s end
    M._step_acc = M._step_acc - tl
    n = n + 1
    if n > 1 then M.extra_ticks_run = M.extra_ticks_run + 1 end
    local b0 = fs and now_s()
    after_sim_tick()
    if fs then fs.cur.net = fs.cur.net + (now_s() - b0) end
  end
  if fs then fs.cur.sim = fs.cur.sim + s_sum end
  local capped = dt_capped
      or (n >= M.MAX_STEPS_PER_FRAME and M._step_acc >= tl - M.STEP_SNAP_S)
  -- S250-2: also over when the steps took more than STEP_SHARE_MAX of the
  -- frame's dt, so a catch-up rate can't settle into a cycle at the budget.
  M._steps_over = cut or capped or s_sum > M.STEP_SHARE_MAX * frame_dt
  if stepping then note_frame_steps(n, frame_dt, cut, capped, s_sum, s_max) end
end

--------------------------------------------------------------------------------
-- Sync start timeout (TASK-031 M-4, docs/design/sync-start-timeout.md)
--
-- Counted in wall-clock seconds from this side's first level_loaded send.
-- Host: at SYNC_START_TIMEOUT_S it calls the round off. game_hooks.quit_now
-- (a forced exit, no vote; TASK-327c) sends quit_level to every peer and leaves
-- for the map; each client's quit_level handler tells us (M.on_quit_level)
-- and leaves too. Client: it never starts alone; with no word from the host
-- by SYNC_START_CLIENT_TIMEOUT_S it leaves for the map by itself, sending
-- nothing. From SYNC_START_SHOW_S a KUI line on game_gui's window says who
-- we wait for. A called-off level stays paused (_sync_start_off) until it is
-- left; a late level_loaded finds no ready table and command_exec refuses
-- it, and the next level arms a new round. One line on the map says why.
-- Not built: the 3+ player partial start (it needs a host packet that
-- releases the ready clients); with 3+ the host calls the round off for all.
--------------------------------------------------------------------------------

M.SYNC_START_TIMEOUT_S = 30
M.SYNC_START_CLIENT_TIMEOUT_S = 45
M.SYNC_START_SHOW_S = 10
local SYNC_HOST_PID = 1                      -- lockstep.lua HOST_PID
-- The wait line, in game_gui window units (ref height 768): centred, its
-- bottom edge WAIT_LINE_BOTTOM above the window's bottom. Font and colours
-- as ui/loading_label.lua (the game's end-of-level labels).
local WAIT_LINE_W, WAIT_LINE_H = 700, 40
local WAIT_LINE_BOTTOM = 110
local WAIT_LINE_FONT, WAIT_LINE_FONT_SIZE = "h", 26
local WAIT_LINE_COLOR = { 252, 219, 139, 255 }
local WAIT_LINE_SHADOW = 2

local function get_game_gui()
  return package.loaded["all-desktop.game_gui"] or package.loaded["game_gui"]
end

-- The game's own love.update; timed into the FRAME SPLIT line when the
-- autotest has it on (TASK-655), else just the call.
local function run_original_update(dt)
  local fs = M.frame_split
  if not fs then return M._original_love_update(dt) end
  local t0 = now_s()
  M._original_love_update(dt)
  fs.cur.update = fs.cur.update + (now_s() - t0)
end

-- A frame with the level held paused: no steps, the game's own update only.
local function hold_level_paused(dt)
  M.store.paused = true
  M._step_acc = 0
  flush_steps_stats()
  run_original_update(dt)
end

-- Seconds since our first level_loaded went out this round; nil before it.
local function sync_start_waited()
  local since = M._sync_start_since
  if type(since) ~= "number" then return nil end
  local t = now_s() - since
  if t ~= t or t < 0 then return 0 end
  return t
end

-- Test flag (autotest --mp-withhold-loaded host|client): this side stays
-- silent for the whole synced start, as a hung game would. It sends no
-- level_loaded and no reply, never starts and never times out.
local function sync_start_withheld()
  local runner = package.loaded["mod.autotest.runner"]
  local cfg = type(runner) == "table" and runner.cfg or nil
  local side = type(cfg) == "table" and cfg.withhold_loaded or nil
  if side ~= "host" and side ~= "client" then return false end
  return (side == "host") == (lockstep.is_host == true)
end

-- {2, 4} -> "P2, P4"
local function pid_names(pids)
  local parts = {}
  for i, pid in ipairs(pids) do parts[i] = "P" .. tostring(pid) end
  return table.concat(parts, ", ")
end

local function remove_wait_line()
  local lbl = M._sync_start_label
  M._sync_start_label = nil
  if type(lbl) == "table" and lbl.parent ~= nil then
    pcall(lbl.remove_from_parent, lbl)
  end
end

-- A GGLabel child of the level's KUI window; the window draws it.
local function build_wait_line(window)
  local GGLabel = rawget(_G, "GGLabel")
  local V = package.loaded["klua.vector"]
  if not GGLabel or not V then return nil end
  local size = window.size
  local sw, sh = size and size.x, size and size.y
  if type(sw) ~= "number" or type(sh) ~= "number" or sw <= 0 or sh <= 0 then return nil end
  local lbl = GGLabel:new(V.v(WAIT_LINE_W, WAIT_LINE_H))
  lbl.id = "mp_sync_start_wait_line"
  lbl.font_name = WAIT_LINE_FONT
  lbl.font_size = WAIT_LINE_FONT_SIZE
  lbl.fit_lines = 1
  lbl.text_align = "center"
  lbl.vertical_align = "middle"
  lbl.text_shadow = true
  lbl.text_shadow_offset = V.v(WAIT_LINE_SHADOW, WAIT_LINE_SHADOW)
  lbl.colors.text = { unpack(WAIT_LINE_COLOR) }
  lbl.colors.text_shadow = { 0, 0, 0, 255 }
  lbl.colors.background = { 0, 0, 0, 0 }
  local scale = window.scale and window.scale.x
  if type(scale) == "number" and scale > 0 and scale < math.huge then
    lbl._font_scale = scale
  end
  lbl.anchor = V.v(WAIT_LINE_W / 2, WAIT_LINE_H)
  lbl.pos = V.v(sw / 2, sh - WAIT_LINE_BOTTOM)
  lbl.propagate_on_click = true
  lbl.propagate_on_down = true
  lbl.propagate_on_up = true
  window:add_child(lbl)
  return lbl
end

-- Shows text as the wait line (made once per level window).
local function set_wait_line(text)
  local ok, err = pcall(function()
    local gg = get_game_gui()
    local window = type(gg) == "table" and gg.window or nil
    if type(window) ~= "table" then return end
    local lbl = M._sync_start_label
    if type(lbl) ~= "table" or lbl.parent ~= window then
      remove_wait_line()
      lbl = build_wait_line(window)
      if not lbl then
        if not M._sync_start_label_failed then
          M._sync_start_label_failed = true
          log_error("SYNC START: no wait line (KUI classes or window size missing)")
        end
        return
      end
      M._sync_start_label = lbl
    end
    if lbl.text ~= text then lbl.text = text end
  end)
  if not ok and not M._sync_start_label_failed then
    M._sync_start_label_failed = true
    log_error("SYNC START: wait line failed (logged once): %s", tostring(err))
  end
end

-- Ends this round's wait without a start. The level stays paused and input
-- locked (_sync_start_off) until on_leave_game; `notice` shows on the map.
local function end_sync_start_wait(notice)
  M._waiting_for_sync_start = false
  M._sync_start_off = true
  M._sync_start_ready_pids, M._sync_start_replied_pids = nil, nil
  M._sync_start_since = nil
  M._sync_start_notice = notice
  remove_wait_line()
end

-- Host (tell_peers): game_hooks.quit_now, which sends quit_level to every
-- peer and leaves without a quit vote (TASK-327c). Client: what the quit_level handler
-- does (command_exec), on this machine only.
local function leave_level_for_map(tell_peers)
  local gg = get_game_gui()
  if type(gg) ~= "table" or type(gg.go_to_map) ~= "function" then
    log_error("SYNC START: no game_gui to leave the level with")
    return
  end
  rawset(_G, "_mp_reset_hooks_pending", true)
  local ok, err
  if tell_peers then
    -- A forced exit, never a quit vote (TASK-327c, design V1).
    local gh = package.loaded["mod.hooks.game_hooks"]
    if type(gh) ~= "table" or type(gh.quit_now) ~= "function" then
      log_error("SYNC START: no game_hooks.quit_now; the peers are not told")
      ok, err = pcall(gg.go_to_map, gg)
    else
      local ok_q, left, told, err_q = pcall(gh.quit_now, gg, "sync start timeout")
      if ok_q then ok, err = left, err_q else ok, err = false, left end
      if ok_q and not told then log_error("SYNC START: the peers are not told") end
    end
  else
    local pause_sync = package.loaded["mod.hooks.pause_sync"]
    if type(pause_sync) == "table" and type(pause_sync.reset) == "function" then
      pcall(pause_sync.reset)
    end
    rawset(_G, "_mp_quit_executing", true)
    ok, err = pcall(gg._mp_original_go_to_map or gg.go_to_map, gg)
    rawset(_G, "_mp_quit_executing", false)
  end
  if not ok then log_error("SYNC START: leaving for the map failed: %s", tostring(err)) end
end

-- TASK-426 (fuse.md 4c H6, 4b load failure). Host: peer pid refused the
-- start of round f.round_id (command_exec checked the packet: f.round_id,
-- f.why, f.level such as "Frontiers 3"). Kept until the wait for that round
-- runs (it may come while this side is still loading); a round older than
-- the one now under way is ignored with a debug line (a peer can send any
-- number of them, and info lines go to the peer: S426-1).
function M.on_start_refused(pid, f)
  if not (lockstep and lockstep.is_host) then return false end
  local cur = lockstep._sync_round_id or 0
  if f.round_id ~= cur and f.round_id ~= cur + 1 then
    pcall(_logger.debug, "SYNC START: P%d refusal for round %d ignored (round_id=%d)", pid,
      f.round_id, cur)
    return false
  end
  M._start_refused = { pid = pid, round_id = f.round_id, why = f.why, level = f.level }
  return true
end

-- Host, each waiting frame: a kept refusal for this round calls it off, as
-- the peer-gone case does. True when the round was called off.
local function sync_start_take_refusal()
  local r = M._start_refused
  if type(r) ~= "table" then return false end
  local round = M._sync_start_round_id or 0
  if r.round_id ~= round then
    if r.round_id < round then
      M._start_refused = nil
      log("SYNC START: P%d refusal for round %d ignored (round_id=%d)", r.pid, r.round_id,
        round)
    end
    return false
  end
  M._start_refused = nil
  log_error("SYNC START: P%d refused round %d (%s); calling off", r.pid, r.round_id, r.why)
  end_sync_start_wait(string.format("%s couldn't load on %s. Back to the map.", r.level,
    pid_names({ r.pid })))
  leave_level_for_map(true)
  return true
end

-- Each waiting frame after our first send, with a peer still connected and
-- not ready: the wait line, then the timeout. True when the round was called
-- off this frame.
local function sync_start_check_timeout()
  local waited = sync_start_waited()
  if not waited then return false end
  local round = M._sync_start_round_id or 0
  if lockstep.is_host then
    local missing = sync_start_missing_peers()
    -- TASK-031: a missing peer the peer watch reported silent has left; it
    -- will never load, so the round is called off now (as at the timeout,
    -- design rule 3), with a reason that says so.
    local gone = {}
    for _, pid in ipairs(missing) do
      if sync_start_peer_silent(pid) then gone[#gone + 1] = pid end
    end
    if #gone > 0 then
      log("SYNC START: P[%s] left (peer watch: silent) (round_id=%d); calling off",
        table.concat(gone, ","), round)
      end_sync_start_wait(string.format("%s left. Back to the map.", pid_names(gone)))
      leave_level_for_map(true)
      return true
    end
    if waited >= M.SYNC_START_SHOW_S then
      set_wait_line(string.format("Waiting for %s to load... %d", pid_names(missing),
        math.max(0, math.ceil(M.SYNC_START_TIMEOUT_S - waited))))
    end
    if waited < M.SYNC_START_TIMEOUT_S then return false end
    log("SYNC START: timed out after %d s, no level_loaded from P[%s] (round_id=%d); calling off",
      M.SYNC_START_TIMEOUT_S, table.concat(missing, ","), round)
    local everyone = (tonumber(lockstep.player_count) or 2) > 2 and "all" or "both"
    end_sync_start_wait(string.format("%s didn't finish loading. Back to the map."
      .. " Start the level again when you're %s ready.", pid_names(missing), everyone))
    leave_level_for_map(true)
    return true
  end
  if waited >= M.SYNC_START_SHOW_S then set_wait_line("Waiting for the host...") end
  if waited < M.SYNC_START_CLIENT_TIMEOUT_S then return false end
  log("SYNC START: no host after %d s (round_id=%d); back to the map",
    M.SYNC_START_CLIENT_TIMEOUT_S, round)
  end_sync_start_wait("No word from the host. Back to the map.")
  leave_level_for_map(false)
  return true
end

-- The reason line, once the map (or any screen but a level) has settled:
-- the status box is hidden while screens change.
local function show_sync_start_notice()
  local text = M._sync_start_notice
  if not text then return end
  local d = package.loaded["director"]
  if type(d) ~= "table" or d.next_item_name or d.queued_item or d.queue_unload_item then
    return
  end
  local ai = d.active_item
  if type(ai) ~= "table" or ai.item_name == "game" or ai.item_name == "comics" then return end
  M._sync_start_notice = nil
  rawset(_G, "_mp_last_ping", text)
  rawset(_G, "_mp_last_ping_frame", rawget(_G, "_mp_frame") or 0)
end

-- command_exec's quit_level handler, before it leaves the level. On a
-- client still waiting in the synced start, the host's quit_level is the
-- host calling the round off. The round can no longer start (ready tables
-- dropped), but the wait itself ends only when the level is left
-- (on_leave_game, S031M4-1): if the handler's leave fails, the 45 s
-- fallback still runs.
function M.on_quit_level(from_pid)
  if not M._waiting_for_sync_start or not lockstep or lockstep.is_host then return end
  if from_pid ~= SYNC_HOST_PID or M._sync_start_host_quit then return end
  M._sync_start_host_quit = true
  log("SYNC START: host called off round %d", M._sync_start_round_id or 0)
  M._sync_start_ready_pids, M._sync_start_replied_pids = nil, nil
  -- One neutral line: a timeout call-off and a pause-menu quit arrive as the
  -- same quit_level (WARDEN-169 note b).
  M._sync_start_notice = "The host called off the start. Back to the map."
end

-- Client: whether the host is gone. The peer watch's own reaction to a
-- silent host (lockstep on_host_left) disconnects, which empties
-- connected_players. With no table the answer is unknown: no.
local function sync_start_host_gone()
  local players = lockstep.connected_players
  if type(players) ~= "table" then return false end
  return players[SYNC_HOST_PID] ~= true or sync_start_peer_silent(SYNC_HOST_PID)
end

-- Client, the host left during the wait (TASK-031). The client never starts
-- alone (design rule 4: the host is the only source of enemies), so the
-- round is dropped and the level left for the map, unless the director is
-- already on its way (lockstep's host_left_to_map ran this frame). As with
-- a call-off, the wait ends in on_leave_game (S031M4-1): if the leave fails,
-- the 45 s fallback still runs. Once per round.
local function sync_start_host_left()
  if M._sync_start_host_left then return end
  M._sync_start_host_left = true
  M._sync_start_host_quit = true   -- no case 1 release from here on
  M._sync_start_ready_pids, M._sync_start_replied_pids = nil, nil
  M._sync_start_notice = "Host left the game. Back to the map."
  log("SYNC START: the host left (round_id=%d); back to the map",
    M._sync_start_round_id or 0)
  local d = package.loaded["director"]
  if type(d) == "table" and (d.next_item_name or d.queued_item or d.queue_unload_item) then
    return
  end
  leave_level_for_map(false)
end

-- Host, played on alone after case 1's release: the line stays this long.
M.SYNC_START_ALONE_LINE_S = 5

local function expire_alone_line()
  local until_s = M._sync_start_line_until
  if until_s == nil or now_s() < until_s then return end
  M._sync_start_line_until = nil
  remove_wait_line()
end

--------------------------------------------------------------------------------
-- Hooked update function
--------------------------------------------------------------------------------

local function update_frame(dt)
  -- Detect if we entered/left gameplay
  detect_game_state()

  -- Update network layer if enabled
  load_dependencies()

  -- Update lobby UI (handles auto-join from Steam "Join Game")
  pcall(function()
    local lobby = require("mod.ui.lobby")
    if lobby and lobby.update then
      lobby.update(dt)
    end
  end)

  -- The hop's Onward screen rechecks (TASK-297); onward_update logs its own
  -- errors and does nothing while the screen is closed.
  local hop = package.loaded["mod.coop.hop"]
  if hop and hop._onward then pcall(hop.onward_update) end

  -- The world map on the map screen (TASK-647); its update never throws.
  local wm_ok, world_map = pcall(require, "mod.coop.world_map")
  if wm_ok and type(world_map) == "table" then world_map.update(dt) end
  -- TASK-659 S2: the clouds of a move between games (prepare, update, the
  -- covered move's in), only with --mp-world-map.
  if wm_ok and type(world_map) == "table" and type(world_map.enabled) == "function"
      and world_map.enabled() == true then
    local mv_ok, world_move = pcall(require, "mod.coop.world_move")
    if mv_ok and type(world_move) == "table" then pcall(world_move.map_frame, dt) end
  end

  if lockstep then
    local fs = M.frame_split
    local n0 = fs and now_s()
    local ok, err = pcall(lockstep.update)
    if fs then fs.cur.net = fs.cur.net + (now_s() - n0) end
    if M.world_move then pcall(M.world_move.net_call) end
    if not ok then
      log("[MAIN_HOOK] lockstep.update error: " .. tostring(err))
    end
  end

  -- If multiplayer not enabled or not in game, just run original
  -- Check both main_hook.enabled AND lockstep.enabled (Steam P2P sets lockstep directly)
  local mp_active = M.enabled or (lockstep and lockstep.enabled)

  -- Diagnostic: log why we might skip tick sync (every ~5 seconds)
  M._tick_diag_counter = (M._tick_diag_counter or 0) + 1
  if mp_active and M._tick_diag_counter % 150 == 1 then
    log("[TICK DIAG] in_game=%s mp_active=%s store=%s lockstep_active=%s game_paused=%s",
      tostring(M.in_game),
      tostring(mp_active),
      tostring(M.store ~= nil),
      tostring(lockstep and lockstep.is_lockstep_active and lockstep.is_lockstep_active()),
      tostring(lockstep and lockstep.game_paused))
  end

  show_sync_start_notice()
  expire_alone_line()
  -- TASK-387c (fuse.md 4c): heroes sent ahead, and the 4 s hero line.
  pcall(function() require("mod.coop.hero_picks").frame() end)

  -- TASK-031 M-4: the round was called off; held paused until the level is left.
  if M._sync_start_off and M.store then
    hold_level_paused(dt)
    return
  end

  -- SYNCED START: handle level load synchronization
  if M._waiting_for_sync_start and lockstep and M.store then
    local frame = rawget(_G, "_mp_frame") or 0

    -- Test flag: this side stays silent (sync_start_withheld).
    if M._sync_start_withhold == nil then
      M._sync_start_withhold = sync_start_withheld()
      if M._sync_start_withhold then
        log("SYNC START: test flag withhold_loaded: this side sends no level_loaded"
          .. " (round_id=%d)", M._sync_start_round_id or 0)
      end
    end
    if M._sync_start_withhold then
      hold_level_paused(dt)
      return
    end

    -- TASK-426 (fuse.md 4c H6): a peer refused this round's start.
    if lockstep.is_host and sync_start_take_refusal() then
      hold_level_paused(dt)
      return
    end

    -- Send level_loaded after delay (let entities initialize)
    if not M._sync_start_local_ready and frame >= (M._sync_start_send_frame or 0) then
      M._sync_start_local_ready = true
      M._sync_start_last_send_frame = frame
      M._sync_start_since = now_s()
      send_level_loaded()
      log("SYNC START: sent level_loaded (tick=%d, round_id=%d)",
        M.store.tick or 0, M._sync_start_round_id or 0)
    end

    local all_ready = M._sync_start_local_ready and sync_start_all_peers_ready()
    local alone = false
    if M._sync_start_local_ready and not all_ready then
      if not lockstep.is_host and sync_start_host_gone() then
        -- TASK-031: the host left; never start without it.
        sync_start_host_left()
        if sync_start_check_timeout() then
          hold_level_paused(dt)
          return
        end
      -- TASK-031 case 1: every peer left before it confirmed; nobody is
      -- left to wait for, so the wait ends here instead of for good.
      -- Not after the host called the round off (its leave failed): the
      -- 45 s fallback below takes this side to the map instead.
      elseif not sync_start_any_peer() and not M._sync_start_host_quit then
        log("SYNC START: no peer connected any more (round_id=%d); releasing the wait,"
          .. " playing on alone", M._sync_start_round_id or 0)
        all_ready = true
        alone = true
      else
        sync_start_maybe_resend(frame)
        if sync_start_check_timeout() then
          hold_level_paused(dt)
          return
        end
      end
    end

    -- All players loaded — transition to cinematic
    if all_ready then
      remove_wait_line()
      M._sync_start_since = nil
      M._waiting_for_sync_start = false
      M._input_locked = false  -- Unlock game commands
      -- Reseed so both clients have identical RNG
      local seed = M.get_shared_seed()
      math.randomseed(seed)
      -- Dismiss any open notification for cinematic, hide loading screen
      pcall(function()
        local hero_spawn = require("mod.hooks.hero_spawn")
        hero_spawn.hide_loading_screen()
        hero_spawn.dismiss_notification_for_cinematic()
      end)
      -- Unpause for cinematic
      M.store.paused = false
      -- W16B: rebalance banner (HUD is built by now; not at on_enter_game).
      pcall(function() require("mod.coop.rebal_wire").banner(M.store, lockstep.is_host) end)
      log("SYNC START: all players ready — starting cinematic! seed=%d", seed)
      rawset(_G, "_mp_last_ping", "ALL PLAYERS LOADED — GO!")
      rawset(_G, "_mp_last_ping_frame", frame)
      if alone then
        -- The status box is hidden in a level; the KUI wait line says it.
        set_wait_line("The other player left. You play on alone.")
        M._sync_start_line_until = now_s() + M.SYNC_START_ALONE_LINE_S
      end
    else
      -- Still waiting — keep simulation paused, but run love.update for network I/O
      M.store.paused = true
      M._step_acc = 0
      flush_steps_stats()
      run_original_update(dt)
      return
    end
  end

  if not mp_active or not M.in_game then
    M._step_acc = 0
    flush_steps_stats()
    run_original_update(dt)
    return
  end

  if M.hold_sim and M.store then
    M.store.paused = true
    M._step_acc = 0
    flush_steps_stats()
    run_original_update(dt)
    return
  end

  -- No freeze — both clients run freely. Commands are routed through tick
  -- boundaries (TICK_SYNCED_COMMANDS) so they execute at the same net tick.

  -- Force-unpause if something other than lockstep paused the game (notifications, etc.)
  -- In multiplayer, ONLY lockstep controls pause state to prevent desync.
  -- A synced co-op pause (pause_sync) is allowed to hold.
  if M.store.paused and lockstep and not lockstep.game_paused
      and not mp_pause_active() then
    M.store.paused = false
  end

  -- Disable game speed toggle in multiplayer — force 1x speed.
  -- The z/shift+z debug keys set game.DBG_TIME_MULT which causes desync.
  pcall(function()
    local game_obj = M.game_gui and M.game_gui.game
    if game_obj and game_obj.DBG_TIME_MULT and game_obj.DBG_TIME_MULT ~= 1 then
      game_obj.DBG_TIME_MULT = 1
    end
  end)

  -- Pre-update hook: capture state before tick
  local pre_tick = M.store.tick

  -- NOTE: Do NOT reseed math.random here. Reseeding kills coroutines
  -- that were yielded from the previous frame. Randomness is handled
  -- by host-authority spawning (host sends entity data with correct
  -- random outcomes already baked in).

  -- Fixed-rate steps (TASK-250) before the game's update, the way the old
  -- order ran the tick before game_gui:update. Without every piece, the game
  -- keeps its own one step per frame.
  if step_mode_ready() then
    run_frame_steps(dt)
  else
    if not M._step_mode_off_logged then
      M._step_mode_off_logged = true
      log_error("fixed step rate off (logged once): lockstep, do_tick or pause_sync missing")
    end
    M._step_acc = 0
    clear_client_damage_queue()
  end
  local mid_tick = M.store.tick

  -- Call original update: GUI, store.ts, animations; the sim step only when
  -- main_hook didn't take it over (store.to)
  run_original_update(dt)

  -- Post-update hook: check if tick advanced
  local post_tick = M.store.tick

  -- Additional tick diagnostics when we DO reach this point
  if M._tick_diag_counter % 150 == 1 then
    log("[TICK SYNC] pre=%s post=%s paused=%s boundary=%s",
      tostring(pre_tick), tostring(post_tick),
      tostring(M.store.paused),
      tostring(at_net_tick_boundary()))
  end

  if post_tick > mid_tick then
    -- The game's own step ran (fallback): check for net tick boundary
    after_sim_tick()
  end
end

-- TASK-655: with the autotest's FRAME SPLIT on (M.frame_split), a frame
-- starts here and the whole update is timed; off, just update_frame.
local function hooked_love_update(dt)
  -- TASK-659: the [WORLDMOVE] probe while a world map move runs, nil otherwise.
  local wmv = M.world_move
  if wmv then pcall(wmv.frame, now_s()) end
  local fs = M.frame_split
  if not fs then return update_frame(dt) end
  local t0 = now_s()
  fs.frame_start(t0)
  update_frame(dt)
  fs.cur.upd = fs.cur.upd + (now_s() - t0)
end

--------------------------------------------------------------------------------
-- Hooked draw function
--------------------------------------------------------------------------------

local function hooked_love_draw()
  local fs = M.frame_split    -- TASK-655: autotest FRAME SPLIT, nil otherwise
  local t0 = fs and now_s()
  -- Apply cinematic camera zoom BEFORE game renders
  pcall(function()
    local hero_spawn = require("mod.hooks.hero_spawn")
    if hero_spawn.apply_cinematic_camera then
      hero_spawn.apply_cinematic_camera()
    end
  end)

  -- Call original draw (game renders with our camera values)
  M._original_love_draw()

  -- Restore camera AFTER game renders (before present() draws our overlay)
  pcall(function()
    local hero_spawn = require("mod.hooks.hero_spawn")
    if hero_spawn.restore_cinematic_camera then
      hero_spawn.restore_cinematic_camera()
    end
  end)
  -- TASK-659 S2: the clouds of a move between games over everything. Not in
  -- a pcall: their draw pushes, pcalls its drawing and pops itself.
  local clouds_draw = M.world_clouds
  if clouds_draw then clouds_draw() end
  if fs then fs.cur.draw = fs.cur.draw + (now_s() - t0) end
end

-- Draw multiplayer overlay - DISABLED, using present() hook instead
function M.draw_overlay()
  -- Do nothing - overlay is drawn via present() hook in main.lua
end

--------------------------------------------------------------------------------
-- Installation
--------------------------------------------------------------------------------

-- Install the hooks (call once at mod init)
function M.install()
  if M.installed then
    log("Already installed")
    return true
  end

  log("Installing love.update/love.draw hooks...")

  -- Hook love.update
  if love and love.update then
    M._original_love_update = love.update
    love.update = hooked_love_update
    log("Hooked love.update")
  else
    log("WARNING: love.update not found - hooks not installed")
  end

  -- Hook love.draw
  if love and love.draw then
    M._original_love_draw = love.draw
    love.draw = hooked_love_draw
    log("Hooked love.draw")
  else
    log("WARNING: love.draw not found")
  end

  -- Set up Steam overlay join callback
  pcall(function()
    local transport = require("mod.net.transport")
    local lobby = require("mod.ui.lobby")

    -- Install the callback
    if transport.setup_steam_join_callback then
      transport.setup_steam_join_callback()
    end

    -- Wire up to lobby
    transport.on_steam_join_requested = function(host_steam_id)
      log("Steam overlay join request received: %s",
        require("mod.util").short_sid(host_steam_id))
      if lobby.handle_steam_join_request then
        lobby.handle_steam_join_request(host_steam_id)
      end
    end

    log("Steam overlay join callback configured")
  end)

  M.installed = true
  log("Hooks installed successfully")
  return true
end

-- Uninstall the hooks (restore original functions)
function M.uninstall()
  if not M.installed then
    log("Not installed")
    return true
  end

  log("Uninstalling main_hook...")

  -- Restore original functions
  if M._original_love_update then
    love.update = M._original_love_update
  end
  if M._original_love_draw then
    love.draw = M._original_love_draw
  end

  M.installed = false
  log("Hooks uninstalled")

  return true
end

-- TASK-647: true while love.update runs hooked_love_update (update_frame
-- calls the world map each frame). Off, the present() overlay
-- (tools/stub/overlay.lua) calls it instead: before the lobby, main_hook is
-- installed only on host or join (lobby.lua load_dependencies, init:connect).
function M.frame_hook_on()
  return M.installed == true and M._original_love_update ~= nil
end

-- Enable multiplayer mode
function M.enable()
  if not M.installed then
    M.install()
  end
  M.enabled = true
  log("Multiplayer enabled")
end

-- Disable multiplayer mode
function M.disable()
  M.enabled = false
  log("Multiplayer disabled")
end

--------------------------------------------------------------------------------
-- Debug / Replay utilities
--------------------------------------------------------------------------------

-- Save command log to file
function M.save_command_log(filename)
  filename = filename or "kr_mp_commands.log"
  local f = io.open(filename, "w")
  if not f then
    log_error("Failed to open log file: %s", filename)
    return false
  end

  f:write("# Rally Command Log\n")
  f:write(string.format("# Generated: %s\n", os.date()))
  f:write(string.format("# Commands: %d\n\n", #M.command_log))

  for i, entry in ipairs(M.command_log) do
    f:write(string.format("%d|%d|%d|%d|%s\n",
      entry.tick,
      entry.net_tick,
      entry.player,
      entry.cmd.type or 0,
      M.serialize_command(entry.cmd)
    ))
  end

  f:close()
  log("Saved %s commands to %s", tostring(#M.command_log), tostring(filename))
  return true
end

-- Simple command serialization (will be replaced by protocol.lua)
function M.serialize_command(cmd)
  local parts = {}
  for k, v in pairs(cmd) do
    if type(v) == "number" or type(v) == "string" then
      table.insert(parts, string.format("%s=%s", k, tostring(v)))
    end
  end
  return table.concat(parts, ",")
end

-- Load command log from file (for replay)
function M.load_command_log(filename)
  filename = filename or "kr_mp_commands.log"
  local f = io.open(filename, "r")
  if not f then
    log_error("Failed to open log file: %s", filename)
    return nil
  end

  local commands = {}
  for line in f:lines() do
    if not line:match("^#") and line:match("%S") then
      local tick, net_tick, player, cmd_type = line:match("^(%d+)|(%d+)|(%d+)|(%d+)|")
      if tick then
        table.insert(commands, {
          tick = tonumber(tick),
          net_tick = tonumber(net_tick),
          player = tonumber(player),
          type = tonumber(cmd_type),
          raw = line,
        })
      end
    end
  end

  f:close()
  log("Loaded %s commands from %s", tostring(#commands), tostring(filename))
  return commands
end

-- Get current state summary (for debug)
function M.get_state_summary()
  load_dependencies()

  local summary = {
    installed = M.installed,
    enabled = M.enabled,
    in_game = M.in_game,
    net_tick = M.net_tick,
    game_tick = M.store and M.store.tick or 0,
    state_hash = M.compute_state_hash(),
    local_commands = #M.local_commands,
    remote_commands = #M.remote_commands,
    command_log_size = #M.command_log,
    gold = M.store and M.store.player_gold or 0,
    lives = M.store and M.store.lives or 0,
  }

  -- Add network status if available
  if lockstep then
    summary.lockstep = lockstep.get_status()
  end

  return summary
end

--------------------------------------------------------------------------------
-- Network Connection Functions
--------------------------------------------------------------------------------

-- Connect to relay server and join a lobby
function M.connect(host, port, lobby_id, player_id)
  load_dependencies()

  host = host or "127.0.0.1"
  port = port or 7878
  lobby_id = lobby_id or M.lobby_id or ("game_" .. os.time())
  player_id = player_id or M.local_player_id

  M.lobby_id = lobby_id
  M.local_player_id = player_id

  log("Connecting to %s:%s, lobby=%s, player=%s", tostring(host), tostring(port),
    require("mod.util").short_sid(lobby_id), tostring(player_id))

  -- Set up lockstep callbacks
  lockstep.on_lobby_ready = function(players)
    log("Lobby ready! Players: %s", table.concat(players, ", "))
    M.enabled = true
    M.connected = true
  end

  lockstep.on_peer_left = function(pid)
    log("Peer %s left the game", tostring(pid))
    M.connected = false
  end

  lockstep.on_desync = function(net_tick, local_hash, remote_hash)
    log_error("DESYNC at tick %d: local=%d, remote=%d", net_tick, local_hash, remote_hash)
  end

  -- Connect
  lockstep.connect_and_join(host, port, lobby_id, player_id)
end

-- Disconnect from relay
function M.disconnect_network()
  load_dependencies()

  if lockstep then
    lockstep.disconnect()
  end

  M.connected = false
  M.enabled = false
  log("Disconnected from relay")
end

-- Quick-start: connect with default settings
function M.quick_connect(player_id)
  player_id = player_id or 1
  M.connect(nil, nil, nil, player_id)
end

return M
