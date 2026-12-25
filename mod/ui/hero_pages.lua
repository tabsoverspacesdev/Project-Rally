-- ui/hero_pages.lua: the hero room's pages, one per game (TASK-488 step 1;
-- docs/research/hero-room-pages.md route (c)). The owner: "when you click the
-- hero room button on the bottom it should have pages that you can go to
-- which will show you the same hero menu for that game".
--
-- Page 1 is KR1's own room (HeroRoomViewKR1), as the HERO ROOM button opens
-- it. When the session holds another game whose room the content side can
-- give (xgame_heroes.room_games / room_kit), the room gets the options
-- screen's arrow at its right edge; it leads to that game's own room:
--   code   KR1's own all-desktop/screen_map.lua (the same bytes in all three
--          2026 exes) run again in a private environment with KR_GAME set to
--          that game, so its `else` branch defines HeroRoomView, HeroSkills
--          and HeroToolTip (:5099-6342). Only HeroRoomView is used. No
--          foreign Lua runs: the file is read from KR1's own install.
--   data   the private chunk's file-top requires (:3-26) get that game's
--          pieces: storage (that game's rally save, read here; writes go to
--          save_sync.page_save), game_settings (its xp curve and skill
--          points), entity_db, data.slot_template, sound_db (room_kit), and
--          hump.timer (the live map timer, so the room's tweens run).
--   art    the room's frames come in tagged ("krf__heroroom_002"); while the
--          page's own code runs (its build and every handler on its views),
--          image_db:s tries the tagged name first (scoped, never while KR1's
--          views run, so the lobby's KR1 faces stay KR1's).
--   pick   Select works as that game's own room does (manager decision,
--          2026-12-19): it sets that game's selected hero in its save, and
--          that is also the session pick (lockstep.send_hero_select with the
--          page's own status, then hero_picks.on_local_pick). A pick another
--          player holds, or one the peer can't load, is refused before the
--          room changes anything.
-- Each page has the arrow back at its left edge (and on to the next page at
-- its right). Esc, Done and the close button close the page as they close
-- the room. Any error inside the page's code is caught at its edge (one line,
-- the page closes); KR1's room is never changed beyond the arrow child.
--
-- TASK-665: inside Frontiers or Origins the running game's own room is page
-- 1 and KR1's room (HeroRoomViewKR1, the chunk's IS_KR1 branch) is a page
-- after it. Its template is the content side's kit.template (a private
-- kui_db stub hands it out; the live kui_db is never touched), its frames
-- kr1__ only (names tagged in a copy of the template, the rest through the
-- scoped lookup with no fallback; a missing frame refuses the page), and
-- its three own classes are lent to _G only while it is built (R5).
--
-- TASK-703: one ring for all three games, KR1 -> Frontiers -> Origins ->
-- KR1 (M.RING), of the running game and its page games. The room opens on
-- the running game's own room; its left arrow goes to the previous game in
-- the ring, its right arrow to the next (with 2 games both go to the other
-- one, with 1 there are none). Left/Right keys do the same, Esc closes; all
-- three wait while the wood fades (back.alpha < 1). A switch never sends a
-- pick. The arrow gap clamps so arrows stay on screen at 4:3 (arrow_gap); a
-- crest above the wood names the game shown, with the achievements page
-- dots as position pips when the atlas has them. A foreign page is refused
-- while the low 2 GB is short (TASK-659's guard).
--
-- No drawing of its own: game views only (KImageButton, GGLabel and the
-- room's own classes), drawn by the map window. Reads other modules from
-- package.loaded only. Never throws out of update().
local M = {}

local log = require("mod.logger").get("HERO_PAGES")

M.HOME_GAME = "kr1"
M.GAMES = { "kr2", "kr3" }                 -- pages after KR1's room, in order
-- Pages after the running game's own room, by running game (TASK-665;
-- TASK-703: both other games everywhere).
M.PAGES_BY_RUNNING = { kr1 = M.GAMES, kr2 = { "kr1", "kr3" }, kr3 = { "kr1", "kr2" } }
-- The switcher's fixed ring order (TASK-703): KR1 -> Frontiers -> Origins.
M.RING = { "kr1", "kr2", "kr3" }
-- Arrow captions (the target game) and the crest (the game shown), always
-- spelled out, so colour is never the only signal.
M.PAGE_NAMES = { kr1 = "Kingdom Rush", kr2 = "Frontiers", kr3 = "Origins" }
M.CREST_NAMES = { kr1 = "Kingdom Rush", kr2 = "Kingdom Rush Frontiers",
  kr3 = "Kingdom Rush Origins" }
-- KR1's room as a page (TASK-665): its class, its template's kui_db name,
-- the classes kui must find in _G while it is built (kui.lua:386; only in
-- the page's env: screen_map.lua:4689, :4780, :4829), and the template keys
-- that name a frame (an animation's frames are prefix_%04i, kui.lua:905).
M.KR1_ROOM_CLASS = "HeroRoomViewKR1"
M.KR1_TEMPLATE = "hero_room_view"
M.KR1_LENT = { "HPAni", "HeroStatDots", "HeroNameLabel" }
M.KR1_FRAME_KEYS = { image_name = true, default_image_name = true, hover_image_name = true,
  click_image_name = true, disable_image_name = true }
M.KR1_MAX_FRAMES = 16384                    -- names one template may need
M.KR1_MAX_DEPTH = 32
M.ROOM_CLASS = "HeroRoomView"
M.FILE = "screen_map.lua"                   -- under KR_PATH_ALL_TARGET
M.DEFAULT_ALL = "all-desktop"

-- Page arrows: the options screen's difficulty arrows (view_options, loaded
-- on the map, screen_map.lua:46; a 19x28 arrow on a 30x30 canvas), at 1.6
-- (30x45) beside the room's wood, centred on its height, ARROW_GAP units
-- clear of its edge; hover grows to 1.1 (no hover frame). The page name sits
-- under the arrow in the room's own Selected label colour.
M.ARROW_PREV = "options_difArrows_0001"
M.ARROW_NEXT = "options_difArrows_0002"
M.ARROW_SCALE = 1.6
M.ARROW_HOVER = 1.1
M.ARROW_GAP = 44
M.ARROW_DOWN = 0.95                         -- pressed (the game's on_down_scale)
-- The fade lock's cap: PopUpView's FADE_IN_TIME 0.5 (gg_views_custom.lua:16)
-- and a margin.
M.FADE_LOCK_MAX = 1.0
-- 4:3 clamp (TASK-703): the gap shrinks to fit the visible width, never
-- under ARROW_GAP_MIN. ARROW_HALF_W: half the arrow at 1.6 (30 * 1.6 / 2).
-- SKILLS_MOVEL: the KRF/KRO skill strip's reach (screen_map.lua:5750),
-- counted on top of their wood as the spec asks (it is inside the wood).
M.ARROW_GAP_MIN = 12
M.ARROW_HALF_W = 24
M.SKILLS_MOVEL = 245
-- The crest strip (TASK-703): the game's name over the position pips,
-- centred above the wood, CREST_CLEAR units clear of its top edge (KR1's
-- big portraits reach 40 units above it, hero_room_view.lua:61), less when
-- the visible height has no room for it (crest_clear), never under
-- CREST_MIN_CLEAR. Pips: the achievements page dots (screen_map.lua:7098-
-- 7101; 50x50 frames), filled for the game shown; only when the running
-- atlas has both, else the name alone.
M.CREST_W, M.CREST_LABEL_H, M.CREST_SIZE = 360, 26, 20
M.CREST_CLEAR, M.CREST_MIN_CLEAR, M.CREST_MARGIN = 40, 4, 8
M.PIP_ON, M.PIP_OFF = "Achievements_page_0003", "Achievements_page_0001"
M.PIP_SCALE, M.PIP_SIZE, M.PIP_STEP, M.PIP_GAP = 0.4, 20, 26, 2
M.CREST_H = M.CREST_LABEL_H + M.PIP_GAP + M.PIP_SIZE
-- TASK-659's low 2 GB guard (world_cache.LOW_FREE_MB / LOW_LARGEST_MB): a
-- foreign page is built only with this much free below 2 GB.
M.LOW_FREE_MB, M.LOW_LARGEST_MB = 37, 4.5
M.CAPTION_W, M.CAPTION_H = 150, 26
M.CAPTION_DY = 34
M.CAPTION_FONT = "button"
M.CAPTION_SIZE = 18
M.CAPTION_COLOR = { 233, 222, 178, 255 }   -- screen_map.lua:5315-5320
-- W23B (TASK-703): GGPanelHeader:initialize styles by the live KR_GAME
-- (gg_views_custom.lua:394-470), so a KR1 or Frontiers page built on the
-- Origins map got Origins' olive h_popup header with its drop shadow. Such a
-- page's headers get the KR1/Frontiers branch back: cream "h" 24 with bands
-- and glow (shader colours 0-1, the game's fc()).
M.HEADER_CLASS = "GGPanelHeader"
M.HEADER_FONT, M.HEADER_SIZE = "h", 24
M.HEADER_TEXT = { 250, 250, 250, 255 }
M.HEADER_BANDS = { p1 = 0.42, p2 = 0.56, margin = 1,
  c1 = { 250, 250, 250, 255 }, c2 = { 232, 223, 176, 255 }, c3 = { 168, 160, 117, 255 } }
M.HEADER_GLOW = { 0, 0, 0, 0.85 }
M.HEADER_GLOW_THICKNESS = 2
M.HEADER_MAX_DEPTH = 32
-- PopUpView:show's end backdrop (gg_views_custom.lua:68-73): set before a
-- page change, so the backdrop doesn't fade out and back in.
M.BACKDROP = { 0, 0, 0, 160 }
-- A row this player can't pick shows as the game shows a locked hero
-- (screen_map.lua:5592-5596): Select hidden, the locked plate (114x38 text,
-- 2 lines, the game's capitals) with why. Keyed by pick_refusal's reason.
M.LOCKED_TAKEN = "TAKEN BY P%d"
M.LOCKED_LACKING = "P%d CAN'T LOAD"
M.LOCKED_OTHER = "NOT AVAILABLE"
-- Event methods KUI calls on a view (kui.lua :1266-1361, :1927-1957).
M.HANDLERS = { "on_click", "on_down", "on_up", "on_enter", "on_exit", "on_focus",
  "on_defocus", "on_keypressed" }
-- A sent status keeps to the receiver's hero_status_ok (command_exec.lua:
-- HOST_VALUE_MAX, MAX_NAME_LEN, MAX_SKILL_LEVEL); 16 keys is S488-1's cap
-- (a hero has 5 skills).
M.STATUS_XP_MAX = 10000000
M.STATUS_NAME_MAX = 64
M.STATUS_RANK_MAX = 3
M.STATUS_SKILLS_MAX = 16

M._window = nil      -- the map window the state below belongs to
M._room = nil        -- KR1's room the arrow was added to
M._room_arrow = nil  -- the arrows, captions and crest on the running room
M._arrows = setmetatable({}, { __mode = "k" })  -- live arrow -> true
M._locked = false    -- arrows shown disabled (the wood is fading)
M._up_view = nil     -- the room up when its fade was first seen
M._up_at = nil       -- love.timer time of that
M._games_sig = nil   -- page games when the arrow was added
M._pages = {}        -- game -> {view, kit}
M._shown = nil       -- game of the page shown, or nil
M._scope = nil       -- tag image_db:s tries first, while page code runs
M._envs = {}         -- game -> {env, holder} (one chunk run per session)
M._chunk = nil       -- KR1's screen_map chunk (loaded once)
M._why = nil         -- last reason logged by note()
M._save_noted = nil  -- one line when save_sync can't save a page
M._session = {}      -- game -> page save while joined (kept for the session)
M._strict = {}       -- tag -> true: in its scope a name is never looked up bare
M._lent_noted = nil  -- one line a session when the KR1 classes are lent
M._balloons = setmetatable({}, { __mode = "k" })  -- TutorialBalloons hidden by a page
M._dv = nil          -- the map's difficulty prompt hidden while a room is up
M.BALLOON_WALK_MAX = 4096  -- views walked looking for balloons

local function loaded(name)
  local m = package.loaded[name]
  return type(m) == "table" and m or nil
end

local function note(why)
  if why == M._why then return end
  M._why = why
  if why then log.info("%s", why) end
end

-- TASK-710 G5: true only when fuse says Classic Co-op (each game's own hero
-- room, no pages, no arrow, no key wrap). Fails closed: no fuse is okr.
local function classic()
  local fuse = loaded("mod.coop.fuse")
  if not (fuse and type(fuse.is_classic) == "function") then return false end
  local ok, on = pcall(fuse.is_classic)
  return ok and on == true
end
M.classic = classic

local function short(err)
  return (tostring(err):match("[^\n]*") or ""):sub(1, 120)
end

local function find_screen_map()
  local util = loaded("mod.util")
  local sm = util and type(util.find_screen_map) == "function" and util.find_screen_map() or nil
  return type(sm) == "table" and sm or nil
end

local function vec(x, y)
  local V = loaded("klua.vector")
  return V and V.v(x, y) or { x = x, y = y }
end

local function copy(t)
  local out = {}
  for k, v in pairs(t) do out[k] = v end
  return out
end

local function deep_copy(t, seen)
  if type(t) ~= "table" then return t end
  seen = seen or {}
  if seen[t] then return seen[t] end
  local out = {}
  seen[t] = out
  for k, v in pairs(t) do out[deep_copy(k, seen)] = deep_copy(v, seen) end
  return out
end

--------------------------------------------------------------------------------
-- Which pages this side shows
--------------------------------------------------------------------------------

-- The running game (hero_picks.running), or nil.
local function running_game()
  local hp = loaded("mod.coop.hero_picks")
  if not (hp and type(hp.running) == "function") then return nil end
  local ok, g = pcall(hp.running)
  return ok and type(g) == "string" and M.PAGES_BY_RUNNING[g] and g or nil
end

-- The games after the running game's own room with a page: the game is in
-- the session (hero_picks.in_set) and the content side can give its room
-- (xgame_heroes.room_games). On KR1 in M.GAMES order; on Frontiers or
-- Origins KR1 (TASK-665). Empty when none.
function M.page_games()
  local hp, xh = loaded("mod.coop.hero_picks"), loaded("mod.content.xgame_heroes")
  if not (hp and type(hp.running) == "function" and type(hp.in_set) == "function") then
    return {}
  end
  local run = running_game()
  if not run then return {} end
  if not (xh and type(xh.room_games) == "function") then return {} end
  local ok, list = pcall(xh.room_games)
  local can = {}
  for _, g in ipairs(ok and type(list) == "table" and list or {}) do can[g] = true end
  local out = {}
  for _, g in ipairs(M.PAGES_BY_RUNNING[run]) do
    local iok, inside = pcall(hp.in_set, g)
    if can[g] and iok and inside then out[#out + 1] = g end
  end
  return out
end

-- The switcher's ring (TASK-703): the running game and its page games
-- (games, page_games() when nil) in M.RING order. Empty off a known game.
function M.ring(games)
  local run = running_game()
  if not run then return {} end
  local have = { [run] = true }
  for _, g in ipairs(games or M.page_games()) do have[g] = true end
  local out = {}
  for _, g in ipairs(M.RING) do
    if have[g] then out[#out + 1] = g end
  end
  return out
end

-- The game dir (-1 left, 1 right) steps from game in ring, wrapping; nil
-- with fewer than 2 games or a game not in it.
function M.ring_step(ring, game, dir)
  local n = type(ring) == "table" and #ring or 0
  if n < 2 then return nil end
  for i, g in ipairs(ring) do
    if g == game then return ring[(i - 1 + dir) % n + 1] end
  end
  return nil
end

-- The arrow gap for a wood wood_w wide on visible_w visible units (extra:
-- the skill strip's reach on KRF/KRO): ARROW_GAP when it fits, else what
-- fits, never under ARROW_GAP_MIN. ARROW_GAP when a size is unknown.
function M.arrow_gap(wood_w, visible_w, extra)
  if type(wood_w) ~= "number" or type(visible_w) ~= "number" then return M.ARROW_GAP end
  local fit = (visible_w - (wood_w + (extra or 0) + 2 * M.ARROW_HALF_W)) / 2
  if fit ~= fit then return M.ARROW_GAP_MIN end
  return math.max(M.ARROW_GAP_MIN, math.min(M.ARROW_GAP, fit))
end

-- How far the crest's bottom sits above the wood's top: CREST_CLEAR when
-- the visible height has room for it, else what fits, never under
-- CREST_MIN_CLEAR. CREST_CLEAR when a size is unknown.
function M.crest_clear(wood_h, visible_h)
  if type(wood_h) ~= "number" or type(visible_h) ~= "number" then return M.CREST_CLEAR end
  local fit = (visible_h - wood_h) / 2 - M.CREST_H - M.CREST_MARGIN
  if fit ~= fit then return M.CREST_MIN_CLEAR end
  return math.max(M.CREST_MIN_CLEAR, math.min(M.CREST_CLEAR, fit))
end

-- nil when a foreign page may be built, else why (free and largest MB):
-- TASK-659's guard on world_cache.low2g. An unreadable walk does not
-- refuse (as world_cache's own guard).
function M.low_memory()
  local wc = loaded("mod.coop.world_cache")
  if not (wc and type(wc.low2g) == "function") then return nil end
  local ok, free, largest = pcall(wc.low2g)
  if not (ok and type(free) == "number" and type(largest) == "number") then return nil end
  if free >= M.LOW_FREE_MB and largest >= M.LOW_LARGEST_MB then return nil end
  return string.format("free=%.1f largest=%.1f", free, largest)
end

--------------------------------------------------------------------------------
-- The tagged-name lookup (scoped)
--------------------------------------------------------------------------------

-- Wraps image_db:s once (original kept on image_db): while M._scope holds a
-- tag, a name whose tagged frame is loaded resolves to it. A strict tag
-- (M._strict, KR1's room in Frontiers or Origins: R8) never falls back to
-- the running game's frame of the same name: a name already tagged goes as
-- it is, any other one as tag .. name, a miss when that isn't loaded. Out of
-- scope it is the original call, untouched.
local function install_lookup()
  local I = loaded("klove.image_db")
  if not I or type(I.s) ~= "function" then return false end
  if I._mp_hero_pages_original_s then return true end
  local original = I.s
  I._mp_hero_pages_original_s = original
  I.s = function(self, name, optional)
    local tag = M._scope
    if tag and type(name) == "string" and type(self) == "table"
        and type(self.db_atlas) == "table" then
      if self.db_atlas[tag .. name] ~= nil then return original(self, tag .. name, optional) end
      if M._strict[tag] then
        if name:sub(1, #tag) == tag then return original(self, name, optional) end
        return original(self, tag .. name, optional)
      end
    end
    return original(self, name, optional)
  end
  return true
end

-- Calls fn(...) with tag in scope; returns pcall's results. The scope before
-- is put back, also when fn throws.
local function scoped(tag, fn, ...)
  local before = M._scope
  M._scope = tag
  local res = { pcall(fn, ...) }
  M._scope = before
  return unpack(res, 1, table.maxn(res))
end

local function hide_page(game)
  local p = M._pages[game]
  if p and p.view then p.view.hidden = true end
  if M._shown == game then M._shown = nil end
end

-- Wraps every event method of view and its children (class methods too, as
-- instance fields) so page code runs in scope and an error stops at the
-- page's edge: one line, the page closes, KUI gets nil.
local function guard_tree(view, game, tag, seen)
  seen = seen or {}
  if type(view) ~= "table" or seen[view] then return end
  seen[view] = true
  for _, name in ipairs(M.HANDLERS) do
    local f = view[name]
    if type(f) == "function" then
      view[name] = function(...)
        local res = { scoped(tag, f, ...) }
        if res[1] then return unpack(res, 2, table.maxn(res)) end
        log.error("hero page %s: %s failed: %s", game, name, short(res[2]))
        hide_page(game)
        return nil
      end
    end
  end
  for _, c in ipairs(type(view.children) == "table" and view.children or {}) do
    guard_tree(c, game, tag, seen)
  end
end

-- 0-255 to the 0-1 colour a shader arg takes (gg_views_custom.lua fc).
local function shader_colour(c)
  return { c[1] / 255, c[2] / 255, c[3] / 255, c[4] / 255 }
end

-- One header in the KR1/Frontiers look (see M.HEADER_CLASS).
local function restyle_header(h, rs)
  local b = M.HEADER_BANDS
  h.colors.text = copy(M.HEADER_TEXT)
  h.font_name, h.font_size = M.HEADER_FONT, M.HEADER_SIZE * rs
  h.shaders = { "p_bands", "p_glow" }
  h.shader_args = {
    { p1 = b.p1, p2 = b.p2, margin = b.margin * rs, c1 = shader_colour(b.c1),
      c2 = shader_colour(b.c2), c3 = shader_colour(b.c3) },
    { glow_color = copy(M.HEADER_GLOW), thickness = M.HEADER_GLOW_THICKNESS * rs },
  }
  h._fitted_font_size = nil
  if h.fit_lines and type(h.do_fit_lines) == "function" then h:do_fit_lines(h.fit_lines) end
  if type(h.redraw) == "function" then h:redraw() end
end

-- Page game's headers in view drawn in their own game's look: only a page
-- on the Origins map needs it (a page is never the running game, so it is a
-- KR1 or Frontiers one). Returns the count restyled.
local function restyle_headers(view)
  if rawget(_G, "KR_GAME") ~= "kr3" then return 0 end
  local GGLabel = rawget(_G, "GGLabel")
  local ref_h = type(GGLabel) == "table" and type(GGLabel.static) == "table"
    and GGLabel.static.ref_h
  local REF_H = rawget(_G, "REF_H")
  local rs = (type(ref_h) == "number" and type(REF_H) == "number" and REF_H > 0)
    and ref_h / REF_H or 1
  local n, seen = 0, {}
  local function walk(v, depth)
    if type(v) ~= "table" or seen[v] or depth > M.HEADER_MAX_DEPTH then return end
    seen[v] = true
    local cls = rawget(v, "class") or v.class
    if type(cls) == "table" and cls.name == M.HEADER_CLASS and type(v.colors) == "table" then
      restyle_header(v, rs)
      n = n + 1
    end
    for _, c in ipairs(type(v.children) == "table" and v.children or {}) do
      walk(c, depth + 1)
    end
  end
  walk(view, 0)
  return n
end

--------------------------------------------------------------------------------
-- Picks
--------------------------------------------------------------------------------

-- t's ported row (xgame_heroes.ROSTER, exact id) or nil.
local function row_of(t)
  local xh = loaded("mod.content.xgame_heroes")
  if type(t) ~= "string" or not xh or type(xh.ROSTER) ~= "table" then return nil end
  for _, row in ipairs(xh.ROSTER) do
    if type(row) == "table" and row.id == t then return row end
  end
  return nil
end

-- The other player holding t, or nil (cross-game heroes S3).
local function holder_of(t, hero, local_pid)
  local ph = type(hero) == "table" and type(hero.player_heroes) == "table"
      and hero.player_heroes or {}
  for pid, tmpl in pairs(ph) do
    if pid ~= local_pid and tmpl == t then return pid end
  end
  return nil
end

-- The pid of a connected peer that didn't load set (transport.peers_have_set),
-- or nil.
local function peer_lacking(set)
  local tr = loaded("mod.net.transport")
  if type(set) ~= "string" or not (tr and type(tr.peers_have_set) == "function") then
    return nil
  end
  local ok, has, pid = pcall(tr.peers_have_set, set)
  if ok and has == false then return tonumber(pid) or 0 end
  return nil
end

-- w22b-03 (w22a-03 leg 4): t is game's own hero on game's page, game being
-- another game of the session than the running one: hero_picks' own rule for
-- a claim of game (room_row, TASK-667: home_game(t) == game and t in the
-- list this side loaded), with hero_picks.in_set judging the session. Such a
-- pick is that game's (on_local_pick(t, game)) and fields when the session
-- plays it, so the running game's port gate (ported_ok) is not asked.
local function home_pick_ok(t, game, hp)
  if type(game) ~= "string" or game == running_game() or type(hp.in_set) ~= "function" then
    return false
  end
  local iok, inside = pcall(hp.in_set, game)
  if not (iok and inside == true) then return false end
  local xh = loaded("mod.content.xgame_heroes")
  if not (xh and type(xh.home_game) == "function" and type(xh.hero_list) == "function") then
    return false
  end
  local gok, home = pcall(xh.home_game, t)
  if not (gok and home == game) then return false end
  local lok, list = pcall(xh.hero_list)
  for _, r in ipairs(lok and type(list) == "table" and list or {}) do
    if type(r) == "table" and r.id == t then return true end
  end
  return false
end

-- nil when t may be this player's session pick, else the reason. game: the
-- page's game (nil: judged as a port of the running game only).
-- It gates Select only: buys follow the game's own lock (own save record).
function M.pick_refusal(t, game)
  local row = row_of(t)
  if not row then return "not a ported hero" end
  local hp = loaded("mod.coop.hero_picks")
  if not (hp and type(hp.ported_ok) == "function") then return "no hero_picks" end
  local ok, fieldable = pcall(hp.ported_ok, t)
  if not (ok and fieldable) and not home_pick_ok(t, game, hp) then
    return "not fieldable this session"
  end
  local ls = loaded("mod.net.lockstep")
  local who = holder_of(t, loaded("mod.coop.hero"), ls and ls.local_player_id)
  -- A pid kept as a string (command_exec :4017, :5752) must not throw: %s.
  if who then return string.format("taken by P%s", tostring(who)) end
  local lacking = peer_lacking(row.set)
  if lacking then return string.format("P%d can't load set %s", lacking, row.set) end
  return nil
end

local function whole_in(v, lo, hi)
  return type(v) == "number" and v == v and v == math.floor(v) and v >= lo and v <= hi
end

-- The page's status of t: {xp, skills} (a copy), or nil. S488-1: only what
-- the receiver's hero_status_ok takes (command_exec.lua), so a corrupt save
-- never makes every peer drop the pick: xp whole in [0, STATUS_XP_MAX], else
-- 0; skills with name keys and whole ranks 0..STATUS_RANK_MAX, the bad ones
-- left out, and none at all past STATUS_SKILLS_MAX keys.
function M.status_of(user_data, t)
  local h = type(user_data) == "table" and type(user_data.heroes) == "table"
      and user_data.heroes or nil
  local st = h and type(h.status) == "table" and h.status[t] or nil
  if type(st) ~= "table" then return nil end
  local skills, n = {}, 0
  for k, v in pairs(type(st.skills) == "table" and st.skills or {}) do
    if type(k) == "string" and #k <= M.STATUS_NAME_MAX and k:match("^[%a_][%w_]*$")
        and whole_in(v, 0, M.STATUS_RANK_MAX) then
      skills[k] = v
      n = n + 1
    end
  end
  if n > M.STATUS_SKILLS_MAX then skills = {} end
  local xp = whole_in(st.xp, 0, M.STATUS_XP_MAX) and st.xp or 0
  return { xp = xp, skills = skills }
end

-- Sends t as this player's pick with the page's status (the hero room's way:
-- lockstep.send_hero_select, then hero_picks.on_local_pick). True when sent.
local function send_pick(game, t, status)
  local ls = loaded("mod.net.lockstep")
  if not (ls and type(ls.send_hero_select) == "function") then
    log.error("hero page pick %s not sent: no lockstep", t)
    return false
  end
  local ok, err = pcall(ls.send_hero_select, t, status)
  if not ok then
    log.error("hero page pick %s not sent: %s", t, short(err))
    return false
  end
  local hp = loaded("mod.coop.hero_picks")
  if hp and type(hp.on_local_pick) == "function" then
    -- The page's game rides along (TASK-667's on_local_pick(name, game)).
    local pok, perr = pcall(hp.on_local_pick, t, game)
    if not pok then log.error("hero page pick not noted: %s", short(perr)) end
  end
  local n = 0
  for _ in pairs(status and status.skills or {}) do n = n + 1 end
  log.info("HERO PAGE pick %s (%s) xp=%s skills=%d", t, game,
    tostring(status and status.xp or "none"), n)
  return true
end

-- This player's session pick, or nil.
local function session_pick()
  local hero, ls = loaded("mod.coop.hero"), loaded("mod.net.lockstep")
  if not (hero and type(hero.get_player_hero) == "function" and ls) then return nil end
  local ok, t = pcall(hero.get_player_hero, ls.local_player_id)
  return ok and type(t) == "string" and t or nil
end

--------------------------------------------------------------------------------
-- The private chunk
--------------------------------------------------------------------------------

-- The page chunk's file-top timer: every method looked up on it is the
-- current map window's (find_screen_map at call time). With no map timer a
-- call does nothing (the page is closing with its map). Any member is
-- called: hump's tween is a callable table (hump/timer.lua:140), not a
-- function (TASK-488: a dropped tween left the portrait under white).
M.live_timer = setmetatable({}, { __index = function(_, key)
  return function(_, ...)
    local sm = find_screen_map()
    local t = sm and type(sm.window) == "table" and sm.window.timer
    local f = type(t) == "table" and t[key]
    if f then return f(t, ...) end
    return nil
  end
end })

-- KR1's own screen_map chunk (its file from KR1's own install, the one the
-- game itself requires), loaded once.
local function screen_map_chunk()
  if M._chunk then return M._chunk end
  local lf = love and love.filesystem
  if not (lf and type(lf.load) == "function") then return nil, "no love.filesystem" end
  local all = rawget(_G, "KR_PATH_ALL_TARGET")
  if type(all) ~= "string" then all = M.DEFAULT_ALL end
  local ok, fn = pcall(lf.load, all .. "/" .. M.FILE)
  if not ok or type(fn) ~= "function" then return nil, "screen_map not loadable" end
  M._chunk = fn
  return fn
end

-- True while this side is a joiner (save_sync: no own saves, the session's
-- record instead).
local function joined()
  local ss = loaded("mod.coop.save_sync")
  if not (ss and type(ss.is_joiner_session) == "function") then return false end
  local ok, j = pcall(ss.is_joiner_session)
  return ok and j == true
end

-- What a save holds that a buy, reset or Select changes: the selected hero
-- and each hero's xp and ranks, in a fixed order. Other fields (the help
-- overlay's seen flag) are not a reason to write.
local function heroes_mark(data)
  local h = type(data) == "table" and type(data.heroes) == "table" and data.heroes or {}
  local names = {}
  for name in pairs(type(h.status) == "table" and h.status or {}) do
    if type(name) == "string" then names[#names + 1] = name end
  end
  table.sort(names)
  local parts = { tostring(h.selected) }
  for _, name in ipairs(names) do
    local st = h.status[name]
    local sk = type(st) == "table" and type(st.skills) == "table" and st.skills or {}
    local keys = {}
    for k in pairs(sk) do
      if type(k) == "string" then keys[#keys + 1] = k end
    end
    table.sort(keys)
    parts[#parts + 1] = name .. ":" .. tostring(type(st) == "table" and st.xp)
    for _, k in ipairs(keys) do parts[#parts + 1] = k .. "=" .. tostring(sk[k]) end
  end
  return table.concat(parts, " ")
end

-- Saves a page's save: save_sync.page_save applies the TASK-477 rules (that
-- game's rally save; while joined, K lines in that game's session record).
-- Only a real change is written (S488-2: never on open, never for the help
-- overlay alone), and never over a save the page made from the template.
-- While joined the page keeps the save for the session (load_save), so a
-- reopened page shows the buys the record holds. False when nothing was
-- written.
local function write_page(holder, data, j)
  if holder.from_template and not j then
    log.info("HERO PAGE save %s: not saved (no rally save yet)", holder.game)
    return false
  end
  local ss = loaded("mod.coop.save_sync")
  if not (ss and type(ss.page_save) == "function") then
    if not M._save_noted then
      M._save_noted = true
      log.info("hero page %s: not saved (save_sync has no page_save)", holder.game)
    end
    return false
  end
  local ok, saved, why = pcall(ss.page_save, holder.game, data)
  if not ok then
    log.error("hero page %s save failed: %s", holder.game, short(saved))
    return false
  end
  log.info("HERO PAGE save %s: %s", holder.game, saved and "written" or tostring(why))
  return saved and true or false
end

local function save_page(holder, data)
  local fp = heroes_mark(data)
  if fp == holder.saved_mark then return false end
  holder.saved_mark = fp
  local j = joined()
  if j then M._session[holder.game] = data end
  local saved = write_page(holder, data, j)
  -- A change to the session pick's status goes out again (its skills ride
  -- the hero_select).
  local t = session_pick()
  local st = t and M.status_of(data, t)
  if st and data.heroes.selected == t then send_pick(holder.game, t, st) end
  return saved
end

-- storage as the page sees it: load_slot gives the page's save table,
-- save_slot goes to save_page. No other storage call reaches KR1's slot.
local function storage_proxy(holder)
  return {
    load_slot = function() return holder.user_data end,
    save_slot = function(_, data) return save_page(holder, data) end,
  }
end

-- game_settings with that game's xp curve and skill points.
local function settings_proxy(kit)
  local GS = loaded("game_settings") or {}
  return setmetatable({ hero_xp_thresholds = kit.xp_thresholds,
    skill_points_for_hero_level = kit.skill_points }, { __index = GS })
end

-- kui_db as KR1's page chunk sees it (R4): get_table gives a copy of the
-- kit's template for the room's name and nil for any other; nothing else.
-- The live kui_db is never read or written.
local function kui_db_stub(holder)
  return {
    get_table = function(_, name)
      if name ~= M.KR1_TEMPLATE or type(holder.template) ~= "table" then return nil end
      return deep_copy(holder.template)
    end,
  }
end

-- Hero stats a page's room shows (TASK-703, R18a). The room's
-- get_hero_stats (screen_map.lua:86-166) makes the hero from the kit's db
-- and calls h.info.fn(h), but that fn is the running game's
-- scripts.hero_basic.get_info_ranged (scripts.lua:1460-1476), whose E is
-- the running game's live db: an Origins hero's bullet is only in the
-- kit's db, so `b` was nil and the page was refused. Each hero the page
-- makes gets an info.fn that can't throw; when the hero's own fn fails or
-- gives no damage, the stats come from its own fields and the kit's db.
M.STATS_TYPE_SOLDIER = 2   -- constants.lua:120, when the global is unset
M._safe_info = setmetatable({}, { __mode = "k" })
M._info_noted = {}

-- The first attack in list (an array) that passes pick, or nil.
local function first_attack(list, pick)
  if type(list) ~= "table" then return nil end
  for _, a in ipairs(list) do
    if type(a) == "table" then
      local min, max, dtype = pick(a)
      if type(min) == "number" and type(max) == "number" then return min, max, dtype end
    end
  end
end

-- hero_basic.get_info_ranged / _melee (scripts.lua:1442-1476) on e with
-- db's templates: the first ranged bullet db has, else the first melee
-- attack (times the unit's damage factor), else 0 - 0. Never throws.
function M.room_info(e, db)
  local h = type(e) == "table" and e or {}
  local health = type(h.health) == "table" and h.health or {}
  local ranged = type(h.ranged) == "table" and h.ranged.attacks
  local min, max, dtype = first_attack(ranged, function(a)
    if a.bullet == nil or type(db) ~= "table" or type(db.get_template) ~= "function" then
      return nil
    end
    local ok, b = pcall(db.get_template, db, a.bullet)
    local bb = ok and type(b) == "table" and b.bullet
    if type(bb) ~= "table" then return nil end
    return bb.damage_min, bb.damage_max, bb.damage_type
  end)
  if not min then
    local melee = type(h.melee) == "table" and h.melee.attacks
    min, max, dtype = first_attack(melee, function(a)
      return a.damage_min, a.damage_max, a.damage_type
    end)
    local f = type(h.unit) == "table" and h.unit.damage_factor
    if min and type(f) == "number" then min, max = min * f, max * f end
  end
  local info = type(h.info) == "table" and h.info or {}
  local stype = rawget(_G, "STATS_TYPE_SOLDIER")
  return { type = stype ~= nil and stype or M.STATS_TYPE_SOLDIER,
    hp = health.hp, hp_max = health.hp_max, damage_min = min or 0, damage_max = max or 0,
    damage_type = dtype, damage_icon = info.damage_icon, armor = health.armor,
    respawn = health.dead_lifetime }
end

-- Gives hero h (just made from db) an info.fn that can't throw. A fn
-- already made safe stays (a template's info table may be shared).
local function guard_info(h, db, game)
  local info = type(h) == "table" and h.info
  if type(info) ~= "table" or type(info.fn) ~= "function" or M._safe_info[info.fn] then
    return
  end
  local own = info.fn
  local function safe(e, ...)
    local ok, r = pcall(own, e, ...)
    if ok and type(r) == "table" and r.damage_min ~= nil and r.damage_max ~= nil then
      return r
    end
    local name = type(e) == "table" and tostring(e.template_name) or "?"
    local key = tostring(game) .. ":" .. name
    if not M._info_noted[key] then
      M._info_noted[key] = true
      log.info("HERO PAGE %s: %s stats from the room's own templates (%s)", tostring(game),
        name, ok and "no damage" or short(r))
    end
    return M.room_info(e, db)
  end
  M._safe_info[safe] = true
  info.fn = safe
end

-- entity_db as a page's chunk sees it: db, whose methods run on db itself,
-- and every hero it makes goes through guard_info.
local function room_db(db, game)
  local proxy, wrapped = {}, {}
  return setmetatable(proxy, { __index = function(_, k)
    local v = db[k]
    if type(v) ~= "function" then return v end
    if not wrapped[k] then
      wrapped[k] = function(self, ...)
        if self == proxy then self = db end
        if k ~= "create_entity" then return v(self, ...) end
        local h = v(self, ...)
        guard_info(h, db, game)
        return h
      end
    end
    return wrapped[k]
  end })
end

-- The env of game's chunk run (once per session per game): {env, holder}.
-- holder carries the page data the proxies read (set again each build).
local function chunk_env(game, kit)
  local have = M._envs[game]
  if have then return have end
  local fn, why = screen_map_chunk()
  if not fn then return nil, why end
  local holder = { game = game }
  local live_require = require
  -- The chunk binds its timer once (screen_map.lua:24) and runs once per
  -- session, but a One Kingdom switch drops screen_map and the next map has
  -- a new window timer (fuse_switch.drop_screens): each call goes to the
  -- timer of the map shown when it is made.
  local timer_proxy = { new = function() return M.live_timer end }
  local proxies = {
    storage = storage_proxy(holder),
    game_settings = settings_proxy(kit),
    entity_db = room_db(kit.db, game),
    sound_db = kit.sound or loaded("sound_db"),
    ["data.slot_template"] = kit.slot_template,
    ["hump.timer"] = timer_proxy,
  }
  if game == M.HOME_GAME then proxies["klove.kui_db"] = kui_db_stub(holder) end
  local env = setmetatable({ KR_GAME = game }, { __index = _G })
  env.require = function(name)
    local p = proxies[name]
    if p ~= nil then return p end
    return live_require(name)
  end
  setfenv(fn, env)
  local ok, err = pcall(fn, "screen_map")
  if not ok then return nil, "chunk: " .. short(err) end
  local room_class = game == M.HOME_GAME and M.KR1_ROOM_CLASS or M.ROOM_CLASS
  if type(rawget(env, room_class)) ~= "table" then return nil, "no " .. room_class end
  if game == M.HOME_GAME then
    for _, name in ipairs(M.KR1_LENT) do
      if type(rawget(env, name)) ~= "table" then return nil, "no " .. name end
    end
  end
  -- HeroNameLabel reads the file's map_data local, set only by
  -- screen_map:init (:199, :4695): give it that game's names config.
  local init = env.HeroNameLabel and env.HeroNameLabel.__declaredMethods
      and env.HeroNameLabel.__declaredMethods.initialize
  local set = false
  for i = 1, 60 do
    local name = type(init) == "function" and debug.getupvalue(init, i)
    if not name then break end
    if name == "map_data" then
      debug.setupvalue(init, i, { hero_names_config = kit.names_config })
      set = true
      break
    end
  end
  if not set then return nil, "no map_data upvalue" end
  have = { env = env, holder = holder }
  M._envs[game] = have
  return have
end

local function file_exists(name)
  local lf = love and love.filesystem
  if not (lf and type(lf.exists) == "function") then return false end
  local ok, r = pcall(lf.exists, name)
  return ok and r == true
end

-- That game's save, and true when it is the template: while joined, the
-- page's save kept this session; else its rally file (hero_picks.save_name),
-- or a copy of its slot template when the player has none yet (never
-- written: save_page). A rally file that is there but doesn't load gives
-- nil and why (S488-2: no page, so nothing can replace it).
local function load_save(game, kit)
  if joined() and M._session[game] then return M._session[game], false end
  local hp, storage = loaded("mod.coop.hero_picks"), loaded("storage")
  local name = hp and type(hp.save_name) == "function" and hp.save_name(game) or nil
  if type(name) ~= "string" then return nil, "no save name" end
  if file_exists(name) then
    local ok, data = false, nil
    if storage and type(storage.load_lua) == "function" then
      ok, data = pcall(storage.load_lua, storage, name)
    end
    if ok and type(data) == "table" and type(data.heroes) == "table" then return data, false end
    return nil, "rally save unreadable"
  end
  return deep_copy(kit.slot_template), true
end

--------------------------------------------------------------------------------
-- Views
--------------------------------------------------------------------------------

local function play_click()
  local S = loaded("sound_db")
  if S and type(S.queue) == "function" then pcall(S.queue, S, "GUIButtonCommon") end
end

local busy  -- defined below (the wood is fading)

local function disabled(view)
  return type(view.is_disabled) == "function" and view:is_disabled()
end

local function set_scale(view, k)
  view.scale = vec(M.ARROW_SCALE * k, M.ARROW_SCALE * k)
end

-- An arrow at (x, y) on parent with its caption under it; click: on_click()
-- (not while busy). Hover 1.1, pressed 0.95, disabled with the game's tint
-- while the wood fades (step).
local function add_arrow(parent, name, x, y, caption, on_click)
  local KImageButton, GGLabel = rawget(_G, "KImageButton"), rawget(_G, "GGLabel")
  local a = KImageButton:new(name, name)
  a.anchor = vec(a.size.x / 2, a.size.y / 2)
  a.scale = vec(M.ARROW_SCALE, M.ARROW_SCALE)
  a.pos = vec(x, y)
  a.on_enter = function(self)
    if not disabled(self) then set_scale(self, M.ARROW_HOVER) end
  end
  a.on_exit = function(self) set_scale(self, 1) end
  a.on_down = function(self)
    if not disabled(self) then set_scale(self, M.ARROW_DOWN) end
  end
  a.on_up = function(self)
    if not disabled(self) then set_scale(self, M.ARROW_HOVER) end
  end
  -- nil: the click stops here (kui.lua:1361, a true return passes it on).
  -- KR1's room arrow has no guard around it (KUI's mouse handler would get
  -- the error): any throw in the page change ends here, one line.
  a.on_click = function()
    if busy() then return nil end
    play_click()
    local ok, err = pcall(on_click)
    if not ok then log.error("hero page arrow %s failed: %s", tostring(caption), short(err)) end
  end
  M._arrows[a] = true
  if M._locked and type(a.disable) == "function" then a:disable() end
  parent:add_child(a)
  local cap = GGLabel:new(vec(M.CAPTION_W, M.CAPTION_H))
  cap.pos = vec(x - M.CAPTION_W / 2, y + M.CAPTION_DY)
  cap.font_name = M.CAPTION_FONT
  cap.font_size = M.CAPTION_SIZE
  cap.text_align = "center"
  cap.vertical_align = "middle"
  cap.fit_lines = 1
  cap.colors.text = copy(M.CAPTION_COLOR)
  cap.text = caption
  cap.propagate_on_click, cap.propagate_on_down, cap.propagate_on_up = true, true, true
  parent:add_child(cap)
  return a, cap
end

local open_page  -- defined below (arrows on pages call it)

-- KR1's room again, from a page.
local function back_to_room()
  local room = M._room
  for g in pairs(M._pages) do hide_page(g) end
  if not room then return end
  room.colors.background = copy(M.BACKDROP)
  if room.hidden then room:show() end
end

-- A room's wood as PopUpView finds it (gg_views_custom.lua:51): the back
-- field (HeroRoomView, screen_map.lua:5126), else the child "back" (KR1's
-- template, 920x752). nil when neither.
local function back_of(room)
  if type(room) ~= "table" then return nil end
  local back = room.back
  if type(back) ~= "table" and type(room.get_child_by_id) == "function" then
    back = room:get_child_by_id("back")
  end
  return type(back) == "table" and type(back.size) == "table" and back or nil
end

-- The game and view of the room up (a page shown, else the running room),
-- or nil.
local function current()
  local p = M._shown and M._pages[M._shown]
  if p and p.view and not p.view.hidden then return M._shown, p.view end
  local room = M._room
  if type(room) == "table" and not room.hidden then return running_game(), room end
  return nil
end

-- love.timer's clock in seconds, or nil.
local function clock()
  local t = love and love.timer
  if not (t and type(t.getTime) == "function") then return nil end
  local ok, now = pcall(t.getTime)
  return ok and type(now) == "number" and now or nil
end

-- True while the room up is fading in (PopUpView tweens its wood's alpha,
-- gg_views_custom.lua:56-62; a build is synchronous), for at most
-- FADE_LOCK_MAX s after that room came up, so a tween that never ends
-- can't lock the switcher and Esc for good. Never with no clock.
busy = function()
  local _, view = current()
  local back = view and back_of(view)
  local a = back and back.alpha
  if not (type(a) == "number" and a < 1) then
    M._up_view = nil  -- the next fade of the same room starts its own cap
    return false
  end
  local now = clock()
  if not now then return false end
  if view ~= M._up_view then M._up_view, M._up_at = view, now end
  return now - M._up_at < M.FADE_LOCK_MAX
end
M.busy = busy

-- The ring's game target shown: the running game's own room, else its page.
local function go(target)
  if target == running_game() then
    back_to_room()
    return true
  end
  return open_page(target)
end
M.go = go

-- The crest over back: the game's name, and the ring's pips when the
-- running atlas has the dots (else none). Returns its views.
local function add_crest(back, game, ring, sm)
  local GGLabel, KImageView = rawget(_G, "GGLabel"), rawget(_G, "KImageView")
  local cx = back.size.x / 2
  local bottom = -M.crest_clear(back.size.y, sm and sm.sh)
  local label = GGLabel:new(vec(M.CREST_W, M.CREST_LABEL_H))
  label.pos = vec(cx - M.CREST_W / 2, bottom - M.CREST_H)
  label.font_name, label.font_size = M.CAPTION_FONT, M.CREST_SIZE
  label.text_align, label.vertical_align, label.fit_lines = "center", "middle", 1
  label.colors.text = copy(M.CAPTION_COLOR)
  label.text = M.CREST_NAMES[game] or tostring(game)
  label.propagate_on_click, label.propagate_on_down, label.propagate_on_up = true, true, true
  back:add_child(label)
  local out = { label }
  local I = loaded("klove.image_db")
  local atlas = I and type(I.db_atlas) == "table" and I.db_atlas or nil
  if not (atlas and atlas[M.PIP_ON] ~= nil and atlas[M.PIP_OFF] ~= nil) then return out end
  local n = #ring
  for i, g in ipairs(ring) do
    local pip = KImageView:new(g == game and M.PIP_ON or M.PIP_OFF)
    pip.anchor = vec(pip.size.x / 2, pip.size.y / 2)
    pip.scale = vec(M.PIP_SCALE, M.PIP_SCALE)
    pip.pos = vec(cx + (i - (n + 1) / 2) * M.PIP_STEP, bottom - M.PIP_SIZE / 2)
    pip.propagate_on_click, pip.propagate_on_down, pip.propagate_on_up = true, true, true
    back:add_child(pip)
    out[#out + 1] = pip
  end
  return out
end

-- The ring's arrows and crest on back, the wood of game's room: left to
-- the previous game, right to the next, the gap clamped to the visible
-- width. Nothing with fewer than 2 games. Returns the views added.
local function ring_arrows(back, game, ring, sm)
  local prev, nxt = M.ring_step(ring, game, -1), M.ring_step(ring, game, 1)
  if not (prev and nxt) then return {} end
  local gap = M.arrow_gap(back.size.x, sm and sm.sw,
    game == M.HOME_GAME and 0 or M.SKILLS_MOVEL)
  local y = back.size.y / 2
  local a, ac = add_arrow(back, M.ARROW_PREV, -gap, y, M.PAGE_NAMES[prev],
    function() go(prev) end)
  local b, bc = add_arrow(back, M.ARROW_NEXT, back.size.x + gap, y, M.PAGE_NAMES[nxt],
    function() go(nxt) end)
  local out = { a, ac, b, bc }
  for _, v in ipairs(add_crest(back, game, ring, sm)) do out[#out + 1] = v end
  return out
end

-- The ring's arrows on a page's wood.
local function page_arrows(view, game, ring, sm)
  local back = back_of(view)
  if not back then error("no back view", 0) end
  ring_arrows(back, game, ring, sm)
end

-- The hero template of a room row (map_data hero_data: its `name` field is
-- the template, never a player's name), or nil.
local function row_hero(hd)
  if type(hd) ~= "table" or type(hd.name) ~= "string" then return nil end
  return hd.name
end

-- The locked plate's text for a pick_refusal reason.
function M.locked_text(why)
  local p = tostring(why):match("^taken by P(%d+)$")
  if p then return string.format(M.LOCKED_TAKEN, tonumber(p)) end
  p = tostring(why):match("^P(%d+) can't load set ")
  if p then return string.format(M.LOCKED_LACKING, tonumber(p)) end
  return M.LOCKED_OTHER
end

-- After the room's own construct_hero(index): a row the room offers to
-- Select (Select shown; hidden on the selected row and a level-locked one)
-- but this player can't pick gets the locked look.
local function lock_refused(view, holder, index, game)
  local but, plate = view.select_but, view.locked_spr
  if not (but and plate and plate.l_text) or but.hidden then return end
  local why = M.pick_refusal(row_hero(holder.rows[index]), game)
  if not why then return end
  but.hidden = true
  plate.hidden = false
  plate.l_text.text = M.locked_text(why)
  plate.l_text.fit_lines = 2
  if view.help_select then
    view.back:remove_child(view.help_select)
    view.help_select = nil
  end
end

-- construct_hero runs on build (:5432), on a face click (:5216) and after a
-- select or buy (:5854, :5938, through screen_map.hero_room = view).
local function hook_locked(view, holder, game)
  local original = view.construct_hero
  if type(original) ~= "function" then error("no construct_hero", 0) end
  view.construct_hero = function(self, index, ...)
    local r = original(self, index, ...)
    lock_refused(self, holder, index, game)
    return r
  end
  lock_refused(view, holder, view.selected_index, game)
end

-- Select on a page: refused before the room changes anything when the hero
-- can't be this player's pick (the row then gets the locked look, as it
-- would have had if the refusal came after it was shown); else the room's
-- own select, then the pick.
local function hook_select(view, game, holder)
  local but = view.select_but
  local original = but and but.on_click
  if type(original) ~= "function" then error("no select button", 0) end
  but.on_click = function(...)
    local t = row_hero(holder.rows[view.selected_index])
    local why = M.pick_refusal(t, game)
    if why then
      log.info("HERO PAGE pick %s (%s) refused: %s", tostring(t), game, why)
      lock_refused(view, holder, view.selected_index, game)
      return nil
    end
    local r = original(...)
    if view.real_selected == view.selected_index then
      send_pick(game, t, M.status_of(holder.user_data, t))
    end
    return r
  end
end

--------------------------------------------------------------------------------
-- KR1's room as a page (TASK-665)
--------------------------------------------------------------------------------

-- nil when t may be this player's KR1 pick from KR1's page, else the reason.
-- The heroes are KR1's own (holder.rows), not ports: no ROSTER row, no
-- ported_ok and no set to load. The room's own level lock (screen_map :5031)
-- stays the room's.
local function kr1_refusal(t, holder)
  local found = false
  for _, row in ipairs(type(holder) == "table" and holder.rows or {}) do
    if type(row) == "table" and row.name == t and type(t) == "string" then
      found = true
      break
    end
  end
  if not found then return "not a KR1 hero" end
  local ls = loaded("mod.net.lockstep")
  local who = holder_of(t, loaded("mod.coop.hero"), ls and ls.local_player_id)
  if who then return string.format("taken by P%s", tostring(who)) end
  return nil
end

-- KR1's room's own buttons and label (template ids, screen_map.lua:4960).
local function kr1_child(view, id)
  local c = view:get_child_by_id(id)
  return type(c) == "table" and c or nil
end

-- After KR1's room shows a hero (show_hero :5000): a hero the room offers to
-- Select but this player can't pick gets the room's own locked look (its
-- unlock label with why, Select hidden), as a level-locked hero has.
local function kr1_lock(view, holder)
  local bs = kr1_child(view, "hero_room_sel_select")
  local ll = kr1_child(view, "hero_room_sel_locked")
  if not (bs and ll) or bs.hidden then return end
  local why = kr1_refusal(view.hero_shown, holder)
  if not why then return end
  if not view._mp_lock_logged then
    view._mp_lock_logged = true
    log.info("HERO PAGE kr1 lock: %s hidden Select: %s", tostring(view.hero_shown), why)
  end
  bs.hidden = true
  ll.hidden = false
  ll.text = M.locked_text(why)
end

-- TASK-702 on KR1's page: ui/kr1_hero_skills' 5-slot panel for the hero
-- shown (view._mp_kr1_skills), from the page's KR1 save. Buys and Reset go
-- through save_page (the page's mark, the joiner's session save, the pick
-- sent again); read-only on a save made from the template (never written).
local function kr1_skills(view, holder)
  local ks = loaded("mod.ui.kr1_hero_skills")
  if not (ks and type(ks.attach_page) == "function") then
    note("hero page kr1: no skill panel (ui/kr1_hero_skills not loaded)")
    return
  end
  local function save()
    local before = holder.saved_mark
    if save_page(holder, holder.user_data) then return true end
    holder.saved_mark = before  -- the panel puts the rank back: the next try writes
    return false, "page save not written"
  end
  ks.attach_page(view, view.hero_shown, holder.user_data, holder.rows,
    { save = save, read_only = holder.from_template and not joined() or nil })
end

-- Select on KR1's page: refused before the room changes anything when the
-- hero can't be this player's pick; else the room's own select_hero (:5072,
-- the save's hero), then the pick with game "kr1".
local function hook_kr1(view, game, holder)
  local bs = kr1_child(view, "hero_room_sel_select")
  local original = bs and bs.on_click
  if type(original) ~= "function" then error("no select button", 0) end
  local show = view.show_hero
  if type(show) ~= "function" then error("no show_hero", 0) end
  view.show_hero = function(self, ...)
    local r = show(self, ...)
    kr1_lock(self, holder)
    kr1_skills(self, holder)
    return r
  end
  bs.on_click = function(...)
    local t = view.hero_shown
    local why = kr1_refusal(t, holder)
    if why then
      log.info("HERO PAGE pick %s (%s) refused: %s", tostring(t), game, why)
      kr1_lock(view, holder)
      return nil
    end
    local r = original(...)
    local h = type(holder.user_data) == "table" and holder.user_data.heroes
    if type(h) == "table" and h.selected == t then
      send_pick(game, t, M.status_of(holder.user_data, t))
    end
    return r
  end
  -- The first show_hero ran inside the build (:4985), before the hook.
  kr1_lock(view, holder)
end

-- Frame names of one animation table, as kui's animation_frame makes them
-- (kui.lua:905-950), added to out. False when it isn't a plain one.
local function animation_names(a, out)
  if type(a.prefix) ~= "string" then return false end
  local frames = {}
  if type(a.frames) == "table" then
    for _, f in ipairs(a.frames) do frames[#frames + 1] = f end
  else
    for _, f in ipairs(type(a.pre) == "table" and a.pre or {}) do frames[#frames + 1] = f end
    local from, to = a.from or 1, a.to
    if to ~= nil then
      if type(from) ~= "number" or type(to) ~= "number" then return false end
      local inc = from > to and -1 or 1
      if math.abs(to - from) > M.KR1_MAX_FRAMES then return false end
      for i = from, to, inc do frames[#frames + 1] = i end
    end
    for _, f in ipairs(type(a.post) == "table" and a.post or {}) do frames[#frames + 1] = f end
  end
  for _, f in ipairs(frames) do
    if type(f) ~= "number" or #out >= M.KR1_MAX_FRAMES then return false end
    out[#out + 1] = string.format("%s_%04i", a.prefix, f)
  end
  return true
end

-- In t (a copy of KR1's template): every frame name (M.KR1_FRAME_KEYS and
-- each animation's prefix) gets tag in front, so kui and the draw resolve
-- KR1's frame by its own name with no scope (an animation re-resolves each
-- draw, kui.lua:830). Returns the tagged names the room will draw, or nil
-- and why.
local function tag_template(t, tag)
  local names, stack = {}, { { t, 1 } }
  while #stack > 0 do
    local node, depth = unpack(table.remove(stack))
    if depth > M.KR1_MAX_DEPTH then return nil, "template too deep" end
    for k, v in pairs(node) do
      if M.KR1_FRAME_KEYS[k] and type(v) == "string" then
        if v:sub(1, #tag) ~= tag then v = tag .. v end
        node[k] = v
        names[#names + 1] = v
      elseif k == "animation" and type(v) == "table" then
        if type(v.prefix) == "string" and v.prefix:sub(1, #tag) ~= tag then
          v.prefix = tag .. v.prefix
        end
        if not animation_names(v, names) then return nil, "bad animation" end
      elseif type(v) == "table" then
        stack[#stack + 1] = { v, depth + 1 }
      end
    end
  end
  return names
end

-- The first of names that isn't a loaded frame, or nil (R8: a miss refuses
-- the page, never a frame of the running game in its place).
local function first_missing(names)
  local I = loaded("klove.image_db")
  local atlas = I and type(I.db_atlas) == "table" and I.db_atlas or nil
  if not atlas then return "(no image db)" end
  for _, name in ipairs(names) do
    if atlas[name] == nil then return name end
  end
  return nil
end

-- R5: kui finds a template child's class in the real _G (kui.lua:386), and
-- KR1's HPAni / HeroStatDots / HeroNameLabel live only in the page's env.
-- Lends exactly those names to _G for fn(...) and puts back what was there
-- (nil too) whether fn returns or throws. fn must not yield. Returns fn's
-- results, or throws its error after the names are back.
local function with_lent(env, fn, ...)
  local saved = {}
  for i, name in ipairs(M.KR1_LENT) do saved[i] = rawget(_G, name) end
  for _, name in ipairs(M.KR1_LENT) do rawset(_G, name, rawget(env, name)) end
  local res = { pcall(fn, ...) }
  for i, name in ipairs(M.KR1_LENT) do rawset(_G, name, saved[i]) end
  if not M._lent_noted then
    M._lent_noted = true
    log.info("HERO PAGE kr1: %s lent to the build only", table.concat(M.KR1_LENT, ", "))
  end
  if not res[1] then error(res[2], 0) end
  return unpack(res, 2, table.maxn(res))
end

-- KR1's room from the kit's template, as the KR1 map builds it (:711-725):
-- HeroRoomViewKR1:new_from_table, 1920x1080, centred across the map.
-- Returns pcall-style ok, view.
local function build_kr1(ce, kit, sm)
  local tt = ce.env.require("klove.kui_db"):get_table(M.KR1_TEMPLATE, {})
  if type(tt) ~= "table" then return false, "no template" end
  local names, why = tag_template(tt, kit.tag)
  if not names then return false, why end
  local miss = first_missing(names)
  if miss then return false, "frame " .. miss .. " missing" end
  M._strict[kit.tag] = true
  local klass = ce.env[M.KR1_ROOM_CLASS]
  local ok, view = scoped(kit.tag, with_lent, ce.env, function()
    return klass:new_from_table(tt)
  end)
  if ok then view.pos = vec((sm.sw - view.size.x) / 2, 0) end
  return ok, view
end

-- The kit's fields every page needs; KR1's room also its template, the
-- others their curve (KR1's room has no skills).
local function kit_ok(game, kit)
  if type(kit.tag) ~= "string" or type(kit.rows) ~= "table" or type(kit.db) ~= "table"
      or type(kit.slot_template) ~= "table" then
    return false
  end
  if game == M.HOME_GAME then return type(kit.template) == "table" end
  return type(kit.xp_thresholds) == "table" and type(kit.skill_points) == "table"
end

-- w22b-03 (BUG-22-4): a page's room is a fresh view of another game's save,
-- so its first-visit help (hero_help, screen_map.lua:5441-5531: the tinted
-- sheet with the "Select and train abilities" and "Click to select"
-- balloons) sat on the skill bar and outside the wood. Hidden on the page
-- only: its seen flag is never written, and the game's own room keeps it.
local function hide_room_help(view, game)
  local help = view.hero_help
  if type(help) ~= "table" or help.hidden then return end
  help.hidden = true
  log.debug("HERO PAGE %s: first-visit help hidden", tostring(game))
end

-- W31A-01 (QA w30a-03, TASK-665): KR1's template adds the "HERO ROOM"
-- header to the wood before hero_portraits (kr1-desktop kui_templates
-- hero_room_view.lua:16-30), and the portraits hang 40 units above the wood,
-- so Gerald's sword drew over the title ("HERO ROO"). The header moves to
-- just above the portraits (KObject:add_child(c, idx), kui.lua:450). Returns
-- whether it moved.
M.ROOM_TITLE_KEY, M.PORTRAITS_ID = "HERO ROOM", "hero_portraits"
local function title_over_portraits(view)
  local back = type(view) == "table" and type(view.get_child_by_id) == "function"
    and view:get_child_by_id("back") or nil
  local kids = type(back) == "table" and back.children
  if type(kids) ~= "table" or type(back.add_child) ~= "function" then return false end
  local title_i, portraits_i
  for i, c in ipairs(kids) do
    if type(c) == "table" then
      if c.id == M.PORTRAITS_ID then portraits_i = i end
      if not title_i and c.text_key == M.ROOM_TITLE_KEY then title_i = i end
    end
  end
  if not (title_i and portraits_i and title_i < portraits_i) then return false end
  local title = table.remove(kids, title_i)
  back:add_child(title, portraits_i)
  return true
end
M.title_over_portraits = title_over_portraits

-- Any shown TutorialBalloon (game_gui.lua:5897, instance.class) under root,
-- hidden while a page is up and kept in M._balloons to show again (walks
-- shown views only, at most M.BALLOON_WALK_MAX). Returns how many.
local function hide_balloons(root)
  local cls = rawget(_G, "TutorialBalloon")
  if type(root) ~= "table" or type(cls) ~= "table" then return 0 end
  local n, walked, stack = 0, 0, { root }
  while #stack > 0 and walked < M.BALLOON_WALK_MAX do
    local v = table.remove(stack)
    walked = walked + 1
    if type(v) == "table" and not v.hidden then
      if v.class == cls then
        v.hidden = true
        M._balloons[v] = true
        n = n + 1
      elseif type(v.children) == "table" then
        for _, c in ipairs(v.children) do stack[#stack + 1] = c end
      end
    end
  end
  if n > 0 then log.info("HERO PAGE: %d tutorial balloon(s) hidden while a page is up", n) end
  return n
end

-- The balloons hide_balloons hid, shown again unless taken off or shown since.
local function restore_balloons()
  for b in pairs(M._balloons) do
    if b.parent ~= nil and b.hidden == true then b.hidden = false end
  end
  M._balloons = setmetatable({}, { __mode = "k" })
end

-- w22b-03 (BUG-22-4, client heropage7_1 / 7_3): the map's first-visit
-- DIFFICULTY LEVEL prompt (sm.difficulty_view, a PopUpView shown while
-- user_data.difficulty is nil, screen_map.lua:787-788) and a hero room or
-- page are never up together: while one is up the prompt is hidden (its fade
-- timers cancelled) ...
local function defer_difficulty(sm)
  local dv = sm.difficulty_view
  if type(dv) ~= "table" or dv.hidden or not current() then return end
  if type(dv.cancel_timers) == "function" then pcall(dv.cancel_timers, dv) end
  dv.hidden = true
  M._dv = dv
  log.info("HERO PAGE: difficulty prompt deferred while the hero room is up")
end

-- ... and shown again (its own show, the fade in) once none is, while it is
-- still unanswered on this map's window.
local function restore_difficulty(sm)
  local dv = M._dv
  if not dv or current() then return end
  M._dv = nil
  if not (sm and dv.hidden and dv.parent ~= nil and dv.parent == sm.window) then return end
  local ud = sm.user_data
  if type(ud) == "table" and ud.difficulty ~= nil then return end
  local ok, err = pcall(dv.show, dv)
  if ok then
    log.info("HERO PAGE: difficulty prompt shown again")
  else
    log.error("hero pages: difficulty prompt not shown again: %s", short(err))
  end
end

-- Builds game's page on the map window (a new view on each open, so it
-- shows the save as it is now). Returns the view, or nil and why.
local function build_page(game, sm, ring)
  local xh = loaded("mod.content.xgame_heroes")
  if not (xh and type(xh.room_kit) == "function") then return nil, "no room_kit" end
  local kok, kit, kwhy = pcall(xh.room_kit, game)
  if not kok then return nil, "room_kit: " .. short(kit) end
  if type(kit) ~= "table" then return nil, "room_kit: " .. tostring(kwhy) end
  if not kit_ok(game, kit) then return nil, "room_kit incomplete" end
  if not install_lookup() then return nil, "no image db" end
  local ce, why = chunk_env(game, kit)
  if not ce then return nil, why end
  local holder = ce.holder
  local data, from_template = load_save(game, kit)
  if not data then return nil, from_template end
  holder.rows, holder.user_data, holder.from_template = kit.rows, data, from_template
  holder.template = kit.template
  holder.saved_mark = heroes_mark(data)
  local psm = ce.env.screen_map
  psm.window, psm.sw, psm.sh = sm.window, sm.sw, sm.sh
  psm.user_data, psm.hero_data, psm.hero_room = holder.user_data, kit.rows, nil
  -- The map widgets the room sets (:5163, :5385-5391, :5411; KR1's room
  -- :4994-4996, :5065, :5092) are the running map's button face and skill
  -- star: the page keeps them to itself. A KR1 pick never sets a
  -- mapButtons_portrait_hero frame on a Frontiers or Origins map (R8).
  psm.hero_icon_portrait = { hidden = true, set_image = function() end }
  psm.skill_label = { text = "" }
  psm.skill_star = { hidden = true }
  local ok, view
  if game == M.HOME_GAME then
    ok, view = build_kr1(ce, kit, sm)
  else
    ok, view = scoped(kit.tag, function() return ce.env.HeroRoomView:new(sm.sw, sm.sh) end)
  end
  if not ok then return nil, "room: " .. short(view) end
  psm.hero_room = view
  if game == M.HOME_GAME then
    hook_kr1(view, game, holder)
    local tok, moved = pcall(title_over_portraits, view)
    if not tok then log.error("hero page %s title: %s", game, short(moved))
    elseif moved then log.info("HERO PAGE %s: title above the portraits", game) end
  else
    -- No selected hero leaves the cursor at an unset spot (:5176): the first.
    local over = view.hero_select and view.hero_select.over
    if over and over.pos and over.pos.x == nil then over.pos = view:hero_thumb_pos(1) end
    hook_select(view, game, holder)
    hook_locked(view, holder, game)
  end
  hide_room_help(view, game)
  local hok, hn = pcall(restyle_headers, view)
  if not hok then log.error("hero page %s headers: %s", game, short(hn))
  elseif hn > 0 then log.info("HERO PAGE %s: %d headers in its own look", game, hn) end
  page_arrows(view, game, ring, sm)
  guard_tree(view, game, kit.tag)
  -- The first show_hero ran in the build. The panel comes after guard_tree:
  -- its frames are another set than kr1__ and its handlers run unscoped.
  if game == M.HOME_GAME then kr1_skills(view, holder) end
  sm.window:add_child(view)
  return view, kit
end

-- Shows game's page (built fresh), hiding KR1's room and any other page.
open_page = function(game)
  local sm = find_screen_map()
  if not (sm and sm.window == M._window) then return false end
  -- Before room_kit can load anything (TASK-659's guard): the page shown
  -- stays.
  local low = M.low_memory()
  if low then
    log.info("HERO PAGE %s not opened: low memory (%s)", tostring(game), low)
    return false
  end
  local ring = M.ring()
  local old = M._pages[game]
  if old and old.view and type(old.view.remove_from_parent) == "function" then
    pcall(old.view.remove_from_parent, old.view)
  end
  M._pages[game] = nil
  local view, kit = build_page(game, sm, ring)
  if not view then
    log.error("hero page %s not shown: %s", game, tostring(kit))
    return false
  end
  M._pages[game] = { view = view, kit = kit }
  if M._room then M._room.hidden = true end
  for g in pairs(M._pages) do
    if g ~= game then hide_page(g) end
  end
  view.colors.background = copy(M.BACKDROP)
  local ok, err = scoped(kit.tag, view.show, view)
  if not ok then
    log.error("hero page %s show failed: %s", game, short(err))
    hide_page(game)
    return false
  end
  M._shown = game
  hide_balloons(sm.window)
  defer_difficulty(sm)
  log.info("HERO PAGE open %s (%d heroes)", game, #kit.rows)
  return true
end
M.open_page = open_page

--------------------------------------------------------------------------------
-- Per frame
--------------------------------------------------------------------------------

local function remove_room_arrow()
  for _, v in ipairs(M._room_arrow or {}) do
    if type(v.remove_from_parent) == "function" then pcall(v.remove_from_parent, v) end
  end
  M._room_arrow = nil
end

-- The ring's arrows and crest on the running game's own room, added again
-- when the room or the page games change; taken off when there is no page.
local function attach_room_arrow(room, games, sm)
  remove_room_arrow()
  M._room, M._games_sig = room, table.concat(games, ",")
  if #games == 0 or type(room) ~= "table" then return end
  local back = back_of(room)
  if not back then
    note("hero pages: the hero room has no back view")
    return
  end
  M._room_arrow = ring_arrows(back, running_game(), M.ring(games), sm)
  log.info("HERO PAGE arrow on the hero room: %s", M._games_sig)
end

M.KEY_STEP = { left = -1, right = 1 }

-- While a room is up: Left/Right step the ring, Esc closes the page shown
-- (the map's Esc closes only its own room); none of them while it fades.
-- Other keys, and these with no room up, go to the map.
local function wrap_keys(sm)
  if sm._mp_hero_pages_keypressed or type(sm.keypressed) ~= "function" then return end
  local original = sm.keypressed
  sm._mp_hero_pages_keypressed = original
  sm.keypressed = function(self, key, isrepeat)
    local game = current()
    local dir = M.KEY_STEP[key]
    if game and (dir or key == "escape") and busy() then return end
    if game and dir then
      local target = M.ring_step(M.ring(), game, dir)
      if target then
        if isrepeat then return end
        play_click()
        local ok, err = pcall(go, target)
        if not ok then log.error("hero page key %s failed: %s", key, short(err)) end
        return
      end
    end
    local p = M._shown and M._pages[M._shown]
    if key == "escape" and p and p.view and not p.view.hidden then
      local ok, err = scoped(p.kit.tag, p.view.hide, p.view)
      if not ok then
        log.error("hero page %s hide failed: %s", M._shown, short(err))
        p.view.hidden = true
      end
      M._shown = nil
      return
    end
    return original(self, key, isrepeat)
  end
end

-- Takes every page off its window, so none is left there untracked. If a
-- page stood in for the running room (open_page hid it), that room is shown
-- again while it is still the map's room (W15 fix-now 2: a Classic adopt
-- with a page open left the player with no room at all).
local function put_away_pages()
  local up = M._shown and M._pages[M._shown]
  local stood_in = up and type(up.view) == "table" and not up.view.hidden
  for _, p in pairs(M._pages) do
    local v = type(p) == "table" and p.view
    if type(v) == "table" then
      v.hidden = true
      if type(v.remove_from_parent) == "function" then pcall(v.remove_from_parent, v) end
    end
  end
  local room = M._room
  local sm = find_screen_map()
  if stood_in and type(room) == "table" and room.hidden and sm and sm.hero_room == room then
    room.hidden = false
    log.info("HERO PAGE put away: the game's own hero room shown again")
  end
end

local function reset()
  put_away_pages()
  remove_room_arrow()
  M._window, M._room, M._games_sig = nil, nil, nil
  M._pages, M._shown = {}, nil
  restore_balloons()
  restore_difficulty(find_screen_map())
  M._dv = nil
  M._arrows, M._locked = setmetatable({}, { __mode = "k" }), false
  M._up_view, M._up_at = nil, nil
  -- The chunks stay (one run per session); their map fields go with the map.
  for _, ce in pairs(M._envs) do
    local psm = type(ce.env) == "table" and rawget(ce.env, "screen_map")
    if type(psm) == "table" then psm.window, psm.hero_room = nil, nil end
  end
end

local function step()
  -- The joiner's kept page saves end with the session.
  if next(M._session) ~= nil and not joined() then M._session = {} end
  -- Classic: nothing on the map; pages and arrow from before an adopt go.
  if classic() then
    if M._window then
      reset()
      note("hero pages off: Classic Co-op")
    end
    return
  end
  local sm = find_screen_map()
  local window = sm and sm.window or nil
  if not window then
    if M._window then reset() end
    return
  end
  if window ~= M._window then
    reset()
    M._window = window
  end
  wrap_keys(sm)
  local games = M.page_games()
  local room = sm.hero_room
  if room ~= M._room or table.concat(games, ",") ~= M._games_sig then
    attach_room_arrow(room, games, sm)
  end
  local p = M._shown and M._pages[M._shown]
  if p and p.view and p.view.hidden then M._shown = nil end
  if not M._shown and next(M._balloons) ~= nil then restore_balloons() end
  defer_difficulty(sm)
  restore_difficulty(sm)
  -- The arrows show the game's disabled tint while the wood fades.
  local lock = busy()
  if lock ~= M._locked then
    M._locked = lock
    for a in pairs(M._arrows) do
      local f = lock and a.disable or a.enable
      if type(f) == "function" then pcall(f, a) end
    end
  end
end

-- Called every frame by the lobby (lobby.update). Never throws.
function M.update()
  local ok, err = pcall(step)
  if not ok then note("hero pages: " .. short(err)) end
end

return M
