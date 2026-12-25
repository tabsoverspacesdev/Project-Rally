-- net/protocol.lua — Command serialization/deserialization for network
-- Uses newline-delimited JSON format for simplicity and debuggability
--
-- Packet format:
-- {"action":"tick_cmds","net_tick":42,"state_hash":839271,"cmds":[...]}

local M = {}

-- We use a simple JSON implementation since Love2D doesn't have built-in JSON
-- This is a minimal JSON encoder/decoder

--------------------------------------------------------------------------------
-- JSON Encoder
--------------------------------------------------------------------------------

local encode_value  -- forward declaration

local function encode_string(s)
  -- Escape special characters
  s = s:gsub('\\', '\\\\')
  s = s:gsub('"', '\\"')
  s = s:gsub('\n', '\\n')
  s = s:gsub('\r', '\\r')
  s = s:gsub('\t', '\\t')
  return '"' .. s .. '"'
end

local function encode_number(n)
  if n ~= n then  -- NaN check
    return "null"
  elseif n == math.huge then
    return "1e999"
  elseif n == -math.huge then
    return "-1e999"
  else
    return tostring(n)
  end
end

local function encode_array(arr)
  local parts = {}
  for i = 1, #arr do
    parts[i] = encode_value(arr[i])
  end
  return "[" .. table.concat(parts, ",") .. "]"
end

local function encode_object(obj)
  local parts = {}
  -- Sort keys for deterministic output
  local keys = {}
  for k in pairs(obj) do
    if type(k) == "string" then
      keys[#keys + 1] = k
    end
  end
  table.sort(keys)

  for _, k in ipairs(keys) do
    local v = obj[k]
    if v ~= nil then
      parts[#parts + 1] = encode_string(k) .. ":" .. encode_value(v)
    end
  end
  return "{" .. table.concat(parts, ",") .. "}"
end

local function is_array(t)
  if type(t) ~= "table" then return false end
  local i = 0
  for _ in pairs(t) do
    i = i + 1
    if t[i] == nil then return false end
  end
  return true
end

encode_value = function(v)
  local t = type(v)
  if v == nil then
    return "null"
  elseif t == "boolean" then
    return v and "true" or "false"
  elseif t == "number" then
    return encode_number(v)
  elseif t == "string" then
    return encode_string(v)
  elseif t == "table" then
    if is_array(v) then
      return encode_array(v)
    else
      return encode_object(v)
    end
  else
    return "null"  -- Functions, userdata, etc.
  end
end

function M.encode(value)
  return encode_value(value)
end

--------------------------------------------------------------------------------
-- JSON Decoder
--------------------------------------------------------------------------------

local decode_value  -- forward declaration

-- Objects and arrays nested deeper than this are refused (security L-4):
-- encode can write about 9,000 levels and decode would take more, so a
-- relayed command could decode here and then throw in a later encode. Real
-- packets nest a few levels (a tick_cmds with a hero_path is 6). M.decode
-- resets the count before each packet.
local MAX_DECODE_DEPTH = 32
local depth = 0

local function enter_nested(pos)
  depth = depth + 1
  if depth > MAX_DECODE_DEPTH then
    error("Nested deeper than " .. MAX_DECODE_DEPTH .. " at position " .. pos)
  end
end

local function skip_whitespace(s, pos)
  return s:match("^%s*()", pos)
end

local function decode_string(s, pos)
  local start_pos = pos
  pos = pos + 1  -- skip opening quote

  local result = {}
  while pos <= #s do
    local c = s:sub(pos, pos)
    if c == '"' then
      return table.concat(result), pos + 1
    elseif c == '\\' then
      pos = pos + 1
      local escape = s:sub(pos, pos)
      if escape == 'n' then
        result[#result + 1] = '\n'
      elseif escape == 'r' then
        result[#result + 1] = '\r'
      elseif escape == 't' then
        result[#result + 1] = '\t'
      elseif escape == 'u' then
        -- Unicode escape (simplified - just skip it)
        pos = pos + 4
      else
        result[#result + 1] = escape
      end
      pos = pos + 1
    else
      result[#result + 1] = c
      pos = pos + 1
    end
  end
  error("Unterminated string at position " .. start_pos)
end

local function decode_number(s, pos)
  local num_str = s:match("^-?%d+%.?%d*[eE]?[+-]?%d*", pos)
  if num_str then
    return tonumber(num_str), pos + #num_str
  end
  error("Invalid number at position " .. pos)
end

local function decode_array(s, pos)
  pos = pos + 1  -- skip opening bracket
  pos = skip_whitespace(s, pos)

  local result = {}
  if s:sub(pos, pos) == ']' then
    return result, pos + 1
  end

  while true do
    local value
    value, pos = decode_value(s, pos)
    result[#result + 1] = value

    pos = skip_whitespace(s, pos)
    local c = s:sub(pos, pos)
    if c == ']' then
      return result, pos + 1
    elseif c == ',' then
      pos = skip_whitespace(s, pos + 1)
    else
      error("Expected ',' or ']' at position " .. pos)
    end
  end
end

local function decode_object(s, pos)
  pos = pos + 1  -- skip opening brace
  pos = skip_whitespace(s, pos)

  local result = {}
  if s:sub(pos, pos) == '}' then
    return result, pos + 1
  end

  while true do
    -- Expect string key
    if s:sub(pos, pos) ~= '"' then
      error("Expected string key at position " .. pos)
    end
    local key
    key, pos = decode_string(s, pos)

    pos = skip_whitespace(s, pos)
    if s:sub(pos, pos) ~= ':' then
      error("Expected ':' at position " .. pos)
    end
    pos = skip_whitespace(s, pos + 1)

    local value
    value, pos = decode_value(s, pos)
    result[key] = value

    pos = skip_whitespace(s, pos)
    local c = s:sub(pos, pos)
    if c == '}' then
      return result, pos + 1
    elseif c == ',' then
      pos = skip_whitespace(s, pos + 1)
    else
      error("Expected ',' or '}' at position " .. pos)
    end
  end
end

decode_value = function(s, pos)
  pos = skip_whitespace(s, pos)
  local c = s:sub(pos, pos)

  if c == '"' then
    return decode_string(s, pos)
  elseif c == '{' then
    enter_nested(pos)
    local value, next_pos = decode_object(s, pos)
    depth = depth - 1
    return value, next_pos
  elseif c == '[' then
    enter_nested(pos)
    local value, next_pos = decode_array(s, pos)
    depth = depth - 1
    return value, next_pos
  elseif c == 't' then
    if s:sub(pos, pos + 3) == "true" then
      return true, pos + 4
    end
    error("Invalid literal at position " .. pos)
  elseif c == 'f' then
    if s:sub(pos, pos + 4) == "false" then
      return false, pos + 5
    end
    error("Invalid literal at position " .. pos)
  elseif c == 'n' then
    if s:sub(pos, pos + 3) == "null" then
      return nil, pos + 4
    end
    error("Invalid literal at position " .. pos)
  elseif c == '-' or c:match("%d") then
    return decode_number(s, pos)
  else
    error("Unexpected character '" .. c .. "' at position " .. pos)
  end
end

function M.decode(s)
  if not s or s == "" then
    return nil, "Empty input"
  end
  depth = 0
  local ok, result, pos = pcall(decode_value, s, 1)
  if ok then
    return result
  else
    return nil, result  -- result contains error message
  end
end

--------------------------------------------------------------------------------
-- Packet Construction
--------------------------------------------------------------------------------

-- Command type constants (mirror commands.lua)
M.CMD_TOWER_BUILD    = 1
M.CMD_TOWER_UPGRADE  = 2
M.CMD_TOWER_SELL     = 3
M.CMD_TOWER_POWER    = 4
M.CMD_RALLY_POINT    = 5
M.CMD_HERO_MOVE      = 6
M.CMD_CALL_WAVE      = 7
M.CMD_RAIN_OF_FIRE   = 8
M.CMD_REINFORCEMENT  = 9
M.CMD_HERO_ABILITY   = 10

-- Action constants
M.ACTION_JOIN = "join"
M.ACTION_TICK_CMDS = "tick_cmds"
M.ACTION_PEER_JOINED = "peer_joined"
M.ACTION_PEER_LEFT = "peer_left"
M.ACTION_ERROR = "error"

-- Create a join packet
function M.make_join_packet(lobby_id, player_id)
  return {
    action = M.ACTION_JOIN,
    lobby_id = lobby_id,
    player_id = player_id,
  }
end

-- Create a tick commands packet
function M.make_tick_cmds_packet(net_tick, state_hash, commands, player_id)
  return {
    action = M.ACTION_TICK_CMDS,
    net_tick = net_tick,
    state_hash = state_hash,
    pid = player_id,
    cmds = commands or {},
  }
end

-- Create an error packet
function M.make_error_packet(code, message)
  return {
    action = M.ACTION_ERROR,
    code = code,
    message = message,
  }
end

--------------------------------------------------------------------------------
-- Packet Serialization (newline-delimited JSON)
--------------------------------------------------------------------------------

-- Serialize a packet to a line of JSON
function M.serialize_packet(packet)
  return M.encode(packet) .. "\n"
end

-- Deserialize a line of JSON to a packet
function M.deserialize_packet(line)
  -- Remove trailing newline if present
  line = line:gsub("[\r\n]+$", "")
  if line == "" then
    return nil, "Empty line"
  end
  return M.decode(line)
end

-- Parse multiple packets from a buffer (may contain partial data)
-- Returns: packets (array), remaining buffer
function M.parse_packets(buffer)
  local packets = {}
  local start_pos = 1

  while true do
    local newline_pos = buffer:find("\n", start_pos, true)
    if not newline_pos then
      -- No more complete lines
      break
    end

    local line = buffer:sub(start_pos, newline_pos - 1)
    local packet, err = M.deserialize_packet(line)
    if packet then
      packets[#packets + 1] = packet
    end
    start_pos = newline_pos + 1
  end

  -- Return remaining incomplete data
  local remaining = buffer:sub(start_pos)
  return packets, remaining
end

--------------------------------------------------------------------------------
-- Command Serialization Helpers
--------------------------------------------------------------------------------

-- Serialize a command for the cmds array in tick_cmds packet
function M.serialize_command(cmd)
  -- Commands are already tables, just ensure required fields
  local out = {
    type = cmd.type,
    pid = cmd.pid,
  }

  -- Copy type-specific fields
  if cmd.type == M.CMD_TOWER_BUILD then
    out.holder_id = cmd.holder_id
    out.tower_type = cmd.tower_type
  elseif cmd.type == M.CMD_TOWER_UPGRADE then
    out.tower_id = cmd.tower_id
    out.upgrade_to = cmd.upgrade_to
  elseif cmd.type == M.CMD_TOWER_SELL then
    out.tower_id = cmd.tower_id
  elseif cmd.type == M.CMD_TOWER_POWER then
    out.tower_id = cmd.tower_id
    out.power_name = cmd.power_name
  elseif cmd.type == M.CMD_RALLY_POINT or
         cmd.type == M.CMD_HERO_MOVE or
         cmd.type == M.CMD_RAIN_OF_FIRE or
         cmd.type == M.CMD_REINFORCEMENT then
    out.entity_id = cmd.entity_id or cmd.hero_id
    out.x = cmd.x
    out.y = cmd.y
  elseif cmd.type == M.CMD_HERO_ABILITY then
    out.hero_id = cmd.hero_id
    out.ability = cmd.ability
    out.x = cmd.x
    out.y = cmd.y
  elseif cmd.type == M.CMD_CALL_WAVE then
    -- No additional fields
  end

  return out
end

-- Deserialize a command from the cmds array
function M.deserialize_command(data)
  -- Data is already a table from JSON parsing
  return data
end

return M
