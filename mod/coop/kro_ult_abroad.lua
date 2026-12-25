-- coop/kro_ult_abroad.lua — an Origins hero's ultimate (hero spell, power 3)
-- in a Linirea or Frontiers level (TASK-704, TASK-446 W5; owner 2026-12-22:
-- a mod HUD button there, mod/ui/kro_ult_hud.lua, reads this file).
--
-- Origins casts it from Power3Button (all-desktop/game_gui.lua:2417-2487),
-- which the game makes only IS_KR3 (:3388-3395): the hero's
-- hero.skills.ultimate names the controller (controller_name, level), the
-- controller template has the cooldown (:2485) and may have
-- can_fire_fn(t, wx, wy, store) (:6481-6490); the hero template's info has
-- ultimate_icon and ultimate_pointer_style ("point" default, :4533-4536).
-- Abroad the same request rides the use_power_3 channel: request_cast sends
-- it, command_exec's handler (TASK-268) has the host check and confirm it at
-- a tick, every side inserts the controller. This file adds the roster
-- check, a wait per player counted in game ticks (started by the confirmed
-- cast, which every side runs at the same tick), the host's extra refusals
-- abroad (powers.lua calls host_check), and the HUD's state.
-- U3 (TASK-446): u3_ok says whether a hero template may be Origins' own
-- Power3Button hero; a hero without an ultimate never reaches it.
-- Never throws to its callers.
local log = require("mod.logger").get("KRO_ULT")

local M = {}

M.CAST_GAMES = { kr1 = true, kr2 = true }   -- Origins has its own button
-- The point's bound: command_exec ULT's (S268-5, 1024 x 768 map and the
-- 16:9 margin), so a request this side sends is one the host keeps.
M.X_MIN, M.X_MAX, M.Y_MIN, M.Y_MAX = -256, 1280, -64, 832
M.MIN_WAIT_S = 5          -- ULT.MIN_GAP_S: a controller with no usable cooldown
M.PENDING_S = 3           -- a request with no answer by then is dropped here
M.LEVEL_MAX = 10          -- an ultimate level beyond this is no level
-- The loader's tag on Origins set frames (xgame_loader M.ORIGINS.TAG): every
-- KRO set loads its gui_common power_button_icons_ / pointer_hero_power_
-- frames tag = true, so abroad they exist only under this prefix.
M.FRAME_TAG = "kro__"

M.CONFIRM_GAP_S = 1       -- command_exec ULT.CONFIRM_GAP_S: the receiver floor
M.ready_tick = {}         -- [pid] = store.tick the next cast may go
M.last_cast_tick = {}     -- [pid] = store.tick of pid's last confirmed cast here
M.store, M.restarts, M.last_tick = nil, nil, nil
M.pending = nil           -- this side's request: { ts = store.tick_ts }
M.signals = false         -- early-wave-called registered (once per process)

local function is_finite(v)
  return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

local function is_name(v)
  return type(v) == "string" and #v >= 1 and #v <= 64 and not v:find("[^%w_]")
end

local function in_bounds(wx, wy)
  return is_finite(wx) and is_finite(wy) and wx >= M.X_MIN and wx <= M.X_MAX
    and wy >= M.Y_MIN and wy <= M.Y_MAX
end

function M.running()
  local g = rawget(_G, "KR_GAME")
  return type(g) == "string" and g or "kr1"
end

-- This file casts in the running game (a KR1 or Frontiers level).
function M.active()
  return M.CAST_GAMES[M.running()] == true
end

-- t is one of Origins' heroes (hero_picks' fixed roster).
function M.kro_hero(t)
  local hp = package.loaded["mod.coop.hero_picks"]
  return type(hp) == "table" and type(hp.kro_hero) == "function" and hp.kro_hero(t) == true
end

local function entity_db()
  local E = package.loaded["entity_db"]
  return type(E) == "table" and type(E.get_template) == "function" and E or nil
end

local function template(name)
  local E = entity_db()
  if not (E and is_name(name)) then return nil end
  local ok, t = pcall(E.get_template, E, name)
  return ok and type(t) == "table" and t or nil
end

-- he's ultimate skill when it has a controller and a level of 1 or more.
-- any_level: any whole level from 0 (a client's copy: every client hero copy
-- has all skills at 0, TASK-268 batch 10; the host's copy decides).
function M.ultimate(he, any_level)
  local h = type(he) == "table" and he.hero
  local skills = type(h) == "table" and h.skills
  local u = type(skills) == "table" and skills.ultimate
  if type(u) ~= "table" or not is_name(u.controller_name) then return nil end
  local lv = u.level
  local low = any_level and 0 or 1
  if not (is_finite(lv) and lv == math.floor(lv) and lv >= low and lv <= M.LEVEL_MAX) then
    return nil
  end
  return u
end

-- U3: hero template tmpl may be Origins' own Power3Button hero (its
-- initialize and pointer read info.ultimate_icon, game_gui.lua:2420-2421,
-- :4533-4534; its fire reads hero.skills.ultimate, :2475).
function M.u3_ok(tmpl)
  local t = template(tmpl)
  local info = t and t.info
  if not (type(info) == "table" and is_name(info.ultimate_icon)) then return false end
  local h = t.hero
  local u = type(h) == "table" and type(h.skills) == "table" and h.skills.ultimate
  return type(u) == "table" and is_name(u.controller_name)
end

-- U3 on this side: false when this player's own hero is on the map and has
-- no ultimate (a KR1 or Frontiers hero in an Origins level), so Origins' own
-- button must not fire for it (powers.lua); true otherwise (the host decides).
function M.u3_local_ok(store)
  local util = package.loaded["mod.util"]
  local hero = package.loaded["mod.coop.hero"]
  local ls = package.loaded["mod.net.lockstep"]
  if not (type(util) == "table" and util.find_hero_by_template and type(hero) == "table"
      and hero.get_player_hero and type(ls) == "table") then
    return true
  end
  local ok, he = pcall(function()
    return util.find_hero_by_template(store, hero.get_player_hero(ls.local_player_id))
  end)
  if not (ok and type(he) == "table") then return true end
  return M.ultimate(he, true) ~= nil
end

-- Ticks of controller template ut's wait (its cooldown, at least MIN_WAIT_S).
function M.wait_ticks(store, ut)
  local len = type(store) == "table" and store.tick_length
  if not (is_finite(len) and len > 0) then return nil end
  local cd = type(ut) == "table" and ut.cooldown
  local s = is_finite(cd) and math.max(cd, M.MIN_WAIT_S) or M.MIN_WAIT_S
  return math.ceil(s / len)
end

-- The early-wave bonus takes remaining_time off every wait, as it does off
-- the host gate's (command_exec ULT.register_signals; game_gui.lua:155-161).
-- W28A-01: never before the receiver floor after pid's last cast (+1 tick),
-- or the button is ready while the host refuses or every side skips a cast.
function M.early_wave(remaining_time)
  local len = type(M.store) == "table" and M.store.tick_length
  if not (is_finite(remaining_time) and remaining_time > 1 and is_finite(len) and len > 0) then
    return
  end
  local n = math.floor(remaining_time / len)
  for pid, t in pairs(M.ready_tick) do M.ready_tick[pid] = t - n end
  local gap = math.ceil(M.CONFIRM_GAP_S / len) + 1
  for pid, last in pairs(M.last_cast_tick) do
    local t = M.ready_tick[pid]
    if is_finite(t) and is_finite(last) and t < last + gap then M.ready_tick[pid] = last + gap end
  end
end

-- Once per process.
function M.register_signals()
  if M.signals then return end
  local signal = package.loaded["hump.signal"]
  if type(signal) ~= "table" or type(signal.register) ~= "function" then return end
  M.signals = true
  signal.register("early-wave-called", function(_, _, remaining_time)
    pcall(M.early_wave, remaining_time)
  end)
end

-- The waits belong to one store: a new store, a restart (game:restart
-- keeps the store, all/game.lua:187) or a tick going back starts over.
function M.gate_for(store)
  if type(store) ~= "table" then return end
  pcall(M.register_signals)
  local tick = store.tick
  if M.store ~= store or M.restarts ~= store.restart_count
      or not (is_finite(M.last_tick) and is_finite(tick) and tick >= M.last_tick) then
    M.ready_tick, M.store, M.restarts, M.pending = {}, store, store.restart_count, nil
    M.last_cast_tick = {}
  end
  if is_finite(tick) then M.last_tick = tick end
end

local function find_hero(store, tmpl)
  local util = package.loaded["mod.util"]
  if not (is_name(tmpl) and type(util) == "table" and util.find_hero_by_template) then
    return nil
  end
  local ok, he = pcall(util.find_hero_by_template, store, tmpl)
  return ok and type(he) == "table" and he or nil
end

local function player_hero(pid)
  local hero = package.loaded["mod.coop.hero"]
  if not (type(hero) == "table" and type(hero.get_player_hero) == "function") then return nil end
  local ok, t = pcall(hero.get_player_hero, pid)
  return ok and is_name(t) and t or nil
end

local function local_pid()
  local ls = package.loaded["mod.net.lockstep"]
  local pid = type(ls) == "table" and ls.local_player_id
  return is_finite(pid) and pid or 1
end

-- Ticks left before pid may cast (0 when ready).
local function ticks_left(store, pid)
  local ready = M.ready_tick[pid]
  if not (is_finite(ready) and is_finite(store.tick)) then return 0 end
  return math.max(0, ready - store.tick)
end

-- The reason pid may not cast tmpl's ultimate at (wx, wy) now (a literal),
-- or nil with the hero and its ultimate: this game casts it, tmpl is an
-- Origins hero on this map with an ultimate, the point in the map's bound,
-- the player's wait over. The host runs it on the request (powers.lua),
-- before command_exec's own checks (ownership, lock, the point check).
function M.host_check(store, pid, tmpl, wx, wy)
  if not M.active() then return "game" end
  if type(store) ~= "table" or not is_finite(store.tick) then return "store" end
  if not (is_finite(pid) and pid >= 1) then return "sender" end
  if not M.kro_hero(tmpl) then return "not origins" end
  if not in_bounds(wx, wy) then return "point" end
  M.gate_for(store)
  local he = find_hero(store, tmpl)
  local u = he and M.ultimate(he)
  if not u then return "no ultimate" end
  if ticks_left(store, pid) > 0 then return "cooldown" end
  return nil, he, u
end

local function lockstep_mod()
  local ls = package.loaded["mod.net.lockstep"]
  return type(ls) == "table" and ls or nil
end

-- Every side, at the confirmed cast's tick: pid's wait starts (from the
-- controller's cooldown here; the host's gate is the host's own).
function M.on_confirmed(store, pid, tmpl)
  if not (M.active() and type(store) == "table" and is_finite(pid)) then return end
  if not M.kro_hero(tmpl) then return end
  M.gate_for(store)
  local he = find_hero(store, tmpl)
  local u = he and M.ultimate(he, true)
  local w = M.wait_ticks(store, u and template(u.controller_name))
  if not (w and is_finite(store.tick)) then return end
  M.ready_tick[pid] = store.tick + w
  M.last_cast_tick[pid] = store.tick
  if pid == local_pid() then M.pending = nil end
  log.info("origins ult cast: %s by P%d, next at tick %d", tmpl, pid, M.ready_tick[pid])
end

-- The caster's side after a refusal: its request is no longer waiting.
function M.on_refused(pid)
  if pid == local_pid() and M.pending then
    M.pending = nil
    log.debug("origins ult request refused by the host")
  end
end

local function game_store()
  local util = package.loaded["mod.util"]
  if not (type(util) == "table" and util.find_game_gui) then return nil, nil end
  local ok, gg, store = pcall(util.find_game_gui)
  if not ok then return nil, nil end
  return gg, type(store) == "table" and store or nil
end

-- H3 (docs/design/origins-hero-spell-abroad.md): locked before wave 1 or
-- while the level locks power 3, as command_exec's ULT.refusal reads it with
-- no power 3 button (store.level.locked_powers).
local function locked(store)
  if not (is_finite(store.wave_group_number) and store.wave_group_number >= 1) then return true end
  local locks = type(store.level) == "table" and store.level.locked_powers
  return type(locks) == "table" and #locks > 0 and locks[3] ~= false
end

-- The HUD button and pointer frames for an Origins hero's info.ultimate_icon
-- ("0011"), as its set loads them: M.FRAME_TAG .. the game's names
-- (game_gui.lua:2421, :4534). nil, nil for no usable icon.
function M.hud_frames(ultimate_icon)
  if not is_name(ultimate_icon) then return nil, nil end
  return M.FRAME_TAG .. "power_button_icons_" .. ultimate_icon,
    M.FRAME_TAG .. "pointer_hero_power_" .. ultimate_icon
end

-- For the HUD (mod/ui/kro_ult_hud.lua's source contract), every frame: nil
-- when this side's hero has no ultimate to cast here, else { active = true,
-- icon and pointer_icon (M.hud_frames: the set's tagged frames, game_gui.lua:2421,
-- :4534), pointer_style, target = "point" (all 16 are point casts), cooldown
-- and remaining (s), locked, hero_alive, pending (true: sent, no answer yet;
-- false: none, so a refusal gives the button back at once), ready, hero,
-- controller, level }.
function M.get_local_ult_state(store)
  if not M.active() then return nil end
  if store == nil then store = select(2, game_store()) end
  if type(store) ~= "table" then return nil end
  local tmpl = player_hero(local_pid())
  if not M.kro_hero(tmpl) then return nil end
  local he = find_hero(store, tmpl)
  local ls = lockstep_mod()
  local u = he and M.ultimate(he, not (ls and ls.is_host))
  if not u then return nil end
  M.gate_for(store)
  if M.pending and is_finite(store.tick_ts)
      and not (store.tick_ts >= M.pending.ts and store.tick_ts - M.pending.ts < M.PENDING_S) then
    M.pending = nil
  end
  local ht = template(tmpl)
  local info = ht and type(ht.info) == "table" and ht.info or {}
  local icon, pointer_icon = M.hud_frames(info.ultimate_icon)
  local ut = template(u.controller_name)
  local len = is_finite(store.tick_length) and store.tick_length or 0
  local left = ticks_left(store, local_pid())
  local w = M.wait_ticks(store, ut)
  local is_locked = locked(store)
  local pending = M.pending ~= nil
  local h = he.health
  return {
    active = true, hero = tmpl, controller = u.controller_name, level = u.level,
    icon = icon, pointer_icon = pointer_icon,
    pointer_style = info.ultimate_pointer_style == "area" and "area" or "point",
    target = "point", locked = is_locked,
    hero_alive = not (type(h) == "table" and h.dead == true),
    ready = left == 0 and M.pending == nil and not is_locked, pending = pending,
    remaining = left * len, cooldown = (w or 0) * len,
  }
end

-- The HUD's click at world point (wx, wy): true when sent, else false and
-- the reason. The host decides (use_power_3); the wait starts only when
-- its confirmed cast runs here (on_confirmed).
function M.request_cast(wx, wy)
  local _, store = game_store()
  local st = M.get_local_ult_state(store)
  if not st then return false, "no ultimate" end
  if st.locked then return false, "locked" end
  if not st.ready then return false, st.pending and "pending" or "cooldown" end
  if not in_bounds(wx, wy) then return false, "point" end
  local ls = lockstep_mod()
  if not (ls and ls.lobby_ready and type(ls.send_game_command) == "function") then
    return false, "no channel"
  end
  local ut = template(st.controller)
  local fn = ut and ut.can_fire_fn
  -- A client's Rag: his check needs U.find_enemies_in_range, nil on a
  -- client by design; the point-only check instead, as the host does
  -- (command_exec.ultimate_click_check, game_hooks' power 3 click).
  local cx = package.loaded["mod.hooks.command_exec"]
  if not ls.is_host and type(cx) == "table" and type(cx.ultimate_click_check) == "function" then
    local okc, t2, f2 = pcall(cx.ultimate_click_check, find_hero(store, st.hero))
    if okc and t2 then fn = f2 end
  end
  if type(fn) == "function" then
    local ok, res = pcall(fn, ut, wx, wy, store)
    if not (ok and res) then return false, "point check" end
  end
  local ok, err = pcall(ls.send_game_command, "use_power_3", { wx = wx, wy = wy })
  if not ok then
    log.error("origins ult request failed: %s", tostring(err):sub(1, 160))
    return false, "send"
  end
  M.pending = { ts = is_finite(store.tick_ts) and store.tick_ts or 0 }
  log.info("origins ult request: %s at (%d,%d)", st.hero, math.floor(wx), math.floor(wy))
  return true
end

function M.reset()
  M.ready_tick, M.store, M.restarts, M.last_tick, M.pending = {}, nil, nil, nil, nil
  M.last_cast_tick = {}
end

return M
