-- net/host_authority.lua — Host-authoritative entity spawning and state
--
-- Architecture:
--   Host: game runs normally. When gameplay entities are inserted into the
--         simulation, host sends {template, id, pos} to all clients.
--         Death/damage signals send corrections.
--   Client: gameplay entity spawning is BLOCKED. Entities only appear when
--           the host says so. FX/particles/cosmetic entities spawn locally.
--
-- This eliminates entity ID divergence entirely — all gameplay entities
-- on all clients have IDs assigned by the host.
--
-- Scales to KRF/KRO since it hooks simulation:queue_insert_entity()
-- which is the single entry point for ALL entity creation in the engine.
--
-- Usage:
--   local host_authority = require("mod.net.host_authority")
--   host_authority.init(lockstep_ref)
--   host_authority.hook_simulation(simulation)  -- call once after level load
--   host_authority.update()                     -- call each frame

local M = {}

local log = require("mod.logger").get("HOST_AUTH")
local snapshot = require("mod.net.snapshot")

--------------------------------------------------------------------------------
-- Configuration
--------------------------------------------------------------------------------

-- Entity prefixes/names that are ALWAYS LOCAL (cosmetic, never synced).
-- Everything NOT in this list is considered gameplay and gets synced.
-- This is safer than listing what to sync — new enemy types are auto-covered.
local LOCAL_PREFIXES = {
  "fx_",  "decal_", "particle_", "blood_", "dust_",
  "text_", "popup_", "ui_", "hud_",
  "shadow_", "glow_", "ps_",  -- particle systems
  "editor_",                   -- editor entities
  "line_",                     -- debug lines
  "selected_",                 -- selection indicators
  "buildbar",                  -- build progress bars
  "rally_circle", "range_circle",  -- visual indicators
  "fireball_particle", "fireball_vapor", "fireball_shadow",
  "ground_hit", "smoke",
}

-- Batch send config
M.CORRECTION_INTERVAL = 0.2  -- 200ms for kill/hp corrections
M.TARGET_SYNC_INTERVAL = 0.05  -- 50ms for full target sync (towers + soldiers + heroes)

-- Client holds host spawns until its tick reaches the host's capture tick;
-- past this cap the oldest insert early (never dropped, never a freeze).
M.MAX_HELD_SPAWNS = 256
-- Spawns kept while no level store is up; more are dropped and counted.
M.MAX_PRELEVEL_SPAWNS = 64

-- An enemy captured at host tick T is stamped T + SPAWN_LEAD_TICKS and the host
-- holds its own copy too, so both sides insert it together despite small lag.
M.SPAWN_LEAD_TICKS = 2

-- Host-tick stamps (host_state `ht`, gold/lives `tick`) are trusted within
-- [now - BEHIND, now + AHEAD]; otherwise they apply on arrival and count as bad.
M.VALUE_TICK_AHEAD = 9000  -- 1500 net ticks, 2.5 min of host lead: the same cap as
                           -- combat_events K_ABS_AHEAD and sync_check's history
M.VALUE_TICK_BEHIND = 900  -- 150 net ticks, 15 s: the client never leads the host by that much
-- Per-kind hold caps; when full, a new value applies on arrival without moving
-- the newest-applied mark. host_state: one per 150 ms, so 160 covers 24 s.
M.MAX_HELD_STATES = 160
-- gold/lives corrections: one per host tick with a gold change (a few per
-- second in a wave), small tables; 512 covers well over a minute of lead.
M.MAX_HELD_VALUES = 512
-- target_sync bodies: 20/s, so 600 covers 30 s of lead; one body per stamp.
M.MAX_HELD_TARGETS = 600
-- A replaced held body's oc chase starts move ahead of the newer body's, up
-- to this many (target_sync.MAX_OWNED_ENTRIES, the most the client reads per
-- body); the rest count as oc_cut.
M.MAX_HELD_CHASES = 64
-- A target_sync stamp is trusted only up to the newest host tick seen in the
-- host's tick_cmds ((net tick + 1) * NET_TICK_INTERVAL, lockstep._host_net_tick)
-- plus this margin, and never past VALUE_TICK_AHEAD. The scan is read up to a
-- net tick after the last boundary sent, and one frame can run several ticks.
-- 60 ticks = 10 net ticks, as combat_events K_HOST_MARGIN.
M.TARGET_TICK_MARGIN = 60
M.VALUE_STATS_EVERY = 600  -- client ticks between [VALUE_TICK] stats lines (10 s)

-- Client ID offset: local entities (FX, projectiles) use IDs starting at this offset
-- so they never collide with host-assigned enemy IDs
M.CLIENT_ID_OFFSET = 100000

--------------------------------------------------------------------------------
-- State
--------------------------------------------------------------------------------

M.enabled = false
M.is_host = false
M.lockstep = nil

-- Simulation hook
M._simulation_hooked = false
M._original_queue_insert = nil

-- Pending spawn events (host → clients)
M._pending_spawns = {}
-- Host: pending summon data -> its entity, while the owner is still unset
-- at capture; weak keys, renewed at each flush.
M._spawn_src = setmetatable({}, {__mode = "k"})
M._pending_corrections = {}
M._last_correction_send = 0

-- Client: host spawns received but not yet due (stamp > local store.tick).
-- Array in arrival order. Cleared on init/reset and when the store changes.
M._held_spawns = {}
M._held_store = nil
M._held_last_tick = nil  -- {tick, restarts} the hold last saw (restart check)
-- Client: host spawns that came while no local level was up (map, loading, a
-- game switch); given to apply_spawns at init, cleared at reset.
M._prelevel_spawns = {}
M._prelevel_dropped = 0
M._do_tick_errors = 0
M._spawn_tick_stats = {on_time = 0, late = 0, max_late = 0, held = 0, overflow = 0,
  walked = 0, walk_nodes = 0, walk_skipped = 0}

-- Client: stamped host values not yet due. Cleared on init/reset,
-- when the store changes and when store.tick goes back (game:restart()).
-- Each queue: buckets [stamp] = {entries in arrival order}, n entries, upto =
-- last client tick whose bucket was released.
M._held_values = {buckets = {}, n = 0, upto = nil}  -- gold/lives corrections
M._held_states = {buckets = {}, n = 0, upto = nil}  -- host_state snapshots
M._held_targets = {buckets = {}, n = 0, upto = nil} -- target_sync bodies
M._values_store = nil
M._values_last_tick = nil      -- client store.tick last seen by the hold
M._value_rank = {}             -- [kind] = rank of the newest gold / lives value applied
M._state_tick = nil            -- stamp of the newest host_state applied
M._state_hold_used = false     -- host_state goes through M.hold_host_state
M._value_stats = nil
M._target_stats = nil          -- the same counters for target_sync bodies ([TARGET_TICK])
M._value_stats_next = 0
M._value_bad_logged = {}       -- [kind] = bad-stamp lines logged
-- Host: gold at the end of the last tick a gold correction was queued for.
M._host_gold_sent = nil
M._host_lives_sent = nil       -- host: lives of the last lives correction queued
-- Host: gold at the end of tick _host_tick_gold_at (what hash T sees), sent in
-- host_state instead of a between-tick read.
M._host_tick_gold = nil
M._host_tick_gold_at = nil

-- Signal hooks
M._signals_hooked = false

-- HP tracking (host-side): last known HP per entity for change detection
M._last_hp = {}  -- {[entity_id] = last_hp_value}
M.HP_SCAN_INTERVAL = 0.15  -- Scan every 150ms
M._last_hp_scan = 0

-- Stats
M._spawns_sent = 0
M._spawns_received = 0
M._spawns_blocked = 0
M.SPAWN_BLOCK_LOG_MAX = 100   -- [DIAG:SPAWN_BLOCK] info lines per level entry, then debug
M._spawn_block_log_n = 0      -- re-armed in init only
M._id_refused = 0             -- host_spawns ids refused; init only
M._id_moved = 0               -- own cosmetics moved off a host id; init only
M._bad_scripts = 0            -- client main_script remove/queue/dequeue throws
M._id_replaced = 0            -- same-template copies removed before an overwrite
-- [DIAG:FLUSH_SPAWNS] can fire every update: info for the first FLUSH_LOG_INFO_MAX per level entry, then debug.
M.FLUSH_LOG_INFO_MAX = 5
M._flush_log_n = 0            -- re-armed in init
M._corrections_sent = 0
M._corrections_applied = 0
M._bad_corrections = 0             -- corrections dropped for a bad hp / gold / lives
M.BAD_CORRECTION_LOG_MAX = 3       -- of those, logged per level
M._bad_spawns = 0                  -- host_spawns entries dropped for a bad field
M._bad_inserts = 0                 -- host-built entities whose insert threw
M._unhooked_drops = 0              -- client copies dropped, insert hook off
M._info_fallbacks = 0              -- host copies whose info.fn failed
-- Gold and lives from the host: finite and within +-HOST_VALUE_MAX
-- (shared gold can go below zero).
M.HOST_VALUE_MAX = 10000000
M.MAX_TEMPLATE_LEN = 64

-- Diagnostics: entity lifecycle tracking
M._diag_entity_creations = 0       -- Total entities created through hook
M._diag_local_creations = 0        -- Local entities allowed through
M._diag_synced_creations_host = 0  -- Synced entities created on host
M._diag_id_collisions = 0          -- ID collisions in apply_spawns
M._diag_last_positions = {}        -- {[entity_id] = {x=, y=, template=, tick=}} for frozen detection
M._diag_frozen_entities = {}       -- Entities that haven't moved in 2+ scans
M._diag_wait_logged = {}           -- ids whose FROZEN wait trace went at info
M._diag_last_census_time = 0
M._diag_last_frozen_scan = 0
M.DIAG_CENSUS_INTERVAL = 3.0       -- Entity census every 3 seconds
M.DIAG_FROZEN_INTERVAL = 2.0       -- Frozen scan every 2 seconds
M._diag_pending_verify = {}        -- {[id] = {template=, tick=}} entities to verify on next census

-- Client ID offset state
M._client_id_offset_applied = false

-- Target sync state (host sends all targeting data to keep clients converged)
M._last_target_sync_send = 0

-- Client diagnostic forwarding: client sends census to host every 3s
M._last_diag_forward = 0
M.DIAG_FORWARD_INTERVAL = 3.0

--------------------------------------------------------------------------------
-- Helpers
--------------------------------------------------------------------------------

-- Check if entity is a synced enemy (host-authoritative spawning).
-- ONLY wave-spawned enemies with nav_path need host sync.
-- Everything else (towers, heroes, soldiers, projectiles, FX, modifiers,
-- power controllers, reinforcements) is LOCAL — each client handles them.
local function is_synced_entity_by_components(entity)
  if not entity then return false end
  -- Must have nav_path (walking enemy) AND health (can be damaged)
  -- AND NOT be a hero, tower, or soldier (those are handled separately)
  if not entity.nav_path then return false end
  if not entity.health then return false end
  if entity.hero then return false end
  if entity.tower then return false end
  if entity.soldier then return false end
  if entity.reinforcement then return false end
  local template = entity.template_name or ""
  if template:sub(1, 5) == "hero_" then return false end
  if template:sub(1, 6) == "tower_" then return false end
  if template:sub(1, 3) == "re_" then return false end
  -- A shop item is never a host-synced enemy, whatever components a port gives it.
  if entity.user_item or template:sub(1, 9) == "user_item" then return false end
  return true
end

-- KRO L03 river objects: each side's controller rolls its own, so the host's go
-- out as host spawns and the client's are never inserted. Value = its falls.
M.RIVER_OBJECTS = {
  decal_river_object_hobbit = 2, decal_river_object_barrel = 1,
  decal_river_object_chest = 1, decal_river_object_wilson = 1,
  decal_river_object_submarine = 1,
}
-- Honest river objects: KRO level 3, path 5 / subpath 1 only. goal_line calls
-- P:get_end_node unprotected, so a copy elsewhere would throw in do_tick.
M.RIVER_GAME, M.RIVER_LEVEL = "kr3", 3
M.RIVER_PI, M.RIVER_SPI = 5, 1
M._river_refused = 0
M.RIVER_LOG_MAX = 20   -- [RIVER] info lines per level entry, then debug
M._river_log_n = 0

-- A river object as its template makes it: one of the names, on a path, no
-- health (so never an enemy, a bullet, a modifier, an aura or a tower).
function M.river_object(entity)
  return type(entity) == "table" and M.RIVER_OBJECTS[entity.template_name] ~= nil
    and entity.nav_path ~= nil and entity.health == nil and entity.bullet == nil
    and entity.modifier == nil and entity.aura == nil and entity.tower == nil
end

-- Client: why a host river object entry can't go in here, or nil.
function M.river_spawn_refused(data, store)
  local ok, gp = pcall(require, "mod.coop.game_profile")
  local game = ok and type(gp) == "table" and type(gp.game) == "function" and gp.game() or nil
  if game ~= M.RIVER_GAME then return "not Origins" end
  if type(store) ~= "table" or store.level_idx ~= M.RIVER_LEVEL then return "not level 3" end
  local nav = data.nav
  if type(nav) ~= "table" then return "no nav" end
  if nav.pi ~= M.RIVER_PI or nav.spi ~= M.RIVER_SPI then return "not path 5/1" end
  local P = package.loaded["path_db"]
  local paths = type(P) == "table" and rawget(P, "paths")
  local falls = M.RIVER_OBJECTS[data.template] or 0
  for k = 0, falls do
    local path = type(paths) == "table" and paths[nav.pi + k]
    if type(path) ~= "table" or type(path[nav.spi]) ~= "table" then
      return "no path " .. (nav.pi + k)
    end
  end
  return nil
end

function M.river_log(fmt, ...)
  M._river_log_n = M._river_log_n + 1
  local write = M._river_log_n <= M.RIVER_LOG_MAX and log.info or log.debug
  write(fmt, ...)
end

-- Template-name-only version for the state snapshot (no entity reference)
local function is_synced_entity(template_name)
  if not template_name then return false end
  -- Quick reject for known local prefixes
  if template_name:sub(1, 5) == "hero_" then return false end
  if template_name:sub(1, 6) == "tower_" then return false end
  if template_name:sub(1, 3) == "re_" then return false end
  if template_name:sub(1, 3) == "fx_" then return false end
  if template_name:sub(1, 6) == "decal_" then return false end
  if template_name:sub(1, 4) == "mod_" then return false end
  if template_name:sub(1, 4) == "pop_" then return false end
  -- Shop items (user_item_freeze is a bullet, dynamite a bomb) are local.
  if template_name:sub(1, 9) == "user_item" then return false end
  -- Everything else is potentially synced (enemies)
  return true
end

-- Current game tick of a simulation (the store.tick the state hash uses).
local function sim_tick(simulation)
  local store = simulation and simulation.store
  if not store and M.lockstep then store = M.lockstep.store end
  return store and store.tick or 0
end

-- A host lifespan.duration for a host_spawns copy: finite seconds in
-- (0, MAX_LIFESPAN_S].
M.MAX_LIFESPAN_S = 600
-- A summon's insert-time node offset: KRF sand warriors roll math.random(3, 6).
M.NODE_OFF_MIN, M.NODE_OFF_MAX = 3, 6
-- Fields a level or spawner sets on an enemy before its queue_insert that its
-- copy's script reads, by template. Random ones (`mr`, `ic`) are rolled by the
-- host at capture and pinned so both sides' inserts and updates agree.
M.COPY_LEVEL_FIELDS = {
  eb_gorilla = {tp = true},
  enemy_headless_horseman = {csl = true},
  hero_durax_clone = {cld = true, cxp = true},
  enemy_sniper = {mr = true},
  enemy_hunter = {mr = true},                    -- kr2 game_templates :10140
  enemy_ettin = {ic = true},                     -- kr3 game_templates :11208
  enemy_ogre_magi_custody_ettin = {ic = true},   -- :13106, RT of the ettin
  enemy_sheep_ground = {ms = true, lc = true},   -- kr1 GT:5187
  enemy_sheep_fly = {ms = true, lc = true},      -- kr1 GT:5211
}
-- `ms`/`lc`: the KR1 polymorph sheep's speed and lives cost, set after create.
-- An honest speed is at most 2.5 x the template's.
M.COPY_SPEED_X = 4         -- `ms` at most this x the copy's own template speed
M.MAX_LIVES_COST = 100     -- `lc`: whole, 0..this (kr1 templates have 1..20)
M.MAX_INSANE_COOLDOWN_S = 120   -- an `ic` bound, s (the template's 12..22)
-- `mr` for a range its insert rolls with no range_var: the host rolls it at
-- capture and pin_insert_range restores it after each side's insert.
M.INSERT_RANGE_ROLLS = {enemy_hunter = {-70, 30}}
-- `ul`: a unit level its maker sets between create and queue, read by the
-- copy's insert (e.g. sand warrior hp_max). Honest writers use 1..3.
M.MAX_UNIT_LEVEL = 3
-- A level point (`tp`, `fw`): each coordinate finite, |v| at most this.
M.MAX_LEVEL_COORD = 4096

-- A hero's level and skill levels for its client copy: only level_up(initial)
-- writes skill template values. KR1-style heroes follow host_state instead.
M.MAX_HERO_LEVEL = 10           -- GS.hero_xp_thresholds: levels 1..10
M.MAX_HERO_SKILLS = 8           -- KRO/KRF heroes have 5 (4 and the ultimate)
M.MAX_SKILL_LEVEL = 3           -- every skill in all three games, ultimates too
M.MAX_SKILL_NAME = 32
-- A copy's own switches its level_up(initial) turns on: put
-- back after its insert, so the client never fights; only template values,
-- stats, sprites and ultimate data change. Items of these lists, and
-- top-level components with a `disabled` field (springsap, teleport...).
M.SWITCH_LISTS = {{"timed_attacks", "list"}, {"melee", "attacks"}, {"ranged", "attacks"}}
-- burrow: KRF crab's move mode (speed and anims only, no damage); held off,
-- the copy walked at its plain speed behind the host's.
M.SWITCH_KEEP = {render = true, tween = true, ui = true, health_bar = true, burrow = true}
-- A kept switch whose branch also gives skill xp: the copy's skill gives 0,
-- the host's xp comes in host_state.
M.SWITCH_KEEP_NO_XP = {burrow = "burrow"}
M.SWITCH_CHANCES = {"dodge", "revive"}   -- their `chance` too
M._hero_levels_logged = {}      -- template -> true: [HERO_LEVELS] once per level
M._hero_rebal_logged = {}       -- template -> true: [HERO_REBAL] once per level
-- A host hero's rebalance lobby size (`rbn`, entity._mp_rebal_n): 2..6, as
-- rebal_scaling.clamp_n gives it (1 never scales, so it is never sent).
M.HERO_REBAL_N_MIN, M.HERO_REBAL_N_MAX = 2, 6
M._level_fields_logged = {}     -- template -> true: [LEVEL_FIELDS] info once per level

-- True for a KR1-style hero (a skill with xp_level_steps, kr1
-- game_templates): its copy climbs from host_state instead. Keyed on the
-- hero, not the running game; no KRF or
-- KRO template sets xp_level_steps. A hero with no skills: only in KR1.
local function kr1_levels(entity)
  local sk = type(entity) == "table" and type(entity.hero) == "table" and entity.hero.skills
  if type(sk) ~= "table" then
    local ok, gp = pcall(require, "mod.coop.game_profile")
    return ok and type(gp) == "table" and type(gp.is_kr1) == "function"
      and gp.is_kr1() == true
  end
  for _, s in pairs(sk) do
    if type(s) == "table" and type(s.xp_level_steps) == "table" then return true end
  end
  return false
end

-- Client: save a hero copy's switches and put them back right after its
-- insert (main_script.insert, which runs its level_up with `initial`).
local function hold_switches(entity)
  local ms = entity.main_script
  if type(ms) ~= "table" or type(ms.insert) ~= "function" then return end
  local saved = {}
  local function keep(t, f)
    if type(t) == "table" then saved[#saved + 1] = {t = t, f = f, v = t[f]} end
  end
  for _, p in ipairs(M.SWITCH_LISTS) do
    local c = entity[p[1]]
    local list = type(c) == "table" and c[p[2]]
    if type(list) == "table" then
      for _, a in ipairs(list) do keep(a, "disabled") end
    end
  end
  for k, v in pairs(entity) do
    if type(v) == "table" and not M.SWITCH_KEEP[k] and v.disabled ~= nil then
      keep(v, "disabled")
    end
  end
  for _, k in ipairs(M.SWITCH_CHANCES) do keep(entity[k], "chance") end
  local orig = ms.insert
  ms.insert = function(this, store)
    ms.insert = orig
    local r = orig(this, store)
    for _, s in ipairs(saved) do s.t[s.f] = s.v end
    local he = type(this.hero) == "table" and this.hero.skills or nil
    for comp, skill in pairs(M.SWITCH_KEEP_NO_XP) do
      local sk = type(he) == "table" and type(this[comp]) == "table" and he[skill] or nil
      if type(sk) == "table" then sk.xp_gain, sk.xp_gain_factor = nil, 0 end
    end
    return r
  end
end

--------------------------------------------------------------------------------
-- A KR1 hero's bought build on its client copy
--
-- The host sends its five kr1_apply ranks as `kr1b`; the client applies them
-- before the copy's insert so ranks, level_stats and respawn time match.
-- M fields, not locals: the main chunk is near Lua's 200-locals limit.
--------------------------------------------------------------------------------
M.KR1_BUILD_RANKS = 5          -- two signatures and three traits
M.KR1_BUILD_RANK_MAX = 3       -- hero_save.KR1_RANK_MAX

function M.hero_save_mod()
  local ok, hs = pcall(require, "mod.coop.hero_save")
  if ok and type(hs) == "table" and type(hs.KR1_SIGNATURES) == "table"
      and type(hs.KR1_TRAITS) == "table" and type(hs.kr1_apply) == "function" then
    return hs
  end
  return nil
end

-- KR1 hero t's five rank keys in hr_order, or nil (not a KR1 hero).
function M.kr1_rank_keys(hs, t)
  local sig = type(t) == "string" and hs.KR1_SIGNATURES[t] or nil
  if type(sig) ~= "table" then return nil end
  local keys = {sig[1], sig[2]}
  for _, k in ipairs(hs.KR1_TRAITS) do keys[#keys + 1] = k end
  return #keys == M.KR1_BUILD_RANKS and keys or nil
end

-- Host: e's applied build as {rank, ...} in that order, or nil for none.
function M.kr1_build_ranks(e)
  local b = type(e) == "table" and e._mp_kr1_build or nil
  local hs = type(b) == "table" and type(b.ranks) == "table" and M.hero_save_mod() or nil
  local keys = hs and M.kr1_rank_keys(hs, e.template_name) or nil
  if not keys then return nil end
  local out = {}
  for i, k in ipairs(keys) do out[i] = tonumber(b.ranks[k]) or 0 end
  return out
end

-- Client: a host kr1b is exactly KR1_BUILD_RANKS whole ranks 0..RANK_MAX at
-- indexes 1..n, nothing else.
function M.kr1_ranks_ok(r)
  if type(r) ~= "table" then return false end
  local n = 0
  for i, v in pairs(r) do
    n = n + 1
    if type(i) ~= "number" or i < 1 or i > M.KR1_BUILD_RANKS or i ~= math.floor(i) then
      return false
    end
    -- NaN fails v == floor(v); inf fails the max.
    if type(v) ~= "number" or v ~= math.floor(v) or v < 0 or v > M.KR1_BUILD_RANK_MAX then
      return false
    end
  end
  return n == M.KR1_BUILD_RANKS
end

-- Client: the host's build onto hero copy entity before its insert. Its
-- skill switches are held as the climb holds them (copies never fight).
-- Returns the [HERO_LEVELS] text: the ranks, "-" (none sent) or why not.
function M.apply_kr1_build(entity, data)
  if data.kr1b == nil then return "-" end
  local hs = M.hero_save_mod()
  if not hs then return "no hero_save" end
  local keys = M.kr1_rank_keys(hs, data.template)
  if not keys or entity.template_name ~= data.template then return "not a kr1 hero" end
  local b = {hero = data.template, level = tonumber(entity.hero.level) or 1, ranks = {}}
  for i, k in ipairs(keys) do b.ranks[k] = data.kr1b[i] end
  hold_switches(entity)
  local ok, applied = pcall(hs.kr1_apply, entity, b)
  if not ok then
    log.error("[HERO_LEVELS] kr1 build on copy id=%s %s failed: %s", tostring(data.id),
      tostring(data.template), tostring(applied))
    return "error"
  end
  return applied and table.concat(data.kr1b, ",") or "not applied"
end

-- Client: a hero copy the host's rebalance scaled (`rbn`) gets the same
-- rebal.on_hero_spawn before its insert, so its hp_max and regen match the
-- host's. No `rbn`: the copy stays as made; a different result is logged.
function M.rebal_hero_copy(entity, data)
  if data.rbn == nil or type(entity.hero) ~= "table" then return "-" end
  local ok, rebal = pcall(require, "mod.coop.rebal")
  if ok and type(rebal) == "table" and type(rebal.on_hero_spawn) == "function" then
    pcall(rebal.on_hero_spawn, entity)
  end
  local got = entity._mp_rebal_n
  if got ~= data.rbn then
    log.error("[HERO_REBAL] client copy id=%s %s host n=%s, this side n=%s",
      tostring(data.id), tostring(data.template), tostring(data.rbn), tostring(got))
    return "mismatch"
  end
  return "n=" .. tostring(got)
end

--------------------------------------------------------------------------------
-- Hero selfdestruct verdicts
--
-- The copy's `selfdestruct.disabled` follows its own position, so the host
-- decides: host_state carries `sd` once its death routine starts. A dead copy
-- waits for it (at most SD_WAIT_MAX_TICKS) and its routine reads the verdict.
--------------------------------------------------------------------------------

M.SD_WAIT_MAX_TICKS = 60   -- a copy waits at most 1 s for the host's verdict
M._sd_stats = {sent = 0, set = 0, used = 0, own = 0, held = 0}
-- Deaths that skip the selfdestruct branch even when it is on (EAT, HOST,
-- DISINTEGRATE_BOSS), sent as `sdt`; `sd` stays `not disabled`, since the
-- phoenix's egg and respawn point follow `disabled` alone.
M.SD_SKIP_DAMAGE_TYPES = 4096 + 8192 + 16384

-- Host: the skip types of a hero's death, or nil (none, or no sd sent).
-- A dead hero keeps last_damage_types (all/systems.lua:1191).
function M.selfdestruct_skip_sent(entity)
  if M.selfdestruct_sent(entity) == nil then return nil end
  local v = tonumber(entity.health.last_damage_types)
  if v == nil or v ~= v then return nil end
  local skip = bit.band(v, M.SD_SKIP_DAMAGE_TYPES)
  return skip ~= 0 and skip or nil
end

-- Host: the verdict for a hero entry, or nil (alive, no selfdestruct, or its
-- routine has not started yet).
function M.selfdestruct_sent(entity)
  local sd, h, ui = entity.selfdestruct, entity.health, entity.ui
  if type(sd) ~= "table" or type(h) ~= "table" or not h.dead then
    entity._mp_sd_logged = nil
    return nil
  end
  if type(ui) ~= "table" or ui.can_click ~= false then return nil end
  local on = not sd.disabled
  if not entity._mp_sd_logged then   -- one line per death
    entity._mp_sd_logged = true
    M._sd_stats.sent = M._sd_stats.sent + 1
    log.info("[SELFDESTRUCT] host %s death sd=%s dt=%s tick=%s", tostring(entity.template_name),
      tostring(on), tostring(h.last_damage_types),
      tostring(M.lockstep and M.lockstep.store and M.lockstep.store.tick))
  end
  return on
end

-- True once a copy's death routine has started (its first write).
local function sd_routine_started(e)
  return type(e.ui) == "table" and e.ui.can_click == false
end

-- Reads of `disabled` give the host's verdict; the copy's own writes are kept
-- aside and put back after the resume.
M.SD_META = {
  __index = function(t, k)
    if k == "disabled" then return (not rawget(t, "_mp_on")) or nil end
    return nil
  end,
  __newindex = function(t, k, v)
    if k == "disabled" then rawset(t, "_mp_own", v) else rawset(t, k, v) end
  end,
}

-- Client: the host's verdict for a hero copy (command_exec host_state
-- apply). Only a boolean, only for a dead copy whose routine hasn't started.
-- `sdt`: the host death's skip types, or-ed into the copy's
-- last_damage_types so its routine skips selfdestruct as the host's did;
-- only a whole number made of SD_SKIP_DAMAGE_TYPES bits, else ignored.
function M.selfdestruct_verdict(e, sd, sdt)
  if M.is_host or type(sd) ~= "boolean" or type(e) ~= "table" then return false end
  if type(e.selfdestruct) ~= "table" or type(e.health) ~= "table" or not e.health.dead
      or sd_routine_started(e) then
    return false
  end
  if e._mp_sd_on == nil then M._sd_stats.set = M._sd_stats.set + 1 end
  e._mp_sd_on = sd
  -- band() equal to itself refuses fractions, negatives, NaN, inf, other bits
  if type(sdt) == "number" and bit.band(sdt, M.SD_SKIP_DAMAGE_TYPES) == sdt then
    local h = e.health
    h.last_damage_types = bit.bor(tonumber(h.last_damage_types) or 0, sdt)
  end
  return true
end

-- Client, before a hero copy's main_script resume: true = skip this resume
-- (dead, no verdict yet, under the wait cap). With a verdict, the resume
-- reads it.
function M.selfdestruct_before(e)
  local sd, h = e.selfdestruct, e.health
  if M.is_host or type(sd) ~= "table" or type(h) ~= "table" or not h.dead
      or sd_routine_started(e) then
    return false
  end
  if e._mp_sd_on == nil then
    local n = (e._mp_sd_wait or 0) + 1
    e._mp_sd_wait = n
    if n <= M.SD_WAIT_MAX_TICKS then
      if n == 1 then M._sd_stats.held = M._sd_stats.held + 1 end
      return true
    end
    if n == M.SD_WAIT_MAX_TICKS + 1 then
      M._sd_stats.own = M._sd_stats.own + 1
      log.info("[SELFDESTRUCT] %s: no host verdict in %d ticks, own branch",
        tostring(e.template_name), M.SD_WAIT_MAX_TICKS)
    end
    return false
  end
  if getmetatable(sd) == nil then
    local own = rawget(sd, "disabled")
    rawset(sd, "disabled", nil)
    rawset(sd, "_mp_own", own)
    rawset(sd, "_mp_on", e._mp_sd_on)
    setmetatable(sd, M.SD_META)
  end
  return false
end

-- Client, after that resume: the copy's own `disabled` back; the verdict is
-- used up once its routine has started.
function M.selfdestruct_after(e)
  local sd = e.selfdestruct
  if type(sd) ~= "table" then return end
  if getmetatable(sd) == M.SD_META then
    local own = rawget(sd, "_mp_own")
    setmetatable(sd, nil)
    rawset(sd, "_mp_own", nil)
    rawset(sd, "_mp_on", nil)
    sd.disabled = own
  end
  if sd_routine_started(e) or not (type(e.health) == "table" and e.health.dead) then
    if e._mp_sd_on ~= nil then
      M._sd_stats.used = M._sd_stats.used + 1   -- one line per death
      log.info("[SELFDESTRUCT] client %s copy used host sd=%s after %d held ticks",
        tostring(e.template_name), tostring(e._mp_sd_on), e._mp_sd_wait or 0)
    end
    e._mp_sd_on, e._mp_sd_wait = nil, nil
  end
end

local function lifespan_ok(v)
  return type(v) == "number" and v == v and v > 0 and v <= M.MAX_LIFESPAN_S
end

-- A coordinate of a level point: NaN fails both compares.
local function coord_ok(v)
  return type(v) == "number" and v >= -M.MAX_LEVEL_COORD and v <= M.MAX_LEVEL_COORD
end

-- A hero's xp (`cxp`): 0..HOST_VALUE_MAX, as command_exec checks host_state
-- xp. NaN and inf fail a compare.
local function xp_ok(v)
  return type(v) == "number" and v >= 0 and v <= M.HOST_VALUE_MAX
end

-- An ettin's insane cooldown (`ic`): NaN and inf fail a compare.
local function cooldown_ok(v)
  return type(v) == "number" and v > 0 and v <= M.MAX_INSANE_COOLDOWN_S
end

-- A sheep's speed (`ms`), px/s: above 0 and at most the level
-- coordinate bound; NaN and inf fail a compare. The copy then checks its own
-- template's (COPY_SPEED_X).
function M.copy_speed_ok(v)
  return type(v) == "number" and v > 0 and v <= M.MAX_LEVEL_COORD
end

-- A sheep's lives cost (`lc`): whole, 0..MAX_LIVES_COST.
function M.lives_cost_ok(v)
  return type(v) == "number" and v == math.floor(v) and v >= 0 and v <= M.MAX_LIVES_COST
end

-- A unit level (`ul`): whole, 1..MAX_UNIT_LEVEL (0 is the
-- template's and never sent); NaN and inf fail.
function M.unit_level_ok(v)
  return type(v) == "number" and v == math.floor(v) and v >= 1 and v <= M.MAX_UNIT_LEVEL
end

-- Host: the level-set fields of COPY_LEVEL_FIELDS[template] that pass the
-- client's checks, into `data`.
local function add_level_fields(entity, data)
  local want = M.COPY_LEVEL_FIELDS[entity.template_name]
  if not want then return end
  local l, r = entity.tower_pos_left, entity.tower_pos_right
  if want.tp and type(l) == "table" and type(r) == "table" and coord_ok(l.x)
      and coord_ok(l.y) and coord_ok(r.x) and coord_ok(r.y) then
    data.tp = {lx = l.x, ly = l.y, rx = r.x, ry = r.y}
  end
  local cs = entity.custom_spawn_data
  if want.csl and type(cs) == "table" and lifespan_ok(cs.lifespan) then
    data.csl = cs.lifespan
  end
  local cl = entity.clone
  if want.cld and type(cl) == "table" and lifespan_ok(cl.duration) then
    data.cld = cl.duration
  end
  local he = entity.hero
  if want.cxp and type(he) == "table" and xp_ok(he.xp) then data.cxp = he.xp end
  -- The sniper's range roll, made here with the game's own range (its
  -- insert then adds math.random(-0, 0)); a second capture rolls no more.
  local a = want.mr and type(entity.ranged) == "table" and type(entity.ranged.attacks) == "table"
    and entity.ranged.attacks[1] or nil
  if type(a) == "table" and coord_ok(a.max_range) then
    local rv = a.range_var
    if type(rv) == "number" and rv == math.floor(rv) and rv > 0 and rv <= M.MAX_LEVEL_COORD then
      a.max_range = a.max_range + math.random(-rv, rv)
      a.range_var = 0
    end
    if a.range_var == 0 and a.max_range > 0 and coord_ok(a.max_range) then
      data.mr = a.max_range
    end
  end
  -- The hunter's insert roll, made here; a second capture rolls no more.
  local roll = type(a) == "table" and M.INSERT_RANGE_ROLLS[entity.template_name]
  if roll and coord_ok(a.max_range) then
    local mr = entity._mp_mr or a.max_range + math.random(roll[1], roll[2]) / 2
    if coord_ok(mr) and mr > 0 then entity._mp_mr, data.mr = mr, mr end
  end
  if data.mr ~= nil then   -- the level line's sent count
    local st = M._raise
    st.mr, st.mr_sum = st.mr + 1, st.mr_sum + data.mr
  end
  -- The ettin's roll, made here (or the one its update made, if it
  -- ran first) and pinned, so its update rolls math.random(c, c) = c.
  local ins = want.ic and type(entity.insane) == "table" and entity.insane or nil
  if ins then
    local c = ins.cooldown
    if not cooldown_ok(c) and cooldown_ok(ins.cooldown_min) and cooldown_ok(ins.cooldown_max)
        and ins.cooldown_min <= ins.cooldown_max then
      c = math.random(ins.cooldown_min, ins.cooldown_max)
    end
    if cooldown_ok(c) then
      ins.cooldown_min, ins.cooldown_max = c, c
      data.ic = c
    end
  end
  -- The sheep's speed and lives cost its polymorph set.
  local mo = want.ms and type(entity.motion) == "table" and entity.motion or nil
  if mo and M.copy_speed_ok(mo.max_speed) then data.ms = mo.max_speed end
  local en = want.lc and type(entity.enemy) == "table" and entity.enemy or nil
  if en and M.lives_cost_ok(en.lives_cost) then data.lc = en.lives_cost end
end

-- Client: the level-set fields of a host_spawns entry are for its template
-- and in range. One bad field drops the entry.
local function level_fields_ok(data)
  if data.tp == nil and data.fw == nil and data.csl == nil and data.cld == nil
      and data.cxp == nil and data.mr == nil and data.ic == nil
      and data.ms == nil and data.lc == nil then
    return true
  end
  local want = M.COPY_LEVEL_FIELDS[data.template] or {}
  local tp, fw = data.tp, data.fw
  if tp ~= nil and not (want.tp and type(tp) == "table" and coord_ok(tp.lx)
      and coord_ok(tp.ly) and coord_ok(tp.rx) and coord_ok(tp.ry)) then
    return false
  end
  -- A waypoint for any template (the copy's apply decides).
  if fw ~= nil and not (type(fw) == "table" and coord_ok(fw.x) and coord_ok(fw.y)) then
    return false
  end
  if data.cld ~= nil and not (want.cld == true and lifespan_ok(data.cld)) then
    return false
  end
  if data.cxp ~= nil and not (want.cxp == true and xp_ok(data.cxp)) then
    return false
  end
  -- A range above 0 (each copy checks it against its own roll range).
  if data.mr ~= nil and not (want.mr == true and coord_ok(data.mr) and data.mr > 0) then
    return false
  end
  if data.ic ~= nil and not (want.ic == true and cooldown_ok(data.ic)) then
    return false
  end
  if data.ms ~= nil and not (want.ms == true and M.copy_speed_ok(data.ms)) then
    return false
  end
  if data.lc ~= nil and not (want.lc == true and M.lives_cost_ok(data.lc)) then
    return false
  end
  return data.csl == nil or (want.csl == true and lifespan_ok(data.csl))
end

-- Client: a sheep copy takes the host's speed, once, before its
-- insert (so before its first walk), when at most COPY_SPEED_X x its own
-- template's; else it keeps that (`own`). Its lives cost likewise. Returns
-- the two log words.
function M.apply_sheep_fields(entity, data)
  local ms, lc = "-", "-"
  local mo = entity.motion
  if data.ms ~= nil then
    ms = "own"
    if type(mo) == "table" and type(mo.max_speed) == "number" and mo.max_speed > 0
        and data.ms <= mo.max_speed * M.COPY_SPEED_X then
      mo.max_speed = data.ms
      ms = string.format("%.1f", data.ms)
    end
  end
  if data.lc ~= nil then
    lc = "own"
    if type(entity.enemy) == "table" then
      entity.enemy.lives_cost = data.lc
      lc = tostring(data.lc)
    end
  end
  return ms, lc
end

local function hero_level_ok(v)
  return type(v) == "number" and v == math.floor(v) and v >= 1 and v <= M.MAX_HERO_LEVEL
end

local function skill_level_ok(v)
  return type(v) == "number" and v == math.floor(v) and v >= 0 and v <= M.MAX_SKILL_LEVEL
end

-- Host: {name = level} of a hero's skills and its level, or nil, nil.
local function hero_levels(entity)
  local he = type(entity) == "table" and entity.hero
  if type(he) ~= "table" then return nil, nil end
  local hsk, n = {}, 0
  if type(he.skills) == "table" then
    for name, s in pairs(he.skills) do
      if type(name) == "string" and #name <= M.MAX_SKILL_NAME and type(s) == "table"
          and skill_level_ok(s.level) and n < M.MAX_HERO_SKILLS then
        hsk[name] = s.level
        n = n + 1
      end
    end
  end
  return n > 0 and hsk or nil, hero_level_ok(he.level) and he.level or nil
end

-- Client: a host hsk table: at most MAX_HERO_SKILLS names, each a plain
-- identifier, each level whole 0..MAX_SKILL_LEVEL.
local function hero_skills_ok(hsk)
  if type(hsk) ~= "table" then return false end
  local n = 0
  for name, lv in pairs(hsk) do
    n = n + 1
    if n > M.MAX_HERO_SKILLS or type(name) ~= "string" or #name > M.MAX_SKILL_NAME
        or not name:match("^[%a_][%w_]*$") or not skill_level_ok(lv) then
      return false
    end
  end
  return true
end

-- Owner hero of a hero summon, by template: the identity a hero has on both
-- machines (some summons get their owner only after queue_insert).
local function summon_owner_name(entity)
  local owner = entity.owner
  if type(owner) == "table" and owner.hero and type(owner.template_name) == "string" then
    return owner.template_name
  end
  return nil
end

-- A spawner's stand before the walk: it sets render.sprites[1].name before
-- queue_insert and the entity plays it once before walking; only the name
-- goes (`rs`).
M.RAISE_NAMES = {raise = true, spawnClone = true}
M.MAX_RAISE_TEMPLATES = 32      -- rows of the [SPAWN_RAISE] level line, then `other`

local function new_raise_stats()
  -- mr: host ranges sent (client: taken), own = refused.
  return {by = {}, n = 0, other = 0, logged = false, mr = 0, mr_own = 0, mr_sum = 0}
end
M._raise = new_raise_stats()

-- Count one stand (`raise`) or a refused one (`refused`) for a template,
-- or a spawner waypoint (`fw`, `fw_refused`).
local function note_raise(tmpl, kind)
  if type(tmpl) ~= "string" then return end
  local st = M._raise
  local row = st.by[tmpl]
  if row == nil then
    if st.n >= M.MAX_RAISE_TEMPLATES then
      st.other = st.other + 1
      return
    end
    st.n = st.n + 1
    row = {raise = 0, refused = 0, fw = 0, fw_refused = 0}
    st.by[tmpl] = row
  end
  row[kind] = row[kind] + 1
end

-- Serialize minimal entity data for network.
-- Called at capture time, so pos/nav/hp are the state the host queued the
-- entity with, and `tick` is the host's store.tick at that moment. The client
-- recreates the same state and queues it at the same tick (see
-- M.release_due_spawns), so both sides insert it at the start of tick+1 and
-- run identical updates from there.
local function serialize_entity(entity, tick)
  local data = {
    id = entity.id,
    template = entity.template_name,
    x = entity.pos and entity.pos.x or 0,
    y = entity.pos and entity.pos.y or 0,
    tick = tick,
  }

  -- Include nav_path info for enemies (so client places them on correct path)
  if entity.nav_path then
    data.nav = {
      pi = entity.nav_path.pi,
      spi = entity.nav_path.spi,
      ni = entity.nav_path.ni,
    }
  end

  -- A path id from level data that the entity's script reads first (KRO L04
  -- decal_tree_ewok); without it the copy's pi is nil and goal_line crashes.
  local pid = entity.path_id
  if type(pid) == "number" and pid == math.floor(pid) then data.pid = pid end

  -- A home node its level set after create (KRF L15 Umbra): the copy needs it
  -- when this side's own boss comes too late to give it.
  local hn = entity.home_node
  if type(hn) == "table" then data.hn = {pi = hn.pi, spi = hn.spi, ni = hn.ni, dir = hn.dir} end

  -- Include health for entities with HP
  if entity.health then
    data.hp = entity.health.hp
    data.hp_max = entity.health.hp_max
  end

  -- Include modifier target
  if entity.modifier then
    data.mod_target = entity.modifier.target_id
  end

  -- Include nav_rally for reinforcements (rally point = where they idle)
  if entity.nav_rally then
    data.rally = {
      cx = entity.nav_rally.center and entity.nav_rally.center.x or nil,
      cy = entity.nav_rally.center and entity.nav_rally.center.y or nil,
      px = entity.nav_rally.pos and entity.nav_rally.pos.x or nil,
      py = entity.nav_rally.pos and entity.nav_rally.pos.y or nil,
    }
  end

  data.owner = summon_owner_name(entity)

  -- Lifespan: a KRF hero's initial-only level_up writes it into the summon's
  -- template, which the client's hero copy never runs.
  local ls = entity.lifespan
  if type(ls) == "table" and lifespan_ok(ls.duration) then
    data.lsd = ls.duration
  end
  add_level_fields(entity, data)
  -- The unit level its maker set before the queue (capture precedes insert).
  local un = entity.unit
  if type(un) == "table" and M.unit_level_ok(un.level) then data.ul = un.level end

  -- The spawner's stand name (never a hero's).
  local rd = type(entity.render) == "table" and entity.render
  local sp = rd and type(rd.sprites) == "table" and rd.sprites[1]
  if type(sp) == "table" and M.RAISE_NAMES[sp.name] == true and entity.hero == nil then
    data.rs = sp.name
    note_raise(entity.template_name, "raise")
  end
  -- The spawner's first waypoint (forced_waypoint), any template but a hero's:
  -- spawners place the enemy off its path and walk it there first.
  local mo = entity.motion
  local fw = type(mo) == "table" and mo.forced_waypoint
  if type(fw) == "table" and coord_ok(fw.x) and coord_ok(fw.y) and entity.hero == nil then
    data.fw = {x = fw.x, y = fw.y}
    note_raise(entity.template_name, "fw")
  end

  return data
end

-- Client: this side's own animations for stand `n` on sprite `sp`. A missing
-- one gives nil runs and the stand's wait throws; an unanimated sprite would
-- stand for good. Both are refused.
local function raise_anims_ok(sp, n)
  local A = package.loaded["klove.animation_db"] or package.loaded["animation_db"]
  if type(A) ~= "table" or type(A.has_animation) ~= "function" then return false end
  if not sp.animated or sp.animation ~= nil then return false end
  local angles = type(sp.angles) == "table" and sp.angles[n]
  local names = type(angles) == "table" and angles or {n}
  if #names == 0 then return false end
  for _, a in ipairs(names) do
    if type(a) ~= "string" then return false end
    local full = type(sp.prefix) == "string" and (sp.prefix .. "_" .. a) or a
    if A:has_animation(full) ~= true then return false end
  end
  return true
end

-- Client: with no waypoint, a stand faces P:next_entity_node and a nil node
-- throws, killing the update; nil can come one node early, so ask two ahead.
-- A copy with no nav_path faces nothing.
local function raise_next_node_ok(entity)
  local mo = entity.motion
  if type(mo) == "table" and mo.forced_waypoint ~= nil then return true end
  local P, n = package.loaded["path_db"], entity.nav_path
  if n == nil then return true end
  if type(P) ~= "table" or type(P.paths) ~= "table" or type(n) ~= "table" then return false end
  local subs = P.paths[n.pi]
  local path = type(subs) == "table" and subs[n.spi]
  local ni, dir = n.ni, n.dir
  if type(path) ~= "table" or type(ni) ~= "number" or type(dir) ~= "number" then return false end
  local pc = P.path_connections
  if dir > 0 and type(pc) == "table" and pc[n.pi] ~= nil then return true end
  return path[ni + dir] ~= nil and path[ni + 2 * dir] ~= nil
end

-- Client: the copy stands as the host's does when `rs` is listed, it is no
-- hero, the animation exists and it has a point to face; else it walks at
-- once and counts `refused`.
function M.apply_raise(entity, data)
  local rs = data.rs
  local rd = type(entity.render) == "table" and entity.render
  local sp = rd and type(rd.sprites) == "table" and rd.sprites[1]
  local ok = M.RAISE_NAMES[rs] == true and entity.hero == nil
    and type(sp) == "table" and raise_anims_ok(sp, rs) and raise_next_node_ok(entity)
  if ok then sp.name = rs end
  note_raise(data.template, ok and "raise" or "refused")
  return ok
end

--------------------------------------------------------------------------------
-- Simulation Hook
-- Intercepts queue_insert_entity to control entity spawning
--------------------------------------------------------------------------------

-- Log-safe text (it may come from the peer): at most n bytes, control
-- characters and every byte from 128 up (C1, bidi in UTF-8) replaced.
local function clip(v, n)
  return (tostring(v):sub(1, n):gsub("[%c\128-\255]", " "))
end

-- The game's insert_entity runs insert scripts with no pcall, so on a client
-- every insert is protected; a throw is rolled back as the game rejects an
-- insert (on_dequeue per system plus render's on_remove).
-- A host copy whose id this side's own entity took after it was queued is
-- refused here and dequeued the same way. True when refused.
function M.copy_over_own(sim, entity)
  local id = entity._host_spawned == true and entity.id or nil
  local store = type(sim) == "table" and sim.store or nil
  if type(id) ~= "number" or not (id >= M.CLIENT_ID_OFFSET) or type(store) ~= "table"
      or type(store.entities) ~= "table" then
    return false
  end
  local old = store.entities[id]
  if type(old) ~= "table" or old._host_spawned == true then return false end
  for _, s in ipairs(sim.systems_on_dequeue or {}) do
    pcall(s.on_dequeue, s, entity, store, true)
  end
  M._id_refused = M._id_refused + 1
  local write = M._id_refused == 1 and log.info or log.debug
  write("[SPAWN_TICK] host spawn id=%d %s refused at insert: id in use by this side's own %s "
    .. "(refused this level=%d)", id, clip(entity.template_name, 40), clip(old.template_name, 40),
    M._id_refused)
  return true
end

-- After the insert (its script rolled), the pinned range roll (`_mp_mr`)
-- goes back.
-- After a queue it is written early and again after the insert.
function M.pin_insert_range(entity)
  local mr = entity._mp_mr
  if mr == nil then return end
  local r = entity.ranged
  local a = type(r) == "table" and type(r.attacks) == "table" and r.attacks[1]
  if type(a) == "table" then a.max_range = mr end
end

-- One line per priest holy light on a soldier at its insert, on each side:
-- the halo is drawn only when mod_hps.insert takes. Hero targets not counted.
M.HOLY_LIGHT_MOD = "mod_priest_heal"
M.HOLY_LOG_MAX = 300           -- info lines per level, then debug (a cast each 6 s)
M._holy = { shown = 0, refused = 0 }   -- this level

-- Called for a HOLY_LIGHT_MOD entity only (host_entity_insert checks it).
function M.holy_light_note(sim, entity, original_fn)
  if original_fn ~= M._original_insert then return end   -- a queue, not the insert
  local store = type(sim) == "table" and sim.store or nil
  local ents = type(store) == "table" and type(store.entities) == "table" and store.entities
  local m = entity.modifier
  local t = ents and type(m) == "table" and ents[m.target_id] or nil
  if type(t) ~= "table" or type(t.soldier) ~= "table" or t.hero then return end
  local h = M._holy
  local shown = ents[entity.id] == entity
  if shown then h.shown = h.shown + 1 else h.refused = h.refused + 1 end
  local write = h.shown + h.refused <= M.HOLY_LOG_MAX and log.info or log.debug
  write("[HOLY] %s halo %s on %s tick=%s (shown=%d refused=%d this level)",
    M.is_host and "host" or "client", shown and "shown" or "refused",
    clip(t.template_name, 40), tostring(store.tick), h.shown, h.refused)
end

-- Client: the host's unit level (`ul`) onto a copy whose own is its template's
-- 0, before its insert reads it. Without a host hp, the pre-insert hp is
-- marked here and raised to the insert's hp_max after it (unit_level_insert).
M._unit_level_logged = {}   -- template -> true: [UNIT_LEVEL] info once per level
M._unit_level_info = 0      -- [UNIT_LEVEL] info lines this level
M.UNIT_LEVEL_INFO_MAX = 8   -- then debug
function M.apply_unit_level(entity, data)
  local un, word = entity.unit, "bad"
  if M.unit_level_ok(data.ul) then
    word = "own"
    if type(un) == "table" and un.level == 0 then
      un.level, entity._mp_ul, word = data.ul, data.ul, "set"
      if data.hp == nil and type(entity.health) == "table" then
        entity._mp_ul_fill = entity.health.hp
      end
    end
  end
  log.debug("[UNIT_LEVEL] client copy id=%s %s ul=%s %s", clip(data.id, 12),
    clip(data.template, 40), clip(data.ul, 12), word)
  return word
end

-- Client: a copy that took `ul`, after its own insert ran. An hp still the
-- pre-insert fill becomes the insert's hp_max, as on_insert did on the host.
-- Then the tester's line: info once per template per level, at most
-- UNIT_LEVEL_INFO_MAX a level (the insert's hp_max and hp, host's equal).
local function unit_level_insert(entity)
  local h, fill = entity.health, entity._mp_ul_fill
  entity._mp_ul_fill = nil
  if fill ~= nil and type(h) == "table" and h.hp == fill
      and type(h.hp_max) == "number" then
    h.hp = h.hp_max
  end
  local say = log.debug
  if not M._unit_level_logged[entity.template_name]
      and M._unit_level_info < M.UNIT_LEVEL_INFO_MAX then
    M._unit_level_info = M._unit_level_info + 1
    say = log.info
  end
  M._unit_level_logged[entity.template_name] = true
  say("[UNIT_LEVEL] client copy id=%s %s ul=%s in, hp_max=%s hp=%s", clip(entity.id, 12),
    clip(entity.template_name, 40), clip(entity._mp_ul, 12),
    clip(type(h) == "table" and h.hp_max, 16), clip(type(h) == "table" and h.hp, 16))
end

local function host_entity_insert(sim, entity, original_fn)
  if M.is_host then
    original_fn(sim, entity)
    if entity.template_name == M.HOLY_LIGHT_MOD then
      pcall(M.holy_light_note, sim, entity, original_fn)
    end
    return M.pin_insert_range(entity)
  end
  if original_fn == M._original_insert and M.copy_over_own(sim, entity) then return end
  local ok, err = pcall(original_fn, sim, entity)
  if ok then
    if entity._mp_ul ~= nil and original_fn == M._original_insert then
      pcall(unit_level_insert, entity)
    end
    if entity.template_name == M.HOLY_LIGHT_MOD then
      pcall(M.holy_light_note, sim, entity, original_fn)
    end
    return M.pin_insert_range(entity)
  end
  local store = sim and sim.store
  if original_fn == M._original_insert and store then
    for _, s in ipairs(sim.systems_on_dequeue or {}) do
      pcall(s.on_dequeue, s, entity, store, true)
    end
    for _, s in ipairs(sim.systems_on_remove or {}) do
      if s.name == "render" then pcall(s.on_remove, s, entity, store) end
    end
  end
  M._bad_inserts = M._bad_inserts + 1
  if M._bad_inserts <= M.BAD_CORRECTION_LOG_MAX then
    log.info("[SPAWN_TICK] host entity insert threw, rolled back: tmpl=%s err=%s (bad total=%d)",
      clip(entity.template_name, 40), clip(err, 160), M._bad_inserts)
  end
end

-- A client queues a copy of host data only into the hooked simulation, so its
-- insert runs under host_entity_insert's pcall; otherwise it is dropped and
-- counted. True when queued.
function M.queue_host_entity(sim, entity)
  if M.is_host then
    if M._original_queue_insert then
      M._original_queue_insert(sim, entity)
    else
      sim:queue_insert_entity(entity)
    end
    return true
  end
  if not M._simulation_hooked or type(M._original_queue_insert) ~= "function" then
    M._unhooked_drops = M._unhooked_drops + 1
    if M._unhooked_drops <= M.BAD_CORRECTION_LOG_MAX then
      log.info("[SPAWN_TICK] host copy %s dropped: the insert hook is off (total=%d)",
        clip(type(entity) == "table" and entity.template_name, 40), M._unhooked_drops)
    end
    return false
  end
  -- The host's Vez'nan trap: its own window waits for the host's.
  if type(entity) == "table" and entity.template_name == M.TRAP_TEMPLATE then
    pcall(M.trap_watch, entity, sim and sim.store, true)
  end
  -- A host heal: the host's insert verdict is in (bind_heal_pass).
  if type(entity) == "table" and entity.modifier and M.HEAL_VERDICT[entity.template_name] then
    pcall(M.bind_heal_pass, entity)
  end
  -- The client half of the per-id oil line: a host oil copy.
  if type(entity) == "table" and type(entity.modifier) == "table"
      and entity.template_name == M.OIL_ID_TEMPLATE then
    local store = type(sim) == "table" and sim.store or nil
    local ents = type(store) == "table" and store.entities or nil
    pcall(M.oil_id_note, type(ents) == "table" and ents[entity.modifier.target_id] or nil,
      store and store.tick, "applied")
  end
  M._original_queue_insert(sim, entity)
  return true
end

-- Plain soldier stats from a copy's own health and
-- first melee attack, every field a finite number (InfoBar:update_stats,
-- all-desktop/game_gui.lua:3270-3282: respawn nil shows "-").
function M.info_fallback(e)
  local function n(v, d)
    return (type(v) == "number" and v == v and v > -math.huge and v < math.huge) and v or d
  end
  local h = type(e) == "table" and type(e.health) == "table" and e.health or {}
  local ml = type(e) == "table" and type(e.melee) == "table" and e.melee.attacks
  local a = type(ml) == "table" and type(ml[1]) == "table" and ml[1] or {}
  local hp_max = n(h.hp_max, 1)
  if hp_max <= 0 then hp_max = 1 end
  return {type = rawget(_G, "STATS_TYPE_SOLDIER") or 2, hp = n(h.hp, 0), hp_max = hp_max,
    damage_min = n(a.damage_min, 0), damage_max = n(a.damage_max, 0), armor = n(h.armor, 0)}
end

-- The info bar calls info.fn every frame with no pcall, and a host copy can
-- lack what it reads; wrap it in pcall and show info_fallback on failure.
function M.safe_info(entity)
  local info = entity.info
  if type(info) ~= "table" or type(info.fn) ~= "function" or info._mp_game_fn then return end
  local game_fn = info.fn
  info._mp_game_fn = game_fn
  info.fn = function(e)
    local ok, stats = pcall(game_fn, e)
    if ok and type(stats) == "table" and stats.type ~= nil then return stats end
    M._info_fallbacks = M._info_fallbacks + 1
    if M._info_fallbacks <= M.BAD_CORRECTION_LOG_MAX then
      log.info("[INFO_SAFE] %s info failed here, plain stats shown (%s, total=%d)",
        clip(type(e) == "table" and e.template_name, 40), clip(ok and "no stats" or stats, 120),
        M._info_fallbacks)
    end
    return M.info_fallback(e)
  end
end

-- Client: a host_spawns id held by a live entity of another template is
-- refused (overwriting it let a modifier's remove run on the wrong unit).
-- Same template is honest reuse. No top on the id: long levels pass the offset.
-- An own cosmetic made before the client id offset moves to a fresh local id
-- instead; an id in this side's own range stays refused.
M.LOCAL_FX_PARTS = {"health", "enemy", "soldier", "hero", "tower", "bullet", "modifier",
  "aura", "nav_path"}

function M.local_fx_moved(old, id, data, store)
  local name = type(old) == "table" and old.template_name
  if type(name) ~= "string" or old._host_spawned == true or old.id ~= id
      or not (id < M.CLIENT_ID_OFFSET) or not (name:find("^fx_") or name:find("^decal_")) then
    return false
  end
  for _, part in ipairs(M.LOCAL_FX_PARTS) do
    if old[part] ~= nil then return false end
  end
  local E = package.loaded["entity_db"]
  if type(E) ~= "table" or type(E.last_id) ~= "number" or E.last_id ~= math.floor(E.last_id) then
    return false
  end
  local new_id = math.max(E.last_id, M.CLIENT_ID_OFFSET)
  if store.entities[new_id] ~= nil then return false end
  E.last_id = new_id + 1
  store.entities[id] = nil
  old.id = new_id
  store.entities[new_id] = old
  M._id_moved = M._id_moved + 1
  local write = M._id_moved <= M.BAD_CORRECTION_LOG_MAX and log.info or log.debug
  write("[SPAWN_TICK] host spawn id=%d %s: this side's own %s moved to id %d (moved this "
    .. "level=%d)", id, clip(data.template, 40), clip(name, 40), new_id, M._id_moved)
  return true
end

function M.spawn_id_refused(data, store)
  local id = data.id
  local why = nil
  local old = type(store) == "table" and type(store.entities) == "table"
    and store.entities[id] or nil
  if old ~= nil and not (type(old) == "table" and old.template_name == data.template)
      and M.local_fx_moved(old, id, data, store) then
    old = nil
  end
  if old ~= nil and not (type(old) == "table" and old.template_name == data.template) then
    why = "id in use by " .. clip(type(old) == "table" and old.template_name or "?", 40)
  elseif old ~= nil and id >= M.CLIENT_ID_OFFSET and old._host_spawned ~= true then
    -- This side's own entity, never retired for a host copy.
    why = "id in use by this side's own " .. clip(old.template_name, 40)
  end
  if not why then return false end
  M._id_refused = M._id_refused + 1
  local write = M._id_refused == 1 and log.info or log.debug
  write("[SPAWN_TICK] host spawn id=%d %s refused: %s (refused this level=%d)", id,
    clip(data.template, 40), why, M._id_refused)
  return true
end

-- The game runs remove/queue/dequeue scripts with no pcall. On a client each
-- runs under pcall and a throwing remove counts as done, so render frees its
-- frames. Installed once on the shared system table; the host is not wrapped.
M.GUARDED_SCRIPT_HOOKS = {"on_remove", "on_queue", "on_dequeue"}

local function script_system(sim)
  for _, list in ipairs({sim.systems_on_remove, sim.systems_on_queue,
      sim.systems_on_dequeue}) do
    if type(list) == "table" then
      for _, s in ipairs(list) do
        if type(s) == "table" and s.name == "main_script" then return s end
      end
    end
  end
  return nil
end

function M.guard_script_hooks(sim)
  if M.is_host then return false end
  local ms = script_system(sim)
  if not ms or ms._mp_script_guard then return false end
  local saved = {}
  ms._mp_script_guard = saved
  for _, f in ipairs(M.GUARDED_SCRIPT_HOOKS) do
    local orig = ms[f]
    if type(orig) == "function" then
      saved[f] = orig
      ms[f] = function(self, e, store, ...)
        if M.is_host then return orig(self, e, store, ...) end
        local ok, r = pcall(orig, self, e, store, ...)
        if ok then return r end
        M._bad_scripts = M._bad_scripts + 1
        if M._bad_scripts <= M.BAD_CORRECTION_LOG_MAX then
          log.info("[SCRIPT_GUARD] %s of %s threw, counted as done: %s (total=%d)", f,
            clip(type(e) == "table" and e.template_name, 40), clip(r, 160), M._bad_scripts)
        end
        if f == "on_remove" then return true end
      end
    end
  end
  return true
end

function M.unguard_script_hooks(sim)
  local ms = script_system(sim)
  local saved = ms and ms._mp_script_guard
  if type(saved) ~= "table" then return end
  for f, orig in pairs(saved) do ms[f] = orig end
  ms._mp_script_guard = nil
end

-- Frontiers boss visuals: teleports, tentacles, Umbra's pieces.
local function boss_mirror()
  return package.loaded["mod.net.boss_mirror"] or require("mod.net.boss_mirror")
end

-- combat_events MIRROR entry for a template, or nil.
local function mirror_entry(tmpl)
  local ce = package.loaded["mod.hooks.combat_events"]
  local mirror = type(ce) == "table" and ce.MIRROR
  return type(mirror) == "table" and mirror[tmpl] or nil
end

-- Client: a modifier whose source is a mirrored skill copy, or a boss copy
-- whose own picks are off (the host's come as host_buff, inserted approved).
local function fx_copy_modifier(entity)
  local mod = entity.modifier
  local store = M.lockstep and M.lockstep.store
  if type(mod) ~= "table" or mod.source_id == nil or not store or not store.entities then
    return false
  end
  local src = store.entities[mod.source_id]
  return type(src) == "table" and (src._mp_fx_copy == true or src._mp_own_mods_off == true)
end

-- Host: a tower modifier's duration (s) when its game site set one other
-- than its template's (the drow queen's 1e9 s webs), else nil.
-- The client's tap.clean_tower_buff takes it in (0, MAX_BUFF_DURATION].
M.MAX_BUFF_DURATION = 1e9
local function tower_buff_duration(entity, tmpl)
  local d = entity.modifier.duration
  if type(d) ~= "number" or d ~= d or d <= 0 or d > M.MAX_BUFF_DURATION then return nil end
  local E = package.loaded["entity_db"]
  local tpl = type(E) == "table" and type(E.entities) == "table" and E.entities[tmpl] or nil
  local td = type(tpl) == "table" and type(tpl.modifier) == "table" and tpl.modifier.duration
    or nil
  if td == d then return nil end
  return d
end

-- Host: a tower modifier's level when its game site set one, whole in
-- 1..MAX_TOWER_BUFF_LEVEL, else nil. Without it the copy stays at level 1 and
-- the game refuses it on a tower that has one (resets_same).
M.MAX_TOWER_BUFF_LEVEL = 3
local function tower_buff_level(entity)
  local lv = entity.modifier.level
  if type(lv) ~= "number" or lv ~= math.floor(lv) or lv < 1
      or lv > M.MAX_TOWER_BUFF_LEVEL then
    return nil
  end
  return lv
end

--------------------------------------------------------------------------------
-- Cross-game tower buffs
--
-- Tower buffs picked with table.filter also run on the client; the client
-- drops its own copy so only the host's (inserted approved) lands.
-- KR1 mage shots never read tower.damage_factor, so the host applies it to
-- each shot (the arcane ray deals no damage itself: its mod's dps is scaled).
--------------------------------------------------------------------------------

M.CLIENT_DROP_TOWER_BUFFS = {
  mod_crossbow_eagle = true, mod_priest_consecrate = true,
  mod_minotaur_roaroffury = true, mod_crystal_arcane_buff = true,
  -- The evoker's copy cast its own silence beside the host's.
  mod_twilight_evoker_silence = true,
  -- decal_black_dragon picks towers with its own math.random.
  mod_black_dragon = true,
  -- The Horn of Heroism's tower x2 (the host's goes out by holder_id).
  mod_horn_heroism_tower = true,
}
-- KR1 mage tower -> the main shot scaled by damage_factor (the death and
-- polymorph rays are other templates and stay as they are).
M.KR1_MAGE_SHOTS = {tower_arcane_wizard = "ray_arcane", tower_sorcerer = "bolt_sorcerer"}
M.KR1_RAY_MOD = "mod_ray_arcane"
M._xbuff = {r3 = 0, mage = 0, fail = 0}   -- [XBUFF] counts this level (M.init, M.reset)

local function note_xbuff(kind, fmt, ...)
  local n = M._xbuff[kind] + 1
  M._xbuff[kind] = n
  local write = n == 1 and log.info or log.debug
  write("[XBUFF] %s %s (n=%d this level)", kind, string.format(fmt, ...), n)
end

-- A finite damage factor other than 1, or nil.
local function shot_factor(f)
  if type(f) ~= "number" or f ~= f or f <= 0 or f == math.huge or f == 1 then return nil end
  return f
end

-- Host, at a queue: a KR1 mage's bolt takes the tower's damage_factor at once;
-- a ray is stamped and the mod_ray_arcane it makes gets its dps range scaled.
local function scale_kr1_mage_shot(entity, store)
  local tmpl = entity.template_name
  if tmpl == M.KR1_RAY_MOD then
    local ray = rawget(_G, "_mp_current_script_entity")
    local f = type(ray) == "table" and ray._mp_mage_factor
    local dps = entity.dps
    if not f or type(dps) ~= "table" or type(dps.damage_min) ~= "number"
        or type(dps.damage_max) ~= "number" then
      return
    end
    dps.damage_min = math.ceil(dps.damage_min * f)
    dps.damage_max = math.ceil(dps.damage_max * f)
    note_xbuff("mage", "ray mod x%.3f dps=%d-%d", f, dps.damage_min, dps.damage_max)
    return
  end
  local b = entity.bullet
  if type(b) ~= "table" or b.source_id == nil or type(store) ~= "table"
      or type(store.entities) ~= "table" then
    return
  end
  local src = store.entities[b.source_id]
  if type(src) ~= "table" or M.KR1_MAGE_SHOTS[src.template_name] ~= tmpl
      or type(src.tower) ~= "table" then
    return
  end
  local f = shot_factor(src.tower.damage_factor)
  if not f then return end
  if tmpl == M.KR1_MAGE_SHOTS.tower_arcane_wizard then
    entity._mp_mage_factor = f
    return
  end
  b.damage_factor = (type(b.damage_factor) == "number" and b.damage_factor or 1) * f
  note_xbuff("mage", "%s x%.3f damage_factor=%.3f", tmpl, f, b.damage_factor)
end

--------------------------------------------------------------------------------
-- Soldier buffs
--
-- host_buff for a modifier on a soldier, named as hp events name it: a
-- barrack soldier by its tower's holder_id `bh` and slot `bs` (each machine's
-- barrack makes its own ids), a host-spawned soldier by its host id `tid`.
-- `k` is the host tick it was queued at (it enters store.entities at k+1).
-- Most of these are picked with finders that are nil on the client.
--------------------------------------------------------------------------------

-- The holy light is drawn on the client with its heal zeroed (command_exec).
M.SOLDIER_MODIFIERS = { mod_gerald_courage = true,
  mod_burning_floor_burn = true, mod_myconid_poison = true, mod_forest_circle = true,
  mod_priest_armor = true, mod_twilight_heretic_servant = true, mod_priest_heal = true,
  mod_horn_heroism_soldier = true }
M.MAX_SOLDIER_BUFF_LEVEL = 3   -- courage skill levels 1-3
M.BUFF_LOG_MAX = 10            -- [BUFF] info count lines per level, then debug
M._soldier_buffs_sent = 0      -- this level

-- The client's key for a soldier modifier target, or nil when the client
-- could not match it: a hero, a soldier or tower on its way out, a barrack
-- soldier not in its tower's list, a soldier that is not host-spawned.
local function soldier_buff_target(target, store)
  if type(target.soldier) ~= "table" or target.hero or target.pending_removal then
    return nil
  end
  local tower_id = target.soldier.tower_id
  -- A host-spawned tower unit goes by its id; a tower_id may be
  -- the tower table itself (KRO's druid bear, kr3 game_scripts.lua:1406).
  if tower_id ~= nil and not target._mp_is_reinforcement then
    local tower = M.named_tower(target, store)
    if type(tower) ~= "table" or tower.pending_removal or type(tower.tower) ~= "table" then
      return nil
    end
    local holder = tower.tower.holder_id
    local soldiers = tower.barrack and tower.barrack.soldiers
    if holder == nil or type(soldiers) ~= "table" then return nil end
    for slot, s in pairs(soldiers) do
      if s == target then return {bh = holder, bs = slot} end
    end
    return nil
  end
  if target._mp_is_reinforcement and target.id ~= nil then return {tid = target.id} end
  return nil
end

local function send_soldier_buff(mod_entity, target, store, tick)
  local tmpl = mod_entity.template_name
  local m = mod_entity.modifier
  local key = soldier_buff_target(target, store)
  local level = m.level
  if not key or type(level) ~= "number" or level ~= math.floor(level)
      or level < 1 or level > M.MAX_SOLDIER_BUFF_LEVEL then
    log.debug("[BUFF] not sent %s on id=%s: no client key or bad level %s",
      tostring(tmpl), tostring(target.id), tostring(level))
    return
  end
  M.lockstep.send_game_command("host_buff", {
    template = tmpl,
    bh = key.bh,
    bs = key.bs,
    tid = key.tid,
    level = level,
    source_id = m.source_id,
    k = tick,
  }, true)
  M._soldier_buffs_sent = M._soldier_buffs_sent + 1
  local name = key.tid and ("id=" .. tostring(key.tid))
    or ("h:" .. tostring(key.bh) .. ":" .. tostring(key.bs))
  log.debug("[BUFF] sent %s %s level=%d k=%d", tmpl, name, level, tick)
  local n = M._soldier_buffs_sent
  -- info for the first BUFF_LOG_MAX per level, then debug
  local write = n <= M.BUFF_LOG_MAX and log.info or log.debug
  write("[BUFF] host soldier buffs sent=%d this level (last %s %s)", n, tmpl, name)
end

--------------------------------------------------------------------------------
-- Enemy modifiers
--
-- host_buff for a modifier on a synced enemy, named by its host id `tid`
-- (host_spawns makes the client's copy with the same id). A re-applied
-- modifier is sent at most once per enemy and template per net tick; the
-- chill and the demon shield follow their own rules below.
-- `level` only when whole and 1..MAX_ENEMY_BUFF_LEVEL, else absent.
-- `k` is the host tick the modifier was queued at.
--------------------------------------------------------------------------------

M.ENEMY_MODIFIERS = {
  mod_shaman_heal = true,
  mod_malik_stun = true,
  mod_10yr_stun = true,
  mod_elora_chill = true,
  mod_troll_rage = true,   -- troll chieftain, up to 3 targets a loop
  mod_troll_heal = true,   -- the same cast; RT of mod_shaman_heal (GT:10087)
  mod_demon_shield = true, -- demon mage, up to 4 targets a cast
  mod_kingpin_heal_self = true,    -- the Kingpin
  mod_kingpin_heal_others = true,  -- the same cast, hurt enemies within 100 px
  -- Gul'Thak's shaman-style heal, up to 20 targets within 320 px a cast.
  mod_gulthak_heal = true,
  -- KRO unstable crystal's infuse; its kill roll is not sent (the host's
  -- death and spawn come as usual).
  mod_crystal_unstable_infuse = true,
  -- The ranger's thorns (a stun) and the rocketeer's x3.6 speed-up.
  mod_thorn = true,
  mod_rocketeer_speed_buff = true,
}
-- Sent with no level: its maker sets none, and the client refuses one that
-- has a level.
M.ENEMY_NO_LEVEL = { mod_rocketeer_speed_buff = true }
-- Enemy modifiers a client copy would cast by itself (no finder needed). The
-- client drops its own; the host's comes as host_buff, inserted past the filter.
M.HOST_ONLY_ENEMY_MODIFIERS = { mod_kingpin_heal_self = true,
  mod_kingpin_heal_others = true,
  mod_crystal_unstable_infuse = true }   -- its finder is nil on the client too
M.OWN_CAST_LOG_MAX = 3         -- [BUFF] own-cast info lines per level entry, then debug
M._own_cast_blocked = 0        -- re-armed in init
local DEFAULT_NET_TICK_INTERVAL = 6   -- lockstep.NET_TICK_INTERVAL when lockstep has none

-- Host-only enemy modifiers below: the host's comes by enemy id at k and any
-- client-made copy is dropped (its maker is a finder or an own-beat filter).
M.ENEMY_MODIFIERS.mod_slow_dwaarp = true
M.HOST_ONLY_ENEMY_MODIFIERS.mod_slow_dwaarp = true
M.ENEMY_MODIFIERS.mod_lava = true
M.HOST_ONLY_ENEMY_MODIFIERS.mod_lava = true
-- Without these the client's copy walked on unslowed or unstunned.
M.ENEMY_MODIFIERS.mod_slow_oil = true
M.HOST_ONLY_ENEMY_MODIFIERS.mod_slow_oil = true
M.ENEMY_MODIFIERS.mod_hero_thor_stun = true
M.HOST_ONLY_ENEMY_MODIFIERS.mod_hero_thor_stun = true
M.ENEMY_MODIFIERS.mod_baby_malik_stun = true
M.HOST_ONLY_ENEMY_MODIFIERS.mod_baby_malik_stun = true
-- Bolin's tar picks victims with table.filter by local positions; level 0,
-- sent as none.
M.ENEMY_MODIFIERS.mod_bolin_slow = true
M.HOST_ONLY_ENEMY_MODIFIERS.mod_bolin_slow = true
-- Elora's bolt mods: sent at the queue so a repeat also resets the client
-- copy's time (resets_same), which a send after the insert would miss.
M.ENEMY_MODIFIERS.mod_elora_bolt_freeze = true
M.HOST_ONLY_ENEMY_MODIFIERS.mod_elora_bolt_freeze = true
M.ENEMY_MODIFIERS.mod_elora_bolt_slow = true
M.HOST_ONLY_ENEMY_MODIFIERS.mod_elora_bolt_slow = true
-- The KRF templar's bleed; the client's templar copy no longer rolls it.
M.ENEMY_MODIFIERS.mod_blood = true
-- KRO Wilbur's smoke is queued only by the host hero; the copy's
-- level_up(initial) writes the slow factor into the template on this side too.
M.ENEMY_MODIFIERS.mod_slow_wilbur = true
M.HOST_ONLY_ENEMY_MODIFIERS.mod_slow_wilbur = true
-- The KRO poison pumpkin hits every enemy its finder returns; the client's
-- finder returns at most one.
M.ENEMY_MODIFIERS.mod_plant_poison_pumpkin_slow = true
M.HOST_ONLY_ENEMY_MODIFIERS.mod_plant_poison_pumpkin_slow = true
M.ENEMY_MODIFIERS.mod_plant_poison_pumpkin = true
M.HOST_ONLY_ENEMY_MODIFIERS.mod_plant_poison_pumpkin = true
-- Shop item enemy mods (host-only finders); a client-made copy is dropped.
-- Not on ENEMY_MODIFIERS: the receiver needs a duration field first.
M.HOST_ONLY_ENEMY_MODIFIERS.mod_user_item_freeze = true
M.HOST_ONLY_ENEMY_MODIFIERS.mod_slow_gem = true
M.HOST_ONLY_ENEMY_MODIFIERS.mod_slow_elynia = true
-- mod_spider_web: its insert rolls a parry, so the host sends it only once
-- its own insert took (send_soldier_buff_inserted), not at the queue.
M.HOST_ONLY_SOLDIER_MODIFIERS = { mod_spider_web = true }

-- The non-hero soldier a modifier entity names as its target, or nil.
function M.modifier_soldier_target(entity, store)
  local id = type(entity.modifier) == "table" and entity.modifier.target_id
  local ents = type(store) == "table" and type(store.entities) == "table" and store.entities
  local t = id ~= nil and ents and ents[id] or nil
  if type(t) == "table" and type(t.soldier) == "table" and not t.hero then return t end
  return nil
end

-- Host: a HOST_ONLY_SOLDIER_MODIFIERS modifier whose game insert returned
-- true; sent with k = the tick it was queued at (inserted at the start of k+1).
function M.send_soldier_buff_inserted(entity, store, k)
  if not M.is_host or not M.enabled or not M.lockstep then return false end
  local t = M.modifier_soldier_target(entity, store)
  if not t or not M.HOST_ONLY_SOLDIER_MODIFIERS[entity.template_name] then return false end
  send_soldier_buff(entity, t, store, k)
  return true
end

-- Hero self and ally buffs a client copy casts on its own timing. On a hero
-- target the client drops its own and takes the host's host_buff; a soldier
-- target keeps the client's own (the host sends none).
--   mod_elves_denas_sybarite  KRO Denas, hp-gated self (kr3 GS:2741-2761)
--   mod_xin_mind_over_body    KRO Xin, hp-gated self (kr3 GS:5393-5412)
--   mod_bravebark_springsap   KRO Bravebark's aura, self and allies (kr3 GS:5028-5042)
--   mod_minotaur_dust         KRF minotaur bull rush, self (kr2 GS:17604-17607)
--   mod_priest_heal           KRF priest holy light, table.filter (kr2 GS:13968-13971)
--   mod_van_helsing_beacon    KRF Van Helsing's aura, allies (kr2 GS:16864-16870)
M.HOST_ONLY_HERO_MODIFIERS = {
  mod_elves_denas_sybarite = true,
  mod_xin_mind_over_body = true,
  mod_bravebark_springsap = true,
  mod_minotaur_dust = true,
  mod_priest_heal = true,
  mod_van_helsing_beacon = true,
}
M._own_hero_cast_blocked = 0   -- re-armed in init

-- The hero a modifier entity names as its target, or nil.
function M.modifier_hero_target(entity, store)
  local id = type(entity.modifier) == "table" and entity.modifier.target_id
  local ents = type(store) == "table" and type(store.entities) == "table" and store.entities
  local t = id ~= nil and ents and ents[id] or nil
  if type(t) == "table" and t.hero then return t end
  return nil
end

-- Hero host_buff re-sends: at most one per hero and template per net tick (a
-- repeat only resets the live copy's clock). Keys "hero_template:template" of
-- net tick _hero_buff_nt only.
M._hero_buff_nt = nil
M._hero_buff_seen = {}
M._hero_buff_repeats = 0       -- this level, for the level-end line

-- Host: true when this hero buff was already sent in this net tick.
function M.hero_buff_repeat(hero_tmpl, tmpl, tick)
  local interval = M.lockstep and M.lockstep.NET_TICK_INTERVAL
  if type(interval) ~= "number" or interval < 1 then interval = DEFAULT_NET_TICK_INTERVAL end
  local nt = math.floor((tonumber(tick) or 0) / interval)
  if nt ~= M._hero_buff_nt then
    M._hero_buff_nt = nt
    M._hero_buff_seen = {}
  end
  local key = tostring(hero_tmpl) .. ":" .. tostring(tmpl)
  if M._hero_buff_seen[key] then
    M._hero_buff_repeats = M._hero_buff_repeats + 1
    return true
  end
  return false
end

-- Host: mark this hero buff sent in the current net tick, only after a send
-- that did not throw, so a failed send leaves the next one free.
function M.hero_buff_sent(hero_tmpl, tmpl)
  M._hero_buff_seen[tostring(hero_tmpl) .. ":" .. tostring(tmpl)] = true
end

-- Minotaur dust end: the dust ends only by the bull rush's own queue_remove,
-- which the client never runs, so the host sends {rm = true}. The wrapper
-- returns true as sys.main_script:on_remove does without a remove script.
M.HERO_DUST_TEMPLATE = "mod_minotaur_dust"
M._hero_dust_rm = 0            -- ends sent this level (re-armed in init)

function M.note_hero_dust_end(this, store, hero_tmpl, hero_id)
  if this._mp_dust_end_seen then return end
  this._mp_dust_end_seen = true
  if not M.is_host or not M.enabled or not M.lockstep or M.lockstep.store ~= store
      or type(store) ~= "table" or type(store.entities) ~= "table" then
    return
  end
  local hero = store.entities[hero_id]
  if type(hero) ~= "table" or not hero.hero or hero.template_name ~= hero_tmpl then return end
  M.lockstep.send_game_command("host_buff",
    {template = M.HERO_DUST_TEMPLATE, hero_template = hero_tmpl, rm = true}, true)
  M._hero_dust_rm = M._hero_dust_rm + 1
  log.debug("[BUFF] hero %s end on %s sent tick=%s (#%d)", M.HERO_DUST_TEMPLATE,
    tostring(hero_tmpl), tostring(store.tick), M._hero_dust_rm)
end

function M.bind_hero_dust_end(mod_entity, hero_tmpl, hero_id)
  local ms = mod_entity.main_script
  if type(ms) ~= "table" or ms._mp_dust_bound then return end
  local game_remove = ms.remove
  if game_remove ~= nil and type(game_remove) ~= "function" then return end
  ms._mp_dust_bound = true
  ms.remove = function(this, store, script)
    local ok, err = pcall(M.note_hero_dust_end, this, store, hero_tmpl, hero_id)
    if not ok then log.error("[BUFF] hero dust end send failed: %s", tostring(err)) end
    if game_remove == nil then return true end
    return game_remove(this, store, script)
  end
end
M.MAX_ENEMY_BUFF_LEVEL = 3     -- elora chill skill levels 1-3; the others keep the default 1

-- Chill. Up to 10 auras 3 ticks apart each
-- re-apply it every fts(10) = 20 ticks while the enemy is inside, and a
-- repeat only resets the live one's clock (all/systems.lua:611-620). It lives
-- fts(11) = CHILL_LIFE ticks (kr1/game_templates.lua:9983; fts = v / FPS,
-- FPS 30, 60 ticks a second). Rule, per enemy:
-- - at most one send per CHILL_RESEND_GAP ticks of host time;
-- - a chill that can't go yet waits in the enemy's pending list (one per
--   host tick, the latest of that tick wins);
-- - each send (at the insert, or from M.flush_chill_pending once a frame)
--   takes the latest pending tick at most CHILL_LIFE after the last sent k
--   (else the oldest), with k = that tick, and drops the older ones.
-- So a client applying at k renews its copy before it lapses whenever the
-- host renewed its own, and a client applying on arrival gets a send at most
-- CHILL_LIFE ticks after the last one while the host stays slowed.
M.CHILL_RESEND_GAP = 18
M.CHILL_LIFE = 22
M.CHILL_TEMPLATE = "mod_elora_chill"
M.MAX_CHILL_PENDING = 32       -- per enemy; at most 14 in a 20,000-case model

-- The per-id oil line: each side names every enemy id the oil first reaches
-- (the diag pair cap is by sends and oil resends every 0.3 s).
M.OIL_ID_TEMPLATE = "mod_slow_oil"
M.OIL_ID_LOG_MAX = 40
M.OIL_ID_LIST_MAX = 60
M.OIL_ID_MAX = 1024   -- ids kept a level attempt; more are counted only

function M.new_oil_ids()
  return {by = {}, order = {}, ids = 0, copies = 0, untracked = 0, logged = false}
end

-- Per level (cleared in init): counts by template, repeats skipped (a net
-- tick's repeat, or a chill folded into a later one), whether the
-- level-end line was written, and demon shield ends sent (shield_rm) or not
-- sent because the target was dead or gone (shield_no_rm).
local function new_enemy_buff_stats()
  local st = {sent = 0, by_tmpl = {}, repeats = 0, logged = false,
    shield_rm = 0, shield_no_rm = 0, diag = {}}
  st.oil = M.new_oil_ids()
  return st
end
M._enemy_buffs = new_enemy_buff_stats()
-- The host half of command_exec's `[BUFF] diag` line: one line per send, keyed
-- by enemy id and k, with the host enemy's pos and nav. Info for the first
-- ENEMY_DIAG_FIRST sends of a template per level attempt, debug after.
M.ENEMY_DIAG_TEMPLATES = {mod_slow_oil = true, mod_hero_thor_stun = true,
  mod_baby_malik_stun = true}
M.ENEMY_DIAG_FIRST = 30
-- Keys "id:template" sent in net tick _enemy_buff_nt only; replaced when the
-- net tick moves on, so it never holds more than one net tick of sends.
M._enemy_buff_nt = nil
M._enemy_buff_seen = {}
-- Chill: [enemy id] = {t = host tick of the last send, k = its k, p = pending
-- {k, level, source_id} in tick order}, one entry per enemy. An entry with
-- nothing pending is dropped CHILL_RESEND_GAP ticks after its send (pruned
-- when the net tick moves on). _chill_pending holds the same entries while
-- they have a pending chill; the flush scans only it, and drops an enemy that
-- is dead or gone. Both cleared in init.
M._chill = {}
M._chill_pending = {}

local function prune_chill(tick)
  for id, e in pairs(M._chill) do
    if e.t ~= nil and e.t > tick then
      M._chill[id], M._chill_pending[id] = nil, nil
    elseif #e.p == 0 and (e.t == nil or tick - e.t >= M.CHILL_RESEND_GAP) then
      M._chill[id] = nil
    end
  end
end

local function send_enemy_buff_packet(tmpl, tid, level, source_id, k)
  local st = M._enemy_buffs
  M.lockstep.send_game_command("host_buff", {
    template = tmpl,
    tid = tid,
    level = level,
    source_id = source_id,
    k = k,
  }, true)
  st.sent = st.sent + 1
  st.by_tmpl[tmpl] = (st.by_tmpl[tmpl] or 0) + 1
  log.debug("[BUFF] sent %s id=%s enemy level=%s k=%d", tmpl, tostring(tid),
    tostring(level), k)
end

local function diag_num(v)
  if type(v) == "number" and v == v and v > -math.huge and v < math.huge then
    return string.format("%.0f", v)
  end
  return "?"
end

-- After a send of a diag template (send_enemy_buff, past the repeat rule).
function M.diag_enemy_send(tmpl, target, level, k)
  if not M.ENEMY_DIAG_TEMPLATES[tmpl] then return end
  local st = M._enemy_buffs
  local n = (st.diag[tmpl] or 0) + 1
  st.diag[tmpl] = n
  local pos = type(target.pos) == "table" and target.pos or {}
  local nav = type(target.nav_path) == "table" and target.nav_path or {}
  local emit = n <= M.ENEMY_DIAG_FIRST and log.info or log.debug
  emit("[BUFF] host diag %s sent to enemy id=%s level=%s k=%s pos=%s,%s pi=%s spi=%s"
    .. " ni=%s (#%d this level)", tmpl, tostring(target.id), tostring(level),
    diag_num(k), diag_num(pos.x), diag_num(pos.y), tostring(nav.pi), tostring(nav.spi),
    tostring(nav.ni), n)
end

-- An oil copy for enemy `target` (what: "sent" on the host,
-- "applied" on the client) at `tick`; named the first time per id.
function M.oil_id_note(target, tick, what)
  local o = type(M._enemy_buffs) == "table" and M._enemy_buffs.oil
  if type(o) ~= "table" or type(target) ~= "table" or type(target.id) ~= "number" then
    return
  end
  local id = target.id
  o.copies = o.copies + 1
  if o.by[id] then
    o.by[id] = o.by[id] + 1
    return
  end
  if o.ids >= M.OIL_ID_MAX then
    o.untracked = o.untracked + 1
    return
  end
  o.ids = o.ids + 1
  o.by[id] = 1
  if #o.order < M.OIL_ID_LIST_MAX then o.order[#o.order + 1] = id end
  local pos = type(target.pos) == "table" and target.pos or {}
  local nav = type(target.nav_path) == "table" and target.nav_path or {}
  local emit = o.ids <= M.OIL_ID_LOG_MAX and log.info or log.debug
  emit("[BUFF] oil id %s %s first on enemy id=%d tick=%s pos=%s,%s pi=%s spi=%s ni=%s"
    .. " (id #%d this level)", M.is_host and "host" or "client", tostring(what), id,
    diag_num(tick), diag_num(pos.x), diag_num(pos.y), tostring(nav.pi), tostring(nav.spi),
    tostring(nav.ni), o.ids)
end

-- The level attempt's oil ids, once (victory, defeat,
-- restart or reset), on both sides.
function M.oil_ids_total(reason)
  local o = type(M._enemy_buffs) == "table" and M._enemy_buffs.oil
  if type(o) ~= "table" or o.logged or o.copies == 0 then return end
  o.logged = true
  local parts = {}
  for i, id in ipairs(o.order) do parts[i] = id .. ":" .. tostring(o.by[id]) end
  log.info("[BUFF] oil ids %s level end (%s): ids=%d copies=%d untracked=%d list=%s%s",
    M.is_host and "host" or "client", tostring(reason), o.ids, o.copies, o.untracked,
    table.concat(parts, ","), o.ids > #o.order and ",..." or "")
end

-- Send this enemy's chill now if the gap allows it (the rule above).
local function chill_send_due(id, e, now)
  local p = e.p
  if #p == 0 or (e.t ~= nil and now - e.t < M.CHILL_RESEND_GAP) then return end
  local pick = 1
  if e.k ~= nil then
    for i = #p, 1, -1 do
      if p[i].k <= e.k + M.CHILL_LIFE then
        pick = i
        break
      end
    end
  end
  local c = p[pick]
  local rest = {}
  for i = pick + 1, #p do rest[#rest + 1] = p[i] end
  M._enemy_buffs.repeats = M._enemy_buffs.repeats + pick - 1
  e.p, e.t, e.k = rest, now, c.k
  if #rest == 0 then M._chill_pending[id] = nil end
  send_enemy_buff_packet(M.CHILL_TEMPLATE, id, c.level, c.source_id, c.k)
end

local function note_chill(id, tick, level, source_id)
  local e = M._chill[id]
  if e == nil or (e.t ~= nil and e.t > tick) then   -- new, or the tick went back
    e = {p = {}}
    M._chill[id] = e
  end
  local p = e.p
  local entry = {k = tick, level = level, source_id = source_id}
  if #p > 0 and (p[#p].k == tick or #p >= M.MAX_CHILL_PENDING) then
    p[#p] = entry      -- same tick, or full: the newest replaces the last
    M._enemy_buffs.repeats = M._enemy_buffs.repeats + 1
  else
    p[#p + 1] = entry
  end
  M._chill_pending[id] = e
  chill_send_due(id, e, tick)
end

-- Host, once a frame (M.update): send the pending chills whose gap has
-- passed. An enemy that is dead or gone, or whose send throws, is dropped
-- (never retried).
function M.flush_chill_pending()
  if not M.is_host or next(M._chill_pending) == nil then return end
  local store = M.lockstep and M.lockstep.store
  local now = store and store.tick
  if type(now) ~= "number" or type(store.entities) ~= "table" then return end
  for id, e in pairs(M._chill_pending) do
    local target = store.entities[id]
    if type(target) ~= "table" or target.pending_removal
        or (type(target.health) == "table" and target.health.dead) then
      M._chill_pending[id], M._chill[id] = nil, nil
    else
      local ok, err = pcall(chill_send_due, id, e, now)
      if not ok then
        M._chill_pending[id], M._chill[id] = nil, nil
        log.debug("[BUFF] chill send for id=%s dropped: %s", tostring(id), tostring(err))
      end
    end
  end
end

-- Demon shield: it never times out and breaks only on host damage, so the
-- host sends {rm = true} when it leaves while its target lives. k = store.tick
-- - 1, since do_tick removes after the tick count went up. Adds and ends skip
-- the per-net-tick repeat rule (each is an edge). The wrapper sits on the
-- shield's own main_script copy, so nothing is kept per level.
M.SHIELD_TEMPLATE = "mod_demon_shield"

local function note_shield_end(this, store, tid)
  if this._mp_shield_end_seen then return end
  this._mp_shield_end_seen = true
  if not M.is_host or not M.enabled or not M.lockstep or M.lockstep.store ~= store
      or type(store) ~= "table" or type(store.entities) ~= "table" then
    return
  end
  local st = M._enemy_buffs
  local target = store.entities[tid]
  if type(target) ~= "table" or type(target.health) ~= "table" or target.health.dead then
    st.shield_no_rm = st.shield_no_rm + 1
    return
  end
  local k = (tonumber(store.tick) or 1) - 1
  M.lockstep.send_game_command("host_buff",
    {template = M.SHIELD_TEMPLATE, tid = tid, k = k, rm = true}, true)
  st.shield_rm = st.shield_rm + 1
  log.debug("[BUFF] sent %s end id=%s k=%d", M.SHIELD_TEMPLATE, tostring(tid), k)
end

local function bind_shield_end(mod_entity, tid)
  local ms = mod_entity.main_script
  if type(ms) ~= "table" or type(ms.remove) ~= "function" or ms._mp_shield_bound then
    return
  end
  ms._mp_shield_bound = true
  local game_remove = ms.remove
  ms.remove = function(this, store, script)
    local ok, err = pcall(note_shield_end, this, store, tid)
    if not ok then log.error("[BUFF] shield end send failed: %s", tostring(err)) end
    return game_remove(this, store, script)
  end
end

-- Heal verdict: these mod_hps refuse a target at full HP, and the client's hp
-- lands on its own clock. The host sends from inside the heal's insert, only
-- when the game took it; the client copy passes the full-HP test once (its
-- heal is zeroed by command_exec, so no hp changes here).
M.HEAL_VERDICT = { mod_shaman_heal = true, mod_troll_heal = true, mod_gulthak_heal = true,
  mod_kingpin_heal_self = true, mod_kingpin_heal_others = true }
M.HEAL_PASS_EPS = 0.001   -- hp under hp_max for the copy's one full-HP test

-- Host: wrap this heal's own insert (create_entity copies main_script).
function M.bind_heal_verdict(mod_entity, k)
  local ms = mod_entity.main_script
  if type(ms) ~= "table" or type(ms.insert) ~= "function" or ms._mp_heal_bound then
    return false
  end
  ms._mp_heal_bound = true
  local game_insert = ms.insert
  ms.insert = function(this, store, script)
    local ok = game_insert(this, store, script)
    if ok and M.is_host and M.enabled and M.lockstep and M.lockstep.store == store
        and type(store.entities) == "table" then
      local target = store.entities[this.modifier.target_id]
      if type(target) == "table" then
        local sent, err = pcall(M.send_enemy_buff, this, target, k)
        if not sent then log.error("[BUFF] heal send failed: %s", tostring(err)) end
      end
    end
    return ok
  end
  return true
end

-- Client: this host heal copy's insert passes the full-HP test once.
function M.bind_heal_pass(mod_entity)
  local ms = mod_entity.main_script
  if type(ms) ~= "table" or type(ms.insert) ~= "function" or ms._mp_heal_pass then
    return false
  end
  ms._mp_heal_pass = true
  local game_insert = ms.insert
  ms.insert = function(this, store, script)
    local m = this.modifier
    local target = type(m) == "table" and type(store) == "table"
      and type(store.entities) == "table" and store.entities[m.target_id]
    local h = type(target) == "table" and target.health
    if type(h) ~= "table" or type(h.hp) ~= "number" or h.hp ~= h.hp_max then
      return game_insert(this, store, script)
    end
    local hp = h.hp
    h.hp = hp - M.HEAL_PASS_EPS
    local ok, res = pcall(game_insert, this, store, script)
    h.hp = hp
    M._heal_passed = (M._heal_passed or 0) + 1
    if not ok then
      log.error("[BUFF] heal copy insert failed: %s", tostring(res))
      return false
    end
    return res
  end
  return true
end

local function send_shield(mod_entity, target, level, tick)
  bind_shield_end(mod_entity, target.id)
  send_enemy_buff_packet(M.SHIELD_TEMPLATE, target.id, level,
    mod_entity.modifier.source_id, tick)
end

local function send_enemy_buff(mod_entity, target, tick)
  local tmpl = mod_entity.template_name
  local m = mod_entity.modifier
  local st = M._enemy_buffs
  local interval = M.lockstep and M.lockstep.NET_TICK_INTERVAL
  if type(interval) ~= "number" or interval < 1 then interval = DEFAULT_NET_TICK_INTERVAL end
  local nt = math.floor(tick / interval)
  if nt ~= M._enemy_buff_nt then
    M._enemy_buff_nt = nt
    M._enemy_buff_seen = {}
    prune_chill(tick)
  end
  local level = m.level
  if type(level) ~= "number" or level ~= math.floor(level)
      or level < 1 or level > M.MAX_ENEMY_BUFF_LEVEL or M.ENEMY_NO_LEVEL[tmpl] then
    level = nil
  end
  if tmpl == M.CHILL_TEMPLATE then
    return note_chill(target.id, tick, level, m.source_id)
  end
  if tmpl == M.SHIELD_TEMPLATE then
    return send_shield(mod_entity, target, level, tick)
  end
  -- A heal is sent once per insert the game took (bind_heal_verdict), so the
  -- repeat key skips it: two chieftains in one tick heal the same troll twice.
  local key = tostring(target.id) .. ":" .. tmpl
  if M._enemy_buff_seen[key] and not M.HEAL_VERDICT[tmpl] then
    st.repeats = st.repeats + 1
    return
  end
  M._enemy_buff_seen[key] = true
  send_enemy_buff_packet(tmpl, target.id, level, m.source_id, tick)
  M.diag_enemy_send(tmpl, target, level, tick)
  if tmpl == M.OIL_ID_TEMPLATE then M.oil_id_note(target, tick, "sent") end
end
M.send_enemy_buff = send_enemy_buff   -- the heal verdict's send (above)

-- The level's one info line (victory, defeat, or reset when neither came).
local function log_enemy_buff_total(reason)
  local st = M._enemy_buffs
  if st.logged or st.sent + st.repeats == 0 then return end
  st.logged = true
  local parts = {}
  for tmpl in pairs(M.ENEMY_MODIFIERS) do
    parts[#parts + 1] = tmpl .. "=" .. tostring(st.by_tmpl[tmpl] or 0)
  end
  table.sort(parts)
  log.info("[BUFF] host enemy buffs level end (%s): sent=%d %s repeats_skipped=%d "
    .. "shield_ends_sent=%d shield_ends_unsent=%d",
    tostring(reason), st.sent, table.concat(parts, " "), st.repeats, st.shield_rm,
    st.shield_no_rm)
end

--------------------------------------------------------------------------------
-- Mine tunnels, client
--
-- The tunnel picks with table.filter, so it runs on the client too, and later
-- re-queues the SAME object. On the host that re-insert is a host spawn with
-- the same id. On the client:
-- - its own tunnel's re-insert of a host copy is dropped (a double insert
--   overwrote the first with no on_remove and left frozen render frames);
-- - a copy still walking to the tunnel when the host's exit is due is retired
--   at once, not via queue_remove: do_tick inserts before it removes and
--   remove_entity clears by id, so a queued removal would take the new copy.
--------------------------------------------------------------------------------

M.TUNNEL_INFO_FIRST = 5   -- [TUNNEL_SYNC] info lines per kind per level entry, then debug
-- A host copy the client's tunnel picks before the host's waits at the mouth
-- until the host's tunnel takes its copy.
M.TUNNEL_WAIT_MAX = 64       -- open waits; past it the game's tunnel takes the copy
M.TUNNEL_WAIT_MAX_S = 4      -- game seconds at the mouth, then the tunnel's removal runs
M.TUNNEL_RESCAN_TICKS = 60   -- the client looks for the level's tunnels again after this
M.TUNNEL_NOTE_MAX = 64       -- host entries kept for copies still walking to the mouth
M.TUNNEL_NOTE_KEEP_S = 10    -- game seconds a host entry is kept for its walking copy

local function new_tunnel_stats()
  return {dropped = 0, retired = 0, retire_failed = 0, logged = false,
    waited = 0, entered = 0, exit = 0, died = 0, timed_out = 0, other = 0, overflow = 0,
    open = 0, followed = 0, note_full = 0, note_absent = 0, sent = 0,
    waits = {}, notes = {}, notes_n = 0, tunnels = {}, tunnels_store = nil, scan_tick = nil}
end
M._tunnel = new_tunnel_stats()

local function tunnel_log(n, fmt, ...)
  local write = n <= M.TUNNEL_INFO_FIRST and log.info or log.debug
  write(fmt, ...)
end

-- Client: true (and counted) when the game queues a host copy again.
local function tunnel_copy_dropped(entity, tick)
  if M.is_host or not entity._host_spawned or type(entity.enemy) ~= "table" then
    return false
  end
  local st = M._tunnel
  st.dropped = st.dropped + 1
  tunnel_log(st.dropped, "[TUNNEL_SYNC] client tunnel exit of id=%s %s dropped, the host's "
    .. "spawn places it (tick=%d, dropped=%d)", tostring(entity.id),
    clip(entity.template_name, 40), tick, st.dropped)
  return true
end

-- Take e out of the pending removals, so do_tick can't remove it again
-- after the host's copy has taken its id.
local function take_pending_removal(store, e)
  local list = store.pending_removals
  if e.pending_removal and type(list) == "table" then
    for i = #list, 1, -1 do
      if list[i] == e then table.remove(list, i) end
    end
  end
  e.pending_removal = nil
end

-- Client, between ticks: the old copy under a host exit's id leaves now, as
-- the tunnel's pick takes an enemy. Modifiers go first, while the old copy
-- still holds the id (their remove scripts look the target up by id). True
-- when it is out of store.entities.
local function retire_walking_copy(old, store, simulation)
  local doomed = {}
  for _, e in pairs(store.entities) do
    if e ~= old and ((type(e.modifier) == "table" and e.modifier.target_id == old.id)
        or (type(e.aura) == "table" and e.aura.track_source
          and e.aura.source_id == old.id)) then
      doomed[#doomed + 1] = e
    end
  end
  table.sort(doomed, function(a, b) return a.id < b.id end)
  doomed[#doomed + 1] = old
  local U = package.loaded["utils"] or package.loaded["all.utils"]
  if type(U) == "table" and type(U.unblock_all) == "function"
      and type(old.enemy) == "table" and type(old.enemy.blockers) == "table" then
    U.unblock_all(store, old)
  end
  for _, e in ipairs(doomed) do
    take_pending_removal(store, e)
    simulation:remove_entity(e)
  end
  return store.entities[old.id] ~= old
end

--------------------------------------------------------------------------------
-- Tunnel waits, client
--
-- A copy ahead of the host's can reach the mouth first and be tunnelled while
-- the host's dies there. The host sends the tick k its tunnel picked an enemy
-- (host_corrections "tunnel"), held to k on the client. After the tick's
-- systems (the pick queued the removal, do_tick has not run it yet):
-- - a copy the client's tunnel picks at or after the host's k goes in as
--   before (followed): a normal trip, nothing held;
-- - a copy picked before the host's k comes back out of the picked list: the
--   removal is taken back and the copy stands at the mouth, script stopped
--   (the pick set co = nil, runs = 0). It leaves by:
--   - the host's entry at k: back in the tunnel, removed at k + 1 as the
--     host's copy is (entered);
--   - the host's death: health.dead, the script runs again and plays it (died);
--   - the host's exit spawn: the retire in insert_spawns (exit);
--   - TUNNEL_WAIT_MAX_S game seconds: back in the tunnel (timed_out).
-- The pick already took its modifiers, auras and blockers; those stay off.
--------------------------------------------------------------------------------

-- The level's tunnels (level data, local on both sides), found again when
-- the store changes or RESCAN_TICKS pass (level entry and restart start a
-- new M._tunnel).
local function tunnel_list(st, store)
  local now = store.tick
  if st.tunnels_store ~= store or st.scan_tick == nil
      or now >= st.scan_tick + M.TUNNEL_RESCAN_TICKS then
    local list = {}
    for _, e in pairs(store.entities) do
      if type(e.tunnel) == "table" and type(e.tunnel.picked_enemies) == "table" then
        list[#list + 1] = e
      end
    end
    table.sort(list, function(a, b) return a.id < b.id end)
    st.tunnels, st.tunnels_store, st.scan_tick = list, store, now
  end
  return st.tunnels
end

local function tunnel_wait_close(st, id, kind)
  st.waits[id] = nil
  st.open = st.open - 1
  st[kind] = st[kind] + 1
  log.debug("[TUNNEL_SYNC] client copy id=%s wait ends: %s (open=%d)", tostring(id), kind,
    st.open)
end

-- The simulation running `store`, or nil (level-load gap).
local function tunnel_sim(store)
  local sim = M.lockstep and M.lockstep.simulation
  if type(sim) == "table" and sim.store == store then return sim end
  return nil
end

-- A waiting copy goes back into its tunnel: the pick's own removal, late. Its tunnel exit later is dropped as before
-- (tunnel_copy_dropped) and the host's exit spawn places the copy.
local function tunnel_take(sim, rec)
  local e = rec.e
  rec.p._mp_seen = true
  rec.list[#rec.list + 1] = rec.p
  if type(e.count_group) == "table" then e.count_group.in_limbo = true end
  if type(e.ui) == "table" then e.ui.can_click = false end
  sim:queue_remove_entity(e)
end

--------------------------------------------------------------------------------
-- Fairy trails, both sides
--
-- KRO's trails pick as the mine does, but the enemy rides a nav_faerie queued
-- in the same pass, with no picked_enemies entry, and is re-queued at the end.
-- A pick is a nav_faerie still in store.pending_inserts after the tick: the
-- trail queues it in main_script of k and do_tick k + 1 inserts it. The host
-- sends it as a tunnel entry; a client wait is the tunnel's, holding the
-- faerie unqueued instead of a picked-list entry.
--------------------------------------------------------------------------------
M.TRAIL_CARRIER = "nav_faerie"

-- This tick's trail picks: carriers still queued, or nil.
local function trail_picks(store)
  local list = store.pending_inserts
  if type(list) ~= "table" then return nil end
  local out = nil
  for i = 1, #list do
    local f = list[i]
    if type(f) == "table" and f.template_name == M.TRAIL_CARRIER
        and type(f.faerie_enemy) == "table" then
      out = out or {}
      out[#out + 1] = f
    end
  end
  return out
end

-- Client: a trail pick of e taken back: its faerie leaves the queue unrun
-- and the copy's removal is cancelled. The copy stands, script stopped.
local function trail_undo(store, f, e)
  local list = store.pending_inserts
  for i = #list, 1, -1 do
    if list[i] == f then table.remove(list, i) end
  end
  take_pending_removal(store, e)
  if type(e.count_group) == "table" then e.count_group.in_limbo = nil end
  if type(e.ui) == "table" then e.ui.can_click = true end
end

-- A waiting copy goes onto its trail: the pick, late. Its faerie is queued
-- again as the trail queued it and the copy leaves at the next do_tick.
local function trail_take(sim, rec)
  local e, list = rec.e, sim.store.pending_inserts
  list[#list + 1] = rec.f
  if type(e.count_group) == "table" then e.count_group.in_limbo = true end
  if type(e.ui) == "table" then e.ui.can_click = false end
  sim:queue_remove_entity(e)
end

local function wait_take(sim, rec)
  if rec.f then trail_take(sim, rec) else tunnel_take(sim, rec) end
end

-- Host entries kept for copies still walking go when their copy is gone,
-- dead, replaced, or TUNNEL_NOTE_KEEP_S old.
local function tunnel_notes_purge(st, store)
  for id, rec in pairs(st.notes) do
    local e = rec.e
    if store.entities[id] ~= e or (type(e.health) == "table" and e.health.dead)
        or store.tick_ts - rec.ts > M.TUNNEL_NOTE_KEEP_S then
      st.notes[id] = nil
      st.notes_n = st.notes_n - 1
    end
  end
end

-- Client, at the host tick k its tunnel picked enemy `id` (held to k).
local function tunnel_entry_apply(note, store)
  local st = M._tunnel
  local id = note.id
  local e = type(store.entities) == "table" and store.entities[id]
  if type(e) ~= "table" or not e._host_spawned or type(e.enemy) ~= "table"
      or (type(e.health) == "table" and e.health.dead) then
    st.note_absent = st.note_absent + 1
    log.debug("[TUNNEL_SYNC] host entry of id=%d k=%d: no live copy here", id, note.k)
    return
  end
  local rec = st.waits[id]
  if rec and rec.e == e then
    local sim = tunnel_sim(store)
    if not sim then return end   -- the wait's own cap or death ends it
    wait_take(sim, rec)
    tunnel_wait_close(st, id, "entered")
    log.debug("[TUNNEL_SYNC] client copy id=%d entered with the host's (k=%d, held %.2f s)",
      id, note.k, store.tick_ts - rec.ts)
    return
  end
  if st.notes[id] == nil then
    if st.notes_n >= M.TUNNEL_NOTE_MAX then
      st.note_full = st.note_full + 1
      log.debug("[TUNNEL_SYNC] host entry of id=%d not kept: %d kept", id, st.notes_n)
      return
    end
    st.notes_n = st.notes_n + 1
  end
  st.notes[id] = {e = e, ts = store.tick_ts}
end

-- Client: this tick's trail picks of host copies, as the tunnel's below.
local function trail_wait_scan(st, store, picks)
  for _, f in ipairs(picks) do
    local e = f.faerie_enemy
    if e._host_spawned and type(e.enemy) == "table" and store.entities[e.id] == e then
      local rec = st.waits[e.id]
      if rec then
        -- picked again while it waits: this faerie goes too, the wait stays
        if rec.e == e then trail_undo(store, f, e) end
      elseif st.notes[e.id] then
        -- the host's copy went on first: the trail takes this one now
        st.notes[e.id] = nil
        st.notes_n = st.notes_n - 1
        st.followed = st.followed + 1
      elseif st.open >= M.TUNNEL_WAIT_MAX then
        st.overflow = st.overflow + 1
        tunnel_log(st.overflow, "[TUNNEL_SYNC] client copy id=%s %s: no wait slot, the "
          .. "trail takes it (open=%d, overflow=%d)", tostring(e.id),
          clip(e.template_name, 40), st.open, st.overflow)
      else
        trail_undo(store, f, e)
        st.waits[e.id] = {e = e, ts = store.tick_ts, f = f}
        st.open = st.open + 1
        st.waited = st.waited + 1
        tunnel_log(st.waited, "[TUNNEL_SYNC] client copy id=%s %s waits at the trail mouth "
          .. "(%.0f,%.0f) for the host (tick=%d, waited=%d)", tostring(e.id),
          clip(e.template_name, 40), e.pos and e.pos.x or 0, e.pos and e.pos.y or 0,
          store.tick, st.waited)
      end
    end
  end
end

-- Client, after a tick's systems (after_do_tick).
function M.tunnel_wait_tick(store)
  local st = M._tunnel
  if M.is_host or type(store) ~= "table" or type(store.entities) ~= "table" then return end
  if st.notes_n > 0 then tunnel_notes_purge(st, store) end
  for _, te in ipairs(tunnel_list(st, store)) do
    local picked = te.tunnel.picked_enemies
    for i = #picked, 1, -1 do
      local p = picked[i]
      local e = type(p) == "table" and p.entity or nil
      if type(e) == "table" and e._host_spawned and type(e.enemy) == "table"
          and not p._mp_seen and store.entities[e.id] == e and not st.waits[e.id] then
        if st.notes[e.id] then
          -- the host's copy went in first: the tunnel takes this one now
          p._mp_seen = true
          st.notes[e.id] = nil
          st.notes_n = st.notes_n - 1
          st.followed = st.followed + 1
        elseif st.open >= M.TUNNEL_WAIT_MAX then
          p._mp_seen = true
          st.overflow = st.overflow + 1
          tunnel_log(st.overflow, "[TUNNEL_SYNC] client copy id=%s %s: no wait slot, the "
            .. "tunnel takes it (open=%d, overflow=%d)", tostring(e.id),
            clip(e.template_name, 40), st.open, st.overflow)
        else
          table.remove(picked, i)
          take_pending_removal(store, e)
          if type(e.count_group) == "table" then e.count_group.in_limbo = nil end
          if type(e.ui) == "table" then e.ui.can_click = true end
          st.waits[e.id] = {e = e, ts = store.tick_ts, p = p, list = picked}
          st.open = st.open + 1
          st.waited = st.waited + 1
          tunnel_log(st.waited, "[TUNNEL_SYNC] client copy id=%s %s waits at the tunnel mouth "
            .. "(%.0f,%.0f) for the host (tick=%d, waited=%d)", tostring(e.id),
            clip(e.template_name, 40), e.pos and e.pos.x or 0, e.pos and e.pos.y or 0,
            store.tick, st.waited)
        end
      end
    end
  end
  local picks = trail_picks(store)   -- fairy trails
  if picks then trail_wait_scan(st, store, picks) end
  if st.open == 0 then return end
  local ids = {}
  for id in pairs(st.waits) do ids[#ids + 1] = id end
  table.sort(ids)
  local sim = tunnel_sim(store)
  for _, id in ipairs(ids) do
    local rec = st.waits[id]
    local e = rec.e
    if store.entities[id] ~= e then
      tunnel_wait_close(st, id, "other")
    elseif type(e.health) == "table" and e.health.dead then
      local ms = e.main_script
      if type(ms) == "table" and ms.co == nil and ms.runs == 0 then ms.runs = 1 end
      tunnel_wait_close(st, id, "died")
    elseif store.tick_ts - rec.ts >= M.TUNNEL_WAIT_MAX_S and sim then
      wait_take(sim, rec)
      tunnel_wait_close(st, id, "timed_out")
      tunnel_log(st.timed_out, "[TUNNEL_SYNC] client copy id=%s %s timed out at the tunnel "
        .. "mouth after %.1f s, the tunnel takes it (timed_out=%d)", tostring(id),
        clip(e.template_name, 40), store.tick_ts - rec.ts, st.timed_out)
    end
  end
end

-- The level line (victory, defeat, or reset when neither came): the host's
-- entries sent; the client's exits, retires and waits.
local function log_tunnel_total(reason)
  local st = M._tunnel
  if st.logged then return end
  if M.is_host then
    if st.sent == 0 then return end
    st.logged = true
    log.info("[TUNNEL_SYNC] host level end (%s): tunnel entries sent=%d", tostring(reason),
      st.sent)
    return
  end
  if st.dropped + st.retired + st.retire_failed + st.waited + st.overflow + st.followed
      + st.note_full + st.note_absent == 0 then
    return
  end
  st.logged = true
  log.info("[TUNNEL_SYNC] client level end (%s): own exits dropped=%d walking copies "
    .. "retired=%d retire_failed=%d tunnel followed=%d waited=%d entered=%d exit=%d died=%d "
    .. "timed_out=%d other=%d open=%d overflow=%d host entries kept=%d full=%d absent=%d",
    tostring(reason), st.dropped, st.retired, st.retire_failed, st.followed, st.waited,
    st.entered, st.exit, st.died, st.timed_out, st.other, st.open, st.overflow, st.notes_n,
    st.note_full, st.note_absent)
end

--------------------------------------------------------------------------------
-- Mercenaries: the camp's soldier is the host's.
--
-- The host sends a camp's new soldier as a host spawn with `bh` = the camp's
-- holder_id. The client's own is never inserted; the host's copy joins this
-- side's camp on that plot, keeping barrack identity (holder and slot). A copy
-- whose camp is not here yet waits up to MERC_HOLD_TICKS, then is dropped.
--------------------------------------------------------------------------------

M.MERC_HOLD_TICKS = 120      -- client: past its stamp, a copy waits this long for its camp
-- Client: due copies that may wait for a camp at once (KR1 fields at most
-- 16); extra ones are dropped at once.
M.MAX_MERC_WAITING = 16
-- Client: a due Origins boss copy whose level sets fields after create
-- waits up to this long past its stamp for this side's own blocked boss,
-- then goes in without them. One boss a level; more go in at once.
M.BOSS_COPY_HOLD_TICKS = 120
M.MAX_BOSS_COPY_WAITING = 2
M.BOSS_COPY_INFO_MAX = 8     -- "goes in without" info lines per level entry, then debug
M.MAX_CAMP_SOLDIERS = 8      -- client: list length a copy may join (KR1 camps hold 4 and 1)
M.MERC_INFO_MAX = 40         -- [MERC] info lines per level entry, then debug
M.MAX_HOLDER_LEN = 16        -- holder ids as combat_events holder_ok takes them
M.MAX_HOLDER_NUMBER = 1000000

local function new_merc_stats()
  return {sent = 0, attached = 0, blocked = 0, dropped = 0, lines = 0, logged = false,
    boss_lines = 0}
end
M._merc = new_merc_stats()

local function merc_log(fmt, ...)
  local st = M._merc
  st.lines = st.lines + 1
  local write = st.lines <= M.MERC_INFO_MAX and log.info or log.debug
  write(fmt, ...)
end

local function merc_holder_ok(v)
  if type(v) == "string" then
    return #v >= 1 and #v <= M.MAX_HOLDER_LEN and v:match("^[%w_]+$") ~= nil
  end
  return type(v) == "number" and v == math.floor(v) and v >= 0 and v <= M.MAX_HOLDER_NUMBER
end

-- Camp template -> what it sells, or nil when command_exec is absent.
local function mercenary_camps()
  local cx = package.loaded["mod.hooks.command_exec"]
  local t = type(cx) == "table" and cx.MERCENARY_CAMPS or nil
  return type(t) == "table" and t or nil
end

-- Whether camp template `camp_tn` sells soldier `soldier`. A camp maps to one
-- soldier name or to a set {[soldier] = true} (a KRF camp sells two).
local function camp_sells(camps, camp_tn, soldier)
  local v = camps[camp_tn]
  if type(v) == "table" then return type(soldier) == "string" and v[soldier] == true end
  return v ~= nil and v == soldier
end

-- The mercenary camp a soldier being queued names (its soldier.tower_id,
-- set by the camp's script before its queue_insert), or nil.
local function queued_merc_camp(entity, store)
  local camps = mercenary_camps()
  local s = entity.soldier
  if not camps or type(s) ~= "table" or s.tower_id == nil or entity.reinforcement then
    return nil
  end
  local ents = type(store) == "table" and store.entities
  local camp = type(ents) == "table" and ents[s.tower_id] or nil
  if type(camp) == "table" and type(camp.tower) == "table" and type(camp.barrack) == "table"
      and merc_holder_ok(camp.tower.holder_id)
      and camp_sells(camps, camp.template_name, entity.template_name) then
    return camp
  end
  return nil
end

-- Client: this side's live mercenary camps by holder id, from one pass over
-- the store. Built at most once per release or insert call, never once per
-- copy, and never kept across calls: a camp built or
-- sold since the last call must count.
local function merc_camp_map(store)
  local camps, map = mercenary_camps(), {}
  if not camps or type(store.entities) ~= "table" then return map end
  for _, e in pairs(store.entities) do
    if type(e) == "table" and type(e.tower) == "table" and e.tower.holder_id ~= nil
        and camps[e.template_name] ~= nil and not e.pending_removal
        and type(e.barrack) == "table" and type(e.barrack.soldiers) == "table"
        and map[e.tower.holder_id] == nil then
      map[e.tower.holder_id] = e
    end
  end
  return map
end

-- The camp in `map` on data.bh that sells data.template, or nil.
local function merc_map_camp(map, data)
  local camp, camps = map[data.bh], mercenary_camps()
  if camp and camps and camp_sells(camps, camp.template_name, data.template) then return camp end
  return nil
end

-- Host: a camp's new soldier goes to the client as a host spawn on its plot.
local function send_merc(entity, camp, tick)
  local data = serialize_entity(entity, tick)
  data.bh = camp.tower.holder_id
  table.insert(M._pending_spawns, data)
  local st = M._merc
  st.sent = st.sent + 1
  merc_log("[MERC] host sent id=%s %s camp h:%s tick=%d (sent=%d)", tostring(entity.id),
    clip(entity.template_name, 40), clip(data.bh, 16), tick, st.sent)
end

--------------------------------------------------------------------------------
-- Tower units made by another entity.
--
-- E.g. KRF's necromancer skeletons: tower_id set but never in its barrack.
-- They go the hero-summon way (host spawn, host id), with `tw` = its tower's
-- holder so this side's tower counts the copy. Soldiers made by the tower's
-- own script, an entity it owns, or upgrades stay as they are.
--------------------------------------------------------------------------------

M.TOWER_UNIT_INFO_MAX = 20   -- [TOWER_UNIT] info lines per level entry, then debug
M.LOST_TOWER_ID = -1         -- client: copy's tower_id when its tower is gone here

function M.new_tower_unit_stats()
  return {sent = 0, blocked = 0, attached = 0, lost = 0, lines = 0}
end
M._tower_units = M.new_tower_unit_stats()

function M.tower_unit_log(fmt, ...)
  local st = M._tower_units
  st.lines = st.lines + 1
  local write = st.lines <= M.TOWER_UNIT_INFO_MAX and log.info or log.debug
  write(fmt, ...)
end

-- The tower a soldier names: tower_id is an id, or the tower table itself.
function M.named_tower(entity, store)
  local tid = entity.soldier.tower_id
  if type(tid) == "table" then return tid end
  local ents = type(store) == "table" and store.entities
  return type(ents) == "table" and ents[tid] or nil
end

-- True for a soldier with a tower_id that a script other than its tower's
-- (or one its tower owns) is queuing now.
function M.off_tower_soldier(entity, store)
  local s = entity.soldier
  if type(s) ~= "table" or s.tower_id == nil or entity.reinforcement then return false end
  local maker = rawget(_G, "_mp_current_script_entity")
  if type(maker) ~= "table" or maker == entity then return false end
  local tower = M.named_tower(entity, store)
  if maker.id == s.tower_id or (tower ~= nil and (maker == tower or maker.owner == tower)) then
    return false
  end
  return true
end

-- Client: this side's live towers by holder id, from one store pass. Built
-- at most once per insert_spawns call, never once per copy.
function M.tower_holder_map(store)
  local map = {}
  if type(store) ~= "table" or type(store.entities) ~= "table" then return map end
  for _, e in pairs(store.entities) do
    if type(e) == "table" and type(e.tower) == "table" and e.tower.holder_id ~= nil
        and not e.pending_removal and map[e.tower.holder_id] == nil then
      map[e.tower.holder_id] = e
    end
  end
  return map
end

-- Client: the copy names this side's tower on holder `tw` (from `towers`,
-- tower_holder_map), as the host's names its own; LOST_TOWER_ID when there
-- is none here (sold meanwhile).
function M.attach_tower_unit(entity, data, towers)
  local tw = data.tw
  local tower = merc_holder_ok(tw) and type(towers) == "table" and towers[tw] or nil
  local st = M._tower_units
  entity.soldier.tower_id = tower and tower.id or M.LOST_TOWER_ID
  if tower then st.attached = st.attached + 1 else st.lost = st.lost + 1 end
  M.tower_unit_log("[TOWER_UNIT] client copy id=%s %s on h:%s %s (attached=%d lost=%d)",
    tostring(data.id), clip(data.template, 40), clip(tw, 16),
    tower and "joined" or "no tower here", st.attached, st.lost)
end

-- A Frontiers enemy a level script waits on: the host follows
-- its phase, the client keeps its own blocked one for the host's phases.
local function note_phase_enemy(entity, tick, store)
  local ce = package.loaded["mod.hooks.combat_events"]
  if type(ce) == "table" and type(ce.note_phase_enemy) == "function" then
    pcall(ce.note_phase_enemy, entity, tick, store)
  end
end

-- Client: the camp's own soldier is never inserted; it leaves the list it
-- was just appended to (scripts.lua:2021), before the camp re-forms it.
local function block_own_merc(entity, camp, tick)
  local list = camp.barrack.soldiers
  if type(list) == "table" then
    for i = #list, 1, -1 do
      if list[i] == entity then table.remove(list, i) end
    end
  end
  M._spawns_blocked = M._spawns_blocked + 1
  local st = M._merc
  st.blocked = st.blocked + 1
  log.debug("[MERC] client camp h:%s own %s blocked, the host's copy joins it (tick=%d)",
    clip(camp.tower.holder_id, 16), clip(entity.template_name, 40), tick)
end

local function drop_merc(data, now_tick, why)
  local st = M._merc
  st.dropped = st.dropped + 1
  merc_log("[MERC] dropped host copy id=%s %s camp h:%s: %s (stamp=%s tick=%d dropped=%d)",
    tostring(data.id), clip(data.template, 40), clip(data.bh, 16), why, tostring(data.tick),
    now_tick, st.dropped)
end

-- Client: the copy joins the camp as the camp's script adds its own soldier
-- (scripts.lua:2021-2033): tower_id, list append, the list's formation and
-- a new rally. The host's `rally` was captured before its formation, so the
-- formation is computed here. Returns the copy's slot.
local function attach_to_camp(entity, camp)
  local b = camp.barrack
  entity.soldier.tower_id = camp.id
  b.soldiers[#b.soldiers + 1] = entity
  local U = package.loaded["utils"] or package.loaded["all.utils"]
  if type(U) == "table" and type(U.rally_formation_position) == "function" then
    for i, s in ipairs(b.soldiers) do
      if type(s) == "table" and type(s.nav_rally) == "table" then
        s.nav_rally.pos, s.nav_rally.center = U.rally_formation_position(i, b)
      end
    end
  else
    log.error("[MERC] utils.rally_formation_position missing, copy keeps the host's rally")
  end
  if type(entity.nav_rally) == "table" then entity.nav_rally.new = true end
  return #b.soldiers
end

-- The level line (victory, defeat, or reset when neither came).
local function log_merc_total(reason)
  local st = M._merc
  if st.logged or st.sent + st.attached + st.blocked + st.dropped == 0 then return end
  st.logged = true
  if M.is_host then
    log.info("[MERC] host level end (%s): sent=%d", tostring(reason), st.sent)
  else
    log.info("[MERC] client level end (%s): attached=%d own blocked=%d dropped=%d",
      tostring(reason), st.attached, st.blocked, st.dropped)
  end
end

-- One line per template that stood or had a spawner waypoint
-- (host sent, client applied or refused), at most MAX_RAISE_TEMPLATES, then
-- one `other` line.
local function log_raise_total(reason)
  local st = M._raise
  if st.logged or (st.n == 0 and st.other == 0 and st.mr + st.mr_own == 0) then return end
  st.logged = true
  local role = M.is_host and "host" or "client"
  -- Equal counts and sums = the copies took the host's range.
  if M.is_host and st.mr > 0 then
    log.info("[LEVEL_FIELDS] host level end (%s): mr sent=%d sum=%.1f", tostring(reason),
      st.mr, st.mr_sum)
  elseif not M.is_host and st.mr + st.mr_own > 0 then
    log.info("[LEVEL_FIELDS] client level end (%s): mr took=%d own=%d sum=%.1f",
      tostring(reason), st.mr, st.mr_own, st.mr_sum)
  end
  local names = {}
  for t in pairs(st.by) do names[#names + 1] = t end
  table.sort(names)
  for _, t in ipairs(names) do
    local row = st.by[t]
    log.info("[SPAWN_RAISE] %s level end (%s): %s raise=%d refused=%d fw=%d fw_refused=%d",
      role, tostring(reason), clip(t, 40), row.raise, row.refused, row.fw, row.fw_refused)
  end
  if st.other > 0 then
    log.info("[SPAWN_RAISE] %s level end (%s): other templates=%d", role, tostring(reason),
      st.other)
  end
end

-- Spawn lead, both sides. A queued enemy stamped `_mp_insert_at` waits in
-- store.pending_inserts until store.tick reaches the stamp, so both insert it
-- at the start of stamp+1. do_tick's insert loop empties the list, so
-- not-due entries leave just before it and a one-shot proxy on the first
-- update system puts them back before any system runs (the victory check and
-- kill_all_enemies read pending_inserts). While the proxy is up, a host enemy
-- queued inside the insert loop joins its held list. A proxy left by a tick
-- that threw is undone next call.
M._insert_loop_proxy = nil

local function undo_spawn_proxy(simulation)
  if M._insert_loop_proxy and M._insert_loop_proxy.sim == simulation then
    M._insert_loop_proxy = nil
  end
  local systems = simulation.systems_on_update
  local proxy = type(systems) == "table" and systems[1]
  if type(proxy) ~= "table" or not proxy._mp_spawn_proxy then return end
  systems[1] = proxy.real
  local list = simulation.store and simulation.store.pending_inserts
  if type(list) ~= "table" or #proxy.held == 0 then return end
  local back = {}
  for _, e in ipairs(proxy.held) do back[#back + 1] = e end
  for _, e in ipairs(list) do back[#back + 1] = e end
  for i, e in ipairs(back) do list[i] = e end
  proxy.held = {}
end

local function spawn_proxy_update(proxy, ...)
  undo_spawn_proxy(proxy.sim)
  return proxy.real:on_update(...)
end

local function hold_lead_spawns(simulation)
  undo_spawn_proxy(simulation)
  local store = simulation.store
  local list = store and store.pending_inserts
  local systems = simulation.systems_on_update
  if type(list) ~= "table" or type(systems) ~= "table" or type(systems[1]) ~= "table" then
    return 0
  end
  local now = store.tick or 0
  local any = false
  for _, e in ipairs(list) do
    local at = e._mp_insert_at
    if at and at > now and at - now <= M.SPAWN_LEAD_TICKS and not e.pending_removal then
      any = true
      break
    end
  end
  local held = {}
  if any then
    local keep = {}
    for _, e in ipairs(list) do
      local at = e._mp_insert_at
      if at and at > now and at - now <= M.SPAWN_LEAD_TICKS and not e.pending_removal then
        held[#held + 1] = e
      else
        e._mp_insert_at = nil
        keep[#keep + 1] = e
      end
    end
    for i = #list, 1, -1 do list[i] = nil end
    for i, e in ipairs(keep) do list[i] = e end
  end
  local real = systems[1]
  local proxy = {_mp_spawn_proxy = true, real = real, held = held, name = real.name,
    sim = simulation, on_update = spawn_proxy_update}
  systems[1] = proxy
  M._insert_loop_proxy = proxy
  return #held
end

-- Host: an enemy just queued inside do_tick's insert loop (a polymorph's
-- sheep, from the mod's insert) would go in this same
-- tick; it joins the held list instead and waits for its stamp like the rest.
local function hold_loop_capture(simulation, entity)
  local proxy = M._insert_loop_proxy
  if not proxy or proxy.sim ~= simulation then return end
  local list = simulation.store and simulation.store.pending_inserts
  if type(list) == "table" and list[#list] == entity then
    list[#list] = nil
    proxy.held[#proxy.held + 1] = entity
  end
end

function M.hook_simulation(simulation)
  if not simulation then return end
  if M._simulation_hooked then return end

  M._original_queue_insert = simulation.queue_insert_entity
  M._original_insert = simulation.insert_entity

  -- Shared filter for both queue_insert_entity and insert_entity.
  -- Both entry points go through the same host-authority logic.
  -- The game uses insert_entity() for powers (fireballs, reinforcements)
  -- and queue_insert_entity() for everything else (enemies, bullets, FX).
  local function entity_insert_filter(self, entity, original_fn)
    if not entity then
      return original_fn(self, entity)
    end

    if not M.enabled then
      return original_fn(self, entity)
    end

    -- Entities tagged _mp_approved are pre-approved (from apply_spawns, combat events).
    -- Skip ALL filtering — they must pass through unconditionally.
    if entity._mp_approved then
      -- Client: a host copy the game queues again is a tunnel exit.
      if tunnel_copy_dropped(entity, sim_tick(self)) then return end
      return host_entity_insert(self, entity, original_fn)
    end

    -- Client crash guard: an entity from an unloaded template can have nil
    -- hp_max, which crashes the health systems; fill it at insertion. The host
    -- owns its death, so a placeholder is harmless. A hero whose own insert
    -- levels it up is left alone (its insert fills hp_max first).
    local hero = entity.hero
    local script = entity.main_script
    local levels_itself = type(hero) == "table" and type(hero.fn_level_up) == "function"
      and type(script) == "table" and type(script.insert) == "function"
    if not M.is_host and entity.health and entity.health.hp_max == nil
        and not levels_itself then
      entity.health.hp_max = entity.health.hp_max or entity.health.hp or 1
      entity.health.hp = entity.health.hp or entity.health.hp_max
      -- Without the host's real hp_max the bar would render giant once the
      -- host's true hp arrives.
      if entity.health_bar then entity.health_bar.hidden = true end
      M._warned_nil_hp = M._warned_nil_hp or {}
      local wt = entity.template_name or "?"
      if not M._warned_nil_hp[wt] then
        M._warned_nil_hp[wt] = true
        -- Dump component keys once per template (diagnostics).
        local keys = {}
        for k in pairs(entity) do keys[#keys + 1] = tostring(k) end
        table.sort(keys)
        log.error("Sanitized nil health at insert: tmpl=%s hp=%s hp_max=%s "
          .. "soldier=%s reinforcement=%s DESYNC-RISK(locally simulated) components={%s}",
          wt, tostring(entity.health.hp), tostring(entity.health.hp_max),
          tostring(entity.soldier ~= nil), tostring(entity.reinforcement ~= nil),
          table.concat(keys, ","))
      end
    end

    M._diag_entity_creations = M._diag_entity_creations + 1
    local tmpl = entity.template_name or "?"
    local eid = entity.id or 0

    -- Log E.last_id periodically to track divergence
    local E_ref
    pcall(function() E_ref = package.loaded["entity_db"] or rawget(_G, "E") end)
    local last_id = E_ref and E_ref.last_id or -1

    -- A mercenary camp's new soldier: the host's goes to the
    -- client with its plot; the client's own is never inserted.
    local camp = entity.soldier and queued_merc_camp(entity,
      self and self.store or (M.lockstep and M.lockstep.store))
    if camp then
      if M.is_host then
        send_merc(entity, camp, sim_tick(self))
        return original_fn(self, entity)
      end
      block_own_merc(entity, camp, sim_tick(self))
      return
    end

    -- Only sync wave-spawned enemies (have nav_path + health, not hero/tower/soldier)
    -- Everything else passes through locally
    if is_synced_entity_by_components(entity) then
      if M.is_host then
        -- HOST: spawn normally AND queue notification for clients
        M._diag_synced_creations_host = M._diag_synced_creations_host + 1
        local spawn_tick = sim_tick(self)
        -- A queued enemy goes in SPAWN_LEAD_TICKS later on both sides
        -- (hold_lead_spawns); a direct insert stays immediate.
        local stamp = spawn_tick
        if original_fn == M._original_queue_insert then
          stamp = spawn_tick + M.SPAWN_LEAD_TICKS
          entity._mp_insert_at = stamp
        end
        log.info("[DIAG:SPAWN_HOST] SYNCED id=%d tmpl=%s pos=(%.0f,%.0f) E.last_id=%d nav_pi=%s "
          .. "tick=%d stamp=%d",
          eid, tmpl,
          entity.pos and entity.pos.x or 0, entity.pos and entity.pos.y or 0,
          last_id,
          tostring(entity.nav_path and entity.nav_path.pi or "nil"),
          spawn_tick, stamp)
        -- Serialize BEFORE the original runs: the client replays on_queue /
        -- on_insert from this same pre-queue state at the same tick.
        -- Rebalanced HP scales here, host only, so the packet carries the
        -- scaled hp_max; a no-op under Classic.
        pcall(function() require("mod.coop.rebal").on_enemy_spawn(entity, true) end)
        local data = serialize_entity(entity, stamp)
        -- A level sleeper or holding boss is followed; a
        -- sleeper's copy sleeps too (`sl`).
        local ce = package.loaded["mod.hooks.combat_events"]
        if type(ce) == "table" and type(ce.note_level_enemy) == "function" then
          local ok, sl = pcall(ce.note_level_enemy, entity)
          if ok and sl == true then data.sl = true end
        end
        -- A Frontiers boss whose teleports the client's copy takes.
        if type(ce) == "table" then
          pcall(function() boss_mirror().note_host_enemy(ce, entity, self.store) end)
        end
        table.insert(M._pending_spawns, data)
        note_phase_enemy(entity, spawn_tick, self.store)
        original_fn(self, entity)
        if stamp ~= spawn_tick then hold_loop_capture(self, entity) end
        return
      else
        -- CLIENT: BLOCK the spawn. Only host-sent entities get created.
        M._spawns_blocked = M._spawns_blocked + 1
        -- Each mirrored spider egg's copy makes 3: info for the first
        -- SPAWN_BLOCK_LOG_MAX per level entry, then debug.
        M._spawn_block_log_n = M._spawn_block_log_n + 1
        local write = M._spawn_block_log_n <= M.SPAWN_BLOCK_LOG_MAX and log.info or log.debug
        write("[DIAG:SPAWN_BLOCK] BLOCKED id=%d tmpl=%s E.last_id=%d [total=%d]",
          eid, tmpl, last_id, M._spawns_blocked)
        note_phase_enemy(entity, sim_tick(self), self.store)
        return
      end
    end

    -- KRO L03 river objects: the host's go to the client with
    -- the stamp an enemy gets; the client's own never go in.
    if M.river_object(entity) then
      if M.is_host then
        local spawn_tick = sim_tick(self)
        local stamp = spawn_tick
        if original_fn == M._original_queue_insert then
          stamp = spawn_tick + M.SPAWN_LEAD_TICKS
          entity._mp_insert_at = stamp
        end
        M.river_log("[RIVER] host sent %s id=%d tick=%d stamp=%d", tmpl, eid, spawn_tick, stamp)
        table.insert(M._pending_spawns, serialize_entity(entity, stamp))
        original_fn(self, entity)
        if stamp ~= spawn_tick then hold_loop_capture(self, entity) end
        return
      end
      M._spawns_blocked = M._spawns_blocked + 1
      M.river_log("[RIVER] client's own %s blocked at tick %d (the host's comes)", tmpl,
        sim_tick(self))
      return
    end

    -- Cross-game tower buffs: client drops its own, host scales KR1 mage shots.
    if not M.is_host and entity.modifier and M.CLIENT_DROP_TOWER_BUFFS[tmpl] then
      M._spawns_blocked = M._spawns_blocked + 1
      note_xbuff("r3", "dropped local id=%d tmpl=%s target=%s", eid, tmpl,
        tostring(entity.modifier.target_id))
      return
    end
    if M.is_host then
      local ok, err = pcall(scale_kr1_mage_shot, entity, self and self.store
        or (M.lockstep and M.lockstep.store))
      if not ok then
        M._xbuff.fail = M._xbuff.fail + 1
        if M._xbuff.fail == 1 then   -- once per level, not per shot
          log.error("[XBUFF] mage shot scale failed: %s", tostring(err))
        end
      end
    end

    -- CLIENT: a host-only enemy modifier this side's copy queued.
    if not M.is_host and entity.modifier and (M.HOST_ONLY_ENEMY_MODIFIERS[tmpl]
        or (M.HOST_ONLY_SOLDIER_MODIFIERS[tmpl] and M.modifier_soldier_target(entity,
          (self and self.store) or (M.lockstep and M.lockstep.store)))) then
      M._own_cast_blocked = M._own_cast_blocked + 1
      local write = M._own_cast_blocked <= M.OWN_CAST_LOG_MAX and log.info or log.debug
      write("[BUFF] client copy's own %s blocked (#%d this level; the host's comes "
        .. "as host_buff)", tmpl, M._own_cast_blocked)
      return
    end
    -- CLIENT: a hero buff this side's hero copy cast on a hero.
    if not M.is_host and entity.modifier and M.HOST_ONLY_HERO_MODIFIERS[tmpl]
        and M.modifier_hero_target(entity, (self and self.store)
          or (M.lockstep and M.lockstep.store)) then
      M._own_hero_cast_blocked = M._own_hero_cast_blocked + 1
      local write = M._own_hero_cast_blocked <= M.OWN_CAST_LOG_MAX and log.info or log.debug
      write("[BUFF] client hero copy's own %s on id=%s blocked (#%d this level; the host's "
        .. "comes as host_buff)", tmpl, tostring(entity.modifier.target_id),
        M._own_hero_cast_blocked)
      return
    end

    -- Everything else: local (FX, towers, heroes, soldiers, projectiles, modifiers...)
    M._diag_local_creations = M._diag_local_creations + 1
    -- Log every local entity for first 100, then every 25th
    if M._diag_local_creations <= 100 or M._diag_local_creations % 25 == 0 then
      local category = "OTHER"
      if entity.hero then category = "HERO"
      elseif entity.tower then category = "TOWER"
      elseif entity.soldier then category = "SOLDIER"
      elseif entity.reinforcement then category = "REINFORCEMENT"
      elseif tmpl:find("arrow") or tmpl:find("bomb") or tmpl:find("bolt") or tmpl:find("projectile") then category = "PROJECTILE"
      elseif tmpl:sub(1, 4) == "mod_" then category = "MODIFIER"
      elseif tmpl:sub(1, 3) == "fx_" or tmpl:sub(1, 3) == "ps_" then category = "FX"
      end
      log.info("[DIAG:SPAWN_LOCAL] %s id=%d tmpl=%s E.last_id=%d [total_local=%d]",
        category, eid, tmpl, last_id, M._diag_local_creations)
    end

    -- HOST: a Vez'nan trap on a tower is watched for its timeout.
    if M.is_host and tmpl == M.TRAP_TEMPLATE then
      pcall(M.trap_watch, entity, self and self.store or (M.lockstep and M.lockstep.store))
    end

    -- HOST: Capture modifier/buff entity creation and send to client.
    -- Modifiers (mod_*) can't be sent via host_spawns (no motion component, crash on insert).
    -- Instead, send a lightweight event so the client creates the same modifier locally.
    if M.is_host and entity.modifier and entity.modifier.target_id then
      local target_entity = M.lockstep and M.lockstep.store and M.lockstep.store.entities
          and M.lockstep.store.entities[entity.modifier.target_id]
      if target_entity then
        local holder_id = target_entity.tower and target_entity.tower.holder_id
        local hero_tmpl = target_entity.hero and target_entity.template_name
        -- A hero's repeat in this net tick is not sent again.
        local repeat_hero = not holder_id and hero_tmpl
          and M.hero_buff_repeat(hero_tmpl, tmpl, sim_tick(self))
        -- The host's minotaur dust sends its end when removed.
        if hero_tmpl and not holder_id and tmpl == M.HERO_DUST_TEMPLATE then
          local ok, err = pcall(M.bind_hero_dust_end, entity, hero_tmpl, target_entity.id)
          if not ok then log.error("[BUFF] hero dust bind failed: %s", tostring(err)) end
        end
        if repeat_hero then
          log.debug("[BUFF] hero %s on %s repeat in this net tick, not sent", tmpl,
            tostring(hero_tmpl))
        elseif holder_id or hero_tmpl then
          if hero_tmpl and not holder_id then
            log.debug("[BUFF] hero %s on %s sent tick=%s", tmpl, tostring(hero_tmpl),
              tostring(sim_tick(self)))
          end
          local sent_ok = pcall(function()
            M.lockstep.send_game_command("host_buff", {
              template = tmpl,
              holder_id = holder_id,
              hero_template = hero_tmpl,
              source_id = entity.modifier.source_id,
              -- A tower's modifier carries the host tick: the
              -- client holds J.T.'s ice to it, so both copies count the
              -- routed taps on the same ticks. A hero's is unstamped as before.
              k = holder_id and sim_tick(self) or nil,
              -- A site-set duration, towers only.
              duration = holder_id and tower_buff_duration(entity, tmpl) or nil,
              -- Its level, towers only.
              level = holder_id and tower_buff_level(entity) or nil,
            }, true)
          end)
          if sent_ok and hero_tmpl and not holder_id then
            M.hero_buff_sent(hero_tmpl, tmpl)
          end
        elseif M.SOLDIER_MODIFIERS[tmpl] then
          local ok, err = pcall(send_soldier_buff, entity, target_entity,
            M.lockstep.store, sim_tick(self))
          if not ok then log.error("[BUFF] soldier buff send failed: %s", tostring(err)) end
        elseif M.HEAL_VERDICT[tmpl] and is_synced_entity_by_components(target_entity) then
          -- Sent from its insert, once the game took it (bind_heal_verdict)
          local ok, err = pcall(M.bind_heal_verdict, entity, sim_tick(self))
          if not ok then log.error("[BUFF] heal verdict bind failed: %s", tostring(err)) end
        elseif M.ENEMY_MODIFIERS[tmpl] and is_synced_entity_by_components(target_entity) then
          local ok, err = pcall(send_enemy_buff, entity, target_entity, sim_tick(self))
          if not ok then log.error("[BUFF] enemy buff send failed: %s", tostring(err)) end
        elseif type(target_entity.plant) == "table" then
          -- A plant block: sent as a combat event with its tick.
          local ce = package.loaded["mod.hooks.combat_events"]
          if type(ce) == "table" and type(ce.capture_plant_block) == "function" then
            pcall(ce.capture_plant_block, entity, target_entity, sim_tick(self))
          end
        end
      end
    end

    -- HOST: Capture aura entity creation (visual circle effects like Denas buff aura)
    if M.is_host and entity.aura and entity.aura.target_id then
      local source = M.lockstep and M.lockstep.store and M.lockstep.store.entities
          and M.lockstep.store.entities[entity.aura.target_id]
      if source and source.hero and source.template_name then
        pcall(function()
          M.lockstep.send_game_command("host_aura", {
            template = tmpl,
            hero_template = source.template_name,
            source_id = entity.aura.source_id,
          }, true)
        end)
      end
    end

    -- HOST: Capture projectile spawns for combat event stream
    if M.is_host and entity.bullet then
      pcall(function()
        local ce = require("mod.hooks.combat_events")
        ce.capture_projectile(entity, M.lockstep and M.lockstep.store)
      end)
    end

    -- A leviathan's tentacle goes to the client as `tnt`.
    if M.is_host and tmpl == "leviathan_tentacle" then
      pcall(function()
        boss_mirror().capture_insert(package.loaded["mod.hooks.combat_events"], entity,
          M.lockstep and M.lockstep.store)
      end)
    end

    -- Skill visuals: the host sends a MIRROR template as an `fx` combat event,
    -- so the client drops its own (and modifiers sourced from it). A hero_only
    -- template made here passes: a client hero never makes it (nil finders).
    local mirror = mirror_entry(tmpl)
    if M.is_host and mirror then
      pcall(function()
        package.loaded["mod.hooks.combat_events"].capture_fx(entity,
          M.lockstep and M.lockstep.store)
      end)
    end
    if not M.is_host and ((mirror and not mirror.hero_only) or fx_copy_modifier(entity)) then
      M._spawns_blocked = M._spawns_blocked + 1
      pcall(function() package.loaded["mod.hooks.combat_events"].note_local_fx_blocked() end)
      log.debug("[MIRROR] blocked local id=%d tmpl=%s", eid, tmpl)
      return
    end

    -- CLIENT: Block ALL bullet entity creation from local code.
    -- Combat events create authoritative projectiles from host data instead.
    -- No exceptions — ALL combat is host-authoritative.
    if not M.is_host and entity.bullet then
      M._spawns_blocked = M._spawns_blocked + 1
      -- The Umbra copy's flying piece keeps its payload for the host's piece
      -- copy (boss_mirror.take_payload).
      pcall(function()
        boss_mirror().note_payload(package.loaded["mod.hooks.combat_events"], entity,
          M.lockstep and M.lockstep.store)
      end)
      if M._spawns_blocked <= 50 or M._spawns_blocked % 25 == 0 then
        log.info("[DIAG:BULLET_BLOCK] Blocked local bullet id=%d tmpl=%s [total=%d]",
          eid, tmpl, M._spawns_blocked)
      end
      return
    end

    -- HOST: Capture reinforcement spawns for host_spawns pipeline.
    -- Reinforcements are created by power_2.fire() on host only.
    -- Client receives them via host_spawns with host-assigned IDs.
    if M.is_host and entity.reinforcement then
      entity._mp_is_reinforcement = true  -- Tag survives ECS processing
      M._diag_synced_creations_host = M._diag_synced_creations_host + 1
      log.info("[DIAG:SPAWN_HOST] REINFORCEMENT id=%d tmpl=%s pos=(%.0f,%.0f) E.last_id=%d",
        eid, tmpl,
        entity.pos and entity.pos.x or 0, entity.pos and entity.pos.y or 0,
        last_id)
      table.insert(M._pending_spawns, serialize_entity(entity, sim_tick(self)))
      original_fn(self, entity)

      -- Schedule diagnostic: check this entity in store after 1 second
      M._diag_reinf_check = M._diag_reinf_check or {}
      table.insert(M._diag_reinf_check, {
        id = eid,
        tmpl = tmpl,
        check_after = os.clock() + 1.0,
      })

      return
    end

    -- CLIENT: Block reinforcement entity creation (they come from host_spawns).
    if not M.is_host and entity.reinforcement then
      M._spawns_blocked = M._spawns_blocked + 1
      log.info("[DIAG:REINF_BLOCK] Blocked local reinforcement id=%d tmpl=%s [total=%d]",
        eid, tmpl, M._spawns_blocked)
      return
    end

    -- Hero summons (soldiers with no tower_id) fire on both machines, so they
    -- go the reinforcement host-spawn way: the host tags _mp_is_reinforcement,
    -- the client blocks its own and takes the host's (same id, real hp_max).
    -- A tower unit another entity makes goes the same way.
    local tower_unit = entity.soldier ~= nil and not entity.reinforcement
      and entity.soldier.tower_id ~= nil
      and M.off_tower_soldier(entity, self and self.store or (M.lockstep and M.lockstep.store))
    if entity.soldier and not entity.reinforcement
        and (not entity.soldier.tower_id or tower_unit) then
      if M.is_host and tower_unit then
        local tower = M.named_tower(entity, self and self.store
          or (M.lockstep and M.lockstep.store))
        local tw = type(tower) == "table" and type(tower.tower) == "table"
          and tower.tower.holder_id or nil
        if not merc_holder_ok(tw) then tw = nil end
        entity._mp_is_reinforcement = true
        local spawn_tick = sim_tick(self)
        local stamp = spawn_tick
        if original_fn == M._original_queue_insert then
          stamp = spawn_tick + M.SPAWN_LEAD_TICKS
          entity._mp_insert_at = stamp
        end
        local data = serialize_entity(entity, stamp)
        data.tw = tw or false   -- false: no holder, the copy still names a tower
        table.insert(M._pending_spawns, data)
        local st = M._tower_units
        st.sent = st.sent + 1
        M.tower_unit_log("[TOWER_UNIT] host sent id=%d %s h:%s tick=%d stamp=%d (sent=%d)",
          eid, tmpl, clip(tw, 16), spawn_tick, stamp, st.sent)
        original_fn(self, entity)
        if stamp ~= spawn_tick then hold_loop_capture(self, entity) end
        return
      elseif tower_unit then
        M._spawns_blocked = M._spawns_blocked + 1
        local st = M._tower_units
        st.blocked = st.blocked + 1
        M.tower_unit_log("[TOWER_UNIT] client own %s blocked, the host's comes (blocked=%d)",
          tmpl, st.blocked)
        return
      elseif M.is_host then
        entity._mp_is_reinforcement = true
        M._diag_synced_creations_host = M._diag_synced_creations_host + 1
        -- Queued (a player's hero at level start, a summon): the same
        -- SPAWN_LEAD_TICKS lead as an enemy, so a client a tick or two
        -- behind the capture still inserts it on the host's tick.
        local spawn_tick = sim_tick(self)
        local stamp = spawn_tick
        if original_fn == M._original_queue_insert then
          stamp = spawn_tick + M.SPAWN_LEAD_TICKS
          entity._mp_insert_at = stamp
        end
        log.info("[DIAG:SPAWN_HOST] HERO_SUMMON id=%d tmpl=%s pos=(%.0f,%.0f) tick=%d stamp=%d",
          eid, tmpl, entity.pos and entity.pos.x or 0, entity.pos and entity.pos.y or 0,
          spawn_tick, stamp)
        local data = serialize_entity(entity, stamp)
        -- KRF's hero_beastmaster sets a boar's owner right after its
        -- queue_insert: read it again at the flush.
        if data.owner == nil then M._spawn_src[data] = entity end
        table.insert(M._pending_spawns, data)
        original_fn(self, entity)
        -- Its insert's node roll, taken by visual_mirror at the queue (or at
        -- the insert just run): the copy steps the same nodes.
        if entity._mp_node_off ~= nil then data.nof = entity._mp_node_off end
        if stamp ~= spawn_tick then hold_loop_capture(self, entity) end
        return
      else
        M._spawns_blocked = M._spawns_blocked + 1
        log.info("[DIAG:SUMMON_BLOCK] Blocked local hero-summon id=%d tmpl=%s [total=%d]",
          eid, tmpl, M._spawns_blocked)
        return
      end
    end

    -- Client: local entities go in protected too.
    return host_entity_insert(self, entity, original_fn)
  end

  -- Hook BOTH entry points — the game uses queue_insert_entity for most things
  -- (enemies, bullets, FX) but insert_entity for powers (fireballs, reinforcements).
  simulation.queue_insert_entity = function(self, entity)
    if entity then entity._mp_filtered = true end  -- Tag: already filtered
    return entity_insert_filter(self, entity, M._original_queue_insert)
  end

  -- insert_entity is the FINAL insertion point. It's called:
  --   1. Directly by game code (powers, reinforcements) — NEEDS filtering
  --   2. From simulation:on_update processing pending_inserts — already filtered
  --   3. From our own apply_spawns/apply_events — already approved
  -- We check _mp_filtered tag to skip entities that already passed through.
  simulation.insert_entity = function(self, entity)
    if not entity then
      return M._original_insert(self, entity)
    end
    if entity._mp_filtered then
      return host_entity_insert(self, entity, M._original_insert)
    end
    entity._mp_filtered = true
    return entity_insert_filter(self, entity, M._original_insert)
  end

  -- do_tick: release held host spawns that are due, right BEFORE the tick runs.
  -- At this point store.tick is still T. The host queued a tick-T spawn during
  -- tick T's systems, and do_tick(T+1) inserts it from pending_inserts before
  -- any system updates. Queuing the client copy here (store.tick == T) lands it
  -- in the same pending_inserts pass, so both sides insert it at the start of
  -- tick T+1 and give it the same first update. The original is stored on the
  -- simulation object so a reset without unhook can never double-wrap it.
  if type(simulation.do_tick) == "function" then
    if not simulation._mp_original_do_tick then
      simulation._mp_original_do_tick = simulation.do_tick
    end
    local original_do_tick = simulation._mp_original_do_tick
    simulation.do_tick = function(self, ...)
      if not M.is_host and #M._held_spawns > 0 then
        local ok, err = pcall(M.release_due_spawns, self.store, self)
        if not ok then
          M._do_tick_errors = M._do_tick_errors + 1
          if M._do_tick_errors <= 3 then
            log.error("[SPAWN_TICK] release_due_spawns failed: %s", tostring(err))
          end
        end
      end
      -- Routed taps, host and client alike: command_exec's drain sets at most
      -- one ui.clicked per tapped entity, read by this tick's main_script pass.
      local cx = package.loaded["mod.hooks.command_exec"]
      local drain = type(cx) == "table" and cx.drain_taps or nil
      if type(drain) == "function" then
        local ok, err = pcall(drain, self.store)
        if not ok then
          M._do_tick_errors = M._do_tick_errors + 1
          if M._do_tick_errors <= 3 then
            log.error("[TAP] drain_taps failed: %s", tostring(err))
          end
        end
      end
      -- Client: enemy buffs held to k <= T go in here, so
      -- do_tick(T+1) inserts them before its health pass applies the host's
      -- T+1 heal. The once-a-frame release ran after a 2-tick frame, one tick
      -- late, and mod_hps.insert refused a target already healed to full.
      local rel = not M.is_host and type(cx) == "table" and cx.release_held_enemy_buffs or nil
      if type(rel) == "function" then
        local ok, err = pcall(rel)
        if not ok then
          M._do_tick_errors = M._do_tick_errors + 1
          if M._do_tick_errors <= 3 then
            log.error("[BUFF] release_held_enemy_buffs failed: %s", tostring(err))
          end
        end
      end
      -- Both sides: queued enemies wait for their stamp.
      local ok, err = pcall(hold_lead_spawns, self)
      if not ok then
        M._do_tick_errors = M._do_tick_errors + 1
        if M._do_tick_errors <= 3 then
          log.error("[SPAWN_TICK] hold_lead_spawns failed: %s", tostring(err))
        end
      end
      original_do_tick(self, ...)
      M._insert_loop_proxy = nil
      -- Tick T's systems are done (store.tick == T) and the net tick hash for
      -- T is not taken yet (main_hook after_sim_tick): host gold stamping and
      -- the client's held host values.
      local ok, err = pcall(M.after_do_tick, self.store)
      if not ok then
        M._do_tick_errors = M._do_tick_errors + 1
        if M._do_tick_errors <= 3 then
          log.error("[VALUE_TICK] after_do_tick failed: %s", tostring(err))
        end
      end
    end
  else
    log.error("[SPAWN_TICK] simulation.do_tick not found; held spawns release from update() only")
  end

  pcall(M.guard_script_hooks, simulation)   -- client only
  M._simulation_hooked = true
  log.info("Simulation queue_insert_entity AND insert_entity HOOKED (host=%s)", tostring(M.is_host))
end

-- Unhook simulation (for level transitions)
function M.unhook_simulation(simulation)
  if not M._simulation_hooked or not simulation then return end
  pcall(undo_spawn_proxy, simulation)
  pcall(M.unguard_script_hooks, simulation)
  if M._original_queue_insert then
    simulation.queue_insert_entity = M._original_queue_insert
    M._original_queue_insert = nil
  end
  if M._original_insert then
    simulation.insert_entity = M._original_insert
    M._original_insert = nil
  end
  if simulation._mp_original_do_tick then
    simulation.do_tick = simulation._mp_original_do_tick
    simulation._mp_original_do_tick = nil
  end
  M._simulation_hooked = false
  log.info("Simulation hooks removed")
end

--------------------------------------------------------------------------------
-- Host: Signal Hooks (death/damage corrections)
--------------------------------------------------------------------------------

-- The handlers are made once per process: hump.signal keys its registry by
-- function and is never cleared, so fresh closures per level would pile up.

-- Entity killed — tell clients
local function on_entity_killed(entity, damage_obj)
  if not M.is_host or not M.enabled then return end
  if not entity or not is_synced_entity(entity.template_name) then return end

  -- tick: host store.tick of the health pass that killed it;
  -- the client kills it in its own pass of the same tick.
  local store = M.lockstep and M.lockstep.store
  table.insert(M._pending_corrections, {
    type = "kill",
    id = entity.id,
    template = entity.template_name,
    tick = store and store.tick or nil,
  })
  -- Hand of Midas bonus, host only, at the kill's tick; read through
  -- package.loaded so a death never loads the shop module.
  local shop = package.loaded["mod.net.shop_item"]
  if entity.enemy and type(shop) == "table"
      and type(shop.on_host_enemy_killed) == "function" then
    local ok, err = pcall(shop.on_host_enemy_killed, entity, store)
    if not ok then log.debug("[ITEM] midas kill hook failed: %s", tostring(err)) end
  end
end

-- Note: entity-damaged signal only fires when d.track_damage is set,
-- which is rare. HP corrections are handled by periodic scan instead.

-- Gold: no got-enemy-gold correction any more. M.after_do_tick sends one
-- stamped gold correction for every host tick in which gold changed, kill
-- rewards included.

-- Pickpocket count, host only (diagnostics): steal gold reaches the client in
-- the stamped gold correction. Cleared at level entry and on a restart.
local function new_pickpocket_stats()
  return {steals = 0, gold = 0, logged = false}
end
M._pickpocket = new_pickpocket_stats()

-- `soldier-pickpocket`: (soldier, q), q > 0.
local function on_soldier_pickpocket(_, q)
  if not M.is_host or not M.enabled or type(q) ~= "number" or q ~= math.floor(q)
      or q <= 0 or q > 1000000 then
    return
  end
  local st = M._pickpocket
  st.steals = st.steals + 1
  st.gold = st.gold + q
end

local function log_pickpocket_total(reason)
  local st = M._pickpocket
  if not M.is_host or st.logged or st.steals == 0 then return end
  st.logged = true
  log.info("[PICKPOCKET] host steals=%d gold=%d at level end (%s)", st.steals, st.gold,
    tostring(reason))
end

-- Game end states
local function on_game_victory(store)
  log_tunnel_total("victory")
  log_merc_total("victory")
  log_raise_total("victory")
  log_pickpocket_total("victory")
  pcall(M.snapshot_total, "victory")
  pcall(M.oil_ids_total, "victory")   -- both sides
  if not M.is_host or not M.enabled then return end
  table.insert(M._pending_corrections, { type = "victory" })
  log_enemy_buff_total("victory")

  -- No mp_victory and no save from here: the host's own victory save writes
  -- its slot, the joiner's level end goes to its session record.
  pcall(function()
    if store.level_idx then
      log.info("Victory: level=%d mode=%d", store.level_idx, store.level_mode or 1)
    end
  end)
end

local function on_game_defeat(store)
  log_tunnel_total("defeat")
  log_merc_total("defeat")
  log_raise_total("defeat")
  log_pickpocket_total("defeat")
  pcall(M.snapshot_total, "defeat")
  pcall(M.oil_ids_total, "defeat")   -- both sides
  if not M.is_host or not M.enabled then return end
  table.insert(M._pending_corrections, { type = "defeat" })
  log_enemy_buff_total("defeat")
end

-- game:restart keeps the store and never reaches M.init or M.reset; it sets
-- store.restarted and emits game-start (game:init's emit has a new store
-- without the flag). The attempt that ends here
-- writes its [MERC] line if it has not yet, and the retry counts afresh.
-- Only this side's own restart gets here, never a packet.
local function on_game_start(store)
  if type(store) == "table" and store.restarted then
    pcall(log_merc_total, "restart")
    pcall(log_raise_total, "restart")
    pcall(log_pickpocket_total, "restart")
    pcall(M.snapshot_total, "restart")
    pcall(M.snapshot_reset)
    pcall(log_tunnel_total, "restart")   -- waits are per attempt
    M._tunnel = new_tunnel_stats()
    M._merc = new_merc_stats()
    M._raise = new_raise_stats()
    M._pickpocket = new_pickpocket_stats()
    M._unit_level_logged, M._unit_level_info = {}, 0   -- per attempt
    M._enemy_buffs.diag = {}   -- the diag cap is per attempt
    pcall(M.oil_ids_total, "restart")   -- per attempt too
    M._enemy_buffs.oil = M.new_oil_ids()
  end
end

-- Each registered handler is kept on the game's signal module, not on M, so
-- a reloaded copy of this file removes the old one before adding its own.
local SIGNAL_HANDLERS = {
  {"entity-killed", "_mp_ha_entity_killed", on_entity_killed},
  {"game-victory", "_mp_ha_game_victory", on_game_victory},
  {"game-defeat", "_mp_ha_game_defeat", on_game_defeat},
  {"game-start", "_mp_ha_game_start", on_game_start},
  {"soldier-pickpocket", "_mp_ha_pickpocket", on_soldier_pickpocket},
}

function M.hook_signals()
  if M._signals_hooked then return end

  local signal
  pcall(function() signal = require("hump.signal") end)
  if not signal then
    pcall(function() signal = require("lib.hump.signal") end)
  end
  if not signal then
    log.error("Could not load hump.signal")
    return
  end

  for _, h in ipairs(SIGNAL_HANDLERS) do
    local name, key, fn = h[1], h[2], h[3]
    local old = rawget(signal, key)
    if old ~= nil and old ~= fn and type(signal.remove) == "function" then
      signal.remove(name, old)
    end
    signal.register(name, fn)
    rawset(signal, key, fn)
  end

  M._signals_hooked = true
  log.info("Signal hooks installed")
end

--------------------------------------------------------------------------------
-- Host: Send batched events
--------------------------------------------------------------------------------

function M.flush_spawns()
  if not M.is_host or #M._pending_spawns == 0 then return end
  if not M.lockstep or not M.lockstep.lobby_ready then return end

  -- Sent on the first update after capture, no batch gate: a spawn leaves at host tick T and the stamp's 2 ticks cover transit.
  local batch = M._pending_spawns
  M._pending_spawns = {}
  M._spawns_sent = M._spawns_sent + #batch

  -- Send the capture-time state with its capture tick. Do NOT
  -- refresh pos/nav to the entity's current values here: the client inserts
  -- the spawn at the stamped tick, so a later position would put its copy
  -- ahead of the host's for the enemy's whole life.
  local store = M.lockstep and M.lockstep.store
  local now_tick = store and store.tick or 0

  -- Log what we're sending
  local min_id, max_id = 999999, 0
  local min_tick, max_tick = math.huge, -1
  local templates = {}
  local src = M._spawn_src
  M._spawn_src = setmetatable({}, {__mode = "k"})
  for _, data in ipairs(batch) do
    if data.tick == nil then data.tick = now_tick end  -- every entry carries a tick
    -- An owner set after the capture; the flush runs between
    -- ticks, after the hero script's resume that queued the summon.
    if data.owner == nil and src[data] then data.owner = summon_owner_name(src[data]) end
    -- A hero's levels, set after its queue (hero_spawn applies a peer's
    -- status once LU.insert_hero returns) and before its insert.
    if src[data] and src[data].hero and data.hsk == nil and not kr1_levels(src[data]) then
      data.hsk, data.hlv = hero_levels(src[data])
    end
    -- A KR1 hero's bought build, applied after its queue (as hsk).
    if src[data] and src[data].hero and data.kr1b == nil then
      data.kr1b = M.kr1_build_ranks(src[data])
    end
    -- The hero's rebalance (hero_spawn's rebal.on_hero_spawn, after its queue).
    if src[data] and src[data].hero and data.rbn == nil then
      data.rbn = src[data]._mp_rebal_n
    end
    if data.id < min_id then min_id = data.id end
    if data.id > max_id then max_id = data.id end
    if data.tick < min_tick then min_tick = data.tick end
    if data.tick > max_tick then max_tick = data.tick end
    templates[data.template] = (templates[data.template] or 0) + 1
  end
  local tmpl_summary = {}
  for t, c in pairs(templates) do
    table.insert(tmpl_summary, t .. "x" .. c)
  end
  M._flush_log_n = M._flush_log_n + 1
  local write = M._flush_log_n <= M.FLUSH_LOG_INFO_MAX and log.info or log.debug
  write("[DIAG:FLUSH_SPAWNS] Sending %d entities ID=[%d..%d] types={%s} total_sent=%d "
    .. "spawn_ticks=[%d..%d] host_tick=%d",
    #batch, min_id, max_id, table.concat(tmpl_summary, ", "), M._spawns_sent,
    min_tick, max_tick, now_tick)

  M.lockstep.send_game_command("host_spawns", {
    entities = batch,
  }, true)
end

function M.flush_corrections()
  if not M.is_host or #M._pending_corrections == 0 then return end
  if not M.lockstep or not M.lockstep.lobby_ready then return end

  local now = os.clock()
  if now - M._last_correction_send < M.CORRECTION_INTERVAL then return end
  M._last_correction_send = now

  -- Deduplicate: keep only latest HP per entity, keep all kills/gold/lives
  local deduped = {}
  local hp_latest = {}
  for _, event in ipairs(M._pending_corrections) do
    if event.type == "hp" then
      hp_latest[event.id] = event  -- overwrite with latest
    else
      table.insert(deduped, event)
    end
  end
  for _, event in pairs(hp_latest) do
    table.insert(deduped, event)
  end

  M._pending_corrections = {}
  if #deduped == 0 then return end

  local batch = deduped
  M._corrections_sent = M._corrections_sent + #batch

  M.lockstep.send_game_command("host_corrections", {
    events = batch,
  }, true)
end

--------------------------------------------------------------------------------
-- Client: Receive and create entities from host
--------------------------------------------------------------------------------

-- A host_spawns entry dropped: counted, logged under the per-level cap.
local function note_bad_spawn(what)
  M._bad_spawns = M._bad_spawns + 1
  if M._bad_spawns <= M.BAD_CORRECTION_LOG_MAX then
    log.info("[SPAWN_TICK] dropped host spawn with a bad %s (bad total=%d)", what,
      M._bad_spawns)
  end
end

-- goal_line runs P:get_end_node(nav_path.pi) every tick unprotected, so a
-- spawn's nav must name a path and subpath of the loaded level. ni needs no
-- upper bound: the game clamps it (node_pos) or treats it as off the path.
local function nav_in_path_db(nav)
  local P = package.loaded["path_db"]
  local paths = type(P) == "table" and rawget(P, "paths")
  local path = type(paths) == "table" and paths[nav.pi]
  return type(path) == "table" and type(path[nav.spi]) == "table"
end

-- Late spawn walk: a host spawn queued `late` ticks after its stamp would walk
-- that far behind the host's enemy for life. Before its insert (so no drawn
-- copy moves) its nav node advances the distance the host's walked (nodes are
-- 7 px apart). Only plain path walkers, at most LATE_WALK_MAX_TICKS, never
-- within LATE_WALK_END_NODES of the subpath's end.
M.LATE_WALK_NODE_PX = 7
M.LATE_WALK_MAX_TICKS = 120
M.LATE_WALK_END_NODES = 10
function M.late_spawn_walk(entity, data, late, store)
  local st = M._spawn_tick_stats
  if type(late) ~= "number" or late < 1 or late ~= late then return 0 end
  if not entity.enemy or entity.hero or data.sl ~= nil or data.hn ~= nil
      or data.pid ~= nil or data.bh ~= nil or data.x ~= 0 or data.y ~= 0 then
    return 0
  end
  local scripts = package.loaded["scripts"]
  local ms, np, m = entity.main_script, entity.nav_path, entity.motion
  local s1 = type(entity.render) == "table" and type(entity.render.sprites) == "table"
    and entity.render.sprites[1]
  if type(scripts) ~= "table" or type(scripts.enemy_basic) ~= "table"
      or type(scripts.enemy_mixed) ~= "table" or type(ms) ~= "table"
      or ms.insert ~= scripts.enemy_basic.insert or ms.update ~= scripts.enemy_mixed.update
      or (type(s1) == "table" and s1.name == "raise")
      or type(np) ~= "table" or type(m) ~= "table" then
    st.walk_skipped = (st.walk_skipped or 0) + 1
    return 0
  end
  local speed, tl, ni = m.max_speed, store.tick_length, np.ni
  local P = package.loaded["path_db"]
  local path = type(P) == "table" and type(P.paths) == "table" and P.paths[np.pi]
  path = type(path) == "table" and path[np.spi]
  if (np.dir ~= nil and np.dir ~= 1) or type(path) ~= "table"
      or type(speed) ~= "number" or not (speed > 0 and speed < math.huge)
      or type(tl) ~= "number" or not (tl > 0 and tl < 1)
      or type(ni) ~= "number" or ni ~= math.floor(ni) or ni < 1 then
    st.walk_skipped = (st.walk_skipped or 0) + 1
    return 0
  end
  local ticks = math.min(late, M.LATE_WALK_MAX_TICKS)
  local n = math.floor(ticks * speed * tl / M.LATE_WALK_NODE_PX)
  -- The goal line is P:get_end_node(pi), often below #path.
  local last = #path
  local en = type(P.get_end_node) == "function" and P:get_end_node(np.pi)
  if type(en) == "number" and en == en and en < last then last = en end
  n = math.min(n, last - M.LATE_WALK_END_NODES - ni)
  if n < 1 then return 0 end
  np.ni = ni + n
  st.walked = (st.walked or 0) + 1
  st.walk_nodes = (st.walk_nodes or 0) + n
  return n
end

-- Only the kinds the host's insert filter captures for host_spawns, decided
-- from the created entity's own components: a synced enemy, a reinforcement,
-- or a soldier with no tower_id. Never a bullet, modifier, aura or tower.
local function host_spawn_kind_ok(entity)
  if entity.bullet or entity.modifier or entity.aura or entity.tower then return false end
  return is_synced_entity_by_components(entity) or entity.reinforcement ~= nil
    or (entity.soldier ~= nil and not entity.soldier.tower_id)
    or M.river_object(entity)
end

--------------------------------------------------------------------------------
-- Hero summon owner
--
-- A hero summon keeps `owner` = its hero. The client's copy gets this side's
-- copy of the hero the host names, only when that hero is here and one of
-- its timed attacks spawns exactly this template (the name is peer data). A
-- permanent summon (the wildcat) also becomes that attack's `pet`, so the
-- hero's rally moves and level-ups reach it.
--------------------------------------------------------------------------------

M.SUMMON_LOG_MAX = 10   -- [SUMMON_OWNER] info lines per level, then debug
M._summon_log_n = 0

local function summon_log(fmt, ...)
  M._summon_log_n = M._summon_log_n + 1
  if M._summon_log_n <= M.SUMMON_LOG_MAX then
    log.info(fmt, ...)
  else
    log.debug(fmt, ...)
  end
end

-- This side's hero named `name` whose timed attack spawns `tmpl`, and that
-- attack; nil when there is none.
local function owner_hero(store, name, tmpl)
  if type(name) ~= "string" or #name > M.MAX_TEMPLATE_LEN or not name:match("^[%w_]+$") then
    return nil
  end
  for id, e in pairs(store.entities) do
    if type(e) == "table" and e.hero and e.template_name == name and e.id == id
        and not e.pending_removal then
      local list = type(e.timed_attacks) == "table" and e.timed_attacks.list
      if type(list) == "table" then
        for _, a in ipairs(list) do
          if type(a) == "table" and a.entity == tmpl then return e, a end
        end
      end
    end
  end
  return nil
end

-- Pet level-up: the pet's fn_level_up is the only writer of the wildcat's
-- melee damage (nil in its template), so the client copy runs it too; the
-- host's hp and hp_max are put back after. Template -> the hero skill.
M.PET_LEVEL_SKILL = { soldier_alleria_wildcat = "callofwild" }
-- Summon template -> the owner hero's list the game appends it to right
-- after its owner. The list only places them on a rally (no random roll), so
-- a copy in it walks to the host's rally spots and nothing more.
M.SUMMON_OWNER_LIST = { beastmaster_boar = "boars" }
M._pet_level_fail_logged = false   -- per level (cleared in init)

local function level_up_pet(entity, data, hero, store)
  local skill_name = M.PET_LEVEL_SKILL[data.template]
  if not skill_name or type(entity.fn_level_up) ~= "function"
      or type(entity.health) ~= "table" then
    return
  end
  local skills = type(hero.hero) == "table" and hero.hero.skills
  local skill = type(skills) == "table" and skills[skill_name]
  if type(skill) ~= "table" then return end
  local hp, hp_max = entity.health.hp, entity.health.hp_max
  local ok, err = pcall(entity.fn_level_up, entity, store, skill)
  entity.health.hp, entity.health.hp_max = hp, hp_max
  if not ok then
    if not M._pet_level_fail_logged then
      M._pet_level_fail_logged = true
      log.info("[SUMMON_OWNER] id=%d tmpl=%s pet level-up failed, linked without it: %s",
        data.id, data.template, clip(err, 120))
    else
      log.debug("[SUMMON_OWNER] id=%d pet level-up failed: %s", data.id, clip(err, 120))
    end
    return
  end
  local at = type(entity.melee) == "table" and type(entity.melee.attacks) == "table"
    and entity.melee.attacks[1]
  if type(at) ~= "table" then at = {} end
  summon_log("[SUMMON_OWNER] id=%d tmpl=%s pet level-up %s=%s damage=%s-%s hp=%s/%s",
    data.id, data.template, skill_name, tostring(skill.level), tostring(at.damage_min),
    tostring(at.damage_max), tostring(hp), tostring(hp_max))
end

-- Client pet copy's fn_level_up: the game's level-up heals to hp_max, but the
-- host's heal arrives as its own event, so keep the copy's (host) hp.
local function pet_level_up_keep_hp(this, store, skill)
  local h = this.health
  local hp = type(h) == "table" and h.hp or nil
  this._mp_game_fn_level_up(this, store, skill)
  if type(hp) == "number" and type(h.hp_max) == "number" then
    h.hp = math.min(hp, h.hp_max)
  end
end

local function keep_pet_hp_on_level_up(entity)
  if entity.fn_level_up == pet_level_up_keep_hp then return end
  if type(entity.fn_level_up) ~= "function" then return end
  entity._mp_game_fn_level_up = entity.fn_level_up
  entity.fn_level_up = pet_level_up_keep_hp
end

-- Client: owner and pet link for a hero summon from host_spawns, then check
-- that selecting it can't throw (InfoBar calls info.fn with no pcall). If
-- info.fn throws on this copy, the copy is made unselectable.
local function link_summon(entity, data, store)
  if data.owner ~= nil then
    local hero, attack = owner_hero(store, data.owner, data.template)
    if hero then
      entity.owner = hero
      local list_name = M.SUMMON_OWNER_LIST[data.template]
      local list = list_name and hero[list_name]
      if type(list) == "table" then
        local found = false
        for _, e in ipairs(list) do if e == entity then found = true end end
        if not found then list[#list + 1] = entity end
      end
      local pet = entity.reinforcement == nil
      if pet then attack.pet = entity end
      summon_log("[SUMMON_OWNER] id=%d tmpl=%s owner=%s id=%s pet=%s", data.id,
        data.template, hero.template_name, tostring(hero.id), tostring(pet))
      if pet then
        level_up_pet(entity, data, hero, store)
        keep_pet_hp_on_level_up(entity)
      end
    else
      summon_log("[SUMMON_OWNER] id=%d tmpl=%s owner %s is no hero here that spawns it, "
        .. "left unset", data.id, data.template, clip(data.owner, 40))
    end
  end
  local info = entity.info
  if type(info) == "table" and type(info.fn) == "function" and type(entity.ui) == "table" then
    local ok, err = pcall(info.fn, entity)
    if not ok then
      entity.ui.can_select = false
      summon_log("[SUMMON_OWNER] id=%d tmpl=%s not selectable here (info: %s)", data.id,
        data.template, clip(err, 120))
    end
  end
end

-- Client: J.T.'s copy is made `dying` before any write that can kill it, or
-- its script never yields once dead.
-- combat_events decides; it does nothing to anything else.
local function jt_dying_first(entity, store, why)
  local ce = package.loaded["mod.hooks.combat_events"]
  if type(ce) == "table" and type(ce.jt_dying_first) == "function" then
    pcall(ce.jt_dying_first, entity, store, why)
  end
end

-- Create and queue host spawns NOW. Callers (M.release_due_spawns) decide when:
-- normally while the client's store.tick equals the spawn's stamped tick.
-- camp_map: release_due_spawns' merc_camp_map, or nil (built here at most once).
local function insert_spawns(entities, store, simulation, camp_map)
  if not entities or not store or not simulation then return end
  -- Level-load gap: the simulation already runs the next level's store.
  -- Nothing goes into it; counted (overflow is the only
  -- caller that gets here then; release_due_spawns keeps them held).
  if simulation.store ~= store then
    local st = M._spawn_tick_stats
    st.store_gap = (st.store_gap or 0) + #entities
    return
  end

  local E
  pcall(function()
    E = package.loaded["entity_db"] or rawget(_G, "E")
  end)
  if not E then return end
  local tower_map = nil   -- tower units' holders, built on first use

  -- nav is checked against the level loaded now, at insert time.
  local known = {}
  for _, data in ipairs(entities) do
    if (data.nav and not nav_in_path_db(data.nav)) or (data.hn and not nav_in_path_db(data.hn)) then
      note_bad_spawn("nav path")
    elseif data.pid ~= nil and not nav_in_path_db({pi = data.pid, spi = 1}) then
      note_bad_spawn("path id")   -- the copy's script makes it its nav pi
    else
      known[#known + 1] = data
    end
  end
  entities = known

  local now_tick = store.tick or 0
  local pre_last_id = E and E.last_id or -1
  log.info("[DIAG:APPLY_SPAWNS] Inserting %d host entities at tick=%d. E.last_id=%d entity_count=%d",
    #entities, now_tick, pre_last_id, store.entity_count or -1)

  for _, data in ipairs(entities) do
    -- Tick accounting: late = how many ticks after the stamp this copy is
    -- queued. -SPAWN_LEAD_TICKS..0 = on time: it waits in pending_inserts
    -- for the stamp (hold_lead_spawns) and goes in with the host's.
    local stamp = data.tick or now_tick
    local late = now_tick - stamp
    local st = M._spawn_tick_stats
    if late > 0 then
      st.late = st.late + 1
      if late > st.max_late then st.max_late = late end
      log.debug("[SPAWN_TICK] late id=%s stamp=%d tick=%d shortfall=%d",
        tostring(data.id), stamp, now_tick, late)
    elseif late >= -M.SPAWN_LEAD_TICKS then
      st.on_time = st.on_time + 1
    end

    pcall(function()
      if M.spawn_id_refused(data, store) then return end
      -- A mercenary joins this side's camp on its plot, or none.
      local camp = nil
      if data.bh ~= nil then
        camp_map = camp_map or merc_camp_map(store)
        camp = merc_map_camp(camp_map, data)
        if not camp then return drop_merc(data, now_tick, "no camp on the plot") end
        if #camp.barrack.soldiers >= M.MAX_CAMP_SOLDIERS then
          return drop_merc(data, now_tick, "camp list full")
        end
      end

      -- Create entity from template, or take the payload the Umbra copy's
      -- blocked flying piece kept: its own pieces list holds it.
      local entity
      local ce = package.loaded["mod.hooks.combat_events"]
      if type(ce) == "table" then
        local ok, p = pcall(function()
          return boss_mirror().take_payload(ce, data.template, store)
        end)
        if ok and type(p) == "table" then entity = p end
      end
      entity = entity or E:create_entity(data.template)
      if not entity then
        log.error("[DIAG:APPLY_SPAWNS] FAILED to create entity: %s", data.template)
        return
      end
      if not host_spawn_kind_ok(entity) then
        note_bad_spawn("kind")
        return
      end
      -- A river object only where an honest host floats one.
      if M.river_object(entity) then
        local why = M.river_spawn_refused(data, store)
        if why then
          M._river_refused = M._river_refused + 1
          log.debug("[RIVER] host copy %s id=%s refused: %s (refused=%d)", clip(data.template, 40),
            tostring(data.id), why, M._river_refused)
          return
        end
      end

      -- Log the locally-assigned ID before we overwrite it
      local local_assigned_id = entity.id

      -- A host tunnel exit while this side's copy of that enemy still walks
      -- to the tunnel: the copy leaves now.
      local old = store and store.entities and store.entities[data.id]
      if old and old._host_spawned and type(old.enemy) == "table"
          and old.template_name == data.template then
        local tu = M._tunnel
        local ok, gone = pcall(retire_walking_copy, old, store, simulation)
        if ok and gone then
          if tu.waits[data.id] and tu.waits[data.id].e == old then
            tunnel_wait_close(tu, data.id, "exit")
          end
          tu.retired = tu.retired + 1
          tunnel_log(tu.retired, "[TUNNEL_SYNC] client copy id=%d %s retired at (%.0f,%.0f) "
            .. "for the host's exit (tick=%d, retired=%d)", data.id, data.template,
            old.pos and old.pos.x or 0, old.pos and old.pos.y or 0, now_tick, tu.retired)
        else
          tu.retire_failed = tu.retire_failed + 1
          tunnel_log(tu.retire_failed, "[TUNNEL_SYNC] client copy id=%d %s not retired "
            .. "(%s, failed=%d)", data.id, data.template, ok and "still in" or clip(gone, 120),
            tu.retire_failed)
        end
      end

      -- A copy of the same template still under that id (a resend, or a
      -- tunnel exit whose retire did not run) leaves the game first, with
      -- its modifiers, auras and blockers, as a tunnel retire does, so its
      -- render frames and entity_count go too and the new copy starts clean.
      -- Remove scripts run under the guard; the
      -- new copy takes the id after.
      local same = store and store.entities and store.entities[data.id]
      if same and same ~= entity and same.template_name == data.template and simulation then
        local ok, err = pcall(retire_walking_copy, same, store, simulation)
        M._id_replaced = M._id_replaced + 1
        log.debug("[SPAWN_TICK] host spawn id=%d %s: old copy removed first (%s, total=%d)",
          data.id, clip(data.template, 40), ok and "ok" or clip(err, 120), M._id_replaced)
      end

      -- Force the host's ID (overwrite the locally-assigned one)
      -- Check for ID collision with existing local entity
      if store and store.entities and store.entities[data.id] then
        local existing = store.entities[data.id]
        M._diag_id_collisions = M._diag_id_collisions + 1
        log.info("[DIAG:ID_COLLISION] #%d host_entity=%s host_id=%d OVERWRITES existing=%s " ..
          "existing_has_nav=%s existing_has_health=%s existing_hero=%s existing_pos=(%.0f,%.0f)",
          M._diag_id_collisions,
          data.template, data.id,
          existing.template_name or "?",
          tostring(existing.nav_path ~= nil),
          tostring(existing.health ~= nil),
          tostring(existing.hero ~= nil),
          existing.pos and existing.pos.x or 0, existing.pos and existing.pos.y or 0)
      end
      entity.id = data.id

      -- Set position
      if entity.pos then
        entity.pos.x = data.x
        entity.pos.y = data.y
      end

      -- Set nav_path if provided (enemy pathfinding state)
      if data.nav and entity.nav_path then
        entity.nav_path.pi = data.nav.pi
        entity.nav_path.spi = data.nav.spi
        entity.nav_path.ni = data.nav.ni
        if late > 0 then pcall(M.late_spawn_walk, entity, data, late, store) end
      end
      if data.pid ~= nil then entity.path_id = data.pid end   -- checked above

      -- Set health if provided
      if data.hp and entity.health then
        entity.health.hp = data.hp
        if data.hp_max and data.hp_max > 0 then entity.health.hp_max = data.hp_max end
      elseif entity.health and data.hp_max and data.hp_max > 0 then
        -- No hp yet at the capture: its hp_max may be one only the host hero's
        -- level_up(initial) writes into the template, so take the host's.
        entity.health.hp_max = data.hp_max
      end
      -- An unloaded template leaves hp/hp_max nil, which crashes the health
      -- systems; ensure both are valid.
      if entity.health
          and (entity.health.hp == nil or entity.health.hp_max == nil) then
        entity.health.hp_max = entity.health.hp_max or entity.health.hp or 1
        entity.health.hp = entity.health.hp or entity.health.hp_max
      end

      -- The host's lifespan where this side's template has none, else the
      -- copy's update throws at its first lifespan compare.
      if data.lsd ~= nil and type(entity.lifespan) == "table"
          and entity.lifespan.duration == nil then
        entity.lifespan.duration = data.lsd
      end
      -- The host's unit level, before the copy's insert.
      if data.ul ~= nil then M.apply_unit_level(entity, data) end
      -- The host's level-set fields where this side's copy has none: the
      -- gorilla's towers, the horseman's lifespan, any spawner's waypoint.
      if data.tp ~= nil or data.fw ~= nil or data.csl ~= nil or data.cld ~= nil
          or data.cxp ~= nil or data.mr ~= nil or data.ic ~= nil
          or data.ms ~= nil or data.lc ~= nil then
        local tp, fw = data.tp, data.fw
        if tp ~= nil and entity.tower_pos_left == nil then
          entity.tower_pos_left = {x = tp.lx, y = tp.ly}
        end
        if tp ~= nil and entity.tower_pos_right == nil then
          entity.tower_pos_right = {x = tp.rx, y = tp.ry}
        end
        -- Any template's spawner waypoint, never a hero's; the
        -- copy's own template decides (a motion and no waypoint of its own).
        if fw ~= nil then
          if type(entity.motion) == "table" and entity.motion.forced_waypoint == nil
              and entity.hero == nil then
            entity.motion.forced_waypoint = {x = fw.x, y = fw.y}
            note_raise(data.template, "fw")
          else
            note_raise(data.template, "fw_refused")
          end
        end
        if data.csl ~= nil and entity.custom_spawn_data == nil then
          entity.custom_spawn_data = {lifespan = data.csl}
        end
        local cl = entity.clone   -- the template's {}
        if data.cld ~= nil and type(cl) == "table" and cl.duration == nil then
          cl.duration, cl.ts = data.cld, store.tick_ts
        end
        if data.cxp ~= nil and type(entity.hero) == "table" then
          entity.hero.xp = data.cxp
        end
        -- The host's sniper range, when this side's own roll could
        -- make it (the template's max_range +- range_var); range_var 0 then,
        -- so the copy's insert keeps it. Else the copy rolls its own (`own`).
        local mr = "-"
        local ra = data.mr ~= nil and type(entity.ranged) == "table"
          and type(entity.ranged.attacks) == "table" and entity.ranged.attacks[1] or nil
        -- The hunter's, when this side's insert could roll it; its
        -- insert then rolls its own and pin_insert_range puts this one back.
        local roll = M.INSERT_RANGE_ROLLS[entity.template_name]
        if roll and type(ra) == "table" and type(ra.max_range) == "number"
            and data.mr >= ra.max_range + roll[1] / 2
            and data.mr <= ra.max_range + roll[2] / 2 then
          entity._mp_mr = data.mr
          mr = string.format("%.1f", data.mr)
        elseif type(ra) == "table" and type(ra.max_range) == "number"
            and type(ra.range_var) == "number"
            and math.abs(data.mr - ra.max_range) <= ra.range_var then
          ra.max_range, ra.range_var = data.mr, 0
          mr = string.format("%.0f", data.mr)
        elseif data.mr ~= nil then
          mr = "own"
        end
        local rst = M._raise   -- the level line's counts
        if mr == "own" then
          rst.mr_own = rst.mr_own + 1
        elseif mr ~= "-" then
          rst.mr, rst.mr_sum = rst.mr + 1, rst.mr_sum + data.mr
        end
        -- The host's ettin cooldown, when this side's own roll could
        -- make it (its template's min..max); min = max = it then. Else `own`.
        local ic = "-"
        local ins = data.ic ~= nil and type(entity.insane) == "table" and entity.insane or nil
        if ins and type(ins.cooldown_min) == "number" and type(ins.cooldown_max) == "number"
            and data.ic >= ins.cooldown_min and data.ic <= ins.cooldown_max then
          ins.cooldown_min, ins.cooldown_max = data.ic, data.ic
          ic = string.format("%.0f", data.ic)
        elseif data.ic ~= nil then
          ic = "own"
        end
        local ms, lc = M.apply_sheep_fields(entity, data)
        -- Info once per template per level, later copies at debug.
        local say = M._level_fields_logged[data.template] and log.debug or log.info
        M._level_fields_logged[data.template] = true
        say("[LEVEL_FIELDS] client copy id=%d %s tp=%s fw=%s csl=%s cld=%s cxp=%s mr=%s ic=%s"
          .. " ms=%s lc=%s",
          data.id, data.template, tp and string.format("(%.0f,%.0f)/(%.0f,%.0f)", tp.lx,
          tp.ly, tp.rx, tp.ry) or "-", fw and string.format("(%.0f,%.0f)", fw.x, fw.y) or "-",
          tostring(data.csl), tostring(data.cld), tostring(data.cxp), mr, ic, ms, lc)
      end
      -- The spawner's stand before the walk.
      if data.rs ~= nil then M.apply_raise(entity, data) end
      -- The host's node roll for its insert (visual_mirror).
      if data.nof ~= nil then entity._mp_node_off = data.nof end
      -- The host's level-set home node: this side's own boss may
      -- come too late to give it (note_phase_copy).
      if data.hn ~= nil then
        entity.home_node = {pi = data.hn.pi, spi = data.hn.spi, ni = data.hn.ni, dir = data.hn.dir}
      end
      -- The host's hero rebalance before its levels, as on the host (hero_spawn
      -- scales right after the queue, before a KR1 build is applied).
      if type(entity.hero) == "table" and data.rbn ~= nil then
        local rb = M.rebal_hero_copy(entity, data)
        if not M._hero_rebal_logged[data.template] then
          M._hero_rebal_logged[data.template] = true
          log.info("[HERO_REBAL] client copy id=%d %s scaled as the host's: %s",
            data.id, data.template, rb)
        end
      end
      -- A hero copy's level and skill levels before its insert's level_up
      -- with `initial`. A skill this side's template lacks is left.
      if type(entity.hero) == "table" and (data.hsk ~= nil or data.hlv ~= nil)
          and not kr1_levels(entity) then
        local he, set, miss = entity.hero, 0, 0
        hold_switches(entity)
        if data.hlv ~= nil then he.level = data.hlv end
        for name, lv in pairs(data.hsk or {}) do
          local s = type(he.skills) == "table" and he.skills[name]
          if type(s) == "table" then
            s.level = lv
            set = set + 1
          else
            miss = miss + 1
          end
        end
        if not M._hero_levels_logged[data.template] then
          M._hero_levels_logged[data.template] = true
          log.info("[HERO_LEVELS] client copy id=%d %s level %s: %d skills set, %d not here",
            data.id, data.template, tostring(he.level), set, miss)
        end
      elseif type(entity.hero) == "table" and kr1_levels(entity) then
        -- A KR1-style copy starts at its template's level and climbs by the
        -- host's xp, with the host's bought KR1 build when one came.
        local kb = M.apply_kr1_build(entity, data)
        if not M._hero_levels_logged[data.template] then
          M._hero_levels_logged[data.template] = true
          log.info("[HERO_LEVELS] client copy id=%d %s level %s: kr1-style, climbs by host xp"
            .. " kr1b=%s", data.id, data.template, tostring(entity.hero.level), kb)
        end
      end

      -- Set nav_rally if provided (reinforcement rally/idle point)
      if data.rally and entity.nav_rally then
        if data.rally.cx and data.rally.cy then
          entity.nav_rally.center = {x = data.rally.cx, y = data.rally.cy}
        end
        if data.rally.px and data.rally.py then
          entity.nav_rally.pos = {x = data.rally.px, y = data.rally.py}
        end
      end

      -- Barrack identity before the reinforcement tag below.
      if camp then
        local slot = attach_to_camp(entity, camp)
        local st = M._merc
        st.attached = st.attached + 1
        merc_log("[MERC] attached id=%d %s to camp h:%s slot=%d stamp=%d tick=%d late=%d "
          .. "(attached=%d own blocked=%d)", data.id, data.template, clip(data.bh, 16), slot,
          stamp, now_tick, late, st.attached, st.blocked)
      end

      -- Set modifier target if applicable
      if data.mod_target and entity.modifier then
        entity.modifier.target_id = data.mod_target
      end

      -- Tag as host-spawned — client is a dumb renderer for this entity
      entity._host_spawned = true
      entity._mp_filtered = true   -- Skip insert_entity hook (already filtered)
      entity._mp_approved = true   -- Skip entity_insert_filter entirely
      if entity.health and type(entity.health.hp) == "number" and entity.health.hp <= 0 then
        jt_dying_first(entity, store, "spawn")
      end

      -- Tag reinforcements AND hero summons so the reinforcement host-authority
      -- (targeting nil, melee via synced soldier.target_id, combat from host
      -- events) applies on the client too. Hero summons arrive as soldiers with
      -- no tower_id (barracks soldiers never come through host_spawns), matching
      -- the routing in entity_insert_filter.
      if entity.reinforcement or (data.template and data.template:sub(1, 3) == "re_")
          or (entity.soldier and not entity.soldier.tower_id) then
        entity._mp_is_reinforcement = true
      end

      -- Hero summons and reinforcements (never a hero): owner, pet link and
      -- a safe selection.
      if entity.soldier and not entity.soldier.tower_id and not entity.hero then
        link_summon(entity, data, store)
      end
      -- A tower unit names this side's tower on the host's holder.
      if data.tw ~= nil and type(entity.soldier) == "table" and not entity.hero then
        tower_map = tower_map or M.tower_holder_map(store)   -- once per call
        M.attach_tower_unit(entity, data, tower_map)
      end
      -- Selecting any host copy can't throw.
      M.safe_info(entity)

      -- An enemy whose timed attacks run on the host only: its
      -- copy stands for the host's shots (combat_events ecast), not its own.
      local ce = package.loaded["mod.hooks.combat_events"]
      if entity.enemy and type(ce) == "table"
          and type(ce.mute_copy_timed_attacks) == "function" then
        pcall(ce.mute_copy_timed_attacks, entity)
      end
      -- A level boss whose phases follow the host's signals: the
      -- client's level script follows this copy.
      if entity.enemy and type(ce) == "table" and type(ce.note_boss_copy) == "function" then
        pcall(ce.note_boss_copy, entity)
      end
      -- A level boss whose script reads fields its level set after create
      -- the copy takes them from this side's own blocked one.
      if entity.enemy and type(ce) == "table" and type(ce.note_phase_copy) == "function" then
        pcall(ce.note_phase_copy, entity, store)
      end
      -- A level sleeper: its copy sleeps as the host's does.
      if data.sl == true and entity.enemy and type(ce) == "table"
          and type(ce.sleep_copy) == "function" then
        pcall(ce.sleep_copy, entity)
      end

      -- Deep diagnostic: log full entity state before insertion
      local has_main_script = entity.main_script ~= nil
      local has_systems = entity.systems ~= nil
      local nav_str = "nil"
      if entity.nav_path then
        nav_str = string.format("pi=%s spi=%s ni=%s path=%s",
          tostring(entity.nav_path.pi),
          tostring(entity.nav_path.spi),
          tostring(entity.nav_path.ni),
          tostring(entity.nav_path.path ~= nil))
      end
      log.info("[DIAG:APPLY_INSERT] id=%d(was %d) tmpl=%s pos=(%.0f,%.0f) hp=%s/%s " ..
        "nav={%s} main_script=%s _host_spawned=true E.last_id=%d stamp=%d tick=%d late=%d lsd=%s",
        data.id, local_assigned_id, data.template,
        data.x or 0, data.y or 0,
        tostring(data.hp), tostring(data.hp_max),
        nav_str,
        tostring(has_main_script),
        E and E.last_id or -1,
        stamp, now_tick, late,
        tostring(entity.lifespan and entity.lifespan.duration))

      -- Load texture atlas for heroes and soldiers (sprites may not be loaded on client)
      if data.template:sub(1, 5) == "hero_" or data.template:find("soldier") or data.template:find("re_") then
        pcall(function()
          local I = require("klove.image_db")
          if I and I.load_atlas then
            local texture_path = rawget(_G, "KR_PATH_ASSETS_GAME_TARGET")
            if texture_path then
              texture_path = texture_path .. "/images/fullhd"
            else
              texture_path = "_assets/kr1-desktop/images/fullhd"
            end
            -- Use correct scale (not 1, which makes sprites oversized)
            local scale = 1
            pcall(function()
              local game_gui = package.loaded["game_gui"]
              if not game_gui then
                for k, v in pairs(package.loaded) do
                  if type(v) == "table" and rawget(v, "power_1") then
                    game_gui = v; break
                  end
                end
              end
              if game_gui and game_gui.game and game_gui.game.ref_res then
                scale = game_gui.game.ref_res / 1024
              end
            end)
            I:load_atlas(scale, texture_path, "go_" .. data.template)
          end
        end)
      end

      -- Queued now, it waits in pending_inserts for the stamp.
      if stamp > now_tick then entity._mp_insert_at = stamp end
      -- Snapshot playback: its spot at the stamp, until a frame has it.
      if entity.enemy and snapshot.TEMPLATES[data.template] then
        entity._mp_snap_spawn = {tick = stamp, x = data.x, y = data.y}
      end
      -- Insert via ORIGINAL queue (bypass our hook to avoid re-blocking);
      -- none while that hook is off.
      if not M.queue_host_entity(simulation, entity) then return end
      if M.river_object(entity) then
        M.river_log("[RIVER] client copy %s id=%d stamp=%d tick=%d late=%d", data.template,
          data.id, stamp, now_tick, late)
      end

      M._spawns_received = M._spawns_received + 1

      -- Queue for verification on next census (queue_insert is deferred)
      M._diag_pending_verify[data.id] = {template = data.template, tick = store.tick or 0}
    end)
  end

  local post_last_id = E and E.last_id or -1
  log.info("[DIAG:APPLY_SPAWNS] Done. E.last_id went %d -> %d (delta=%d). Total received=%d collisions=%d",
    pre_last_id, post_last_id, post_last_id - pre_last_id,
    M._spawns_received, M._diag_id_collisions)
end

-- Drop held spawns (level end, quit, store change). Never inserts them.
function M.clear_held_spawns(reason)
  local n = #M._held_spawns
  M._held_spawns = {}
  M._held_store = nil
  M._held_last_tick = nil
  if n > 0 then
    log.info("[SPAWN_TICK] cleared %d held spawns (%s)", n, tostring(reason))
  end
end

-- game:restart() raises restart_count and sets tick 0 on the same store, and
-- never reaches M.reset or M.init: spawns held from the old run are dropped,
-- as held values are (track_values_tick). True when either changed since
-- the last call.
local function spawns_run_changed(store)
  local last = M._held_last_tick
  local now, restarts = store.tick, store.restart_count
  local changed = last ~= nil and (restarts ~= last.restarts
    or (type(now) == "number" and type(last.tick) == "number" and now < last.tick))
  M._held_last_tick = {tick = now, restarts = restarts}
  return changed
end

-- Client: a due copy that should wait for this side's own boss.
local function boss_copy_waits(data)
  local ce = package.loaded["mod.hooks.combat_events"]
  if type(ce) ~= "table" or type(ce.phase_copy_waits) ~= "function" then return false end
  local ok, waits = pcall(ce.phase_copy_waits, data.template, data.id)
  return ok and waits == true
end

-- CLIENT: queue every held spawn whose stamped tick is at most
-- SPAWN_LEAD_TICKS away (a mercenary: reached, stamp <= store.tick); a copy
-- queued early waits in pending_inserts for its stamp (hold_lead_spawns).
-- Called from the do_tick hook (store.tick == T, just before tick T+1 runs),
-- on packet arrival, and from update() as a fallback.
-- A due mercenary whose camp is not here yet stays held up to
-- MERC_HOLD_TICKS past its stamp, then is dropped; past MAX_MERC_WAITING such
-- copies in one call, the newer ones are dropped at once. The camps
-- come from one merc_camp_map per call, handed on to insert_spawns.
-- Returns the number released.
function M.release_due_spawns(store, simulation)
  local held = M._held_spawns
  if #held == 0 or not store or not simulation then return 0 end
  if M._held_store and M._held_store ~= store then
    M.clear_held_spawns("store changed")
    return 0
  end
  -- Level-load gap: hold, the store change above decides at level entry.
  if simulation.store ~= store then return 0 end
  if spawns_run_changed(store) then
    M.clear_held_spawns("restart")
    return 0
  end

  local now_tick = store.tick or 0
  local due, keep = {}, {}
  local camp_map, waiting, boss_waiting = nil, 0, 0
  for _, data in ipairs(held) do
    local stamp = data.tick or now_tick
    -- Non-mercenary copies go to pending_inserts SPAWN_LEAD_TICKS before
    -- their stamp, as the host's own do, so this side's
    -- victory check sees them; hold_lead_spawns keeps them to the stamp
    -- (none without the do_tick hook: then they wait here, as before).
    local hooked = simulation._mp_original_do_tick ~= nil
    local lead = (data.bh == nil and hooked) and M.SPAWN_LEAD_TICKS or 0
    if stamp - lead > now_tick then
      keep[#keep + 1] = data
    elseif data.bh == nil and boss_copy_waits(data) then
      -- An Origins boss copy before this side's own boss.
      if now_tick - stamp >= M.BOSS_COPY_HOLD_TICKS or boss_waiting >= M.MAX_BOSS_COPY_WAITING then
        local st = M._merc
        st.boss_lines = st.boss_lines + 1
        local write = st.boss_lines <= M.BOSS_COPY_INFO_MAX and log.info or log.debug
        write("[LEVEL_PHASE] client copy id=%s %s goes in without its level's fields: no own "
          .. "boss after %d ticks (#%d)", tostring(data.id), tostring(data.template),
          now_tick - stamp, st.boss_lines)
        due[#due + 1] = data
      else
        boss_waiting = boss_waiting + 1
        keep[#keep + 1] = data
      end
    elseif data.bh == nil then
      due[#due + 1] = data
    else
      camp_map = camp_map or merc_camp_map(store)
      if merc_map_camp(camp_map, data) then
        due[#due + 1] = data
      elseif now_tick - stamp >= M.MERC_HOLD_TICKS then
        drop_merc(data, now_tick, "no camp within " .. M.MERC_HOLD_TICKS .. " ticks")
      elseif waiting >= M.MAX_MERC_WAITING then
        drop_merc(data, now_tick, "no camp, " .. M.MAX_MERC_WAITING .. " copies already wait")
      else
        waiting = waiting + 1
        keep[#keep + 1] = data
      end
    end
  end
  M._held_spawns = keep
  if #due == 0 then return 0 end

  insert_spawns(due, store, simulation, camp_map)
  return #due
end

local function finite(v)
  return type(v) == "number" and v == v and v > -math.huge and v < math.huge
end

local function finite_or_nil(v)
  return v == nil or finite(v)
end

local function whole(v)
  return finite(v) and v == math.floor(v)
end

local function whole_index(v)
  return whole(v) and v >= 1
end

-- One host_spawns entry's field checks. Every
-- value written into the entity must be a finite number, or the game's
-- movement and health systems throw every frame; the template must be a
-- name (create_entity takes a table as a template too).
local function valid_spawn(data)
  if type(data) ~= "table" then return false end
  local id, tmpl = data.id, data.template
  if not finite(id) or id ~= math.floor(id) or id < 1 then return false end
  if type(tmpl) ~= "string" or #tmpl > M.MAX_TEMPLATE_LEN or not tmpl:match("^[%w_]+$") then
    return false
  end
  if not (finite_or_nil(data.tick) and finite(data.x) and finite(data.y)
      and finite_or_nil(data.hp) and finite_or_nil(data.hp_max)
      and finite_or_nil(data.mod_target)) then
    return false
  end
  -- hp_max divides the health bar: 1..HOST_VALUE_MAX, and hp at most that.
  local hmax = M.HOST_VALUE_MAX
  if data.hp_max ~= nil and (data.hp_max < 1 or data.hp_max > hmax) then return false end
  if data.hp ~= nil and data.hp > hmax then return false end
  -- nav indexes the game's path db: pi and spi whole and >= 1 here (the path
  -- itself is checked at insert). ni has no lower bound: the game's own death
  -- spawns can start at ni <= 0, and path_db clamps or skips it.
  local nav, rally = data.nav, data.rally
  if data.pid ~= nil and not whole_index(data.pid) then return false end
  if nav ~= nil and (type(nav) ~= "table" or not (whole_index(nav.pi)
      and whole_index(nav.spi) and whole(nav.ni))) then
    return false
  end
  if rally ~= nil and (type(rally) ~= "table" or not (finite_or_nil(rally.cx)
      and finite_or_nil(rally.cy) and finite_or_nil(rally.px) and finite_or_nil(rally.py))) then
    return false
  end
  -- A mercenary's plot: a holder id; its camp is checked at insert.
  if data.bh ~= nil and not merc_holder_ok(data.bh) then return false end
  -- A tower unit's holder, or false when the host had none.
  if data.tw ~= nil and data.tw ~= false and not merc_holder_ok(data.tw) then return false end
  if data.lsd ~= nil and not lifespan_ok(data.lsd) then return false end
  if data.nof ~= nil and not (whole(data.nof) and data.nof >= M.NODE_OFF_MIN
      and data.nof <= M.NODE_OFF_MAX) then
    return false
  end
  if not level_fields_ok(data) then return false end
  if data.hlv ~= nil and not hero_level_ok(data.hlv) then return false end
  if data.hsk ~= nil and not hero_skills_ok(data.hsk) then return false end
  if data.kr1b ~= nil and not M.kr1_ranks_ok(data.kr1b) then return false end
  if data.rbn ~= nil and not (whole(data.rbn) and data.rbn >= M.HERO_REBAL_N_MIN
      and data.rbn <= M.HERO_REBAL_N_MAX) then
    return false
  end
  local hn = data.hn   -- a node as nav, its path checked at insert
  if hn ~= nil and (type(hn) ~= "table" or not (whole_index(hn.pi) and whole_index(hn.spi)
      and whole(hn.ni) and (hn.dir == nil or (whole(hn.dir) and hn.dir >= -1 and hn.dir <= 1)))) then
    return false
  end
  return true
end

-- CLIENT: receive a host_spawns batch. Each entry carries the host's capture
-- tick. Entries are held until the local store.tick reaches that tick, then
-- queued so they insert at the start of tick+1 exactly as on the host. If the
-- client is already past the tick they are queued at once (late, logged at
-- debug with the shortfall). No position adjustment of any kind for late
-- spawns, and nothing ever waits for the peer.
-- Client: true when `store` is not the level main_hook has up
-- now: lockstep.store stays the old level's from its end, through the map
-- and the next level's loading, until lockstep.init gives the new one.
-- main_hook.store is nil there. Without main_hook (stub tests) nothing is
-- known and the store is taken.
local function store_left(store)
  local mh = package.loaded["mod.main_hook"]
  if type(mh) ~= "table" then return false end
  return mh.store ~= store
end

-- The spawn fields apply_spawns reads, as plain values: a kept
-- spawn is this copy, never the packet's table, so nothing else in it stays
-- alive. Its strings are bounded by valid_spawn (template, holders) or here
-- (owner, a hero template name).
local SPAWN_VALUES = {"id", "template", "tick", "x", "y", "hp", "hp_max", "mod_target",
  "bh", "tw", "lsd", "nof", "hlv", "owner", "sl", "csl", "cld", "cxp", "mr", "rs", "ic",
  "ms", "lc", "ul", "pid", "rbn"}
local SPAWN_PARTS = {nav = {"pi", "spi", "ni"}, rally = {"cx", "cy", "px", "py"},
  hn = {"pi", "spi", "ni", "dir"}, tp = {"lx", "ly", "rx", "ry"}, fw = {"x", "y"}}

local function plain_value(v)
  local t = type(v)
  return t == "number" or t == "boolean" or (t == "string" and #v <= M.MAX_TEMPLATE_LEN)
end

local function spawn_copy(data)
  local c = {}
  for _, k in ipairs(SPAWN_VALUES) do
    if plain_value(data[k]) then c[k] = data[k] end
  end
  for k, fields in pairs(SPAWN_PARTS) do
    local part = data[k]
    if type(part) == "table" then
      local p = {}
      for _, f in ipairs(fields) do
        if type(part[f]) == "number" then p[f] = part[f] end
      end
      c[k] = p
    end
  end
  if type(data.hsk) == "table" then   -- at most MAX_HERO_SKILLS names (valid_spawn)
    local s = {}
    for name, lv in pairs(data.hsk) do s[name] = lv end
    c.hsk = s
  end
  if type(data.kr1b) == "table" then   -- KR1_BUILD_RANKS numbers (valid_spawn)
    local r = {}
    for i = 1, M.KR1_BUILD_RANKS do r[i] = data.kr1b[i] end
    c.kr1b = r
  end
  return c
end

-- Spawns kept for a level that never came (session end), or an older
-- start's (the client's start_battle). Info lines at
-- most PRELEVEL_CLEAR_INFO_MAX a process (one per start_battle packet).
M.PRELEVEL_CLEAR_INFO_MAX = 8
M._prelevel_clear_info = 0
function M.clear_prelevel_spawns(reason)
  local n = #M._prelevel_spawns
  M._prelevel_spawns, M._prelevel_dropped = {}, 0
  if n > 0 and M._prelevel_clear_info < M.PRELEVEL_CLEAR_INFO_MAX then
    M._prelevel_clear_info = M._prelevel_clear_info + 1
    log.info("[SPAWN_TICK] dropped %d host spawns kept for the next level (%s)", n,
      tostring(reason))
  elseif n > 0 then
    log.debug("[SPAWN_TICK] dropped %d host spawns kept for the next level (%s)", n,
      tostring(reason))
  end
end

-- Client, no level store up: keep the valid spawns for the next
-- level's init, up to MAX_PRELEVEL_SPAWNS.
local function hold_prelevel_spawns(entities)
  local kept = M._prelevel_spawns
  local n0 = #kept
  for _, data in ipairs(entities) do
    if not valid_spawn(data) then
      note_bad_spawn("field")
    elseif #kept < M.MAX_PRELEVEL_SPAWNS then
      kept[#kept + 1] = spawn_copy(data)
    else
      M._prelevel_dropped = M._prelevel_dropped + 1
    end
  end
  log.debug("[SPAWN_TICK] no level store yet: kept %d host spawns for the next level"
    .. " (kept=%d dropped=%d)", #kept - n0, #kept, M._prelevel_dropped)
end

function M.apply_spawns(entities, store, simulation)
  if type(entities) ~= "table" then return end
  if not M.is_host and (not store or not simulation or store_left(store)) then
    hold_prelevel_spawns(entities)
    return
  end
  if not store or not simulation then return end

  if M._held_store and M._held_store ~= store then
    M.clear_held_spawns("store changed")
  end
  if spawns_run_changed(store) then M.clear_held_spawns("restart") end
  M._held_store = store

  local now_tick = store.tick or 0
  local held = M._held_spawns
  local st = M._spawn_tick_stats
  for _, data in ipairs(entities) do
    if not valid_spawn(data) then
      note_bad_spawn("field")
    else
      if data.tick == nil then data.tick = now_tick end
      held[#held + 1] = data
      if data.tick > now_tick then
        st.held = st.held + 1
        log.debug("[SPAWN_TICK] hold id=%s stamp=%d tick=%d ahead=%d",
          tostring(data.id), data.tick, now_tick, data.tick - now_tick)
      end
    end
  end

  -- Bound the queue: insert the oldest overflow early rather than drop it.
  local overflow = #held - M.MAX_HELD_SPAWNS
  if overflow > 0 then
    local early, rest = {}, {}
    for i, data in ipairs(held) do
      if i <= overflow then early[#early + 1] = data else rest[#rest + 1] = data end
    end
    M._held_spawns = rest
    st.overflow = st.overflow + overflow
    log.info("[SPAWN_TICK] hold queue over %d, inserting %d oldest early (total overflow=%d)",
      M.MAX_HELD_SPAWNS, overflow, st.overflow)
    insert_spawns(early, store, simulation)
  end

  -- The newest spawn tick is a host tick the host has reached: it widens the
  -- client's trust window for host death ticks. An enemy stamp runs
  -- SPAWN_LEAD_TICKS past its capture, taken off here.
  local newest
  for _, data in ipairs(entities) do
    if type(data) == "table" and type(data.tick) == "number"
        and (newest == nil or data.tick - M.SPAWN_LEAD_TICKS > newest) then
      newest = data.tick - M.SPAWN_LEAD_TICKS
    end
  end
  if newest then
    local ok, combat_ev = pcall(require, "mod.hooks.combat_events")
    if ok and combat_ev and combat_ev.note_host_tick then
      pcall(combat_ev.note_host_tick, newest, store)
    end
  end

  M.release_due_spawns(store, simulation)
end

-- Apply kill/gold corrections from host
-- A host gold or lives value: finite and in range, else
-- dropped and counted like a bad hp.
local function host_value_ok(v, what)
  if finite(v) and v >= -M.HOST_VALUE_MAX and v <= M.HOST_VALUE_MAX then return true end
  M._bad_corrections = M._bad_corrections + 1
  if M._bad_corrections <= M.BAD_CORRECTION_LOG_MAX then
    log.info("Dropped %s correction with a bad value (%s) (bad total=%d)", what, type(v),
      M._bad_corrections)
  end
  return false
end

--------------------------------------------------------------------------------
-- Client: host values held until the host's tick
--
-- The host leads the client by up to hundreds of ticks over Steam, so values
-- applied on arrival showed a later host value at an earlier client tick.
-- Each carries the host's store.tick when read (host_state `ht`, correction
-- `tick`). The client holds it until its own store.tick reaches that stamp and
-- applies it right after its own do_tick(T), before the net tick hash T. The
-- host reads both as of its hash T: gold at the end of do_tick(T) (corrections
-- and host_state gold alike); lives and enemy/hero HP have no host writers
-- between ticks but debug keys. A host gold write after hash T (upgrade_power,
-- a reward click) goes in the correction stamped T+1. Nothing ever waits for
-- the peer.
--
-- Within a kind, a value older than one already applied is skipped (stale).
-- On equal stamps host_state ranks newer (both carry the same end-of-T gold).
--------------------------------------------------------------------------------

local function new_value_stats()
  return {held = 0, on_time = 0, late = 0, max_late = 0, max_lead = 0, unstamped = 0,
    bad = 0, stale = 0, overflow = 0, errors = 0, replaced = 0, oc_cut = 0}
end
M._value_stats = new_value_stats()
M._target_stats = new_value_stats()
M._trap_value_stats = new_value_stats()   -- trap verdicts, not logged
M._tunnel_value_stats = new_value_stats()   -- host tunnel entries, not logged

-- target_sync bodies keep their own counters, so [VALUE_TICK] still counts
-- gold, lives and host_state only.
local function stats_for(kind)
  if kind == "targets" then return M._target_stats end
  if kind == "trap" then return M._trap_value_stats end
  if kind == "tunnel" then return M._tunnel_value_stats end
  return M._value_stats
end

local function drop_queue(q)
  local n = q.n
  q.buckets = {}
  q.n = 0
  q.upto = nil
  return n
end

-- Drop held values and the per-level ordering state (level end, store change,
-- tick going back). Never applies them.
function M.clear_held_values(reason)
  local n = drop_queue(M._held_values) + drop_queue(M._held_states)
    + drop_queue(M._held_targets)
  M._values_store = nil
  M._values_last_tick = nil
  M._value_rank = {}
  M._state_tick = nil
  M._state_hold_used = false
  M._value_bad_logged = {}
  if n > 0 then
    log.info("[VALUE_TICK] cleared %d held host values (%s)", n, tostring(reason))
  end
end

-- game:restart() sets tick 0 on the same
-- store: everything held and the newest-applied marks belong to the old run.
local function track_values_tick(store)
  local now = store.tick
  if not whole(now) then return end
  local last = M._values_last_tick
  if last and now < last then
    if M._held_values.n + M._held_states.n + M._held_targets.n > 0 or M._state_tick ~= nil
        or next(M._value_rank) ~= nil then
      log.info("[VALUE_TICK] store.tick went back %d -> %d, held values cleared", last, now)
    end
    M.clear_held_values("tick went back")
    M._values_store = store
  end
  M._values_last_tick = now
end

local function use_values_store(store)
  if M._values_store ~= store then
    if M._values_store ~= nil then M.clear_held_values("store changed") end
    M._values_store = store
  end
  track_values_tick(store)
end

-- Apply one value now, unless a newer value of its kind is already in.
-- entry: {kind = "state"|"gold"|"lives"|"targets", fn, data, stamp, rank};
-- stamp and rank are nil for an unstamped or bad-stamped value (applied, never
-- ranked).
local function apply_value(entry, store)
  local st = stats_for(entry.kind)
  if entry.rank then
    local key, newest = entry.rank, M._value_rank[entry.kind]
    if entry.kind == "state" then key, newest = entry.stamp, M._state_tick end
    if newest and key < newest then
      st.stale = st.stale + 1
      return
    end
  end
  -- A host_state older than the lives correction already in keeps those lives
  -- (writing them back would undo a defeat at 0 before the client's level
  -- system sees it). Its gold, `s` and `h` still apply.
  local keep_lives = entry.kind == "state" and entry.rank
      and (M._value_rank.lives or -1) > entry.rank
  local lives = store.lives
  local ok, err = pcall(entry.fn, entry.data, store)
  if keep_lives then store.lives = lives end
  if not ok then
    st.errors = st.errors + 1
    if st.errors <= 3 then
      log.error("[VALUE_TICK] applying a held %s failed: %s", entry.kind, tostring(err))
    end
  end
  if entry.rank then
    if entry.kind == "state" then
      M._state_tick = entry.stamp
      for _, kind in ipairs({"gold", "lives"}) do
        if (M._value_rank[kind] or -1) < entry.rank then M._value_rank[kind] = entry.rank end
      end
    elseif (M._value_rank[entry.kind] or -1) < entry.rank then
      M._value_rank[entry.kind] = entry.rank
    end
  end
end

-- A trusted stamp: whole, finite, and inside the window around the client tick,
-- and no later than `limit` when one is given.
local function value_stamp_ok(stamp, now, limit)
  return whole(stamp) and stamp >= now - M.VALUE_TICK_BEHIND
    and stamp <= now + M.VALUE_TICK_AHEAD and (limit == nil or stamp <= limit)
end

-- oc is an event list, not latest-wins state (the host's take_chase_out
-- empties it each send), so a held body replaced by a newer one of its stamp
-- (a pause) hands its chase starts on: `old`'s oc
-- first, then `new`'s, MAX_HELD_CHASES at most, the rest counted in st.oc_cut.
local function keep_replaced_chases(old, new, st)
  local old_oc = type(old) == "table" and old.oc or nil
  if type(old_oc) ~= "table" or #old_oc == 0 or type(new) ~= "table" then return end
  local new_oc = type(new.oc) == "table" and new.oc or {}
  local merged, n_old = {}, #old_oc
  for i = 1, n_old + #new_oc do
    local e = old_oc[i]
    if i > n_old then e = new_oc[i - n_old] end
    if #merged < M.MAX_HELD_CHASES then merged[#merged + 1] = e
    else st.oc_cut = st.oc_cut + 1 end
  end
  new.oc = merged
end

-- Hold `entry` until store.tick reaches `stamp`, or apply it now: no stamp
-- (old format), a bad stamp (counted), a stamp the client has reached, or a
-- full queue. `limit` (optional): the newest stamp trusted.
local function hold_or_apply(entry, stamp, store, limit)
  local st = stats_for(entry.kind)
  local now = store.tick
  if stamp == nil or not whole(now) then
    st.unstamped = st.unstamped + 1
    return apply_value(entry, store)
  end
  if not value_stamp_ok(stamp, now, limit) then
    st.bad = st.bad + 1
    -- a budget per kind, so target bodies can't use up gold's lines
    local logged = (M._value_bad_logged[entry.kind] or 0) + 1
    M._value_bad_logged[entry.kind] = logged
    if logged <= M.BAD_CORRECTION_LOG_MAX then
      log.info("[VALUE_TICK] %s with a bad tick stamp (%s), applied on arrival (bad total=%d)",
        entry.kind, type(stamp), st.bad)
    end
    return apply_value(entry, store)
  end
  entry.stamp = stamp
  -- on equal stamps host_state is the newer read (see the section comment).
  -- Trap verdicts are not ranked: each ends one copy on its own holder, so a
  -- smaller k for another holder must still apply. Tunnel entries likewise.
  if entry.kind ~= "trap" and entry.kind ~= "tunnel" then
    entry.rank = stamp * 2 + (entry.kind == "state" and 1 or 0)
  end
  if stamp <= now then
    st.late = st.late + 1
    if now - stamp > st.max_late then st.max_late = now - stamp end
    return apply_value(entry, store)
  end
  local q, cap = M._held_values, M.MAX_HELD_VALUES
  if entry.kind == "state" then q, cap = M._held_states, M.MAX_HELD_STATES end
  if entry.kind == "targets" then
    q, cap = M._held_targets, M.MAX_HELD_TARGETS
    -- One body per stamp, the newest: honest bodies share a stamp only while
    -- the tick stands still (pause), and then read the same state.
    local same = q.buckets[stamp]
    if same then
      keep_replaced_chases(same[1].data, entry.data, st)
      same[1] = entry
      st.replaced = st.replaced + 1
      return
    end
  end
  if q.n >= cap then
    st.overflow = st.overflow + 1
    local n = drop_queue(q)
    if st.overflow <= M.BAD_CORRECTION_LOG_MAX then
      log.info("[VALUE_TICK] hold queue full (%d), dropped it, %s applied on arrival "
        .. "(overflow=%d)", n, entry.kind, st.overflow)
    end
    -- Applied unranked: its future stamp must not make every later value
    -- stale until the client gets there.
    entry.stamp, entry.rank = nil, nil
    return apply_value(entry, store)
  end
  if q.n == 0 then q.upto = now end
  local bucket = q.buckets[stamp]
  if not bucket then
    bucket = {}
    q.buckets[stamp] = bucket
  end
  bucket[#bucket + 1] = entry
  q.n = q.n + 1
  st.held = st.held + 1
  if stamp - now > st.max_lead then st.max_lead = stamp - now end
end

--- Contract: the client's host_state handler (command_exec.lua) calls
--- this after its field checks, instead of applying the packet itself.
--- @param cmd_data table     the checked host_state body; `ht` is its host tick
--- @param store    table     lockstep.store
--- @param apply_fn function  apply_fn(cmd_data, store) writes gold, lives, `s`
---                           and `h`; called now or after the client's do_tick
---                           of tick ht, at most once, under pcall
--- @return boolean  false only for bad arguments (then the caller applies it)
function M.hold_host_state(cmd_data, store, apply_fn)
  if type(cmd_data) ~= "table" or type(store) ~= "table"
      or type(apply_fn) ~= "function" then
    return false
  end
  use_values_store(store)
  M._state_hold_used = true
  hold_or_apply({kind = "state", fn = apply_fn, data = cmd_data}, cmd_data.ht, store)
  return true
end

-- The newest target_sync stamp trusted at client tick `now`: the newest host
-- tick seen in the host's tick_cmds (lockstep._host_net_tick, checked there to
-- be whole and within its window; nil until one arrives and after reset_hooks),
-- or `now` if that is older or missing, plus TARGET_TICK_MARGIN.
local function target_stamp_limit(now)
  local ls = M.lockstep
  local nt = type(ls) == "table" and ls._host_net_tick or nil
  local interval = type(ls) == "table" and ls.NET_TICK_INTERVAL or nil
  if type(interval) ~= "number" or interval < 1 then interval = DEFAULT_NET_TICK_INTERVAL end
  local seen = whole(nt) and (nt + 1) * interval or nil
  if not whole(now) then return nil end
  if seen == nil or seen < now then seen = now end
  return seen + M.TARGET_TICK_MARGIN
end

--- Contract: target_sync.apply_target_data hands a stamped body here.
--- The host's scan reads soldier.target_id at the end of its tick `ht`; the
--- client applies the body right after its own do_tick(ht), so its copies
--- block the same enemy where the host's did, not a lead earlier.
--- @param cmd_data table     the target_sync body; `ht` is its host tick. Held as
---                           is: target_sync hands in its rebuilt copy
--- @param store    table     lockstep.store
--- @param apply_fn function  apply_fn(cmd_data, store); called now or after the
---                           client's do_tick of tick ht, at most once, under pcall;
---                           never for a held body a newer one of the same ht replaced
--- @return boolean  false on the host or for bad arguments (the caller applies it)
function M.hold_targets(cmd_data, store, apply_fn)
  if M.is_host or type(cmd_data) ~= "table" or type(store) ~= "table"
      or type(apply_fn) ~= "function" then
    return false
  end
  use_values_store(store)
  hold_or_apply({kind = "targets", fn = apply_fn, data = cmd_data}, cmd_data.ht, store,
    target_stamp_limit(store.tick))
  return true
end

-- The level's [LIVES_GUARD] counts live in combat_events.
local function note_lives(kind, lives)
  local ok, combat_ev = pcall(require, "mod.hooks.combat_events")
  if ok and type(combat_ev) == "table" and combat_ev.note_lives then
    pcall(combat_ev.note_lives, kind, lives)
  end
end

local function set_gold(v, store) store.player_gold = v end
local function set_lives(v, store)
  store.lives = v
  note_lives("applied", v)
end

-- A gold or lives correction (value already checked). Held only once
-- host_state is held too (M.hold_host_state in use): until then host_state
-- still lands on arrival, and a held older correction would undo its newer
-- value. Lives are held from the start: a lives 0 applied on arrival would end
-- the client's level before the host's. Returns false when
-- the caller should apply it now.
local function hold_correction_value(kind, value, stamp, store)
  use_values_store(store)
  if not M._state_hold_used and kind ~= "lives" then return false end
  hold_or_apply({kind = kind, fn = kind == "gold" and set_gold or set_lives, data = value},
    stamp, store)
  return true
end

-- Apply every entry of queue q whose stamp the client tick has reached, in
-- stamp order. Returns the number released.
local function release_queue(q, store)
  if q.n == 0 or not store then return 0 end
  if M._values_store ~= store then
    M.clear_held_values("store changed")
    return 0
  end
  track_values_tick(store)
  local now = store.tick
  local from = q.upto
  if q.n == 0 or not whole(now) or not from or from >= now then return 0 end
  local released = 0
  -- Every held stamp is > from (held only when > the client tick), so this
  -- walk is one step per client tick; it stops once the queue is empty.
  for t = from + 1, now do
    local bucket = q.buckets[t]
    if bucket then
      q.buckets[t] = nil
      q.n = q.n - #bucket
      for _, entry in ipairs(bucket) do
        local st = stats_for(entry.kind)
        st.on_time = st.on_time + 1
        apply_value(entry, store)
      end
      released = released + #bucket
      if q.n == 0 then break end
    end
  end
  q.upto = now
  return released
end

-- Client: held gold/lives corrections. Called right after do_tick, and from
-- update() if the do_tick hook is missing.
function M.release_due_values(store)
  return release_queue(M._held_values, store)
end

-- Client: held host_state snapshots. Called right after do_tick (after the
-- corrections of the same tick), and from update() if the do_tick hook is missing.
function M.release_due_states(store)
  return release_queue(M._held_states, store)
end

-- Client: held target_sync bodies. Called right after do_tick
-- (after host_state of the same tick), and from update() if the do_tick hook
-- is missing.
function M.release_due_targets(store)
  return release_queue(M._held_targets, store)
end

-- Host: one stamped gold correction for every tick in which gold changed, with
-- the value at the end of that tick (kill rewards, builds, sells, upgrades,
-- early wave calls and powers alike). host_state alone is sampled every 150 ms,
-- so the client would take a change up to 9 ticks late.
-- The level a gold / lives correction belongs to:
-- lockstep's round id, +1 at each level entry and the same on both sides (the
-- client takes the host's at start_battle). nil without lockstep.
local function level_round()
  local ls = M.lockstep
  return type(ls) == "table" and ls._sync_round_id or nil
end

-- Client: a gold / lives correction from this level? One sent in the last
-- level and read in this one would be held to its old tick and win over the
-- new start values: dropped, counted, logged under the bad cap.
M._other_level_values = 0
local function same_level(event)
  if event.rd == level_round() then return true end
  M._other_level_values = M._other_level_values + 1
  if M._other_level_values <= M.BAD_CORRECTION_LOG_MAX then
    log.info("Dropped %s correction from another level (round %s, ours %s; total %d)",
      tostring(event.type), type(event.rd) == "number" and tostring(event.rd) or type(event.rd),
      tostring(level_round()), M._other_level_values)
  end
  return false
end

local function note_host_gold(store)
  local gold = store.player_gold
  if not finite(gold) then return end
  M._host_tick_gold, M._host_tick_gold_at = gold, store.tick
  if gold == M._host_gold_sent then return end
  M._host_gold_sent = gold
  M._pending_corrections[#M._pending_corrections + 1] =
    {type = "gold", gold = gold, tick = store.tick, rd = level_round()}
end

-- Host: one stamped lives correction for every tick in which lives changed
-- with the value at the end of that tick. The client ignores its own leaks, so
-- this is how a leak or a defeat at 0 reaches it at the host's tick.
local function note_host_lives(store)
  local lives = store.lives
  if not finite(lives) or lives == M._host_lives_sent then return end
  M._host_lives_sent = lives
  M._pending_corrections[#M._pending_corrections + 1] =
    {type = "lives", lives = lives, tick = store.tick, rd = level_round()}
  -- Sent in the next frame, not after up to CORRECTION_INTERVAL: a client
  -- that trails by less than that (loopback, ~1 tick) still gets it before
  -- or at tick T. Lives change a few dozen times a level at most.
  M._last_correction_send = -math.huge
  note_lives("sent", lives)
end

local function log_value_stats(now)
  local st = M._value_stats
  log.info("[VALUE_TICK] tick=%d held=%d on_time=%d late=%d max_late=%d max_lead=%d "
    .. "unstamped=%d bad=%d stale=%d overflow=%d errors=%d queue=%d states=%d state_hold=%s",
    now, st.held, st.on_time, st.late, st.max_late, st.max_lead, st.unstamped, st.bad,
    st.stale, st.overflow, st.errors, M._held_values.n, M._held_states.n,
    tostring(M._state_hold_used))
end

-- [TARGET_TICK]: the target_sync hold, at the [VALUE_TICK] cadence.
local function log_target_stats(now)
  local st = M._target_stats
  log.info("[TARGET_TICK] tick=%d held=%d on_time=%d late=%d max_late=%d max_lead=%d "
    .. "unstamped=%d bad=%d stale=%d overflow=%d errors=%d queue=%d replaced=%d oc_cut=%d",
    now, st.held, st.on_time, st.late, st.max_late, st.max_lead, st.unstamped, st.bad,
    st.stale, st.overflow, st.errors, M._held_targets.n, st.replaced, st.oc_cut)
end

--------------------------------------------------------------------------------
-- Snapshot playback (test switch --mp-snapshots)
--------------------------------------------------------------------------------
-- The host captures snapshot.TEMPLATES enemies every SNAP_INTERVAL_TICKS and
-- sends the capture's parts unreliably (lockstep.send_snap), each a delta
-- against the newest capture every client acked. The client keeps the
-- frames by host tick, acks its newest complete one in its tick_cmds
-- (lockstep, sa / st), and in the main_script slot of its tick T writes the
-- host's tick-T position, facing, nav_path and sprite-1 animation into the
-- copy instead of resuming the copy's own script. HP and death stay on the
-- correction path: a copy that is dead or at hp <= 0 runs its
-- script, so y_enemy_death plays. No frame near T (FRESH_TICKS) or no state
-- for the id: the script runs as before.
M.SNAP_STATS_EVERY = 600     -- ticks between [SNAP] summary lines (10 s)
M.SNAP_ERROR_LOG_MAX = 3
M.SNAP_DEAD_HOLD_TICKS = 120 -- a copy whose host unit died waits this long for its k
M.SNAP_BLEND_TICKS = 6       -- back from its script: the gap closes over this many ticks
M.SNAP_BLEND_MAX_PX = 48     -- a larger gap is taken at once (never an honest one)
M.SNAP_NAV_CATCHUP_MAX = 8   -- path nodes a handed-back copy may step past at once

local SNAP_STAT_KEYS = {"driven", "lerp", "extrap", "held", "gone", "no_state", "waiting",
  "fallback", "dead_hold", "dead_release", "death_spot", "death_far", "blends", "snaps",
  "anim_bad", "nav_bad", "refused", "errors", "ignored"}

local function new_snap_stats()
  local st = {captures = 0, parts = 0, unsent = 0, bytes = 0, acks = 0, ack_refused = 0,
    max_step = 0}
  for _, k in ipairs(SNAP_STAT_KEYS) do st[k] = 0 end
  return st
end

-- The host decides: only the autotest runner's live config turns it on, so
-- normal play stays off.
local function snapshots_on()
  local r = package.loaded["mod.autotest.runner"]
  return type(r) == "table" and type(r.cfg) == "table" and r.cfg.snapshots == true
end

local function snap_now()
  local t = love and love.timer and love.timer.getTime and love.timer.getTime()
  if type(t) ~= "number" or t ~= t or t == math.huge or t == -math.huge then return nil end
  return t
end

-- Level entry, reset, restart: new host and client state.
local function snap_reset()
  M._snap_host = nil
  M._snap_client = nil
  M._snap_stats = new_snap_stats()
  M._snap_window = {parts = 0, bytes = 0, max_step = 0}
  M._snap_next_log = 0
  M._snap_error_n = 0
end

-- The transport's unreliable counts (sent, test drops, too big, failed).
local function udp_stats()
  local t = package.loaded["mod.net.transport"]
  local ok, u = pcall(function() return t.get_unreliable_stats() end)
  if ok and type(u) == "table" then return u end
  return {}
end

local function snap_line(st, tick, reason)
  if M.is_host then
    local w, hs = M._snap_window, M._snap_host and M._snap_host.stats or {}
    local u = udp_stats()
    log.info("[SNAP] host %s tick=%s captures=%d full=%d parts=%d unsent=%d bytes=%d "
      .. "window_bytes=%d (%.0f B/s) acks=%d ack_refused=%d bad_acks=%d deferred=%d "
      .. "udp_sent=%d udp_dropped=%d udp_too_big=%d udp_failed=%d", reason, tostring(tick),
      st.captures, hs.full or 0, st.parts, st.unsent, st.bytes, w.bytes,
      w.bytes * 60 / M.SNAP_STATS_EVERY, st.acks, st.ack_refused, hs.bad_acks or 0,
      hs.deferred or 0, u.sent or 0, u.dropped or 0, u.too_big or 0, u.failed or 0)
    M._snap_window = {parts = 0, bytes = 0, max_step = 0}
    return
  end
  local cs = M._snap_client and M._snap_client.stats or {}
  -- max_step_px: the largest move of a driven copy between two driven ticks,
  -- this window for the 10 s line, the level for a total
  local w = M._snap_window
  local max_step = reason == "every 10 s" and w.max_step or st.max_step
  local acked = M._snap_client and M._snap_client.acked_seq
  log.info("[SNAP] client %s tick=%s parts=%d frames=%d complete=%d acked=%s bad=%d "
    .. "stale=%d dup=%d no_base=%d over_budget=%d driven=%d lerp=%d extrap=%d held=%d "
    .. "gone=%d no_state=%d waiting=%d fallback=%d dead_hold=%d dead_release=%d "
    .. "death_spot=%d death_far=%d blends=%d snaps=%d max_step_px=%.2f "
    .. "anim_bad=%d nav_bad=%d refused=%d ignored=%d errors=%d",
    reason, tostring(tick), cs.parts or 0, cs.frames or 0, cs.complete or 0,
    tostring(acked), cs.bad or 0, cs.stale or 0, cs.dup or 0, cs.no_base or 0,
    cs.over_budget or 0, st.driven, st.lerp, st.extrap, st.held, st.gone, st.no_state,
    st.waiting, st.fallback, st.dead_hold, st.dead_release, st.death_spot, st.death_far,
    st.blends, st.snaps, max_step, st.anim_bad, st.nav_bad, st.refused, st.ignored,
    st.errors)
  w.max_step = 0
end

-- One line per level when anything happened (reset, victory, defeat).
local function log_snap_total(reason)
  local st = M._snap_stats
  if type(st) ~= "table" then return end
  if st.captures + st.driven + st.refused + st.waiting + st.acks + st.ignored == 0
      and not (M._snap_client and M._snap_client.stats.parts > 0) then
    return
  end
  snap_line(st, M.lockstep and M.lockstep.store and M.lockstep.store.tick, reason)
end

local function snap_note_error(err)
  local st = M._snap_stats
  st.errors = st.errors + 1
  M._snap_error_n = M._snap_error_n + 1
  if M._snap_error_n <= M.SNAP_ERROR_LOG_MAX then
    log.error("[SNAP] %s", clip(err, 200))
  end
end

-- Host, after tick T's systems: a capture every SNAP_INTERVAL_TICKS, its
-- parts sent at once.
local function snap_host_tick(store)
  local tick = store.tick
  if not whole(tick) or tick % snapshot.SNAP_INTERVAL_TICKS ~= 0 then return end
  if not snapshots_on() then return end
  local send = M.lockstep and M.lockstep.send_snap
  if type(send) ~= "function" then return end
  if not M._snap_host then M._snap_host = snapshot.new_host() end
  local parts = M._snap_host:capture_parts(store, tick)
  local st, w = M._snap_stats, M._snap_window
  st.captures = st.captures + 1
  for _, part in ipairs(parts) do
    local bytes = send(part)
    if type(bytes) == "number" then
      st.parts = st.parts + 1
      w.parts = w.parts + 1
      st.bytes = st.bytes + bytes
      w.bytes = w.bytes + bytes
    else
      st.unsent = st.unsent + 1
    end
  end
end

-- Host: a client acked capture sa at host tick st (lockstep's tick_cmds
-- branch, from_pid is the transport's sender, a connected peer). snapshot
-- checks the capture is in its ring with that tick and the pid's ack never
-- goes back. false = refused.
function M.snapshot_ack(from_pid, sa, st)
  if not M.is_host or type(from_pid) ~= "number" or not whole(sa) or not whole(st) then
    return false
  end
  if not M._snap_host then return false end
  local ok, res = pcall(M._snap_host.ack, M._snap_host, from_pid, sa, st)
  if not ok then
    snap_note_error(res)
    return false
  end
  if res then
    M._snap_stats.acks = M._snap_stats.acks + 1
  else
    M._snap_stats.ack_refused = M._snap_stats.ack_refused + 1
  end
  return res == true
end

-- Client: the ack for its next tick_cmds (seq, host tick of the newest
-- complete capture), or nil.
function M.snapshot_ack_state()
  if M.is_host or not M._snap_client or not snapshots_on() then return nil end
  return M._snap_client:ack_state()
end

-- Client: one part from the host (lockstep's snap branch takes it only from
-- the host's transport pid on the unreliable channel). Returns
-- the snapshot status.
function M.receive_snapshot(part)
  if M.is_host then return "dropped" end
  -- A test-only path; this side's own switch must be on too, so a
  -- host can't turn it on in normal play (the rig passes it to both roles)
  if not snapshots_on() then
    M._snap_stats.ignored = M._snap_stats.ignored + 1
    return "dropped"
  end
  if not M._snap_client then M._snap_client = snapshot.new_client() end
  local now = snap_now()
  if not now then return "dropped" end
  local ok, res = pcall(M._snap_client.receive_part, M._snap_client, part, now)
  if not ok then
    snap_note_error(res)
    return "dropped"
  end
  return res
end

-- The name on this side's own sprite prefix, or keep the current one.
local function snap_anim_ok(sprite, anim)
  local adb = package.loaded["animation_db"]
  if type(adb) ~= "table" or type(adb.has_animation) ~= "function" then return false end
  local full = type(sprite.prefix) == "string" and (sprite.prefix .. "_" .. anim) or anim
  return adb:has_animation(full) == true
end

-- Eligible copy not driven this tick: its script runs, and what the drive
-- remembers starts again (the host's unchanged animation is written again on
-- its return).
local function snap_release(e)
  e._mp_snap_anim, e._mp_snap_ats = nil, nil
  e._mp_snap_tick, e._mp_snap_blend = nil, nil
  return false
end

-- Where the copy goes this tick: the host's tick-T spot, or, back from its
-- script, that spot plus a gap that closes over SNAP_BLEND_TICKS (no snap).
local function snap_target(e, u, T, st)
  local blend = e._mp_snap_blend
  if e._mp_snap_tick ~= T - 1 then
    blend = nil
    local dx, dy = e.pos.x - u.x, e.pos.y - u.y
    local d = math.sqrt(dx * dx + dy * dy)
    if d > 0.5 and d <= M.SNAP_BLEND_MAX_PX then
      blend = {dx = dx, dy = dy, left = M.SNAP_BLEND_TICKS}
      st.blends = st.blends + 1
    elseif d > M.SNAP_BLEND_MAX_PX then
      st.snaps = st.snaps + 1   -- taken at once; max_step_px shows how far
    end
  end
  if blend then
    blend.left = blend.left - 1
    if blend.left <= 0 then blend = nil end
  end
  e._mp_snap_blend = blend
  if not blend then return u.x, u.y end
  local k = blend.left / M.SNAP_BLEND_TICKS
  return u.x + blend.dx * k, u.y + blend.dy * k
end

-- Handed back past the newest frame: the copy is up to EXTRAP_TICKS past
-- frame a's node, so step ni past every node already behind it, or the
-- script's next_entity_node walks it back.
local function snap_nav_catchup(e)
  local n = e.nav_path
  if type(n) ~= "table" or not whole(n.ni) or not nav_in_path_db(n) then return end
  local path = package.loaded["path_db"].paths[n.pi][n.spi]
  local dir = n.dir == -1 and -1 or 1
  for _ = 1, M.SNAP_NAV_CATCHUP_MAX do
    local cur, nxt = path[n.ni], path[n.ni + dir]
    if type(cur) ~= "table" or type(nxt) ~= "table" or not finite(cur.x) or not finite(cur.y)
        or not finite(nxt.x) or not finite(nxt.y) then
      return
    end
    -- past nxt along the segment cur -> nxt
    if (e.pos.x - nxt.x) * (nxt.x - cur.x) + (e.pos.y - nxt.y) * (nxt.y - cur.y) <= 0 then
      return
    end
    n.ni = n.ni + dir
  end
end

local function snap_drive(e, store)
  local c = M._snap_client
  if not c or M.is_host then return false end
  -- Only a host copy of a snapshot template, alive and in the store
  if not e._host_spawned or type(e.enemy) ~= "table" or type(e.health) ~= "table"
      or snapshot.TEMPLATES[e.template_name] ~= true or e.pending_removal then
    return false
  end
  -- No top on the id: an honest host passes 99999 in long
  -- levels; the host copy check above is what keeps local ids out.
  local id = e.id
  if type(id) ~= "number" or store.entities[id] ~= e then
    return false
  end
  local st = M._snap_stats
  local hp = e.health.hp
  local T = store.tick
  if e.health.dead or not finite(hp) or hp <= 0 then   -- its script plays the death
    -- pos only: it lies where the host's unit died, not on a lerp
    if whole(T) and c:is_fresh_at(T) then
      local x, y = c:death_spot(id, T)
      if x and (x ~= e.pos.x or y ~= e.pos.y) then
        local dx, dy = x - e.pos.x, y - e.pos.y
        if dx * dx + dy * dy <= M.SNAP_BLEND_MAX_PX * M.SNAP_BLEND_MAX_PX then
          e.pos.x, e.pos.y = x, y
          st.death_spot = st.death_spot + 1
        else
          st.death_far = st.death_far + 1   -- never a long jump
        end
      end
    end
    return snap_release(e)
  end
  if not whole(T) then return snap_release(e) end
  if not c:is_fresh_at(T) then
    if #c.order > 0 then st.fallback = st.fallback + 1 else st.waiting = st.waiting + 1 end
    return snap_release(e)
  end
  local u, how = c:unit_at_tick(id, T, e._mp_snap_spawn)
  if not u then
    -- gone from the next frame (goal line, tunnel) or past the extrapolation:
    -- the script walks on from here
    if how == "gone" or how == "held" then st[how] = st[how] + 1
    else st.no_state = st.no_state + 1 end
    if how == "held" and e._mp_snap_tick == T - 1 then pcall(snap_nav_catchup, e) end
    return snap_release(e)
  end
  if not finite(u.x) or not finite(u.y) then
    st.refused = st.refused + 1
    return snap_release(e)
  end
  if u.dead then
    -- the host's unit died; this copy dies at the stamped tick (k), in
    -- place, or after SNAP_DEAD_HOLD_TICKS runs its script again
    local since = e._mp_snap_dead_at or T
    e._mp_snap_dead_at = since
    if T - since > M.SNAP_DEAD_HOLD_TICKS then
      st.dead_release = st.dead_release + 1
      return snap_release(e)
    end
  else
    e._mp_snap_dead_at = nil
  end
  -- pos, sprite 1's flip_x / name / ts / loop / runs, nav_path pi/spi/ni
  local x, y = snap_target(e, u, T, st)
  -- every driven tick, the first after its script too:
  -- e.pos is still where last tick, drive, script or insert, left it
  do
    local dx, dy = x - e.pos.x, y - e.pos.y
    local step = math.sqrt(dx * dx + dy * dy)
    if step > st.max_step then st.max_step = step end
    if step > M._snap_window.max_step then M._snap_window.max_step = step end
  end
  e.pos.x, e.pos.y = x, y
  e._mp_snap_tick = T
  local s = e.render and e.render.sprites and e.render.sprites[1]
  if type(s) == "table" then s.flip_x = u.flip end
  local nav = e.nav_path
  if type(nav) == "table" and u.pi ~= nil then
    if nav_in_path_db(u) then
      nav.pi, nav.spi, nav.ni = u.pi, u.spi, u.ni
    else
      st.nav_bad = st.nav_bad + 1
    end
  end
  if u.dead then
    st.dead_hold = st.dead_hold + 1
  elseif type(s) == "table" and type(u.anim) == "string" and u.anim ~= ""
      and (u.anim ~= e._mp_snap_anim or u.ats ~= e._mp_snap_ats) then
    if snap_anim_ok(s, u.anim) then
      -- the game's own step is 1/60 s on desktop
      local ts = u.ats * snapshot.TICK_LENGTH
      if finite(store.tick_ts) and ts > store.tick_ts then ts = store.tick_ts end
      s.name, s.ts, s.runs, s.loop = u.anim, ts, 0, u.loop
    else
      st.anim_bad = st.anim_bad + 1
    end
    e._mp_snap_anim, e._mp_snap_ats = u.anim, u.ats
  end
  st.driven = st.driven + 1
  st[how] = (st[how] or 0) + 1
  return true
end

-- Client, target_sync's main_script loop, before the copy's script resumes:
-- true = this tick's state came from the host's snapshot, skip the script.
function M.snapshot_drive(e, store)
  if not M._snap_client then return false end
  local ok, res = pcall(snap_drive, e, store)
  if not ok then
    snap_note_error(res)
    return false
  end
  return res == true
end

-- Victory, defeat and restart are hooked above this section (module fields).
function M.snapshot_total(reason) log_snap_total(reason) end
function M.snapshot_reset() snap_reset() end
snap_reset()

local function snap_after_tick(store)
  local tick = store.tick
  if M.is_host then snap_host_tick(store) end
  if whole(tick) and tick >= M._snap_next_log then
    M._snap_next_log = tick + M.SNAP_STATS_EVERY
    local st = M._snap_stats
    if M.is_host and st.captures > 0 then snap_line(st, tick, "every 10 s")
    elseif not M.is_host and M._snap_client then snap_line(st, tick, "every 10 s") end
  end
end

-- A boss that re-forms as the same entity (KRF Umbra) is dead all through its
-- pieces; host_state d = true would kill a copy that re-formed first. While
-- dead it is left out; its splits and final death come as stamped events.
function M.dead_reformer(entity)
  local h = entity.health
  if type(h) ~= "table" or h.dead ~= true then return false end
  local ok, bm = pcall(boss_mirror)
  return ok and type(bm) == "table" and type(bm.TP_BOSSES) == "table"
    and bm.TP_BOSSES[entity.template_name] ~= nil
end

-- An enemy a KRF archmage twister picked up is dead (d = true)
-- with hp left until its removal next tick. Its host_state d = true would
-- kill the client's copy with a death; it is left out, and the pick-up
-- reaches the client as the health pass's die with tw (combat_events).
function M.twister_picked(entity)
  local h = entity.health
  if type(h) ~= "table" or h.dead ~= true then return false end
  local ce = package.loaded["mod.hooks.combat_events"]
  if type(ce) ~= "table" or type(ce.twister_flag) ~= "function" then return false end
  local ok, picked = pcall(ce.twister_flag, entity)
  return ok and picked == true
end

-- Both sides, after each tick: one info line each time this side's
-- re-forming boss (the host's own, the client's copy) splits or re-forms.
M.REFORM_LOOK_EVERY = 60      -- ticks between looks for the boss while none is followed
M._reform = nil               -- {e, dead, cycle}: the boss followed, or nil

function M.note_reform(store)
  local bm = boss_mirror()
  if rawget(_G, "KR_GAME") ~= bm.GAME or type(store.entities) ~= "table" then return end
  local r = M._reform
  if r and store.entities[r.e.id] ~= r.e then
    r, M._reform = nil, nil
  end
  if not r then
    if not whole(store.tick) or store.tick % M.REFORM_LOOK_EVERY ~= 0 then return end
    for _, e in pairs(store.entities) do
      if bm.TP_BOSSES[e.template_name] and (M.is_host or e._host_spawned)
          and type(e.health) == "table" then
        r = {e = e, dead = e.health.dead == true, cycle = 0}
        M._reform = r
        break
      end
    end
    if not r then return end
  end
  local h = r.e.health
  local dead = type(h) == "table" and h.dead == true
  if dead ~= r.dead then
    local side = M.is_host and "host" or "client"
    if dead then
      log.info("BOSS split %s id=%s cycle=%d dead (%s) tick=%s", tostring(r.e.template_name),
        tostring(r.e.id), r.cycle, side, tostring(store.tick))
    else
      r.cycle = r.cycle + 1
      log.info("BOSS reform %s id=%s cycle=%d hp=%s alive (%s) tick=%s",
        tostring(r.e.template_name), tostring(r.e.id), r.cycle, tostring(h.hp), side,
        tostring(store.tick))
    end
  end
  r.dead = dead
end

--------------------------------------------------------------------------------
-- Vez'nan's tower trap timeout. Each side timed its own click window, so a
-- late tap freed the tower on one screen only. The host sends the tick its
-- click loop times out (host_corrections "trap", k = T - 1); the client's
-- window runs TRAP_GRACE s longer as a fallback and ends at the verdict.
-- A trap freed by taps needs no packet: the copy counts the same routed taps.
--------------------------------------------------------------------------------
M.TRAP_TEMPLATE = "mod_veznan_tower"
M.TRAP_GRACE = 10          -- s added to a client copy's own click window
M.TRAP_MAX = 8             -- traps watched at once (eb_veznan casts one per 13 s)
M.TRAP_PENDING_TICKS = 120 -- a watched trap not in the store by then is let go
M._traps, M._trap_n, M._trap_store = {}, 0, nil
M._trap_counts = {watched = 0, full = 0, sent = 0, ended = 0, missed = 0}
M.TRAP_INFO_MAX = 64       -- [TRAP] info lines per store and run, then debug
M._trap_lines, M._trap_line_tick = 0, 0

-- A [TRAP] line at tick now: info for the first TRAP_INFO_MAX since the store
-- changed (trap_watch) or the tick went back (restart), then debug.
local function trap_log(now, fmt, ...)
  if now < M._trap_line_tick then M._trap_lines = 0 end
  M._trap_line_tick = now
  M._trap_lines = M._trap_lines + 1
  local write = M._trap_lines <= M.TRAP_INFO_MAX and log.info or log.debug
  write(fmt, ...)
end

-- A trap's tower holder id (checked as a peer's would be), or nil.
local function trap_holder(e, store)
  local m = type(e.modifier) == "table" and e.modifier
  local t = m and type(store) == "table" and type(store.entities) == "table"
    and store.entities[m.target_id]
  local h = type(t) == "table" and type(t.tower) == "table" and t.tower.holder_id
  if merc_holder_ok(h) then return h end
  return nil
end

-- Watch trap e (host: its own; client: the host's copy, armed). False when
-- not watched: no holder, or TRAP_MAX watched (the copy keeps its own window).
function M.trap_watch(e, store, armed)
  if type(e) ~= "table" or e._mp_trap_watched then return false end
  local h = trap_holder(e, store)
  if h == nil then return false end
  if M._trap_store ~= store then
    M._traps, M._trap_n, M._trap_store, M._trap_lines = {}, 0, store, 0
  end
  if M._trap_n >= M.TRAP_MAX then
    M._trap_counts.full = M._trap_counts.full + 1
    log.debug("[TRAP] holder=%s not watched: %d traps watched", tostring(h), M._trap_n)
    return false
  end
  if armed then
    local ct = type(e.click_time) == "number" and e.click_time or 0
    e.click_time = ct + M.TRAP_GRACE
  end
  e._mp_trap_watched = true
  M._trap_n = M._trap_n + 1
  M._traps[M._trap_n] = {e = e, h = h, at = whole(store.tick) and store.tick or 0,
    armed = armed == true}
  M._trap_counts.watched = M._trap_counts.watched + 1
  return true
end

-- One watched trap after do_tick(T); true while it stays watched.
local function trap_step(r, store, now)
  local e = r.e
  local inside = e.id ~= nil and store.entities[e.id] == e
  if inside then r.seen = true end
  if (r.seen and not inside) or e.pending_removal or now < r.at
      or (not r.seen and now - r.at > M.TRAP_PENDING_TICKS) then
    return false
  end
  local sprites = type(e.render) == "table" and e.render.sprites
  local s = type(sprites) == "table" and sprites[1]
  local name = type(s) == "table" and s.name
  if name ~= "hold" and name ~= "remove" then return true end
  local side = M.is_host and "host" or "client"
  if name == "remove" then
    trap_log(now, "[TRAP] holder=%s freed at tick %d (%s)", tostring(r.h), now, side)
    return false
  end
  if M.is_host then
    M._trap_counts.sent = M._trap_counts.sent + 1
    M.lockstep.send_game_command("host_corrections",
      {events = {{type = "trap", h = r.h, k = now - 1, rd = level_round()}}}, true)
    trap_log(now, "[TRAP] holder=%s timed out at tick %d (host)", tostring(r.h), now)
  else
    trap_log(now, "[TRAP] holder=%s timed out at tick %d (client, %s)", tostring(r.h), now,
      r.k and string.format("host k=%d", r.k) or "own window")
  end
  return false
end

-- Both sides, after each do_tick: each watched trap under its own pcall,
-- the list compacted in place.
function M.trap_tick(store)
  local n = M._trap_n
  if n == 0 then return end
  if M._trap_store ~= store or not whole(store.tick) then
    M._traps, M._trap_n, M._trap_store = {}, 0, nil
    return
  end
  local list, kept, now = M._traps, 0, store.tick
  for i = 1, n do
    local r = list[i]
    local ok, keep = pcall(trap_step, r, store, now)
    if not ok then
      M._do_tick_errors = M._do_tick_errors + 1
      if M._do_tick_errors <= 3 then log.error("[TRAP] watch failed: %s", tostring(keep)) end
      keep = false
    end
    if keep then
      kept = kept + 1
      list[kept] = r
    else
      r.e._mp_trap_watched = nil
    end
  end
  for i = kept + 1, n do list[i] = nil end
  M._trap_n = kept
end

-- Client, at the verdict's tick k: the oldest armed copy on that holder ends
-- its click window, so its loop leaves in the next do_tick.
local function trap_end_apply(verdict, store)
  for i = 1, M._trap_n do
    local r = M._traps[i]
    if r.armed and r.k == nil and r.h == verdict.h and M._trap_store == store then
      r.k = verdict.k
      r.e.click_time = 0
      M._trap_counts.ended = M._trap_counts.ended + 1
      return
    end
  end
  M._trap_counts.missed = M._trap_counts.missed + 1
  log.debug("[TRAP] host timeout holder=%s k=%d: no copy here", tostring(verdict.h), verdict.k)
end

-- Client: a host_corrections "trap" event, checked, held to its k (the
-- value hold: trust window up to the newest host tick seen, shared cap).
function M.trap_end_event(event, store)
  if M.is_host or not merc_holder_ok(event.h) or not whole(event.k) or event.k < 0 then
    M._bad_corrections = M._bad_corrections + 1
    if M._bad_corrections <= M.BAD_CORRECTION_LOG_MAX then
      log.info("Dropped trap correction with a bad holder or tick (bad total=%d)",
        M._bad_corrections)
    end
    return
  end
  -- sent before a restart or level change: it must not end a new trap early
  if not same_level(event) then return end
  use_values_store(store)
  local now = store.tick
  hold_or_apply({kind = "trap", fn = trap_end_apply, data = {h = event.h, k = event.k}},
    event.k, store, target_stamp_limit(now))
end

-- Host, after do_tick(k): each enemy its tunnels picked in this
-- tick goes out as host_corrections {type = "tunnel", id, k, rd}, one packet
-- per tick with picks. The pick ran in main_script of k; the host's copy
-- leaves store.entities in do_tick(k + 1).
function M.tunnel_note_tick(store)
  if not M.is_host or type(store) ~= "table" or type(store.entities) ~= "table"
      or not whole(store.tick) then
    return
  end
  local st = M._tunnel
  local events = nil
  for _, te in ipairs(tunnel_list(st, store)) do
    for _, p in ipairs(te.tunnel.picked_enemies) do
      local e = type(p) == "table" and p.entity or nil
      if type(p) == "table" and not p._mp_sent then
        p._mp_sent = true
        -- No top on the id: an honest host passes CLIENT_ID_OFFSET in long levels.
        if type(e) == "table" and type(e.enemy) == "table" and whole(e.id) and e.id >= 1 then
          events = events or {}
          events[#events + 1] = {type = "tunnel", id = e.id, k = store.tick, rd = level_round()}
        end
      end
    end
  end
  -- A fairy trail's pick is an entry too (queued for one tick only)
  local picks = trail_picks(store)
  if picks then
    for _, f in ipairs(picks) do
      local e = f.faerie_enemy
      if type(e.enemy) == "table" and whole(e.id) and e.id >= 1 then
        events = events or {}
        events[#events + 1] = {type = "tunnel", id = e.id, k = store.tick, rd = level_round()}
      end
    end
  end
  if not events then return end
  st.sent = st.sent + #events
  M.lockstep.send_game_command("host_corrections", {events = events}, true)
  log.debug("[TUNNEL_SYNC] host sent %d tunnel entries at tick %d (sent=%d)", #events,
    store.tick, st.sent)
end

-- Client: a host_corrections "tunnel" event, checked, held to its k (the
-- value hold: trust window up to the newest host tick seen, shared cap).
-- No top on the id: honest host ids pass CLIENT_ID_OFFSET in long levels. A
-- client-local entity under the id is never acted on: tunnel_entry_apply and
-- the wait (M.tunnel_wait_tick) both need a live _host_spawned enemy.
function M.tunnel_entry_event(event, store)
  if M.is_host or not whole(event.id) or event.id < 1 or not whole(event.k) or event.k < 0 then
    M._bad_corrections = M._bad_corrections + 1
    if M._bad_corrections <= M.BAD_CORRECTION_LOG_MAX then
      log.info("Dropped tunnel correction with a bad id or tick (bad total=%d)",
        M._bad_corrections)
    end
    return
  end
  if not same_level(event) then return end   -- sent before a restart or level change
  use_values_store(store)
  hold_or_apply({kind = "tunnel", fn = tunnel_entry_apply, data = {id = event.id, k = event.k}},
    event.k, store, target_stamp_limit(store.tick))
end

-- Called by the do_tick wrapper right after each game tick (store.tick == T).
function M.after_do_tick(store)
  if type(store) ~= "table" then return end
  if M.enabled then
    local ok, err = pcall(snap_after_tick, store)
    if not ok then snap_note_error(err) end
  end
  do
    local ok, err = pcall(M.note_reform, store)
    if not ok then
      M._do_tick_errors = M._do_tick_errors + 1
      if M._do_tick_errors <= 3 then
        log.error("[BOSS] note_reform failed: %s", tostring(err))
      end
    end
  end
  if M._trap_n > 0 then   -- both sides
    local ok, err = pcall(M.trap_tick, store)
    if not ok then
      M._do_tick_errors = M._do_tick_errors + 1
      if M._do_tick_errors <= 3 then log.error("[TRAP] trap_tick failed: %s", tostring(err)) end
    end
  end
  if M.is_host then
    if M.enabled then
      note_host_gold(store)
      note_host_lives(store)
      local ok, err = pcall(M.tunnel_note_tick, store)
      if not ok then
        M._do_tick_errors = M._do_tick_errors + 1
        if M._do_tick_errors <= 3 then
          log.error("[TUNNEL_SYNC] tunnel_note_tick failed: %s", tostring(err))
        end
      end
    end
    return
  end
  track_values_tick(store)
  do   -- host copies the client's tunnel picked
    local ok, err = pcall(M.tunnel_wait_tick, store)
    if not ok then
      M._do_tick_errors = M._do_tick_errors + 1
      if M._do_tick_errors <= 3 then
        log.error("[TUNNEL_SYNC] tunnel_wait_tick failed: %s", tostring(err))
      end
    end
  end
  if M._held_values.n > 0 then M.release_due_values(store) end
  if M._held_states.n > 0 then M.release_due_states(store) end
  if M._held_targets.n > 0 then M.release_due_targets(store) end
  local now = store.tick
  if whole(now) and now >= M._value_stats_next then
    M._value_stats_next = now + M.VALUE_STATS_EVERY
    local st = M._value_stats
    if st.held + st.late + st.unstamped + st.bad > 0 then log_value_stats(now) end
    st = M._target_stats
    if st.held + st.late + st.unstamped + st.bad > 0 then log_target_stats(now) end
  end
end

-- Client: this side's entity at a host correction's id
-- when it is the host's (combat_events.host_copy_at, the one rule), else
-- nil. One that names this side's own entity is dropped as a bad correction.
function M.host_copy_at(store, id, what)
  local ok, ce = pcall(require, "mod.hooks.combat_events")
  if not ok or type(ce) ~= "table" or type(ce.host_copy_at) ~= "function" then return nil end
  local e = ce.host_copy_at(store, id)
  if e == nil and type(store.entities) == "table" and store.entities[id] ~= nil then
    M._bad_corrections = M._bad_corrections + 1
    if M._bad_corrections <= M.BAD_CORRECTION_LOG_MAX then
      log.info("Dropped %s correction for id=%d: not a host copy here (bad total=%d)",
        clip(what, 8), id, M._bad_corrections)
    end
  end
  return e
end

function M.apply_corrections(events, store)
  if type(events) ~= "table" or not store then return end

  for _, event in ipairs(events) do
    pcall(function()
      if type(event) ~= "table" then
        M._bad_corrections = M._bad_corrections + 1
        if M._bad_corrections <= M.BAD_CORRECTION_LOG_MAX then
          log.info("Dropped correction that is not an object (%s) (bad total=%d)",
            type(event), M._bad_corrections)
        end
        return
      end
      if event.type == "kill" then
        -- Same death tick as the host: queued in combat_events with the
        -- host's tick. Without a tick, with a tick outside the client's trust
        -- window, or without the client health hook: kill now, and mark it so
        -- the client death gate lets it die.
        local held = false
        if type(event.tick) == "number" then
          local ok, combat_ev = pcall(require, "mod.hooks.combat_events")
          if ok and combat_ev and combat_ev.hold_host_death then
            held = combat_ev.hold_host_death(event.id, event.tick, store)
          end
        end
        local entity = not held and M.host_copy_at(store, event.id, "kill")
        if not held and entity and entity.health and not entity.health.dead then
          jt_dying_first(entity, store, "kill")
          entity.health.hp = -9999  -- Let game's death system handle animation
          entity._mp_host_dead = true
        end
      elseif event.type == "hp" then
        -- hp must be a finite number: anything else makes the game's health
        -- pass throw every frame. Drop and count it.
        local hp = event.hp
        if type(hp) ~= "number" or hp ~= hp or hp == math.huge or hp == -math.huge then
          M._bad_corrections = M._bad_corrections + 1
          if M._bad_corrections <= M.BAD_CORRECTION_LOG_MAX then
            log.info("Dropped hp correction with bad hp (%s) for id=%s (bad total=%d)",
              type(hp), type(event.id) == "number" and event.id or type(event.id),
              M._bad_corrections)
          end
          return
        end
        local entity = M.host_copy_at(store, event.id, "hp")
        if entity and entity.health and not entity.health.dead then
          if hp <= 0 then jt_dying_first(entity, store, "hp correction") end
          entity.health.hp = hp
          if hp <= 0 then entity._mp_host_dead = true end
        end
      elseif event.type == "trap" then
        M.trap_end_event(event, store)   -- held to its k
      elseif event.type == "tunnel" then
        M.tunnel_entry_event(event, store)   -- held to its k
      elseif (event.type == "gold" or event.type == "lives") and not same_level(event) then
        return   -- another level's value, counted in same_level
      elseif event.type == "gold" then
        -- `tick`: host tick it was read at; held to that tick.
        if event.gold ~= nil and host_value_ok(event.gold, "gold")
            and not hold_correction_value("gold", event.gold, event.tick, store) then
          store.player_gold = event.gold
        end
      elseif event.type == "lives" then
        if event.lives ~= nil and host_value_ok(event.lives, "lives")
            and not hold_correction_value("lives", event.lives, event.tick, store) then
          set_lives(event.lives, store)
        end
      elseif event.type == "victory" or event.type == "defeat" then
        -- The client's own victory waits for this (level_end.lua),
        -- which also writes the "Host reports" line, once per level attempt.
        local ok, level_end = pcall(require, "mod.net.level_end")
        if ok and type(level_end) == "table" then level_end.note_host_end(event.type, store) end
      end
    end)
  end

  M._corrections_applied = M._corrections_applied + #events
end

--------------------------------------------------------------------------------
-- Host: Periodic HP scan (replaces entity-damaged signal which is unreliable)
--------------------------------------------------------------------------------

-- Hero rally and form in host_state.
-- rx, ry: the hero's home point (nav_rally.pos), whole pixels, sent only as a
-- finite pair within +-MAX_RALLY_COORD.
-- pf: render.sprites[1].prefix (forms swap it), at most MAX_TEMPLATE_LEN word
-- characters, else absent.
M.MAX_RALLY_COORD = 10000

local function whole_coord(v)
  if type(v) ~= "number" or v ~= v then return nil end
  if v < -M.MAX_RALLY_COORD or v > M.MAX_RALLY_COORD then return nil end
  return math.floor(v + 0.5)
end

local function hero_rally(entity)
  local p = type(entity.nav_rally) == "table" and entity.nav_rally.pos
  if type(p) ~= "table" then return nil end
  local rx, ry = whole_coord(p.x), whole_coord(p.y)
  if rx == nil or ry == nil then return nil end
  return rx, ry
end

-- 1 for a stage hero (the level's own), else nil. Host entries carry `st`
-- (`bst` on a blocker) so the client never takes a player's ported hero of the
-- same template for it.
function M.stage_st(entity)
  local h = type(entity) == "table" and entity.hero
  return type(h) == "table" and h.stage_hero and 1 or nil
end

local function hero_prefix(entity)
  local sprites = type(entity.render) == "table" and entity.render.sprites
  local s = type(sprites) == "table" and sprites[1]
  local pf = type(s) == "table" and s.prefix
  if type(pf) ~= "string" or #pf > M.MAX_TEMPLATE_LEN or not pf:match("^[%w_]+$") then
    return nil
  end
  return pf
end

-- State snapshot: HP/death for enemies, position+HP for heroes.
-- Enemies walk their own paths (spawned with same nav_path data) — no position
-- snapping, which causes visible jitter. Only HP and death are synced.
-- Heroes get position corrections because movement is player-controlled and
-- ability targeting depends on precise position.
function M.scan_entity_state()
  if not M.is_host or not M.lockstep or not M.lockstep.store then return end

  local now = os.clock()
  if now - M._last_hp_scan < M.HP_SCAN_INTERVAL then return end
  M._last_hp_scan = now

  local store = M.lockstep.store
  if not store.entities then return end

  local snapshot = {}
  local heroes = {}

  for id, entity in pairs(store.entities) do
    if not entity.pos then
      -- skip entities without position
    elseif entity.hero and entity.template_name then
      -- Hero: position (for smooth lerp) + HP/XP/death, rally and form
      local hp = entity.health and entity.health.hp or nil
      local dead = entity.health and entity.health.dead or false
      local rx, ry = hero_rally(entity)
      table.insert(heroes, {
        t = entity.template_name,
        -- A clone (KRO hero_durax_clone) shares its template with the other
        -- clones alive; its copy keeps this host id.
        id = entity.clone ~= nil and id or nil,
        st = M.stage_st(entity),   -- a stage hero, never a player's
        x = math.floor(entity.pos.x),
        y = math.floor(entity.pos.y),
        hp = hp,
        d = dead or nil,
        xp = entity.hero.xp or nil,
        rx = rx,
        ry = ry,
        pf = hero_prefix(entity),
        sd = M.selfdestruct_sent(entity),
        sdt = M.selfdestruct_skip_sent(entity),
      })
    elseif is_synced_entity(entity.template_name)
        and not (entity.soldier and entity.soldier.tower_id)
        and not M.dead_reformer(entity) and not M.twister_picked(entity) then
      -- Enemy/synced entity: HP and death only (no position — causes jitter).
      -- Barrack soldiers are left out: their ids differ on each
      -- machine; their HP and deaths go by holder and slot in combat_events.
      local hp = entity.health and entity.health.hp or nil
      local dead = entity.health and entity.health.dead or false
      if hp or dead then
        table.insert(snapshot, {
          id = id,
          hp = hp,
          d = dead or nil,
        })
      end
    end
  end

  if #snapshot > 0 or #heroes > 0 then
    M.lockstep.send_game_command("host_state", {
      s = snapshot,        -- enemies: HP/death only (matched by ID)
      h = heroes,          -- heroes: position+HP+XP (matched by template)
      -- gold as of hash T (end of do_tick(T)); a later write rides the T+1
      -- correction. store.player_gold if the do_tick hook is missing.
      gold = M._host_tick_gold_at == store.tick and M._host_tick_gold or store.player_gold,
      lives = store.lives,
      ht = store.tick,     -- host tick of this snapshot (M.hold_host_state)
    }, true)
  end
end

--------------------------------------------------------------------------------
-- Host: Full target sync (every 50ms)
-- Sends ALL targeting data (towers, soldiers, heroes, enemy blockers) to
-- clients. Clients use this as their ONLY source of targeting decisions —
-- no local computation.
--------------------------------------------------------------------------------

-- A tower entry's target id names a live (not dead) entity in the host store.
function M.live_target(store, tid)
  local t = tid ~= nil and store.entities[tid] or nil
  return type(t) == "table" and type(t.health) == "table" and not t.health.dead
end

function M.scan_all_targets()
  if not M.is_host or not M.lockstep or not M.lockstep.store then return end

  local now = os.clock()
  if now - M._last_target_sync_send < M.TARGET_SYNC_INTERVAL then return end
  M._last_target_sync_send = now

  local store = M.lockstep.store
  if not store.entities then return end

  -- Get persistent target map from target_sync (survives across coroutine yields)
  local persistent_targets = {}
  local ts_mod = nil
  pcall(function()
    local ts = require("mod.hooks.target_sync")
    persistent_targets = ts._persistent_targets or {}
    ts_mod = ts
  end)
  -- Level guards: named by post (target_sync.guard_post).
  local guard_post = ts_mod and type(ts_mod.guard_post) == "function" and ts_mod.guard_post
    or nil

  local towers = {}          -- tower targeting (from persistent target map)
  local heroes = {}          -- hero targeting (from soldier.target_id)
  local soldiers = {}        -- barracks soldier targeting
  local reinforcements = {}  -- reinforcement targeting (host-assigned IDs)
  local guards = {}          -- level guard targeting (soldier.target_id, by post)
  local enemies = {}         -- enemy blocker sync (who enemy fights back)

  for id, entity in pairs(store.entities) do
    -- TOWER targets: read from persistent target map (more reliable than _mp_last_target)
    if entity.tower and entity.tower.holder_id then
      local tid = persistent_targets[id] or entity._mp_last_target
      if not M.live_target(store, tid) then tid = nil end
      -- An OWN_EFFECT tower's power ask pick (necromancer pestilence)
      local pw = ts_mod and type(ts_mod._power_targets) == "table" and ts_mod._power_targets[id]
      -- With its cast tick `pk`, while the pick is in the store (dead
      -- too: the copy casts each host cast once, target_sync.note_power_cast)
      local pk = pw ~= nil and type(ts_mod.power_cast_tick) == "function"
        and ts_mod.power_cast_tick(id) or nil
      if pw == nil or store.entities[pw] == nil then pw, pk = nil, nil end
      if tid or pw then
        table.insert(towers, {
          h = entity.tower.holder_id,
          tid = tid,
          pw = pw,
          pk = pk,
        })
      end
    end

    -- HERO targets: read soldier.target_id (melee engagement)
    if entity.hero and entity.soldier and entity.template_name then
      local target_id = entity.soldier.target_id
      local clone_id = entity.clone ~= nil and id or nil
      if target_id and store.entities[target_id] then
        local target = store.entities[target_id]
        if target.health and not target.health.dead then
          table.insert(heroes, {
            t = entity.template_name,
            id = clone_id,
            st = M.stage_st(entity),
            tid = target_id,
          })
        end
      else
        table.insert(heroes, {
          t = entity.template_name,
          id = clone_id,
          st = M.stage_st(entity),
          tid = 0,
        })
      end
    end

    -- BARRACKS SOLDIER targets: identified by tower holder_id + slot
    -- Check persistent_targets (ranged soldiers) then soldier.target_id (melee)
    if entity.tower and entity.barrack and entity.barrack.soldiers then
      local holder_id = entity.tower.holder_id
      if holder_id then
        for slot, soldier in pairs(entity.barrack.soldiers) do
          if type(soldier) == "table" and soldier.soldier and soldier.soldier.target_id then
            local tid = soldier.soldier.target_id
            if tid and store.entities[tid] and store.entities[tid].health
                and not store.entities[tid].health.dead then
              table.insert(soldiers, {
                h = holder_id,
                s = slot,
                tid = tid,
              })
            end
          elseif type(soldier) == "table" and soldier.soldier
              and not (soldier.health and soldier.health.dead) then
            -- No melee target here; tid 0 lets the client's copy go
            -- (as reinforcements do), so no enemy copy waits for it.
            table.insert(soldiers, {h = holder_id, s = slot, tid = 0})
          end
        end
      end
    end

    -- REINFORCEMENT targets: identified by entity ID (host-assigned, same on both clients)
    -- Use _mp_is_reinforcement tag (set at creation, survives ECS processing)
    -- ONLY send soldier.target_id (melee engagement). Do NOT send ranged targets —
    -- ranged attacks are driven purely by combat events. Sending persistent_targets
    -- would cause the client to walk the reinforcement toward a ranged target.
    local is_reinf = entity.reinforcement or entity._mp_is_reinforcement
    if is_reinf and not entity.tower and not entity.hero then
      local tid = entity.soldier and entity.soldier.target_id
      if tid and store.entities[tid] and store.entities[tid].health
          and not store.entities[tid].health.dead then
        table.insert(reinforcements, {
          id = id,
          tid = tid,
        })
      else
        -- No melee target — send tid=0 so client unblocks
        table.insert(reinforcements, {
          id = id,
          tid = 0,
        })
      end
    end

    -- LEVEL GUARD targets: soldier.target_id (melee engagement),
    -- identified by the guard's post from the level data.
    if guard_post and entity.soldier and not (entity.health and entity.health.dead) then
      local gx, gy = guard_post(entity)
      local tid = gx and entity.soldier.target_id
      local target = tid and store.entities[tid]
      if target and target.health and not target.health.dead then
        table.insert(guards, { gx = gx, gy = gy, tid = tid })
      end
    end

    -- ENEMY BLOCKERS: who the enemy is attacking back (primary blocker)
    if entity.enemy and entity.enemy.blockers and #entity.enemy.blockers > 0 then
      local blocker_id = entity.enemy.blockers[1]
      local blocker = store.entities[blocker_id]
      if blocker and not (blocker.health and blocker.health.dead) then
        local entry = { eid = id }
        -- The host's blocker stands at its slot (motion.arrived, what
        -- SU.y_wait_for_blocker waits on); the
        -- client's copy may end its own wait on this word (combat_events).
        if type(blocker.motion) == "table" and blocker.motion.arrived then entry.ba = 1 end
        if blocker.hero and blocker.template_name then
          entry.bt = blocker.template_name
          if blocker.clone ~= nil then entry.bid = blocker_id end
          entry.bst = M.stage_st(blocker)
        elseif (blocker.reinforcement or blocker._mp_is_reinforcement) and not blocker.hero then
          -- A hero summon, reinforcement or tower unit is a host
          -- copy the client names by host id (target_sync e: host_copy_at).
          entry.bid = blocker_id
        elseif blocker.soldier and blocker.soldier.tower_id then
          local tower = M.named_tower(blocker, store)   -- id or table
          if tower and tower.tower and tower.tower.holder_id and tower.barrack then
            entry.bh = tower.tower.holder_id
            for s, sol in pairs(tower.barrack.soldiers) do
              if type(sol) == "table" and sol.id == blocker_id then
                entry.bs = s
                break
              end
            end
          end
        elseif guard_post then
          local gx, gy = guard_post(blocker)
          if gx then entry.bgx, entry.bgy = gx, gy end
        end
        if entry.bt or (entry.bh and entry.bs) or entry.bgx or entry.bid then
          table.insert(enemies, entry)
        end
      end
    end
  end

  -- Tower-owned units with their own finder (target_sync owned_units): by
  -- tower holder, template and rank.
  local owned = {}
  -- These units' chase starts go out as oc events instead
  local events = ts_mod and type(ts_mod.OWNED_EVENT_TEMPLATES) == "table"
    and ts_mod.OWNED_EVENT_TEMPLATES or {}
  if ts_mod and type(ts_mod.owned_units) == "function" then
    local ok, by = pcall(ts_mod.owned_units, store)
    if ok and type(by) == "table" then
      for tower, t in pairs(by) do
        for tmpl, list in pairs(t) do
          if events[tmpl] then list = {} end
          for n, u in ipairs(list) do
            -- A KRO sentinel chases chasing_target_id, not always its finder's
            -- result (the second takes targets[2] when its sister has the first).
            local tid = u.chasing_target_id
            if not (type(tid) == "number" and store.entities[tid]) then
              tid = persistent_targets[u.id]
            end
            local target = tid and store.entities[tid]
            if target and target.health and not target.health.dead then
              owned[#owned + 1] = {h = tower.tower.holder_id, t = tmpl, n = n, tid = tid}
            end
          end
        end
      end
    end
  end

  if #guards > 0 and ts_mod and type(ts_mod.note_guards_sent) == "function" then
    pcall(ts_mod.note_guards_sent, guards)
  end
  local oc = nil
  if ts_mod and type(ts_mod.take_chase_out) == "function" then
    local ok, list = pcall(ts_mod.take_chase_out)
    if ok and type(list) == "table" then oc = list end
  end
  if #towers > 0 or #heroes > 0 or #soldiers > 0 or #reinforcements > 0 or #enemies > 0
      or #guards > 0 or #owned > 0 or oc then
    M.lockstep.send_game_command("target_sync", {
      t = #towers > 0 and towers or nil,
      h = #heroes > 0 and heroes or nil,
      s = #soldiers > 0 and soldiers or nil,
      r = #reinforcements > 0 and reinforcements or nil,
      g = #guards > 0 and guards or nil,
      e = #enemies > 0 and enemies or nil,
      p = #owned > 0 and owned or nil,
      oc = oc,   -- chase starts, host tick k each
      -- host tick these targets were read at; the client holds the
      -- body to it (target_sync.apply_target_data -> M.hold_targets)
      ht = store.tick,
    }, true)
  end
end

--------------------------------------------------------------------------------
-- Init / Update / Reset
--------------------------------------------------------------------------------

function M.init(lockstep_ref)
  M._hero_levels_logged = {}
  M._hero_rebal_logged = {}
  M._level_fields_logged = {}
  M._unit_level_logged = {}
  M._unit_level_info = 0
  M._sd_stats = {sent = 0, set = 0, used = 0, own = 0, held = 0}
  M.lockstep = lockstep_ref
  M.is_host = lockstep_ref and lockstep_ref.is_host or false
  M.enabled = lockstep_ref and lockstep_ref.lobby_ready or false

  M._pending_spawns = {}
  M._pending_corrections = {}
  M._signals_hooked = false
  M._spawns_sent = 0
  M._spawns_received = 0
  M._spawns_blocked = 0
  M._xbuff = {r3 = 0, mage = 0, fail = 0}
  M._corrections_sent = 0
  M._corrections_applied = 0
  M._last_correction_send = 0
  M.clear_held_spawns("init")
  M._spawn_tick_stats = {on_time = 0, late = 0, max_late = 0, held = 0, overflow = 0,
  walked = 0, walk_nodes = 0, walk_skipped = 0}
  M.clear_held_values("init")
  M._value_stats = new_value_stats()
  M._target_stats = new_value_stats()
  M._value_stats_next = 0
  M._host_gold_sent = nil
  M._host_lives_sent = nil
  M._host_tick_gold = nil
  M._host_tick_gold_at = nil
  -- Re-armed at level entry only, not in reset().
  M._summon_log_n = 0
  M._spawn_block_log_n = 0
  M._id_refused = 0
  M._id_moved = 0               -- own cosmetics moved off a host id
  M._bad_scripts = 0
  M._id_replaced = 0
  M._own_cast_blocked = 0
  M._own_hero_cast_blocked = 0
  M._hero_buff_nt = nil
  M._hero_buff_seen = {}
  M._hero_buff_repeats = 0
  M._hero_dust_rm = 0
  M._river_log_n = 0
  M._river_refused = 0
  M._flush_log_n = 0
  M._pet_level_fail_logged = false
  M._soldier_buffs_sent = 0
  M._holy = { shown = 0, refused = 0 }
  M._enemy_buffs = new_enemy_buff_stats()
  M._heal_passed = 0   -- client heal copies passed at full HP (bind_heal_pass)
  M._enemy_buff_nt = nil
  M._enemy_buff_seen = {}
  M._chill = {}
  M._chill_pending = {}
  M._tunnel = new_tunnel_stats()
  M._merc = new_merc_stats()
  M._raise = new_raise_stats()
  M._tower_units = M.new_tower_unit_stats()
  M._pickpocket = new_pickpocket_stats()
  snap_reset()

  -- Hook simulation if available
  if lockstep_ref and lockstep_ref.simulation then
    M.hook_simulation(lockstep_ref.simulation)
  end
  -- Client: host spawns that came before this level's store, held to their
  -- stamps from here like any other. Only in a session: a solo level takes none.
  local early = M._prelevel_spawns
  M._prelevel_spawns = {}
  local use = #early > 0 and not M.is_host and lockstep_ref ~= nil and lockstep_ref.store ~= nil
    and lockstep_ref.enabled == true and lockstep_ref.lobby_ready == true
  if #early > 0 or M._prelevel_dropped > 0 then
    log.info("[SPAWN_TICK] %d host spawns came before the level store, %s (dropped=%d)",
      #early, use and "held to their ticks" or "not used (no session)", M._prelevel_dropped)
  end
  M._prelevel_dropped = 0
  if use then
    M.apply_spawns(early, lockstep_ref.store, lockstep_ref.simulation)
  end
  -- Client victory waits for the host's end.
  local le_ok, level_end = pcall(require, "mod.net.level_end")
  if le_ok and type(level_end) == "table" then pcall(level_end.init, lockstep_ref) end

  log.info("Initialized (is_host=%s, enabled=%s)", tostring(M.is_host), tostring(M.enabled))
end

function M.update()
  if not M.enabled or not M.lockstep then return end

  M.is_host = M.lockstep.is_host
  M.enabled = M.lockstep.lobby_ready

  -- Hook simulation if not yet done
  if not M._simulation_hooked and M.lockstep.simulation then
    M.hook_simulation(M.lockstep.simulation)
  end

  -- Hook signals if not yet done
  if not M._signals_hooked then
    pcall(M.hook_signals)
  end

  -- DIAGNOSTIC: Check reinforcement entities in store after delay
  if M._diag_reinf_check and #M._diag_reinf_check > 0 and M.lockstep.store then
    local now = os.clock()
    local store = M.lockstep.store
    local remaining = {}
    for _, check in ipairs(M._diag_reinf_check) do
      if now >= check.check_after then
        local entity = store.entities and store.entities[check.id]
        if entity then
          -- Check every possible way to identify this as a reinforcement
          local checks = {
            reinforcement_component = entity.reinforcement ~= nil,
            reinforcement_duration = entity.reinforcement and entity.reinforcement.duration or "N/A",
            reinforcement_ts = entity.reinforcement and entity.reinforcement.ts or "N/A",
            mp_is_reinforcement = entity._mp_is_reinforcement or false,
            template_name = entity.template_name or "nil",
            template_starts_re = entity.template_name and entity.template_name:sub(1, 3) == "re_" or false,
            has_soldier = entity.soldier ~= nil,
            has_melee = entity.melee ~= nil,
            has_ranged = entity.ranged ~= nil,
            has_health = entity.health ~= nil,
            has_nav_rally = entity.nav_rally ~= nil,
            has_main_script = entity.main_script ~= nil,
            has_unit = entity.unit ~= nil,
            id = entity.id,
          }
          log.info("[DIAG:REINF_CHECK] Entity id=%d tmpl=%s AFTER insertion:", check.id, check.tmpl)
          log.info("  .reinforcement=%s .reinforcement.duration=%s .reinforcement.ts=%s",
            tostring(checks.reinforcement_component),
            tostring(checks.reinforcement_duration),
            tostring(checks.reinforcement_ts))
          log.info("  ._mp_is_reinforcement=%s .template_name=%s .starts_re_=%s",
            tostring(checks.mp_is_reinforcement),
            tostring(checks.template_name),
            tostring(checks.template_starts_re))
          log.info("  .soldier=%s .melee=%s .ranged=%s .health=%s .nav_rally=%s .unit=%s .main_script=%s",
            tostring(checks.has_soldier),
            tostring(checks.has_melee),
            tostring(checks.has_ranged),
            tostring(checks.has_health),
            tostring(checks.has_nav_rally),
            tostring(checks.has_unit),
            tostring(checks.has_main_script))

          -- Also dump all keys on the entity to find anything unexpected
          local all_keys = {}
          for k, _ in pairs(entity) do
            table.insert(all_keys, tostring(k))
          end
          table.sort(all_keys)
          log.info("  ALL KEYS: {%s}", table.concat(all_keys, ", "))
        else
          log.info("[DIAG:REINF_CHECK] Entity id=%d tmpl=%s NOT FOUND in store.entities after 1s!",
            check.id, check.tmpl)
        end
      else
        table.insert(remaining, check)
      end
    end
    M._diag_reinf_check = remaining
  end

  -- CLIENT: Continuously enforce E.last_id offset so local entities never
  -- collide with host-assigned enemy IDs. Level loading and hero spawning can
  -- reset E.last_id, so we check EVERY frame and re-apply if it dropped.
  if not M.is_host and M.lockstep.store and M.lockstep.store.entities then
    local E_ref
    pcall(function() E_ref = package.loaded["entity_db"] or rawget(_G, "E") end)
    if E_ref and E_ref.last_id and E_ref.last_id < M.CLIENT_ID_OFFSET then
      local old_id = E_ref.last_id
      E_ref.last_id = E_ref.last_id + M.CLIENT_ID_OFFSET
      log.info("CLIENT E.last_id offset enforced: %d -> %d", old_id, E_ref.last_id)
    end
  end

  -- CLIENT fallback: if the do_tick hook isn't installed, release due spawns
  -- here (between ticks, store.tick == T: same insertion tick, but a frame
  -- that runs two ticks could make one spawn a tick late).
  if not M.is_host and #M._held_spawns > 0 and M.lockstep.simulation
      and not M.lockstep.simulation._mp_original_do_tick then
    pcall(M.release_due_spawns, M.lockstep.store, M.lockstep.simulation)
  end
  -- Same fallback for held host values: applied between ticks
  -- instead of right after one, so one hash can see them a tick late.
  if not M.is_host and M.lockstep.simulation
      and not M.lockstep.simulation._mp_original_do_tick then
    pcall(M.release_due_states, M.lockstep.store)
    pcall(M.release_due_values, M.lockstep.store)
    pcall(M.release_due_targets, M.lockstep.store)
  end

  -- Host: send batched spawns, corrections, and target hints
  if M.is_host then
    pcall(M.flush_spawns)
    pcall(M.flush_corrections)
    pcall(M.flush_chill_pending)
    pcall(M.scan_entity_state)
    pcall(M.scan_all_targets)
  end

  -- Run diagnostics on both host and client
  pcall(M.run_entity_census)
  pcall(M.run_frozen_detector)
end

--------------------------------------------------------------------------------
-- Diagnostics: Entity Census (runs every 3 seconds)
-- Logs a full breakdown of all entities by category, ID ranges, and E.last_id
--------------------------------------------------------------------------------

function M.run_entity_census()
  if not M.lockstep or not M.lockstep.store then return end
  local store = M.lockstep.store
  if not store.entities then return end

  local now = os.clock()
  if now - M._diag_last_census_time < M.DIAG_CENSUS_INTERVAL then return end
  M._diag_last_census_time = now

  local E_ref
  pcall(function() E_ref = package.loaded["entity_db"] or rawget(_G, "E") end)

  -- Categorize all entities
  local counts = {
    enemy = 0, hero = 0, tower = 0, soldier = 0, reinforcement = 0,
    projectile = 0, modifier = 0, fx = 0, other = 0, total = 0,
    host_spawned = 0, dead = 0
  }
  local id_ranges = {
    enemy_min = 999999, enemy_max = 0,
    local_min = 999999, local_max = 0,
  }
  local enemy_samples = {}  -- First 5 enemies for detailed state dump
  local nav_no_move = 0     -- Entities with nav_path but at origin or suspicious state

  for id, entity in pairs(store.entities) do
    counts.total = counts.total + 1
    local tmpl = entity.template_name or "?"
    local is_dead = entity.health and entity.health.dead

    if is_dead then counts.dead = counts.dead + 1 end
    if entity._host_spawned then counts.host_spawned = counts.host_spawned + 1 end

    if entity.hero then
      counts.hero = counts.hero + 1
    elseif entity.tower then
      counts.tower = counts.tower + 1
    elseif entity.soldier then
      counts.soldier = counts.soldier + 1
    elseif entity.reinforcement or entity._mp_is_reinforcement then
      counts.reinforcement = counts.reinforcement + 1
    elseif tmpl:sub(1, 4) == "mod_" then
      counts.modifier = counts.modifier + 1
    elseif tmpl:find("arrow") or tmpl:find("bomb") or tmpl:find("bolt") or tmpl:find("projectile") then
      counts.projectile = counts.projectile + 1
      if id < id_ranges.local_min then id_ranges.local_min = id end
      if id > id_ranges.local_max then id_ranges.local_max = id end
    elseif tmpl:sub(1, 3) == "fx_" or tmpl:sub(1, 3) == "ps_" or tmpl:sub(1, 6) == "decal_"
        or tmpl:sub(1, 5) == "dust_" or tmpl:sub(1, 6) == "blood_" then
      counts.fx = counts.fx + 1
    elseif entity.nav_path and entity.health and not entity.hero and not entity.tower and not entity.soldier then
      -- This is what we'd classify as a synced enemy
      counts.enemy = counts.enemy + 1
      if id < id_ranges.enemy_min then id_ranges.enemy_min = id end
      if id > id_ranges.enemy_max then id_ranges.enemy_max = id end

      -- Sample first 5 enemies for detailed dump
      if #enemy_samples < 5 and not is_dead then
        local nav = entity.nav_path
        table.insert(enemy_samples, string.format(
          "  id=%d tmpl=%s pos=(%.0f,%.0f) hp=%s/%s nav={pi=%s spi=%s ni=%s path=%s} " ..
          "host_spawned=%s dead=%s main_script=%s",
          id, tmpl,
          entity.pos and entity.pos.x or 0, entity.pos and entity.pos.y or 0,
          tostring(entity.health and entity.health.hp), tostring(entity.health and entity.health.hp_max),
          tostring(nav and nav.pi), tostring(nav and nav.spi), tostring(nav and nav.ni),
          tostring(nav and nav.path ~= nil),
          tostring(entity._host_spawned or false),
          tostring(entity.health and entity.health.dead or false),
          tostring(entity.main_script ~= nil)))
      end
    else
      counts.other = counts.other + 1
      if id < id_ranges.local_min then id_ranges.local_min = id end
      if id > id_ranges.local_max then id_ranges.local_max = id end
    end
  end

  -- Fix min ranges if nothing found
  if id_ranges.enemy_min == 999999 then id_ranges.enemy_min = 0 end
  if id_ranges.local_min == 999999 then id_ranges.local_min = 0 end

  local role = M.is_host and "HOST" or "CLIENT"
  log.info("[DIAG:CENSUS:%s] E.last_id=%d total=%d enemy=%d hero=%d tower=%d soldier=%d " ..
    "reinf=%d proj=%d mod=%d fx=%d other=%d dead=%d host_spawned=%d",
    role, E_ref and E_ref.last_id or -1,
    counts.total, counts.enemy, counts.hero, counts.tower, counts.soldier,
    counts.reinforcement, counts.projectile, counts.modifier, counts.fx,
    counts.other, counts.dead, counts.host_spawned)

  local sts = M._spawn_tick_stats
  log.info("[DIAG:CENSUS:%s] ID_RANGES enemy=[%d..%d] local=[%d..%d] " ..
    "spawns_sent=%d recv=%d blocked=%d collisions=%d " ..
    "spawn_tick on_time=%d late=%d max_late=%d held=%d holding=%d overflow=%d store_gap=%d " ..
    "late_walked=%d late_walk_nodes=%d late_walk_skipped=%d",
    role,
    id_ranges.enemy_min, id_ranges.enemy_max,
    id_ranges.local_min, id_ranges.local_max,
    M._spawns_sent, M._spawns_received, M._spawns_blocked, M._diag_id_collisions,
    sts.on_time, sts.late, sts.max_late, sts.held, #M._held_spawns, sts.overflow,
    sts.store_gap or 0, sts.walked or 0, sts.walk_nodes or 0, sts.walk_skipped or 0)

  -- Dump enemy samples
  if #enemy_samples > 0 then
    log.info("[DIAG:CENSUS:%s] Enemy samples (%d alive):", role, counts.enemy - counts.dead)
    for _, sample in ipairs(enemy_samples) do
      log.info("[DIAG:CENSUS:%s] %s", role, sample)
    end
  end

  -- Verify pending host-spawned entities actually landed in store.entities
  if next(M._diag_pending_verify) then
    local verified = 0
    local missing = 0
    local wrong = 0
    local missing_details = {}
    for id, info in pairs(M._diag_pending_verify) do
      local entity = store.entities[id]
      if entity then
        if entity.template_name == info.template then
          verified = verified + 1
        else
          wrong = wrong + 1
          table.insert(missing_details, string.format(
            "  id=%d expected=%s actual=%s (WRONG ENTITY AT ID)",
            id, info.template, entity.template_name or "?"))
        end
      else
        missing = missing + 1
        table.insert(missing_details, string.format(
          "  id=%d expected=%s (MISSING from store.entities, inserted at tick=%d)",
          id, info.template, info.tick))
      end
    end
    if missing > 0 or wrong > 0 then
      log.info("[DIAG:VERIFY:%s] verified=%d MISSING=%d WRONG=%d", role, verified, missing, wrong)
      for _, detail in ipairs(missing_details) do
        log.info("[DIAG:VERIFY:%s] %s", role, detail)
      end
    elseif verified > 0 then
      log.info("[DIAG:VERIFY:%s] All %d host-spawned entities verified OK", role, verified)
    end
    M._diag_pending_verify = {}
  end

  -- CLIENT: forward census to host so we can see both sides in one log
  if not M.is_host and M.lockstep then
    local now2 = os.clock()
    if now2 - M._last_diag_forward >= M.DIAG_FORWARD_INTERVAL then
      M._last_diag_forward = now2

      -- Build frozen list for this census
      local frozen_list = {}
      for fid, finfo in pairs(M._diag_frozen_entities) do
        if finfo.scans >= 2 then
          local fe = store.entities[fid]
          local nav_str = "nil"
          if fe and fe.nav_path then
            nav_str = string.format("pi=%s spi=%s ni=%s",
              tostring(fe.nav_path.pi), tostring(fe.nav_path.spi), tostring(fe.nav_path.ni))
          end
          local hp_str = "nil"
          if fe and fe.health then
            hp_str = string.format("%s/%s dead=%s",
              tostring(fe.health.hp), tostring(fe.health.hp_max),
              tostring(fe.health.dead or false))
          end
          table.insert(frozen_list, string.format("id=%d tmpl=%s pos=(%.0f,%.0f) hp=%s nav={%s} scans=%d script=%s",
            fid, finfo.template or "?",
            fe and fe.pos and fe.pos.x or 0, fe and fe.pos and fe.pos.y or 0,
            hp_str, nav_str, finfo.scans,
            tostring(fe and fe.main_script ~= nil)))
        end
      end

      -- Build enemy samples
      local c_enemy_samples = {}
      local sample_count = 0
      for id, entity in pairs(store.entities) do
        if entity.nav_path and entity.health and not entity.health.dead
            and not entity.hero and not entity.tower and not entity.soldier
            and not entity.reinforcement and sample_count < 5 then
          sample_count = sample_count + 1
          local nav = entity.nav_path
          local ms = entity.main_script
          local co_status = "nil"
          if ms and ms.co then
            pcall(function() co_status = coroutine.status(ms.co) end)
          elseif ms and not ms.co then
            co_status = string.format("no_co(runs=%s)", tostring(ms.runs))
          end
          table.insert(c_enemy_samples, string.format(
            "id=%d tmpl=%s pos=(%.0f,%.0f) hp=%d/%d nav={pi=%s ni=%s} host_spawned=%s co=%s",
            id, entity.template_name or "?",
            entity.pos and entity.pos.x or 0, entity.pos and entity.pos.y or 0,
            entity.health.hp or 0, entity.health.hp_max or 0,
            tostring(nav.pi), tostring(nav.ni),
            tostring(entity._host_spawned or false),
            co_status))
        end
      end

      pcall(function()
        M.lockstep.send_game_command("client_diag", {
          last_id = E_ref and E_ref.last_id or -1,
          counts = counts,
          id_ranges = id_ranges,
          spawns_recv = M._spawns_received,
          spawns_blocked = M._spawns_blocked,
          collisions = M._diag_id_collisions,
          offset_applied = M._client_id_offset_applied,
          frozen = frozen_list,
          enemy_samples = c_enemy_samples,
        }, true)
      end)
    end
  end
end

--------------------------------------------------------------------------------
-- Diagnostics: Frozen Entity Detector (runs every 2 seconds)
-- Tracks positions of nav_path entities. If unchanged in 2+ scans, flags FROZEN.
--------------------------------------------------------------------------------

M.FROZEN_WAIT_FRAMES = 5   -- coroutine frames named in a FROZEN wait trace
M.FROZEN_INFO_MAX = 8      -- FROZEN lines at info a scan; the rest at debug, counted

-- Why a frozen entity stands. stun = unit.is_stunned/stun_count,
-- blk = its blocker count:first id, rng = the ranged hold (client: the
-- host's named soldier; host: the id last sent), frz = anim freeze left (s),
-- co = its script's coroutine status.
function M.frozen_state(e, store)
  local u = type(e.unit) == "table" and e.unit or {}
  local bl = type(e.enemy) == "table" and type(e.enemy.blockers) == "table"
    and e.enemy.blockers or {}
  local h = e._mp_rng
  local rng = "-"
  if type(h) == "table" then
    rng = h.bt and ("bt:" .. tostring(h.bt)) or h.bh and ("h:" .. tostring(h.bh) .. ":"
      .. tostring(h.bs)) or h.gx and "guard" or ("tid:" .. tostring(h.tid))
  elseif e._mp_rng_tid then
    rng = "tid:" .. tostring(e._mp_rng_tid)
  end
  local frz = e._mp_anim_freeze_until and store.tick_ts
    and e._mp_anim_freeze_until - store.tick_ts or 0
  local co = type(e.main_script) == "table" and e.main_script.co
  return string.format("stun=%s/%s blk=%d:%s rng=%s frz=%.1f co=%s",
    tostring(u.is_stunned or false), tostring(u.stun_count or 0), #bl, tostring(bl[1] or "-"),
    rng, frz > 0 and frz or 0, co and coroutine.status(co) or "none")
end

-- The mods on a frozen entity, so a stun names its maker.
M.FROZEN_MODS_MAX = 6      -- names per FROZEN line; past it "+N"
function M.frozen_mods(e, store)
  local names = {}
  for _, m in pairs(store.entities) do
    if type(m) == "table" and type(m.modifier) == "table" and m.modifier.target_id == e.id then
      names[#names + 1] = tostring(m.template_name or "?")
    end
  end
  if #names == 0 then return "-" end
  table.sort(names)
  local n = #names
  if n > M.FROZEN_MODS_MAX then
    for i = n, M.FROZEN_MODS_MAX + 1, -1 do names[i] = nil end
    names[#names + 1] = "+" .. (n - M.FROZEN_MODS_MAX)
  end
  return table.concat(names, ",")
end

-- The script's suspended frames, innermost first ("script_utils.lua:2780<...").
function M.frozen_wait(e)
  local co = type(e.main_script) == "table" and e.main_script.co
  if not co or coroutine.status(co) ~= "suspended" then return "-" end
  local parts = {}
  for lv = 0, M.FROZEN_WAIT_FRAMES + 2 do
    local info = debug.getinfo(co, lv, "Sl")
    if not info then break end
    if info.currentline and info.currentline > 0 then
      parts[#parts + 1] = tostring(info.short_src):match("([^/\\]+)$") .. ":"
        .. info.currentline
      if #parts >= M.FROZEN_WAIT_FRAMES then break end
    end
  end
  return #parts > 0 and table.concat(parts, "<") or "?"
end

function M.run_frozen_detector()
  if not M.lockstep or not M.lockstep.store then return end
  local store = M.lockstep.store
  if not store.entities then return end

  local now = os.clock()
  if now - M._diag_last_frozen_scan < M.DIAG_FROZEN_INTERVAL then return end
  M._diag_last_frozen_scan = now

  local role = M.is_host and "HOST" or "CLIENT"
  local game_tick = store.tick or 0
  local new_positions = {}
  local frozen_count = 0
  local moving_count = 0
  local info_n = 0          -- FROZEN lines this scan

  for id, entity in pairs(store.entities) do
    -- Only track entities that SHOULD be moving (nav_path enemies, alive)
    if entity.nav_path and entity.health and not entity.health.dead
        and not entity.hero and not entity.tower and not entity.soldier
        and not entity.reinforcement then
      local x = entity.pos and entity.pos.x or 0
      local y = entity.pos and entity.pos.y or 0
      local tmpl = entity.template_name or "?"

      new_positions[id] = {x = x, y = y, template = tmpl, tick = game_tick}

      local prev = M._diag_last_positions[id]
      if prev then
        local dx = math.abs(x - prev.x)
        local dy = math.abs(y - prev.y)
        if dx < 1 and dy < 1 then
          -- Entity hasn't moved since last scan
          local frozen_entry = M._diag_frozen_entities[id]
          if frozen_entry then
            frozen_entry.scans = frozen_entry.scans + 1
          else
            M._diag_frozen_entities[id] = {scans = 1, template = tmpl, x = x, y = y, first_tick = prev.tick}
          end

          frozen_entry = M._diag_frozen_entities[id]
          if frozen_entry.scans >= 2 then
            frozen_count = frozen_count + 1
            -- Log detailed state for frozen entities
            if frozen_entry.scans == 2 or frozen_entry.scans % 5 == 0 then
              local nav = entity.nav_path
              local hp_str = entity.health and string.format("%d/%d", entity.health.hp or 0, entity.health.hp_max or 0) or "nil"
              -- Its stun, blockers, ranged hold and script state;
              -- the coroutine's frames at info once per entity, else debug.
              local okst, state = pcall(M.frozen_state, entity, store)
              local okw, wait = pcall(M.frozen_wait, entity)
              local okm, mods = pcall(M.frozen_mods, entity, store)
              info_n = info_n + 1
              local at_info = info_n <= M.FROZEN_INFO_MAX
              local wait_info = at_info and not M._diag_wait_logged[id]
              if wait_info then M._diag_wait_logged[id] = true end
              local out = at_info and log.info or log.debug
              out("[DIAG:FROZEN:%s] id=%d tmpl=%s pos=(%.0f,%.0f) hp=%s " ..
                "nav={pi=%s spi=%s ni=%s path=%s speed=%s} " ..
                "host_spawned=%s main_script=%s scans=%d since_tick=%d %s wait=%s mods=%s",
                role, id, tmpl, x, y, hp_str,
                tostring(nav.pi), tostring(nav.spi), tostring(nav.ni),
                tostring(nav.path ~= nil),
                tostring(nav.speed or nav.base_speed or "nil"),
                tostring(entity._host_spawned or false),
                tostring(entity.main_script ~= nil),
                frozen_entry.scans,
                frozen_entry.first_tick,
                okst and state or "state=?",
                wait_info and (okw and wait or "?") or (at_info and "(above)" or "(debug)"),
                okm and mods or "?")
              if not wait_info then
                log.debug("[DIAG:FROZEN_WAIT:%s] id=%d wait=%s", role, id,
                  okw and wait or "?")
              end
            end
          end
        else
          -- Entity is moving — clear frozen tracking
          M._diag_frozen_entities[id] = nil
          moving_count = moving_count + 1
        end
      else
        -- First time seeing this entity
        moving_count = moving_count + 1
      end
    end
  end

  if info_n > M.FROZEN_INFO_MAX then
    log.info("[DIAG:FROZEN:%s] %d more FROZEN lines this scan at debug (cap %d)", role,
      info_n - M.FROZEN_INFO_MAX, M.FROZEN_INFO_MAX)
  end

  -- Clean up tracking for entities that no longer exist
  for id, _ in pairs(M._diag_last_positions) do
    if not store.entities[id] then
      M._diag_last_positions[id] = nil
      M._diag_frozen_entities[id] = nil
    end
  end
  -- A corpse that died this scan keeps its frozen entry above but is in no
  -- table from the next scan on. Only entities tracked this scan stay frozen.
  for id in pairs(M._diag_frozen_entities) do
    if not new_positions[id] then M._diag_frozen_entities[id] = nil end
  end

  M._diag_last_positions = new_positions

  if frozen_count > 0 or moving_count > 0 then
    log.info("[DIAG:MOVEMENT:%s] moving=%d frozen=%d (tick=%d)",
      role, moving_count, frozen_count, game_tick)
  end
end

function M.reset()
  -- Unhook simulation before reset
  if M._simulation_hooked and M.lockstep and M.lockstep.simulation then
    M.unhook_simulation(M.lockstep.simulation)
  end

  -- Counts are cleared in init only (level entry), not here.
  pcall(M.oil_ids_total, "reset")
  log_enemy_buff_total("reset")
  log_tunnel_total("reset")
  log_merc_total("reset")
  log_raise_total("reset")
  log_pickpocket_total("reset")
  log_snap_total("reset")
  snap_reset()

  M._pending_spawns = {}
  M._pending_corrections = {}
  M.clear_held_spawns("reset")
  -- _prelevel_spawns stay. A travel start runs this ~2.5 s after
  -- start_battle, when the host's tick-1 hero may already be kept; the
  -- client's start_battle (command_exec) and the session end clear them.
  M._spawn_tick_stats = {on_time = 0, late = 0, max_late = 0, held = 0, overflow = 0,
  walked = 0, walk_nodes = 0, walk_skipped = 0}
  M.clear_held_values("reset")
  M._value_stats = new_value_stats()
  M._target_stats = new_value_stats()
  M._value_stats_next = 0
  M._host_gold_sent = nil
  M._host_lives_sent = nil
  M._host_tick_gold = nil
  M._host_tick_gold_at = nil
  M._chill = {}
  M._chill_pending = {}
  M._signals_hooked = false
  M._simulation_hooked = false
  M._original_queue_insert = nil
  M._last_hp = {}
  M._last_hp_scan = 0
  M._spawns_sent = 0
  M._spawns_received = 0
  M._spawns_blocked = 0
  M._corrections_sent = 0
  M._corrections_applied = 0
  M._bad_corrections = 0
  M._other_level_values = 0
  M._bad_spawns = 0
  M._bad_inserts = 0
  M._unhooked_drops = 0
  M._info_fallbacks = 0

  -- Reset ID offset flag (will be re-applied on next level)
  M._client_id_offset_applied = false
  M._last_target_sync_send = 0
  M._last_diag_forward = 0

  -- Reset diagnostics
  M._diag_entity_creations = 0
  M._diag_local_creations = 0
  M._diag_synced_creations_host = 0
  M._diag_id_collisions = 0
  M._diag_last_positions = {}
  M._diag_frozen_entities = {}
  M._diag_wait_logged = {}
  M._diag_last_census_time = 0
  M._diag_last_frozen_scan = 0
  M._diag_pending_verify = {}
  log.info("Reset")
end

return M
