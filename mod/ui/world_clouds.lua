-- ui/world_clouds.lua: the clouds of a move between games on the One Kingdom
-- world map, and our own small loading mark on them (TASK-658, child of
-- TASK-649; the owner's world map spec,
-- "Moving between games on the world map").
--
-- The switch code (TASK-659) drives it and never needs to know how clouds
-- are drawn:
--   M.prepare()        on entering the world map: makes the art once per
--                      process in a love thread (nothing heavy during a move)
--   M.available()      true only when every image below is made; false: the
--                      caller keeps today's behaviour (no stand-in clouds)
--   M.begin_in(opts)   clouds roll in (T_IN s); opts.w / opts.h pin the
--                      screen px, else the window's size is read every frame
--   M.covered()        true only while every screen px is under opaque cloud
--                      (from about 0.4 s; update() then sets state "cover")
--   M.hold(progress)   once covered: drift with the loading mark; progress
--                      0..1 or nil (the mark then only swings)
--   M.begin_out(opts)  the caller's "everything is loaded": clouds part
--                      (T_OUT s). Refused before covered, and after fail()
--                      unless opts.back (the old map is back on screen)
--   M.done()           true when no move is running (the out has finished)
--   M.fail(message)    clouds stay, the message shows; see begin_out
--   M.update(dt), M.draw()   every frame while a move runs (update also
--                      collects the art made by prepare)
--
-- The veil (TASK-685, the owner 2026-12-21: "covered in like 50% opacity
-- clouds, have the background screen be the map itself"): begin_in({veil =
-- VEIL, pan_s = <the pan's length>}) slides the same sheet in over the pan,
-- at veil alpha, never opaque. The old game's map is unloaded under it, so
-- the map behind is a still picture of the screen taken on the pan's last
-- frame:
--   M.want_snapshot()  the window-size canvas (made by prepare() on the
--                      map) on the frames the caller must draw the game
--                      into it, else nil
--   M.snapshot_done(ok)  the caller drew it (ok false: it could not)
-- covered() is then true once the pan's time is over and the snapshot is
-- taken, never without one. No snapshot (no canvas at begin_in, a canvas
-- of another size than the window, or snapshot_done(false)): one line
-- `[WORLD_DARK] veil: no snapshot (<why>)` and the move fails at once
-- (fail(opts.fail_text), state "failed"): the old map is still loaded, so
-- it shows behind the raised veil and the message; no stand-in picture
-- (manager's ruling 2026-12-21). The caller sees state() == "failed",
-- pans back and calls begin_out({back = true}). fail() raises the veil to
-- FAIL_VEIL for the message; the out fades the veil from where it is.
-- The canvas is made only once the window's size has held CANVAS_SETTLE_S
-- (Love 0.10.2 can't free a canvas: a drag-resize must not stack them).
--
-- The art (no stand-ins, the owner's standing rule): Origins' own map clouds,
-- frames map_background_0011 (348x274) and map_background_0012 (369x271) of
-- its fullhd screen_map atlas, page screen_map-2.png (on Origins' map they
-- are the drifting cloud animations ma_metro_c1 / ma_metro_c2,
-- kr3-desktop/data/map_data.lua). Read through fuse_strip's checked readers
-- (xgame.read_map_file for the atlas table, xgame.read_map_filedata for the
-- page: Origins' map allowlist and the gate, S430-2), so a
-- player without Origins mounted gets available() == false. The loading mark
-- is KR1's map compass (frame `compass`, screen_map_animations-6.png) from
-- KR1's own exe, the same reader.
--
-- Why a sheet: both cloud frames are see-through (alpha at most 129 and 214
-- of 255; 39% and 65% of their px are clear), so no number of loose sprites
-- is provably opaque. The thread stamps the two frames, wrapping, into a
-- TILE x TILE cloud sheet until every px reaches A_MIN, checks every px, then
-- makes the sheet opaque. Two halves of that sheet slide in from the left and
-- right and overlap; each soft inner fringe (FRINGE tile px, cut from the
-- same sheet) lies over the other half's opaque body. covered() is computed
-- from the same numbers draw() uses: the two bodies' union holds the whole
-- screen, and the sheet was checked opaque in the thread. The loose frames
-- ride in front (the sheet's edges) and behind (the first puffs from all four
-- edges).
--
-- Never a push inside a pcall that draws: draw() pushes, pcalls the drawing,
-- then pops. No table, closure or string is made per frame in update/draw.

local M = {}

local log = require("mod.logger").get("WORLD_CLOUDS")
local dark_log = require("mod.logger").get("WORLD_DARK")

M.T_IN = 0.6        -- s, the owner: "about 0.6 s"
M.T_COVER = 0.42    -- s the sheet halves settle; they meet (full cover)
                    -- at 0.37-0.40 s: "about two-thirds of the way"
M.T_OUT = 0.6       -- s
M.MAX_DT = 0.1      -- s; a long frame doesn't skip the animation
M.FAIL_MIN_S = 2.5  -- s the error shows before the clouds may part
M.PREPARE_RETRY_S = 10   -- s before a failed prepare may try again
M.MARK_IN = 0.2     -- s the loading mark fades in
M.MARK_OUT = 0.15   -- s the loading mark fades out when the clouds part
M.TEXT_IN = 0.2     -- s the error text fades in

M.TILE = 512        -- sheet tile px (power of two: wraps on any GPU)
M.FRINGE = 128      -- tile px of the soft inner edge (power of two)
M.GRID = 8          -- px between density samples while stamping
M.A_MIN = 230       -- every sheet px reaches this before it is made opaque
M.MAX_STAMPS = 400
M.SEED = 658
M.DESIGN_H = 1080   -- design px: sprite scales are for a 1080 px high screen
M.SHEET_SCALE = 2   -- design px per sheet px: big soft puffs, few repeats
M.SHEET_TINT = { 222, 228, 238 }   -- the clouds' own shadow blue: the
                    -- white puffs on it read as depth (storyboard r1)
M.OV_EXTRA = 8      -- screen px past the fringe in the overlap
M.EPS = 1e-6        -- screen px: float rounding in the cover check
M.DRIFT = 14        -- tile px a second the sheet drifts up
M.BOB = 6           -- design px the front puffs bob
M.BOB_PERIOD = 2.2  -- s
M.FRONT_FADE = 0.6  -- part of the out after which the front puffs fade
M.SWAY = 18             -- design px the bank puffs sway
M.SWAY_PERIOD = 5.0      -- s
M.MARK_SCALE = 1.0
M.MARK_SWING = 0.3       -- rad
M.MARK_PERIOD = 1.8      -- s
M.MARK_TURN = 1.2        -- rad the mark still has to turn at progress 0
M.TEXT_SIZE = 36         -- design px
M.TEXT_WIDTH = 900       -- design px
M.TEXT_FONT = "body"     -- the game's body font alias
M.TEXT_COLOR = { 52, 64, 76 }   -- 7.0:1 on the tinted sheet (#CDD2DB)
M.BACK_LINE = "Taking you back."
M.VEIL = 128             -- the veil's alpha: "like 50% opacity" (TASK-685)
M.FAIL_VEIL = 230        -- the veil under the failure message
M.FAIL_VEIL_S = 0.3      -- s it takes to rise
M.PAN_MIN_S, M.PAN_MAX_S = 0.1, 2.0   -- pan_s accepted
M.FRINGE_FADE = 0.1      -- veil: share of the closing over which the fringes go
M.CANVAS_SETTLE_S = 0.5  -- s a window size holds before its canvas is made
M.VEIL_FAIL_TEXT = "This land could not be loaded."   -- world_move's FAIL_TEXT,
                         -- unless begin_in gets opts.fail_text

M.CLOUD_SPEC = { source = "kro", dir = "kro/_assets/kr3-desktop/images/fullhd",
  atlas = "screen_map.lua", frames = { "map_background_0011", "map_background_0012" },
  sizes = { { 348, 274 }, { 369, 271 } } }
M.MARK_SPEC = { source = "kr1", dir = "_assets/kr1-desktop/images/fullhd",
  atlas = "screen_map_animations.lua", frame = "compass" }

-- The puffs. side: where it comes from; ax, ay: where it settles (screen
-- fractions); f: frame 1 or 2; s: scale at DESIGN_H; d: delay (s).
-- Back puffs settle inside the screen before the sheet closes over them.
M.BACK = {
  { side = "l", ax = 0.16, ay = 0.26, f = 1, s = 1.5, d = 0.00 },
  { side = "l", ax = 0.10, ay = 0.74, f = 2, s = 1.6, d = 0.04 },
  { side = "r", ax = 0.84, ay = 0.30, f = 2, s = 1.6, d = 0.02 },
  { side = "r", ax = 0.90, ay = 0.72, f = 1, s = 1.5, d = 0.06 },
  { side = "t", ax = 0.38, ay = 0.10, f = 1, s = 1.4, d = 0.05 },
  { side = "t", ax = 0.64, ay = 0.08, f = 2, s = 1.5, d = 0.01 },
  { side = "b", ax = 0.34, ay = 0.92, f = 2, s = 1.5, d = 0.03 },
  { side = "b", ax = 0.66, ay = 0.90, f = 1, s = 1.4, d = 0.07 },
}
M.BACK_DUR = 0.45
-- Front puffs ride the sheet's inner edges: edge "l" (the left half's right
-- edge) or "r"; dx design px off the edge; ay screen fraction; ph bob phase.
M.FRONT = {}
for i = 0, 5 do
  M.FRONT[#M.FRONT + 1] = { edge = "l", dx = (i % 2 == 0) and -60 or 40, ay = i / 5,
    f = 1, s = 1.6, ph = i * 1.3 }
  M.FRONT[#M.FRONT + 1] = { edge = "r", dx = (i % 2 == 0) and 50 or -70, ay = i / 5 + 0.1,
    f = 1, s = 1.5, ph = i * 0.9 + 0.5 }
end
-- Bank puffs ride inside each half (fx: fraction of the half's width from
-- its outer side) and sway gently: the big shapes of the cloud bank.
M.BANK = {
  { half = "l", fx = 0.22, ay = 0.18, f = 1, s = 2.2, ph = 0.0 },
  { half = "l", fx = 0.55, ay = 0.46, f = 2, s = 2.4, ph = 1.7 },
  { half = "l", fx = 0.20, ay = 0.80, f = 2, s = 2.2, ph = 3.1 },
  { half = "l", fx = 0.70, ay = 0.88, f = 1, s = 2.0, ph = 4.4 },
  { half = "l", fx = 0.75, ay = 0.10, f = 2, s = 2.0, ph = 2.2 },
  { half = "r", fx = 0.30, ay = 0.22, f = 2, s = 2.3, ph = 0.9 },
  { half = "r", fx = 0.78, ay = 0.40, f = 1, s = 2.2, ph = 2.6 },
  { half = "r", fx = 0.45, ay = 0.72, f = 1, s = 2.4, ph = 3.8 },
  { half = "r", fx = 0.85, ay = 0.90, f = 2, s = 2.0, ph = 5.0 },
  { half = "r", fx = 0.20, ay = 0.95, f = 1, s = 2.0, ph = 1.2 },
}

--------------------------------------------------------------------------------
-- The sheet, made in the thread (and by the tests over a stand-in ImageData)
--------------------------------------------------------------------------------

-- compose(new, src, q1, q2, P): new(w, h) makes an empty ImageData; src is
-- the decoded page; q1, q2 the frames' {x, y, w, h}; P the TILE, FRINGE,
-- GRID, A_MIN, MAX_STAMPS and SEED numbers. Returns the two cut frames, the
-- opaque sheet, the left and right fringes, the stamps used and the lowest
-- alpha before the sheet was made opaque. Errors if the sheet can't be made
-- dense (the caller then has no clouds).
M.COMPOSE_CODE = [[
local function compose(new, src, q1, q2, P)
  local T, FR, G, AMIN = P.TILE, P.FRINGE, P.GRID, P.A_MIN
  local cuts, pts = {}, {}
  for i, q in ipairs({ q1, q2 }) do
    local c = new(q[3], q[4])
    c:paste(src, 0, 0, q[1], q[2], q[3], q[4])
    cuts[i] = c
    local p = { n = 0 }
    for y = 0, q[4] - 1 do
      for x = 0, q[3] - 1 do
        local r, g, b, a = c:getPixel(x, y)
        if a > 0 then
          local n = p.n + 1
          p.n = n
          p[n * 6 - 5], p[n * 6 - 4], p[n * 6 - 3] = x, y, r
          p[n * 6 - 2], p[n * 6 - 1], p[n * 6] = g, b, a
        end
      end
    end
    p.w, p.h = q[3], q[4]
    pts[i] = p
  end
  if pts[1].n == 0 or pts[2].n == 0 then error("a cloud frame is empty") end
  local sheet = new(T, T)
  for y = 0, T - 1 do
    for x = 0, T - 1 do sheet:setPixel(x, y, 0, 0, 0, 0) end
  end
  local seed = P.SEED % 2147483646 + 1
  local function rnd(n)   -- own Park-Miller LCG (exact in doubles): never math.random
    seed = (seed * 16807) % 2147483647
    return seed % n
  end
  local function stamp(p, ox, oy)
    for k = 1, p.n do
      local j = k * 6
      local sa = p[j] / 255
      local dx, dy = (ox + p[j - 5]) % T, (oy + p[j - 4]) % T
      local dr, dg, db, da = sheet:getPixel(dx, dy)
      local wd = da / 255 * (1 - sa)
      local ao = sa + wd
      sheet:setPixel(dx, dy, (p[j - 3] * sa + dr * wd) / ao, (p[j - 2] * sa + dg * wd) / ao,
        (p[j - 1] * sa + db * wd) / ao, ao * 255)
    end
  end
  local function thinnest()
    local best, bx, by = 256, 0, 0
    for y = 0, T - 1, G do
      for x = 0, T - 1, G do
        local _, _, _, a = sheet:getPixel(x, y)
        if a < best then best, bx, by = a, x, y end
      end
    end
    return best, bx, by
  end
  local function lowest()
    local low = 255
    for y = 0, T - 1 do
      for x = 0, T - 1 do
        local _, _, _, a = sheet:getPixel(x, y)
        if a < low then low = a end
      end
    end
    return low
  end
  local stamps, low = 0, 0
  while stamps < P.MAX_STAMPS do
    local thin, cx, cy = thinnest()
    if thin >= AMIN then
      low = lowest()
      if low >= AMIN then break end
      -- a px between the samples is thin: stamp a random spot as well
      cx, cy = rnd(T), rnd(T)
    end
    stamps = stamps + 1
    -- the frame's middle on the thin spot, give or take an eighth of it
    local p = pts[1 + stamps % 2]
    local jx, jy = math.floor(p.w / 8), math.floor(p.h / 8)
    stamp(p, cx - math.floor(p.w / 2) + rnd(2 * jx + 1) - jx,
      cy - math.floor(p.h / 2) + rnd(2 * jy + 1) - jy)
  end
  if low < AMIN then error("sheet not dense") end
  for y = 0, T - 1 do
    for x = 0, T - 1 do
      local r, g, b = sheet:getPixel(x, y)
      sheet:setPixel(x, y, r, g, b, 255)
    end
  end
  -- The fringes: the sheet's own columns, fading out away from the body. The
  -- fade's middle wanders with two sines whose periods divide T, so the
  -- fringe tiles down the screen like the sheet.
  local function fade(i, y)
    local o = FR * 0.18 * (0.6 * math.sin(2 * math.pi * y / T + 1.3)
      + 0.4 * math.sin(6 * math.pi * y / T + 4.1))
    local t = (i + 0.5 - (FR / 2 + o)) / (FR * 0.5) + 0.5
    if t <= 0 then return 0 elseif t >= 1 then return 1 end
    return t * t * (3 - 2 * t)
  end
  local el, er = new(FR, T), new(FR, T)
  for y = 0, T - 1 do
    for i = 0, FR - 1 do
      local r, g, b = sheet:getPixel(i, y)
      el:setPixel(i, y, r, g, b, 255 * (1 - fade(i, y)))
      r, g, b = sheet:getPixel(T - FR + i, y)
      er:setPixel(i, y, r, g, b, 255 * fade(i, y))
    end
  end
  return cuts[1], cuts[2], sheet, el, er, stamps, low
end
]]
M.compose = loadstring(M.COMPOSE_CODE .. "return compose", "=world_clouds_compose")()

-- In the thread: one pcall around everything; the answer is OK and the
-- images, or a fixed ERROR. mode "clouds" composes, mode "cut" cuts one rect.
M.THREAD_CODE = M.COMPOSE_CODE .. [[
local out, mode, file, a1, a2, a3, a4, b1, b2, b3, b4, T, FR, G, AMIN, MAXS, SEED = ...
local ok, res = pcall(function()
  require("love.image")
  local src = love.image.newImageData(file)
  file = nil   -- the page's FileData is not kept past its decode
  if mode == "cut" then
    local d = love.image.newImageData(a3, a4)
    d:paste(src, 0, 0, a1, a2, a3, a4)
    return { "OK", d }
  end
  local c1, c2, sheet, el, er, stamps, low = compose(love.image.newImageData, src,
    { a1, a2, a3, a4 }, { b1, b2, b3, b4 },
    { TILE = T, FRINGE = FR, GRID = G, A_MIN = AMIN, MAX_STAMPS = MAXS, SEED = SEED })
  return { "OK", c1, c2, sheet, el, er, stamps, low }
end)
if ok then ok = pcall(out.push, out, res) end
if not ok then pcall(out.push, out, { "ERROR", "decode or compose failed" }) end
]]

--------------------------------------------------------------------------------
-- Making the art (once per process)
--------------------------------------------------------------------------------

M._art = nil        -- { c1, c2, sheet, el, er, mark }: love Images when ready
M._made = nil       -- the cloud images while the mark is being cut
M._job = nil        -- { kind = "clouds"|"mark", thread, out }
M._why = nil        -- why the art is not made
M._failed_at = nil

local function now()
  local love = rawget(_G, "love")
  local timer = type(love) == "table" and love.timer
  if type(timer) == "table" and type(timer.getTime) == "function" then
    return timer.getTime()
  end
  return os.clock()
end

local function strips()
  local ok, s = pcall(require, "mod.ui.fuse_strip")
  if ok and type(s) == "table" then return s end
  return nil
end

local function give_up(why)
  M._job, M._made, M._why, M._failed_at = nil, nil, why, now()
  log.info("clouds not made: %s; moves keep today's look", tostring(why))
end

-- One frame's quad, its page name, the page as a Love FileData read by path
-- and the page's header, through fuse_strip's checked readers (the atlas
-- table through read_checked, the page through read_checked_filedata: never
-- one Lua string, TASK-658 follow-up), or nil and why. The header is
-- checked here, before any decode.
local function read_page(S, spec, frame)
  local q, a_name = S.read_frame({ source = spec.source, dir = spec.dir,
    atlas = spec.atlas, frame = frame })
  if not q then return nil, a_name end
  local file, size_or_why, head = S.read_checked_filedata(spec.source,
    spec.dir .. "/" .. a_name, S.MAX_PNG_BYTES)
  if not file then return nil, "page: " .. tostring(size_or_why) end
  local pw, ph = S.png_size(head)
  if not pw then return nil, "page: " .. tostring(ph) end
  if q[1] + q[3] > pw or q[2] + q[4] > ph then return nil, frame .. " past its page" end
  return q, a_name, file, head
end

local function start_clouds()
  local S = strips()
  if not S then return give_up("no fuse_strip") end
  local spec = M.CLOUD_SPEC
  local q1, a1, file, head = read_page(S, spec, spec.frames[1])
  if not q1 then return give_up(a1) end
  local q2, a2 = S.read_frame({ source = spec.source, dir = spec.dir, atlas = spec.atlas,
    frame = spec.frames[2] })
  if not q2 then return give_up(a2) end
  if a2 ~= a1 then return give_up("cloud frames on two pages") end
  local pw, ph = S.png_size(head)
  if q2[1] + q2[3] > pw or q2[2] + q2[4] > ph then return give_up("frame 2 past its page") end
  for i, q in ipairs({ q1, q2 }) do
    local want = spec.sizes[i]
    if q[3] ~= want[1] or q[4] ~= want[2] then
      return give_up(spec.frames[i] .. " is not the measured cloud")
    end
  end
  local love = rawget(_G, "love")
  local job = { kind = "clouds", out = love.thread.newChannel(),
    thread = love.thread.newThread(M.THREAD_CODE) }
  M._job = job
  job.thread:start(job.out, "clouds", file, q1[1], q1[2], q1[3], q1[4],
    q2[1], q2[2], q2[3], q2[4], M.TILE, M.FRINGE, M.GRID, M.A_MIN, M.MAX_STAMPS, M.SEED)
  log.info("clouds: composing from %s", a1)
end

local function start_mark()
  local S = strips()
  if not S then return give_up("no fuse_strip") end
  local spec = M.MARK_SPEC
  local q, a_name, file = read_page(S, spec, spec.frame)
  if not q then return give_up(a_name) end
  local love = rawget(_G, "love")
  local job = { kind = "mark", out = love.thread.newChannel(),
    thread = love.thread.newThread(M.THREAD_CODE) }
  M._job = job
  job.thread:start(job.out, "cut", file, q[1], q[2], q[3], q[4])
end

local function image(data, wrap_h, wrap_v)
  local love = rawget(_G, "love")
  local img = love.graphics.newImage(data)
  if wrap_h then img:setWrap(wrap_h, wrap_v) end
  return img
end

-- Love objects made once when the art is ready.
M._batches = nil
M._quads = nil
M._font = nil

local function build()
  local love = rawget(_G, "love")
  local G = love.graphics
  local a = M._art
  M._batches = {
    back = { G.newSpriteBatch(a.c1, #M.BACK, "stream"),
      G.newSpriteBatch(a.c2, #M.BACK, "stream") },
    front = { G.newSpriteBatch(a.c1, #M.FRONT + #M.BANK, "stream"),
      G.newSpriteBatch(a.c2, #M.FRONT + #M.BANK, "stream") },
  }
  local T, FR = M.TILE, M.FRINGE
  M._quads = { bl = G.newQuad(0, 0, T, T, T, T), br = G.newQuad(0, 0, T, T, T, T),
    el = G.newQuad(0, 0, FR, T, FR, T), er = G.newQuad(0, 0, FR, T, FR, T) }
end

local function collect()
  local job = M._job
  local res = job.out:pop()
  if res == nil then
    if job.thread:isRunning() then return end
    res = job.out:pop()   -- it may have pushed just before it stopped
    if res == nil then return give_up("thread ended: " .. tostring(job.thread:getError())) end
  end
  if type(res) ~= "table" or res[1] ~= "OK" then
    return give_up(type(res) == "table" and tostring(res[2]) or "bad answer")
  end
  if job.kind == "clouds" then
    M._made = { c1 = image(res[2]), c2 = image(res[3]),
      sheet = image(res[4], "repeat", "repeat"),
      el = image(res[5], "clamp", "repeat"), er = image(res[6], "clamp", "repeat") }
    log.info("clouds: sheet made, %d stamps, lowest alpha %d", res[7] or -1, res[8] or -1)
    M._job = nil
    start_mark()   -- one page at a time: the memory peak stays one page
    return
  end
  local made = M._made
  made.mark = image(res[2])
  M._made, M._job = nil, nil
  M._art = made
  build()
  log.info("clouds ready")
end

-- Starts making the art once per process (again after PREPARE_RETRY_S if it
-- failed: Origins may be mounted later). Never throws.
-- The veil's snapshot canvas, the window's size (TASK-685): made on the
-- map, never during a move; remade when the window's size changes, but
-- only once that size has held CANVAS_SETTLE_S (a burst of resizes makes
-- one canvas, at its end). A size that failed is not tried again (its
-- reason stays for the veil's line).
M._canvas, M._canvas_w, M._canvas_h, M._canvas_why = nil, nil, nil, nil
M._seen_w, M._seen_h, M._seen_t = nil, nil, nil   -- the size waiting to settle

local function ensure_canvas()
  local G = rawget(_G, "love").graphics
  if type(G.newCanvas) ~= "function" or type(G.getDimensions) ~= "function" then
    M._canvas, M._canvas_why = nil, "no canvas support"
    return
  end
  local w, h = G.getDimensions()
  if M._canvas_w == w and M._canvas_h == h and (M._canvas or M._canvas_why) then
    M._seen_w = nil   -- back to the canvas's size: a later size waits afresh
    return
  end
  local t = now()
  if M._seen_w ~= w or M._seen_h ~= h then
    M._seen_w, M._seen_h, M._seen_t = w, h, t
    return
  end
  if t - M._seen_t < M.CANVAS_SETTLE_S then return end
  M._canvas, M._canvas_w, M._canvas_h, M._canvas_why = nil, w, h, nil
  local ok, c = pcall(G.newCanvas, w, h)
  if ok and c then
    M._canvas = c
    log.info("veil: snapshot canvas %dx%d", w, h)
  else
    M._canvas_why = string.format("canvas %dx%d not made: %s", w, h,
      tostring(c):match("^[^\n]*"))
    log.info("veil: %s", M._canvas_why)
  end
end

function M.prepare()
  if M._state == "idle" then
    local c_ok, c_err = pcall(ensure_canvas)
    if not c_ok then M._canvas, M._canvas_why = nil, tostring(c_err):match("^[^\n]*") end
  end
  if M._art or M._job then return end
  if M._failed_at and now() - M._failed_at < M.PREPARE_RETRY_S then return end
  M._why, M._failed_at = nil, nil
  local ok, err = pcall(start_clouds)
  if not ok then give_up(tostring(err)) end
end

function M.available()
  return M._art ~= nil
end

-- Why the art isn't there (nil when it is or is being made).
function M.why()
  return M._why
end

--------------------------------------------------------------------------------
-- The move
--------------------------------------------------------------------------------

M._state = "idle"   -- idle | in | cover | hold | failed | out
M._t = 0            -- s since begin_in, or since the out began
M._t_in = 0         -- s of the in animation done (it finishes under fail())
M._drift = 0        -- tile px the sheet has drifted
M._live = 0         -- s since begin_in, for the bobbing
M._hold_t = nil     -- s since hold()
M._progress = nil
M._fail_t = 0
M._text = nil
M._want_back = false
M._w, M._h = 1920, 1080
M._pinned = false
M._veil = nil       -- veil alpha (TASK-685), nil: the opaque cover
M._veil_now = 0     -- the veil's alpha this frame
M._cover_s = M.T_COVER   -- s the halves take to settle (the pan's in veil mode)
M._snap = nil       -- veil: "wait" | "done" | "none"
M._veil_text = nil  -- veil: the failure message (begin_in's opts.fail_text)

local function clamp01(x)
  if x <= 0 then return 0 elseif x >= 1 then return 1 end
  return x
end

local function ease_out(x)   -- cubic: entering
  x = 1 - clamp01(x)
  return 1 - x * x * x
end

local function ease_in(x)    -- cubic: leaving
  x = clamp01(x)
  return x * x * x
end

-- The sheet's geometry at screen w x h: scale s (screen px per tile px),
-- body width bw_t and height bh_t (tile px), fringe width fr (screen px)
-- and the right body's settled x (the left one settles at 0). The bodies
-- overlap by at least 2 * OV_EXTRA, so once they touch each fringe lies on
-- the other body.
local function sheet_geometry(w, h)
  local s = h / M.DESIGN_H * M.SHEET_SCALE
  local fr = M.FRINGE * s
  local bw_t = math.ceil((math.ceil(w / 2) + M.OV_EXTRA) / s)
  local bh_t = math.ceil(h / s)
  return s, bw_t, bh_t, fr, w - bw_t * s
end
M.sheet_geometry = sheet_geometry

-- How far closed the halves are (0 open, 1 settled), from the state.
local function closed()
  local st = M._state
  if st == "idle" then return 0 end
  if st == "out" then return 1 - ease_in(M._t / M.T_OUT) end
  local x = 1 - clamp01(M._t_in / M._cover_s)
  return 1 - x * x   -- quadratic ease-out: the bodies meet late in it
end

-- Veil mode: the pan's time is over (the screen shows the target).
local function pan_over()
  return M._t_in >= M._cover_s - M.EPS
end

-- The two bodies' x at screen w x h (left x, right x) and their width.
function M.bodies(w, h)
  local s, bw_t, _, fr, xr_settled = sheet_geometry(w, h)
  local c = closed()
  local bw = bw_t * s
  local xl = (-bw - fr) * (1 - c)
  local xr = (w + fr) + (xr_settled - (w + fr)) * c
  return xl, xr, bw
end

-- The clouds are all in: the two bodies together hold every screen px (a
-- veil: and the pan's time is over). The failure message and the way back
-- wait for this.
local function settled()
  if not M._art then return false end
  local st = M._state
  if st == "idle" or st == "out" then return false end
  local w, h = M._w, M._h
  local s, _, bh_t = sheet_geometry(w, h)
  local xl, xr, bw = M.bodies(w, h)
  local eps = M.EPS
  local met = xl <= eps and xl + bw >= xr - eps and xr + bw >= w - eps and bh_t * s >= h - eps
  if M._veil then return met and pan_over() end
  return met
end

-- True only while the two opaque bodies together hold every screen px.
-- TASK-685 veil: see-through, so "covered" = settled and the map behind
-- is the snapshot; never without one (the move has failed then).
function M.covered()
  if M._veil and M._snap ~= "done" then return false end
  return settled()
end

-- TASK-685: the canvas the caller draws the game into this frame, or nil.
function M.want_snapshot()
  if M._veil and M._snap == "wait" and (M._state == "in" or M._state == "cover")
      and pan_over() then
    return M._canvas
  end
  return nil
end

-- No picture to hold behind the veil: the move fails here (the ruling: no
-- stand-in world). M.fail is defined below; called only at run time.
local function no_snapshot(why)
  M._snap = "none"
  dark_log.info("veil: no snapshot (%s)", tostring(why))
  M.fail(M._veil_text or M.VEIL_FAIL_TEXT)
end

-- TASK-685: the caller drew the game into the canvas (ok false: it could
-- not; the move then fails, see no_snapshot).
function M.snapshot_done(ok)
  if not (M._veil and M._snap == "wait") then return false end
  if ok == false then
    no_snapshot("capture failed")
  else
    M._snap = "done"
  end
  return true
end

function M.state()
  return M._state
end

-- The screen size: the numbers given, else the window's.
local function set_size(w, h)
  if not (type(w) == "number" and type(h) == "number") then
    local love = rawget(_G, "love")
    local G = type(love) == "table" and love.graphics
    if type(G) == "table" and type(G.getDimensions) == "function" then
      local ok, gw, gh = pcall(G.getDimensions)
      if ok then w, h = gw, gh end
    end
  end
  if type(w) == "number" and type(h) == "number" and w > 0 and h > 0 then
    M._w, M._h = w, h
  end
end

-- Starts the clouds in. False (and nothing changes) without the art or
-- while a move runs.
function M.begin_in(opts)
  if not M._art or M._state ~= "idle" then return false end
  local w, h = opts and opts.w, opts and opts.h
  M._pinned = type(w) == "number" and type(h) == "number"
  set_size(w, h)
  M._state, M._t, M._t_in, M._live = "in", 0, 0, 0
  M._hold_t, M._progress, M._text, M._want_back, M._fail_t = nil, nil, nil, false, 0
  M._veil, M._veil_now, M._cover_s, M._snap = nil, 0, M.T_COVER, nil
  local veil = opts and opts.veil
  if type(veil) == "number" then
    M._veil = math.max(0, math.min(255, veil))
    local pan = opts.pan_s
    if type(pan) == "number" then
      M._cover_s = math.max(M.PAN_MIN_S, math.min(M.PAN_MAX_S, pan))
    end
    M._veil_text = type(opts.fail_text) == "string" and opts.fail_text or nil
    if M._canvas and M._canvas_w == M._w and M._canvas_h == M._h then
      M._snap = "wait"
    else
      no_snapshot(M._canvas_why or (M._canvas and "window size changed") or "no canvas")
    end
  end
  return true   -- a veil with no snapshot: true, and state() is "failed"
end

-- The loading mark on the drifting clouds; progress 0..1 or nil. False
-- before covered or after fail().
function M.hold(progress)
  local st = M._state
  if not (st == "cover" or st == "hold") or not M.covered() then return false end
  if st == "cover" then M._state, M._hold_t = "hold", 0 end
  if type(progress) == "number" then
    M._progress = clamp01(progress)
  else
    M._progress = nil
  end
  return true
end

-- The caller's "loaded": the clouds part. Refused before covered; after
-- fail() only with opts.back, and not before FAIL_MIN_S (then it starts by
-- itself once that time has passed).
function M.begin_out(opts)
  local st = M._state
  if st == "failed" then
    if not (opts and opts.back) then return false end
    if M._fail_t < M.FAIL_MIN_S or not settled() then
      M._want_back = true
      return true
    end
  elseif not ((st == "cover" or st == "hold") and M.covered()) then
    return false
  end
  M._state, M._t = "out", 0
  M._veil_from = M._veil_now   -- TASK-685: the veil fades from where it is
  return true
end

function M.done()
  return M._state == "idle"
end

local function make_font()
  local F = package.loaded["klove.font_db"]
  if type(F) ~= "table" or type(F.f) ~= "function" then return nil end
  local size = math.floor(M.TEXT_SIZE * M._h / M.DESIGN_H + 0.5)
  local ok, font = pcall(F.f, F, M.TEXT_FONT, size)
  if ok and font then return font end
  return nil
end

-- Clouds stay, the message shows once covered. False when no move runs or
-- the clouds already part.
function M.fail(message)
  local st = M._state
  if st == "idle" or st == "out" then return false end
  M._state, M._fail_t, M._want_back = "failed", 0, false
  M._text = tostring(message or "") .. "\n" .. M.BACK_LINE
  M._font = make_font()
  log.info("clouds: move failed: %s", tostring(message))
  if not M._font then log.info("clouds: no %s font; the message is not drawn", M.TEXT_FONT) end
  return true
end

function M.update(dt)
  if M._job then
    local ok, err = pcall(collect)
    if not ok then give_up(tostring(err)) end
  end
  local st = M._state
  if st == "idle" then return end
  if not M._pinned then set_size() end
  if M._veil and M._snap == "wait" and (M._canvas_w ~= M._w or M._canvas_h ~= M._h) then
    no_snapshot("window size changed")   -- resized during the pan
  end
  if type(dt) ~= "number" or dt < 0 then dt = 0 end
  if dt > M.MAX_DT then dt = M.MAX_DT end
  M._t = M._t + dt
  M._live = M._live + dt
  M._drift = (M._drift + M.DRIFT * dt) % M.TILE
  local t_in = math.max(M.T_IN, M._cover_s)   -- a veil's pan may outlast T_IN
  if st ~= "out" and M._t_in < t_in then M._t_in = math.min(t_in, M._t_in + dt) end
  -- "cover" from the first covered frame (the caller's hold() and an early
  -- begin_out() are accepted then); the halves still settle on _t_in
  if st == "in" and M.covered() then M._state = "cover" end
  if M._hold_t then M._hold_t = M._hold_t + dt end
  if st == "failed" then
    M._fail_t = M._fail_t + dt
    if M._want_back and M._fail_t >= M.FAIL_MIN_S and settled() then
      M._state, M._t = "out", 0
    end
  elseif st == "out" and M._t >= M.T_OUT then
    M._state, M._t, M._hold_t, M._text = "idle", 0, nil, nil
  end
  if M._veil then
    -- TASK-685: the veil follows the halves in and out; it rises under a
    -- failure message and fades from wherever it was when the out began.
    local st2 = M._state
    if st2 == "out" then
      if st ~= "out" then M._veil_from = M._veil_now end
      M._veil_now = (M._veil_from or M._veil) * closed()
    elseif st2 == "failed" then
      M._veil_now = (M._veil + (M.FAIL_VEIL - M._veil) * clamp01(M._fail_t / M.FAIL_VEIL_S))
        * closed()
    elseif st2 == "idle" then
      M._veil_now, M._veil, M._snap, M._veil_from = 0, nil, nil, nil
      M._cover_s = M.T_COVER
    else
      M._veil_now = M._veil * closed()
    end
  end
end

--------------------------------------------------------------------------------
-- Drawing
--------------------------------------------------------------------------------

local function puff_start(side, ax, ay, hw, hh, w, h)
  if side == "l" then return -hw, ay end
  if side == "r" then return w + hw, ay end
  if side == "t" then return ax, -hh end
  return ax, h + hh
end

local function fill_back(w, h, k)
  local b1, b2 = M._batches.back[1], M._batches.back[2]
  b1:clear()
  b2:clear()
  local st = M._state
  local a = M._art
  for i = 1, #M.BACK do
    local p = M.BACK[i]
    local img = p.f == 1 and a.c1 or a.c2
    local iw, ih = img:getDimensions()
    local sc = p.s * k
    local ax, ay = p.ax * w, p.ay * h
    local sx, sy = puff_start(p.side, ax, ay, iw * sc / 2, ih * sc / 2, w, h)
    local c
    if st == "out" then
      c = 1 - ease_in(M._t / M.T_OUT)
    else
      c = ease_out((M._t_in - p.d) / M.BACK_DUR)
    end
    local b = p.f == 1 and b1 or b2
    b:add(sx + (ax - sx) * c, sy + (ay - sy) * c, 0, sc, sc, iw / 2, ih / 2)
  end
end

local function fill_front(w, h, k, xl, xr, bw, mul)
  local b1, b2 = M._batches.front[1], M._batches.front[2]
  b1:clear()
  b2:clear()
  local alpha = 255
  if M._state == "out" then
    alpha = 255 * (1 - clamp01((M._t / M.T_OUT - M.FRONT_FADE) / (1 - M.FRONT_FADE)))
  end
  alpha = alpha * mul
  b1:setColor(255, 255, 255, alpha)
  b2:setColor(255, 255, 255, alpha)
  local a = M._art
  local two_pi = 2 * math.pi
  for i = 1, #M.BANK do
    local p = M.BANK[i]
    local img = p.f == 1 and a.c1 or a.c2
    local iw, ih = img:getDimensions()
    local sc = p.s * k
    local x0 = p.half == "l" and xl or xr + bw
    local fx = p.half == "l" and p.fx or -p.fx
    local sway = M.SWAY * k * math.sin(two_pi * M._live / M.SWAY_PERIOD + p.ph)
    local b = p.f == 1 and b1 or b2
    b:add(x0 + fx * bw + sway, p.ay * h, 0, sc, sc, iw / 2, ih / 2)
  end
  for i = 1, #M.FRONT do
    local p = M.FRONT[i]
    local img = p.f == 1 and a.c1 or a.c2
    local iw, ih = img:getDimensions()
    local sc = p.s * k
    local ex = p.edge == "l" and xl + bw or xr
    local bob = M.BOB * k * math.sin(two_pi * M._live / M.BOB_PERIOD + p.ph)
    local b = p.f == 1 and b1 or b2
    b:add(ex + p.dx * k, p.ay * h + bob, 0, sc, sc, iw / 2, ih / 2)
  end
end

local function draw_inner()
  local love = rawget(_G, "love")
  local G = love.graphics
  G.setCanvas()
  G.origin()
  G.setScissor()
  G.setShader()
  G.setBlendMode("alpha")
  local w, h = M._w, M._h
  local k = h / M.DESIGN_H
  local s, bw_t, bh_t, fr = sheet_geometry(w, h)
  local xl, xr, bw = M.bodies(w, h)
  local a, q = M._art, M._quads
  local va = 255   -- the clouds' alpha: opaque cover, or the veil (TASK-685)
  local st0 = M._state
  if M._veil then
    va = M._veil_now
    if st0 ~= "out" and pan_over() and M._snap == "done" and M._canvas then
      -- the map behind: the snapshot (none: the live map shows through)
      local cw, ch = M._canvas:getDimensions()
      G.setColor(255, 255, 255, 255)
      G.draw(M._canvas, 0, 0, 0, w / cw, h / ch)
    end
  end
  G.setColor(255, 255, 255, va)
  fill_back(w, h, k)
  G.draw(M._batches.back[1])
  G.draw(M._batches.back[2])
  -- the bodies: the left one ends on tile column T - 1, so its fringe (the
  -- tile's first columns) continues it; the right one starts on column 0
  local T = M.TILE
  local v = M._drift
  q.bl:setViewport((T - bw_t % T) % T, v, bw_t, bh_t)
  q.br:setViewport(0, v, bw_t, bh_t)
  q.el:setViewport(0, v, M.FRINGE, bh_t)
  q.er:setViewport(0, v, M.FRINGE, bh_t)
  local tint = M.SHEET_TINT
  if M._veil then
    -- See-through: no px gets both halves (an overlap would show as a
    -- brighter stripe), so the right half starts where the left one ends,
    -- and the soft fringes fade out over the last FRINGE_FADE of closing.
    local fa = va * (1 - clamp01((closed() - (1 - M.FRINGE_FADE)) / M.FRINGE_FADE))
    G.setColor(tint[1], tint[2], tint[3], va)
    G.draw(a.sheet, q.bl, xl, 0, 0, s, s)
    local cut = math.max(xr, xl + bw)
    if cut < w then
      G.setScissor(math.floor(cut + 0.5), 0, w, h)
      G.draw(a.sheet, q.br, xr, 0, 0, s, s)
      G.setScissor()
    end
    if fa > 0 then
      G.setColor(tint[1], tint[2], tint[3], fa)
      G.draw(a.el, q.el, xl + bw, 0, 0, s, s)
      G.draw(a.er, q.er, xr - fr, 0, 0, s, s)
    end
  else
    G.setColor(tint[1], tint[2], tint[3], 255)   -- a tint keeps the sheet opaque
    G.draw(a.sheet, q.bl, xl, 0, 0, s, s)
    G.draw(a.el, q.el, xl + bw, 0, 0, s, s)
    G.draw(a.sheet, q.br, xr, 0, 0, s, s)
    G.draw(a.er, q.er, xr - fr, 0, 0, s, s)
  end
  G.setColor(255, 255, 255, 255)
  fill_front(w, h, k, xl, xr, bw, va / 255)
  G.draw(M._batches.front[1])
  G.draw(M._batches.front[2])
  local st = M._state
  if M._hold_t and (st == "hold" or st == "out") then
    local alpha = 255 * clamp01(M._hold_t / M.MARK_IN)
    if st == "out" then alpha = alpha * (1 - clamp01(M._t / M.MARK_OUT)) end
    local turn = M._progress and -(1 - M._progress) * M.MARK_TURN or 0
    local r = turn + M.MARK_SWING * math.sin(2 * math.pi * M._hold_t / M.MARK_PERIOD)
    local mw, mh = a.mark:getDimensions()
    local ms = M.MARK_SCALE * k
    G.setColor(255, 255, 255, alpha)
    G.draw(a.mark, w / 2, h / 2, r, ms, ms, mw / 2, mh / 2)
  end
  if st == "failed" and M._font and M._text and settled() then
    local c = M.TEXT_COLOR
    G.setColor(c[1], c[2], c[3], 255 * clamp01(M._fail_t / M.TEXT_IN))
    G.setFont(M._font)
    local tw = math.min(w * 0.8, M.TEXT_WIDTH * k)
    local lh = M._font:getHeight()
    G.printf(M._text, (w - tw) / 2, h / 2 - lh, tw, "center")
  end
end

-- Draws the clouds over everything. Push and pop stay outside the pcall.
function M.draw()
  if M._state == "idle" or not M._art then return end
  local love = rawget(_G, "love")
  local G = love.graphics
  G.push("all")
  local ok, err = pcall(draw_inner)
  G.pop()
  if not ok and not M._draw_err then
    M._draw_err = true
    log.error("clouds draw: %s", tostring(err))
  end
end

-- The seamless route's failure notice (TASK-649 #5 / 658 #3 / 659 #3): that
-- route runs with no clouds (world_move's m.clouds is nil), so fail() had
-- nothing to show. The notice is a small card in the pause wood (the game's
-- options_bg_notxt, view_options atlas loaded on the map, screen_map.lua:46)
-- centred on screen.window (the map KWindow, 1080-high units), with the
-- game's GGPanelHeader and a GGOptionsLabel (cream 233,233,178 with a black
-- glow: 10.3:1 on KR1's wood, 12.1:1 on Origins'). No veil, no clouds: the
-- map stays visible around it. It takes clicks on itself only (no buttons;
-- the caller clears it when the old map is back).
--   M.show_seamless_fail(screen, text) -> handle (also without a window)
--   M.clear_seamless_fail(handle)      never throws; twice is fine
M.NOTICE_IMAGE = "options_bg_notxt"
M.NOTICE_FRAME_W, M.NOTICE_FRAME_H = 720, 570   -- the frame's map size
M.NOTICE_W = 600          -- card width in window units (frame scale 0.83)
M.NOTICE_MAX_SHARE = 0.8  -- of the window width, on narrow windows
M.NOTICE_TITLE = "MAP NOT LOADED"
M.NOTICE_TITLE_W = 220    -- GGPanelHeader width (the plate's dark face)
M.NOTICE_TITLE_Y = 40     -- frame units; Origins' plate sits 16 higher
M.NOTICE_TITLE_Y_KR3 = 24
-- The body inside the wood face (x 38..677, under the plate's bar at 88,
-- above the rim at 518), with a margin.
M.NOTICE_BODY_X, M.NOTICE_BODY_Y = 80, 120
M.NOTICE_BODY_W, M.NOTICE_BODY_H = 560, 360
M.NOTICE_BODY_SIZE = 40   -- frame units: about 33 px on a 1080 px screen
M.NOTICE_TEXT = "Could not load the map. Taking you back..."
M.NOTICE_MAX_CHARS = 200
M._notice = nil           -- the handle on screen, if any

-- Text for the card: the caller's, clipped by UTF-8 character, else ours.
local function notice_text(text)
  local s = type(text) == "string" and text:gsub("^%s+", ""):gsub("%s+$", "") or ""
  if s == "" then return M.NOTICE_TEXT end
  if #s > M.NOTICE_MAX_CHARS then
    local cut = M.NOTICE_MAX_CHARS
    while cut > 0 and (s:byte(cut + 1) or 0) >= 0x80 and (s:byte(cut + 1) or 0) <= 0xBF do
      cut = cut - 1
    end
    s = s:sub(1, cut) .. "..."
  end
  return s
end

-- Builds the card on win; returns it, or nil and why.
local function build_notice(win, text)
  local KImageView = rawget(_G, "KImageView")
  local Label = rawget(_G, "GGOptionsLabel")
  if not (KImageView and Label) then return nil, "no KImageView/GGOptionsLabel" end
  local okv, V = pcall(require, "klua.vector")
  if not okv or type(V) ~= "table" then return nil, "no klua.vector" end
  local ws = type(win.size) == "table" and win.size or nil
  if not (ws and type(ws.x) == "number" and type(ws.y) == "number") then
    return nil, "window has no size"
  end
  local card = KImageView:new(M.NOTICE_IMAGE)
  local fw = card.size and card.size.x or 0
  if not (type(fw) == "number" and fw > 0) then return nil, "no " .. M.NOTICE_IMAGE end
  -- the frame drawn at its map size whatever its atlas scale (image_scale)
  card.image_scale = M.NOTICE_FRAME_W / fw
  card.size = V.v(M.NOTICE_FRAME_W, M.NOTICE_FRAME_H)
  local k = math.min(M.NOTICE_W, ws.x * M.NOTICE_MAX_SHARE) / M.NOTICE_FRAME_W
  card.scale = V.v(k, k)
  card.pos = V.v((ws.x - M.NOTICE_FRAME_W * k) / 2, (ws.y - M.NOTICE_FRAME_H * k) / 2)
  card.propagate_on_click = false   -- a click on the card never reaches the map
  card.propagate_on_down = false
  card.propagate_on_up = false
  local Header = rawget(_G, "GGPanelHeader")
  if Header then
    local h = Header:new(M.NOTICE_TITLE, M.NOTICE_TITLE_W)
    local hy = rawget(_G, "KR_GAME") == "kr3" and M.NOTICE_TITLE_Y_KR3 or M.NOTICE_TITLE_Y
    h.pos = V.v((M.NOTICE_FRAME_W - h.size.x) / 2, hy)
    h.propagate_on_click, h.propagate_on_down, h.propagate_on_up = true, true, true
    card:add_child(h)
  end
  local body = Label:new(V.v(M.NOTICE_BODY_W, M.NOTICE_BODY_H))
  body.pos = V.v(M.NOTICE_BODY_X, M.NOTICE_BODY_Y)
  body.font_size = M.NOTICE_BODY_SIZE
  body.text_align = "center"
  body.vertical_align = "middle"
  body.fit_size = true
  body.text = text
  body.propagate_on_click, body.propagate_on_down, body.propagate_on_up = true, true, true
  card:add_child(body)
  win:add_child(card)
  return card
end

-- Takes the card off its parent; true when it was on one.
local function detach(card)
  if type(card) ~= "table" then return false end
  local p = card.parent
  if type(p) ~= "table" then return false end
  local ok = type(p.remove_child) == "function" and pcall(p.remove_child, p, card)
  if not ok and type(p.children) == "table" then   -- a destroyed window
    for i = #p.children, 1, -1 do
      if p.children[i] == card then table.remove(p.children, i) end
    end
  end
  card.parent = nil
  return true
end

function M.clear_seamless_fail(handle)
  local ok, err = pcall(function()
    if type(handle) ~= "table" or handle.cleared then return end
    handle.cleared = true
    local was_on = detach(handle.card)
    handle.card = nil
    if M._notice == handle then M._notice = nil end
    log.info("[WORLD_CLOUDS] seamless fail notice cleared (%s)",
      was_on and "removed" or "not on screen")
  end)
  if not ok then log.error("seamless fail notice clear: %s", tostring(err)) end
end

-- A window that can take the card, else nil.
local function live_window(t)
  local w = type(t) == "table" and t.window or nil
  if type(w) == "table" and type(w.add_child) == "function" then return w end
end

-- The caller's window; when it passes a view with no window (world_map's
-- screen_view()), the map screen's, else the director's active item's
-- (director.lua:224 reads active_item.window the same way).
local function find_window(screen)
  local w = live_window(screen)
  if w then return w end
  if type(screen) == "table" and screen.window ~= nil then return screen.window end
  w = live_window(package.loaded["screen_map"])
  if w then return w end
  local d = package.loaded["director"]
  return live_window(type(d) == "table" and d.active_item or nil)
end

function M.show_seamless_fail(screen, text)
  local handle = { text = notice_text(text), card = nil, cleared = false }
  local ok, err = pcall(function()
    if M._notice then M.clear_seamless_fail(M._notice) end   -- never two cards
    local win = find_window(screen)
    local why
    if type(win) ~= "table" or type(win.add_child) ~= "function" then
      why = "no screen window"
    else
      handle.card, why = build_notice(win, handle.text)
    end
    M._notice = handle
    if handle.card then
      log.info("[WORLD_CLOUDS] seamless fail notice shown: %s", handle.text)
    else
      log.info("[WORLD_CLOUDS] seamless fail notice shown: %s (no card: %s)",
        handle.text, tostring(why))
    end
  end)
  if not ok then
    handle.card = nil
    log.error("seamless fail notice: %s", tostring(err))
  end
  return handle
end

return M
