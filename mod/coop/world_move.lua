-- TASK-659 S1: a move between games on the One Kingdom world map, behind the
-- cloud cover, with no game loading screen; and the [WORLDMOVE] frame-time
-- probe on every such move (also today's, with the loading screen).
--
-- On only with --mp-world-map in a One Kingdom session: mod/coop/fuse_proof.lua asks
-- for this module only then (its world_move()), and only for a switch that
-- starts on the map. Without the flag nothing here is loaded.
--
-- The cover (route "cover"): the map item has show_loading, so the director
-- requires "screen_loading" at the map's queue (all/director.lua 2021
-- :400-425). For this one load package.loaded["screen_loading"] is a cover
-- item of ours (the old value comes back right after the queue, so levels
-- keep the game's loading screen). The cover rides the director's transition
-- states (2021 :644-713, :734-740):
--   "closing": nothing unloads or loads; the old map is drawn, then the
--     cover. Left when clouds.covered() (S2: the queue comes only once they
--     cover; the split: then "closed" from the frame after the queue's).
--   "closed": the old map unloads (fuse_proof commits there), the new map's
--     atlases load; hold_enabled keeps the new map's init until the commit
--     is seen; the director then inits it and draws it once under the cover
--     and calls open() (2021 :683-685).
--   "opening": the clouds part (clouds.begin_out(); {back = true} after a
--     failure); "open" when
--     clouds.done(), and the director swaps (2021 :692-698).
-- keep_loaded: the swap's unload_item skips the cover (no destroy, no full
-- collectgarbage, 2021 :345). item_name stays nil, as screen_loading's.
-- The clouds are mod/ui/world_clouds.lua (TASK-658): available(),
-- begin_in(opts), covered(), hold(), begin_out(), done(), fail(message),
-- update(dt), draw(). No module, or available() not true: route "loading",
-- the game's own loading screen exactly as today (fuse_proof calls the
-- director's original queue untouched); only the probe runs.
--
-- S2, the clouds hooked up: main_hook calls M.map_frame(dt) every frame with
-- --mp-world-map: clouds.prepare() while the world map is on screen and no
-- move runs, clouds.update(dt) always (the art is collected there, so
-- available() turns true on the map). A move from the map with the clouds
-- available: begin_in at the request and the camera eases toward the target
-- map (world_map.look_at); go() (the director's "map") waits until the first
-- covered frame, which calls hold() (our loading mark) and snaps the camera:
-- the whole switch and load run behind full cover, nothing heavy while the
-- clouds roll in. The clouds are drawn by main_hook's love.draw after the
-- game (M.draw_clouds, outside any pcall: their draw pushes, pcalls, pops).
-- Bounds: not covered COVER_MAX_S after begin_in -> today's route (the
-- game's loading screen), the clouds off for the process; not parted
-- OUT_MAX_S after the out began -> the swap goes ahead, clouds off as well.
--
-- Failure (route "cover" only): a commit that fails, a throw in the map's
-- queue or in its init: the clouds stay with clouds.fail(why); once the old
-- map is unloaded, the half-loaded new map is unloaded and the player goes
-- back by a second switch to the game they came from (fuse_proof.request,
-- under the same cover), shown after FAIL_HOLD_S. A prepare that fails
-- already reloads the old game's map (fuse_proof, today): the clouds show
-- the error and part over it after FAIL_HOLD_S. After fail() the clouds part
-- only on begin_out({back = true}) (TASK-658). A go() that throws: nothing
-- changed, the clouds show the error and part over the same map.
--
-- The probe: main_hook calls M.frame(t) at each love.update start while a
-- move runs (the FRAME SPLIT clock: love.timer.getTime, one frame = one
-- love.update start to the next) and M.net_call() after each lockstep.update.
-- Each frame goes to the phase it ends in: in (request to covered; on route
-- "loading" request to the director's queue), load (to open(); "loading":
-- to the swap), out (open() to the swap; "loading": none). Debug, per frame:
--   [WORLDMOVE] f=<n> phase=<p> piece=<name> frame_ms=<n> piece_ms=<n>
-- Info, at the end of the move only (info lines go to the peer):
--   [WORLDMOVE] kr1->krf phase=in|load|out n= max_ms= avg_ms= over33= worst=<piece>
--   [WORLDMOVE] WORLD MOVE kr1->krf: in=<ms> load=<ms> out=<ms> total_ms=<n>
--     worst frame=<ms> at <piece> clouds_max_ms=<worst in/out frame; -1 on
--     route loading> loading_screen=0|1 route=cover|loading
--     result=<shown|failed|timeout|replaced> net=<calls>/<frames>
--     (lockstep.update calls over whole frames: the request's own frame is
--     cut at the request, so its call may come before it and is not counted)
--     lua_kb=<map>/<peak>/<after> tex_mb=<map>/<peak>/<after>
--     gc_path=spread|full|none (split r2: the path picked at the unload;
--     none: no covered unload) low2g=<free>/<largest> MB at the unload
--     low2g_end=<free>/<largest> when the old map's collect was paid
--     (spread only; "-" not taken, "n/a" unreadable)
--   [WORLDMOVE] steps kr1->krf: <name>=<ms>@f<n> ... (one line per move, after
--     the summary): every timed step of the switch, in the order its first
--     run ended (a nested step ends before its caller: tree, stage, drop
--     before prepare; collect before unload); f = the frame it ran in; a step
--     run more than once reads <name>=<sum ms>/<runs>max<ms>@f<first>-<last>.
--     Names: walk / tree_rest (S3b walk under the clouds), tree, stage, drop,
--     prepare, queue (holds the new screen_map's require and the atlas queue),
--     collect (full collects inside the old map's unload, and inside the
--     cover item's own unload at the swap: the director unloads it too, so
--     unload and collect can read <sum>/2), unload,
--     commit:refill, commit:strings, commit:kui, commit:slot,
--     commit:save_sync, commit:sounds, land (the director's
--     queued_item_ready: atlas uploads), land_collect (full collects in it),
--     init, first_draw (the whole frame the new map was first drawn in);
--     the split (route cover): collect_held / land_collect_held (full
--     collects owed, not run: ms 0), gc (the stepped collection, a piece a
--     frame), gc_floor (past GC_MAX_FRAMES), gc_flush (owed at the end).
--     A caller's ms includes its nested steps (overlapping, not subtracted):
--     prepare holds tree + stage + drop, unload holds collect, land holds
--     land_collect.
--   [WORLDMOVE] cache kr1->krf: max_ms begin_load= hash= new_image= gc_step=
--     (W11, after the steps line, with world_cache loaded: its worst frame of
--     each piece while the move ran; on route seamless the IN's tile reads)
--   [WORLDMOVE] worst kr1->krf: in=<w>; load=<w>; out=<w> (W7B F1, last line
--     of a move): each phase's longest frame, <w> = f<n>/<ms>ms parts=<name>:
--     <ms>,... (its noted pieces, longest first, PARTS_SHOWN at most; none)
--     untimed=<frame ms less the pieces: the game's update, draw, its own
--     collectgarbage("step") (tools/game_src/main.lua:677) and present>
--     tex_d=<texture MB change over the frame: + an upload, - a delete; n/a>
--     kb_d=<Lua heap KB change: - a sweep> cache=r<reads begun>/u<uploads>/
--     e<evictions> (world_cache's counts over the frame; n/a); "none" for a
--     phase with no frame. Every IN in every run up to 20261221-214726 read
--     worst=in (no piece noted), so the long frame's work was never named.
-- Route "seamless" (the owner's 07:14 unified world, 2026-12-21): when
-- world_cache reads a v 4 index (unified(): the three maps are in its
-- tiles) and its LOD is up at the click, no clouds at all: world_clouds is
-- neither prepared (no snapshot canvas) nor drawn. The IN reads every tile
-- in view (world_map steps the cache with no map rect left out) until
-- world_cache.ready_for(camera) or SEAMLESS_WAIT_S, then go(); the camera
-- stays where it is. The cover item stands in for screen_loading as on
-- route cover, but draws the world itself (world_cache.draw_seamless at the
-- camera of the go) while the old map is gone and the new one is not yet
-- in the world view: "closed", and "opening" until world_map is on the new
-- map (OUT_MAX_S at most). The split's spread collect runs as on cover.
-- Over the world it draws world_dark's rest look with the target bright
-- (tint_rects), and the IN also waits for world_dark's uncover to end.
-- The summary line ends clouds_cover=0 (1 on route cover) seamless_frames=N
-- seamless_miss=N ("closed" frames with no world drawn).
--
-- Memory: lua_kb = collectgarbage("count"), tex_mb =
-- love.graphics.getStats().texturememory / 2^20 (-1 if unreadable); "map" at
-- the request (on the old map), "peak" the highest at any frame start of the
-- move, "after" at the frame after the swap (on the new map).
local log = require("mod.logger").get("WORLDMOVE")

local M = {}

M.CLOUDS_MODULE = "mod.ui.world_clouds"
M.BUDGET_MS = 33          -- the owner's frame limit while clouds move
M.FAIL_HOLD_S = 2.5       -- the error shows this long before the clouds part
M.MOVE_MAX_S = 60         -- the probe gives up on a move (logged; nothing else)
M.COVER_MAX_S = 2.0       -- s from begin_in to covered (~0.4 s) before today's route
M.OUT_MAX_S = 4.0         -- s for the clouds to take and finish the out (~0.6 s)
M.CAMERA_S = 0.9          -- s of the camera's ease; the clouds cover at about 2/3
M.SEAMLESS_WAIT_S = 1.5   -- s the seamless IN waits for the tiles in view (LOD under)
M.CACHE_MODULE = "mod.coop.world_cache"
M.MAP_MODULE = "mod.coop.world_map"
M.DARK_MODULE = "mod.ui.world_dark"
M.FAIL_TEXT = "This land could not be loaded."   -- clouds add "Taking you back."
M.NAMES = { kr1 = "kr1", kr2 = "krf", kr3 = "kro" }   -- KR_GAME -> log name
M.PHASES = { "in", "load", "out" }
M.PARTS_SHOWN = 4         -- pieces named per worst frame (W7B F1)
M.CARD_HOLD_S = 2.5       -- W31A-02: the seamless fail card stays this long on the map back
M.CARD_SHOT_S = 0.3       -- autotest: the card's shot this long after it went up
M.CARD_SHOT_MAX_S = 5.0   -- autotest: the card waits at most this long for that shot
M.CARD_SHOT = "world_fail_card"   -- runner.world_shot: _mp_autotest_<role>_world_fail_card.png
M.BACK_LAND_MAX_S = 10.0  -- W31A-02: a way back waits this long for the failed map's load

M.move = nil       -- the running move
M.last = nil       -- the last finished move: {line, result, route, ...}
M.back_of = nil    -- set while a failed move requests its way back
M.clouds_broken = false   -- the clouds never covered or parted: off for the process
M._no_clouds = false      -- the cloud module failed to load (not retried)
M._told = {}              -- once-per-process error keys
M.card = nil              -- W31A-02: the seamless fail card waiting for (or on) the map back

local BACK = { back = true }   -- begin_out's option after fail()

local function now()
  local l = rawget(_G, "love")
  if type(l) == "table" and l.timer and l.timer.getTime then return l.timer.getTime() end
  return os.clock()
end

local function first_line(s)
  return (tostring(s):match("^[^\n]*"):sub(1, 200))
end

local function name_of(game)
  return M.NAMES[game] or tostring(game)
end

-- Lua heap KB and texture MB (-1 when love.graphics.getStats is missing).
local function memory()
  local kb = collectgarbage("count")
  local mb = -1
  local l = rawget(_G, "love")
  local g = type(l) == "table" and l.graphics or nil
  if type(g) == "table" and type(g.getStats) == "function" then
    local ok, s = pcall(g.getStats)
    if ok and type(s) == "table" and type(s.texturememory) == "number" then
      mb = s.texturememory / 1048576
    end
  end
  return kb, mb
end

-- W7B F1: world_cache's running counts (tile reads begun, uploads,
-- evictions; world_cache.lua begin_load, install, evict), or nil.
local function cache_counts()
  local wc = package.loaded["mod.coop.world_cache"]
  if type(wc) ~= "table" then return nil end
  local r, u, e = wc._next_id, wc._loaded, wc._evicted
  if type(r) ~= "number" or type(u) ~= "number" or type(e) ~= "number" then return nil end
  return r, u, e
end

-- True when this session moves on the world map (fuse_proof checked the flag).
function M.on()
  local fuse = package.loaded["mod.coop.fuse"]
  return type(fuse) == "table" and type(fuse.is_one_kingdom) == "function"
    and fuse.is_one_kingdom() == true
end

-- The cloud module when it can draw, else nil, why.
local function clouds_module()
  if M.clouds_broken then return nil, "clouds off (never covered or parted)" end
  local ok, c = pcall(require, M.CLOUDS_MODULE)
  if not (ok and type(c) == "table") then return nil, "no cloud module" end
  if type(c.available) ~= "function" then return nil, "cloud module has no available()" end
  local ok2, av = pcall(c.available)
  if not (ok2 and av == true) then return nil, "clouds not available" end
  return c
end

-- One cloud call; a throw is logged once per move and reads as "no answer".
local function cloud(m, fn, ...)
  local c = m.clouds
  local f = c and c[fn]
  if type(f) ~= "function" then return nil, true end
  local ok, r = pcall(f, ...)
  if ok then return r, false end
  if not m.cloud_error then
    m.cloud_error = fn
    log.error("clouds %s failed: %s", fn, first_line(r))
  end
  return nil, true
end

-- A cloud question: true, or true anyway when the clouds cannot answer (the
-- move then goes on without them rather than hang under the cover).
local function cloud_yes(m, fn)
  local r, broken = cloud(m, fn)
  return r == true or broken
end

-- W21C-08 (TASK-649 #5, 658 #3): the error on route seamless, where no
-- clouds run: world_clouds.show_seamless_fail(screen, text) gives a handle
-- (m.seamless_fail, true when it gave none), cleared with
-- clear_seamless_fail(handle) when the move (or its way back) finishes.
-- Each call in a pcall; nothing when the module or the function is absent.
-- W21C-04 contract: show_seamless_fail gets the real map screen (the one
-- whose window is a live KUI view: screen_map, else the director's active
-- item, director.lua:224), so the wood card goes on screen_map.window; the
-- camera view (world_map.screen_view) only when neither has one.
local function fail_screen(view)
  local d = package.loaded["director"]
  local screens = { package.loaded["screen_map"], type(d) == "table" and d.active_item or nil }
  for i = 1, 2 do   -- either may be nil (no ipairs)
    local s = screens[i]
    local w = type(s) == "table" and s.window or nil
    if type(w) == "table" and type(w.add_child) == "function" then return s end
  end
  return view
end

local function seamless_notice(fn, ...)
  local c = package.loaded[M.CLOUDS_MODULE]
  if type(c) ~= "table" then
    local ok, r = pcall(require, M.CLOUDS_MODULE)
    c = ok and r or nil
  end
  local f = type(c) == "table" and c[fn] or nil
  if type(f) ~= "function" then return nil end
  local args = { n = select("#", ...), ... }
  if fn == "show_seamless_fail" then args[1] = fail_screen(args[1]) end
  local ok, r = pcall(f, unpack(args, 1, args.n))
  if not ok then
    log.error("[WORLDMOVE] clouds %s failed: %s", fn, first_line(r))
    return nil
  end
  if r == nil then return true end
  return r
end

local function clear_notice(m)
  local h = m.seamless_fail
  if h == nil then return end
  m.seamless_fail = nil
  seamless_notice("clear_seamless_fail", h)
end

-- W21C-08 (A-3), autotest only: --mp-world-move-fail <piece> (the runner's
-- cfg.world_move_fail; the runner is loaded in autotest runs only). A covered
-- move from the map takes it at its begin (m.force); it fires once at that
-- piece, as a real failure there, and the flag is cleared then.
M.FORCE_PIECES = { commit = true, queue = true, init = true, prepare = true }
M.FORCE_WHY = "forced (autotest --mp-world-move-fail)"

local function runner_cfg()
  local r = package.loaded["mod.autotest.runner"]
  return type(r) == "table" and type(r.cfg) == "table" and r.cfg or nil
end

local function force_armed()
  local cfg = runner_cfg()
  local piece = cfg and cfg.world_move_fail
  return M.FORCE_PIECES[piece] and piece or nil
end

-- True once, when m's forced piece is piece (the flag cleared).
local function forced(m, piece)
  if m.force ~= piece then return false end
  m.force = nil
  local cfg = runner_cfg()
  if cfg and cfg.world_move_fail == piece then cfg.world_move_fail = nil end
  m.forced_fail = true   -- W31A-02: the fail card's autotest shot
  log.info("[WORLDMOVE] autotest: forced fail at %s on %s->%s", piece, name_of(m.from),
    name_of(m.to))
  return true
end

-- The forced commit: after fuse_proof's commit (on_unload) went through.
local function force_commit(m)
  local p = m.p
  if p.committed and not p.failed and forced(m, "commit") then
    p.failed = "commit: " .. M.FORCE_WHY
  end
end

-- W31A-02 (TASK-649 #5 / 658 #3 / 659 #3): a seamless move that fails once
-- its map is queued (commit, queue, init, prepare) has no live window then:
-- the old map is unloaded or about to be, the cover has none (TASK-659 run
-- 192309: "no card: no screen window"). Its card waits in M.card and goes up
-- on the map back: the first frame no move runs and the director's active
-- item is a map with a live KUI window (screen_map's init builds it). It
-- stays CARD_HOLD_S, or until that window goes or a new move begins; in an
-- autotest run (a forced fail, or --mp-world-shots 1) also until its shot,
-- CARD_SHOT_S after it went up, CARD_SHOT_MAX_S at most.
local function clear_card(why)
  local cd = M.card
  if not cd then return end
  M.card = nil
  if cd.handle == nil then   -- never went up: no window came
    log.debug("[WORLDMOVE] fail card dropped (%s), never up", why)
    return
  end
  seamless_notice("clear_seamless_fail", cd.handle)
  log.info("[WORLDMOVE] fail card cleared (%s)", why)
end

local function card_wait(m)
  local was = M.card
  if was and was.handle ~= nil then clear_card("a new failure") end
  local cfg = runner_cfg()
  local shoot = cfg ~= nil and (m.forced_fail == true or cfg.world_shots == true
    or (was ~= nil and was.shoot == true))
  M.card = { text = M.FAIL_TEXT, t_wait = now(), shoot = shoot }
  log.info("[WORLDMOVE] %s->%s fail card waits for the map back", name_of(m.from),
    name_of(m.to))
end

-- The director's active item when it is a map with a live KUI window, and
-- that window; else nil.
local function map_window()
  local d = package.loaded["director"]
  local ai = type(d) == "table" and d.active_item or nil
  if not (type(ai) == "table" and ai.item_name == "map") then return nil end
  local w = ai.window
  if type(w) == "table" and type(w.add_child) == "function" then return ai, w end
  return nil
end

-- The card's autotest shot through the runner's shot path; true once taken
-- or when there is no runner to take it.
local function card_shot()
  local r = package.loaded["mod.autotest.runner"]
  if type(r) ~= "table" or type(r.world_shot) ~= "function" then return true end
  local ok, taken, saved = pcall(r.world_shot, M.CARD_SHOT)
  if not ok then
    log.error("[WORLDMOVE] fail card shot failed: %s", first_line(taken))
    return true
  end
  if taken then
    log.info("[WORLDMOVE] fail card shot %s saved=%s", M.CARD_SHOT, tostring(saved))
  end
  return taken == true
end

-- M.map_frame, every frame: puts the waiting card up, holds it, clears it.
local function card_frame()
  local cd = M.card
  if not cd or M.move then return end
  local screen, win = map_window()
  if cd.handle == nil then
    if not win then return end
    cd.handle = seamless_notice("show_seamless_fail", screen, cd.text)
    if cd.handle == nil then
      M.card = nil   -- W31D-01: one try only; seamless_notice already logged a throw
      return
    end
    cd.win, cd.t_up = win, now()
    log.info("[WORLDMOVE] fail card up on the %s map back, %.0f ms after the failure",
      name_of(rawget(_G, "KR_GAME")), (cd.t_up - cd.t_wait) * 1000)
    return
  end
  if win ~= cd.win then return clear_card("map left") end
  local held = now() - cd.t_up
  if cd.shoot and not cd.shot and held >= M.CARD_SHOT_S then cd.shot = card_shot() end
  local shot_done = cd.shot or not cd.shoot or held >= M.CARD_SHOT_MAX_S
  if held >= M.CARD_HOLD_S and shot_done then clear_card("held") end
end

-- Both routes where the cover item stands in for the loading screen.
local function covered_route(m)
  return m.route == "cover" or m.route == "seamless"
end

local function loaded(name)
  local t = package.loaded[name]
  return type(t) == "table" and t or nil
end

local function on_map()
  local w = package.loaded["mod.coop.world_map"]
  if not (type(w) == "table" and type(w.active) == "function") then return false end
  local ok, on = pcall(w.active)
  return ok and on == true
end

-- True while world_cache holds a v 4 index (the unified world).
local function unified()
  local wc = loaded(M.CACHE_MODULE)
  if not (wc and type(wc.unified) == "function") then return false end
  local ok, u = pcall(wc.unified)
  return ok and u == true
end

-- True when a move from the map now takes the seamless route: the world map
-- on screen, a v 4 index read and its LOD up.
function M.seamless_ok()
  local wc = loaded(M.CACHE_MODULE)
  if not (wc and type(wc.thumb) == "function" and on_map() and unified()) then return false end
  local ok, th = pcall(wc.thumb)
  return ok and th ~= nil
end

-- The camera now (world_map.screen_view), or nil.
local function screen_view()
  local w = loaded(M.MAP_MODULE)
  if not (w and type(w.screen_view) == "function") then return nil end
  local ok, v = pcall(w.screen_view)
  return ok and type(v) == "table" and v or nil
end

-- W23G-01: world_map's click glide (glide_target, gliding, settle_glide),
-- its first two returns; nil when world_map lacks it or it throws.
local function glide_call(fn)
  local w = loaded(M.MAP_MODULE)
  if not (w and type(w[fn]) == "function") then return nil end
  local ok, a, b = pcall(w[fn])
  if not ok then return nil end
  return a, b
end

-- True unless world_dark's click-to-uncover still runs (k < 1): the old
-- map stays until the clicked realm is fully bright and its fog gone.
local function uncover_done()
  local dk = loaded(M.DARK_MODULE)
  if not (dk and type(dk.uncovering) == "function") then return true end
  local ok, target, k = pcall(dk.uncovering)
  if not ok or target == nil then return true end
  return type(k) == "number" and k >= 1
end

-- The seamless IN's end: every tile in view resident (world_cache
-- ready_for) and the uncover done, or SEAMLESS_WAIT_S since the click (the
-- LOD shows under the rest; one line).
-- W11: asked at the go's camera rect, read once (m.ready_cam). On this
-- route that is the click's: no ease (m.cam is the cloud route's), no edge
-- pan while a move runs, and world_map's first_camera keeps it.
-- W23G-01: the click's glide moves it: the rect is the glide's end, and the
-- go waits for the glide too (move_in settles it at the go).
local function seamless_ready(m)
  if m.held then return true end
  local wc, w = loaded(M.CACHE_MODULE), loaded(M.MAP_MODULE)
  local rc = m.ready_cam
  if not rc then
    local v = screen_view()
    if v then
      rc = { x = v.x, y = v.y, w = v.w, h = v.h }
      local gx, gy = glide_call("glide_target")
      if type(gx) == "number" and type(gy) == "number" then rc.x, rc.y = gx, gy end
      m.ready_cam = rc
    end
  end
  local ok, r = false, false
  if wc and w and rc and type(wc.ready_for) == "function" then
    ok, r = pcall(wc.ready_for, w, rc)
  end
  local tiles = ok and r == true
  local bright = uncover_done()
  local still = glide_call("gliding") == true
  if tiles and bright and not still then return true end
  if now() - m.t_in <= M.SEAMLESS_WAIT_S then return false end
  log.info("[WORLDMOVE] seamless: %s in %.1f s; going on", not tiles
    and "the tiles in view not all read (the LOD under them)"
    or (bright and "the camera glide not done" or "the uncover not done"),
    M.SEAMLESS_WAIT_S)
  return true
end

-- W11: world_cache's maxima since the last call (move_ms, which starts
-- them over), or nil.
local function cache_ms()
  local wc = loaded(M.CACHE_MODULE)
  if not (wc and type(wc.move_ms) == "function") then return nil end
  local ok, r = pcall(wc.move_ms)
  return ok and type(r) == "table" and r or nil
end

-- At the go: what world_dark shows once the uncover ended (the target
-- bright, every other area at rest), as rects for the swap frames: dark,
-- sea and coming-soon cells black at world_dark.DARK, a grey game's cells
-- world_map.GREY (world_dark.cells with the target live). nil when no dark
-- layer is on (plain co-op, no fill): the world is drawn bright as before.
-- No `never` strip (W23E-01, as world_map.dark_on since W23D-02): world_dark
-- holds a never box as a hard hole, the sharp x = 0 / y = 1080 slice.
local function tint_rects(m)
  local dk, w = loaded(M.DARK_MODULE), loaded(M.MAP_MODULE)
  if not (dk and w and type(dk.active) == "function" and type(dk.cells) == "function") then
    return nil
  end
  local ok, on = pcall(dk.active)
  if not (ok and on == true) then return nil end
  local grey = {}
  for g in pairs(type(w._grey) == "table" and w._grey or {}) do grey[g] = true end
  local o = { live = w.CAMPAIGN_OF and w.CAMPAIGN_OF[m.to], layout = w.LAYOUT, order = w.ORDER,
    map_w = w.MAP_W, map_h = w.MAP_H, world = w.WORLD, coming_soon = w.COMING_SOON,
    grey = grey }
  local ok2, cells = pcall(dk.cells, o)
  if not (ok2 and type(cells) == "table") then return nil end
  m.tint_o = o   -- world_dark's soft swap look reads the same layout
  local black, gc = { 0, 0, 0, dk.DARK }, w.GREY or { 104, 104, 104, 255 }
  local out = {}
  for _, c in ipairs(cells) do
    local col = nil
    if c.kind == "dark" or c.kind == "sea" or c.kind == "soon" then
      col = black
    elseif c.kind == "grey" then
      col = gc
    end
    if col then
      out[#out + 1] = { x = c.x, y = c.y, w = c.w, h = c.h, color = col,
        grey = (c.kind == "grey") }
    end
  end
  return out
end

-- The tint at view v (draw_seamless's transform), in world units. First
-- world_dark.draw_swap_soft(o, target) (its rounded, feathered rest look
-- with the target bright, colour white), when it has one and it draws
-- (truthy); else, or if it throws (one line), the rects in view. The soft
-- look leaves grey cells as holes, so its frames still draw the grey rects.
local function draw_tint(G, v, rects, m)
  G.translate(v.ox or 0, v.oy or 0)
  G.scale(v.scale, v.scale)
  G.translate(-v.x, -v.y)
  local dk, o = loaded(M.DARK_MODULE), m and m.tint_o
  local soft = false
  if o and type(dk) == "table" and type(dk.draw_swap_soft) == "function" then
    G.setColor(255, 255, 255, 255)
    local ok, done = pcall(dk.draw_swap_soft, o, o.live)
    soft = (ok and done) and true or false
    if not ok and not m.soft_error then
      m.soft_error = true
      log.error("[WORLDMOVE] seamless soft tint failed: %s; rects", first_line(done))
    end
  end
  local n = 0
  for _, r in ipairs(rects) do
    if (not soft or r.grey) and r.x < v.x + v.w and v.x < r.x + r.w
        and r.y < v.y + v.h and v.y < r.y + r.h then
      local k = r.color
      G.setColor(k[1], k[2], k[3], k[4])
      G.rectangle("fill", r.x, r.y, r.w, r.h)
      n = n + 1
    end
  end
  return n
end

-- The seamless cover's draw (route seamless): the world at the go's camera
-- while the old map is gone ("closed") and, "opening", until world_map is
-- on the new map, then the dark tint over every area but the target's
-- (m.tint), so no other realm shows bright in the swap. world_cache
-- draw_seamless pushes, pcalls its drawing and pops, and never throws; the
-- tint's push and pop sit outside its pcall too. seamless_miss counts the
-- "closed" frames the world was not drawn.
local function seamless_draw(m, c)
  local st = c.transition_state
  if st == "opening" then
    if on_map() then return end
  elseif st ~= "closed" then
    return
  end
  local v, wc = m.view, loaded(M.CACHE_MODULE)
  local drawn = v and wc and type(wc.draw_seamless) == "function"
    and wc.draw_seamless(v.x, v.y, v.scale, v.w, v.h, v.ox, v.oy, v.under)
  if not drawn then
    if st == "closed" then m.seamless_miss = m.seamless_miss + 1 end
    return
  end
  m.seamless_frames = m.seamless_frames + 1
  local l = rawget(_G, "love")
  local G = type(l) == "table" and l.graphics or nil
  if not (m.tint and type(G) == "table") then return end
  G.push("all")
  local ok, err = pcall(draw_tint, G, v, m.tint, m)
  G.pop()
  if not ok and not m.tint_error then
    m.tint_error = true
    log.error("[WORLDMOVE] seamless tint failed: %s", first_line(err))
  end
end

local function new_phase()
  return { n = 0, sum = 0, max = 0, over = 0, worst = "none" }
end

-- A timed piece of the frame; the frame's label is its longest piece.
local function note_piece(m, name, ms)
  log.debug("[WORLDMOVE] f=%d phase=%s piece=%s piece_ms=%.1f", m.frames + 1, m.phase,
    name, ms)
  if ms > m.piece_ms then m.piece, m.piece_ms = name, ms end
  if ms > 0 then m.parts[name] = (m.parts[name] or 0) + ms end   -- W7B F1
end

function M.note(name, seconds)
  local m = M.move
  if not m then return end
  note_piece(m, name, (seconds or 0) * 1000)
  if name == "unload" then force_commit(m) end   -- fuse_proof's note after on_unload
end

-- The steps line's record: a step's first run adds it in order; later runs
-- of the same name add to it (f = the frame it ran in, as note_piece's).
local function add_step(m, name, ms, f)
  local s = m.step_of[name]
  if not s then
    s = { name = name, ms = 0, n = 0, max = 0, f0 = f, f1 = f }
    m.step_of[name] = s
    m.steps[#m.steps + 1] = s
  end
  s.ms, s.n, s.f1 = s.ms + ms, s.n + 1, f
  if ms > s.max then s.max = ms end
end

-- fuse_proof and fuse_switch: a timed step of the running move (seconds).
function M.step(name, seconds)
  local m = M.move
  if m then add_step(m, name, (seconds or 0) * 1000, m.frames + 1) end
end

-- TASK-659 split: on route cover the full collects of the old map's unload
-- (one per atlas group and one after, all/director.lua 2021 :345-367,
-- lib/klove/image_db.lua :333; 511-738 ms in one frame in run W4) and of the
-- landing (one per canvas image, image_db :227) are not run (fuse_proof's
-- swap) but owed here: gc_frame, called by fuse_proof's queued_item_ready
-- wrapper each frame, runs collectgarbage("step", 0) for at most
-- GC_STEP_MS a frame until GC_CYCLES cycle ends were seen after the last
-- owed collect (the cycle running at the drop may have marked the dropped
-- atlases already; the next whole one frees them). While the old map's
-- collect is owed (g.hold) no new atlas lands, so the old map's textures
-- never overlap the new map's more than today; nothing runs in the unload's
-- own frame. A landing's owed collect steps beside the landing, and its
-- ready answer waits for it; so each canvas image a landing drops (W4: 2
-- canvas landings a move) lives until two cycles end, not to the landing's
-- end as today. Past GC_MAX_FRAMES: one full collect (the floor). A move
-- that ends with a collect owed (failed, timeout, replaced) runs one full
-- collect in finish.
M.GC_STEP_MS = 6
M.GC_CYCLES = 2
M.GC_MAX_FRAMES = 120

-- TASK-659 split r2, memory guard: the spread keeps the old map's Lua
-- garbage live while the new map allocates (W4 lua_kb map->after: 18-28 MB
-- a move), and a joiner died of low memory in the low 2 GB (W5, largest
-- free block 2.7 MB). So the path is chosen once, at the old map's unload,
-- from world_cache.low2g(): the spread only with at least GC_FREE_MB free
-- and a GC_LARGEST_MB largest block there, else (or unreadable) today's full
-- collects for the whole move. GC_FREE_MB = the worst garbage held (W4 28.5
-- MB) + world_cache.LOW2G_WARN_MB 8 of margin. GC_LARGEST_MB = above both
-- joiner deaths' readings (W5b 2.7, W5 4.0 after the fill); every reading
-- seen is at most 7.8, so a reading like those takes today's path.
M.GC_FREE_MB = 37
M.GC_LARGEST_MB = 4.5

-- The low 2 GB now (world_cache, loaded by world_map), "free/largest" in MB
-- or "n/a" (not loaded, a throw, or the walk did not finish); free, largest.
local function low2g_now()
  local wc = package.loaded["mod.coop.world_cache"]
  if type(wc) ~= "table" or type(wc.low2g) ~= "function" then return "n/a" end
  local ok, free, largest = pcall(wc.low2g)
  if not (ok and type(free) == "number" and type(largest) == "number") then return "n/a" end
  return string.format("%.1f/%.1f", free, largest), free, largest
end

-- fuse_proof: true when this move's full collects are owed to gc_frame. The
-- first call of a covered move (the old map's unload: the director calls
-- ready only after it, all/director.lua 2021 :646-655) picks the path.
function M.gc_split()
  local m = M.move
  if not (m ~= nil and covered_route(m)) then return false end
  if m.gc_path == nil then
    local text, free, largest = low2g_now()
    m.low2g_unload = text
    if free and free >= M.GC_FREE_MB and largest >= M.GC_LARGEST_MB then
      m.gc_path = "spread"
    else
      m.gc_path = "full"
    end
  end
  return m.gc_path == "spread"
end

-- The old map's collect is paid (cycles, floor or flush): the second reading.
local function hold_end(m, g)
  if g.hold and not m.low2g_end then m.low2g_end = low2g_now() end
end

-- fuse_proof's swap, for a full collect not run (name: collect or
-- land_collect); counted in the steps line as <name>_held.
function M.held_collect(name)
  local m = M.move
  if not m then return end
  local g = m.gc
  if not g then
    g = { frames = 0, hold = false }
    m.gc = g
  end
  g.ends = 0
  if name == "collect" then
    g.hold = true
    m.unload_frame = m.frames
  end
  add_step(m, name .. "_held", 0, m.frames + 1)
end

-- fuse_proof: true while a collect is owed.
function M.gc_owed()
  local m = M.move
  return m ~= nil and m.gc ~= nil
end

-- fuse_proof's queued_item_ready wrapper, before the original, each frame:
-- one bounded piece of the owed collection. True while no atlas may land.
function M.gc_frame()
  local m = M.move
  local g = m and m.gc
  if not g then return false end
  if m.unload_frame == m.frames then return g.hold end
  g.frames = g.frames + 1
  local t0 = now()
  local name = "gc"
  if g.frames > M.GC_MAX_FRAMES then
    name = "gc_floor"
    collectgarbage()
    g.ends = M.GC_CYCLES
  else
    repeat
      if collectgarbage("step", 0) then g.ends = g.ends + 1 end
    until g.ends >= M.GC_CYCLES or (now() - t0) * 1000 >= M.GC_STEP_MS
  end
  local ms = (now() - t0) * 1000
  note_piece(m, name, ms)
  add_step(m, name, ms, m.frames + 1)
  if g.ends < M.GC_CYCLES then return g.hold end
  m.gc = nil
  hold_end(m, g)
  return false
end

local function steps_text(m)
  local parts = {}
  for i, s in ipairs(m.steps) do
    if s.n == 1 then
      parts[i] = string.format("%s=%.0f@f%d", s.name, s.ms, s.f0)
    else
      parts[i] = string.format("%s=%.0f/%dmax%.0f@f%d-%d", s.name, s.ms, s.n, s.max, s.f0,
        s.f1)
    end
  end
  return #parts > 0 and table.concat(parts, " ") or "none"
end

-- W7B F1: the frame just ended (f, ms) with its noted pieces and what
-- changed since the last frame start (m.prev): Lua KB, texture MB (nil when
-- unreadable either side) and world_cache's reads, uploads, evictions.
local function frame_detail(m, ms, kb, mb, r, u, e)
  local pv = m.prev
  local d = { f = m.frames, ms = ms, parts = m.parts, kb = kb - pv.kb }
  if mb >= 0 and pv.mb >= 0 then d.mb = mb - pv.mb end
  if r and pv.r then d.reads, d.ups, d.evicts = r - pv.r, u - pv.u, e - pv.e end
  return d
end

local function detail_text(d)
  if not d then return "none" end
  local list, sum = {}, 0
  for name, ms in pairs(d.parts) do
    list[#list + 1] = { name, ms }
    sum = sum + ms
  end
  table.sort(list, function(a, b)
    if a[2] ~= b[2] then return a[2] > b[2] end
    return a[1] < b[1]
  end)
  local names = {}
  for i = 1, math.min(#list, M.PARTS_SHOWN) do
    names[i] = string.format("%s:%.1f", list[i][1], list[i][2])
  end
  return string.format("f%d/%.0fms parts=%s untimed=%.1f tex_d=%s kb_d=%.0f cache=%s", d.f,
    d.ms, #names > 0 and table.concat(names, ",") or "none", math.max(d.ms - sum, 0),
    d.mb and string.format("%+.1f", d.mb) or "n/a", d.kb,
    d.reads and string.format("r%d/u%d/e%d", d.reads, d.ups, d.evicts) or "n/a")
end

function M.net_call()
  local m = M.move
  if m then m.net = m.net + 1 end
end

local function attach(on)
  local mh = package.loaded["mod.main_hook"]
  if type(mh) == "table" then mh.world_move = on and M or nil end
end

-- S2 r2: the old map takes no input from the request until the move ends.
-- The director hands input to its active item (all/director.lua 2021
-- :768-860); the map's own handlers (all-desktop/screen_map.lua :865-1068:
-- Esc opens options or closes a panel, the mouse reaches its window: level
-- flags, Battle, our world map's flags) are swapped on the item for ones
-- that answer without passing on (keypressed answers true, so the director
-- skips ISM too). The originals stay on the item (_mp_wm_lock) and come back
-- when the move ends (finish, drop); a lock whose move is over restores the
-- item on its first call and passes that call on.
M.LOCK_KEYS = { "keypressed", "keyreleased", "textinput", "mousepressed", "mousereleased",
  "wheelmoved", "touchpressed", "touchreleased", "touchmoved", "gamepadpressed",
  "gamepadreleased" }

local function unlock_item(item, m)
  local lk = type(item) == "table" and rawget(item, "_mp_wm_lock") or nil
  if not lk or (m and lk.m ~= m) then return end
  rawset(item, "_mp_wm_lock", nil)
  for k, fn in pairs(lk.fns) do
    if rawget(item, k) == fn then rawset(item, k, lk.orig[k]) end
  end
end

local function lock_input(m, item)
  if type(item) ~= "table" then return end
  unlock_item(item)
  local lk = { m = m, orig = {}, fns = {} }
  for _, k in ipairs(M.LOCK_KEYS) do
    lk.orig[k] = rawget(item, k)
    lk.fns[k] = function(...)
      if M.move == m then return k == "keypressed" or nil end
      if rawget(item, "_mp_wm_lock") == lk then unlock_item(item) end
      local f = lk.orig[k]
      if type(f) == "function" then return f(...) end
    end
    rawset(item, k, lk.fns[k])
  end
  rawset(item, "_mp_wm_lock", lk)
  m.locked = item
end

local function fail(m, piece, why)
  if m.failed then return end
  m.failed = { piece = piece, why = first_line(why), t = now() }
  log.error("[WORLDMOVE] %s->%s failed at %s: %s; back on %s", name_of(m.from), name_of(m.to),
    piece, m.failed.why, name_of(m.from))
  cloud(m, "fail", M.FAIL_TEXT)
  if m.route == "seamless" and m.queued_done then   -- W31A-02: up on the map back
    card_wait(m)
  elseif m.route == "seamless" and m.seamless_fail == nil then   -- W21C-08: no clouds here
    m.seamless_fail = seamless_notice("show_seamless_fail", m.view or screen_view(), M.FAIL_TEXT)
  end
end

-- The clouds did not cover or part in time: the move goes on without them
-- and they stay off for the rest of the process (no reset in TASK-658).
local function give_way(m, what, s)
  if M.clouds_broken then return end
  M.clouds_broken = true
  log.error("[WORLDMOVE] %s->%s clouds did not %s in %.1f s; going on without them",
    name_of(m.from), name_of(m.to), what, s)
end

-- TASK-660: lockstep's [NET MOVE] probe (move_begin / move_end), read at call
-- time; nothing without lockstep (solo, tests). S660-1: only name_of() values
-- and finish's fixed words (shown, failed, timeout, replaced) go in.
local function net_move(fn, ...)
  local ls = package.loaded["mod.net.lockstep"]
  if type(ls) == "table" and type(ls[fn]) == "function" then pcall(ls[fn], ...) end
end

-- Ends the probe of m: three phase lines and the summary, at info.
local function finish(m, result, t)
  if M.move ~= m then return end
  M.move = nil
  unlock_item(m.locked, m)
  if m.item and m.init_wrap and rawget(m.item, "init") == m.init_wrap then
    m.item.init = m.init_orig
  end
  clear_notice(m)   -- W21C-08: a way back took it over first (go_back)
  if m.gc then   -- TASK-659 split: the owed collect, at once
    local g = m.gc
    m.gc = nil
    local t0 = now()
    collectgarbage()
    add_step(m, "gc_flush", (now() - t0) * 1000, m.frames + 1)
    hold_end(m, g)
  end
  local kb, mb = memory()
  local route = name_of(m.from) .. "->" .. name_of(m.to)
  for _, ph in ipairs(M.PHASES) do
    local s = m.phases[ph]
    log.info("[WORLDMOVE] %s phase=%s n=%d max_ms=%.0f avg_ms=%.1f over%d=%d worst=%s",
      route, ph, s.n, s.max, s.n > 0 and s.sum / s.n or 0, M.BUDGET_MS, s.over, s.worst)
  end
  -- the worst frame while the clouds moved (in and out), on route cover
  local moving = -1
  if m.route == "cover" then moving = math.max(m.phases["in"].max, m.phases.out.max) end
  local line = string.format("WORLD MOVE %s: in=%.0f load=%.0f out=%.0f total_ms=%.0f"
    .. " worst frame=%.0f at %s clouds_max_ms=%.0f loading_screen=%d route=%s result=%s"
    .. " net=%d/%d lua_kb=%.0f/%.0f/%.0f tex_mb=%.0f/%.0f/%.0f"
    .. " gc_path=%s low2g=%s low2g_end=%s clouds_cover=%d seamless_frames=%d"
    .. " seamless_miss=%d", route,
    m.phases["in"].sum,
    m.phases.load.sum, m.phases.out.sum, ((t or now()) - m.t_req) * 1000, m.worst_ms,
    m.worst_at, moving, m.loading_screen, m.route, result, m.net, math.max(m.frames - 1, 0),
    m.kb_map, m.kb_peak, kb,
    m.mb_map, m.mb_peak, mb, m.gc_path or "none", m.low2g_unload or "-", m.low2g_end or "-",
    m.route == "cover" and 1 or 0, m.seamless_frames, m.seamless_miss)
  log.info("[WORLDMOVE] %s", line)
  log.info("[WORLDMOVE] steps %s: %s", route, steps_text(m))
  local cm = cache_ms()
  if cm then
    log.info("[WORLDMOVE] cache %s: max_ms begin_load=%.1f hash=%.1f new_image=%.1f"
      .. " gc_step=%.1f", route, tonumber(cm.begin_load) or -1, tonumber(cm.hash) or -1,
      tonumber(cm.new_image) or -1, tonumber(cm.gc_step) or -1)
  end
  log.info("[WORLDMOVE] worst %s: in=%s; load=%s; out=%s", route,
    detail_text(m.phases["in"].wf), detail_text(m.phases.load.wf), detail_text(m.phases.out.wf))
  net_move("move_end", result)
  M.last = { line = line, result = result, route = m.route, from = m.from, to = m.to,
    loading_screen = m.loading_screen, frames = m.frames, net = m.net, phases = m.phases }
  if M.move == nil then attach(false) end
end

-- The world map camera's ease from its centre now to the centre of the
-- target game's map (world_map.camera / to_world / look_at), or nil.
local function camera_plan(m)
  local w = package.loaded["mod.coop.world_map"]
  if not (type(w) == "table" and type(w.camera) == "function"
      and type(w.look_at) == "function" and type(w.to_world) == "function") then
    return nil
  end
  local ok, cx, cy, vw, vh = pcall(w.camera)
  if not (ok and cx and vw) then return nil end
  local ok2, tx, ty = pcall(w.to_world, w.CAMPAIGN_OF and w.CAMPAIGN_OF[m.to],
    (w.MAP_W or 0) / 2, (w.MAP_H or 0) / 2)
  if not (ok2 and tx) then return nil end
  return { look_at = w.look_at, x0 = cx + vw / 2, y0 = cy + vh / 2, x1 = tx, y1 = ty }
end

-- The camera at k (0..1) of its ease (cubic in-out); a throw ends the ease.
local function ease_camera(m, k)
  local cam = m.cam
  if not cam then return end
  if k > 1 then k = 1 elseif k < 0 then k = 0 end
  local e = k < 0.5 and 4 * k * k * k or 1 - (2 - 2 * k) ^ 3 / 2
  local ok = pcall(cam.look_at, cam.x0 + (cam.x1 - cam.x0) * e, cam.y0 + (cam.y1 - cam.y0) * e)
  if not ok then m.cam = nil end
end

-- W15l S19K-1 (security audit 2026-12-23): a host's start_battle in another
-- game switches a ready client from its map with no limit (command_exec
-- travel_for_start), each switch costing Lua heap in the low 2 GB. So at
-- most CAP_MOVES moves from the map begin in any CAP_WINDOW_S (the clock of
-- each request); one more is refused before anything starts: no clouds, no
-- input lock, go() never called; the switch's pending record gets failed,
-- so its poller (fuse_journey.poll -> fuse_proof.map_shown) reads the why
-- and clears it (travel_for_start drops the start: start_refused "journey";
-- a click's trip ends on the same map). The way back of a failed move is
-- never refused nor counted; a refused move is not counted. An honest
-- traverse (KR1 -> KRF -> KRO -> KR1) is 3 moves, a host start after it 4.
-- Only a joiner is capped (lockstep.enabled and not lockstep.is_host, read
-- at the request): only a host can force moves on a peer; the host's and a
-- solo session's moves are never counted.
-- Log: [WORLDMOVE] <from>-><to> refused: ... at error, the first refusal
-- after a move began; the rest at debug.
M.CAP_MOVES = 6
M.CAP_WINDOW_S = 60
M.cap_times = {}     -- request clocks of the moves begun in the window, oldest first
M.cap_refused = 0    -- moves refused by the cap in this process
M._cap_told = false  -- the error line given since the last move began

-- True when this side is a session's joiner (lockstep read at call time).
local function joiner()
  local ls = package.loaded["mod.net.lockstep"]
  return type(ls) == "table" and ls.enabled == true and ls.is_host == false
end

-- nil (the move counted) when a move from the map may begin at clock t,
-- else the why.
local function cap_check(t)
  if not joiner() then return nil end
  local times = M.cap_times
  while times[1] and t - times[1] >= M.CAP_WINDOW_S do table.remove(times, 1) end
  if #times >= M.CAP_MOVES then
    return string.format("%d moves in %d s (cap %d), next in %.0f s", #times, M.CAP_WINDOW_S,
      M.CAP_MOVES, M.CAP_WINDOW_S - (t - times[1]))
  end
  times[#times + 1] = t
  M._cap_told = false
  return nil
end

-- The refused move: p.failed for map_shown; go is kept (true) so
-- fuse_proof.request leaves it to us, and it is never called.
local function cap_refuse(p, why)
  M.cap_refused = M.cap_refused + 1
  p.failed = "world move refused: " .. why
  local fmt = "[WORLDMOVE] %s->%s refused: %s; staying on %s (refused=%d)"
  local logf = M._cap_told and log.debug or log.error
  M._cap_told = true
  logf(fmt, name_of(p.from), name_of(p.game), why, name_of(p.from), M.cap_refused)
  return { p = p, go = true, refused = true }
end

-- Starts the probe for a switch that fuse_proof.request just started (p is
-- its pending record, t_req the request's first clock read). Only a switch
-- from the map is a world map move; else nil. With the clouds available and
-- a go (fuse_proof's), the clouds roll in now and m.go is kept: fuse_proof
-- then leaves go() to M.map_frame, which calls it on the first covered
-- frame. Without m.go the caller calls go() at once (route loading, or the
-- way back of a failed move, already under the clouds).
function M.begin(p, dir, t_req, go, walk)
  local back = M.back_of
  local ai = type(dir) == "table" and dir.active_item or nil
  if not back and not (type(ai) == "table" and ai.item_name == "map") then return nil end
  if not back then   -- W15l S19K-1: the burst cap
    local why = cap_check(t_req or now())
    if why then return cap_refuse(p, why) end
    clear_card("a new move")   -- W31A-02: a way back keeps it
  end
  if M.move then finish(M.move, "replaced") end
  cache_ms()   -- W11: this move's maxima start at 0
  local kb, mb = memory()
  local m = { p = p, dir = dir, t_req = t_req or now(), from = p.from, to = p.game,
    phase = "in", piece = nil, piece_ms = -1, frames = 0, net = 0, worst_ms = 0,
    worst_at = "none", loading_screen = 0, kb_map = kb, kb_peak = kb, mb_map = mb,
    mb_peak = mb, phases = {}, steps = {}, step_of = {}, seamless_frames = 0, seamless_miss = 0,
    parts = {} }
  m.prev = { kb = kb, mb = mb }
  m.prev.r, m.prev.u, m.prev.e = cache_counts()
  for _, ph in ipairs(M.PHASES) do m.phases[ph] = new_phase() end
  if back then
    m.clouds, m.back, m.failed_from = back.clouds, true, back.failed
    if back.route == "seamless" then
      m.seamless, m.view = true, back.view
      m.seamless_fail = back.notice_back   -- W21C-08: up until this way back finishes
    end
  elseif type(go) == "function" and M.seamless_ok() then
    -- The v 4 world: no clouds; go() once the tiles in view are read.
    m.seamless, m.go, m.t_in, m.walk = true, go, now(), walk
  elseif type(go) == "function" then
    m.clouds = clouds_module()
    if m.clouds then
      if cloud(m, "begin_in", { from = name_of(m.from), to = name_of(m.to) }) == true then
        m.go, m.t_in, m.cam = go, now(), camera_plan(m)
        m.walk = walk   -- S3b: the tree walk still to run under the clouds, or nil
      else
        m.clouds = nil   -- refused (a move of theirs still runs): today's route
      end
    end
  end
  m.route = m.clouds and "cover" or "loading"
  if m.seamless then m.route = "seamless" end
  if not back and covered_route(m) then m.force = force_armed() end   -- W21C-08 (A-3)
  M.move = m
  net_move("move_begin", name_of(m.from), name_of(m.to))
  if not back then lock_input(m, ai) end
  attach(true)
  note_piece(m, "request", (now() - m.t_req) * 1000)
  return m
end

-- fuse_proof: the go() of a route-loading move threw (the request is
-- refused, nothing changed): the probe ends without a line.
function M.drop(m)
  if M.move ~= m then return end
  M.move = nil
  net_move("move_end")
  unlock_item(m.locked, m)
  attach(false)
end

--------------------------------------------------------------------------------
-- The cover item
--------------------------------------------------------------------------------

-- The half-loaded new map in place of a map whose init threw.
local DEAD = { init = function() end, update = function() end, draw = function() end }

local function go_map(dir)
  return function()
    dir.next_item_args = {}
    dir.next_item_name = "map"
  end
end

-- W31A-02: image_db's or sound_db's queue still loading. A map queued by the
-- move puts its atlases and sounds there (all/director.lua 2021 :432-444);
-- the director lands them in queued_item_ready (:617-619), held on the old
-- map's unload frame (gc_frame). Unloaded before they land, the map frees
-- nothing (image_db :286-293, "does not exist") and they stay queued ahead of
-- the way back's: the old game's same-named atlases then count as "already
-- loaded" (image_db :358-367) with the failed game's frames, and the way
-- back's map init finds no frame (TASK-659 run 192309: kui.lua:646 nil ss).
local function landing_pending()
  local I, S = loaded("klove.image_db"), loaded("sound_db")
  local function n(t) return type(t) == "table" and #t or 0 end
  if I and n(I.load_queue) + n(I.threads) + n(I.image_name_queue) > 0 then return true end
  return S ~= nil and (S.load_queue_current ~= nil or n(S.load_queue) > 0)
end

-- W31A-02: a map whose init never ran (or threw before it) has no window,
-- and screen_map:destroy indexes it (all-desktop/screen_map.lua 2021 :802,
-- the 2026 game's :706): its destroy is cut short in a pcall so the
-- director's unload still ends (its collect); atlases and sounds go as today.
local function unload_failed(dir, item)
  local unload = dir._mp_fuse_original_unload or dir.unload_item
  local destroy = item.destroy
  local bare = type(destroy) == "function" and type(item.window) ~= "table"
  local had = rawget(item, "destroy")
  if bare then
    rawset(item, "destroy", function(self, ...)
      local ok, err = pcall(destroy, self, ...)
      if not ok then
        log.info("[WORLDMOVE] the failed map never had a window: destroy cut short (%s)",
          first_line(err))
      end
    end)
  end
  local ok, err = pcall(unload, dir, item)
  if bare then rawset(item, "destroy", had) end
  if not ok then log.error("unload of the failed map: %s", first_line(err)) end
end

-- After a failure: once the old map is unloaded and the half-loaded new
-- map's queued load landed, unload that map and switch back to m.from under
-- the same cover.
local function go_back(m, c)
  if m.back_requested or c.transition_state ~= "closed" then return end
  local dir = m.dir
  if dir.queue_unload_item ~= nil then return end
  local item = m.broken or dir.queued_item
  if item and item ~= DEAD and item ~= m.broken and landing_pending() then
    m.t_land = m.t_land or now()
    local waited = now() - m.t_land
    if waited <= M.BACK_LAND_MAX_S then return end
    log.error("[WORLDMOVE] %s->%s the failed map's load still running after %.1f s;"
      .. " unloading it anyway", name_of(m.from), name_of(m.to), waited)
  end
  m.back_requested = true
  if item and item ~= DEAD then unload_failed(dir, item) end
  dir.queued_item, dir.queued_item_init = nil, nil
  local proof = require("mod.coop.fuse_proof")
  if proof.pending == m.p then proof.pending = nil end
  -- W21C-08: the seamless error notice goes over to the way back (begin)
  m.notice_back, m.seamless_fail = m.seamless_fail, nil
  finish(m, "failed")
  M.back_of = m
  local ok, res, why = pcall(proof.request, m.from, go_map(dir))
  M.back_of = nil
  local notice = m.notice_back
  m.notice_back = nil
  if notice ~= nil and not (M.move and M.move.seamless_fail == notice) then
    seamless_notice("clear_seamless_fail", notice)   -- no way back took it
  end
  if ok and res then return end
  -- The way back refused too: the map of whatever game is set now, with the
  -- game's loading screen (no move runs, so fuse_proof queues it plainly).
  log.error("[WORLDMOVE] back to %s refused: %s; loading the map of %s", name_of(m.from),
    tostring(ok and why or first_line(res)), name_of(rawget(_G, "KR_GAME")))
  go_map(dir)()
end

-- The clouds are updated by M.map_frame (every frame), not here.
local function cover_update(m, c)
  local st = c.transition_state
  if st == "closing" and m.q_frame then
    if m.frames > m.q_frame then c.transition_state = "closed" end
  elseif st == "closing" then
    -- Only when the clouds were not covered at the queue (map_frame queues
    -- on the first covered frame; a way back starts covered).
    local waited = now() - m.t_close
    if cloud_yes(m, "covered") or waited > M.COVER_MAX_S then
      if waited > M.COVER_MAX_S then give_way(m, "cover", waited) end
      c.transition_state = "closed"
      cloud(m, "hold")
      m.phase = "load"
      note_piece(m, "covered", 0)
    end
  elseif st == "closed" then
    local p = m.p
    force_commit(m)
    if p.failed and not m.failed then fail(m, p.committed and "commit" or "prepare", p.failed) end
    if m.failed and m.failed.piece ~= "prepare" then return go_back(m, c) end
    if c.hold_enabled and (p.committed or m.failed) then c.hold_enabled = false end
  elseif st == "opening" and m.route == "seamless" then
    -- No clouds to part: open once world_map is on the new map (its world
    -- view drawn at the same camera), OUT_MAX_S at most.
    if on_map() or now() - m.t_out > M.OUT_MAX_S then c.transition_state = "open" end
  elseif st == "opening" then
    local waited = now() - m.t_out
    if M.clouds_broken or cloud_yes(m, "done") then
      c.transition_state = "open"
    elseif waited > M.OUT_MAX_S then
      give_way(m, "part", waited)
      c.transition_state = "open"
    end
  end
end

-- The director calls this each frame once the new map was drawn (2021 :683).
-- After a failure (this move's prepare, or the move this one goes back for)
-- the clouds part only with back = true (TASK-658); a refused begin_out is
-- asked again next frame, up to OUT_MAX_S.
local function cover_open(m, c)
  if c.transition_state ~= "closed" then return end
  local f = m.failed or m.failed_from
  if m.failed and m.failed.piece ~= "prepare" then return end
  if f and now() < f.t + M.FAIL_HOLD_S then return end
  if not M.clouds_broken then
    local r, broken = cloud(m, "begin_out", f and BACK or nil)
    if r ~= true and not broken then
      m.t_ask = m.t_ask or now()
      local waited = now() - m.t_ask
      if waited <= M.OUT_MAX_S then return end
      give_way(m, "part", waited)
    end
  end
  c.transition_state = "opening"
  m.t_out = now()
  m.phase = "out"
  note_piece(m, "open", 0)
end

local function new_cover(m)
  local c = { is_transition = true, keep_loaded = true, hold_enabled = true,
    required_textures = {} }
  function c.update_required_textures(self) self.required_textures = {} end
  function c.init(self, w, h) self.w, self.h = w, h end
  function c.close(self)
    m.t_close = now()
    self.transition_state = "closing"
    if M.clouds_broken or cloud_yes(m, "covered") then
      -- TASK-659 split: covered at the queue: "closed" from the next frame,
      -- so the old map's unload (2021 :650) runs apart from the queue's frame
      m.phase = "load"
      m.q_frame = m.frames
    end
  end
  function c.update(self, dt) cover_update(m, self, dt) end
  -- The clouds: main_hook's love.draw, M.draw_clouds; route seamless: the
  -- world itself (seamless_draw).
  function c.draw(self)
    if m.route == "seamless" then seamless_draw(m, self) end
  end
  function c.open(self) cover_open(m, self) end
  function c.destroy() end
  function c.keypressed() return end
  function c.mousepressed() return end
  return c
end

-- The init of the queued map, once, in a pcall (route "cover").
local function wrap_init(m, item)
  if type(item) ~= "table" or type(item.init) ~= "function" then return end
  m.item, m.init_orig = item, rawget(item, "init")
  local orig = item.init
  m.init_wrap = function(self, ...)
    item.init = m.init_orig
    local t0 = now()
    local ok, err = pcall(orig, self, ...)
    if ok and forced(m, "init") then ok, err = false, M.FORCE_WHY end
    local ms = (now() - t0) * 1000
    note_piece(m, "init", ms)
    add_step(m, "init", ms, m.frames + 1)
    if ok then return end
    m.broken = self
    m.dir.queued_item = DEAD
    fail(m, "init", err)
  end
  item.init = m.init_wrap
end

-- fuse_proof's queue wrapper hands the move's "map" queue here. Route
-- "loading": the original call as it is (errors go up as today), timed.
-- Route "cover": the cover stands in for screen_loading for this call.
function M.queue(dir, name, orig, ...)
  local m = M.move
  if not m or m.queued_done then return orig(dir, name, ...) end
  m.queued_done = true
  local before = dir.active_item
  local t0 = now()
  if not covered_route(m) then
    orig(dir, name, ...)
    m.queued = dir.queued_item
    if dir.active_item ~= before then m.loading_screen = 1 end
    m.phase = "load"
    note_piece(m, "queue", (now() - t0) * 1000)
    add_step(m, "queue", (now() - t0) * 1000, m.frames + 1)
    return
  end
  local c = new_cover(m)
  m.cover = c
  local prev = package.loaded["screen_loading"]
  package.loaded["screen_loading"] = c
  local ok, err = pcall(orig, dir, name, ...)
  if ok and forced(m, "queue") then ok, err = false, M.FORCE_WHY end
  package.loaded["screen_loading"] = prev
  m.queued = dir.queued_item
  if dir.active_item ~= before and dir.active_item ~= c then m.loading_screen = 1 end
  note_piece(m, "queue", (now() - t0) * 1000)
  add_step(m, "queue", (now() - t0) * 1000, m.frames + 1)
  if not ok then return fail(m, "queue", err) end
  wrap_init(m, m.queued)
end

--------------------------------------------------------------------------------
-- The probe's frame
--------------------------------------------------------------------------------

-- main_hook, at each love.update start while a move runs (t = love.timer).
function M.frame(t)
  local m = M.move
  if not m then return end
  local ms = (t - (m.last_t or m.t_req)) * 1000
  m.last_t, m.last_ms = t, ms   -- W11: world_cache's IN throttle reads last_ms
  m.frames = m.frames + 1
  local dir = m.dir
  if m.queued and dir.queued_item_init and not m.seen_init then
    m.seen_init = true
    if not covered_route(m) then note_piece(m, "init", -1) end
  end
  -- the frame that just ended drew the new map for the first time
  if m.queued and dir.queued_item_first_draw and not m.seen_draw then
    m.seen_draw = true
    add_step(m, "first_draw", ms, m.frames)
  end
  local s = m.phases[m.phase]
  local label = m.piece or m.phase
  local kb, mb = memory()
  local r, u, e = cache_counts()
  s.n, s.sum = s.n + 1, s.sum + ms
  if ms > s.max then
    s.max, s.worst = ms, label
    s.wf = frame_detail(m, ms, kb, mb, r, u, e)
    m.parts = {}   -- the record keeps this frame's table
  elseif next(m.parts) ~= nil then
    m.parts = {}
  end
  if ms > M.BUDGET_MS then s.over = s.over + 1 end
  if ms > m.worst_ms then m.worst_ms, m.worst_at = ms, label end
  log.debug("[WORLDMOVE] f=%d phase=%s piece=%s frame_ms=%.1f piece_ms=%.1f", m.frames,
    m.phase, label, ms, m.piece_ms)
  m.piece, m.piece_ms = nil, -1
  local pv = m.prev
  pv.kb, pv.mb, pv.r, pv.u, pv.e = kb, mb, r, u, e
  if kb > m.kb_peak then m.kb_peak = kb end
  if mb > m.mb_peak then m.mb_peak = mb end
  if m.queued and dir.active_item == m.queued then
    return finish(m, m.failed and "failed" or "shown", t)
  end
  if t - m.t_req > M.MOVE_MAX_S then return finish(m, "timeout", t) end
end

--------------------------------------------------------------------------------
-- The clouds on the world map (S2)
--------------------------------------------------------------------------------

-- The cloud module, or nil; a module that fails to load is not retried.
local function clouds_mod()
  local c = package.loaded[M.CLOUDS_MODULE]
  if type(c) == "table" then return c end
  if M._no_clouds then return nil end
  local ok, r = pcall(require, M.CLOUDS_MODULE)
  if ok and type(r) == "table" then return r end
  M._no_clouds = true
  return nil
end

-- A cloud call outside a move; the first error of each logged once.
local function guard(c, fn, ...)
  local f = c[fn]
  if type(f) ~= "function" then return end
  local ok, err = pcall(f, ...)
  if not ok and not M._told[fn] then
    M._told[fn] = true
    log.error("clouds %s failed: %s", fn, first_line(err))
  end
end

--------------------------------------------------------------------------------
-- S3: the tree check ahead of the click
--------------------------------------------------------------------------------
-- fuse_proof.request's early tree check (fuse_switch.tree_ok: about 1,500
-- names listed and looked up, 80-160 ms) ran in the click's frame. While
-- the world map is on screen and no move runs, the same walk runs here in
-- pieces (at most TREE_PIECE_ITEMS names and TREE_PIECE_MS a frame): the
-- same roots (fuse_switch.TREES), the same calls (getDirectoryItems,
-- isDirectory, xgame's from_frontiers / from_origins), the same limit
-- (MAX_TREE_FILES, MAX_TREE_ITEMS); it reads no file. Only a pass is kept: every file from
-- the mounted exe, 1 to MAX_TREE_FILES of them. M.tree_pass(game) gives it
-- to the click when it is at most TREE_MAX_AGE_S old (from the walk's
-- start) and was walked on this same map visit (KR_GAME and the map's
-- window unchanged). Anything else (no pass yet, a refusal, a stale one) and
-- the click walks as today (S3b: under the clouds, M.tree_later). The kept
-- pass is dropped when the world map is
-- not on screen, a switch is pending or a move runs; a pass older than
-- TREE_REWALK_S is walked again. fuse_switch.prepare still walks the whole
-- tree itself before anything changes (S397-1, unchanged): a pass kept
-- here only lets the clouds start; it never lets a switch through.
M.TREE_GAMES = { "kr2", "kr3" }
M.TREE_PIECE_ITEMS = 48
M.TREE_PIECE_MS = 4
M.TREE_REWALK_S = 30
M.TREE_MAX_AGE_S = 60
M.tree = nil   -- {game = KR_GAME, win = screen_map.window, pass = {}, last = {}, walk}

local function tree_key()
  local sm = rawget(_G, "screen_map")
  return rawget(_G, "KR_GAME"), type(sm) == "table" and sm.window or nil
end

-- xgame's check that a name comes from game's mounted exe (as fuse_switch's
-- exe_check), or nil.
local function tree_from_exe(game)
  local ok, xgame = pcall(require, "mod.content.xgame")
  if not (ok and type(xgame) == "table") then return nil end
  if game == "kr3" then
    local res = type(xgame.mount_origins) == "function" and xgame.mount_origins() or nil
    if type(res) == "table" and res.rc == 1 and type(xgame.from_origins) == "function" then
      return xgame.from_origins
    end
    return nil
  end
  if xgame.result and xgame.result.rc == 1 and type(xgame.from_frontiers) == "function" then
    return xgame.from_frontiers
  end
  return nil
end

local function tree_walk(game)
  local ok, switch = pcall(require, "mod.coop.fuse_switch")
  local trees = ok and type(switch) == "table" and type(switch.TREES) == "table"
    and switch.TREES[game]
  if type(trees) ~= "table" or type(switch.MAX_TREE_FILES) ~= "number"
      or type(switch.MAX_TREE_ITEMS) ~= "number" then
    return nil
  end
  local from_exe = tree_from_exe(game)
  if not from_exe then return nil end
  local stack = {}
  for i, t in ipairs(trees) do stack[i] = t end
  return { game = game, stack = stack, items = nil, i = 0, files = 0, seen = 0, t0 = now(),
    from_exe = from_exe, max = switch.MAX_TREE_FILES, max_items = switch.MAX_TREE_ITEMS }
end

-- One piece of the walk w; true once it ended (w.ok: a pass). Every listed
-- name (file or folder) counts in w.seen; past MAX_TREE_ITEMS the walk ends
-- with no pass (S659S3-1: planted empty folders or chained junctions).
local function tree_piece(w, fs)
  local t0, n = now(), 0
  while n < M.TREE_PIECE_ITEMS and (now() - t0) * 1000 < M.TREE_PIECE_MS do
    n = n + 1
    if not w.items or w.i >= #w.items then
      if #w.stack == 0 then
        w.ok = w.files > 0
        return true
      end
      w.dir = table.remove(w.stack)
      w.items, w.i = fs.getDirectoryItems(w.dir), 0
    else
      w.i = w.i + 1
      w.seen = w.seen + 1
      if w.seen > w.max_items then return true end
      local name = w.dir .. "/" .. w.items[w.i]
      if fs.isDirectory(name) then
        w.stack[#w.stack + 1] = name
      else
        w.files = w.files + 1
        if not w.from_exe(name) or w.files > w.max then return true end
      end
    end
  end
  return false
end

local function tree_frame()
  local game, win = tree_key()
  local proof = package.loaded["mod.coop.fuse_proof"]
  local l = rawget(_G, "love")
  local fs = type(l) == "table" and l.filesystem or nil
  if M.move or not win or not on_map() or (type(proof) == "table" and proof.pending)
      or not (type(fs) == "table" and type(fs.getDirectoryItems) == "function"
        and type(fs.isDirectory) == "function") then
    M.tree = nil
    return
  end
  local st = M.tree
  if not (st and st.game == game and st.win == win) then
    st = { game = game, win = win, pass = {}, last = {} }
    M.tree = st
  end
  local t = now()
  if not st.walk then
    local fuse = package.loaded["mod.coop.fuse"]
    for _, g in ipairs(M.TREE_GAMES) do
      if g ~= game and type(fuse) == "table" and fuse.campaign_joined(g)
          and (not st.last[g] or t - st.last[g] > M.TREE_REWALK_S) then
        st.last[g] = t
        st.walk = tree_walk(g)
        if st.walk then break end
      end
    end
    if not st.walk then return end
  end
  local w = st.walk
  if not tree_piece(w, fs) then return end
  st.walk = nil
  st.pass[w.game] = w.ok and { t = w.t0, files = w.files } or nil
  log.debug("[WORLDMOVE] tree walk %s: %s, %d files, %.0f ms", w.game,
    w.ok and "pass" or "no pass", w.files, (now() - w.t0) * 1000)
end

-- fuse_proof.request: the pass for game walked ahead on this map visit, or
-- nil (the click then walks as today).
function M.tree_pass(game)
  local st = M.tree
  local g, win = tree_key()
  if not (st and st.game == g and st.win == win and win and not M.move) then return nil end
  local v = st.pass[game]
  if not v then return nil end
  local age = now() - v.t
  if age > M.TREE_MAX_AGE_S then return nil end
  log.info("tree check %s: walked ahead on the map, %d files, all from the mounted exe,"
    .. " age_s=%.1f", game, v.files, age)
  return { files = v.files, ahead = true }
end

-- S3b: a click with no pass yet (the walk ahead not finished) and the
-- clouds available: fuse_proof.request takes this walk instead of tree_ok.
-- It is the same walk (tree_walk, tree_piece), but counting every file not
-- from the exe, so a refusal reads exactly as tree_ok's; begin hands it to
-- the move, whose IN runs one piece a frame (move_walk) and calls go()
-- only once it passed and the clouds cover. Nothing is cached from it. Nil
-- when the clouds or the filesystem calls are missing or the tree cannot be
-- walked (no list, game not mounted): the click then walks as today.
function M.tree_later(game)
  if M.back_of or not clouds_module() then return nil end
  local l = rawget(_G, "love")
  local fs = type(l) == "table" and l.filesystem or nil
  if not (type(fs) == "table" and type(fs.getDirectoryItems) == "function"
      and type(fs.isDirectory) == "function") then
    return nil
  end
  local w = tree_walk(game)
  if not w then return nil end
  local from_exe = w.from_exe
  w.foreign, w.fs = 0, fs
  w.from_exe = function(name)
    if not from_exe(name) then w.foreign = w.foreign + 1 end
    return true
  end
  return w
end

-- go() threw (nothing changed): the clouds show the error and part over the
-- same map; the switch is no longer pending.
local function go_failed(m, err, piece)
  fail(m, piece or "go", err)
  local proof = package.loaded["mod.coop.fuse_proof"]
  if type(proof) == "table" and proof.pending == m.p then proof.pending = nil end
  m.lone_out, m.phase = true, "out"
end

local function lone_out(m)
  if m.route == "seamless" then   -- W21C-08: no clouds; the notice held FAIL_HOLD_S
    if now() - m.failed.t >= M.FAIL_HOLD_S then finish(m, "failed") end
    return
  end
  if not m.out_asked then
    local r, broken = cloud(m, "begin_out", BACK)
    if r == true or broken then m.out_asked = true end
  elseif M.clouds_broken or cloud_yes(m, "done") then
    return finish(m, "failed")
  end
  local waited = now() - m.failed.t
  if waited > M.FAIL_HOLD_S + M.OUT_MAX_S then
    give_way(m, "part", waited)
    finish(m, "failed")
  end
end

-- The IN of a covered move: the camera eases; on the first covered frame
-- hold() (the loading mark), the camera on the target and go(): the director
-- queues the map this same frame, behind full cover. Not covered within
-- COVER_MAX_S: go() now on today's route, the clouds off.
-- S3b: one piece of the move's tree walk (TREE_PIECE_ITEMS / TREE_PIECE_MS).
-- True while it runs or once it passed (m.walk nil); false once refused:
-- tree_ok's reason, the clouds fail and part with back = true (go_failed).
-- A walk not done COVER_MAX_S after begin_in walks its rest in that frame
-- (one long frame, logged; MAX_TREE_ITEMS bounds it), then goes on as any
-- walk: never refused for being slow.
local function tree_rest(w)
  repeat until tree_piece(w, w.fs)
  return true
end

local function move_walk(m)
  local w = m.walk
  local t0 = now()
  local ok, done
  if t0 - m.t_in > M.COVER_MAX_S then
    local seen = w.seen
    ok, done = pcall(tree_rest, w)
    local ms = (now() - t0) * 1000
    note_piece(m, "tree_rest", ms)
    add_step(m, "tree_rest", ms, m.frames + 1)
    log.info("tree check %s: not finished in %.1f s under the clouds, rest walked in one"
      .. " frame, %d items, ms=%.0f", w.game, M.COVER_MAX_S, w.seen - seen, ms)
  else
    ok, done = pcall(tree_piece, w, w.fs)
    note_piece(m, "tree", (now() - t0) * 1000)
    add_step(m, "walk", (now() - t0) * 1000, m.frames + 1)
  end
  if ok and not done then return true end
  m.walk = nil
  local why = nil
  if not ok then
    why = "tree check failed: " .. first_line(done)
  elseif w.seen > w.max_items then
    why = "more than " .. w.max_items .. " files and folders"
  elseif w.files > w.max then
    why = "more than " .. w.max .. " files"
  elseif w.foreign > 0 or w.files == 0 then
    why = string.format("tree check %s: %d of %d files not from the mounted exe", w.game,
      w.foreign, w.files)
  end
  if not why then
    log.info("tree check %s: walked under the clouds, %d files, all from the mounted exe,"
      .. " ms=%.0f", w.game, w.files, (now() - w.t0) * 1000)
    return true
  end
  log.error("tree check %s refused: %s", w.game, why)
  m.go = nil
  go_failed(m, why, "tree")
  return false
end

local function move_in(m)
  local waited = now() - m.t_in
  if m.walk and not move_walk(m) then return end
  local covered
  if m.route == "seamless" then
    covered = seamless_ready(m)
  else
    covered = cloud_yes(m, "covered")
  end
  if covered then
    if not m.held then   -- once: the loading mark, the camera on the target
      m.held = true
      cloud(m, "hold")
      ease_camera(m, 1)
      glide_call("settle_glide")   -- W23G-01: the go's camera is the framed one
      m.phase = "load"
      note_piece(m, "covered", 0)
    end
    if m.walk then return end   -- S3b: go() only once the walk passed
    if m.route == "seamless" then   -- the camera of the go, the dark at rest
      m.view, m.tint = screen_view(), tint_rects(m)
    end
    local go = m.go
    m.go = nil
    -- W21C-08 forced prepare: fuse_proof's prepare skipped (applied) and
    -- refused (failed), so the old game's map is queued as on a real refusal
    if forced(m, "prepare") then m.p.applied, m.p.failed = true, "prepare: " .. M.FORCE_WHY end
    local ok, err = pcall(go)
    if not ok then go_failed(m, err) end
  elseif waited > M.COVER_MAX_S then
    local go = m.go
    m.go = nil
    give_way(m, "cover", waited)
    m.clouds, m.route = nil, "loading"
    local ok, err = pcall(go)
    if ok then return end
    log.error("[WORLDMOVE] %s->%s could not open the map: %s", name_of(m.from), name_of(m.to),
      first_line(err))
    local proof = package.loaded["mod.coop.fuse_proof"]
    if type(proof) == "table" and proof.pending == m.p then proof.pending = nil end
    finish(m, "failed")
  else
    ease_camera(m, waited / M.CAMERA_S)
  end
end

-- main_hook, every frame with --mp-world-map: a piece of the tree walk (S3),
-- prepare() on the world map while no move runs, update(dt) always, then
-- the running move's IN.
function M.map_frame(dt)
  if not M.on() then return end
  local t_ok, t_err = pcall(tree_frame)
  if not t_ok then
    M.tree = nil
    if not M._told.tree then
      M._told.tree = true
      log.error("tree walk failed: %s", first_line(t_err))
    end
  end
  local c_ok, c_err = pcall(card_frame)   -- W31A-02
  if not c_ok then
    M.card = nil
    log.error("[WORLDMOVE] fail card: %s", first_line(c_err))
  end
  local m = M.move
  local c = clouds_mod()
  if c then
    local mh = package.loaded["mod.main_hook"]
    if type(mh) == "table" and mh.world_clouds ~= M.draw_clouds then
      mh.world_clouds = M.draw_clouds
    end
    -- The v 4 world needs no clouds: none prepared (no snapshot canvas).
    if not m and not M.clouds_broken and on_map() and not unified() then guard(c, "prepare") end
    guard(c, "update", dt)
  end
  if not m or not (c or m.route == "seamless") then return end
  if m.go then return move_in(m) end
  if m.lone_out then return lone_out(m) end
end

-- main_hook's love.draw, after the game's draw and outside any pcall: the
-- clouds push, pcall their drawing and pop themselves (TASK-658); they draw
-- nothing while idle. Off for good once they failed to cover or part.
function M.draw_clouds()
  if M.clouds_broken then return end
  local c = package.loaded[M.CLOUDS_MODULE]
  if type(c) == "table" and type(c.draw) == "function" then c.draw() end
end

return M
