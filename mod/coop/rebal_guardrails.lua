-- coop/rebal_guardrails.lua - cross-game stack guardrails for One Kingdom
-- Rebalanced (docs/design/multiplayer-2p-to-6p-rebalance-plan.md section 3.8).
--
-- Pure, deterministic helpers: no game state, no randomness, no globals; the
-- only state is the per-enemy stun table the caller owns. Inputs are sorted
-- before they are combined, so the result never depends on list order.
--
-- One rule for every cap: a single source is never weaker than its ReBBB
-- value. The caps bite only when two or more sources stack, and a stack is
-- never weaker than its strongest source alone.
--
-- Classic Co-op bypasses all of it (section 3.5: no Rebalanced code path
-- changes a number). Every function takes an optional last arg `classic`;
-- nil asks the latched ruleset (M.bypassed; solo and Classic = off). Off:
--   combine_*        -> nil, "classic"  (caller keeps the game's own stacking)
--   apply_stun_window -> dur, state untouched
--   dedup_auras       -> a copy of every aura, in input order
--
-- Runtime (Wave 16B, narrowed in 16D): M.install(store) wraps one game
-- system on the host of a Rebalanced level. Ruleset and host role are
-- latched at install; enforce never asks the ruleset again per tick.
--   sys.health:on_update  first caps the armor-shred mods on every live
--                         enemy. Armor is pure damage math and only host
--                         combat reads it, so no client position can drift.
-- M.uninstall() puts every capped shred back to its own value and unwraps.
-- Clients and Classic never install, so nothing runs there.
--
-- Slows, stuns and auras stay pure helpers (combine_slow, apply_stun_window,
-- apply_stun_ticks, dedup_auras) and are NOT installed. Clients walk enemies
-- themselves with the slow / stun copies sent at queue time, so a host-only
-- max_speed rewrite, stun refusal or aura removal drifts positions for good
-- (corrections are HP and death only). They wait for a symmetric,
-- host-stamped path (review 2026-12-23 item 1).
local M = {}

M.SECOND_SHRED = 0.5       -- armor shred: strongest + 50 % of the second
M.SECOND_AMP = 0.5         -- damage-taken amps: strongest + 50 % of the second's bonus
M.AMP_CAP = 2.2            -- total damage-taken multiplier cap
M.NEXT_SLOW = 0.25         -- slows: strongest + 25 % of the next
M.SLOW_CAP = 0.75          -- non-boss slow cap
M.SLOW_CAP_BOSS = 0.50     -- boss slow cap
M.STUN_LIMIT = 4.0         -- seconds stunned ...
M.STUN_WINDOW = 6.0        -- ... within this rolling window ...
M.STUN_IMMUNE = 1.5        -- ... earns this much stun immunity (non-boss only)

local function finite(v)
  return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

local function clamp01(v)
  if v < 0 then return 0 end
  if v > 1 then return 1 end
  return v
end

-- true when the guardrails are off for this call (Classic Co-op or solo).
-- R9 / S712A-2: the latched ruleset decides, never a live mid-level flip.
-- 1. facade loaded: off unless rebal.is_active() (level latch; solo = off)
-- 2. else rebal_sync loaded: off unless the round latched okr (nil = off)
-- 3. neither loaded (stub tests only): classic_rules.active() live
function M.bypassed(classic)
  if classic ~= nil then return classic == true end
  local rebal = package.loaded["mod.coop.rebal"]
  if type(rebal) == "table" and type(rebal.is_active) == "function" then
    local fok, on = pcall(rebal.is_active)
    return not (fok and on == true)
  end
  local sync = package.loaded["mod.net.rebal_sync"]
  if type(sync) == "table" and type(sync.latched_ruleset) == "function" then
    local sok, rs = pcall(sync.latched_ruleset)
    return not (sok and rs == "okr")
  end
  local ok, cr = pcall(require, "mod.coop.classic_rules")
  if not ok or type(cr) ~= "table" or type(cr.active) ~= "function" then return false end
  local aok, on = pcall(cr.active)
  return aok and on == true
end

-- The finite numbers of `list` above `floor`, mapped by `f`, strongest first.
local function sorted_desc(list, floor, f)
  local out = {}
  if type(list) ~= "table" then return out end
  for i = 1, #list do
    local v = list[i]
    if finite(v) and v > floor then out[#out + 1] = f(v) end
  end
  table.sort(out, function(a, b) return a > b end)
  return out
end

local function ident(v) return v end

-- shreds: armor removed per source (armor points, 0..1). Returns the total
-- shred: strongest in full + 50 % of the second, clamped to [0, 1]. Third
-- and later sources add nothing. No source: 0.
function M.combine_armor_shred(shreds, classic)
  if M.bypassed(classic) then return nil, "classic" end
  local s = sorted_desc(shreds, 0, clamp01)
  if #s == 0 then return 0 end
  if #s == 1 then return s[1] end
  return clamp01(s[1] + M.SECOND_SHRED * s[2])
end

-- amps: damage-taken multipliers per source (1.25 = takes 25 % more).
-- Entries at or below 1 are not amps. Returns the total multiplier:
-- 1 + strongest bonus + 50 % of the second bonus, at most 2.2 - but never
-- below the strongest source alone. No amp: 1.
function M.combine_damage_amp(amps, classic)
  if M.bypassed(classic) then return nil, "classic" end
  local s = sorted_desc(amps, 1, function(v) return v - 1 end)
  if #s == 0 then return 1 end
  local alone = 1 + s[1]
  if #s == 1 then return alone end
  local total = math.min(M.AMP_CAP, alone + M.SECOND_AMP * s[2])
  return math.max(alone, total)
end

-- slows: speed removed per source (0.4 = 40 % slower, 0..1). Returns the
-- total slow: strongest + 25 % of the next, at most 0.75 (bosses 0.50) -
-- but never below the strongest source alone. No slow: 0.
function M.combine_slow(slows, is_boss, classic)
  if M.bypassed(classic) then return nil, "classic" end
  local s = sorted_desc(slows, 0, clamp01)
  if #s == 0 then return 0 end
  if #s == 1 then return s[1] end
  local cap = is_boss == true and M.SLOW_CAP_BOSS or M.SLOW_CAP
  return math.max(s[1], math.min(cap, s[1] + M.NEXT_SLOW * s[2]))
end

-- Seconds of `spans` ({{a, b}, ...}, sorted by a) inside [lo, hi], with
-- overlaps counted once.
local function covered(spans, lo, hi)
  local total, edge = 0, lo
  for i = 1, #spans do
    local a, b = spans[i][1], spans[i][2]
    if a < edge then a = edge end
    if b > hi then b = hi end
    if b > a then
      total = total + (b - a)
      edge = b
    end
  end
  return total
end

-- Stun window in any time unit: limit / window / immune are in the same
-- unit as now and dur (seconds or game ticks).
local function stun_window(state, now, dur, is_boss, classic, limit, window, immune)
  if not finite(dur) or dur <= 0 then return 0 end
  if M.bypassed(classic) or is_boss == true then return dur end
  if type(state) ~= "table" or not finite(now) then return dur end
  if finite(state.immune_until) and now < state.immune_until then return 0 end
  local spans = {}
  local old = type(state.spans) == "table" and state.spans or {}
  for i = 1, #old do      -- keep only what a window ending at or after now can see
    local sp = old[i]
    if type(sp) == "table" and finite(sp[1]) and finite(sp[2])
        and sp[2] > now - window then
      spans[#spans + 1] = { sp[1], sp[2] }
    end
  end
  spans[#spans + 1] = { now, now + dur }
  table.sort(spans, function(a, b)
    if a[1] ~= b[1] then return a[1] < b[1] end
    return a[2] < b[2]
  end)
  local stop = now + dur
  for i = 1, #spans do
    if spans[i][2] > stop then stop = spans[i][2] end
  end
  if covered(spans, stop - window, stop) >= limit - 1e-9 then
    state.immune_until = stop + immune
    state.spans = {}
  else
    state.spans = spans
  end
  return dur
end

-- state: the caller's per-enemy table ({} to start; keeps .spans and
-- .immune_until). A stun of `dur` seconds lands at `now`. Returns the stun
-- to apply: 0 while the enemy is immune, else `dur` in full (one stun is
-- never shortened). When the enemy has been stunned >= 4 s inside the 6 s
-- window ending where its stun now ends, it gains 1.5 s immunity from that
-- end and its stun history starts over. Bosses: always `dur`, no state.
function M.apply_stun_window(state, now, dur, is_boss, classic)
  return stun_window(state, now, dur, is_boss, classic,
    M.STUN_LIMIT, M.STUN_WINDOW, M.STUN_IMMUNE)
end

M.DEFAULT_TICK_LENGTH = 1 / 30  -- store.tick_length (all/main_utils.lua:300) at 30 fps

-- Whole game ticks in `sec` seconds at `tick_length`.
local function ticks_of(sec, tick_length)
  return math.floor(sec / tick_length + 0.5)
end

-- apply_stun_window in game ticks (store.tick, never wall clock): `tick` is
-- store.tick, `dur_ticks` the stun's length in ticks, `tick_length`
-- store.tick_length. At 30 fps: 120 ticks in 180 -> 45 ticks immunity.
function M.apply_stun_ticks(state, tick, dur_ticks, is_boss, tick_length, classic)
  local tl = (finite(tick_length) and tick_length > 0) and tick_length
    or M.DEFAULT_TICK_LENGTH
  return stun_window(state, tick, dur_ticks, is_boss, classic, ticks_of(M.STUN_LIMIT, tl),
    ticks_of(M.STUN_WINDOW, tl), ticks_of(M.STUN_IMMUNE, tl))
end

-- auras: { {aura_id=, game=, value=, ...}, ... }. The same aura_id from the
-- same game keeps only its strongest copy (highest value; the first on a
-- tie), where the first copy stood. Different games always stack, even
-- under the same id: that's the cross-game combo bonus. An entry without an
-- aura_id can't be matched and is kept. Non-table entries are dropped.
-- Returns a new list; the entries are the caller's own tables.
function M.dedup_auras(auras, classic)
  local out = {}
  if type(auras) ~= "table" then return out end
  local all = M.bypassed(classic)
  local slot = {}
  for i = 1, #auras do
    local a = auras[i]
    if type(a) == "table" then
      if all or a.aura_id == nil then
        out[#out + 1] = a
      else
        local key = tostring(a.game or "") .. "\0" .. tostring(a.aura_id)
        local at = slot[key]
        if not at then
          out[#out + 1] = a
          slot[key] = #out
        else
          local v = finite(a.value) and a.value or -math.huge
          local cur = out[at].value
          local cv = finite(cur) and cur or -math.huge
          if v > cv then out[at] = a end
        end
      end
    end
  end
  return out
end

------------------------------------------------------------------------------
-- Runtime install (Wave 16B, 16D: shred cap only). Host of a Rebalanced level.
------------------------------------------------------------------------------

local FACTOR_EPS = 1e-6    -- below this a shred counts as unchanged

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

-- Level state. active latches ruleset and host role at install (enforce
-- reads only this flag); store is the level's store (dropped on uninstall).
local rt = { active = false, store = nil }

local function is_host()
  local ls = package.loaded["mod.net.lockstep"]
  return type(ls) == "table" and ls.is_host == true
end

local function sorted_iter()
  local ok, util = pcall(require, "mod.util")
  if ok and type(util) == "table" and type(util.sorted_entity_pairs) == "function" then
    return util.sorted_entity_pairs
  end
  return nil
end

local function live_enemy(t)
  return type(t) == "table" and type(t.enemy) == "table" and type(t.health) == "table"
    and not t.health.dead
end

-- True when m runs the game's own `name` modifier script (its remove undoes
-- exactly what we rescale), e.g. scripts.mod_armor_buff (all/scripts.lua:5148).
local function runs_script(m, name)
  local scr = package.loaded["scripts"]
  local ref = type(scr) == "table" and scr[name] or nil
  local ms = m.main_script
  return type(ref) == "table" and type(ms) == "table" and ms.remove ~= nil
    and ms.remove == ref.remove
end

-- True for a non-magic armor-shred mod run by the game's mod_armor_buff.
local function is_shred(m)
  local ab = m.armor_buff
  return type(ab) == "table" and ab.magic ~= true and finite(ab._total_factor)
    and (m._mp_rg_base_shred ~= nil or ab._total_factor < 0)
    and runs_script(m, "mod_armor_buff")
end

-- Rescale one shred mod to remove `v` armor: mod_armor_buff.remove calls
-- armor_dec(_total_factor) (all/scripts.lua:5148), so both stay in step.
local function set_shred(t, m, v)
  local buff = m.armor_buff
  local cur = -buff._total_factor
  if math.abs(cur - v) <= FACTOR_EPS then return 0 end
  local su = package.loaded["script_utils"]
  if type(t) == "table" and type(t.health) == "table" then
    if type(su) ~= "table" or type(su.armor_inc) ~= "function" then return 0 end
    su.armor_inc(t, cur - v)
  end
  buff._total_factor = -v
  return 1
end

-- Strongest first; equal strength: lower entity id first (D8).
local function by_strength(a, b)
  if a.v ~= b.v then return a.v > b.v end
  return a.id < b.id
end

-- Shreds on one enemy: the strongest in full, the second what
-- combine_armor_shred leaves, the rest nothing.
local function cap_shreds(t, list)
  local rows, vals = {}, {}
  for i = 1, #list do
    local m = list[i]
    if m._mp_rg_base_shred == nil then m._mp_rg_base_shred = -m.armor_buff._total_factor end
    rows[i] = { m = m, id = m.id, v = m._mp_rg_base_shred }
    vals[i] = rows[i].v
  end
  table.sort(rows, by_strength)
  local total = M.combine_armor_shred(vals, false)
  local n = set_shred(t, rows[1].m, rows[1].v)
  for i = 2, #rows do
    local v = 0
    if i == 2 then v = math.min(rows[2].v, math.max(0, total - rows[1].v)) end
    n = n + set_shred(t, rows[i].m, v)
  end
  return n
end

-- One pass over the level: returns how many shred mods it rescaled.
-- Perf (16D): the pairs() pass only collects, it changes nothing. Enemies
-- are then capped in sorted id order and each enemy's shreds in strength /
-- id order (by_strength), so pairs order never reaches game state and the
-- host no longer sorts every entity id each tick.
function M.enforce(store)
  if not rt.active or type(store) ~= "table" or type(store.entities) ~= "table"
      or not finite(store.tick) then
    return 0
  end
  rt.store = store
  local ents = store.entities
  local groups, order = {}, {}
  for _, m in pairs(ents) do
    local mo = type(m) == "table" and m.modifier or nil
    if type(mo) == "table" and is_shred(m) then
      local tid = mo.target_id
      local t = ents[tid]
      if live_enemy(t) then
        local g = groups[tid]
        if not g then
          g = { t = t, shred = {} }
          groups[tid] = g
          order[#order + 1] = tid
        end
        g.shred[#g.shred + 1] = m
      end
    end
  end
  if #order == 0 then return 0 end
  table.sort(order)
  local n = 0
  for i = 1, #order do
    local g = groups[order[i]]
    n = n + cap_shreds(g.t, g.shred)
  end
  return n
end

local function wrapped_on_update(self, dt, ts, store)
  if rt.active then
    local ok, err = pcall(M.enforce, store)
    if not ok then log.debug("[REBAL] stack caps failed: %s", tostring(err)) end
  end
  local orig = type(self) == "table" and self._mp_rg_on_update or nil
  if type(orig) == "function" then return orig(self, dt, ts, store) end
end

-- The game's health system (the only one wrapped), or nil.
local function health_system()
  local sys = package.loaded["systems"]
  if type(sys) ~= "table" or type(sys.health) ~= "table" then return nil end
  return sys.health
end

-- Every rescaled shred back to its own value (bases cleared).
local function restore_all(store)
  local iter = sorted_iter()
  if not iter or type(store) ~= "table" or type(store.entities) ~= "table" then return end
  local ents = store.entities
  for _, m in iter(ents) do
    if type(m) == "table" and type(m.modifier) == "table"
        and m._mp_rg_base_shred ~= nil and type(m.armor_buff) == "table" then
      set_shred(ents[m.modifier.target_id], m, m._mp_rg_base_shred)
      m._mp_rg_base_shred = nil
    end
  end
end

-- Wrap the game's health system for this level. True when the shred cap
-- runs: host of a Rebalanced level only. Twice is safe (no second wrap).
-- Never wraps mod_lifecycle: no stun or aura insert is refused (16D).
function M.install(store, classic)
  if rt.active then
    if type(store) == "table" then rt.store = store end
    return true
  end
  if M.bypassed(classic) or not is_host() then return false end
  local hs = health_system()
  if not hs or type(hs.on_update) ~= "function" then return false end
  if hs._mp_rg_on_update == nil and hs.on_update ~= wrapped_on_update then
    hs._mp_rg_on_update = hs.on_update
    hs.on_update = wrapped_on_update
  end
  rt.active = true
  rt.store = type(store) == "table" and store or nil
  log.info("[REBAL] guardrails installed (host, shred cap only)")
  return true
end

-- Undo install: restore every rescaled shred, drop level state, unwrap. A
-- wrap someone stacked on top of ours stays (ours is inert once inactive).
function M.uninstall()
  local was = rt.active
  rt.active = false
  if rt.store then
    local ok, err = pcall(restore_all, rt.store)
    if not ok then log.error("[REBAL] guardrails restore failed: %s", tostring(err)) end
  end
  rt.store = nil
  local hs = health_system()
  if hs and hs.on_update == wrapped_on_update and type(hs._mp_rg_on_update) == "function" then
    hs.on_update = hs._mp_rg_on_update
    hs._mp_rg_on_update = nil
  end
  if was then log.info("[REBAL] guardrails removed") end
  return was
end

function M.is_installed()
  return rt.active
end

-- rebal.lua facade names: reset() then on_level_start(ctx). ctx is the
-- facade's status table, or a store (has .entities).
function M.reset()
  return M.uninstall()
end

function M.on_level_start(ctx)
  local store = (type(ctx) == "table" and type(ctx.entities) == "table") and ctx or nil
  return M.install(store)
end

return M
