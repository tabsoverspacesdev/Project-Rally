-- ui/kr1_hero_skills.lua: the KR1 hero room's skill panel (TASK-702, owner
-- approved Option B: docs/design/kr1-persistent-hero-skill-panel.md R2, R3,
-- R5; look docs/design/unified-hero-room-ui.md section 2).
--
-- What it shows: Frontiers' and Origins' HeroSkills panel
-- (all-desktop/screen_map.lua:5745-6341) built again from the game's own
-- views with the same frames and offsets, on KR1's own wood (heroroom_bg),
-- in the description box's text column (its bio and special text hide while
-- the panel shows). 5 tiles in hr_order: 1-2 the hero's two KR1 signatures
-- (cost 3/4/5), 3-5 Vitality, Might, Swift Return (cost 1/1/2): 36 points
-- for all 15 ranks, KR1's own table at level 10. With them: the points
-- counter, rank pips, "+" on hover, cost chips, Reset, the game's tooltip,
-- and the level badge with the XP bar on KR1's curve, under the thumbs.
-- KR1's hero list, portraits, names, stat dots and Select/Done stay KR1's.
-- Icons: the room's own numbered names (heroroom_upgradeIcons00<hr_icon>
-- and _disabled, the content's icon_frame_name): the 3 traits from the mod's
-- PNGs (content.load_trait_icons, once per session), the 26 signatures cut
-- from the hero's own go_hero_<x> atlas page (KR1's files, once per hero;
-- the _disabled twin is the same cut in grey, as the game's are), each fit
-- whole and centred in one square box inside the hover ring.
--
-- Data: the content side's mod.content.kr1_hero_skills (HERO_SKILLS, and
-- skill_budget when it has one), checked against R3 before anything shows.
-- Art: every panel frame from one room atlas: Frontiers' brown set (bare
-- names in Frontiers, else krf__), else Origins' olive one (bare in Origins,
-- else kro__) only when Frontiers' can't be loaded; fused rooms load through
-- xgame_heroes.room_kit (KR1's own atlas has none of them). No text
-- stand-ins: a missing frame, a bad skill list or an unreadable save hides
-- the panel (one log line) and the room stays as KR1 made it.
-- Saves: a buy or Reset is written at once, through opts.save when given,
-- else the game's slot writer (storage:save_slot) for the running game's own
-- room, or save_sync.page_save for KR1's room shown in another game and for
-- a joiner on KR1's map (no own slot). The peer's hero stays read-only.
-- Map star: the hero button's points star (screen_map.lua:564-594, skipped
-- for KR1 at :588) shows the selected KR1 hero's free points.
--
-- Game views only (KImageView, KImageButton, KLabel, GGLabel, GGButton), drawn
-- by the map window; the tooltip box copies HeroToolTip:_draw_self (:5727).
-- No push/pop. Never throws out of attach, update or refresh_star.
local M = {}

local log = require("mod.logger").get("KR1_SKILLS")

--------------------------------------------------------------------------------
-- Rules (R1-R3)
--------------------------------------------------------------------------------

M.CONTENT = "mod.content.kr1_hero_skills"
M.GAME = "kr1"
M.SLOTS = 5
M.SIG_SLOTS = 2
M.RANK_MAX = 3
M.LEVEL_MAX = 10
M.XP_MAX = 26000
M.XP_THRESHOLDS = { 300, 900, 2000, 4000, 8000, 12000, 16000, 20000, 26000 } -- kr1 GS :61
M.POINTS = { 0, 4, 8, 12, 16, 20, 24, 28, 32, 36 }                        -- kr1 GS :79
M.SIG_COST = { 3, 4, 5 }
M.TRAIT_COST = { 1, 1, 2 }
M.TRAITS = { "mp_vitality", "mp_might", "mp_return" }                    -- hr_order 3-5
M.TEXT_MAX = 200                     -- a tooltip string from the content side

--------------------------------------------------------------------------------
-- Art and layout
--------------------------------------------------------------------------------

-- Tags tried for the panel's frames, as one set: all of them or none.
M.SOURCES = { "", "krf__", "kro__" }
M.ROOM_GAMES = { "kr2", "kr3" }      -- rooms loaded (once each) when no set is loaded
-- w26b-03 (w26a-03 Major 1): the panel sits on KR1's brown wood, so it takes
-- Frontiers' set (KR1 has none). Origins' set (olive panel, green SKILLS
-- tab: bare names in Origins, kro__ elsewhere) only when Frontiers' can't
-- be loaded.
M.OLIVE_GAME, M.OLIVE_TAG = "kr3", "kro__"
M.LOAD_ROOMS = true
M.F = {
  back = "heroroom_003", title = "heroroom_006_notxt", tile = "heroroom_009",
  pip = "heroroom_010", plus = "heroroom_018", chip = "heroroom_011",
  chip_off = "heroroom_011_disabled", points_back = "heroroom_013", coin = "heroroom_012",
  reset = "heroroom_btnReset_large_0001", reset_down = "heroroom_btnReset_large_0002",
  badge = "heroroom_heroBadge_notxt_0002", badge_back = "heroroom_017",
  bar = "hero_bar_middle", bar_init = "hero_bar_init", bar_end = "hero_bar_end",
  tip_coin = "heroroom_tooltip_coin",
}
M.F_ORDER = { "back", "title", "tile", "pip", "plus", "chip", "chip_off", "points_back",
  "coin", "reset", "reset_down", "badge", "badge_back", "bar", "bar_init", "bar_end",
  "tip_coin" }
M.RING = { "heroroom_015", "heroroom_upgradeIcons0081" }   -- KRF ring, KRO ring (:5998)
M.BADGE_NUMBER = "heroroom_heroBadge_numbers_%04i"
M.ICON_NUMBER = "heroroom_upgradeIcons00%02i"
M.DISABLED = "_disabled"
M.ICON_TAGS = { "", "kr1__" }        -- a content icon name: as given, then these, then src
M.ICON_MAX = 999                     -- hr_icon numbers (KR1's are 901..929)
-- The skill icons the panel registers itself (see the header).
M.ICON_GROUP = "mp_kr1_skill_icons-1.000000"  -- own image_db group: no atlas unload drops it
M.ICON_IMAGE = "mp_kr1_skill_icon_"  -- .. frame name: its db_images key
M.ICON_IN_RING = 0.85                -- box side / the hover ring's smaller side
M.ICON_UP_MAX = 2                    -- a small frame (Bolin's 24x16 mine) grows at most 2x
M.CUT_MAX = 1024                     -- a signature frame's largest side, px
-- w26b-03 (w26a-03 Major 2): signature frames cut instead of the content's
-- (hero -> skill key -> frame in the same go_hero_<x> atlas). Thor's
-- thunderclap frame thor_lightening_layer2_0012 is a 23x289 glow hairline,
-- about 3 px wide in the box: the slot looked empty. layer1_0007 is the
-- same clap's dome, 151x135 (mod_hero_thor_thunderclap_explosion,
-- game_animations.lua:5376; in the fullhd and ipad tables).
-- w28b-03 (w28a-04 Minors): the content's flat ground decals (an ellipse in
-- the box) give way to the cast frame of the same skill, same atlas, own key
-- in both tables: Gerald's courage ring 46x18 -> his courage pose
-- (hero_gerald_courage 80-132), Malik's smash ring 148x76 -> his hammer
-- impact (hero_malik_smash 80-106), Ignus' frenzy ring 109x55 -> his frenzy
-- pose (86-94), Magnus' rain streak 33x87 -> the drop's burst
-- (magnus_arcane_rain_drop 1-17), Hacksaw's blurred blade 27x14 -> its
-- spiked hit (hacksaw_sawblade_hit 1-7).
M.ICON_FRAMES = {
  hero_gerald = { courage = "hero_barracks_0095" },
  hero_malik = { smash = "hero_reinforce_0096" },
  hero_ignus = { flaming_frenzy = "hero_elemental_0090" },
  hero_magnus = { arcane_rain = "hero_mage_rain_0010" },
  hero_hacksaw = { sawblade = "Inferno_hero_Lumberjack_proyHit_0001" },
  hero_thor = { thunderclap = "thor_lightening_layer1_0007" },
}
M.XGAME = "mod.content.xgame"        -- kr1x/ reads (KR1's files in Frontiers, Origins)
M.KR1X_ROOM = "mod.content.xgame_kr1_room"   -- its ASSETS: KR1's assets under kr1x/
M.KR1X_TABLE_MAX = 1024 * 1024       -- a go_hero_<x>.lua (2026: 197,121 bytes)
M.KR1X_PAGE_MAX = 16 * 1024 * 1024   -- a go_hero_<x> page (xgame's whole-page cap)
M.GREY = { 0.3, 0.59, 0.11 }         -- the _disabled twin: luma weights
M.GREY_LIGHT = 0.7                   -- and its darkening
-- W31A-01 (QA w30a-03, TASK-665 Low): slots 1-2 were bare in-game sprites
-- next to three framed trait squares. A signature cut now sits in the
-- traits' own square frame, drawn per pixel at the traits' 64 px profile
-- (sampled from kr1_trait_art): FRAME_RIM outer line, FRAME_LIGHT (top,
-- left) or FRAME_DARK (bottom, right) bevel, FRAME_INNER line, then
-- FRAME_FILL (centre) to FRAME_EDGE (sides). The cut fills FRAME_ART of
-- the square's side. Corners cut FRAME_CORNER deep, as the traits'.
M.FRAME_REF = 64
M.FRAME_ART = 0.72
M.FRAME_RIM = { 14, 8, 5, 255 }
M.FRAME_LIGHT = { { 113, 76, 47 }, { 141, 93, 56 }, { 143, 96, 57 }, { 124, 83, 52 } }
M.FRAME_DARK = { { 76, 48, 31 }, { 89, 55, 38 }, { 92, 57, 36 }, { 149, 102, 62 } }
M.FRAME_INNER = { 56, 33, 23, 255 }
M.FRAME_FILL = { 74, 48, 32 }
M.FRAME_EDGE = { 40, 25, 18 }
M.FRAME_CORNER = 2
M.FRAME_NAME = "mp_kr1_skill_frame"  -- its image_db frame (and .. M.DISABLED)
M.PLATE = "heroroom_unlock"          -- KR1's locked plate (hero_room_view.lua:964)
M.PLATE_SOURCES = { "kr1__", "" }
M.TAKEN = "TAKEN BY P%s"
M.FIELD = "_mp_kr1_skills"           -- the panel's state on its room view
M.ROOM_CLASS = "HeroRoomViewKR1"
M.ORIGINAL = "_mp_kr1_skills_original_"
M.CLASSES = { "KView", "KImageView", "KImageButton", "KLabel", "GGLabel", "GGShaderLabel",
  "GGButton" }

-- Where on KR1's wood (920x752, hero_room_view.lua:9). The panel takes the
-- description box's text column (box at 89,432 size 705x240, :822; stat dots
-- at x 610, :914), scaled down to fit it; the badge strip's right end sits
-- under the thumbs (113,146, 3 rows, :55).
M.PANEL_POS = { x = 100, y = 436 }
M.PANEL_FIT = { w = 500, h = 232 }
M.BADGE_POS = { x = 423, y = 404 }
M.HIDE_IDS = { "skills_bio_title", "skills_bio_desc", "skills_spec_title", "skills_spec_desc" }

-- HeroSkills' own offsets, panel-local (screen_map.lua:5754-6025).
M.TILE_STEP, M.TILE_X, M.TILE_Y = 82, 25, 68
M.PLUS_Y, M.PIP_STEP = 69, 28
M.ICON_Y = 137
M.OVER_W, M.OVER_H = 46, 30
M.RESET_POS = { x = 310, y = 9 }
M.RESET_LABEL = { x = 19, y = 16, w = 80, h = 26, size = 18 }
M.POINTS_BACK_POS = { x = 25, y = 19 }
M.COIN_POS = { x = 50, y = 36 }
M.POINTS_LABEL = { x = 55, y = 20, w = 50, h = 50, size = "24" }
M.TITLE_Y = 2
M.HEADER = { x = 23, y = 9, w = 130, h = 26, size = 22 }
M.COST_LABEL = { x = 33, y = 6, w = 20, h = 20, size = "14" }
M.NUMBER_FONT = "Comic Book Italic"
M.TEXT_COLOR = { 231, 222, 175, 255 }
M.PRESS_SCALE = 0.95                 -- the game's button down scale
-- The badge strip, relative to its right end (HeroSkills: -5 - movel, y 40;
-- :6027-6155).
M.BADGE_PARTS = { badge = { 0, 0 }, number = { -70, 0 }, badge_back = { 0, 20 },
  bar = { -100, 20 }, bar_init = { -99, 20 }, bar_end = { -42, 20 } }
M.NUMBER_SCALE = 0.5
-- The tooltip (HeroToolTip :5659-5743).
M.TIP = { w = 300, h = 78, tip_w = 15, tip_h = 23, coin_right = 51, alpha = 0.9, gap = 6 }
-- w22b-03 (w22a-05 TASK-702 low): the wood's bottom border, back-local. A
-- tooltip whose box would cross wood height - this goes above its icon,
-- its point down (it hung below the frame at y 277-300 of 360).
M.TIP_FRAME_INSET = 40
M.TIP_BOX = { 20, 16, 13, 224 }
M.TIP_TITLE_COLOR = { 255, 255, 255, 255 }
M.TIP_DESC_COLOR = { 245, 203, 6, 255 }
M.SOUND_BUY = "GUIBuyUpgrade"
M.SOUND_RESET = "GUIButtonCommon"

M._why = nil          -- last reason logged by note()
M._content_missing = nil
M._rooms_tried = {}   -- game -> true (failed, once a session) or "loaded"
M._installed = nil    -- the room class the show hook is on
M._window = nil       -- map window the star was last set for
M._own = {}           -- frame name -> {rec, key, img, box}: icon frames put in image_db
M._traits = nil       -- trait PNGs: nil not asked yet, false failed, else name -> image
M._traits_why = nil
M._cuts = {}          -- "game:hero" -> skill key -> {on, off} images, or false
M._cuts_why = {}
M._frame = nil        -- the signature frame: nil not made yet, false failed, else {on, off}

--------------------------------------------------------------------------------
-- Helpers
--------------------------------------------------------------------------------

local function loaded(name)
  local m = package.loaded[name]
  return type(m) == "table" and m or nil
end

local function note(why)
  if why == M._why then return end
  M._why = why
  if why then log.info("KR1 ROOM panel off: %s", why) end
end

-- TASK-710 G3: true only when fuse says Classic Co-op (KR1's room as it
-- shipped: no panel, no star, no hooks). Fails closed: no fuse is okr.
local function classic()
  local fuse = package.loaded["mod.coop.fuse"]
  if type(fuse) ~= "table" or type(fuse.is_classic) ~= "function" then return false end
  local ok, on = pcall(fuse.is_classic)
  return ok and on == true
end
M.classic = classic

local function short(err)
  return (tostring(err):match("[^\n]*") or ""):sub(1, 120)
end

local function vec(x, y)
  local V = loaded("klua.vector")
  return V and V.v(x, y) or { x = x, y = y }
end

local function whole_in(v, lo, hi)
  return type(v) == "number" and v == v and v == math.floor(v) and v >= lo and v <= hi
end

local function find_screen_map()
  local util = loaded("mod.util")
  local sm = util and type(util.find_screen_map) == "function" and util.find_screen_map() or nil
  return type(sm) == "table" and sm or nil
end

local function running_game()
  local hp = loaded("mod.coop.hero_picks")
  if hp and type(hp.running) == "function" then
    local ok, g = pcall(hp.running)
    if ok and type(g) == "string" then return g end
  end
  local g = rawget(_G, "KR_GAME")
  return type(g) == "string" and g or nil
end

-- Runs fn(...) with hero_pages' tagged-name scope off (a strict kr1__ scope
-- would turn "krf__heroroom_009" into a miss); the scope is put back, also
-- when fn throws. Returns pcall's results.
local function unscoped(fn, ...)
  local hp = loaded("mod.ui.hero_pages")
  local before = hp and hp._scope
  if hp then hp._scope = nil end
  local res = { pcall(fn, ...) }
  if hp then hp._scope = before end
  return unpack(res, 1, table.maxn(res))
end

local function has_frame(name)
  local I = loaded("klove.image_db")
  local db = I and type(I.db_atlas) == "table" and I.db_atlas or nil
  return db ~= nil and type(name) == "string" and db[name] ~= nil
end

-- The game's string for key (all/i18n.lua:38), else default, else key.
local function i18n_text(key, default)
  local tr = rawget(_G, "_")
  if type(tr) ~= "function" then return default or key end
  local ok, s = pcall(tr, key, default)
  return ok and type(s) == "string" and s or default or key
end

local function queue_sound(name)
  local S = loaded("sound_db")
  if S and type(S.queue) == "function" then pcall(S.queue, S, name) end
end

local function font(size)
  local F = loaded("klove.font_db")
  if not (F and type(F.f) == "function") then return nil end
  local ok, f = pcall(F.f, F, M.NUMBER_FONT, size)
  return ok and f or nil
end

--------------------------------------------------------------------------------
-- Skills, level and points
--------------------------------------------------------------------------------

local function content()
  local c = loaded(M.CONTENT)
  if c then return c end
  if M._content_missing then return nil end
  local ok, r = pcall(require, M.CONTENT)
  if ok and type(r) == "table" then return r end
  M._content_missing = true
  return nil
end

local function same_costs(a, b)
  if type(a) ~= "table" then return false end
  for i = 1, M.RANK_MAX do
    if a[i] ~= b[i] then return false end
  end
  return a[M.RANK_MAX + 1] == nil
end

local function short_text(s)
  return type(s) == "string" and #s > 0 and #s <= M.TEXT_MAX
end

-- One content entry as the panel reads it, or nil.
local function entry_of(e, key)
  if type(e) ~= "table" then return nil end
  local k = type(e.key) == "string" and e.key or key
  if type(k) ~= "string" or not whole_in(e.hr_order, 1, M.SLOTS) then return nil end
  local icon = e.icon or e.hr_icon
  if type(icon) ~= "string" and not whole_in(icon, 1, M.ICON_MAX) then return nil end
  local title = e.title or e.name
  if not short_text(title) then return nil end
  local desc = {}
  local lines = type(e.desc) == "table" and e.desc or type(e.ranks) == "table" and e.ranks or {}
  for r = 1, M.RANK_MAX do
    desc[r] = short_text(lines[r]) and lines[r] or ""
  end
  return { key = k, order = e.hr_order, cost = e.hr_cost, icon = icon,
    icon_off = type(e.icon_disabled) == "string" and e.icon_disabled or nil,
    title = title, desc = desc }
end

-- The content's budget, when it has one, must be R2's at every level.
local function budget_agrees(c)
  if type(c.skill_budget) ~= "function" then return true end
  for L = 1, M.LEVEL_MAX do
    local ok, b = pcall(c.skill_budget, L)
    if not ok or b ~= M.POINTS[L] then return false, L end
  end
  return true
end

-- The hero's 5 skills in hr_order (a fresh list), or nil and why. Checked
-- against R3: 5 skills, hr_order 1-5 once each, signatures 3/4/5, traits
-- 1/1/2 under their mod keys, 36 for all ranks = the table at level 10.
function M.skills_of(hero_name)
  local c = content()
  if not c then return nil, "no skill list (" .. M.CONTENT .. ")" end
  local all = type(c.HERO_SKILLS) == "table" and c.HERO_SKILLS or nil
  local raw = all and type(hero_name) == "string" and all[hero_name] or nil
  if type(raw) ~= "table" then return nil, "no skills for " .. tostring(hero_name) end
  local agrees, at = budget_agrees(c)
  if not agrees then return nil, "content budget differs at level " .. tostring(at) end
  local list, keys, n, total = {}, {}, 0, 0
  for k, e in pairs(raw) do
    n = n + 1
    local s = entry_of(e, type(k) == "string" and k or nil)
    if not s or list[s.order] or keys[s.key] then return nil, "bad skill entry" end
    local sig = s.order <= M.SIG_SLOTS
    if not same_costs(s.cost, sig and M.SIG_COST or M.TRAIT_COST) then
      return nil, "cost of " .. s.key .. " is not R3's"
    end
    if not sig and s.key ~= M.TRAITS[s.order - M.SIG_SLOTS] then
      return nil, "slot " .. s.order .. " is not " .. M.TRAITS[s.order - M.SIG_SLOTS]
    end
    for r = 1, M.RANK_MAX do total = total + s.cost[r] end
    list[s.order], keys[s.key] = s, true
  end
  if n ~= M.SLOTS then return nil, "not 5 skills" end
  if total ~= M.POINTS[M.LEVEL_MAX] then return nil, "ranks don't cost the table's top" end
  if type(c.string_keys) == "function" then   -- the locale's text, the content's as default
    for _, s in ipairs(list) do
      local ok, tk, dk = pcall(c.string_keys, hero_name, s.key)
      if ok and type(tk) == "string" then s.title = i18n_text(tk, s.title) end
      for r = 1, M.RANK_MAX do
        local k = ok and type(dk) == "table" and dk[r]
        if type(k) == "string" then s.desc[r] = i18n_text(k, s.desc[r]) end
      end
    end
  end
  return list
end

-- Level 1-10 and progress 0-1 on KR1's curve (U.get_hero_level,
-- all/utils.lua:1252). xp is clamped to 0..XP_MAX; nil when not a number.
function M.level_of(xp)
  if type(xp) ~= "number" or xp ~= xp or xp < 0 then return nil end
  xp = math.min(xp, M.XP_MAX)
  local th = M.XP_THRESHOLDS
  local level = 1
  while level < M.LEVEL_MAX and xp >= th[level] do level = level + 1 end
  if level > #th then return level, 1 end
  if xp == th[level] then return level, 0 end
  local lo = th[level - 1] or 0
  return level, (xp - lo) / (th[level] - lo)
end

-- Points spent in skills over list, or nil and why (an unknown key, or a
-- rank that isn't whole 0..3).
local function spent_of(list, skills)
  if skills == nil then return 0 end
  if type(skills) ~= "table" then return nil, "skills not a table" end
  local by_key = {}
  for _, s in ipairs(list) do by_key[s.key] = s end
  local spent = 0
  for k, r in pairs(skills) do
    local s = by_key[k]
    if not s then return nil, "unknown skill " .. tostring(k) end
    if not whole_in(r, 0, M.RANK_MAX) then return nil, "bad rank for " .. tostring(k) end
    for j = 1, r do spent = spent + s.cost[j] end
  end
  return spent
end

-- Free points of a KR1 hero, and {level, progress, spent, budget}; or nil
-- and why (no skills, bad xp, a bad skill, more spent than the level gives).
function M.free_points(hero_name, xp, skills)
  local list, why = M.skills_of(hero_name)
  if not list then return nil, why end
  local level, progress = M.level_of(xp)
  if not level then return nil, "bad xp" end
  local spent
  spent, why = spent_of(list, skills)
  if not spent then return nil, why end
  local budget = M.POINTS[level]
  if spent > budget then return nil, string.format("spent %d > budget %d", spent, budget) end
  return budget - spent, { level = level, progress = progress, spent = spent, budget = budget }
end

local function rank_of(status, key)
  local sk = type(status) == "table" and type(status.skills) == "table" and status.skills
  return sk and sk[key] or 0
end

local function read_only(opts)
  return type(opts) == "table" and (opts.read_only or opts.taken_by ~= nil or opts.locked)
end

-- The xp the panel counts: the save's, or opts.xp when higher (session_xp).
local function xp_of(status, opts)
  local xp, more = status.xp, type(opts) == "table" and opts.xp or nil
  if type(more) == "number" and (type(xp) ~= "number" or more > xp) then return more end
  return xp
end

-- w26b-03 (w26a-04 Run 14): while joined, a KR1 hero's xp from this
-- session's levels waits in this side's own record (X= lines, merged at the
-- session end), not in the map's save, so the room read a level-10 Alleria
-- as level 2 with 0 points. The record's xp (save_sync.pending_xp "kr1")
-- counts in the room as the host's start counts it (hero_picks home_xp);
-- the save's xp is not written. nil when not joined or none.
local function session_xp(hero_name)
  local ss = loaded("mod.coop.save_sync")
  if not (ss and type(ss.is_joiner_session) == "function"
      and type(ss.pending_xp) == "function") then
    return nil
  end
  local ok, joined = pcall(ss.is_joiner_session)
  if not (ok and joined == true) then return nil end
  local rok, rec = pcall(ss.pending_xp, M.GAME)
  local xp = rok and type(rec) == "table" and rec[hero_name] or nil
  return type(xp) == "number" and xp or nil
end

-- true when key's next rank may be bought now, else false and why.
function M.can_buy(hero_name, status, key, opts)
  if read_only(opts) then return false, "read-only" end
  if type(status) ~= "table" then return false, "no status" end
  local free, why = M.free_points(hero_name, xp_of(status, opts), status.skills)
  if not free then return false, why end
  local list = M.skills_of(hero_name)
  local s
  for _, e in ipairs(list) do
    if e.key == key then s = e end
  end
  if not s then return false, "unknown skill" end
  local rank = rank_of(status, key)
  if rank >= M.RANK_MAX then return false, "maxed" end
  if s.cost[rank + 1] > free then return false, "unaffordable" end
  return true
end

-- Calls opts.save(status); true when it says so.
local function write(opts, status)
  if type(opts) ~= "table" or type(opts.save) ~= "function" then return false, "no save writer" end
  local ok, saved, why = pcall(opts.save, status)
  if not ok then return false, short(saved) end
  if saved ~= true then return false, tostring(why or "not saved") end
  return true
end

-- Buys key's next rank into status.skills and saves at once. Returns true and
-- the new rank, or false and why (nothing changed; a failed save puts the
-- rank back).
function M.buy_skill(hero_name, status, key, opts)
  local ok, why = M.can_buy(hero_name, status, key, opts)
  if not ok then return false, why end
  if type(opts) ~= "table" or type(opts.save) ~= "function" then return false, "no save writer" end
  if type(status.skills) ~= "table" then status.skills = {} end
  local before = status.skills[key]
  local rank = (before or 0) + 1
  status.skills[key] = rank
  local saved, swhy = write(opts, status)
  if not saved then
    status.skills[key] = before
    log.error("KR1 ROOM buy %s %s not saved: %s", tostring(hero_name), tostring(key), swhy)
    return false, "save failed"
  end
  local _, info = M.free_points(hero_name, xp_of(status, opts), status.skills)
  log.info("KR1 ROOM buy %s %s rank=%d spent=%d/%d", hero_name, key, rank,
    info and info.spent or -1, info and info.budget or -1)
  return true, rank
end

-- Reset (R2, free): every rank to 0, saved at once. Returns true and the
-- points refunded, or false and why (nothing to refund, read-only, a failed
-- save: ranks back as they were).
function M.reset_skills(hero_name, status, opts)
  if read_only(opts) then return false, "read-only" end
  if type(status) ~= "table" then return false, "no status" end
  local _, info = M.free_points(hero_name, xp_of(status, opts), status.skills)
  if not info then return false, "bad save" end
  if info.spent == 0 then return false, "nothing to reset" end
  if type(opts) ~= "table" or type(opts.save) ~= "function" then return false, "no save writer" end
  local before = {}
  for k, r in pairs(status.skills) do before[k] = r end
  for k in pairs(status.skills) do status.skills[k] = 0 end
  local saved, swhy = write(opts, status)
  if not saved then
    for k, r in pairs(before) do status.skills[k] = r end
    log.error("KR1 ROOM reset %s not saved: %s", tostring(hero_name), swhy)
    return false, "save failed"
  end
  log.info("KR1 ROOM reset %s refund=%d", hero_name, info.spent)
  return true, info.spent
end

--------------------------------------------------------------------------------
-- Where the panel may show, and where it writes
--------------------------------------------------------------------------------

-- A save the mod manages (R1): KR1's room shown in another game (its page
-- save), or the running KR1 map on the co-op slot or in a joined session.
-- Solo slots stay vanilla.
function M.managed(game)
  local run = running_game()
  if game ~= run then return true end
  local ss = loaded("mod.coop.save_sync")
  if not ss then return false end
  local function asks(name)
    if type(ss[name]) ~= "function" then return false end
    local ok, yes = pcall(ss[name])
    return ok and yes == true
  end
  return asks("is_on_coop_slot") or asks("is_joiner_session")
end

-- save_sync.page_save(game, user_data) as a writer, or nil and why. A
-- joiner on KR1's map takes save_sync.kr1_skill_save(user_data) when it is
-- there (KR1's own record; page_save refuses the running game).
local function page_writer(ss, game, user_data, why_none, joined)
  local fn = ss and type(ss.page_save) == "function" and function()
    return ss.page_save(game, user_data)
  end or nil
  if joined and game == M.GAME and ss and type(ss.kr1_skill_save) == "function" then
    fn = function() return ss.kr1_skill_save(user_data) end
  end
  if not fn then return nil, why_none end
  return function()
    local ok, saved, why = pcall(fn)
    if ok and saved then return true end
    return false, ok and tostring(why) or short(saved)
  end
end

-- The default writer for a room of game showing user_data, or nil and why:
-- page_save for another game's room and for a joiner (no own slot, TASK-477),
-- else the running game's slot.
function M.writer(game, user_data)
  if type(user_data) ~= "table" then return nil, "no save table" end
  local ss = loaded("mod.coop.save_sync")
  if game ~= running_game() then return page_writer(ss, game, user_data, "no page_save") end
  if ss and type(ss.is_joiner_session) == "function" then
    local ok, joined = pcall(ss.is_joiner_session)
    if ok and joined then
      return page_writer(ss, game, user_data, "joined: no page_save for this room", true)
    end
  end
  local st = loaded("storage")
  if not (st and type(st.save_slot) == "function") then return nil, "no storage" end
  return function()
    local ok, err = pcall(st.save_slot, st, user_data)
    if ok then return true end
    return false, short(err)
  end
end

--------------------------------------------------------------------------------
-- Frames
--------------------------------------------------------------------------------

local function ring_of(src)
  for _, n in ipairs(M.RING) do
    if has_frame(src .. n) then return src .. n end
  end
  return nil
end

-- true when every frame of the panel is loaded under tag src.
local function source_ok(src)
  for _, k in ipairs(M.F_ORDER) do
    if not has_frame(src .. M.F[k]) then return false end
  end
  for L = 1, M.LEVEL_MAX do
    if not has_frame(src .. string.format(M.BADGE_NUMBER, L)) then return false end
  end
  return ring_of(src) ~= nil
end

-- Origins' set (see M.OLIVE_GAME): bare names while Origins runs, else kro__.
local function olive(src)
  return src == M.OLIVE_TAG or (src == "" and running_game() == M.OLIVE_GAME)
end

-- The first loaded set in M.SOURCES; Origins' only when olive_ok.
local function find_source(olive_ok)
  for _, src in ipairs(M.SOURCES) do
    if (olive_ok or not olive(src)) and source_ok(src) then return src end
  end
  return nil
end

-- A fused room's set when none but Origins' is loaded: xgame_heroes.room_kit
-- (Frontiers, then Origins). The tag of a set not Origins', or nil.
local function load_rooms()
  local xh = loaded("mod.content.xgame_heroes")
  if not (M.LOAD_ROOMS and xh and type(xh.room_kit) == "function"
      and type(xh.room_games) == "function") then
    return nil
  end
  local ok, games = pcall(xh.room_games)
  local can = {}
  for _, g in ipairs(ok and type(games) == "table" and games or {}) do can[g] = true end
  for _, g in ipairs(M.ROOM_GAMES) do
    if can[g] and not M._rooms_tried[g] then
      M._rooms_tried[g] = true
      local kok, kit, why = pcall(xh.room_kit, g)
      if not (kok and kit) then
        log.info("KR1 ROOM %s room frames not loaded: %s", g, kok and tostring(why) or short(kit))
      end
      local src = find_source(false)
      if src then
        if kok and kit then M._rooms_tried[g] = "loaded" end
        return src
      end
      if kok and kit and find_source(true) then M._rooms_tried[g] = "olive" end
    end
  end
  return nil
end

-- The tag of a loaded room frame set, or nil and why: Frontiers' (or the
-- running game's own, but not Origins'), loading a fused room for it; else
-- Origins' when that is all there is. A game whose load failed is asked once
-- per session; one that loaded is asked again once its frames are gone
-- (TASK-704's release_room_atlas frees them at every battle start).
local function ensure_source()
  local src = find_source(false)
  if src then return src end
  local any = find_source(true)
  for g, v in pairs(M._rooms_tried) do
    if v == "loaded" or (v == "olive" and not any) then M._rooms_tried[g] = nil end
  end
  src = load_rooms() or find_source(true)
  if src then return src end
  return nil, "no room frames loaded"
end

-- The icon box's side in panel units: a share of the hover ring's smaller
-- side (the ring sits on the icon, screen_map.lua:5997-6000).
local function icon_box(src)
  local I = loaded("klove.image_db")
  local r = I.db_atlas[ring_of(src)]
  return math.min(r.size[1], r.size[2]) * (r.ref_scale or 1) * M.ICON_IN_RING
end

-- Puts frame name in image_db: img ({image, w, h}) fit whole in a box x box
-- square, centred (KView draws a frame at trim * ref_scale, size * ref_scale:
-- kui.lua:676-681, :845-849), under its own image key and group. Kept and put
-- back on each call (a game switch's purge may drop it). fill (default 1):
-- the share of the box the content may take (a signature: M.FRAME_ART).
local function put_icon(name, img, box, fill)
  local I = loaded("klove.image_db")
  local own = M._own[name]
  fill = fill or 1
  if not (own and own.img == img and own.box == box and own.fill == fill) then
    local w, h = img[2], img[3]
    local fit = math.min(box * fill / w, box * fill / h, M.ICON_UP_MAX)
    local side = box / fit
    local px, py = (side - w) / 2, (side - h) / 2
    local key = M.ICON_IMAGE .. name
    own = { key = key, img = img, box = box, fill = fill, rec = { a_name = key, atlas = key,
      a_size = { w, h }, group = M.ICON_GROUP, alias = {}, ref_scale = fit,
      size = { side, side }, trim = { px, py, px, py }, f_quad = { 0, 0, w, h },
      quad = love.graphics.newQuad(0, 0, w, h, w, h) } }
    M._own[name] = own
  end
  if type(I.db_images) == "table" and I.db_images[own.key] ~= img then
    I.db_images[own.key] = img
  end
  if I.db_atlas[name] ~= own.rec then I.db_atlas[name] = own.rec end
end

-- The 6 trait PNGs (content.load_trait_icons), asked once per session.
local function trait_images(c)
  if M._traits == nil then
    local ok, t, why = pcall(c.load_trait_icons)
    M._traits = ok and type(t) == "table" and t or false
    M._traits_why = not M._traits and (ok and tostring(why) or short(t)) or nil
  end
  return M._traits or nil, M._traits_why
end

local function grey(_, _, r, g, b, a)
  local w = M.GREY
  local l = (r * w[1] + g * w[2] + b * w[3]) * M.GREY_LIGHT
  return l, l, l, a
end

-- The signature frame's pixel (x, y) of a side x side square, 0-255 (see
-- M.FRAME_REF): the traits' profile at their 64 px scale.
function M.frame_pixel(x, y, side)
  local ref = M.FRAME_REF
  local k = ref / side
  local fx, fy = (x + 0.5) * k, (y + 0.5) * k
  local dl, dt, dr, db = fx, fy, ref - fx, ref - fy
  local cc = M.FRAME_CORNER
  if (dl < cc or dr < cc) and (dt < cc or db < cc) then return 0, 0, 0, 0 end
  local d = math.min(dl, dt, dr, db)
  local bevel = #M.FRAME_LIGHT
  local c
  if d < 1 then
    c = M.FRAME_RIM
  elseif d < 1 + bevel then
    local set = (d == dl or d == dt) and M.FRAME_LIGHT or M.FRAME_DARK
    c = set[math.floor(d)]
  elseif d < 2 + bevel then
    c = M.FRAME_INNER
  else
    local half = ref / 2
    local t = math.min(1, math.sqrt((fx - half) ^ 2 + (fy - half) ^ 2) / half)
    local a, b = M.FRAME_FILL, M.FRAME_EDGE
    return a[1] + (b[1] - a[1]) * t, a[2] + (b[2] - a[2]) * t, a[3] + (b[3] - a[3]) * t, 255
  end
  return c[1], c[2], c[3], 255
end

local function frame_px(x, y)
  return M.frame_pixel(x, y, M.FRAME_REF)
end

-- The signature frame's {on, off} images ({image, w, h}), made once per
-- session; nil and why when love can't make them.
local function frame_images()
  if M._frame == nil then
    local lv = rawget(_G, "love")
    local ok, on, off = pcall(function()
      local s = M.FRAME_REF
      local d = lv.image.newImageData(s, s)
      d:mapPixel(frame_px)
      local a = { lv.graphics.newImage(d), s, s }
      d:mapPixel(grey)
      return a, { lv.graphics.newImage(d), s, s }
    end)
    M._frame = ok and on and off and { on = on, off = off } or false
  end
  return M._frame or nil, "no signature frame"
end

-- Cuts frame f (an atlas table row) out of its page: {on, off} images.
local function cut_frame(lv, page, f)
  local q = f.f_quad
  for k = 1, 2 do
    if not whole_in(q[k], 0, math.huge) then return nil end
  end
  local w, h = q[3], q[4]
  if not (whole_in(w, 1, M.CUT_MAX) and whole_in(h, 1, M.CUT_MAX)) then return nil end
  local ok, on, off = pcall(function()
    local cut = lv.image.newImageData(w, h)
    cut:paste(page, 0, 0, q[1], q[2], w, h)
    local a = { lv.graphics.newImage(cut), w, h }
    cut:mapPixel(grey)
    return a, { lv.graphics.newImage(cut), w, h }
  end)
  if ok and on and off then return { on = on, off = off } end
  return nil
end

-- Where KR1's go_hero_<x> files are read: KR1's own folder when KR1 runs;
-- in Frontiers and Origins the KR1 exe mounted at kr1x/ (content/xgame,
-- TASK-604/666: those tables and pages are on its allowlist; the table runs
-- with an empty env). R18_V4 w20-04: without this the KR1 page there had
-- no panel. {dir, load(file) -> table, page_ok(path)}, or nil and why.
local function art_files(lv, dir)
  if running_game() == M.GAME then
    return { dir = dir, load = function(file) return lv.filesystem.load(file)() end,
      page_ok = function() return true end }
  end
  local x, k = loaded(M.XGAME), loaded(M.KR1X_ROOM)
  if not (x and k and type(k.ASSETS) == "string" and type(x.kr1_load_chunk) == "function"
      and type(x.kr1_size) == "function") then
    return nil, "no KR1 install"
  end
  local size = type(dir) == "string" and dir:match("/(%l+)$") or nil
  if not (type(x.KR1_TEXTURE_SIZES) == "table" and x.KR1_TEXTURE_SIZES[size]) then
    return nil, "texture size unknown"
  end
  return { dir = k.ASSETS .. "/images/" .. size,
    load = function(file)
      local fn, why = x.kr1_load_chunk(file, M.KR1X_TABLE_MAX)
      if not fn then error(tostring(why), 0) end
      setfenv(fn, {})
      return fn()
    end,
    page_ok = function(path) return x.kr1_size(path, M.KR1X_PAGE_MAX) ~= nil end }
end

-- hero's signature icons cut from KR1's own go_hero_<x> files (the content's
-- ICON_SOURCES: atlas, frame), or nil and why. Read where art_files says.
local function read_cuts(c, hero)
  local srcs = type(c.ICON_SOURCES) == "table" and c.ICON_SOURCES[hero] or nil
  if type(srcs) ~= "table" then return nil, "no icon sources" end
  local prof, lv = loaded("mod.coop.game_profile"), rawget(_G, "love")
  if not (prof and type(prof.assets_path) == "function" and type(lv) == "table"
      and lv.filesystem and lv.image and lv.graphics) then
    return nil, "no image modules"
  end
  local files, fwhy = art_files(lv, prof.assets_path())
  if not files then return nil, fwhy end
  local dir = files.dir
  local keys, out, atlases, pages = {}, {}, {}, {}
  for k in pairs(srcs) do keys[#keys + 1] = k end
  table.sort(keys)
  local swap = type(M.ICON_FRAMES[hero]) == "table" and M.ICON_FRAMES[hero] or {}
  for _, k in ipairs(keys) do
    local s = srcs[k]
    local name = swap[k] or s.frame
    local frames = atlases[s.atlas]
    if frames == nil then
      local file = dir .. "/" .. s.atlas .. ".lua"
      local ok, t = pcall(files.load, file)
      frames = ok and type(t) == "table" and t or false
      atlases[s.atlas] = frames
    end
    local f = frames and frames[name]
    if type(f) ~= "table" or type(f.a_name) ~= "string" or type(f.f_quad) ~= "table" then
      return nil, "no frame " .. tostring(name)
    end
    local page = pages[f.a_name]
    if page == nil then
      local path = dir .. "/" .. f.a_name
      local ok, d = false, nil
      if files.page_ok(path) then ok, d = pcall(lv.image.newImageData, path) end
      page = ok and d or false
      pages[f.a_name] = page
    end
    if not page then return nil, "page " .. f.a_name .. " not read" end
    out[k] = cut_frame(lv, page, f)
    if not out[k] then return nil, "frame " .. name .. " not cut" end
  end
  return out
end

-- read_cuts, once per game and hero.
local function cuts_of(c, hero)
  local id = tostring(running_game()) .. ":" .. hero
  if M._cuts[id] == nil then
    local res, why = read_cuts(c, hero)
    M._cuts[id], M._cuts_why[id] = res or false, why
  end
  return M._cuts[id] or nil, M._cuts_why[id]
end

-- Puts every numbered icon of list (on and _disabled) in image_db: traits
-- from the mod's PNGs, signatures cut from the hero's atlas. A name already
-- there that isn't ours is left as it is. true, or nil and why.
local function ensure_icons(hero, list, src)
  local c = content()
  if not (c and type(c.icon_frame_name) == "function") then return true end
  local box = icon_box(src)
  for i, s in ipairs(list) do
    if type(s.icon) == "number" then
      local on, off = c.icon_frame_name(s.icon), c.icon_frame_name(s.icon, true)
      if type(on) ~= "string" or type(off) ~= "string" then return nil, "no icon name" end
      if M._own[on] or not (has_frame(on) and has_frame(off)) then
        local pair, why
        if i > M.SIG_SLOTS then
          local t, twhy = trait_images(c)
          local is = type(c.ICON_SOURCES) == "table" and c.ICON_SOURCES[s.key] or {}
          pair = t and { on = t[is.icon], off = t[is.disabled] }
          why = twhy or "no trait art for " .. s.key
          if pair and not (pair.on and pair.off) then pair = nil end
        else
          local cuts
          cuts, why = cuts_of(c, hero)
          pair = cuts and cuts[s.key]
          why = why or "no cut for " .. s.key
        end
        if not pair then return nil, "icon art: " .. why end
        local fill = i <= M.SIG_SLOTS and M.FRAME_ART or nil
        put_icon(on, pair.on, box, fill)
        put_icon(off, pair.off, box, fill)
      end
    end
  end
  -- The signature slots' frame (build_icon), put back on each call too.
  local fr, fwhy = frame_images()
  if not fr then return nil, "icon art: " .. fwhy end
  put_icon(M.FRAME_NAME, fr.on, box)
  put_icon(M.FRAME_NAME .. M.DISABLED, fr.off, box)
  return true
end

-- A content icon's frame: the name as given, then tagged.
local function icon_name(name, src)
  if has_frame(name) then return name end
  for _, t in ipairs(M.ICON_TAGS) do
    if has_frame(t .. name) then return t .. name end
  end
  if has_frame(src .. name) then return src .. name end
  return nil
end

-- {on, off} frames per tile, or nil and why.
local function icons_of(list, src)
  local out = {}
  for i, s in ipairs(list) do
    local on, off
    if type(s.icon) == "number" then
      local bare = string.format(M.ICON_NUMBER, s.icon)
      local tag = has_frame(bare) and "" or src
      on, off = tag .. bare, tag .. bare .. M.DISABLED
      on = has_frame(on) and on or nil
      off = has_frame(off) and off or nil
    else
      on = icon_name(s.icon, src)
      off = icon_name(s.icon_off or (s.icon .. M.DISABLED), src)
    end
    if not (on and off) then return nil, "no icon frame for " .. s.key end
    out[i] = { on = on, off = off }
  end
  return out
end

local function plate_frame()
  for _, t in ipairs(M.PLATE_SOURCES) do
    if has_frame(t .. M.PLATE) then return t .. M.PLATE end
  end
  return nil
end

local function classes()
  local out = {}
  for _, n in ipairs(M.CLASSES) do
    local c = rawget(_G, n)
    if type(c) ~= "table" then return nil, "no " .. n end
    out[n] = c
  end
  return out
end

--------------------------------------------------------------------------------
-- The panel
--------------------------------------------------------------------------------

local function set_texts(P, hide)
  if hide == P.texts_hidden then return end
  for _, id in ipairs(M.HIDE_IDS) do
    local t = P.room:get_child_by_id(id)
    if t then
      if hide then
        P.texts_before[id] = t.hidden
        t.hidden = true
      else
        t.hidden = P.texts_before[id] == true
      end
    end
  end
  P.texts_hidden = hide
end

local function hide_panel(P)
  if type(P) ~= "table" then return end
  if P.view then P.view.hidden = true end
  if P.strip then P.strip.hidden = true end
  if P.tip then P.tip.hidden = true end
  set_texts(P, false)
end

local function fit_scale(view)
  local w, h = view.size.x, view.size.y
  local s = 1
  if w > 0 then s = math.min(s, M.PANEL_FIT.w / w) end
  if h > 0 then s = math.min(s, M.PANEL_FIT.h / h) end
  return s
end

-- Sizes the tooltip as HeroSkills:set_panel_height (:6184), when its labels
-- can measure.
local function tip_height(tip)
  local t, d = tip.title, tip.desc
  if not (type(t.get_font_height) == "function" and type(d.get_wrap_lines) == "function") then
    return
  end
  local ok, th, dh, lines = pcall(function()
    local _, n = d:get_wrap_lines()
    return t:get_font_height() * (t.line_height or 1), d:get_font_height() * (d.line_height or 1),
      n
  end)
  if ok and type(lines) == "number" then tip.size.y = th * 1.5 + (dh * lines + 15) end
end

local function show_tip(P, i)
  local bar, s = P.bars[i], P.list[i + 1]
  local tip = P.tip
  local rank = bar.level
  tip.title.text = s.title
  tip.desc.text = s.desc[math.min(M.RANK_MAX, rank + 1)]
  local maxed = rank >= M.RANK_MAX
  tip.price.hidden = maxed
  tip.bullet.hidden = maxed
  tip.price.text = maxed and "" or tostring(s.cost[rank + 1])
  tip_height(tip)
  local ok, x, y = pcall(bar.icon.view_to_view, bar.icon, bar.icon.size.x / 2,
    bar.icon.size.y + M.TIP.gap, P.room)
  if ok and type(x) == "number" and type(y) == "number" then
    tip.flip = false
    local back = P.back
    local bok, _, bottom = false, nil, nil
    if type(back) == "table" and type(back.view_to_view) == "function" and back.size then
      bok, _, bottom = pcall(back.view_to_view, back, 0, back.size.y - M.TIP_FRAME_INSET, P.room)
    end
    -- The box spans tip_h .. tip_h + size.y (HeroToolTip:_draw_self).
    if bok and type(bottom) == "number" and y + M.TIP.tip_h + tip.size.y > bottom then
      local tok, _, top = pcall(bar.icon.view_to_view, bar.icon, bar.icon.size.x / 2,
        -M.TIP.gap, P.room)
      if tok and type(top) == "number" then
        -- The box keeps its rows; the point goes under it, its tip at top.
        y = top - tip.size.y - 2 * M.TIP.tip_h
        tip.flip = true
      end
    end
    tip.pos = vec(x, y)
    tip.hidden = false
  end
end

local function load_panel(P)
  local free, info = M.free_points(P.hero, xp_of(P.status, P.opts), P.status.skills)
  if not free then error("save: " .. tostring(info), 0) end
  local no_buy = read_only(P.opts)
  for i = 0, M.SLOTS - 1 do
    local bar, s = P.bars[i], P.list[i + 1]
    local rank = rank_of(P.status, s.key)
    local cost = s.cost[rank + 1]
    local maxed = rank >= M.RANK_MAX
    local dim = no_buy or (not maxed and cost > free)
    bar.key, bar.level = s.key, rank
    bar.icon:set_image(dim and P.icons[i + 1].off or P.icons[i + 1].on)
    if bar.frame then bar.frame:set_image(M.FRAME_NAME .. (dim and M.DISABLED or "")) end
    bar.cost_panel:set_image(P.src .. (dim and M.F.chip_off or M.F.chip))
    bar.cost_panel.hidden = maxed
    bar.cost.text = maxed and "" or tostring(cost)
    for d = 0, M.RANK_MAX - 1 do bar.bullets[d].hidden = d >= rank end
    if not no_buy and not maxed and free >= cost then
      bar.over.pos = bar.plus_pos[rank]
      bar.plus.pos = bar.plus_pos[rank]
      bar.over.hidden = false
    else
      bar.over.hidden = true
      bar.plus.hidden = true
    end
  end
  P.points.text = tostring(free)
  P.reset.hidden = no_buy and true or false
  if info.spent > 0 then P.reset:enable() else P.reset:disable() end
  P.plate.hidden = P.opts.taken_by == nil
  if P.opts.taken_by ~= nil then
    P.plate.text = string.format(M.TAKEN, tostring(P.opts.taken_by))
  end
  P.level_num:set_image(P.src .. string.format(M.BADGE_NUMBER, info.level))
  P.bar.scale = vec(info.progress, 1)
  P.bar_end.hidden = info.progress < 1
  P.bar_init.hidden = info.progress == 0
end

-- Wraps a handler: runs unscoped, an error hides the panel (one line); KUI
-- gets nil, so the click stops here (kui.lua:1361).
local function guard(P, fn)
  return function(...)
    local ok, err = unscoped(fn, ...)
    if not ok then
      log.error("KR1 ROOM panel handler failed: %s", short(err))
      hide_panel(P)
    end
    return nil
  end
end

local function on_buy(P, i)
  local bar = P.bars[i]
  local ok, why = M.buy_skill(P.hero, P.status, bar.key, P.opts)
  if not ok then
    log.debug("KR1 ROOM buy %s %s refused: %s", tostring(P.hero), tostring(bar.key), tostring(why))
    return
  end
  queue_sound(M.SOUND_BUY)
  load_panel(P)
  show_tip(P, i)
  M.refresh_star()
end

local function on_reset(P)
  local ok = M.reset_skills(P.hero, P.status, P.opts)
  if not ok then return end
  queue_sound(M.SOUND_RESET)
  load_panel(P)
  M.refresh_star()
end

local function add_image(C, parent, name, x, y, ax, ay)
  local v = C.KImageView:new(name)
  v.anchor = vec(ax and v.size.x * ax or 0, ay and v.size.y * ay or 0)
  v.pos = vec(x, y)
  parent:add_child(v)
  return v
end

local function build_header(C, title_bg)
  local h = C.GGShaderLabel:new(vec(M.HEADER.w, M.HEADER.h))
  h.font_name = "h"
  h.font_size = M.HEADER.size
  h.text_align = "center"
  h.vertical_align = "middle-caps"
  h.colors.text = { 250, 250, 250, 255 }
  h.shaders = { "p_bands", "p_glow" }
  h.shader_args = {   -- screen_map.lua:5775-5808
    { margin = 1, p1 = 0.42, p2 = 0.56, c1 = { 0.9803921568627451, 0.9803921568627451,
      0.9803921568627451, 1 }, c2 = { 0.9098039215686274, 0.8745098039215686,
      0.6901960784313725, 1 }, c3 = { 0.6588235294117647, 0.6274509803921569,
      0.4588235294117647, 1 } },
    { thickness = 1.6, glow_color = { 0, 0, 0, 0.85 } },
  }
  h.text = i18n_text("Skills")
  h.fit_lines = 1
  h.pos = vec(M.HEADER.x, M.HEADER.y)
  title_bg:add_child(h)
end

local function build_reset(C, P)
  local f = P.src
  local b = C.GGButton:new(f .. M.F.reset, f .. M.F.reset_down)
  b.anchor = vec(0, 0)
  b.pos = vec(M.RESET_POS.x, M.RESET_POS.y)
  b.on_down_scale = nil
  local l = b.label
  if type(l) == "table" then
    l.size = vec(M.RESET_LABEL.w, M.RESET_LABEL.h)
    l.text_size = l.size
    l.pos = vec(M.RESET_LABEL.x, M.RESET_LABEL.y)
    l.font_size = M.RESET_LABEL.size
    l.vertical_align = "middle-caps"
    l.text = i18n_text("BUTTON_RESET")
    l.fit_lines = 1
  end
  b.on_click = guard(P, function() on_reset(P) end)
  P.view:add_child(b)
  b:disable()
  P.reset = b
end

local function build_points(C, P)
  local f = P.src
  add_image(C, P.view, f .. M.F.points_back, M.POINTS_BACK_POS.x, M.POINTS_BACK_POS.y)
  add_image(C, P.view, f .. M.F.coin, M.COIN_POS.x, M.COIN_POS.y, 0.5, 0.5)
  local pl = M.POINTS_LABEL
  local l = C.KLabel:new(vec(pl.w, pl.h))
  l.pos = vec(pl.x, pl.y)
  l.font = font(pl.size)
  l.text_align = "center"
  l.colors.text = { M.TEXT_COLOR[1], M.TEXT_COLOR[2], M.TEXT_COLOR[3], M.TEXT_COLOR[4] }
  l.text = "0"
  P.view:add_child(l)
  P.points = l
end

-- The "+" button: shown on hover, 0.95 while held.
local function build_plus(C, P, bar, i)
  local plus = C.KImageButton:new(P.src .. M.F.plus)
  bar:add_child(plus)
  plus.anchor = vec(plus.size.x / 2 - 1, 1)
  plus.pos = bar.plus_pos[0]
  plus.hidden = true
  local down, up = plus.on_down, plus.on_up
  plus.on_down = function(this, ...)
    this.scale = vec(M.PRESS_SCALE, M.PRESS_SCALE)
    if type(down) == "function" then return down(this, ...) end
  end
  plus.on_up = function(this, ...)
    this.scale = vec(1, 1)
    if type(up) == "function" then return up(this, ...) end
  end
  plus.on_click = guard(P, function() on_buy(P, i) end)
  bar.plus = plus
  local over = C.KView:new(vec(M.OVER_W, M.OVER_H))
  bar:add_child(over)
  over.anchor = vec(M.OVER_W / 2, 0)
  over.pos = bar.plus_pos[0]
  over.propagate_on_click = true
  over.propagate_on_down = true
  over.propagate_on_up = true
  over.on_enter = function() plus.hidden = false end
  over.on_exit = function() plus.hidden = true end
  bar.over = over
end

local function build_icon(C, P, bar, i)
  local icon = C.KImageView:new(P.icons[i + 1].on)
  icon.anchor = vec(icon.size.x / 2, icon.size.y / 2)
  icon.pos = vec(bar.size.x / 2, M.ICON_Y)
  -- A signature sits in the traits' square frame, drawn under it.
  if i < M.SIG_SLOTS and has_frame(M.FRAME_NAME) and has_frame(M.FRAME_NAME .. M.DISABLED) then
    local frame = C.KImageView:new(M.FRAME_NAME)
    frame.anchor = vec(frame.size.x / 2, frame.size.y / 2)
    frame.pos = vec(icon.pos.x, icon.pos.y)
    bar:add_child(frame)
    bar.frame = frame
  end
  bar:add_child(icon)
  bar.icon = icon
  local ring = C.KImageView:new(P.ring)
  ring.anchor = vec(ring.size.x / 2, ring.size.y / 2)
  ring.pos = vec(icon.pos.x, icon.pos.y)
  ring.hidden = true
  bar:add_child(ring)
  bar.icon_over = ring
  icon.on_enter = guard(P, function()
    show_tip(P, i)
    ring.hidden = false
  end)
  icon.on_exit = guard(P, function()
    P.tip.hidden = true
    ring.hidden = true
  end)
  icon.on_click = guard(P, function()
    if bar.level < M.RANK_MAX and not bar.over.hidden then on_buy(P, i) end
  end)
  local chip = C.KImageView:new(P.src .. M.F.chip)
  chip.anchor = vec(chip.size.x / 2, chip.size.y / 2)
  chip.pos = vec(bar.size.x / 2, icon.pos.y + icon.size.y / 2)
  bar:add_child(chip)
  bar.cost_panel = chip
  local cl = M.COST_LABEL
  local cost = C.KLabel:new(vec(cl.w, cl.h))
  cost.pos = vec(cl.x, cl.y)
  cost.font = font(cl.size)
  cost.colors.text = { M.TEXT_COLOR[1], M.TEXT_COLOR[2], M.TEXT_COLOR[3], M.TEXT_COLOR[4] }
  cost.text = ""
  cost.text_align = "center"
  chip:add_child(cost)
  bar.cost = cost
end

local function build_bars(C, P)
  P.bars = {}
  for i = 0, M.SLOTS - 1 do
    local bar = C.KImageView:new(P.src .. M.F.tile)
    bar.pos = vec(M.TILE_STEP * i + M.TILE_X, M.TILE_Y)
    bar.level = 0
    P.view:add_child(bar)
    P.bars[i] = bar
    bar.plus_pos = {}
    for o = 0, M.RANK_MAX - 1 do
      bar.plus_pos[o] = vec(bar.size.x / 2, M.PLUS_Y - M.PIP_STEP * o)
    end
    build_plus(C, P, bar, i)
    bar.bullets = {}
    for o = 0, M.RANK_MAX - 1 do
      local b = C.KImageView:new(P.src .. M.F.pip)
      b.anchor = vec(b.size.x / 2, 0)
      b.pos = bar.plus_pos[o]
      b.hidden = true
      bar:add_child(b)
      bar.bullets[o] = b
    end
    build_icon(C, P, bar, i)
  end
end

-- The level badge and XP bar strip (HeroSkills :6027-6155), on the wood.
local function build_strip(C, P, back, scale)
  local f, bp = P.src, M.BADGE_PARTS
  local strip = C.KView:new(vec(0, 0))
  strip.pos = vec(M.BADGE_POS.x, M.BADGE_POS.y)
  strip.scale = vec(scale, scale)
  back:add_child(strip)
  add_image(C, strip, f .. M.F.badge_back, bp.badge_back[1], bp.badge_back[2], 1, 0.5)
  add_image(C, strip, f .. M.F.badge, bp.badge[1], bp.badge[2], 1, 0.5)
  local num = add_image(C, strip, f .. string.format(M.BADGE_NUMBER, 1), bp.number[1],
    bp.number[2], 0.5, 0.5)
  num.scale = vec(M.NUMBER_SCALE, M.NUMBER_SCALE)
  P.level_num = num
  P.bar = add_image(C, strip, f .. M.F.bar, bp.bar[1], bp.bar[2], 0, 0.5)
  P.bar_init = add_image(C, strip, f .. M.F.bar_init, bp.bar_init[1], bp.bar_init[2], 1, 0.5)
  P.bar_end = add_image(C, strip, f .. M.F.bar_end, bp.bar_end[1], bp.bar_end[2], 1, 0.5)
  P.strip = strip
end

-- The game's HeroToolTip, as one KLabel with its box drawn as the class
-- draws it (:5727-5743; no push/pop, no state left changed).
local function build_tip(C, P)
  local T = M.TIP
  local tip = C.KLabel:new(vec(T.w, T.h))
  tip.anchor = vec(T.w / 2, 0)
  tip.alpha = T.alpha
  local base = tip._draw_self
  tip._draw_self = function(self)
    if type(base) == "function" then base(self) end
    local G = love and love.graphics
    if not G then return end
    pcall(function()
      local pr, pg, pb, pa = G.getColor()
      local b = M.TIP_BOX
      G.setColor(b[1], b[2], b[3], b[4] * (pa or 255) / 255)
      G.rectangle("fill", 0, T.tip_h, self.size.x, self.size.y)
      if self.flip then
        local h = T.tip_h + self.size.y
        G.polygon("fill", (T.w - T.tip_w) / 2, h, T.w / 2, h + T.tip_h, (T.w + T.tip_w) / 2, h)
      else
        G.polygon("fill", (T.w - T.tip_w) / 2, T.tip_h, T.w / 2, 0, (T.w + T.tip_w) / 2, T.tip_h)
      end
      G.setColor(pr, pg, pb, pa)
    end)
  end
  local function label(w, x, y, color, fname, size)
    local l = C.GGLabel:new(vec(w, 18))
    l.pos = vec(x, y)
    l.font_name = fname
    l.font_size = size
    l.colors.text = { color[1], color[2], color[3], color[4] }
    l.text_align = "left"
    tip:add_child(l)
    return l
  end
  tip.title = label(T.w - T.coin_right - 10, 15, 30, M.TIP_TITLE_COLOR, "body", 18)
  tip.desc = label(T.w - 30, 15, 55, M.TIP_DESC_COLOR, "body", 18)
  tip.desc.line_height = 0.85
  tip.bullet = add_image(C, tip, P.src .. M.F.tip_coin, T.w - T.coin_right, 30)
  tip.price = label(50, T.w - T.coin_right + 20, 28, M.TIP_TITLE_COLOR, M.NUMBER_FONT, 18)
  tip.hidden = true
  P.room:add_child(tip)
  P.tip = tip
end

-- The read-only plate: KR1's locked plate and label style
-- (hero_room_view.lua:960-989), over the Reset spot.
local function build_plate(C, P, frame)
  local l = C.GGLabel:new(nil, frame)
  l.vertical_align = "middle"
  l.text_shadow = true
  l.font_size = 13
  l.line_height = 0.85
  l.fit_size = true
  l.font_name = "sans_bold"
  l.text_size = vec(108, 36)
  l.text_offset = vec(95, 21)
  l.colors.text = { 240, 240, 240, 255 }
  l.colors.text_shadow = { 0, 0, 0, 150 }
  l.anchor = vec(l.size.x / 2, l.size.y / 2)
  local r = P.reset
  l.pos = vec(r.pos.x + r.size.x / 2, r.pos.y + r.size.y / 2)
  l.hidden = true
  l.text = ""
  P.view:add_child(l)
  P.plate = l
end

local function build(room, back, src, icons, C)
  local P = { room = room, back = back, src = src, icons = icons, texts_before = {},
    texts_hidden = false }
  P.ring = ring_of(src)
  local plate = plate_frame()
  if not plate then error("no plate frame " .. M.PLATE, 0) end
  local view = C.KImageView:new(src .. M.F.back)
  view.anchor = vec(0, 0)
  view.pos = vec(M.PANEL_POS.x, M.PANEL_POS.y)
  local scale = fit_scale(view)
  view.scale = vec(scale, scale)
  P.view = view
  local title = add_image(C, view, src .. M.F.title, view.size.x / 2 - 4, M.TITLE_Y, 0.5, 0.5)
  build_header(C, title)
  build_reset(C, P)
  build_points(C, P)
  build_bars(C, P)
  build_plate(C, P, plate)
  back:add_child(view)
  build_strip(C, P, back, scale)
  build_tip(C, P)
  return P
end

local function drop(P)
  for _, v in ipairs({ P.view, P.strip, P.tip }) do
    if type(v) == "table" and type(v.remove_from_parent) == "function" then
      pcall(v.remove_from_parent, v)
    end
  end
end

local function off(room, why)
  hide_panel(type(room) == "table" and room[M.FIELD] or nil)
  note(why)
  return nil, why
end

local function attach_inner(room, hero_name, status, opts)
  if type(room) ~= "table" or type(room.get_child_by_id) ~= "function" then
    return off(nil, "no room view")
  end
  local back = room:get_child_by_id("back")
  if type(back) ~= "table" then return off(room, "no wood in the room") end
  local game = type(opts.game) == "string" and opts.game or M.GAME
  local managed = opts.managed
  if managed == nil then managed = M.managed(game) end
  if not managed then return off(room, "not a save the mod manages") end
  local list, why = M.skills_of(hero_name)
  if not list then return off(room, why) end
  if type(status) ~= "table" then return off(room, "no status for " .. tostring(hero_name)) end
  local o = { read_only = opts.read_only and true or nil, taken_by = opts.taken_by,
    locked = opts.locked and true or nil, save = opts.save,
    xp = type(opts.xp) == "number" and opts.xp or nil }
  local free
  free, why = M.free_points(hero_name, xp_of(status, o), status.skills)
  if not free then return off(room, "save of " .. tostring(hero_name) .. ": " .. why) end
  if not read_only(o) and type(o.save) ~= "function" then
    o.save, why = M.writer(game, opts.user_data)
    if not o.save then return off(room, why) end
  end
  local src
  src, why = ensure_source()
  if not src then return off(room, why) end
  local placed
  placed, why = ensure_icons(hero_name, list, src)
  if not placed then return off(room, why) end
  local icons
  icons, why = icons_of(list, src)
  if not icons then return off(room, why) end
  local C
  C, why = classes()
  if not C then return off(room, why) end
  local P = room[M.FIELD]
  if P and P.src ~= src then
    hide_panel(P)
    drop(P)
    P = nil
  end
  if not P then
    P = build(room, back, src, icons, C)
    room[M.FIELD] = P
    log.info("KR1 ROOM panel frames %s%s", src == "" and tostring(running_game()) or src,
      olive(src) and " (Origins' look: Frontiers' set not loaded)" or "")
  end
  P.hero, P.status, P.list, P.icons, P.opts = hero_name, status, list, icons, o
  load_panel(P)
  P.view.hidden = false
  P.strip.hidden = false
  P.tip.hidden = true
  set_texts(P, true)
  note(nil)
  return P
end

-- Shows the panel for hero_name on room (a HeroRoomViewKR1 view), status is
-- the save's heroes.status[hero_name] ({xp, skills}; buys and Reset write
-- into it). opts: game ("kr1"), user_data (for the default writer), save
-- (fn(status) -> true), managed (overrides M.managed), taken_by (pid: the
-- peer's pick, read-only with the plate), read_only, locked (not unlocked:
-- read-only, no plate), xp (counted when above status.xp, never written).
-- Returns the panel state, or nil and why (the panel
-- hidden, KR1's text back, one log line).
function M.attach(room, hero_name, status, opts)
  opts = type(opts) == "table" and opts or {}
  if classic() then return off(room, "Classic Co-op") end
  local ok, P, why = unscoped(attach_inner, room, hero_name, status, opts)
  if ok then return P, why end
  pcall(hide_panel, type(room) == "table" and room[M.FIELD] or nil)
  note("build failed: " .. short(P))
  return nil, "build failed"
end

-- Hides the panel on room and gives KR1's description text back.
function M.detach(room)
  if type(room) ~= "table" then return end
  pcall(hide_panel, room[M.FIELD])
end

--------------------------------------------------------------------------------
-- The map's points star
--------------------------------------------------------------------------------

-- Shows the KR1 map's points star with the selected KR1 hero's free points
-- (screen_map.lua:589-594, which KR1 skips at :588); hides it at 0, for a
-- solo slot and when the hero has no skill list. KR1's map only. Returns
-- whether it shows.
function M.refresh_star(sm)
  local ok, shown = pcall(function()
    sm = sm or find_screen_map()
    if not sm or running_game() ~= M.GAME then return false end
    local star, label = sm.skill_star, sm.skill_label
    if type(star) ~= "table" then return false end
    local ud = sm.user_data
    local heroes = type(ud) == "table" and type(ud.heroes) == "table" and ud.heroes or nil
    local name = heroes and heroes.selected
    local st = name and type(heroes.status) == "table" and heroes.status[name] or nil
    local free
    if type(st) == "table" and M.managed(M.GAME) and not classic() then
      free = M.free_points(name, xp_of(st, { xp = session_xp(name) }), st.skills)
    end
    local show = free ~= nil and free > 0
    star.hidden = not show
    if show and type(label) == "table" then label.text = tostring(free) end
    return show
  end)
  if not ok then
    note("star: " .. short(shown))
    return false
  end
  return shown
end

--------------------------------------------------------------------------------
-- KR1's own room on KR1's map
--------------------------------------------------------------------------------

-- The other player holding hero_name this session (coop.hero.player_heroes),
-- or nil.
local function taken_by(hero_name)
  local hero, ls = loaded("mod.coop.hero"), loaded("mod.net.lockstep")
  local ph = hero and type(hero.player_heroes) == "table" and hero.player_heroes or {}
  local me = ls and ls.local_player_id
  for pid, t in pairs(ph) do
    if pid ~= me and t == hero_name then return pid end
  end
  return nil
end

local function hero_locked(rows, ud, hero_name)
  local levels = type(ud.levels) == "table" and #ud.levels or 0
  for _, d in ipairs(type(rows) == "table" and rows or {}) do
    if type(d) == "table" and d.name == hero_name then
      return type(d.available_level) == "number" and d.available_level > levels
    end
  end
  return false
end

-- The panel for hero_name on a KR1 room showing save ud; rows are the room's
-- hero_data (the level lock). o.save / o.read_only go to attach (nil save:
-- M.writer's). Returns attach's results.
local function show_for(view, hero_name, ud, rows, o)
  local heroes = type(ud) == "table" and type(ud.heroes) == "table" and ud.heroes or nil
  if not (heroes and type(heroes.status) == "table") then
    return off(view, "no hero status in the save")
  end
  local st = heroes.status[hero_name]
  if type(st) ~= "table" and M.managed(M.GAME) then
    st = { xp = 0, skills = {} }       -- the slot template's shape (kr1 slot_template :20)
    heroes.status[hero_name] = st
  end
  return M.attach(view, hero_name, st, { game = M.GAME, user_data = ud, save = o.save,
    read_only = o.read_only, locked = hero_locked(rows, ud, hero_name),
    taken_by = taken_by(hero_name), xp = session_xp(hero_name) })
end

local function on_show(view, hero_name)
  local ok, err = pcall(function()
    local sm = find_screen_map()
    show_for(view, hero_name, sm and sm.user_data, sm and sm.hero_data, {})
  end)
  if not ok then note("room hook: " .. short(err)) end
end

-- KR1's room as a page in Frontiers or Origins (ui/hero_pages, TASK-665):
-- its class is the page env's, never the hooked _G one, so the page calls
-- this after each show_hero. ud is the page's KR1 save, rows its hero rows;
-- opts.save(status) -> true writes that save, opts.read_only. Returns the
-- panel state, or nil and why. Never throws.
function M.attach_page(view, hero_name, ud, rows, opts)
  -- Before show_for: in Classic the save gets no status row either.
  if classic() then return off(view, "Classic Co-op") end
  local ok, P, why = pcall(show_for, view, hero_name, ud, rows,
    type(opts) == "table" and opts or {})
  if ok then return P, why end
  note("page: " .. short(P))
  return nil, "page failed"
end

-- Hooks KR1's own room class (_G.HeroRoomViewKR1, screen_map.lua:4896) once:
-- after show_hero the panel shows that hero; after select_hero and
-- deselect_hero the star follows. Originals kept on the class. Returns
-- whether the hooks are on.
function M.install()
  local cls = rawget(_G, M.ROOM_CLASS)
  if type(cls) ~= "table" or type(cls.show_hero) ~= "function" then return false end
  if M._installed == cls or cls[M.ORIGINAL .. "show_hero"] ~= nil then
    M._installed = cls
    return true
  end
  local show = cls.show_hero
  cls[M.ORIGINAL .. "show_hero"] = show
  cls.show_hero = function(self, name, ...)
    local res = { show(self, name, ...) }
    on_show(self, name)
    return unpack(res, 1, table.maxn(res))
  end
  for _, m in ipairs({ "select_hero", "deselect_hero" }) do
    local f = cls[m]
    if type(f) == "function" then
      cls[M.ORIGINAL .. m] = f
      cls[m] = function(self, ...)
        local res = { f(self, ...) }
        M.refresh_star()
        return unpack(res, 1, table.maxn(res))
      end
    end
  end
  M._installed = cls
  return true
end

-- Per frame on the map: puts the hooks on once the room class exists, and
-- sets the star for each new map window. Never throws.
function M.update()
  local ok, err = pcall(function()
    -- Keyed on the live class: a fuse_switch reload redefines the global.
    -- Classic (G3): KR1's room stays unwrapped; hooks put on before a
    -- Classic adopt stay, and attach then hides the panel.
    if not classic() then
      if M._installed ~= rawget(_G, M.ROOM_CLASS) then M.install() end
    end
    local sm = find_screen_map()
    if sm and sm.window ~= M._window then
      M._window = sm.window
      M.refresh_star(sm)
    end
  end)
  if not ok then note("update: " .. short(err)) end
end

return M
