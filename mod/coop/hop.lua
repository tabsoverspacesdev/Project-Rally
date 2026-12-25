-- mod/coop/hop.lua — the cross-game hop, first step (TASK-288)
--
-- Route A of docs/research/cross-game-map.md: each game is its own exe, so
-- going from one game to another is a ticket, a Steam launch and a quit.
--   leave(to)  this game writes a short ticket to its own save folder
--              (love.filesystem, the game's write folder), opens
--              steam://rungameid/<to's app id> and quits through
--              director:quit().
--   arrival    as soon as love.load sets this game's save folder
--              (setIdentity), the mod reads (only reads) the tickets in its
--              sibling save folders, the other games' own folders. A ticket
--              for this game under MAX_AGE_S old logs
--              "ticket <from>-><to> age <s>". One that is too old, ahead of
--              the clock, malformed, oversized, names an unknown game or
--              does not match its folder is ignored with one line. Either
--              way the ticket is recorded in this game's own SEEN file
--              (love.filesystem), and a recorded ticket is skipped without a
--              line: used once, logged once. A ticket that can't be recorded
--              counts as used (fail closed). A used ticket (the line USED) is
--              skipped; a ticket for a third game is left alone.
--   cleanup    at the same point, this game's own ticket, once the
--              destination's SEEN file records it or once it is stale, is
--              overwritten with USED (love.filesystem, own folder). A file
--              there that is no ticket of this game's is left as it is.
-- No game ever writes another game's folder (security S288-1/2: a write
-- there follows links out of it), and nothing is ever deleted (the owner's
-- standing rule). The ticket holds the two games and the time, nothing
-- else: no Steam ids, no names, no paths. Logs name games only, never a
-- folder path (it holds the player's Windows name). Co-op reconnect after
-- the hop is the next step, not this one.
--
-- TASK-297, the Onward check (docs/design/full-game-vision.md H0 / H0a;
-- security: the TASK-297 H0a review's findings):
--   marker     right after the arrival check, this game writes
--              mp_coop_build.txt to its own save folder: its build id and the
--              byte size of its own exe, one love.filesystem.write in place
--              (R4). No build id or no readable exe size: no marker (R8).
--   check      for a destination game: owned (Steam), installed (Steam), its
--              marker in its own save folder (read only, read_capped, strict:
--              R2), the same build id, and its exe's size equal to the
--              marker's (read once per screen open and again only when the
--              marker text changes: R11; drive-letter paths only: R3). The
--              first that fails gives the code; any error is "needs co-op".
--   screen     open_onward(to) shows lobby.show_hop, rechecks every
--              RECHECK_S (onward_update, once a frame from main_hook), hands
--              the code to net/hop_status and refreshes the panel with
--              lobby.update_hop. BACK or Esc closes it (hop_status.close).
-- The build id and the sizes are only compared: never shown or logged. One
-- line per game per change of result (R6). Paths and io / write error text
-- are never logged (R8). Names come from the transport, then
-- hop_panel.safe_name.

local M = {}

local log = require("mod.logger").get("HOP")

M.TICKET = "mp_hop.txt"        -- in the writer's own save folder
M.SEEN = "mp_hop_seen.txt"     -- in the reader's own save folder
M.MAX_AGE_S = 120              -- older tickets are ignored
M.MAX_BYTES = 128              -- a ticket is about 50 bytes; larger is refused unread
M.MAX_SEEN_BYTES = 256         -- three lines of about 20 bytes
M.MAX_TIME_DIGITS = 12
M.HEADER = "mp_hop 1"
M.USED = "mp_hop used\n"       -- a used-up ticket (the whole file)

-- KR_GAME -> Steam app id, save folder (version.identity) and exe name in
-- its Steam install folder; the same table as tools/test/rig.py GAMES.
M.GAMES = {
  kr1 = { app = 246420, folder = "kingdom_rush", exe = "Kingdom Rush.exe" },
  kr2 = { app = 458710, folder = "kingdom_rush_frontiers", exe = "Kingdom Rush Frontiers.exe" },
  kr3 = { app = 816340, folder = "kingdom_rush_origins", exe = "Kingdom Rush Origins.exe" },
}

-- TASK-297 co-op marker (H0a): exactly MARKER_HEADER, b=<12 hex>, size=<1-12
-- digits>, or the single MARKER_NONE line after an uninstall.
M.MARKER = "mp_coop_build.txt"
M.MARKER_MAX = 64
M.MARKER_NONE = "mp_coop_build none\n"
M.BUILD_LEN = 12
M.MAX_SIZE_DIGITS = 12
M.RECHECK_S = 5                -- the Onward screen's own check (H0)
M.REBUILD_MIN_S = 1            -- a code change rebuilds the panel at most this often
M.ORDER = { "kr1", "kr2", "kr3" }

local HASH_MOD = 2147483647    -- key of an unparsed ticket: a hash mod 2^31 - 1
local HASH_MUL = 31

M.arrival = nil    -- {from, to, age} once a ticket for this game was taken
M._checked = false -- the sibling folders were read (once per start)
M._left = false    -- leave() started the hop

local function own_game()
  return require("mod.coop.game_profile").game()
end

-- The ticket's text for a hop from -> to written at time t (os.time()).
function M.ticket_text(from, to, t)
  return string.format("%s\nfrom=%s\nto=%s\ntime=%d\n", M.HEADER, from, to, t)
end

-- {from, to, time} or nil, why. Strict: the exact four lines leave() writes.
function M.parse(text)
  if type(text) ~= "string" then return nil, "malformed" end
  if #text > M.MAX_BYTES then return nil, "oversized" end
  if text == M.USED then return nil, "used" end
  local from, to, t = text:match("^mp_hop 1\nfrom=(%w+)\nto=(%w+)\ntime=(%d+)\n$")
  if not from or #from > 8 or #to > 8 or #t > M.MAX_TIME_DIGITS then
    return nil, "malformed"
  end
  if not M.GAMES[from] or not M.GAMES[to] then return nil, "unknown game" end
  if from == to then return nil, "malformed" end
  return { from = from, to = to, time = tonumber(t) }
end

-- SEEN text -> {[game] = key}: one line "<game> <key>" per source game.
function M.parse_seen(text)
  local seen = {}
  if type(text) ~= "string" then return seen end
  for game, key in text:gmatch("(kr%d) ([%w%-]+)\n") do
    if M.GAMES[game] and #key <= 24 then seen[game] = key end
  end
  return seen
end

local function seen_text(seen)
  local out = {}
  for _, game in ipairs(M.ORDER) do
    if seen[game] then out[#out + 1] = game .. " " .. seen[game] .. "\n" end
  end
  return table.concat(out)
end

-- What SEEN keeps for a ticket: "t<time>" for one that parses, else its
-- size and a hash of its bytes (an oversized one: its size only).
local function ticket_key(text, size, t)
  if t then return "t" .. t.time end
  if not text then return "o" .. size end
  local h = 0
  for i = 1, #text do h = (h * HASH_MUL + text:byte(i)) % HASH_MOD end
  return "x" .. #text .. "-" .. h
end

-- Read at most max bytes of a file outside love.filesystem (a sibling
-- folder): text, size; nil, size when larger than max; nil when absent.
local function read_capped(path, max)
  local f = io.open(path, "rb")
  if not f then return nil end
  local size = f:seek("end")
  local text = nil
  if size and size <= max then
    f:seek("set")
    text = f:read(size) or ""
  end
  f:close()
  return text, size or -1
end

-- This game's own SEEN file through love.filesystem ({} when absent).
local function read_own_seen(fs)
  local ok, text = pcall(fs.read, M.SEEN, M.MAX_SEEN_BYTES)
  return M.parse_seen(ok and text or nil)
end

-- One sibling folder's ticket: game is the folder's own game, me this one.
-- Never writes the sibling folder. Returns nothing.
local function check_ticket(fs, path, game, me, now, seen)
  local text, size = read_capped(path, M.MAX_BYTES)
  if not size then return end
  local t, why = nil, "oversized"
  if text then t, why = M.parse(text) end
  if why == "used" then return end      -- used up: no line
  if t and t.from ~= game then t, why = nil, "malformed" end
  if t and t.to ~= me then return end   -- a third game's ticket: not ours
  local key = ticket_key(text, size, t)
  if seen[game] == key then return end  -- recorded at an earlier start
  local age = t and (now - t.time)
  if t and age < 0 then t, why = nil, "time ahead of this clock" end
  if t and age > M.MAX_AGE_S then t, why = nil, string.format("too old (age %d s)", age) end
  seen[game] = key
  local ok, wrote = pcall(fs.write, M.SEEN, seen_text(seen))
  local recorded = ok and wrote
  if not t then
    log.info("ticket in the %s folder ignored: %s", game, why)
    return
  end
  if not recorded then
    -- S288-3: a ticket that can't be marked used could be taken again.
    log.error("ticket %s->%s not recorded as used: ignored", t.from, t.to)
    return
  end
  log.info("ticket %s->%s age %d", t.from, t.to, age)
  M.arrival = { from = t.from, to = t.to, age = age }
end

-- This game's own ticket from an earlier hop: overwritten with USED (own
-- folder, love.filesystem) once it is stale or recorded in the
-- destination's SEEN file (read only). Anything else there is left alone.
local function clean_own(fs, parent, me, now)
  local ok, text = pcall(fs.read, M.TICKET, M.MAX_BYTES + 1)
  if not ok or type(text) ~= "string" or text == M.USED then return end
  local t = M.parse(text)
  if not t or t.from ~= me then return end
  local why = nil
  if now - t.time > M.MAX_AGE_S or now < t.time then
    why = "stale"
  else
    local dest = parent .. "/" .. M.GAMES[t.to].folder .. "/" .. M.SEEN
    local seen = M.parse_seen((read_capped(dest, M.MAX_SEEN_BYTES)))
    if seen[me] == "t" .. t.time then why = "used" end
  end
  if not why then return end            -- not taken yet and still fresh
  local ok_w, wrote = pcall(fs.write, M.TICKET, M.USED)
  if ok_w and wrote then
    log.info("own ticket to %s cleared: %s", t.to, why)
  else
    log.error("own ticket not cleared (%s)", why)
  end
end

-- Read the sibling folders' tickets once this game's save folder is set.
-- now: os.time() (tests pass their own). Returns why it did nothing, or nil.
function M.arrive(now)
  if M._checked then return "checked" end
  local fs = love and love.filesystem
  if type(fs) ~= "table" or type(fs.getSaveDirectory) ~= "function" then return "no fs" end
  local me = own_game()
  local mine = M.GAMES[me]
  if not mine then return "unknown game" end
  local save = fs.getSaveDirectory()
  if type(save) ~= "string" then return "save folder not set" end
  local parent, leaf = save:match("^(.*)[/\\]([^/\\]+)$")
  if not parent or leaf:lower() ~= mine.folder then return "save folder not set" end
  M._checked = true
  now = now or os.time()
  -- io.open takes the path in the ANSI code page, love the UTF-8 one: on a
  -- Windows name outside that code page no sibling ticket can be read.
  if parent:find("[\128-\255]") then
    log.info("save path not ASCII: other games' tickets may not be found")
  end
  local seen = read_own_seen(fs)
  for _, game in ipairs(M.ORDER) do
    if game ~= me then
      check_ticket(fs, parent .. "/" .. M.GAMES[game].folder .. "/" .. M.TICKET, game, me,
        now, seen)
    end
  end
  clean_own(fs, parent, me, now)
  return nil
end

-- At mod start (before love.load): read the tickets right after the game
-- sets its save folder (main.lua love.load: setIdentity(version.identity)).
function M.install()
  local fs = love and love.filesystem
  if type(fs) ~= "table" or type(fs.setIdentity) ~= "function" then return false end
  if fs._mp_hop_original_setIdentity then return true end
  fs._mp_hop_original_setIdentity = fs.setIdentity
  fs.setIdentity = function(...)
    local result = { fs._mp_hop_original_setIdentity(...) }
    if not M._checked then
      local ok, err = pcall(M.arrive)
      if not ok then log.error("ticket check failed: %s", tostring(err)) end
    end
    -- TASK-297: the marker goes only into this game's own folder, once
    -- arrive() has seen that the save folder is set to it.
    if M._checked and not M._marker_done then
      M._marker_done = true
      if not pcall(M.write_marker) then log.error("co-op marker not written: step failed") end
    end
    return unpack(result)
  end
  return true
end

-- Hop to game to: ticket, Steam launch, quit. true when the hop started
-- (the game is quitting); false, why when nothing was launched (the ticket
-- is taken back, overwritten with USED, and the caller quits or plays on as
-- it would).
function M.leave(to)
  if M._left then return true end
  local from = own_game()
  local dest = M.GAMES[to]
  if not dest or to == from or not M.GAMES[from] then
    log.error("hop %s->%s refused: unknown or own game", tostring(from), tostring(to))
    return false, "unknown or own game"
  end
  local fs = love and love.filesystem
  local ok, wrote = pcall(fs.write, M.TICKET, M.ticket_text(from, to, os.time()))
  if not (ok and wrote) then
    log.error("hop %s->%s: ticket not written", from, to)
    return false, "ticket not written"
  end
  local url = "steam://rungameid/" .. dest.app
  local ok_u, opened = pcall(love.system.openURL, url)
  if not (ok_u and opened) then
    log.error("hop %s->%s: %s not opened", from, to, url)
    pcall(fs.write, M.TICKET, M.USED)
    return false, "url not opened"
  end
  M._left = true
  log.info("hop %s->%s: ticket written, %s opened, quitting", from, to, url)
  local quit = pcall(function()
    local director = package.loaded["director"]
    if type(director) == "table" and director.quit then
      director:quit()
    else
      love.event.quit()
    end
  end)
  if not quit then pcall(love.event.quit) end
  return true
end

--------------------------------------------------------------------------------
-- TASK-297: the co-op marker and the Onward check
--------------------------------------------------------------------------------

M._marker_done = false -- the marker step ran this start
M._onward = nil        -- the open Onward screen: {to, opts, cache, next_at, key}
M._coop_word = {}      -- game -> the result word last logged (R6)

local NEEDS_COOP_CODE = 3  -- hop_status.CODE.NEEDS_COOP, when that can't be loaded

local function valid_build(b)
  return type(b) == "string" and #b == M.BUILD_LEN and b:match("^[0-9a-f]+$") ~= nil
end

-- This build's id from mod/version.lua (the injector and the launcher write
-- it), or nil when there is none or it has a bad shape.
local function own_build()
  local ok, v = pcall(require, "mod.version")
  local b = ok and type(v) == "table" and v.b or nil
  if valid_build(b) then return b end
  return nil
end

-- A file's byte size (more than 0), or nil. Opened read-only and closed on
-- every path. Neither the path nor any io message is ever logged (R8).
local function file_size(path)
  if type(path) ~= "string" then return nil end
  local f = io.open(path, "rb")
  if not f then return nil end
  local ok, size = pcall(f.seek, f, "end")
  f:close()
  if ok and type(size) == "number" and size > 0 then return size end
  return nil
end

-- The marker's text for build id b and exe size.
function M.marker_text(b, size)
  return string.format("mp_coop_build 1\nb=%s\nsize=%.0f\n", b, size)
end

-- b, size from a marker's text; nil, why ("missing" for the none line, else
-- "bad"). Strict (R2): exactly the three lines marker_text writes.
function M.parse_marker(text)
  if type(text) ~= "string" or #text > M.MARKER_MAX then return nil, "bad" end
  if text == M.MARKER_NONE then return nil, "missing" end
  local b, size = text:match("^mp_coop_build 1\nb=([0-9a-f]+)\nsize=([0-9]+)\n$")
  if not b or #b ~= M.BUILD_LEN or #size > M.MAX_SIZE_DIGITS then return nil, "bad" end
  return b, tonumber(size)
end

-- This game's own marker: own save folder, one write in place (R4). With no
-- build id or no readable size of its own exe nothing is written (R8).
-- Returns why it wrote nothing, or nil.
function M.write_marker()
  local fs = love and love.filesystem
  if type(fs) ~= "table" or type(fs.write) ~= "function"
      or type(fs.getSource) ~= "function" then
    return "no fs"
  end
  local b = own_build()
  if not b then
    log.info("co-op marker not written: no build id")
    return "no build"
  end
  local ok, src = pcall(fs.getSource)
  local size = ok and file_size(src) or nil
  if not size then
    log.error("co-op marker not written: own exe size unreadable")
    return "no size"
  end
  local ok_w, wrote = pcall(fs.write, M.MARKER, M.marker_text(b, size))
  if not (ok_w and wrote) then
    log.error("co-op marker not written")
    return "not written"
  end
  log.info("co-op marker written")
  return nil
end

-- The folder holding every game's save folder, or nil until this game's
-- own save folder is set (the same check arrive() makes).
local function saves_parent()
  local fs = love and love.filesystem
  if type(fs) ~= "table" or type(fs.getSaveDirectory) ~= "function" then return nil end
  local mine = M.GAMES[own_game()]
  local save = fs.getSaveDirectory()
  if not mine or type(save) ~= "string" then return nil end
  local parent, leaf = save:match("^(.*)[/\\]([^/\\]+)$")
  if not parent or leaf:lower() ~= mine.folder then return nil end
  return parent
end

-- The size of game key's exe in its Steam install folder, or nil. Only a
-- drive-letter path with no ".." or control character (R3: a UNC path would
-- send the player's Windows credentials to that server; transport checks the
-- same). The exe name is GAMES', never from a file or a packet.
local function dest_exe_size(transport, key)
  local dir = transport.game_install_dir(key)
  if type(dir) ~= "string" or not dir:match("^[A-Za-z]:[\\/]")
      or dir:find("..", 1, true) or dir:find("%c") then
    return nil
  end
  if not dir:match("[\\/]$") then dir = dir .. "\\" end
  return file_size(dir .. M.GAMES[key].exe)
end

-- H0a, in order: owned, installed, marker, build, exe size. C: hop_status.CODE.
local function check_game_raw(key, cache, C, transport)
  if not transport.owns_game(key) then return C.NOT_OWNED, "not owned" end
  if not transport.game_installed(key) then return C.NOT_INSTALLED, "not installed" end
  -- The sibling folder through raw io, as tickets (S290-1). io.open takes the
  -- ANSI code page: a Windows name outside it reads as missing, which fails
  -- closed (accepted, R2).
  local parent = saves_parent()
  if not parent then return C.NEEDS_COOP, "missing" end
  local path = parent .. "/" .. M.GAMES[key].folder .. "/" .. M.MARKER
  local text, size = read_capped(path, M.MARKER_MAX)
  if not size then return C.NEEDS_COOP, "missing" end
  local b, exe_size = M.parse_marker(text)
  if not b then return C.NEEDS_COOP, exe_size end
  if b ~= own_build() then return C.OTHER_BUILD, "other build" end
  -- R11: the exe is read once per screen open, again only when the marker changes.
  if cache.marker ~= text then
    cache.marker = text
    cache.exe_size = dest_exe_size(transport, key) or false
  end
  if cache.exe_size ~= exe_size then return C.NEEDS_COOP, "stale" end
  return C.OK, "ok"
end

-- code, word for destination game key on this machine. cache: one table per
-- screen open (R11). Any error is "needs co-op" (fail closed, R2), word
-- "error", with one fixed error line per screen open (no error text: R8).
function M.check_game(key, cache)
  cache = cache or {}
  local ok, code, word = pcall(function()
    local C = require("mod.net.hop_status").CODE
    return check_game_raw(key, cache, C, require("mod.net.transport"))
  end)
  if ok and type(code) == "number" then return code, word end
  if not cache.err_logged then
    cache.err_logged = true
    log.error("coop check for %s failed: counted as needs co-op", tostring(M.GAMES[key] and key))
  end
  return NEEDS_COOP_CODE, "error"
end

-- R6: one line per game per change of result, from a fixed set of words.
local function note_result(key, word)
  if M._coop_word[key] == word then return end
  M._coop_word[key] = word
  log.info("coop %s: %s", key, word)
end

local function recheck(o, now)
  local code, word = M.check_game(o.to, o.cache)
  note_result(o.to, word)
  require("mod.net.hop_status").set_local(o.to, code)
  o.next_at = now + M.RECHECK_S
end

local function now_s()
  local timer = love and love.timer
  if type(timer) == "table" and type(timer.getTime) == "function" then
    local ok, t = pcall(timer.getTime)
    if ok and type(t) == "number" then return t end
  end
  return os.time()
end

-- Every player's code, as one string: the panel is rebuilt when it changes.
local function players_key(hs, ls)
  local parts = {}
  for _, p in ipairs(hs.players(ls)) do
    parts[#parts + 1] = p.slot .. "=" .. tostring(p.code)
  end
  return table.concat(parts, ",")
end

-- The panel's status: {to, is_host, players}, players being hop_status's
-- players() rows ({slot, me, code, owns, coop}; the panel reads code) with a
-- name added: only from the transport, then safe_name (nil: "Player <slot>").
local function onward_status(o, hs, ls)
  local transport = require("mod.net.transport")
  local safe_name = require("mod.ui.hop_panel").safe_name
  local players = {}
  for _, p in ipairs(hs.players(ls)) do
    local ok, name
    if p.me then
      ok, name = pcall(transport.get_local_name)
    else
      ok, name = pcall(transport.get_player_name, p.slot)
    end
    p.name = safe_name(ok and name or nil, p.slot)
    players[#players + 1] = p
  end
  return { to = o.to, is_host = type(ls) == "table" and ls.is_host == true, players = players }
end

-- The lobby's actions for screen o. Their errors are logged here (the
-- lobby's own pcall drops them).
local function actions_for(o)
  return {
    on_onward = function()
      local ok, err = pcall(function()
        if M._onward ~= o then return end
        log.info("onward pressed for %s", o.to)
        if o.opts.on_onward then o.opts.on_onward(o.to) end
      end)
      if not ok then log.error("onward action failed: %s", tostring(err)) end
    end,
    on_back = function()
      local ok, err = pcall(M.close_onward, o)
      if not ok then log.error("onward screen close failed: %s", tostring(err)) end
    end,
  }
end

-- The Onward screen closed (BACK, Esc, or the lobby left it): stop checking
-- and sending. o: only that screen (nil: whichever is open).
function M.close_onward(o)
  if not M._onward or (o and M._onward ~= o) then return end
  M._onward = nil
  require("mod.net.hop_status").close()
end

-- Opens the Onward screen for game to on this machine (host and joiner,
-- H0). opts.on_onward(to): the host's Onward press (the go signal, H3, is a
-- later step). Returns true when the screen is shown.
function M.open_onward(to, opts)
  if not M.GAMES[to] or to == own_game() then
    log.error("onward screen refused: unknown or own game")
    return false
  end
  if M._onward then pcall(M.close_onward) end
  local o = { to = to, opts = type(opts) == "table" and opts or {}, cache = {} }
  M._onward = o
  local ok, shown = pcall(function()
    local hs = require("mod.net.hop_status")
    local ls = require("mod.net.lockstep")
    local now = now_s()
    recheck(o, now)
    o.key = players_key(hs, ls)
    o.built_at = now
    return require("mod.ui.lobby").show_hop(onward_status(o, hs, ls), actions_for(o))
  end)
  if ok and shown then return true end
  log.error("onward screen for %s not shown", to)
  pcall(M.close_onward, o)
  return false
end

-- Once a frame (main_hook): while the Onward screen is open, rechecks this
-- machine every RECHECK_S and refreshes the panel then, or when any
-- player's code changes, at most once per REBUILD_MIN_S (S297S-1: a host
-- flipping its relay every frame can't force a rebuild every frame). Never
-- throws; one error line per screen open.
function M.onward_update(now)
  local o = M._onward
  if not o then return end
  local ok, err = pcall(function()
    local lobby = require("mod.ui.lobby")
    if lobby.state ~= "HOP" then
      M.close_onward(o)
      return
    end
    now = now or now_s()
    local hs = require("mod.net.hop_status")
    local ls = require("mod.net.lockstep")
    local due = now >= o.next_at or now < o.next_at - M.RECHECK_S
    if due then recheck(o, now) end
    local key = players_key(hs, ls)
    local spaced = now >= o.built_at + M.REBUILD_MIN_S or now < o.built_at
    if due or (key ~= o.key and spaced) then
      o.key, o.built_at = key, now
      lobby.update_hop(onward_status(o, hs, ls))
    end
  end)
  if not ok and not o.err_logged then
    o.err_logged = true
    log.error("onward recheck failed: %s", tostring(err))
  end
end

return M
