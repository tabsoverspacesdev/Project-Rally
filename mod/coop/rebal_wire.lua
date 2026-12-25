-- coop/rebal_wire.lua - the One Kingdom Rebalanced glue the game hooks call
-- (Wave 16B; docs/research/rebal-hook-wiring-blueprint.md sections 1-6).
--
-- Each hook site is one pcall(require("mod.coop.rebal_wire").fn, ...) line, so
-- no file at its LuaJIT local cap gains a local. Every function here is
-- pcall-safe and never throws; it logs one error and returns false instead.
--   templates(E)                 E:load wrap: rebal.on_templates_ready
--   level_start(store, why)      floor, rebal start line, guardrails, hero sweep
--   post_restart(store)          after game:restart: floor and hero sweep again
--   level_end()                  guardrails off, templates in line, sync totals
--   banner(store, is_host)       the sync-start notice (okr only)
--   stamp_start(cmd_data)        host: the level descriptor on start_battle
--   apply_start(cmd_data, pid)   joiner: check it; false = refuse the start
--   session_end()                session over: drop the latched descriptor
-- stamp_start and apply_start fail closed (R6): false means no level.
local M = {}

M.HOST_PID = 1   -- lockstep.lua: the host is always player 1

local function logger()
  local ok, lg = pcall(require, "mod.logger")
  if ok and type(lg) == "table" and type(lg.get) == "function" then
    local okg, l = pcall(lg.get, "REBAL")
    if okg and type(l) == "table" then return l end
  end
  local none = function() end
  return { info = none, error = none, debug = none }
end
local log = logger()

local function mod(name)
  local ok, m = pcall(require, name)
  return ok and type(m) == "table" and m or nil
end

local function lockstep()
  local ls = package.loaded["mod.net.lockstep"]
  return type(ls) == "table" and ls or nil
end

local function finite(v)
  return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

-- fn(...) under pcall; nil and one error line when it throws.
local function safe(what, fn, ...)
  local ok, r = pcall(fn, ...)
  if ok then return r end
  log.error("[REBAL] wire %s failed: %s", what, tostring(r):sub(1, 160))
  return nil
end

local function active_desc()
  local sync = mod("mod.net.rebal_sync")
  return sync and type(sync.active) == "function" and sync.active() or nil
end

function M.templates(E)
  return safe("templates", function()
    local rebal = mod("mod.coop.rebal")
    return rebal ~= nil and rebal.on_templates_ready(E) == true
  end) == true
end

-- R8: the pool lift to the First Tower floor, okr co-op only; never lowers gold.
-- gold.first_tower_floor lifts only with opts.rebalanced (S712A-13).
local function lift_floor(store, d, ls, n)
  local okr = d ~= nil and d.rs == "okr" and ls ~= nil and ls.enabled == true
  local gold = okr and mod("mod.coop.gold") or nil
  if gold and type(gold.first_tower_floor) == "function" and finite(store.player_gold) then
    local v = gold.first_tower_floor(store.player_gold, n, { rebalanced = true })
    if finite(v) and v > store.player_gold then store.player_gold = v end
  end
end

local function sweep_one(rebal, e)
  if type(e) == "table" and type(e.hero) == "table" and not e.hero.stage_hero then
    rebal.on_hero_spawn(e)
  end
end

-- Every player hero in the store (not stage heroes) gets its ReBBB stats once.
-- The level's own start hero is still queued here (LU.insert_hero ran in the
-- level init, before this start), so the queue is swept too, in its order:
-- the insert's first level_up then reads the scaled level_stats.
local function sweep_heroes(rebal, store)
  local util = mod("mod.util")
  if util and type(store.entities) == "table" then
    for _, e in util.sorted_entity_pairs(store.entities) do sweep_one(rebal, e) end
  end
  if type(store.pending_inserts) == "table" then
    for _, e in ipairs(store.pending_inserts) do sweep_one(rebal, e) end
  end
end

local function level_start(store, why)
  local rebal = mod("mod.coop.rebal")
  if not rebal or type(store) ~= "table" then return false end
  local d, ls = active_desc(), lockstep()
  local n = d and d.n or (ls and ls.player_count) or 1
  -- S16F-5: the restart reset runs on the old store; post_restart lifts after game:restart.
  if why ~= "restart" then lift_floor(store, d, ls, n) end
  local on = rebal.on_level_start(store, n, { E = package.loaded["entity_db"],
    difficulty = store.level_difficulty, impossible = d ~= nil and d.imp == true })
  if on and ls.is_host == true then
    local g = mod("mod.coop.rebal_guardrails")
    if g and type(g.install) == "function" then
      g.install(store)
    elseif not M._no_install_logged then
      M._no_install_logged = true
      log.error("[REBAL] rebal_guardrails.install missing under okr: no stack caps")
    end
  end
  if on then sweep_heroes(rebal, store) end
  log.debug("[REBAL] wire level_start %s okr=%s", tostring(why), tostring(on))
  return on == true
end

function M.level_start(store, why)
  return safe("level_start", level_start, store, why) == true
end

-- After game:restart (game_hooks.run_restart): the restart reset's level_start
-- ran on the old store, and the restart then reset player_gold (systems.lua:88)
-- and the entities. The latched level is kept; only the lift and sweep again.
local function post_restart(store)
  local rebal = mod("mod.coop.rebal")
  if not rebal or type(store) ~= "table" or rebal.is_active() ~= true then return false end
  local d, ls = active_desc(), lockstep()
  lift_floor(store, d, ls, d and d.n or (ls and ls.player_count) or 1)
  sweep_heroes(rebal, store)
  log.debug("[REBAL] wire post_restart gold=%s", tostring(store.player_gold))
  return true
end

function M.post_restart(store)
  return safe("post_restart", post_restart, store) == true
end

function M.level_end()
  return safe("level_end", function()
    local g = mod("mod.coop.rebal_guardrails")
    if g and type(g.uninstall) == "function" then g.uninstall() end
    local rebal = mod("mod.coop.rebal")
    if rebal then rebal.on_level_end(package.loaded["entity_db"]) end
    local sync = mod("mod.net.rebal_sync")   -- no reset: a restart keeps the round's
    if sync and type(sync.log_totals) == "function" then sync.log_totals() end
    return true
  end) == true
end

function M.banner(store, is_host)
  return safe("banner", function()
    local rebal, ui = mod("mod.coop.rebal"), mod("mod.ui.rebal_banner")
    if not rebal or not ui or type(store) ~= "table" then return false end
    local d = active_desc()
    local rs = rebal.is_active() and "okr" or "classic"
    return ui.show({ ruleset = rs == "okr" and "rebal" or "classic", level = store.level_idx,
      difficulty = store.level_difficulty, players = d and d.n or 1,
      is_host = is_host == true }) == true
  end) == true
end

-- TASK-711: 3 to 6 players only in a loopback test run. Both must hold: the
-- loopback backend (never Steam) and a live mod.autotest.runner config with a
-- role. runner.lua never ships (export_public.test_only), so a player's build
-- stays at rebal_sync.MAX_LIVE_PLAYERS.
local function allow_six()
  local tr = package.loaded["mod.net.transport"]
  if type(tr) ~= "table" or tr.BACKEND_LOOPBACK == nil
      or tr._backend ~= tr.BACKEND_LOOPBACK or type(tr.get_backend_name) ~= "function"
      or tr.get_backend_name() ~= tr.BACKEND_LOOPBACK then
    return false
  end
  local r = package.loaded["mod.autotest.runner"]
  local cfg = type(r) == "table" and r.cfg or nil
  return type(package.loaded["mod.autotest.config"]) == "table" and type(cfg) == "table"
    and type(cfg.role) == "string" and cfg.role ~= ""
end

-- Host: this level's descriptor into cmd_data.rebal; false = don't start.
function M.stamp_start(cmd_data)
  if type(cmd_data) ~= "table" then return false end
  cmd_data.rebal = nil
  return safe("stamp_start", function()
    local sync, vc, ls = mod("mod.net.rebal_sync"), mod("mod.net.version_check"), lockstep()
    if not sync or not vc or type(vc.own_ruleset) ~= "function" then return false end
    sync.reset()
    local desc = sync.host_start(vc.own_ruleset(), ls and ls.player_count or 1, false,
      { round_id = cmd_data.round_id, level_idx = cmd_data.level_idx, mode = cmd_data.level_mode,
        allow_six = allow_six() })
    if type(desc) ~= "table" then return false end
    cmd_data.rebal = desc
    return true
  end) == true
end

local function start_key(c)
  return tostring(c.round_id) .. "/" .. tostring(c.level_idx) .. "/" .. tostring(c.level_mode)
end

-- W34B-03 (TASK-711): a joiner links to the host only, so its connected count
-- stays 2 in a 3-6 player session, and the plot split, the wallets, the HUD
-- portraits and the hero clicks then knew P1 and P2 only. The host's accepted
-- start names every seat: hero_selections keyed by pid (the host's connected
-- players, hero_picks.start_selections) and desc.n. The joiner takes that
-- count as lockstep's; gold.lua reads M.seats for the wallets.
M.seats = nil

-- The start's seat pids in order, or nil unless they are desc.n whole pids
-- 1..max holding the host's and this side's.
local function start_seats(sel, n, max, local_pid)
  if type(sel) ~= "table" or not finite(n) or not finite(max) then return nil end
  local seats, mine, host = {}, false, false
  for k in pairs(sel) do
    local pid = tonumber(k)
    if not (pid and pid % 1 == 0 and pid >= 1 and pid <= max) then return nil end
    seats[#seats + 1] = pid
    mine, host = mine or pid == local_pid, host or pid == M.HOST_PID
  end
  table.sort(seats)
  if #seats ~= n or not (mine and host) then return nil end
  return seats
end

local function adopt_seats(cmd_data, desc, ls, sync)
  M.seats = nil
  if type(ls) ~= "table" or ls.is_host == true then return end
  local seats = start_seats(cmd_data.hero_selections, desc.n, sync.MAX_LIVE_PLAYERS,
    ls.local_player_id)
  local have = type(ls.get_connected_player_count) == "function"
    and ls.get_connected_player_count() or 0
  if not seats or #seats < have then return end
  M.seats = seats
  if ls.player_count ~= #seats then
    log.info("[SEATS] joiner takes the host's %d seats (%s), %d connected here", #seats,
      table.concat(seats, ","), have)
    ls.player_count = #seats
  end
end

local function apply_start(cmd_data, from_pid)
  local sync, vc, ls = mod("mod.net.rebal_sync"), mod("mod.net.version_check"), lockstep()
  if not sync or not vc then return false end
  if ls and ls.is_host == true then return sync.active() ~= nil end   -- own stamp
  local get = vc.adopted_ruleset or vc.own_ruleset
  local ru = type(get) == "function" and get() or nil
  if type(ru) ~= "string" then return false end
  local key = start_key(cmd_data)
  -- R7, R9: receive refuses another round, level, mode or a ruleset not the session's.
  -- No reset here (S16F-3): a refused start must not clear the latched descriptor.
  local desc = sync.receive(cmd_data.rebal, from_pid, { is_host = ls and ls.is_host,
    host_pid = M.HOST_PID, session_ru = ru, round_id = cmd_data.round_id,
    level_idx = cmd_data.level_idx, mode = cmd_data.level_mode, allow_six = allow_six() })
  if type(desc) ~= "table" then return false end
  M._accepted = key
  safe("adopt_seats", adopt_seats, cmd_data, desc, ls, sync)   -- never refuses the start
  return true
end

-- Joiner: true when cmd_data.rebal is accepted for this start (R6, R7, R9).
function M.apply_start(cmd_data, from_pid)
  if type(cmd_data) ~= "table" then return false end
  return safe("apply_start", apply_start, cmd_data, from_pid) == true
end

-- S16F-4: the session ended (disconnect, host left). Round ids are per process, so
-- the next host's round 1 must not meet this session's latched descriptor.
function M.session_end()
  M.seats = nil
  M._accepted = nil
  local sync, rebal = mod("mod.net.rebal_sync"), mod("mod.coop.rebal")
  if sync and type(sync.reset) == "function" then pcall(sync.reset) end
  if rebal and type(rebal.on_level_end) == "function" then
    pcall(rebal.on_level_end, package.loaded["entity_db"])
  end
  return true
end

return M
