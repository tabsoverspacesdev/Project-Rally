-- net/loopback.lua — Loopback TCP backend for transport.lua (same-PC test runs)
--
-- Selected with transport.set_backend("loopback", {port = n}); never used
-- otherwise. Runs the same p2p_hello / p2p_welcome handshake as the Steam path
-- over non-blocking luasocket TCP on 127.0.0.1, and writes the transport
-- module's own state fields (mode, state, player_id, is_host, peers,
-- steam_to_pid, _incoming_queue, ...) so lockstep, the lobby and host-authority
-- code read them exactly as they do for Steam.
--
-- Host:   listens on 127.0.0.1:port. Each accepted client that sends p2p_hello
--         gets the next player ID (2, 3, ...) and a p2p_welcome, then
--         on_peer_connected(pid, key) fires. host_game's callback fires on the
--         first update(), like the Steam lobby-created callback.
-- Client: connects to 127.0.0.1:port, retrying until the host listens. On
--         connect it sends p2p_hello and fires join_game's callback (the Steam
--         "joined lobby" point). On p2p_welcome it takes its player ID and fires
--         on_peer_connected(1, key). join_direct's callback fires at welcome,
--         like the Steam direct-connect path.
--
-- Framing: one JSON packet per line ("\n"). protocol.encode escapes newlines,
-- so a packet never contains a raw one.
--
-- Uses LuaSocket 2.0.2, which LOVE 0.10.2 builds into love.dll
-- (require("socket")).

local M = {}

--------------------------------------------------------------------------------
-- Configuration
--------------------------------------------------------------------------------

M.HOST = "127.0.0.1"
M.HOST_KEY = "loopback:host"     -- peer key for the host on every client
M.CLIENT_KEY_PREFIX = "loopback:conn"  -- host-side key prefix per accepted socket
M.LISTEN_BACKLOG = 8
M.MAX_ACCEPTS_PER_UPDATE = 8
M.CONNECT_ATTEMPT_S = 2          -- give one pending connect this long
M.CONNECT_RETRY_S = 0.5          -- wait between connect attempts
M.CONNECT_TIMEOUT_S = 60         -- give up reaching the host after this
M.HANDSHAKE_TIMEOUT_S = 30       -- TCP up but no p2p_welcome after this
M.RECV_CHUNK = 65536
M.MAX_READS_PER_UPDATE = 64
M.MAX_LINE_BYTES = 4 * 1024 * 1024
M.CONNECT_LOG_EVERY = 10         -- log every Nth failed connect attempt
M.UNRELIABLE_MARK = "U"          -- leads an unreliable line (JSON never starts with it)
M.UNRELIABLE_READ_MAX = 1200      -- a longer unreliable line is never decoded (S253-1)

local HANDSHAKE_ACTIONS = {
  p2p_hello = true,
  p2p_welcome = true,
  p2p_ack = true,
  p2p_refuse = true,
}

--------------------------------------------------------------------------------
-- Dependencies and logging
--------------------------------------------------------------------------------

local socket = nil
local protocol = nil
local version_check = require("mod.net.version_check")   -- TASK-258

local log_obj = nil
pcall(function() log_obj = require("mod.logger").get("LOOPBACK") end)

local function log(fmt, ...)
  if log_obj then log_obj.info(fmt, ...) end
end

local function log_error(fmt, ...)
  if log_obj then log_obj.error(fmt, ...) end
end

local function load_dependencies()
  if not socket then
    local ok, mod = pcall(require, "socket")
    if not ok or type(mod) ~= "table" then
      return false, "luasocket not available: " .. tostring(mod)
    end
    socket = mod
  end
  if not protocol then
    local ok, mod = pcall(require, "mod.net.protocol")
    if not ok then
      return false, "protocol not available: " .. tostring(mod)
    end
    protocol = mod
  end
  return true
end

local function now()
  return socket.gettime()
end

--------------------------------------------------------------------------------
-- State
--------------------------------------------------------------------------------

local st = nil

local function new_state(t, port)
  return {
    t = t,                 -- the transport module table
    port = port,
    server = nil,          -- host listen socket
    conns = {},            -- key -> conn
    conn_list = {},        -- accept order, for deterministic update order
    next_conn_n = 1,
    pending_host_cb = nil,
    join_cb = nil,
    client_conn = nil,
    connect_sock = nil,
    connect_started = 0,
    next_connect_at = 0,
    connect_attempts = 0,
    started_at = 0,
    tcp_connected_at = nil,
    stats = {
      bytes_sent = 0,
      bytes_received = 0,
      packets_sent = 0,
      packets_received = 0,
    },
  }
end

-- Reset the transport fields exactly as the Steam host_game/join_game do.
local function reset_transport_fields(t, mode)
  t.mode = mode
  t.is_host = (mode == "host")
  t.player_id = (mode == "host") and 1 or 0
  t.state = "connecting"
  t.peers = {}
  t.steam_to_pid = {}
  t.next_player_id = 2
  t._incoming_queue = {}
  t._handshake_sent_to = {}
  t._handshake_complete = {}
  t._handshake_started = 0
  t._last_handshake = 0
  t._direct_connect = false
  t._direct_host_steam_id = nil
  t._direct_connect_callback = nil
end

--------------------------------------------------------------------------------
-- Connections
--------------------------------------------------------------------------------

local function close_socket(sock)
  if sock then pcall(function() sock:close() end) end
end

local function new_conn(sock, key)
  local conn = {
    sock = sock,
    key = key,
    inbuf = "",
    out = "",
    pid = nil,
    closed = false,
  }
  st.conns[key] = conn
  st.conn_list[#st.conn_list + 1] = conn
  return conn
end

local function close_conn(conn, reason)
  if conn.closed then return end
  conn.closed = true
  close_socket(conn.sock)
  st.conns[conn.key] = nil
  for i, c in ipairs(st.conn_list) do
    if c == conn then
      table.remove(st.conn_list, i)
      break
    end
  end
  if st.client_conn == conn then st.client_conn = nil end

  local t = st.t
  local pid = conn.pid
  -- Same as Steam: the peer entry stays (no on_peer_disconnected), it just
  -- stops receiving sends.
  if pid and t.peers[pid] then t.peers[pid].connected = false end
  log("Connection %s (pid=%s) closed: %s", conn.key, tostring(pid), tostring(reason))
end

local function flush(conn)
  if conn.closed then return false end
  if conn.out == "" then return true end
  local last, err, partial = conn.sock:send(conn.out)
  local sent
  if last then
    sent = last
  elseif err == "timeout" then
    sent = partial or 0
  else
    close_conn(conn, "send: " .. tostring(err))
    return false
  end
  st.stats.bytes_sent = st.stats.bytes_sent + sent
  conn.out = conn.out:sub(sent + 1)
  return true
end

local function write_line(conn, data)
  if not conn or conn.closed then return false end
  local line = tostring(data):gsub("[\r\n]+$", "")
  conn.out = conn.out .. line .. "\n"
  st.stats.packets_sent = st.stats.packets_sent + 1
  return flush(conn)
end

-- Read whatever is available and return complete lines (without "\n").
local function read_lines(conn)
  for _ = 1, M.MAX_READS_PER_UPDATE do
    local data, err, partial = conn.sock:receive(M.RECV_CHUNK)
    local chunk = data or partial
    if chunk and #chunk > 0 then
      conn.inbuf = conn.inbuf .. chunk
      st.stats.bytes_received = st.stats.bytes_received + #chunk
    end
    if err then
      if err ~= "timeout" then close_conn(conn, "receive: " .. tostring(err)) end
      break
    end
  end

  local lines = {}
  local pos = 1
  while true do
    local nl = conn.inbuf:find("\n", pos, true)
    if not nl then break end
    local line = conn.inbuf:sub(pos, nl - 1):gsub("\r$", "")
    if line ~= "" then lines[#lines + 1] = line end
    pos = nl + 1
  end
  conn.inbuf = conn.inbuf:sub(pos)

  if #conn.inbuf > M.MAX_LINE_BYTES then
    conn.inbuf = ""
    close_conn(conn, "line longer than MAX_LINE_BYTES")
  end
  return lines
end

local function fire(cb, ...)
  if not cb then return end
  local ok, err = pcall(cb, ...)
  if not ok then log_error("Callback error: %s", tostring(err)) end
end

--------------------------------------------------------------------------------
-- Teardown
--------------------------------------------------------------------------------

local function shutdown(reason)
  if not st then return end
  local list = {}
  for i, c in ipairs(st.conn_list) do list[i] = c end
  for _, c in ipairs(list) do
    flush(c)
    close_conn(c, reason)
  end
  close_socket(st.connect_sock)
  st.connect_sock = nil
  if st.server then
    close_socket(st.server)
    st.server = nil
    log("Stopped listening on %s:%d", M.HOST, st.port)
  end
end

local function fail(reason)
  local t = st.t
  log_error("%s", reason)
  t.state = "error"
  if st.join_cb then
    local cb = st.join_cb
    st.join_cb = nil
    fire(cb, false, reason)
  end
  if t._direct_connect_callback then
    local cb = t._direct_connect_callback
    t._direct_connect_callback = nil
    fire(cb, false, reason)
  end
  fire(t.on_connection_failed, reason)
  shutdown(reason)
end

--------------------------------------------------------------------------------
-- Handshake (mirrors transport.lua handle_handshake_message)
--------------------------------------------------------------------------------

local function handle_hello(conn, packet)
  local t = st.t
  local sender = conn.key
  log("Received p2p_hello from %s (is_host=%s)", sender, tostring(packet.is_host == true))
  if not t.is_host then return end

  -- W26B-06 (test only): a relaunched joiner claims its old seat (`seat`,
  -- transport.set_backend's opts.seat). Taken only for a seat the host gave
  -- out (2 <= seat < next_player_id) whose socket is closed (its process
  -- died; a live seat is never taken over) and a same-build hello. The conn
  -- then takes the seat's key, so steam_to_pid, peers and every send work as
  -- before: welcome, REJOIN line, on_peer_rejoined, as Steam's rejoin (no
  -- on_peer_connected). Refused: one line, then a new pid as before.
  local rejoined, loud = false, false
  local claim = packet.seat
  if claim ~= nil and not t.steam_to_pid[sender] then
    local peer = type(claim) == "number" and t.peers[claim] or nil
    local why = nil
    if type(claim) ~= "number" or claim % 1 ~= 0 or claim < 2
        or claim >= t.next_player_id then
      why = "range"
    elseif type(peer) ~= "table" or type(peer.steam_id) ~= "string"
        or t.steam_to_pid[peer.steam_id] ~= claim then
      why = "no seat"
    elseif st.conns[peer.steam_id] ~= nil then
      why = "old socket still open"
    elseif not version_check.check(packet, version_check.fields()) then
      why = "version"
    end
    if why then
      log("SEAT CLAIM P%s refused: %s", tostring(claim), why)
    else
      st.conns[sender] = nil
      conn.key = peer.steam_id
      st.conns[conn.key] = conn
      sender = conn.key
      conn.pid = claim
      peer.connected = true
      rejoined, loud = t._note_rejoin(sender, claim, packet)
    end
  end

  local pid = t.steam_to_pid[sender]
  local is_new = false
  if pid then
    log("Peer %s already has pid=%d, re-sending welcome", sender, pid)
  else
    -- TASK-258: same build check as transport's host_may_admit.
    local same, vwhy = version_check.check(packet, version_check.fields())
    if not same then
      if t._host_note_version_refusal(sender, vwhy, packet) then
        write_line(conn, protocol.encode(t._with_version({
          action = "p2p_refuse",
          reason = vwhy,
        })))
      end
      return
    end
    log("VERSION ok peer %s %s", sender, version_check.describe(packet))
    version_check.note_host_ruleset()   -- TASK-710: [RULESET] session line
    pid = t.next_player_id
    t.next_player_id = pid + 1
    t.peers[pid] = {
      steam_id = sender,
      name = "Player " .. pid,
      connected = true,
    }
    t.steam_to_pid[sender] = pid
    conn.pid = pid
    is_new = true
    log("Assigned new pid=%d to peer %s", pid, sender)
    if t._note_peer_sets then t._note_peer_sets(pid, packet) end   -- TASK-436a
  end

  -- Welcome goes on the wire before anything on_peer_connected sends, so the
  -- client knows its ID before it reads lockstep's bootstrap packets.
  write_line(conn, protocol.encode(t._with_version({
    action = "p2p_welcome",
    steam_id = M.HOST_KEY,
    your_player_id = pid,
    host_player_id = 1,
  })))
  log("Sent p2p_welcome to %s (pid=%d)", sender, pid)
  t._handshake_complete[sender] = true

  if is_new then
    if t._announce_peer then t._announce_peer(pid) end
    fire(t.on_peer_connected, pid, sender)
  end
  if rejoined then   -- W26B-06: after the welcome, as transport's rejoin
    local ok, err = pcall(t._fire_rejoined, pid, sender, loud)
    if not ok then log_error("Callback error: %s", tostring(err)) end
  end
end

local function handle_welcome(conn, packet)
  local t = st.t
  log("Received p2p_welcome: my_pid=%d", packet.your_player_id or 0)
  if t.is_host then return end
  if t.state == "connected" and conn.pid == 1 then
    log("Duplicate p2p_welcome ignored")
    return
  end
  -- TASK-258: the host's build must match ours.
  local same, vwhy = version_check.check(version_check.fields(), packet)
  if not same then
    fail("version mismatch: " .. t._record_version_refusal(packet, vwhy))
    return
  end
  log("VERSION ok host %s", version_check.describe(packet))
  version_check.follow_host(packet)   -- TASK-388 (C1)

  t.player_id = packet.your_player_id or 2
  t.state = "connected"
  t.peers[1] = {
    steam_id = conn.key,
    name = "Host",
    connected = true,
  }
  t.steam_to_pid[conn.key] = 1
  conn.pid = 1
  t._handshake_complete[conn.key] = true
  if t._note_peer_sets then t._note_peer_sets(1, packet) end   -- TASK-436a
  if t._announce_peer then t._announce_peer(1) end

  if t._direct_connect and t._direct_connect_callback then
    local cb = t._direct_connect_callback
    t._direct_connect_callback = nil
    fire(cb, true)
  end

  fire(t.on_peer_connected, 1, conn.key)
end

-- TASK-258: the host refused our build. The client has one connection, the
-- host's; it is taken only while joining.
local function handle_refuse(conn, packet)
  local t = st.t
  if t.is_host or t.state ~= "connecting" or conn ~= st.client_conn then
    if log_obj then log_obj.debug("p2p_refuse from %s ignored", conn.key) end
    return
  end
  fail("version mismatch: " .. t._record_version_refusal(packet, packet.reason))
end

local function process_lines(conn, lines)
  local t = st.t
  for _, raw in ipairs(lines) do
    st.stats.packets_received = st.stats.packets_received + 1
    -- an unreliable send (TASK-253) comes as one line led by UNRELIABLE_MARK
    local channel, line = 0, raw
    if raw:sub(1, 1) == M.UNRELIABLE_MARK then channel, line = 1, raw:sub(2) end
    if channel ~= 0 and #line > M.UNRELIABLE_READ_MAX then
      st.stats.unreliable_oversize = (st.stats.unreliable_oversize or 0) + 1
      line = nil
    end
    local packet = line and protocol.decode(line)
    local action = type(packet) == "table" and packet.action or nil
    if action and HANDSHAKE_ACTIONS[action] and channel ~= 0 then
      st.stats.unreliable_handshake = (st.stats.unreliable_handshake or 0) + 1   -- ignored
    elseif action and HANDSHAKE_ACTIONS[action] then
      if action == "p2p_hello" then
        handle_hello(conn, packet)
      elseif action == "p2p_welcome" then
        handle_welcome(conn, packet)
      elseif action == "p2p_refuse" then
        handle_refuse(conn, packet)
      else
        log("Received p2p_ack from %s", conn.key)
        t._handshake_complete[conn.key] = true
      end
    elseif line then
      t._incoming_queue[#t._incoming_queue + 1] = {
        steam_id = conn.key,
        data = line,
        channel = channel,
      }
    end
  end
end

--------------------------------------------------------------------------------
-- Hosting
--------------------------------------------------------------------------------

function M.host_game(t, port, callback)
  shutdown("new host session")
  local ok, err = load_dependencies()
  if not ok then
    log_error("Failed to load dependencies: %s", err)
    if callback then callback(false, err) end
    return false
  end

  st = new_state(t, port)
  reset_transport_fields(t, "host")
  st.started_at = now()

  local server, serr = socket.tcp()
  if server then
    server:settimeout(0)
    local bound, berr = server:bind(M.HOST, port)
    if bound then
      local listening, lerr = server:listen(M.LISTEN_BACKLOG)
      if not listening then serr = "listen: " .. tostring(lerr) end
    else
      serr = "bind: " .. tostring(berr)
    end
    if serr then
      close_socket(server)
      server = nil
    end
  end

  if not server then
    local reason = string.format("Cannot listen on %s:%d (%s)", M.HOST, port, tostring(serr))
    log_error("%s", reason)
    t.state = "error"
    if callback then callback(false, reason) end
    return false
  end

  st.server = server
  st.pending_host_cb = callback or false
  log("Listening on %s:%d", M.HOST, port)
  return true
end

local function host_ready()
  local t = st.t
  t.state = "connected"
  t._handshake_started = os.time()
  t.peers[1] = {
    steam_id = M.HOST_KEY,
    name = "Host",
    connected = true,
  }
  t.steam_to_pid[M.HOST_KEY] = 1
  local cb = st.pending_host_cb
  st.pending_host_cb = nil
  log("Host ready, lobby id %s", tostring(st.port))
  if cb then fire(cb, true, tostring(st.port)) end
end

local function accept_new()
  for _ = 1, M.MAX_ACCEPTS_PER_UPDATE do
    local client = st.server:accept()
    if not client then break end
    client:settimeout(0)
    pcall(function() client:setoption("tcp-nodelay", true) end)
    local key = M.CLIENT_KEY_PREFIX .. st.next_conn_n
    st.next_conn_n = st.next_conn_n + 1
    new_conn(client, key)
    local ip, rport = client:getpeername()
    log("Accepted %s from %s:%s", key, tostring(ip), tostring(rport))
  end
end

--------------------------------------------------------------------------------
-- Joining
--------------------------------------------------------------------------------

function M.join_game(t, port, callback, direct)
  shutdown("new join session")
  local ok, err = load_dependencies()
  if not ok then
    log_error("Failed to load dependencies: %s", err)
    if callback then callback(false, err) end
    return false
  end

  st = new_state(t, port)
  reset_transport_fields(t, "client")
  st.started_at = now()
  if direct then
    t._direct_connect = true
    t._direct_host_steam_id = M.HOST_KEY
    t._direct_connect_callback = callback
  else
    st.join_cb = callback
  end
  log("Connecting to %s:%d (%s)", M.HOST, port, direct and "direct" or "join")
  return true
end

local function on_tcp_connected(sock)
  local t = st.t
  st.connect_sock = nil
  st.tcp_connected_at = now()
  st.client_conn = new_conn(sock, M.HOST_KEY)
  t._handshake_started = os.time()
  t._last_handshake = os.time()
  t._handshake_sent_to[M.HOST_KEY] = true

  log("TCP connected to %s:%d after %d attempt(s), sending p2p_hello",
    M.HOST, st.port, st.connect_attempts)
  write_line(st.client_conn, protocol.encode(t._with_version({
    action = "p2p_hello",
    steam_id = "loopback:client",
    is_host = false,
    player_id = 0,
    seat = t._loopback_seat,   -- W26B-06: nil unless the rig relaunched us
  })))

  if st.join_cb then
    local cb = st.join_cb
    st.join_cb = nil
    fire(cb, true)
  end
end

local function connect_failed(sock, why)
  close_socket(sock)
  st.connect_sock = nil
  st.next_connect_at = now() + M.CONNECT_RETRY_S
  if st.connect_attempts % M.CONNECT_LOG_EVERY == 1 then
    log("Connect attempt %d to %s:%d failed (%s), retrying",
      st.connect_attempts, M.HOST, st.port, tostring(why))
  end
end

local function step_connect()
  local tnow = now()

  if st.connect_sock then
    local sock = st.connect_sock
    local _, writable = socket.select(nil, { sock }, 0)
    if writable and #writable > 0 then
      if sock:getpeername() then
        on_tcp_connected(sock)
      else
        connect_failed(sock, "refused")
      end
    elseif tnow - st.connect_started > M.CONNECT_ATTEMPT_S then
      connect_failed(sock, "no answer")
    end
    return
  end

  if tnow < st.next_connect_at then return end

  st.connect_attempts = st.connect_attempts + 1
  local sock, err = socket.tcp()
  if not sock then
    connect_failed(nil, err)
    return
  end
  sock:settimeout(0)
  pcall(function() sock:setoption("tcp-nodelay", true) end)
  local res, cerr = sock:connect(M.HOST, st.port)
  if res then
    on_tcp_connected(sock)
  elseif cerr == "timeout" then
    st.connect_sock = sock
    st.connect_started = tnow
  else
    connect_failed(sock, cerr)
  end
end

--------------------------------------------------------------------------------
-- Update
--------------------------------------------------------------------------------

function M.update(t)
  if not st or st.t ~= t then return end

  if t.is_host then
    if st.pending_host_cb ~= nil then host_ready() end
    if st.server then accept_new() end
  elseif t.state == "connecting" then
    local tnow = now()
    if not st.client_conn then
      if tnow - st.started_at > M.CONNECT_TIMEOUT_S then
        fail(string.format("No host on %s:%d after %ds", M.HOST, st.port, M.CONNECT_TIMEOUT_S))
        return
      end
      step_connect()
    elseif tnow - st.tcp_connected_at > M.HANDSHAKE_TIMEOUT_S then
      fail("Handshake timeout")
      return
    end
  end

  local list = {}
  for i, c in ipairs(st.conn_list) do list[i] = c end
  for _, conn in ipairs(list) do
    if not conn.closed then
      local lines = read_lines(conn)
      process_lines(conn, lines)
      flush(conn)
    end
  end

  -- A client whose host connection dropped before welcome tries again.
  if not t.is_host and t.state == "connecting" and not st.client_conn
      and st.tcp_connected_at then
    log("Host connection lost before welcome, reconnecting")
    st.tcp_connected_at = nil
    st.started_at = now()
    st.next_connect_at = now() + M.CONNECT_RETRY_S
  end
end

--------------------------------------------------------------------------------
-- Send / Receive (same semantics as the Steam path)
--------------------------------------------------------------------------------

function M.send(t, data)
  if not st or t.state ~= "connected" then return false end
  local sent = false
  for pid, peer in pairs(t.peers) do
    if pid ~= t.player_id and peer.connected then
      if write_line(st.conns[peer.steam_id], data) then sent = true end
    end
  end
  return sent
end

-- TASK-253: the TCP stream is reliable anyway; the mark only tells the peer
-- which channel it came on (transport's drop model makes the loss).
function M.send_unreliable(t, data)
  if not st or t.state ~= "connected" then return false end
  local sent = false
  for pid, peer in pairs(t.peers) do
    if pid ~= t.player_id and peer.connected then
      if write_line(st.conns[peer.steam_id], M.UNRELIABLE_MARK .. data) then sent = true end
    end
  end
  return sent
end

function M.send_to(t, player_id, data)
  if not st then return false end
  local peer = t.peers[player_id]
  if not peer then return false end
  return write_line(st.conns[peer.steam_id], data)
end

function M.broadcast(t, data, exclude_pid)
  if not st then return false end
  for pid, peer in pairs(t.peers) do
    if pid ~= t.player_id and pid ~= exclude_pid and peer.connected then
      write_line(st.conns[peer.steam_id], data)
    end
  end
  return true
end

function M.receive_all(t)
  local messages = t._incoming_queue or {}
  t._incoming_queue = {}
  local result = {}
  if not protocol then return result end
  for _, msg in ipairs(messages) do
    local pid = t.steam_to_pid[msg.steam_id] or 0
    local packet = protocol.decode(msg.data)
    if packet then
      packet.from_pid = pid
      packet.from_channel = msg.channel == 1 and 1 or 0   -- as transport.receive_all
      result[#result + 1] = {
        player_id = pid,
        data = msg.data,
        packet = packet,
      }
    end
  end
  return result
end

--------------------------------------------------------------------------------
-- Disconnect / Status
--------------------------------------------------------------------------------

function M.disconnect(t, reason)
  reason = reason or "user disconnect"
  log("Disconnecting: %s", reason)
  shutdown(reason)
  st = nil

  t.mode = nil
  t.state = "disconnected"
  t.player_id = 0
  t.is_host = false
  t.peers = {}
  t.steam_to_pid = {}
  t._incoming_queue = {}
  t._handshake_complete = {}
  t._handshake_sent_to = {}
  t._direct_connect = false
  t._direct_host_steam_id = nil
  t._direct_connect_callback = nil
end

-- Names for transport.get_local_name / get_player_name: the host is "Host",
-- clients are "Player N" (the names put in t.peers by the handshake).
function M.get_player_name(t, pid)
  local peer = t.peers[pid]
  if peer and peer.name then return peer.name end
  if pid and pid > 0 and pid == t.player_id then
    if pid == 1 then return "Host" end
    return "Player " .. pid
  end
  return nil
end

function M.get_local_name(t)
  if not t.player_id or t.player_id <= 0 then return nil end
  return M.get_player_name(t, t.player_id)
end

function M.get_lobby_id()
  if st then return tostring(st.port) end
  return nil
end

function M.get_stats(t)
  local stats = {
    mode = t.mode,
    state = t.state,
    player_id = t.player_id,
    is_host = t.is_host,
    peer_count = t.get_player_count(),
    lobby_id = M.get_lobby_id(),
    backend = "loopback",
  }
  if st then
    stats.bytes_sent = st.stats.bytes_sent
    stats.bytes_received = st.stats.bytes_received
    stats.packets_sent = st.stats.packets_sent
    stats.packets_received = st.stats.packets_received
  end
  return stats
end

return M
