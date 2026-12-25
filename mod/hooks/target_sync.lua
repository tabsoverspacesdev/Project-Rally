-- hooks/target_sync.lua — Host-authoritative targeting system
--
-- Follows the Terraria model: "Server owns all NPCs. Any non-deterministic
-- decision must be synced to clients."
--
-- Architecture:
--   HOST:  Targeting functions (U.find_foremost_enemy, etc.) run normally.
--          Hooks capture each entity's chosen target in entity._mp_last_target.
--          scan_all_targets() in host_authority reads these and sends to clients.
--
--   CLIENT: Targeting functions are hooked to return the host's cached target
--           instead of computing locally. NO local fallback — if no cache entry,
--           returns nil (entity does nothing until next sync).
--
-- Script entity tracking:
--   The main_script system's on_update is wrapped to set a global
--   _mp_current_script_entity around each coroutine.resume. This tells the
--   targeting hooks which entity is calling the function.
--
-- Usage:
--   local target_sync = require("mod.hooks.target_sync")
--   target_sync.init(lockstep_ref)
--   target_sync.update()  -- call each frame
--   target_sync.reset()   -- call on level transition

local M = {}

local log = require("mod.logger").get("TARGET_SYNC")
local util = require("mod.util")

--------------------------------------------------------------------------------
-- Configuration
--------------------------------------------------------------------------------

M.TARGET_SYNC_INTERVAL = 0.05  -- 50ms sync interval (20 times/sec)
-- A held target_sync body is a rebuilt copy (security S127-1): at most this many
-- entries in all, and string fields at most HELD_STRING_MAX long. Honest bodies
-- carry under 20 entries (level 8, session 13) and short template names and
-- holder ids; even every plot a full barrack plus each soldier's enemy is
-- well under 256.
M.MAX_HELD_BODY_ENTRIES = 256
M.HELD_STRING_MAX = 64

--------------------------------------------------------------------------------
-- State
--------------------------------------------------------------------------------

M._lockstep = nil
M._is_host = false
M._mp_active = false

-- Hook tracking
M._hooks_installed = false
M._system_hooked = false
M._original_system_update = nil  -- original main_script:on_update
M._script_ts = nil               -- store.tick_ts of this main_script pass (TASK-140)

-- Client-side target cache: {[local_entity_id] = target_entity_id}
M._target_cache = {}

-- Host-side persistent target map: survives across coroutine yields
-- Unlike _mp_last_target (set per-call, cleared on nil), this persists
-- until the target dies or the entity is destroyed.
M._persistent_targets = {}

-- TASK-481 r2: an OWN_EFFECT tower's power ask (M.own_power_tower) result,
-- kept apart from the main attack's target. Host: {[tower id] = target id},
-- sent as the tower entry's `pw`. Client (r3): {[local tower id] = target id}
-- of a host cast not yet cast by the copy (M.note_power_cast, M.take_power_pick).
M._power_targets = {}
M._power_cache = {}
-- TASK-481 r3: the copy casts at most once per this share of its cooldown
-- (honest host casts are a whole cooldown apart), and its cooldown is opened
-- this far past due.
M.POWER_CAST_MIN_SHARE = 0.5
M.POWER_OPEN_S = 1.0

-- Stats
M._cache_hits = 0
M._cache_misses = 0
M._syncs_received = 0
M._last_sync_time = 0

-- Bullets that re-target themselves (TASK-090). Hacksaw's sawblade is one
-- entity for the whole throw: after each hit its script picks the next enemy
-- with U.find_random_enemy, up to bounces_max times (kr1/game_scripts.lua:
-- 7141-7153; bounces_max 2/4/6 per skill level, game_templates.lua:4569-4573,
-- set by level_up :2549-2561), so insert sends only the throw. The host sends
-- each bounce as one more proj; the client's copy flies it and is removed at
-- its hit, with no bounce of its own (combat_events sets its bounces_max 0).
-- KRO Denas's shield (TASK-275) is the same: shield_elves_denas.update picks
-- each rebound with U.find_random_enemy, up to max_rebounds (kr3
-- game_scripts :2967-2985); its copy's max_rebounds is 0 (combat_events
-- PROJ_COPY_FIELDS). The value is the field holding the bullet's bounce cap.
M.BOUNCE_BULLETS = { hacksaw_sawblade = "bounces_max", shield_elves_denas = "max_rebounds" }
-- TASK-687: hacksaw_sawblade.update's blood line reads target.unit with no
-- nil check (kr1 game_scripts.lua:7127; the 2026 exe's :6726). Its `target`
-- is store.entities[b.target_id] from the last flight step (:7097), so it is
-- nil once that enemy is removed mid-flight, or when no step runs (start
-- within one step of `to`, :7096). The throw ends the script before
-- queue_remove (:7156; runs = 1), so the blade stays drawn. Before each
-- resume the wrapper drops hit_blood_fx for exactly those cases, on both
-- sides. KRO's shield_elves_denas checks `target and` before its blood line
-- (kr3 :2932-2936), so it is not listed.
M.BLOOD_GUARD = { hacksaw_sawblade = true }
-- Count line at info for the first SAW_LOG_FIRST bounces of a level (the
-- tester pairs throws), then at the counts in SAW_LOG_AT. Cleared in init only.
M.SAW_LOG_FIRST = 16
M.SAW_LOG_AT = { [100] = true, [1000] = true, [10000] = true }
-- Enemies whose stand re-aims with U.find_soldiers_in_range (TASK-465): the
-- KRF sniper (kr2 game_scripts :1460-1514; hold_advance, game_templates
-- :11304). Its pick rides its ranged hold (combat_events rng).
M.RNG_AIM_LOOPS = { enemy_sniper = true }
M._saw_sent = 0
M._saw_failed = 0
M._rng_failed = 0   -- ranged hold calls that threw (TASK-116); cleared in init only
M._hold_failed = 0  -- target_sync hold calls that threw (TASK-127); cleared in init only

--------------------------------------------------------------------------------
-- Script Entity Tracking
--
-- Wraps sys.main_script:on_update to set _mp_current_script_entity around
-- each coroutine.resume call. This tracks which entity is executing its
-- script, so targeting hooks know who called them.
--------------------------------------------------------------------------------

-- CLIENT: one step of a hero's host dash (Ignus's surge, TASK-083) for an
-- entity whose script is paused (held) or just let go; combat_events does
-- the work. Any failure ends the dash, never the game tick.
local function dash_tick(e, store, held)
  local ok, ce = pcall(require, "mod.hooks.combat_events")
  if not ok or type(ce) ~= "table" or type(ce.dash_tick) ~= "function" then
    e._mp_dash = nil
    return
  end
  local stepped, err = pcall(ce.dash_tick, e, store, held)
  if not stepped then
    e._mp_dash = nil
    log.error("hero dash step failed, dash ended: %s", tostring(err))
  end
end

-- CLIENT: a sorcerer or ranger script runs while combat_events holds its
-- attacks (TASK-140); counted there for its level line.
local function note_held_resume()
  local ok, ce = pcall(require, "mod.hooks.combat_events")
  if ok and type(ce) == "table" and type(ce.note_held_resume) == "function" then
    pcall(ce.note_held_resume)
  end
end

-- CLIENT: combat_events' copy-kill bracket (TASK-239); a failure only skips
-- it, and the death gate still holds the copy.
local function copy_kill_call(name, store)
  local ok, ce = pcall(require, "mod.hooks.combat_events")
  if ok and type(ce) == "table" and type(ce[name]) == "function" then
    pcall(ce[name], store)
  end
end

-- combat_events' per-entity hooks (TASK-251): hero revives (gap 2) before
-- a hero's resume (true: skip it this pass) and after a dead hero's (host);
-- enemy blinks (gap 4) before and after the resume of an enemy with a dodge
-- or blink; host-picked attacks (gap 5) before and after the resume of an
-- entity combat_events lists in PICK_HOOKS. A failure skips nothing.
local function hero_revive_call(name, e, store)
  local ok, ce = pcall(require, "mod.hooks.combat_events")
  if not ok or type(ce) ~= "table" or type(ce[name]) ~= "function" then return false end
  local fine, skip = pcall(ce[name], e, store)
  return fine and skip == true
end

local function pick_listed(e)
  local ce = package.loaded["mod.hooks.combat_events"]
  return type(ce) == "table" and type(ce.PICK_HOOKS) == "table"
    and ce.PICK_HOOKS[e.template_name] == true
end

-- TASK-687 (M.BLOOD_GUARD): keep the template's hit_blood_fx once; the first
-- resume has no flight step when the blade starts within one step of `to`;
-- later resumes read the target the last step stored. A copy whose blood
-- combat_events dropped at insert (:10583-10590) keeps none.
local function blood_guard(e, store)
  local b = e.bullet
  if type(b) ~= "table" or type(store.entities) ~= "table" then return end
  local first = e._mp_blood == nil
  if first then e._mp_blood = b.hit_blood_fx or false end
  local keep = e._mp_blood and store.entities[b.target_id] ~= nil
  if keep and first and type(b.to) == "table" and type(e.pos) == "table" then
    local step = (tonumber(b.min_speed) or 0) * (tonumber(store.tick_length) or 0)
    local dx, dy = b.to.x - e.pos.x, b.to.y - e.pos.y
    keep = math.sqrt(dx * dx + dy * dy) > step
  end
  b.hit_blood_fx = keep and e._mp_blood or nil
end

-- W16B BUG-2: a pending rally ends a barracks soldier's (or KRF Mecha's)
-- anim freeze, so its own script stops the swing (script_utils :1847/:1980)
-- and marches at the rally tick, as on the host. Heroes (TASK-577/073) and
-- host-spawned units (TASK-067) keep the freeze.
function M.rally_unfreeze(e)
  local r = e.nav_rally
  if type(r) ~= "table" or not r.new or e.hero or e._host_spawned then return false end
  local s, o = e.soldier, e.owner
  return (type(s) == "table" and s.tower_id ~= nil)
    or (type(o) == "table" and o.barrack ~= nil)
end

function M.hook_script_system(simulation)
  if M._system_hooked then return end
  if not simulation or not simulation.systems_on_update then return end

  -- Find the main_script system by name
  local main_script_sys = nil
  for _, sys in ipairs(simulation.systems_on_update) do
    if sys.name == "main_script" then
      main_script_sys = sys
      break
    end
  end

  if not main_script_sys then
    log.error("Could not find main_script system in simulation.systems_on_update")
    return
  end

  -- Store original on_update
  M._original_system_update = main_script_sys.on_update

  -- Get entity_db for filter_iter
  local E_ref
  pcall(function()
    E_ref = package.loaded["entity_db"] or rawget(_G, "E")
  end)

  if not E_ref or not E_ref.filter_iter then
    log.error("Could not get entity_db for filter_iter")
    return
  end

  -- Replace on_update with entity-tracking version
  -- Reproduces exact logic from decompiled systems.lua lines 913-938
  main_script_sys.on_update = function(self, dt, ts, store)
    -- HOST: Snapshot HP BEFORE coroutines run, so we catch healing done by
    -- shaman/modifier scripts (main_script runs before health system).
    -- combat_events.lua compares against this snapshot after health system.
    if M._is_host and M._mp_active and store and store.entities then
      pcall(function()
        local ce = require("mod.hooks.combat_events")
        ce.snapshot_hp(store)
      end)
    end
    M._script_ts = store and store.tick_ts   -- attack holds (TASK-140)
    -- CLIENT: client scripts never kill host copies (TASK-239). The bracket
    -- opens at the level system; here only if that wrapper is missing.
    local kill_guard = not M._is_host and M._mp_active and store and store.entities
    if kill_guard then copy_kill_call("copy_kill_open", store) end
    -- CLIENT: snapshot playback (TASK-248) drives some host copies by tick.
    local snap_drive = nil
    if not M._is_host and M._mp_active then
      local ha = package.loaded["mod.net.host_authority"]
      snap_drive = type(ha) == "table" and ha.snapshot_drive or nil
    end
    -- CLIENT: hero copies' selfdestruct verdicts (TASK-422).
    local sd_ha = nil
    if not M._is_host and M._mp_active then
      local ha = package.loaded["mod.net.host_authority"]
      sd_ha = type(ha) == "table" and type(ha.selfdestruct_before) == "function"
        and type(ha.selfdestruct_after) == "function" and ha or nil
    end

    for _, e in E_ref:filter_iter(store.entities, "main_script") do
      local s = e.main_script

      if not s.update then
        -- block empty
      else
        if not s.co and s.runs ~= 0 then
          s.runs = s.runs - 1
          s.co = coroutine.create(s.update)
        end

        if s.co then
          -- CLIENT: the host's tick-T state came from its snapshot; the copy's
          -- own script waits (it resumes once the copy dies or frames stop).
          if snap_drive and e.enemy and snap_drive(e, store) then
            goto continue_main_script
          end
          -- CLIENT: Skip coroutine resume if entity has a forced combat animation
          -- playing (from combat_events anim). This prevents the coroutine from
          -- immediately overriding the attack animation with "idle".
          if e._mp_anim_freeze_until and store.tick_ts and store.tick_ts < e._mp_anim_freeze_until
              and not M.rally_unfreeze(e) then
            if e._mp_dash then dash_tick(e, store, true) end
            goto continue_main_script
          end
          e._mp_anim_freeze_until = nil  -- Clear expired freeze
          if e._mp_dash then dash_tick(e, store, false) end
          if e._mp_attack_hold_until and store.tick_ts
              and store.tick_ts < e._mp_attack_hold_until then
            note_held_resume()
          end

          -- W25A-04: a hero copy's teleport held off for the host's form.
          if e._mp_form_tp then hero_revive_call("form_tp_before", e, store) end
          local was_dead = e.hero and type(e.health) == "table" and e.health.dead
          if e.hero and hero_revive_call("hero_revive_before", e, store) then
            goto continue_main_script
          end
          -- A dead copy's selfdestruct waits for the host's verdict (TASK-422).
          local sdc = sd_ha and e.hero and type(e.selfdestruct) == "table" and sd_ha or nil
          if sdc then
            local ok, skip = pcall(sdc.selfdestruct_before, e)
            if ok and skip == true then goto continue_main_script end
          end
          local blinks = e.enemy and (e.dodge or e.blink) and true
          if blinks then hero_revive_call("blink_before", e, store) end
          local picks = pick_listed(e)
          if picks then hero_revive_call("pick_before", e, store) end
          if M.BLOOD_GUARD[e.template_name] then blood_guard(e, store) end
          -- TASK-656: the [SWING_LAG] fight ticks (both sides), and a listed
          -- soldier copy's own parry roll muted (client; once per entity).
          local lag = e.enemy and M._mp_active
          if lag then hero_revive_call("swing_lag_before", e, store) end
          if e.dodge and not e._mp_parry_seen and M._mp_active then
            hero_revive_call("parry_mute", e, store)
          end

          -- Track which entity is running its script
          rawset(_G, "_mp_current_script_entity", e)

          local success, err = coroutine.resume(s.co, e, store, s)

          rawset(_G, "_mp_current_script_entity", nil)
          if e._mp_own_chase then M.note_owned_chase(e) end   -- TASK-631
          if was_dead then hero_revive_call("hero_revive_after", e, store) end
          if sdc then pcall(sdc.selfdestruct_after, e) end
          if blinks then hero_revive_call("blink_after", e, store) end
          if picks then hero_revive_call("pick_after", e, store) end
          if lag then hero_revive_call("swing_lag_after", e, store) end

          if coroutine.status(s.co) == "dead" or err ~= nil then
            if err ~= nil then
              -- Use pcall to safely log — avoid crashing the game
              pcall(function()
                -- the entity too (TASK-304): a client copy's template field
                log.error("Error running coro: %s (%s id=%s)", tostring(err),
                  tostring(e and e.template_name), tostring(e and e.id))
              end)
            end
            s.co = nil
          end
        end
      end
      ::continue_main_script::
    end
    if kill_guard then copy_kill_call("copy_kill_close", store) end
  end

  M._system_hooked = true
  log.info("main_script system hooked for entity tracking")
end

-- Restore original system on_update
function M.unhook_script_system(simulation)
  if not M._system_hooked or not simulation then return end
  if not simulation.systems_on_update then return end

  for _, sys in ipairs(simulation.systems_on_update) do
    if sys.name == "main_script" and M._original_system_update then
      sys.on_update = M._original_system_update
      break
    end
  end

  M._original_system_update = nil
  M._system_hooked = false
  rawset(_G, "_mp_current_script_entity", nil)
  log.info("main_script system hook removed")
end

--------------------------------------------------------------------------------
-- Targeting Function Hooks
--
-- On HOST: wrap U.find_* to capture results in entity._mp_last_target
-- On CLIENT: wrap U.find_* to return cached host target, NO local fallback
--------------------------------------------------------------------------------

-- Get the U (utils) module reference
local function get_U()
  local U = nil
  pcall(function()
    U = require("utils")
  end)
  if not U then
    pcall(function()
      U = require("all.utils")
    end)
  end
  if not U then
    pcall(function()
      U = package.loaded["utils"] or package.loaded["all.utils"]
    end)
  end
  return U
end

-- TASK-443m: visual_mirror's pick copies (KRF alien drone, voodoo skulls).
-- Host: each enemy such an entity's own finder returns is sent (host_pick).
-- Client: the copy's finder takes the host's pick, never the target cache
-- (pick_take; it may yield inside the copy's coroutine, which LuaJIT allows
-- across pcall). Errors are counted, logged once a level.
M._pick_failed = 0
local function vm_pick(name, ...)
  local vm = package.loaded["mod.net.visual_mirror"]
  local fn = type(vm) == "table" and vm[name] or nil
  if type(fn) ~= "function" then return nil end
  local ok, r = pcall(fn, ...)
  if ok then return r end
  M._pick_failed = M._pick_failed + 1
  if M._pick_failed == 1 then   -- once per level, not per call
    log.error("[VISUAL_MIRROR] %s failed: %s", name, tostring(r))
  end
  return nil
end

-- HOST: one proj for a bounce of a BOUNCE_BULLETS bullet (TASK-090), from the
-- blade where it hit to the hit point of the enemy the game's finder just
-- picked (the script aims there, game_scripts.lua:7150-7151). At most the
-- blade's bounces_max per throw. Sends only; the finder result is unchanged.
local function send_bounce(blade, target)
  local cap = M.BOUNCE_BULLETS[blade.template_name]
  if not cap then return end
  local b, pos = blade.bullet, blade.pos
  if type(b) ~= "table" or type(pos) ~= "table" then return end
  local max, sent = blade[cap], blade._mp_bounces_sent or 0
  if type(max) ~= "number" or sent >= max then return end
  local off = type(target.unit) == "table" and target.unit.hit_offset or nil
  if type(target.pos) ~= "table" or type(off) ~= "table" then return end
  local ce = require("mod.hooks.combat_events")
  if not ce._is_host or not ce._mp_active then return end
  sent = sent + 1
  blade._mp_bounces_sent = sent
  local to = {x = target.pos.x + off.x, y = target.pos.y + off.y}
  ce.capture_projectile({template_name = blade.template_name, pos = pos, bullet = {
    from = pos, to = to, target_id = target.id, source_id = b.source_id,
    flight_time = b.flight_time, g = b.g, level = b.level,
    damage_factor = b.damage_factor, damage_min = b.damage_min, damage_max = b.damage_max,
  }})
  M._saw_sent = M._saw_sent + 1
  local st = M._lockstep and M._lockstep.store
  local tick = st and st.tick
  log.debug("[SAW] bounce %d/%d blade=%s -> tid=%s from=(%d,%d) to=(%d,%d) tick=%s",
    sent, max, tostring(blade.id), tostring(target.id), math.floor(pos.x),
    math.floor(pos.y), math.floor(to.x), math.floor(to.y), tostring(tick))
  if M._saw_sent <= M.SAW_LOG_FIRST or M.SAW_LOG_AT[M._saw_sent] then
    log.info("[SAW] bounces sent %d (blade=%s bounce %d/%d tick=%s)",
      M._saw_sent, tostring(blade.id), sent, max, tostring(tick))
  end
end

-- HOST tower-buff picks (TASK-298b, docs/design/cross-game-towers.md Ruling 3
-- Q2). Denas (kr1/game_scripts.lua:2023-2025) and KRO's Phoenix (hero_phoenix
-- flaming_path) pick towers with U.find_towers_in_range and a closure filter
-- whose one barrack exception is their home shoot-and-summon tower by name
-- (tower_sorcerer, tower_druid). Keyed on the attack's mod template.
-- D1 role rule: a tower with barrack AND attacks is judged by that filter as
-- if it had no barrack, so every game's shoot-and-summon tower counts; every
-- other test in the filter (can_be_mod, the Phoenix's enemy count) stays.
M.ROLE_RULE_MODS = {mod_denas_tower = true, mod_phoenix_flaming_path = true}
-- D4: mod_denas_tower.insert reads attacks.range and multiplies
-- attacks.list[1].cooldown with no nil test (kr1/game_scripts.lua:8553,
-- :8557); KRO tower_pixie has list[1].cooldown nil and would throw on the
-- host. Denas skips a tower without a number list[1].cooldown.
M.COOLDOWN_GUARD_MODS = {mod_denas_tower = true}
M._tower_rule = {role = 0, d4 = 0}   -- picks per level (M.init)

-- A tower the D4 guard keeps: attacks.list[1].cooldown is a number.
local function has_number_cooldown(t)
  local a = t.attacks
  local first = type(a) == "table" and type(a.list) == "table" and a.list[1]
  return type(first) == "table" and type(first.cooldown) == "number"
end

-- One count per pick or skip; the first of each kind per level at info.
local function note_tower_rule(kind, mod, t)
  local n = M._tower_rule[kind] + 1
  M._tower_rule[kind] = n
  local write = n == 1 and log.info or log.debug
  write("[TOWER_BUFF] %s mod=%s tower=%s holder=%s (n=%d this level)", kind, tostring(mod),
    tostring(t.template_name), tostring(type(t.tower) == "table" and t.tower.holder_id), n)
end

-- The filter the host's finder uses for a ROLE_RULE / COOLDOWN_GUARD mod.
function M.tower_buff_filter(mod, filter_func)
  local role = M.ROLE_RULE_MODS[mod] and type(filter_func) == "function"
  local guard = M.COOLDOWN_GUARD_MODS[mod]
  return function(t, ...)
    local by_role = false
    if filter_func and not filter_func(t, ...) then
      if not (role and t.barrack and type(t.attacks) == "table"
          and filter_func(setmetatable({barrack = false}, {__index = t}), ...)) then
        return false
      end
      by_role = true
    end
    -- Only a tower the buff would pick is tested, so the count names real skips.
    if guard and not has_number_cooldown(t) then
      note_tower_rule("d4", mod, t)
      return false
    end
    if by_role then note_tower_rule("role", mod, t) end
    return true
  end
end

-- The host's U.find_towers_in_range: the game's own, with the filter above
-- for the mods it covers; any other call is unchanged.
function M.host_find_towers_in_range(orig)
  return function(entities, origin, attack, filter_func, ...)
    local mod = type(attack) == "table" and attack.mod or nil
    if mod ~= nil and (M.ROLE_RULE_MODS[mod] or M.COOLDOWN_GUARD_MODS[mod]) then
      filter_func = M.tower_buff_filter(mod, filter_func)
    end
    return orig(entities, origin, attack, filter_func, ...)
  end
end

-- KRO arcane crystal (TASK-335): its click loop picks the effect with
-- U.random_table_idx(chances_list) (kr3/game_scripts.lua crystal_arcane.update
-- :14792-14797; 1 lightning, 2 freeze, 3 buff), one roll per side. The host
-- rolls once when it admits the tap and the tap carries that index (lockstep
-- tap_admit); on both sides this U.random_table_idx, called from a crystal's
-- own script (target_sync's main_script wrapper names it), returns the index
-- of the tap that clicked it (lockstep.crystal_take) and never rolls. Any
-- other call, or a click no routed tap made, is the game's own roll.
M.CRYSTAL_TEMPLATE = "crystal_arcane"
M._crystal_failed = 0   -- crystal_take calls that threw; cleared in init only

function M.crystal_roll(orig)
  return function(list, ...)
    local caller = rawget(_G, "_mp_current_script_entity")
    if type(caller) == "table" and caller.template_name == M.CRYSTAL_TEMPLATE
        and type(list) == "table" then
      local ls = M._lockstep
      local take = type(ls) == "table" and ls.crystal_take
      if type(take) == "function" then
        local ok, r = pcall(take, caller, #list)
        if ok and r ~= nil then return r end
        if not ok then
          M._crystal_failed = M._crystal_failed + 1
          if M._crystal_failed <= 3 then   -- not per click: error lines reach the peer
            log.error("[CRYSTAL] host index lookup failed, game roll: %s", tostring(r))
          end
        end
      end
    end
    return orig(list, ...)
  end
end

-- Both sides: wrap U.random_table_idx once (TASK-335); restored with the rest.
local function install_crystal_roll(U)
  if type(U.random_table_idx) ~= "function" then return end
  U._mp_orig_random_table_idx = U.random_table_idx
  U.random_table_idx = M.crystal_roll(U._mp_orig_random_table_idx)
end

-- Install hooks on HOST — capture targeting results
local function install_host_hooks()
  local U = get_U()
  if not U then
    log.error("Cannot find U (utils) module for host hooks")
    return false
  end

  -- Only hook once — store originals on U table itself (survives module reload)
  if U._mp_orig_find_foremost_enemy then
    log.info("Host hooks already installed (originals found on U table)")
    return true
  end

  -- Save originals — single-target functions
  U._mp_orig_find_foremost_enemy = U.find_foremost_enemy
  U._mp_orig_find_nearest_enemy = U.find_nearest_enemy
  U._mp_orig_find_random_enemy = U.find_random_enemy
  U._mp_orig_find_first_target = U.find_first_target
  U._mp_orig_find_nearest_soldier = U.find_nearest_soldier
  U._mp_orig_find_random_target = U.find_random_target

  -- Save originals — multi-target / AoE functions
  U._mp_orig_find_enemies_in_range = U.find_enemies_in_range
  U._mp_orig_find_soldiers_in_range = U.find_soldiers_in_range
  U._mp_orig_find_towers_in_range = U.find_towers_in_range
  U._mp_orig_find_enemies_in_paths = U.find_enemies_in_paths
  U._mp_orig_find_targets_in_range = U.find_targets_in_range
  U._mp_orig_find_paths_with_enemies = U.find_paths_with_enemies

  -- Hook find_foremost_enemy: capture result in caller._mp_last_target + persistent map
  -- IMPORTANT: Only UPDATE persistent_targets when target found (non-nil).
  -- Don't clear to nil — let stale cleanup handle dead/removed targets.
  -- This keeps targets in cache during cooldown periods between attacks.
  U.find_foremost_enemy = function(entities, origin, ...)
    local result, all_enemies, pred_pos = U._mp_orig_find_foremost_enemy(entities, origin, ...)
    local caller = rawget(_G, "_mp_current_script_entity")
    if caller then
      caller._mp_last_target = result and result.id or nil
      if result then
        M._persistent_targets[caller.id] = result.id
        M.mark_owned_chase(caller)   -- TASK-631
        local flags, bans = select(4, ...)
        if M.own_power_tower(caller, flags, bans) then
          M._power_targets[caller.id] = result.id   -- TASK-481 r2
          local st = M._lockstep and M._lockstep.store
          M._guard.pw_k[caller.id] = st and st.tick or nil   -- TASK-481 r3: its cast tick
          M._guard.pw_casts = M._guard.pw_casts + 1
        end
      end
    end
    return result, all_enemies, pred_pos
  end

  -- Hook find_nearest_enemy: capture result
  U.find_nearest_enemy = function(entities, origin, ...)
    local result, all_enemies = U._mp_orig_find_nearest_enemy(entities, origin, ...)
    local caller = rawget(_G, "_mp_current_script_entity")
    if caller then
      caller._mp_last_target = result and result.id or nil
      if result then
        M._persistent_targets[caller.id] = result.id
        M.note_owned_pick(caller, result)   -- TASK-413c
        if caller._mp_vm_pick then
          vm_pick("host_pick", caller, result, M._lockstep and M._lockstep.store)
        end
      end
    end
    return result, all_enemies
  end

  -- Hook find_random_enemy: capture result (host resolves randomness)
  U.find_random_enemy = function(entities, origin, ...)
    local result = U._mp_orig_find_random_enemy(entities, origin, ...)
    local caller = rawget(_G, "_mp_current_script_entity")
    if caller then
      caller._mp_last_target = result and result.id or nil
      if result then
        M._persistent_targets[caller.id] = result.id
        if caller._mp_vm_pick then
          vm_pick("host_pick", caller, result, M._lockstep and M._lockstep.store)
        end
        if caller.bullet then
          local ok, err = pcall(send_bounce, caller, result)
          if not ok then
            M._saw_failed = M._saw_failed + 1
            if M._saw_failed == 1 then   -- once per level, not per bounce
              log.error("[SAW] bounce send failed: %s", tostring(err))
            end
          end
        end
      end
    end
    return result
  end

  -- Hook find_first_target: capture result (pairs() order is non-deterministic)
  U.find_first_target = function(entities, origin, ...)
    local result = U._mp_orig_find_first_target(entities, origin, ...)
    local caller = rawget(_G, "_mp_current_script_entity")
    if caller then
      caller._mp_last_target = result and result.id or nil
      if result then
        M._persistent_targets[caller.id] = result.id
      end
    end
    return result
  end

  -- Hook find_nearest_soldier (TASK-116): the game's only caller is a ranged
  -- enemy deciding whether to stop and shoot (all/script_utils.lua:2762).
  -- Its result goes to the client as a ranged hold (combat_events rng).
  local function capture_rng(caller, result)
    local st = M._lockstep and M._lockstep.store
    local ok, err = pcall(function()
      require("mod.hooks.combat_events").capture_ranged_hold(caller, result, st)
    end)
    if not ok then
      M._rng_failed = M._rng_failed + 1
      if M._rng_failed == 1 then   -- once per level, not per call
        log.error("[RANGED_HOLD] host capture failed: %s", tostring(err))
      end
    end
  end
  -- The game's find_nearest_soldier calls U.find_soldiers_in_range
  -- (all/utils.lua:603): no aim-loop pick then (TASK-465, below). The flag
  -- is put back on a throw too (a filter_func), then the error goes on as is.
  local in_nearest = false
  U.find_nearest_soldier = function(entities, origin, ...)
    in_nearest = true
    local done, result = pcall(U._mp_orig_find_nearest_soldier, entities, origin, ...)
    in_nearest = false
    if not done then error(result, 0) end
    local caller = rawget(_G, "_mp_current_script_entity")
    if caller and caller.enemy then capture_rng(caller, result) end
    return result
  end

  -- TASK-465: an RNG_AIM_LOOPS enemy re-aims inside its stand with this
  -- finder (KRF sniper, kr2 game_scripts :1460-1475) and shoots targets[1]
  -- of its own sort, unmarked soldiers first (:1467-1469; table.sort of the
  -- same list gives the same first). That soldier goes as its ranged hold,
  -- so the copy stands while the host's re-aims; none (it ends its stand and
  -- walks) clears it.
  U.find_soldiers_in_range = function(entities, origin, ...)
    local result = U._mp_orig_find_soldiers_in_range(entities, origin, ...)
    local caller = rawget(_G, "_mp_current_script_entity")
    if not in_nearest and type(caller) == "table" and caller.enemy
        and M.RNG_AIM_LOOPS[caller.template_name] then
      local pick = nil
      if type(result) == "table" and #result > 0 then
        local c = {}
        for i = 1, #result do c[i] = result[i] end
        table.sort(c, function(e1, e2) return not e1._sniper_id and e2._sniper_id end)
        pick = c[1]
      end
      capture_rng(caller, pick)
    end
    return result
  end

  -- Tower buffs' picks (TASK-298b): the D1 role rule and the D4 guard.
  U.find_towers_in_range = M.host_find_towers_in_range(U._mp_orig_find_towers_in_range)
  install_crystal_roll(U)

  -- Host AoE/multi-target functions: run normally, no capture needed.
  -- These don't need persistent target tracking — the host runs abilities,
  -- creates damage/modifiers, and combat events send results to client.
  -- We save originals above so remove_targeting_hooks can restore them.

  log.info("Host targeting hooks installed (capturing results, %d functions saved)",
    12)  -- 6 single-target + 6 multi-target
  return true
end

-- Install hooks on CLIENT — return cached host targets, NO local fallback
-- CLIENT (TASK-441 r4): may a tower copy's own script shoot at the host's
-- cached target? Not where the game's finder (U.find_foremost_enemy,
-- all/utils.lua:760, :782) would skip it: dead or going, a vis flag or ban
-- the attack excludes, the attack's own filter (arcane teleport: path node
-- and teleport count, kr1/game_scripts.lua:424-430), or out of the range
-- ellipse (the cache's range test is a circle). The host's tower skips it
-- too, so such a shot is only a doubled anim (its bullets are blocked):
-- the mage's shot at the corpse after the host's last, and the power
-- attacks the host never fired. Not combat_events' OWN_EFFECT_TOWER_TYPES
-- (their own shots make effects the host never sends).
-- TASK-481: an OWN_EFFECT tower's power ask is not exempt. True when the
-- ask's flags and bans are one of the caller's other attacks' and not its
-- main attack's (list[1]). KRF necromancer pestilence, list[2] (kr2
-- game_templates :1373-1378: vis_flags F_RANGED|F_POISON, vis_bans
-- F_FLYING|F_CLIFF|F_BOSS; its finder kr2 game_scripts :3046-3047): the
-- host's finder skips a flyer, boss, cliff, poison-proof or dead enemy, the
-- copy got the bolt's cached target unchecked and cast clouds the host never
-- did (KR1 L13 `ins:pestilence` host 22 / client 38, every run). The bolt's
-- ask (list[1]: F_RANGED, 0) keeps the exemption.
function M.own_power_ask(caller, flags, bans)
  local list = type(caller) == "table" and type(caller.attacks) == "table"
    and caller.attacks.list
  if type(list) ~= "table" then return false end
  local main = list[1]
  if type(main) == "table" and main.vis_flags == flags and main.vis_bans == bans then
    return false
  end
  for _, aa in pairs(list) do
    if type(aa) == "table" and aa.vis_flags == flags and aa.vis_bans == bans then
      return true
    end
  end
  return false
end

-- TASK-481 r2: true for an OWN_EFFECT tower's power ask (own_power_ask).
-- Its copy asks with the host's pick for that ask (`pw`), not the main
-- attack's cached target: the host's pestilence finder takes any eligible
-- enemy in range, while the bolt's target is often a flyer, boss or
-- poison-proof one, so held to the bolt's target the copy cast about a third
-- of the host's clouds (`ins:pestilence` 13/4, 15/5, 15/6 in 12-23 runs).
function M.own_power_tower(caller, flags, bans)
  local tw = type(caller) == "table" and caller.tower
  if type(tw) ~= "table" then return false end
  local ce = package.loaded["mod.hooks.combat_events"]
  if type(ce) ~= "table" or type(ce.OWN_EFFECT_TOWER_TYPES) ~= "table"
      or not ce.OWN_EFFECT_TOWER_TYPES[tw.type] then
    return false
  end
  return M.own_power_ask(caller, flags, bans)
end

-- TASK-481 r3 (client): one host cast of an OWN_EFFECT tower's power, from a
-- target_sync tower entry: `pw` its pick, `pk` the host tick of the cast
-- (the host's finder returned it and the tower cast at once, kr2 game_scripts
-- tower_necromancer.update :3046-3050), `ht` the body's stamp. r2 cached pw and
-- left the cast to the copy's own 12 s cooldown, which always ran a little
-- behind the host's (a cast a whole cooldown apart, each copy cast later than
-- the host's): the copy missed every cast whose pick was dead by then, and its
-- 1 s anim freezes (each host bolt's replay) left it a check about every 2 s.
-- `ins:pestilence` client/host 72/206 KR1, 35/122 KRF, 18/137 KRO (pool-w25).
-- A new cast (a whole tick, newer than the last taken, not after `ht`) is due
-- once: the copy's power attack ts is opened and its freeze lifted, unless it
-- cast within POWER_CAST_MIN_SHARE of its cooldown (a hostile host spamming
-- casts); the due pick still waits for its own cooldown then.
function M.note_power_cast(tower, pw, pk, ht, store)
  local t = M._guard
  -- (NaN and +-inf fail pk % 1 == 0)
  if type(pk) ~= "number" or pk % 1 ~= 0 or pk < 0 or type(ht) ~= "number" or pk > ht then
    if pk ~= nil then t.pw_bad = t.pw_bad + 1 end
    return false
  end
  local seen = t.pw_seen[tower.id]
  if seen and pk <= seen then return false end
  t.pw_seen[tower.id] = pk
  t.pw_new = t.pw_new + 1
  M._power_cache[tower.id] = pw
  local now = store and tonumber(store.tick_ts)
  local list = type(tower.attacks) == "table" and tower.attacks.list
  if type(list) ~= "table" or not now then return true end
  local opened = false
  for _, aa in ipairs(list) do
    if type(aa) == "table" and type(aa.ts) == "number" and type(aa.cooldown) == "number"
        and M.own_power_tower(tower, aa.vis_flags, aa.vis_bans) then
      if now - aa.ts >= aa.cooldown * M.POWER_CAST_MIN_SHARE then
        aa.ts = now - aa.cooldown - M.POWER_OPEN_S
        opened = true
      else
        t.pw_soon = t.pw_soon + 1
      end
    end
  end
  if opened then tower._mp_anim_freeze_until = nil end
  return true
end

-- TASK-481 r3 (host): the host tick of tower `id`'s last power cast this
-- level (since its entry or restart), or nil. Sent as the tower entry's `pk`.
function M.power_cast_tick(id)
  return M._guard.pw_k[id]
end

-- TASK-481 r3 (client): the copy's power ask returns the due host pick once,
-- with no finder rules of its own (the host's finder took it at its cast;
-- a pick dead here by now still names where the host's cloud went).
function M.take_power_pick(caller, entities)
  local id = M._power_cache[caller.id]
  if id == nil then return nil end
  M._power_cache[caller.id] = nil
  local e = type(entities) == "table" and entities[id] or nil
  if type(e) ~= "table" or type(e.pos) ~= "table" or type(e.enemy) ~= "table"
      or type(e.nav_path) ~= "table" then   -- its script reads nav_path (:3069-3071)
    M._guard.pw_gone = M._guard.pw_gone + 1
    return nil
  end
  M._guard.pw_cast = M._guard.pw_cast + 1
  return e
end

function M.tower_target_ok(U, target, origin, max_range, flags, bans, filter_func)
  local caller = rawget(_G, "_mp_current_script_entity")
  local tower = type(caller) == "table" and caller.tower
  if type(tower) ~= "table" then return true end
  local ce = package.loaded["mod.hooks.combat_events"]
  local own = type(ce) == "table" and type(ce.OWN_EFFECT_TOWER_TYPES) == "table"
    and ce.OWN_EFFECT_TOWER_TYPES[tower.type] and not M.own_power_ask(caller, flags, bans)
  if own then return true end
  if target.pending_removal or target._mp_host_dead
      or (type(target.health) == "table" and target.health.dead) then
    return false
  end
  local vis = target.vis
  if type(vis) == "table" and (
      bit.band(tonumber(vis.flags) or 0, tonumber(bans) or 0) ~= 0
      or bit.band(tonumber(vis.bans) or 0, tonumber(flags) or 0) ~= 0) then
    return false
  end
  if type(filter_func) == "function" then
    local ok, pass = pcall(filter_func, target, origin)
    if ok and not pass then return false end
  end
  if type(U) == "table" and U.is_inside_ellipse and type(target.pos) == "table"
      and type(origin) == "table" and type(max_range) == "number" then
    local ok, inside = pcall(U.is_inside_ellipse, target.pos, origin, max_range)
    if ok and not inside then return false end
  end
  return true
end

-- TASK-674: client, while visual_mirror mirrors the host's twisters (its
-- `twister` spec on: Frontiers, or a loader that holds it abroad). True for
-- the archmage's twister ask (kr2 game_scripts :3218-3220: its attacks.list[2]
-- flags and bans and a filter; the bolt's ask has none) and for any ask of a
-- twister (its pick-ups are the host's tw die events, TASK-489).
function M.cast_muted(caller, flags, bans, filter_func)
  if type(caller) ~= "table" then return false end
  local name = caller.template_name
  if name ~= "tower_archmage" and name ~= "twister" then return false end
  local vm = package.loaded["mod.net.visual_mirror"]
  local ok, live = false, false
  if type(vm) == "table" and type(vm.spec_live) == "function" then
    ok, live = pcall(vm.spec_live, "twister")
  end
  if not ok or live ~= true then return false end
  if name == "twister" then return true end
  local list = type(caller.attacks) == "table" and caller.attacks.list or nil
  local ta = type(list) == "table" and list[2] or nil
  return type(ta) == "table" and ta.bullet == "twister" and type(filter_func) == "function"
    and flags == ta.vis_flags and bans == ta.vis_bans
end

-- TASK-472: is `info` (debug.getinfo(2, "f") in the client finder) the
-- game's walk loop, y_enemy_walk_until_blocked (all/script_utils.lua:2740,
-- the one finder call, :2762)? game_hooks wraps the SU entry
-- (try_hook_dodge_walk) and keeps the game's own as
-- _mp_original_walk_until_blocked, which is what calls the finder.
-- TASK-655 cause 3: a live script can hold another load of script_utils
-- (E:load re-requires it, entity_db.lua:16-21) than package.loaded's, so
-- the walk loop is also known by its chunk and its first line, read from
-- the current SU's walk loop (no fixed line: 2021 :2740, 2026 :2753).
-- Returns walk, how: "miss" (only the source and line matched) or "other"
-- (neither, from a script_utils chunk) for the [RANGED_HOLD] line; else nil.
M._walk_ref_info = setmetatable({}, {__mode = "k"})

local function walk_ref_info(ref)
  if type(ref) ~= "function" then return nil end
  local ri = M._walk_ref_info[ref]
  if ri == nil then
    local ok, i = pcall(debug.getinfo, ref, "S")
    ri = ok and type(i) == "table" and i.what == "Lua" and type(i.source) == "string"
      and {source = i.source, linedefined = i.linedefined} or false
    M._walk_ref_info[ref] = ri
  end
  return ri or nil
end

-- Does the Lua function at chunk `src`, first line `line`, match `ref`'s?
local function walk_ref_match(ref, src, line)
  local ri = walk_ref_info(ref)
  return ri ~= nil and src == ri.source and line == ri.linedefined
end

function M.rng_walk_caller(info)
  local f = type(info) == "table" and info.func or nil
  if type(f) ~= "function" then return false end
  local SU = package.loaded["script_utils"] or package.loaded["all.script_utils"]
  if type(SU) ~= "table" then return false end
  local kept, entry = rawget(SU, "_mp_original_walk_until_blocked"),
    rawget(SU, "y_enemy_walk_until_blocked")
  if f == kept or f == entry then return true end
  local src, line, what = info.source, info.linedefined, info.what
  if src == nil then
    local ok, i = pcall(debug.getinfo, f, "S")
    if not ok or type(i) ~= "table" then return false end
    src, line, what = i.source, i.linedefined, i.what
  end
  if what ~= "Lua" or type(src) ~= "string" then return false end
  -- Both refs, each on its own: kept is nil until try_hook_dodge_walk wraps a
  -- re-required SU (TASK-655 r2; no table per call on this per-tick path).
  if walk_ref_match(kept, src, line) or walk_ref_match(entry, src, line) then
    return true, "miss"
  end
  if src:sub(-#"script_utils.lua") == "script_utils.lua" then return false, "other" end
  return false
end

-- TASK-699 (KRF L22 R18_V2/R17_V2 sniper splits): in autotest runs the SIM
-- SPLIT timer (mod/autotest/sim_split.lua, TASK-661) wraps U.find_* over
-- these hooks for the whole level, so the client finder's caller was its
-- timing wrapper, not the walk loop: walk = false, uncounted, and every
-- walk-loop stand (unseen, not here, died here, the host's spot) walked on.
-- Its wraps are the keys of U[REG_KEY] (wrapper -> what it replaced); the
-- frame above each is the real caller. `level` is the caller's level as
-- seen from the function calling this. No autotest: one getinfo, as before.
M.FINDER_WRAP_MAX = 4
function M.finder_caller_info(U, level)
  local info = debug.getinfo(level + 1, "fS")
  local sp = package.loaded["mod.autotest.sim_split"]
  local key = type(sp) == "table" and sp.REG_KEY
  local reg = type(key) == "string" and type(U) == "table" and rawget(U, key)
  if type(reg) ~= "table" then return info end
  for i = 1, M.FINDER_WRAP_MAX do
    if type(info) ~= "table" or reg[info.func] == nil then return info end
    info = debug.getinfo(level + 1 + i, "fS")
  end
  return info
end

-- Client (TASK-465 LINK-196, KRF L22 sniper 5511 at 9854): the hold's
-- soldier is not here, died here or is out of range here, while the host's
-- sniper stands and re-aims (kr2 game_scripts :1460-1491). A nil from the
-- aim-loop finder ended the copy's stand (:1516) and it walked. Now an
-- RNG_AIM_LOOPS copy gets, for combat_events' RNG_STAND (its walk loop's
-- stand, capped there), this hold's own dead stand-in: it faces the held
-- soldier here (its body too), else on along its own flip; never (0, 0).
-- Its attack's ts is raised to just inside the cooldown (half a tick), so
-- the aim loop's cooldown wait (:1484) runs, can_range_soldier fails on
-- health.dead and the copy re-aims next tick: it never shoots at it, and a
-- soldier given back the next tick is shot as with a spent cooldown. No
-- attack to hold: nil (walks on). Nothing is searched; no position written.
M.RNG_AIM_FACE_PX = 10
local function finite(x)
  return type(x) == "number" and x == x and x ~= math.huge and x ~= -math.huge
end
function M.rng_aim_stand(caller, ce)
  local h, store = caller._mp_rng, ce._lockstep and ce._lockstep.store
  local r = type(caller.ranged) == "table" and caller.ranged.attacks
  local ra = type(r) == "table" and r[1]
  local p = caller.pos
  if type(h) ~= "table" or type(store) ~= "table" or type(ra) ~= "table"
      or type(p) ~= "table" or not finite(p.x) or not finite(p.y)
      or not finite(ra.cooldown) or not finite(store.tick_ts) then
    return nil
  end
  local tl = store.tick_length
  local floor = store.tick_ts - ra.cooldown + ((finite(tl) and tl > 0) and tl / 2 or 1 / 120)
  if not (type(ra.ts) == "number" and ra.ts >= floor) then ra.ts = floor end
  local s = h.aim_stand
  if s == nil then
    s = {id = -1, template_name = "mp_rng_stand", soldier = {},
      health = {dead = true, hp = 0}, vis = {flags = 0, bans = 0}, pos = {x = p.x, y = p.y},
      unit = {hit_offset = {x = 0, y = 0}}}
    h.aim_stand = s
  end
  local q = type(h.ref) == "table" and h.ref.pos
  if type(q) == "table" and finite(q.x) and finite(q.y) then
    s.pos.x, s.pos.y = q.x, q.y
  else
    local sp = type(caller.render) == "table" and type(caller.render.sprites) == "table"
      and caller.render.sprites[1]
    local left = type(sp) == "table" and sp.flip_x == true
    s.pos.x, s.pos.y = p.x + (left and -1 or 1) * M.RNG_AIM_FACE_PX, p.y
  end
  return s
end

-- Client (TASK-543, KR1 L08 troll axe thrower 16937 at 33060): a copy that
-- stood with a blocker walked on ~30 ticks before the host's. Which side let
-- it go is not logged: the host's word (target_sync bodies, held to their
-- host tick; M._host_word) or this side's own soldier script. U.unblock_target
-- (all/utils.lua:1000) is counted when it leaves a host copy with no blocker;
-- one line per level ([UNBLOCK], log_guard_tally). The call itself is unchanged.
M._host_word = false

function M.blocked_copy(store, blocker)
  local s = type(blocker) == "table" and blocker.soldier
  local e = type(s) == "table" and type(store) == "table" and type(store.entities) == "table"
    and s.target_id ~= nil and store.entities[s.target_id]
  if type(e) == "table" and e._host_spawned and type(e.enemy) == "table"
      and type(e.enemy.blockers) == "table" and #e.enemy.blockers > 0 then
    return e
  end
  return nil
end

-- TASK-551: why this side let a host copy go, read before the game's call.
-- host: a target_sync body. dead: the blocker's death (y_soldier_death,
-- y_hero_death_and_respawn). stun: the blocker is stunned (the enemy's
-- y_wait_for_blocker). invalid: the copy is dead or bans F_BLOCK
-- (soldier_pick_melee_target, U.is_blocked_valid). own: anything else
-- (a rally, a block on another enemy, a barrack upgrade).
function M.release_reason(blocker, e)
  if M._host_word then return "host" end
  local h, u = blocker.health, blocker.unit
  if type(h) == "table" and h.dead then return "dead" end
  if type(u) == "table" and u.is_stunned then return "stun" end
  local vis = e.vis
  if (type(e.health) == "table" and e.health.dead) or (type(vis) == "table"
      and bit.band(tonumber(vis.bans) or 0, rawget(_G, "F_BLOCK") or 1) ~= 0) then
    return "invalid"
  end
  return "own"
end

-- One line per release (TASK-551): the copy, the blocker, why, when. Debug
-- lines never reach the log file (logger LEVEL info), so the first
-- RELEASE_INFO_MAX early (non-host) releases of a level are info (a level
-- has tens, not one per packet). Host-word releases are debug: the common
-- case, counted in the level-end line, and they would use up the budget.
-- TASK-558: a boss copy's release (any reason, host word too) is info and
-- never counts against that budget (KRF L22 spent it by tick 4074); it has
-- its own cap, BOSS_RELEASE_INFO_MAX a level (a host could repeat block /
-- clear pairs on the boss, S558-1), then debug.
-- Bosses: vis.flags has F_BOSS (all/constants.lua:208; the kr1/kr2/kr3
-- boss templates set bor(F_ENEMY, F_BOSS), minibosses too).
M.RELEASE_INFO_MAX = 40
M.BOSS_RELEASE_INFO_MAX = 200
local F_BOSS_DEFAULT = 32
local function is_boss(e)
  local vis = e.vis
  return type(vis) == "table" and bit.band(tonumber(vis.flags) or 0,
    rawget(_G, "F_BOSS") or F_BOSS_DEFAULT) ~= 0
end

local function log_release(store, blocker, e, why)
  local t = M._guard
  local write = log.debug
  if is_boss(e) then
    t.boss_lines = t.boss_lines + 1
    if t.boss_lines <= M.BOSS_RELEASE_INFO_MAX then write = log.info end
  elseif why ~= "host" then
    t.freed_lines = t.freed_lines + 1
    if t.freed_lines <= M.RELEASE_INFO_MAX then write = log.info end
  end
  local s = blocker.soldier
  local tw = type(s) == "table" and s.tower_id ~= nil and store.entities[s.tower_id]
  local holder = type(tw) == "table" and type(tw.tower) == "table" and tw.tower.holder_id
  write("[UNBLOCK] release copy=%s (%s) by=%s %s holder=%s reason=%s tick=%s",
    tostring(e.id), tostring(e.template_name), tostring(blocker.id),
    tostring(blocker.template_name), tostring(holder or "-"), why, tostring(store.tick))
end

function M.install_unblock_count(U)
  local unblock = U.unblock_target
  if type(unblock) ~= "function" or U._mp_orig_unblock_target then return end
  U._mp_orig_unblock_target = unblock
  U.unblock_target = function(store, blocker, ...)
    local e = M.blocked_copy(store, blocker)
    local why = e and M.release_reason(blocker, e)
    unblock(store, blocker, ...)
    if e and #e.enemy.blockers == 0 then
      local t = M._guard
      if why == "host" then
        t.freed_host = t.freed_host + 1
      else
        t.freed_own = t.freed_own + 1
        t.freed_why[why] = t.freed_why[why] + 1
      end
      log_release(store, blocker, e, why)
    end
  end
end

local function install_client_hooks()
  local U = get_U()
  if not U then
    log.error("Cannot find U (utils) module for client hooks")
    return false
  end

  -- Only hook once
  if U._mp_orig_find_foremost_enemy then
    log.info("Client hooks already installed (originals found on U table)")
    return true
  end

  -- Save originals — single-target functions
  U._mp_orig_find_foremost_enemy = U.find_foremost_enemy
  U._mp_orig_find_nearest_enemy = U.find_nearest_enemy
  U._mp_orig_find_random_enemy = U.find_random_enemy
  U._mp_orig_find_first_target = U.find_first_target
  U._mp_orig_find_nearest_soldier = U.find_nearest_soldier
  U._mp_orig_find_random_target = U.find_random_target

  -- Save originals — multi-target / AoE functions
  U._mp_orig_find_enemies_in_range = U.find_enemies_in_range
  U._mp_orig_find_soldiers_in_range = U.find_soldiers_in_range
  U._mp_orig_find_towers_in_range = U.find_towers_in_range
  U._mp_orig_find_enemies_in_paths = U.find_enemies_in_paths
  U._mp_orig_find_targets_in_range = U.find_targets_in_range
  U._mp_orig_find_paths_with_enemies = U.find_paths_with_enemies
  install_crystal_roll(U)
  M.install_unblock_count(U)   -- TASK-543

  ----------------------------------------------------------------------------
  -- Single-target functions: return host-cached target or nil
  --
  -- IMPORTANT: Return cached target even if dead (health.dead = true).
  -- Returning nil causes coroutines to fall through to walk/patrol behavior.
  -- Returning a dead target is harmless: bullets blocked, damage cleared,
  -- and the host will send a new target within 50ms. Only return nil when
  -- there's truly no cache entry or the entity is gone from store.
  ----------------------------------------------------------------------------

  -- Helper: get cached target for caller, return even if dead.
  -- Optionally checks range: if origin and max_range provided, only return
  -- the target if it's within max_range. This prevents melee paths from
  -- walking toward far-away targets that should only be engaged at range.
  local function get_cached_target(entities, origin, max_range)
    local caller = rawget(_G, "_mp_current_script_entity")
    if not caller then return nil end

    -- Reinforcements: always return nil. Their coroutine handles spawn/idle/death
    -- normally, but never finds targets — just idles in place. Combat events from
    -- the host drive all attack animations and projectiles. This avoids double
    -- animations, wrong targets, and running/sidestepping.
    if caller.reinforcement or caller._mp_is_reinforcement then
      return nil
    end

    -- A sorcerer or ranger whose host anim is playing (TASK-140): no attack
    -- of its own over it; the rest of its script runs.
    local hold = caller._mp_attack_hold_until
    if hold and M._script_ts and M._script_ts < hold then return nil end

    local cached_tid = M._target_cache[caller.id]
    if not cached_tid then
      M._cache_misses = M._cache_misses + 1
      return nil
    end
    local target = entities[cached_tid]
    if not target then
      M._cache_misses = M._cache_misses + 1
      return nil  -- Entity removed from store entirely
    end
    -- Range check: if caller specified a max_range, respect it.
    -- This prevents melee targeting (short range) from returning a target
    -- that's only reachable at ranged distance, which causes walk-toward behavior.
    if origin and max_range and target.pos then
      local dx = target.pos.x - origin.x
      local dy = target.pos.y - origin.y
      if (dx * dx + dy * dy) > (max_range * max_range) then
        return nil  -- Target too far for requested range
      end
    end
    M._cache_hits = M._cache_hits + 1
    return target
  end

  -- Hook find_foremost_enemy: host cache ONLY, with range check.
  -- Signature: find_foremost_enemy(entities, origin, min_range, max_range, ...)
  -- A tower's script asks with its attack's rules (TASK-441 r4): the
  -- cached target is not returned where the game's finder would skip it.
  U.find_foremost_enemy = function(entities, origin, min_range, max_range, pred, flags,
      bans, filter_func, ...)
    if M.cast_muted(rawget(_G, "_mp_current_script_entity"), flags, bans, filter_func) then
      return nil   -- TASK-674: the host's twister comes as a vmr path copy
    end
    local caller = rawget(_G, "_mp_current_script_entity")
    if type(caller) == "table" and M.OWNED_EVENT_TEMPLATES[caller.template_name] then
      -- TASK-695: the host's next chase start, as the host's began (dead,
      -- banned or out of range here included: its script ends the flight).
      local ent = M.pop_owned_chase(caller, entities)
      if not ent then return nil end
      M.mark_owned_chase(caller)
      return ent, {ent}, ent.pos
    end
    if M.own_power_tower(caller, flags, bans) then   -- TASK-481 r3: a host cast, once
      local t = M.take_power_pick(caller, entities)
      if t then return t, {t}, t.pos end
      return nil
    end
    local target = get_cached_target(entities, origin, max_range)
    if target and not M.tower_target_ok(U, target, origin, max_range, flags, bans,
        filter_func) then
      return nil
    end
    if target and M.owned_target_gone(rawget(_G, "_mp_current_script_entity"), target,
        flags, bans) then
      return nil   -- TASK-631
    end
    if target then
      M.mark_owned_chase(rawget(_G, "_mp_current_script_entity"))   -- TASK-631
      return target, {target}, target.pos
    end
    return nil
  end

  -- Hook find_nearest_enemy: host cache ONLY, with range check.
  -- Signature: find_nearest_enemy(entities, origin, min_range, max_range, ...)
  U.find_nearest_enemy = function(entities, origin, min_range, max_range, flags, bans,
      filter_func)
    local caller = rawget(_G, "_mp_current_script_entity")
    if type(caller) == "table" and caller._mp_vm_hid ~= nil then   -- TASK-443m
      local t = vm_pick("pick_take", caller, entities, filter_func)
      if t then return t, {t} end
      return nil
    end
    local target = get_cached_target(entities, origin, max_range)
    if target then
      M.note_owned_pick(rawget(_G, "_mp_current_script_entity"), target)   -- TASK-413c
      return target, {target}
    end
    return nil
  end

  -- Hook find_random_enemy: host cache ONLY, with range check.
  -- Signature: find_random_enemy(entities, origin, min_range, max_range, ...)
  U.find_random_enemy = function(entities, origin, min_range, max_range, flags, bans,
      filter_func)
    local caller = rawget(_G, "_mp_current_script_entity")
    if type(caller) == "table" and caller._mp_vm_hid ~= nil then   -- TASK-443m
      return vm_pick("pick_take", caller, entities, filter_func)
    end
    local target = get_cached_target(entities, origin, max_range)
    return target
  end

  -- Hook find_first_target: host cache ONLY (no range params in this function)
  U.find_first_target = function(entities, origin, ...)
    local target = get_cached_target(entities)
    return target
  end

  -- Hook find_nearest_soldier (TASK-116): only the soldier the host says
  -- this enemy stops to shoot (combat_events rng events), and only while it
  -- passes the game's range test from this copy (TASK-261), else nil. Never
  -- a search here.
  U.find_nearest_soldier = function(entities, origin, min_range, max_range, flags, bans)
    local caller = rawget(_G, "_mp_current_script_entity")
    if type(caller) ~= "table" or caller._mp_rng == nil then return nil end
    local rf = {origin = origin, min_range = min_range, max_range = max_range, flags = flags,
      bans = bans}
    local walk, how = M.rng_walk_caller(M.finder_caller_info(U, 2))   -- TASK-472, 655, 699
    local ok, target = pcall(function()
      local ce = require("mod.hooks.combat_events")
      if how then   -- TASK-655: [RANGED_HOLD] walk_miss / walk_other
        local key, t = how == "miss" and "rng_walk_miss" or "rng_walk_other", ce._tally
        t[key] = (t[key] or 0) + 1
      end
      local t = ce.ranged_hold_target(caller, entities, rf, walk)
      if t == ce.RNG_STAND and M.RNG_AIM_LOOPS[caller.template_name] then
        return M.rng_aim_stand(caller, ce)   -- TASK-465 (LINK-196): it aims at it
      end
      return t
    end)
    if ok then return target end
    M._rng_failed = M._rng_failed + 1
    if M._rng_failed == 1 then   -- once per level, not per call
      log.error("[RANGED_HOLD] client finder failed: %s", tostring(target))
    end
    return nil
  end

  -- Hook find_random_target: return nil (host resolves randomness)
  U.find_random_target = function(...)
    return nil
  end

  ----------------------------------------------------------------------------
  -- Multi-target / AoE functions: return nil on client.
  -- Host runs these normally for abilities (AoE damage, buffs, auras).
  -- Combat events deliver the results (damage, death, projectiles).
  -- Returning nil prevents the client coroutine from triggering abilities
  -- locally (no duplicate modifiers, no XP divergence, no double damage).
  ----------------------------------------------------------------------------

  -- Hook find_enemies_in_range: return nil (22 usage sites — tower AoE, hero abilities)
  -- TASK-549: an armed charger copy's gate call gets an empty list once
  -- (combat_events.charge_take), so it charges at the host's tick.
  U.find_enemies_in_range = function(_, _, _, max_range)
    local caller = rawget(_G, "_mp_current_script_entity")
    if type(caller) == "table" and caller._mp_chg_armed then
      local ce = package.loaded["mod.hooks.combat_events"]
      local take = type(ce) == "table" and ce.charge_take
      local ok, took = false, false
      if type(take) == "function" then ok, took = pcall(take, caller, max_range) end
      if ok and took == true then return {} end
    end
    return nil
  end

  -- Hook find_soldiers_in_range: return nil on client.
  -- Buff visuals sent from host via buff_applied events instead.
  -- TASK-465: an RNG_AIM_LOOPS enemy's aim loop gets its ranged hold's
  -- soldier as a list of one, in range as find_nearest_soldier gives it.
  U.find_soldiers_in_range = function(entities, origin, min_range, max_range, flags, bans)
    local caller = rawget(_G, "_mp_current_script_entity")
    if type(caller) ~= "table" or caller._mp_rng == nil or not caller.enemy
        or not M.RNG_AIM_LOOPS[caller.template_name] then
      return nil
    end
    local rf = {origin = origin, min_range = min_range, max_range = max_range, flags = flags,
      bans = bans}
    local ok, target = pcall(function()   -- LINK-196: stands as the walk loop's
      local ce = require("mod.hooks.combat_events")
      local t = ce.ranged_hold_target(caller, entities, rf, true)
      if t == ce.RNG_STAND then return M.rng_aim_stand(caller, ce) end
      return t
    end)
    if ok then return target and {target} or nil end
    M._rng_failed = M._rng_failed + 1
    if M._rng_failed == 1 then   -- once per level, not per call
      log.error("[RANGED_HOLD] client aim-loop finder failed: %s", tostring(target))
    end
    return nil
  end

  -- Hook find_towers_in_range: return nil on client.
  -- Buff visuals sent from host via buff_applied events instead.
  U.find_towers_in_range = function(...)
    return nil
  end

  -- Hook find_enemies_in_paths: return nil (path-based hero abilities)
  U.find_enemies_in_paths = function(...)
    return nil
  end

  -- Hook find_targets_in_range: return nil (aura system)
  U.find_targets_in_range = function(...)
    return nil
  end

  -- Hook find_paths_with_enemies: return nil (wave spawning decisions)
  U.find_paths_with_enemies = function(...)
    return nil
  end

  log.info("Client targeting hooks installed (ALL %d functions hooked, host-only)", 12)
  return true
end

-- Remove all targeting hooks, restore originals
local function remove_targeting_hooks()
  local U = get_U()
  if not U then return end

  -- Restore all hooked functions
  local restore_list = {
    "find_foremost_enemy", "find_nearest_enemy", "find_random_enemy",
    "find_first_target", "find_nearest_soldier", "find_random_target",
    "find_enemies_in_range", "find_soldiers_in_range", "find_towers_in_range",
    "find_enemies_in_paths", "find_targets_in_range", "find_paths_with_enemies",
    "random_table_idx", "unblock_target",
  }

  for _, name in ipairs(restore_list) do
    local orig_key = "_mp_orig_" .. name
    if U[orig_key] then
      U[name] = U[orig_key]
      U[orig_key] = nil
    end
  end

  M._hooks_installed = false
  log.info("Targeting hooks removed, originals restored")
end

--------------------------------------------------------------------------------
-- Client: Apply target data from host
--
-- Receives target_sync packet, builds _target_cache, applies blocking
-- for soldiers/heroes that need physical enemy engagement.
--------------------------------------------------------------------------------

--------------------------------------------------------------------------------
-- Level guards (TASK-116)
--
-- Level 6 places soldier_s6_imperial_guard from its level data
-- (kr1/data/levels/level06_data.lua:97-319: 7 per game mode, each at its own
-- post, the same 7 posts in modes 1 and 2). The level loader makes them on
-- both machines from that data (all/level_utils.lua:258-298) and they run the
-- barrack soldier script (all/scripts.lua:1298) with no tower. Their post,
-- nav_rally.center, is written only by the level data: the game's other
-- writers are barrack, hero-rally and reinforcement code. They never respawn:
-- with no revive the script returns after y_soldier_death (scripts.lua:
-- 1337-1343). A guard is named by its post across machines, never by id.
-- The host sends each live guard's soldier.target_id as `g` {gx, gy, tid}
-- and a guard first in an enemy's blockers as bgx/bgy in `e`; the client
-- blocks its own guard at that post as it blocks barrack soldiers.
--------------------------------------------------------------------------------

M.LEVEL_GUARDS = { soldier_s6_imperial_guard = true }
M.MAX_GUARD_COORD = 4096      -- KR1 maps are 1024 x 768 (level06 posts 290..740)
M.MAX_GUARD_TID = 2147483647
M.GUARD_PAIRS_MAX = 20000     -- distinct guard/enemy pairs kept per level
M.GUARD_LOG_AT = { [1] = true, [10] = true, [100] = true }

local function new_guard_tally()
  return {sent = 0, sent_pairs = {}, sent_entries = 0, applied = 0, applied_pairs = {},
    entries = 0, unresolved = 0, over = 0, logged = false,
    picks = {}, pick_keys = 0, pick_n = 0,   -- owned-unit picks (TASK-413c)
    slot_walks = 0, slot_failed = 0,   -- start_slot_walk (TASK-493)
    slot_unfrozen = 0,   -- walks that cleared an anim freeze (TASK-656)
    -- TASK-695: host chase starts out (oc), client queues per unit
    chase_out = {}, chase_q = {}, chase_top = nil, chase_dropped = 0, chase_overflow = 0,
    chase_refused = 0,
    r_refused = 0,   -- `r` entries not naming a host copy (TASK-541)
    freed_host = 0, freed_own = 0,   -- host copies let go here (TASK-543)
    freed_why = {dead = 0, stun = 0, invalid = 0, own = 0},   -- freed_own by reason (551)
    freed_lines = 0,   -- release lines this level (TASK-551)
    boss_lines = 0,   -- boss copy release lines this level (TASK-558)
    -- TASK-481 r3 power casts. Host: pw_k {[tower id] = cast tick}, pw_casts.
    -- Client: pw_seen {[local tower id] = newest cast tick taken}, casts taken
    -- (pw_new), refused (pw_bad), cooldown not opened (pw_soon), picks cast
    -- (pw_cast) and dropped as gone (pw_gone).
    pw_k = {}, pw_casts = 0, pw_seen = {}, pw_new = 0, pw_bad = 0, pw_soon = 0,
    pw_cast = 0, pw_gone = 0}
end
M._guard = new_guard_tally()
M._guard_signals = false      -- game-victory / defeat / start registered (once)

local function guard_coord_ok(v)
  return type(v) == "number" and v == math.floor(v)
    and v >= -M.MAX_GUARD_COORD and v <= M.MAX_GUARD_COORD
end

-- The post (x, y in whole pixels) of a level guard, or nil for anything else:
-- a barrack soldier (tower_id), a hero, a reinforcement or a host-spawned unit.
function M.guard_post(e)
  if type(e) ~= "table" or not M.LEVEL_GUARDS[e.template_name] then return nil end
  if type(e.soldier) ~= "table" or e.soldier.tower_id ~= nil or e.hero
      or e.reinforcement or e._mp_is_reinforcement or e._host_spawned then
    return nil
  end
  local c = type(e.nav_rally) == "table" and e.nav_rally.center or nil
  if type(c) ~= "table" or type(c.x) ~= "number" or type(c.y) ~= "number" then return nil end
  local x, y = math.floor(c.x + 0.5), math.floor(c.y + 0.5)
  if not guard_coord_ok(x) or not guard_coord_ok(y) then return nil end
  return x, y
end

local function guard_key(x, y)
  return tostring(x) .. ":" .. tostring(y)
end

-- Count one distinct guard/enemy pair; true when it is new. The set is
-- capped per level; past the cap pairs are counted in `over`.
local function count_pair(t, set, key)
  if set[key] then return false end
  if t.sent + t.applied >= M.GUARD_PAIRS_MAX then
    t.over = t.over + 1
    return false
  end
  set[key] = true
  return true
end

-- Host: the `g` entries of one target_sync send (called by host_authority).
function M.note_guards_sent(entries)
  local t = M._guard
  for _, g in ipairs(entries) do
    t.sent_entries = t.sent_entries + 1
    if count_pair(t, t.sent_pairs, guard_key(g.gx, g.gy) .. ":" .. tostring(g.tid)) then
      t.sent = t.sent + 1
      if M.GUARD_LOG_AT[t.sent] then
        log.info("[GUARD_SYNC] host guard targets sent so far=%d", t.sent)
      end
    end
  end
end

-- One line per level and side with anything counted, at its own victory or
-- defeat, a restart, or the next level entry.
local function log_guard_tally(reason)
  local t = M._guard
  if t.logged then return end
  t.logged = true
  if t.sent_entries > 0 then
    log.info("[GUARD_SYNC] host level end (%s): guard targets sent=%d (guard+enemy pairs), "
      .. "entries=%d over_cap=%d", tostring(reason), t.sent, t.sent_entries, t.over)
  end
  if t.entries + t.unresolved > 0 then
    log.info("[GUARD_SYNC] client level end (%s): guard blocks applied=%d (guard+enemy pairs), "
      .. "entries=%d unresolved=%d over_cap=%d", tostring(reason), t.applied, t.entries,
      t.unresolved, t.over)
  end
  if t.pick_n + t.chase_dropped + t.chase_overflow + t.chase_refused > 0 then   -- 413c, 695
    log.info("[OWNED_TARGET] %s level end (%s): unit picks=%d keys=%d dropped=%d "
      .. "overflow=%d refused=%d", M._is_host and "host" or "client", tostring(reason),
      t.pick_n, t.pick_keys, t.chase_dropped, t.chase_overflow, t.chase_refused)
  end
  if t.slot_walks + t.slot_failed > 0 then   -- TASK-493
    log.info("[SLOT_WALK] client level end (%s): blockers sent to their slot=%d failed=%d "
      .. "unfrozen=%d", tostring(reason), t.slot_walks, t.slot_failed, t.slot_unfrozen)
  end
  if t.pw_casts + t.pw_new + t.pw_bad > 0 then   -- TASK-481 r3
    log.info("[POWER_PICK] %s level end (%s): host casts=%d taken=%d cast=%d gone=%d "
      .. "soon=%d refused=%d", M._is_host and "host" or "client", tostring(reason),
      t.pw_casts, t.pw_new, t.pw_cast, t.pw_gone, t.pw_soon, t.pw_bad)
  end
  if t.r_refused > 0 then   -- TASK-541 (S493m-1)
    log.info("[HOST_LIMIT] client level end (%s): reinforcement targets not on a host copy=%d",
      tostring(reason), t.r_refused)
  end
  if t.freed_host + t.freed_own > 0 then   -- TASK-543; reasons TASK-551
    local w = t.freed_why
    log.info("[UNBLOCK] client level end (%s): host copies let go by the host's word=%d, "
      .. "released early=%d (by this side: dead=%d stun=%d invalid=%d own=%d)",
      tostring(reason), t.freed_host, t.freed_own, w.dead, w.stun, w.invalid, w.own)
  end
end

local function register_guard_signals()
  if M._guard_signals then return end
  local signal = package.loaded["hump.signal"]
  if type(signal) ~= "table" or type(signal.register) ~= "function" then return end
  M._guard_signals = true
  signal.register("game-victory", function() pcall(log_guard_tally, "victory") end)
  signal.register("game-defeat", function() pcall(log_guard_tally, "defeat") end)
  -- game:restart keeps the store and never reaches M.init (all/game.lua:185-200).
  signal.register("game-start", function(store)
    if type(store) == "table" and store.restarted then
      pcall(log_guard_tally, "restart")
      M._guard = new_guard_tally()
    end
  end)
end

-- Client: this side's live guards by post. Two live guards on one post match
-- neither, so the result never depends on iteration order.
local function live_guards(store)
  local map, dup = {}, {}
  for _, e in pairs(store.entities) do
    local x, y = M.guard_post(e)
    if x and e.id ~= nil and store.entities[e.id] == e and not e.pending_removal
        and not (type(e.health) == "table" and e.health.dead) then
      local k = guard_key(x, y)
      if map[k] then dup[k] = true else map[k] = e end
    end
  end
  for k in pairs(dup) do map[k] = nil end
  return map
end

--- Client: this side's live level guard on post (gx, gy), or nil (a bad
--- post, none there, or two there). For combat_events' ranged holds.
function M.find_guard(store, gx, gy)
  if not guard_coord_ok(gx) or not guard_coord_ok(gy) then return nil end
  return live_guards(store)[guard_key(gx, gy)]
end

local function guard_tid_ok(v)
  return type(v) == "number" and v == math.floor(v) and v >= 1 and v <= M.MAX_GUARD_TID
end

-- TASK-064: a barrack slot can hold a dead soldier's body until it is
-- removed (scripts.lua:1916); it must never become an enemy's blocker.
local function live_slot_soldier(s, store)
  return type(s) == "table" and s.id ~= nil and store.entities[s.id] == s
    and not (s.health and s.health.dead)
end

-- The hero copy a host entry names (TASK-453 r3). A clone (KRO
-- hero_durax_clone, the only hero with a `clone` table) shares its template
-- with the other clones alive, so the host names it by its host id, which
-- its copy keeps: only a clone of template `t` at that id counts. Any other
-- hero goes by template, never a clone.
-- TASK-469: st == 1 names a stage hero (host_authority M.stage_st): only this
-- side's stage hero of exactly template `t` counts; an entry without it
-- never lands on a stage hero. util.find_hero_by_template maps a bare name
-- to a live ported key (KRO L05 stage hero_alleria -> kr1__hero_alleria).
local function is_stage(e)
  return type(e.hero) == "table" and e.hero.stage_hero and true or false
end

local function named_hero(store, t, id, st)
  if id ~= nil then
    local e = type(id) == "number" and store.entities[id] or nil
    if type(e) == "table" and e.hero and e.clone ~= nil and e.template_name == t then
      return e
    end
    return nil
  end
  local stage = st == 1
  local e = util.find_hero_by_template(store, t)
  if e and e.clone ~= nil then return nil end
  if e ~= nil and is_stage(e) == stage and (not stage or e.template_name == t) then return e end
  if e == nil and not stage then return nil end
  for _, x in pairs(store.entities) do   -- the other one of a twin pair: read only
    if type(x) == "table" and x.hero and x.template_name == t and x.clone == nil
        and is_stage(x) == stage then
      return x
    end
  end
  return nil
end

--------------------------------------------------------------------------------
-- Tower-owned units with their own finder (TASK-413b).
--
-- KRF's pirate watchtower parrot (kr2 game_scripts.lua:6250-6340) is a
-- decal_scripted its tower makes (`e.owner = this`, :6193-6201, kept only in
-- the tower script's local list). It calls U.find_nearest_enemy and then
-- flies to the bombs and on to its target by itself (force_move_step), so a
-- replayed anim can't move it. The host sends each one's target as `p`
-- entries {h = tower holder, t = template, n = rank, tid}: n is its place
-- among that tower's units of that template, oldest (lowest id) first, the
-- same on both sides since both make them from the same upgrade. The client
-- caches tid for that unit, so its finder returns the host's target (range
-- checked) and its own script flies; its bomb is blocked like every client
-- bullet and the host's comes as proj. Only templates listed here.
--
-- TASK-631: KRO's high elven sentinel (kr3 game_scripts.lua:942-1101, made
-- by tower_high_elven.update :835-846, owner = tower) asks
-- U.find_foremost_enemy and flies to its target by itself the same way; its
-- ray is a host proj.
--------------------------------------------------------------------------------

M.OWNED_TARGET_TEMPLATES = { pirate_watchtower_parrot = true, high_elven_sentinel = true }
-- p entries read per body (S631-1). Honest maximum 48: the most plots in any
-- level is 24 (KRF level81; KR1 21, KRO 20), shared by both players, and a
-- tower has at most 2 listed units (parrots: KRF power max_level 2; sentinels:
-- KRO power max_level 2, one per level). 64 = 48 plus a third.
M.MAX_OWNED_ENTRIES = 64

-- Client, TASK-631: the host's finder never returns a dead enemy, so a listed
-- unit gets no target where its cached one is dead or leaving (the sentinel
-- then goes home as the host's does, kr3 :1075-1099, instead of chasing the
-- body). Other callers keep the cache's dead targets (get_cached_target).
-- Run 22-6: nor one the game's finder skips by vis (all/utils.lua:760, the
-- tower test above): the sentinel asks with F_RANGED (kr3 :967), and its own
-- tower's timelapse sets vis.bans = F_ALL (kr3 :16317); the host keeps
-- sending that target after its sentinel drops it.
function M.owned_target_gone(caller, target, flags, bans)
  if type(caller) ~= "table" or not M.OWNED_TARGET_TEMPLATES[caller.template_name] then
    return false
  end
  if target.pending_removal or target._mp_host_dead then return true end
  local vis = target.vis
  if type(vis) == "table" and (
      bit.band(tonumber(vis.flags) or 0, tonumber(bans) or 0) ~= 0
      or bit.band(tonumber(vis.bans) or 0, tonumber(flags) or 0) ~= 0) then
    return true
  end
  return type(target.health) == "table" and target.health.dead and true or false
end

-- Each side counts its listed units' picks (TASK-413c): a find_nearest_enemy
-- from the unit's own script that returns a target starts one attack (the
-- parrot calls it once per attack, kr2 game_scripts.lua:6270-6275). Key
-- own:<template>:<target id % OWNED_PICK_BUCKETS>; enemies are host spawns,
-- so the id is the host's on both sides and a pick lands in the same key on
-- both, whatever order the picks came in (WARDEN-294), and the rig's PARITY
-- join compares the counts per key (owned_picks, read by autotest parity).
-- At most OWNED_PICK_BUCKETS keys per template. Ticks: the first
-- OWNED_PICK_TICKS of each key. Cleared with the guard counts.
M.OWNED_PICK_BUCKETS = 64
M.OWNED_PICK_TICKS = 8

function M.note_owned_pick(caller, target)
  local id = type(target) == "table" and target.id or nil
  if type(caller) ~= "table" or not M.OWNED_TARGET_TEMPLATES[caller.template_name]
      or type(id) ~= "number" or id ~= math.floor(id) or id < 0 or id == math.huge then
    return
  end
  local g = M._guard
  local key = "own:" .. caller.template_name .. ":" .. (id % M.OWNED_PICK_BUCKETS)
  local p = g.picks[key]
  if not p then
    p = {n = 0, t = {}}
    g.picks[key] = p
    g.pick_keys = g.pick_keys + 1
  end
  p.n = p.n + 1
  g.pick_n = g.pick_n + 1
  local st = M._lockstep and M._lockstep.store
  if #p.t < M.OWNED_PICK_TICKS and type(st) == "table" and type(st.tick) == "number" then
    p.t[#p.t + 1] = st.tick
  end
end

-- TASK-631: a listed unit whose U.find_foremost_enemy returned a target (the
-- sentinel's find_target, kr3 :962-978) starts a chase in the same resume, at
-- chasing_target_id (:1034), after the host's swap to targets[2] (:969-975).
-- The finder only marks the unit; after its resume the main_script wrapper
-- counts the enemy it chases, so both sides count the chased enemy, not the
-- finder's. Reads only; the pick is unchanged.
function M.mark_owned_chase(caller)
  if type(caller) == "table" and M.OWNED_TARGET_TEMPLATES[caller.template_name] then
    caller._mp_own_chase = true
  end
end

-- TASK-695: the client's sentinel asks its finder on its own schedule (every
-- tick while charging, once per search_cooldown 0.25 s searching, kr3
-- :1016/:1080-1087), so a latest-wins `p` target lost the host's short
-- chases (Run 1a: 48 of 209). The host sends each chase start as an event
-- (oc: holder, template, owner_idx, enemy, host tick k); the client queues
-- them per unit and its finder hands out the next one, dead or not, as the
-- host's chase began; nothing queued: nil. Listed here: never in `p`.
M.OWNED_EVENT_TEMPLATES = { high_elven_sentinel = true }
M.MAX_CHASE_OUT = 64      -- host events per target_sync body (50 ms)
M.CHASE_Q_MAX = 8         -- client events queued per unit; past it the oldest go
M.CHASE_MAX_AGE = 600     -- host ticks; older than the newest k: dropped
M.CHASE_IDX_MAX = 2       -- owner_idx: a tower has at most 2 sentinels (kr3 :835-846)
-- |ht - store.tick| at most (S-W7E-1): a held body applies at ht = the client
-- tick; on-arrival fallbacks past it are refused, so a huge finite ht (2^53
-- up: ht - 600 == ht) can't set chase_top. CHASE_MAX_AGE + TARGET_TICK_MARGIN.
M.CHASE_HT_SLACK = 660

-- Host: one chase start of listed unit e at enemy tid.
local function queue_chase_out(e, tid)
  local g, own, idx = M._guard, e.owner, e.owner_idx
  local st = M._lockstep and M._lockstep.store
  if type(own) ~= "table" or type(own.tower) ~= "table" or own.tower.holder_id == nil
      or type(idx) ~= "number" or type(st) ~= "table" or type(st.tick) ~= "number" then
    return
  end
  if #g.chase_out >= M.MAX_CHASE_OUT then
    g.chase_overflow = g.chase_overflow + 1
    return
  end
  g.chase_out[#g.chase_out + 1] = {h = own.tower.holder_id, t = e.template_name, n = idx,
    tid = tid, k = st.tick}
end

function M.note_owned_chase(e)
  e._mp_own_chase = nil
  local tid = e.chasing_target_id
  if type(tid) == "number" then
    M.note_owned_pick(e, {id = tid})
    if M._is_host and M.OWNED_EVENT_TEMPLATES[e.template_name] then
      queue_chase_out(e, tid)
    end
  end
end

-- Host (host_authority.scan_all_targets): the chase starts since the last
-- body, or nil; the list starts empty again.
function M.take_chase_out()
  local g = M._guard
  if #g.chase_out == 0 then return nil end
  local out = g.chase_out
  g.chase_out = {}
  return out
end

local function chase_drop_head(q, g)
  q.items[q.head] = nil
  q.head = q.head + 1
  g.chase_dropped = g.chase_dropped + 1
end

-- Client: drop queued events older than CHASE_MAX_AGE behind the newest k.
local function chase_purge(q, g)
  local top = g.chase_top
  if type(top) ~= "number" then return end
  while q.head <= q.tail and q.items[q.head].k < top - M.CHASE_MAX_AGE do
    chase_drop_head(q, g)
  end
end

-- Client: the next queued chase of listed unit `caller`, or nil. An event
-- whose entity here is no enemy (enemy and unit tables, S-W7E-2: the kr3
-- flight reads target.unit.hit_offset) or has no pos, health or vis is
-- dropped (counted). Dead or vis-banned is still handed out.
function M.pop_owned_chase(caller, entities)
  local g = M._guard
  local q = type(caller) == "table" and g.chase_q[caller.id] or nil
  if not q then return nil end
  chase_purge(q, g)
  while q.head <= q.tail do
    local ev = q.items[q.head]
    q.items[q.head] = nil
    q.head = q.head + 1
    local ent = ev.ent
    if type(ent) ~= "table" and type(entities) == "table" then ent = entities[ev.tid] end
    if type(ent) == "table" and type(ent.pos) == "table" and type(ent.health) == "table"
        and type(ent.vis) == "table" and type(ent.enemy) == "table"
        and type(ent.unit) == "table" then
      if q.head > q.tail then g.chase_q[caller.id] = nil end
      return ent
    end
    g.chase_dropped = g.chase_dropped + 1
  end
  g.chase_q[caller.id] = nil
  return nil
end

-- This level's picks for the parity map: {[key] = {n, t}} (copies).
function M.owned_picks()
  local out = {}
  for key, p in pairs(M._guard.picks) do
    local t = {}
    for i = 1, #p.t do t[i] = p.t[i] end
    out[key] = {n = p.n, t = t}
  end
  return out
end

-- One store pass: [tower] = {[template] = units sorted by id}.
function M.owned_units(store)
  local by = {}
  for _, e in pairs(store.entities) do
    local own = type(e) == "table" and e.owner or nil
    if type(own) == "table" and M.OWNED_TARGET_TEMPLATES[e.template_name]
        and type(own.tower) == "table" and own.tower.holder_id ~= nil
        and type(e.id) == "number" and not e.pending_removal then
      local t = by[own] or {}
      by[own] = t
      local list = t[e.template_name] or {}
      t[e.template_name] = list
      list[#list + 1] = e
    end
  end
  for _, t in pairs(by) do
    for _, list in pairs(t) do table.sort(list, function(a, b) return a.id < b.id end) end
  end
  return by
end

-- Client: cache each entry's target for this side's unit; returns how many.
-- Only a live enemy is cached, as for guards (S116-1).
function M.apply_owned_targets(list, store)
  local by_holder = {}
  for tower, t in pairs(M.owned_units(store)) do by_holder[tower.tower.holder_id] = t end
  local applied, read = 0, 0
  for _, entry in ipairs(list) do
    read = read + 1
    if read > M.MAX_OWNED_ENTRIES then break end
    -- Lookups only: by_holder holds listed templates only, and a rank, holder
    -- or template that names nothing here reads nil.
    if type(entry) == "table" and type(entry.n) == "number" and entry.h ~= nil
        and entry.t ~= nil and guard_tid_ok(entry.tid) then
      local t = by_holder[entry.h]
      local unit = t and t[entry.t] and t[entry.t][entry.n] or nil
      local target = unit and store.entities[entry.tid] or nil
      if target and type(target.enemy) == "table" and type(target.health) == "table"
          and not target.health.dead then
        M._target_cache[unit.id] = entry.tid
        applied = applied + 1
      end
    end
  end
  return applied
end

local function whole(v)
  return type(v) == "number" and v == math.floor(v) and v > -math.huge and v < math.huge
end

-- Client (TASK-695): queue a body's oc chase starts on this side's units;
-- returns how many. `ht` is the body's host tick (held to it): k must be a
-- whole tick in [ht - CHASE_MAX_AGE, ht]; a bad ht, or one more than
-- CHASE_HT_SLACK from store.tick, refuses the whole list.
-- The unit is this side's listed unit of tower h with that owner_idx (a
-- sold tower's units have no owner, owned_units skips them).
function M.apply_owned_chases(list, store, ht)
  local g = M._guard
  local n_read = 0
  local by_holder = nil
  local queued = 0
  local ht_ok = whole(ht) and type(store) == "table" and whole(store.tick)
    and math.abs(ht - store.tick) <= M.CHASE_HT_SLACK
  for _, entry in ipairs(list) do
    n_read = n_read + 1
    if n_read > M.MAX_OWNED_ENTRIES then break end
    local ok = ht_ok and type(entry) == "table" and whole(entry.k)
      and entry.k <= ht and entry.k >= ht - M.CHASE_MAX_AGE
      and whole(entry.n) and entry.n >= 1 and entry.n <= M.CHASE_IDX_MAX
      and guard_tid_ok(entry.tid) and entry.h ~= nil
      and M.OWNED_EVENT_TEMPLATES[entry.t] == true
    local unit = nil
    if ok then
      if not by_holder then
        by_holder = {}
        for tower, t in pairs(M.owned_units(store)) do by_holder[tower.tower.holder_id] = t end
      end
      local units = by_holder[entry.h] and by_holder[entry.h][entry.t] or {}
      for _, u in ipairs(units) do
        if u.owner_idx == entry.n then unit = u end
      end
    end
    if unit then
      if g.chase_top == nil or entry.k > g.chase_top then g.chase_top = entry.k end
      local q = g.chase_q[unit.id]
      if not q then
        q = {head = 1, tail = 0, items = {}}
        g.chase_q[unit.id] = q
      end
      if q.tail - q.head + 1 >= M.CHASE_Q_MAX then chase_drop_head(q, g) end
      q.tail = q.tail + 1
      q.items[q.tail] = {ent = store.entities[entry.tid], tid = entry.tid, k = entry.k}
      chase_purge(q, g)
      queued = queued + 1
      log.debug("[OWNED_TARGET] chase queued: unit %s -> %s (k=%s)", tostring(unit.id),
        tostring(entry.tid), tostring(entry.k))
    else
      g.chase_refused = g.chase_refused + 1
    end
  end
  return queued
end

-- TASK-493: a unit blocked from here hasn't stepped toward its enemy yet.
-- In the game a unit blocks and heads for its melee slot in one step
-- (soldier_move_to_slot_step, all/script_utils.lua:2030-2047), so the
-- enemy's SU.y_wait_for_blocker (:2791) waits until it arrives. Blocked from
-- outside its script, the unit still stands arrived at its post, and KRO
-- enemy_mantaray, which jumps onto its blocker once the wait ends, jumps to
-- the post at once. Set the slot as that step would; the unit's own next
-- step sets the same slot and walks there. A unit already on the move
-- (rally, player order) is left alone: the enemy waits for it anyway.
local function start_slot_walk(U, unit, target)
  if not (U and U.melee_slot_position and U.set_destination) then return end
  local m, p0 = unit.motion, unit.pos
  if type(m) ~= "table" or m.arrived ~= true or type(p0) ~= "table" then return end
  if type(unit.nav_rally) == "table" and unit.nav_rally.new then return end
  if not (unit.soldier and unit.soldier.target_id == target.id) then return end
  -- block_enemy set target_id, so the unit is in the enemy's list and the
  -- game's melee_slot_position returns a slot (nil only for a unit not in it).
  local ok, p = pcall(U.melee_slot_position, unit, target)
  if ok and type(p) == "table" then
    if p.x == p0.x and p.y == p0.y then return end   -- on the slot: stays arrived
    ok = pcall(U.set_destination, unit, p)
  else
    ok = false
  end
  if ok then
    M._guard.slot_walks = M._guard.slot_walks + 1
    -- TASK-656 (Run 2 [SWING_LAG]: the copy's blocker arrived 59-74 ticks
    -- after the host's): a 1 s freeze from the unit's last host anim
    -- (combat_events apply_anim_event) stops its script, so it walks only
    -- when the freeze ends; the enemy copy's y_wait_for_blocker (:2791)
    -- waits that long or the fight ends unswung. As that replay does for a
    -- walking unit (TASK-067), the freeze goes once it is sent to its slot.
    -- (The main_script wrapper clears an expired one at the next resume.)
    if unit._mp_anim_freeze_until ~= nil then
      unit._mp_anim_freeze_until = nil
      M._guard.slot_unfrozen = M._guard.slot_unfrozen + 1
    end
  else
    M._guard.slot_failed = M._guard.slot_failed + 1
  end
end

-- TASK-656 (L22 Run 3 [SWING_LAG]: broodguard 252/302, darter 37/66): an enemy
-- copy's SU.y_wait_for_blocker waits for its own blocker copy, which walks in
-- later than the host's. `ba` = the host's blocker stood at its slot at ht;
-- kept on the copy (bid, k) for combat_events' wait wrap. Stamped only: a body
-- applied before its tick, an old one, a non-1 value or no ba clears it.
M.HOST_ARRIVED_AGE = 60   -- ticks: an older `ba` stamp is not kept
local function note_host_arrived(enemy, blocker, ba, ht, store)
  if M._is_host or not enemy._host_spawned then return end
  local now = store.tick
  if ba == 1 and type(ht) == "number" and ht == math.floor(ht) and type(now) == "number"
      and ht <= now and now - ht <= M.HOST_ARRIVED_AGE then
    enemy._mp_ba_bid, enemy._mp_ba_k = blocker.id, ht
  else
    enemy._mp_ba_bid, enemy._mp_ba_k = nil, nil
  end
end

local function apply_target_body(cmd_data, store)
  if not cmd_data or not store or not store.entities then return end

  M._syncs_received = M._syncs_received + 1

  -- Get U for block_enemy/unblock_target
  local U = get_U()

  -- MERGE new entries into existing cache (don't replace entirely).
  -- Entries persist until host explicitly clears them or the entity no longer exists.
  -- This prevents the cache from being empty between syncs.
  local applied = 0

  -- Clean up stale entries: remove if entity no longer exists
  for eid, tid in pairs(M._target_cache) do
    if not store.entities[eid] then
      M._target_cache[eid] = nil
    elseif tid and not store.entities[tid] then
      M._target_cache[eid] = nil  -- Target entity gone
    end
  end
  for eid, tid in pairs(M._power_cache) do   -- TASK-481 r2
    if not store.entities[eid] or not store.entities[tid] then M._power_cache[eid] = nil end
  end

  -- Tower targets: identified by holder_id
  if cmd_data.t then
    for _, entry in ipairs(cmd_data.t) do
      local tower = util.find_tower_by_holder(store, entry.h)
      if tower and entry.tid then
        M._target_cache[tower.id] = entry.tid
        applied = applied + 1
      end
      if tower and type(entry.pw) == "number" then   -- TASK-481 r3: a host power cast
        M.note_power_cast(tower, entry.pw, entry.pk, cmd_data.ht, store)
      end
    end
  end

  -- Hero targets: identified by template_name (a clone by host id)
  if cmd_data.h then
    for _, entry in ipairs(cmd_data.h) do
      local hero_entity = named_hero(store, entry.t, entry.id, entry.st)
      if hero_entity then
        if entry.tid and entry.tid ~= 0 then
          M._target_cache[hero_entity.id] = entry.tid
          applied = applied + 1

          -- Apply physical blocking for heroes (affects enemy movement)
          local target = store.entities[entry.tid]
          -- S453r3-1: a dead hero (or clone) never becomes a blocker, as on `e`.
          if target and target.enemy and target.health and not target.health.dead
              and live_slot_soldier(hero_entity, store) then
            if hero_entity.soldier and hero_entity.soldier.target_id ~= entry.tid then
              if U and U.block_enemy then
                pcall(function() U.block_enemy(store, hero_entity, target) end)
                start_slot_walk(U, hero_entity, target)
              else
                hero_entity.soldier.target_id = entry.tid
                if target.enemy.blockers then
                  local found = false
                  for _, bid in ipairs(target.enemy.blockers) do
                    if bid == hero_entity.id then found = true; break end
                  end
                  if not found then
                    table.insert(target.enemy.blockers, hero_entity.id)
                  end
                end
              end
            end
          end
        else
          -- Hero has no target on host. W15L (F2, TASK-261 class): let the
          -- enemy copy go too, as the s and r branches do, or it keeps the
          -- hero in its blockers and stands (SU.y_wait_for_blocker) while
          -- the host's walks. A dead hero's own death script releases it.
          M._target_cache[hero_entity.id] = nil
          if live_slot_soldier(hero_entity, store) and hero_entity.soldier
              and hero_entity.soldier.target_id and U and U.unblock_target then
            pcall(function() U.unblock_target(store, hero_entity) end)
          end
        end
      end
    end
  end

  -- Soldier targets: identified by tower holder_id + slot
  if cmd_data.s then
    for _, entry in ipairs(cmd_data.s) do
      local tower_entity = util.find_tower_by_holder(store, entry.h)
      if tower_entity and tower_entity.barrack and tower_entity.barrack.soldiers then
        local soldier = tower_entity.barrack.soldiers[entry.s]
        if live_slot_soldier(soldier, store) and entry.tid == 0 then
          -- TASK-261: the host's soldier has no melee target: let go here
          -- too, as the reinforcement branch does, so no enemy copy keeps
          -- waiting for it (SU.y_wait_for_blocker, kr3 script_utils :2804).
          M._target_cache[soldier.id] = nil
          if soldier.soldier and soldier.soldier.target_id and U and U.unblock_target then
            pcall(function() U.unblock_target(store, soldier) end)
          end
        elseif live_slot_soldier(soldier, store) then
          if entry.tid then
            M._target_cache[soldier.id] = entry.tid
            applied = applied + 1

            -- Apply physical blocking for soldiers
            local target = store.entities[entry.tid]
            if target and target.enemy and target.health and not target.health.dead then
              if soldier.soldier and soldier.soldier.target_id ~= entry.tid then
                if U and U.block_enemy then
                  pcall(function() U.block_enemy(store, soldier, target) end)
                  start_slot_walk(U, soldier, target)
                else
                  soldier.soldier.target_id = entry.tid
                  if target.enemy.blockers then
                    local found = false
                    for _, bid in ipairs(target.enemy.blockers) do
                      if bid == soldier.id then found = true; break end
                    end
                    if not found then
                      table.insert(target.enemy.blockers, soldier.id)
                    end
                  end
                end
              end
            end
          end
        end
      end
    end
  end

  -- Reinforcement targets: identified by entity ID (host-assigned, same on both clients)
  -- ONLY melee targets (soldier.target_id) — ranged is driven by combat events.
  -- Set soldier.target_id + block_enemy so the coroutine walks to the enemy for melee.
  if cmd_data.r then
    -- S493m-1 (TASK-541): the id names a host copy (combat_events'
    -- host_copy_at, TASK-490), never this side's own hero or units, and
    -- only a live one blocks, as on h, s and e. Honest reinforcements are
    -- host spawns.
    local ok, ce = pcall(require, "mod.hooks.combat_events")
    local copy_at = ok and type(ce) == "table" and type(ce.host_copy_at) == "function"
      and ce.host_copy_at or nil
    for _, entry in ipairs(cmd_data.r) do
      local reinf = copy_at and copy_at(store, entry.id) or nil
      if not reinf then
        if type(entry.id) == "number" and store.entities[entry.id] ~= nil then
          M._guard.r_refused = M._guard.r_refused + 1
          log.debug("[HOST_LIMIT] r entry id=%s is not a host copy, dropped", tostring(entry.id))
        end
        goto continue_reinf
      end

      if entry.tid and entry.tid ~= 0 then
        M._target_cache[entry.id] = entry.tid
        applied = applied + 1

        -- Apply physical blocking so soldier_pick_melee_target finds target via blocker_rank
        local target = store.entities[entry.tid]
        if target and target.enemy and target.health and not target.health.dead
            and live_slot_soldier(reinf, store) then
          if reinf.soldier and reinf.soldier.target_id ~= entry.tid then
            if U and U.block_enemy then
              pcall(function() U.block_enemy(store, reinf, target) end)
              start_slot_walk(U, reinf, target)
            else
              reinf.soldier.target_id = entry.tid
              if target.enemy.blockers then
                local found = false
                for _, bid in ipairs(target.enemy.blockers) do
                  if bid == reinf.id then found = true; break end
                end
                if not found then
                  table.insert(target.enemy.blockers, reinf.id)
                end
              end
            end
          end
        end
      else
        -- Host says no melee target — unblock on client so reinforcement idles
        M._target_cache[entry.id] = nil
        if reinf.soldier and reinf.soldier.target_id and U and U.unblock_target then
          pcall(function() U.unblock_target(store, reinf) end)
        end
      end

      ::continue_reinf::
    end
  end

  -- Level guard targets (TASK-116): by post, blocked like barrack soldiers.
  local guards = nil
  local function guard_at(gx, gy)
    if not guard_coord_ok(gx) or not guard_coord_ok(gy) then return nil end
    guards = guards or live_guards(store)
    return guards[guard_key(gx, gy)]
  end
  if type(cmd_data.g) == "table" then
    local t = M._guard
    for _, entry in ipairs(cmd_data.g) do
      local guard = type(entry) == "table" and guard_at(entry.gx, entry.gy) or nil
      if guard and guard_tid_ok(entry.tid) then
        local tid = entry.tid
        t.entries = t.entries + 1
        local target = store.entities[tid]
        if target and type(target.enemy) == "table" and type(target.enemy.blockers) == "table"
            and target.health and not target.health.dead then
          -- Cached only once the target is checked to be a live enemy
          -- (security S116-1): anything else never reaches the guard.
          M._target_cache[guard.id] = tid
          applied = applied + 1
          if guard.soldier.target_id ~= tid and U and U.block_enemy then
            pcall(function() U.block_enemy(store, guard, target) end)
            if guard.soldier.target_id == tid
                and count_pair(t, t.applied_pairs, guard_key(entry.gx, entry.gy) .. ":" .. tid) then
              t.applied = t.applied + 1
              if M.GUARD_LOG_AT[t.applied] then
                log.info("[GUARD_SYNC] client guard blocks applied so far=%d", t.applied)
              end
            end
          end
        elseif M._target_cache[guard.id] ~= nil then
          -- The host's target for it is not an enemy here: drop the old one.
          M._target_cache[guard.id] = nil
        end
      else
        t.unresolved = t.unresolved + 1
      end
    end
  end

  -- Enemy blocker sync: ensure enemies fight the same defender as on host
  if cmd_data.e then
    -- W15L-06: a summon, reinforcement or tower unit blocker comes by host id
    -- (bid with no bt); only a host copy counts (S493m-1), as on r.
    local ok_ce, ce_mod = pcall(require, "mod.hooks.combat_events")
    local e_copy_at = ok_ce and type(ce_mod) == "table"
      and type(ce_mod.host_copy_at) == "function" and ce_mod.host_copy_at or nil
    for _, entry in ipairs(cmd_data.e) do
      local enemy = store.entities[entry.eid]
      if enemy and enemy.enemy and enemy.enemy.blockers and not enemy.pending_removal then
        local blocker = nil
        if entry.bt then
          -- Blocker is a hero — find by template (a clone by host id)
          blocker = named_hero(store, entry.bt, entry.bid, entry.bst)
        elseif entry.bh and entry.bs then
          -- Blocker is a soldier — find by tower holder_id + slot
          local tower = util.find_tower_by_holder(store, entry.bh)
          if tower and tower.barrack and tower.barrack.soldiers then
            local s = tower.barrack.soldiers[entry.bs]
            if live_slot_soldier(s, store) then blocker = s end
          end
        elseif entry.bgx ~= nil then
          -- Blocker is a level guard (TASK-116) — find by post
          blocker = guard_at(entry.bgx, entry.bgy)
        elseif entry.bid ~= nil then
          -- W15L-06: a host summon/reinforcement/tower unit by host id
          blocker = e_copy_at and e_copy_at(store, entry.bid) or nil
        end
        -- S261-1: every kind (a dead hero too) is in the store and alive.
        if not live_slot_soldier(blocker, store) then blocker = nil end
        local blocked_here = false

        if blocker and blocker.id and blocker.soldier and U and U.block_enemy
            and enemy.health and not enemy.health.dead
            and blocker.soldier.target_id ~= enemy.id then
          -- TASK-261: block as the game does (kr1 all/utils.lua:1017-1027):
          -- the blocker leaves its old enemy and its target_id is this one.
          -- A raw insert left a soldier walking elsewhere in this copy's
          -- list, so the copy waited for it in SU.y_wait_for_blocker.
          local blockers = enemy.enemy.blockers
          for i = #blockers, 1, -1 do
            if blockers[i] == blocker.id then table.remove(blockers, i) end
          end
          pcall(function() U.block_enemy(store, blocker, enemy) end)
          blocked_here = true
        end
        if blocker and blocker.id and blocker.soldier
            and blocker.soldier.target_id == enemy.id then
          -- Move this blocker to position 1 (primary defender)
          local blockers = enemy.enemy.blockers
          local current_pos = nil
          for i, bid in ipairs(blockers) do
            if bid == blocker.id then current_pos = i; break end
          end
          if current_pos and current_pos ~= 1 then
            table.remove(blockers, current_pos)
            table.insert(blockers, 1, blocker.id)
          elseif not current_pos then
            table.insert(blockers, 1, blocker.id)
          end
          -- After the move to position 1: the slot follows the rank.
          if blocked_here then start_slot_walk(U, blocker, enemy) end
          note_host_arrived(enemy, blocker, entry.ba, cmd_data.ht, store)
        end
      end
    end
  end

  -- Tower-owned units that pick their own targets (TASK-413b).
  if type(cmd_data.p) == "table" then
    local ok, n = pcall(M.apply_owned_targets, cmd_data.p, store)
    if ok then applied = applied + n end
  end
  if type(cmd_data.oc) == "table" and not M._is_host then   -- TASK-695
    local ok, n = pcall(M.apply_owned_chases, cmd_data.oc, store, cmd_data.ht)
    if ok then applied = applied + n end
  end

  -- Log periodically (every 20th sync to avoid spam)
  if M._syncs_received <= 5 or M._syncs_received % 20 == 0 then
    log.info("Applied target_sync #%d: %d entries cached, hits=%d misses=%d",
      M._syncs_received, applied, M._cache_hits, M._cache_misses)
  end
end

-- The fields apply_target_body reads from each array's entries. The order is
-- who keeps MAX_HELD_BODY_ENTRIES first: oc, an event list the next body
-- doesn't repeat, goes ahead of the latest-wins e and p (TASK-695 r2).
local HELD_BODY_FIELDS = {
  {"t", {"h", "tid", "pw", "pk"}},   -- pw: TASK-481 r2; pk: r3
  {"h", {"t", "id", "st", "tid"}},   -- id: a clone's host id (TASK-453 r3); st: TASK-469
  {"s", {"h", "s", "tid"}},
  {"r", {"id", "tid"}},
  {"g", {"gx", "gy", "tid"}},
  {"oc", {"h", "t", "n", "tid", "k"}},   -- TASK-695
  {"e", {"eid", "bt", "bid", "bst", "bh", "bs", "bgx", "bgy", "ba"}},
  {"p", {"h", "t", "n", "tid"}},   -- TASK-413b
}

local function held_scalar(v)
  if type(v) == "number" then return v end
  if type(v) == "string" and #v <= M.HELD_STRING_MAX then return v end
  return nil
end

-- The copy of a target_sync body that the hold keeps (security S127-1): only
-- the arrays and scalar fields apply_target_body reads, never the decoded table
-- and whatever else the peer put in it. `ht` is copied as is (hold_targets
-- checks it and holds only a whole number).
local function held_body(cmd_data)
  local body = {ht = cmd_data.ht}
  local left = M.MAX_HELD_BODY_ENTRIES
  for _, spec in ipairs(HELD_BODY_FIELDS) do
    local src = cmd_data[spec[1]]
    if type(src) == "table" then
      local out = {}
      for _, entry in ipairs(src) do
        if left <= 0 then break end
        if type(entry) == "table" then
          local e = {}
          for _, f in ipairs(spec[2]) do e[f] = held_scalar(entry[f]) end
          out[#out + 1] = e
          left = left - 1
        end
      end
      body[spec[1]] = out
    end
  end
  return body
end

-- CLIENT (TASK-127): a target_sync body carries `ht`, the host tick its scan
-- read soldier.target_id at (host_authority.scan_all_targets). Applied on
-- arrival, it reached the client a whole host lead early (~490 ticks in the
-- session 12 vm run), when the client's copy of the named enemy was still that
-- far back up the path: block_enemy sent the hero copy there and stopped the
-- enemy where it stood. host_authority.hold_targets applies the body right
-- after the client's own do_tick(ht), so copies block where the host's did.
-- Unstamped bodies, bad stamps, a full hold and no host_authority all fall
-- back to applying it now, as before.
-- TASK-543: a body's unblocks are the host's word ([UNBLOCK] count).
function M.apply_body_word(cmd_data, store)
  M._host_word = true
  local ok, err = pcall(apply_target_body, cmd_data, store)
  M._host_word = false
  if not ok then error(err, 0) end
end

function M.apply_target_data(cmd_data, store)
  if not cmd_data or not store or not store.entities then return end
  if not M._is_host and cmd_data.ht ~= nil then
    local ha = package.loaded["mod.net.host_authority"]
    if type(ha) == "table" and type(ha.hold_targets) == "function" then
      local ok, held = pcall(function()
        return ha.hold_targets(held_body(cmd_data), store, M.apply_body_word)
      end)
      if ok and held then return end
      if not ok then
        M._hold_failed = M._hold_failed + 1
        if M._hold_failed <= 3 then   -- not per packet: info/error lines reach the peer
          log.error("[TARGET_TICK] hold failed, applied now: %s", tostring(held))
        end
      end
    end
  end
  M.apply_body_word(cmd_data, store)
end

--------------------------------------------------------------------------------
-- Init / Update / Reset
--------------------------------------------------------------------------------

function M.init(lockstep_ref)
  M._lockstep = lockstep_ref
  M._is_host = lockstep_ref and lockstep_ref.is_host or false
  M._mp_active = lockstep_ref and lockstep_ref.lobby_ready or false
  M._target_cache = {}
  M._power_targets, M._power_cache = {}, {}   -- TASK-481 r2
  M._hooks_installed = false
  M._cache_hits = 0
  M._cache_misses = 0
  M._syncs_received = 0
  M._last_sync_time = 0
  M._saw_sent = 0   -- [SAW] counts (TASK-090): level entry only, not in reset()
  M._saw_failed = 0
  M._rng_failed = 0
  M._pick_failed = 0
  M._hold_failed = 0
  M._crystal_failed = 0
  M._tower_rule = {role = 0, d4 = 0}   -- [TOWER_BUFF] counts (TASK-298b), level entry
  -- [GUARD_SYNC] counts (TASK-116): the last level's line if it had none,
  -- then a fresh count; level entry only, not in reset() (a host start_battle).
  pcall(log_guard_tally, "level entry")
  M._guard = new_guard_tally()
  pcall(register_guard_signals)
  log.info("Initialized (is_host=%s, active=%s)", tostring(M._is_host), tostring(M._mp_active))
end

function M.update()
  if not M._lockstep then return end

  -- Update state from lockstep
  M._is_host = M._lockstep.is_host or false
  M._mp_active = M._lockstep.lobby_ready or false

  if not M._mp_active then return end

  -- Host: clean up stale persistent targets (target entity dead or removed)
  if M._is_host and M._lockstep.store and M._lockstep.store.entities then
    local entities = M._lockstep.store.entities
    for eid, tid in pairs(M._persistent_targets) do
      if not entities[eid] then
        M._persistent_targets[eid] = nil  -- Attacker removed
      elseif tid then
        local target = entities[tid]
        if not target or (target.health and target.health.dead) then
          M._persistent_targets[eid] = nil  -- Target dead/removed
        end
      end
    end
  end

  -- Hook script system if not yet done
  if not M._system_hooked and M._lockstep.simulation then
    pcall(M.hook_script_system, M._lockstep.simulation)
  end

  -- Install targeting hooks if not yet done
  if not M._hooks_installed and M._system_hooked then
    local pcall_ok, result
    if M._is_host then
      pcall_ok, result = pcall(install_host_hooks)
    else
      pcall_ok, result = pcall(install_client_hooks)
    end
    if pcall_ok and result then
      M._hooks_installed = true
    elseif not pcall_ok then
      log.error("Failed to install targeting hooks: %s", tostring(result))
    end
  end
end

function M.reset()
  log.info("Resetting target_sync...")

  -- Remove targeting hooks
  pcall(remove_targeting_hooks)

  -- Unhook script system
  if M._system_hooked and M._lockstep and M._lockstep.simulation then
    pcall(M.unhook_script_system, M._lockstep.simulation)
  end

  -- Clear state
  M._target_cache = {}
  M._persistent_targets = {}
  M._power_targets, M._power_cache = {}, {}   -- TASK-481 r2
  M._guard.chase_q, M._guard.chase_out = {}, {}   -- TASK-695
  M._hooks_installed = false
  M._system_hooked = false
  M._original_system_update = nil
  M._cache_hits = 0
  M._cache_misses = 0
  M._syncs_received = 0
  M._last_sync_time = 0

  rawset(_G, "_mp_current_script_entity", nil)
  log.info("Reset complete")
end

return M
