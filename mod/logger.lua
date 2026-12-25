-- mod/logger.lua — Centralized logging for all multiplayer modules
--
-- Usage:
--   local logger = require("mod.logger")
--   local log = logger.get("LOCKSTEP")
--   log.info("Tick %d sent", tick)
--   log.error("Desync at tick %d", tick)
--   log.debug("Hash = %d", hash)
--
-- All output goes to _mp_lockstep_log.txt (single file, module-tagged).
-- When an autotest role is set (set_role), output goes to
-- _mp_lockstep_log_<role>.txt instead so two instances in one folder
-- don't overwrite each other.

local M = {}

--------------------------------------------------------------------------------
-- Configuration
--------------------------------------------------------------------------------

M.LOG_FILE_PATH = "_mp_lockstep_log.txt"
M.PEER_LOG_FILE_PATH = "_mp_peer_log.txt"
M.ENABLED = true
M.LEVEL = "info"  -- "debug", "info", "error"

local LEVEL_PRIORITY = {
  debug = 1,
  info = 2,
  error = 3,
}

--------------------------------------------------------------------------------
-- State
--------------------------------------------------------------------------------

local log_file = nil
local peer_log_file = nil
local initialized = false

-- Remote log sharing buffer
M.log_buffer = {}
M.LOG_BUFFER_MAX = 50
M.LOG_SEND_INTERVAL = 2.0
M.last_send_time = 0

-- Recent lines ring buffer (read by the crash handler)
local RECENT_MAX = 60
local recent_lines = {}
local recent_next = 1

--------------------------------------------------------------------------------
-- File Management
--------------------------------------------------------------------------------

local function ensure_log_file()
  if log_file then return true end
  local ok = pcall(function()
    -- APPEND, not truncate ("w"). transport.lua, steam_lobby.lua and
    -- steam_messages.lua each hold their OWN append handle to this same file;
    -- opening it "w" here truncated whatever they had already written (the
    -- one-time handshake trail: My Steam ID, Lobby created, member joined,
    -- p2p_hello/welcome, pid assignment) while their continuous spam survived —
    -- which is why the handshake was invisible in the log. Delete the file
    -- between runs for a clean capture; a separator marks each session start.
    log_file = io.open(M.LOG_FILE_PATH, "a")
    if log_file then
      log_file:write("\n=== MP Log Started " .. os.date() .. " ===\n")
      log_file:flush()
    end
  end)
  return log_file ~= nil
end

local function ensure_peer_log_file()
  if peer_log_file then return true end
  pcall(function()
    peer_log_file = io.open(M.PEER_LOG_FILE_PATH, "w")
    if peer_log_file then
      peer_log_file:write("=== Peer Log Started " .. os.date() .. " ===\n")
      peer_log_file:flush()
    end
  end)
  return peer_log_file ~= nil
end

--------------------------------------------------------------------------------
-- Core Logging
--------------------------------------------------------------------------------

local function write_log(module_tag, level, fmt, ...)
  if not M.ENABLED then return end

  local min_level = LEVEL_PRIORITY[M.LEVEL] or 2
  local msg_level = LEVEL_PRIORITY[level] or 2
  if msg_level < min_level then return end

  local prefix = level == "error" and "ERROR: " or ""
  local msg = string.format("[%s %s] %s" .. fmt, module_tag, os.date("%H:%M:%S"), prefix, ...)

  -- Write to file
  ensure_log_file()
  if log_file then
    pcall(function()
      log_file:write(msg .. "\n")
      log_file:flush()
    end)
  end

  -- Add to remote sharing buffer
  if #M.log_buffer < M.LOG_BUFFER_MAX then
    M.log_buffer[#M.log_buffer + 1] = msg
  end

  -- Keep the last RECENT_MAX lines for crash reports
  recent_lines[recent_next] = msg
  recent_next = recent_next % RECENT_MAX + 1
end

--------------------------------------------------------------------------------
-- Role-specific files and recent lines
--------------------------------------------------------------------------------

-- Switch to per-role log files (autotest). dir is a prefix ("" or ".../").
-- Closes any already-open handles so the next write reopens at the new path.
function M.set_role(role, dir)
  if not role or role == "" then return end
  dir = dir or ""
  M.LOG_FILE_PATH = dir .. "_mp_lockstep_log_" .. role .. ".txt"
  M.PEER_LOG_FILE_PATH = dir .. "_mp_peer_log_" .. role .. ".txt"
  pcall(function()
    if log_file then log_file:close() end
  end)
  pcall(function()
    if peer_log_file then peer_log_file:close() end
  end)
  log_file = nil
  peer_log_file = nil
end

-- Return the most recent log lines, oldest first.
function M.get_recent_lines()
  local out = {}
  for i = 0, RECENT_MAX - 1 do
    local line = recent_lines[(recent_next - 1 + i) % RECENT_MAX + 1]
    if line then out[#out + 1] = line end
  end
  return out
end

--------------------------------------------------------------------------------
-- Module Logger Factory
--------------------------------------------------------------------------------

-- Get a logger tagged with a module name
-- Returns table with .info(), .error(), .debug() methods
function M.get(module_tag)
  return {
    info = function(fmt, ...)
      write_log(module_tag, "info", fmt, ...)
    end,
    error = function(fmt, ...)
      write_log(module_tag, "error", fmt, ...)
    end,
    debug = function(fmt, ...)
      write_log(module_tag, "debug", fmt, ...)
    end,
  }
end

--------------------------------------------------------------------------------
-- Peer Log Writing
--------------------------------------------------------------------------------

function M.write_peer_log(entries, from_pid)
  ensure_peer_log_file()
  if peer_log_file then
    pcall(function()
      for _, entry in ipairs(entries) do
        peer_log_file:write(string.format("[P%d] %s\n", from_pid, entry))
      end
      peer_log_file:flush()
    end)
  end
end

--------------------------------------------------------------------------------
-- Buffer Management (for remote log sharing)
--------------------------------------------------------------------------------

-- S441-3 (TASK-466): a line bound for the peer with every file path in it
-- blanked; the local log file keeps the full text. Rules: a shortened chunk
-- name ("...x.lua:12:") keeps its line number; "..." needs a non-space after
-- it ("Resetting..." stays). A drive letter at a word start takes any slash;
-- one glued to a letter ("xC:\") takes "\" or a single "/" ("http://" stays).
-- S495-2 (TASK-502): "//server/share" or "//server\share" blanks unless a
-- ":" comes right before it (a URL); a space after "//" is no server name.
-- Drive, UNC and line-number-less shortened paths blank to the end of their
-- line, so a space or an apostrophe in a user name can't end them. A lone
-- "C:" stays.
-- Cut to MAX_PEER_LINE_LEN first (lockstep's receiver cuts there anyway),
-- which bounds the lazy first rule's cost.
local MAX_PEER_LINE_LEN = 512
local function blank_paths(line)
  local s = tostring(line):sub(1, MAX_PEER_LINE_LEN)
  s = s:gsub("%.%.%.[^%s'\"][^\n]-(:%d+:)", "<path>%1")
  s = s:gsub("%.%.%.[^%s'\"][^\n]*", "<path>")
  s = s:gsub("\\\\[^\n]*", "<path>")
  s = s:gsub("%f[%a]%a:[/\\][^\n]*", "<path>")
  s = s:gsub("%a:\\[^\n]*", "<path>")
  s = s:gsub("%a:/[^/\n][^\n]*", "<path>")
  s = s:gsub("([^:])//[^/\\%s]+[/\\][^\n]*", "%1<path>")
  return s
end

-- The buffered lines for the peer (lockstep.send_logs), paths blanked.
function M.flush_buffer()
  local entries = M.log_buffer
  for i = 1, #entries do entries[i] = blank_paths(entries[i]) end
  M.log_buffer = {}
  M.last_send_time = os.clock()
  return entries
end

function M.should_send()
  local now = os.clock()
  if #M.log_buffer >= M.LOG_BUFFER_MAX then return true end
  if now - M.last_send_time >= M.LOG_SEND_INTERVAL and #M.log_buffer > 0 then return true end
  return false
end

return M
