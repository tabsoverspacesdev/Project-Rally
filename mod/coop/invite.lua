-- mod/coop/invite.lua — the launcher's invite ticket, game side (TASK-319
-- step 3; docs/design/steam-friends-invites.md R2 steps 2 and 4, R4)
--
--   read     as soon as love.load sets KR1's save folder (setIdentity), the
--            ticket mp_invite.txt in that folder (love.filesystem, the
--            game's own folder) is read once: at most MAX_BYTES, parsed
--            strictly, never run, no path taken from it. Whatever it holds
--            (but the used line) is overwritten with USED before anything
--            acts on it: used once. A ticket that can't be marked used is
--            ignored (fail closed). A good one under MAX_AGE_S old logs
--            "invite ticket role=<role> age <s>"; any other gives one
--            "invite ticket ignored: <why>" line.
--   frame    the same setIdentity call wraps love.update once: each frame
--            runs mod/coop/presence.lua's step, then a pending arrival.
--   arrival  once a frame while a good ticket is pending:
--            the slots screen picks the co-op save (slot 9, the CO-OP
--            tablet's own path), the map settles, then the ticket's friend
--            tag is resolved against the current Steam friend list (exactly
--            one friend, or the ticket is ignored) and the lobby opens:
--              host  admission set (invited, or friends with open=1) for
--                    that friend, then lobby.start_hosting
--              join  lobby.submit_join with the friend's Steam ID, which
--                    is transport.join_direct
--   failure  a join with no answer (transport error, or HANDSHAKE_TIMEOUT
--            plus JOIN_GRACE_S) shows FAIL_TEXT on the join panel's error
--            line and FAIL_DETAIL on its status line, else through
--            lobby.show_message; a version refusal keeps the lobby's own
--            TASK-258 message. A host ticket that can't start shows
--            HOST_FAIL_TEXT through lobby.show_message. Where show_message
--            returns false (another lobby view) the overlay notice shows it.
--            Every message is at most MESSAGE_MAX characters. A stale or bad
--            ticket and a join tag that is no current friend show nothing.
--
-- Step 2 interface used here (network-engineer, mod/net/transport.lua):
--   transport.resolve_friend_tag(tag) -> steam_id_str, or nil
--   transport.set_admission(mode, steam_ids) -> true; mode "invited" or
--     "friends", applied by the next host_game
--   transport.clear_admission() drops one no host_game took (optional)
-- Without the first two no ticket acts (fail closed).
--
-- No Steam id, tag, name or path is ever logged (hop.lua's rules); logs give
-- the role, the age and counts only. Nothing is deleted. An autotest run
-- reads and logs the ticket but leaves the arrival to its own runner.

local M = {}

local log = require("mod.logger").get("INVITE")

M.TICKET = "mp_invite.txt"     -- in KR1's own save folder
M.USED = "mp_invite used\n"    -- a used-up ticket (the whole file)
M.MAX_BYTES = 128              -- larger is refused unread
M.MAX_AGE_S = 120
M.MAX_TIME_DIGITS = 12
M.TAG_LEN = 8                  -- lowercase hex
M.STEAM_ID_LEN = 17
M.GAME = "kr1"                 -- co-op invites are KR1 only
M.SAVE_FOLDER = "kingdom_rush"
M.MAP_SETTLE_FRAMES = 60       -- as the autotest runner lets the map finish init
M.ARRIVAL_MAX_S = 300          -- a taken ticket that hasn't reached the map by then is dropped
M.JOIN_GRACE_S = 5             -- past transport.HANDSHAKE_TIMEOUT
M.DEFAULT_HANDSHAKE_S = 30

-- The join panel's error label is one 12 pt line, and lobby.show_message
-- takes one line too: every text stays within MESSAGE_MAX (the lobby's own
-- error clip).
M.MESSAGE_MAX = 40
M.ERROR_MAX = M.MESSAGE_MAX
M.FAIL_TEXT = "Couldn't reach your friend."
M.FAIL_DETAIL = "Ask your friend for their code instead."
M.HOST_FAIL_TEXT = "The invite game didn't start."

M.pending = nil    -- {role, tag, open, started, stage, picked, map_frames, join_at}
M._checked = false -- the ticket was read (once per start)
M.autotest = false
M._retry_sid = nil -- the friend of the last invite join (try_again)
M._retry_armed = false -- a failure message was shown and not yet retried

-- role, tag, open, time from a ticket's text; nil, why otherwise. Strict:
-- the exact five lines the launcher writes, size checked before any match.
function M.parse(text)
  if type(text) ~= "string" then return nil, "malformed" end
  if #text > M.MAX_BYTES then return nil, "oversized" end
  if text == M.USED then return nil, "used" end
  local role, tag, open, t = text:match(
    "^mp_invite 1\nrole=(%l+)\nfriend=([0-9a-f]+)\nopen=([01])\ntime=(%d+)\n$")
  if not role or #tag ~= M.TAG_LEN or #t > M.MAX_TIME_DIGITS then
    return nil, "malformed"
  end
  if role ~= "host" and role ~= "join" then return nil, "unknown role" end
  return { role = role, tag = tag, open = open == "1", time = tonumber(t) }
end

local function own_game()
  return require("mod.coop.game_profile").game()
end

-- Reads the ticket once this game's save folder is KR1's. now: os.time()
-- (tests pass their own). Returns why nothing was taken, or nil.
function M.read(now)
  if M._checked then return "checked" end
  local fs = love and love.filesystem
  if type(fs) ~= "table" or type(fs.getSaveDirectory) ~= "function" then return "no fs" end
  if own_game() ~= M.GAME then
    M._checked = true
    return "not kr1"
  end
  local save = fs.getSaveDirectory()
  local leaf = type(save) == "string" and save:match("([^/\\]+)$") or nil
  if not leaf or leaf:lower() ~= M.SAVE_FOLDER then return "save folder not set" end
  M._checked = true
  now = now or os.time()
  local ok_e, there = pcall(fs.exists, M.TICKET)
  if not (ok_e and there) then return "none" end
  -- S319-1 (S308-M5): only the save folder's own file, never one that an
  -- add-on or the exe ships at the same name (it is neither read nor written).
  local ok_d, real = pcall(fs.getRealDirectory, M.TICKET)
  if not ok_d or type(real) ~= "string" or real ~= save then
    log.info("invite ticket ignored: not in the save folder")
    return "not in the save folder"
  end
  local ok_r, text = pcall(fs.read, M.TICKET, M.MAX_BYTES + 1)
  if ok_r and text == M.USED then return "used" end
  local t, why = nil, "unreadable"
  if ok_r and type(text) == "string" then t, why = M.parse(text) end
  local age = t and (now - t.time)
  if t and age < 0 then t, why = nil, "from the future" end
  if t and age > M.MAX_AGE_S then t, why = nil, "too old" end
  local ok_w, wrote = pcall(fs.write, M.TICKET, M.USED)
  if not t then
    log.info("invite ticket ignored: %s", why)
    return why
  end
  if not (ok_w and wrote) then
    log.error("invite ticket role=%s not marked used: ignored", t.role)
    return "not marked used"
  end
  log.info("invite ticket role=%s age %d", t.role, age)
  if M.autotest then
    log.info("invite arrival left to the autotest")
    return "autotest"
  end
  M.pending = { role = t.role, tag = t.tag, open = t.open, started = now,
    stage = "slots", picked = false, map_frames = 0 }
  return nil
end

-- The overlay's short notice line (the M key's "Use the CO-OP save" message
-- uses the same two fields).
local function notice(text)
  rawset(_G, "_mp_last_ping", text)
  rawset(_G, "_mp_last_ping_frame", rawget(_G, "_mp_frame") or 0)
end

-- One line through the lobby's own message (lobby.show_message, which opens
-- the lobby menu and returns false in another view or for no text); the
-- notice only when it isn't shown there. Never throws.
local function show_message(text)
  local lobby = package.loaded["mod.ui.lobby"]
  local shown = false
  if type(lobby) == "table" and type(lobby.show_message) == "function" then
    local ok, r = pcall(lobby.show_message, text)
    if not ok then log.error("invite message not shown") end
    shown = ok and r == true
  end
  if not shown then notice(text) end
end

local function drop(why)
  M.pending = nil
  log.info("invite arrival dropped: %s", why)
end

-- The friend's Steam ID for tag through step 2's resolver, or nil. Only a
-- 17-digit 7656... id is taken (lobby.submit_join's direct connect shape).
local function resolve(transport, tag)
  if type(transport.resolve_friend_tag) ~= "function" then return nil end
  local ok, sid = pcall(transport.resolve_friend_tag, tag)
  if not ok or type(sid) ~= "string" or #sid ~= M.STEAM_ID_LEN
      or not sid:match("^7656%d+$") then
    return nil
  end
  return sid
end

local function set_admission(transport, mode, sid)
  if type(transport.set_admission) ~= "function" then return false end
  local ok, set = pcall(transport.set_admission, mode, { sid })
  return ok and set == true
end

-- Drops a set_admission that no host_game took (step 2's clear_admission),
-- so a later manual host isn't invite only. Skipped when it is missing.
local function clear_admission(transport)
  if type(transport.clear_admission) ~= "function" then return end
  if not pcall(transport.clear_admission) then log.error("invite admission not cleared") end
end

-- The lobby's join panel, then a direct connect to sid. The input field is
-- emptied again at once, on every path (S319-3), so the id is never on
-- screen; a throw from submit_join is raised again after that.
local function start_join(lobby, sid, now)
  if lobby.state == "HIDDEN" then lobby.show() end
  lobby.start_joining()
  lobby.input_lobby_id = sid
  local ok, err = pcall(lobby.submit_join)
  lobby.input_lobby_id = ""
  if not ok then error(err, 0) end
  M._retry_sid = sid
  M.pending = { role = "join", stage = "joining", join_at = now }
end

local function on_map(p, now)
  local transport = require("mod.net.transport")
  local lobby = require("mod.ui.lobby")
  if lobby.state ~= "HIDDEN" or transport.is_connected() then
    return drop("the lobby is already open")
  end
  local sid = resolve(transport, p.tag)
  if not sid then
    M.pending = nil
    log.info("invite ticket ignored: not exactly one current friend")
    if p.role == "host" then show_message(M.HOST_FAIL_TEXT) end
    return
  end
  if p.role == "join" then
    log.info("invite join: direct connect")
    return start_join(lobby, sid, now)
  end
  local mode = p.open and "friends" or "invited"
  if not set_admission(transport, mode, sid) then
    M.pending = nil
    log.error("invite host not started: admission not set")
    clear_admission(transport)
    show_message(M.HOST_FAIL_TEXT)
    return
  end
  M.pending = nil
  log.info("invite host: hosting (%s)", mode)
  -- The armed mode is for this host_game only: if start_hosting stopped
  -- before it (no lobby window, no dependencies), it is cleared.
  local ok = pcall(function()
    lobby.show()
    lobby.start_hosting()
  end)
  if not ok or transport.mode ~= "host" then
    log.error("invite host not started: the lobby did not host")
    clear_admission(transport)
    show_message(M.HOST_FAIL_TEXT)
  end
end

local function watch_join(p, now)
  local transport = require("mod.net.transport")
  local lobby = require("mod.ui.lobby")
  if transport.is_connected() then
    M.pending = nil
    log.info("invite join: connected")
    return
  end
  local ok_v, refusal = pcall(transport.get_version_refusal)
  if ok_v and refusal then
    M.pending = nil
    log.info("invite join: refused by version check")
    return
  end
  local wait = (tonumber(transport.HANDSHAKE_TIMEOUT) or M.DEFAULT_HANDSHAKE_S) + M.JOIN_GRACE_S
  local failed = transport.get_state() == "error"
    or (type(lobby.error_message) == "string" and lobby.error_message ~= "")
    or now - p.join_at > wait or now < p.join_at
  if not failed then return end
  M.pending = nil
  log.info("invite join: no answer, message shown")
  M._retry_armed = true
  if lobby.state ~= "JOINING" then return show_message(M.FAIL_TEXT) end
  lobby.error_message = M.FAIL_TEXT
  if lobby.error_label then lobby.error_label.text = M.FAIL_TEXT end
  lobby.status_message = M.FAIL_DETAIL
  -- The status label is built by the hosting view; the join panel shows it
  -- only when it is a child of the panel. Otherwise the lobby's message.
  local label = lobby.status_label
  if type(label) == "table" and lobby.panel ~= nil and label.parent == lobby.panel then
    label.text = M.FAIL_DETAIL
  else
    show_message(M.FAIL_DETAIL)
  end
end

local function step(p, now)
  if p.stage == "joining" then return watch_join(p, now) end
  if now - p.started > M.ARRIVAL_MAX_S or now < p.started then
    return drop("the map was not reached")
  end
  local d = package.loaded["director"]
  local ai = type(d) == "table" and d.active_item or nil
  if type(ai) ~= "table" or d.next_item_name ~= nil then return end
  local ss = require("mod.coop.save_sync")
  if ai.item_name == "slots" and ai.window and type(ai.handle_slot_button) == "function" then
    if p.picked then return end
    if ss.is_joiner_session() then return drop("a joined session is still open") end
    p.picked = true
    pcall(ss.install_slot_check)
    local mp_slot = package.loaded["mod.ui.mp_slot"]
    if type(mp_slot) == "table" then mp_slot._picked = true end
    log.info("invite: co-op save picked (slot %d)", ss.COOP_SLOT_IDX)
    ai:handle_slot_button(ss.COOP_SLOT_IDX)
  elseif ai.item_name == "map" then
    if not ss.is_on_coop_slot() then return drop("not on the co-op save") end
    p.map_frames = p.map_frames + 1
    if p.map_frames < M.MAP_SETTLE_FRAMES then return end
    on_map(p, now)
  end
end

-- Once a frame while an arrival is pending. Never throws; a failed step
-- ends the arrival with one fixed line.
function M.update(now)
  local p = M.pending
  if not p then return end
  local ok = pcall(step, p, now or os.time())
  if not ok then
    M.pending = nil
    log.error("invite arrival stopped: step failed")
    if p.role == "host" then
      local transport = package.loaded["mod.net.transport"]
      if type(transport) == "table" then clear_admission(transport) end
    end
  end
end

-- The join again, to the same friend. For a Try again button's click
-- handler only, never a timer, an update or a toast (S308-M6, S319-4); and
-- one try per failure message shown, whoever calls it. True when a join
-- started.
function M.try_again(now)
  local sid = M._retry_sid
  if not sid or M.pending or not M._retry_armed then return false end
  M._retry_armed = false   -- S319-4: one try per failure shown
  local ok = pcall(function()
    if require("mod.net.transport").is_connected() then error("connected") end
    log.info("invite join: try again")
    start_join(require("mod.ui.lobby"), sid, now or os.time())
  end)
  return ok
end

-- The frame hook for the arrival and for mod/coop/presence.lua (its step
-- never throws).
local function wrap_update()
  if love._mp_invite_original_update then return end
  if type(love.update) ~= "function" then
    if M.pending then
      M.pending = nil
      log.error("invite arrival not started: no love.update")
    end
    return
  end
  local presence = require("mod.coop.presence")
  presence.install_quit()
  love._mp_invite_original_update = love.update
  love.update = function(...)
    love._mp_invite_original_update(...)
    presence.step()
    if M.pending then M.update() end
  end
end

-- At mod start (before love.load): read the ticket right after the game
-- sets its save folder. opts.autotest: log the ticket, act on nothing.
function M.install(opts)
  M.autotest = type(opts) == "table" and opts.autotest == true
  local fs = love and love.filesystem
  if type(fs) ~= "table" or type(fs.setIdentity) ~= "function" then return false end
  if fs._mp_invite_original_setIdentity then return true end
  fs._mp_invite_original_setIdentity = fs.setIdentity
  fs.setIdentity = function(...)
    local result = { fs._mp_invite_original_setIdentity(...) }
    if not M._checked then
      if not pcall(M.read) then log.error("invite ticket check failed") end
    end
    if not love._mp_invite_original_update and not pcall(wrap_update) then
      M.pending = nil
      log.error("invite frame hook not installed")
    end
    return unpack(result)
  end
  return true
end

return M
