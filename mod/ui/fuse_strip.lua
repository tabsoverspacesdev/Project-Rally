-- ui/fuse_strip.lua: the border strips at the map's edges and the fog's
-- cloud (TASK-387b, TASK-430, TASK-431; docs/design/fuse.md 3b "The border
-- pictures", "The fog").
--
-- A strip is a neighbour's own map art, read from the player's install: the
-- map frame of its fullhd screen_map atlas, the edge that faces the map the
-- player is on, by the full map height. Linirea's right edge comes from
-- KR1's own exe (S430-1), Frontiers' edges through xgame.read (its allowlist,
-- from_frontiers and size cap; S387b-2, S387b-3), Origins' left edge through
-- xgame.read_map_file (its map allowlist, the One Kingdom gate and size cap;
-- S430-2). The thread gets the bytes, never a name
-- to open again. Since the TASK-658 follow-up a page comes as a Love FileData
-- read by path (read_checked_filedata: Frontiers and Origins through
-- xgame.read_map_filedata), never as one Lua string; the atlas tables stay
-- strings (MAX_DATA_BYTES).
--
-- The blend (TASK-431): the strip's BLEND_W px nearest the join fade from
-- clear to solid, so it lies over the last px of the player's map and the
-- two lands cross-fade with no hard cut. The fade's centre wanders up the
-- map (two slow sines, BLEND_WOBBLE px), so the soft line is never straight.
-- The mask is made here in code from no image; the same px unmasked come
-- back as a small `band` image that the edge fades in at the pan's end.
--
-- The fog's cloud: Linirea's own map cloud (frame `cloud`, alias
-- ma_cloud_0001) cut once from KR1's screen_map_animations atlas into the
-- mod's own image, so every map has it: Frontiers' atlas has the same cloud
-- and Origins' has none (fuse.md 3b, the cloud copy).
--
-- Atlas data modules are small and compiled here (setfenv only gives them no
-- globals; the trust is file identity, S290). The PNG's header must name an
-- image no larger than MAX_PNG_SIDE that holds the frame (S387b-1) before it
-- is decoded and cut in a love thread, the way image_db loads atlases
-- (lib/klove/image_db.lua:30, :144), so the map never stalls. The whole
-- worker runs in one pcall: every error goes back over the channel, none
-- reaches Love's threaderror. Only the cut images become textures, under no
-- image_db name. One of each per process, kept for later map visits.
--
-- M.request(campaign, side, map_h, width) starts a strip (side: the edge of
-- campaign's map, "left" or "right"; width in design px, STRIP_W by
-- default, at most the whole frame); M.poll(campaign, side) returns
-- {image, band, blend}, false while it is being made, or nil and why (one
-- error line, then that edge is never shown: no stand-in art).
-- M.request_cloud() / M.poll_cloud() the same for the cloud image.
-- M.request_whole(campaign) / M.poll_whole(campaign) the same for a whole map
-- frame with no fade (TASK-647, the world map: not one map pixel changes);
-- a short read is tried again WHOLE_TRIES times, WHOLE_RETRY_S apart
-- (TASK-657: a later read often works), then that map is not shown.
-- A strip's short read the same, STRIP_TRIES times (TASK-657). The retry is
-- a time checked at each poll, never a wait; it belongs to the map entry it
-- failed in, and leaving the map cancels it. One error line only when the
-- last try failed; "made on try n" once when a retry saved it.
-- Not gated on image_db.threads: the callers ask only while a map window
-- is up, the director builds one only once image_db:queue_load_done() saw
-- no thread left (director.lua:618, image_db.lua:112), and a campaign
-- switch drops the old window before its atlases load (fuse_proof.lua:13),
-- so at every read the list is already empty: a wait would never wait.

local M = {}

local log = require("mod.logger").get("FUSE_STRIP")

M.STRIP_W = 320             -- design px (fuse.md 3b)
M.BLEND_W = 160             -- design px: the cross-fade over the player's map
M.BLEND_WOBBLE = 24         -- px the fade's centre wanders, up the map
M.MAX_ATLAS = 8192          -- px; a quad number outside this is refused
M.MAX_PNG_SIDE = 4096       -- px; the real atlases are 2048 x 2048
M.MAX_PNG_BYTES = 5 * 1024 * 1024     -- the largest map atlas is 4,673,307
M.MAX_DATA_BYTES = 2 * 1024 * 1024    -- as xgame.MAX_CHUNK_BYTES; largest 687,898
M.WHOLE_TRIES = 3           -- reads of a whole map before it is given up
M.STRIP_TRIES = 3           -- the same for an edge strip (TASK-657)
M.WHOLE_RETRY_S = 2         -- s between them
-- The only reasons tried again (TASK-657): xgame's short read and read
-- error, and the older text that named both.
M.RETRY_ON = { "read short", "read error", "read failed" }

local PNG_SIG = "\137PNG\r\n\26\n"
local KR1_IMAGES = "_assets/kr1-desktop/images/fullhd"   -- KR1's own tree

-- source: whose files (kr1 its own tree, krf/kro the mounted exes).
-- sides: the edges of that map a neighbour faces (fuse.md 3b chain
-- Linirea | Frontiers | Origins).
M.SPECS = {
  kr1 = { source = "kr1", dir = KR1_IMAGES, atlas = "screen_map.lua",
    frame = "map_background", sides = { right = true } },
  krf = { source = "krf", dir = "krf/_assets/kr2-desktop/images/fullhd",
    atlas = "screen_map.lua", frame = "map_background",
    sides = { left = true, right = true } },
  kro = { source = "kro", dir = "kro/_assets/kr3-desktop/images/fullhd",
    atlas = "screen_map.lua", frame = "map_background_0001", sides = { left = true } },
}
M.CLOUD = { source = "kr1", dir = KR1_IMAGES, atlas = "screen_map_animations.lua",
  frame = "cloud" }
M.CLOUD_KEY = "cloud"

-- S647-1: the exact pages the strips may decode, from the 2026 exes of the
-- three games (fullhd tree): "game/page" = { bytes, SHA-256 }. A page that
-- is not here, or differs by a byte, is never decoded. After a game update
-- changes a page the strip fails closed (no edge, no fallback art) until
-- these pins are refreshed from the new exe (the designer's job, with the
-- release engineer; see the S647-1 note in TASK-668).
M.PINS = {
  -- kr1: screen_map pages (map_background) and the cloud's animation pages
  ["kr1/screen_map-1.png"] = { 3967300,
    "6150ee6254c411e4970c7e3c31b84ebd687cf3d84f2c2c419752ed230da4da29" },
  ["kr1/screen_map-2.png"] = { 4692022,
    "5b3e586cda9f3e97c1cb1a5f7ea5a69ca12b19d0c659d394a528f7a2e2d31409" },
  ["kr1/screen_map-3.png"] = { 2648985,
    "0ec9917cac0e2e51efdec34fdd7b924f97fc884f8efb7487b521476ee24274bd" },
  ["kr1/screen_map-4.png"] = { 240777,
    "f9d97a104e8db97be031ccda3733229dc687282c6a7ec8fd4b682772241f4c8c" },
  ["kr1/screen_map_animations-1.png"] = { 683333,
    "db25d1922956f89cbab0323bd083ca82634bfd2f769f734a3fa619baecdcfb7a" },
  ["kr1/screen_map_animations-2.png"] = { 636327,
    "4219dbdcafc4c2601f8a1e79e3de275499287e80cecf22275fb2039230381614" },
  ["kr1/screen_map_animations-3.png"] = { 573278,
    "f9e70c976b4f5c811a668ecf189532d97763029468e992fe9bf99e634d273dd5" },
  ["kr1/screen_map_animations-4.png"] = { 596997,
    "f2c357a7e0653c38510b85109aa11f7ccd9fc66e8b5ca7942b524baf25b48556" },
  ["kr1/screen_map_animations-5.png"] = { 1893671,
    "cfa554b50b3d6c151b1b9847d891f192795e44413b199d0fad7850ec91978a15" },
  ["kr1/screen_map_animations-6.png"] = { 1592764,
    "72a3fb1b5dec44c4d84ce39895f736bb69566291c3c4ba13dc45ebdf6afeb819" },
  ["kr1/screen_map_animations-7.png"] = { 2806287,
    "e2fc0aea652d7cc6068a7aaf225d267c0de9388772a8e10fa01d61b9e8aaf733" },
  ["kr1/screen_map_animations-8.png"] = { 2882516,
    "b974aa30c8a86cb1753265347670d770b54f431d3684a1ae40265e307724abd7" },
  ["kr1/screen_map_animations-9.png"] = { 503617,
    "26ee2ebdde6717715c123147dbb2fdaa9f8f71d17d4d506f45bc384338da6e7d" },
  -- krf: screen_map pages
  ["krf/screen_map-1.png"] = { 4153429,
    "ca74c096a605537aef330ce466886d59843f8c65a6b095550ae979cfef65a95b" },
  ["krf/screen_map-2.png"] = { 4549756,
    "595fc6e72993c6f12e68cff89bfc48e1b617065cf631802741636a16f44e0235" },
  ["krf/screen_map-3.png"] = { 2106824,
    "d3502a69cbcd3e5c98cc7aaf3b289f3e7e7b2edfe097bde9ea13dd78494d95f5" },
  ["krf/screen_map-4.png"] = { 4164267,
    "0ea91a03aa72b52a1ee529d5c35adff88ec62d8f080fcb8572af8dc5f4838cf7" },
  ["krf/screen_map-5.png"] = { 254319,
    "a7f96e724271a044caa3e3550c9505bb3e6dec59268b74ea962badf8cba7cce3" },
  -- kro: screen_map pages
  ["kro/screen_map-1.png"] = { 4673307,
    "3311e54a392eb9db114049d851df057fe95925824fa788846209944f973b0376" },
  ["kro/screen_map-2.png"] = { 4545489,
    "1f781d9e38f53316476ff2e3157c34eca3bdffbd89d8b29c7d9ff2573a8e2266" },
  ["kro/screen_map-3.png"] = { 3125753,
    "280e0ddae21bebdb7d55a15eacaf85f46d4572f00cd6e7b0382a713e05c89667" },
  ["kro/screen_map-4.png"] = { 4654381,
    "72f4c7dbbef3479b08c2346f21be828234002e9da674398f7b7fa2aee7d9b758" },
  ["kro/screen_map-5.png"] = { 357929,
    "53f69f2f7f9c256e1bc97f266f10f8d627147de7f33e5e896ce1030c4926891b" },
}

-- SHA-256 of n bytes at a uint8_t pointer, as a chunk text so the decode
-- thread (a separate Lua state) runs the same code the tests do.
M.SHA_CODE = [[
local bit = require("bit")
local band, bor, bxor, bnot = bit.band, bit.bor, bit.bxor, bit.bnot
local rshift, lshift, ror, tobit = bit.rshift, bit.lshift, bit.ror, bit.tobit
local K = {
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
  0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
  0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
  0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
  0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
  0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
}
for i = 1, #K do K[i] = tobit(K[i]) end
local w = {}
local function block(h, p, o)
  for i = 0, 15 do
    local j = o + i * 4
    w[i] = bor(lshift(p[j], 24), lshift(p[j + 1], 16), lshift(p[j + 2], 8), p[j + 3])
  end
  for i = 16, 63 do
    local w15, w2 = w[i - 15], w[i - 2]
    local s0 = bxor(ror(w15, 7), ror(w15, 18), rshift(w15, 3))
    local s1 = bxor(ror(w2, 17), ror(w2, 19), rshift(w2, 10))
    w[i] = tobit(w[i - 16] + s0 + w[i - 7] + s1)
  end
  local a, b, c, d, e, f, g, hh = h[1], h[2], h[3], h[4], h[5], h[6], h[7], h[8]
  for i = 0, 63 do
    local s1 = bxor(ror(e, 6), ror(e, 11), ror(e, 25))
    local ch = bxor(band(e, f), band(bnot(e), g))
    local t1 = hh + s1 + ch + K[i + 1] + w[i]
    local s0 = bxor(ror(a, 2), ror(a, 13), ror(a, 22))
    local maj = bxor(band(a, b), band(a, c), band(b, c))
    hh, g, f, e, d, c, b, a = g, f, e, tobit(d + t1), c, b, a, tobit(t1 + s0 + maj)
  end
  h[1], h[2], h[3], h[4] = tobit(h[1] + a), tobit(h[2] + b), tobit(h[3] + c), tobit(h[4] + d)
  h[5], h[6], h[7], h[8] = tobit(h[5] + e), tobit(h[6] + f), tobit(h[7] + g), tobit(h[8] + hh)
end
local function sha256_ptr(p, n)
  local h = { tobit(0x6a09e667), tobit(0xbb67ae85), tobit(0x3c6ef372), tobit(0xa54ff53a),
    tobit(0x510e527f), tobit(0x9b05688c), tobit(0x1f83d9ab), tobit(0x5be0cd19) }
  local off = 0
  while n - off >= 64 do block(h, p, off); off = off + 64 end
  local ffi = require("ffi")
  local tail = ffi.new("uint8_t[128]")
  local k = n - off
  for i = 0, k - 1 do tail[i] = p[off + i] end
  tail[k] = 0x80
  local total = (k + 9 <= 64) and 64 or 128
  local bits = n * 8
  for i = 0, 7 do tail[total - 1 - i] = math.floor(bits / 2 ^ (8 * i)) % 256 end
  for o = 0, total - 64, 64 do block(h, tail, o) end
  local out = {}
  for i = 1, 8 do out[i] = bit.tohex(h[i], 8) end
  return table.concat(out)
end
]]

-- The fade's alpha (0-1) at px x of a band bw px wide, row y; x = 0 is the
-- clear end. Shared by the thread (prepended to it) and the tests.
M.RAMP_CODE = [[
local function ramp(x, y, bw, wobble)
  local o = wobble * (0.6 * math.sin(y * 0.015 + 1.3) + 0.4 * math.sin(y * 0.037 + 4.1))
  local core = bw - 2 * wobble - 2   -- so the first px is clear, the last solid
  local t = (x + 0.5 - (bw / 2 + o)) / core + 0.5
  if t <= 0 then return 0 elseif t >= 1 then return 1 end
  return t * t * (3 - 2 * t)
end
]]
M.ramp = loadstring(M.RAMP_CODE .. "return ramp", "=fuse_strip_ramp")()

-- In the thread: decode the PNG bytes, cut the rect, and for a strip keep
-- the band's px unmasked and fade them in the strip. One pcall around
-- everything; the answer is OK and the images, or a fixed ERROR.
-- fade: "left" / "right" (the strip's clear end) or "none" (the cloud).
M.THREAD_CODE = M.RAMP_CODE .. M.SHA_CODE .. [[
local out, file, sx, sy, w, h, fade, bw, wobble, pin_size, pin_sha = ...
-- S647-1: the page's exact size and SHA-256 before anything decodes it
local pinned = pcall(function()
  assert(type(pin_size) == "number" and type(pin_sha) == "string")
  assert(file:getSize() == pin_size)
  local p = require("ffi").cast("const uint8_t *", file:getPointer())
  assert(sha256_ptr(p, pin_size) == pin_sha)
end)
if not pinned then
  pcall(out.push, out, { "ERROR", "atlas pin" })
  return
end
local ok, res, band = pcall(function()
  require("love.image")
  local src = love.image.newImageData(file)
  file = nil   -- the page's FileData is not kept past its decode
  local d = love.image.newImageData(w, h)
  d:paste(src, 0, 0, sx, sy, w, h)
  if fade == "none" then return d end
  local bx = fade == "left" and 0 or w - bw
  local b = love.image.newImageData(bw, h)
  b:paste(d, 0, 0, bx, 0, bw, h)
  for y = 0, h - 1 do
    for i = 0, bw - 1 do
      local x = fade == "left" and i or w - 1 - i
      local r, g, bl, a = d:getPixel(x, y)
      d:setPixel(x, y, r, g, bl, a * ramp(i, y, bw, wobble))
    end
  end
  return d, b
end)
if ok then ok = pcall(out.push, out, { "OK", res, band }) end
if not ok then pcall(out.push, out, { "ERROR", "decode or cut failed" }) end
]]

-- One persistent decode thread for many tiles. Args: request channel name,
-- result channel name. It blocks on requests {id=, path=}; {stop=true} ends
-- it. Each answer is {id=, ok=true, data=ImageData} or {id=, ok=false,
-- err=text}. A bad request never ends the loop.
-- Low 2 GB (review of d89bb22d, items 1-2): this thread's Lua proxies of
-- the request's FileData and the decoded ImageData keep their C memory
-- (about 2 MB a tile) alive until this thread's own GC runs, which with its
-- tiny heap is in effect never: after every answer they are dropped and
-- collected here. A stop queued while a tile decodes means no answer: the
-- ImageData is dropped, not left in the channel for the whole level. One
-- pcall per request; an error answers that request and the loop goes on
-- (it ends after MAX_ERRORS errors in a row, never spinning).
M.THREAD_LOOP_CODE = [[
local req_name, res_name = ...
require("love.image")
require("love.filesystem")
require("love.timer")
local MAX_ERRORS = 3
local req = love.thread.getChannel(req_name)
local res = love.thread.getChannel(res_name)
local cur = nil   -- the id of the request being worked on
local function stop_queued()
  local nx = req:peek()
  return type(nx) == "table" and nx.stop == true
end
local function job()
  local msg = req:demand()
  if type(msg) ~= "table" or msg.stop then return true end
  cur = msg.id
  -- T659: a request with sha is checked here, off the main thread, before
  -- anything decodes it: the file's exact size n and its SHA-256.
  if type(msg.sha) == "string" then
    local fd, want, n = msg.path, msg.sha, msg.n
    local hok, same = pcall(function()
      local p = require("ffi").cast("const uint8_t *", fd:getPointer())
      return fd:getSize() == n and sha256_ptr(p, n) == want
    end)
    fd = nil
    if not (hok and same == true) then
      msg = nil
      res:push({ id = cur, ok = false, err = "tile hash" })
      cur = nil
      collectgarbage("collect")
      return false
    end
  end
  local ok, data = pcall(love.image.newImageData, msg.path)
  msg = nil   -- the request's FileData proxy
  if stop_queued() then
    req:pop()   -- the stop itself: the channel is left empty
    data = nil
    collectgarbage("collect")
    return true
  end
  local ans
  if ok then
    ans = { id = cur, ok = true, data = data }
  else
    ans = { id = cur, ok = false, err = tostring(data) }
  end
  data = nil
  res:push(ans)
  cur = nil
  msg, data, ans = nil, nil, nil
  collectgarbage("collect")
  return false
end
local errors = 0
while true do
  cur = nil
  local ok, done = pcall(job)
  if ok then
    errors = 0
    if done then break end
  else
    if cur ~= nil then
      pcall(res.push, res, { id = cur, ok = false, err = "thread loop: " .. tostring(done) })
    end
    collectgarbage("collect")
    errors = errors + 1
    if errors >= MAX_ERRORS then break end
  end
end
]]
-- T659: the SHA-256 chunk goes first (sha256_ptr); the literal above stays
-- whole so the tests that cut it out still find it.
M.THREAD_LOOP_CODE = M.SHA_CODE .. M.THREAD_LOOP_CODE

M._jobs = {}   -- key -> { state = pending|ready|failed, result, why, ... }

local function now()
  local love = rawget(_G, "love")
  local timer = type(love) == "table" and love.timer
  if type(timer) == "table" and type(timer.getTime) == "function" then
    return timer.getTime()
  end
  return os.clock()
end

local function retryable(why)
  if type(why) ~= "string" then return false end
  for _, r in ipairs(M.RETRY_ON) do
    if why:find(r, 1, true) then return true end
  end
  return false
end

-- The map screen's window: the game keeps one screen_map table and builds
-- a new window on every map entry, so it names this entry.
local function map_entry()
  local sm = rawget(_G, "screen_map")
  return type(sm) == "table" and sm.window or nil
end

-- A job with tries left and a short read waits for a retry in this map
-- entry (debug line: info lines go to the peer); anything else, or the last
-- try, fails for good (one error line).
local function fail(job, key, why)
  job.state, job.why, job.thread, job.out = "failed", why, nil, nil
  job.entry = map_entry()
  if (job.tries_left or 0) > 0 and retryable(why) and job.restart then
    job.state, job.retry_at = "retry", now() + M.WHOLE_RETRY_S
    log.debug("%s not made yet: %s; %d more tries", tostring(key), why, job.tries_left)
    return
  end
  log.error("%s not made: %s", tostring(key), why)
end

-- Leaving the map cancels a waiting retry, and a short read that used up
-- its tries is forgotten: the next entry starts over with every try
-- (TASK-657). Any other failure stays for the process.
local function drop_stale(key)
  local job = M._jobs[key]
  if job and (job.state == "retry" or job.state == "failed" and retryable(job.why))
      and job.entry ~= map_entry() then
    M._jobs[key] = nil
    log.debug("%s %s dropped: a new map entry", tostring(key), job.state)
  end
end

local function whole(n, lo, hi)
  return type(n) == "number" and n == math.floor(n) and n >= lo and n <= hi
end

local function xgame()
  local ok, x = pcall(require, "mod.content.xgame")
  if ok and type(x) == "table" then return x end
  return nil
end

-- KR1's checks before any read: name's size, or nil and a fixed reason.
-- S430-1: only the exe's own packed files, which resolve where main.lua
-- does (the loader guard's reference, mod/init.lua:83). The save folder,
-- an addon or a loose file in the game folder resolves elsewhere. An
-- exe whose main.lua resolves to the save folder is trusted for nothing.
local function kr1_size(fs, name, max_bytes)
  local ok_e, exe = pcall(fs.getRealDirectory, "main.lua")
  local ok_s, save = pcall(fs.getSaveDirectory)
  local ok, dir = pcall(fs.getRealDirectory, name)
  if not (ok_e and ok_s and ok) or type(exe) ~= "string" or exe == ""
      or exe == save or dir ~= exe then
    return nil, "not from the game"
  end
  local ok_z, size = pcall(fs.getSize, name)
  if not ok_z or type(size) ~= "number" or size < 0 then return nil, "size unknown" end
  if size > max_bytes then return nil, "too large" end
  return size
end

-- Bytes of name (at most max_bytes, size first) from the files of source,
-- or nil and a fixed reason. krf: xgame.read. kro: xgame.read_map_file
-- (map allowlist, the One Kingdom gate). kr1: only from the game's own exe,
-- never the save folder, an addon or a loose file.
-- Small files only (atlas tables, at most MAX_DATA_BYTES: loadstring needs
-- one string); a picture page goes through read_checked_filedata.
function M.read_checked(source, name, max_bytes)
  local fs = love and love.filesystem
  if source == "krf" then
    local x = xgame()
    if not x then return nil, "no xgame" end
    local data, why = x.read(name, max_bytes)
    if type(data) ~= "string" then return nil, tostring(why) end
    return data
  end
  if source == "kro" then
    -- S430-2: the Origins map allowlist, the gate and the size cap.
    local x = xgame()
    if not (x and type(x.read_map_file) == "function") then return nil, "no xgame" end
    local data, why = x.read_map_file("kro", name, max_bytes)
    if type(data) ~= "string" then
      log.debug("kro read refused: %s", tostring(why))
      return nil, tostring(why)
    end
    return data
  end
  if type(fs) ~= "table" then return nil, "no filesystem" end
  if source ~= "kr1" then return nil, "unknown source" end
  local size, why = kr1_size(fs, name, max_bytes)
  if not size then return nil, why end
  local ok_r, data = pcall(fs.read, name, size)
  if not ok_r or type(data) ~= "string" or #data ~= size then return nil, "read failed" end
  return data
end

-- The first HEAD_BYTES of a FileData as a short string, through its pointer
-- (never getString: that copies the whole page into one Lua string), or nil.
M.HEAD_BYTES = 32   -- as xgame's MAP_HEAD_BYTES: a PNG header for png_size
local function filedata_head(fd, size)
  local ok_f, ffi = pcall(require, "ffi")
  if not ok_f or type(ffi) ~= "table" then return nil end
  local ok, head = pcall(function()
    local p = ffi.cast("const uint8_t *", fd:getPointer())
    return ffi.string(p, math.min(size, M.HEAD_BYTES))
  end)
  if ok and type(head) == "string" then return head end
  return nil
end

-- A picture page by path (TASK-658 follow-up): the game's LuaJIT keeps every
-- Lua string in the low 2 GB, where a page of megabytes read as one string
-- can find no room however small the Lua heap is; Love reads the file into
-- C memory instead. read_checked's sources and checks, before any read:
-- krf and kro through xgame.read_map_filedata (map allowlist, the gate, the
-- size cap), kr1 through kr1_size then love.filesystem.newFileData(name),
-- its size checked again on the FileData. Returns the FileData, its size
-- and its first HEAD_BYTES as a string (png_size it before decoding), or
-- nil and a fixed reason. The caller hands the FileData to its decode and
-- keeps nothing. No string read behind it on failure. Never throws.
function M.read_checked_filedata(source, name, max_bytes)
  if source == "krf" or source == "kro" then
    local x = xgame()
    if not (x and type(x.read_map_filedata) == "function") then return nil, "no xgame" end
    local fd, size, head = x.read_map_filedata(source, name, max_bytes)
    if fd == nil then
      log.debug("%s read by path refused: %s", source, tostring(size))
      return nil, tostring(size)
    end
    if type(size) ~= "number" or size > max_bytes or type(head) ~= "string" then
      return nil, "read error"
    end
    return fd, size, head
  end
  local fs = love and love.filesystem
  if type(fs) ~= "table" then return nil, "no filesystem" end
  if source ~= "kr1" then return nil, "unknown source" end
  local size, why = kr1_size(fs, name, max_bytes)
  if not size then return nil, why end
  if type(fs.newFileData) ~= "function" then return nil, "no filesystem" end
  local ok_r, fd = pcall(fs.newFileData, name)
  if not ok_r or fd == nil then return nil, "read error" end
  local ok_n, n = pcall(function() return fd:getSize() end)
  if not ok_n or n ~= size then return nil, "read short" end
  local head = filedata_head(fd, size)
  if not head then return nil, "read error" end
  return fd, size, head
end

local function be32(s, i)
  local a, b, c, d = s:byte(i, i + 3)
  return ((a * 256 + b) * 256 + c) * 256 + d
end

-- Width and height from a PNG's IHDR, or nil and why. Refuses a side above
-- MAX_PNG_SIDE before anything is decoded.
function M.png_size(data)
  if type(data) ~= "string" or #data < 24 or data:sub(1, 8) ~= PNG_SIG
    or data:sub(13, 16) ~= "IHDR" then
    return nil, "not a PNG"
  end
  local w, h = be32(data, 17), be32(data, 21)
  if w < 1 or h < 1 or w > M.MAX_PNG_SIDE or h > M.MAX_PNG_SIDE then
    return nil, "PNG too large"
  end
  return w, h
end

-- The frame's quad {x, y, w, h} and atlas file name, or nil and why.
function M.read_frame(spec)
  local path = spec.dir .. "/" .. spec.atlas
  local data, why = M.read_checked(spec.source, path, M.MAX_DATA_BYTES)
  if not data then return nil, "atlas data: " .. why end
  local chunk = loadstring(data, "=" .. path)
  if type(chunk) ~= "function" then return nil, "atlas data not compiled" end
  setfenv(chunk, {})   -- no globals; file identity is the real check
  local ok_t, t = pcall(chunk)
  local ss = ok_t and type(t) == "table" and t[spec.frame]
  if type(ss) ~= "table" or type(ss.f_quad) ~= "table" then
    return nil, spec.frame .. " not in the atlas"
  end
  local q = ss.f_quad
  for i = 1, 4 do
    if not whole(q[i], i <= 2 and 0 or 1, M.MAX_ATLAS) then
      return nil, spec.frame .. " quad out of range"
    end
  end
  if type(ss.a_name) ~= "string" or not ss.a_name:match("^[%w_%-]+%.png$") then
    return nil, spec.frame .. " atlas name refused"
  end
  return { q[1], q[2], q[3], q[4] }, ss.a_name
end

-- Source rect for a strip shown width design px wide (STRIP_W by default) on
-- a map map_h high, from the side edge of the frame. TASK-386 fix: the edge
-- asks for one screen width, so the pan can end on the neighbour's map
-- exactly as it appears after the swap.
function M.crop_rect(q, side, map_h, width)
  local w = math.min(q[3], math.ceil((width or M.STRIP_W) * q[4] / map_h))
  local sx = side == "left" and q[1] or q[1] + q[3] - w
  return sx, q[2], w, q[4]
end

-- Band width in image px for a strip w px wide shown map_h high.
function M.band_px(w, ih, map_h)
  return math.max(1, math.min(w, math.ceil(M.BLEND_W * ih / map_h)))
end

-- Reads the frame's atlas, checks it and starts the thread on rect.
-- cut(q) -> sx, sy, w, h, fade, bw. tries: short reads still allowed after
-- this one (whole maps and strips); try: this one's number, 1 first.
local function start_job(key, spec, cut, tries, try)
  local job = { state = "pending", tries_left = tries or 0, try = try or 1 }
  if job.tries_left > 0 then
    job.restart = function()
      start_job(key, spec, cut, job.tries_left - 1, job.try + 1)
    end
  end
  M._jobs[key] = job
  local q, a_name = M.read_frame(spec)
  if not q then return fail(job, key, a_name) end
  -- The page by path, its header checked before the thread decodes it.
  local file, size_or_why, head = M.read_checked_filedata(spec.source,
    spec.dir .. "/" .. a_name, M.MAX_PNG_BYTES)
  if not file then return fail(job, key, "atlas image: " .. size_or_why) end
  local pw, ph = M.png_size(head)
  if not pw then return fail(job, key, "atlas image: " .. ph) end
  if q[1] + q[3] > pw or q[2] + q[4] > ph then
    return fail(job, key, spec.frame .. " quad past the atlas image")
  end
  -- S647-1: only a pinned page, of its exact size, goes to the thread
  local pin = M.PINS[spec.source .. "/" .. a_name]
  if type(pin) ~= "table" or pin[1] ~= size_or_why then
    return fail(job, key, "atlas image: atlas pin")
  end
  local love = rawget(_G, "love")
  local sx, sy, w, h, fade, bw = cut(q)
  local ok, err = pcall(function()
    job.out = love.thread.newChannel()
    job.thread = love.thread.newThread(M.THREAD_CODE)
    job.thread:start(job.out, file, sx, sy, w, h, fade, bw, M.BLEND_WOBBLE,
      pin[1], pin[2])
  end)
  if not ok then return fail(job, key, "thread not started: " .. tostring(err)) end
  job.blend = bw
  log.info("%s: %s %dx%d from x=%d", key, a_name, w, h, sx)
end

local function strip_key(campaign, side)
  return tostring(campaign) .. ":" .. tostring(side)
end

local function start_strip(campaign, side, map_h, width)
  local key = strip_key(campaign, side)
  local spec = M.SPECS[campaign]
  if not (spec and spec.sides[side]) then
    M._jobs[key] = { state = "pending" }
    return fail(M._jobs[key], key, "no strip spec")
  end
  if not (type(map_h) == "number" and map_h > 0) then
    M._jobs[key] = { state = "pending" }
    return fail(M._jobs[key], key, "no map height")
  end
  start_job(key, spec, function(q)
    local sx, sy, w, h = M.crop_rect(q, side, map_h, width)
    -- The clear end faces the player's map: a neighbour's left edge sits
    -- right of it.
    return sx, sy, w, h, side, M.band_px(w, h, map_h)
  end, M.STRIP_TRIES - 1)
end

-- Starts the strip for campaign's side edge once per process (again on a
-- later map entry after a short read: drop_stale). Never throws.
function M.request(campaign, side, map_h, width)
  local key = strip_key(campaign, side)
  drop_stale(key)
  if M._jobs[key] then return end
  local ok, err = pcall(start_strip, campaign, side, map_h, width)
  if not ok then
    M._jobs[key] = M._jobs[key] or {}
    M._jobs[key].tries_left = 0
    fail(M._jobs[key], key, tostring(err))
  end
end

-- Starts the cloud copy once per process. Never throws.
function M.request_cloud()
  local key = M.CLOUD_KEY
  if M._jobs[key] then return end
  local ok, err = pcall(start_job, key, M.CLOUD, function(q)
    return q[1], q[2], q[3], q[4], "none", 0
  end)
  if not ok then fail(M._jobs[key] or {}, key, tostring(err)) end
end

local function collect(key, job)
  local res = job.out:pop()
  if res == nil then
    if job.thread:isRunning() then return end
    res = job.out:pop()   -- it may have pushed just before it stopped
    if res == nil then
      return fail(job, key, "thread ended: " .. tostring(job.thread:getError()))
    end
  end
  if type(res) ~= "table" or res[1] ~= "OK" then
    return fail(job, key, tostring(type(res) == "table" and res[2] or "bad answer"))
  end
  local love = rawget(_G, "love")
  local ok, img = pcall(love.graphics.newImage, res[2])
  local ok_b, band = true, nil
  if ok and res[3] ~= nil then ok_b, band = pcall(love.graphics.newImage, res[3]) end
  if not (ok and ok_b) then return fail(job, key, "texture not made") end
  job.state, job.thread, job.out = "ready", nil, nil
  job.result = { image = img, band = band, blend = job.blend }
  log.info("%s ready", key)
  if (job.try or 1) > 1 then
    -- Once per job: the next rig run counts the saves (TASK-657).
    log.info("%s made on try %d", key, job.try)
  end
end

local function poll_key(key)
  drop_stale(key)
  local job = M._jobs[key]
  if not job then return nil, "not requested" end
  if job.state == "retry" then
    if now() < job.retry_at then return false end
    local ok, err = pcall(job.restart)   -- puts a new job under key
    if not ok then
      job.tries_left = 0
      fail(job, key, tostring(err))
      return nil, job.why
    end
    job = M._jobs[key]
  end
  if job.state == "pending" then
    local ok, err = pcall(collect, key, job)
    if not ok then fail(job, key, tostring(err)) end
  end
  if job.state == "ready" then return job.result end
  if job.state == "pending" or job.state == "retry" then return false end
  return nil, job.why
end

-- {image, band, blend (band px)}; false while it is made; nil, why if it
-- failed or was never requested. With no side, the first side requested.
function M.poll(campaign, side)
  if side == nil then
    for _, s in ipairs({ "left", "right" }) do
      if M._jobs[strip_key(campaign, s)] then return poll_key(strip_key(campaign, s)) end
    end
  end
  return poll_key(strip_key(campaign, side))
end

-- The cloud image; false while it is made; nil, why.
function M.poll_cloud()
  local res, why = poll_key(M.CLOUD_KEY)
  if type(res) == "table" then return res.image end
  return res, why
end

local function whole_key(campaign)
  return "whole:" .. tostring(campaign)
end

-- Starts campaign's whole map frame (kr1, krf or kro) once per process:
-- the frame's full quad, no fade, no band. Never throws.
function M.request_whole(campaign)
  local key = whole_key(campaign)
  drop_stale(key)
  if M._jobs[key] then return end
  local ok, err = pcall(function()
    local spec = M.SPECS[campaign]
    if not spec then
      M._jobs[key] = { state = "pending" }
      return fail(M._jobs[key], key, "no whole map spec")
    end
    start_job(key, spec, function(q)
      return q[1], q[2], q[3], q[4], "none", 0
    end, M.WHOLE_TRIES - 1)
  end)
  if not ok then
    M._jobs[key] = M._jobs[key] or {}
    M._jobs[key].tries_left = 0
    fail(M._jobs[key], key, tostring(err))
  end
end

-- {image} of campaign's whole map; false while it is made (or waits for a
-- retry); nil, why if it failed or was never requested.
function M.poll_whole(campaign)
  local res, why = poll_key(whole_key(campaign))
  if type(res) == "table" then return { image = res.image } end
  return res, why
end

-- Frees the whole-map images of one game (string) or all (nil): the job
-- entry, its Image and its band go, so the next request_whole starts clean.
-- A thread still decoding is not touched: it pushes to a channel nobody
-- reads any more, and both are collected. Returns how many were dropped.
function M.release_whole(game)
  local keys = {}
  if game == nil then
    for key in pairs(M._jobs) do
      if type(key) == "string" and key:sub(1, 6) == "whole:" then
        keys[#keys + 1] = key
      end
    end
  else
    keys[1] = whole_key(game)
  end
  local n = 0
  for _, key in ipairs(keys) do
    local job = M._jobs[key]
    if job then
      job.result, job.out, job.thread, job.restart = nil, nil, nil, nil
      M._jobs[key] = nil
      n = n + 1
    end
  end
  if n > 0 then log.debug("released %d whole map(s)", n) end
  return n
end

return M
