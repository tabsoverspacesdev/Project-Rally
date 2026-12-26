-- The One Kingdom world map on the game's own map screen.
--
-- The live game's MapView moves into a world view at its layout position and
-- scale, so its image, flags, decorations, animations and click areas move
-- with it (KUI draws children scaled and inverts the same transform for
-- clicks). The other games' maps are whole images placed by the same layout.
-- Under them: the fill layer, plain sea until the launcher's cache is read.
-- In a One Kingdom session only the maps and one marker per level show, and
-- every area but the live game's is darkened under distant clouds
-- (world_dark.lua; a click on a dark game asks to go there). Not drawn when
-- the launcher's fill is missing.
--
-- Camera: world_view.pos = -cam. It stays in the world box. Under the v 4
-- unified world (world_cache.unified(): its art fills all four corners) it
-- goes anywhere in it; else, while the view reaches above KR1's bottom edge,
-- its left side stays at or right of KR1's left edge, so the strip west of
-- KR1 is never on screen. It moves by the cursor alone (step): EDGE px bands
-- on all four window edges, the corners both ways, faster the deeper in.
-- The game's own scroll hotspots (screen_map.lua:314-346) move nothing:
-- MapView's own x move is suppressed and its scrolling_dir never read.
--
-- Each player's own: nothing here is sent or synced.
-- On in every One Kingdom and with --mp-world-map; off in plain co-op and
-- with --mp-no-world-map (or --mp-world-map=0). fuse_edge stands aside.

local M = {}

local log = require("mod.logger").get("WORLD_MAP")
local flags = require("mod.coop.world_flags")
local cache = require("mod.coop.world_cache")
local dark = require("mod.ui.world_dark")

M.FLAG = "--mp-world-map"
-- Either opt-out turns the world map off, in a One Kingdom too, and wins
-- over M.FLAG.
M.FLAG_OFF = { ["--mp-no-world-map"] = true, ["--mp-world-map=0"] = true }

-- Native layout (3396 x 3396). World units = KR1 map pixels; x, y = a map's top-left corner, s = multiply that map's own units
-- by this: all three games at 1:1.
M.LAYOUT = {
  kr1 = { x = 0, y = 0, s = 1 },
  krf = { x = 1014, y = 660, s = 1 },
  kro = { x = -462, y = 2316, s = 1 },
}
M.MAP_W, M.MAP_H = 1920, 1080    -- each map in its own units (1 unit = 1 fullhd px)
M.WORLD = { x = -462, y = 0, w = 3396, h = 3396 }
M.NEVER_ON_SCREEN = { x = -462, y = 0, w = 462, h = 1080 }
M.COMING_SOON = { x = 1920, y = 0, w = 1014, h = 660 }
M.KR1_BOTTOM = 1080              -- above this the view keeps x >= KR1_LEFT
M.KR1_LEFT = 0
M.ORDER = { "kro", "kr1", "krf" }   -- bottom to top: KRF is drawn over KR1
M.CAMPAIGN_OF = { kr1 = "kr1", kr2 = "krf", kr3 = "kro" }   -- KR_GAME -> map

M.EDGE = 72                      -- window px of each edge band (the window's own units)
-- px/s at the very edge; 0 at the band's inner side (edge_pan_dir's k scales it).
M.EDGE_PAN_SPEED = 1440
-- s of one frame's pan at most: a hitch frame (a GC burst, a tile upload)
-- moves the camera no farther than a 10 fps frame would, never a jump.
M.PAN_DT_MAX = 0.1
-- A click on another game's area glides the camera onto that game's map, so
-- the player sees the click land. FRAME_MIN is the floor the glide
-- meets whenever the view is that large (all of a map at 16:9); a smaller
-- view shows the most it can, centred.
M.FRAME_MIN = 0.85
M.GLIDE_S = 0.45                 -- s of the click's glide (ease-out cubic)
M.GLIDE_EPS = 0.5                -- world units: a framing this near is no glide
-- No HUD button stops the edge pan: every band pans, clicks stay KUI's own.
M.SEA = { 88, 170, 166, 255 }    -- plain sea (design spec 5), Love 0.10.2 colours 0-255
-- A game's area when this player cannot play it here and
-- the launcher's fill doesn't cover it: opaque plain sea. world_dark darkens
-- every absent game's cells, this box included, so it ends as the dark sea.
M.GREY = { 88, 170, 166, 255 }
-- The v3 fill's view pool (world_cache, 4x4 grid of 512 art tiles): one view
-- per grid cell after the LOD's, made once per map screen and never removed.
M.FILL_SLOTS = 16
M.ARRIVE_S = 0.4                 -- s of a seamless arrival (world_dark.arrive 0 -> 1)
M.HOME_KEY = { krf = "kr2", kro = "kr3" }   -- fuse.lua set keys
M.EXE_FINDER = { krf = "frontiers_exe_path", kro = "origins_exe_path" }   -- xgame.lua
-- Low-2 GB: in the 2026 KR1 exe only kr1-desktop
-- data/map_data.lua's map_animations and map_decos name this group's frames,
-- and screen_map.lua puts every one in the ma_* layers bare_live hides. Its
-- pages but the clouds' (world_dark: `cloud`, page 1) and any a shown view
-- uses go back to image_db's own deferred form ({ [4] = file, [5] = dir },
-- image_db.lua:423 / :651): no view keeps them, any later I:i reads it again.
M.ANIM_GROUP = "screen_map_animations"
M.ANIM_DROP = { kr1 = true }     -- KRF/KRO map_data not checked: kept
M.ANIM_GC_STEP = 200             -- KB of GC work a frame after the drop
M.ANIM_GC_CYCLES = 2             -- cycle ends (the first may predate the drop)
M.ANIM_GC_MAX = 3000             -- steps at most, then the line goes out anyway

local RANK = {}
for i, g in ipairs(M.ORDER) do RANK[g] = i end

--------------------------------------------------------------------------------
-- Pure parts
--------------------------------------------------------------------------------

-- World position of point (px, py) on game's own map.
function M.to_world(game, px, py)
  local l = M.LAYOUT[game]
  if not l then return nil end
  return l.x + l.s * px, l.y + l.s * py
end

-- Position and scale of game's map inside host's frame (host nil = world).
function M.place_in(game, host)
  local g = M.LAYOUT[game]
  if not g then return nil end
  local h = host and M.LAYOUT[host]
  if host and not h then return nil end
  if not h then return g.x, g.y, g.s end
  return (g.x - h.x) / h.s, (g.y - h.y) / h.s, g.s / h.s
end

-- True when game's map is drawn above host's (Frontiers over KR1).
function M.above(game, host)
  return (RANK[game] or 0) > (RANK[host] or 0)
end

-- True when the view (top-left cx, cy, size vw x vh) overlaps the strip.
function M.shows_never(cx, cy, vw, vh)
  local r = M.NEVER_ON_SCREEN
  return cx < r.x + r.w and cx + vw > r.x and cy < r.y + r.h and cy + vh > r.y
end

local function clamp(x, lo, hi)
  if hi < lo then return lo end
  if x < lo then return lo end
  if x > hi then return hi end
  return x
end

-- The camera's top-left, kept in the world box. full_world (the v 4
-- unified world): nothing more. Else off the west strip: while
-- cy < KR1_BOTTOM, cx >= KR1_LEFT. A spot breaking that L-shape is pushed
-- the shorter way (right, or down below KR1); a tie goes right.
function M.clamp_camera(cx, cy, vw, vh, full_world)
  local w = M.WORLD
  cx = clamp(cx, w.x, w.x + w.w - vw)
  cy = clamp(cy, w.y, w.y + w.h - vh)
  if not full_world and cy < M.KR1_BOTTOM and cx < M.KR1_LEFT then
    if M.KR1_LEFT - cx <= M.KR1_BOTTOM - cy or M.KR1_BOTTOM > w.y + w.h - vh then
      cx = M.KR1_LEFT
    else
      cy = M.KR1_BOTTOM
    end
  end
  return cx, cy
end

-- The camera centred on world (wx, wy), clamped.
function M.centre_on(wx, wy, vw, vh, full_world)
  return M.clamp_camera(wx - vw / 2, wy - vh / 2, vw, vh, full_world)
end

-- The share (0..1) of game's map inside the view (top-left cx, cy, size
-- vw x vh): the overlap's area over the map's. 0 for an unknown game.
function M.visible_fraction(game, cx, cy, vw, vh)
  local l = M.LAYOUT[game]
  if not l then return 0 end
  local mw, mh = l.s * M.MAP_W, l.s * M.MAP_H
  local ow = math.min(cx + vw, l.x + mw) - math.max(cx, l.x)
  local oh = math.min(cy + vh, l.y + mh) - math.max(cy, l.y)
  if ow <= 0 or oh <= 0 then return 0 end
  return ow * oh / (mw * mh)
end

-- One axis of frame_on: a view as long as the map or longer keeps all of it
-- in, as near to c as it can; a shorter one is centred on it.
local function frame_axis(c, lo, len, view)
  if view >= len then return clamp(c, lo + len - view, lo) end
  return lo + (len - view) / 2
end

-- The camera top-left nearest (cx, cy) showing the most of game's map
-- all of it when the view is that large, else centred on it;
-- then clamp_camera (every map lies in the world box). nil: unknown game.
function M.frame_on(game, cx, cy, vw, vh, full_world)
  local l = M.LAYOUT[game]
  if not l then return nil end
  local x = frame_axis(cx, l.x, l.s * M.MAP_W, vw)
  local y = frame_axis(cy, l.y, l.s * M.MAP_H, vh)
  return M.clamp_camera(x, y, vw, vh, full_world)
end

-- How deep (0..1) a cursor d px from an edge is in that edge's band.
local function band_depth(d)
  local e = M.EDGE
  if d >= e then return 0 end
  if d <= 0 then return 1 end
  return (e - d) / e
end

-- The edge pan for a cursor at (mx, my) in a sw x sh window (its own
-- units): kx, ky in -1..1, the camera's way (-1 left / up), each the
-- cursor's depth in its band, a corner both at once, the pair no longer
-- than 1 (a diagonal no faster than an edge). 0, 0 mid-window or off the
-- window. Over a HUD button too: no rect is cut out.
function M.edge_pan_dir(mx, my, sw, sh)
  if type(mx) ~= "number" or type(my) ~= "number" then return 0, 0 end
  if not (mx >= 0 and mx <= sw and my >= 0 and my <= sh) then return 0, 0 end   -- NaN too
  local kx = band_depth(sw - mx) - band_depth(mx)
  local ky = band_depth(sh - my) - band_depth(my)
  local len = math.sqrt(kx * kx + ky * ky)
  if len > 1 then kx, ky = kx / len, ky / len end
  return kx, ky
end

-- The camera after dt s of edge pan kx, ky (edge_pan_dir), clamped.
function M.edge_pan(cx, cy, kx, ky, dt, vw, vh, full_world)
  local d = M.EDGE_PAN_SPEED * dt
  return M.clamp_camera(cx + kx * d, cy + ky * d, vw, vh, full_world)
end

-- Point (x, y) in view's own frame carried up to top's frame by KUI's draw
-- transform (kui.lua:896 translate pos, :740-742 scale and -anchor). nil
-- when view is not under top.
function M.up_to(view, top, x, y)
  local v = view
  while v and v ~= top do
    x = v.pos.x + v.scale.x * (x - v.anchor.x)
    y = v.pos.y + v.scale.y * (y - v.anchor.y)
    v = v.parent
  end
  if v ~= top then return nil end
  return x, y
end

-- How far (in game's own map px) world point (wx, wy) is from where map
-- point (px, py) sits on that map's image, whose corner is at (cx, cy).
function M.offset(game, cx, cy, wx, wy, px, py)
  local s = M.LAYOUT[game].s
  local dx, dy = (wx - cx) / s - px, (wy - cy) / s - py
  return math.sqrt(dx * dx + dy * dy)
end

--------------------------------------------------------------------------------
-- Live state
--------------------------------------------------------------------------------

M._cli = nil         -- the command line's say, read once: "on", "off" or "auto"
M._win = nil         -- the screen_map window we attached to
M._world = nil       -- our world view in it
M._map = nil         -- the live MapView
M._live = nil        -- its campaign (kr1 / krf / kro)
M._sm = nil
M._cam = nil         -- {x, y}, kept across map screens
M._pan_x, M._pan_y = 0, 0   -- the edge pan of the last camera step (edge_pan_dir)
M._driven = nil      -- autotest: {x, y} read as a focused cursor (drive_mouse)
M.fill_slot = nil    -- KView under every map (lane B: fill tiles)
M.top_slot = nil     -- KView over every map and flag (lane B: "Coming soon")
M._placed = {}       -- campaign -> view of a non-live map, false if refused
M._flags = {}        -- campaign -> its flags group (world_flags), false if not drawn
M._lift = nil        -- the live map's dots and flags above every map image
M._bare = nil        -- true once bare_live hid something on this map screen
M._grey = {}         -- campaign -> its grey view on this map screen (attach)
M._absent = {}       -- campaign -> why it can't be played here (none of its art is read)
M._fill = {}         -- the launcher's fill tiles on this map screen (place_fill)
M._fill_told = nil   -- true once this map visit's fill line is out
M._force_nocache = false   -- test only (world_shot_op): the cache reads as failed

-- Test only: show the missing-cache look (plain sea, no dark areas). Turned
-- on after the map attached (the cache may have mounted tiles already): the
-- tiles go, the fill line is told again as plain sea, and the cache is not
-- stepped (update), so nothing is read again.
function M.set_force_nocache(on)
  M._force_nocache = on == true
  if not M._force_nocache then return end
  for _, view in ipairs(M._fill or {}) do view.image, view.hidden = nil, true end
  if type(cache.release) == "function" then pcall(cache.release) end
  M._fill_told = nil
end

-- True when the command line asks for the missing-cache look from the start
-- (--mp-world-shot-variant nocache), read at attach: set_force_nocache from
-- the shot op comes a second too late for the first frames.
local function cli_nocache()
  local args = rawget(_G, "arg")
  if type(args) ~= "table" then return false end
  for i, a in ipairs(args) do
    if a == "--mp-world-shot-variant" then return args[i + 1] == "nocache" end
  end
  return false
end

local FORCED_WHY = "forced no cache (test)"
M._told = {}         -- once-per-process log keys
M._min_x_above = nil -- smallest camera x while the view reaches above KR1_BOTTOM
M._dark = nil        -- world_dark's layer view while it is drawn on this map screen
M._trip = nil        -- the game a dark-area click asked for, until its switch ends
M._arrive_k = nil    -- a seamless arrival's k (0..1) while it runs
M._anim = nil        -- { gc, steps, cycles, ... } once drop_anims ran on this map screen
M._glide = nil       -- a click's camera glide (frame_click): { game, x0, y0, x1, y1, k }

local function vector()
  -- Not the global v: image_db leaks a table named v.
  return require("klua.vector").v
end

local function once(key, fmt, ...)
  if M._told[key] then return end
  M._told[key] = true
  log.info(fmt, ...)
end

local function pass_clicks(view)
  view.propagate_on_click, view.propagate_on_down, view.propagate_on_up = true, true, true
end

-- The running world_move move when it takes the seamless route (the v 4
-- world drawn through the swap, no clouds), else nil.
local function seamless_move()
  local mv = package.loaded["mod.coop.world_move"]
  local m = type(mv) == "table" and mv.move or nil
  if type(m) == "table" and m.route == "seamless" then return m end
  return nil
end

-- On by default in a One Kingdom, off in plain co-op. Only the command line
-- is cached; the session is asked on every call, since fuse joins after
-- boot (fuse_boot, --mp-fuse) and a cached false would keep it off for good.
function M.enabled()
  if M._cli == nil then
    local say = "auto"
    local args = rawget(_G, "arg")
    if type(args) == "table" then
      for _, a in ipairs(args) do
        if M.FLAG_OFF[a] then
          say = "off"
          break
        end
        if a == M.FLAG then say = "on" end
      end
    end
    M._cli = say
  end
  if M._cli == "off" then return false end
  if M._cli == "on" then return true end
  local fuse = package.loaded["mod.coop.fuse"]
  return type(fuse) == "table" and type(fuse.is_one_kingdom) == "function"
    and fuse.is_one_kingdom() == true
end

-- True while the world map is on this map screen (lane B: fuse_edge builds
-- no edges then).
function M.active()
  return M._world ~= nil
end

-- Camera top-left and view size in world units (after the clamp), or nil.
function M.camera()
  if not (M._cam and M._sm) then return nil end
  return M._cam.x, M._cam.y, M._sm.sw, M._sm.sh
end
M.view_rect = M.camera   -- lane B's name for it (design spec 4)

-- The camera as world_move's seamless draw needs it (world_cache
-- draw_seamless): { x, y } its top-left, scale the window's (screen px per
-- world unit), w, h the view (world units), ox, oy the window's origin
-- (screen px), under the plain sea; nil off the map.
function M.screen_view()
  local sm = M._sm
  local win = sm and sm.window
  if not (M._cam and win and win.scale) then return nil end
  local o = win.origin or { x = 0, y = 0 }
  return { x = M._cam.x, y = M._cam.y, scale = win.scale.x, w = sm.sw, h = sm.sh,
    ox = o.x, oy = o.y, under = M.SEA }
end

-- True while the world is the v4 one: the other games are in the tiles, their
-- whole maps and markers are not read (place_others), so none is placed.
function M.unified()
  return type(cache.unified) == "function" and cache.unified() == true
end

-- True during a cloud move; no move exists yet.
function M.moving()
  return false
end

-- True while a dark-area click's switch runs or the seamless arrival
-- after it (autotest: the next click waits for both).
function M.busy()
  return M._trip ~= nil or M._arrive_k ~= nil
end

-- True under the v 4 unified world: the camera's whole box (clamp_camera).
local function full_world()
  return type(cache.unified) == "function" and cache.unified() == true
end

local function apply_camera()
  local w, cam = M._world, M._cam
  w.pos.x, w.pos.y = -cam.x, -cam.y
  if cam.y < M.KR1_BOTTOM then
    M._min_x_above = math.min(M._min_x_above or cam.x, cam.x)
  end
end

-- Autotest and shots: the camera centred on world (wx, wy). It ends a
-- click's glide (world_move's cloud ease writes the camera here too).
function M.look_at(wx, wy)
  if not M._world then return false end
  M._glide = nil
  M._cam.x, M._cam.y = M.centre_on(wx, wy, M._sm.sw, M._sm.sh, full_world())
  apply_camera()
  return true
end

local DRIVEN = { x = 0, y = 0 }   -- drive_mouse's one point, reused

-- Autotest (--mp-world-traverse): the edge pan reads window point (x, y)
-- (the window's own units) as a cursor with the mouse focus; nil gives the
-- real mouse back. Popups, HUD buttons and moves still stop it.
function M.drive_mouse(x, y)
  if type(x) == "number" and type(y) == "number" then
    DRIVEN.x, DRIVEN.y = x, y   -- no table per driven frame
    M._driven = DRIVEN
  else
    M._driven = nil
  end
end

local function place_live()
  local mv, l = M._map, M.LAYOUT[M._live]
  mv.pos.x, mv.pos.y = l.x, l.y
  mv.scale.x, mv.scale.y = l.s, l.s
  mv.anchor.x, mv.anchor.y = 0, 0
  local lift = M._lift
  if lift then
    lift.pos.x, lift.pos.y = l.x, l.y
    lift.scale.x, lift.scale.y = l.s, l.s
  end
end

local DECO_LAYERS = { "ma_under_layer", "ma_mid_layer", "ma_over_layer" }

local function corner_off(game, cx, cy)
  local l = M.LAYOUT[game]
  if not cx then return math.huge end
  return math.sqrt((cx - l.x) ^ 2 + (cy - l.y) ^ 2) / l.s
end

-- The same for the map's far (bottom-right) corner at world (fx, fy).
local function far_off(game, fx, fy)
  if not fx then return math.huge end
  local wx, wy = M.to_world(game, M.MAP_W, M.MAP_H)
  return math.sqrt((fx - wx) ^ 2 + (fy - wy) ^ 2) / M.LAYOUT[game].s
end

-- The alignment check on the live map: every flag
-- (screen_map.lua:1569 places them at flag.pos in flags_layer), road dot
-- (points_layer, :1543-1561) and decoration (ma_*_layer children), carried
-- through the real view chain, against its own map image's corner; and the
-- corner against the layout. One WORLD ALIGN line. Returns the counts and
-- the largest offset in map px.
function M.align_live()
  local sm, mv, world, game = M._sm, M._map, M._world, M._live
  if not (mv and world) then return nil end
  local cx, cy = M.up_to(mv, world, 0, 0)
  local worst = corner_off(game, cx, cy)
  local function check(layer, px, py)
    local wx, wy = M.up_to(layer, world, px, py)
    local o = (wx and cx) and M.offset(game, cx, cy, wx, wy, px, py) or math.huge
    if o > worst then worst = o end
  end
  local mp = sm.map_points or {}
  local nf, nd, nc = 0, 0, 0
  for _, f in ipairs(mp.flags or {}) do
    if f.pos then check(mv.flags_layer, f.pos.x, f.pos.y); nf = nf + 1 end
  end
  for _, lv in pairs(mp.points or {}) do   -- screen_map.lua:221-236: [level] = {{pos, water}}
    for _, p in ipairs(lv) do
      if p.pos then check(mv.points_layer, p.pos.x, p.pos.y); nd = nd + 1 end
    end
  end
  for _, name in ipairs(DECO_LAYERS) do
    local layer = mv[name]
    for _, c in ipairs(layer and layer.children or {}) do
      check(layer, c.pos.x, c.pos.y)
      nc = nc + 1
    end
  end
  log.info("WORLD ALIGN %s: %d flags, %d dots, %d decorations, max offset %.2f px",
    game, nf, nd, nc, worst)
  return nf, nd, nc, worst
end

-- The newest flag's world position, as MapView:initialize picks it
-- (screen_map.lua:1133-1134).
local function newest_flag(sm)
  local ud, un = sm.user_data, sm.unlock_data
  local idx = un and un.new_level or (ud and ud.levels and #ud.levels)
  local flags = sm.map_points and sm.map_points.flags
  local f = flags and idx and flags[idx]
  if not (f and f.pos) then return nil end
  return M.to_world(M._live, f.pos.x, f.pos.y)
end

local function first_camera(sm)
  local vw, vh, full = sm.sw, sm.sh, full_world()
  local fx, fy = newest_flag(sm)
  local cam = M._cam
  if not cam then
    local l = M.LAYOUT[M._live]
    fx = fx or l.x + l.s * M.MAP_W / 2
    fy = fy or l.y + l.s * M.MAP_H / 2
    cam = {}
    cam.x, cam.y = M.centre_on(fx, fy, vw, vh, full)
  elseif seamless_move() then
    -- A seamless move: the camera stays where the player clicked.
    cam.x, cam.y = M.clamp_camera(cam.x, cam.y, vw, vh, full)
  elseif fx and (fx < cam.x or fx > cam.x + vw or fy < cam.y or fy > cam.y + vh) then
    -- The game's rule: scroll only when the newest flag is out of view.
    cam.x, cam.y = M.centre_on(fx, fy, vw, vh, full)
  else
    cam.x, cam.y = M.clamp_camera(cam.x, cam.y, vw, vh, full)
  end
  M._cam = cam
end

-- The HUD rects that stop the edge pan on this map screen (the autotest's
-- edge probes miss them): none, a fresh empty list.
function M.hud_rects()
  return {}
end

-- True in a One Kingdom session (fuse.lua's is_one_kingdom).
local function one_kingdom()
  local ok, fuse = pcall(require, "mod.coop.fuse")
  return ok and type(fuse) == "table" and fuse.is_one_kingdom() == true
end

-- True when game's exe is on this PC: xgame's own finder for the sibling
-- exe (xgame.lua:311-317) and the same open test its mount uses (:321-330),
-- never the map image read (a failed image read must not grey a game).
function M.installed(game)
  if game == "kr1" then return true end
  local finder = M.EXE_FINDER[game]
  local ok, res = pcall(function()
    local x = require("mod.content.xgame")
    local fs = rawget(_G, "love").filesystem
    local dir = fs.isFused() and fs.getSourceBaseDirectory() or nil
    local path = x[finder](dir)
    local f = path and io.open(path, "rb")
    if f then f:close() end
    return f ~= nil
  end)
  return ok and res == true
end

-- Why game's area is grey on the One Kingdom map, or nil: not installed,
-- or installed but not in this session's set (its levels cannot be played
-- here, command_exec.lua:4065). The live game and KR1 never are.
local function grey_reason(game, live)
  if game == live or game == "kr1" then return nil end
  if not M.installed(game) then return "not installed" end
  local ok, fuse = pcall(require, "mod.coop.fuse")
  local key = M.HOME_KEY[game]
  if not (ok and type(fuse) == "table" and fuse.campaign_joined(key) == true) then
    return "not in this session"
  end
  return nil
end

-- True when the launcher's fill shows game's realm itself (world_cache v 4,
-- its key the absent one): no grey box goes over it.
local function covered(game)
  local ok, yes = pcall(function()
    return type(cache.covers) == "function" and cache.covers(game) == true
  end)
  return ok and yes == true
end

-- A grey box over a realm the fill turned out to cover (the index is read
-- after attach) goes, so the fill's art shows there and its tiles load; the
-- realm stays absent (none of its game's art, markers or travel).
local function drop_covered_greys()
  for _, g in ipairs(M.ORDER) do
    local view = M._grey[g]
    if view and covered(g) then
      view.hidden = true
      if view.parent then view.parent:remove_child(view) end
      M._grey[g] = nil
      log.info("grey %s: box off, the fill covers it", g)
    end
  end
end

-- One flat grey view over game's layout rectangle in the fill slot: every
-- map image (any one's in the overlap too) draws over it, clicks pass through.
local function add_grey(fill, game)
  local KView, v = rawget(_G, "KView"), vector()
  local l = M.LAYOUT[game]
  local g = KView:new(v(l.s * M.MAP_W, l.s * M.MAP_H))
  g.pos = v(l.x, l.y)
  g.colors.background = { M.GREY[1], M.GREY[2], M.GREY[3], M.GREY[4] }
  pass_clicks(g)
  fill:add_child(g)
  return g
end

-- True while a move between games runs (any phase).
local function move_runs()
  local mv = package.loaded["mod.coop.world_move"]
  return type(mv) == "table" and mv.move ~= nil
end

-- The click's glide onto game's map, from the camera now to
-- frame_on's over GLIDE_S of frame time (step). One WORLD FRAME line with
-- the map's share in view before and after. False: no camera, or the map
-- is already framed (no glide).
function M.frame_click(game)
  local cam, sm = M._cam, M._sm
  if not (cam and sm and M.LAYOUT[game]) then return false end
  local vw, vh = sm.sw, sm.sh
  local x1, y1 = M.frame_on(game, cam.x, cam.y, vw, vh, full_world())
  local before = M.visible_fraction(game, cam.x, cam.y, vw, vh)
  local after = M.visible_fraction(game, x1, y1, vw, vh)
  local glide = math.max(math.abs(x1 - cam.x), math.abs(y1 - cam.y)) > M.GLIDE_EPS
  log.info("WORLD FRAME %s: %.0f%% in view at the click, %.0f%% after%s"
    .. " (cam %.0f,%.0f -> %.0f,%.0f)", game, before * 100, after * 100,
    after < M.FRAME_MIN and " (the most this view shows)" or "", cam.x, cam.y, x1, y1)
  if not glide then
    M._glide = nil
    return false
  end
  M._glide = { game = game, x0 = cam.x, y0 = cam.y, x1 = x1, y1 = y1, k = 0 }
  return true
end

-- One frame (d s) of the glide, ease-out cubic: true while it drives the
-- camera (the edge pan waits; the click's cursor is often in a band). The
-- cloud route's move eases the camera itself (world_move): no glide then.
function M.glide_step(d)
  local g = M._glide
  if not (g and M._cam) then return false end
  if move_runs() and not seamless_move() then
    M._glide = nil
    return false
  end
  g.k = math.min(1, g.k + d / M.GLIDE_S)
  local e = 1 - (1 - g.k) ^ 3
  M._cam.x, M._cam.y = g.x0 + (g.x1 - g.x0) * e, g.y0 + (g.y1 - g.y0) * e
  if g.k >= 1 then M._glide = nil end
  return true
end

-- world_move at a seamless move's go: the glide ends on its target now, so
-- the go's camera (and the new map's, first_camera keeps it) is the framed
-- one. True when a glide ran.
function M.settle_glide()
  local g = M._glide
  if not (g and M._cam) then return false end
  M._glide = nil
  M._cam.x, M._cam.y = g.x1, g.y1
  if M._world then apply_camera() end
  return true
end

-- The glide's end camera (top-left) and the view size, or nil.
function M.glide_target()
  local g, sm = M._glide, M._sm
  if not (g and sm) then return nil end
  return g.x1, g.y1, sm.sw, sm.sh
end

function M.gliding()
  return M._glide ~= nil
end

-- A click on a dark game's area (world_dark): the request a marker's click
-- makes (world_flags.travel, fuse_journey.request), with no level to open.
-- Only a game in this session is dark (grey_reason greys the rest).
-- The camera glides onto that game's map first, on every click.
local function travel_to(game)
  M.frame_click(game)
  local ok, journey = pcall(require, "mod.coop.fuse_journey")
  if not (ok and type(journey) == "table") then return end
  local res, why = journey.request(game)
  if res then
    M._trip = game   -- trip_step polls it until the switch ends
    log.info("WORLD TRIP %s: asked from %s (its dark area)", game, tostring(rawget(_G, "KR_GAME")))
    -- Its fog lifts as the move starts (world_dark's, once it has one).
    if type(dark.uncover) == "function" then
      local ok, on = pcall(dark.uncover, game)
      if ok and on == true then M._uncovered = game end
    end
  else
    log.info("WORLD TRIP %s: asked, no travel: %s", game, tostring(why))
  end
end
-- Autotest (--mp-world-traverse): the click world_dark gives a dark area.
M.click_realm = travel_to

-- A realm uncovered by a click whose trip ended on this same map (refused
-- later, or failed: no move runs and no switch is pending): its fog closes
-- again (world_dark.uncover(nil)). A trip that arrives leaves this window.
local function uncover_off()
  if not M._uncovered or move_runs() then return end
  local proof = package.loaded["mod.coop.fuse_proof"]
  if type(proof) == "table" and proof.pending ~= nil then return end
  log.info("WORLD TRIP %s: no move on this map, its fog closes again", M._uncovered)
  M._uncovered = nil
  pcall(dark.uncover, nil)
end

-- A dark-area click's switch (M._trip) until fuse_proof says the new map
-- shows or the switch ended (fuse_journey.poll, as world_flags.step_trip
-- for a marker): map_shown clears fuse_proof.pending, which refuses every
-- later request while set.
local function trip_step()
  local game = M._trip
  if not game then return end
  local ok, journey = pcall(require, "mod.coop.fuse_journey")
  if not (ok and type(journey) == "table" and type(journey.poll) == "function") then return end
  local ok2, res, why = pcall(journey.poll)
  if ok2 and res == false then return end
  M._trip = nil
  if ok2 and res then
    log.info("WORLD TRIP %s: shown", game)
  elseif ok2 and why == "no switch running" then
    -- Another poller (command_exec's host start, the runner) took its end.
    log.info("WORLD TRIP %s: ended, its switch already ended elsewhere", game)
  else
    log.info("WORLD TRIP %s: ended, no map shown: %s", game, tostring(ok2 and why or res))
  end
end

-- The seamless arrival (world_dark attached with arriving and seamless):
-- dark.arrive(k), k 0 -> 1 over ARRIVE_S of frame time, then nil.
local function arrive_step(dt)
  local k = M._arrive_k
  if not k then return end
  k = math.min(1, k + ((type(dt) == "number" and dt > 0) and dt or 0) / M.ARRIVE_S)
  pcall(dark.arrive, k)
  M._arrive_k = k < 1 and k or nil
end

-- The dark layer over the world view (over the other games' markers:
-- dimmed, not clickable), under the lift it raises (the live markers stay
-- bright and open their level). grey: campaign -> its grey view. On a
-- seamless move's new map it starts where the uncover ended (arriving,
-- seamless) and arrive_step brings it to rest. The mouse hover is
-- world_dark's own (its cell test, the click's).
-- No `never` strip (it left sharp slices at world x = 0 and y = 1080, a step
-- of exactly DARK): the unified world shows the
-- strip west of KR1, and world_dark keeps a never box a hard hole (alpha 0,
-- no feather). Without it the strip is dark sea under KR1's own feather.
-- Not tied to full_world(): the cache index is read after attach on every
-- visit, and off the unified world the clamp keeps the strip off screen.
local function dark_on(world, live, grey, absent)
  local g, a = {}, {}
  for game in pairs(grey) do g[game] = true end
  for game, why in pairs(absent or {}) do a[game] = why end
  local arriving = seamless_move() ~= nil or nil
  local ok = dark.attach(world, { live = live, layout = M.LAYOUT, order = M.ORDER,
    map_w = M.MAP_W, map_h = M.MAP_H, world = M.WORLD, coming_soon = M.COMING_SOON,
    grey = g, absent = a, on_travel = travel_to, lift = M._lift,
    arriving = arriving, seamless = arriving })
  if ok then
    M._dark = dark.layer()
    M._arrive_k = arriving and 0 or nil
  end
end

-- The launcher's fill is missing (world_cache failed): no dark layer.
local function dark_off(why)
  local layer = M._dark
  if not layer then return end
  dark.detach()
  if layer.parent then layer.parent:remove_child(layer) end
  M._dark = nil
  log.info("dark areas off: plain sea (%s)", tostring(why))
end

-- The cursor in win's own units (0..sw, 0..sh), or nil: no mouse (a
-- headless run). KWindow:get_mouse_position (kui.lua:1223) is
-- love.mouse.getPosition less win.origin; the autotest's override there
-- parks it off the window. On a known screen, a spot off it is nil and a
-- pillar or letter box bar (clamp_window_aspect's origin) is the window's
-- edge; else a spot off the window stays off it (no pan).
local NO_ORIGIN = { x = 0, y = 0 }

local function cursor_in(win, sw, sh)
  if M._driven then return M._driven.x, M._driven.y end
  local love = rawget(_G, "love")
  local mouse = type(love) == "table" and love.mouse or nil
  local o = win.origin or NO_ORIGIN
  local x, y
  if type(win.get_mouse_position) == "function" then
    x, y = win:get_mouse_position()
  elseif type(mouse) == "table" and type(mouse.getPosition) == "function" then
    x, y = mouse.getPosition()
    if type(x) == "number" and type(y) == "number" then x, y = x - o.x, y - o.y end
  end
  if type(x) ~= "number" or type(y) ~= "number" then return nil end
  local s = win.scale and win.scale.x
  if type(s) ~= "number" or s <= 0 then s = 1 end
  local g = type(love) == "table" and love.graphics or nil
  if not (type(g) == "table" and type(g.getWidth) == "function"
      and type(g.getHeight) == "function") then
    return x / s, y / s
  end
  local rx, ry = x + o.x, y + o.y   -- screen px
  if not (rx >= 0 and ry >= 0 and rx < g.getWidth() and ry < g.getHeight()) then return nil end
  return clamp(x / s, 0, sw), clamp(y / s, 0, sh)
end

-- Why the edge pan stops now, or nil: the window without the mouse focus,
-- a move between games (world_move), a popup, hero room, upgrades,
-- options, level panel or the lobby (fuse_edge.popup_open's list), or the
-- mod's shop modal (shop_pages.is_open; read only when loaded).
local function pan_blocked(sm)
  local love = rawget(_G, "love")
  local w = type(love) == "table" and love.window or nil
  if not M._driven and type(w) == "table" and type(w.hasMouseFocus) == "function"
      and not w.hasMouseFocus() then
    return "unfocused"
  end
  if move_runs() then return "move" end
  local ok, fe = pcall(require, "mod.ui.fuse_edge")
  if ok and type(fe) == "table" and type(fe.popup_open) == "function" then
    local ok2, open = pcall(fe.popup_open, sm)
    if ok2 and open == true then return "popup" end
  end
  local shop = package.loaded["mod.ui.shop_pages"]
  if type(shop) == "table" and type(shop.is_open) == "function" then
    local ok3, up = pcall(shop.is_open)
    if ok3 and up == true then return "shop" end
  end
  return nil
end

-- Each frame (the world view's update): the camera by the cursor's edge
-- pan (the one source; MapView's scrolling_dir is not read), clamped.
-- A click's glide drives it first; the edge pan goes on after.
local function step(dt)
  local sm = M._sm
  local kx, ky = 0, 0
  local d = (type(dt) == "number" and dt > 0) and math.min(dt, M.PAN_DT_MAX) or 0
  local mx, my = nil, nil
  if not M.glide_step(d) then mx, my = cursor_in(M._win, sm.sw, sm.sh) end
  if mx then kx, ky = M.edge_pan_dir(mx, my, sm.sw, sm.sh) end
  -- In a band only (no gate asked mid-window): the stops. No HUD rect does.
  if (kx ~= 0 or ky ~= 0) and pan_blocked(sm) then kx, ky = 0, 0 end
  M._pan_x, M._pan_y = kx, ky
  M._cam.x, M._cam.y = M.edge_pan(M._cam.x, M._cam.y, kx, ky, d, sm.sw, sm.sh, full_world())
  place_live()   -- undo any other writer of the map's pos
  apply_camera()
end

local function attach(sm)
  local KView = rawget(_G, "KView")
  local live = M.CAMPAIGN_OF[rawget(_G, "KR_GAME") or "kr1"]
  local win, mv = sm.window, sm.map_view
  if not (KView and live and mv.parent == win) then
    once("no_attach", "not attached: KView=%s game=%s", tostring(KView ~= nil), tostring(live))
    return
  end
  if not M._force_nocache and cli_nocache() then M._force_nocache = true end
  local v = vector()
  local w = M.WORLD
  local idx = mv:get_order()
  win:remove_child(mv)
  local world = KView:new(v(0, 0))
  pass_clicks(world)
  win:add_child(world, idx)
  -- The fill slot: plain sea (the missing-cache look), the
  -- launcher's fill tiles over it once read (place_fill), the grey on top.
  local fill = KView:new(v(0, 0))
  pass_clicks(fill)
  world:add_child(fill)
  local sea = KView:new(v(w.w, w.h))
  sea.pos = v(w.x, w.y)
  sea.colors.background = { M.SEA[1], M.SEA[2], M.SEA[3], M.SEA[4] }
  pass_clicks(sea)
  fill:add_child(sea)
  -- The fill's fixed pool over the sea, under the greys: the LOD view first,
  -- then one per grid cell; hidden and imageless until place_fill shows one.
  local pool = {}
  local KImageView = rawget(_G, "KImageView")
  if KImageView then
    for i = 1, 1 + M.FILL_SLOTS do
      local view = KImageView:new(nil, v(0, 0))
      view.hidden = true
      pass_clicks(view)
      fill:add_child(view)
      pool[i] = view
    end
  end
  -- Grey out a game this player cannot play
  -- here; none of its art is read or drawn (place_others skips it). A realm
  -- the launcher's fill covers (world_cache.covers) gets no grey box.
  local grey, absent = {}, {}
  if one_kingdom() then
    for _, g in ipairs(M.ORDER) do
      local why = grey_reason(g, live)
      if why then
        absent[g] = why
        if not covered(g) then grey[g] = add_grey(fill, g) end
        log.info("grey %s: %s", g, why)
      end
    end
  end
  world:add_child(mv)
  -- A map ranked above the live one is drawn over all its layers (KRF on
  -- top in the overlap), so the live map's dots and flags
  -- move to a view above it with the map's own transform (place_live):
  -- every flag stays above every map image, at its own spot.
  local lift = nil
  if live ~= M.ORDER[#M.ORDER] then
    lift = KView:new(v(0, 0))
    pass_clicks(lift)
    world:add_child(lift)
    for _, name in ipairs({ "points_layer", "flags_layer" }) do
      local layer = mv[name]
      if layer and layer.parent == mv then
        mv:remove_child(layer)
        lift:add_child(layer)
      end
    end
  end
  -- The top slot: above every map and flag layer (other games' flags in
  -- step 3, lane B's "Coming soon").
  local top = KView:new(v(0, 0))
  pass_clicks(top)
  world:add_child(top)
  M._sm, M._win, M._world, M._map, M._live = sm, win, world, mv, live
  M._placed, M._pan_x, M._pan_y, M._min_x_above = {}, 0, 0, nil
  M._flags, M._lift, M._grey, M._absent = {}, lift, grey, absent
  M.fill_slot, M.top_slot = fill, top
  M._fill = pool
  M._dark = nil
  if one_kingdom() and not M._force_nocache and cache.status() ~= "failed" then
    dark_on(world, live, grey, absent)
  end
  place_live()

  local class_update = mv.update
  mv.update = function(this, dt)
    -- The game's own x scroll would move the map in the world (and pan a
    -- second time); only the cursor's edge pan moves the camera (step).
    local dir = this.scrolling_dir
    this.scrolling_dir = 0
    class_update(this, dt)
    this.scrolling_dir = dir
  end
  local world_update = world.update
  world.update = function(this, dt)
    local ok, err = pcall(step, dt)
    if not ok and not M._step_failed then
      M._step_failed = true
      log.error("camera step failed: %s", tostring(err))
    end
    if M._dark then dark.step(dt, move_runs()) end   -- after the camera
    world_update(this, dt)
  end

  local sw, sh = sm.sw, sm.sh
  first_camera(sm)
  apply_camera()
  log.info("on %s view=%dx%d cam=%.1f,%.1f edge=%d full_world=%d", live, sw, sh, M._cam.x,
    M._cam.y, M.EDGE, full_world() and 1 or 0)
  M.align_live()
end

-- Child index for game's image in host (the live map, or the world view
-- after the fill): above the placed maps ranked below it, under the rest,
-- whatever order the images get made in.
local function slot(host, game, first)
  local i = first
  for g, pv in pairs(M._placed) do
    if pv and pv.parent == host and RANK[g] < RANK[game] then i = i + 1 end
  end
  return i
end

-- Child index for game's image over all of the live map's layers: under
-- the placed maps ranked above it, whatever order the images get made in.
local function slot_over(host, game)
  local i = #host.children + 1
  for g, pv in pairs(M._placed) do
    if pv and pv.parent == host and RANK[g] > RANK[game] then i = i - 1 end
  end
  return i
end

-- The largest distance (map px) of any view in group from where its own
-- position on game's map lands in the world by the layout.
local function group_off(game, group)
  local worst = 0
  for _, c in ipairs(group.children) do
    local wx, wy = M.up_to(group, M._world, c.pos.x, c.pos.y)
    local tx, ty = M.to_world(game, c.pos.x, c.pos.y)
    local o = wx and math.sqrt((wx - tx) ^ 2 + (wy - ty) ^ 2) / M.LAYOUT[game].s or math.huge
    if o > worst then worst = o end
  end
  return worst
end

-- The level markers of each placed non-live map in this session, once its
-- art is cut: in the top slot (above every map image), from its own save.
-- No road dots. One WORLD ALIGN line per
-- map: drawn flags, the image's two corners and every view against the
-- layout.
local function place_flags()
  for _, game in ipairs(M.ORDER) do
    local pv = M._placed[game]
    if pv and M._flags[game] == nil then
      local cx, cy = M.up_to(pv, M._world, 0, 0)
      local fx, fy = M.up_to(pv, M._world, M.MAP_W, M.MAP_H)
      local img = math.max(corner_off(game, cx, cy), far_off(game, fx, fy))
      local state, why = "failed", "not in this session"
      if flags.joined(game) then state, why = flags.poll_art(game), nil end
      local levels = nil
      if state == "ready" then
        levels, why = require("mod.coop.fuse_switch").read_home_levels(flags.HOME_KEY[game])
        if not levels and tostring(why):find("^no file ") then levels = {} end
        -- An unplayed game's map opens with level 1 (screen_map.lua:283-288).
        if levels and next(levels) == nil then levels = { { campaign = false } } end
        if not flags.points(game) then state, why = "failed", "no map points" end
      end
      if state == "ready" and levels then
        local l = M.LAYOUT[game]
        local x0, y0 = M.to_world(game, 0, 0)
        local group, nf, skipped = flags.build(game, M.top_slot, x0, y0, l.s, levels)
        M._flags[game] = group
        log.info("WORLD ALIGN %s: %d flags, 0 dots, 0 decorations, max offset %.2f px"
          .. " (not live%s)", game, nf, math.max(img, group_off(game, group)),
          skipped > 0 and (", " .. skipped .. " not drawn") or "")
        -- dimmed as its own game's area and not clickable, wherever it sits
        if M._dark then dark.markers(game, group) end
      elseif state == "failed" or (state == "ready" and not levels) then
        M._flags[game] = false
        log.info("WORLD ALIGN %s: 0 flags, 0 dots, 0 decorations, max offset %.2f px"
          .. " (image only: %s)", game, img, tostring(why or "no flag art"))
      end
    end
  end
end

-- A non-live map's whole image (lane B: fuse_strip.request_whole /
-- poll_whole, no fade, so no map pixel changes) placed once it is made.
local function place_others()
  -- v 4 unified world: the other games are in the tiles,
  -- so neither their whole map (fuse_strip whole:*) nor their markers
  -- (world_flags art) are read; only the live game's own are up.
  if cache.unified() then
    once("unified", "other maps: drawn by the v4 world tiles; no whole map or markers read")
    return
  end
  local ok, strips = pcall(require, "mod.ui.fuse_strip")
  if not (ok and type(strips) == "table" and type(strips.request_whole) == "function"
      and type(strips.poll_whole) == "function") then
    once("no_reader", "no whole-map reader in fuse_strip; other maps not shown")
    return
  end
  for _, game in ipairs(M.ORDER) do
    if game ~= M._live and M._placed[game] == nil and M._absent[game] then
      M._placed[game] = false   -- absent: its image is never asked for
    elseif game ~= M._live and M._placed[game] == nil then
      strips.request_whole(game)
      local res, why = strips.poll_whole(game)
      if res == nil then
        M._placed[game] = false
        log.info("map %s not shown: %s", game, tostring(why))
      elseif type(res) == "table" and res.image then
        local KImageView = rawget(_G, "KImageView")
        local v = vector()
        local iw, ih = res.image:getDimensions()
        local view = KImageView:new(res.image, v(M.MAP_W, M.MAP_H))
        view.image_scale = M.MAP_W / iw
        pass_clicks(view)
        local host = M.above(game, M._live) and M._live or nil
        local x, y, s = M.place_in(game, host)
        view.pos, view.scale = v(x, y), v(s, s)
        if host then
          M._map:add_child(view, slot_over(M._map, game))   -- over its layers
        else
          M._world:add_child(view, slot(M._world, game, 2))   -- 1 is the fill
        end
        M._placed[game] = view
        log.info("map %s placed %s %s at %.2f,%.2f s=%.4f (%dx%d)", game,
          host and "over" or "under", M._live, x, y, s, iw, ih)
        -- Its level markers (place_flags), only for a game in this session.
        if flags.joined(game) then flags.request_art(game) end
      end
    end
  end
end

local function hide(view)
  if view.hidden then return 0 end
  view.hidden = true
  return 1
end

-- On the One Kingdom map only the maps
-- and one marker per level. The live MapView's own children other than its
-- flags layer and our map images get hidden (screen_map.lua:1092-1131 the
-- ma_under, KRO mask, points, ma_mid and ma_over layers: road dots,
-- decorations and KR1's road decos, animations; :1633 the endless balloon,
-- :1775 START HERE), the points layer wherever it is (lifted), and
-- Frontiers' endless flags (:1616-1624; not in level_points_world.json).
-- The game never writes these views' own hidden flag (it hides and shows
-- the dots and decos inside them), so a level unlocked later stays bare.
-- Each frame: views the game adds later are caught. Nothing is restored:
-- the window and its views go away with the map screen.
local function bare_live()
  local mv, sm = M._map, M._sm
  local n, ne = 0, 0
  for _, c in ipairs(mv.children) do
    local ours = c == mv.flags_layer
    for _, pv in pairs(M._placed) do
      if pv == c then ours = true end
    end
    if not ours then n = n + hide(c) end
  end
  if mv.points_layer then n = n + hide(mv.points_layer) end
  local ends = sm.map_points and sm.map_points.endless_flags
  if type(ends) == "table" and type(mv.flags) == "table" then
    for lid in pairs(ends) do
      if type(mv.flags[lid]) == "table" then ne = ne + hide(mv.flags[lid]) end
    end
  end
  if n + ne > 0 then
    log.info("WORLD BARE %s: %d map views hidden (dots, decorations, animations, balloons),"
      .. " %d endless flags%s", M._live, n, ne, M._bare and " (added later)" or "")
    M._bare = true
  end
end

local function image_db()
  local ok, I = pcall(require, "klove.image_db")
  if ok and type(I) == "table" and type(I.db_images) == "table"
      and type(I.db_atlas) == "table" then
    return I
  end
  return nil
end

-- The folder the director read group from (director.lua:555-600, its
-- desktop branch with features.overrides), or nil when it cannot be told.
local function atlas_dir(group)
  if rawget(_G, "KR_PATH_ASSETS_GAME_FALLBACK") ~= nil then return nil end
  local base = rawget(_G, "KR_PATH_ASSETS_GAME_TARGET")
  local okd, director = pcall(require, "director")
  local params = okd and type(director) == "table" and director.params
  local size = type(params) == "table" and params.texture_size
  if type(base) ~= "string" or type(size) ~= "string" then return nil end
  local FS = love.filesystem
  local path = base .. "/images/" .. size
  local okf, features = pcall(require, "features")
  if okf and type(features) == "table" and type(features.overrides) == "table" then
    for _, n in pairs(features.overrides) do
      local ov = path .. "/_ov/" .. n
      if FS.exists(ov .. "/" .. group .. ".lua") then path = ov end
    end
  end
  if not FS.exists(path .. "/" .. group .. ".lua") then return nil end
  return path
end

-- M.ANIM_GROUP's pages (db_images key -> { file, w, h } from a frame's
-- a_name, a_size) and its frames (name -> page key).
local function anim_pages(I)
  local pages, frames, tag = {}, {}, M.ANIM_GROUP .. "-"
  for name, f in pairs(I.db_atlas) do
    if type(f) == "table" and type(f.group) == "string" and f.group:sub(1, #tag) == tag
        and type(f.atlas) == "string" and type(f.a_name) == "string" then
      frames[name] = f.atlas
      if not pages[f.atlas] then
        local sz = type(f.a_size) == "table" and f.a_size or {}
        pages[f.atlas] = { file = f.a_name, w = sz[1], h = sz[2] }
      end
    end
  end
  return pages, frames
end

-- Every page of frames an animation table (animation, or a deco's
-- animations: one or a set) may show: its prefix's frames (kui.lua:905).
local function keep_prefix(a, frames, keep)
  if type(a) ~= "table" then return end
  if type(a.prefix) ~= "string" then
    for _, sub in pairs(a) do
      if type(sub) == "table" and type(sub.prefix) == "string" then
        keep_prefix(sub, frames, keep)
      end
    end
    return
  end
  local pre = a.prefix .. "_"
  for name, key in pairs(frames) do
    if name:sub(1, #pre) == pre then keep[key] = true end
  end
end

-- keep[key] for every page a shown view (no hidden view on its chain) uses.
local function keep_shown(view, by_image, frames, keep)
  if type(view) ~= "table" or view.hidden then return end
  local k = view.image ~= nil and by_image[view.image]
  if k then keep[k] = true end
  local ss = view.image_ss
  if type(ss) == "table" and type(ss.atlas) == "string" then keep[ss.atlas] = true end
  keep_prefix(view.animation, frames, keep)
  keep_prefix(view.animations, frames, keep)
  for _, c in ipairs(view.children or {}) do keep_shown(c, by_image, frames, keep) end
end

-- Lets go every view's reference to a dropped page Image; their count.
local function let_go(view, gone)
  if type(view) ~= "table" then return 0 end
  local n = 0
  if view.image ~= nil and gone[view.image] then view.image, n = nil, 1 end
  for _, c in ipairs(view.children or {}) do n = n + let_go(c, gone) end
  return n
end

local function low2g_text()
  local ok, free, largest = pcall(cache.low2g)
  if not (ok and free) then return "unknown" end
  return string.format("free=%.1f largest=%.1f", free, largest)
end

-- The page records drop_anims may put back deferred: key -> MB. The clouds'
-- pages and every page a shown view uses stay, as does one image_db did not
-- load in full (not [1]), whose size is not its frames' a_size (another
-- texture size) or whose file dir lacks.
local function droppable(I, dir, pages, frames)
  local by_image, keep, n_cloud = {}, {}, 0
  for key in pairs(pages) do
    local e = I.db_images[key]
    if type(e) == "table" and e[1] ~= nil then by_image[e[1]] = key end
  end
  local okc, clouds = pcall(dark.cloud_frames, M._live)
  for _, f in ipairs(okc and type(clouds) == "table" and clouds or {}) do
    if pages[f.atlas] and not keep[f.atlas] then keep[f.atlas], n_cloud = true, n_cloud + 1 end
  end
  keep_shown(M._win, by_image, frames, keep)
  local out = {}
  for key, p in pairs(pages) do
    local e = I.db_images[key]
    if not keep[key] and type(e) == "table" and e[1] ~= nil and e[2] == p.w and e[3] == p.h
        and love.filesystem.isFile(dir .. "/" .. p.file) then
      out[key] = e[2] * e[3] * 4 / 1048576
    end
  end
  return out, keep, n_cloud
end

-- Once per One Kingdom KR1 map screen, after bare_live hid the
-- ma_* layers and world_dark built its clouds, the hidden pages go back to
-- image_db's deferred form and a spread GC frees them (anim_gc_step).
local function drop_anims()
  if M._anim or not M._bare or not M.ANIM_DROP[M._live] then return end
  if M._dark and not dark._built then return end
  M._anim = { gc = false, steps = 0, cycles = 0, pages = 0 }
  local I, dir = image_db(), atlas_dir(M.ANIM_GROUP)
  if not (I and dir) then
    log.info("WORLD ANIM %s: pages kept (%s)", M._live, I and "atlas dir unknown" or "no image_db")
    return
  end
  local pages, frames = anim_pages(I)
  local drop, keep, n_cloud = droppable(I, dir, pages, frames)
  local gone, n, mb, n_all, n_keep = {}, 0, 0, 0, 0
  for _ in pairs(pages) do n_all = n_all + 1 end
  for _ in pairs(keep) do n_keep = n_keep + 1 end
  for key, m in pairs(drop) do
    gone[I.db_images[key][1]] = true
    I.db_images[key] = { [4] = pages[key].file, [5] = dir }
    n, mb = n + 1, mb + m
  end
  local views = let_go(M._win, gone)
  M._anim.pages, M._anim.mb, M._anim.gc = n, mb, n > 0
  log.info("WORLD ANIM %s: %d of %d %s pages dropped (%.1f MB), %d kept (%d for clouds),"
    .. " %d views let go, low2g %s", M._live, n, n_all, M.ANIM_GROUP, mb, n_keep, n_cloud,
    views, low2g_text())
end

-- After the drop: one bounded GC step a frame (no cloud move) until
-- ANIM_GC_CYCLES cycles ended, then one line with the low 2 GB.
local function anim_gc_step()
  local a = M._anim
  if not (a and a.gc) then return end
  a.steps = a.steps + 1
  if collectgarbage("step", M.ANIM_GC_STEP) then
    a.cycles = a.cycles + 1
    cache.cycle_ended()   -- the fill's dead tiles went in this cycle too
  end
  if a.cycles >= M.ANIM_GC_CYCLES or a.steps >= M.ANIM_GC_MAX then
    a.gc = false
    log.info("WORLD ANIM gc: steps=%d cycles=%d after %.1f MB of pages dropped, low2g %s",
      a.steps, a.cycles, a.mb, low2g_text())
  end
end

-- One pool view showing e ({ image, x, y, w, h, pw, ph }: the image's pw x
-- ph pixels scaled onto the world rect), or hidden with no image reference
-- (the cache dropped it, so the view must not keep it alive).
local function show(view, e)
  if not e then
    if view.image ~= nil or not view.hidden then view.image, view.hidden = nil, true end
    return
  end
  view.image, view.hidden = e.image, false
  view.size.x, view.size.y = e.pw, e.ph
  view.pos.x, view.pos.y = e.x, e.y
  view.scale.x, view.scale.y = e.w / e.pw, e.h / e.ph
end

local fill_by_slot = {}   -- place_fill's per-frame slot -> tile (reused)

-- The launcher's fill (world_cache v3) each frame on the fixed pool made by
-- attach (over the sea, under the greys): the LOD in the first view, each
-- resident tile in its grid cell's view (at + 2), every other view hidden.
local function place_fill()
  local pool = M._fill
  if #pool == 0 then return end
  if M._force_nocache then   -- the missing-cache look: the plain sea only
    for _, view in ipairs(pool) do view.image, view.hidden = nil, true end
    return
  end
  show(pool[1], (not M._force_nocache) and cache.thumb() or nil)
  for k in pairs(fill_by_slot) do fill_by_slot[k] = nil end
  for _, e in ipairs(cache.visible() or {}) do fill_by_slot[e.at + 2] = e end
  for i = 2, #pool do show(pool[i], fill_by_slot[i]) end
  for k in pairs(fill_by_slot) do fill_by_slot[k] = nil end
end

-- The opaque rects over the fill (world units): the live map, each other
-- game's placed whole image, each grey view. None in a seamless move's
-- first part: the live map is about to go, so every tile in view is read.
-- One list and one rect per game, reused every frame (the cache
-- reads them in its step only).
local opaque_list, opaque_pool = {}, {}
local step_cam = {}   -- update's camera rect for cache.step (copied there)

local function opaque_rects(seamless)
  local rects = opaque_list
  for i = #rects, 1, -1 do rects[i] = nil end
  if seamless then return rects end
  for _, g in ipairs(M.ORDER) do
    if g == M._live or M._placed[g] or M._grey[g] then
      local l = M.LAYOUT[g]
      local r = opaque_pool[g] or {}
      opaque_pool[g] = r
      r.x, r.y, r.w, r.h = l.x, l.y, l.s * M.MAP_W, l.s * M.MAP_H
      rects[#rects + 1] = r
    end
  end
  return rects
end

-- One line per map visit: the fill drawn, or why the sea is plain (the
-- reason is world_cache's constant; nothing from the cache but the key's
-- first 8 hex). final: the visit ends before the read did.
local function tell_fill(final)
  if M._fill_told then return end
  local state, why, resident, listed, key = cache.status()
  if M._force_nocache then state, why = "failed", FORCED_WHY end
  if state == "ready" and cache.thumb() ~= nil and #M._fill > 0 then
    log.info("fill: lod up, tiles=%d of %d resident key=%s", resident, listed, key)
  elseif state == "failed" then
    log.info("fill: plain sea (%s)", tostring(why))
  elseif final then
    log.info("fill: plain sea (still loading)")
  else
    return
  end
  M._fill_told = true
end

-- Lane B's read of the fill: world_cache.tiles() ({ image, x, y, w, h } per
-- tile in world units, or nil while loading or missing). Drawn here.
function M.fill_tiles()
  if M._force_nocache then return nil end
  return cache.tiles()
end

local function detach()
  if M._world then tell_fill(true) end
  cache.end_visit()   -- after the visit's line: a visit lost for memory starts over
  -- The map left for a level (or the menu): the sea tiles and the markers'
  -- art go, read again on the next visit. Not in a move between games: the world stays up behind the clouds, its pictures too.
  local moving = package.loaded["mod.coop.world_move"]
  local released = not (type(moving) == "table" and moving.move ~= nil)
  if released then
    cache.release()
    flags.release_art()
    local ok_s, strips = pcall(require, "mod.ui.fuse_strip")
    if ok_s and type(strips) == "table" and type(strips.release_whole) == "function" then
      for _, game in ipairs(M.ORDER) do pcall(strips.release_whole, game) end
    end
  end
  if M._live then
    log.info("left %s min_x_above=%s", M._live,
      M._min_x_above and string.format("%.1f", M._min_x_above) or "none")
  end
  M._win, M._world, M._map, M._live, M._sm = nil, nil, nil, nil, nil
  M.fill_slot, M.top_slot = nil, nil
  M._placed, M._pan_x, M._pan_y, M._min_x_above = {}, 0, 0, nil
  M._flags, M._lift, M._bare, M._grey, M._uncovered, M._arrive_k = {}, nil, nil, {}, nil, nil
  M._absent = {}
  M._driven = nil   -- a driven cursor never outlives its map screen
  M._glide = nil    -- nor a click's glide (a seamless go settled it before)
  M._anim = nil     -- the next map screen's pages are its own
  if released then
    for _, view in ipairs(M._fill) do view.image = nil end   -- no Image kept by a view
  end
  M._fill, M._fill_told = {}, nil
  if M._dark then dark.detach() end   -- its views went with the window
  M._dark = nil
  -- P0-b: the images were just let go; one full collect frees their low-2GB
  -- blocks before the level loads (not in a move between games).
  if released then
    local before = collectgarbage("count")
    local t0 = os.clock()
    collectgarbage("collect")
    -- And the low 2 GB it leaves the level.
    log.info("low2g after release collect_ms=%.0f kb_before=%.0f kb_after=%.0f %s",
      (os.clock() - t0) * 1000, before, collectgarbage("count"), low2g_text())
  end
end

local function update(dt)
  if not M.enabled() then return end
  local sm = rawget(_G, "screen_map")
  local win = sm and sm.window
  if M._win and M._win ~= win then detach() end   -- the window destroyed our views
  -- A flag of another game clicked: its level opens once that map shows.
  flags.step_trip(M.CAMPAIGN_OF[rawget(_G, "KR_GAME") or "kr1"])
  trip_step()   -- a dark area clicked: the switch ends once that map shows
  if not (win and sm.map_view) then return end
  if not M._win then attach(sm) end
  if M._world then
    -- No read while the clouds move (any phase, the way back too):
    -- nothing heavy runs then; the read goes on where it was after the move.
    -- But a seamless move's first part (its go() still owed) reads every
    -- tile in view, so the world is whole when the live map goes.
    local mv = package.loaded["mod.coop.world_move"]
    local sm_run = seamless_move()
    if M._force_nocache then
      -- nothing of the cache is read in the missing-cache look
    elseif not (type(mv) == "table" and mv.move ~= nil) or (sm_run and sm_run.go ~= nil) then
      local cx, cy, cw, ch = M.camera()
      local cam = nil
      if cx then
        cam = step_cam
        cam.x, cam.y, cam.w, cam.h = cx, cy, cw, ch
      end
      cache.step(M, cam, opaque_rects(sm_run ~= nil))
      drop_covered_greys()
    end
    place_fill()
    tell_fill(false)
    local fill_state, fill_why = cache.status()
    if M._force_nocache then fill_state, fill_why = "failed", FORCED_WHY end
    if fill_state == "failed" then dark_off(fill_why) end
    -- Nor another map's whole image (its read, its upload, its 2 s retry):
    -- a retry due in the move fires on the first frame after it.
    if type(mv) ~= "table" or mv.move == nil then place_others() end
    place_flags()
    if one_kingdom() then
      bare_live()
      if type(mv) ~= "table" or mv.move == nil then
        local ok, err = pcall(drop_anims)
        if not ok then log.error("WORLD ANIM drop failed: %s", tostring(err)) end
        anim_gc_step()
      end
    end
    uncover_off()
    arrive_step(dt)
  end
end

-- Called every frame from main_hook. Never throws; the first error is
-- logged once.
function M.update(dt)
  local ok, err = pcall(update, dt)
  if not ok and not M._update_failed then
    M._update_failed = true
    log.error("update failed: %s", tostring(err))
  end
end

return M
