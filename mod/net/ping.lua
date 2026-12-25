-- mod/net/ping.lua: each player's round trip to the host, in ms (TASK-300a).
--
-- Fills require("mod.shared_state").ping_ms, keyed by player slot (the
-- transport pid, host = 1), whole ms or nil while unknown:
--   host: each connected client's round trip, measured by the host;
--   client: its own slot is its round trip to the host, measured here; the
--     other clients' slots come from the host's rtt_all (about once a
--     second). Slot 1 (the host) stays nil everywhere.
-- Written at most once per PUBLISH_S, each value the median of the last
-- WINDOW samples (no flicker), and the same table is kept (cleared in place).
--
-- Packets (reliable channel, sent at once, never tick-synced; lockstep's
-- handle_packet has checked the sender is a connected peer):
--   rtt_ping {n}: the host sends one to each client, a client one to the
--     host, every INTERVAL_S while a session is up.
--   rtt_pong {n}: the answer, to the sender only (at most PONG_BURST at once
--     and PONG_PER_S a second per peer).
--   rtt_all {ms = {{slot, ms}, ...}}: host to clients, every PUBLISH_S.
-- The names are not ping/pong: "pong" is a legacy relay action lockstep
-- drops from peers (LEGACY_RELAY_ACTIONS).
-- A round trip is our own clock (love.timer) from our ping to its pong; no
-- time from the peer is ever read, so a lying peer can only answer late (a
-- pong after MAX_RTT_S is no sample). Each ping's n is a nonce from a
-- private generator (S300-1), so no pong can leave before its ping came: the
-- lowest value is the real link. A pong for an n we have no ping out for is
-- dropped. The host's rtt_all values age out after STALE_S (S300-2), and a
-- peer that left is forgotten at the next update (S300-3).
-- Accuracy: packets are polled once a frame on each side, so a value is the
-- link plus up to a frame on each side (a 1-5 ms VM link reads about
-- 15-40 ms at 60 fps).
-- Logging: per packet at debug only; one [PING] info line per REPORT_S.

local M = {}

local log = require("mod.logger").get("PING")
local protocol = require("mod.net.protocol")
local shared_state = require("mod.shared_state")

M.ACTIONS = {rtt_ping = true, rtt_pong = true, rtt_all = true}
M.HOST_PID = 1
M.INTERVAL_S = 1.0       -- one ping per peer a second
M.PUBLISH_S = 1.0        -- shared_state (and the host's rtt_all) at most this often
M.WINDOW = 5             -- the median of the last 5 samples
M.MAX_RTT_S = 5.0        -- a later pong is no sample; its ping is forgotten
M.MAX_MS = 5000          -- the largest value anywhere (M.MAX_RTT_S in ms)
M.STALE_S = 5.0          -- no sample this long: the slot goes back to nil
M.MAX_OUT = 8            -- pings awaiting a pong per peer (oldest dropped)
M.MAX_SEQ = 2147483647   -- nonces 1 .. 2^31-1 (protocol.encode keeps 14 digits)
M.MAX_SLOT = 8           -- slots accepted in an rtt_all
M.PONG_BURST = 4         -- pongs at once per peer ...
M.PONG_PER_S = 2         -- ... and a second
M.ALL_MIN_GAP_S = 0.25   -- an rtt_all sooner than this after the last one is dropped
M.REPORT_S = 30          -- one [PING] info line per this much wall time

local function whole_in(v, lo, hi)
  return type(v) == "number" and v == v and v >= lo and v <= hi and v == math.floor(v)
end

local function new_peer()
  return {out = {}, out_n = 0, samples = {}, last_at = nil,
    pong_tokens = M.PONG_BURST, pong_at = nil}
end

local function new_state()
  return {peers = {}, sent_at = nil, published_at = nil, reported_at = nil,
    remote = {}, all_at = nil,
    n = {sent = 0, pongs = 0, samples = 0, late = 0, unknown = 0, bad = 0,
      pong_rate = 0, all_bad = 0, all_rate = 0, all_in = 0, all_out = 0}}
end

M._st = new_state()

-- shared_state.ping_ms (made here: shared_state.lua has no field for it).
local function shared()
  if type(shared_state) ~= "table" then return nil end
  if type(shared_state.ping_ms) ~= "table" then shared_state.ping_ms = {} end
  return shared_state.ping_ms
end

local function clear(t)
  for k in pairs(t) do t[k] = nil end
end

-- A new session or a disconnect: nothing measured, every slot nil.
function M.reset()
  M._st = new_state()
  local t = shared()
  if t then clear(t) end
end

local function peer(pid)
  local p = M._st.peers[pid]
  if not p then
    p = new_peer()
    M._st.peers[pid] = p
  end
  return p
end

-- S300-1: a nonce no peer can guess, from our own generator. Never
-- math.random or love.math.random: the synced game RNG (main_hook seeds it
-- on both sides) must not move. nil without love.math (then no ping).
local rng = nil
local function nonce()
  if rng == nil then
    local lv = rawget(_G, "love")
    local lm = type(lv) == "table" and lv.math or nil
    if type(lm) ~= "table" or type(lm.newRandomGenerator) ~= "function" then return nil end
    local t = type(lv.timer) == "table" and type(lv.timer.getTime) == "function"
      and lv.timer.getTime() or 0
    local frac = math.floor((t - math.floor(t)) * 1000000)
    rng = lm.newRandomGenerator(os.time() * 1000003 + frac)
  end
  return rng:random(1, M.MAX_SEQ)
end

local function send(transport, pid, packet)
  local ok, sent = pcall(function() return transport.send_to(pid, protocol.encode(packet)) end)
  return ok and sent
end

-- The pids we ping: the host pings every connected client, a client the host.
local function targets(ls)
  local list = {}
  local me = ls.local_player_id
  if not whole_in(me, 1, math.huge) then return list end   -- 0 until the handshake
  local silent = type(ls._peer_silent) == "table" and ls._peer_silent or {}
  local conn = type(ls.connected_players) == "table" and ls.connected_players or {}
  if ls.is_host then
    for pid, on in pairs(conn) do
      if on == true and pid ~= me and whole_in(pid, 1, math.huge) and not silent[pid] then
        list[#list + 1] = pid
      end
    end
    table.sort(list)
  elseif me ~= M.HOST_PID and conn[M.HOST_PID] == true and not silent[M.HOST_PID] then
    list[1] = M.HOST_PID
  end
  return list
end

local function send_pings(now, ls, transport)
  local st = M._st
  if st.sent_at and now - st.sent_at >= 0 and now - st.sent_at < M.INTERVAL_S then return end
  st.sent_at = now
  for _, pid in ipairs(targets(ls)) do
    local p = peer(pid)
    -- forget pings too old to give a sample, and the oldest past MAX_OUT
    for seq, at in pairs(p.out) do
      if now - at > M.MAX_RTT_S or now < at then
        p.out[seq] = nil
        p.out_n = p.out_n - 1
      end
    end
    while p.out_n >= M.MAX_OUT do
      local oldest, oat
      for seq, at in pairs(p.out) do
        if not oat or at < oat then oldest, oat = seq, at end
      end
      if oldest == nil then
        p.out_n = 0
        break
      end
      p.out[oldest] = nil
      p.out_n = p.out_n - 1
    end
    local n = nonce()
    if n ~= nil and p.out[n] then n = nonce() end
    if n ~= nil and not p.out[n] and send(transport, pid, {action = "rtt_ping", n = n}) then
      p.out[n] = now
      p.out_n = p.out_n + 1
      st.n.sent = st.n.sent + 1
    end
  end
end

-- The median of a peer's samples (s), whole ms; nil without one.
local function median_ms(p)
  local n = #p.samples
  if n == 0 then return nil end
  local s = {}
  for i = 1, n do s[i] = p.samples[i] end
  table.sort(s)
  local m = n % 2 == 1 and s[(n + 1) / 2] or (s[n / 2] + s[n / 2 + 1]) / 2
  return math.max(0, math.min(M.MAX_MS, math.floor(m * 1000 + 0.5)))
end

-- Our own measured values: pid -> ms (fresh ones only).
local function measured(now, ls)
  local out = {}
  local conn = type(ls.connected_players) == "table" and ls.connected_players or {}
  for pid, p in pairs(M._st.peers) do
    if conn[pid] == true and p.last_at and now - p.last_at >= 0
        and now - p.last_at <= M.STALE_S then
      out[pid] = median_ms(p)
    end
  end
  return out
end

local function publish(now, ls, transport)
  local st = M._st
  if st.published_at and now - st.published_at >= 0
      and now - st.published_at < M.PUBLISH_S then
    return
  end
  st.published_at = now
  local t = shared()
  local mine = measured(now, ls)
  if t then
    clear(t)
    if ls.is_host then
      for pid, ms in pairs(mine) do
        if pid ~= M.HOST_PID then t[pid] = ms end
      end
    else
      local me = ls.local_player_id
      local fresh = st.all_at and now - st.all_at >= 0 and now - st.all_at <= M.STALE_S
      for slot, ms in pairs(fresh and st.remote or {}) do
        if slot ~= me and slot ~= M.HOST_PID then t[slot] = ms end
      end
      if whole_in(me, 2, M.MAX_SLOT) then t[me] = mine[M.HOST_PID] end
    end
  end
  if ls.is_host then
    local list = {}
    for pid, ms in pairs(mine) do
      if pid ~= M.HOST_PID and whole_in(pid, 2, M.MAX_SLOT) then list[#list + 1] = {pid, ms} end
    end
    table.sort(list, function(a, b) return a[1] < b[1] end)
    local any = false
    for _, pid in ipairs(targets(ls)) do
      if send(transport, pid, {action = "rtt_all", ms = list}) then any = true end
    end
    if any then st.n.all_out = st.n.all_out + 1 end
  end
end

local function report(now, ls)
  local st = M._st
  if st.reported_at and now - st.reported_at >= 0 and now - st.reported_at < M.REPORT_S then
    return
  end
  if not st.reported_at then
    st.reported_at = now   -- the first line after REPORT_S, with samples in it
    return
  end
  st.reported_at = now
  local t = shared() or {}
  local parts = {}
  for slot = 1, M.MAX_SLOT do
    if t[slot] then parts[#parts + 1] = "P" .. slot .. "=" .. t[slot] end
  end
  local n = st.n
  log.info("[PING] %s P%s ms: %s (sent=%d pongs=%d samples=%d late=%d unknown=%d bad=%d "
    .. "pong_rate=%d all_in=%d all_out=%d all_bad=%d all_rate=%d)",
    ls.is_host and "host" or "client", tostring(ls.local_player_id),
    #parts > 0 and table.concat(parts, " ") or "none", n.sent, n.pongs, n.samples, n.late,
    n.unknown, n.bad, n.pong_rate, n.all_in, n.all_out, n.all_bad, n.all_rate)
end

-- Once a frame while a session is up (lockstep.update_peer_watch).
function M.update(now, ls, transport)
  if type(now) ~= "number" or type(ls) ~= "table" or type(transport) ~= "table"
      or type(transport.send_to) ~= "function" then
    return
  end
  local conn = type(ls.connected_players) == "table" and ls.connected_players or {}
  for pid in pairs(M._st.peers) do
    if conn[pid] ~= true then M._st.peers[pid] = nil end   -- left: none of its numbers
  end
  send_pings(now, ls, transport)
  publish(now, ls, transport)
  report(now, ls)
end

local function on_ping(packet, now, transport)
  local pid = packet.from_pid
  if not whole_in(packet.n, 1, M.MAX_SEQ) then
    M._st.n.bad = M._st.n.bad + 1
    return
  end
  local p = peer(pid)
  if p.pong_at == nil or now < p.pong_at then
    p.pong_tokens = M.PONG_BURST
  else
    p.pong_tokens = math.min(M.PONG_BURST, p.pong_tokens + (now - p.pong_at) * M.PONG_PER_S)
  end
  p.pong_at = now
  if p.pong_tokens < 1 then
    M._st.n.pong_rate = M._st.n.pong_rate + 1
    return
  end
  p.pong_tokens = p.pong_tokens - 1
  send(transport, pid, {action = "rtt_pong", n = packet.n})
  log.debug("[PING] pong to P%d n=%d", pid, packet.n)
end

local function on_pong(packet, now)
  local st = M._st
  local p = st.peers[packet.from_pid]
  local at = p and whole_in(packet.n, 1, M.MAX_SEQ) and p.out[packet.n] or nil
  if not at then
    st.n.unknown = st.n.unknown + 1
    return
  end
  p.out[packet.n] = nil
  p.out_n = p.out_n - 1
  st.n.pongs = st.n.pongs + 1
  local rtt = now - at
  if rtt < 0 or rtt > M.MAX_RTT_S then
    st.n.late = st.n.late + 1
    return
  end
  local s = p.samples
  s[#s + 1] = rtt
  if #s > M.WINDOW then table.remove(s, 1) end
  p.last_at = now
  st.n.samples = st.n.samples + 1
  log.debug("[PING] P%d rtt %.1f ms", packet.from_pid, rtt * 1000)
end

-- Client: the host's values for every slot (applied at the next publish).
local function on_all(packet, now, ls)
  local st = M._st
  if ls.is_host or packet.from_pid ~= M.HOST_PID then
    st.n.all_bad = st.n.all_bad + 1
    return
  end
  if st.all_at and now >= st.all_at and now - st.all_at < M.ALL_MIN_GAP_S then
    st.n.all_rate = st.n.all_rate + 1
    return
  end
  local ms = packet.ms
  if type(ms) ~= "table" or #ms > M.MAX_SLOT then
    st.n.all_bad = st.n.all_bad + 1
    return
  end
  local remote = {}
  for i = 1, #ms do
    local e = ms[i]
    if type(e) ~= "table" or not whole_in(e[1], 2, M.MAX_SLOT)
        or not whole_in(e[2], 0, M.MAX_MS) then
      st.n.all_bad = st.n.all_bad + 1
      return
    end
    remote[e[1]] = e[2]
  end
  st.remote = remote
  st.all_at = now
  st.n.all_in = st.n.all_in + 1
end

-- Read helpers for the HUD (TASK-713, mod/ui top bar): a slot's live ms, a
-- whole number 0..SHOW_MAX_MS, or nil while unknown (the host's slot 1 is
-- always nil: the HUD shows HOST there). Values come from shared_state's
-- ping_ms as publish() wrote it; nothing is measured or sent here.
M.SHOW_MAX_MS = 9999
function M.get_peer_ms(pid)
  if not whole_in(pid, 1, M.MAX_SLOT) then return nil end
  local t = type(shared_state) == "table" and rawget(shared_state, "ping_ms") or nil
  local ms = type(t) == "table" and rawget(t, pid) or nil
  if type(ms) ~= "number" or ms ~= ms or ms == math.huge or ms == -math.huge then
    return nil
  end
  return math.max(0, math.min(M.SHOW_MAX_MS, math.floor(ms + 0.5)))
end

-- Every known slot's ms: a fresh {pid = ms} (slots 1..MAX_SLOT, nil ones out).
function M.peer_pings()
  local out = {}
  for pid = 1, M.MAX_SLOT do out[pid] = M.get_peer_ms(pid) end
  return out
end

-- One rtt_* packet from a connected peer (lockstep.handle_packet).
function M.handle(packet, now, ls, transport)
  if type(packet) ~= "table" or type(now) ~= "number" or type(ls) ~= "table" then return end
  local action = packet.action
  if action == "rtt_ping" then
    if type(transport) == "table" and type(transport.send_to) == "function" then
      on_ping(packet, now, transport)
    end
  elseif action == "rtt_pong" then
    on_pong(packet, now)
  elseif action == "rtt_all" then
    on_all(packet, now, ls)
  end
end

return M
