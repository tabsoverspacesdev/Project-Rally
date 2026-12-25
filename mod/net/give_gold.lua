-- mod/net/give_gold.lua: the receive check for a give_gold request (TASK-713).
--
-- give_gold is HOST_AUTHORITY_COMPLEX (lockstep.lua): a player's donation of
-- gold from its own wallet to another player's. The host checks the request
-- here before anything else reads it (a peer's on arrival in
-- handle_game_cmd, the host's own in send_game_command), then the handler
-- (command_exec, software-engineer) clamps it to the giver's wallet and
-- queues the confirmed result for tick sync.
-- The checks (security, TASK-713 brief item 3):
--   from_pid: the transport's sender only. A body's from_pid that is not the
--     sender's pid is a forgery and refuses the request; an absent one is
--     filled in. The body's pid is never read.
--   to_pid: a whole player slot 1..MAX_PID, a connected player (or the host
--     itself), never the giver.
--   amount: a finite whole number MIN_AMOUNT..MAX_AMOUNT (NaN, inf, 0,
--     negatives, fractions, strings refused).
--   rate: a token bucket per sender on wall time (BURST at once, PER_S a
--     second), every request counted, refused ones too, so a peer can't
--     flood the handler or the log.
-- clean() returns a fresh {from_pid, to_pid, amount} (nothing else of the
-- peer's table goes on) or nil and the first failed check's name.
-- Logging: one debug line per refusal; counts in M.stats and one [GIVE_GOLD]
-- info line per level from M.log_totals.

local M = {}

local log = require("mod.logger").get("GIVE_GOLD")

M.CMD = "give_gold"
M.MAX_PID = 8              -- player slots (ping.MAX_SLOT); 2..6 players today
M.MIN_AMOUNT = 1
M.MAX_AMOUNT = 999999
M.BURST = 4                -- requests at once per sender ...
M.PER_S = 2                -- ... and a second (a click per chip, Give-All one)
M.WHY = { body = true, rate = true, from_pid = true, to_pid = true, self = true,
  inactive = true, amount = true }

local function whole_in(v, lo, hi)
  return type(v) == "number" and v == v and v >= lo and v <= hi and v == math.floor(v)
end

local function new_stats()
  return { ok = 0, refused = 0, why = {} }
end

M._buckets = {}   -- sender pid -> {tokens, at}
M.stats = new_stats()

-- A new session, a restart or a level: buckets and counts start over.
function M.reset()
  M._buckets = {}
  M.stats = new_stats()
end

-- One request from sender at wall time now: true, or false when over the rate.
local function rate_admit(sender, now)
  local b = M._buckets[sender]
  if not b then
    b = { tokens = M.BURST, at = now }
    M._buckets[sender] = b
  elseif now < b.at then
    b.tokens, b.at = M.BURST, now   -- the clock went back: start over
  else
    b.tokens = math.min(M.BURST, b.tokens + (now - b.at) * M.PER_S)
    b.at = now
  end
  if b.tokens < 1 then return false end
  b.tokens = b.tokens - 1
  return true
end

-- True when pid is a player in the session: a connected player of ls, or
-- ls's own player (the host is not always in its own connected_players).
local function active(pid, ls)
  if pid == ls.local_player_id then return true end
  local conn = type(ls.connected_players) == "table" and ls.connected_players or {}
  return conn[pid] == true
end

local function refuse(why, sender)
  local st = M.stats
  st.refused = st.refused + 1
  st.why[why] = (st.why[why] or 0) + 1
  -- only a checked pid is logged (an unchecked sender could be any value)
  local pid = whole_in(sender, 1, M.MAX_PID) and sender or "?"
  log.debug("[GIVE_GOLD] refused from P%s: %s", tostring(pid), why)
  return nil, why
end

-- d: the request body; sender: the transport's sender pid (lockstep's
-- packet.from_pid, or the host's local_player_id for its own); ls: lockstep
-- (connected_players, local_player_id); now: wall seconds.
function M.clean(d, sender, ls, now)
  if not whole_in(sender, 1, M.MAX_PID) or type(ls) ~= "table" then
    return refuse("body", sender)
  end
  -- no usable clock: refused (fail closed)
  if type(now) ~= "number" or now ~= now or now == math.huge or now == -math.huge
      or not rate_admit(sender, now) then
    return refuse("rate", sender)
  end
  if type(d) ~= "table" then return refuse("body", sender) end
  local claimed = rawget(d, "from_pid")
  if claimed ~= nil and claimed ~= sender then return refuse("from_pid", sender) end
  local to = rawget(d, "to_pid")
  if not whole_in(to, 1, M.MAX_PID) then return refuse("to_pid", sender) end
  if to == sender then return refuse("self", sender) end
  if not active(to, ls) then return refuse("inactive", sender) end
  local amount = rawget(d, "amount")
  if not whole_in(amount, M.MIN_AMOUNT, M.MAX_AMOUNT) then return refuse("amount", sender) end
  M.stats.ok = M.stats.ok + 1
  return { from_pid = sender, to_pid = to, amount = amount }
end

-- One info line of the counts (level end), then they start over.
function M.log_totals(reason)
  local st = M.stats
  if st.ok + st.refused == 0 then return end
  local parts = {}
  for why in pairs(M.WHY) do
    if st.why[why] then parts[#parts + 1] = why .. "=" .. st.why[why] end
  end
  table.sort(parts)
  log.info("[GIVE_GOLD] %s: ok=%d refused=%d%s", tostring(reason), st.ok, st.refused,
    #parts > 0 and (" (" .. table.concat(parts, " ") .. ")") or "")
  M.stats = new_stats()
end

return M
