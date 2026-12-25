-- hooks/game_hooks.lua — Game UI hook installation for multiplayer
--
-- Installs hooks on game_gui objects to intercept player actions:
-- - Tower menu (build, sell, rally, upgrade, buy)
-- - PickView (hero movement)
-- - Start level (syncs P1→P2)
-- - Go to map, restart and wave calls: team votes (TASK-327c)
-- - Hero room (hero selection sync)
-- - Wave trigger (intercept send_next_wave)
-- - Play lock (TASK-032): tower actions, wave calls, powers and hero moves
--   are refused with a ping until hero_spawn says every hero is in
--
-- Extracted from lockstep.lua to reduce god-module complexity.

local M = {}

local log = require("mod.logger").get("HOOKS")
local hero = require("mod.coop.hero")
local ownership = require("mod.coop.ownership")
local profile = require("mod.coop.game_profile")
local util = require("mod.util")
local protocol = require("mod.net.protocol")
local hero_spawn = require("mod.hooks.hero_spawn")
local gold = require("mod.coop.gold")

-- On-screen ping while the play lock holds (same channel as NOT YOUR SPOT).
local HEROES_LOCK_PING = "WAIT - HEROES NOT IN YET"
-- The host's own difficulty unusable (TASK-059): DIFFICULTY_NORMAL
-- (all/constants.lua:349) is played and sent.
local DIFFICULTY_FALLBACK = 2

-- Tower menu actions refused while the play lock holds: everything that
-- spends or refunds gold, plus rally/target point (some levels start with
-- towers already placed; matches command_exec.HERO_LOCKED_COMMANDS).
local LOCKED_TOWER_ACTIONS = {
  tw_upgrade = true, tw_unblock = true, tw_sell = true, upgrade_power = true,
  tw_buy_soldier = true, tw_buy_attack = true, tw_rally = true, tw_point = true,
}

--------------------------------------------------------------------------------
-- Dependencies (set via init)
--------------------------------------------------------------------------------

local lockstep = nil       -- For send_game_command, local_player_id, lobby_ready, etc.
local transport = nil      -- For direct packet sending (quit/start)

function M.init(lockstep_ref, transport_ref)
  lockstep = lockstep_ref
  transport = transport_ref
end

-- Helper: check if multiplayer is active
local function mp_active()
  return lockstep and lockstep.lobby_ready
end

-- Helper: get local player id
local function local_pid()
  return lockstep and lockstep.local_player_id or 1
end

-- Helper: get player count
local function player_count()
  return lockstep and lockstep.player_count or 1
end

-- Play lock: if gameplay input is locked (heroes not in yet), show the ping,
-- log one line and return true. Callers then drop the input (nothing sent).
function M.block_until_heroes_in(what)
  if not hero_spawn.play_locked() then return false end
  rawset(_G, "_mp_last_ping", HEROES_LOCK_PING)
  rawset(_G, "_mp_last_ping_frame", rawget(_G, "_mp_frame") or 0)
  log.info("BLOCKED %s: heroes not in yet (P%d)", tostring(what), local_pid())
  return true
end

-- Power number (1-3) when game_gui.mode is a power targeting mode, else nil.
local function power_mode_number(mode)
  for n = 1, 3 do
    if mode == (rawget(_G, "GUI_MODE_POWER_" .. n) or ("POWER_" .. n)) then return n end
  end
  return nil
end

-- Wave call keys, as game_gui:keypressed checks them.
local function is_wave_key(gui, key)
  local ks = gui.key_shortcuts
  return key == rawget(_G, "KEYPRESS_RETURN") or (ks ~= nil and key == ks.wave)
end

-- A blocked flag click already disabled the flag (WaveFlag:on_click runs
-- disable() first); give it back so the wave can be called later.
local function restore_wave_flags(game_gui)
  for _, wf in pairs(game_gui.wave_flags or {}) do
    if wf.clicked and not wf.hide_timer then
      wf.clicked = false
      if wf.enable then wf:enable() end
    end
  end
end

--------------------------------------------------------------------------------
-- Hook State
--------------------------------------------------------------------------------

M._tower_menu_hooked = false
M._original_button_callback = nil

M._pickview_hooked = false
M._original_pickview_on_down = nil

-- {e = tower, arg = action_arg} while a tw_buy_attack waits for its map
-- click (TASK-170), else nil.
M._buy_point = nil

M._start_level_hooked = false
M._original_start_level = nil

M._go_to_map_hooked = false
M._original_go_to_map = nil

-- TASK-327c (docs/design/synced-restart.md V1, V8, V9): restart, quit and
-- wave calls are team votes. A click asks through the card (327b); the
-- host judges it (327a) and on a pass runs the action on every side.
M._restart_hooked = false
M._restart_executing = false
M._restart_resets = {}   -- name -> fn(store, info), run before game:restart

M._hero_room_hooked = false

M._wave_intercept_active = false
M._wave_controls_hooked = false

--------------------------------------------------------------------------------
-- Reset (call on level transition)
--------------------------------------------------------------------------------

function M.reset()
  log.info("Resetting all hooks for new level...")

  -- Hide lobby UI
  pcall(function()
    local lobby = require("mod.ui.lobby")
    lobby.state = "HIDDEN"
    lobby.window = nil
    lobby.panel = nil
  end)

  M._tower_menu_hooked = false
  M._original_button_callback = nil
  M._pickview_hooked = false
  M._original_pickview_on_down = nil
  M._start_level_hooked = false
  M._original_start_level = nil
  M._go_to_map_hooked = false
  M._original_go_to_map = nil
  M._restart_hooked = false
  M._hero_room_hooked = false
  M._wave_controls_hooked = false

  -- Reset ownership for new level
  ownership.ownership_computed = false

  -- Preserve lobby CONNECTED state through level transitions
  pcall(function()
    local lobby = require("mod.ui.lobby")
    lobby._hidden_from_state = "CONNECTED"
  end)

  log.info("Hooks reset - will re-install on next update")
end

-- TASK-387c: a campaign switch (mod/coop/fuse_switch.lua commit) drops
-- screen_map, game_gui and their tables, so the sticky flags above name
-- dead tables: the new ones are hooked again on the next update. Only the
-- flags; the lobby and ownership are left as they are (unlike M.reset).
function M.forget_screen_hooks()
  M._tower_menu_hooked = false
  M._original_button_callback = nil
  M._pickview_hooked = false
  M._original_pickview_on_down = nil
  M._start_level_hooked = false
  M._original_start_level = nil
  M._go_to_map_hooked = false
  M._original_go_to_map = nil
  M._restart_hooked = false
  M._hero_room_hooked = false
  M._wave_controls_hooked = false
  log.info("Screen hooks forgotten after a campaign switch")
end

--------------------------------------------------------------------------------
-- Tower Menu Hook
--------------------------------------------------------------------------------

-- In multiplayer a sunray's user_selection.new_pos is set only by the synced
-- set_tower_point (command_exec aim.run, at a boundary on every side) and the
-- tower's script takes it at the next tick. Local UI that clears it in
-- between (tw_point, all-desktop/game_gui.lua:6967; deselect_all, :1388, from
-- a right-click, Escape or a map click) would cancel the shot on one side
-- only, so those keep it. A player's own aim is never in new_pos before that
-- boundary (aim_click puts it back), and in the game a placed aim can't be
-- cancelled either (the click deselects the tower, :6464).
-- Per game (TASK-169; TASK-334): KR1's sunray, else the game's own: KRF's
-- Neptune shrine (tower_neptune, the same new_pos: kr2/game_scripts.lua
-- :3797-3895); none in KRO.
local OTHER_AIM_TOWERS = { kr2 = "tower_neptune" }
local AIM_TOWER = profile.is_kr1() and "tower_sunray" or OTHER_AIM_TOWERS[profile.game()]

-- The new_pos of e in multiplayer when command_exec's buy_attack wrote it
-- (TASK-170), else nil: kept like a sunray aim, since the tower's script
-- takes it at its next update.
local function pending_buy_point(e)
  local cx = package.loaded["mod.hooks.command_exec"]
  local marks = type(cx) == "table" and cx._buy_attack_points
  if not mp_active() or type(marks) ~= "table" or type(e) ~= "table"
      or type(e.user_selection) ~= "table" then
    return nil
  end
  local p = e.user_selection.new_pos
  return type(p) == "table" and marks[p] == true and p or nil
end

-- The pending aim of e when it is a sunray (or a synced buy_attack point) in
-- multiplayer, else nil.
local function pending_aim(e)
  local bp = pending_buy_point(e)
  if bp then return bp end
  if not mp_active() or type(e) ~= "table" or e.template_name ~= AIM_TOWER
      or type(e.user_selection) ~= "table" then
    return nil
  end
  local p = e.user_selection.new_pos
  return type(p) == "table" and p or nil
end

-- game_gui:deselect_all keeps a pending aim (pending_aim). The original stays
-- on the game_gui module; wrapped once.
local function hook_deselect_all(game_gui)
  if game_gui._mp_original_deselect_all or type(game_gui.deselect_all) ~= "function" then
    return
  end
  game_gui._mp_original_deselect_all = game_gui.deselect_all
  game_gui.deselect_all = function(self, ...)
    local e = self.selected_entity
    local p = pending_aim(e)
    local ok, err = pcall(game_gui._mp_original_deselect_all, self, ...)
    if p then e.user_selection.new_pos = p end
    if not ok then log.error("deselect_all failed: %s", tostring(err)) end
  end
end

-- A view game_gui shows now. game:restart runs game_gui:init again, which
-- makes a new towermenu and pickview (all/game.lua:191; game_gui.lua:455,
-- :459, :758-759); those get the hooks again (TASK-292).
local function gui_part(name)
  local gg = package.loaded["all-desktop.game_gui"] or package.loaded["game_gui"]
  return type(gg) == "table" and gg[name] or nil
end

function M.try_hook_tower_menu()
  if M._tower_menu_hooked and gui_part("towermenu") == M._tower_menu_obj then return end
  if not mp_active() then return end

  local ok = pcall(function()
    local game_gui = package.loaded["all-desktop.game_gui"]
        or package.loaded["game_gui"]

    if not game_gui or not game_gui.towermenu or not game_gui.towermenu.button_callback then
      return
    end

    hook_deselect_all(game_gui)
    M._original_button_callback = game_gui.towermenu.button_callback

    game_gui.towermenu.button_callback = function(self, button, item, entity, mouse_button, x, y)
      -- Any menu button ends a buy_attack point choice (tw_buy_attack sets it again).
      M._buy_point = nil
      -- Play lock: nothing that spends gold until every hero is in
      if LOCKED_TOWER_ACTIONS[item.action]
          and M.block_until_heroes_in("tower action " .. tostring(item.action)) then
        if game_gui.deselect_entity then game_gui:deselect_entity() end
        return
      end

      -- Check ownership before allowing any tower action (upgrade_power since
      -- TASK-030; a shared plot has no owner, so its powers stay open)
      if item.action == "tw_upgrade" or item.action == "tw_unblock" or item.action == "tw_sell"
          or item.action == "upgrade_power" or item.action == "tw_rally" then
        if ownership.enabled and not ownership.can_build_on_spot(entity) then
          local owner = ownership.get_spot_owner(entity)
          rawset(_G, "_mp_last_ping", "NOT YOUR SPOT (P" .. owner .. "'s)")
          rawset(_G, "_mp_last_ping_frame", rawget(_G, "_mp_frame") or 0)
          local okp, pulse = pcall(require, "mod.ui.plot_owner_pulse")
          if okp then pcall(pulse.trigger, entity, owner) end
          log.info("BLOCKED tower action: P%d tried to use P%d's spot", local_pid(), owner)
          if game_gui.deselect_entity then game_gui:deselect_entity() end
          return
        end
      end

      -- Build/upgrade
      if item.action == "tw_upgrade" or item.action == "tw_unblock" then
        local holder_id = entity.tower and entity.tower.holder_id
        local tower_type = item.action_arg
        if holder_id then
          log.info("Intercepted tower build: %s on holder %s", tower_type, holder_id)
          lockstep.send_build_tower(holder_id, tower_type)
          if game_gui.deselect_entity then game_gui:deselect_entity() end
          return
        end

      -- Sell
      elseif item.action == "tw_sell" then
        local holder_id = entity.tower and entity.tower.holder_id
        if holder_id then
          log.info("Intercepted tower sell: holder %s", holder_id)
          lockstep.send_sell_tower(holder_id)
          if game_gui.deselect_entity then game_gui:deselect_entity() end
          return
        end

      -- Rally point: this button only enters the game's rally mode (the
      -- original below); the point is sent from the map click (pickview hook).

      -- Power upgrade
      elseif item.action == "upgrade_power" then
        local holder_id = entity.tower and entity.tower.holder_id
        local power_name = item.action_arg
        if holder_id then
          log.info("Intercepted power upgrade: holder %s power %s", holder_id, tostring(power_name))
          lockstep.send_game_command("upgrade_power", {
            holder_id = holder_id, power_name = power_name,
          })
          if game_gui.deselect_entity then game_gui:deselect_entity() end
          return
        end

      -- Buy soldier
      elseif item.action == "tw_buy_soldier" then
        local holder_id = entity.tower and entity.tower.holder_id
        if holder_id then
          log.info("Intercepted buy soldier: holder %s", holder_id)
          lockstep.send_game_command("buy_soldier", {
            holder_id = holder_id, soldier_type = item.action_arg,
          })
          if game_gui.deselect_entity then game_gui:deselect_entity() end
          return
        end

      -- Buy attack (TASK-170; the game's button, all-desktop/game_gui.lua:
      -- 7030-7045). With ignore_point the buy is sent now; else the original
      -- enters point mode and hides the menu, its user_selection writes are
      -- put back, and the map click sends the buy (aim_click).
      elseif item.action == "tw_buy_attack" then
        local e = game_gui.selected_entity
        local us = type(e) == "table" and e.user_selection
        local holder_id = type(e) == "table" and type(e.tower) == "table" and e.tower.holder_id
        if type(us) ~= "table" or not holder_id then
          if game_gui.deselect_entity then game_gui:deselect_entity() end
          return
        end
        if us.ignore_point then
          log.info("Intercepted buy attack %s: holder %s", tostring(item.action_arg),
            tostring(holder_id))
          lockstep.send_game_command("buy_attack", { holder_id = holder_id,
            arg = item.action_arg })
          if game_gui.deselect_entity then game_gui:deselect_entity() end
          return
        end
        local arg0, prog0, pos0 = us.arg, us.in_progress, us.new_pos
        local ok, err = pcall(M._original_button_callback, self, button, item, entity,
          mouse_button, x, y)
        us.arg, us.in_progress, us.new_pos = arg0, prog0, pos0
        if ok then
          M._buy_point = { e = e, arg = item.action_arg }
        else
          log.error("buy attack button failed: %s", tostring(err))
        end
        return

      -- Sunray aim (tw_point): this button only enters the game's point mode
      -- (the original); the aim is sent from the map click (aim_click). The
      -- original clears new_pos (all-desktop/game_gui.lua:6967): a peer's aim
      -- that ran at the last boundary is kept (pending_aim).
      elseif item.action == "tw_point" then
        local sel = game_gui.selected_entity
        local p = pending_aim(sel)
        local ok, err = pcall(M._original_button_callback, self, button, item, entity,
          mouse_button, x, y)
        if p then sel.user_selection.new_pos = p end
        if not ok then log.error("tw_point failed: %s", tostring(err)) end
        return
      end

      -- For other/unhandled actions, call original
      return M._original_button_callback(self, button, item, entity, mouse_button, x, y)
    end

    M._tower_menu_hooked = true
    M._tower_menu_obj = game_gui.towermenu
    log.info("Tower menu hooked successfully!")
  end)
end

--------------------------------------------------------------------------------
-- Taps (TASK-134): J.T.'s ice and his dying body
--------------------------------------------------------------------------------

-- Modes with their own left-click branch in PickView:on_down
-- (all-desktop/game_gui.lua:6410-6503); in any other mode the click is the
-- plain one (:6506-6526): entity_at_pos, ui.clicked = true, select.
local POINT_MODES = { "RALLY_TOWER", "RALLY_HERO", "SELECT_POINT", "POWER_1", "POWER_2",
  "POWER_3", "BAG_ITEM" }

local function plain_click_mode(mode)
  for _, name in ipairs(POINT_MODES) do
    if mode == (rawget(_G, "GUI_MODE_" .. name) or name) then return false end
  end
  return true
end

-- The entity the game's plain click takes at screen point x, y.
local function entity_at_click(game_gui, x, y)
  local wx, wy = game_gui:u2g({ x = x, y = y })
  return game_gui:entity_at_pos(wx, wy)
end

-- Whether command_exec routes a click on e, and the tap body when it counts now.
local function tap_check(cx, e)
  if not cx.tap_takes_click(e) then return false end
  return true, cx.tap_for_click(e)
end

-- A plain click on an entity whose clicks are routed (command_exec
-- tap_takes_click: J.T.'s ice in any state, J.T. dying, the KRF/KRO level
-- objects of TASK-269a): the game's click
-- runs for its selection and sound, the ui.clicked it sets is put back (a
-- local flag would count here only), and when the click counts now
-- (command_exec tap_for_click, the receivers' own tests) it goes to the host
-- as `tap`, which every side runs at the same tick. True when it took the
-- click. The autotest op tap clicks through here too (PickView:on_down).
function M.tap_click(game_gui, view, button_arg, x, y)
  local cx = package.loaded["mod.hooks.command_exec"]
  if type(cx) ~= "table" or type(cx.tap_takes_click) ~= "function"
      or type(cx.tap_for_click) ~= "function" then
    return false
  end
  local found, e = pcall(entity_at_click, game_gui, x, y)
  if not found or type(e) ~= "table" or type(e.ui) ~= "table" then return false end
  local checked, takes, body = pcall(tap_check, cx, e)
  if not checked or not takes then return false end
  local old = e.ui.clicked
  local ok, err = pcall(M._original_pickview_on_down, view, button_arg, x, y)
  e.ui.clicked = old
  if not ok then log.error("tap click failed: %s", tostring(err)) end
  if body then
    log.debug("TAP sent by P%d: %s id=%s holder=%s boss=%s obj=%s #%s", local_pid(),
      tostring(e.template_name), tostring(e.id), tostring(body.holder_id),
      tostring(body.boss_id), tostring(body.obj), tostring(body.n))
    lockstep.send_game_command("tap", body)
  end
  return true
end

--------------------------------------------------------------------------------
-- Sunray aim (TASK-135)
--------------------------------------------------------------------------------

-- Host ids are below CLIENT_ID_OFFSET (100000); a target_id above is not sent.
local AIM_MAX_TARGET_ID = 99999

-- The id of the enemy the game's own check finds at p (the click's
-- can_select_point_fn, scripts.tower_sunray.can_select_point), or nil.
local function aim_target_id(sel, p, store)
  local fn = sel.user_selection.can_select_point_fn
  if type(fn) ~= "function" then return nil end   -- the Neptune shrine: a point
  local e = fn(sel, p.x, p.y, store)
  local id = type(e) == "table" and e.id
  if type(id) == "number" and id >= 1 and id <= AIM_MAX_TARGET_ID and id == math.floor(id) then
    return id
  end
  return nil
end

-- A map click in point mode after a tw_buy_attack button (TASK-170; KRF
-- tower_pirate_camp): the game's click runs for its check, invalid cross and
-- deselect (:6452-6465); the in_progress and new_pos it sets are put back, and
-- the accepted point goes to the host as buy_attack {holder_id, arg, x, y
-- (whole pixels)}, which every side runs at the same tick (command_exec).
local function buy_point_click(game_gui, view, button_arg, x, y, sel, bp)
  local us = sel.user_selection
  local holder_id = type(sel.tower) == "table" and sel.tower.holder_id
  if type(us) ~= "table" or not holder_id then
    M._buy_point = nil
    return false
  end
  local old_pos, old_prog = us.new_pos, us.in_progress
  local ok, err = pcall(M._original_pickview_on_down, view, button_arg, x, y)
  local p = us.new_pos
  if p ~= old_pos then
    us.new_pos, us.in_progress = old_pos, old_prog
    M._buy_point = nil
    if type(p) == "table" and type(p.x) == "number" and type(p.y) == "number" then
      local body = { holder_id = holder_id, arg = bp.arg,
        x = math.floor(p.x + 0.5), y = math.floor(p.y + 0.5) }
      log.info("Intercepted buy attack %s: holder %s at (%d,%d)", tostring(body.arg),
        tostring(holder_id), body.x, body.y)
      lockstep.send_game_command("buy_attack", body)
    end
  end
  if not ok then log.error("buy attack click failed: %s", tostring(err)) end
  return true
end

-- A map click in point mode on a selected tower with a point check (level 9's
-- sunray, the only one in KR1: tw_point, all-desktop/game_gui.lua:6962-6970).
-- The game's click runs for its check, invalid cross and deselect
-- (:6452-6465); the new_pos it sets is put back, because a local aim would
-- fire on this side only, and the accepted point goes to the host as
-- set_tower_point {holder_id, x, y (whole pixels), target_id}, which every
-- side runs at the same tick (command_exec aim.run). True when it took the
-- click. After a tw_buy_attack button the click is buy_point_click's.
-- TASK-334: also this game's aim tower with no point check (KRF's Neptune
-- shrine; the game takes any point, game_gui.lua:6455): the same path, no
-- target_id.
function M.aim_click(game_gui, view, button_arg, x, y)
  local sel = game_gui.selected_entity
  local bp = M._buy_point
  if bp and sel ~= nil and bp.e == sel then
    return buy_point_click(game_gui, view, button_arg, x, y, sel, bp)
  end
  local us = type(sel) == "table" and sel.user_selection
  if type(us) ~= "table" or type(sel.tower) ~= "table" or sel.tower.holder_id == nil
      or not (type(us.can_select_point_fn) == "function"
        or (AIM_TOWER ~= nil and sel.template_name == AIM_TOWER)) then
    return false
  end
  local old = us.new_pos
  local ok, err = pcall(M._original_pickview_on_down, view, button_arg, x, y)
  local p = us.new_pos
  if p ~= old then
    us.new_pos = old
    if type(p) == "table" and type(p.x) == "number" and type(p.y) == "number" then
      local body = { holder_id = sel.tower.holder_id,
        x = math.floor(p.x + 0.5), y = math.floor(p.y + 0.5) }
      local store = type(game_gui.game) == "table" and game_gui.game.store
      local found, tid = pcall(aim_target_id, sel, p, store)
      if found and tid then body.target_id = tid end
      log.debug("AIM sent by P%s: holder %s at (%s,%s) target %s", tostring(local_pid()),
        tostring(body.holder_id), tostring(body.x), tostring(body.y), tostring(body.target_id))
      lockstep.send_game_command("set_tower_point", body)
    end
  end
  if not ok then log.error("aim click failed: %s", tostring(err)) end
  return true
end

--------------------------------------------------------------------------------
-- PickView Hook (hero movement)
--------------------------------------------------------------------------------

function M.try_hook_pickview()
  if M._pickview_hooked and gui_part("pickview") == M._pickview_obj then return end
  if not mp_active() then return end

  local ok, err = pcall(function()
    local game_gui = package.loaded["game_gui"]
        or package.loaded["all-desktop.game_gui"]
        or rawget(_G, "game_gui")

    if not game_gui or not game_gui.pickview then
      for name, mod in pairs(package.loaded) do
        if type(mod) == "table" and mod.pickview then
          game_gui = mod
          break
        end
      end
    end

    if not game_gui or not game_gui.pickview then return end

    local pickview = game_gui.pickview
    if pickview._mp_hooked then
      M._pickview_hooked = true
      M._pickview_obj = pickview
      return
    end

    M._original_pickview_on_down = pickview.on_down

    pickview.on_down = function(self, button_arg, x, y)
      local current_mode = game_gui.mode or ""

      if button_arg ~= 1 then
        return M._original_pickview_on_down(self, button_arg, x, y)
      end

      -- Play lock: a power is fired by this click (PickView:on_down), so
      -- refuse it here and drop the power selection.
      local power_n = power_mode_number(current_mode)
      if power_n and M.block_until_heroes_in("power " .. power_n) then
        pcall(function()
          game_gui:set_mode()
          local btn = game_gui["power_" .. power_n]
          if btn and btn.set_mode then btn:set_mode("default") end
        end)
        return
      end

      -- W17A SH-R8: a bag item click never runs the game's fire path
      -- (game_gui.lua:6491-6502 inserts user_item_* here and fire_item
      -- writes slot.bag, gold and lives); it goes to the host instead.
      if current_mode == (rawget(_G, "GUI_MODE_BAG_ITEM") or "BAG_ITEM") then
        M.bag_item_click(game_gui, x, y)
        return
      end

      local sel = game_gui.selected_entity

      -- Barracks rally (TASK-071): the game's click code checks the point
      -- and sets barrack.rally_pos / rally_new on this side only
      -- (all-desktop/game_gui.lua:6413-6432). Let it run for its checks, flag
      -- and sound, put the two fields back, and send the accepted point as
      -- set_rally, which every side applies at the tick it runs.
      if current_mode == (rawget(_G, "GUI_MODE_RALLY_TOWER") or "RALLY_TOWER")
          and sel and type(sel.barrack) == "table" and sel.tower and sel.tower.holder_id then
        local b = sel.barrack
        local old_pos, old_new = b.rally_pos, b.rally_new
        local ok, err = pcall(M._original_pickview_on_down, self, button_arg, x, y)
        local p = b.rally_pos
        if p ~= old_pos then
          b.rally_pos, b.rally_new = old_pos, old_new
          -- Whole pixels: the host runs its own copy, the client the JSON one.
          -- Rounded toward the ellipse centre on each axis, so a point the
          -- game accepted stays inside the range command_exec checks (the
          -- click read pos and range_offset, game_gui.lua:6418; KR1 centres
          -- are whole numbers).
          local off = sel.tower.range_offset
          local cx, cy = sel.pos.x + off.x, sel.pos.y + off.y
          local rx = p.x > cx and math.floor(p.x) or math.ceil(p.x)
          local ry = p.y > cy and math.floor(p.y) or math.ceil(p.y)
          log.info("Intercepted barracks rally: holder %s pos (%d,%d)",
            tostring(sel.tower.holder_id), rx, ry)
          lockstep.send_game_command("set_rally", {
            holder_id = sel.tower.holder_id, rally_x = rx, rally_y = ry,
          })
        end
        if not ok then log.error("rally click failed: %s", tostring(err)) end
        return
      end

      -- Sunray aim (TASK-135): the accepted point goes to the host as
      -- set_tower_point.
      if current_mode == (rawget(_G, "GUI_MODE_SELECT_POINT") or "SELECT_POINT")
          and mp_active() and M.aim_click(game_gui, self, button_arg, x, y) then
        return
      end

      local is_hero_rally = false

      if type(current_mode) == "string" and current_mode:find("RALLY") then
        is_hero_rally = true
      end
      if current_mode == 4 then
        is_hero_rally = true
      end
      if sel and sel.hero then
        is_hero_rally = true
      end

      if is_hero_rally and sel and sel.hero and sel.template_name then
        local sel_template = sel.template_name
        local owner_pid = nil

        for pid = 1, player_count() do
          if hero.get_player_hero(pid) == sel_template then
            owner_pid = pid
            break
          end
        end

        -- Another player's hero, selected to look at (TASK-361 rule 5): the
        -- click deselects it and does nothing else; nothing moves.
        if owner_pid and owner_pid ~= local_pid() then
          log.debug("Partner hero deselected: P%d clicked with P%d's hero (%s)",
              local_pid(), owner_pid, sel_template)
          pcall(function() game_gui:deselect_entity() end)
          return
        end

        if M.block_until_heroes_in("hero move") then
          pcall(function() game_gui:deselect_entity() end)
          return
        end

        local wx, wy = 0, 0
        pcall(function()
          wx, wy = game_gui:u2g({x = x, y = y})
        end)

        log.info("INTERCEPTED hero move: %s to (%s, %s)", sel.template_name, tostring(wx), tostring(wy))
        lockstep.send_move_hero(sel.template_name, wx, wy)
      end

      -- A plain click on J.T.'s ice or dying body goes to the host as `tap`
      -- (TASK-134).
      if mp_active() and plain_click_mode(current_mode)
          and M.tap_click(game_gui, self, button_arg, x, y) then
        return
      end

      -- Power 3 (KRO, TASK-268): the game's point check reads HUD portrait
      -- 1's hero (all-desktop/game_gui.lua:6481-6490), P1's on every side.
      -- Check this player's own hero's ultimate, then put the list back.
      if power_n == 3 and mp_active() then
        local store = game_gui.game and game_gui.game.store
        local own = store and util.find_hero_by_template(store, hero.get_player_hero(local_pid()))
        if own then
          local saved = game_gui.heroes
          game_gui.heroes = { { hero_id = own.id } }
          -- A client's Rag: his check needs U.find_enemies_in_range, nil on
          -- a client by design, so this click checks only the point
          -- (command_exec.ultimate_click_check; the host does the same).
          local cx = package.loaded["mod.hooks.command_exec"]
          local ut, point_fn
          if not lockstep.is_host and cx and cx.ultimate_click_check then
            local found, t, fn = pcall(cx.ultimate_click_check, own)
            if found then ut, point_fn = t, fn end
          end
          local own_fn = ut and ut.can_fire_fn
          if ut then ut.can_fire_fn = point_fn end
          local ok, err = pcall(M._original_pickview_on_down, self, button_arg, x, y)
          if ut then ut.can_fire_fn = own_fn end
          game_gui.heroes = saved
          if not ok then log.error("power 3 click failed: %s", tostring(err)) end
          return
        end
      end

      return M._original_pickview_on_down(self, button_arg, x, y)
    end

    pickview._mp_hooked = true
    M._pickview_hooked = true
    M._pickview_obj = pickview
    log.info("PickView on_down HOOKED for hero movement!")
  end)
end

--------------------------------------------------------------------------------
-- Start Level Hook (P1 → P2 sync)
--------------------------------------------------------------------------------

function M.try_hook_start_level()
  if M._start_level_hooked then return end
  if not mp_active() then return end
  if local_pid() ~= 1 then return end

  local ok = pcall(function()
    local screen_map = util.find_screen_map()
    if not screen_map or not screen_map.start_level then return end

    if screen_map._mp_start_level_hooked then
      M._original_start_level = screen_map._mp_original_start_level
      M._start_level_hooked = true
      return
    end

    M._original_start_level = screen_map.start_level
    screen_map._mp_original_start_level = screen_map.start_level

    screen_map.start_level = function(self, level_idx, level_mode)
      if rawget(_G, "_mp_start_executing") then
        return screen_map._mp_original_start_level(self, level_idx, level_mode)
      end

      log.info("P1 starting level %d mode %d - syncing to P2", level_idx, level_mode)

      -- The level must be open in the host's own co-op save (design rule 8,
      -- TASK-145); a peer's save never opens or blocks it. Protected so a
      -- broken save can never throw out of the host's click. If it throws,
      -- the level starts.
      if mp_active() then
        local save_sync_ok, save_sync = pcall(require, "mod.coop.save_sync")
        if save_sync_ok and save_sync then
          local check_ok, open = pcall(save_sync.host_has_level, level_idx)
          if not check_ok then
            log.error("Level unlock check failed (%s); starting level %s unchecked",
              (tostring(open):sub(1, 160):gsub("%c", " ")), tostring(level_idx))
          elseif not open then
            rawset(_G, "_mp_last_ping", "This level isn't open on your co-op save")
            rawset(_G, "_mp_last_ping_frame", rawget(_G, "_mp_frame") or 0)
            log.info("BLOCKED level %s start: not open on the host's co-op save",
              tostring(level_idx))
            return  -- Don't start the level
          end
        end
      end

      -- Difficulty (TASK-059): the host's own value at its own click, the
      -- one start_level hands the level (all-desktop/screen_map.lua:1078).
      -- Unusable (nil, not 1 to 3): both sides play DIFFICULTY_FALLBACK.
      local ce = require("mod.hooks.command_exec")
      local difficulty = type(self.user_data) == "table" and self.user_data.difficulty or nil
      local fallback = not ce.is_difficulty(difficulty)
      if fallback then
        log.error("Host difficulty unusable (%s): level %s plays and sends %d",
          type(difficulty), tostring(level_idx), DIFFICULTY_FALLBACK)
        difficulty = DIFFICULTY_FALLBACK
      end

      if mp_active() then
        -- TASK-387c (fuse.md 4c, H4-H6): each player's hero resolved for
        -- this campaign, never the raw stored selections. Protected: a
        -- failure sends the stored ones as before (one error line).
        local selections
        local ok_r, err_r = pcall(function()
          selections = require("mod.coop.hero_picks").start_selections(lockstep)
        end)
        if not ok_r or type(selections) ~= "table" then
          log.error("Start heroes not resolved (%s); sending the stored picks",
            (tostring(err_r):sub(1, 120):gsub("%c", " ")))
          selections = hero.get_all_selections()
        end
        -- Gather local hero status
        local hero_statuses = {}
        pcall(function()
          local sm = util.find_screen_map()
          if sm and sm.user_data and sm.user_data.heroes then
            local my_hero = hero.get_player_hero(local_pid()) or sm.user_data.heroes.selected
            local status = sm.user_data.heroes.status and sm.user_data.heroes.status[my_hero]
            if status then
              hero_statuses[tostring(local_pid())] = {
                hero = my_hero,
                xp = status.xp or 0,
                skills = status.skills or {},
              }
            end
          end
        end)

        local packet = {
          action = "game_cmd",
          pid = local_pid(),
          cmd_type = "start_battle",
          cmd_data = {
            level_idx = level_idx,
            level_mode = level_mode or 1,
            level_difficulty = difficulty,
            hero_selections = selections,
            hero_statuses = hero_statuses,
            -- TASK-031 case 2: the round id our lockstep.init gives this
            -- level; the client takes it, so both sync starts expect it.
            round_id = (lockstep._sync_round_id or 0) + 1,
            -- TASK-387c: the host's running game ("kr1", "kr2"); a client
            -- on another one travels there first (command_exec).
            campaign = ce.running_campaign(),
          },
          ts = os.time(),
        }
        -- W16B (R6): the rebalance descriptor; fail closed, no start without it.
        local ok_rb, stamped = pcall(function()
          return require("mod.coop.rebal_wire").stamp_start(packet.cmd_data)
        end)
        if not ok_rb or stamped ~= true then
          log.error("BLOCKED level %s start: rebalance stamp failed (%s)", tostring(level_idx),
            (tostring(stamped):sub(1, 120):gsub("%c", " ")))
          rawset(_G, "_mp_last_ping", "Rebalance data not ready, level not started")
          rawset(_G, "_mp_last_ping_frame", rawget(_G, "_mp_frame") or 0)
          return  -- Don't start the level
        end
        -- TASK-429c: the stage's thunder_level, from the host's own lobby.
        pcall(lockstep.stamp_start_thunder, packet.cmd_data)
        if transport then
          transport.send(protocol.encode(packet))
        end
        log.info("Sent start_battle to peer: level %s mode %s difficulty %d round_id %d"
          .. " campaign %s", tostring(level_idx), tostring(level_mode or 1), difficulty,
          packet.cmd_data.round_id, packet.cmd_data.campaign)
      end

      rawset(_G, "_mp_reset_hooks_pending", true)
      local director = package.loaded["director"]
      local before = type(director) == "table" and director.next_item_args or nil
      local result = screen_map._mp_original_start_level(self, level_idx, level_mode)
      -- The host plays what it sent: its own value goes to the level as
      -- always; the fallback is set on this start's args (slot not written).
      if fallback then
        ce.set_start_difficulty(director, before, level_idx, level_mode, difficulty)
      end
      return result
    end

    screen_map._mp_start_level_hooked = true
    M._start_level_hooked = true
    log.info("screen_map:start_level hooked!")
  end)
end

--------------------------------------------------------------------------------
-- Go To Map Hook (quit sync)
--------------------------------------------------------------------------------

function M.try_hook_go_to_map()
  if M._go_to_map_hooked then return end
  if not mp_active() then return end

  local ok = pcall(function()
    local game_gui = package.loaded["all-desktop.game_gui"]
        or package.loaded["game_gui"]
    if not game_gui or not game_gui.go_to_map then return end

    if game_gui._mp_go_to_map_hooked then
      M._original_go_to_map = game_gui._mp_original_go_to_map
      M._go_to_map_hooked = true
      return
    end

    M._original_go_to_map = game_gui.go_to_map
    game_gui._mp_original_go_to_map = game_gui.go_to_map

    -- A player's quit (pause menu Quit, defeat Quit, victory Continue, all
    -- game_gui:go_to_map) asks the team (V1, V9). The host's pass sends
    -- quit_level and leaves with _mp_quit_executing set (327a).
    game_gui.go_to_map = function(self, ...)
      if rawget(_G, "_mp_quit_executing") then
        return game_gui._mp_original_go_to_map(self, ...)
      end
      -- Leaving with nobody to ask (not co-op, or the card's "run"): the
      -- hooks reset as on any exit before TASK-327c (lockstep.reset_hooks).
      if not mp_active() or M.request_vote("quit") == "run" then
        rawset(_G, "_mp_reset_hooks_pending", true)
        return game_gui._mp_original_go_to_map(self, ...)
      end
    end

    game_gui._mp_go_to_map_hooked = true
    M._go_to_map_hooked = true
    log.info("game_gui:go_to_map HOOKED for quit sync!")
  end)
end

-- A forced exit, not a choice (V1: the sync-start timeout, a guard's
-- refusal): today's direct quit_level to the peers, then the map.
-- Returns left, told, err: the game's go_to_map ran without an error, the
-- peers were sent quit_level, and its error when it threw.
function M.quit_now(game_gui, why)
  local told = false
  if mp_active() and transport then
    local packet = {
      action = "game_cmd",
      pid = local_pid(),
      cmd_type = "quit_level",
      cmd_data = {},
      ts = os.time(),
    }
    told = transport.send(protocol.encode(packet)) ~= false
  end
  log.info("QUIT forced (%s): peers told=%s", tostring(why), tostring(told))
  rawset(_G, "_mp_reset_hooks_pending", true)
  local original = game_gui._mp_original_go_to_map or game_gui.go_to_map
  rawset(_G, "_mp_quit_executing", true)
  local ok, err = pcall(original, game_gui)
  rawset(_G, "_mp_quit_executing", false)
  if not ok then log.debug("QUIT forced (%s) failed: %s", tostring(why), tostring(err)) end
  return ok, told, err
end

--------------------------------------------------------------------------------
-- Votes (TASK-327c; V9 protocol, the host side is 327a)
--------------------------------------------------------------------------------

-- Asks the team through the card (mod/ui/vote_card.lua, 327b): "run" when
-- there is nobody to ask (the caller runs the action now), "sent" / "busy" /
-- "error" when the caller does nothing (V2, V3, V9).
function M.request_vote(action, args)
  local ok, r = pcall(function() return require("mod.ui.vote_card").request(action, args) end)
  if not ok then
    log.error("VOTE request %s failed: %s", tostring(action), tostring(r))
    return "error"
  end
  log.info("VOTE request %s by P%d: %s", tostring(action), local_pid(), tostring(r))
  return r
end

--------------------------------------------------------------------------------
-- Restart (TASK-327c): a click asks the team; a passed vote restarts everyone
--------------------------------------------------------------------------------

-- name -> fn(store, info): a reset to run before game:restart on every side
-- (V8; pause_sync and the vote state register theirs in 327a).
function M.add_restart_reset(name, fn)
  M._restart_resets[name] = fn
end

-- Every Restart button calls game_gui:restart_game (all-desktop/
-- game_gui.lua:552, :3941, :4142, :4340; the function :1522).
function M.try_hook_restart_game()
  if M._restart_hooked then return end
  if not mp_active() then return end
  local game_gui = package.loaded["all-desktop.game_gui"] or package.loaded["game_gui"]
  if type(game_gui) ~= "table" or type(game_gui.restart_game) ~= "function" then return end
  if not game_gui._mp_original_restart_game then
    game_gui._mp_original_restart_game = game_gui.restart_game
    game_gui.restart_game = function(self, ...)
      if M._restart_executing or not mp_active() or M.request_vote("restart") == "run" then
        return game_gui._mp_original_restart_game(self, ...)
      end
    end
  end
  M._restart_hooked = true
  log.info("game_gui:restart_game HOOKED for restart votes")
end

-- The restart itself, on every side (V6 host after its epoch and broadcast,
-- V7 joiner after the epoch check; both 327a): the card closed, the V8
-- resets in name order, the game unpaused, then the game's own
-- restart_game. info = {epoch, by}.
function M.run_restart(info)
  local game_gui = package.loaded["all-desktop.game_gui"] or package.loaded["game_gui"]
  local store = type(game_gui) == "table" and game_gui.game and game_gui.game.store
  if type(store) ~= "table" then
    log.error("RESTART not run: no level")
    return false
  end
  info = type(info) == "table" and info or {}
  local ok_c, err_c = pcall(function() require("mod.ui.vote_card").close("restart") end)
  if not ok_c then log.error("RESTART card close failed: %s", tostring(err_c)) end
  local names = {}
  for name in pairs(M._restart_resets) do names[#names + 1] = name end
  table.sort(names)
  for _, name in ipairs(names) do
    local ok, err = pcall(M._restart_resets[name], store, info)
    if not ok then log.error("RESTART reset %s failed: %s", name, tostring(err)) end
  end
  -- TASK-486: game:restart empties the store (all/simulation.lua:11-25); every
  -- player's hero is spawned again, with its intro and play lock, as at a level
  -- entry (lockstep.reset_hooks).
  local ok_h, err_h = pcall(hero_spawn.reset_hero_spawning)
  if not ok_h then log.error("RESTART hero spawn reset failed: %s", tostring(err_h)) end
  store.paused = false
  local original = game_gui._mp_original_restart_game or game_gui.restart_game
  M._restart_executing = true
  local ok, err = pcall(original, game_gui)
  M._restart_executing = false
  -- W16B (TASK-712 R8): game:restart reset player_gold and the entities
  -- after the "rebal" reset ran; the floor lift and hero sweep again.
  if ok then pcall(function() require("mod.coop.rebal_wire").post_restart(store) end) end
  log.info("RESTART run epoch=%s by P%s: %d resets, %s", tostring(info.epoch),
    tostring(info.by), #names, ok and "restarted" or ("failed: " .. tostring(err)))
  return ok
end

--------------------------------------------------------------------------------
-- Hero Room Hook
--------------------------------------------------------------------------------

-- TASK-667: Frontiers' and Origins' own room (HeroRoomView) has no
-- select_hero: its Select is select_but.on_click (all-desktop/
-- screen_map.lua:5374), which sets heroes.selected (:5394) and saves the
-- slot. The select_hero flow below for it: a hero another player holds is
-- blocked, else the room's own Select, then the pick for the running game.
-- Only the game's own class (a hero_pages page is a private-env copy that
-- sends its own pick); the original stays on the button.
function M.hook_native_select(screen_map, hero_room)
  local klass = rawget(_G, "HeroRoomView")
  if type(klass) ~= "table" or hero_room.class ~= klass then return end
  local but = hero_room.select_but
  if type(but) ~= "table" or type(but.on_click) ~= "function" or but._mp_select_hooked then
    return
  end
  local original = but.on_click
  but._mp_original_on_click = original
  but._mp_select_hooked = true
  but.on_click = function(...)
    local rows = screen_map.hero_data
    local hd = type(rows) == "table" and rows[hero_room.selected_index] or nil
    local name = type(hd) == "table" and type(hd.name) == "string" and hd.name or nil
    if mp_active() and name then
      for pid, tmpl in pairs(hero.player_heroes) do
        if tmpl == name and pid ~= local_pid() then
          rawset(_G, "_mp_last_ping", "TAKEN BY P" .. pid .. "!")
          rawset(_G, "_mp_last_ping_frame", rawget(_G, "_mp_frame") or 0)
          log.info("Hero Room: BLOCKED %s (already taken by P%d)", name, pid)
          return
        end
      end
    end
    local r = original(...)
    local ud = screen_map.user_data
    local sel = type(ud) == "table" and type(ud.heroes) == "table" and ud.heroes.selected
    if mp_active() and name and sel == name then
      hero.set_player_hero(local_pid(), name)
      lockstep.send_hero_select(name)
      local game = nil
      local ok_p, err_p = pcall(function()
        local hp = require("mod.coop.hero_picks")
        game = hp.running()
        hp.on_local_pick(name, game)
      end)
      if not ok_p then log.error("Hero pick not noted: %s", tostring(err_p):sub(1, 120)) end
      log.info("Hero Room (%s): selected %s, synced to peer", tostring(game), name)
    end
    return r
  end
  log.info("Hero Room: native Select hooked (%s)", tostring(rawget(_G, "KR_GAME")))
end

function M.try_hook_hero_room()
  if M._hero_room_hooked then return end
  if not mp_active() then return end

  local ok = pcall(function()
    local screen_map = util.find_screen_map()
    if not screen_map or not screen_map.hero_room then return end

    local hero_room = screen_map.hero_room
    if hero_room._mp_select_hero_hooked then
      M._hero_room_hooked = true
      return
    end

    local original_select = hero_room.select_hero
    hero_room._mp_original_select_hero = original_select

    hero_room.select_hero = function(self, name, silent)
      -- Block duplicate hero selection in multiplayer
      if mp_active() and name then
        for pid, tmpl in pairs(hero.player_heroes) do
          if tmpl == name and pid ~= local_pid() then
            rawset(_G, "_mp_last_ping", "TAKEN BY P" .. pid .. "!")
            rawset(_G, "_mp_last_ping_frame", rawget(_G, "_mp_frame") or 0)
            log.info("Hero Room: BLOCKED %s (already taken by P%d)", name, pid)
            return  -- Don't call original, don't select
          end
        end
      end
      original_select(self, name, silent)
      if mp_active() and name then
        hero.set_player_hero(local_pid(), name)
        lockstep.send_hero_select(name)
        -- TASK-387c (fuse.md 4c H1/H3): the current pick, sent ahead with
        -- this campaign as its home pick.
        local ok_p, err_p = pcall(function()
          require("mod.coop.hero_picks").on_local_pick(name)
        end)
        if not ok_p then log.error("Hero pick not noted: %s", tostring(err_p):sub(1, 120)) end
        log.info("Hero Room: selected %s, synced to peer", name)
      end
    end

    local original_deselect = hero_room.deselect_hero
    hero_room._mp_original_deselect_hero = original_deselect

    hero_room.deselect_hero = function(self, name)
      original_deselect(self, name)
      if mp_active() then
        hero.set_player_hero(local_pid(), nil)
        lockstep.send_hero_select("")
        -- TASK-387c r3 (WARDEN-295 1): no current pick any more (4c H1).
        local ok_d, err_d = pcall(function()
          require("mod.coop.hero_picks").on_local_deselect()
        end)
        if not ok_d then log.error("Hero deselect not noted: %s", tostring(err_d):sub(1, 120)) end
        log.info("Hero Room: deselected hero, synced to peer")
      end
    end

    M.hook_native_select(screen_map, hero_room)
    hero_room._mp_select_hero_hooked = true
    M._hero_room_hooked = true
    log.info("Hero Room hooked for multiplayer hero sync!")
  end)
end

--------------------------------------------------------------------------------
-- Wave Controls Hook (play lock: flag click, next-wave button, hotkey)
--------------------------------------------------------------------------------

-- TASK-361 (docs/design/hero-select-key.md rules 1, 3, 4): in multiplayer
-- SPACE clicks this player's own portrait (hero.own_portrait), never
-- heroes[1] as the game's key does (all-desktop/game_gui.lua:990-993). The
-- key path skips the disabled check a mouse click gets, so a portrait the
-- game disabled on death (:2013-2021) does nothing here. Returns true when
-- the key was SPACE and is handled; hero_1/hero_2 stay the game's (portrait
-- N = player N's hero; the pickview hook guards moves).
function M.hero_key(gui, key, isrepeat)
  if isrepeat or not mp_active() or gui.keys_disabled
      or key ~= (rawget(_G, "KEYPRESS_SPACE") or "space") then
    return false
  end
  -- The game's chain tries an enabled power with that key first (:984-989).
  local ks = gui.key_shortcuts or {}
  for n = 1, 3 do
    local btn = gui["power_" .. n]
    if key == ks["pow_" .. n] and (n < 3 or rawget(_G, "IS_KR3")) and type(btn) == "table"
        and btn.is_disabled and not btn:is_disabled() then
      return false
    end
  end
  local pid = local_pid()
  local portrait, e = hero.own_portrait(gui, pid)
  local result
  if not portrait then
    result = "nothing(none)"
  elseif portrait:is_disabled() or (e.health and e.health.dead
      and not (e.info and e.info.hero_portrait_always_on)) then
    result = "nothing(dead)"
  else
    result = gui.selected_entity == e and "deselect" or tostring(e.template_name)
    local ok, err = pcall(portrait.on_click, portrait, 1, 0, 0)
    if not ok then log.error("hero key click failed: %s", tostring(err)) end
  end
  log.info("HEROKEY pid=%d key=space -> %s", pid, result)
  return true
end

-- Wraps WaveFlag/NextWaveButton on_click (class methods; middleclass passes
-- them to existing instances) and game_gui.keypressed for the wave keys
-- and SPACE (hero_key).
-- Originals are kept on the class / module objects, so this runs once.
function M.try_hook_wave_controls()
  if M._wave_controls_hooked then return end
  if not mp_active() then return end

  local game_gui = package.loaded["all-desktop.game_gui"] or package.loaded["game_gui"]
  if not game_gui or type(game_gui.keypressed) ~= "function" then return end

  for _, cls_name in ipairs({ "WaveFlag", "NextWaveButton" }) do
    local cls = rawget(_G, cls_name)
    if type(cls) == "table" and type(cls.on_click) == "function"
        and not cls._mp_original_on_click then
      local original = cls.on_click
      cls._mp_original_on_click = original
      cls.on_click = function(self, ...)
        if M.block_until_heroes_in("wave call (" .. cls_name .. ")") then return end
        return original(self, ...)
      end
    end
  end

  if not game_gui._mp_original_keypressed then
    local original = game_gui.keypressed
    game_gui._mp_original_keypressed = original
    game_gui.keypressed = function(self, key, isrepeat)
      if not isrepeat and not self.keys_disabled and is_wave_key(self, key)
          and self.next_wave_button and not self.next_wave_button:is_disabled()
          and M.block_until_heroes_in("wave call (hotkey)") then
        return
      end
      if M.hero_key(self, key, isrepeat) then return end
      return original(self, key, isrepeat)
    end
  end

  M._wave_controls_hooked = true
  log.info("Wave controls hooked for the play lock")
end

--------------------------------------------------------------------------------
-- Wave Trigger Intercept
--------------------------------------------------------------------------------

function M.intercept_wave_trigger()
  if not mp_active() then return end

  pcall(function()
    local game_gui = package.loaded["all-desktop.game_gui"]
        or package.loaded["game_gui"]
    if not game_gui or not game_gui.game or not game_gui.game.store then return end

    local store = game_gui.game.store
    -- A call held until this side offers its group arms the flag here, with
    -- its guard, so the check below doesn't take it for a click (TASK-124).
    require("mod.hooks.command_exec").apply_held_wave_call(store)
    if store.send_next_wave == true then
      local exec_until = rawget(_G, "_mp_wave_exec_until") or 0
      local frame = rawget(_G, "_mp_frame") or 0
      if frame < exec_until then return end

      -- Play lock backstop (a call that got past the wave control hooks)
      if M.block_until_heroes_in("wave call") then
        store.send_next_wave = false
        restore_wave_flags(game_gui)
        return
      end

      -- No group offered: nothing would consume the flag, so drop it rather
      -- than call whatever group comes next (TASK-124).
      local offered = store.next_wave_group_ready
      if type(offered) ~= "table" then
        store.send_next_wave = false
        return
      end

      -- The call names the group it was made for; the call_wave handler
      -- drops it once that group has gone out. A flag click asks the team
      -- (V1); the host issues call_wave on a pass (327a).
      log.info("Intercepted wave trigger - asking the team")
      store.send_next_wave = false
      if M.request_vote("call_wave", {group = offered.group_idx}) == "run" then
        lockstep.send_game_command("call_wave", {group = offered.group_idx})
      else
        restore_wave_flags(game_gui)   -- the flag again if the vote fails
      end
    end
  end)
end

--------------------------------------------------------------------------------
-- Pending Level Start
--------------------------------------------------------------------------------

-- The pending start comes from a checked start_battle (command_exec ready
-- path): {idx, mode, difficulty}. It starts on the host's difficulty or not
-- at all (TASK-059); _mp_start_executing is reset outside the pcall. It is
-- kept while there is no map yet or the map is on its way, and taken once
-- the map is the active screen (TASK-111); anywhere else the start refuses.
-- `at` is the os.clock of its packet (command_exec.held_start_ok).
function M.check_pending_level_start()
  local pending = rawget(_G, "_mp_pending_level")
  if not pending then return end
  local ce = require("mod.hooks.command_exec")
  -- Dropped once its co-op session is over or it is too old (S111-4).
  local held = type(pending) == "table" and pending or {}
  if not ce.held_start_ok(held.at, held.idx, "pending") then
    rawset(_G, "_mp_pending_level", nil)
    return
  end
  local screen_map = util.find_screen_map()
  if ce.level_start_place(screen_map) == "wait" then return end
  rawset(_G, "_mp_pending_level", nil)
  if type(pending) ~= "table" or not ce.is_difficulty(pending.difficulty) then
    log.error("Pending level start dropped: no usable difficulty")
    return
  end
  rawset(_G, "_mp_start_executing", true)
  local ok, err = pcall(function()
    log.info("Executing pending level start: level=%d mode=%d difficulty=%d", pending.idx,
      pending.mode, pending.difficulty)
    ce.start_level_with_difficulty(screen_map, pending.idx, pending.mode, pending.difficulty,
      pending.round, pending.start)
  end)
  rawset(_G, "_mp_start_executing", false)
  if not ok then
    log.error("Pending level start failed: %s", (tostring(err):sub(1, 160):gsub("%c", " ")))
  end
end

--------------------------------------------------------------------------------
-- Harasser dodge wedge (TASK-233; vanilla Origins, both sides)
--------------------------------------------------------------------------------

-- Origins source, decompiled from the exe (kr3/... and KRO's own all/...;
-- the game's bytecode lines, as in tracebacks, are marked "bc"):
-- enemy_twilight_elf_harasser.update (kr3/game_scripts.lua:9778-9920, bc
-- 8903-9021) dodges only when `dodge.active and vis.bans ~= F_ALL` (:9792),
-- else it walks with SU.y_enemy_walk_until_blocked(..., function() return
-- this.dodge.active end) (:9875, bc 8983-8986). That walk returns false
-- before any step or yield while the function is true (all/script_utils.lua
-- :2753-2765), and the script's `if not cont` arm has no yield, so the loop
-- never yields and the game hangs (TASK-231/232; the watchdog's traceback
-- was at bc 8984). The state arises in one tick: a soldier's hit sets
-- dodge.active (all/script_utils.lua:131-147, unit_dodges), and a mage
-- bolt's alter reality (kr3/game_scripts.lua:15296-15300) queues
-- mod_teleport_mage on the harasser. The teleport's queue sets vis.bans =
-- F_ALL at once (all/scripts.lua:5714-5735), but its stun comes only with
-- the insert at the next tick (:5753-5765), and the harasser's coroutine
-- runs after both in that tick. The guard: in exactly that state, on every
-- side (the client inserts its own mod_teleport_mage and runs its harasser
-- copies' scripts too), the walk yields one tick and returns false as the
-- game's would. By
-- the next tick the teleport's stun holds the harasser, and its end (or a
-- refused insert's dequeue, :5737-5751) puts the bans back, so the game's
-- own dodge branch runs then.
local HARASSER = "enemy_twilight_elf_harasser"

-- The harasser's script would spin here: dodge waiting, every ban set, not
-- stunned or dead (the script's own checks before its walk).
function M.dodge_wedged(e)
  local f_all = rawget(_G, "F_ALL")
  return type(e) == "table" and e.template_name == HARASSER and f_all ~= nil
    and type(e.dodge) == "table" and e.dodge.active == true
    and type(e.vis) == "table" and e.vis.bans == f_all
    and not (type(e.unit) == "table" and e.unit.is_stunned)
    and not (type(e.health) == "table" and e.health.dead)
end

M._dodge_wedges = 0
-- Harassers already named at info (weak keys): one info line per entity,
-- the rest at debug.
M._dodge_wedge_seen = setmetatable({}, { __mode = "k" })

function M.try_hook_dodge_walk()
  local SU = package.loaded["script_utils"]
  if type(SU) ~= "table" or SU._mp_original_walk_until_blocked
      or type(SU.y_enemy_walk_until_blocked) ~= "function" then
    return
  end
  SU._mp_original_walk_until_blocked = SU.y_enemy_walk_until_blocked
  local guard = function(store, this, ignore_soldiers, func)
    if coroutine.running() and M.dodge_wedged(this) then
      M._dodge_wedges = M._dodge_wedges + 1
      local out = M._dodge_wedge_seen[this] and log.debug or log.info
      M._dodge_wedge_seen[this] = true
      out("DODGE WEDGE: %s id=%s dodge waiting with every ban set; one tick's yield (#%d)",
        HARASSER, tostring(this.id), M._dodge_wedges)
      coroutine.yield()
      return false, nil, nil
    end
    return SU._mp_original_walk_until_blocked(store, this, ignore_soldiers, func)
  end
  SU.y_enemy_walk_until_blocked = guard
  -- CM8 (TASK-314, S314T3-1): the function built here is the guard;
  -- mod/coop/guards.lua puts it back when something replaces it, and a
  -- co-op level is refused while it is missing.
  local gok, guards = pcall(require, "mod.coop.guards")
  if gok and type(guards) == "table" then
    guards.register("dodge_walk", SU, "y_enemy_walk_until_blocked", guard)
  end
end

-- CM8 (S314T3-2): when addons.lua's love.update wrapper has stopped (a
-- script replaced love.update), its guard check runs from here, and
-- guards.lua counts frame_check as a missing guard.
function M.guard_watchdog()
  local guards = package.loaded["mod.coop.guards"]
  local addons = package.loaded["mod.coop.addons"]
  if type(guards) == "table" and type(addons) == "table" and guards.watchdog() then
    addons.before_frame()
  end
end

--------------------------------------------------------------------------------
-- KRO L17 Malik's cage (TASK-337b-1)
--------------------------------------------------------------------------------
-- Power 1 on the cage's thunder_rect while it is ready frees Malik:
-- malik_slave_controller.fn_can_power (kr3/game_scripts.lua :22435-22443)
-- sets got_thunder as a side effect of the point check, and its update
-- (:22472-22530) then frees him and inserts hero_baby_malik (:22567). The
-- level asks it (kr3/data/levels/level17.lua:20-24), and the game asks the
-- level while the clicker's GUI checks the point (all-desktop/game_gui.lua
-- :6470; power_thunder_control.can_select_point, kr3/game_scripts.lua
-- :18179), so in co-op it would free him on the clicker's side only. In
-- multiplayer the level's check keeps got_thunder as it was
-- (try_hook_cage_check), and command_exec's use_power_1 run calls
-- M.free_cage at the net tick on every side. The autotest's point test
-- (actions.lua power_point_test) reads through M.cage_kept always.
local CAGE_CONTROLLER = "malik_slave_controller"
local CAGE_LEVELS = { kr3 = 17 }                 -- game -> level with a cage
-- The GUI's test before it asks the level (all-desktop/game_gui.lua:6470).
local CAGE_NF_POWER_1 = 128                      -- all/constants.lua:247
local CAGE_TERRAIN_CLIFF = 4                     -- all/constants.lua:194
local CAGE_TERRAIN_FAERIE = 1024                 -- all/constants.lua:197
local CAGE_PATH_WIDTH = 1.4285714285714286       -- game_gui.lua:6470

-- The cage controller of store's level, or nil (other games and levels, or
-- freed: its script removes it, kr3/game_scripts.lua :22584).
local function cage_controller(store)
  if type(store) ~= "table" or type(store.entities) ~= "table" or profile.is_kr1()
      or store.level_idx ~= CAGE_LEVELS[profile.game()] then
    return nil
  end
  for _, e in pairs(store.entities) do
    if type(e) == "table" and e.template_name == CAGE_CONTROLLER then return e end
  end
  return nil
end

-- fn(...) with the cage's got_thunder put back after it: the point check
-- without its side effect. fn's result; false (logged) when fn fails on a
-- cage level.
function M.cage_kept(store, fn, ...)
  local c = cage_controller(store)
  if not c then return fn(...) end
  local was = c.got_thunder
  local ok, res = pcall(fn, ...)
  c.got_thunder = was
  if not ok then
    log.error("cage point check failed: %s", tostring(res))
    return false
  end
  return res
end

-- In multiplayer the level's own check keeps the cage as it was. The
-- original stays on the level table; wrapped once.
function M.try_hook_cage_check()
  local game = gui_part("game")
  local store = type(game) == "table" and game.store or nil
  local level = type(store) == "table" and store.level or nil
  if type(level) ~= "table" or level._mp_original_fn_can_power
      or type(level.fn_can_power) ~= "function" or not cage_controller(store) then
    return
  end
  local original = level.fn_can_power
  level._mp_original_fn_can_power = original
  level.fn_can_power = function(self, st, power_id, pos)
    if not mp_active() then return original(self, st, power_id, pos) end
    return M.cage_kept(st, original, self, st, power_id, pos)
  end
  log.info("Cage check hooked (%s level %s)", tostring(profile.game()),
    tostring(store.level_idx))
end

local function is_finite(v)
  return type(v) == "number" and v - v == 0
end

-- use_power_1's run on every side at the net tick (command_exec): (wx, wy)
-- in the cage's thunder_rect (V.is_inside, klua/vector.lua:62) and the
-- click's test (no cliff or faerie cell, no power-1 path node near, so the
-- GUI would ask the level) set got_thunder, whatever ready_to_free is. The
-- cage reads got_thunder only inside a ready window (kr3/game_scripts.lua
-- :22476-22478, :22511-22521), so a side that runs the cast after its
-- window (a late command, or a click in the window's last ticks) frees
-- Malik at the start of its next one; every side ends freed. True when
-- got_thunder is set.
function M.free_cage(store, wx, wy)
  if not (is_finite(wx) and is_finite(wy)) then return false end
  local c = cage_controller(store)
  local P, GR = package.loaded["path_db"], package.loaded["grid_db"]
  if not (c and type(P) == "table" and type(GR) == "table") then
    return false
  end
  local r = c.thunder_rect
  local in_rect = type(r) == "table" and type(r.pos) == "table" and type(r.size) == "table"
    and wx >= r.pos.x and wx <= r.pos.x + r.size.x
    and wy >= r.pos.y and wy <= r.pos.y + r.size.y
  if not in_rect then return false end
  local ok, res = pcall(function()
    if GR:cell_is(wx, wy, CAGE_TERRAIN_CLIFF) or GR:cell_is(wx, wy, CAGE_TERRAIN_FAERIE)
        or P:valid_node_nearby(wx, wy, CAGE_PATH_WIDTH, CAGE_NF_POWER_1) then
      return false
    end
    return true
  end)
  if not ok then
    log.error("free_cage failed: %s", tostring(res))
    return false
  end
  if res ~= true then
    log.debug("CAGE KEPT: power 1 at (%d, %d) at tick %s, the click would not ask the level",
      math.floor(wx), math.floor(wy), tostring(store.tick))
    return false
  end
  -- Info once per cage (it leaves the store when freed); repeats at debug.
  local say = c.got_thunder == true and log.debug or log.info
  c.got_thunder = true
  say("CAGE FREE: power 1 at (%d, %d) frees Malik at tick %s, ready_to_free=%s",
    math.floor(wx), math.floor(wy), tostring(store.tick), tostring(c.ready_to_free == true))
  return true
end

--------------------------------------------------------------------------------
-- Update (call every frame — installs hooks as game objects become available)
--------------------------------------------------------------------------------

--------------------------------------------------------------------------------
-- TASK-702: KR1's 5-slot hero skills (mod/content/kr1_hero_skills.lua)
--------------------------------------------------------------------------------

local KR1_SKILLS_LOAD_KEY = "_mp_kr1_skills_original_load"   -- E field: the game's E:load
local REBAL_LOAD_KEY = "_mp_rebal_original_load"   -- E field: E:load under the rebal wrap
-- msgs tables already given the KR1 skill strings (a game switch puts in a
-- fresh one, fuse_switch commit:strings; TASK-665).
M._kr1_strings_done = setmetatable({}, { __mode = "k" })

local function kr1_skills_mod()
  local ok, ks = pcall(require, "mod.content.kr1_hero_skills")
  return ok and type(ks) == "table" and ks or nil
end

-- TASK-710 G3: Classic Co-op keeps KR1's shipped hero skills: no E:load
-- hook, no skill strings, and a hook already in place patches nothing.
local function classic_rules_on()
  local ok, on = pcall(function() return require("mod.coop.classic_rules").active() end)
  return ok and on == true
end

-- R4.1 on the templates of one E:load (each makes a new entities table,
-- all/entity_db.lua:12-26: the map's at screen_map.lua:204, a level's at
-- systems.lua:63), KR1 only. CC as game_templates.lua:76 has it.
local function patch_kr1_templates(E)
  if not profile.is_kr1() or type(E.entities) ~= "table" or classic_rules_on() then return end
  local ks = kr1_skills_mod()
  if not ks or type(ks.patch_templates) ~= "function" then return end
  local ok, n = pcall(ks.patch_templates, E.entities, function(name) return E:clone_c(name) end)
  if not ok then
    log.error("KR1 skills: templates not patched: %s", tostring(n))
  else
    log.debug("KR1 skills: %s hero templates patched", tostring(n))
  end
end

-- Wraps E:load once (the original kept on E) and gives each new msgs table
-- of the running locale the KR1 skill strings once. Every frame; cheap.
function M.try_hook_kr1_skills()
  if classic_rules_on() then return end
  local E = package.loaded["entity_db"]
  if type(E) == "table" and type(E.load) == "function" and not rawget(E, KR1_SKILLS_LOAD_KEY) then
    E[KR1_SKILLS_LOAD_KEY] = E.load
    E.load = function(self, ...)
      local r = E[KR1_SKILLS_LOAD_KEY](self, ...)
      local ok, err = pcall(patch_kr1_templates, self)
      if not ok then log.error("KR1 skills: patch failed: %s", tostring(err)) end
      return r
    end
    local ok, err = pcall(patch_kr1_templates, E)   -- the templates loaded before the hook
    if not ok then log.error("KR1 skills: patch failed: %s", tostring(err)) end
    log.info("KR1 skills: E:load hooked")
  end
  local i18n = package.loaded["i18n"]
  local msgs = type(i18n) == "table" and type(i18n.msgs) == "table"
    and i18n.msgs[i18n.current_locale] or nil
  if type(msgs) ~= "table" or M._kr1_strings_done[msgs] then return end
  M._kr1_strings_done[msgs] = true
  local ks = kr1_skills_mod()
  if not ks or type(ks.register_strings) ~= "function" then return end
  local ok, n = pcall(ks.register_strings, msgs)
  if ok then
    log.info("KR1 skills: %s strings added (%s)", tostring(n), tostring(i18n.current_locale))
  else
    log.error("KR1 skills: strings not added: %s", tostring(n))
  end
end

-- W16B (TASK-712): wraps E:load once, in every ruleset, so each new entities
-- table gets the rebalance templates (okr) or stays vanilla (Classic) right
-- after the load and before UP:patch_templates (all/systems.lua:63-72). Only
-- tables loaded after the hook: a running level's upgraded ones are kept.
function M.try_hook_rebal_templates()
  local E = package.loaded["entity_db"]
  if type(E) ~= "table" or type(E.load) ~= "function" or rawget(E, REBAL_LOAD_KEY) then
    return
  end
  E[REBAL_LOAD_KEY] = E.load
  E.load = function(self, ...)
    local r = E[REBAL_LOAD_KEY](self, ...)
    local ok, err = pcall(function() require("mod.coop.rebal_wire").templates(self) end)
    if not ok then log.error("REBAL templates hook failed: %s", tostring(err):sub(1, 160)) end
    return r
  end
  log.info("REBAL templates: E:load hooked")
end

--------------------------------------------------------------------------------
-- W17A (TASK-715 / TASK-718): shop, bag and gems hooks
--------------------------------------------------------------------------------

local SHOP_RULESET_OKR = "okr"   -- save_sync RULESET_OKR

-- SH-R13: the shop, bag and gems are on only in a One Kingdom session whose
-- ruleset latched for this store (save_sync _store_ruleset, set at game
-- start) is okr; the live value only when nothing was latched. Off on a
-- throw (fail closed).
local function shop_store_on(store)
  local ok, on = pcall(function()
    local fuse = require("mod.coop.fuse")
    if fuse.joined == nil then return false end
    local ss = package.loaded["mod.coop.save_sync"]
    local latched = type(ss) == "table" and type(ss._store_ruleset) == "table"
      and type(store) == "table" and ss._store_ruleset[store] or nil
    if latched ~= nil then return latched == SHOP_RULESET_OKR end
    return not fuse.is_classic()
  end)
  return ok and on == true
end

local function level_store()
  local game = gui_part("game")
  return type(game) == "table" and type(game.store) == "table" and game.store or nil
end

-- SH-R8: the selected bag item at a map click goes to the host as a request
-- (mod/net/shop_item); nothing local is inserted, spent or credited. Classic
-- Co-op has no bag: the click is dropped.
function M.bag_item_click(game_gui, x, y)
  local bb = game_gui.bag_button
  local item = type(bb) == "table" and bb.selected_item or nil
  pcall(function() bb:deselect() end)
  pcall(function() game_gui:set_mode() end)
  if type(item) ~= "string" then return end
  item = item:sub(1, 32)
  local store = type(game_gui.game) == "table" and game_gui.game.store or nil
  if not shop_store_on(store) then
    log.debug("[SHOP] bag item %s dropped: no bag in this ruleset", item)
    return
  end
  if M.block_until_heroes_in("bag item") then return end
  local wx, wy
  pcall(function() wx, wy = game_gui:u2g({ x = x, y = y }) end)
  if not is_finite(wx) or not is_finite(wy) then
    log.debug("[SHOP] bag item %s dropped: no map point", item)
    return
  end
  local ok, err = pcall(function()
    require("mod.net.shop_item").request_use(item, wx, wy)
  end)
  if not ok then log.error("[SHOP] bag item %s not sent: %s", item, tostring(err):sub(1, 120)) end
end

-- SH-R8 belt: in co-op BagButton:fire_item (game_gui.lua:2663-2772: slot.bag,
-- storage:save_slot, player_gold, lives, boss lives_cost templates) never
-- runs; only its deselect. Per bag_button object (game_gui:init makes a new
-- one each level), the original kept on it. Classic: the button is hidden.
local function guarded_fire_item(self, ...)
  if not mp_active() then return rawget(self, "_mp_original_fire_item")(self, ...) end
  pcall(function() self:deselect() end)
  log.debug("[SHOP] vanilla fire_item skipped in co-op")
end

function M.try_guard_bag_button()
  if not mp_active() then return end
  local bb = gui_part("bag_button")
  if type(bb) ~= "table" then return end
  if not rawget(bb, "_mp_original_fire_item") and type(bb.fire_item) == "function" then
    rawset(bb, "_mp_original_fire_item", bb.fire_item)
    rawset(bb, "fire_item", guarded_fire_item)
    log.info("[SHOP] bag fire_item guarded for co-op")
  end
  if not bb.hidden and not shop_store_on(level_store()) then bb.hidden = true end
end

-- Bag item pointers (W17A item 3): the game installs them only when premium
-- and only for KRF (game_gui.lua:4628-4658, `IS_KR2 or IS_KR2`; KRO gets {}).
-- {item, pointer frame, pointer style}: 1-6 are KRF's frames
-- (pointer_bag_item_000N is item N, game_gui.lua:4630-4655), 7-12 the mod's
-- Origins frames (mod/content/shop_kro_atlas.lua) in the iap_data order of
-- the engine audit section 2.
local BAG_POINTERS = {
  { "atomic_bomb", "pointer_bag_item_0001", "area" },
  { "atomic_freeze", "pointer_bag_item_0002", "area" },
  { "dynamite", "pointer_bag_item_0003", "area" },
  { "freeze", "pointer_bag_item_0004", "area" },
  { "hearts", "pointer_bag_item_0005", "point" },
  { "coins", "pointer_bag_item_0006", "point" },
  { "wrath_of_elynia", "kro_pointer_bag_item_0007", "area" },
  { "rod_dragon_fire", "kro_pointer_bag_item_0008", "point" },
  { "horn_heroism", "kro_pointer_bag_item_0009", "area" },
  { "teleport_scroll", "kro_pointer_bag_item_0010", "area" },
  { "hand_midas", "kro_pointer_bag_item_0011", "point" },
  { "gem_timewarp", "kro_pointer_bag_item_0012", "area" },
}
local BAG_POINTER_BASES = { point = "pointer_point_orange", area = "pointer_area_orange" }
local BAG_POINTER_FRAMES = 10   -- pointer_*_orange_0001..0010 (game_gui.lua:4576-4596)

local function frame_known(name)
  local I = package.loaded["klove.image_db"]
  return type(I) == "table" and type(I.db_atlas) == "table" and I.db_atlas[name] ~= nil
end

-- One animated base with the item frame as its child, as
-- MousePointer:initialize builds pb_point / pb_area (game_gui.lua:4573-4601);
-- update_pointer sets the child's image per item (:4673-4680).
local function bag_pointer_view(prefix, item_frame)
  local KImageView, V = rawget(_G, "KImageView"), rawget(_G, "V")
  local pb = KImageView:new(prefix .. "_0001")
  pb.anchor = V.v(pb.size.x / 2, pb.size.y / 2)
  pb.animation = { to = BAG_POINTER_FRAMES, prefix = prefix, from = 1 }
  pb.loop = true
  local pbi = KImageView:new(item_frame)
  pbi.anchor = V.v(pbi.size.x / 2, pbi.size.y)
  pbi.pos.x, pbi.pos.y = pb.size.x / 2, pb.size.y / 2
  pb:add_child(pbi)
  return pb
end

-- Adds the missing [GUI_MODE_BAG_ITEM] entries once per mouse_pointer, in a
-- One Kingdom level only. An item gets one only when its user_item_ template
-- and both frames are loaded in this process (no stand-in art).
function M.try_install_bag_pointers()
  if not mp_active() then return end
  local mp = gui_part("mouse_pointer")
  if type(mp) ~= "table" or type(mp.pointers) ~= "table" or rawget(mp, "_mp_bag_pointers") then
    return
  end
  local mode = rawget(_G, "GUI_MODE_BAG_ITEM") or "BAG_ITEM"
  if not shop_store_on(level_store()) then return end
  local E = package.loaded["entity_db"]
  local tpl = type(E) == "table" and type(E.entities) == "table" and E.entities or {}
  local set = type(mp.pointers[mode]) == "table" and mp.pointers[mode] or {}
  local views, added = {}, 0
  for _, row in ipairs(BAG_POINTERS) do
    local item, frame, style = row[1], row[2], row[3]
    local base = BAG_POINTER_BASES[style]
    if set[item] == nil and tpl["user_item_" .. item] ~= nil and frame_known(frame)
        and frame_known(base .. "_0001") then
      if not views[style] then views[style] = bag_pointer_view(base, frame) end
      set[item] = { image = frame, pointer = views[style] }
      added = added + 1
    end
  end
  if added == 0 then return end   -- frames or templates not in yet: next frame
  mp.pointers[mode] = set
  rawset(mp, "_mp_bag_pointers", true)
  log.info("[SHOP] bag pointers: %d added", added)
end

-- W19-01: a shop item's script emits its overlay signal on every game; the
-- game_gui handler looks its overlay layer up (wid = game_gui.window:ci,
-- game_gui.lua:77-79, freeze :267-298, bomb :300-321, timewarp :323-354,
-- wrath :356-383) and indexes it. A game whose GUI has no such layer threw
-- in the item's coroutine (live game_gui.lua:239/255/263/283). Such an emit
-- is a no-op now; with the layer present it runs as before. The original
-- emit is kept on the signal module.
local ITEM_OVERLAY_LAYERS = {
  ["atomic-freeze-starts"] = "layer_user_item_freeze",
  ["atomic-freeze-ends"] = "layer_user_item_freeze",
  ["atomic-bomb-starts"] = "layer_user_item_bomb",
  ["gem-timewarp-starts"] = "layer_user_item_gem_timewarp",
  ["wrath-of-elynia-starts"] = "layer_user_item_wrath_of_elynia",
  ["wrath-of-elynia-ends"] = "layer_user_item_wrath_of_elynia",
}

local function overlay_layer_present(layer)
  local ok, v = pcall(function()
    local w = gui_part("window")
    return w and w:ci(layer)
  end)
  return ok and v ~= nil and v ~= false
end

function M.try_guard_item_overlays()
  local signal = package.loaded["hump.signal"]
  if type(signal) ~= "table" or type(signal.emit) ~= "function"
      or rawget(signal, "_mp_original_emit") then
    return
  end
  local original = signal.emit
  rawset(signal, "_mp_original_emit", original)
  signal.emit = function(name, ...)
    local layer = ITEM_OVERLAY_LAYERS[name]
    if layer and not overlay_layer_present(layer) then
      log.debug("[SHOP] %s skipped: no %s in this game's GUI", name, layer)
      return
    end
    return original(name, ...)
  end
  log.info("[SHOP] item overlay signals guarded")
end

-- SH-R15: no real-money or ad path is reachable while the mod runs. The
-- gems store (shop_views.lua:17-118), its IAP buy and rewarded ad
-- (:579-588, :546-577) do nothing, and the shop's more-gems button
-- (:184-190) is hidden each time the shop shows. Originals kept on each
-- class (rawset: not a declared method).
local IAP_BLOCKS = {
  { "GemsStoreView", "show" },
  { "GemsStoreItemView", "buy_iap" },
  { "GemsStoreItemView", "play_ad" },
}

local function iap_blocked(cls_name, method)
  return function()
    log.info("[SHOP] %s:%s blocked: no real-money store", cls_name, method)
  end
end

local function hide_more_gems(view)
  local b = type(view) == "table" and type(view.ci) == "function"
    and view:ci("shop_more_gems_button") or nil
  if type(b) == "table" then
    b.hidden = true
    b.on_click = function() end
  end
end

function M.try_block_iap()
  for _, row in ipairs(IAP_BLOCKS) do
    local cls = rawget(_G, row[1])
    local key = "_mp_original_" .. row[2]
    if type(cls) == "table" and not rawget(cls, key) and type(cls[row[2]]) == "function" then
      rawset(cls, key, cls[row[2]])
      cls[row[2]] = iap_blocked(row[1], row[2])
      log.info("[SHOP] %s:%s blocked", row[1], row[2])
    end
  end
  local sv = rawget(_G, "ShopView")
  if type(sv) == "table" and not rawget(sv, "_mp_original_show")
      and type(sv.show) == "function" then
    rawset(sv, "_mp_original_show", sv.show)
    sv.show = function(self, ...)
      local r = rawget(sv, "_mp_original_show")(self, ...)
      pcall(hide_more_gems, self)
      return r
    end
    log.info("[SHOP] ShopView more-gems button hidden")
  end
end

-- G5 (TASK-715 finish line 5): vanilla enemy-drop gems never reach slot.gems
-- in One Kingdom co-op. wave_spawn:init sets store.gems_per_wave
-- (systems.lua:345-352); at 0 every carrier gets floor(0 * ...) = 0 gems
-- (:303-304), so the death add and show-gems-reward (:1084-1087) never run
-- and the victory/defeat adds (:181, :238) add 0. The spawner's math.random
-- and km.rand_sign calls (:258, :262, :304) still run as before. Endless
-- adds straight to gems_collected (:422-424), so that is held at 0 too.
M._gems_off_logged = setmetatable({}, { __mode = "k" })

function M.stop_carrier_gems()
  if not mp_active() then return end
  local store = level_store()
  if not store or not shop_store_on(store) then return end
  if type(store.gems_per_wave) == "number" and store.gems_per_wave ~= 0 then
    store.gems_per_wave = 0
    if not M._gems_off_logged[store] then
      M._gems_off_logged[store] = true
      log.info("[GEMS] vanilla carrier gems off for this level (co-op pays its own)")
    end
  end
  if type(store.gems_collected) == "number" and store.gems_collected ~= 0 then
    store.gems_collected = 0
  end
end

-- W17A item 5: the host pays the level's gems through mod/net/shop_item on
-- its game-victory / game-defeat (systems.lua:240, :202, both pass store).
-- Once per store and restart count: game:restart keeps the store
-- (all/game.lua:186-200).
M._gems_paid = setmetatable({}, { __mode = "k" })

local function host_gem_payout(store, won)
  if not mp_active() or not lockstep.is_host or type(store) ~= "table" then return end
  local run = tonumber(store.restart_count) or 0
  if M._gems_paid[store] == run or not shop_store_on(store) then return end
  M._gems_paid[store] = run
  local ok, err = pcall(function()
    -- F-1 (W17C audit): lockstep is the 3rd argument; without it the
    -- function returns nil and sends nothing.
    require("mod.net.shop_item").host_broadcast_gems(store, won, lockstep)
  end)
  if not ok then log.error("[GEMS] host payout not sent: %s", tostring(err):sub(1, 120)) end
end

-- S17C-3: shop_item's own level-end step on every side (a held award paid
-- at this side's own result), when the build has it.
local function local_gem_level_end(store, won)
  if not mp_active() or type(store) ~= "table" or not shop_store_on(store) then return end
  local si = package.loaded["mod.net.shop_item"]
  if type(si) ~= "table" or type(si.on_local_level_end) ~= "function" then return end
  local ok, err = pcall(si.on_local_level_end, store, won)
  if not ok then log.error("[GEMS] level end step failed: %s", tostring(err):sub(1, 120)) end
end

local function on_gems_victory(store)
  host_gem_payout(store, true)
  local_gem_level_end(store, true)
end
local function on_gems_defeat(store)
  host_gem_payout(store, false)
  local_gem_level_end(store, false)
end

-- Kept on the signal module, so a reloaded copy replaces its old handlers.
local GEM_SIGNALS = {
  { "game-victory", "_mp_gems_victory", on_gems_victory },
  { "game-defeat", "_mp_gems_defeat", on_gems_defeat },
}

function M.try_hook_gem_payout()
  local signal = package.loaded["hump.signal"]
  if type(signal) ~= "table" or type(signal.register) ~= "function" then return end
  for _, h in ipairs(GEM_SIGNALS) do
    local name, key, fn = h[1], h[2], h[3]
    local old = rawget(signal, key)
    if old ~= fn then
      if old ~= nil and type(signal.remove) == "function" then signal.remove(name, old) end
      signal.register(name, fn)
      rawset(signal, key, fn)
    end
  end
end

-- TASK-713: the top gold bar (mod/ui/top_gold_bar), when the build has it.
-- Installed once with the wallet providers (no players while gold is off,
-- so the game's HUD stays as it is) and a sender for gifts; updated every
-- frame in a level.
M._gold_bar_installed = false
function M.update_gold_bar()
  local bar = gold.gold_bar()
  if not bar then return end
  if not M._gold_bar_installed and type(bar.install) == "function" then
    M._gold_bar_installed = bar.install({
      players = function() return gold.enabled and gold.players or {} end,
      gold = function(pid) return gold.get_wallet(pid) end,
      local_pid = function() return gold.local_player_id end,
    }) == true
    if M._gold_bar_installed and type(bar.set_sender) == "function" then
      bar.set_sender(function(to, amount)
        if mp_active() then
          lockstep.send_game_command("give_gold", { to_pid = to, amount = amount })
        end
      end)
    end
  end
  if gold.enabled and gold.in_level() and type(bar.update) == "function" then bar.update() end
end

function M.update()
  pcall(M.update_gold_bar)
  pcall(M.try_hook_kr1_skills)
  pcall(M.try_hook_rebal_templates)   -- after the skills wrap: patch, then rebal
  pcall(M.try_block_iap)
  pcall(M.try_hook_gem_payout)
  pcall(M.stop_carrier_gems)
  pcall(M.try_guard_bag_button)
  pcall(M.try_install_bag_pointers)
  pcall(M.try_guard_item_overlays)
  pcall(M.try_hook_tower_menu)
  pcall(M.try_hook_pickview)
  pcall(M.try_hook_go_to_map)
  pcall(M.try_hook_restart_game)
  pcall(M.try_hook_start_level)
  pcall(M.try_hook_hero_room)
  pcall(M.try_hook_wave_controls)
  pcall(M.intercept_wave_trigger)
  pcall(M.check_pending_level_start)
  pcall(M.try_hook_dodge_walk)
  pcall(M.try_hook_cage_check)
  pcall(M.guard_watchdog)
end

return M
