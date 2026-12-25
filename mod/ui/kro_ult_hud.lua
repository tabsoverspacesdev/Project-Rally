-- ui/kro_ult_hud.lua: Origins' hero spell (power 3) button in a KR1 or
-- Frontiers level, for a player whose fielded hero is an Origins hero
-- (TASK-704, owner 2026-12-22 02:30: "dedicated Hero Spell (Ult) HUD button").
--
-- Origins builds Power3Button only `if IS_KR3` (all-desktop/game_gui.lua
-- :3388-3395); KR1 and Frontiers have two power slots. This module adds a
-- third one to the same `powers` view, built from the game's own PowerButton
-- class (:2047-2171) with Origins' look: the hero's
-- kro__power_button_icons_<ultimate_icon> under the kro__power_button_mask
-- animation (Power3Button:initialize, :2419-2468), the power_nbrs_0003 badge
-- (:3408-3416), and the cooldown shade that drains from the top (:2058-2117).
--
-- Slot: power_2.pos.x + (power_2.pos.x - power_1.pos.x), the next step of the
-- game's own row (KR1/Frontiers 59, 125 -> 191; Origins steps 29, 92, 155).
-- Row order is Origins' own: Power 1, Power 2, power 3, Bag (:3403 puts the
-- bag after power_3). A native bag already in this slot moves one step on;
-- the mod's bag (ui/shop_bag_hud.lua) places itself after this button.
--
-- Shown only in a KR1 or Frontiers level (never IS_KR3, never with a native
-- game_gui.power_3) while kro_ult_abroad says the local player's hero has an
-- Origins ultimate, and only when every frame it needs is loaded; otherwise
-- nothing, with one log line per reason.
--
-- States: ready (mask "ready" glow 1-28), hover ("highlighted" 45, tooltip),
-- aiming ("selected" 29 + the game's orange target pointer), cooldown (shade
-- + whole seconds left), hero dead ("locked" 30, dimmed), pending (cast sent,
-- host not answered yet: kept on cooldown). Inputs: left click, key pow_3
-- (default "3", Origins' key, game_gui.lua:414), right click or Esc cancel
-- aiming (game_gui:deselect_all, :855 and :971).
--
-- Source contract (kro_ult_abroad, not built yet; nil-safe until it is):
--   get_local_ult_state() -> nil or {
--     active = true, icon = "kro__power_button_icons_00NN",
--     cooldown = seconds (> 0), remaining = seconds left (0 = ready),
--     target = "point" | "instant", needs_hero = bool (default true),
--     hero_alive = bool (default true), name = string, desc = string,
--     locked = bool (spec H3: before wave 1, or the level locks power 3),
--     pending = bool or nil (a sent cast; false = refused, button back now),
--     pointer_icon = frame name or nil, pointer_style = "point" | "area" }
--   request_cast(wx, wy) -> true when sent (instant casts pass no point)
--   can_cast_at(wx, wy) -> bool (optional point check)
--
-- No drawing of its own: game views only, drawn and updated by game_gui's
-- window, taken away by game_gui:destroy() with the level.
local M = {}

local log = require("mod.logger").get("KRO_ULT_UI")

M.SOURCES = { "mod.coop.kro_ult_abroad", "mod.content.kro_ult_abroad",
  "mod.hooks.kro_ult_abroad", "mod.net.kro_ult_abroad" }
M.AIM_MODE = "MP_KRO_ULT"              -- game_gui.mode while aiming
M.MASK_PREFIX = "kro__power_button_mask"
M.MASK_LAST = 45                       -- Power3Button's mask frames 1-45
M.BADGE = "power_nbrs_0003"            -- game_gui.lua:3410
M.TIP_BG = "tooltip_bg_standard"       -- the tower tooltip box (gui_common)
M.POINTERS = { point = "pointer_point_orange", area = "pointer_area_orange" }
M.POINTER_LAST = 10                    -- game_gui.lua:4516-4523
M.DEFAULT_KEY = "3"
M.PENDING_S = 1.5                      -- game seconds a sent cast waits

-- Tooltip (GUI units): TowerMenuTooltip's fonts and colours (game_gui.lua
-- :7061); white-on-dark contrast 13.8:1 (uikit contrast).
local TIP_W, TIP_H, TIP_PAD, TIP_GAP, TIP_MARGIN = 210, 62, 8, 6, 4
local TITLE_FONT, TITLE_SIZE, TITLE_COLOR = "h", 13, { 205, 245, 55, 255 }
local BODY_FONT, BODY_SIZE, BODY_COLOR = "body", 12, { 240, 230, 185, 255 }
-- Seconds left on the cooldown shade: the HUD counter font, dark outline.
local SECS_FONT, SECS_SIZE = "hud", 14
local SECS_COLOR = { 255, 255, 255, 255 }
local SECS_OUTLINE = { thickness = 1, outline_color = { 0, 0, 0, 1 } }

M._source = nil       -- set_source() override (tests, or the abroad module)
M._why = nil          -- last reason it is not shown
M._gg = nil           -- the game_gui module the hooks sit on
M._hud = nil          -- hud_bottom the button was built on
M._btn = nil          -- the button (PowerButton instance)
M._badge, M._secs, M._tip, M._catcher = nil, nil, nil, nil
M._icon = nil         -- icon the button was built with
M._pending_until = nil

local function note(why)
  if why == M._why then return end
  M._why = why
  if why then log.info("[KRO_ULT_UI] hidden: %s", why) end
end

local function game_gui()
  local gg = package.loaded["game_gui"] or package.loaded["all-desktop.game_gui"]
  return type(gg) == "table" and gg or nil
end

local function atlas()
  local I = package.loaded["klove.image_db"]
  return type(I) == "table" and type(I.db_atlas) == "table" and I.db_atlas or nil
end

local function has_frame(name)
  local db = atlas()
  return type(name) == "string" and db ~= nil and type(db[name]) == "table"
end

local function vec(x, y)
  local V = package.loaded["klua.vector"]
  return V.v(x, y)
end

-- The abroad module, from package.loaded only (a failed require per frame
-- would search the files every frame).
local function source()
  if type(M._source) == "table" then return M._source end
  for _, name in ipairs(M.SOURCES) do
    local m = package.loaded[name]
    if type(m) == "table" then return m end
  end
  return nil
end

function M.set_source(mod)
  M._source = type(mod) == "table" and mod or nil
end

local function num(v, default)
  return (type(v) == "number" and v == v) and v or default
end

-- The local player's ultimate, checked and with defaults, or nil, why.
function M.state()
  local src = source()
  if not src or type(src.get_local_ult_state) ~= "function" then
    return nil, "no kro_ult_abroad module"
  end
  local ok, st = pcall(src.get_local_ult_state)
  if not ok then return nil, "state failed: " .. tostring(st) end
  if type(st) ~= "table" or st.active ~= true then return nil, "no Origins hero" end
  -- W23B: a Hero Spell at rank 0 is no button on any side. The host refuses
  -- its cast (kro_ult_abroad.host_check "no ultimate"); the source passes a
  -- client copy any rank, but the copy has the host's ranks from its spawn
  -- (host_authority [HERO_LEVELS]), so host and client now agree.
  if type(st.level) == "number" and st.level < 1 then
    return nil, "Hero Spell not learned (rank 0)"
  end
  local cd = num(st.cooldown, 0)
  if type(st.icon) ~= "string" or cd <= 0 then return nil, "state without icon or cooldown" end
  local pend = nil                      -- not `x and x or nil`: false must stay false
  if type(st.pending) == "boolean" then pend = st.pending end
  return {
    icon = st.icon, cooldown = cd,
    remaining = math.max(0, math.min(cd, num(st.remaining, 0))),
    target = st.target == "instant" and "instant" or "point",
    needs_hero = st.needs_hero ~= false, hero_alive = st.hero_alive ~= false,
    locked = st.locked == true,
    pending = pend,
    name = type(st.name) == "string" and st.name or nil,
    desc = type(st.desc) == "string" and st.desc or nil,
    pointer_icon = type(st.pointer_icon) == "string" and st.pointer_icon or nil,
    pointer_style = st.pointer_style == "area" and "area" or "point",
  }
end

-- nil when this level may show the button, else why not.
local function level_problem(gg)
  if not gg or type(gg.game) ~= "table" then return "not in a level" end
  if rawget(_G, "IS_KR3") or rawget(_G, "KR_GAME") == "kr3" then
    return "Origins level (native power 3)"
  end
  if gg.power_3 then return "native power 3 present" end
  local hud = gg.hud_bottom
  if type(hud) ~= "table" or type(hud.powers) ~= "table" then return "no power bar" end
  if type(gg.power_1) ~= "table" or type(gg.power_2) ~= "table" then return "no power buttons" end
  return nil
end

local function frames_problem(st)
  if not atlas() then return "no image db" end
  if not has_frame(st.icon) then return "frame " .. st.icon .. " missing" end
  for i = 1, M.MASK_LAST do
    local name = string.format("%s_%04i", M.MASK_PREFIX, i)
    if not has_frame(name) then return "frame " .. name .. " missing" end
  end
  for _, cls in ipairs({ "PowerButton", "KImageView", "KView" }) do
    if type(rawget(_G, cls)) ~= "table" then return "game class " .. cls .. " missing" end
  end
  return nil
end

-- The slot's x in the powers view: one step after power 2, before the bag.
function M.slot_x(gg)
  local p1, p2 = gg.power_1.pos.x, gg.power_2.pos.x
  return p2 + (p2 - p1)
end

-- A native bag button in the ult's slot or before it moves one step past it.
local function push_bag(gg, btn)
  local bag = gg.bag_button
  local step = gg.power_2.pos.x - gg.power_1.pos.x
  if type(bag) == "table" and bag.parent == gg.hud_bottom.powers and bag.pos
      and bag.pos.x < btn.pos.x + step then
    bag.pos.x = btn.pos.x + step
  end
end

-- Power3Button's animation set on the tagged mask (game_gui.lua:2425-2464).
local function kr3_animations(prefix)
  return {
    default = { from = 1, to = 1, prefix = prefix },
    highlighted = { from = 45, to = 45, prefix = prefix },
    cooldown = { from = 1, to = 1, prefix = prefix },
    locked = { from = 30, to = 30, prefix = prefix },
    unlocked = { from = 30, to = 44, prefix = prefix },
    selected = { from = 29, to = 29, prefix = prefix },
    ready = { from = 1, to = 28, prefix = prefix, post = { 1 } },
  }
end

local function passthrough(v)
  v.propagate_on_click, v.propagate_on_down, v.propagate_on_up = true, true, true
end

local function aiming(gg)
  return gg ~= nil and gg.mode == M.AIM_MODE
end

local function hide_tip()
  if M._tip then M._tip.hidden = true end
end

local function sync_catcher(gg)
  if M._catcher then M._catcher.hidden = not aiming(gg) end
end

-- Stops aiming the way game_gui:deselect_powers does (game_gui.lua:1376-1378).
function M.cancel(keep_hover)
  local gg, btn = M._gg, M._btn
  if not (gg and btn) or not aiming(gg) then return false end
  gg:set_mode()
  btn:set_mode(keep_hover and "highlighted" or "default")
  sync_catcher(gg)
  return true
end

local function store_ts(gg)
  local store = gg and gg.game and gg.game.store
  return store and num(store.ts, 0) or 0
end

-- A sent cast the host has not answered: the source's word when it gives
-- one (false = refused, the button comes back at once, spec H4), else
-- PENDING_S game seconds.
local function pending(gg, st)
  if st and st.pending == false then
    M._pending_until = nil
    return false
  end
  if st and st.pending == true then return true end
  return M._pending_until ~= nil and store_ts(gg) < M._pending_until
end

-- Locked: the level's lock, or a dead hero for an ult that needs one.
local function blocked(st)
  return st.locked or (st.needs_hero and not st.hero_alive)
end

-- Sends the cast. Point casts pass the world point and the click's view
-- point (for the game's confirm or invalid cross). True when sent.
local function cast(gg, btn, st, wx, wy, x, y)
  local src = source()
  if not src or type(src.request_cast) ~= "function" then
    log.error("[KRO_ULT_UI] cast: no request_cast")
    return false
  end
  if wx and type(src.can_cast_at) == "function" then
    local ok, can = pcall(src.can_cast_at, wx, wy)
    if not (ok and can) then
      if x then pcall(gg.show_invalid_point_cross, gg, x, y) end
      return false
    end
  end
  local ok, sent = pcall(src.request_cast, wx, wy)
  if not (ok and sent) then
    if not ok then log.error("[KRO_ULT_UI] request_cast failed: %s", tostring(sent)) end
    if x then pcall(gg.show_invalid_point_cross, gg, x, y) end
    return false
  end
  btn.cooldown_time = st.cooldown
  if aiming(gg) then gg:set_mode() end
  btn:set_mode("cooldown")
  sync_catcher(gg)
  hide_tip()
  M._pending_until = store_ts(gg) + M.PENDING_S
  if x then pcall(gg.show_point_confirm, gg, x, y) end
  log.info("[KRO_ULT_UI] cast sent (%s)%s", st.target,
    wx and string.format(" at %d,%d", math.floor(wx), math.floor(wy)) or "")
  return true
end

-- A click or the key: instant ults cast now, point ults toggle aiming.
-- True when it did something.
function M.activate(keep_hover)
  local gg, btn = M._gg, M._btn
  if not (gg and btn) or btn.hidden or btn:is_disabled() then return false end
  local st = M.state()
  if not st or st.remaining > 0 or blocked(st) or pending(gg, st) then return false end
  if st.target == "instant" then
    return cast(gg, btn, st)
  end
  btn:toggle_selection(keep_hover)
  sync_catcher(gg)
  hide_tip()
  return true
end

-- Left click on the battlefield while aiming (the catcher sits right above
-- game_gui.pickview, under every HUD layer). x, y are window units, as
-- PickView:on_down gets them (game_gui.lua:6403-6404).
local function catcher_down(gg, button, x, y)
  if not aiming(gg) or not M._btn then return true end   -- not ours: pass on
  if button ~= 1 then return true end
  local st = M.state()
  if not st or st.target ~= "point" then
    M.cancel()
    return false
  end
  local wx, wy = gg:u2g(vec(x, y))
  cast(gg, M._btn, st, wx, wy, x, y)
  return false
end

-- The game's orange target pointer with the hero's pointer icon on it
-- (MousePointer p3b, game_gui.lua:4532-4553), under AIM_MODE.
local function add_pointer(gg, st)
  local mp = gg.mouse_pointer
  if type(mp) ~= "table" or type(mp.pointers) ~= "table" then return end
  local prefix = M.POINTERS[st.pointer_style]
  for i = 1, M.POINTER_LAST do
    if not has_frame(string.format("%s_%04i", prefix, i)) then return end
  end
  local KImageView = rawget(_G, "KImageView")
  local ring = KImageView:new(prefix .. "_0001")
  ring.anchor = vec(ring.size.x / 2, ring.size.y / 2)
  ring.animation = { from = 1, to = M.POINTER_LAST, prefix = prefix }
  ring.loop = true
  if st.pointer_icon and has_frame(st.pointer_icon) then
    local icon = KImageView:new(st.pointer_icon)
    icon.anchor = vec(icon.size.x / 2, icon.size.y)
    icon.pos = vec(ring.size.x / 2, ring.size.y / 2)
    ring:add_child(icon)
  end
  mp.pointers[M.AIM_MODE] = { default = ring }
end

local function make_label(w, h, font, size, color)
  local lbl = rawget(_G, "GGLabel"):new(vec(w, h))
  lbl.font_name, lbl.font_size = font, size
  lbl.colors.text = { unpack(color) }
  lbl.text_align = "left"
  lbl.vertical_align = "top"
  passthrough(lbl)
  return lbl
end

-- Hover tooltip: spell name and rank text on the tower tooltip box, above
-- the button, inside the screen. Only with a name from the source.
local function show_tip(gg, btn)
  local st = M.state()
  if not (st and st.name) or aiming(gg) then return end
  local hud = gg.hud_bottom
  if not M._tip or M._tip.parent ~= hud then
    if not has_frame(M.TIP_BG) or type(rawget(_G, "GGLabel")) ~= "table" then return end
    local tip = rawget(_G, "KView"):new(vec(TIP_W, TIP_H))
    local bg = rawget(_G, "KImageView"):new(M.TIP_BG)
    bg.scale = vec(TIP_W / bg.size.x, TIP_H / bg.size.y)
    passthrough(bg)
    tip:add_child(bg)
    tip.title = make_label(TIP_W - 2 * TIP_PAD, 16, TITLE_FONT, TITLE_SIZE, TITLE_COLOR)
    tip.title.pos = vec(TIP_PAD, TIP_PAD)
    tip:add_child(tip.title)
    tip.body = make_label(TIP_W - 2 * TIP_PAD, TIP_H - 2 * TIP_PAD - 18, BODY_FONT,
      BODY_SIZE, BODY_COLOR)
    tip.body.pos = vec(TIP_PAD, TIP_PAD + 18)
    tip:add_child(tip.body)
    passthrough(tip)
    hud:add_child(tip)
    M._tip = tip
  end
  local tip = M._tip
  tip.title.text = st.name
  tip.body.text = st.desc or ""
  local cx, top = btn:view_to_view(btn.size.x / 2, 0, hud)
  local sw = num(gg.sw, TIP_W + 2 * TIP_MARGIN)
  tip.pos = vec(math.max(TIP_MARGIN, math.min(sw - TIP_W - TIP_MARGIN, cx - TIP_W / 2)),
    top - TIP_GAP - TIP_H)
  tip.hidden = false
end

local function sync_secs(btn, st)
  local lbl = M._secs
  if not lbl then return end
  local show = btn.mode == "cooldown" and st ~= nil and st.remaining > 0
  lbl.hidden = not show
  if show then
    local text = tostring(math.ceil(st.remaining))
    if lbl.text ~= text then lbl.text = text end
  end
end

-- Per frame, from the button's own update: the state picks the mode.
local function sync(btn)
  local gg = M._gg
  local st = M.state()
  if not st or st.icon ~= M._icon then
    btn.hidden = true
    if M._badge then M._badge.hidden = true end
    hide_tip()
    if aiming(gg) then M.cancel() end
    sync_secs(btn, nil)
    return
  end
  btn.hidden = false
  if M._badge then M._badge.hidden = false end
  local ts = store_ts(gg)
  if blocked(st) then
    if btn.mode ~= "locked" then
      if aiming(gg) then M.cancel() end
      btn:set_mode("locked")
      hide_tip()
    end
  elseif st.remaining > 0 then
    M._pending_until = nil
    if btn.mode ~= "cooldown" then
      if aiming(gg) then M.cancel() end
      btn:set_mode("cooldown")
      hide_tip()
    end
    btn.cooldown_time = st.cooldown
    btn.cooldown_view.start_ts = ts - (st.cooldown - st.remaining)
  elseif pending(gg, st) then
    if btn.mode ~= "cooldown" then btn:set_mode("cooldown") end
    btn.cooldown_view.start_ts = ts
  elseif btn.mode == "locked" or btn.mode == "cooldown" then
    M._pending_until = nil
    btn:set_mode("ready")
  end
  sync_catcher(gg)
  sync_secs(btn, st)
end

local function build_secs(btn)
  local GGShaderLabel = rawget(_G, "GGShaderLabel")
  if type(GGShaderLabel) ~= "table" then return nil end
  local lbl = GGShaderLabel:new(vec(btn.size.x, 24))
  lbl.font_name, lbl.font_size = SECS_FONT, SECS_SIZE
  lbl.text_align, lbl.vertical_align = "center", "middle"
  lbl.colors.text = { unpack(SECS_COLOR) }
  lbl.colors.background = { 0, 0, 0, 0 }
  lbl.shaders = { "p_outline" }
  lbl.shader_margin = 4
  lbl.shader_args = { SECS_OUTLINE }
  lbl.anchor = vec(btn.size.x / 2, 12)
  lbl.pos = vec(btn.size.x / 2, btn.size.y / 2)
  lbl.text = ""
  lbl.hidden = true
  passthrough(lbl)
  btn:add_child(lbl)
  return lbl
end

-- The click catcher: a see-through view the size of pickview, right above it.
local function build_catcher(gg)
  local pv = gg.pickview
  local parent = type(pv) == "table" and pv.parent or nil
  if not parent or type(parent.children) ~= "table" then return nil end
  local c = rawget(_G, "KView"):new(vec(pv.size.x, pv.size.y))
  c.pos = vec(pv.pos.x, pv.pos.y)
  c.anchor = vec(pv.anchor.x, pv.anchor.y)
  c.colors.background = { 0, 0, 0, 0 }
  c.id = "mp_kro_ult_catcher"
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

local function build(gg, st)
  local powers = gg.hud_bottom.powers
  local btn = rawget(_G, "PowerButton"):new(st.icon, M.MASK_PREFIX .. "_0001")
  btn.id = "mp_kro_ult_button"
  btn.animations = kr3_animations(M.MASK_PREFIX)
  btn.selected_gui_mode = M.AIM_MODE
  btn.cooldown_time = st.cooldown
  btn.pos = vec(M.slot_x(gg), gg.power_2.pos.y)
  powers:add_child(btn)
  push_bag(gg, btn)
  btn:set_mode("locked")
  local class_update, class_enter, class_exit = btn.update, btn.on_enter, btn.on_exit
  btn.update = function(self, dt)
    local ok, err = pcall(sync, self)
    if not ok then log.error("[KRO_ULT_UI] sync failed: %s", tostring(err)) end
    class_update(self, dt)
  end
  btn.on_click = function() M.activate(true) end
  btn.on_enter = function(self)
    class_enter(self)
    pcall(show_tip, gg, self)
  end
  btn.on_exit = function(self)
    class_exit(self)
    hide_tip()
  end
  M._btn, M._hud, M._icon = btn, gg.hud_bottom, st.icon
  M._secs = build_secs(btn)
  if has_frame(M.BADGE) then
    local badge = rawget(_G, "KImageView"):new(M.BADGE)
    badge.anchor = vec(badge.size.x / 2, badge.size.y)
    badge.pos = vec(btn.pos.x + btn.size.x / 2, powers.size.y)
    passthrough(badge)
    powers:add_child(badge)
    M._badge = badge
  end
  M._catcher = build_catcher(gg)
  add_pointer(gg, st)
  sync(btn)
  log.info("[KRO_ULT_UI] power 3 button at x %d (%s, %s)", math.floor(btn.pos.x),
    st.icon, st.target)
end

local function forget()
  M._btn, M._hud, M._icon, M._badge, M._secs, M._tip, M._catcher = nil, nil, nil, nil, nil,
    nil, nil
  M._pending_until = nil
end

-- Per frame (game_gui:update): builds the button once per HUD when shown.
function M.tick()
  local gg = M._gg
  if not gg then return end
  local hud = gg.hud_bottom
  if M._btn and (M._hud ~= hud or M._btn.parent == nil) then forget() end
  if M._btn then return end
  local why = level_problem(gg)
  if why then return note(why) end
  local st, swhy = M.state()
  if not st then return note(swhy) end
  why = frames_problem(st)
  if why then return note(why) end
  note(nil)
  local ok, err = pcall(build, gg, st)
  if not ok then
    note("build failed: " .. tostring(err))
    forget()
  end
end

-- Key pow_3 (default "3"). True when the key was taken.
function M.on_key(gg, key, isrepeat)
  if isrepeat or gg ~= M._gg or not M._btn or M._btn.hidden or gg.keys_disabled then
    return false
  end
  local ks = gg.key_shortcuts
  local want = type(ks) == "table" and ks.pow_3 or M.DEFAULT_KEY
  if key ~= want then return false end
  return M.activate(false)
end

-- Hooks game_gui once: update (build), keypressed (key 3) and
-- deselect_powers (right click, Esc, another power or tower picked).
-- Originals stay on the game module. Safe to call more than once.
function M.attach()
  local gg = game_gui()
  if not gg then return false end
  M._gg = gg
  if gg._mp_kro_ult_update then return true end
  if type(gg.update) ~= "function" or type(gg.keypressed) ~= "function"
      or type(gg.deselect_powers) ~= "function" then
    note("game_gui without update/keypressed/deselect_powers")
    return false
  end
  gg._mp_kro_ult_update = gg.update
  gg.update = function(self, dt)
    local ok, err = pcall(M.tick)
    if not ok then log.error("[KRO_ULT_UI] tick failed: %s", tostring(err)) end
    return gg._mp_kro_ult_update(self, dt)
  end
  gg._mp_kro_ult_keypressed = gg.keypressed
  gg.keypressed = function(self, key, isrepeat)
    local ok, took = pcall(M.on_key, self, key, isrepeat)
    if ok and took then return end
    if not ok then log.error("[KRO_ULT_UI] key failed: %s", tostring(took)) end
    return gg._mp_kro_ult_keypressed(self, key, isrepeat)
  end
  gg._mp_kro_ult_deselect_powers = gg.deselect_powers
  gg.deselect_powers = function(self, ...)
    local r = gg._mp_kro_ult_deselect_powers(self, ...)
    local btn = M._btn
    if btn and btn.mode == "selected" then
      pcall(function()
        if aiming(self) then self:set_mode() end
        btn:set_mode("default")
        sync_catcher(self)
      end)
    end
    return r
  end
  log.info("[KRO_ULT_UI] attached")
  return true
end

-- The button's and its neighbours' rects in hud_bottom units (overlap check).
function M.rects()
  local gg, btn = M._gg, M._btn
  if not (gg and btn) then return nil end
  local hud = gg.hud_bottom
  local function rect(v)
    local x1, y1 = v:view_to_view(0, 0, hud)
    local x2, y2 = v:view_to_view(v.size.x, v.size.y, hud)
    return { x = math.min(x1, x2), y = math.min(y1, y2), w = math.abs(x2 - x1),
      h = math.abs(y2 - y1) }
  end
  local out = { ult = rect(btn), power_1 = rect(gg.power_1), power_2 = rect(gg.power_2) }
  if M._badge then out.badge = rect(M._badge) end
  return out
end

return M
