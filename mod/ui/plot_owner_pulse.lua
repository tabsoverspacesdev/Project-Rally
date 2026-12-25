-- w25b-06: plot owner pulse. When the local player clicks a plot or a tower
-- that another player owns (the NOT YOUR SPOT case), the plot's own hover
-- glow pulses in the owner's lobby colour (top_gold_bar.PLAYER_COLORS).
--
-- The art is the game's own: a plot or tower base is render.sprites[1], and
-- the game's hover swaps it for name .. "_over" (all-desktop/game_gui.lua:6336,
-- PickView show_tower_hover). In KR1 that frame is the plot plus a yellow halo
-- (build_terrain_0001_over, go_towers-1). Tinting the yellow frame would turn
-- the halo muddy, so the halo is cut out once per frame name: a white mask
-- whose alpha is the _over frame's alpha minus the plain frame's alpha (the
-- two frames aligned on their anchor as RU.frame_draw_params does). Drawn
-- with setColor(owner colour) it is the exact halo shape in a clean colour.
-- No _over frame, no pixel access (compressed page, headless test) or an empty
-- halo: nothing is drawn (no stand-in art); trigger and timing still work.
--
-- Client-local and read only: it never writes the store, entities or sprites.
--
-- Public contract (wiring is the software engineer's, see the w25b-06 note):
--   M.trigger(entity, owner_pid)  start (or restart) the pulse on that plot.
--   M.update(dt)                  advance the clock (seconds).
--   M.draw(game)                  draw from the present() hook; game is
--                                 game_gui.game (a store is accepted too).
--                                 Pushes, pcalls its drawing and pops itself.
--   M.clear()                     drop every pulse (level exit).
-- A new store or a restart (store.restart_count) clears on its own.
local M = {}

local log = require("mod.logger").get("PLOT_PULSE")

M.PULSES = 3            -- three beats ...
M.DURATION = 2.4        -- ... of 0.8 s each (1.25 Hz, far under 3 Hz flashing)
M.MAX_PULSES = 3        -- at most this many plots pulse at once; oldest goes
M.GAIN = 1.25           -- halo alpha gain: the cut-out halo is a soft edge
M.MIN_HALO_ALPHA = 16   -- a mask whose strongest pixel is under this is empty
local OVER = "_over"
local REF_H_DEFAULT = 768   -- all/constants.lua:7
local TWO_PI = 2 * math.pi

M._pulses = {}          -- {key, entity, pid, t0}, oldest first
M._clock = 0
M._store = nil          -- the store the pulses belong to
M._restarts = nil       -- its restart_count when they started
M._masks = {}           -- "<plain>|<over>" -> {img, ss} or false (no halo)

-- Pulse opacity 0..1 at t seconds after the click: 0 -> 1 -> 0, PULSES times.
function M.alpha_at(t)
  if type(t) ~= "number" or t < 0 or t >= M.DURATION then return 0 end
  return (1 - math.cos(TWO_PI * M.PULSES * t / M.DURATION)) / 2
end

local function owner_color(pid)
  local ok, bar = pcall(require, "mod.ui.top_gold_bar")
  if ok and type(bar) == "table" and type(bar.player_color) == "function" then
    local okc, c = pcall(bar.player_color, pid)
    if okc and type(c) == "table" then return c end
  end
  return nil
end
M._owner_color = owner_color

-- A plot's identity: the holder id survives a build over it.
local function key_of(entity)
  local t = type(entity.tower) == "table" and entity.tower or nil
  return t and t.holder_id or entity.id
end

function M.clear()
  M._pulses = {}
  M._store, M._restarts = nil, nil
end

function M.trigger(entity, owner_pid)
  if type(entity) ~= "table" or type(owner_pid) ~= "number" then return false end
  local r = entity.render
  if type(r) ~= "table" or type(r.sprites) ~= "table" or type(r.sprites[1]) ~= "table" then
    return false
  end
  local key = key_of(entity)
  if key == nil then return false end
  for i = #M._pulses, 1, -1 do
    if M._pulses[i].key == key then table.remove(M._pulses, i) end
  end
  M._pulses[#M._pulses + 1] = { key = key, entity = entity, pid = owner_pid, t0 = M._clock }
  while #M._pulses > M.MAX_PULSES do table.remove(M._pulses, 1) end
  log.debug("pulse %s for P%d", tostring(key), owner_pid)
  return true
end

function M.update(dt)
  if type(dt) ~= "number" or dt ~= dt or dt <= 0 then return end
  M._clock = M._clock + dt
  for i = #M._pulses, 1, -1 do
    if M._clock - M._pulses[i].t0 >= M.DURATION then table.remove(M._pulses, i) end
  end
end

-- Plain frame name of a plot sprite: the game's hover may have swapped in
-- the _over frame (game_gui.lua:6335 keeps the plain one in _orig_name).
local function plain_name(s)
  local name = s.name
  if type(name) ~= "string" then return nil end
  if name:sub(-#OVER) == OVER then
    local orig = s._orig_name
    return type(orig) == "string" and orig or name:sub(1, -#OVER - 1)
  end
  return name
end
M._plain_name = plain_name

local function image_db()
  local ok, I = pcall(require, "klove.image_db")
  return ok and type(I) == "table" and I or nil
end

-- ss, ImageData of an atlas frame, or nil (missing frame, no pixel access).
local function frame_pixels(I, name)
  local ss = I:s(name, true)
  if type(ss) ~= "table" or type(ss.f_quad) ~= "table" or type(ss.size) ~= "table"
      or type(ss.trim) ~= "table" or not ss.atlas then
    return nil
  end
  local im = I:i(ss.atlas, true)
  if not im or type(im.getData) ~= "function" then return nil end
  local ok, data = pcall(im.getData, im)
  if not ok or type(data) ~= "userdata" and type(data) ~= "table" then return nil end
  if type(data.getPixel) ~= "function" then return nil end   -- compressed page
  return ss, data
end

-- White halo mask: alpha = (over - plain) * GAIN, the two frames aligned on
-- the sprite anchor. Returns {img, ss} (ss = the _over frame) or nil.
local function build_mask(I, plain, over, ax, ay)
  local li, lg = love and love.image, love and love.graphics
  if not li or type(li.newImageData) ~= "function" or not lg
      or type(lg.newImage) ~= "function" then
    return nil
  end
  local bss, bd = frame_pixels(I, plain)
  local oss, od = frame_pixels(I, over)
  if not bss or not oss then return nil end
  local bq, oq = bss.f_quad, oss.f_quad
  local w, h = oq[3], oq[4]
  -- RU.frame_draw_params: ox = ax * size - trim, oy = (1 - ay) * size - trim.
  local dx = (ax * oss.size[1] - oss.trim[1]) - (ax * bss.size[1] - bss.trim[1])
  local dy = ((1 - ay) * oss.size[2] - oss.trim[2]) - ((1 - ay) * bss.size[2] - bss.trim[2])
  dx, dy = math.floor(dx + 0.5), math.floor(dy + 0.5)
  local mask = li.newImageData(w, h)
  local peak = 0
  for y = 0, h - 1 do
    for x = 0, w - 1 do
      local _, _, _, ao = od:getPixel(oq[1] + x, oq[2] + y)
      local ab = 0
      local bx, by = x - dx, y - dy
      if bx >= 0 and by >= 0 and bx < bq[3] and by < bq[4] then
        _, _, _, ab = bd:getPixel(bq[1] + bx, bq[2] + by)
      end
      local a = math.min(255, math.max(0, (ao - ab) * M.GAIN))
      if a > peak then peak = a end
      mask:setPixel(x, y, 255, 255, 255, a)
    end
  end
  if peak < M.MIN_HALO_ALPHA then return nil end
  return { img = lg.newImage(mask), ss = oss }
end

-- Cached mask for a sprite, or nil. A failure is cached too (no retry a frame).
local function mask_for(s)
  local plain = plain_name(s)
  if not plain then return nil end
  local over = plain .. OVER
  local key = plain .. "|" .. over
  local m = M._masks[key]
  if m == nil then
    local I = image_db()
    local a = type(s.anchor) == "table" and s.anchor or { x = 0.5, y = 0.5 }
    local ok, res = true, nil
    if I and I.db_atlas then
      ok, res = pcall(build_mask, I, plain, over, a.x or 0.5, a.y or 0.5)
    end
    if not ok then log.error("halo mask %s: %s", plain, tostring(res)) end
    m = (ok and res) or false
    if not m then log.debug("no halo for %s", plain) end
    M._masks[key] = m
  end
  return m or nil
end
M._mask_for = mask_for

local function game_of(arg)
  if type(arg) == "table" and type(arg.store) == "table" then return arg end
  local gg = package.loaded["all-desktop.game_gui"] or package.loaded["game_gui"]
  local g = type(gg) == "table" and gg.game or nil
  if type(g) == "table" and type(g.store) == "table"
      and (arg == nil or g.store == arg) then
    return g
  end
  return nil
end

-- World to screen, as game:draw_game (all/game.lua:763-787) sets it up.
local function world_view(game)
  local gs = tonumber(game.game_scale)
  if not gs then return nil end
  local rox, roy
  local c = game.camera
  if type(c) == "table" and c.x and c.zoom then
    rox = -(c.x * c.zoom - (game.screen_w or 0) / 2)
    roy = -(c.y * c.zoom - (game.screen_h or 0) / 2)
    gs = gs * c.zoom
  elseif type(game.game_ref_origin) == "table" then
    rox, roy = game.game_ref_origin.x, game.game_ref_origin.y
  else
    return nil
  end
  local wo = game.store.world_offset
  if type(wo) == "table" then rox, roy = rox + (wo.x or 0), roy + (wo.y or 0) end
  return rox, roy, gs
end
M._world_view = world_view

-- Drops pulses of an old store, a restart or a removed entity (read only).
local function prune(store)
  local rc = store.restart_count or 0
  if M._store ~= store or M._restarts ~= rc then
    if #M._pulses > 0 then log.debug("cleared %d (new level or restart)", #M._pulses) end
    M._pulses = {}
    M._store, M._restarts = store, rc
  end
  local ents = store.entities
  for i = #M._pulses, 1, -1 do
    local p = M._pulses[i]
    if type(ents) ~= "table" or ents[p.entity.id] ~= p.entity then table.remove(M._pulses, i) end
  end
end

local function draw_inner(game)
  local G = love.graphics
  local rox, roy, gs = world_view(game)
  if not rox then return end
  local REF_H = tonumber(rawget(_G, "REF_H")) or REF_H_DEFAULT
  G.setCanvas()
  G.origin()
  G.setScissor()
  G.setShader()
  G.setBlendMode("alpha")
  for _, p in ipairs(M._pulses) do
    local a = M.alpha_at(M._clock - p.t0)
    local e = p.entity
    local s = e.render.sprites[1]
    local m = a > 0 and mask_for(s) or nil
    local c = m and owner_color(p.pid)
    if c then
      local ss = m.ss
      local pos = type(s.pos) == "table" and s.pos or e.pos
      local off = type(s.offset) == "table" and s.offset or { x = 0, y = 0 }
      local an = type(s.anchor) == "table" and s.anchor or { x = 0.5, y = 0.5 }
      local k = ss.ref_scale or 1
      local sx = (s.flip_x and -1 or 1) * k
      local sy = (s.flip_y and -1 or 1) * k
      if type(s.scale) == "table" then sx, sy = sx * s.scale.x, sy * s.scale.y end
      local wx, wy = pos.x + off.x, REF_H - (pos.y + off.y)
      local ox = (an.x or 0.5) * ss.size[1] - ss.trim[1]
      local oy = (1 - (an.y or 0.5)) * ss.size[2] - ss.trim[2]
      G.setColor(c[1], c[2], c[3], math.floor(255 * a + 0.5))
      G.draw(m.img, rox + wx * gs, roy + wy * gs, 0, sx * gs, sy * gs, ox, oy)
    end
  end
end

function M.draw(arg)
  local game = game_of(arg)
  if not game then return end
  local okp, perr = pcall(prune, game.store)
  if not okp then
    log.error("prune: %s", tostring(perr))
    M._pulses = {}
  end
  if #M._pulses == 0 then return end
  local G = love and love.graphics
  if not G or type(G.push) ~= "function" then return end
  G.push("all")                          -- outside the pcall: pop always runs
  local ok, err = pcall(draw_inner, game)
  G.pop()
  if not ok then
    log.error("draw: %s", tostring(err))
    M._pulses = {}
  end
end

return M
