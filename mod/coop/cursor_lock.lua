-- coop/cursor_lock.lua - "Lock cursor to window" (W24C-02; the launcher
-- side is W24C-01, the lock_cursor key of its CoopOptions file).
--
-- Setting: lock_cursor in KR1's rally-settings.txt (%APPDATA%\kingdom_rush\),
-- the same data rules as classic_rules.parse: ASCII, at most 1024 bytes,
-- "<key> = true|false" lines, last valid line wins, never run. Default ON: a
-- missing or unreadable file, a bad byte, an oversized file or no valid
-- lock_cursor line all mean ON. Read once, by absolute path, so KRF and KRO
-- read KR1's file too. "--mp-cursor-lock=0|1" (or "--mp-cursor-lock 0|1")
-- overrides the file for testing (src=arg).
--
-- Autotest: any autotest launch (init.lua's runner or a requested config,
-- or an autotest flag in arg) is OFF, src=autotest, and never calls
-- setGrabbed, so rig runs never fight the desktop cursor. The arg override
-- does not turn it back on.
--
-- When ON: grabbed while the window has focus, released on focus loss
-- (Alt+Tab, taskbar click), grabbed again on focus regain. Every frame checks
-- focus against the real grab state (love.mouse.isGrabbed), so a window the
-- game or a seamless game switch rebuilt is grabbed again; setGrabbed is
-- called only when the two differ. When OFF it is never called.
local M = {}

local function logger()
  local ok, lg = pcall(require, "mod.logger")
  if ok and type(lg) == "table" and type(lg.get) == "function" then
    local okg, l = pcall(lg.get, "CURSOR_LOCK")
    if okg and type(l) == "table" then return l end
  end
  local none = function() end
  return { info = none, error = none, debug = none }
end
local log = logger()

M.KEY = "lock_cursor"
M.SETTINGS_FILE = "rally-settings.txt"
M.KR1_FOLDER = "kingdom_rush"          -- classic_rules.KR1_FOLDER
M.MAX_BYTES = 1024
M.ARG = "--mp-cursor-lock"
-- Any of these in arg is an autotest or rig launch (mod/autotest/config.lua).
M.AUTOTEST_ARGS = { "--mp-autotest", "--mp-role", "--mp-plan", "--mp-session-plans",
  "--mp-session-seq", "--mp-save-stress", "--mp-world-shots", "--mp-ui-shots" }
local SETTINGS_LINE = "^[ \t]*([a-z_]+)[ \t]*=[ \t]*(%a+)[ \t]*\r?$"
-- As classic_rules: a control byte (but tab, LF, CR), DEL or non-ASCII byte
-- anywhere means no options. %z is NUL in Lua 5.1 patterns.
local BAD_BYTE = "[%z\1-\8\11\12\14-\31\127-\255]"

M._booted = false
M.enabled = false
M.src = nil
M._grab = false        -- the grab state this module last set or saw
M._failed = false      -- setGrabbed threw once: off for the session

-- The settings text: on (true unless the last valid lock_cursor line says
-- false), found (a valid lock_cursor line was there).
function M.parse(s)
  if type(s) ~= "string" or #s > M.MAX_BYTES or s:find(BAD_BYTE) then return true, false end
  local on, found = true, false
  for line in (s .. "\n"):gmatch("([^\n]*)\n") do
    local key, val = line:match(SETTINGS_LINE)
    if key == M.KEY and (val == "true" or val == "false") then
      on, found = val == "true", true
    end
  end
  return on, found
end

-- KR1's rally-settings.txt, at most MAX_BYTES + 1 bytes, or nil. Never throws.
local function read_file()
  local lf = type(love) == "table" and love.filesystem or nil
  if type(lf) ~= "table" or type(lf.getAppdataDirectory) ~= "function" then return nil end
  local ok, appdata = pcall(lf.getAppdataDirectory)
  if not ok or type(appdata) ~= "string" or appdata == "" then return nil end
  local okr, text = pcall(function()
    local f = io.open(appdata .. "/" .. M.KR1_FOLDER .. "/" .. M.SETTINGS_FILE, "rb")
    if not f then return nil end
    local s = f:read(M.MAX_BYTES + 1)
    f:close()
    return s
  end)
  return okr and type(text) == "string" and text or nil
end

-- "--mp-cursor-lock=0|1" or "--mp-cursor-lock" "0|1": true, false or nil.
-- The last one wins.
function M.arg_override(args)
  if type(args) ~= "table" then return nil end
  local over = nil
  for i, v in ipairs(args) do
    if type(v) == "string" then
      local val = v:match("^%-%-mp%-cursor%-lock=([01])$")
      if not val and v == M.ARG then
        local nxt = args[i + 1]
        val = (nxt == "0" or nxt == "1") and nxt or nil
      end
      if val then over = val == "1" end
    end
  end
  return over
end

-- True when arg holds an autotest flag (the flag itself or "<flag>=...").
function M.autotest_args(args)
  if type(args) ~= "table" then return false end
  for _, v in ipairs(args) do
    if type(v) == "string" then
      for _, flag in ipairs(M.AUTOTEST_ARGS) do
        if v == flag or v:sub(1, #flag + 1) == flag .. "=" then return true end
      end
    end
  end
  return false
end

-- enabled, src ("autotest" | "arg" | "file" | "default").
function M.decide(opts, args)
  if (type(opts) == "table" and opts.autotest) or M.autotest_args(args) then
    return false, "autotest"
  end
  local over = M.arg_override(args)
  if over ~= nil then return over, "arg" end
  local on, found = M.parse(read_file())
  return on, found and "file" or "default"
end

local function has_focus()
  local w = type(love) == "table" and love.window or nil
  if type(w) ~= "table" or type(w.hasFocus) ~= "function" then return false end
  local ok, f = pcall(w.hasFocus)
  return ok and f == true
end

-- Grab when focused, release when not; a call only when the real state
-- differs. focused nil: ask love.window.hasFocus. True when setGrabbed ran.
-- Never throws.
function M.sync(focused)
  if not M.enabled or M._failed then return false end
  local lm = type(love) == "table" and love.mouse or nil
  if type(lm) ~= "table" or type(lm.setGrabbed) ~= "function" then return false end
  if focused == nil then focused = has_focus() end
  local want = focused == true
  local cur = M._grab
  if type(lm.isGrabbed) == "function" then
    local ok, g = pcall(lm.isGrabbed)
    if ok and type(g) == "boolean" then cur = g end
  end
  if cur == want then
    M._grab = want
    return false
  end
  local ok, err = pcall(lm.setGrabbed, want)
  if not ok then
    M._failed = true
    log.error("[CURSOR_LOCK] setGrabbed failed (%s): off", tostring(err):sub(1, 120))
    return false
  end
  M._grab = want
  log.debug("[CURSOR_LOCK] grabbed=%s", tostring(want))
  return true
end

-- love.focus: release on loss, grab on regain.
function M.on_focus(focused)
  return M.sync(focused == true)
end

-- Once, after main.lua defined them: love.update and love.focus wrapped,
-- the originals kept on love. Never throws.
local function wrap_love()
  if type(love) ~= "table" or love._mp_cursor_wrapped then return end
  love._mp_cursor_wrapped = true
  local orig_update, orig_focus = love.update, love.focus
  love._mp_cursor_original_update, love._mp_cursor_original_focus = orig_update, orig_focus
  if type(orig_update) == "function" then
    love.update = function(...)
      orig_update(...)
      pcall(M.sync)
    end
  end
  love.focus = function(f, ...)
    if type(orig_focus) == "function" then orig_focus(f, ...) end
    pcall(M.on_focus, f)
  end
end

-- Once: decide, log the line, and (when ON) wrap love.update / love.focus
-- when the game's love.load sets its save folder (main.lua has defined both
-- by then; mod start runs before). opts.autotest: an autotest launch.
-- Never throws.
function M.boot(opts)
  if M._booted then return M.enabled end
  M._booted = true
  local ok, on, src = pcall(M.decide, opts, rawget(_G, "arg"))
  if not ok then
    log.error("[CURSOR_LOCK] setting not read (%s): off", tostring(on):sub(1, 120))
    on, src = false, "error"
  end
  M.enabled, M.src = on == true, src
  log.info("[CURSOR_LOCK] active=%s src=%s", tostring(M.enabled), tostring(src))
  if not M.enabled then return false end
  local fs = type(love) == "table" and love.filesystem or nil
  if type(fs) ~= "table" or type(fs.setIdentity) ~= "function" then
    if not pcall(wrap_love) then log.error("[CURSOR_LOCK] love not wrapped") end
    return true
  end
  if fs._mp_cursor_original_setIdentity then return true end
  fs._mp_cursor_original_setIdentity = fs.setIdentity
  fs.setIdentity = function(...)
    local result = { fs._mp_cursor_original_setIdentity(...) }
    if not pcall(wrap_love) then log.error("[CURSOR_LOCK] love not wrapped") end
    return unpack(result)
  end
  return true
end

return M
