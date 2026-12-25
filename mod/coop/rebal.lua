-- coop/rebal.lua - the One Kingdom Rebalanced lifecycle facade (TASK-712;
-- docs/design/multiplayer-2p-to-6p-rebalance-plan.md sections 1 and 3).
--
-- The one place the game hooks call (through coop/rebal_wire.lua) for ReBBBorn
-- stats and N-player scaling. It ties the rebal_* parts together and owns no
-- numbers itself:
--   rebal_scaling    data: f(N), xp, H(N), B(N), Impossible extra, clamp_n
--   rebal_towers     apply_all(E) -> fields, apply_one(E, name) -> fields, restore(E)
--   rebal_heroes     apply(E, ctx) -> count, apply_template(E, t, ctx), restore(E),
--                    on_spawn(hero, ctx)
--   rebal_enemies    scale_enemy_hp(e, n, opts), apply_boss_upgrades(e, n)  (host only)
--   rebal_difficulty resolve(name, opts).hp_extra_mult (capped at MAX_EXTRA)
-- Each part is looked up in mod.coop then mod.content. Every call is pcall'd:
-- nothing here throws. Under okr a missing part or function logs one error
-- per process and status() reports the multiplier it would carry as 1.
--
-- Active (S712A-5, R10): only in a co-op session (lockstep.enabled) whose
-- latched level descriptor (rebal_sync.active(), set by the start packet)
-- says okr. Never in solo or Classic, and never from the live classic_rules
-- pick (S712A-2, R9). From on_level_start to on_level_end the answer is the
-- one latched at the start. Applied templates are keyed weakly by the
-- E.entities table (S712A-6, R11): each E:load is applied fresh.
local M = {}

M.MAX_EXTRA = 1.5   -- S712A-13: ceiling of the Impossible HP extra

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

local function weak()
  return setmetatable({}, { __mode = "k" })
end

local function finite(v)
  return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

local function new_level()
  return { started = false, active = false, rs = "off", n = 1, H = 1, B = 1, f = 1,
    xp = 1, opts = nil, ctx = nil, scaled = 0, heroes = weak(), enemies = weak() }
end
local lvl = new_level()

-- A co-op session is up on this side.
local function session()
  local ls = package.loaded["mod.net.lockstep"]
  return type(ls) == "table" and ls.enabled == true
end

-- This level's latched descriptor (a copy), or nil.
local function descriptor()
  local ok, sync = pcall(require, "mod.net.rebal_sync")
  if not ok or type(sync) ~= "table" or type(sync.active) ~= "function" then return nil end
  local okd, d = pcall(sync.active)
  return okd and type(d) == "table" and d or nil
end

-- The ruleset a level starting now would latch: okr, classic, solo or none.
local function live_rs()
  if not session() then return "solo" end
  local d = descriptor()
  return d and d.rs or "none"
end

-- True only in a co-op session on a latched okr descriptor.
function M.is_active()
  if lvl.started then return lvl.active end
  return live_rs() == "okr"
end

-- Part lookup, cached (false = missing) so a spawn never searches twice.
local found = {}
local function part(name)
  local m = found[name]
  if m ~= nil then return m or nil end
  for _, path in ipairs({ "mod.coop." .. name, "mod.content." .. name }) do
    local ok, mod = pcall(require, path)
    if ok and type(mod) == "table" then found[name] = mod; return mod end
  end
  found[name] = false
  return nil
end

-- One error per missing part.function per process, only under okr.
local missing = {}
local function has(name, fn)
  local p = part(name)
  if p and type(p[fn]) == "function" then return true end
  local key = name .. "." .. fn
  if not missing[key] and M.is_active() then
    missing[key] = true
    log.error("[REBAL] %s missing under okr: not applied", key)
  end
  return false
end

-- part.fn(...) under pcall: ok, result, result2. ok is false when missing.
local function call(name, fn, ...)
  if not has(name, fn) then return false, nil end
  local ok, r, r2 = pcall(part(name)[fn], ...)
  if not ok then
    log.error("[REBAL] %s.%s failed: %s", name, fn, tostring(r):sub(1, 160))
    return false, nil
  end
  return true, r, r2
end

local function count_of(r)
  return (finite(r) and r >= 0) and math.floor(r) or 0
end

local function entities_of(E)
  return type(E) == "table" and type(E.entities) == "table" and E.entities or nil
end

-- Template state: applied[E.entities] and ported[template], both weak.
local tpl = { E = nil, applied = weak(), ported = weak(), towers = 0, heroes = 0 }

-- Undo what this facade applied (base and ported). Nothing applied: no call.
function M.restore(E)
  E = E or tpl.E
  if next(tpl.applied) == nil and next(tpl.ported) == nil then return false end
  call("rebal_towers", "restore", E)
  call("rebal_heroes", "restore", E)
  tpl.applied, tpl.ported, tpl.towers, tpl.heroes = weak(), weak(), 0, 0
  log.debug("[REBAL] templates restored to vanilla")
  return true
end

-- Parts write absolute values from vanilla snapshots, so a second call on
-- the same table (ported templates landed) writes the same numbers.
local function apply_base(E, ents)
  local okt, t = call("rebal_towers", "apply_all", E)
  local okh, h = call("rebal_heroes", "apply", E, lvl.ctx)
  tpl.towers, tpl.heroes = okt and count_of(t) or 0, okh and count_of(h) or 0
  tpl.applied[ents] = true
end

-- The templates match the ruleset: applied once per entities table, or vanilla.
local function sync_templates(E)
  E = E or tpl.E
  local ents = entities_of(E)
  if not ents then return end
  tpl.E = E
  if M.is_active() then
    if not tpl.applied[ents] then apply_base(E, ents) end
  else
    M.restore(E)
  end
end

-- The game's templates were just (re)built: ReBBB base stats, or vanilla.
function M.on_templates_ready(E)
  local ents = entities_of(E)
  if not ents then return false end
  tpl.E = E
  if not M.is_active() then M.restore(E); return false end
  apply_base(E, ents)
  log.debug("[REBAL] templates ready towers=%d heroes=%d", tpl.towers, tpl.heroes)
  return true
end

-- A cross-game tower or hero template was loaded late. Once per template;
-- tmpl must be E's entry under its live name (template_name).
function M.on_ported_template(E, tmpl)
  if type(tmpl) ~= "table" or not M.is_active() or tpl.ported[tmpl] then return false end
  E = E or tpl.E
  local ents, name = entities_of(E), tmpl.template_name
  if ents and type(name) == "string" and ents[name] == tmpl then
    local _, w = call("rebal_towers", "apply_one", E, name)
    if count_of(w) > 0 then
      tpl.ported[tmpl] = "tower"; tpl.towers = tpl.towers + 1; return true
    end
  end
  local _, h = call("rebal_heroes", "apply_template", E, tmpl, lvl.ctx)
  if h == true then tpl.ported[tmpl] = "hero"; tpl.heroes = tpl.heroes + 1; return true end
  return false
end

local function mult(t, n)
  local v = type(t) == "table" and t[n] or nil
  return (finite(v) and v > 0) and v or 1
end

-- Impossible HP extra in 1..MAX_EXTRA: rebal_difficulty, else the data table.
local function extra_mult(opts, n, sc)
  local imp = opts.impossible == true
  local ok, out = call("rebal_difficulty", "resolve", imp and "impossible" or "normal",
    { players = n, classic = false, game = opts.game, max_difficulty = opts.max_difficulty })
  local x = 1
  if ok and type(out) == "table" then
    x = out.hp_extra_mult
  elseif imp and sc then
    x = sc.IMPOSSIBLE_EXTRA_MULT
  end
  if not finite(x) or x < 1 then return 1 end
  return math.min(x, M.MAX_EXTRA)
end

-- A level starts with N players (the descriptor's n). opts: { E?, difficulty?,
-- impossible?, game?, max_difficulty? }. Latches the ruleset until
-- on_level_end and logs the one [REBAL] start line. store is not kept.
function M.on_level_start(store, N, opts)
  local _ = store
  opts = type(opts) == "table" and opts or {}
  lvl = new_level()
  local d = session() and descriptor() or nil
  lvl.rs = live_rs()
  lvl.started, lvl.active, lvl.opts = true, lvl.rs == "okr", opts
  sync_templates(opts.E)
  local sc = part("rebal_scaling")
  if sc and type(sc.clamp_n) == "function" then
    local ok, v = pcall(sc.clamp_n, N)
    lvl.n = (ok and finite(v)) and v or 1
  elseif lvl.active then
    log.error("[REBAL] rebal_scaling missing: all multipliers 1.00")
  end
  if lvl.active and sc then
    local extra = extra_mult(opts, lvl.n, sc)
    if has("rebal_heroes", "on_spawn") then
      lvl.f, lvl.xp = mult(sc.HERO_DMG_MULT, lvl.n), mult(sc.HERO_XP_MULT, lvl.n)
    end
    if has("rebal_enemies", "scale_enemy_hp") then
      lvl.H = mult(sc.ENEMY_HP_MULT, lvl.n) * extra
      lvl.B = mult(sc.BOSS_HP_MULT, lvl.n) * extra
    end
  end
  lvl.ctx = M.status()
  lvl.ctx.opts = opts
  log.info("[REBAL] start ruleset=%s N=%d H=%.4f B=%.4f f=%.4f xp=%.4f table_hash=%s",
    lvl.rs, lvl.n, lvl.H, lvl.B, lvl.f, lvl.xp, d and tostring(d.th) or "none")
  return lvl.active
end

-- A player hero entered the level. Once per hero entity; false before the
-- level start (not marked, so the caller may try again).
function M.on_hero_spawn(hero)
  if type(hero) ~= "table" or not lvl.started or lvl.heroes[hero] or not M.is_active() then
    return false
  end
  lvl.heroes[hero] = true
  local ok = call("rebal_heroes", "on_spawn", hero, lvl.ctx)
  return ok
end

-- An enemy entered the level. Host only (it spawns; the client gets hp_max
-- in the spawn packet). Once per enemy entity. True when its HP was scaled.
function M.on_enemy_spawn(e, is_host)
  if is_host ~= true or type(e) ~= "table" or not lvl.started or lvl.enemies[e]
    or not M.is_active() then
    return false
  end
  lvl.enemies[e] = true
  local ok, scaled = call("rebal_enemies", "scale_enemy_hp", e, lvl.n, lvl.opts)
  call("rebal_enemies", "apply_boss_upgrades", e, lvl.n)
  if ok and scaled == true then lvl.scaled = lvl.scaled + 1; return true end
  return false
end

-- The level ended (win, loss, restart, quit): drop all level state and
-- bring the templates in line with the ruleset.
function M.on_level_end(E)
  lvl = new_level()
  sync_templates(E)
  return true
end

-- Compact state for the UI banner and the net parity check. A new table.
-- Multipliers are what really applies (1 for a missing part); missing lists
-- the part functions found missing under okr.
function M.status()
  local active = M.is_active()
  local miss = {}
  for k in pairs(missing) do miss[#miss + 1] = k end
  table.sort(miss)
  return { active = active, ruleset = active and "okr" or "classic", latched = lvl.rs,
    level = lvl.started, n = lvl.n, H = lvl.H, B = lvl.B, f = lvl.f, xp = lvl.xp,
    towers = tpl.towers, heroes = tpl.heroes, enemies = lvl.scaled, missing = miss }
end

return M
