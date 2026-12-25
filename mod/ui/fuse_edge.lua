-- ui/fuse_edge.lua: the land past the fog at the map's edges (TASK-386,
-- TASK-430, TASK-431).
--
-- Visual layer of docs/design/fuse.md section 3b. The maps sit side by side,
-- Linirea | Frontiers | Origins. Each edge of the map the player is on that
-- faces a joined neighbour shows that neighbour's border strip past it, dimmed
-- and under a bank of the map's own clouds. Hover parts the fog and brightens
-- the strip; click pans the camera onto it and calls on_arrive(campaign).
--
-- The ground (TASK-431): the strip lies under the map's points, flags and
-- decos (inserted in the map view just before its points layer), and its
-- first fuse_strip.BLEND_W px overlap the map with a soft fade, so the two
-- lands cross-fade with no hard cut. At the pan's end the same px fade in
-- unmasked (the strip's `band`), so the camera stops on the neighbour's map
-- as it is. The fog: CLOUD_LAYERS (36 clouds per edge) of Linirea's own
-- map cloud (fuse_strip's cloud copy, so Frontiers' and Origins' maps have
-- it too), varied in scale, squash, flip, tilt, alpha and drift, in three
-- depths that part at different speeds. No cloud reaches more than
-- FOG_OVERLAP into the map.
--
-- A left edge (TASK-430): the map view's own scroll stops at pos.x = 0
-- (screen_map.lua:1821), so the map's content shifts right by the strip
-- width through the view's anchor (drawing, hits and screen_to_view all
-- apply it, kui.lua:742, :971, :1012) and its size grows by the same.
--
-- Everything is KUI views inside the game's window (no present hook, no
-- push/pop). The game's MapView update runs each edge's update.
--
-- Normal play: in a One Kingdom the current KR_GAME's NEIGHBOURS that are
-- joined (mod/coop/fuse.lua) each get an edge. Arrival asks
-- mod/coop/fuse_journey.lua request(campaign); update() polls it each frame:
-- done -> finish(), failed -> finish() and the camera goes back to where
-- the pan started. A vanilla session or plain co-op shows nothing. Until a
-- strip and the cloud are made, or if one can't be made, that edge isn't
-- shown. The TEST strip is for the debug switch only.
--
-- A closed edge (TASK-531, fuse.md J5 and 3b "At rest"): a neighbour that
-- was in our own One Kingdom but isn't in the host's session we follow
-- (version_check._own_session) keeps its fog shut, never hovers or pans.
-- When the host plays a single game, the line `<host> is playing Linirea
-- only` sits over that fog. Each frame re-reads the session, so joining,
-- leaving and rejoining open and close the same edge.
--
-- Debug switch: game arg `--mp-fuse-edge-debug <mode>` puts a test strip (a
-- crop of the current map, labelled TEST) right of the map. Modes: rest,
-- hover and pan hold that look (pan stops half way); loop cycles rest,
-- hover, pan and arrive; anything else follows the mouse.

local M = {}

local log = require("mod.logger").get("FUSE_EDGE")
local name_filter = require("mod.net.name_filter")   -- no requires, no state

--------------------------------------------------------------------------------
-- Spec values (fuse.md 3b)
--------------------------------------------------------------------------------

M.STRIP_W = 320             -- design px the pan range grows per edge
M.FOG_OVERLAP = 60          -- the fog reaches exactly this far over the map
M.CLOUD_W, M.CLOUD_H = 409, 178   -- the cloud copy (screen_map_animations.lua:9840)
M.CLOUD_ALPHA_PARTED = 90
M.CLOUD_PART = 160          -- px the clouds move apart on hover (mid depth)
M.CLOUD_SWAY = 6            -- px a cloud sways sideways
M.CLOUD_REACH_MAX = 300     -- px past the join a cloud's centre may sit
M.CLOUD_WAVE = 70           -- px the bank's inner side swells and recedes
-- The bank, back to front: count; scale; squash (height / width scale);
-- alpha (0-255); shade (tint 0-255: the back of the bank darker, for
-- depth); reach (0-1, from the closest a cloud may sit to the join to
-- CLOUD_REACH_MAX); drift px/s up or down; part (share of CLOUD_PART);
-- tilt (radians either way).
M.CLOUD_LAYERS = {
  { count = 10, scale = { 1.2, 1.7 }, squash = { 0.85, 1.05 }, alpha = { 150, 200 },
    shade = { 200, 222 }, reach = { 0.4, 1 }, drift = 7, part = 0.8, tilt = 0.06 },
  { count = 14, scale = { 0.75, 1.1 }, squash = { 0.8, 1.0 }, alpha = { 170, 220 },
    shade = { 225, 245 }, reach = { 0, 0.7 }, drift = 11, part = 1, tilt = 0.09 },
  { count = 12, scale = { 0.4, 0.7 }, squash = { 0.65, 0.9 }, alpha = { 110, 170 },
    shade = { 245, 255 }, reach = { 0, 0.6 }, drift = 16, part = 1.25, tilt = 0.12 },
}

M.BRIGHT_REST = 115         -- 45%
M.BRIGHT_HOVER = 205        -- 80%
M.BRIGHT_PAN = 255          -- 100%

M.HOVER_IN = 0.35           -- s, ease-out quad
M.HOVER_OUT = 0.5           -- s, ease-in-out
M.PULSE_PERIOD = 1.2        -- s, name scale 0.9-1.0
M.FOG_CLEAR = 0.3           -- s, first part of the pan
M.FLAGS_FADE = 0.3          -- s, last part of the pan
M.DIM_SWAP = 51             -- 20% of 255
M.DIM_SWAP_TIME = 0.15
M.OVERLAY_AFTER = 0.3       -- s after the pan settles
M.OVERLAY_FADE = 0.25
M.DIM_OVERLAY = 102         -- 40% of 255
M.CULL_MARGIN = 8           -- px; an edge wholly off screen is hidden

M.NAME_FONT = "h_map"       -- the map font (font_subst.lua: YIKES)
M.NAME_SIZE = 44
M.STAGE_SIZE = 36

-- The closed edge's line (TASK-531): over the fog, two lines at most.
M.LINE_SIZE = 32
M.LINE_W, M.LINE_H = 280, 120
M.LINE_TEXT = "%s is playing %s only"
M.HOST_PID = 1
M.MAX_HOST_NAME = 20        -- characters of the host's name shown
M.UNKNOWN_HOST = "Your friend"   -- name not known yet (as the CAN'T JOIN text)

M.DEBUG_FLAG = "--mp-fuse-edge-debug"
M.DEBUG_HOLD = { rest = 3, hover = 3, arrive = 2 }  -- loop mode, seconds

-- The chain (fuse.md 3b: Linirea, Frontiers, Origins): KR_GAME -> side ->
-- the fuse_journey name of the neighbour there.
M.NEIGHBOURS = {
  kr1 = { right = "krf" },
  kr2 = { left = "kr1", right = "kro" },
  kr3 = { left = "krf" },
}
-- fuse_journey name -> fuse.joined key and the name over its strip.
M.CAMPAIGNS = {
  kr1 = { game = "kr1", name = "Linirea" },
  krf = { game = "kr2", name = "Frontiers" },
  kro = { game = "kr3", name = "Origins" },
}
M.SIDES = { "left", "right" }
local OPPOSITE = { left = "right", right = "left" }

-- Popups that sit over the map; the edge never reacts under them.
local POPUPS = { "level_select", "hero_room", "upgrades", "encyclopedia",
  "achievements", "difficulty_view", "option_panel", "shop_view" }

-- Text look of the map's TO BATTLE label (screen_map.lua:2236-2282).
local SHADERS = { "p_bands", "p_outline", "p_glow" }
local SHADER_ARGS = {
  { margin = 0, p1 = 0, p2 = 0.4, c1 = { 0.953, 0.776, 0.596, 1 },
    c2 = { 0.953, 0.776, 0.596, 1 }, c3 = { 0.686, 0.537, 0.388, 1 } },
  { thickness = 2.5, outline_color = { 0.373, 0.024, 0.051, 1 } },
  { thickness = 1.6, glow_color = { 0, 0, 0, 0.6 } },
}

--------------------------------------------------------------------------------
-- Pure helpers
--------------------------------------------------------------------------------

local function clamp(x, lo, hi)
  if x < lo then return lo elseif x > hi then return hi end
  return x
end

local function lerp(a, b, t) return a + (b - a) * t end

function M.ease_out_quad(t) return 1 - (1 - t) * (1 - t) end

function M.ease_in_out_quad(t)
  if t < 0.5 then return 2 * t * t end
  local u = -2 * t + 2
  return 1 - u * u / 2
end

function M.ease_in_out_cubic(t)
  if t < 0.5 then return 4 * t * t * t end
  local u = -2 * t + 2
  return 1 - u * u * u / 2
end

-- Pan length in seconds for a distance d in design px.
function M.pan_duration(d)
  return clamp(0.7 + math.abs(d) / 2400, 0.8, 1.6)
end

-- Small LCG so the cloud layout never draws from the game's shared RNG.
local function rng(seed)
  local s = seed
  return function()
    s = (s * 1103515245 + 12345) % 2147483648
    return s / 2147483648
  end
end

local function vector()
  -- Not the global v: image_db leaks a table named v (TASK-220).
  return require("klua.vector").v
end

-- The cloud bank of one edge, h px high: a list of {layer, x (px from the
-- join outward), y0, sx, sy, flip, r, a, dir, sway} back to front. Every
-- cloud's inner side stays within FOG_OVERLAP of the join. Pure.
function M.cloud_layout(h, seed)
  local r = rng(seed)
  local out = {}
  for li, L in ipairs(M.CLOUD_LAYERS) do
    local band = h / L.count
    for i = 1, L.count do
      local sx = lerp(L.scale[1], L.scale[2], r())
      local sy = sx * lerp(L.squash[1], L.squash[2], r())
      local tilt = (r() * 2 - 1) * L.tilt
      -- Half the tilted cloud's width, plus its sway, stays within the overlap.
      local half = (M.CLOUD_W * sx * math.cos(tilt)
        + M.CLOUD_H * sy * math.abs(math.sin(tilt))) / 2
      local near = half + M.CLOUD_SWAY - M.FOG_OVERLAP
      local y0 = band * (i - 0.5) + (r() - 0.5) * band * 0.8
      -- Bays and bulges: the bank's inner side swells and recedes up the map.
      local wave = M.CLOUD_WAVE * (0.5 + 0.5 * math.sin(y0 * 0.011 + seed))
      local x = lerp(near, math.max(near, M.CLOUD_REACH_MAX), lerp(L.reach[1], L.reach[2], r()))
        + wave
      out[#out + 1] = {
        layer = li, x = x, y0 = y0,
        sx = sx, sy = sy, flip = r() < 0.5 and -1 or 1, half = half,
        r = tilt, a = lerp(L.alpha[1], L.alpha[2], r()),
        shade = math.floor(lerp(L.shade[1], L.shade[2], r()) + 0.5),
        dir = r() < 0.5 and -1 or 1, sway = r() * 2 * math.pi,
      }
    end
  end
  return out
end

--------------------------------------------------------------------------------
-- State
--------------------------------------------------------------------------------

M._edges = {}        -- the live edges of this map (side -> edge)
M._window = nil      -- screen_map.window they were built in
M._active = nil      -- the edge that was clicked, until finish()
M._shot_edge = nil   -- the edge the autotest shots drive
M._debug = nil       -- cached debug mode, false when off
M._driver = nil      -- loop-mode timer
M._journey = nil     -- { edge, from_x, poll, campaign } while a switch runs

local function set_state(e, state)
  if e.state ~= state then
    e.state = state
    log.info("%s %s %s", e.campaign, e.side, state)
  end
end

local function popup_open(sm)
  for _, name in ipairs(POPUPS) do
    local p = sm and sm[name]
    if p and not p.hidden then return true end
  end
  local lobby = package.loaded["mod.ui.lobby"]
  return type(lobby) == "table" and lobby.state ~= nil and lobby.state ~= "HIDDEN"
end
M.popup_open = popup_open   -- world_soon.lua uses the same list

local function mouse_over(e)
  local win = e.window
  if not (win and win.get_mouse_position and e.view.screen_to_view) then return false end
  local mx, my = win:get_mouse_position()
  local x, y = e.view:screen_to_view(mx, my)
  return x >= 0 and x <= e.view.size.x and y >= 0 and y <= e.view.size.y
end

local function part_value(e)
  local tw = e.tween
  if not tw then return e.part end
  local k = tw.dur > 0 and clamp(tw.t / tw.dur, 0, 1) or 1
  return lerp(tw.from, tw.to, tw.ease(k))
end

local function start_tween(e, to, dur, ease)
  e.tween = { from = e.part, to = to, t = 0, dur = dur, ease = ease }
end

-- How far the map's content is shifted right for its left edge (px).
local function shift(mv)
  return -mv.anchor.x
end

-- A cloud's drifting centre y with the fog closed; wraps over h + its height.
function M.rest_y(e, c)
  local ch = c.view.size.y * c.sy
  return (c.y0 + ch / 2 + c.dir * M.CLOUD_LAYERS[c.layer].drift * e.time) % (e.h + ch)
    - ch / 2
end

-- Hidden while wholly off screen: a map has up to two edges of ~40 views.
local function cull(e)
  local mv = e.map_view
  local x0 = mv.pos.x + shift(mv)
  local lo, hi = x0 + e.lo, x0 + e.hi
  local off = hi < -M.CULL_MARGIN or lo > e.screen_w + M.CULL_MARGIN
  e.view.hidden = off
  e.ground.hidden = off
end

-- Push the current numbers into the views.
local function apply_look(e)
  local b = e.bright
  e.strip_img.colors.tint = { b, b, b, 255 }
  if e.band_img then
    e.band_img.colors.tint = { b, b, b, 255 }
    e.band_img.alpha = e.hard
    e.band_img.hidden = e.hard <= 0
  end
  for _, c in ipairs(e.clouds) do
    local L = M.CLOUD_LAYERS[c.layer]
    local off = (c.upper and -M.CLOUD_PART or M.CLOUD_PART) * L.part * e.part
    c.view.pos.y = M.rest_y(e, c) + off
    c.view.pos.x = c.x + M.CLOUD_SWAY * math.sin(e.time * 0.4 + c.sway)
    c.view.alpha = lerp(c.a, M.CLOUD_ALPHA_PARTED, e.part) * (1 - e.clear) / 255
  end
  local name = e.name_label
  name.alpha = e.part
  local s = 0.95 + 0.05 * math.sin(2 * math.pi * e.time / M.PULSE_PERIOD)
  name.scale.x, name.scale.y = s, s
  cull(e)
end

local function block_view(e)
  local KView = rawget(_G, "KView")
  local v = vector()
  local sw, sh = e.screen_w, e.screen_h
  local blk = KView:new(v(sw, sh))
  blk.propagate_on_enter = false   -- takes hover from flags and scroll spots
  blk.colors.background = { 0, 0, 0, 0 }
  local GGShaderLabel = rawget(_G, "GGShaderLabel")
  local lbl = GGShaderLabel:new(v(sw, 60))
  lbl.pos = v(0, sh / 2 - 30)
  lbl.font_name = M.NAME_FONT
  lbl.font_size = M.STAGE_SIZE
  lbl.text_align = "center"
  lbl.text = "Mapping the " .. e.name
  lbl.colors.text = { 255, 255, 255, 255 }
  lbl.shaders = SHADERS
  lbl.shader_args = SHADER_ARGS
  lbl.alpha = 0
  blk:add_child(lbl)
  blk.stage_label = lbl
  e.window:add_child(blk)
  return blk
end

-- Pan end: the screen filled by the strip from its own first px (right) or
-- to its last (left), the neighbour's map as it shows at that end; a strip
-- narrower than the screen ends at the screen's edge, so nothing past it
-- shows black. strip_x is the strip's left in map units.
function M.pan_target(e)
  local base = -shift(e.map_view)
  if e.side == "left" then
    local right = e.strip_x + e.strip_w
    return base + math.min(e.screen_w - right, -e.strip_x)
  end
  return base + math.max(-e.strip_x, e.screen_w - (e.strip_x + e.strip_w))
end

local function start_pan(e)
  local mv = e.map_view
  local target = M.pan_target(e)
  e.pan = {
    t = 0, from = mv.pos.x, to = target,
    dur = M.pan_duration(target - mv.pos.x),
    part0 = part_value(e), bright0 = e.bright,
  }
  e.part, e.tween = e.pan.part0, nil
  e.blocker = block_view(e)
  M._active = e
  set_state(e, "pan")
end

local function arrive(e)
  e.arrive_t = 0
  set_state(e, "arrive")
  local ok, err = pcall(e.on_arrive, e.campaign)
  if not ok then log.error("on_arrive %s failed: %s", e.campaign, tostring(err)) end
end

--------------------------------------------------------------------------------
-- Per frame (from the edge view's update, inside MapView:update)
--------------------------------------------------------------------------------

function M.step(e, dt)
  e.time = e.time + dt
  local mv = e.map_view
  if e.state == "rest" or e.state == "hover" then
    -- Autotest shots hold the camera on the strip: the real cursor sits
    -- elsewhere and its edge hotspot would scroll the map away.
    if e.hold then mv.scrolling_dir = 0 end
    local want = false
    if not e.closed and not M.busy() then
      if M._force_hover ~= nil then
        want = M._force_hover and M._shot_edge == e
      else
        want = mouse_over(e) and not popup_open(rawget(_G, "screen_map"))
      end
    end
    if want and e.state == "rest" then
      if e.part == 0 then
        -- Fog fully closed: split by where each cloud has drifted to now.
        for _, c in ipairs(e.clouds) do c.upper = M.rest_y(e, c) < e.h / 2 end
      end
      set_state(e, "hover")
      start_tween(e, 1, M.HOVER_IN, M.ease_out_quad)
    elseif not want and e.state == "hover" then
      set_state(e, "rest")
      start_tween(e, 0, M.HOVER_OUT, M.ease_in_out_quad)
    end
    if e.tween then
      e.tween.t = e.tween.t + dt
      e.part = part_value(e)
      if e.tween.t >= e.tween.dur then e.tween = nil end
    end
    e.bright = lerp(M.BRIGHT_REST, M.BRIGHT_HOVER, e.part)
  elseif e.state == "pan" then
    local p = e.pan
    p.t = p.t + dt
    if p.freeze_at and p.t > p.freeze_at then p.t = p.freeze_at end
    mv.scrolling_dir = 0
    local k = clamp(p.t / p.dur, 0, 1)
    mv.pos.x = lerp(p.from, p.to, M.ease_in_out_cubic(k))
    e.clear = clamp(p.t / M.FOG_CLEAR, 0, 1)
    e.part = lerp(p.part0, 1, e.clear)
    e.bright = lerp(p.bright0, M.BRIGHT_PAN, e.clear)
    -- The flags fade out and the band turns solid over the last part.
    local tail = clamp((p.dur - p.t) / M.FLAGS_FADE, 0, 1)
    e.hard = 1 - tail
    if mv.flags_layer then mv.flags_layer.alpha = tail end
    if k >= 1 then arrive(e) end
  elseif e.state == "arrive" then
    mv.scrolling_dir = 0
    e.arrive_t = e.arrive_t + dt
    local dim = M.DIM_SWAP * clamp(e.arrive_t / M.DIM_SWAP_TIME, 0, 1)
    local ov = clamp((e.arrive_t - M.OVERLAY_AFTER) / M.OVERLAY_FADE, 0, 1)
    if e.arrive_t < M.OVERLAY_AFTER then ov = 0 end
    e.overlay = ov
    e.blocker.colors.background[4] = lerp(dim, M.DIM_OVERLAY, ov)
    e.blocker.stage_label.alpha = ov
  end
  apply_look(e)
end

--------------------------------------------------------------------------------
-- Build
--------------------------------------------------------------------------------

local function pass_clicks(view)
  view.propagate_on_click, view.propagate_on_down, view.propagate_on_up = true, true, true
end

-- Index of the map view's points layer (its ground ends there), or 1.
local function ground_index(mv)
  for i, c in ipairs(mv.children) do
    if c == mv.points_layer then return i end
  end
  return 1
end

-- The ground: the strip (and its band) under the map's points and flags.
-- Right edge: the strip starts blend px inside the map; left edge: it ends
-- blend px inside it.
local function build_ground(e, opts)
  local KView, KImageView = rawget(_G, "KView"), rawget(_G, "KImageView")
  local v = vector()
  local strip = opts.strip
  local ground = KView:new(v(0, 0))
  pass_clicks(ground)
  local img, top = nil, nil   -- the strip image; the view placed in the ground
  if strip then
    local iw, ih = strip.image:getDimensions()
    local scale = e.h / ih
    e.strip_w = iw * scale
    e.blend = strip.band and strip.blend * scale or 0
    img = KImageView:new(strip.image, v(e.strip_w, e.h))
    img.image_scale = scale
    if strip.band then
      local band = KImageView:new(strip.band, v(e.blend, e.h))
      band.image_scale = scale
      band.hidden = true
      pass_clicks(band)
      e.band_img = band
    end
    top = img
  else
    -- Debug only: the map's own left STRIP_W px stand in for the neighbour.
    e.strip_w, e.blend = M.STRIP_W, 0
    img = KImageView:new(e.map_view.image_name or "map_background")
    top = KView:new(v(M.STRIP_W, e.h))
    top.clip = true
    top:add_child(img)
    local GGShaderLabel = rawget(_G, "GGShaderLabel")
    local t = GGShaderLabel:new(v(M.STRIP_W, 40))
    t.pos = v(0, 24)
    t.font_name = M.NAME_FONT
    t.font_size = 24
    t.text_align = "center"
    t.text = "TEST STRIP"
    t.colors.text = { 255, 255, 255, 255 }
    t.shaders = SHADERS
    t.shader_args = SHADER_ARGS
    pass_clicks(t)
    top:add_child(t)
  end
  pass_clicks(img)
  pass_clicks(top)
  if e.side == "right" then
    e.strip_x = e.map_w - e.blend
  else
    e.strip_x = e.blend - e.strip_w
  end
  top.pos = v(e.strip_x, 0)
  ground:add_child(top)
  if e.band_img then
    e.band_img.pos = v(e.side == "right" and e.strip_x or 0, 0)
    ground:add_child(e.band_img)
  end
  e.strip_img = img
  e.map_view:add_child(ground, ground_index(e.map_view))
  return ground
end

-- The cloud bank over the join, back to front, in the edge view (the join
-- at view x = e.join; outward is +x right, -x left).
local function build_clouds(e, cloud_image, seed)
  local KImageView = rawget(_G, "KImageView")
  local v = vector()
  local sign = e.side == "right" and 1 or -1
  e.clouds = {}
  for i, l in ipairs(M.cloud_layout(e.h, seed)) do
    local c = KImageView:new(cloud_image)
    c.anchor = v(c.size.x / 2, c.size.y / 2)
    c.scale = v(l.sx * l.flip, l.sy)
    c.r = l.r
    c.colors.tint = { l.shade, l.shade, l.shade, 255 }
    c.pos = v(e.join + sign * l.x, l.y0)
    -- A click on the fog reaches the edge view (WARDEN-300).
    pass_clicks(c)
    e.view:add_child(c)
    l.view, l.x = c, e.join + sign * l.x
    l.upper = l.y0 < e.h / 2
    e.clouds[i] = l
  end
end

local function install_key_guard(sm)
  if not sm or sm._mp_fuse_keypressed_orig then return end
  local orig = sm.keypressed
  if type(orig) ~= "function" then return end
  sm._mp_fuse_keypressed_orig = orig
  sm.keypressed = function(self, ...)
    if M.busy() then return true end   -- input and Esc wait for the journey
    return orig(self, ...)
  end
end

-- Grows the map view for an edge on side: the pan range by STRIP_W, and for
-- a left edge the content shifts right by as much, the camera with it.
local function grow_map(mv, side)
  mv.size.x = mv.size.x + M.STRIP_W
  if side == "left" then
    mv.anchor.x = mv.anchor.x - M.STRIP_W
    mv.pos.x = mv.pos.x - M.STRIP_W
  end
end

-- opts: campaign, name, side ("right" default), strip ({image, band,
-- blend}; nil only for the debug test strip), cloud (image), closed,
-- on_arrive(campaign). Builds the edge on screen_map's map view.
function M.attach(sm, opts)
  if not (sm and sm.window and sm.map_view) then return nil end
  local side = opts.side or "right"
  if M._edges[side] then return nil end
  if not opts.strip and not opts.debug then
    log.error("no border strip for %s; edge not shown", tostring(opts.campaign))
    return nil
  end
  if not opts.cloud then
    log.error("no cloud image; %s edge not shown", tostring(opts.campaign))
    return nil
  end
  local KView, GGShaderLabel = rawget(_G, "KView"), rawget(_G, "GGShaderLabel")
  local v = vector()
  local mv = sm.map_view
  mv._mp_fuse_map_w = mv._mp_fuse_map_w or mv.size.x   -- before any edge grew it
  local e = {
    campaign = opts.campaign, name = opts.name, side = side, closed = opts.closed,
    on_arrive = opts.on_arrive or function(c) log.info("on_arrive %s (stub)", c) end,
    window = sm.window, map_view = mv, screen_w = sm.sw, screen_h = sm.sh,
    map_w = mv._mp_fuse_map_w, h = mv.size.y,
    state = "rest", part = 0, clear = 0, hard = 0, time = 0, bright = M.BRIGHT_REST,
  }
  local view = KView:new(v(M.STRIP_W + M.FOG_OVERLAP, e.h))
  if side == "right" then
    view.pos, e.join = v(e.map_w - M.FOG_OVERLAP, 0), M.FOG_OVERLAP
  else
    view.pos, e.join = v(-M.STRIP_W, 0), M.STRIP_W
  end
  pass_clicks(view)
  e.view = view
  e.ground = build_ground(e, opts)
  build_clouds(e, opts.cloud, side == "right" and 431 or 437)
  -- Extent in map units, for cull(): ground and fog.
  e.lo = math.min(e.strip_x, view.pos.x)
  e.hi = math.max(e.strip_x + e.strip_w, view.pos.x + view.size.x)
  local name = GGShaderLabel:new(v(M.STRIP_W, 60))
  name.anchor = v(M.STRIP_W / 2, 30)
  name.pos = v(e.join + (side == "right" and 1 or -1) * M.STRIP_W / 2, e.h / 2)
  name.font_name = M.NAME_FONT
  name.font_size = M.NAME_SIZE
  name.text_align = "center"
  name.text = e.name
  name.colors.text = { 255, 255, 255, 255 }
  name.shaders = SHADERS
  name.shader_args = SHADER_ARGS
  pass_clicks(name)
  view:add_child(name)
  e.name_label = name
  -- TASK-531: the closed edge's line, same place and look, hidden until
  -- set_closed shows it.
  local line = GGShaderLabel:new(v(M.LINE_W, M.LINE_H))
  line.anchor = v(M.LINE_W / 2, M.LINE_H / 2)
  line.pos = v(name.pos.x, name.pos.y)
  line.font_name = M.NAME_FONT
  line.font_size = M.LINE_SIZE
  line.fit_lines = 2
  line.text_align = "center"
  line.vertical_align = "middle"
  line.colors.text = { 255, 255, 255, 255 }
  line.shaders = SHADERS
  line.shader_args = SHADER_ARGS
  line.hidden = true
  pass_clicks(line)
  view:add_child(line)
  e.line_label = line

  local class_update = view.update
  view.update = function(this, dt)
    class_update(this, dt)
    local ok, err = pcall(M.step, e, dt)
    if not ok and not e.step_failed then
      e.step_failed = true
      log.error("step failed: %s", tostring(err))
    end
  end
  view.on_click = function()
    if e.state == "hover" and not e.closed and not M.busy() then start_pan(e) end
  end

  mv:add_child(view)
  grow_map(mv, side)
  install_key_guard(sm)
  M._edges[side], M._window = e, sm.window
  M._shot_edge = M._shot_edge or e
  if side == "right" then M._shot_edge = e end   -- onward along the chain
  apply_look(e)
  log.info("edge %s %s attached: %d clouds, blend %d px, map w=%d",
    tostring(e.campaign), side, #e.clouds, e.blend, e.map_w)
  return e
end

function M.busy()
  local e = M._active
  return e ~= nil and (e.state == "pan" or e.state == "arrive")
end

-- The swap is done (or the debug hold ended): drop the dim, show the flags.
function M.finish()
  local e = M._active
  if not e or e.state ~= "arrive" then return end
  if e.blocker then
    e.window:remove_child(e.blocker)
    e.blocker:destroy()
    e.blocker = nil
  end
  if e.map_view.flags_layer then e.map_view.flags_layer.alpha = 1 end
  e.part, e.clear, e.hard, e.tween, e.pan, e.overlay = 0, 0, 0, nil, nil, 0
  e.bright = M.BRIGHT_REST
  M._active = nil
  set_state(e, "rest")
  apply_look(e)
end

--------------------------------------------------------------------------------
-- The journey (TASK-387b): arrival asks fuse_journey for the switch
--------------------------------------------------------------------------------

-- Back to rest and to the camera spot the click started from.
local function pan_back(e, from_x)
  M.finish()
  if from_x then e.map_view.pos.x = from_x end
end

-- on_arrive of a live edge: request the switch, or pan back if refused.
function M.journey_arrive(campaign)
  local e = M._active
  local from_x = e and e.pan and e.pan.from
  local ok_j, journey = pcall(require, "mod.coop.fuse_journey")
  local ok, res, why = false, journey, nil
  if ok_j then ok, res, why = pcall(journey.request, campaign) end
  if ok and res then
    M._journey = { edge = e, from_x = from_x, poll = journey.poll, campaign = campaign }
    log.info("journey %s requested", tostring(campaign))
    return
  end
  log.error("journey %s refused: %s", tostring(campaign), tostring(ok and why or res))
  if e then pan_back(e, from_x) end
end

-- Each frame while a switch runs: done -> finish, failed -> pan back.
local function poll_journey()
  local j = M._journey
  if not j then return end
  local ok, res, why = pcall(j.poll)
  if ok and res == false then return end
  M._journey = nil
  local sm = rawget(_G, "screen_map")
  local here = j.edge ~= nil and M._active == j.edge and j.edge.state == "arrive"
    and sm ~= nil and sm.window == j.edge.window
  if ok and res == true then
    log.info("journey %s done", tostring(j.campaign))
    if here then M.finish() end
  elseif here then
    log.error("journey %s failed: %s", tostring(j.campaign), tostring(ok and why or res))
    pan_back(j.edge, j.from_x)
  else
    -- The map already went away (a slots load drops the switch, fuse_proof).
    log.info("journey %s ended: %s", tostring(j.campaign), tostring(ok and why or res))
  end
end

-- TASK-531: our own One Kingdom set while we follow a host's session
-- (version_check keeps it from follow_host to restore_session), or nil.
local function own_joined()
  local vc = package.loaded["mod.net.version_check"]
  local own = type(vc) == "table" and vc._own_session or nil
  local joined = type(own) == "table" and own.joined or nil
  return type(joined) == "table" and joined or nil
end

-- The neighbour on side of the running game's map, if it is joined, and
-- false; or, TASK-531, if it was in our own One Kingdom but isn't in the
-- host's session we follow, and true (its fog stays shut). Else nil.
function M.live_neighbour(side)
  local game = rawget(_G, "KR_GAME") or "kr1"
  local sides = M.NEIGHBOURS[game]
  local campaign = sides and sides[side]
  if not campaign then return nil end
  local ok, fuse = pcall(require, "mod.coop.fuse")
  if not (ok and type(fuse) == "table") then return nil end
  local id = M.CAMPAIGNS[campaign].game
  if fuse.campaign_joined(id) == true then return campaign, false end
  local own = own_joined()
  if own and own[id] == true then return campaign, true end
  return nil
end

-- The host's display name for the closed line (never a Steam id), through
-- the shared name filter (TASK-563: bad UTF-8, control, invisible or bidi
-- characters give UNKNOWN_HOST), clipped by character with "...".
local function host_name()
  local t = package.loaded["mod.net.transport"]
  local ok, name = false, nil
  if type(t) == "table" and type(t.get_player_name) == "function" then
    ok, name = pcall(t.get_player_name, M.HOST_PID)
  end
  local s = ok and name_filter.sanitize(name, nil, M.MAX_HOST_NAME + 1)
  if not s then return M.UNKNOWN_HOST end
  local shown = name_filter.cut_chars(s, M.MAX_HOST_NAME)
  if shown ~= s then return shown .. "..." end
  return s
end

-- True when we follow a host whose session is a single game (set 0).
local function host_single_game()
  local ok, fuse = pcall(require, "mod.coop.fuse")
  if not ok or type(fuse) ~= "table" then return false end
  local is_on = fuse.is_one_kingdom
  return is_on() == false and own_joined() ~= nil
end

-- Opens or shuts edge e's fog, and shows the line over a shut one while
-- the host plays a single game. One info line per change, no name.
local function set_closed(e, closed)
  local line = closed and host_single_game() or false
  if line then
    local text = string.format(M.LINE_TEXT, host_name(), M.CAMPAIGNS.kr1.name)
    if e.line_label.text ~= text then e.line_label.text = text end
  end
  e.line_label.hidden = not line
  if (e.closed == true) == closed and (e.line_on == true) == line then return end
  e.closed, e.line_on = closed, line
  log.info("edge %s %s %s", tostring(e.campaign), e.side, closed and "closed" or "open")
  if line then log.info("FUSE NOTICE host single-game kr1") end
end

-- Attaches each joined neighbour's edge once its strip and the cloud are
-- made; nothing while they are made or if one failed. Every frame, each
-- attached edge follows the session (TASK-531).
local function live_attach(sm)
  for _, side in ipairs(M.SIDES) do
    local e = M._edges[side]
    if e then
      local campaign, closed = M.live_neighbour(side)
      set_closed(e, closed == true or campaign == nil)
    end
  end
  local strips = nil
  for _, side in ipairs(M.SIDES) do
    local campaign, closed = nil, nil
    if not M._edges[side] then campaign, closed = M.live_neighbour(side) end
    if campaign then
      strips = strips or require("mod.ui.fuse_strip")
      strips.request_cloud()
      -- One screen wide: the pan ends on the neighbour's map as the swap
      -- shows it. Its edge facing this map is the opposite side.
      strips.request(campaign, OPPOSITE[side], sm.map_view.size.y, sm.sw)
      local strip = strips.poll(campaign, OPPOSITE[side])
      local cloud = strips.poll_cloud()
      if strip and cloud then
        local e = M.attach(sm, { campaign = campaign, side = side, strip = strip,
          cloud = cloud, name = M.CAMPAIGNS[campaign].name, on_arrive = M.journey_arrive })
        if e then set_closed(e, closed) end
      end
    end
  end
end

--------------------------------------------------------------------------------
-- Autotest shots (--mp-fuse-edge-shots, mod/autotest/runner.lua): drive the
-- shot edge (the right one, onward along the chain, else the left) the way
-- a player's mouse does. Each returns false with no edge.
--------------------------------------------------------------------------------

-- The camera at the shot edge's end of the pan range.
function M.shot_view()
  local e = M._shot_edge
  if not e then return false end
  local mv = e.map_view
  mv.pos.x = e.side == "right" and e.screen_w - mv.size.x or 0
  e.hold = true
  return true
end

-- Hover on (true) or back to following the mouse (nil); step reads it
-- where it reads the mouse.
function M.shot_hover(on)
  if not M._shot_edge then return false end
  M._force_hover = on
  return true
end

-- The player's click while hovered; true when the pan started.
function M.shot_click()
  local e = M._shot_edge
  if not (e and e.state == "hover") then return false end
  e.view.on_click(e.view)
  M._force_hover = nil
  return e.state == "pan"
end

-- State of the shot edge, how far the hover is (0-1), how far the pan is
-- (0-1), and its campaign and side.
function M.shot_state()
  local e = M._shot_edge
  if not e then return nil end
  local pan = e.pan and e.pan.dur > 0 and math.min(e.pan.t / e.pan.dur, 1) or 0
  return e.state, e.part, pan, e.campaign, e.side
end

--------------------------------------------------------------------------------
-- Debug switch
--------------------------------------------------------------------------------

local DEBUG_MODES = { rest = true, hover = true, pan = true, loop = true }

function M.debug_mode(args)
  if type(args) ~= "table" then return false end
  for i, a in ipairs(args) do
    if a == M.DEBUG_FLAG then
      local m = args[i + 1]
      return DEBUG_MODES[m] and m or "live"
    end
  end
  return false
end

local function debug_attach(sm, mode)
  local strips = require("mod.ui.fuse_strip")
  strips.request_cloud()
  local cloud = strips.poll_cloud()
  if not cloud then return end
  local e = M.attach(sm, { campaign = "krf", name = "Frontiers", debug = true,
    cloud = cloud, on_arrive = function(c) log.info("on_arrive %s (stub)", c) end })
  if not e then return end
  local start_x = sm.sw - sm.map_view.size.x
  sm.map_view.pos.x = start_x   -- strip in full view
  M._driver = { t = 0, start_x = start_x }
  -- rest and loop start unhovered, hover and pan hovered, live follows the mouse
  local force = { rest = false, loop = false, hover = true, pan = true }
  M._force_hover = force[mode]
  log.info("debug %s", mode)
end

-- Loop mode: rest, hover, pan, arrive, back to the start, again.
local function drive(mode, dt)
  local e, d = M._shot_edge, M._driver
  if not (e and d) then return end
  d.t = d.t + dt
  if e.state == "arrive" and e.arrive_t >= M.DEBUG_HOLD.arrive then
    -- The stub swap is "done" (any mode, so a debug click never locks input).
    M.finish()
    e.map_view.pos.x = d.start_x
    if mode == "loop" then M._force_hover = false end
    d.t = 0
  elseif mode == "pan" and e.state == "hover" and e.part >= 1 then
    start_pan(e)
    e.pan.freeze_at = e.pan.dur / 2
  elseif mode == "loop" then
    if e.state == "rest" and d.t >= M.DEBUG_HOLD.rest then
      M._force_hover, d.t = true, 0
    elseif e.state == "hover" and d.t >= M.DEBUG_HOLD.hover then
      start_pan(e)
      d.t = 0
    end
  end
end

-- True while the world map owns the map screen (TASK-647): switched on
-- (lobby.update runs before world_map.update, so on a later visit the strips
-- are ready a frame before the world attaches) or attached.
function M.world_map_on()
  local ok, wm = pcall(require, "mod.coop.world_map")
  if not (ok and type(wm) == "table") then return false end
  local on_ok, on = pcall(function()
    return (wm.enabled and wm.enabled()) or (wm.active and wm.active())
  end)
  return on_ok and on == true
end

local function update(dt)
  if M._debug == nil then M._debug = M.debug_mode(rawget(_G, "arg")) end
  poll_journey()
  local sm = rawget(_G, "screen_map")
  local win = sm and sm.window
  if M._window and M._window ~= win then
    -- The window destroyed the views.
    M._edges, M._window, M._active, M._shot_edge, M._driver = {}, nil, nil, nil, nil
  end
  if not win or not sm.map_view then return end
  if M.world_map_on() then
    -- TASK-647: the neighbours are part of the world; an edge would fight
    -- the world camera over the map's pos, size and anchor.
    if not M._world_told then
      M._world_told = true
      log.info("world map on: no edges")
    end
    return
  end
  if M._debug then
    if not M._edges.right then debug_attach(sm, M._debug) end
    drive(M._debug, dt or 0)
  else
    live_attach(sm)
  end
end

-- Called every frame from lobby.update: the debug switch, or the live edges
-- in a One Kingdom.
-- Never throws; the first error is logged once.
function M.update(dt)
  local ok, err = pcall(update, dt)
  if not ok and not M._update_failed then
    M._update_failed = true
    log.error("update failed: %s", tostring(err))
  end
end

return M
