-- net/transport.lua — Unified transport abstraction for multiplayer networking
--
-- Architecture: Steam Lobbies for peer discovery + ISteamNetworkingMessages for P2P
--
-- Flow:
--   1. Host creates a lobby -> gets lobby ID to share
--   2. Client joins lobby (via ID or Steam invite)
--   3. Both see each other via lobby member list
--   4. Both send P2P messages -> sessions established implicitly
--   5. Game data flows over P2P
--
-- Usage:
--   local transport = require("mod.net.transport")
--   transport.host_game(function(ok, lobby_id) ... end)
--   transport.join_game(lobby_id, function(ok) ... end)
--
-- Backends: Steam (default) or loopback TCP on 127.0.0.1 for same-PC test runs
-- (mod/net/loopback.lua). Pick with transport.set_backend(name, opts) BEFORE
-- host_game/join_game. If set_backend is never called, every function below
-- runs the Steam code path unchanged.

local M = {}

-- Dependencies (loaded on demand)
local steam_lobby = nil
local steam_messages = nil      -- ISteamNetworking P2P messaging
local protocol = nil
local loopback = nil            -- mod.net.loopback, only after set_backend("loopback")

--------------------------------------------------------------------------------
-- Logging (through mod.logger, so an autotest role gets its own file)
--------------------------------------------------------------------------------

local log_obj = nil
pcall(function() log_obj = require("mod.logger").get("TRANSPORT") end)

local function log(fmt, ...)
  if log_obj then log_obj.info(fmt, ...) end
end

local function log_error(fmt, ...)
  if log_obj then log_obj.error(fmt, ...) end
end

-- A Steam ID for an info or error line: its last 4 digits (TASK-188 S188-8).
local short_sid = require("mod.util").short_sid

-- Build identity carried by p2p_hello / p2p_welcome (TASK-258).
local version_check = require("mod.net.version_check")

-- LuaJIT's bit library, for the invite tag (TASK-319).
local bit = require("bit")

log("transport.lua loaded (v2 - lobbies)")

--------------------------------------------------------------------------------
-- Configuration
--------------------------------------------------------------------------------

M.HANDSHAKE_INTERVAL = 1  -- Seconds between handshake attempts
M.HANDSHAKE_TIMEOUT = 30  -- Seconds before giving up on handshake

M.BACKEND_STEAM = "steam"
M.BACKEND_LOOPBACK = "loopback"

-- Unreliable sends (TASK-253): snapshot parts on their own channel, so a lost
-- one never holds up the reliable channel 0. Steam v1 refuses an unreliable
-- packet above 1200 bytes; steam_messages adds a "\n".
M.UNRELIABLE_CHANNEL = 1
M.UNRELIABLE_MAX_BYTES = 1199
M.DROP_PCT_MAX = 50             -- test loss (--mp-drop-pct), unreliable sends only
M.DROP_SEED = 20261216          -- MINSTD state, 1 .. DROP_MODULUS - 1
M.DROP_MULTIPLIER = 48271       -- Park-Miller MINSTD: every product stays under 2^47,
M.DROP_MODULUS = 2147483647     -- exact in a double (a 2^30 multiplier passed 2^53)
M._unreliable = {sent = 0, dropped = 0, too_big = 0, failed = 0}
M._drop_state = M.DROP_SEED
M.LOOPBACK_DEFAULT_PORT = 47788  -- set_backend("loopback") without opts.port

--------------------------------------------------------------------------------
-- Backend selection
--------------------------------------------------------------------------------

M._backend = M.BACKEND_STEAM
M._loopback_port = M.LOOPBACK_DEFAULT_PORT

local function use_loopback()
  return M._backend == M.BACKEND_LOOPBACK and loopback ~= nil
end

-- Select the transport backend: "steam" (default) or "loopback".
-- opts.port: loopback TCP port (default M.LOOPBACK_DEFAULT_PORT).
-- Must be called before host_game/join_game. Returns true, or false + error.
function M.set_backend(name, opts)
  name = name or M.BACKEND_STEAM
  if name ~= M.BACKEND_STEAM and name ~= M.BACKEND_LOOPBACK then
    log_error("set_backend: unknown backend '%s'", tostring(name))
    return false, "unknown backend: " .. tostring(name)
  end
  if M.state == "connecting" or M.state == "connected" then
    log_error("set_backend(%s) ignored: already %s on %s", name, M.state, M._backend)
    return false, "set_backend must be called before host_game/join_game"
  end

  local port = M.LOOPBACK_DEFAULT_PORT
  if name == M.BACKEND_LOOPBACK then
    if opts and opts.port ~= nil then
      port = tonumber(opts.port)
      if not port or port < 1 or port > 65535 or port % 1 ~= 0 then
        log_error("set_backend: bad loopback port '%s'", tostring(opts.port))
        return false, "bad port: " .. tostring(opts.port)
      end
    end
    local ok, mod = pcall(require, "mod.net.loopback")
    if not ok then
      log_error("set_backend: cannot load mod.net.loopback: %s", tostring(mod))
      return false, tostring(mod)
    end
    loopback = mod
  end

  M._backend = name
  M._loopback_port = port
  -- W26B-06: a relaunched test joiner's seat claim (loopback hello `seat`),
  -- kept only for loopback; never read on Steam.
  M._loopback_seat = nil
  if name == M.BACKEND_LOOPBACK and opts and opts.seat ~= nil then
    local seat = opts.seat
    -- (NaN and +-inf fail seat % 1 == 0; the host checks the seat exists)
    if type(seat) == "number" and seat % 1 == 0 and seat >= 2 then
      M._loopback_seat = seat
    else
      log_error("set_backend: bad loopback seat '%s' ignored", tostring(seat))
    end
  end
  if name == M.BACKEND_LOOPBACK then
    log("Backend set to loopback (127.0.0.1:%d)", port)
  else
    log("Backend set to steam")
  end
  return true
end

--------------------------------------------------------------------------------
-- State
--------------------------------------------------------------------------------

M.mode = nil  -- "host" or "client" or nil
M.state = "disconnected"  -- "disconnected", "connecting", "connected", "error"
M.player_id = 0  -- Our player ID (1 = host)
M.is_host = false

-- Peer tracking
M.peers = {}  -- player_id -> {steam_id, name, connected}
M.steam_to_pid = {}  -- steam_id_str -> player_id
M.next_player_id = 2

-- Handshake state
M._handshake_started = 0
M._last_handshake = 0
M._handshake_complete = {}  -- steam_id_str -> true
M._handshake_sent_to = {}   -- steam_id_str -> true (track who we've sent handshake to)

-- Callbacks
M.on_peer_connected = nil
M.on_peer_disconnected = nil
M.on_peer_rejoined = nil     -- TASK-442: host, (pid, steam_id_str, loud) after a rejoin's welcome
M.on_connection_failed = nil
M.on_message = nil

-- Message queue
M._incoming_queue = {}

--------------------------------------------------------------------------------
-- Dependency Loading
--------------------------------------------------------------------------------

local function load_dependencies()
  if not steam_lobby then
    local ok, mod = pcall(require, "mod.net.steam_lobby")
    if ok then steam_lobby = mod end
  end

  if not steam_messages then
    local ok, mod = pcall(require, "mod.net.steam_messages")
    if ok then
      steam_messages = mod
    end
  end

  if not protocol then
    local ok, mod = pcall(require, "mod.net.protocol")
    if ok then protocol = mod end
  end

  return steam_lobby ~= nil and steam_messages ~= nil and protocol ~= nil
end

--------------------------------------------------------------------------------
-- P2P session requests (ISteamNetworking v1)
--
-- Steam holds back packets from a user we have never sent to until we call
-- AcceptP2PSessionWithUser. It announces such a user only through the
-- P2PSessionRequest_t callback (id 1202), never through IsP2PPacketAvailable.
-- Sending to a user accepts implicitly, which is why lobby joins worked (the
-- host sends p2p_hello to every new lobby member). A direct-connect client is
-- not in the lobby, so without this callback the host never accepts it and
-- never reads its p2p_hello (TASK-025).
--
-- The callback objects are filled by a few bytes of native x64 code, not by an
-- ffi.cast Lua callback: the game calls SteamAPI_RunCallbacks too, possibly
-- from JIT-compiled code, and a Lua callback entered from a trace ends the
-- process ("bad callback"). The stub copies the callback struct into the object
-- and bumps a counter; poll_p2p_callbacks() reads the counter every update.
--
-- Log lines (all start with "P2P:"): callbacks registered, session request
-- from X, accept X -> ok, session state X ..., connect fail from X.
--------------------------------------------------------------------------------

local K_CB_P2P_SESSION_REQUEST = 1202       -- k_iSteamNetworkingCallbacks + 2
local K_CB_P2P_SESSION_CONNECT_FAIL = 1203  -- k_iSteamNetworkingCallbacks + 3
M.P2P_STATE_LOG_INTERVAL = 5                -- Seconds between session-state lines while connecting

local P2P_ERROR_NAMES = {
  [0] = "none",
  [1] = "not_running_app",
  [2] = "no_rights_to_app",
  [3] = "destination_not_logged_in",
  [4] = "timeout",
}

M._p2p_cb = nil              -- {req, fail, req_seen, fail_seen} once registered
M._p2p_cb_tried = false      -- one registration attempt per process
M._p2p_req_logged = {}       -- steam_id_str -> request count (log throttle)
M._p2p_first_hello = {}      -- steam_id_str -> true once the first p2p_hello was read
M._seat_used = {}            -- steam_id_str -> true once a seated sender's game packet came
M._rejoin_logged = {}        -- steam_id_str -> REJOIN lines so far (info for the first few)
M.REJOIN_INFO_MAX = 3        -- S441h-1: REJOIN info lines a Steam id, then debug
M.REJOIN_CALLBACK_GAP_S = 5  -- TASK-442: on_peer_rejoined at most once a pid this often
M._rejoin_cb_at = {}         -- pid -> friend_clock() of its last on_peer_rejoined
M._p2p_ack_logged = {}       -- steam_id_str -> true once a seated sender's ack was logged
M._p2p_last_state_log = 0

local ffi_ok, ffi = pcall(require, "ffi")

-- Native stubs. Win64 calling convention: rcx = this, rdx = pvParam.
-- CCallbackBase layout (MSVC x64): vtable ptr @0, uint8 flags @8, int iCallback @12.
-- vtable slots 0 and 1 are the two Run overloads (MSVC orders overloads in
-- reverse), slot 2 is GetCallbackSizeBytes. Both Run slots get the same stub,
-- so the overload order does not matter.
local STUB_RUN8 = {          -- copy 8 bytes of the param to this+16, count++ at this+32
  0x48, 0x8B, 0x02,          -- mov rax, [rdx]
  0x48, 0x89, 0x41, 0x10,    -- mov [rcx+16], rax
  0xFF, 0x41, 0x20,          -- inc dword [rcx+32]
  0xC3,                      -- ret
}
local STUB_RUN16 = {         -- copy 16 bytes of the param to this+16, count++ at this+32
  0x48, 0x8B, 0x02,          -- mov rax, [rdx]
  0x48, 0x89, 0x41, 0x10,    -- mov [rcx+16], rax
  0x48, 0x8B, 0x42, 0x08,    -- mov rax, [rdx+8]
  0x48, 0x89, 0x41, 0x18,    -- mov [rcx+24], rax
  0xFF, 0x41, 0x20,          -- inc dword [rcx+32]
  0xC3,                      -- ret
}
local STUB_SIZE8 = {0xB8, 0x08, 0x00, 0x00, 0x00, 0xC3}   -- mov eax, 8 ; ret
local STUB_SIZE16 = {0xB8, 0x10, 0x00, 0x00, 0x00, 0xC3}  -- mov eax, 16 ; ret

local CB_PAGE_SIZE = 4096
local OFF_RUN8, OFF_RUN16, OFF_SIZE8, OFF_SIZE16 = 0, 32, 64, 80
local OFF_VTBL_REQ, OFF_VTBL_FAIL = 96, 128
local OFF_OBJ_REQ, OFF_OBJ_FAIL = CB_PAGE_SIZE, CB_PAGE_SIZE + 64

local function define_p2p_ffi()
  if not ffi_ok then return false, "ffi not available" end
  if not pcall(ffi.typeof, "mp_p2p_cb_obj") then
    local ok, err = pcall(ffi.cdef, [[
      typedef struct mp_p2p_cb_obj {
        void* vtbl;
        uint8_t flags;
        int32_t icallback;
        uint64_t a;
        uint64_t b;
        uint32_t count;
      } mp_p2p_cb_obj;
      typedef struct mp_p2p_session_state {
        uint8_t active;
        uint8_t connecting;
        uint8_t error;
        uint8_t relay;
        int32_t bytes_queued;
        int32_t packets_queued;
        uint32_t remote_ip;
        uint16_t remote_port;
      } mp_p2p_session_state;
    ]])
    if not ok then return false, tostring(err) end
  end
  if not pcall(ffi.typeof, "mp_friend_game_info") then
    -- FriendGameInfo_t (isteamfriends.h): 24 bytes; app id = low 24 bits of the game id.
    local ok, err = pcall(ffi.cdef, [[
      typedef struct mp_friend_game_info {
        uint64_t game_id;
        uint32_t game_ip;
        uint16_t game_port;
        uint16_t query_port;
        uint64_t lobby;
      } mp_friend_game_info;
    ]])
    if not ok then return false, tostring(err) end
  end
  -- Prototypes: LuaJIT accepts redeclarations silently.
  local ok, err = pcall(ffi.cdef, [[
    void* VirtualAlloc(void* lpAddress, size_t dwSize, uint32_t flAllocationType, uint32_t flProtect);
    int VirtualProtect(void* lpAddress, size_t dwSize, uint32_t flNewProtect, uint32_t* lpflOldProtect);
    void* GetCurrentProcess(void);
    int FlushInstructionCache(void* hProcess, const void* lpBaseAddress, size_t dwSize);
    void SteamAPI_RegisterCallback(void* pCallback, int iCallback);
    int SteamAPI_ISteamFriends_GetFriendRelationship(intptr_t instancePtr, uint64_t steamIDFriend);
    int SteamAPI_ISteamFriends_GetFriendCount(intptr_t instancePtr, int iFriendFlags);
    uint64_t SteamAPI_ISteamFriends_GetFriendByIndex(intptr_t self, int iFriend, int iFlags);
    bool SteamAPI_ISteamFriends_SetRichPresence(intptr_t self, const char* key, const char* value);
    int SteamAPI_ISteamFriends_GetFriendPersonaState(intptr_t self, uint64_t id);
    const char* SteamAPI_ISteamFriends_GetFriendPersonaName(intptr_t self, uint64_t id);
    bool SteamAPI_ISteamFriends_GetFriendGamePlayed(intptr_t self, uint64_t id,
      mp_friend_game_info* info);
    const char* SteamAPI_ISteamFriends_GetFriendRichPresence(intptr_t self, uint64_t id,
      const char* key);
    bool SteamAPI_ISteamNetworking_GetP2PSessionState(intptr_t instancePtr, uint64_t steamIDRemote, mp_p2p_session_state* pConnectionState);
  ]])
  if not ok then return false, tostring(err) end
  return true
end

local function write_bytes(base, offset, bytes)
  for i = 1, #bytes do
    base[offset + i - 1] = bytes[i]
  end
end

-- Builds the stub page (page 1 code + vtables, then read+execute only;
-- page 2 the two callback objects, read+write). VirtualAlloc memory is never
-- freed: Steam keeps the registered pointers for the life of the process.
-- Returns {req = mp_p2p_cb_obj*, fail = mp_p2p_cb_obj*} or nil, err.
function M._build_p2p_cb_page()
  local ok, err = define_p2p_ffi()
  if not ok then return nil, err end
  local k32 = ffi.load("kernel32")
  local MEM_COMMIT_RESERVE, PAGE_READWRITE, PAGE_EXECUTE_READ = 0x3000, 0x04, 0x20

  local raw = k32.VirtualAlloc(nil, CB_PAGE_SIZE * 2, MEM_COMMIT_RESERVE, PAGE_READWRITE)
  if raw == nil then return nil, "VirtualAlloc failed" end
  local base = ffi.cast("uint8_t*", raw)

  write_bytes(base, OFF_RUN8, STUB_RUN8)
  write_bytes(base, OFF_RUN16, STUB_RUN16)
  write_bytes(base, OFF_SIZE8, STUB_SIZE8)
  write_bytes(base, OFF_SIZE16, STUB_SIZE16)

  local vreq = ffi.cast("void**", base + OFF_VTBL_REQ)
  vreq[0], vreq[1], vreq[2] = base + OFF_RUN8, base + OFF_RUN8, base + OFF_SIZE8
  local vfail = ffi.cast("void**", base + OFF_VTBL_FAIL)
  vfail[0], vfail[1], vfail[2] = base + OFF_RUN16, base + OFF_RUN16, base + OFF_SIZE16

  local old = ffi.new("uint32_t[1]")
  if k32.VirtualProtect(base, CB_PAGE_SIZE, PAGE_EXECUTE_READ, old) == 0 then
    return nil, "VirtualProtect failed"
  end
  k32.FlushInstructionCache(k32.GetCurrentProcess(), base, CB_PAGE_SIZE)

  local req = ffi.cast("mp_p2p_cb_obj*", base + OFF_OBJ_REQ)
  req.vtbl, req.flags, req.icallback, req.count = vreq, 0, K_CB_P2P_SESSION_REQUEST, 0
  local fail = ffi.cast("mp_p2p_cb_obj*", base + OFF_OBJ_FAIL)
  fail.vtbl, fail.flags, fail.icallback, fail.count = vfail, 0, K_CB_P2P_SESSION_CONNECT_FAIL, 0
  return {req = req, fail = fail}
end

local function sid_to_str(id)
  return (tostring(id):gsub("ULL", ""):gsub("LL", ""))
end

-- Steam ID string -> uint64 cdata (tonumber loses precision), or nil.
-- The shared arithmetic parser (mod/net/steam_id.lua; no loadstring, L-1).
local U64_MAX_DIGITS = 20
local sid_to_u64 = require("mod.net.steam_id").parse

-- Registers the two callbacks once per process. The objects are kept on the
-- game's Steam service table so a reloaded transport module reuses them
-- instead of registering a second pair.
local function install_p2p_callbacks()
  if M._p2p_cb then return true end
  local svc = package.loaded["platform_services_steam"]
  if type(svc) == "table" and svc._mp_p2p_cb then
    local cb = svc._mp_p2p_cb
    M._p2p_cb = {req = cb.req, fail = cb.fail,
                 req_seen = cb.req.count, fail_seen = cb.fail.count}
    log("P2P: session callbacks already registered (reused)")
    return true
  end
  if M._p2p_cb_tried then return false end
  M._p2p_cb_tried = true

  local lib = steam_messages and steam_messages.steam_lib
  if not lib then
    log_error("P2P: session callbacks NOT registered: no steam_lib")
    return false
  end
  local ok, res, err = pcall(M._build_p2p_cb_page)
  if not ok or not res then
    log_error("P2P: session callbacks NOT registered: %s", tostring(ok and err or res))
    return false
  end
  local reg_ok, reg_err = pcall(function()
    lib.SteamAPI_RegisterCallback(res.req, K_CB_P2P_SESSION_REQUEST)
    lib.SteamAPI_RegisterCallback(res.fail, K_CB_P2P_SESSION_CONNECT_FAIL)
  end)
  if not reg_ok then
    log_error("P2P: session callbacks NOT registered: %s", tostring(reg_err))
    return false
  end
  if type(svc) == "table" then svc._mp_p2p_cb = res end
  M._p2p_cb = {req = res.req, fail = res.fail, req_seen = 0, fail_seen = 0}
  log("P2P: session callbacks registered (request=%d flags=%d, connect_fail=%d flags=%d)",
    K_CB_P2P_SESSION_REQUEST, tonumber(res.req.flags), K_CB_P2P_SESSION_CONNECT_FAIL,
    tonumber(res.fail.flags))
  return true
end

-- Logs GetP2PSessionState for one Steam ID. `why` says which step asked.
local function log_session_state(sid, why)
  if not ffi_ok or not steam_messages then return end
  local lib, net = steam_messages.steam_lib, steam_messages.steam_networking
  local id = sid_to_u64(sid)
  if not lib or not net or not id then return end
  local ok, err = pcall(function()
    local st = ffi.new("mp_p2p_session_state")
    local have = lib.SteamAPI_ISteamNetworking_GetP2PSessionState(net, id, st)
    if not have then
      log("P2P: session state %s (%s): no session", short_sid(sid), why)
      return
    end
    -- No remote IP/port: log lines are shared with peers and land in
    -- committed test reports (security review L-3).
    log("P2P: session state %s (%s): active=%d connecting=%d error=%d(%s) relay=%d queued=%d/%dB",
      short_sid(sid), why, st.active, st.connecting, st.error, P2P_ERROR_NAMES[st.error] or "?",
      st.relay, st.packets_queued, st.bytes_queued)
  end)
  if not ok then
    log("P2P: session state %s (%s) failed: %s", short_sid(sid), why, tostring(err))
  end
end
M._log_session_state = log_session_state

local function is_lobby_member(sid)
  if not steam_lobby or not steam_lobby.get_lobby_members then return false end
  local ok, members = pcall(steam_lobby.get_lobby_members)
  if not ok or type(members) ~= "table" then return false end
  for _, m in ipairs(members) do
    if m.steam_id_str == sid then return true end
  end
  return false
end

--------------------------------------------------------------------------------
-- Admission (security review S-1)
--
-- The host admits lobby members and peers that already have a pid. A Steam
-- user outside the lobby (join by Steam ID) is admitted only when ALL hold:
--   * direct connect is allowed (M.allow_direct_connect, default false),
--   * a player slot is free (M.MAX_PLAYERS),
--   * the user is on M.direct_connect_allowlist or is a Steam friend.
-- Direct connect is switched on by M.set_direct_connect() or by the file
-- DIRECT_CONNECT_FILE in the game folder, read at host_game:
--   {"allow_direct_connect": true, "allowlist": ["7656119..."]}
-- (IDs as JSON strings). The test rig writes that file on the host PC.
--
-- TASK-319 (design steam-friends-invites R5, security S308-M1/M2): one
-- admission mode per host, set once at each host_game, M.admission:
--   "off"      lobby members only (no file, or the file says false)
--   "friends"  today's rule above (the file, or host_game's open hosting)
--   "invited"  ONLY the Steam IDs the host resolved from its own invites,
--              checked before lobby membership; the file and the friend
--              fallback are ignored, the lobby is private, invites end after
--              INVITE_TTL_S. A tag is never compared, only Steam IDs.
--------------------------------------------------------------------------------

M.MAX_PLAYERS = 6                          -- live seats (W33C, owner 2026-12-25); lockstep.MAX_PLAYERS is the protocol ceiling
M.DIRECT_CONNECT_FILE = "_mp_direct_connect.json"
M.DIRECT_CONNECT_MAX = 64 * 1024           -- bytes read from it at most (N318-9)
M.allow_direct_connect = false
M.direct_connect_allowlist = {}            -- steam_id_str -> true
M._p2p_refused_logged = {}                 -- steam_id_str -> refusal count (log throttle)
local K_FRIEND_RELATIONSHIP_FRIEND = 3     -- EFriendRelationship k_EFriendRelationshipFriend

-- Enables or disables join by Steam ID for users outside the lobby.
-- allowlist: array of Steam ID strings (optional; friends are always allowed).
function M.set_direct_connect(enabled, allowlist)
  M.allow_direct_connect = enabled == true
  M.direct_connect_allowlist = {}
  if type(allowlist) == "table" then
    for _, sid in ipairs(allowlist) do
      local s = tostring(sid):gsub("%s", "")
      if s:match("^%d+$") then M.direct_connect_allowlist[s] = true end
    end
  end
  local n = 0
  for _ in pairs(M.direct_connect_allowlist) do n = n + 1 end
  log("P2P: direct connect %s (allowlist %d id(s), friends allowed)",
    M.allow_direct_connect and "ON" or "OFF", n)
end

local function game_dir()
  local dir = ""
  pcall(function()
    if love.filesystem.isFused() then
      local base = love.filesystem.getSourceBaseDirectory()
      if base and base ~= "" then dir = base .. "/" end
    end
  end)
  return dir
end

-- Reads DIRECT_CONNECT_FILE if present. Missing file = direct connect OFF.
local function load_direct_connect_config()
  local path = game_dir() .. M.DIRECT_CONNECT_FILE
  local f = io.open(path, "r")
  if not f then
    M.set_direct_connect(false)
    return
  end
  -- N318-9: at most DIRECT_CONNECT_MAX bytes; a bigger file is refused.
  local text = f:read(M.DIRECT_CONNECT_MAX + 1)
  f:close()
  if type(text) == "string" and #text > M.DIRECT_CONNECT_MAX then
    log_error("P2P: %s is over %d bytes, direct connect OFF", M.DIRECT_CONNECT_FILE,
      M.DIRECT_CONNECT_MAX)
    M.set_direct_connect(false)
    return
  end
  local cfg = protocol and protocol.decode(text)
  if type(cfg) ~= "table" then
    log_error("P2P: %s could not be parsed, direct connect OFF", M.DIRECT_CONNECT_FILE)
    M.set_direct_connect(false)
    return
  end
  M.set_direct_connect(cfg.allow_direct_connect == true, cfg.allowlist)
end

local function remote_peer_count()
  local n = 0
  for pid in pairs(M.peers) do
    if pid ~= M.player_id then n = n + 1 end
  end
  return n
end

local function is_steam_friend(sid)
  if not ffi_ok or not steam_lobby or not steam_lobby.friends_api then return false end
  -- Through friends_api: nil once the game has shut Steam down (S313R-5, S319-7).
  local lib, friends = steam_lobby.friends_api()
  local id = sid_to_u64(sid)
  if not lib or not friends or not id then return false end
  local ok, rel = pcall(function()
    return lib.SteamAPI_ISteamFriends_GetFriendRelationship(friends, id)
  end)
  return ok and tonumber(rel) == K_FRIEND_RELATIONSHIP_FRIEND
end

M.ADMISSION_OFF, M.ADMISSION_FRIENDS, M.ADMISSION_INVITED = "off", "friends", "invited"
M.INVITE_TTL_S = 300                       -- R2: an invite lasts 5 minutes
M.admission = M.ADMISSION_OFF
M._invited = {}                            -- steam_id_str -> true (invited mode only)
M._invite_until = 0                        -- os.time() after which invites are void

-- Invited mode: is sid one of our live invites?
local function is_invited(sid)
  return M._invited[sid] == true and os.time() <= M._invite_until
end

--------------------------------------------------------------------------------
-- Invite tags (TASK-319, design R3; security S308-M3/M4)
--
-- tag = 32-bit FNV-1a of the ASCII text "rally:" .. steam_id_decimal, as 8
-- lowercase hex. The launcher computes the same tag. Shared test vector
-- (made-up ids below the individual-account range, not real accounts):
--   76561190000000001 -> 4281ca19
--   76561190000000002 -> 3f81c560
--   76561190123456789 -> da4b3051
-- A tag can be turned back into a Steam ID, so it is treated like one:
-- never logged, never compared for admission (only resolved Steam IDs are).
--------------------------------------------------------------------------------

M.TAG_PREFIX = "rally:"
M.FRIEND_SCAN_CAP = 2000                   -- friends looked at per tag lookup
local K_FRIEND_FLAG_IMMEDIATE = 0x04       -- EFriendFlags k_EFriendFlagImmediate
local FNV_BASIS_32 = bit.tobit(2166136261)
local FNV_PRIME_LOW = 403                  -- 16777619 = 2^24 + 403 (exact in doubles)

-- 8 lowercase hex of FNV-1a 32 over s.
local function fnv1a_hex(s)
  local h = FNV_BASIS_32
  for i = 1, #s do
    h = bit.bxor(h, s:byte(i))
    h = bit.tobit(bit.lshift(h, 24) + h * FNV_PRIME_LOW)
  end
  return bit.tohex(h, 8)
end

-- The invite tag of a decimal Steam ID (string or uint64 cdata), or nil.
function M.rally_tag(steam_id)
  if steam_id == nil then return nil end
  local s = sid_to_str(steam_id)
  if #s > U64_MAX_DIGITS or not s:match("^%d+$") then return nil end
  return fnv1a_hex(M.TAG_PREFIX .. s)
end

-- Resolves a tag against our current Steam friends (k_EFriendFlagImmediate).
-- Returns the one matching friend's Steam ID string, or nil + reason:
-- "bad tag", "no friends list", "no match", "ambiguous". Fails closed; logs
-- one line with the outcome only (never the tag or an id).
function M.resolve_friend_tag(tag)
  if type(tag) ~= "string" or not tag:match("^%x%x%x%x%x%x%x%x$") or tag:find("%u") then
    log("invite tag lookup: bad tag")
    return nil, "bad tag"
  end
  local found, n, why = nil, 0, nil
  local ok, err = pcall(function()
    local sok, sl = pcall(require, "mod.net.steam_lobby")
    local lib, friends = nil, nil
    if sok and type(sl) == "table" and sl.friends_api then lib, friends = sl.friends_api() end
    if not lib or not define_p2p_ffi() then why = "no friends list" return end
    local count = tonumber(lib.SteamAPI_ISteamFriends_GetFriendCount(friends,
      K_FRIEND_FLAG_IMMEDIATE)) or 0
    if count > M.FRIEND_SCAN_CAP then count = M.FRIEND_SCAN_CAP end
    for i = 0, count - 1 do
      local sid = sid_to_str(lib.SteamAPI_ISteamFriends_GetFriendByIndex(friends, i,
        K_FRIEND_FLAG_IMMEDIATE))
      if sid ~= "0" and M.rally_tag(sid) == tag then
        n = n + 1
        found = sid
      end
    end
  end)
  if not ok then
    log("invite tag lookup failed")
    if log_obj then log_obj.debug("invite tag lookup error: %s", tostring(err)) end
    return nil, "no friends list"
  end
  if why then
    log("invite tag lookup: %s", why)
    return nil, why
  end
  if n == 0 then
    log("invite tag lookup: no match")
    return nil, "no match"
  elseif n > 1 then
    log("invite tag lookup: ambiguous (%d friends)", n)
    return nil, "ambiguous"
  end
  log("invite tag lookup: 1 friend")
  return found
end

-- Host: may this Steam user take a free player slot (membership rules only)?
local function host_may_seat(sid)
  if remote_peer_count() >= M.MAX_PLAYERS - 1 then return false, "no free slot" end
  if M.admission == M.ADMISSION_INVITED then
    if is_invited(sid) then return true end
    if M._invited[sid] then return false, "invite expired" end
    return false, "not invited"
  end
  if is_lobby_member(sid) then return true end
  if not M.allow_direct_connect then return false, "not a lobby member, direct connect off" end
  if M.direct_connect_allowlist[sid] then return true end
  if is_steam_friend(sid) then return true end
  return false, "not a lobby member, not allowlisted, not a friend"
end

-- Host: may this Steam user hold (or keep) a player slot?
-- Returns true, or false + reason. With hello (the joiner's p2p_hello) the
-- joiner's build must also match ours (TASK-258); a mismatch returns a third
-- value, the version reason code. The version check runs only for a user the
-- membership rules admit, so a stranger never learns our build.
local function host_may_admit(sid, hello)
  if M.steam_to_pid[sid] ~= nil then return true end
  if steam_messages and steam_messages.blocked and steam_messages.blocked[sid] then
    return false, "blocked for flooding"   -- S321-3
  end
  local seat, why = host_may_seat(sid)
  if not seat then return false, why end
  if hello == nil then return true end
  local same, vwhy = version_check.check(hello, version_check.fields())
  if same then return true end
  return false, "version " .. vwhy, vwhy
end

local function log_refused(sid, what, reason)
  local n = (M._p2p_refused_logged[sid] or 0) + 1
  M._p2p_refused_logged[sid] = n
  if n <= 3 or n % 10 == 0 then
    log("P2P: %s from %s -> refused (%s) #%d", what, short_sid(sid), reason, n)
  end
end

-- TASK-321: log_refused for the first 3 per sender, then debug only (for
-- refusals a stranger can repeat every frame).
local function log_refused_capped(sid, what, reason)
  if (M._p2p_refused_logged[sid] or 0) < 3 then
    log_refused(sid, what, reason)
  elseif log_obj then
    log_obj.debug("P2P: %s from %s -> refused (%s)", what, short_sid(sid), reason)
  end
end

--------------------------------------------------------------------------------
-- ISteamApps for the hop's Onward check (TASK-297, design H0a; security R3, R10)
--
-- owns_game(key), game_installed(key) and game_install_dir(key) take a
-- campaign key of mod/coop/hop.lua's GAMES and nothing else: the app id comes
-- from that table only, never from a file or a packet. Every call fails
-- closed (false / nil): no Steam service, no ffi, a NULL ISteamApps (Steam
-- not running, an old DLL) or any error. The interface is fetched and checked
-- for NULL on every call, inside a pcall; a call through a NULL interface
-- would end the process where no pcall can catch it. One error line per
-- process when ISteamApps can't be had; nothing per call, and never a path.
--------------------------------------------------------------------------------

M.APP_DIR_BUF = 1024     -- GetAppInstallDir buffer; at most 1023 bytes are read
M._apps_failed_logged = false

local apps_cdef_ok = nil

-- The game's Steam lib and an ISteamApps pointer that is not NULL, or nil.
local function steam_apps()
  if not ffi_ok then return nil end
  if apps_cdef_ok == nil then
    apps_cdef_ok = pcall(ffi.cdef, [[
      intptr_t SteamAPI_SteamApps_v008(void);
      bool SteamAPI_ISteamApps_BIsSubscribedApp(intptr_t instancePtr, uint32_t appID);
      bool SteamAPI_ISteamApps_BIsAppInstalled(intptr_t instancePtr, uint32_t appID);
      uint32_t SteamAPI_ISteamApps_GetAppInstallDir(intptr_t instancePtr, uint32_t appID,
        char* pchFolder, uint32_t cchFolderBufferSize);
    ]])
  end
  local ps = package.loaded["platform_services_steam"]
  local lib = type(ps) == "table" and ps.inited and ps.lib or nil
  local ok, apps = false, nil
  if apps_cdef_ok and lib then
    ok, apps = pcall(function() return lib.SteamAPI_SteamApps_v008() end)
  end
  if not ok or apps == nil or apps == 0 then
    if not M._apps_failed_logged then
      M._apps_failed_logged = true
      log_error("ISteamApps unavailable; every hop game check fails closed")
    end
    return nil
  end
  return lib, apps
end

-- The Steam app id of a GAMES key, or nil.
local function hop_app_id(key)
  if type(key) ~= "string" then return nil end
  local ok, hop = pcall(require, "mod.coop.hop")
  local g = ok and type(hop) == "table" and type(hop.GAMES) == "table" and hop.GAMES[key]
  local id = type(g) == "table" and g.app or nil
  if type(id) == "number" and id >= 1 and id < 4294967296 and id == math.floor(id) then
    return id
  end
  return nil
end

-- true when this Steam account owns the game (BIsSubscribedApp).
function M.owns_game(key)
  local id = hop_app_id(key)
  if not id then return false end
  local lib, apps = steam_apps()
  if not lib then return false end
  local ok, yes = pcall(function() return lib.SteamAPI_ISteamApps_BIsSubscribedApp(apps, id) end)
  return ok and yes == true
end

-- true when Steam says the game is installed (BIsAppInstalled).
function M.game_installed(key)
  local id = hop_app_id(key)
  if not id then return false end
  local lib, apps = steam_apps()
  if not lib then return false end
  local ok, yes = pcall(function() return lib.SteamAPI_ISteamApps_BIsAppInstalled(apps, id) end)
  return ok and yes == true
end

-- The game's install folder, or nil. Only a drive-letter absolute path with
-- no ".." and no control character is returned (R3: a UNC path would send
-- the player's Windows credentials to that server, a device path can block
-- the game). Never log it: it holds the Steam library layout (R8).
function M.game_install_dir(key)
  local id = hop_app_id(key)
  if not id then return nil end
  local lib, apps = steam_apps()
  if not lib then return nil end
  local ok, dir = pcall(function()
    local buf = ffi.new("char[?]", M.APP_DIR_BUF)
    local ret = tonumber(lib.SteamAPI_ISteamApps_GetAppInstallDir(apps, id, buf, M.APP_DIR_BUF))
    if not ret or ret <= 0 then return nil end
    local len = math.min(ret, M.APP_DIR_BUF - 1)
    buf[len] = 0
    return (ffi.string(buf, len):match("^[^%z]*"))
  end)
  if not ok or type(dir) ~= "string" then return nil end
  if not dir:match("^[A-Za-z]:[\\/]") or dir:find("..", 1, true) or dir:find("%c") then
    return nil
  end
  return dir
end

--------------------------------------------------------------------------------
-- Version handshake (TASK-258)
--
-- p2p_hello and p2p_welcome carry v, b, g, a, s, c, cs, x, set and o (mod/net/version_check).
-- The host refuses a mismatched hello in host_may_admit, before it gives out
-- a pid, and answers p2p_refuse {reason, v, b, g, a, s, c, cs, x, set, o} (throttled per
-- user). A joiner the host's welcome passes follows the host's set (TASK-388).
-- The joiner takes a p2p_refuse only from its host, while connecting, and
-- stops there (state "error"). It also checks the host's welcome itself.
-- The loopback backend calls the same helpers through M.
--------------------------------------------------------------------------------

M.REFUSAL_SHOW_S = 30                     -- host: refused joiners listed this long
M.MAX_RECENT_REFUSALS = 8                 -- host: distinct joiners kept
M.version_refusal = nil                   -- joiner: {reason, mine, host}, or nil
M._recent_refusals = {}                   -- host: steam_id_str -> {steam_id, reason, v, at}
M._version_refused_n = {}                 -- host: steam_id_str -> version refusals

-- Adds our version fields to a handshake packet table and returns it.
local function with_version(packet)
  local f = version_check.fields()
  packet.v, packet.b, packet.g, packet.a, packet.s = f.v, f.b, f.g, f.a, f.s
  packet.c, packet.cs = f.c, f.cs   -- TASK-287
  packet.x = f.x                    -- TASK-291b
  packet.set = f.set                -- TASK-388 (fuse.md J1)
  packet.o = f.o                    -- TASK-509
  packet.ru = f.ru                  -- TASK-710: the ruleset, the host's wins
  packet.fps = version_check.own_fps()   -- TASK-460: the joiner follows the host's
  -- TASK-436a: our cross-game hero sets, never to a joiner we refuse (S436a L-2)
  if packet.action ~= "p2p_refuse" then packet.xs = version_check.own_sets() end
  return packet
end
M._with_version = with_version

M._xsets_logged = {}   -- pid -> true once its XHERO peer sets line was logged

-- Clears the version results of the last session (host_game / join_game).
local function reset_version_state()
  version_check.restore_session()   -- TASK-388: our own session back
  M.version_refusal = nil
  M._recent_refusals = {}
  M._version_refused_n = {}
  M._xsets_logged = {}
end

-- HS-1: the trust a direct join sets (the Steam ID we dialled counts as our
-- host). A failed join never disconnects, so every entry point (host_game,
-- join_game, join_direct) and disconnect clear it, not disconnect alone.
local function reset_join_state()
  M._direct_connect = false
  M._direct_host_steam_id = nil
  M._direct_connect_callback = nil
  M._handshake_started = 0   -- W15M-1: an old stamp timed out a pending lobby join
end

-- TASK-436a: the peer pid's xs from its hello (host) or its host's welcome
-- (joiner), checked by version_check.pick_sets, on its peer record. One info
-- line per pid a session; it names only our own ROSTER set names.
local function note_peer_sets(pid, packet)
  local peer = M.peers[pid]
  if type(peer) ~= "table" then return end
  local sets, why = version_check.pick_sets(packet.xs)
  peer.xsets = sets
  if M._xsets_logged[pid] then return end
  M._xsets_logged[pid] = true
  log("XHERO peer sets: %s (pid %d%s)", #sets > 0 and table.concat(sets, ",") or "none", pid,
    why and why ~= "none" and (", " .. why) or "")
  -- TASK-460: the joiner's line comes after follow_fps, so both read the
  -- session's fps as "ours".
  local peer_fps = version_check.valid_fps(packet.fps) and string.format("%d", packet.fps)
    or (packet.fps == nil and "none" or "bad")
  local our_fps = version_check.own_fps()
  log("TICK pid %d fps %s, ours %s", pid, peer_fps,
    our_fps and string.format("%d", our_fps) or "?")
end
M._note_peer_sets = note_peer_sets   -- loopback calls this too

-- Host: notes a version refusal of sid (reason from the joiner's side) and
-- logs it. Returns true when a p2p_refuse should go back: the first 3, then
-- every 10th, as log_refused.
local function host_note_version_refusal(sid, reason, hello)
  local n = (M._version_refused_n[sid] or 0) + 1
  M._version_refused_n[sid] = n
  local list = M._recent_refusals
  if not list[sid] then
    local count, oldest_sid, oldest_at = 0, nil, nil
    for k, e in pairs(list) do
      count = count + 1
      if not oldest_at or e.at < oldest_at then oldest_sid, oldest_at = k, e.at end
    end
    if count >= M.MAX_RECENT_REFUSALS and oldest_sid then list[oldest_sid] = nil end
  end
  local picked = version_check.pick(hello)
  list[sid] = { steam_id = sid, reason = reason, v = picked.v, at = os.time() }
  -- The refuse reply goes every 10th (the joiner may miss one); the info
  -- line only for the first 3 per sender, then debug (S321-8).
  local loud = n <= 3 or n % 10 == 0
  if n <= 3 then
    log("VERSION refused peer %s reason=%s (theirs %s, ours %s) #%d", short_sid(sid), reason,
      version_check.describe(hello), version_check.describe(version_check.fields()), n)
  elseif loud and log_obj then
    log_obj.debug("VERSION refused peer %s reason=%s #%d", short_sid(sid), reason, n)
  end
  return loud
end
M._host_note_version_refusal = host_note_version_refusal

-- Joiner: records the host's refusal (or our own mismatch with the host's
-- welcome) and returns the reason code. The reason is worked out here from
-- the host's fields; the host's own code is used only when ours says the
-- builds match, and only if it is a known code.
local function record_version_refusal(host_packet, host_reason)
  local mine = version_check.fields()
  local same, reason = version_check.check(mine, host_packet)
  if same then
    reason = (type(host_reason) == "string" and version_check.REASONS[host_reason])
      and host_reason or "bad"
  end
  M.version_refusal = {
    reason = reason,
    mine = version_check.pick(mine),
    host = version_check.pick(host_packet),
  }
  log("VERSION refused: %s (mine %s, host %s)", reason, version_check.describe(mine),
    version_check.describe(host_packet))
  return reason
end
M._record_version_refusal = record_version_refusal

-- Joiner: the last refusal, {reason, mine = {v, b, g, a, s}, host = {...}}, or
-- nil. Kept after disconnect, cleared by the next host_game / join_game. A
-- host field of the wrong shape is nil.
function M.get_version_refusal()
  return M.version_refusal
end

-- Host: joiners refused for their version in the last REFUSAL_SHOW_S seconds,
-- oldest first: {steam_id, reason, v, at}. v is nil when it had a bad shape.
function M.get_recent_refusals()
  local out, now = {}, os.time()
  for sid, e in pairs(M._recent_refusals) do
    if now - e.at > M.REFUSAL_SHOW_S then
      M._recent_refusals[sid] = nil
    else
      out[#out + 1] = { steam_id = e.steam_id, reason = e.reason, v = e.v, at = e.at }
    end
  end
  table.sort(out, function(x, y)
    if x.at ~= y.at then return x.at < y.at end
    return x.steam_id < y.steam_id
  end)
  return out
end

local function on_session_request(sid, delta)
  local n = (M._p2p_req_logged[sid] or 0) + 1
  M._p2p_req_logged[sid] = n
  local loud = n <= 3 or n % 10 == 0

  local allow, reason = false, nil
  if steam_messages and steam_messages.blocked and steam_messages.blocked[sid] then
    reason = "blocked for flooding"   -- S321-3: refused for the rest of the lobby
  elseif M.mode == "host" then
    if M.state == "connecting" or M.state == "connected" then
      allow, reason = host_may_admit(sid)
    else
      reason = "host state " .. tostring(M.state)
    end
  elseif M.mode == "client" then
    -- N318-5: the joiner takes a session from its host only (the Steam ID it
    -- dialled, the lobby owner, or the seated host).
    local owner_ok, owner = false, nil
    if steam_lobby and steam_lobby.get_lobby_owner then
      owner_ok, owner = pcall(steam_lobby.get_lobby_owner)
    end
    allow = (M._direct_connect and sid == tostring(M._direct_host_steam_id))
      or M.steam_to_pid[sid] ~= nil
      or (owner_ok and owner ~= nil and owner == sid)
    if not allow then reason = "not our host" end
  else
    reason = "not hosting or joining"
  end
  if not allow then
    log_refused_capped(sid, "session request", reason or "?")
    return
  end
  if loud then
    log("P2P: session request from %s (#%d, %d new; mode=%s state=%s) -> accepting",
      short_sid(sid), n, delta, tostring(M.mode), tostring(M.state))
  end

  local ok, res = pcall(steam_messages.accept_session, sid)
  if loud then
    if ok then
      log("P2P: accept %s -> %s", short_sid(sid), tostring(res))
    else
      log("P2P: accept %s -> error: %s", short_sid(sid), tostring(res))
    end
    log_session_state(sid, "after accept")
  end
end

-- Called every update after steam_messages.update() has pumped callbacks.
local function poll_p2p_callbacks()
  local cb = M._p2p_cb
  if not cb then return end
  local n = tonumber(cb.req.count)
  if n ~= cb.req_seen then
    local delta = n - cb.req_seen
    cb.req_seen = n
    on_session_request(sid_to_str(cb.req.a), delta)
  end
  n = tonumber(cb.fail.count)
  if n ~= cb.fail_seen then
    cb.fail_seen = n
    local sid = sid_to_str(cb.fail.a)
    local code = tonumber(cb.fail.b % 256)
    log("P2P: connect fail from %s: error=%d(%s)", short_sid(sid), code,
      P2P_ERROR_NAMES[code] or "?")
    log_session_state(sid, "connect fail")
  end
end

--------------------------------------------------------------------------------
-- Player names
--
-- Steam: persona names via steam_lobby (ISteamFriends). Loopback: "Host" /
-- "Player N" from mod.net.loopback. Lookups never error; a miss returns nil.
--------------------------------------------------------------------------------

M.NAME_RETRY_INTERVAL = 1   -- Seconds between persona retries for a new peer
M.NAME_LOOKUP_TIMEOUT = 10  -- Seconds before giving up on a peer's persona

M._local_name = nil         -- Our persona name once known (Steam only)
M._persona_cache = {}       -- steam_id_str -> persona name (kept across sessions)
M._name_announced = {}      -- pid -> steam_id_str whose name line was logged
M._name_pending = {}        -- pid -> {steam_id, since, last} awaiting persona info
M._name_fail_logged = {}    -- key -> true (one info line per failed lookup)

local function reset_names()
  M._name_announced = {}
  M._name_pending = {}
  M._name_fail_logged = {}
end

-- steam_lobby for name lookups only. Doesn't set the `steam_lobby` upvalue,
-- since update() treats that as "Steam session running".
local function names_lobby()
  if steam_lobby then return steam_lobby end
  local ok, mod = pcall(require, "mod.net.steam_lobby")
  if ok and type(mod) == "table" then return mod end
  return nil
end

local function log_name_fail_once(key, fmt, ...)
  if M._name_fail_logged[key] then return end
  M._name_fail_logged[key] = true
  log(fmt, ...)
end

local function peer_fail_key(pid, steam_id)
  return "pid:" .. tostring(pid) .. ":" .. tostring(steam_id)
end

local function lookup_persona(steam_id)
  if steam_id == nil then return nil end
  local key = tostring(steam_id)
  local cached = M._persona_cache[key]
  if cached then return cached end
  local sl = names_lobby()
  if not sl or not sl.get_persona_name then return nil end
  local ok, name = pcall(sl.get_persona_name, key)
  if ok and type(name) == "string" then
    M._persona_cache[key] = name
    return name
  end
  return nil
end

-- Our own display name, or nil if unknown.
function M.get_local_name()
  if use_loopback() then
    local ok, name = pcall(loopback.get_local_name, M)
    if ok then return name end
    return nil
  end
  if M._local_name then return M._local_name end
  local name = nil
  local sl = names_lobby()
  if sl and sl.get_my_persona_name then
    local ok, n = pcall(sl.get_my_persona_name)
    if ok and type(n) == "string" then name = n end
  end
  if name then
    M._local_name = name
    log("local name known")   -- never the name itself (TASK-305)
    return name
  end
  log_name_fail_once("local", "local name lookup failed (ISteamFriends unavailable)")
  return nil
end

-- Display name for a player ID (our own pid included), or nil if unknown.
function M.get_player_name(pid)
  pid = tonumber(pid)
  if not pid then return nil end
  if use_loopback() then
    local ok, name = pcall(loopback.get_player_name, M, pid)
    if ok then return name end
    return nil
  end
  if pid > 0 and pid == M.player_id then return M.get_local_name() end
  local peer = M.peers[pid]
  if not peer or peer.steam_id == nil then return nil end
  local name = lookup_persona(peer.steam_id)
  if name then
    peer.name = name
    return name
  end
  if not M._name_pending[pid] then
    log_name_fail_once(peer_fail_key(pid, peer.steam_id),
      "peer %d name lookup failed (steam_id=%s)", pid, short_sid(peer.steam_id))
  end
  return nil
end

-- Called when peers[pid] is (re)created by a handshake. Puts the persona name
-- in peer.name and logs one "peer N name known" line per peer (the name is
-- never logged: info lines reach the peer and committed reports). A Steam name not
-- known yet is retried from update() for NAME_LOOKUP_TIMEOUT seconds.
local function announce_peer(pid)
  local peer = M.peers[pid]
  if not peer then return end
  local sid = tostring(peer.steam_id)
  if use_loopback() then
    if M._name_announced[pid] ~= sid then
      M._name_announced[pid] = sid
      log("peer %d name known", pid)
    end
    return
  end
  local name = lookup_persona(peer.steam_id)
  if name then
    peer.name = name
    M._name_pending[pid] = nil
    if M._name_announced[pid] ~= sid then
      M._name_announced[pid] = sid
      log("peer %d name known", pid)
    end
  elseif M._name_announced[pid] ~= sid and not M._name_pending[pid] then
    local now = os.time()
    M._name_pending[pid] = {steam_id = sid, since = now, last = now}
  end
end
M._announce_peer = announce_peer  -- loopback calls this before on_peer_connected

local function poll_pending_names()
  if next(M._name_pending) == nil then return end
  local now = os.time()
  for pid, p in pairs(M._name_pending) do
    local peer = M.peers[pid]
    if not peer or tostring(peer.steam_id) ~= p.steam_id then
      M._name_pending[pid] = nil
    elseif now - p.last >= M.NAME_RETRY_INTERVAL then
      p.last = now
      if lookup_persona(peer.steam_id) then
        announce_peer(pid)
      elseif now - p.since >= M.NAME_LOOKUP_TIMEOUT then
        M._name_pending[pid] = nil
        M._name_announced[pid] = p.steam_id
        M._name_fail_logged[peer_fail_key(pid, p.steam_id)] = true
        log("peer %d name lookup failed after %ds (steam_id=%s), keeping its fallback",
          pid, M.NAME_LOOKUP_TIMEOUT, short_sid(p.steam_id))
      end
    end
  end
end

--------------------------------------------------------------------------------
-- Rich presence (TASK-319, design R3; security S308-L3)
--
-- Keys every KR1 friend can read. Values are only fixed literals, integers,
-- our build id (version_check b) and invite tags; never a name, a level name
-- or anything from a save or an add-on. `connect` is never set. Each value is
-- checked against its pattern before it goes to Steam. The keys are worked
-- out from transport state each update and written only when they change;
-- one info line per change with counts only (never a tag or an id).
--------------------------------------------------------------------------------

M.PRESENCE_KEYS = { "rally", "rally_b", "rally_open", "rally_seats", "rally_inv", "rally_lvl",
  "status" }
M.STATUS_TEXT = { host = "Rally co-op: hosting", other = "Rally co-op" }
M.LEVEL_MAX, M.DIFFICULTY_MAX = 99, 9
M._presence_level = nil      -- "<level>:<difficulty>" from set_presence_level, or nil
M._presence_sig = nil        -- the last key set written to Steam
M._presence_fail_sig = nil   -- the key set whose write failed, retried
M._presence_retry_at = 0     -- os.time() of the next retry
M.PRESENCE_RETRY_S = 1
M._presence_b = nil          -- our build id, read once
M.INV_MAX_LEN = 62           -- 7 tags of 8 hex and 6 commas
local TAG_PATTERN = "^" .. string.rep("[0-9a-f]", 8) .. "$"

local PRESENCE_VALID = {
  rally = function(v) return v == "launcher" or v == "menu" or v == "host" or v == "coop" end,
  rally_b = function(v) return #v <= 16 and v:match("^[0-9a-z]+$") ~= nil end,
  rally_open = function(v) return v == "" or v == "1" end,
  rally_seats = function(v) return v == "" or v:match("^[0-7]$") ~= nil end,
  rally_inv = function(v)
    if v == "" then return true end
    if #v > M.INV_MAX_LEN then return false end
    for part in (v .. ","):gmatch("([^,]*),") do
      if not part:match(TAG_PATTERN) then return false end
    end
    return true
  end,
  rally_lvl = function(v) return v == "" or v:match("^%d%d?:%d$") ~= nil end,
  status = function(v)
    return v == M.STATUS_TEXT.host or v == M.STATUS_TEXT.other
      or v:match("^Rally co%-op: level %d%d?$") ~= nil
  end,
}

-- True when value may be published under key (tests use this too).
function M.presence_value_ok(key, value)
  local f = PRESENCE_VALID[key]
  return f ~= nil and type(value) == "string" and f(value) == true
end

-- The level the players are in, for rally_lvl and status; nil when not in a
-- co-op level. Integers only; anything else clears it.
function M.set_presence_level(level, difficulty)
  level, difficulty = tonumber(level), tonumber(difficulty)
  if level and difficulty and level == math.floor(level) and difficulty == math.floor(difficulty)
      and level >= 1 and level <= M.LEVEL_MAX and difficulty >= 0
      and difficulty <= M.DIFFICULTY_MAX then
    M._presence_level = string.format("%d:%d", level, difficulty)
  else
    M._presence_level = nil
  end
end

-- Our build id b, read the way version_check's compute reads it (mod/version.lua,
-- else "unpinned"). Not version_check.fields(): that would hash the game's
-- content at once instead of a slice a frame (TASK-287).
local function presence_build()
  if M._presence_b then return M._presence_b end
  local b = version_check.UNPINNED
  local ok, pinned = pcall(require, "mod.version")
  if ok and type(pinned) == "table" and type(pinned.b) == "string"
      and #pinned.b == version_check.HASH_LEN and pinned.b:match("^[0-9a-f]+$") then
    b = pinned.b
  end
  M._presence_b = b
  return b
end

-- The key set for our current state: {key = value}, "" clears a key.
local function presence_wanted()
  local hosting = M.mode == "host" and (M.state == "connecting" or M.state == "connected")
  local in_coop = M.state == "connected" and remote_peer_count() > 0
  local k = { rally = "menu", rally_b = presence_build() or "", rally_open = "",
    rally_seats = "", rally_inv = "", rally_lvl = "", status = M.STATUS_TEXT.other }
  if hosting then
    local seats = M.MAX_PLAYERS - 1 - remote_peer_count()
    if seats < 0 then seats = 0 end
    k.rally = in_coop and "coop" or "host"
    k.rally_seats = tostring(seats)
    if M.admission == M.ADMISSION_FRIENDS and seats > 0 then k.rally_open = "1" end
    if seats > 0 and next(M._invited) ~= nil then   -- invited, or friends with an invite
      local tags = {}
      for sid in pairs(M._invited) do
        if is_invited(sid) and M.steam_to_pid[sid] == nil then
          tags[#tags + 1] = M.rally_tag(sid)
        end
      end
      table.sort(tags)
      k.rally_inv = table.concat(tags, ",")
    end
    if not in_coop then k.status = M.STATUS_TEXT.host end
  elseif in_coop then
    k.rally = "coop"
  end
  if in_coop and M._presence_level then
    k.rally_lvl = M._presence_level
    k.status = "Rally co-op: level " .. M._presence_level:match("^(%d+)")
  end
  return k
end

-- Writes the R3 keys if they changed. Safe to call every frame and before
-- Steam is up (then it does nothing until the keys change again).
function M.publish_presence()
  local k = presence_wanted()
  local parts = {}
  for _, key in ipairs(M.PRESENCE_KEYS) do parts[#parts + 1] = k[key] end
  local sig = table.concat(parts, "|")
  if sig == M._presence_sig then return end
  -- A failed write (Steam not up yet: update runs from boot) is retried at
  -- most once per PRESENCE_RETRY_S, and logged once per key set (FORGE-70).
  local retry = sig == M._presence_fail_sig
  if retry and os.time() < M._presence_retry_at then return end
  for _, key in ipairs(M.PRESENCE_KEYS) do
    if not M.presence_value_ok(key, k[key]) then
      if not retry then
        log_error("presence: %s refused (bad value, len %d), cleared", key, #tostring(k[key]))
      end
      k[key] = ""
    end
  end
  if k.rally == "" then
    M._presence_sig = sig
    return
  end
  local ok, err = pcall(function()
    local sok, sl = pcall(require, "mod.net.steam_lobby")
    local lib, friends = nil, nil
    if sok and type(sl) == "table" and sl.friends_api then lib, friends = sl.friends_api() end
    if not lib then error("no ISteamFriends") end
    for _, key in ipairs(M.PRESENCE_KEYS) do
      lib.SteamAPI_ISteamFriends_SetRichPresence(friends, key, k[key])
    end
  end)
  local n_inv = 0
  if k.rally_inv ~= "" then n_inv = select(2, k.rally_inv:gsub(",", "")) + 1 end
  if ok then
    M._presence_sig = sig
    M._presence_fail_sig = nil
    log("PRESENCE rally=%s b=%s open=%s seats=%s inv=%d lvl=%s", k.rally,
      k.rally_b ~= "" and "yes" or "no", k.rally_open == "1" and "1" or "0",
      k.rally_seats ~= "" and k.rally_seats or "-", n_inv,
      k.rally_lvl ~= "" and k.rally_lvl or "-")
  else
    M._presence_fail_sig = sig
    M._presence_retry_at = os.time() + M.PRESENCE_RETRY_S
    if not retry then
      log("PRESENCE not set yet (Steam friends unavailable), retrying")
      if log_obj then log_obj.debug("presence error: %s", tostring(err)) end
    end
  end
end

-- host_game opts -> M.admission and M._invited, logged once (S308-M2).
local function apply_admission(opts)
  M._invited = {}
  M._invite_until = 0
  local mode = type(opts) == "table" and opts.admission or nil
  -- The invites (at most N - 1, INVITE_TTL_S). Invited mode admits only
  -- these; friends mode keeps them for rally_inv only (the toast, R2.2-2.3).
  local n = 0
  if (mode == M.ADMISSION_INVITED or mode == M.ADMISSION_FRIENDS)
      and type(opts.invite) == "table" then
    for _, sid in ipairs(opts.invite) do
      local s = sid_to_str(sid)
      if n < M.MAX_PLAYERS - 1 and #s <= U64_MAX_DIGITS and s:match("^%d+$")
          and not M._invited[s] then
        M._invited[s] = true
        n = n + 1
      end
    end
    M._invite_until = os.time() + M.INVITE_TTL_S
  end
  if mode == M.ADMISSION_INVITED then
    M.admission = M.ADMISSION_INVITED
    M.set_direct_connect(false)   -- the file is not read in invited mode
    log("P2P: admission invited (%d)", n)
    return
  end
  if mode == M.ADMISSION_OFF then
    -- An armed admission that expired (S319-2): lobby members only, the
    -- direct-connect file is not read.
    M.admission = M.ADMISSION_OFF
    M.set_direct_connect(false)
    log("P2P: admission off (0), the armed one expired")
    return
  end
  load_direct_connect_config()
  if mode == M.ADMISSION_FRIENDS then M.allow_direct_connect = true end
  M.admission = M.allow_direct_connect and M.ADMISSION_FRIENDS or M.ADMISSION_OFF
  local n = 0
  for _ in pairs(M.direct_connect_allowlist) do n = n + 1 end
  log("P2P: admission %s (%d)", M.admission, n)
end

M.PENDING_ADMISSION_S = 10   -- set_admission is for a host_game that follows at once
M._pending_admission = nil   -- {admission, invite, until_t} for the next host_game

-- Sets the admission mode for the next host_game (the invite ticket, step 3):
-- mode "invited" (steam_ids from resolve_friend_tag, at least one) or
-- "friends" (open hosting; steam_ids optional, used for rally_inv only).
-- Returns true, or false for anything else. Only the next host_game takes it
-- (or drops it, once PENDING_ADMISSION_S has passed: then admission is off),
-- unless that host_game is given opts of its own.
function M.set_admission(mode, steam_ids)
  if mode ~= M.ADMISSION_INVITED and mode ~= M.ADMISSION_FRIENDS then return false end
  local ids = {}
  if type(steam_ids) == "table" then
    for _, sid in ipairs(steam_ids) do
      local s = sid_to_str(sid)
      if #s > U64_MAX_DIGITS or not s:match("^%d+$") then return false end
      ids[#ids + 1] = s
    end
  elseif steam_ids ~= nil then
    return false
  end
  if mode == M.ADMISSION_INVITED and #ids == 0 then return false end
  local old = M._pending_admission
  M._pending_admission = { admission = mode, invite = ids,
    until_t = os.time() + M.PENDING_ADMISSION_S }
  if old then
    log("P2P: admission %s set for the next host (%d), replaces an armed %s", mode, #ids,
      tostring(old.admission))
  else
    log("P2P: admission %s set for the next host (%d)", mode, #ids)
  end
  return true
end

-- Drops an armed set_admission that no host_game took (step 3's failure
-- path, WARDEN-187), so a later manual host gets today's rule.
function M.clear_admission()
  if not M._pending_admission then return end
  log("P2P: armed admission %s cleared", tostring(M._pending_admission.admission))
  M._pending_admission = nil
end

--------------------------------------------------------------------------------
-- Steam friends for the in-game friends tab (TASK-313 build step 5, design
-- R1; security S308-H2, H3, M3, M6)
--
-- friend_rows(now) returns at most FRIEND_ROWS_MAX rows, sorted by group
-- (FRIEND_GROUPS order) and name: {name, group, line, can_invite, can_join,
-- handle}. No row holds a Steam ID or a tag. handle is an opaque number that
-- only invite_friend_row / join_friend_row resolve, and only until the next
-- refresh. The list is read from Steam at most once per FRIEND_ROWS_MIN_S
-- (calls in between get the same rows); the tab calls it only while open and
-- clear_friend_rows when it closes. Friends' presence values are parsed
-- strictly (length first, then the R3 pattern; anything else is absent),
-- each friend under its own pcall, and are never shown: lines are fixed
-- strings and integers. Names pass is_valid_name (else "Steam friend"),
-- lose bidi and zero-width characters, and are cut to FRIEND_NAME_MAX
-- characters. Names, ids and tags are never logged or sent; the log gets
-- group counts, once each time they change.
--------------------------------------------------------------------------------

M.FRIEND_ROWS_MAX = 100
M.FRIEND_ROWS_MIN_S = 2
M.FRIEND_NAME_MAX = 32
M.FRIEND_NAME_FALLBACK = "Steam friend"
M.FRIEND_GROUPS = { "rally", "playing", "online" }
M.FRIEND_GROUP_TEXT = { rally = "In Rally", playing = "Playing Kingdom Rush",
  online = "Online" }
M.FRIEND_PRESENCE_MAX = 64            -- R3: every value is under 64 characters
-- KR games (design R1 group 2): app id -> line
M.KR_APPS = { [246420] = "Playing Kingdom Rush", [458710] = "Playing Kingdom Rush Frontiers",
  [816340] = "Playing Kingdom Rush Origins" }
-- EPersonaState -> line; 0 Offline and 7 Invisible are not listed
M.PERSONA_LINE = { [1] = "Online", [2] = "Busy", [3] = "Away", [4] = "Snooze",
  [5] = "Online", [6] = "Looking to play" }
M.FRIEND_LINE = {
  launcher = "In the launcher", menu = "In the game", host = "Hosting co-op",
  host_open = "Hosting co-op, open to friends", host_you = "Hosting co-op, waiting for you",
  host_full = "Hosting co-op, full", coop = "In co-op", other_build = "Different Rally build",
}
local KR_APP_MASK = 0x1000000          -- CGameID: app id in the low 24 bits
local GROUP_ORDER = { rally = 1, playing = 2, online = 3 }

M._friend_rows = nil      -- the last rows (copies are handed out)
M._friend_rows_at = nil   -- clock of the last Steam read
M._friend_handles = {}    -- handle -> {sid, can_invite, can_join}, this refresh only
M._friend_handle_seq = 0
M._friend_counts_sig = nil

local function friend_clock()
  local t = love and love.timer
  if type(t) == "table" and type(t.getTime) == "function" then return t.getTime() end
  return os.clock()
end

-- Friend names go through the shared filter (S313R-1, TASK-563): invisible
-- and bidi code points dropped, combining-mark runs cut, FRIEND_NAME_MAX
-- characters, nothing visible -> FRIEND_NAME_FALLBACK.
local name_filter = require("mod.net.name_filter")

local function safe_friend_name(raw)
  return name_filter.sanitize(raw, M.FRIEND_NAME_FALLBACK, M.FRIEND_NAME_MAX)
end

-- A friend's R3 key, or nil when absent, too long or of the wrong shape.
local function friend_presence(lib, friends, id, key)
  local p = lib.SteamAPI_ISteamFriends_GetFriendRichPresence(friends, id, key)
  if p == nil then return nil end
  local v = ffi.string(p)
  if v == "" or #v > M.FRIEND_PRESENCE_MAX then return nil end
  if not M.presence_value_ok(key, v) then return nil end
  return v
end

-- What we are doing now, for the buttons.
local function my_friend_state()
  local busy = M.state == "connecting" or M.state == "connected"
  local hosting = M.mode == "host" and busy
  local seats = M.MAX_PLAYERS - 1 - remote_peer_count()
  return {
    idle = not busy,
    can_add_invite = hosting and seats > 0 and M.admission ~= M.ADMISSION_OFF,
  }
end

-- One friend's row, or nil (offline, invisible or unreadable).
local function friend_row(lib, friends, id, ctx)
  local state = tonumber(lib.SteamAPI_ISteamFriends_GetFriendPersonaState(friends, id)) or 0
  if not M.PERSONA_LINE[state] then return nil end
  local row = { group = "online", line = M.PERSONA_LINE[state], can_invite = false,
    can_join = false }
  local rally = friend_presence(lib, friends, id, "rally")
  if rally then
    row.group = "rally"
    local b = friend_presence(lib, friends, id, "rally_b")
    if b == nil or b ~= ctx.my_b then
      row.line = M.FRIEND_LINE.other_build
    elseif rally == "host" then
      local open = friend_presence(lib, friends, id, "rally_open") == "1"
      local inv = friend_presence(lib, friends, id, "rally_inv")
      local seats = tonumber(friend_presence(lib, friends, id, "rally_seats") or "0") or 0
      local for_me = false
      if inv and ctx.my_tag then
        for t in inv:gmatch("[^,]+") do
          if t == ctx.my_tag then for_me = true end
        end
      end
      if seats < 1 then
        row.line = M.FRIEND_LINE.host_full
      elseif for_me then
        row.line = M.FRIEND_LINE.host_you
      elseif open then
        row.line = M.FRIEND_LINE.host_open
      else
        row.line = M.FRIEND_LINE.host
      end
      row.can_join = seats >= 1 and (open or for_me) and ctx.me.idle
    elseif rally == "coop" then
      local lvl = friend_presence(lib, friends, id, "rally_lvl")
      row.line = lvl and (M.FRIEND_LINE.coop .. ", level " .. lvl:match("^(%d+)"))
        or M.FRIEND_LINE.coop
    else
      row.line = M.FRIEND_LINE[rally] or M.FRIEND_LINE.menu
      row.can_invite = (rally == "launcher" or rally == "menu")
        and (ctx.me.idle or ctx.me.can_add_invite)
    end
  else
    local info = ffi.new("mp_friend_game_info")
    if lib.SteamAPI_ISteamFriends_GetFriendGamePlayed(friends, id, info) then
      local app = tonumber(info.game_id % KR_APP_MASK)
      if M.KR_APPS[app] then
        row.group = "playing"
        row.line = M.KR_APPS[app]
      end
    end
  end
  local p = lib.SteamAPI_ISteamFriends_GetFriendPersonaName(friends, id)
  row.name = safe_friend_name(p ~= nil and ffi.string(p) or nil)
  return row
end

-- Reads every friend (capped) from Steam into new rows and handles.
local function read_friend_rows()
  local sok, sl = pcall(require, "mod.net.steam_lobby")
  local lib, friends = nil, nil
  if sok and type(sl) == "table" and sl.friends_api then lib, friends = sl.friends_api() end
  if not lib or not define_p2p_ffi() then return {}, {} end
  local ctx = { my_b = presence_build(), my_tag = M.rally_tag(sl.my_steam_id_str),
    me = my_friend_state() }
  local found, sids = {}, {}
  local count = tonumber(lib.SteamAPI_ISteamFriends_GetFriendCount(friends,
    K_FRIEND_FLAG_IMMEDIATE)) or 0
  if count > M.FRIEND_SCAN_CAP then count = M.FRIEND_SCAN_CAP end
  for i = 0, count - 1 do
    local ok, row, sid = pcall(function()
      local id = lib.SteamAPI_ISteamFriends_GetFriendByIndex(friends, i,
        K_FRIEND_FLAG_IMMEDIATE)
      return friend_row(lib, friends, id, ctx), sid_to_str(id)
    end)
    if ok and row and sid ~= "0" then
      found[#found + 1] = row
      sids[row] = sid
    end
  end
  table.sort(found, function(x, y)
    if x.group ~= y.group then return GROUP_ORDER[x.group] < GROUP_ORDER[y.group] end
    local a, b = x.name:lower(), y.name:lower()
    if a ~= b then return a < b end
    return sids[x] < sids[y]
  end)
  local rows, handles = {}, {}
  for i = 1, math.min(#found, M.FRIEND_ROWS_MAX) do
    local r = found[i]
    M._friend_handle_seq = M._friend_handle_seq + 1
    r.handle = M._friend_handle_seq
    handles[r.handle] = { sid = sids[r], can_invite = r.can_invite, can_join = r.can_join }
    rows[i] = r
  end
  return rows, handles
end

local function copy_rows(rows)
  local out = {}
  for i, r in ipairs(rows) do
    out[i] = { name = r.name, group = r.group, line = r.line, can_invite = r.can_invite,
      can_join = r.can_join, handle = r.handle }
  end
  return out
end

-- The tab's rows (see the block comment). now: a clock in seconds (tests).
function M.friend_rows(now)
  now = now or friend_clock()
  if M._friend_rows and M._friend_rows_at then
    if now < M._friend_rows_at then   -- the clock went back: re-arm (S313R-4)
      M._friend_rows_at = now
      return copy_rows(M._friend_rows)
    end
    if now - M._friend_rows_at < M.FRIEND_ROWS_MIN_S then return copy_rows(M._friend_rows) end
  end
  local ok, rows, handles = pcall(read_friend_rows)
  if not ok then
    if log_obj then log_obj.debug("friend rows error: %s", tostring(rows)) end
    rows, handles = {}, {}
  end
  M._friend_rows, M._friend_rows_at, M._friend_handles = rows, now, handles
  local n = { rally = 0, playing = 0, online = 0 }
  for _, r in ipairs(rows) do n[r.group] = n[r.group] + 1 end
  local sig = string.format("%d/%d/%d", n.rally, n.playing, n.online)
  if sig ~= M._friend_counts_sig then
    M._friend_counts_sig = sig
    log("friend rows: rally=%d playing=%d online=%d", n.rally, n.playing, n.online)
  end
  return copy_rows(rows)
end

-- The tab closed: forget the rows and every handle.
function M.clear_friend_rows()
  M._friend_rows, M._friend_rows_at, M._friend_handles = nil, nil, {}
end

-- Invite on a row (a click only, S308-M6). Not hosting: arms invited-only
-- admission for that friend and returns true, "host" (the caller starts
-- hosting at once). Hosting with a free seat (invited or friends mode): adds
-- the friend to our invites (rally_inv) and returns true, "added". Else
-- false + reason.
function M.invite_friend_row(handle)
  local h = M._friend_handles[handle]
  if not h then return false, "stale row" end
  if not h.can_invite then return false, "not invitable" end
  local me = my_friend_state()
  if me.idle then
    if not M.set_admission(M.ADMISSION_INVITED, { h.sid }) then return false, "not set" end
    log("friend invite: armed for the next host")
    return true, "host"
  end
  if not me.can_add_invite then return false, "no free seat" end
  local n = 0
  for sid in pairs(M._invited) do   -- expired ones go, so the new TTL can't revive them
    if is_invited(sid) then n = n + 1 else M._invited[sid] = nil end
  end
  local already = is_invited(h.sid)
  if not already and n >= M.MAX_PLAYERS - 1 then return false, "invites full" end
  M._invited[h.sid] = true
  M._invite_until = os.time() + M.INVITE_TTL_S
  log("friend invite: added (%d)", already and n or n + 1)
  pcall(M.publish_presence)
  return true, "added"
end

-- Join on a row (a click only, S308-M6): a direct connect to that friend.
-- Returns join_direct's result, or false + reason.
function M.join_friend_row(handle, callback)
  local h = M._friend_handles[handle]
  if not h then return false, "stale row" end
  if not h.can_join then return false, "not joinable" end
  if not my_friend_state().idle then return false, "busy" end
  log("friend join: direct connect")
  return M.join_direct(h.sid, callback)
end

--------------------------------------------------------------------------------
-- Hosting
--------------------------------------------------------------------------------

-- opts (TASK-319, optional): {admission = "invited", invite = {steam_id, ...}}
-- with Steam IDs from resolve_friend_tag, or {admission = "friends"} (open
-- hosting). Without opts, a pending set_admission is used, else the
-- direct-connect file decides friends or off.
function M.host_game(callback, opts)
  log("transport.host_game called (backend=%s)", M._backend)
  reset_names()
  reset_version_state()
  reset_join_state()   -- HS-1: no dialled host is ours while we host
  local pending = M._pending_admission
  M._pending_admission = nil   -- used by this host_game only, whatever the backend
  -- An armed admission (set_admission) is taken, or dropped, by the first
  -- host_game after it, whoever starts it (S319-2). Expired, it means off.
  if opts == nil and pending then
    if os.time() <= pending.until_t then
      opts = pending
    else
      opts = { admission = M.ADMISSION_OFF }
    end
  end
  if use_loopback() then
    local r = loopback.host_game(M, M._loopback_port, callback)
    pcall(M.publish_presence)
    return r
  end

  if not load_dependencies() then
    log_error("Failed to load dependencies")
    if callback then callback(false, "Dependencies not available") end
    return false
  end

  M.mode = "host"
  M.is_host = true
  M.player_id = 1
  M.state = "connecting"
  M.peers = {}
  M.steam_to_pid = {}
  M.next_player_id = 2
  M._incoming_queue = {}
  M._handshake_sent_to = {}
  M._handshake_complete = {}
  apply_admission(opts)

  -- Initialize lobby system
  local ok, err = steam_lobby.init()
  if not ok then
    log_error("Lobby init failed: %s", tostring(err))
    M.state = "error"
    if callback then callback(false, err) end
    return false
  end

  -- Initialize messaging system (try v2/SDR first, fallback to v1)
  steam_messages.set_my_steam_id(steam_lobby.get_my_steam_id())
  ok, err = steam_messages.init()
  if not ok then
    log_error("Messages init failed: %s", tostring(err))
  else
    install_p2p_callbacks()
  end


  -- Create lobby (FRIENDS_ONLY for cross-region compatibility; an invite
  -- host's is PRIVATE, since its joins come through join_direct, S308-M1)
  local lobby_type = nil
  if M.admission == M.ADMISSION_INVITED then lobby_type = steam_lobby.LOBBY_TYPE_PRIVATE end
  steam_lobby.create_lobby(function(success, lobby_id_or_err)
    if success then
      log("Lobby created: %s", short_sid(lobby_id_or_err))
      M.state = "connected"  -- Host is "connected" once lobby exists
      M._handshake_started = os.time()

      -- Add ourselves as player 1
      local my_steam_id = steam_lobby.get_my_steam_id()
      M.peers[1] = {
        steam_id = my_steam_id,
        name = M.get_local_name() or "Host",
        connected = true,
      }
      M.steam_to_pid[my_steam_id] = 1

      if callback then callback(true, lobby_id_or_err) end
    else
      log_error("Lobby creation failed: %s", short_sid(lobby_id_or_err))
      M.state = "error"
      if callback then callback(false, lobby_id_or_err) end
    end
    pcall(M.publish_presence)
  end, lobby_type)

  pcall(M.publish_presence)
  return true
end

--------------------------------------------------------------------------------
-- Joining
--------------------------------------------------------------------------------

function M.join_game(lobby_id, callback)
  log("transport.join_game called: %s (backend=%s)", short_sid(lobby_id), M._backend)
  reset_names()
  reset_version_state()
  reset_join_state()   -- HS-1: a direct join tried before is no longer our host
  if use_loopback() then
    -- Loopback ignores the lobby/Steam ID and always dials 127.0.0.1:port.
    return loopback.join_game(M, M._loopback_port, callback, false)
  end

  if not load_dependencies() then
    log_error("Failed to load dependencies")
    if callback then callback(false, "Dependencies not available") end
    return false
  end

  M.mode = "client"
  M.is_host = false
  M.player_id = 0  -- Will be assigned by host
  M.state = "connecting"
  M.peers = {}
  M.steam_to_pid = {}
  M._incoming_queue = {}
  M._handshake_sent_to = {}
  M._handshake_complete = {}

  -- Initialize lobby system
  local ok, err = steam_lobby.init()
  if not ok then
    log_error("Lobby init failed: %s", tostring(err))
    M.state = "error"
    if callback then callback(false, err) end
    return false
  end

  -- Initialize messaging system (try v2/SDR first, fallback to v1)
  steam_messages.set_my_steam_id(steam_lobby.get_my_steam_id())
  ok, err = steam_messages.init()
  if not ok then
    log_error("Messages init failed: %s", tostring(err))
  else
    install_p2p_callbacks()
  end


  -- Join lobby
  steam_lobby.join_lobby(lobby_id, function(success, err_msg)
    if success then
      log("Joined lobby!")
      M._handshake_started = os.time()

      -- Start handshake with host
      M.start_handshake()

      if callback then callback(true) end
    else
      log_error("Join failed: %s", tostring(err_msg))
      M.state = "error"
      if callback then callback(false, err_msg) end
    end
  end)

  return true
end

--------------------------------------------------------------------------------
-- Direct Connect (bypass lobby, connect via Steam ID)
--------------------------------------------------------------------------------

function M.join_direct(host_steam_id, callback)
  log("transport.join_direct called: %s (backend=%s)", short_sid(host_steam_id), M._backend)
  reset_names()
  reset_version_state()
  reset_join_state()   -- HS-1
  if use_loopback() then
    -- Loopback ignores the Steam ID; callback fires at p2p_welcome as below.
    return loopback.join_game(M, M._loopback_port, callback, true)
  end

  if not load_dependencies() then
    log_error("Failed to load dependencies")
    if callback then callback(false, "Dependencies not available") end
    return false
  end

  M.mode = "client"
  M.is_host = false
  M.player_id = 0  -- Will be assigned by host
  M.state = "connecting"
  M.peers = {}
  M.steam_to_pid = {}
  M._incoming_queue = {}
  M._handshake_sent_to = {}
  M._handshake_complete = {}
  -- HS-1 mirror: a lobby joined before (its handshake failed) is left, so
  -- its owner no longer counts as our host.
  steam_lobby.leave_lobby()
  M._direct_connect = true
  M._direct_host_steam_id = host_steam_id

  -- Initialize lobby system (needed for our own Steam ID, but we won't join a lobby)
  local ok, err = steam_lobby.init()
  if not ok then
    log_error("Lobby init failed: %s", tostring(err))
    M.state = "error"
    if callback then callback(false, err) end
    return false
  end

  -- Initialize messaging system (try v2/SDR first, fallback to v1)
  steam_messages.set_my_steam_id(steam_lobby.get_my_steam_id())
  ok, err = steam_messages.init()
  if not ok then
    log_error("Messages init failed: %s", tostring(err))
    M.state = "error"
    if callback then callback(false, err) end
    return false
  end
  install_p2p_callbacks()

  -- Pre-accept the P2P session with the host
  steam_messages.accept_session(host_steam_id)

  -- Send p2p_hello directly to host's Steam ID (no lobby needed)
  log("Direct connect: sending p2p_hello to %s", short_sid(host_steam_id))
  local my_id = steam_lobby.get_my_steam_id()
  local hello = protocol.encode(with_version({
    action = "p2p_hello",
    steam_id = my_id,
    is_host = false,
    player_id = 0,
  }))
  steam_messages.send_to_user(host_steam_id, hello)
  M._handshake_sent_to[host_steam_id] = true
  M._handshake_started = os.time()
  M._last_handshake = os.time()

  -- Callback will be invoked when we receive p2p_welcome from host
  M._direct_connect_callback = callback

  log("Direct connect initiated to %s", short_sid(host_steam_id))
  return true
end

--------------------------------------------------------------------------------
-- Handshake Protocol
--
-- Once in lobby, peers exchange handshake messages over P2P to:
-- 1. Establish P2P sessions (implicit via sending)
-- 2. Assign player IDs (host assigns)
-- 3. Confirm bidirectional connectivity
--------------------------------------------------------------------------------

function M.start_handshake()
  if not steam_lobby or not steam_messages then return end

  local members = steam_lobby.get_lobby_members()
  local my_id = steam_lobby.get_my_steam_id()

  log("Starting handshake with %d lobby members", #members)
  -- N318-5: a joiner says hello to the lobby owner (its host) only.
  local owner = nil
  if not M.is_host and steam_lobby.get_lobby_owner then
    local ok, o = pcall(steam_lobby.get_lobby_owner)
    if ok then owner = o end
  end

  for _, member in ipairs(members) do
    if member.steam_id_str ~= my_id and (M.is_host or member.steam_id_str == owner) then
      -- Send hello to each peer
      local hello = protocol.encode(with_version({
        action = "p2p_hello",
        steam_id = my_id,
        is_host = M.is_host,
        player_id = M.player_id,
      }))
      steam_messages.send_to_user(member.steam_id_str, hello)
      log("Sent p2p_hello to %s", short_sid(member.steam_id_str))
    end
  end

  M._last_handshake = os.time()
end

-- Client: is sender the host we joined (the Steam ID we dialled, or the
-- lobby owner)? Security M-1.
local function from_our_host(sender)
  local owner = nil
  if steam_lobby and steam_lobby.get_lobby_owner then
    local ok, o = pcall(steam_lobby.get_lobby_owner)
    if ok then owner = o end
  end
  return (M._direct_connect and sender == tostring(M._direct_host_steam_id))
    or (owner ~= nil and sender == owner)
end

-- Client: our build doesn't match the host's. Stop joining (state "error"
-- ends the hello retries) and tell the callbacks, as a handshake timeout does.
local function client_version_refused(host_packet, host_reason)
  local reason = record_version_refusal(host_packet, host_reason)
  M.state = "error"
  local why = "version mismatch: " .. reason
  if M._direct_connect and M._direct_connect_callback then
    local cb = M._direct_connect_callback
    M._direct_connect_callback = nil
    cb(false, why)
  end
  if M.on_connection_failed then
    M.on_connection_failed(why)
  end
end

-- TASK-441h/442: the host's REJOIN line for seated `pid` back as `sender`
-- (one info line a rejoin for the first REJOIN_INFO_MAX of a Steam id, the
-- rest debug; out of a level the tick reads "-"). Returns rejoined, loud.
-- Shared with loopback's opt-in seat claim (W26B-06).
function M._note_rejoin(sender, pid, packet)
  local mh = package.loaded["mod.main_hook"]
  local in_level = type(mh) == "table" and mh.in_game == true
  local store = in_level and type(mh.store) == "table" and mh.store or nil
  local tick = store and type(store.tick) == "number" and store.tick or nil
  -- S441h-1: a peer can alternate a game packet and a hello, so
  -- info for the first REJOIN_INFO_MAX a Steam id, the rest debug.
  local n = (M._rejoin_logged[sender] or 0) + 1
  M._rejoin_logged[sender] = n
  local out = log
  if n > M.REJOIN_INFO_MAX then
    out = function(...) if log_obj then log_obj.debug(...) end end
  end
  out("REJOIN P%d known peer back at tick %s (in_level=%s)", pid,
    tick and string.format("%d", tick) or "-", tostring(in_level))
  -- TASK-460 (review note 3): a loud rejoin logs the new process's
  -- XHERO and TICK lines again.
  local loud = n <= M.REJOIN_INFO_MAX
  if loud then M._xsets_logged[pid] = nil end
  note_peer_sets(pid, packet)   -- r2: the new process's xs (TASK-436a)
  return true, loud
end

-- TASK-442 (a, b, d): on_peer_rejoined after a rejoin's welcome. The peer
-- decides how often a rejoin runs, so at most once a pid every
-- REJOIN_CALLBACK_GAP_S of wall time (a clock that went back counts as a gap
-- passed). loud: the REJOIN line was at info. Shared with loopback (W26B-06).
function M._fire_rejoined(pid, sender, loud)
  if not M.on_peer_rejoined then return end
  local now = friend_clock()
  local at = M._rejoin_cb_at[pid]
  if at == nil or now - at >= M.REJOIN_CALLBACK_GAP_S or now < at then
    M._rejoin_cb_at[pid] = now
    M.on_peer_rejoined(pid, sender, loud)
  elseif log_obj then
    log_obj.debug("REJOIN P%d callback skipped (within %d s)", pid,
      M.REJOIN_CALLBACK_GAP_S)
  end
end

local function handle_handshake_message(msg)
  local packet = msg.packet or protocol.decode(msg.data)   -- decoded in M.update (TASK-321)
  if not packet then return end

  local sender = msg.steam_id

  if packet.action == "p2p_hello" then
    -- One info line per sender; repeats (handshake retries every second,
    -- or a flood) at debug. is_host is logged as a boolean only (M-2).
    if not M._p2p_first_hello[sender] then
      M._p2p_first_hello[sender] = true
      log("P2P: first p2p_hello read from %s (is_host=%s)", short_sid(sender),
        tostring(packet.is_host == true))
    elseif log_obj then
      log_obj.debug("Received p2p_hello from %s", short_sid(sender))
    end

    if M.is_host then
      -- Check if this sender already has a player ID (retry/duplicate hello)
      local existing_pid = M.steam_to_pid[sender]
      local pid
      local rejoined, rejoin_loud = false, false   -- TASK-442

      if existing_pid then
        -- TASK-442 (c): a seated id passes host_may_admit at once, so every
        -- hello it sends is checked here (each carries the fields; a
        -- same-build retry passes). A mismatch keeps the seat but gets no
        -- welcome and no rejoin callback.
        local same, vwhy = version_check.check(packet, version_check.fields())
        if not same then
          if host_note_version_refusal(sender, vwhy, packet) then
            steam_messages.send_to_user(sender, protocol.encode(with_version({
              action = "p2p_refuse",
              reason = vwhy,
            })))
          end
          return
        end
        -- Already assigned - just re-send welcome with same ID
        pid = existing_pid
        if log_obj then
          log_obj.debug("Peer %s already has pid=%d, re-sending welcome", short_sid(sender), pid)
        end
        -- TASK-441h: a seated peer that sent game packets and now says hello
        -- without its pid is a new process or session (a rejoin), not a
        -- handshake retry. One info line a rejoin; on_peer_connected still
        -- does not run. Out of a level the tick reads "-".
        if M._seat_used[sender] and packet.player_id ~= pid then
          M._seat_used[sender] = nil
          rejoined, rejoin_loud = M._note_rejoin(sender, pid, packet)
        end
      else
        -- New peer: same admission rule as the session request, which also
        -- caps pids at MAX_PLAYERS (steam_messages accepts any sender whose
        -- packet it reads, so this is the second gate).
        local admit, why, vwhy = host_may_admit(sender, packet)
        if not admit then
          if not vwhy then
            log_refused_capped(sender, "p2p_hello", why or "?")   -- S321-8
          elseif host_note_version_refusal(sender, vwhy, packet) then
            steam_messages.send_to_user(sender, protocol.encode(with_version({
              action = "p2p_refuse",
              reason = vwhy,
            })))
          end
          return
        end
        log("VERSION ok peer %s %s", short_sid(sender), version_check.describe(packet))
        version_check.note_host_ruleset()   -- TASK-710: [RULESET] session line
        pid = M.next_player_id
        M.next_player_id = M.next_player_id + 1

        M.peers[pid] = {
          steam_id = sender,
          name = "Player " .. pid,
          connected = true,
        }
        M.steam_to_pid[sender] = pid
        log("Assigned new pid=%d to peer %s", pid, short_sid(sender))
        note_peer_sets(pid, packet)   -- TASK-436a
        announce_peer(pid)
      end

      -- Send welcome with assigned ID (always, even for retries)
      local welcome = protocol.encode(with_version({
        action = "p2p_welcome",
        steam_id = steam_lobby.get_my_steam_id(),
        your_player_id = pid,
        host_player_id = 1,
      }))
      steam_messages.send_to_user(sender, welcome)
      if not existing_pid then
        log("Sent p2p_welcome to %s (pid=%d)", short_sid(sender), pid)
      elseif log_obj then
        log_obj.debug("Re-sent p2p_welcome to %s (pid=%d)", short_sid(sender), pid)
      end

      M._handshake_complete[sender] = true

      -- Notify callback (only for NEW connections), after the welcome
      -- (TASK-321c): what it sends (hero_select, session_state) goes out on
      -- the same reliable channel behind the welcome, so the joiner has its
      -- host seated when they arrive. Sent before it, they reached a joiner
      -- with no pid for the host and were dropped undecoded.
      if not existing_pid and M.on_peer_connected then
        M.on_peer_connected(pid, sender)
      end

      -- TASK-442 (a, b, d): a rejoin, after its welcome for the same reason
      -- (rate-limited in M._fire_rejoined).
      if rejoined then M._fire_rejoined(pid, sender, rejoin_loud) end

    elseif not from_our_host(sender) then
      -- N318-5: a joiner acks its host only
      log_refused_capped(sender, "p2p_hello", "not our host")
    else
      -- Client received hello from host, send ack
      local ack = protocol.encode({
        action = "p2p_ack",
        steam_id = steam_lobby.get_my_steam_id(),
      })
      steam_messages.send_to_user(sender, ack)
    end

  elseif packet.action == "p2p_welcome" then
    -- Client received welcome from host. Security M-1: the host never takes
    -- a welcome; a client takes it only from its host (the Steam ID it
    -- dialled, or the lobby owner) and only with a pid 2..MAX_PLAYERS. The
    -- host is recorded under the sender's Steam ID from the session, not
    -- the steam_id field of the packet.
    -- (refusals: 3 info lines a sender, then debug; L-8)
    if M.is_host then
      log_refused_capped(sender, "p2p_welcome", "we are the host")
      return
    end
    -- HS-2: a repeat from our seated host (it answers each hello retry, or a
    -- flood) changes nothing: one debug line, no peer record, no callbacks.
    if M.state == "connected" and M.steam_to_pid[sender] == 1 then
      if log_obj then
        log_obj.debug("P2P: repeat p2p_welcome from %s ignored", short_sid(sender))
      end
      return
    end
    -- HS-1: a welcome seats a host only while we are joining (peers[1] is
    -- set with "connected", so no second Steam ID is seated beside it).
    if M.state ~= "connecting" then
      log_refused_capped(sender, "p2p_welcome", "not joining")
      return
    end
    if not from_our_host(sender) then
      log_refused_capped(sender, "p2p_welcome", "not our host")
      return
    end
    local my_pid = packet.your_player_id
    if type(my_pid) ~= "number" or my_pid ~= math.floor(my_pid)
        or my_pid < 2 or my_pid > M.MAX_PLAYERS then
      log_refused_capped(sender, "p2p_welcome", "bad player id")
      return
    end
    -- TASK-258: the host's build must match ours too (a host without the
    -- check, or a forged welcome, never makes us connected).
    local same, vwhy = version_check.check(version_check.fields(), packet)
    if not same then
      client_version_refused(packet, vwhy)
      return
    end
    log("Received p2p_welcome: my_pid=%d", my_pid)
    log("VERSION ok host %s", version_check.describe(packet))
    -- TASK-388 (C1): the first welcome of a session only (S388-1); a
    -- re-sent welcome never re-shapes the session mid-level. Keyed on the
    -- session (S388-3): a failed welcome moves state to "error", so state
    -- can't tell; only reset_version_state and disconnect clear this.
    if version_check._own_session == nil then version_check.follow_host(packet) end

    M.player_id = my_pid
    M.state = "connected"

    -- Track host as peer
    local host_steam_id = sender
    M.peers[1] = {
      steam_id = host_steam_id,
      name = "Host",
      connected = true,
    }
    M.steam_to_pid[host_steam_id] = 1
    note_peer_sets(1, packet)   -- TASK-436a
    announce_peer(1)

    M._handshake_complete[host_steam_id] = true

    -- Fire direct connect callback if applicable
    if M._direct_connect and M._direct_connect_callback then
      local cb = M._direct_connect_callback
      M._direct_connect_callback = nil
      cb(true)
    end

    -- Notify callback
    if M.on_peer_connected then
      M.on_peer_connected(1, host_steam_id)
    end

  elseif packet.action == "p2p_refuse" then
    -- TASK-258: the host refused our build. Only from our host, only while
    -- we are still joining.
    if M.is_host then
      log_refused_capped(sender, "p2p_refuse", "we are the host")
    elseif M.state ~= "connecting" then
      log_refused_capped(sender, "p2p_refuse", "not joining")
    elseif not from_our_host(sender) then
      log_refused_capped(sender, "p2p_refuse", "not our host")
    else
      client_version_refused(packet, packet.reason)
    end

  elseif packet.action == "p2p_ack" then
    -- S321-2: only a seated sender's ack counts; info once per sender.
    -- An unseated ack is debug only: an honest joiner can ack our hello
    -- before its own hello is read (WARDEN-189 round 2).
    if M.steam_to_pid[sender] == nil then
      if log_obj then
        log_obj.debug("P2P: p2p_ack from %s -> ignored (sender has no pid)", short_sid(sender))
      end
      return
    end
    if not M._p2p_ack_logged[sender] then
      M._p2p_ack_logged[sender] = true
      log("Received p2p_ack from %s", short_sid(sender))
    elseif log_obj then
      log_obj.debug("Received p2p_ack from %s", short_sid(sender))
    end
    M._handshake_complete[sender] = true
  end
end

--------------------------------------------------------------------------------
-- Send/Receive
--------------------------------------------------------------------------------

function M.send(data)
  if use_loopback() then return loopback.send(M, data) end
  if not steam_messages then return false end
  if M.state ~= "connected" then return false end

  -- Send to all connected peers
  local sent = false
  for pid, peer in pairs(M.peers) do
    if pid ~= M.player_id and peer.connected then
      if steam_messages.send_to_user(peer.steam_id, data) then
        sent = true
      end
    end
  end

  return sent
end

-- The test loss rate, from the autotest runner's live config (--mp-drop-pct):
-- a whole number 0..DROP_PCT_MAX, else 0. Normal play has no runner.
local function drop_pct()
  local r = package.loaded["mod.autotest.runner"]
  local v = type(r) == "table" and type(r.cfg) == "table" and r.cfg.drop_pct or nil
  if type(v) ~= "number" or v ~= math.floor(v) or v < 0 then return 0 end
  return math.min(v, M.DROP_PCT_MAX)
end

-- Its own generator, never math.random (the game's RNG must not move).
local function drop_roll(pct)
  if pct <= 0 then return false end
  M._drop_state = (M._drop_state * M.DROP_MULTIPLIER) % M.DROP_MODULUS
  return M._drop_state % 100 < pct
end

-- One unreliable packet to every connected peer (channel UNRELIABLE_CHANNEL).
-- Too big: refused, never cut. A test drop counts as sent: the loss is the
-- wire's. Returns true when it went (or was dropped on purpose).
function M.send_unreliable(data)
  local u = M._unreliable
  if type(data) ~= "string" or #data > M.UNRELIABLE_MAX_BYTES then
    u.too_big = u.too_big + 1
    return false
  end
  if drop_roll(drop_pct()) then
    u.dropped = u.dropped + 1
    return true
  end
  local sent = false
  if use_loopback() then
    sent = loopback.send_unreliable(M, data)
  elseif steam_messages and M.state == "connected" then
    for pid, peer in pairs(M.peers) do
      if pid ~= M.player_id and peer.connected and steam_messages.send_to_user(peer.steam_id,
          data, steam_messages.SEND_UNRELIABLE, M.UNRELIABLE_CHANNEL) then
        sent = true
      end
    end
  end
  if sent then u.sent = u.sent + 1 else u.failed = u.failed + 1 end
  return sent
end

-- Counts for the [SNAP] lines: sent, dropped (test loss), too_big, failed.
function M.get_unreliable_stats()
  local u = M._unreliable
  return {sent = u.sent, dropped = u.dropped, too_big = u.too_big, failed = u.failed}
end

function M.send_to(player_id, data)
  if use_loopback() then return loopback.send_to(M, player_id, data) end
  if not steam_messages then return false end

  local peer = M.peers[player_id]
  if not peer then return false end

  return steam_messages.send_to_user(peer.steam_id, data)
end

function M.broadcast(data, exclude_pid)
  if use_loopback() then return loopback.broadcast(M, data, exclude_pid) end
  if not steam_messages then return false end

  for pid, peer in pairs(M.peers) do
    if pid ~= M.player_id and pid ~= exclude_pid and peer.connected then
      steam_messages.send_to_user(peer.steam_id, data)
    end
  end

  return true
end

-- TASK-321 (audit N318-1): the receive budget's transport half.
M.HANDSHAKE_DECODE_MAX = 2048   -- a pid-less sender's packet decoded only this small
M.recv_undecoded = 0            -- pid-less non-handshake packets dropped here (none queued)
M._recv_drops_seen = 0
M._recv_capped_seen = 0
-- The level the info line was last given for. Weak, so it never keeps a
-- finished level's store alive (WARDEN-189).
M._recv_drop_level = setmetatable({}, {__mode = "v"})

-- For steam_messages: a sender whose packets are read in full and spend the
-- seated budget. Seated, or (joiner) our host before its welcome. Whether a
-- sid is our host is asked once per sid per frame (S321-5: from_our_host
-- calls GetLobbyOwner); recv_host_memo is reset in M.update.
local recv_host_memo = {}
local function known_sender(sid)
  if M.steam_to_pid[sid] ~= nil then return true end
  if M.is_host then return false end
  local v = recv_host_memo[sid]
  if v == nil then
    v = from_our_host(sid) == true
    recv_host_memo[sid] = v
  end
  return v
end

local function is_handshake(packet)
  return type(packet) == "table" and (packet.action == "p2p_hello"
    or packet.action == "p2p_welcome" or packet.action == "p2p_ack"
    or packet.action == "p2p_refuse")
end

-- A pid-less sender gets handshake parsing only: a small channel-0 packet
-- that names a p2p_ action. Anything else is never decoded.
local function may_decode_pidless(msg)
  return msg.channel ~= M.UNRELIABLE_CHANNEL and type(msg.data) == "string"
    and #msg.data <= M.HANDSHAKE_DECODE_MAX and msg.data:find("p2p_", 1, true) ~= nil
end

-- The level's store (main_hook.store), or false outside a level.
local function level_key()
  local mh = package.loaded["mod.main_hook"]
  return type(mh) == "table" and mh.store or false
end

-- One info line per level when a drop counter (oversize, stranger,
-- undecoded) moves, the rest at debug. A frame stopped at a budget only
-- delays packets, so it is debug only (WARDEN-189). Counted totals only,
-- never a Steam ID.
-- S321-9: stranger repeats a level past this count to the drop total (an
-- honest join causes one or two).
M.STRANGER_REPEATS_INFO = 10
-- weak like _recv_drop_level: never keeps an old level's store alive
M._repeats_level = setmetatable({set = false, base = 0}, {__mode = "v"})
M._repeats_counted = 0

local function note_receive_drops()
  if not log_obj then return end
  local sm = steam_messages
  local capped = sm.recv_capped or 0
  local repeats = sm.recv_stranger_repeat or 0
  if capped + repeats ~= M._recv_capped_seen then
    -- delays, and a stranger's second packet in a frame (an honest join
    -- can send one): debug only (WARDEN-189)
    M._recv_capped_seen = capped + repeats
    log_obj.debug("P2P receive budget: capped_frames=%d stranger_repeats=%d", capped, repeats)
  end
  local key = level_key()
  local rl = M._repeats_level
  if not (rl.set and rl.key == key) then
    rl.set, rl.key, rl.base = true, key, repeats
  end
  local level_repeats = repeats - rl.base
  -- the total so far, taken once this level is past the count: it only
  -- grows, so a new level alone never moves the drop total
  if level_repeats > M.STRANGER_REPEATS_INFO then M._repeats_counted = repeats end
  local oversize = sm.recv_oversize or 0
  local strangers = sm.recv_stranger_dropped or 0
  local blocked = sm.recv_blocked or 0
  local drops = oversize + strangers + M.recv_undecoded + blocked + M._repeats_counted
  if drops == M._recv_drops_seen then return end
  M._recv_drops_seen = drops
  local last = M._recv_drop_level
  local out = (last.set and last.key == key) and log_obj.debug or log_obj.info
  last.set, last.key = true, key
  -- TASK-321c: the last oversize packet's size and names (steam_messages)
  local last_big = type(sm.recv_oversize_last) == "string" and sm.recv_oversize_last or "-"
  out("P2P receive budget: oversize=%d strangers=%d undecoded=%d blocked=%d"
    .. " stranger_repeats=%d last_oversize=%s (totals; info once a level)", oversize,
    strangers, M.recv_undecoded, blocked, level_repeats, last_big)
end

-- S321-3: one info line per sender blocked for flooding (steam_messages
-- closed its session). Counts only, a short sid as every refusal line.
local function note_flooders()
  if not steam_messages or not steam_messages.take_flooders then return end
  for _, sid in ipairs(steam_messages.take_flooders()) do
    log("P2P: %s sent over %d packets in 1 s without a seat -> session closed,"
      .. " refused until disconnect", short_sid(sid), steam_messages.STRANGER_FLOOD_PER_S)
  end
end

function M.receive_all()
  if use_loopback() then return loopback.receive_all(M) end
  local messages = M._incoming_queue
  M._incoming_queue = {}

  -- Convert to expected format
  local result = {}
  for _, msg in ipairs(messages) do
    local pid = M.steam_to_pid[msg.steam_id]
    local packet = nil
    if pid then
      packet = msg.packet   -- decoded once, in M.update (TASK-321)
    else
      -- No pid = not admitted by the handshake. Never hand it to lockstep
      -- as pid 0 (security review S-1).
      log_refused_capped(tostring(msg.steam_id), "packet", "sender has no pid")
    end
    -- Only a JSON object can be a packet; anything else would throw here
    -- and lose the rest of this frame's packets.
    if type(packet) == "table" then
      packet.from_pid = pid
      -- set here like from_pid: lockstep takes only snapshot parts from it
      packet.from_channel = msg.channel == M.UNRELIABLE_CHANNEL and M.UNRELIABLE_CHANNEL or 0
      table.insert(result, {
        player_id = pid,
        data = msg.data,
        packet = packet,
      })
    end
  end

  return result
end

--------------------------------------------------------------------------------
-- Update Loop
--------------------------------------------------------------------------------

-- Calls without a love.timer.step that still force one run: above the honest
-- skips of a pass (5 for transport.update, 3 for lockstep.update).
local FRAME_GATE_MAX_SKIPS = 16

-- Count love.timer.step calls on love.timer: love.run calls it once a pass by
-- table lookup (tools/game_src/main.lua:616). Wrapped once per love.timer,
-- however often this file loads. Returns the timer, or nil without a step.
local function step_counted_timer()
  local lv = rawget(_G, "love")
  local timer = type(lv) == "table" and lv.timer
  if type(timer) ~= "table" then return nil end
  if timer._mp_original_step == nil then
    local step = timer.step
    if type(step) ~= "function" then return nil end
    timer._mp_original_step = step
    timer._mp_step_count = 0
    timer.step = function(...)
      timer._mp_step_count = timer._mp_step_count + 1
      return step(...)
    end
  end
  return timer
end

-- TASK-202: a gate for once-a-frame work. transport.update is called up to 6
-- times a frame and lockstep.update 4 times (lobby.update from love.update
-- and from present, main_hook's love.update, the present hook). The gate
-- returns true on the first call after each love.timer.step, which love.run
-- makes once a pass before love.update (tools/game_src/main.lua:616-628), so
-- that call comes before the frame's ticks and packets are handled before
-- the next tick, as when present drained them. Minimized, present stops but
-- the step and love.update go on. After FRAME_GATE_MAX_SKIPS calls with no
-- step, one call runs anyway (S202-1). Without love.timer.step (stub tests)
-- every call runs.
function M.new_frame_gate()
  local last_count, skipped = nil, 0
  return function()
    local timer = step_counted_timer()
    if not timer then return true end
    local count = timer._mp_step_count
    if count ~= last_count or skipped >= FRAME_GATE_MAX_SKIPS then
      last_count, skipped = count, 0
      return true
    end
    skipped = skipped + 1
    return false
  end
end

local update_gate = M.new_frame_gate()

function M.update()
  -- Once a frame: each run pumps SteamAPI_RunCallbacks (TASK-202).
  if not update_gate() then return end
  -- A slice of the game content hash (TASK-287), off the handshake's frame.
  local vok, verr = pcall(version_check.step)
  if not vok and not M._c_step_failed then
    M._c_step_failed = true
    log("VERSION c step failed (the join check falls back to hashing at the handshake)")
    if log_obj then log_obj.debug("VERSION c step error: %s", tostring(verr)) end
  end
  pcall(version_check.fps_step)   -- TASK-460 (S460-1): our own fps back between levels
  -- TASK-319: R3 keys follow our state (writes only on a change).
  local pok, perr = pcall(M.publish_presence)
  if not pok and log_obj then log_obj.debug("presence step error: %s", tostring(perr)) end
  if use_loopback() then return loopback.update(M) end
  if not steam_lobby or not steam_messages then return end

  -- Update lobby (polls for async results)
  steam_lobby.update()

  -- Update messages (pumps Steam callbacks, receives pending messages)
  recv_host_memo = {}
  steam_messages.update(known_sender)
  note_flooders()

  -- Accept P2P session requests captured during the callback pump. A packet
  -- from an unaccepted peer only becomes readable on a later update.
  poll_p2p_callbacks()

  -- Get new messages
  local new_msgs = steam_messages.get_queued_messages()

  for _, msg in ipairs(new_msgs) do
    -- The pid is read per message: a welcome earlier in this batch seats
    -- the host for the packets after it.
    local pid = M.steam_to_pid[msg.steam_id]
    local packet = nil
    if pid or may_decode_pidless(msg) then
      packet = protocol.decode(msg.data)
    end
    msg.packet = packet

    -- Handle handshake messages internally (channel 0 only: the unreliable
    -- channel carries snapshot parts, never a handshake)
    if is_handshake(packet) then
      if msg.channel == M.UNRELIABLE_CHANNEL then
        log_refused_capped(tostring(msg.steam_id), "packet", "handshake on the unreliable channel")
      else
        handle_handshake_message(msg)
      end
    elseif pid then
      M._seat_used[msg.steam_id] = true   -- TASK-441h: its next pid-less hello is a rejoin
      -- Queue for game processing, decoded once (receive_all takes msg.packet)
      table.insert(M._incoming_queue, msg)
    else
      -- No pid = not admitted by the handshake (security review S-1). The
      -- first 3 per sender at info, the rest counted (N318-1).
      M.recv_undecoded = M.recv_undecoded + 1
      log_refused_capped(tostring(msg.steam_id), "packet", "sender has no pid")
    end
  end
  note_receive_drops()

  -- Retry handshake periodically while connecting
  if M.state == "connecting" then
    local in_lobby = steam_lobby.is_in_lobby()
    local is_direct = M._direct_connect

    if (in_lobby or is_direct) and os.time() - M._last_handshake >= M.HANDSHAKE_INTERVAL then
      if is_direct then
        -- Direct connect: retry p2p_hello to host Steam ID
        local my_id = steam_lobby.get_my_steam_id()
        local hello = protocol.encode(with_version({
          action = "p2p_hello",
          steam_id = my_id,
          is_host = false,
          player_id = 0,
        }))
        steam_messages.send_to_user(M._direct_host_steam_id, hello)
        log("Direct connect: retry p2p_hello to %s", short_sid(M._direct_host_steam_id))
        M._last_handshake = os.time()
      else
        M.start_handshake()
      end
    end

    -- While connecting, log the Steam session state of everyone we sent a
    -- hello to, so a stuck join shows whether Steam reports an error.
    if os.time() - M._p2p_last_state_log >= M.P2P_STATE_LOG_INTERVAL then
      M._p2p_last_state_log = os.time()
      for sid in pairs(M._handshake_sent_to) do
        log_session_state(sid, "connecting")
      end
    end

    -- Check for timeout.
    -- Guard on `_handshake_started > 0`: it stays 0 until the async lobby
    -- create/join callback fires, and without this guard the very first update
    -- computes `os.time() - 0` (a huge number) > 30 and fires a bogus timeout
    -- the same instant connecting begins — dropping the client into "error"
    -- state, which disables handshake retries and new-member detection below.
    if M._handshake_started > 0
        and os.time() - M._handshake_started > M.HANDSHAKE_TIMEOUT then
      log_error("Handshake timeout")
      for sid in pairs(M._handshake_sent_to) do
        log_session_state(sid, "handshake timeout")
      end
      if not M._p2p_cb then
        log("P2P: handshake timeout with no session callbacks registered")
      end
      M.state = "error"
      if is_direct and M._direct_connect_callback then
        local cb = M._direct_connect_callback
        M._direct_connect_callback = nil
        cb(false, "Handshake timeout")
      end
      if M.on_connection_failed then
        M.on_connection_failed("Handshake timeout")
      end
    end
  end

  -- Check for new lobby members and send handshake (both host and client)
  if M.state == "connected" or M.state == "connecting" then
    local members = steam_lobby.get_lobby_members()
    local my_id = steam_lobby.get_my_steam_id()

    for _, member in ipairs(members) do
      -- An invite host never opens a session to an uninvited lobby member
      -- (S308-M1); its hello would be refused in host_may_admit anyway.
      local skip = M.is_host and M.admission == M.ADMISSION_INVITED
        and member.steam_id_str ~= my_id and not is_invited(member.steam_id_str)
      if skip and not M._handshake_sent_to[member.steam_id_str] then
        M._handshake_sent_to[member.steam_id_str] = true
        log_refused(member.steam_id_str, "lobby member", "not invited")
      end
      -- N318-5: a joiner opens a session to its host only, never to another
      -- member (asked again each pass: the owner can be read late).
      if not M.is_host and member.steam_id_str ~= my_id
          and not M._handshake_sent_to[member.steam_id_str]
          and not from_our_host(member.steam_id_str) then
        skip = true
      end
      if not skip and member.steam_id_str ~= my_id
          and not M._handshake_sent_to[member.steam_id_str] then
        -- New member - send them a handshake immediately!
        -- This implicitly accepts their P2P session
        log("New lobby member detected: %s - sending handshake",
          short_sid(member.steam_id_str))
        M._handshake_sent_to[member.steam_id_str] = true

        local hello = protocol.encode(with_version({
          action = "p2p_hello",
          steam_id = my_id,
          is_host = M.is_host,
          player_id = M.player_id,
        }))
        steam_messages.send_to_user(member.steam_id_str, hello)
      end
    end
  end

  poll_pending_names()
end

--------------------------------------------------------------------------------
-- Disconnect
--------------------------------------------------------------------------------

function M.disconnect(reason)
  reset_names()
  version_check.restore_session()   -- TASK-388: leaving the host's session
  M.admission = M.ADMISSION_OFF
  M._invited = {}
  M._invite_until = 0
  M._presence_level = nil
  M.clear_admission()   -- an armed one never outlives a session (SENTINEL-106)
  if use_loopback() then
    local r = loopback.disconnect(M, reason)
    pcall(M.publish_presence)
    return r
  end
  reason = reason or "user disconnect"
  log("Disconnecting: %s", reason)

  -- Leave lobby
  if steam_lobby then
    steam_lobby.leave_lobby()
  end

  -- Close P2P sessions
  if steam_messages then
    for pid, peer in pairs(M.peers) do
      if pid ~= M.player_id then
        steam_messages.close_session(peer.steam_id)
      end
    end
  end

  M.mode = nil
  M.state = "disconnected"
  M.player_id = 0
  M.is_host = false
  M.peers = {}
  M.steam_to_pid = {}
  M._incoming_queue = {}
  M._handshake_complete = {}
  M._handshake_sent_to = {}
  reset_join_state()
  M._p2p_req_logged = {}
  M._p2p_first_hello = {}
  M._seat_used = {}
  M._rejoin_logged = {}
  M._rejoin_cb_at = {}
  M._p2p_ack_logged = {}
  M._p2p_refused_logged = {}
  M._version_refused_n = {}
  if steam_messages and steam_messages.reset_blocked then
    steam_messages.reset_blocked()   -- S321-3: blocks last one session
  end
  pcall(M.publish_presence)
end

--------------------------------------------------------------------------------
-- Status
--------------------------------------------------------------------------------

function M.is_connected()
  return M.state == "connected"
end

function M.get_state()
  return M.state
end

function M.get_player_id()
  return M.player_id
end

function M.get_player_count()
  local count = 0
  for _ in pairs(M.peers) do
    count = count + 1
  end
  return count
end

function M.get_connected_players()
  local list = {}
  for pid, _ in pairs(M.peers) do
    table.insert(list, pid)
  end
  table.sort(list)
  return list
end

-- TASK-436a: the cross-game hero sets peer pid loaded (a copy, our ROSTER
-- set names only), or nil when pid is no connected peer of ours.
function M.get_peer_sets(pid)
  local peer = pid ~= M.player_id and M.peers[pid] or nil
  if type(peer) ~= "table" or peer.connected ~= true then return nil end
  local out = {}
  for i, n in ipairs(peer.xsets or {}) do out[i] = n end
  return out
end

-- TASK-436a, for the hero room pages' Select (mod/ui/hero_pages.lua):
-- true when every connected peer loaded set_name, false (and the first pid
-- that didn't) when one did not, nil when there is no connected peer.
function M.peers_have_set(set_name)
  local any = false
  for _, pid in ipairs(M.get_connected_players()) do
    local sets = M.get_peer_sets(pid)
    if sets then
      any = true
      local has = false
      for _, n in ipairs(sets) do
        if n == set_name then has = true end
      end
      if not has then return false, pid end
    end
  end
  if any then return true end
  return nil
end

function M.get_lobby_id()
  if use_loopback() then return loopback.get_lobby_id() end
  if steam_lobby then
    return steam_lobby.get_lobby_id()
  end
  return nil
end

-- Steam lobby data (TASK-429c, steam_lobby.DATA_KEYS). Loopback and a direct
-- join have no lobby data: false / nil.
function M.set_lobby_data(key, value)
  if use_loopback() or not steam_lobby or not steam_lobby.set_lobby_data then return false end
  return steam_lobby.set_lobby_data(key, value)
end

function M.get_lobby_data(key)
  if use_loopback() or not steam_lobby or not steam_lobby.get_lobby_data then return nil end
  return steam_lobby.get_lobby_data(key)
end

function M.get_my_steam_id()
  if use_loopback() then return nil end  -- no Steam identity on loopback
  if steam_lobby then
    return steam_lobby.get_my_steam_id()
  end
  return nil
end

function M.get_backend_name()
  if use_loopback() then return M.BACKEND_LOOPBACK end
  return "steam"  -- Always steam with new lobby system
end

function M.get_stats()
  if use_loopback() then return loopback.get_stats(M) end
  local stats = {
    mode = M.mode,
    state = M.state,
    player_id = M.player_id,
    is_host = M.is_host,
    peer_count = M.get_player_count(),
    lobby_id = M.get_lobby_id(),
  }

  if steam_messages then
    local msg_stats = steam_messages.get_stats()
    stats.bytes_sent = msg_stats.bytes_sent
    stats.bytes_received = msg_stats.bytes_received
    stats.packets_sent = msg_stats.packets_sent
    stats.packets_received = msg_stats.packets_received
  end

  return stats
end

--------------------------------------------------------------------------------
-- Legacy compatibility (for old code that calls transport.init)
--------------------------------------------------------------------------------

function M.init(mode, config)
  config = config or {}

  if mode == "host" then
    return M.host_game(config.callback)
  elseif mode == "client" then
    local lobby_id = config.lobby_id or config.host_steam_id
    return M.join_game(lobby_id, config.callback)
  end

  return false, "Invalid mode"
end

return M
