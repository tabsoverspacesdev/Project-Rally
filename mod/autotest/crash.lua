-- mod/autotest/crash.lua — Write _mp_crash_<role>.txt on any Lua error
--
-- Wraps love.errhand. The game defines love.errhand in main.lua AFTER the mod
-- loads, so install() puts a temporary metatable on `love` that catches that
-- assignment and wraps the game's handler as it is defined. The metatable is
-- removed again as soon as the assignment happens.
--
-- Normal play: write the crash file, then hand over to the game's error
-- screen exactly as before.
-- Autotest: write the crash file, call on_crash (done file), then return
-- without showing the error screen. Returning from errhand makes Love's
-- boot code exit the process, so a run never hangs on the blue screen.

local M = {}

M.role = nil          -- Autotest role ("host"/"client"/"solo"), nil in normal play
M.autotest = false    -- True: exit instead of showing the error screen
M.game_dir = ""       -- Prefix for the crash file path
M.file_tag = ""       -- After the role in the file name: "_<tag>" (--mp-log-tag)
M.on_crash = nil      -- function(msg, crash_path), called in autotest before exit
M.installed = false
M.version = "?"

local game_errhand = nil  -- The handler we wrap (game's, or Love's boot default)
local handling = false    -- Re-entrancy guard

-- Role used in the crash file name.
local function current_role()
  if M.role then return M.role end
  local ls = package.loaded["mod.net.lockstep"]
  if type(ls) == "table" and (ls.lobby_ready or ls.enabled) then
    return ls.is_host and "host" or "client"
  end
  return "none"
end

local function game_log_lines()
  local klog = package.loaded["klua.log"]
  if type(klog) == "table" and type(klog.last_log_msgs) == "table" then
    return table.concat(klog.last_log_msgs, "")
  end
  return "(none)"
end

-- Write the crash file. Returns its path.
function M.write_crash_file(msg, trace)
  local role = current_role()
  local path = M.game_dir .. "_mp_crash_" .. role .. (M.file_tag or "") .. ".txt"
  local out = {
    "=== Rally crash ===",
    "time: " .. os.date("%Y-%m-%d %H:%M:%S"),
    "role: " .. role,
    "mod version: " .. tostring(M.version),
    "",
    "--- error ---",
    tostring(msg),
    "",
    "--- traceback ---",
    tostring(trace),
    "",
    "--- last mod log lines ---",
  }
  pcall(function()
    local lines = require("mod.logger").get_recent_lines()
    for _, line in ipairs(lines) do out[#out + 1] = line end
  end)
  out[#out + 1] = ""
  out[#out + 1] = "--- last game log lines ---"
  out[#out + 1] = game_log_lines()
  out[#out + 1] = ""

  local f = io.open(path, "w")
  if f then
    f:write(table.concat(out, "\n"))
    f:close()
  end
  return path
end

local function handle_error(msg)
  if not handling then
    handling = true
    -- P1-c: free the ballast first so an out-of-memory error still has room
    -- to build the trace and write the crash file.
    M._ballast = nil
    collectgarbage()
    local trace = tostring(msg)
    local okt, tb = pcall(debug.traceback, tostring(msg), 2)
    if okt and type(tb) == "string" then trace = tb end
    local path = nil
    pcall(function() path = M.write_crash_file(msg, trace) end)
    if M.autotest and M.on_crash then
      pcall(M.on_crash, tostring(msg), path)
    end
  end
  if M.autotest then
    return
  end
  if game_errhand then
    return game_errhand(msg)
  end
end

-- Install the errhand wrapper. opts = {role, autotest, game_dir, file_tag,
-- version}.
function M.install(opts)
  if M.installed then return true end
  opts = opts or {}
  M.role = opts.role
  M.autotest = opts.autotest and true or false
  M.game_dir = opts.game_dir or ""
  M.file_tag = opts.file_tag or ""
  M.version = opts.version or M.version
  M._ballast = string.rep("x", 1048576)   -- P1-c: released in handle_error

  if type(love) ~= "table" then return false end

  if getmetatable(love) == nil then
    -- Keep Love's boot handler for errors before main.lua defines its own.
    game_errhand = rawget(love, "errhand")
    rawset(love, "errhand", nil)
    setmetatable(love, {
      __index = function(_, key)
        if key == "errhand" then return handle_error end
        return nil
      end,
      __newindex = function(t, key, value)
        if key == "errhand" then
          game_errhand = value
          setmetatable(t, nil)
          rawset(t, "errhand", handle_error)
          return
        end
        rawset(t, key, value)
      end,
    })
  else
    -- Unexpected: love already has a metatable. Wrap what's there now;
    -- ensure_installed() re-wraps if main.lua replaces it later.
    game_errhand = love.errhand
    love.errhand = handle_error
  end

  M.installed = true
  return true
end

-- Re-wrap if something replaced love.errhand after install (fallback path).
function M.ensure_installed()
  if not M.installed or type(love) ~= "table" then return end
  local current = rawget(love, "errhand")
  if current ~= nil and current ~= handle_error then
    game_errhand = current
    rawset(love, "errhand", handle_error)
  end
end

return M
