-- coop/hero_picks.lua — hero choice at a cross-game start (TASK-387c;
-- docs/design/fuse.md section 4c, option b, studio default).
--
-- H1 each player's current pick: the hero last picked in a hero room
--    (on_local_pick here; a peer's comes in a hero_select).
-- H2 each player's home pick per campaign: heroes.selected in their own save
--    of it (the running campaign: the map's slot; Linirea's co-op slot or the
--    rally save otherwise, read only), with that save's open level count.
-- H3 a joiner sends its home picks for the session's campaigns ahead (once
--    per session, then on any change, from frame) as hero_select with
--    pick = "home"; the host keeps them here (receive), checked against the
--    session's campaign set, never against the map it shows. Nothing here
--    reaches player_heroes or a spawn until resolve checked it against the
--    level's campaign.
-- H4 at the host's start, per player, for the level's campaign C: the current
--    pick if C can field it, else the home pick for C if unlocked there, else
--    none. H5 duplicates: a current pick beats a home pick, then the earlier
--    confirmed; the loser takes the next unlocked hero of C's hero_data order
--    nobody holds, or none. TASK-428 r3, One Kingdom sessions only (fuse.md
--    4c steps 3-5): losers and players with no hero yet take the next free
--    hero the lobby has unlocked (P3), else C's default if unlocked and
--    free, else none (N2).
-- H6 the start carries the resolved heroes ("" for none); H7 nothing rewrites a
--    save or the current pick.
-- B  TASK-455 fix 2 (owner, 2026-12-18 ~23:40, corrected e15a4d13), a
--    Frontiers or Origins leg of a One Kingdom only. The loser pass above
--    stays as it is: it only gives a hero some lobby member has unlocked
--    (P3), never one locked for everyone (else none). A hero it fields that
--    the player's own open count leaves locked is a borrow: it starts from
--    that player's own record of it (the home send carries `xps`), its xp
--    goes to that record at the level end (the host's own save here; a
--    joiner's session record, save_sync), and no unlock is written.
-- A 4 s line (hud_label "hero_home") when a player's own pick stayed home
-- (in a One Kingdom: also the hero a player with no pick got, or "No free
-- hero yet.").
-- Same packet type (hero_select) and the existing immediate send
-- (lockstep.send_game_command); no new message. Never throws from frame.
local log = require("mod.logger").get("HERO_PICKS")

local M = {}

M.CAMPAIGNS = { "kr1", "kr2", "kr3" }                  -- fuse.lua ids, release order
M.NAMES = { kr1 = "Linirea", kr2 = "Frontiers", kr3 = "Origins" }
M.HOME_GAME = "kr1"
M.PICK_HOME = "home"       -- hero_select pick field of a send-ahead
M.LINE_S = 4               -- design 4c: the line shows 4 s at the level start
M.RECHECK_S = 2            -- own saves read again for changes (map only)
M.NAME_MAX = 40            -- template names (hero_ + a word)
M.OPENED_MAX = 200         -- open level count from a save (#levels)
M.MAX_PLAYERS = 8
M.BORROW_GAMES = { kr2 = true, kr3 = true }   -- B: Frontiers and Origins legs
M.XPS_MAX = 32             -- hero records in one home send (a game's list)
M.XP_MAX = 10000000        -- save_sync XP_MAX, command_exec HOST_VALUE_MAX
M.SKILLS_MAX = 8           -- TASK-507: skills in one home send (a hero has 5, KRO 6)
M.SKILL_TOP = 3            -- the hero room's cap (all-desktop/screen_map.lua:6284)
-- TASK-667 (security S666 1.4): the games a pick may name, an exact set.
M.GAME_IDS = { kr1 = true, kr2 = true, kr3 = true }
-- TASK-667 (W11): KR1's roster as a fixed set (game_profile KR1_HERO_LIST, the
-- map_data.hero_data order), so a kr1 pick is checked the same in any running
-- game; hero.HERO_LIST is KR1's only in a process that came up in KR1.
M.KR1_HEROES = {
  hero_gerald = true, hero_alleria = true, hero_malik = true, hero_bolin = true,
  hero_magnus = true, hero_ignus = true, hero_denas = true, hero_elora = true,
  hero_ingvar = true, hero_hacksaw = true, hero_oni = true, hero_thor = true,
  hero_10yr = true,
}
-- TASK-704: Origins' roster as a fixed set, the 16 heroes whose save status
-- has skills.ultimate (all/storage_mappings.lua :3725-4085), the same in any
-- running game (kro_ult_abroad: whose ultimate a KR1 or KRF level casts).
M.KRO_HEROES = {
  hero_elves_archer = true, hero_arivan = true, hero_catha = true, hero_regson = true,
  hero_elves_denas = true, hero_bravebark = true, hero_faustus = true, hero_veznan = true,
  hero_xin = true, hero_phoenix = true, hero_rag = true, hero_durax = true,
  hero_lynn = true, hero_bruce = true, hero_lilith = true, hero_wilbur = true,
}
M.refused_claims = 0       -- TASK-667, host: current flags kept as home only

-- [pid] = { t = template, seq = n, c = campaign it was noted in (TASK-525),
--   sel = true for a hero room Select (TASK-667; never a join's first send) }
M.current = {}
-- [pid] = { [campaign] = { t = template or nil, opened = n, seq = n, xps, skills } }
M.home = {}
M.seq = 0        -- confirm order (H5)
M.own_current = nil   -- this side's own current pick (H1)
M.sent = nil          -- this session's sent home picks: [campaign] = "t|opened"
M.recheck_at = nil
M.line = nil          -- { text, started }
M.last = nil          -- the last resolution: { campaign, heroes, notes }
M.borrow = nil        -- B: this level's borrows { campaign, heroes = {[pid] = t} }
M.borrow_left = nil   -- B: an ended session's borrows {[pid] = t}, until the next start
M.borrow_xp = {}      -- B, host: [pid][campaign][t] = xp a borrow ended with
M.borrow_prev = {}    -- B, host: [pid] = { put, was }: the status a start replaced
M.borrow_ended = setmetatable({}, { __mode = "k" })   -- [store] = true
M.ported_xp = {}      -- TASK-508, host: [pid][t] = a ported hero's KR1 xp its KR1 starts carry
M.ported_end = {}     -- TASK-508, host: [pid][t] = its xp at the last KR1 level end (not yet carried)
M.home_xp = {}        -- TASK-507, host: [pid][campaign][t] = xp a kept status ended a level with

local function now()
  local l = rawget(_G, "love")
  if type(l) == "table" and l.timer and l.timer.getTime then return l.timer.getTime() end
  return os.clock()
end

local function is_name(v)
  return type(v) == "string" and #v >= 1 and #v <= M.NAME_MAX and not v:find("[^%w_]")
end

-- TASK-667: a hero name a pick may carry (a name that starts with a letter or _).
local function is_pick_name(v)
  return is_name(v) and v:find("^[%a_]") ~= nil
end

-- TASK-667: g is one of the game ids, by an exact table lookup.
local function is_game(g)
  return type(g) == "string" and rawget(M.GAME_IDS, g) == true
end

local function whole_in(v, lo, hi)
  return type(v) == "number" and v == math.floor(v) and v >= lo and v <= hi
end

function M.reset()
  M.current, M.home, M.seq = {}, {}, 0
  M.own_current, M.sent, M.recheck_at, M.line, M.last = nil, nil, nil, nil, nil
  M.connected = nil
  M.borrow, M.borrow_xp, M.borrow_prev, M.borrow_left = nil, {}, {}, nil
  M.ported_xp, M.ported_end, M.home_xp = {}, {}, {}
  M.refused_claims = 0
  M.start_logged = nil
end

-- The running campaign ("kr1" when KR_GAME is unset or unknown).
function M.running()
  local g = rawget(_G, "KR_GAME")
  if type(g) == "string" and M.NAMES[g] then return g end
  return M.HOME_GAME
end

-- Linirea always; another campaign only in a One Kingdom that joined it.
function M.in_set(c)
  if c == M.HOME_GAME then return true end
  local fuse = package.loaded["mod.coop.fuse"]
  return M.NAMES[c] ~= nil and type(fuse) == "table" and type(fuse.campaign_joined) == "function"
    and fuse.campaign_joined(c) == true
end

local function bump()
  M.seq = M.seq + 1
  return M.seq
end

-- camp: the campaign the pick was made in (TASK-525; default the running one).
-- The same hero again keeps its first entry (a resend is no new pick), but
-- TASK-667: a named camp (the page's game) replaces its campaign, so a
-- plain hero_select noted first with the host's game does not keep it.
function M.note_current(pid, t, camp)
  if not is_name(t) then return end
  local c = M.current[pid]
  if c and c.t == t then
    if camp ~= nil and c.c ~= camp then c.c = camp end
    return
  end
  M.current[pid] = { t = t, seq = bump(), c = camp or M.running() }
end

-- TASK-667 r2: pid's current pick t is a hero room Select (on_local_pick,
-- or a peer's after its join's first sends, receive); only a Select claims
-- a port in another game. A Select of the hero a start seeded (seq 0,
-- resolve) gets its confirm order now.
local function mark_select(pid, t)
  local c = M.current[pid]
  if not (c and c.t == t) then return end
  if c.seq == 0 then c.seq = bump() end
  c.sel = true
end

-- A deselect (r3, WARDEN-295 1): no current pick for pid until its next
-- pick; false, so resolve does not seed it again from player_heroes.
function M.clear_current(pid)
  if not whole_in(pid, 1, M.MAX_PLAYERS) then return end
  if M.current[pid] then log.debug("P%d current pick cleared", pid) end
  M.current[pid] = false
end

-- This side's own deselect (hero room, or a peer took its hero).
function M.on_local_deselect()
  M.own_current = nil
  local ls = package.loaded["mod.net.lockstep"]
  M.clear_current(type(ls) == "table" and ls.local_player_id or 1)
end

-- xps (B): that player's own hero records in c; a new table keeps the claim order.
-- skills (TASK-507): t's bought skills in that save, nil for none; every send
-- carries them, so each replaces the last.
function M.note_home(pid, c, t, opened, xps, skills)
  M.home[pid] = M.home[pid] or {}
  local h = M.home[pid][c]
  if h and h.t == t and h.opened == opened then
    if xps then h.xps = xps end
    h.skills = skills
    return
  end
  M.home[pid][c] = { t = t, opened = opened, seq = bump(), xps = xps, skills = skills }
end

-- B: a home send's xps, nil when absent; false when bad.
local function xps_of(v)
  if v == nil then return nil end
  if type(v) ~= "table" then return false end
  local out, n = {}, 0
  for t, xp in pairs(v) do
    n = n + 1
    if n > M.XPS_MAX or not is_name(t) or not whole_in(xp, 0, M.XP_MAX) then return false end
    out[t] = xp
  end
  return out
end

-- TASK-507: a home send's skills ({[skill] = level}), nil when absent; false
-- when bad: not a table, over SKILLS_MAX entries, a key not a name, a level
-- not whole in 0..SKILL_TOP. The hero's own cap is applied at its start
-- (home_skills), where its template is loaded.
local function skills_of(v)
  if v == nil then return nil end
  if type(v) ~= "table" then return false end
  local out, n = {}, 0
  for name, lv in pairs(v) do
    n = n + 1
    if n > M.SKILLS_MAX or not is_name(name) or not whole_in(lv, 0, M.SKILL_TOP) then
      return false
    end
    out[name] = lv
  end
  return out
end

-- W11: t is one of KR1's own heroes, whatever game runs (own_hero reads the
-- running game's rows, so it is no test for a kr1 pick in Frontiers/Origins).
function M.kr1_hero(t)
  return type(t) == "string" and M.KR1_HEROES[t] == true
end

-- TASK-704: t is one of Origins' own heroes, whatever game runs.
function M.kro_hero(t)
  return type(t) == "string" and rawget(M.KRO_HEROES, t) == true
end

-- TASK-667 (security S666 1.4): t is a hero of game c's room as this side
-- knows it, loading nothing: the running game's own hero or a port it
-- fields (M.fieldable), KR1's fixed roster (M.kr1_hero), or a port's roster row whose home game is c. Another
-- game's rows are not here (its room kit is not loaded): false.
-- TASK-704: Frontiers and Origins (c kr2, kr3) both by the loaded rows: an
-- Origins claim is kept once a KRO set's rows (home game kr3) load here,
-- never by M.KRO_HEROES alone (L667-1: an unloaded port is home only).
local function room_row(c, t)
  if c == M.running() then return M.fieldable(t) end
  if c == M.HOME_GAME then return M.kr1_hero(t) end
  local xh = package.loaded["mod.content.xgame_heroes"]
  if type(xh) ~= "table" or type(xh.home_game) ~= "function" then return false end
  local ok, g = pcall(xh.home_game, t)
  if not (ok and g == c) then return false end
  -- TASK-668 L667-1: and the port is in the list this side loaded (a set
  -- that failed to load has a home row but no hero here).
  local okl, list = pcall(xh.hero_list)
  for _, row in ipairs(okl and type(list) == "table" and list or {}) do
    if type(row) == "table" and t == row.id then return true end
  end
  return false
end

-- A hero_select with pick = "home" from player pid (the transport's sender,
-- checked by the caller; never the body's player_id). nil when kept, else
-- the refused field.
function M.receive(cmd_data, pid)
  if not whole_in(pid, 1, M.MAX_PLAYERS) then return "sender" end
  if cmd_data.pick ~= M.PICK_HOME then return "pick" end
  local c = cmd_data.campaign
  if not is_game(c) or not M.in_set(c) then return "campaign" end
  local t = cmd_data.hero_template
  if t == "" then t = nil end
  if t ~= nil and not is_pick_name(t) then return "hero_template" end
  if not whole_in(cmd_data.opened, 0, M.OPENED_MAX) then return "opened" end
  if cmd_data.current ~= nil and cmd_data.current ~= true then return "current" end
  local xps = xps_of(cmd_data.xps)
  if xps == false then return "xps" end
  local skills = skills_of(cmd_data.skills)
  if skills == false or (skills and t == nil) then return "skills" end
  -- TASK-667 r2: a join's first sends (send_ahead) are the first home pick
  -- of each campaign this session, its current flag the save's pick, never
  -- a Select; a current flag after them is one (on_local_pick).
  local sel = M.home[pid] ~= nil and M.home[pid][c] ~= nil
  M.note_home(pid, c, t, cmd_data.opened, xps, skills)
  if cmd_data.current and t then
    -- TASK-667: the claim only for a hero of c's rows here; the home pick
    -- above stays either way (it fields only through resolve's checks).
    if room_row(c, t) then
      M.note_current(pid, t, c)
      if sel then mark_select(pid, t) end
    else
      M.refused_claims = M.refused_claims + 1
      log.debug("P%d current %s for %s kept as home only: no %s rows here", pid, t, c, c)
    end
  end
  log.debug("P%d home pick for %s: %s (open %d)%s", pid, c, tostring(t), cmd_data.opened,
    cmd_data.current and ", current" or "")
  return nil
end

--------------------------------------------------------------------------------
-- This side's own saves (H2)
--------------------------------------------------------------------------------

local function count_levels(ud)
  local n = type(ud) == "table" and type(ud.levels) == "table" and #ud.levels or 0
  return math.min(n, M.OPENED_MAX)
end

local function selected_of(ud)
  local h = type(ud) == "table" and type(ud.heroes) == "table" and ud.heroes.selected or nil
  return is_name(h) and h or nil
end

-- The save file of campaign c (not the running one): Linirea's co-op slot in
-- its home format, or that format's rally save (fuse_switch.rally_fmt).
function M.save_name(c)
  local storage = package.loaded["storage"]
  local ok, sw = pcall(require, "mod.coop.fuse_switch")   -- TASK-480: before any switch too
  if not ok then sw = nil end
  local ss = package.loaded["mod.coop.save_sync"]
  if type(storage) ~= "table" or type(ss) ~= "table" then return nil end
  local fmt = M.running() == M.HOME_GAME and storage.SLOT_FILE_FMT
    or (type(sw) == "table" and sw.home_fmt) or nil
  if type(fmt) ~= "string" then return nil end
  if c == M.HOME_GAME then
    local ok, name = pcall(string.format, fmt, tonumber(ss.COOP_SLOT_IDX) or 9)
    return ok and name or nil
  end
  if type(sw) ~= "table" or type(sw.rally_fmt) ~= "function" then return nil end
  return (sw.rally_fmt(fmt, c))
end

-- B: this side's own hero records in c ({[t] = xp}, xp above 0, at most
-- XPS_MAX): save ud's heroes.status, raised by a session record not yet
-- applied (save_sync.pending_xp), so a second borrow starts where the first
-- one ended. KR1 too (W14, TASK-702: its heroes keep their xp), so the
-- host's KR1 start reads a joiner's record (put_home_statuses).
function M.own_xps(c, ud)
  local out, n = {}, 0
  local function put(t, xp)
    if not is_name(t) or not whole_in(xp, 0, M.XP_MAX) or xp == 0 then return end
    if out[t] then
      if xp > out[t] then out[t] = xp end
    elseif n < M.XPS_MAX then
      out[t], n = xp, n + 1
    end
  end
  local st = type(ud) == "table" and type(ud.heroes) == "table" and ud.heroes.status or nil
  for t, s in pairs(type(st) == "table" and st or {}) do
    if type(s) == "table" then put(t, s.xp) end
  end
  local ss = package.loaded["mod.coop.save_sync"]
  if type(ss) == "table" and type(ss.pending_xp) == "function" then
    local ok, rec = pcall(ss.pending_xp, c)
    for t, xp in pairs(ok and type(rec) == "table" and rec or {}) do put(t, xp) end
  end
  return out
end

-- TASK-507: hero t's bought skills in save ud ({[skill] = level} for levels
-- above 0, at most SKILLS_MAX, each whole in 1..SKILL_TOP), nil for none.
-- TASK-698 BUG-3: c given, a rank campaign c's session record still holds
-- for t (save_sync.pending_skills: a joined buy the save file doesn't have)
-- replaces the save's, for a skill the save holds, as the record's merge does.
-- W21C-07 (w21b-09 F2): only when higher (save rule 5, max only), so a stale
-- record rank 0 never takes a bought rank 3 away.
local function own_skills(ud, t, c)
  local st = type(ud) == "table" and type(ud.heroes) == "table" and ud.heroes.status or nil
  local s = is_name(t) and type(st) == "table" and st[t] or nil
  local waiting = {}
  local ss = package.loaded["mod.coop.save_sync"]
  if c ~= nil and type(s) == "table" and type(ss) == "table"
      and type(ss.pending_skills) == "function" then
    local ok, rec = pcall(ss.pending_skills, c)
    local w = ok and type(rec) == "table" and rec[t] or nil
    if type(w) == "table" then waiting = w end
  end
  local have = type(s) == "table" and type(s.skills) == "table" and s.skills or {}
  -- W25B-03: in KR1's own save a waiting rank of one of a KR1 hero's 5 keys
  -- (2 signatures, 3 traits) the save lacks counts from 0 (vanilla skills {}),
  -- as save_sync's merge_skills sets it. Any other waiting key stays out.
  local extra = {}
  local hs = c == M.HOME_GAME and package.loaded["mod.coop.hero_save"] or nil
  local sig = type(hs) == "table" and type(hs.KR1_SIGNATURES) == "table"
    and hs.KR1_SIGNATURES[t] or nil
  if type(sig) == "table" then
    local five = { sig[1], sig[2] }
    for _, key in ipairs(type(hs.KR1_TRAITS) == "table" and hs.KR1_TRAITS or {}) do
      five[#five + 1] = key
    end
    for _, key in ipairs(five) do
      if have[key] == nil and waiting[key] ~= nil then extra[key] = 0 end
    end
  end
  local out, n = {}, 0
  local function take(name, lv)
    local w = waiting[name]
    if type(lv) == "number" and whole_in(w, 0, M.SKILL_TOP) and w > lv then lv = w end
    if is_name(name) and whole_in(lv, 1, M.SKILL_TOP) and n < M.SKILLS_MAX then
      out[name], n = lv, n + 1
    end
  end
  for name, lv in pairs(have) do take(name, lv) end
  for name, lv in pairs(extra) do take(name, lv) end
  return next(out) and out or nil
end

-- The running campaign's map slot, or the file of another: selected, open
-- count, own hero records (B), and the skills of t (default: the selected
-- hero, TASK-507). TASK-525: the running campaign's file too while its map
-- has no heroes yet (just after a switch), never "no pick" for a map not up.
function M.own_home(c, t)
  local ud = nil
  if c == M.running() then
    local util = package.loaded["mod.util"]
    local sm = type(util) == "table" and util.find_screen_map and util.find_screen_map() or nil
    ud = type(sm) == "table" and sm.user_data or nil
  end
  if type(ud) ~= "table" or type(ud.heroes) ~= "table" then
    ud = nil
    local storage, name = package.loaded["storage"], M.save_name(c)
    if name and type(storage) == "table" and type(storage.load_lua) == "function" then
      local ok, data = pcall(storage.load_lua, storage, name)
      ud = ok and type(data) == "table" and data or nil
    end
  end
  local sel = selected_of(ud)
  return sel, count_levels(ud), M.own_xps(c, ud), own_skills(ud, t or sel, c)
end

--------------------------------------------------------------------------------
-- Sending ahead (H3)
--------------------------------------------------------------------------------

local function lockstep_mod()
  local ls = package.loaded["mod.net.lockstep"]
  return type(ls) == "table" and ls or nil
end

local function peer_here(ls)
  if not (ls and ls.enabled and ls.lobby_ready) then return false end
  for pid in pairs(ls.connected_players or {}) do
    if pid ~= ls.local_player_id then return true end
  end
  return false
end

local function send_home(ls, c, t, opened, current, xps, skills)
  return ls.send_game_command("hero_select", {
    player_id = ls.local_player_id, hero_template = t or "", pick = M.PICK_HOME,
    campaign = c, opened = opened, current = current or nil,
    xps = xps and next(xps) and xps or nil,
    skills = t and skills or nil,   -- TASK-507: t's own bought skills
  }, true)
end

-- B: xps as sorted text, so a changed record is sent again.
local function xps_key(xps)
  local parts = {}
  for t, xp in pairs(xps or {}) do parts[#parts + 1] = t .. "=" .. tostring(xp) end
  table.sort(parts)
  return table.concat(parts, ",")
end

-- A joiner sends each campaign's home pick that changed since this session's
-- last send (all of them the first time; the running one as current then).
function M.send_ahead(ls)
  local first = M.sent == nil
  M.sent = M.sent or {}
  local running = M.running()
  for _, c in ipairs(M.CAMPAIGNS) do
    if M.in_set(c) then
      local t, opened, xps, skills = M.own_home(c)
      local key = tostring(t) .. "|" .. tostring(opened) .. "|" .. xps_key(xps)
        .. "|" .. xps_key(skills)
      if M.sent[c] ~= key then
        local current = first and c == running and t ~= nil
        local ok, sent = pcall(send_home, ls, c, t, opened, current, xps, skills)
        if ok and sent then
          M.sent[c] = key
          if current and not M.own_current then M.own_current = t end
          log.info("Home pick for %s sent: %s (open %d)%s", c, tostring(t), opened,
            current and ", current" or "")
        end
      end
    end
  end
end

-- The local hero room pick (game_hooks select_hero, a native Frontiers or
-- Origins Select, a hero_pages page): the current pick, and game's home
-- pick, sent ahead by a joiner. TASK-667: game is the page's (default the
-- running one); a name or game that is not one is no pick.
function M.on_local_pick(name, game)
  if game == nil then game = M.running() end
  if not is_pick_name(name) or not is_game(game) then
    log.debug("local pick refused: %s for %s", tostring(name):sub(1, 64),
      tostring(game):sub(1, 8))
    return
  end
  M.own_current = name
  local ls = lockstep_mod()
  if not ls then return end
  local pid = ls.local_player_id
  M.note_current(pid, name, game)
  mark_select(pid, name)
  -- r4 (WARDEN-295 r3): the host took another player's hero. That player's
  -- side clears its pick ("took your hero", command_exec) without a "";
  -- the same clear here, so the later pick wins on both sides. Every
  -- match is cleared, so pairs order does not matter.
  if ls.is_host then
    for other, cur in pairs(M.current) do
      if other ~= pid and cur and cur.t == name then M.clear_current(other) end
    end
  end
  if not ls.is_host and peer_here(ls) then
    local c = game
    local _, opened, xps, skills = M.own_home(c, name)
    local ok, sent = pcall(send_home, ls, c, name, opened, true, xps, skills)
    if ok and sent and M.sent then
      M.sent[c] = name .. "|" .. tostring(opened) .. "|" .. xps_key(xps)
        .. "|" .. xps_key(skills)
    end
  end
end

--------------------------------------------------------------------------------
-- Resolving at the host's start (H4, H5)
--------------------------------------------------------------------------------

-- The running campaign's hero_data rows (order, available_level), or nil.
local function hero_rows()
  local md = package.loaded["data.map_data"]
  local data = type(md) == "table" and md.hero_data or nil
  return type(data) == "table" and data or nil
end

-- TASK-704 (TASK-446 W0): the running game is one the hero sets load in, by
-- the content loader's own gate (xgame_loader.lua home_game, :3076: its
-- HOME_GAMES, else xgame.RUNNING_GAME). Only a loader applies sets, and only
-- where that gate holds (:3098-3114), so a port fields nowhere else: a set
-- that set_list names but never applied here would spawn no hero. No loader
-- or xgame loaded (stub tests only): KR1, the loader's default.
-- TASK-446 W0 (21a82a42): the loader's own sets gate, sets_host (an enabled
-- loader whose SET_HOST_GAMES holds g), when it has one: KRF heroes in KRO,
-- KR1 heroes in KRF/KRO, KRO heroes in KR1/KRF.
local function sets_game()
  local g = M.running()
  local loader = package.loaded["mod.content.xgame_loader"]
  if type(loader) == "table" and type(loader.sets_host) == "function" then
    local ok, yes = pcall(loader.sets_host, g)
    return ok and yes == true
  end
  if type(loader) == "table" and type(loader.HOME_GAMES) == "table" then
    return rawget(loader.HOME_GAMES, g) == true
  end
  local xg = package.loaded["mod.content.xgame"]
  local home = type(xg) == "table" and xg.RUNNING_GAME or M.HOME_GAME
  return g == home
end

-- A ported hero (mod/content/xgame_heroes.lua) the running campaign may
-- field in this One Kingdom: its set loaded here (sets_game), its home
-- campaign another game, and joined. TASK-704: any running game the sets
-- load in, not Linirea by name.
function M.ported_ok(t)
  if not is_name(t) or not sets_game() then return false end
  local xh = package.loaded["mod.content.xgame_heroes"]
  if type(xh) ~= "table" or type(xh.home_game) ~= "function" then return false end
  local game = xh.home_game(t)
  if not (game and game ~= M.running() and M.in_set(game)) then return false end
  local ok, list = pcall(xh.hero_list)
  for _, row in ipairs(ok and type(list) == "table" and list or {}) do
    if row.id == t then return true end
  end
  return false
end

-- The running campaign's own hero (hero_data, else the profile's list).
local function own_hero(t)
  for _, row in ipairs(hero_rows() or {}) do
    if type(row) == "table" and row.name == t then return true, row end
  end
  local ok, list = pcall(function() return require("mod.coop.game_profile").hero_list() end)
  for _, row in ipairs(ok and type(list) == "table" and list or {}) do
    if type(row) == "table" and row.id == t then return true, nil end
  end
  return false
end

-- C (the running campaign) can field t: its own hero or an allowed port.
function M.fieldable(t)
  if not is_name(t) then return false end
  return own_hero(t) or M.ported_ok(t)
end

-- t is open with this many levels (hero_data available_level; a port's row).
function M.unlocked(t, opened)
  local own, row = own_hero(t)
  local need = 0
  if own and type(row) == "table" then need = tonumber(row.available_level) or 0 end
  return need <= (tonumber(opened) or 0)
end

-- C's default hero (H4 step 4): the one a new save starts with
-- (game_profile.default_hero; KR1 Gerald), if it is C's own hero.
local function default_hero()
  local ok, d = pcall(function() return require("mod.coop.game_profile").default_hero() end)
  if ok and is_name(d) and own_hero(d) then return d end
  return nil
end

-- A One Kingdom session: a campaign other than Linirea joined (fuse.md 4c
-- steps 3-5 and the no-pick line apply only there).
local function rally_session()
  for _, c in ipairs(M.CAMPAIGNS) do
    if c ~= M.HOME_GAME and M.in_set(c) then return true end
  end
  return false
end

-- B: a Frontiers or Origins level of a One Kingdom (never plain co-op, never
-- a Linirea leg).
function M.borrow_leg()
  return M.BORROW_GAMES[M.running()] == true and rally_session()
end

-- B: t is the hero pid borrowed at the last start, in this session or in
-- one that ended since (M.borrow_left: player_heroes keeps it, and only
-- coop_ui.init clears that). The start put it in player_heroes; it is never
-- that player's pick, so never seeded as one.
local function was_borrowed(pid, t)
  if t == nil then return false end
  local b = M.borrow
  if type(b) == "table" and type(b.heroes) == "table" and b.heroes[pid] == t then return true end
  return type(M.borrow_left) == "table" and M.borrow_left[pid] == t
end

-- This side's players: the connected ids, sorted.
local function players(ls)
  local out = {}
  for pid in pairs(type(ls) == "table" and ls.connected_players or {}) do
    if whole_in(pid, 1, M.MAX_PLAYERS) then out[#out + 1] = pid end
  end
  table.sort(out)
  return out
end

-- The heroes for the running campaign: { [pid] = template or false },
-- notes { [pid] = "home" | "none" | "moved" | "free" }. local_pid's records are this
-- side's own (its map slot for the home pick, seq 0).
function M.resolve(pids, local_pid)
  local C = M.running()
  local hero = package.loaded["mod.coop.hero"]
  local picks = {}
  for _, pid in ipairs(pids) do
    -- nil: never noted, seeded from the stored pick; false: deselected (r3).
    if M.current[pid] == nil and type(hero) == "table" and hero.get_player_hero then
      local t = pid == local_pid and M.own_current or hero.get_player_hero(pid)
      -- TASK-525: a stored pick is the last start's hero, of that campaign.
      if is_name(t) and not was_borrowed(pid, t) then
        M.current[pid] = { t = t, seq = 0, c = type(M.last) == "table" and M.last.campaign or C }
      end
    end
    local cur = M.current[pid] or nil
    -- TASK-525 (manager, owner rule 2026-12-18: each player's own save
    -- decides): a current pick noted in another campaign is no claim here.
    -- It still names the pick the home pick replaced (the "home" note).
    -- TASK-667 (docs/design/joiner-hero-on-return.md R3, H4 step 1): a
    -- Select on another game's page still claims a port C fields (a
    -- Frontiers hero in a KR1 level), as it did when every pick was noted
    -- with the running game; a pick a start seeded (seq 0) or a join's
    -- first sends noted (r2: no sel, TASK-525) never does.
    local claim = cur and (cur.c == nil or cur.c == C
      or cur.sel == true and M.ported_ok(cur.t)) and cur or nil
    local home
    if pid == local_pid then
      local t, opened = M.own_home(C)
      home = { t = t, opened = opened, seq = 0 }
    else
      home = M.home[pid] and M.home[pid][C] or nil
    end
    local p = { pid = pid, cur = cur and cur.t, home = home }
    if claim and M.fieldable(claim.t) then
      p.t, p.kind, p.seq = claim.t, 1, claim.seq
    elseif home and home.t and M.fieldable(home.t) and M.unlocked(home.t, home.opened) then
      p.t, p.kind, p.seq = home.t, 2, home.seq
    end
    picks[#picks + 1] = p
  end
  -- H5: the better claim first (current over home, then the earlier confirmed).
  local order = {}
  for _, p in ipairs(picks) do if p.t then order[#order + 1] = p end end
  table.sort(order, function(a, b)
    if a.kind ~= b.kind then return a.kind < b.kind end
    if a.seq ~= b.seq then return a.seq < b.seq end
    return a.pid < b.pid
  end)
  local held, losers = {}, {}
  for _, p in ipairs(order) do
    if held[p.t] then losers[#losers + 1] = p else held[p.t] = p.pid end
  end
  local notes = {}
  -- TASK-428 r3 (fuse.md 4c steps 3-5, One Kingdom only): the losers, then
  -- players with no step 1-2 hero, take the next free hero the lobby has
  -- unlocked (P3: the most levels any player has open in C), else C's
  -- default if unlocked and free, else none (N2). Plain co-op: r4, only
  -- the losers, by their own open count.
  local rally = rally_session()
  local lobby_open = 0
  for _, p in ipairs(picks) do
    local n = p.home and tonumber(p.home.opened) or 0
    if n > lobby_open then lobby_open = n end
  end
  if rally then
    for _, p in ipairs(picks) do
      if not p.t then losers[#losers + 1] = p end
    end
  end
  for _, p in ipairs(losers) do
    local opened = rally and lobby_open or (p.home and p.home.opened or 0)
    p.moved, p.free = p.t ~= nil, p.t == nil
    p.t = nil
    p.step = 5   -- TASK-667: H4 steps 3-5 (next free, default, none)
    for _, row in ipairs(hero_rows() or {}) do
      local name = type(row) == "table" and row.name or nil
      if is_name(name) and not held[name] and M.unlocked(name, opened) then
        p.t, p.step = name, 3
        break
      end
    end
    local d = rally and not p.t and default_hero() or nil
    if d and not held[d] and M.unlocked(d, opened) then p.t, p.step = d, 4 end
    if p.t then held[p.t] = p.pid end
  end
  local heroes, borrowed, steps = {}, {}, {}
  local leg = M.borrow_leg()
  for _, p in ipairs(picks) do
    steps[p.pid] = p.step or (p.t and p.kind) or 5
    -- B: any hero this player fields that its own save has locked (a
    -- loser's or a current pick's), never only the moved ones.
    local own_open = p.home and tonumber(p.home.opened) or 0
    p.borrowed = p.t ~= nil and leg and not M.unlocked(p.t, own_open)
    heroes[p.pid] = p.t or false
    if p.borrowed then borrowed[p.pid] = p.t; notes[p.pid] = "borrow"
    elseif p.moved then notes[p.pid] = p.t and "moved" or "none"
    elseif p.kind == 2 and p.cur ~= nil and p.cur ~= p.t then notes[p.pid] = "home"
    elseif p.free and p.t then notes[p.pid] = "free"
    elseif not p.t then notes[p.pid] = "none" end
  end
  M.last = { campaign = C, heroes = heroes, notes = notes, borrowed = borrowed, steps = steps }
  return heroes, notes
end

-- B: the xp a borrow ended with in this session (host), or 0.
local function ended_xp(pid, c, t)
  local by = M.borrow_xp[pid]
  local v = by and by[c] and by[c][t]
  return type(v) == "number" and v or 0
end

-- B, host: the statuses the spawn reads (lockstep._peer_hero_statuses). A
-- borrow's entry is that player's own record of the hero ({xp, no skills:
-- a locked hero has none bought}); the entry it replaced comes back at the
-- next start unless something wrote that player's entry since.
local function restore_statuses(ls)
  local statuses = type(ls) == "table" and ls._peer_hero_statuses or nil
  if type(statuses) ~= "table" then return nil end
  for pid, b in pairs(M.borrow_prev) do
    if statuses[pid] == b.put then statuses[pid] = b.was or nil end
  end
  M.borrow_prev = {}
  return statuses
end

-- B: the running game's last hero_xp_thresholds entry (the xp of the top
-- level; all/script_utils.lua:740, level_utils.lua:462), or 0 without one.
-- A higher xp fields no stronger hero, so a peer's claimed record is capped
-- here.
local function xp_top()
  local gs = package.loaded["game_settings"]
  local th = type(gs) == "table" and gs.hero_xp_thresholds or nil
  local top = type(th) == "table" and th[#th] or nil
  return whole_in(top, 0, M.XP_MAX) and top or 0
end

local function put_borrow_statuses(ls, borrowed, local_pid)
  local statuses = restore_statuses(ls)
  if not statuses then return end
  local C = M.running()
  for pid, t in pairs(borrowed) do
    local rec
    if pid == local_pid then
      local _, _, xps = M.own_home(C)
      rec = xps and xps[t]
    else
      local h = M.home[pid] and M.home[pid][C]
      rec = h and h.xps and h.xps[t]
      -- A peer's claim: at most the xp of the running game's top hero level.
      if rec then rec = math.min(tonumber(rec) or 0, xp_top()) end
    end
    local xp = math.max(tonumber(rec) or 0, ended_xp(pid, C, t))
    local put = { xp = xp, skills = {}, hero = t, borrowed = true }
    M.borrow_prev[pid] = { put = put, was = statuses[pid] or false }
    statuses[pid] = put
  end
end

-- TASK-508: t is a ported (KRF or KRO) hero and a KR1 stage runs
-- (xhero.fresh_start). KR1's own heroes never are: they reset each level.
local function ported_in_kr1(t)
  local ok, xh = pcall(require, "mod.coop.xhero")
  if not ok or type(xh) ~= "table" or type(xh.fresh_start) ~= "function" then return false end
  local ok2, yes = pcall(xh.fresh_start, t)
  return ok2 and yes == true
end

-- TASK-508, host: player pid's status (the spawn's record, xhero.start_status)
-- carries xp, its hero t's KR1 xp at the end of the last KR1 level this
-- session finished, as kr1_xp (never lowered). A player with no status gets
-- one with no record and no skills, as its spawn has without it (`made`,
-- put_carries / drop_carries). Another hero's status is left alone.
local function put_carry(statuses, pid, t, xp)
  local st = statuses[pid]
  if st == nil then
    st = { xp = 0, skills = {}, hero = t, made = true }
    statuses[pid] = st
  end
  if type(st) ~= "table" or st.hero ~= t then return end
  if xp > (tonumber(st.kr1_xp) or 0) then st.kr1_xp = xp end
end

-- TASK-508 (TASK-480 rule for the host too), host: its own ported pick t's
-- record, as the joiner's hero_select sends it (hero_spawn own_pick_record):
-- t's status in its home game's save (the rally save, M.save_name), else in
-- the running map's save; {xp, skills, hero, made} (no record: xp 0, no
-- skills). The host never runs its own hero_select, so nothing else puts it.
local function own_status(t)
  local rec = nil
  pcall(function()
    local storage, xh = package.loaded["storage"], require("mod.coop.xhero")
    local name = M.save_name(xh.home(t))
    local ud = name and type(storage) == "table" and type(storage.load_lua) == "function"
      and storage:load_lua(name) or nil
    local st = type(ud) == "table" and type(ud.heroes) == "table"
      and type(ud.heroes.status) == "table" and ud.heroes.status[t] or nil
    if type(st) == "table" and type(st.xp) == "number" and st.xp > 0 then rec = st; return end
    local util = package.loaded["mod.util"]
    local sm = type(util) == "table" and util.find_screen_map and util.find_screen_map() or nil
    local h = type(sm) == "table" and type(sm.user_data) == "table" and sm.user_data.heroes
    st = type(h) == "table" and type(h.status) == "table" and h.status[t] or nil
    if type(st) == "table" then rec = st end
  end)
  local xp = rec and rec.xp
  return { xp = whole_in(xp, 0, M.XP_MAX) and xp or 0,
    skills = rec and type(rec.skills) == "table" and rec.skills or {}, hero = t, made = true }
end

-- TASK-508, host, at a start from the map (screen_map.start_level; a restart
-- never runs one, so it starts where its level started): the last level end's
-- xp becomes each hero's carry, then each ported pick in a KR1 stage gets its
-- carry on its status (a hero_select since then may have replaced it), and
-- the host's own pick its record (own_status). A `made` status lives until
-- the next start only: any other start (a Frontiers level) has none.
local function put_carries(ls, heroes, local_pid)
  for pid, by in pairs(M.ported_end) do
    M.ported_xp[pid] = M.ported_xp[pid] or {}
    for t, xp in pairs(by) do
      if xp > (M.ported_xp[pid][t] or 0) then M.ported_xp[pid][t] = xp end
    end
  end
  M.ported_end = {}
  local statuses = type(ls) == "table" and ls._peer_hero_statuses or nil
  if type(statuses) ~= "table" then return end
  for pid, st in pairs(statuses) do
    if type(st) == "table" and st.made then statuses[pid] = nil end
  end
  for pid, t in pairs(heroes) do
    if is_name(t) and ported_in_kr1(t) then
      if pid == local_pid and statuses[pid] == nil then
        statuses[pid] = own_status(t)
        log.info("XHERO OWN %s P%s xp=%d (its home save)", t, tostring(pid), statuses[pid].xp)
      end
      local xp = M.ported_xp[pid] and M.ported_xp[pid][t]
      if xp then put_carry(statuses, pid, t, xp) end
    end
  end
end

-- TASK-508: at a session end the carries go (statuses outlive the session).
local function drop_carries(statuses)
  M.ported_xp, M.ported_end, M.home_xp = {}, {}, {}
  if type(statuses) ~= "table" then return end
  for pid, st in pairs(statuses) do
    if type(st) == "table" then
      if st.made then statuses[pid] = nil else st.kr1_xp = nil end
    end
  end
end

-- TASK-507: skills, a home send's (receive checked keys and 0..SKILL_TOP),
-- cut to hero t's own: a skill of its template's hero.skills with a hero room
-- cost, at most that cost list's length (the room's cap); any other dropped.
local function home_skills(t, skills)
  local E = package.loaded["entity_db"]
  local tpl = type(E) == "table" and type(E.entities) == "table" and E.entities[t] or nil
  local own = type(tpl) == "table" and type(tpl.hero) == "table" and tpl.hero.skills or nil
  local out = {}
  for name, lv in pairs(type(skills) == "table" and skills or {}) do
    local sk = type(own) == "table" and own[name] or nil
    local cost = type(sk) == "table" and sk.hr_cost or nil
    local top = type(cost) == "table" and math.min(#cost, M.SKILL_TOP) or 0
    if whole_in(lv, 1, M.SKILL_TOP) and top > 0 then out[name] = math.min(lv, top) end
  end
  return out
end

-- TASK-507, host, a Frontiers or Origins start: a joiner's hero that is its
-- home pick there starts from its home record (the home send's xps and
-- skills; xp at most the top level's, and at least what a level of this
-- session ended it with, M.home_xp), never from a status kept for another
-- hero (its pick in an earlier leg). Not a borrow (put_borrow_statuses).
-- `made`: it lives until the next start.
-- W14 (TASK-702 R4b_V2): KR1 too, for one of KR1's own heroes (its heroes
-- keep their xp now): a KR1 start after a Frontiers or Origins leg finds
-- no status left for the joiner (that leg's `made` one went at this start,
-- put_carries) and a pick unchanged since sends no new hero_select.
local function put_home_statuses(ls, heroes, local_pid, borrowed)
  local C = M.running()
  local statuses = type(ls) == "table" and ls._peer_hero_statuses or nil
  if type(statuses) ~= "table" then return end
  for pid, t in pairs(heroes) do
    local h = M.home[pid] and M.home[pid][C]
    if pid ~= local_pid and is_name(t) and not borrowed[pid] and type(h) == "table"
        and h.t == t and (C ~= M.HOME_GAME or M.kr1_hero(t)) then
      local rec = math.min(tonumber(type(h.xps) == "table" and h.xps[t]) or 0, xp_top())
      local by = M.home_xp[pid] and M.home_xp[pid][C]
      local xp = math.max(rec, by and by[t] or 0)
      statuses[pid] = { xp = xp, skills = home_skills(t, h.skills), hero = t, made = true,
        home = true }
      log.info("HOME STATUS %s P%s xp=%d (its home record)", t, tostring(pid), xp)
    end
  end
end

-- The host's start: hero_selections keyed tostring(pid) ("" for none), and
-- this side's own line. Also puts the result into player_heroes (both sides
-- spawn from it); the current picks stay (H7).
function M.start_selections(ls)
  local pids = players(ls)
  local local_pid = type(ls) == "table" and ls.local_player_id or 1
  if #pids == 0 then pids = { local_pid } end
  local hero = package.loaded["mod.coop.hero"]
  local own_before = M.own_current or (M.current[local_pid] and M.current[local_pid].t)
  if not own_before and type(hero) == "table" and hero.get_player_hero then
    own_before = hero.get_player_hero(local_pid)
    if was_borrowed(local_pid, own_before) then own_before = nil end
  end
  M.own_current = M.own_current or own_before   -- kept (H7): this rewrites player_heroes
  local heroes, notes = M.resolve(pids, local_pid)
  local borrowed, steps = M.last.borrowed, M.last.steps or {}
  M.borrow = { campaign = M.running(), heroes = borrowed }
  M.borrow_left = nil   -- player_heroes is rewritten below
  put_borrow_statuses(ls, borrowed, local_pid)
  put_carries(ls, heroes, local_pid)
  put_home_statuses(ls, heroes, local_pid, borrowed)
  local out, parts = {}, {}
  for _, pid in ipairs(pids) do
    local t = heroes[pid] or nil
    out[tostring(pid)] = t or ""
    if type(hero) == "table" and hero.set_player_hero then hero.set_player_hero(pid, t) end
    -- TASK-667 (design R6): which H4 step chose it, 1-5.
    parts[#parts + 1] = string.format("P%d %s%s step=%d", pid, tostring(t or "none"),
      notes[pid] and (" (" .. notes[pid] .. ")") or "", steps[pid] or 5)
    if borrowed[pid] then log.info("BORROW %s P%d (locked in own save)", borrowed[pid], pid) end
  end
  log.info("Start heroes for %s: %s", M.running(), table.concat(parts, ", "))
  M.set_line(own_before, heroes[local_pid] or nil, M.running())
  return out
end

-- TASK-667: a start's heroes as "P1 t, P2 none", pids 1..MAX_PLAYERS only.
local function selections_text(selections)
  local parts = {}
  for pid = 1, M.MAX_PLAYERS do
    local v = selections[tostring(pid)]
    if v ~= nil then
      parts[#parts + 1] = string.format("P%d %s", pid, is_name(v) and v or "none")
    end
  end
  return table.concat(parts, ", ")
end

-- A client's applied start: its own line from its own current pick.
function M.note_start(selections, local_pid)
  if type(selections) ~= "table" or M.noted == selections then return end
  M.noted = selections   -- the start handler and its delayed fire see one table
  -- TASK-667: this side's own copy of the host's start line (the host logs
  -- its own, with steps, in start_selections; the start carries no step).
  local ls = lockstep_mod()
  -- TASK-668 L667-2: once per level (on_game_start clears it): a host that
  -- repeats start tables cannot fill the log.
  if not (ls and ls.is_host) and not M.start_logged then
    M.start_logged = true
    log.info("Start heroes for %s (the host's): %s", M.running(), selections_text(selections))
  end
  local t = selections[tostring(local_pid)]
  if t == "" then t = nil end
  local hero = package.loaded["mod.coop.hero"]
  local mine = M.own_current
  if not mine and type(hero) == "table" and hero.get_player_hero then
    mine = hero.get_player_hero(local_pid)
    if was_borrowed(local_pid, mine) then mine = nil end
  end
  M.own_current = M.own_current or mine   -- kept (H7): the start rewrites player_heroes
  -- B: the same test as the host's, on this side's own save (the slot the
  -- running game loaded: its rally file, or the joiner's slot in memory).
  M.borrow = { campaign = M.running(), heroes = {} }
  M.borrow_left = nil   -- the start rewrites player_heroes
  if is_name(t) and M.borrow_leg() and not M.unlocked(t, M.own_open()) then
    M.borrow.heroes[local_pid] = t
    log.info("BORROW %s P%d (locked in own save)", t, local_pid)
  end
  M.set_line(mine, is_name(t) and t or nil, M.running())
end

-- B: this side's open level count in the running game (storage.load_slot:
-- also in a level, where the map is gone).
function M.own_open()
  local storage = package.loaded["storage"]
  if type(storage) ~= "table" or type(storage.load_slot) ~= "function" then return 0 end
  local ok, ud = pcall(storage.load_slot, storage)
  return count_levels(ok and ud or nil)
end

-- B: the hero player pid borrowed this level in campaign c, or nil.
function M.borrowed(pid, c)
  local b = M.borrow
  if type(b) ~= "table" or b.campaign ~= (c or M.running()) then return nil end
  return b.heroes and b.heroes[pid] or nil
end

-- B: xp of t's entity in store, whole in 0..XP_MAX, or nil.
local function hero_xp(store, t)
  local util = package.loaded["mod.util"]
  if type(util) ~= "table" or type(util.find_hero_by_template) ~= "function" then return nil end
  local ok, e = pcall(util.find_hero_by_template, store, t)
  local v = ok and type(e) == "table" and type(e.hero) == "table" and e.hero.xp or nil
  if type(v) ~= "number" or v ~= v or v < 0 or v > M.XP_MAX then return nil end
  return math.floor(v)
end

-- TASK-508, host, at a KR1 level end (a win, a loss, a quit or a restart):
-- each ported hero this start fielded keeps its xp now, the latest end's,
-- for the next start from the map in this session (put_carries), so the
-- gains of the session's levels add up. A restart reads none of it: it
-- starts at its level's start xp (manager decision, no xp farming by
-- restart). Not in a challenge level (the game keeps no xp there, as
-- save_sync.record_ported).
local function keep_carries(store)
  local last = M.last
  if store.level_challenge or type(last) ~= "table" or last.campaign ~= M.running()
      or type(last.heroes) ~= "table" then
    return
  end
  for pid, t in pairs(last.heroes) do
    local xp = is_name(t) and ported_in_kr1(t) and hero_xp(store, t) or nil
    if xp then
      M.ported_end[pid] = M.ported_end[pid] or {}
      M.ported_end[pid][t] = xp
      log.info("XHERO CARRY %s P%s xp=%d (the next level from the map starts here)", t,
        tostring(pid), xp)
    end
  end
end

-- W14: hero t's KR1 xp to keep at a level end (hero_save.kept_xp: its noted
-- start's record plus the xp earned), or nil without hero_save.
local function kr1_kept(store, t, xp)
  local hs = package.loaded["mod.coop.hero_save"]
  if type(hs) ~= "table" or type(hs.kept_xp) ~= "function" then return nil end
  local ok, v = pcall(hs.kept_xp, store, t, xp)
  return ok and whole_in(v, 0, M.XP_MAX) and v or nil
end

-- TASK-507, host, at a level end: a joiner's home status (put_home_statuses)
-- keeps its hero's xp now, as the game keeps the host's own (game_gui.lua
-- restart_game / go_to_map, systems.lua store_hero_xp): its restart starts
-- there, and so does its next start in this session. Not in a challenge
-- level (the game keeps no xp there).
-- TASK-527: also a joiner's status for the hero it played this start (its
-- hero_select's, M.last kept until the next start from the map: a restart
-- runs none). Never in KR1 (its heroes reset each level; a ported one there
-- takes keep_carries), a borrow's (below) or another hero's status.
local function keep_home(store, statuses)
  if store.level_challenge or type(statuses) ~= "table" then return end
  local C = M.running()
  local ls, last = lockstep_mod(), M.last
  local played = C ~= M.HOME_GAME and type(last) == "table" and last.campaign == C
    and type(last.heroes) == "table" and last.heroes or {}
  for pid, st in pairs(statuses) do
    local t = type(st) == "table" and st.home and st.hero or nil
    if not t and type(st) == "table" and not st.borrowed and pid ~= (ls and ls.local_player_id)
        and is_name(st.hero) and played[pid] == st.hero then
      t = st.hero
    end
    local xp = is_name(t) and hero_xp(store, t) or nil
    -- W14: a KR1 home status keeps its record plus the xp earned, never a
    -- floor start's xp (hero_save.kept_xp, as the joiner's own save keeps).
    if xp and C == M.HOME_GAME then xp = kr1_kept(store, t, xp) end
    if xp and xp > (tonumber(st.xp) or 0) then
      if not st.home then
        log.info("KEEP STATUS %s P%s xp=%d (its played hero's, for a restart)", t,
          tostring(pid), xp)
      end
      st.xp = xp
      M.home_xp[pid] = M.home_xp[pid] or {}
      M.home_xp[pid][C] = M.home_xp[pid][C] or {}
      M.home_xp[pid][C][t] = xp
    end
  end
end

-- B, host, at a win, a loss, a quit or a restart (save_sync's game-victory /
-- defeat / quit / restart signals, once per store): each borrow's xp now is
-- kept for its next start in this session (a restart's too). The host's own
-- borrow goes into its own save through hero_save (TASK-477 L1, the one
-- writer: a borrow is never the room hero), never another player's (S5k).
function M.on_level_end(store)
  local ls = lockstep_mod()
  if not (ls and ls.is_host) or type(store) ~= "table" or M.borrow_ended[store] then return end
  M.borrow_ended[store] = true
  if M.refused_claims > 0 then   -- TASK-667: one total line per level
    log.info("Hero claims kept as home picks: %d (no rows here for their game)",
      M.refused_claims)
    M.refused_claims = 0
  end
  keep_carries(store)
  keep_home(store, ls._peer_hero_statuses)
  local b = M.borrow
  if type(b) ~= "table" or b.campaign ~= M.running() then return end
  local statuses = ls._peer_hero_statuses
  for pid, t in pairs(b.heroes or {}) do
    local xp = hero_xp(store, t)
    if xp then
      M.borrow_xp[pid] = M.borrow_xp[pid] or {}
      M.borrow_xp[pid][b.campaign] = M.borrow_xp[pid][b.campaign] or {}
      local by = M.borrow_xp[pid][b.campaign]
      if xp > (by[t] or 0) then by[t] = xp end
      local st = type(statuses) == "table" and statuses[pid] or nil
      if type(st) == "table" and st.borrowed and st.hero == t and xp > (st.xp or 0) then
        st.xp = xp
      end
    end
  end
end

function M.on_game_start(store)
  if type(store) == "table" then M.borrow_ended[store] = nil end
  M.start_logged = nil   -- TASK-668: the next start's joiner line
end

--------------------------------------------------------------------------------
-- The 4 s line
--------------------------------------------------------------------------------

-- The game's own name for hero t (r3, WARDEN-295 2), as the hero room's
-- HeroNameLabel builds it: _(UPPER(info.i18n_key or name) .. "_NAME")
-- (all-desktop/screen_map.lua:4698-4700, i18n_key :149). nil when this
-- game's strings lack it (_ returns the key, all/i18n.lua:38-51): never a
-- made-up name.
function M.hero_name(t)
  local tr = rawget(_G, "_")
  if type(tr) ~= "function" or not is_name(t) then return nil end
  local key = t
  local E = package.loaded["entity_db"]
  -- entities[] read directly: get_template logs an error for an unknown one.
  local tpl = type(E) == "table" and type(E.entities) == "table" and E.entities[t] or nil
  local i18n = type(tpl) == "table" and type(tpl.info) == "table" and tpl.info.i18n_key or nil
  if is_name(i18n) then key = i18n end
  key = string.upper(key) .. "_NAME"
  local ok, word = pcall(tr, key)
  if not ok or type(word) ~= "string" or word == "" or word == key then return nil end
  return word
end

-- The line for this side, or nil: own current pick -> fielded hero in c.
-- No pick (a deselect) and none fielded: nothing stayed home, no line.
-- A name the strings lack drops its part; no name for the fielded hero, no
-- line.
function M.line_text(mine, got, c)
  local place = M.NAMES[c] or tostring(c)
  -- TASK-428 r3: in a One Kingdom, every player hears what they got
  -- (fuse.md 4c); plain co-op keeps r4's lines.
  local rally = rally_session()
  if not got then
    if rally then return "No free hero yet." end
    if not mine then return nil end
    return string.format("No hero for you in %s yet.", place)
  end
  if mine == got or not (mine or rally) then return nil end
  local got_name = M.hero_name(got)
  if not got_name then return nil end
  if not mine then return string.format("%s fights for you in %s.", got_name, place) end
  local mine_name = M.hero_name(mine)
  if not mine_name then return string.format("%s fights in %s.", got_name, place) end
  return string.format("%s stays home this time. %s fights in %s.", mine_name, got_name, place)
end

function M.set_line(mine, got, c)
  local text = M.line_text(mine, got, c)
  if not text then M.line = nil; return end
  M.line = { text = text }
  log.info("Hero line: %s", text)
end

-- A level is the director's shown item (game_gui.game may outlive it).
local function in_level()
  local d = package.loaded["director"]
  local ai = type(d) == "table" and d.active_item or nil
  return type(ai) == "table" and ai.item_name == "game"
end

local function draw_line()
  local hl = package.loaded["mod.coop.hud_label"]
  if type(hl) ~= "table" or type(hl.update) ~= "function" then return end
  local l = M.line
  if not l then return hl.update("hero_home", nil) end
  if not in_level() then return end   -- the 4 s start in the level
  l.started = l.started or now()
  if now() - l.started > M.LINE_S then
    M.line = nil
    return hl.update("hero_home", nil)
  end
  hl.update("hero_home", l.text)
end

-- Each frame (main_hook): the joiner's send-ahead, and the line.
function M.frame()
  local ok, err = pcall(function()
    local ls = lockstep_mod()
    if peer_here(ls) then
      M.connected = true
      if not ls.is_host and not in_level()
          and (M.sent == nil or now() >= (M.recheck_at or 0)) then
        M.recheck_at = now() + M.RECHECK_S
        M.send_ahead(ls)
      end
    elseif M.connected then
      -- The session ended: a peer's records go, the next session sends again.
      M.connected, M.sent = nil, nil
      M.current, M.home = {}, {}
      -- B: the borrows stay in player_heroes past the end (was_borrowed).
      local b = M.borrow
      if type(b) == "table" and type(b.heroes) == "table" and next(b.heroes) then
        M.borrow_left = b.heroes
      end
      M.borrow, M.borrow_xp = nil, {}
      drop_carries(restore_statuses(ls))
    end
    draw_line()
  end)
  if not ok and tostring(err) ~= M._last_err then
    M._last_err = tostring(err)
    log.error("frame: %s", (M._last_err:sub(1, 160):gsub("%c", " ")))
  end
end

return M
