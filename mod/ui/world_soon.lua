-- ui/world_soon.lua: world map labels. "COMING SOON" over the cloud corner,
-- each dark game's title while it is hovered, and a muted hint over an absent
-- game. Drawn in world_dark's top slot so the dark layer never covers them.
-- Font is the game's "h" alias (ObelixPro); if it can't be made, no label.
-- Called every frame from lobby.update; never throws.

local M = {}

local log = require("mod.logger").get("WORLD_SOON")

M.TEXT = "COMING SOON"
M.FONT = "h"                -- font_subst.lua: h -> ObelixPro
M.FONT_REAL = "ObelixPro"
M.SIZE = 84                 -- design px (world units at the map's 1:1)
M.BOX_W, M.BOX_H = 900, 130
-- world: the centre of world_map.COMING_SOON (1920 + 1014 / 2, 660 / 2)
M.CENTRE_X, M.CENTRE_Y = 2427, 330
M.MARGIN = 24               -- world units round the box for the on-screen share
M.SHOW_SHARE = 0.9
M.HIDE_SHARE = 0.7
M.IN = 0.35                 -- s, ease-out quad (fuse_edge HOVER_IN)
M.OUT = 0.5                 -- s (fuse_edge HOVER_OUT)
M.GRACE = 0.3               -- s after the reason goes, before the fade out
M.SCALE_FROM = 0.94
M.SHADER_MARGIN = 22        -- canvas room for the outline, glow and shadow
M.OUTLINE = 5               -- canvas px at a 1080-line window
M.OUTLINE_MIN_PX = 2

local function fc(r, g, b, a)
  return { r / 255, g / 255, b / 255, a / 255 }
end

-- Love 0.10.2 colours are 0-255; the game's shaders take 0-1 (fc).
M.FILL_TOP = { 250, 66, 44, 255 }
M.FILL_BOTTOM = { 204, 24, 14, 255 }
M.OUTLINE_COLOR = { 34, 4, 2, 255 }
M.GLOW_COLOR = { 0, 0, 0, 220 }
M.SHADERS = { "p_bands", "p_outline", "p_glow", "p_drop_shadow" }

-- The titles (each game's own name over its own map; not the mod's name).
M.TITLES = {
  kr1 = { "KINGDOM RUSH" },
  krf = { "KINGDOM RUSH", "FRONTIERS" },
  kro = { "KINGDOM RUSH", "ORIGINS" },
}
M.TITLE_SIZE, M.SUB_SIZE = 76, 62
M.TITLE_W, M.TITLE_H = 1000, 112
M.SUB_H = 92
M.TITLE_MARGIN = 40         -- world units the title box keeps inside the view
M.TITLE_IN = 0.35           -- s, ease-out quad (world_dark HOVER_IN)
M.TITLE_OUT = 0.3           -- s
M.TITLE_OUTLINE = 4.5
-- gold to amber, the hero room name's dark brown outline (map_data.lua:28)
M.TITLE_TOP = { 255, 238, 166, 255 }
M.TITLE_BOTTOM = { 242, 160, 40, 255 }
M.TITLE_OUTLINE_COLOR = { 72, 26, 2, 255 }
M.TITLE_GLOW = { 0, 0, 0, 190 }
-- Absent game hint: smaller than a title so it never reads as a travel target.
M.ABSENT_NAME = { krf = "FRONTIERS", kro = "ORIGINS" }
M.ABSENT_LINE = {
  ["not installed"] = "NOT INSTALLED",
  ["not in this session"] = "NOT IN THIS SESSION",
}
M.ABSENT_SIZE, M.ABSENT_SUB_SIZE = M.SUB_SIZE, 44
M.ABSENT_H, M.ABSENT_SUB_H = 92, 70
M.ABSENT_OUTLINE = 4
M.MUTED_TOP = { 232, 226, 212, 255 }
M.MUTED_BOTTOM = { 185, 177, 162, 255 }
M.MUTED_OUTLINE = { 42, 36, 32, 255 }
M.MUTED_GLOW = { 0, 0, 0, 190 }

local function args(top, bottom, outline, glow, thick, ss)
  return {
    { margin = 0, p1 = 0, p2 = 0.5, c1 = fc(top[1], top[2], top[3], top[4]),
      c2 = fc(top[1], top[2], top[3], top[4]),
      c3 = fc(bottom[1], bottom[2], bottom[3], bottom[4]) },
    { thickness = math.max(M.OUTLINE_MIN_PX, thick * (ss or 1)),
      outline_color = fc(outline[1], outline[2], outline[3], outline[4]) },
    { thickness = 2.5, glow_color = fc(glow[1], glow[2], glow[3], glow[4]) },
    { shadow_width = 0.5, shadow_height = 2, shadow_color = fc(0, 0, 0, 255) },
  }
end

-- Shader args for "Coming soon" drawn at font scale ss (canvas px per design px).
function M.shader_args(ss)
  return args(M.FILL_TOP, M.FILL_BOTTOM, M.OUTLINE_COLOR, M.GLOW_COLOR, M.OUTLINE, ss)
end

-- The titles' shader args.
function M.title_args(ss)
  return args(M.TITLE_TOP, M.TITLE_BOTTOM, M.TITLE_OUTLINE_COLOR, M.TITLE_GLOW,
    M.TITLE_OUTLINE, ss)
end

-- The absent hint's shader args (the same four shaders, muted).
function M.absent_args(ss)
  return args(M.MUTED_TOP, M.MUTED_BOTTOM, M.MUTED_OUTLINE, M.MUTED_GLOW, M.ABSENT_OUTLINE, ss)
end

--------------------------------------------------------------------------------
-- Pure helpers
--------------------------------------------------------------------------------

function M.ease_out_quad(t) return 1 - (1 - t) * (1 - t) end

local function clamp(x, lo, hi)
  if x < lo then return lo elseif x > hi then return hi end
  return x
end

-- The label's box plus MARGIN, in world units.
function M.box()
  local m = M.MARGIN
  return M.CENTRE_X - M.BOX_W / 2 - m, M.CENTRE_Y - M.BOX_H / 2 - m,
    M.BOX_W + 2 * m, M.BOX_H + 2 * m
end

-- Share (0-1) of the box inside the view rect cx, cy, vw, vh.
function M.share_on_screen(cx, cy, vw, vh)
  if not (cx and cy and vw and vh) then return 0 end
  local bx, by, bw, bh = M.box()
  local w = math.min(bx + bw, cx + vw) - math.max(bx, cx)
  local h = math.min(by + bh, cy + vh) - math.max(by, cy)
  if w <= 0 or h <= 0 then return 0 end
  return (w * h) / (bw * bh)
end

function M.in_region(wx, wy, r)
  return type(r) == "table" and wx ~= nil and wy ~= nil
    and wx >= r.x and wx <= r.x + r.w and wy >= r.y and wy <= r.y + r.h
end

-- Scroll reason with hysteresis: on at SHOW_SHARE, off under HIDE_SHARE.
function M.scroll_reason(share, was)
  if share >= M.SHOW_SHARE then return true end
  if share < M.HIDE_SHARE then return false end
  return was == true
end

-- The fade one frame on: a (0-1), grace (s) after want, blocked, dt.
function M.step(a, grace, want, blocked, dt)
  if blocked then return 0, 0 end
  if want then return math.min(1, a + dt / M.IN), 0 end
  if a <= 0 then return 0, 0 end
  grace = grace + dt
  if grace < M.GRACE then return a, grace end
  return math.max(0, a - dt / M.OUT), grace
end

-- A title's height (world units): one line, or the name and its second line.
function M.title_height(game)
  local t = M.TITLES[game]
  return (t and t[2]) and (M.TITLE_H + M.SUB_H) or M.TITLE_H
end

-- The absent hint's key for game and why (nil: no hint): one view per key.
function M.absent_key(game, why)
  if not (M.ABSENT_NAME[game] and M.ABSENT_LINE[why]) then return nil end
  return "absent:" .. game .. ":" .. why
end

-- game and why of an absent key, else nil.
function M.absent_parts(key)
  if type(key) ~= "string" then return nil end
  local game, why = key:match("^absent:([^:]+):(.+)$")
  if not (game and M.ABSENT_NAME[game] and M.ABSENT_LINE[why]) then return nil end
  return game, why
end

-- A title's or hint's height (world units) by its key.
local function key_height(key)
  if M.absent_parts(key) then return M.ABSENT_H + M.ABSENT_SUB_H end
  return M.title_height(key)
end

-- The title box's centre for a spot x, y in the view cx, cy, vw, vh: kept
-- TITLE_MARGIN inside it (on a view too small, the view's centre). game is
-- a game or an absent key.
function M.title_pos(game, x, y, cx, cy, vw, vh)
  local hw, hh = M.TITLE_W / 2 + M.TITLE_MARGIN, key_height(game) / 2 + M.TITLE_MARGIN
  if 2 * hw <= vw then x = clamp(x, cx + hw, cx + vw - hw) else x = cx + vw / 2 end
  if 2 * hh <= vh then y = clamp(y, cy + hh, cy + vh - hh) else y = cy + vh / 2 end
  return x, y
end

-- The title fade one frame on: shown game, a, want (the hovered game or
-- nil), dt. A different game's title waits until the shown one is out.
-- Returns the game whose title shows now (nil: none) and its a.
function M.title_step(shown, a, want, dt)
  if want ~= nil and want == shown then return shown, math.min(1, a + dt / M.TITLE_IN) end
  if shown ~= nil and a > 0 then
    a = math.max(0, a - dt / M.TITLE_OUT)
    if a > 0 then return shown, a end
  end
  return want, 0
end

--------------------------------------------------------------------------------
-- The labels
--------------------------------------------------------------------------------

M._slot = nil       -- the slot the labels live in
M._label = nil
M._refused = nil    -- why the font failed (once per process)
M._a, M._grace, M._by_scroll = 0, 0, false
M._titles = {}      -- game -> its title view (made on its first hover)
M._t_game, M._t_a = nil, 0   -- the title showing (or fading) and its fade

-- The font a label would use at size, or nil and why.
function M.check_font(size, text)
  local F = package.loaded["klove.font_db"]
  if type(F) ~= "table" or type(F.f) ~= "function" then return nil, "no font_db" end
  local name = type(F.font_subst) == "table" and F.font_subst[M.FONT] or M.FONT
  if name ~= M.FONT_REAL then return nil, "alias " .. M.FONT .. " is " .. tostring(name) end
  local ok, font = pcall(F.f, F, M.FONT, size or M.SIZE)
  if not (ok and font) then return nil, "font not made" end
  if type(font.hasGlyphs) == "function" then
    local ok_g, has = pcall(font.hasGlyphs, font, text or M.TEXT)
    if ok_g and has == false then return nil, "glyphs missing" end
  end
  return font
end

local function passive(view)
  view.propagate_on_click, view.propagate_on_down, view.propagate_on_up = true, true, true
  view.propagate_on_enter = true
end

-- One centred, one-line GGShaderLabel w x h at x, y in its parent.
local function shader_label(text, size, w, h, x, y, arg_fn)
  local v = require("klua.vector").v
  local lbl = rawget(_G, "GGShaderLabel"):new(v(w, h))
  lbl.font_name = M.FONT
  lbl.font_size = size
  lbl.fit_lines = 1
  lbl.text_align = "center"
  lbl.vertical_align = "middle"
  lbl.colors.text = { 255, 255, 255, 255 }
  local ss = lbl._font_scale or (lbl.class and lbl.class.font_scale) or 1
  lbl.shaders = M.SHADERS
  lbl.shader_args = arg_fn(ss)
  lbl.shader_margin = M.SHADER_MARGIN
  lbl.text = text
  lbl.anchor = v(w / 2, h / 2)
  lbl.pos = v(x, y)
  passive(lbl)
  return lbl, ss
end

local function build(slot)
  local font, why = M.check_font(M.SIZE, M.TEXT)
  if font and not rawget(_G, "GGShaderLabel") then font, why = nil, "no GGShaderLabel" end
  if not font then
    M._refused = why
    log.info("coming soon: no title font (%s); no label", tostring(why))
    return nil
  end
  local v = require("klua.vector").v
  local lbl, ss = shader_label(M.TEXT, M.SIZE, M.BOX_W, M.BOX_H, M.CENTRE_X, M.CENTRE_Y,
    M.shader_args)
  lbl.id = "mp_world_soon"
  lbl.scale = v(M.SCALE_FROM, M.SCALE_FROM)
  lbl.alpha = 0
  lbl.hidden = true
  slot:add_child(lbl)
  log.info("coming soon: label at %d,%d size %d ss=%.3f", M.CENTRE_X, M.CENTRE_Y, M.SIZE, ss)
  return lbl
end

-- game's title view: a box TITLE_W x title_height, anchored at its centre,
-- holding the name and its second line. nil when the font can't set it.
local function build_title(slot, game)
  local t = M.TITLES[game]
  if not t then return nil end
  local text = table.concat(t, " ")
  local font = M.check_font(M.TITLE_SIZE, text)
  local KView = rawget(_G, "KView")
  if not (font and KView and rawget(_G, "GGShaderLabel")) then return nil end
  local v = require("klua.vector").v
  local h = M.title_height(game)
  local box = KView:new(v(M.TITLE_W, h))
  box.id = "mp_world_title_" .. game
  box.anchor = v(M.TITLE_W / 2, h / 2)
  box.pos = v(0, 0)
  box.scale = v(M.SCALE_FROM, M.SCALE_FROM)
  box.alpha = 0
  box.hidden = true
  passive(box)
  box:add_child((shader_label(t[1], M.TITLE_SIZE, M.TITLE_W, M.TITLE_H, M.TITLE_W / 2,
    M.TITLE_H / 2, M.title_args)))
  if t[2] then
    box:add_child((shader_label(t[2], M.SUB_SIZE, M.TITLE_W, M.SUB_H, M.TITLE_W / 2,
      M.TITLE_H + M.SUB_H / 2, M.title_args)))
  end
  slot:add_child(box)
  log.info("title %s: built", game)
  return box
end

-- An absent game's hint view (key from absent_key): the short name over
-- "NOT INSTALLED" / "NOT IN THIS SESSION", muted. nil when the font can't
-- set it (no other font, no plain text).
local function build_absent(slot, key)
  local game, why = M.absent_parts(key)
  if not game then return nil end
  local l1, l2 = M.ABSENT_NAME[game], M.ABSENT_LINE[why]
  local font = M.check_font(M.ABSENT_SIZE, l1 .. " " .. l2)
  local KView = rawget(_G, "KView")
  if not (font and KView and rawget(_G, "GGShaderLabel")) then return nil end
  local v = require("klua.vector").v
  local h = M.ABSENT_H + M.ABSENT_SUB_H
  local box = KView:new(v(M.TITLE_W, h))
  box.id = "mp_world_absent_" .. game
  box.anchor = v(M.TITLE_W / 2, h / 2)
  box.pos = v(0, 0)
  box.scale = v(M.SCALE_FROM, M.SCALE_FROM)
  box.alpha = 0
  box.hidden = true
  passive(box)
  box:add_child((shader_label(l1, M.ABSENT_SIZE, M.TITLE_W, M.ABSENT_H, M.TITLE_W / 2,
    M.ABSENT_H / 2, M.absent_args)))
  box:add_child((shader_label(l2, M.ABSENT_SUB_SIZE, M.TITLE_W, M.ABSENT_SUB_H, M.TITLE_W / 2,
    M.ABSENT_H + M.ABSENT_SUB_H / 2, M.absent_args)))
  slot:add_child(box)
  log.info("absent hint %s (%s): built", game, why)
  return box
end

local function popup_open(sm)
  local ok, fe = pcall(require, "mod.ui.fuse_edge")
  if ok and type(fe) == "table" and type(fe.popup_open) == "function" then
    return fe.popup_open(sm) == true
  end
  return false
end

local function mouse_world(sm, slot)
  local win = sm and sm.window
  if not (win and win.get_mouse_position and slot.screen_to_view) then return nil end
  local mx, my = win:get_mouse_position()
  return slot:screen_to_view(mx, my)
end

-- world_dark while its layer is on (its top slot, hover, title spots), else nil.
local function dark_on()
  local d = package.loaded["mod.ui.world_dark"]
  if type(d) == "table" and type(d.top) == "function" and d.top() then return d end
  return nil
end

-- What the title fade wants now: the hovered dark game, else the absent
-- game under the mouse (its absent key), else nil; nil while blocked (a
-- popup, the world moving): the shown one fades out.
local function title_want(slot, d, blocked, sm)
  if not d or blocked then return nil end
  local want = type(d.hovered) == "function" and d.hovered() or nil
  if want ~= nil and not M.TITLES[want] then want = nil end
  if want == nil and type(d.absent_at) == "function" then
    local wx, wy = mouse_world(sm, slot)
    if wx then want = M.absent_key(d.absent_at(wx, wy)) end
  end
  return want
end

-- The title fade: the hovered dark game or absent hint (none while blocked)
-- in, the one shown before out first; its spot picked as its fade starts.
local function update_titles(slot, d, blocked, wm, dt, sm)
  local want = title_want(slot, d, blocked, sm)
  local was = M._t_game
  M._t_game, M._t_a = M.title_step(M._t_game, M._t_a, want, dt)
  local game = M._t_game
  if game ~= was and game ~= nil then
    local absent = M.absent_parts(game)
    if M._titles[game] == nil then
      M._titles[game] = (absent and build_absent(slot, game) or build_title(slot, game)) or false
    end
    local box = M._titles[game]
    local cx, cy, vw, vh = wm.view_rect()
    local x, y
    if box and cx and absent then
      if type(d.absent_spot) == "function" then
        x, y = d.absent_spot(absent, cx, cy, cx + vw, cy + vh)
      end
    elseif box and cx and type(d.title_spot) == "function" then
      x, y = d.title_spot(game, cx, cy, cx + vw, cy + vh)
    end
    -- no visible part (a focus hover off screen): no title this time
    M._t_spot = x ~= nil
    if x then
      box.pos.x, box.pos.y = M.title_pos(game, x, y, cx, cy, vw, vh)
    end
  end
  for g, box in pairs(M._titles) do
    if box then
      local a = (g == M._t_game and M._t_spot) and M._t_a or 0
      local e = M.ease_out_quad(a)
      box.alpha = e
      local s = M.SCALE_FROM + (1 - M.SCALE_FROM) * e
      box.scale.x, box.scale.y = s, s
      box.hidden = a <= 0
    end
  end
end

-- A view the game destroyed (KView:destroy sets children nil; add_child on it
-- fails at kui.lua's table.insert): leaving the map for a level destroys the
-- window, top slots included, before world_map lets go of them.
local function destroyed(view)
  return type(view) ~= "table" or view.children == nil
end

local function update(dt)
  local wm = package.loaded["mod.coop.world_map"]
  local on = type(wm) == "table" and wm.active and wm.active()
  local d = on and dark_on() or nil
  -- over world_dark's layer while it is on (world_map's top slot is under it)
  local slot = on and ((d and d.top()) or wm.top_slot) or nil
  if destroyed(slot) then slot = nil end
  if slot ~= M._slot then
    -- A new map screen or layer (or none): the old labels went with it.
    M._slot, M._label, M._a, M._grace, M._by_scroll = slot, nil, 0, 0, false
    M._titles, M._t_game, M._t_a = {}, nil, 0
    if slot and not M._refused then M._label = build(slot) end
  end
  if not slot then return end
  local sm = rawget(_G, "screen_map")
  local blocked = (wm.moving and wm.moving()) or popup_open(sm)
  dt = dt or 0
  if M._label then update_titles(slot, d, blocked, wm, dt, sm) end
  local lbl = M._label
  if not lbl then return end
  local wx, wy = mouse_world(sm, slot)
  local hover = M.in_region(wx, wy, wm.COMING_SOON)
  M._by_scroll = M.scroll_reason(M.share_on_screen(wm.view_rect()), M._by_scroll)
  M._a, M._grace = M.step(M._a, M._grace, hover or M._by_scroll, blocked, dt)
  local e = M.ease_out_quad(M._a)
  lbl.alpha = e
  local s = M.SCALE_FROM + (1 - M.SCALE_FROM) * e
  lbl.scale.x, lbl.scale.y = s, s
  lbl.hidden = M._a <= 0
end

function M.update(dt)
  local ok, err = pcall(update, dt)
  if not ok and not M._update_failed then
    M._update_failed = true
    log.error("update failed: %s", tostring(err))
  end
end

return M
