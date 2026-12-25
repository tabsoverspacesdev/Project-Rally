-- net/steam_lobby.lua — Steam Lobby management via FFI
--
-- Uses ISteamMatchmaking to create/join lobbies for peer discovery.
-- Uses ISteamUtils to poll for async call results (no C++ callbacks needed).
--
-- Usage:
--   local lobby = require("mod.net.steam_lobby")
--   lobby.create_lobby(function(ok, lobby_id) ... end)
--   lobby.join_lobby(lobby_id, function(ok) ... end)

local M = {}

local ffi = require("ffi")

--------------------------------------------------------------------------------
-- Configuration
--------------------------------------------------------------------------------

M.LOBBY_TYPE_PRIVATE = 0
M.LOBBY_TYPE_FRIENDS_ONLY = 1
M.LOBBY_TYPE_PUBLIC = 2
M.LOBBY_TYPE_INVISIBLE = 3

-- transport.MAX_PLAYERS (N318-5): only the seated players sit in the lobby,
-- so nobody without a seat gets a session through it.
M.MAX_LOBBY_MEMBERS = 6

-- Callback IDs for GetAPICallResult
M.CALLBACK_LobbyCreated = 513
M.CALLBACK_LobbyEnter = 504

--------------------------------------------------------------------------------
-- State
--------------------------------------------------------------------------------

M.state = "idle"  -- "idle", "creating", "joining", "in_lobby", "error"
M.lobby_id = nil
M.lobby_id_str = nil
M.my_steam_id = nil
M.my_steam_id_str = nil
M.members = {}  -- {steam_id_str = true, ...}
M.member_list = {}  -- ordered list of steam IDs

-- FFI handles
M.steam_lib = nil
M.steam_matchmaking = nil
M.steam_utils = nil

-- Pending async calls
M._pending_call = nil  -- {handle = SteamAPICall_t, type = "create"|"join", callback = fn}

-- Callbacks
M.on_lobby_created = nil
M.on_lobby_joined = nil
M.on_member_joined = nil
M.on_member_left = nil
M.on_lobby_error = nil

--------------------------------------------------------------------------------
-- Logging
--------------------------------------------------------------------------------

-- Written through mod.logger, so an autotest role gets its own file
-- (_mp_lockstep_log_<role>.txt); without a role, the shared default file.
local log_obj = nil
pcall(function() log_obj = require("mod.logger").get("STEAM_LOBBY") end)

local function log(fmt, ...)
  if log_obj then log_obj.info(fmt, ...) end
end

local function log_error(fmt, ...)
  if log_obj then log_obj.error(fmt, ...) end
end

-- A Steam ID for an info or error line: its last 4 digits (TASK-188 S188-8).
local short_sid = require("mod.util").short_sid

--------------------------------------------------------------------------------
-- FFI Definitions
--------------------------------------------------------------------------------

local function define_steam_ffi()
  if M._ffi_defined then return true end

  local ok, err = pcall(function()
    ffi.cdef[[
      // Basic types
      typedef uint8_t uint8;
      typedef uint64_t uint64;
      typedef uint32_t uint32;
      typedef int32_t int32;
      typedef int32 HSteamPipe;
      typedef int32 HSteamUser;
      typedef uint64 CSteamID;
      typedef uint64 SteamAPICall_t;

      // Lobby types
      typedef int32 ELobbyType;

      // Callback result structures
      typedef struct {
        int32 m_eResult;
        uint64 m_ulSteamIDLobby;
      } LobbyCreated_t;

      // LobbyEnter_t - NOTE: bool needs 3 bytes padding for alignment
      typedef struct {
        uint64 m_ulSteamIDLobby;
        uint32 m_rgfChatPermissions;
        uint8 m_bLocked;
        uint8 _pad1;
        uint8 _pad2;
        uint8 _pad3;
        uint32 m_EChatRoomEnterResponse;
      } LobbyEnter_t;

      // Steam API core
      intptr_t SteamClient();
      HSteamPipe SteamAPI_GetHSteamPipe();
      HSteamUser SteamAPI_GetHSteamUser();
      void SteamAPI_RunCallbacks();

      // Get interfaces
      intptr_t SteamAPI_ISteamClient_GetISteamUser(intptr_t instancePtr, HSteamUser hSteamUser, HSteamPipe hSteamPipe, const char* pchVersion);
      intptr_t SteamAPI_ISteamClient_GetISteamMatchmaking(intptr_t instancePtr, HSteamUser hSteamUser, HSteamPipe hSteamPipe, const char* pchVersion);
      intptr_t SteamAPI_ISteamClient_GetISteamUtils(intptr_t instancePtr, HSteamPipe hSteamPipe, const char* pchVersion);
      intptr_t SteamAPI_ISteamClient_GetISteamFriends(intptr_t instancePtr, HSteamUser hSteamUser, HSteamPipe hSteamPipe, const char* pchVersion);

      // ISteamUser
      uint64 SteamAPI_ISteamUser_GetSteamID(intptr_t instancePtr);

      // ISteamMatchmaking - Lobby functions
      SteamAPICall_t SteamAPI_ISteamMatchmaking_CreateLobby(intptr_t instancePtr, int32 eLobbyType, int32 cMaxMembers);
      SteamAPICall_t SteamAPI_ISteamMatchmaking_JoinLobby(intptr_t instancePtr, uint64 steamIDLobby);
      void SteamAPI_ISteamMatchmaking_LeaveLobby(intptr_t instancePtr, uint64 steamIDLobby);
      int32 SteamAPI_ISteamMatchmaking_GetNumLobbyMembers(intptr_t instancePtr, uint64 steamIDLobby);
      uint64 SteamAPI_ISteamMatchmaking_GetLobbyMemberByIndex(intptr_t instancePtr, uint64 steamIDLobby, int32 iMember);
      uint64 SteamAPI_ISteamMatchmaking_GetLobbyOwner(intptr_t instancePtr, uint64 steamIDLobby);
      bool SteamAPI_ISteamMatchmaking_SetLobbyData(intptr_t instancePtr, uint64 steamIDLobby, const char* pchKey, const char* pchValue);
      const char* SteamAPI_ISteamMatchmaking_GetLobbyData(intptr_t instancePtr, uint64 steamIDLobby, const char* pchKey);
      bool SteamAPI_ISteamMatchmaking_InviteUserToLobby(intptr_t instancePtr, uint64 steamIDLobby, uint64 steamIDInvitee);

      // ISteamUtils - For polling async call results
      bool SteamAPI_ISteamUtils_IsAPICallCompleted(intptr_t instancePtr, SteamAPICall_t hSteamAPICall, bool* pbFailed);
      bool SteamAPI_ISteamUtils_GetAPICallResult(intptr_t instancePtr, SteamAPICall_t hSteamAPICall, void* pCallback, int32 cubCallback, int32 iCallbackExpected, bool* pbFailed);
      uint32 SteamAPI_ISteamUtils_GetAppID(intptr_t instancePtr);

      // ISteamFriends - For names and Rich Presence
      const char* SteamAPI_ISteamFriends_GetFriendPersonaName(intptr_t instancePtr, uint64 steamIDFriend);
      const char* SteamAPI_ISteamFriends_GetPersonaName(intptr_t instancePtr);
      bool SteamAPI_ISteamFriends_RequestUserInformation(intptr_t instancePtr, uint64 steamIDUser, bool bRequireNameOnly);
      bool SteamAPI_ISteamFriends_SetRichPresence(intptr_t instancePtr, const char* pchKey, const char* pchValue);
      void SteamAPI_ISteamFriends_ClearRichPresence(intptr_t instancePtr);
    ]]
  end)

  if not ok then
    log("FFI cdef warning (may be duplicate): %s", tostring(err))
  end

  M._ffi_defined = true
  return true
end

--------------------------------------------------------------------------------
-- Steam Initialization
--------------------------------------------------------------------------------

local function init_steam()
  if M.steam_lib then return true end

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
  M._steam_client = client

  -- Get our Steam ID
  local steam_user = nil
  local versions = {"SteamUser021", "SteamUser020", "SteamUser019"}
  for _, ver in ipairs(versions) do
    steam_user = lib.SteamAPI_ISteamClient_GetISteamUser(client, user, pipe, ver)
    if steam_user ~= nil and steam_user ~= 0 then break end
  end

  if steam_user == nil or steam_user == 0 then
    return false, "Could not get ISteamUser interface"
  end

  local my_id = lib.SteamAPI_ISteamUser_GetSteamID(steam_user)
  M.my_steam_id = my_id
  M.my_steam_id_str = tostring(my_id):gsub("ULL", ""):gsub("LL", "")
  log("My Steam ID: %s", short_sid(M.my_steam_id_str))

  -- Get ISteamMatchmaking interface
  local mm_versions = {"SteamMatchMaking009", "SteamMatchMaking008", "SteamMatchMaking007"}
  for _, ver in ipairs(mm_versions) do
    M.steam_matchmaking = lib.SteamAPI_ISteamClient_GetISteamMatchmaking(client, user, pipe, ver)
    if M.steam_matchmaking ~= nil and M.steam_matchmaking ~= 0 then
      log("Got ISteamMatchmaking interface: %s", ver)
      break
    end
  end

  if M.steam_matchmaking == nil or M.steam_matchmaking == 0 then
    return false, "Could not get ISteamMatchmaking interface"
  end

  -- Get ISteamUtils interface
  local utils_versions = {"SteamUtils010", "SteamUtils009", "SteamUtils008"}
  for _, ver in ipairs(utils_versions) do
    M.steam_utils = lib.SteamAPI_ISteamClient_GetISteamUtils(client, pipe, ver)
    if M.steam_utils ~= nil and M.steam_utils ~= 0 then
      log("Got ISteamUtils interface: %s", ver)
      break
    end
  end

  if M.steam_utils == nil or M.steam_utils == 0 then
    return false, "Could not get ISteamUtils interface"
  end

  -- Log the App ID - this is CRITICAL for lobby visibility
  -- Lobbies are scoped by App ID - if two games have different App IDs, they can't see each other's lobbies
  pcall(function()
    local app_id = lib.SteamAPI_ISteamUtils_GetAppID(M.steam_utils)
    log("Steam App ID: %d", tonumber(app_id) or -1)
  end)

  -- Get ISteamFriends interface
  local friend_versions = {"SteamFriends017", "SteamFriends016", "SteamFriends015"}
  for _, ver in ipairs(friend_versions) do
    M.steam_friends = lib.SteamAPI_ISteamClient_GetISteamFriends(client, user, pipe, ver)
    if M.steam_friends ~= nil and M.steam_friends ~= 0 then
      log("Got ISteamFriends interface: %s", ver)
      break
    end
  end

  log("Steam lobby system initialized")
  return true
end

--------------------------------------------------------------------------------
-- Async Call Polling
--------------------------------------------------------------------------------

local function poll_pending_call()
  if not M._pending_call then return end
  if not M.steam_lib or not M.steam_utils then return end

  local lib = M.steam_lib
  local utils = M.steam_utils
  local call = M._pending_call

  local failed = ffi.new("bool[1]")
  local completed = lib.SteamAPI_ISteamUtils_IsAPICallCompleted(utils, call.handle, failed)

  if not completed then return end  -- Still waiting

  log("Async call completed (type=%s, failed=%s)", call.type, tostring(failed[0]))

  if call.type == "create" then
    -- Get LobbyCreated_t result
    local result = ffi.new("LobbyCreated_t")
    local get_failed = ffi.new("bool[1]")
    local got = lib.SteamAPI_ISteamUtils_GetAPICallResult(
      utils, call.handle, result, ffi.sizeof(result), M.CALLBACK_LobbyCreated, get_failed
    )

    if got and not get_failed[0] and result.m_eResult == 1 then  -- 1 = k_EResultOK
      M.lobby_id = result.m_ulSteamIDLobby
      M.lobby_id_str = tostring(M.lobby_id):gsub("ULL", ""):gsub("LL", "")
      M.state = "in_lobby"
      log("Lobby created! ID: %s", short_sid(M.lobby_id_str))

      -- Set lobby data
      pcall(function()
        lib.SteamAPI_ISteamMatchmaking_SetLobbyData(M.steam_matchmaking, M.lobby_id, "game", "coop-mod-v1")
        -- TASK-258: our build identity, readable before the P2P connection.
        local fields = require("mod.net.version_check").fields()
        for _, key in ipairs({ "v", "b", "g", "a" }) do
          lib.SteamAPI_ISteamMatchmaking_SetLobbyData(M.steam_matchmaking, M.lobby_id, key,
            fields[key])
        end
      end)

      -- TASK-319: no `connect` rich presence key (Steam's Join Game never
      -- worked for us, and it showed friends the full lobby id). The R3
      -- keys are set by transport.publish_presence.

      if call.callback then call.callback(true, M.lobby_id_str) end
      if M.on_lobby_created then M.on_lobby_created(M.lobby_id_str) end
    else
      M.state = "error"
      log_error("CreateLobby failed: result=%d", tonumber(result.m_eResult) or -1)
      if call.callback then call.callback(false, "CreateLobby failed") end
      if M.on_lobby_error then M.on_lobby_error("CreateLobby failed") end
    end

  elseif call.type == "join" then
    -- Get LobbyEnter_t result
    local result = ffi.new("LobbyEnter_t")
    local get_failed = ffi.new("bool[1]")
    local got = lib.SteamAPI_ISteamUtils_GetAPICallResult(
      utils, call.handle, result, ffi.sizeof(result), M.CALLBACK_LobbyEnter, get_failed
    )

    -- Debug: log the struct fields (the lobby id shortened; TASK-309 S309-2
    -- removed the raw byte and uint32 dumps, which held the full id)
    log("JoinLobby result: got=%s, get_failed=%s, sizeof=%d",
      tostring(got), tostring(get_failed[0]), ffi.sizeof(result))
    log("  m_ulSteamIDLobby=%s", short_sid(result.m_ulSteamIDLobby))
    log("  m_rgfChatPermissions=%d", tonumber(result.m_rgfChatPermissions) or -1)
    log("  m_bLocked=%d", tonumber(result.m_bLocked) or -1)
    log("  m_EChatRoomEnterResponse=%d", tonumber(result.m_EChatRoomEnterResponse) or -1)

    local entered = got and not get_failed[0] and result.m_EChatRoomEnterResponse == 1
    if entered and call.abandoned then
      -- HS-1: left (or replaced by a direct join) before Steam finished the
      -- join. Leave it again; its owner never becomes our host.
      log("Abandoned lobby join finished; leaving it")
      pcall(function()
        lib.SteamAPI_ISteamMatchmaking_LeaveLobby(M.steam_matchmaking, result.m_ulSteamIDLobby)
      end)
    elseif call.abandoned then
      log("Abandoned lobby join finished without entering")
    elseif entered then  -- m_EChatRoomEnterResponse 1 = success
      M.lobby_id = result.m_ulSteamIDLobby
      M.lobby_id_str = tostring(M.lobby_id):gsub("ULL", ""):gsub("LL", "")
      M.state = "in_lobby"
      log("Joined lobby! ID: %s", short_sid(M.lobby_id_str))

      if call.callback then call.callback(true) end
      if M.on_lobby_joined then M.on_lobby_joined(M.lobby_id_str) end
    else
      M.state = "error"
      log_error("JoinLobby failed: response=%d", tonumber(result.m_EChatRoomEnterResponse) or -1)
      if call.callback then call.callback(false, "JoinLobby failed") end
      if M.on_lobby_error then M.on_lobby_error("JoinLobby failed") end
    end
  end

  M._pending_call = nil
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
  M.state = "idle"
  return true
end

-- Check command line args for +connect_lobby (from Steam "Join Game")
function M.get_connect_lobby_from_args()
  local args = arg  -- Love2D exposes command line args in global 'arg'
  if not args then return nil end

  for i, v in ipairs(args) do
    if v == "+connect_lobby" and args[i + 1] then
      local lobby_id = args[i + 1]
      log("Found +connect_lobby in args: %s", short_sid(lobby_id))
      return lobby_id
    end
    -- Also check for combined format "+connect_lobby XXXXX"
    local lobby_id = v:match("^%+connect_lobby%s+(%d+)$")
    if lobby_id then
      log("Found +connect_lobby in args: %s", short_sid(lobby_id))
      return lobby_id
    end
  end

  return nil
end

-- Auto-join lobby from command line (called on game start)
function M.check_auto_join(callback)
  local lobby_id = M.get_connect_lobby_from_args()
  if lobby_id then
    log("Auto-joining lobby from command line: %s", short_sid(lobby_id))
    return M.join_lobby(lobby_id, callback)
  end
  return false
end

function M.create_lobby(callback, lobby_type, max_members)
  if not M.steam_lib then
    local ok, err = M.init()
    if not ok then
      if callback then callback(false, err) end
      return false
    end
  end

  -- Leave any existing lobby first
  if M.lobby_id then
    log("Leaving existing lobby before creating new one")
    M.leave_lobby()
  end

  -- Use FRIENDS_ONLY lobby (type=1) — PUBLIC (type=2) fails cross-region
  lobby_type = lobby_type or M.LOBBY_TYPE_FRIENDS_ONLY
  max_members = max_members or M.MAX_LOBBY_MEMBERS

  -- Log app ID for diagnostics (lobbies are scoped by app ID)
  pcall(function()
    local app_id = M.steam_lib.SteamAPI_ISteamUtils_GetAppID(M.steam_utils)
    log("Creating lobby for App ID: %d", tonumber(app_id) or -1)
  end)

  log("Creating lobby (type=%d, max=%d)...", lobby_type, max_members)
  M.state = "creating"

  local handle = M.steam_lib.SteamAPI_ISteamMatchmaking_CreateLobby(
    M.steam_matchmaking, lobby_type, max_members
  )

  if handle == 0 then
    M.state = "error"
    if callback then callback(false, "CreateLobby returned 0") end
    return false
  end

  M._pending_call = {
    handle = handle,
    type = "create",
    callback = callback,
    started = os.time(),
  }

  return true
end

-- Steam ID string -> uint64 without losing precision: the shared arithmetic
-- parser (TASK-051; no loadstring).
local parse_uint64 = require("mod.net.steam_id").parse_text

function M.join_lobby(lobby_id_str, callback)
  if not M.steam_lib then
    local ok, err = M.init()
    if not ok then
      if callback then callback(false, err) end
      return false
    end
  end

  -- Leave any existing lobby first
  if M.lobby_id then
    log("Leaving existing lobby before joining new one")
    M.leave_lobby()
  end

  -- Convert string to uint64 (using proper 64-bit parsing)
  local lobby_id = parse_uint64(lobby_id_str)
  if not lobby_id or lobby_id == 0 then
    log_error("Invalid lobby ID: %s", short_sid(lobby_id_str))
    if callback then callback(false, "Invalid lobby ID") end
    return false
  end

  log("Parsed lobby ID: %s -> %s", short_sid(lobby_id_str), short_sid(lobby_id))

  -- Log additional diagnostic info
  log("My Steam ID for comparison: %s", short_sid(M.my_steam_id_str or "unknown"))

  -- Get and log current app ID (lobbies are scoped by app ID!)
  pcall(function()
    local app_id = M.steam_lib.SteamAPI_ISteamUtils_GetAppID(M.steam_utils)
    log("Current App ID: %d (lobbies only visible within same app)", tonumber(app_id) or -1)
  end)

  log("Joining lobby %s...", short_sid(lobby_id_str))
  M.state = "joining"

  local handle = M.steam_lib.SteamAPI_ISteamMatchmaking_JoinLobby(M.steam_matchmaking, lobby_id)
  log("JoinLobby call returned handle: %s", tostring(handle))

  if handle == 0 then
    M.state = "error"
    if callback then callback(false, "JoinLobby returned 0") end
    return false
  end

  M._pending_call = {
    handle = handle,
    type = "join",
    callback = callback,
    started = os.time(),
  }

  return true
end

function M.leave_lobby()
  -- HS-1: a join still in flight is abandoned with the lobby: no callback,
  -- and poll_pending_call leaves the lobby when Steam finishes the join.
  local call = M._pending_call
  if call and call.type == "join" then
    call.abandoned = true
    call.callback = nil
  end
  if not M.steam_lib or not M.lobby_id then return end

  log("Leaving lobby %s", short_sid(M.lobby_id_str or "?"))
  pcall(function()
    M.steam_lib.SteamAPI_ISteamMatchmaking_LeaveLobby(M.steam_matchmaking, M.lobby_id)
  end)

  M.lobby_id = nil
  M.lobby_id_str = nil
  M.state = "idle"
  M.members = {}
  M.member_list = {}
end

-- Persona names go through the shared filter (TASK-563, S531-1): refused
-- unless valid UTF-8 with no control characters (S258S-1), then invisible
-- and bidi code points stripped; nothing visible left is refused too.
local name_filter = require("mod.net.name_filter")
M.is_valid_name = name_filter.is_valid_name

-- The game's Steam service is still up (S319-7 class, TASK-326): after
-- steam:shutdown sets inited = false, a call through the cached pointers ends
-- the process.
local function steam_up()
  local svc = package.loaded["platform_services_steam"]
  return type(svc) == "table" and svc.inited == true
end

function M.get_lobby_members()
  if not M.steam_lib or not M.steam_matchmaking or not M.lobby_id or not steam_up() then
    return {}
  end

  local lib = M.steam_lib
  local mm = M.steam_matchmaking
  local members = {}

  local count = lib.SteamAPI_ISteamMatchmaking_GetNumLobbyMembers(mm, M.lobby_id)
  for i = 0, count - 1 do
    local member_id = lib.SteamAPI_ISteamMatchmaking_GetLobbyMemberByIndex(mm, M.lobby_id, i)
    local member_id_str = tostring(member_id):gsub("ULL", ""):gsub("LL", "")

    local name = "Player"
    if M.steam_friends then
      local name_ptr = lib.SteamAPI_ISteamFriends_GetFriendPersonaName(M.steam_friends, member_id)
      if name_ptr ~= nil then
        local raw = ffi.string(name_ptr)
        name = name_filter.sanitize(raw, name)
      end
    end

    table.insert(members, {
      steam_id = member_id,
      steam_id_str = member_id_str,
      name = name,
      is_me = (member_id_str == M.my_steam_id_str),
    })
  end

  M.member_list = members
  return members
end

function M.get_lobby_owner()
  if not M.steam_lib or not M.steam_matchmaking or not M.lobby_id or not steam_up() then
    return nil
  end

  local owner_id = M.steam_lib.SteamAPI_ISteamMatchmaking_GetLobbyOwner(M.steam_matchmaking, M.lobby_id)
  return tostring(owner_id):gsub("ULL", ""):gsub("LL", "")
end

function M.is_host()
  local owner = M.get_lobby_owner()
  return owner == M.my_steam_id_str
end

function M.get_my_steam_id()
  return M.my_steam_id_str
end

function M.get_lobby_id()
  return M.lobby_id_str
end

-- Mod lobby data keys (TASK-429c): a fixed list, values of a few bytes.
M.DATA_KEYS = { thunder = true }
M.DATA_MAX_LEN = 8

-- Host: writes one key of the lobby's data (only the owner can). true when
-- Steam took it.
function M.set_lobby_data(key, value)
  if not M.DATA_KEYS[key] or type(value) ~= "string" or #value > M.DATA_MAX_LEN then
    return false
  end
  if not M.steam_lib or not M.steam_matchmaking or not M.lobby_id or not steam_up() then
    return false
  end
  local ok, done = pcall(M.steam_lib.SteamAPI_ISteamMatchmaking_SetLobbyData,
    M.steam_matchmaking, M.lobby_id, key, value)
  return ok and done == true
end

-- One key of the lobby's data as a string ("" when unset), or nil. A value
-- longer than DATA_MAX_LEN reads as "" (no key here holds more).
function M.get_lobby_data(key)
  if not M.DATA_KEYS[key] then return nil end
  if not M.steam_lib or not M.steam_matchmaking or not M.lobby_id or not steam_up() then
    return nil
  end
  local ok, p = pcall(M.steam_lib.SteamAPI_ISteamMatchmaking_GetLobbyData,
    M.steam_matchmaking, M.lobby_id, key)
  if not ok or p == nil then return nil end
  local sok, s = pcall(ffi.string, p)
  if not sok or type(s) ~= "string" then return nil end
  return #s <= M.DATA_MAX_LEN and s or ""
end

--------------------------------------------------------------------------------
-- Persona names (ISteamFriends)
--
-- The one place the mod reads Steam display names. transport.get_local_name()
-- and transport.get_player_name() call these; UI code should use transport.
--------------------------------------------------------------------------------

M._name_requested = {}  -- steam_id_str -> true once RequestUserInformation sent

local function valid_ptr(p)
  return p ~= nil and p ~= 0
end


-- Returns lib, friends (ISteamFriends) or nil. Gets the Steam interfaces on
-- first use, so names work on the map screen before host/join. Uses
-- steam_host's interface if that module is the one that got it.
local function get_friends()
  -- S319-7: never hand out the cached pointers once the game has shut Steam
  -- down (steam:shutdown sets inited = false, platform_services_steam.lua:178);
  -- a call through them after SteamAPI_Shutdown ends the process.
  local svc = package.loaded["platform_services_steam"]
  if type(svc) ~= "table" or not svc.inited then return nil end
  if not M.steam_lib then
    pcall(init_steam)
  end
  if M.steam_lib and valid_ptr(M.steam_friends) then
    return M.steam_lib, M.steam_friends
  end
  local host = package.loaded["mod.net.steam_host"]
  if type(host) == "table" and host.steam_lib and valid_ptr(host.steam_friends) then
    return host.steam_lib, host.steam_friends
  end
  return nil
end

-- The game's Steam lib and ISteamFriends (not NULL), or nil. For
-- transport's rich presence and friend-tag lookups (TASK-319).
function M.friends_api()
  return get_friends()
end

-- Our own persona name, or nil if ISteamFriends is unavailable.
function M.get_my_persona_name()
  local lib, friends = get_friends()
  if not lib then return nil end
  local ok, name = pcall(function()
    local p = lib.SteamAPI_ISteamFriends_GetPersonaName(friends)
    if p == nil then return nil end
    return ffi.string(p)
  end)
  if ok then return name_filter.sanitize(name) end
  return nil
end

-- Persona name for a Steam ID string, or nil if not known yet. On a miss it
-- asks Steam for the user's info once (async); a later call may succeed.
function M.get_persona_name(steam_id_str)
  local key = steam_id_str and tostring(steam_id_str)
  local id = parse_uint64(key)
  if not id then return nil end
  local lib, friends = get_friends()
  if not lib then return nil end
  local ok, name = pcall(function()
    local p = lib.SteamAPI_ISteamFriends_GetFriendPersonaName(friends, id)
    if p == nil then return nil end
    return ffi.string(p)
  end)
  local shown = ok and name_filter.sanitize(name) or nil
  if shown then return shown end
  if not M._name_requested[key] then
    M._name_requested[key] = true
    local rok, pending = pcall(function()
      return lib.SteamAPI_ISteamFriends_RequestUserInformation(friends, id, true)
    end)
    log("Persona name for %s not known yet; RequestUserInformation ok=%s pending=%s",
      short_sid(key), tostring(rok), tostring(pending))
  end
  return nil
end

function M.invite_friend(friend_steam_id_str)
  if not M.steam_lib or not M.lobby_id then return false end

  local friend_id = parse_uint64(friend_steam_id_str)
  if not friend_id then
    log_error("Invalid friend Steam ID: %s", short_sid(friend_steam_id_str))
    return false
  end

  log("Inviting friend %s to lobby", short_sid(friend_steam_id_str))
  local result = M.steam_lib.SteamAPI_ISteamMatchmaking_InviteUserToLobby(
    M.steam_matchmaking, M.lobby_id, friend_id
  )
  log("InviteUserToLobby result: %s", tostring(result))
  return result
end

--------------------------------------------------------------------------------
-- Update Loop
--------------------------------------------------------------------------------

function M.update()
  if not M.steam_lib then return end

  -- Run Steam callbacks
  pcall(function()
    M.steam_lib.SteamAPI_RunCallbacks()
  end)

  -- Poll for pending async calls
  poll_pending_call()

  -- Check for timeout on pending calls
  if M._pending_call and os.time() - M._pending_call.started > 30 then
    log_error("Async call timeout")
    local cb = M._pending_call.callback
    M._pending_call = nil
    M.state = "error"
    if cb then cb(false, "Timeout") end
  end

  -- Update member list if in lobby
  if M.state == "in_lobby" and M.lobby_id then
    local old_count = #M.member_list
    M.get_lobby_members()
    local new_count = #M.member_list

    if new_count ~= old_count then
      log("Lobby members changed: %d -> %d", old_count, new_count)
      -- Could trigger callbacks here for member join/leave
    end
  end
end

--------------------------------------------------------------------------------
-- Status
--------------------------------------------------------------------------------

function M.get_state()
  return M.state
end

function M.is_in_lobby()
  return M.state == "in_lobby" and M.lobby_id ~= nil
end

return M
