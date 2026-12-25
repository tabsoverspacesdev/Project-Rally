-- hooks/powers.lua — Power ability hooks and fireball position sync
--
-- Extracted from lockstep.lua. Handles:
-- - Power button fire() interception (power_1, power_2, power_3)
-- - Fireball batch generation with seeded PRNG
-- - Staggered fireball spawning with frame-based timing
-- - Reinforcements (power_2) with deterministic soldier_type
-- - Hero ultimate (power_3) coordinate sync
--
-- Usage:
--   local powers = require("mod.hooks.powers")
--   powers.init(lockstep)
--   -- In update loop:
--   powers.update_fireball_spawns()
--   powers.try_hook_power_buttons()

local M = {}

-- Dependencies
local logger = require("mod.logger")
local log = logger.get("POWERS")
local profile = require("mod.coop.game_profile")
local thunder = require("mod.coop.thunder")
local kro_ult = require("mod.coop.kro_ult_abroad")   -- TASK-704

-- Lockstep reference (provides send_game_command, lobby_ready)
local lockstep = nil

--------------------------------------------------------------------------------
-- Configuration
--------------------------------------------------------------------------------

M._fireball_spawn_interval = 20  -- frames between batches (~0.33s at 60fps)
-- The power-1 template this file builds the synced Rain of Fire from. Origins'
-- power 1 is power_thunder_control (per-game-switch.md mismatch 4): no fireballs there.
local FIREBALL_CONTROL = "power_fireball_control"
-- Origins' power 1 (kr3/game_templates.lua :18707, aliased to user_power_1 at
-- :18850): the host casts the game's own (TASK-340a).
local THUNDER_CONTROL = "power_thunder_control"
M._not_fireball_logged = false

local function is_finite(v)
  return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

--------------------------------------------------------------------------------
-- State
--------------------------------------------------------------------------------

-- Power button hook tracking
M._power_buttons_hooked = false
M._original_power1_fire = nil
M._original_power2_fire = nil
M._original_power3_fire = nil

-- Pending fireballs to spawn (for staggered timing)
-- Each "batch" is a group of fireballs that spawn together in the same interval
M._pending_fireball_batches = {}  -- Array of batches, each batch is array of positions
M._fireball_batch_idx = 0
M._fireball_last_spawn_frame = 0
M._fireball_game_gui = nil

--------------------------------------------------------------------------------
-- Init
--------------------------------------------------------------------------------

-- Accept dependencies via lockstep reference
-- lockstep_ref must provide:
--   .send_game_command(cmd_type, cmd_data, skip_local)
--   .lobby_ready (bool)
--   .local_player_id (number)
--   .player_count (number)
function M.init(lockstep_ref)
  lockstep = lockstep_ref
  M._power_buttons_hooked = false
  M._original_power1_fire = nil
  M._original_power2_fire = nil
  M._original_power3_fire = nil
  M._pending_fireball_batches = {}
  M._fireball_batch_idx = 0
  M._fireball_last_spawn_frame = 0
  M._fireball_game_gui = nil
  log.info("Initialized with lockstep ref")
end

--------------------------------------------------------------------------------
-- Power Template Values
--------------------------------------------------------------------------------

-- Get power template values (for extensibility with future upgrades)
function M.get_power_template_values()
  local values = {
    fireball_count = 3,
    cataclysm_count = 0,
    max_spread = 20,
    -- Future upgrades can add more fields here
  }

  pcall(function()
    local E = package.loaded["entity_db"] or rawget(_G, "E")
    if E and E.get_template and profile.power_1_template() == FIREBALL_CONTROL then
      local template = E:get_template(FIREBALL_CONTROL)
      if template then
        values.fireball_count = template.fireball_count or 3
        values.max_spread = template.max_spread or 20
        values.cataclysm_count = template.cataclysm_count or 0
        -- Add any other template values here for future upgrades
      end
    end
  end)

  return values
end

-- Get map bounds for cataclysm fireballs
function M.get_map_bounds()
  local bounds = {min_x = 50, max_x = 900, min_y = 150, max_y = 450}

  pcall(function()
    local game_gui = package.loaded["game_gui"]
    if game_gui and game_gui.game and game_gui.game.store then
      local store = game_gui.game.store
      if store.visible_coords then
        bounds.min_x = (store.visible_coords.left or 50) + 50
        bounds.max_x = (store.visible_coords.right or 900) - 50
        bounds.min_y = (store.visible_coords.top or 100) + 100
        bounds.max_y = (store.visible_coords.bottom or 500) - 50
      end
    end
  end)

  return bounds
end

--------------------------------------------------------------------------------
-- Fireball Batch Generation
--------------------------------------------------------------------------------

-- Generate fireball batches matching game's exact behavior
-- Game spawns in batches: each interval spawns up to 1 regular + 1 cataclysm
function M.generate_fireball_batches(center_x, center_y, seed)
  local values = M.get_power_template_values()
  local bounds = M.get_map_bounds()

  log.info("Generating batches: fireball_count=%d, cataclysm_count=%d, max_spread=%d",
      values.fireball_count, values.cataclysm_count, values.max_spread)

  -- Use seed for deterministic generation
  local counter = math.abs(seed or os.time())

  local function seeded_random(min, max)
    counter = ((counter % 1000000) * 1103515245 + 12345) % 2147483648
    local value = (counter % 1000000) / 1000000
    return math.floor(value * (max - min + 1)) + min
  end

  -- Get terrain validation refs (for cliff rejection + path-constrained positions)
  local GR = nil  -- grid_db: cell_type for cliff detection
  local P = nil   -- path_db: get_random_position for walkable paths
  local band = nil
  local bor = nil
  local TERRAIN_CLIFF = 0x10
  local TERRAIN_LAND = 1
  local TERRAIN_WATER = 4

  pcall(function()
    GR = package.loaded["grid_db"] or rawget(_G, "GR")
    P = package.loaded["path_db"] or rawget(_G, "P")
    band = (bit and bit.band) or (bit32 and bit32.band)
    bor = (bit and bit.bor) or (bit32 and bit32.bor)
    TERRAIN_CLIFF = rawget(_G, "TERRAIN_CLIFF") or 0x10
    TERRAIN_LAND = rawget(_G, "TERRAIN_LAND") or 1
    TERRAIN_WATER = rawget(_G, "TERRAIN_WATER") or 4
  end)

  -- Game loop: for i = 1, math.max(fireball_count, cataclysm_count)
  -- Each iteration spawns up to 2 fireballs (1 regular if i <= fireball_count, 1 cataclysm if i <= cataclysm_count)
  local batches = {}
  local total_iterations = math.max(values.fireball_count, values.cataclysm_count)

  for i = 1, total_iterations do
    local batch = {}

    -- Regular fireball (near click point) — with cliff rejection matching game logic
    if i <= values.fireball_count then
      local px, py = nil, nil
      local tries = 0
      while not px and tries < 5 do
        local cx = center_x + seeded_random(-values.max_spread, values.max_spread)
        local cy = center_y + seeded_random(-values.max_spread, values.max_spread)
        -- Cliff rejection: check cells above and below (matches game's scripts.lua line 6620-6631)
        if GR and GR.cell_type and band then
          local oy = GR.cell_size or 32
          local ct_above = 0
          local ct_below = 0
          pcall(function() ct_above = GR:cell_type(cx, cy - oy) end)
          pcall(function() ct_below = GR:cell_type(cx, cy + oy) end)
          if band(ct_above, TERRAIN_CLIFF) ~= 0 or band(ct_below, TERRAIN_CLIFF) ~= 0 then
            tries = tries + 1  -- Reject: near cliff
          else
            px, py = cx, cy
          end
        else
          px, py = cx, cy  -- No GR available, accept position
        end
      end
      if px then
        table.insert(batch, {x = px, y = py, type = "regular"})
        log.info("  Batch %d - Regular: (%d, %d)", i, px, py)
      end
    end

    -- Cataclysm fireball — use path-constrained position matching game logic
    -- Game uses P:get_random_position(10, TERRAIN_LAND | TERRAIN_WATER)
    if i <= values.cataclysm_count then
      local px, py = nil, nil
      if P and P.get_random_position and bor then
        pcall(function()
          local dest = P:get_random_position(10, bor(TERRAIN_LAND, TERRAIN_WATER))
          if dest then
            px, py = math.floor(dest.x), math.floor(dest.y)
          end
        end)
      end
      -- Fallback if path_db unavailable
      if not px then
        px = seeded_random(bounds.min_x, bounds.max_x)
        py = seeded_random(bounds.min_y, bounds.max_y)
      end
      table.insert(batch, {x = px, y = py, type = "cataclysm"})
      log.info("  Batch %d - Cataclysm: (%d, %d)", i, px, py)
    end

    if #batch > 0 then
      table.insert(batches, batch)
    end
  end

  log.info("Generated %d batches total", #batches)
  return batches
end

--------------------------------------------------------------------------------
-- Fireball Spawning
--------------------------------------------------------------------------------

-- Spawn a single fireball at exact position
function M.spawn_single_fireball(pos, game_gui)
  local ok, err = pcall(function()
    local E = package.loaded["entity_db"] or rawget(_G, "E")
    if not E then
      local req_ok, req_result = pcall(require, "entity_db")
      if req_ok then E = req_result end
    end

    local store = game_gui and game_gui.game and game_gui.game.store
    local simulation = game_gui and game_gui.game and game_gui.game.simulation

    if not E or not store or not simulation then
      log.error("spawn_single_fireball: missing modules")
      return
    end

    local start_y = (store.visible_coords and store.visible_coords.top) or -100
    local power_level = 1
    pcall(function()
      if game_gui.power_1 and game_gui.power_1.level then
        power_level = game_gui.power_1.level
      end
    end)

    if profile.power_1_template() ~= FIREBALL_CONTROL then
      if not M._not_fireball_logged then
        M._not_fireball_logged = true
        log.error("Power 1 is %s, not %s: no fireball spawned",
          tostring(profile.power_1_template()), FIREBALL_CONTROL)
      end
      return
    end
    local fireball = E:create_entity("power_fireball")
    fireball.pos.x = pos.x
    fireball.pos.y = start_y
    fireball.bullet.from = {x = pos.x, y = start_y}
    fireball.bullet.to = {x = pos.x, y = pos.y}
    fireball.bullet.level = power_level

    simulation:insert_entity(fireball)
    log.info("Spawned %s fireball at (%d, %d)", pos.type or "regular", pos.x, pos.y)
  end)

  if not ok then
    log.error("spawn_single_fireball error: %s", tostring(err))
  end
end

-- Spawn all fireballs in a batch (called once per interval)
function M.spawn_fireball_batch(batch, game_gui)
  for _, pos in ipairs(batch) do
    M.spawn_single_fireball(pos, game_gui)
  end
end

-- Trigger cooldown and deselect immediately
local function power1_used_ui(game_gui)
  pcall(function()
    if game_gui.set_mode then
      game_gui:set_mode()
    end
    if game_gui.power_1 and game_gui.power_1.set_mode then
      game_gui.power_1:set_mode("cooldown")
    end
    local signal = package.loaded["signal"] or rawget(_G, "signal")
    if signal and signal.emit then
      signal.emit("power-used", 1)
    end
  end)
end

-- Queue fireball batches for staggered spawning (matches game timing)
function M.queue_fireball_batches(batches, game_gui)
  local current_frame = rawget(_G, "_mp_frame") or 0

  M._pending_fireball_batches = batches
  M._fireball_batch_idx = 0  -- Will become 1 on first spawn
  M._fireball_last_spawn_frame = current_frame - M._fireball_spawn_interval  -- spawn first immediately
  M._fireball_game_gui = game_gui

  log.info("Queued %d batches for staggered spawn", #batches)

  power1_used_ui(game_gui)
end

-- True when this game's power 1 is Origins' thunder.
function M.is_thunder()
  return profile.power_1_template() == THUNDER_CONTROL
end

-- Host only: insert the game's own user_power_1 at the click, as
-- Power1Button:fire does (all-desktop/game_gui.lua:2283-2291). Its script
-- (kr3/game_scripts.lua :18182) picks targets with U.find_* and math.random,
-- so it runs on the host alone; the client gets its effects from the host.
-- template: another name to insert (TASK-429b: power_thunder_control for a
-- KR1/KRF player who picked thunder); default user_power_1.
function M.spawn_power1_thunder(wx, wy, game_gui, template)
  local ok, err = pcall(function()
    if not (is_finite(wx) and is_finite(wy)) then
      log.error("THUNDER not cast: bad point (%s,%s)", type(wx), type(wy))
      return
    end
    local E = package.loaded["entity_db"] or rawget(_G, "E")
    local simulation = game_gui and game_gui.game and game_gui.game.simulation
    if not (E and E.create_entity and simulation and simulation.insert_entity) then
      log.error("THUNDER not cast: missing modules")
      return
    end
    local name = template or "user_power_1"
    local e = E:create_entity(name)
    if not (e and e.pos) then
      log.error("THUNDER not cast: no %s entity", name)
      return
    end
    e.pos.x, e.pos.y = wx, wy
    simulation:insert_entity(e)
    log.info("THUNDER cast: %s id=%s at (%s,%s)", tostring(e.template_name), tostring(e.id),
      tostring(wx), tostring(wy))
  end)
  if not ok then
    log.error("spawn_power1_thunder error: %s", tostring(err))
  end
end

-- Called every frame to spawn pending fireball batches with timing
function M.update_fireball_spawns()
  if not M._pending_fireball_batches or #M._pending_fireball_batches == 0 then
    return
  end

  local current_frame = rawget(_G, "_mp_frame") or 0

  -- Check if it's time to spawn next batch
  if M._fireball_batch_idx < #M._pending_fireball_batches then
    if current_frame - M._fireball_last_spawn_frame >= M._fireball_spawn_interval then
      -- Spawn the next batch
      M._fireball_batch_idx = M._fireball_batch_idx + 1
      local batch = M._pending_fireball_batches[M._fireball_batch_idx]

      log.info("Spawning batch %d/%d with %d fireballs",
          M._fireball_batch_idx, #M._pending_fireball_batches, #batch)

      M.spawn_fireball_batch(batch, M._fireball_game_gui)
      M._fireball_last_spawn_frame = current_frame
    end
  else
    -- All batches spawned, clear pending
    M._pending_fireball_batches = {}
    M._fireball_game_gui = nil
  end
end

-- Main entry point for synced power_1 (using batches). power1: the confirmed
-- command's pick ("thunder" from a KR1/KRF thunder caster, TASK-429b) or nil.
function M.call_power1_with_batches(wx, wy, batches, game_gui, power1)
  log.info("call_power1_with_batches: center=(%s,%s) batches=%d", tostring(wx), tostring(wy), #batches)
  if M.is_thunder() then
    thunder.log_cast(thunder.PICK_THUNDER)
    M.spawn_power1_thunder(wx, wy, game_gui)
    power1_used_ui(game_gui)
    return true
  end
  thunder.log_cast(power1 == thunder.PICK_THUNDER and thunder.PICK_THUNDER or thunder.PICK_RAIN)
  if power1 == thunder.PICK_THUNDER then
    M.spawn_power1_thunder(wx, wy, game_gui, thunder.CONTROL)
    power1_used_ui(game_gui)
    return true
  end
  M.queue_fireball_batches(batches, game_gui)
  return true
end

--------------------------------------------------------------------------------
-- Power 2 (Reinforcements) — Deterministic Soldier Type
--------------------------------------------------------------------------------

-- Call original fire() for power_2 with synced soldier types
-- soldier_types: array of pre-generated 1-3 values (one per soldier)
function M.call_power2_original(wx, wy, game_gui, soldier_types)
  -- Support old single-value format
  if type(soldier_types) == "number" then
    soldier_types = {soldier_types, soldier_types}
  end
  soldier_types = soldier_types or {}

  log.info("call_power2_original: pos=(%s,%s) types={%s}",
    tostring(wx), tostring(wy), table.concat(soldier_types, ","))

  local success = false
  -- Saved outside the pcall and put back after it, so a fire that throws
  -- can't leave the wrapper in place (N349-2: wrappers stacked per cast).
  local real_random = math.random
  local ok, err = pcall(function()
    local orig = game_gui.power_2._mp_original_fire or M._original_power2_fire
    if orig then
      local type_idx = 0
      if #soldier_types > 0 then
        math.random = function(a, b)
          if a == 1 and b == 3 and type_idx < #soldier_types then
            type_idx = type_idx + 1
            log.info("math.random(1,3) overridden to return %d (soldier %d)", soldier_types[type_idx], type_idx)
            return soldier_types[type_idx]
          end
          if b ~= nil then
            return real_random(a, b)
          elseif a ~= nil then
            return real_random(a)
          else
            return real_random()
          end
        end
      end

      orig(game_gui.power_2, wx, wy)
      success = true
    else
      log.error("No original power_2 fire found!")
    end
  end)
  math.random = real_random

  if not ok then
    log.error("call_power2_original error: %s", tostring(err))
  end

  return success
end

--------------------------------------------------------------------------------
-- Power Button Hooks
--------------------------------------------------------------------------------

-- Hook power button fire() methods directly — more reliable than pickview
--------------------------------------------------------------------------------
-- Origins ultimate abroad (TASK-704)
--------------------------------------------------------------------------------

-- The host's refusal as command_exec's ULT.refuse sends it: the caster's
-- side ends its wait for an answer (kro_ult_abroad.on_refused).
local function refuse_ult(from_pid, why)
  log.debug("use_power_3 refused for P%s: %s (origins ult abroad)", tostring(from_pid), why)
  local ok, err = pcall(lockstep.send_game_command, "use_power_3",
    { from_pid = from_pid, refused = true, _confirmed = true })
  if not ok then log.error("use_power_3 refusal send failed: %s", tostring(err)) end
end

-- command_exec's use_power_3 handler with the Origins-abroad steps. In a KR1
-- or Frontiers level (kro_ult_abroad.active) the host runs host_check on a
-- request first (refused: the refusal packet, the request never queued),
-- and every side starts the caster's wait when a confirmed cast went into
-- its simulation (command_exec stamps _ult_cast_at[template] then). In
-- Origins the handler runs as it is. The original stays on command_exec.
function M.hook_ult_channel()
  local cx = package.loaded["mod.hooks.command_exec"]
  local hs = type(cx) == "table" and cx._handlers
  if type(hs) ~= "table" or type(hs.use_power_3) ~= "function" then return false end
  if hs.use_power_3 == cx._mp_kro_ult_handler then return true end
  local orig = hs.use_power_3
  cx._mp_original_use_power_3 = orig
  local function handler(cmd_data, from_pid, game_gui, store)
    if not (kro_ult.active() and type(cmd_data) == "table") then
      return orig(cmd_data, from_pid, game_gui, store)
    end
    if cmd_data._confirmed then
      local tmpl = cmd_data.hero_template
      local casts = type(cx._ult_cast_at) == "table" and cx._ult_cast_at or {}
      local before = tmpl ~= nil and casts[tmpl] or nil
      orig(cmd_data, from_pid, game_gui, store)
      local after = tmpl ~= nil and casts[tmpl] or nil
      if cmd_data.refused == true then
        pcall(kro_ult.on_refused, cmd_data.from_pid)
      elseif after ~= nil and after ~= before then
        pcall(kro_ult.on_confirmed, store, cmd_data.from_pid, tmpl)
      end
      return
    end
    if lockstep and lockstep.is_host then
      local hero = package.loaded["mod.coop.hero"]
      local tmpl = type(hero) == "table" and hero.get_player_hero
        and hero.get_player_hero(from_pid) or nil
      if tmpl == nil and from_pid == lockstep.local_player_id and type(store) == "table" then
        tmpl = store.selected_hero
      end
      local ok, why = pcall(kro_ult.host_check, store, from_pid, tmpl, cmd_data.wx, cmd_data.wy)
      if not ok then why = "check" end
      if why then return refuse_ult(from_pid, why) end
    end
    return orig(cmd_data, from_pid, game_gui, store)
  end
  cx._mp_kro_ult_handler = handler
  hs.use_power_3 = handler
  log.info("use_power_3 handler hooked (origins ult abroad)")
  return true
end

function M.try_hook_power_buttons()
  if M._power_buttons_hooked then
    -- game:restart runs game_gui:init again, which makes new buttons
    -- (all/game.lua:191; game_gui.lua:3374, :3493): those get the hooks
    -- (TASK-292), and the last attempt's fireballs don't fall on the retry.
    local gg = package.loaded["game_gui"] or package.loaded["all-desktop.game_gui"]
    local p1 = type(gg) == "table" and gg.power_1 or nil
    if p1 == nil or p1 == M._power_buttons_obj then return end
    M._power_buttons_hooked = false
    M._pending_fireball_batches = {}
    M._fireball_batch_idx = 0
    M._fireball_game_gui = nil
    log.info("Power buttons are new (restart): hooking them again")
  end
  if not lockstep or not lockstep.lobby_ready then return end
  local okh, errh = pcall(M.hook_ult_channel)   -- TASK-704
  if not okh then log.error("hook_ult_channel FAILED: %s", tostring(errh)) end

  local ok, err = pcall(function()
    local game_gui = package.loaded["game_gui"]
        or package.loaded["all-desktop.game_gui"]
        or rawget(_G, "game_gui")

    if not game_gui then
      for name, mod in pairs(package.loaded) do
        if type(mod) == "table" and mod.power_1 and mod.power_2 then
          game_gui = mod
          break
        end
      end
    end

    if not game_gui or not game_gui.power_1 or not game_gui.power_2 then
      return
    end

    -- Hook power_1.fire (Rain of Fire / Meteor)
    -- Strategy: Generate actual positions, send them, both clients use exact same positions
    if game_gui.power_1.fire and not game_gui.power_1._mp_hooked then
      game_gui.power_1._mp_original_fire = game_gui.power_1.fire
      M._original_power1_fire = game_gui.power_1.fire

      game_gui.power_1.fire = function(self, wx, wy)
        log.info("POWER1 fire() intercepted at (%s, %s)", tostring(wx), tostring(wy))

        if not lockstep.lobby_ready then
          local orig = self._mp_original_fire
          if orig then return orig(self, wx, wy) end
          return
        end

        -- Send request to host (host generates random batches, tick-syncs to all);
        -- power1 = "thunder" when the lobby (the host) picked it (TASK-429b, 705)
        local power1 = thunder.cast_pick()
        lockstep.send_game_command("use_power_1", {wx = wx, wy = wy, power1 = power1})
        log.info("Sent use_power_1 request to host (power1=%s)", tostring(power1 or "own"))

        -- Optimistic UI: cooldown + deselect immediately
        pcall(function()
          if game_gui.set_mode then game_gui:set_mode() end
          if self.set_mode then self:set_mode("cooldown") end
          local signal = package.loaded["signal"] or rawget(_G, "signal")
          if signal and signal.emit then signal.emit("power-used", 1) end
        end)
      end
      game_gui.power_1._mp_hooked = true
      log.info("Power1 fire() HOOKED (position-sync mode)!")
      -- A thunder caster's button runs the thunder's cooldown (the game set
      -- user_power_1's, game_gui.lua:3376; PowerButton reads cooldown_time
      -- every update, :2110).
      local cd = thunder.cast_pick() and thunder.cooldown()
      if cd then
        game_gui.power_1.cooldown_time = cd
        log.info("Power 1 is the thunderbolt: cooldown %s s", tostring(cd))
      end
    elseif game_gui.power_1._mp_hooked then
      M._original_power1_fire = game_gui.power_1._mp_original_fire
    end

    -- Hook power_2.fire (Reinforcements)
    if game_gui.power_2.fire and not game_gui.power_2._mp_hooked then
      game_gui.power_2._mp_original_fire = game_gui.power_2.fire
      M._original_power2_fire = game_gui.power_2.fire

      game_gui.power_2.fire = function(self, wx, wy)
        log.info("POWER2 fire() intercepted at (%s, %s)", tostring(wx), tostring(wy))

        if not lockstep.lobby_ready then
          local orig = self._mp_original_fire
          if orig then return orig(self, wx, wy) end
          return
        end

        -- Send request to host (host generates soldier_type, tick-syncs to all)
        lockstep.send_game_command("use_power_2", {wx = wx, wy = wy})
        log.info("Sent use_power_2 request to host")

        -- Optimistic UI: cooldown + deselect immediately
        pcall(function()
          if game_gui.set_mode then game_gui:set_mode() end
          if self.set_mode then self:set_mode("cooldown") end
          local signal = package.loaded["signal"] or rawget(_G, "signal")
          if signal and signal.emit then signal.emit("power-used", 2) end
        end)
      end
      game_gui.power_2._mp_hooked = true
      log.info("Power2 fire() HOOKED (sync mode)!")
    elseif game_gui.power_2._mp_hooked then
      M._original_power2_fire = game_gui.power_2._mp_original_fire
    end

    -- Hook power_3.fire (Hero Ultimate Ability)
    if game_gui.power_3 and game_gui.power_3.fire and not game_gui.power_3._mp_hooked then
      game_gui.power_3._mp_original_fire = game_gui.power_3.fire
      M._original_power3_fire = game_gui.power_3.fire

      game_gui.power_3.fire = function(self, wx, wy)
        log.info("POWER3 fire() intercepted at (%s, %s)", tostring(wx), tostring(wy))

        if not lockstep.lobby_ready then
          local orig = self._mp_original_fire
          if orig then return orig(self, wx, wy) end
          return
        end

        -- U3 (TASK-704): this player's hero has no ultimate (a KR1 or
        -- Frontiers hero here): no request, the button back to default.
        local store = game_gui.game and game_gui.game.store
        if store and not kro_ult.u3_local_ok(store) then
          log.info("POWER3 not sent: this player's hero has no ultimate (U3)")
          pcall(function()
            if game_gui.set_mode then game_gui:set_mode() end
            if self.set_mode then self:set_mode("default") end
          end)
          return
        end

        -- Send request to host (host confirms, tick-syncs to all)
        lockstep.send_game_command("use_power_3", {wx = wx, wy = wy})
        log.info("Sent use_power_3 request to host")

        -- Optimistic UI: cooldown + deselect immediately
        pcall(function()
          if game_gui.set_mode then game_gui:set_mode() end
          if self.set_mode then self:set_mode("cooldown") end
          local signal = package.loaded["signal"] or rawget(_G, "signal")
          if signal and signal.emit then signal.emit("power-used", 3) end
        end)
      end
      game_gui.power_3._mp_hooked = true
      log.info("Power3 fire() HOOKED (hero ultimate sync)!")
    elseif game_gui.power_3 and game_gui.power_3._mp_hooked then
      M._original_power3_fire = game_gui.power_3._mp_original_fire
    end

    M._power_buttons_hooked = true
    M._power_buttons_obj = game_gui.power_1
  end)

  if not ok then
    log.error("try_hook_power_buttons FAILED: %s", tostring(err))
  end
end

--------------------------------------------------------------------------------
-- Reset (for level transitions)
--------------------------------------------------------------------------------

function M.reset()
  M._power_buttons_hooked = false
  M._original_power1_fire = nil
  M._original_power2_fire = nil
  M._original_power3_fire = nil
  M._pending_fireball_batches = {}
  M._fireball_batch_idx = 0
  M._fireball_last_spawn_frame = 0
  M._fireball_game_gui = nil
  log.info("Powers state reset")
end

return M
