-- mod/net/hop_status.lua: each player's Onward check for the hop (TASK-297).
--
-- docs/design/full-game-vision.md B4 H0 / H0a: Onward to a campaign lights
-- only when every player owns it, has it installed and has co-op in it. Each
-- machine checks itself (mod/coop/hop code, every 5 s while the choose screen
-- is open) and hands its result here with set_local(campaign, code). This
-- module moves those results between the machines:
--   hop_report {c, r}  joiner -> host: its own result.
--   hop_relay {c, p}   host -> each joiner: every player's result,
--                      p = {{s = slot, r = code}, ...}.
-- Reliable channel, sent at once (the map doesn't tick, like PAUSE_CONTROL);
-- never tick-synced and never near command_exec, the tick buffers or the hash.
-- lockstep's handle_packet has already checked that the sender is a connected
-- peer and passes the transport's from_pid.
--
-- Security (the TASK-297 H0a review's findings):
--   R1  A report is a campaign key from hop.lua's GAMES and an integer code,
--       never text. The host takes it only on the host, keys it by from_pid,
--       and takes at most one per peer per REPORT_MIN_GAP_S: an earlier one
--       waits in that peer's single pending slot (a newer one replaces it).
--   R7  A relay carries only slots (1 .. MAX_SLOT) and codes, never a name or
--       text. The joiner takes it only from the host's from_pid, drops a list
--       longer than MAX_SLOT before looping, and drops a slot that isn't a
--       current member. Names come from the caller's own lobby list.
--   Unknown campaign keys drop the packet; an unknown code means "Checking"
--   (owns and coop nil). No log line per packet (debug only, plus counters).
--   R12 The host logs a peer's report change at debug, and at most one info
--       line per peer per screen open (fixed text, slot and campaign key).
--
-- For the hop code (software-engineer):
--   set_local(campaign, code)  own result; opens the screen's exchange.
--   close()                    the choose screen closed: stop sending.
--   players(ls)                {{slot, me, code, owns, coop}, ...} by slot,
--                              for lobby.show_hop / update_hop status.players
--                              once a name is added (transport.get_player_name
--                              or get_local_name, then hop_panel.safe_name).
--   CODE, view(code)           the codes and their owns / coop.

local M = {}

local log = require("mod.logger").get("HOP")
local protocol = require("mod.net.protocol")

M.ACTIONS = {hop_report = true, hop_relay = true}
M.HOST_PID = 1
M.MAX_SLOT = 8              -- steam_lobby MAX_LOBBY_MEMBERS
M.REPORT_MIN_GAP_S = 5.0    -- R1: one report per peer per 5 s on the host
M.RESEND_S = 5.0            -- unchanged results are sent again this often

-- The codes on the wire (R1). Each side maps them through its own table.
M.CODE = {
  OK = 0,             -- owns it, installed, co-op of this build in it
  NOT_OWNED = 1,      -- BIsSubscribedApp false
  NOT_INSTALLED = 2,  -- BIsAppInstalled false
  NEEDS_COOP = 3,     -- marker missing, bad, "none" or stale
  OTHER_BUILD = 4,    -- marker b differs from the build being played
}
M.MAX_CODE = 4

-- code -> {owns, coop} as hop_panel reads them (nil = still checking).
local VIEW = {
  [0] = {true, true},
  [1] = {false, false},
  [2] = {true, false},
  [3] = {true, false},
  [4] = {true, false},
}

local function whole_in(v, lo, hi)
  return type(v) == "number" and v == v and v >= lo and v <= hi and v == math.floor(v)
end

-- A campaign key of hop.lua's GAMES table, or nil.
local function game_key(c)
  if type(c) ~= "string" or #c > 8 then return nil end
  local ok, hop = pcall(require, "mod.coop.hop")
  if not ok or type(hop) ~= "table" or type(hop.GAMES) ~= "table" then return nil end
  if hop.GAMES[c] == nil then return nil end
  return c
end

-- A known code, or nil (unknown = "Checking").
local function code_of(r)
  if whole_in(r, 0, M.MAX_CODE) then return r end
  return nil
end

local function new_state()
  return {
    c = nil, r = nil,      -- own campaign and code; c nil = screen closed
    reports = {},          -- host: pid -> {c, r} taken
    pending = {},          -- host: pid -> {c, r} waiting for its gap
    taken_at = {},         -- host: pid -> time the last report was taken
    noted = {},            -- host: pid -> true once its info line was written
    relay = nil,           -- joiner: {c, codes = {[slot] = code}}
    sent_at = nil, sent_key = nil,
    n = {reports = 0, deferred = 0, relays = 0, dropped = 0},
  }
end

M._st = new_state()

-- A new session or a disconnect: nothing known.
function M.reset()
  M._st = new_state()
end

-- owns, coop for a code (nil, nil while checking).
function M.view(code)
  local v = VIEW[code]
  if not v then return nil, nil end
  return v[1], v[2]
end

-- Own result for campaign (a GAMES key) and code (M.CODE). Returns true if
-- taken. A new campaign starts a new screen open (R12 info lines again).
function M.set_local(campaign, code)
  local c = game_key(campaign)
  if not c or code_of(code) == nil then return false end
  local st = M._st
  if st.c ~= c then
    st.noted = {}
    st.sent_key = nil
  end
  st.c, st.r = c, code
  return true
end

-- The choose screen closed: nothing more is sent, and what peers said is
-- forgotten (they send it again within RESEND_S of the next open).
function M.close()
  local st = M._st
  st.c, st.r = nil, nil
  st.reports, st.pending, st.taken_at, st.noted = {}, {}, {}, {}
  st.relay, st.sent_at, st.sent_key = nil, nil, nil
end

local function is_member(ls, slot)
  return slot == ls.local_player_id
    or (type(ls.connected_players) == "table" and ls.connected_players[slot] == true)
end

-- Every player's result for the open campaign, by slot: {{slot, me, code,
-- owns, coop}, ...}. Only current members (R7); {} while the screen is
-- closed or before our player id is known (0 until the handshake).
function M.players(ls)
  local st = M._st
  local out = {}
  local me = ls and ls.local_player_id
  if not st.c or not whole_in(me, 1, M.MAX_SLOT) then return out end
  local codes = {}
  local slots = {[me] = true}
  if ls.is_host then
    for pid, on in pairs(type(ls.connected_players) == "table" and ls.connected_players or {}) do
      if on == true and whole_in(pid, 1, M.MAX_SLOT) then
        slots[pid] = true
        local rep = st.reports[pid]
        if rep and rep.c == st.c then codes[pid] = rep.r end
      end
    end
  else
    if is_member(ls, M.HOST_PID) then slots[M.HOST_PID] = true end
    local relay = st.relay
    if relay and relay.c == st.c then
      for slot, code in pairs(relay.codes) do
        if is_member(ls, slot) then
          slots[slot] = true
          codes[slot] = code
        end
      end
    end
  end
  codes[me] = st.r
  local order = {}
  for slot in pairs(slots) do order[#order + 1] = slot end
  table.sort(order)
  for _, slot in ipairs(order) do
    local code = codes[slot]
    local owns, coop = M.view(code)
    out[#out + 1] = {slot = slot, me = slot == me, code = code, owns = owns, coop = coop}
  end
  return out
end

local function send(transport, pid, packet)
  local ok, sent = pcall(function() return transport.send_to(pid, protocol.encode(packet)) end)
  return ok and sent
end

-- Host: take one peer report (R1), log its change at debug (R12).
local function take_report(pid, rep, now)
  local st = M._st
  local old = st.reports[pid]
  st.reports[pid] = rep
  st.taken_at[pid] = now
  st.n.reports = st.n.reports + 1
  if not old or old.c ~= rep.c or old.r ~= rep.r then
    log.debug("[HOP] P%d %s report %s", pid, rep.c, tostring(rep.r))
  end
  if st.c and rep.c == st.c and not st.noted[pid] then
    st.noted[pid] = true
    log.info("[HOP] first report from P%d for %s", pid, rep.c)
  end
end

local function on_report(packet, now, ls)
  local st = M._st
  local pid = packet.from_pid
  if not ls.is_host or not whole_in(pid, 2, M.MAX_SLOT) then
    st.n.dropped = st.n.dropped + 1
    return
  end
  local c = game_key(packet.c)
  if not c then
    st.n.dropped = st.n.dropped + 1
    return
  end
  local rep = {c = c, r = code_of(packet.r)}
  local at = st.taken_at[pid]
  if at and now >= at and now - at < M.REPORT_MIN_GAP_S then
    st.pending[pid] = rep   -- one slot per peer: a newer report replaces it
    st.n.deferred = st.n.deferred + 1
    return
  end
  st.pending[pid] = nil
  take_report(pid, rep, now)
end

local function on_relay(packet, ls)
  local st = M._st
  if ls.is_host or packet.from_pid ~= M.HOST_PID then
    st.n.dropped = st.n.dropped + 1
    return
  end
  local c = game_key(packet.c)
  local p = packet.p
  if not c or type(p) ~= "table" then
    st.n.dropped = st.n.dropped + 1
    return
  end
  local n = 0
  for _ in pairs(p) do
    n = n + 1
    if n > M.MAX_SLOT then
      st.n.dropped = st.n.dropped + 1
      return
    end
  end
  local codes = {}
  for i = 1, n do
    local e = p[i]
    if type(e) == "table" and whole_in(e.s, 1, M.MAX_SLOT) and codes[e.s] == nil then
      codes[e.s] = code_of(e.r) or false
    end
  end
  for slot, code in pairs(codes) do
    if code == false then codes[slot] = nil end
  end
  st.relay = {c = c, codes = codes}
  st.n.relays = st.n.relays + 1
  log.debug("[HOP] relay for %s", c)
end

-- A hop_report or hop_relay from lockstep's handle_packet (sender checked).
function M.handle(packet, now, ls)
  if packet.action == "hop_report" then
    on_report(packet, now, ls)
  elseif packet.action == "hop_relay" then
    on_relay(packet, ls)
  end
end

-- The host's relay entries and a key that changes when any of them does.
local function relay_entries(ls)
  local entries, parts = {}, {}
  for _, p in ipairs(M.players(ls)) do
    if p.code ~= nil and #entries < M.MAX_SLOT then
      entries[#entries + 1] = {s = p.slot, r = p.code}
      parts[#parts + 1] = p.slot .. "=" .. p.code
    end
  end
  return entries, table.concat(parts, ",")
end

-- Once a frame from lockstep.update_peer_watch while a session is up: takes
-- due pending reports (host) and sends our result (joiner) or everyone's
-- (host) when it changed or RESEND_S passed.
function M.update(now, ls, transport)
  local st = M._st
  if ls.is_host then
    for pid, rep in pairs(st.pending) do
      local at = st.taken_at[pid]
      if not at or now < at or now - at >= M.REPORT_MIN_GAP_S then
        st.pending[pid] = nil
        take_report(pid, rep, now)
      end
    end
  end
  if not st.c or not whole_in(ls.local_player_id, 1, M.MAX_SLOT) then return end
  local key, packet
  if ls.is_host then
    local entries
    entries, key = relay_entries(ls)
    key = st.c .. ":" .. key
    packet = {action = "hop_relay", c = st.c, p = entries}
  else
    key = st.c .. ":" .. st.r
    packet = {action = "hop_report", c = st.c, r = st.r}
  end
  local due = st.sent_at == nil or now < st.sent_at or now - st.sent_at >= M.RESEND_S
  if key == st.sent_key and not due then return end
  st.sent_at, st.sent_key = now, key
  if ls.is_host then
    local conn = type(ls.connected_players) == "table" and ls.connected_players or {}
    for pid, on in pairs(conn) do
      if on == true and pid ~= ls.local_player_id and whole_in(pid, 2, M.MAX_SLOT) then
        send(transport, pid, packet)
      end
    end
  elseif is_member(ls, M.HOST_PID) then
    send(transport, M.HOST_PID, packet)
  end
end

return M
