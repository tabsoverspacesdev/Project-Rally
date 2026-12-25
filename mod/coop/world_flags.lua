-- TASK-647 part 1a: the level markers of the two maps that are not the live
-- game's, on the One Kingdom world map (mod/coop/world_map.lua). The
-- owner's rule (2026-12-20 22:04): level markers only, no road dots.
--
-- Positions: each game's own data/map_points.lua flags, in a group view
-- placed at that map's layout corner and scale, so world = (x, y) + s * pos
-- for every marker and click area (kui.lua:739-742 draw, :971-972 hits).
-- State: each game's own save (fuse_switch.read_home_levels), read the way
-- MapView:show_flags reads it (screen_map.lua:1512-1614): a flag for every
-- level the save holds, the rest frame of its mode (nostar, campaign,
-- iron), its stars and the heroic wing. Static: the rest frame of each
-- animation (its `to` frame). Only games in this One Kingdom session.
-- Art: that game's own fullhd screen_map atlas (KR1's own exe through
-- fuse_strip.read_checked and read_checked_filedata, Frontiers and Origins
-- through xgame.read_map_filedata, the map allowlist). Every page is read
-- by path into Love FileData, never into a Lua string (TASK-647
-- 02:58: LuaJIT keeps every string in the low 2 GB, where a 4.5 MB block can
-- be missing); its data table (at most ATLAS_CAP) stays a string. One
-- thread per page decodes it
-- and cuts the frames; only the cuts become textures, under no image_db
-- name, once per process. A frame that is missing is not drawn (no
-- stand-in art) and is named once in the log.
-- Click: M.travel(game, level) -> fuse_journey.request (today's switch),
-- then the new live map's own flag button for that level (the level panel).
-- TASK-649's clouds wrap M.travel. Each player's own: nothing is sent.

local M = {}

local log = require("mod.logger").get("WORLD_MAP")

M.HOME_KEY = { kr1 = "kr1", krf = "kr2", kro = "kr3" }   -- fuse_switch.HOME_GAMES
M.FILES = {
  kr1 = { source = "kr1", images = "_assets/kr1-desktop/images/fullhd",
    points = "kr1-desktop/data/map_points.lua" },
  krf = { source = "krf", images = "krf/_assets/kr2-desktop/images/fullhd",
    points = "krf/kr2-desktop/data/map_points.lua" },
  kro = { source = "kro", images = "kro/_assets/kr3-desktop/images/fullhd",
    points = "kro/kr3-desktop/data/map_points.lua" },
}
M.ATLAS = "screen_map.lua"
-- LevelFlagView's rest frames (screen_map.lua:1886-1915: set_mode runs the
-- mode's animation to its `to` frame), the star and the wing.
M.FRAMES = {
  nostar = "map_flag_0064", campaign = "map_flag_0134", iron = "map_flag_0179",
  star = "mapFlag_star_0017", wing = "map_flag_heroic_0015",
}
-- Stars: KImageView's default anchor (0, 0) at star_pos in the flag's own
-- frame (kui.lua:598, screen_map.lua:1586-1595); flag and wing centred.
M.STAR_POS = { { 12, 12 }, { 28, 12 }, { 43, 12 } }   -- screen_map.lua:1837-1841
M.FLAG_HIT = { 20, 34, 44, 74 }                       -- :1851, the flag's button
M.WING_DX = -3                                        -- :1611
M.MAX_POINTS_BYTES = 256 * 1024   -- map_points.lua is 6 KB
M.ATLAS_CAP = 2 * 1024 * 1024     -- screen_map.lua (KR1's is 128 KB), a string
M.PAGE_CAP = 5 * 1024 * 1024      -- a screen_map-N.png page (4.5 MB), FileData
M.HEAD_BYTES = 32                 -- a page's first bytes, for png_size
M.MAX_LEVELS = 100
M.MAX_ATLAS = 8192
M.OPEN_WAIT_S = 15                -- s after map_shown for the level's flag
-- S647R-1 (b): a marker's position must lie in its map's own rectangle
-- (world_map.MAP_W x MAP_H, 1 unit = 1 fullhd px) plus this margin; the
-- real flags lie in x 172..1839, y 85..942 in all three games.
M.MAP_W, M.MAP_H = 1920, 1080
M.POS_MARGIN = 64

M._art = {}      -- game -> { state, frames = {name -> {image, ss}}, jobs, missing }
M._points = {}   -- game -> parsed map points, or false
M._trip = nil    -- { game, level, t } while travelling to a flag's level
M._told = {}

local function once(key, fmt, ...)
  if M._told[key] then return end
  M._told[key] = true
  log.info(fmt, ...)
end

local function vector()
  return require("klua.vector").v
end

local function whole(n, lo, hi)
  return type(n) == "number" and n == math.floor(n) and n >= lo and n <= hi
end

--------------------------------------------------------------------------------
-- Pure parts (tests/lua/coop/test_t647_world_map.lua)
--------------------------------------------------------------------------------

-- True when (x, y) is inside the map rectangle with POS_MARGIN. Every
-- comparison is false for a NaN, so a NaN, an infinity or a huge value
-- fails (S647R-1 (b)).
function M.pos_ok(x, y)
  local m = M.POS_MARGIN
  return x >= -m and x <= M.MAP_W + m and y >= -m and y <= M.MAP_H + m
end

-- map_points.lua's table to {flags = {[i] = {x, y}}} (screen_map.lua:206,
-- :237): level flags only; road dots and endless flags are not kept (the
-- owner: one marker per level, no dots). A flag whose position fails
-- pos_ok is kept as false (that one marker is not drawn; build names it).
-- nil and why when the shape is wrong.
function M.parse_points(t)
  if type(t) ~= "table" or type(t.flags) ~= "table" then return nil, "no flags" end
  local out = { flags = {} }
  for i, f in ipairs(t.flags) do
    if i > M.MAX_LEVELS then break end
    local p = type(f) == "table" and f.pos
    if not (type(p) == "table" and type(p.x) == "number" and type(p.y) == "number") then
      return nil, "flag " .. i .. " has no pos"
    end
    out.flags[i] = M.pos_ok(p.x, p.y) and { x = p.x, y = p.y } or false
  end
  return out
end

-- A saved level to what its flag shows (screen_map.lua:1571-1614): mode,
-- stars and wing. level = {campaign, heroic, iron, stars}.
function M.flag_state(level)
  local mode, stars = "nostar", 0
  if level.campaign and type(level.stars) == "number" then
    mode, stars = "campaign", math.max(0, math.min(3, math.floor(level.stars)))
  end
  if level.iron then mode = "iron" end
  return mode, stars, level.heroic and true or false
end

-- What to draw for game's points and saved levels, in draw order (a wing
-- is under its flag): a list of {kind = "wing" | "flag", frame, x, y,
-- level, stars}.
function M.items(points, levels)
  local flags = {}
  for i, f in ipairs(points.flags) do
    local lv = levels[i]
    if lv and f then
      local mode, stars, wing = M.flag_state(lv)
      if wing then
        flags[#flags + 1] = { kind = "wing", frame = M.FRAMES.wing, x = f.x + M.WING_DX, y = f.y,
          level = i }
      end
      flags[#flags + 1] = { kind = "flag", frame = M.FRAMES[mode], x = f.x, y = f.y, level = i,
        stars = stars }
    end
  end
  return flags
end

-- The atlas entry of name: its own key or an entry whose alias list holds it.
function M.find_frame(atlas, name)
  if type(atlas[name]) == "table" then return atlas[name] end
  for _, ss in pairs(atlas) do
    if type(ss) == "table" and type(ss.alias) == "table" then
      for _, a in ipairs(ss.alias) do
        if a == name then return ss end
      end
    end
  end
  return nil
end

-- The frame's checked numbers {page, quad {x, y, w, h}, trim {x, y}, size
-- {w, h}}, or nil and why.
function M.check_frame(ss, name)
  if type(ss) ~= "table" or type(ss.f_quad) ~= "table" then return nil, name .. " not in the atlas" end
  local q, tr, sz = ss.f_quad, ss.trim or {}, ss.size or {}
  for i = 1, 4 do
    if not whole(q[i], i <= 2 and 0 or 1, M.MAX_ATLAS) then return nil, name .. " quad out of range" end
  end
  if not (whole(tr[1], 0, M.MAX_ATLAS) and whole(tr[2], 0, M.MAX_ATLAS)
      and whole(sz[1], 1, M.MAX_ATLAS) and whole(sz[2], 1, M.MAX_ATLAS)) then
    return nil, name .. " trim or size out of range"
  end
  if type(ss.a_name) ~= "string" or not ss.a_name:match("^[%w_%-]+%.png$") then
    return nil, name .. " atlas name refused"
  end
  return { page = ss.a_name, quad = { q[1], q[2], q[3], q[4] }, trim = { tr[1], tr[2] },
    size = { sz[1], sz[2] } }
end

--------------------------------------------------------------------------------
-- Reading (each game's own files, through the readers that guard them)
--------------------------------------------------------------------------------

-- Bytes of name from game's files (at most cap), or nil and why. Small
-- files only (map points, atlas data); pages go through M.read_page.
function M.read(game, name, cap)
  local spec = M.FILES[game]
  if not spec then return nil, "unknown game" end
  if spec.source == "kr1" then
    local ok, strips = pcall(require, "mod.ui.fuse_strip")
    if not (ok and type(strips) == "table" and type(strips.read_checked) == "function") then
      return nil, "no kr1 reader"
    end
    return strips.read_checked("kr1", name, cap)
  end
  local ok, x = pcall(require, "mod.content.xgame")
  if not (ok and type(x) == "table" and type(x.read_map_file) == "function") then
    return nil, "no xgame"
  end
  return x.read_map_file(game, name, cap)
end

-- KR1's page by path: fuse_strip.read_checked_filedata (KR1's own exe only,
-- its size checked before and after the read). No string read behind it:
-- a refusal is its reason word.
local function kr1_page(name, cap)
  local ok, strips = pcall(require, "mod.ui.fuse_strip")
  if not (ok and type(strips) == "table"
      and type(strips.read_checked_filedata) == "function") then
    return nil, "no kr1 reader"
  end
  local fd, why, head = strips.read_checked_filedata("kr1", name, cap)
  if not fd then return nil, why end
  return fd, head
end

-- A page of game's atlas (at most cap) as Love FileData and its first
-- HEAD_BYTES bytes, or nil and why. Read by path, no Lua string holds the
-- page.
function M.read_page(game, name, cap)
  local spec = M.FILES[game]
  if not spec then return nil, "unknown game" end
  if spec.source == "kr1" then return kr1_page(name, cap) end
  local ok, x = pcall(require, "mod.content.xgame")
  if not (ok and type(x) == "table" and type(x.read_map_filedata) == "function") then
    return nil, "no xgame"
  end
  local fd, size, head = x.read_map_filedata(game, name, cap)
  if fd == nil then return nil, size end
  return fd, head
end

-- A data file's table (compiled with no globals), or nil and why.
local function load_table(game, name, cap)
  local data, why = M.read(game, name, cap)
  if type(data) ~= "string" then return nil, tostring(why) end
  if data:sub(1, 3) == "\239\187\191" then data = data:sub(4) end
  local chunk = loadstring(data, "=" .. name)
  if type(chunk) ~= "function" then return nil, "not compiled" end
  setfenv(chunk, {})
  local ok, t = pcall(chunk)
  if not (ok and type(t) == "table") then return nil, "no table" end
  return t
end

-- game's parsed map points, read once per process; nil if refused.
function M.points(game)
  if M._points[game] == nil then
    local t, why = load_table(game, M.FILES[game].points, M.MAX_POINTS_BYTES)
    local p
    if t then p, why = M.parse_points(t) end
    M._points[game] = p or false
    if not p then log.info("flags %s: map points not read: %s", game, tostring(why)) end
  end
  return M._points[game] or nil
end

-- In the thread: decode the page, cut each "x,y,w,h;" rect. One pcall; the
-- answer is {"OK", ImageData...} or a fixed ERROR.
M.THREAD_CODE = [[
local out, file, rects = ...
local ok = pcall(function()
  require("love.image")
  local src = love.image.newImageData(file)
  local res = { "OK" }
  for x, y, w, h in rects:gmatch("(%d+),(%d+),(%d+),(%d+);") do
    x, y, w, h = tonumber(x), tonumber(y), tonumber(w), tonumber(h)
    local d = love.image.newImageData(w, h)
    d:paste(src, 0, 0, x, y, w, h)
    res[#res + 1] = d
  end
  out:push(res)
end)
if not ok then pcall(out.push, out, { "ERROR", "decode or cut failed" }) end
]]

-- Starts the decode of a page's FileData, cutting rects; returns a job or
-- nil, why. The job keeps no FileData: the thread holds its own.
function M.start_decode(fd, rects)
  local love = rawget(_G, "love")
  local job = {}
  local s = {}
  for _, q in ipairs(rects) do s[#s + 1] = string.format("%d,%d,%d,%d;", q[1], q[2], q[3], q[4]) end
  local ok, err = pcall(function()
    job.out = love.thread.newChannel()
    job.thread = love.thread.newThread(M.THREAD_CODE)
    job.thread:start(job.out, fd, table.concat(s))
  end)
  if not ok then return nil, "thread not started: " .. tostring(err) end
  return job
end

-- A job's answer: list of images, false while running, or nil and why.
function M.poll_decode(job)
  local msg = job.out:pop()
  if msg == nil then
    local err = job.thread:getError()
    if err then return nil, "thread error" end
    return false
  end
  if type(msg) ~= "table" or msg[1] ~= "OK" then return nil, "decode or cut failed" end
  local love = rawget(_G, "love")
  local images = {}
  for i = 2, #msg do images[#images + 1] = love.graphics.newImage(msg[i]) end
  return images
end

-- S647R-1 (c): a page's sides from its PNG header through fuse_strip's own
-- check (fuse_strip.png_size: signature, IHDR, sides <= MAX_PNG_SIDE) on
-- its first bytes, or nil and why. Nothing is decoded without it.
function M.png_size(bytes)
  local ok, strips = pcall(require, "mod.ui.fuse_strip")
  if not (ok and type(strips) == "table" and type(strips.png_size) == "function") then
    return nil, "no PNG check"
  end
  return strips.png_size(bytes)
end

local function start_art(game, art)
  local spec = M.FILES[game]
  local atlas, why = load_table(game, spec.images .. "/" .. M.ATLAS, M.ATLAS_CAP)
  if not atlas then return nil, "atlas data: " .. tostring(why) end
  local by_page = {}
  for _, name in pairs(M.FRAMES) do
    local f, fwhy = M.check_frame(M.find_frame(atlas, name), name)
    if f then
      by_page[f.page] = by_page[f.page] or {}
      table.insert(by_page[f.page], { name = name, f = f })
    else
      art.missing[name] = fwhy
    end
  end
  for page, list in pairs(by_page) do
    local fd, head = M.read_page(game, spec.images .. "/" .. page, M.PAGE_CAP)
    if fd == nil then return nil, "atlas image: " .. tostring(head) end
    local pw, ph = M.png_size(head)
    if not pw then return nil, "atlas image: " .. tostring(ph) end
    local rects, keep = {}, {}
    for _, e in ipairs(list) do
      local q = e.f.quad
      if q[1] + q[3] > pw or q[2] + q[4] > ph then   -- as fuse_strip.lua:319-321
        art.missing[e.name] = e.name .. " quad past the atlas image"
      else
        keep[#keep + 1], rects[#rects + 1] = e, q
      end
    end
    if #keep > 0 then
      local job, jwhy = M.start_decode(fd, rects)
      if not job then return nil, jwhy end
      job.list = keep
      art.jobs[#art.jobs + 1] = job
    end
  end
  return true
end

-- Starts reading game's flag art once per process. Never throws.
function M.request_art(game)
  if M._art[game] then return end
  local art = { state = "pending", frames = {}, jobs = {}, missing = {} }
  M._art[game] = art
  local ok, res, why = pcall(start_art, game, art)
  if not (ok and res) then
    art.state = "failed"
    log.error("flags %s: art not read: %s", game, tostring(ok and why or res))
  end
end

-- "ready", "pending" or "failed" for game's art; finishes jobs.
function M.poll_art(game)
  local art = M._art[game]
  if not art then return "failed" end
  if art.state ~= "pending" then return art.state end
  local love = rawget(_G, "love")
  local open = 0
  for _, job in ipairs(art.jobs) do
    if not job.done then
      local ok, images, why = pcall(M.poll_decode, job)
      if not ok or images == nil then
        art.state = "failed"
        log.error("flags %s: art not cut: %s", game, tostring(ok and why or images))
        return "failed"
      elseif images then
        job.done = true
        for i, e in ipairs(job.list) do
          local img, f = images[i], e.f
          local w, h = f.quad[3], f.quad[4]
          art.frames[e.name] = { image = img, ss = { quad = love.graphics.newQuad(0, 0, w, h, w, h),
            trim = f.trim, size = f.size, ref_scale = 1 } }
        end
      else
        open = open + 1
      end
    end
  end
  if open == 0 then
    art.state = "ready"
    for name, why in pairs(art.missing) do log.info("flags %s: frame %s not drawn: %s", game, name, why) end
  end
  return art.state
end

-- TASK-647: the map screen is gone and no move between games runs
-- (world_map's detach): every game's cut frames are dropped (their Images go
-- at the next full collect, as world_cache.release says) and the next visit
-- reads them again (request_art). Art still cutting stays (its threads
-- finish into it); a failed read stays failed. Returns the games dropped.
function M.release_art()
  local n = 0
  for game, art in pairs(M._art) do
    if art.state == "ready" then
      M._art[game], n = nil, n + 1
    end
  end
  return n
end

--------------------------------------------------------------------------------
-- Views
--------------------------------------------------------------------------------

-- A view of frame fr at (x, y): centred, or anchored at its top-left
-- corner when at_corner (the stars).
local function frame_view(fr, x, y, at_corner)
  local KView = rawget(_G, "KView")
  local v = vector()
  local w, h = fr.ss.size[1], fr.ss.size[2]
  local view = KView:new(v(w, h))
  view.image, view.image_ss, view.image_scale = fr.image, fr.ss, 1
  view.pos = v(x, y)
  view.anchor = at_corner and v(0, 0) or v(w / 2, h / 2)
  view.propagate_on_click, view.propagate_on_down, view.propagate_on_up = true, true, true
  return view
end

-- True when game's markers may show and travel: a One Kingdom session
-- (One Kingdom) whose set holds it (KR1 is always in it), as fuse_edge
-- offers neighbours (fuse_edge.lua:732-744) and command_exec refuses others.
function M.joined(game)
  local key = M.HOME_KEY[game]
  local ok, fuse = pcall(require, "mod.coop.fuse")
  return key ~= nil and ok and type(fuse) == "table" and fuse.campaign_joined(key) == true
end

-- game's level markers in a new group view at its layout corner (cx, cy)
-- and scale s, added to parent. Returns the group, the flags, and the
-- items not drawn for a missing frame.
function M.build(game, parent, cx, cy, s, levels)
  local KView = rawget(_G, "KView")
  local v = vector()
  local art = M._art[game]
  local group = KView:new(v(0, 0))
  group.pos, group.scale = v(cx, cy), v(s, s)
  group.propagate_on_click, group.propagate_on_down, group.propagate_on_up = true, true, true
  local nf, skipped = 0, 0
  local points = M.points(game)
  local dropped, first = 0, nil
  for i, f in ipairs(points.flags) do
    if not f then dropped, first = dropped + 1, first or i end
  end
  if dropped > 0 then   -- once per map entry: build runs once per game per entry
    log.error("flags %s: %d markers not drawn, position outside the map (first level %d)", game,
      dropped, first)
  end
  for _, it in ipairs(M.items(points, levels)) do
    local fr = art and art.frames[it.frame]
    if not fr then
      skipped = skipped + 1
    elseif it.kind == "wing" then
      group:add_child(frame_view(fr, it.x, it.y))
    else
      local flag = frame_view(fr, it.x, it.y)
      flag.propagate_on_click, flag.propagate_on_down, flag.propagate_on_up = false, false, false
      flag.hit_rect = { pos = v(M.FLAG_HIT[1], M.FLAG_HIT[2]), size = v(M.FLAG_HIT[3], M.FLAG_HIT[4]) }
      flag.world_game, flag.level_num = game, it.level
      local level = it.level
      flag.on_click = function() M.travel(game, level) end
      local star = art.frames[M.FRAMES.star]
      for j = 1, star and it.stars or 0 do
        flag:add_child(frame_view(star, M.STAR_POS[j][1], M.STAR_POS[j][2], true))
      end
      group:add_child(flag)
      nf = nf + 1
    end
  end
  parent:add_child(group)
  return group, nf, skipped
end

--------------------------------------------------------------------------------
-- Travel
--------------------------------------------------------------------------------

local function clock()
  local love = rawget(_G, "love")
  local ok, t = pcall(function() return love.timer.getTime() end)
  return ok and t or os.clock()
end

-- A flag of a non-live map was clicked: today's switch to game, then its
-- level panel. The hook point for TASK-649's clouds. Returns true or nil, why.
function M.travel(game, level)
  if M._trip then return nil, "already travelling" end
  if not M.joined(game) then
    log.info("WORLD TRIP %s %d: refused, not in this session", tostring(game), level)
    return nil, "not in this session"
  end
  local ok, journey = pcall(require, "mod.coop.fuse_journey")
  if not (ok and type(journey) == "table") then return nil, "no journey" end
  local res, why = journey.request(game)
  if not res then
    log.info("WORLD TRIP %s %d: asked, no travel: %s", game, level, tostring(why))
    return nil, why
  end
  M._trip = { game = game, level = level }
  log.info("WORLD TRIP %s %d: asked from %s", game, level, tostring(rawget(_G, "KR_GAME")))
  return true
end

-- Each frame while travelling: once the switched map shows, its own flag
-- button for the level opens the level panel (LevelFlagView, :1853-1864).
function M.step_trip(live)
  local trip = M._trip
  if not trip then return end
  if not trip.shown then
    local journey = require("mod.coop.fuse_journey")
    local res, why = journey.poll()
    if res == nil then
      log.info("WORLD TRIP %s %d: no travel: %s", trip.game, trip.level, tostring(why))
      M._trip = nil
      return
    end
    if not res then return end
    trip.shown, trip.t = true, clock()
  end
  local sm = rawget(_G, "screen_map")
  local mv = sm and sm.map_view
  local flag = live == trip.game and mv and mv.flags and mv.flags[trip.level]
  if flag and flag.button and flag.button.on_click then
    M._trip = nil
    flag.button.on_click()
    log.info("WORLD TRIP %s %d: opened %s %d", trip.game, trip.level, tostring(live),
      flag.level_num or -1)
  elseif clock() - trip.t > M.OPEN_WAIT_S then
    M._trip = nil
    log.info("WORLD TRIP %s %d: not opened, no flag %d on the %s map", trip.game, trip.level,
      trip.level, tostring(live))
  end
end

return M
