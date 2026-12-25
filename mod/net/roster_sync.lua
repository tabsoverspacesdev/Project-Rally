-- Seat roster for 3 to 6 players.
--
-- The session is a star: every joiner has a P2P link to the host (pid 1)
-- only, so a joiner's transport sees one peer and its connected_players
-- holds the host and itself. Plot split, hero spawns and the HUD all read
-- the player count, so a joiner with 2 while the host had 6 desynced from
-- tick 0.
--
-- The host sends {n, pids} (its seated pids, sorted) as the host-only
-- `roster` command: at each connect and leave and before each level start.
-- A joiner takes it from pid 1 only, after the checks in clean(), into
-- lockstep.seated_players. connected_players itself stays the set of pids
-- this side has a link to: the synced start waits for a level_loaded from
-- each of them, and joiners never hear each other.
local M = {}

local log = require("mod.logger").get("ROSTER")

M.CMD = "roster"
M.HOST_PID = 1
-- The live seat cap: transport.MAX_PLAYERS and rebal_sync.MAX_LIVE_PLAYERS.
M.MAX_SEATS = 6
-- Refusal lines at info a session (info lines also go to the peer), then debug.
M.REFUSE_INFO_MAX = 4
M._refused = 0

-- A whole number 1..MAX_SEATS (not NaN, not inf, not a string).
local function is_seat(p)
  return type(p) == "number" and p == p and p >= 1 and p <= M.MAX_SEATS
    and p == math.floor(p)
end
M.is_seat = is_seat

-- HOST: the body for a {[pid] = true} set, pids sorted. nil when the host's
-- own pid is not in it or no seat is.
function M.build(players)
  if type(players) ~= "table" then return nil end
  local pids = {}
  for pid, on in pairs(players) do
    if on == true and is_seat(pid) then pids[#pids + 1] = pid end
  end
  if #pids == 0 or #pids > M.MAX_SEATS then return nil end
  table.sort(pids)
  if pids[1] ~= M.HOST_PID then return nil end
  return { n = #pids, pids = pids }
end

-- JOINER: a received body checked. Returns the seat set {[pid] = true} and
-- n, or nil and why. n is a seat number; pids holds exactly n entries at
-- keys 1..n, each a distinct seat; the host's pid and local_pid are in it.
function M.clean(r, local_pid)
  if type(r) ~= "table" then return nil, "type" end
  local n = r.n
  if not is_seat(n) then return nil, "n" end
  local pids = r.pids
  if type(pids) ~= "table" then return nil, "pids" end
  local set, count = {}, 0
  for k, pid in pairs(pids) do
    count = count + 1
    if count > n then return nil, "count" end
    if not (type(k) == "number" and k >= 1 and k <= n and k == math.floor(k)) then
      return nil, "key"
    end
    if not is_seat(pid) then return nil, "pid" end
    if set[pid] then return nil, "duplicate" end
    set[pid] = true
  end
  if count ~= n then return nil, "count" end
  if not set[M.HOST_PID] then return nil, "host" end
  if not (is_seat(local_pid) and set[local_pid]) then return nil, "self" end
  return set, n
end

local function note_refused(why, from_pid)
  M._refused = M._refused + 1
  local out = M._refused <= M.REFUSE_INFO_MAX and log.info or log.debug
  out("[ROSTER] refused from P%s: %s #%d", tostring(from_pid):sub(1, 8), why, M._refused)
end

-- JOINER: a roster command. ls is lockstep. On success seated_players is the
-- host's set and player_count is lockstep.get_connected_player_count();
-- returns true and the count before. Nothing changes on any refusal.
function M.apply(ls, cmd_data, from_pid)
  if type(ls) ~= "table" or type(cmd_data) ~= "table" then return false end
  if ls.is_host then
    note_refused("this is the host", from_pid)
    return false
  end
  if from_pid ~= M.HOST_PID then
    note_refused("sender", from_pid)
    return false
  end
  if not (ls.enabled and ls.lobby_ready) then
    note_refused("no session", from_pid)
    return false
  end
  local set, n = M.clean(cmd_data, ls.local_player_id)
  if not set then
    note_refused(n, from_pid)
    return false
  end
  local before = ls.player_count
  ls.seated_players = set
  ls.player_count = ls.get_connected_player_count()
  local out = before ~= ls.player_count and log.info or log.debug
  out("[ROSTER] host seats n=%d: player_count %s -> %d", n, tostring(before),
    ls.player_count)
  return true, before
end

-- A new session: the refusal count starts over.
function M.reset()
  M._refused = 0
end

return M
