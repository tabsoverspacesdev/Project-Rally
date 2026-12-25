-- coop/rebal_heroes.lua - ReBBBorn hero base stats and the f(N) player hero
-- nerf (docs/design/multiplayer-2p-to-6p-rebalance-plan.md sections 3.1, 3.2).
-- The rebal_heroes part of mod/coop/rebal.lua: apply(E, ctx), apply_template(E,
-- t, ctx), restore(E), on_spawn(hero, ctx).
--
-- Templates (3.1): apply() writes mod.content.rebal_heroes_{kr1,krf,kro} base
-- stats into the hero templates (KRO Option A rows: whole level_stats
-- curves). Every field is copied into M._vanilla, keyed by the template table
-- written to, before its first write and every write is computed from that
-- copy, so apply() twice changes nothing. restore() puts the exact vanilla
-- values back on those same tables and forgets the copies (W16C-02 #2: KR1's
-- hero_alleria snapshot never lands on Origins' own stage hero_alleria).
--
-- Entities (3.2): scale_hero_entity(hero, N) multiplies damage by f(N) and max
-- HP by f(N) on one hero entity. It scales the per-entity sources the game's
-- hero level_up copies from (hero.level_stats, hero.skills.*: e.g. KR1
-- scripts.hero_magnus.level_up writes ls.ranged_damage_* into its bullet
-- template, KRO hero_durax.level_up writes skills.ultimate.damage into the Hero
-- Spell controller) plus the values level_up already wrote on the entity
-- (health, attack lists). Level-ups only assign from the scaled sources, so a
-- level-up never scales twice. Call it before simulation insert: the insert
-- script runs the first level_up (all/scripts.lua:1478-1479), so bullets,
-- summons and the Hero Spell get the scaled numbers from the start.
-- Damage XP is damage_applied * xp_gain_factor (systems.lua:1170-1177), so the
-- hero's attack xp_gain_factor goes x 1/f(N). Armor, speed, range, cooldowns,
-- A KR1 shot's XP comes from its bullet template's bullet.xp_gain_factor
-- (all/script_utils.lua:408), so the hero's ranged bullet templates go
-- x 1/f(N) too, from a snapshot that restore() puts back (W16C-02 #3).
-- regen and respawn are not touched. Whole numbers: max(1, floor(v*m + 0.5)),
-- the same doubles on both sides, so host and client never drift.
--
-- W16B: everything is off unless this level's latched ruleset is okr
-- (rebal_sync.active().rs, S712A-2/5): solo with no descriptor and Classic
-- stay vanilla, and a live classic_rules / fuse flip mid-level changes
-- nothing. Ported heroes under a live key (kr1__hero_alleria, or a
-- name__krf suffix) get their own game's row.
local M = {}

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

M.CONTENT = { "mod.content.rebal_heroes_kr1", "mod.content.rebal_heroes_krf",
  "mod.content.rebal_heroes_kro" }
-- The xgame_loader TAG source of each CONTENT module (kr1__, krf__, kro__).
M.GAME_TAGS = { "kr1", "krf", "kro" }

-- KR_GAME -> the content tag of the running game (xhero.HOME_NAMES).
M.HOME_TAGS = { kr1 = "kr1", kr2 = "krf", kr3 = "kro" }
-- The running game's own templates that share a bare name with another
-- game's row and have no row of their own: Origins' stage hero_alleria (KRO
-- GT:288). KR1's port of it lands as kr1__hero_alleria there
-- (xgame_kr1_heroes_a live_names), so the bare one is never a port.
M.HOME_OWN = { kro = { hero_alleria = true } }

-- Weak keys: a template table the game dropped needs no restore.
local WEAK = { __mode = "k" }
-- [template table] = { name = live key, seq = first-write order,
--   fields = { [path string] = { keys = {...}, had = bool, value = copy } } }
M._vanilla = setmetatable({}, WEAK)
M._seq = 0

-- Attack lists on a hero entity whose damage and xp fields are scaled.
M.ATTACK_LISTS = { { "melee", "attacks" }, { "ranged", "attacks" },
  { "timed_attacks", "list" }, { "attacks", "list" } }

-- "_" parts of a key with a "damage" part that hold no damage amount
-- (ranged_damage_min is damage; damage_range is not).
local NOT_DAMAGE = { type = true, factor = true, flags = true, radius = true, every = true,
  bans = true, icon = true, chance = true, mod = true, duration = true, time = true,
  cooldown = true, range = true, fx = true, sound = true, name = true, ignore = true,
  source = true, on = true }

function M.is_damage_key(k)
  if type(k) ~= "string" then return false end
  local dmg = false
  for part in k:gmatch("[^_]+") do
    if NOT_DAMAGE[part] then return false end
    if part == "damage" then dmg = true end
  end
  return dmg
end

local function finite(v)
  return type(v) == "number" and v == v and v < math.huge and v > -math.huge
end

-- A whole-number scaled value. Zero, negatives and non-numbers stay as they are.
function M.whole(v, mult)
  if not finite(v) or v <= 0 then return v end
  return math.max(1, math.floor(v * mult + 0.5))
end

local function sorted_keys(t)
  local ks = {}
  for k in pairs(t) do ks[#ks + 1] = k end
  table.sort(ks, function(a, b)
    local ta, tb = type(a), type(b)
    if ta ~= tb then return ta < tb end
    if ta == "number" or ta == "string" then return a < b end
    return false
  end)
  return ks
end

local function deep_copy(v)
  if type(v) ~= "table" then return v end
  local out = {}
  for k, x in pairs(v) do out[k] = deep_copy(x) end
  return out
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

-- True only under a latched okr ruleset. Tests may replace it.
function M.is_active(opts)
  return M.latched_ruleset(opts) == "okr"
end

-- A template name as base name and source tag: kr1__hero_alleria and
-- hero_alleria__kr1 are ("hero_alleria", "kr1"); any other name is (name, nil).
function M.split_live_name(name)
  if type(name) ~= "string" then return nil, nil end
  for _, tag in ipairs(M.GAME_TAGS) do
    local p, s = tag .. "__", "__" .. tag
    if #name > #p and name:sub(1, #p) == p then return name:sub(#p + 1), tag end
    if #name > #s and name:sub(-#s) == s then return name:sub(1, -#s - 1), tag end
  end
  return name, nil
end

-- The running game's content tag; nil when KR_GAME is unset (offline
-- harness), false for a KR_GAME with no tag.
function M.home_tag()
  local g = rawget(_G, "KR_GAME")
  if g == nil then return nil end
  return M.HOME_TAGS[g] or false
end

local function scaling()
  local ok, sc = pcall(require, "mod.content.rebal_scaling")
  return ok and type(sc) == "table" and sc or nil
end

local function mult_of(t, n)
  local v = type(t) == "table" and t[n] or nil
  return (finite(v) and v > 0) and v or 1
end

-- { n, dmg, hp, xp } for a lobby size; n is clamped to 1..6.
function M.mults(N)
  local sc = scaling()
  local n = 1
  if sc and type(sc.clamp_n) == "function" then
    local ok, v = pcall(sc.clamp_n, N)
    n = (ok and type(v) == "number") and v or 1
  end
  return { n = n, dmg = mult_of(sc and sc.HERO_DMG_MULT, n),
    hp = mult_of(sc and sc.HERO_HP_MULT, n), xp = mult_of(sc and sc.HERO_XP_MULT, n) }
end

---------------------------------------------------------------- templates (3.1)

-- Every content row in a fixed order: { name, tag, row, level }.
local function content_rows()
  local rows = {}
  for i, path in ipairs(M.CONTENT) do
    local ok, c = pcall(require, path)
    if ok and type(c) == "table" and type(c.heroes) == "table" then
      local order = type(c.ORDER) == "table" and c.ORDER or sorted_keys(c.heroes)
      local level = (finite(c.LEVEL) and c.LEVEL >= 1) and math.floor(c.LEVEL) or 10
      local seen = {}
      for _, name in ipairs(order) do
        if type(name) == "string" and type(c.heroes[name]) == "table" and not seen[name] then
          seen[name] = true
          rows[#rows + 1] = { name = name, tag = M.GAME_TAGS[i], row = c.heroes[name],
            level = level }
        end
      end
    end
  end
  return rows
end

-- The row for a template name. A live key (kr1__x, x__krf) takes only its
-- own game's row. A bare name takes the running game's (KR_GAME) row; with
-- none, the first other game's (a port keeps its bare name unless it
-- clashes, xgame_loader set_live_keys), never on a HOME_OWN name. KR_GAME
-- unset (offline harness): the first row; KR_GAME with no tag: none.
local function row_for(rows, tmpl)
  local base, tag = M.split_live_name(tmpl)
  local home = nil
  if tag == nil then home = M.home_tag() end
  local other = nil
  for _, r in ipairs(rows) do
    if r.name == base then
      if tag ~= nil then
        if r.tag == tag then return r end
      elseif home == nil or r.tag == home then
        return r
      elseif other == nil then
        other = r
      end
    end
  end
  if other and home and not (M.HOME_OWN[home] or {})[base] then return other end
  return nil
end

local function get_path(t, keys)
  for i = 1, #keys do
    if type(t) ~= "table" then return nil, false end
    if i == #keys then return t[keys[i]], t[keys[i]] ~= nil end
    t = t[keys[i]]
  end
  return nil, false
end

local function set_path(t, keys, v)
  for i = 1, #keys - 1 do
    if type(t[keys[i]]) ~= "table" then return false end
    t = t[keys[i]]
  end
  t[keys[#keys]] = v
  return true
end

-- The vanilla value at keys of template table t (E's name for it: name),
-- recorded on first sight. A copy: callers may keep it.
local function vanilla(t, name, keys)
  local snap = M._vanilla[t]
  if not snap then
    M._seq = M._seq + 1
    snap = { name = name, seq = M._seq, fields = {} }
    M._vanilla[t] = snap
  end
  local id = table.concat(keys, ".")
  local s = snap.fields[id]
  if not s then
    local v, had = get_path(t, keys)
    s = { keys = keys, had = had, value = deep_copy(v) }
    snap.fields[id] = s
  end
  return deep_copy(s.value)
end

local function avg_at(ls, kmin, kmax, lv)
  local a, b = ls[kmin], ls[kmax]
  if type(a) ~= "table" or type(b) ~= "table" or not finite(a[lv]) or not finite(b[lv]) then
    return nil
  end
  local m = (a[lv] + b[lv]) / 2
  return m > 0 and m or nil
end

-- An array curve scaled so level lv lands on target (whole numbers).
local function ratio_curve(arr, target, at_lv)
  local out = {}
  local r = target / at_lv
  for k, v in pairs(arr) do out[k] = M.whole(v, r) end
  return out
end

-- The level_stats min/max key pair a row's melee or ranged damage goes to:
-- <kind>_damage_min/max, or for melee the plain damage_min/max that KRF
-- van_helsing, voodoo_witch, minotaur and monkey_god use (W16A-21).
local function damage_keys(ls, kind)
  local kmin, kmax = kind .. "_damage_min", kind .. "_damage_max"
  if type(ls[kmin]) == "table" and type(ls[kmax]) == "table" then return kmin, kmax end
  if kind == "melee" and type(ls.damage_min) == "table" and type(ls.damage_max) == "table" then
    return "damage_min", "damage_max"
  end
  return nil, nil
end

-- Write one content row into template t. Returns true when anything changed.
local function apply_row(name, t, row, level)
  local wrote = false
  local function put(keys, v)
    if set_path(t, keys, v) then wrote = true end
  end
  local ls_keys = function(k) return { "hero", "level_stats", k } end
  local ls = type(t.hero) == "table" and type(t.hero.level_stats) == "table" and t.hero.level_stats

  if ls and finite(row.hp) and row.hp > 0 and type(ls.hp_max) == "table" then
    local base = vanilla(t, name, ls_keys("hp_max"))
    if finite(base[level]) and base[level] > 0 then
      local c = ratio_curve(base, row.hp, base[level])
      c[level] = row.hp
      put(ls_keys("hp_max"), c)
    end
  end
  if finite(row.armor) and row.armor >= 0 then
    if ls and type(ls.armor) == "table" then
      local base = vanilla(t, name, ls_keys("armor"))
      if finite(base[level]) then
        local d = row.armor - base[level]
        local c = {}
        for k, v in pairs(base) do
          c[k] = finite(v) and math.min(1, math.max(0, v + d)) or v
        end
        c[level] = row.armor
        put(ls_keys("armor"), c)
      end
    elseif type(t.health) == "table" then
      vanilla(t, name, { "health", "armor" })
      put({ "health", "armor" }, row.armor)
    end
  end
  if finite(row.magic_armor) and row.magic_armor >= 0 and type(t.health) == "table" then
    vanilla(t, name, { "health", "magic_armor" })
    put({ "health", "magic_armor" }, row.magic_armor)
  end
  if finite(row.respawn) and row.respawn > 0 and type(t.health) == "table" then
    vanilla(t, name, { "health", "dead_lifetime" })
    put({ "health", "dead_lifetime" }, row.respawn)
  end
  for _, kind in ipairs({ "melee", "ranged" }) do
    local r = row[kind]
    if type(r) == "table" then
      local kmin, kmax
      if ls then kmin, kmax = damage_keys(ls, kind) end
      if kmin and finite(r.damage) and r.damage > 0 then
        local bmin = vanilla(t, name, ls_keys(kmin))
        local bmax = vanilla(t, name, ls_keys(kmax))
        local m = avg_at({ [kmin] = bmin, [kmax] = bmax }, kmin, kmax, level)
        if m then
          put(ls_keys(kmin), ratio_curve(bmin, r.damage, m))
          put(ls_keys(kmax), ratio_curve(bmax, r.damage, m))
        end
      end
      local c = t[kind]
      local a1 = type(c) == "table" and type(c.attacks) == "table" and c.attacks[1]
      if finite(r.cooldown) and r.cooldown > 0 and type(a1) == "table" then
        local keys = { kind, "attacks", 1, "cooldown" }
        vanilla(t, name, keys)
        put(keys, r.cooldown)
      end
    end
  end
  -- Origins Option A rows (rebal_heroes_kro): whole level_stats curves, only
  -- into curves the template already has.
  if ls and type(row.level_stats) == "table" then
    for _, k in ipairs(sorted_keys(row.level_stats)) do
      local src = row.level_stats[k]
      if type(k) == "string" and type(src) == "table" and type(ls[k]) == "table" then
        local c = vanilla(t, name, ls_keys(k))
        for _, i in ipairs(sorted_keys(src)) do
          if finite(src[i]) then c[i] = src[i] end
        end
        put(ls_keys(k), c)
      end
    end
  end
  return wrote
end

local skip_logged = {}

-- r: a content_rows() entry; key: the template's name in E (its live key).
local function apply_one(key, t, r)
  if not skip_logged[key] and type(r.row.skills) == "table" then
    skip_logged[key] = true
    log.debug("[REBAL] import skip %s.skills (no template map yet)", key)
  end
  return apply_row(key, t, r.row, r.level)
end

-- ReBBB base stats into every hero template E holds. Count of templates
-- changed. A row goes to its port's live keys (tag__name, name__tag); the
-- bare name gets it only when row_for picks this row for it and no live key
-- exists, since a live key means the bare name is the running game's own
-- template (Origins' hero_alleria).
function M.apply(E, ctx)
  if type(E) ~= "table" or type(E.entities) ~= "table" then return 0 end
  if not M.is_active(ctx) then M.restore(E); return 0 end
  local n, rows = 0, content_rows()
  for i, r in ipairs(rows) do
    local live = false
    for _, key in ipairs({ r.tag .. "__" .. r.name, r.name .. "__" .. r.tag }) do
      local t = E.entities[key]
      if type(t) == "table" then
        live = true
        if apply_one(key, t, r) then n = n + 1 end
      end
    end
    if not live and row_for(rows, r.name) == r then
      local t = E.entities[r.name]
      if type(t) ~= "table" then
        log.debug("[REBAL] import skip row %d tag=%s (no template)", i, tostring(r.tag))
      elseif apply_one(r.name, t, r) then
        n = n + 1
      end
    end
  end
  return n
end

-- One late template (a cross-game port, bare or under its live key). True
-- when it has a content row.
function M.apply_template(E, t, ctx)
  local _ = E
  if type(t) ~= "table" or type(t.template_name) ~= "string" or not M.is_active(ctx) then
    return false
  end
  local r = row_for(content_rows(), t.template_name)
  if not r then return false end
  apply_one(t.template_name, t, r)
  return true
end

-- Every recorded field back to its exact vanilla value, on the template
-- table it was taken from (never another game's template of that name), in
-- first-write order; then the copies are dropped, so the next apply
-- snapshots afresh. Count of templates.
function M.restore(E)
  if type(E) ~= "table" or type(E.entities) ~= "table" then return 0 end
  local list = {}
  for t, snap in pairs(M._vanilla) do list[#list + 1] = { t = t, snap = snap } end
  table.sort(list, function(a, b) return a.snap.seq < b.snap.seq end)
  for _, e in ipairs(list) do
    local t = e.t
    for _, id in ipairs(sorted_keys(e.snap.fields)) do
      local s = e.snap.fields[id]
      if s.had then
        set_path(t, s.keys, deep_copy(s.value))
      else
        set_path(t, s.keys, nil)
      end
    end
  end
  M._vanilla = setmetatable({}, WEAK)
  return #list
end

------------------------------------------------------------- entities (3.2)

-- Every damage number (and number array, [0] included) directly in t.
local function scale_damage_fields(t, m)
  local n = 0
  for _, k in ipairs(sorted_keys(t)) do
    if M.is_damage_key(k) then
      local v = t[k]
      if finite(v) then
        t[k] = M.whole(v, m); n = n + 1
      elseif type(v) == "table" then
        for _, i in ipairs(sorted_keys(v)) do
          if type(i) == "number" and finite(v[i]) then v[i] = M.whole(v[i], m); n = n + 1 end
        end
      end
    end
  end
  return n
end

local function each_attack(e, fn)
  for _, p in ipairs(M.ATTACK_LISTS) do
    local c = e[p[1]]
    local list = type(c) == "table" and c[p[2]] or nil
    if type(list) == "table" then
      for _, a in ipairs(list) do
        if type(a) == "table" then fn(a) end
      end
    end
  end
end

-- Attack lists whose attacks name a bullet template (attack.bullet).
M.BULLET_LISTS = { { "ranged", "attacks" }, { "attacks", "list" },
  { "timed_attacks", "list" } }

-- The hero's ranged bullet templates (entity_db) get bullet.xp_gain_factor
-- = vanilla x xp: from the snapshot, so a second hero or level sets the same
-- value, and restore() puts vanilla back. Count of bullet templates set.
local function scale_bullet_xp(hero, xp)
  local E = package.loaded["entity_db"]
  local ents = type(E) == "table" and type(E.entities) == "table" and E.entities or nil
  if not ents then return 0 end
  local n, done = 0, {}
  for _, p in ipairs(M.BULLET_LISTS) do
    local c = hero[p[1]]
    local list = type(c) == "table" and c[p[2]] or nil
    if type(list) == "table" then
      for _, a in ipairs(list) do
        local name = type(a) == "table" and a.bullet or nil
        local bt = type(name) == "string" and ents[name] or nil
        if type(bt) == "table" and type(bt.bullet) == "table" and not done[bt] then
          done[bt] = true
          local keys = { "bullet", "xp_gain_factor" }
          local v = vanilla(bt, name, keys)
          if finite(v) and v > 0 then
            set_path(bt, keys, v * xp)
            n = n + 1
          end
        end
      end
    end
  end
  return n
end

-- Scale one player hero entity for an N-player level. False (nothing done)
-- unless the latched ruleset is okr (opts.ruleset, if given, must match it),
-- for N <= 1, for a non-hero, or when already scaled. Any template name
-- (ported kr1__/__krf keys included): it reads the entity's own fields, and
-- damage_min/max (KRF van_helsing & co.) are damage keys like melee_damage_*.
function M.scale_hero_entity(hero, N, opts)
  if type(hero) ~= "table" or type(hero.hero) ~= "table" then return false end
  if hero._mp_rebal_n ~= nil then return false end
  if not M.is_active(opts) then return false end
  local mu = M.mults(N)
  if mu.n <= 1 then return false end
  local h = hero.hero

  -- Sources the game's level_up copies from (entity copies: E:create_entity
  -- deep-clones the template, all/entity_db.lua:7,129).
  local ls = h.level_stats
  if type(ls) == "table" then
    if type(ls.hp_max) == "table" then
      for _, i in ipairs(sorted_keys(ls.hp_max)) do
        ls.hp_max[i] = M.whole(ls.hp_max[i], mu.hp)
      end
    end
    scale_damage_fields(ls, mu.dmg)
  end
  if type(h.skills) == "table" then
    for _, id in ipairs(sorted_keys(h.skills)) do
      local s = h.skills[id]
      if type(s) == "table" then scale_damage_fields(s, mu.dmg) end
    end
  end

  -- Values the first level_up already wrote on this entity.
  local hl = hero.health
  if type(hl) == "table" and finite(hl.hp_max) and hl.hp_max > 0 then
    local old = hl.hp_max
    hl.hp_max = M.whole(old, mu.hp)
    if finite(hl.hp) and hl.hp > 0 then
      hl.hp = math.min(hl.hp_max, math.max(1, math.floor(hl.hp * hl.hp_max / old + 0.5)))
    end
  end
  each_attack(hero, function(a)
    scale_damage_fields(a, mu.dmg)
    if finite(a.xp_gain_factor) and a.xp_gain_factor > 0 then
      a.xp_gain_factor = a.xp_gain_factor * mu.xp
    end
  end)
  if finite(h.xp_gain_factor) and h.xp_gain_factor > 0 then
    h.xp_gain_factor = h.xp_gain_factor * mu.xp
  end
  local nb = scale_bullet_xp(hero, mu.xp)

  hero._mp_rebal_n = mu.n
  log.debug("[REBAL] hero %s scaled N=%d dmg=%.2f hp=%.2f xp=%.2f bullets=%d",
    tostring(hero.template_name), mu.n, mu.dmg, mu.hp, mu.xp, nb)
  return true
end

-- rebal.lua part hook: ctx = rebal.status() (ctx.n = lobby size,
-- ctx.ruleset checked against the latched one).
function M.on_spawn(hero, ctx)
  return M.scale_hero_entity(hero, type(ctx) == "table" and ctx.n or 1, ctx)
end

return M
