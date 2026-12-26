-- hooks/target_sync.lua — Host-authoritative targeting system
--
-- HOST:   targeting functions (U.find_*) run normally; hooks record each
--         entity's pick and host_authority sends them to clients.
-- CLIENT: the same functions return the host's cached target, with no local
--         fallback (nil until the next sync).
-- The main_script wrapper sets _mp_current_script_entity around each resume so
-- the hooks know which entity is calling.

local M = {}

local log = require("mod.logger").get("TARGET_SYNC")
local util = require("mod.util")

M.TARGET_SYNC_INTERVAL = 0.05  -- 50ms sync interval (20 times/sec)
-- Caps for a held (rebuilt) target_sync body; honest bodies stay far below.
M.MAX_HELD_BODY_ENTRIES = 256
M.HELD_STRING_MAX = 64

M._lockstep = nil
M._is_host = false
M._mp_active = false

M._hooks_installed = false
M._system_hooked = false
M._original_system_update = nil  -- original main_script:on_update
M._script_ts = nil               -- store.tick_ts of this main_script pass

-- Client-side target cache: {[local_entity_id] = target_entity_id}
M._target_cache = {}

-- Host: unlike _mp_last_target (per call), persists across coroutine yields
-- until the target dies or the entity is destroyed.
M._persistent_targets = {}

-- An OWN_EFFECT tower's power pick, kept apart from its main attack target.
-- Host: {[tower id] = target id}, sent as `pw`. Client: host casts the copy
-- has not cast yet.
M._power_targets = {}
M._power_cache = {}
-- The copy casts at most once per this share of its cooldown, and its
-- cooldown is opened this far past due.
M.POWER_CAST_MIN_SHARE = 0.5
M.POWER_OPEN_S = 1.0

M._cache_hits = 0
M._cache_misses = 0
M._syncs_received = 0
M._last_sync_time = 0

-- Bullets that pick their next enemy themselves after each hit. The host sends
-- each bounce as one more proj; the client copy has its bounce cap zeroed.
-- The value is the field holding the bullet's bounce cap.
M.BOUNCE_BULLETS = { hacksaw_sawblade = "bounces_max", shield_elves_denas = "max_rebounds" }
-- The sawblade's blood line reads target.unit with no nil check; the target is
-- nil once removed mid-flight or when no flight step ran.
M.BLOOD_GUARD = { hacksaw_sawblade = true }
-- Bounce count line at info for the first bounces of a level, then at these counts.
M.SAW_LOG_FIRST = 16
M.SAW_LOG_AT = { [100] = true, [1000] = true, [10000] = true }
-- Enemies whose stand re-aims with U.find_soldiers_in_range; the pick rides
-- their ranged hold.
M.RNG_AIM_LOOPS = { enemy_sniper = true }
M._saw_sent = 0
M._saw_failed = 0
M._rng_failed = 0   -- ranged hold calls that threw; cleared in init only
M._hold_failed = 0  -- target_sync hold calls that threw; cleared in init only

-- CLIENT: one step of a hero's host dash for an entity whose script is held or
-- just let go. Any failure ends the dash, never the game tick.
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

-- CLIENT: a script runs while combat_events holds its attacks; counted there.
local function note_held_resume()
  local ok, ce = pcall(require, "mod.hooks.combat_events")
  if ok and type(ce) == "table" and type(ce.note_held_resume) == "function" then
    pcall(ce.note_held_resume)
  end
end

-- CLIENT: combat_events' copy-kill bracket; a failure only skips it, and the
-- death gate still holds the copy.
local function copy_kill_call(name, store)
  local ok, ce = pcall(require, "mod.hooks.combat_events")
  if ok and type(ce) == "table" and type(ce[name]) == "function" then
    pcall(ce[name], store)
  end
end

-- Calls a combat_events per-entity hook around a resume; true means skip the
-- resume this pass. A failure skips nothing.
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

-- The first resume has no flight step when the blade starts within one step
-- of `to`; later resumes read the target the last step stored.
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

-- A pending rally ends a barracks soldier's anim freeze so it marches at the
-- rally tick, as on the host. Heroes and host-spawned units keep the freeze.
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

  M._original_system_update = main_script_sys.on_update

  local E_ref
  pcall(function()
    E_ref = package.loaded["entity_db"] or rawget(_G, "E")
  end)

  if not E_ref or not E_ref.filter_iter then
    log.error("Could not get entity_db for filter_iter")
    return
  end

  -- Same loop as the game's main_script on_update, plus entity tracking.
  main_script_sys.on_update = function(self, dt, ts, store)
    -- HOST: snapshot HP before scripts run so heals by script/modifiers are
    -- caught (main_script runs before the health system).
    if M._is_host and M._mp_active and store and store.entities then
      pcall(function()
        local ce = require("mod.hooks.combat_events")
        ce.snapshot_hp(store)
      end)
    end
    M._script_ts = store and store.tick_ts   -- attack holds
    -- CLIENT: client scripts never kill host copies. The bracket opens at the
    -- level system; here only if that wrapper is missing.
    local kill_guard = not M._is_host and M._mp_active and store and store.entities
    if kill_guard then copy_kill_call("copy_kill_open", store) end
    -- CLIENT: snapshot playback drives some host copies by tick.
    local snap_drive = nil
    if not M._is_host and M._mp_active then
      local ha = package.loaded["mod.net.host_authority"]
      snap_drive = type(ha) == "table" and ha.snapshot_drive or nil
    end
    -- CLIENT: hero copies' selfdestruct verdicts.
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
          -- CLIENT: skip the resume while a host combat anim plays, or the script
          -- would override it with "idle" at once.
          if e._mp_anim_freeze_until and store.tick_ts and store.tick_ts < e._mp_anim_freeze_until
              and not M.rally_unfreeze(e) then
            if e._mp_dash then dash_tick(e, store, true) end
            goto continue_main_script
          end
          e._mp_anim_freeze_until = nil
          if e._mp_dash then dash_tick(e, store, false) end
          if e._mp_attack_hold_until and store.tick_ts
              and store.tick_ts < e._mp_attack_hold_until then
            note_held_resume()
          end

          -- A hero copy's teleport held off for the host's form.
          if e._mp_form_tp then hero_revive_call("form_tp_before", e, store) end
          local was_dead = e.hero and type(e.health) == "table" and e.health.dead
          if e.hero and hero_revive_call("hero_revive_before", e, store) then
            goto continue_main_script
          end
          -- A dead copy's selfdestruct waits for the host's verdict.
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
          -- Swing-lag fight ticks (both sides); a copy's own parry roll muted
          -- (client, once per entity).
          local lag = e.enemy and M._mp_active
          if lag then hero_revive_call("swing_lag_before", e, store) end
          if e.dodge and not e._mp_parry_seen and M._mp_active then
            hero_revive_call("parry_mute", e, store)
          end

          rawset(_G, "_mp_current_script_entity", e)

          local success, err = coroutine.resume(s.co, e, store, s)

          rawset(_G, "_mp_current_script_entity", nil)
          if e._mp_own_chase then M.note_owned_chase(e) end
          if was_dead then hero_revive_call("hero_revive_after", e, store) end
          if sdc then pcall(sdc.selfdestruct_after, e) end
          if blinks then hero_revive_call("blink_after", e, store) end
          if picks then hero_revive_call("pick_after", e, store) end
          if lag then hero_revive_call("swing_lag_after", e, store) end

          if coroutine.status(s.co) == "dead" or err ~= nil then
            if err ~= nil then
              pcall(function()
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

-- visual_mirror pick copies. Host: each finder result is sent (host_pick).
-- Client: the copy's finder takes the host's pick (pick_take may yield inside
-- the copy's coroutine, which LuaJIT allows across pcall).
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

-- HOST: one proj per bounce, from the blade to the hit point of the enemy the
-- finder just picked. Sends only; the finder result is unchanged.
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

-- Tower buffs whose filter only exempts their own game's shoot-and-summon
-- tower by name: a tower with barrack AND attacks is judged as if it had no
-- barrack, so every game's such tower counts.
M.ROLE_RULE_MODS = {mod_denas_tower = true, mod_phoenix_flaming_path = true}
-- mod_denas_tower.insert multiplies attacks.list[1].cooldown with no nil test;
-- towers without a number cooldown (KRO pixie) would throw.
M.COOLDOWN_GUARD_MODS = {mod_denas_tower = true}
M._tower_rule = {role = 0, d4 = 0}   -- picks per level (M.init)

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

function M.host_find_towers_in_range(orig)
  return function(entities, origin, attack, filter_func, ...)
    local mod = type(attack) == "table" and attack.mod or nil
    if mod ~= nil and (M.ROLE_RULE_MODS[mod] or M.COOLDOWN_GUARD_MODS[mod]) then
      filter_func = M.tower_buff_filter(mod, filter_func)
    end
    return orig(entities, origin, attack, filter_func, ...)
  end
end

-- KRO arcane crystal: the host rolls the effect once when it admits the tap
-- and the tap carries that index; a crystal's own U.random_table_idx call
-- returns it on both sides instead of rolling locally.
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

-- Both sides; restored with the rest.
local function install_crystal_roll(U)
  if type(U.random_table_idx) ~= "function" then return end
  U._mp_orig_random_table_idx = U.random_table_idx
  U.random_table_idx = M.crystal_roll(U._mp_orig_random_table_idx)
end

local function install_host_hooks()
  local U = get_U()
  if not U then
    log.error("Cannot find U (utils) module for host hooks")
    return false
  end

  -- Originals live on U itself so they survive a module reload
  if U._mp_orig_find_foremost_enemy then
    log.info("Host hooks already installed (originals found on U table)")
    return true
  end

  U._mp_orig_find_foremost_enemy = U.find_foremost_enemy
  U._mp_orig_find_nearest_enemy = U.find_nearest_enemy
  U._mp_orig_find_random_enemy = U.find_random_enemy
  U._mp_orig_find_first_target = U.find_first_target
  U._mp_orig_find_nearest_soldier = U.find_nearest_soldier
  U._mp_orig_find_random_target = U.find_random_target
  U._mp_orig_find_enemies_in_range = U.find_enemies_in_range
  U._mp_orig_find_soldiers_in_range = U.find_soldiers_in_range
  U._mp_orig_find_towers_in_range = U.find_towers_in_range
  U._mp_orig_find_enemies_in_paths = U.find_enemies_in_paths
  U._mp_orig_find_targets_in_range = U.find_targets_in_range
  U._mp_orig_find_paths_with_enemies = U.find_paths_with_enemies

  -- persistent_targets is only updated on a hit, never cleared to nil, so the
  -- target stays cached through cooldowns; stale cleanup drops dead ones.
  U.find_foremost_enemy = function(entities, origin, ...)
    local result, all_enemies, pred_pos = U._mp_orig_find_foremost_enemy(entities, origin, ...)
    local caller = rawget(_G, "_mp_current_script_entity")
    if caller then
      caller._mp_last_target = result and result.id or nil
      if result then
        M._persistent_targets[caller.id] = result.id
        M.mark_owned_chase(caller)
        local flags, bans = select(4, ...)
        if M.own_power_tower(caller, flags, bans) then
          M._power_targets[caller.id] = result.id
          local st = M._lockstep and M._lockstep.store
          M._guard.pw_k[caller.id] = st and st.tick or nil   -- its cast tick
          M._guard.pw_casts = M._guard.pw_casts + 1
        end
      end
    end
    return result, all_enemies, pred_pos
  end

  U.find_nearest_enemy = function(entities, origin, ...)
    local result, all_enemies = U._mp_orig_find_nearest_enemy(entities, origin, ...)
    local caller = rawget(_G, "_mp_current_script_entity")
    if caller then
      caller._mp_last_target = result and result.id or nil
      if result then
        M._persistent_targets[caller.id] = result.id
        M.note_owned_pick(caller, result)
        if caller._mp_vm_pick then
          vm_pick("host_pick", caller, result, M._lockstep and M._lockstep.store)
        end
      end
    end
    return result, all_enemies
  end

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

  -- pairs() order differs per machine, so this result must come from the host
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

  -- find_nearest_soldier's only caller is a ranged enemy deciding whether to
  -- stop and shoot; its result goes to the client as a ranged hold.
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
  -- find_nearest_soldier calls U.find_soldiers_in_range internally; no aim-loop
  -- pick then. The flag is reset on a throw too, then the error is re-raised.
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

  -- An RNG_AIM_LOOPS enemy re-aims inside its stand with this finder and
  -- shoots the first of its own sort (unmarked soldiers first); that soldier
  -- goes as its ranged hold, and none clears it.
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

  U.find_towers_in_range = M.host_find_towers_in_range(U._mp_orig_find_towers_in_range)
  install_crystal_roll(U)

  -- Other AoE finders run unwrapped on the host; combat events carry results.

  log.info("Host targeting hooks installed (capturing results, %d functions saved)",
    12)  -- 6 single-target + 6 multi-target
  return true
end

-- True when the ask's flags and bans match one of the caller's secondary
-- attacks and not its main attack (list[1]).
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

-- An OWN_EFFECT tower's power ask; its copy uses the host's pick for that ask
-- (`pw`), not the main attack's cached target.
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

-- CLIENT: one host power cast (`pw` pick, `pk` host cast tick, `ht` body
-- stamp). The copy's own cooldown lags the host's forever, so a new cast opens
-- the copy's power cooldown at once, unless it cast within
-- POWER_CAST_MIN_SHARE of its cooldown (guards against a spamming host).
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

-- HOST: tick of tower `id`'s last power cast this level, or nil. Sent as `pk`.
function M.power_cast_tick(id)
  return M._guard.pw_k[id]
end

-- CLIENT: the copy's power ask returns the due host pick once, with no finder
-- rules of its own (a pick dead here still names where the host's cast went).
function M.take_power_pick(caller, entities)
  local id = M._power_cache[caller.id]
  if id == nil then return nil end
  M._power_cache[caller.id] = nil
  local e = type(entities) == "table" and entities[id] or nil
  if type(e) ~= "table" or type(e.pos) ~= "table" or type(e.enemy) ~= "table"
      or type(e.nav_path) ~= "table" then   -- its script reads nav_path
    M._guard.pw_gone = M._guard.pw_gone + 1
    return nil
  end
  M._guard.pw_cast = M._guard.pw_cast + 1
  return e
end

-- CLIENT: a tower copy may not shoot the cached target where the game's own
-- finder would skip it (dead, vis flags/bans, the attack's filter, outside the
-- range ellipse). OWN_EFFECT towers are exempt except for their power ask.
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

-- CLIENT, while visual_mirror mirrors the host's twisters: true for the
-- archmage's twister ask and for any ask of a twister itself.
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

-- Is the finder's caller the game's y_enemy_walk_until_blocked? A live script
-- can hold an older load of script_utils (E:load re-requires it), so the walk
-- loop is also matched by chunk source and first line.
-- Returns walk, how: "miss" (only source and line matched) or "other" (a
-- script_utils chunk, no match); else nil.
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
  -- kept is nil until try_hook_dodge_walk wraps a re-required SU; no table
  -- per call on this per-tick path.
  if walk_ref_match(kept, src, line) or walk_ref_match(entry, src, line) then
    return true, "miss"
  end
  if src:sub(-#"script_utils.lua") == "script_utils.lua" then return false, "other" end
  return false
end

-- The autotest sim_split profiler wraps U.find_* over these hooks; skip its
-- wrapper frames (keys of U[REG_KEY]) to reach the real caller.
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

-- CLIENT: the hold's soldier is missing here while the host's copy stands, and
-- a nil would end the copy's stand. Return a dead stand-in facing the held
-- soldier (or along its flip); the attack ts is set just inside the cooldown
-- so the aim loop waits and re-aims next tick without ever shooting it.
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

-- CLIENT: counts U.unblock_target calls that leave a host copy with no
-- blocker, split by host word vs own script. The call itself is unchanged.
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

-- Why this side let a host copy go, read before the game's call:
-- host | dead | stun | invalid (copy dead or bans F_BLOCK) | own.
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

-- Debug lines never reach the log file, so the first non-host releases of a
-- level log at info; boss releases have their own info budget.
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

  if U._mp_orig_find_foremost_enemy then
    log.info("Client hooks already installed (originals found on U table)")
    return true
  end

  U._mp_orig_find_foremost_enemy = U.find_foremost_enemy
  U._mp_orig_find_nearest_enemy = U.find_nearest_enemy
  U._mp_orig_find_random_enemy = U.find_random_enemy
  U._mp_orig_find_first_target = U.find_first_target
  U._mp_orig_find_nearest_soldier = U.find_nearest_soldier
  U._mp_orig_find_random_target = U.find_random_target
  U._mp_orig_find_enemies_in_range = U.find_enemies_in_range
  U._mp_orig_find_soldiers_in_range = U.find_soldiers_in_range
  U._mp_orig_find_towers_in_range = U.find_towers_in_range
  U._mp_orig_find_enemies_in_paths = U.find_enemies_in_paths
  U._mp_orig_find_targets_in_range = U.find_targets_in_range
  U._mp_orig_find_paths_with_enemies = U.find_paths_with_enemies
  install_crystal_roll(U)
  M.install_unblock_count(U)

  -- Return the cached target even if dead: nil makes scripts fall through to
  -- walk/patrol, while a dead target is harmless until the next sync. The
  -- optional range check keeps melee paths from walking toward far targets.
  local function get_cached_target(entities, origin, max_range)
    local caller = rawget(_G, "_mp_current_script_entity")
    if not caller then return nil end

    -- Reinforcements never pick targets here; host combat events drive them.
    if caller.reinforcement or caller._mp_is_reinforcement then
      return nil
    end

    -- No own attack over a playing host anim; the rest of the script runs.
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
      return nil
    end
    if origin and max_range and target.pos then
      local dx = target.pos.x - origin.x
      local dy = target.pos.y - origin.y
      if (dx * dx + dy * dy) > (max_range * max_range) then
        return nil
      end
    end
    M._cache_hits = M._cache_hits + 1
    return target
  end

  U.find_foremost_enemy = function(entities, origin, min_range, max_range, pred, flags,
      bans, filter_func, ...)
    if M.cast_muted(rawget(_G, "_mp_current_script_entity"), flags, bans, filter_func) then
      return nil   -- the host's twister comes as a mirrored path copy
    end
    local caller = rawget(_G, "_mp_current_script_entity")
    if type(caller) == "table" and M.OWNED_EVENT_TEMPLATES[caller.template_name] then
      -- The host's next chase start, even if dead or out of range here.
      local ent = M.pop_owned_chase(caller, entities)
      if not ent then return nil end
      M.mark_owned_chase(caller)
      return ent, {ent}, ent.pos
    end
    if M.own_power_tower(caller, flags, bans) then   -- a host cast, once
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
      return nil
    end
    if target then
      M.mark_owned_chase(rawget(_G, "_mp_current_script_entity"))
      return target, {target}, target.pos
    end
    return nil
  end

  U.find_nearest_enemy = function(entities, origin, min_range, max_range, flags, bans,
      filter_func)
    local caller = rawget(_G, "_mp_current_script_entity")
    if type(caller) == "table" and caller._mp_vm_hid ~= nil then
      local t = vm_pick("pick_take", caller, entities, filter_func)
      if t then return t, {t} end
      return nil
    end
    local target = get_cached_target(entities, origin, max_range)
    if target then
      M.note_owned_pick(rawget(_G, "_mp_current_script_entity"), target)
      return target, {target}
    end
    return nil
  end

  U.find_random_enemy = function(entities, origin, min_range, max_range, flags, bans,
      filter_func)
    local caller = rawget(_G, "_mp_current_script_entity")
    if type(caller) == "table" and caller._mp_vm_hid ~= nil then
      return vm_pick("pick_take", caller, entities, filter_func)
    end
    local target = get_cached_target(entities, origin, max_range)
    return target
  end

  U.find_first_target = function(entities, origin, ...)
    local target = get_cached_target(entities)
    return target
  end

  -- Only the soldier the host says this enemy stops to shoot, and only while
  -- it passes the game's range test here; never a local search.
  U.find_nearest_soldier = function(entities, origin, min_range, max_range, flags, bans)
    local caller = rawget(_G, "_mp_current_script_entity")
    if type(caller) ~= "table" or caller._mp_rng == nil then return nil end
    local rf = {origin = origin, min_range = min_range, max_range = max_range, flags = flags,
      bans = bans}
    local walk, how = M.rng_walk_caller(M.finder_caller_info(U, 2))
    local ok, target = pcall(function()
      local ce = require("mod.hooks.combat_events")
      if how then
        local key, t = how == "miss" and "rng_walk_miss" or "rng_walk_other", ce._tally
        t[key] = (t[key] or 0) + 1
      end
      local t = ce.ranged_hold_target(caller, entities, rf, walk)
      if t == ce.RNG_STAND and M.RNG_AIM_LOOPS[caller.template_name] then
        return M.rng_aim_stand(caller, ce)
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

  U.find_random_target = function(...)
    return nil
  end

  -- AoE finders return nil on the client so abilities never fire locally
  -- (no duplicate modifiers, XP drift or double damage); combat events carry
  -- the host's results.

  -- An armed charger copy's gate call gets an empty list once, so it charges
  -- at the host's tick.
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

  -- An RNG_AIM_LOOPS enemy's aim loop gets its ranged hold's soldier as a
  -- list of one.
  U.find_soldiers_in_range = function(entities, origin, min_range, max_range, flags, bans)
    local caller = rawget(_G, "_mp_current_script_entity")
    if type(caller) ~= "table" or caller._mp_rng == nil or not caller.enemy
        or not M.RNG_AIM_LOOPS[caller.template_name] then
      return nil
    end
    local rf = {origin = origin, min_range = min_range, max_range = max_range, flags = flags,
      bans = bans}
    local ok, target = pcall(function()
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

  U.find_towers_in_range = function(...)
    return nil
  end

  U.find_enemies_in_paths = function(...)
    return nil
  end

  U.find_targets_in_range = function(...)
    return nil
  end

  U.find_paths_with_enemies = function(...)
    return nil
  end

  log.info("Client targeting hooks installed (ALL %d functions hooked, host-only)", 12)
  return true
end

local function remove_targeting_hooks()
  local U = get_U()
  if not U then return end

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

-- Level guards are placed by level data on both machines with no tower and
-- never respawn, so a guard is named by its post (nav_rally.center) across
-- machines, never by id. The host sends `g` {gx, gy, tid} and bgx/bgy in `e`.

M.LEVEL_GUARDS = { soldier_s6_imperial_guard = true }
M.MAX_GUARD_COORD = 4096      -- KR1 maps are 1024 x 768 (level06 posts 290..740)
M.MAX_GUARD_TID = 2147483647
M.GUARD_PAIRS_MAX = 20000     -- distinct guard/enemy pairs kept per level
M.GUARD_LOG_AT = { [1] = true, [10] = true, [100] = true }

local function new_guard_tally()
  return {sent = 0, sent_pairs = {}, sent_entries = 0, applied = 0, applied_pairs = {},
    entries = 0, unresolved = 0, over = 0, logged = false,
    picks = {}, pick_keys = 0, pick_n = 0,   -- owned-unit picks
    slot_walks = 0, slot_failed = 0,   -- start_slot_walk
    slot_unfrozen = 0,   -- walks that cleared an anim freeze
    -- host chase starts out (oc), client queues per unit
    chase_out = {}, chase_q = {}, chase_top = nil, chase_dropped = 0, chase_overflow = 0,
    chase_refused = 0,
    r_refused = 0,   -- `r` entries not naming a host copy
    freed_host = 0, freed_own = 0,   -- host copies let go here
    freed_why = {dead = 0, stun = 0, invalid = 0, own = 0},   -- freed_own by reason
    freed_lines = 0,   -- release lines this level
    boss_lines = 0,   -- boss copy release lines this level
    -- Power casts. Host: pw_k {[tower id] = cast tick}. Client: pw_seen
    -- {[local tower id] = newest cast tick taken} plus counters.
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
  if t.pick_n + t.chase_dropped + t.chase_overflow + t.chase_refused > 0 then
    log.info("[OWNED_TARGET] %s level end (%s): unit picks=%d keys=%d dropped=%d "
      .. "overflow=%d refused=%d", M._is_host and "host" or "client", tostring(reason),
      t.pick_n, t.pick_keys, t.chase_dropped, t.chase_overflow, t.chase_refused)
  end
  if t.slot_walks + t.slot_failed > 0 then
    log.info("[SLOT_WALK] client level end (%s): blockers sent to their slot=%d failed=%d "
      .. "unfrozen=%d", tostring(reason), t.slot_walks, t.slot_failed, t.slot_unfrozen)
  end
  if t.pw_casts + t.pw_new + t.pw_bad > 0 then
    log.info("[POWER_PICK] %s level end (%s): host casts=%d taken=%d cast=%d gone=%d "
      .. "soon=%d refused=%d", M._is_host and "host" or "client", tostring(reason),
      t.pw_casts, t.pw_new, t.pw_cast, t.pw_gone, t.pw_soon, t.pw_bad)
  end
  if t.r_refused > 0 then
    log.info("[HOST_LIMIT] client level end (%s): reinforcement targets not on a host copy=%d",
      tostring(reason), t.r_refused)
  end
  if t.freed_host + t.freed_own > 0 then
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
  -- game:restart keeps the store and never reaches M.init.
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

-- A barrack slot can hold a dead soldier's body until it is removed; it must
-- never become an enemy's blocker.
local function live_slot_soldier(s, store)
  return type(s) == "table" and s.id ~= nil and store.entities[s.id] == s
    and not (s.health and s.health.dead)
end

-- The hero copy a host entry names. Clones share a template, so they go by
-- host id (kept by the copy); other heroes go by template. st == 1 names a
-- stage hero of exactly template `t`.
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

-- Tower-owned units that pick and fly to targets by themselves, so a replayed
-- anim can't move them. The host sends `p` entries {h = holder, t, n = rank
-- by id among that tower's units, tid}; the client caches tid for that unit.
M.OWNED_TARGET_TEMPLATES = { pirate_watchtower_parrot = true, high_elven_sentinel = true }
-- p entries read per body; the honest maximum is 48 (24 plots x 2 units).
M.MAX_OWNED_ENTRIES = 64

-- CLIENT: the host's finder never returns a dead or vis-excluded enemy, so a
-- listed unit gets no target then (it goes home instead of chasing a body).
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

-- Each side counts its listed units' picks keyed by
-- own:<template>:<target id % OWNED_PICK_BUCKETS>; enemy ids are the host's on
-- both sides, so the keys match for parity checks.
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

-- The script may swap targets after the finder, so the finder only marks the
-- unit and the main_script wrapper counts chasing_target_id after the resume.
function M.mark_owned_chase(caller)
  if type(caller) == "table" and M.OWNED_TARGET_TEMPLATES[caller.template_name] then
    caller._mp_own_chase = true
  end
end

-- A latest-wins `p` target loses short chases, so the host sends each chase
-- start as an `oc` event and the client queues them per unit; its finder
-- hands out the next one. Listed here: never in `p`.
M.OWNED_EVENT_TEMPLATES = { high_elven_sentinel = true }
M.MAX_CHASE_OUT = 64      -- host events per target_sync body (50 ms)
M.CHASE_Q_MAX = 8         -- client events queued per unit; past it the oldest go
M.CHASE_MAX_AGE = 600     -- host ticks; older than the newest k: dropped
M.CHASE_IDX_MAX = 2       -- owner_idx: a tower has at most 2 sentinels
-- Max |ht - store.tick|, so a huge finite ht (where ht - 600 == ht) can't set
-- chase_top. CHASE_MAX_AGE + TARGET_TICK_MARGIN.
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

-- Client: the next queued chase of listed unit `caller`, or nil. Entities
-- without enemy, unit (the flight reads unit.hit_offset), pos, health or vis
-- are dropped; dead or vis-banned ones are still handed out.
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
-- Only a live enemy is cached.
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

-- Client: queue a body's oc chase starts on this side's units; returns how
-- many. k must be a whole tick in [ht - CHASE_MAX_AGE, ht]; a bad ht, or one
-- more than CHASE_HT_SLACK from store.tick, refuses the whole list.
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

-- A unit blocked from outside its script still stands "arrived" at its post,
-- so the enemy's wait_for_blocker ends at once. Set the melee slot as the
-- game's own block step would; units already moving are left alone.
local function start_slot_walk(U, unit, target)
  if not (U and U.melee_slot_position and U.set_destination) then return end
  local m, p0 = unit.motion, unit.pos
  if type(m) ~= "table" or m.arrived ~= true or type(p0) ~= "table" then return end
  if type(unit.nav_rally) == "table" and unit.nav_rally.new then return end
  if not (unit.soldier and unit.soldier.target_id == target.id) then return end
  local ok, p = pcall(U.melee_slot_position, unit, target)
  if ok and type(p) == "table" then
    if p.x == p0.x and p.y == p0.y then return end   -- on the slot: stays arrived
    ok = pcall(U.set_destination, unit, p)
  else
    ok = false
  end
  if ok then
    M._guard.slot_walks = M._guard.slot_walks + 1
    -- A host anim freeze would hold the walk until it expires; drop it.
    if unit._mp_anim_freeze_until ~= nil then
      unit._mp_anim_freeze_until = nil
      M._guard.slot_unfrozen = M._guard.slot_unfrozen + 1
    end
  else
    M._guard.slot_failed = M._guard.slot_failed + 1
  end
end

-- `ba` = the host's blocker stood at its slot at ht; kept on the enemy copy
-- for combat_events' wait wrap, since the copy's blocker walks in later.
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

  local U = get_U()

  -- Merge into the cache so it is never empty between syncs.
  local applied = 0

  for eid, tid in pairs(M._target_cache) do
    if not store.entities[eid] then
      M._target_cache[eid] = nil
    elseif tid and not store.entities[tid] then
      M._target_cache[eid] = nil
    end
  end
  for eid, tid in pairs(M._power_cache) do
    if not store.entities[eid] or not store.entities[tid] then M._power_cache[eid] = nil end
  end

  if cmd_data.t then
    for _, entry in ipairs(cmd_data.t) do
      local tower = util.find_tower_by_holder(store, entry.h)
      if tower and entry.tid then
        M._target_cache[tower.id] = entry.tid
        applied = applied + 1
      end
      if tower and type(entry.pw) == "number" then
        M.note_power_cast(tower, entry.pw, entry.pk, cmd_data.ht, store)
      end
    end
  end

  if cmd_data.h then
    for _, entry in ipairs(cmd_data.h) do
      local hero_entity = named_hero(store, entry.t, entry.id, entry.st)
      if hero_entity then
        if entry.tid and entry.tid ~= 0 then
          M._target_cache[hero_entity.id] = entry.tid
          applied = applied + 1

          local target = store.entities[entry.tid]
          -- A dead hero (or clone) never becomes a blocker.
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
          -- No host target: let the enemy copy go too, or it keeps waiting for
          -- the hero while the host's walks on.
          M._target_cache[hero_entity.id] = nil
          if live_slot_soldier(hero_entity, store) and hero_entity.soldier
              and hero_entity.soldier.target_id and U and U.unblock_target then
            pcall(function() U.unblock_target(store, hero_entity) end)
          end
        end
      end
    end
  end

  if cmd_data.s then
    for _, entry in ipairs(cmd_data.s) do
      local tower_entity = util.find_tower_by_holder(store, entry.h)
      if tower_entity and tower_entity.barrack and tower_entity.barrack.soldiers then
        local soldier = tower_entity.barrack.soldiers[entry.s]
        if live_slot_soldier(soldier, store) and entry.tid == 0 then
          -- No host melee target: let go here too, so no enemy copy keeps
          -- waiting for it.
          M._target_cache[soldier.id] = nil
          if soldier.soldier and soldier.soldier.target_id and U and U.unblock_target then
            pcall(function() U.unblock_target(store, soldier) end)
          end
        elseif live_slot_soldier(soldier, store) then
          if entry.tid then
            M._target_cache[soldier.id] = entry.tid
            applied = applied + 1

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

  -- Reinforcements: melee targets only (ranged comes from combat events).
  if cmd_data.r then
    -- The id must name a host copy, never this side's own hero or units.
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
        M._target_cache[entry.id] = nil
        if reinf.soldier and reinf.soldier.target_id and U and U.unblock_target then
          pcall(function() U.unblock_target(store, reinf) end)
        end
      end

      ::continue_reinf::
    end
  end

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
          -- Cached only once checked to be a live enemy.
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

  -- Enemies fight the same primary defender as on the host.
  if cmd_data.e then
    -- A summon/reinforcement/tower unit blocker comes by host id (bid, no bt).
    local ok_ce, ce_mod = pcall(require, "mod.hooks.combat_events")
    local e_copy_at = ok_ce and type(ce_mod) == "table"
      and type(ce_mod.host_copy_at) == "function" and ce_mod.host_copy_at or nil
    for _, entry in ipairs(cmd_data.e) do
      local enemy = store.entities[entry.eid]
      if enemy and enemy.enemy and enemy.enemy.blockers and not enemy.pending_removal then
        local blocker = nil
        if entry.bt then
          blocker = named_hero(store, entry.bt, entry.bid, entry.bst)
        elseif entry.bh and entry.bs then
          local tower = util.find_tower_by_holder(store, entry.bh)
          if tower and tower.barrack and tower.barrack.soldiers then
            local s = tower.barrack.soldiers[entry.bs]
            if live_slot_soldier(s, store) then blocker = s end
          end
        elseif entry.bgx ~= nil then
          blocker = guard_at(entry.bgx, entry.bgy)
        elseif entry.bid ~= nil then
          blocker = e_copy_at and e_copy_at(store, entry.bid) or nil
        end
        -- Every kind (a dead hero too) must be in the store and alive.
        if not live_slot_soldier(blocker, store) then blocker = nil end
        local blocked_here = false

        if blocker and blocker.id and blocker.soldier and U and U.block_enemy
            and enemy.health and not enemy.health.dead
            and blocker.soldier.target_id ~= enemy.id then
          -- Block as the game does, so the blocker leaves its old enemy; a raw
          -- insert left the copy waiting for a soldier walking elsewhere.
          local blockers = enemy.enemy.blockers
          for i = #blockers, 1, -1 do
            if blockers[i] == blocker.id then table.remove(blockers, i) end
          end
          pcall(function() U.block_enemy(store, blocker, enemy) end)
          blocked_here = true
        end
        if blocker and blocker.id and blocker.soldier
            and blocker.soldier.target_id == enemy.id then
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

  if type(cmd_data.p) == "table" then
    local ok, n = pcall(M.apply_owned_targets, cmd_data.p, store)
    if ok then applied = applied + n end
  end
  if type(cmd_data.oc) == "table" and not M._is_host then
    local ok, n = pcall(M.apply_owned_chases, cmd_data.oc, store, cmd_data.ht)
    if ok then applied = applied + n end
  end

  if M._syncs_received <= 5 or M._syncs_received % 20 == 0 then
    log.info("Applied target_sync #%d: %d entries cached, hits=%d misses=%d",
      M._syncs_received, applied, M._cache_hits, M._cache_misses)
  end
end

-- The fields apply_target_body reads from each array's entries. Order decides
-- who gets MAX_HELD_BODY_ENTRIES first: the event list oc is never repeated,
-- so it goes ahead of the latest-wins e and p.
local HELD_BODY_FIELDS = {
  {"t", {"h", "tid", "pw", "pk"}},
  {"h", {"t", "id", "st", "tid"}},   -- id: a clone's host id; st: stage hero
  {"s", {"h", "s", "tid"}},
  {"r", {"id", "tid"}},
  {"g", {"gx", "gy", "tid"}},
  {"oc", {"h", "t", "n", "tid", "k"}},
  {"e", {"eid", "bt", "bid", "bst", "bh", "bs", "bgx", "bgy", "ba"}},
  {"p", {"h", "t", "n", "tid"}},
}

local function held_scalar(v)
  if type(v) == "number" then return v end
  if type(v) == "string" and #v <= M.HELD_STRING_MAX then return v end
  return nil
end

-- The held copy keeps only the fields apply_target_body reads, never the
-- decoded peer table itself. hold_targets validates `ht`.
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

-- CLIENT: a body is stamped with host tick `ht` and held until the client
-- reaches it; applied on arrival it would block enemies a whole host lead
-- early. Unstamped or unholdable bodies apply now.
-- Unblocks inside a body count as the host's word.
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

function M.init(lockstep_ref)
  M._lockstep = lockstep_ref
  M._is_host = lockstep_ref and lockstep_ref.is_host or false
  M._mp_active = lockstep_ref and lockstep_ref.lobby_ready or false
  M._target_cache = {}
  M._power_targets, M._power_cache = {}, {}
  M._hooks_installed = false
  M._cache_hits = 0
  M._cache_misses = 0
  M._syncs_received = 0
  M._last_sync_time = 0
  M._saw_sent = 0   -- level entry only, not in reset()
  M._saw_failed = 0
  M._rng_failed = 0
  M._pick_failed = 0
  M._hold_failed = 0
  M._crystal_failed = 0
  M._tower_rule = {role = 0, d4 = 0}
  -- Level entry only, not in reset() (that runs on a host start_battle).
  pcall(log_guard_tally, "level entry")
  M._guard = new_guard_tally()
  pcall(register_guard_signals)
  log.info("Initialized (is_host=%s, active=%s)", tostring(M._is_host), tostring(M._mp_active))
end

function M.update()
  if not M._lockstep then return end

  M._is_host = M._lockstep.is_host or false
  M._mp_active = M._lockstep.lobby_ready or false

  if not M._mp_active then return end

  if M._is_host and M._lockstep.store and M._lockstep.store.entities then
    local entities = M._lockstep.store.entities
    for eid, tid in pairs(M._persistent_targets) do
      if not entities[eid] then
        M._persistent_targets[eid] = nil
      elseif tid then
        local target = entities[tid]
        if not target or (target.health and target.health.dead) then
          M._persistent_targets[eid] = nil
        end
      end
    end
  end

  if not M._system_hooked and M._lockstep.simulation then
    pcall(M.hook_script_system, M._lockstep.simulation)
  end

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

  pcall(remove_targeting_hooks)

  if M._system_hooked and M._lockstep and M._lockstep.simulation then
    pcall(M.unhook_script_system, M._lockstep.simulation)
  end

  M._target_cache = {}
  M._persistent_targets = {}
  M._power_targets, M._power_cache = {}, {}
  M._guard.chase_q, M._guard.chase_out = {}, {}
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
