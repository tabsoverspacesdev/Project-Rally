-- coop/classic_rules.lua - the session's ruleset (TASK-710 section 3.2, 3.5;
-- docs/research/classic-coop-isolation-audit.md).
--
-- Two rulesets: "okr" (One Kingdom Rebalanced, the default: today's build,
-- every cross-game feature on; no ReBBBorn numbers until TASK-712) and
-- "classic" (Classic Co-op: each game as it shipped, plus co-op).
--
-- Local pick: classic_coop in KR1's rally-settings.txt (%APPDATA%\
-- kingdom_rush\, the launcher's CoopOptions file), the same data rules as
-- ui/ping_display.parse_show_ping: ASCII, at most 1024 bytes, "<key> =
-- true|false" lines, last repeat wins, never run. Only "classic_coop = true"
-- means Classic; a missing file, key or any other value is okr. Read once,
-- by absolute path (love's boot identity can still be another folder when
-- fuse first asks, init.lua start_xgame runs before love.load), so KRF and
-- KRO read KR1's file too. An autotest cfg.ruleset ("okr" | "classic")
-- overrides it (src=autotest).
--
-- The session: the host's value wins (adopt, fed by the handshake's ru
-- field); never written back to the joiner's file. The state itself lives
-- in mod/coop/fuse.lua (ruleset, is_classic); the gates read it live.
local M = {}

local function logger()
  local ok, lg = pcall(require, "mod.logger")
  if ok and type(lg) == "table" and type(lg.get) == "function" then
    local okg, l = pcall(lg.get, "RULESET")
    if okg and type(l) == "table" then return l end
  end
  local none = function() end
  return { info = none, error = none, debug = none }
end
local log = logger()

M.OKR, M.CLASSIC = "okr", "classic"
M.NAMES = { okr = "One Kingdom Rebalanced", classic = "Classic Co-op" }
M.KEY = "classic_coop"
M.SETTINGS_FILE = "rally-settings.txt"
M.KR1_FOLDER = "kingdom_rush"          -- hop.lua GAMES.kr1.folder (version.identity)
M.MAX_BYTES = 1024
local SETTINGS_LINE = "^[ \t]*([a-z_]+)[ \t]*=[ \t]*(%a+)[ \t]*\r?$"
-- As ping_display: a control byte (but tab, LF, CR), DEL or non-ASCII byte
-- anywhere means no options. %z is NUL in Lua 5.1 patterns.
local BAD_BYTE = "[%z\1-\8\11\12\14-\31\127-\255]"

M._booted = false

local function fuse()
  local f = package.loaded["mod.coop.fuse"]
  if type(f) == "table" then return f end
  local ok, m = pcall(require, "mod.coop.fuse")
  return ok and type(m) == "table" and m or nil
end

-- The settings text: true when a valid line says classic_coop = true (the
-- last valid one wins), else false. found: a valid classic_coop line was there.
function M.parse(s)
  if type(s) ~= "string" or #s > M.MAX_BYTES or s:find(BAD_BYTE) then return false, false end
  local classic, found = false, false
  for line in (s .. "\n"):gmatch("([^\n]*)\n") do
    local key, val = line:match(SETTINGS_LINE)
    if key == M.KEY and (val == "true" or val == "false") then
      classic, found = val == "true", true
    end
  end
  return classic, found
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

-- The local pick and where it came from: id, "autotest" | "file" | "default".
function M.local_pick(cfg)
  local over = type(cfg) == "table" and cfg.ruleset or nil
  if over == M.OKR or over == M.CLASSIC then return over, "autotest" end
  local classic, found = M.parse(read_file())
  return classic and M.CLASSIC or M.OKR, found and "file" or "default"
end

-- Once: the local pick into fuse, and the boot line. Never throws.
function M.boot(cfg)
  if M._booted then return end
  M._booted = true
  local ok, id, src = pcall(M.local_pick, cfg)
  if not ok then
    log.error("[RULESET] settings not read (%s): okr", tostring(id):sub(1, 120))
    id, src = M.OKR, "default"
  end
  local f = fuse()
  if not (f and type(f.set_ruleset) == "function" and f.set_ruleset(id, src)) then
    log.error("[RULESET] no fuse module: the ruleset %s is not active", id)
    return
  end
  log.info("[RULESET] local=%s src=%s active=%s source=%s", id, src, id, src)
end

-- The gates' one question: is this session Classic Co-op? Never throws;
-- false (okr) only when fuse doesn't say classic.
function M.active()
  local f = fuse()
  if not f or type(f.is_classic) ~= "function" then return false end
  local ok, c = pcall(f.is_classic)
  return ok and c == true
end

-- The handshake's ru value for this side: "okr" or "classic".
function M.wire()
  return M.active() and M.CLASSIC or M.OKR
end

function M.valid_wire(v)
  return v == M.OKR or v == M.CLASSIC
end

-- A join was accepted: the host's ru is the session's ruleset (spec 3.2
-- "host wins"). role "host" keeps its own; a client adopts host_ru. Never
-- touches the settings file. True when the session ruleset is set.
function M.adopt(host_ru, role)
  local f = fuse()
  if not M.valid_wire(host_ru) or not f or type(f.set_ruleset) ~= "function" then
    log.error("[RULESET] host ruleset not adopted (bad value or no fuse)")
    return false
  end
  local own = M.wire()
  local adopted = role ~= "host" and own ~= host_ru
  if adopted then f.set_ruleset(host_ru, "host") end
  local id = M.wire()
  log.info("[RULESET] session=%s role=%s adopted=%s active=%s source=%s", M.NAMES[id],
    role == "host" and "host" or "client", adopted and "yes" or "no", id,
    adopted and "host" or "local")
  return true
end

return M
