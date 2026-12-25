-- ui/shop_pages.lua: the paged Gnome Shop on the world map (TASK-718, W17A).
--
-- One Kingdom only (fuse.is_classic fails closed to One Kingdom; in Classic
-- this module adds nothing and takes back anything it added):
--   * the Shop button at the native slot sw-780, sh-90
--     (mapButtons-notxt_0013/0014, MAP_BUTTON_SHOP, screen_map.lua:643-674),
--     with the bobbing mapGem badge while the purse can buy something;
--   * the gem pill: the native premium map_counters_view on KR1/KRF
--     (map_counters_view.lua, premium = true), a gem-only 9-slice pill under
--     the StarsBanner on Origins; hidden while the shop is up when the crest
--     would clash with it (4:3);
--   * the modal, built from the game's own shop frames in the layout of
--     kui_templates/shop_view.lua, with two pages: "Linirea & Frontiers" (the
--     six shared items, the running game's gui_shop art) and "Origins" (the
--     six Origins items, packed shop_kro_custom frames kro_inaps_*_0007..0012;
--     only with Origins in the session ring and that atlas registered).
--     Paging chrome as hero_pages: options_difArrows arrows, captions, crest
--     and pips. Keys: Left/Right page, Up/Down item, Enter Buy, Esc close.
--
-- Buying: one personal purse (shop_gems.gems), shop_gems.buy(slot, id), then
-- save_sync.note_gems / note_bag. Price >= BIG_SPEND needs a second press
-- within CONFIRM_S ("Buy for 999?"). Too poor: the red price, the game's arm
-- and "need more" bubble. There is no real-money button (SH-R15). Every art
-- lookup and build is guarded (SH-R14): a page that fails to build is left
-- out, logged once. Driven by map_button.update every frame; never throws.
--
-- Contract with the modules this calls (other owners, W17A):
--   mod.coop.shop_gems: gems(slot) -> whole number; bag_count(slot, id) -> whole;
--     buy(slot, id) -> true | false, why
--   mod.coop.save_sync: note_gems(gems), note_bag(bag table)  (optional)
--   mod.content.xgame_loader.load_map_shop_art()  (optional; once per map
--     window, before the ring is read: KRF shop frames, shop_kro_atlas)
--   mod.content.shop_catalog: price(id), name(id), desc(id)  (optional; the
--     built-in M.ITEMS rows are the vanilla iap_data prices)
--   mod.coop.fuse.is_classic(), mod.coop.hero_picks.running() / in_set(game)

local M = {}

local log = require("mod.logger").get("SHOP_UI")

--------------------------------------------------------------------------------
-- Constants
--------------------------------------------------------------------------------

-- Map bar (screen_map.lua:643-660): centre anchor, 170 apart, y sh-90.
M.SHOP_DX, M.BAR_DY = 780, 90
M.BTN_DEFAULT, M.BTN_HOVER = "mapButtons-notxt_0013", "mapButtons-notxt_0014"
M.BTN_LABEL_KEY = "MAP_BUTTON_SHOP"
M.BTN_W, M.BTN_H = 160.7, 130.8          -- 226x184 px at GUI 768/1080
M.BTN_LABEL = { x = 50, y = 121, w = 126, h = 30, size = 18 }
M.BADGE = "mapGem"
M.BADGE_X, M.BADGE_Y, M.BADGE_AX, M.BADGE_AY = 160, 50, 26, 23
M.BADGE_BOB, M.BADGE_BASE = 0.05, 0.95   -- scale sin(t)*0.05 + 0.95

-- Gem pill. KR1/KRF: the native template (map_counters_view, premium).
-- Origins: gem only, under StarsBanner, PILL_GAP below it, in Frontiers'
-- stars-only counter look (map_counters_view, BW 312, icon 60, label 115).
-- The frame is 312x62 units and the slice caps are 90 + 126 wide and
-- 20 + 28 high, so GG9View needs w >= 264 and h >= 55 (M.slice_fits).
M.PILL_IMAGE, M.PILL_ICON = "mapStarsContainerEmpty", "mapStarsContainerIcons_0002"
M.PILL_W, M.PILL_H, M.PILL_GAP = 312, 62, 8
M.PILL_SLICE = { 90, 20, 96, 14 }
M.PILL_ICON_X, M.PILL_LABEL_X, M.PILL_LABEL_Y = 60, 115, 10
M.PILL_LABEL_W, M.PILL_LABEL_H = 110, 36
M.COUNTERS_W, M.COUNTERS_RIGHT, M.COUNTERS_Y = 408, 35, 30
M.PILL_TEXT = { 228, 188, 114, 255 }
M.PILL_SHADOW = { 37, 36, 30, 255 }

-- Modal (shop_view.lua): container 1024x768 anchored at its top centre.
M.VIEW_W, M.VIEW_H, M.OY = 1024, 768, 130
M.FRAME, M.BG = "shop_view_frame", "inaps_BG"
M.BACKDROP = { 0, 0, 0, 160 }
-- W31A-01 (QA w30a-03 M1): GGPanelHeader styles by the live KR_GAME
-- (gg_views_custom.lua:394-470), so on the Origins map "SHOP" got the olive
-- h_popup look, 2.58:1 on the classic plate. The header always gets the
-- KR1/Frontiers branch: "h" 24, bands + glow (shader colours 0-1, the
-- game's fc()), parchment text #E8D8B0 (8.31:1 on the plate's #383838).
M.HEADER_ID = "mp_shop_header"
M.HEADER_FONT, M.HEADER_SIZE = "h", 24
M.HEADER_TEXT = { 232, 216, 176, 255 }
M.HEADER_BANDS = { p1 = 0.42, p2 = 0.56, margin = 1,
  c1 = { 250, 250, 250, 255 }, c2 = { 232, 223, 176, 255 }, c3 = { 168, 160, 117, 255 } }
M.HEADER_GLOW = { 0, 0, 0, 0.85 }
M.HEADER_GLOW_THICKNESS = 2
M.FADE_IN, M.FADE_LOCK_MAX, M.HIDDEN_Y = 0.5, 1.0, -50
M.FX_TIME = 1.5                          -- arm / bubble fade (shop_views.lua:144)
M.BIG_SPEND, M.CONFIRM_S = 750, 3
M.CONFIRM_TEXT = "Buy for %d?"
M.POOR_PRICE = { 233, 73, 46, 255 }
M.BOARD_PRICE = { 159, 175, 160, 255 }
M.ARROW_INSET_MIN = -60                  -- the arrow may sit inside the frame at 4:3

-- Pages: key -> art prefix, probe frame, names.
M.RING = { "krf", "kro" }
M.PAGE_NAMES = { krf = "Linirea & Frontiers", kro = "Origins" }
M.CREST_NAMES = { krf = "Linirea & Frontiers", kro = "Origins" }
M.PREFIX = { krf = "", kro = "kro_" }
M.PROBE = { krf = "inaps_Icons_0001", kro = "kro_inaps_Icons_0007" }
M.ORIGINS = "kr3"

-- The 12 items, iap_data prices; idx = the art frame number.
M.ITEMS = {
  krf = {
    { id = "atomic_bomb", idx = 1, price = 999, name = "Atomic Bomb" },
    { id = "atomic_freeze", idx = 2, price = 250, name = "Atomic Freeze" },
    { id = "dynamite", idx = 3, price = 50, name = "Dynamite" },
    { id = "freeze", idx = 4, price = 50, name = "Freeze Bomb" },
    { id = "hearts", idx = 5, price = 350, name = "Hearts Box" },
    { id = "coins", idx = 6, price = 850, name = "Gold Bag" },
  },
  kro = {
    { id = "wrath_of_elynia", idx = 7, price = 999, name = "Wrath of Elynie" },
    { id = "rod_dragon_fire", idx = 8, price = 450, name = "Rod of Dragon Fire" },
    { id = "horn_heroism", idx = 9, price = 125, name = "Horn of Heroism" },
    { id = "teleport_scroll", idx = 10, price = 75, name = "Teleport Scroll" },
    { id = "hand_midas", idx = 11, price = 750, name = "Hand of Midas" },
    { id = "gem_timewarp", idx = 12, price = 250, name = "Timewarp Gem" },
  },
}

-- Slot n = (idx - 1) % 6 + 1. Item positions and hit rects (x, y, w, h) from
-- shop_view.lua, in the content view; the template's child (draw) order;
-- the initial item (template initial_item 6 = dynamite = slot 3); keyboard
-- focus left to right; backpack column rows (shop_view.lua shop_bag_items).
M.SLOT_POS = { { 106, 171 }, { 303, 121 }, { -35, 243 }, { -177, 250 }, { -295, 229 },
  { 257, 178 } }
M.SLOT_HIT = { { 60, 4, 160, 240 }, { 132, 102, 160, 115 }, { 85, 100, 95, 95 },
  { 102, 81, 85, 115 }, { 100, 85, 80, 115 }, { 115, 125, 65, 95 } }
M.SLOT_DRAW = { 2, 1, 4, 5, 6, 3 }
M.INITIAL_SLOT = 3
M.FOCUS = { 5, 4, 3, 1, 6, 2 }
M.BAG_POS = { { 0, 0 }, { 2, 56 }, { 4, 104 }, { 0, 155 }, { 2, 209 }, { 2, 256 } }
M.ITEM_W, M.ITEM_H, M.GLOW_SCALE = 292, 284, 1.8
-- w23b-02, per page. The vanilla glow frames hold a small trimmed outline
-- (shop_views.lua:350 scales it 1.8); Origins' mod glow frames are drawn at
-- icon size, so 1.8 threw the selected item's glow far past the shop frame.
M.GLOW_SCALES = { kro = 1 }
-- w24b-01 (owner shot): Origins' art fills its whole 292x284 canvas (opaque
-- ~175-245 x 207-238 px) where vanilla icons are small trimmed art, so at 1x
-- the six crowded the counter, the Rod sat on the Timewarp crystal and three
-- tags hung past the bottom border. Per slot: scale, place on the counter and
-- hit rect (the art's opaque box, canvas px). Measured on the real alpha with
-- PIL: 10+ units between any two items, everything on the wood (x -390..385,
-- y <= 318; glows y <= 325), clear of BUY, the board and the gnome's face and
-- pipe. Draw order is the template's again (Rod first: Wrath and Timewarp,
-- in front, own the corners their hit rects share with it).
M.PAGE_ITEM_SCALE = { kro = { 0.6, 0.6, 0.56, 0.55, 0.56, 0.55 } }
M.PAGE_SLOT_POS = { kro = { { 81, 244 }, { 206, 156 }, { -51, 258 }, { -190, 249 },
  { -324, 250 }, { 303, 250 } } }
M.PAGE_SLOT_HIT = { kro = { { 58, 29, 174, 232 }, { 22, 23, 245, 238 },
  { 23, 38, 246, 207 }, { 36, 23, 219, 238 }, { 33, 23, 226, 238 }, { 36, 23, 219, 238 } } }
M.PAGE_SLOT_DRAW = {}
M.PRESS_SCALE = 0.95

function M.glow_scale(page) return M.GLOW_SCALES[page] or M.GLOW_SCALE end

local function page_slot(t, page, s)
  local p = t[page]
  return p and p[s]
end

function M.slot_pos(page, s) return page_slot(M.PAGE_SLOT_POS, page, s) or M.SLOT_POS[s] end
function M.slot_hit(page, s) return page_slot(M.PAGE_SLOT_HIT, page, s) or M.SLOT_HIT[s] end
function M.item_scale(page, s) return page_slot(M.PAGE_ITEM_SCALE, page, s) or 1 end

function M.slot_draw(page) return M.PAGE_SLOT_DRAW[page] or M.SLOT_DRAW end

M.KEY_PAGE = { left = -1, right = 1 }
M.KEY_ITEM = { up = -1, down = 1 }
M.KEY_BUY = { ["return"] = true, kpenter = true }

--------------------------------------------------------------------------------
-- State
--------------------------------------------------------------------------------

M._window = nil      -- the map window everything below belongs to
M._art_window = nil  -- the map window load_map_shop_art last ran for
M._button = nil      -- our Shop button
M._badge = nil
M._native_btn = nil  -- Frontiers' own shop button, hidden while ours is up
M._pill = nil        -- { view, label, kind, native_hidden }
M._modal = nil       -- { root, view, frame, content, board, pages = {}, ... }
M._page = nil        -- page key shown
M._sel = nil         -- selected item row
M._confirm = nil     -- { id, at }
M._fx = {}           -- view -> hide time
M._opened_at = nil
M._noted = {}

local function loaded(name)
  local m = package.loaded[name]
  return type(m) == "table" and m or nil
end

local function need(name)
  local m = loaded(name)
  if m then return m end
  local ok, r = pcall(require, name)
  return ok and type(r) == "table" and r or nil
end

local function note(key, fmt, ...)
  if M._noted[key] then return end
  M._noted[key] = true
  log.info(fmt, ...)
end

local function short(err)
  return (tostring(err):match("[^\n]*") or ""):sub(1, 120)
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

local function clock()
  local t = love and love.timer
  if not (t and type(t.getTime) == "function") then return nil end
  local ok, now = pcall(t.getTime)
  return ok and type(now) == "number" and now or nil
end

local function whole(n)
  if type(n) ~= "number" or n ~= n or n == math.huge or n < 0 then return 0 end
  return math.floor(n)
end

local function tr(key)
  local f = rawget(_G, "_")
  if type(f) ~= "function" then return nil end
  local ok, s = pcall(f, key)
  return ok and type(s) == "string" and s ~= key and s or nil
end

local function play(sound)
  local S = loaded("sound_db") or rawget(_G, "S")
  if S and type(S.queue) == "function" then pcall(S.queue, S, sound) end
end

-- True when the loaded atlases hold frame name (SH-R14: never throws).
local function has_frame(name)
  local ok, yes = pcall(function()
    local I = loaded("klove.image_db")
    local db = I and I.db_atlas
    return type(db) == "table" and db[name] ~= nil
  end)
  return ok and yes == true
end
M.has_frame = has_frame

-- Frame name's size in view units (atlas pixels * ref_scale, as
-- GG9View:initialize reads it, gg_views.lua:637-644), or nil.
local function frame_units(name)
  local ok, w, h = pcall(function()
    local I = loaded("klove.image_db")
    local f = I and type(I.db_atlas) == "table" and I.db_atlas[name]
    if type(f) ~= "table" or type(f.size) ~= "table" then return nil end
    local k = tonumber(f.ref_scale) or 1
    return tonumber(f.size[1]) * k, tonumber(f.size[2]) * k
  end)
  if ok and type(w) == "number" and type(h) == "number" then return w, h end
  return nil
end

-- True when GG9View:initialize can cut a frame of fw x fh units with slice
-- s = {x, y, w, h} to a w x h view: the slice lies inside the frame and the
-- middle repeats at least once after km.round (gg_views.lua:654-668).
function M.slice_fits(fw, fh, w, h, s)
  local nums = { fw, fh, w, h, s and s[1], s and s[2], s and s[3], s and s[4] }
  for i = 1, 8 do
    if type(nums[i]) ~= "number" or nums[i] ~= nums[i] then return false end
  end
  if s[1] < 0 or s[2] < 0 or s[3] <= 0 or s[4] <= 0 then return false end
  if s[1] + s[3] > fw or s[2] + s[4] > fh then return false end
  local cw = math.floor((w - s[1] - (fw - s[1] - s[3])) / s[3] + 0.5)
  local ch = math.floor((h - s[2] - (fh - s[2] - s[4])) / s[4] + 0.5)
  return cw >= 1 and ch >= 1
end

--------------------------------------------------------------------------------
-- Session gates
--------------------------------------------------------------------------------

function M.classic()
  local fuse = loaded("mod.coop.fuse")
  if not (fuse and type(fuse.is_classic) == "function") then return false end
  local ok, on = pcall(fuse.is_classic)
  return ok and on == true
end

local function running_game()
  local hp = loaded("mod.coop.hero_picks")
  if hp and type(hp.running) == "function" then
    local ok, g = pcall(hp.running)
    if ok and type(g) == "string" then return g end
  end
  local g = rawget(_G, "KR_GAME")
  return type(g) == "string" and g or "kr1"
end
M.running_game = running_game

local function origins_in_session()
  if running_game() == M.ORIGINS then return true end
  local hp = loaded("mod.coop.hero_picks")
  if not (hp and type(hp.in_set) == "function") then return false end
  local ok, inside = pcall(hp.in_set, M.ORIGINS)
  return ok and inside == true
end

-- The pages this side can show, in M.RING order (none without the
-- shop_gems purse): Linirea & Frontiers with
-- the running game's shop art; Origins with Origins in the session and its
-- packed atlas registered. Empty: no shop.
function M.ring()
  local out = {}
  -- No purse to spend from (shop_gems not in this build): no shop at all.
  local sg = need("mod.coop.shop_gems")
  if not (sg and type(sg.gems) == "function" and type(sg.buy) == "function") then
    return out
  end
  if has_frame(M.PROBE.krf) then out[#out + 1] = "krf" end
  if origins_in_session() and has_frame(M.PROBE.kro) then out[#out + 1] = "kro" end
  return out
end

-- The page dir (-1, 1) steps to from page in ring, wrapping; nil with < 2.
function M.ring_step(ring, page, dir)
  local n = type(ring) == "table" and #ring or 0
  if n < 2 then return nil end
  for i, p in ipairs(ring) do
    if p == page then return ring[(i - 1 + dir) % n + 1] end
  end
  return nil
end

--------------------------------------------------------------------------------
-- Purse, bag, catalog
--------------------------------------------------------------------------------

-- The active save slot (storage:load_slot), or nil.
local function storage_slot()
  local st = loaded("storage") or rawget(_G, "storage")
  if not (st and type(st.load_slot) == "function") then return nil end
  local ok, slot = pcall(st.load_slot, st)
  return ok and type(slot) == "table" and slot or nil
end

-- shop_gems.gems(slot) / bag_count(slot, id): the purse and bag live in the
-- save slot, so they are read from it (no slot: 0).
function M.gems()
  local sg = need("mod.coop.shop_gems")
  if not (sg and type(sg.gems) == "function") then return 0 end
  local ok, n = pcall(sg.gems, storage_slot())
  return ok and whole(n) or 0
end

function M.bag_count(id)
  local sg = need("mod.coop.shop_gems")
  if not (sg and type(sg.bag_count) == "function") then return 0 end
  local ok, n = pcall(sg.bag_count, storage_slot(), id)
  return ok and whole(n) or 0
end

-- The slot's bag table for save_sync.note_bag: shop_gems.get_bag(slot) when
-- it has one, else the slot's BAG_KEY entry, sanitized when it can be.
local function bag_table(sg, slot)
  if type(slot) ~= "table" then return {} end
  if type(sg.get_bag) == "function" then
    local ok, b = pcall(sg.get_bag, slot)
    return ok and type(b) == "table" and b or {}
  end
  local b = slot[type(sg.BAG_KEY) == "string" and sg.BAG_KEY or "coop_bag"]
  if type(sg.sanitize_bag) == "function" then
    local ok, clean = pcall(sg.sanitize_bag, b)
    if ok and type(clean) == "table" then return clean end
  end
  return type(b) == "table" and b or {}
end

local function catalog_call(fn, id)
  local cat = need("mod.content.shop_catalog")
  local f = cat and cat[fn]
  if type(f) ~= "function" then return nil end
  local ok, v = pcall(f, id)
  return ok and v or nil
end

function M.price(row)
  local p = catalog_call("price", row.id)
  if type(p) == "number" and p == p and p > 0 and p < math.huge then return math.floor(p) end
  return row.price
end

local function item_name(row)
  local s = catalog_call("name", row.id)
  if type(s) == "string" and s ~= "" then return s end
  return tr(string.format("INAPP_NAME_%04i", row.idx)) or row.name
end

local function item_desc(row)
  local s = catalog_call("desc", row.id)
  if type(s) == "string" then return s end
  return tr(string.format("INAPP_DESCRIPTION_%04i", row.idx)) or ""
end

-- w22b-03 (w22a-05 TASK-718 low): the board's description in one font and
-- size for every item on every page, in each exe. GGLabel's fit_size shrank
-- each text on its own (a longer one, the Hearts note, came out smaller).
-- The size is the smallest the label's own fit (GGLabel:_fit_text, the
-- exe's real "body" font) gives over all 12 descriptions, from DESC_SIZE
-- down, never under DESC_MIN; fit_size (the template's) stays as the safety
-- for a text that still does not fit at DESC_MIN. The label starts at the
-- template's DESC_SIZE; _fit_text refits on each new text or size itself
-- (its _fitted_* cache, gg_views.lua:120). Returns the size, or nil.
M.DESC_FONT, M.DESC_SIZE, M.DESC_MIN = "body", 16, 12
local function uniform_desc_size(label)
  if type(label) ~= "table" or type(label._fit_text) ~= "function" then return nil end
  local keep, size = label.text, M.DESC_SIZE
  for _, page in ipairs(M.RING) do
    for _, row in ipairs(M.ITEMS[page] or {}) do
      label.text = item_desc(row)
      local ok = pcall(label._fit_text, label)
      local fitted = ok and tonumber(label._fitted_font_size) or nil
      if fitted and fitted < size then size = fitted end
    end
  end
  label.text, label.font_size = keep, math.max(M.DESC_MIN, size)
  return label.font_size
end
M.uniform_desc_size = uniform_desc_size

function M.frame_name(page, family, idx)
  return string.format("%sinaps_%s_%04i", M.PREFIX[page] or "", family, idx)
end

local function slot_of(row) return (row.idx - 1) % 6 + 1 end

local function row_at(page, slot)
  for _, row in ipairs(M.ITEMS[page] or {}) do
    if slot_of(row) == slot then return row end
  end
  return nil
end
M.row_at = row_at

-- Cheapest price on any page of ring (nil with none).
function M.cheapest(ring)
  local best
  for _, page in ipairs(ring or {}) do
    for _, row in ipairs(M.ITEMS[page] or {}) do
      local p = M.price(row)
      if not best or p < best then best = p end
    end
  end
  return best
end

--------------------------------------------------------------------------------
-- Geometry (window units; pure, for the tests)
--------------------------------------------------------------------------------

function M.shop_x(sw) return sw - M.SHOP_DX end

-- {x, y, w, h} of a map bar button centred at (cx, cy).
function M.bar_rect(cx, cy)
  return { x = cx - M.BTN_W / 2, y = cy - M.BTN_H / 2, w = M.BTN_W, h = M.BTN_H }
end

function M.overlap(a, b)
  return a.x < b.x + b.w and b.x < a.x + a.w and a.y < b.y + b.h and b.y < a.y + a.h
end

-- The view's rect in its window's units (KView:view_to_screen's walk, the
-- window's own transform left out), or nil.
local function window_rect(view)
  local x0, y0 = 0, 0
  local x1, y1 = view.size.x, view.size.y
  local this = view
  while this and this.parent do
    local a, s, p = this.anchor or { x = 0, y = 0 }, this.scale or { x = 1, y = 1 }, this.pos
    x0, y0 = (x0 - a.x) * s.x + p.x, (y0 - a.y) * s.y + p.y
    x1, y1 = (x1 - a.x) * s.x + p.x, (y1 - a.y) * s.y + p.y
    this = this.parent
  end
  return { x = math.min(x0, x1), y = math.min(y0, y1), w = math.abs(x1 - x0),
    h = math.abs(y1 - y0) }
end
M.window_rect = window_rect

local function chrome()
  return need("mod.ui.hero_pages") or {}
end

-- Arrow gap beside a frame fw wide on visible_w (frame units): hero_pages'
-- ARROW_GAP when it fits, else what fits, down to ARROW_INSET_MIN (inside
-- the frame) so the arrow stays on screen at 4:3.
function M.arrow_gap(fw, visible_w)
  local hp = chrome()
  local gap, half = hp.ARROW_GAP or 44, hp.ARROW_HALF_W or 24
  if type(fw) ~= "number" or type(visible_w) ~= "number" then return gap end
  local fit = (visible_w - fw - 2 * half) / 2
  if fit ~= fit then return 0 end
  return math.max(M.ARROW_INSET_MIN, math.min(gap, fit))
end

-- Crest rect (window units) above frame rect fr on visible height sh.
function M.crest_rect(fr, sh, k)
  local hp = chrome()
  k = k or 1
  local cw, ch = hp.CREST_W or 360, hp.CREST_H or 48
  local clear = type(hp.crest_clear) == "function" and hp.crest_clear(fr.h / k, sh / k) or 40
  local bottom = fr.y - clear * k
  return { x = fr.x + fr.w / 2 - cw * k / 2, y = bottom - ch * k, w = cw * k, h = ch * k }
end

-- Pill rect (window units): Origins under the StarsBanner (banner rect br),
-- else the native counters' place.
function M.pill_rect(sw, kind, br)
  if kind == "kro" and br then
    return { x = br.x + br.w - M.PILL_W, y = br.y + br.h + M.PILL_GAP, w = M.PILL_W,
      h = M.PILL_H }
  end
  return { x = sw - M.COUNTERS_RIGHT - M.COUNTERS_W, y = M.COUNTERS_Y, w = M.COUNTERS_W,
    h = M.PILL_H }
end

--------------------------------------------------------------------------------
-- Map screen
--------------------------------------------------------------------------------

local function find_screen_map()
  local util = loaded("mod.util")
  if util and type(util.find_screen_map) == "function" then
    local ok, sm = pcall(util.find_screen_map)
    if ok and type(sm) == "table" then return sm end
  end
  local sm = rawget(_G, "screen_map")
  return type(sm) == "table" and sm or nil
end

local function child(view, id)
  if not (view and type(view.get_child_by_id) == "function") then return nil end
  local ok, c = pcall(view.get_child_by_id, view, id)
  return ok and type(c) == "table" and c or nil
end

local function detach(view)
  if type(view) ~= "table" then return end
  view.hidden = true
  if type(view.remove_from_parent) == "function" then pcall(view.remove_from_parent, view) end
end

-- A view KObject:initialize finished (KView sets pos, children). A class
-- whose initialize returns early (GG9View on a bad slice) leaves neither,
-- and kui's draw then fails on it every frame.
local function valid_view(view)
  return type(view) == "table" and type(view.pos) == "table"
    and type(view.children) == "table"
end
M.valid_view = valid_view

-- The only way views reach the map window. False (nothing added) for a
-- view that isn't valid.
local function attach(window, view)
  if not (valid_view(window) and valid_view(view)) then return false end
  window:add_child(view)
  return true
end
M._attach = attach


--------------------------------------------------------------------------------
-- Modal
--------------------------------------------------------------------------------

local function modal_up()
  local m = M._modal
  return m ~= nil and m.root ~= nil and not m.root.hidden
end
M.is_open = modal_up

-- True while the modal fades in, at most FADE_LOCK_MAX s.
local function busy()
  local m = M._modal
  if not (modal_up() and m.view) then return false end
  local a = m.view.alpha
  if not (type(a) == "number" and a < 1) then return false end
  local now = clock()
  if not (now and M._opened_at) then return false end
  return now - M._opened_at < M.FADE_LOCK_MAX
end
M.busy = busy

local function set_text(view, text)
  if view and view.text ~= text then view.text = text end
end

local function buy_label()
  local m = M._modal
  return m and m.buy
end

local function revert_confirm()
  if not M._confirm then return end
  M._confirm = nil
  local b = buy_label()
  if b then set_text(b, M._modal.buy_text) end
end
M.revert_confirm = revert_confirm

local function flash(view)
  if type(view) ~= "table" then return end
  view.hidden, view.alpha = false, 1
  M._fx[view] = (clock() or 0) + M.FX_TIME
end

-- The board and price colour for the selected item.
local function refresh_board()
  local m, row = M._modal, M._sel
  if not (m and row) then return end
  local price = M.price(row)
  set_text(m.title, item_name(row))
  set_text(m.desc, item_desc(row))
  set_text(m.price, tostring(price))
  if m.price and m.price.colors then
    m.price.colors.text = copy(M.gems() < price and M.POOR_PRICE or M.BOARD_PRICE)
  end
  if m.board and type(m.board.set_image) == "function" then
    pcall(m.board.set_image, m.board, M.frame_name(M._page, "boardDrawings", row.idx))
  end
end

local function refresh_bag(page)
  local m = M._modal
  local p = m and m.pages[page]
  if not p then return end
  for id, cell in pairs(p.bag) do
    local n = M.bag_count(id)
    cell.view.hidden = n <= 0
    if cell.qty then set_text(cell.qty, tostring(n)) end
  end
end

local function refresh_wallet()
  local m = M._modal
  if m and m.wallet then set_text(m.wallet, tostring(M.gems())) end
end

-- Select row on the page shown (glow on, others off).
function M.select(row)
  local m = M._modal
  local p = m and M._page and m.pages[M._page]
  if not (p and row) then return false end
  if M._sel ~= row then revert_confirm() end
  for _, it in pairs(p.items) do it.glow.hidden = it.row ~= row end
  M._sel = row
  refresh_board()
  return true
end

-- Show page key: the other page hidden (no flash), selection reset.
function M.show_page(page)
  local m = M._modal
  if not (m and m.pages[page]) then return false end
  revert_confirm()
  for key, p in pairs(m.pages) do
    local off = key ~= page
    p.items_view.hidden, p.bag_view.hidden = off, off
  end
  for _, v in ipairs(m.chrome or {}) do detach(v) end
  M._page = page
  m.chrome = M.add_chrome(m, page)
  refresh_bag(page)
  M.select(row_at(page, M.INITIAL_SLOT))
  return true
end

function M.turn(dir)
  if not modal_up() or busy() then return false end
  local target = M.ring_step(M._modal.ring, M._page, dir)
  if not target then return false end
  play("GUIButtonCommon")
  return M.show_page(target)
end

function M.focus_step(dir)
  if not (modal_up() and M._sel) or busy() then return false end
  local cur = slot_of(M._sel)
  for i, s in ipairs(M.FOCUS) do
    if s == cur then
      return M.select(row_at(M._page, M.FOCUS[(i - 1 + dir) % #M.FOCUS + 1]))
    end
  end
  return false
end

-- The Buy press. Returns what happened: "poor", "confirm", "bought",
-- "refused" or nil (nothing selected / closed).
function M.press_buy()
  local m, row = M._modal, M._sel
  if not (modal_up() and row) or busy() then return nil end
  local price = M.price(row)
  local gems = M.gems()
  if gems < price then
    log.info("[SHOP] refused item=%s page=%s why=price gems=%d price=%d", tostring(row.id),
      tostring(M._page), math.floor(gems), math.floor(price))
    revert_confirm()
    flash(m.arm)
    flash(m.need_more)
    refresh_board()
    play("GUIButtonCommon")
    return "poor"
  end
  local now = clock() or 0
  local c = M._confirm
  if price >= M.BIG_SPEND and not (c and c.id == row.id and now - c.at < M.CONFIRM_S) then
    M._confirm = { id = row.id, at = now }
    if m.buy then set_text(m.buy, string.format(M.CONFIRM_TEXT, price)) end
    play("GUIButtonCommon")
    return "confirm"
  end
  revert_confirm()
  local sg = need("mod.coop.shop_gems")
  if not (sg and type(sg.buy) == "function") then
    note("no_buy", "SHOP buy refused: shop_gems.buy missing")
    return "refused"
  end
  local slot = storage_slot()
  local before = M.gems()
  local ok, done, why = pcall(sg.buy, slot, row.id)
  if not (ok and done == true) then
    log.info("[SHOP] refused item=%s why=%s", tostring(row.id), short(ok and why or done))
    refresh_board()
    return "refused"
  end
  local ss = need("mod.coop.save_sync")
  -- save_sync takes the new purse (a whole number) and the bag table, both
  -- read from the slot table buy() changed (storage may reload a fresh copy).
  local okg, purse = pcall(sg.gems, slot)
  purse = okg and whole(purse) or M.gems()
  if ss and type(ss.note_gems) == "function" then pcall(ss.note_gems, purse) end
  if ss and type(ss.note_bag) == "function" then pcall(ss.note_bag, bag_table(sg, slot)) end
  play("InAppBuyGems")
  flash(m.success)
  refresh_wallet()
  refresh_bag(M._page)
  refresh_board()
  log.info("[SHOP] buy item=%s page=%s gems=%d->%d bag=%d", row.id, tostring(M._page),
    before, M.gems(), M.bag_count(row.id))
  return "bought"
end

-- Template-shaped tables (kui_db:get_table's v / r shapes).
local function tv(x, y) return { x = x, y = y } end
local function tr4(t) return { pos = tv(t[1], t[2]), size = tv(t[3], t[4]) } end

local function item_table(page, row)
  local s = slot_of(row)
  local gs, at, k = M.glow_scale(page), M.slot_pos(page, s), M.item_scale(page, s)
  return {
    class = "KView", size = tv(M.ITEM_W, M.ITEM_H), anchor = tv(M.ITEM_W / 2, M.ITEM_H / 2),
    pos = tv(at[1], at[2]), scale = tv(k, k), hit_rect = tr4(M.slot_hit(page, s)),
    children = {
      { class = "KImageView", image_name = M.frame_name(page, "IconsGlow", row.idx),
        hidden = true, scale = tv(gs, gs),
        pos = tv(M.ITEM_W * 0.5 * (1 - gs), M.ITEM_H * 0.5 * (1 - gs)) },
      { class = "KImageView", image_name = M.frame_name(page, "Icons", row.idx) },
    },
  }
end

local function bag_table(page, row)
  local s = slot_of(row)
  return {
    class = "KImageView", image_name = M.frame_name(page, "backPackIcons", row.idx),
    hidden = true, pos = tv(M.BAG_POS[s][1], M.BAG_POS[s][2]), anchor = tv(30, 28),
    children = {
      { class = "GGShaderLabel", font_name = "numbers_italic", font_size = 18,
        vertical_align = "middle", text_align = "left", fit_lines = 1, shader_margin = 8,
        text = "0", pos = tv(4, 34), size = tv(50, 20),
        colors = { text = { 255, 255, 255, 255 } }, shaders = { "p_outline", "p_glow" },
        shader_args = { { thickness = 1, outline_color = { 0, 0, 0, 1 } },
          { thickness = 1, glow_color = { 0, 0, 0, 1 } } } },
    },
  }
end

local function new_view(t)
  local cls = rawget(_G, t.class)
  if not (cls and type(cls.new_from_table) == "function") then
    error("no class " .. tostring(t.class), 0)
  end
  return cls:new_from_table(t)
end

-- One page: its six items (draw order as the template) and its backpack
-- column. Every frame must be in the atlases (no stand-in art).
local function build_page(m, page)
  for _, row in ipairs(M.ITEMS[page]) do
    for _, fam in ipairs({ "Icons", "IconsGlow", "boardDrawings", "backPackIcons" }) do
      local name = M.frame_name(page, fam, row.idx)
      if not has_frame(name) then error("missing frame " .. name, 0) end
    end
  end
  local items_view = new_view({ class = "KView", pos = tv(0, 0), size = tv(0, 0) })
  local bag_view = new_view({ class = "KView", pos = tv(-404, -148), size = tv(0, 0) })
  items_view.propagate_on_click, bag_view.propagate_on_click = true, true
  local p = { items_view = items_view, bag_view = bag_view, items = {}, bag = {} }
  for _, s in ipairs(M.slot_draw(page)) do
    local row = row_at(page, s)
    local it = new_view(item_table(page, row))
    local glow = it.children and it.children[1]
    local k = M.item_scale(page, s)
    local kd = k * M.PRESS_SCALE
    it.on_down = function(self) self.scale = vec(kd, kd) end
    it.on_up = function(self) self.scale = vec(k, k) end
    it.on_exit = function(self) self.scale = vec(k, k) end
    it.on_click = function()
      if busy() then return nil end
      play("GUIButtonCommon")
      pcall(M.select, row)
    end
    items_view:add_child(it)
    p.items[#p.items + 1] = { view = it, glow = glow, row = row }
  end
  for _, row in ipairs(M.ITEMS[page]) do
    local cell = new_view(bag_table(page, row))
    bag_view:add_child(cell)
    p.bag[row.id] = { view = cell, qty = cell.children and cell.children[1] }
  end
  items_view.hidden, bag_view.hidden = true, true
  m.slot_items:add_child(items_view)
  m.slot_bag:add_child(bag_view)
  m.pages[page] = p
end

local function shell_table(sw, sh)
  local cx, cy = M.VIEW_W / 2 - 10, M.VIEW_H / 2 + 20 + M.OY
  return {
    class = "KView", size = tv(sw, sh), colors = { background = copy(M.BACKDROP) },
    children = {
      { class = "KView", id = "mp_shop_view", size = tv(M.VIEW_W, M.VIEW_H),
        anchor = tv(M.VIEW_W / 2, 0), pos = tv(sw / 2, 0), children = {
        { class = "KImageView", id = "mp_shop_frame", image_name = M.FRAME,
          pos = tv(0, 10 + M.OY), children = {
          { class = "KImageButton", id = "mp_shop_done", pos = tv(986, 47),
            anchor = tv(17, 16), default_image_name = "levelSelect_closeBtn_0001",
            hover_image_name = "levelSelect_closeBtn_0002",
            click_image_name = "levelSelect_closeBtn_0003" },
          { class = "GGPanelHeader", id = M.HEADER_ID, text_key = M.BTN_LABEL_KEY,
            pos = tv(364, 44), size = tv(274, 32) },
        } },
        { class = "KImageView", image_name = M.BG, pos = tv(-10, 20 + M.OY) },
        -- Passes clicks on: its rect reaches over the right arrow (KView
        -- stops them by default, kui.lua:619-620).
        { class = "KView", id = "mp_shop_content", pos = tv(cx, cy), size = tv(1024, 768),
          propagate_on_click = true, propagate_on_down = true, propagate_on_up = true,
          children = {
          { class = "KImageView", id = "mp_shop_board", image_name = "inaps_boardDrawings_0001",
            pos = tv(96, -93), anchor = tv(82, 86) },
          { class = "GGLabel", id = "mp_shop_title", font_name = "body_bold", font_size = 29,
            vertical_align = "middle", text_align = "center", fit_lines = 1, text = "",
            pos = tv(189, -206), size = tv(320, 40), anchor = tv(160, 20),
            colors = { text = copy(M.BOARD_PRICE) } },
          { class = "GGLabel", id = "mp_shop_desc", font_name = M.DESC_FONT,
            font_size = M.DESC_SIZE,
            text_align = "left", fit_size = true, text = "", pos = tv(268, -110),
            size = tv(180, 114), anchor = tv(90, 57),
            colors = { background = { 255, 255, 255, 0 }, text = { 188, 205, 189, 255 } } },
          { class = "GGLabel", id = "mp_shop_price", font_name = "numbers_italic",
            font_size = 28, vertical_align = "middle", text_align = "center", text = "",
            text_shadow = true, pos = tv(270, -31), size = tv(72, 35), anchor = tv(36, 17.5),
            colors = { text = copy(M.BOARD_PRICE), text_shadow = { 35, 28, 23, 255 } } },
          { class = "GGLabel", id = "mp_shop_gems", font_name = "numbers_italic",
            font_size = 35, vertical_align = "middle", text_align = "left", fit_lines = 1,
            text = "0", pos = tv(-173, -233), size = tv(130, 44), anchor = tv(65, 22),
            colors = { text = { 254, 238, 207, 255 } } },
          { class = "KView", id = "mp_shop_items", pos = tv(0, 0), size = tv(0, 0) },
          { class = "KImageView", image_name = "inaps_backPack", pos = tv(-404, -70),
            anchor = tv(60, 214) },
          { class = "KView", id = "mp_shop_bag", pos = tv(0, 0), size = tv(0, 0) },
          { class = "GGImageButton", id = "mp_shop_buy", text_key = "BUTTON_BUY",
            default_image_name = "inaps_buyButton_0001",
            click_image_name = "inaps_buyButton_0002", font_name = "button", font_size = 32,
            vertical_align = "middle", text_shadow = true, fit_lines = 1, pos = tv(258, 37),
            anchor = tv(80, 42), text_size = tv(115, 40), text_offset = tv(23, 26),
            colors = { text = { 255, 233, 184, 255 }, text_shadow = { 53, 36, 14, 255 } } },
          { class = "GGLabel", id = "mp_shop_success", image_name = "inaps_bubble",
            text_key = "MAP_INAPPS_BUBBLE_SUCCESSFUL", font_name = "body_bold",
            font_size = 23, vertical_align = "middle", fit_lines = 2, hidden = true,
            pos = tv(-40, -150), text_size = tv(210, 90), text_offset = tv(13, 10),
            propagate_on_click = true, propagate_on_down = true, propagate_on_up = true },
          { class = "KImageView", id = "mp_shop_arm", image_name = "inaps_armUp",
            hidden = true, pos = tv(-99, 23), anchor = tv(57, 113) },
          { class = "GGLabel", id = "mp_shop_need_more", image_name = "inaps_bubble_needMore",
            text_key = "MAP_INAPPS_BUBBLE_MORE_GEMS", font_name = "body_bold",
            font_size = 28, vertical_align = "middle", fit_lines = 2, hidden = true,
            pos = tv(100, -70), anchor = tv(160, 129), text_size = tv(125, 75),
            text_offset = tv(85, 65),
            propagate_on_click = true, propagate_on_down = true, propagate_on_up = true },
        } },
      } },
    },
  }
end

M.SHELL_FRAMES = { M.FRAME, M.BG, "levelSelect_closeBtn_0001", "inaps_backPack",
  "inaps_buyButton_0001", "inaps_buyButton_0002", "inaps_bubble", "inaps_armUp",
  "inaps_bubble_needMore" }

-- Arrows, captions, crest and pips on the frame for page; returns the views.
function M.add_chrome(m, page)
  local out = {}
  local ring, frame, sm = m.ring, m.frame, m.sm
  local prev, nxt = M.ring_step(ring, page, -1), M.ring_step(ring, page, 1)
  local hp = chrome()
  local KImageButton, GGLabel = rawget(_G, "KImageButton"), rawget(_G, "GGLabel")
  local KImageView = rawget(_G, "KImageView")
  local fr = window_rect(frame)
  local k = fr.w > 0 and fr.w / frame.size.x or 1
  local fw, fh = frame.size.x, frame.size.y
  local cap_c = copy(hp.CAPTION_COLOR or { 233, 222, 178, 255 })
  local function label(w, h, x, y, size, text)
    local l = GGLabel:new(vec(w, h))
    l.pos = vec(x, y)
    l.font_name, l.font_size = hp.CAPTION_FONT or "button", size
    l.text_align, l.vertical_align, l.fit_lines = "center", "middle", 1
    l.colors.text = copy(cap_c)
    l.text = text
    l.propagate_on_click, l.propagate_on_down, l.propagate_on_up = true, true, true
    frame:add_child(l)
    out[#out + 1] = l
    return l
  end
  if prev and nxt and has_frame(hp.ARROW_PREV or "") and has_frame(hp.ARROW_NEXT or "") then
    local gap = M.arrow_gap(fw, sm.sw / k)
    local sc = hp.ARROW_SCALE or 1.6
    local cw, ch = hp.CAPTION_W or 150, hp.CAPTION_H or 26
    local sides = { { hp.ARROW_PREV, -gap, prev, -1 }, { hp.ARROW_NEXT, fw + gap, nxt, 1 } }
    for _, a in ipairs(sides) do
      local b = KImageButton:new(a[1], a[1])
      b.anchor = vec(b.size.x / 2, b.size.y / 2)
      b.scale = vec(sc, sc)
      b.pos = vec(a[2], fh / 2)
      local function scale_to(f) b.scale = vec(sc * f, sc * f) end
      b.on_enter = function() if not busy() then scale_to(hp.ARROW_HOVER or 1.1) end end
      b.on_exit = function() scale_to(1) end
      b.on_down = function() if not busy() then scale_to(hp.ARROW_DOWN or 0.95) end end
      b.on_up = function() if not busy() then scale_to(hp.ARROW_HOVER or 1.1) end end
      local dir = a[4]
      b.on_click = function()
        local ok, err = pcall(M.turn, dir)
        if not ok then log.error("shop page arrow failed: %s", short(err)) end
      end
      frame:add_child(b)
      out[#out + 1] = b
      label(cw, ch, a[2] - cw / 2, fh / 2 + (hp.CAPTION_DY or 34), hp.CAPTION_SIZE or 18,
        M.PAGE_NAMES[a[3]])
    end
  end
  local cr = M.crest_rect(fr, sm.sh, k)
  local top = (cr.y - fr.y) / k
  label(hp.CREST_W or 360, hp.CREST_LABEL_H or 26, fw / 2 - (hp.CREST_W or 360) / 2, top,
    hp.CREST_SIZE or 20, M.CREST_NAMES[page])
  local on, off = hp.PIP_ON or "", hp.PIP_OFF or ""
  if #ring > 1 and has_frame(on) and has_frame(off) then
    local n, ps = #ring, hp.PIP_SCALE or 0.4
    local py = top + (hp.CREST_H or 48) - (hp.PIP_SIZE or 20) / 2
    for i, p in ipairs(ring) do
      local pip = KImageView:new(p == page and on or off)
      pip.anchor = vec(pip.size.x / 2, pip.size.y / 2)
      pip.scale = vec(ps, ps)
      pip.pos = vec(fw / 2 + (i - (n + 1) / 2) * (hp.PIP_STEP or 26), py)
      pip.propagate_on_click, pip.propagate_on_down, pip.propagate_on_up = true, true, true
      frame:add_child(pip)
      out[#out + 1] = pip
    end
  end
  m.crest = cr
  return out
end

-- 0-255 to the 0-1 colour a shader arg takes (gg_views_custom.lua fc).
local function shader_colour(c)
  return { c[1] / 255, c[2] / 255, c[3] / 255, c[4] / 255 }
end

-- The "SHOP" header in the KR1/Frontiers look on every map (M.HEADER_ID).
-- Returns true when h was restyled.
local function style_header(h)
  if type(h) ~= "table" or type(h.colors) ~= "table" then return false end
  local GGLabel = rawget(_G, "GGLabel")
  local ref_h = type(GGLabel) == "table" and type(GGLabel.static) == "table"
    and GGLabel.static.ref_h
  local REF_H = rawget(_G, "REF_H")
  local rs = (type(ref_h) == "number" and type(REF_H) == "number" and REF_H > 0)
    and ref_h / REF_H or 1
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
  return true
end
M.style_header = style_header

local function build_modal(sm, ring)
  for _, name in ipairs(M.SHELL_FRAMES) do
    if not has_frame(name) then error("missing frame " .. name, 0) end
  end
  local root = new_view(shell_table(sm.sw, sm.sh))
  root.propagate_on_click, root.propagate_on_down, root.propagate_on_up = false, false, false
  root.propagate_on_enter = false
  local m = { root = root, sm = sm, pages = {}, ring = {} }
  m.view = child(root, "mp_shop_view")
  m.frame = child(root, "mp_shop_frame")
  m.board, m.title = child(root, "mp_shop_board"), child(root, "mp_shop_title")
  m.desc, m.price = child(root, "mp_shop_desc"), child(root, "mp_shop_price")
  m.wallet, m.buy = child(root, "mp_shop_gems"), child(root, "mp_shop_buy")
  m.success, m.arm = child(root, "mp_shop_success"), child(root, "mp_shop_arm")
  m.need_more = child(root, "mp_shop_need_more")
  m.slot_items, m.slot_bag = child(root, "mp_shop_items"), child(root, "mp_shop_bag")
  m.buy_text = m.buy and m.buy.text
  m.header = child(root, M.HEADER_ID)
  local hok, hres = pcall(style_header, m.header)
  if not hok then log.error("shop header look not set: %s", short(hres)) end
  local dok, dsize = pcall(uniform_desc_size, m.desc)
  if dok and dsize then
    log.info("SHOP board description: %s %s for every item", M.DESC_FONT, tostring(dsize))
  elseif not dok then
    log.error("shop board description size not set: %s", short(dsize))
  end
  for _, page in ipairs(ring) do
    local ok, err = pcall(build_page, m, page)
    if ok then
      m.ring[#m.ring + 1] = page
    else
      note("page_" .. page, "SHOP page %s left out: %s", page, short(err))
    end
  end
  if #m.ring == 0 then error("no page built", 0) end
  local done = child(root, "mp_shop_done")
  if done then
    done.on_click = function()
      play("GUIButtonCommon")
      pcall(M.close)
    end
  end
  if m.buy then
    m.buy.on_click = function()
      local ok, err = pcall(M.press_buy)
      if not ok then log.error("shop buy failed: %s", short(err)) end
    end
  end
  root.hidden = true
  if not attach(sm.window, root) then error("shop view not built", 0) end
  return m
end

-- The page a fresh open shows: Origins when the player is on Origins.
local function default_page(ring)
  local want = running_game() == M.ORIGINS and "kro" or "krf"
  for _, p in ipairs(ring) do if p == want then return p end end
  return ring[1]
end

function M.open()
  if M.classic() then return false end
  local sm = find_screen_map()
  if not (sm and sm.window) or modal_up() then return false end
  local ring = M.ring()
  local sig = table.concat(ring, ",")
  if M._modal and M._modal.sig ~= sig then   -- Origins joined or left the session
    detach(M._modal.root)
    M._modal = nil
  end
  if #ring == 0 then return false end
  if not M._modal then
    local ok, m = pcall(build_modal, sm, ring)
    if not ok then
      note("build", "SHOP modal not built: %s", short(m))
      return false
    end
    m.sig = sig
    M._modal = m
  end
  local m = M._modal
  m.root.hidden = false
  M._opened_at = clock()
  m.view.alpha = 0
  m.view.pos.y = M.HIDDEN_Y
  local timer = sm.window.timer
  if timer and type(timer.tween) == "function" then
    pcall(timer.tween, timer, M.FADE_IN, m.view, { alpha = 1 }, "out-quad")
    pcall(timer.tween, timer, M.FADE_IN, m.view.pos, { y = 0 }, "out-quad")
  else
    m.view.alpha, m.view.pos.y = 1, 0
  end
  refresh_wallet()
  M.show_page(default_page(m.ring))
  return true
end

function M.close()
  revert_confirm()
  local m = M._modal
  if m and m.root then m.root.hidden = true end
  M._fx = {}
  return true
end

--------------------------------------------------------------------------------
-- Map button, badge, pill
--------------------------------------------------------------------------------

local function add_button(sm)
  local GGButton, KImageView = rawget(_G, "GGButton"), rawget(_G, "KImageView")
  if not (GGButton and KImageView) then return nil end
  if not (has_frame(M.BTN_DEFAULT) and has_frame(M.BTN_HOVER)) then
    note("btn_art", "SHOP button off: no %s frames on this map", M.BTN_DEFAULT)
    return nil
  end
  local b = GGButton:new(M.BTN_DEFAULT, M.BTN_HOVER)
  b.anchor = vec(b.size.x / 2, b.size.y / 2)
  b.pos = vec(M.shop_x(sm.sw), sm.sh - M.BAR_DY)
  if b.label then
    local L = M.BTN_LABEL
    b.label.pos = vec(L.x, L.y)
    b.label.size = vec(L.w, L.h)
    b.label.text_size = b.label.size
    b.label.font_size = L.size
    b.label.vertical_align = "middle"
    b.label.text_align = "center"
    b.label.text = tr(M.BTN_LABEL_KEY) or "SHOP"
    b.label.fit_lines = 1
  end
  b.on_click = function()
    play("GUIButtonCommon")
    local ok, err = pcall(M.open)
    if not ok then log.error("shop open failed: %s", short(err)) end
  end
  if has_frame(M.BADGE) then
    local g = KImageView:new(M.BADGE)
    g.pos = vec(M.BADGE_X, M.BADGE_Y)
    g.anchor = vec(M.BADGE_AX, M.BADGE_AY)
    g.hidden = true
    g.propagate_on_click, g.propagate_on_down, g.propagate_on_up = true, true, true
    b:add_child(g)
    M._badge = g
  end
  if not attach(sm.window, b) then
    M._badge = nil
    return nil
  end
  -- Frontiers' own shop button (the parent of its gems_to_spend_view) sells
  -- from the solo slot: hidden while ours stands in its slot.
  local native = sm.gems_to_spend_view and sm.gems_to_spend_view.parent
  if type(native) == "table" and native ~= sm.window then
    native.hidden = true
    M._native_btn = native
  end
  return b
end

local function banner_rect(sm)
  local SB = rawget(_G, "StarsBanner")
  for _, c in ipairs(sm.window.children or {}) do
    if SB and type(c.isInstanceOf) == "function" and c:isInstanceOf(SB) then
      return window_rect(c)
    end
  end
  return nil
end

local function add_pill(sm)
  local game = running_game()
  if game == M.ORIGINS then
    local br = banner_rect(sm)
    if not (br and has_frame(M.PILL_IMAGE) and has_frame(M.PILL_ICON)) then return nil end
    local r = M.pill_rect(sm.sw, "kro", br)
    local s = M.PILL_SLICE
    local fw, fh = frame_units(M.PILL_IMAGE)
    if not M.slice_fits(fw, fh, M.PILL_W, M.PILL_H, s) then
      note("pill_slice", "SHOP pill off: %sx%s too small for its frame", M.PILL_W, M.PILL_H)
      return nil
    end
    local view = new_view({ class = "GG9View", image_name = M.PILL_IMAGE,
      size = tv(M.PILL_W, M.PILL_H), slice_rect = { pos = tv(s[1], s[2]), size = tv(s[3], s[4]) },
      pos = tv(r.x, r.y), children = {
      { class = "KImageView", image_name = M.PILL_ICON, pos = tv(M.PILL_ICON_X, 0) },
      { class = "GGLabel", font_name = "numbers_bold", font_size = 30, text = "0",
        vertical_align = "middle-caps", text_align = "left", fit_size = true,
        text_shadow = true, text_shadow_offset = tv(2, 2),
        pos = tv(M.PILL_LABEL_X, M.PILL_LABEL_Y), size = tv(M.PILL_LABEL_W, M.PILL_LABEL_H),
        colors = { text = copy(M.PILL_TEXT), text_shadow = copy(M.PILL_SHADOW),
          background = { 255, 255, 255, 0 } } },
    } })
    -- A GG9View whose initialize returned early has no children (no label).
    local label = valid_view(view) and view.children[2] or nil
    if label == nil or not attach(sm.window, view) then return nil end
    return { view = view, label = label, kind = "kro", rect = r }
  end
  local native = child(sm.window, "map_counters_view")
  local gems = child(sm.window, "map_counters_gems")
  if native and gems and not gems.hidden then
    return { view = native, label = gems, kind = "native", rect = M.pill_rect(sm.sw) }
  end
  local kdb = loaded("klove.kui_db")
  local GG9 = rawget(_G, "GG9View")
  if not (native and kdb and GG9 and type(kdb.get_table) == "function") then return nil end
  if not (has_frame(M.PILL_IMAGE) and has_frame(M.PILL_ICON)) then return nil end
  local t = kdb:get_table("map_counters_view", { ref_h = sm.ref_h, sw = sm.sw, premium = true })
  if type(t) ~= "table" then return nil end
  t.id = "mp_counters_view"
  local view = GG9:new_from_table(t)
  local stars, old = child(view, "map_counters_stars"), child(native, "map_counters_stars")
  if stars and old then stars.text = old.text end
  if not attach(sm.window, view) then return nil end
  native.hidden = true
  return { view = view, label = child(view, "map_counters_gems"), kind = "template",
    native = native, rect = M.pill_rect(sm.sw) }
end

local function remove_pill()
  local p = M._pill
  M._pill = nil
  if not p then return end
  if p.kind == "native" then
    p.view.hidden = false
    return
  end
  detach(p.view)
  if p.native then p.native.hidden = false end
end

--------------------------------------------------------------------------------
-- Frame step
--------------------------------------------------------------------------------

local function wrap_keys(sm)
  if sm._mp_shop_pages_keypressed or type(sm.keypressed) ~= "function" then return end
  local original = sm.keypressed
  sm._mp_shop_pages_keypressed = original
  sm.keypressed = function(self, key, isrepeat)
    if modal_up() then
      local ok, err = pcall(function()
        if busy() then return end
        if key == "escape" then
          play("GUIButtonCommon")
          M.close()
        elseif M.KEY_PAGE[key] then
          if not isrepeat then M.turn(M.KEY_PAGE[key]) end
        elseif M.KEY_ITEM[key] then
          M.focus_step(M.KEY_ITEM[key])
        elseif M.KEY_BUY[key] then
          if not isrepeat then M.press_buy() end
        end
      end)
      if not ok then log.error("shop key %s failed: %s", tostring(key), short(err)) end
      return
    end
    return original(self, key, isrepeat)
  end
end

local function reset()
  if M._modal then detach(M._modal.root) end
  detach(M._button)
  if M._native_btn then M._native_btn.hidden = false end
  remove_pill()
  M._window, M._button, M._badge, M._native_btn = nil, nil, nil, nil
  M._modal, M._page, M._sel, M._confirm, M._opened_at = nil, nil, nil, nil, nil
  M._fx = {}
end
M.reset = reset

local function tick_fx(now)
  for view, at in pairs(M._fx) do
    local left = at - now
    if left <= 0 then
      view.hidden, M._fx[view] = true, nil
    else
      view.alpha = math.min(1, left / M.FX_TIME)
    end
  end
end

-- Once per map window, before the ring reads the atlas: the loader puts the
-- KRF shop frames and shop_kro_atlas' kro_* frames into the image db on all
-- three games. Retried each frame (a table lookup) until the loader has it.
local function load_art(window)
  if M._art_window == window then return end
  local xl = loaded("mod.content.xgame_loader")
  local f = xl and xl.load_map_shop_art
  if type(f) ~= "function" then return end
  M._art_window = window
  local ok, err = pcall(f)
  if not ok then note("art", "SHOP map art not loaded: %s", short(err)) end
end

local function step()
  if M.classic() then
    if M._window then
      reset()
      note("classic", "SHOP off: Classic Co-op")
    end
    return
  end
  local sm = find_screen_map()
  local window = sm and sm.window or nil
  if not window then
    if M._window then reset() end   -- the map is gone: a level is loading
    return
  end
  if window ~= M._window then
    reset()
    M._window = window
  end
  load_art(window)
  if not M._button then
    -- Tried each frame until the shop art is there (cheap atlas lookups).
    if #M.ring() == 0 then return end
    M._button = add_button(sm)
    if not M._button then return end
    local ok, p = pcall(add_pill, sm)
    if ok then M._pill = p else note("pill", "SHOP pill not built: %s", short(p)) end
  end
  wrap_keys(sm)
  local now = clock() or 0
  local gems = M.gems()
  local up = modal_up()
  if M._badge then
    local cheap = M.cheapest(M._modal and M._modal.ring or M.ring())
    M._badge.hidden = not (cheap and gems >= cheap)
    local k = math.sin(now) * M.BADGE_BOB + M.BADGE_BASE
    local s = M._badge.scale
    if type(s) == "table" then s.x, s.y = k, k else M._badge.scale = vec(k, k) end
  end
  local pill = M._pill
  if pill then
    if pill.label then set_text(pill.label, tostring(gems)) end
    local clash = up and M._modal.crest and M.overlap(M._modal.crest, pill.rect)
    pill.view.hidden = clash and true or false
  end
  if up then
    if M._confirm and now - M._confirm.at >= M.CONFIRM_S then revert_confirm() end
    tick_fx(now)
    refresh_wallet()
  end
end

-- Called every frame (map_button.update). Never throws.
function M.update()
  local ok, err = pcall(step)
  if not ok then note("step:" .. short(err), "SHOP step failed: %s", short(err)) end
end

return M
