-- ui/shop_bag_hud.lua: the in-battle item bag, the partner item notice and
-- the victory / defeat "+N" gems gnome (TASK-718, design: vault note
-- w17r-03 sections 4 and 5).
--
-- Bag: the last button of the powers row (Power 1, Power 2, [Origins power
-- 3], Bag; game_gui.lua:3403 puts the bag at the last power + 66). It opens
-- a tray built like the game's game_gui_bag_view (bagbar_bg 9-slice, six
-- backPack_icons slots 64 apart, bagbar_separator) with a compact two-page
-- toggle: "Linirea & Frontiers" (items 1-6) and "Origins" (items 7-12, the
-- kro_ custom atlas). Each slot shows the LOCAL player's own bag only:
-- qty 0 = the sepia backPack_icons_off frame, qty > 0 = the bright frame
-- and a white outlined count (BagItemButton, :2781-2830).
--
-- Hidden (one log line per reason) in Classic Co-op, in Heroic and Iron
-- (level_mode 2/3, owner rule: items off there), without the shop_item
-- module, or when any frame it needs is missing (no stand-in art). While it
-- is up, the game's own bag button (Frontiers, is_premium) stays hidden.
--
-- Zero click-through: the tray and its inner views have propagate_on_* =
-- false (the game's template has true, so clicks on its wood reached the
-- map). The tray sits in the free row between the bag and the call-wave
-- plate when it fits, else (narrow screens, P3-P6 portrait strip) it lifts
-- above the row and the strip. The top bar is far above either place.
--
-- Instant items (no style: shop_catalog targeted = false) fire on the slot
-- click / F key: request_use(id) with no point, no aim step; a local
-- refusal shows notify_refused's notice.
-- Aiming (targeted items): picking an owned item sets
-- game_gui.mode = AIM_PREFIX .. id with the item's cursor (the game's orange
-- point / area ring + pointer_bag_item frame, MousePointer :4583-4655). A
-- left click on the field (a catcher right above pickview, under every HUD
-- layer) calls shop_item.request_use(id, wx, wy): the host runs the item,
-- this module never runs a vanilla effect. Right click, Esc or Q cancels.
--
-- States: bag default / hover (tooltip "Item bag (Q)") / selected (tray
-- open or aiming) / hidden; tray hidden / sliding / open; slot off (qty 0)
-- / on / pressed / pending (sent, waiting for the host's count); aiming
-- point / area, fired (confirm), refused (invalid cross). Inputs: mouse,
-- Q, Tab (page while open), F1-F6, Esc, right click. No controller in levels.
--
-- Source contract (mod.net.shop_item, SE; nil-safe until it exists):
--   local_bag() -> { [item_id or item key] = qty } for the local player
--   request_use(id, wx, wy) -> true when sent
--   can_use_at(id, wx, wy) -> bool (optional)
-- Callers: notify_partner_use(pid, item_id, name) on both screens when any
-- player used an item; notify_refused(id, why) when the host refused this
-- player's use; show_level_gems(pay, first_clear) at victory/defeat.
-- Wiring: attach() once per game_gui table (as the lobby's kro_ult latch).
--
-- No drawing of its own: game views only, drawn by game_gui's window and
-- taken away with the level by game_gui:destroy().
local M = {}

local log = require("mod.logger").get("BAG_UI")

M.SOURCES = { "mod.net.shop_item" }
M.AIM_PREFIX = "MP_BAG_ITEM_"
M.BAG_KEY = "q"
M.PAGE_KEY = "tab"
M.SLOT_KEYS = { f1 = 1, f2 = 2, f3 = 3, f4 = 4, f5 = 5, f6 = 6 }
M.TIP_TEXT = "Item bag (Q)"
M.LOCK_MODES = { [2] = true, [3] = true }   -- GAME_MODE_HEROIC, GAME_MODE_IRON
M.BAG_STEP = 66                             -- game_gui.lua:3403
M.BAG_Y = 29.5
M.BAG_FRAMES = { default = "power_bag_button_0001", hover = "power_bag_button_0002",
  selected = "power_bag_button_0003", icon = "power_bag_button_0004" }
M.TIP_BG = "tooltip_bg_standard"
M.TRAY_BG = "bagbar_bg"
M.TRAY_SEP = "bagbar_separator"
M.TRAY_SLICE = { pos = { x = 15, y = 15 }, size = { x = 20, y = 12 } }
M.TRAY_W, M.TRAY_H = 400, 90                -- game_gui_bag_view
M.TOGGLE_W = 40                             -- extra width for the page arrow
M.TRAY_ROW_Y = 25                           -- y_shown = sh + 25 (:3437)
M.GAP = 8
M.SLIDE_S = 0.25
M.LIFT_SLIDE = 24
M.PENDING_S = 1.5
M.POINTERS = { point = "pointer_point_orange", area = "pointer_area_orange" }
M.POINTER_LAST = 10
M.ARROW_NEXT, M.ARROW_PREV = "options_difArrows_0002", "options_difArrows_0001"
M.STRIP_ID = "mp_portrait_strip"            -- the P3-P6 strip (SE, TASK-713 4b)
M.WAVE_PLATE_W = 184.6                      -- bg_bottom_right when not found

-- iap_data item_idx (kr1-desktop/data/iap_data.lua) and Origins' 7-12
-- (w17 art pack order). Names: the game's INAPP_NAME_%04i when it has one.
-- style: the aim ring of a targeted item (shop_catalog / shop_item
-- targeted = true: the host uses the clicked point). No style: instant, a
-- slot click fires it at once (the host ignores any point for these).
M.ITEMS = {
  { key = "atomic_bomb", name = "Fat Boy" },
  { key = "atomic_freeze", name = "Chill Wand" },
  { key = "dynamite", name = "Dynamite", style = "area" },
  { key = "freeze", name = "Frozotov", style = "area" },
  { key = "hearts", name = "Heartbox" },
  { key = "coins", name = "Gold Bag" },
  { key = "wrath_of_elynia", name = "Wrath of Elynie" },
  { key = "rod_dragon_fire", name = "Rod of Dragon Fire", style = "area" },
  -- KR3 user_item_horn_heroism buffs soldiers and towers within 250 of the
  -- clicked point (shop_catalog, shop_item: targeted): an area aim.
  { key = "horn_heroism", name = "Horn of Heroism", style = "area" },
  { key = "teleport_scroll", name = "Teleport Scroll", style = "area" },
  { key = "hand_midas", name = "Hand of Midas" },
  { key = "gem_timewarp", name = "Timewarp Gem" },
}
-- Slot order: the game's (coins, hearts, freeze, dynamite, atomic freeze,
-- atomic bomb: point items first), and the same rule for Origins.
M.PAGES = {
  { name = "Linirea & Frontiers", prefix = "", ids = { 6, 5, 4, 3, 2, 1 } },
  { name = "Origins", prefix = "kro_", ids = { 11, 9, 12, 10, 8, 7 } },
}

-- Tray slots (game_gui_bag_view / game_gui_bag_item_button, GUI units).
local SLOTS_X, SLOTS_Y, SLOTS_W, SLOTS_H = 42, 6, 384, 60
local SLOT_STEP, SLOT_CY = 64, 27.5
local SLOT_ANCHOR_X = 29
local SLOT_DOWN = 0.95
local QTY_X, QTY_Y, QTY_W, QTY_H = 6, 32, 38, 16
local QTY_FONT, QTY_SIZE = "infobar_stats", 15
local QTY_OUTLINE = { thickness = 1, outline_color = { 0, 0, 0, 1 } }
local QTY_GLOW = { thickness = 1, glow_color = { 0, 0, 0, 1 } }
local SEP_X0, SEP_COUNT = 30, 5
local ARROW_X_FROM_RIGHT, ARROW_Y = 22, 36
-- Page caption above the tray: cream, dark outline (13.4:1 on #231C17).
local CAP_H, CAP_FONT, CAP_SIZE = 18, "body", 13
local CAP_COLOR = { 240, 230, 185, 255 }
local CAP_OUTLINE = { thickness = 1.5, outline_color = { 0.14, 0.11, 0.09, 1 } }
-- Tooltip (the ult tooltip's box and body font).
local TIP_W, TIP_H, TIP_PAD, TIP_GAP = 120, 28, 6, 6
local TIP_FONT, TIP_SIZE, TIP_COLOR = "body", 12, { 240, 230, 185, 255 }

-- Partner notice (hud_counters units, the ping pills' column under the
-- wave box: x 233, rows from y 73, 23 apart; ui/ping_display.lua).
M.NOTICE_S, M.NOTICE_FADE, M.NOTICE_MAX = 2.5, 0.5, 4
local NOTE_X, NOTE_Y0, NOTE_STEP = 233, 73, 24
local PING_STEP = 23
local NOTE_W, NOTE_H = 200, 20
local NOTE_PILL = "select_bg"
local NOTE_FONT, NOTE_SIZE = "hud", 11
local NOTE_TEXT = { 240, 230, 185, 255 }        -- 13.4:1 on the pill
local NOTE_PAD, NOTE_BADGE_W = 6, 24
local DEFAULT_COLORS = {                          -- top_gold_bar.PLAYER_COLORS
  { 110, 160, 255, 255 }, { 255, 154, 92, 255 }, { 224, 123, 224, 255 },
  { 79, 210, 200, 255 }, { 180, 140, 255, 255 }, { 216, 184, 120, 255 },
}
local MAX_PID, NAME_MAX = 8, 12
-- A refused use (notify_refused): the game's button click and a short
-- reason in the notice row; the item icon names the item. Reason codes are
-- shop_item's M.WHY keys.
M.REFUSED_SOUND = "GUIButtonCommon"
M.REFUSED_DEFAULT = "Can't use now"
M.REFUSED_TEXT = {
  cooldown = "Not ready yet", gap = "Not ready yet", rate = "Not ready yet",
  cap = "Limit reached", count = "None left", active = "Already active",
  level = "Not in this level", gated = "Not in this mode", heroes = "No hero here",
  hp = "Not needed", point = "Can't go there",
}

-- Gems gnome (game_gui_gems_view template; DefeatView :4036-4099).
M.GNOME = "win_Gnome"
M.GEMS_SOUND = "InAppExtraGold"
M.GEMS_FONT, M.GEMS_SIZE = "numbers_bold", 44
local GEMS_COLOR = { 255, 255, 255, 255 }
local GEMS_OUTLINE = { thickness = 1.5, outline_color = { 0, 0.62, 0.706, 1 } }
local GEMS_GLOW = { thickness = 1, glow_color = { 0, 0.62, 0.706, 1 } }
local GEMS_TILT = math.rad(-14)
-- "FIRST CLEAR x2" (w23b-02): a level plate on the gnome (not the tilted
-- +N label), centred under +N on the chest's lower edge, in the game's
-- button font, cream-gold with a dark outline (12.6:1 on select_bg's
-- #2B211B). The plate is the bag notices' pill; text is its sibling (a
-- child would be squashed by the plate's non-uniform scale).
M.FIRST_TEXT = "FIRST CLEAR x2"
M.FIRST_PLATE = "select_bg"
local FIRST_W, FIRST_H, FIRST_GAP, FIRST_PAD = 210, 34, 1, 8
local FIRST_FONT, FIRST_SIZE = "button", 26
local FIRST_COLOR = { 255, 230, 128, 255 }
local FIRST_OUTLINE = { thickness = 2, outline_color = { 0.14, 0.11, 0.09, 1 } }
M.GEMS_VICTORY = { x = 220, x_heroic = 240, y = 90, dx = 170, delay = 1.0,
  label = { x = 106, y = 145, w = 60, h = 48 }, native = "gems_view" }
M.GEMS_DEFEAT = { x = 300, y = 120, to_x = 400, delay = 0.5,
  label = { x = 94, y = 140, w = 90, h = 48 }, native = "defeat_gems_view" }
local GEMS_SLIDE_S = 0.4

M._source = nil
M._required = false
M._why = nil
M._gg = nil
M._hud, M._btn, M._icon, M._tip, M._tray, M._catcher = nil, nil, nil, nil, nil, nil
M._cap, M._arrow, M._slots = nil, nil, {}
M._pages = {}            -- indexes into M.PAGES that have every frame
M._page = 1
M._open, M._t = false, 0
M._lift = false
M._hover = false
M._aim = nil             -- item id being aimed
M._pending = {}          -- id -> { qty = at send, until_ts }
M._counts = {}
M._notes = {}            -- { view, age }
M._notes_hud = nil
M._gems = nil
M._why_gems = nil

local function note(why)
  if why == M._why then return end
  M._why = why
  if why then log.info("[BAG_UI] hidden: %s", why) end
end

local function game_gui()
  local gg = package.loaded["game_gui"] or package.loaded["all-desktop.game_gui"]
  return type(gg) == "table" and gg or nil
end

local function image_db()
  local I = package.loaded["klove.image_db"]
  return type(I) == "table" and I or nil
end

local function has_frame(name)
  local I = image_db()
  return type(name) == "string" and I ~= nil and type(I.db_atlas) == "table"
    and type(I.db_atlas[name]) == "table"
end

local function vec(x, y)
  return package.loaded["klua.vector"].v(x, y)
end

local function num(v, default)
  return (type(v) == "number" and v == v) and v or default
end

local function passthrough(v)
  v.propagate_on_click, v.propagate_on_down, v.propagate_on_up = true, true, true
end

local function blocking(v)
  v.propagate_on_click, v.propagate_on_down, v.propagate_on_up = false, false, false
end

local function source()
  if type(M._source) == "table" then return M._source end
  for _, name in ipairs(M.SOURCES) do
    local m = package.loaded[name]
    if type(m) == "table" then return m end
  end
  if not M._required then
    M._required = true
    local ok, m = pcall(require, M.SOURCES[1])
    if ok and type(m) == "table" then return m end
  end
  return nil
end

function M.set_source(mod)
  M._source = type(mod) == "table" and mod or nil
end

local function item_frames(id)
  local prefix = id > 6 and "kro_" or ""
  return string.format("%sbackPack_icons_%04i", prefix, id),
    string.format("%sbackPack_icons_off_%04i", prefix, id),
    string.format("%spointer_bag_item_%04i", prefix, id)
end

function M.item_name(id)
  local it = M.ITEMS[id]
  if not it then return "?" end
  local tr = rawget(_G, "_")
  if type(tr) == "function" then
    local key = string.format("INAPP_NAME_%04i", id)
    local ok, s = pcall(tr, key)
    if ok and type(s) == "string" and s ~= "" and s ~= key then return s end
  end
  return it.name
end

-- Classic Co-op: the session ruleset (TASK-710 classic_rules / fuse); an
-- unknown ruleset is One Kingdom, as every TASK-710 gate.
local function classic()
  local cr = package.loaded["mod.coop.classic_rules"]
  if type(cr) == "table" and type(cr.active) == "function" then
    local ok, c = pcall(cr.active)
    if ok and c == true then return true end
  end
  local f = package.loaded["mod.coop.fuse"]
  if type(f) == "table" and type(f.is_classic) == "function" then
    local ok, c = pcall(f.is_classic)
    return ok and c == true
  end
  return false
end

-- The local player's own counts per item id (0 when unknown), or nil, why.
function M.counts()
  local src = source()
  if not src then return nil, "no shop_item module" end
  if type(src.local_bag) ~= "function" then return nil, "shop_item without local_bag" end
  local ok, bag = pcall(src.local_bag)
  if not ok or type(bag) ~= "table" then return nil, "local_bag failed" end
  local out = {}
  for id, it in ipairs(M.ITEMS) do
    local q = bag[id]
    if q == nil then q = bag[it.key] end
    out[id] = math.max(0, math.floor(num(q, 0)))
  end
  return out
end

-- nil when this level may show the bag, else why not.
function M.level_problem(gg)
  if not gg or type(gg.game) ~= "table" then return "not in a level" end
  if classic() then return "Classic Co-op" end
  local store = gg.game.store
  if type(store) == "table" and M.LOCK_MODES[store.level_mode] then
    return "Heroic/Iron (items off)"
  end
  local hud = gg.hud_bottom
  if type(hud) ~= "table" or type(hud.powers) ~= "table" then return "no power bar" end
  if type(gg.power_1) ~= "table" or type(gg.power_2) ~= "table" then return "no power buttons" end
  return nil
end

local function page_ok(page)
  for _, id in ipairs(page.ids) do
    local on, off, ptr = item_frames(id)
    if not (has_frame(on) and has_frame(off) and has_frame(ptr)) then return false end
  end
  return true
end

-- The tray's 9-slice canvas is drawn in GG9View:initialize between a push
-- and a pop: its atlas image must be loaded before, or G.draw(nil) throws
-- inside the push (a leaked push).
local function tray_atlas_ok()
  local I = image_db()
  if not I or type(I.s) ~= "function" or type(I.i) ~= "function" then return false end
  local ok, ss = pcall(I.s, I, M.TRAY_BG)
  if not ok or type(ss) ~= "table" then return false end
  local oki, img = pcall(I.i, I, ss.atlas)
  return oki and img ~= nil
end

local function frames_problem()
  if not image_db() then return "no image db" end
  for _, name in pairs(M.BAG_FRAMES) do
    if not has_frame(name) then return "frame " .. name .. " missing" end
  end
  for _, name in ipairs({ M.TRAY_BG, M.TRAY_SEP, M.ARROW_NEXT, M.ARROW_PREV }) do
    if not has_frame(name) then return "frame " .. name .. " missing" end
  end
  for _, prefix in pairs(M.POINTERS) do
    for i = 1, M.POINTER_LAST do
      local name = string.format("%s_%04i", prefix, i)
      if not has_frame(name) then return "frame " .. name .. " missing" end
    end
  end
  if not tray_atlas_ok() then return "tray atlas not loaded" end
  for _, cls in ipairs({ "KView", "KImageView", "GG9View", "GGShaderLabel" }) do
    if type(rawget(_G, cls)) ~= "table" then return "game class " .. cls .. " missing" end
  end
  local any = false
  for _, page in ipairs(M.PAGES) do any = any or page_ok(page) end
  if not any then return "no page with all its item frames" end
  return nil
end

-- x of the bag in the powers view: one step after the row's last button
-- (native power_3, else the mod's shown Origins power 3, else power 2).
function M.bag_x(gg)
  local last = gg.power_3 or gg.power_2
  local ult = package.loaded["mod.ui.kro_ult_hud"]
  local ub = type(ult) == "table" and ult._btn or nil
  if not gg.power_3 and type(ub) == "table" and not ub.hidden
      and ub.parent == gg.hud_bottom.powers then
    last = ub
  end
  return last.pos.x + M.BAG_STEP
end

local function rect(v, hud)
  local x1, y1 = v:view_to_view(0, 0, hud)
  local x2, y2 = v:view_to_view(v.size.x, v.size.y, hud)
  return { x = math.min(x1, x2), y = math.min(y1, y2), w = math.abs(x2 - x1),
    h = math.abs(y2 - y1) }
end

-- Where the row ends in hud_bottom units (the P3-P6 strip starts after it).
function M.row_end_x(gg)
  if not (M._btn and gg and gg.hud_bottom) then return nil end
  local r = rect(M._btn, gg.hud_bottom)
  return r.x + r.w
end

function M.set_strip(view)
  M._strip = type(view) == "table" and view or nil
end

local function strip_view(gg)
  if M._strip and M._strip.parent then return M._strip end
  for _, c in ipairs(gg.hud_bottom.children or {}) do
    if c.id == M.STRIP_ID then return c end
  end
  return nil
end

-- The tray's place for width w in hud_bottom units: { x, y_shown, y_hidden,
-- lifted } (anchor bottom left). In the row between the bag and the
-- call-wave plate when it fits and no strip is up; else above the row.
function M.layout(gg, w)
  local hud = gg.hud_bottom
  local sw, sh = num(gg.sw, 1024), num(gg.sh, 768)
  local b = rect(M._btn, hud)
  local row_left = rect(gg.power_1, hud).x  -- the hero portraits end before it
  local nw = hud.next_wave or gg.next_wave
  local wave_left = type(nw) == "table" and rect(nw, hud).x or sw - M.WAVE_PLATE_W
  local right_max = wave_left - M.GAP
  local sv = strip_view(gg)
  local strip = sv and not sv.hidden and rect(sv, hud) or nil
  local left = math.floor((b.x + b.w + wave_left) / 2 - w / 2)
  if not strip and left >= b.x + b.w + M.GAP and left + w <= right_max then
    return { x = left, y_shown = sh + M.TRAY_ROW_Y, y_hidden = sh + M.TRAY_H, lifted = false }
  end
  local top = b.y
  if strip then top = math.min(top, strip.y) end
  local bottom = top - M.GAP
  left = math.floor(b.x + b.w / 2 - w / 2)
  left = math.max(row_left, math.min(right_max - w, left))
  return { x = left, y_shown = bottom, y_hidden = bottom + M.LIFT_SLIDE, lifted = true }
end

local function store_ts(gg)
  local store = gg and gg.game and gg.game.store
  return store and num(store.ts, 0) or 0
end

local function aim_mode(id)
  return M.AIM_PREFIX .. tostring(id)
end

local function sync_catcher()
  if M._catcher then M._catcher.hidden = M._aim == nil end
end

local function set_img(v, name)
  if v.image_name ~= name and type(v.set_image) == "function" then v:set_image(name) end
  v.image_name = name
end

local function sync_button()
  local btn = M._btn
  if not btn then return end
  local f = M.BAG_FRAMES
  local name = (M._open or M._aim) and f.selected or (M._hover and f.hover or f.default)
  set_img(btn, name)
end

-- Stops aiming. True when it was aiming.
function M.cancel()
  local id = M._aim
  if not id then return false end
  M._aim = nil
  local gg = M._gg
  if gg and gg.mode == aim_mode(id) then gg:set_mode() end
  sync_catcher()
  sync_button()
  return true
end

function M.close()
  if not M._open then return false end
  M._open = false
  sync_button()
  return true
end

function M.is_shown()
  return M._btn ~= nil and not M._btn.hidden
end

function M.is_open()
  return M._open
end

-- deselect_all without closing what the caller is about to open.
local function deselect(gg)
  if type(gg.deselect_all) == "function" then pcall(gg.deselect_all, gg) end
end

function M.open()
  local gg = M._gg
  if not M.is_shown() or M._open then return false end
  deselect(gg)
  M._open = true
  if M._tip then M._tip.hidden = true end
  sync_button()
  return true
end

function M.toggle()
  if M._aim then return M.cancel() end
  if M._open then return M.close() end
  return M.open()
end

local function usable(id)
  return (M._counts[id] or 0) > 0 and M._pending[id] == nil
end

-- An instant item: request_use(id) now, no point. True when sent.
local function fire_now(gg, id)
  M.cancel()
  local src = source()
  if not src or type(src.request_use) ~= "function" then
    log.error("[BAG_UI] use: no request_use")
    return false
  end
  local can_ok, can = true, true
  if type(src.can_use_at) == "function" then can_ok, can = pcall(src.can_use_at, id) end
  local ok, sent = false, false
  if can_ok and can then ok, sent = pcall(src.request_use, id) end
  if not (ok and sent) then
    if not ok and can_ok and can then
      log.error("[BAG_UI] request_use failed: %s", tostring(sent))
    end
    M.notify_refused(id)
    return false
  end
  M._pending[id] = { qty = M._counts[id] or 0, until_ts = store_ts(gg) + M.PENDING_S }
  M._open = false
  sync_button()
  log.info("[BAG_UI] use sent item=%d (instant)", id)
  return true
end

-- A click on a slot or its F key: an instant item fires, a targeted one
-- aims (the same item again cancels). True when something changed.
function M.pick(id)
  local gg = M._gg
  if not M.is_shown() or not M.ITEMS[id] then return false end
  if M._aim == id then return M.cancel() end
  if not usable(id) then return false end
  if not M.ITEMS[id].style then return fire_now(gg, id) end
  deselect(gg)
  M._open = false
  M._aim = id
  gg:set_mode(aim_mode(id))
  sync_catcher()
  sync_button()
  log.debug("[BAG_UI] aiming item %d", id)
  return true
end

local function shown_ids()
  local page = M.PAGES[M._pages[M._page] or 1]
  return page and page.ids or {}
end

function M.toggle_page()
  if #M._pages < 2 then return false end
  M._page = M._page % #M._pages + 1
  return true
end

-- A left click on the field while aiming. x, y are window units.
local function catcher_down(gg, button, x, y)
  local id = M._aim
  if not id then return true end
  if button ~= 1 then return true end
  local src = source()
  local wx, wy = gg:u2g(vec(x, y))
  if not src or type(src.request_use) ~= "function" then
    log.error("[BAG_UI] use: no request_use")
    return false
  end
  if type(src.can_use_at) == "function" then
    local ok, can = pcall(src.can_use_at, id, wx, wy)
    if not (ok and can) then
      pcall(gg.show_invalid_point_cross, gg, x, y)
      return false
    end
  end
  local ok, sent = pcall(src.request_use, id, wx, wy)
  if not (ok and sent) then
    if not ok then log.error("[BAG_UI] request_use failed: %s", tostring(sent)) end
    pcall(gg.show_invalid_point_cross, gg, x, y)
    return false
  end
  M._pending[id] = { qty = M._counts[id] or 0, until_ts = store_ts(gg) + M.PENDING_S }
  M.cancel()
  pcall(gg.show_point_confirm, gg, x, y)
  log.info("[BAG_UI] use sent item=%d at %d,%d", id, math.floor(wx), math.floor(wy))
  return false
end

local function build_catcher(gg)
  local pv = gg.pickview
  local parent = type(pv) == "table" and pv.parent or nil
  if not parent or type(parent.children) ~= "table" then return nil end
  local c = rawget(_G, "KView"):new(vec(pv.size.x, pv.size.y))
  c.pos = vec(pv.pos.x, pv.pos.y)
  c.anchor = vec(pv.anchor.x, pv.anchor.y)
  c.colors.background = { 0, 0, 0, 0 }
  c.id = "mp_bag_catcher"
  c.hidden = true
  c.propagate_on_click, c.propagate_on_up = true, true
  c.on_down = function(_, button, x, y) return catcher_down(gg, button, x, y) end
  local at = #parent.children + 1
  for i, v in ipairs(parent.children) do
    if v == pv then at = i + 1 break end
  end
  table.insert(parent.children, at, c)
  c.parent = parent
  return c
end

-- The item cursors: the game's orange ring with the item's pin on it.
local function add_pointers(gg)
  local mp = gg.mouse_pointer
  if type(mp) ~= "table" or type(mp.pointers) ~= "table" then return end
  local KImageView = rawget(_G, "KImageView")
  for _, pi in ipairs(M._pages) do
    for _, id in ipairs(M.PAGES[pi].ids) do
      local prefix = M.POINTERS[M.ITEMS[id].style]
      if prefix then                  -- instant items never aim
        local ring = KImageView:new(prefix .. "_0001")
        ring.anchor = vec(ring.size.x / 2, ring.size.y / 2)
        ring.animation = { from = 1, to = M.POINTER_LAST, prefix = prefix }
        ring.loop = true
        local _, _, ptr = item_frames(id)
        local pin = KImageView:new(ptr)
        pin.anchor = vec(pin.size.x / 2, pin.size.y)
        pin.pos = vec(ring.size.x / 2, ring.size.y / 2)
        ring:add_child(pin)
        mp.pointers[aim_mode(id)] = { default = ring }
      end
    end
  end
end

local function shader_label(w, h, font, size, color, args)
  local lbl = rawget(_G, "GGShaderLabel"):new(vec(w, h))
  lbl.font_name, lbl.font_size = font, size
  lbl.colors.text = { unpack(color) }
  lbl.colors.background = { 0, 0, 0, 0 }
  lbl.shaders = { "p_outline", "p_glow" }
  lbl.shader_margin = 8
  lbl.shader_args = args
  lbl.fit_lines = 1
  lbl.text_align, lbl.vertical_align = "left", "middle"
  return lbl
end

-- "&" may be missing from a locale's font: then "and".
local function caption_text(name)
  local F = package.loaded["klove.font_db"]
  if type(F) ~= "table" or type(F.f) ~= "function" or not name:find("&", 1, true) then
    return name
  end
  local ok, font = pcall(F.f, F, CAP_FONT, CAP_SIZE)
  if not ok or font == nil then return name end
  local okh, has = pcall(function() return font:hasGlyphs("&") end)
  if okh and has == false then return (name:gsub("&", "and")) end
  return name
end

local function build_tray(hud)
  local two = #M._pages > 1
  local w = M.TRAY_W + (two and M.TOGGLE_W or 0)
  local tray = rawget(_G, "GG9View"):new(M.TRAY_BG, vec(w, M.TRAY_H), M.TRAY_SLICE)
  if not tray then return nil end
  tray.id = "mp_bag_tray"
  tray.anchor = vec(0, M.TRAY_H)
  tray.hidden = true
  blocking(tray)
  local KView, KImageView = rawget(_G, "KView"), rawget(_G, "KImageView")
  local seps = KView:new(vec(SLOTS_W, SLOTS_H))
  seps.pos = vec(SLOTS_X, SLOTS_Y)
  blocking(seps)
  for i = 0, SEP_COUNT - 1 do
    local s = KImageView:new(M.TRAY_SEP)
    s.anchor = vec(s.size.x / 2, s.size.y / 2)
    s.pos = vec(SEP_X0 + i * SLOT_STEP, SLOT_CY)
    passthrough(s)
    seps:add_child(s)
  end
  tray:add_child(seps)
  local contents = KView:new(vec(SLOTS_W, SLOTS_H))
  contents.id = "mp_bag_contents"
  contents.pos = vec(SLOTS_X, SLOTS_Y)
  blocking(contents)
  tray:add_child(contents)
  M._slots = {}
  local first_on = item_frames(M.PAGES[M._pages[1]].ids[1])
  for i = 1, 6 do
    local icon = KImageView:new(first_on)
    icon.anchor = vec(SLOT_ANCHOR_X, SLOT_CY)
    icon.pos = vec((i - 1) * SLOT_STEP, SLOT_CY)
    blocking(icon)
    icon.on_click = function() M.pick(shown_ids()[i]) end
    icon.on_down = function(self)
      self.scale = vec(SLOT_DOWN, SLOT_DOWN)
    end
    icon.on_up = function(self)
      self.scale = vec(1, 1)
    end
    icon.on_exit = icon.on_up         -- released elsewhere: not left pressed
    local qty = shader_label(QTY_W, QTY_H, QTY_FONT, QTY_SIZE, { 255, 255, 255, 255 },
      { QTY_OUTLINE, QTY_GLOW })
    qty.pos = vec(QTY_X, QTY_Y)
    qty.text = ""
    passthrough(qty)
    icon:add_child(qty)
    contents:add_child(icon)
    M._slots[i] = { icon = icon, qty = qty }
  end
  local cap = shader_label(w, CAP_H, CAP_FONT, CAP_SIZE, CAP_COLOR, { CAP_OUTLINE })
  cap.shaders = { "p_outline" }
  cap.text_align = "center"
  cap.anchor = vec(0, CAP_H)
  cap.pos = vec(0, 0)
  blocking(cap)
  cap.on_click = function() M.toggle_page() end
  tray:add_child(cap)
  M._cap = cap
  if two then
    local arrow = KImageView:new(M.ARROW_NEXT)
    arrow.anchor = vec(arrow.size.x / 2, arrow.size.y / 2)
    arrow.pos = vec(w - ARROW_X_FROM_RIGHT, ARROW_Y)
    blocking(arrow)
    arrow.on_click = function() M.toggle_page() end
    tray:add_child(arrow)
    M._arrow = arrow
  end
  hud:add_child(tray)
  return tray
end

local function build_tip(hud)
  local GGLabel = rawget(_G, "GGLabel")
  if not has_frame(M.TIP_BG) or type(GGLabel) ~= "table" then return nil end
  local tip = rawget(_G, "KView"):new(vec(TIP_W, TIP_H))
  local bg = rawget(_G, "KImageView"):new(M.TIP_BG)
  bg.scale = vec(TIP_W / bg.size.x, TIP_H / bg.size.y)
  passthrough(bg)
  tip:add_child(bg)
  local lbl = GGLabel:new(vec(TIP_W - 2 * TIP_PAD, TIP_H))
  lbl.font_name, lbl.font_size = TIP_FONT, TIP_SIZE
  lbl.colors.text = { unpack(TIP_COLOR) }
  lbl.text_align, lbl.vertical_align = "center", "middle"
  lbl.pos = vec(TIP_PAD, 0)
  lbl.text = M.TIP_TEXT
  passthrough(lbl)
  tip:add_child(lbl)
  passthrough(tip)
  tip.hidden = true
  tip.id = "mp_bag_tip"
  hud:add_child(tip)
  return tip
end

local function show_tip(gg)
  local tip, btn = M._tip, M._btn
  if not tip or M._open or M._aim then return end
  local hud = gg.hud_bottom
  local cx, top = btn:view_to_view(btn.size.x / 2, 0, hud)
  local sw = num(gg.sw, TIP_W)
  tip.pos = vec(math.max(0, math.min(sw - TIP_W, cx - TIP_W / 2)), top - TIP_GAP - TIP_H)
  tip.hidden = false
end

local function hide_all()
  M.cancel()
  M._open, M._t = false, 0
  if M._btn then M._btn.hidden = true end
  if M._tray then M._tray.hidden = true end
  if M._tip then M._tip.hidden = true end
end

-- Slots of the shown page: frame by count, count label, pending done.
local function sync_slots(gg)
  local counts = M.counts()
  if not counts then return false end
  M._counts = counts
  local ts = store_ts(gg)
  for id, p in pairs(M._pending) do
    if (counts[id] or 0) < p.qty or ts >= p.until_ts then M._pending[id] = nil end
  end
  if M._aim and not usable(M._aim) and M._pending[M._aim] == nil then M.cancel() end
  local ids = shown_ids()
  for i, s in ipairs(M._slots) do
    local id = ids[i]
    local on, off = item_frames(id)
    local q = counts[id] or 0
    local live = q > 0 and M._pending[id] == nil
    set_img(s.icon, live and on or off)
    s.qty.hidden = q <= 0
    local text = tostring(q)
    if s.qty.text ~= text then s.qty.text = text end
  end
  local page = M.PAGES[M._pages[M._page]]
  local cap = page and caption_text(page.name) or ""
  if #M._pages > 1 then cap = string.format("%s  %d/%d", cap, M._page, #M._pages) end
  if M._cap and M._cap.text ~= cap then M._cap.text = cap end
  if M._arrow then set_img(M._arrow, M._page == 1 and M.ARROW_NEXT or M.ARROW_PREV) end
  return true
end

local function ease_out_quad(t)
  return 1 - (1 - t) * (1 - t)
end

local function sync_tray(gg, dt)
  local tray = M._tray
  if not tray then return end
  local step = num(dt, 0) / M.SLIDE_S
  M._t = math.max(0, math.min(1, M._t + (M._open and step or -step)))
  tray.hidden = M._t <= 0
  if tray.hidden then return end
  local lay = M.layout(gg, tray.size.x)
  M._lift = lay.lifted
  local e = ease_out_quad(M._t)
  tray.pos = vec(lay.x, lay.y_hidden + (lay.y_shown - lay.y_hidden) * e)
  tray.alpha = lay.lifted and e or 1
end

-- Per frame, from the button's own update.
local function sync(btn, dt)
  local gg = M._gg
  local why = M.level_problem(gg)
  if not why and not sync_slots(gg) then why = select(2, M.counts()) end
  if why then
    hide_all()
    note(why)
    return
  end
  note(nil)
  btn.hidden = false
  btn.pos = vec(M.bag_x(gg), M.BAG_Y)
  local nb = gg.bag_button
  if type(nb) == "table" and nb ~= btn then nb.hidden = true end
  local store = gg.game.store
  if (store and store.paused) or gg.manual_gui_hide then
    M.close()
    M.cancel()
  end
  if M._aim and gg.mode ~= aim_mode(M._aim) then
    M._aim = nil                      -- the game took the mode (a power, a tower)
    sync_catcher()
  end
  sync_button()
  sync_tray(gg, dt)
end

local function local_pid()
  local ls = package.loaded["mod.net.lockstep"]
  local pid = type(ls) == "table" and ls.local_player_id or nil
  if type(pid) == "number" and pid == math.floor(pid) and pid >= 1 and pid <= MAX_PID then
    return pid
  end
  return nil
end

-- "atomic_bomb:2,dynamite:1" (own counts above 0, sorted by key) or "none".
function M.counts_text(counts)
  local parts = {}
  for id, it in ipairs(M.ITEMS) do
    local q = type(counts) == "table" and counts[id] or 0
    if type(q) == "number" and q > 0 then parts[#parts + 1] = it.key .. ":" .. q end
  end
  table.sort(parts)
  return #parts > 0 and table.concat(parts, ",") or "none"
end

local function build(gg)
  local hud = gg.hud_bottom
  M._pages = {}
  for i, page in ipairs(M.PAGES) do
    if page_ok(page) then M._pages[#M._pages + 1] = i end
  end
  M._page = 1
  local KImageView = rawget(_G, "KImageView")
  local btn = KImageView:new(M.BAG_FRAMES.default)
  btn.id = "mp_bag_button"
  btn.anchor = vec(0, btn.size.y)
  btn.pos = vec(M.bag_x(gg), M.BAG_Y)
  blocking(btn)
  local icon = KImageView:new(M.BAG_FRAMES.icon)
  passthrough(icon)
  btn:add_child(icon)
  local class_update = btn.update
  btn.update = function(self, dt)
    local ok, err = pcall(sync, self, dt)
    if not ok then log.error("[BAG_UI] sync failed: %s", tostring(err)) end
    if class_update then class_update(self, dt) end
  end
  btn.on_click = function() M.toggle() end
  btn.on_enter = function()
    M._hover = true
    sync_button()
    pcall(show_tip, gg)
  end
  btn.on_exit = function()
    M._hover = false
    sync_button()
    if M._tip then M._tip.hidden = true end
  end
  M._btn, M._hud, M._icon = btn, hud, icon
  hud.powers:add_child(btn)
  M._tray = build_tray(hud)
  if not M._tray then error("GG9View " .. M.TRAY_BG .. " not created") end
  M._tip = build_tip(hud)
  M._catcher = build_catcher(gg)
  add_pointers(gg)
  sync(btn, 0)
  log.info("[BAG_UI] bag at x %d, %d page(s), tray %dx%d", math.floor(btn.pos.x), #M._pages,
    math.floor(M._tray.size.x), M.TRAY_H)
  log.info("[BAG_UI] counts P%d %s", local_pid() or 0, M.counts_text(M.counts()))
end

local function forget()
  if M._btn and M._btn.parent then M._btn.hidden = true end
  M._btn, M._hud, M._icon, M._tip, M._tray, M._catcher = nil, nil, nil, nil, nil, nil
  M._cap, M._arrow, M._slots = nil, nil, {}
  M._open, M._t, M._aim, M._hover = false, 0, nil, false
  M._pending, M._counts = {}, {}
end

-- ---------------------------------------------------------------- notices

local function player_color(pid)
  local bar = package.loaded["mod.ui.top_gold_bar"]
  if type(bar) == "table" and type(bar.player_color) == "function" then
    local ok, c = pcall(bar.player_color, pid)
    if ok and type(c) == "table" then return c end
  end
  local c = DEFAULT_COLORS[((pid - 1) % #DEFAULT_COLORS) + 1]
  return { c[1], c[2], c[3], c[4] }
end

local function ping_rows()
  local pd = package.loaded["mod.ui.ping_display"]
  local n = 0
  if type(pd) == "table" and type(pd._rows) == "table" and pd._box and not pd._box.hidden then
    for _, r in ipairs(pd._rows) do
      if type(r) == "table" and r.pill and not r.pill.hidden then n = n + 1 end
    end
  end
  return n
end

-- Top of the notice column in hud_counters units (below the ping pills).
function M.notice_y0()
  return NOTE_Y0 + ping_rows() * PING_STEP
end

local function drop_note(i)
  local n = table.remove(M._notes, i)
  if n and n.view then
    n.view.hidden = true
    local p = n.view.parent
    if p and type(p.remove_child) == "function" then pcall(p.remove_child, p, n.view) end
  end
end

local function layout_notes()
  local y0 = M.notice_y0()
  for i, n in ipairs(M._notes) do n.view.pos = vec(NOTE_X, y0 + (i - 1) * NOTE_STEP) end
end

local function clean_name(name)
  if type(name) ~= "string" then return nil end
  local s = name:gsub("[%c]", " "):gsub("^%s+", ""):gsub("%s+$", "")
  if s == "" then return nil end
  if #s > NAME_MAX then s = s:sub(1, NAME_MAX) end
  return s
end

-- One notice row: the player's P badge, the item icon and text.
local function build_note(hud, pid, id, text_s)
  local on = item_frames(id)
  if not (has_frame(NOTE_PILL) and has_frame(on)) then return nil end
  local KView, KImageView = rawget(_G, "KView"), rawget(_G, "KImageView")
  local row = KView:new(vec(NOTE_W, NOTE_H))
  row.id = "mp_bag_notice"
  passthrough(row)
  local pill = KImageView:new(NOTE_PILL)
  pill.scale = vec(NOTE_W / pill.size.x, NOTE_H / pill.size.y)
  passthrough(pill)
  row:add_child(pill)
  local badge = shader_label(NOTE_BADGE_W, NOTE_H, NOTE_FONT, NOTE_SIZE, player_color(pid),
    { { thickness = 1, outline_color = { 0, 0, 0, 1 } } })
  badge.shaders = { "p_outline" }
  badge.pos = vec(NOTE_PAD, 0)
  badge.text = "P" .. pid
  passthrough(badge)
  row:add_child(badge)
  local icon = KImageView:new(on)
  local k = NOTE_H / icon.size.y
  icon.scale = vec(k, k)
  icon.pos = vec(NOTE_PAD + NOTE_BADGE_W, 0)
  passthrough(icon)
  row:add_child(icon)
  local tx = NOTE_PAD + NOTE_BADGE_W + icon.size.x * k + 4
  local text = shader_label(NOTE_W - tx - NOTE_PAD, NOTE_H, NOTE_FONT, NOTE_SIZE, NOTE_TEXT,
    { { thickness = 1, outline_color = { 0, 0, 0, 1 } } })
  text.shaders = { "p_outline" }
  text.pos = vec(tx, 0)
  text.text = text_s
  passthrough(text)
  row:add_child(text)
  hud:add_child(row)
  return row
end

-- Adds a notice row to gg's hud_counters column (oldest dropped past
-- NOTICE_MAX). True when shown.
local function push_note(gg, pid, id, text_s)
  if not gg or type(gg.game) ~= "table" or classic() then return false end
  local hud = gg.hud_counters
  if type(hud) ~= "table" or type(hud.add_child) ~= "function" then return false end
  if M._notes_hud ~= hud then M._notes, M._notes_hud = {}, hud end
  local row = build_note(hud, pid, id, text_s)
  if not row then return false end
  M._notes[#M._notes + 1] = { view = row, age = 0 }
  while #M._notes > M.NOTICE_MAX do drop_note(1) end
  layout_notes()
  return true
end

-- Shows "[P2] used Fat Boy" with the item's icon under the wave box for
-- NOTICE_S on this screen (both screens call it). Stacks, oldest dropped
-- past NOTICE_MAX. True when shown. Never throws.
function M.notify_partner_use(pid, item_id, name)
  local ok, res = pcall(function()
    local gg = M._gg or game_gui()
    if type(pid) ~= "number" or pid ~= math.floor(pid) or pid < 1 or pid > MAX_PID then
      return false
    end
    if type(item_id) == "string" then
      for i, it in ipairs(M.ITEMS) do
        if it.key == item_id then item_id = i break end
      end
    end
    if type(item_id) ~= "number" or not M.ITEMS[item_id] then return false end
    local item_s = M.item_name(item_id)
    local who = clean_name(name)
    -- A name that is the item itself would read "Fat Boy used Fat Boy".
    if who then
      local lw = who:lower()
      local it = M.ITEMS[item_id]
      if lw == item_s:lower() or lw == tostring(it.name):lower()
        or lw == tostring(it.key):lower() then
        who = nil
      end
    end
    local text_s = (who and (who .. " ") or "") .. "used " .. item_s
    if not push_note(gg, pid, item_id, text_s) then return false end
    log.info("[BAG_UI] notice P%d item=%d", pid, item_id)   -- no player name in logs
    return true
  end)
  if not ok then log.error("[BAG_UI] notice failed: %s", tostring(res)) end
  return ok and res == true
end

-- An item index (1..#ITEMS) from an index or an item key, or nil.
local function item_index(id)
  if type(id) == "number" then return M.ITEMS[id] and id or nil end
  if type(id) ~= "string" then return nil end
  for i, it in ipairs(M.ITEMS) do
    if it.key == id then return i end
  end
  return nil
end

-- The host refused this player's use of item id (index or key; shop_item
-- calls it with the reason code, M.WHY there). The slot is live again at
-- once (nothing was spent), the game's button click sounds and, with a
-- known seat, "[P1] <icon> Not ready yet" shows in the notice column.
-- True when the refusal was taken. Never throws.
function M.notify_refused(id, why)
  local ok, res = pcall(function()
    local idx = item_index(id)
    if not idx then return false end
    M._pending[idx] = nil
    local code = type(why) == "string" and why:match("^[%w_]+$") and why:sub(1, 16) or "?"
    local S = package.loaded["sound_db"]
    if type(S) == "table" and type(S.queue) == "function" then
      pcall(S.queue, S, M.REFUSED_SOUND)
    end
    local pid = local_pid()
    local gg = M._gg or game_gui()
    local shown = pid ~= nil
      and push_note(gg, pid, idx, M.REFUSED_TEXT[code] or M.REFUSED_DEFAULT)
    log.info("[BAG_UI] use refused item=%d why=%s shown=%s", idx, code, tostring(shown))
    return true
  end)
  if not ok then log.error("[BAG_UI] refusal failed: %s", tostring(res)) end
  return ok and res == true
end

local function tick_notes(gg, dt)
  if #M._notes == 0 then return end
  if not gg or gg.hud_counters ~= M._notes_hud then
    M._notes = {}
    return
  end
  local changed = false
  for i = #M._notes, 1, -1 do
    local n = M._notes[i]
    n.age = n.age + num(dt, 0)
    if n.age >= M.NOTICE_S then
      drop_note(i)
      changed = true
    else
      local left = M.NOTICE_S - n.age
      n.view.alpha = left < M.NOTICE_FADE and left / M.NOTICE_FADE or 1
    end
  end
  if changed then layout_notes() end
end

-- ------------------------------------------------------------------- gems

-- hump's out-elastic (amplitude 1, period 0.3), the native gnome's tween.
local function out_elastic(s)
  if s >= 1 then return 1 end
  local p = 0.3
  local t = 1 - s
  local v = -math.sin(2 * math.pi / p * (t - 1) - math.asin(1)) * 2 ^ (10 * (t - 1))
  return 1 - v
end

function M.gems_text(pay)
  local F = package.loaded["klove.font_db"]
  local plus = false
  if type(F) == "table" and type(F.f) == "function" then
    local ok, font = pcall(F.f, F, M.GEMS_FONT, M.GEMS_SIZE)
    if ok and font ~= nil then
      local okh, has = pcall(function() return font:hasGlyphs("+") end)
      plus = okh and has == true
    end
  end
  return (plus and "+" or "") .. tostring(pay)
end

local function hide_native(view, id, mine)
  for _, c in ipairs(view.children or {}) do
    if c.id == id and c ~= mine then c.hidden = true end
  end
end

local function build_gnome(gg, view, spec)
  if not has_frame(M.GNOME) then return nil end
  local gnome = rawget(_G, "KImageView"):new(M.GNOME)
  gnome.id = "mp_gems_gnome"
  local store = gg.game and gg.game.store
  local x0 = spec.x
  if spec == M.GEMS_VICTORY and store and store.level_mode == 2 then x0 = spec.x_heroic end
  gnome.pos = vec(x0, spec.y)
  gnome.x0 = x0
  gnome.x1 = spec.to_x or (x0 + spec.dx)
  gnome.hidden = true
  passthrough(gnome)
  local L = spec.label
  local lbl = shader_label(L.w, L.h, M.GEMS_FONT, M.GEMS_SIZE, GEMS_COLOR,
    { GEMS_OUTLINE, GEMS_GLOW })
  lbl.text_align, lbl.vertical_align = "center", "middle-caps"
  lbl.pos = vec(L.x, L.y)
  lbl.r = GEMS_TILT
  lbl.text = M.gems_text(M._gems.pay)
  passthrough(lbl)
  gnome:add_child(lbl)
  if M._gems.first and has_frame(M.FIRST_PLATE) then
    local px, py = L.x + (L.w - FIRST_W) / 2, L.y + L.h + FIRST_GAP
    local plate = rawget(_G, "KImageView"):new(M.FIRST_PLATE)
    plate.id = "mp_gems_first_plate"
    plate.scale = vec(FIRST_W / plate.size.x, FIRST_H / plate.size.y)
    plate.pos = vec(px, py)
    passthrough(plate)
    gnome:add_child(plate)
    local fc = shader_label(FIRST_W - 2 * FIRST_PAD, FIRST_H, FIRST_FONT, FIRST_SIZE,
      FIRST_COLOR, { FIRST_OUTLINE })
    fc.shaders = { "p_outline" }
    fc.id = "mp_gems_first"
    fc.text_align = "center"
    fc.pos = vec(px + FIRST_PAD, py)
    fc.text = M.FIRST_TEXT
    passthrough(fc)
    gnome:add_child(fc)
    gnome.first_label, gnome.first_plate = fc, plate
  end
  view:add_child(gnome)
  gnome.label = lbl
  return gnome
end

-- Shows this player's own gems for the level ("+N") on the victory or
-- defeat screen with the gnome, as soon as one of them is up. True when
-- taken. Never throws.
function M.show_level_gems(pay, first_clear)
  local ok, res = pcall(function()
    if type(pay) ~= "number" or pay ~= pay or pay < 0 or pay == math.huge then return false end
    if classic() then
      log.info("[BAG_UI] gems: not shown (Classic Co-op)")
      return false
    end
    M.reset_gems("new gems")
    local gg = game_gui()
    M._gems = { pay = math.floor(pay), first = first_clear == true, t = 0,
      game = gg and type(gg.game) == "table" and gg.game or nil }
    log.info("[BAG_UI] gems +%d%s queued", M._gems.pay, M._gems.first and " (first clear)" or "")
    return true
  end)
  if not ok then log.error("[BAG_UI] gems failed: %s", tostring(res)) end
  return ok and res == true
end

-- w22b-03 (w22a-05 TASK-715 #2): drops the gems gnome (handle and timer)
-- and takes its view off the end screen, so a gnome of an ended level can
-- never be found (shop_ops settled_gnome) in the next one. Never throws.
function M.reset_gems(why)
  local g = M._gems
  M._gems = nil
  if type(g) ~= "table" then return end
  local gnome = g.gnome
  if type(gnome) == "table" then
    gnome.hidden = true
    local p = gnome.parent
    if type(p) == "table" and type(p.remove_child) == "function" then
      pcall(p.remove_child, p, gnome)
    end
  end
  log.debug("[BAG_UI] gems gnome cleared: %s", tostring(why))
end

local function tick_gems(gg, dt)
  local g = M._gems
  if not g then return end
  if not gg or type(gg.game) ~= "table" then
    M.reset_gems("no level")
    return
  end
  -- Queued in another level (game_gui:init sets game per level, :394), or
  -- its end screen is no longer this HUD's.
  if (g.game ~= nil and g.game ~= gg.game)
      or (g.view and g.view ~= gg.victoryview and g.view ~= gg.defeatview) then
    M.reset_gems("level changed")
    return
  end
  if not g.view then
    local spec, view
    local vv, dv = gg.victoryview, gg.defeatview
    if type(vv) == "table" and not vv.hidden then
      spec, view = M.GEMS_VICTORY, vv
    elseif type(dv) == "table" and not dv.hidden then
      spec, view = M.GEMS_DEFEAT, dv
    end
    if not view then return end
    g.gnome = build_gnome(gg, view, spec)
    if not g.gnome then
      log.info("[BAG_UI] gems: frame %s missing, not shown", M.GNOME)
      M._gems = nil
      return
    end
    g.view, g.spec = view, spec
  end
  hide_native(g.view, g.spec.native, g.gnome)
  g.t = g.t + num(dt, 0)
  local s = (g.t - g.spec.delay) / GEMS_SLIDE_S
  if s < 0 then return end
  if g.gnome.hidden then
    g.gnome.hidden = false
    local S = package.loaded["sound_db"]
    if type(S) == "table" and type(S.queue) == "function" then pcall(S.queue, S, M.GEMS_SOUND) end
    log.info("[BAG_UI] gems +%d shown first_clear=%s", g.pay, tostring(g.first == true))
  end
  local e = out_elastic(math.min(1, s))
  g.gnome.pos = vec(g.gnome.x0 + (g.gnome.x1 - g.gnome.x0) * e, g.gnome.pos.y)
end

-- ------------------------------------------------------------------ hooks

-- Per frame (game_gui:update): builds the bag once per HUD, ages notices,
-- runs the gems gnome.
function M.tick(dt)
  local gg = M._gg
  if not gg then return end
  tick_notes(gg, dt)
  tick_gems(gg, dt)
  local hud = gg.hud_bottom
  if M._btn and (M._hud ~= hud or M._btn.parent == nil) then forget() end
  if M._btn then return end
  local why = M.level_problem(gg)
  if why then return note(why) end
  local counts, cwhy = M.counts()
  if not counts then return note(cwhy) end
  why = frames_problem()
  if why then return note(why) end
  local ok, err = pcall(build, gg)
  if not ok then
    note("build failed: " .. tostring(err))
    forget()
  end
end

-- Keys: Q (bag; cancels aiming), Esc, Tab (page, tray open), F1-F6 (slot
-- on the shown page). True when the key was taken.
function M.on_key(gg, key, isrepeat)
  if isrepeat or gg ~= M._gg or not M.is_shown() or gg.keys_disabled then return false end
  if key == M.BAG_KEY then
    M.toggle()
    return true
  end
  if key == "escape" then
    return M.cancel() or M.close()
  end
  if key == M.PAGE_KEY and M._open then return M.toggle_page() end
  local slot = M.SLOT_KEYS[key]
  if slot then
    M.pick(shown_ids()[slot])
    return true                       -- never to the game's own bag
  end
  return false
end

local function after_deselect()
  M.close()
  M.cancel()
end

-- Hooks game_gui once per table: update, keypressed, deselect_all (right
-- click, Esc, a power picked, hide) and select_entity (a tower or unit
-- picked closes the bag, game_gui.lua:1336). Originals stay on the module.
function M.attach()
  local gg = game_gui()
  if not gg then return false end
  if classic() then   -- Classic Co-op: no bag, no hooks, no attached line
    log.debug("[BAG_UI] attach skipped: Classic Co-op")
    return false
  end
  if M._gg ~= gg then M.reset_gems("attach") end
  M._gg = gg
  if gg._mp_bag_update then return true end
  if type(gg.update) ~= "function" or type(gg.keypressed) ~= "function"
      or type(gg.deselect_all) ~= "function" then
    note("game_gui without update/keypressed/deselect_all")
    return false
  end
  gg._mp_bag_update = gg.update
  gg.update = function(self, dt)
    local ok, err = pcall(M.tick, dt)
    if not ok then log.error("[BAG_UI] tick failed: %s", tostring(err)) end
    return gg._mp_bag_update(self, dt)
  end
  gg._mp_bag_keypressed = gg.keypressed
  gg.keypressed = function(self, key, isrepeat)
    local ok, took = pcall(M.on_key, self, key, isrepeat)
    if ok and took then return end
    if not ok then log.error("[BAG_UI] key failed: %s", tostring(took)) end
    return gg._mp_bag_keypressed(self, key, isrepeat)
  end
  gg._mp_bag_deselect_all = gg.deselect_all
  gg.deselect_all = function(self, ...)
    local r = gg._mp_bag_deselect_all(self, ...)
    pcall(after_deselect)
    return r
  end
  -- The level's end (game_gui:destroy, :811-819) drops its gems gnome.
  if type(gg.destroy) == "function" then
    gg._mp_bag_destroy = gg.destroy
    gg.destroy = function(self, ...)
      pcall(M.reset_gems, "level exit")
      return gg._mp_bag_destroy(self, ...)
    end
  end
  if type(gg.select_entity) == "function" then
    gg._mp_bag_select_entity = gg.select_entity
    gg.select_entity = function(self, ...)
      local r = gg._mp_bag_select_entity(self, ...)
      pcall(after_deselect)
      return r
    end
  end
  log.info("[BAG_UI] attached")
  return true
end

-- Rects in hud_bottom units (overlap checks): bag, tray (when shown), caption.
function M.rects()
  local gg, btn = M._gg, M._btn
  if not (gg and btn) then return nil end
  local hud = gg.hud_bottom
  local out = { bag = rect(btn, hud) }
  if M._tray and not M._tray.hidden then
    out.tray = rect(M._tray, hud)
    if M._cap then out.caption = rect(M._cap, hud) end
  end
  return out
end

return M
