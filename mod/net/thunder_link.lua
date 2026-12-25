-- net/thunder_link.lua — the Thunderbolt's lobby values on the wire (TASK-429c).
-- coop/thunder.lua (429b) owns the values and checks them; this module only
-- carries them between players and calls it at fixed points:
--   hero_select   the sender adds thunder.local_info() as is (thunder_lvl,
--                 thunder_earned, thunder_id); a receiver passes the raw
--                 values with the transport's sender pid to note_peer.
--   lobby flag    the host writes "1" / "0" (lobby_has_thunder) into its
--                 Steam lobby data under FLAG_KEY; a member reads it until it
--                 sees exactly "1" or its own mount_wanted() is true (no
--                 lobby data on loopback or a direct join). The first "on"
--                 (on the host, its own "1") asks for the content once per
--                 session (ensure_content(true)) and resends hero_select, so
--                 the host's start sees this side's content id and the lobby
--                 can show Origins' icons. The session's end turns it off
--                 (ensure_content(false)); the stage value at start_battle
--                 decides each level.
--   start_battle  the host stamps thunder_level = lobby_level() into its
--                 start, overwriting anything already there, and fixes its
--                 own stage; a client fixes the stage from the host's start.
--                 set_session_level runs once per round id on each side.
-- Security: security/TASK-429b-sec-r1.md, receiver checklist 1-12.
local M = {}

local log = require("mod.logger").get("THUNDER")

M.FLAG_KEY = "thunder"
M.FLAG_ON = "1"
M.FLAG_OFF = "0"
M.STEP_S = 1.0          -- lobby flag write / read at most once a second
M.HOST_PID = 1          -- transport.host_game always takes pid 1
M.MAX_PID = 8           -- lockstep.MAX_PLAYERS
M.START_CMD = "start_battle"

M._flag_written = nil   -- host: the value its lobby data holds
M._latched = false      -- content asked for this session (the first "1")
M._step_at = nil        -- wall time of the last flag step
M._round = nil          -- round id of the last stage value set here
M._round_level = nil    -- and that value
M._staged = false       -- a stage value was set this session (TASK-440 N-OK-3)
M._errors = {}          -- [what] = true: logged once a session
M.REASON_MAX = 80       -- error text kept in a line

local function error_once(what, fmt, ...)
  if M._errors[what] then return end
  M._errors[what] = true
  log.error(fmt, ...)
end

-- TASK-440 (S429b-1): first line of an error, paths blanked, at most
-- REASON_MAX: coop/thunder.lua's blank_paths rule (438b), the same as
-- xgame_thunder's short. Error lines reach the peer too.
local function blank_paths(err)
  local s = tostring(err):match("^[^\n]*")
  s = s:gsub("%.%.%.[^'\"]-(:%d+:)", "<path>%1")
  s = s:gsub("%.%.%.[^'\"]*", "<path>")
  s = s:gsub("\\\\[^'\"]*", "<path>")
  s = s:gsub("%a:[/\\][^'\"]*", "<path>")
  return s:sub(1, M.REASON_MAX)
end

-- coop/thunder (429b), or nil when it doesn't load.
local function thunder()
  local ok, t = pcall(require, "mod.coop.thunder")
  if ok and type(t) == "table" then return t end
  error_once("module", "Thunder module not loaded")
  return nil
end

local function pid_ok(v)
  return type(v) == "number" and v == math.floor(v) and v >= 1 and v <= M.MAX_PID
end

-- Sender: adds this side's three fields to a hero_select body (item 5: as
-- thunder.local_info gives them). A failing module sends "not earned".
function M.hero_fields(body)
  local t = thunder()
  local ok, info = false, nil
  if t then ok, info = pcall(t.local_info) end
  if not (ok and type(info) == "table") then
    info = { thunder_lvl = 0, thunder_earned = false, thunder_id = "" }
  end
  body.thunder_lvl = info.thunder_lvl
  body.thunder_earned = info.thunder_earned
  body.thunder_id = info.thunder_id
  return body
end

-- Receiver: a peer's hero_select. from_pid is the transport's sender (items
-- 1, 2: raw values, no conversion). A home pick sent ahead (pick set,
-- hero_picks) carries no thunder fields and is skipped. True when noted.
function M.note_hero_select(cmd_data, from_pid, local_pid)
  if type(cmd_data) ~= "table" or cmd_data.pick ~= nil then return false end
  if not pid_ok(from_pid) or from_pid == local_pid then return false end
  local t = thunder()
  if not t then return false end
  local ok, err = pcall(t.note_peer, from_pid, cmd_data.thunder_lvl, cmd_data.thunder_earned,
    cmd_data.thunder_id)
  if not ok then
    error_once("note", "Thunder peer fields not noted: %s", blank_paths(err))
    return false
  end
  log.debug("Thunder fields from P%d noted", from_pid)   -- item 4: never the raw id
  return true
end

-- The peer is gone (item 3).
function M.forget_peer(pid)
  local t = thunder()
  if t and pid_ok(pid) then pcall(t.forget_peer, pid) end
end

-- The session ended (item 3): lobby values and this module's state go. A
-- session that turned the content on turns it off (one boolean, S429a-1),
-- so a later solo level loads no Origins templates. So does one whose start
-- set a stage without a latch (TASK-440 N-OK-3: set_session_level asks for
-- the content on its own).
function M.reset_session()
  local t = thunder()
  if t and (M._latched or M._staged) then pcall(t.ensure_content, false) end
  if t then pcall(t.reset_session) end
  M._flag_written, M._latched, M._step_at = nil, false, nil
  M._round, M._round_level, M._staged = nil, nil, false
  M._errors = {}
end

-- The first "1" of a session: the content once, then hero_select again so the
-- host sees this side's content id (items 11, 12).
local function latch(t, resend)
  M._latched = true
  local ok, loaded = pcall(t.ensure_content, true)
  loaded = ok and loaded == true
  log.info("Lobby thunder on: content %s", loaded and "ready" or "not ready")
  if loaded and type(resend) == "function" then
    local rok, err = pcall(resend)
    if not rok then error_once("resend", "Thunder hero_select resend failed: %s",
      blank_paths(err)) end
  end
end

-- Once a frame in a session, out of a level (the lobby to level point). The
-- host writes its flag on change (a failed write is tried again next step);
-- a member reads the host's until the first exact "1". `tr` is the transport
-- (set_lobby_data / get_lobby_data), `resend` sends this side's hero_select.
function M.step(is_host, tr, now, resend)
  if type(now) ~= "number" then return end
  local at = M._step_at
  if at and now >= at and now - at < M.STEP_S then return end
  M._step_at = now
  if M._latched and not is_host then return end
  local t = thunder()
  if not t or type(tr) ~= "table" then return end
  local flag
  if is_host then
    local ok, on = pcall(t.lobby_has_thunder)
    flag = (ok and on == true) and M.FLAG_ON or M.FLAG_OFF
    if flag ~= M._flag_written and type(tr.set_lobby_data) == "function" then
      local wok, wrote = pcall(tr.set_lobby_data, M.FLAG_KEY, flag)
      if wok and wrote == true then
        M._flag_written = flag
        log.debug("Lobby thunder flag written: %s", flag)
      end
    end
  elseif type(tr.get_lobby_data) == "function" then
    local ok, v = pcall(tr.get_lobby_data, M.FLAG_KEY)
    flag = ok and v or nil
  end
  -- item 10: only the exact literal is on. A member also goes on from its
  -- own view of the lobby (item 11's mount_wanted: the peers' hero_select),
  -- which is all it has on loopback or a direct join (no lobby data).
  local on = flag == M.FLAG_ON
  if not on and not is_host then
    local ok, wanted = pcall(t.mount_wanted)
    on = ok and wanted == true
  end
  if on and not M._latched then latch(t, resend) end
end

-- One stage value per round id on this side (item 8): the same start again
-- sets nothing; a start with no round id, or a new value for the same round
-- (the host clicked again after its lobby changed), sets it.
local function set_stage(t, lvl, round)
  if round ~= nil and round == M._round and lvl == M._round_level then return false end
  M._round, M._round_level = round, lvl
  M._staged = true
  local ok, err = pcall(t.set_session_level, lvl)
  if not ok then error_once("stage", "Stage thunder not set: %s", blank_paths(err)) end
  return ok
end

-- Host, at its own start (and on any start_battle it queues): overwrites
-- thunder_level with its lobby_level() (items 6, 9; nil = absent) and fixes
-- its own stage before the level loads. Returns the level or nil.
function M.stamp_start(cmd_data, is_host)
  if type(cmd_data) ~= "table" then return nil end
  cmd_data.thunder_level = nil
  if not is_host then return nil end
  local t = thunder()
  if not t then return nil end
  local ok, lvl = pcall(t.lobby_level)
  if not ok then
    error_once("lobby", "Lobby thunder level failed: %s", blank_paths(lvl))
    lvl = nil
  end
  cmd_data.thunder_level = lvl
  set_stage(t, lvl, cmd_data.round_id)
  return lvl
end

-- Client, from command_exec's start_battle handler once the start passed its
-- checks: the host's value, raw (item 7; set_session_level validates). Only
-- from the host pid, never on the host.
function M.apply_start(cmd_data, from_pid, is_host)
  if is_host or from_pid ~= M.HOST_PID or type(cmd_data) ~= "table" then return false end
  local t = thunder()
  if not t then return false end
  return set_stage(t, cmd_data.thunder_level, cmd_data.round_id)
end

return M
