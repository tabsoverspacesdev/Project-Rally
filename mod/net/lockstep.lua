-- net/lockstep.lua: tick sync, transport wiring, packet routing and the command buffer.

local M = {}

local protocol = require("mod.net.protocol")
local commands = require("mod.coop.commands")
local ownership = require("mod.coop.ownership")
local gold = require("mod.coop.gold")
local hero = require("mod.coop.hero")
local coop_ui = require("mod.coop.ui")
local log = require("mod.logger").get("LOCKSTEP")
local util = require("mod.util")

local sync_check = require("mod.net.sync_check")
local host_authority = require("mod.net.host_authority")
local command_exec = require("mod.hooks.command_exec")
local game_hooks = require("mod.hooks.game_hooks")
local powers = require("mod.hooks.powers")
local hero_spawn = require("mod.hooks.hero_spawn")
local pause_sync = require("mod.hooks.pause_sync")
local target_sync = require("mod.hooks.target_sync")
local combat_events = require("mod.hooks.combat_events")
local ping = require("mod.net.ping")
local hop_status = require("mod.net.hop_status")
local vote = require("mod.net.vote")

local transport = nil
local transport_module = nil
pcall(function()
  transport_module = require("mod.net.transport")
end)

M.NET_TICK_INTERVAL = 6     -- Game ticks per net tick (6 x 1/60 s = 0.1 s)
M.CMD_TIMEOUT_MS = 5000     -- Max time to wait for peer commands (ms)
M.DESYNC_THRESHOLD = 3      -- Number of hash mismatches before pause
M.MAX_PLAYERS = 8           -- Maximum supported players
M.MAX_AHEAD_TICKS = 10      -- Allow running this many net ticks ahead before freezing (~2 seconds)

M.enabled = false           -- Multiplayer mode active
M.local_player_id = 1       -- This client's player ID (1 = host)
M.remote_player_id = 2      -- Legacy: single peer's player ID (2-player mode)
M.lobby_id = nil            -- Current lobby ID
M._join_confirmed = false   -- True after we receive our join confirmation
M.game_seed = 0             -- Shared random seed for determinism

M.transport_mode = "relay"  -- "relay" (legacy), "tcp", or "steam"
M.is_host = false           -- True if we're the host (player 1)

M.current_net_tick = 0      -- Current network tick
M.last_game_tick = 0        -- Last game tick processed
M.lobby_ready = false       -- True when enough players joined

M.connected_players = {}    -- Set of connected player IDs: {[player_id] = true}
M.player_count = 1          -- Number of connected players (including self)

M.local_commands = {}       -- Commands from local player for current net tick
M.pending_ticks = {}        -- Remote commands: {[net_tick] = {[player_id] = {cmds=[], hash=N}}}
M.sent_ticks = {}           -- Track which ticks we've sent: {[net_tick] = {cmds, hash}}
M.confirmed_players = {}    -- Per-tick confirmation: {[net_tick] = {[player_id] = true}}

M.waiting_for_tick = nil    -- Net tick we're waiting for from peer
M.waiting_for_players = {}  -- Players we're waiting for: {[player_id] = true}
M.wait_start_time = 0       -- When we started waiting (for timeout)
M.game_paused = false       -- True when waiting for peer (display pause overlay)
M._held_late_cmds = {}      -- Late tick cmds that arrived during an MP pause
-- _held_late_cmds is holey: its live range is [first, last], so never use #.
M._held_late_first, M._held_late_last = 1, 0
M._held_late_over = 0       -- held commands dropped over the cap, per level
M._host_ticks_ran = -1
M._late_replays = 0         -- late host ticks dropped as replays, per level
M._lockstep_active = false  -- True when in-game AND connected (tick sync should run)

M.peer_level_idx = nil
M.peer_level_mode = nil
M.level_mismatch = false

M.local_ready = false
M.peer_ready = false
M.both_ready = false
M._sync_round_id = 0        -- Incremented each level load to reject stale level_loaded
M._level_info_pending = false -- level_info still to send for this level entry
M._level_info_tick = nil      -- store.tick last seen by that check (a restart sets it back)

M.on_desync = nil           -- function(net_tick, local_hash, remote_hash)
M.on_peer_joined = nil      -- function(player_id)
M.on_peer_left = nil        -- function(player_id)
M.on_lobby_ready = nil      -- function(players)
M.on_game_paused = nil      -- function(waiting_for_tick)
M.on_game_resumed = nil     -- function()

M.store = nil
M.simulation = nil

M._peer_hero_statuses = {}
M._heroes_spawned = false
M._hero_sent_to = {}

local LOG_BUFFER_MAX = 50
local LOG_SEND_INTERVAL = 2.0
local LOG_LAST_SEND = 0

-- Client catch-up: lead = newest host net tick - (current_net_tick - 1).
local CATCHUP_START_LEAD = 3      -- start when the lead is more than this
local CATCHUP_STOP_LEAD = 2       -- stop once the lead is this or less
local CATCHUP_HOST_SILENT_S = 2.0 -- no host tick_cmds this long (it sends 10 per s): stop
local CATCHUP_LOG_FIRST = 20      -- episodes per level at info, then at most one per
local CATCHUP_LOG_GAP = 50        -- this many of our own net ticks (5 s), whatever the host sends

M._host_net_tick = nil      -- Newest host net tick this level (client), nil until one arrives
M._host_net_tick_at = 0     -- Wall-clock time it arrived
M._host_ra_adj = 0          -- Its result age past one step a frame (ra - 2)
M._catchup = false          -- True during an episode (want_extra_tick says yes)
M._catchup_frames = 0       -- Frames this episode asked main_hook for an extra tick
M._catchup_episodes = 0     -- Episodes this level (since reset(), not reset_hooks())
M._catchup_total_frames = 0 -- Frames this level that asked for an extra tick
M._catchup_info = true      -- This episode's start and stop lines go out at info
M._catchup_info_net_tick = nil  -- current_net_tick of the last episode logged at info

local function wall_now()
  local love_ref = rawget(_G, "love")
  if love_ref and love_ref.timer and love_ref.timer.getTime then
    return love_ref.timer.getTime()
  end
  return os.clock()
end

-- Every host packet carries the restart epoch as `ep`; joiners drop older ones unread.
M._restart_epoch = 0   -- restarts since level entry: M.init and restart_level set it
M._epoch_drops = 0     -- old-epoch host packets dropped since the last restart

local function stamp_epoch(packet)
  if M.is_host then packet.ep = M._restart_epoch end
  return packet
end

-- nil is never old, nor is anything outside a level: the host's next level restarts at epoch 0.
local function old_epoch(ep)
  if ep == nil then return false end
  local main_hook_ref = package.loaded["mod.main_hook"]
  if type(main_hook_ref) == "table" and main_hook_ref.in_game ~= true then return false end
  return not (type(ep) == "number" and ep == math.floor(ep) and ep < math.huge
    and ep >= M._restart_epoch)
end

local function note_old_epoch(what, ep)
  M._epoch_drops = M._epoch_drops + 1
  local write = M._epoch_drops == 1 and log.info or log.debug
  write("RESTART dropped %s from before the restart (ep %s, ours %d; #%d, more at debug)",
    what, type(ep) == "number" and tostring(ep) or type(ep), M._restart_epoch, M._epoch_drops)
end

local function catchup_lead()
  if M._host_net_tick == nil then return nil end
  return M._host_net_tick - (M.current_net_tick - 1)
end

local function catchup_lead_eff()
  local lead = catchup_lead()
  if lead == nil then return nil end
  return lead - M._host_ra_adj / 6
end

local function catchup_log(fmt, ...)
  if M._catchup_info then log.info(fmt, ...) else log.debug(fmt, ...) end
end

local function catchup_stop(reason)
  if not M._catchup then return end
  M._catchup = false
  local lead = catchup_lead()
  catchup_log("CATCHUP stop lead=%s net ticks (%s, asked=%d frames, game tick %s, episode %d)",
      lead and tostring(lead) or "?", reason, M._catchup_frames,
      tostring(M.store and M.store.tick), M._catchup_episodes)
end

local function catchup_start(lead)
  M._catchup = true
  M._catchup_frames = 0
  M._catchup_episodes = M._catchup_episodes + 1
  local n = M._catchup_episodes
  local last = M._catchup_info_net_tick
  M._catchup_info = n <= CATCHUP_LOG_FIRST or last == nil
      or M.current_net_tick - last >= CATCHUP_LOG_GAP
  if M._catchup_info then M._catchup_info_net_tick = M.current_net_tick end
  catchup_log("CATCHUP start lead=%d net ticks (host %d, local %d, game tick %s, episode %d)",
      lead, M._host_net_tick, M.current_net_tick, tostring(M.store and M.store.tick), n)
end

-- Only a level entry clears the totals: one start_battle packet can trigger reset_hooks.
local function catchup_reset(reason, level_entry)
  catchup_stop(reason)
  M._host_net_tick = nil
  M._host_net_tick_at = 0
  M._host_ra_adj = 0
  if not level_entry then return end
  if M._catchup_episodes > 0 then
    log.info("CATCHUP level total: %d episodes, %d frames asked for an extra tick",
        M._catchup_episodes, M._catchup_total_frames)
  end
  M._catchup_episodes = 0
  M._catchup_total_frames = 0
  M._catchup_info_net_tick = nil
end

local function note_host_net_tick(net_tick)
  M._host_net_tick = net_tick
  M._host_net_tick_at = wall_now()
end

local function catchup_refusal()
  if M.is_host then return "host" end
  if not (M.enabled and M.lobby_ready and M._lockstep_active and M.store) then
    return "not in a synced level"
  end
  if rawget(_G, "_mp_reset_hooks_pending") then return "level ending" end
  local main_hook = package.loaded["mod.main_hook"]
  if type(main_hook) == "table" and main_hook._waiting_for_sync_start then
    return "sync start"
  end
  if M.store.paused then return "paused" end
  if not pause_sync.extra_tick_allowed(M.store.tick) then return "MP pause" end
  if M._host_net_tick == nil then return "no host tick" end
  if wall_now() - M._host_net_tick_at > CATCHUP_HOST_SILENT_S then return "host silent" end
  return nil
end

function M.want_extra_tick()
  if M.is_host then return false end
  local why = catchup_refusal()
  local lead = catchup_lead_eff()
  if M._catchup then
    if why then
      catchup_stop(why)
    elseif lead <= CATCHUP_STOP_LEAD then
      catchup_stop("caught up")
    end
  elseif not why and lead > CATCHUP_START_LEAD then
    catchup_start(catchup_lead())
  end
  if M._catchup then
    M._catchup_frames = M._catchup_frames + 1
    M._catchup_total_frames = M._catchup_total_frames + 1
  end
  return M._catchup
end

-- Client pacing: trail the host by about PACE_TARGET ticks by trimming the step rate, never by waiting.
-- Sample A = (host game tick at send) - (our tick now), less the host's result age `ra`.
M.PACE_TARGET = 10       -- ticks: the next 10/s snapshot (6) + 2, then the band
M.PACE_BAND = 2          -- the band [8, 12]; no trim in [10, 12]
M.PACE_TRIM_MAX = 0.05   -- the normal trim stays within +-5 % of real time
M.PACE_TRIM_GAIN = 0.04  -- per tick below PACE_TARGET or above the band's top
M.PACE_LATE = 4          -- below this: late mode (combat 2, target sync 3, +1)
M.RATE_MIN = 0.8         -- late mode's rate
M.START_HOLD_MAX_S = 2.0 -- the start hold never lasts longer than this
M.START_HOLD_TICKS = 6   -- it only starts at a tick this low (a level start)
M.PACE_WINDOW = 10       -- samples kept (host tick_cmds, 10 per s)
M.PACE_AHEAD_MAX = 600   -- a sample more than 10 s ahead of the host is not trusted
M.PACE_RA_BASE = 2       -- result age `ra` of a host running one step a frame
M.PACE_RA_MAX = 60       -- a larger or malformed `ra` (1 s) is ignored
M.STEPS_PER_S = 60       -- the fixed step rate on every machine
M.CATCHUP_EXTRA_RATE = 1.0  -- catch-up runs at up to 2x real time
M.PACE_BATCH_SLACK = 6   -- an older sample of a batch: at least the newest's minus this
M.PACE_DT_WEIGHT = 0.1   -- the running mean frame time (the gap rule, the adjusted range)
M.PACE_GAP_FACTOR = 2    -- a frame gap over this times the mean dt is our own freeze
M.PACE_GAP_MIN_S = 0.1   -- and over this many s
local PACE_LOG_FIRST = 20
local PACE_REPORT_S = 30   -- one PACE window line per this much wall time

M._pace_samples = {}        -- ring of A - shift at the sample
M._ra_ring = {}             -- the last PACE_WINDOW valid `ra` values
M._ra_next = 1              -- its write index
M._pace_batch = nil         -- ring slots sampled this client frame (set: slot -> true)
M._pace_dt_mean = nil       -- running mean of the wall time between step_rate calls (s)
M._pace_frame_at = nil      -- wall time of the last step_rate call
M._pace_next = 1            -- ring write index
M._pace_late = false        -- in late mode
M._pace_episodes = 0        -- late-mode episodes this level
M._pace_min_seen = nil      -- lowest A seen this level (how far ahead it got)
M._pace_hold = "armed"      -- start hold: "armed", "holding", "done"
M._pace_hold_at = nil       -- wall time the hold began
M._pace_tick_seen = 0       -- highest store.tick seen by step_rate (a restart re-arms)
M._pace_win = nil           -- the PACE window being counted (pace_note_rate)
M._pace_level = nil         -- the level's totals
M._frame_tick = nil         -- host: store.tick at this frame's lockstep.update
M._frame_tick_prev = nil    -- host: the same for the frame before (result_age)

-- Only the difference between two reads matters.
local function pace_shift()
  local tick = M.store and tonumber(M.store.tick) or 0
  return M.STEPS_PER_S * wall_now() - tick
end

local function new_pace_counts()
  return {at = wall_now(), slow = 0, fast = 0, late = 0, catchup = 0, hold = 0,
    est_min = nil, est_max = nil, adj_min = nil, adj_max = nil}
end

local function pace_report(c, what)
  log.info("PACE %s: margin %s..%s ticks (frame-adjusted %s..%s; band %d-%d), slowed %.1f s, "
      .. "sped up %.1f s, late mode %.1f s, catch-up %.1f s, start hold %.2f s, "
      .. "late episodes %d", what, tostring(c.est_min), tostring(c.est_max),
      tostring(c.adj_min), tostring(c.adj_max), M.PACE_TARGET - M.PACE_BAND,
      M.PACE_TARGET + M.PACE_BAND, c.slow, c.fast, c.late, c.catchup, c.hold,
      M._pace_episodes)
end

-- Late mode survives reset_hooks; only a level entry clears it.
local function pace_clear()
  M._pace_samples = {}
  M._pace_next = 1
  M._ra_ring = {}
  M._ra_next = 1
  M._pace_batch = nil
end

-- A median, so one host hitch burst does not over-read the result age.
local function ra_median()
  local v = {}
  for i = 1, M.PACE_WINDOW do
    if M._ra_ring[i] ~= nil then v[#v + 1] = M._ra_ring[i] end
  end
  if #v == 0 then return nil end
  table.sort(v)
  return v[math.floor((#v + 1) / 2)]
end

local function pace_reset(level_entry)
  pace_clear()
  if not level_entry then return end
  if M._pace_level ~= nil and M._pace_level.est_min ~= nil then
    pace_report(M._pace_level, "level total")
  end
  M._pace_late = false
  M._pace_episodes = 0
  M._pace_min_seen = nil
  M._pace_hold, M._pace_hold_at, M._pace_tick_seen = "armed", nil, 0
  M._pace_win, M._pace_level = nil, nil
end

local function pace_note_arrival(net_tick, ra)
  if M.is_host or not M.store or type(M.store.tick) ~= "number" then return end
  local tick = M.store.tick
  local a = 6 * (net_tick - (M.current_net_tick - 1)) - tick % 6
  if a < -M.PACE_AHEAD_MAX then return end
  if type(ra) == "number" and ra == math.floor(ra) and ra >= 0 and ra <= M.PACE_RA_MAX then
    M._ra_ring[M._ra_next] = ra
    M._ra_next = M._ra_next % M.PACE_WINDOW + 1
  end
  local med = ra_median()
  local adj = med and math.max(0, med - M.PACE_RA_BASE) or 0
  M._host_ra_adj = adj
  a = a - adj
  if M._pace_min_seen == nil or a < M._pace_min_seen then M._pace_min_seen = a end
  local gap = M._pace_frame_at and wall_now() - M._pace_frame_at
  if gap and M._pace_dt_mean and gap > M.PACE_GAP_MIN_S
      and gap > M.PACE_GAP_FACTOR * M._pace_dt_mean then
    return
  end
  local s = a - pace_shift()
  local batch = M._pace_batch or {}
  for slot in pairs(batch) do
    local old = M._pace_samples[slot]
    if old ~= nil and old < s - M.PACE_BATCH_SLACK then
      M._pace_samples[slot] = s - M.PACE_BATCH_SLACK
    end
  end
  M._pace_samples[M._pace_next] = s
  batch[M._pace_next] = true
  M._pace_batch = batch
  M._pace_next = M._pace_next % M.PACE_WINDOW + 1
end

local function pace_estimate()
  local low = nil
  for i = 1, M.PACE_WINDOW do
    local w = M._pace_samples[i]
    if w ~= nil and (low == nil or w < low) then low = w end
  end
  if low == nil then return nil end
  return math.floor(low + pace_shift() + 0.5)
end

local function pace_note_rate(state, dt, est)
  local now = wall_now()
  if M._pace_win == nil or now < M._pace_win.at then M._pace_win = new_pace_counts() end
  if M._pace_level == nil then M._pace_level = new_pace_counts() end
  local adj = nil
  if est ~= nil and M._pace_dt_mean ~= nil then
    adj = math.floor(est - M.STEPS_PER_S * (dt - M._pace_dt_mean) + 0.5)
  end
  for _, c in ipairs({M._pace_win, M._pace_level}) do
    if state then c[state] = c[state] + dt end
    if est ~= nil then
      if c.est_min == nil or est < c.est_min then c.est_min = est end
      if c.est_max == nil or est > c.est_max then c.est_max = est end
    end
    if adj ~= nil then
      if c.adj_min == nil or adj < c.adj_min then c.adj_min = adj end
      if c.adj_max == nil or adj > c.adj_max then c.adj_max = adj end
    end
  end
  if now - M._pace_win.at >= PACE_REPORT_S then
    pace_report(M._pace_win, string.format("%d s", PACE_REPORT_S))
    M._pace_win = new_pace_counts()
  end
end

local function pace_log(fmt, ...)
  local write = M._pace_episodes <= PACE_LOG_FIRST and log.info or log.debug
  write(fmt, ...)
end

-- game:restart keeps the store and returns to tick 0 without running lockstep.init.
local function pace_note_tick()
  local tick = tonumber(M.store.tick) or 0
  if tick < M._pace_tick_seen then
    pace_clear()
    M._pace_hold, M._pace_hold_at = "armed", nil
    log.info("PACE restart: game tick %d after %d, start hold armed", tick, M._pace_tick_seen)
  end
  M._pace_tick_seen = tick
end

-- A client can start before the host and pass its first stamped inserts, so it holds first.
local function pace_start_hold(est)
  local tick = tonumber(M.store.tick) or 0
  local now = wall_now()
  if M._pace_hold == "armed" then
    if tick > M.START_HOLD_TICKS then
      M._pace_hold = "done"
      return false
    end
    M._pace_hold, M._pace_hold_at = "holding", now
    log.info("PACE start hold at game tick %d (want margin %d)", tick, M.PACE_TARGET)
  end
  local waited = now - M._pace_hold_at
  if est ~= nil and est >= M.PACE_TARGET then
    M._pace_hold = "done"
    log.info("PACE start hold end: margin=%d ticks after %.2f s", est, waited)
    return false
  end
  if waited >= M.START_HOLD_MAX_S or waited < 0 then
    M._pace_hold = "done"
    log.info("PACE start hold end: no margin after %.2f s (estimate %s), starting anyway",
        waited, tostring(est))
    return false
  end
  return true
end

local function pace_trim(est, over_budget)
  local lo, hi = M.PACE_TARGET - M.PACE_BAND, M.PACE_TARGET + M.PACE_BAND
  if M._pace_late then
    if est < lo then return M.RATE_MIN, "late" end
    M._pace_late = false
    pace_log("PACE late end: margin=%d ticks (game tick %d)", est, M.store.tick or 0)
  elseif est < M.PACE_LATE then
    M._pace_late = true
    M._pace_episodes = M._pace_episodes + 1
    pace_log("PACE late: margin=%d ticks, rate %.2f until %d (game tick %d, episode %d)",
        est, M.RATE_MIN, lo, M.store.tick or 0, M._pace_episodes)
    return M.RATE_MIN, "late"
  end
  if est < M.PACE_TARGET then
    return 1 - math.min(M.PACE_TRIM_MAX, M.PACE_TRIM_GAIN * (M.PACE_TARGET - est)), "slow"
  end
  if est > hi and not over_budget then
    return 1 + math.min(M.PACE_TRIM_MAX, M.PACE_TRIM_GAIN * (est - hi)), "fast"
  end
  return 1, nil
end

-- The step length stays fixed, so ticks and the hash are unaffected by the rate.
-- over_budget: never speed up, since a CPU-bound client can't catch up anyway.
function M.step_rate(dt, over_budget)
  local now = wall_now()
  local gap = M._pace_frame_at and now - M._pace_frame_at
  M._pace_batch, M._pace_frame_at = nil, now
  if M.is_host then return 1 end
  -- After our own long gap the estimate reads high, so never speed up.
  local was_gap = gap ~= nil and M._pace_dt_mean ~= nil and gap > M.PACE_GAP_MIN_S
    and gap > M.PACE_GAP_FACTOR * M._pace_dt_mean
  if gap == nil or gap ~= gap or gap <= 0 or gap > 1 then -- not a frame gap; the mean stays
  elseif M._pace_dt_mean == nil then M._pace_dt_mean = gap
  else M._pace_dt_mean = M._pace_dt_mean + M.PACE_DT_WEIGHT * (gap - M._pace_dt_mean) end
  local catching = M.want_extra_tick()
  local why = catchup_refusal()
  dt = tonumber(dt)
  if dt == nil or dt ~= dt or dt <= 0 then return 1 end
  if why ~= nil and why ~= "no host tick" then return 1 end
  pace_note_tick()
  local est = pace_estimate()
  if M._pace_hold ~= "done" and pace_start_hold(est) then
    pace_note_rate("hold", dt, nil)
    return 0
  end
  if why ~= nil or est == nil then return 1 end
  over_budget = over_budget == true or was_gap
  if catching and not over_budget then
    local room = est - M.PACE_TARGET
    if room > 0 then
      pace_note_rate("catchup", dt, est)
      return 1 + math.min(M.CATCHUP_EXTRA_RATE, room / (M.STEPS_PER_S * dt))
    end
  end
  local rate, state = pace_trim(est, over_budget)
  pace_note_rate(state, dt, est)
  return rate
end

local function new_tap_stats()
  return { queued = 0, capped = 0, bad = 0, absent = 0, unchecked = 0, logged = false }
end

local function new_req_stats()
  return { types = {}, logged = false }
end

local REQ_CAP_ORDER = { "buy_soldier", "move_hero", "use_power_1", "use_power_2", "use_power_3",
  "give_gold" }
local function log_req_total(reason)
  pcall(function() require("mod.net.give_gold").log_totals(reason) end)
  pcall(function() require("mod.net.shop_item").log_totals(reason) end)
  local rs = M._req_stats
  if type(rs) ~= "table" or rs.logged then return end
  local parts, capped = {}, 0
  for _, t in ipairs(REQ_CAP_ORDER) do
    local s = rs.types[t]
    if s then
      parts[#parts + 1] = string.format("%s run=%d capped=%d", t, s.run, s.capped)
      capped = capped + s.capped
    end
  end
  if #parts == 0 then return end
  rs.logged = true
  log.info("[REQ_CAP] host level total: capped=%d; %s (%s)", capped, table.concat(parts, ", "),
    tostring(reason))
end

local function new_plot_stats()
  return { refused = 0, types = {}, unchecked = 0, why = {}, logged = false }
end

local PLOT_ORDER = {
  "build_tower", "sell_tower", "upgrade_power", "buy_attack", "set_rally", "buy_soldier",
}
local PLOT_UNCHECKED_ORDER = { "off", "not_computed", "no_plots" }
local function log_plot_total(reason)
  local ps = M._plot_stats
  if type(ps) ~= "table" or ps.logged or ps.refused + ps.unchecked == 0 then return end
  ps.logged = true
  local parts = {}
  for _, t in ipairs(PLOT_ORDER) do
    if ps.types[t] then parts[#parts + 1] = string.format("%s=%d", t, ps.types[t]) end
  end
  for _, w in ipairs(PLOT_UNCHECKED_ORDER) do
    if ps.why[w] then parts[#parts + 1] = string.format("%s=%d", w, ps.why[w]) end
  end
  log.info("[PLOT_GATE] host level total: refused=%d unchecked=%d; %s (%s)", ps.refused,
    ps.unchecked, table.concat(parts, ", "), tostring(reason))
end

local function log_tap_total(reason)
  local ts = M._tap_stats
  if ts.logged or ts.queued + ts.capped + ts.bad + ts.absent == 0 then return end
  ts.logged = true
  log.info("[TAP] host level total: queued=%d capped=%d bad=%d absent=%d unchecked=%d (%s)",
    ts.queued, ts.capped, ts.bad, ts.absent, ts.unchecked, tostring(reason))
end

-- Once per process: hump.signal handlers are never cleared.
local function register_tap_signals()
  if M._tap_signals then return end
  local signal = package.loaded["hump.signal"]
  if type(signal) ~= "table" or type(signal.register) ~= "function" then return end
  M._tap_signals = true
  signal.register("game-victory", function()
    pcall(log_tap_total, "victory")
    pcall(log_req_total, "victory")
    pcall(log_plot_total, "victory")
  end)
  signal.register("game-defeat", function()
    pcall(log_tap_total, "defeat")
    pcall(log_req_total, "defeat")
    pcall(log_plot_total, "defeat")
  end)
  signal.register("game-start", function(store)
    if type(store) == "table" and store.restarted then
      pcall(log_tap_total, "restart")
      M._tap_stats = new_tap_stats()
      pcall(log_req_total, "restart")
      M._req_stats = new_req_stats()
      pcall(log_plot_total, "restart")
      M._plot_stats = new_plot_stats()
      M._crystal_unrouted = 0
      M._simon_log_n, M._simon_ctrl = 0, nil
    end
  end)
end

function M.init(store_ref, simulation_ref)
  pcall(register_tap_signals)

  M.store = store_ref
  M.simulation = simulation_ref

  M._sync_round_id = (M._sync_round_id or 0) + 1

  M._level_info_pending = true
  M._level_info_tick = nil
  M._shop_bag_pending = true   -- one bag declaration a level entry
  M._locked_tower_logged = false
  M._queued_req_logged = false
  M._start_refused_logged = {}
  M._start_refused_info = 0
  M._tick_carry_n = 0
  M._restart_epoch = 0
  M._epoch_drops = 0
  M.log_restart_drops()   -- also clears the restart gap
  vote.reset("level entry")
  vote.init(M, M._vote_hooks)
  M.host_level_notice = nil   -- we are in a level ourselves now
  local reg_ok, reg_err = pcall(M.register_restart_resets)
  if not reg_ok then log.error("RESTART resets not registered: %s", tostring(reg_err)) end

  local was_lobby_ready = M.lobby_ready
  local was_enabled = M.enabled
  local saved_connected_players = M.connected_players
  local saved_player_count = M.player_count
  local saved_local_player_id = M.local_player_id

  M.reset()

  -- reset_hooks can run under the old level, so recompute the plot split from this store.
  ownership.ownership_computed = false

  if was_lobby_ready then
    M.lobby_ready = true
    M.enabled = was_enabled
    M.connected_players = saved_connected_players or {}
    M.player_count = saved_player_count or 1
    M.local_player_id = saved_local_player_id or 1
    M._lockstep_active = was_enabled and true or false
    log.info("Lockstep controller initialized (connection state preserved, lockstep_active=%s)",
        tostring(M._lockstep_active))
  else
    M._lockstep_active = false
    log.info("Lockstep controller initialized")
  end
  pcall(M._level_seat_count)   -- a mid-level joiner's count applies from here
  local tl = type(store_ref) == "table" and tonumber(store_ref.tick_length) or nil
  log.info("TICK level tick length %s", tl and tl > 0 and tl < 1
    and string.format("1/%d s", math.floor(1 / tl + 0.5)) or "?")

  command_exec.init(M, powers, pause_sync)
  game_hooks.init(M, transport)
  powers.init(M)
  hero_spawn.init({
    lobby_ready = M.lobby_ready,
    player_count = M.player_count,
    local_player_id = M.local_player_id,
  })
  pause_sync.init(function(cmd_type, cmd_data)
    return M.send_game_command(cmd_type, cmd_data)
  end)
  -- connected_players = self + peers (the transport's count includes the host twice).
  if M.lobby_ready and M.enabled and M.get_connected_player_count() > 1 then
    pause_sync.arm(M._sync_round_id)
  else
    pause_sync.disarm()
  end
  host_authority.init(M)
  target_sync.init(M)
  combat_events.init(M)

  if M.lobby_ready then
    pcall(function()
      local E = package.loaded["entity_db"] or rawget(_G, "E")
      if E then
        log.info("Entity ID at level start: E.last_id=%d", E.last_id or 0)
      end
    end)
  end
end

function M.is_lockstep_active()
  local active = M._lockstep_active and M.enabled and M.lobby_ready and M.store ~= nil
  if not active and M.enabled then
    M._ls_diag_counter = (M._ls_diag_counter or 0) + 1
    if M._ls_diag_counter % 30 == 1 then
      log.info("[LS_DIAG] _lockstep_active=%s enabled=%s lobby_ready=%s store=%s",
        tostring(M._lockstep_active), tostring(M.enabled),
        tostring(M.lobby_ready), tostring(M.store ~= nil))
    end
  end
  return active
end

function M.reset()
  catchup_reset("level reset", true)
  pace_reset(true)
  M.current_net_tick = 0
  M.last_game_tick = 0
  M.local_commands = {}
  M.pending_ticks = {}
  M.sent_ticks = {}
  M.confirmed_players = {}
  M.waiting_for_tick = nil
  M.waiting_for_players = {}
  M.wait_start_time = 0
  M.game_paused = false
  M._held_late_reset()
  M._late_carry_reset()
  M._host_ticks_ran, M._late_replays, M._held_late_over = -1, 0, 0
  pcall(log_tap_total, "level reset")
  M._tap_stats = new_tap_stats()
  M._tap_per_key, M._tap_keys, M._tap_key_n = {}, {}, {}
  M._crystal_unrouted = 0
  M._simon_log_n, M._simon_ctrl = 0, nil
  pcall(log_req_total, "level reset")
  M._req_stats = new_req_stats()
  M._complex_reqs, M._complex_reqs_at = {}, nil
  pcall(log_plot_total, "level reset")
  M._plot_stats = new_plot_stats()
  M._lockstep_active = false
  M.lobby_ready = false
  M.connected_players = {}
  M.player_count = 1

  sync_check.reset()
end

function M.reset_hooks()
  log.info("Resetting all hooks for new level...")
  host_authority.reset()
  target_sync.reset()
  combat_events.reset()
  game_hooks.reset()
  powers.reset()
  pause_sync.reset_hooks()

  M._heroes_spawned = false
  M._hero_sent_to = {}
  pcall(function() hero_spawn.reset_hero_spawning() end)

  ownership.ownership_computed = false

  -- Commands queued outside a level must never run in the next one.
  local pending_n = 0
  for _ in pairs(M.pending_ticks) do pending_n = pending_n + 1 end
  log.info("Cleared queued commands for new level: local=%d pending_ticks=%d held_late=%d"
      .. " carry_over=%d", #M.local_commands, pending_n,
      M._held_late_count() + M._late_carry_count(), M._late_carry_drops)
  M.local_commands = {}
  M.pending_ticks = {}
  M._held_late_reset()
  M._late_carry_reset()
  M._late_carry_drops = 0
  M._tap_per_key, M._tap_keys, M._tap_key_n = {}, {}, {}
  M._crystal_unrouted = 0
  M._simon_log_n, M._simon_ctrl = 0, nil
  catchup_reset("level reset")
  pace_reset(false)

  log.info("Hooks reset - will re-install on next update")
end

-- A mid-level connect past this level's seats waits for the next level, so plots don't re-split.
function M._count_on_connect(pid)
  local seats = M._level_seats
  if type(seats) == "number" and M.player_count > seats and M._rebal_in_level() then
    log.info("[OWNERSHIP_PIN] P%s connected mid-level: %d players, plots stay split for %d "
      .. "until the next level", tostring(pid), M.player_count, seats)
    return false
  end
  coop_ui.set_player_count(M.player_count)
  return true
end

function M._level_seat_count()
  if ownership.player_count ~= M.player_count then coop_ui.set_player_count(M.player_count) end
  M._level_seats = M.player_count
end

function M.set_transport(t, mode)
  transport = t
  M.transport_mode = mode or "relay"

  if transport then
    transport.on_packet = M.handle_packet
    transport.on_peer_connected = function(pid)
      log.info("Transport: peer P%d connected", pid)
      M.connected_players[pid] = true
      M.player_count = M.get_connected_player_count()
      M._count_on_connect(pid)
      if M.on_peer_joined then M.on_peer_joined(pid) end
    end
    transport.on_peer_disconnected = function(pid, reason)
      log.info("Transport: peer P%d disconnected: %s", pid, reason or "unknown")
      M.connected_players[pid] = nil
      M.player_count = M.get_connected_player_count()
      coop_ui.set_player_count(M.player_count)
      pcall(M._rebal_peer_left, pid)   -- host only, once per leave
      pcall(function() require("mod.net.thunder_link").forget_peer(pid) end)
      if M.on_peer_left then M.on_peer_left(pid) end
    end
  end

  game_hooks.init(M, transport)
  log.info("Transport set to: %s", mode or "relay")
end

local HOST_PID = 1                -- transport.host_game always takes pid 1

local function end_joiner_session(reason)
  M._session_upgrades, M._kept_upgrades, M._upgrade_seq_seen = nil, nil, nil
  M.seated_players = nil   -- the host's seats end with its session
  pcall(host_authority.clear_prelevel_spawns, reason)
  local ok, err = pcall(function()
    require("mod.coop.save_sync").on_session_end(reason)
  end)
  if not ok then
    log.error("Co-op session end (%s) failed: %s", reason, tostring(err):sub(1, 120))
  end
  ok, err = pcall(function() require("mod.coop.rebal_wire").session_end() end)
  if not ok then
    log.error("[REBAL] session end (%s) failed: %s", reason, tostring(err):sub(1, 120))
  end
end

function M.init_with_transport()
  if not transport_module then
    log.error("Transport module not available")
    return false
  end

  transport = transport_module

  local backend = transport_module.get_backend_name()
  if backend == "steam" then
    M.transport_mode = "steam"
  elseif backend == "tcp" then
    M.transport_mode = "tcp"
  else
    M.transport_mode = "direct"
  end

  M.is_host = (transport_module.mode == "host")
  M.local_player_id = transport_module.get_player_id()
  M.seated_players = nil
  pcall(function() require("mod.net.roster_sync").reset() end)
  M.connected_players[M.local_player_id] = true
  M.player_count = transport_module.get_player_count() + 1  -- +1 for self (get_player_count returns peers only)
  commands.local_player_id = M.local_player_id

  M.enabled = true
  M.lobby_ready = true
  M._lockstep_active = true
  M.reset_peer_watch()   -- armed again by the new session's first packets
  M._host_left_to_map = false
  M._host_left_notice = false

  M._session_upgrades, M._kept_upgrades, M._upgrade_seq_seen = nil, nil, nil
  M._upgrade_drop_logged = false
  M._upgrade_info_lines = 0
  M._host_trees = {}
  M._host_disk_filled = false   -- the disk fill runs once a session
  pcall(function() M.install_upgrade_hook() end)
  pcall(function() M.register_upgrade_resend() end)

  pcall(function()
    local save_sync = require("mod.coop.save_sync")
    save_sync.init(M)
  end)

  coop_ui.init(M.local_player_id, M.player_count)
  log.info("Co-op UI initialized for P%d of %d", M.local_player_id, M.player_count)

  pcall(function()
    local screen_map = package.loaded["all-desktop.screen_map"]
        or package.loaded["screen_map"]
    if screen_map and screen_map.user_data
        and screen_map.user_data.heroes
        and screen_map.user_data.heroes.selected then
      local saved_hero = screen_map.user_data.heroes.selected
      hero.set_player_hero(M.local_player_id, saved_hero)
      log.info("Loaded hero from screen_map.user_data: P%d = %s", M.local_player_id, saved_hero)
    end
  end)

  -- State updates and the lobby transition must run before the optional sends, which can throw.
  local prev_on_peer_connected = transport_module.on_peer_connected
  transport_module.on_peer_connected = function(pid, sender)
    log.info("Transport: peer P%d connected (steam=%s)", pid, util.short_sid(sender))

    -- Our player id stays 0 until the P2P handshake assigns it.
    local updated_pid = transport_module.get_player_id()
    if updated_pid and updated_pid > 0 and updated_pid ~= M.local_player_id then
      log.info("Updating local_player_id: %d -> %d", M.local_player_id, updated_pid)
      M.connected_players[M.local_player_id] = nil
      M.local_player_id = updated_pid
      commands.local_player_id = updated_pid
      M.connected_players[updated_pid] = true
      pcall(function() coop_ui.init(M.local_player_id, M.player_count) end)

      pcall(function()
        local screen_map = package.loaded["all-desktop.screen_map"]
            or package.loaded["screen_map"]
        if screen_map and screen_map.user_data
            and screen_map.user_data.heroes
            and screen_map.user_data.heroes.selected then
          local saved_hero = screen_map.user_data.heroes.selected
          hero.set_player_hero(M.local_player_id, saved_hero)
          log.info("Re-read hero after ID update: P%d = %s", M.local_player_id, saved_hero)
        end
      end)
    end

    M.connected_players[pid] = true
    M.player_count = M.get_connected_player_count()
    pcall(M._count_on_connect, pid)
    pcall(function() if M.on_peer_joined then M.on_peer_joined(pid) end end)

    pcall(function()
      if prev_on_peer_connected then prev_on_peer_connected(pid, sender) end
    end)

    pcall(function()
      if not M._hero_sent_to then M._hero_sent_to = {} end
      if not M._hero_sent_to[pid] then
        M._hero_sent_to[pid] = true
        local my_hero = hero.get_player_hero(M.local_player_id)
        if my_hero then
          M.send_hero_select(my_hero)
          log.info("Sent hero selection to new peer P%d: %s", pid, my_hero)
        end
      end
    end)

    pcall(function()
      if M.is_host then M.send_session_state() end
    end)
    -- Joiners have no link to each other, so the host tells each one the seats.
    pcall(M.send_roster, "connect")
  end

  local prev_on_peer_disconnected = transport_module.on_peer_disconnected
  transport_module.on_peer_disconnected = function(pid, reason)
    log.info("Transport: peer P%d disconnected: %s", pid, reason or "unknown")
    M.connected_players[pid] = nil
    M.player_count = M.get_connected_player_count()
    coop_ui.set_player_count(M.player_count)

    if not M.is_host and pid == HOST_PID then end_joiner_session("host left") end
    pcall(M._rebal_peer_left, pid)   -- host only, once per leave
    pcall(M.send_roster, "leave")   -- host only

    pcall(function() require("mod.net.thunder_link").forget_peer(pid) end)
    if M.on_peer_left then M.on_peer_left(pid) end
    if prev_on_peer_disconnected then prev_on_peer_disconnected(pid, reason) end
  end

  transport_module.on_peer_rejoined = function(pid, _, loud)
    local ok, err = pcall(M._on_peer_rejoined, pid, loud)
    -- short() is defined below this function.
    if not ok then log.error("REJOIN resend failed: %s", tostring(err):sub(1, 120)) end
  end

  game_hooks.init(M, transport)
  command_exec.init(M, powers, pause_sync)
  powers.init(M)

  log.info("Lockstep initialized with transport (mode=%s, is_host=%s, player_id=%d)",
    M.transport_mode, tostring(M.is_host), M.local_player_id)

  return true
end

-- A joiner links to the host only, so the host's seats (seated_players) count too.
M.seated_players = nil

function M._roster_extra()
  local seated = M.seated_players
  if M.is_host or type(seated) ~= "table" or M.connected_players[HOST_PID] ~= true then
    return nil
  end
  return seated
end

function M.get_connected_player_count()
  local count = 0
  for _ in pairs(M.connected_players) do count = count + 1 end
  for pid in pairs(M._roster_extra() or {}) do
    if not M.connected_players[pid] then count = count + 1 end
  end
  return count
end

function M.get_connected_player_list()
  local list = {}
  for pid in pairs(M.connected_players) do list[#list + 1] = pid end
  for pid in pairs(M._roster_extra() or {}) do
    if not M.connected_players[pid] then list[#list + 1] = pid end
  end
  table.sort(list)
  return list
end

-- Sent straight on the transport: the synced start's input lock must not hold it.
function M.send_roster(why)
  if not (M.is_host and M.lobby_ready and transport and transport.send) then return false end
  local rs = require("mod.net.roster_sync")
  local body = rs.build(M.connected_players)
  if not body or body.n < 2 then return false end
  local ok, err = pcall(transport.send, protocol.encode(stamp_epoch({
    action = "game_cmd", pid = M.local_player_id, cmd_type = rs.CMD,
    cmd_data = body, ts = os.time(),
  })))
  if not ok then
    log.error("[ROSTER] send (%s) failed: %s", tostring(why), tostring(err):sub(1, 120))
    return false
  end
  log.debug("[ROSTER] sent n=%d (%s)", body.n, tostring(why))
  return true
end

function M._apply_roster(cmd_data, from_pid)
  local ok, taken, before = pcall(require("mod.net.roster_sync").apply, M, cmd_data, from_pid)
  if not ok then
    log.error("[ROSTER] apply failed: %s", tostring(taken):sub(1, 120))
    return false
  end
  if not taken then return false end
  if M.player_count ~= before then
    local list = M.get_connected_player_list()
    pcall(M._count_on_connect, list[#list])
  end
  return true
end

function M.connect_and_join(host, port, lobby_id, player_id)
  log.error("Relay mode is deprecated - use Steam P2P instead")
  return false
end

function M.host_game(port)
  port = port or 7788
  if not transport_module then
    log.error("Transport module not available")
    return false
  end

  M.local_player_id = 1
  M.is_host = true
  M.transport_mode = "tcp"
  M.connected_players[1] = true
  M.player_count = 1
  commands.local_player_id = 1

  local ok, err = transport_module.init("host", {port = port})
  if not ok then
    log.error("Failed to start host: %s", err or "unknown")
    return false
  end

  M.set_transport(transport_module, "tcp")
  log.info("Hosting game on port %d", port)
  M.lobby_ready = false
  M.enabled = true
  return true
end

function M.join_game(host, port)
  port = port or 7788
  if not transport_module then
    log.error("Transport module not available")
    return false
  end

  M.local_player_id = 0
  M.is_host = false
  M.transport_mode = "tcp"

  local ok, err = transport_module.init("client", {host = host, port = port})
  if not ok then
    log.error("Failed to join game: %s", err or "unknown")
    return false
  end

  M.set_transport(transport_module, "tcp")
  log.info("Joining game at %s:%d", host, port)
  return true
end

function M.disconnect()
  if transport and transport.disconnect then
    transport.disconnect("user disconnect")
  end
  M.enabled = false
  M.lobby_ready = false
  M._lockstep_active = false
  M._join_confirmed = false
  M.connected_players = {}
  M.player_count = 0
  M.reset_peer_watch()
  pcall(host_authority.snapshot_reset)
  end_joiner_session("left")
end

-- packet.from_pid is set by the transport from the session; nothing in the body names the sender.
local DROP_LOG_FIRST = 5          -- drop lines logged per reason before thinning
local DROP_LOG_EVERY = 100        -- then one line per this many drops
local MAX_CMD_TYPE_LEN = 32       -- longest cmd_type accepted (longest real: 16)
local TEST_PING_MIN_GAP_S = 1.0   -- one test_ping per peer per second (F7)
local PEER_LOG_MAX_ENTRIES = 64   -- per debug_logs packet (the sender sends <= 50)
local PEER_LOG_MAX_ENTRY_LEN = 512
local PEER_LOG_BYTES_PER_S = 65536     -- peer log write budget per peer
local PEER_LOG_BURST_BYTES = 1048576
local PEER_LOG_LINE_BYTES = 8   -- charged per entry on top of its text ("[Pn] " + newline)

-- Legacy relay actions: from a peer they could rewrite our player id, so they are dropped.
local LEGACY_RELAY_ACTIONS = {
  peer_joined = true, peer_left = true, lobby_ready = true, error = true, pong = true,
}

M._drop_counts = {}       -- reason -> packets dropped (whole session)
M._last_test_ping = {}    -- pid -> os.clock() of the last test_ping shown
M._peer_log_budget = {}   -- pid -> {bytes = n, at = os.clock()}

-- Packet values are only logged through this: length-capped, control and high bytes replaced.
local function short(v, n)
  return (tostring(v):sub(1, n or 40):gsub("[%c\128-\255]", "?"))
end

local function note_drop(reason, from_pid, detail, detail_len)
  local n = (M._drop_counts[reason] or 0) + 1
  M._drop_counts[reason] = n
  if n <= DROP_LOG_FIRST or n % DROP_LOG_EVERY == 0 then
    log.info("DROPPED packet from P%s: %s (%s) #%d", short(from_pid), reason,
      short(detail, detail_len), n)
  end
end

local function is_peer_pid(pid)
  return type(pid) == "number" and pid >= 1 and pid == math.floor(pid)
    and pid ~= M.local_player_id and M.connected_players[pid] == true
end

local function from_host(from_pid)
  return not M.is_host and from_pid == HOST_PID
end

local function is_cmd_type(t)
  return type(t) == "string" and #t <= MAX_CMD_TYPE_LEN and t:match("^[%a_][%w_]*$") ~= nil
end

-- Peer watch: no transport reports a gone peer, so every side sends `alive` and watches for silence.

local ALIVE_ACTION = "alive"
local SNAP_ACTION = "snap"
local UNRELIABLE_CHANNEL = 1   -- transport.UNRELIABLE_CHANNEL (receive_all's from_channel)
M.ALIVE_INTERVAL_S = 1.0  -- one small reliable packet a second per peer
M.PEER_SILENCE_S = 20     -- Steam's own v1 timeout is ~18 s; VM level loads showed <= 3 s gaps
M.OWN_STALL_S = 5         -- an update gap this long on our own side restarts the clocks
M.MOVE_NET_MAX_S = 90     -- a move with no move_end: one line, result=unended, no counts
M._move_net = nil

M._peer_heard = {}        -- pid -> wall_now() of the last packet from that peer
M._peer_silent = {}       -- pid -> true once its silence was reported (until heard again)
M._alive_sent_at = nil    -- wall_now() of our last alive packet
M._ping_failed = false    -- a ping step failed this session (one error line)
M._hop_failed = false     -- a hop status step failed this session (same)
M._watch_armed = false    -- lobby_ready was on at the last watch step
M._watch_last_at = nil    -- wall_now() of the last watch step
M._host_left_to_map = false  -- joiner: go to the map once a level is up and settled
M._host_left_notice = false  -- joiner: show "Host left the game" once a screen has settled
M._rejoin_away = {}

function M.reset_peer_watch()
  M._peer_heard = {}
  M._peer_silent = {}
  M._rejoin_away = {}
  M._lobby_pick_n = 0   -- this session's pick changes
  M.host_level_notice = nil   -- joiner
  M._host_in_level_info = 0
  M._alive_sent_at = nil
  M._watch_armed = false
  ping.reset()   -- no value from the last session
  pcall(function() require("mod.net.give_gold").reset() end)   -- rate buckets
  hop_status.reset()   -- nobody's Onward check carries over
  M._hop_failed = false
  M._ping_failed = false
  M._thunder_failed = false
  local ok, err = pcall(function() require("mod.net.thunder_link").reset_session() end)
  if not ok then log.error("[THUNDER] session reset failed: %s", short(err, 120)) end
end

local function restart_peer_clocks(now)
  for pid in pairs(M._peer_heard) do M._peer_heard[pid] = now end
end

local function note_peer_heard(pid)
  if M._peer_silent[pid] then
    M._peer_silent[pid] = nil
    log.info("[PEER_WATCH] P%d heard again", pid)
    pcall(M._rebal_peer_back, pid)   -- its seat back, wallet 0
  end
  local now = wall_now()
  local mv = M._move_net   -- the gap since this peer's last packet
  local at = M._peer_heard[pid]   -- (silence before move_begin is not the move's)
  if mv and at and now - math.max(at, mv.t0) > mv.silent then
    mv.silent = now - math.max(at, mv.t0)
  end
  M._peer_heard[pid] = now
end

function M._move_silence(mv, now)
  for pid, at in pairs(M._peer_heard) do
    local d = now - math.max(at, mv.t0)
    if M.connected_players[pid] == true and d > mv.silent then mv.silent = d end
  end
end

function M.move_begin(from, to)
  local now = wall_now()
  M._move_net = {route = short(from, 8) .. "->" .. short(to, 8), t0 = now, last = now,
    frames = 0, gap = 0, sent = 0, got = 0, silent = 0, stalls = 0, reports = 0}
end

function M.move_end(result)
  local mv = M._move_net
  if not mv then return end
  M._move_net = nil
  if result == nil then return end
  local now = wall_now()
  if now - mv.last > mv.gap then mv.gap = now - mv.last end
  M._move_silence(mv, now)
  log.info("[NET MOVE] %s: frames=%d longest_gap_ms=%.0f alive_sent=%d alive_got=%d"
    .. " peer_silent_max_ms=%.0f stall_restarts=%d silent_reports=%d result=%s", mv.route,
    mv.frames, mv.gap * 1000, mv.sent, mv.got, mv.silent * 1000, mv.stalls, mv.reports,
    short(result or "none", 12))
end

function M._move_frame(mv, now)
  if now - mv.t0 > M.MOVE_NET_MAX_S then
    M._move_net = nil
    log.info("[NET MOVE] %s: result=unended (no move_end in %d s; no counts)", mv.route,
      M.MOVE_NET_MAX_S)
    return
  end
  mv.frames = mv.frames + 1
  if now - mv.last > mv.gap then mv.gap = now - mv.last end
  mv.last = now
end

-- No transport drops a gone peer, so sending on would log a send failure every second.
local function all_heard_silent()
  local any = false
  for pid in pairs(M._peer_heard) do
    if not M._peer_silent[pid] then return false end
    any = true
  end
  return any
end

local function send_alive(now)
  if not M.lobby_ready or not transport or not transport.send then return end
  if all_heard_silent() then return end
  if M._alive_sent_at and now - M._alive_sent_at >= 0
      and now - M._alive_sent_at < M.ALIVE_INTERVAL_S then
    return
  end
  M._alive_sent_at = now
  local ok, err = pcall(function()
    transport.send(protocol.encode({action = ALIVE_ACTION, pid = M.local_player_id}))
  end)
  if not ok then log.debug("[PEER_WATCH] alive send failed: %s", short(err, 120)) end
  local mv = M._move_net
  if ok and mv then mv.sent = mv.sent + 1 end
end

local function get_game_gui()
  return package.loaded["all-desktop.game_gui"] or package.loaded["game_gui"]
end

local function set_player_message(text)
  rawset(_G, "_mp_last_ping", text)
  rawset(_G, "_mp_last_ping_frame", rawget(_G, "_mp_frame") or 0)
end

-- The overlay hides its status box during levels and screen changes, so re-stamp once settled.
local function show_host_left_notice()
  if not M._host_left_notice then return end
  local gg = get_game_gui()
  if type(gg) == "table" and gg.game then return end
  local d = package.loaded["director"]
  if type(d) ~= "table" or d.next_item_name or d.queued_item or d.queue_unload_item then
    return
  end
  local ai = d.active_item
  if type(ai) ~= "table" or ai.item_name == "game" or ai.item_name == "comics" then return end
  M._host_left_notice = false
  set_player_message("Host left the game")
  log.debug("[PEER_WATCH] host left notice shown on %s", short(ai.item_name, 20))
end

local function host_left_to_map()
  if not M._host_left_to_map then return end
  local d = package.loaded["director"]
  local ai = type(d) == "table" and d.active_item or nil
  if type(ai) ~= "table" or d.next_item_name ~= nil or d.queued_item ~= nil then return end
  M._host_left_to_map = false
  if ai.item_name ~= "game" then return end
  local game_gui = get_game_gui()
  if type(game_gui) ~= "table" then return end
  log.info("[PEER_WATCH] host left: leaving the level for the map")
  rawset(_G, "_mp_reset_hooks_pending", true)
  pcall(pause_sync.reset)
  rawset(_G, "_mp_quit_executing", true)
  local ok, err = pcall(function()
    if game_gui._mp_original_go_to_map then
      game_gui._mp_original_go_to_map(game_gui)
    elseif game_gui.go_to_map then
      game_gui:go_to_map()
    end
  end)
  rawset(_G, "_mp_quit_executing", false)
  if not ok then log.error("[PEER_WATCH] go to map failed: %s", short(err, 120)) end
end

local function on_host_left(silent_s)
  log.info("[PEER_WATCH] host left: no packet from P%d for %d s", HOST_PID,
    math.floor(silent_s))
  set_player_message("Host left the game")
  local ok, err = pcall(function() require("mod.ui.lobby").disconnect() end)
  if not ok then log.error("[PEER_WATCH] lobby disconnect failed: %s", short(err, 120)) end
  if M.enabled or M.lobby_ready then M.disconnect() end
  M._host_left_to_map = true
  M._host_left_notice = true   -- after the disconnect: init_with_transport clears it
  host_left_to_map()
end

local function on_peer_silent(pid, silent_s)
  if M.is_host then
    log.info("[PEER_WATCH] P%d silent for %d s; the host plays on", pid, math.floor(silent_s))
    log.info("[PEER_WATCH] P%d seat kept", pid)
    local ok, err = pcall(vote.peer_left)
    if not ok then log.error("VOTE peer_left failed: %s", short(err, 160)) end
    local l_ok, l_err = pcall(M._rebal_peer_left, pid)
    if not l_ok then log.error("[GOLD_LEAVER] split failed: %s", short(l_err, 160)) end
  elseif pid == HOST_PID then
    pcall(function()
      local gg = get_game_gui()
      local st = gg and gg.game and gg.game.store
      if st then require("mod.net.shop_item").note_zero_gems(st, "disconnect") end
    end)
    on_host_left(silent_s)
  end
end

local function watch_peers(now)
  local last = M._watch_last_at
  M._watch_last_at = now
  if not M.lobby_ready then
    M._watch_armed = false
    return
  end
  if not M._watch_armed then
    M._watch_armed = true
    restart_peer_clocks(now)
    return
  end
  if last and now - last >= M.OWN_STALL_S then
    log.info("[PEER_WATCH] own update gap of %d s; peer clocks restarted", math.floor(now - last))
    local mv = M._move_net
    if mv then mv.stalls = mv.stalls + 1 end
    restart_peer_clocks(now)
    return
  end
  for pid, at in pairs(M._peer_heard) do
    if not M._peer_silent[pid] and M.connected_players[pid] == true
        and now - at >= M.PEER_SILENCE_S then
      M._peer_silent[pid] = true
      local mv = M._move_net
      if mv then mv.reports = mv.reports + 1 end
      on_peer_silent(pid, now - at)
      if not M.lobby_ready then return end   -- the joiner just disconnected
    end
  end
end

function M.update_peer_watch()
  local now = wall_now()
  send_alive(now)
  -- Before watch_peers, whose own-stall branch restarts the clocks.
  if M._move_net then M._move_silence(M._move_net, now) end
  watch_peers(now)
  if M.lobby_ready then   -- rtt pings, shared_state.ping_ms
    local ok, err = pcall(ping.update, now, M, transport)
    if not ok then
      local out = M._ping_failed and log.debug or log.error
      M._ping_failed = true
      out("[PING] step failed: %s", short(err, 120))
    end
    ok, err = pcall(hop_status.update, now, M, transport)
    if not ok then
      local out = M._hop_failed and log.debug or log.error
      M._hop_failed = true
      out("[HOP] status step failed: %s", short(err, 120))
    end
    local mh = package.loaded["mod.main_hook"]
    if not (type(mh) == "table" and mh.in_game == true) then
      ok, err = pcall(M._thunder_step, now)
      if not ok then
        local out = M._thunder_failed and log.debug or log.error
        M._thunder_failed = true
        out("[THUNDER] lobby step failed: %s", short(err, 120))
      end
    end
  end
  host_left_to_map()
  show_host_left_notice()
end

function M.handle_packet(packet)
  if type(packet) ~= "table" then
    note_drop("not an object", nil, type(packet))
    return
  end
  local from_pid = packet.from_pid
  if not is_peer_pid(from_pid) then
    note_drop("sender is not a connected peer", from_pid, packet.action)
    return
  end
  local action = packet.action
  -- The unreliable channel carries snapshot parts and nothing else.
  if (packet.from_channel == UNRELIABLE_CHANNEL) ~= (action == SNAP_ACTION) then
    note_drop("wrong channel", from_pid, action)
    return
  end
  note_peer_heard(from_pid)   -- any packet from a connected peer

  if action == ALIVE_ACTION then
    log.debug("[PEER_WATCH] alive from P%d", from_pid)
    local mv = M._move_net
    if mv then mv.got = mv.got + 1 end
  elseif action == "tick_cmds" then
    M.handle_tick_cmds(packet)
  elseif action == "test_ping" then
    M.handle_test_ping(packet)
  elseif action == "game_cmd" then
    M.handle_game_cmd(packet)
  elseif action == "debug_logs" then
    M.handle_debug_logs(packet)
  elseif action == SNAP_ACTION then
    M.handle_snap(packet)
  elseif type(action) == "string" and ping.ACTIONS[action] then
    ping.handle(packet, wall_now(), M, transport)   -- rtt_ping/pong/all
  elseif type(action) == "string" and hop_status.ACTIONS[action] then
    hop_status.handle(packet, wall_now(), M)   -- hop_report/hop_relay
  elseif type(action) == "string" and LEGACY_RELAY_ACTIONS[action] then
    note_drop("relay action from a peer", from_pid, action)
  else
    note_drop("unknown action", from_pid, action)
  end
end

-- Never relayed; a lost part is not re-requested (the tick_cmds ack moves the host baseline).
function M.handle_snap(packet)
  local from_pid = packet.from_pid
  if not from_host(from_pid) then
    note_drop("snap from a non-host", from_pid, "")
    return
  end
  if type(packet.b) ~= "table" then
    note_drop("snap body not an object", from_pid, type(packet.b))
    return
  end
  host_authority.receive_snapshot(packet.b)
end

function M.send_snap(part)
  if not M.is_host or not M.lobby_ready then return nil end
  local data = protocol.encode({action = SNAP_ACTION, b = part})
  if not transport.send_unreliable(data) then return nil end
  return #data
end

function M.handle_test_ping(packet)
  local from_pid = packet.from_pid
  local now = os.clock()
  local last = M._last_test_ping[from_pid]
  if last and now - last >= 0 and now - last < TEST_PING_MIN_GAP_S then
    note_drop("test_ping rate", from_pid, "")
    return
  end
  M._last_test_ping[from_pid] = now
  local msg = "PING from P" .. tostring(from_pid) .. "!"
  log.info("Received test ping: %s", msg)
  rawset(_G, "_mp_last_ping", msg)
  rawset(_G, "_mp_last_ping_frame", rawget(_G, "_mp_frame") or 0)
end

function M.send_test_ping()
  if not M.lobby_ready then return false end
  local packet = { action = "test_ping", pid = M.local_player_id, ts = os.time() }
  transport.send(protocol.encode(packet))
  rawset(_G, "_mp_last_ping", "PING sent from P" .. tostring(M.local_player_id))
  rawset(_G, "_mp_last_ping_frame", rawget(_G, "_mp_frame") or 0)
  return true
end

-- Untrusted peer text: capped per packet and per second, sanitized, over-budget packets dropped whole.
function M.handle_debug_logs(packet)
  local from_pid = packet.from_pid
  local entries = packet.entries
  if type(entries) ~= "table" then
    note_drop("debug_logs entries not a list", from_pid, type(entries))
    return
  end
  local clean, bytes = {}, 0
  for i = 1, math.min(#entries, PEER_LOG_MAX_ENTRIES) do
    local e = entries[i]
    if type(e) == "string" then
      e = e:sub(1, PEER_LOG_MAX_ENTRY_LEN):gsub("[%c\128-\255]", " ")
      clean[#clean + 1] = e
      bytes = bytes + #e + PEER_LOG_LINE_BYTES
    end
  end
  if #clean == 0 then return end

  local now = os.clock()
  local b = M._peer_log_budget[from_pid]
  if not b then
    b = {bytes = PEER_LOG_BURST_BYTES, at = now}
    M._peer_log_budget[from_pid] = b
  end
  local refill = (now - b.at) * PEER_LOG_BYTES_PER_S
  if refill > 0 then b.bytes = math.min(PEER_LOG_BURST_BYTES, b.bytes + refill) end
  b.at = now
  if bytes > b.bytes then
    note_drop("debug_logs over byte budget", from_pid, bytes)
    return
  end
  b.bytes = b.bytes - bytes
  require("mod.logger").write_peer_log(clean, from_pid)
end

-- SIMPLE: relayed unchanged into tick sync. COMPLEX: the host's handler runs first, then queues the result.

local HOST_AUTHORITY_SIMPLE = {
  build_tower = true,
  sell_tower = true,
  call_wave = true,
  set_rally = true,
  upgrade_power = true,
  buy_attack = true,
  set_tower_point = true,
  start_battle = true,
  quit_level = true,
  tap = true,   -- a click on J.T.'s ice or body; rebuilt and capped (tap_admit)
}

local HOST_AUTHORITY_COMPLEX = {
  use_power_1 = true,
  use_power_2 = true,
  use_power_3 = true,
  move_hero = true,
  buy_soldier = true,
  give_gold = true,
  use_shop_item = true,
}

-- COMPLEX handlers run on arrival and a refusal queues nothing, so the queue cap doesn't bound them.
-- No boundary runs while paused, so the counts also reset after COMPLEX_REQ_WINDOW_S of wall time.
M.COMPLEX_REQ_CAPS = {
  buy_soldier = 4, move_hero = 8, use_power_1 = 2, use_power_2 = 2, use_power_3 = 2,
  give_gold = 2, set_rally = 4,
  use_shop_item = 2, shop_bag_decl = 2,
}
local COMPLEX_REQ_WINDOW_S = 0.1   -- one boundary at 60 ticks a second
M._complex_reqs = {}   -- pid -> {cmd_type = requests since the last boundary}
M._complex_reqs_at = nil   -- wall time _complex_reqs last started over
M._req_stats = new_req_stats()

local function complex_request_admit(cmd_type, pid)
  local now, at = wall_now(), M._complex_reqs_at
  if type(at) ~= "number" or now < at or now - at >= COMPLEX_REQ_WINDOW_S then
    M._complex_reqs, M._complex_reqs_at = {}, now
  end
  local per = M._complex_reqs[pid]
  if not per then
    per = {}
    M._complex_reqs[pid] = per
  end
  local n = (per[cmd_type] or 0) + 1
  per[cmd_type] = n
  local st = M._req_stats.types[cmd_type]
  if not st then
    st = { run = 0, capped = 0 }
    M._req_stats.types[cmd_type] = st
  end
  local cap = M.COMPLEX_REQ_CAPS[cmd_type]
  if cap and n > cap then
    st.capped = st.capped + 1
    log.debug("[REQ_CAP] dropped %s from P%d: request %d this boundary, cap %d", cmd_type,
      pid, n, cap)
    return false
  end
  st.run = st.run + 1
  return true
end

local function is_host_authority(cmd_type)
  return HOST_AUTHORITY_SIMPLE[cmd_type] or HOST_AUTHORITY_COMPLEX[cmd_type]
end

-- Only the host sends these (and any _confirmed cmd_data); a client applies them from the host alone.
local HOST_ONLY_CMDS = {
  host_state = true, host_corrections = true, host_spawns = true,
  combat_events = true, host_buff = true, host_aura = true, target_sync = true,
  heroes_in = true, session_state = true,
  mp_victory = true, hero_path = true, start_battle = true,
  spend_refused = true, snap = true,
  vote_state = true, restart_level = true,
  host_in_level = true,
  roster = true,   -- the host's seats (roster_sync.CMD)
  rebal_leaver_split = true, rebal_rejoin_wallet = true,
  shop_gem_award = true, shop_midas_pay = true,
}

-- High-rate immediate types log at debug: info lines are also sent to the peer.
local DEBUG_LOG_CMDS = { host_buff = true, cursor = true, client_diag = true }

-- Types command_exec.execute handles inline, outside its _handlers table.
M.EXEC_INLINE_CMDS = {
  cursor = true, hero_select = true, heroes_in = true, mp_ready = true,
  client_diag = true, host_state = true, host_spawns = true, target_sync = true,
  combat_events = true, host_buff = true, host_aura = true, mp_victory = true,
  host_corrections = true, hero_path = true, level_loaded = true, session_state = true,
  start_refused = true,
}

M.CLIENT_IMMEDIATE_CMDS = {
  cursor = true, hero_select = true, mp_ready = true, client_diag = true,
  level_loaded = true, level_info = true, ready_to_start = true,
  start_refused = true,
}

-- Joiner to host only, immediate, never relayed or run on the sender.
M.START_REFUSED = "start_refused"
M.START_REFUSED_WHY = { level = true, hero = true, journey = true, screen = true }
M.START_REFUSED_MAX_ROUND = 2147483647   -- command_exec MAX_ROUND_ID
M.START_REFUSED_MAX_LEVEL = 99           -- command_exec MAX_LEVEL_IDX
M._start_refused_logged = {}             -- round_id -> true: one info line a round
M.START_REFUSED_INFO_MAX = 8             -- such info lines a level (so the memo stays small)
M._start_refused_info = 0

function M.start_refused_clean(d)
  if type(d) ~= "table" then return nil, "body" end
  local r, idx, c, why = d.round_id, d.level_idx, d.campaign, d.why
  if type(r) ~= "number" or r ~= math.floor(r) or r < 1 or r > M.START_REFUSED_MAX_ROUND then
    return nil, "round_id"
  end
  if type(idx) ~= "number" or idx ~= math.floor(idx) or idx < 1
      or idx > M.START_REFUSED_MAX_LEVEL then
    return nil, "level_idx"
  end
  local ok, fj = pcall(require, "mod.coop.fuse_journey")
  local names = ok and type(fj) == "table" and type(fj.CAMPAIGN_NAMES) == "table"
    and fj.CAMPAIGN_NAMES or nil
  if type(c) ~= "string" or names == nil or rawget(names, c) == nil then
    return nil, "campaign"
  end
  if type(why) ~= "string" or M.START_REFUSED_WHY[why] ~= true then return nil, "why" end
  return { round_id = r, level_idx = idx, campaign = c, why = why }
end

local function has_cmd_handler(cmd_type)
  if M.EXEC_INLINE_CMDS[cmd_type] then return true end
  local handlers = type(command_exec) == "table" and rawget(command_exec, "_handlers")
  return type(handlers) == "table" and handlers[cmd_type] ~= nil
end

local CMD_INFO_PER_S = 20
M._cmd_log = {}   -- pid -> {at, n, cut}

local function cmd_log_admit(pid)
  local now = wall_now()
  local w = M._cmd_log[pid]
  if w == nil or now - w.at >= 1 or now < w.at then
    if w ~= nil and w.cut > 0 then
      log.info("Received game commands from P%s over %d/s: %d went to debug",
          tostring(pid), CMD_INFO_PER_S, w.cut)
    end
    w = {at = now, n = 0, cut = 0}
    M._cmd_log[pid] = w
  end
  w.n = w.n + 1
  if w.n <= CMD_INFO_PER_S then return true end
  w.cut = w.cut + 1
  return false
end

local MAX_QUEUED_CLIENT_CMDS = 64

-- The per-tick relay total is a quarter of the 8 KB Steam read buffer.
local MAX_RELAY_CMD_BYTES = 512
local MAX_RELAY_TICK_BYTES = 2048
M._relay_bytes, M._relay_list = 0, nil  -- bytes taken; the local_commands they went into
-- Per sender, so one joiner's flood can't take the whole budget from the others.
M._relay_bytes_by_pid, M._relay_cmds_by_pid = {}, {}

function M._relay_share(total, floor)
  local n = 0
  for pid, on in pairs(M.connected_players) do
    if on == true and pid ~= M.local_player_id then n = n + 1 end
  end
  return math.max(floor, math.floor(total / math.max(1, n)))
end

-- Stops once the count passes limit, so a flood never pays for a full encode.
local function encodes_over(v, limit)
  local n = 0
  local function walk(x)
    local t = type(x)
    if t == "string" then
      n = n + #x + 2
    elseif t == "number" then
      n = n + #tostring(x)
    elseif t == "boolean" then
      n = n + (x and 4 or 5)
    elseif t == "table" then
      n = n + 2
      local first = true
      for k, val in pairs(x) do
        if not first then n = n + 1 end
        first = false
        if type(k) == "string" then n = n + #k + 3 end
        if n > limit then return end
        walk(val)
        if n > limit then return end
      end
    else
      n = n + 4
    end
  end
  walk(v)
  return n > limit
end

local function relay_bytes_admit(cmd_type, cmd_data, from_pid)
  -- A new local_commands table means a new net tick.
  if M._relay_list ~= M.local_commands then
    M._relay_bytes, M._relay_list = 0, M.local_commands
    M._relay_bytes_by_pid, M._relay_cmds_by_pid = {}, {}
  end
  local pid_cmds = M._relay_cmds_by_pid[from_pid] or 0
  if pid_cmds >= M._relay_share(MAX_QUEUED_CLIENT_CMDS, 1) then
    note_drop("client request queue full: sender share", from_pid, pid_cmds)
    return false
  end
  if encodes_over(cmd_data, MAX_RELAY_CMD_BYTES) then
    note_drop("client request too large", from_pid, "> " .. MAX_RELAY_CMD_BYTES)
    return false
  end
  local bytes = #protocol.encode({cmd_type = cmd_type, cmd_data = cmd_data, pid = from_pid}) + 1
  if bytes > MAX_RELAY_CMD_BYTES then
    note_drop("client request too large", from_pid, bytes)
    return false
  end
  if M._relay_bytes + bytes > MAX_RELAY_TICK_BYTES then
    note_drop("client request bytes full", from_pid, M._relay_bytes)
    return false
  end
  local pid_bytes = M._relay_bytes_by_pid[from_pid] or 0
  if pid_bytes + bytes > M._relay_share(MAX_RELAY_TICK_BYTES, MAX_RELAY_CMD_BYTES) then
    note_drop("client request bytes full: sender share", from_pid, pid_bytes)
    return false
  end
  M._relay_bytes = M._relay_bytes + bytes
  M._relay_bytes_by_pid[from_pid] = pid_bytes + bytes
  M._relay_cmds_by_pid[from_pid] = pid_cmds + 1
  return true
end

local function host_level_running()
  local main_hook_ref = package.loaded["mod.main_hook"]
  return type(main_hook_ref) ~= "table" or main_hook_ref.in_game == true
end

local TICK_SYNCED_COMMANDS = {
  hero_path = true,
}

-- No net tick boundary runs while paused, so pause control travels as immediate packets.
local PAUSE_CONTROL = {
  pause = true,
  start_countdown = true,
  resume = true,
}

-- Play lock: client gameplay commands before every hero is in are dropped before relay.
M._heroes_in_gate_logged = false

-- Issued only by the host after a passed vote; a joiner's own are dropped.
local VOTED_CMDS = { call_wave = true, quit_level = true }

local function host_drops_client_cmd(cmd_type, from_pid)
  if not M.is_host then return false end
  if VOTED_CMDS[cmd_type] and tonumber(from_pid) ~= M.local_player_id then
    vote.note_raw_drop(cmd_type, from_pid)
    return true, "vote"
  end
  local seal = package.loaded["mod.net.power_seal"]
  if seal and M.store then
    local ok, slot = pcall(seal.refusal, cmd_type, M.store)
    if ok and slot then return true, "seal" end
  end
  local fn = command_exec and command_exec.host_drops_before_heroes_in
  if type(fn) ~= "function" then
    if not M._heroes_in_gate_logged then
      M._heroes_in_gate_logged = true
      log.error("[PLAY_LOCK] command_exec.host_drops_before_heroes_in missing; client commands not gated")
    end
    return false
  end
  -- A number, so the check's %d log line cannot throw and wave the command through.
  local ok, drop = pcall(fn, cmd_type, tonumber(from_pid) or 0)
  if not ok then
    if not M._heroes_in_gate_logged then
      M._heroes_in_gate_logged = true
      log.error("[PLAY_LOCK] heroes-in check failed (%s); client commands not gated", tostring(drop))
    end
    return false
  end
  return drop == true
end

-- A sealed power request is refused back so the caster's button resets instead of losing the cooldown.
M._seal_reply = {nt = -1, pids = {}}
local SEAL_REPLY_TYPES = {use_power_1 = true, use_power_2 = true, use_power_3 = true}
local function seal_refused_reply(cmd_type, from_pid)
  if not SEAL_REPLY_TYPES[cmd_type] then return end
  local pid = tonumber(from_pid)
  if not pid or pid == M.local_player_id then return end
  local r = M._seal_reply
  if r.nt ~= M.current_net_tick then r.nt, r.pids = M.current_net_tick, {} end
  if r.pids[pid] or #M.local_commands >= MAX_QUEUED_CLIENT_CMDS then return end
  r.pids[pid] = true
  M.send_game_command(cmd_type, {from_pid = pid, refused = true, _confirmed = true})
end

-- Legacy numeric commands run unchecked, so they are never queued or taken from tick_cmds.
local LEGACY_LOCK_TYPES = {
  [1] = "build_tower", [2] = "build_tower", [3] = "sell_tower", [4] = "upgrade_power",
  [5] = "set_rally", [6] = "move_hero", [7] = "call_wave", [8] = "use_power_1",
  [9] = "use_power_2", [10] = "use_power_3",
}

-- NET_TICK_WINDOW also bounds pending_ticks: a future key stays until we pass it.
local NET_TICK_WINDOW = 3000      -- net ticks either side (10 min at 5 per s)
M.MAX_PARKED_CMD_TICKS = 512      -- future net ticks whose commands may park
local HASH_LIMIT = 2147483648     -- 2^31; sync_check hashes are mod 2^31 - 1
local MAX_TICK_CMDS = 128         -- host relays at most 64 client requests per tick

local function is_whole(v)
  return type(v) == "number" and v == math.floor(v)
end

-- On M, like the other tap helpers: the main chunk is at LuaJIT's 200-local cap.
function M._tap_effect_ok(d)
  if type(d) ~= "table" then return true end
  if d.obj == M.TAP_DRAGON_GOLD then
    if not (d.dg == 0 or d.dg == 1) then return false end
  elseif d.dg ~= nil then
    return false
  end
  if d.obj == M.TAP_SIMON then
    if not M._simon_seq_ok(d.sq) then return false end
  elseif d.sq ~= nil then
    return false
  end
  local r = d.r
  if d.obj == M.TAP_CRYSTAL then
    return is_whole(r) and r >= 1 and r <= M.CRYSTAL_EFFECTS
  end
  return r == nil
end

local function is_tick_cmd(cmd)
  if type(cmd) ~= "table" then return false end
  if cmd.cmd_type == M.TAP_CMD and not M._tap_effect_ok(cmd.cmd_data) then
    log.debug("[CRYSTAL] dropped a tap with a bad effect index, sequence or verdict (%s)",
      short(type(cmd.cmd_data) == "table" and cmd.cmd_data.r or nil, 12))
    return false
  end
  local pid = cmd.pid
  if not is_whole(pid) or pid < 1 or pid > M.MAX_PLAYERS then return false end
  if cmd.cmd_type == nil then
    log.debug("[TICK_CMDS] dropped a legacy entry with no cmd_type (type=%s)", short(cmd.type))
    return false
  end
  return is_cmd_type(cmd.cmd_type) and (cmd.cmd_data == nil or type(cmd.cmd_data) == "table")
end

-- Checked where commands are used, because the lock can start after a command was queued.
local function host_filter_locked_cmds(cmds, from_pid, keep_own_results)
  if not M.is_host or type(cmds) ~= "table" or #cmds == 0 then return cmds end
  local kept = {}
  for _, cmd in ipairs(cmds) do
    local t = type(cmd) == "table" and (cmd.cmd_type or LEGACY_LOCK_TYPES[cmd.type]) or nil
    local own_result = keep_own_results and t ~= nil and cmd.pid == M.local_player_id
        and (t == "hero_path" or (HOST_AUTHORITY_COMPLEX[t]
          and type(cmd.cmd_data) == "table" and cmd.cmd_data._confirmed == true))
    if own_result or not (t and host_drops_client_cmd(t, cmd.pid or from_pid)) then
      kept[#kept + 1] = cmd
    end
  end
  return kept
end

-- A tap sets ui.clicked on one machine only, so it is sent and run on every side at one boundary.
-- The host queues only a copy rebuilt from the checked field, never the peer's table.
M.TAP_CMD = "tap"
M.TAP_VEZNAN_TRAPS = true
M.TAP_MAX_PER_TARGET = 3
M.TAP_MAX_KEYS_PER_PID = 16
M.TAP_HOLDER_MAX_LEN = 16
M.TAP_HOLDER_MAX_NUMBER = 1000000
M.TAP_MAX_BOSS_ID = 99999
M.TAP_OBJ_MAX_LEN = 64      -- command_exec MAX_NAME_LEN
M.TAP_OBJ_MAX_N = 16        -- command_exec TAP.OBJ_MAX_N
-- Each side's script would roll its own crystal effect; the host rolls once and the tap carries it as `r`.
M.TAP_CRYSTAL = "crystal_arcane"
M.CRYSTAL_EFFECTS = 3
M.CRYSTAL_EFFECT_NAMES = { "lightning", "freeze", "buff" }
M._crystal_unrouted = 0    -- crystal rolls with no tap index, per level
-- Each side rolls its own simon sequence, so the host's rides each gnome tap as `sq`.
M.TAP_SIMON = "simon_gnome_mushrooom_glow"   -- the game's spelling (GT3:21170)
M.SIMON_CONTROLLER = "simon_controller"
M.SIMON_COLOURS = 4
M.SIMON_MAX_SEQ = 64      -- 4 + one a win; the achievement is at 9 (GT3:21111)
M.SIMON_LOG_MAX = 30      -- [SIMON] info lines per level, then debug
M._simon_log_n = 0
-- Host-spawned objects: a tap names one by its shared host id, not by rank.
M.TAP_OBJ_BY_ID = {
  decal_river_object_hobbit = true, decal_river_object_barrel = true,
  decal_river_object_chest = true, decal_river_object_wilson = true,
  decal_river_object_submarine = true,
  enemy_sheep_ground = true, enemy_sheep_fly = true,
}
M.TAP_OBJ_MAX_ID = 2147483647   -- command_exec MAX_ENTITY_ID
-- Each side's dragon wakes on its own random, so the host judges the steal window and stamps `dg`.
-- At most one steal per flight: a stamped 1 stays outstanding for DRAGON_STAMP_HOLD ticks.
M.TAP_DRAGON_GOLD = "button_steal_dragon_gold"
M.DRAGON_STAMP_HOLD = 2 * M.NET_TICK_INTERVAL + 2
M.DRAGON_LOG_MAX = 30   -- [DRAGON] info lines per button (per level), then debug
M._tap_per_key = {}     -- target key -> taps queued since the last boundary
M._tap_keys = {}        -- pid -> {key = true} named since the last boundary
M._tap_key_n = {}       -- pid -> distinct keys named since the last boundary
M._tap_stats = new_tap_stats()   -- per level attempt, see log_tap_total

local function tap_holder_ok(v)
  if type(v) == "string" then
    return #v >= 1 and #v <= M.TAP_HOLDER_MAX_LEN and v:match("^[%w_]+$") ~= nil
  end
  return is_whole(v) and v >= 0 and v <= M.TAP_HOLDER_MAX_NUMBER
end

local function tap_rebuild(cmd_data)
  if type(cmd_data) ~= "table" then return nil, "tap not an object" end
  -- r, sq and dg are the host's alone: no sender sets them.
  if cmd_data.r ~= nil then return nil, "tap carries an effect index" end
  if cmd_data.sq ~= nil then return nil, "tap carries a sequence" end
  if cmd_data.dg ~= nil then return nil, "tap carries a steal verdict" end
  local h, b, o = cmd_data.holder_id, cmd_data.boss_id, cmd_data.obj
  local fields = (h ~= nil and 1 or 0) + (b ~= nil and 1 or 0) + (o ~= nil and 1 or 0)
  if fields ~= 1 then return nil, "tap needs one target field" end
  if h ~= nil then
    if not tap_holder_ok(h) then return nil, "tap bad holder_id" end
    return { holder_id = h }, "h:" .. tostring(h)
  end
  if o ~= nil then
    local n = cmd_data.n
    if not (type(o) == "string" and #o <= M.TAP_OBJ_MAX_LEN and o:match("^[%a_][%w_]*$")) then
      return nil, "tap bad obj"
    end
    local top = M.TAP_OBJ_BY_ID[o] and M.TAP_OBJ_MAX_ID or M.TAP_OBJ_MAX_N
    if not (is_whole(n) and n >= 1 and n <= top) then return nil, "tap bad n" end
    return { obj = o, n = n }, "o:" .. o .. ":" .. tostring(n)
  end
  if not (is_whole(b) and b >= 1 and b <= M.TAP_MAX_BOSS_ID) then
    return nil, "tap bad boss_id"
  end
  return { boss_id = b }, "b:" .. tostring(b)
end

-- Fails open: the receivers run the full check anyway, and an honest tap must never be lost.
local function tap_target_absent(clean)
  if clean.boss_id == nil and clean.obj == nil then return false end
  local st = M._tap_stats
  local f = type(command_exec) == "table" and command_exec.tap_target_here
  if type(f) ~= "function" then
    st.unchecked = st.unchecked + 1
    return false
  end
  local ok, here = pcall(f, clean)
  if not ok or type(here) ~= "boolean" then
    st.unchecked = st.unchecked + 1
    return false
  end
  return here == false
end

function M._host_crystal_roll()
  local U, E = package.loaded["utils"], package.loaded["entity_db"]
  if type(U) ~= "table" or type(E) ~= "table" or type(E.get_template) ~= "function" then
    return nil
  end
  local tpl = E:get_template(M.TAP_CRYSTAL)
  local list = type(tpl) == "table" and type(tpl.attacks) == "table" and tpl.attacks.list
  if type(list) ~= "table" then return nil end
  local chances = {}
  for i = 1, M.CRYSTAL_EFFECTS do
    local c = type(list[i]) == "table" and list[i].chance
    if type(c) ~= "number" then return nil end
    chances[i] = c
  end
  local roll = U._mp_orig_random_table_idx or U.random_table_idx
  return roll(chances)
end

function M._dragon_button(store)
  if type(store) ~= "table" or type(store.entities) ~= "table" then return nil end
  local b = M._dragon_btn
  if type(b) == "table" and b.id ~= nil and store.entities[b.id] == b then return b end
  M._dragon_btn = nil
  for _, e in pairs(store.entities) do
    if type(e) == "table" and e.template_name == M.TAP_DRAGON_GOLD then
      M._dragon_btn = e
      return e
    end
  end
  return nil
end

-- Writes nothing: the hold starts only once the tap is queued (M._dragon_queued).
function M._host_dragon_verdict(store)
  local b = M._dragon_button(store)
  local d = b and b.dragon
  local tick = type(store) == "table" and store.tick
  if type(d) ~= "table" or d.can_steal_gold ~= true or b.already_stolen == true
      or not is_whole(tick) then
    return 0
  end
  local age = is_whole(b._mp_dg_tick) and tick - b._mp_dg_tick or nil
  if age and age >= 0 and age <= M.DRAGON_STAMP_HOLD then return 0 end
  return 1
end

function M._dragon_queued(cmd_data, pid)
  if type(cmd_data) ~= "table" or cmd_data.obj ~= M.TAP_DRAGON_GOLD
      or cmd_data.dg ~= 1 then
    return
  end
  local store = M.store
  local b = M._dragon_button(store)
  local tick = type(store) == "table" and store.tick
  if not b or not is_whole(tick) then return end
  b._mp_dg_tick = tick
  b._mp_dg_logs = (is_whole(b._mp_dg_logs) and b._mp_dg_logs or 0) + 1
  local write = b._mp_dg_logs <= M.DRAGON_LOG_MAX and log.info or log.debug
  write("[DRAGON] host verdict dg=1 (steal) for P%s's tap at tick %d", tostring(pid), tick)
end

local function tap_admit(cmd_data, pid)
  local st = M._tap_stats
  local clean, key = tap_rebuild(cmd_data)
  if not clean then
    st.bad = st.bad + 1
    note_drop(key, pid, M.TAP_CMD)
    return nil
  end
  local n = M._tap_per_key[key] or 0
  local seen = M._tap_keys[pid]
  if n >= M.TAP_MAX_PER_TARGET
      or (not (seen and seen[key]) and (M._tap_key_n[pid] or 0) >= M.TAP_MAX_KEYS_PER_PID) then
    st.capped = st.capped + 1
    note_drop("tap over the per-boundary cap", pid, key, 20)
    return nil
  end
  if tap_target_absent(clean) then
    st.absent = st.absent + 1
    note_drop("tap target not here", pid, key, 20)
    return nil
  end
  if clean.obj == M.TAP_CRYSTAL then
    local ok, r = pcall(M._host_crystal_roll)
    if not ok or not M._tap_effect_ok({ obj = M.TAP_CRYSTAL, r = r }) then
      st.bad = st.bad + 1
      note_drop("tap crystal roll failed", pid, ok and r or key, 40)
      return nil
    end
    clean.r = r
  end
  if clean.obj == M.TAP_SIMON then
    local ok, sq = pcall(M._host_simon_seq)
    if not ok or not M._simon_seq_ok(sq) then
      st.bad = st.bad + 1
      note_drop("tap simon sequence missing", pid, key, 40)
      return nil
    end
    clean.sq = sq
  end
  if clean.obj == M.TAP_DRAGON_GOLD then
    local ok, dg = pcall(M._host_dragon_verdict, M.store)
    clean.dg = (ok and dg == 1) and 1 or 0
    if clean.dg == 0 then
      log.debug("[DRAGON] host verdict dg=0 for P%s's tap at tick %s%s", tostring(pid),
        tostring(M.store and M.store.tick), ok and "" or " (verdict failed)")
    end
  end
  if not seen then
    seen = {}
    M._tap_keys[pid] = seen
  end
  if not seen[key] then
    seen[key] = true
    M._tap_key_n[pid] = (M._tap_key_n[pid] or 0) + 1
  end
  M._tap_per_key[key] = n + 1
  st.queued = st.queued + 1
  return clean
end

local function tap_counts_reset()
  M._tap_per_key = {}
  M._tap_keys = {}
  M._tap_key_n = {}
end

function M.crystal_take(e, count)
  local r = e._mp_crystal_r
  e._mp_crystal_r = nil
  local tick = M.store and M.store.tick
  local ok, key = pcall(command_exec.tap_for_click, e)
  local n = ok and type(key) == "table" and key.n or nil
  if is_whole(r) and r >= 1 and r <= M.CRYSTAL_EFFECTS and is_whole(count) and r <= count then
    log.info("[CRYSTAL] crystal %s effect %d (%s) at tick %s", tostring(n), r,
      M.CRYSTAL_EFFECT_NAMES[r], tostring(tick))
    return r
  end
  M._crystal_unrouted = M._crystal_unrouted + 1
  if M._crystal_unrouted <= 3 then   -- not per click: error lines reach the peer
    log.error("[CRYSTAL] crystal %s rolled with no host index (r=%s) at tick %s",
      tostring(n), short(r, 12), tostring(tick))
  end
  return nil
end

-- The game never repeats a step, so a sequence with a repeat is forged.
function M._simon_seq_ok(sq)
  if type(sq) ~= "table" then return false end
  local n = #sq
  if not (n >= 1 and n <= M.SIMON_MAX_SEQ) then return false end
  local keys = 0
  for _ in pairs(sq) do
    keys = keys + 1
    if keys > n then return false end
  end
  if keys ~= n then return false end
  for i = 1, n do
    local v = sq[i]
    if not (is_whole(v) and v >= 1 and v <= M.SIMON_COLOURS) then return false end
    if i > 1 and v == sq[i - 1] then return false end
  end
  return true
end

function M._simon_controller(store)
  if type(store) ~= "table" or type(store.entities) ~= "table" then return nil end
  local c = M._simon_ctrl
  if type(c) == "table" and c.id ~= nil and store.entities[c.id] == c then return c end
  M._simon_ctrl = nil
  for _, e in pairs(store.entities) do
    if type(e) == "table" and e.template_name == M.SIMON_CONTROLLER then
      M._simon_ctrl = e
      return e
    end
  end
  return nil
end

function M._simon_text(sq)   -- on M: this chunk is at LuaJIT's 200 locals
  return type(sq) == "table" and table.concat(sq, "-", 1, math.min(#sq, M.SIMON_MAX_SEQ)) or "-"
end

function M._host_simon_seq()
  local c = M._simon_controller(M.store)
  local seq = c and c.seq
  if type(seq) ~= "table" then return nil end
  local copy = {}
  for i = 1, #seq do copy[i] = seq[i] end
  return copy
end

function M.simon_take(e, sq, store)
  local tick = type(store) == "table" and store.tick or nil
  local c = M._simon_controller(store)
  local ok = M._simon_seq_ok(sq)
  M._simon_log_n = M._simon_log_n + 1
  local write = M._simon_log_n <= M.SIMON_LOG_MAX and log.info or log.debug
  if not (c and ok) then
    write("[SIMON] gnome tap at tick %s: sequence not set (%s)", tostring(tick),
      c and "bad sequence" or "no controller")
    return false
  end
  local copy = {}
  for i = 1, #sq do copy[i] = sq[i] end
  local was = c.seq
  c.seq = copy
  c._mp_seq_tick = tick   -- the show starts now (autotest simon op)
  write("[SIMON] gnome tap at tick %s: sequence %s (length %d, was %s)", tostring(tick),
    M._simon_text(copy), #copy, type(was) == "table" and (#was .. " long") or "none")
  return true
end

-- Plot gate: only the clicker's menu enforces plot ownership, so the host drops other players' plot commands.
-- A refused command is dropped with no notice: an honest menu never sends one.
local PLOT_CMDS = {
  build_tower = true, sell_tower = true, upgrade_power = true, buy_attack = true,
  set_rally = true, buy_soldier = true,
}
M._plot_stats = new_plot_stats()   -- per level attempt, see log_plot_total

-- Weak keys: an old level's store goes with its level.
M._shared_towers = setmetatable({}, { __mode = "k" })

-- sys tower_upgrade sells with no check, so this gate is the check.
local function shared_sell_offered(h)
  local store = M.store
  local ents = type(store) == "table" and store.entities
  if type(ents) ~= "table" then return false end
  local c = M._shared_towers[store]
  if not c or c.tick ~= store.tick then
    local map = {}
    for _, e in pairs(ents) do
      local tw = type(e) == "table" and e.tower
      local hid = type(tw) == "table" and tw.holder_id
      if hid ~= nil and map[hid] == nil and ownership.is_shared_plot(hid) then map[hid] = e end
    end
    c = { tick = store.tick, map = map }
    M._shared_towers[store] = c
  end
  local tw = c.map[h] and c.map[h].tower
  if type(tw) ~= "table" or tw.can_be_sold == false then return false end
  local menus = package.loaded["data.tower_menus_data"]
  local by_type = type(menus) == "table" and menus[tw.type]
  local items = type(by_type) == "table" and by_type[tw.level]
  if type(items) ~= "table" then return false end
  for _, item in pairs(items) do
    if type(item) == "table" and item.action == "tw_sell" then return true end
  end
  return false
end

local function plot_admit(cmd_type, cmd_data, pid)
  if not PLOT_CMDS[cmd_type] then return true end
  local ps = M._plot_stats
  local split = ownership.spot_ownership
  local why = (not ownership.enabled and "off")
    or (not ownership.ownership_computed and "not_computed")
    or ((type(split) ~= "table" or next(split) == nil) and "no_plots")
    or nil
  if why then
    ps.unchecked = ps.unchecked + 1
    ps.why[why] = (ps.why[why] or 0) + 1
    return true
  end
  local h = type(cmd_data) == "table" and cmd_data.holder_id or nil
  if h == nil then return true end
  local whose
  if ownership.is_shared_plot(h) then
    if cmd_type ~= "sell_tower" or shared_sell_offered(h) then return true end
    whose = "shared, no sell"
  else
    local owner = ownership.get_spot_owner({ tower = { holder_id = h } })
    if type(owner) ~= "number" or owner == pid then return true end
    whose = "owner P" .. owner
  end
  ps.refused = ps.refused + 1
  ps.types[cmd_type] = (ps.types[cmd_type] or 0) + 1
  local out = ps.refused <= DROP_LOG_FIRST and log.info or log.debug
  out("[PLOT_GATE] refused %s from P%s on plot %s (%s) #%d", cmd_type, tostring(pid),
    short(h, 16), whose, ps.refused)
  return false
end

-- Gold gate: the game checks gold only in the menu and charges a tick later, so the host gates
-- spends at the boundary. Prices come from the game's own data, never from the packet.
local GOLD_REFUSAL_LOG_FIRST = 20   -- refusals logged at info before thinning
local GOLD_REFUSAL_LOG_EVERY = 100  -- then one info line per this many
M._gold_refusals = 0

local function price_or_zero(v)
  if type(v) ~= "number" or v ~= v or v <= 0 or v == math.huge then return 0 end
  return v
end

local function is_live_camp(e, camp_names)
  return camp_names[e.template_name] ~= nil and not e.pending_removal
    and type(e.barrack) == "table" and type(e.barrack.soldiers) == "table"
end

-- The price of a buy_attack this tower holds that its script has not charged yet.
local function attack_pending(e)
  local us = e.user_selection
  local list = type(e.attacks) == "table" and e.attacks.list
  if type(us) ~= "table" or type(list) ~= "table" or e.tower_holder or e.pending_removal then
    return 0
  end
  local attack = us.arg ~= nil and list[us.arg]
  if type(attack) ~= "table" then return 0 end
  if not us.ignore_point and us.new_pos == nil then return 0 end
  return price_or_zero(attack.price)
end

-- One entity scan per boundary. A camp charges only when the soldier leaves the door,
-- so buys taken but not charged yet already hold their gold.
local function boundary_index(store, index)
  if index.map then return index end
  local map, camps, pending = {}, {}, 0
  local names = command_exec.MERCENARY_CAMPS
  if type(names) ~= "table" then names = {} end
  for _, e in pairs(type(store) == "table" and store.entities or {}) do
    local hid = type(e) == "table" and type(e.tower) == "table" and e.tower.holder_id
    if hid then
      if map[hid] == nil then map[hid] = e end
      if camps[hid] == nil and is_live_camp(e, names) then
        camps[hid] = e
        if e.barrack.unit_bought ~= nil then
          pending = pending + price_or_zero(command_exec.mercenary_price(e.barrack.unit_bought))
        end
      end
      pending = pending + attack_pending(e)
    end
  end
  index.map, index.camps, index.pending = map, camps, pending
  return index
end

local function tower_at(store, holder_id, index)
  local map = boundary_index(store, index).map
  if holder_id == nil then return nil end
  return map[holder_id]
end

-- Heroic and iron; in campaign the list is progression the plot menu already applies.
local LOCKED_TOWER_MODES = { [2] = true, [3] = true }

-- Read live, as the menu does: a level script may change the list mid-level.
-- A ported tower is in no level's list, so it takes its family's lock.
local function tower_locked(store, tower_type, e)
  if type(store) ~= "table" or not LOCKED_TOWER_MODES[store.level_mode] then return false end
  local level = store.level
  local list = type(level) == "table" and level.locked_towers
  if type(list) ~= "table" or type(tower_type) ~= "string" then return false end
  local locked = {}
  for _, name in ipairs(list) do locked[name] = true end
  local menus = package.loaded["data.tower_menus_data"]
  local function family(base, tw)
    local by_type = type(menus) == "table" and type(tw) == "table" and menus[tw.type]
    local items = type(by_type) == "table" and by_type[tw.level]
    if type(items) ~= "table" then return false end
    local homes, open, offered = 0, false, false
    for _, it in pairs(items) do
      if type(it) == "table" and it.action == "tw_upgrade" then
        if it._mp_xgame ~= nil then
          offered = offered or it.action_arg == tower_type
        elseif not it._mp_pad then
          homes = homes + 1
          open = open or not locked[it.action_arg]
        end
      end
    end
    return offered and (locked[base] == true or (homes > 0 and not open))
  end
  local hit, why = locked[tower_type] == true, "locked"
  local tw = type(e) == "table" and e.tower
  if not hit and type(tw) == "table" then
    hit = family(e.template_name, tw)
    local E = package.loaded["entity_db"]
    local t = not hit and type(tw.upgrade_to) == "string" and type(E) == "table"
      and type(E.entities) == "table" and E.entities[tw.upgrade_to]
    if type(t) == "table" then hit = family(tw.upgrade_to, t.tower) end
    why = "its family is locked"
  end
  if hit and not M._locked_tower_logged then
    M._locked_tower_logged = true
    log.info("[LOCKED_TOWER] host refuses %s: %s in this level (mode %s, tick %s; "
      .. "logged once per level)", short(tower_type), why, short(store.level_mode),
      tostring(store.tick))
  end
  return hit
end

-- A construction site is priced at its tier, not the 0 sys tower_upgrade charges there.
local function build_cost(store, data, index)
  local e = tower_at(store, data.holder_id, index)
  if tower_locked(store, data.tower_type, e) then return 0, nil, "locked" end
  local check, price_of = command_exec.build_tower_check, command_exec.build_tower_price
  if type(check) ~= "function" or type(price_of) ~= "function" then
    return 0, nil, "no check"
  end
  local view = setmetatable({entities = {e}}, {__index = store})
  local plot, why = check(view, data)
  if not plot then return 0, nil, type(why) == "string" and why or "refused" end
  local price = price_of(plot, data.tower_type)
  if type(price) ~= "number" or price ~= price or price == math.huge then
    return 0, nil, "no price"
  end
  return price_or_zero(price)
end

local function power_cost(store, data, bought, index)
  local e = tower_at(store, data.holder_id, index)
  local name = data.power_name
  local power = e and type(name) == "string" and type(e.powers) == "table" and e.powers[name]
  if type(power) ~= "table" then return 0 end
  local key = tostring(data.holder_id) .. "/" .. name
  local level = (tonumber(power.level) or 0) + (bought[key] or 0)
  if level >= (tonumber(power.max_level) or 0) then return 0 end
  return price_or_zero(level == 0 and power.price_base or power.price_inc), key
end

-- No camp is passed as false, not nil: nil would make the check scan the entities.
local function buy_cost(store, data, bought, index)
  local camp = boundary_index(store, index).camps[data.holder_id] or false
  local buy, why = command_exec.mercenary_buy_check(store, data.holder_id, data.soldier_type,
    camp)
  if not buy then return 0, nil, why or "refused" end
  local key = "buy:" .. tostring(data.holder_id)
  if bought[key] then return 0, nil, "one per boundary" end
  return price_or_zero(buy.price), key
end

local function attack_cost(store, data, bought)
  local check = command_exec.buy_attack_check
  if type(check) ~= "function" then return 0, nil, "no check" end
  local buy, why = check(store, data)
  if type(buy) ~= "table" then return 0, nil, type(why) == "string" and why or "refused" end
  if buy.unspent then return 0, nil, "buy not yet charged" end
  local key = "attack:" .. tostring(data.holder_id)
  if bought[key] then return 0, nil, "one per boundary" end
  return price_or_zero(buy.price), key
end

local function spend_cost(cmd, store, bought, index)
  local data = type(cmd) == "table" and cmd.cmd_data
  if type(data) ~= "table" then
    if type(cmd) == "table" and cmd.cmd_type == "buy_attack" then return 0, nil, "cmd_data" end
    return 0
  end
  if cmd.cmd_type == "build_tower" then return build_cost(store, data, index) end
  if cmd.cmd_type == "upgrade_power" then return power_cost(store, data, bought, index) end
  if cmd.cmd_type == "buy_soldier" then return buy_cost(store, data, bought, index) end
  if cmd.cmd_type == "buy_attack" then return attack_cost(store, data, bought) end
  return 0
end

local SPEND_CMDS = { build_tower = true, upgrade_power = true, buy_soldier = true,
  buy_attack = true }

local function has_spend(cmds)
  for _, cmd in ipairs(cmds) do
    if type(cmd) == "table" and SPEND_CMDS[cmd.cmd_type] then return true end
  end
  return false
end

-- A confirmed buy_soldier carries the host's pid; its buyer is the from_pid the host wrote.
local function spend_buyer(cmd)
  local data = cmd.cmd_data
  if cmd.cmd_type ~= "buy_soldier" or type(data) ~= "table" or data._confirmed ~= true then
    return cmd.pid
  end
  local p = data.from_pid
  if is_whole(p) and (p == M.local_player_id or M.connected_players[p] == true) then return p end
  return nil
end

local function note_gold_refusal(cmd, cost, gold_left, what)
  M._gold_refusals = M._gold_refusals + 1
  local n = M._gold_refusals
  local data = cmd.cmd_data
  local out = (n <= GOLD_REFUSAL_LOG_FIRST or n % GOLD_REFUSAL_LOG_EVERY == 0)
      and log.info or log.debug
  out("[GOLD_GATE] refused %s from P%s on holder %s: costs %s, %s %s (tick %s) #%d",
    short(cmd.cmd_type), short(spend_buyer(cmd)), short(data.holder_id), tostring(cost),
    what or "shared gold", tostring(gold_left), tostring(M.store and M.store.tick), n)
end

local function note_buy_refusal(cmd, why)
  M._gold_refusals = M._gold_refusals + 1
  local n = M._gold_refusals
  local out = (n <= GOLD_REFUSAL_LOG_FIRST or n % GOLD_REFUSAL_LOG_EVERY == 0)
      and log.info or log.debug
  local data = type(cmd.cmd_data) == "table" and cmd.cmd_data or {}
  out("[GOLD_GATE] refused %s from P%s on holder %s: %s (tick %s) #%d", short(cmd.cmd_type),
    short(spend_buyer(cmd)), short(data.holder_id), short(why),
    tostring(M.store and M.store.tick), n)
end

local SPEND_REFUSED = "spend_refused"
local NOTICE_CMDS = { build_tower = true, upgrade_power = true, buy_soldier = true,
  buy_attack = true }
local NOTICE_VALUE_MAX = 10000000   -- gold and cost (host_authority.HOST_VALUE_MAX)
local NOTICE_HOLDER_MAX = 1000000   -- a numeric plot id
local NOTICE_NAME_MAX = 32          -- a plot id string or a power name
local NOTICE_PER_WINDOW = 2         -- listener calls per window
local NOTICE_WINDOW_S = 1.0
M._spend_refused_listener = nil
M._notice_times = {}         -- wall times of the last NOTICE_PER_WINDOW calls
M._notices = 0               -- notices delivered (session)
M._notices_dropped = 0       -- notices over the rate (session)
M._notice_listener_failed = false
M._gold_price_errors = 0

-- info = {cmd, cost, gold, holder_id?, power_name?}; nil fn removes the listener.
function M.set_spend_refused_listener(fn)
  if fn ~= nil and type(fn) ~= "function" then return false end
  M._spend_refused_listener = fn
  return true
end

local function is_whole_in(v, lo, hi)
  return type(v) == "number" and v == math.floor(v) and v >= lo and v <= hi
end

local function is_short_name(v)
  return type(v) == "string" and #v <= NOTICE_NAME_MAX and v:find("^[%w_]+$") ~= nil
end

local function spend_notice_info(d)
  if type(d) ~= "table" then return nil, "not an object" end
  if type(d.cmd) ~= "string" or not NOTICE_CMDS[d.cmd] then return nil, "cmd" end
  if not is_whole_in(d.cost, 1, NOTICE_VALUE_MAX) then return nil, "cost" end
  if not is_whole_in(d.gold, -NOTICE_VALUE_MAX, NOTICE_VALUE_MAX) then return nil, "gold" end
  if d.cost <= d.gold then return nil, "cost within gold" end
  local info = { cmd = d.cmd, cost = d.cost, gold = d.gold }
  if is_whole_in(d.holder_id, 0, NOTICE_HOLDER_MAX) or is_short_name(d.holder_id) then
    info.holder_id = d.holder_id
  end
  if d.cmd == "upgrade_power" and is_short_name(d.power_name) then
    info.power_name = d.power_name
  end
  return info
end

local function deliver_spend_notice(info)
  local now = wall_now()
  local times = M._notice_times
  local oldest = times[1]
  if #times >= NOTICE_PER_WINDOW and now >= oldest and now - oldest < NOTICE_WINDOW_S then
    M._notices_dropped = M._notices_dropped + 1
    local nd = M._notices_dropped
    local out = (nd == 1 or nd % GOLD_REFUSAL_LOG_EVERY == 0) and log.info or log.debug
    out("[GOLD_NOTICE] over %d a second, %d dropped", NOTICE_PER_WINDOW, nd)
    return false
  end
  if #times >= NOTICE_PER_WINDOW then table.remove(times, 1) end
  times[#times + 1] = now
  M._notices = M._notices + 1
  local n = M._notices
  local out = (n <= GOLD_REFUSAL_LOG_FIRST or n % GOLD_REFUSAL_LOG_EVERY == 0)
      and log.info or log.debug
  out("[GOLD_NOTICE] refused %s: costs %d, shared gold %d", info.cmd, info.cost, info.gold)
  local fn = M._spend_refused_listener
  if type(fn) ~= "function" then return true end
  local ok, err = pcall(fn, info)
  if not ok and not M._notice_listener_failed then
    M._notice_listener_failed = true
    log.error("[GOLD_NOTICE] listener failed: %s", short(err, 160))
  end
  return true
end

local function tell_buyer(cmd, cost, gold_left, told)
  local pid = spend_buyer(cmd)
  if not is_whole(pid) or told[pid] then return end
  local d = cmd.cmd_data
  local info = spend_notice_info({ cmd = cmd.cmd_type, cost = math.ceil(cost),
    gold = math.floor(gold_left), holder_id = d.holder_id, power_name = d.power_name })
  if not info then return end
  told[pid] = true
  if pid == M.local_player_id then
    deliver_spend_notice(info)
  elseif M.connected_players[pid] and transport and transport.send_to then
    transport.send_to(pid, protocol.encode({
      action = "game_cmd", pid = M.local_player_id, cmd_type = SPEND_REFUSED,
      cmd_data = info, ts = os.time(),
    }))
  end
end

local function on_spend_refused(cmd_data, from_pid)
  local info, why = spend_notice_info(cmd_data)
  if not info then
    note_drop("bad spend_refused", from_pid, why)
    return
  end
  deliver_spend_notice(info)
end

-- A spend whose price fails to compute is dropped (fail closed).
local function host_filter_unpaid_cmds(cmds, store)
  if not M.is_host or type(cmds) ~= "table" or #cmds == 0 then return cmds end
  local gold_left = store and store.player_gold
  if type(gold_left) ~= "number" or gold_left ~= gold_left then return cmds end
  local kept, bought, index, told, spent_by = {}, {}, {}, {}, {}
  local wstore, scan_failed = store, false
  -- A buyer with no wallet in a multi-seat attempt gets 0, never nil: nil would hand them the pool.
  local function wallet_left(cmd, cost)
    if gold.enabled ~= true or type(gold.players) ~= "table" then return nil end
    local multi = type(gold.had_multi_seats) == "function" and gold.had_multi_seats() == true
    if #gold.players < 2 and not multi then return nil end
    local pid = spend_buyer(cmd)
    if not gold.is_player(pid) then
      if multi then return 0, nil end
      return nil
    end
    local spent = spent_by[pid] or 0
    if gold.can_afford(pid, cost + spent, wstore) then return nil, pid end
    return (tonumber(gold.get_wallet(pid, wstore)) or 0) - spent, pid
  end
  -- A confirmed gift is a spend of its giver here, in list order with the others.
  local function gift_kept(cmd)
    local d = cmd.cmd_data
    if gold.enabled ~= true or type(gold.players) ~= "table" or #gold.players < 2
        or not gold.is_player(d.from_pid) then
      return cmd
    end
    local from = d.from_pid
    if scan_failed then error("pending buy scan failed") end
    local left = math.floor((tonumber(gold.get_wallet(from, wstore)) or 0)
      - (spent_by[from] or 0))
    if not (left > -math.huge and left < math.huge) then left = 0 end
    local amount = tonumber(d.amount) or 0
    if not (amount >= 1 and amount < math.huge) then amount = 0 end   -- NaN, inf: refused
    local keep = math.min(math.floor(amount), left)
    if keep >= 1 and keep >= amount then
      spent_by[from] = (spent_by[from] or 0) + keep
      return cmd
    end
    M._gold_refusals = M._gold_refusals + 1
    local n = M._gold_refusals
    local out = (n <= GOLD_REFUSAL_LOG_FIRST or n % GOLD_REFUSAL_LOG_EVERY == 0)
        and log.info or log.debug
    out("[GOLD_GATE] %s give_gold from P%s to P%s: asks %s, own wallet %s (tick %s) #%d",
      keep >= 1 and "clamped" or "refused", short(from), short(d.to_pid), tostring(d.amount),
      tostring(left), tostring(store and store.tick), n)
    if not (keep >= 1) then
      if not told["give" .. from] then
        told["give" .. from] = true
        pcall(gold.refused, from, d.to_pid)
      end
      return nil
    end
    spent_by[from] = (spent_by[from] or 0) + keep
    return { cmd_type = cmd.cmd_type, pid = cmd.pid,
      cmd_data = { from_pid = from, to_pid = d.to_pid, amount = keep, _confirmed = true } }
  end
  local need_scan = has_spend(cmds)
  for _, c in ipairs(need_scan and {} or cmds) do
    if type(c) == "table" and c.cmd_type == "give_gold" and type(c.cmd_data) == "table"
        and c.cmd_data._confirmed == true then
      need_scan = true
      break
    end
  end
  if need_scan then
    local ok, idx = pcall(boundary_index, store, index)
    if ok then
      gold_left = gold_left - idx.pending
      wstore = setmetatable({ player_gold = gold_left }, { __index = store })
    else
      scan_failed = true
      M._gold_price_errors = M._gold_price_errors + 1
      if M._gold_price_errors <= DROP_LOG_FIRST then
        log.error("[GOLD_GATE] pending buy scan failed: %s", short(idx, 160))
      end
    end
  end
  for _, cmd in ipairs(cmds) do
    if type(cmd) == "table" and cmd.cmd_type == "give_gold" and type(cmd.cmd_data) == "table"
        and cmd.cmd_data._confirmed == true then
      local g_ok, g_cmd = pcall(gift_kept, cmd)
      if g_ok and g_cmd then
        kept[#kept + 1] = g_cmd
      elseif not g_ok then
        M._gold_price_errors = M._gold_price_errors + 1
        if M._gold_price_errors <= DROP_LOG_FIRST then
          log.error("[GOLD_GATE] gift check failed: %s", short(g_cmd, 160))
        end
      end
      goto next_cmd
    end
    do   -- a block, so the goto above skips no local's scope
    local ok, cost, key, why = pcall(spend_cost, cmd, store, bought, index)
    if not ok then
      M._gold_price_errors = M._gold_price_errors + 1
      if M._gold_price_errors <= DROP_LOG_FIRST then
        log.error("[GOLD_GATE] price check failed: %s", short(cost, 160))
      end
      cost, key, why = 0, nil, nil
      -- A spend whose check threw is never kept: the gate fails closed.
      if type(cmd) == "table" and SPEND_CMDS[cmd.cmd_type] then why = "check failed" end
    end
    local w_ok, w_left, w_pid = true, nil, nil
    if not why and cost > 0 and cost <= gold_left then
      w_ok, w_left, w_pid = pcall(wallet_left, cmd, cost)
      if not w_ok then
        M._gold_price_errors = M._gold_price_errors + 1
        if M._gold_price_errors <= DROP_LOG_FIRST then
          log.error("[GOLD_GATE] wallet check failed: %s", short(w_left, 160))
        end
        why = "check failed"
      end
    end
    if why then
      note_buy_refusal(cmd, why)
    elseif cost > 0 and (cost > gold_left or w_left ~= nil) then
      local left = w_left or gold_left
      note_gold_refusal(cmd, cost, left, w_left and "own wallet" or nil)
      local told_ok, told_err = pcall(tell_buyer, cmd, cost, left, told)
      if not told_ok then
        log.debug("[GOLD_NOTICE] notice to the buyer failed: %s", short(told_err, 160))
      end
    else
      if w_pid ~= nil then spent_by[w_pid] = (spent_by[w_pid] or 0) + cost end
      gold_left = gold_left - cost
      if key then bought[key] = (bought[key] or 0) + 1 end
      kept[#kept + 1] = cmd
    end
    end
    ::next_cmd::
  end
  return kept
end

local function send_pause_packet(cmd_type, cmd_data, pid)
  if not transport then return false end
  local ok, sent = pcall(transport.send, protocol.encode(stamp_epoch({
    action = "game_cmd",
    pid = pid,
    cmd_type = cmd_type,
    cmd_data = cmd_data,
    ts = os.time(),
  })))
  return ok and sent ~= false
end

function M.host_issue_pause_control(cmd_type, cmd_data, from_pid)
  local ctype, data = pause_sync.host_authorize(cmd_type, cmd_data, from_pid, M.store)
  if not ctype then
    log.debug("Pause control %s from P%d ignored (redundant)", cmd_type, from_pid or 0)
    return true
  end
  data._confirmed = true
  send_pause_packet(ctype, data, M.local_player_id)
  log.info("Host confirmed %s (seq=%s, tick=%s) for P%d", ctype, tostring(data.seq),
      tostring(data.tick), from_pid or 0)
  pause_sync.apply_control(ctype, data, from_pid, M.store)
  return true
end

function M.send_pause_control(cmd_type, cmd_data)
  if M.is_host then
    return M.host_issue_pause_control(cmd_type, cmd_data or {}, M.local_player_id)
  end
  local sent = send_pause_packet(cmd_type, cmd_data or {}, M.local_player_id)
  log.info("Sent pause-control request: %s (sent=%s)", cmd_type, tostring(sent))
  return sent
end

local RESTART_LEVEL = "restart_level"
local VOTE_STATE = "vote_state"
M.MAX_RESTART_EPOCH = 1000000   -- restarts in one level entry; far past any real count

local function send_immediate(cmd_type, body)
  if not transport then return false end
  local ok, sent = pcall(transport.send, protocol.encode(stamp_epoch({
    action = "game_cmd",
    pid = M.local_player_id,
    cmd_type = cmd_type,
    cmd_data = body,
    ts = os.time(),
  })))
  if not ok then
    log.error("%s send failed: %s", cmd_type, short(sent, 120))
    return false
  end
  log.debug("Sent %s (immediate)", cmd_type)
  return sent ~= false
end

-- Votes are immediate: a quit or restart vote can start while paused, when no boundary runs.
function M.send_vote(kind, body)
  if not vote.REQUESTS[kind] then
    log.error("send_vote: not a vote request (%s)",
      type(kind) == "string" and short(kind) or type(kind))
    return false
  end
  if not M.lobby_ready then return false end
  if M.is_host then
    vote.handle(kind, body, M.local_player_id)
    return true
  end
  return send_immediate(kind, body)
end

local function run_restart(by)
  M._epoch_drops = 0
  local ok, ran = pcall(game_hooks.run_restart, { epoch = M._restart_epoch, by = by })
  if not ok or ran == false then
    log.error("RESTART epoch %d not run: %s", M._restart_epoch, tostring(ran))
  end
end

-- The packet goes out before our own restart, so everything sent after it carries the new epoch.
local function host_restart(by)
  local store = M.store
  if type(store) ~= "table" then
    log.error("RESTART not run: no level")
    return
  end
  if M._restart_epoch >= M.MAX_RESTART_EPOCH then
    log.error("RESTART not run: epoch %d at its cap", M._restart_epoch)
    return
  end
  M._restart_epoch = M._restart_epoch + 1
  send_immediate(RESTART_LEVEL, {
    epoch = M._restart_epoch, level_idx = store.level_idx, level_mode = store.level_mode,
    level_difficulty = store.level_difficulty, round = M._sync_round_id, by = by,
  })
  log.info("RESTART go epoch %d level %s by P%d", M._restart_epoch, short(store.level_idx), by)
  run_restart(by)
  local after = M.store
  vote.note_restart(type(after) == "table" and after.tick or nil)
end

M.RESTART_MIN_GAP_S = 1
M._restart_applied = nil    -- {at = wall time, tick = store.tick after it}, this level entry
M._restart_drops = {}
M._restart_drops_n = 0

local function note_restart_drop(why, epoch)
  M._restart_drops[why] = (M._restart_drops[why] or 0) + 1
  M._restart_drops_n = M._restart_drops_n + 1
  local write = M._restart_drops_n == 1 and log.info or log.debug
  write("RESTART dropped (%s): epoch %s, ours %d (#%d this level, more at debug)", why,
    type(epoch) == "number" and tostring(epoch) or type(epoch), M._restart_epoch,
    M._restart_drops_n)
end

function M.log_restart_drops()
  if M._restart_drops_n > 1 then
    local parts = {}
    for why, n in pairs(M._restart_drops) do parts[#parts + 1] = why .. "=" .. n end
    table.sort(parts)
    log.info("RESTART dropped %d restart_level last level (%s)", M._restart_drops_n,
      table.concat(parts, ", "))
  end
  M._restart_drops = {}
  M._restart_drops_n = 0
  M._restart_applied = nil
end

local function on_restart_level(d)
  local store = M.store
  local main_hook_ref = package.loaded["mod.main_hook"]
  local epoch = d.epoch
  local last = M._restart_applied
  local now = wall_now()
  local why
  if type(store) ~= "table"
      or (type(main_hook_ref) == "table" and main_hook_ref.in_game ~= true) then
    why = "not in a level"
  elseif not is_whole_in(epoch, 1, M.MAX_RESTART_EPOCH) then
    why = "bad epoch"
  elseif epoch <= M._restart_epoch then
    why = "old epoch"
  elseif d.round ~= M._sync_round_id or d.level_idx ~= store.level_idx
      or d.level_mode ~= store.level_mode or d.level_difficulty ~= store.level_difficulty then
    why = "another level"
  elseif last and ((now - last.at < M.RESTART_MIN_GAP_S and now >= last.at)
      or store.tick == last.tick) then
    why = "too soon"
  end
  if why then
    note_restart_drop(why, epoch)
    return
  end
  local by = is_whole_in(d.by, 1, M.MAX_PLAYERS) and d.by or 0
  M._restart_epoch = epoch
  log.info("RESTART applied epoch %d level %s by P%d", epoch, short(store.level_idx), by)
  run_restart(by)
  local after = M.store
  M._restart_applied = {at = now,
    tick = type(after) == "table" and after.tick or nil}
end

local function run_vote_action(action, args, by)
  if action == "call_wave" then
    M.send_game_command("call_wave", { group = args.group })
  elseif action == "quit" then
    M.note_quit_gems()   -- before the level is left
    local sent = send_immediate("quit_level", {})
    log.info("QUIT vote by P%d passed: quit_level sent=%s", by, tostring(sent))
    rawset(_G, "_mp_reset_hooks_pending", true)   -- as the go_to_map hook does
    command_exec.execute("quit_level", {}, M.local_player_id)
  elseif action == "restart" then
    host_restart(by)
  end
end

M._vote_hooks = {
  send = function(cmd_type, body) return send_immediate(cmd_type, body) end,
  run = run_vote_action,
  now = wall_now,
  level_running = host_level_running,
}

M.HOST_IN_LEVEL = "host_in_level"
M.HOST_IN_LEVEL_MAX_MODE = 4      -- GAME_MODE_ENDLESS (command_exec MAX_GAME_MODE)
M.HOST_IN_LEVEL_INFO_MAX = 3      -- joiner: told lines at info a session, then debug
M._host_in_level_info = 0         -- joiner: told lines at info this session
M.host_level_notice = nil         -- joiner: {level_idx, level_mode} while on the map

function M._send_to_pid(pid, cmd_type, body)
  if not (transport and transport.send_to) then return false end
  local ok, sent = pcall(transport.send_to, pid, protocol.encode(stamp_epoch({
    action = "game_cmd", pid = M.local_player_id, cmd_type = cmd_type,
    cmd_data = body, ts = os.time(),
  })))
  if not ok then
    log.error("%s to P%d failed: %s", cmd_type, pid, short(sent, 120))
    return false
  end
  return sent ~= false
end

-- A seated peer back as a new process: resend it our state; it never starts a level from this.
function M._on_peer_rejoined(pid, loud)
  if not (M.is_host and M.lobby_ready) then return end
  if not is_whole_in(pid, 2, M.MAX_PLAYERS) then return end   -- the host is pid 1
  local mh = package.loaded["mod.main_hook"]
  local ready = type(mh) == "table" and mh._sync_start_ready_pids
  M._rejoin_away[pid] = type(ready) == "table" and ready or false
  local ok, err = pcall(vote.peer_left)
  if not ok then log.error("VOTE peer_left failed: %s", short(err, 160)) end
  pcall(M._rebal_peer_back, pid)   -- a split seat back mid-level, wallet 0
  -- A rejoin never runs on_peer_connected, so resend our hero_select here.
  local my_hero = hero.get_player_hero(M.local_player_id)
  local hero_sent = type(my_hero) == "string" and my_hero ~= ""
    and M._send_to_pid(pid, "hero_select", M._hero_select_body(my_hero))
  local up_body = M._upgrades_body()
  local ss = { upgrades = up_body, host_pid = M.local_player_id }
  local has_pick = M._add_pick_fields(ss)
  if up_body or has_pick then
    M._send_to_pid(pid, "session_state", ss)
  end
  local seats = require("mod.net.roster_sync").build(M.connected_players)
  if seats and seats.n >= 2 then M._send_to_pid(pid, "roster", seats) end
  local store = M.store
  local level = "-"
  if type(mh) == "table" and mh.in_game == true and type(store) == "table"
      and is_whole_in(store.level_idx, 1, M.START_REFUSED_MAX_LEVEL)
      and is_whole_in(store.level_mode, 1, M.HOST_IN_LEVEL_MAX_MODE) then
    M._send_to_pid(pid, M.HOST_IN_LEVEL, {
      level_idx = store.level_idx, level_mode = store.level_mode,
    })
    level = string.format("%d", store.level_idx)
  end
  local out = loud and log.info or log.debug
  out("REJOIN P%d session state sent (host in level %s, hero_select %s)", pid, level,
    hero_sent and "sent" or "none")
end

function M._on_host_in_level(d)
  local mh = package.loaded["mod.main_hook"]
  local why
  if not (M.enabled and M.lobby_ready) then
    why = "session over"
  elseif type(mh) == "table" and mh.in_game == true then
    why = "in a level"
  elseif not is_whole_in(d.level_idx, 1, M.START_REFUSED_MAX_LEVEL) then
    why = "bad level_idx"
  elseif not is_whole_in(d.level_mode, 1, M.HOST_IN_LEVEL_MAX_MODE) then
    why = "bad level_mode"
  end
  if why then
    note_drop("host_in_level " .. why, HOST_PID, M.HOST_IN_LEVEL)
    return
  end
  M.host_level_notice = { level_idx = d.level_idx, level_mode = d.level_mode }
  M._host_in_level_info = M._host_in_level_info + 1
  local out = M._host_in_level_info <= M.HOST_IN_LEVEL_INFO_MAX and log.info or log.debug
  out("REJOIN P%d told: host in level %d (mode %d)", M.local_player_id, d.level_idx,
    d.level_mode)
end

function M._rejoin_level_loaded(cmd_data, from_pid)
  local away = M._rejoin_away[from_pid]
  command_exec.execute("level_loaded", cmd_data, from_pid)
  local mh = package.loaded["mod.main_hook"]
  local ready = type(mh) == "table" and mh._sync_start_ready_pids
  if type(ready) == "table" and ready ~= away and ready[from_pid] == true then
    M._rejoin_away[from_pid] = nil
    log.info("REJOIN P%d counts in votes again (level loaded)", from_pid)
  end
end

-- Commands queued in the old run must not run in the new one.
function M._restart_clear_queue()
  local parked = 0   -- not run yet: at or ahead of our net tick
  for net_tick, ticks in pairs(M.pending_ticks) do
    for _, entry in pairs(ticks) do
      if net_tick >= M.current_net_tick and type(entry) == "table"
          and type(entry.cmds) == "table" then
        parked = parked + #entry.cmds
      end
    end
  end
  local n_local, n_held = #M.local_commands, M._held_late_count() + M._late_carry_count()
  M.local_commands = {}
  M.pending_ticks = {}
  M._held_late_reset()
  M._late_carry_reset()
  local write = (n_local + parked + n_held > 0) and log.info or log.debug
  write("RESTART cleared old-run commands: local=%d parked=%d held=%d (epoch %d)",
    n_local, parked, n_held, M._restart_epoch)
  -- Net ticks restart at 0 with the level's ticks, so host and client net tick N stay aligned.
  local old_nt = M.current_net_tick
  catchup_reset("restart")
  M.current_net_tick = 0
  M.sent_ticks, M.confirmed_players, M.waiting_for_tick = {}, {}, nil
  M._host_ticks_ran = -1
  sync_check.restart_reset()
  log.info("RESTART net tick %s -> 0 (epoch %d)", tostring(old_nt), M._restart_epoch)
end

-- Kept on M: the main chunk is at LuaJIT's 200-local cap.

function M._set_rally_admit(cmd_data, pid)
  local admit = type(command_exec) == "table" and rawget(command_exec, "set_rally_admit")
  if type(admit) ~= "function" then return true end
  local ok, pass = pcall(admit, cmd_data, M.store, pid)
  return ok and pass == true
end

-- Fails closed: no level starts without a rebalance descriptor.
function M._rebal_stamp_start(cmd_data)
  local ok, res = pcall(function()
    return require("mod.coop.rebal_wire").stamp_start(cmd_data)
  end)
  if ok and res then return true end
  log.error("[REBAL] start_battle refused: %s",
    ok and "no rebalance descriptor" or short(res, 120))
  return false
end

M._rebal_left = { store = nil, pids = {} }

function M._rebal_left_pids()
  local t = M._rebal_left
  if t.store ~= M.store then t.store, t.pids, t.logs = M.store, {}, 0 end
  return t.pids
end

M.REBAL_LEAVER_INFO_MAX = 16

function M._rebal_leaver_log(is_error, fmt, ...)
  M._rebal_left_pids()   -- a new level starts the count again
  local t = M._rebal_left
  t.logs = (t.logs or 0) + 1
  if t.logs > M.REBAL_LEAVER_INFO_MAX then return log.debug(fmt, ...) end
  if is_error then return log.error(fmt, ...) end
  return log.info(fmt, ...)
end

function M._rebal_in_level()
  local mh = package.loaded["mod.main_hook"]
  return type(mh) == "table" and mh.in_game == true and type(M.store) == "table"
end

function M._rebal_queue(cmd_type, body)
  table.insert(M.local_commands, { cmd_type = cmd_type, cmd_data = body,
    pid = M.local_player_id })
end

-- A leaver's wallet is split once per leave; _rebal_peer_back clears the mark.
function M._rebal_peer_left(pid)
  if not (M.is_host and M.enabled) or not is_whole_in(pid, HOST_PID + 1, M.MAX_PLAYERS) then
    return false
  end
  if not M._rebal_in_level() or gold.enabled ~= true then return false end
  if type(rawget(gold, "rejoin")) ~= "function"
      or type(rawget(gold, "had_multi_seats")) ~= "function" then
    M._rebal_leaver_log(true, "[GOLD_LEAVER] P%d left: split not wired (no gold.rejoin, R19)",
      pid)
    return false
  end
  local pids = M._rebal_left_pids()
  if pids[pid] or not gold.is_player(pid) then return false end
  pids[pid] = true
  M._rebal_queue("rebal_leaver_split", { leaver_pid = pid })
  M._rebal_leaver_log(false, "[GOLD_LEAVER] P%d left mid-level: wallet split queued", pid)
  return true
end

function M._rebal_peer_back(pid)
  if not (M.is_host and M.enabled) or not M._rebal_in_level() then return false end
  local pids = M._rebal_left_pids()
  if not pids[pid] then return false end
  pids[pid] = nil
  M._rebal_queue("rebal_rejoin_wallet", { pid = pid })
  M._rebal_leaver_log(false, "[GOLD_LEAVER] P%d back mid-level: seat queued with a wallet of 0",
    pid)
  return true
end

function M.register_restart_resets()
  if type(game_hooks.add_restart_reset) ~= "function" then
    log.error("RESTART resets not registered: no game_hooks.add_restart_reset")
    return false
  end
  game_hooks.add_restart_reset("net_pause", function(store) pause_sync.restart_reset(store) end)
  game_hooks.add_restart_reset("net_queue", function() M._restart_clear_queue() end)
  game_hooks.add_restart_reset("net_vote", function() vote.reset("restart") end)
  game_hooks.add_restart_reset("rebal", function(store)
    M._rebal_left = { store = nil, pids = {} }
    local rw = require("mod.coop.rebal_wire")
    rw.level_end()
    rw.level_start(store, "restart")
  end)
  game_hooks.add_restart_reset("shop_item", function(store)
    local si = require("mod.net.shop_item")
    if type(rawget(si, "restart_reset")) == "function" then si.restart_reset(store) end
  end)
  return true
end

-- shop_item owns the checks; lockstep only routes. A missing module or a throw refuses.
M.SHOP_BAG_DECL = "shop_bag_decl"
M._shop_bag_pending = false   -- our bag still to declare this level entry (M.init)

function M._shop_clean(cmd_data, pid)
  local ok, res = pcall(function()
    return require("mod.net.shop_item").clean(cmd_data, pid, M, wall_now())
  end)
  if ok and type(res) == "table" then return res end
  if not ok then note_drop("use_shop_item clean failed", pid, res, 60) end
  return nil
end

function M._shop_bag_take(cmd_data, pid)
  local ok, res = pcall(function()
    return require("mod.net.shop_item").handle_bag_decl(cmd_data, pid, M.store)
  end)
  if not ok then
    note_drop("shop_bag_decl take failed", pid, res, 60)
    return false
  end
  return res == true
end

-- Armed by M.init only, so a restart never resends it; cleared before the send so a throw isn't retried.
function M._shop_bag_update(store)
  if not (M._shop_bag_pending and M.enabled and M.lobby_ready) then return false end
  if type(store) ~= "table" or store ~= M.store then return false end
  local main_hook = package.loaded["mod.main_hook"]
  if type(main_hook) == "table"
      and (main_hook._input_locked or main_hook._waiting_for_sync_start) then
    return false
  end
  if not is_whole_in(M.local_player_id, HOST_PID, M.MAX_PLAYERS) then return false end
  M._shop_bag_pending = false
  local ok, body = pcall(function()
    local si = require("mod.net.shop_item")
    if type(rawget(si, "bag_decl_body")) ~= "function" then return "missing" end
    return si.bag_decl_body(store, M)
  end)
  if ok and body == "missing" then
    log.info("[SHOP] bag not declared: no shop_item.bag_decl_body")
    return false
  end
  if not ok then
    log.error("[SHOP] bag declaration not built: %s", short(body, 120))
    return false
  end
  if type(body) ~= "table" then return false end
  if M.is_host then return M._shop_bag_take(body, M.local_player_id) end
  transport.send(protocol.encode({ action = "game_cmd", pid = M.local_player_id,
    cmd_type = M.SHOP_BAG_DECL, cmd_data = body, ts = os.time() }))
  log.info("[SHOP] bag declared to the host")
  return true
end

M.MAX_HELD_LATE_CMDS = 512

function M._held_late_reset()
  M._held_late_cmds, M._held_late_first, M._held_late_last = {}, 1, 0
end

function M._held_late_count()
  return M._held_late_last - M._held_late_first + 1
end

function M._held_late_push(entry)
  local held = M._held_late_cmds
  if M._held_late_count() >= M.MAX_HELD_LATE_CMDS then
    held[M._held_late_first] = nil
    M._held_late_first = M._held_late_first + 1
    M._held_late_over = M._held_late_over + 1
  end
  M._held_late_last = M._held_late_last + 1
  held[M._held_late_last] = entry
end

-- An honest host sends each net tick once, in order, so a late tick at or below the mark is a replay.
function M._late_replay(net_tick, from_pid)
  if net_tick > M._host_ticks_ran then
    M._host_ticks_ran = net_tick
    return false
  end
  M._late_replays = M._late_replays + 1
  local n = M._late_replays
  if n <= DROP_LOG_FIRST or n % DROP_LOG_EVERY == 0 then
    log.debug("Late tick %d from P%s dropped: commands up to tick %d already ran (#%d)",
      net_tick, tostring(from_pid), M._host_ticks_ran, n)
  end
  return true
end

-- Late host commands share one per-frame budget; the rest carry over in order, never while MP-paused.
M.LATE_CMDS_PER_FRAME = 256
M.MAX_LATE_CARRY_CMDS = 4096
M._late_used = 0
M._late_carry_drops = 0   -- carry-cap drops since the last level clear

function M._late_carry_reset()
  M._late_carry, M._late_carry_first, M._late_carry_last = {}, 1, 0
end
M._late_carry_reset()

function M._late_carry_count()
  return M._late_carry_last - M._late_carry_first + 1
end

function M._late_frame_begin()
  M._late_used = 0
end

function M._late_exec(h)
  M._late_used = M._late_used + 1
  pcall(function()
    command_exec.execute(h.cmd.cmd_type, h.cmd.cmd_data, h.cmd.pid or h.from_pid)
  end)
end

function M._late_drain()
  while M._late_carry_count() > 0 and M._late_used < M.LATE_CMDS_PER_FRAME
      and not pause_sync.is_mp_paused() do
    local i = M._late_carry_first
    local h = M._late_carry[i]
    M._late_carry[i] = nil
    M._late_carry_first = i + 1
    M._late_exec(h)
  end
end

function M._late_run(h)
  M._late_drain()
  if M._late_carry_count() <= 0 and M._late_used < M.LATE_CMDS_PER_FRAME
      and not pause_sync.is_mp_paused() then
    M._late_exec(h)
    return
  end
  if M._late_carry_count() >= M.MAX_LATE_CARRY_CMDS then
    M._late_carry[M._late_carry_first] = nil
    M._late_carry_first = M._late_carry_first + 1
    M._held_late_over = M._held_late_over + 1
    M._late_carry_drops = M._late_carry_drops + 1
    local n = M._late_carry_drops
    if n == 1 then
      log.info("Late commands over the carry cap (%d): oldest dropped", M.MAX_LATE_CARRY_CMDS)
    elseif n <= DROP_LOG_FIRST or n % DROP_LOG_EVERY == 0 then
      log.debug("Late command dropped over the carry cap (#%d)", n)
    end
  end
  M._late_carry_last = M._late_carry_last + 1
  M._late_carry[M._late_carry_last] = h
end

function M.flush_held_late_cmds()
  if pause_sync.is_mp_paused() then return end
  if M._held_late_count() > 0 then
    local held, first, last = M._held_late_cmds, M._held_late_first, M._held_late_last
    M._held_late_reset()
    log.info("Resumed — executing %d late commands held during pause"
      .. " (this level: %d over the cap, %d replayed ticks dropped)",
      last - first + 1, M._held_late_over, M._late_replays)
    for i = first, last do M._late_run(held[i]) end
  end
  M._late_drain()
end

function M._exec_drop_total()
  local counts = rawget(command_exec, "_bad_counts")
  if type(counts) ~= "table" then return nil end
  local total = 0
  for _, n in pairs(counts) do
    if type(n) ~= "number" then return nil end
    total = total + n
  end
  return total
end

function M.handle_game_cmd(packet)
  local from_pid = packet.from_pid   -- transport pid, checked in handle_packet
  local cmd_type = packet.cmd_type
  if not is_cmd_type(cmd_type) then
    note_drop("game_cmd bad cmd_type", from_pid, type(cmd_type))
    return
  end
  local cmd_data = packet.cmd_data
  if cmd_data == nil then cmd_data = {} end
  if type(cmd_data) ~= "table" then
    note_drop("game_cmd cmd_data not an object", from_pid, cmd_type)
    return
  end
  if (HOST_ONLY_CMDS[cmd_type] or cmd_data._confirmed) and not from_host(from_pid) then
    note_drop("host-only game_cmd from a non-host", from_pid, cmd_type)
    return
  end

  if from_host(from_pid) and cmd_type ~= RESTART_LEVEL and old_epoch(packet.ep) then
    note_old_epoch(cmd_type, packet.ep)
    return
  end

  if cmd_type == "session_state" then
    local ok, err = pcall(M._apply_lobby_pick, cmd_data, from_pid)
    if not ok then log.error("Lobby pick failed: %s", short(err, 120)) end
  end

  -- Sends reach every peer, so a joiner ignores other joiners' vote requests.
  if vote.REQUESTS[cmd_type] then
    if M.is_host then
      vote.handle(cmd_type, cmd_data, from_pid)
    else
      log.debug("Ignored %s from P%s: not the host", cmd_type, short(from_pid))
    end
    return
  end
  if cmd_type == VOTE_STATE then   -- host-only, checked above
    vote.on_state(cmd_data)
    return
  end
  if cmd_type == RESTART_LEVEL then   -- host-only, checked above
    on_restart_level(cmd_data)
    return
  end
  if cmd_type == M.HOST_IN_LEVEL then   -- host-only, checked above
    if not M.is_host then M._on_host_in_level(cmd_data) end
    return
  end
  if cmd_type == "roster" then   -- host-only, checked above
    M._apply_roster(cmd_data, from_pid)
    return
  end

  if cmd_type == SPEND_REFUSED then
    if not M.is_host then on_spend_refused(cmd_data, from_pid) end
    return
  end

  if PAUSE_CONTROL[cmd_type] then
    if cmd_data._confirmed then
      if not M.is_host then
        pause_sync.apply_control(cmd_type, cmd_data, from_pid, M.store)
      end
    elseif M.is_host then
      M.host_issue_pause_control(cmd_type, cmd_data, from_pid)
    end
    return
  end

  if is_host_authority(cmd_type) and M.is_host then
    local dropped, why = host_drops_client_cmd(cmd_type, from_pid)
    if dropped then
      if why == "seal" then seal_refused_reply(cmd_type, from_pid) end
      return
    end
    if not host_level_running() then
      note_drop("client request while no level runs", from_pid, cmd_type)
      return
    end
    if #M.local_commands >= MAX_QUEUED_CLIENT_CMDS then
      note_drop("client request queue full", from_pid, cmd_type)
      return
    end
    if not plot_admit(cmd_type, cmd_data, from_pid) then return end
    if cmd_type == "set_rally" and not M._set_rally_admit(cmd_data, from_pid) then return end
    if HOST_AUTHORITY_SIMPLE[cmd_type] then
      if cmd_type == M.TAP_CMD then
        cmd_data = tap_admit(cmd_data, from_pid)
        if not cmd_data then return end
      end
      if cmd_type == "set_rally" and not complex_request_admit(cmd_type, from_pid) then
        return
      end
      if not relay_bytes_admit(cmd_type, cmd_data, from_pid) then return end
      -- Never the requester's thunder_level; no rebalance stamp, no start.
      if cmd_type == "start_battle" then
        M.stamp_start_thunder(cmd_data)
        if not M._rebal_stamp_start(cmd_data) then return end
      end
      local cmd = {
        cmd_type = cmd_type,
        cmd_data = cmd_data,
        pid = from_pid,
      }
      table.insert(M.local_commands, cmd)
      if cmd_type == M.TAP_CMD then pcall(M._dragon_queued, cmd_data, from_pid) end
      local out = log.debug
      if cmd_type ~= M.TAP_CMD and not M._queued_req_logged then
        M._queued_req_logged = true
        out = log.info
      end
      out("Host queued client request for tick sync: %s from P%d", cmd_type, from_pid)
    else
      if not complex_request_admit(cmd_type, from_pid) then return end
      if cmd_type == "give_gold" then
        cmd_data = require("mod.net.give_gold").clean(cmd_data, from_pid, M, wall_now())
        if not cmd_data then return end
      end
      if cmd_type == "use_shop_item" then
        cmd_data = M._shop_clean(cmd_data, from_pid)
        if not cmd_data then return end
      end
      log.info("Host processing complex request: %s from P%d", cmd_type, from_pid)
      command_exec.execute(cmd_type, cmd_data, from_pid)
    end
    return
  end

  if cmd_type == M.SHOP_BAG_DECL then
    if not M.is_host then
      log.debug("Ignored %s from P%s: not the host", cmd_type, short(from_pid))
    elseif from_pid == HOST_PID or from_pid == M.local_player_id then
      note_drop("shop_bag_decl not from a joiner", from_pid, cmd_type)
    elseif not host_level_running() then
      note_drop("shop_bag_decl while no level runs", from_pid, cmd_type)
    elseif complex_request_admit(cmd_type, from_pid) then
      M._shop_bag_take(cmd_data, from_pid)
    end
    return
  end

  -- Not input-locked: the host takes it while it waits in its own sync start.
  if cmd_type == M.START_REFUSED then
    if not M.is_host or from_pid == HOST_PID or from_pid == M.local_player_id then
      note_drop("start_refused not from a joiner to the host", from_pid, cmd_type)
      return
    end
    local clean, bad = M.start_refused_clean(cmd_data)
    if not clean then
      note_drop("start_refused bad " .. tostring(bad), from_pid, cmd_type)
      return
    end
    cmd_data = clean
    local seen = M._start_refused_logged
    local out = log.debug
    if not seen[clean.round_id] and M._start_refused_info < M.START_REFUSED_INFO_MAX then
      seen[clean.round_id] = true
      M._start_refused_info = M._start_refused_info + 1
      out = log.info
    end
    out("START_REFUSED from P%d: round %d %s:%d (%s)", from_pid, clean.round_id,
      clean.campaign, clean.level_idx, clean.why)
  end

  if VOTED_CMDS[cmd_type] and not M.is_host and not from_host(from_pid) then
    note_drop("voted command from a non-host", from_pid, cmd_type)
    return
  end

  -- An immediate tap would run at a tick of the sender's choosing.
  if cmd_type == M.TAP_CMD then
    note_drop("tap outside tick_cmds", from_pid, cmd_type)
    return
  end

  if not has_cmd_handler(cmd_type) then
    note_drop("game_cmd type with no handler", from_pid, cmd_type, 40)
    return
  end
  if not from_host(from_pid) and not M.CLIENT_IMMEDIATE_CMDS[cmd_type] then
    note_drop("immediate type not from a player", from_pid, cmd_type, 40)
    return
  end

  if DEBUG_LOG_CMDS[cmd_type] or not cmd_log_admit(from_pid) then
    log.debug("Received game command from P%d: %s", from_pid, cmd_type)
  else
    log.info("Received game command from P%d: %s", from_pid, cmd_type)
  end
  -- Only once command_exec took the hero_select (its drop count did not move).
  if cmd_type == "hero_select" then
    local drops = M._exec_drop_total()
    command_exec.execute(cmd_type, cmd_data, from_pid)
    if drops ~= nil and M._exec_drop_total() == drops then
      pcall(function()
        require("mod.net.thunder_link").note_hero_select(cmd_data, from_pid, M.local_player_id)
      end)
    end
    return
  end
  if cmd_type == "level_loaded" and M.is_host and M._rejoin_away[from_pid] ~= nil then
    M._rejoin_level_loaded(cmd_data, from_pid)
    return
  end
  if cmd_type == "quit_level" and not M.is_host and from_host(from_pid) then
    M.note_quit_gems()
  end
  command_exec.execute(cmd_type, cmd_data, from_pid)
end

function M.handle_disconnect(reason)
  log.info("Disconnected: %s", reason or "unknown")
  pcall(function()
    local gg = get_game_gui()
    local st = gg and gg.game and gg.game.store
    if st then require("mod.net.shop_item").note_zero_gems(st, "disconnect") end
  end)
  M.enabled = false
  M.lobby_ready = false
  M.game_paused = false
  ownership.disable()
  local vote_ok, vote_err = pcall(vote.close, "disconnected")
  if not vote_ok then log.error("VOTE close failed: %s", short(vote_err, 160)) end
  if not M.is_host then end_joiner_session("connection lost") end
end

local RECV_INFO_PER_S = 20
M._recv_log = {}   -- pid -> {at = window start, n = lines, cut = moved to debug}

local function recv_log_admit(pid)
  local now = wall_now()
  local w = M._recv_log[pid]
  if w == nil or now - w.at >= 1 or now < w.at then
    if w ~= nil and w.cut > 0 then
      log.info("Received tick lines from P%s over %d/s: %d went to debug",
          tostring(pid), RECV_INFO_PER_S, w.cut)
    end
    w = {at = now, n = 0, cut = 0}
    M._recv_log[pid] = w
  end
  w.n = w.n + 1
  if w.n <= RECV_INFO_PER_S then return true end
  w.cut = w.cut + 1
  return false
end

function M.handle_tick_cmds(packet)
  local from_pid = packet.from_pid   -- transport pid, checked in handle_packet
  -- The host stamps every tick_cmds, so one without ep is treated as old.
  if from_host(from_pid) and (packet.ep == nil or old_epoch(packet.ep)) then
    note_old_epoch("tick_cmds", packet.ep)
    return
  end
  -- A client's tick_cmds from another run counts the old run's net ticks.
  if M.is_host and packet.ep ~= M._restart_epoch then
    note_old_epoch("client tick_cmds", packet.ep)
    return
  end
  local net_tick = packet.net_tick
  local state_hash = packet.state_hash
  local cmds = packet.cmds
  if cmds == nil then cmds = {} end
  if not is_whole(net_tick) or math.abs(net_tick - M.current_net_tick) > NET_TICK_WINDOW then
    note_drop("tick_cmds bad net_tick", from_pid, net_tick)
    return
  end
  if not is_whole(state_hash) or state_hash < 0 or state_hash >= HASH_LIMIT then
    note_drop("tick_cmds bad state_hash", from_pid, state_hash)
    return
  end
  if type(cmds) ~= "table" or #cmds > MAX_TICK_CMDS then
    note_drop("tick_cmds bad cmds", from_pid, type(cmds) == "table" and #cmds or type(cmds))
    return
  end

  -- Commands come only from the host's tick_cmds; a client's tick_cmds carry its hash only.
  if #cmds > 0 then
    if not from_host(from_pid) then
      note_drop("commands in a non-host tick_cmds", from_pid, #cmds)
      cmds = {}
    else
      local kept = {}
      for i = 1, #cmds do
        if is_tick_cmd(cmds[i]) then kept[#kept + 1] = cmds[i] end
      end
      if #kept < #cmds then
        note_drop("tick_cmds bad command entries", from_pid, #cmds - #kept)
      end
      cmds = kept
    end
  end
  -- Bound parked commands so a host can't hold NET_TICK_WINDOW ticks of them in our heap.
  if #cmds > 0 and net_tick - M.current_net_tick > M.MAX_PARKED_CMD_TICKS then
    note_drop("tick_cmds commands too far ahead", from_pid, net_tick - M.current_net_tick)
    cmds = {}
  end

  local write = recv_log_admit(from_pid) and log.info or log.debug
  write("Received tick %s from P%s (hash=%s, cmds=%s, ra=%s) waiting_for=%s",
      tostring(net_tick), tostring(from_pid), tostring(state_hash), tostring(#cmds),
      short(packet.ra, 8), tostring(M.waiting_for_tick))

  if M.is_host and packet.sa ~= nil then
    if not is_whole(packet.sa) or not is_whole(packet.st)
        or not host_authority.snapshot_ack(from_pid, packet.sa, packet.st) then
      log.debug("snapshot ack refused from P%s (%s %s)", tostring(from_pid),
        short(packet.sa, 12), short(packet.st, 12))
    end
  end

  if from_host(from_pid) then
    note_host_net_tick(net_tick)
    pace_note_arrival(net_tick, packet.ra)   -- client pacing
  end

  local late = net_tick < M.current_net_tick and from_host(from_pid)
  if not M.pending_ticks[net_tick] then M.pending_ticks[net_tick] = {} end
  M.pending_ticks[net_tick][from_pid] = {
    cmds = late and {} or cmds, hash = state_hash, received_at = os.clock(),
  }

  if not M.confirmed_players[net_tick] then M.confirmed_players[net_tick] = {} end
  M.confirmed_players[net_tick][from_pid] = true

  -- Already past this tick: run the commands on arrival (we never freeze for the peer).
  if late and M._late_replay(net_tick, from_pid) then
    late = false
  end
  if late and #cmds > 0 and pause_sync.is_mp_paused() then
    for _, cmd in ipairs(cmds) do
      if cmd.cmd_type then
        M._held_late_push({cmd = cmd, from_pid = from_pid})
      end
    end
    log.debug("Late tick %d from P%s held during pause (%d cmds)",
        net_tick, tostring(from_pid), #cmds)
  elseif late and #cmds > 0 then
    log.debug("Late tick %d from P%s (we're at %d) — executing %d commands now",
        net_tick, tostring(from_pid), M.current_net_tick, #cmds)
    -- Held and carried commands are older, so they go first.
    M.flush_held_late_cmds()
    for _, cmd in ipairs(cmds) do
      if cmd.cmd_type then
        M._late_run({cmd = cmd, from_pid = from_pid})
      end
    end
  end

  if M.game_paused and M.waiting_for_tick then
    local confirmed = M.confirmed_players[M.waiting_for_tick]
    local conf_str = "none"
    if confirmed then
      local parts = {}
      for pid, val in pairs(confirmed) do
        parts[#parts + 1] = "P" .. tostring(pid) .. "=" .. tostring(val)
      end
      conf_str = table.concat(parts, ",")
    end
    local conn_str = ""
    for pid in pairs(M.connected_players) do
      conn_str = conn_str .. "P" .. tostring(pid) .. " "
    end
    log.info("[CONFIRM_DEBUG] waiting_for=%d from_pid=%s confirmed={%s} connected={%s}",
      M.waiting_for_tick, tostring(from_pid), conf_str, conn_str)

    local all_ready = M.check_all_players_confirmed(M.waiting_for_tick)
    if all_ready then
      log.info("Tick %d confirmed — resuming from pause (was waiting for %d)",
          net_tick, M.waiting_for_tick)
      M.waiting_for_tick = nil
      M.waiting_for_players = {}
      M.game_paused = false
      if M.on_game_resumed then M.on_game_resumed() end
    else
      log.info("[CONFIRM_DEBUG] NOT all ready for tick %d", M.waiting_for_tick)
    end
  end
end

function M.send_game_command(cmd_type, cmd_data, skip_local)
  if not M.lobby_ready then return false end

  local main_hook_ref = package.loaded["mod.main_hook"]
  if main_hook_ref and main_hook_ref._input_locked then
    local allowed = {cursor = true, level_loaded = true, hero_select = true,
                     session_state = true, client_diag = true,
                     host_spawns = true, host_state = true, host_corrections = true,
                     target_sync = true, combat_events = true,
                     host_buff = true, host_aura = true,
                     mp_victory = true, start_refused = true}
    if not allowed[cmd_type] then
      return false
    end
  end

  if PAUSE_CONTROL[cmd_type] then
    return M.send_pause_control(cmd_type, cmd_data)
  end

  if cmd_data and cmd_data._confirmed then
    local cmd = {
      cmd_type = cmd_type,
      cmd_data = cmd_data,
      pid = M.local_player_id,
    }
    table.insert(M.local_commands, cmd)
    log.info("Host queued confirmed command for tick sync: %s", cmd_type)
    return true
  end

  if is_host_authority(cmd_type) then
    if M.is_host then
      -- Catches host input that bypasses the UI block (e.g. the debug wave call).
      if host_drops_client_cmd(cmd_type, M.local_player_id) then return false end
      if not plot_admit(cmd_type, cmd_data, M.local_player_id) then return false end
      if cmd_type == "set_rally" and not M._set_rally_admit(cmd_data, M.local_player_id) then
        return false
      end
      if HOST_AUTHORITY_SIMPLE[cmd_type] then
        if cmd_type == M.TAP_CMD then
          cmd_data = tap_admit(cmd_data, M.local_player_id)
          if not cmd_data then return false end
        end
        if cmd_type == "start_battle" then
          cmd_data = cmd_data or {}
          M.stamp_start_thunder(cmd_data)
          if not M._rebal_stamp_start(cmd_data) then return false end
        end
        local cmd = {
          cmd_type = cmd_type,
          cmd_data = cmd_data or {},
          pid = M.local_player_id,
        }
        table.insert(M.local_commands, cmd)
        if cmd_type == M.TAP_CMD then pcall(M._dragon_queued, cmd_data, M.local_player_id) end
        local out = cmd_type == M.TAP_CMD and log.debug or log.info
        out("Host queued simple command for tick sync: %s", cmd_type)
      else
        if cmd_type == "give_gold" then
          cmd_data = require("mod.net.give_gold").clean(cmd_data, M.local_player_id, M,
            wall_now())
          if not cmd_data then return false end
        end
        if cmd_type == "use_shop_item" then
          cmd_data = M._shop_clean(cmd_data, M.local_player_id)
          if not cmd_data then return false end
        end
        command_exec.execute(cmd_type, cmd_data or {}, M.local_player_id)
      end
    else
      -- Client: request goes to the host; never run locally.
      local packet = {
        action = "game_cmd",
        pid = M.local_player_id,
        cmd_type = cmd_type,
        cmd_data = cmd_data or {},
        ts = os.time(),
      }
      transport.send(protocol.encode(packet))
      local out = cmd_type == M.TAP_CMD and log.debug or log.info
      out("Sent host-authority request: %s", cmd_type)
    end
    return true
  end

  if TICK_SYNCED_COMMANDS[cmd_type] then
    local cmd = {
      cmd_type = cmd_type,
      cmd_data = cmd_data or {},
      pid = M.local_player_id,
    }
    -- One hero_path per hero per boundary (each up to ~2 KB); every side runs only the latest.
    local replaced = false
    if cmd_type == "hero_path" then
      local hero = cmd.cmd_data.hero_template
      for i = #M.local_commands, 1, -1 do
        local q = M.local_commands[i]
        if type(q) == "table" and q.cmd_type == "hero_path" and type(q.cmd_data) == "table"
            and q.cmd_data.hero_template == hero then
          table.remove(M.local_commands, i)
          replaced = true
        end
      end
    end
    table.insert(M.local_commands, cmd)
    local out = replaced and log.debug or log.info
    out("Queued tick-synced result: %s%s", cmd_type, replaced and " (replaced this hero's earlier one)" or "")
    return true
  end

  if cmd_type == M.START_REFUSED then
    local clean, bad = M.start_refused_clean(cmd_data)
    if M.is_host or not clean then
      log.error("start_refused not sent: %s", M.is_host and "this is the host"
        or ("bad " .. tostring(bad)))
      return false
    end
    cmd_data, skip_local = clean, true
  end

  local packet = stamp_epoch({
    action = "game_cmd",
    pid = M.local_player_id,
    cmd_type = cmd_type,
    cmd_data = cmd_data or {},
    ts = os.time(),
  })
  transport.send(protocol.encode(packet))
  if not skip_local then
    command_exec.execute(cmd_type, cmd_data, M.local_player_id)
  end
  if DEBUG_LOG_CMDS[cmd_type] then
    log.debug("Sent game command: %s (immediate)", cmd_type)
  else
    log.info("Sent game command: %s (immediate)", cmd_type)
  end
  return true
end

function M.execute_game_command(cmd_type, cmd_data, from_pid)
  command_exec.execute(cmd_type, cmd_data, from_pid)
end

function M.send_call_wave() return M.send_game_command("call_wave", {}) end
function M.send_pause() return M.send_game_command("pause", {}) end
function M.send_resume() return M.send_game_command("resume", {}) end

function M.send_build_tower(holder_id, tower_type)
  return M.send_game_command("build_tower", {
    holder_id = holder_id, tower_type = tower_type,
  })
end

function M.send_sell_tower(holder_id)
  return M.send_game_command("sell_tower", { holder_id = holder_id })
end

function M.send_move_hero(hero_template, wx, wy)
  return M.send_game_command("move_hero", {
    hero_template = hero_template, wx = wx, wy = wy,
  })
end

-- Kept for that hero, so every resend of the same pick carries its status too.
M._pick_status = nil  -- {t, xp, skills}
function M.send_hero_select(hero_template, status)
  if type(status) == "table" and type(hero_template) == "string" then
    M._pick_status = { t = hero_template, xp = status.xp, skills = status.skills }
  elseif not (M._pick_status and M._pick_status.t == hero_template) then
    M._pick_status = nil
  end
  hero.set_player_hero(M.local_player_id, hero_template)
  pcall(function()
    local lobby = require("mod.ui.lobby")
    if lobby.refresh_connected then lobby.refresh_connected() end
  end)
  return M.send_game_command("hero_select", M._hero_select_body(hero_template), true)
end

function M._hero_select_body(hero_template)
  local hero_xp = 0
  local hero_skills = {}
  local ps = M._pick_status
  if ps and ps.t == hero_template then
    return require("mod.net.thunder_link").hero_fields({
      player_id = M.local_player_id,
      hero_template = hero_template,
      hero_xp = tonumber(ps.xp) or 0,
      hero_skills = type(ps.skills) == "table" and ps.skills or {},
      hero_rec = true,
    })
  end
  pcall(function()
    local screen_map = package.loaded["all-desktop.screen_map"]
        or package.loaded["screen_map"]
    if screen_map and screen_map.user_data and screen_map.user_data.heroes then
      local status = screen_map.user_data.heroes.status
          and screen_map.user_data.heroes.status[hero_template]
      if status then
        hero_xp = status.xp or 0
        hero_skills = status.skills or {}
      end
    end
  end)

  return require("mod.net.thunder_link").hero_fields({
    player_id = M.local_player_id,
    hero_template = hero_template,
    hero_xp = hero_xp,
    hero_skills = hero_skills,
  })
end

function M._thunder_step(now)
  require("mod.net.thunder_link").step(M.is_host, transport, now, M._thunder_resend)
end

function M._thunder_resend()
  local my_hero = hero.get_player_hero(M.local_player_id)
  if type(my_hero) == "string" and my_hero ~= "" then M.send_hero_select(my_hero) end
end

function M.stamp_start_thunder(cmd_data)
  if M.is_host then M._send_upgrades_at_start() end
  -- Ahead of start_battle on the same reliable channel.
  if M.is_host then pcall(M.send_roster, "start") end
  return require("mod.net.thunder_link").stamp_start(cmd_data, M.is_host)
end

function M.apply_start_thunder(cmd_data, from_pid)
  return require("mod.net.thunder_link").apply_start(cmd_data, from_pid, M.is_host)
end

-- A fixed table, not the loaded module: session_state can arrive before the game loads upgrades.
local KR1_UPGRADE_ORDER = {
  "reinforcements", "archers", "engineers", "rain", "barracks", "mages",
}
local UPGRADE_ORDER = {
  kr1 = KR1_UPGRADE_ORDER,
  kr2 = KR1_UPGRADE_ORDER,
  kr3 = {"reinforcements", "archers", "rocks", "thunder", "barracks", "mages"},
}
local UPGRADE_SHORT = {
  reinforcements = "reinf", archers = "arch", engineers = "eng", rain = "rain",
  barracks = "bar", mages = "mage", rocks = "rocks", thunder = "thunder",
}
local NO_UPGRADES = {}

local function upgrade_order()
  local g = rawget(_G, "KR_GAME")
  if g == nil then return KR1_UPGRADE_ORDER end
  return type(g) == "string" and UPGRADE_ORDER[g] or NO_UPGRADES
end

function M._upgrade_game()
  local g = rawget(_G, "KR_GAME")
  if g == nil then return "kr1" end
  return type(g) == "string" and rawget(UPGRADE_ORDER, g) and g or nil
end

M._UPGRADE_CLASS_SET = {}
for game, order in pairs(UPGRADE_ORDER) do
  local set = {}
  for _, class in ipairs(order) do set[class] = true end
  M._UPGRADE_CLASS_SET[game] = set
end

function M.get_local_upgrades()
  local upgrades = {}
  pcall(function()
    local screen_map = package.loaded["all-desktop.screen_map"]
        or package.loaded["screen_map"]
    if screen_map and screen_map.user_data and screen_map.user_data.upgrades then
      local u = screen_map.user_data.upgrades
      for _, class in ipairs(upgrade_order()) do upgrades[class] = u[class] or 0 end
    end
  end)
  return upgrades
end

function M.get_local_hero_status()
  local status = { xp = 0, skills = {} }
  pcall(function()
    local screen_map = package.loaded["all-desktop.screen_map"]
        or package.loaded["screen_map"]
    if screen_map and screen_map.user_data and screen_map.user_data.heroes then
      local selected = screen_map.user_data.heroes.selected
      local hero_status = screen_map.user_data.heroes.status
          and screen_map.user_data.heroes.status[selected]
      if hero_status then
        status.xp = hero_status.xp or 0
        status.skills = hero_status.skills or {}
      end
    end
  end)
  return status
end

function M.send_session_state()
  if not M.is_host then return end
  local body = M._upgrades_body()
  if not body then
    log.debug("Session state not sent: no upgrade tree read yet")
    M.sync_lobby_pick()
    return
  end
  M._sent_upgrades = body
  log.info("Sending session state (host upgrades, seq %d:%s) to peers", body.seq,
    M._upgrade_games_text(body))
  local data = { upgrades = body, host_pid = M.local_player_id }
  M._add_pick_fields(data)
  M.send_game_command("session_state", data, true)  -- skip_local, host doesn't need to apply its own upgrades
end

function M._add_pick_fields(data)
  local ok, t = pcall(require, "mod.coop.thunder")
  if not (ok and type(t) == "table" and type(t.host_pick_fields) == "function") then
    return false
  end
  local fok, f = pcall(t.host_pick_fields)
  if not (fok and type(f) == "table") then return false end
  data.thunder_pick, data.thunder_pick_source = f.thunder_pick, f.thunder_pick_source
  return data.thunder_pick ~= nil
end

function M.sync_lobby_pick()
  if not (M.is_host and M.enabled and M.lobby_ready) then return false end
  if M.get_connected_player_count() < 2 then return false end
  local data = {}
  if not M._add_pick_fields(data) then return false end
  return M.send_game_command("session_state", data, true) ~= false
end

M.LOBBY_PICK_MAX = 32
M._lobby_pick_n = 0
M.PICK_SOURCE_LEN_MAX = 16

function M._apply_lobby_pick(cmd_data, from_pid)
  if type(cmd_data) ~= "table" or cmd_data.thunder_pick == nil then return false end
  if not from_host(from_pid) then
    note_drop("lobby pick from a non-host", from_pid, "")
    return false
  end
  if not (M.enabled and M.lobby_ready) then return false end
  local pick, source = cmd_data.thunder_pick, cmd_data.thunder_pick_source
  if pick ~= "rain" and pick ~= "thunder" then
    note_drop("bad lobby pick", from_pid, type(pick))
    return false
  end
  if type(source) ~= "string" or #source > M.PICK_SOURCE_LEN_MAX then source = nil end
  local ok, t = pcall(require, "mod.coop.thunder")
  if not (ok and type(t) == "table" and type(t.set_lobby_pick) == "function") then
    return false
  end
  local src = type(t.SOURCES) == "table" and source and t.SOURCES[source] and source
    or "host"
  local old = t._lobby_pick
  if type(old) == "table" and old.pick == pick and old.source == src then return true end
  if M._lobby_pick_n >= M.LOBBY_PICK_MAX then
    if M._lobby_pick_n == M.LOBBY_PICK_MAX then
      M._lobby_pick_n = M._lobby_pick_n + 1
      log.info("Lobby pick changes over %d this session: the rest are ignored",
        M.LOBBY_PICK_MAX)
    end
    return false
  end
  M._lobby_pick_n = M._lobby_pick_n + 1
  local sok, taken, why = pcall(t.set_lobby_pick, pick, source)
  if not (sok and taken) then
    log.error("Lobby pick not taken (%s)", sok and "refused" or "error")
    return false
  end
  return true
end

-- One tree per game so shared class names never mix; the whole body is taken or none of it.
-- Loops stop at the first key outside their allowlist, so a hostile body costs bounded work.
local UPGRADE_LEVEL_MAX = 5
M.UPGRADE_SEQ_MAX = 2147483647
M.UPGRADE_INFO_MAX = 8        -- "kept" info lines per session
M.UPGRADE_GAMES = { "kr1", "kr2", "kr3" }   -- the log order

local function upgrade_level_ok(v)
  return type(v) == "number" and v >= 0 and v <= UPGRADE_LEVEL_MAX and v == math.floor(v)
end

function M._clean_tree(game, tree)
  if type(tree) ~= "table" then return nil end
  local set, clean, n = M._UPGRADE_CLASS_SET[game], {}, 0
  for k, v in pairs(tree) do
    if not rawget(set, k) or not upgrade_level_ok(v) then return nil end
    clean[k] = v
    n = n + 1
  end
  if n ~= #UPGRADE_ORDER[game] then return nil end
  return clean
end

local function clean_upgrades(body)
  if type(body) ~= "table" then return nil, "not a table" end
  local trees, seq = {}, nil
  for k, v in pairs(body) do
    if k == "seq" then
      if not (type(v) == "number" and v >= 1 and v <= M.UPGRADE_SEQ_MAX
          and v == math.floor(v)) then
        return nil, "bad seq"
      end
      seq = v
    elseif type(k) == "string" and rawget(UPGRADE_ORDER, k) then
      local tree = M._clean_tree(k, v)
      if not tree then return nil, "bad tree" end
      trees[k] = tree
    else
      return nil, "unknown key"
    end
  end
  if not seq then return nil, "no seq" end
  if next(trees) == nil then return nil, "no tree" end
  return trees, seq
end

local function same_upgrades(a, b)
  if type(a) ~= "table" or type(b) ~= "table" then return false end
  for game, order in pairs(UPGRADE_ORDER) do
    local ta, tb = a[game], b[game]
    if type(ta) ~= type(tb) then return false end
    if type(ta) == "table" then
      for _, class in ipairs(order) do
        if ta[class] ~= tb[class] then return false end
      end
    end
  end
  return true
end

-- A tree changes only on its own game's upgrade screen, so an earlier leg's read stays valid.
M._host_trees = {}
M._upgrade_seq = 0   -- the host's last seq, per process
M._host_disk_filled = false

function M._read_live_tree()
  local game = M._upgrade_game()
  if game then
    local u, tree = M.get_local_upgrades(), {}
    for _, class in ipairs(UPGRADE_ORDER[game]) do
      if not upgrade_level_ok(u[class]) then return M._host_trees end
      tree[class] = u[class]
    end
    M._host_trees[game] = tree
  end
  return M._host_trees
end

M.DISK_WHY_MAX = 60   -- characters of a reader's reason in the log line

-- Any other reason (a caught error can hold a path) goes to the peer only as "read error".
M.DISK_WHY_OK = {
  "^unknown game$", "^no storage$", "^no home slot file format$",
  "^no co%-op slot index$", "^no rally save for kr[123]$", "^no filesystem$",
  "^no file [%w_%-]+%.lua$", "^file [%w_%-]+%.lua size [%w%.%+%-]+$",
  "^file [%w_%-]+%.lua unreadable$", "^file [%w_%-]+%.lua has no upgrades$",
  "^more than %d+ upgrades$",
}

function M._disk_why(why)
  if type(why) == "string" then
    for _, pat in ipairs(M.DISK_WHY_OK) do
      if why:find(pat) then return why end
    end
  end
  log.debug("Home tree read error: %s", tostring(why):sub(1, 120))
  return "read error"
end

-- The save file is untrusted: its values go into a packet every joiner applies.
-- A disk tree never replaces a live one.
function M._fill_disk_trees()
  if M._host_disk_filled then return end
  M._host_disk_filled = true
  local ok_fs, fs = pcall(require, "mod.coop.fuse_switch")
  local parts = {}
  for _, game in ipairs(M.UPGRADE_GAMES) do
    local state
    if M._host_trees[game] then
      state = "live"
    elseif not (ok_fs and type(fs) == "table"
        and type(fs.read_home_upgrades) == "function") then
      state = "missing(no reader)"
    else
      local ok, up, why = pcall(fs.read_home_upgrades, game)
      if not ok then
        log.debug("Home tree read error: %s", tostring(up):sub(1, 120))
        up, why = nil, "read error"
      elseif up == nil then
        why = M._disk_why(why)
      end
      local disk, text = nil, {}
      if type(up) == "table" then
        disk = {}
        for _, class in ipairs(UPGRADE_ORDER[game]) do
          local v = rawget(up, class)
          if not upgrade_level_ok(v) then
            disk, why = nil, "bad level " .. class
            break
          end
          disk[class] = v
          text[#text + 1] = string.format("%s=%d", UPGRADE_SHORT[class] or class, v)
        end
        disk = disk and M._clean_tree(game, disk)
      end
      if disk then
        M._host_trees[game] = disk
        state = "disk(" .. table.concat(text, " ") .. ")"
      else
        why = (tostring(why or "no tree"):gsub("[^%w_%.%- ]", "?"))
        state = "missing(" .. why:sub(1, M.DISK_WHY_MAX) .. ")"
      end
    end
    parts[#parts + 1] = game .. "=" .. state
  end
  log.info("Host home trees (once a session): %s", table.concat(parts, " "))
end

function M._read_host_trees()
  M._read_live_tree()
  M._fill_disk_trees()
  return M._host_trees
end

function M.host_tree(game)
  local trees = M._kept_upgrades
  if M.is_host then trees = M._host_trees end
  local tree = type(trees) == "table" and type(game) == "string" and rawget(trees, game)
  if type(tree) ~= "table" then return nil end
  local out = {}
  for class, level in pairs(tree) do out[class] = level end
  return out
end

function M._upgrades_body()
  local trees = M._read_host_trees()
  if next(trees) == nil or M._upgrade_seq >= M.UPGRADE_SEQ_MAX then return nil end
  M._upgrade_seq = M._upgrade_seq + 1
  local body = { seq = M._upgrade_seq }
  for game, tree in pairs(trees) do
    local copy = {}
    for k, v in pairs(tree) do copy[k] = v end
    body[game] = copy
  end
  return body
end

function M._upgrade_games_text(trees)
  local out = ""
  for _, game in ipairs(M.UPGRADE_GAMES) do
    if type(trees[game]) == "table" then out = out .. " " .. game end
  end
  return out
end

function M._upgrade_view()
  local kept, game = M._kept_upgrades, M._upgrade_game()
  local tree = type(kept) == "table" and game and kept[game]
  if type(tree) ~= "table" then return nil end
  local copy = {}
  for k, v in pairs(tree) do copy[k] = v end
  return copy
end

local function upgrades_text(u, order)
  local parts = {}
  for _, class in ipairs(order or upgrade_order()) do
    parts[#parts + 1] = string.format("%s=%d", UPGRADE_SHORT[class] or class, u[class] or 0)
  end
  return table.concat(parts, " ")
end

local function joiner_session()
  local ok, joined = pcall(function()
    return require("mod.coop.save_sync").is_joiner_session()
  end)
  return ok and joined == true
end

-- With no host tree for this game every class plays 0, never this side's own slot.
local function host_upgrade_levels()
  local kept = M._kept_upgrades
  if M.is_host or type(kept) ~= "table" or not joiner_session() then return nil end
  local game = M._upgrade_game()
  local tree = game and kept[game]
  if type(tree) ~= "table" then tree = nil end
  local levels = {}
  for _, class in ipairs(upgrade_order()) do levels[class] = tree and tree[class] or 0 end
  return levels, tree ~= nil
end

-- sys.level:init re-reads the slot from disk and calls set_levels at every start and restart.
function M.install_upgrade_hook()
  M._session_upgrades = M._upgrade_view()
  local UP = package.loaded["upgrades"]
  if type(UP) ~= "table" or type(UP.set_levels) ~= "function" then
    if not M._upgrade_hook_error_logged then
      M._upgrade_hook_error_logged = true
      log.error("Upgrades module not loaded: levels play this side's own upgrades")
    end
    return false
  end
  if not UP._mp_original_set_levels then UP._mp_original_set_levels = UP.set_levels end
  UP.set_levels = function(self, levels)
    local ok, host, sent = pcall(host_upgrade_levels)
    if ok and host then
      log.info("Level upgrades from the host: %s%s", upgrades_text(host),
        sent and "" or " (no host tree for this game)")
      return UP._mp_original_set_levels(self, host)
    end
    return UP._mp_original_set_levels(self, levels)
  end
  return true
end

-- After a mid-level Disconnect save_sync stays "joined" until the level is left, so check the session too.
function M.apply_session_upgrades(upgrades)
  -- command_exec stored the raw packet table here; put the validated view back first.
  M._session_upgrades = M._upgrade_view()
  local why = nil
  if M.is_host then
    why = "hosting"
  elseif not (M.enabled and M.lobby_ready) then
    why = "session over"
  elseif not joiner_session() then
    why = "not joined"
  end
  if why then
    M._session_upgrades, M._kept_upgrades, M._upgrade_seq_seen = nil, nil, nil
    log.debug("Host upgrades not kept (%s)", why)
    return
  end
  local trees, seq = clean_upgrades(upgrades)
  if not trees then
    local out = M._upgrade_drop_logged and log.debug or log.info
    M._upgrade_drop_logged = true
    out("Dropped a bad session_state from the host (%s); kept upgrades unchanged", seq)
    return
  end
  if M._upgrade_seq_seen and seq <= M._upgrade_seq_seen then
    log.debug("Dropped a stale session_state (seq %d, kept %d)", seq, M._upgrade_seq_seen)
    return
  end
  local prev, kept = M._kept_upgrades, {}
  if type(prev) == "table" then
    for game, tree in pairs(prev) do kept[game] = tree end
  end
  for game, tree in pairs(trees) do kept[game] = tree end
  local changed = not same_upgrades(kept, prev)
  M._kept_upgrades, M._upgrade_seq_seen = kept, seq
  M.install_upgrade_hook()   -- sets the view (_session_upgrades)
  local game = M._upgrade_game()
  local text = (game and kept[game]) and upgrades_text(kept[game]) or "none for this game"
  for _, g in ipairs(M.UPGRADE_GAMES) do
    if g ~= game and kept[g] then
      text = string.format("%s %s: %s", text, g, upgrades_text(kept[g], UPGRADE_ORDER[g]))
    end
  end
  local info = changed and (M._upgrade_info_lines or 0) < M.UPGRADE_INFO_MAX
  if info then M._upgrade_info_lines = (M._upgrade_info_lines or 0) + 1 end
  local out = info and log.info or log.debug
  out("Host upgrades kept in memory (level use only, seq %d): %s", seq, text)
end

M._session_upgrades = nil

local function on_slot_saved()
  if not (M.is_host and M.enabled and M.lobby_ready) then return end
  if M.get_connected_player_count() < 2 then return end
  if same_upgrades(M._read_host_trees(), M._sent_upgrades) then return end
  M.send_session_state()
end

-- Before start_battle on the same reliable channel, so the joiner's level plays the host's tree.
function M._send_upgrades_at_start()
  if not (M.is_host and M.enabled and M.lobby_ready) then return end
  if M.get_connected_player_count() < 2 then return end
  local ok, err = pcall(M.send_session_state)
  if not ok then log.error("Upgrades at start not sent: %s", tostring(err):sub(1, 120)) end
end

-- Once per process: hump.signal handlers are never cleared.
function M.register_upgrade_resend()
  if M._upgrade_resend_registered then return end
  local signal = package.loaded["hump.signal"]
  if type(signal) ~= "table" or type(signal.register) ~= "function" then return end
  M._upgrade_resend_registered = true
  signal.register("slot-saved", function()
    local ok, err = pcall(on_slot_saved)
    if not ok then log.error("Upgrade resend failed: %s", tostring(err):sub(1, 120)) end
  end)
end

function M.send_use_power_1(wx, wy, skip_local)
  local batches = powers.generate_fireball_batches(wx, wy,
      (os.time() % 100000) * 1000 + math.random(1, 999))

  return M.send_game_command("use_power_1", {
    wx = wx, wy = wy, batches = batches,
  }, skip_local)
end

function M.send_use_power_2(wx, wy, skip_local)
  return M.send_game_command("use_power_2", { wx = wx, wy = wy }, skip_local)
end

-- KR1 and Frontiers top out at 3 (4 throws); Origins allows 4.
local LEVEL_DIFFICULTY_MIN = 1
local function level_difficulty_max()
  local ok, n = pcall(function()
    return require("mod.coop.game_profile").max_difficulty()
  end)
  if not ok or type(n) ~= "number" or n ~= math.floor(n) or n < 1 then return 3 end
  return math.min(n, 4)
end

-- store.level_difficulty is what the level really runs on, not the slot setting.
function M.send_level_info()
  local store = nil
  pcall(function()
    local game_gui = package.loaded["all-desktop.game_gui"]
        or package.loaded["game_gui"]
    if game_gui and game_gui.game then store = game_gui.game.store end
  end)
  if store then
    local data = {
      level_idx = store.level_idx or 0, level_mode = store.level_mode or 0,
    }
    local diff = store.level_difficulty
    if type(diff) == "number" and diff == math.floor(diff)
        and diff >= LEVEL_DIFFICULTY_MIN and diff <= level_difficulty_max() then
      data.level_difficulty = diff
    else
      log.error("level_info sent without level_difficulty: store has %s %s",
        type(diff), tostring(diff):sub(1, 20))
    end
    -- skip_local: the handler compares against the peer's level, not ours.
    return M.send_game_command("level_info", data, true)
  end
  return false
end

function M.send_ready_to_start()
  M.local_ready = true
  return M.send_game_command("ready_to_start", {})
end

function M.send_start_battle(level_idx, level_mode)
  return M.send_game_command("start_battle", {
    level_idx = level_idx, level_mode = level_mode or 1,
  })
end

-- Written while the level's store is still live.
function M.note_quit_gems()
  local mh = package.loaded["mod.main_hook"]
  if type(mh) == "table" and mh.in_game ~= true then return false end
  local ok, logged = pcall(function()
    local gg = get_game_gui()
    local st = gg and gg.game and gg.game.store
    return st ~= nil and require("mod.net.shop_item").note_zero_gems(st, "quit")
  end)
  return ok and logged == true
end

function M.send_quit_level()
  M.note_quit_gems()
  return M.send_game_command("quit_level", {})
end

M._last_cursor_send = 0
M.CURSOR_SEND_INTERVAL = 0.2

function M.send_cursor(x, y)
  return M.send_game_command("cursor", {x = x, y = y}, true)
end

function M.maybe_broadcast_cursor()
  if not M.lobby_ready then return end
  local now = os.clock()
  if now - M._last_cursor_send < M.CURSOR_SEND_INTERVAL then return end
  local x, y = coop_ui.get_local_cursor()
  if x > 0 and y > 0 then
    M.send_cursor(x, y)
    M._last_cursor_send = now
  end
end

M._original_math_random = nil
M._deterministic_seed = 0
M._deterministic_counter = 0

local function deterministic_random(a, b)
  M._deterministic_counter = (M._deterministic_counter * 1103515245 + 12345) % 2147483648
  local value = M._deterministic_counter / 2147483648
  if a == nil then return value
  elseif b == nil then return math.floor(value * a) + 1
  else return math.floor(value * (b - a + 1)) + a
  end
end

function M.install_deterministic_random(seed)
  if M._original_math_random then
    M._deterministic_seed = seed
    M._deterministic_counter = seed
    return
  end
  M._original_math_random = math.random
  M._deterministic_seed = seed
  M._deterministic_counter = seed
  math.random = deterministic_random
end

function M.restore_original_random()
  if M._original_math_random then
    math.random = M._original_math_random
    M._original_math_random = nil
  end
end

function M.generate_seed(lobby_id)
  if not lobby_id then return 12345 end
  local h = 0
  for i = 1, #lobby_id do
    h = (h * 31 + string.byte(lobby_id, i)) % 2147483647
  end
  return h + 1
end

function M.queue_command(cmd)
  if not M.enabled then return end
  -- Clients drop legacy numeric commands from tick_cmds, so the host must not run them either.
  if type(cmd) ~= "table" or not is_cmd_type(cmd.cmd_type) then
    log.debug("[TICK_CMDS] legacy command not queued (type=%s)",
      short(type(cmd) == "table" and cmd.type or cmd))
    return
  end
  if host_drops_client_cmd(cmd.cmd_type, M.local_player_id) then return end
  cmd.net_tick = M.current_net_tick
  cmd.pid = M.local_player_id
  table.insert(M.local_commands, cmd)
end

function M.get_commands_for_tick(net_tick)
  local all_cmds = {}
  local sent = M.sent_ticks[net_tick]
  if sent and sent.cmds then
    for _, cmd in ipairs(sent.cmds) do table.insert(all_cmds, cmd) end
  end
  local pending = M.pending_ticks[net_tick]
  if pending then
    for pid, player_data in pairs(pending) do
      if pid ~= M.local_player_id and player_data.cmds then
        for _, cmd in ipairs(host_filter_locked_cmds(player_data.cmds, pid)) do
          cmd.pid = cmd.pid or pid
          table.insert(all_cmds, cmd)
        end
      end
    end
  end
  return all_cmds
end

function M.execute_tick_commands(net_tick)
  local all_cmds = M.get_commands_for_tick(net_tick)
  local pending = M.pending_ticks[net_tick]
  if not M.is_host and pending and pending[HOST_PID] and net_tick > M._host_ticks_ran then
    M._host_ticks_ran = net_tick
  end

  -- Sort by player ID for deterministic execution order
  table.sort(all_cmds, function(a, b)
    local a_pid = a.pid or 0
    local b_pid = b.pid or 0
    return a_pid < b_pid
  end)

  if #all_cmds > 0 then
    log.info("Executing %d commands for net tick %d", #all_cmds, net_tick)
  end

  for _, cmd in ipairs(all_cmds) do
    if cmd.cmd_type then
      local from_pid = cmd.pid or 0
      local out = (from_pid == HOST_PID or cmd_log_admit(from_pid)) and log.info or log.debug
      out("  Tick-exec: %s from P%d", cmd.cmd_type, from_pid)
      if not M.is_host and M._late_carry_count() > 0 then
        -- Older late commands still carry over, so this one goes behind them.
        M._late_run({cmd = cmd, from_pid = from_pid})
      else
        pcall(function()
          command_exec.execute(cmd.cmd_type, cmd.cmd_data, from_pid)
        end)
      end
    elseif cmd.type then
      pcall(function()
        commands.execute_command(cmd, M.store, M.simulation)
      end)
    end
  end
  return #all_cmds
end

function M.check_all_players_confirmed(net_tick)
  local confirmed = M.confirmed_players[net_tick]
  if not confirmed then return false end
  for pid in pairs(M.connected_players) do
    if pid ~= M.local_player_id and not confirmed[pid] then return false end
  end
  return true
end

function M.get_missing_players(net_tick)
  local missing = {}
  local confirmed = M.confirmed_players[net_tick] or {}
  for pid in pairs(M.connected_players) do
    if pid ~= M.local_player_id and not confirmed[pid] then
      missing[#missing + 1] = pid
    end
  end
  return missing
end

-- Results stamped from the previous frame's start tick leave in the next frame's flush.
local function result_age(game_tick)
  local prev = M._frame_tick_prev
  if not M.is_host or type(prev) ~= "number" or type(game_tick) ~= "number" then
    return nil
  end
  local age = game_tick - prev
  if age < 0 or age > M.PACE_RA_MAX then return nil end
  return age
end

-- A packet over the peer's read buffer is truncated and lost; overflow waits for the next net tick.
M.TICK_CMDS_MAX_BYTES = 8192
M._tick_carry_n = 0   -- net ticks this level that carried commands over

-- The packet's array is the cmds' encodings joined by commas, so the sum is exact.
local function split_tick_cmds(base, cmds)
  local total = base
  for i, cmd in ipairs(cmds) do
    local ok, s = pcall(protocol.encode, cmd)
    local bytes = (ok and #s or 0) + (i > 1 and 1 or 0)
    if i > 1 and total + bytes > M.TICK_CMDS_MAX_BYTES then
      local keep, rest = {}, {}
      for j = 1, i - 1 do keep[j] = cmds[j] end
      for j = i, #cmds do rest[#rest + 1] = cmds[j] end
      return keep, rest
    end
    total = total + bytes
  end
  return cmds, nil
end

local function send_tick_cmds_packet(net_tick, state_hash, cmds, player_id, game_tick)
  local packet = stamp_epoch(protocol.make_tick_cmds_packet(net_tick, state_hash, cmds,
    player_id))
  packet.ra = result_age(game_tick)
  if not M.is_host then
    packet.ep = M._restart_epoch   -- the host drops another run's ticks
    local ok, sa, st = pcall(host_authority.snapshot_ack_state)
    if ok and sa ~= nil then packet.sa, packet.st = sa, st end
  end
  local data = protocol.serialize_packet(packet)
  local rest
  if type(data) == "string" and #data > M.TICK_CMDS_MAX_BYTES and #cmds > 1 then
    packet.cmds = {}
    packet.cmds, rest = split_tick_cmds(#protocol.serialize_packet(packet), cmds)
    data = protocol.serialize_packet(packet)
  end
  if transport and transport.send then return transport.send(data), packet.cmds, rest end
  log.error("No transport available to send tick commands")
  return false, packet.cmds, rest
end

function M.on_net_tick_boundary(game_tick)
  if not M.enabled or not M.lobby_ready then return true end

  -- Held item uses run before the hash, at the same tick on every side.
  if M.store and type(package.loaded["mod.net.shop_item"]) == "table" then
    pcall(package.loaded["mod.net.shop_item"].run_held, M.store, M)
  end

  if M.is_host and M.store and type(package.loaded["mod.net.shop_item"]) == "table" then
    pcall(package.loaded["mod.net.shop_item"].flush_midas, M.store, M)
  end

  local state_hash = sync_check.compute_state_hash(M.store)

  -- Filter before the send, so no side runs what the host drops.
  M.local_commands = host_filter_locked_cmds(M.local_commands, M.local_player_id, true)
  M.local_commands = host_filter_unpaid_cmds(M.local_commands, M.store)

  local _, sent_cmds, carry = send_tick_cmds_packet(M.current_net_tick, state_hash,
      M.local_commands, M.local_player_id, game_tick)
  if carry then
    M.local_commands = sent_cmds
    M._tick_carry_n = M._tick_carry_n + 1
    local out = M._tick_carry_n == 1 and log.info or log.debug
    out("Tick %s over %d bytes: %d commands sent, %d carried to the next net tick (#%d this level)",
        tostring(M.current_net_tick), M.TICK_CMDS_MAX_BYTES, #sent_cmds, #carry,
        M._tick_carry_n)
  end

  M.sent_ticks[M.current_net_tick] = {
    cmds = M.local_commands, hash = state_hash, sent_at = os.clock(),
  }

  if not M.confirmed_players[M.current_net_tick] then
    M.confirmed_players[M.current_net_tick] = {}
  end
  M.confirmed_players[M.current_net_tick][M.local_player_id] = true

  log.info("Sent tick %s (game_tick=%s, hash=%s, cmds=%s, players=%d)",
      tostring(M.current_net_tick), tostring(game_tick),
      tostring(state_hash), tostring(#M.local_commands), M.player_count)

  M.local_commands = carry or {}
  tap_counts_reset()
  M._complex_reqs, M._complex_reqs_at = {}, wall_now()

  -- Never freeze for the peer: late commands run on arrival in handle_tick_cmds.
  return M.advance_net_tick()
end

function M.advance_net_tick()
  -- No outer pcall here: a detector error must not stop the game or skip this tick's commands.
  local ok, err = pcall(sync_check.check_desync_n_player, M.current_net_tick, M.pending_ticks,
      M.local_player_id, sync_check.compute_state_hash(M.store))
  if not ok then
    M._desync_check_errors = (M._desync_check_errors or 0) + 1
    if M._desync_check_errors <= DROP_LOG_FIRST then
      log.error("Desync check failed at net tick %s: %s", tostring(M.current_net_tick),
        short(err, 160))
    end
  end
  M.execute_tick_commands(M.current_net_tick)

  local oldest_to_keep = M.current_net_tick - 10
  for tick in pairs(M.pending_ticks) do
    if tick < oldest_to_keep then M.pending_ticks[tick] = nil end
  end
  for tick in pairs(M.sent_ticks) do
    if tick < oldest_to_keep then M.sent_ticks[tick] = nil end
  end
  for tick in pairs(M.confirmed_players) do
    if tick < oldest_to_keep then M.confirmed_players[tick] = nil end
  end

  M.current_net_tick = M.current_net_tick + 1

  -- Never reseed math.random here: reseeding mid-tick kills game coroutines.

  return true
end

function M.check_can_advance()
  if not M.game_paused or M.waiting_for_tick == nil then return true end

  if M.check_all_players_confirmed(M.waiting_for_tick) then
    M.waiting_for_tick = nil
    M.waiting_for_players = {}
    M.game_paused = false
    if M.on_game_resumed then M.on_game_resumed() end
    return M.advance_net_tick()
  end

  local wait_time = (os.clock() - M.wait_start_time) * 1000
  if wait_time > M.CMD_TIMEOUT_MS then
    log.error("Timeout waiting for tick %d (waited %dms) — force-advancing",
        M.waiting_for_tick, math.floor(wait_time))

    M.waiting_for_tick = nil
    M.waiting_for_players = {}
    M.game_paused = false
    if M.on_game_resumed then M.on_game_resumed() end

    rawset(_G, "_mp_last_ping", "PEER TIMEOUT — game desynced")
    rawset(_G, "_mp_last_ping_frame", rawget(_G, "_mp_frame") or 0)

    return M.advance_net_tick()
  end

  return false
end

function M.send_logs()
  if not M.lobby_ready then return end
  local logger = require("mod.logger")
  if not logger.should_send() then return end

  local entries = logger.flush_buffer()
  if #entries == 0 then return end

  pcall(function()
    transport.send(protocol.encode({
      action = "debug_logs",
      pid = M.local_player_id,
      entries = entries,
    }))
  end)
end

-- The body runs once a frame, on the frame's first call; a stub transport gives no gate.
local update_gate = nil
pcall(function()
  local gate = transport_module and transport_module.new_frame_gate()
  if type(gate) == "function" then update_gate = gate end
end)

function M.update()
  if update_gate and not update_gate() then return end
  local mv = M._move_net   -- a world map move runs
  if mv then M._move_frame(mv, wall_now()) end
  M._late_frame_begin()   -- late command budget, once a frame
  -- Must run before main_hook's steps and this frame's flushes.
  if M.is_host and M.store and type(M.store.tick) == "number" then
    M._frame_tick_prev = M._frame_tick
    M._frame_tick = M.store.tick
  end
  pcall(function() command_exec.check_delayed_start() end)

  if rawget(_G, "_mp_reset_hooks_pending") then
    rawset(_G, "_mp_reset_hooks_pending", false)
    M.reset_hooks()
  end

  if transport and transport.update then
    local update_ok, update_err = pcall(transport.update)
    if not update_ok then
      log.error("transport.update() error: %s", tostring(update_err))
    end

    local recv_ok, recv_err = pcall(function()
      local messages = transport.receive_all()
      if M.game_paused then
        M._paused_poll_count = (M._paused_poll_count or 0) + 1
        if M._paused_poll_count % 30 == 1 then
          log.info("[POLL] paused, poll#%d, msgs=%d, waiting_for=%s",
            M._paused_poll_count, #messages, tostring(M.waiting_for_tick))
        end
      end
      -- One pcall per packet: a throwing packet must not drop the rest of this frame's.
      for _, msg in ipairs(messages) do
        local ok, err = pcall(function()
          if msg.packet then
            M.handle_packet(msg.packet)
          elseif msg.data then
            local packet = protocol.decode(msg.data)
            if type(packet) == "table" then
              packet.from_pid = msg.player_id   -- the transport's pid, never the body's
              M.handle_packet(packet)
            end
          end
        end)
        if not ok then note_drop("handler error", msg.player_id, err, 160) end
      end
    end)
    if not recv_ok then
      log.error("receive_all error: %s", tostring(recv_err))
    end
  end

  local watch_ok, watch_err = pcall(M.update_peer_watch)
  if not watch_ok then
    log.error("[PEER_WATCH] watch step failed: %s", tostring(watch_err):sub(1, 120))
  end

  pcall(game_hooks.update)
  pcall(powers.try_hook_power_buttons)
  pcall(powers.update_fireball_spawns)
  pcall(pause_sync.try_hook_pauseview)
  pcall(pause_sync.try_hook_notification_view)
  pcall(pause_sync.check_notification_pause)
  pcall(pause_sync.update_countdown)
  pcall(M.flush_held_late_cmds)
  pcall(host_authority.update)
  -- An open vote is still judged after the lobby drops (its voters left).
  if M.is_host and (M.lobby_ready or vote.is_open()) then
    local vote_ok, vote_err = pcall(vote.update)
    if not vote_ok then log.error("VOTE update failed: %s", short(vote_err, 160)) end
  end
  pcall(target_sync.update)
  pcall(combat_events.update)

  pcall(function()
    local restore_at = rawget(_G, "_mp_restore_random_at")
    if restore_at and (rawget(_G, "_mp_frame") or 0) >= restore_at then
      M.restore_original_random()
      rawset(_G, "_mp_restore_random_at", nil)
    end
  end)

  pcall(function()
    if M.lobby_ready then
      gold.update()
      ownership.update()
      M.maybe_broadcast_cursor()
      M.send_logs()
    end
  end)

  -- Only our own level entry arms level_info, never a received packet, so two sides can't ping-pong.
  pcall(function()
    local game_gui = package.loaded["all-desktop.game_gui"]
        or package.loaded["game_gui"]
    local store = game_gui and game_gui.game and game_gui.game.store
    -- game:init sets the new store before lockstep.init, so its tick 0 is not a restart.
    if type(store) ~= "table" or store ~= M.store then return end
    local tick = store.tick
    if type(tick) == "number" then
      if M._level_info_tick ~= nil and tick < M._level_info_tick then
        M._level_info_pending = true
      end
      M._level_info_tick = tick
    end
    if not (M._level_info_pending and M.lobby_ready and store.level_idx) then return end
    local main_hook = package.loaded["mod.main_hook"]
    if type(main_hook) == "table"
        and (main_hook._input_locked or main_hook._waiting_for_sync_start) then
      return
    end
    -- Cleared first so a throwing send isn't retried every frame.
    M._level_info_pending = false
    M.send_level_info()
  end)
  pcall(M._shop_bag_update, M.store)   -- our bag to the host, once a level entry

  pcall(function()
    if M.lobby_ready then
      hero_spawn.set_state({
        lobby_ready = M.lobby_ready,
        player_count = M.player_count,
        local_player_id = M.local_player_id,
        peer_hero_statuses = M._peer_hero_statuses,
      })
      hero_spawn.check_spawn_additional_heroes()
      hero_spawn.update_cinematic()
      hero_spawn.check_hero_diagnostic()
    end
  end)

  pcall(function()
    if M.game_paused then M.check_can_advance() end
  end)
end

function M.get_status()
  local connected = false
  if transport and transport.is_connected then
    connected = transport.is_connected()
  end

  return {
    enabled = M.enabled,
    lobby_ready = M.lobby_ready,
    lockstep_active = M.is_lockstep_active(),
    connected = connected,
    transport_mode = M.transport_mode,
    is_host = M.is_host,
    local_player_id = M.local_player_id,
    remote_player_id = M.remote_player_id,
    connected_players = M.get_connected_player_list(),
    player_count = M.get_connected_player_count(),
    lobby_id = M.lobby_id,
    current_net_tick = M.current_net_tick,
    game_paused = M.game_paused,
    waiting_for_tick = M.waiting_for_tick,
    pending_cmds = #M.local_commands,
    desync_count = sync_check.desync_count,
    network_stats = (transport and transport.get_stats and transport.get_stats()) or {},
    level_mismatch = M.level_mismatch,
    peer_level_idx = M.peer_level_idx,
    local_ready = M.local_ready,
    peer_ready = M.peer_ready,
    both_ready = M.both_ready,
    hooks = {
      tower_menu = game_hooks._tower_menu_hooked,
      powers = powers._power_buttons_hooked,
      hero_click = game_hooks._pickview_hooked,
      start_level = game_hooks._start_level_hooked,
    },
    mp_paused = pause_sync._mp_paused,
    countdown_active = pause_sync._countdown_active,
    ownership = ownership.get_ownership_summary(),
  }
end

function M.is_waiting()
  return M.game_paused
end

function M.compute_state_hash()
  return sync_check.compute_state_hash(M.store)
end

function M.validate_level_on_ready()
  M.send_level_info()
end

return M
