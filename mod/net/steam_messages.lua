-- net/steam_messages.lua — Steam P2P messaging via ISteamNetworking (legacy API)
--
-- Uses the older ISteamNetworking API which is available in the game's Steam SDK.
-- Combined with Steam Lobbies for peer discovery, both sides know each other's Steam IDs
-- and can send packets to each other, implicitly accepting sessions.
--
-- Usage:
--   local messages = require("mod.net.steam_messages")
--   messages.init()
--   messages.send_to_user(steam_id_str, data)
--   local msgs = messages.receive_messages()

local M = {}

local ffi = require("ffi")

--------------------------------------------------------------------------------
-- Configuration
--------------------------------------------------------------------------------

M.P2P_CHANNEL = 0  -- Channel for game messages
M.UNRELIABLE_CHANNEL = 1  -- snapshot parts only, sent unreliable (TASK-253)
M.UNRELIABLE_READ_MAX = 1200  -- the largest honest channel-1 packet: 1199 B + "\n" (S253-1)
M.unreliable_oversize = 0     -- channel-1 packets over it: read off the queue, never decoded

-- Receive budget (TASK-321, audit N318-1 and N318-2). Per channel per frame.
-- Honest peak (TASK-272 vm run, client): about 70 packets a second on
-- channel 0, about 1 KB/s of snapshot parts on channel 1, so about one or two
-- packets a frame. Over a budget the rest stays in Steam's queue for the next
-- frame. Strangers (no seat, not our host) don't spend the seated budget.
M.READ_BUFFER_SIZE = 8192      -- the read buffer; a bigger packet is dropped (N318-2)
M.RECV_READS_MAX = 512         -- ReadP2PPacket calls, any sender
-- M-3 (TASK-326): channel 0 at 16 packets / 32 KB, about 10 times the honest
-- peak. A joiner has one known sender (its host); with MAX_PLAYERS = 6 the
-- host shares this budget among up to 5 seated joiners (about 6 honest
-- packets a frame), and over it is a delay, not a drop. A per-sender read
-- needs more than v1's FIFO channel can give.
M.RECV_PACKETS_MAX = {[0] = 16, [1] = 32}             -- handed up from known senders
M.RECV_BYTES_MAX = {[0] = 32 * 1024, [1] = 32 * 1024}
M.STRANGER_READ_MAX = 2048     -- a stranger's packet handed up only this small (a hello)
M.STRANGER_PER_SENDER = 1      -- per stranger a frame, channel 0 only (S321-1)
M.STRANGER_PACKETS_MAX = 8     -- all strangers together a frame
M.DRAIN_BUFFER_MAX = 1024 * 1024  -- v1's reliable limit: a bigger packet is read off whole (S321-4)
-- Counters, never reset (transport logs the change)
M.recv_oversize = 0            -- packets over READ_BUFFER_SIZE: read off, never copied
M.recv_stranger_dropped = 0    -- strangers' packets read off, never copied
M.recv_stranger_repeat = 0     -- strangers' packets over STRANGER_PER_SENDER only, never copied
M.recv_capped = 0              -- frames a channel stopped at a budget
M.recv_blocked = 0             -- reads from a blocked sender: read off, never copied
-- TASK-321c: what the last oversize packet was, for transport's info line:
-- "<bytes>B ch<n> <seated|stranger> <action>/<cmd_type>". A name is shown only
-- if it is in OVERSIZE_NAMES (the mod's real actions and cmd_types), else "?"
-- (S162-1: no peer text, so no Steam ID, reaches the line). Bytes over
-- OVERSIZE_BYTES_SHOWN show as that number and "+" (no 9+ digit run, S309-3).
-- Its first and last OVERSIZE_PEEK bytes are looked at (an encoder may put
-- action after a long field).
M.OVERSIZE_PEEK = 512
M.OVERSIZE_NAME_MAX = 32
M.OVERSIZE_BYTES_SHOWN = 99999999
M.OVERSIZE_NAMES = {}
for _, n in ipairs({
  -- actions (lockstep.handle_packet, transport handshake, ping, hop_status)
  "alive", "tick_cmds", "test_ping", "game_cmd", "debug_logs", "snap",
  "rtt_ping", "rtt_pong", "rtt_all", "hop_report", "hop_relay",
  "p2p_hello", "p2p_welcome", "p2p_ack", "p2p_refuse",
  -- cmd_types
  "build_tower", "sell_tower", "upgrade_power", "buy_attack", "buy_soldier",
  "call_wave", "set_rally", "set_tower_point", "start_battle", "quit_level", "tap",
  "use_power_1", "use_power_2", "use_power_3", "move_hero", "cursor", "hero_select",
  "pause", "start_countdown", "resume", "mp_pause", "mp_ready", "ready_to_start",
  "level_info", "level_loaded", "client_diag", "host_state", "host_corrections",
  "host_spawns", "combat_events", "host_buff", "host_aura", "target_sync",
  "heroes_in", "session_state", "mp_victory", "hero_path", "spend_refused",
  "vote_state", "restart_level",
}) do M.OVERSIZE_NAMES[n] = true end
M.recv_oversize_last = nil

-- S321-3 (TASK-326): a stranger that sends more than STRANGER_FLOOD_PER_S
-- packets in one second (an honest join sends a few) has its session closed,
-- so Steam drops its queue, and is blocked: its later reads are counted only,
-- and transport refuses its session requests and hellos until the next
-- disconnect (reset_blocked). At most STRANGER_FLOOD_SIDS senders are counted
-- a second; the window starts over each second.
M.STRANGER_FLOOD_PER_S = 2000
M.STRANGER_FLOOD_SIDS = 64
M.blocked = {}                 -- sid -> true
M._flooders = {}               -- sids blocked since transport last took them
M._flood_at = nil              -- the window's start (clock seconds)
M._flood_by = {}               -- sid -> reads this window
M._flood_sids = 0

-- Send types
M.SEND_UNRELIABLE = 0
M.SEND_UNRELIABLE_NO_DELAY = 1
M.SEND_RELIABLE = 2
M.SEND_RELIABLE_WITH_BUFFERING = 3

--------------------------------------------------------------------------------
-- State
--------------------------------------------------------------------------------

M.state = "disconnected"  -- "disconnected", "ready", "error"
M.my_steam_id = nil
M.my_steam_id_str = nil

-- FFI handles
M.steam_lib = nil
M.steam_networking = nil

-- Stats
M.bytes_sent = 0
M.bytes_received = 0
M.packets_sent = 0
M.packets_received = 0

-- Message queue
M._incoming_queue = {}

-- Known peers (steam_id_str -> {accepted, ...})
M.peers = {}

--------------------------------------------------------------------------------
-- Logging
--------------------------------------------------------------------------------

-- Written through mod.logger, so an autotest role gets its own file
-- (_mp_lockstep_log_<role>.txt); without a role, the shared default file.
local log_obj = nil
pcall(function() log_obj = require("mod.logger").get("STEAM_MSG") end)

local function log(fmt, ...)
  if log_obj then log_obj.info(fmt, ...) end
end

local function log_error(fmt, ...)
  if log_obj then log_obj.error(fmt, ...) end
end

-- A Steam ID for an info or error line: its last 4 digits (TASK-188 S188-8).
local short_sid = require("mod.util").short_sid

-- Per-packet and per-frame lines. Debug level only: info lines also go into
-- logger.log_buffer, which lockstep sends to the peer as debug_logs packets.
-- Logging each send/receive at info would refill that buffer forever.
local function log_debug(fmt, ...)
  if log_obj then log_obj.debug(fmt, ...) end
end

--------------------------------------------------------------------------------
-- FFI Definitions - Using OLD ISteamNetworking API
--------------------------------------------------------------------------------

local function define_steam_ffi()
  if M._ffi_defined then return true end

  local ok, err = pcall(function()
    ffi.cdef[[
      // Steam client functions (may already be defined)
      intptr_t SteamClient();
      intptr_t SteamAPI_ISteamClient_GetISteamNetworking(intptr_t instancePtr, int32 hSteamUser, int32 hSteamPipe, const char* pchVersion);

      // ISteamNetworking P2P functions (OLD API - available in KR's SDK)
      bool SteamAPI_ISteamNetworking_SendP2PPacket(
        intptr_t instancePtr,
        uint64 steamIDRemote,
        const void* pubData,
        uint32 cubData,
        int32 eP2PSendType,
        int32 nChannel
      );

      bool SteamAPI_ISteamNetworking_IsP2PPacketAvailable(
        intptr_t instancePtr,
        uint32* pcubMsgSize,
        int32 nChannel
      );

      bool SteamAPI_ISteamNetworking_ReadP2PPacket(
        intptr_t instancePtr,
        void* pubDest,
        uint32 cubDest,
        uint32* pcubMsgSize,
        uint64* psteamIDRemote,
        int32 nChannel
      );

      bool SteamAPI_ISteamNetworking_AcceptP2PSessionWithUser(
        intptr_t instancePtr,
        uint64 steamIDRemote
      );

      bool SteamAPI_ISteamNetworking_CloseP2PSessionWithUser(
        intptr_t instancePtr,
        uint64 steamIDRemote
      );

      bool SteamAPI_ISteamNetworking_AllowP2PPacketRelay(
        intptr_t instancePtr,
        bool bAllow
      );
    ]]
  end)

  if not ok then
    log("FFI cdef note (may be duplicate): %s", tostring(err))
  end

  M._ffi_defined = true
  return true
end

--------------------------------------------------------------------------------
-- Steam Initialization
--------------------------------------------------------------------------------

local function init_steam()
  if M.steam_networking then return true end

  define_steam_ffi()

  -- Get the game's Steam service
  local steam_service = package.loaded["platform_services_steam"]
  if not steam_service or type(steam_service) ~= "table" then
    return false, "Game Steam service not loaded"
  end

  if not steam_service.inited or not steam_service.lib then
    return false, "Game Steam service not initialized"
  end

  M.steam_lib = steam_service.lib
  local lib = M.steam_lib
  local pipe = steam_service.pipe
  local user = steam_service.user

  -- Get SteamClient
  local client = lib.SteamClient()
  if client == nil or client == 0 then
    return false, "SteamClient() returned null"
  end

  -- Get ISteamNetworking interface (OLD API)
  local net_versions = {"SteamNetworking006", "SteamNetworking005", "SteamNetworking004"}
  for _, ver in ipairs(net_versions) do
    M.steam_networking = lib.SteamAPI_ISteamClient_GetISteamNetworking(client, user, pipe, ver)
    if M.steam_networking ~= nil and M.steam_networking ~= 0 then
      log("Got ISteamNetworking interface: %s", ver)
      break
    end
  end

  if M.steam_networking == nil or M.steam_networking == 0 then
    return false, "Could not get ISteamNetworking interface"
  end

  -- Enable P2P relay through Steam servers (helps with NAT)
  pcall(function()
    local relay_ok = lib.SteamAPI_ISteamNetworking_AllowP2PPacketRelay(M.steam_networking, true)
    log("AllowP2PPacketRelay: %s", tostring(relay_ok))
  end)

  -- Get our Steam ID from lobby module if available
  pcall(function()
    local lobby = require("mod.net.steam_lobby")
    if lobby and lobby.my_steam_id_str then
      M.my_steam_id_str = lobby.my_steam_id_str
    end
  end)

  log("Steam P2P messaging initialized (using ISteamNetworking)")
  M.state = "ready"
  return true
end

--------------------------------------------------------------------------------
-- Public API
--------------------------------------------------------------------------------

function M.init()
  local ok, err = init_steam()
  if not ok then
    log_error("Init failed: %s", tostring(err))
    M.state = "error"
    return false, err
  end
  return true
end

-- Steam ID string -> uint64 without losing precision: the shared arithmetic
-- parser (TASK-051; no loadstring).
local parse_uint64 = require("mod.net.steam_id").parse_text

function M.send_to_user(steam_id_str, data, send_type, channel)
  if not M.steam_networking then
    local ok, err = M.init()
    if not ok then return false, err end
  end

  send_type = send_type or M.SEND_RELIABLE
  channel = channel or M.P2P_CHANNEL

  -- Ensure newline termination for protocol compatibility
  if not data:match("\n$") then
    data = data .. "\n"
  end

  -- Convert steam ID string to uint64 (using proper 64-bit parsing)
  local steam_id = parse_uint64(steam_id_str)
  if not steam_id or steam_id == 0 then
    log_error("Invalid Steam ID: %s", short_sid(steam_id_str))
    return false, "Invalid Steam ID"
  end

  local result = M.steam_lib.SteamAPI_ISteamNetworking_SendP2PPacket(
    M.steam_networking,
    steam_id,
    data,
    #data,
    send_type,
    channel
  )

  if result then
    M.bytes_sent = M.bytes_sent + #data
    M.packets_sent = M.packets_sent + 1

    -- Track peer and pre-accept their session
    if not M.peers[steam_id_str] then
      M.peers[steam_id_str] = { accepted = true }
      -- Sending implicitly accepts, but let's be explicit too
      pcall(function()
        M.steam_lib.SteamAPI_ISteamNetworking_AcceptP2PSessionWithUser(M.steam_networking, steam_id)
      end)
    end

    log_debug("Sent %d bytes to %s", #data, short_sid(steam_id_str))
    return true
  else
    log_error("SendP2PPacket failed to %s", short_sid(steam_id_str))
    return false, "SendP2PPacket failed"
  end
end

local function flood_clock()
  local t = rawget(_G, "love") and love.timer
  if type(t) == "table" and type(t.getTime) == "function" then return t.getTime() end
  return os.clock()
end

-- S321-3: one read from a stranger (not known, not blocked). Over
-- STRANGER_FLOOD_PER_S in the window it is closed and blocked; true then.
local function note_stranger_read(sid, now)
  if M._flood_at == nil or now - M._flood_at >= 1 or now < M._flood_at then
    M._flood_at, M._flood_by, M._flood_sids = now, {}, 0
  end
  local n = M._flood_by[sid]
  if n == nil then
    if M._flood_sids >= M.STRANGER_FLOOD_SIDS then return false end
    M._flood_sids = M._flood_sids + 1
    n = 0
  end
  n = n + 1
  M._flood_by[sid] = n
  if n <= M.STRANGER_FLOOD_PER_S then return false end
  M.blocked[sid] = true
  M._flooders[#M._flooders + 1] = sid
  pcall(M.close_session, sid)
  return true
end

-- Transport: the sids blocked since the last call (it logs and refuses them).
function M.take_flooders()
  local list = M._flooders
  M._flooders = {}
  return list
end

-- Transport, at disconnect: the blocks last one lobby or session.
function M.reset_blocked()
  M.blocked = {}
  M._flooders = {}
  M._flood_at, M._flood_by, M._flood_sids = nil, {}, 0
end

-- TASK-321c: the action and cmd_type of an oversize packet that was read
-- whole into buf (n bytes there), as M.recv_oversize_last. Only the
-- packet's edges are copied, never more than 2 x OVERSIZE_PEEK bytes.
local function name_in(text, key)
  local v = text:match('"' .. key .. '":"([%a_][%w_]*)"')
  if v and #v <= M.OVERSIZE_NAME_MAX and M.OVERSIZE_NAMES[v] then return v end
  return nil   -- S162-1: a name not on the list is never shown
end
local function note_oversize(buf, n, bytes, channel, known)
  local action, cmd_type = nil, nil
  if n > 0 then
    local peek = math.min(n, M.OVERSIZE_PEEK)
    local head = ffi.string(buf, peek)
    local tail = n > peek and ffi.string(buf + (n - peek), peek) or ""
    action = name_in(head, "action") or name_in(tail, "action")
    cmd_type = name_in(head, "cmd_type") or name_in(tail, "cmd_type")
  end
  local shown = bytes > M.OVERSIZE_BYTES_SHOWN and (M.OVERSIZE_BYTES_SHOWN .. "+")
    or tostring(bytes)
  M.recv_oversize_last = string.format("%sB ch%d %s %s/%s", shown, channel,
    known and "seated" or "stranger", action or "?", cmd_type or "?")
end

-- is_known(sid) (optional): true for a seated sender or our host. Without it
-- every sender counts as known.
function M.receive_messages(channel, is_known)
  if not M.steam_networking then return {} end

  channel = channel or M.P2P_CHANNEL

  local messages = {}
  local msg_size = ffi.new("uint32[1]")
  local remote_id = ffi.new("uint64[1]")
  local buf_size = M.READ_BUFFER_SIZE
  local buffer = ffi.new("char[?]", buf_size)
  local max_packets = M.RECV_PACKETS_MAX[channel] or M.RECV_PACKETS_MAX[0]
  local max_bytes = M.RECV_BYTES_MAX[channel] or M.RECV_BYTES_MAX[0]
  local reads, known_n, known_bytes, stranger_n = 0, 0, 0, 0
  local stranger_by = {}   -- sid -> packets copied this pass (S321-1)
  local now = flood_clock()

  -- Debug: track polling
  M._poll_count = (M._poll_count or 0) + 1
  if M._poll_count % 30 == 1 then
    local avail = M.steam_lib.SteamAPI_ISteamNetworking_IsP2PPacketAvailable(M.steam_networking, msg_size, channel)
    log_debug("[POLL_DEBUG] poll#%d avail=%s steam_lib=%s networking=%s",
      M._poll_count, tostring(avail), tostring(M.steam_lib ~= nil), tostring(M.steam_networking ~= nil))
  end

  -- Read the available packets, within the budget (TASK-321). The checks run
  -- before each read: a packet left unread stays in Steam's queue.
  while M.steam_lib.SteamAPI_ISteamNetworking_IsP2PPacketAvailable(M.steam_networking, msg_size, channel) do
    local next_size = tonumber(msg_size[0]) or 0
    if reads >= M.RECV_READS_MAX or known_n >= max_packets
        or (known_bytes > 0 and known_bytes + math.min(next_size, buf_size) > max_bytes) then
      M.recv_capped = M.recv_capped + 1
      break
    end
    reads = reads + 1
    local actual_size = ffi.new("uint32[1]")
    -- S321-4: a packet over the buffer is read whole into a drain buffer
    -- (kept, grown to the largest seen, at most DRAIN_BUFFER_MAX), so it
    -- always comes off the queue; it is never copied out of it.
    -- S321-7: allocated once, at DRAIN_BUFFER_MAX, the first time it is needed.
    local read_buf, read_cap = buffer, buf_size
    if next_size > buf_size then
      read_cap = math.min(next_size, M.DRAIN_BUFFER_MAX)
      if not M._drain_buf then
        M._drain_buf, M._drain_size = ffi.new("char[?]", M.DRAIN_BUFFER_MAX), M.DRAIN_BUFFER_MAX
      end
      read_buf = M._drain_buf
    end

    local read = M.steam_lib.SteamAPI_ISteamNetworking_ReadP2PPacket(
      M.steam_networking, read_buf, read_cap, actual_size, remote_id, channel)
    -- N318-2: Steam may report a bigger packet's full size; never copy past
    -- the buffer, and drop a packet that didn't fit.
    local size = read and tonumber(actual_size[0]) or 0
    local sender_id_str = read and tostring(remote_id[0]):gsub("ULL", ""):gsub("LL", "")
    local known = read and (is_known == nil or is_known(sender_id_str))
    if read and not known and (M.blocked[sender_id_str]
        or note_stranger_read(sender_id_str, now)) then
      M.recv_blocked = M.recv_blocked + 1                  -- S321-3: counted only
    elseif read and (size > buf_size or next_size > buf_size) then
      M.recv_oversize = M.recv_oversize + 1                -- counted, not logged
      -- only a packet read whole is looked at (read_cap holds all of it)
      local whole = size > 0 and size <= read_cap
      pcall(note_oversize, read_buf, whole and size or 0, math.max(size, next_size), channel,
        known)
    elseif read and channel == M.UNRELIABLE_CHANNEL and size > M.UNRELIABLE_READ_MAX then
      M.unreliable_oversize = M.unreliable_oversize + 1   -- counted, not logged (S253-1)
    elseif read and not known and (channel ~= M.P2P_CHANNEL or size > M.STRANGER_READ_MAX
        or stranger_n >= M.STRANGER_PACKETS_MAX) then
      M.recv_stranger_dropped = M.recv_stranger_dropped + 1   -- N318-1: never copied
    elseif read and not known and (stranger_by[sender_id_str] or 0) >= M.STRANGER_PER_SENDER then
      -- an honest join can do this (a retried hello, the ack behind its
      -- hello): its own counter, debug only (WARDEN-189 round 2)
      M.recv_stranger_repeat = M.recv_stranger_repeat + 1
    elseif read then
      local sender_id = remote_id[0]
      if known then
        known_n, known_bytes = known_n + 1, known_bytes + size
      else
        stranger_n = stranger_n + 1
        stranger_by[sender_id_str] = (stranger_by[sender_id_str] or 0) + 1
      end
      local data = ffi.string(buffer, math.min(size, buf_size))

      M.bytes_received = M.bytes_received + size
      M.packets_received = M.packets_received + 1

      -- Accept session from sender (in case we haven't already)
      if not M.peers[sender_id_str] then
        M.peers[sender_id_str] = { accepted = true }
        pcall(function()
          M.steam_lib.SteamAPI_ISteamNetworking_AcceptP2PSessionWithUser(M.steam_networking, sender_id)
        end)
      end

      table.insert(messages, {
        data = data,
        steam_id = sender_id_str,
        channel = channel,
        size = actual_size[0],
      })

      log_debug("Received %d bytes from %s", actual_size[0], short_sid(sender_id_str))
    end
  end

  return messages
end

function M.accept_session(steam_id_str)
  if not M.steam_networking then return false end

  local steam_id = parse_uint64(steam_id_str)
  if not steam_id or steam_id == 0 then return false end

  M.peers[steam_id_str] = M.peers[steam_id_str] or {}
  M.peers[steam_id_str].accepted = true

  return M.steam_lib.SteamAPI_ISteamNetworking_AcceptP2PSessionWithUser(M.steam_networking, steam_id)
end

function M.close_session(steam_id_str)
  if not M.steam_networking then return false end

  local steam_id = parse_uint64(steam_id_str)
  if not steam_id or steam_id == 0 then return false end

  M.peers[steam_id_str] = nil

  return M.steam_lib.SteamAPI_ISteamNetworking_CloseP2PSessionWithUser(M.steam_networking, steam_id)
end

--------------------------------------------------------------------------------
-- Update Loop
--------------------------------------------------------------------------------

-- is_known(sid): see receive_messages (transport passes its seat check).
function M.update(is_known)
  -- Pump Steam callbacks so pending P2P messages get delivered
  if M.steam_lib then
    local ok, err = pcall(function() M.steam_lib.SteamAPI_RunCallbacks() end)
    if not ok and not M._runcb_error_logged then
      log("ERROR: RunCallbacks failed: %s", tostring(err))
      M._runcb_error_logged = true
    end
  else
    -- steam_lib not set yet — try to get it from game's platform services
    if not M._runcb_fallback_tried then
      pcall(function()
        local ps = package.loaded["platform_services_steam"]
        if ps and ps.lib then
          M.steam_lib = ps.lib
          log("Got steam_lib from platform_services for RunCallbacks")
        end
      end)
      M._runcb_fallback_tried = true
    end
  end

  -- Receive any pending messages and queue them; each keeps its channel
  for _, channel in ipairs({M.P2P_CHANNEL, M.UNRELIABLE_CHANNEL}) do
    for _, msg in ipairs(M.receive_messages(channel, is_known)) do
      table.insert(M._incoming_queue, msg)
    end
  end
end

function M.get_queued_messages()
  local msgs = M._incoming_queue
  M._incoming_queue = {}
  return msgs
end

--------------------------------------------------------------------------------
-- Status
--------------------------------------------------------------------------------

function M.get_state()
  return M.state
end

function M.is_ready()
  return M.state == "ready" and M.steam_networking ~= nil
end

function M.get_stats()
  return {
    bytes_sent = M.bytes_sent,
    bytes_received = M.bytes_received,
    packets_sent = M.packets_sent,
    packets_received = M.packets_received,
    peer_count = 0,
  }
end

function M.set_my_steam_id(steam_id_str)
  M.my_steam_id_str = steam_id_str
end

return M
