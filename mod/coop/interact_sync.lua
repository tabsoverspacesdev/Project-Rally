-- coop/interact_sync.lua — TASK-706: the clickable level props of KR1,
-- Frontiers and Origins that command_exec's tap.OBJECTS does not list, as
-- tap object rows (same shape: ready, cap, place). command_exec tap.obj_spec
-- falls through to M.spec, so a click on one of these goes to the host as a
-- `tap` {obj = template, n = rank} and every side sets the prop's
-- ui.clicked at the same net tick (drain_taps). Each side's own script then
-- plays the click and makes its own achievement calls against its own save
-- and Steam account (docs/research/t706-*-interactables.md; the audit's
-- both-sides rule), so no new packet and no achievement credit message.
--
-- Rows: ready(e) is true exactly while the prop's script reads a click (a
-- flag set at another time is wiped or never read); cap = pending taps the
-- script can count (its clicks to the end, never more); place(e), when the
-- position moves, gives the rank key instead (command_exec tap.obj_place).
-- Every prop here is a level decal both sides insert from the level data in
-- the same order (host_authority is_synced_entity keeps decal_* local), so
-- position, and the id order within one template, are the same on both sides.
--
-- Sources: KR1 decompiled/kr1 (all/scripts.lua delayed_play :128-263,
-- click_play :267-314, click_run_tween :318-329, click_pause :333-356;
-- kr1/game_scripts.lua). Frontiers / Origins: the 2026 bytecode decompile the
-- research notes cite as GSC2 / GSC3 (line numbers there).
--
-- Not synced by this (per-side random rolls the click does not decide; the
-- host would have to stamp the roll, as lockstep does for the arcane crystal):
-- the open windows of fish, frog, mermaid, Nessie, rabbit, peekaboo and lemur.
-- W26B-08: the click counts bambi, crane, George and the roadrunner bush roll
-- are pinned instead (M.pin_budget, both sides at each drain).
-- W23B-08: a bambi runs on its own side's math.random (GSC3:18904-18924), so
-- a tap can wait on one side and one bambi can burst there first; the other's
-- rank (insert_order among the live ones) then shifts on that side only for
-- the taps in flight. A key that survives it needs lockstep TAP_OBJ_BY_ID.

local M = {}

local log = require("mod.logger").get("PROPS")

M.LOG_MAX = 60   -- [INTERACT] info lines per level, then debug
M._log_store, M._log_n = nil, 0
M._pin_said = false   -- a not-pinned info line said this level (M.note)

--------------------------------------------------------------------------------
-- Ready tests
--------------------------------------------------------------------------------

local function sprite(e, i)
  local sprites = type(e.render) == "table" and e.render.sprites
  local s = type(sprites) == "table" and sprites[i or 1]
  return type(s) == "table" and s or nil
end

-- s shows animation name and it has not ended (U.animation_finished,
-- all/utils.lua:247-262: a loop never ends here, a one-shot at runs > 0).
local function playing(s, name)
  return s ~= nil and name ~= nil and s.name == name and not s.hidden
    and (s.loop == true or s.runs == 0)
end

-- W23B-08: s's one-shot animation name ended on the last tick. sys.render
-- runs after main_script (all/game.lua:43-59) and sets runs and sync_flag =
-- last_runs ~= runs (all/systems.lua:2002-2033; no sync_idx). A flag set
-- before the next tick (drain_taps) is wiped by the script still in its
-- y_animation_play: it returns and clears ui.clicked (frog GSC2:4761, George's
-- timed click GSC3:19242, crane's play :19025, peekaboo :19892, witch :19953,
-- delayed_play AS:203/:254, click_play :288). So it waits a tick. A click's
-- own animation (bambi touch, crane click) keeps its flag set to the wipe, and
-- command_exec drain_one sets none while one is unread.
local function ending(s, name)
  return s ~= nil and s.name == name and s.sync_idx == nil
    and s.sync_flag == true and type(s.runs) == "number" and s.runs > 0
end

-- playing, or ended on the last tick (ending): a click now is wiped.
local function busy(s, name)
  return playing(s, name) or ending(s, name)
end

-- s shows animation name and it has ended (the window after a y_animation_play).
local function played(s, name)
  return s ~= nil and s.name == name and not s.hidden and type(s.runs) == "number"
    and s.runs > 0 and not ending(s, name)
end

-- Scripts that read ui.clicked every loop.
local function always()
  return true
end

-- scripts.delayed_play: counts a click while required_clicks is set and it is
-- not disabled (:146), but not during a play animation without
-- click_interrupts (:235-255 then wipe it) nor during clicked_animation
-- (:175, then :203 wipes it).
local function delayed_ready(e)
  local d, s = e.delayed_play, sprite(e)
  if type(d) ~= "table" or not d.required_clicks or d.disabled or not s then return false end
  if busy(s, d.clicked_animation) then return false end
  return d.click_interrupts == true or not busy(s, d.play_animation)
end

-- scripts.click_play: reads every loop but during click_animation (:286,
-- then :288 wipes it). KR1's pizza Splinter reads every loop until its first
-- "clicked" and then runs click_play (game_scripts.lua:9260-9273).
local function click_play_ready(e)
  local c = e.click_play
  local anim = type(c) == "table" and c.click_animation or "clicked"
  return not busy(sprite(e), anim)
end

-- KR1 decal_fish (:8819-8841): only during its jump.
local function fish_ready(e)
  return playing(sprite(e), "jump")
end

-- KR1 Nevermore (:9299-9316): one click, before "clicked" and "fly".
local function nevermore_ready(e)
  local s = sprite(e)
  return s ~= nil and s.name ~= "clicked" and s.name ~= "fly"
end

-- KR1 Nessie (:9320-9391): read in bubble_in's wait and bubble_play; a flag
-- set during "clicked" would be read at her next appearance.
local function nessie_ready(e)
  local s = sprite(e)
  return s ~= nil and not s.hidden and (s.name == "bubble_in" or s.name == "bubble_play")
end

-- KRF frog (GSC2:4751-4780): the 5 s after "enter" played.
local function frog_ready(e)
  return played(sprite(e), "enter")
end

-- KRF mermaid (GSC2:4990-5015): while "enter" plays.
local function mermaid_ready(e)
  return playing(sprite(e), "enter")
end

-- KRF message bottle (GSC2:5426-5458): while it floats ("idle"); after "sink"
-- a flag would wait and count at once on the next float.
local function bottle_ready(e)
  local s = sprite(e)
  return s ~= nil and not s.hidden and s.name == "idle"
end

-- KRF black dragon (GSC2:5803-5824): while its zzz (sprite 2) plays.
local function dragon_zzz_ready(e)
  return playing(sprite(e, 2), "zzz")
end

-- KRF reptile (GSC2:7467-7486): idle until the one click.
local function reptile_ready(e)
  local s = sprite(e)
  return s ~= nil and s.name == "idle"
end

-- KRO rabbit (GSC3:18934-18988): during a step of its ani_sequence that has
-- a hide animation (the y_wait with the click test, :18965-18970).
local function rabbit_ready(e)
  local s, seq = sprite(e), e.ani_sequence
  if not s or s.hidden or type(seq) ~= "table" then return false end
  for _, st in pairs(seq) do
    if type(st) == "table" and st[1] == s.name and st[2] and st[3] and st[4] then return true end
  end
  return false
end

-- KRO bambi (GSC3:18862-18930): not during "touch" nor a run (both wipe).
local function bambi_ready(e)
  local s = sprite(e)
  return s ~= nil and not playing(s, "touch") and not playing(s, "run")
end

-- KRO crane (GSC3:18992-19030): not while one of its own animations plays.
local function crane_ready(e)
  local s = sprite(e)
  return s ~= nil and not playing(s, e.click_animation) and not busy(s, e.play_animation)
    and not playing(s, e.final_click_animation)
end

-- KRO George (GSC3:19177-19247): liana (sprite 1) up, not in "click" or the fall.
local function george_ready(e)
  local s = sprite(e)
  return s ~= nil and not s.hidden and s.name ~= "release" and not busy(s, "click")
    and not playing(s, "start")
end

-- KRO peekaboo (GSC3:19875-19908): the 2-4 s after "in" played.
local function peekaboo_ready(e)
  return played(sprite(e), "in")
end

-- KRO witch house (GSC3:19912-19935): waits for its click with the door shut.
local function house_ready(e)
  local door = sprite(e, 2)
  return door ~= nil and door.name ~= "open"
end

-- KRO witch (GSC3:19950-19970): the 3 s after "angry", and her "click".
local function witch_ready(e)
  local s = sprite(e)
  return played(s, "angry") or playing(s, "click")
end

-- KRO gnomes (GSC3:20812-20914): every wait and action reads the click but
-- the teleport and the explosion (a flag then is wiped at :20857).
local GNOME_DEAF = { explode = true, teleportOut = true, teleportIn = true }
local function gnome_ready(e)
  local s = sprite(e)
  return s ~= nil and not GNOME_DEAF[s.name]
end

-- KRO lemur (GSC3:21417-21447): its idle show window.
local function lemur_ready(e)
  local s = sprite(e)
  return s ~= nil and not s.hidden and s.name == "idle"
end

-- Rank keys for props that move.
-- KRO walking gnome: its walk start (the level data's walk_points[1]).
local function walk_start(e)
  local w = type(e.walk_points) == "table" and e.walk_points[1]
  if type(w) == "table" and type(w.x) == "number" and type(w.y) == "number" then
    return w.x, w.y
  end
  return 0, 0
end

-- KRO bambi runs between two points: insert order (ids rise in level-data
-- order on both sides; a client's are only shifted by CLIENT_ID_OFFSET).
local function insert_order(e)
  return type(e.id) == "number" and e.id or 0, 0
end

--------------------------------------------------------------------------------
-- Rows (46): KR1 13, Frontiers 12, Origins 21
--------------------------------------------------------------------------------

local function row(ready, cap, place)
  return { ready = ready, cap = cap or 1, place = place, interact = true }
end

-- W26B-08: a row whose script rolls its click count into local `name` from
-- its own side's math.random; M.pin_budget sets that local to `value`.
local function rolled(ready, cap, place, name, value)
  local r = row(ready, cap, place)
  r.budget_local, r.budget = name, value
  return r
end

-- Clicks to the end of each multi-click script.
M.SHEEP_CLICKS = 8     -- decal_sheep_big required_clicks, kr1/game_templates.lua:10421
M.MILL_CLICKS = 2      -- click_pause: pause, then resume
M.FREDO_CLICKS = 8     -- decal_fredo.update clicks >= 8, :8948
M.SCRAT_CLICKS = 10    -- decal_scrat.update clicks >= 10, :9150
M.BANTHA_CLICKS = 11   -- decal_bantha.update clicks > 10, GSC2:4799
M.CAMEL_CLICKS = 9     -- decal_camel.update clicks > 8, GSC2:5249
M.TWO_CLICKS = 2       -- vulture, tucan required_clicks (GT2:13526, :13107)
M.WITCH_CLICKS = 10    -- witch_clicks >= 10, GSC3:19962
M.EGG_CLICKS = 6       -- clicks > required_clicks (5), GSC3:22171, GT3:22295
M.BAMBI_CLICKS = 7     -- max_clicks < clicks, max_clicks 3-6 (GSC3:18864)
M.CRANE_CLICKS = 6     -- final_clicks {3, 6}, GT3:19700 (GSC3:18994)
M.GEORGE_CLICKS = 5    -- final_clicks {3, 5}, GT3:19952 (GSC3:19179)
M.ROADRUNNER_CLICKS = 5  -- required_clicks {3, 5}, GT3:22862 (GSC3:22625)
M.BUSH_CLICKS = 3      -- three bush frames a cycle (bush_indexes, GSC3:19428-19432)
-- Pinned rolls (W26B-08), each its range's top: bambi bursts at clicks >
-- max_clicks, so 6 ends it at click 7; George, crane and the roadrunner bush
-- end at clicks >= the roll, so at their caps.
M.BAMBI_ROLL = M.BAMBI_CLICKS - 1   -- math.random(3, 6), GSC3:18864

M.SPEC = {
  kr1 = {
    decal_sheep_big = row(delayed_ready, M.SHEEP_CLICKS),
    decal_sheep_small = row(delayed_ready, M.SHEEP_CLICKS),
    decal_goat = row(delayed_ready, M.SHEEP_CLICKS),
    decal_mill_big = row(always, M.MILL_CLICKS),
    decal_mill_small = row(always, M.MILL_CLICKS),
    decal_fish = row(fish_ready),
    decal_fredo = row(always, M.FREDO_CLICKS),
    decal_scrat = row(always, M.SCRAT_CLICKS),
    decal_frozen_mushroom = row(click_play_ready),
    decal_s23_splinter = row(click_play_ready),
    decal_s23_splinter_pizza = row(click_play_ready),
    decal_s24_nevermore = row(nevermore_ready),
    decal_s25_nessie = row(nessie_ready),
  },
  kr2 = {
    decal_stargate = row(delayed_ready),
    decal_frog = row(frog_ready),
    decal_bantha = row(always, M.BANTHA_CLICKS),
    decal_vulture = row(delayed_ready, M.TWO_CLICKS),
    decal_camel = row(always, M.CAMEL_CLICKS),
    decal_mermaid = row(mermaid_ready),
    decal_tucan = row(delayed_ready, M.TWO_CLICKS),
    decal_predator = row(click_play_ready),
    decal_water_bottle = row(bottle_ready),
    decal_black_dragon = row(dragon_zzz_ready),
    decal_moria_gate = row(always),
    decal_stage22_reptile = row(reptile_ready),
  },
  kr3 = {
    decal_rabbit = row(rabbit_ready),
    decal_george_jungle = rolled(george_ready, M.GEORGE_CLICKS, nil, "max_clicks",
      M.GEORGE_CLICKS),
    decal_bush_statue = row(always, M.BUSH_CLICKS),
    decal_s08_peekaboo_wolf = row(peekaboo_ready),
    decal_s08_peekaboo_rrh = row(peekaboo_ready),
    decal_s08_peekaboo_pork = row(peekaboo_ready),
    decal_s08_hansel_gretel = row(house_ready),
    decal_s08_witch = row(witch_ready, M.WITCH_CLICKS),
    decal_s10_gnome = row(gnome_ready),
    decal_s10_gnome_walking = row(gnome_ready, 1, walk_start),
    decal_s12_lemur = row(lemur_ready),
    decal_s13_relic_book = row(delayed_ready),
    decal_s13_relic_broom = row(click_play_ready),
    decal_s13_relic_hat = row(click_play_ready),
    decal_hr_crystal_skull = row(delayed_ready),
    decal_s18_roadrunner_bush = rolled(always, M.ROADRUNNER_CLICKS, nil, "required_clicks",
      M.ROADRUNNER_CLICKS),
    decal_bambi = rolled(bambi_ready, M.BAMBI_CLICKS, insert_order, "max_clicks",
      M.BAMBI_ROLL),
    decal_crane = rolled(crane_ready, M.CRANE_CLICKS, nil, "max_clicks", M.CRANE_CLICKS),
    decal_obelix = row(delayed_ready),
    decal_s14_break_egg = row(always, M.EGG_CLICKS),
    decal_s19_drizzt = row(always),
  },
}

--- The row for template name in game ("kr1", "kr2", "kr3"), or nil.
function M.spec(game, name)
  local g = type(game) == "string" and M.SPEC[game]
  return type(name) == "string" and g and g[name] or nil
end

--------------------------------------------------------------------------------
-- Click budgets (W26B-08). Run 8 (TASK-706/20261224-042658, KRO L4): George
-- fell at click 3 on the host and 4 on the client, and a bambi burst at 7 / 4,
-- so the [INTERACT] lines split. The rolled count is a local of the prop's
-- script (the 2026 bytecode keeps local names), set here in its suspended
-- coroutine to the row's budget; both sides then end the prop at one click.
--------------------------------------------------------------------------------

M.FRAMES_MAX = 16   -- frames searched for the script's update (it waits in U.y_*)
M.LOCALS_MAX = 64   -- locals read in that frame

-- The level of fn's frame in suspended coroutine co, or nil.
local function frame_of(co, fn)
  for lv = 0, M.FRAMES_MAX do
    local info = debug.getinfo(co, lv, "f")
    if not info then return nil end
    if info.func == fn then return lv end
  end
  return nil
end

--- Sets e's rolled click count (its row's budget_local) to the row's budget.
--- True when it holds the budget now; false while the script has not rolled
--- it (no coroutine yet, not suspended, local not in scope); nil when e's row
--- has no budget.
function M.pin_budget(game, e)
  local spec = type(e) == "table" and M.spec(game, e.template_name)
  if not spec or not spec.budget_local then return nil end
  local ms = e.main_script
  local co = type(ms) == "table" and ms.co
  if type(co) ~= "thread" or coroutine.status(co) ~= "suspended" then return false end
  local lv = frame_of(co, ms.update)
  if not lv then return false end
  for i = 1, M.LOCALS_MAX do
    local name, v = debug.getlocal(co, lv, i)
    if name == nil then return false end
    if name == spec.budget_local and type(v) == "number" then
      if v ~= spec.budget then debug.setlocal(co, lv, i, spec.budget) end
      return true
    end
  end
  return false
end

--- Both sides, at the drain that sets a prop's flag (command_exec
--- drain_one): one [INTERACT] line, the same on host and client. A rolled
--- click count is pinned first (M.pin_budget), before the script reads it.
function M.note(game, e, n, who, store)
  if type(store) ~= "table" then return end
  if M._log_store ~= store then M._log_store, M._log_n, M._pin_said = store, 0, false end
  local ok, pinned = pcall(M.pin_budget, game, e)
  if not ok or pinned == false then
    -- The first a level at info (a script whose local name is gone), then debug.
    local say = M._pin_said and log.debug or log.info
    M._pin_said = true
    say("[CLICK_PIN] %s click count not pinned: %s", tostring(e.template_name),
      ok and "no rolled local" or (tostring(pinned):sub(1, 160):gsub("%c", " ")))
  end
  M._log_n = M._log_n + 1
  local write = M._log_n <= M.LOG_MAX and log.info or log.debug
  write("[INTERACT] %s L%s %s #%s by %s tick %s", tostring(game), tostring(store.level_idx),
    tostring(e.template_name), tostring(n), string.upper(tostring(who)), tostring(store.tick))
end

return M
