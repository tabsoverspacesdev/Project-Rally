-- rebal_enemies.lua (W16A-11, design: docs/design/multiplayer-2p-to-6p-rebalance-plan.md
-- 3.3, 3.5, 3.6, 3.7). One Kingdom Rebalanced enemy side, host only:
--   scale_enemy_hp      enemy max HP x H(N), boss x B(N), Impossible x 1.15 more
--   apply_boss_upgrades the 3.5 per-boss list, own kit only, at most 2
--   check_pack_breaker  Q6, off until the owner turns it on
--   check_spell_ward    Q6, off until the owner turns it on
-- Every call is a no-op unless this level's latched ruleset is okr (W16B,
-- S712A-2/5: rebal_sync.active().rs, never the live classic_rules/fuse pick,
-- so solo play with no descriptor and Classic Co-op stay vanilla), at N <= 1,
-- on a joiner (the host spawns; joiners get HP through the host spawn and HP
-- correction path) and when mod/content/rebal_scaling.lua is missing.
-- Nothing here is wired into a hook yet; callers pass N and the entity, and
-- call reset_level() at each level start (boss info line cap, S712A-13).

local M = {}

local log = require("mod.logger").get("REBAL")

M.SCALED_KEY = "_mp_rebal_hp_scaled"
M.BOSS_KEY = "_mp_rebal_boss_upgraded"
M.MAX_BOSS_UPGRADES = 2      -- 3.5: hard cap, whatever the data says
M.PACK_MIN_HEROES = 3        -- 3.6: never happens at 2P
M.PACK_EVERY = 3             -- every third crowded swing hits all
M.WARD_SECONDS = 3
M.WARD_MULT = 0.5
M.IMPOSSIBLE_FALLBACK = 1.15 -- 3.7, if the data table lacks it
M.DEFAULT_COOLDOWN_MULT = 0.8
-- Safe range of the applied HP multiplier (H or B, Impossible included).
M.MULT_MIN = 0.5
M.MULT_MAX = 5.0
-- Boss info lines per level (R20); the rest go to debug.
M.BOSS_INFO_MAX = 8
local F_BOSS_DEFAULT = 32     -- constants.lua:208
local F_MINIBOSS_DEFAULT = 64 -- constants.lua:209
local FLAG_BITS = 31

M._info_lines = 0

local function scaling()
  local ok, s = pcall(require, "mod.content.rebal_scaling")
  if ok and type(s) == "table" then return s end
  return nil
end

-- This level's latched ruleset ("okr" / "classic") from the accepted start
-- descriptor, or nil (solo, before the start, no rebal_sync). A caller's
-- opts.ruleset must match it, else nil.
function M.latched_ruleset(opts)
  local ok, rsync = pcall(require, "mod.net.rebal_sync")
  if not ok or type(rsync) ~= "table" or type(rsync.active) ~= "function" then return nil end
  local okd, d = pcall(rsync.active)
  local rs = okd and type(d) == "table" and rawget(d, "rs") or nil
  if rs ~= "okr" and rs ~= "classic" then return nil end
  local want = type(opts) == "table" and opts.ruleset or nil
  if want ~= nil and want ~= rs then return nil end
  return rs
end

function M.is_active(opts)
  return M.latched_ruleset(opts) == "okr"
end

-- Level start: the boss info line budget is fresh.
function M.reset_level()
  M._info_lines = 0
end

-- Boss lines: info while this level's budget lasts, then debug.
local function boss_log(fmt, ...)
  if M._info_lines < M.BOSS_INFO_MAX then
    M._info_lines = M._info_lines + 1
    log.info(fmt, ...)
  else
    log.debug(fmt, ...)
  end
end

local function is_host()
  local ls = package.loaded["mod.net.lockstep"]
  return type(ls) == "table" and ls.is_host == true
end

local function finite(x)
  return type(x) == "number" and x == x and x ~= math.huge and x ~= -math.huge
end

local function round_hp(x)
  return math.max(1, math.floor(x + 0.5))
end

local function sorted_keys(t)
  local ks = {}
  for k in pairs(t) do
    if type(k) == "number" or type(k) == "string" then ks[#ks + 1] = k end
  end
  table.sort(ks, function(a, b)
    if type(a) ~= type(b) then return type(a) < type(b) end
    return a < b
  end)
  return ks
end

-- The lobby size this rule set acts on, or nil when every rule is off.
local function live_n(s, n, opts)
  if not s or type(s.clamp_n) ~= "function" then return nil end
  if not M.is_active(opts) or not is_host() then return nil end
  local c = s.clamp_n(n)
  if c <= 1 then return nil end
  return c
end

local function whole_flags(v)
  return finite(v) and v >= 0 and v == math.floor(v)
end

-- bit.band of two whole numbers >= 0: LuaJIT's bit, else plain Lua over the
-- low FLAG_BITS bits (game flags are well below 2^31).
function M.band(a, b)
  if not whole_flags(a) or not whole_flags(b) then return 0 end
  local bit = rawget(_G, "bit")
  if type(bit) ~= "table" or type(bit.band) ~= "function" then
    local ok, lib = pcall(require, "bit")
    bit = ok and type(lib) == "table" and lib or nil
  end
  if bit and type(bit.band) == "function" then
    local ok, r = pcall(bit.band, a, b)
    if ok and type(r) == "number" then return r end
  end
  local r, p = 0, 1
  for _ = 1, FLAG_BITS do
    if a % 2 == 1 and b % 2 == 1 then r = r + p end
    a, b, p = math.floor(a / 2), math.floor(b / 2), p * 2
  end
  return r
end

local function flag_has(flags, f)
  return M.band(flags, f) ~= 0
end

-- Boss: the game's F_BOSS vis flag (constants.lua:208; the base template
-- "boss" sets it, templates.lua:1333-1337) without F_MINIBOSS (:209). No game
-- has enemy.is_boss (W16A-21); it is only read as a fallback when a table
-- carries it, like the eb_ template prefix for a boss with no vis flags.
function M.is_boss(e)
  if type(e) ~= "table" then return false end
  local vis = e.vis
  local flags = type(vis) == "table" and vis.flags or nil
  if whole_flags(flags) then
    local fb = rawget(_G, "F_BOSS") or F_BOSS_DEFAULT
    local fm = rawget(_G, "F_MINIBOSS") or F_MINIBOSS_DEFAULT
    if flag_has(flags, fm) then return false end
    if flag_has(flags, fb) then return true end
  end
  if type(e.enemy) == "table" and rawget(e.enemy, "is_boss") == true then return true end
  return type(e.template_name) == "string" and e.template_name:sub(1, 3) == "eb_"
end

-- KRO multi-phase bosses (drow_queen, spider: health.hp_max_rounds, KRO GT
-- :13679, :14055) keep a per-round HP list, per difficulty in the template.
-- Every whole positive number in it, one or two levels deep, goes x mult so
-- a later phase never drops back to vanilla HP. Count of entries scaled.
local function scale_rounds(h, mult)
  local r = h.hp_max_rounds
  if type(r) ~= "table" then return 0 end
  local n = 0
  for _, k in ipairs(sorted_keys(r)) do
    local v = r[k]
    if finite(v) and v > 0 then
      r[k] = round_hp(v * mult); n = n + 1
    elseif type(v) == "table" then
      for _, i in ipairs(sorted_keys(v)) do
        if finite(v[i]) and v[i] > 0 then v[i] = round_hp(v[i] * mult); n = n + 1 end
      end
    end
  end
  return n
end

-- Max HP and HP x B(N) for bosses, else x H(N); x 1.15 more on Impossible;
-- the result clamped to MULT_MIN..MULT_MAX. A boss's hp_max_rounds goes x the
-- same B(N). opts: { impossible?, ruleset? }. Returns applied (bool), and the
-- multiplier or the reason it did nothing. The SCALED_KEY stamp means a second
-- call never scales again.
function M.scale_enemy_hp(e, n, opts)
  if type(e) ~= "table" or type(e.enemy) ~= "table" or type(e.health) ~= "table" then
    return false, "not_enemy"
  end
  if e[M.SCALED_KEY] then return false, "already" end
  local s = scaling()
  local c = live_n(s, n, opts)
  if not c then return false, "off" end
  local h = e.health
  if not finite(h.hp_max) or h.hp_max <= 0 or h.dead == true then return false, "no_hp" end
  local boss = M.is_boss(e)
  local tbl = boss and s.BOSS_HP_MULT or s.ENEMY_HP_MULT
  local mult = type(tbl) == "table" and tbl[c] or nil
  if not finite(mult) or mult <= 0 then return false, "no_mult" end
  if type(opts) == "table" and opts.impossible == true then
    local x = s.IMPOSSIBLE_EXTRA_MULT
    mult = mult * (finite(x) and x > 0 and x or M.IMPOSSIBLE_FALLBACK)
  end
  mult = math.min(M.MULT_MAX, math.max(M.MULT_MIN, mult))
  local old_max = h.hp_max
  h.hp_max = round_hp(old_max * mult)
  if finite(h.hp) and h.hp > 0 then h.hp = round_hp(h.hp * mult) end
  local rounds = boss and scale_rounds(h, mult) or 0
  e[M.SCALED_KEY] = true
  if boss then
    boss_log("[REBAL] boss %s hp=%d base=%d mult=%.4f n=%d rounds=%d",
      tostring(e.template_name), h.hp_max, old_max, mult, c, rounds)
  else
    log.debug("[REBAL] hp %s hp=%d base=%d mult=%.4f n=%d", tostring(e.template_name),
      h.hp_max, old_max, mult, c)
  end
  return true, mult
end

local function timed_list(boss)
  local ta = boss.timed_attacks
  return type(ta) == "table" and type(ta.list) == "table" and ta.list or nil
end

-- 1: own ability cooldowns (timed_attacks.list[i].cooldown) x 0.8.
local function up_cooldown(boss, entry, d)
  local list = timed_list(boss)
  if not list then return nil end
  local m = entry.cooldown_mult
  if not finite(m) or m <= 0 or m >= 1 then m = d.cooldown_mult end
  if not finite(m) or m <= 0 or m >= 1 then m = M.DEFAULT_COOLDOWN_MULT end
  local hit = 0
  for i = 1, #list do
    local a = list[i]
    if type(a) == "table" and finite(a.cooldown) and a.cooldown > 0 then
      a.cooldown = a.cooldown * m
      hit = hit + 1
    end
  end
  if hit == 0 then return nil end
  return string.format("cooldown x%.2f attacks=%d", m, hit)
end

-- 2: one extra use of its own summon: timed_attacks.list[summon_index]
-- [summon_field] + 1 (defaults: the first entry with a numeric count, "count").
local function up_summon(boss, entry)
  local list = timed_list(boss)
  if not list then return nil end
  local field = type(entry.summon_field) == "string" and entry.summon_field or "count"
  local idx = entry.summon_index
  if idx == nil then
    for i = 1, #list do
      if type(list[i]) == "table" and finite(list[i][field]) then idx = i break end
    end
  end
  local a = type(idx) == "number" and list[idx] or nil
  if type(a) ~= "table" or not finite(a[field]) then return nil end
  a[field] = a[field] + 1
  return string.format("summon list[%d].%s=%s", idx, field, tostring(a[field]))
end

-- 3: phase move, only where the boss already has the field (dotted path).
local function up_phase(boss, entry)
  local v = entry.phase_threshold
  local path = entry.phase_field
  if not finite(v) or v < 0 or v > 1 or type(path) ~= "string" then return nil end
  local t, key = boss, nil
  for part in path:gmatch("[^%.]+") do
    if key ~= nil then
      t = t[key]
      if type(t) ~= "table" then return nil end
    end
    key = part
  end
  if key == nil or not finite(t[key]) then return nil end
  t[key] = v
  return string.format("phase %s=%s", path, tostring(v))
end

-- The 3.5 list (rebal_scaling.BOSS_UPGRADES[template]), in a fixed order:
-- cooldown, summon, phase; at most 2 land. Returns how many landed and their
-- log texts. A boss is upgraded once (BOSS_KEY). opts: { ruleset? }.
function M.apply_boss_upgrades(boss, n, opts)
  if type(boss) ~= "table" or not M.is_boss(boss) then return 0, {} end
  if boss[M.BOSS_KEY] then return 0, {} end
  local s = scaling()
  local c = live_n(s, n, opts)
  if not c or type(s.BOSS_UPGRADES) ~= "table" then return 0, {} end
  local tmpl = boss.template_name
  local entry = tmpl ~= nil and s.BOSS_UPGRADES[tmpl] or nil
  if type(entry) ~= "table" then return 0, {} end
  local d = type(s.BOSS_UPGRADE_DEFAULTS) == "table" and s.BOSS_UPGRADE_DEFAULTS or {}
  local cap = M.MAX_BOSS_UPGRADES
  if finite(d.max_upgrades) and d.max_upgrades < cap then
    cap = math.max(0, math.floor(d.max_upgrades))
  end
  local done = {}
  local steps = {
    { on = entry.cooldown_mult ~= nil, run = function() return up_cooldown(boss, entry, d) end },
    { on = entry.extra_summon ~= nil, run = function() return up_summon(boss, entry) end },
    { on = entry.phase_threshold ~= nil, run = function() return up_phase(boss, entry) end },
  }
  for _, st in ipairs(steps) do
    if #done >= cap then break end
    if st.on then
      local text = st.run()
      if text then
        done[#done + 1] = text
        boss_log("[REBAL_BOSS] %s up=%d %s n=%d", tostring(tmpl), #done, text, c)
      end
    end
  end
  boss[M.BOSS_KEY] = true
  return #done, done
end

-- Q6 gate: the owner's flag, Rebalanced, host, and a boss on the 3.5 list.
local function q6_on(s, key, boss)
  if not s or type(s.OPTIONAL_Q6) ~= "table" or s.OPTIONAL_Q6[key] ~= true then return false end
  if not M.is_active() or not is_host() then return false end
  if type(boss) ~= "table" or not M.is_boss(boss) then return false end
  return type(s.BOSS_UPGRADES) == "table" and boss.template_name ~= nil
    and type(s.BOSS_UPGRADES[boss.template_name]) == "table"
end

-- Q6 Pack Breaker, called once per boss swing with the heroes in reach.
-- With 3+ heroes crowding, every third crowded swing returns true and the
-- heroes to hit; fewer heroes reset the count.
function M.check_pack_breaker(boss, heroes_near)
  if not q6_on(scaling(), "pack_breaker", boss) then return false, nil end
  local near = type(heroes_near) == "table" and #heroes_near or 0
  if near < M.PACK_MIN_HEROES then
    boss._mp_rebal_pb_swings = 0
    return false, nil
  end
  local k = (boss._mp_rebal_pb_swings or 0) + 1
  boss._mp_rebal_pb_swings = k
  if k % M.PACK_EVERY ~= 0 then return false, nil end
  boss_log("[REBAL_BOSS] %s pack_breaker heroes=%d", tostring(boss.template_name), near)
  return true, heroes_near
end

-- Q6 Spell Ward, called when a Hero Spell or shared power hits the boss at
-- time `now` (seconds). Returns the damage multiplier for that hit: a hit
-- outside a ward is full and opens a WARD_SECONDS ward; hits inside it are
-- x WARD_MULT and don't extend it, so taking turns keeps full damage.
function M.check_spell_ward(boss, now)
  if not q6_on(scaling(), "spell_ward", boss) or not finite(now) then return 1.0 end
  local till = boss._mp_rebal_ward_until
  if finite(till) and now < till then return M.WARD_MULT end
  boss._mp_rebal_ward_until = now + M.WARD_SECONDS
  log.debug("[REBAL_BOSS] %s spell_ward until=%.2f", tostring(boss.template_name),
    now + M.WARD_SECONDS)
  return 1.0
end

return M
