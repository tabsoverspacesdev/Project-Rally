-- net/sync_check.lua — State hash computation and desync detection
--
-- Extracted from lockstep.lua to isolate sync-checking concerns.
-- Computes a deterministic hash of game state and compares it across
-- all players to detect simulation divergence. The hash is a drift
-- detector, not a sync mechanism.
--
-- Hash scope (TASK-012). Only state that is meant to agree is hashed, and
-- every entity is keyed by an identity that is the same on all machines:
--   S  scalars: store.tick, gold, lives, wave
--   T  towers by holder_id ("h:<holder>"): template + level
--   B  barracks soldiers by "h:<holder>:<slot>": template + HP
--   H  heroes by template_name: HP + XP + level
--   E  other damageable entities with host IDs (< CLIENT_ID_OFFSET):
--      id + template + HP (enemies, reinforcements, hero summons).
--      Enemies also hash their position on a POS_GRID cell (see below).
--      A unit's `shield` entity (TASK-237) goes on its owner's E line as
--      shield=<hp>, never as an E line of its own: each side's boss script
--      makes it locally (KRO eb_drow_queen.update -> decal_drow_queen_shield,
--      health hp 0, host id < 100000, client id 100000+), so by its own id
--      only the host counted it. A shield seen on its owner keeps no line
--      of its own after the owner leaves the store (the boss's death never
--      removes it).
--      Tower soldiers (soldier.tower_id set) are never E: after a barracks
--      upgrade, dead soldiers are dropped from barrack.soldiers but stay in
--      store.entities until delete_after, with host IDs < 100000 on the host
--      and 100000+ on the client (decompiled systems.lua:750-760, 1072).
-- Not hashed:
--   - entity IDs of locally created entities. Towers and barracks soldiers
--     are created by each machine's own tower scripts; the client's IDs are
--     offset to 100000+, so they are keyed by holder instead.
--   - entities without health (FX, decals, bullets, modifiers, auras).
--     The host's own copies have IDs below the offset, the client's don't.
--   - positions of soldiers and heroes. They chase host target_id with
--     network latency, so their exact spot is not expected to agree.
--     Enemy positions ARE hashed (review round 1): they are never corrected,
--     local AI is expected to keep them converged, so drift there is real.
--     All positions appear in the desync breakdown as "pos~(x,y)".
--   - exact HP of dying entities: anything at hp <= 0 or health.dead is
--     "dead" (the client's death correction sets hp = -9999).
--
-- Detection is symmetric: the local hash of every net tick is remembered,
-- so a peer hash that arrives after we passed that tick is still compared
-- (previously only the trailing side ever compared). TASK-039: the leader
-- keeps HISTORY_NET_TICKS of hashes, far more than the lead seen over Steam.
-- A peer hash for a tick we no longer hold is counted as too_old and
-- logged, never ignored. Breakdown lines (the whole state, large) are kept
-- for the newest LINES_NET_TICKS only, as before.
--
-- Usage:
--   local sync_check = require("mod.net.sync_check")
--   local h = sync_check.compute_state_hash(store)
--   local desynced = sync_check.check_desync_n_player(net_tick, pending_ticks, local_pid, h)

local M = {}

local log = require("mod.logger").get("SYNC")

--------------------------------------------------------------------------------
-- Configuration
--------------------------------------------------------------------------------

M.CLIENT_ID_OFFSET = 100000      -- client-local entity IDs start here (host_authority)
-- Local hashes kept for a peer that runs behind (TASK-039). Measured host
-- leads over Steam: 39, 141 (loaded VM) and 16 net ticks. 1500 net ticks
-- is 2.5 min at 10 per s (60 game ticks/s), the same lead combat_events
-- trusts (K_ABS_AHEAD = 9000 game ticks). Cost: one number per tick plus a compared-pid table,
-- 180 KB at the cap with one peer (measured). A peer hash older than this
-- is counted too_old; lockstep's NET_TICK_WINDOW (3000) drops anything
-- older still, with a logged "tick_cmds bad net_tick" drop.
M.HISTORY_NET_TICKS = 1500
M.LINES_NET_TICKS = 16           -- breakdown lines kept (whole state per tick)
M.TOO_OLD_LINES = 5              -- too_old lines logged before thinning
M.TOO_OLD_LOG_GAP = 100          -- after that, at most one line per N net ticks (10 s)
M.SUMMARY_EVERY_NET_TICKS = 100  -- DESYNC SUMMARY line every N net ticks (10 s)
M.MAX_BREAKDOWN_LINES = 150      -- cap on lines written per breakdown dump
-- Breakdown dumps per level (TASK-022). TASK-243: 5 dumps 10 net ticks
-- apart were all spent on the first minute (KRO L11: the autotest hero XP
-- ramp), so a 22000-tick level's drift went untyped. Now the gap doubles
-- after each dump up to BREAKDOWN_MAX_GAP: 12 dumps cover about 3600 net
-- ticks (6 min) from the first desync. Each dump's header carries the
-- per-part hashes (S T B H E), so diffing the two sides' headers types
-- every dump even when its lines run past MAX_BREAKDOWN_LINES.
M.MAX_BREAKDOWNS = 12
M.BREAKDOWN_MIN_GAP = 10         -- net ticks after the first dump; doubles after each
M.BREAKDOWN_MAX_GAP = 600        -- largest gap (1 min)
M.PARTS = {"S", "T", "B", "H", "E"}  -- line kinds, by the key's first letter
-- Enemy position grid in world px. A float difference d flips a cell with
-- probability ~d/POS_GRID per axis, so sub-pixel noise (d << 1) almost never
-- flips it, while a real offset of one movement tick (~1-2 px for a goblin
-- at 30 fps) flips it often and a persistent drift of >= 8 px always does.
-- 8 px is well under an enemy's hit radius, so "same cell" means "same spot".
M.POS_GRID = 8
M.MAX_DESYNC_LOG = 1000          -- desync_log entries kept (runner counts these)
M.DESYNC_ERROR_LINES = 20        -- DESYNC error lines before thinning
M.DESYNC_ERROR_EVERY = 25        -- after that, log every Nth desync

local HASH_MOD = 2147483647      -- 2^31 - 1, keeps all math exact in doubles

--------------------------------------------------------------------------------
-- State
--------------------------------------------------------------------------------

M.desync_count = 0
M.desync_total = 0          -- all desyncs this level (desync_log is capped)
M.desync_log = {}
M.on_desync = nil  -- callback(net_tick, local_hash, remote_hash [, remote_pid])

M.compared_total = 0        -- peer hashes compared (one per net tick and peer)
M.too_old = 0               -- peer hashes for a net tick we no longer hold

M._last = nil               -- {hash, lines} from the latest compute_state_hash
M._history = {}             -- net_tick -> local hash (newest HISTORY_NET_TICKS)
M._lines = {}               -- net_tick -> breakdown lines (newest LINES_NET_TICKS)
M._compared = {}            -- net_tick -> {[pid] = true}
M._purged_below = nil       -- every _history/_compared key below this is gone
M._latest_tick = nil        -- newest net tick recorded
M._too_old_seen = setmetatable({}, {__mode = "k"}) -- pending entries counted
M._too_old_logged_at = nil  -- net tick of the latest PEER HASH TOO OLD line
M._breakdown_count = 0      -- breakdown dumps written this level (reset())
M._breakdown_last_tick = nil -- net tick of the latest dump (spacing)
M._breakdown_miss_logged = false -- "unavailable" line written this level
M._shields = setmetatable({}, {__mode = "k"}) -- entities seen held as a unit's shield

--------------------------------------------------------------------------------
-- State Hash
--------------------------------------------------------------------------------

local function int(v)
  return math.floor(tonumber(v) or 0)
end

local function hp_text(ent)
  local hl = ent.health
  if not hl then return "-" end
  local hp = tonumber(hl.hp) or 0
  if hl.dead or hp <= 0 then return "dead" end
  return tostring(math.floor(hp))
end

-- Entry for the breakdown. Positions are kept as numbers and only
-- formatted when a breakdown is written.
local function entry(key, ent, extra)
  local e = {key = key, extra = extra}
  if ent and ent.pos then
    e.px, e.py = tonumber(ent.pos.x) or 0, tonumber(ent.pos.y) or 0
  end
  return e
end

local function entry_text(e)
  local s = e.key
  if e.px then s = s .. string.format(" pos~(%d,%d)", math.floor(e.px), math.floor(e.py)) end
  if e.extra then s = s .. e.extra end
  return s
end

-- The live entity `ent` holds as `shield` (TASK-237), or nil. Only KRO's
-- eb_drow_queen sets one (kr3 game_scripts eb_drow_queen.update; no other
-- `.shield =` in the KR1, KRF or KRO scripts).
local function held_shield(ent, entities)
  local sh = ent.shield
  if type(sh) == "table" and type(sh.health) == "table" and sh.id ~= nil
      and entities[sh.id] == sh then
    return sh
  end
  return nil
end

-- True when `ent` (not a tower, hero or barracks soldier) gets an E line.
local function e_keyed(id, ent, barrack_soldier)
  return ent.health ~= nil and not barrack_soldier[ent]
    and not (ent.soldier and ent.soldier.tower_id)
    and type(id) == "number" and id < M.CLIENT_ID_OFFSET
end

local function hash_string(h, s)
  for i = 1, #s do
    h = (h * 31 + s:byte(i)) % HASH_MOD
  end
  return (h * 31 + 10) % HASH_MOD
end

--- Build the sorted component lines for the current state.
--- Each entry is {key = "<hashed text>", px, py, extra} (px/py/extra not hashed).
--- @param store  The central game state table
--- @return table  Array of entries, sorted by key
local function build_lines(store)
  local lines = {}

  lines[#lines + 1] = entry(string.format("S tick=%d gold=%d lives=%d wave=%d/%d",
      int(store.tick), int(store.player_gold), int(store.lives),
      int(store.wave_group_number), int(store.wave_index)))

  local entities = store.entities or {}

  -- Barracks soldiers are keyed by their tower's holder and slot. Collect
  -- them first so they are not counted again as id-keyed entities.
  local barrack_soldier = {}
  for _, ent in pairs(entities) do
    local tw = ent.tower
    if tw and tw.holder_id and ent.barrack and type(ent.barrack.soldiers) == "table" then
      for slot, s in pairs(ent.barrack.soldiers) do
        if type(s) == "table" and s.id ~= nil and entities[s.id] == s then
          barrack_soldier[s] = true
          lines[#lines + 1] = entry(string.format("B h:%s:%s %s hp=%s",
              tostring(tw.holder_id), tostring(slot), tostring(s.template_name),
              hp_text(s)), s)
        end
      end
    end
  end

  -- Shields of E-keyed units go on their owner's line, not their own.
  for id, ent in pairs(entities) do
    if type(ent) == "table" and not (ent.tower and ent.tower.holder_id) and not ent.hero
        and e_keyed(id, ent, barrack_soldier) then
      local sh = held_shield(ent, entities)
      if sh then M._shields[sh] = true end
    end
  end

  for id, ent in pairs(entities) do
    if type(ent) == "table" then
      if ent.tower and ent.tower.holder_id then
        lines[#lines + 1] = entry(string.format("T h:%s %s lvl=%d",
            tostring(ent.tower.holder_id), tostring(ent.template_name),
            int(ent.tower.level)))
      elseif ent.hero then
        lines[#lines + 1] = entry(string.format("H %s hp=%s xp=%d lvl=%d",
            tostring(ent.template_name), hp_text(ent), int(ent.hero.xp),
            int(ent.hero.level)), ent, " id=" .. tostring(id))
      elseif not M._shields[ent] and e_keyed(id, ent, barrack_soldier) then
        local key = string.format("E %d %s hp=%s", id, tostring(ent.template_name),
            hp_text(ent))
        local sh = held_shield(ent, entities)
        if sh then key = key .. " shield=" .. hp_text(sh) end
        if ent.enemy and ent.pos then
          key = key .. string.format(" cell=(%d,%d)",
              math.floor((tonumber(ent.pos.x) or 0) / M.POS_GRID),
              math.floor((tonumber(ent.pos.y) or 0) / M.POS_GRID))
        end
        lines[#lines + 1] = entry(key, ent)
      end
    end
  end

  table.sort(lines, function(a, b) return a.key < b.key end)
  return lines
end

--- Compute a deterministic hash of the current game state.
--- See the header comment for what is and is not hashed.
--- @param store  The central game state table (store.entities, store.player_gold, etc.)
--- @return number  Hash value (integer, 0 <= h < 2^31)
function M.compute_state_hash(store)
  if not store then return 0 end

  local lines = build_lines(store)
  local h = 7
  -- Per-part hashes (TASK-243), for breakdown headers only; the state hash
  -- is unchanged.
  local parts = {}
  for i = 1, #lines do
    local key = lines[i].key
    h = hash_string(h, key)
    local k = key:sub(1, 1)
    local p = parts[k]
    if not p then
      p = {h = 7, n = 0}
      parts[k] = p
    end
    p.h = hash_string(p.h, key)
    p.n = p.n + 1
  end
  lines.parts = parts

  M._last = {hash = h, lines = lines}
  return h
end

--------------------------------------------------------------------------------
-- Desync Breakdown (up to MAX_BREAKDOWNS per level, spaced apart)
--------------------------------------------------------------------------------

--- Write the local hash breakdown for net_tick to the role log.
--- At most MAX_BREAKDOWNS per level, each at least BREAKDOWN_MIN_GAP net
--- ticks after the previous one, so the dumps sample different moments.
--- Both sides compare the same hash pairs in tick order, so host and client
--- pick the same net ticks. Lines are sorted, so `grep "BRK nt=N "` on the
--- host and client logs can be diffed.
-- Net ticks required after the latest dump: BREAKDOWN_MIN_GAP doubled once
-- per dump after the first, at most BREAKDOWN_MAX_GAP.
local function breakdown_gap()
  local gap = M.BREAKDOWN_MIN_GAP
  for _ = 2, M._breakdown_count do
    gap = gap * 2
    if gap >= M.BREAKDOWN_MAX_GAP then return M.BREAKDOWN_MAX_GAP end
  end
  return math.min(gap, M.BREAKDOWN_MAX_GAP)
end

-- " parts S=h/n T=h/n ..." for a breakdown header: each line kind's hash and
-- line count, in M.PARTS order.
local function parts_text(parts)
  if type(parts) ~= "table" then return "" end
  local out = {}
  for i, k in ipairs(M.PARTS) do
    local p = parts[k]
    out[i] = string.format("%s=%d/%d", k, p and p.h or 0, p and p.n or 0)
  end
  return " parts " .. table.concat(out, " ")
end

local function log_breakdown(net_tick, local_hash, remote_hash, pid)
  if M._breakdown_count >= M.MAX_BREAKDOWNS then return end
  local last = M._breakdown_last_tick
  if last and net_tick - last < breakdown_gap() then return end

  local lines = M._lines[net_tick]
  if not lines then
    -- Does not use up a dump. Logged once per level, not per desync.
    if not M._breakdown_miss_logged then
      M._breakdown_miss_logged = true
      local why = "local state not captured"
      if M._latest_tick and net_tick < M._latest_tick - M.LINES_NET_TICKS then
        why = string.format("lines kept for the newest %d net ticks only", M.LINES_NET_TICKS)
      end
      log.info("DESYNC BREAKDOWN nt=%d unavailable (%s)", net_tick, why)
    end
    return
  end

  M._breakdown_count = M._breakdown_count + 1
  M._breakdown_last_tick = net_tick

  log.info("DESYNC BREAKDOWN %d/%d nt=%d local=%d remote(P%s)=%s lines=%d"
      .. " (cell= hashed on grid %d; pos~ not hashed)%s",
      M._breakdown_count, M.MAX_BREAKDOWNS,
      net_tick, local_hash, tostring(pid), tostring(remote_hash), #lines, M.POS_GRID,
      parts_text(lines.parts))
  local n = math.min(#lines, M.MAX_BREAKDOWN_LINES)
  for i = 1, n do
    log.info("BRK nt=%d %s", net_tick, entry_text(lines[i]))
  end
  if #lines > n then
    log.info("BRK nt=%d truncated, %d more lines", net_tick, #lines - n)
  end
end

--- Drop every _history and _compared key outside [oldest, newest].
--- Net ticks advance by one per call, so this deletes one key per net tick
--- (O(1)); a first call, a jump past the cap or a step back sweeps once.
local function purge_history(oldest, newest)
  local low = M._purged_below
  if low ~= nil and oldest >= low and oldest - low <= M.HISTORY_NET_TICKS then
    for t = low, oldest - 1 do
      M._history[t] = nil
      M._compared[t] = nil
    end
  else
    for t in pairs(M._history) do
      if t < oldest or t > newest then M._history[t] = nil end
    end
    for t in pairs(M._compared) do
      if t < oldest or t > newest then M._compared[t] = nil end
    end
  end
  M._purged_below = oldest
end

--- Remember the local hash (and, until the last breakdown, its lines).
--- Keeps hashes for net_tick - HISTORY_NET_TICKS .. net_tick, and lines for
--- net_tick - LINES_NET_TICKS .. net_tick.
local function record_local(net_tick, local_hash)
  local lines = nil
  if M._breakdown_count < M.MAX_BREAKDOWNS and M._last and M._last.hash == local_hash then
    lines = M._last.lines
  end
  M._history[net_tick] = local_hash
  M._lines[net_tick] = lines
  M._latest_tick = net_tick

  purge_history(net_tick - M.HISTORY_NET_TICKS, net_tick)
  -- At most LINES_NET_TICKS + 1 keys, so a full sweep is cheap.
  local oldest_lines = net_tick - M.LINES_NET_TICKS
  for t in pairs(M._lines) do
    if t < oldest_lines or t > net_tick then M._lines[t] = nil end
  end
end

-- Tick and pid values used as table keys: whole and finite (rejects NaN,
-- +-inf and fractions). Peer-supplied, so checked here too (lockstep checks
-- net_tick against NET_TICK_WINDOW before storing).
local INT_LIMIT = 2 ^ 53

local function is_int(v)
  return type(v) == "number" and v == math.floor(v) and v > -INT_LIMIT and v < INT_LIMIT
end

--- Count a peer hash for a net tick whose local hash is no longer held.
--- Each pending entry is counted once (lockstep replaces the entry if the
--- peer sends that tick again, which counts again).
local function note_too_old(t, pid, player_data, net_tick)
  if M._too_old_seen[player_data] then return end
  M._too_old_seen[player_data] = true
  M.too_old = M.too_old + 1
  -- Every one is counted; lines: the first TOO_OLD_LINES, then at most one
  -- per TOO_OLD_LOG_GAP net ticks (security T39-1).
  local last = M._too_old_logged_at
  if M.too_old <= M.TOO_OLD_LINES or last == nil or net_tick < last
      or net_tick - last >= M.TOO_OLD_LOG_GAP then
    M._too_old_logged_at = net_tick
    log.info("PEER HASH TOO OLD nt=%s from P%s at nt=%d: lead %s, hashes kept %d net ticks"
        .. " (too_old=%d)", tostring(t), tostring(pid), net_tick, tostring(net_tick - t),
        M.HISTORY_NET_TICKS, M.too_old)
  end
end

--- Compare one remote hash with our hash for the same net tick.
--- @return boolean  True if they differ
local function compare_one(net_tick, pid, remote_hash, local_hash)
  local done = M._compared[net_tick]
  if not done then
    done = {}
    M._compared[net_tick] = done
  end
  if done[pid] then return false end
  done[pid] = true
  M.compared_total = M.compared_total + 1

  if local_hash == remote_hash then return false end

  M.desync_count = M.desync_count + 1
  M.desync_total = M.desync_total + 1
  -- Thin the error lines: they feed the debug_logs buffer sent to peers
  if M.desync_total <= M.DESYNC_ERROR_LINES
      or M.desync_total % M.DESYNC_ERROR_EVERY == 0 then
    log.error("DESYNC at tick %d with P%s: local=%d remote=%s (count=%d, total=%d)",
              net_tick, tostring(pid), local_hash, tostring(remote_hash), M.desync_count,
              M.desync_total)
  end

  if #M.desync_log < M.MAX_DESYNC_LOG then
    table.insert(M.desync_log, {
      net_tick = net_tick,
      local_hash = local_hash,
      remote_hash = remote_hash,
      remote_pid = pid,
      time = os.date(),
    })
  end

  log_breakdown(net_tick, local_hash, remote_hash, pid)

  if M.on_desync then
    M.on_desync(net_tick, local_hash, remote_hash, pid)
  end
  return true
end

--------------------------------------------------------------------------------
-- Desync Detection (Legacy 2-Player)
--------------------------------------------------------------------------------

--- Check for desync against a single remote player's hash.
--- @param net_tick       number   The net tick to check
--- @param pending_ticks  table    Map of net_tick -> {hash=N, cmds=[]}
--- @param local_hash     number   Hash computed locally via compute_state_hash()
--- @return boolean  True if desync detected
function M.check_desync(net_tick, pending_ticks, local_hash)
  local pending = pending_ticks[net_tick]
  if not pending then return false end

  local remote_hash = pending.hash

  if local_hash ~= remote_hash then
    M.desync_count = M.desync_count + 1

    log.error("DESYNC at tick %d: local=%d remote=%d (count=%d)",
              net_tick, local_hash, remote_hash, M.desync_count)

    table.insert(M.desync_log, {
      net_tick = net_tick,
      local_hash = local_hash,
      remote_hash = remote_hash,
      time = os.date(),
    })

    if M.on_desync then
      M.on_desync(net_tick, local_hash, remote_hash)
    end

    return true
  else
    -- Reset count on match
    M.desync_count = 0
  end

  return false
end

--------------------------------------------------------------------------------
-- Desync Detection (N-Player)
--------------------------------------------------------------------------------

--- Check for desync against all remote players' hashes.
--- Called once per local net tick boundary. Compares the current tick with
--- any peer hash already received, and also compares older ticks whose peer
--- hash arrived after we passed them (no-freeze model: either side can lead).
--- pending_ticks[net_tick] is {[player_id] = {cmds=[], hash=N}}.
--- @param net_tick        number   The net tick to check
--- @param pending_ticks   table    Map of net_tick -> {[pid] = {hash=N, cmds=[]}}
--- @param local_player_id number   Local player's ID (excluded from comparison)
--- @param local_hash      number   Hash computed locally via compute_state_hash()
--- @return boolean  True if any desync detected
function M.check_desync_n_player(net_tick, pending_ticks, local_player_id, local_hash)
  if not is_int(net_tick) or type(pending_ticks) ~= "table" then return false end
  record_local(net_tick, local_hash)

  -- Peer-supplied keys and hashes: only whole, finite ticks and pids and
  -- number hashes are used (lockstep already drops tick_cmds with a bad
  -- net_tick or state_hash; security P-2). A key is range-checked against
  -- the held window before it indexes _history.
  local function peer_pids(per_pid)
    local pids = {}
    if type(per_pid) ~= "table" then return pids end
    for pid, player_data in pairs(per_pid) do
      if pid ~= local_player_id and is_int(pid) and type(player_data) == "table"
          and type(player_data.hash) == "number" then
        pids[#pids + 1] = pid
      end
    end
    table.sort(pids)
    return pids
  end

  -- Ticks to check, oldest first, so the first desync logged is the earliest
  local ticks = {}
  local oldest = net_tick - M.HISTORY_NET_TICKS
  for t, per_pid in pairs(pending_ticks) do
    if is_int(t) and t <= net_tick then
      if t >= oldest and M._history[t] ~= nil then
        ticks[#ticks + 1] = t
      else
        -- Our hash for t is gone (or was never held): count, never ignore.
        for _, pid in ipairs(peer_pids(per_pid)) do
          note_too_old(t, pid, per_pid[pid], net_tick)
        end
      end
    end
  end
  table.sort(ticks)

  local desync_detected = false
  local compared_any = false

  for _, t in ipairs(ticks) do
    local local_t = M._history[t]
    local pids = peer_pids(pending_ticks[t])
    for _, pid in ipairs(pids) do
      if not (M._compared[t] and M._compared[t][pid]) then
        compared_any = true
        if compare_one(t, pid, pending_ticks[t][pid].hash, local_t) then
          desync_detected = true
        end
      end
    end
  end

  if compared_any and not desync_detected then
    -- Reset count if all hashes compared this call match
    M.desync_count = 0
  end

  -- Running totals on both sides (TASK-039); new fields go at the end.
  if net_tick % M.SUMMARY_EVERY_NET_TICKS == 0 then
    log.info("DESYNC SUMMARY nt=%d compared=%d desyncs=%d logged=%d too_old=%d",
        net_tick, M.compared_total, M.desync_total, #M.desync_log, M.too_old)
  end

  return desync_detected
end

--------------------------------------------------------------------------------
-- Reset
--------------------------------------------------------------------------------

--- A synced restart (TASK-470, lockstep._restart_clear_queue): net ticks start
--- over at 0, so everything keyed by net tick goes; the level totals stay.
function M.restart_reset()
  M.desync_count = 0
  M._history = {}
  M._lines = {}
  M._compared = {}
  M._purged_below = nil
  M._latest_tick = nil
  M._too_old_logged_at = nil
  M._breakdown_last_tick = nil
end

--- Called at every level entry (lockstep.init -> lockstep.reset), so the
--- level being left gets a final summary line.
function M.reset()
  if M.compared_total > 0 or M.too_old > 0 or M.desync_total > 0 then
    log.info("DESYNC SUMMARY level end nt=%s compared=%d desyncs=%d logged=%d too_old=%d",
        tostring(M._latest_tick), M.compared_total, M.desync_total, #M.desync_log, M.too_old)
  end
  M.desync_count = 0
  M.desync_total = 0
  M.desync_log = {}
  M.compared_total = 0
  M.too_old = 0
  M._last = nil
  M._history = {}
  M._lines = {}
  M._compared = {}
  M._purged_below = nil
  M._latest_tick = nil
  M._too_old_seen = setmetatable({}, {__mode = "k"})
  M._too_old_logged_at = nil
  M._breakdown_count = 0
  M._breakdown_last_tick = nil
  M._breakdown_miss_logged = false
end

return M
