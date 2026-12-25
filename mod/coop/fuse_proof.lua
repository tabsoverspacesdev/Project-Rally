-- Fuse first proof (TASK-397, docs/research/fuse-feasibility.md section 6):
-- drives mod/coop/fuse_switch.lua through the director. Called through
-- mod/coop/fuse_journey.lua (TASK-387): the autotest's --mp-fuse-proof
-- (solo; mod/autotest/runner.lua M.step_fuse_map / M.step_fuse_back) and,
-- from TASK-387b, the map edge in a One Kingdom.
--
-- While switched, each level load (queue_load_item_named("game")) runs the
-- tree check again (S397-2); a failure loads KR1's map instead, switching
-- back.
-- M.request(game, go): checks the target tree (switch.tree_ok), arms the director wraps and
-- calls go(), which makes the director load the map (next_item_name, or
-- game_gui:go_to_map from a level). switch.prepare runs inside the wrapped
-- director:queue_load_item_named("map") (all/director.lua:624-625), before
-- the new map is required and its atlases queued; map has show_loading, so
-- the old screen becomes queue_unload_item (:423). switch.commit runs in the
-- wrapped director:unload_item right after that old screen unloaded
-- (:650-651), before the queued atlases and sounds load (:656).
-- M.map_shown() is true once the new map is the active item; it logs
--   [FUSE] switch <from>-><to> ms=<n>
local log = require("mod.logger").get("FUSE")
local switch = require("mod.coop.fuse_switch")

local M = {}

M.pending = nil   -- {game, from, t0, applied, failed}
M.last = nil      -- the last finished switch: {from, to, ms}
M.driver = nil    -- TASK-659: mod/coop/world_move.lua once a world map move asked

local function now()
  local l = rawget(_G, "love")
  if type(l) == "table" and l.timer and l.timer.getTime then return l.timer.getTime() end
  return os.clock()
end

local function first_line(s)
  return (tostring(s):match("^[^\n]*"))
end

-- S397-2: a level load while switched checks the tree again; a failure
-- turns the load into KR1's map (a switch back). Returns the item name the
-- director loads instead, or nil.
local function check_level_load()
  local game = rawget(_G, "KR_GAME")
  if game == "kr1" or M.pending then return nil end
  if switch.tree_ok(game) then return nil end
  log.error("level load in %s refused (tree check); back to KR1's map", tostring(game))
  M.pending = { game = "kr1", from = game, t0 = now(), refused_level = true }
  return "map"
end

-- TASK-387 (S4): the slots screen while switched. It has no loading screen
-- (director_data slots show_loading = false), so the director inits it
-- (director.lua:669) before the old screen's unload_item (:692), where the
-- commit would run: switch back to kr1 in one step here, before the director
-- requires screen_slots, so its three cards read KR1's slot files and not
-- the rally save. S387a-3: a pending switch to kr1 is finished here too (its
-- commit would wait for an unload that comes after the slots screen's init)
-- and dropped: the slots screen replaces the map it waited for. A pending
-- switch to another game is left alone; a failed one is dropped first.
local function back_for_slots()
  local game = rawget(_G, "KR_GAME")
  local p = M.pending
  if p and p.failed then   -- a failed switch nobody polled yet (logged already)
    M.pending, p = nil, nil
  end
  if p and p.game ~= "kr1" then return end
  if not p and (game == nil or game == "kr1") then return end
  local ok, res, why = true, true, nil
  if p and p.applied then
    if not p.committed then
      p.committed = true
      ok, res, why = pcall(switch.commit)
    end
  else
    ok, res, why = pcall(switch.switch, "kr1")
  end
  M.pending = nil
  game = p and p.from or game
  if ok and res then
    log.info("switch %s->kr1 before the slots screen", tostring(game))
  else
    log.error("switch %s->kr1 before the slots screen failed: %s", tostring(game),
      ok and tostring(why) or first_line(res))
  end
end

-- Returns the item name to load instead of name, or nil.
local function on_queue_load(name)
  if name == "slots" then
    back_for_slots()
    return nil
  end
  local instead = nil
  if name == "game" then
    instead = check_level_load()
    name = instead or name
  end
  local p = M.pending
  if not p or p.applied or name ~= "map" then return instead end
  p.applied = true
  local t0 = now()
  local ok, res, why = pcall(switch.prepare, p.game)
  local wm = M.driver
  if wm and wm.move then wm.step("prepare", now() - t0) end
  if ok and res then
    log.info("switch %s->%s prepared: paths set, %d screens dropped", tostring(res.from),
      res.to, res.screens)
  else
    p.failed = ok and why or first_line(res)
    log.error("switch %s->%s refused: %s", tostring(p.from), p.game, p.failed)
  end
  return instead
end

local function on_unload()
  local p = M.pending
  if not (p and p.applied and not p.failed and not p.committed) then return end
  p.committed = true
  local ok, res, why = pcall(switch.commit)
  if not (ok and res) then
    p.failed = "commit: " .. (ok and tostring(why) or first_line(res))
    log.error("switch to %s: %s", p.game, p.failed)
    return
  end
  log.info("switch to %s committed: %d data modules refilled, sounds %s", p.game, res.modules,
    res.sounds == true and "re-read" or ("not re-read: " .. tostring(res.sounds)))
  -- A refused level load's switch back: nobody waits on map_shown for it.
  if p.refused_level then M.pending = nil end
end

-- TASK-659: mod/coop/world_move.lua when this session moves on the One
-- Kingdom world map (--mp-world-map in a One Kingdom), else nil; without the
-- flag it is never loaded.
local function world_move()
  local wmap = package.loaded["mod.coop.world_map"]
  if not (type(wmap) == "table" and type(wmap.enabled) == "function"
      and wmap.enabled() == true) then
    return nil
  end
  local ok, wm = pcall(require, "mod.coop.world_move")
  if ok and type(wm) == "table" and wm.on() then return wm end
  return nil
end

-- TASK-659 steps: fn(...) with the global collectgarbage timed: each full
-- collect (no option or "collect") is a step called name of the running
-- move; every call is the real one. An error in fn is raised again.
-- TASK-659 split: with held (a covered move, world_move.gc_split()) a full
-- collect is not run but owed: world_move.held_collect(name), and
-- world_move.gc_frame steps the collection over the next frames.
local function with_timed_collect(wm, name, fn, held, ...)
  local cg = rawget(_G, "collectgarbage")
  rawset(_G, "collectgarbage", function(opt, ...)
    if opt ~= nil and opt ~= "collect" then return cg(opt, ...) end
    if held then
      pcall(wm.held_collect, name)
      return 0
    end
    local t0 = now()
    local r = cg(opt, ...)
    wm.step(name, now() - t0)
    return r
  end)
  local res = { pcall(fn, ...) }
  rawset(_G, "collectgarbage", cg)
  if not res[1] then error(res[2], 0) end
  return unpack(res, 2, table.maxn(res))
end

-- TASK-659 split: true when the running move's full collects are owed to
-- world_move's stepped collection (route cover); a throw reads as false.
local function gc_split(wm)
  if type(wm.gc_split) ~= "function" then return false end
  local ok, on = pcall(wm.gc_split)
  return ok and on == true
end

-- TASK-659 split: a world_move question in the director's frame; a throw
-- reads as false (the director goes on as today).
local function gc_ask(wm, fn)
  local ok, r = pcall(wm[fn])
  return ok and r == true
end

-- Wraps the two director calls once (originals kept on the director).
-- TASK-659: while a world map move runs (M.driver.move), its map queue goes
-- through world_move.queue and the unload is timed for its probe.
-- Split: on route cover the full collects in the unload and in the
-- director's queued_item_ready are owed; while world_move.gc_frame says
-- hold (the old map's collect is owed), no new atlas lands; a ready answer
-- of true waits until the owed collection is done (gc_owed).
function M.install(dir)
  if type(dir) ~= "table" then return false end
  if dir._mp_fuse_original_queue_load then return true end
  local orig_queue, orig_unload = dir.queue_load_item_named, dir.unload_item
  if type(orig_queue) ~= "function" or type(orig_unload) ~= "function" then return false end
  dir._mp_fuse_original_queue_load = orig_queue
  dir._mp_fuse_original_unload = orig_unload
  dir.queue_load_item_named = function(self, name, ...)
    local ok, instead = pcall(on_queue_load, name)
    if not ok then log.error("switch step failed: %s", first_line(instead)) end
    if ok and instead then name = instead end
    local wm = M.driver
    if wm and wm.move and name == "map" then
      return wm.queue(self, name, dir._mp_fuse_original_queue_load, ...)
    end
    return dir._mp_fuse_original_queue_load(self, name, ...)
  end
  dir.unload_item = function(self, ...)
    local wm = M.driver
    local t0 = wm and wm.move and now()
    local r
    if t0 then
      r = with_timed_collect(wm, "collect", dir._mp_fuse_original_unload, gc_split(wm), self,
        ...)
      wm.step("unload", now() - t0)
    else
      r = dir._mp_fuse_original_unload(self, ...)
    end
    local ok, err = pcall(on_unload)
    if not ok then log.error("sound step failed: %s", first_line(err)) end
    if t0 then wm.note("unload", now() - t0) end
    return r
  end
  -- TASK-659 steps: the director's wait for the queued atlases and sounds
  -- (all/director.lua 2021 :617-619, the uploads land in it) timed per move.
  local orig_ready = dir.queued_item_ready
  if type(orig_ready) == "function" then
    dir._mp_fuse_original_ready = orig_ready
    dir.queued_item_ready = function(self, ...)
      local wm = M.driver
      if not (wm and wm.move) then return dir._mp_fuse_original_ready(self, ...) end
      local held = gc_split(wm)
      if held and gc_ask(wm, "gc_frame") then return false end
      local t0 = now()
      local r = with_timed_collect(wm, "land_collect", dir._mp_fuse_original_ready, held, self,
        ...)
      wm.step("land", now() - t0)
      if r and held and gc_ask(wm, "gc_owed") then return false end
      return r
    end
  end
  return true
end

-- Starts a switch to game; go() makes the director load the map.
-- Returns true or nil, reason (nothing changed).
function M.request(game, go)
  if M.pending then return nil, "a switch is already running" end
  local wm = world_move()
  local t_req = wm and now()
  local from = rawget(_G, "KR_GAME")
  local walk = nil   -- S3b: world_move.tree_later's walk, run under the clouds
  if switch.MOUNTS[game] == nil then return nil, "unknown game " .. tostring(game) end
  if game ~= "kr1" then   -- early refusal; switch.prepare checks again
    -- TASK-659 S3: on the world map the walk ran ahead in pieces
    -- (world_move.tree_pass, a pass only); else it runs here, as before.
    local tc, why = nil, nil
    if wm then
      local ok, res = pcall(wm.tree_pass, game)
      if ok then tc = res end
      -- S3b: no pass yet: the walk goes on under the clouds (go() waits)
      if not tc then
        ok, res = pcall(wm.tree_later, game)
        if ok and res then walk, tc = res, true end
      end
    end
    if not tc then tc, why = switch.tree_ok(game) end
    if not tc then return nil, why end
  end
  local dir = switch.director()
  if not M.install(dir) then return nil, "no director to wrap" end
  -- W15e: a joiner the host's start_battle switches comes here without
  -- fuse_journey.request, so KR1's achievements get gated here (idempotent).
  if game ~= "kr1" then
    local gok, gres = pcall(function()
      return require("mod.coop.fuse_journey").gate_achievements()
    end)
    if not (gok and gres) then
      log.error("achievement gate not installed for %s: %s", game,
        gok and "no achievements module" or first_line(gres))
    end
  end
  M.pending = { game = game, from = from, t0 = now() }
  -- TASK-659 S2: a covered move keeps go() and calls it once the clouds
  -- cover (world_move.map_frame); otherwise go() runs now, as before.
  local m = nil
  if wm then
    M.driver = wm
    local b_ok, res = pcall(wm.begin, M.pending, dir, t_req, go, walk)
    if b_ok then m = res else log.error("world move probe: %s", first_line(res)) end
  end
  if type(m) == "table" and m.go then return true end
  if walk then   -- S3b: the clouds did not start: the walk now, as before
    local tc, why = switch.tree_ok(game)
    if not tc then
      M.pending = nil
      if m then pcall(wm.drop, m) end
      return nil, why
    end
  end
  local ok, err = pcall(go)
  if not ok then
    M.pending = nil
    if m then pcall(wm.drop, m) end
    return nil, "could not open the map: " .. first_line(err)
  end
  return true
end

-- true once the switched map is the director's active item (logs the time);
-- false while waiting; nil, reason when the switch failed.
function M.map_shown()
  local p = M.pending
  if not p then return nil, "no switch running" end
  if p.failed then
    M.pending = nil
    return nil, p.failed
  end
  local dir = switch.director()
  local ai = type(dir) == "table" and dir.active_item or nil
  if not (p.committed and ai and ai.item_name == "map" and rawget(_G, "KR_GAME") == p.game) then
    return false
  end
  local ms = math.floor((now() - p.t0) * 1000 + 0.5)
  log.info("switch %s->%s ms=%d", tostring(p.from), p.game, ms)
  M.last = { from = p.from, to = p.game, ms = ms }
  M.pending = nil
  return true
end

return M
