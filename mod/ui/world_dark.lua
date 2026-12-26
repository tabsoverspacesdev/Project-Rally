-- ui/world_dark.lua: the One Kingdom world map's dark areas.
--
-- At rest every part of the world outside the game the player is on is
-- darker (DARK alpha), with a soft RAMP on the dark side of the bright area's
-- edge, and the live map's own cloud drifting along the edges of each other
-- playable game's area. The cloud is a frame of the live map's own atlas,
-- already loaded by the game: no image, atlas or copy is made here, since a
-- copy costs room in LuaJIT's low 2 GB. Each game's clouds stay in its own hit
-- area (CLOUD_SPILL); the coming-soon corner is blanketed in them
-- (soon_layout); a hover there only slides out the few over the citadel and
-- darkens it to SOON_PEEK_DARK.
-- Hover parts a game's clouds and brightens it (its title is world_soon's,
-- in M.top()); a click anywhere on it asks for the move
-- (opts.on_travel). Not
-- darkened: the bright area, the strip that is never on screen, and a
-- grey game (world_map's flat grey box; no clouds, no hover, no click).
-- An absent game (opts.absent = { game = "not installed" or "not in this
-- session" }) darkens as sea at DARK, under a sparse cloud blanket
-- (blanket_layout); it never parts, never travels and has no hit view
-- (absent_at is world_soon's hover hint only).
--
-- The caller (mod/coop/world_map.lua, mod/coop/world_move.lua):
--   M.attach(world, opts)   on a new world view, after its top slot: the
--                           layer is the world view's LAST child (over the
--                           other games' flags: they show dimmed and can't
--                           be clicked). opts: live, layout, order, map_w,
--                           map_h, world, coming_soon, never (world_map's
--                           constants), grey = {game = true}, on_travel =
--                           fn(game), arriving = true after a move (the
--                           bright area starts at TRAVEL_DARK until arrive).
--   M.step(dt, busy)        every frame from the world view's update; busy:
--                           a move runs (no hover, no click).
--   M.travel(target, k, pan_s)  each frame of the pan, k 0..1 (raw time
--                           share; eased here as the camera's cubic).
--                           target nil: the move was refused on this same
--                           map (no switch); the look goes back to rest.
--   M.arrive(k)             each frame of the arrival, k 0..1 (raw).
--   M.uncover(target, k)    the seamless switch (no full-screen cloud
--                           cover): the target's
--                           own clouds part and dissolve and its area comes
--                           up to full brightness (alpha 0) while the live
--                           area darkens to DARK and the other games' clouds
--                           thin out over the last half (the next attach
--                           brings them back). k 0..1 the caller's share of
--                           the fade, or nil: timed here over UNCOVER_S by
--                           step. target nil: called off, back to rest.
--                           opts.on_uncovered = fn(game) once at k = 1. The
--                           next map then attaches with arriving = true and
--                           seamless = true: it starts where uncover ended
--                           (live bright, every band DARK, no cloud) and the
--                           ramp softens and the clouds fade in on arrive.
--   M.set_hover(game)       hover from outside the mouse (keyboard or pad
--                           focus on a realm): a dark game, or nil to give
--                           the hover back to the mouse. True when taken.
--   M.inactive_game_at(wx, wy)  the dark game at a world point, else nil
--                           (live, sea, grey, never: nil). The hit test the
--                           hover and the click use.
--   M.uncovering()          target, k while an uncover runs, else nil.
--   M.markers(game, group)  each other game's marker group once built
--                           (world_flags.build): moved into the layer over
--                           the dark rects (under the clouds), darkened as
--                           its own game's area and not clickable, wherever
--                           it sits; given back on detach. opts.lift = the
--                           live map's marker view (world_map's lift):
--                           raised over the layer, so the live game's
--                           markers are never dimmed and open their level
--                           wherever they sit. A marker's game is the key
--                           its caller passes, never the area it is in.
--   M.detach()              when the window changes: the views went with
--                           the window (KView:destroy, kui.lua:690, may
--                           already have emptied them: those are skipped).
--   M.summary()             the map-open line's fields.
--   M.top(), M.hovered(), M.title_spot(game, vx0, vy0, vx1, vy1)
--                           world_soon's slot over the dark and the clouds,
--                           the dark game hovered now, a title spot in view.
-- opts.never (a hard hole, alpha 0) is for a world whose camera never shows
-- it: world_map leaves it out on the unified world (the sharp cuts at x 0
-- and y 1080), so the strip is sea under the live game's feather.
--
-- The darkening is one shader view when the engine compiles SOFT_SRC
-- (rounded, feathered realms in every state; summary soft=1), else the
-- rects (soft=0 and why). Its _draw_self only sets the shader and sets
-- the game's back.
-- Everything else is KUI views (no present hook, no push/pop). Never throws:
-- attach, step, travel and arrive pcall their work and log the first error.

local M = {}

local log = require("mod.logger").get("WORLD_DARK")

--------------------------------------------------------------------------------
-- Spec values (the fog's numbers are fuse_edge.lua's)
--------------------------------------------------------------------------------

M.DARK = 140                -- black alpha at rest: map x0.45 (fuse_edge BRIGHT_REST 115)
M.HOVER_DARK = 50           -- hovered: map x0.80 (fuse_edge BRIGHT_HOVER 205)
M.TRAVEL_DARK = 50          -- the target during the pan and the load
M.RAMP_BAND = 8             -- world px per band
M.RAMP_BANDS = 20           -- 160 px: fuse_strip.BLEND_W, the earlier soft join
M.RAMP_STEP_MAX = 11        -- alpha: the most two touching bands differ
-- Band k (1 = next to the bright area): DARK x smoothstep(k / RAMP_BANDS);
-- the last band is DARK. Bands follow the Chebyshev distance to the bright
-- area, so at a corner they meet in a mitre, never in a step.
M.RAMP = {}
for k = 1, M.RAMP_BANDS do
  local t = k / M.RAMP_BANDS
  M.RAMP[k] = math.floor(M.DARK * t * t * (3 - 2 * t) + 0.5)
end
-- The soft edge (no hard square corner or edge, in any state). One shader over the world (1 view, no texture) gives each realm
-- a rounded-box distance s and darkens min over the realms of
-- mix(DARK, realm's darkness, 1 - smoothstep(-SOFT_IN, SOFT_OUT, s)):
-- round corners, the same feather at rest, hover, travel, uncover and
-- arrival. The rects (above) are the fallback when the engine gives no
-- shader. M.soft_dark is its Lua twin (the tests).
M.SOFT_RADIUS = 64          -- world px corner radius of each realm's lit shape
M.SOFT_IN = 24              -- world px the feather reaches inside a realm's edge
M.SOFT_OUT = 160            -- world px it reaches outside (RAMP_BANDS x RAMP_BAND)
M.SOFT_MAX = 8              -- boxes the shader takes (realms, corners, grey and never holes)
-- The shared corner: where two games' maps overlap,
-- the bright area reaches this far past the overlap and no cloud comes
-- nearer to it (pull_boxes).
M.CORNER_PULL = 48          -- world px
-- The live map's seam: the game's own map ends in a straight line on the
-- launcher's fill. The fill's resident tiles are drawn again over the live
-- map's inner edge, alpha 1 at the edge to 0 SEAM_W in (SEAM_SRC), under the
-- dark, so the map cross-fades into the fill. SEAM_W stays under the nearest
-- a never-loaded tile comes to a fading edge (42 px).
-- Boxes, shared corners, seam sides and cloud edges all come from o.layout /
-- o.order; nothing here names a layout.
M.SEAM_W = 32               -- world px
M.SEAM_EPS = 0.5            -- world px: an edge this near the world's is the world's
M.ERR_MAX = 200            -- chars of an error logged (the log reaches the peer)
M.FOG_CLEAR = 0.3           -- s of the pan in which the target's fog clears
M.HOVER_IN = 0.35           -- s, ease-out quad (fuse_edge)
M.HOVER_OUT = 0.5           -- s, ease-in-out quad (fuse_edge)
M.UNCOVER_S = 0.8           -- s of a timed uncover (ease-in-out cubic)
M.UNCOVER_OTHERS_FROM = 0.5 -- share of the uncover after which the other
                            -- dark games' clouds thin out (to 0 at its end)

M.CLOUD_W, M.CLOUD_H = 409, 178   -- a cloud's size when no frame is given
-- The live map's own cloud frames (already in image_db with its map):
-- KR1's screen_map_animations `cloud` (414x183, alias ma_cloud_0001).
-- Frontiers' screen_map_animations (kr2-desktop fullhd, read from its 2026
-- exe) has the same cloud as `ma_cloud_0001` only (414x183, quad 409x178
-- at 1442,6 of screen_map_animations-1), no `cloud` alias. A table entry lists alternate names, the first one the
-- atlas has is used. Origins has no `cloud`, its map clouds are these two
-- frames of its screen_map atlas (world_clouds.CLOUD_SPEC).
M.CLOUD_FRAMES = {
  kr1 = { "cloud" },
  krf = { { "ma_cloud_0001", "cloud" } },
  kro = { "map_background_0011", "map_background_0012" },
}
M.CLOUD_SPACING = 30        -- world px of edge per cloud
M.MAX_CLOUDS = 110          -- spacing grows past this (fill cost: at most 91 on
                            -- screen at the worst camera spot at 1920x1080)
M.CLOUD_REACH_MAX = 300     -- px inside the dark area a centre may sit
-- A cloud's box, with its sway, drift and part, stays in its own game's hit
-- area (inactive_game_at's cells) but for this many px, so no cloud sits
-- over open sea where a hover lights nothing.
M.CLOUD_SPILL = 16          -- world px
-- The coming-soon corner (clouds that never part on a hover): a jittered grid
-- of the live map's own cloud frames over the whole corner, in the sea
-- group (no hover, no part), kept CLOUD_SPILL of its edges.
M.SOON_STEP_X, M.SOON_STEP_Y = 150, 85    -- world px between grid spots
M.SOON_MAX = 56
M.SOON_SCALE = { 1.3, 1.8 }
M.SOON_EDGE_SCALE = { 0.7, 0.9 }
M.SOON_ALPHA = { 215, 250 }
M.SOON_SHADE = { 206, 232 }
M.SOON_TILT = 0.08
M.SOON_SEED = 686
-- An absent realm (not installed, or not in this session; opts.absent):
-- buried in cloud edge to edge, so no px of its sea shows; never parted,
-- never a peek. The frames are see-through (KR1 and Frontiers' cloud peaks
-- at alpha 173), so the blanket overlaps their opaque cores: ABSENT_CORE
-- is the cloud's alpha >= 140 box (240x73 at 34,66 of 414x183) as shares
-- of its frame, and the staggered grid steps are shares of the smallest
-- core. Each core, with its drift, stays in its cell grown ABSENT_BLEED
-- (in the world), so it straddles the cut; the soft rim reaches further.
M.ABSENT_CORE = { 0.082, 0.361, 0.662, 0.760 }   -- left, top, right, bottom
M.ABSENT_SCALE = { 1.25, 1.75 }
M.ABSENT_STEP_KX, M.ABSENT_STEP_KY = 0.6, 0.8
M.ABSENT_JITTER = 0.1       -- of a step
M.ABSENT_TILT = 0.03        -- rad
M.ABSENT_BLEED = 56         -- world px
M.ABSENT_MAX = 600          -- per realm, a guard (a 2060x1160 realm takes 200-250)
M.ABSENT_CLOUD_A = 255
M.ABSENT_EDGE_MAX = 100     -- edge slots on absent sides (spacing grows past)
-- An absent edge cloud's box (with sway) may reach this far past
-- its realm's cut, so it straddles the straight map edge there (the dark
-- realm's keep CLOUD_SPILL). Under a live map's flag band: a flag sits
-- further in, and KR1's flags are lifted over the layer.
M.ABSENT_STRADDLE = 64      -- world px
M.ABSENT_SEED = 687
-- The corner's peek: a hover on the corner slides out and thins only the inner clouds
-- whose rest centre is in the PEEK ellipse round the citadel (never an edge
-- row or column), and a black veil under the clouds takes the corner from
-- DARK to PEEK_DARK (90%: a tenth of the art shows). No hover game, no title,
-- no click: hovered() and inactive_game_at() stay nil there.
M.SOON_PEEK_FX, M.SOON_PEEK_FY = 0.73, 0.34   -- the citadel (v9 art: world 2660, 225)
M.SOON_PEEK_RX, M.SOON_PEEK_RY = 260, 210     -- world px: rest centres in it part
M.SOON_PEEK_PUSH = 120      -- world px a peek cloud slides out from the citadel
M.SOON_PEEK_ALPHA = 60      -- its alpha at full peek
M.SOON_PEEK_HX, M.SOON_PEEK_HY = 230, 200     -- the veil's full-strength half box
M.SOON_PEEK_FEATHER = 120   -- world px of the veil's soft edge
M.SOON_PEEK_BANDS = 8
M.SOON_PEEK_DARK = 230      -- black alpha under the parted clouds
M.SOON_PEEK_IN = 0.8        -- s, ease-out quad
M.SOON_PEEK_OUT = 1.1       -- s, ease-in-out quad
M.CLOUD_SWAY = 6            -- px across the edge
M.CLOUD_PART = 160          -- px along the edge on hover (mid depth)
M.CLOUD_ALPHA_PARTED = 90
M.DRIFT_PERIOD = 20         -- s of one drift sway along the edge
M.SWAY_RATE = 0.4           -- rad/s of the sway across the edge
-- fuse_edge.CLOUD_LAYERS: back to front; share = count in fuse_edge's 36.
M.CLOUD_LAYERS = {
  { share = 10, scale = { 1.2, 1.7 }, squash = { 0.85, 1.05 }, alpha = { 150, 200 },
    shade = { 200, 222 }, reach = { 0.4, 1 }, drift = 7, part = 0.8, tilt = 0.06 },
  { share = 14, scale = { 0.75, 1.1 }, squash = { 0.8, 1.0 }, alpha = { 170, 220 },
    shade = { 225, 245 }, reach = { 0, 0.7 }, drift = 11, part = 1, tilt = 0.09 },
  { share = 12, scale = { 0.4, 0.7 }, squash = { 0.65, 0.9 }, alpha = { 110, 170 },
    shade = { 245, 255 }, reach = { 0, 0.6 }, drift = 16, part = 1.25, tilt = 0.12 },
}
M.SEED = 685
M.CULL_MARGIN = 8

--------------------------------------------------------------------------------
-- Pure parts
--------------------------------------------------------------------------------

local function clamp(x, lo, hi)
  if x < lo then return lo elseif x > hi then return hi end
  return x
end

-- 0-1 for the shader; NaN (which clamp lets through) is 0
local function unit(x)
  if x ~= x then return 0 end
  return clamp(x, 0, 1)
end

-- a number, not NaN, not +-inf
local function finite(x)
  return type(x) == "number" and x == x and x > -math.huge and x < math.huge
end

local function lerp(a, b, t) return a + (b - a) * t end

function M.ease_out_quad(t) return 1 - (1 - t) * (1 - t) end

function M.ease_in_out_quad(t)
  if t < 0.5 then return 2 * t * t end
  return 1 - (-2 * t + 2) ^ 2 / 2
end

function M.ease_in_out_cubic(t)
  if t < 0.5 then return 4 * t * t * t end
  local u = -2 * t + 2
  return 1 - u * u * u / 2
end

-- Park-Miller: exact in doubles (seed * 1103515245 is not, world_clouds).
local function rng(seed)
  local s = seed % 2147483646 + 1
  return function()
    s = (s * 16807) % 2147483647
    return (s - 1) / 2147483646
  end
end

local function inside(r, x, y)
  return r ~= nil and x >= r.x and x <= r.x + r.w and y >= r.y and y <= r.y + r.h
end

local function cuts_add(list, v)
  for _, c in ipairs(list) do
    if math.abs(c - v) < 1e-6 then return end
  end
  list[#list + 1] = v
end

-- The game's rectangle in world px.
function M.game_rect(o, game)
  local l = type(o.layout) == "table" and o.layout[game]
  if type(l) ~= "table" or not (finite(l.x) and finite(l.y) and finite(l.s)
      and finite(o.map_w) and finite(o.map_h)) then
    return nil, tostring(game) .. " bad box"   -- S685W6G-3a: nothing is multiplied unchecked
  end
  return { x = l.x, y = l.y, w = l.s * o.map_w, h = l.s * o.map_h }
end

-- o.order (bottom to top) with o.live moved to the top: the live game wins
-- every overlap (else a shared corner stays dark while the player is on it).
function M.order(o)
  local out = {}
  for _, g in ipairs(o.order) do
    if g ~= o.live then out[#out + 1] = g end
  end
  for _, g in ipairs(o.order) do
    if g == o.live then out[#out + 1] = g end
  end
  return out
end

-- b's box x0..x1, y0..y1 and the box given meet (more than touch)
local function meets(b, x0, y0, x1, y1)
  return b.x0 < x1 - 1e-6 and x0 < b.x1 - 1e-6 and b.y0 < y1 - 1e-6 and y0 < b.y1 - 1e-6
end

local function overlaps(a, b)
  return meets(a, b.x0, b.y0, b.x1, b.y1)
end

local function has(pair, game)
  return pair[1] == game or pair[2] == game
end

-- The shared corners: each overlap of two games' rects grown by
-- CORNER_PULL: { x0, y0, x1, y1, pull, pair = { lower, upper } in o.order }.
-- Its darkness is the brighter game's (soft_boxes); with the live game in
-- the pair no cloud reaches into it (cloud_layout). An absent
-- realm shares no corner (no map of it is drawn: the corner lit past the
-- live map's edge was a bare L of sea, its clouds kept off it).
function M.pull_boxes(o)
  local rects, out = {}, {}
  for _, g in ipairs(o.order) do
    local r = M.game_rect(o, g)
    local gone = o.absent and o.absent[g] and g ~= o.live
    if r and not gone and finite(r.x + r.w) and finite(r.y + r.h) then
      rects[#rects + 1] = { game = g, x0 = r.x, y0 = r.y, x1 = r.x + r.w, y1 = r.y + r.h }
    end
  end
  local p = finite(M.CORNER_PULL) and math.max(M.CORNER_PULL, 0) or 0
  for k = 1, #rects do
    for j = k + 1, #rects do
      local a, b = rects[k], rects[j]
      if overlaps(a, b) then
        out[#out + 1] = { x0 = math.max(a.x0, b.x0) - p, y0 = math.max(a.y0, b.y0) - p,
          x1 = math.min(a.x1, b.x1) + p, y1 = math.min(a.y1, b.y1) + p, pull = p,
          pair = { a.game, b.game } }
      end
    end
  end
  return out
end

-- pull_boxes with the live game in the pair
local function live_pulls(o)
  local out = {}
  for _, p in ipairs(M.pull_boxes(o)) do
    if has(p.pair, o.live) then out[#out + 1] = p end
  end
  return out
end

-- The world cut into a grid by every rectangle's edges. Each cell: x, y, w,
-- h, i, j, owner (the top game there in M.order(o), else "sea") and kind:
-- "live" (bright), "dark" (another playable game), "sea", "absent", "grey", "soon"
-- (coming_soon) or "never". Returns cells, columns, rows and the grid
-- (grid[i][j] = cell).
function M.cells(o)
  local xs, ys = {}, {}
  local rects = { o.world, o.coming_soon, o.never }
  local eff = M.order(o)
  for _, g in ipairs(eff) do rects[#rects + 1] = M.game_rect(o, g) end
  for _, r in ipairs(rects) do
    if r then
      cuts_add(xs, r.x)
      cuts_add(xs, r.x + r.w)
      cuts_add(ys, r.y)
      cuts_add(ys, r.y + r.h)
    end
  end
  table.sort(xs)
  table.sort(ys)
  local wx0, wx1 = o.world.x, o.world.x + o.world.w
  local wy0, wy1 = o.world.y, o.world.y + o.world.h
  local cols, rows = {}, {}
  for i = 1, #xs - 1 do
    if xs[i] >= wx0 - 1e-6 and xs[i + 1] <= wx1 + 1e-6 and xs[i + 1] - xs[i] > 1e-6 then
      cols[#cols + 1] = { xs[i], xs[i + 1] }
    end
  end
  for j = 1, #ys - 1 do
    if ys[j] >= wy0 - 1e-6 and ys[j + 1] <= wy1 + 1e-6 and ys[j + 1] - ys[j] > 1e-6 then
      rows[#rows + 1] = { ys[j], ys[j + 1] }
    end
  end
  local cells, grid = {}, {}
  for i, c in ipairs(cols) do
    grid[i] = {}
    for j, r in ipairs(rows) do
      local cx, cy = (c[1] + c[2]) / 2, (r[1] + r[2]) / 2
      local owner = "sea"
      for k = #eff, 1, -1 do
        local g = eff[k]
        if inside(M.game_rect(o, g), cx, cy) then
          owner = g
          break
        end
      end
      local kind
      if inside(o.never, cx, cy) then
        kind = "never"
      elseif owner == "sea" and inside(o.coming_soon, cx, cy) then
        kind = "soon"
      elseif owner == o.live then
        kind = "live"
      elseif owner == "sea" then
        kind = "sea"
      elseif o.absent and o.absent[owner] then
        kind = "absent"
      elseif o.grey and o.grey[owner] then
        kind = "grey"
      else
        kind = "dark"
      end
      local cell = { x = c[1], y = r[1], w = c[2] - c[1], h = r[2] - r[1], i = i, j = j,
        owner = owner, kind = kind }
      grid[i][j] = cell
      cells[#cells + 1] = cell
    end
  end
  return cells, #cols, #rows, grid
end

local SIDES = {
  { name = "left", di = -1, dj = 0 }, { name = "right", di = 1, dj = 0 },
  { name = "top", di = 0, dj = -1 }, { name = "bottom", di = 0, dj = 1 },
}

local function neighbour(grid, cell, s)
  local col = grid[cell.i + s.di]
  return col and col[cell.j + s.dj] or nil
end

-- Chebyshev distance (world px) from x, y to the nearest live cell.
function M.lit_dist(live, x, y)
  local d = math.huge
  for _, L in ipairs(live) do
    local dx = math.max(L.x - x, 0, x - (L.x + L.w))
    local dy = math.max(L.y - y, 0, y - (L.y + L.h))
    d = math.min(d, math.max(dx, dy))
  end
  return d
end

-- The dark alpha at distance d from the bright area.
function M.ramp_alpha(d)
  local k = math.floor(d / M.RAMP_BAND) + 1
  if k > #M.RAMP then return M.DARK end
  return M.RAMP[k]
end

-- One dark or sea cell cut where any band changes (every live cell's edge
-- plus k bands, inside the cell), each piece at ramp_alpha of its centre,
-- merged along rows, then equal spans down the rows. The pieces tile the
-- cell exactly; the alpha is a function of the point only, so touching
-- cells agree at their common side.
local function cell_rects(c, live, out)
  local xs, ys = { c.x, c.x + c.w }, { c.y, c.y + c.h }
  local function add(list, val, lo, hi)
    if val > lo + 1e-6 and val < hi - 1e-6 then cuts_add(list, val) end
  end
  for _, L in ipairs(live) do
    for k = 1, #M.RAMP do
      local e = k * M.RAMP_BAND
      add(xs, L.x - e, c.x, c.x + c.w)
      add(xs, L.x + L.w + e, c.x, c.x + c.w)
      add(ys, L.y - e, c.y, c.y + c.h)
      add(ys, L.y + L.h + e, c.y, c.y + c.h)
    end
  end
  table.sort(xs)
  table.sort(ys)
  local open = {}
  for j = 1, #ys - 1 do
    local y0, y1 = ys[j], ys[j + 1]
    local spans = {}
    for i = 1, #xs - 1 do
      local a = M.ramp_alpha(M.lit_dist(live, (xs[i] + xs[i + 1]) / 2, (y0 + y1) / 2))
      local last = spans[#spans]
      if last and last.a == a then
        last.i1 = i + 1
      else
        spans[#spans + 1] = { i0 = i, i1 = i + 1, a = a }
      end
    end
    local next_open = {}
    for _, s in ipairs(spans) do
      local key = s.i0 .. ":" .. s.i1 .. ":" .. s.a
      local r = open[key]
      if r then
        r.h = y1 - r.y
      else
        r = { x = xs[s.i0], y = y0, w = xs[s.i1] - xs[s.i0], h = y1 - y0, a = s.a,
          group = c.kind == "absent" and "sea" or c.owner, cell = c,
          ramp = s.a < M.DARK or nil }
        out[#out + 1] = r
      end
      next_open[key] = r
    end
    open = next_open
  end
end

-- The dark layer's rectangles: { x, y, w, h, a, group, cell, ramp } with
-- group the cell's owner ("sea" for sea and absent). Dark and sea cells are at DARK
-- past RAMP_BANDS x RAMP_BAND of the bright area and on the ramp nearer
-- (ramp = true); no px is covered twice. `coming_soon` is fill
-- art (the obsidian citadel), so it darkens as sea: left bright, it would
-- read as part of the live game. The live cells get one rectangle
-- each in group "live" at alpha DARK (shown only while the player leaves
-- or arrives).
function M.rects(o)
  local cells = M.cells(o)
  local live = {}
  for _, c in ipairs(cells) do
    if c.kind == "live" then live[#live + 1] = c end
  end
  local out = {}
  for _, c in ipairs(cells) do
    if c.kind == "dark" or c.kind == "sea" or c.kind == "soon" or c.kind == "absent" then
      cell_rects(c, live, out)
    elseif c.kind == "live" then
      out[#out + 1] = { x = c.x, y = c.y, w = c.w, h = c.h, a = M.DARK, group = "live", cell = c }
    end
  end
  return out
end

-- The edges a dark game's clouds sit on: each side of its cells that meets
-- a cell of another owner inside the world (not the never-on-screen strip).
-- { game, x0, y0, x1, y1, nx, ny (unit normal into the dark area), len,
-- pull (px its clouds keep off the edge, on a shared corner with the live
-- game, else nil) }; and live_pulls(o). An absent realm's sides
-- too (absent = true, after every dark one), so soft clouds hide its
-- rectangle's straight border; they stay in the sea group (no hit, no travel).
function M.segments(o)
  local cells, _, _, grid = M.cells(o)
  local pulls = live_pulls(o)
  local out = {}
  for _, kind in ipairs({ "dark", "absent" }) do
    for _, c in ipairs(cells) do
      if c.kind == kind then
        for _, s in ipairs(SIDES) do
          local n = neighbour(grid, c, s)
          if n and n.owner ~= c.owner and n.kind ~= "never" then
            local seg = { game = c.owner, nx = -s.di, ny = -s.dj,
              absent = kind == "absent" or nil }
            if s.name == "left" then
              seg.x0, seg.y0, seg.x1, seg.y1 = c.x, c.y, c.x, c.y + c.h
            elseif s.name == "right" then
              seg.x0, seg.y0, seg.x1, seg.y1 = c.x + c.w, c.y, c.x + c.w, c.y + c.h
            elseif s.name == "top" then
              seg.x0, seg.y0, seg.x1, seg.y1 = c.x, c.y, c.x + c.w, c.y
            else
              seg.x0, seg.y0, seg.x1, seg.y1 = c.x, c.y + c.h, c.x + c.w, c.y + c.h
            end
            seg.len = math.abs(seg.x1 - seg.x0) + math.abs(seg.y1 - seg.y0)
            for _, p in ipairs(pulls) do
              if math.min(seg.x0, seg.x1) >= p.x0 - 1e-6 and math.max(seg.x0, seg.x1) <= p.x1 + 1e-6
                  and math.min(seg.y0, seg.y1) >= p.y0 - 1e-6
                  and math.max(seg.y0, seg.y1) <= p.y1 + 1e-6 then
                seg.pull = p.pull
              end
            end
            out[#out + 1] = seg
          end
        end
      end
    end
  end
  return out, pulls
end

-- A cloud's half extents (axis-aligned box of the tilted, scaled cloud);
-- w, h: the frame's size (CLOUD_W, CLOUD_H when not given).
function M.half_extents(sx, sy, tilt, w, h)
  local cw, ch = (w or M.CLOUD_W) * sx, (h or M.CLOUD_H) * sy
  local co, si = math.cos(tilt), math.abs(math.sin(tilt))
  return (cw * co + ch * si) / 2, (cw * si + ch * co) / 2
end

-- The most a cloud ever moves along its edge: drift sway plus hover part.
local function reach_along(L)
  return L.drift * M.DRIFT_PERIOD / (2 * math.pi) + M.CLOUD_PART * L.part
end

local function dist_to(c, x, y)
  local dx = math.max(c.x - x, 0, x - (c.x + c.w))
  local dy = math.max(c.y - y, 0, y - (c.y + c.h))
  return math.sqrt(dx * dx + dy * dy)
end

M.OVERLAP_SAMPLES = 8       -- the box is checked at (n + 1)^2 points

-- How deep (px) a box reaches into the bright area: at each of its sample
-- points in a live cell, the distance to the nearest cell that isn't live.
function M.bright_overlap(cells, x, y, hx, hy)
  local worst, n = 0, M.OVERLAP_SAMPLES
  for a = 0, n do
    for b = 0, n do
      local px, py = x - hx + 2 * hx * a / n, y - hy + 2 * hy * b / n
      local lit = false
      for _, c in ipairs(cells) do
        if c.kind == "live" and inside(c, px, py) then lit = true break end
      end
      if lit then
        local d = math.huge
        for _, c in ipairs(cells) do
          if c.kind ~= "live" then d = math.min(d, dist_to(c, px, py)) end
        end
        if d > worst then worst = d end
      end
    end
  end
  return worst
end

-- How far (px) a box spills past an area: at each of its sample points
-- outside every cell of `area` (a list of cells), the distance to the
-- nearest one. 0 when the box lies wholly in the area. Points off the world
-- rect w (when given) don't count: nothing is drawn there.
function M.spill(area, x, y, hx, hy, w)
  local worst, n = 0, M.OVERLAP_SAMPLES
  for a = 0, n do
    for b = 0, n do
      local px, py = x - hx + 2 * hx * a / n, y - hy + 2 * hy * b / n
      if not (w and not inside(w, px, py)) then
        local d = math.huge
        for _, c in ipairs(area) do
          d = math.min(d, dist_to(c, px, py))
          if d <= 0 then break end
        end
        if d > worst then worst = d end
      end
    end
  end
  return worst
end

-- The cells of one kind (and owner, when given): a hit area.
local function area_of(cells, kind, owner)
  local out = {}
  for _, c in ipairs(cells) do
    if c.kind == kind and (owner == nil or c.owner == owner) then out[#out + 1] = c end
  end
  return out
end

-- The cloud bank: a list of { game, seg, layer, x, y (rest centre), tx,
-- ty (unit tangent), nx, ny, sx, sy, flip, r, a, shade, ph, ph2, side
-- (-1 or 1: which way it parts), frame (index in frames), w, h }. frames:
-- { { w, h }, ... } the cloud frames' sizes, taken in turn (default one of
-- CLOUD_W x CLOUD_H). No cloud's box, with its sway, drift and part,
-- reaches more than CLOUD_SPILL past its own game's hit area (its dark
-- cells: not over the sea, the bright area or another game), or meets a
-- shared corner of the live game (pull_boxes; its edge's clouds sit pull px
-- off it). An absent realm's edge clouds reach ABSENT_STRADDLE past its
-- cells instead (over the cut). Pure.
function M.cloud_layout(o, frames)
  if not (frames and #frames > 0) then frames = { { w = M.CLOUD_W, h = M.CLOUD_H } } end
  local segs, pulls = M.segments(o)
  local cells = M.cells(o)
  local areas = {}
  -- absent sides have their own budget: a dark realm's bank stays as it was
  local total, ab_total = 0, 0
  for _, s in ipairs(segs) do
    if s.absent then ab_total = ab_total + s.len else total = total + s.len end
  end
  local dark_spacing = math.max(M.CLOUD_SPACING, total / M.MAX_CLOUDS)
  local ab_spacing = math.max(M.CLOUD_SPACING, ab_total / M.ABSENT_EDGE_MAX)
  local shares = 0
  for _, L in ipairs(M.CLOUD_LAYERS) do shares = shares + L.share end
  local r = rng(M.SEED)
  local out = {}
  local turn = 0
  for _, s in ipairs(segs) do
    local spacing = s.absent and ab_spacing or dark_spacing
    local count = math.max(1, math.floor(s.len / spacing))
    local tx, ty = (s.x1 - s.x0) / s.len, (s.y1 - s.y0) / s.len
    for i = 1, count do
      turn = turn + 1
      local fi = (turn - 1) % #frames + 1
      local fw, fh = frames[fi].w, frames[fi].h
      local pick, li = r() * shares, #M.CLOUD_LAYERS
      for k, L in ipairs(M.CLOUD_LAYERS) do
        if pick < L.share then li = k break end
        pick = pick - L.share
      end
      local L = M.CLOUD_LAYERS[li]
      local sx = lerp(L.scale[1], L.scale[2], r())
      local sy = sx * lerp(L.squash[1], L.squash[2], r())
      local tilt = (r() * 2 - 1) * L.tilt
      local hx, hy = M.half_extents(sx, sy, tilt, fw, fh)
      local half_n = (s.nx ~= 0) and hx or hy
      local near = half_n + M.CLOUD_SWAY + (s.pull or -M.CLOUD_SPILL)
      -- an absent side's clouds straddle its cut
      local spill_max = s.absent and M.ABSENT_STRADDLE or M.CLOUD_SPILL
      if s.absent then near = near + M.CLOUD_SPILL - M.ABSENT_STRADDLE end
      local reach = lerp(L.reach[1], L.reach[2], r())
      local depth = lerp(near, math.max(near, M.CLOUD_REACH_MAX), reach)
      local along = (i - 0.5) * s.len / count + (r() - 0.5) * 0.8 * s.len / count
      local x = s.x0 + tx * along + s.nx * depth
      local y = s.y0 + ty * along + s.ny * depth
      local move = reach_along(L)
      local ex = hx + math.abs(tx) * move + math.abs(s.nx) * M.CLOUD_SWAY
      local ey = hy + math.abs(ty) * move + math.abs(s.ny) * M.CLOUD_SWAY
      local c = {
        game = s.absent and "sea" or s.game, absent = s.absent and s.game or nil,
        seg = s, layer = li, x = x, y = y, tx = tx, ty = ty, nx = s.nx, ny = s.ny,
        sx = sx, sy = sy, flip = r() < 0.5 and -1 or 1, r = tilt,
        a = lerp(L.alpha[1], L.alpha[2], r()),
        shade = math.floor(lerp(L.shade[1], L.shade[2], r()) + 0.5),
        ph = r() * 2 * math.pi, ph2 = r() * 2 * math.pi,
        side = along < s.len / 2 and -1 or 1, hx = hx, hy = hy, ex = ex, ey = ey,
        frame = fi, w = fw, h = fh,
      }
      if s.absent then c.a = M.ABSENT_CLOUD_A end
      local akey = (s.absent and "absent:" or "dark:") .. s.game
      areas[akey] = areas[akey] or area_of(cells, s.absent and "absent" or "dark", s.game)
      local area = areas[akey]
      local clear = M.spill(area, x, y, ex, ey, o.world) <= M.CLOUD_SPILL
      if s.absent then clear = M.spill(area, x, y, ex, ey, o.world) <= spill_max end
      if not clear then
        -- an end slot slides along its edge until its box is off the ends
        -- (half the spill in), or to the edge's middle when it can't be
        local et = math.abs(tx) * ex + math.abs(ty) * ey
        local lo, hi = et - M.CLOUD_SPILL / 2, s.len - et + M.CLOUD_SPILL / 2
        local a2 = lo <= hi and clamp(along, lo, hi) or s.len / 2
        if a2 ~= along then
          x, y = s.x0 + tx * a2 + s.nx * depth, s.y0 + ty * a2 + s.ny * depth
          c.x, c.y, c.side = x, y, a2 < s.len / 2 and -1 or 1
          clear = M.spill(area, x, y, ex, ey, o.world) <= spill_max
        end
      end
      for _, p in ipairs(pulls) do
        if meets(p, x - ex, y - ey, x + ex, y + ey) then clear = false end
      end
      if clear then out[#out + 1] = c end
    end
  end
  return out
end

-- The coming-soon blanket: cloud_layout's entries (game "sea", soon = true,
-- tangent x, normal y, no part: the sea group is never hovered) on a
-- jittered SOON_STEP grid over o.coming_soon, each centre clamped so its box
-- with sway and drift stays in the corner's own cells but for CLOUD_SPILL,
-- none meeting a shared corner of the live game; at most SOON_MAX. Pure.
-- An inner cloud in the PEEK ellipse gets peek = { dx, dy }: its slide at a
-- full peek, halved or 0 when the slid box would spill (see below).

-- The citadel's world point in o.coming_soon, else nil. Pure.
function M.soon_peek_spot(o)
  local q = type(o) == "table" and o.coming_soon
  if not (type(q) == "table" and finite(q.x) and finite(q.y) and finite(q.w) and finite(q.h)
      and q.w > 0 and q.h > 0) then
    return nil
  end
  return q.x + M.SOON_PEEK_FX * q.w, q.y + M.SOON_PEEK_FY * q.h
end

local function peek_slide(o, area, pulls, x, y, ex, ey, cx, cy)
  local ux, uy = x - cx, y - cy
  local len = math.sqrt(ux * ux + uy * uy)
  if len < 1 then ux, uy, len = 1, 0, 1 end
  ux, uy = ux / len, uy / len
  for _, s in ipairs({ 1, 0.5 }) do
    local dx, dy = ux * M.SOON_PEEK_PUSH * s, uy * M.SOON_PEEK_PUSH * s
    local px, py = x + dx, y + dy
    local ok = M.spill(area, px, py, ex, ey, o.world) <= M.CLOUD_SPILL
    for _, p in ipairs(pulls) do
      if meets(p, px - ex, py - ey, px + ex, py + ey) then ok = false end
    end
    if ok then return { dx = dx, dy = dy } end
  end
  return { dx = 0, dy = 0 }
end

-- The blanket over the cells of `kind` in rect q (kind "absent": of the
-- game `owner` only), a jittered step_x x step_y grid, at most `max`. Kind
-- "soon" is the coming-soon corner (SOON_ALPHA, the peek); any other kind is
-- an absent realm (ABSENT_CLOUD_A, never a peek; c.absent = its game). Pure.
function M.blanket_layout(o, frames, q, kind, step_x, step_y, max, seed, owner)
  if not (frames and #frames > 0) then frames = { { w = M.CLOUD_W, h = M.CLOUD_H } } end
  if not (type(q) == "table" and finite(q.x) and finite(q.y) and finite(q.w) and finite(q.h)
      and q.w > 0 and q.h > 0) then
    return {}
  end
  local area = area_of(M.cells(o), kind, owner)
  if #area == 0 then return {} end
  local soon = kind == "soon"
  local alpha = soon and M.SOON_ALPHA or { M.ABSENT_CLOUD_A, M.ABSENT_CLOUD_A }
  local pulls = live_pulls(o)
  local nx = math.max(1, math.ceil(q.w / step_x))
  local ny = math.max(1, math.ceil(q.h / step_y))
  local r = rng(seed)
  local out, turn, sp = {}, 0, M.CLOUD_SPILL
  local pcx, pcy
  if soon then pcx, pcy = M.soon_peek_spot(o) end
  for j = 1, ny do
    for i = 1, nx do
      turn = turn + 1
      local fi = (turn - 1) % #frames + 1
      local fw, fh = frames[fi].w, frames[fi].h
      local li = turn % 2 + 1   -- the two back layers' drift
      local L = M.CLOUD_LAYERS[li]
      -- the side columns smaller: their puffs reach the corner's side edges
      local sc = (i == 1 or i == nx) and M.SOON_EDGE_SCALE or M.SOON_SCALE
      local sx = lerp(sc[1], sc[2], r())
      local sy = sx * lerp(0.8, 1.0, r())
      local tilt = (r() * 2 - 1) * M.SOON_TILT
      local hx, hy = M.half_extents(sx, sy, tilt, fw, fh)
      local ex = hx + L.drift * M.DRIFT_PERIOD / (2 * math.pi)
      local ey = hy + M.CLOUD_SWAY
      local x = q.x + (i - 0.5 + (r() - 0.5) * 0.6) * q.w / nx
      local y = q.y + (j - 0.5 + (r() - 0.5) * 0.6) * q.h / ny
      local k = sp / 2   -- clamped half the spill in (no float edge case)
      if 2 * (ex - k) <= q.w then x = clamp(x, q.x + ex - k, q.x + q.w - ex + k) end
      if 2 * (ey - k) <= q.h then y = clamp(y, q.y + ey - k, q.y + q.h - ey + k) end
      -- off a live shared corner the shortest way (the spill gate below
      -- drops it when that leaves the corner)
      for _, p in ipairs(pulls) do
        if meets(p, x - ex, y - ey, x + ex, y + ey) then
          local up, down = y + ey - p.y0, p.y1 - (y - ey)
          local left, right = x + ex - p.x0, p.x1 - (x - ex)
          local m = math.min(up, down, left, right) + 1
          if m == up + 1 then y = y - m elseif m == down + 1 then y = y + m
          elseif m == left + 1 then x = x - m else x = x + m end
        end
      end
      local c = {
        game = "sea", soon = soon or nil, absent = (not soon) and owner or nil,
        layer = li, x = x, y = y, tx = 1, ty = 0, nx = 0, ny = 1,
        sx = sx, sy = sy, flip = r() < 0.5 and -1 or 1, r = tilt,
        a = lerp(alpha[1], alpha[2], r()),
        shade = math.floor(lerp(M.SOON_SHADE[1], M.SOON_SHADE[2], r()) + 0.5),
        ph = r() * 2 * math.pi, ph2 = r() * 2 * math.pi, side = 1,
        hx = hx, hy = hy, ex = ex, ey = ey, frame = fi, w = fw, h = fh,
      }
      local clear = #out < max and M.spill(area, x, y, ex, ey) <= sp
      for _, p in ipairs(pulls) do
        if meets(p, x - ex, y - ey, x + ex, y + ey) then clear = false end
      end
      if clear then
        -- the outer ring (edge rows and columns) never peeks
        c.ring = i == 1 or i == nx or j == 1 or j == ny
        if pcx then
          local ix, iy = (x - pcx) / M.SOON_PEEK_RX, (y - pcy) / M.SOON_PEEK_RY
          if not c.ring and ix * ix + iy * iy <= 1 then
            c.peek = peek_slide(o, area, pulls, x, y, ex, ey, pcx, pcy)
          end
        end
        out[#out + 1] = c
      end
    end
  end
  return out
end

function M.soon_layout(o, frames)
  return M.blanket_layout(o, frames, o.coming_soon, "soon", M.SOON_STEP_X, M.SOON_STEP_Y,
    M.SOON_MAX, M.SOON_SEED)
end

-- A cloud's opaque core: its centre's offset from the cloud's centre (flip
-- and tilt applied) and its half size, in world px. Pure.
function M.absent_core(sx, sy, flip, tilt, w, h)
  local k = M.ABSENT_CORE
  local ox = ((k[1] + k[3]) / 2 - 0.5) * w * sx * flip
  local oy = ((k[2] + k[4]) / 2 - 0.5) * h * sy
  local co, si = math.cos(tilt), math.sin(tilt)
  return ox * co - oy * si, ox * si + oy * co, (k[3] - k[1]) * w * sx / 2,
    (k[4] - k[2]) * h * sy / 2
end

-- An absent game's blanket: entries as cloud_layout's (game "sea", absent =
-- the game, tangent x, normal y, core = { ox, oy, hx, hy }); per run of absent
-- cells, grown ABSENT_BLEED (past the world's edge too, so the realm's
-- outer edge is covered as its cut is), a staggered grid of cores that
-- covers it, each core with its drift and sway kept in the grown run; at
-- most ABSENT_MAX. No hover, no part, no peek. Pure.
function M.absent_layout(o, frames, game)
  if not (frames and #frames > 0) then frames = { { w = M.CLOUD_W, h = M.CLOUD_H } } end
  local k, sc, b = M.ABSENT_CORE, M.ABSENT_SCALE, M.ABSENT_BLEED
  local cw, ch = math.huge, math.huge
  for _, f in ipairs(frames) do
    cw = math.min(cw, (k[3] - k[1]) * f.w * sc[1])
    ch = math.min(ch, (k[4] - k[2]) * f.h * sc[1])
  end
  local step_x, step_y = cw * M.ABSENT_STEP_KX, ch * M.ABSENT_STEP_KY
  -- side by side cells of one row band are one run (no grid seam between)
  -- (cells come a column at a time, left to right)
  local runs = {}
  for _, c in ipairs(area_of(M.cells(o), "absent", game)) do
    local run
    for _, p in ipairs(runs) do
      if p.y == c.y and p.h == c.h and math.abs(p.x + p.w - c.x) < 1e-6 then run = p end
    end
    if run then
      run.w = c.x + c.w - run.x
    else
      runs[#runs + 1] = { x = c.x, y = c.y, w = c.w, h = c.h }
    end
  end
  local r = rng(M.ABSENT_SEED)
  local out, turn = {}, 0
  for _, cell in ipairs(runs) do
    local x0, y0 = cell.x - b, cell.y - b
    local x1, y1 = cell.x + cell.w + b, cell.y + cell.h + b
    local gw, gh = x1 - x0, y1 - y0
    local nx = math.max(1, math.ceil(gw / step_x))
    local ny = math.max(1, math.ceil(gh / step_y))
    for j = 1, ny do
      -- odd rows sit half a step over, one more column (both ends clamped)
      local shift = j % 2 == 0 and 0 or 0.5
      for i = j % 2 == 0 and 0 or 1, nx do
        if #out >= M.ABSENT_MAX then return out end
        turn = turn + 1
        local fi = (turn - 1) % #frames + 1
        local fw, fh = frames[fi].w, frames[fi].h
        local li = 1   -- the slowest drift: a core that sways less reaches the cut
        local L = M.CLOUD_LAYERS[li]
        local sx = lerp(sc[1], sc[2], r())
        local sy = sx * lerp(1, 1.1, r())
        local tilt = (r() * 2 - 1) * M.ABSENT_TILT
        local flip = r() < 0.5 and -1 or 1
        local ox, oy, chx, chy = M.absent_core(sx, sy, flip, tilt, fw, fh)
        local drift = L.drift * M.DRIFT_PERIOD / (2 * math.pi)
        local si, co = math.abs(math.sin(tilt)), math.cos(tilt)
        local cx = chx * co + chy * si + drift
        local cy = chx * si + chy * co + M.CLOUD_SWAY
        local ux = x0 + (i - shift + (r() - 0.5) * 2 * M.ABSENT_JITTER) * gw / nx
        local uy = y0 + (j - 0.5 + (r() - 0.5) * 2 * M.ABSENT_JITTER) * gh / ny
        ux = 2 * cx <= gw and clamp(ux, x0 + cx, x1 - cx) or (x0 + x1) / 2
        uy = 2 * cy <= gh and clamp(uy, y0 + cy, y1 - cy) or (y0 + y1) / 2
        local hx, hy = M.half_extents(sx, sy, tilt, fw, fh)
        out[#out + 1] = {
          game = "sea", absent = game, layer = li, x = ux - ox, y = uy - oy,
          tx = 1, ty = 0, nx = 0, ny = 1, sx = sx, sy = sy, flip = flip, r = tilt,
          a = M.ABSENT_CLOUD_A,
          shade = math.floor(lerp(M.SOON_SHADE[1], M.SOON_SHADE[2], r()) + 0.5),
          ph = r() * 2 * math.pi, ph2 = r() * 2 * math.pi, side = 1,
          hx = hx, hy = hy, ex = hx + drift, ey = hy + M.CLOUD_SWAY, frame = fi,
          w = fw, h = fh, core = { ox = ox, oy = oy, hx = chx, hy = chy },
        }
      end
    end
  end
  return out
end

-- The peek's veil: black rects { x, y, w, h, a (0-255) } nested from the
-- outer band in, each SOON_PEEK_FEATHER / BANDS smaller, cut to the corner;
-- over DARK, at a full peek they come to PEEK_DARK at the citadel on a
-- smoothstep ramp. Empty with no corner. Pure.
function M.soon_veil(o)
  local cx, cy = M.soon_peek_spot(o)
  if not cx then return {} end
  local q = o.coming_soon
  local base, want = M.DARK / 255, M.SOON_PEEK_DARK / 255
  if not (want > base and base < 1) then return {} end
  local total = 1 - (1 - want) / (1 - base)   -- the veil's own alpha at the citadel
  local n, prev, out = M.SOON_PEEK_BANDS, 0, {}
  for k = 1, n do
    local t = k / n
    local ck = total * t * t * (3 - 2 * t)
    local a = 1 - (1 - ck) / (1 - prev)
    prev = ck
    local grow = M.SOON_PEEK_FEATHER * (n - k) / n
    local x0 = math.max(q.x, cx - M.SOON_PEEK_HX - grow)
    local y0 = math.max(q.y, cy - M.SOON_PEEK_HY - grow)
    local x1 = math.min(q.x + q.w, cx + M.SOON_PEEK_HX + grow)
    local y1 = math.min(q.y + q.h, cy + M.SOON_PEEK_HY + grow)
    if x1 > x0 and y1 > y0 then
      out[#out + 1] = { x = x0, y = y0, w = x1 - x0, h = y1 - y0, a = a * 255 }
    end
  end
  return out
end

-- The black alpha (0-255) at world x, y of the corner at peek p (0-1): DARK
-- with the veil's rects over it at alpha a * p (as KUI draws them under a
-- parent of alpha p). The tests' twin of the drawn look.
function M.peek_dark(o, p, x, y)
  local d = M.DARK / 255
  for _, r in ipairs(M.soon_veil(o)) do
    if inside(r, x, y) then d = 1 - (1 - d) * (1 - r.a / 255 * p) end
  end
  return d * 255
end

-- The cloud's centre at time t, hover part p (0-1).
function M.cloud_pos(c, t, p)
  local L = M.CLOUD_LAYERS[c.layer]
  local w = 2 * math.pi / M.DRIFT_PERIOD
  local along = L.drift / w * math.sin(w * t + c.ph) + c.side * M.CLOUD_PART * L.part * p
  local across = M.CLOUD_SWAY * math.sin(t * M.SWAY_RATE + c.ph2)
  return c.x + c.tx * along + c.nx * across, c.y + c.ty * along + c.ny * across
end

-- The soft edge's shader (GLSL 1.20, constant loop bound). Texture coords
-- are world px. u_box: a realm's rect x0, y0, x1, y1; u_cut: the higher
-- realm's rect it lies under (x0 >= x1: none), taken out of its lit shape
-- with the same rounding (fOpIntersectionRound); u_mode 1 a realm, 2 a hard
-- hole (grey, never: not darkened, as the rects leave them); u_dark its
-- darkness now (0-1); u_base DARK (sea, coming soon, every unlit px).
M.SOFT_SRC = [[
extern vec4 u_box[8];
extern vec4 u_cut[8];
extern float u_dark[8];
extern float u_mode[8];
extern float u_base;
extern float u_r;
extern float u_in;
extern float u_out;
float sdbox(vec2 p, vec4 b, float r) {
  vec2 h = (b.zw - b.xy) * 0.5;
  r = min(r, min(h.x, h.y));
  vec2 q = abs(p - (b.xy + b.zw) * 0.5) - h + vec2(r);
  return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
}
vec4 effect(vec4 color, Image tex, vec2 tc, vec2 sc) {
  float d = u_base;
  for (int i = 0; i < 8; i++) {
    bool cut = u_cut[i].x < u_cut[i].z;
    if (u_mode[i] > 1.5) {
      if (sdbox(tc, u_box[i], 0.0) < 0.0 && !(cut && sdbox(tc, u_cut[i], 0.0) < 0.0)) {
        d = 0.0;
      }
    } else if (u_mode[i] > 0.5) {
      float s = sdbox(tc, u_box[i], u_r);
      if (cut) {
        float c = -sdbox(tc, u_cut[i], u_r);
        s = min(-u_r, max(s, c)) + length(max(vec2(u_r + s, u_r + c), 0.0));
      }
      float w = 1.0 - smoothstep(-u_in, u_out, s);
      d = min(d, mix(u_base, u_dark[i], w));
    }
  }
  return vec4(0.0, 0.0, 0.0, d * color.a);
}
]]

-- The shader's sdbox in Lua: signed distance (world px) from x, y to the
-- rect x0..x1, y0..y1 with its corners rounded by r.
local function sdbox(x, y, x0, y0, x1, y1, r)
  local hx, hy = (x1 - x0) * 0.5, (y1 - y0) * 0.5
  r = math.min(r, hx, hy)
  local qx = math.abs(x - (x0 + x1) * 0.5) - hx + r
  local qy = math.abs(y - (y0 + y1) * 0.5) - hy + r
  local ox, oy = math.max(qx, 0), math.max(qy, 0)
  return math.sqrt(ox * ox + oy * oy) + math.min(math.max(qx, qy), 0) - r
end

local function smoothstep(e0, e1, x)
  local t = clamp((x - e0) / (e1 - e0), 0, 1)
  return t * t * (3 - 2 * t)
end

-- finite, ordered x0 < x1, y0 < y1 (what the shader's sdbox can take)
local function good_box(b)
  return finite(b.x0) and finite(b.y0) and finite(b.x1) and finite(b.y1)
    and b.x0 < b.x1 and b.y0 < b.y1
end

-- The shader's boxes, pure: { game, x0, y0, x1, y1, mode (1 realm, 2 hole),
-- cut = the one higher rect in M.order(o) over a hole, or nil }, then the
-- shared corners (pull_boxes: mode 1, pair, game "a+b": the brighter
-- game's darkness), the never strip last (a hole). A realm is never cut:
-- its overlap lies in a shared corner, which is the live game's at rest
-- and on hover and the uncover target's at its end, so the look doesn't
-- hang on the order and uncover's end is the next map's first frame (a
-- realm cut leaves a 1.5 alpha fillet by the corner). nil, why when a
-- hole lies under two rects or there are more than SOFT_MAX (the rects
-- are used then).
function M.soft_boxes(o)
  local rect = {}
  for k, g in ipairs(M.order(o)) do
    local r = M.game_rect(o, g)
    if not (r and finite(r.x) and finite(r.y) and finite(r.w) and finite(r.h)) then
      return nil, tostring(g) .. " bad box"   -- checked before any sum (S685W6G-3)
    end
    rect[k] = { game = g, x0 = r.x, y0 = r.y, x1 = r.x + r.w, y1 = r.y + r.h }
  end
  local list = {}
  for k, b in ipairs(rect) do
    -- an absent realm (world_map greys it too) is never a hole: it
    -- darkens as sea at DARK, as the rects and cells() have it
    local gone = o.absent and o.absent[b.game]
    b.mode = (b.game ~= o.live and o.grey and o.grey[b.game] and not gone) and 2 or 1
    for j = k + 1, #rect do
      if b.mode == 2 and overlaps(b, rect[j]) then
        if b.cut then return nil, b.game .. " under two maps" end
        local u = rect[j]
        b.cut = { x0 = u.x0, y0 = u.y0, x1 = u.x1, y1 = u.y1 }
      end
    end
    list[#list + 1] = b
  end
  for _, p in ipairs(M.pull_boxes(o)) do
    list[#list + 1] = { game = p.pair[1] .. "+" .. p.pair[2], pair = p.pair, mode = 1,
      x0 = p.x0, y0 = p.y0, x1 = p.x1, y1 = p.y1 }
  end
  local n = o.never
  if n then
    if not (finite(n.x) and finite(n.y) and finite(n.w) and finite(n.h)) then
      return nil, "never bad box"
    end
    list[#list + 1] = { game = "never", x0 = n.x, y0 = n.y, x1 = n.x + n.w, y1 = n.y + n.h,
      mode = 2 }
  end
  if #list > M.SOFT_MAX then return nil, #list .. " boxes" end
  for _, b in ipairs(list) do
    if not (good_box(b) and (b.cut == nil or good_box(b.cut))) then
      return nil, tostring(b.game) .. " bad box"
    end
  end
  return list
end

local soft_cache = setmetatable({}, { __mode = "k" })   -- o -> its boxes

-- The shader's alpha (0-255) at world x, y, in Lua (the tests): state[i]
-- the darkness (0-1) of box i of soft_boxes(o), as the shader gets it.
function M.soft_dark(o, state, x, y)
  local boxes = soft_cache[o]
  if not boxes then
    boxes = M.soft_boxes(o) or {}
    soft_cache[o] = boxes
  end
  local base = M.DARK / 255
  local R = M.SOFT_RADIUS
  local d = base
  for i, b in ipairs(boxes) do
    local c = b.cut
    if b.mode == 2 then
      if sdbox(x, y, b.x0, b.y0, b.x1, b.y1, 0) < 0
          and not (c and sdbox(x, y, c.x0, c.y0, c.x1, c.y1, 0) < 0) then
        d = 0
      end
    elseif b.mode == 1 then
      local s = sdbox(x, y, b.x0, b.y0, b.x1, b.y1, R)
      if c then
        local k = -sdbox(x, y, c.x0, c.y0, c.x1, c.y1, R)
        local ux, uy = math.max(R + s, 0), math.max(R + k, 0)
        s = math.min(-R, math.max(s, k)) + math.sqrt(ux * ux + uy * uy)
      end
      local w = 1 - smoothstep(-M.SOFT_IN, M.SOFT_OUT, s)
      d = math.min(d, lerp(base, state[i] or base, w))
    end
  end
  return d * 255
end

-- The seam's shader: the fill tile's world px p (u_tile: its world rect x,
-- y, w, h), e its distance inside each edge of the live map (u_live: x0, y0,
-- x1, y1; left, top, right, bottom), only the fading ones (u_side 1) count.
-- Outside the live map nothing (the fill is there already).
M.SEAM_SRC = [[
extern vec4 u_tile;
extern vec4 u_live;
extern vec4 u_side;
extern float u_w;
vec4 effect(vec4 color, Image tex, vec2 tc, vec2 sc) {
  vec2 p = u_tile.xy + tc * u_tile.zw;
  vec4 e = vec4(p.x - u_live.x, p.y - u_live.y, u_live.z - p.x, u_live.w - p.y);
  vec4 d = mix(vec4(1.0e6), e, u_side);
  float a = 1.0 - smoothstep(0.0, u_w, min(min(d.x, d.y), min(d.z, d.w)));
  a *= step(0.0, min(min(e.x, e.y), min(e.z, e.w)));
  vec4 c = Texel(tex, tc) * color;
  return vec4(c.rgb, c.a * a);
}
]]

local SEAM_SIDES = { "l", "t", "r", "b" }

-- The live map's seam for o: { x0, y0, x1, y1 its rect; l, t, r, b 1 when
-- that edge fades, else 0; ix0, iy0, ix1, iy1 the rect less the band }, or
-- nil (bad rect, or no edge fades). An edge fades when it lies inside the
-- world by more than SEAM_EPS and the SEAM_W strip outside it meets no grey
-- game's map (a grey view is drawn over the fill there).
function M.seam(o)
  local r = M.game_rect(o, o.live)
  local w = o.world
  if not (r and type(w) == "table" and finite(w.x) and finite(w.y) and finite(w.w)
      and finite(w.h) and r.w > 0 and r.h > 0) then
    return nil
  end
  local W, e = M.SEAM_W, M.SEAM_EPS
  local x0, y0, x1, y1 = r.x, r.y, r.x + r.w, r.y + r.h
  local s = { x0 = x0, y0 = y0, x1 = x1, y1 = y1,
    l = x0 > w.x + e and 1 or 0, t = y0 > w.y + e and 1 or 0,
    r = x1 < w.x + w.w - e and 1 or 0, b = y1 < w.y + w.h - e and 1 or 0 }
  local strip = { l = { x0 = x0 - W, y0 = y0, x1 = x0, y1 = y1 },
    t = { x0 = x0, y0 = y0 - W, x1 = x1, y1 = y0 },
    r = { x0 = x1, y0 = y0, x1 = x1 + W, y1 = y1 },
    b = { x0 = x0, y0 = y1, x1 = x1, y1 = y1 + W } }
  for g, on in pairs(o.grey or {}) do
    local q = on and g ~= o.live and M.game_rect(o, g)
    if q then
      for _, k in ipairs(SEAM_SIDES) do
        if meets(strip[k], q.x, q.y, q.x + q.w, q.y + q.h) then s[k] = 0 end
      end
    end
  end
  if s.l + s.t + s.r + s.b == 0 then return nil end
  -- an edge that does not fade does not bound the inner part (a tile flush
  -- with it, a float off, is not in the band)
  local huge = math.huge
  s.ix0 = s.l == 1 and x0 + W or -huge
  s.iy0 = s.t == 1 and y0 + W or -huge
  s.ix1 = s.r == 1 and x1 - W or huge
  s.iy1 = s.b == 1 and y1 - W or huge
  return s
end

-- SEAM_SRC's alpha (0-1) of the fill over the live map at world x, y (its
-- Lua twin, the tests).
function M.seam_alpha(s, x, y)
  local el, et, er, eb = x - s.x0, y - s.y0, s.x1 - x, s.y1 - y
  if math.min(el, et, er, eb) < 0 then return 0 end
  local far = 1e6
  local d = math.min(s.l == 1 and el or far, s.t == 1 and et or far,
    s.r == 1 and er or far, s.b == 1 and eb or far)
  return 1 - smoothstep(0, M.SEAM_W, d)
end

-- True when the world rect x, y, w, h (a fill tile) meets the seam's band:
-- inside the live map, not wholly in the part the band leaves out.
function M.seam_meets(s, x, y, w, h)
  local live = x < s.x1 and s.x0 < x + w and y < s.y1 and s.y0 < y + h
  local inner = x >= s.ix0 and y >= s.iy0 and x + w <= s.ix1 and y + h <= s.iy1
  return live and not inner
end

--------------------------------------------------------------------------------
-- State
--------------------------------------------------------------------------------

M._on = false         -- views attached
M._o = nil            -- attach options
M._order = {}         -- M.order(M._o): the games bottom to top, the live one last
M._layer = nil
M._groups = {}        -- group name -> { view, dark, part, tw, kind }
M._clouds = {}        -- cloud_layout entries, with .view once built
M._frames = {}        -- the live map's cloud frames: { name, w, h, atlas }
M._built = false      -- cloud views made (or none to make)
M._time = 0
M._hover = nil
M._hover_set = nil    -- hover given by set_hover (focus), over the mouse's
M._travel = nil       -- { target, k, pan_s, from_dark, part0, mode = "pan" |
                      -- "uncover", auto (uncover timed by step), done }
M._arrive = nil       -- k while arriving, else nil
M._cam = nil          -- { ox, oy, s } screen px of world 0,0 and px per world px
M._rects = {}
M._bands = {}         -- { view, a } per ramp rect
M._band_lift = 0      -- the live area's darkness the bands were last lifted to
M._views = 0          -- views made by this attach (the cost line)
M._heap_kb = 0        -- Lua heap the attach and the cloud views took (KB)
M._marks = {}         -- { game, group, parent, idx, tint } per M.markers
M._marks_view = nil   -- the layer's slot for them (over the rects)
M._top = nil          -- the layer's last child: labels over the dark and the clouds
M._veil = nil         -- the coming-soon peek's veil (under the clouds), alpha = peek
M._peek = { part = 0, tw = nil }   -- the coming-soon peek (0-1), tweened as a group
M._peeking = false    -- the mouse is on the corner now
M._soon_area = {}     -- the corner's cells (the peek's hit area)
M._failed = {}
M._soft = nil         -- the shader's view while the soft path draws, else nil
M._soft_why = nil     -- why the rects draw instead (the summary)
M._soft_boxes = nil   -- soft_boxes(o) of this attach
M._soft_d = {}        -- each box's darkness now (0-1), sent each frame
M._soft_x, M._soft_y = 0, 0   -- the mesh's offset in the view (-world x, y)
M._sh = nil           -- the compiled shader, kept across attaches
M._sh_err = nil       -- it failed once: not tried again
M._mesh, M._mesh_key = nil, nil   -- the world quad (rebuilt for a new world rect)
M._mesh_w = nil       -- its world rect { x0, y0, x1, y1 } (draw_swap_soft's check)
M._sent = nil         -- the boxes the shader's static uniforms hold now
M._seam = nil         -- M.seam(o) of this attach, its uniforms sent (nil: no seam)
M._seam_sh = nil      -- the seam's compiled shader, kept across attaches
M._seam_err = nil     -- it failed once: not tried again
M._seam_n = 0         -- fill tiles the last frame's seam drew
local seam_tile = { 0, 0, 0, 0 }   -- u_tile, refilled per tile (no table per draw)

-- Defined under "Per frame"; attach calls it for a seamless arrival's first
-- frame, so the name is declared here (a forward local is nil otherwise).
local apply

local function once_error(key, err)
  if M._failed[key] then return end
  M._failed[key] = true
  -- First line only: an engine error message cannot inject forged log lines.
  log.error("%s failed: %s", key, tostring(err):match("^[^\r\n]*"):sub(1, M.ERR_MAX))
end

local function vector()
  -- Not the global v: image_db leaks a table named v.
  return require("klua.vector").v
end

local function pass_clicks(view)
  view.propagate_on_click, view.propagate_on_down, view.propagate_on_up = true, true, true
end

local function popup_open()
  local fe = package.loaded["mod.ui.fuse_edge"]
  local sm = rawget(_G, "screen_map")
  if type(fe) == "table" and type(fe.popup_open) == "function" then
    local ok, open = pcall(fe.popup_open, sm)
    return ok and open == true
  end
  return false
end

local function image_db()
  local ok, I = pcall(require, "klove.image_db")
  if ok and type(I) == "table" then return I end
  return nil
end

-- The live map's own cloud frames that image_db holds now (its atlas is
-- loaded with the map): { name, w, h (design px), atlas }. Reads tables
-- only: never I:s / I:i (I:i decodes a deferred page on the spot).
local function frame_entry(db, entry)
  if type(entry) ~= "table" then return entry, db[entry] end
  for _, alt in ipairs(entry) do
    if type(db[alt]) == "table" then return alt, db[alt] end
  end
  return nil, nil
end

function M.cloud_frames(live)
  local I = image_db()
  local db = I and I.db_atlas
  local out = {}
  if type(db) ~= "table" then return out end
  for _, name in ipairs(M.CLOUD_FRAMES[live] or {}) do
    local ss
    name, ss = frame_entry(db, name)
    if type(ss) == "table" and type(ss.size) == "table" and ss.atlas then
      local k = tonumber(ss.ref_scale) or 1
      out[#out + 1] = { name = name, w = ss.size[1] * k, h = ss.size[2] * k, atlas = ss.atlas }
    end
  end
  return out
end

-- True when every frame's atlas page is already a texture in image_db.
local function frames_ready(frames)
  local I = image_db()
  local imgs = I and I.db_images
  if type(imgs) ~= "table" or #frames == 0 then return false end
  for _, f in ipairs(frames) do
    local e = imgs[f.atlas]
    if not (type(e) == "table" and e[1] ~= nil) then return false end
  end
  return true
end

local function frame_names()
  local list = {}
  for _, f in ipairs(M._frames) do list[#list + 1] = f.name end
  return #list > 0 and table.concat(list, ",") or "none"
end

local function build_clouds()
  local kb0 = collectgarbage("count")
  local KImageView = rawget(_G, "KImageView")
  local v = vector()
  for _, c in ipairs(M._clouds) do
    local cv = KImageView:new(M._frames[c.frame].name)
    cv.anchor = v(cv.size.x / 2, cv.size.y / 2)
    cv.scale = v(c.sx * c.flip, c.sy)
    cv.r = c.r
    cv.colors.tint = { c.shade, c.shade, c.shade, 255 }
    cv.pos = v(c.x, c.y)
    cv.alpha = 0
    pass_clicks(cv)
    M._groups[c.game].clouds:add_child(cv)
    c.view = cv
  end
  M._built = true
  M._views = M._views + #M._clouds
  M._heap_kb = M._heap_kb + math.max(0, collectgarbage("count") - kb0)
  log.info("clouds built: %d frame=%s (the live map's loaded atlas, no new image)"
    .. " views=%d heap_kb=%d", #M._clouds, frame_names(), M._views, math.floor(M._heap_kb + 0.5))
end

local function click(game)
  local g = M._groups[game]
  if not (M._on and g and g.kind == "dark") then return end
  if M._busy or M._travel or M._arrive or popup_open() then return end
  log.info("travel %s (click on its dark area)", game)
  local fn = M._o.on_travel
  if type(fn) == "function" then
    local ok, err = pcall(fn, game)
    if not ok then once_error("on_travel", err) end
  end
end

local function graphics()
  local love = rawget(_G, "love")
  local G = type(love) == "table" and love.graphics
  return type(G) == "table" and G or nil
end

-- The boxes' uniforms (only when the boxes change: an attach, or a swap
-- draw then the attached view again); M._sent = boxes once all went.
local function send_static(sh, boxes)
  M._sent = nil
  local bx, cx, md, dk = {}, {}, {}, {}
  for i = 1, M.SOFT_MAX do
    local b, c = boxes[i], boxes[i] and boxes[i].cut
    bx[i] = b and { b.x0, b.y0, b.x1, b.y1 } or { 0, 0, 0, 0 }
    cx[i] = c and { c.x0, c.y0, c.x1, c.y1 } or { 1, 0, 0, 0 }
    md[i] = b and b.mode or 0
    dk[i] = unit(M.DARK / 255)
  end
  sh:send("u_box", unpack(bx))
  sh:send("u_cut", unpack(cx))
  sh:send("u_mode", unpack(md))
  sh:send("u_dark", unpack(dk))
  sh:send("u_base", unit(M.DARK / 255))
  sh:send("u_r", M.SOFT_RADIUS)
  sh:send("u_in", M.SOFT_IN)
  sh:send("u_out", M.SOFT_OUT)
  M._sent = boxes
end

-- The feather's constants as the shader can take them (finite, in < out).
local function good_constants()
  return finite(M.SOFT_IN) and finite(M.SOFT_OUT) and finite(M.SOFT_RADIUS)
    and M.SOFT_IN >= 0 and M.SOFT_OUT > 0 and M.SOFT_IN + M.SOFT_OUT > 0
    and M.SOFT_RADIUS >= 0
end

-- The shader path for o: boxes, mesh; else nil, why (the rects draw). The
-- shader compiles once (kept on M); pcalls only, nothing pushed or drawn.
local function soft_setup(o)
  local G = graphics()
  if not (G and type(G.newShader) == "function" and type(G.newMesh) == "function"
      and type(G.getShader) == "function" and type(G.setShader) == "function") then
    return nil, "no shader"
  end
  if not good_constants() then return nil, "bad soft constants" end
  local boxes, why = M.soft_boxes(o)
  if not boxes then return nil, why end
  if not M._sh then
    if M._sh_err then return nil, "shader failed" end
    local ok, sh = pcall(G.newShader, M.SOFT_SRC)
    if not (ok and sh) then
      M._sh_err = true
      once_error("soft", sh)
      return nil, "shader failed"
    end
    M._sh = sh
  end
  local w = o.world
  local x0, y0, x1, y1 = w.x, w.y, w.x + w.w, w.y + w.h
  local key = string.format("%.3f:%.3f:%.3f:%.3f", x0, y0, x1, y1)
  if not (M._mesh and M._mesh_key == key) then
    local ok, mesh = pcall(G.newMesh, { { x0, y0, x0, y0 }, { x1, y0, x1, y0 },
      { x1, y1, x1, y1 }, { x0, y1, x0, y1 } }, "fan", "static")
    if not (ok and mesh) then
      once_error("soft mesh", mesh)
      return nil, "mesh failed"
    end
    M._mesh, M._mesh_key, M._mesh_w = mesh, key, { x0, y0, x1, y1 }
  end
  local ok, err = pcall(send_static, M._sh, boxes)
  if not ok then
    once_error("soft send", err)
    return nil, "send failed"
  end
  for i = 1, M.SOFT_MAX do M._soft_d[i] = unit(M.DARK / 255) end
  soft_cache[o] = boxes
  return boxes
end

-- A send or draw failed: the shader path ends (the next attach draws the
-- rects; no error string made each frame).
local function soft_off(key, err)
  M._sh, M._sh_err, M._sent = nil, true, nil
  once_error(key, err)
end

-- The seam for o on the shader path: its shader (compiled once) and its
-- static uniforms; M._seam stays nil when o has no seam or anything fails
-- (the map's edge is drawn as before).
local function seam_setup(o)
  M._seam = nil
  local s = M.seam(o)
  local G = graphics()
  if not (s and G) or M._seam_err then return end
  if not M._seam_sh then
    local ok, sh = pcall(G.newShader, M.SEAM_SRC)
    if not (ok and sh) then
      M._seam_err = true
      return once_error("seam", sh)
    end
    M._seam_sh = sh
  end
  local sh = M._seam_sh
  local ok, err = pcall(function()
    sh:send("u_live", { s.x0, s.y0, s.x1, s.y1 })
    sh:send("u_side", { s.l, s.t, s.r, s.b })
    sh:send("u_w", M.SEAM_W)
  end)
  if not ok then
    M._seam_sh, M._seam_err = nil, true
    return once_error("seam send", err)
  end
  M._seam = s
end

-- One fill tile e ({ image, x, y, w, h, pw, ph }) through the seam's
-- shader when it meets the band. false when a send or draw failed (the
-- seam ends for good, logged once).
local function seam_tile_draw(G, sh, e)
  if not (type(e) == "table" and e.image and finite(e.x) and finite(e.y) and finite(e.w)
      and finite(e.h) and finite(e.pw) and finite(e.ph) and e.pw > 0 and e.ph > 0
      and M.seam_meets(M._seam, e.x, e.y, e.w, e.h)) then
    return true
  end
  seam_tile[1], seam_tile[2], seam_tile[3], seam_tile[4] = e.x, e.y, e.w, e.h
  local ok, err = pcall(sh.send, sh, "u_tile", seam_tile)
  if ok then
    ok, err = pcall(G.draw, e.image, e.x + M._soft_x, e.y + M._soft_y, 0, e.w / e.pw, e.h / e.ph)
  end
  if not ok then
    M._seam, M._seam_sh, M._seam_err = nil, nil, true
    once_error("seam draw", err)
    return false
  end
  M._seam_n = M._seam_n + 1
  return true
end

-- The fill over the live map's inner edge, before the dark (so it darkens
-- with the map): each resident tile of the unified (v4) fill meeting the
-- band, as world_map places them. The cache is read, never loaded here.
-- Leaves the seam's shader set (the caller sets its own next).
local function seam_draw(G)
  M._seam_n = 0
  local sh = M._seam_sh
  local c = package.loaded["mod.coop.world_cache"]
  if not (M._seam and sh and type(c) == "table" and type(c.unified) == "function"
      and type(c.visible) == "function") then
    return
  end
  local ok_u, unified = pcall(c.unified)
  local ok_v, tiles = pcall(c.visible)
  if not (ok_u and unified == true and ok_v and type(tiles) == "table") then return end
  G.setShader(sh)
  for _, e in ipairs(tiles) do
    if not seam_tile_draw(G, sh, e) then return end
  end
end

-- The shader view's _draw_self, inside KView:draw's own push/pop (pushes
-- nothing; no canvas, scissor or stencil). The darkness goes as varargs
-- (no table); the game's shader is set back whatever happens.
local function soft_draw()
  local sh, mesh, G = M._sh, M._mesh, graphics()
  if not (M._soft and sh and mesh and G) then return end
  if M._sent ~= M._soft_boxes then   -- a swap draw sent its own boxes
    local ok, err = pcall(send_static, sh, M._soft_boxes)
    if not ok then return soft_off("soft send", err) end
  end
  local d = M._soft_d
  local prev = G.getShader()
  seam_draw(G)
  G.setShader(sh)
  local ok, err = pcall(sh.send, sh, "u_dark", d[1], d[2], d[3], d[4], d[5], d[6], d[7], d[8])
  if ok then
    ok, err = pcall(G.draw, mesh, M._soft_x, M._soft_y)
    if not ok then soft_off("soft draw", err) end
  else
    soft_off("soft draw", err)
  end
  G.setShader(prev)
end

local swap_cache = setmetatable({}, { __mode = "k" })   -- o -> { target, boxes, dk }

-- The swap's boxes and darkness for o: the target realm 0, every other
-- realm DARK (holes are 0 in the shader); boxes nil when o has none.
local function swap_state(o, target)
  local e = swap_cache[o]
  if e and e.target == target then return e end
  e = { target = target, boxes = M.soft_boxes(o) }
  if e.boxes then
    e.dk = {}
    for i = 1, M.SOFT_MAX do
      local b = e.boxes[i]
      local lit = b and b.mode == 1
        and (b.game == target or (b.pair ~= nil and has(b.pair, target)))
      e.dk[i] = lit and 0 or unit(M.DARK / 255)
    end
  end
  swap_cache[o] = e
  return e
end

local function mesh_fits(w)
  local m = M._mesh_w
  return m ~= nil and type(w) == "table" and w.x == m[1] and w.y == m[2]
    and w.x + w.w == m[3] and w.y + w.h == m[4]
end

-- world_move's seamless swap frames: world_dark's look once the uncover of
-- target ended (target bright, the rest at DARK, the same feather), drawn
-- with the cached shader and mesh at world 0,0 under the caller's world
-- transform. Pushes nothing; the shader and colour are set back. o =
-- world_dark's attach options with target live. false (nothing drawn) when
-- there is no compiled shader, the mesh is for another world rect or o has
-- no soft boxes: the caller draws its rects then.
function M.draw_swap_soft(o, target)
  local sh, mesh, G = M._sh, M._mesh, graphics()
  if not (sh and mesh and G and type(o) == "table" and good_constants()) then return false end
  if not mesh_fits(o.world) then return false end
  local ok0, e = pcall(swap_state, o, target or o.live)
  if not (ok0 and e and e.boxes) then return false end
  if M._sent ~= e.boxes then
    local ok, err = pcall(send_static, sh, e.boxes)
    if not ok then
      soft_off("soft swap send", err)
      return false
    end
  end
  local d = e.dk
  local r, g, b, a
  if type(G.getColor) == "function" then r, g, b, a = G.getColor() end
  local prev_sh = G.getShader()
  G.setShader(sh)
  G.setColor(255, 255, 255, 255)
  local ok, err = pcall(sh.send, sh, "u_dark", d[1], d[2], d[3], d[4], d[5], d[6], d[7], d[8])
  if ok then ok, err = pcall(G.draw, mesh, 0, 0) end
  G.setShader(prev_sh)
  if r then G.setColor(r, g, b, a) end
  if not ok then soft_off("soft swap draw", err) end
  return ok == true
end

-- One group per dark game, the live area and the sea (no rects); a dark
-- cell gets a hit view (no colour) that takes the click.
local function soft_groups(o, KView, v, new_group)
  local hits = 0
  for _, c in ipairs(M.cells(o)) do
    local name
    if c.kind == "live" then
      name = "live"
    elseif c.kind == "sea" or c.kind == "soon" or c.kind == "absent" then
      name = "sea"   -- absent: no hit view, never a travel
    elseif c.kind == "dark" then
      name = c.owner
    end
    if name then
      local g = M._groups[name] or new_group(name)
      g.cells[#g.cells + 1] = c
      if g.kind == "dark" then
        local hv = KView:new(v(c.w, c.h))
        hv.pos = v(c.x, c.y)
        hv.propagate_on_click, hv.propagate_on_down, hv.propagate_on_up = false, false, false
        hv.on_click = function() click(name) end
        g.view:add_child(hv)
        hits = hits + 1
      end
    end
  end
  return hits
end

local function names(kind)
  local list = {}
  for _, g in ipairs(M._o.order) do
    local grp = M._groups[g]
    if kind == "grey" and M._o.grey and M._o.grey[g] and g ~= M._o.live then
      list[#list + 1] = g
    elseif kind == "absent" and M._o.absent and M._o.absent[g] and g ~= M._o.live then
      list[#list + 1] = g
    elseif kind == "dark" and grp and grp.kind == "dark" then
      list[#list + 1] = g
    end
  end
  return #list > 0 and table.concat(list, ",") or "none"
end

function M.summary()
  if not M._o then return "off" end
  return string.format("on %s bright=%s dark=%s grey=%s clouds=%d rects=%d soft=%s absent=%s",
    M._o.live, M._o.live, names("dark"), names("grey"), #M._clouds, #M._rects,
    M._soft and "1" or ("0 (" .. tostring(M._soft_why) .. ")"), names("absent"))
end

local function attach(world, o)
  local kb0 = collectgarbage("count")
  local KView = rawget(_G, "KView")
  local v = vector()
  M._o, M._groups, M._clouds, M._built, M._time = o, {}, {}, false, 0
  M._order = M.order(o)
  M._hover, M._travel, M._busy, M._hover_set = nil, nil, false, nil
  M._bands, M._band_lift, M._views, M._heap_kb = {}, 0, 0, 0
  M._arrive = o.arriving and 0 or nil
  local layer = KView:new(v(0, 0))
  pass_clicks(layer)
  local function new_group(name)
    local kind = name == "live" and "live" or (name == "sea" and "sea" or "dark")
    local gv = KView:new(v(0, 0))
    pass_clicks(gv)
    local cl = KView:new(v(0, 0))
    pass_clicks(cl)
    local g = { view = gv, clouds = cl, kind = kind, part = 0, tw = nil, cells = {},
      dark = kind == "live" and 0 or M.DARK }
    M._groups[name] = g
    return g
  end
  -- the shader (one view under every group, the markers and the clouds),
  -- else the rects
  M._soft, M._soft_why, M._soft_boxes = nil, nil, nil
  local boxes, why = soft_setup(o)
  local soft_views = 0
  if boxes then
    M._rects, M._soft_boxes = {}, boxes
    soft_views = 1 + soft_groups(o, KView, v, new_group)
    local w = o.world
    local soft = KView:new(v(w.w, w.h))
    soft.pos = v(w.x, w.y)
    pass_clicks(soft)
    soft._draw_self = soft_draw
    layer:add_child(soft)
    M._soft, M._soft_x, M._soft_y = soft, -w.x, -w.y
    seam_setup(o)
  else
    M._seam = nil
    M._soft_why = why
    M._rects = M.rects(o)
  end
  local seen = {}
  for _, r in ipairs(M._rects) do
    local g = M._groups[r.group] or new_group(r.group)
    local rv = KView:new(v(r.w, r.h))
    rv.pos = v(r.x, r.y)
    rv.colors.background = { 0, 0, 0, r.a }
    if g.kind == "dark" then
      local game = r.group
      rv.propagate_on_click, rv.propagate_on_down, rv.propagate_on_up = false, false, false
      rv.on_click = function() click(game) end
    else
      pass_clicks(rv)
    end
    g.view:add_child(rv)
    if r.ramp then M._bands[#M._bands + 1] = { view = rv, a = r.a } end
    if not seen[r.cell] then
      seen[r.cell] = true
      g.cells[#g.cells + 1] = r.cell
    end
  end
  -- Order: sea, the dark games, the live area; the clouds over all rects.
  local order = { "sea" }
  for _, g in ipairs(M._order) do order[#order + 1] = g end
  order[#order + 1] = "live"
  local groups = 0
  for _, name in ipairs(order) do
    if M._groups[name] then
      layer:add_child(M._groups[name].view)
      groups = groups + 1
    end
  end
  M._marks, M._marks_view = {}, KView:new(v(0, 0))
  pass_clicks(M._marks_view)
  layer:add_child(M._marks_view)
  -- the peek's veil over the corner's dark, under its clouds
  M._peek, M._peeking, M._veil = { part = 0, tw = nil }, false, nil
  M._soon_area = area_of(M.cells(o), "soon")
  M._absent_area = area_of(M.cells(o), "absent")
  local veil_n = 0
  if M._groups.sea then
    local veil = KView:new(v(0, 0))
    pass_clicks(veil)
    for _, r in ipairs(M.soon_veil(o)) do
      local rv = KView:new(v(r.w, r.h))
      rv.pos = v(r.x, r.y)
      rv.colors.background = { 0, 0, 0, r.a }
      pass_clicks(rv)
      veil:add_child(rv)
      veil_n = veil_n + 1
    end
    veil.alpha, veil.hidden = 0, true
    layer:add_child(veil)
    M._veil = veil
    veil_n = veil_n + 1
  end
  for _, name in ipairs(order) do
    if M._groups[name] then layer:add_child(M._groups[name].clouds) end
  end
  -- world_soon's labels go over the dark and every cloud (in
  -- world_map's top slot, under this layer, its red came out near black)
  M._top = KView:new(v(0, 0))
  pass_clicks(M._top)
  layer:add_child(M._top)
  local live = M._groups.live
  -- a seamless arrival starts bright: uncover already brought it up
  if live then live.dark = (M._arrive and not o.seamless) and M.TRAVEL_DARK or 0 end
  M._frames = M.cloud_frames(o.live)
  if #M._frames > 0 then
    for _, c in ipairs(M.cloud_layout(o, M._frames)) do
      if M._groups[c.game] then M._clouds[#M._clouds + 1] = c end
    end
    if M._groups.sea then
      for _, c in ipairs(M.soon_layout(o, M._frames)) do M._clouds[#M._clouds + 1] = c end
      for _, game in ipairs(o.order) do
        if o.absent and o.absent[game] and game ~= o.live then
          for _, c in ipairs(M.absent_layout(o, M._frames, game)) do
            M._clouds[#M._clouds + 1] = c
          end
        end
      end
    end
  end
  world:add_child(layer)
  if o.lift and o.lift.parent == world then o.lift:order_to_front() end
  M._layer, M._on = layer, true
  M._views = #M._rects + 2 * groups + 3 + soft_views + veil_n
  M._heap_kb = math.max(0, collectgarbage("count") - kb0)
  log.info("%s", M.summary())
  -- the first frame already where uncover ended (every band DARK); the
  -- shader's darkness set before its first draw
  if (M._arrive and o.seamless) or M._soft then apply() end
  if #M._frames == 0 then
    M._built = true
    log.info("clouds built: 0 (no cloud frame in %s's loaded map art) views=%d heap_kb=%d",
      tostring(o.live), M._views, math.floor(M._heap_kb + 0.5))
  end
end

function M.attach(world, opts)
  if type(world) ~= "table" or type(opts) ~= "table" or not opts.live then return false end
  local ok, err = pcall(attach, world, opts)
  if not ok then
    M._on, M._layer, M._soft = false, nil, nil
    once_error("attach", err)
    return false
  end
  return true
end

-- KView:destroy (kui.lua:690-701) empties a view: no children, no colors.
local function destroyed(view)
  return type(view) ~= "table" or view.children == nil
end

-- The other games' markers back where they were, clickable, untinted;
-- the ones the window took with it are left alone.
local function restore_marks()
  local gone = 0
  for _, mk in ipairs(M._marks) do
    local g = mk.group
    if destroyed(g) then
      gone = gone + 1
    else
      if g.parent and not destroyed(g.parent) then g.parent:remove_child(g) end
      if mk.parent and not destroyed(mk.parent) then
        mk.parent:add_child(g, math.min(mk.idx or 1, #mk.parent.children + 1))
      end
      g:enable(true)
    end
  end
  if gone > 0 then log.debug("markers: %d went with the window", gone) end
  M._marks, M._marks_view = {}, nil
end

function M.detach()
  local ok, err = pcall(restore_marks)
  if not ok then
    M._marks, M._marks_view = {}, nil
    once_error("restore markers", err)
  end
  M._on, M._layer, M._soft, M._seam, M._top = false, nil, nil, nil, nil
  M._veil, M._peek, M._peeking, M._soon_area = nil, { part = 0, tw = nil }, false, {}
  for _, c in ipairs(M._clouds) do c.view = nil end
  for _, g in pairs(M._groups) do g.view, g.clouds = nil, nil end
  M._bands = {}
  M._built, M._hover, M._busy, M._hover_set = false, nil, false, nil
  M._travel, M._arrive = nil, nil
end

function M.active()
  return M._on
end

-- The layer view while attached (with opts.lift raised over it, it is not
-- the world's last child).
function M.layer()
  return M._on and M._layer or nil
end

-- The slot over the dark and the clouds (world units, clicks pass) while
-- attached: world_soon's "Coming soon" and realm titles.
function M.top()
  return M._on and not destroyed(M._top) and M._top or nil
end

-- The dark game hovered now (mouse or set_hover), else nil: never the live
-- game, the sea, coming soon or a grey game; nil during a move.
function M.hovered()
  return M._on and M._hover or nil
end

-- The coming-soon peek now (0 at rest, 1 fully parted), 0 while off.
function M.soon_peek()
  return M._on and M._peek.part or 0
end

-- The centre of the largest part of one of cells (of owner, when given)
-- inside vx0..vx1, vy0..vy1, else nil.
local function largest_part(cells, owner, vx0, vy0, vx1, vy1)
  local best, bx, by = 0, nil, nil
  for _, c in ipairs(cells) do
    local x0, y0 = math.max(c.x, vx0), math.max(c.y, vy0)
    local x1, y1 = math.min(c.x + c.w, vx1), math.min(c.y + c.h, vy1)
    if (owner == nil or c.owner == owner) and x1 > x0 and y1 > y0
        and (x1 - x0) * (y1 - y0) > best then
      best, bx, by = (x1 - x0) * (y1 - y0), (x0 + x1) / 2, (y0 + y1) / 2
    end
  end
  return bx, by
end

-- A spot for game's title in the world rect vx0..vx1, vy0..vy1 (the view):
-- the centre of the largest visible part of one of its hit cells, else nil.
function M.title_spot(game, vx0, vy0, vx1, vy1)
  local g = M._on and M._groups[game]
  if not (g and g.kind == "dark" and finite(vx0) and finite(vy0) and finite(vx1)
      and finite(vy1)) then
    return nil
  end
  return largest_part(g.cells, nil, vx0, vy0, vx1, vy1)
end

-- The same spot for an absent game's hover hint (its absent cells), else nil.
function M.absent_spot(game, vx0, vy0, vx1, vy1)
  if not (M._on and game and finite(vx0) and finite(vy0) and finite(vx1)
      and finite(vy1)) then
    return nil
  end
  return largest_part(M._absent_area or {}, game, vx0, vy0, vx1, vy1)
end

--------------------------------------------------------------------------------
-- Per frame
--------------------------------------------------------------------------------

local function start_tween(g, to, dur, ease)
  g.tw = { from = g.part, to = to, t = 0, dur = dur, ease = ease }
end

local function run_tween(g, dt)
  local tw = g.tw
  if not tw then return end
  tw.t = tw.t + dt
  local k = tw.dur > 0 and clamp(tw.t / tw.dur, 0, 1) or 1
  g.part = lerp(tw.from, tw.to, tw.ease(k))
  if k >= 1 then g.tw = nil end
end

-- The camera: screen px of world 0,0 and screen px per world px; the world
-- rect on screen.
local function read_camera()
  local layer = M._layer
  local x0, y0 = layer:view_to_screen(0, 0)
  local x1 = layer:view_to_screen(1000, 0)
  local s = (x1 - x0) / 1000
  if not (s > 0) then return end
  local cam = M._cam or {}
  cam.ox, cam.oy, cam.s = x0, y0, s
  M._cam = cam
end

local function screen_size()
  local love = rawget(_G, "love")
  local G = type(love) == "table" and love.graphics
  if type(G) == "table" and type(G.getDimensions) == "function" then
    local ok, w, h = pcall(G.getDimensions)
    if ok and w then return w, h end
  end
  return 1920, 1080
end

local function mouse_world()
  local sm = rawget(_G, "screen_map")
  local win = sm and sm.window
  if not (win and win.get_mouse_position) then return nil end
  local mx, my = win:get_mouse_position()
  return M._layer:screen_to_view(mx, my)
end

-- The dark (clickable) game at world point wx, wy, else nil: live, sea,
-- grey, coming soon and never are nil. Games from the top of M.order(o)
-- (the live one on top, as the cells; never pairs: one answer on every
-- machine and run).
function M.inactive_game_at(wx, wy)
  if not (M._on and type(wx) == "number" and type(wy) == "number") then return nil end
  local order = M._order
  for k = #order, 1, -1 do
    local name = order[k]
    local g = M._groups[name]
    if g and g.kind == "dark" then
      for _, c in ipairs(g.cells) do
        if inside(c, wx, wy) then return name end
      end
    end
  end
  return nil
end

-- The absent game at world point wx, wy and why it is absent ("not
-- installed" or "not in this session"), else nil. world_soon's hover hint
-- only: an absent game is never a click or a travel.
function M.absent_at(wx, wy)
  if not (M._on and M._o and type(wx) == "number" and type(wy) == "number") then
    return nil
  end
  for _, c in ipairs(M._absent_area or {}) do
    if inside(c, wx, wy) then
      local why = M._o.absent and M._o.absent[c.owner]
      return c.owner, type(why) == "string" and why or "not installed"
    end
  end
  return nil
end

local function hovered_game()
  local wx, wy = mouse_world()
  if not wx then return nil end
  return M.inactive_game_at(wx, wy)
end

-- True when the mouse is on the coming-soon corner (the peek).
local function soon_hovered()
  local wx, wy = mouse_world()
  if not wx then return false end
  for _, c in ipairs(M._soon_area) do
    if inside(c, wx, wy) then return true end
  end
  return false
end

-- A realm's darkness now (its group's; DARK for a game with none: grey)
local function box_dark(game)
  local g = M._groups[game == M._o.live and "live" or game]
  return g and g.dark or M.DARK
end

-- Each group's darkness and each cloud's place and alpha. Every view write
-- skips a view KView:destroy emptied (the window may go first).
function apply()
  local tr = M._travel
  local clear, leave, others = 0, 0, 0
  if tr and tr.mode == "uncover" then
    -- the target's fog and darkness go together over the whole uncover
    clear = M.ease_in_out_cubic(clamp(tr.k, 0, 1))
    leave = clear
    others = clamp((tr.k - M.UNCOVER_OTHERS_FROM) / (1 - M.UNCOVER_OTHERS_FROM), 0, 1)
  elseif tr then
    clear = clamp(tr.k * tr.pan_s / M.FOG_CLEAR, 0, 1)
    leave = M.ease_in_out_cubic(clamp(tr.k, 0, 1))
  end
  local seamless = M._arrive and M._o.seamless
  for name, g in pairs(M._groups) do
    local d = g.dark
    if g.kind == "dark" then
      d = lerp(M.DARK, M.HOVER_DARK, g.part)
      if tr and name == tr.target then
        g.part = lerp(tr.part0, 1, clear)
        d = lerp(tr.from_dark, tr.mode == "uncover" and 0 or M.TRAVEL_DARK, clear)
      end
    elseif g.kind == "live" then
      if tr then
        d = M.DARK * leave
      elseif seamless then
        d = 0   -- uncover brought it to full brightness already
      elseif M._arrive then
        d = M.TRAVEL_DARK * (1 - M.ease_out_quad(clamp(M._arrive, 0, 1)))
      else
        d = 0
      end
    else
      d = M.DARK
    end
    g.dark = d
    if not destroyed(g.view) then
      g.view.alpha = d / M.DARK
      g.view.hidden = d <= 0
    end
  end
  -- While the bright area is darkened (leaving, arriving) its ramp rises
  -- with it, so no band is lighter than the area it fades from. A seamless
  -- arrival starts with every band at DARK (where uncover left the old
  -- map) and softens them to their own ramp.
  local lift = M._groups.live and M._groups.live.dark or 0
  if seamless then lift = M.DARK * (1 - M.ease_out_quad(clamp(M._arrive, 0, 1))) end
  if M._soft then
    -- each box at its group's darkness, no lift: the feather is the same in
    -- every state, so uncover's end is already the next map's rest
    for i, b in ipairs(M._soft_boxes) do
      local d = M.DARK
      if b.pair then   -- a shared corner: the brighter game's darkness
        d = math.min(box_dark(b.pair[1]), box_dark(b.pair[2]))
      elseif b.mode == 1 then
        d = box_dark(b.game)
      end
      M._soft_d[i] = unit(d / 255)
    end
  elseif lift ~= M._band_lift then
    for _, b in ipairs(M._bands) do
      if not destroyed(b.view) then   -- the window may have gone (no colors)
        b.view.colors.background[4] = math.max(b.a, lift)
      end
    end
    M._band_lift = lift
  end
  -- tint 255 - d multiplies as a black rect of alpha d does
  for _, mk in ipairs(M._marks) do
    local g = M._groups[mk.game]
    local t = 255 - (g and g.dark or M.DARK)
    mk.tint[1], mk.tint[2], mk.tint[3] = t, t, t
  end
  if not M._built then return end
  local cam = M._cam
  local sw, sh = screen_size()
  local vx0, vy0, vx1, vy1
  if cam then
    vx0, vy0 = -cam.ox / cam.s, -cam.oy / cam.s
    vx1, vy1 = vx0 + sw / cam.s, vy0 + sh / cam.s
  end
  local fade = M._arrive and M.ease_out_quad(clamp(M._arrive, 0, 1)) or 1
  local pp = M._peek.part
  if not destroyed(M._veil) then
    M._veil.alpha, M._veil.hidden = pp, pp <= 0
  end
  for _, c in ipairs(M._clouds) do
    local g = M._groups[c.game]
    local cv = c.view
    if g and not destroyed(cv) then
      local x, y = M.cloud_pos(c, M._time, g.part)
      local a = lerp(c.a, M.CLOUD_ALPHA_PARTED, g.part)
      if c.peek and pp > 0 then   -- an inner corner cloud slides out, thins
        x, y = x + c.peek.dx * pp, y + c.peek.dy * pp
        a = lerp(c.a, M.SOON_PEEK_ALPHA, pp)
      end
      cv.pos.x, cv.pos.y = x, y
      local gone = 0
      if tr and c.game == tr.target then gone = clear elseif tr then gone = others end
      cv.alpha = a * (1 - gone) * fade / 255
      local m = M.CULL_MARGIN
      cv.hidden = cv.alpha <= 0 or (vx0 ~= nil and (x + c.ex < vx0 - m or x - c.ex > vx1 + m
        or y + c.ey < vy0 - m or y - c.ey > vy1 + m))
    end
  end
end

-- Once an uncover reaches k = 1: one line and opts.on_uncovered(game).
local function uncover_done()
  local tr = M._travel
  if not (tr and tr.mode == "uncover" and tr.k >= 1 and not tr.done) then return end
  tr.done = true
  log.info("uncovered %s (full brightness, fog gone)", tr.target)
  local fn = M._o.on_uncovered
  if type(fn) == "function" then
    local ok, err = pcall(fn, tr.target)
    if not ok then once_error("on_uncovered", err) end
  end
end

local function step(dt, busy)
  if not M._on then return end
  if type(dt) ~= "number" or dt < 0 then dt = 0 end
  M._time = M._time + dt
  M._busy = busy == true
  read_camera()
  if not M._built and frames_ready(M._frames) then build_clouds() end
  local want, peek = nil, false
  if not (M._busy or M._travel or M._arrive) and not popup_open() then
    want = M._hover_set or hovered_game()
    peek = want == nil and soon_hovered()
  end
  if peek ~= M._peeking then
    if peek then
      start_tween(M._peek, 1, M.SOON_PEEK_IN, M.ease_out_quad)
    else
      start_tween(M._peek, 0, M.SOON_PEEK_OUT, M.ease_in_out_quad)
    end
    log.debug("coming soon peek %s", peek and "in" or "out")
    M._peeking = peek
  end
  run_tween(M._peek, dt)
  if want ~= M._hover then
    local old = M._hover and M._groups[M._hover]
    if old then start_tween(old, 0, M.HOVER_OUT, M.ease_in_out_quad) end
    local new = want and M._groups[want]
    if new then
      start_tween(new, 1, M.HOVER_IN, M.ease_out_quad)
      log.debug("hover %s", want)
    end
    M._hover = want
  end
  local tr = M._travel
  if not tr then
    for _, g in pairs(M._groups) do run_tween(g, dt) end
  elseif tr.auto and tr.k < 1 then
    tr.k = math.min(1, tr.k + dt / M.UNCOVER_S)
  end
  apply()
  uncover_done()
end

function M.step(dt, busy)
  local ok, err = pcall(step, dt, busy)
  if not ok then once_error("step", err) end
end

-- The pan toward target, k 0..1 of its time; pan_s its length (s).
function M.travel(target, k, pan_s)
  local ok, err = pcall(function()
    if not M._on then return end
    if target == nil then   -- the move was refused on this same map: back to rest
      if M._travel then log.info("pan to %s called off", M._travel.target) end
      M._travel = nil
      apply()
      return
    end
    local g = M._groups[target]
    if not (g and g.kind == "dark") then return end
    local cur = M._travel
    if not cur or cur.target ~= target or cur.mode ~= "pan" then
      M._travel = { target = target, k = 0, pan_s = 0.9, from_dark = g.dark, part0 = g.part,
        mode = "pan" }
      g.tw = nil
      M._hover = nil
      log.info("pan to %s", target)
    end
    local tr = M._travel
    tr.k = clamp(tonumber(k) or 0, 0, 1)
    if type(pan_s) == "number" and pan_s > 0 then tr.pan_s = pan_s end
    apply()
  end)
  if not ok then once_error("travel", err) end
end

-- Click to uncover (no camera pan, no cover): see the header. k nil: timed
-- by step over UNCOVER_S; a number: the caller drives it. True when the
-- uncover runs (or was called off); false when off, target not dark, or an
-- arrival still runs.
function M.uncover(target, k)
  local ok, res = pcall(function()
    if not M._on then return false end
    if target == nil then
      local tr = M._travel
      if tr then
        log.info("uncover of %s called off", tr.target)
        -- its clouds close again and it darkens back (HOVER_OUT)
        local g = M._groups[tr.target]
        if g then start_tween(g, 0, M.HOVER_OUT, M.ease_in_out_quad) end
      end
      M._travel = nil
      apply()
      return true
    end
    local g = M._groups[target]
    if not (g and g.kind == "dark") or M._arrive then return false end
    local cur = M._travel
    if not cur or cur.target ~= target or cur.mode ~= "uncover" then
      M._travel = { target = target, k = 0, pan_s = M.UNCOVER_S, from_dark = g.dark,
        part0 = g.part, mode = "uncover", auto = true }
      g.tw = nil
      M._hover = nil
      log.info("uncover %s", target)
    end
    local tr = M._travel
    if k ~= nil then
      tr.k, tr.auto = clamp(tonumber(k) or 0, 0, 1), false
    end
    apply()
    uncover_done()
    return true
  end)
  if not ok then
    once_error("uncover", res)
    return false
  end
  return res
end

-- target, k while an uncover runs (k = 1: done, held until the next attach
-- or uncover(nil)), else nil.
function M.uncovering()
  local tr = M._travel
  if not (M._on and tr and tr.mode == "uncover") then return nil end
  return tr.target, tr.k
end

-- Hover from outside the mouse (keyboard or pad focus on a realm): the same
-- look as the mouse's (HOVER_IN to HOVER_DARK, clouds part). nil gives the
-- hover back to the mouse. True when taken; a game that isn't dark: false.
function M.set_hover(game)
  if game == nil then
    M._hover_set = nil
    return true
  end
  local g = M._on and M._groups[game]
  if not (g and g.kind == "dark") then return false end
  M._hover_set = game
  return true
end

-- The arrival on the new map (attached with arriving = true), k 0..1.
function M.arrive(k)
  local ok, err = pcall(function()
    if not (M._on and M._arrive) then return end
    M._arrive = clamp(tonumber(k) or 0, 0, 1)
    apply()
    if M._arrive >= 1 then
      M._arrive = nil
      log.info("arrived on %s", M._o.live)
      apply()
    end
  end)
  if not ok then once_error("arrive", err) end
end

-- Another game's marker group (world_flags.build): game is the game the
-- caller built it for. True when taken (layer on, not the live game).
function M.markers(game, group)
  if not (M._on and M._marks_view and type(group) == "table") then return false end
  if game == M._o.live then return false end
  local ok, err = pcall(function()
    local parent = group.parent
    local mk = { game = game, group = group, parent = parent,
      idx = parent and group:get_order() or nil, tint = { 255, 255, 255, 255 } }
    if parent then parent:remove_child(group) end
    M._marks_view:add_child(group)
    group:disable(false)
    group:apply_disabled_tint(mk.tint)
    M._marks[#M._marks + 1] = mk
    apply()
  end)
  if not ok then
    once_error("markers", err)
    return false
  end
  return true
end

return M
