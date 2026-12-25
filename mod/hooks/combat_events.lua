-- hooks/combat_events.lua — Host-authoritative combat event stream
--
-- Architecture:
--   HOST:  Captures combat events (attack animations, projectile spawns,
--          damage, deaths) as they happen. Sends ordered batches to clients.
--   CLIENT: Receives events and replays them: forces attack animations,
--           creates projectiles with exact host data, applies damage/death.
--
-- This makes the client a "dumb renderer" for combat — all combat visuals
-- match the host exactly, in the correct order.
--
-- Usage:
--   local combat_events = require("mod.hooks.combat_events")
--   combat_events.init(lockstep_ref)
--   combat_events.install_hooks(simulation)  -- after level load
--   combat_events.update()                   -- each frame
--   combat_events.reset()                    -- on level transition

local M = {}

local log = require("mod.logger").get("COMBAT_EV")
local util = require("mod.util")

--------------------------------------------------------------------------------
-- Configuration
--------------------------------------------------------------------------------

M.SEND_INTERVAL = 0.033  -- ~30Hz batching (every frame at 30fps)

--------------------------------------------------------------------------------
-- State
--------------------------------------------------------------------------------

M._lockstep = nil
M._is_host = false
M._mp_active = false

-- Host: event capture
M._event_queue = {}       -- Ordered events pending send
M._seq = 0                -- Monotonic sequence number
M._last_send = 0

-- Host: hook tracking
M._hooks_installed = false
M._original_animation_start = nil
M._health_system_hooked = false
M._original_health_update = nil

-- Host: death tracking (detect HP→0 transitions)
M._prev_hp = {}           -- {[entity_id] = last_hp} for death detection

-- Client: replay
M._replay_queue = {}      -- Events from host to process
M._last_replay_seq = 0

-- Stats
M._events_sent = 0
M._events_received = 0
M._batches_sent = 0

-- Client: gold guard (TASK-021)
M._gold_suppressed = 0        -- Net local gold change dropped this level
M._gold_suppressed_count = 0

--------------------------------------------------------------------------------
-- Entity Key: stable cross-client identifier
--
-- Towers:   "h:<holder_id>"     e.g. "h:3"
-- Heroes:   template_name       e.g. "hero_denas"
-- Clones:   "<template>:<host id>" e.g. "hero_durax_clone:812" (TASK-462)
-- Soldiers: "h:<holder_id>:<slot>" e.g. "h:3:2"
-- Enemies:  numeric entity ID   e.g. 54
--------------------------------------------------------------------------------

-- The tower a soldier names (TASK-413): soldier.tower_id is an id, or the
-- tower table itself (KRO's druid bear: `s.soldier.tower_id = this.owner`,
-- kr3 game_scripts.lua:1406). Only a tower in the store counts.
function M.soldier_tower(entity, store)
  local tid = entity.soldier and entity.soldier.tower_id
  if tid == nil or type(store) ~= "table" or type(store.entities) ~= "table" then return nil end
  if type(tid) == "table" then
    return (tid.id ~= nil and store.entities[tid.id] == tid) and tid or nil
  end
  return store.entities[tid]
end

-- A unit with no soldier component that its owner tower lists in
-- barrack.soldiers (TASK-413: KRF's mecha, kr2 game_templates.lua:2389,
-- tower_mech.update :3692-3700): that tower's holder and the slot, or nil.
function M.listed_unit_slot(entity)
  local own = entity.owner
  if entity.soldier ~= nil or type(own) ~= "table" or type(own.tower) ~= "table"
      or own.tower.holder_id == nil or type(own.barrack) ~= "table"
      or type(own.barrack.soldiers) ~= "table" then
    return nil
  end
  for slot, u in pairs(own.barrack.soldiers) do
    if u == entity then return own.tower.holder_id, slot end
  end
  return nil
end

-- Hero clones (TASK-462): KRO's hero_durax_clone is the one hero template
-- with a `clone` table (kr3 game_templates.lua:8936-8941), and two can live
-- at once, so a clone goes by its host id too (its copy keeps it,
-- APPLY_INSERT): key "<template>:<id>", rng `bid`. A whole id in
-- [1, MAX_HOST_ID] or nil.
function M.clone_id_ok(v)
  return type(v) == "number" and v == math.floor(v) and v >= 1 and v <= M.MAX_HOST_ID
end

-- Client: with an id, only a hero with a `clone` table and template `t` at
-- that id; without one, the hero of template `t`, never a clone (as
-- target_sync's named_hero).
function M.named_hero(store, t, id)
  if id ~= nil then
    local e = M.clone_id_ok(id) and store.entities[id] or nil
    if type(e) == "table" and e.hero and e.clone ~= nil and e.template_name == t then
      return e
    end
    return nil
  end
  local e = util.find_hero_by_template(store, t)
  if e and e.clone ~= nil then return nil end
  return e
end

local function entity_key(entity)
  if not entity then return nil end
  if entity.tower and entity.tower.holder_id then
    return "h:" .. entity.tower.holder_id
  end
  if entity.hero and entity.template_name then
    if entity.clone ~= nil and M.clone_id_ok(entity.id) then
      return entity.template_name .. ":" .. entity.id
    end
    return entity.template_name
  end
  if entity.soldier and entity.soldier.tower_id then
    -- Find the tower to get holder_id
    local store = M._lockstep and M._lockstep.store
    if store and store.entities then
      local tower = M.soldier_tower(entity, store)
      if tower and tower.tower and tower.tower.holder_id and tower.barrack then
        for slot, sol in pairs(tower.barrack.soldiers) do
          if type(sol) == "table" and sol.id == entity.id then
            return "h:" .. tower.tower.holder_id .. ":" .. slot
          end
        end
      end
    end
  end
  local lh, ls = M.listed_unit_slot(entity)
  if lh ~= nil then return "h:" .. lh .. ":" .. ls end
  return entity.id
end

-- Resolve entity key back to entity on the client
local function resolve_entity(key, store)
  if not key or not store or not store.entities then return nil end

  if type(key) == "number" then
    return M.host_copy_at(store, key)   -- TASK-490: never a client-local entity
  end

  if type(key) == "string" then
    -- Tower: "h:<holder_id>"
    if key:sub(1, 2) == "h:" then
      local rest = key:sub(3)
      local colon = rest:find(":")
      if colon then
        -- Soldier: "h:<holder_id>:<slot>"
        local holder_id = rest:sub(1, colon - 1)
        local slot = tonumber(rest:sub(colon + 1))
        local tower = util.find_tower_by_holder(store, holder_id)
        if tower and tower.barrack and tower.barrack.soldiers and slot then
          local sol = tower.barrack.soldiers[slot]
          if type(sol) == "table" then return sol end
        end
      else
        -- Tower: "h:<holder_id>"
        return util.find_tower_by_holder(store, rest)
      end
    end

    -- Hero: template_name, a clone "<template>:<host id>" (TASK-462).
    -- W25B-04: or a loader-tagged hero (kr1__hero_alleria in Origins, the
    -- host's entity_key); named_hero returns heroes only.
    if key:sub(1, 5) == "hero_" or key:find("^kr[1fo]__hero_") then
      local t, id = key:match("^([%w_]+):(%d+)$")
      if t then return M.named_hero(store, t, tonumber(id)) end
      return M.named_hero(store, key)
    end
  end

  return nil
end

--------------------------------------------------------------------------------
-- Barrack soldiers in hp events (TASK-064)
--
-- Each machine's barrack creates its own soldiers (scripts.lua:1913-1945), so
-- their entity ids differ. The host's dmg/heal/die for one names it by
-- holder and slot (bh, bs) instead of tid/eid, and the client applies it to
-- its own live soldier in that slot. Covers every tower that keeps soldiers
-- in barrack.soldiers: barrack 1-3, paladin, barbarian, the sorcerer's
-- elemental, and the mercenary towers (elf, sasquash), whose list is packed
-- when a soldier is removed (scripts.lua:1998), so their slots stay equal only
-- while both sides remove on the same tick.
--------------------------------------------------------------------------------

M.MAX_BARRACK_SLOT = 8        -- KR1 barracks hold at most 4 (game_templates.lua:1761)
M.MAX_HOLDER_LEN = 16
M.MAX_HOLDER_NUMBER = 1000000
M.SOLDIER_LOG_MAX = 20        -- soldier death lines at info per level, then debug

M._soldier_log_n = 0          -- soldier death info lines written this level
M._host_soldier_deaths = 0    -- host: slot-keyed die events sent this level

-- Host: holder id and slot of a barrack soldier, or nil when it has none
-- that the client could match: no tower, or soldier or tower on its way
-- out (upgrade swaps soldiers at systems.lua:750-789, a sale removes them
-- at scripts.lua:1880-1887; both run on both sides from the same command).
local function barrack_slot(entity, store)
  if entity.pending_removal then return nil end
  local tower = M.soldier_tower(entity, store)
  if not tower or tower.pending_removal or not tower.tower then return nil end
  local holder = tower.tower.holder_id
  local soldiers = tower.barrack and tower.barrack.soldiers
  if holder == nil or type(soldiers) ~= "table" then return nil end
  for slot, s in pairs(soldiers) do
    if s == entity then return holder, slot end
  end
  return nil
end

-- Peer-sent holder id: level data uses short strings ("4"), numbers are
-- accepted as whole numbers in range.
local function holder_ok(v)
  if type(v) == "string" then
    return #v >= 1 and #v <= M.MAX_HOLDER_LEN and v:match("^[%w_]+$") ~= nil
  end
  return type(v) == "number" and v == math.floor(v) and v >= 0 and v <= M.MAX_HOLDER_NUMBER
end

local function slot_ok(v)
  return type(v) == "number" and v == math.floor(v) and v >= 1 and v <= M.MAX_BARRACK_SLOT
end

local function is_slot_event(ev)
  return ev.bh ~= nil or ev.bs ~= nil
end

-- Client: this side's live barrack soldier in slot bs of the barrack on
-- holder bh, or nil. Only an entity in store.entities that its tower lists
-- in that slot and that names that tower back can match, so a bad or stale
-- key never reaches any other entity.
local function find_slot_soldier(store, bh, bs)
  if not holder_ok(bh) or not slot_ok(bs) then return nil end
  for _, t in pairs(store.entities) do
    if t.tower and t.tower.holder_id == bh and t.barrack and not t.pending_removal then
      local soldiers = t.barrack.soldiers
      local s = type(soldiers) == "table" and soldiers[bs] or nil
      if type(s) == "table" and not s.hero and type(s.soldier) == "table"
          and (s.soldier.tower_id == t.id or s.soldier.tower_id == t)   -- kr3 :1406
          and type(s.health) == "table"
          and not s.health.dead and not s.pending_removal
          and s.id ~= nil and store.entities[s.id] == s then
        return s
      end
      return nil
    end
  end
  return nil
end

-- Soldier death lines: the first SOLDIER_LOG_MAX per level at info (the
-- tester matches host and client lines by holder and slot), then debug.
local function soldier_log(fmt, ...)
  M._soldier_log_n = M._soldier_log_n + 1
  if M._soldier_log_n <= M.SOLDIER_LOG_MAX then
    log.info(fmt, ...)
  else
    log.debug(fmt, ...)
  end
end

--------------------------------------------------------------------------------
-- Host: Push event to queue
--------------------------------------------------------------------------------

local function push_event(ev)
  if not M._is_host then return end
  table.insert(M._event_queue, ev)
end

--------------------------------------------------------------------------------
-- Ignus's surge dash (TASK-083; the owner 2026-12-13: "put the dash client side").
-- On the host his own script stands in the `surgeOfFlame` pose until it ends
-- (y_animation_play, kr1/game_scripts.lua:2979), then U.walk (unsnapped)
-- moves him each tick at max_speed * speed_factor (set at :2975) straight to
-- motion.dest (set at :2977), and he stays where the last step puts him: his
-- rally (:2992-2993). U.walk's last step is a full step (all/utils.lua:
-- 552-564), so he stops n = ceil(L / step) steps from where he started,
-- just past motion.dest. The host sends that point, whole px, as mx/my in
-- the surgeOfFlame anim event. The client copy is held for the anim (TASK-078);
-- while held it is moved toward that point at its own dash speed once its
-- pose ends, and stops there (or on death, the end of the hold, or DASH_MAX_S),
-- then takes it as its rally like the game (:2992-2993), the same whole
-- point the host's rally (TASK-073) sends. Its script stays paused, so it
-- fights nothing; the mirrored aura (TASK-075) shares its pos table
-- (:7616) and its smoke follows it (all/systems.lua:1605-1610). The only
-- place the mod moves a hero's position from host data: only these names
-- and LUNGE_ANIMS below.
--
-- TASK-533 (KRF L10): the dragon's feast lunge. kr2 game_scripts.lua,
-- scripts.hero_dragon.update's feast branch: U.find_nearest_enemy, then
-- `feast` plays and this.pos moves 1/steps of the way to (target.x,
-- target.y - 1) each tick, steps = floor(fts(9) / tick_length), the first
-- in the anim's own pass; it stays there (no rally write) until its next
-- move. The copy's finder is nil, so it never lunged and every enemy hold
-- on it was judged from its rally point. The host sends that point, whole
-- px, as mx/my in the feast anim event (the target its finder just named,
-- target_sync's _mp_last_target); the copy takes the same steps from where
-- it stands, as a dash with `steps` (no pose wait, no rally write).
--------------------------------------------------------------------------------

M.LUNGE_ANIMS = { hero_dragon = { feast = 9 } }   -- frames: fts(9), kr2 GS feast branch
M.LUNGE_MAX_PX = 120    -- feast max_range 60 (kr2 GT hero_dragon) + 60 of copy lag
M.LUNGE_FPS = 30        -- FPS in fts (all/constants.lua:4)

M.DASH_ANIMS = { hero_ignus = { surgeOfFlame = true } }   -- GT:3413-3414
M.DASH_MAX_PX = 200     -- the game's farthest: 130 px range (GT:3422) + slot + one step
M.DASH_MAX_S = 1.0      -- client clock, from the anim's arrival
local MAX_DASH_COORD = 4096   -- as MAX_FX_COORD: the map is about 1000 px
-- [HERO_DASH] lines: one per dash on the client, the first DASH_LOG_MAX per
-- level at info, then debug. A surge is at most every 4 s (GT:3418), 75 in 5
-- minutes. Cleared in init only, not in reset() (S64-2).
M.DASH_LOG_MAX = 100
M._dash_log_n = 0
M._dash_dropped = 0     -- mx/my not used (bad, other hero or anim, dead copy)

local function dash_anim(entity, name)
  local names = M.DASH_ANIMS[entity.template_name]
  return type(names) == "table" and names[name] == true
end

local function whole_coord_ok(v)
  return type(v) == "number" and v == v and v == math.floor(v)
    and v >= -MAX_DASH_COORD and v <= MAX_DASH_COORD
end

-- TASK-533: a LUNGE_ANIMS anim's frames for this hero, or nil.
function M.lunge_frames(entity, name)
  local names = M.LUNGE_ANIMS[entity.template_name]
  return type(names) == "table" and names[name] or nil
end

-- Host: where the lunge leaves the hero (see LUNGE_ANIMS), whole px, or nil:
-- the target its finder named in this pass, which the game's step aims at.
function M.host_lunge_end(entity, store)
  local ents = type(store) == "table" and store.entities
  local t = type(ents) == "table" and ents[entity._mp_last_target]
  local p = type(t) == "table" and t.pos
  if type(p) ~= "table" or type(p.x) ~= "number" or type(p.y) ~= "number" then return nil end
  local mx, my = math.floor(p.x + 0.5), math.floor(p.y - 1 + 0.5)
  if not whole_coord_ok(mx) or not whole_coord_ok(my) then return nil end
  return mx, my
end

-- The timed attack that plays `name` first, and its speed factor (the
-- surge: timed_attacks.list[2], GT:3412-3423), from this side's entity.
local function dash_speed(entity, name)
  local m = entity.motion
  local ta = type(entity.timed_attacks) == "table" and entity.timed_attacks.list
  if type(m) ~= "table" or type(m.max_speed) ~= "number" or type(ta) ~= "table" then
    return nil
  end
  for _, a in ipairs(ta) do
    if type(a) == "table" and type(a.animations) == "table" and a.animations[1] == name
        and type(a.speed_factor) == "number" then
      return m.max_speed * a.speed_factor
    end
  end
  return nil
end

-- Host: the point U.walk will leave the hero at (see above), whole px, or
-- nil. Called as the pose starts, so motion.dest and the dash speed are set.
local function host_dash_end(entity)
  local m, p = entity.motion, entity.pos
  local store = M._lockstep and M._lockstep.store
  local tl = store and store.tick_length
  if type(m) ~= "table" or type(m.dest) ~= "table" or type(p) ~= "table"
      or type(tl) ~= "number" or type(m.max_speed) ~= "number" then
    return nil
  end
  local step = m.max_speed * tl
  local dx, dy = m.dest.x - p.x, m.dest.y - p.y
  local len = math.sqrt(dx * dx + dy * dy)
  if not (step > 0 and step < math.huge) or len ~= len then return nil end
  local ux, uy = 1, 0                      -- V.angleTo(0, 0) is 0
  if len > 0 then ux, uy = dx / len, dy / len end
  local n = math.max(1, math.ceil(len / step))
  local mx = math.floor(p.x + ux * step * n + 0.5)
  local my = math.floor(p.y + uy * step * n + 0.5)
  if not whole_coord_ok(mx) or not whole_coord_ok(my) then return nil end
  return mx, my
end

local function dash_log(entity, d, why, store)
  M._dash_log_n = M._dash_log_n + 1
  local write = M._dash_log_n <= M.DASH_LOG_MAX and log.info or log.debug
  write("[HERO_DASH] %s from (%d,%d) to (%d,%d) at (%d,%d) ticks=%d end=%s dropped=%d tick=%d",
    tostring(entity.template_name), math.floor(d.x0 + 0.5), math.floor(d.y0 + 0.5), d.x, d.y,
    math.floor(entity.pos.x + 0.5), math.floor(entity.pos.y + 0.5), d.ticks, why,
    M._dash_dropped, store.tick or -1)
end

local function dash_drop(why)
  M._dash_dropped = M._dash_dropped + 1
  log.debug("hero dash dropped (%s), dropped=%d", why, M._dash_dropped)
end

-- Client: a surgeOfFlame anim with mx/my, just played on `entity` (nil when
-- it was not played). Anything that is not a whole point within DASH_MAX_PX
-- of a live copy of a DASH_ANIMS hero, for that anim, is dropped and counted.
-- TASK-533: a LUNGE_ANIMS anim the same, within LUNGE_MAX_PX.
local function client_dash_start(entity, ev, store)
  if not entity then return dash_drop("anim not played") end
  local frames = M.lunge_frames(entity, ev.n)
  if not entity.hero or not (frames or dash_anim(entity, ev.n)) then
    return dash_drop("not a dash anim")
  end
  if type(entity.health) == "table" and entity.health.dead then return dash_drop("dead") end
  if store.entities[entity.id] ~= entity or type(entity.pos) ~= "table" then
    return dash_drop("not in store")
  end
  if not whole_coord_ok(ev.mx) or not whole_coord_ok(ev.my) then return dash_drop("bad point") end
  local dx, dy = ev.mx - entity.pos.x, ev.my - entity.pos.y
  -- S533-2 (TASK-541): written so a NaN distance (a non-finite pos) is too far
  if not (dx * dx + dy * dy <= M.DASH_MAX_PX * M.DASH_MAX_PX) then return dash_drop("too far") end
  if frames then return M.lunge_start(entity, ev, frames, store) end
  local speed = dash_speed(entity, ev.n)
  if not speed or not (speed > 0 and speed < math.huge) then return dash_drop("no speed") end
  entity._mp_dash = { x = ev.mx, y = ev.my, x0 = entity.pos.x, y0 = entity.pos.y,
    name = ev.n, speed = speed, ends = (store.tick_ts or 0) + M.DASH_MAX_S, ticks = 0 }
end

-- Client (TASK-533): a lunge as the game steps it (see LUNGE_ANIMS), the
-- first step now: the host's came in the anim's own pass.
function M.lunge_start(e, ev, frames, store)
  local dx, dy = ev.mx - e.pos.x, ev.my - e.pos.y
  if not (dx * dx + dy * dy <= M.LUNGE_MAX_PX * M.LUNGE_MAX_PX) then   -- S533-2: NaN too
    return dash_drop("too far")
  end
  -- S533-1 (TASK-541): one lunge start per copy and tick (each takes its
  -- first step at once, so a flood moved the copy ~13 px per event). The
  -- honest dragon feasts once per 30 s cooldown (kr2 GT hero_dragon).
  local old = e._mp_dash
  if type(old) == "table" and old.steps and old.t0 ~= nil and old.t0 == store.tick then
    M.limit_count("lim_lunge_tick", e, store)
    return dash_drop("second lunge this tick")
  end
  local tl = store.tick_length
  local steps = type(tl) == "number" and tl > 0 and math.floor(frames / M.LUNGE_FPS / tl) or 0
  if not (steps >= 1 and steps < math.huge) then return dash_drop("no steps") end
  -- TASK-539: still walking its rally here (a move unread, or a walk not
  -- arrived). The game feasts only once y_hero_new_rally has returned, at
  -- the rally (kr2 GS scripts.hero_dragon.update), so the host's walk is over.
  -- Not a move this side ran after the feast's host tick k (`_mp_path_tick`,
  -- command_exec's hero_path): ahead of the host, a move the host gave after
  -- its feast is already walking here, and that move wins. It ran here no
  -- earlier than on the host, so a move kept here was the host's before k.
  local r, m, pt = e.nav_rally, e.motion, e._mp_path_tick
  local later = type(pt) == "number" and type(ev.k) == "number" and pt > ev.k
  local walk = not later and type(r) == "table" and type(r.pos) == "table"
    and (r.new == true or (type(m) == "table" and m.arrived == false)) and r.pos or nil
  e._mp_dash = { x = ev.mx, y = ev.my, x0 = e.pos.x, y0 = e.pos.y, name = ev.n,
    steps = steps, sx = dx / steps, sy = dy / steps, moving = true,
    ends = (store.tick_ts or 0) + M.DASH_MAX_S, ticks = 0, walk = walk, t0 = store.tick }
  M.dash_tick(e, store, true)
end

-- Client (TASK-539): a lunge that began mid-walk ends that walk at the lunge
-- point, as the host's had ended. In place: the game's walk holds
-- `dest = r.pos` (all/script_utils.lua:514) and walks to motion.dest, a
-- clone (all/utils.lua:517), so its next U.walk arrives at once and the walk
-- returns; an unread `new` walks 0 px. A move given during the lunge put a
-- new r.pos table (hero_path): that move wins, nothing is written.
function M.lunge_walk_end(e, d)
  local r, m = e.nav_rally, e.motion
  if type(r) ~= "table" or r.pos ~= d.walk then return end
  r.pos.x, r.pos.y = d.x, d.y
  if type(r.center) == "table" then r.center.x, r.center.y = d.x, d.y end
  if type(m) == "table" and type(m.dest) == "table" then m.dest.x, m.dest.y = d.x, d.y end
end

local function dash_end(e, d, why, store)
  e._mp_dash = nil
  if why == "arrived" and not d.steps then   -- a lunge keeps its rally (TASK-533)
    -- His rally, as the game's :2992-2993 (and the host's, TASK-073); not
    -- over a player move still waiting for his script.
    local r = e.nav_rally
    if type(r) == "table" and not r.new then
      r.pos = { x = d.x, y = d.y }
      r.center = { x = d.x, y = d.y }
    end
  elseif why == "arrived" and d.walk then
    M.lunge_walk_end(e, d)
  end
  dash_log(e, d, why, store)
end

-- Client, from target_sync's main_script wrapper, once per game tick for an
-- entity with _mp_dash: `held` is true while its script is paused for an
-- anim. One step of the dash, or its end.
function M.dash_tick(e, store, held)
  local d = e._mp_dash
  if type(d) ~= "table" then e._mp_dash = nil return end
  if d.rush then   -- TASK-578
    -- TASK-601 (N578-2): a step that throws ends the rush with no boost left.
    local ok, err = pcall(M.rush_tick, e, d, store)
    if not ok then
      if e._mp_dash == d then e._mp_dash = nil end
      M.rush_unboost(e)
      log.error("hero rush step failed, rush ended: %s", tostring(err))
    end
    return
  end
  local why
  if not held then why = "hold over"
  elseif type(e.health) == "table" and e.health.dead then why = "dead"
  elseif store.entities[e.id] ~= e then why = "gone"
  elseif (store.tick_ts or 0) > d.ends then why = "time"
  end
  if why then return dash_end(e, d, why, store) end
  if not d.moving then
    -- The pose first, as the game (U.y_animation_play, all/utils.lua:366-374)
    local s = type(e.render) == "table" and type(e.render.sprites) == "table"
      and e.render.sprites[1]
    if type(s) == "table" and s.name == d.name and not ((s.runs or 0) > 0) then return end
    d.moving = true
  end
  if d.steps then   -- TASK-533: the game's lunge step, the last one exact
    d.ticks = d.ticks + 1
    if d.ticks >= d.steps then
      e.pos.x, e.pos.y = d.x, d.y
      return dash_end(e, d, "arrived", store)
    end
    e.pos.x, e.pos.y = e.pos.x + d.sx, e.pos.y + d.sy
    return
  end
  local step = d.speed * (store.tick_length or 0)
  local dx, dy = d.x - e.pos.x, d.y - e.pos.y
  local len = math.sqrt(dx * dx + dy * dy)
  d.ticks = d.ticks + 1
  if len <= step then
    e.pos.x, e.pos.y = d.x, d.y           -- in place: the aura shares this table
    return dash_end(e, d, "arrived", store)
  end
  if not (step > 0) then return dash_end(e, d, "no step", store) end
  e.pos.x, e.pos.y = e.pos.x + dx / len * step, e.pos.y + dy / len * step
end

--------------------------------------------------------------------------------
-- TASK-578 (KRF): the minotaur's bullrush, kr2 game_scripts.lua
-- scripts.hero_minotaur.update, timed_attacks.list[3] (kr2 GT:8949-8968).
-- The host's hero multiplies max_speed by speed_factor (4: 90 -> 360 px/s,
-- :17596), plays rush_start, then U.walk to the target's melee slot, re-aimed
-- every tick; where that walk stops becomes his rally (:17643-17644) and the
-- speed is divided back (:17669). The end exists only when the walk stops, so
-- the anim event can't carry it: the copy learns it from the host's rally
-- (command_exec follow_host_rally, TASK-073), 37-74 ticks (60 fps) after its
-- rush_start replay in TASK-570/20261220-015748, and walked it at 90 px/s.
-- Here, after a rush_start the copy waits up to RUSH_WAIT_S for that rally
-- (a new nav_rally.pos table, no `new`, no hero_path since), then its own
-- script's walk back (SU.soldier_go_back_step, all/script_utils.lua:2154)
-- runs at the game's dash speed, the same multiply and divide as the host's,
-- with the factor from the copy's own template, until it stands on the rally.
-- No position write and no packet field: max_speed only.
--------------------------------------------------------------------------------
M.RUSH_ANIMS = { hero_minotaur = { rush_start = true } }   -- kr2 GT:8951
M.RUSH_WAIT_S = 3.0     -- client clock: the rally wait, then the walk cap
M.RUSH_MAX_PX = 450     -- max_range 350 (kr2 GT:8958) + slot + copy lag

function M.rush_anim(entity, name)
  local names = M.RUSH_ANIMS[entity.template_name]
  return type(names) == "table" and names[name] == true
end

-- The copy's speed back as the game's :17669, a divide, so a slow mod
-- applied meanwhile stays right.
function M.rush_unboost(e)
  local f, m = e._mp_rush_f, e.motion
  e._mp_rush_f = nil
  if type(f) == "number" and type(m) == "table" and type(m.max_speed) == "number" then
    m.max_speed = m.max_speed / f
  end
end

-- [HERO_RUSH] lines share the [HERO_DASH] budget (DASH_LOG_MAX per level).
function M.rush_end(e, d, why, store)
  if e._mp_dash == d then e._mp_dash = nil end
  M.rush_unboost(e)
  M._dash_log_n = M._dash_log_n + 1
  local write = M._dash_log_n <= M.DASH_LOG_MAX and log.info or log.debug
  local p = type(e.pos) == "table" and e.pos or d
  write("[HERO_RUSH] %s from (%.0f,%.0f) to %s at (%.0f,%.0f) ticks=%d end=%s tick=%d",
    tostring(e.template_name), d.x0, d.y0,
    d.x and string.format("(%.0f,%.0f)", d.x, d.y) or "none", tonumber(p.x) or -1,
    tonumber(p.y) or -1, d.ticks, why, store.tick or -1)
end

-- Client: a rush_start just played on `e`, a live copy in the store.
function M.rush_start(e, store)
  local old = e._mp_dash
  if type(old) == "table" and old.rush then M.rush_end(e, old, "replaced", store) end
  M.rush_unboost(e)   -- left by a step that threw (target_sync clears _mp_dash)
  if type(e.health) == "table" and e.health.dead then return dash_drop("dead") end
  local r, p, m = e.nav_rally, e.pos, e.motion
  if store.entities[e.id] ~= e or type(r) ~= "table" or type(p) ~= "table" then
    return dash_drop("not in store")
  end
  local speed = dash_speed(e, "rush_start")
  if not speed or not (speed > 0 and speed < math.huge) then return dash_drop("no speed") end
  e._mp_dash = { rush = true, rp = r.pos, pt = e._mp_path_tick, f = speed / m.max_speed,
    x0 = p.x, y0 = p.y, ends = (store.tick_ts or 0) + M.RUSH_WAIT_S, ticks = 0 }
end

-- Client, from dash_tick before the copy's script runs, held or not.
-- TASK-583: a player move ends the record only once it has armed (`to`).
-- Before that the host is still dashing, and a move it ran there is
-- swallowed by the dash (kr2 GS:17643-17648: the rush end becomes its
-- rally). The copy walks the move; the host's rally (follow_host_rally, only
-- stamps no older than the move) then turns that walk and arms the boost. A
-- move's own rally table never arms it: with no host rally the record times
-- out (RUSH_WAIT_S from rush_start) and the move is walked at its own speed.
function M.rush_tick(e, d, store)
  local r, m, why = e.nav_rally, e.motion, nil
  if type(e.health) == "table" and e.health.dead then why = "dead"
  elseif store.entities[e.id] ~= e then why = "gone"
  elseif type(r) ~= "table" then why = "move"
  elseif d.to and (r.new or e._mp_path_tick ~= d.pt) then why = "move"
  elseif (store.tick_ts or 0) > d.ends then why = "time"
  elseif d.to and r.pos ~= d.to then why = "rally moved"
  end
  if why then return M.rush_end(e, d, why, store) end
  d.ticks = d.ticks + 1
  local q = r.pos
  if not d.to then
    local w = e._mp_path_walk   -- command_exec hero_path: the move's rally table
    if q == d.rp or (type(w) == "table" and q == w.pos) then return end   -- no host rally yet
    if type(q) ~= "table" or type(q.x) ~= "number" or type(q.y) ~= "number"
        or type(m) ~= "table" or type(m.max_speed) ~= "number" then
      return M.rush_end(e, d, "bad rally", store)
    end
    local dx, dy = q.x - e.pos.x, q.y - e.pos.y
    if not (dx * dx + dy * dy <= M.RUSH_MAX_PX * M.RUSH_MAX_PX) then   -- NaN too
      return M.rush_end(e, d, "too far", store)
    end
    -- r2 (review r1 item 1): a move's walk the host's rally didn't turn
    -- (TASK-581 needs motion.arrived == false; the tick a waypoint is reached
    -- yields with arrived, all/script_utils.lua:517-541) is turned here, as
    -- follow_host_rally does: its held dest (w.pos) and motion.dest to the
    -- rally, the points left dropped. Else the boost runs the move's points.
    local md = m.dest
    if type(w) == "table" and type(w.pos) == "table" and type(w.pts) == "table"
        and type(md) == "table" then
      local on = md.x == w.pos.x and md.y == w.pos.y
      for _, p in ipairs(w.pts) do
        if on then break end
        on = type(p) == "table" and p.x == md.x and p.y == md.y
      end
      if on then
        w.pos.x, w.pos.y, md.x, md.y = q.x, q.y, q.x, q.y
        if type(e.nav_grid) == "table" then e.nav_grid.waypoints = {} end
        e._mp_path_walk = nil
      end
    end
    d.x, d.y, d.to, d.pt = q.x, q.y, q, e._mp_path_tick   -- a later move wins
    d.ends = (store.tick_ts or 0) + M.RUSH_WAIT_S
    -- r3 (TASK-578/20261220-033025): a standing 1 s freeze from the host's
    -- rush_loop/rush_end, replayed while this copy still stood on its old
    -- rally, outlived this rally by 20+ ticks (copy unmoved 16404-16426).
    -- The host's dash is over by now: walk at once.
    e._mp_anim_freeze_until = nil
    -- r5 (TASK-578/20261220-044629, rally 7174): the host's hero let its
    -- melee target go at the rush start (kr2 GS:17588 U.unblock_target,
    -- before the :17596 multiply). A copy still blocking one stood in its
    -- slot, so its script never walked back to the rally. Let go here too.
    local U = package.loaded["utils"] or package.loaded["all.utils"]
    if type(e.soldier) == "table" and e.soldier.target_id ~= nil
        and type(U) == "table" and type(U.unblock_target) == "function" then
      U.unblock_target(store, e)
    end
    -- TASK-601 (S578r5-1): the boost after the unblock, as the game's order.
    e._mp_rush_f = d.f
    m.max_speed = m.max_speed * d.f
  end
  if e.pos.x == d.x and e.pos.y == d.y then return M.rush_end(e, d, "arrived", store) end
end

-- True while `e` walks a rush to the host's end point (boosted): only
-- rush_tick sets `to` on a _mp_dash record.
function M.rush_walking(e)
  local d = e._mp_dash
  return type(d) == "table" and d.to ~= nil
end

--------------------------------------------------------------------------------
-- Enemy cast animations (TASK-093)
--
-- The shaman's heal cast (kr1/game_scripts.lua:4095, scripts.enemy_shaman
-- .update) plays only on the host: the client's copy finds no targets
-- (target_sync's nil finders) and walks on. The host sends the cast as an
-- `ecast` event {eid = enemy host id, n = animation, k = host tick}; the
-- client plays it on its copy before the main_script pass of tick k (held
-- like the hp events, or on arrival when late) and holds the copy's script
-- for the animation's length, as the host's stands for it (cast_time, then
-- y_animation_wait, :4098-4125).
-- Only these templates and names, each checked in the game:
--   enemy_shaman: update = enemy_shaman.update (GT:5392), heal (GT:5402),
--     frames 88-111 (kr1/data/game_animations.lua:634) = 24 / 30 s
--   eb_gulthak:  update = enemy_shaman.update (GT:7748), heal (GT:7782),
--     frames 55-86 (game_animations.lua:3147) = 32 / 30 s. Its modifier is
--     mod_gulthak_heal (GT:7787), but the cast goes through the same script.
-- Animations run at FPS = 30 (all/animation_db.lua:17, all/constants.lua:4).
-- Both cast at most every 8 s (cooldown, GT:5404 and GT:7784).
--   eb_juggernaut (TASK-118): update = eb_juggernaut.update (GT:7295), both
--     timed attacks play `shoot` (GT:7329, the bomb's a deep clone :7338),
--     frames 78-125 (game_animations.lua:3012-3016) = 48 / 30 s. The host's
--     boss stands from the tick it starts (GS:4880) until y_animation_wait
--     ends (GS:4906): the render pass after main_script sets runs = 1 at
--     95 ticks (all/systems.lua:2005-2007, all/animation_db.lua:134-138), so it
--     walks again 96 ticks (1.6 s) on. Its hold is half a tick shorter, so
--     the float sum ts + hold can never keep the copy one tick longer. The
--     missile needs U.find_soldiers_in_range (GS:4869), nil on the client;
--     the copy's own timed attacks are switched off (mute_copy_timed_attacks
--     below) and it stands only for the host's shots.
--   enemy_troll_chieftain (TASK-122): update = enemy_troll_chieftain.update
--     (GT:6116). A rage cast is 3 loops (GT:6126), each `special` (GT:6122),
--     frames 107-121 (game_animations.lua:1539-1543) = 15 / 30 s: start, wait
--     cast_time, queue the rage and heal, y_animation_wait (GS:4271-4281), so
--     the chieftain stands 30 ticks per loop, 90 in all, and each loop is its
--     own cast. Its targets come from U.find_enemies_in_range (GS:4221),
--     nil on the client, so the copy never casts by itself: it takes
--     delay_attack 0.5 and walks on (GS:4266-4267), losing no walk tick (the
--     walk's break returns before its step, all/script_utils.lua:2749-2750).
--     Its timed attack is left on: nothing to switch off. The rage and heal
--     reach the client as the host's enemy buffs (host_authority
--     ENEMY_MODIFIERS, command_exec on the client).
--   eb_veznan (TASK-129): update = eb_veznan.update (GT:7443). His tower trap
--     and his portals (timed attacks 1 and 2, GT:7528-7571) play `spellDown`
--     in his tower and `spell` once he walks (battle.ba/pa_animation,
--     GT:7665-7666, set at GS:5424-5425). Each is a stand of attack_duration
--     fts(44) = 88 ticks (GS:5264-5288, :5296-5315): start, hit_time, the
--     28-frame anim (game_animations.lua:3459-3468), then the rest of the 44
--     frames. Trap and portal can run back to back in one pass (GS:5407-5413,
--     :5447-5453), 88 ticks apart. His copy's own casts are switched off
--     (mute_copy_timed_attacks), and its phases follow the host's signals
--     ("Boss phase signals" below).
--   eb_jt (TASK-120): update = eb_jt.update (GT:7363). His freeze needs
--     U.find_towers_in_range (GS:5025), nil on the client, so his copy never
--     stood for it. The host's stands for the `freeze` anim, frames 108-136
--     (game_animations.lua:3062-3066) = 29 frames: started at GS:5033,
--     y_wait hit_time, the ices, y_animation_wait (:5062), so 58 ticks (2N);
--     then `breath`, looped (:5066), for y_enemy_wait exhausted_duration 4 s
--     (:5068, GT:7405). Each is its own cast; breath loops on the copy as on
--     the host (ENEMY_CAST_LOOPED). His copy's own freeze timer is switched
--     off (HOST_ONLY_TIMED). A copy that is dying takes no cast: the host's
--     breath can start in the same resume as its death (GS:5066-5070, the
--     stun from on_damage ends the wait at once).
--   eb_moloch (TASK-272): update = eb_moloch.update (GT:8000). His horn
--     (timed attack 1, GT:8039-8048) stands for `horn_attack`, frames 110-152
--     (game_animations.lua:3299-3303) = 43 frames: started at GS:6099, then
--     y_enemy_wait hit_time, the kill, fx, y_wait fts(12), y_animation_wait
--     (GS:6101-6132), so 86 ticks (2N), and he walks in the pass it ends. Its
--     targets come from U.find_soldiers_in_range (GS:6092), nil on the
--     client, and his copy's own horn timer is switched off (HOST_ONLY_TIMED).
--   eb_kingpin (TASK-316): update = eb_kingpin.update (GT:7871). He stops
--     when stop_cooldown 5 s of walking have passed (ready_to_stop,
--     GS:5872-5876), picks one of his two timed attacks with table.random
--     (GS:5896), plays its animation twice (GS:5898, :5931), `eat` frames
--     43-84 and 5 post (game_animations.lua:3228-3239) or `heal` 88-113 and
--     2 post (:3240-3248), then stands until stop_time 5 s from the stop's
--     start (GS:5937, GT:7877) and walks in the pass that wait ends. The
--     stand is the hold (both plays are shorter). His copy's own stops are
--     switched off (HOST_ONLY_TIMED "stop"), so it never rolls or times
--     one; the host's second play comes inside the stand and only replays
--     the animation (CAST_STAND_REPLAY).
--------------------------------------------------------------------------------

M.JUGGERNAUT_SHOOT_S = 48 / 30 - 1 / 120
M.CHIEFTAIN_SPECIAL_S = 15 / 30 - 1 / 120
M.VEZNAN_CAST_S = 44 / 30 - 1 / 120
M.JT_FREEZE_S = 29 / 30 - 1 / 120
M.JT_BREATH_S = 4 - 1 / 120
M.MOLOCH_HORN_S = 43 / 30 - 1 / 120
M.KINGPIN_STAND_S = 5 - 1 / 120
M.DEMON_MAGE_SPECIAL_S = 28 / 30 - 1 / 120
M.HERETIC_LOOP_S = 1.75   -- TASK-465: a 147 px flight at 90 px/s is 1.63 s
-- TASK-558: the KRF saurian king's hammer, in animation frames (below).
M.SAURIAN_START_F, M.SAURIAN_LOOP_F, M.SAURIAN_LOOPS = 5, 38, 4
M.SAURIAN_HIT_F = { 11, 18 }
-- TASK-558 r3: his tongue swing, eb_saurian_king_attack 93-130 (KRF exe kr2
-- data/game_animations.lua).
M.SAURIAN_ATTACK_F = 38
-- TASK-558 r2: his hammer's cues, which his copy's script no longer makes
-- (kr2 game_scripts :10457-10466, :10529-10541): ha.sound fts(3) after each
-- loop's start and fts(10) after its first hit; each hit queues the quake
-- fts(4) on and an aura_screen_shake of amplitude idx / #max_damages (8).
M.SAURIAN_QUAKE = "SaurianKingBossQuake"
M.SAURIAN_SHAKE = "aura_screen_shake"
M.SAURIAN_SOUND_F, M.SAURIAN_HIT_SOUND_F, M.SAURIAN_QUAKE_F = 3, 10, 4
M.ENEMY_CAST_ANIMS = {
  enemy_shaman = { heal = 24 / 30 },
  eb_gulthak = { heal = 32 / 30 },
  eb_juggernaut = { shoot = M.JUGGERNAUT_SHOOT_S },
  enemy_troll_chieftain = { special = M.CHIEFTAIN_SPECIAL_S },
  eb_veznan = { spell = M.VEZNAN_CAST_S, spellDown = M.VEZNAN_CAST_S },
  eb_jt = { freeze = M.JT_FREEZE_S, breath = M.JT_BREATH_S },
  eb_moloch = { horn_attack = M.MOLOCH_HORN_S },
  eb_kingpin = { eat = M.KINGPIN_STAND_S, heal = M.KINGPIN_STAND_S },
  -- KRO (TASK-280): the plant block, attackPlants 23 frames (2026 kr3
  -- game_animations.lua gnoll_blighter_attackPlants 184-206), less half a
  -- tick as the horn: the host's script walks again in the pass its
  -- y_animation_wait ends.
  enemy_gnoll_blighter = { attackPlants = 23 / 30 - 1 / 120 },
  -- KRF Bluegale's storm (TASK-293): castStorm, frames 178-217 (2026 kr2
  -- data/game_animations.lua enemy_bluegale_castStorm) = 40 frames: start,
  -- wait shoot_time fts(14), queue the storm, y_animation_wait (kr2
  -- game_scripts enemy_bluegale.update), less half a tick as the horn.
  enemy_bluegale = { castStorm = 40 / 30 - 1 / 120 },
  -- TASK-330: the demon mage's shield. Its targets come from
  -- U.find_enemies_in_range (kr1/game_scripts.lua:4306), nil on the client,
  -- so its copy never cast and walked on. The host's starts `special`
  -- (:4331), waits cast_time fts(15), shields, then y_enemy_animation_wait
  -- (:4359): frames 87-114 (data/game_animations.lua:1704-1708) = 28 frames,
  -- less half a tick as the horn. Cooldown 6 s (game_templates.lua:6283), so
  -- the default CAST_MIN_GAP_S 4 drops only repeats.
  enemy_demon_mage = { special = M.DEMON_MAGE_SPECIAL_S },
  -- TASK-465: KRO twilight casters whose targets come from finders that are
  -- nil on the client (kr3 game_scripts), so their copies walked on while the
  -- host's stood. Frames from the 2026 kr3 data/game_animations.lua, less
  -- half a tick as the horn. Their mods come as vmr mods (visual_mirror).
  --   evoker heal (:10863-10898): `heal` 116-144 = 29 frames, cast_time
  --     fts(16), mods, y_animation_wait. Cooldown 4-7 s.
  enemy_twilight_evoker = { heal = 29 / 30 - 1 / 120 },
  --   scourger lash (:10518-10585): a.loops 3 plays of `special` (scourger_
  --     special 75-103 = 29 frames) back to back, each to its
  --     y_enemy_animation_wait, as the chieftain's 3 loops. Cooldown 5-7 s.
  enemy_twilight_scourger = { special = 29 / 30 - 1 / 120 },
  --   avenger last service (:10427-10453): `cast` 93-125 = 33 frames,
  --     cast_time fts(16), the mod, y_animation_wait. Cooldown 7 s.
  enemy_twilight_avenger = { cast = 33 / 30 - 1 / 120 },
  --   heretic consume (:10990-11085): consumeStart 149-168 = 20 frames (the
  --     kill, fx and balls inside it), consumeLoop (looped, 169-178) until
  --     its 3 balls arrive (decal_twilight_heretic_consume_ball, slowest
  --     max_v 90 px/s from a target at most range 125 away: about 1.6 s),
  --     then consumeEnd 179-197 = 19 frames and the mod on itself; a target
  --     that lived goes straight to consumeEnd. Servant (:11093-11135):
  --     shadowCast 198-224 = 27 frames (cast_time fts(15), 2 mods 0.1 s
  --     apart inside it).
  enemy_twilight_heretic = { consumeStart = 20 / 30 - 1 / 120,
    consumeLoop = M.HERETIC_LOOP_S, consumeEnd = 19 / 30 - 1 / 120,
    shadowCast = 27 / 30 - 1 / 120 },
  -- TASK-532: the KRO spider boss (eb_spider.update, kr3 GSC:13296-13379).
  -- Its long-range shot (timed list[1], :13300-13314) and its shot at a
  -- blocker (y_enemy_range_attacks, :13369) both play `attack` through
  -- y_enemy_do_ranged_attack (all/script_utils.lua:2827-2878): eb_spider_
  -- layerX_attack 42-70 = 29 frames (2026 kr3 game_animations), and it
  -- stands until the anim ends. The long-range finder is nil on the client,
  -- so the copy walked on while the host's stood; its blocker shots were its
  -- own (one at 43480, TASK-499/20261219-105955, read its jump 30 ticks late).
  -- Its copy's own shots are off (HOST_ONLY_TIMED below); it stands for the
  -- host's. Facing stays the copy's (visual only).
  eb_spider = { attack = 29 / 30 - 1 / 120 },
  -- TASK-533: KR1 Ulgukhai (eb_ulgukhai.update, kr1 game_scripts.lua:5967-
  -- 6007) walks on only after his swing's anim ends (y_enemy_melee_attacks,
  -- all/script_utils.lua:3165): eb_ulgukhai_attack 66-98 = 33 frames
  -- (data/game_animations.lua:3259-3263). His copy swings only at the
  -- host's (HOST_SWING below), so both walk on at the same tick.
  eb_ulgukhai = { attack = 33 / 30 - 1 / 120 },
  -- TASK-545: KR1 swamp thing (scripts.enemy_mixed.update, all/scripts.lua:
  -- 684-743) swings an area attack (kr1 game_templates.lua:6494-6505) and
  -- stands until the anim ends, its blocker dead or not (all/script_utils.lua:
  -- 3165-3171): enemy_swamp_thing_attack 72-102 = 31 frames (data/
  -- game_animations.lua:1929-1933). Its copy swings at the host's (HOST_SWING).
  enemy_swamp_thing = { attack = 31 / 30 - 1 / 120 },
  -- TASK-558: KRF's saurian king (eb_saurian_king.update, kr2 game_scripts
  -- :10450-10582) stops for his hammer (timed_attacks.list[1], cooldown 5 s
  -- from the hammer's end): y_animation_play `hammer_start`, then
  -- #max_damages / 2 = 4 loops of `hammer_loop` (start, y_wait hit_times
  -- fts(11) and fts(18), two hits, y_animation_wait), and walks in the pass
  -- the last loop ends. Frames (2026 kr2 data/game_animations.lua):
  -- hammer_start 50-54 = 5, hammer_loop 55-92 = 38, so 5 + 4 x 38 = 157
  -- frames, 314 ticks at 60 a second (TASK-558/20261219-222240 host audit:
  -- stops at ~32595, walks at ~32909). When it starts hangs on his melee
  -- loop, which the copy can't match (LINK-225), so the copy's own hammer is
  -- off (HOST_ONLY_TIMED) and it stands the whole stop from the host's
  -- start; the loops replay inside it (CAST_STAND_REPLAY). A loop that comes
  -- with no hold standing (its start lost) holds one loop, inside its stop's
  -- window (CAST_STOP_WINDOW). Stuns: CAST_STUN_CHECKS below.
  -- r3 (LINK-234): his melee swing (y_enemy_melee_attacks, kr2 :10566) eats
  -- his blocker at fts(6) and he stands out the anim, his copy walked at the
  -- death (TASK-558/20261219-234730 at 33800). His copy swings at the
  -- host's (HOST_SWING below), as TASK-545.
  eb_saurian_king = {
    hammer_start = (M.SAURIAN_START_F + M.SAURIAN_LOOPS * M.SAURIAN_LOOP_F) / 30 - 1 / 120,
    hammer_loop = M.SAURIAN_LOOP_F / 30 - 1 / 120,
    attack = M.SAURIAN_ATTACK_F / 30 - 1 / 120 },
  -- W15D: KRO convert casters (kr3 game_scripts enemy_bloodsydian_warlock.update
  -- :11888-11963 and eb_bram's timed list). Their gnoll finder is nil on the
  -- client, so the copy never cast and walked on while the host's stood. Each
  -- starts its anim, waits cast_time (fts(20) / fts(18)), queues the convert
  -- mods and y_enemy_animation_wait's. Frames (2026 kr3 game_animations):
  -- bloodsydianWarlock_convert 102-138 = 37, eb_bram_special 79-122 = 44,
  -- less half a tick as the horn. The mods come as vmr mods (visual_mirror).
  enemy_bloodsydian_warlock = { convert = 37 / 30 - 1 / 120 },
  eb_bram = { special = 44 / 30 - 1 / 120 },
}
-- Casts the host's script loops (the copy holds on a looped animation).
-- The heretic's loop hold is the longest flight; its consumeEnd cast sets
-- the hold's end when it comes sooner (play_cast).
M.ENEMY_CAST_LOOPED = { eb_jt = { breath = true },
  enemy_twilight_heretic = { consumeLoop = true } }
-- Casts whose script plays the animation again inside its stand (TASK-316):
-- a cast on a copy still in its hold replays the animation, and the hold's
-- end stays.
M.CAST_STAND_REPLAY = { eb_kingpin = true, eb_saurian_king = true }
-- TASK-558: seconds after a cast's start at which the host's script reads
-- unit.is_stunned and, when it is set, ends its stand there. The saurian
-- king checks at each loop's top and after each of its two hit waits (kr2
-- :10524, :10534, :10544, goto label_257_1); a stun between two checks leaves his
-- hammer going (stunned, he stands anyway). A copy stunned at one of these
-- points stands no longer for that cast (M.stun_cut_tick). hammer_start's
-- are all 4 loops'; a hammer_loop with its own hold has its 2 hit checks.
function M.saurian_checks(first)
  local h1 = M.SAURIAN_HIT_F[1] / 30
  local h2 = (M.SAURIAN_HIT_F[1] + M.SAURIAN_HIT_F[2]) / 30
  if not first then return { h1, h2 } end
  local t = {}
  for i = 0, M.SAURIAN_LOOPS - 1 do
    local top = (M.SAURIAN_START_F + i * M.SAURIAN_LOOP_F) / 30
    t[#t + 1] = top
    t[#t + 1] = top + h1
    t[#t + 1] = top + h2
  end
  return t
end
M.CAST_STUN_CHECKS = { eb_saurian_king = { hammer_start = M.saurian_checks(true),
  hammer_loop = M.saurian_checks(false) } }
-- Where it reads its own death in that stand: only at each loop's top; past
-- the last one it stands to the end (M.death_hold).
function M.saurian_tops()
  local t = {}
  for i = 0, M.SAURIAN_LOOPS - 1 do
    t[#t + 1] = (M.SAURIAN_START_F + i * M.SAURIAN_LOOP_F) / 30
  end
  return t
end
M.CAST_DEATH_CHECKS = { eb_saurian_king = { hammer_start = M.saurian_tops() } }
M.MAX_STUN_WATCH = 8   -- copies watched at once; past it a hold runs whole
M._stun_watch = {}     -- client: [copy] = {e, ts, checks, i, untl, deaths}
M._stun_watch_n = 0
-- S558-2 (TASK-558 r2): a copy's stop window. A cast that takes a new hold
-- with no window open opens one of `s` (hammer_start's whole hold) from its
-- start, and every hold in it ends by the window's end; a stun cut ends the
-- window there. A new window opens only `walk` s after the last one ended:
-- the host's next stop starts 5 s after his hammer or stun ends, so 2 s
-- leaves 3 s of arrival jitter, and a forged stream stands at most one
-- window (5.23 s) in one go, then walks 2 s.
-- TASK-574: `next`, the soonest an honest next stop is counted on after a
-- window's end (logged stops start 601+ ticks apart: 4.79 s after it, so
-- 0.29 s of arrival jitter), for swing_after's keep.
-- TASK-574 r3: `swing_walk`, the walk after a swing stand that a swing's keep
-- needs (TASK-574/20261220-024257: two honest swings 1.27 s of walk apart).
-- A forged swing stream then stands at most 1.26 / (1.26 + 0.85) = 0.597.
-- r4: 0.5, and it is also the walk after a window's end (was `walk`):
-- TASK-574/20261220-044459 swung 0.86 s after one. Swing streams: the rate, 0.75.
M.CAST_STOP_WINDOW = {
  eb_saurian_king = { s = M.ENEMY_CAST_ANIMS.eb_saurian_king.hammer_start, walk = 2,
    next = 4.5, swing_walk = 0.5 } }
-- The cast whose play (or replay) makes the hammer's cues on the copy, at
-- most SAURIAN_LOOPS a window (M.hammer_fx_queue).
M.CAST_HIT_FX = { eb_saurian_king = "hammer_loop" }
M.MAX_HAMMER_FX = 8    -- copies with cues due at once; past it a loop makes none
M._hammer_fx = {}      -- client: [copy] = {e, j, hits = {{at, idx, snd}, ...}}
M._hammer_fx_n = 0
-- S558-3 (TASK-569): one king's shake time across all copies. The game
-- overwrites store.world_offset each tick (all/scripts.lua:4384-4403), so
-- shakes never stack but can chain. The times of the last 8 shakes made
-- (one stop's) are kept; a shake comes only when the 8th-last is at least
-- a window and its walk old (7.225 s), else its sounds play and it counts.
-- An honest king's stops start 10 s apart (TASK-558/20261219-234730: 601
-- ticks and more), so each shake is 10 s after the one 8 before it.
M.HAMMER_SHAKE_N = 2 * M.SAURIAN_LOOPS
M.HAMMER_SHAKE_SPAN = M.CAST_STOP_WINDOW.eb_saurian_king.s
  + M.CAST_STOP_WINDOW.eb_saurian_king.walk
M._hammer_shakes, M._hammer_shake_i = {}, 0   -- client: ring of shake times, last slot
M.CAST_MIN_GAP_S = 4        -- per enemy, client clock: half the game's 8 s cooldown
-- Per template, where the game casts again sooner (TASK-118): the boss fires
-- a missile and a bomb back to back (GS:4862-4909), the second starting on
-- the tick the first ends, 96 host ticks on; no two of its shots start closer
-- (cooldowns 11 s and 4 s, GT:7328-7340). A late cast plays on arrival, and
-- batches leave every 2nd or 3rd frame, so an honest pair can play 1-2 ticks
-- (or more with network jitter) under 96 apart. 1 s (60 ticks) leaves 36
-- ticks for that and still drops a repeat of the same shot. A second shot
-- played inside the first's hold just moves the hold's end.
-- The chieftain's 3 loops start 30 ticks apart (TASK-122): 0.25 s (15 ticks)
-- keeps a loop that plays 1-2 ticks early and drops a repeat of the same one.
-- Vez'nan's trap and portal back to back start 88 ticks apart (TASK-129);
-- otherwise his casts are at least 10 s apart (cooldowns 13-18 s and 10-20 s
-- by wave, 10 s in battle: GT:7535-7663, :7667). 1 s leaves 28 ticks for
-- arrival jitter and still drops a repeat of the same cast.
-- J.T.'s freeze and breath start 58 ticks apart (TASK-120) and his freezes at
-- least 10 s + 29 frames apart (GT:7403): 0.5 s leaves 28 ticks of jitter.
-- The Kingpin's second play starts 56 (`heal`) or 94 (`eat`) ticks after
-- his first (TASK-316), his stops at least 10 s apart: 0.5 s leaves 26 ticks.
-- TASK-465: the scourger's 3 loops start 58 ticks apart, so 0.25 s as the
-- chieftain's. The heretic's consumeEnd can start 1-2 ticks after its loop
-- (a target next to it) and a late batch plays all three in one tick, the
-- last one's hold standing; 0 keeps each, and its budget bounds the hold.
-- TASK-532: the spider boss's shots start 58 ticks apart at the closest (a
-- blocker shot on the tick a long-range one ends, :13317-13369): 0.5 s as
-- J.T.'s leaves 28 ticks of jitter.
-- TASK-558: the saurian king's first loop starts 10 ticks after his
-- hammer_start, the next ones 76 apart: 0.1 s (6 ticks) leaves 4 ticks of
-- jitter and drops a same-tick repeat. A replay adds no hold. r3: his swings
-- (cooldown 2 s) and a hammer after a swing's end start 76+ ticks apart.
M.CAST_MIN_GAP_BY = { eb_juggernaut = 1.0, enemy_troll_chieftain = 0.25, eb_veznan = 1.0,
  eb_jt = 0.5, eb_kingpin = 0.5, enemy_twilight_scourger = 0.25, enemy_twilight_heretic = 0,
  eb_spider = 0.5, eb_ulgukhai = 2.5,   -- TASK-533: swings 3 s apart (GT:7967)
  eb_saurian_king = 0.1,
  enemy_swamp_thing = 2.0 }   -- TASK-545: swings 2.5 s apart (GT:6495)
-- TASK-332 r2: where the gap is shorter than the hold, a forged ecast stream
-- could hold the copy for good. Each such copy gets a budget of hold time:
-- `rate` seconds of hold per second of the client's clock, at most `burst`
-- banked (full at first). A cast whose hold doesn't fit is dropped (`share`).
-- A forged stream then holds the copy at most `rate` of the time, which is
-- about what the real boss stands. 75% walking is not possible here without
-- dropping honest casts: the honest share is already above 25% for most of
-- them. Honest timings (kr1/game_templates.lua, the TASK notes above), each
-- with a margin for arrival jitter:
--   chieftain: 3 loops x 0.49 s = 1.48 s per 6 s cooldown (:6123-6126), 25%
--   juggernaut: shot 1.59 s, bomb every 4 s + missile every 11 s
--     (:7332, :7340), at most 54%; a back-to-back pair 3.18 s
--   J.T.: freeze 0.96 s + breath 3.99 s per 10 s + 29 frames (:7403), 45%
--   Vez'nan: a pair 2 x 1.46 s, casts at least 10 s apart, 29%
--   Kingpin: a 5 s stop every 5 + 5 s (:7886-7887), 50%; a replay inside the
--     stand doesn't add hold, so it costs nothing
-- TASK-465 (kr3 game_templates cooldowns, impossible difficulty the shortest):
--   scourger: 3 loops x 0.958 s = 2.88 s, then a cooldown of 5 s at least
--     (:11990-11995), 37%
--   heretic: a consume takes 0.658 + 1.75 + 0.625 = 3.03 s of hold for a
--     stand of 1.3 s or more and a cooldown of 4 s at least (:12404-12409),
--     57%; a servant 0.89 s per 13 s or more (:12423-12428), 7%; one of each
--     can come back to back (3.92 s)
-- TASK-532 (kr3 GT:14123-14140): spider boss blocker shots 0.958 s every
--   0.5 s + 29 frames = 1.467 s (65%), a long-range shot every 6-7 s in
--   between; back to back about 81% for a few seconds
-- S532-1 (TASK-541): eb_spider's burst 2 (was 3): two back-to-back shots
--   (1.92 s) still fit, a forged stream stands at most ~7.7 s in one go
--   (14.5 s before); KRO L15 TASK-532/20261219-121901: share=0 of 80 played
-- TASK-558 (kr2 GT eb_saurian_king): a 5.23 s hammer stop, the next one at
--   least 5 s + 1 tick after it ends (10.25 s apart), 51%; burst 6 holds one
--   stop and leaves 0.78 s, and 0.6 a second makes the next stop's 5.23 s in
--   7.4 s, so a next start up to 2.8 s early (arrival jitter) still fits
--   r3: his swings (1.26 s, 2 s apart) take hold only when the copy stands
--   for one outside its melee loop (swing_after); in it, its own swing
--   stands (blocked here anyway). A swing stand keeps a stop's 5.23 s
--   banked, so burst 6.6 (was 6) fits one swing + one stop; honest swings 2 s
--   apart then refill 1.2 s per 1.26 s stood. Rate unchanged: a forged swing
--   and hammer stream together stands at most 0.6 of the time after the burst.
--   TASK-574 r4 (owner's option 1): rate 0.75 for him only. With blockers
--   dying on him he stands 0.70 of 22 s (TASK-574/20261220-044351: two stops
--   and four swings from 33801 to 35129), over 0.6 once a stop is kept.
M.CAST_HOLD_BUDGET = {
  eb_saurian_king = { rate = 0.75, burst = 6.6 },
  eb_spider = { rate = 0.85, burst = 2.0 },
  enemy_troll_chieftain = { rate = 0.35, burst = 2.0 },
  eb_juggernaut = { rate = 0.65, burst = 4.0 },
  eb_jt = { rate = 0.55, burst = 6.0 },
  eb_veznan = { rate = 0.4, burst = 3.5 },
  eb_kingpin = { rate = 0.6, burst = 6.0 },
  enemy_twilight_scourger = { rate = 0.45, burst = 3.0 },
  enemy_twilight_heretic = { rate = 0.7, burst = 4.0 },
}
-- `keep` (TASK-558 r3, a swing stand): hold that must stay banked after it.
function M.cast_hold_take(e, hold, ts, keep)
  local b = M.CAST_HOLD_BUDGET[e.template_name]
  if not b then return true end
  local have, last = e._mp_hold_budget, e._mp_hold_ts
  if type(have) ~= "number" or type(last) ~= "number" or ts < last then
    have = b.burst
  else
    have = math.min(b.burst, have + (ts - last) * b.rate)
  end
  e._mp_hold_ts = ts
  if have + 1e-9 < hold + (keep or 0) then
    e._mp_hold_budget = have
    return false
  end
  e._mp_hold_budget = have - hold
  return true
end
M.MAX_CASTS_PER_TICK = 16   -- casts played in one client tick
M.MAX_HELD_CASTS = 64       -- held for a later tick; when full, played on arrival
-- Ids up to here are host ids on the client: its own start at CLIENT_ID_OFFSET
-- (host_authority.lua:104). Past it, only a host copy (M.host_copy_at, TASK-490).
M.CAST_MAX_HOST_ID = 99999

local function new_cast_stats()
  return {sent = 0, by = {}, played = 0, on_time = 0, late = 0, early = 0, held_max = 0,
    overflow = 0, gone = 0, rate = 0, tick_cap = 0, unknown = 0, muted = 0, logged = false,
    share = 0, anim_played = 0, anim_gap = 0, anim_dead = 0, anim_logged = false,   -- TASK-332
    stun_cut = 0, stop = 0, shakes = 0}   -- TASK-558
end
M._cast_stats = new_cast_stats()
M._cast_held = {}            -- client: held ecast events, at most MAX_HELD_CASTS
M._cast_tick = nil           -- client tick of the per-tick count
M._cast_tick_n = 0
M._cast_last_tick = nil      -- client tick seen at the last release (restart check)
M._cast_signals = false      -- game-victory / game-defeat registered (once per process)

local function cast_hold_s(template, name)
  local names = M.ENEMY_CAST_ANIMS[template]
  local s = type(names) == "table" and type(name) == "string" and names[name] or nil
  return type(s) == "number" and s or nil
end

-- Host: an allowlisted cast by an enemy running its own script (called from
-- the animation hook below). Any other enemy animation is not sent.
local function capture_enemy_cast(entity, name)
  if not cast_hold_s(entity.template_name, name) then return end
  local store = M._lockstep and M._lockstep.store
  local k = store and store.tick
  if type(entity.id) ~= "number" or type(k) ~= "number" then return end
  push_event({ t = "ecast", eid = entity.id, n = name, k = k })
  local st = M._cast_stats
  st.sent = st.sent + 1
  st.by[entity.template_name] = (st.by[entity.template_name] or 0) + 1
  log.debug("[ENEMY_CAST] sent %s id=%d %s k=%d", name, entity.id,
    tostring(entity.template_name), k)
end

-- Enemies whose timed attacks run on the host only (TASK-118). Their client
-- copy would stand for its own shots on its own timer, on top of the host's
-- (the boss's bomb needs no finder, GS:4895), so its cooldowns are set out
-- of reach: ready_to_shoot (GS:4833-4841) is then never true, the attack
-- loop skips (GS:4863) and the copy only walks and fights blockers. Not
-- math.huge: the game also computes ts - cooldown (SU delay_attack,
-- all/script_utils.lua:301-303).
-- Vez'nan (TASK-129) sets his cooldowns and `disabled` again from his
-- `data` at each wave and at battle (GS:5377-5394, :5422), so his copy's
-- `data` is emptied instead: data[wave] is then nil, `disabled` is true from
-- his first pass in the tower (GS:5380, :5389) and stays true through battle,
-- which never sets it (GS:5418-5440), so ready_to_block and ready_to_portal
-- (GS:5330-5336) are never true. Without it the copy traps random towers of
-- this side (table.filter, GS:5254-5283) and signals its portals.
-- J.T. (TASK-120): his copy's freeze would find no tower here and retry every
-- 0.5 s; switched off, it stands only for the host's freeze.
-- Moloch (TASK-272): his horn, as J.T.'s freeze.
-- KRO's gnoll blighter (TASK-280): its plant block (Plant blocks, below).
-- KRF's Bluegale (TASK-293): its storm needs no finder, so its copy cast
-- its own, on its own timer at its own math.random node; the host's storm
-- comes as a vmr roll (net/visual_mirror.lua).
-- The Kingpin (TASK-316): his stops (and the heal on himself, which needs no
-- finder) come from his stop_cooldown, not a timed attack's; "stop" sets it
-- out of reach, so his copy only walks and stands for the host's stops.
-- The KRO spider boss (TASK-532): a table names the timed entries switched
-- off, here only its long-range shot (list[1]; its tower block, list[2],
-- takes the host's towers, and list[3] goes with the host's jump, TASK-499).
-- `ranged` sets its ranged attacks' chance to 0: its shot at a blocker
-- (y_enemy_range_attacks, all/script_utils.lua:2977-2980) then never plays
-- (ts still set), while the walk's finder (:2772-2781, no chance test)
-- still stands it for the host's rng hold.
-- KRF's saurian king (TASK-558): his hammer (his one timed attack) needs no
-- finder, so his copy hammered on its own clock; "cooldown" mutes it, and
-- ready_to_hammer (kr2 :10453-10455) is never true on the copy, so its walk
-- and melee loop never break for one.
M.HOST_ONLY_TIMED = { eb_juggernaut = "cooldown", eb_veznan = "data", eb_jt = "cooldown",
  eb_moloch = "cooldown", enemy_gnoll_blighter = "cooldown", enemy_bluegale = "cooldown",
  eb_kingpin = "stop", eb_spider = { list = { 1 }, ranged = true },
  eb_saurian_king = "cooldown" }
-- Frontiers bosses whose attacks are in attacks.list (TASK-272): the listed
-- entries' cooldowns, and the per-state tables a script copies into them,
-- are set out of reach on the copy, and with taunt = true its own taunts.
--   eb_leviathan: its tentacles (list[1], GSC:10101-10129) need the fields
--     its level set after create (kr2 level18.lua:765-767); the copy has none,
--     and its script stopped on a nil tentacle_seq at its first attack. Its
--     copy walks, and stands while the host's waits for its tentacles
--     (HOLD_ATTACKS, the `est` hold below).
--   eb_umbra: portals, teleports, its two rays and its taunts (list[1-4],
--     update_cooldowns GSC:8950-8962, taunt :9428-9436) all pick with the
--     copy's own math.random; its copy stays at home in idle instead. The
--     host's teleports start the copy's own (net/boss_mirror.lua, TASK-275).
M.HOST_ONLY_ATTACKS = { eb_leviathan = { list = { 1 } },
  eb_umbra = { list = { 1, 2, 3, 4 }, taunt = true } }
M.MUTED_COOLDOWN = 1e9
M.MUTE_LOG_MAX = 3            -- info lines per level entry, then debug
M._mute_log_n = 0             -- mute lines; M.init and a restart clear it, M.reset not (S118-1)

--- Client, from host_authority as it inserts a host-spawned copy: switch off
--- the copy's own timed attacks if its template is listed. Each entity owns
--- its list (entity_db:create_entity deep-copies the template).
function M.mute_copy_timed_attacks(entity)
  if M._is_host or type(entity) ~= "table" then return false end
  local own = M.HOST_ONLY_ATTACKS[entity.template_name]
  if not own and not M.HOST_ONLY_TIMED[entity.template_name] then return false end
  local ta
  if M.HOST_ONLY_TIMED[entity.template_name] == "stop" then
    if type(entity.stop_cooldown) ~= "number" then return false end
    entity.stop_cooldown = M.MUTED_COOLDOWN   -- ready_to_stop, GS:5872-5874
    ta = {}
  elseif own then
    local list = type(entity.attacks) == "table" and entity.attacks.list or nil
    if type(list) ~= "table" then return false end
    ta = {}
    for _, i in ipairs(own.list) do ta[#ta + 1] = list[i] end
    if own.taunt and type(entity.taunt) == "table" then
      entity.taunt.cooldown = M.MUTED_COOLDOWN
    end
  elseif type(M.HOST_ONLY_TIMED[entity.template_name]) == "table" then   -- TASK-532
    local mode = M.HOST_ONLY_TIMED[entity.template_name]
    local list = type(entity.timed_attacks) == "table" and entity.timed_attacks.list or nil
    if type(list) ~= "table" then return false end
    ta = {}
    for _, i in ipairs(mode.list) do ta[#ta + 1] = list[i] end
    local ra = mode.ranged and type(entity.ranged) == "table" and entity.ranged.attacks
    if type(ra) == "table" then
      for _, a in pairs(ra) do
        if type(a) == "table" then a.chance = 0 end
      end
    end
  else
    ta = type(entity.timed_attacks) == "table" and entity.timed_attacks.list or nil
    if type(ta) ~= "table" then return false end
  end
  local by_data = M.HOST_ONLY_TIMED[entity.template_name] == "data"
  for _, a in pairs(ta) do
    if type(a) == "table" then
      if by_data then a.data = {} else a.cooldown = M.MUTED_COOLDOWN end
      if own and type(a.cooldowns) == "table" then
        for state, t in pairs(a.cooldowns) do
          if type(t) == "table" then
            local muted = {}
            for i in pairs(t) do muted[i] = M.MUTED_COOLDOWN end
            a.cooldowns[state] = muted
          end
        end
      end
    end
  end
  local st = M._cast_stats
  st.muted = st.muted + 1
  M._mute_log_n = M._mute_log_n + 1
  local out = M._mute_log_n <= M.MUTE_LOG_MAX and log.info or log.debug
  out("[ENEMY_CAST] client copy id=%s %s: own timed attacks off, it stands for the host's",
    tostring(entity.id), tostring(entity.template_name))
  return true
end

-- Boss phase signals (TASK-129, "Boss phase signals" below): the bosses
-- whose phases follow the host's, and what each signal waits for.
--   on_phase: host, the phase entered just after the script reads a string
--     signal (GS:5349 welcome, :5418 pre_battle), and that signal.
--   damage: host and client, the phases whose on_damage sets true
--     (GS:5217-5236).
--   waits: client, the phase the copy's script waits in for each string
--     signal ("" = none yet, GS:5342-5347; castle, GS:5376).
--   after_cast: client, the pose the host's script loops once a castle
--     cast ends (GS:5290-5292, :5317-5319), set on the copy when the cast's
--     hold ends (boss_pose_after_cast). Only in phases with the base sprite
--     prefix: eb_veznan_demon has no idleDown (game_animations.lua:3449),
--     and asking for a missing name stops the copy's script.
--   game: the KR_GAME the entry is for (none: KR1's, always on).
--   read: host, each string signal the level writes is sent at the tick
--     the boss's script reads it (TASK-174, boss_read_start): it clears it
--     or changes phase in that main_script pass. For bosses that read some
--     signals with no phase change (eb_drow_queen's summoner and taunt).
--   now: with read, the script polls the signal in every pass and neither
--     clears it nor changes phase when it reads it, so it is sent at the
--     tick the level writes it (TASK-272).
--   on_death: client, a host death that reaches the copy while it still
--     waits for this signal sets it first (TASK-272), so it can die.
--   params: host, the signals whose read also sends the level's
--     phase_params (`p`); the copy's script unpacks them (TASK-275). The
--     client takes these signals only with `p`, and no other with one.
--   shield: host, in this phase the boss's shield hp is sent as signal
--     "shield" with `hp` when damage moved it off its own drain, and when it
--     breaks, tagged `r`, the count of the boss's stints in this phase;
--     client, set on the copy's shield in its own stint r (TASK-275).
--   picks_off: client, the copy's own random tower and power picks are off
--     (M.MUTED_CHANCES, and host_authority drops the modifiers it makes);
--     the host's tower blocks come as host_buff.
M.BOSS_SIGNALS = {
  eb_veznan = {
    on_phase = { welcome = "welcome", pre_battle = "descend" },
    damage = { battle = true, demon = true },
    waits = { welcome = "", descend = "castle" },
    after_cast = { from = "spellDown", to = "idleDown",
      phases = { castle = true, pre_battle = true } },
  },
  -- Origins (2026 kr3/game_scripts.lua): level11.lua:704 welcome, :723
  -- sitting, y_boss_wave summoner, taunt, powers and fight (GSC:12868-
  -- 12904). powers unpacks phase_params (GSC:12890), fight the level's
  -- fight_rounds (a copied field). Each y_power loops until the shield's hp
  -- is gone (GSC:12667, :12699); the client's shield only drains
  -- (GSC:13002-13005), the host's also takes the hits (on_damage,
  -- GSC:12530), so the host sends it (TASK-275). The flights (y_fly
  -- GSC:12602-12647), fights and death scene then run on the copy.
  eb_drow_queen = {
    game = "kr3", read = true, damage = {},
    waits = { welcome = "", sitting = "prebattle", summoner = "sitting", taunt = "sitting",
      powers = "sitting", fight = "sitting" },
    params = { powers = true }, shield = "casting", picks_off = true,
  },
  -- level18.lua:36 welcome, :48 prebattle (GSC:13405-13429).
  eb_bram = {
    game = "kr3", read = true, damage = {},
    waits = { welcome = "", prebattle = "sitting" },
  },
  -- KR1 level 21 (TASK-272): level21.lua:34-38 writes battle once the last
  -- group starts, and the copy's script polls it (GS:6048), so it is sent
  -- at that tick. The copy then stands, clears ignore_damage (GS:6057), and
  -- its own death sets dead and death-complete (GS:6062-6074), which the
  -- level's blocked boss takes (level21.lua:40). A sitting copy ignores
  -- damage, so a host death that comes first would never kill it: it gets
  -- battle then (on_death) and dies once it stands.
  eb_moloch = {
    game = "kr1", read = true, now = true, damage = {}, on_death = "battle",
    waits = { battle = "sitting" },
  },
}
M.MAX_HELD_BOSS_SIGNALS = 16  -- held on the client; 4 a level (welcome, descend, 2 x true)
-- A copy's pow_chances (TASK-275): U.random_table_idx (all/utils.lua:31-44)
-- never takes 1 (rn <= -1), so the copy blocks a random tower, whose
-- modifier host_authority drops, and never emits block-random-power.
M.MUTED_CHANCES = { -1, 2 }
M.SHIELD_SEND_TICKS = 6       -- host: a damaged shield's hp at most once a net tick ...
M.SHIELD_EPS = 0.5            -- ... when it is this far under its own drain; a break at once
M.SHIELD_HP_LIMIT = 1000000   -- client: |hp| and shield_hp above this are bad
M.PARAM_LIMIT = 3600          -- client: cooldowns and durations (s) above this are bad
M.PARAM_MIN = 1               -- client: a shield hp or duration (s) under this is bad (S275-2)
M.MAX_SHIELD_ROUNDS = 1000    -- client: a shield's round tag `r` above this is bad
M.BOSS_WAIT_MAX_TICKS = 1800  -- a due signal no copy waits for is dropped after 60 s
M.BOSS_LOG_MAX = 24           -- [BOSS_SIGNAL] info lines per level entry, then debug

-- The BOSS_SIGNALS entry for template tn in this game, or nil.
local function boss_spec(tn)
  local spec = type(tn) == "string" and M.BOSS_SIGNALS[tn] or nil
  if spec and (spec.game == nil or spec.game == rawget(_G, "KR_GAME")) then return spec end
  return nil
end
local boss_read_start   -- host, at each main_script start (set in "Boss phase signals")

local function new_boss_stats()
  return {sent = 0, set = 0, on_time = 0, late = 0, untimed = 0, held_max = 0, gone = 0,
    stale = 0, overflow = 0, unknown = 0, follows = 0, poses = 0, logged = false,
    death_set = 0, est_sent = 0, est_set = 0, est_on_time = 0, est_late = 0,
    est_untimed = 0, est_dropped = 0, est_expired = 0, sh_sent = 0, sh_set = 0,
    sh_replaced = 0, sh_late = 0}
end
M._boss_stats = new_boss_stats()
M._boss_held = {}             -- client: bsig events in host order, at most MAX_HELD_BOSS_SIGNALS
M._boss_last_tick = nil       -- client tick at the last release (restart check)
M._boss_copy = nil            -- client: the host's copy of the level's boss
M._boss_log_n = 0             -- info lines; M.init and a restart clear it, M.reset not (S118-1)

-- J.T.'s dying (TASK-120, "J.T.'s dying" below): level 9 campaign only.
M.JT_TEMPLATE = "eb_jt"
M.JT_LEVEL_IDX = 9
M.JT_LEVEL_MODE = 1           -- GAME_MODE_CAMPAIGN (all/constants.lua:344)
M.MAX_HELD_JT_DYING = 4       -- held on the client; 1 a level. When full: applied now.

local function new_jt_stats()
  return {sent = 0, set = 0, on_time = 0, late = 0, untimed = 0, overflow = 0, gone = 0,
    unknown = 0, dup = 0, fallback = 0, ended = 0, logged = false}
end
M._jt_stats = new_jt_stats()
M._jt_held = {}               -- client: jdy events, at most MAX_HELD_JT_DYING
M._jt_store = nil             -- client: the store the held events belong to
M._jt_last_tick = nil         -- client tick at the last release (restart check)
M._jt_copy = nil              -- client: the host's J.T. copy (note_boss_copy)

-- Level phase waits (TASK-172 Frontiers, TASK-174 Origins; "Level phase
-- waits" below), per KR_GAME: the enemies a level script waits on, each with
-- every phase its own script sets (2026 kr2/kr3 game_scripts.lua, "GSC").
M.LEVEL_PHASE_WAITS = {
  kr2 = {
    eb_efreeti = {spawn = true, loop = true, dead = true},               -- GSC:8470-8495
    enemy_cannibal_volcano = {princess_saved = true, princess_thrown = true}, -- GSC:888, :946
    eb_umbra = {intro = true, loop = true, ["death-animation"] = true,   -- GSC:9038-9360
      dead = true},
    eb_leviathan = {spawn = true, loop = true, dead = true},             -- GSC:10052-10087
    eb_dracula = {intro = true, fight = true, angry = true, dead = true}, -- GSC:10244-10294
  },
  kr3 = {
    eb_gnoll = {intro = true, loop = true, dead = true,                  -- GSC:12390-12412
      ["death-complete"] = true},
    eb_drow_queen = {welcome = true, prebattle = true, sitting = true,   -- GSC:12844-12978
      flying = true, casting = true, fighting = true, mactans = true, dead = true},
    eb_spider = {fight = true, ["death-animation"] = true, dead = true}, -- GSC:13265-13281
    eb_bram = {welcome = true, sitting = true, prebattle = true,         -- GSC:13411-13456
      battle = true, dead = true, ["death-complete"] = true},
    eb_bajnimen = {dead = true, ["death-complete"] = true},              -- GSC:13659-13668
    eb_balrog = {dead = true, ["death-complete"] = true},                -- GSC:13833-13842
  },
}
-- The listed enemies whose health.dead a level script also waits on
-- (level20.lua:47, level22.lua:51; L11's y_boss_wave, level11.lua:768,
-- :816, :821, TASK-273); lph carries it as hd.
M.LEVEL_DEAD_WAITS = {kr3 = {eb_bajnimen = true, eb_balrog = true, eb_drow_queen = true}}
-- Fields a level script sets after create that the boss's own script
-- reads (level06.lua:149, level11.lua:680-687). The client's copy takes
-- them from this side's own blocked boss at insert (note_phase_copy): the
-- client's own spawner and portals. eb_spider's megaspawner (level15.lua:311)
-- too (TASK-347): without it the copy's script threw at its first jump in
-- (GSC:13083, this.megaspawner.manual_wave) and its boss stayed off screen
-- for the whole fight. Its tower picks after that are the host's (tpk,
-- TOWER_PICKERS, TASK-251), as the queen's are.
M.LEVEL_COPY_FIELDS = {kr2 = {
  -- kr2 level15.lua:364; its script sets nav_path and pos from it in its
  -- first pass (GSC:9036-9037) and stopped there without it (TASK-272).
  eb_umbra = {"home_node"},
}, kr3 = {
  eb_gnoll = {"mega_spawner"},
  eb_drow_queen = {"path_id_throne", "portals", "portal_packs", "megaspawner", "fight_rounds",
    "cast_pi"},
  eb_spider = {"megaspawner"},
}}
-- Level enemies, not bosses, whose script reads fields their level set after
-- create (TASK-219): L11's zealot gets its portal, pack and rune
-- (level11.lua:798-810) and reads this.rune.pos in its first tick
-- (kr3 enemy_zealot.update). Its copy takes them from this side's own
-- blocked one with the same nav_path.pi (the level's summoner_pi), which
-- the client's level script queues in the same tick, before the copy's
-- release. Each source is used once and never re-id'd.
-- KRO L05's catapult gets stop_ni and duration (level05.lua:149-156); its
-- copy threw at the phase 2 compare (kr3 game_scripts.lua:9043) and stood
-- at its path end to level end (TASK-447). KRF L16's gunboat gets its
-- wave's stops and shots in attacks.list[1] (level16.lua:435-446), so its
-- copy takes the whole attacks table, which the level makes right then
-- from the template and nothing else writes before the queue.
M.LEVEL_COPY_ENEMIES = {
  kr2 = {enemy_gunboat = {"attacks"}},
  kr3 = {enemy_zealot = {"rune", "portal", "portal_pack"},
    enemy_catapult = {"stop_ni", "duration"}},
}
M.MAX_COPY_SOURCES = 8          -- client: own blocked ones kept; the oldest goes
M.COPY_SOURCE_MAX_TICKS = 300   -- an own one older than 5 s (60 ticks/s) is no source
M._copy_sources = {}            -- client: {e, tn, pi, tick} per own blocked one, insert order

-- This game's entry of a per-game table, or nil (KR1: none).
local function per_game(t)
  local g = rawget(_G, "KR_GAME")
  return type(g) == "string" and t[g] or nil
end
-- The phases of a listed enemy in this game, or nil.
local function phase_list(tn)
  local w = per_game(M.LEVEL_PHASE_WAITS)
  return w and type(tn) == "string" and w[tn] or nil
end
local function dead_listed(tn)
  local d = per_game(M.LEVEL_DEAD_WAITS)
  return d ~= nil and type(tn) == "string" and d[tn] == true
end
M.MAX_PHASE_TRACKED = 8        -- host: listed enemies followed at once; the oldest goes
M.MAX_PHASE_WAITERS = 8        -- client: its own blocked listed enemies; the oldest goes
M.MAX_HELD_PHASES = 16         -- client: held lph events; when full, applied now
-- A due phase with no waiter is dropped after this many ticks (10 min at 60
-- ticks/s). W20-03 (TASK-720 SHOP-3, KRF L06): the client's level script
-- made its own blocked eb_efreeti 2777 ticks after the host's, since the
-- host's copy, alive in its store, held its has_alive_enemies wait until
-- the copy died. At 1800 the held spawn and loop were gone by then, the
-- script waited on "loop" for good and the client never won. A waiter can
-- come a whole boss fight late, so the bound is the level, not the fight;
-- the hold stays capped at MAX_HELD_PHASES and is cleared per level.
M.PHASE_WAIT_MAX_TICKS = 36000

local function new_phase_stats()
  return {sent = 0, tracked = 0, waiters = 0, evicted = 0, set = 0, on_time = 0, late = 0,
    untimed = 0, overflow = 0, no_waiter = 0, taken = 0, gone = 0, off = 0, logged = false}
end
M._phase_stats = new_phase_stats()
M._phase_tracked = {}          -- host: {e, ph, seen} per listed enemy, insert order
M._phase_waiters = {}          -- client: {e, tn, tick, eid} per own blocked one, insert order
M._phase_held = {}             -- client: lph events in host order, at most MAX_HELD_PHASES
M._phase_last_tick = nil       -- client tick at the last release (restart check)

local function log_phase_total(reason)
  local st = M._phase_stats
  if st.logged then return end
  if M._is_host then
    if st.tracked == 0 then return end
    st.logged = true
    log.info("[LEVEL_PHASE] host level end (%s): tracked=%d sent=%d evicted=%d",
      tostring(reason), st.tracked, st.sent, st.evicted)
  else
    if st.waiters + st.set + st.no_waiter + st.taken + st.gone + st.off + st.overflow == 0 then
      return
    end
    st.logged = true
    log.info("[LEVEL_PHASE] client level end (%s): waiters=%d set=%d on_time=%d late=%d "
      .. "untimed=%d overflow=%d dropped (no_waiter=%d taken=%d gone=%d off=%d) evicted=%d",
      tostring(reason), st.waiters, st.set, st.on_time, st.late, st.untimed, st.overflow,
      st.no_waiter, st.taken, st.gone, st.off, st.evicted)
  end
end

local function boss_log(fmt, ...)
  M._boss_log_n = M._boss_log_n + 1
  local out = M._boss_log_n <= M.BOSS_LOG_MAX and log.info or log.debug
  out(fmt, ...)
end

-- One count line per side and level, at victory, defeat or reset.
local function log_jt_total(reason)
  local st = M._jt_stats
  if st.logged then return end
  if M._is_host then
    if st.sent == 0 then return end
    st.logged = true
    log.info("[JT_DYING] host level end (%s): sent=%d", tostring(reason), st.sent)
  else
    if st.set + st.gone + st.unknown + st.dup + st.fallback + st.ended == 0 then return end
    st.logged = true
    log.info("[JT_DYING] client level end (%s): set=%d on_time=%d late=%d untimed=%d "
      .. "overflow=%d dropped (gone=%d unknown=%d dup=%d) fallback=%d ended=%d",
      tostring(reason), st.set, st.on_time, st.late, st.untimed, st.overflow, st.gone,
      st.unknown, st.dup, st.fallback, st.ended)
  end
end

local function log_boss_total(reason)
  pcall(log_jt_total, reason)
  pcall(log_phase_total, reason)   -- Frontiers level phases (TASK-172)
  pcall(M.plant_block_total, reason)   -- KRO plant blocks (TASK-280)
  pcall(function()   -- Frontiers bosses (TASK-275); HR comes later in the file
    local bm = package.loaded["mod.net.boss_mirror"]
    if bm then bm.log_total(M, reason) end
  end)
  pcall(function()   -- host modifiers and hero visuals (TASK-275)
    local vm = package.loaded["mod.net.visual_mirror"]
    if vm then vm.log_total(M, reason) end
  end)
  local st = M._boss_stats
  if st.logged then return end
  if M._is_host then
    if st.sent + st.est_sent == 0 then return end
    st.logged = true
    log.info("[BOSS_SIGNAL] host level end (%s): sent=%d%s", tostring(reason), st.sent,
      st.sh_sent > 0 and string.format(" (shield hp %d)", st.sh_sent) or "")
    if st.est_sent > 0 then   -- sleeps and holds (TASK-272)
      log.info("[LEVEL_SLEEP] host level end (%s): sent=%d", tostring(reason), st.est_sent)
    end
  else
    local dropped = st.gone + st.stale + st.overflow + st.unknown
    local est = st.est_set + st.est_dropped + st.est_expired
    if st.set + dropped + st.follows + st.death_set + est == 0 then return end
    st.logged = true
    log.info("[BOSS_SIGNAL] client level end (%s): set=%d on_time=%d late=%d untimed=%d "
      .. "held_max=%d dropped=%d (gone=%d stale=%d overflow=%d unknown=%d) follows=%d "
      .. "poses=%d death_set=%d%s", tostring(reason), st.set, st.on_time, st.late,
      st.untimed, st.held_max, dropped, st.gone, st.stale, st.overflow, st.unknown, st.follows,
      st.poses, st.death_set, st.sh_set + st.sh_replaced + st.sh_late > 0
        and string.format(" (shield hp %d, %d replaced, %d late)", st.sh_set, st.sh_replaced,
          st.sh_late) or "")
    if est > 0 then   -- sleeps and holds (TASK-272)
      log.info("[LEVEL_SLEEP] client level end (%s): set=%d on_time=%d late=%d untimed=%d "
        .. "dropped=%d expired=%d", tostring(reason), st.est_set, st.est_on_time, st.est_late,
        st.est_untimed, st.est_dropped, st.est_expired)
    end
  end
end

-- The level's one count line per side, at its own victory or defeat (each
-- side's game emits them, all/systems.lua:202 and :240), or at reset when
-- neither came. Host: sent; client: played and what was not.
local function log_cast_total(reason)
  local st = M._cast_stats
  if st.logged then return end
  if M._is_host then
    if st.sent == 0 then return end
    st.logged = true
    local parts = {}
    for tmpl in pairs(M.ENEMY_CAST_ANIMS) do
      parts[#parts + 1] = tmpl .. "=" .. tostring(st.by[tmpl] or 0)
    end
    table.sort(parts)
    log.info("[ENEMY_CAST] host level end (%s): sent=%d %s", tostring(reason), st.sent,
      table.concat(parts, " "))
  else
    local dropped = st.gone + st.rate + st.tick_cap + st.unknown + st.share
    local an = st.anim_played + st.anim_gap + st.anim_dead
    if st.played + dropped + an == 0 then return end
    st.logged = true
    if st.played + dropped > 0 then
      log.info("[ENEMY_CAST] client level end (%s): played=%d on_time=%d late=%d early=%d "
        .. "held_max=%d overflow=%d dropped=%d (gone=%d rate=%d tick_cap=%d unknown=%d "
        .. "share=%d) muted=%d", tostring(reason), st.played, st.on_time, st.late, st.early,
        st.held_max, st.overflow, dropped, st.gone, st.rate, st.tick_cap, st.unknown,
        st.share, st.muted)
    end
    if st.stun_cut > 0 then   -- TASK-558
      log.info("[ENEMY_CAST] client stun cuts (%s): %d", tostring(reason), st.stun_cut)
    end
    if st.shakes + st.stop > 0 then   -- TASK-558 r2: 8 shakes an honest stop, 0 drops
      log.info("[ENEMY_CAST] client hammer (%s): shakes=%d stop_drops=%d", tostring(reason),
        st.shakes, st.stop)
    end
    if an > 0 then   -- TASK-332: an honest host sends no anim at an enemy
      log.info("[ENEMY_ANIM] client level end (%s): played=%d dropped=%d (gap=%d dead=%d)",
        tostring(reason), st.anim_played, st.anim_gap + st.anim_dead, st.anim_gap,
        st.anim_dead)
    end
  end
end

-- Level-end counts (TASK-114): spider eggs mirrored from the host, and
-- barrack soldier deaths by template (the per-death lines stop at
-- SOLDIER_LOG_MAX). Cleared at level entry only (M.init), not in reset(),
-- which a host start_battle triggers mid-level (security S64-2).
-- Host: eggs sent, slot-keyed soldier deaths sent. Client: eggs shown, not
-- placed by reason (fx_drop's why, or "error"), soldier deaths applied. A
-- death the client could not apply shows as sent minus applied.
-- Lives (TASK-115). Host: lives changes sent as stamped corrections. Client:
-- lives its own goal_line took and were put back, in how many leaks, and host
-- lives corrections applied. lives_last: the newest lives value seen.
-- Ranged holds and bullets at barrack soldiers (TASK-116 step 2), see
-- "Ranged holds" below. Host: holds and clears sent, holds whose target
-- had no cross-machine name (sent as a clear), by template. Client: what
-- was applied, how it was timed, and holds whose target was not found here.
-- proj_*: bullets aimed at a barrack soldier, host sent, client placed or
-- dropped (no live soldier in that slot here).
local function new_level_tally()
  return {eggs_sent = 0, eggs_shown = 0, eggs_not_placed = 0, egg_why = {},
    deaths = 0, death_by = {}, lives_sent = 0, lives_put_back = 0, lives_leaks = 0,
    lives_applied = 0, lives_last = nil, logged = false,
    rng_sent = 0, rng_clears = 0, rng_unmapped = 0, rng_by = {}, rng_left_clears = 0,
    rng_applied = 0, rng_cleared = 0, rng_unresolved = 0, rng_found_later = 0,
    rng_out_of_range = 0, rng_stands = 0, rng_stand_timeouts = 0, rng_shots = 0,
    rng_unseen_cd = 0, rng_se_sent = 0, rng_spot_stands = 0, rng_ahead_stands = 0,
    rng_loop_ends = 0, rng_walk_miss = 0, rng_walk_other = 0,   -- TASK-655
    rng_on_time = 0, rng_late = 0, rng_early = 0, rng_gone = 0, rng_held_max = 0,
    rng_overflow = 0, proj_slot_sent = 0, proj_slot_placed = 0, proj_slot_missing = 0,
    hold_sorcerer = 0, hold_ranger = 0, hold_resumes = 0,
    rev_sent_yes = 0, rev_sent_no = 0, rev_yes = 0, rev_died = 0, rev_no_verdict = 0,
    rev_refused = 0, rev_wait_max = 0, rev_verdicts = 0, rev_rejected = 0, rev_overflow = 0,
    tpm_sent = 0, tpm_applied = 0, tpm_on_time = 0, tpm_late = 0, tpm_early = 0,
    tpm_gone = 0, tpm_refused = 0, tpm_own_refused = 0}
end
M._tally = new_level_tally()

-- Client (TASK-541): a host event past a limit the honest game never
-- reaches, counted for the [HOST_LIMIT] level-end line; debug only.
M.LIMIT_KEYS = {"lim_rng_renew", "lim_fx_floor", "lim_lunge_tick", "lim_jump_rounds",
  "lim_spot_far", "lim_hammer_shake"}
function M.limit_count(key, e, store)
  local t = M._tally
  t[key] = (t[key] or 0) + 1
  log.debug("[HOST_LIMIT] %s: id=%s %s tick=%s", key, tostring(type(e) == "table" and e.id),
    tostring(type(e) == "table" and e.template_name),
    tostring(type(store) == "table" and store.tick))
end

local function count_parts(by)
  local parts = {}
  for k, n in pairs(by) do parts[#parts + 1] = tostring(k) .. "=" .. tostring(n) end
  table.sort(parts)
  return #parts > 0 and table.concat(parts, " ") or "none"
end

-- The lives line (TASK-115): written whenever lives were seen this level.
-- `lives` is the store's at victory or defeat (the signal's store), else the
-- newest value seen (a restart has already reset the store's).
local function log_lives_tally(t, reason, lives)
  if type(lives) ~= "number" then lives = t.lives_last end
  if lives == nil and t.lives_sent + t.lives_applied + t.lives_leaks == 0 then return end
  if M._is_host then
    log.info("[LIVES_GUARD] host level end (%s): lives changes sent=%d, final lives=%s",
      tostring(reason), t.lives_sent, tostring(lives))
  else
    log.info("[LIVES_GUARD] client level end (%s): put back %d lives taken by %d local "
      .. "leaks, host lives applied=%d, final lives=%s", tostring(reason), t.lives_put_back,
      t.lives_leaks, t.lives_applied, tostring(lives))
  end
end

-- One egg line, one soldier line and one lives line per side and level, at
-- its own victory or defeat, or at the next level entry when neither came.
-- Nothing counted: no line (a level without big spiders or barracks).
local function log_level_tally(reason, store)
  local t = M._tally
  if t.logged then return end
  t.logged = true
  pcall(M.swing_lag_log, t, reason)   -- TASK-656
  log_lives_tally(t, reason, type(store) == "table" and store.lives or nil)
  local role = M._is_host and "host" or "client"
  if M._is_host and t.eggs_sent > 0 then
    log.info("[SPIDER_EGG] host level end (%s): sent=%d", tostring(reason), t.eggs_sent)
  elseif not M._is_host and t.eggs_shown + t.eggs_not_placed > 0 then
    log.info("[SPIDER_EGG] client level end (%s): shown=%d not_placed=%d (%s)",
      tostring(reason), t.eggs_shown, t.eggs_not_placed, count_parts(t.egg_why))
  end
  if t.deaths > 0 then
    log.info("[SOLDIER_SYNC] %s level end (%s): %s=%d %s", role, tostring(reason),
      M._is_host and "sent" or "applied", t.deaths, count_parts(t.death_by))
  end
  if M._is_host and t.rng_sent + t.rng_clears + t.rng_unmapped > 0 then
    log.info("[RANGED_HOLD] host level end (%s): holds sent=%d clears=%d (left alive %d) "
      .. "unmapped=%d (%s), shots named=%d", tostring(reason), t.rng_sent, t.rng_clears,
      t.rng_left_clears, t.rng_unmapped, count_parts(t.rng_by), t.rng_se_sent)
  elseif not M._is_host and t.rng_applied + t.rng_cleared + t.rng_gone + t.rng_overflow > 0 then
    log.info("[RANGED_HOLD] client level end (%s): holds applied=%d unresolved=%d "
      .. "(found later %d) clears=%d on_time=%d late=%d early=%d gone=%d held_max=%d "
      .. "overflow=%d, out of range here=%d, stood for the host's word=%d (timed out %d), "
      .. "cooldowns from the host's shots=%d, from unseen holds=%d, "
      .. "stood on the host's spot=%d (stood ahead of the spot=%d), "
      .. "shooting ended by the host's word=%d, walk_miss=%d walk_other=%d",
      tostring(reason), t.rng_applied,
      t.rng_unresolved, t.rng_found_later, t.rng_cleared, t.rng_on_time, t.rng_late,
      t.rng_early, t.rng_gone, t.rng_held_max, t.rng_overflow, t.rng_out_of_range,
      t.rng_stands, t.rng_stand_timeouts, t.rng_shots, t.rng_unseen_cd, t.rng_spot_stands,
      t.rng_ahead_stands, t.rng_loop_ends, t.rng_walk_miss, t.rng_walk_other)
  end
  if M._is_host and t.proj_slot_sent > 0 then
    log.info("[PROJ_SLOT] host level end (%s): bullets at barrack soldiers sent=%d",
      tostring(reason), t.proj_slot_sent)
  elseif not M._is_host and t.proj_slot_placed + t.proj_slot_missing > 0 then
    log.info("[PROJ_SLOT] client level end (%s): bullets at barrack soldiers placed=%d "
      .. "no_soldier=%d", tostring(reason), t.proj_slot_placed, t.proj_slot_missing)
  end
  if M._is_host and t.rev_sent_yes + t.rev_sent_no > 0 then
    log.info("[REVIVE] host level end (%s): barrack soldier verdicts revived=%d died=%d",
      tostring(reason), t.rev_sent_yes, t.rev_sent_no)
  elseif not M._is_host and t.rev_verdicts + t.rev_no_verdict + t.rev_rejected
      + t.rev_overflow > 0 then
    log.info("[REVIVE] client level end (%s): revived=%d died=%d no_verdict=%d "
      .. "refused=%d wait_max=%d verdicts=%d rejected=%d overflow=%d", tostring(reason),
      t.rev_yes, t.rev_died, t.rev_no_verdict, t.rev_refused, t.rev_wait_max,
      t.rev_verdicts, t.rev_rejected, t.rev_overflow)
  end
  local function n(f) return t[f] or 0 end
  if M._is_host and n("proj_src_sent") > 0 then   -- TASK-494
    log.info("[PROJ_SRC] host level end (%s): bullets from barrack soldiers sent=%d",
      tostring(reason), n("proj_src_sent"))
  elseif not M._is_host and n("proj_src_placed") + n("proj_src_missing") > 0 then
    log.info("[PROJ_SRC] client level end (%s): bullets from barrack soldiers placed=%d "
      .. "no_soldier=%d", tostring(reason), n("proj_src_placed"), n("proj_src_missing"))
  end
  if M._is_host and n("hrv_sent_yes") + n("hrv_sent_no") + n("srv_sent")
      + n("srv_unslotted") > 0 then
    log.info("[HERO_REVIVE] host level end (%s): hero verdicts revived=%d died=%d, "
      .. "soldiers revived by other scripts sent=%d unslotted=%d", tostring(reason),
      n("hrv_sent_yes"), n("hrv_sent_no"), n("srv_sent"), n("srv_unslotted"))
  elseif not M._is_host and n("hrv_yes") + n("hrv_no") + n("hrv_no_verdict")
      + n("srv_applied") + n("srv_no_soldier") > 0 then
    log.info("[HERO_REVIVE] client level end (%s): hero revived=%d died=%d no_verdict=%d "
      .. "wait_max=%d, soldiers revived by host applied=%d no_soldier=%d on_time=%d late=%d "
      .. "early=%d", tostring(reason), n("hrv_yes"), n("hrv_no"), n("hrv_no_verdict"),
      n("hrv_wait_max"), n("srv_applied"), n("srv_no_soldier"), n("srv_on_time"),
      n("srv_late"), n("srv_early"))
  end
  if M._is_host and n("tpk_sent") > 0 then
    log.info("[TOWER_PICK] host level end (%s): enemy tower picks sent=%d (towers=%d)",
      tostring(reason), n("tpk_sent"), n("tpk_sent_towers"))
  elseif not M._is_host and n("tpk_kept") + n("tpk_own") + n("tpk_none") + n("tpk_rejected")
      + n("tpk_unknown") > 0 then
    -- W22B-02 (TASK-262 run 20261223-175041: applied=38 fallback=23 of 64):
    -- applied counts every host tower used, fallback (a holder this side's
    -- filter left out) included; towers = applied + missing + dropped + left
    -- (dropped: stale, replaced or part-used picks; left: still kept now).
    -- W25A-04: host_blocked (in applied): picks this side's filter left out
    -- because the host's block of that pick landed first; left_gone (in
    -- left): kept towers whose picker is dead or gone here.
    local left, gone = M.tpk_count_left(store)
    log.info("[TOWER_PICK] client level end (%s): host picks kept=%d (towers=%d) applied=%d "
      .. "missing=%d stale=%d unused=%d, towers dropped=%d left=%d, own=%d none=%d waited=%d "
      .. "(ticks=%d), host_blocked=%d left_gone=%d, replaced=%d rejected=%d unknown=%d "
      .. "overflow=%d fallback=%d",
      tostring(reason), n("tpk_kept"), n("tpk_kept_towers"),
      n("tpk_applied") + n("tpk_fallback"), n("tpk_missing"), n("tpk_stale"),
      n("tpk_unused"), n("tpk_dropped_towers"), left, n("tpk_own"), n("tpk_none"),
      n("tpk_waited"), n("tpk_wait_ticks"), n("tpk_host_blocked"), gone, n("tpk_replaced"),
      n("tpk_rejected"), n("tpk_unknown"), n("tpk_overflow"), n("tpk_fallback"))
  end
  if M._is_host and n("pxp_sent") > 0 then
    log.info("[PIXIE] host level end (%s): pixie picks sent=%d", tostring(reason), n("pxp_sent"))
  elseif not M._is_host and n("pxp_kept") + n("pxp_rejected") + n("pxp_unknown")
      + n("pxp_overflow") > 0 then
    log.info("[PIXIE] client level end (%s): host picks applied=%d (on_time=%d late=%d) "
      .. "gone=%d busy=%d no_pixie=%d, drifted copy far=%d vis=%d, kept=%d rejected=%d "
      .. "(chance=%d range=%d excluded=%d gold=%d cooldown=%d) unknown=%d replaced=%d "
      .. "overflow=%d, own pickpocket gold dropped=%d (%+d)",
      tostring(reason), n("pxp_applied"), n("pxp_on_time"), n("pxp_late"), n("pxp_gone"),
      n("pxp_busy"), n("pxp_no_pixie"), n("pxp_far"), n("pxp_vis_drift"), n("pxp_kept"),
      n("pxp_rejected"), n("pxp_rej_chance"), n("pxp_rej_range"), n("pxp_rej_excluded"),
      n("pxp_rej_gold"), n("pxp_rej_cooldown"), n("pxp_unknown"), n("pxp_replaced"),
      n("pxp_overflow"), n("pp_gold_dropped"), n("pp_gold_sum"))
  end
  if M._is_host and n("blk_sent") > 0 then
    log.info("[BLINK] host level end (%s): enemy blinks sent=%d", tostring(reason),
      n("blk_sent"))
  elseif not M._is_host and n("blk_kept") + n("blk_unpinned") + n("blk_rejected")
      + n("blk_unknown") > 0 then
    log.info("[BLINK] client level end (%s): host blinks applied=%d missed=%d left=%d "
      .. "(unblocked=%d), own unpinned=%d late=%d, kept=%d (early=%d) replaced=%d rejected=%d "
      .. "unknown=%d overflow=%d", tostring(reason), n("blk_applied"), n("blk_missed"),
      M._blink_pending_n or 0, n("blk_unblocked"),
      n("blk_unpinned"), n("blk_late"), n("blk_kept"), n("blk_early"), n("blk_replaced"),
      n("blk_rejected"),
      n("blk_unknown"), n("blk_overflow"))
  end
  if M._is_host and n("chg_sent") > 0 then   -- TASK-549
    log.info("[CHARGE] host level end (%s): charge sent=%d", tostring(reason), n("chg_sent"))
  elseif not M._is_host and n("chg_kept") + n("chg_rejected") + n("chg_unknown")
      + n("chg_overflow") > 0 then
    log.info("[CHARGE] client level end (%s): charge applied=%d timed_out=%d left=%d "
      .. "kept=%d rejected=%d unknown=%d overflow=%d rearm refused=%d", tostring(reason),
      n("chg_applied"), n("chg_timed_out"), M._charge_pending_n or 0, n("chg_kept"),
      n("chg_rejected"), n("chg_unknown"), n("chg_overflow"), n("chg_rearm_refused"))
    if n("chg_brd_kept") > 0 then   -- TASK-559
      log.info("[CHARGE] client level end (%s): shroom_breeder stands applied=%d of kept=%d",
        tostring(reason), n("chg_brd_applied"), n("chg_brd_kept"))
    end
  end
  if M._is_host and t.tpm_sent > 0 then
    log.info("[ALTER_REALITY] host level end (%s): teleports sent=%d", tostring(reason),
      t.tpm_sent)
  elseif not M._is_host and t.tpm_applied + t.tpm_gone + t.tpm_own_refused
      + n("tpm_store_gap") + n("tpm_busy") > 0 then
    log.info("[ALTER_REALITY] client level end (%s): host teleports applied=%d refused=%d "
      .. "gone=%d on_time=%d late=%d early=%d, own rolls refused=%d, budget=%d bad_no=%d "
      .. "store_gap=%d busy=%d",
      tostring(reason), t.tpm_applied, t.tpm_refused, t.tpm_gone, t.tpm_on_time, t.tpm_late,
      t.tpm_early, t.tpm_own_refused, n("tpm_budget"), n("tpm_bad_no"), n("tpm_store_gap"),
      n("tpm_busy"))
  end
  local saa = "mod_shock_and_awe"
  if M._is_host and n("tpm_sent:" .. saa) > 0 then
    log.info("[SHOCK_AND_AWE] host level end (%s): stuns sent=%d", tostring(reason),
      n("tpm_sent:" .. saa))
  elseif not M._is_host and n("tpm_applied:" .. saa) + n("tpm_own_refused:" .. saa) > 0 then
    log.info("[SHOCK_AND_AWE] client level end (%s): host stuns applied=%d, own rolls refused=%d",
      tostring(reason), n("tpm_applied:" .. saa), n("tpm_own_refused:" .. saa))
  end
  -- TASK-483: per template, so each route has its own count (host sent;
  -- client applied/own refused). Only templates seen this level.
  local per = {}
  for name in pairs(M.TPM_TEMPLATES) do
    if M._is_host and n("tpm_sent:" .. name) > 0 then
      per[name] = n("tpm_sent:" .. name)
    elseif not M._is_host and n("tpm_applied:" .. name) + n("tpm_own_refused:" .. name) > 0 then
      per[name] = n("tpm_applied:" .. name) .. "/" .. n("tpm_own_refused:" .. name)
    end
  end
  if next(per) ~= nil then
    log.info("[TPM] %s level end (%s): %s %s", role, tostring(reason),
      M._is_host and "sent" or "applied/own_refused", count_parts(per))
  end
  if M._is_host and n("tpm_renewed") > 0 then   -- TASK-523: of those sent, timer restarts
    log.info("[TPM] host level end (%s): renewals sent=%d", tostring(reason), n("tpm_renewed"))
  end
  if not M._is_host and n("tko_pinned") + n("tko") + n("tko_air") > 0 then   -- TASK-521
    log.info("[TAKEOFF] client level end (%s): copies with own take-off off=%d, host "
      .. "take-offs=%d (refused in the air %d)", tostring(reason), n("tko_pinned"), n("tko"),
      n("tko_air"))
  end
  if M._is_host and n("jmp_sent") > 0 then   -- TASK-499
    log.info("[JUMP] host level end (%s): boss jumps sent=%d (with tower shot %d)",
      tostring(reason), n("jmp_sent"), n("jmp_sent_ds"))
  elseif not M._is_host and n("jmp_pinned") + n("jmp_kept") > 0 then
    log.info("[JUMP] client level end (%s): copies with own jump off=%d, host jumps kept=%d "
      .. "on=%d (with tower shot %d) full=%d", tostring(reason), n("jmp_pinned"),
      n("jmp_kept"), n("jmp_armed"), n("jmp_armed_ds"), n("jmp_full"))
  end
  if M._is_host and n("pmod_sent") > 0 then
    log.info("[PROJ_MOD] host level end (%s): bullet mods sent=%d (with duration %d)",
      tostring(reason), n("pmod_sent"), n("pmod_sent_du"))
  elseif not M._is_host and n("pmod_applied") + n("pmod_skipped") > 0 then
    log.info("[PROJ_MOD] client level end (%s): bullet mods applied=%d renamed=%d "
      .. "durations set=%d skipped=%d", tostring(reason), n("pmod_applied"),
      n("pmod_renamed"), n("pmod_du_set"), n("pmod_skipped"))
  end
  if M._is_host and n("pcopy_sent") > 0 then
    log.info("[PROJ_COPY] host level end (%s): bullet counts sent=%d", tostring(reason),
      n("pcopy_sent"))
  elseif not M._is_host and n("pcopy_set") + n("pcopy_no_cn") > 0 then
    log.info("[PROJ_COPY] client level end (%s): bullet copy fields set=%d, no host count=%d",
      tostring(reason), n("pcopy_set"), n("pcopy_no_cn"))
  end
  if M._is_host and n("slot_load_sent") + n("slot_unsent") > 0 then
    log.info("[PROJ_LOADED] host level end (%s): loads sent=%d aims=%d removals=%d unsent=%d",
      tostring(reason), n("slot_load_sent"), n("slot_aim_sent"), n("slot_rm_sent"),
      n("slot_unsent"))
  elseif not M._is_host and n("slot_loaded") + n("slot_aim_new") + n("size_fx_set")
      + n("size_fx_none") > 0 then
    log.info("[PROJ_LOADED] client level end (%s): loaded=%d aimed=%d aimed_new=%d "
      .. "removed=%d replaced=%d rm_none=%d overflow=%d bad_prefix=%d, size fx set=%d none=%d",
      tostring(reason), n("slot_loaded"), n("slot_aimed"), n("slot_aim_new"),
      n("slot_removed"), n("slot_replaced"), n("slot_rm_none"), n("slot_overflow"),
      n("slot_bad_prefix"), n("size_fx_set"), n("size_fx_none"))
  end
  if M._is_host and n("pload_sent") > 0 then
    log.info("[PROJ_PAYLOAD] host level end (%s): payload durations sent=%d", tostring(reason),
      n("pload_sent"))
  elseif not M._is_host and n("pload_set") + n("pload_fallback") + n("pload_skipped") > 0 then
    log.info("[PROJ_PAYLOAD] client level end (%s): payload copies host's=%d fallback=%d "
      .. "skipped=%d", tostring(reason), n("pload_set"), n("pload_fallback"), n("pload_skipped"))
  end
  if not M._is_host and n("pstr_made") + n("pstr_dropped") > 0 then   -- TASK-417
    log.info("[PROJ_PAYLOAD] client level end (%s): string payloads made=%d dropped=%d",
      tostring(reason), n("pstr_made"), n("pstr_dropped"))
  end
  if M._is_host and n("rag_sent") > 0 then
    log.info("[RAG_DOLL] host level end (%s): raggified sent=%d", tostring(reason),
      n("rag_sent"))
  elseif not M._is_host and n("rag_applied") + n("rag_failed") + n("rag_own_dropped") > 0 then
    log.info("[RAG_DOLL] client level end (%s): raggified applied=%d failed=%d, own ray "
      .. "mods dropped=%d", tostring(reason), n("rag_applied"), n("rag_failed"),
      n("rag_own_dropped"))
  end
  if M._is_host and n("tw_sent") > 0 then   -- TASK-489
    log.info("[TWISTER] host level end (%s): pick-ups sent=%d", tostring(reason), n("tw_sent"))
  elseif not M._is_host and n("tw_applied") + n("tw_failed") > 0 then
    log.info("[TWISTER] client level end (%s): pick-ups applied=%d failed=%d",
      tostring(reason), n("tw_applied"), n("tw_failed"))
  end
  if not M._is_host and n("spd_ran") + n("spd_skipped") + n("spd_err") > 0 then   -- TASK-493
    log.info("[SPEED_ON_DAMAGE] client level end (%s): ran=%d skipped=%d err=%d",
      tostring(reason), n("spd_ran"), n("spd_skipped"), n("spd_err"))
  end
  if M._is_host and n("pop_sent") + n("pop_unsent") + n("pop_unkeyed") + n("dt_sent")
      + n("pop_capture_err") > 0 then
    log.info("[DAMAGE_POP] host level end (%s): pops sent=%d unsent=%d unkeyed=%d err=%d, "
      .. "death types sent=%d", tostring(reason), n("pop_sent"), n("pop_unsent"),
      n("pop_unkeyed"), n("pop_capture_err"), n("dt_sent"))   -- TASK-414
  elseif not M._is_host and n("pop_shown") + n("pop_gone") + n("pop_bad") + n("pop_cap")
      + n("pop_apply_err") + n("dt_applied") > 0 then
    log.info("[DAMAGE_POP] client level end (%s): pops shown=%d on_time=%d late=%d early=%d "
      .. "gone=%d bad=%d cap=%d err=%d, death types applied=%d", tostring(reason),
      n("pop_shown"), n("pop_on_time"), n("pop_late"), n("pop_early"), n("pop_gone"),
      n("pop_bad"), n("pop_cap"), n("pop_apply_err"), n("dt_applied"))
  end
  local sp = M._is_host and "sp_sent_" or "sp_shown_"   -- TASK-418
  local sp_total = n(sp .. "attack2") + n(sp .. "holystrike") + n(sp .. "decal")
    + n(sp .. "healing") + n(sp .. "twister") + n(sp .. "axe") + n(sp .. "blood")
  if sp_total + n("special_timed_skipped") + n("special_ranged_skipped") > 0 then
    log.info("[BARRACK_SPECIAL] %s level end (%s): %s attack2=%d holystrike=%d decal=%d "
      .. "healing=%d twister=%d axe=%d blood=%d, own rolls muted=%d timed_skipped=%d "
      .. "ranged_skipped=%d sounds=%d signals=%d gated=%d", role, tostring(reason),
      M._is_host and "sent" or "shown",
      n(sp .. "attack2"), n(sp .. "holystrike"), n(sp .. "decal"), n(sp .. "healing"),
      n(sp .. "twister"), n(sp .. "axe"), n(sp .. "blood"), n("special_muted"),
      n("special_timed_skipped"),
      n("special_ranged_skipped"), n("special_sound"), n("special_signal"),
      n("special_gated"))
  end
  if not M._is_host and n("copy_swing_held") > 0 then   -- TASK-497
    log.info("[COPY_SWING] client level end (%s): own swings held by host anims=%d",
      tostring(reason), n("copy_swing_held"))
  end
  if M._is_host and n("move_anim_kept") > 0 then   -- TASK-577
    log.info("[HERO_MOVE] host level end (%s): hero move anims not sent=%d",
      tostring(reason), n("move_anim_kept"))
  end
  if not M._is_host and n("swing_own") + n("swing_stand") + n("swing_share") > 0 then
    log.info("[HOST_SWING] client level end (%s): host swings taken=%d stood=%d "   -- TASK-533
      .. "share=%d", tostring(reason), n("swing_own"), n("swing_stand"), n("swing_share"))
  end
  if M._is_host and n("dance_tid_sent") + n("dance_tid_none") > 0 then   -- TASK-419
    log.info("[BLADE_DANCE] host level end (%s): hits sent with target=%d without=%d",
      tostring(reason), n("dance_tid_sent"), n("dance_tid_none"))
  elseif not M._is_host and n("dance_hit") + n("dance_end_in") + n("dance_cap") > 0 then
    log.info("[BLADE_DANCE] client level end (%s): hits=%d stunned=%d moved=%d "
      .. "no_target=%d unstunned=%d sounds=%d gated=%d ends in=%d expired=%d gone=%d "
      .. "achievement=%d cap=%d", tostring(reason), n("dance_hit"), n("dance_stun"),
      n("dance_moved"), n("dance_no_target"), n("dance_unstun"), n("dance_sound"),
      n("dance_gated"), n("dance_end_in"), n("dance_end_expired"), n("dance_end_gone"),
      n("dance_achievement"), n("dance_cap"))
  end
  if not M._is_host and t.hold_sorcerer + t.hold_ranger > 0 then
    log.info("[ATTACK_HOLD] client level end (%s): sorcerer=%d ranger=%d resumes_held=%d",
      tostring(reason), t.hold_sorcerer, t.hold_ranger, t.hold_resumes)
  end
  local lim = {}   -- TASK-541: host events past an honest limit (0 in honest play)
  for _, k in ipairs(M.LIMIT_KEYS) do
    if n(k) > 0 then lim[k:sub(5)] = n(k) end
  end
  if not M._is_host and next(lim) ~= nil then
    log.info("[HOST_LIMIT] client level end (%s): %s", tostring(reason), count_parts(lim))
  end
end

-- Client: target_sync's main_script wrapper resumed a script whose attacks
-- are held (TASK-140), for the [ATTACK_HOLD] line.
function M.note_held_resume()
  M._tally.hold_resumes = M._tally.hold_resumes + 1
end

-- Client: the host's barrack revive verdicts (TASK-245, "Barrack soldier
-- revive" below), here so game-start's restart branch can clear them.
-- Per slot a short list in k order; a death takes the first one after its
-- host death tick and drops it with every older one. One a slot is enough
-- unless the host leads by more than the time between two deaths there.
M.REVIVE_WAIT_MAX_TICKS = 90   -- like DEATH_WAIT_MAX_TICKS: no verdict in 3 s, it dies
M.MAX_REVIVE_VERDICTS = 256    -- verdicts kept in all; a new one when full: dropped
M.MAX_REVIVE_PER_SLOT = 4      -- verdicts kept per slot; a new one when full: dropped
M.REVIVE_STALE_TICKS = 2 * M.REVIVE_WAIT_MAX_TICKS  -- k this far behind the client: purged

M._revive_verdicts = {}        -- "bh:bs" -> {{k, ok}, ...} in k order
M._revive_verdicts_n = 0       -- verdicts in all lists
M._revive_purge_tick = nil     -- client tick of the last full-map purge

local function clear_revive_verdicts()
  M._revive_verdicts = {}
  M._revive_verdicts_n = 0
  M._revive_purge_tick = nil
end

local function register_cast_signals()
  if M._cast_signals then return end
  local signal = package.loaded["hump.signal"]
  if type(signal) ~= "table" or type(signal.register) ~= "function" then return end
  M._cast_signals = true
  signal.register("game-victory", function(store)
    pcall(log_cast_total, "victory")
    pcall(log_boss_total, "victory")
    pcall(log_level_tally, "victory", store)
  end)
  signal.register("game-defeat", function(store)
    pcall(log_cast_total, "defeat")
    pcall(log_boss_total, "defeat")
    pcall(log_level_tally, "defeat", store)
  end)
  -- game:restart keeps the store and never reaches M.init; it sets
  -- store.restarted and emits game-start (all/game.lua:185-200; game:init's
  -- emit at :163 has a new store without the flag). The attempt that ends
  -- here writes its lines if it has not yet, and the retry counts afresh.
  signal.register("game-start", function(store)
    if type(store) == "table" and store.restarted then
      pcall(log_level_tally, "restart")
      M._tally = new_level_tally()
      M._hero_hit_seen = {}   -- HERO HIT info lines again (TASK-346)
      M._hero_hit_cn = 0      -- and the client's budget (TASK-478)
      -- J.T.'s dying counts too (TASK-120): a defeat's line must not
      -- swallow the retry's, and fallback/ended must not add up.
      pcall(log_jt_total, "restart")
      M._jt_stats = new_jt_stats()
      -- Enemy-cast and boss-signal counts and their info budgets too
      -- (TASK-136). Only this side's own game:restart (a menu click) gets
      -- here, never a peer packet, so the budgets stay bounded (S118-1).
      pcall(log_cast_total, "restart")
      pcall(log_boss_total, "restart")
      pcall(function()   -- Frontiers bosses (WARDEN-127); HR comes later in the file
        local bm = package.loaded["mod.net.boss_mirror"]
        if bm then bm.reset(M, "restart") end
      end)
      -- Host mods and hero visuals (WARDEN-134): the restart rebuilds the
      -- templates, so their wraps go on again, with new counts.
      pcall(function()
        local vm = package.loaded["mod.net.visual_mirror"]
        if vm then
          vm.reset(M, "restart")
          vm.install(package.loaded["entity_db"])
        end
      end)
      -- Power seals (TASK-299, WARDEN-158): the retry's ticks and ts start
      -- at 0 again and its GUI is new, so no seal or held one carries over.
      pcall(function()
        local ps = package.loaded["mod.net.power_seal"]
        if ps then ps.reset(M, "restart") end
      end)
      M._cast_stats = new_cast_stats()
      M._boss_stats = new_boss_stats()
      M._mute_log_n = 0
      M._boss_log_n = 0
      -- Frontiers level phases (TASK-172): the last attempt's enemies are
      -- gone; held host phases go when the tick goes back.
      M._phase_stats = new_phase_stats()
      M._phase_tracked = {}
      M._slot_watch, M._slot_copies, M._slot_copies_n = {}, {}, 0   -- TASK-304
      M._phase_waiters = {}
      M._copy_sources = {}
      M._est_tracked = {}   -- sleepers and holds (TASK-272): the last attempt's
      pcall(M.plant_block_reset)   -- plant blocks (TASK-280)
      -- The last attempt's revive verdicts and blinks: its ticks are not the retry's.
      clear_revive_verdicts()
      M._blink_pending, M._blink_pending_n = {}, 0
      M._charge_pending, M._charge_pending_n = {}, 0   -- TASK-549
      M._blk_miss_log_n = 0     -- [BLINK] miss and [PIXIE] reject lines too
      M._px_rej_log_n = 0
      M._pixie_picks, M._pixie_pick_n = {}, 0
      M._tower_picks, M._tower_pick_n = {}, 0
      M._late_death_log_n = 0   -- [DEATH_TICK] late death lines: a new attempt's
      -- The restart's E:load made new script_utils and templates (TASK-292).
      pcall(M.rewrap_after_restart)
    end
  end)
end

-- Held ranged holds (TASK-116, "Ranged holds" below).
M.MAX_HELD_RNG = 1024   -- held for a later tick; when full, applied on arrival
M._rng_held = {}        -- client: held rng events, in arrival (host tick) order
M._rng_head = 1
M._rng_tail = 0
M._rng_last_tick = nil  -- client tick seen at the last release (restart check)

local function reset_rng_hold()
  M._rng_holders = {}   -- host: [id] = enemy with a hold sent and not cleared (TASK-261)
  M._rng_held = {}
  M._rng_head = 1
  M._rng_tail = 0
  M._rng_last_tick = nil
end

local function reset_casts()
  M._cast_stats = new_cast_stats()
  M._cast_held = {}
  M._cast_tick = nil
  M._cast_tick_n = 0
  M._cast_last_tick = nil
  M._stun_watch, M._stun_watch_n = {}, 0   -- TASK-558
  M._hammer_fx, M._hammer_fx_n = {}, 0
  M._hammer_shakes, M._hammer_shake_i = {}, 0   -- TASK-569
  reset_rng_hold()
  M._boss_stats = new_boss_stats()
  M._boss_held = {}
  M._boss_last_tick = nil
  M._boss_copy = nil
  M._jt_stats = new_jt_stats()
  M._jt_held = {}
  M._jt_store = nil
  M._jt_last_tick = nil
  M._jt_copy = nil
  M._phase_stats = new_phase_stats()
  M._phase_tracked = {}
  M._phase_waiters = {}
  M._phase_held = {}
  M._phase_last_tick = nil
  M._copy_sources = {}
  M._est_tracked = {}
  M._est_held = {}
  M._est_holds = {}
  M._est_hold_n = 0
  M._est_last_tick = nil
  M.plant_block_reset()   -- plant blocks (TASK-280)
end

--------------------------------------------------------------------------------
-- Host: Hook U.animation_start to capture attack animations
--------------------------------------------------------------------------------

-- An aura playing an animation on the tower that owns it (TASK-421): the
-- ranger's thorn aura starts the druid's "shoot" on its owner, sprite 5
-- (aura_ranger_thorn.update, kr1/game_scripts.lua:7243; owner_animation and
-- owner_sid at game_templates.lua:9096-9097). The client's aura never casts
-- (its finder is nil), so the host sends it as the tower's own anim.
-- Listed auras only (WARDEN-295): KRF and KRO auras may play theirs on the
-- client too.
M.OWNER_AURA_ANIMS = {aura_ranger_thorn = true}

function M.owner_aura_anim(caller, entity)
  return type(caller) == "table" and M.OWNER_AURA_ANIMS[caller.template_name] == true
    and type(caller.aura) == "table"
    and type(entity) == "table" and type(entity.tower) == "table"
    and entity.id ~= nil and caller.aura.source_id == entity.id
end

-- A player hero's own rally move is not sent (TASK-577). A hero_path sets
-- nav_rally.new at the same net tick on both sides (command_exec.lua
-- hero_path), and SU.y_hero_new_rally then plays the hero's transfer or
-- teleport animations (all/script_utils.lua:587, :614, :632, :661; the kr2
-- priest's own copy at kr2 game_scripts.lua:13931-13937), on the copy too.
-- Sent as well, one move showed twice: durax's lethalPrismStart as the
-- copy's own start and as a [HERO_ANIM] replay up to 113 ticks apart
-- (TASK-465/20261219-211024: own t34363, replay t34476 after the host's
-- cast ended), plus the replay's 1 s freeze on the moving copy. Durax's cast
-- plays the same names (kr3 GT:8853-8857 and timed_attacks.list[1]), so a
-- name one of the hero's attacks also uses counts as a move only while
-- SU.y_hero_new_rally is on the stack; the cast is sent as before. A hero
-- with no hero_path yet (a durax clone, whose rally the host's script set)
-- still sends its move.
M.MOVE_STACK_MAX = 8   -- stack levels searched (hook at 3, y_hero_new_rally at 5)

function M.move_listed(e, name)
  for _, c in ipairs({e.transfer or false, e.teleport or false}) do
    local a = type(c) == "table" and c.animations
    for _, n in pairs(type(a) == "table" and a or {}) do
      if n == name then return true end
    end
  end
  return false
end

function M.attack_anim(e, name)
  local lists = {type(e.melee) == "table" and e.melee.attacks or false,
    type(e.ranged) == "table" and e.ranged.attacks or false,
    type(e.timed_attacks) == "table" and e.timed_attacks.list or false}
  for _, list in ipairs(lists) do
    for _, a in pairs(type(list) == "table" and list or {}) do
      if type(a) == "table" then
        if a.animation == name then return true end
        for _, n in pairs(type(a.animations) == "table" and a.animations or {}) do
          if n == name then return true end
        end
      end
    end
  end
  return false
end

function M.in_rally_move()
  local SU = package.loaded["all.script_utils"] or package.loaded["script_utils"]
  local f = type(SU) == "table" and SU.y_hero_new_rally
  local getinfo = type(debug) == "table" and debug.getinfo
  if type(f) ~= "function" or type(getinfo) ~= "function" then return false end
  for lv = 2, M.MOVE_STACK_MAX do
    local info = getinfo(lv, "f")
    if not info then return false end
    if info.func == f then return true end
  end
  return false
end

function M.own_move_anim(e, name)
  if type(e._mp_path_tick) ~= "number" or not M.move_listed(e, name) then return false end
  return not M.attack_anim(e, name) or M.in_rally_move()
end

local function install_animation_hook()
  local U = nil
  pcall(function() U = require("utils") end)
  if not U then pcall(function() U = require("all.utils") end) end
  if not U then pcall(function() U = package.loaded["utils"] or package.loaded["all.utils"] end) end
  if not U or not U.animation_start then
    log.error("Cannot find U.animation_start for combat event hook")
    return false
  end

  -- Only hook once
  if M._original_animation_start then return true end

  M._original_animation_start = U.animation_start

  U.animation_start = function(entity, name, flip_x, ts, loop, idx, force_ts)
    -- Always call original first
    M._original_animation_start(entity, name, flip_x, ts, loop, idx, force_ts)

    -- Only capture on host during multiplayer
    if not M._is_host or not M._mp_active then return end

    -- Only capture from entities running their main_script (combat context),
    -- or an aura animating its owner tower (TASK-421)
    local caller = rawget(_G, "_mp_current_script_entity")
    if not caller or (caller.id ~= (entity and entity.id)
        and not M.owner_aura_anim(caller, entity)) then return end

    -- Blacklist non-combat animations (more robust than whitelisting combat names)
    if not name then return end
    -- "death" anywhere, except Oni's skill "deathStrike" (TASK-081): of the
    -- game's animations whose name holds "death" (death, death_end, deathEnd,
    -- deathLoop, deathStrike; kr1/data/game_animations.lua) it is the only
    -- one that is not a death.
    local skip = name:find("idle") or (name:find("death") and name ~= "deathStrike")
        or name:find("dying")
        or name:find("walk") or name:find("running") or name:find("run")
        or name:find("levelup") or name:find("respawn") or name:find("sleeping")
        or name:find("spawn") or name:find("build")
    if skip then return end

    -- A player hero's own rally move: the copy plays it itself (TASK-577).
    if entity.hero and M.own_move_anim(entity, name) then
      M._tally.move_anim_kept = (M._tally.move_anim_kept or 0) + 1
      return
    end

    -- An allowlisted enemy cast goes as its own event (TASK-093); any other
    -- enemy animation is stopped by the filter below, as before.
    if entity.enemy and cast_hold_s(entity.template_name, name) then
      pcall(capture_enemy_cast, entity, name)
      return
    end

    -- A pixie decal (it has a soldier component) plays the host's pick in
    -- its own script on the client (TASK-251 gap 5b); a replay froze it 1 s
    -- an anim, so it fell behind and its next picks timed out (run 2).
    if M.OWN_PICK_ANIMS[entity.template_name] then return end

    -- Only capture from combat entities (towers, heroes, soldiers, reinforcements)
    -- Check _mp_is_reinforcement tag (set at creation time, survives ECS processing)
    -- and units a tower lists with no soldier component (TASK-413, the mecha).
    if not (entity.tower or entity.hero or entity.soldier
        or entity.reinforcement or entity._mp_is_reinforcement
        or M.listed_unit_slot(entity) ~= nil) then return end

    local ek = entity_key(entity)
    if not ek then return end

    local ev = {
      t = "anim",
      eid = ek,
      n = name,
      fx = flip_x,
      idx = idx,  -- Sprite index (towers use specific sprite for shooter)
    }
    -- The host tick of this main_script pass: the client plays it at its
    -- own pass of that tick (TASK-235).
    local st = M._lockstep and M._lockstep.store
    if st and type(st.tick) == "number" then ev.k = st.tick end
    -- Ignus's surge: where the dash will end (TASK-083, host_dash_end).
    if entity.hero and dash_anim(entity, name) then
      local ok, mx, my = pcall(host_dash_end, entity)
      if ok and mx ~= nil then ev.mx, ev.my = mx, my end
    elseif M.lunge_frames(entity, name) then   -- TASK-533
      local ok, mx, my = pcall(M.host_lunge_end, entity, st)
      if ok and mx ~= nil then ev.mx, ev.my = mx, my end
    end
    -- A blade dance hit: the enemy it stunned (TASK-419, M.dance_target).
    if M.DANCE_HITS[name] and M.DANCE_TEMPLATES[entity.template_name] then
      ev.tid = M.dance_target(entity)
    end
    -- A dwaarp stomp with lava (TASK-524, M.stomp_lava).
    if name == "shoot" and M.stomp_lava(entity) then ev.lv = true end
    push_event(ev)
    local sp = M.special_name(entity, name)   -- TASK-418
    if sp then M.special_count("sp_sent_" .. sp) end
  end

  log.info("U.animation_start HOOKED for combat event capture")
  return true
end

-- Restore original animation_start
local function remove_animation_hook()
  local U = nil
  pcall(function() U = package.loaded["utils"] or package.loaded["all.utils"] end)
  if U and M._original_animation_start then
    U.animation_start = M._original_animation_start
    M._original_animation_start = nil
    log.info("U.animation_start hook removed")
  end
end

--------------------------------------------------------------------------------
-- Host: Capture projectile spawns from queue_insert_entity
--
-- Called from host_authority.lua's existing hook when a bullet entity is detected.
-- We don't hook queue_insert_entity ourselves — host_authority calls us.
--------------------------------------------------------------------------------

-- Elora's ice storm spike (TASK-100). Her script picks, per spike and before
-- queue_insert, a variant 1 or 2 for the crystal's prefix and the decal's
-- name, a flip and a delay (kr1/game_scripts.lua:2381-2385); the bare
-- template's names (elora_ice_spike__start, hero_frost_spikes_decal) do not
-- exist, so a copy without them draws nothing. Its proj event alone carries
-- si (variant), fl (flip_x) and sdl (delay; `dl` is the bullet level).
-- The delay starts at 0 and grows by U.frandom(0.05, 0.1) per spike
-- (:2390, all/utils.lua:19-21), at most count 8 spikes (GT:4164-4168): the
-- last is below 7 * 0.1 s.
M.ICE_SPIKE_TEMPLATE = "elora_ice_spike"
M.ICE_SPIKE_MAX_DELAY = 0.7 + 1e-9
-- Dracolich's spine rain (KRF, TASK-359), the same three fields. Before
-- queue_insert his script appends math.random(1, 3) to the spine's prefix,
-- sets flip_x and a delay that grows by fts(U.frandom(1, 3)) per spine
-- (2026 kr2/game_scripts.lua:16199-16210), at most count 10 spines
-- (kr2/game_templates.lua:7393-7397): the last is at most 9 * 0.1 s. The
-- bare prefix has no animations (no dracolich_spine_start / _end), so a
-- copy without the digit threw at its "end" play (all/utils.lua:234,
-- U.animation_finished) and was never removed.
M.SPINE_TEMPLATE = "dracolich_spine"
M.SPINE_MAX_IDX = 3
M.SPINE_MAX_DELAY = 0.9 + 1e-9
-- The shot's place in its volley (TASK-219): set before queue_insert by the
-- shooter (all/scripts.lua:1726 tower_mage, all/script_utils.lua:1159
-- ranged attacks, kr3 tower_high_elven, hero_faustus, plant_magic_blossom;
-- 0 from mod_phoenix_purification). KRO's bolt_elves.update, shot_wilbur
-- and missile_wilbur do arithmetic on it with no nil check, so a copy
-- without it threw in its first tick and stayed drawn (main_script
-- runs = 1). Its proj event carries it as shx, a whole number up to the cap.
M.MAX_SHOT_INDEX = 64
-- The modifier a bullet copy inserts when it hits (TASK-264). KRO and KRF
-- hero level_ups write skill values into templates only with `initial` and
-- a skill level above 0 (kr3 scripts.hero_arivan.level_up: icy_prison sets
-- E:get_template(b.bullet.mod).modifier.duration; kr2 hero_van_helsing the
-- same for mod_van_helsing_silence). The client's hero copies are inserted
-- with no skills and level up through SU.hero_level_up, never `initial`, so
-- there those templates keep their registered duration, nil: Arivan's
-- mod_arivan_freeze tween key "this.modifier.duration-0.5" threw in
-- sys.tween:on_insert when the client's bolt copy hit (TASK-261 run
-- 20261216-175233). Each proj a hero's script makes carries bm (the mod's
-- name) and mdu (the host's mod template duration); the client writes mdu
-- into that template before queuing the copy, as the host's level_up did.
-- bm alone: a maker renamed the mod. KRO's faerie dragon appends its
-- improve_shot level (b.bullet.mod .. "_l" .. level), and only the _l
-- templates have a duration; with mod_faerie_dragon's nil, mod_freeze.update
-- threw at its duration compare and left the enemy copy stunned and hidden.
M.MAX_PROJ_MOD_DURATION = 30   -- s; hero skill durations top at 15 (kr2 silence_duration)
-- Rag's raggify (TASK-265). mod_rag_raggified (kr3 scripts.mod_rag_raggified
-- .update) takes its target out of the game in its first resume: other mods
-- and auras off, queue_remove, health.dead, limbo, an fx, and a soldier_rag
-- doll; when the doll times out with hp left, the same enemy is queued again.
-- A client copy of ray_rag inserted it on the client's own enemy copy at the
-- copy's own hit, so the client removed enemies by itself. Now the copy
-- carries no such mod (HOST_ONLY_BULLET_MODS), and the host's die event for
-- a raggified enemy (F_RAGGIFY in its vis.bans) carries rg = true. The
-- client then runs the game's own raggify on its copy in its health pass of
-- that tick, in place of hp = -9999 (a death animation and a corpse under an
-- id the host may queue again); its doll is blocked like every client
-- reinforcement, and the host's doll comes as a host spawn.
M.RAG_MOD = "mod_rag_raggified"
M.HOST_ONLY_BULLET_MODS = {mod_rag_raggified = true}
-- Mods a tower writes on a bullet whose template has none, at shot time
-- (TASK-415): [bullet template] = the one mod it may carry. The ranger's
-- poison (tower_ranger.update shot_bullet, kr1/game_scripts.lua:102: b.mod =
-- pow_p.level > 0 and pow_p.mod; arrow_ranger has no mod, GT:8390-8392). The
-- host sends it as bm; the copy then inserts it at its hit like its own mod.
M.SHOT_TIME_MODS = {arrow_ranger = "mod_ranger_poison"}
-- Bullet fields a KRF/KRO hero level_up writes into the template only with
-- `initial` (TASK-274), which the client's hero copies never run: the client
-- copy of the bullet keeps the registered nil, and its script throws on it
-- (KRF L13: 185 x "kr2/game_scripts.lua:11735: attempt to compare number
-- with nil" at ray_wizard_chain.update's `this.bounces > 0`, after its mod
-- insert; the copy then stays drawn). `fixed`: the copy spawns nothing of
-- its own. ray_wizard_chain: each bounce is a new bullet (r, kr2
-- ray_wizard_chain.update), sent by the host as its own proj.
-- shield_elves_denas retargets the same bullet; the host sends each rebound
-- as its own proj (target_sync.BOUNCE_BULLETS, TASK-275). bullet_liquid_fire_faustus: its flame auras pick
-- enemies with table.filter (not a hooked finder) and their mod has nil
-- damage, so the copy makes none; the host's flames and burns come as vmr
-- events (net/visual_mirror.lua, TASK-275).
-- `max`: the host's count goes as cn, a whole number 0..max (the skill's
-- top value); wildfirebarrage_dragon spawns only fx and decals, and its
-- damage uses the hooked find_enemies_in_range (nil on the client).
M.PROJ_COPY_FIELDS = {
  ray_wizard_chain = {field = "bounces", fixed = 0},          -- kr2 hero_wizard chainspell
  shield_elves_denas = {field = "max_rebounds", fixed = 0},    -- kr3 hero_elves_denas
  wildfirebarrage_dragon = {field = "explosions", max = 12},   -- kr2 hero_dragon {4, 8, 12}
  bullet_liquid_fire_faustus = {field = "flames_count", fixed = 0},  -- kr3 hero_faustus
}
-- Bullet payloads with an initial-only template field (TASK-276), the same
-- class one step further: the client's copy of KRF fierymist_dragon makes
-- its hit_payload aura_fierymist_dragon itself (kr2 fierymist_dragon.update),
-- whose aura.duration only hero_dragon.level_up(initial) writes (fierymist
-- {3, 4, 5}). nil crashed the client (KRF L18: all/scripts.lua:3723,
-- aura_apply_mod.insert's actual_duration). The host's duration goes as pd
-- (min <= pd <= max, the game's {3, 4, 5}; fallback when absent; a pd of
-- 0.2 or less would leave the fx tweens unfinished for good, S276-1) and
-- the client writes it into its own template, for the aura and the 14
-- fx_aura_fierymist_dragon tweens
-- (their keys read this.duration = aura.aura.duration). The client's aura
-- would pick enemies with table.filter (all/scripts.lua aura_apply_mod) and
-- slow them with mod_slow_fierymist (slow.factor nil here too), so its
-- template also gets aura.cycles = 0: it ends at its first update, with no
-- scan and no slow of its own; the host's slows come as vmr events
-- (net/visual_mirror.lua, TASK-275).
M.PROJ_PAYLOADS = {
  fierymist_dragon = {tmpl = "aura_fierymist_dragon", min = 3, max = 5, fallback = 3},
}
-- Bolts whose template payload is a template name (TASK-417): KRO's
-- bullet_razor_edge (kr3 game_templates bullet.payload = "aura_razor_edge");
-- tower_bastion.update makes the aura and puts it on its bullet before the
-- queue. The client's copy kept the string and threw at its hit (all/scripts
-- bolt.update `hp.pos.x`, proven on KRO's real bytecode: scripts.lua:3057),
-- so it never left and no blade showed. The copy makes the listed aura as
-- the tower does (level, flip as fl), with no victims of its own (it never
-- scans and rolls no damage); the host's damage comes as hp. Other string
-- payloads are left alone: arrow.update makes its payload from the name
-- (all/scripts.lua arrow.update, KRO arrow_arcane_burst's aura_arcane_burst).
M.PROJ_STR_PAYLOADS = {bullet_razor_edge = "aura_razor_edge"}
M.PROJ_STR_LEVEL_MAX = 10   -- an aura level from dl (bastion razor_edge max_level 2)
-- Bullets whose script finishes hit_fx from the target's size before the
-- insert (TASK-304): the template's is a stem with no template behind it.
-- KRO decal_pixie.update: `hit_fx .. (target.unit.size >= UNIT_SIZE_MEDIUM
-- and "big" or "small")`. The client's copy got the stem and threw at its
-- hit (all/scripts.lua:2058, arrow.update, 35 x on KRO L11).
M.PROJ_SIZE_FX = {bullet_pixie_instakill = true, bullet_pixie_poison = true}
M.UNIT_SIZE_MEDIUM = 2   -- all/constants.lua:254
-- A tower's loaded bullet (TASK-304): made at load with a `%i` sprite
-- prefix the tower fills with the storage slot, then aimed later by the
-- tower writing bullet.target_id/to, with no new insert (KRO
-- tower_druid.update load_bullet and its throw). Value: the top slot
-- (tower_druid max_loaded_bullets 3). The host sends the slot as pf with
-- the load, then the aim (tid) or the removal (rm) as a proj of the same
-- template, sid and pf; the client keeps its copy under "sid:pf".
M.PROJ_SLOT_PREFIX = {rock_druid = 3}
-- A tower's stored bullet (TASK-624): made with no target, bullet.store =
-- true and `to` at a storage slot, kept in the tower's _stored_bullets, then
-- aimed later by the tower writing target_id/to with no insert (KRF
-- tower_archmage.update, kr2 game_scripts.lua:3291-3320). It rides the
-- loaded-bullet path: pf = its index in _stored_bullets (value: the top,
-- archmage max_stored_bullets 3), sid = its tower's host id (the bolt has no
-- source of its own). The client's load copy keeps store = true, so
-- bolt.update waits at its slot for the aim (all/scripts.lua:3186-3195).
M.PROJ_STORE_SLOTS = {bolt_archmage = 3}
-- Client (TASK-624 r2, S624-2): the target_id a stored copy gets when its
-- aim names no host copy here. No entity has it, so bolt.update leaves its
-- wait, flies to the aim's `to`, plays its hit fx there and removes itself,
-- as the host's bolt does when its target is gone (all/scripts.lua:3186-3256).
M.PROJ_TARGET_NONE = -1
M.SLOT_WATCH_MAX = 32          -- host: loaded bullets watched; a new one when full: not sent
M.SLOT_COPY_MAX = 32           -- client: loaded copies kept; a new one when full: dropped
M._slot_watch = {}             -- host: {e, ev, k0} per loaded bullet, in capture order
M._slot_copies = {}            -- client: "sid:pf" -> the copy waiting for its aim
M._slot_copies_n = 0

function M.slot_tally(name)
  M._tally[name] = (M._tally[name] or 0) + 1
end

-- Host: the storage slot a loaded bullet's prefix was filled with, or nil.
function M.slot_of(entity, max)
  local E = package.loaded["entity_db"]
  local tp = E and E:get_template(entity.template_name)
  local function prefix(x)
    local sp = type(x) == "table" and type(x.render) == "table" and x.render.sprites
    return type(sp) == "table" and type(sp[1]) == "table" and sp[1].prefix or nil
  end
  local tpre, pre = prefix(tp), prefix(entity)
  if type(tpre) ~= "string" or type(pre) ~= "string" or not tpre:find("%i", 1, true) then
    return nil
  end
  for n = 1, max do
    if string.format(tpre, n) == pre then return n end
  end
  return nil
end

-- Host (TASK-624): a stored bullet's slot and its tower's id, or nil. Only
-- one queued from that tower's own script pass (target_sync names it in
-- _mp_current_script_entity; the capture runs at queue_insert).
function M.store_slot_of(entity, max)
  local b = entity.bullet
  local tw = rawget(_G, "_mp_current_script_entity")
  if b.store ~= true or b.target_id ~= nil or type(tw) ~= "table"
      or type(tw._stored_bullets) ~= "table" or type(tw.id) ~= "number" then
    return nil
  end
  for n = 1, max do
    if tw._stored_bullets[n] == entity then return n, tw.id end
  end
  return nil
end

function M.capture_projectile(entity, store)
  if not M._is_host or not M._mp_active then return end
  -- A table: denas_catapult_controller's `bullet` is a template name
  -- (game_templates.lua:547); it is mirrored as fx instead (TASK-075).
  if not entity or type(entity.bullet) ~= "table" then return end

  local b = entity.bullet
  local ev = {
    t = "proj",
    tmpl = entity.template_name,
    fx = entity.pos and math.floor(entity.pos.x) or 0,
    fy = entity.pos and math.floor(entity.pos.y) or 0,
    tx = b.to and math.floor(b.to.x) or 0,
    ty = b.to and math.floor(b.to.y) or 0,
    bfx = b.from and math.floor(b.from.x) or nil,
    bfy = b.from and math.floor(b.from.y) or nil,
    -- A number only (TASK-421): Greenmuck's bomb sets the soldier entity
    -- itself (kr1/game_scripts.lua:5810); the game never
    -- finds it (all/scripts.lua:2528) and the client dropped the event.
    tid = type(b.target_id) == "number" and b.target_id or nil,
    sid = b.source_id,
    ft = b.flight_time,
    g = b.g,
    dl = b.level,
    df = b.damage_factor,
    dmn = b.damage_min,
    dmx = b.damage_max,
    shx = b.shot_index,
  }
  ev.bm, ev.mdu = M.proj_mod_fields(entity, package.loaded["entity_db"])
  local cf = M.PROJ_COPY_FIELDS[entity.template_name]   -- TASK-274
  if cf and cf.max and M.proj_count_ok(entity[cf.field], cf) then
    ev.cn = entity[cf.field]
    M._tally.pcopy_sent = (M._tally.pcopy_sent or 0) + 1
  end
  local pp = M.PROJ_PAYLOADS[entity.template_name]          -- TASK-276
  if pp then
    local pa = M.payload_aura(package.loaded["entity_db"], pp)
    if pa and M.proj_payload_du_ok(pa.duration, pp) then
      ev.pd = pa.duration
      M._tally.pload_sent = (M._tally.pload_sent or 0) + 1
    end
  end
  if M.PROJ_STR_PAYLOADS[entity.template_name] then   -- TASK-417: the tower's flip
    local s = type(entity.render) == "table" and type(entity.render.sprites) == "table"
      and entity.render.sprites[1]
    ev.fl = type(s) == "table" and s.flip_x == true
  end
  if ev.tmpl == M.AXE_TEMPLATE then M.special_count("sp_sent_axe") end   -- TASK-418
  if ev.bm ~= nil then
    M._tally.pmod_sent = (M._tally.pmod_sent or 0) + 1
    if ev.mdu ~= nil then M._tally.pmod_sent_du = (M._tally.pmod_sent_du or 0) + 1 end
  end
  -- The host tick it was queued in: the client queues its copy in its own
  -- tick k, so both are inserted at k + 1 (TASK-235).
  local st = store or (M._lockstep and M._lockstep.store)
  if st and type(st.tick) == "number" then ev.k = st.tick end
  -- TASK-526: se = the enemy that shot it, when a ranged hold was sent for
  -- it. An enemy's shot has no source_id (y_enemy_do_ranged_attack, 2026
  -- all/script_utils.lua:2827-2865), but it is queued in that enemy's own
  -- main_script pass, where target_sync names the script's entity.
  local sc = rawget(_G, "_mp_current_script_entity")
  if type(sc) == "table" and M._rng_holders and M._rng_holders[sc.id] == sc then
    ev.se = sc.id
    M._tally.rng_se_sent = M._tally.rng_se_sent + 1
  end
  if entity.template_name == M.ICE_SPIKE_TEMPLATE then
    local s = type(entity.render) == "table" and type(entity.render.sprites) == "table"
      and entity.render.sprites[1]
    ev.si = entity.spike_idx
    ev.fl = type(s) == "table" and s.flip_x == true
    ev.sdl = entity.delay
  elseif entity.template_name == M.SPINE_TEMPLATE then
    -- The digit read back from the prefix (TASK-359); none: event_ok drops it.
    local s = type(entity.render) == "table" and type(entity.render.sprites) == "table"
      and entity.render.sprites[1]
    local digit = type(s) == "table" and type(s.prefix) == "string"
      and s.prefix:match("^" .. M.SPINE_TEMPLATE .. "(%d)$")
    ev.si = digit and tonumber(digit) or nil
    ev.fl = type(s) == "table" and s.flip_x == true
    ev.sdl = entity.delay
  end
  -- A bullet aimed at a barrack soldier (TASK-116): that soldier's id is
  -- this machine's own, and the game's arrow insert refuses a target id that
  -- is not in the store (all/scripts.lua:2081-2087), so the client never
  -- showed these. bh/bs name it by holder and slot, as hp events do.
  local tgt = st and st.entities and b.target_id ~= nil and st.entities[b.target_id] or nil
  if type(tgt) == "table" and type(tgt.soldier) == "table" and tgt.soldier.tower_id ~= nil
      and not tgt.hero then
    local bh, bs = barrack_slot(tgt, st)
    if bh ~= nil then
      ev.bh, ev.bs = bh, bs
      M._tally.proj_slot_sent = M._tally.proj_slot_sent + 1
    end
  end
  -- Shot by a barrack soldier (TASK-494): sid is this machine's own id, and
  -- a bullet script that reads its source threw on the client (KRO
  -- fireball.update's emit_decal takes b.source_id, all/scripts.lua:3710;
  -- decal_emit_breath_baby_ashbite.update polls that soldier, kr3
  -- game_scripts.lua:22022-22053). sh/ss name it by holder and slot.
  local src = st and st.entities and b.source_id ~= nil and st.entities[b.source_id] or nil
  if type(src) == "table" then
    local sh, ss = barrack_slot(src, st)
    if sh ~= nil then
      ev.sh, ev.ss = sh, ss
      M._tally.proj_src_sent = (M._tally.proj_src_sent or 0) + 1
    end
  end
  local smax = M.PROJ_SLOT_PREFIX[entity.template_name]   -- TASK-304
  local tmax = M.PROJ_STORE_SLOTS[entity.template_name]    -- TASK-624
  local spf, stw
  if tmax then spf, stw = M.store_slot_of(entity, tmax) end
  if spf then ev.sid = stw end
  if (smax and b.target_id == nil) or spf then
    local pf = spf or M.slot_of(entity, smax)
    if not pf or type(ev.sid) ~= "number" or #M._slot_watch >= M.SLOT_WATCH_MAX then
      M.slot_tally("slot_unsent")
      return
    end
    ev.pf = pf
    local w = {}
    for key, v in pairs(ev) do w[key] = v end
    M._slot_watch[#M._slot_watch + 1] = {e = entity, ev = w, k0 = ev.k or 0}
    M.slot_tally("slot_load_sent")
  end
  push_event(ev)
end

-- Host, at the start of each main_script pass (snapshot_hp): each watched
-- loaded bullet the last pass aimed goes as its aim (tid, to), and each one
-- that left the store unaimed (its tower sold) as its removal (rm), stamped
-- with the last tick. A bullet not yet inserted (k0 + 1) is kept.
function M.slot_watch_tick(store)
  local w = M._slot_watch
  local tick = store.tick or 0
  for i = #w, 1, -1 do
    local x = w[i]
    local e = x.e
    local b = type(e.bullet) == "table" and e.bullet or {}
    local here = store.entities[e.id] == e
    if b.target_id ~= nil or (not here and tick > x.k0 + 1) then
      table.remove(w, i)
      local ev = x.ev
      ev.k = tick - 1
      -- A number aim only (S421-1); any other goes as the removal.
      if type(b.target_id) == "number" and here and type(b.to) == "table" then
        ev.tid = b.target_id
        ev.tx, ev.ty = math.floor(b.to.x), math.floor(b.to.y)
        M.slot_tally("slot_aim_sent")
      else
        ev.rm = true
        M.slot_tally("slot_rm_sent")
      end
      push_event(ev)
    end
  end
end

--------------------------------------------------------------------------------
-- Host: HP snapshot (called from target_sync before main_script coroutines)
--
-- Captures HP BEFORE coroutines run, so healing from shaman/modifier scripts
-- (which run in main_script, before health system) is detected as an increase.
--------------------------------------------------------------------------------

function M.snapshot_hp(store)
  if not M._is_host or not M._mp_active then return end
  if not store or not store.entities then return end

  M._prev_hp = {}
  M._dead_slots = {}
  for id, entity in pairs(store.entities) do
    if entity.health and not entity.health.dead then
      M._prev_hp[id] = entity.health.hp
    elseif entity.health and not entity.hero and type(entity.soldier) == "table" then
      -- A dead soldier: revived this tick by another script? (TASK-251; one
      -- in no barrack slot is only counted, srv_unslotted)
      M._dead_slots[#M._dead_slots + 1] = entity
    end
  end
  -- A read-mode boss signal (TASK-174), at this same main_script start.
  if boss_read_start then pcall(boss_read_start, store) end
  if #M._slot_watch > 0 then pcall(M.slot_watch_tick, store) end   -- TASK-304
end

--------------------------------------------------------------------------------
-- Client: gold guard (TASK-021)
--
-- The host is the only writer of gold. It sends absolute
-- store.player_gold (host_corrections "gold" events and host_state). The
-- game's own systems would also change it on the client:
--   health        — player_gold += e.enemy.gold when an enemy dies
--   wave_spawn    — player_gold += early_wave_reward on an early wave call
--   goal_line     — player_gold += e.enemy.gold when an enemy leaks
--   tower_upgrade — player_gold -= build cost, += sell refund
-- The host runs ahead of the client, so its value (which already includes the
-- change) often lands before the client's own system runs, and the local
-- change stacks on top of it (TASK-021 round 2: sell 179 -> 341, build
-- 5 -> -65). So on the client, gold is put back to its value from before each
-- of these systems ran. tower.spent is still tracked locally, so later sell
-- refunds on the host are unaffected.
--
-- Lives (TASK-115): goal_line also takes e.enemy.lives_cost from store.lives
-- (all/systems.lua:1432). The client's enemy copy reaches the exit at a
-- different tick from the host's, so it took the life a second time after
-- host_state had already brought the host's drop, and at 1 life the client
-- lost the level alone (session 7, level 4, tick 30112). So on the client
-- goal_line's lives are put back too; lives come only from the host (stamped
-- lives corrections and host_state, host_authority.lua). The game checks
-- defeat in the level system, which runs before goal_line in every tick
-- (all/game.lua:44 and :54, in order by simulation.lua:48-74 and :117-119),
-- so a life put back at the end of goal_line is never seen by it.
--
-- Mercenary camps (TASK-112): the camp's own script charges the soldier's
-- unit.price when it makes one (all/scripts.lua:2017-2019), inside the
-- main_script system. main_script itself is not wrapped here: target_sync
-- wraps it and restores its own saved original at reset, before this file's
-- reset, which would drop a wrapper put over it or leave a stale one. In
-- every tick main_script is the only system between wave_spawn and timed
-- (all/game.lua:45-48, mod_lifecycle has no on_update, simulation.lua:72-74
-- and :117-119), so gold is read at the end of wave_spawn and put back at the
-- start of timed. Any gold change in between is a client script's own copy
-- of something the host does and reports itself.
--------------------------------------------------------------------------------

-- Systems wrapped only for the gold guard (health has its own hook below).
local GOLD_GUARD_SYSTEMS = { wave_spawn = true, goal_line = true, tower_upgrade = true,
  timed = true }
local LIVES_GUARD_SYSTEM = "goal_line"
local SCRIPT_GOLD_OPEN = "wave_spawn"   -- gold read at its end ...
local SCRIPT_GOLD_CLOSE = "timed"       -- ... and put back at its start
M._script_gold = nil                    -- client: gold at the end of wave_spawn
M._script_gold_tick = nil               -- the store.tick it was read at
M._script_gold_drops = 0                -- main_script drops this level (M.init clears)
local SCRIPT_GOLD_INFO_AT = { [1] = true, [10] = true, [100] = true, [1000] = true }

local function gold_guard_active(store)
  return not M._is_host and M._mp_active and store ~= nil
    and type(store.player_gold) == "number"
end

local function lives_guard_active(store)
  return not M._is_host and M._mp_active and store ~= nil
    and type(store.lives) == "number"
end

-- Put back the lives the client's own goal_line took this tick.
local function restore_client_lives(store, lives_before)
  local t = M._tally
  local taken = lives_before - (tonumber(store.lives) or lives_before)
  if taken ~= 0 then
    store.lives = lives_before
    t.lives_put_back = t.lives_put_back + taken
    t.lives_leaks = t.lives_leaks + 1
    log.debug("[LIVES_GUARD] put back %d lives taken by goal_line (lives stay %d) tick=%s",
      taken, lives_before, tostring(store.tick))
  end
  t.lives_last = lives_before
end

--- Lives counts for the level's [LIVES_GUARD] line, called by host_authority.
--- @param kind  string  "sent" (host: a stamped lives correction queued) or
---                      "applied" (client: a host lives correction written)
--- @param lives number  the value sent or applied
function M.note_lives(kind, lives)
  local t = M._tally
  if kind == "sent" then
    t.lives_sent = t.lives_sent + 1
  elseif kind == "applied" then
    t.lives_applied = t.lives_applied + 1
  else
    return
  end
  if type(lives) == "number" then t.lives_last = lives end
  log.debug("[LIVES_GUARD] %s host lives %s", kind, tostring(lives))
end

local function restore_client_gold(store, gold_before, source)
  local added = store.player_gold - gold_before
  if added == 0 then return end
  store.player_gold = gold_before
  M._gold_suppressed = M._gold_suppressed + added
  M._gold_suppressed_count = M._gold_suppressed_count + 1
  -- Kill rewards can come many per second, so they stay at debug level. A
  -- camp charges once per relayed buy (security S112-3): info only on this
  -- level's 1st, 10th, 100th and 1000th such drop (count cleared in M.init).
  if source == "health" then
    log.debug("[GOLD_GUARD] dropped local %+d from %s (gold stays %d)",
      added, source, gold_before)
  elseif source == "main_script" then
    local n = M._script_gold_drops + 1
    M._script_gold_drops = n
    local out = SCRIPT_GOLD_INFO_AT[n] and log.info or log.debug
    out("[GOLD_GUARD] dropped local %+d from main_script (gold stays %d) #%d",
      added, gold_before, n)
  else
    log.info("[GOLD_GUARD] dropped local %+d from %s (gold stays %d)",
      added, source, gold_before)
  end
end

local function install_gold_guards(simulation)
  if not simulation or not simulation.systems_on_update then return 0 end

  local wrapped = 0
  for _, sys in ipairs(simulation.systems_on_update) do
    if GOLD_GUARD_SYSTEMS[sys.name] and not sys._mp_gold_guard_original then
      local original = sys.on_update
      local name = sys.name
      -- Kept on the game's system object, not on M, so M.reset() doesn't lose it
      sys._mp_gold_guard_original = original
      sys.on_update = function(self, dt, ts, store)
        local guard_gold = gold_guard_active(store)
        local lives_before = nil
        if name == LIVES_GUARD_SYSTEM and lives_guard_active(store) then
          lives_before = store.lives
        end
        if not guard_gold and lives_before == nil then
          return original(self, dt, ts, store)
        end
        if guard_gold and name == SCRIPT_GOLD_CLOSE then
          if M._script_gold ~= nil and M._script_gold_tick == store.tick then
            restore_client_gold(store, M._script_gold, "main_script")
          end
          M._script_gold, M._script_gold_tick = nil, nil
        end
        local gold_before = store.player_gold
        original(self, dt, ts, store)
        if guard_gold then restore_client_gold(store, gold_before, name) end
        if lives_before ~= nil then restore_client_lives(store, lives_before) end
        if guard_gold and name == SCRIPT_GOLD_OPEN then
          M._script_gold, M._script_gold_tick = store.player_gold, store.tick
        end
      end
      wrapped = wrapped + 1
    end
  end
  return wrapped
end

-- Client (TASK-239): the copy-kill bracket opens at the start of the level
-- system, the first in the tick (all/game.lua:43-62), so the level script's
-- own kills are inside it. Original kept on the game's system object.
local COPY_KILL_OPEN_SYSTEM = "level"

local function install_copy_kill_open(simulation)
  if not simulation or not simulation.systems_on_update then return false end
  for _, sys in ipairs(simulation.systems_on_update) do
    if sys.name == COPY_KILL_OPEN_SYSTEM then
      if sys._mp_copy_kill_original then return true end
      local original = sys.on_update
      sys._mp_copy_kill_original = original
      sys.on_update = function(self, dt, ts, store)
        pcall(M.copy_kill_open, store)
        pcall(M.bm_before_scripts, store)   -- Frontiers boss teleports (TASK-275)
        return original(self, dt, ts, store)
      end
      return true
    end
  end
  return false
end

local function remove_copy_kill_open(simulation)
  if not simulation or not simulation.systems_on_update then return end
  for _, sys in ipairs(simulation.systems_on_update) do
    if sys._mp_copy_kill_original then
      sys.on_update = sys._mp_copy_kill_original
      sys._mp_copy_kill_original = nil
    end
  end
end

local function remove_gold_guards(simulation)
  if not simulation or not simulation.systems_on_update then return end

  for _, sys in ipairs(simulation.systems_on_update) do
    if sys._mp_gold_guard_original then
      sys.on_update = sys._mp_gold_guard_original
      sys._mp_gold_guard_original = nil
    end
  end
end

--------------------------------------------------------------------------------
-- Client: death tick sync (TASK-026)
--
-- The game removes a dead entity when store.tick_ts > delete_after, and
-- delete_after = death_ts + dead_lifetime is set in the health pass where it
-- first sees hp <= 0 (decompiled all/systems.lua:1068-1072, removal :1109).
-- So the removal tick is the death tick plus a fixed lifetime, and the dead
-- body stays where the enemy stood on its death tick.
--
-- The host runs a few ticks ahead of the client. Every host death writer used
-- to land on arrival, i.e. at an earlier client tick than the host's death:
--   - combat_events dmg (hp=0) / die      (this file, ~30 Hz)
--   - host_corrections kill               (host_authority.apply_corrections)
--   - host_state d=true                   (command_exec host_state, 150 ms)
-- The client enemy then died at a different tick: its body lay up to a few px
-- behind the host's (one 8 px cell off in the hash) and was removed earlier
-- (TASK-022 / TASK-021 breakdowns, all hp=dead goblins).
--
-- Now each hp event carries k = host store.tick of the health pass that made
-- it. The client holds it and applies it at the start of its own health pass
-- of tick k, so the game's own death pipeline marks the enemy dead at the
-- same tick, at the same spot, with the same delete_after. An enemy whose HP
-- some other writer drops to <= 0 before its host death tick gets its last
-- live HP back until that tick (HP only, never entity.dead, no position).
-- If the client is already past k (late), the enemy dies at once and its
-- death_ts/delete_after are set to the host's, so removal is on the host's
-- tick.
--------------------------------------------------------------------------------

-- Trust window for a host tick stamp k, relative to the client tick `now`:
--   now - K_WINDOW_BEHIND <= k <= min(host_seen, now + K_ABS_AHEAD) + K_HOST_MARGIN
-- host_seen is the newest host tick the client has been told about (the
-- `ht` of combat_events batches, host_spawns ticks). Over Steam the host can
-- lead by hundreds of ticks (TASK-034 vm run: 300 at tick 2700, growing;
-- TASK-035), so the ahead side follows the host's real lead instead of a
-- fixed distance from the client tick. K_ABS_AHEAD is the sanity cap: no
-- stamp, and no host_seen, is trusted further ahead than that.
M.K_WINDOW_BEHIND = 900         -- client up to 30 s ahead of the host
M.K_ABS_AHEAD = 9000            -- host lead up to 5 min is held to its tick
M.K_HOST_MARGIN = 60            -- kill corrections can arrive before the batch that raises host_seen
M.MAX_HELD_HP_EVENTS = 8192     -- held host hp events; when full, new ones apply on arrival
-- Of those, held anim/proj events (TASK-235): when full, played on arrival,
-- so hp events always keep the other half.
M.MAX_HELD_VIS_EVENTS = 4096
M.MAX_DEATH_TICKS = 512         -- pending host death ticks at once (S-1 cap)
-- A death note is dropped once its tick has passed by NOTE_GRACE with no
-- such entity here (host-local ids, e.g. barracks soldiers), and in any
-- case once it is older than the widest trusted lead plus 30 s.
M.DEATH_NOTE_GRACE = 30
M.DEATH_NOTE_MAX_AGE = M.K_ABS_AHEAD + M.K_HOST_MARGIN + 900
M.DEATH_WAIT_MAX_TICKS = 90     -- early hp<=0 with no host death tick: dies after 3 s
M.DEATH_STATS_EVERY = 300       -- stats line every N client ticks (10 s)
M.LATE_DEATH_LOG_MAX = 10      -- [DEATH_TICK] late death info lines per level (TASK-251)
M.BAD_EVENT_LOG_MAX = 3         -- bad host hp values logged per level
M._bad_events = 0               -- anim/proj events dropped for a bad field (per level)

M._held_hp = {}       -- [due tick] = {events in arrival order}; host dmg/heal/die not yet due
M._held_n = 0         -- events in _held_hp
M._released_upto = nil -- last client tick whose bucket was released
M._host_seen = nil    -- newest trusted host tick seen this level
M._death_tick = {}    -- [id] = host tick of death (from die, dmg hp<=0, kill)
M._death_noted = {}   -- [id] = client tick the host death tick was noted (age purge)
M._death_tick_n = 0   -- entries in _death_tick
M._live_hp = {}       -- [id] = last hp > 0 seen at the start of a client health pass
M._gate_since = {}    -- [id] = client tick an early hp<=0 was first held
M._death_stats = nil
M._death_stats_next = 0
M._death_sync_errors = 0

local function new_death_stats()
  return {on_time = 0, late = 0, early = 0, max_late = 0, held_alive = 0,
    fallback = 0, overflow = 0, held_max = 0, aligned = 0, rejected = 0, bad = 0,
    on_arrival = 0, max_lead = 0, soldier_hp = 0, soldier_deaths = 0, soldier_skipped = 0}
end
M._death_stats = new_death_stats()

-- Host anim/proj timing on the client (TASK-235): on_time = played in the
-- client's pass of its host tick k, late = k already passed on arrival
-- (played then), early = played before k (no hook, untrusted k, full hold).
local function new_vis_counts()
  return {on_time = 0, late = 0, max_late = 0, early = 0, unstamped = 0}
end
local function new_vis_stats()
  return {anim = new_vis_counts(), proj = new_vis_counts(), held_max = 0,
    overflow = 0, rejected = 0}
end
M._vis_stats = new_vis_stats()
M._held_vis_n = 0     -- anim/proj events in _held_hp (also counted in _held_n)
M._held_roll_n = 0    -- tpm/srv events in _held_hp (also counted in _held_n, S251-3)

local function death_sync_active(store)
  return not M._is_host and M._mp_active and M._health_system_hooked
    and store ~= nil and store.entities ~= nil
end

--------------------------------------------------------------------------------
-- Client copies never kill host enemies (TASK-239)
--
-- Scripts on the client write hp <= 0 on host copies on their own: the
-- copy's own script (Origins boomshroom on its blocker, banshee kamikaze,
-- zealot after its summon) and the level script (L11 kills idle zealots
-- through table.filter on store.entities). Each tick the client notes the
-- hp of every live host copy at the start of its level system and, after
-- its main_script pass, puts back the hp of any copy taken to <= 0 there
-- that the host has not killed (_mp_host_dead): only host events and host
-- corrections kill a copy, and they apply between ticks or in the health
-- pass, never inside this bracket. The death gate stays as the safety net.
--------------------------------------------------------------------------------
M.COPY_KILL_LOG_MAX = 5       -- [COPY_KILL] info lines per level, then debug
M.HELD_ALIVE_LOG_MAX = 5      -- [DEATH_TICK] held alive info lines per level
M._copy_snap = {}             -- {e, hp} of live host copies at the bracket's open
M._copy_snap_tick = nil       -- store.tick of that open
M._copy_kill_n = 0            -- muted writes this level
M._copy_kill_by = {}          -- [template] = muted writes
M._copy_kill_log_n = 0
M._held_alive_log_n = 0
M._late_death_log_n = 0       -- [DEATH_TICK] late death lines (TASK-251)

-- Client, start of the level system (or of main_script when the level
-- wrapper is missing): note the hp of every live host copy.
function M.copy_kill_open(store)
  if not death_sync_active(store) then return end
  if M._copy_snap_tick == store.tick and #M._copy_snap > 0 then return end
  local snap = {}
  for _, e in pairs(store.entities) do
    local h = e.enemy and e._host_spawned and not e._mp_host_dead and e.health
    if type(h) == "table" and not h.dead and type(h.hp) == "number" and h.hp > 0 then
      snap[#snap + 1] = {e = e, hp = h.hp}
    end
  end
  M._copy_snap, M._copy_snap_tick = snap, store.tick
end

-- Client, end of the main_script pass: put back hp a client script took to
-- <= 0 on a host copy since copy_kill_open in the same tick.
function M.copy_kill_close(store)
  if not death_sync_active(store) then return end
  local snap = M._copy_snap
  M._copy_snap = {}
  local now = store.tick
  if M._copy_snap_tick ~= now then return end
  for i = 1, #snap do
    local e, hp = snap[i].e, snap[i].hp
    local h = e.health
    if type(h) == "table" and not h.dead and not e._mp_host_dead
        and type(h.hp) == "number" and not (h.hp > 0) then
      local was = h.hp
      h.hp = hp
      -- Fallback (S239-1): the death gate's wait starts at the first muted
      -- write, so with no host death tick DEATH_WAIT_MAX_TICKS later the
      -- gate lets the copy die, a one-shot writer's too.
      M._gate_since[e.id] = M._gate_since[e.id] or now
      local tn = tostring(e.template_name)
      M._copy_kill_n = M._copy_kill_n + 1
      M._copy_kill_by[tn] = (M._copy_kill_by[tn] or 0) + 1
      M._copy_kill_log_n = M._copy_kill_log_n + 1
      local out = M._copy_kill_log_n <= M.COPY_KILL_LOG_MAX and log.info or log.debug
      out("[COPY_KILL] muted a client-side kill of host copy id=%s %s (hp %s -> %s) "
        .. "at tick %s", tostring(e.id), tn, tostring(hp), tostring(was), tostring(store.tick))
    end
  end
end

-- The level's muted count, by template (every DEATH_STATS_EVERY ticks and
-- at level entry).
local function log_copy_kills(what)
  if M._copy_kill_n == 0 then return end
  local names = {}
  for tn in pairs(M._copy_kill_by) do names[#names + 1] = tn end
  table.sort(names)
  local parts = {}
  for i, tn in ipairs(names) do parts[i] = tn .. "=" .. M._copy_kill_by[tn] end
  log.info("[COPY_KILL] %s muted=%d (%s)", what, M._copy_kill_n, table.concat(parts, " "))
end

local function death_sync_error(where, err)
  M._death_sync_errors = M._death_sync_errors + 1
  if M._death_sync_errors <= 3 then
    log.error("[DEATH_TICK] %s health failed: %s", where, tostring(err))
  end
end

-- Finite number (rejects nil, strings, NaN and +-inf).
local function finite_number(v)
  return type(v) == "number" and v == v and v > -math.huge and v < math.huge
end

-- Client: the host says it has reached tick `ht`. Must be a finite number
-- >= 0 (NaN and +-inf are ignored); trusted only up to now + K_ABS_AHEAD
-- (clamped there, so the window never exceeds the sanity cap).
local function note_host_tick(ht, now)
  if not finite_number(ht) or ht < 0 then return end
  if ht > now + M.K_ABS_AHEAD then ht = now + M.K_ABS_AHEAD end
  if M._host_seen == nil or ht > M._host_seen then
    M._host_seen = ht
    local lead = ht - now
    local st = M._death_stats
    if lead > st.max_lead then st.max_lead = lead end
  end
end

-- A host tick stamp is trusted only inside the window described above.
local function k_in_window(k, now)
  -- Whole ticks only: the release loop walks whole ticks, so a fractional
  -- bucket would never be released (security R3-1). NaN fails here too.
  if type(k) ~= "number" or k ~= math.floor(k) then return false end
  local seen = M._host_seen
  if seen == nil or seen < now then seen = now end
  local cap = now + M.K_ABS_AHEAD
  if seen > cap then seen = cap end
  return k >= now - M.K_WINDOW_BEHIND and k <= seen + M.K_HOST_MARGIN
end

local function forget_death(id)
  if M._death_tick[id] ~= nil then
    M._death_tick[id] = nil
    M._death_tick_n = M._death_tick_n - 1
  end
  M._death_noted[id] = nil
end

-- Returns false if the map is full and the id is new (caller applies on arrival).
local function note_host_death(id, tick, now)
  local prev = M._death_tick[id]
  if prev == nil then
    if M._death_tick_n >= M.MAX_DEATH_TICKS then return false end
    M._death_tick_n = M._death_tick_n + 1
    M._death_tick[id] = tick
    M._death_noted[id] = now
  elseif tick < prev then
    M._death_tick[id] = tick
  end
  return true
end

-- Target of an hp event: by host id, or for a barrack soldier (bh/bs,
-- TASK-064) this side's live soldier in that slot. A slot with no live
-- soldier here (not spawned yet, dead, already a new one being let out of
-- the door) is skipped and counted.
local function hp_event_target(ev, store)
  if not is_slot_event(ev) then
    local id = ev.t == "die" and ev.eid or ev.tid
    local e = store.entities[id]
    -- S478-2/S487-1 (TASK-487 r2): an honest host id passes 99999 in long
    -- levels, where client-local ids live too, so one past it is taken only
    -- when this side's entity there is a host copy (M.host_copy_at, TASK-490).
    if e ~= nil and type(id) == "number" and M.host_copy_at(store, id) == nil then
      local n = (M._tally.hp_local_refused or 0) + 1
      M._tally.hp_local_refused = n
      local out = n == 1 and log.info or log.debug
      out("[DEATH_TICK] %s for id=%d refused: not a host copy here (refused=%d)",
        tostring(ev.t), id, n)
      return nil
    end
    return e
  end
  local s = find_slot_soldier(store, ev.bh, ev.bs)
  local st = M._death_stats
  if s then
    st.soldier_hp = st.soldier_hp + 1
  else
    st.soldier_skipped = st.soldier_skipped + 1
    -- Named at info, a few a level (TASK-262: the templar count gap).
    local out = st.soldier_skipped <= M.SOLDIER_SKIP_LOG_MAX and log.info or log.debug
    out("[SOLDIER_SYNC] %s for h:%s:%s skipped: no live soldier in that slot "
      .. "(host tick %s, now %s)", tostring(ev.t), tostring(ev.bh), tostring(ev.bs),
      type(ev.k) == "number" and ev.k or type(ev.k), tostring(store.tick))   -- S262R-1
  end
  return s
end

-- Client: one death line and count for a barrack soldier the host killed,
-- whether by a dmg to hp <= 0 or a die (TASK-097); the caller makes sure a
-- death is noted once.
local function soldier_died_here(ev, entity, store)
  local st = M._death_stats
  st.soldier_deaths = st.soldier_deaths + 1
  local t = M._tally
  local tmpl = tostring(entity.template_name)
  t.deaths = t.deaths + 1
  t.death_by[tmpl] = (t.death_by[tmpl] or 0) + 1
  soldier_log("[SOLDIER_SYNC] client soldier died h:%s:%s %s tick=%s host_tick=%s",
    tostring(ev.bh), tostring(ev.bs), tostring(entity.template_name),
    tostring(store.tick), type(ev.k) == "number" and tostring(ev.k) or "none")
end

--------------------------------------------------------------------------------
-- Barrack soldier revive (TASK-245)
--
-- Origins' barrack upgrade barrack_el_cheat_death (kr3/upgrades.lua) clears
-- revive.disabled on soldier_barrack_1-3, soldier_blade, soldier_forest and
-- soldier_drow (chance 0.1, health_recover 1, no revive animation). A dead
-- soldier's script calls SU.y_soldier_revive on its next pass (all/scripts.lua:
-- 1337; kr3/game_scripts.lua blade, forest and drow updates), which rolls
-- math.random() < revive.chance and on a hit sets dead = false and hp to
-- hp_max (all/script_utils.lua y_soldier_revive). Both sides rolled their own.
-- A client hit with a host miss left a soldier alive here that the host had
-- lost (the host sends nothing for its corpse), and it went on blocking
-- enemies, so the two sides fought different battles; a host hit with a
-- client miss sent the revived soldier's hp events to a dead slot here
-- (soldier_skipped). TASK-243 KRO L11 run: h:13:1-3 dead on the host, 50 here.
-- Host: after its own roll, for a barrack soldier with revive on, `rev`
-- {bh, bs, ok, k = the tick of the roll}. Client: never rolls. Its dead
-- soldier waits (yields) in y_soldier_revive for the host's verdict on its
-- slot made after its host death tick, then revives through the game's own
-- code (its roll made to pass) or dies; with no verdict after
-- REVIVE_WAIT_MAX_TICKS it dies, as the game's 9 in 10 do.
--------------------------------------------------------------------------------

M.REVIVE_FORCE_CHANCE = 2      -- math.random() < 2: the game's own roll always passes

local function revive_key(bh, bs)
  return tostring(bh) .. ":" .. tostring(bs)
end

-- The script_utils table the game's scripts call through (`local SU =
-- require("script_utils")`, all/scripts.lua:15).
local function scripts_su()
  return package.loaded["script_utils"] or package.loaded["all.script_utils"]
end

-- A barrack soldier whose revive is on: the game's own first check.
local function revive_on(this)
  return type(this) == "table" and not this.hero and type(this.soldier) == "table"
    and this.soldier.tower_id ~= nil and type(this.revive) == "table"
    and not this.revive.disabled and type(this.health) == "table"
end

-- Host: the `rev` verdict for slot bh/bs, rolled at tick k (once a roll).
function M.host_rev_verdict(this, bh, bs, ok, k)
  this._mp_rev_sent = k
  push_event({t = "rev", bh = bh, bs = bs, ok = ok, k = k})
  local t = M._tally
  if ok then
    t.rev_sent_yes = t.rev_sent_yes + 1
    soldier_log("[SOLDIER_SYNC] host soldier revived h:%s:%s %s tick=%s", tostring(bh),
      tostring(bs), tostring(this.template_name), tostring(k))
  else
    t.rev_sent_no = t.rev_sent_no + 1
  end
end

-- A yes with a revive animation (the Frontiers templar's holy grail,
-- revive.animation, hit_time fts(10)) returns from the game's only after
-- it (all/script_utils.lua:1009-1032); its verdict goes from
-- HR.capture_slot_revives at the end of tick k instead (TASK-262: sent
-- after the animation, the client's revive started that much late and the
-- host's soldier died again before it).
local function host_revive(orig, store, this)
  local bh, bs = barrack_slot(this, store)
  local k = store.tick
  -- Before the game's: it sets dead = false at k and yields before it
  -- returns, and HR.capture_slot_revives looks at k (not a priest revive).
  this._mp_rev_tick = k
  this._mp_rev_sent = nil
  local ok = orig(store, this)
  if bh ~= nil and type(k) == "number" and this._mp_rev_sent ~= k then
    M.host_rev_verdict(this, bh, bs, ok == true, k)
  end
  return ok
end

-- Drop the first n verdicts of a slot's list.
local function drop_revive_head(key, list, n)
  if n <= 0 then return end
  for _ = 1, n do table.remove(list, 1) end   -- at most MAX_REVIVE_PER_SLOT
  M._revive_verdicts_n = M._revive_verdicts_n - n
  if #list == 0 then M._revive_verdicts[key] = nil end
end

-- The host's first verdict on slot `key` after host tick `after`, or nil.
-- Taken: it and every older one go (none is for a later death).
local function take_revive_verdict(key, after)
  local list = M._revive_verdicts[key]
  if list == nil then return nil end
  for i, v in ipairs(list) do
    if v.k > after then
      drop_revive_head(key, list, i)
      return v
    end
  end
  drop_revive_head(key, list, #list)
  return nil
end

local function client_revive(orig, store, this)
  local bh, bs = barrack_slot(this, store)
  if bh == nil then return false end
  local t = M._tally
  local start = store.tick or 0
  local after = this._mp_host_death_k
  if type(after) ~= "number" then after = start - M.REVIVE_WAIT_MAX_TICKS end
  local key = revive_key(bh, bs)
  local v = take_revive_verdict(key, after)
  while not v do
    if (store.tick or 0) - start >= M.REVIVE_WAIT_MAX_TICKS or this.pending_removal then
      t.rev_no_verdict = t.rev_no_verdict + 1
      log.debug("[SOLDIER_SYNC] no revive verdict for h:%s:%s after %d ticks, it dies",
        tostring(bh), tostring(bs), (store.tick or 0) - start)
      return false
    end
    coroutine.yield()
    v = take_revive_verdict(key, after)
  end
  local waited = (store.tick or 0) - start
  if waited > t.rev_wait_max then t.rev_wait_max = waited end
  if not v.ok then
    t.rev_died = t.rev_died + 1
    return false
  end
  local r = this.revive
  local chance = r.chance
  r.chance = M.REVIVE_FORCE_CHANCE
  -- Alive from the game's first step (dead = false, all/script_utils.lua:988),
  -- so a host death inside its revive animation is a new one: counted, its k
  -- kept (TASK-262, the templar SOLDIER_SYNC gap).
  local was_dead, was_k = this._mp_host_dead, this._mp_host_death_k
  this._mp_host_dead, this._mp_host_death_k = nil, nil
  local ok = orig(store, this)
  r.chance = chance
  if ok then
    t.rev_yes = t.rev_yes + 1
    soldier_log("[SOLDIER_SYNC] client soldier revived h:%s:%s %s tick=%s host_tick=%s",
      tostring(bh), tostring(bs), tostring(this.template_name), tostring(store.tick),
      tostring(v.k))
    -- The host killed it in the animation: neither the revive's hp nor the
    -- regen after it (all/scripts.lua:1336, 1431) may keep it alive here.
    if this._mp_host_dead and type(this.health) == "table" then
      this.health.hp = -9999
    end
  else
    -- The game's other checks refused it here (stunned, disintegrated),
    -- before it was alive: the flags stand as they were.
    if not this._mp_host_dead then
      this._mp_host_dead, this._mp_host_death_k = was_dead, was_k
    end
    t.rev_refused = t.rev_refused + 1
  end
  return ok
end

-- Client, map full (S245-2): drop every verdict REVIVE_STALE_TICKS or more
-- behind this client's tick (its death has rolled here and its wait is
-- over), at most once a client tick, so junk slots go as the client passes
-- their k.
local function purge_stale_verdicts(now)
  if M._revive_purge_tick == now then return end
  M._revive_purge_tick = now
  local keys = {}
  for key in pairs(M._revive_verdicts) do keys[#keys + 1] = key end
  for _, key in ipairs(keys) do
    local list = M._revive_verdicts[key]
    local n = 0
    while n < #list and list[n + 1].k <= now - M.REVIVE_STALE_TICKS do n = n + 1 end
    drop_revive_head(key, list, n)
  end
end

-- Client: keep a host verdict in its list (a barrack slot, or a hero), in k
-- order (fields checked in event_ok); k inside the trust window, a repeat of
-- a k replaces it, and a full list or map drops the new one.
local function keep_revive_verdict(key, ev, store)
  local t = M._tally
  local now = store.tick or 0
  if not k_in_window(ev.k, now) then
    t.rev_rejected = t.rev_rejected + 1
    return
  end
  if M._revive_verdicts_n >= M.MAX_REVIVE_VERDICTS then purge_stale_verdicts(now) end
  local list = M._revive_verdicts[key] or {}
  local at = #list + 1
  for i, v in ipairs(list) do
    if v.k == ev.k then
      v.ok = ev.ok
      t.rev_verdicts = t.rev_verdicts + 1
      return
    elseif v.k > ev.k then
      at = i
      break
    end
  end
  if #list >= M.MAX_REVIVE_PER_SLOT or M._revive_verdicts_n >= M.MAX_REVIVE_VERDICTS then
    t.rev_overflow = t.rev_overflow + 1
    return
  end
  table.insert(list, at, {k = ev.k, ok = ev.ok})
  M._revive_verdicts[key] = list
  M._revive_verdicts_n = M._revive_verdicts_n + 1
  t.rev_verdicts = t.rev_verdicts + 1
end

local function apply_revive_verdict(ev, store)
  keep_revive_verdict(revive_key(ev.bh, ev.bs), ev, store)
end

--------------------------------------------------------------------------------
-- Revives outside SU.y_soldier_revive (TASK-251 gap 2)
--
-- Lilith (Origins hero_lilith.update, kr3/game_scripts.lua:7284-7318) rolls
-- her own revive inline at the top of her loop once dead: chance_pass from
-- math.random(), then `not revive.disabled and ... and chance_pass` revives
-- her (dead = false, hp = hp_max) or SU.y_hero_death_and_respawn runs. Each
-- side rolled its own. Host: the roll's outcome goes as `hrv` {tn, ok, k}:
-- no when her y_hero_death_and_respawn starts, yes when her script took her
-- from dead to alive without it (target_sync calls hero_revive_after).
-- Client: her copy's script is not resumed while she is dead and no verdict
-- after her death is here (at most REVIVE_WAIT_MAX_TICKS, then no); with
-- one, the game's own roll is made to pass (yes) or revive.disabled is set
-- (no) until the roll is done, and put back after. Verdicts are kept as the
-- barrack ones (TASK-245), under "hero:<template>".
-- The Frontiers priest's holy light (kr2/game_scripts.lua:13982-14035)
-- revives dead soldiers it finds with table.filter on its own rolls. Client:
-- the priest copy's revive_chance is 0 before each resume (level_up sets it,
-- :13811), and its holy light's clock is held (a.ts = tick_ts, TASK-573): the
-- cast (:13967, cooldown only) never starts on the copy, which shows the
-- host's as [HERO_ANIM]. The host's heals come as heal events (soldiers by
-- slot, M.snapshot_hp before main_script) and hero host_buffs (host_authority
-- HOST_ONLY_HERO_MODIFIERS).
-- Host: a barrack soldier dead at the start of main_script and
-- alive after the health pass, not through SU.y_soldier_revive, goes as
-- `srv` {bh, bs, hp, k}; the client makes the priest's writes (:14022-14035)
-- on its own corpse in that slot in its health pass of tick k.
--------------------------------------------------------------------------------

local HR = {}   -- this section's helpers (the chunk's 200-local limit)

-- Queue a client copy of host data through host_authority, which drops it
-- while its insert hook is off (Security L-9, TASK-053). Without that module
-- (stubs) the old queues. True when queued.
function HR.queue_host_copy(simulation, e)
  local ha = package.loaded["mod.net.host_authority"]
  if type(ha) == "table" and type(ha.queue_host_entity) == "function" then
    return ha.queue_host_entity(simulation, e)
  elseif type(ha) == "table" and type(ha._original_queue_insert) == "function" then
    ha._original_queue_insert(simulation, e)
  else
    simulation:queue_insert_entity(e)
  end
  return true
end

-- Frontiers boss visuals (TASK-275): net/boss_mirror.lua, state on M._bm.
function HR.bm()
  return package.loaded["mod.net.boss_mirror"] or require("mod.net.boss_mirror")
end

-- Host modifiers and hero visuals the client shows (TASK-275):
-- net/visual_mirror.lua, state on M._vm.
function HR.vm()
  return package.loaded["mod.net.visual_mirror"] or require("mod.net.visual_mirror")
end

-- A boss's power seal for every player (TASK-299): net/power_seal.lua.
function HR.ps()
  return package.loaded["mod.net.power_seal"] or require("mod.net.power_seal")
end

M.HERO_REVIVE = { hero_lilith = true }     -- inline revive roll in the hero's own script
M.CLIENT_NO_REVIVE = { hero_priest = 1 }   -- timed_attacks.list index: revive_chance, clock held
M.MAX_REVIVE_HP = 100000                   -- sanity bound for a host srv hp

M._dead_slots = {}   -- host: barrack soldiers dead at this main_script start

function HR.tally_count(field)
  local t = M._tally
  t[field] = (t[field] or 0) + 1
end

function HR.hero_key(tn)
  return "hero:" .. tostring(tn)
end

-- Host: a listed hero's revive outcome.
function HR.send_hero_verdict(e, store, ok)
  local k = store.tick
  if type(k) ~= "number" then return end
  push_event({t = "hrv", tn = e.template_name, ok = ok, k = k})
  HR.tally_count(ok and "hrv_sent_yes" or "hrv_sent_no")
  soldier_log("[HERO_REVIVE] host %s %s at tick %d", tostring(e.template_name),
    ok and "revived" or "dies", k)
end

-- Client: make the game's own roll give the host's outcome until it is done.
function HR.hero_force(e, ok)
  local r = e.revive
  e._mp_hrv_force = {chance = r.chance, chance_base = r.chance_base, disabled = r.disabled}
  if ok then
    r.chance_base = nil
    r.chance = M.REVIVE_FORCE_CHANCE
    r.disabled = nil
  else
    r.disabled = true
  end
end

function HR.hero_restore(e)
  local f = e._mp_hrv_force
  if not f then return end
  local r = e.revive
  r.chance, r.chance_base, r.disabled = f.chance, f.chance_base, f.disabled
  e._mp_hrv_force = nil
end

-- Called by target_sync before it resumes a hero's script. Returns true to
-- skip the resume this pass (client: dead, waiting for the host's roll).
function M.hero_revive_before(e, store)
  if M._is_host or not M._mp_active then return false end
  local zero = M.CLIENT_NO_REVIVE[e.template_name]
  if zero then
    local list = type(e.timed_attacks) == "table" and e.timed_attacks.list
    local a = type(list) == "table" and list[zero] or nil
    if type(a) == "table" and a.revive_chance ~= nil then a.revive_chance = 0 end
    if type(a) == "table" and type(store.tick_ts) == "number" then a.ts = store.tick_ts end
  end
  if not M.HERO_REVIVE[e.template_name] or type(e.revive) ~= "table"
      or type(e.health) ~= "table" then
    return false
  end
  local now = store.tick or 0
  if not e.health.dead then
    if e._mp_hrv_force then
      HR.hero_restore(e)
      soldier_log("[HERO_REVIVE] client %s revived at tick %d", tostring(e.template_name), now)
    end
    e._mp_hrv_since, e._mp_hrv_done = nil, nil
    return false
  end
  if e._mp_hrv_done or e._mp_hrv_force then return false end
  local since = e._mp_hrv_since or now
  e._mp_hrv_since = since
  local v = take_revive_verdict(HR.hero_key(e.template_name), since - M.REVIVE_WAIT_MAX_TICKS)
  if not v then
    if now - since < M.REVIVE_WAIT_MAX_TICKS then return true end
    HR.tally_count("hrv_no_verdict")
    HR.hero_force(e, false)
    return false
  end
  local waited = now - since
  local t = M._tally
  if waited > (t.hrv_wait_max or 0) then t.hrv_wait_max = waited end
  HR.tally_count(v.ok and "hrv_yes" or "hrv_no")
  HR.hero_force(e, v.ok)
  return false
end

-- Called by target_sync after it resumed a hero that was dead (host only).
function M.hero_revive_after(e, store)
  if not M._is_host or not M._mp_active or not M.HERO_REVIVE[e.template_name]
      or type(e.health) ~= "table" or e.health.dead then
    return
  end
  if e._mp_hrv_respawn then
    e._mp_hrv_respawn = nil   -- the end of its respawn, not a revive
  else
    HR.send_hero_verdict(e, store, true)
  end
end

-- SU.y_hero_death_and_respawn for a listed hero: its roll said no.
function HR.hero_respawn_starts(this, store)
  if not M._mp_active or type(this) ~= "table" or not M.HERO_REVIVE[this.template_name]
      or type(store) ~= "table" then
    return
  end
  if M._is_host then
    this._mp_hrv_respawn = true
    HR.send_hero_verdict(this, store, false)
  else
    HR.hero_restore(this)
    this._mp_hrv_done = true
  end
end

-- Client: keep a host hero verdict (fields checked in event_ok).
function HR.apply_hero_verdict(ev, store)
  keep_revive_verdict(HR.hero_key(ev.tn), ev, store)
end

-- Host, after the health pass: those alive again, not by SU.y_soldier_revive
-- (its own `rev` went this tick, or goes now: a yes still in its revive
-- animation, TASK-262).
function HR.capture_slot_revives(store)
  local list = M._dead_slots
  M._dead_slots = {}
  local k = store.tick
  if type(k) ~= "number" then return end
  for _, e in ipairs(list) do
    local h = e.health
    if type(h) == "table" and not h.dead and e._mp_rev_tick == k and e._mp_rev_sent ~= k
        and store.entities[e.id] == e then
      local bh, bs = barrack_slot(e, store)
      if bh ~= nil then M.host_rev_verdict(e, bh, bs, true, k) end
    elseif type(h) == "table" and not h.dead and finite_number(h.hp) and h.hp > 0
        and store.entities[e.id] == e and e._mp_rev_tick ~= k then
      local bh, bs = barrack_slot(e, store)
      if bh == nil then
        -- No identity across machines (client-local id): host only, counted.
        HR.tally_count("srv_unslotted")
        soldier_log("[SOLDIER_SYNC] host soldier revived, no barrack slot (host only) %s tick=%d",
          tostring(e.template_name), k)
      else
        push_event({t = "srv", bh = bh, bs = bs, hp = h.hp, k = k})
        HR.tally_count("srv_sent")
        soldier_log("[SOLDIER_SYNC] host soldier revived (not its own roll) h:%s:%s %s tick=%d",
          tostring(bh), tostring(bs), tostring(e.template_name), k)
      end
    end
  end
end

-- Client: this side's barracks by holder, built once a tick (S251-3: a
-- bucket of srv scans store.entities once, not once an event).
function HR.barrack_map(store)
  if M._srv_map_tick ~= store.tick or M._srv_map_store ~= store or not M._srv_map then
    local map = {}
    for _, t in pairs(store.entities) do
      if t.tower and t.tower.holder_id ~= nil and t.barrack and not t.pending_removal then
        map[t.tower.holder_id] = t
      end
    end
    M._srv_map, M._srv_map_tick, M._srv_map_store = map, store.tick, store
  end
  return M._srv_map
end

-- Client: this side's dead soldier still in slot bs of holder bh, or nil.
function HR.find_slot_corpse(store, bh, bs)
  local t = HR.barrack_map(store)[bh]
  if not t or t.pending_removal or store.entities[t.id] ~= t then return nil end
  local soldiers = t.barrack.soldiers
  local s = type(soldiers) == "table" and soldiers[bs] or nil
  if type(s) == "table" and not s.hero and type(s.soldier) == "table"
      and (s.soldier.tower_id == t.id or s.soldier.tower_id == t)   -- kr3 :1406
      and type(s.health) == "table" and s.health.dead
      and not s.pending_removal and s.id ~= nil and store.entities[s.id] == s then
    return s
  end
  return nil
end

-- Client: the priest's writes (kr2/game_scripts.lua:14022-14035) on the
-- corpse in that slot; held to tick k (t), or on arrival (t nil).
function M.apply_srv(ev, store, t)
  if t ~= nil then HR.tally_count(t == ev.k and "srv_on_time" or "srv_late") end
  local s = HR.find_slot_corpse(store, ev.bh, ev.bs)
  if not s then
    HR.tally_count("srv_no_soldier")
    return
  end
  local h = s.health
  h.dead = false
  h.hp = math.min(ev.hp, h.hp_max or ev.hp)
  if type(s.health_bar) == "table" then s.health_bar.hidden = nil end
  if type(s.ui) == "table" then s.ui.can_select = true end
  if type(s.unit) == "table" and s.unit.hide_during_death then
    s.unit.hide_during_death = nil
    local U = package.loaded["utils"] or package.loaded["all.utils"]
    if type(U) == "table" and type(U.sprites_show) == "function" then U.sprites_show(s) end
  end
  if type(s.main_script) == "table" then s.main_script.runs = 1 end
  s._mp_host_dead, s._mp_host_death_k = nil, nil
  HR.tally_count("srv_applied")
  soldier_log("[SOLDIER_SYNC] client soldier revived (host) h:%s:%s %s tick=%s host_tick=%d",
    tostring(ev.bh), tostring(ev.bs), tostring(s.template_name), tostring(store.tick), ev.k)
end

-- Client: hold an srv to the health pass of tick k (release_bucket), or
-- apply it now: k reached, no health hook, outside the trust window, or a
-- full hold.
function HR.hold_srv(ev, store)
  local now = store.tick or 0
  if ev.k <= now then
    HR.tally_count("srv_late")
    return false
  end
  if not death_sync_active(store) or not k_in_window(ev.k, now)
      or M._held_n >= M.MAX_HELD_HP_EVENTS or M._held_roll_n >= M.MAX_HELD_ROLLS then
    HR.tally_count("srv_early")
    return false
  end
  local held = M.held_copy(ev)   -- TASK-364
  if not held then
    M.held_bad(ev)
    return false
  end
  if M._released_upto == nil then M._released_upto = now end
  local due = ev.k
  if due <= M._released_upto then due = M._released_upto + 1 end
  local bucket = M._held_hp[due]
  if not bucket then
    bucket = {}
    M._held_hp[due] = bucket
  end
  bucket[#bucket + 1] = held
  M._held_n = M._held_n + 1
  M._held_roll_n = M._held_roll_n + 1
  return true
end

function HR.install_hero_respawn_hook()
  local SU = scripts_su()
  if type(SU) ~= "table" or type(SU.y_hero_death_and_respawn) ~= "function" then return false end
  if SU._mp_original_y_hero_death_and_respawn then return true end
  local orig = SU.y_hero_death_and_respawn
  SU._mp_original_y_hero_death_and_respawn = orig
  SU.y_hero_death_and_respawn = function(store, this, ...)
    pcall(HR.hero_respawn_starts, this, store)
    return orig(store, this, ...)
  end
  return true
end

function HR.remove_hero_respawn_hook()
  local SU = scripts_su()
  if type(SU) == "table" and SU._mp_original_y_hero_death_and_respawn then
    SU.y_hero_death_and_respawn = SU._mp_original_y_hero_death_and_respawn
    SU._mp_original_y_hero_death_and_respawn = nil
  end
end

local function install_revive_hook()
  local SU = scripts_su()
  if type(SU) ~= "table" or type(SU.y_soldier_revive) ~= "function" then return false end
  if SU._mp_original_y_soldier_revive then return true end
  local orig = SU.y_soldier_revive
  SU._mp_original_y_soldier_revive = orig
  SU.y_soldier_revive = function(store, this)
    if not M._mp_active or type(store) ~= "table" or not revive_on(this) then
      return orig(store, this)
    end
    if M._is_host then return host_revive(orig, store, this) end
    return client_revive(orig, store, this)
  end
  return true
end

local function remove_revive_hook()
  local SU = scripts_su()
  if type(SU) == "table" and SU._mp_original_y_soldier_revive then
    SU.y_soldier_revive = SU._mp_original_y_soldier_revive
    SU._mp_original_y_soldier_revive = nil
  end
end

--------------------------------------------------------------------------------
-- TASK-656: an enemy copy's fight starts when the host's blocker stood at its
-- slot, not when this side's blocker copy gets there (L22 Run 3). KRF
-- enemy_mixed_cliff (all/scripts.lua:841) and enemy_darter (kr2 game_scripts
-- :1170) call SU.y_wait_for_blocker through the table; KR1's
-- y_enemy_mixed_walk_melee_ranged calls the file-local (:3201): not covered.
-- 8 KR1 scripts also call it through the table (game_scripts :4556/4920/5080/
-- 5830/5998/6144/6289/6440: enemy_demon_gulaemon, eb_juggernaut, eb_jt,
-- eb_greenmuck, eb_ulgukhai, eb_moloch, eb_myconid, eb_blackburn), so their
-- copies' waits end early too; harmless (no damage here), see tmpl eb_* in
-- the [SWING_LAG] client level end line.
-- The wrap is the game's loop (all/script_utils.lua:2791-2810; kr3 :2804 the
-- same) plus one exit: target_sync kept the host's `ba` for this blocker,
-- stamped at or after this wait began (a darter's blink end starts a new
-- wait, so a word from before the blink never ends it), at most
-- HOST_ARRIVED_AGE ticks old, the blocker copy within HOST_ARRIVED_PX. No
-- finder, no position write; the swing does no damage here (the client
-- health hook clears damage_queue).
--------------------------------------------------------------------------------
M.HOST_ARRIVED_PX = 48    -- melee_slot 18 px + the blocker copy's lag walk
M.HOST_ARRIVED_AGE = 60   -- ticks, as target_sync's

function M.host_arrived(this, blocker, store, k0)
  if not this._host_spawned or this._mp_ba_bid ~= blocker.id then return false end
  local k, now = this._mp_ba_k, store.tick
  if type(k) ~= "number" or type(now) ~= "number" then return false end
  if k < k0 or now - k > M.HOST_ARRIVED_AGE then return false end
  local a, b = this.pos, blocker.pos
  if type(a) ~= "table" or type(b) ~= "table" then return false end
  local dx, dy = a.x - b.x, a.y - b.y
  return dx * dx + dy * dy <= M.HOST_ARRIVED_PX * M.HOST_ARRIVED_PX
end

-- M fields, not locals: the module's main chunk is at Lua's 200-local limit.
function M.install_wait_blocker_hook()
  local SU = scripts_su()
  if type(SU) ~= "table" or type(SU.y_wait_for_blocker) ~= "function" then return false end
  if SU._mp_original_y_wait_for_blocker then return true end
  local orig = SU.y_wait_for_blocker
  SU._mp_original_y_wait_for_blocker = orig
  SU.y_wait_for_blocker = function(store, this, blocker, ...)
    local U = package.loaded["utils"] or package.loaded["all.utils"]
    if M._is_host or not M._mp_active or type(this) ~= "table" or not this._host_spawned
        or type(store) ~= "table" or type(blocker) ~= "table" or type(U) ~= "table" then
      return orig(store, this, blocker, ...)
    end
    local k0 = store.tick or 0
    -- Face the blocker where it stands, or where it is still walking to.
    local face_at = blocker.motion.dest
    if blocker.motion.arrived and blocker.pos then face_at = blocker.pos end
    local idle, flip = U.animation_name_facing_point(this, "idle", face_at)
    U.animation_start(this, idle, flip, store.tick_ts, true)
    while not blocker.motion.arrived do
      coroutine.yield()
      if this.health.dead or this.unit.is_stunned
          or not table.contains(this.enemy.blockers, blocker.id)
          or blocker.health.dead or not store.entities[blocker.id] then
        return false
      end
      local stunned = blocker.unit.is_stunned
      if stunned then
        U.unblock_target(store, blocker)
        return false
      end
      local ok, yes = pcall(M.host_arrived, this, blocker, store, k0)
      if ok and yes then
        local sl = M.swing_lag_state()
        sl.early = (sl.early or 0) + 1
        return true
      end
    end
    return true
  end
  return true
end

function M.remove_wait_blocker_hook()
  local SU = scripts_su()
  if type(SU) == "table" and SU._mp_original_y_wait_for_blocker then
    SU.y_wait_for_blocker = SU._mp_original_y_wait_for_blocker
    SU._mp_original_y_wait_for_blocker = nil
  end
end

--------------------------------------------------------------------------------
-- TASK-655 (W11, KRF L22/L13 myrmidon: client heal +125 then the host's hp
-- correction as a damage row): mod_myrmidon_lifesteal is a
-- mod_simple_lifesteal, whose insert heals its source (all/scripts.lua
-- :5675-5681). A host copy's hp is the host's word (events and corrections),
-- so on the client that heal is skipped; the insert returns false as the
-- game's does, so the mod is never kept either way.
--------------------------------------------------------------------------------
M.LIFESTEAL_TEMPLATES = {mod_myrmidon_lifesteal = true}

function M.lifesteal_skip(this, store)
  if M._is_host or not M._mp_active or type(store) ~= "table"
      or type(store.entities) ~= "table" then
    return false
  end
  local m = type(this) == "table" and this.modifier
  local src = type(m) == "table" and store.entities[m.source_id]
  return type(src) == "table" and src._host_spawned and true or false
end

function M.install_lifesteal_hook()
  local E = package.loaded["entity_db"]
  if type(E) ~= "table" or type(E.entities) ~= "table" then return 0 end
  local n = 0
  for name in pairs(M.LIFESTEAL_TEMPLATES) do
    local tpl = E.entities[name]
    local ms = type(tpl) == "table" and tpl.main_script or nil
    if type(ms) == "table" and type(ms.insert) == "function" then
      if not ms._mp_original_ls_insert then
        local oi = ms.insert
        ms._mp_original_ls_insert = oi
        ms.insert = function(this, store, script)
          if M.lifesteal_skip(this, store) then
            M._tally.lifesteal_skipped = (M._tally.lifesteal_skipped or 0) + 1
            return false
          end
          return oi(this, store, script)
        end
      end
      n = n + 1
    end
  end
  return n
end

function M.remove_lifesteal_hook()
  local E = package.loaded["entity_db"]
  if type(E) ~= "table" or type(E.entities) ~= "table" then return end
  for name in pairs(M.LIFESTEAL_TEMPLATES) do
    local tpl = E.entities[name]
    local ms = type(tpl) == "table" and tpl.main_script or nil
    if type(ms) == "table" and ms._mp_original_ls_insert then
      ms.insert, ms._mp_original_ls_insert = ms._mp_original_ls_insert, nil
    end
  end
end

--------------------------------------------------------------------------------
-- Barrack specials come from the host (TASK-418)
--
-- Each machine's barrack runs its own soldiers (scripts.soldier_barrack
-- .update, all/scripts.lua:1340-1420), so a client copy rolled its own
-- specials: the paladin's attack2 (chance 0.5) and holy strike (0.1, with
-- decal_paladin_holystrike) and the barbarian's twister (0.1 + 0.05 a level)
-- in soldier_pick_melee_attack (all/script_utils.lua:2062-2100), the
-- paladin's healing (mod_healing_paladin, timed action, :1397-1415) and the
-- barbarian's thrown axes (y_soldier_ranged_attacks; the axe itself was
-- already the host's proj, the client's own bullet is blocked).
-- game_templates.lua:1974-2097. On the client a listed soldier copy now:
--   * never wins a chance roll for a melee attack with chance < 1: its
--     fn_chance says no (the game's pick, :2088, tries fn_chance first), so
--     it only swings its plain attack 1;
--   * runs no timed action (healing) and no ranged attack (axes).
-- The host's specials arrive as before: its anims per slot (attack2,
-- holystrike, twister, healing, the throw; anim capture keys a barrack
-- soldier h:<holder>:<slot>), its axe as a proj, its heal as a heal event,
-- and its holy strike decal as a MIRROR copy (decal_paladin_holystrike).
-- mod_healing_paladin has no render (game_templates.lua:9888-9903): the
-- heal is the only thing it does, and that comes as the host's hp.
--------------------------------------------------------------------------------
-- TASK-487: the KRF templar (a ported tower in any game) the same way: its
-- blood strike, melee attack 2 (chance 0.1, mod "mod_blood"; kr2
-- game_templates.lua:2182-2194), was the copy's own roll and own bleed. The
-- host's comes as its "blood" anim, its sound_hit (below) and its mod_blood
-- as host_buff (host_authority ENEMY_MODIFIERS).
M.HOST_SPECIALS = { soldier_paladin = true, soldier_barbarian = true,
  soldier_templar = true }
M.HOLYSTRIKE_DECAL = "decal_paladin_holystrike"
M.AXE_TEMPLATE = "axe_barbarian"
-- Counted anims per template (level-end [BARRACK_SPECIAL] lines). The
-- barbarian's "attack2" is its dual-axe plain swing (on_power_upgrade
-- renames attack -> attack2, twister -> twister2; kr1/game_scripts.lua:1090).
M.SPECIAL_ANIMS = {
  soldier_paladin = {attack2 = "attack2", holystrike = "holystrike", healing = "healing"},
  soldier_barbarian = {twister = "twister", twister2 = "twister"},
  soldier_templar = {blood = "blood"},   -- TASK-487
}

-- The counted special a soldier's anim name is, or nil. On M (not HR):
-- the anim and proj capture above this section call these.
function M.special_name(entity, n)
  local names = type(entity) == "table" and M.SPECIAL_ANIMS[entity.template_name]
  return names and names[n] or nil
end

-- One more of a level-end [BARRACK_SPECIAL] count.
function M.special_count(field)
  M._tally[field] = (M._tally[field] or 0) + 1
end

-- The fn_chance a muted attack gets (on HR: the chunk is at 200 locals).
function HR.never_chance() return false end

-- Client: a barrack copy whose specials are the host's.
function HR.special_copy(this)
  return not M._is_host and M._mp_active and type(this) == "table"
    and not this.hero and M.HOST_SPECIALS[this.template_name] == true
    and type(this.soldier) == "table" and this.soldier.tower_id ~= nil
end

-- Client: its chance melee attacks never win its own roll (once a copy).
function HR.mute_special_rolls(this)
  local attacks = type(this.melee) == "table" and this.melee.attacks
  if type(attacks) ~= "table" then return end
  for _, a in pairs(attacks) do
    if type(a) == "table" and type(a.chance) == "number" and a.chance < 1
        and a.fn_chance ~= HR.never_chance then
      a.fn_chance = HR.never_chance
      HR.tally_count("special_muted")
    end
  end
end

-- Client: what the game does with a special this copy no longer starts
-- itself, done when the host's anim for it is replayed:
--   sound   a timed action's (y_soldier_do_timed_action queues action.sound
--           at its anim start, all/script_utils.lua:1364-1365: the paladin's
--           HealingSound) or a ranged attack's (y_soldier_do_ranged_attack,
--           :1210-1211; none in KR1). The barbarian's axe sound is its
--           bullet's (axe_barbarian sound_events.insert AxeSound,
--           game_templates.lua:8405), played by sys.sound_events when the
--           host's axe copy is inserted (all/systems.lua:2165-2181).
--   signal  a muted melee attack's `signal`: the attack's end emits
--           "soldier-attack" (:1527-1528 area, :1809-1810 loopable,
--           :1878-1879 single). Only the holy strike has one in KR1
--           (game_templates.lua:2012); achievements count it (HOLY_CHORUS,
--           achievements_handlers.lua:370-374). Timed actions, ranged
--           attacks and the twister emit none.
-- One per copy and anim within SPECIAL_GATE_FACTOR of the action's own
-- cooldown (else SPECIAL_GATE_S): host replays come at least a cooldown
-- apart, a crafted flood plays once (S418-1). The gap is measured in host
-- ticks (the anim's k, WARDEN-301 r2): a late anim plays on arrival
-- (hold_visual_event), so the client's clock would shrink the gap after
-- it. A copy's host anims never go back in k (a restart makes new copies),
-- so a lower k is a repeat. Only an unstamped anim uses the client's clock
-- (a clock gone back re-arms that one).
M.SPECIAL_GATE_FACTOR = 0.5
M.SPECIAL_GATE_S = 1

-- The copy's action for anim n: a timed action or ranged attack ("cast"),
-- or a muted melee attack ("melee"); and its cooldown.
function HR.special_action(e, n)
  local timed = type(e.timed_actions) == "table" and e.timed_actions.list
  local ranged = type(e.ranged) == "table" and e.ranged.attacks
  for _, list in ipairs({timed or {}, ranged or {}}) do
    for _, a in pairs(type(list) == "table" and list or {}) do
      if type(a) == "table" and a.animation == n then return a, "cast", a.cooldown end
    end
  end
  local melee = type(e.melee) == "table" and e.melee
  for _, a in pairs(melee and type(melee.attacks) == "table" and melee.attacks or {}) do
    -- a melee attack mute_special_rolls mutes (chance < 1)
    if type(a) == "table" and a.animation == n and type(a.chance) == "number"
        and a.chance < 1 then
      local cd = a.cooldown
      if melee.cooldown and a.shared_cooldown then cd = melee.cooldown end   -- SU:2077
      return a, "melee", cd
    end
  end
  return nil
end

-- True when this replay of anim n on e is a repeat inside the gate; else
-- records it. k: the host tick of the anim, or nil (unstamped). A k outside
-- the held-event window (k_in_window: not whole, too far behind, or past the
-- newest host tick seen) is a repeat and is not recorded, so a far-future k
-- can't step past the gate and a huge one can't mute the copy (S419-1).
function HR.special_gated(e, n, gate, k, store)
  if k ~= nil then
    if not (finite_number(k) and k_in_window(k, store.tick or 0)) then return true end
    local tl = store.tick_length
    tl = (finite_number(tl) and tl > 0) and tl or (1 / 60)   -- KR1 runs 60 ticks/s
    local seen = type(e._mp_special_k) == "table" and e._mp_special_k or {}
    e._mp_special_k = seen
    local last = seen[n]
    if last ~= nil and (k < last or (k - last) * tl < gate) then return true end
    seen[n] = k
    return false
  end
  local now = finite_number(store.tick_ts) and store.tick_ts or 0
  local seen = type(e._mp_special_ts) == "table" and e._mp_special_ts or {}
  e._mp_special_ts = seen
  local last = seen[n]
  if last ~= nil and now >= last and now - last < gate then return true end
  seen[n] = now
  return false
end

function HR.special_sound(e, n, k, store)
  if type(n) ~= "string" or type(store) ~= "table" then return end
  local a, kind, cd = HR.special_action(e, n)
  if not a or not (type(a.sound) == "string" or (kind == "melee"
      and (type(a.signal) == "string" or type(a.sound_hit) == "string"))) then
    return
  end
  local gate = (finite_number(cd) and cd > 0) and cd * M.SPECIAL_GATE_FACTOR
    or M.SPECIAL_GATE_S
  if HR.special_gated(e, n, gate, k, store) then
    HR.tally_count("special_gated")
    return
  end
  local S = package.loaded["sound_db"]
  if kind == "cast" and type(a.sound) == "string" and type(S) == "table"
      and type(S.queue) == "function" then
    S:queue(a.sound)
    HR.tally_count("special_sound")
  end
  -- TASK-487: a muted melee attack's hit sound (SU queues sound_hit at the
  -- hit, all/script_utils.lua:1854; the templar's TemplarArterial), here at
  -- the replay. No KR1 barrack special has one.
  if kind == "melee" and type(a.sound_hit) == "string" and type(S) == "table"
      and type(S.queue) == "function" then
    S:queue(a.sound_hit, a.sound_hit_args)
    HR.tally_count("special_sound")
  end
  local sig = package.loaded["hump.signal"]
  if kind == "melee" and type(a.signal) == "string" and type(sig) == "table"
      and type(sig.emit) == "function" then
    sig.emit("soldier-attack", e, a, a.signal)
    HR.tally_count("special_signal")
  end
end

function HR.install_special_hooks()
  local SU = scripts_su()
  if type(SU) ~= "table" then return false end
  if SU._mp_original_y_soldier_melee_block_and_attacks then return true end
  local melee = SU.y_soldier_melee_block_and_attacks
  local timed = SU.y_soldier_timed_actions
  local ranged = SU.y_soldier_ranged_attacks
  if type(melee) ~= "function" or type(timed) ~= "function"
      or type(ranged) ~= "function" then
    return false
  end
  SU._mp_original_y_soldier_melee_block_and_attacks = melee
  SU._mp_original_y_soldier_timed_actions = timed
  SU._mp_original_y_soldier_ranged_attacks = ranged
  SU.y_soldier_melee_block_and_attacks = function(store, this, ...)
    if HR.special_copy(this) then pcall(HR.mute_special_rolls, this) end
    return melee(store, this, ...)
  end
  SU.y_soldier_timed_actions = function(store, this, ...)
    if HR.special_copy(this) then
      HR.tally_count("special_timed_skipped")
      return false, rawget(_G, "A_IN_COOLDOWN") or 2   -- all/constants.lua:367
    end
    return timed(store, this, ...)
  end
  SU.y_soldier_ranged_attacks = function(store, this, ...)
    if HR.special_copy(this) then
      HR.tally_count("special_ranged_skipped")
      return false, rawget(_G, "A_NO_TARGET") or 1   -- all/constants.lua:366
    end
    return ranged(store, this, ...)
  end
  return true
end

function HR.remove_special_hooks()
  local SU = scripts_su()
  if type(SU) ~= "table" or not SU._mp_original_y_soldier_melee_block_and_attacks then
    return
  end
  SU.y_soldier_melee_block_and_attacks = SU._mp_original_y_soldier_melee_block_and_attacks
  SU.y_soldier_timed_actions = SU._mp_original_y_soldier_timed_actions
  SU.y_soldier_ranged_attacks = SU._mp_original_y_soldier_ranged_attacks
  SU._mp_original_y_soldier_melee_block_and_attacks = nil
  SU._mp_original_y_soldier_timed_actions = nil
  SU._mp_original_y_soldier_ranged_attacks = nil
end

--------------------------------------------------------------------------------
-- KRO blade dance (TASK-419)
--
-- soldier_blade's timed attack 1 (KRO game_scripts soldier_blade.update):
-- per hit its script finds the next enemy (U.find_enemies_in_range, nil on
-- the client), SU.stun_inc's it, moves onto its melee slot
-- (U.melee_slot_position rank 1), queues bda.sound, starts dance_hit1/2/3,
-- waits the anim and SU.stun_dec's it. After the last hit it moves back,
-- plays dance_in and counts AC:inc_check("BLADE_DANCE"). No modifier and no
-- signal.emit, so the client copy (its anims replayed, its script frozen)
-- danced in place and the enemies walked on.
-- Host: an SU.stun_inc on an enemy from a dancing soldier_blade's own script
-- is noted; the dance_hit anim that follows in the same resume (no yield
-- between) sends that enemy's host id as the anim's tid.
-- Client, on each replayed dance anim of a copy (held to k, k order): the
-- last hit's stun is released (the host's stun_dec runs in the tick of the
-- next anim); a dance_hit stuns its tid copy, moves the copy onto that copy's
-- melee slot and queues the sound; dance_in moves the copy back where it
-- stood at its first dance anim and counts BLADE_DANCE. A dance with no next
-- anim within DANCE_STEP_MAX_S (a dead copy, an anim dropped) or whose copy
-- left the store ends in HR.dance_expire. The sound and the count are gated in host ticks
-- (HR.special_gated) at SPECIAL_GATE_FACTOR of hit_time and cooldown.
--------------------------------------------------------------------------------
M.DANCE_TEMPLATES = { soldier_blade = true }
M.DANCE_HITS = { dance_hit1 = true, dance_hit2 = true, dance_hit3 = true }
M.DANCE_OUT = "dance_out"
M.DANCE_IN = "dance_in"
M.DANCE_ACHIEVEMENT = "BLADE_DANCE"
M.DANCE_STEP_MAX_S = 2          -- a hit is hit_time (fts(5)) plus one dance_hit anim
M.DANCE_MAX_RANGE = 125         -- the template's max_range, if the copy has none
M.DANCE_RANGE_SLACK_PX = 60     -- copies drift from the host's positions
M.DANCE_HIT_GATE_S = 5 / 30     -- fts(5), if the copy has no hit_time
M.MAX_DANCE_LIVE = 64           -- dances held at once (one per copy)
M._dance_live, M._dance_live_n = {}, 0
M._dance_stun = nil

-- A dancer's blade dance (its timed attack 1), or nil.
function M.dance_attack(e)
  local list = type(e) == "table" and type(e.timed_attacks) == "table"
    and e.timed_attacks.list
  local a = type(list) == "table" and list[1]
  return type(a) == "table" and a or nil
end

-- Host: the host id of the enemy this dancer's script just stunned, or nil.
-- On M: the anim capture above this section calls it.
function M.dance_target(e)
  local s = M._dance_stun
  M._dance_stun = nil
  if s and s.by == e then
    M.special_count("dance_tid_sent")
    return s.id
  end
  M.special_count("dance_tid_none")
  return nil
end

-- Host: note a stun from a dancing dancer's own script.
function HR.dance_stun_note(this)
  local c = rawget(_G, "_mp_current_script_entity")
  if type(c) ~= "table" or not M.DANCE_TEMPLATES[c.template_name] then return end
  local a = M.dance_attack(c)
  if a and a.in_progress and type(this) == "table" and this.enemy then
    M._dance_stun = {by = c, id = this.id}
  end
end

function HR.install_dance_hook()
  local SU = scripts_su()
  if type(SU) ~= "table" then return false end
  if SU._mp_original_stun_inc then return true end
  local inc = SU.stun_inc
  if type(inc) ~= "function" then return false end
  SU._mp_original_stun_inc = inc
  SU.stun_inc = function(this, ...)
    if M._is_host and M._mp_active then pcall(HR.dance_stun_note, this) end
    return inc(this, ...)
  end
  return true
end

function HR.remove_dance_hook()
  local SU = scripts_su()
  if type(SU) ~= "table" or not SU._mp_original_stun_inc then return end
  SU.stun_inc = SU._mp_original_stun_inc
  SU._mp_original_stun_inc = nil
end

-- Client: a barrack copy whose dance is the host's.
function HR.dance_copy(this)
  return not M._is_host and M._mp_active and type(this) == "table" and not this.hero
    and M.DANCE_TEMPLATES[this.template_name] == true and type(this.soldier) == "table"
    and this.soldier.tower_id ~= nil and type(this.pos) == "table"
end

-- Client: a dance's stun released (once).
function HR.dance_release(d)
  local t = d.t
  d.t = nil
  if t == nil then return end
  local SU = scripts_su()
  if type(SU) == "table" and type(SU.stun_dec) == "function" then
    SU.stun_dec(t)
    HR.tally_count("dance_unstun")
  end
end

-- Client: a dance over: its stun released, the copy back where it stood.
-- A copy removed mid-dance keeps its target stunned, as the host's does:
-- a removed soldier's script never runs its stun_dec.
function HR.dance_end(e, d, store, why)
  if why ~= "gone" then HR.dance_release(d) end
  local alive = not (type(e.health) == "table" and e.health.dead)
  if alive and store.entities[e.id] == e and type(e.pos) == "table" then
    e.pos.x, e.pos.y = d.hx, d.hy
  end
  M._dance_live[e] = nil
  M._dance_live_n = M._dance_live_n - 1
  HR.tally_count("dance_end_" .. why)
end

-- Client: the host's tid, a live host enemy copy within the dance's range
-- of where the copy stood. tid is only a lookup: any value is taken (host
-- ids have no top, host_authority.lua spawn_id_refused) and one that names
-- no such copy drops only the target; the anim still plays (WARDEN-301 r1).
function HR.dance_target_ok(e, d, t, store)
  if type(t) ~= "table" or not t.enemy or not t._host_spawned or t.pending_removal
      or store.entities[t.id] ~= t or type(t.pos) ~= "table"
      or type(t.health) ~= "table" or t.health.dead then
    return false
  end
  local a = M.dance_attack(e)
  local r = a and a.max_range
  r = ((finite_number(r) and r > 0) and r or M.DANCE_MAX_RANGE) + M.DANCE_RANGE_SLACK_PX
  local dx, dy = t.pos.x - d.hx, t.pos.y - d.hy
  return finite_number(dx) and finite_number(dy) and dx * dx + dy * dy <= r * r
end

-- Client: a hit's sound (bda.sound), gated in host ticks.
function HR.dance_sound(e, k, store)
  local a = M.dance_attack(e)
  local snd = a and a.sound
  if type(snd) ~= "string" then return end
  local ht = a.hit_time
  ht = (finite_number(ht) and ht > 0) and ht or M.DANCE_HIT_GATE_S
  if HR.special_gated(e, "dance_hit", ht * M.SPECIAL_GATE_FACTOR, k, store) then
    HR.tally_count("dance_gated")
    return
  end
  local S = package.loaded["sound_db"]
  if type(S) == "table" and type(S.queue) == "function" then
    S:queue(snd)
    HR.tally_count("dance_sound")
  end
end

-- Client: the dance's achievement count, gated in host ticks.
function HR.dance_count(e, k, store)
  local a = M.dance_attack(e)
  local cd = a and a.cooldown
  local gate = (finite_number(cd) and cd > 0) and cd * M.SPECIAL_GATE_FACTOR
    or M.SPECIAL_GATE_S
  if HR.special_gated(e, M.DANCE_IN, gate, k, store) then
    HR.tally_count("dance_gated")
    return
  end
  local AC = package.loaded["achievements"]
  if type(AC) == "table" and type(AC.inc_check) == "function" then
    AC:inc_check(M.DANCE_ACHIEVEMENT)
    HR.tally_count("dance_achievement")
  end
end

-- Client: one replayed dance anim n on copy e (after its anim started).
function HR.dance_step(e, ev, store)
  local n = ev.n
  local hit = M.DANCE_HITS[n] == true
  if not hit and n ~= M.DANCE_OUT and n ~= M.DANCE_IN then return end
  local d = M._dance_live[e]
  if d then HR.dance_release(d) end
  if n == M.DANCE_IN then
    if d then HR.dance_end(e, d, store, "in") end
    HR.dance_count(e, ev.k, store)
    return
  end
  if not d then
    if M._dance_live_n >= M.MAX_DANCE_LIVE then
      HR.tally_count("dance_cap")
      return
    end
    d = {hx = e.pos.x, hy = e.pos.y}
    M._dance_live[e] = d
    M._dance_live_n = M._dance_live_n + 1
  end
  d.ts = finite_number(store.tick_ts) and store.tick_ts or 0
  if not hit then return end
  HR.tally_count("dance_hit")
  HR.dance_sound(e, ev.k, store)
  local t = ev.tid ~= nil and store.entities[ev.tid] or nil
  local SU = scripts_su()
  if not HR.dance_target_ok(e, d, t, store) or type(SU) ~= "table"
      or type(SU.stun_inc) ~= "function" then
    HR.tally_count("dance_no_target")
    return
  end
  SU.stun_inc(t)
  d.t = t
  HR.tally_count("dance_stun")
  local U = package.loaded["utils"] or package.loaded["all.utils"]
  local ok, spos = pcall(U.melee_slot_position, e, t, 1)
  if ok and type(spos) == "table" and finite_number(spos.x) and finite_number(spos.y) then
    e.pos.x, e.pos.y = spos.x, spos.y
    HR.tally_count("dance_moved")
  end
end

-- Client, once a frame: a dance whose copy left the store, or with no next
-- anim within DANCE_STEP_MAX_S (a dead copy plays none; a clock gone back),
-- ends here.
function HR.dance_expire(store)
  local now = finite_number(store.tick_ts) and store.tick_ts or 0
  local ended = {}
  for e, d in pairs(M._dance_live) do
    local gone = store.entities[e.id] ~= e
    if gone or now < d.ts or now - d.ts > M.DANCE_STEP_MAX_S then
      ended[#ended + 1] = {e, d, gone and "gone" or "expired"}
    end
  end
  for i = 1, #ended do
    local r = ended[i]
    HR.dance_end(r[1], r[2], store, r[3])
  end
end

function HR.dance_reset()
  M._dance_live, M._dance_live_n = {}, 0
  M._dance_stun = nil
end

--------------------------------------------------------------------------------
-- J.T.'s dying (TASK-120)
--
-- J.T. (eb_jt; only data/waves/level09_waves_campaign.lua spawns him) dies in
-- two steps. A lethal hit runs his on_damage (kr1/game_scripts.lua:4957-4974),
-- which refuses the damage and sets `dying` with its writes; his script then
-- plays `death`, shows the tap decal and waits for a click on his body
-- (:4988-5001), and only after the click sets hp = 0 and kills every enemy
-- (:5008-5016). The client never runs on_damage (its damage_queue is
-- cleared), so its copy never got `dying`: no decal to click, and once the
-- host's death came its script looped without a yield (the empty `not cont`
-- branch :5076-5077 after a walk that returns at once on `dead`,
-- all/script_utils.lua:2753-2754), and player 2's game stopped (TASK-133 run).
-- Host: at the end of the health pass of tick D in which `dying` turned true,
-- `jdy` {eid, k = D + 1}: k is the main_script pass that first reads it.
-- Client: held like bsig and written just before that pass (the end of its
-- health pass of D): exactly on_damage's writes (jt_dying_writes). Only on
-- the host's J.T. copy (note_boss_copy) on level 9 campaign (security S129-1,
-- checklist 2026-12-15 items 26-29). A full hold applies it now.
-- Fallback (item 30), whatever the hold did: a death the client is about to
-- give a J.T. copy whose `dying` is not set (die, dmg to hp <= 0, the kill
-- correction in host_authority, any hp <= 0 the death gate sees) makes the
-- same writes first. ignore_damage then keeps the health pass from marking it
-- dead, and the script takes its dying branch, which yields. Once the host's
-- J.T. is dead (_mp_host_dead), a copy still waiting for its click (a routed
-- tap lost, or none) is given it by the death gate (jt_guard), so it ends as
-- the host's did; level 9 campaign copy only.
--------------------------------------------------------------------------------

local function game_su()
  return package.loaded["all.script_utils"] or package.loaded["script_utils"]
end

local function jt_level(store)
  return store.level_idx == M.JT_LEVEL_IDX and store.level_mode == M.JT_LEVEL_MODE
end

-- A host-spawned J.T. copy, alive here.
local function jt_copy_alive(e)
  return type(e) == "table" and e.template_name == M.JT_TEMPLATE and e._host_spawned == true
    and e.enemy ~= nil and type(e.health) == "table" and not e.health.dead
    and not e.pending_removal
end

-- on_damage's writes (GS:4961-4970) and nothing else: no hp, no click, no
-- signal. The host's breath wait ends on the stun at once (SU:2376-2383), so
-- a breath hold ends here too; his freeze anim runs to its end first
-- (GS:5033-5062, no break), so that hold stays.
local function jt_dying_writes(e, store)
  e.dying = true
  if type(e.health_bar) == "table" then e.health_bar.hidden = true end
  e.health.ignore_damage = true
  if type(e.ui) == "table" then e.ui.can_select = false end
  local f_all = rawget(_G, "F_ALL")
  if type(e.vis) == "table" and type(f_all) == "number" then e.vis.bans = f_all end
  if e._mp_cast_n == "breath" then e._mp_anim_freeze_until = nil end
  local SU = game_su()
  if type(SU) == "table" then
    if type(SU.remove_modifiers) == "function" then SU.remove_modifiers(store, e) end
    if type(SU.stun_inc) == "function" then SU.stun_inc(e) end
  end
end

--- Client: before any death of a J.T. copy whose `dying` is not set, the
--- dying writes (checklist item 30). Any level: it only stops the hang.
function M.jt_dying_first(e, store, why)
  if M._is_host or type(store) ~= "table" or not jt_copy_alive(e) or e.dying == true then
    return false
  end
  jt_dying_writes(e, store)
  local st = M._jt_stats
  st.fallback = st.fallback + 1
  boss_log("[JT_DYING] client fallback: copy id=%s made dying before its death (%s) at tick %s",
    tostring(e.id), tostring(why), tostring(store.tick))
  return true
end

-- Client: the copy a jdy event may apply to (item 28), or nil.
local function jt_dying_target(eid, store)
  local e = store.entities[eid]
  if not jt_copy_alive(e) or not jt_level(store) then return nil end
  -- W9: noted now when M.init's reset_casts cleared his note (as the queen's).
  if M._jt_copy == nil then M.note_boss_copy(e) end
  if e ~= M._jt_copy then return nil end
  local ls = M._lockstep
  if not (type(ls) == "table" and type(ls.simulation) == "table"
      and ls.simulation.store == store) then
    return nil
  end
  return e
end

local function jt_set_dying(h, e, store, now)
  jt_dying_writes(e, store)
  local st = M._jt_stats
  local why = h.untimed and "untimed" or (h.k == now + 1 and "on_time" or "late")
  st.set = st.set + 1
  st[why] = st[why] + 1
  boss_log("[JT_DYING] client set dying on copy id=%d at tick %d k=%d (%s)", e.id, now, h.k, why)
end

-- Client: apply each held jdy due by the next main_script pass. One whose
-- copy is not here yet waits, up to BOSS_WAIT_MAX_TICKS.
local function release_jt_dying(store)
  local now = store.tick or 0
  local st = M._jt_stats
  local keep = {}
  for i = 1, #M._jt_held do
    local h = M._jt_held[i]
    local why
    if h.k <= now + 1 then
      local e = store.entities[h.eid]
      if jt_dying_target(h.eid, store) then
        if e.dying == true then
          why = "dup"
        else
          jt_set_dying(h, e, store, now)
          why = "set"
        end
      elseif type(e) == "table" then
        why = "unknown"
      elseif now + 1 - h.k > M.BOSS_WAIT_MAX_TICKS then
        why = "gone"
      end
      if why and why ~= "set" then
        st[why] = st[why] + 1
        boss_log("[JT_DYING] client dropped dying for id=%s at tick %d k=%d: %s",
          tostring(h.eid), now, h.k, why)
      end
    end
    if not why then keep[#keep + 1] = h end
  end
  M._jt_held = keep
end

-- Client: a jdy event from a batch (event_ok has checked it). A stamp outside
-- the trust window, or none, is due now. A full hold applies it now: a lost
-- `dying` is the hang (item 27).
local function apply_jt_dying(ev, store)
  local now = store.tick or 0
  local st = M._jt_stats
  if M._jt_store ~= store then M._jt_held, M._jt_store = {}, store end
  local k, untimed = ev.k, nil
  if k == nil or not k_in_window(k, now) then k, untimed = now + 1, true end
  local h = { eid = ev.eid, k = k, untimed = untimed }
  if #M._jt_held >= M.MAX_HELD_JT_DYING then
    st.overflow = st.overflow + 1
    h.k, h.untimed = now + 1, true
    local e = jt_dying_target(h.eid, store)
    if e and e.dying ~= true then jt_set_dying(h, e, store, now) end
    return
  end
  M._jt_held[#M._jt_held + 1] = h
  release_jt_dying(store)
end

-- Client, start of the health pass, after the death gate: a J.T. copy at
-- hp <= 0 without `dying` gets the writes first (item 30), and the level 9
-- copy still waiting for its click once the host's J.T. is dead gets it.
local function jt_guard(e, store)
  local h = e.health
  if e.dying ~= true then
    if type(h.hp) == "number" and h.hp <= 0 then M.jt_dying_first(e, store, "hp") end
    return
  end
  if M._jt_copy == nil and e._mp_host_dead and jt_copy_alive(e) and jt_level(store) then
    M.note_boss_copy(e)   -- W9, as jt_dying_target
  end
  if e._mp_host_dead and h.ignore_damage == true and e == M._jt_copy and jt_level(store)
      and type(e.ui) == "table" and e.ui.clicked == nil then
    e.ui.clicked = true
    if not e._mp_jt_ended then
      e._mp_jt_ended = true
      local st = M._jt_stats
      st.ended = st.ended + 1
      boss_log("[JT_DYING] client: host's J.T. is dead, copy id=%s still waits, clicked at "
        .. "tick %s", tostring(e.id), tostring(store.tick))
    end
  end
end

-- Client, end of the health pass of tick T: the held due by T + 1. A tick that
-- went back or a new store drops them.
local function jt_after_health(store)
  local now = store.tick or 0
  local last = M._jt_last_tick
  M._jt_last_tick = now
  if (last ~= nil and now < last) or (M._jt_store ~= nil and M._jt_store ~= store) then
    if #M._jt_held > 0 then
      local st = M._jt_stats
      st.gone = st.gone + #M._jt_held
      boss_log("[JT_DYING] client dropped %d held: tick went back or new store", #M._jt_held)
    end
    M._jt_held, M._jt_store = {}, store
  end
  if #M._jt_held > 0 then release_jt_dying(store) end
end

-- Host, in the health pass capture of tick k: J.T. turned dying in this pass.
local function capture_jt_dying(entity, store, k)
  if entity._mp_jt_dying_sent or not jt_level(store) or type(entity.id) ~= "number" then
    return
  end
  entity._mp_jt_dying_sent = true
  push_event({ t = "jdy", eid = entity.id, k = k + 1 })
  local st = M._jt_stats
  st.sent = st.sent + 1
  boss_log("[JT_DYING] host sent dying for id=%d k=%d (tick %d)", entity.id, k + 1, k)
end

-- Client (TASK-493): enemies whose health.on_damage only sets their own walk
-- speed from their hp. KRO's twilight golem (kr3 game_scripts.lua:10943-10957)
-- slows 5% per 100 hp lost, to 30%. The client never runs on_damage (its
-- damage_queue is cleared), so its copy kept full speed and walked ahead
-- (L14: 44% of pos pairs >= 32 px). The host's health pass calls on_damage
-- before the hit lowers hp (all/systems.lua:979), so the copy's runs on its
-- hp before the host's event writes the new one. on_damage reads no damage
-- field, writes only motion.max_speed*, and gives the same speed when run
-- again at the same hp. A heal changes no speed in the game, so none here.
M.SPEED_ON_DAMAGE = {enemy_twilight_golem = true}

function M.speed_on_damage(entity, store)
  if M.SPEED_ON_DAMAGE[entity.template_name] ~= true or entity._host_spawned ~= true
      or not entity.enemy then
    return
  end
  local h, m = entity.health, entity.motion
  local t = M._tally
  -- hp above hp_max (a heal caps there) would speed it up without bound.
  if type(h.on_damage) ~= "function" or type(m) ~= "table" or not finite_number(h.hp)
      or not finite_number(h.hp_max) or h.hp > h.hp_max
      or not finite_number(m.max_speed) then
    t.spd_skipped = (t.spd_skipped or 0) + 1
    return
  end
  -- The game's damage component fields (all/components.lua:83-99), at their
  -- defaults: a listed on_damage reads none, and a held event has no `v`.
  local d = {value = 0, damage_type = 0, reduce_armor = 0, reduce_magic_armor = 0,
    damage_result = 0, target_id = entity.id}
  if pcall(h.on_damage, entity, store, d) then
    t.spd_ran = (t.spd_ran or 0) + 1
  else
    t.spd_err = (t.spd_err or 0) + 1
  end
end

-- Apply one host HP event now. A dmg/heal whose hp is not a finite number
-- is dropped and counted: the game's health pass would throw on it every
-- frame (security P-4). A death (die, or dmg to hp <= 0) also marks the
-- entity _mp_host_dead, so the death gate lets it die in the next pass even
-- when no host death tick is known (stamp rejected, queue/map full, untimed).
local function apply_hp_event(ev, store)
  if ev.t == "dmg" or ev.t == "heal" then
    if not finite_number(ev.hp) then
      local st = M._death_stats
      st.bad = st.bad + 1
      if st.bad <= M.BAD_EVENT_LOG_MAX then
        log.info("[DEATH_TICK] dropped %s event with bad hp (%s) for id=%s",
          tostring(ev.t), type(ev.hp), type(ev.tid) == "number" and ev.tid or type(ev.tid))
      end
      return
    end
    local entity = hp_event_target(ev, store)
    if entity and entity.health and not entity.health.dead then
      -- A J.T. copy is made dying before a lethal hp, a heal to <= 0 too
      -- (TASK-120, item 30, S120-1).
      if ev.hp <= 0 then M.jt_dying_first(entity, store, ev.t) end
      if ev.t == "dmg" then M.speed_on_damage(entity, store) end   -- TASK-493
      entity.health.hp = ev.hp
      if ev.t == "dmg" and ev.hh ~= nil then pcall(M.client_hero_hit, ev, entity, store) end
      if ev.t == "dmg" and ev.hp <= 0 then
        -- A soldier killed by this dmg gets its death line here; the host's
        -- die in the same pass then finds it marked and adds none (TASK-097).
        if is_slot_event(ev) and not entity._mp_host_dead then
          soldier_died_here(ev, entity, store)
        end
        -- Its revive verdict is the host's first after this tick (TASK-245).
        if is_slot_event(ev) and finite_number(ev.k) then entity._mp_host_death_k = ev.k end
        entity._mp_host_dead = true
        entity._mp_anim_freeze_until = M.death_hold(entity, store)   -- TASK-558
      end
      -- A hit pauses regen as in the game's damage pass (systems.lua:1015-1016),
      -- which the client skips; else its soldier heals before the host's.
      if ev.t == "dmg" and is_slot_event(ev) and type(entity.regen) == "table" then
        entity.regen.last_hit_ts = store.tick_ts
      end
    end
  elseif ev.t == "die" then
    -- Trigger death via HP = -9999 (lets game's death pipeline run)
    local entity = hp_event_target(ev, store)
    -- The host raggified it (TASK-265): taken out as there, no death.
    if ev.rg == true and entity and entity.health and not entity.health.dead
        and M.rag_apply(entity, store) then
      return
    end
    -- An archmage twister picked it up (TASK-489): taken out as there, no death.
    if ev.tw == true and entity and entity.health and not entity.health.dead
        and M.twister_apply(entity, store) then
      return
    end
    -- An Umbra piece its copy called back goes to its path end instead, for
    -- the copy's regroup (TASK-275, WARDEN-127).
    local bm = entity and entity.call_back == true and package.loaded["mod.net.boss_mirror"]
    if bm and bm.piece_die(M, entity, store) then return end
    if entity and entity.health and not entity.health.dead then
      local noted = entity._mp_host_dead
      M.jt_dying_first(entity, store, "die")   -- TASK-120, item 30
      entity.health.hp = -9999
      entity._mp_host_dead = true
      if ev.dt ~= nil then M.apply_death_types(entity, ev.dt) end   -- TASK-414
      -- Its script plays the death in the next pass (y_soldier_death), not
      -- after a leftover attack freeze (TASK-067). A saurian king's hammer
      -- stand ends where the host's reads the death (TASK-558).
      entity._mp_anim_freeze_until = M.death_hold(entity, store)
      if is_slot_event(ev) and not noted then
        soldier_died_here(ev, entity, store)
      end
      if is_slot_event(ev) and finite_number(ev.k) then entity._mp_host_death_k = ev.k end
    end
  end
end

-- Apply on arrival (not held), counted for the stats line.
local function apply_on_arrival(ev, store)
  local st = M._death_stats
  st.on_arrival = st.on_arrival + 1
  apply_hp_event(ev, store)
end

-- Client (security S356-1/S356-2, TASK-364): the fields each held anim,
-- proj, tpm, srv and ecast keeps, the ones its replay reads:
--   anim: play_held_visual (t k), apply_anim_event (eid n fx idx),
--         client_dash_start (mx my n), HR.dance_step (tid, TASK-419: a
--         lookup only, checked there by HR.dance_target_ok, not by event_ok);
--   proj: play_held_visual (t k), apply_proj_event (tmpl fx fy tx ty bfx bfy
--         tid sid ft g dl df dmn dmx shx si fl sdl cn bh bs pf sh ss),
--         M.rng_shot_seen (se, tmpl; TASK-526),
--         M.apply_proj_mod (bm mdu), M.apply_proj_payload (pd), M.slot_apply
--         (sid pf rm tid tx ty);
--   tpm:  release_bucket (t), M.apply_tpm (k eid tmpl no du nf);
--   srv:  release_bucket (t), M.apply_srv (k bh bs hp);
--   ecast: release_casts (k), play_cast / cast_target / cast_drop (eid n).
-- event_ok has already checked each read field's value; the copy keeps only
-- a number, boolean or string of at most HELD_STR_MAX bytes for each.
M.HELD_FIELDS = {
  anim = {"t", "k", "eid", "n", "fx", "idx", "mx", "my", "tid", "lv"},
  proj = {"t", "k", "tmpl", "fx", "fy", "tx", "ty", "bfx", "bfy", "tid", "sid", "ft", "g",
    "dl", "df", "dmn", "dmx", "shx", "bm", "mdu", "cn", "pd", "si", "fl", "sdl", "bh", "bs",
    "pf", "rm", "sh", "ss", "se"},
  tpm = {"t", "k", "tmpl", "eid", "no", "du", "sf", "nf", "dpi", "dspi", "dni", "ds"},
  srv = {"t", "k", "bh", "bs", "hp"},
  ecast = {"t", "k", "eid", "n"},
  pop = {"t", "k", "n", "e", "ot"},   -- TASK-414
  -- W23B-03: a held MIRROR copy (M.hold_fx), every field fx capture writes
  fx = {"t", "k", "tmpl", "hid", "x", "y", "pf", "fl", "nm", "du", "dl", "n", "lv", "al",
    "src", "tgt"},
}
M.HELD_STR_MAX = 64   -- template, animation and "h:<holder>:<slot>" keys are shorter

-- The held copy of a host anim/proj/tpm/srv/ecast, or nil (not held: the
-- caller plays or applies it now and counts it as held_bad_<t>) when its
-- type is not listed or a kept field is a table, function or long string.
function M.held_copy(ev)
  local keys = M.HELD_FIELDS[ev.t]
  if not keys then return nil end
  local c = {}
  for i = 1, #keys do
    local key = keys[i]
    local v = ev[key]
    local tv = type(v)
    if tv == "string" then
      if #v > M.HELD_STR_MAX then return nil end
    elseif v ~= nil and tv ~= "number" and tv ~= "boolean" then
      return nil
    end
    c[key] = v
  end
  return c
end

-- A value M.held_copy keeps: none, a number, a boolean or a short string.
function M.held_scalar_ok(v)
  local tv = type(v)
  return v == nil or tv == "number" or tv == "boolean"
    or (tv == "string" and #v <= M.HELD_STR_MAX)
end

-- S541-2 (TASK-566): every field M.held_copy keeps for ev.t is such a value
-- (a proj's sh, ss, si and sdl had no check off the spike, spine and slot
-- paths), so event_ok drops a bad one instead of it unholding the event.
function M.held_fields_ok(ev)
  local keys = M.HELD_FIELDS[ev.t] or {}
  for i = 1, #keys do
    if not M.held_scalar_ok(ev[keys[i]]) then return false end
  end
  return true
end

-- Client: count an event that could not be held as a copy (TASK-364).
function M.held_bad(ev)
  HR.tally_count("held_bad_" .. tostring(ev.t))
end

-- Client (security N-4, TASK-356): the copy of a host dmg/heal/die that is
-- held, with only the fields the replay reads (apply_hp_event,
-- hp_event_target, soldier_died_here, release_bucket), or nil when one has a
-- type its reader can't use (the event is then applied now, not held). The
-- host's v is kept only with a hero hit's hh (TASK-478, M.client_hero_hit),
-- tmpl never; anything else is junk.
function M.hp_held_copy(ev)
  local hp, rg, bh, bs = ev.hp, ev.rg, ev.bh, ev.bs
  if (hp ~= nil and type(hp) ~= "number") or (rg ~= nil and type(rg) ~= "boolean")
      or (bh ~= nil and not holder_ok(bh)) or (bs ~= nil and not slot_ok(bs)) then
    return nil
  end
  if ev.dt ~= nil and type(ev.dt) ~= "number" then return nil end   -- TASK-414
  local c = {t = ev.t, k = ev.k, hp = hp, rg = rg, bh = bh, bs = bs, dt = ev.dt}
  if ev.t == "die" and ev.tw == true then c.tw = true end   -- TASK-489
  -- TASK-478: a hero hit's hero (event_ok checked it) and its damage.
  if ev.t == "dmg" and type(ev.hh) == "string" and #ev.hh <= M.HELD_STR_MAX then
    c.hh = ev.hh
    c.v = finite_number(ev.v) and ev.v or nil
  end
  local id = (ev.t == "die") and ev.eid or ev.tid
  if type(id) == "number" then
    if ev.t == "die" then c.eid = id else c.tid = id end
  end
  return c
end

-- Client: queue a tick-stamped host HP event until the client's health pass
-- of tick ev.k. Returns false when it must be applied now instead: no
-- client health hook, a stamp outside the trust window, a non-number id, a
-- field of a bad type (TASK-356), or a full queue/death map (all O(1),
-- nothing is dropped). Only M.hp_held_copy's copy is held.
local function hold_hp_event(ev, store)
  if not death_sync_active(store) then return false end
  local st = M._death_stats
  local now = store.tick or 0

  if not k_in_window(ev.k, now) then
    if ev.k ~= nil then st.rejected = st.rejected + 1 end
    return false
  end
  -- A barrack soldier event (bh/bs, TASK-064) is held like the others and
  -- resolved to this side's soldier when it is applied. It notes no host
  -- death tick: that map and the death gate are for host-spawned enemies.
  local slot_ev = is_slot_event(ev)
  local id = (ev.t == "die") and ev.eid or ev.tid
  if not slot_ev and type(id) ~= "number" then
    st.rejected = st.rejected + 1
    return false
  end
  local held = M.hp_held_copy(ev)
  if not held then
    st.rejected = st.rejected + 1
    return false
  end

  if M._held_n >= M.MAX_HELD_HP_EVENTS then
    st.overflow = st.overflow + 1
    return false
  end

  local is_death = ev.t == "die"
    or (ev.t == "dmg" and finite_number(ev.hp) and ev.hp <= 0)
  if is_death and not slot_ev and not note_host_death(id, ev.k, now) then
    st.overflow = st.overflow + 1
    return false
  end

  -- Bucket by due tick. Called between ticks (store.tick == now, its pass
  -- already ran), so the earliest bucket still to run is now + 1; a late or
  -- out-of-order event goes there, after the events already due there.
  if M._released_upto == nil then M._released_upto = now end
  local due = ev.k
  if due <= M._released_upto then due = M._released_upto + 1 end
  local bucket = M._held_hp[due]
  if not bucket then
    bucket = {}
    M._held_hp[due] = bucket
  end
  bucket[#bucket + 1] = held
  M._held_n = M._held_n + 1
  if M._held_n > st.held_max then st.held_max = M._held_n end
  return true
end

-- Client (TASK-235): hold a host anim or proj stamped k in the same buckets,
-- released at the start of the client's health pass of tick k, after its
-- main_script pass, as on the host (the anim starts at k's tick_ts; a proj
-- queued then is inserted at k + 1, as the host's). Returns false when it
-- is played now instead: no stamp, a stamp already reached (late), no
-- health hook, a stamp outside the trust window, or a full hold (early).
local function hold_visual_event(ev, store)
  local vs = M._vis_stats
  local c = vs[ev.t]
  local k = ev.k
  if k == nil then
    c.unstamped = c.unstamped + 1
    return false
  end
  local now = store.tick or 0
  if type(k) == "number" and k <= now then
    c.late = c.late + 1
    if now + 1 - k > c.max_late then c.max_late = now + 1 - k end
    return false
  end
  local active = death_sync_active(store)
  if not active or not k_in_window(k, now) then
    if active then vs.rejected = vs.rejected + 1 end
    c.early = c.early + 1
    return false
  end
  if M._held_vis_n >= M.MAX_HELD_VIS_EVENTS or M._held_n >= M.MAX_HELD_HP_EVENTS then
    vs.overflow = vs.overflow + 1
    c.early = c.early + 1
    return false
  end
  local held = M.held_copy(ev)   -- TASK-364
  if not held then
    M.held_bad(ev)
    c.early = c.early + 1
    return false
  end
  if M._released_upto == nil then M._released_upto = now end
  local due = k
  if due <= M._released_upto then due = M._released_upto + 1 end
  local bucket = M._held_hp[due]
  if not bucket then
    bucket = {}
    M._held_hp[due] = bucket
  end
  bucket[#bucket + 1] = held
  M._held_n = M._held_n + 1
  M._held_vis_n = M._held_vis_n + 1
  if M._held_vis_n > vs.held_max then vs.held_max = M._held_vis_n end
  return true
end

-- Client: the enemy an ecast event names (TASK-093), or nil: a live
-- host-spawned enemy under its host id whose own template lists that
-- animation. A hero, tower, soldier, client-local id or unlisted enemy or
-- animation never matches.
local function cast_target(ev, store)
  local e = store.entities[ev.eid]
  -- TASK-489: a cast in the copy's first update (k = its insert tick) is
  -- released at the end of tick k - 1, while the copy, held to its spawn
  -- stamp, still waits in pending_inserts (in the store at the start of k).
  if e == nil then e = M.pending_copy(store, ev.eid) end
  if type(e) ~= "table" or not e.enemy or not e._host_spawned or e.hero then return nil end
  if e.pending_removal or type(e.health) ~= "table" or e.health.dead then return nil end
  -- The host killed it (N-330-1, TASK-332): a stand now would delay its death.
  if e._mp_host_dead then return nil end
  if type(e.main_script) ~= "table" then return nil end
  -- J.T. dying (TASK-120): the host's breath can start in the resume that
  -- also starts his death; a hold now would delay the copy's death.
  if e.dying == true then return nil end
  local hold = cast_hold_s(e.template_name, ev.n)
  if not hold then return nil end
  return e, hold
end

-- Client (TASK-489): the host-spawned copy with this host id that waits in
-- store.pending_inserts, or nil. Only the first PENDING_SCAN_MAX entries are
-- looked at, so a flood of ecasts for missing ids costs a bounded scan each
-- (the batch budget bounds the count).
M.PENDING_SCAN_MAX = 256
function M.pending_copy(store, id)
  local q = store.pending_inserts
  if type(q) ~= "table" or type(id) ~= "number" then return nil end
  for i = 1, math.min(#q, M.PENDING_SCAN_MAX) do
    local p = q[i]
    if type(p) == "table" and p.id == id and p._host_spawned then return p end
  end
  return nil
end

local function cast_drop(what, ev)
  local st = M._cast_stats
  st[what] = st[what] + 1
  log.debug("[ENEMY_CAST] %s for id=%s dropped: %s", tostring(ev.n), tostring(ev.eid), what)
end

-- Client (TASK-558): a cast that set a new hold on copy e at ts. Its stun
-- checks (CAST_STUN_CHECKS) are watched while that hold stands; any older
-- watch on e ends. Past MAX_STUN_WATCH copies the hold runs whole.
function M.stun_watch(e, n, ts)
  local old = M._stun_watch[e]
  if old then
    M._stun_watch[e] = nil
    M._stun_watch_n = M._stun_watch_n - 1
  end
  local by = M.CAST_STUN_CHECKS[e.template_name]
  local checks = by and by[n]
  if not checks or M._stun_watch_n >= M.MAX_STUN_WATCH then return end
  local dc = M.CAST_DEATH_CHECKS[e.template_name]
  M._stun_watch[e] = {e = e, ts = ts, checks = checks, i = 1, untl = e._mp_anim_freeze_until,
    deaths = dc and dc[n] or {}}
  M._stun_watch_n = M._stun_watch_n + 1
end

-- Client (TASK-558), from the host's death of copy e (dmg to <= 0 or die,
-- held to the start of the health pass of its tick k, store.tick_ts that of
-- k): the new end of its hold, or nil. In a watched hold the host's script
-- reads the death only at the next of its death checks after k (its loop
-- tops, kr2 :10520, then :10499) or at the stand's end, and plays its death there;
-- the copy stands until then too. Any other hold ends now.
-- The host's lethal dmg and its die both come: the second keeps the first's.
function M.death_hold(e, store)
  local f = e._mp_anim_freeze_until
  if f ~= nil and f == e._mp_death_hold then return f end
  local w = M._stun_watch[e]
  if not w then return nil end
  M._stun_watch[e] = nil
  M._stun_watch_n = M._stun_watch_n - 1
  local ts = tonumber(store.tick_ts) or 0
  if f ~= w.untl or not (ts < w.untl) then return nil end
  local tl = tonumber(store.tick_length) or 0
  local u = w.untl
  for _, t in ipairs(w.deaths) do
    if w.ts + t > ts + 0.5 * tl then
      u = math.min(w.untl, w.ts + t - tl / 2)
      break
    end
  end
  e._mp_death_hold = u
  return u
end

-- Client, end of the health pass of tick T (release_casts): a watched copy
-- stunned at a check that falls at T + 1 (within half a tick) stands no
-- longer, as the host's script leaves its stand at that check. A watch ends
-- with its last check, its hold's end, a new hold or the copy's death.
function M.stun_cut_tick(store)
  if M._stun_watch_n == 0 then return end
  local tl = tonumber(store.tick_length) or 0
  local ts = (store.tick_ts or 0) + tl
  local half = tl / 2
  for e, w in pairs(M._stun_watch) do
    while w.checks[w.i] and w.ts + w.checks[w.i] < ts - half do w.i = w.i + 1 end
    local c = w.checks[w.i]
    local live = c ~= nil and e._mp_anim_freeze_until == w.untl and ts < w.untl
      and type(e.health) == "table" and not e.health.dead and not e._mp_host_dead
    if live and w.ts + c <= ts + half then
      w.i = w.i + 1
      if type(e.unit) == "table" and e.unit.is_stunned then
        e._mp_anim_freeze_until = nil
        -- The hold it no longer stands goes back to its budget: the host's
        -- next stop can come 5 s after the stun ends (ha.ts, kr2 :10512).
        local b = M.CAST_HOLD_BUDGET[e.template_name]
        if b and type(e._mp_hold_budget) == "number" then
          e._mp_hold_budget = math.min(b.burst, e._mp_hold_budget + (w.untl - ts))
        end
        -- Its stop window ends here and its cues still due are not made: the
        -- host's script left its hammer at this check (TASK-558 r2).
        if type(e._mp_stop_end) == "number" then
          e._mp_stop_end = math.min(e._mp_stop_end, ts)
        end
        M.hammer_fx_drop(e)
        M._cast_stats.stun_cut = M._cast_stats.stun_cut + 1
        log.debug("[ENEMY_CAST] stun ends the hold of id=%s %s at tick %s",
          tostring(e.id), tostring(e.template_name), tostring((store.tick or 0) + 1))
        live = false
      end
      live = live and w.checks[w.i] ~= nil
    end
    if not live then
      M._stun_watch[e] = nil
      M._stun_watch_n = M._stun_watch_n - 1
    end
  end
end

-- Client (S558-2): the hold a new (not replayed) cast on copy e at ts may
-- take, and whether it opens a stop window (CAST_STOP_WINDOW), or nil when
-- it must not hold: its last window ended less than `walk` s ago.
function M.stop_window(e, hold, ts, win)
  local s, u = e._mp_stop_ts, e._mp_stop_end
  if type(s) == "number" and type(u) == "number" and ts >= s then
    if ts < u then return math.min(hold, u - ts), false end
    if ts < u + win.walk then return nil end
  end
  return math.min(hold, win.s), true
end

-- Client (TASK-558 r2): S:queue a cue `f` frames on, as the host's script.
function M.hammer_sound(name, f)
  local S = package.loaded["sound_db"]
  if type(S) == "table" and type(S.queue) == "function" and type(name) == "string" then
    S:queue(name, { delay = f / 30 })
  end
end

function M.hammer_fx_drop(e)
  if M._hammer_fx[e] ~= nil then
    M._hammer_fx[e] = nil
    M._hammer_fx_n = M._hammer_fx_n - 1
  end
end

-- Client (TASK-558 r2): a hammer_loop played or replayed on copy e at ts,
-- inside its stop window: its sound now (fts(3) on) and its two hits due
-- fts(11) and fts(29) on (M.hammer_fx_tick). The i-th loop of a window
-- shakes with the host's amplitudes (2i - 1) / 8 and 2i / 8; past the 4th
-- a window makes none, so 8 shakes a stop at most. A newer loop on the same
-- copy replaces cues still due (an honest one's last hit is 58 ticks on,
-- the next loop 76).
function M.hammer_fx_queue(e, ts, store)
  local s, u = e._mp_stop_ts, e._mp_stop_end
  if type(s) ~= "number" or type(u) ~= "number" or not (ts >= s and ts < u) then return end
  local i = (tonumber(e._mp_stop_loops) or 0) + 1
  if i > M.SAURIAN_LOOPS then return end
  if M._hammer_fx[e] == nil then
    if M._hammer_fx_n >= M.MAX_HAMMER_FX then return end
    M._hammer_fx_n = M._hammer_fx_n + 1
  end
  e._mp_stop_loops = i
  local ta = type(e.timed_attacks) == "table" and type(e.timed_attacks.list) == "table"
    and e.timed_attacks.list[1]
  local snd = type(ta) == "table" and type(ta.sound) == "string" and ta.sound or nil
  M.hammer_sound(snd, M.SAURIAN_SOUND_F)
  -- y_wait's clock (all/utils.lua:194-206, tick_ts = tick * TICK_LENGTH,
  -- all/simulation.lua:103) from the loop's tick, so each hit falls on the
  -- host's tick to the float.
  local tl = type(store) == "table" and tonumber(store.tick_length)
  local base = (tl and tl > 0) and math.floor(ts / tl + 0.5) * tl or ts
  M._hammer_fx[e] = {e = e, j = 1, base = base, hits = {
    {w = M.SAURIAN_HIT_F[1] / 30, idx = 2 * i - 1, snd = snd},
    {w = M.SAURIAN_HIT_F[2] / 30, idx = 2 * i}}}
end

-- Client, end of the health pass of tick T (release_casts): the hits due at
-- T (y_wait's test, from the loop's tick or the last hit's), as the host's
-- hammer_hit in its script pass of T: the quake, its loop's second sound
-- after the first hit, and a local aura_screen_shake (all/scripts.lua:4384,
-- only store.world_offset; the insert filter lets it through as a local
-- entity). Queued now, it goes in at T + 1 as the host's. A copy gone from
-- the store makes no more.
function M.hammer_fx_tick(store)
  if M._hammer_fx_n == 0 then return end
  local now = tonumber(store.tick_ts) or 0
  local sim = M._lockstep and M._lockstep.simulation
  local E = package.loaded["entity_db"]
  for e, p in pairs(M._hammer_fx) do
    local h = p.hits[p.j]
    local here = type(store.entities) == "table" and store.entities[e.id] == e
    while here and h and not (h.w > now - p.base) do
      p.j = p.j + 1
      p.base = now
      M.hammer_sound(M.SAURIAN_QUAKE, M.SAURIAN_QUAKE_F)
      if h.snd then M.hammer_sound(h.snd, M.SAURIAN_HIT_SOUND_F) end
      local slot = M._hammer_shake_i % M.HAMMER_SHAKE_N + 1   -- S558-3: the 8th-last
      local old = M._hammer_shakes[slot]
      local busy = type(old) == "number" and now - old < M.HAMMER_SHAKE_SPAN
      local a = not busy and type(E) == "table" and type(E.create_entity) == "function"
        and type(sim) == "table" and type(sim.queue_insert_entity) == "function"
        and E:create_entity(M.SAURIAN_SHAKE)
      if busy then M.limit_count("lim_hammer_shake", e, store) end
      if type(a) == "table" and type(a.aura) == "table" then
        a.aura.amplitude = h.idx / (2 * M.SAURIAN_LOOPS)
        sim:queue_insert_entity(a)
        M._cast_stats.shakes = M._cast_stats.shakes + 1
        M._hammer_shakes[slot], M._hammer_shake_i = now, slot
      end
      h = p.hits[p.j]
    end
    if not here or h == nil then M.hammer_fx_drop(e) end
  end
end

-- Client: play an ecast now, as the start of client tick `tick` at time
-- `ts`: the animation, and its copy's script held for the animation's
-- length. At most one per enemy per CAST_MIN_GAP_S and MAX_CASTS_PER_TICK
-- per tick, so a host can at most hold a listed enemy's walk for one
-- animation length in every CAST_MIN_GAP_S.
local function play_cast(ev, store, tick, ts, how)
  local st = M._cast_stats
  local e, hold = cast_target(ev, store)
  if not e then
    local known = store.entities[ev.eid]
    return cast_drop((type(known) == "table" and known.enemy and known._host_spawned
      and cast_hold_s(known.template_name, ev.n)) and "gone" or "unknown", ev)
  end
  local gap = M.CAST_MIN_GAP_BY[e.template_name] or M.CAST_MIN_GAP_S
  if type(e._mp_cast_ts) == "number" and ts - e._mp_cast_ts < gap
      and ts >= e._mp_cast_ts then
    return cast_drop("rate", ev)
  end
  if M._cast_tick ~= tick then M._cast_tick, M._cast_tick_n = tick, 0 end
  if M._cast_tick_n >= M.MAX_CASTS_PER_TICK then return cast_drop("tick_cap", ev) end
  local U = package.loaded["utils"] or package.loaded["all.utils"]
  local start = M._original_animation_start or (U and U.animation_start)
  if type(start) ~= "function" then return cast_drop("unknown", ev) end
  M._cast_tick_n = M._cast_tick_n + 1
  local looped = M.ENEMY_CAST_LOOPED[e.template_name]
  -- TASK-558 r3: a HOST_SWING swing opens no stop window; its hold is taken
  -- from the budget only where the copy stands for it (swing_after). A cast
  -- in a swing's stand is no replay (a late swing's stand can still run when
  -- the host's next hammer starts).
  local swing = M.HOST_SWING[e.template_name] == ev.n
  local replay = M.CAST_STAND_REPLAY[e.template_name]
    and (not M.HOST_SWING[e.template_name] or e._mp_cast_n ~= M.HOST_SWING[e.template_name])
    and type(e._mp_anim_freeze_until) == "number" and ts < e._mp_anim_freeze_until
  local win, opens = not replay and not swing and M.CAST_STOP_WINDOW[e.template_name], false
  if win then   -- S558-2
    hold, opens = M.stop_window(e, hold, ts, win)
    -- TASK-606: no new window within swing_walk of a no-walk swing's stand end.
    local nw = e._mp_swing_nw_end
    if opens and win.swing_walk and type(nw) == "number" and ts < nw + win.swing_walk then
      hold = nil
    end
    if not hold then
      M._cast_tick_n = M._cast_tick_n - 1
      return cast_drop("stop", ev)
    end
  end
  if not replay and not swing and not M.cast_hold_take(e, hold, ts) then   -- TASK-332 r2
    M._cast_tick_n = M._cast_tick_n - 1
    return cast_drop("share", ev)
  end
  if opens then e._mp_stop_ts, e._mp_stop_end, e._mp_stop_loops = ts, ts + win.s, 0 end
  if swing then   -- TASK-533: its own swing, released
    e._mp_swing_due, e._mp_swing_hold = ts, hold
    e._mp_cast_ts, e._mp_cast_n = ts, ev.n
    st.played = st.played + 1
    st[how] = st[how] + 1
    log.debug("[ENEMY_CAST] swing due on id=%d %s tick=%d k=%s (%s)", e.id,
      tostring(e.template_name), tick, tostring(ev.k), how)
    return
  end
  start(e, ev.n, nil, ts, (looped and looped[ev.n]) and true or false)
  e._mp_cast_ts = ts
  e._mp_cast_n = ev.n
  if not replay then
    e._mp_anim_freeze_until = ts + hold
    M.stun_watch(e, ev.n, ts)   -- TASK-558
  end
  if M.CAST_HIT_FX[e.template_name] == ev.n then pcall(M.hammer_fx_queue, e, ts, store) end
  st.played = st.played + 1
  st[how] = st[how] + 1
  log.debug("[ENEMY_CAST] played %s on id=%d %s tick=%d k=%s (%s)", ev.n, e.id,
    tostring(e.template_name), tick, tostring(ev.k), how)
end

-- Client: an ecast event from a batch. Due at the main_script pass of host
-- tick k. One for the next tick (k = now + 1) or older plays now, which is
-- before that pass (packets apply before the frame's tick); a later one is
-- held and released at the end of tick k - 1's health pass (release_casts).
-- No hook, no trusted stamp or a full hold: played now.
local function apply_cast(ev, store)
  local now = store.tick or 0
  local tl = tonumber(store.tick_length) or 0
  local ts = (store.tick_ts or 0) + tl
  local k = ev.k
  if death_sync_active(store) and k ~= nil and k_in_window(k, now) and k > now + 1 then
    local st = M._cast_stats
    if #M._cast_held >= M.MAX_HELD_CASTS then
      st.overflow = st.overflow + 1
    else
      local held = M.held_copy(ev)   -- TASK-364: else played now
      if held then
        M._cast_held[#M._cast_held + 1] = held
        if #M._cast_held > st.held_max then st.held_max = #M._cast_held end
        log.debug("[ENEMY_CAST] held %s for id=%s to k=%d (now %d)", tostring(ev.n),
          tostring(ev.eid), k, now)
        return
      end
      M.held_bad(ev)
    end
  end
  local how = "late"
  if k == now + 1 then how = "on_time" elseif type(k) == "number" and k > now + 1 then
    how = "early"
  end
  play_cast(ev, store, now + 1, ts, how)
end

-- Client, end of the health pass of tick T: play the held casts due at
-- T + 1. A tick that went back (a new store) drops them all.
local function release_casts(store)
  local now = store.tick or 0
  local last = M._cast_last_tick
  M._cast_last_tick = now
  if last ~= nil and now < last then
    for i = 1, #M._cast_held do cast_drop("gone", M._cast_held[i]) end
    M._cast_held = {}
    M._stun_watch, M._stun_watch_n = {}, 0   -- TASK-558
    M._hammer_fx, M._hammer_fx_n = {}, 0
    M._hammer_shakes, M._hammer_shake_i = {}, 0   -- TASK-569: a restart's shakes afresh
    return
  end
  -- The hits due at T (their checks judged at T - 1) before the checks at T + 1.
  if not pcall(M.hammer_fx_tick, store) then M._hammer_fx, M._hammer_fx_n = {}, 0 end
  if not pcall(M.stun_cut_tick, store) then M._stun_watch, M._stun_watch_n = {}, 0 end
  local keep = {}
  local ts = (store.tick_ts or 0) + (tonumber(store.tick_length) or 0)
  for i = 1, #M._cast_held do
    local ev = M._cast_held[i]
    if ev.k <= now + 1 then
      pcall(play_cast, ev, store, now + 1, ts, ev.k == now + 1 and "on_time" or "late")
    else
      keep[#keep + 1] = ev
    end
  end
  M._cast_held = keep
end

--------------------------------------------------------------------------------
-- Boss phase signals (TASK-129)
--
-- Vez'nan's script (scripts.eb_veznan.update, kr1/game_scripts.lua:5239-5546)
-- moves to his next phase only when this.phase_signal is set: by the level
-- script ("welcome", data/levels/level12.lua:38; "descend", :52) and by his
-- on_damage (true on a lethal hit in battle or demon, GS:5217-5236). On the
-- client neither reaches the host's copy: the level script's boss is this
-- side's own, which host_authority blocks, and the client's damage_queue is
-- cleared, so on_damage never runs. The host sends each signal as `bsig`
-- {eid = host id, s = signal, k = host tick of the main_script pass that
-- reads it}; the client sets it on its copy just before its own pass of tick
-- k (held like ecast, or on arrival when late):
--   welcome, descend: k is the tick the host's phase becomes welcome or
--     pre_battle (set right after the read, GS:5349, :5418). The host can be
--     in a taunt or a cast when descend is written; the copy then waits in
--     its tower (its own casts and castle taunts are off) and reads it on
--     the host's tick.
--   true: set in the health pass of tick T, after main_script (all/game.lua:
--     43-62), so first read at T + 1: k = T + 1.
-- A signal is set only while the copy's script waits for it: started, its
-- phase_signal nil, and in the phase that waits for that value (M.BOSS_SIGNALS
-- waits / damage). Each wait clears phase_signal as it starts (GS:5342,
-- :5374, :5439, :5489), so a signal set before would be lost and the copy
-- would stay in that phase, and the level would never end here. Signals for
-- one copy are set in host order. The client's level script keeps waiting
-- on its own blocked boss (level12.lua:40, :54, :64): after each health pass
-- that object takes the copy's phase, so the script blocks the towers, sets
-- the outcome and ends (all/systems.lua:121-138), and victory can come
-- (:205) once the copy removes itself at death-end (GS:5543-5545).
--------------------------------------------------------------------------------

-- The boss the level script made on this side (level12.lua:32), or nil.
local function level_boss(store)
  local level = store.level
  local b = type(level) == "table" and level.boss or nil
  if type(b) ~= "table" or not boss_spec(b.template_name) then return nil end
  return b
end

local function boss_signal_ok(s)
  if s == true then return true end
  if type(s) ~= "string" then return false end
  for tn, spec in pairs(M.BOSS_SIGNALS) do
    if boss_spec(tn) and spec.waits[s] ~= nil then return true end
  end
  return false
end

local function send_boss_signal(b, s, k, store, hp, p, r)
  push_event({ t = "bsig", eid = b.id, s = s, k = k, hp = hp, p = p, r = r })
  local st = M._boss_stats
  st.sent = st.sent + 1
  if s == "shield" then st.sh_sent = st.sh_sent + 1 end
  -- Shield hps come up to 10 a second: debug, not the info budget (TASK-275).
  local out = s == "shield" and log.debug or boss_log
  out("[BOSS_SIGNAL] host sent %s for id=%d %s k=%d (phase %s, tick %d)", tostring(s),
    b.id, tostring(b.template_name), k, tostring(b.phase), store.tick)
end

-- Host (TASK-275): the numbers of a level group's phase_params the boss's
-- script unpacks (level11.lua boss_waves "powers": {name, wait, shield_hp,
-- cooldown_min, cooldown_max, chances, shield_duration}; GSC:12890), or nil.
-- The chances stay home: the copy's are M.MUTED_CHANCES. Taken at the
-- start of the reading pass (boss_read_start), where they are the group
-- the level wrote with the signal (level11.lua:812-813): by the end of the
-- tick a later group's write ({"fight", t} or {"taunt", t}) could stand there.
function HR.boss_params(b)
  local pp = b.phase_params
  if type(pp) ~= "table" then return nil end
  local p = { pp[3], pp[4], pp[5], pp[7] }
  for i = 1, 4 do
    if not finite_number(p[i]) then return nil end
  end
  return p
end

-- Host, end of the health pass of tick T (TASK-275): the boss's shield hp in
-- spec.shield's phase, read by its script from T + 1. Both sides set a new
-- shield and drain it alike (GSC:12655-12657, :13002-13005); only the
-- host's takes the hits (GSC:12530). Sent when the hits put it SHIELD_EPS
-- under that drain, at most once in SHIELD_SEND_TICKS, and at once when it
-- breaks. `_mp_sh_guess` is the client's hp if nothing more is sent. Each
-- hp is tagged with the boss's stint in that phase (HR.shield_round).
function HR.shield_capture(b, spec, store)
  local sh = b.shield
  local h = type(sh) == "table" and sh.health or nil
  local hp = type(h) == "table" and h.hp or nil
  local tick = store.tick
  local r = HR.shield_round(b, spec)
  if b.phase ~= spec.shield or not finite_number(hp) or type(tick) ~= "number" then
    b._mp_sh_guess = nil
    return
  end
  local guess = b._mp_sh_guess
  if guess ~= nil then
    local dps = finite_number(sh.shield_dps) and sh.shield_dps or 0
    guess = guess - dps * (store.tick_length or 0)
  end
  if guess == nil or hp > guess + M.SHIELD_EPS then
    guess = hp   -- a new shield: the copy's script sets the same
  elseif guess > 0 and (hp <= 0                -- after a break, nothing more
      or (hp < guess - M.SHIELD_EPS and tick >= (b._mp_sh_next or 0))) then
    send_boss_signal(b, "shield", tick + 1, store, hp, nil, r)
    guess, b._mp_sh_next = hp, tick + M.SHIELD_SEND_TICKS
  end
  b._mp_sh_guess = guess
end

-- Host, at the start of each main_script pass (snapshot_hp): a read-mode
-- boss's signal, new when the level pass just wrote it (TASK-174).
boss_read_start = function(store)
  local b = level_boss(store)
  local spec = b and boss_spec(b.template_name)
  if not spec or not spec.read or store.entities[b.id] ~= b then return end
  local s = b.phase_signal
  if s ~= nil and s ~= b._mp_sig_end then b._mp_sig_new = true end
  b._mp_sig_start, b._mp_phase_start = s, b.phase
  b._mp_sig_p = s ~= nil and spec.params and spec.params[s] and HR.boss_params(b) or nil
end

-- Host, at the end of each health pass (tick T): the level's boss, the phase
-- it entered this tick and a phase_signal true set in this pass.
local function capture_boss_signals(store)
  local b = level_boss(store)
  local tick = store.tick
  if not b or type(b.id) ~= "number" or store.entities[b.id] ~= b
      or type(tick) ~= "number" then
    return
  end
  local spec = boss_spec(b.template_name)
  local phase, sig = b.phase, b.phase_signal
  local moved = phase ~= b._mp_boss_phase
  local on = moved and phase ~= nil and spec.on_phase and spec.on_phase[phase] or nil
  if on ~= nil then send_boss_signal(b, on, tick, store) end
  -- A level write read in this tick's main_script pass (read mode).
  if spec.read then
    local s0 = b._mp_sig_start
    -- Read only in the phase that waits for it (TASK-275): the queen's fight
    -- is written while she flies back from a powers round, and the pass
    -- that seats her changes phase without reading it.
    local w = spec.waits[s0]
    if s0 ~= nil and b._mp_sig_new and w ~= nil
        and (spec.now or ((sig ~= s0 or phase ~= b._mp_phase_start)
          and (b._mp_phase_start or "") == w)) then
      b._mp_sig_new = false
      if not (spec.params and spec.params[s0]) then
        send_boss_signal(b, s0, tick, store)
      elseif b._mp_sig_p then
        send_boss_signal(b, s0, tick, store, nil, b._mp_sig_p)
      else   -- the client takes it only with p (S275-1): its copy would crash
        boss_log("[BOSS_SIGNAL] host not sending %s for id=%d %s at tick %d: no phase_params",
          tostring(s0), b.id, tostring(b.template_name), tick)
      end
    end
    b._mp_sig_end, b._mp_sig_start = sig, nil
  end
  if spec.shield then HR.shield_capture(b, spec, store) end
  -- A new true, or one set again in the pass that entered the next phase.
  if sig == true and phase ~= nil and spec.damage[phase] and (b._mp_boss_sig ~= true or moved) then
    send_boss_signal(b, true, tick + 1, store)
  end
  b._mp_boss_phase, b._mp_boss_sig = phase, sig
end

-- Client: the M.BOSS_SIGNALS entry of the boss copy that the level script's
-- boss follows (note_boss_copy), or nil. Only while this level's script has
-- a listed boss: no other host-spawned copy, on this level or another, is
-- ever taken through its phases (security S129-1).
-- W9: with none noted, a host copy of the level boss's own template is
-- noted now. lockstep.init runs after game:init and tick 1, so M.init's
-- reset_casts had cleared a tick-1 copy's note (L11 queen: every signal
-- was dropped as unknown).
local function boss_copy_spec(e, store)
  local b = level_boss(store)
  if type(e) ~= "table" or not b or not e._host_spawned or not e.enemy or e.pending_removal then
    return nil
  end
  if M._boss_copy == nil and b.template_name == e.template_name then M.note_boss_copy(e) end
  if e ~= M._boss_copy then return nil end
  return boss_spec(e.template_name)
end

-- Client: the copy's script waits for signal s now.
local function boss_waits_for(e, spec, s)
  if type(e.main_script) ~= "table" or e.main_script.co == nil then return false end
  if e.phase_signal ~= nil then return false end
  if s == true then return e.phase ~= nil and spec.damage[e.phase] == true end
  local w = spec.waits[s]
  return w ~= nil and (e.phase or "") == w
end

-- Client: set each held signal that is due (k <= now + 1, so read in the
-- next main_script pass) on a copy that waits for it, in host order per
-- copy. A due one is dropped when its id names an enemy that is no boss
-- copy, or after BOSS_WAIT_MAX_TICKS (no copy, or the copy never waits).
-- A shield hp goes by its own round (HR.shield_release) and never holds
-- up the copy's other signals (TASK-275 review).
local function release_boss_signals(store)
  local now = store.tick or 0
  local st = M._boss_stats
  local keep, waiting = {}, {}
  for i = 1, #M._boss_held do
    local h = M._boss_held[i]
    local why
    if h.s == "shield" then
      if h.k <= now + 1 then why = HR.shield_release(h, store, now) end
      if not why then keep[#keep + 1] = h end
    elseif not waiting[h.eid] and h.k <= now + 1 then
      local e = store.entities[h.eid]
      local spec = boss_copy_spec(e, store)
      if spec and boss_waits_for(e, spec, h.s) then
        HR.boss_set(e, spec, h)
        why = h.untimed and "untimed" or (h.k == now + 1 and "on_time" or "late")
        st.set = st.set + 1
        st[why] = st[why] + 1
        boss_log("[BOSS_SIGNAL] client set %s on id=%d %s at tick %d k=%d (%s, phase %s)",
          tostring(h.s), h.eid, tostring(e.template_name), now, h.k, why, tostring(e.phase))
      elseif type(e) == "table" and not spec then
        why = "unknown"
      elseif now + 1 - h.k > M.BOSS_WAIT_MAX_TICKS then
        why = spec and "stale" or "gone"
      end
      if why == "unknown" or why == "stale" or why == "gone" then
        st[why] = st[why] + 1
        boss_log("[BOSS_SIGNAL] client dropped %s for id=%s at tick %d k=%d: %s", tostring(h.s),
          tostring(h.eid), now, h.k, why)
      end
      if not why then
        keep[#keep + 1] = h
        waiting[h.eid] = true
      end
    else
      keep[#keep + 1] = h
      waiting[h.eid] = true
    end
  end
  M._boss_held = keep
end

-- Both sides, at the end of each health pass (TASK-275 review): the count
-- of boss e's stints in spec.shield's phase, this one included. Each
-- `phase = "casting"` (GSC:12887, :12908, :12969) is followed in the same
-- pass by y_power's new shield (:12652-12654) or, after the last round, by
-- mactans (never seen at a pass end), so the host's tag `r` and the copy's
-- count name the same shield.
function HR.shield_round(e, spec)
  if e.phase == spec.shield then
    if not e._mp_sh_in then e._mp_sh_in, e._mp_sh_round = true, (e._mp_sh_round or 0) + 1 end
  else
    e._mp_sh_in = false
  end
  return e._mp_sh_round or 0
end

-- Client (TASK-275): the copy's shield is up for the host's hp now: in
-- spec.shield's phase, its script started (the shield is its own decal).
function HR.shield_ready(e, spec)
  local sh = e.shield
  return spec.shield ~= nil and e.phase == spec.shield and type(sh) == "table"
    and type(sh.health) == "table"
    and type(e.main_script) == "table" and e.main_script.co ~= nil
end

-- Client: a due held shield hp h (TASK-275 review). Set in the copy's own
-- stint h.r; dropped as late once the copy has left that stint (an older
-- round, or the same one no longer in the phase: its y_power has ended);
-- held for a later stint; dropped as the others are (unknown, stale, gone).
-- Returns why it is done, or nil to keep it.
function HR.shield_release(h, store, now)
  local st = M._boss_stats
  local e = store.entities[h.eid]
  local spec = boss_copy_spec(e, store)
  local why
  if spec and spec.shield then
    local round = HR.shield_round(e, spec)
    if h.r < round or (h.r == round and e.phase ~= spec.shield) then
      why = "sh_late"
    elseif h.r == round and HR.shield_ready(e, spec) then
      HR.boss_set(e, spec, h)
      why = h.untimed and "untimed" or (h.k == now + 1 and "on_time" or "late")
      st.set, st.sh_set = st.set + 1, st.sh_set + 1
      st[why] = st[why] + 1
      log.debug("[BOSS_SIGNAL] client set shield %s r=%d on id=%d at tick %d k=%d (%s)",
        tostring(h.hp), h.r, h.eid, now, h.k, why)
      return why
    end
  elseif type(e) == "table" then
    why = "unknown"
  end
  if not why and now + 1 - h.k > M.BOSS_WAIT_MAX_TICKS then why = spec and "stale" or "gone" end
  if not why then return nil end
  st[why] = st[why] + 1
  local out = why == "sh_late" and log.debug or boss_log
  out("[BOSS_SIGNAL] client dropped shield r=%d for id=%s at tick %d k=%d: %s", h.r,
    tostring(h.eid), now, h.k, why)
  return why
end

-- Client: write held signal h on copy e (boss_waits_for said yes). A shield
-- hp goes on its shield, but never raises one already broken here (it
-- would come up again). A powers read takes the host's phase_params with
-- M.MUTED_CHANCES (the host's chances are never sent); with picks_off a
-- fight read mutes the copy's own fight_rounds (its level's,
-- LEVEL_COPY_FIELDS) the same way. So the copy's casts pick only towers,
-- whose modifiers host_authority drops (TASK-275).
function HR.boss_set(e, spec, h)
  if h.s == "shield" then   -- never above the copy's own hp_max (S275-2)
    local sh = e.shield.health
    local mx = sh.hp_max
    if not finite_number(mx) then return end
    if h.hp <= 0 or (type(sh.hp) == "number" and sh.hp > 0) then sh.hp = math.min(h.hp, mx) end
    return
  end
  local chances = spec.picks_off and M.MUTED_CHANCES or nil
  if type(h.p) == "table" then   -- the host's chances never come: muted here
    local p = h.p
    e.phase_params = { h.s, 0, p[1], p[2], p[3], M.MUTED_CHANCES, p[4] }
  end
  if chances and h.s == "fight" and type(e.fight_rounds) == "table"
      and not e._mp_rounds_muted then
    local rounds = {}
    for i, r in ipairs(e.fight_rounds) do
      local c = {}
      if type(r) == "table" then
        for j = 1, 9 do c[j] = r[j] end
        c[4] = chances
      end
      rounds[i] = c
    end
    e.fight_rounds, e._mp_rounds_muted = rounds, true
  end
  e.phase_signal = h.s
end

-- Client: bsig's own fields (TASK-275). A shield signal (some boss in this
-- game sends one) has a finite hp in range, a whole round 1..MAX_SHIELD_ROUNDS
-- and no p; any other has no hp and no r. p comes exactly with the signals
-- some boss here lists in params (S275-1): 4 finite numbers, shield hp and
-- shield duration (s) at least PARAM_MIN (S275-2), cooldowns from 0.
function HR.boss_fields_ok(ev)
  local shield, params = false, false
  for tn, spec in pairs(M.BOSS_SIGNALS) do
    if boss_spec(tn) then
      shield = shield or spec.shield ~= nil
      params = params or (spec.params ~= nil and spec.params[ev.s] == true)
    end
  end
  if ev.s == "shield" then
    local r = ev.r
    return shield and ev.p == nil and finite_number(ev.hp)
      and math.abs(ev.hp) <= M.SHIELD_HP_LIMIT and finite_number(r) and r == math.floor(r)
      and r >= 1 and r <= M.MAX_SHIELD_ROUNDS
  end
  if ev.hp ~= nil or ev.r ~= nil then return false end
  local p = ev.p
  if p == nil then return not params end
  if not params or type(p) ~= "table" or #p ~= 4 then return false end
  for i = 1, 4 do
    local lo = (i == 1 or i == 4) and M.PARAM_MIN or 0
    local lim = i == 1 and M.SHIELD_HP_LIMIT or M.PARAM_LIMIT
    if not finite_number(p[i]) or p[i] < lo or p[i] > lim then return false end
  end
  return true
end

-- Client: a bsig event from a batch (event_ok has checked it). A stamp
-- outside the trust window, or none, is due now. A full hold drops it.
local function apply_boss_signal(ev, store)
  local now = store.tick or 0
  local k, untimed = ev.k, nil
  if k == nil or not k_in_window(k, now) then k, untimed = now + 1, true end
  local st = M._boss_stats
  -- One shield hp held per copy and round: a newer one takes its place
  -- (TASK-275), so a host far ahead never fills the hold with them, and is
  -- counted. Never a held break: the copy's y_power ends on it. Its k is the
  -- newer one's: an older k would set the newer hp before the host's tick.
  local last = M._boss_held[#M._boss_held]
  if ev.s == "shield" and last and last.s == "shield" and last.eid == ev.eid
      and last.r == ev.r and last.hp > 0 then
    last.k, last.hp, last.untimed = k, ev.hp, untimed
    st.sh_replaced = st.sh_replaced + 1
    release_boss_signals(store)
    return
  end
  if #M._boss_held >= M.MAX_HELD_BOSS_SIGNALS then
    st.overflow = st.overflow + 1
    boss_log("[BOSS_SIGNAL] client dropped %s for id=%s at tick %d: hold full", tostring(ev.s),
      tostring(ev.eid), now)
    return
  end
  M._boss_held[#M._boss_held + 1] = { eid = ev.eid, s = ev.s, k = k, untimed = untimed,
    hp = ev.hp, p = ev.p, r = ev.r }
  if #M._boss_held > st.held_max then st.held_max = #M._boss_held end
  release_boss_signals(store)
end

-- Client: the level script's blocked boss takes the copy's phase.
local function follow_boss_phase(store)
  local c = M._boss_copy
  if type(c) ~= "table" or store.entities[c.id] ~= c then return end
  local b = level_boss(store)
  if not b or b == c or b.template_name ~= c.template_name then return end
  if type(b.id) == "number" and store.entities[b.id] == b then return end
  if phase_list(b.template_name) then return end   -- lph has the host's (TASK-174)
  if b.phase ~= c.phase then
    b.phase = c.phase
    local st = M._boss_stats
    st.follows = st.follows + 1
    boss_log("[BOSS_SIGNAL] client level script's %s sees phase %s (copy id=%d, tick %d)",
      tostring(b.template_name), tostring(c.phase), c.id, store.tick or -1)
  end
end

-- Client: the copy back in its tower pose once a host castle cast's hold
-- has ended, as the host's script does at the cast's end (GS:5290-5292,
-- :5317-5319). The copy's own casts and castle taunts are off, so nothing
-- else ends the cast's last frame. Also in pre_battle: when the cast came
-- later than the host's descend, the copy reads descend in the pass that
-- ends the hold, so it leaves castle still on spellDown while the host's
-- stands in idleDown. A looped start keeps the cast's ts (U.animation_start,
-- all/utils.lua:232-237), so the frame is the host's.
local function boss_pose_after_cast(store)
  local c = M._boss_copy
  if type(c) ~= "table" or store.entities[c.id] ~= c or not level_boss(store) then return end
  local spec = boss_spec(c.template_name)
  local ac = spec and spec.after_cast
  if not ac or c.phase == nil or not ac.phases[c.phase] then return end
  local s = type(c.render) == "table" and type(c.render.sprites) == "table"
    and c.render.sprites[1]
  if type(s) ~= "table" or s.name ~= ac.from then return end
  local f = c._mp_anim_freeze_until
  if f ~= nil and (store.tick_ts or 0) < f then return end
  local U = package.loaded["utils"] or package.loaded["all.utils"]
  local start = M._original_animation_start or (U and U.animation_start)
  if type(start) ~= "function" then return end
  start(c, ac.to, nil, store.tick_ts, true)
  local st = M._boss_stats
  st.poses = st.poses + 1
  log.debug("[BOSS_SIGNAL] client copy id=%d back to %s at tick %d (phase %s)", c.id, ac.to,
    store.tick or -1, tostring(c.phase))
end

-- Client, end of the health pass of tick T: signals due at T + 1, then the
-- level script's boss, then the copy's pose after a cast. A tick that went
-- back (a new store) drops the held.
local function boss_after_health(store)
  local now = store.tick or 0
  local last = M._boss_last_tick
  M._boss_last_tick = now
  if last ~= nil and now < last and #M._boss_held > 0 then
    local st = M._boss_stats
    st.gone = st.gone + #M._boss_held
    boss_log("[BOSS_SIGNAL] client dropped %d held signals: tick went back", #M._boss_held)
    M._boss_held = {}
  end
  local c = M._boss_copy
  local cspec = boss_copy_spec(c, store)
  if cspec and cspec.shield then HR.shield_round(c, cspec) end   -- each tick, as the host's
  if #M._boss_held > 0 then release_boss_signals(store) end
  -- A host death on a copy that still waits for its on_death signal
  -- (TASK-272): the signal now, read in the next main_script pass.
  if cspec and cspec.on_death and c._mp_host_dead and store.entities[c.id] == c
      and boss_waits_for(c, cspec, cspec.on_death) then
    c.phase_signal = cspec.on_death
    local st = M._boss_stats
    st.death_set = st.death_set + 1
    boss_log("[BOSS_SIGNAL] client set %s on id=%d %s at tick %d: the host's death came "
      .. "first (phase %s)", tostring(cspec.on_death), c.id, tostring(c.template_name), now,
      tostring(c.phase))
  end
  follow_boss_phase(store)
  boss_pose_after_cast(store)
  jt_after_health(store)   -- J.T.'s dying (TASK-120)
  HR.est_after_health(store)   -- sleeps and holds (TASK-272)
end

--- Client, from host_authority as it inserts a host-spawned enemy: a listed
--- boss's copy is the one the level script's boss follows. Its castle taunts
--- (on its own random timer, GS:5369, :5399-5405) are switched off, so it is
--- never in one when the host's descend comes; the welcome and pre_battle
--- taunts run on fixed timers on both sides (GS:5351-5363, :5427-5428).
function M.note_boss_copy(entity)
  if M._is_host or type(entity) ~= "table" then return false end
  -- J.T. (TASK-120): the copy his dying follows (jt_dying_target).
  if entity.template_name == M.JT_TEMPLATE then
    M._jt_copy = entity
    boss_log("[JT_DYING] client copy id=%s eb_jt: its dying follows the host's",
      tostring(entity.id))
    return true
  end
  if not boss_spec(entity.template_name) then
    return false
  end
  M._boss_copy = entity
  local t = entity.taunts
  if type(t) == "table" then t.delay_min, t.delay_max = M.MUTED_COOLDOWN, M.MUTED_COOLDOWN end
  -- host_authority drops the modifiers its own picks make (TASK-275).
  if boss_spec(entity.template_name).picks_off then entity._mp_own_mods_off = true end
  boss_log("[BOSS_SIGNAL] client copy id=%s %s: its phases follow the host's signals, own "
    .. "castle taunts off", tostring(entity.id), tostring(entity.template_name))
  return true
end

--------------------------------------------------------------------------------
-- Level enemies that sleep, and bosses that stand for a host-only attack
-- (TASK-272)
--
-- KR1 level 20 makes Cerberus with `sleeping = true` (data/levels/
-- level20.lua:22-36) and clears it once the last group starts (:40-46). His
-- script sleeps, immune, while it is set (GS:4664-4684). Spawn data carries
-- no such field, so his copy walked from its first tick. Now the host's
-- spawn of a listed sleeper carries `sl`, its copy sleeps as the level made
-- it (sleep_copy), and the host sends `est` {eid, s = "wake", k} with k = T,
-- the tick whose level pass cleared it: his script reads it in the
-- main_script pass of that same tick (all/game.lua:43-62). The client clears
-- it at the end of its health pass of T - 1.
-- The Frontiers leviathan stops while its tentacles are out (GSC:10101-
-- 10129): from the pass its attack starts to the pass it resets the
-- attack's ts and walks on. Its copy's attack is off (HOST_ONLY_ATTACKS), so
-- the host sends "hold" at the first tick of that wait and "go" at the tick
-- it walks again, and the client keeps the copy's script frozen in between
-- (at most HOLD_MAX_TICKS; a death ends it too).
-- Receipt: a host id, a listed verb, k whole or none (else due now), the
-- trust window; held at most MAX_HELD_EST, applied now when full. Each
-- applies only to a live host copy of a listed template in the state it
-- names (asleep for wake, a hold for go); anything else is dropped.
--------------------------------------------------------------------------------
M.LEVEL_SLEEPERS = { enemy_demon_cerberus = { flip_x = true } }   -- level20.lua:25-34
M.HOLD_ATTACKS = { eb_leviathan = 1 }   -- attacks.list index; its wait GSC:10101-10129
M.EST_VERBS = { wake = true, hold = true, go = true }
M.MAX_EST_TRACKED = 8          -- host: listed enemies followed at once; the oldest goes
M.EST_UNSEEN_MAX_TICKS = 600   -- host: one never inserted is no longer followed
M.MAX_HELD_EST = 16            -- client: held est events; when full, applied now
M.MAX_EST_HOLDS = 4            -- client: copies held at once
M.HOLD_MAX_TICKS = 1800        -- client: a hold with no go ends after 30 s
M._est_tracked = {}            -- host: {e, sl, hold, at, seen, held} per listed enemy
M._est_held = {}               -- client: est events in host order
M._est_holds = {}              -- client: [id] = {e, til}
M._est_hold_n = 0
M._est_last_tick = nil         -- client tick at the last release (restart check)

--- Host, from host_authority as it captures a spawn: a listed sleeper or
--- holding boss is followed. Returns true when its copy must sleep (`sl`).
function M.note_level_enemy(entity)
  if not M._is_host or type(entity) ~= "table" or type(entity.id) ~= "number" then
    return false
  end
  local tn = entity.template_name
  local sl = entity.sleeping == true and M.LEVEL_SLEEPERS[tn] ~= nil
  local hold = M.HOLD_ATTACKS[tn]
  if not sl and not hold then return false end
  local list = M._est_tracked
  if #list >= M.MAX_EST_TRACKED then table.remove(list, 1) end
  local store = M._lockstep and M._lockstep.store
  list[#list + 1] = {e = entity, sl = sl, hold = hold, at = store and store.tick or 0}
  return sl
end

--- Client, from host_authority as it inserts a host copy whose spawn
--- carries `sl`: the copy sleeps as the level made the host's
--- (level20.lua:25-34), so its script starts asleep.
function M.sleep_copy(entity)
  if M._is_host or type(entity) ~= "table" or not entity.enemy then return false end
  local spec = M.LEVEL_SLEEPERS[entity.template_name]
  if not spec then return false end
  entity.sleeping = true
  entity.ignore_seen_tracker = true
  local s = type(entity.render) == "table" and type(entity.render.sprites) == "table"
    and entity.render.sprites[1]
  if spec.flip_x and type(s) == "table" then s.flip_x = true end
  local P = package.loaded["path_db"]
  if type(entity.motion) == "table" and type(entity.nav_path) == "table" and type(P) == "table"
      and type(P.node_pos) == "function" then
    local ok, pos = pcall(P.node_pos, P, entity.nav_path)
    if ok and type(pos) == "table" then entity.motion.forced_waypoint = pos end
  end
  boss_log("[LEVEL_SLEEP] client copy id=%s %s sleeps as the host's", tostring(entity.id),
    tostring(entity.template_name))
  return true
end

function HR.est_send(e, s, k)
  push_event({ t = "est", eid = e.id, s = s, k = k })
  local st = M._boss_stats
  st.est_sent = st.est_sent + 1
  boss_log("[LEVEL_SLEEP] host sent %s for id=%d %s k=%d", s, e.id, tostring(e.template_name),
    k)
end

-- Host, end of the health pass of tick T: a followed sleeper whose level
-- cleared `sleeping` in this tick (wake, k = T), and a holding boss whose
-- attack wait started or ended in this tick's main_script pass (k = T).
function HR.est_capture(store)
  local list = M._est_tracked
  if #list == 0 then return end
  local tick, ts = store.tick, store.tick_ts
  if type(tick) ~= "number" or type(ts) ~= "number" then return end
  local keep = {}
  for i = 1, #list do
    local r = list[i]
    local e = r.e
    local here = store.entities[e.id] == e
    if here then r.seen = true end
    local alive = here and type(e.health) == "table" and not e.health.dead
    if alive then
      if r.sl and e.sleeping ~= true then
        r.sl = false
        HR.est_send(e, "wake", tick)
      end
      if r.hold then
        local a = type(e.attacks) == "table" and type(e.attacks.list) == "table"
          and e.attacks.list[r.hold]
        local on = e.phase == "loop" and type(a) == "table" and type(a.ts) == "number"
          and type(a.cooldown) == "number" and ts - a.ts > a.cooldown
        if on ~= (r.held == true) then
          r.held = on
          HR.est_send(e, on and "hold" or "go", tick)
        end
      end
      if r.sl or r.hold then keep[#keep + 1] = r end
    elseif not r.seen and tick - r.at <= M.EST_UNSEEN_MAX_TICKS then
      keep[#keep + 1] = r   -- queued, not inserted yet
    end
  end
  M._est_tracked = keep
end

function HR.est_drop(h, why, now)
  local st = M._boss_stats
  st.est_dropped = st.est_dropped + 1
  boss_log("[LEVEL_SLEEP] client dropped %s for id=%s at tick %d k=%d: %s", tostring(h.s),
    tostring(h.eid), now, h.k, why)
end

-- Client: one due est on its copy. "set", or a drop reason, or nil while
-- no entity has its id yet.
function HR.est_apply(h, store, now)
  local e = store.entities[h.eid]
  if type(e) ~= "table" then return nil end
  if not e.enemy or not e._host_spawned or e.pending_removal or type(e.health) ~= "table"
      or e.health.dead then
    return "unknown"
  end
  local tn = e.template_name
  if h.s == "wake" then
    if not M.LEVEL_SLEEPERS[tn] or e.sleeping ~= true then return "unknown" end
    e.sleeping = nil
  elseif h.s == "hold" then
    if not M.HOLD_ATTACKS[tn] then return "unknown" end
    -- A repeated hold keeps its deadline (S272-1): HOLD_MAX_TICKS bounds
    -- each hold/go pair, so a host that never sends go can't freeze it longer.
    if not M._est_holds[e.id] then
      if M._est_hold_n >= M.MAX_EST_HOLDS then return "overflow" end
      M._est_hold_n = M._est_hold_n + 1
      M._est_holds[e.id] = {e = e, til = now + M.HOLD_MAX_TICKS}
    end
    e._mp_anim_freeze_until = (store.tick_ts or 0) + 1.5 * (tonumber(store.tick_length) or 0)
  else
    if not M._est_holds[e.id] then return "unknown" end
    M._est_holds[e.id] = nil
    M._est_hold_n = M._est_hold_n - 1
    e._mp_anim_freeze_until = nil
  end
  local why = h.untimed and "untimed" or (h.k == now + 1 and "on_time" or "late")
  local st = M._boss_stats
  st.est_set = st.est_set + 1
  st["est_" .. why] = st["est_" .. why] + 1
  boss_log("[LEVEL_SLEEP] client set %s on id=%d %s at tick %d k=%d (%s)", h.s, h.eid,
    tostring(tn), now, h.k, why)
  return "set"
end

-- Client: each held est due by the next main_script pass, in host order
-- per id. One whose id names no entity is kept up to BOSS_WAIT_MAX_TICKS.
function HR.est_release(store)
  local now = store.tick or 0
  local keep, waiting = {}, {}
  for i = 1, #M._est_held do
    local h = M._est_held[i]
    local done
    if not waiting[h.eid] and h.k <= now + 1 then
      done = HR.est_apply(h, store, now)
      if done == nil and now + 1 - h.k > M.BOSS_WAIT_MAX_TICKS then done = "gone" end
      if done ~= nil and done ~= "set" then HR.est_drop(h, done, now) end
    end
    if done == nil then
      keep[#keep + 1] = h
      waiting[h.eid] = true
    end
  end
  M._est_held = keep
end

-- Client: an est event from a batch (event_ok has checked it). With the
-- hold full it is applied now, unless its id has one held: then it is
-- dropped, never applied ahead of that id's earlier events (S272-2, as
-- lph S172-2).
function HR.apply_est(ev, store)
  local now = store.tick or 0
  local k, untimed = ev.k, nil
  if k == nil or not k_in_window(k, now) then k, untimed = now + 1, true end
  local h = {eid = ev.eid, s = ev.s, k = k, untimed = untimed}
  if #M._est_held >= M.MAX_HELD_EST then
    for i = 1, #M._est_held do
      if M._est_held[i].eid == h.eid then return HR.est_drop(h, "overflow", now) end
    end
    local done = HR.est_apply(h, store, now)
    if done ~= "set" then HR.est_drop(h, done or "gone", now) end
    return
  end
  M._est_held[#M._est_held + 1] = h
  HR.est_release(store)
end

-- Client, end of the health pass of tick T: the due est events, then every
-- held copy stays frozen through the main_script pass of T + 1. A tick that
-- went back (a restart or a new store) drops them all.
function HR.est_after_health(store)
  local now = store.tick or 0
  local last = M._est_last_tick
  M._est_last_tick = now
  if last ~= nil and now < last then
    for _, r in pairs(M._est_holds) do r.e._mp_anim_freeze_until = nil end
    M._est_held, M._est_holds, M._est_hold_n = {}, {}, 0
  end
  if #M._est_held > 0 then HR.est_release(store) end
  if M._est_hold_n == 0 then return end
  local until_ts = (store.tick_ts or 0) + 1.5 * (tonumber(store.tick_length) or 0)
  for id, r in pairs(M._est_holds) do
    local e = r.e
    if store.entities[id] ~= e or type(e.health) ~= "table" or e.health.dead or now >= r.til then
      M._est_holds[id] = nil
      M._est_hold_n = M._est_hold_n - 1
      e._mp_anim_freeze_until = nil
      if now >= r.til then
        local st = M._boss_stats
        st.est_expired = st.est_expired + 1
        boss_log("[LEVEL_SLEEP] client hold of id=%d %s ended with no go at tick %d", id,
          tostring(e.template_name), now)
      end
    else
      e._mp_anim_freeze_until = until_ts
    end
  end
end

--------------------------------------------------------------------------------
-- Plant blocks (TASK-280)
--
-- KRO's gnoll blighter (2026 kr3 game_scripts.lua :9494-9582) blocks a plant
-- on its own timer (timed_attacks.list[1], cooldown 5 s): ready_to_wither
-- lists the plants in range that are not blocked by table.filter over
-- store.entities (:9506, pairs order), the cast plays attackPlants, and after
-- cast_time it inserts mod_gnoll_blighter on plants[1] (:9537-9543). That
-- modifier sets plant.blocked for 4.9 s (:17413-17453), and the blossom,
-- pumpkin and tree stop while it is set (:14398, :14413, :14638, :14653,
-- :15139), so a tap works on one side and not the other. The client's copy
-- ran that script itself: its own plant and its own timing (WARDEN-124 note
-- 1, TASK-269 Log). Now its timed attack is off (HOST_ONLY_TIMED) and it
-- stands for the host's cast (ENEMY_CAST_ANIMS). The host sends each block
-- its blighter makes as `pblk` {eid = the blighter's host id, tn = the
-- plant's template, x, y = the plant's place, k = T + 1}: the host's
-- modifier, queued in T's main_script pass, goes in at the start of T + 1.
-- The client queues the game's mod_gnoll_blighter on its plant at that
-- place at the end of its health pass of T (or on arrival when late), so
-- it goes in at T + 1 too, and the game's own modifier script runs the
-- block. Plants never move and are never removed (WARDEN-124 round 1), so
-- the place names the same plant on both sides; ids are not shared.
--------------------------------------------------------------------------------

M.PLANT_BLOCK_MOD = "mod_gnoll_blighter"
M.MAX_HELD_PBLK = 16       -- client: held blocks; when full, applied at once
M.MAX_PBLK_PER_TICK = 8    -- client: blocks queued in one tick, then dropped
-- client: plant lookups (a store scan each) in one tick, set or not (S280-1)
M.MAX_PBLK_LOOKUPS_PER_TICK = 16
M.PBLK_PLACE_EPS = 1       -- client: px between the host's place and this side's plant
M.PBLK_PLACE_LIMIT = 100000
M.PBLK_LOG_MAX = 12        -- [PLANT_BLOCK] info lines per level entry, then debug

function HR.new_pblk_stats()
  return {sent = 0, set = 0, on_time = 0, late = 0, untimed = 0, dropped = 0, held_max = 0,
    lines = 0, logged = false}
end
M._pblk_stats = HR.new_pblk_stats()
M._pblk_held = {}          -- client: pblk events in arrival order
M._pblk_last_tick = nil    -- client tick at the last release (restart check)
M._pblk_tick, M._pblk_tick_n = nil, 0
M._pblk_look_n = 0         -- client: plant lookups in tick M._pblk_tick

function HR.pblk_log(fmt, ...)
  local st = M._pblk_stats
  st.lines = st.lines + 1
  local out = st.lines <= M.PBLK_LOG_MAX and log.info or log.debug
  out(fmt, ...)
end

--- Host, from host_authority as modifier m is queued in tick T on target:
--- a blighter's block on a plant is sent (TASK-280). True when sent.
function M.capture_plant_block(m, target, tick)
  if not M._is_host or type(m) ~= "table" or m.template_name ~= M.PLANT_BLOCK_MOD
      or type(target) ~= "table" or type(target.plant) ~= "table"
      or type(target.template_name) ~= "string" or type(tick) ~= "number" then
    return false
  end
  local p = target.pos
  if type(p) ~= "table" or not finite_number(p.x) or not finite_number(p.y) then
    return false
  end
  local src = type(m.modifier) == "table" and m.modifier.source_id or nil
  if type(src) ~= "number" then src = nil end
  push_event({ t = "pblk", eid = src, tn = target.template_name, x = p.x, y = p.y, k = tick + 1 })
  local st = M._pblk_stats
  st.sent = st.sent + 1
  HR.pblk_log("[PLANT_BLOCK] host sent %s on %s at (%.0f,%.0f) by id=%s k=%d", M.PLANT_BLOCK_MOD,
    target.template_name, p.x, p.y, tostring(src), tick + 1)
  return true
end

-- Client: this side's plant of template h.tn at the host's place, or nil.
function HR.pblk_plant(store, h)
  local eps = M.PBLK_PLACE_EPS
  for _, e in pairs(store.entities) do
    if type(e) == "table" and e.template_name == h.tn and type(e.plant) == "table"
        and not e.pending_removal then
      local p = e.pos
      if type(p) == "table" and finite_number(p.x) and finite_number(p.y)
          and math.abs(p.x - h.x) <= eps and math.abs(p.y - h.y) <= eps then
        return e
      end
    end
  end
  return nil
end

function HR.pblk_drop(h, why, now)
  local st = M._pblk_stats
  st.dropped = st.dropped + 1
  HR.pblk_log("[PLANT_BLOCK] client dropped the block of %s at (%.0f,%.0f) at tick %d k=%d: %s",
    tostring(h.tn), h.x, h.y, now, h.k, why)
end

-- Client: queue the game's modifier on the plant (it goes in at now + 1).
-- "set" or a drop reason.
function HR.pblk_apply(h, store, now)
  if M._pblk_tick ~= now then M._pblk_tick, M._pblk_tick_n, M._pblk_look_n = now, 0, 0 end
  if M._pblk_tick_n >= M.MAX_PBLK_PER_TICK then return "rate" end
  if M._pblk_look_n >= M.MAX_PBLK_LOOKUPS_PER_TICK then return "lookups" end
  M._pblk_look_n = M._pblk_look_n + 1
  local plant = HR.pblk_plant(store, h)
  if not plant then return "no plant there" end
  local E = package.loaded["entity_db"]
  local simulation = M._lockstep and M._lockstep.simulation
  local m = type(E) == "table" and E:create_entity(M.PLANT_BLOCK_MOD) or nil
  if type(m) ~= "table" or type(m.modifier) ~= "table" or not simulation then
    return "no modifier"
  end
  m.modifier.target_id = plant.id
  local src = h.eid ~= nil and store.entities[h.eid] or nil
  if type(src) == "table" and src._host_spawned then m.modifier.source_id = src.id end
  m._mp_filtered = true   -- as a proj copy: past host_authority's insert filter
  if not HR.queue_host_copy(simulation, m) then return "insert hook off" end
  M._pblk_tick_n = M._pblk_tick_n + 1
  local why = h.untimed and "untimed" or (h.k == now + 1 and "on_time" or "late")
  local st = M._pblk_stats
  st.set = st.set + 1
  st[why] = st[why] + 1
  HR.pblk_log("[PLANT_BLOCK] client set %s on %s id=%d at (%.0f,%.0f) at tick %d k=%d (%s)",
    M.PLANT_BLOCK_MOD, h.tn, plant.id, h.x, h.y, now, h.k, why)
  return "set"
end

-- Client: each held block due by the next tick's inserts.
function HR.pblk_release(store)
  local now = store.tick or 0
  local keep = {}
  for i = 1, #M._pblk_held do
    local h = M._pblk_held[i]
    if h.k <= now + 1 then
      local done = HR.pblk_apply(h, store, now)
      if done ~= "set" then HR.pblk_drop(h, done, now) end
    else
      keep[#keep + 1] = h
    end
  end
  M._pblk_held = keep
end

-- Client: a pblk event from a batch (event_ok has checked it). A stamp
-- outside the trust window, or none, is due now. With the hold full it is
-- applied at once.
function HR.apply_pblk(ev, store)
  local now = store.tick or 0
  local k, untimed = ev.k, nil
  if k == nil or not k_in_window(k, now) then k, untimed = now + 1, true end
  local h = {eid = ev.eid, tn = ev.tn, x = ev.x, y = ev.y, k = k, untimed = untimed}
  if #M._pblk_held >= M.MAX_HELD_PBLK then
    local done = HR.pblk_apply(h, store, now)
    if done ~= "set" then HR.pblk_drop(h, done, now) end
    return
  end
  M._pblk_held[#M._pblk_held + 1] = h
  local st = M._pblk_stats
  if #M._pblk_held > st.held_max then st.held_max = #M._pblk_held end
  HR.pblk_release(store)
end

-- Client, end of the health pass of tick T: the blocks due at T + 1. A tick
-- that went back (a restart or a new store) drops the held ones.
function HR.pblk_after_health(store)
  local now = store.tick or 0
  local last = M._pblk_last_tick
  M._pblk_last_tick = now
  if last ~= nil and now < last and #M._pblk_held > 0 then
    for _, h in ipairs(M._pblk_held) do HR.pblk_drop(h, "tick went back", now) end
    M._pblk_held = {}
  end
  if #M._pblk_held > 0 then HR.pblk_release(store) end
end

--- The level's [PLANT_BLOCK] line per side (from log_boss_total).
function M.plant_block_total(reason)
  local st = M._pblk_stats
  if st.logged then return end
  if M._is_host then
    if st.sent == 0 then return end
    st.logged = true
    log.info("[PLANT_BLOCK] host level end (%s): sent=%d", tostring(reason), st.sent)
  else
    if st.set + st.dropped == 0 then return end
    st.logged = true
    log.info("[PLANT_BLOCK] client level end (%s): set=%d on_time=%d late=%d untimed=%d "
      .. "dropped=%d held_max=%d", tostring(reason), st.set, st.on_time, st.late, st.untimed,
      st.dropped, st.held_max)
  end
end

--- New counts and an empty hold (level entry, restart).
function M.plant_block_reset()
  M._pblk_stats = HR.new_pblk_stats()
  M._pblk_held = {}
  M._pblk_last_tick = nil
  M._pblk_tick, M._pblk_tick_n = nil, 0
  M._pblk_look_n = 0
end

--------------------------------------------------------------------------------
-- Level phase waits (TASK-172 Frontiers, TASK-174 Origins)
--
-- Five KRF level scripts wait on the phase of an enemy they insert (2026
-- kr2/data/levels): L06 `self.boss.phase ~= "loop"` (level06.lua:249), L10
-- `while not e.phase` on its sacrifice (level10.lua:387), L15 "loop",
-- "death-animation", "dead" (level15.lua:368, :380, :392), L18 "loop", "dead"
-- (level18.lua:773, :820), L21 "fight", "angry", "dead" (level21.lua:1562,
-- :1573, :1583). The enemy's own script sets that phase
-- (M.LEVEL_PHASE_WAITS). On the client the level's enemy is its own, which
-- host_authority blocks, so no script ever runs on it and the level script
-- waits for good: curtains down, GUI hidden, no victory. The L18 and L21
-- loops also end once `store.entities[self.boss.id]` is gone; the blocked
-- object is in no store, so when it is bound (below) it takes the host id,
-- which here names the host's copy, and those loops end as the host's do.
-- The host follows each listed enemy it inserts and, when its phase changed
-- in a tick T (its main_script pass), sends `lph` {eid = host id, tn, ph,
-- k = T + 1}: the host's level pass reads it at T + 1, before main_script
-- (all/game.lua order: level, ..., main_script, ..., health). The client
-- keeps its own blocked enemies of those templates and writes ph on one at
-- the end of its health pass of k - 1, so its level script reads it in the
-- same pass. A host id binds to this side's oldest unbound one of its
-- template at its first due event. Writing `phase` and `id` on an object
-- that is in no store changes nothing else.
-- Origins (TASK-174): all six boss levels wait the same way (level06.lua:160,
-- :171, :175; level11.lua:707, :726, :738; level15.lua:316, :328, :340;
-- level18.lua:38, :52, :60, :71; level20.lua:60; level22.lua:64), and
-- level20.lua:47 / level22.lua:51 and L11's y_boss_wave (level11.lua:821,
-- TASK-273) also wait on `boss.health.dead`: the host
-- sends it as lph `hd` (M.LEVEL_DEAD_WAITS), set in its health pass of T and
-- read from T + 1 like a phase. The bosses' own scripts also read fields
-- their level set after create (M.LEVEL_COPY_FIELDS); the host's copy takes
-- them from this side's blocked boss at insert (note_phase_copy), and
-- eb_drow_queen and eb_bram get the level's signals as bsig (BOSS_SIGNALS,
-- read mode).
--------------------------------------------------------------------------------

local function level_phase_on()
  return per_game(M.LEVEL_PHASE_WAITS) ~= nil
end

-- A host id as host_id_ok takes it (S174-1: a copy's spawn id binds a waiter).
local function phase_copy_id_ok(v)
  return type(v) == "number" and v == math.floor(v) and v >= 1 and v <= M.MAX_HOST_ID
end

-- The copy-field list of a level enemy (M.LEVEL_COPY_ENEMIES) of this game, or nil.
local function copy_enemy_fields(tn)
  local t = per_game(M.LEVEL_COPY_ENEMIES)
  return t and type(tn) == "string" and t[tn] or nil
end

local function nav_pi(e)
  return type(e.nav_path) == "table" and e.nav_path.pi or nil
end

-- Client: this side's own blocked level enemy of M.LEVEL_COPY_ENEMIES is
-- kept, as the source of its host copy's fields (TASK-219). True if kept.
local function note_copy_source(entity, tick)
  if M._is_host or not copy_enemy_fields(entity.template_name) then return false end
  local list = M._copy_sources
  if #list >= M.MAX_COPY_SOURCES then
    table.remove(list, 1)   -- one removal from at most 8
  end
  list[#list + 1] = {e = entity, tn = entity.template_name, pi = nav_pi(entity),
    tick = type(tick) == "number" and tick or 0}
  return true
end

-- Client: a host copy of a M.LEVEL_COPY_ENEMIES enemy takes its fields from
-- the oldest kept own one with its template and nav_path.pi, which is then
-- used up. Kept ones older than COPY_SOURCE_MAX_TICKS, or from a later tick
-- (a restart), go first. True if the fields were set.
local function take_copy_source(entity, fields, store)
  local now = type(store.tick) == "number" and store.tick or 0
  local tn, pi = entity.template_name, nav_pi(entity)
  local keep, src = {}, nil
  for i = 1, #M._copy_sources do
    local s = M._copy_sources[i]
    local fresh = s.tick <= now and now - s.tick <= M.COPY_SOURCE_MAX_TICKS
    if fresh and not src and s.tn == tn and s.pi == pi then
      src = s
    elseif fresh then
      keep[#keep + 1] = s
    end
  end
  M._copy_sources = keep
  if not src then
    boss_log("[LEVEL_COPY] client copy id=%s %s pi=%s: no own blocked one, fields not set",
      tostring(entity.id), tostring(tn), tostring(pi))
    return false
  end
  for i = 1, #fields do
    local f = fields[i]
    if src.e[f] ~= nil then entity[f] = src.e[f] end
  end
  boss_log("[LEVEL_COPY] client copy id=%s %s pi=%s takes %d fields from its own blocked one",
    tostring(entity.id), tostring(tn), tostring(pi), #fields)
  return true
end

--- From host_authority as it lets a synced enemy in (host) or blocks one
--- (client): a listed enemy of this game is followed (host) or kept as the one
--- the level script waits on (client). Returns true when kept. `store` is the
--- inserting simulation's: M.init keeps this level's tick-1 notes by it (W9).
function M.note_phase_enemy(entity, tick, store)
  if type(entity) ~= "table" then return false end
  if note_copy_source(entity, tick) then return true end
  if not level_phase_on() then return false end
  local tn = entity.template_name
  if not phase_list(tn) then return false end
  local host = M._is_host
  local list = host and M._phase_tracked or M._phase_waiters
  for i = 1, #list do
    if list[i].e == entity then return true end
  end
  local st = M._phase_stats
  if #list >= (host and M.MAX_PHASE_TRACKED or M.MAX_PHASE_WAITERS) then
    table.remove(list, 1)   -- one removal from at most 8
    st.evicted = st.evicted + 1
  end
  if host then
    list[#list + 1] = {e = entity, seen = false, store = store}
    st.tracked = st.tracked + 1
  else
    list[#list + 1] = {e = entity, tn = tn, tick = type(tick) == "number" and tick or 0,
      store = store}
    st.waiters = st.waiters + 1
  end
  boss_log("[LEVEL_PHASE] %s %s id=%s at tick %s: the level script waits on its phase",
    host and "host follows" or "client keeps own blocked", tn, tostring(entity.id),
    tostring(tick))
  return true
end

-- Host, end of each health pass (tick T): a phase set by a followed
-- enemy's script in this tick goes to the client, read from T + 1.
local function capture_level_phases(store)
  local list = M._phase_tracked
  local tick = store.tick
  if #list == 0 or type(tick) ~= "number" then return end
  local st = M._phase_stats
  local keep = {}
  for i = 1, #list do
    local t = list[i]
    local e = t.e
    if type(e.id) == "number" and store.entities[e.id] == e then
      t.seen = true
      local tn = e.template_name
      local ph = e.phase
      local allowed = phase_list(tn)
      local ev = {t = "lph", eid = e.id, tn = tn, k = tick + 1}
      if ph ~= t.ph and type(ph) == "string" and allowed and allowed[ph] then ev.ph = ph end
      -- health.dead set in this health pass, read by the level from T + 1.
      local hd = dead_listed(tn) and type(e.health) == "table" and e.health.dead == true or nil
      if hd ~= nil and hd ~= (t.hd or false) then ev.hd = hd end
      if ev.ph ~= nil or ev.hd ~= nil then
        push_event(ev)
        st.sent = st.sent + 1
        boss_log("[LEVEL_PHASE] host sent %s%s for id=%d %s k=%d", tostring(ev.ph),
          ev.hd ~= nil and (" hd=" .. tostring(ev.hd)) or "", e.id, tostring(tn), tick + 1)
      end
      t.ph = ph
      if hd ~= nil then t.hd = hd end
      keep[#keep + 1] = t
    elseif not t.seen then
      keep[#keep + 1] = t   -- still queued
    end
  end
  M._phase_tracked = keep
end

-- Client: this side's blocked enemy that host id `eid` stands for: the one
-- bound to it, else the oldest unbound one of template `tn` (bound now, and
-- given the host id: `store.entities[self.boss.id]` is then the copy). An
-- id is bound only while this side holds nothing under it or the host's
-- copy of that template (S172-1); else nil, "taken". The re-id is safe only
-- while no listed level script removes its enemy (the five checked:
-- TASK-172 Log); check the level file of each new LEVEL_PHASE_WAITS entry.
local function phase_waiter(eid, tn, store)
  local free
  for i = 1, #M._phase_waiters do
    local w = M._phase_waiters[i]
    if w.eid == eid then return w.tn == tn and w or nil end
    if not free and w.eid == nil and w.tn == tn then free = w end
  end
  if not free then return nil end
  local cur = store.entities[eid]
  if cur ~= nil and not (type(cur) == "table" and cur._host_spawned
      and cur.template_name == tn) then
    return nil, "taken"
  end
  free.eid = eid
  free.e.id = eid
  return free
end

local function drop_level_phase(h, why, now)
  local st = M._phase_stats
  st[why] = st[why] + 1
  boss_log("[LEVEL_PHASE] client dropped %s for id=%d %s at tick %d k=%d: %s", tostring(h.ph),
    h.eid, h.tn, now, h.k, why)
end

local function set_level_phase(w, h, why, now)
  if h.ph ~= nil then w.e.phase = h.ph end
  if h.hd ~= nil and type(w.e.health) == "table" then w.e.health.dead = h.hd end
  local st = M._phase_stats
  st.set = st.set + 1
  st[why] = st[why] + 1
  boss_log("[LEVEL_PHASE] client set %s%s on own %s (host id=%d) at tick %d k=%d (%s)",
    tostring(h.ph), h.hd ~= nil and (" hd=" .. tostring(h.hd)) or "", h.tn, h.eid, now, h.k,
    why)
end

-- Client: each held phase that is due (k <= now + 1: read in the next level
-- pass) is written on its waiter, in host order per host id, at most one
-- per id a call (one call at the end of each health pass, and one per lph
-- that arrives): a waiter that comes late gets its held due phases one
-- level pass each, so a script waiting on them in turn sees every one. One
-- with no waiter is kept until PHASE_WAIT_MAX_TICKS after it was due.
local function release_level_phases(store)
  local now = store.tick or 0
  local keep, waiting = {}, {}
  for i = 1, #M._phase_held do
    local h = M._phase_held[i]
    local done = false
    if not waiting[h.eid] and h.k <= now + 1 then
      local w, taken = phase_waiter(h.eid, h.tn, store)
      if w then
        set_level_phase(w, h, h.untimed and "untimed" or (h.k == now + 1 and "on_time" or "late"),
          now)
        done = true
        waiting[h.eid] = true   -- the next for this id at the next call
      elseif taken then
        drop_level_phase(h, "taken", now)
        done = true
      elseif now + 1 - h.k > M.PHASE_WAIT_MAX_TICKS then
        drop_level_phase(h, "no_waiter", now)
        done = true
      end
    end
    if not done then
      keep[#keep + 1] = h
      waiting[h.eid] = true
    end
  end
  M._phase_held = keep
end

--- Client, from host_authority's spawn release: true while a host copy of
--- template tn should wait for this side's own blocked boss, whose fields
--- it takes at insert (note_phase_copy): none of tn is kept yet, unbound
--- or bound to this copy's id `eid` (an lph may have bound it first).
--- host_authority holds it at most BOSS_COPY_HOLD_TICKS (review round 1).
function M.phase_copy_waits(tn, eid)
  if M._is_host or not phase_copy_id_ok(eid) then return false end
  local fields = per_game(M.LEVEL_COPY_FIELDS)
  if not (fields and type(tn) == "string" and fields[tn]) then return false end
  for i = 1, #M._phase_waiters do
    local w = M._phase_waiters[i]
    if w.tn == tn and (w.eid == nil or w.eid == eid) then return false end
  end
  return true
end

--- Client, from host_authority as it inserts a host copy: a listed boss
--- whose level script sets fields after create (M.LEVEL_COPY_FIELDS) is
--- bound to this side's own blocked one now, and the copy takes those
--- fields from it before its first update (TASK-174). Returns true if set.
function M.note_phase_copy(entity, store)
  if M._is_host or type(entity) ~= "table" or type(store) ~= "table" then return false end
  local enemy_fields = copy_enemy_fields(entity.template_name)
  if enemy_fields then return take_copy_source(entity, enemy_fields, store) end
  local fields = per_game(M.LEVEL_COPY_FIELDS)
  fields = fields and type(entity.template_name) == "string" and fields[entity.template_name]
  if not fields or not phase_copy_id_ok(entity.id) then return false end
  local w = phase_waiter(entity.id, entity.template_name, store)
  if not w then
    boss_log("[LEVEL_PHASE] client copy id=%d %s: no own blocked one yet, fields not set",
      entity.id, entity.template_name)
    return false
  end
  for i = 1, #fields do
    local f = fields[i]
    if w.e[f] ~= nil then entity[f] = w.e[f] end
  end
  boss_log("[LEVEL_PHASE] client copy id=%d %s takes %d fields from its own blocked one",
    entity.id, entity.template_name, #fields)
  return true
end

-- Client: an lph event from a batch (event_ok has checked it). A stamp
-- outside the trust window, or none, is due now. With the hold full it is
-- written now if it has a waiter and its id has nothing held (else
-- dropped, S172-2: never ahead of that id's earlier phases), so a flood
-- never delays the level script past its own enemy.
local function apply_level_phase(ev, store)
  local st = M._phase_stats
  local now = store.tick or 0
  local phases = phase_list(ev.tn)
  if not phases or (ev.ph ~= nil and not phases[ev.ph])
      or (ev.hd ~= nil and not dead_listed(ev.tn)) then
    st.off = st.off + 1
    log.debug("[LEVEL_PHASE] client dropped %s for id=%s: not a wait in this game",
      tostring(ev.ph), tostring(ev.eid))
    return
  end
  local k, untimed = ev.k, nil
  if k == nil or not k_in_window(k, now) then k, untimed = now + 1, true end
  local h = {eid = ev.eid, tn = ev.tn, ph = ev.ph, hd = ev.hd, k = k, untimed = untimed}
  if #M._phase_held >= M.MAX_HELD_PHASES then
    for i = 1, #M._phase_held do
      if M._phase_held[i].eid == h.eid then return drop_level_phase(h, "overflow", now) end
    end
    st.overflow = st.overflow + 1
    local w, taken = phase_waiter(h.eid, h.tn, store)
    if w then
      set_level_phase(w, h, "untimed", now)
    else
      drop_level_phase(h, taken and "taken" or "no_waiter", now)
    end
    return
  end
  M._phase_held[#M._phase_held + 1] = h
  release_level_phases(store)
end

-- Client, end of the health pass of tick T: phases due at T + 1. A tick
-- that went back (game:restart keeps the store) drops the held ones and
-- the waiters made after now (the last attempt's).
local function level_phases_after_health(store)
  local now = store.tick or 0
  local last = M._phase_last_tick
  M._phase_last_tick = now
  if last ~= nil and now < last and #M._phase_held + #M._phase_waiters > 0 then
    local st = M._phase_stats
    local held = #M._phase_held
    st.gone = st.gone + held
    M._phase_held = {}
    local keep = {}
    for i = 1, #M._phase_waiters do
      local w = M._phase_waiters[i]
      if w.tick <= now then keep[#keep + 1] = w end
    end
    local old = #M._phase_waiters - #keep
    M._phase_waiters = keep
    if held + old > 0 then
      boss_log("[LEVEL_PHASE] client dropped %d held phases and %d old waiters: tick went back",
        held, old)
    end
  end
  if #M._phase_held > 0 then release_level_phases(store) end
end

--------------------------------------------------------------------------------
-- Ranged holds (TASK-116 step 2)
--
-- A ranged enemy stops to shoot only when U.find_nearest_soldier finds it a
-- soldier (y_enemy_walk_until_blocked, all/script_utils.lua:2759-2781; the
-- game's only caller of that finder), then shoots while can_range_soldier
-- holds (all/scripts.lua:730-737). On the client that finder found nothing
-- (target_sync), so copies walked on while the host's stood and shot
-- (session 9, level 6: 30 shadow archer leaks on the client, 0 on the host).
-- The host's finder wrapper (target_sync) passes each result here; when an
-- enemy's result changes, the host sends `rng` {eid, k = host tick, and the
-- soldier: bt = hero template, bh/bs = barrack holder and slot, gx/gy = level
-- guard post (TASK-116 step 1), tid = id of a host-spawned unit; none = walk
-- on}. The client sets it on its copy before the main_script pass of tick k
-- (held like ecast), and its finder returns that soldier to that enemy only,
-- until the next rng event for it. The copy then stands and plays its shot
-- as the host's does; the bullet its script makes is still blocked
-- (host_authority), and the host's comes as proj. Every KR1 enemy has one
-- ranged attack, so one finder call per tick; with more, the script keeps the
-- last call's result, and the client applies same-tick events in order.
-- The held queue and its cap are with the ecast hold above (reset_rng_hold).
--------------------------------------------------------------------------------

-- Host: the soldier `t` named across machines, as fields on `ev`; false when
-- it has no such name.
local function name_ranged_target(ev, t, store)
  if t.hero and type(t.template_name) == "string" then
    ev.bt = t.template_name
    if t.clone ~= nil and M.clone_id_ok(t.id) then ev.bid = t.id end   -- TASK-462
    return true
  end
  if type(t.soldier) ~= "table" then return false end
  if t.soldier.tower_id ~= nil and not t._mp_is_reinforcement then   -- TASK-413
    local bh, bs = barrack_slot(t, store)
    if bh == nil then return false end
    ev.bh, ev.bs = bh, bs
    return true
  end
  local ts = package.loaded["mod.hooks.target_sync"]
  if type(ts) == "table" and type(ts.guard_post) == "function" then
    local gx, gy = ts.guard_post(t)
    if gx ~= nil then
      ev.gx, ev.gy = gx, gy
      return true
    end
  end
  if t._mp_is_reinforcement and type(t.id) == "number" and t.id <= M.MAX_HOST_ID then
    ev.tid = t.id
    return true
  end
  return false
end

-- Host (TASK-529): a hold also carries where the host's enemy stands when
-- its finder found the soldier (ex, ey, whole px), if inside the map box
-- that rng_event_ok accepts; else none.
function M.rng_spot(ev, enemy)
  local p = enemy.pos
  if type(p) ~= "table" or not finite_number(p.x) or not finite_number(p.y) then return end
  local x, y = math.floor(p.x + 0.5), math.floor(p.y + 0.5)
  if x >= M.PROJ_X_MIN and x <= M.PROJ_X_MAX and y >= M.PROJ_Y_MIN and y <= M.PROJ_Y_MAX then
    ev.ex, ev.ey = x, y
  end
end

--- Host, from target_sync's find_nearest_soldier wrapper: the finder's
--- result for the enemy whose script called it. An rng event goes out only
--- when the result differs from the last one sent for that enemy.
function M.capture_ranged_hold(enemy, result, store)
  if not M._is_host or not M._mp_active then return end
  if type(enemy.id) ~= "number" or type(store) ~= "table" or type(store.tick) ~= "number" then
    return
  end
  local tid = type(result) == "table" and result.id or 0
  if (enemy._mp_rng_tid or 0) == tid then return end
  enemy._mp_rng_tid = tid
  local ev = {t = "rng", eid = enemy.id, k = store.tick}
  local t = M._tally
  local what = "clear"
  if tid == 0 then
    t.rng_clears = t.rng_clears + 1
  elseif name_ranged_target(ev, result, store) then
    what = "hold"
    M.rng_spot(ev, enemy)   -- TASK-529
    t.rng_sent = t.rng_sent + 1
    local tmpl = tostring(enemy.template_name)
    t.rng_by[tmpl] = (t.rng_by[tmpl] or 0) + 1
  else
    what = "unmapped (sent as clear)"
    t.rng_unmapped = t.rng_unmapped + 1
  end
  M._rng_holders = M._rng_holders or {}
  M._rng_holders[enemy.id] = what == "hold" and enemy or nil
  push_event(ev)
  log.debug("[RANGED_HOLD] sent %s id=%d %s target=%s k=%d", what, enemy.id,
    tostring(enemy.template_name), tostring(tid), store.tick)
end

--- Host, after each health pass (TASK-261 round 3): an enemy with a hold
--- sent that left the store alive (a leak through the goal line, a
--- removal) calls its finder no more, so its clear goes now (the existing
--- rng clear, k = this tick). Else a copy that walks into range of the held
--- soldier later stood there to the level's end. A dead one's copy dies
--- with the host's death event; it is only dropped here.
function M.rng_clear_left(store)
  local holders = M._rng_holders
  if not holders or not next(holders) or type(store.tick) ~= "number" then return end
  local gone = {}
  for id, e in pairs(holders) do
    if store.entities[id] ~= e or e.pending_removal then gone[#gone + 1] = id end
  end
  for _, id in ipairs(gone) do
    local e = holders[id]
    holders[id] = nil
    e._mp_rng_tid = 0
    if not (type(e.health) == "table" and e.health.dead) then
      push_event({t = "rng", eid = id, k = store.tick})
      M._tally.rng_clears = M._tally.rng_clears + 1
      M._tally.rng_left_clears = M._tally.rng_left_clears + 1
      log.debug("[RANGED_HOLD] sent clear id=%d %s: left the store alive, k=%d", id,
        tostring(e.template_name), store.tick)
    end
  end
end

-- Client: the enemy an rng event names, or nil: a live host-spawned enemy
-- with ranged attacks, under its host id.
local function rng_enemy(ev, store)
  local e = store.entities[ev.eid]
  -- TASK-465 (LINK-200, KRF L22 twister drops): the host's hold from the
  -- enemy's first update (k = its insert tick) is released at the end of
  -- tick k - 1, while the copy still waits in pending_inserts.
  if e == nil then e = M.pending_copy(store, ev.eid) end
  if type(e) ~= "table" or type(e.enemy) ~= "table" or not e._host_spawned or e.hero then
    return nil
  end
  if type(e.ranged) ~= "table" or e.pending_removal then return nil end
  if type(e.health) ~= "table" or e.health.dead then return nil end
  return e
end

-- Client: an rng event takes effect on its enemy now. `how` is on_time,
-- late or early.
local function apply_rng(ev, store, how)
  local t = M._tally
  local e = rng_enemy(ev, store)
  if not e then
    t.rng_gone = t.rng_gone + 1
    log.debug("[RANGED_HOLD] for id=%s dropped: no such live ranged enemy", tostring(ev.eid))
    return
  end
  local key = "rng_" .. how
  t[key] = t[key] + 1
  if ev.bt ~= nil or ev.bh ~= nil or ev.gx ~= nil or ev.tid ~= nil then
    e._mp_rng = {bt = ev.bt, bid = ev.bid, bh = ev.bh, bs = ev.bs, gx = ev.gx, gy = ev.gy,
      tid = ev.tid, ex = ev.ex, ey = ev.ey}
    t.rng_applied = t.rng_applied + 1
  else
    e._mp_rng = nil
    t.rng_cleared = t.rng_cleared + 1
  end
  log.debug("[RANGED_HOLD] %s on id=%d tick=%s k=%s (%s)", e._mp_rng and "hold" or "clear",
    e.id, tostring(store.tick), tostring(ev.k), how)
end

-- Client: an rng event from a batch. Due at the main_script pass of host
-- tick k, timed as apply_cast: one for k = now + 1 or older applies now
-- (packets apply before the frame's tick); a later one is held and applied
-- at the end of tick k - 1's health pass (release_rng). No health hook, no
-- trusted stamp or a full hold: applied now.
local function apply_rng_event(ev, store)
  local now = store.tick or 0
  local k = ev.k
  if death_sync_active(store) and k ~= nil and k_in_window(k, now) and k > now + 1 then
    local t = M._tally
    local n = M._rng_tail - M._rng_head + 1
    if n < M.MAX_HELD_RNG then
      M._rng_tail = M._rng_tail + 1
      -- only the checked fields (rng_event_ok), never the decoded table and
      -- whatever else it carries (S116-2)
      M._rng_held[M._rng_tail] = {t = "rng", eid = ev.eid, k = k, bt = ev.bt, bid = ev.bid,
        bh = ev.bh, bs = ev.bs, gx = ev.gx, gy = ev.gy, tid = ev.tid, ex = ev.ex, ey = ev.ey}
      if n + 1 > t.rng_held_max then t.rng_held_max = n + 1 end
      return
    end
    t.rng_overflow = t.rng_overflow + 1
  end
  local how = "late"
  if k == now + 1 then how = "on_time" elseif type(k) == "number" and k > now + 1 then
    how = "early"
  end
  apply_rng(ev, store, how)
end

-- Client, end of the health pass of tick T: apply the held rng events due
-- at T + 1, from the front (the host sends them in tick order). A tick that
-- went back (a restart) drops them all.
local function release_rng(store)
  local now = store.tick or 0
  local last = M._rng_last_tick
  M._rng_last_tick = now
  if last ~= nil and now < last then
    local t = M._tally
    t.rng_gone = t.rng_gone + (M._rng_tail - M._rng_head + 1)
    reset_rng_hold()
    M._rng_last_tick = now
    return
  end
  local held = M._rng_held
  while M._rng_head <= M._rng_tail do
    local ev = held[M._rng_head]
    if ev.k > now + 1 then break end
    held[M._rng_head] = nil
    M._rng_head = M._rng_head + 1
    pcall(apply_rng, ev, store, ev.k == now + 1 and "on_time" or "late")
  end
  if M._rng_head > M._rng_tail then
    M._rng_held, M._rng_head, M._rng_tail = {}, 1, 0
  end
end

-- A soldier the client's finder may give an enemy: live, in this store,
-- with what the game's ranged code reads (can_range_soldier and
-- y_enemy_do_ranged_attack, all/script_utils.lua:2366-2374, :2814-2846).
local function rng_target_ok(t, store)
  return type(t) == "table" and t.id ~= nil and store.entities[t.id] == t
    and type(t.soldier) == "table" and t.enemy == nil and not t.pending_removal
    and type(t.health) == "table" and not t.health.dead and type(t.pos) == "table"
    and type(t.vis) == "table" and type(t.unit) == "table"
end

local function resolve_rng(h, store)
  if h.bt ~= nil then return M.named_hero(store, h.bt, h.bid) end
  if h.bh ~= nil then return find_slot_soldier(store, h.bh, h.bs) end
  if h.gx ~= nil then
    local ts = package.loaded["mod.hooks.target_sync"]
    if type(ts) == "table" and type(ts.find_guard) == "function" then
      return ts.find_guard(store, h.gx, h.gy)
    end
    return nil
  end
  local t = store.entities[h.tid]
  if type(t) == "table" and t._host_spawned then return t end
  return nil
end

-- A hold whose soldier is not here is looked up again at most every this
-- many ticks (S116-3): each lookup scans the store (find_slot_soldier,
-- find_hero_by_template, target_sync.find_guard), and the game calls the
-- finder every tick while the attack is ready. 10 ticks cut that cost tenfold;
-- a soldier that turns up between lookups costs the copy at most 9 more walk
-- ticks, 5.4 px for a shadow archer (1.2 * FPS = 0.6 px a tick, GT:5361).
M.RNG_RETRY_TICKS = 10

-- Client (TASK-261 batch 6: 16 cutthroat copies stood 240-600 ticks with
-- the host's copy walking): the held soldier passes the game's own finder
-- test from this copy (all/utils.lua:616-619 find_soldiers_in_range: vis
-- flags and bans, inside max_range, outside min_range), or the copy walks on.
-- Without it a copy that drifted out of range was told to stop by its finder
-- while can_range_soldier (script_utils :2379) refused the shot, so it stood
-- idle until the host's hold changed; a host copy that leaked or died with a
-- hold never sends that change. `rf` = the finder's args; none: no test.
function M.rng_in_range(t, rf)
  if type(rf) ~= "table" or type(rf.origin) ~= "table" then return true end
  local U = package.loaded["utils"] or package.loaded["all.utils"]
  if type(U) ~= "table" or type(U.is_inside_ellipse) ~= "function" then return true end
  local band = bit.band
  -- TASK-520: an idle KRF soldier_assassin cloaks (vis |= cloak bits,
  -- all/scripts.lua:1422-1424, F_RANGED) and uncloaks when it acts
  -- (:1331-1333). This side's may idle while the host's fights, and the
  -- host's finder saw it, so its cloak bits don't count here; can_range_soldier
  -- still fails on them, so the copy stands and doesn't shoot.
  local fl, bn = t.vis.flags or 0, t.vis.bans or 0
  local ck = t.cloak
  if type(ck) == "table" then
    fl = band(fl, bit.bnot(type(ck.flags) == "number" and ck.flags or 0))
    bn = band(bn, bit.bnot(type(ck.bans) == "number" and ck.bans or 0))
  end
  if band(fl, rf.bans or 0) ~= 0 or band(bn, rf.flags or 0) ~= 0 then
    return false
  end
  local mx = rf.max_range
  if type(mx) == "number" and not U.is_inside_ellipse(t.pos, rf.origin, mx) then return false end
  local mn = rf.min_range
  return not (type(mn) == "number" and mn ~= 0 and U.is_inside_ellipse(t.pos, rf.origin, mn))
end

-- Client (TASK-520 r3, KRF L10 birds at 41166): the held soldier is inside
-- the finder's ring here and fails on its vis bits alone. A hero or soldier
-- walking to a rally point has vis.bans = F_ALL (all/script_utils.lua:663
-- y_hero_new_rally, :936 y_soldier_new_rally); this side's arrives later
-- than the host's, whose finder saw it stopped. The copy stands
-- (rng_lost_stand) rather than walking on; the game's can_range_soldier
-- fails on the same bits, so it doesn't shoot.
function M.rng_unseen_only(t, rf)
  if type(rf) ~= "table" or type(rf.origin) ~= "table" then return false end
  return M.rng_in_range(t, {origin = rf.origin, min_range = rf.min_range,
    max_range = rf.max_range})
end

-- Client (TASK-526, KRO L01 gnoll burner 3977 at 13225: e=129, range 125):
-- the held soldier is just past the ring here (e <= max_range + 8), as this
-- side's hero walks a little behind the host's copy of it. The host's copy
-- stood and shot, so this one stands (rng_lost_stand) rather than walking on.
M.RNG_NEAR_MISS_PX = 8
function M.rng_near_miss(t, rf)
  if type(rf) ~= "table" or type(rf.origin) ~= "table" or type(rf.max_range) ~= "number" then
    return false
  end
  return M.rng_in_range(t, {origin = rf.origin, min_range = rf.min_range,
    max_range = rf.max_range + M.RNG_NEAR_MISS_PX})
end

-- Client (TASK-529, KR1 L08 shadow archers 2611/2651, troll axe thrower
-- 5580, L15 swamp thing 46830): the copy stood on the host's own pixel, and
-- this side's copy of the held soldier (barrack soldier, reinforcement;
-- never corrected) stood a few px off the host's: e=146 vs max 145, e=52
-- vs min 55. The copy walked on, and the host's, still shooting, sent no
-- new word. A copy within RNG_HOST_SPOT_PX of where the host's enemy stood
-- at the hold (ex, ey) stands while the hold lasts (no timeout: the host
-- sends a change when its finder's result changes, a clear when its enemy
-- leaves, and a death). A copy behind still walks on to that spot (TASK-261).
-- S529-1 (TASK-541 r2; a 32 px ring cut walked honest copies: this side's
-- soldier drifts, KR1 L08 e=177 vs 145, L15 e=70 vs min 110): the copy
-- stands on the host's spot wherever its soldier is here, for at most
-- rng_spot_cap_ticks finder calls' worth of ticks without a fresh host word
-- for the hold (a new rng event is a new `h`; a host proj from this copy
-- restarts h.spot_tick in rng_cooldown_from). Ticks the finder isn't called
-- (copy stunned or in melee) don't count: the clock pauses, never restarts.
-- A far soldier with no word stands the copy a bounded time, then it walks.
-- A copy that can't stand anyway (`walk` not the walk loop, or an
-- RNG_STAND_SKIP script, e.g. KRO harassers) takes the spot path as before
-- 541 (rng_spot_stand returns nil), uncapped. Refusals count once per hold.
M.RNG_HOST_SPOT_PX = 4
-- longest attack cooldown counted into the cap (KR1 bosses: 14 + fts(28))
M.RNG_SPOT_CD_MAX_S = 20
-- The pre-541 "no word from the host" wait (RNG_LOST_STAND_TICKS) plus one
-- cooldown of the copy's own attacks (template data, never the packet's):
-- the honest host shoots a held soldier once a cooldown, and KR1's swamp
-- thing (1 + fts(32) = 124 ticks at 60 fps) shoots slower than 120 ticks.
function M.rng_spot_cap_ticks(enemy, store)
  local cd = 0
  local r = enemy.ranged
  if type(r) == "table" and type(r.attacks) == "table" then
    for _, a in pairs(r.attacks) do
      if type(a) == "table" then
        local c = a.cooldown
        if a.shared_cooldown and finite_number(r.cooldown) then c = r.cooldown end
        if finite_number(c) and c > cd then cd = c end
      end
    end
  end
  local tl = tonumber(store.tick_length)
  local extra = 0
  if finite_number(tl) and tl > 0 then
    extra = math.ceil(math.min(cd, M.RNG_SPOT_CD_MAX_S) / tl)
  end
  return M.RNG_LOST_STAND_TICKS + extra
end

-- Client (TASK-688, KR1 L13 trolls 5035/5107/6009): a copy already past
-- the host's spot (it walked on while the host's enemy stopped, or drifted
-- ahead before the hold) refused the hold and walked off the map; the
-- host's deaths later found nothing. Past = further along its own path
-- than the path node nearest the spot (P:nearest_nodes on the copy's pi
-- and spi, once per hold; nodes are 7 px apart, path_db.lua:723), so a
-- copy behind on the other leg of a U bend is behind (review r1). Within
-- RNG_AHEAD_NODES - 1 nodes of it (nav_path.ni is the node last reached,
-- path_db.lua:470-477) the walk direction decides: (pos - spot) .
-- (motion.dest - pos) > 0 (dest: U.set_destination, all/utils.lua:516,
-- set every walk step). It stands where it is, under the same spot cap;
-- no position is written. A copy behind still walks on.
M.RNG_AHEAD_NODES = 2
function M.rng_ahead_of_spot(enemy, h, dx, dy)
  local np = enemy.nav_path
  local P = package.loaded["path_db"]
  if type(np) ~= "table" or type(P) ~= "table" or type(P.nearest_nodes) ~= "function" then
    return false
  end
  local pi, spi, ni, dir = np.pi, np.spi, np.ni, np.dir
  if not (finite_number(pi) and finite_number(spi) and finite_number(ni)
      and (dir == 1 or dir == -1)) then
    return false
  end
  if h.spot_pi ~= pi or h.spot_spi ~= spi then
    h.spot_pi, h.spot_spi, h.spot_ni = pi, spi, nil
    local ok, list = pcall(P.nearest_nodes, P, h.ex, h.ey, {pi}, {spi})
    local r = ok and type(list) == "table" and list[1]
    if type(r) == "table" then h.spot_ni = r[3] end   -- {pi, spi, ni, dist}
  end
  if not finite_number(h.spot_ni) then return false end
  local lead = (ni - h.spot_ni) * dir
  if lead >= M.RNG_AHEAD_NODES then return true end
  if lead < 0 then return false end
  local m = enemy.motion
  local d = type(m) == "table" and m.dest
  local p = enemy.pos
  if type(d) ~= "table" or not finite_number(d.x) or not finite_number(d.y) then return false end
  return dx * (d.x - p.x) + dy * (d.y - p.y) > 0
end

function M.rng_at_host_spot(enemy, h, _s, _rf, store, walk)
  local p = enemy.pos
  if type(h.ex) ~= "number" or type(h.ey) ~= "number" or type(p) ~= "table"
      or not finite_number(p.x) or not finite_number(p.y) then
    return false
  end
  local dx, dy = p.x - h.ex, p.y - h.ey
  if not (dx * dx + dy * dy <= M.RNG_HOST_SPOT_PX * M.RNG_HOST_SPOT_PX) then
    if not M.rng_ahead_of_spot(enemy, h, dx, dy) then return false end
    h.spot_ahead = true   -- TASK-688
  end
  if walk ~= true or M.RNG_STAND_SKIP[enemy.template_name] then return true end
  local now = type(store.tick) == "number" and store.tick or 0
  local seen = h.spot_seen
  if h.spot_tick == nil or seen == nil or now < seen then   -- now < seen: a restart
    h.spot_tick = now
  elseif now - seen > 1 then   -- no finder call in between (stun, melee): pause
    h.spot_tick = h.spot_tick + (now - seen - 1)
  end
  h.spot_seen = now
  if now - h.spot_tick >= M.rng_spot_cap_ticks(enemy, store) then
    if not h.said_spot_far then
      h.said_spot_far = true
      M.limit_count("lim_spot_far", enemy, store)
    end
    return false
  end
  return true
end

function M.rng_spot_stand(enemy, h, s, rf, store, walk)
  if walk ~= true or M.RNG_STAND_SKIP[enemy.template_name] then return nil end
  if not h.spot_stood then
    h.spot_stood = true
    M._tally.rng_spot_stands = M._tally.rng_spot_stands + 1
  end
  if h.spot_ahead and not h.ahead_stood then   -- TASK-688
    h.ahead_stood = true
    M._tally.rng_ahead_stands = M._tally.rng_ahead_stands + 1
  end
  M.rng_refusal_line(enemy, h, s, rf, store, "out of range here, stands on the host's spot",
    "said_spot")
  return M.RNG_STAND
end

--- Client, from target_sync's find_nearest_soldier: the soldier the host
--- says `enemy` holds for, or nil (walk on). Named by the host only, never
--- searched for: found once by its name, then kept while it lives; a hold
--- whose soldier is not here yet is looked up again RNG_RETRY_TICKS later.
--- `rf` (TASK-261): the finder's origin, ranges, flags and bans.
--- `walk` (TASK-472): the caller is the game's walk loop, so a held
--- soldier that is dead or not here may return M.RNG_STAND (see below).
function M.ranged_hold_target(enemy, entities, rf, walk)
  local h = enemy._mp_rng
  if type(h) ~= "table" then return nil end
  local store = M._lockstep and M._lockstep.store
  if type(store) ~= "table" or store.entities ~= entities then return nil end
  if h.ref ~= nil then
    if not rng_target_ok(h.ref, store) then
      M.rng_refusal_line(enemy, h, h.ref, rf, store, "its soldier died here", "said_lost")
      return M.rng_lost_stand(enemy, h, store, walk)
    end
    if M.rng_in_range(h.ref, rf) then
      h.seen_in_range, h.lost_tick = true, nil
      return h.ref
    end
    M._tally.rng_out_of_range = M._tally.rng_out_of_range + 1
    local unseen = M.rng_unseen_only(h.ref, rf)
    if not unseen and M.rng_at_host_spot(enemy, h, h.ref, rf, store, walk) then   -- TASK-529
      return M.rng_spot_stand(enemy, h, h.ref, rf, store, walk)
    end
    local near = not unseen and M.rng_near_miss(h.ref, rf)   -- TASK-526
    M.rng_refusal_line(enemy, h, h.ref, rf, store, unseen and "unseen here (vis), stands"
      or near and "stands just out of range here" or "out of range here")
    if unseen then return M.rng_unseen_stand(enemy, h, rf, store, walk) end   -- TASK-526 r4
    -- TASK-520: a copy that stood in range of this soldier stands on when
    -- it leaves it, as for a death; one that never was walks on to it
    if h.seen_in_range or near then return M.rng_lost_stand(enemy, h, store, walk) end
    return nil
  end
  local now = type(store.tick) == "number" and store.tick or 0
  -- a tick that went back (restart) looks up at once
  if h.miss_tick ~= nil and now >= h.miss_tick and now - h.miss_tick < M.RNG_RETRY_TICKS then
    return M.rng_lost_stand(enemy, h, store, walk)
  end
  local found = resolve_rng(h, store)
  local t = M._tally
  if rng_target_ok(found, store) then
    h.ref = found
    if h.missed then t.rng_found_later = t.rng_found_later + 1 end
    if M.rng_in_range(found, rf) then
      h.seen_in_range, h.lost_tick = true, nil
      return found
    end
    t.rng_out_of_range = t.rng_out_of_range + 1
    if M.rng_unseen_only(found, rf) then
      M.rng_refusal_line(enemy, h, found, rf, store, "unseen here (vis), stands")
      return M.rng_unseen_stand(enemy, h, rf, store, walk)   -- TASK-526 r4
    end
    if M.rng_at_host_spot(enemy, h, found, rf, store, walk) then   -- TASK-529
      return M.rng_spot_stand(enemy, h, found, rf, store, walk)
    end
    if M.rng_near_miss(found, rf) then   -- TASK-526
      M.rng_refusal_line(enemy, h, found, rf, store, "stands just out of range here")
      return M.rng_lost_stand(enemy, h, store, walk)
    end
    M.rng_refusal_line(enemy, h, found, rf, store, "out of range here")
    return nil
  end
  h.miss_tick = now
  if not h.missed then
    h.missed = true
    t.rng_unresolved = t.rng_unresolved + 1
    M.rng_refusal_line(enemy, h, nil, rf, store, "its soldier is not here")
  end
  return M.rng_lost_stand(enemy, h, store, walk)
end

-- Client (TASK-472, KRF L17 bluegale 18400): when the held soldier dies,
-- the host's enemy still stands until its shot animation ends
-- (all/script_utils.lua:3166-3172), then its finder gives a new hold or
-- nil, and capture_ranged_hold sends that. The copy's finder runs at once
-- (can_range_soldier fails on the dead soldier, :2368), so with nil it
-- walked about 25 ticks early, 16 px a death. Now the copy stands until
-- the host's next rng event replaces or clears this hold, at most
-- RNG_LOST_STAND_TICKS. Only for the game's walk loop
-- (y_enemy_walk_until_blocked, :2759-2781): it stands (idle) when the
-- finder returns anything. The scripts after it check can_range_soldier,
-- which RNG_STAND fails on health.dead before any other field, then yield;
-- the ones that don't are in RNG_STAND_SKIP. A hold whose soldier is not
-- here (yet) stands the same way. No position is written.
-- TASK-520: 120, past a KRF bird rider's ~110-tick stand after its soldier
M.RNG_LOST_STAND_TICKS = 120
-- Scripts that use the walk loop's soldier without can_range_soldier:
-- kr3 enemy_twilight_elf_harasser (a mod on ranged.id, then a loopable
-- attack), kr3 enemy_ogre_magi (y_enemy_range_attacks directly). They walk
-- on as before. The kr2 enemy_sniper aims at it: target_sync's
-- RNG_AIM_LOOPS give it a facing stand instead (TASK-465 LINK-196).
M.RNG_STAND_SKIP = {enemy_twilight_elf_harasser = true, enemy_ogre_magi = true}
-- Never in the store, always dead.
M.RNG_STAND = {id = -1, template_name = "mp_rng_stand", soldier = {},
  health = {dead = true, hp = 0}, vis = {flags = 0, bans = 0}, pos = {x = 0, y = 0},
  unit = {}}

function M.rng_lost_stand(enemy, h, store, walk)
  if walk ~= true or M.RNG_STAND_SKIP[enemy.template_name] then return nil end
  local now = type(store.tick) == "number" and store.tick or 0
  local t = M._tally
  if h.lost_tick == nil or now < h.lost_tick then   -- went back: a restart
    h.lost_tick = now
    t.rng_stands = t.rng_stands + 1
  end
  -- TASK-465 (LINK-196): an aim-loop enemy's host stands a whole cooldown
  -- between shots (KRF sniper 2 s + its shot), so its cap is the spot cap
  local ts = package.loaded["mod.hooks.target_sync"]
  local cap = type(ts) == "table" and type(ts.RNG_AIM_LOOPS) == "table"
    and ts.RNG_AIM_LOOPS[enemy.template_name] and M.rng_spot_cap_ticks(enemy, store)
    or M.RNG_LOST_STAND_TICKS
  if now - h.lost_tick < cap then return M.RNG_STAND end
  if not h.said_out then
    t.rng_stand_timeouts = t.rng_stand_timeouts + 1
    M.rng_refusal_line(enemy, h, nil, nil, store, "no word from the host in "
      .. cap .. " ticks, walks on", "said_out")
  end
  return nil
end

-- Client (TASK-543, KR1 L15 swamp thing 24639 at 36465): an enemy shoots
-- inside `while SU.can_range_soldier(...)` (all/scripts.lua:731, :797, :853),
-- which never calls the finder. The host's left that loop when its soldier
-- left its range and its clear came, but this side's soldier was still in
-- range here, so the copy shot on for 190 ticks, 69 px behind. For a host
-- copy, can_range_soldier now also fails when its hold is gone or doesn't
-- name this soldier (a new hold not yet looked up: h.ref is set only by
-- ranged_hold_target, the one source of the loop's soldier). The walk
-- loop's finder then takes the host's word the next tick; the same soldier
-- again stands the copy with no step. The game's own test still runs
-- first; nothing is searched here. RNG_STAND_SKIP scripts keep the game's.
function M.rng_loop_over(this, soldier)
  if type(this) ~= "table" or not this._host_spawned or type(this.enemy) ~= "table"
      or this.hero or M.RNG_STAND_SKIP[this.template_name] then
    return false
  end
  local h = this._mp_rng
  return type(h) ~= "table" or h.ref ~= soldier
end

function M.install_rng_loop_hook()
  local SU = scripts_su()
  if type(SU) ~= "table" or type(SU.can_range_soldier) ~= "function" then return false end
  if SU._mp_original_can_range_soldier then return true end
  local orig = SU.can_range_soldier
  SU._mp_original_can_range_soldier = orig
  SU.can_range_soldier = function(store, this, soldier, ...)
    local ok = orig(store, this, soldier, ...)
    if ok and M._mp_active and not M._is_host and M.rng_loop_over(this, soldier) then
      M._tally.rng_loop_ends = M._tally.rng_loop_ends + 1
      return false
    end
    return ok
  end
  return true
end

function M.remove_rng_loop_hook()
  local SU = scripts_su()
  if type(SU) ~= "table" or not SU._mp_original_can_range_soldier then return end
  SU.can_range_soldier = SU._mp_original_can_range_soldier
  SU._mp_original_can_range_soldier = nil
end

-- Client (TASK-526, KRO L01 gnoll burners 3862/3863): the host's enemy
-- shot at its held soldier, then walked its cooldown (3 s). The walk loop
-- calls the finder only once the cooldown is spent (all/script_utils.lua:
-- 2761), so no new rng event came. The copy, standing on an unseen hold,
-- never shoots, so its cooldown never started and it stood ~150 ticks.
-- A host proj that names this copy as its shooter (se, capture_projectile)
-- and is its attack's bullet now starts that attack's cooldown here at the
-- host's shot start (raise only, no shot, no position) and ends the stand,
-- so the copy walks the cooldown as the host's does. The host's stands to
-- the end of its shot animation first (y_enemy_do_ranged_attack waits on
-- U.animation_finished), so the copy stands (_mp_anim_freeze_until, client
-- clock) to that end too, by this side's own animation length; none known:
-- it walks at once.
M.RNG_SHOT_ANIM_MAX_S = 2   -- a longer shot animation counts as this long
function M.shot_anim_s(e, a)
  local A = package.loaded["klove.animation_db"] or package.loaded["animation_db"]
  local s = type(e.render) == "table" and type(e.render.sprites) == "table"
    and e.render.sprites[1]
  if type(A) ~= "table" or type(A.has_animation) ~= "function"
      or type(A.duration) ~= "function" or type(s) ~= "table"
      or type(a.animation) ~= "string" then
    return nil
  end
  local an = type(s.angles) == "table" and type(s.angles[a.animation]) == "table"
    and s.angles[a.animation][1] or a.animation
  local full = type(s.prefix) == "string" and (s.prefix .. "_" .. tostring(an)) or an
  if not A:has_animation(full) then return nil end
  local d = A:duration(full)
  return finite_number(d) and d > 0 and math.min(d, M.RNG_SHOT_ANIM_MAX_S) or nil
end

function M.rng_shot_seen(ev, store)
  local e = type(ev.se) == "number" and store.entities[ev.se]
  if type(e) ~= "table" or type(e._mp_rng) ~= "table" or not e._host_spawned
      or type(e.enemy) ~= "table" or e.hero or type(e.health) ~= "table" or e.health.dead
      or type(e.ranged) ~= "table" or type(e.ranged.attacks) ~= "table"
      or type(store.tick_ts) ~= "number" then
    return
  end
  for _, a in pairs(e.ranged.attacks) do
    if type(a) == "table" and a.bullet == ev.tmpl then
      M.rng_cooldown_from(e, a, store.tick_ts - (tonumber(a.shoot_time) or 0), store, true)
      M._tally.rng_shots = M._tally.rng_shots + 1
      return
    end
  end
end

-- The host's attack `a` of copy `e` started at `start` (its ts): this
-- copy's starts there too (raise only), its stand ends, and it stands to
-- the end of its shot animation as the host's does. `shot`: from a host
-- proj, whose stand is renewed only as M.rng_renew_ok allows.
function M.rng_cooldown_from(e, a, start, store, shot)
  if not (type(a.ts) == "number" and a.ts >= start) then a.ts = start end
  e._mp_rng.lost_tick = nil
  if shot then e._mp_rng.spot_tick = nil end   -- TASK-541 r2: a host word for the spot stand
  local d = M.shot_anim_s(e, a)
  local fz = e._mp_anim_freeze_until
  if d and start + d > store.tick_ts and not (type(fz) == "number" and fz >= start + d)
      and (not shot or M.rng_renew_ok(e, a, start, store)) then
    e._mp_anim_freeze_until = start + d
  end
end

-- N-526-1 (TASK-541): a host proj renews the stand to its shot's end at
-- most once per the attack's cooldown (the shared ranged.cooldown where
-- the game uses it, all/script_utils.lua:2958-2962), less RNG_RENEW_SLACK
-- of it for arrival jitter, counted from the last renewing start (an
-- earlier start: a restart). The honest host shoots an attack a cooldown
-- apart at least (:2964), and its proj plays at its host tick here, so the
-- gaps are the host's; a resent proj every 2 s no longer holds the copy.
-- The same start again (a second bullet of one shot) adds nothing.
-- TASK-541 r1 fix (KRO L07, rng_renew=52 in honest play): each bullet's
-- start is its own tick less a.shoot_time, so the later bullets of one shot
-- start later: shoot_times (KRO satyr cutthroat, fts 5 and 15) and loops
-- (y_enemy_do_loopable_ranged_attack, all/script_utils.lua:2891-2950). One
-- within rng_shot_span of the renewing start is that shot: it renews and
-- keeps the anchor, so a resent proj holds one shot window per cooldown.
M.RNG_RENEW_SLACK = 0.25
function M.rng_renew_ok(e, a, start, store)
  local cd = a.cooldown
  if a.shared_cooldown and finite_number(e.ranged.cooldown) then cd = e.ranged.cooldown end
  -- S541-1 (TASK-566): shared-cooldown attacks keep one stamp on the copy.
  -- A shot of one sets every shared attack's ts (all/script_utils.lua:
  -- 2970-2974), so the honest host's next shot of any of them is a cooldown
  -- on (KRF enemy_blazefang: bolt and instakill bolt, 1 + fts(32) s).
  local at = a.shared_cooldown and e or a
  local last = at._mp_renew_ts
  if finite_number(cd) and finite_number(last) and start > last
      and start - last < cd * (1 - M.RNG_RENEW_SLACK) then
    if start - last <= M.rng_shot_span(e, a) then return true end
    M.limit_count("lim_rng_renew", e, store)
    return false
  end
  at._mp_renew_ts = start
  return true
end

-- How much later than its first bullet the last bullet of one shot of `a`
-- starts: the shoot_times spread, plus (loops - 1) loop animations (this
-- side's own length, capped as shot_anim_s; unknown: none), plus a tick
-- rounding slack per loop. Template fields only, never the packet's.
M.RNG_SPAN_SLACK = 0.1
M.RNG_MAX_LOOPS = 10
function M.rng_shot_span(e, a)
  local lo, hi
  if type(a.shoot_times) == "table" then
    for _, st in pairs(a.shoot_times) do
      if finite_number(st) then
        lo, hi = math.min(lo or st, st), math.max(hi or st, st)
      end
    end
  end
  local span = lo and hi - lo or 0
  local loops = finite_number(a.loops) and math.max(1,
    math.min(math.floor(a.loops), M.RNG_MAX_LOOPS)) or 1
  if loops > 1 and type(a.animations) == "table" then
    local ld = M.shot_anim_s(e, {animation = a.animations[2]})
    if ld then span = span + (loops - 1) * ld end
  end
  return span + loops * M.RNG_SPAN_SLACK
end

-- Client (TASK-526 r4, KRO L01 burner 3642 at 13161): the held hero was in
-- the ring here but marked by another burner's burn (mod_gnoll_burner:
-- mark_flags.vis_bans = F_CUSTOM for 2 s, all/scripts.lua:4407-4421; the
-- burner's vis_flags hold F_CUSTOM), on this side only. The host's own
-- shot found its hero marked at shoot_time, so no bullet and no `se` came,
-- and the copy stood ~85 ticks while the host's walked its cooldown. For an
-- attack without hold_advance the walk loop calls the finder only with the
-- cooldown spent (all/script_utils.lua:2761), and the host's script starts
-- the attack (ts = now, :2964-2965) in the same tick its finder returned
-- the soldier, with or without a bullet. So the hold's refusal is that
-- start: the copy's cooldown starts now (rng_cooldown_from). No shot, no
-- position. hold_advance attacks (KRF birds, hunters) stand as before.
-- r5: a blocked copy stands as before; the host's enemy_mixed takes its
-- blocker branch first (all/scripts.lua:718) and starts no ranged ts.
function M.rng_unseen_stand(enemy, h, rf, store, walk)
  local b = type(enemy.enemy) == "table" and enemy.enemy.blockers
  local a = walk == true and not M.RNG_STAND_SKIP[enemy.template_name]
    and not (type(b) == "table" and #b > 0) and M.rng_walk_attack(enemy, rf, store)
  if not a then return M.rng_lost_stand(enemy, h, store, walk) end
  M.rng_cooldown_from(enemy, a, store.tick_ts, store)
  M._tally.rng_unseen_cd = M._tally.rng_unseen_cd + 1
  return M.RNG_STAND
end

-- The copy's attack the walk loop asked for with `rf`, when it has no
-- hold_advance and its cooldown is spent (the loop's own test), else nil.
function M.rng_walk_attack(e, rf, store)
  local r = e.ranged
  if type(r) ~= "table" or type(r.attacks) ~= "table" or type(rf) ~= "table" then
    return nil
  end
  for _, a in ipairs(r.attacks) do
    if type(a) == "table" and not a.hold_advance and not a.disabled
        and a.min_range == rf.min_range and a.max_range == rf.max_range
        and a.vis_flags == rf.flags and a.vis_bans == rf.bans
        and finite_number(a.ts) and finite_number(a.cooldown)
        and store.tick_ts - a.ts > a.cooldown then
      return a
    end
  end
  return nil
end

-- Client (TASK-489): one line for a copy's first refused hold (per hold),
-- naming the held soldier, where each stands and the copy's blocker, so a
-- run shows why the copy walked on while the host's stood. Info for the
-- first RNG_REFUSAL_PER_ENEMY of each copy, at most RNG_REFUSAL_LOG_MAX a
-- level (info lines also go to the peer), then debug (TASK-472: one copy's
-- later refusals were past a 20-line cap). The finder runs every tick
-- while the attack is ready; the `flag` on the hold (default `said`) keeps
-- it to one line per hold and kind. `e` (TASK-472): the soldier's distance
-- as the game's range test sees it, an ellipse with aspect 0.7
-- (all/utils.lua:155-162), so it compares with `range` where `d` doesn't.
M.RNG_REFUSAL_LOG_MAX = 200   -- TASK-520: KRF L10 spent 60 by tick 40662
M.RNG_REFUSAL_PER_ENEMY = 8   -- TASK-533: 3 hid the KRF L10 birds' walk-off reasons
function M.rng_refusal_line(enemy, h, s, rf, store, why, flag)
  flag = flag or "said"
  if h[flag] then return end
  h[flag] = true
  local t = M._tally
  t.rng_refusal_lines = (t.rng_refusal_lines or 0) + 1
  local n = (tonumber(enemy._mp_rng_lines) or 0) + 1
  enemy._mp_rng_lines = n
  local info = n <= M.RNG_REFUSAL_PER_ENEMY
    and (t.rng_refusal_info or 0) < M.RNG_REFUSAL_LOG_MAX
  if info then t.rng_refusal_info = (t.rng_refusal_info or 0) + 1 end
  local write = info and log.info or log.debug
  local function xy(p)
    if type(p) ~= "table" or type(p.x) ~= "number" or type(p.y) ~= "number" then return "-" end
    return string.format("(%d,%d)", math.floor(p.x), math.floor(p.y))
  end
  local held = h.bt and ("hero " .. tostring(h.bt)) or h.bh and ("h:" .. tostring(h.bh) .. ":"
    .. tostring(h.bs)) or h.gx and ("guard " .. tostring(h.gx) .. "," .. tostring(h.gy))
    or ("tid " .. tostring(h.tid))
  local d, e = "-", "-"
  local o = type(rf) == "table" and rf.origin or enemy.pos
  if type(s) == "table" and type(s.pos) == "table" and type(o) == "table"
      and type(o.x) == "number" and type(s.pos.x) == "number"
      and type(o.y) == "number" and type(s.pos.y) == "number" then
    local dx, dy = s.pos.x - o.x, s.pos.y - o.y
    d = tostring(math.floor(math.sqrt(dx ^ 2 + dy ^ 2)))
    e = tostring(math.floor(math.sqrt(dx ^ 2 + (dy / 0.7) ^ 2)))
  end
  local blk = "-"
  local bl = type(enemy.enemy) == "table" and enemy.enemy.blockers
  if type(bl) == "table" and bl[1] ~= nil then
    local b = store.entities[bl[1]]
    blk = tostring(bl[1]) .. ":" .. tostring(type(b) == "table" and b.template_name or "?")
  end
  write("[RANGED_HOLD] copy id=%s %s at %s refused hold on %s (%s %s at %s): %s, d=%s e=%s "
    .. "range=%s-%s, blocker=%s, tick=%s", tostring(enemy.id), tostring(enemy.template_name),
    xy(enemy.pos), held, type(s) == "table" and tostring(s.id) or "-",
    type(s) == "table" and tostring(s.template_name) or "-", xy(s and s.pos), why, d, e,
    tostring(type(rf) == "table" and rf.min_range or "-"),
    tostring(type(rf) == "table" and rf.max_range or "-"), blk, tostring(store.tick))
end

local function release_bucket(t, store)
  local bucket = M._held_hp[t]
  if not bucket then return end
  M._held_hp[t] = nil
  M._held_n = M._held_n - #bucket
  for i = 1, #bucket do
    local ev = bucket[i]
    if ev.t == "anim" or ev.t == "proj" then
      -- TASK-235; M.play_held_visual is defined with apply_events below.
      M._held_vis_n = M._held_vis_n - 1
      pcall(M.play_held_visual, ev, store, t)
    elseif ev.t == "tpm" then
      M._held_roll_n = M._held_roll_n - 1
      pcall(M.apply_tpm, ev, store, t)   -- TASK-251, defined below
    elseif ev.t == "pop" then   -- TASK-414
      M._held_pop_n = M._held_pop_n - 1
      HR.tally_count(ev.k == t and "pop_on_time" or "pop_late")
      M.pop_apply_safe(ev, store)
    elseif ev.t == "srv" then
      M._held_roll_n = M._held_roll_n - 1
      pcall(M.apply_srv, ev, store, t)   -- TASK-251
    elseif ev.t == "fx" then   -- W23B-03
      M._held_fx_n = M._held_fx_n - 1
      HR.tally_count(ev.k == t and "fx_on_time" or "fx_late")
      pcall(M.apply_held_fx, ev, store)
    else
      pcall(apply_hp_event, ev, store)
    end
  end
end

-- Client, start of the health pass (store.tick == T, the tick the host's
-- capture of the same pass used).
local function death_sync_before_health(store)
  local now = store.tick or 0
  local st = M._death_stats

  -- 1. Host events due at or before this tick, in host tick order (one
  --    bucket per tick, normally one bucket per pass).
  if M._held_n > 0 then
    local from = M._released_upto
    if from == nil or from >= now then
      -- First pass, or the tick went backwards (new store): release every
      -- bucket at or before now.
      local due = {}
      for t in pairs(M._held_hp) do
        if t <= now then due[#due + 1] = t end
      end
      table.sort(due)
      for i = 1, #due do release_bucket(due[i], store) end
    else
      for t = from + 1, now do release_bucket(t, store) end
    end
  end
  M._released_upto = now

  -- 2. Enemy death gate: an enemy dies in this pass only if its host death
  --    tick is known and reached, or the host's death was applied on arrival
  --    (_mp_host_dead).
  for id, e in pairs(store.entities) do
    local h = e.health
    if h and e.enemy and e._host_spawned and not h.dead and not e._mp_host_dead then
      local hp = tonumber(h.hp)
      local since = M._gate_since[id]
      if since and M._death_tick[id] == nil and now - since >= M.DEATH_WAIT_MAX_TICKS then
        -- Held since an early hp<=0 and no host death tick ever came: put
        -- the kill back (HP only) and let the local death run. Checked
        -- before the hp test, because the restore below made hp > 0 again.
        st.fallback = st.fallback + 1
        M._gate_since[id] = nil
        h.hp = 0
        log.info("[DEATH_TICK] fallback: id=%s %s held %d ticks with no host death tick, dying at tick %d",
          tostring(id), tostring(e.template_name), now - since, now)
      elseif hp and hp > 0 then
        -- _gate_since is kept: the fallback wait keeps counting after the
        -- restore below.
        M._live_hp[id] = hp
      elseif hp and not h.ignore_damage then
        local k = M._death_tick[id]
        if k == nil or k > now then
          if since == nil then
            M._gate_since[id] = now
            st.held_alive = st.held_alive + 1
            -- Names what is left for the gate (TASK-239): -9999 is a host
            -- state or correction ahead of its death tick, 0 a game script.
            M._held_alive_log_n = M._held_alive_log_n + 1
            local out = M._held_alive_log_n <= M.HELD_ALIVE_LOG_MAX and log.info or log.debug
            out("[DEATH_TICK] held alive: id=%s %s hp=%s at tick %d, no host death tick yet",
              tostring(id), tostring(e.template_name), tostring(h.hp), now)
          end
          h.hp = M._live_hp[id] or h.hp_max or 1
        end
      end
    end
    -- J.T.'s copy (TASK-120), after the gate's own writes above.
    if h and not h.dead and e.template_name == M.JT_TEMPLATE and e._host_spawned then
      jt_guard(e, store)
    end
  end
end

-- Client: the anim/proj timing line (TASK-235), when anything was counted.
local function log_vis_stats(what)
  local vs = M._vis_stats
  local a, p = vs.anim, vs.proj
  if a.on_time + a.late + a.early + a.unstamped + p.on_time + p.late + p.early
      + p.unstamped == 0 then
    return
  end
  log.info("[VIS_TICK] %s anim on_time=%d late=%d (max %d) early=%d unstamped=%d "
    .. "proj on_time=%d late=%d (max %d) early=%d unstamped=%d held=%d held_max=%d "
    .. "overflow=%d rejected=%d", what, a.on_time, a.late, a.max_late, a.early, a.unstamped,
    p.on_time, p.late, p.max_late, p.early, p.unstamped, M._held_vis_n, vs.held_max,
    vs.overflow, vs.rejected)
end

-- Client, end of the health pass: record when each host death happened here
-- and put the death time on the host's tick.
local function death_sync_after_health(store)
  local now = store.tick or 0
  local tl = tonumber(store.tick_length)
  local st = M._death_stats

  for id, k in pairs(M._death_tick) do
    local e = store.entities[id]
    local h = e and e.health
    if h and not h.dead and e.enemy and k <= now and h.ignore_damage
        and not e._mp_unkillable_at then
      -- Its host death is due but the health pass cannot kill it (late line).
      e._mp_unkillable_at = now
    end
    if h and h.dead then
      if e.enemy then
        local died = now
        if tl and tl > 0 and type(h.death_ts) == "number" then
          died = math.floor(h.death_ts / tl + 0.5)
        end
        local late = died - k
        if late == 0 then
          st.on_time = st.on_time + 1
        elseif late > 0 then
          st.late = st.late + 1
          if late > st.max_late then st.max_late = late end
        else
          st.early = st.early + 1
        end
        if late > 0 then
          -- Rare, so named at info (TASK-251 add-on, from TASK-236): the
          -- copy could not die at k (its own ignore_damage, seen below),
          -- or the host's death came after k here.
          local noted = M._death_noted[id]
          local why = "no known reason"
          if e._mp_unkillable_at then
            why = string.format("ignore_damage held from tick %d", e._mp_unkillable_at)
          elseif noted and noted > k then
            why = string.format("host death arrived at tick %d", noted)
          end
          M._late_death_log_n = M._late_death_log_n + 1
          local out = M._late_death_log_n <= M.LATE_DEATH_LOG_MAX and log.info or log.debug
          out("[DEATH_TICK] late death: id=%s %s died at tick %d, host tick %d (%+d): %s",
            tostring(id), tostring(e.template_name), died, k, late, why)
        elseif late ~= 0 then
          log.debug("[DEATH_TICK] id=%s %s died at tick %d, host tick %d (%+d)",
            tostring(id), tostring(e.template_name), died, k, late)
        end
        if late ~= 0 then
          -- Same death_ts as the host, so the same delete_after/removal
          -- tick. Only for a stamp already reached; k is never below
          -- now - K_WINDOW_BEHIND, so death_ts only moves back, by at most
          -- that much, and a body is never pinned.
          if k <= now and tl and tl > 0 and type(h.dead_lifetime) == "number" then
            h.death_ts = k * tl
            h.delete_after = h.death_ts + h.dead_lifetime
            st.aligned = st.aligned + 1
          end
        end
      end
      forget_death(id)
      M._live_hp[id] = nil
      M._gate_since[id] = nil
    elseif (not e and k < now - M.DEATH_NOTE_GRACE)
        or now - (M._death_noted[id] or now) > M.DEATH_NOTE_MAX_AGE then
      -- Host death tick passed and no such entity here (host-local id, or
      -- already removed), or a note older than any trusted lead: forget it.
      forget_death(id)
    end
  end

  if now >= M._death_stats_next then
    M._death_stats_next = now + M.DEATH_STATS_EVERY
    -- Per-enemy entries of enemies that left without a host death (S-5).
    for id in pairs(M._live_hp) do
      if store.entities[id] == nil then M._live_hp[id] = nil end
    end
    for id in pairs(M._gate_since) do
      if store.entities[id] == nil then M._gate_since[id] = nil end
    end
    if st.on_time + st.late + st.early + st.held_alive + st.fallback
        + st.rejected + st.bad + st.overflow + st.on_arrival
        + st.soldier_hp + st.soldier_skipped > 0 then
      log.info("[DEATH_TICK] tick=%d deaths on_time=%d late=%d (max %d) early=%d aligned=%d "
        .. "held_alive=%d fallback=%d held_events=%d held_max=%d overflow=%d rejected=%d bad=%d "
        .. "on_arrival=%d host_lead=%d (max %d) soldier_hits=%d soldier_deaths=%d "
        .. "soldier_skipped=%d",
        now, st.on_time, st.late, st.max_late, st.early, st.aligned,
        st.held_alive, st.fallback, M._held_n, st.held_max, st.overflow,
        st.rejected, st.bad, st.on_arrival, (M._host_seen or now) - now, st.max_lead,
        st.soldier_hp, st.soldier_deaths, st.soldier_skipped)
    end
    log_vis_stats("tick=" .. now)
    pcall(log_copy_kills, "tick=" .. now)
  end
end

-- Client: host_corrections "kill" with the host's death tick
-- (host_authority.apply_corrections). Returns true if it was queued.
function M.hold_host_death(id, tick, store)
  if id == nil then return false end
  -- The kill's tick is a host tick the host has reached. Corrections are
  -- flushed before combat batches (lockstep.lua update order), so it can
  -- arrive ahead of the batch whose ht covers it (review round 3).
  if death_sync_active(store) then note_host_tick(tick, store.tick or 0) end
  return hold_hp_event({t = "die", eid = id, k = tick}, store)
end

-- Client: a host tick the host has reached (host_spawns stamps), for the
-- trust window. Same checks as the combat_events batch `ht`.
function M.note_host_tick(ht, store)
  if not death_sync_active(store) then return end
  note_host_tick(ht, store.tick or 0)
end

local function reset_death_sync()
  local st = M._death_stats
  if st and st.on_time + st.late + st.early + st.held_alive + st.fallback
      + st.rejected + st.bad + st.overflow + st.on_arrival
      + st.soldier_hp + st.soldier_skipped > 0 then
    log.info("[DEATH_TICK] level total: deaths on_time=%d late=%d (max %d) early=%d aligned=%d "
      .. "held_alive=%d fallback=%d held_max=%d overflow=%d rejected=%d bad=%d "
      .. "on_arrival=%d max_host_lead=%d soldier_hits=%d soldier_deaths=%d soldier_skipped=%d",
      st.on_time, st.late, st.max_late, st.early, st.aligned,
      st.held_alive, st.fallback, st.held_max, st.overflow, st.rejected, st.bad,
      st.on_arrival, st.max_lead, st.soldier_hp, st.soldier_deaths, st.soldier_skipped)
  end
  if M._host_soldier_deaths > 0 then
    log.info("[SOLDIER_SYNC] level total: host sent %d barrack soldier deaths",
      M._host_soldier_deaths)
  end
  M._host_soldier_deaths = 0
  M._held_hp = {}
  M._held_n = 0
  M._held_roll_n = 0
  M._held_pop_n = 0
  M._held_fx_n = 0   -- W23B-03
  pcall(log_vis_stats, "level total:")
  pcall(log_copy_kills, "level total:")
  M._copy_kill_n, M._copy_kill_by = 0, {}
  M._copy_snap, M._copy_snap_tick = {}, nil
  M._held_vis_n = 0
  M._vis_stats = new_vis_stats()
  M._released_upto = nil
  M._host_seen = nil
  M._death_tick = {}
  M._death_noted = {}
  M._death_tick_n = 0
  M._live_hp = {}
  M._gate_since = {}
  M._death_stats = new_death_stats()
  M._death_stats_next = 0
  M._death_sync_errors = 0
end

--------------------------------------------------------------------------------
-- Host: Hook health system to capture damage and death events
--------------------------------------------------------------------------------

-- HERO HIT proof line (TASK-346), host only: a player hero's damage on an
-- enemy. The attacker is damage.source_id (all/components.lua:96) on the
-- store.damage_queue entries the game's health pass applies (all/systems.lua
-- sys.health:on_update, :963ff; an entry with damage_applied set is spent
-- and removed). A hero's own hit names the hero; a bullet, modifier or aura
-- names it one step up (bullet.source_id, all/scripts.lua:1808;
-- modifier.source_id / aura.source_id, all/components.lua:935, :1086).
-- A player hero, not a stage hero, as hero_spawn's is_player_hero (no
-- hero.stage_hero). Info once per hero template per level attempt, debug
-- after that. The queue is read before the pass and the applied damage after.
M._hero_hit_seen = {}   -- hero template -> true once its info line is out
M._hero_hit_buf = {}    -- per tick: d, hero template, enemy template, ...

-- The player hero behind source id sid, or nil. On M: this chunk is at
-- LuaJIT's 200 locals.
function M._hit_hero(store, sid)
  local s = sid ~= nil and store.entities[sid] or nil
  if type(s) ~= "table" then return nil end
  if s.hero == nil then
    local c = s.bullet or s.modifier or s.aura
    local up = type(c) == "table" and c.source_id or nil
    s = up ~= nil and store.entities[up] or nil
    if type(s) ~= "table" then return nil end
  end
  if type(s.hero) ~= "table" or s.hero.stage_hero then return nil end
  return s
end

-- Damage with no source: a bolt inserts its bullet.mod without
-- modifier.source_id (all/scripts.lua:3214-3220), and that modifier queues
-- its damage with d.source_id = nil (Thor's thunderclap, kr1/game_scripts.lua
-- :8479). Such an entry names the player hero whose ranged bullet template
-- carries the modifier (bullet.mod / bullet.mods) when a live sourceless
-- modifier of that template targets the same enemy; its splash on other
-- enemies isn't counted. Built once per pass, only when such an entry is
-- there: enemy id -> hero, in reused tables. Pairs order only picks which
-- hero a log line names.
M._hero_hit_mods = {}   -- modifier template -> player hero
M._hero_hit_unsrc = {}  -- enemy id -> player hero
function M._unsourced_map(store)
  local mods, map, E = M._hero_hit_mods, M._hero_hit_unsrc, package.loaded["entity_db"]
  for k in pairs(mods) do mods[k] = nil end
  for k in pairs(map) do map[k] = nil end
  if type(E) ~= "table" or type(E.get_template) ~= "function" then return map end
  for _, h in pairs(store.entities) do
    local r = type(h) == "table" and type(h.hero) == "table" and not h.hero.stage_hero
      and type(h.ranged) == "table" and h.ranged.attacks or nil
    if type(r) == "table" then
      for _, a in ipairs(r) do
        local tpl = type(a) == "table" and type(a.bullet) == "string"
          and E:get_template(a.bullet)
        local b = type(tpl) == "table" and tpl.bullet or nil
        if type(b) == "table" then
          if b.mod ~= nil then mods[b.mod] = h end
          if type(b.mods) == "table" then
            for _, mn in ipairs(b.mods) do mods[mn] = h end
          end
        end
      end
    end
  end
  if next(mods) == nil then return map end
  for _, e in pairs(store.entities) do
    local m = type(e) == "table" and e.modifier or nil
    if type(m) == "table" and m.source_id == nil and m.target_id ~= nil
        and mods[e.template_name] then
      map[m.target_id] = mods[e.template_name]
    end
  end
  return map
end

-- Before the health pass: the unspent entries a player hero sent to an
-- enemy, into the reused buffer. Returns how many slots it filled.
function M.hero_hits_before(store)
  local q, buf, n, unsrc = store.damage_queue, M._hero_hit_buf, 0, nil
  if type(q) ~= "table" or type(store.entities) ~= "table" then return 0 end
  for i = 1, #q do
    local d = q[i]
    if type(d) == "table" and d.damage_applied == nil then
      local t = store.entities[d.target_id]
      if type(t) == "table" and t.enemy ~= nil then
        local h
        if d.source_id ~= nil then
          h = M._hit_hero(store, d.source_id)
        else
          unsrc = unsrc or M._unsourced_map(store)
          h = unsrc[d.target_id]
        end
        if h then
          buf[n + 1], buf[n + 2], buf[n + 3] = d, h.template_name, t.template_name
          n = n + 3
        end
      end
    end
  end
  return n
end

-- After the health pass: one line per hit from the buffer, then clear it.
function M.hero_hits_after(n, store)
  local buf = M._hero_hit_buf
  for i = 1, n, 3 do
    local d, hero, on = buf[i], buf[i + 1], buf[i + 2]
    local v = type(d) == "table" and d.damage_applied or nil
    local dmg = (type(v) == "number" and v == v) and math.floor(v) or 0
    local key = tostring(hero)
    if dmg > 0 and type(d) == "table" and d.target_id ~= nil then
      M._hero_hit_by[d.target_id] = key   -- TASK-478: the dmg event below names it
    end
    if dmg > 0 and not M._hero_hit_seen[key] then
      M._hero_hit_seen[key] = true
      log.info("HERO HIT %s on=%s dmg=%d tick=%s", key, tostring(on), dmg,
        tostring(store.tick))
    else
      log.debug("HERO HIT %s on=%s dmg=%d tick=%s", key, tostring(on), dmg,
        tostring(store.tick))
    end
  end
  for i = 1, n do buf[i] = nil end
end

-- TASK-478 (M2): enemy host id -> player hero template of the hits in this
-- health pass (hero_hits_after). The capture below sends it as the dmg
-- event's hh and empties it after the pass.
M._hero_hit_by = {}

-- Client (TASK-478, M2): the HERO HIT line from a host dmg event the host
-- tied to a player hero (hh, checked by event_ok), applied to this side's
-- copy of the enemy. Info once per hero per level attempt (_hero_hit_seen,
-- emptied at level entry and restart as on the host), debug after. hh is
-- the peer's: at most HERO_HIT_CLIENT_INFO_MAX info lines per attempt
-- (_hero_hit_cn), only on an enemy copy (the host tags enemies only), and
-- dmg clamped to 0..999999999 for %d.
M.HERO_HIT_CLIENT_INFO_MAX = 4   -- an honest host sends one hh per player hero
M._hero_hit_cn = 0
function M.client_hero_hit(ev, entity, store)
  if type(entity) ~= "table" or entity.enemy == nil then return end
  local key = tostring(ev.hh)
  local dmg = finite_number(ev.v) and math.max(0, math.min(math.floor(ev.v), 999999999)) or 0
  local on = tostring(entity.template_name)
  if dmg > 0 and not M._hero_hit_seen[key]
      and M._hero_hit_cn < M.HERO_HIT_CLIENT_INFO_MAX then
    M._hero_hit_seen[key] = true
    M._hero_hit_cn = M._hero_hit_cn + 1
    log.info("HERO HIT %s on=%s dmg=%d tick=%s host_tick=%s (client copy)", key, on, dmg,
      tostring(store.tick), tostring(ev.k))
  else
    log.debug("HERO HIT %s on=%s dmg=%d tick=%s host_tick=%s (client copy)", key, on, dmg,
      tostring(store.tick), tostring(ev.k))
  end
end

--------------------------------------------------------------------------------
-- Damage pops and death types on the client (TASK-414)
--
-- The client empties its damage queue before sys.health (below), so its
-- sys.pops (all/systems.lua:1194-1225) never sees a hit, and a copy dies with
-- last_damage_types 0: no fx_unit_explode or disintegrate fx
-- (all/script_utils.lua:2606-2631). Only sys.health sets that field
-- (systems.lua:984), and it clears it at the end of each pass on a unit that
-- is still alive (:1105).
-- Host, after its health pass: each entry spent in this pass (damage_applied
-- set) that has a pop gets the pops system's own roll here (systems.lua
-- :1209-1210) and is left with only the pop it rolled, or none, so the
-- host's pops system makes exactly that one. That pop goes as `pop`
-- {n = template, e = entity_key of the unit it shows over, ot = that unit
-- is the hit one, k}. A die carries dt, the dead unit's last_damage_types.
-- Client: a pop is held to its health pass of tick k and made as sys.pops
-- makes it; a die's dt is or-ed into the copy's last_damage_types before
-- the health pass that kills it, which keeps it (a dead unit's isn't cleared).
-- No damage is applied on the client: HP and death stay the host's.
--------------------------------------------------------------------------------
M.POP_MAX_PER_PASS = 32   -- host: pops sent per health pass; more stay host only
M.MAX_HELD_POPS = 512     -- client: pops in _held_hp (also counted in _held_n)
M.POP_MAX_PER_TICK = 32   -- client: pops made per client tick; more are dropped (pop_cap)
-- Client pop budget (S414-1, fx_budget_take's shape): a pop lives 0.9 s
-- (all/templates.lua:987-1000), so at most about BURST + 0.9 * PER_S are alive.
M.POP_BUDGET_BURST = 64
M.POP_BUDGET_PER_S = 60
M.POP_NAME_MAX = 48
M.POP_KEY_MAX = 32        -- "h:<holder>:<slot>" or a hero template
M.DAMAGE_TYPES_MIN = -2147483648   -- bit.bor's signed result for DAMAGE_FX_EXPLODE
M.DAMAGE_TYPES_MAX = 4294967295    -- DAMAGE_ALL (all/constants.lua)
M.POP_TILT_DEG = 21                -- systems.lua:1222
M._held_pop_n = 0
-- W23B-03: held MIRROR copies (M.hold_fx). Honest worst case: two players'
-- atomic freezes (10 slabs each) and scrolls (1 each) in one lead, 22.
M.MAX_HELD_FX = 64
M._held_fx_n = 0
M._pop_tick, M._pop_tick_n = nil, 0   -- client: the tick pops were last made in, how many
M._pop_budget, M._pop_budget_ts = 0, nil

-- A pop step threw: counted, the first one a level at error (WARDEN-296).
function M.pop_err(field, err)
  HR.tally_count(field)
  if M._tally[field] == 1 then
    log.error("[DAMAGE_POP] %s: %s", field, tostring(err))
  end
end

-- Client: one unit of the pop budget, refilled on this side's own tick_ts;
-- full again when the clock goes back (a new store or restart).
function M.pop_budget_take(now_ts)
  if not finite_number(now_ts) then now_ts = 0 end
  local last = M._pop_budget_ts
  if last == nil or now_ts < last then
    M._pop_budget = M.POP_BUDGET_BURST
  else
    M._pop_budget = math.min(M.POP_BUDGET_BURST,
      M._pop_budget + (now_ts - last) * M.POP_BUDGET_PER_S)
  end
  M._pop_budget_ts = now_ts
  if M._pop_budget < 1 then return false end
  M._pop_budget = M._pop_budget - 1
  return true
end

-- A template the client may make for a host pop (S414-2): one that removes
-- itself (tween.remove, the base `pop`, all/templates.lua:978-986) and runs
-- no script. Every pop_ template in KR1, KRF and KRO is register_t(name,
-- "pop") with none of these changed.
function M.pop_template_ok(tpl)
  return type(tpl) == "table" and type(tpl.tween) == "table" and tpl.tween.remove == true
    and tpl.main_script == nil and tpl.health == nil and tpl.unit == nil
end

-- A host pop's key the client can resolve to the same unit: a string key
-- (tower, barrack slot, hero), or a host id on an enemy or a host-spawned
-- soldier (reinforcement, summon, TASK-413 tower unit). Any other number is
-- this machine's own id (a barrack soldier with no slot).
function M.pop_key_ok(pe, key)
  if type(key) == "string" then return true end
  return type(key) == "number" and (pe.enemy ~= nil or pe._mp_is_reinforcement == true)
end

-- Host: a dead unit's damage types for its die, or nil (none to send).
function M.death_types(entity)
  local v = entity.health.last_damage_types
  if type(v) ~= "number" or v == 0 then return nil end
  HR.tally_count("dt_sent")
  return v
end

-- Host, after its health pass of tick k: roll and send this pass's pops.
function M.pops_capture(store, k)
  local q, sent = store.damage_queue, 0
  if type(q) ~= "table" then return end
  local E = package.loaded["entity_db"]
  local tpls = type(E) == "table" and type(E.entities) == "table" and E.entities or {}
  for _, d in pairs(q) do
    local list = type(d) == "table" and d.damage_applied ~= nil and d.target_id ~= nil
      and d.pop or nil
    if type(list) == "table" and #list > 0 then
      local source, target = store.entities[d.source_id], store.entities[d.target_id]
      local pe = (source and (source.enemy or source.soldier)) and source or target
      if pe then
        if (not d.pop_chance or math.random() < d.pop_chance)
            and (not d.pop_conds or bit.band(d.damage_result or 0, d.pop_conds) ~= 0) then
          local name = list[math.random(1, #list)]
          d.pop, d.pop_chance, d.pop_conds = {name}, nil, nil
          local tpl = tpls[name]
          if type(tpl) == "table" and tpl.pop_over_target and target then pe = target end
          local key = entity_key(pe)
          if type(name) ~= "string" or not M.pop_key_ok(pe, key) then
            HR.tally_count("pop_unkeyed")   -- e.g. a barrack soldier with no slot here
          elseif sent >= M.POP_MAX_PER_PASS then
            HR.tally_count("pop_unsent")
          else
            sent = sent + 1
            push_event({t = "pop", n = name, e = key, ot = (pe == target) or nil, k = k})
            HR.tally_count("pop_sent")
          end
        else
          d.pop = nil
        end
      end
    end
  end
end

-- Client: the checks on a host pop and a die's dt (event_ok).
function M.pop_event_ok(ev)
  local n, e, k = ev.n, ev.e, ev.k
  local key_ok = (finite_number(e) and e == math.floor(e) and e >= 1
      and e <= M.MAX_HOST_ID)   -- TASK-490: resolve_entity takes only a host copy
    or (type(e) == "string" and #e <= M.POP_KEY_MAX and e:match("^[%w_:]+$") ~= nil)
  return type(n) == "string" and #n <= M.POP_NAME_MAX and n:sub(1, 4) == "pop_"
    and n:match("^[%w_]+$") ~= nil and key_ok and (ev.ot == nil or ev.ot == true)
    and (k == nil or (finite_number(k) and k == math.floor(k) and k >= 0))
end

function M.death_types_ok(v)
  return finite_number(v) and v == math.floor(v) and v >= M.DAMAGE_TYPES_MIN
    and v <= M.DAMAGE_TYPES_MAX
end

-- Client: a host die's damage types on its copy (apply_hp_event).
function M.apply_death_types(entity, dt)
  local h = entity.health
  h.last_damage_types = bit.bor(tonumber(h.last_damage_types) or 0, dt)
  HR.tally_count("dt_applied")
end

-- Client: make a host pop over this side's unit, as sys.pops does
-- (systems.lua:1209-1225).
function M.pop_apply(ev, store)
  local now = store.tick
  if M._pop_tick ~= now then M._pop_tick, M._pop_tick_n = now, 0 end
  if M._pop_tick_n >= M.POP_MAX_PER_TICK then
    HR.tally_count("pop_cap")
    return
  end
  M._pop_tick_n = M._pop_tick_n + 1
  local pe = resolve_entity(ev.e, store)
  if type(pe) ~= "table" or store.entities[pe.id] ~= pe or type(pe.pos) ~= "table" then
    HR.tally_count("pop_gone")
    return
  end
  local E = package.loaded["entity_db"]
  local sim = M._lockstep and M._lockstep.simulation
  local tpl = type(E) == "table" and type(E.entities) == "table" and E.entities[ev.n] or nil
  if not M.pop_template_ok(tpl) or type(sim) ~= "table" then
    HR.tally_count("pop_bad")
    return
  end
  if not M.pop_budget_take(store.tick_ts) then
    HR.tally_count("pop_cap")
    return
  end
  local p = E:create_entity(ev.n)
  local u = pe.unit
  local y = pe.pos.y
  if u and u.pop_offset then
    y = y + u.pop_offset.y
  elseif ev.ot and u and u.hit_offset then
    y = y + u.hit_offset.y
  end
  p.pos = {x = pe.pos.x, y = y + (p.pop_y_offset or 0)}
  local s = p.render and p.render.sprites and p.render.sprites[1]
  if s then
    s.r = math.random(-M.POP_TILT_DEG, M.POP_TILT_DEG) * math.pi / 180
    s.ts = store.tick_ts
  end
  sim:queue_insert_entity(p)
  HR.tally_count("pop_shown")
end

-- Client: pop_apply, a throw counted (WARDEN-296).
function M.pop_apply_safe(ev, store)
  local ok, err = pcall(M.pop_apply, ev, store)
  if not ok then M.pop_err("pop_apply_err", err) end
end

-- Client: hold a pop to the health pass of tick k (release_bucket), or false
-- to make it now: k reached or none (late), no health hook, outside the
-- trust window, or a full hold (early).
function M.hold_pop(ev, store)
  local now = store.tick or 0
  if type(ev.k) ~= "number" or ev.k <= now then
    HR.tally_count("pop_late")
    return false
  end
  if not death_sync_active(store) or not k_in_window(ev.k, now)
      or M._held_n >= M.MAX_HELD_HP_EVENTS or M._held_pop_n >= M.MAX_HELD_POPS then
    HR.tally_count("pop_early")
    return false
  end
  local held = M.held_copy(ev)
  if not held then
    M.held_bad(ev)
    return false
  end
  if M._released_upto == nil then M._released_upto = now end
  local due = ev.k
  if due <= M._released_upto then due = M._released_upto + 1 end
  local bucket = M._held_hp[due]
  if not bucket then
    bucket = {}
    M._held_hp[due] = bucket
  end
  bucket[#bucket + 1] = held
  M._held_n = M._held_n + 1
  M._held_pop_n = M._held_pop_n + 1
  return true
end

-- Client (W23B-03, TASK-715 run 20261223-201502): a MIRROR row with `hold`
-- (a shop item's own visual) waits for the health pass of the host's tick k,
-- as the item's tpm mods do (hold_tpm), so the copy shows with the effect it
-- belongs to, not host_lead ticks early on arrival. False to draw it now: no
-- hold row, k reached or none, no health hook, outside the trust window, or
-- a full hold (MAX_HELD_FX, or MAX_HELD_HP_EVENTS for all held events).
function M.hold_fx(ev, store)
  local m = M.MIRROR[ev.tmpl]
  local now = store.tick or 0
  if not (m and m.hold) or type(ev.k) ~= "number" or ev.k <= now then return false end
  if not death_sync_active(store) or not k_in_window(ev.k, now)
      or M._held_n >= M.MAX_HELD_HP_EVENTS or M._held_fx_n >= M.MAX_HELD_FX then
    HR.tally_count("fx_early")
    return false
  end
  local held = M.held_copy(ev)
  if not held then
    M.held_bad(ev)
    return false
  end
  if M._released_upto == nil then M._released_upto = now end
  local due = ev.k
  if due <= M._released_upto then due = M._released_upto + 1 end
  local bucket = M._held_hp[due]
  if not bucket then
    bucket = {}
    M._held_hp[due] = bucket
  end
  bucket[#bucket + 1] = held
  M._held_n = M._held_n + 1
  M._held_fx_n = M._held_fx_n + 1
  return true
end

local function install_health_hook(simulation)
  if M._health_system_hooked then return true end
  if not simulation or not simulation.systems_on_update then return false end

  local health_sys = nil
  for _, sys in ipairs(simulation.systems_on_update) do
    if sys.name == "health" then
      health_sys = sys
      break
    end
  end

  if not health_sys then
    log.error("Could not find health system in simulation.systems_on_update")
    return false
  end

  M._original_health_update = health_sys.on_update

  health_sys.on_update = function(self, dt, ts, store)
    -- HP snapshot is taken earlier in main_script hook (via snapshot_hp)
    -- so we catch healing from coroutines. If no early snapshot exists
    -- (e.g. first frame), take one now as fallback.
    if M._is_host and M._mp_active and next(M._prev_hp) == nil
        and store and store.entities then
      M._prev_hp = {}
      for id, entity in pairs(store.entities) do
        if entity.health and not entity.health.dead then
          M._prev_hp[id] = entity.health.hp
        end
      end
    end

    -- CLIENT: Clear damage_queue right before health system processes it.
    -- ALL combat damage comes from the host via combat events (dmg/die).
    -- No local entity should be dealing damage on the client.
    if not M._is_host and M._mp_active and store and store.damage_queue then
      store.damage_queue = {}
    end

    -- CLIENT: the death loop adds e.enemy.gold; the host's absolute gold is
    -- the only source of that reward (TASK-021).
    local guard_gold = gold_guard_active(store)
    local gold_before = guard_gold and store.player_gold or nil

    -- CLIENT: apply the host's HP events that are due at this tick and keep
    -- enemies alive until their host death tick (TASK-026).
    local death_sync = death_sync_active(store)
    if death_sync then
      local ok, err = pcall(death_sync_before_health, store)
      if not ok then death_sync_error("before", err) end
    end

    -- HOST: the player heroes' hits in this pass (TASK-346).
    local hero_hits = 0
    if M._is_host and M._mp_active and store and store.damage_queue then
      local ok, n = pcall(M.hero_hits_before, store)
      if ok then hero_hits = n end
    end

    -- Run original health system (processes damage_queue)
    M._original_health_update(self, dt, ts, store)

    if hero_hits > 0 then pcall(M.hero_hits_after, hero_hits, store) end

    if guard_gold then
      restore_client_gold(store, gold_before, "health")
    end

    -- After health system runs, capture damage and death events.
    -- k = the host's store.tick of this health pass (TASK-026): the client
    -- applies the event in its own health pass of the same tick.
    if M._is_host and M._mp_active and store and store.entities then
      local k = store.tick
      local pok, perr = pcall(M.pops_capture, store, k)   -- TASK-414
      if not pok then M.pop_err("pop_capture_err", perr) end
      for id, prev_hp in pairs(M._prev_hp) do
        local entity = store.entities[id]
        -- A barrack soldier is named by holder and slot (TASK-064); one with
        -- no slot the client could match sends nothing (its raw id can't).
        local bh, bs
        -- A tower unit the host spawned (TASK-413) goes by its host id.
        local barrack = entity and entity.health and not entity.hero
          and type(entity.soldier) == "table" and entity.soldier.tower_id ~= nil
          and not entity._mp_is_reinforcement
        if barrack then bh, bs = barrack_slot(entity, store) end
        local tid, eid = id, id
        if barrack then tid, eid = nil, nil end
        if entity and entity.health and (bs ~= nil or not barrack) then
          -- The exact HP, never rounded (TASK-097): HP can be fractional
          -- (courage heals 0.15 * hp_max, kr1/game_scripts.lua:8353), and a
          -- host unit at 0.5 HP, rounded down to 0, died on the client.
          local cur_hp = entity.health.hp
          -- Damage event: HP decreased
          if cur_hp and prev_hp and cur_hp < prev_hp then
            push_event({
              t = "dmg",
              tid = tid, bh = bh, bs = bs,
              v = math.floor(prev_hp - cur_hp),
              hp = cur_hp,
              k = k,
              hh = tid ~= nil and M._hero_hit_by[tid] or nil,   -- TASK-478
            })
          end
          -- Heal event: HP increased (shaman heal, regeneration, etc.)
          if cur_hp and prev_hp and cur_hp > prev_hp then
            push_event({
              t = "heal",
              tid = tid, bh = bh, bs = bs,
              hp = cur_hp,
              k = k,
            })
          end
          -- Death event: was alive, now dead. prev_hp is there only for an
          -- entity alive at the snapshot, at any hp: a 0-HP polymorph sheep
          -- (hp = floor(hp * 0.5), all/scripts.lua:5969-5971) dies in its
          -- first pass, and without this die the client kept it alive 90
          -- ticks (TASK-441 LINK-125, L09 enemy_sheep_ground).
          if entity.health.dead and prev_hp ~= nil then
            local rg = not barrack and M.rag_flag(entity) or nil   -- TASK-265
            local tw = not barrack and not rg and M.twister_flag(entity) or nil   -- TASK-489
            push_event({
              t = "die",
              eid = eid, bh = bh, bs = bs,
              tmpl = entity.template_name,
              k = k,
              rg = rg,
              tw = tw,
              dt = M.death_types(entity),   -- TASK-414
            })
            if rg then M._tally.rag_sent = (M._tally.rag_sent or 0) + 1 end
            if tw then M._tally.tw_sent = (M._tally.tw_sent or 0) + 1 end
            if barrack then
              M._host_soldier_deaths = M._host_soldier_deaths + 1
              local t, tmpl = M._tally, tostring(entity.template_name)
              t.deaths = t.deaths + 1
              t.death_by[tmpl] = (t.death_by[tmpl] or 0) + 1
              soldier_log("[SOLDIER_SYNC] host soldier died h:%s:%s %s tick=%s",
                tostring(bh), tostring(bs), tostring(entity.template_name), tostring(k))
            end
          end
          -- J.T.'s on_damage set `dying` in this pass (TASK-120).
          if entity.dying == true and entity.template_name == M.JT_TEMPLATE then
            capture_jt_dying(entity, store, k)
          end
        elseif not entity then
          -- Entity was removed (instant death/removal)
          if prev_hp ~= nil then   -- alive at the snapshot, as above
            push_event({
              t = "die",
              eid = id,
              k = k,
            })
          end
        end
      end
      M._prev_hp = {}
      if next(M._hero_hit_by) ~= nil then M._hero_hit_by = {} end   -- TASK-478
      -- Barrack soldiers another script revived (TASK-251 gap 2).
      if not pcall(HR.capture_slot_revives, store) then M._dead_slots = {} end
      -- Ranged holds of enemies that left alive (TASK-261 round 3).
      if not pcall(M.rng_clear_left, store) then M._rng_holders = {} end
      -- The level boss's phase signals read from the next tick on (TASK-129).
      pcall(capture_boss_signals, store)
      -- Sleepers woken and boss holds in this tick (TASK-272).
      if not pcall(HR.est_capture, store) then M._est_tracked = {} end
      -- Frontiers level phases, read from the next tick on (TASK-172).
      if not pcall(capture_level_phases, store) then M._phase_tracked = {} end
      -- Frontiers boss teleports (TASK-275).
      if not pcall(function() HR.bm().host_after_health(M, store) end) then
        pcall(function() HR.bm().drop_state(M) end)
      end
      -- Host modifiers inserted in this tick (TASK-275).
      if not pcall(function() HR.vm().host_after_health(M, store) end) then M._vm = nil end
    end

    if death_sync then
      local ok, err = pcall(death_sync_after_health, store)
      if not ok then death_sync_error("after", err) end
      -- Enemy casts due at the next tick's main_script pass (TASK-093).
      if not pcall(release_casts, store) then M._cast_held = {} end
      -- Ranged holds due at the next tick's main_script pass (TASK-116).
      if not pcall(release_rng, store) then reset_rng_hold() end
      -- Boss phase signals due then, and the level script's boss (TASK-129).
      local ok, err = pcall(boss_after_health, store)
      if not ok then
        M._boss_held = {}
        death_sync_error("boss signals", err)
      end
      -- Frontiers level phases due then (TASK-172).
      ok, err = pcall(level_phases_after_health, store)
      if not ok then
        M._phase_held = {}
        death_sync_error("level phases", err)
      end
      -- Plant blocks due then (TASK-280), apart from the boss signals so an
      -- error in either leaves the other's held events alone (WARDEN-126).
      ok, err = pcall(HR.pblk_after_health, store)
      if not ok then
        M._pblk_held = {}
        death_sync_error("plant blocks", err)
      end
      -- Frontiers boss teleports, tentacles and tower blocks (TASK-275).
      ok, err = pcall(function() HR.bm().client_after_health(M, store) end)
      if not ok then
        pcall(function() HR.bm().drop_state(M) end)   -- its blocks released (S275b-1)
        death_sync_error("boss mirror", err)
      end
      -- Host modifiers and hero visuals due then (TASK-275).
      ok, err = pcall(function() HR.vm().client_after_health(M, store) end)
      if not ok then
        M._vm = nil
        death_sync_error("visual mirror", err)
      end
      -- Power seals due then (TASK-299).
      ok, err = pcall(function() HR.ps().client_after_health(M, store) end)
      if not ok then death_sync_error("power seal", err) end
    end
  end

  M._health_system_hooked = true
  log.info("Health system HOOKED for damage/death capture")
  return true
end

local function remove_health_hook(simulation)
  if not M._health_system_hooked or not simulation then return end
  if not simulation.systems_on_update then return end

  for _, sys in ipairs(simulation.systems_on_update) do
    if sys.name == "health" and M._original_health_update then
      sys.on_update = M._original_health_update
      break
    end
  end

  M._original_health_update = nil
  M._health_system_hooked = false
  log.info("Health system hook removed")
end

--------------------------------------------------------------------------------
-- Host: Send batched events
--------------------------------------------------------------------------------

function M.flush_events()
  if not M._is_host or #M._event_queue == 0 then return end
  if not M._lockstep or not M._lockstep.lobby_ready then return end

  local now = os.clock()
  if now - M._last_send < M.SEND_INTERVAL then return end
  M._last_send = now

  M._seq = M._seq + 1
  M._batches_sent = M._batches_sent + 1
  M._events_sent = M._events_sent + #M._event_queue

  local batch = M._event_queue
  M._event_queue = {}

  -- ht: the host tick at send time. Every k in the batch is <= ht; the
  -- client uses it to size its trust window for k (TASK-026 round 2).
  local store = M._lockstep.store
  M._lockstep.send_game_command("combat_events", {
    seq = M._seq,
    ht = store and store.tick or nil,
    ev = batch,
  }, true)  -- skip_local (host doesn't need to replay its own events)
end

--------------------------------------------------------------------------------
-- Client: Apply combat events from host
--------------------------------------------------------------------------------

-- Field checks for one host event before it touches an entity (security
-- P-4, TASK-028). anim: a string name and a sprite index. proj:
-- a template name (create_entity also takes a table) and finite numbers for
-- everything written into the bullet. dmg/heal/die: hp, k and the id are
-- checked where they are used (apply_hp_event, hold_hp_event).
local MAX_EVENT_NAME_LEN = 64
local MAX_SPRITE_IDX = 64

local function template_ok(v)
  return type(v) == "string" and #v <= MAX_EVENT_NAME_LEN and v:match("^[%w_]+$") ~= nil
end

local function finite_or_nil(v)
  return v == nil or finite_number(v)
end

-- Ice storm spike fields (TASK-100): what the honest host can send, else
-- the spike event is dropped (no copy, so nothing drawn and no other look).
local function ice_spike_fields_ok(ev)
  return (ev.si == 1 or ev.si == 2) and type(ev.fl) == "boolean"
    and finite_number(ev.sdl) and ev.sdl >= 0 and ev.sdl <= M.ICE_SPIKE_MAX_DELAY
end

-- Dracolich spine fields (TASK-359), as above: else the spine is dropped.
function M.spine_fields_ok(ev)
  local si = ev.si
  return finite_number(si) and si == math.floor(si) and si >= 1 and si <= M.SPINE_MAX_IDX
    and type(ev.fl) == "boolean"
    and finite_number(ev.sdl) and ev.sdl >= 0 and ev.sdl <= M.SPINE_MAX_DELAY
end

-- A proj's shot index (TASK-219): none, or a whole number 0..MAX_SHOT_INDEX.
local function shot_index_ok(v)
  return v == nil or (finite_number(v) and v == math.floor(v) and v >= 0
    and v <= M.MAX_SHOT_INDEX)
end

-- A proj's mod fields (TASK-264, see M.MAX_PROJ_MOD_DURATION). A renamed mod
-- is the bullet template's own mod plus "_l" and a level, the one rename a
-- game maker makes (KRO faerie dragon, S264-3), a modifier template on this
-- side, and not a host-rolled teleport (those come as tpm).
function M.proj_mod_renamed_ok(base, name, E)
  if type(base) ~= "string" or type(name) ~= "string" then return false end
  if name:sub(1, #base) ~= base or not name:sub(#base + 1):match("^_l%d+$")
      or M.TPM_TEMPLATES[name] then
    return false
  end
  local t = type(E) == "table" and type(E.entities) == "table" and E.entities[name]
  return type(t) == "table" and type(t.modifier) == "table"
end

-- A shot-time mod (M.SHOT_TIME_MODS): the bullet template has no mod of its
-- own, and name is the one listed for it, a modifier template on this side.
function M.proj_mod_shot_ok(bullet_tmpl, base, name, E)
  if base or type(bullet_tmpl) ~= "string" or M.SHOT_TIME_MODS[bullet_tmpl] ~= name then
    return false
  end
  local t = type(E) == "table" and type(E.entities) == "table" and E.entities[name]
  return type(t) == "table" and type(t.modifier) == "table"
end

-- A host count for a PROJ_COPY_FIELDS bullet (TASK-274): a whole number
-- 0..its max, only for a template listed with a max.
function M.proj_count_ok(v, cf)
  return type(cf) == "table" and type(cf.max) == "number" and finite_number(v)
    and v == math.floor(v) and v >= 0 and v <= cf.max
end

function M.proj_mod_duration_ok(v)
  return finite_number(v) and v > 0 and v <= M.MAX_PROJ_MOD_DURATION
end

-- Host: bm and mdu for one bullet, or nil. bm is the mod's name when its
-- maker renamed it or set it at shot time (TASK-415), or with mdu; mdu is
-- this side's mod template duration, sent only for a bullet a hero's script
-- made (its level_up wrote it).
function M.proj_mod_fields(entity, E)
  local mod = entity.bullet.mod
  if not template_ok(mod) or type(E) ~= "table" or type(E.entities) ~= "table" then
    return nil, nil
  end
  local bt = E.entities[entity.template_name]
  local base = type(bt) == "table" and type(bt.bullet) == "table" and bt.bullet.mod or nil
  local renamed = mod ~= base
  local shot = false   -- a shot-time mod: never with mdu (S415-3)
  if renamed and not M.proj_mod_renamed_ok(base, mod, E) then
    if not M.proj_mod_shot_ok(entity.template_name, base, mod, E) then return nil, nil end
    shot = true
  end
  if M.TPM_TEMPLATES[mod] or M.HOST_ONLY_BULLET_MODS[mod] then return nil, nil end
  local mdu = nil
  local maker = rawget(_G, "_mp_current_script_entity")
  if type(maker) == "table" and maker.hero and not shot then
    local mt = E.entities[mod]
    local d = type(mt) == "table" and type(mt.modifier) == "table" and mt.modifier.duration
    if M.proj_mod_duration_ok(d) then mdu = d end
  end
  if renamed or mdu ~= nil then return mod, mdu end
  return nil, nil
end

-- Client: the host's mod on a bullet copy, and its duration in that mod's
-- template, as the host's level_up wrote it there. A bm that is neither the
-- copy's own mod nor a rename of it is skipped (the copy keeps its own), and
-- so is a host-rolled teleport's or a host-only mod (S264-2, TASK-265).
function M.apply_proj_mod(ev, bullet, E)
  local t = M._tally
  local cur = bullet.bullet.mod
  local mt = type(E) == "table" and type(E.entities) == "table" and E.entities[ev.bm]
  -- A shot-time mod (TASK-415) takes no mdu: its template stays as it is (S415-3).
  local shot = ev.bm ~= cur and not M.proj_mod_renamed_ok(cur, ev.bm, E)
  if (shot and not M.proj_mod_shot_ok(ev.tmpl, cur, ev.bm, E))
      or M.TPM_TEMPLATES[ev.bm] or M.HOST_ONLY_BULLET_MODS[ev.bm]
      or type(mt) ~= "table" or type(mt.modifier) ~= "table" then
    t.pmod_skipped = (t.pmod_skipped or 0) + 1
    return
  end
  t.pmod_applied = (t.pmod_applied or 0) + 1
  if ev.bm ~= cur then
    bullet.bullet.mod = ev.bm
    t.pmod_renamed = (t.pmod_renamed or 0) + 1
  end
  if ev.mdu ~= nil and not shot and mt.modifier.duration ~= ev.mdu then
    local old = mt.modifier.duration
    mt.modifier.duration = ev.mdu
    t.pmod_du_set = (t.pmod_du_set or 0) + 1
    if not t["pmod_logged:" .. ev.bm] then   -- once per template and level
      t["pmod_logged:" .. ev.bm] = true
      log.info("[PROJ_MOD] client %s duration %s -> %s (host's, from %s)", ev.bm,
        tostring(old), tostring(ev.mdu), tostring(ev.tmpl))
    end
  end
end

-- The aura table of a PROJ_PAYLOADS entry's template in E, or nil (TASK-276).
function M.payload_aura(E, pp)
  local pt = type(pp) == "table" and type(E) == "table" and type(E.entities) == "table"
    and E.entities[pp.tmpl]
  return type(pt) == "table" and type(pt.aura) == "table" and pt.aura or nil
end

-- A host payload duration (TASK-276): a finite number in [min, max].
function M.proj_payload_du_ok(v, pp)
  return type(pp) == "table" and finite_number(v) and v >= pp.min and v <= pp.max
end

-- Client, a PROJ_PAYLOADS bullet copy (TASK-276): its payload template gets
-- the host's duration (or the fallback) and cycles = 0 (see PROJ_PAYLOADS).
function M.apply_proj_payload(ev, E)
  local t = M._tally
  local pp = M.PROJ_PAYLOADS[ev.tmpl]
  local pa = M.payload_aura(E, pp)
  if not pa then
    t.pload_skipped = (t.pload_skipped or 0) + 1
    return
  end
  local d = ev.pd or pp.fallback
  local f = ev.pd ~= nil and "pload_set" or "pload_fallback"
  t[f] = (t[f] or 0) + 1
  if pa.duration ~= d or pa.cycles ~= 0 then
    local old = pa.duration
    pa.duration, pa.cycles = d, 0
    if not t["pload_logged:" .. pp.tmpl] then   -- once per template and level
      t["pload_logged:" .. pp.tmpl] = true
      log.info("[PROJ_PAYLOAD] client %s aura duration %s -> %s (%s), cycles 0 (no local slow)",
        pp.tmpl, tostring(old), tostring(d), ev.pd ~= nil and "host's" or "fallback")
    end
  end
end

-- Client, a PROJ_STR_PAYLOADS bullet copy whose payload is still a template
-- name (TASK-417): the listed aura as the tower makes it, or none (its bolt
-- would throw on the string).
function M.apply_proj_str_payload(ev, bullet, E)
  local t = M._tally
  local b = bullet.bullet
  local name = M.PROJ_STR_PAYLOADS[ev.tmpl]
  local aura = name == b.payload and type(E) == "table" and E:create_entity(name) or nil
  if type(aura) ~= "table" or type(aura.aura) ~= "table" or type(aura.pos) ~= "table" then
    b.payload = nil
    t.pstr_dropped = (t.pstr_dropped or 0) + 1
    if not t["pstr_logged:" .. tostring(ev.tmpl)] then   -- once per template and level
      t["pstr_logged:" .. tostring(ev.tmpl)] = true
      log.info("[PROJ_PAYLOAD] client %s: string payload dropped (no aura made)",
        tostring(ev.tmpl))
    end
    return
  end
  local lv = b.level
  if type(lv) == "number" and lv == math.floor(lv) and lv >= 0
      and lv <= M.PROJ_STR_LEVEL_MAX then
    aura.aura.level = lv
  end
  -- No victims here; the host's damage comes as hp. aura_apply_damage.update
  -- scans when tick_ts - last_hit_ts (from 0) >= cycle_time, so a finite one
  -- scans at its first update: math.huge never does (S417-1). The empty
  -- allowed_templates stays as the second guard.
  aura.aura.cycle_time = math.huge
  aura.aura.allowed_templates = {}
  local fl = ev.fl == true
  local bs = type(bullet.render) == "table" and type(bullet.render.sprites) == "table"
    and bullet.render.sprites[1]
  local as = type(aura.render) == "table" and type(aura.render.sprites) == "table"
    and aura.render.sprites[1]
  if type(bs) == "table" then bs.flip_x = fl end
  if type(as) == "table" then as.flip_x = fl end
  b.payload = aura
  t.pstr_made = (t.pstr_made or 0) + 1
  if not t["pstr_logged:" .. name] then   -- once per template and level
    t["pstr_logged:" .. name] = true
    log.info("[PROJ_PAYLOAD] client %s: payload %s made (level %s, no local victims)",
      tostring(ev.tmpl), name, tostring(aura.aura.level))
  end
end

-- Host, health pass: true when this dead enemy was raggified (see M.RAG_MOD):
-- the raggify's own marks, F_RAGGIFY in vis.bans (only that script sets it,
-- kr3 game_scripts), a queued removal, and hp left (no hit killed it).
function M.rag_flag(entity)
  local f = rawget(_G, "F_RAGGIFY")
  local vis, h = entity.vis, entity.health
  return type(f) == "number" and type(entity.enemy) == "table" and type(vis) == "table"
    and type(vis.bans) == "number" and bit.band(vis.bans, f) ~= 0
    and entity.pending_removal == true and type(h.hp) == "number" and h.hp > 0
end

-- Client, health pass of the host's tick: the game's raggify on a live host
-- copy, one resume of the template's own update; the coroutine is dropped
-- after it (it waits on a doll this side never inserts). True when the copy
-- is taken out; false leaves it to the death fallback.
function M.rag_apply(entity, store)
  local t = M._tally
  local E = package.loaded["entity_db"]
  local tpl = type(E) == "table" and type(E.entities) == "table" and E.entities[M.RAG_MOD]
  local ms = type(tpl) == "table" and tpl.main_script
  if type(entity.enemy) ~= "table" or not entity._host_spawned
      or type(ms) ~= "table" or type(ms.update) ~= "function" then
    t.rag_failed = (t.rag_failed or 0) + 1
    return false
  end
  local m = E:create_entity(M.RAG_MOD)
  m.modifier.target_id = entity.id
  -- Never inserted: a queue_remove of it in the script is a no-op (S265-2).
  m.pending_removal = true
  local ok, err = coroutine.resume(coroutine.create(ms.update), m, store)
  if not ok or not entity.health.dead then
    t.rag_failed = (t.rag_failed or 0) + 1
    if t.rag_failed <= M.BAD_EVENT_LOG_MAX then   -- the rest: level-end count (S265-1)
      log.error("[RAG_DOLL] client raggify of id=%s failed: %s", tostring(entity.id),
        tostring(err or "copy not taken out"):sub(1, 200))
    end
    return false
  end
  entity._mp_host_dead = true
  t.rag_applied = (t.rag_applied or 0) + 1
  log.debug("[RAG_DOLL] client raggified id=%s at tick %s", tostring(entity.id),
    tostring(store.tick))
  return true
end

-- Host, health pass (TASK-489): true when this dead enemy was picked up by
-- KRF's archmage twister (kr2 game_scripts scripts.twister.update :4146-4166:
-- queue_remove, health.dead = true, last_damage_types = DAMAGE_EAT, hp left
-- as it was). A damage kill of type DAMAGE_EAT sets hp to 0 first
-- (all/systems.lua:988-991), so it never matches. The twister re-inserts the
-- same enemy later, which reaches the client as a host spawn of that id.
function M.twister_flag(entity)
  local eat = rawget(_G, "DAMAGE_EAT")
  local h = entity.health
  return type(eat) == "number" and type(entity.enemy) == "table"
    and entity.pending_removal == true and type(h.hp) == "number" and h.hp > 0
    and type(h.last_damage_types) == "number" and bit.band(h.last_damage_types, eat) ~= 0
end

-- Client, health pass of the host's tick: the twister's pick-up writes on a
-- live host copy (the same lines as the host's, no hp change, no death pass,
-- no gold). True when the copy is taken out; false leaves it to the plain
-- death (a local entity, or no simulation to remove it with).
function M.twister_apply(entity, store)
  local t = M._tally
  local sim = M._lockstep and M._lockstep.simulation
  if type(entity.enemy) ~= "table" or not entity._host_spawned or type(sim) ~= "table"
      or sim.store ~= store or type(sim.queue_remove_entity) ~= "function" then
    t.tw_failed = (t.tw_failed or 0) + 1
    return false
  end
  local SU = game_su()
  if type(SU) == "table" then
    if type(SU.remove_modifiers) == "function" then pcall(SU.remove_modifiers, store, entity) end
    if type(SU.remove_auras) == "function" then pcall(SU.remove_auras, store, entity) end
  end
  sim:queue_remove_entity(entity)
  local h = entity.health
  h.dead = true
  h.last_damage_types = rawget(_G, "DAMAGE_EAT") or h.last_damage_types
  if type(entity.main_script) == "table" then
    entity.main_script.co = nil
    entity.main_script.runs = 0
  end
  local U = package.loaded["utils"] or package.loaded["all.utils"]
  if type(U) == "table" and type(U.unblock_all) == "function" then
    pcall(U.unblock_all, store, entity)
  end
  if type(entity.ui) == "table" then entity.ui.can_click = false end
  if type(entity.count_group) == "table" then entity.count_group.in_limbo = true end
  entity._mp_host_dead = true
  entity._mp_anim_freeze_until = nil
  t.tw_applied = (t.tw_applied or 0) + 1
  log.debug("[TWISTER] client copy id=%s picked up at tick %s", tostring(entity.id),
    tostring(store.tick))
  return true
end

-- A host id, whole 1..MAX_HOST_ID (TASK-490: no longer capped at
-- CAST_MAX_HOST_ID; an honest host passes it in long levels). Every client
-- lookup by such an id goes through M.host_copy_at.
local function host_id_ok(v)
  return finite_number(v) and v == math.floor(v) and v >= 1 and v <= M.MAX_HOST_ID
end
-- A host entity id with no top (TASK-487 r2): for hp events, whose target
-- past CAST_MAX_HOST_ID must be a host copy (hp_event_target). On M: the
-- main chunk is at the 200-locals limit.
function M.host_eid_ok(v)
  return finite_number(v) and v == math.floor(v) and v >= 1
end
-- Client (TASK-490, S487-2): this side's entity at host id `id` when it is
-- the host's, else nil. An id up to CAST_MAX_HOST_ID is a host id here;
-- past it only a host-spawned copy is (the client's own ids live there).
-- The one lookup for a host packet's entity id: hp events, host
-- corrections and the receive gates.
function M.host_copy_at(store, id)
  if not M.host_eid_ok(id) or type(store) ~= "table" or type(store.entities) ~= "table" then
    return nil
  end
  local e = store.entities[id]
  if id <= M.CAST_MAX_HOST_ID or (type(e) == "table" and e._host_spawned == true) then
    return e
  end
  return nil
end

-- An anim/proj host tick (TASK-235): none, or a whole number >= 0.
local function vis_tick_ok(v)
  return v == nil or (finite_number(v) and v == math.floor(v) and v >= 0)
end

-- Level phase (TASK-172, TASK-174): tn listed in a game's LEVEL_PHASE_WAITS,
-- ph nil or one of its phases there, hd nil or a boolean where its dead is
-- listed in that game, and at least one of ph and hd.
local function lph_fields_ok(ev)
  if type(ev.tn) ~= "string" or (ev.ph == nil and ev.hd == nil) then return false end
  if ev.ph ~= nil and type(ev.ph) ~= "string" then return false end
  if ev.hd ~= nil and type(ev.hd) ~= "boolean" then return false end
  for g, waits in pairs(M.LEVEL_PHASE_WAITS) do
    local phases = waits[ev.tn]
    local dead = M.LEVEL_DEAD_WAITS[g]
    if phases and (ev.ph == nil or phases[ev.ph] == true)
        and (ev.hd == nil or (dead ~= nil and dead[ev.tn] == true)) then
      return true
    end
  end
  return false
end

-- Ranged hold (TASK-116): a whole host enemy id, a whole tick or none, and
-- at most one soldier name, each in the form the host sends.
local function rng_event_ok(ev)
  if not host_id_ok(ev.eid) then return false end
  if not (ev.k == nil or (finite_number(ev.k) and ev.k == math.floor(ev.k))) then
    return false
  end
  local names = 0
  if ev.bt ~= nil then
    if not template_ok(ev.bt) then return false end
    if ev.bid ~= nil and not M.clone_id_ok(ev.bid) then return false end   -- TASK-462
    names = names + 1
  elseif ev.bid ~= nil then
    return false
  end
  if ev.bh ~= nil or ev.bs ~= nil then
    if not (holder_ok(ev.bh) and slot_ok(ev.bs)) then return false end
    names = names + 1
  end
  if ev.gx ~= nil or ev.gy ~= nil then
    if not (whole_coord_ok(ev.gx) and whole_coord_ok(ev.gy)) then return false end
    names = names + 1
  end
  if ev.tid ~= nil then
    if not host_id_ok(ev.tid) then return false end
    names = names + 1
  end
  -- TASK-529: the host enemy's spot, both or neither, whole, in the map
  -- box, and only on a hold (one soldier name)
  if ev.ex ~= nil or ev.ey ~= nil then
    if names ~= 1 or not (whole_coord_ok(ev.ex) and whole_coord_ok(ev.ey)) then return false end
    if ev.ex < M.PROJ_X_MIN or ev.ex > M.PROJ_X_MAX or ev.ey < M.PROJ_Y_MIN
        or ev.ey > M.PROJ_Y_MAX then
      return false
    end
  end
  return names <= 1
end

-- A proj's loaded-bullet fields (TASK-304): pf, a whole slot 1..the
-- template's top, with a whole host sid, and rm true or nil; neither on
-- another template.
function M.slot_fields_ok(ev)
  local max = M.PROJ_SLOT_PREFIX[ev.tmpl]
  -- TASK-624: a stored bullet's template also flies plain (aimed at its
  -- insert), with no pf
  if not max and ev.pf ~= nil then max = M.PROJ_STORE_SLOTS[ev.tmpl] end
  if not max then return ev.pf == nil and ev.rm == nil end
  local pf = ev.pf
  return finite_number(pf) and pf == math.floor(pf) and pf >= 1 and pf <= max
    and host_id_ok(ev.sid) and (ev.rm == nil or ev.rm == true)
end

local function event_ok(ev)
  if type(ev) ~= "table" then return false end
  if ev.t == "anim" then
    local idx = ev.idx
    return (ev.n == nil or (type(ev.n) == "string" and #ev.n <= MAX_EVENT_NAME_LEN))
      and (ev.fx == nil or type(ev.fx) == "boolean")
      and (idx == nil or (finite_number(idx) and idx == math.floor(idx)
        and idx >= 1 and idx <= MAX_SPRITE_IDX))
      and vis_tick_ok(ev.k)
      -- S524-2 (TASK-541): the other held fields too, as M.held_copy keeps
      -- them, so a bad one drops the event instead of unholding it (played
      -- on arrival); their values are checked where they are read
      and M.held_scalar_ok(ev.eid) and M.held_scalar_ok(ev.mx) and M.held_scalar_ok(ev.my)
      and M.held_scalar_ok(ev.tid) and M.held_scalar_ok(ev.lv)
  elseif ev.t == "proj" then
    return template_ok(ev.tmpl)
      and finite_number(ev.fx) and finite_number(ev.fy)
      and finite_number(ev.tx) and finite_number(ev.ty)
      and finite_or_nil(ev.bfx) and finite_or_nil(ev.bfy)
      and M.proj_point_ok(ev.fx, ev.fy) and M.proj_point_ok(ev.tx, ev.ty)
      and M.proj_point_ok(ev.bfx, ev.bfy)
      and finite_or_nil(ev.tid) and finite_or_nil(ev.sid)
      and (ev.se == nil or host_id_ok(ev.se))   -- TASK-526
      and finite_or_nil(ev.ft) and finite_or_nil(ev.g) and finite_or_nil(ev.dl)
      and finite_or_nil(ev.df) and finite_or_nil(ev.dmn) and finite_or_nil(ev.dmx)
      and shot_index_ok(ev.shx) and vis_tick_ok(ev.k)
      and (ev.cn == nil or M.proj_count_ok(ev.cn, M.PROJ_COPY_FIELDS[ev.tmpl]))
      and (ev.pd == nil or M.proj_payload_du_ok(ev.pd, M.PROJ_PAYLOADS[ev.tmpl]))
      and (ev.bm == nil or template_ok(ev.bm))
      and (ev.mdu == nil or (ev.bm ~= nil and M.proj_mod_duration_ok(ev.mdu)))
      and (ev.fl == nil or type(ev.fl) == "boolean")   -- TASK-417
      and (ev.tmpl ~= M.ICE_SPIKE_TEMPLATE or ice_spike_fields_ok(ev))
      and (ev.tmpl ~= M.SPINE_TEMPLATE or M.spine_fields_ok(ev))
      and (not is_slot_event(ev) or (holder_ok(ev.bh) and slot_ok(ev.bs)))
      and M.slot_fields_ok(ev) and M.held_fields_ok(ev)   -- S541-2 (TASK-566)
  elseif ev.t == "rng" then
    return rng_event_ok(ev)
  elseif ev.t == "ecast" then
    -- Enemy cast (TASK-093): a whole host id, a short name, a whole tick.
    local k = ev.k
    return host_id_ok(ev.eid)
      and type(ev.n) == "string" and #ev.n <= MAX_EVENT_NAME_LEN
      and (k == nil or (finite_number(k) and k == math.floor(k)))
  elseif ev.t == "bsig" then
    -- Boss phase signal (TASK-129): a whole host id, a listed signal, a whole tick.
    return host_id_ok(ev.eid) and (boss_signal_ok(ev.s) or ev.s == "shield")
      and HR.boss_fields_ok(ev)
      and (ev.k == nil or (finite_number(ev.k) and ev.k == math.floor(ev.k)))
  elseif ev.t == "bmr" then
    -- A Frontiers boss's teleport, tentacle or tower block (TASK-275).
    return HR.bm().event_ok(M, ev)
  elseif ev.t == "vmr" then
    -- A host modifier on an enemy, or a hero visual (TASK-275).
    return HR.vm().event_ok(M, ev)
  elseif ev.t == "seal" then
    -- A boss's power seal: slot, seconds, style, host tick (TASK-299).
    return HR.ps().event_ok(M, ev)
  elseif ev.t == "lph" then
    -- Level phase (TASK-172, TASK-174): a whole host id, a listed enemy, one
    -- of its own phases and/or a boolean hd where its dead is waited on, a
    -- whole tick or none. Listed in some game; apply_level_phase checks this one.
    return host_id_ok(ev.eid) and lph_fields_ok(ev)
      and (ev.k == nil or (finite_number(ev.k) and ev.k == math.floor(ev.k)))
  elseif ev.t == "jdy" then
    -- J.T.'s dying (TASK-120): a whole host id and a whole tick or none.
    return host_id_ok(ev.eid)
      and (ev.k == nil or (finite_number(ev.k) and ev.k == math.floor(ev.k)))
  elseif ev.t == "est" then
    -- A sleeper's wake or a boss hold (TASK-272): a whole host id, a listed
    -- verb, a whole tick or none.
    return host_id_ok(ev.eid) and type(ev.s) == "string" and M.EST_VERBS[ev.s] == true
      and (ev.k == nil or (finite_number(ev.k) and ev.k == math.floor(ev.k)))
  elseif ev.t == "pblk" then
    -- A plant block (TASK-280): the blighter's host id or none, a plant
    -- template name, a finite place, a whole tick or none.
    local tn = ev.tn
    return (ev.eid == nil or host_id_ok(ev.eid)) and type(tn) == "string" and #tn <= 64
      and tn:match("^[%a_][%w_]*$") ~= nil and finite_number(ev.x) and finite_number(ev.y)
      and math.abs(ev.x) <= M.PBLK_PLACE_LIMIT and math.abs(ev.y) <= M.PBLK_PLACE_LIMIT
      and (ev.k == nil or (finite_number(ev.k) and ev.k == math.floor(ev.k)))
  elseif ev.t == "hrv" then
    -- Hero revive verdict (TASK-251): a listed hero, a boolean, a whole tick.
    return type(ev.tn) == "string" and M.HERO_REVIVE[ev.tn] == true
      and type(ev.ok) == "boolean" and finite_number(ev.k) and ev.k == math.floor(ev.k)
  elseif ev.t == "srv" then
    -- Barrack soldier revived by another script (TASK-251): a slot, a hp in
    -- range, a whole tick.
    return holder_ok(ev.bh) and slot_ok(ev.bs) and finite_number(ev.hp) and ev.hp > 0
      and ev.hp <= M.MAX_REVIVE_HP and finite_number(ev.k) and ev.k == math.floor(ev.k)
  elseif ev.t == "tpk" then
    -- Towers an enemy picked (TASK-251 gap 5c): a host id, 1..MAX_TPK_PICKS
    -- holders, a whole tick; lp a LEVEL_PICKERS template or none (TASK-262).
    if not host_id_ok(ev.eid) or type(ev.hs) ~= "table" or #ev.hs < 1
        or #ev.hs > M.MAX_TPK_PICKS or not finite_number(ev.k) or ev.k ~= math.floor(ev.k)
        or (ev.lp ~= nil and (type(ev.lp) ~= "string" or not M.LEVEL_PICKERS[ev.lp])) then
      return false
    end
    for i = 1, #ev.hs do
      if not holder_ok(ev.hs[i]) then return false end
    end
    return true
  elseif ev.t == "pxp" then
    -- A pixie tower's pick (TASK-251 gap 5): its holder, whole pixie and
    -- attack indexes in bounds, a host id, a whole tick. No level: the
    -- client uses its own tower's (S251-5).
    local function small(v) return type(v) == "number" and v == math.floor(v) and v >= 1
      and v <= M.MAX_PIXIE_SLOT end
    return holder_ok(ev.bh) and small(ev.px) and small(ev.at) and host_id_ok(ev.eid)
      and host_id_ok(ev.pd) and finite_number(ev.k) and ev.k == math.floor(ev.k)
  elseif ev.t == "blk" then
    -- Enemy blink (TASK-251 gap 4): a whole host id, a whole dn in bounds, a
    -- whole tick.
    return host_id_ok(ev.eid) and finite_number(ev.dn) and ev.dn == math.floor(ev.dn)
      and math.abs(ev.dn) <= M.MAX_BLINK_NODES and finite_number(ev.k)
      and ev.k == math.floor(ev.k)
  elseif ev.t == "chg" then
    -- Enemy charge start (TASK-549): a whole host id and a whole tick.
    return host_id_ok(ev.eid) and finite_number(ev.k) and ev.k == math.floor(ev.k)
  elseif ev.t == "tpm" then
    -- Host teleport modifier (TASK-251): a listed template, a whole host id
    -- and a whole tick.
    -- TASK-499: a boss jump (TPM_JUMPS) names no modifier; ds = 1 or none.
    if M.TPM_JUMPS[ev.tmpl] then
      return host_id_ok(ev.eid) and finite_number(ev.k) and ev.k == math.floor(ev.k)
        and (ev.ds == nil or ev.ds == 1) and ev.no == nil and ev.du == nil and ev.nf == nil
        and ev.sf == nil
        and ev.dpi == nil and ev.dspi == nil and ev.dni == nil
    end
    return M.TPM_TEMPLATES[ev.tmpl] == true and host_id_ok(ev.eid) and ev.ds == nil
      and finite_number(ev.k) and ev.k == math.floor(ev.k)
      and (ev.no == nil or (finite_number(ev.no) and ev.no == math.floor(ev.no)
        and math.abs(ev.no) <= M.MAX_TPM_NODES))
      and (ev.du == nil or (M.TPM_DURATION_TEMPLATES[ev.tmpl] == true and finite_number(ev.du)
        and ev.du > 0 and ev.du <= (M.TPM_DURATION_MAX[ev.tmpl] or M.MAX_TPM_DURATION)))
      and (ev.sf == nil or M.tpm_sf_ok(ev.tmpl, ev.sf))   -- TASK-700
      and (ev.nf == nil or M.tpm_nf_ok(ev.tmpl, ev.nf))
      -- TASK-443n: a maze always names its node, nothing else names one.
      and (M.TPM_DEST_TEMPLATES[ev.tmpl] and M.tpm_dest_ok(ev.dpi, ev.dspi, ev.dni, nil, ev.tmpl)
        or (not M.TPM_DEST_TEMPLATES[ev.tmpl] and ev.dpi == nil and ev.dspi == nil
          and ev.dni == nil))
  elseif ev.t == "rev" then
    -- Revive verdict (TASK-245): a slot, a boolean, a whole tick.
    return holder_ok(ev.bh) and slot_ok(ev.bs) and type(ev.ok) == "boolean"
      and finite_number(ev.k) and ev.k == math.floor(ev.k)
  elseif ev.t == "pop" then
    return M.pop_event_ok(ev)   -- TASK-414
  elseif ev.t == "dmg" and ev.hh ~= nil and (not template_ok(ev.hh) or is_slot_event(ev)) then
    return false   -- TASK-478: a hero template, only on an enemy id
  elseif ev.t == "die" and ev.dt ~= nil and not M.death_types_ok(ev.dt) then
    return false   -- TASK-414
  elseif ev.t == "die" and ev.rg ~= nil and (ev.rg ~= true or is_slot_event(ev)) then
    return false   -- a raggify (TASK-265): rg only true, only on an enemy id
  elseif ev.t == "die" and ev.tw ~= nil and (ev.tw ~= true or is_slot_event(ev)
      or ev.rg ~= nil) then
    return false   -- a twister pick-up (TASK-489): tw only true, on an enemy id, no rg
  elseif is_slot_event(ev) then
    -- Barrack soldier dmg/heal/die (TASK-064): both halves of the key valid.
    return holder_ok(ev.bh) and slot_ok(ev.bs)
  elseif ev.t == "dmg" or ev.t == "heal" then
    -- S478-2 (TASK-487): a whole id >= 1, with no top (an honest host passes
    -- 99999 in long levels); hp_event_target takes one past it only on a copy.
    return M.host_eid_ok(ev.tid)
  elseif ev.t == "die" then
    return M.host_eid_ok(ev.eid)   -- S487-1, as dmg/heal
  end
  return true
end

-- Host tower animations the client must not replay (TASK-064): any on a
-- holder that is still a build site here (the freeze would hold its build,
-- scripts.lua:1494-1504), and a barrack's door, which the client's own
-- barrack opens and closes when it lets a soldier out (scripts.lua:1913-1957);
-- the freeze would hold that barrack's respawn. And any on the sunray
-- (TASK-135): its script runs on both sides from the routed aim and plays
-- charging, ready_start and shoot itself (kr1/game_scripts.lua:1028-1062);
-- the freeze would hold the client's `allowed` and its shot. Its ray still
-- comes as the host's proj. KRF's Neptune shrine the same (N-334-1): its
-- script runs on both sides from the routed aim and plays its own shoot
-- (scripts.tower_neptune.update, kr2/game_scripts.lua:3797-3895, type
-- "neptune" at kr2/game_templates.lua:2093).
local function skip_tower_anim(entity, ev)
  local tower = entity.tower
  if type(tower) ~= "table" then return false end
  if tower.type == "build_animation" or tower.type == "sunray"
      or tower.type == "neptune" then return true end
  return entity.barrack ~= nil and (ev.n == "open" or ev.n == "close")
end

-- Host tower anims that hold only the attack part of the client's script
-- (TASK-140). The sorcerer (kr1/game_scripts.lua:564-626: elemental level-up,
-- respawn, rally) and the ranger (:121-135: thorn druid and aura) do other
-- work at the top of their loop, which the 1 s freeze held while the host
-- fired. For these the replay sets `_mp_attack_hold_until` (target_sync's
-- finders return nil while it is ahead, so the client's own cached-target
-- attack doesn't restart its shoot over the replay) and attacks.list[1].ts
-- (the host's script sets it at its shot, GS:157 / :647-648; long idle at
-- tick_ts - list[1].ts > 3 s, GS:171 / :695, would play idle over it).
-- Other towers keep the freeze: their loops do no other work.
M.ATTACK_HOLD_TYPES = { sorcerer = true, ranger = true }
M.ATTACK_HOLD_S = 1.0   -- as long as the freeze it replaces
-- Other towers (TASK-441): a replay restarts the attack timer this far ahead,
-- so the host's next shot, arriving a cooldown later give or take its
-- packet jitter, comes before the client's own script's (a replay applied
-- on arrival can be a few ticks later than the last one was). A larger value
-- breaks no sync: replays never read ts (orig_anim_start runs first), and it
-- only delays the client's own shot (a duplicate, its bullets blocked) and
-- its long idle turn (tick_ts - list[1].ts > 3 s, all/scripts.lua:1648) by
-- as much, which test_tower_shoot_once round 6 bounds.
M.TOWER_SHOT_SLACK_S = 0.5
-- Towers left out of that ts write: their main-attack branch makes effects
-- only the client's own attack shows, never sent by the host (KRF
-- necromancer: skull fx, skull glow and the hands-up tween, kr2
-- game_scripts.lua:3086-3139). They keep extra own shoot anims (about 1.8x).
M.OWN_EFFECT_TOWER_TYPES = { necromancer = true }
-- KRF dwaarp (TASK-524): the copy never stomps or drills on its own. Its
-- script (kr2 game_scripts.lua tower_dwaarp.update, :3383-3653 in the KRF
-- decompile) latches its std_ready/drill_ready locals while idle, which no
-- ts write clears, so it stomped once more per engagement (r1). Now
-- target_sync's finders give it no trigger: pick_before holds its attacks
-- (_mp_attack_hold_until) for each of its resumes, pick_after lifts it. Its
-- stomp's ground effects (after its hit_time wait: per fx point, its insert
-- made them here too, :3353-3381, a hit decal and smoke, smoke on water;
-- with lava a scorch (vapor on water), a tower scorch; then the pulse and
-- the sounds) come from a host "shoot" replay, hit_time after it
-- (M.stomp_fx_fire from M.update). `lv`: the host's stomp had lava (its
-- siren sprite 4 is shown exactly while its lava_ready is set); the replay
-- shows the siren and lights (4, 5) then, restarts the lava timer as the
-- host's did (:3477-3479, the idle siren reads it, :3423-3428), and hides
-- them at the anim's end (:3638-3645); the copy's script waits till then. A
-- "drill" replay plays its sound (:3445). The lava aura is the host's MIRROR copy
-- (TASK-500). One pending stomp per tower; tower_fx_gated keeps it to one
-- per 0.9 cooldown in host ticks (a flood of replays makes no decal flood).
M.STOMP_FX_TYPE = "dwaarp"
M.STOMP_TEMPLATE = "tower_dwaarp"
M.STOMP_ANIM_SID = 3         -- its anim_id
M.STOMP_SIREN_SID = 4
M.STOMP_LIGHTS_SID = 5
M.STOMP_FX_POINTS_MAX = 12   -- the insert's 12 points at most
M.STOMP_FX_WAIT_MAX_S = 2    -- a pending stomp further off: the clock went back
M.STOMP_END_MAX_S = 3        -- its anim not over this long after hit_time: ended anyway
M._stomp_fx = {}
-- Client: is this the dwaarp's copy? (target_sync's pick hooks)
function M.stomp_copy(e)
  return not M._is_host and type(e.tower) == "table" and e.tower.type == M.STOMP_FX_TYPE
end
-- Client: show or hide the copy's siren and lights.
function M.stomp_siren(e, hidden)
  local sp = type(e.render) == "table" and e.render.sprites
  if type(sp) ~= "table" then return end
  for _, i in ipairs({ M.STOMP_SIREN_SID, M.STOMP_LIGHTS_SID }) do
    if type(sp[i]) == "table" then sp[i].hidden = hidden end
  end
end
function M.stomp_sound(name)
  local S = package.loaded["sound_db"]
  if type(S) == "table" and type(S.queue) == "function" and type(name) == "string" then
    S:queue(name)
  end
end
-- The drill's cooldown at its power level (:3419), nil if not a number.
function M.stomp_drill_cd(e, da)
  local pw = type(e.powers) == "table" and e.powers.drill
  local lvl = type(pw) == "table" and pw.level
  if not (finite_number(da.cooldown) and finite_number(lvl)
      and finite_number(da.cooldown_inc)) then return nil end
  return da.cooldown + lvl * da.cooldown_inc
end
-- Client: is the replayed anim over? (U.animation_finished on a non-loop
-- anim; a loop means its script already played idle)
function M.stomp_anim_over(e, waited)
  local sp = type(e.render) == "table" and type(e.render.sprites) == "table"
    and e.render.sprites[M.STOMP_ANIM_SID]
  if type(sp) ~= "table" or waited > M.STOMP_END_MAX_S then return true end
  return sp.loop == true or (tonumber(sp.runs) or 0) > 0
end
-- Host: did this stomp have lava? (the `lv` of its anim event)
function M.stomp_lava(entity)
  local s = type(entity.render) == "table" and type(entity.render.sprites) == "table"
    and entity.render.sprites[M.STOMP_SIREN_SID]
  return type(entity.tower) == "table" and entity.tower.type == M.STOMP_FX_TYPE
    and type(s) == "table" and s.hidden == false
end
-- Client: a dwaarp copy's host stomp replay, its effects due at hit_time;
-- a drill replay, its sound now. Either: its script waits for the anim's end.
function M.stomp_fx_queue(entity, ev, now, store)
  local list = entity.attacks.list
  local old = M._stomp_fx[entity.id]
  if ev.n == "drill" then
    local da = list[3]
    if type(da) ~= "table"
        or M.tower_fx_gated(entity, ev, M.stomp_drill_cd(entity, da), store) then return end
    M.stomp_sound(da.sound)
    -- A stomp's effects still due (a late replay) are kept.
    local keep = old and old.e == entity and not old.done
    M.stomp_wait(entity, keep and old or { e = entity, at = now, done = true })
    return
  end
  if ev.n ~= "shoot" then return end
  local aa = list[1]
  local ht = finite_number(aa.hit_time) and aa.hit_time >= 0 and aa.hit_time or 0
  if M.tower_fx_gated(entity, ev, aa.cooldown, store) then return end
  local lv = ev.lv == true
  M.stomp_siren(entity, not lv)
  aa.ts = now   -- no slack: it never stomps on its own; its idle siren reads it
  if lv and type(list[2]) == "table" then list[2].ts = now end
  M.stomp_wait(entity, { e = entity, at = now + ht, lv = lv, siren = true })
end
-- Its script waits while the replayed anim plays, as the host's did (else
-- its latched idle cuts a drill or stomp longer than the 1 s freeze);
-- M.stomp_end lifts it, STOMP_END_MAX_S after hit_time at the latest.
function M.stomp_wait(entity, p)
  M._stomp_fx[entity.id] = p
  entity._mp_anim_freeze_until = p.at + M.STOMP_END_MAX_S
end
-- Client: the effects of one stomp, as the dwaarp's own script makes them.
-- Returns how many entities were queued.
function M.stomp_fx_make(e, lv, store, sim)
  local E = package.loaded["entity_db"]
  if type(E) ~= "table" or type(sim) ~= "table" or type(e.pos) ~= "table" then return 0 end
  local now = store.tick_ts
  local fps = finite_number(rawget(_G, "FPS")) and rawget(_G, "FPS") > 0 and rawget(_G, "FPS")
    or 30
  local water = rawget(_G, "TERRAIN_WATER")
  local z = rawget(_G, "Z_DECALS")
  local n = 0
  local function put(name, x, y, ts)
    local d = E:create_entity(name)
    local s = d and type(d.render) == "table" and d.render.sprites[1]
    if type(s) ~= "table" or type(d.pos) ~= "table" then return nil end
    d.pos.x, d.pos.y = x, y
    s.ts = ts
    sim:queue_insert_entity(d)
    n = n + 1
    return d, s
  end
  local pts = type(e.fx_points) == "table" and e.fx_points or {}
  for i = 1, math.min(#pts, M.STOMP_FX_POINTS_MAX) do
    local p = pts[i]
    local x = type(p) == "table" and type(p.pos) == "table" and p.pos.x
    local y = x and p.pos.y
    if finite_number(x) and finite_number(y) then
      if type(water) == "number" and type(p.terrain) == "number"
          and bit.band(p.terrain, water) ~= 0 then
        put("decal_dwaarp_smoke_water", x, y, now + math.random() * 5 / fps)
        if lv then
          local _, s = put("decal_dwaarp_scorched_water", x + math.random() * 10 - 5,
            y + math.random() * 10 - 5, now + math.random() * 0.5)
          if s and math.random() < 0.5 then s.flip_x = true end
        end
      else
        local d, s = put("decal_tween", x, y, now)
        if d and type(d.tween) == "table" and type(d.tween.props[1]) == "table" then
          d.tween.props[1].keys = { { 0, 255 }, { 1, 255 }, { 2.5, 0 } }
          d.tween.props[1].name = "alpha"
          s.name = math.random() < 0.5 and "EarthquakeTower_HitDecal1"
            or "EarthquakeTower_HitDecal2"
          s.animated = false
          if z then s.z = z end
        end
        put("decal_dwaarp_smoke", x, y, now + math.random() * 5 / fps)
        if lv then
          local _, sc = put("decal_dwaarp_scorched", x, y, now)
          if sc and math.random() < 0.5 then sc.name = "EarthquakeTower_Lava2" end
        end
      end
    end
  end
  if lv then put("decal_dwaarp_tower_scorched", e.pos.x, e.pos.y + 10, now) end
  put("decal_dwaarp_pulse", e.pos.x, e.pos.y + 16, now)
  local la = e.attacks.list[2]
  if lv and type(la) == "table" then M.stomp_sound(la.sound) end
  M.stomp_sound(e.attacks.list[1].sound)
  return n
end
-- Client, each frame (M.update): make the stomps that are due, then end
-- them with their anim. A tower gone or replaced (sold, restart) makes none,
-- as the host's script stops with it.
function M.stomp_fx_fire(store, sim)
  local now = finite_number(store.tick_ts) and store.tick_ts or 0
  for id, p in pairs(M._stomp_fx) do
    if store.entities[id] ~= p.e or p.at - now > M.STOMP_FX_WAIT_MAX_S then
      M._stomp_fx[id] = nil
      p.e._mp_anim_freeze_until = nil   -- its script is not left waiting
      M._tally.stomp_fx_dropped = (M._tally.stomp_fx_dropped or 0) + 1
    else
      if not p.done and now >= p.at then
        p.done = true
        local n = M.stomp_fx_make(p.e, p.lv, store, sim)
        M._tally.stomp_fx = (M._tally.stomp_fx or 0) + 1
        log.debug("[STOMP_FX] tower %s: %d effects (lava=%s)", tostring(id), n, tostring(p.lv))
      end
      if p.done and M.stomp_anim_over(p.e, now - p.at) then
        M._stomp_fx[id] = nil
        M.stomp_end(p)
        log.debug("[STOMP_FX] tower %s: anim over", tostring(id))
      end
    end
  end
end
-- Client: the replayed anim is over: after a stomp the siren and lights go
-- off, as the host's script does (:3642-3645), and the copy's script runs
-- again (its latched std_ready plays idle, :3648).
function M.stomp_end(p)
  p.e._mp_anim_freeze_until = nil
  if p.siren then M.stomp_siren(p.e, true) end
end
-- A tower's other attacks (TASK-441 r4): the power attacks with their own
-- timers (arcane disintegrate list[2] "shoot" and teleport list[3], bfg
-- missile list[2] and cluster list[3] "shoot", sorcerer polymorph list[2];
-- kr1/game_scripts.lua:413-417, :542-545, :721-725). The copy never fires
-- a power of its own (TASK-441 LINK-125): every host anim on the tower holds
-- all of them TOWER_POWER_HOLD_S ahead, and only the host's replay plays
-- them. Restarting them at the replay plus a slack let the copy fire first:
-- the game's shared gate `tick_ts - last_ts > a.min_cooldown` (GS:460, :632,
-- :754) reads a local only its own shots set, so the host's teleport waits
-- up to 2 s past its cooldown for its last ray and the copy's did not (L09
-- teleport 20/36). Their effects come from the host: bullets and auras
-- (mods refused on the copy) and the fx sprite below. list[1] keeps the r3
-- write. Sprite ids are the template's (kr1/game_templates.lua).
-- Only these types: KRF/KRO towers make own-only effects on list[2]/[3]
-- (silver shot_fx, entwood clobber) that a held timer would cut.
M.TOWER_POWER_TYPES = { arcane_wizard = true, bfg = true, sorcerer = true }
M.TOWER_POWER_HOLD_S = 1e6   -- `tick_ts - ts > cooldown` stays false
-- The fx sprite only the shot's own script shows (GS:474-476, :657-662),
-- not an animation_start so never sent: the replay shows it.
M.TOWER_POWER_FX = {
  arcane_wizard = { teleport = { sid = 4 } },
  sorcerer = { polymorph = { sid = 4, show = true } },
}
-- S441m-1 (TASK-487): the fx restarts at most once per the attack's own
-- cooldown (TOWER_FX_GATE_FACTOR of it, slack for a cooldown a power level
-- changed), gated in host ticks (HR.special_gated: a late replay plays on
-- arrival, so the client's clock would shrink the gap). An honest host
-- shoots a cooldown apart, so a flood restarted it every tick and kept the
-- sorcerer's polymorph fx on screen (hidden = false) for as long as it lasted.
M.TOWER_FX_GATE_FACTOR = 0.9
function M.push_tower_powers(entity, ev, now, store)
  if not M.TOWER_POWER_TYPES[entity.tower.type] then return end
  local list = entity.attacks.list
  local cd = nil
  for k, aa in pairs(list) do
    if k ~= 1 and type(aa) == "table" then
      aa.ts = now + M.TOWER_POWER_HOLD_S
      if aa.animation == ev.n then cd = cd or aa.cooldown end
    end
  end
  -- The bfg's bomb found a trigger, so the host's script set the missile's
  -- mixed cooldown (GS:757-763); the client's own bomb no longer sets it.
  -- With the powers held this matters only before the first host anim after
  -- a level-1 buy (the game's own write restarts the timers then).
  local am = entity.tower.type == "bfg" and ev.n == "shoot" and list[2]
  if type(am) == "table" and type(am.cooldown_mixed) == "number" then
    am.cooldown = am.cooldown_mixed
  end
  local fx = M.TOWER_POWER_FX[entity.tower.type]
  fx = fx and fx[ev.n]
  local s = fx and type(entity.render) == "table" and type(entity.render.sprites) == "table"
    and entity.render.sprites[fx.sid]
  if type(s) == "table" and not M.tower_fx_gated(entity, ev, cd, store) then
    s.ts = now
    if fx.show then s.hidden = false end
  end
end
-- True when this fx restart is a repeat inside the gate (counted); else
-- records it. No store: gated (both callers pass theirs).
function M.tower_fx_gated(entity, ev, cd, store)
  local gate = (finite_number(cd) and cd > 0) and cd * M.TOWER_FX_GATE_FACTOR
    or M.SPECIAL_GATE_S
  if type(store) ~= "table" or M.tower_fx_floor(entity, ev, cd, store)
      or HR.special_gated(entity, "fx:" .. tostring(ev.n), gate, ev.k, store) then
    M._tally.tower_fx_gated = (M._tally.tower_fx_gated or 0) + 1
    return true
  end
  local seen = entity._mp_fx_ts   -- made by M.tower_fx_floor
  if type(seen) == "table" and finite_number(store.tick_ts) then
    seen[tostring(ev.n)] = store.tick_ts
  end
  return false
end
-- S524-1 (TASK-541): a replay played ahead of its host tick k (k > tick + 1,
-- which the visual hold would have held: an overflow) is also gated on this side's clock, at most once per
-- TOWER_FX_FLOOR of the cooldown since the last restart here. Its k,
-- stepped up toward the newest host tick seen, passes the host-tick gate
-- above (61 dwaarp stomps in a burst); this doesn't. Held replays play at
-- k and late ones after it, so they never meet it (a late one can come
-- close to the next on this clock, the S441m-1 case above). A clock that
-- went back (a restart) starts again.
M.TOWER_FX_FLOOR = 0.5
function M.tower_fx_floor(entity, ev, cd, store)
  local seen = type(entity._mp_fx_ts) == "table" and entity._mp_fx_ts or {}
  entity._mp_fx_ts = seen
  local now, last = store.tick_ts, seen[tostring(ev.n)]
  local floor = ((finite_number(cd) and cd > 0) and cd or M.SPECIAL_GATE_S) * M.TOWER_FX_FLOOR
  if finite_number(ev.k) and finite_number(store.tick) and ev.k > store.tick + 1
      and finite_number(now) and finite_number(last) and now >= last and now - last < floor then
    M.limit_count("lim_fx_floor", entity, store)
    return true
  end
  return false
end

local function attack_hold_kind(entity)
  local tower = entity.tower
  if type(tower) ~= "table" or not M.ATTACK_HOLD_TYPES[tower.type] then return nil end
  local list = type(entity.attacks) == "table" and entity.attacks.list
  if type(list) ~= "table" or type(list[1]) ~= "table" then return nil end
  return tower.type
end

-- Host anim freeze while walking (TASK-067). A host-spawned soldier (hero
-- summon, reinforcement or hero) moves on the client only by its own script,
-- walking to the melee slot of the target target_sync gave it
-- (soldier_move_to_slot_step, all/script_utils.lua:2030-2060); a hero with
-- no melee target walks to its rally point (y_hero_new_rally :543,
-- soldier_go_back_step :2154). Each host attack anim used to freeze that
-- script for 1 s, and a 1 s melee cooldown (the wildcat,
-- game_templates.lua:2357) renews the freeze before it runs out, so the copy
-- stayed where it was. While it walks there is no freeze, so its script plays
-- walk over the anim in the same tick; at its slot, or a hero at its rally,
-- the freeze is as before. A hero skill anim freezes it anyway (TASK-078,
-- HERO_SKILL_ANIMS below).
M.MELEE_SLOT_REACHED_PX = 2   -- the game itself stops only on the exact spot
M._freeze_walking = 0         -- anims with no freeze: the unit was walking
M._freeze_set = 0             -- anims that froze a host-spawned unit
-- Running totals at info when the walking count reaches one of these, at
-- most FREEZE_LOG_MAX lines per level: _freeze_log_n is cleared in init only,
-- not in reset(), which a host start_battle triggers (security S64-2).
M.FREEZE_LOG_AT = { [1] = true, [10] = true, [100] = true, [1000] = true }
M.FREEZE_LOG_MAX = 4
M._freeze_log_n = 0

local function farther_than(pos, x, y, r)
  if type(x) ~= "number" or type(y) ~= "number" then return false end
  local dx, dy = x - pos.x, y - pos.y
  return dx * dx + dy * dy > r * r
end

-- The melee slot of a live target that lists `entity` as a blocker
-- (U.melee_slot_position, the game's own slot), or nil. With no such slot
-- the game's soldier_pick_melee_target has no target either.
local function melee_slot(entity, store, U)
  local tid = entity.soldier.target_id
  local target = tid ~= nil and store.entities[tid] or nil
  if type(target) ~= "table" or type(target.enemy) ~= "table"
      or (type(target.health) == "table" and target.health.dead) then
    return nil
  end
  if not U or type(U.melee_slot_position) ~= "function" then return nil end
  local ok, slot = pcall(U.melee_slot_position, entity, target)
  if ok and type(slot) == "table" then return slot end
  return nil
end

-- True while a live host-spawned soldier walks: to the melee slot of its
-- target, or, for a hero with no such target, to its rally point. The second
-- value says which: "slot" or "rally".
local function walking_to_target(entity, store, U)
  if not entity._host_spawned or type(entity.soldier) ~= "table"
      or type(entity.pos) ~= "table"
      or (type(entity.health) == "table" and entity.health.dead) then
    return false
  end
  local r = M.MELEE_SLOT_REACHED_PX
  local slot = melee_slot(entity, store, U)
  if slot then return farther_than(entity.pos, slot.x, slot.y, r), "slot" end
  local rally = entity.hero and entity.nav_rally
  if type(rally) ~= "table" then return false end
  if rally.new then return true, "rally" end
  return type(rally.pos) == "table" and farther_than(entity.pos, rally.pos.x, rally.pos.y, r),
    "rally"
end

-- Hero skill animations that hold the copy even while it walks (TASK-078).
-- Without the hold the copy's own script plays walk or idle over the host's
-- skill in the same frame (packets are applied before the game tick), so
-- player 2 never sees the cast. The host hero stands still for each of these:
-- every one is a timed or ranged skill cast where the hero stands, and the
-- script waits for it (y_wait, y_hero_wait, y_animation_play,
-- y_animation_wait). A timed skill is checked before the melee step, so the
-- host may start it while its own hero is still walking (e.g. GS:1307-1321
-- before :1357). Names as the game plays them, not the template fields alone:
-- Bolin and the form changes are string literals in the scripts.
-- GT = decompiled/kr1/game_templates.lua, GS = kr1/game_scripts.lua.
-- Left out on purpose: melee skills (Gerald's counter GT:2620, Malik's smash
-- and fissure GT:3578/:3593, Oni's deathStrike GT:4424, Hacksaw's timber
-- GT:4625, Thor's chain GT:4812, 10yr's spin GT:5054). The game plays a melee
-- attack only once the hero stands in its melee slot
-- (all/script_utils.lua:2122-2124), so a walking copy is behind and must walk
-- on (TASK-067); a spin repeats every 2 s and would pin it. Plain attacks are
-- never in here. A name is matched only for that hero template.
M.HERO_SKILL_ANIMS = {
  hero_gerald = { courage = true },                        -- GT:2599, GS:1321
  hero_alleria = { callofwild = true,                      -- GT:2806, GS:1487
    multishot = true },                                    -- ranged[2] GT:2792
  hero_bolin = { tar = true, mine = true },                -- GS:1659, GS:1713
  hero_magnus = { mirage = true, arcaneRain = true },      -- GS:3193, GS:3244
  hero_ignus = { flamingFrenzy = true,                     -- GT:3399, GS:3023
    surgeOfFlame = true, surgeOfFlame_end = true },        -- GT:3414-3415, GS:2979/:2996
  hero_denas = { buffTowers = true, catapult = true },     -- GS:2033, GS:2088
  hero_ingvar = { ancestors = true,                        -- GT:4019, GS:2798
    toBear = true, toViking = true },                      -- GS:2721, GS:2739
  hero_elora = { iceStorm = true, chill = true },          -- GS:2361, GS:2423
  hero_oni = { torment = true },                           -- GT:4452, GS:3555
  hero_hacksaw = { sawblade = true },                      -- ranged[1] GT:4642
  hero_thor = { thunderclap = true },                      -- ranged[1] GT:4823
  hero_10yr = { power_rain_start = true, power_rain_loop = true,  -- GT:5074-5076,
    power_rain_end = true,                                 -- GS:3937/:3949/:3975
    bomb = true,                                           -- GT:5107, GS:4005
    normal_to_buffed = true, to_normal = true },           -- GS:3855, GS:3882
  -- KRF and KRO heroes (TASK-456): their timed and ranged skill casts, only
  -- the first name of a looped cast. Slots per mod/autotest/xp_ladder.lua's
  -- KRF/KRO tables; names from the attack slot in kr2 or kr3
  -- game_templates.lua (kr2 GT, kr3 GT) or the script literal (kr2 GS =
  -- kr2 game_scripts.lua). Left out: Van Helsing's multishoot and silver
  -- bullet (angle groups, kr2 GT:8154/:8170), Nivus's chainspell (no
  -- animation), Wilbur's missile, Faustus and the phoenix (plain anims).
  hero_alien = { abduction = true, purification = true },          -- kr2 GT:5038, :5055
  hero_alric = { sandwarrior = true },                             -- kr2 GT:3378
  hero_beastmaster = { stampede = true, pets = true },             -- kr2 GT:4660, :4672
  hero_crab = { pincer = true, cannon = true },                    -- kr2 GT:7178, :7164
  hero_dracolich = { golem = true, spinerain = true,               -- kr2 GT:7561, :7572
    nova = true, plague = true },                                  -- kr2 GT:7582, :7599
  hero_dragon = { feast = true, breath = true,                     -- kr2 GS:14482, GT:6006
    mist = true, wildfirebarrage = true },                         -- kr2 GT:6025, :6044
  hero_giant = { stomp = true, ranged = true },                    -- kr2 GT:3922, :3908
  hero_minotaur = { spin = true, roar = true,                      -- kr2 GT:8924, :8935
    rush_start = true, daedalus = true },                          -- kr2 GT:8951, :8970
  hero_mirage = { shadows = true, lethal_out = true },             -- kr2 GT:3622, GS:11100
  hero_monk = { dragon = true, leopard_start = true },             -- kr2 GT:6885, GS:15389
  hero_monkey_god = { angry_start = true },                        -- kr2 GT:9421
  hero_pirate = { kraken = true, bombing = true },                 -- kr2 GT:6554, :6562
  hero_priest = { holylight = true, consecrate = true },           -- kr2 GT:5654, :5673
  hero_van_helsing = { grenade = true },                           -- kr2 GT:8190
  hero_voodoo_witch = { magic = true },                            -- kr2 GT:8508
  hero_wizard = { disintegrate = true, missile_start = true },     -- kr2 GT:4298, :4319
  hero_arivan = { multiShootStart = true, stoneCast = true,        -- kr3 GT:6202, :6210
    rayShoot = true, freezeBall = true },                          -- kr3 GT:6160, :6174
  hero_bravebark = { rootSpikes = true, oakSeeds = true },         -- kr3 GT:7346, :7361
  hero_bruce = { specialAttack = true },                           -- kr3 GT:9494
  hero_catha = { explode = true, cloudSpell = true,                -- kr3 GT:7956, :7967
    cloneSpell = true },                                           -- kr3 GT:7986
  hero_durax = { lethalPrismStart = true, crystallites = true,     -- kr3 GT:8891, :8907
    shardseed = true },                                            -- kr3 GT:8878
  hero_elves_archer = { shoot_start = true },                      -- kr3 GT:5460
  hero_elves_denas = { showOff = true, eat = true,                 -- kr3 GT:5778, :5789
    shieldThrow = true },                                          -- kr3 GT:5775
  hero_lilith = { infernalWheel = true },                          -- kr3 GT:9238
  hero_lynn = { curseOfDespair = true, weakeningCurse = true },    -- kr3 GT:9826, :9840
  hero_rag = { throw = true, rabbitCall = true,                    -- kr3 GT:8266, :8289
    hammer_start = true, polymorph = true },                       -- kr3 GT:8308, :8330
  hero_veznan = { soulBurnStart = true, shackles = true,           -- kr3 GT:8597, :8614
    arcaneNova = true },                                           -- kr3 GT:8629
  hero_wilbur = { smokeStart = true, box = true },                 -- kr3 GT:10543, :10558
  hero_xin = { teleport_out = true, inspire = true, drink = true }, -- kr3 GT:7632, :7656, :7668
}

-- Hero melee skill animations (TASK-081). The game plays a melee attack only
-- once the hero stands in its melee slot (all/script_utils.lua:2122-2124) and
-- tries a ready skill first (U.attack_order, all/utils.lua:883-891), so the
-- host's skill often comes on the first swing at the slot. The anim arrives
-- about 12 client ticks before the copy gets there, so the copy is still
-- walking. Such an anim is not held (that would pin the copy, TASK-067) but
-- deferred: kept, one per hero copy, and played with the standing freeze the
-- first frame the copy stands, or dropped after M.defer_walk_max_s (TASK-570).
-- A walking copy is never frozen by it. Only the first part of a cast is
-- listed (10yr's spin_loop/spin_end are not), so the parts of one cast do
-- not replace its start.
-- Heroes with no melee skill animation of their own: alleria, bolin, magnus,
-- ignus, denas, elora (plain melee only), and ingvar, whose bear swing is
-- named "attack" like a plain swing (GT:3998-4001).
M.HERO_MELEE_SKILL_ANIMS = {
  hero_gerald = { counter = true },          -- GT:2620; first while pending, SU:2063
  hero_malik = { smash = true,               -- GT:3578, cooldown 6.9 s GT:3579
    fissure = true },                        -- GT:3593, cooldown 15.2 s GT:3594
  hero_oni = { deathStrike = true },         -- GT:4424 (attacks 2 and 3, GT:4441)
  hero_hacksaw = { timber = true },          -- GT:4625
  hero_thor = { chain = true },              -- GT:4812, chance 0.25 GT:4813
  hero_10yr = { spin_start = true },         -- GT:5054, cooldown 2 s GT:5058
  -- KRF and KRO heroes (TASK-456): skill melee attacks, first name of a
  -- looped one; sources as in HERO_SKILL_ANIMS.
  hero_alric = { flurry_start = true },      -- kr2 GT:3339
  hero_beastmaster = { lash = true },        -- kr2 GT:4647
  hero_giant = { massive = true },           -- kr2 GT:3898
  hero_minotaur = { axe = true },            -- kr2 GT:8909
  hero_monk = { snake = true, tiger = true },  -- kr2 GT:6862, :6875
  hero_monkey_god = { pole_start = true,     -- kr2 GT:9363
    tetsubo_start = true, palm = true },     -- kr2 GT:9386, :9407
  hero_van_helsing = { relic = true },       -- kr2 GT:8131
  hero_bravebark = { branchBall = true },    -- kr3 GT:7338
  hero_bruce = { attack3 = true, eat = true },  -- kr3 GT:9463, :9471
  hero_durax = { armblade = true },          -- kr3 GT:8866
  hero_elves_archer = { double_strike = true },  -- kr3 GT:5434
  hero_elves_denas = { specialAttack = true },   -- kr3 GT:5753
  hero_lilith = { reapersHarvest = true },   -- kr3 GT:9208
  hero_regson = { berserk_attack = true,     -- kr3 GT:6648
    whirlwind = true },                      -- kr3 GT:6668
  hero_xin = { buttStrike = true },          -- kr3 GT:7617
}

-- [HERO_ANIM] lines: one per host hero skill animation played here
-- (deferred=0 when played on arrival) and one per deferred anim dropped
-- (freeze=0), the first HERO_ANIM_LOG_MAX per level at info, then debug
-- (not written at the default log level). TASK-078 counted about 75 timed
-- skill animations per level; a melee skill comes at most every 2 s per
-- hero (10yr's spin), 150 in 5 minutes of fighting, so 300 covers a level.
-- Cleared in init only, not in reset() (S64-2).
M.HERO_ANIM_LOG_MAX = 300
M._hero_anim_log_n = 0

-- Deferred anims: [entity id] = {e, name, fx, idx, ts, tick, melee, max_s}.
-- Keys are ids of hero copies in this store with a row in a table above, so
-- it never holds more entries than there are heroes. Cleared in init and reset.
M.DEFER_MAX_S = 1.0
M._deferred = {}

-- How long a melee skill waits for its copy to stand (TASK-570): the longest
-- walk the game allows. A hero picks a melee target within melee.range of its
-- rally center (all/script_utils.lua:2005, soldier_pick_melee_target) and
-- walks to the target's enemy.melee_slot plus its own melee_slot_offset
-- (U.melee_slot_position, all/utils.lua:902-931), so two slots, or a slot and
-- the rally point, are at most 2 * (range + offset + ENEMY_SLOT_MAX_PX) apart,
-- walked at motion.max_speed px/s. The minotaur: 2 * (64 + 20 + 80) / 90 =
-- 3.6 s. Read from this side's own copy, never from the host; at least
-- DEFER_MAX_S and at most DEFER_WALK_CAP_S (a slowed or odd template).
M.ENEMY_SLOT_MAX_PX = 80   -- largest enemy.melee_slot x, kr1/kr2/kr3 templates
M.DEFER_WALK_CAP_S = 6.0
function M.defer_walk_max_s(e)
  local range = type(e.melee) == "table" and tonumber(e.melee.range)
  local speed = type(e.motion) == "table" and tonumber(e.motion.max_speed)
  -- r5: its own walk speed, not a rush walk's boost (a 1 s bound at x4).
  local f = tonumber(e._mp_rush_f)
  if speed and f and f > 0 then speed = speed / f end
  if not range or not speed or not (speed > 0) then return M.DEFER_MAX_S end
  local off = type(e.soldier) == "table" and e.soldier.melee_slot_offset
  local o = type(off) == "table"
    and math.abs(tonumber(off.x) or 0) + math.abs(tonumber(off.y) or 0) or 0
  local s = 2 * (math.abs(range) + o + M.ENEMY_SLOT_MAX_PX) / speed
  if s ~= s then return M.DEFER_MAX_S end
  return math.max(M.DEFER_MAX_S, math.min(M.DEFER_WALK_CAP_S, s))
end
-- Form changes are never kept for a dead copy: the host's death path plays
-- the form end (GS:2758-2760 to :2739, GS:3905-3907 to :3882); after respawn the copy
-- may lack the name under its prefix (R73-1).
M.FORM_ANIMS = { toBear = true, toViking = true, normal_to_buffed = true, to_normal = true }

-- W25A-04 (TASK-704 flaw d, TASK-703/20261223-201511 KR1 L16 client:
-- `utils.lua:234: attempt to compare number with nil (hero_10yr id=23)`).
-- The host's go_buffed plays normal_to_buffed, then sets teleport.disabled
-- (kr1/game_scripts.lua:3855-3858), so a rally that comes during the
-- transform is walked. The copy gets the buffed prefix and teleport_off only
-- with the host's pf, about 60 ticks after the anim (command_exec
-- follow_host_form). A hero_path in that gap (rally_unfreeze ends the anim
-- freeze) made the copy teleport in its base form; the pf then switched
-- the prefix mid-teleport, and teleport_in, which is not in the buffed set
-- (kr1/data/game_animations.lua:6207-6244), gave runs = nil and threw in
-- U.animation_finished. Client: the listed anim turns the copy's teleport off
-- at once. It ends when the prefix changes (the pf came and set the form's
-- teleport) or FORM_TP_HOLD_S later (no pf: the value before is put back).
M.FORM_TP_OFF = { hero_10yr = { normal_to_buffed = true } }
M.FORM_TP_HOLD_S = 5

function M.form_tp_prefix(e)
  local r = e.render
  local s = type(r) == "table" and type(r.sprites) == "table" and r.sprites[1] or nil
  return type(s) == "table" and s.prefix or nil
end

-- Client: after the host's anim `name` played on hero copy e. True when held.
function M.form_tp_hold(e, name, store)
  if M._is_host or type(e) ~= "table" or not e.hero then return false end
  local anims = M.FORM_TP_OFF[e.template_name]
  local tp = e.teleport
  if not (anims and anims[name]) or type(tp) ~= "table" then return false end
  local h = e._mp_form_tp
  if type(h) ~= "table" then
    h = { pf = M.form_tp_prefix(e), was = tp.disabled }
    e._mp_form_tp = h
  end
  h.until_ts = (tonumber(store.tick_ts) or 0) + M.FORM_TP_HOLD_S
  tp.disabled = true
  M._tally.form_tp_held = (M._tally.form_tp_held or 0) + 1
  log.debug("[HERO_FORM] client %s id=%s %s: teleport off until its form comes",
    tostring(e.template_name), tostring(e.id), tostring(name))
  return true
end

-- Client, target_sync before it resumes a held copy: end the hold. Never
-- skips the resume.
function M.form_tp_before(e, store)
  local h = e._mp_form_tp
  if type(h) ~= "table" then
    e._mp_form_tp = nil
    return false
  end
  if M.form_tp_prefix(e) ~= h.pf then
    e._mp_form_tp = nil   -- the host's pf came: its form set teleport
    return false
  end
  if (tonumber(store.tick_ts) or 0) >= (tonumber(h.until_ts) or 0) then
    if type(e.teleport) == "table" then e.teleport.disabled = h.was end
    e._mp_form_tp = nil
    M._tally.form_tp_timeout = (M._tally.form_tp_timeout or 0) + 1
    log.debug("[HERO_FORM] client %s id=%s: no form came, teleport put back",
      tostring(e.template_name), tostring(e.id))
  end
  return false
end

-- W25B-04 (TASK-704 B3): a hero's row of a skill-anim table. A loader
-- copies a hero whose name the running game already has under a tagged
-- name (KR1 Alleria in Origins: kr1__hero_alleria; xgame_loader TAGs
-- kr1__/krf__/kro__, or the name__kr1 suffix form), and its animation
-- names stay the source game's. The exact name wins, so a native hero
-- (Origins' own hero_alleria) reads its row as before. A field, not a
-- local: the chunk is at the 200-local limit.
function M.hero_anim_row(tbl, t)
  if type(tbl) ~= "table" or type(t) ~= "string" then return nil end
  local row = tbl[t]
  if row ~= nil then return row end
  local base = t:match("^kr[1fo]__(.+)$") or t:match("^(.+)__kr[1fo]$")
  return base and tbl[base] or nil
end

local function hero_skill_anim(entity, name)
  local names = entity.hero and M.hero_anim_row(M.HERO_SKILL_ANIMS, entity.template_name)
  return type(names) == "table" and names[name] == true
end

local function hero_melee_skill_anim(entity, name)
  local names = entity.hero
    and M.hero_anim_row(M.HERO_MELEE_SKILL_ANIMS, entity.template_name)
  return type(names) == "table" and names[name] == true
end

local function hero_anim_log(entity, name, walking, freeze, deferred, store)
  M._hero_anim_log_n = M._hero_anim_log_n + 1
  local write = M._hero_anim_log_n <= M.HERO_ANIM_LOG_MAX and log.info or log.debug
  write("[HERO_ANIM] %s %s walking=%s freeze=%d deferred=%d tick=%d",
    tostring(entity.template_name), tostring(name), walking, freeze, deferred,
    store.tick or -1)
end

-- Keep a host skill anim for a hero copy that can't show it now (walking to
-- its slot, or dead). A newer one replaces it. Only a living copy's melee
-- skill gets the walk bound; on a dead copy any skill waits 1 s (TASK-573).
-- `rush` (TASK-578 r3): a skill kept for the end of a rush walk.
local function defer_anim(entity, ev, melee, store, rush)
  local dead = type(entity.health) == "table" and entity.health.dead
  M._deferred[entity.id] = { e = entity, name = ev.n, fx = ev.fx, idx = ev.idx,
    ts = store.tick_ts or 0, tick = store.tick or 0, melee = melee, rush = rush,
    max_s = rush and M.RUSH_WAIT_S
      or melee and not dead and M.defer_walk_max_s(entity) or M.DEFER_MAX_S }
end

-- Client, once per frame before the game tick (M.update): play each deferred
-- anim the first frame its copy is alive and, for a melee skill, stands (in
-- its slot or at its rally point), with the standing freeze (1 s); drop it
-- when the copy is gone or max_s after it arrived (client clock).
-- Security H-4 (TASK-053): U.animation_start renames every sprite in its
-- range that is animated and not ignore_start (all/utils.lua:207-241); the
-- render system then looks up prefix_name (all/systems.lua:2010-2016). An
-- unknown name gives nil runs, and a sprite with hide_after_runs compares
-- nil with a number every tick outside any pcall (:2058). True when the
-- game knows the name for each such sprite. Only hide_after_runs sprites
-- are checked: elsewhere an unknown name draws nothing (A:fn returns nil),
-- and a hero copy's form prefix arrives later than its anims (host_state
-- pf), so 10yr's spin_start or Ingvar's toBear can reach the old prefix
-- (WARDEN-198). A missing sprite is left to animation_start, whose throw
-- stays inside the event's pcall.
function M.anim_name_ok(entity, n, idx)
  -- The 2026 game loads it as klove.animation_db (lib/klove/), 2021 as animation_db.
  local A = package.loaded["klove.animation_db"] or package.loaded["animation_db"]
  local sprites = type(entity.render) == "table" and entity.render.sprites
  if type(sprites) ~= "table" then return true end   -- no renames (the game's own throw)
  local first, last = 1, #sprites
  if idx ~= nil then first, last = idx, idx end
  for i = first, last do
    local s = sprites[i]
    if n ~= nil and type(s) == "table" and s.animated and not s.ignore_start and not s.animation
        and s.hide_after_runs ~= nil
        and type(A) == "table" and type(A.has_animation) == "function" then
      local full = type(s.prefix) == "string" and (s.prefix .. "_" .. n) or n
      if not A:has_animation(full) then return false end
    end
  end
  return true
end

-- A host anim this side can't play (anim_name_ok): counted with the other
-- bad events under the same per-level line cap.
function M.drop_bad_anim(entity, n)
  M._bad_events = M._bad_events + 1
  if M._bad_events <= M.BAD_EVENT_LOG_MAX then
    log.info("Dropped host anim event: no animation %s for %s (bad total=%d)",
      (tostring(n):sub(1, 40):gsub("[%c\128-\255]", " ")),
      tostring(entity.template_name):sub(1, 40), M._bad_events)
  end
end

local function apply_deferred(store)
  if not store or type(store.entities) ~= "table" then return end
  local U = package.loaded["utils"] or package.loaded["all.utils"]
  local start = M._original_animation_start or (U and U.animation_start)
  if type(start) ~= "function" then return end
  local now = store.tick_ts or 0
  for id, d in pairs(M._deferred) do
    local e = d.e
    local age = now - d.ts
    local waited = (store.tick or 0) - d.tick
    if store.entities[id] ~= e then
      M._deferred[id] = nil
    elseif age > (d.max_s or M.DEFER_MAX_S) or age < 0
        or (d.rush and not M.rush_walking(e)) then   -- a rush ended off its point
      M._deferred[id] = nil
      local walking, toward = walking_to_target(e, store, U)
      hero_anim_log(e, d.name, walking and toward or "no", 0, waited, store)
    elseif not (type(e.health) == "table" and e.health.dead) then
      local walking, toward = walking_to_target(e, store, U)
      if not (d.melee and walking) then
        M._deferred[id] = nil
        if M.anim_name_ok(e, d.name, d.idx) then
          start(e, d.name, d.fx, now, false, d.idx)
          e._mp_anim_freeze_until = now + 1.0
          hero_anim_log(e, d.name, walking and toward or "no", 1, waited, store)
        else
          M.drop_bad_anim(e, d.name)   -- Security H-4 (TASK-053)
        end
      end
    end
  end
end

--------------------------------------------------------------------------------
-- Skill visuals mirrored from the host (TASK-075)
--
-- A hero skill's own visual entity (an ice patch, a sword, a mine) is made
-- only on the host: the client's hero skills are off. The host sends each
-- entity whose template is in MIRROR as an `fx` event (capture_fx, called
-- from host_authority's insert filter), and the client inserts a copy from
-- the game's template that draws and does nothing else. Why each copy can't
-- fight is in TASK-075's Log, per template, from the game's scripts. In
-- short: they hit only through U.find_enemies_in_range, which returns nil
-- on the client (target_sync client hooks), except the chill, whose copy is
-- made inert (`interrupt`, game_scripts.lua:7413-7414). The client also
-- drops any modifier from a copy, and clears all damage (health hook).
--
-- MIRROR options (host and client read the same table):
--   track  the host also sends `fxr` when the entity leaves; the client
--          removes its copy then (with the template's explosion when it
--          went before its duration).
--   pf     sprite-1 prefix variants: the host sends the prefix, the client
--          takes only the template's prefix followed by 1..pf.
--   delay  the host sends entity.delay.
--   count  the host sends entity.count (a controller's loop count); the
--          client takes 1..count, the game's largest for that skill.
--   level  the host sends entity.aura.level (the fissure's spread steps);
--          the client takes 1..level, the game's largest.
--   inert  the copy gets interrupt = true.
--   hero_only  (TASK-102) the host sends one only when a hero's script makes
--          it (_mp_current_script_entity, set around each main_script resume
--          by target_sync), and host_authority lets the client's own copies
--          through: enemies and soldiers make these templates on both sides.
--   sky    (TASK-340b) a ray from the top of the screen down to its pos: the
--          client sets the scale the game's script sets (sprite 1 stretched
--          to REF_H - y when that is more than image_h).
--   flash  (TASK-340b) the KRO thunder's screen flash. The host sends its
--          grey layer's alpha (`al`, the second key of tween.props[2]); the
--          copy fades that layer in, holds it and fades out by itself after
--          FLASH_HOLD_S. Sent with track: the host's `fxr` goes when its
--          overlay starts its own fade (tween.remove set, kr3 game_scripts
--          :18425), and the copy then fades out from where it is.
--   tilt   (TASK-420) a pop: the copy gets the random tilt SU.create_pop
--          gives it (all/script_utils.lua:365), rolled here as pop_apply
--          rolls its own (POP_TILT_DEG).
--   slab   (BUG-22-3) the host sends sprite 1's frame name (`nm`), and fl
--          when its scale.x is negative; the client takes only the
--          template's name formatted with 1..slab.
--   du     (BUG-22-3) the host sends entity.duration (`du`); the client
--          takes 0 < du <= the entry's value and drops a copy without one.
--------------------------------------------------------------------------------

M.MIRROR = {
  aura_chill_elora = {pf = 3, delay = true, inert = true},
  decal_oni_torment_sword = {delay = true},
  -- skills.arcane_rain.count = {6, 12, 18} (game_templates.lua:3150-3154)
  magnus_arcane_rain_controller = {count = 18},
  -- aura.level = the fissure skill level, xp_level_steps 1..3
  -- (game_templates.lua:3535-3539, game_scripts.lua:3405)
  aura_malik_fissure = {level = 3},
  decal_malik_ring = {},
  -- The paladin's holy strike decal (TASK-418, game_templates.lua:2005);
  -- the client's paladins roll no holy strike of their own.
  decal_paladin_holystrike = {},
  -- KRF's saurian king's hammer decals (TASK-558, kr2 hammer_hit queues one
  -- per hit at an offset, 8 a stop): his copy's hammer is off now
  -- (HOST_ONLY_TIMED), so it shows the host's. Its screen shake
  -- (aura_screen_shake) has no row: other scripts make it on both sides,
  -- and a row would block the client's own; the copy makes the hammer's
  -- shakes and sounds itself from each loop the host sends (hammer_fx_tick).
  decal_saurian_king_hammer = {},
  denas_cursing = {},
  -- skills.catapult.count = {3, 5, 7} (game_templates.lua:3721-3725)
  denas_catapult_controller = {count = 7},
  aura_ignus_surge_of_flame = {},
  decal_ignus_flaming = {},
  decal_10yr_spike = {},
  decal_bolin_mine = {track = true},
  -- The 10yr bomb's dust and crack (GT:5113-5114, script_utils.lua:1589-1610);
  -- 6 enemies and 2 soldiers make them too, on the client by themselves.
  fx_ground_hit = {hero_only = true},
  decal_ground_hit = {hero_only = true},
  -- The big spider's egg (TASK-114): each side's spider script lays its own
  -- on its own random timer (game_scripts.lua:4144-4176), so the client
  -- shows the host's instead. It is a decal_scripted with no health
  -- (GT:8907-8909). The copy runs the game's enemies_spawner.update (AS:870):
  -- its 3 enemy_spider_tiny are blocked like any client enemy spawn
  -- (host_authority), the host's tinies arrive as host spawns, and it fades
  -- and removes itself as the host's does (tween.remove, AS:988-992).
  enemy_spider_egg = {},
  -- KRO power 1, the thunderbolt (TASK-340b). power_thunder_control.update
  -- runs on the host only (kr3 game_scripts :18182-18449); per strike it
  -- queues a ray (fx_power_thunder_1 or _2, flip_x random, :18184-18194),
  -- the explosion and its decal (:18196-18207), once the flash overlay
  -- (:18263-18279). Only KRO has these templates. Its slow comes through
  -- visual_mirror (mod_power_thunder_slow).
  fx_power_thunder_1 = {sky = true},
  fx_power_thunder_2 = {sky = true},
  fx_power_thunder_explosion = {},
  fx_power_thunder_explosion_decal = {},
  overlay_power_thunder_flash = {track = true, flash = true},
  -- Its pops (TASK-420): the first thunder's strikes queue one with chance
  -- 0.3 at the cast point (create_thunder, kr3 game_scripts :18209-18213;
  -- thunders[1].pop, game_templates :18759-18762), not through the damage
  -- queue, so pops_capture never sees them. Plain "pop" templates (kr3
  -- game_templates :111-116): they remove themselves (tween.remove).
  pop_lightning1 = {tilt = true},
  pop_lightning2 = {tilt = true},
  pop_lightning3 = {tilt = true},
  -- KRF's mecha oil slick (TASK-413), an aura_apply_mod (kr2 game_templates
  -- .lua:689-729) only the host's mecha drops (soldier_mecha.update, kr2
  -- game_scripts.lua:2257-2290: its finder is nil on the client). aura.level
  -- = the oil power, max_level 3 (all/components.lua:349), sets its
  -- duration. Inert: the slow stays the host's, as before.
  oil_mecha = {level = 3, inert = true},
  -- KRF dwaarp's lava (TASK-500), an aura_apply_mod with no render (all/
  -- templates.lua:868-876) its stomp queues per fx point (kr2 game_scripts
  -- .lua:3531-3539). The dwaarp copy kept its own stomps then (TASK-524
  -- took it off OWN_EFFECT_TOWER_TYPES), so it laid its own lava on its own
  -- beat (client 72 vs host 24).
  -- As a row its own is refused and the host's comes; inert, as mod_lava is
  -- the host's host_buff (host_authority ENEMY_MODIFIERS).
  lava = {inert = true},   -- TASK-500
  -- KRO Faustus' rune and enervation (TASK-483), aura_apply_mods (kr3
  -- game_templates :16222-16245) that only hero_faustus.update makes, after
  -- U.find_random_enemy (kr3 game_scripts :4629). On the client that finder
  -- returns the host-cached target (target_sync), so its own Faustus may
  -- cast; as MIRROR rows its own auras are refused and the copy comes from
  -- the host, with the mods as the host's tpm. Inert: interrupt stops every
  -- cycle (all/scripts.lua aura_apply_mod.update), and the copy leaves at
  -- its duration (rune fts(20) with its sprite and tween; enervation 0, no
  -- render).
  aura_teleport_faustus = {inert = true},
  aura_enervation_faustus = {inert = true},
  -- TASK-720: KRO Wrath of Elynia's per-target fx, which only the host's
  -- mod_kill_elynia makes (SU.insert_sprite, kr3 game_scripts :18630-18660;
  -- decal_tweens that remove themselves, kr3 game_templates :19226-19262).
  -- The ashes' extra frandom(0, 1) hold is set after the insert: the copy
  -- fades with the template's.
  fx_elynia_creep_explosion = {},
  fx_elynia_creep_ashes = {},
  -- BUG-22-3 (W22B-02, TASK-715 run 20261223-162409): the shop items' own
  -- visuals, which only the host's item entity makes (the client runs no
  -- item script, shop_item client_effect), so the client drew none.
  -- The scroll's sphere and bubbles are the item entity's own render, an
  -- aura_apply_mod (kr3 game_templates :18854-18912): inert, so the copy
  -- applies nothing and leaves at its aura duration (all/scripts.lua
  -- :3994-4001). Its mods stay the host's tpm. hold (W23B-03): drawn at the
  -- host's tick with those mods (M.hold_fx), not on arrival, ahead of them.
  user_item_teleport_scroll = {inert = true, hold = true},
  -- The gem's 10 bubbles at P:get_random_position (kr3 game_scripts
  -- :18488-18492; fx, kr3 game_templates :18957): the host's positions.
  fx_gem_timewarp_bubble = {},
  -- Wrath of Elynia's ray and burst (SU.insert_sprite, kr3 game_scripts
  -- :18540, :18564). The ray's tween never removes it (tween.remove false,
  -- game_templates :19009); the host's script does (:18571), so track.
  decal_elynia_ray = {track = true},
  decal_elynia_big_explosion = {},
  -- The atomic freeze's 10 ice slabs (all/scripts.lua:7174-7188): a
  -- decal_tween whose keys read this.duration (all/templates.lua:1835-1849,
  -- evaluated at insert, all/systems.lua:1258-1276), so the copy needs the
  -- host's duration (du, at most the item's 15) and its formatted frame
  -- name (slab: freeze_decals_%04d with 1..decals_count 4).
  -- W23B-03: hold as the scroll; sig: the item's screen frost, which only
  -- its script raises (signal.emit "atomic-freeze-starts" / "-ends",
  -- all/scripts.lua:7146, :7194; game_gui.lua:267-298), shown on the client
  -- from the copies (M.fx_sig_start, ended by M.fx_sig_tick).
  decal_user_item_atomic_freeze_slab = {slab = 4, du = 15, hold = true, sig = "atomic-freeze"},
}
M.EGG_TEMPLATE = "enemy_spider_egg"
-- The thunder flash copy (TASK-340b): tween times from the game's script
-- (fade in 0.5 s at :18266-18276, fade out 0.5 s at :18426-18446). The hold
-- is the copy's own end when no fxr comes: the host's lasts its strikes'
-- delays (0.2-0.4 s each after the first) plus up to 0.55 s (:18423).
M.FLASH_IN_S = 0.5
M.FLASH_OUT_S = 0.5
M.FLASH_HOLD_S = 3
-- Security S340b-1: the game's own grey-layer alpha is its largest
-- (power_thunder_control.flash_l2_max_alpha = 70, kr3 game_templates
-- :18720), and two players cast at most two flashes at once.
M.FLASH_MAX_ALPHA = 70
M.MAX_FLASH_LIVE = 2
M._flash_live = {}            -- client: flash copies queued or in the store (M.init clears)

M.MAX_FX_PER_BATCH = 64       -- a torment cast is 24 swords (game_templates.lua:4465)
M.MAX_FX_PER_LEVEL = 20000    -- copies made per level (cleared at level entry only)
-- The working limit (security S75-1): a budget on the client's own clock,
-- one unit per copy, BURST at most, refilled FX_BUDGET_PER_S per second of
-- store.tick_ts. Kept from level entry (M.init), not touched by reset().
-- Honest worst case for two players: Oni's torment (24 swords) and Elora's
-- chill (10 patches) in the same batch, 34, about 2.6 copies a second on
-- average. Every mirrored skill of all eight heroes cast at once is 50
-- (tests/lua/net/test_skill_mirror.lua section 7).
M.FX_BUDGET_BURST = 128
M.FX_BUDGET_PER_S = 30
M.MAX_FX_TRACKED = 64         -- live track copies (client) / tracked entities (host)
M.MAX_FX_COORD = 4096
M.MAX_FX_DELAY = 5            -- seconds; the game's largest is 0.45 (chill)
M.MAX_HOST_ID = 2147483647
M.FX_EARLY_S = 1.0            -- host: gone this long before its duration = exploded
M.FX_INSERT_GRACE = 60        -- host: ticks to wait for a queued entity to appear
M.FX_LOG_AT = { [1] = true, [10] = true, [100] = true, [1000] = true }
M.FX_LOG_MAX = 12             -- info lines per level (cleared in init only)
-- Drop reasons that are limits: the first of each per level entry is
-- written at info (with FX_LOG_MAX), the rest at debug.
M.FX_LIMITS = { ["batch cap"] = true, ["level cap"] = true, ["tracked cap"] = true,
  ["budget"] = true, ["flash cap"] = true }

local function new_fx_stats()
  return {sent = 0, removals = 0, untracked = 0, applied = 0, removed = 0, hit = 0,
    dropped = 0, gone = 0, blocked = 0}
end
M._fx = new_fx_stats()
M._fx_log_n = 0
M._fx_limit_logged = {}       -- [limit] = true once its info line is written
M._fx_total_logged = false    -- level total line written (reset() can run often)
M._fx_budget = M.FX_BUDGET_BURST
M._fx_budget_ts = nil         -- client tick_ts of the last refill
M._fx_tracked = {}            -- host: [host id] = {e, ts, tick, seen}
M._fx_tracked_n = 0
M._fx_copies = {}             -- client: [host id] = copy (track templates only)
M._fx_copies_n = 0
M._fx_drop_why = nil          -- client: reason of the last fx_drop (egg count, TASK-114)

local function fx_log_line()
  local st = M._fx
  if M._fx_log_n >= M.FX_LOG_MAX then return end
  M._fx_log_n = M._fx_log_n + 1
  if M._is_host then
    log.info("[MIRROR] host fx so far: sent=%d removals=%d untracked=%d",
      st.sent, st.removals, st.untracked)
  else
    log.info("[MIRROR] client fx so far: applied=%d removed=%d hit=%d dropped=%d gone=%d "
      .. "blocked_local=%d", st.applied, st.removed, st.hit, st.dropped, st.gone, st.blocked)
  end
end

local function fx_count(field)
  local st = M._fx
  st[field] = st[field] + 1
  if (field == "sent" or field == "applied" or field == "removed" or field == "removals")
      and M.FX_LOG_AT[st[field]] then
    fx_log_line()
  end
end

-- Host: the thunder flash's grey-layer alpha, the second key of
-- tween.props[2] the game's script set before its queue (kr3 :18266-18276),
-- whole and in 0..FLASH_MAX_ALPHA, else nil (the copy is then not made).
function HR.flash_alpha(entity)
  local tw = entity.tween
  local p2 = type(tw) == "table" and type(tw.props) == "table" and tw.props[2] or nil
  local keys = type(p2) == "table" and p2.keys or nil
  local k2 = type(keys) == "table" and keys[2] or nil
  local a = type(k2) == "table" and k2[2] or nil
  if finite_number(a) and a >= 0 and a <= M.FLASH_MAX_ALPHA then return math.floor(a) end
  return nil
end

-- Host: a tracked flash whose overlay has begun its own fade (the game sets
-- tween.remove then, kr3 :18425) counts as gone: its fxr goes now.
function HR.flash_fading(e)
  local m = M.MIRROR[e.template_name]
  return m ~= nil and m.flash == true and type(e.tween) == "table" and e.tween.remove == true
end

-- Host: called from host_authority's insert filter for a MIRROR template.
function M.capture_fx(entity, store)
  if not M._is_host or not M._mp_active then return end
  local m = entity and M.MIRROR[entity.template_name]
  if not m or not store or not store.entities then return end
  if m.hero_only then
    local maker = rawget(_G, "_mp_current_script_entity")
    if type(maker) ~= "table" or not maker.hero then return end
  end
  local pos = entity.pos
  if type(pos) ~= "table" or not finite_number(pos.x) or not finite_number(pos.y) then return end
  local ev = {t = "fx", tmpl = entity.template_name, hid = entity.id,
    x = math.floor(pos.x), y = math.floor(pos.y), k = store.tick}
  local sprites = entity.render and entity.render.sprites
  local s1 = type(sprites) == "table" and sprites[1] or nil
  if s1 and m.pf then ev.pf = s1.prefix end
  if s1 and s1.flip_x == true then ev.fl = true end
  if s1 and m.slab then
    ev.nm = s1.name
    local sc = s1.scale
    if type(sc) == "table" and finite_number(sc.x) and sc.x < 0 then ev.fl = true end
  end
  if m.du and finite_number(entity.duration) then ev.du = entity.duration end
  if m.delay and type(entity.delay) == "number" then ev.dl = entity.delay end
  if m.count and type(entity.count) == "number" then ev.n = entity.count end
  local aura = entity.aura
  if m.level and aura and type(aura.level) == "number" then ev.lv = aura.level end
  if m.flash then ev.al = HR.flash_alpha(entity) end
  local sid = (aura and aura.source_id) or entity.source_id
  local src = sid ~= nil and store.entities[sid] or nil
  if src and src.hero then ev.src = src.template_name end
  local tid = aura and aura.target_id
  local tgt = tid ~= nil and store.entities[tid] or nil
  if tgt and tgt.enemy then ev.tgt = tid end
  push_event(ev)
  if ev.tmpl == M.EGG_TEMPLATE then M._tally.eggs_sent = M._tally.eggs_sent + 1 end
  if ev.tmpl == M.HOLYSTRIKE_DECAL then M.special_count("sp_sent_decal") end   -- TASK-418
  if m.track then
    if M._fx_tracked_n < M.MAX_FX_TRACKED and M._fx_tracked[entity.id] == nil then
      M._fx_tracked[entity.id] = {e = entity, ts = store.tick_ts or 0, tick = store.tick or 0,
        store = store}
      M._fx_tracked_n = M._fx_tracked_n + 1
    else
      M._fx.untracked = M._fx.untracked + 1
    end
  end
  log.debug("[MIRROR] sent tmpl=%s hid=%s k=%s", tostring(ev.tmpl), tostring(ev.hid),
    tostring(ev.k))
  fx_count("sent")
end

-- Host, each update: a tracked entity that has left store.entities is sent
-- as `fxr`; hit = it went more than FX_EARLY_S before its duration. One
-- from another store (a level change) or from before the clock went back
-- (game:restart empties entities, all/game.lua:190) is dropped with no event.
local function check_fx_removals(store)
  local now_ts = store.tick_ts or 0
  local now = store.tick or 0
  for hid, t in pairs(M._fx_tracked) do
    if t.store ~= store or now < t.tick then
      M._fx_tracked[hid] = nil
      M._fx_tracked_n = M._fx_tracked_n - 1
      log.debug("[MIRROR] tracked hid=%s is from an old level, dropped", tostring(hid))
    elseif store.entities[hid] == t.e and not HR.flash_fading(t.e) then
      t.seen = true
    elseif t.seen or now - t.tick > M.FX_INSERT_GRACE or HR.flash_fading(t.e) then
      local dur = type(t.e.duration) == "number" and t.e.duration or 0
      local hit = t.seen and now_ts - t.ts < dur - M.FX_EARLY_S or nil
      push_event({t = "fxr", hid = hid, hit = hit, k = now})
      M._fx_tracked[hid] = nil
      M._fx_tracked_n = M._fx_tracked_n - 1
      log.debug("[MIRROR] sent removal hid=%s hit=%s", tostring(hid), tostring(hit))
      fx_count("removals")
    end
  end
end

-- Client: a mirrored template made on this side was blocked (host_authority).
function M.note_local_fx_blocked()
  M._fx.blocked = M._fx.blocked + 1
end

-- tmpl and tick are only passed for the limit reasons, after the template
-- check, so a logged tmpl is always a MIRROR key.
local function fx_drop(why, tmpl, tick)
  M._fx.dropped = M._fx.dropped + 1
  M._fx_drop_why = why
  if M.FX_LIMITS[why] and not M._fx_limit_logged[why] and M._fx_log_n < M.FX_LOG_MAX then
    M._fx_limit_logged[why] = true
    M._fx_log_n = M._fx_log_n + 1
    log.info("[MIRROR] limit dropped a host fx: limit=%s tmpl=%s tick=%s (dropped total=%d)",
      why, tostring(tmpl), tostring(tick), M._fx.dropped)
    return
  end
  log.debug("[MIRROR] dropped host fx: %s", why)
end

-- Client: take one unit of the copy budget (S75-1), refilled on this side's
-- own tick_ts; full again when the clock goes back (a new store or restart).
local function fx_budget_take(now_ts)
  if not finite_number(now_ts) then now_ts = 0 end
  local last = M._fx_budget_ts
  if last == nil or now_ts < last then
    M._fx_budget = M.FX_BUDGET_BURST
  else
    M._fx_budget = math.min(M.FX_BUDGET_BURST,
      M._fx_budget + (now_ts - last) * M.FX_BUDGET_PER_S)
  end
  M._fx_budget_ts = now_ts
  if M._fx_budget < 1 then return false end
  M._fx_budget = M._fx_budget - 1
  return true
end

local function whole_in(v, lo, hi)
  return finite_number(v) and v == math.floor(v) and v >= lo and v <= hi
end

local function coord_ok(v)
  return finite_number(v) and v >= -M.MAX_FX_COORD and v <= M.MAX_FX_COORD
end

-- Security S90-1 (TASK-329): a proj point inside the map box. KR1's paths
-- span x -293..1282, y -144..853 (data/levels/*_paths.lua); the box leaves
-- room for the other games' maps and off-screen starts. A point is both
-- coordinates or neither (bfx/bfy).
M.PROJ_X_MIN, M.PROJ_X_MAX = -1024, 2048
M.PROJ_Y_MIN, M.PROJ_Y_MAX = -768, 1536
function M.proj_point_ok(x, y)
  if x == nil and y == nil then return true end
  return finite_number(x) and finite_number(y) and x >= M.PROJ_X_MIN and x <= M.PROJ_X_MAX
    and y >= M.PROJ_Y_MIN and y <= M.PROJ_Y_MAX
end

-- Security S90-1 (TASK-329): proj copies made, a budget on this side's own
-- tick_ts (as the fx one, S75-1). One game tick per frame, so a frame makes
-- at most BURST copies (a 1,000-blade batch cost 245 ms; 128 is about 31 ms)
-- and PER_S a second after that. Honest play is far below it: every tower
-- and hero of two players is under 100 shots a second, and a 1 s catch-up
-- fits in the burst. Full again when the clock goes back.
M.PROJ_BUDGET_BURST = 128
M.PROJ_BUDGET_PER_S = 400
M._proj_budget = M.PROJ_BUDGET_BURST
M._proj_budget_ts = nil
M._proj_drop_n = 0            -- dropped this level entry (M.init clears it)
function M.proj_budget_take(now_ts)
  if not finite_number(now_ts) then now_ts = 0 end
  local last = M._proj_budget_ts
  if last == nil or now_ts < last then
    M._proj_budget = M.PROJ_BUDGET_BURST
  else
    M._proj_budget = math.min(M.PROJ_BUDGET_BURST,
      M._proj_budget + (now_ts - last) * M.PROJ_BUDGET_PER_S)
  end
  M._proj_budget_ts = now_ts
  if M._proj_budget < 1 then
    M._proj_drop_n = M._proj_drop_n + 1
    local write = M._proj_drop_n == 1 and log.info or log.debug
    write("[PROJ] host proj dropped: over the budget (dropped this level=%d)", M._proj_drop_n)
    return false
  end
  M._proj_budget = M._proj_budget - 1
  return true
end

-- Security S329-1 (TASK-329): the budget bounds the rate, this bounds how
-- many proj copies are alive (a blade aimed across the box lives ~10 s).
-- Honest peaks in the test reports: census proj <= 50 on hosts, <= 72 on
-- clients (TASK-174's 1,752 are ps_bolt particle systems the census counts
-- by name). Full: copies no longer in the store and past the grace are
-- purged (at most MAX entries, once per new copy while full), then a new
-- copy over the cap is dropped and counted.
M.MAX_PROJ_LIVE = 256
M.PROJ_LIVE_GRACE = 2          -- ticks a queued copy may wait to go in
M._proj_live = {}              -- [copy] = store.tick it was queued
M._proj_live_n = 0
M._proj_live_drop_n = 0        -- dropped this level entry (M.init clears it)
function M.proj_live_room(store)
  if M._proj_live_n < M.MAX_PROJ_LIVE then return true end
  local ents = type(store.entities) == "table" and store.entities or {}
  local now = finite_number(store.tick) and store.tick or 0
  for e, t in pairs(M._proj_live) do
    if ents[e.id] ~= e and (now - t > M.PROJ_LIVE_GRACE or now < t) then
      M._proj_live[e] = nil
      M._proj_live_n = M._proj_live_n - 1
    end
  end
  if M._proj_live_n < M.MAX_PROJ_LIVE then return true end
  M._proj_live_drop_n = M._proj_live_drop_n + 1
  local write = M._proj_live_drop_n == 1 and log.info or log.debug
  write("[PROJ] host proj dropped: %d copies alive (dropped this level=%d)", M._proj_live_n,
    M._proj_live_drop_n)
  return false
end
function M.proj_live_add(e, store)
  if M._proj_live[e] == nil then M._proj_live_n = M._proj_live_n + 1 end
  M._proj_live[e] = finite_number(store.tick) and store.tick or 0
end

-- Field checks for an fx event whose template is in MIRROR (entry m). Fields
-- an entry does not use must be absent; pf is checked against the copy.
local function fx_fields_ok(ev, m)
  return whole_in(ev.hid, 1, M.MAX_HOST_ID) and coord_ok(ev.x) and coord_ok(ev.y)
    and (ev.k == nil or whole_in(ev.k, 0, math.huge))
    and (ev.fl == nil or type(ev.fl) == "boolean")
    and (ev.pf == nil or (m.pf ~= nil and template_ok(ev.pf)))
    and (ev.nm == nil or (m.slab ~= nil and template_ok(ev.nm)))
    and (ev.du == nil or (m.du ~= nil and finite_number(ev.du) and ev.du > 0
      and ev.du <= m.du))
    and (ev.dl == nil or (m.delay and finite_number(ev.dl) and ev.dl >= 0
      and ev.dl <= M.MAX_FX_DELAY))
    and (ev.n == nil or (m.count and whole_in(ev.n, 1, m.count)))
    and (ev.lv == nil or (m.level and whole_in(ev.lv, 1, m.level)))
    and (ev.al == nil or (m.flash and whole_in(ev.al, 0, M.FLASH_MAX_ALPHA)))
    and (ev.src == nil or (template_ok(ev.src) and ev.src:sub(1, 5) == "hero_"))
    and (ev.tgt == nil or whole_in(ev.tgt, 1, M.MAX_HOST_ID))
end

-- The template's prefix followed by 1..m.pf (Elora's chill,
-- game_scripts.lua:2442), and nothing else, can reach the render system.
local function fx_prefix_ok(pf, base, m)
  if type(base) ~= "string" then return false end
  for i = 1, m.pf do
    if pf == base .. i then return true end
  end
  return false
end

-- BUG-22-3: the template's frame name formatted with 1..m.slab (the atomic
-- freeze slab, all/scripts.lua:7183), and nothing else.
function HR.fx_name_ok(nm, base, m)
  if type(nm) ~= "string" or type(base) ~= "string" then return false end
  for i = 1, m.slab do
    local ok, name = pcall(string.format, base, i)
    if ok and nm == name then return true end
  end
  return false
end

-- True while target_sync's client finders are in place: the copies rely on
-- U.find_enemies_in_range returning nil here.
local function fx_finders_off(U)
  return U ~= nil and type(U._mp_orig_find_enemies_in_range) == "function"
    and U.find_enemies_in_range ~= U._mp_orig_find_enemies_in_range
end

-- This side's live hero with template `name`, or nil.
local function fx_hero(store, name)
  local h = util.find_hero_by_template(store, name)
  if type(h) == "table" and h.hero and store.entities[h.id] == h
      and not (type(h.health) == "table" and h.health.dead) then
    return h
  end
  return nil
end

-- A live host-spawned enemy with a path (the fissure reads its nav_path,
-- game_scripts.lua:7353-7356), or nil. tgt is a host id, which is the id
-- host_spawns gave this enemy here.
local function fx_enemy(store, id)
  local t = store.entities[id]
  if type(t) ~= "table" or not t.enemy or not t._host_spawned or t.pending_removal
      or type(t.health) ~= "table" or t.health.dead then
    return nil
  end
  local np = t.nav_path
  if type(np) ~= "table" or not finite_number(np.pi) or not finite_number(np.spi)
      or not finite_number(np.ni) then
    return nil
  end
  return t
end

-- Queue a client-made entity past host_authority's filter, as proj does.
local function fx_queue_insert(e, simulation)
  e._mp_filtered = true
  e._mp_approved = true
  HR.queue_host_copy(simulation, e)
end

local function fx_set_ts(e, ts)
  local sprites = e.render and e.render.sprites
  if type(sprites) ~= "table" then return end
  for _, s in ipairs(sprites) do s.ts = ts end
end

-- Drop tracked copies that left store.entities (their own duration ran out).
local function fx_purge_copies(store)
  for hid, e in pairs(M._fx_copies) do
    if store.entities[e.id] ~= e and (store.tick or 0) > (e._mp_fx_tick or 0) + 2 then
      M._fx_copies[hid] = nil
      M._fx_copies_n = M._fx_copies_n - 1
    end
  end
end

-- Client, a `sky` copy (TASK-340b): the scale the thunder script sets on
-- sprite 1 (kr3 game_scripts :18190-18192), from this side's REF_H.
function HR.fx_sky(e, s1, y)
  local ref_h = rawget(_G, "REF_H")
  local h = e.image_h
  if not (s1 and finite_number(ref_h) and finite_number(h) and h > 0) then return end
  if ref_h - y > h then s1.scale = {x = 1, y = (ref_h - y) / h} end
end

-- Client, a `flash` copy (TASK-340b): the white layer stays at 0 (the
-- game's flash_l1_max_alphas is {0, 0}, kr3 game_templates :18716-18719, so
-- the script's flash_screen keys are all 0), the grey layer fades in to the
-- host's alpha, holds, and fades out; the tween then removes it. False when
-- the copy lacks the template's two layers (it is not made).
function HR.fx_flash(e, al, ts)
  local tw = e.tween
  local sprites = type(e.render) == "table" and e.render.sprites or nil
  if not whole_in(al, 0, M.FLASH_MAX_ALPHA) or type(tw) ~= "table"
      or type(tw.props) ~= "table" or type(tw.props[1]) ~= "table"
      or type(tw.props[2]) ~= "table" or type(sprites) ~= "table"
      or type(sprites[2]) ~= "table" then
    return false
  end
  local hold = M.FLASH_IN_S + M.FLASH_HOLD_S
  tw.props[1].keys = {{0, 0}}
  tw.props[2].keys = {{0, 0}, {M.FLASH_IN_S, al}, {hold, al}, {hold + M.FLASH_OUT_S, 0}}
  tw.props[2].ts = ts
  tw.remove = true
  return true
end

-- Client (S340b-1): room for one more flash copy. A copy no longer queued
-- or in the store (its tween removed it) is forgotten first.
function HR.flash_room(store)
  local pending = type(store.pending_inserts) == "table" and store.pending_inserts or {}
  local n = 0
  for e in pairs(M._flash_live) do
    local live = store.entities[e.id] == e
    for _, p in ipairs(live and {} or pending) do
      if p == e then live = true break end
    end
    if live then n = n + 1 else M._flash_live[e] = nil end
  end
  return n < M.MAX_FLASH_LIVE
end

-- Client: the host's flash began its fade. Both layers go from their alpha
-- now to 0 in FLASH_OUT_S, then the tween removes the copy, as the game's
-- script does (kr3 game_scripts :18425-18447).
function HR.fx_flash_fade(e, ts)
  local tw = e.tween
  local sprites = type(e.render) == "table" and e.render.sprites or nil
  if type(tw) ~= "table" or type(tw.props) ~= "table" or type(sprites) ~= "table" then return end
  for i = 1, 2 do
    local p = tw.props[i]
    local s = type(p) == "table" and sprites[p.sprite_id or i] or nil
    if type(s) == "table" then
      p.keys = {{0, finite_number(s.alpha) and s.alpha or 0}, {M.FLASH_OUT_S, 0}}
      p.ts = nil
    end
  end
  tw.ts = ts
  tw.remove = true
end

local function apply_fx(ev, store, simulation, E, U, batch_n)
  local m = M.MIRROR[ev.tmpl]
  if type(ev.tmpl) ~= "string" or not m then return fx_drop("template") end
  local tick = store.tick
  if batch_n > M.MAX_FX_PER_BATCH then return fx_drop("batch cap", ev.tmpl, tick) end
  if M._fx.applied >= M.MAX_FX_PER_LEVEL then return fx_drop("level cap", ev.tmpl, tick) end
  if not fx_fields_ok(ev, m) then return fx_drop("field") end
  if not fx_finders_off(U) then return fx_drop("client finders not hooked") end
  if not E or not simulation then return fx_drop("no entity_db") end
  -- While the next level loads, simulation.store is already the new store
  -- and store the old one (S75-6): nothing is inserted into either.
  if simulation.store ~= store then return fx_drop("level changing") end
  if m.track then
    if M._fx_copies[ev.hid] ~= nil then return fx_drop("duplicate hid") end
    if M._fx_copies_n >= M.MAX_FX_TRACKED then fx_purge_copies(store) end
    if M._fx_copies_n >= M.MAX_FX_TRACKED then
      return fx_drop("tracked cap", ev.tmpl, tick)
    end
  end
  if m.flash and not HR.flash_room(store) then return fx_drop("flash cap", ev.tmpl, tick) end
  -- After the field checks and before anything is created.
  if not fx_budget_take(store.tick_ts) then return fx_drop("budget", ev.tmpl, tick) end
  local e = E:create_entity(ev.tmpl)
  if type(e) ~= "table" then return fx_drop("create") end
  local sprites = e.render and e.render.sprites
  local s1 = type(sprites) == "table" and sprites[1] or nil
  if ev.pf ~= nil and not (s1 and fx_prefix_ok(ev.pf, s1.prefix, m)) then
    return fx_drop("prefix")
  end
  if m.count and ev.n == nil and type(e.count) ~= "number" then
    return fx_drop("no count")   -- its loop would throw (game_scripts.lua:3310, 2182)
  end
  -- BUG-22-3: an unformatted slab frame draws nothing; a slab tween key
  -- "this.duration" with no duration throws at insert (all/systems.lua:1276).
  if m.slab and not (s1 and HR.fx_name_ok(ev.nm, s1.name, m)) then return fx_drop("name") end
  if m.du and ev.du == nil then return fx_drop("no duration") end
  if m.flash and not HR.fx_flash(e, ev.al, store.tick_ts or 0) then
    return fx_drop("flash")      -- an unset tween key would throw (all/systems.lua:1343)
  end
  if m.flash then M._flash_live[e] = true end
  if m.sky then HR.fx_sky(e, s1, ev.y) end
  e.pos = {x = ev.x, y = ev.y}
  fx_set_ts(e, store.tick_ts or 0)
  if s1 and m.tilt then s1.r = math.random(-M.POP_TILT_DEG, M.POP_TILT_DEG) * math.pi / 180 end
  if s1 and ev.pf ~= nil then s1.prefix = ev.pf end
  if s1 and ev.fl ~= nil then s1.flip_x = ev.fl end
  if s1 and ev.nm ~= nil then s1.name = ev.nm end
  if ev.du ~= nil then e.duration = ev.du end
  if ev.dl ~= nil then e.delay = ev.dl end
  if ev.n ~= nil then e.count = ev.n end
  if ev.lv ~= nil and type(e.aura) == "table" then e.aura.level = ev.lv end
  local hero = ev.src ~= nil and fx_hero(store, ev.src) or nil
  if hero then
    if type(e.aura) == "table" then e.aura.source_id = hero.id else e.source_id = hero.id end
  end
  local tgt = ev.tgt ~= nil and fx_enemy(store, ev.tgt) or nil
  if tgt and type(e.aura) == "table" then e.aura.target_id = tgt.id end
  if m.inert then e.interrupt = true end
  e._mp_fx_copy = true
  e._mp_fx_tick = store.tick or 0
  fx_queue_insert(e, simulation)
  if m.track then
    M._fx_copies[ev.hid] = e
    M._fx_copies_n = M._fx_copies_n + 1
  end
  if m.sig then M.fx_sig_start(m.sig, store, e.duration) end   -- W23B-03
  if ev.tmpl == M.HOLYSTRIKE_DECAL then M.special_count("sp_shown_decal") end   -- TASK-418
  log.debug("[MIRROR] applied tmpl=%s hid=%d", ev.tmpl, ev.hid)
  fx_count("applied")
end

-- The copy is in store.entities, or queued to enter it at the next tick.
local function fx_present(e, store)
  if store.entities[e.id] == e then return true end
  for _, p in ipairs(type(store.pending_inserts) == "table" and store.pending_inserts or {}) do
    if p == e then return true end
  end
  return false
end

-- The template's own explosion (decal_bolin_mine: hit_decal and hit_fx at
-- its position, game_scripts.lua:1852-1866). Names come from the copy.
local function fx_explode(e, store, simulation, E)
  for _, name in ipairs({e.hit_decal, e.hit_fx}) do
    if template_ok(name) then
      local x = E:create_entity(name)
      if type(x) == "table" then
        x.pos = {x = e.pos.x, y = e.pos.y}
        fx_set_ts(x, store.tick_ts or 0)
        fx_queue_insert(x, simulation)
      end
    end
  end
end

local function apply_fxr(ev, store, simulation, E)
  if not whole_in(ev.hid, 1, M.MAX_HOST_ID) or (ev.hit ~= nil and type(ev.hit) ~= "boolean")
      or (ev.k ~= nil and not whole_in(ev.k, 0, math.huge)) then
    return fx_drop("removal field")
  end
  local e = M._fx_copies[ev.hid]
  if e == nil then return fx_drop("removal of no copy") end
  M._fx_copies[ev.hid] = nil
  M._fx_copies_n = M._fx_copies_n - 1
  -- simulation.store differs from store while the next level loads (S75-6):
  -- a copy from the old store is forgotten, never queued into the new one.
  if e.pending_removal or not simulation or simulation.store ~= store
      or not fx_present(e, store) then
    M._fx.gone = M._fx.gone + 1
    return
  end
  local m = M.MIRROR[e.template_name]
  if m and m.flash then
    HR.fx_flash_fade(e, store.tick_ts or 0)   -- the tween removes it (TASK-340b)
    log.debug("[MIRROR] flash fading hid=%d", ev.hid)
    fx_count("removed")
    return
  end
  if ev.hit and E then
    fx_explode(e, store, simulation, E)
    M._fx.hit = M._fx.hit + 1
  end
  simulation:queue_remove_entity(e)
  log.debug("[MIRROR] removed hid=%d hit=%s", ev.hid, tostring(ev.hit))
  fx_count("removed")
end

-- reset(): the level total, once per level entry. reset() also runs on a
-- host start_battle mid-level (security S64-2), so it clears nothing here:
-- live copies keep their entries until they leave (S75-4).
local function log_fx_total()
  local st = M._fx
  if M._fx_total_logged or st.sent + st.applied + st.dropped + st.blocked == 0 then return end
  M._fx_total_logged = true
  if M._is_host then
    log.info("[MIRROR] level total: host sent=%d removals=%d untracked=%d",
      st.sent, st.removals, st.untracked)
  else
    log.info("[MIRROR] level total: applied=%d removed=%d hit=%d dropped=%d gone=%d "
      .. "blocked_local=%d", st.applied, st.removed, st.hit, st.dropped, st.gone, st.blocked)
  end
end

-- M.init (level entry): counts, the level cap, the budget, the log lines
-- and both id maps start over.
local function clear_fx_level()
  M._proj_drop_n = 0           -- S90-1 (TASK-329): the proj budget line, per level
  M._proj_budget, M._proj_budget_ts = M.PROJ_BUDGET_BURST, nil
  M._proj_live, M._proj_live_n, M._proj_live_drop_n = {}, 0, 0   -- S329-1
  M._fx = new_fx_stats()
  M._fx_log_n = 0
  M._fx_limit_logged = {}
  M._fx_total_logged = false
  M._fx_budget = M.FX_BUDGET_BURST
  M._fx_budget_ts = nil
  M._item_tpm_budget, M._item_tpm_budget_ts = M.ITEM_TPM_BURST, nil   -- TASK-720
  M._fx_tracked = {}
  M._fx_tracked_n = 0
  M._fx_copies = {}
  M._fx_copies_n = 0
  M._flash_live = {}
  M._fx_sig, M._fx_sig_n = nil, 0   -- W23B-03
end

-- A whole combat_events batch dropped for a bad ev / seq: counted with the
-- per-event drops and logged under the same per-level cap.
local function drop_bad_batch(what)
  M._bad_events = M._bad_events + 1
  if M._bad_events <= M.BAD_EVENT_LOG_MAX then
    log.info("Dropped host combat_events batch with a bad %s (bad total=%d)", what,
      M._bad_events)
  end
end

-- The game modules the anim/proj replay uses (client: animation_start is not
-- hooked, so U's own).
local function visual_refs()
  local E = nil
  pcall(function() E = package.loaded["entity_db"] or rawget(_G, "E") end)

  local U = nil
  pcall(function() U = package.loaded["utils"] or package.loaded["all.utils"] end)

  local orig_anim_start = M._original_animation_start
  if not orig_anim_start and U then
    -- If we're on client, animation_start isn't hooked, use U directly
    orig_anim_start = U.animation_start
  end

  -- Get SU for parabola speed calculation
  local SU = nil
  pcall(function() SU = package.loaded["all.script_utils"] or require("all.script_utils") end)
  if not SU then
    pcall(function() SU = package.loaded["script_utils"] or require("script_utils") end)
  end
  return E, U, SU, orig_anim_start
end

-- Client (W23B-03): a held MIRROR copy (M.hold_fx), drawn at its host tick
-- through the same checks as one drawn on arrival.
function M.apply_held_fx(ev, store)
  local E, U = visual_refs()
  return apply_fx(ev, store, M._lockstep and M._lockstep.simulation, E, U, 1)
end

-- Client (W23B-03, TASK-715 run 20261223-201502: the KRF atomic-freeze frost
-- showed on the host only): the overlay a `sig` row's item script raises on
-- the host. The first copy of a use emits "<sig>-starts" through hump.signal
-- (game_hooks' guard skips a game with no such layer); later copies stretch
-- its end to their tick_ts + duration. M.update emits "<sig>-ends" at that
-- time, at once if tick_ts went back (restart), and forgets it with no emit
-- when the store changed (the level was left). True when it emitted.
M._fx_sig = nil        -- {name, store, from, at}; clear_fx_level clears
M._fx_sig_n = 0        -- overlays started this level
M.FX_SIG_INFO_MAX = 8  -- info lines a level (they go to the peer)

function M.fx_sig_emit(name)
  local signal = package.loaded["hump.signal"]
  if type(signal) ~= "table" or type(signal.emit) ~= "function" then return false end
  local ok, err = pcall(signal.emit, name)
  if not ok then log.debug("[MIRROR] %s failed: %s", name, tostring(err)) end
  return ok
end

function M.fx_sig_start(name, store, du)
  local ts = store.tick_ts
  if not finite_number(ts) or not finite_number(du) or du <= 0 then return false end
  local s = M._fx_sig
  if s and s.name == name and s.store == store and ts >= s.from then
    if ts + du > s.at then s.at = ts + du end
    return false
  end
  if s and s.store == store then M.fx_sig_emit(s.name .. "-ends") end
  M._fx_sig = {name = name, store = store, from = ts, at = ts + du}
  M._fx_sig_n = M._fx_sig_n + 1
  local out = M._fx_sig_n <= M.FX_SIG_INFO_MAX and log.info or log.debug
  out("[MIRROR] %s overlay starts on the client tick=%s for %.1f s (n=%d this level)",
    name, tostring(store.tick), du, M._fx_sig_n)
  return M.fx_sig_emit(name .. "-starts")
end

function M.fx_sig_tick(store)
  local s = M._fx_sig
  if s == nil then return false end
  if s.store ~= store then
    M._fx_sig = nil
    return false
  end
  local ts = store.tick_ts
  if finite_number(ts) and ts < s.at and ts >= s.from then return false end
  M._fx_sig = nil
  return M.fx_sig_emit(s.name .. "-ends")
end

-- Security N-1 (TASK-332): a host anim on an enemy copy freezes its script
-- 1 s (below), and the anim path had no gap: one forged anim a tick pinned
-- any enemy for good. An honest host sends none: its capture only takes
-- towers, heroes, soldiers and reinforcements (install_animation_hook), and
-- an enemy's casts go as ecast (31 client level lines in the rig reports,
-- rate drops 0). So an anim on an enemy plays at most once per
-- ENEMY_ANIM_GAP_S, counted from its last cast or anim (_mp_cast_ts, as
-- play_cast), and never on a copy that is dead or that the host killed.
-- The copy walks at least 1 - 1 s / 4 s = 75% of the time, as with casts.
M.ENEMY_ANIM_GAP_S = M.CAST_MIN_GAP_S
function M.enemy_anim_gate(e, store)
  local st = M._cast_stats
  -- The casts' clock (apply_cast: tick_ts + tick_length), so a cast and an
  -- anim in one batch see each other (WARDEN-206).
  local ts = (tonumber(store.tick_ts) or 0) + (tonumber(store.tick_length) or 0)
  local why = nil
  if e._mp_host_dead or e.pending_removal
      or (type(e.health) == "table" and e.health.dead) then
    st.anim_dead = st.anim_dead + 1
    why = "dead"
  elseif type(e._mp_cast_ts) == "number" and ts >= e._mp_cast_ts
      and ts - e._mp_cast_ts < M.ENEMY_ANIM_GAP_S then
    st.anim_gap = st.anim_gap + 1
    why = "gap"
  elseif not M.cast_hold_take(e, 1.0, ts) then
    -- A copy with a hold budget (r2) pays for the anim's 1 s freeze too,
    -- so casts and anims together stay within its rate.
    st.anim_gap = st.anim_gap + 1
    why = "budget"
  end
  if not why then
    e._mp_cast_ts = ts
    -- TASK-606 S606-1: its stand uses the run's one relaxed no-walk swing.
    if M.CAST_STOP_WINDOW[e.template_name] then e._mp_swing_nw = true end
    st.anim_played = st.anim_played + 1
    return true
  end
  local write = log.debug
  if not st.anim_logged then st.anim_logged, write = true, log.info end
  write("[ENEMY_ANIM] host anim on enemy id=%s %s dropped: %s (gap=%d dead=%d)",
    tostring(e.id), tostring(e.template_name):sub(1, 40), why, st.anim_gap, st.anim_dead)
  return false
end

-- TASK-497: a soldier or reinforcement copy swung its own plain attack in
-- each gap between the host's anims. The replay's 1 s freeze is shorter
-- than a melee cooldown (paladin 1 + fts(13)), and only the copy's own
-- swings write attack.ts (all/script_utils.lua:1855-1862), so its pick
-- (:2062-2085) found the cooldown spent when the freeze ended. Each host
-- anim on such a copy now restarts its melee and ranged attack timers
-- COPY_SWING_SLACK_S ahead (TOWER_SHOT_SLACK_S's reason), so the host's
-- next swing comes first. The copy still walks to and holds its slot; only
-- its own swing (visual: its damage is cleared) waits. Heroes, towers and
-- enemies are left as they were.
-- r2 (WARDEN-423): a swing of the copy's own that the anim's freeze caught
-- mid-way writes attack.ts = its start_ts when it resumes past hit_time
-- (SU:1856 melee, :1338 ranged), undoing the hold. So the hold is also kept
-- as the copy's _mp_swing_floor, and pick_before (target_sync, before each
-- resume of a PICK_HOOKS template) raises any ts below it back up: a swing
-- that writes it ends on that resume and the next pick comes on a later
-- one. The floor is the client's own now + slack, never the old ts + slack.
M.COPY_SWING_SLACK_S = 0.5
function M.raise_copy_swings(e, floor)
  local held = false
  for _, c in pairs({e.melee or false, e.ranged or false}) do
    local list = type(c) == "table" and c.attacks
    for _, a in pairs(type(list) == "table" and list or {}) do
      if type(a) == "table" then
        held = true
        if not (type(a.ts) == "number" and a.ts >= floor) then a.ts = floor end
      end
    end
  end
  return held
end
function M.hold_copy_swings(e, now)
  if e.hero or e.tower or e.enemy or type(e.soldier) ~= "table" then return end
  local floor = now + M.COPY_SWING_SLACK_S
  if M.raise_copy_swings(e, floor) then
    e._mp_swing_floor = floor
    if type(e.template_name) == "string" then M.PICK_HOOKS[e.template_name] = true end
    HR.tally_count("copy_swing_held")
  end
end

-- Client: play one host anim event (on arrival, or held to its tick).
local function apply_anim_event(ev, store, U, orig_anim_start)
  -- Force attack animation on entity and freeze its coroutine briefly
  -- so the coroutine doesn't immediately override with "idle"
  local entity = resolve_entity(ev.eid, store)
  if entity and skip_tower_anim(entity, ev) then
    log.debug("anim %s on %s skipped: build site, barrack door or sunray", tostring(ev.n),
      tostring(entity.template_name))
    entity = nil
  end
  -- A slot can still hold the client's dead soldier when the host's
  -- new one attacks (anims apply on arrival); a body never attacks.
  if entity and entity.soldier and not entity.hero
      and ((entity.health and entity.health.dead)
        or store.entities[entity.id] ~= entity) then
    log.debug("anim %s on %s skipped: dead or removed soldier", tostring(ev.n),
      tostring(entity.template_name))
    entity = nil
  end
  -- A dead hero copy plays no host animation: a form end (toViking,
  -- to_normal) may not exist under its prefix and stop its script (R73-1).
  -- A skill anim waits for it to be alive (the host's respawn cast
  -- arrives about 12 ticks before the copy respawns, TASK-081).
  if entity and entity.hero and entity.health and entity.health.dead then
    local melee = hero_melee_skill_anim(entity, ev.n)
    if melee or (hero_skill_anim(entity, ev.n) and not M.FORM_ANIMS[ev.n]) then
      defer_anim(entity, ev, melee, store)
    end
    entity = nil
  end
  local melee = entity ~= nil and hero_melee_skill_anim(entity, ev.n)
  local walking, toward = false, nil
  if entity then walking, toward = walking_to_target(entity, store, U) end
  if melee and walking then
    -- Not played over the walk and never a freeze while it walks:
    -- played when it stands in its slot (apply_deferred, TASK-081).
    defer_anim(entity, ev, true, store)
    entity = nil
  end
  if entity and M.rush_walking(entity) and hero_skill_anim(entity, ev.n)
      and not M.rush_anim(entity, ev.n) then
    -- TASK-578 r3: the host's hero casts it standing on the dash's end point
    -- (kr2 GS hero_minotaur.update: rush_end, then spin/roar/daedalus at
    -- that rally). A freeze here stopped the copy short (16426: 278 px);
    -- kept and played when it stands there, dropped if the rush ends first.
    defer_anim(entity, ev, true, store, true)
    entity = nil
  end
  if entity and not M.anim_name_ok(entity, ev.n, ev.idx) then
    M.drop_bad_anim(entity, ev.n)   -- Security H-4 (TASK-053)
    entity = nil
  end
  if entity and entity.enemy and not entity.hero and not entity.tower
      and not M.enemy_anim_gate(entity, store) then
    entity = nil   -- Security N-1 (TASK-332)
  end
  if entity and orig_anim_start then
    orig_anim_start(entity, ev.n, ev.fx, store.tick_ts, false, ev.idx)
    if entity.hero then M.form_tp_hold(entity, ev.n, store) end   -- W25A-04
    M.hold_copy_swings(entity, store.tick_ts or 0)   -- TASK-497
    local sp = M.special_name(entity, ev.n)   -- TASK-418
    if sp then M.special_count("sp_shown_" .. sp) end
    if HR.special_copy(entity) then pcall(HR.special_sound, entity, ev.n, ev.k, store) end
    if HR.dance_copy(entity) then pcall(HR.dance_step, entity, ev, store) end   -- TASK-419
    local skill = hero_skill_anim(entity, ev.n)
    if skill or melee then
      -- Held as when standing (TASK-078); its script walks on after.
      -- A newer skill anim replaces a deferred one.
      M._deferred[entity.id] = nil
      hero_anim_log(entity, ev.n, walking and toward or "no", 1, 0, store)
    end
    if walking and not skill then
      -- Let its script walk to the slot (TASK-067); a freeze left
      -- from its last target goes too.
      entity._mp_anim_freeze_until = nil
      M._freeze_walking = M._freeze_walking + 1
      if M.FREEZE_LOG_AT[M._freeze_walking] and M._freeze_log_n < M.FREEZE_LOG_MAX then
        M._freeze_log_n = M._freeze_log_n + 1
        log.info("[ANIM_FREEZE] host-spawned soldier anims so far: walking=%d "
          .. "(no freeze) frozen=%d", M._freeze_walking, M._freeze_set)
      end
    elseif attack_hold_kind(entity) then
      -- Hold only its attacks; its script runs on (TASK-140).
      local kind, now = entity.tower.type, store.tick_ts or 0
      entity._mp_attack_hold_until = now + M.ATTACK_HOLD_S
      entity.attacks.list[1].ts = now
      M.push_tower_powers(entity, ev, now, store)
      local key = "hold_" .. kind
      M._tally[key] = M._tally[key] + 1
      log.debug("[ATTACK_HOLD] %s anim %s: attacks held to %.2f", kind, tostring(ev.n),
        entity._mp_attack_hold_until)
    else
      -- Freeze coroutine for 1 second (30 frames) so animation plays fully
      local now = store.tick_ts or 0
      entity._mp_anim_freeze_until = now + 1.0
      if entity._host_spawned then M._freeze_set = M._freeze_set + 1 end
      -- A tower's attack timer restarts at the replay, as the host's script
      -- set it at its shot (all/scripts.lua:1782), plus TOWER_SHOT_SLACK_S;
      -- else a cooldown over 1 s (engineer 3, mage 1.5) is spent when the
      -- freeze ends and the client's own script shoots again at its cached
      -- target (TASK-441: 2x shoots). Not OWN_EFFECT_TOWER_TYPES.
      local list = entity.tower and type(entity.attacks) == "table" and entity.attacks.list
      if type(list) == "table" and type(list[1]) == "table"
          and not M.OWN_EFFECT_TOWER_TYPES[entity.tower.type] then
        list[1].ts = now + M.TOWER_SHOT_SLACK_S
        M.push_tower_powers(entity, ev, now, store)
        if entity.tower.type == M.STOMP_FX_TYPE then
          M.stomp_fx_queue(entity, ev, now, store)   -- TASK-524
        end
      end
    end
  end
  if ev.mx ~= nil or ev.my ~= nil then
    client_dash_start(entity ~= nil and orig_anim_start ~= nil and entity or nil, ev, store)
  end
  if entity and orig_anim_start and entity.hero and M.rush_anim(entity, ev.n) then
    M.rush_start(entity, store)   -- TASK-578
  end
end

-- Client: make one host proj event's bullet (on arrival, or held to its tick).
-- Client: a pixie bullet's hit fx from its target copy's size (TASK-304),
-- as the host's decal_pixie made it; no fx when the target or the
-- template is not here.
function M.size_hit_fx(bullet, store, tid, E)
  local b = bullet.bullet
  local t = tid ~= nil and store.entities[tid] or nil
  local size = type(t) == "table" and type(t.unit) == "table" and t.unit.size
  local name
  if type(b.hit_fx) == "string" and type(size) == "number" then
    name = b.hit_fx .. (size >= M.UNIT_SIZE_MEDIUM and "big" or "small")
  end
  if name and E:get_template(name) then
    b.hit_fx = name
    M.slot_tally("size_fx_set")
  else
    b.hit_fx = nil
    M.slot_tally("size_fx_none")
  end
end

-- Client (S503-1, TASK-503): a raw proj `tid` past CAST_MAX_HOST_ID aims
-- at an entity here only when it is a host copy (host_copy_at), so a hit's
-- mods never land on this side's own hero or units; else nil, counted.
function M.proj_target_here(store, id)
  if id == nil or not (id > M.CAST_MAX_HOST_ID) or M.host_copy_at(store, id) ~= nil then
    return id
  end
  M._tally.proj_local_tid = (M._tally.proj_local_tid or 0) + 1
  log.debug("[PROJ] tid=%s is not a host copy here, aimed at none (total=%d)", tostring(id),
    M._tally.proj_local_tid)
  return nil
end

-- Client: a loaded-bullet proj (TASK-304). True when it is done here: an
-- aim given to the copy waiting under sid:pf, a removal, or a load dropped
-- at the cap. False when a copy is to be made: a load (an older unaimed
-- copy in that slot goes), or an aim with no copy waiting (made aimed).
function M.slot_apply(ev, store, simulation)
  local key = tostring(ev.sid) .. ":" .. tostring(ev.pf)
  local c = M._slot_copies[key]
  local function drop_copy()
    M._slot_copies[key] = nil
    M._slot_copies_n = M._slot_copies_n - 1
    -- only a copy still in this store or still queued to go in (S304-1):
    -- one the game removed has pending_removal nil again
    -- (all/simulation.lua:198), and a second removal runs on_remove twice
    local live = store.entities[c.id] == c
    if not live then
      for _, p in ipairs(store.pending_inserts or {}) do
        if p == c then live = true break end
      end
    end
    if live and not c.pending_removal and simulation and simulation.store == store then
      simulation:queue_remove_entity(c)
    end
  end
  if ev.rm then
    if c then drop_copy() end
    M.slot_tally(c and "slot_removed" or "slot_rm_none")
    return true
  end
  if ev.tid == nil then
    if c then
      drop_copy()
      M.slot_tally("slot_replaced")
    elseif M._slot_copies_n >= M.SLOT_COPY_MAX then
      M.slot_tally("slot_overflow")
      return true
    end
    return false
  end
  if c and type(c.bullet) == "table" and c.bullet.target_id == nil then
    c.bullet.to = {x = ev.tx, y = ev.ty}
    c.bullet.target_id = M.proj_target_here(store, ev.tid)   -- S503-1 (TASK-503)
    if c.bullet.target_id == nil and M.PROJ_STORE_SLOTS[c.template_name] then
      c.bullet.target_id = M.PROJ_TARGET_NONE   -- S624-2: else it waits at its slot
    end
    M._slot_copies[key] = nil
    M._slot_copies_n = M._slot_copies_n - 1
    M.slot_tally("slot_aimed")
    return true
  end
  M.slot_tally("slot_aim_new")
  return false
end

-- Client: fill a loaded bullet copy's `%i` prefix with the host's slot.
function M.slot_fill(bullet, ev)
  local sp = type(bullet.render) == "table" and bullet.render.sprites
  local s1 = type(sp) == "table" and sp[1]
  if type(s1) ~= "table" or type(s1.prefix) ~= "string" or not s1.prefix:find("%i", 1, true) then
    return false
  end
  s1.prefix = string.format(s1.prefix, ev.pf)
  return true
end

local function apply_proj_event(ev, store, simulation, E, SU)
  -- Create projectile entity with exact host data
  if not E then
    log.error("proj event: E (entity_db) not available, dropping %s", tostring(ev.tmpl))
    return
  end
  M.rng_shot_seen(ev, store)   -- TASK-526
  if ev.pf ~= nil and M.slot_apply(ev, store, simulation) then return end   -- TASK-304
  -- S90-1 / S329-1 (TASK-329): a new copy needs room and budget
  if not M.proj_live_room(store) or not M.proj_budget_take(store.tick_ts) then return end
  local bullet = E:create_entity(ev.tmpl)
  if not bullet then
    log.error("proj event: failed to create entity '%s'", tostring(ev.tmpl))
    return
  end
  -- Security H-3: the host sends as proj only entities with a bullet
  -- component (capture_projectile), so anything else is dropped.
  if type(bullet.bullet) ~= "table" then
    M._bad_events = M._bad_events + 1
    if M._bad_events <= M.BAD_EVENT_LOG_MAX then
      log.info("Dropped host proj event: template is not a bullet (bad total=%d)",
        M._bad_events)
    end
    return
  end

  -- At a barrack soldier (TASK-116): this side's soldier in that slot.
  -- With none here the bullet is dropped and counted (the game's
  -- arrow insert would refuse it, all/scripts.lua:2081-2087).
  local target_id = ev.tid
  local at_slot = is_slot_event(ev)
  if at_slot then
    local s = find_slot_soldier(store, ev.bh, ev.bs)
    if not s then
      M._tally.proj_slot_missing = M._tally.proj_slot_missing + 1
      log.debug("[PROJ_SLOT] %s at h:%s:%s dropped: no live soldier in that slot",
        ev.tmpl, tostring(ev.bh), tostring(ev.bs))
      return
    end
    target_id = s.id
  else
    target_id = M.proj_target_here(store, target_id)   -- S503-1 (TASK-503)
  end
  -- Shot by a barrack soldier (TASK-494): the source is this side's
  -- soldier in that slot. With none here the bullet is dropped and counted
  -- (a decal polling its source would throw, kr3 game_scripts.lua:22050).
  local source_id, from_slot = ev.sid, ev.sh ~= nil or ev.ss ~= nil
  if from_slot then
    local s = find_slot_soldier(store, ev.sh, ev.ss)
    if not s then
      M._tally.proj_src_missing = (M._tally.proj_src_missing or 0) + 1
      log.debug("[PROJ_SRC] %s from h:%s:%s dropped: no live soldier in that slot",
        ev.tmpl, tostring(ev.sh), tostring(ev.ss))
      return
    end
    source_id = s.id
  elseif source_id ~= nil and source_id > M.CAST_MAX_HOST_ID
      and M.host_copy_at(store, source_id) == nil then
    -- N-490-3 (TASK-503): past the host id top only a host copy is the
    -- source; a mod writing to it (mod_simple_lifesteal, all/scripts.lua:
    -- 5676-5681) must never reach this side's own entity.
    source_id = nil
  end

  -- Elora's ice storm spike (TASK-100): the host's variant, flip and
  -- delay, set as her script does (kr1/game_scripts.lua:2381-2385);
  -- event_ok has checked them. A template without the sprites is dropped.
  if ev.tmpl == M.ICE_SPIKE_TEMPLATE then
    local sp = type(bullet.render) == "table" and bullet.render.sprites
    local s1, s2 = type(sp) == "table" and sp[1], type(sp) == "table" and sp[2]
    if type(s1) ~= "table" or type(s2) ~= "table" or type(s1.prefix) ~= "string"
        or type(s2.name) ~= "string" then
      M._bad_events = M._bad_events + 1
      return
    end
    bullet.spike_idx = ev.si
    s1.prefix = s1.prefix .. ev.si
    s1.flip_x = ev.fl
    s2.name = s2.name .. ev.si
    bullet.delay = ev.sdl
  elseif ev.tmpl == M.SPINE_TEMPLATE then
    -- Dracolich's spine (TASK-359): the host's digit, flip and delay, set as
    -- his script does (kr2/game_scripts.lua:16203-16205); event_ok checked them.
    local sp = type(bullet.render) == "table" and bullet.render.sprites
    local s1 = type(sp) == "table" and sp[1]
    if type(s1) ~= "table" or type(s1.prefix) ~= "string" then
      M._bad_events = M._bad_events + 1
      return
    end
    s1.prefix = s1.prefix .. ev.si
    s1.flip_x = ev.fl
    bullet.delay = ev.sdl
  end

  -- Set position
  if bullet.pos then
    bullet.pos.x = ev.bfx or ev.fx
    bullet.pos.y = ev.bfy or ev.fy
  end

  -- Set bullet flight data
  if bullet.bullet then
    bullet.bullet.from = {x = ev.bfx or ev.fx, y = ev.bfy or ev.fy}
    bullet.bullet.to = {x = ev.tx, y = ev.ty}
    bullet.bullet.target_id = target_id
    bullet.bullet.source_id = source_id
    if ev.ft then bullet.bullet.flight_time = ev.ft end
    if ev.g then bullet.bullet.g = ev.g end
    if ev.dl then bullet.bullet.level = ev.dl end
    if ev.df then bullet.bullet.damage_factor = ev.df end
    if ev.dmn then bullet.bullet.damage_min = ev.dmn end
    if ev.dmx then bullet.bullet.damage_max = ev.dmx end
    if ev.shx ~= nil then bullet.bullet.shot_index = ev.shx end
    bullet.bullet.ts = store.tick_ts
    if M.PROJ_SIZE_FX[ev.tmpl] then M.size_hit_fx(bullet, store, target_id, E) end   -- TASK-304
    if ev.pf ~= nil and M.PROJ_STORE_SLOTS[ev.tmpl] then   -- TASK-624
      bullet.bullet.source_id = nil   -- sid names its tower; the game's bolt has none
      if ev.tid == nil then bullet.bullet.store = true end   -- a load: waits at its slot
    elseif ev.pf ~= nil and not M.slot_fill(bullet, ev) then
      M.slot_tally("slot_bad_prefix")
      return
    end

    -- Compute parabolic speed from flight parameters
    if SU and SU.initial_parabola_speed and bullet.bullet.from and bullet.bullet.to
        and bullet.bullet.flight_time and bullet.bullet.g then
      bullet.bullet.speed = SU.initial_parabola_speed(
        bullet.bullet.from, bullet.bullet.to,
        bullet.bullet.flight_time, bullet.bullet.g)
    end
    -- A self-retargeting bullet (TASK-090, target_sync.BOUNCE_BULLETS):
    -- the host sends each bounce as its own proj, so the copy makes none
    -- (no finder call, game_scripts.lua:7141). Its blood line reads
    -- target.unit with no nil check (:7127), and the target is set only
    -- in the flight loop (:7096-7097): with that target not here, or a
    -- start within one step of `to` (no loop), it would throw and stay
    -- drawn (main_script runs = 1). That copy gets no blood fx.
    local ts = package.loaded["mod.hooks.target_sync"]
    if ts and ts.BOUNCE_BULLETS and ts.BOUNCE_BULLETS[ev.tmpl] then
      local b = bullet.bullet
      bullet.bounces_max = 0
      local step = (tonumber(b.min_speed) or 0) * (store.tick_length or 0)
      local dx, dy = ev.tx - (ev.bfx or ev.fx), ev.ty - (ev.bfy or ev.fy)
      if not store.entities[ev.tid] or dx * dx + dy * dy <= step * step then
        b.hit_blood_fx = nil
      end
    end
    if ev.bm ~= nil then M.apply_proj_mod(ev, bullet, E) end   -- TASK-264
    local cf = M.PROJ_COPY_FIELDS[ev.tmpl]                      -- TASK-274
    if cf then
      bullet[cf.field] = cf.fixed or ev.cn or 0
      local f = (cf.max and ev.cn == nil) and "pcopy_no_cn" or "pcopy_set"
      M._tally[f] = (M._tally[f] or 0) + 1
    end
    if M.PROJ_PAYLOADS[ev.tmpl] then M.apply_proj_payload(ev, E) end   -- TASK-276
    if M.PROJ_STR_PAYLOADS[ev.tmpl]                                    -- TASK-417
        and type(bullet.bullet.payload) == "string" then
      M.apply_proj_str_payload(ev, bullet, E)
    end
    if M.HOST_ONLY_BULLET_MODS[bullet.bullet.mod] then          -- TASK-265
      bullet.bullet.mod = nil
      M._tally.rag_own_dropped = (M._tally.rag_own_dropped or 0) + 1
    end
  end

  -- Insert via original queue_insert (bypass host_authority hook)
  bullet._mp_filtered = true   -- Skip insert_entity hook (already filtered)
  bullet._mp_approved = true   -- Skip entity_insert_filter entirely
  if not simulation or not HR.queue_host_copy(simulation, bullet) then return end
  M.proj_live_add(bullet, store)   -- S329-1 (TASK-329)
  if ev.tmpl == M.AXE_TEMPLATE then M.special_count("sp_shown_axe") end   -- TASK-418
  if ev.pf ~= nil and ev.tid == nil then   -- a load: waits here for its aim (TASK-304)
    M._slot_copies[tostring(ev.sid) .. ":" .. tostring(ev.pf)] = bullet
    M._slot_copies_n = M._slot_copies_n + 1
    M.slot_tally("slot_loaded")
  end
  if from_slot then
    M._tally.proj_src_placed = (M._tally.proj_src_placed or 0) + 1
  end
  if at_slot then
    M._tally.proj_slot_placed = M._tally.proj_slot_placed + 1
    log.debug("[PROJ_SLOT] %s at h:%s:%s placed on id=%s", ev.tmpl, tostring(ev.bh),
      tostring(ev.bs), tostring(target_id))
  end
end

--------------------------------------------------------------------------------
-- Enemy blinks (TASK-251 gap 4)
--
-- Two enemies jump along their path by a rolled number of nodes:
-- - Origins' twilight elf harasser (kr3/game_scripts.lua:9792-9817): once
--   dodge.active (set by unit_dodges when a soldier attacks it,
--   all/script_utils.lua:131-147, so client soldiers set it on the copy too),
--   dn = math.random(dodge.min_nodes, dodge.max_nodes).
-- - Frontiers' darter (kr2/game_scripts.lua:1089-1140): when hit, off
--   cooldown and far enough from the end (ready_to_blink, its own upvalues),
--   ni += math.random(blink.nodes_offset_min, blink.nodes_offset_max).
-- Host: before each resume of one of these, the roll its script would make
-- is made and pinned (min = max = dn), and put back after; a resume that
-- blinked (dodge consumed, or blink.ts = now after its first resume) sends
-- `blk` {eid, dn, k = the tick}. Client: the host's dn is kept per enemy.
-- The harasser copy's own dodge is cleared before each resume; at or after
-- the host's tick it is set, with the host's dn pinned, until its script
-- takes it (at most BLINK_WAIT_TICKS). The darter copy is held off its
-- own blinks (blink.ts = now before each resume) and released at or after
-- the host's tick, with the host's dn pinned (BL.release, TASK-262); a
-- blink it makes anyway is its own (counted unpinned).
--------------------------------------------------------------------------------

local BL = {}   -- this section's helpers (the chunk's 200-local limit)

M.BLINKS = {
  enemy_twilight_elf_harasser = {tbl = "dodge", min = "min_nodes", max = "max_nodes",
    forced = true},
  enemy_darter = {tbl = "blink", min = "nodes_offset_min", max = "nodes_offset_max"},
}
M.BLINK_WAIT_TICKS = 90       -- a kept host blink not taken by then is dropped
M.MAX_BLINK_PENDING = 256     -- enemies with a kept host blink; a new one when full: dropped
M.MAX_BLINK_NODES = 200       -- a blink's size bound (harasser -18..-10, darter 15..25)
M.BLINK_MISS_LOG_MAX = 10     -- missed and unknown blinks named at info a level
M.SOLDIER_SKIP_LOG_MAX = 10   -- skipped barrack soldier HP events named at info a level
M.BLINK_UNBLOCK_TICKS = 6     -- a due host blink not taken by then: its copy is unblocked
M.BLINK_HP_NUDGE = 1e-3       -- hp change a released darter copy sees, one resume (TASK-262)
M.MAX_BLINK_KNOWN = 1024      -- ids of listed host copies seen here a level; more: not noted

M._blink_pending = {}         -- client: [host id] = {k, dn}
M._blink_pending_n = 0

function BL.count(field, by)
  local t = M._tally
  t[field] = (t[field] or 0) + (by or 1)
end

function BL.clear()
  M._blink_pending = {}
  M._blink_pending_n = 0
end

function BL.spec(e)
  local sp = M.BLINKS[e.template_name]
  if not sp or type(e[sp.tbl]) ~= "table" then return nil end
  local t = e[sp.tbl]
  if type(t[sp.min]) ~= "number" or type(t[sp.max]) ~= "number" then return nil end
  return sp, t
end

function BL.pin(e, sp, t, dn)
  e._mp_blk_saved = e._mp_blk_saved or {t[sp.min], t[sp.max]}
  t[sp.min], t[sp.max] = dn, dn
end

-- Client: a harasser copy waiting for a blocker that hasn't arrived here
-- (SU.y_wait_for_blocker, kr3 script_utils :2804, has no dodge check) never
-- takes the host's blink (TASK-251 run 2: both misses stood still, not
-- stunned). The host's dodge unblocked its harasser at that tick
-- (U.unblock_all, kr3 game_scripts :9809). A due blink still not taken
-- BLINK_UNBLOCK_TICKS later unblocks the copy, unless it is stunned or
-- dead: the wait sees its blocker gone and the script takes the dodge.
-- Again every BLINK_UNBLOCK_TICKS while the blink is due (TASK-262 KRF L13
-- 125207: 2 darters missed `blocked` with unblocked=3; a client soldier
-- blocks the copy again and it waits once more), at most
-- BLINK_WAIT_TICKS / BLINK_UNBLOCK_TICKS a blink. Each is named at info,
-- BLINK_MISS_LOG_MAX a level (BL.known is new at level entry and restart).
function BL.unblock_late(e, store, p, now)
  if now - (p.unblock_at or p.k) < M.BLINK_UNBLOCK_TICKS then return end
  local en = e.enemy
  if type(en) ~= "table" or type(en.blockers) ~= "table" or next(en.blockers) == nil then
    return
  end
  if (type(e.health) == "table" and e.health.dead)
      or (type(e.unit) == "table" and e.unit.is_stunned) then
    return
  end
  local U = package.loaded["utils"] or package.loaded["all.utils"]
  if type(U) ~= "table" or type(U.unblock_all) ~= "function" then return end
  p.unblock_at = now
  local ok, err = pcall(U.unblock_all, store, e)
  if ok then
    BL.count("blk_unblocked")
    local kn = BL.known()
    kn.unblock_logs = (kn.unblock_logs or 0) + 1
    local out = kn.unblock_logs <= M.BLINK_MISS_LOG_MAX and log.info or log.debug
    out("[BLINK] unblocked id=%d %s for host blink at %d, now %d", e.id,
      tostring(e.template_name), p.k, now)
  else
    log.debug("[BLINK] unblock of id=%d failed: %s", e.id, tostring(err))
  end
end

-- Client, a timed blink (the darter, TASK-262): when it blinks is the
-- host's too. Its script (kr2/game_scripts.lua:1088-1096 ready_to_blink)
-- blinks on an hp change since its last check, off its own blink.ts
-- cooldown; a false check saves the hp. Batch 5 KRF L13: 13 own blinks
-- before the host's came, 2 the host never made, 4 host blinks never taken
-- (the copy's cooldown ran from its own later blink). No host blink due:
-- blink.ts = now (never off cooldown). One due: blink.ts past the cooldown
-- and hp BLINK_HP_NUDGE lower for that resume, put back after it
-- (BL.restore_hp) unless something else wrote hp. The nudge is 1x or 2x
-- BLINK_HP_NUDGE in turn (WARDEN-114): a failed check (silence, terrain,
-- path limit) saves the nudged hp, and the same nudge next resume would be
-- no change, so the host's blink was never taken. Always below the real hp.
function BL.release(e, store, t)
  local cd = type(t.cooldown) == "number" and t.cooldown or 0
  t.ts = (store.tick_ts or 0) - cd - 1
  local h = e.health
  if type(h) == "table" and not h.dead and finite_number(h.hp) then
    local hp = h.hp
    local step = e._mp_blk_step == 1 and 2 or 1
    e._mp_blk_step = step
    h.hp = hp - step * M.BLINK_HP_NUDGE
    e._mp_blk_hp = {h.hp, hp}
  end
end

function BL.restore_hp(e)
  local nh = e._mp_blk_hp
  if not nh then return end
  e._mp_blk_hp = nil
  if type(e.health) == "table" and e.health.hp == nh[1] then e.health.hp = nh[2] end
end

-- Client, a released darter (TASK-262 KRF L13 134620: copy 9504 walked with
-- the blink due and never took it): ready_to_blink (kr2 GS:1088-1096) also
-- needs enemy.can_do_magic, and a silence here (client-made totems) is not
-- the host's: its darter could cast at k, it blinked. A silenced copy can
-- cast for that one resume; put back after it (BL.restore_magic). Nothing
-- else runs between blink_before and blink_after (mods update in their own
-- system), so the silence is put back as it was.
function BL.free_magic(e)
  local en = e.enemy
  if type(en) == "table" and en.can_do_magic == false then
    en.can_do_magic = true
    e._mp_blk_magic = true
  end
end

function BL.restore_magic(e)
  if not e._mp_blk_magic then return end
  e._mp_blk_magic = nil
  if type(e.enemy) == "table" then e.enemy.can_do_magic = false end
end

-- A due blink's age. A stunned copy's script never checks its blink
-- (kr2 GS:1110-1112; TASK-262 152516 missed `stunned`): the ticks it is
-- stunned while due don't count, at most BLINK_WAIT_TICKS more (p.held).
function BL.expired(p, now)
  return p.k + (p.held or 0) < now - M.BLINK_WAIT_TICKS
end

function BL.hold_stunned(e, p, now)
  if p.k > now or p.held_tick == now then return end
  if not (type(e.unit) == "table" and e.unit.is_stunned) then return end
  p.held_tick = now
  p.held = math.min((p.held or 0) + 1, M.BLINK_WAIT_TICKS)
end

function BL.unpin(e, sp, t)
  local sv = e._mp_blk_saved
  if sv then
    t[sp.min], t[sp.max] = sv[1], sv[2]
    e._mp_blk_saved = nil
  end
end

function BL.drop(id)
  if M._blink_pending[id] ~= nil then
    M._blink_pending[id] = nil
    M._blink_pending_n = M._blink_pending_n - 1
  end
end

-- Client: ids of listed host copies this side has run (blink_before). New
-- whenever _blink_pending is (level entry, restart, level end), so no reset
-- of its own.
function BL.known()
  local kn = M._blink_known
  if not kn or kn.of ~= M._blink_pending then
    kn = {of = M._blink_pending, ids = {}, n = 0}
    M._blink_known = kn
  end
  return kn
end

-- Called by target_sync before it resumes a listed enemy.
function M.blink_before(e, store)
  if not M._mp_active then return end
  local sp, t = BL.spec(e)
  if not sp then return end
  local now = store.tick or 0
  if M._is_host then
    local due = sp.forced and t.active or not sp.forced
    if due then
      local lo, hi = t[sp.min], t[sp.max]
      e._mp_blk_dn = math.random(math.min(lo, hi), math.max(lo, hi))
      BL.pin(e, sp, t, e._mp_blk_dn)
    end
    e._mp_blk_ts = t.ts
    return
  end
  if not e._host_spawned then return end
  local kn = BL.known()
  if not kn.ids[e.id] and kn.n < M.MAX_BLINK_KNOWN then
    kn.ids[e.id] = true
    kn.n = kn.n + 1
  end
  local p = M._blink_pending[e.id]
  if p and p.early then   -- kept before this copy came (BL.keep): its range now
    p.early = nil
    if p.dn < math.min(t[sp.min], t[sp.max]) or p.dn > math.max(t[sp.min], t[sp.max]) then
      BL.drop(e.id)
      BL.count("blk_rejected")
      p = nil
    end
  end
  if p then BL.hold_stunned(e, p, now) end
  if p and BL.expired(p, now) then
    BL.drop(e.id)
    BL.count("blk_missed")
    -- Named at info, a few a level (TASK-251 run 1: 1 of 100 missed).
    local en, vis = e.enemy, e.vis
    local why = (type(e.health) == "table" and e.health.dead) and "dead"
      or (type(e.unit) == "table" and e.unit.is_stunned) and "stunned"
      or (type(en) == "table" and type(en.blockers) == "table" and next(en.blockers) ~= nil)
        and "blocked"
      or (type(vis) == "table" and vis.bans == rawget(_G, "F_ALL")) and "hidden" or "busy"
    M._blk_miss_log_n = (M._blk_miss_log_n or 0) + 1
    local out = M._blk_miss_log_n <= M.BLINK_MISS_LOG_MAX and log.info or log.debug
    out("[BLINK] missed host blink: id=%d %s host tick %d, now %d (%s) magic=%s stun=%s", e.id,
      tostring(e.template_name), p.k, now, why,
      type(en) == "table" and tostring(en.can_do_magic) or "none",
      type(e.unit) == "table" and tostring(e.unit.is_stunned) or "none")
    p = nil
  end
  if sp.forced then
    if p and p.k <= now then
      t.active = true
      BL.pin(e, sp, t, p.dn)
      BL.unblock_late(e, store, p, now)
    else
      t.active = false   -- its own dodge: never (the host's comes as blk)
    end
  elseif p and p.k <= now then
    BL.pin(e, sp, t, p.dn)
    BL.release(e, store, t)
    BL.free_magic(e)
    -- SU.y_wait_for_blocker has no blink check (kr2 game_scripts :1170);
    -- the host's blink unblocked its darter (:1119).
    BL.unblock_late(e, store, p, now)
  else
    t.ts = store.tick_ts   -- held: never its own blink (TASK-262)
  end
  e._mp_blk_ts = t.ts
end

-- Called by target_sync after it resumed a listed enemy.
function M.blink_after(e, store)
  if not M._mp_active then return end
  local sp, t = BL.spec(e)
  if not sp then return end
  local now_ts = store.tick_ts
  local blinked
  if sp.forced then
    blinked = t.ts == now_ts and e._mp_blk_ts ~= now_ts and not t.active
  else
    -- Its first resume sets blink.ts too, also the first on a new
    -- main_script.co: a re-insert of the same entity (twister drop, tunnel
    -- exit, rag doll's end) is no blink (TASK-655).
    local co = type(e.main_script) == "table" and e.main_script.co or nil
    blinked = t.ts == now_ts and e._mp_blk_ts ~= now_ts and e._mp_blk_seen
      and e._mp_blk_co == co
    e._mp_blk_seen = true
    e._mp_blk_co = co
  end
  local pinned = e._mp_blk_saved ~= nil
  BL.unpin(e, sp, t)
  BL.restore_hp(e)
  BL.restore_magic(e)
  if M._is_host then
    local dn = e._mp_blk_dn
    e._mp_blk_dn = nil
    if blinked and dn ~= nil and host_id_ok(e.id) and type(store.tick) == "number" then
      push_event({t = "blk", eid = e.id, dn = dn, k = store.tick})
      BL.count("blk_sent")
      log.debug("[BLINK] host %s id=%d dn=%d tick=%d", tostring(e.template_name), e.id, dn,
        store.tick)
    end
    return
  end
  if blinked then
    if pinned then
      BL.drop(e.id)
      BL.count("blk_applied")
    else
      BL.count("blk_unpinned")
      e._mp_blk_own_at = store.tick   -- its host blk, when it comes, is late (BL.keep)
    end
  end
end

-- Client: keep the host's newest blink for that enemy (fields checked in
-- event_ok); k inside the trust window; a full map purges stale ones, then
-- drops the new one.
function BL.keep(ev, store)
  local now = store.tick or 0
  if not k_in_window(ev.k, now) then
    BL.count("blk_rejected")
    return
  end
  -- A darter that blinked its own roll before this came: this is that blink,
  -- late (not kept, or its next blink would take it). Safe only because a
  -- darter's cooldown (4 s, 120 ticks) is longer than BLINK_WAIT_TICKS.
  local own = store.entities[ev.eid]
  if type(own) == "table" and own._mp_blk_own_at
      and now - own._mp_blk_own_at <= M.BLINK_WAIT_TICKS then
    own._mp_blk_own_at = nil
    BL.count("blk_late")
    return
  end
  -- Only for a live listed enemy here, and a dn in its own range (S251-1,
  -- S251-2: no junk ids, no blink past its own roll's ends).
  local early = false
  if type(own) ~= "table" or not own.enemy or not own._host_spawned
      or type(own.health) ~= "table" or own.health.dead then
    -- Named at info, a few a level, with the miss lines (TASK-262 run 24).
    local why = type(own) ~= "table" and "absent" or not own.enemy and "not an enemy"
      or not own._host_spawned and "not host-spawned"
      or type(own.health) ~= "table" and "no health" or "dead"
    -- A darter blinks just after its tunnel exit, and the host's exit insert
    -- of that id comes here after the blink (TASK-262 KRF L13: all named
    -- unknowns). An id this side ran a host copy under is kept for the
    -- copy that takes it; blink_before checks dn against that copy. Never
    -- in place of a kept one (a copy dead here keeps its due blink's miss).
    early = (why == "absent" or why == "dead") and BL.known().ids[ev.eid] == true
      and M._blink_pending[ev.eid] == nil
    if not early then
      BL.count("blk_unknown")
      M._blk_miss_log_n = (M._blk_miss_log_n or 0) + 1
      local out = M._blk_miss_log_n <= M.BLINK_MISS_LOG_MAX and log.info or log.debug
      out("[BLINK] unknown host blink: id=%d host tick %d, now %d (%s)", ev.eid, ev.k, now, why)
      return
    end
  end
  if not early then
    local sp, t = BL.spec(own)
    local lo = sp and math.min(t[sp.min], t[sp.max])
    local hi = sp and math.max(t[sp.min], t[sp.max])
    if not sp or ev.dn < lo or ev.dn > hi then
      BL.count("blk_rejected")
      return
    end
  end
  if M._blink_pending[ev.eid] == nil then
    if M._blink_pending_n >= M.MAX_BLINK_PENDING and M._blink_purge_tick ~= now then
      M._blink_purge_tick = now   -- once a tick
      for id, p in pairs(M._blink_pending) do
        if p.k < now - M.BLINK_WAIT_TICKS or store.entities[id] == nil then BL.drop(id) end
      end
    end
    if M._blink_pending_n >= M.MAX_BLINK_PENDING then
      BL.count("blk_overflow")
      return
    end
    M._blink_pending_n = M._blink_pending_n + 1
  else
    BL.count("blk_replaced")
  end
  M._blink_pending[ev.eid] = {k = ev.k, dn = ev.dn, early = early or nil}
  BL.count("blk_kept")
  if early then BL.count("blk_early") end
end

--------------------------------------------------------------------------------
-- Host-picked tower attacks (TASK-251 gap 5)
--
-- Origins' pixie tower (kr3/game_scripts.lua:21184-21276): off its cooldown,
-- each idle pixie rolls an attack (math.random() against the attacks'
-- chances) and a target (U.find_random_enemy), then sets the pixie decal's
-- attack_ts, target_id, attack and attack_level; the decal (:21281-21330)
-- then stuns that enemy (SU.stun_inc) for its jump and makes the attack.
-- The tower copy on the client picked its own.
-- Host: after the resume of a listed tower that picked (attacks.ts = now),
-- the pick goes as `pxp` {bh, px = the pixie (its idle offset's index), at =
-- the attack's index, lv, eid, k = the tick}. Client: its copy's own picks
-- are off (attacks.ts = now before each resume); before the resume at or
-- after k, the host's pick is set on the same pixie of its tower on that
-- holder (a pixie still busy, or not inserted yet, keeps it waiting, at most
-- PICK_WAIT_TICKS), if it passes the tower's own rules (BL.px_pick_ok), with
-- this tower's own level (never the packet's: S251-5, the pickpocket gold
-- tables have levels 0..3 only, kr3 :16746).
--------------------------------------------------------------------------------

-- Helpers are in gap 4's BL table (the chunk's 200-local limit).

M.PICK_HOOKS = {tower_pixie = true}   -- target_sync calls pick_before/after on these
M.PICK_HOOKS[M.STOMP_TEMPLATE] = true   -- TASK-524: the dwaarp copy's own attacks held

-- TASK-533: melee bosses whose copy swings only when the host's does. The
-- host's swing comes as an ecast (ENEMY_CAST_ANIMS); its melee.attacks[1]
-- is disabled on the copy, except in the resume of the host's swing tick,
-- so the copy's own swing (anim, hit fx, its wait for the anim's end) runs
-- at the host's tick. A copy that is not in its melee loop then (its blocker
-- still walking up, here) stands for the host's swing instead.
-- TASK-558 r3: the saurian king (his swing's tongue eats his blocker). A
-- stand for his swing takes its hold from CAST_HOLD_BUDGET (swing_after);
-- his own swing in his melee loop takes none (he stands blocked anyway).
M.HOST_SWING = { eb_ulgukhai = "attack", enemy_swamp_thing = "attack",   -- TASK-545
  eb_saurian_king = "attack" }
for tn in pairs(M.HOST_SWING) do M.PICK_HOOKS[tn] = true end
M.SWING_TS_EPS = 1e-6
M.SWING_OPEN_TS = -1e9   -- attack ts in the open resume: any cooldown is over

function M.swing_copy(e)
  return not M._is_host and e._host_spawned == true and M.HOST_SWING[e.template_name] ~= nil
    and type(e.melee) == "table" and type(e.melee.attacks) == "table"
    and type(e.melee.attacks[1]) == "table"
end

-- Client, before the copy's resume: its swing allowed in the host's tick only.
function M.swing_before(e, store)
  local now = tonumber(store.tick_ts) or 0
  local due, hold = e._mp_swing_due, e._mp_swing_hold
  local open = false
  if type(due) == "number" and type(hold) == "number" then
    if now - due > hold then
      e._mp_swing_due, e._mp_swing_hold = nil, nil   -- stale (its script was held)
    elseif now >= due - M.SWING_TS_EPS then
      open = true
    end
  end
  e._mp_swing_open = open or nil
  local ma = e.melee.attacks[1]
  ma.disabled = not open
  if open then ma.ts = M.SWING_OPEN_TS end   -- its own cooldown never holds the host's
end

-- Client, after it: the host's swing taken, or the copy stands for it.
function M.swing_after(e, store)
  if not e._mp_swing_open then return end
  e._mp_swing_open = nil
  local ma = e.melee.attacks[1]
  local due, hold = e._mp_swing_due, e._mp_swing_hold
  e._mp_swing_due, e._mp_swing_hold = nil, nil
  if ma.ts == store.tick_ts then
    HR.tally_count("swing_own")
    return
  end
  if e._mp_host_dead or (type(e.health) == "table" and e.health.dead) then return end
  -- TASK-558 r3: a stop's whole hold stays banked, so swing stands never cost
  -- a hammer. Swing r2: never behind the last take's clock (a cast's tick_ts +
  -- tick_length can round above the next tick's tick_ts; a clock going back
  -- refills the budget to its burst).
  local win = M.CAST_STOP_WINDOW[e.template_name]
  local ts = math.max(tonumber(store.tick_ts) or due, tonumber(e._mp_hold_ts) or -math.huge)
  -- TASK-574: the keep needs only what the budget can't refill (rate) by the
  -- soonest honest next stop, `next` s after its last window's end (u). Only
  -- for a copy that has walked a window's walk since every hold: all window
  -- holds end by u, every other ends by its take (_mp_hold_ts) + this hold.
  -- So such a stand starts no chain, and its chain with a stop stays 6.48 s.
  -- r3: after a swing stand, `swing_walk` s of walk will do; and the host's
  -- next stop starts only after this swing's anim ends (his melee loop waits
  -- for it), so the refill counts at least this hold.
  -- r4: `swing_walk` s after the window's end too (no stand chains across it).
  -- TASK-606 (option B, security/TASK-574-ss-security.md): one swing
  -- with no `swing_walk` of walk since the last hold (_mp_swing_nw) gets it
  -- too, once until the copy walks swing_walk; play_cast opens no window
  -- within swing_walk of a no-walk swing's stand end (_mp_swing_nw_end).
  local keep, b = win and win.s, M.CAST_HOLD_BUDGET[e.template_name]
  local u, last = e._mp_stop_end, e._mp_hold_ts
  local nowalk = win and win.swing_walk and type(last) == "number"
    and ts < last + hold + win.swing_walk
  if win and win.swing_walk and not nowalk then e._mp_swing_nw = nil end
  if keep and b and win.next and win.swing_walk and type(u) == "number"
      and type(last) == "number" and ts >= u + win.swing_walk
      and (not nowalk or not e._mp_swing_nw) then
    if nowalk then e._mp_swing_nw = true end
    keep = keep - b.rate * math.max(hold, u + win.next - ts)
  end
  if not M.cast_hold_take(e, hold, ts, keep) then
    HR.tally_count("swing_share")
    return
  end
  local U = package.loaded["utils"] or package.loaded["all.utils"]
  local start = M._original_animation_start or (U and U.animation_start)
  if type(start) == "function" then start(e, M.HOST_SWING[e.template_name], nil, due, false) end
  e._mp_anim_freeze_until = due + hold
  HR.tally_count("swing_stand")
  if nowalk then
    e._mp_swing_nw_end = due + hold
    log.info("[HOST_SWING] no-walk swing stood id=%s tick=%s", tostring(e.id),
      tostring(store.tick))
  end
end

-- TASK-549: enemy charges. Origins' razorboar (kr3 game_scripts :11389-11470)
-- charges only when its own finders around node ni + 10 return something
-- (`if not enemies and not soldiers then SU.delay_attack(store, a, 1)`). On
-- the client those finders return nil (target_sync), so its copy never
-- charged (no mod_razorboar_rampage_speed x2.818 for 1.2 s, no F_BLOCK ban)
-- and stood 30-60 px behind the host's (TASK-441/20261219-181315: 7 split
-- rows). Host: after a resume in which the charge started (the F_BLOCK ban
-- newly set: its script's only writer of it, :11447), `chg` {eid, k}.
-- Client: kept per host id, at most MAX_CHARGE_PER_ENEMY each and
-- MAX_CHARGE_PENDING in all, k in the trust window. Before each resume at or
-- after k the copy's cooldown is opened and its gate finder armed: the
-- find_enemies_in_range call with the gate's range returns an empty list
-- once (truthy; the script reads nothing from it), so the copy's own script
-- charges at the host's tick. Its finders in the charge stay nil, and the
-- hit mods come as host_buff. A charge not taken CHARGE_WAIT_TICKS after k
-- (the copy blocked or silenced here) is dropped as timed out; with no host
-- charge the copy walks as before.
-- TASK-559: Origins' shroom breeder (kr3 game_scripts :10159-10240) casts
-- only when its own find_enemies_in_range (a.max_range) finds boomshrooms;
-- then a.ts = tick_ts, "cast" for cast_time, eats, and stands out the anim.
-- Its copy got nil and walked on. Same route: the host's start test is its
-- attack ts newly set to tick_ts in the resume (CHARGE_TS_START; delay_attack
-- never writes tick_ts, the first resume's entry write is skipped). The
-- copy's list is empty, so it eats and spawns nothing (host deaths/spawns).
-- TASK-600: the razorboar too. A stun in its charge keeps F_BLOCK set, and the
-- resume where the stun ends ends that charge and starts the next (walk's break
-- check comes before any yield), so the ban never reads newly set; a.ts does.
M.CHARGERS = { enemy_razorboar = "trigger_range",   -- template = its gate range field
  enemy_shroom_breeder = "max_range" }
M.CHARGE_TS_START = { enemy_shroom_breeder = true, enemy_razorboar = true }
for tn in pairs(M.CHARGERS) do M.PICK_HOOKS[tn] = true end
M.CHARGE_WAIT_TICKS = 30      -- a due host charge not taken by then: dropped
M.MAX_CHARGE_PER_ENEMY = 4    -- kept charges an enemy (a trailing client, 5 s cooldown)
M.MAX_CHARGE_PENDING = 64     -- kept charges, all enemies; a new one when full: dropped
M._charge_pending = {}        -- client: [host id] = {k, ...} in arrival order
M._charge_pending_n = 0

function M.charge_attack(e)
  local ta = type(e.timed_attacks) == "table" and e.timed_attacks.list
  local a = type(ta) == "table" and ta[1]
  if type(a) == "table" and type(a.ts) == "number" and type(a.cooldown) == "number" then
    return a
  end
  return nil
end

function M.charge_banned(e)   -- on M: the main chunk is at 200 locals
  return type(e.vis) == "table" and type(e.vis.bans) == "number"
    and bit.band(e.vis.bans, rawget(_G, "F_BLOCK") or 1) ~= 0
end

-- Host: the charged state its start test reads (before and after a resume).
function M.charge_state(e, store)
  if not M.CHARGE_TS_START[e.template_name] then return M.charge_banned(e) end
  local a = M.charge_attack(e)
  return a ~= nil and a.ts == store.tick_ts
end

-- Client: the first kept charge of id removed.
function M.charge_drop_first(id)
  local list = M._charge_pending[id]
  if not list then return end
  table.remove(list, 1)   -- at most MAX_CHARGE_PER_ENEMY
  M._charge_pending_n = M._charge_pending_n - 1
  if #list == 0 then M._charge_pending[id] = nil end
end

-- Client (TASK-561): true when host charge k comes within the template's
-- a.cooldown of the copy's last applied one (host ticks; one tick of slack for
-- the host's summed tick_ts). The host's own gate (tick_ts - a.ts > cooldown)
-- keeps honest starts that far apart.
function M.charge_too_soon(e, a, k, store)
  local last = e._mp_chg_last_k
  local tl = tonumber(store.tick_length) or 0
  return last ~= nil and (k - last + 1) * tl < a.cooldown
end

-- Host and client, before a listed enemy's resume.
function M.charge_before(e, store)
  if M._is_host then
    e._mp_chg_was = M.charge_state(e, store)
    -- its script's entry sets a.ts = tick_ts: never a start (TASK-559), also
    -- the entry on a new main_script.co (a re-insert: twister drop, rag doll's
    -- end; TASK-655, as blink_after)
    local co = type(e.main_script) == "table" and e.main_script.co or nil
    if M.CHARGE_TS_START[e.template_name]
        and (not e._mp_chg_ran or e._mp_chg_co ~= co) then
      e._mp_chg_was = nil
    end
    e._mp_chg_co = co
    return
  end
  e._mp_chg_armed = nil
  local list = M._charge_pending[e.id]
  local now = store.tick
  while list and type(now) == "number" and now - list[1] > M.CHARGE_WAIT_TICKS do
    M.charge_drop_first(e.id)
    BL.count("chg_timed_out")
    list = M._charge_pending[e.id]
  end
  local a = M.charge_attack(e)
  -- TASK-561: a stun opens a razorboar's hold (its charge loop takes a.duration
  -- off a.ts per stunned tick, kr3 game_scripts :11488-11494; the breeder's
  -- stun leaves a.ts alone, S561-1)
  if e.template_name == "enemy_razorboar" and type(e.unit) == "table"
      and e.unit.is_stunned then
    e._mp_chg_last_k = nil
  end
  while list and a and type(now) == "number" and now >= list[1]
      and M.charge_too_soon(e, a, list[1], store) do
    M.charge_drop_first(e.id)   -- at most MAX_CHARGE_PER_ENEMY
    BL.count("chg_rearm_refused")
    list = M._charge_pending[e.id]
  end
  if not list or type(now) ~= "number" or now < list[1] or not a then return end
  a.ts = store.tick_ts - a.cooldown - 1   -- its own cooldown never holds the host's
  e._mp_chg_armed = true
end

-- Client (target_sync's find_enemies_in_range): true once when an armed
-- copy's gate call (max_range = the gate's range) is the one that runs.
function M.charge_take(e, max_range)
  local field = M.CHARGERS[e.template_name]
  local a = field and M.charge_attack(e)
  if not e._mp_chg_armed or not a or max_range ~= a[field] then return false end
  e._mp_chg_armed = nil
  e._mp_chg_took = true
  return true
end

-- Host and client, after the resume.
function M.charge_after(e, store)
  if M._is_host then
    e._mp_chg_ran = true
    local started = e._mp_chg_was == false and M.charge_state(e, store)
    if started and host_id_ok(e.id) and type(store.tick) == "number" then
      push_event({t = "chg", eid = e.id, k = store.tick})
      BL.count("chg_sent")
      log.debug("[CHARGE] host %s id=%d tick=%d", tostring(e.template_name), e.id, store.tick)
    end
    return
  end
  if e._mp_chg_took then
    e._mp_chg_took = nil
    local list = M._charge_pending[e.id]
    e._mp_chg_last_k = list and list[1]   -- TASK-561: the applied host k
    M.charge_drop_first(e.id)
    BL.count("chg_applied")
    if e.template_name == "enemy_shroom_breeder" then BL.count("chg_brd_applied") end
  end
end

-- Client: keep a host charge (fields checked in event_ok) for a live listed
-- host copy here, or one still in store.pending_inserts.
function M.charge_keep(ev, store)
  local now = store.tick or 0
  if not k_in_window(ev.k, now) then
    BL.count("chg_rejected")
    return
  end
  local e = store.entities[ev.eid]
  if type(e) ~= "table" or not e._host_spawned then e = M.pending_copy(store, ev.eid) end
  if type(e) ~= "table" or not M.CHARGERS[e.template_name]
      or type(e.health) ~= "table" or e.health.dead then
    BL.count("chg_unknown")
    return
  end
  local list = M._charge_pending[ev.eid]
  if M._charge_pending_n >= M.MAX_CHARGE_PENDING and M._charge_purge_tick ~= now then
    M._charge_purge_tick = now   -- once a tick
    for id, l in pairs(M._charge_pending) do
      while M._charge_pending[id] and l[1] < now - M.CHARGE_WAIT_TICKS do
        M.charge_drop_first(id)
      end
    end
    list = M._charge_pending[ev.eid]
  end
  if M._charge_pending_n >= M.MAX_CHARGE_PENDING
      or (list and #list >= M.MAX_CHARGE_PER_ENEMY) then
    BL.count("chg_overflow")
    return
  end
  if not list then
    list = {}
    M._charge_pending[ev.eid] = list
  end
  list[#list + 1] = ev.k
  M._charge_pending_n = M._charge_pending_n + 1
  BL.count("chg_kept")
  if e.template_name == "enemy_shroom_breeder" then BL.count("chg_brd_kept") end
end

M.PICK_WAIT_TICKS = 90          -- a kept host pick not set by then is dropped
M.MAX_PIXIE_PICKS = 256         -- kept host picks, all towers; a new one when full: dropped
M.MAX_PIXIE_SLOT = 8            -- pixie and attack index bound (3 pixies, 5 attacks)
M.MAX_PIXIE_PER_HOLDER = 6      -- kept host picks a holder; more: the oldest is dropped
-- The host's target may stand out of range here: enemy copies are never moved
-- to the host's spot (settled), and batch 5 saw them 226-401 px from the
-- tower (TASK-262). The host's pick is applied out to PICK_RANGE_CAP x the
-- tower's range (3 x 190 = 570 px) and counted as far; past that it is
-- rejected (range). A host could kill any enemy anyway.
M.PICK_RANGE_CAP = 3
M.PICK_REJECT_LOG_MAX = 10      -- rejected host picks named at info a level
M.OWN_PICK_ANIMS = {decal_pixie = true}   -- host anims not sent: the copy plays its own

M._pixie_picks = {}             -- client: [holder] = {pick, ...} in arrival order
M._pixie_pick_n = 0

-- Host: tower e's pixie decals by idle-offset index (:21194-21197),
-- inserted or still pending insert (a pixie spawned by the resume that gives
-- it its pick), from one scan.
function BL.px_pixies(e, store)
  local pc = type(e.powers) == "table" and e.powers.cream or nil
  local offs = type(pc) == "table" and type(pc.idle_offsets) == "table" and pc.idle_offsets
    or {}
  local by_off, map = {}, {}
  for i, o in ipairs(offs) do by_off[o] = i end
  for _, p in pairs(store.entities) do
    local i = p.owner == e and not p.pending_removal and by_off[p.idle_pos]
    if i then map[i] = p end
  end
  if type(store.pending_inserts) == "table" then
    for _, p in ipairs(store.pending_inserts) do
      local i = type(p) == "table" and p.owner == e and by_off[p.idle_pos]
      if i and not map[i] then map[i] = p end
    end
  end
  return map, offs
end

function BL.px_host_after(e, store)
  local a = e.attacks
  if a.ts ~= store.tick_ts or e._mp_px_ts == a.ts or type(e.tower) ~= "table"
      or not holder_ok(e.tower.holder_id) or type(store.tick) ~= "number" then
    return
  end
  local map = BL.px_pixies(e, store)
  for px, p in pairs(map) do
    if p.attack_ts == store.tick_ts and p.target_id ~= nil then
      local at
      for i, x in ipairs(a.list) do if x == p.attack then at = i end end
      if at and host_id_ok(p.target_id) and host_id_ok(p.id) then
        push_event({t = "pxp", bh = e.tower.holder_id, px = px, at = at, pd = p.id,
          eid = p.target_id, k = store.tick})
        BL.count("pxp_sent")
        log.debug("[PIXIE] host pick h:%s pixie %d attack %d on id=%d tick=%d",
          tostring(e.tower.holder_id), px, at, p.target_id, store.tick)
      end
    end
  end
end

-- Client: the host's pick passes the tower's own rules (S251-6,
-- kr3/game_scripts.lua:21236-21262): an unlocked attack, a target within
-- PICK_RANGE_CAP x range, not an excluded template, a gold bag for
-- pickpocket, and the tower, pixie and enemy cooldowns counted on the
-- host's ticks of its earlier picks. Returns true, or false and the rule
-- that failed. Range and vis flags are the copy's, which drift (TASK-262:
-- a copy not blocked where the host's is walks on, and a bandersnatch copy
-- still rolling bans F_STUN, kr3 game_templates :11513-11515): a target out
-- of range (within the cap) or banned by vis is the host's call, applied
-- and counted (far, vis drift). The gold bag is checked for its shape only:
-- the copy's own pickpocket steal is undone (BL.pp_insert), so the copy's
-- bag stays at its spawn value, not the host's.
function BL.px_pick_ok(e, store, pk, attack, target)
  local a = e.attacks
  -- On the tick a total upgrade lands the host's resume sets the chances
  -- before it picks (kr3 :21218-21224); this runs before the copy's does.
  local pt, chance = type(e.powers) == "table" and e.powers.total or nil, attack.chance
  if type(pt) == "table" and pt.changed and type(pt.chances) == "table"
      and type(pt.chances[pk.at]) == "table" then
    chance = pt.chances[pk.at][pt.level]
  end
  if type(chance) ~= "number" or chance <= 0 then return false, "chance" end
  local tp, ep = target.pos, e.pos
  if type(tp) ~= "table" or type(ep) ~= "table" or type(a.range) ~= "number" then
    return false, "range"
  end
  local dx, dy = (tp.x - ep.x) / a.range, (tp.y - ep.y) / (a.range * 0.7)   -- is_inside_ellipse
  local d2 = dx * dx + dy * dy
  if not (d2 <= M.PICK_RANGE_CAP * M.PICK_RANGE_CAP) then return false, "range" end
  local vis = target.vis
  local far = d2 > 1
  -- S262-1: a boss the attack bans is refused (vis.flags F_BOSS is the
  -- template's, it never drifts). F_FLYING does: KRO enemy_mantaray sets and
  -- clears it in its script (kr3 game_scripts :11226, :11362), so it counts
  -- as drift with the target's vis.bans (the batch-5 bandersnatch).
  local hard_bans = bit.band(attack.vis_bans or 0, rawget(_G, "F_BOSS") or 32)
  if type(vis) == "table" and bit.band(vis.flags or 0, hard_bans) ~= 0 then
    return false, "vis"
  end
  local vis_drift = type(vis) ~= "table" or bit.band(vis.flags or 0, attack.vis_bans or 0) ~= 0
    or bit.band(vis.bans or 0, attack.vis_flags or 0) ~= 0
  for _, tn in ipairs(type(a.excluded_templates) == "table" and a.excluded_templates or {}) do
    if tn == target.template_name then return false, "excluded" end
  end
  if attack.check_gold_bag and type(target.enemy.gold_bag) ~= "number" then
    return false, "gold"
  end
  local last = e._mp_px_last or {px = {}, enemy = {}}
  e._mp_px_last = last
  local tl = store.tick_length or 0
  local function since(k0, cd)   -- host ticks since its pick k0, against cooldown cd
    return k0 == nil or type(cd) ~= "number" or (pk.k - k0) * tl > cd - tl / 2
  end
  if not since(last.tower, a.cooldown) or not since(last.px[pk.px], a.pixie_cooldown)
      or not since(last.enemy[pk.eid], a.enemy_cooldown) then
    return false, "cooldown"
  end
  last.tower, last.px[pk.px], last.enemy[pk.eid] = pk.k, pk.k, pk.k
  if far then BL.count("pxp_far") end
  if vis_drift then BL.count("pxp_vis_drift") end
  return true
end

-- Client: set the kept picks due by now on tower e's pixies. The client's
-- pixies are the host's decals, host spawns under the host's ids (its own
-- tower copy's are blocked as summons, host_authority), with no owner or
-- idle offset: found by the pick's `pd` and given both here (the decal
-- needs them to jump back, kr3 :21324-21326). A busy pixie, or one not
-- spawned here yet, keeps its pick waiting (dropped after PICK_WAIT_TICKS).
-- The level is this tower's own (S251-5).
function BL.px_client_apply(e, store)
  local list = M._pixie_picks[e.tower.holder_id]
  if not list then return end
  local now = store.tick or 0
  local keep = {}
  local pc = type(e.powers) == "table" and e.powers.cream or nil
  local offs = type(pc) == "table" and type(pc.idle_offsets) == "table" and pc.idle_offsets
    or {}
  local pt = type(e.powers) == "table" and e.powers.total or nil
  local lv = type(pt) == "table" and pt.level or nil
  for _, pk in ipairs(list) do
    local done = true
    if pk.k > now then
      done = false
    else
      local p = store.entities[pk.pd]
      if p ~= nil and (p.template_name ~= "decal_pixie" or not p._host_spawned
          or (p.owner ~= nil and p.owner ~= e)) then
        p = false   -- not this tower's pixie
      end
      local target = store.entities[pk.eid]
      local attack = e.attacks.list[pk.at]
      local waiting = pk.k >= now - M.PICK_WAIT_TICKS
      if not attack or offs[pk.px] == nil or type(lv) ~= "number" or p == false then
        BL.count("pxp_no_pixie")
      elseif not p or p.pending_removal or p.target_id ~= nil then
        if waiting then
          done = false
        else
          BL.count(p and "pxp_busy" or "pxp_no_pixie")
        end
      elseif type(target) ~= "table" or not target.enemy or not target._host_spawned
          or type(target.health) ~= "table" or target.health.dead then
        BL.count("pxp_gone")
      else
        local ok, why = BL.px_pick_ok(e, store, pk, attack, target)
        if not ok then
          BL.count("pxp_rejected")
          BL.count("pxp_rej_" .. why)
          M._px_rej_log_n = (M._px_rej_log_n or 0) + 1
          local out = M._px_rej_log_n <= M.PICK_REJECT_LOG_MAX and log.info or log.debug
          local tp = type(target.pos) == "table" and target.pos or {}
          local ep = type(e.pos) == "table" and e.pos or {}
          local dx, dy = (tp.x or 0) - (ep.x or 0), (tp.y or 0) - (ep.y or 0)
          out("[PIXIE] rejected host pick (%s): h:%s pixie %d attack %d on id=%d %s at "
            .. "%.0f px, host tick %d, now %d", why, tostring(e.tower.holder_id), pk.px, pk.at,
            pk.eid, tostring(target.template_name), math.sqrt(dx * dx + dy * dy), pk.k, now)
        else
          p.owner = e
          p.idle_pos = offs[pk.px]
          p.attack_ts = store.tick_ts
          p.target_id = pk.eid
          p.attack = attack
          p.attack_level = lv
          BL.count("pxp_applied")
          BL.count(pk.k == now and "pxp_on_time" or "pxp_late")
        end
      end
    end
    if done then
      M._pixie_pick_n = M._pixie_pick_n - 1
    else
      keep[#keep + 1] = pk
    end
  end
  M._pixie_picks[e.tower.holder_id] = #keep > 0 and keep or nil
end

-- Towers picked by enemies (TASK-251 gap 5c): Origins' twilight evoker
-- spellwrack (kr3/game_scripts.lua:10898-10925), Mactans' tower block
-- (:11726-11735) and the spider boss's tower shot and tower block
-- (:13180-13192, :13324-13336) each pick with table.random over a
-- table.filter of store.entities (lib/klua/table.lua:241: math.random(1, #t),
-- over a list in pairs order), so the copy picked another tower. While one
-- of these runs its script (between pick_before and pick_after), a
-- table.random over towers is the host's: the host notes each pick's
-- holder and sends them as `tpk` {eid, hs = {holder, ...}, k, lp = the
-- template of a level picker, else none}; the client
-- returns its own tower on each holder in turn. A pick the client reaches
-- before the host's arrives waits in its script (a yield, at most
-- PICK_WAIT_TICKS resumes), then is its own (counted own), as are its next
-- picks for PICK_WAIT_TICKS without a wait. A host pick the
-- client never reaches is dropped PICK_WAIT_TICKS after its k.
-- The scourger's banshee (TASK-417, kr3 enemy_twilight_scourger_banshee
-- .update) picks towers[1] of a table.filter of store.entities (pairs order),
-- flies to it, blocks it with mod_twilight_scourger_banshee and dies. Its
-- copy picked its own tower, and its own block went in beside the host's
-- host_buff (TASK-337 L10: host 29, client 39). It is a FILTER_PICKERS
-- entry: during its resume a table.filter over store.entities is the
-- host's pick. Host: the first tower of the result is noted and sent as tpk.
-- Client: the result is this side's tower on the host's holder once the
-- host's tick is reached, else empty (no pick of its own; it stays on its
-- path); its own block is dropped (_mp_own_mods_off), the host's comes as
-- host_buff.
M.TOWER_PICKERS = {enemy_twilight_evoker = true, enemy_mactans = true, eb_spider = true,
  enemy_twilight_scourger_banshee = true}
M.FILTER_PICKERS = {enemy_twilight_scourger_banshee = true}
-- Pickers whose script takes no tower (TASK-262 KRO L15 123359: the
-- evoker's copy cast on its own clock, own=26 `host past`, client silences
-- 25 to the host's 16). The evoker's spellwrack on a nil pick delays itself
-- 1 s (kr3 game_scripts :10904-10907, SU.delay_attack) and tries again, so
-- with no host pick its copy gets nil and casts only on the host's pick.
M.NO_OWN_PICKERS = {enemy_twilight_evoker = true}
for tn in pairs(M.TOWER_PICKERS) do M.PICK_HOOKS[tn] = true end
M.MAX_TPK_PICKS = 8             -- holders in one tpk (the spider blocks up to 4 a round)
M.MAX_TPK_PER_ENEMY = 4         -- kept tpk an enemy; more: the oldest is dropped
M.MAX_TPK_KEPT = 256            -- kept tpk, all enemies; a new one when full: dropped
M.TPK_SEEN_SLACK = 6            -- host ticks past a wait's start with no tpk: none is coming
M.TPK_LOG_MAX = 10              -- client own and stale picks named at info a level (TASK-262)
-- Pickers the level places, not host spawns (TASK-262: Mactans is a
-- decal_scripted, kr3 game_templates :12844, one a level, no health). Their
-- tpk names the template (`lp`); the client's picker is its one live entity
-- of that template, not the host's id.
M.LEVEL_PICKERS = {enemy_mactans = true}

M._tower_picks = {}             -- client: [host id] = {{k, hs, i}, ...} in arrival order
M._tower_pick_n = 0
M._pick_entity = nil            -- the listed entity whose script runs now

-- Client: the writer for a [TOWER_PICK] own/stale line: info for the first
-- TPK_LOG_MAX a level, then debug. The count is new whenever _tower_picks is
-- (level entry, restart, level end).
function BL.tpk_out()
  if M._tpk_log_of ~= M._tower_picks then M._tpk_log_of, M._tpk_log_n = M._tower_picks, 0 end
  M._tpk_log_n = M._tpk_log_n + 1
  return M._tpk_log_n <= M.TPK_LOG_MAX and log.info or log.debug
end

-- Client (W22B-02, TASK-262): a kept pick's towers no pick has used yet.
-- Each drop counts them in tpk_dropped_towers, so the level-end line adds up:
-- towers = applied (fallback included) + missing + dropped + left.
function M.tpk_left(p)
  return type(p) == "table" and type(p.hs) == "table" and math.max(0, #p.hs - p.i + 1) or 0
end

-- Client: the towers every kept pick has left. Level entry and reset() clear
-- the kept picks first (their towers count as dropped then); the line's
-- `left` is this at a victory, defeat or restart.
-- With a store, also the part of them whose picker is dead or gone here
-- (W25A-04: the boss or an evoker died before its copy reached the pick).
function M.tpk_count_left(store)
  local left, gone = 0, 0
  local ents = type(store) == "table" and type(store.entities) == "table" and store.entities
  for id, list in pairs(M._tower_picks) do
    local n = 0
    for _, p in ipairs(list) do n = n + M.tpk_left(p) end
    left = left + n
    local e = ents and ents[id]
    if ents and (type(e) ~= "table" or e.pending_removal
        or (type(e.health) == "table" and e.health.dead)) then
      gone = gone + n
    end
  end
  return left, gone
end

-- Client: drop an enemy's kept picks older than the wait.
function BL.tpk_drop_stale(id, now)
  local list = M._tower_picks[id]
  while list and list[1] and list[1].k < now - M.PICK_WAIT_TICKS do
    BL.tpk_out()("[TOWER_PICK] stale host pick: id=%d host tick %d, now %d (%d tower(s), "
      .. "%d used)", id, list[1].k, now, #list[1].hs, list[1].i - 1)
    BL.count("tpk_dropped_towers", M.tpk_left(list[1]))
    table.remove(list, 1)   -- at most MAX_TPK_PER_ENEMY
    M._tower_pick_n = M._tower_pick_n - 1
    BL.count("tpk_stale")
  end
  if list and #list == 0 then M._tower_picks[id] = nil end
end

-- Client: the next host holder for enemy e's pick, or nil.
function BL.tpk_next(e, now)
  BL.tpk_drop_stale(e.id, now)
  local list = M._tower_picks[e.id]
  local head = list and list[1]
  if not head then return nil end
  local h = head.hs[head.i]
  head.i = head.i + 1
  if head.i > #head.hs then
    table.remove(list, 1)
    M._tower_pick_n = M._tower_pick_n - 1
    if #list == 0 then M._tower_picks[e.id] = nil end
  end
  return h
end

-- table.random while a listed entity's script runs (installed by
-- install_tower_pick_hook; every other call is the game's).
function BL.tpk_random(t)
  local orig = table._mp_original_random
  local e = M._pick_entity
  if not e or type(t) ~= "table" or #t < 1 or type(t[1]) ~= "table"
      or type(t[1].tower) ~= "table" then
    return orig(t)
  end
  if M._is_host then
    local r, i = orig(t)
    local hs = e._mp_tpk_hs
    if hs and #hs < M.MAX_TPK_PICKS and holder_ok(r.tower.holder_id) then
      hs[#hs + 1] = r.tower.holder_id
    end
    return r, i
  end
  local store = M._lockstep and M._lockstep.store
  local now = store and store.tick or 0
  local h = BL.tpk_next(e, now)
  local waited = 0
  local co, is_main = coroutine.running()   -- only a script's coroutine can wait
  -- After a wait that timed out, its next picks (the spider's next tower)
  -- don't wait again for PICK_WAIT_TICKS.
  local can_wait = co ~= nil and not is_main and (e._mp_tpk_nowait_until or -1) < now
  -- Once the host's trusted tick is past this pick's tick (plus a net tick:
  -- host_spawns and corrections can move it a batch ahead of the tpk), the
  -- host made no pick here (S251-8, review round 2 item 3).
  local start = now
  local function host_past()
    return M._host_seen ~= nil and M._host_seen >= start + M.TPK_SEEN_SLACK
  end
  while h == nil and waited < M.PICK_WAIT_TICKS and can_wait and not host_past() do
    if waited == 0 then BL.count("tpk_waited") end
    waited = waited + 1
    coroutine.yield()
    store = M._lockstep and M._lockstep.store
    now = store and store.tick or now
    h = BL.tpk_next(e, now)
  end
  if waited > 0 then
    BL.count("tpk_wait_ticks", waited)
    log.debug("[TOWER_PICK] client %s id=%s waited %d tick(s), %s", tostring(e.template_name),
      tostring(e.id), waited, h ~= nil and "host pick" or "none")
  end
  if h == nil then
    if waited >= M.PICK_WAIT_TICKS then
      e._mp_tpk_nowait_until = now + M.PICK_WAIT_TICKS
    elseif waited > 0 then
      e._mp_tpk_nowait_until = now   -- the host made none: this resume's next picks too
    end
    if M.NO_OWN_PICKERS[e.template_name] then
      BL.count("tpk_none")   -- no cast now; its retry takes the host's pick
      return nil
    end
    BL.count("tpk_own")
    -- Which wait exit made it its own (TASK-262 KRO L15: own=32 waited=0).
    BL.tpk_out()("[TOWER_PICK] client own pick: %s id=%s tick %d, waited %d, host seen %s (%s)",
      tostring(e.template_name), tostring(e.id), now, waited, tostring(M._host_seen),
      not can_wait and "no wait" or host_past() and "host past" or "timed out")
    return orig(t)
  end
  for i, x in ipairs(t) do
    if type(x) == "table" and type(x.tower) == "table" and x.tower.holder_id == h then
      BL.count("tpk_applied")
      return x, i
    end
  end
  -- TASK-262 KRO L15 (TASK-720/20261223-110501, missing=20): the host's
  -- holder has a live tower here that this side's filter left out (blocked
  -- or the copy's spot differ for a while). The host's pick is the one: its
  -- tower, with an index no list holds, so the caller's table.remove(t, i)
  -- (the spider block, kr3 GS:13330-13333) takes nothing out.
  local hx = store and BL.holder_map(store)[h]
  if M.tpk_fallback_ok(hx) then
    if M.tpk_host_blocked(store, hx, e) then
      -- W25A-04: the host's block of this very pick landed first (host_buff
      -- at its k; this copy's round came later), so the filter left it out.
      BL.count("tpk_applied")
      BL.count("tpk_host_blocked")
      log.debug("[TOWER_PICK] client host-blocked holder=%s: %s id=%s tick %d", tostring(h),
        tostring(e.template_name), tostring(e.id), now)
    else
      BL.count("tpk_fallback")
      BL.tpk_out()("[TOWER_PICK] client fallback holder=%s: %s id=%s tick %d, %s (%s) not "
        .. "among %d candidates [%s]", tostring(h), tostring(e.template_name), tostring(e.id),
        now, tostring(hx.template_name), M.tpk_state(hx), #t, M.tpk_cands(t))
    end
    return hx, #t + 1
  end
  BL.count("tpk_missing")
  -- TASK-262 KRO L15 (missing=7, no line): why the host's holder isn't a candidate.
  BL.tpk_out()("[TOWER_PICK] client missing: %s id=%s tick %d holder %s is %s (%s), "
    .. "%d candidates [%s]", tostring(e.template_name), tostring(e.id), now, tostring(h),
    hx == nil and "no tower" or tostring(hx.template_name), M.tpk_state(hx), #t,
    M.tpk_cands(t))
  return orig(t)
end

M.TPK_CAND_LOG_MAX = 12   -- candidate holders named in one fallback/missing line

-- Client: a tower on the host's holder the pick may take though this side's
-- filter left it out: a built tower (not a plot, kr3 GT:2718-2720), not
-- being removed, that takes modifiers (every picker's filter needs it).
function M.tpk_fallback_ok(x)
  return type(x) == "table" and type(x.tower) == "table" and not x.tower_holder
    and not x.pending_removal and x.tower.can_be_mod and true or false
end

-- Client (W25A-04, TASK-262 KRO L15, TASK-720/20261223-201508: fallback=8,
-- e.g. host buff on holder 12 at k=45544, the copy's pick at 45599 found it
-- blocked): true when tower x is blocked by a host_buff modifier
-- (command_exec queue_host_modifier: _mp_approved) whose source is picker e,
-- the host's block of this same pick (host_authority sends source_id, a host
-- id, which is e's id here for a host-spawned picker).
function M.tpk_host_blocked(store, x, e)
  if type(x) ~= "table" or type(x.tower) ~= "table" or not x.tower.blocked
      or type(e) ~= "table" or e.id == nil or type(store) ~= "table"
      or type(store.entities) ~= "table" then
    return false
  end
  for _, m in pairs(store.entities) do
    local md = type(m) == "table" and m._mp_approved and m.modifier
    if type(md) == "table" and md.target_id == x.id and md.source_id == e.id
        and not m.pending_removal then
      return true
    end
  end
  return false
end

-- A [TOWER_PICK] line's state of the tower on the host's holder.
function M.tpk_state(x)
  if type(x) ~= "table" or type(x.tower) ~= "table" then return "none" end
  return string.format("blocked=%s can_be_mod=%s plot=%s removing=%s",
    tostring(x.tower.blocked and true or false), tostring(x.tower.can_be_mod and true or false),
    tostring(x.tower_holder ~= nil), tostring(x.pending_removal and true or false))
end

-- A [TOWER_PICK] line's candidate holders, first TPK_CAND_LOG_MAX.
function M.tpk_cands(t)
  local out = {}
  for i = 1, math.min(#t, M.TPK_CAND_LOG_MAX) do
    local x = t[i]
    out[i] = type(x) == "table" and type(x.tower) == "table" and tostring(x.tower.holder_id)
      or "?"
  end
  if #t > M.TPK_CAND_LOG_MAX then out[#out + 1] = "..." end
  return table.concat(out, ",")
end

-- table.filter while a FILTER_PICKERS entity's script runs (TASK-417),
-- until its one pick; every other call is the game's.
function BL.tpk_filter(t, f)
  local orig = table._mp_original_filter
  local e = M._pick_entity
  local store = M._lockstep and M._lockstep.store
  if not e or not M.FILTER_PICKERS[e.template_name] or e._mp_fpk_done
      or type(store) ~= "table" or t ~= store.entities then
    return orig(t, f)
  end
  if M._is_host then
    local r = orig(t, f)
    local x = type(r) == "table" and r[1] or nil
    local hs = e._mp_tpk_hs
    if type(x) == "table" and type(x.tower) == "table" and hs and #hs < M.MAX_TPK_PICKS
        and holder_ok(x.tower.holder_id) then
      hs[#hs + 1] = x.tower.holder_id
      e._mp_fpk_done = true
    end
    return r
  end
  local now = store.tick or 0
  BL.tpk_drop_stale(e.id, now)
  local list = M._tower_picks[e.id]
  if not list or not list[1] or list[1].k > now then return {} end   -- none due: no pick
  local h = BL.tpk_next(e, now)
  local x = h ~= nil and BL.holder_map(store)[h] or nil
  if type(x) == "table" and not x.tower_holder then
    e._mp_fpk_done = true
    BL.count("tpk_applied")
    return {x}
  end
  BL.count("tpk_missing")
  BL.tpk_out()("[TOWER_PICK] client missing: %s id=%s tick %d holder %s is %s (filter)",
    tostring(e.template_name), tostring(e.id), now, tostring(h),
    x == nil and "no tower" or tostring(x.template_name))
  return {}
end

function BL.install_tower_pick_hook()
  if type(table.filter) == "function" and not table._mp_original_filter then   -- TASK-417
    table._mp_original_filter = table.filter
    table.filter = BL.tpk_filter
  end
  if type(table.random) ~= "function" or table._mp_original_random then return end
  table._mp_original_random = table.random
  table.random = BL.tpk_random
end

function BL.remove_tower_pick_hook()
  if table._mp_original_filter then
    table.filter = table._mp_original_filter
    table._mp_original_filter = nil
  end
  if table._mp_original_random then
    table.random = table._mp_original_random
    table._mp_original_random = nil
  end
  M._pick_entity = nil
end

function BL.tpk_before(e)
  M._pick_entity = e
  if M._is_host then
    e._mp_tpk_hs = {}
  elseif M.FILTER_PICKERS[e.template_name] then
    e._mp_own_mods_off = true   -- its own block: dropped (host_authority fx_copy_modifier)
  end
end

function BL.tpk_after(e, store)
  M._pick_entity = nil
  if not M._is_host then
    -- A tpk this resume used only part of (its block loop ended sooner):
    -- the rest is not a later pick's (review round 2 item 4).
    local list = M._tower_picks[e.id]
    if list and list[1] and list[1].i > 1 then
      BL.count("tpk_dropped_towers", M.tpk_left(list[1]))
      table.remove(list, 1)
      M._tower_pick_n = M._tower_pick_n - 1
      if #list == 0 then M._tower_picks[e.id] = nil end
      BL.count("tpk_unused")
    end
    return
  end
  local hs = e._mp_tpk_hs
  e._mp_tpk_hs = nil
  if hs and #hs > 0 and host_id_ok(e.id) and type(store.tick) == "number" then
    push_event({t = "tpk", eid = e.id, hs = hs, k = store.tick,
      lp = M.LEVEL_PICKERS[e.template_name] and e.template_name or nil})
    BL.count("tpk_sent")
    BL.count("tpk_sent_towers", #hs)
    log.debug("[TOWER_PICK] host %s id=%d picked %d tower(s) tick=%d",
      tostring(e.template_name), e.id, #hs, store.tick)
  end
end

-- Client: a level picker by template: this side's one entity of it (not
-- pending removal), or nil when there is none or more than one. One scan a
-- tick per template (a burst of tpk scans store.entities once).
function BL.level_picker(tn, store)
  local c = M._lp_cache
  if not c or c.tick ~= store.tick or c.store ~= store then
    c = {tick = store.tick, store = store, by = {}}
    M._lp_cache = c
  end
  local hit = c.by[tn]
  if hit == nil then
    hit = false
    for _, e in pairs(store.entities) do
      if e.template_name == tn and not e.pending_removal then
        if hit then hit = false break end   -- two: no identity
        hit = e
      end
    end
    c.by[tn] = hit
  end
  return hit or nil
end

-- Client: keep a host tpk (fields checked in event_ok); k inside the trust
-- window; only for a live listed host-spawned enemy here, or a level picker
-- named by template (no junk ids, S251-2's shape);
-- an enemy keeps its newest MAX_TPK_PER_ENEMY; a full store purges stale and
-- gone ones (once a tick), then drops the new one.
function BL.tpk_keep(ev, store)
  local now = store.tick or 0
  if not k_in_window(ev.k, now) then
    BL.count("tpk_rejected")
    return
  end
  local own
  if ev.lp ~= nil then
    own = BL.level_picker(ev.lp, store)
  else
    own = store.entities[ev.eid]
    if type(own) ~= "table" or not own._host_spawned or M.LEVEL_PICKERS[own.template_name]
        or type(own.health) ~= "table" or own.health.dead then
      own = nil
    end
  end
  if type(own) ~= "table" or not M.TOWER_PICKERS[own.template_name] then
    BL.count("tpk_unknown")
    return
  end
  ev.eid = own.id   -- kept under this side's picker (a level picker's own id)
  if M._tower_pick_n >= M.MAX_TPK_KEPT and M._tower_purge_tick ~= now then
    M._tower_purge_tick = now
    for id, list in pairs(M._tower_picks) do
      if store.entities[id] == nil then
        M._tower_pick_n = M._tower_pick_n - #list
        M._tower_picks[id] = nil
        BL.count("tpk_stale", #list)
        for _, p in ipairs(list) do BL.count("tpk_dropped_towers", M.tpk_left(p)) end
      else
        BL.tpk_drop_stale(id, now)
      end
    end
  end
  if M._tower_pick_n >= M.MAX_TPK_KEPT then
    BL.count("tpk_overflow")
    return
  end
  local list = M._tower_picks[ev.eid] or {}
  if #list >= M.MAX_TPK_PER_ENEMY then
    BL.count("tpk_dropped_towers", M.tpk_left(list[1]))
    table.remove(list, 1)   -- at most MAX_TPK_PER_ENEMY
    M._tower_pick_n = M._tower_pick_n - 1
    BL.count("tpk_replaced")
  end
  local hs = {}
  for i, h in ipairs(ev.hs) do hs[i] = h end
  list[#list + 1] = {k = ev.k, hs = hs, i = 1}
  M._tower_picks[ev.eid] = list
  M._tower_pick_n = M._tower_pick_n + 1
  BL.count("tpk_kept")
  BL.count("tpk_kept_towers", #hs)
end

-- Called by target_sync before it resumes a listed entity.
function M.pick_before(e, store)
  if not M._mp_active then return end
  if not M._is_host and type(e._mp_swing_floor) == "number" then   -- TASK-497 r2
    M.raise_copy_swings(e, e._mp_swing_floor)
  end
  if M.stomp_copy(e) then e._mp_attack_hold_until = math.huge end   -- TASK-524
  if M.swing_copy(e) then M.swing_before(e, store) end   -- TASK-533
  if M.CHARGERS[e.template_name] then M.charge_before(e, store) end   -- TASK-549
  if e.template_name == "tower_pixie" and type(e.attacks) == "table"
      and type(e.attacks.list) == "table" and type(e.tower) == "table" then
    if M._is_host then
      e._mp_px_ts = e.attacks.ts
    else
      e.attacks.ts = store.tick_ts   -- its own picks: never (the host's come as pxp)
      BL.px_client_apply(e, store)
    end
  elseif M.TOWER_PICKERS[e.template_name] then
    BL.tpk_before(e)
    if M.TPM_JUMPS[e.template_name] then BL.jump_before(e, store) end   -- TASK-499
  end
end

-- Called by target_sync after it resumed a listed entity.
function M.pick_after(e, store)
  if M.TOWER_PICKERS[e.template_name] then BL.tpk_after(e, store) end
  if M.stomp_copy(e) then e._mp_attack_hold_until = nil end   -- TASK-524
  if M._mp_active and M.swing_copy(e) then M.swing_after(e, store) end   -- TASK-533
  if M._mp_active and M.CHARGERS[e.template_name] then M.charge_after(e, store) end
  if not M._mp_active or not M._is_host then return end
  if M.TPM_JUMPS[e.template_name] then BL.jump_host_after(e, store) end   -- TASK-499
  if e.template_name == "tower_pixie" and type(e.attacks) == "table"
      and type(e.attacks.list) == "table" then
    BL.px_host_after(e, store)
  end
end

-- Client: this side's tower or plot on each holder (a plot is a tower with
-- tower_holder, kr3/game_templates.lua:2718-2720), built once a tick a store.
function BL.holder_map(store)
  if M._holder_map_tick ~= store.tick or M._holder_map_store ~= store or not M._holder_map then
    local map = {}
    for _, t in pairs(store.entities) do
      if type(t.tower) == "table" and t.tower.holder_id ~= nil and not t.pending_removal then
        local cur = map[t.tower.holder_id]
        if not cur or cur.tower_holder then map[t.tower.holder_id] = t end
      end
    end
    M._holder_map, M._holder_map_tick, M._holder_map_store = map, store.tick, store
  end
  return M._holder_map
end

-- A holder a pixie pick can be for here: its pixie tower, or a plot not
-- built yet (the host leads; S251-7: no junk holders). The enemy is checked
-- when the pick is set: on a trailing client it may not be spawned yet.
function BL.px_holder_ok(store, bh)
  local t = BL.holder_map(store)[bh]
  return t ~= nil and (t.template_name == "tower_pixie" or t.tower_holder ~= nil)
end

-- Client: keep a host pick (fields checked in event_ok); k inside the trust
-- window; only for a real holder here; a holder keeps its newest
-- MAX_PIXIE_PER_HOLDER; a full store purges stale ones and gone holders
-- (once a tick), then drops the new one.
function BL.px_keep(ev, store)
  local now = store.tick or 0
  if not k_in_window(ev.k, now) then
    BL.count("pxp_rejected")
    return
  end
  if not BL.px_holder_ok(store, ev.bh) then
    BL.count("pxp_unknown")
    return
  end
  if M._pixie_pick_n >= M.MAX_PIXIE_PICKS and M._pixie_purge_tick ~= now then
    M._pixie_purge_tick = now
    for bh, list in pairs(M._pixie_picks) do
      local keep = {}
      local live = BL.px_holder_ok(store, bh)
      for _, pk in ipairs(list) do
        if not live or pk.k < now - M.PICK_WAIT_TICKS then
          M._pixie_pick_n = M._pixie_pick_n - 1
        else
          keep[#keep + 1] = pk
        end
      end
      M._pixie_picks[bh] = #keep > 0 and keep or nil
    end
  end
  if M._pixie_pick_n >= M.MAX_PIXIE_PICKS then
    BL.count("pxp_overflow")
    return
  end
  local list = M._pixie_picks[ev.bh] or {}
  if #list >= M.MAX_PIXIE_PER_HOLDER then
    table.remove(list, 1)   -- at most MAX_PIXIE_PER_HOLDER
    M._pixie_pick_n = M._pixie_pick_n - 1
    BL.count("pxp_replaced")
  end
  list[#list + 1] = {px = ev.px, at = ev.at, pd = ev.pd, eid = ev.eid, k = ev.k}
  M._pixie_picks[ev.bh] = list
  M._pixie_pick_n = M._pixie_pick_n + 1
  BL.count("pxp_kept")
end

--------------------------------------------------------------------------------
-- Host-rolled teleport modifiers (TASK-251 gap 1)
--
-- Origins' mage upgrade mage_el_alter_reality: a mage bolt that hits rolls
-- math.random() < alter_reality_chance and queues its alter_reality_mod on
-- the target (kr3/game_scripts.lua:15296-15300, bolt_elves.update; the wild
-- magus sets it on its bullets the same way, :747-748). The client's bolt
-- copies run that hit code too, so each side rolled its own teleport and an
-- enemy jumped back 20 nodes on one side only (TASK-247 gap 1). The modifier
-- itself is not random (mod_teleport_mage: nodes_offset -20, at most 2 a
-- unit; all/scripts.lua:5714-5800 mod_teleport).
-- Host: every one of these templates the game inserts on a host enemy goes
-- as `tpm` {tmpl, eid, k = the host tick it was queued at, insert - 1}.
-- Client: one made here (its bolt copies' rolls) is refused: its queue sets
-- no bans and its insert returns false (a refused insert's dequeue,
-- :5737-5751, then has nothing to put back). The host's is queued in the
-- client's health pass of tick k (held in the hp buckets), so it is inserted
-- at k + 1 as the host's was.
-- KR1's arcane wizard teleport (TASK-251 gap 3; kr1/game_scripts.lua:423-490,
-- its aura_teleport_arcane picks the victims with table.filter in
-- aura_apply_mod, all/scripts.lua:3974): mod_teleport_arcane rolls its jump
-- in its update, n_off = math.random(min, max) + inc * level (all/scripts.lua:
-- 5847-5858). The host makes that roll at the insert and pins it on its own
-- modifier (min = max = n, no inc), and sends n as `no`; the client pins the
-- same, so both jump the same nodes.
-- Shock and awe (TASK-251 gap 5): the engineer upgrade's 1-in-N stun,
-- mod_shock_and_awe (a mod_stun, all/templates.lua:791), rolled per enemy in
-- the KRF dwaarp's own script (kr2/game_scripts.lua:3519, so its client copy
-- rolls its own) and in bombs and missiles (all/scripts.lua:2398, :2745; the
-- client's are blocked, so the host's stuns never reached it). It rides the
-- same `tpm` path; its counts are also kept per template for its own line.
-- The game calls a modifier's main_script.queue/insert through the entity's
-- copy of its template's main_script (all/systems.lua:894-907,
-- entity_db:create_entity copies the template), so the template's functions
-- are wrapped; the originals stay on that table.
--------------------------------------------------------------------------------

M.TPM_TEMPLATES = {   -- kr3/game_templates: the alter_reality_mod of each mage bolt
  mod_teleport_mage = true,
  mod_teleport_wild_magus = true,
  mod_teleport_high_elven = true,
  mod_teleport_arcane = true,   -- KR1 arcane wizard (gap 3), a rolled jump: `no`
  mod_shock_and_awe = true,     -- engineer stun (gap 5), dwaarp / bomb / missile rolls
  mod_crystal_unstable_teleport = true,   -- KRO L17/L18 crystal (TASK-337a-3): `nf`
  -- TASK-445b: mods a KRO arrow puts on at its hit (all/scripts.lua arrow.update
  -- :2170-2199), so the client's copy made its own only where the copy hit.
  mod_arrow_arcane_slumber = true,   -- the arcane archer's sleep, a mod_stun
  mod_blood_elves = true,            -- the bloodletting bleed (pinned, TPM_ROLL_PINS)
  -- TASK-443n: KRF hero mods on enemies with no client maker (the copy never
  -- casts: its finders are nil). Stuns: the minotaur's bull rush and the
  -- giant's stomp (both mod_shock_and_awe, kr2 game_templates :9028, :4064;
  -- durations from level_up(initial), which the hero copy runs with hsk).
  -- The maze moves its enemy to the host's node: `dp` below.
  mod_minotaur_stun = true,      -- kr2 game_scripts hero_minotaur bull rush
  mod_giant_stun = true,         -- kr2 game_scripts do_stomp :11512-11518
  mod_minotaur_daedalus = true,  -- kr2 game_scripts :17721-17729, :17766-17880
  -- TASK-483: KRO Faustus' teleport rune and enervation (kr3 game_templates
  -- :16222-16238): aura_apply_mod auras only the host's hero makes (the copy's
  -- finder is nil, so it never casts). The rune's jump is the game's
  -- mod_teleport.update on the copy, a fixed -35 nodes along its own path
  -- (:17295-17304, all/scripts.lua :5853-5882): no roll, no host position.
  -- Enervation (a silence) takes the template duration level_up(initial) sets
  -- on both sides (kr3 game_scripts :4539-4553, the copy's hsk).
  mod_teleport_faustus = true,
  mod_enervation_faustus = true,
  -- TASK-498: KRO Catha's stuns (kr3 game_templates :17432-17449, mod_stun).
  -- Her curse comes from her melee and knives (and her tale clones' knives),
  -- her ultimate from hero_catha_ultimate's host-only finder; the copies
  -- never stunned, so the enemies walked on (worst 252 px). The curse's
  -- insert rolls chance and gives XP (TPM_ROLL_PINS); the ultimate's
  -- duration is set per target by its maker (`du`, TPM_DURATION_MAX).
  mod_catha_curse = true,
  mod_soldier_catha_curse = true,
  mod_catha_ultimate = true,
  -- TASK-498b: KRO hero stuns, mod_shock_and_awe clones (kr3 game_templates
  -- :5868, :17365, :17400) made only by host finders: Denas' celebrity
  -- (U.find_random_enemy, kr3 game_scripts :2715-2727), Bravebark's ultimate
  -- and Xin's strike (U.find_enemies_in_range, nil here; :5247, :5460-5517)
  -- and Xin's ultimate (U.find_foremost_enemy, :5621-5635). No chance roll and
  -- no XP in mod_stun.insert; durations are the template's (Denas' by
  -- level_up(initial), :2599-2601, from the copy's hsk), so no pin and no du.
  mod_elves_denas_celebrity = true,
  mod_bravebark_ultimate = true,
  mod_xin_stun = true,
  -- TASK-528: KRO Vez'nan's casts (kr3 game_templates :8615-8654, :17470-17505)
  -- behind host finders: shackles (U.find_enemies_in_range, kr3 game_scripts
  -- :6626), arcane nova (find_foremost_enemy wants 2 targets, then
  -- find_enemies_in_range, :6561-6593) and the ultimate (:6808). mod_stun and
  -- mod_slow inserts roll nothing and give no XP (the hero gives it); durations
  -- are the template's (the ultimate's by level_up(initial), :6513, from the
  -- copy's hsk): no pin, no du. Shackles' dps is damage only (host HP).
  mod_veznan_shackles_stun = true,
  mod_veznan_arcanenova = true,
  mod_veznan_ultimate_stun = true,
  -- TASK-700: KRO hero crowd control behind host-only makers (the copy's
  -- finders are nil, so its enemies walked on). kr3 game_scripts: Lynn's
  -- despair (find_enemies_in_range :7988-8016; insert :17215-17245 slows
  -- max_speed by speed_factor, no roll), Bruce's roar (:7653-7681) and his
  -- lions' stun (lion_bruce.update attack.mods :7820-7827), Rag's hammer
  -- (:6300-6313, every fts(10) for 3-5 s), Arivan's ultimate freeze (twister
  -- :3953-3976; mod_freeze, all/scripts.lua :4536), Durax's ultimate stun or
  -- boss slow (:7136) and Lilith's angel stun (:7480). No insert rolls or XP.
  -- Roar, freeze and despair durations (and despair's speed_factor) come from
  -- level_up(initial) into the template (:7565-7567, :3532-3537, :7913-7917):
  -- always sent (TPM_DURATION_ALWAYS, TPM_SPEED_FACTOR).
  mod_lynn_despair = true,
  mod_bruce_kings_roar = true,
  mod_lion_bruce_stun = true,
  mod_rag_hammer_time_stun = true,
  mod_arivan_ultimate_freeze = true,
  mod_durax_stun = true,
  mod_durax_slow = true,
  mod_lilith_angel_stun = true,
}
-- Teleports whose maker writes the destination node into the modifier
-- (TASK-443n): the minotaur's daedalus maze sets dest_pi/spi/ni before its
-- queue, and its update puts the enemy there (kr2 game_scripts :17843-17847,
-- P:node_pos). The host sends them as dpi, dspi, dni; the client checks them
-- against its own path_db (paths[dpi][dspi] has node dni) before the copy
-- goes in, or its update throws in P:node_pos.
M.TPM_DEST_TEMPLATES = {mod_minotaur_daedalus = true}
-- TASK-717/720 (docs/research/shop-item-enemy-state-desync-audit.md sections 2-4):
-- shop item mods on enemies. Only the host's item runs (its finders are nil
-- here), so the host's mods come as tpm. Freeze (Chill Wand 15 s, boss 7.5;
-- Frozotov 5, boss 2.5; all/scripts.lua :7147-7247) and the Timewarp slow
-- (10 s + frandom(0, 2) + 0.3 a clamped node, kr3 GS:18483-18525) carry du.
-- The Wrath slow is its template's 10 s (kr3 GT:18990). The scroll and gem
-- teleports (kr3 GT:18913-18953) carry the host's node (TPM_DEST_PIN).
M.TPM_TEMPLATES.mod_user_item_freeze = true
M.TPM_TEMPLATES.mod_teleport_scroll = true
M.TPM_TEMPLATES.mod_teleport_gem = true
M.TPM_TEMPLATES.mod_slow_gem = true
M.TPM_TEMPLATES.mod_slow_elynia = true
-- Their own client budget (ITEM_TPM_BURST): a Chill Wand or Timewarp on a
-- whole wave is 60-160 tpm in one tick, past TPM_BUDGET_BURST.
M.ITEM_TPM_TEMPLATES = {mod_user_item_freeze = true, mod_teleport_scroll = true,
  mod_teleport_gem = true, mod_slow_gem = true, mod_slow_elynia = true}
M.ITEM_TPM_BURST = 256        -- two Timewarps on 64 enemies (2 mods each) in one tick
M.ITEM_TPM_PER_S = 64         -- refilled a second on this side's clock
-- Teleports whose node the host works out at its insert from the game's own
-- offset math (mod_teleport.update, all/scripts.lua:5849-5873) and pins on
-- both sides at the first resume (BL.tp_dest_pin): the copy's own ni drifts.
M.TPM_DEST_PIN = {mod_teleport_scroll = true, mod_teleport_gem = true}
M.TPM_DEST_TEMPLATES.mod_teleport_scroll = true
M.TPM_DEST_TEMPLATES.mod_teleport_gem = true
-- The gem's nodeslimit is 0 (kr3 GT:18953): the host can land on node 0
-- (path_db:node_pos clamps it, all/path_db.lua:147-165).
M.TPM_DEST_NI0 = {mod_teleport_gem = true}
M.MAX_TPM_PATH = 64            -- path and subpath numbers (visual_mirror MAX_PATH_INDEX)
M.MAX_TPM_NODE = 100000
-- TASK-443n2: the maze's cast first takes every modifier off its target
-- (SU.remove_modifiers, kr2 game_scripts :17721), so the client's copy does too.
M.TPM_CLEARS = {mod_minotaur_daedalus = true}
-- TASK-521: the KR1 gulaemon's flight. Its script (kr1 game_scripts
-- enemy_demon_gulaemon.update :4466-4572) takes off only when its walk loop
-- gives it a blocker (:4528), 15 s after its last take-off or spawn on its own
-- clock (ready_for_takeoff :4468-4470), and a copy's blocker is this side's
-- soldier: copies flew at other times or not at all (L20: 12% of pos pairs
-- >= 32 px). mod_gulaemon_fly (game_templates :10130-10138) speeds it x3.67
-- for 2 s; its remove sets _should_land (:8776-8782), which the land branch
-- (:4489-4515) reads. Client: a copy's own take-off is off (BL.takeoff_off);
-- the host's mod comes as tpm at k, and the copy takes off then with the
-- script's own writes (BL.copy_takeoff). Template -> its mod, and back.
M.TPM_TEMPLATES.mod_gulaemon_fly = true
M.TAKEOFF = {enemy_demon_gulaemon = "mod_gulaemon_fly"}
M.TAKEOFF_MODS = {mod_gulaemon_fly = "enemy_demon_gulaemon"}
M.TAKEOFF_OFFSETS = {   -- patch_offsets (:4476-4481): the field, its table path
  off_health_bar_y = {"health_bar", "offset"}, off_click_rect_y = {"ui", "click_rect", "pos"},
  off_mod_offset_y = {"unit", "mod_offset"}, off_hit_offset_y = {"unit", "hit_offset"},
}

-- The table at path p under e, or nil.
function BL.takeoff_at(e, p)
  local t = e
  for _, k in ipairs(p) do
    t = type(t) == "table" and t[k] or nil
  end
  return type(t) == "table" and t or nil
end

-- Client: a host copy's own take-off off: ready_for_takeoff never passes.
function BL.takeoff_off(e)
  local ta = type(e.timed_actions) == "table" and e.timed_actions.list
  local a = type(ta) == "table" and ta[1]
  if type(a) == "table" then
    a.cooldown = math.huge
    M._tally.tko_pinned = (M._tally.tko_pinned or 0) + 1
  end
end

-- Client: the timed action of a copy the take-off can write on, else nil:
-- its template's, with every field the writes read a number or table.
function BL.takeoff_action(e, tmpl)
  if e.template_name ~= M.TAKEOFF_MODS[tmpl] then return nil end
  local ta = type(e.timed_actions) == "table" and e.timed_actions.list
  local a = type(ta) == "table" and ta[1]
  local r = type(e.render) == "table" and type(e.render.sprites) == "table"
    and e.render.sprites[1]
  if type(a) ~= "table" or type(r) ~= "table" or type(r.prefix_air) ~= "string"
      or type(e.vis) ~= "table" or type(e.unit) ~= "table" or type(e.motion) ~= "table"
      or type(e.motion.dest) ~= "table" or not finite_number(a.bans_air)
      or not finite_number(a.flags_air) or not finite_number(e.vis.bans)
      or not finite_number(e.vis.flags) then
    return nil
  end
  for f, p in pairs(M.TAKEOFF_OFFSETS) do
    local t = BL.takeoff_at(e, p)
    if not finite_number(a[f]) or not t or not finite_number(t.y) then return nil end
  end
  return a
end

-- Client: the script's take-off writes on copy e (:4529-4547), once its
-- host mod is queued (apply_tpm refuses a copy in the air). The script's
-- U.cleanup_blockers drops only gone blockers; a flyer bans F_BLOCK, so the
-- host's soldiers let go (U.is_blocked_valid, all/utils.lua:985). This copy
-- walks with ignore_soldiers off, so its blockers go now (U.unblock_all).
-- SU.remove_modifiers_by_type reads modifier.mod_type, which no modifier
-- has (all/script_utils.lua:71-79), so it is left out.
function BL.copy_takeoff(e, a, store)
  local sp = e.render.sprites[1]
  local U = package.loaded["utils"] or package.loaded["all.utils"]
  if type(U) == "table" and type(U.unblock_all) == "function"
      and type(e.enemy) == "table" and type(e.enemy.blockers) == "table" then
    pcall(U.unblock_all, store, e)
  end
  for f, p in pairs(M.TAKEOFF_OFFSETS) do
    local t = BL.takeoff_at(e, p)
    t.y = t.y + a[f]
  end
  sp.prefix = sp.prefix_air
  e.vis.bans = bit.bor(e.vis.bans, a.bans_air)
  e.vis.flags = bit.bor(e.vis.flags, a.flags_air)
  e.unit.disintegrate_fx = "fx_enemy_desintegrate_air"
  if type(U) == "table" and type(U.animation_name_facing_point) == "function"
      and type(U.animation_start) == "function" then
    pcall(function()
      local an, af = U.animation_name_facing_point(e, "takeoff", e.motion.dest)
      U.animation_start(e, an, af, store.tick_ts)
    end)
  end
  M._tally.tko = (M._tally.tko or 0) + 1
end
-- S443n-2: teleports read no duration (all/scripts.lua mod_teleport.update);
-- every other tpm template's update compares against modifier.duration.
M.TPM_UNTIMED = {mod_teleport_mage = true, mod_teleport_wild_magus = true,
  mod_teleport_high_elven = true, mod_teleport_arcane = true,
  mod_crystal_unstable_teleport = true, mod_teleport_faustus = true,
  mod_teleport_scroll = true, mod_teleport_gem = true}   -- TASK-720
-- S443n-1: the cast's own bans (kr2 game_templates :8981, F_BOSS 32, F_FLYING 128).
M.MAZE_BANS = 32 + 128

-- Client (S443n-1): a maze only on a walking, non-boss, non-flying target
-- with a path and no host maze copy yet (in the store or queued; an own one
-- is refused at its insert anyway): its queue stuns and bans before the
-- insert, so a refused duplicate never gives them back (kr2 game_scripts
-- :17768-17807). A stunned target is fine: the cast's F_STUN ban tests the
-- target's vis.flags, not its stun, and the cast clears its mods first.
-- S443n2-2: the queue saves vis.bans into vis._bans and restores it at the
-- end, so none while the bans are already swapped (F_ALL from a teleport's
-- or maze's queue, or a saved _bans) or a host teleport for it is queued.
function BL.maze_target_ok(target, tmpl, store)
  local vis = target.vis
  if type(target.nav_path) ~= "table" or type(vis) ~= "table"
      or bit.band(tonumber(vis.flags) or 0, M.MAZE_BANS) ~= 0 then
    return false
  end
  if vis._bans ~= nil or bit.tobit(tonumber(vis.bans) or 0) == -1 then return false end
  local function is_maze(e)
    return type(e) == "table" and e.template_name == tmpl and e._mp_host_tpm == true
      and not e.pending_removal
      and type(e.modifier) == "table" and e.modifier.target_id == target.id
  end
  for _, e in pairs(store.entities) do
    if is_maze(e) then return false end
  end
  for _, e in ipairs(type(store.pending_inserts) == "table" and store.pending_inserts or {}) do
    if is_maze(e) then return false end
    if type(e) == "table" and e._mp_host_tpm == true and M.TPM_UNTIMED[e.template_name]
        and type(e.modifier) == "table" and e.modifier.target_id == target.id then
      return false
    end
  end
  return true
end
-- Client (TASK-487, TASK-483 review note 1): a host teleport (TPM_UNTIMED)
-- only on a copy whose bans are not swapped (F_ALL from a teleport's or
-- maze's queue, or a maze's saved _bans) and with no host teleport for it
-- queued or live, as maze_target_ok. The game refuses one there itself
-- (mod_teleport.queue's flags_pass fails on F_ALL, all/scripts.lua:5720, so
-- insert returns false); this keeps a crafted or doubled one from ever
-- reaching the queue, and counts it (tpm_busy): with uneven lateness the
-- host's enemy jumps and this copy does not.
function BL.teleport_target_ok(target, store)
  local vis = target.vis
  if type(vis) ~= "table" or vis._bans ~= nil or bit.tobit(tonumber(vis.bans) or 0) == -1 then
    return false
  end
  local function is_tp(e)
    return type(e) == "table" and e._mp_host_tpm == true and not e.pending_removal
      and M.TPM_UNTIMED[e.template_name] == true
      and type(e.modifier) == "table" and e.modifier.target_id == target.id
  end
  for _, e in pairs(store.entities) do
    if is_tp(e) then return false end
  end
  for _, e in ipairs(type(store.pending_inserts) == "table" and store.pending_inserts or {}) do
    if is_tp(e) then return false end
  end
  return true
end
-- TASK-445b: mod_blood_elves rolls its chance again in its insert and needs
-- the hit's damage (kr3 game_scripts :16246-16288). The host's passed both, so
-- the client's takes chance 1 and a damage of 0 (its dps damage is cleared here).
M.TPM_ROLL_PINS = {
  mod_blood_elves = function(m, eid, E)
    m.chance = 1
    local d = E:create_entity("damage")
    if type(d) == "table" then d.value, d.target_id = 0, eid end
    m.modifier.source_damage = d
  end,
  -- TASK-498: mod_catha_curse.insert rolls math.random() < chance and gives
  -- its source hero XP (kr3 game_scripts :16867-16881). The host's passed, so
  -- chance 1 here; the XP is the host's (and this copy has no source).
  mod_catha_curse = function(m)
    m.chance, m.xp_from_skill = 1, nil
  end,
  mod_soldier_catha_curse = function(m)
    m.chance, m.xp_from_skill = 1, nil
  end,
  -- hero_catha_ultimate.update (kr3 game_scripts :6007-6012): on a boss its
  -- mod does not need the stun flag (duration_boss comes as du).
  mod_catha_ultimate = function(m, _, _, target)
    local vis = type(target) == "table" and target.vis
    if type(vis) == "table" and bit.band(tonumber(vis.flags) or 0, M.F_BOSS) ~= 0
        and type(m.modifier.vis_flags) == "number" then
      m.modifier.vis_flags = bit.band(m.modifier.vis_flags, bit.bnot(M.F_STUN))
    end
  end,
}
M.F_BOSS, M.F_STUN = 32, 4194304   -- all/constants.lua :208, :227
-- KRO's unstable crystal (TASK-337a-3; kr3/game_scripts.lua
-- crystal_unstable.update :14982-15006) rolls one jump per cast,
-- (math.random() < good_chance and -1 or 1) * math.random(min_nodes,
-- max_nodes), and writes it into each mod_crystal_unstable_teleport it queues
-- as nodes_offset (its template's is -10, kr3/game_templates.lua:18673-18682;
-- mod_teleport.update reads it when the modifier has no nodes_offset_min,
-- all/scripts.lua:5855-5866). Only the host's crystal casts (the client's
-- finders return nil), so the host's jump goes with its tpm as `nf`. The
-- largest |nf| per template: the crystal's max_nodes (kr3/game_templates.lua
-- crystal_unstable attacks.list[1].max_nodes = 20), the smallest its
-- min_nodes (= 10, S337a-3).
M.TPM_NODES_OFFSET_MAX = {mod_crystal_unstable_teleport = 20}
M.TPM_NODES_OFFSET_MIN = {mod_crystal_unstable_teleport = 10}

-- Client: nf is a jump the host's maker of template tmpl could set.
function M.tpm_nf_ok(tmpl, nf)
  local top, low = M.TPM_NODES_OFFSET_MAX[tmpl], M.TPM_NODES_OFFSET_MIN[tmpl]
  return type(top) == "number" and type(low) == "number" and finite_number(nf)
    and nf == math.floor(nf) and math.abs(nf) >= low and math.abs(nf) <= top
end
-- A maze destination (TASK-443n): whole path, subpath and node numbers. On
-- the client (with P) also a node this side's path_db has. TASK-720: node 0
-- for a TPM_DEST_NI0 template tmpl (node_pos draws it at node 1).
function M.tpm_dest_ok(pi, spi, ni, P, tmpl)
  local function whole(v, lo, hi)
    return finite_number(v) and v == math.floor(v) and v >= lo and v <= hi
  end
  local lo = M.TPM_DEST_NI0[tmpl] and 0 or 1
  if not (whole(pi, 1, M.MAX_TPM_PATH) and whole(spi, 1, M.MAX_TPM_PATH)
      and whole(ni, lo, M.MAX_TPM_NODE)) then
    return false
  end
  if P == nil then return true end
  local paths = type(P) == "table" and P.paths or nil
  local path = type(paths) == "table" and paths[pi] or nil
  local sub = type(path) == "table" and path[spi] or nil
  return type(sub) == "table" and type(sub[math.max(ni, 1)]) == "table"
end

-- Host (TASK-720): the node mod_teleport.update would put target on, by its
-- own math (all/scripts.lua:5861-5873): offset by boss flag, the previous
-- path when it falls below node 1, then clamped to nodeslimit. pi, spi, ni
-- or nil. The target is stunned from the insert (:5755), so its ni then is
-- its ni at the jump.
function BL.tp_dest_calc(m, target, P)
  local np = type(target) == "table" and target.nav_path or nil
  if type(np) ~= "table" or type(P) ~= "table" or type(P.get_end_node) ~= "function"
      or not (finite_number(np.pi) and finite_number(np.spi) and finite_number(np.ni)) then
    return nil
  end
  local vis = type(target.vis) == "table" and target.vis or {}
  local boss = bit.band(tonumber(vis.flags) or 0, M.F_BOSS) ~= 0
  local off = boss and m.boss_nodes_offset or m.nodes_offset
  local lim = m.nodeslimit
  if not (finite_number(off) and finite_number(lim)) then return nil end
  local pi, n_ni = np.pi, np.ni + off
  local pp = np.prev_pis
  if n_ni < 1 and type(pp) == "table" and #pp > 0 then
    pi = pp[#pp]
    local e0 = P:get_end_node(pi)
    if not finite_number(e0) then return nil end
    n_ni = e0 + n_ni
  end
  local e = P:get_end_node(pi)
  if not finite_number(e) then return nil end
  local lo, hi = lim, e - lim
  if lo > hi then lo, hi = hi, lo end   -- km.clamp (klua/macros.lua:49-59)
  n_ni = n_ni < lo and lo or n_ni > hi and hi or n_ni
  return pi, np.spi, n_ni
end

-- Both sides (TASK-720), at the first resume of a TPM_DEST_PIN teleport with
-- a sent node: its offset is set so the game's update lands on dest_* (the
-- target stands, stunned, until the jump). A previous-path pop the host
-- made is made here now; node 0 must not pop a path the host had not.
function BL.tp_dest_pin(this, store)
  local dni = type(this) == "table" and this.dest_ni or nil
  local m = type(this) == "table" and this.modifier or nil
  local target = finite_number(dni) and type(m) == "table" and type(store) == "table"
    and type(store.entities) == "table" and store.entities[m.target_id] or nil
  local np = type(target) == "table" and target.nav_path or nil
  if type(np) ~= "table" or not finite_number(np.ni) then return false end
  local off = 0
  if np.pi ~= this.dest_pi then
    local pp = np.prev_pis
    if type(pp) == "table" and #pp > 0 and pp[#pp] == this.dest_pi then pp[#pp] = nil end
    np.pi, np.ni = this.dest_pi, dni
  else
    off = dni - np.ni
  end
  np.spi = this.dest_spi
  if dni < 1 then np.prev_pis = nil end
  this.nodes_offset_min, this.nodes_offset_max, this.nodes_offset_inc = nil, nil, nil
  this.nodes_offset, this.boss_nodes_offset, this.nodeslimit = off, off, 0
  M._tally.tp_pinned = (M._tally.tp_pinned or 0) + 1
  return true
end
M.MAX_TPM_NODES = 200         -- a pinned jump's size bound (arcane: -26..-17, -5 a level)
M.MAX_TPM_LEVEL = 3           -- a rolled jump's range: its own min/max + inc * 0..3 (S251-1)
M.MAX_TPM_DURATION = 3        -- a sent duration's bound, s (monkey god palm stun: 1..3)
M.TPM_DURATION_TEMPLATES = {mod_shock_and_awe = true,   -- those whose maker sets it
  mod_catha_ultimate = true,   -- TASK-498
  mod_bruce_kings_roar = true, mod_arivan_ultimate_freeze = true,   -- TASK-700
  mod_lynn_despair = true}
M.TPM_DURATION_TEMPLATES.mod_user_item_freeze = true   -- TASK-720
M.TPM_DURATION_TEMPLATES.mod_slow_gem = true
-- Its own bound per template, s: Catha's ultimate duration 1.5..6 (boss
-- 0.75..3; kr3 game_templates hero_catha skills.ultimate, levels 0..3).
-- TASK-700 (kr3 game_templates): despair 4/6/8 (:9660), Arivan's freeze
-- 1.5/2 (:6086); the roar's 1/2/3 (:9357) is MAX_TPM_DURATION's.
-- TASK-720: the item freeze's largest is the Chill Wand's 15 s (boss 7.5,
-- Frozotov 5 / 2.5); the Timewarp slow's 10 + 2 + 0.3 * 50 = 27 s. Per
-- template, so the honest 3 s bound of the other stuns stays.
M.TPM_DURATION_MAX = {mod_catha_ultimate = 6, mod_lynn_despair = 8,
  mod_arivan_ultimate_freeze = 2}
M.TPM_DURATION_MAX.mod_user_item_freeze = 15   -- TASK-720
M.TPM_DURATION_MAX.mod_slow_gem = 30
-- TASK-700: templates whose duration only the hero's level_up(initial)
-- writes (nil in the roar's and freeze's templates, kr3 game_templates
-- :17630, :6427), so the host's equals its template and the client's may
-- be nil: always sent as du (a nil one throws in the freeze's tween keys
-- and in the stun's update).
M.TPM_DURATION_ALWAYS = {mod_bruce_kings_roar = true, mod_arivan_ultimate_freeze = true,
  mod_lynn_despair = true}
-- TASK-700: a slow factor level_up(initial) writes (despair 0.7/0.6/0.5,
-- kr3 game_templates :9670): sent as sf, in [lo, hi] (insert and remove
-- both use the modifier's own, :17225, :17254).
M.TPM_SPEED_FACTOR = {mod_lynn_despair = {0.5, 0.7}}

-- Client: sf is a slow factor the host's maker of template tmpl could set.
function M.tpm_sf_ok(tmpl, sf)
  local b = M.TPM_SPEED_FACTOR[tmpl]
  return type(b) == "table" and finite_number(sf) and sf >= b[1] and sf <= b[2]
end

-- Host: the du and sf a tpm of modifier m carries (TASK-498, TASK-700):
-- du when its maker set one (not its template's), or always for
-- TPM_DURATION_ALWAYS; sf for TPM_SPEED_FACTOR. nil when not finite.
function BL.tpm_host_du_sf(m, renewal)
  local name, mm = m.template_name, m.modifier
  local d = type(mm) == "table" and mm.duration or nil
  local du = nil
  if finite_number(d) and M.TPM_DURATION_ALWAYS[name] then
    du = d
  elseif finite_number(d) and not renewal and M.TPM_DURATION_TEMPLATES[name] then
    local E = package.loaded["entity_db"]
    local tpl = E and type(E.entities) == "table" and E.entities[name]
    local d0 = type(tpl) == "table" and type(tpl.modifier) == "table" and tpl.modifier.duration
    if d ~= d0 then du = d end
  end
  local sf = M.TPM_SPEED_FACTOR[name] and finite_number(m.speed_factor) and m.speed_factor
    or nil
  return du, sf
end
M.MAX_HELD_ROLLS = 1024       -- tpm + srv held in _held_hp (also counted in _held_n, S251-3)
M.TPM_BUDGET_BURST = 64       -- host teleports/stuns made at once (S251-3) ...
M.TPM_BUDGET_PER_S = 32       -- ... and refilled a second on this side's clock

-- Pin a teleport's rolled jump (all/scripts.lua:5847-5858) to n nodes.
local function tpm_pin(m, n)
  m.nodes_offset_min, m.nodes_offset_max, m.nodes_offset_inc = n, n, nil
end

-- The game's own answer for a modifier with no insert (TASK-443n).
function BL.tpm_insert_yes()
  return true
end

-- Client: n is a jump modifier m could roll itself (a level 0..MAX_TPM_LEVEL).
function BL.tpm_no_ok(m, n)
  local lo, hi = m.nodes_offset_min, m.nodes_offset_max
  if type(lo) ~= "number" or type(hi) ~= "number" then return false end
  local inc = type(m.nodes_offset_inc) == "number" and m.nodes_offset_inc or 0
  local top = inc * M.MAX_TPM_LEVEL
  return n >= math.min(lo, lo + top) and n <= math.max(hi, hi + top)
end

-- Client: one unit of the host-modifier budget (S251-3), fx_budget_take's
-- shape: refilled on this side's own tick_ts, full again when it goes back.
-- TASK-720: item true takes from the shop items' own budget (ITEM_TPM_*).
function BL.tpm_budget_take(now_ts, item)
  if not finite_number(now_ts) then now_ts = 0 end
  local bk, tk = "_tpm_budget", "_tpm_budget_ts"
  local burst, per_s = M.TPM_BUDGET_BURST, M.TPM_BUDGET_PER_S
  if item then
    bk, tk, burst, per_s = "_item_tpm_budget", "_item_tpm_budget_ts", M.ITEM_TPM_BURST,
      M.ITEM_TPM_PER_S
  end
  local last = M[tk]
  if last == nil or now_ts < last then
    M[bk] = burst
  else
    M[bk] = math.min(burst, M[bk] + (now_ts - last) * per_s)
  end
  M[tk] = now_ts
  if M[bk] < 1 then return false end
  M[bk] = M[bk] - 1
  return true
end

local function tpm_count(field)
  local t = M._tally
  t[field] = (t[field] or 0) + 1
end

-- TASK-700: the per-enemy tpm line. Host when it sends (insert or renewal),
-- client when it queues the host's copy: the same template, host enemy id and
-- host tick k on both sides, so `[TPM_APPLY] <tmpl> id=<id> k=<k>` pairs
-- (the client adds at=<its tick>). A copy the client drops for a gone target
-- logs `gone=<why>` under its own key. Info, so the file gets it; the first
-- TPM_APPLY_LOG_MAX per key per level (M._tally resets at level and restart).
M.TPM_APPLY_LOG_MAX = 25
function M.tpm_apply_log(key, tmpl, eid, k, tail)
  local t = M._tally
  local n = (t[key] or 0) + 1
  t[key] = n
  if n > M.TPM_APPLY_LOG_MAX then return end
  log.info("[TPM_APPLY] %s %s id=%s k=%s%s", M._is_host and "host" or "client", tostring(tmpl),
    tostring(eid), tostring(k), tail or "")
end

-- Client (TASK-443n2): the target's modifiers go, as the host's maze cast
-- removes them (all/script_utils.lua remove_modifiers :61-69). The maze copy
-- itself is still queued, not in the store, so it stays.
function BL.tpm_clear_mods(store, target)
  local SU = scripts_su()
  if type(SU) ~= "table" or type(SU.remove_modifiers) ~= "function" then
    tpm_count("tpm_clear_none")
    return
  end
  SU.remove_modifiers(store, target)
  tpm_count("tpm_cleared")
end

-- TASK-499: the KRO spider boss's jump (kr3 game_scripts eb_spider.update).
-- It jumps when hp <= hp_threshold (ready_to_jump :13222-13224), first
-- shooting a tower when y_destroy_tower's filter finds one (:13180-13207:
-- |dx| > 45 and inside list[3].max_range of its own pos). The copy stood
-- elsewhere, so it found towers the host didn't and took off about 130
-- ticks late (TASK-499/20261219-040639). Host: the resume that starts the
-- jump branch (sprite 1 plays the jump or the first tower-shot anim while
-- ready) sends tpm {tmpl = the boss, eid, k, ds = 1 if it shot a tower}.
-- Client: its copy's own jump is off (hp_threshold pinned to JUMP_OFF over
-- the script's writes, :13084); the host's jump, at k, sets JUMP_ON and
-- list[3].max_range to all (ds) or none, and its tower is the host's (tpk).
M.TPM_JUMPS = {eb_spider = {jump = "jump", shot = "shootTower_start", attack = 3}}
M.JUMP_OFF = -math.huge         -- hp > 0 and hp <= JUMP_OFF: never
M.JUMP_ON = math.huge           -- hp > 0 and hp <= JUMP_ON: now
M.MAX_JUMPS_KEPT = 4            -- host jumps a copy keeps before its script takes them

-- The tower-shot attack of a jumper, or nil.
function BL.jump_attack(e)
  local spec = M.TPM_JUMPS[e.template_name]
  local ta = spec and type(e.timed_attacks) == "table" and e.timed_attacks.list
  local a = type(ta) == "table" and ta[spec.attack]
  return type(a) == "table" and a or nil
end

-- Before a jumper's resume. Host: whether it is ready to jump (its
-- threshold then). Client: a host copy's own jump off; a kept host jump on.
function BL.jump_before(e, store)
  if M._is_host then
    local thr = e.hp_threshold   -- nil before its first jump in (:13084)
    e._mp_jmp_ready = finite_number(thr) and e.health.hp <= thr and thr or nil
    return
  end
  if not e._host_spawned then return end
  local thr = e.hp_threshold
  if thr ~= M.JUMP_ON and thr ~= M.JUMP_OFF then   -- nil, or the script's own write
    e.hp_threshold = M.JUMP_OFF
    if not e._mp_jmp_pinned then
      e._mp_jmp_pinned = true
      tpm_count("jmp_pinned")
    end
  end
  local q = e._mp_jmp_q
  if e.hp_threshold ~= M.JUMP_OFF or type(q) ~= "table" or q[1] == nil then return end
  local j = table.remove(q, 1)   -- at most MAX_JUMPS_KEPT
  local a = BL.jump_attack(e)
  if a then a.max_range = j.ds and math.huge or 0 end
  e.hp_threshold = M.JUMP_ON
  tpm_count("jmp_armed")
  if j.ds then tpm_count("jmp_armed_ds") end
  log.info("[JUMP] client %s id=%s jump on at tick %s (host k=%d, tower shot %s)",
    tostring(e.template_name), tostring(e.id), tostring(store.tick), j.k, tostring(j.ds))
end

-- Host, after a jumper's resume: the resume that entered its jump branch.
function BL.jump_host_after(e, store)
  local thr = e._mp_jmp_ready
  e._mp_jmp_ready = nil
  if thr == nil or e._mp_jmp_sent == thr then return end
  local spec = M.TPM_JUMPS[e.template_name]
  local name = e.render.sprites[1].name   -- U.animation_start writes every sprite's
  if name ~= spec.jump and name ~= spec.shot then return end
  e._mp_jmp_sent = thr
  local ds = name == spec.shot and 1 or nil
  push_event({t = "tpm", tmpl = e.template_name, eid = e.id, k = store.tick - 1, ds = ds})
  tpm_count("jmp_sent")
  if ds then tpm_count("jmp_sent_ds") end
  log.info("[JUMP] host %s id=%d jump k=%d (tower shot %s)", tostring(e.template_name), e.id,
    store.tick - 1, tostring(ds == 1))
end

-- Client, from apply_tpm at k (target checked live and host-spawned there):
-- kept for the copy's next resume.
-- S499-1 (TASK-541): at most one jump per boss round after the first, as
-- many as its script has (y_jump_in reads boss_rounds[round_idx], GSC
-- :13086, round_idx + 1 per jump :13291); one more would throw there and
-- end the copy's script. The honest host sends one per threshold
-- (jump_host_after), and its own script can't jump past its rounds either.
function BL.jump_keep(ev, target, store)
  if target.template_name ~= ev.tmpl or not BL.jump_attack(target) then
    tpm_count("tpm_bad_target")
    return
  end
  local q = target._mp_jmp_q or {}
  local lv = type(store) == "table" and store.level
  local rounds = type(lv) == "table" and type(lv.boss_rounds) == "table" and #lv.boss_rounds
  local n = tonumber(target._mp_jmp_n) or 0
  if #q >= M.MAX_JUMPS_KEPT or (rounds and n >= rounds - 1) then
    if rounds and n >= rounds - 1 then M.limit_count("lim_jump_rounds", target, store) end
    tpm_count("jmp_full")
    return
  end
  target._mp_jmp_n = n + 1
  q[#q + 1] = {k = ev.k, ds = ev.ds == 1}
  target._mp_jmp_q = q
  tpm_count("jmp_kept")
end

-- Host: after the game's insert; only one that took, on a host enemy.
local function tpm_host_sent(this, store)
  local target = store.entities[this.modifier and this.modifier.target_id]
  if type(target) ~= "table" or not target.enemy or not host_id_ok(target.id)
      or type(store.tick) ~= "number" then
    return
  end
  local no = nil
  if type(this.nodes_offset_min) == "number" and type(this.nodes_offset_max) == "number" then
    -- The jump this modifier's update would roll, rolled now and pinned.
    local lv = type(this.modifier.level) == "number" and this.modifier.level or 0
    local inc = (type(this.nodes_offset_inc) == "number" and this.nodes_offset_inc or 0) * lv
    no = math.random(this.nodes_offset_min + inc, this.nodes_offset_max + inc)
    tpm_pin(this, no)
  end
  -- A duration its maker set (KRF monkey god palm: stun_duration by level,
  -- kr2 :18201-18211), not the template's: sent as du. TASK-700: always for
  -- TPM_DURATION_ALWAYS, and the slow factor as sf.
  local du, sf = BL.tpm_host_du_sf(this, false)
  -- The jump its maker wrote (the unstable crystal, TASK-337a-3): sent as nf.
  local nf = nil
  if M.TPM_NODES_OFFSET_MAX[this.template_name] and M.tpm_nf_ok(this.template_name,
      this.nodes_offset) then
    nf = this.nodes_offset
  end
  -- The node its maker sent the enemy to (TASK-443n): dpi, dspi, dni.
  local dpi, dspi, dni = nil, nil, nil
  if M.TPM_DEST_PIN[this.template_name] then   -- TASK-720: the node its update will take
    this.dest_pi, this.dest_spi, this.dest_ni = BL.tp_dest_calc(this, target,
      package.loaded["path_db"])
  end
  if M.TPM_DEST_TEMPLATES[this.template_name] then
    if not M.tpm_dest_ok(this.dest_pi, this.dest_spi, this.dest_ni, nil, this.template_name) then
      if M.TPM_DEST_PIN[this.template_name] then   -- the game's own jump, unsent
        this.dest_pi, this.dest_spi, this.dest_ni = nil, nil, nil
      end
      tpm_count("tpm_bad_dest")
      return
    end
    dpi, dspi, dni = this.dest_pi, this.dest_spi, this.dest_ni
  end
  push_event({t = "tpm", tmpl = this.template_name, eid = target.id, k = store.tick - 1,
    no = no, du = du, sf = sf, nf = nf, dpi = dpi, dspi = dspi, dni = dni})
  tpm_count("tpm_sent")
  tpm_count("tpm_sent:" .. this.template_name)
  M.tpm_apply_log("tpm_log:" .. this.template_name, this.template_name, target.id,
    store.tick - 1)
  log.debug("[ALTER_REALITY] host sent %s on id=%d k=%d", tostring(this.template_name),
    target.id, store.tick - 1)
end

-- Host (TASK-523): a refused insert of `this` (its dequeue, all/simulation.lua
-- :163-170) that sys.mod_lifecycle turned into a timer restart: a live mod of
-- its template and level on the same host enemy got modifier.ts = now
-- (resets_same, all/systems.lua:611-620; main_script.insert never ran). Sent
-- as the same tpm, no du: the client's copy goes through its own
-- mod_lifecycle, which restarts its copy's timer or inserts it if it has none.
-- Not teleports (resets_same false, all/templates.lua:832), the maze or the
-- gulaemon flight (their client checks refuse a second one).
function BL.tpm_host_renewed(this, store)
  local name, mm = this.template_name, this.modifier
  if M.TPM_UNTIMED[name] or M.TPM_DEST_TEMPLATES[name] or M.TAKEOFF_MODS[name]
      or type(mm) ~= "table" or not mm.resets_same or mm.allows_duplicates
      or type(store.tick) ~= "number" then
    return
  end
  local target = store.entities[mm.target_id]
  if type(target) ~= "table" or not target.enemy or not host_id_ok(target.id) then return end
  for _, e in pairs(store.entities) do
    local em = type(e) == "table" and e.template_name == name and e.modifier
    if type(em) == "table" and em.target_id == target.id and em.level == mm.level
        and em.ts == store.tick_ts then
      -- TASK-700: a TPM_DURATION_ALWAYS one keeps its du (and sf), for a
      -- copy with none live whose template has no duration.
      local du, sf = BL.tpm_host_du_sf(this, true)
      push_event({t = "tpm", tmpl = name, eid = target.id, k = store.tick - 1, du = du, sf = sf})
      tpm_count("tpm_sent")
      tpm_count("tpm_sent:" .. name)
      tpm_count("tpm_renewed")
      M.tpm_apply_log("tpm_log:" .. name, name, target.id, store.tick - 1)
      log.debug("[ALTER_REALITY] host renewed %s on id=%d k=%d", tostring(name), target.id,
        store.tick - 1)
      return
    end
  end
end

local function client_side()
  return M._mp_active and not M._is_host
end

-- TASK-445b r2: the insert of a host_authority HOST_ONLY_SOLDIER_MODIFIERS
-- template (mod_spider_web). Its insert rolls a soldier_blade's perfect parry
-- (kr3 game_scripts :17604-17617: dodge.chance >= math.random(), then false
-- and dodge.active). Host: sent only once its insert took, so a parried web
-- is never sent. Client: the host's web (approved, from its host_buff) skips
-- the roll, with the target's dodge.chance 0 for the call, so the game goes
-- on to mod_stun.insert as the host's did.
function HR.web_insert(oi, this, store, script)
  if client_side() and this._mp_approved then
    local t = type(this.modifier) == "table" and store.entities[this.modifier.target_id]
    local d = type(t) == "table" and type(t.dodge) == "table" and t.dodge or nil
    if not d or type(d.chance) ~= "number" then return oi(this, store, script) end
    local chance = d.chance
    d.chance = 0
    local ran, ok = pcall(oi, this, store, script)
    d.chance = chance
    tpm_count("web_pinned")
    if not ran then error(ok, 0) end   -- the game's own throw, for H-3's rollback
    return ok
  end
  local ok = oi(this, store, script)
  if ok and M._is_host and M._mp_active and type(store.tick) == "number" then
    local ha = package.loaded["mod.net.host_authority"]
    local f = type(ha) == "table" and ha.send_soldier_buff_inserted
    local ran, sent = false, nil
    if type(f) == "function" then ran, sent = pcall(f, this, store, store.tick - 1) end
    if ran and sent then tpm_count("web_sent") end
  end
  return ok
end

local function install_tpm_hooks()
  local E = package.loaded["entity_db"]
  if type(E) ~= "table" or type(E.entities) ~= "table" then return 0 end
  local n = 0
  for name in pairs(M.TPM_TEMPLATES) do
    local tpl = E.entities[name]
    local ms = type(tpl) == "table" and tpl.main_script or nil
    -- The maze has no insert of its own (the game then inserts it,
    -- all/systems.lua:905-911): the wrap stands on one that says yes.
    local no_insert = type(tpl) == "table" and M.TPM_DEST_TEMPLATES[name]
      and type(ms) == "table" and ms.insert == nil
    if no_insert then ms.insert = BL.tpm_insert_yes end
    if type(ms) == "table" and type(ms.insert) == "function" and not ms._mp_original_insert then
      local oi, oq = ms.insert, ms.queue
      ms._mp_original_insert, ms._mp_original_queue = oi, oq
      ms.insert = function(this, store, script)
        if client_side() and not this._mp_host_tpm then
          tpm_count("tpm_own_refused")
          tpm_count("tpm_own_refused:" .. name)
          return false
        end
        local ok = oi(this, store, script)
        if M._is_host and M._mp_active and ok then pcall(tpm_host_sent, this, store) end
        if this._mp_host_tpm and not ok then tpm_count("tpm_refused") end
        return ok
      end
      if type(oq) == "function" then
        ms.queue = function(this, store, insertion)
          if client_side() and not this._mp_host_tpm then return end
          return oq(this, store, insertion)
        end
      end
      -- TASK-521: an own flight's refused insert would run its dequeue (all/
      -- systems.lua:898-903), which divides a speed its skipped queue never raised.
      -- TASK-523: every template's dequeue (none for a stun) sends the host's renewal.
      local od = ms.dequeue
      ms._mp_original_dequeue, ms._mp_tpm_dequeue = od, true
      ms.dequeue = function(this, store, insertion)
        if M.TAKEOFF_MODS[name] and client_side() and not this._mp_host_tpm then return end
        if insertion and M._is_host and M._mp_active then
          pcall(BL.tpm_host_renewed, this, store)
        end
        if type(od) == "function" then return od(this, store, insertion) end
      end
      n = n + 1
    end
  end
  for name in pairs(M.TPM_DEST_PIN) do   -- TASK-720: the sent node, on both sides
    local tpl = E.entities[name]
    local ms = type(tpl) == "table" and tpl.main_script or nil
    if type(ms) == "table" and type(ms.update) == "function"
        and not ms._mp_original_tp_update then
      local ou = ms.update
      ms._mp_original_tp_update = ou
      ms.update = function(this, store, script)
        if M._mp_active then pcall(BL.tp_dest_pin, this, store) end
        return ou(this, store, script)
      end
    end
  end
  for name in pairs(M.TAKEOFF) do   -- TASK-521: a host copy's own take-off off
    local tpl = E.entities[name]
    local ms = type(tpl) == "table" and tpl.main_script or nil
    if type(ms) == "table" and type(ms.update) == "function"
        and not ms._mp_original_takeoff_update then
      local ou = ms.update
      ms._mp_original_takeoff_update = ou
      ms.update = function(this, store, script)
        if client_side() and type(this) == "table" and this._host_spawned then
          BL.takeoff_off(this)
        end
        return ou(this, store, script)
      end
    end
  end
  local ha = package.loaded["mod.net.host_authority"]
  local web = type(ha) == "table" and type(ha.HOST_ONLY_SOLDIER_MODIFIERS) == "table"
    and ha.HOST_ONLY_SOLDIER_MODIFIERS or {}
  for name in pairs(web) do   -- TASK-445b r2 (HR.web_insert)
    local tpl = E.entities[name]
    local ms = type(tpl) == "table" and tpl.main_script or nil
    if type(ms) == "table" and type(ms.insert) == "function"
        and not ms._mp_original_web_insert then
      local oi = ms.insert
      ms._mp_original_web_insert = oi
      ms.insert = function(this, store, script) return HR.web_insert(oi, this, store, script) end
    end
  end
  return n
end

-- Client: the copy's pixie makes its own mod_pixie_pickpocket, whose insert
-- rolls math.random(steal_min, steal_max), takes it from the target's
-- gold_bag and adds it to store.player_gold (kr3 game_scripts :16738-16750).
-- A queued mod is inserted in do_tick's pending_inserts loop, before any
-- system runs (kr1 simulation.lua:105-119), so the system gold guard never
-- sees it (WARDEN-107, run 2: 0 main_script GOLD_GUARD lines). The insert is
-- wrapped: gold and the bag are put back after it, and an empty bag is 1 for
-- the call so the host's pick still shows its pop and fx. The host's gold
-- correction stays the only gold writer.
M.PICKPOCKET_TEMPLATES = {mod_pixie_pickpocket = true}

function BL.pp_insert(oi, this, store, ...)
  if not client_side() or type(store) ~= "table" then return oi(this, store, ...) end
  local m = type(this) == "table" and this.modifier or nil
  local target = type(m) == "table" and type(store.entities) == "table"
    and store.entities[m.target_id] or nil
  local en = type(target) == "table" and type(target.enemy) == "table" and target.enemy or nil
  local bag = en and en.gold_bag
  local gold = store.player_gold
  if type(bag) == "number" and bag <= 0 then en.gold_bag = 1 end
  local ok, res = pcall(oi, this, store, ...)
  if type(bag) == "number" then en.gold_bag = bag end
  if type(gold) == "number" and store.player_gold ~= gold then
    local added = (tonumber(store.player_gold) or gold) - gold
    store.player_gold = gold
    M._gold_suppressed = M._gold_suppressed + added
    M._gold_suppressed_count = M._gold_suppressed_count + 1
    BL.count("pp_gold_dropped")
    BL.count("pp_gold_sum", added)
    log.debug("[GOLD_GUARD] dropped local %+d from pickpocket (gold stays %d)", added, gold)
  end
  if not ok then
    log.debug("[PIXIE] pickpocket insert failed: %s", tostring(res))
    return false
  end
  return res
end

function BL.install_pickpocket_hooks()
  local E = package.loaded["entity_db"]
  if type(E) ~= "table" or type(E.entities) ~= "table" then return 0 end
  local n = 0
  for name in pairs(M.PICKPOCKET_TEMPLATES) do
    local tpl = E.entities[name]
    local ms = type(tpl) == "table" and tpl.main_script or nil
    if type(ms) == "table" and type(ms.insert) == "function" and not ms._mp_original_pp_insert then
      local oi = ms.insert
      ms._mp_original_pp_insert = oi
      ms.insert = function(this, store, ...) return BL.pp_insert(oi, this, store, ...) end
      n = n + 1
    end
  end
  return n
end

function BL.remove_pickpocket_hooks()
  local E = package.loaded["entity_db"]
  if type(E) ~= "table" or type(E.entities) ~= "table" then return end
  for name in pairs(M.PICKPOCKET_TEMPLATES) do
    local tpl = E.entities[name]
    local ms = type(tpl) == "table" and tpl.main_script or nil
    if type(ms) == "table" and ms._mp_original_pp_insert then
      ms.insert = ms._mp_original_pp_insert
      ms._mp_original_pp_insert = nil
    end
  end
end

local function remove_tpm_hooks()
  local E = package.loaded["entity_db"]
  if type(E) ~= "table" or type(E.entities) ~= "table" then return end
  for name in pairs(M.TPM_TEMPLATES) do
    local tpl = E.entities[name]
    local ms = type(tpl) == "table" and tpl.main_script or nil
    if type(ms) == "table" and ms._mp_original_insert then
      ms.insert, ms.queue = ms._mp_original_insert, ms._mp_original_queue
      ms._mp_original_insert, ms._mp_original_queue = nil, nil
    end
    if type(ms) == "table" and ms._mp_tpm_dequeue then   -- TASK-521, TASK-523
      ms.dequeue, ms._mp_original_dequeue, ms._mp_tpm_dequeue = ms._mp_original_dequeue, nil, nil
    end
  end
  for name in pairs(M.TPM_DEST_PIN) do   -- TASK-720
    local tpl = E.entities[name]
    local ms = type(tpl) == "table" and tpl.main_script or nil
    if type(ms) == "table" and ms._mp_original_tp_update then
      ms.update, ms._mp_original_tp_update = ms._mp_original_tp_update, nil
    end
  end
  for name in pairs(M.TAKEOFF) do   -- TASK-521
    local tpl = E.entities[name]
    local ms = type(tpl) == "table" and tpl.main_script or nil
    if type(ms) == "table" and ms._mp_original_takeoff_update then
      ms.update, ms._mp_original_takeoff_update = ms._mp_original_takeoff_update, nil
    end
  end
  local ha = package.loaded["mod.net.host_authority"]
  if type(ha) ~= "table" or type(ha.HOST_ONLY_SOLDIER_MODIFIERS) ~= "table" then return end
  for name in pairs(ha.HOST_ONLY_SOLDIER_MODIFIERS) do   -- TASK-445b r2
    local tpl = E.entities[name]
    local ms = type(tpl) == "table" and tpl.main_script or nil
    if type(ms) == "table" and ms._mp_original_web_insert then
      ms.insert, ms._mp_original_web_insert = ms._mp_original_web_insert, nil
    end
  end
end

-- TASK-699 (R18a KRF L22, 43 enemy_sniper split rows): path_db's start, end
-- and visible nodes come from store.visible_coords, which game:init takes
-- from this machine's window (all/game.lua:79-95, visible_w clamped to 4:3
-- .. 16:9) and P:load turns into nodes (all/path_db.lua:90-129). The walk
-- loop calls the ranged finder only on a node P:is_node_valid passes
-- (all/script_utils.lua:2757-2762; path_db.lua:426, visible nodes). Host
-- 16:9, client 4:3: the host's sniper 4133 stood at node 15 (-150,537) for
-- 480 ticks while its copy walked to node 42 (9,479), the client's first
-- valid node, before its finder ran once. Both sides now set these nodes
-- from one view, the widest the game allows (REF_H * 16 / 9 wide, centred
-- as the game centres it), by the game's own loop: the same on any screen.
-- At level entry (M.init) and after a restart (P:load runs again in
-- sys.level:init). Returns the paths seen and the nodes changed, or nil.
M.PATH_VIEW_ASPECT = 16 / 9
function M.path_view_canon(P, vc)
  local ref_h = rawget(_G, "REF_H")
  if type(P) ~= "table" or type(P.paths) ~= "table" or type(vc) ~= "table"
      or type(P.set_visible_start_node) ~= "function"
      or type(P.set_visible_end_node) ~= "function" or type(P.set_start_node) ~= "function"
      or type(P.set_end_node) ~= "function" or type(P.visible_path_start_node) ~= "table"
      or type(P.visible_path_end_node) ~= "table" or not (finite_number(ref_h) and ref_h > 0)
      or not (finite_number(vc.left) and finite_number(vc.right)
        and finite_number(vc.top) and finite_number(vc.bottom)) then
    return nil
  end
  local c, half = (vc.left + vc.right) / 2, ref_h * M.PATH_VIEW_ASPECT / 2
  local l, r, t, b = c - half, c + half, vc.top, vc.bottom
  local off = tonumber(P.path_end_margin) or 0
  local mv, mt = tonumber(P.path_valid_margin) or 0, tonumber(P.path_valid_margin_top) or 0
  local function clamp(hi, x) return math.max(1, math.min(hi, x)) end
  local function inside(q) return q.x >= l and q.x <= r and q.y >= b and q.y <= t end
  local seen, changed = 0, 0
  for j, p in ipairs(P.paths) do
    local nodes = type(p) == "table" and p[1] or nil
    local last = type(nodes) == "table" and #nodes or 0
    if last > 0 then
      local ni_in, ni_out = 1, last
      for i = 1, last do
        if inside(nodes[i]) then ni_in = i break end
      end
      for i = ni_in, last do
        if not inside(nodes[i]) then ni_out = i break end
      end
      local ms = nodes[1].y > ref_h and mt or mv
      local me = nodes[last].y > ref_h and mt or mv
      local vs = clamp(last, ni_in + (ni_in == 1 and 0 or ms))
      local ve = clamp(last, ni_out - (ni_out == last and 0 or me))
      if P.visible_path_start_node[j] ~= vs or P.visible_path_end_node[j] ~= ve then
        changed = changed + 1
      end
      P:set_start_node(j, clamp(last, ni_in - off))
      P:set_end_node(j, clamp(last, ni_out + off))
      P:set_visible_start_node(j, vs)
      P:set_visible_end_node(j, ve)
      seen = seen + 1
    end
  end
  return seen, changed
end

function M.path_view_fix(store, why)
  if not M._mp_active or type(store) ~= "table" then return end
  local vc = store.visible_coords
  local ok, seen, changed = pcall(M.path_view_canon, package.loaded["path_db"], vc)
  if not ok then
    log.error("[PATH_VIEW] %s: path nodes not set: %s", tostring(why), tostring(seen))
  elseif seen ~= nil then
    log.info("[PATH_VIEW] %s %s: path nodes from a 16:9 view on %d paths, %d changed "
      .. "(this screen's view %d..%d)", M._is_host and "host" or "client", tostring(why), seen,
      changed, math.floor(vc.left), math.floor(vc.right))
  end
end

-- game:restart (TASK-292): sys.level:init runs E:load again (all/systems.lua:63),
-- which drops and re-requires script_utils, the scripts and the templates
-- (all/entity_db.lua:12-26), so the wraps on those tables are gone. This puts
-- them on the new ones, from the restart branch of game-start. Each install
-- skips a table that has its wrap already, so nothing is wrapped twice. The
-- attempt's own state is reset in that branch (bm.reset, revive verdicts,
-- pixie picks, the tally the teleport counts live in).
function M.rewrap_after_restart()
  if not M._hooks_installed or not M._mp_active then return end
  M.path_view_fix(M._lockstep and M._lockstep.store, "restart")   -- TASK-699
  local SU = scripts_su()
  local su_new = type(SU) == "table" and SU._mp_original_y_soldier_revive == nil
  local rev_ok, rev = pcall(install_revive_hook)
  if not M._is_host then pcall(M.install_wait_blocker_hook) end   -- TASK-656 (E:load drops SU)
  if not M._is_host then pcall(M.install_lifesteal_hook) end   -- TASK-655 (new templates)
  local hr_ok, hr = pcall(HR.install_hero_respawn_hook)
  local bm_ok, bm = pcall(function() return HR.bm().install(SU) end)
  local tpm_ok, tpm = pcall(install_tpm_hooks)
  local pp_ok, pp = true, 0
  local sp = "n/a"   -- TASK-418: the client's special-roll hooks
  local dn = "n/a"   -- TASK-419: the host's dance target hook
  local rl = "n/a"   -- TASK-543: the client's shooting-loop end
  if M._is_host then
    local dn_ok, dn_on = pcall(HR.install_dance_hook)
    dn = dn_ok and tostring(dn_on) or "error"
  else
    pp_ok, pp = pcall(BL.install_pickpocket_hooks)
    local sp_ok, sp_on = pcall(HR.install_special_hooks)
    sp = sp_ok and tostring(sp_on) or "error"
    local rl_ok, rl_on = pcall(M.install_rng_loop_hook)
    rl = rl_ok and tostring(rl_on) or "error"
  end
  log.info("[RETRY_HOOKS] %s rewrap after restart: script_utils=%s revive=%s respawn=%s "
    .. "tentacle_blocks=%s teleports=%s pickpocket=%s specials=%s dance=%s "
    .. "range_loop=%s (TASK-292)",
    M._is_host and "host" or "client", su_new and "new" or "same",
    tostring(rev_ok and rev), tostring(hr_ok and hr), tostring(bm_ok and bm),
    tostring(tpm_ok and tpm or "error"), tostring(pp_ok and pp or "error"), sp, dn, rl)
end

-- Client: queue the host's teleport on its enemy copy now (held to tick k,
-- or on arrival). Only a live host-spawned enemy under its host id.
function M.apply_tpm(ev, store, t)
  if t ~= nil then
    tpm_count(t == ev.k and "tpm_on_time" or "tpm_late")
  end
  -- S483-1 (TASK-487), as apply_enemy_buff's S92-1: the target is read from
  -- store and the modifier queued into simulation's, so both must be one.
  local simulation = M._lockstep and M._lockstep.simulation
  if type(simulation) ~= "table" or simulation.store ~= store then
    tpm_count("tpm_store_gap")
    return
  end
  local target = store.entities[ev.eid]
  if type(target) ~= "table" or not target.enemy or not target._host_spawned
      or type(target.health) ~= "table" or target.health.dead or target.pending_removal then
    tpm_count("tpm_gone")
    local why = type(target) ~= "table" and "none" or not target.enemy and "not_enemy"
      or not target._host_spawned and "local" or type(target.health) ~= "table" and "no_health"
      or target.health.dead and "dead" or "removing"
    M.tpm_apply_log("tpm_log_gone", ev.tmpl, ev.eid, ev.k,
      " gone=" .. why .. " at=" .. tostring(store.tick))
    return
  end
  if not BL.tpm_budget_take(store.tick_ts, M.ITEM_TPM_TEMPLATES[ev.tmpl] == true) then
    tpm_count("tpm_budget")
    return
  end
  if M.TPM_JUMPS[ev.tmpl] then   -- TASK-499: a boss jump, no modifier
    BL.jump_keep(ev, target, store)
    return
  end
  if M.TPM_UNTIMED[ev.tmpl] and not BL.teleport_target_ok(target, store) then
    tpm_count("tpm_busy")   -- TASK-487 (TASK-483 review note 1)
    return
  end
  local E = package.loaded["entity_db"]
  local known = E and (type(E.entities) ~= "table" or E.entities[ev.tmpl] ~= nil)
  local m = known and E:create_entity(ev.tmpl)
  if type(m) ~= "table" or type(m.modifier) ~= "table" then
    tpm_count("tpm_gone")
    return
  end
  if ev.no ~= nil and not BL.tpm_no_ok(m, ev.no) then
    tpm_count("tpm_bad_no")
    return
  end
  if M.TPM_DEST_TEMPLATES[ev.tmpl] then   -- TASK-443n: a node of this level's paths
    if not M.tpm_dest_ok(ev.dpi, ev.dspi, ev.dni, package.loaded["path_db"] or false,
        ev.tmpl) then
      tpm_count("tpm_bad_dest")
      return
    end
    -- S443n-1; a teleport (TASK-720) passed teleport_target_ok above.
    if not M.TPM_UNTIMED[ev.tmpl] and not BL.maze_target_ok(target, ev.tmpl, store) then
      tpm_count("tpm_bad_target")
      return
    end
    m.dest_pi, m.dest_spi, m.dest_ni = ev.dpi, ev.dspi, ev.dni
  end
  m.modifier.target_id = ev.eid
  if ev.no ~= nil then tpm_pin(m, ev.no) end
  if ev.du ~= nil then m.modifier.duration = ev.du end
  if ev.sf ~= nil then m.speed_factor = ev.sf end   -- TASK-700, checked on arrival
  -- S443n-2: a stun or maze whose template duration this side lacks (nil
  -- until the hero's level_up(initial)) would throw in its update and stay.
  if not M.TPM_UNTIMED[ev.tmpl] and not finite_number(m.modifier.duration) then
    tpm_count("tpm_no_duration")
    return
  end
  if ev.nf ~= nil then m.nodes_offset = ev.nf end   -- TASK-337a-3, checked on arrival
  if M.TPM_ROLL_PINS[ev.tmpl] then M.TPM_ROLL_PINS[ev.tmpl](m, ev.eid, E, target) end   -- 445b
  -- TASK-521: a flight only on a copy of its own template that the take-off can write on.
  local tko = M.TAKEOFF_MODS[ev.tmpl] and BL.takeoff_action(target, ev.tmpl)
  if M.TAKEOFF_MODS[ev.tmpl] and not tko then
    tpm_count("tpm_bad_target")
    return
  end
  -- S521-1: not on a copy in the air or landing (the air prefix stays until the
  -- land anim ends, :4489-4507): its mod's remove would run the land branch on
  -- the ground. An honest copy is in the air at k only after an earlier flight.
  local tsp = tko and target.render.sprites[1]
  if tsp and tsp.prefix == tsp.prefix_air then
    M._tally.tko_air = (M._tally.tko_air or 0) + 1
    tpm_count("tpm_bad_target")
    return
  end
  m._mp_host_tpm = true
  m._mp_filtered = true   -- as a proj copy: past host_authority's insert filter
  if not HR.queue_host_copy(simulation, m) then return end
  if M.TPM_CLEARS[ev.tmpl] then BL.tpm_clear_mods(store, target) end   -- TASK-443n2
  if tko then BL.copy_takeoff(target, tko, store) end   -- TASK-521
  tpm_count("tpm_applied")
  tpm_count("tpm_applied:" .. ev.tmpl)
  M.tpm_apply_log("tpm_log:" .. ev.tmpl, ev.tmpl, ev.eid, ev.k, " at=" .. tostring(store.tick))
  log.debug("[ALTER_REALITY] client queued %s on id=%d at tick %s (host k=%d)", ev.tmpl,
    ev.eid, tostring(store.tick), ev.k)
end

-- Client: hold a tpm to the health pass of tick k (release_bucket), or apply
-- it now: k reached (late), no health hook, outside the trust window, or a
-- full hold (early).
local function hold_tpm(ev, store)
  local now = store.tick or 0
  if ev.k <= now then
    tpm_count("tpm_late")
    return false
  end
  if not death_sync_active(store) or not k_in_window(ev.k, now)
      or M._held_n >= M.MAX_HELD_HP_EVENTS or M._held_roll_n >= M.MAX_HELD_ROLLS then
    tpm_count("tpm_early")
    return false
  end
  local held = M.held_copy(ev)   -- TASK-364
  if not held then
    M.held_bad(ev)
    return false
  end
  if M._released_upto == nil then M._released_upto = now end
  local due = ev.k
  if due <= M._released_upto then due = M._released_upto + 1 end
  local bucket = M._held_hp[due]
  if not bucket then
    bucket = {}
    M._held_hp[due] = bucket
  end
  bucket[#bucket + 1] = held
  M._held_n = M._held_n + 1
  M._held_roll_n = M._held_roll_n + 1
  return true
end

-- Client: a held anim/proj event, released in the health pass of tick t
-- (release_bucket, TASK-235).
function M.play_held_visual(ev, store, t)
  local c = M._vis_stats[ev.t]
  if ev.k == t then
    c.on_time = c.on_time + 1
  else
    c.late = c.late + 1
    if t - ev.k > c.max_late then c.max_late = t - ev.k end
  end
  local E, U, SU, orig_anim_start = visual_refs()
  if ev.t == "anim" then
    apply_anim_event(ev, store, U, orig_anim_start)
  else
    apply_proj_event(ev, store, M._lockstep and M._lockstep.simulation, E, SU)
  end
end

function M.apply_events(cmd_data, store, simulation)
  if type(cmd_data) ~= "table" then return end
  if type(cmd_data.ev) ~= "table" then return drop_bad_batch("ev") end
  if not store or not store.entities then return end
  if not finite_or_nil(cmd_data.seq) then return drop_bad_batch("seq") end

  -- Sequence check
  if cmd_data.seq and cmd_data.seq <= M._last_replay_seq then
    return  -- Stale batch, drop it
  end
  if cmd_data.seq then
    M._last_replay_seq = cmd_data.seq
  end

  M._events_received = M._events_received + #cmd_data.ev

  -- Host tick at send time, before its events are held (TASK-026).
  if death_sync_active(store) then
    note_host_tick(cmd_data.ht, store.tick or 0)
  end

  local E, U, SU, orig_anim_start = visual_refs()

  -- Process events in order
  local fx_n = 0   -- fx events in this batch (TASK-075 cap)
  for _, ev in ipairs(cmd_data.ev) do
    pcall(function()
      if not event_ok(ev) then
        M._bad_events = M._bad_events + 1
        if M._bad_events <= M.BAD_EVENT_LOG_MAX then
          log.info("Dropped host combat event with a bad field (bad total=%d)", M._bad_events)
        end
        return
      end
      if ev.t == "anim" or ev.t == "proj" then
        -- Held to the host tick k, or played now (TASK-235).
        if hold_visual_event(ev, store) then return end
        if ev.t == "anim" then
          apply_anim_event(ev, store, U, orig_anim_start)
        else
          apply_proj_event(ev, store, simulation, E, SU)
        end

      elseif ev.t == "dmg" or ev.t == "heal" or ev.t == "die" then
        -- Host HP value / death. Held until the client's health pass of the
        -- host's tick ev.k (TASK-026); otherwise applied now, and a death
        -- applied now is marked so the death gate does not hold it.
        if not hold_hp_event(ev, store) then
          apply_on_arrival(ev, store)
        end

      elseif ev.t == "ecast" then
        -- An allowlisted enemy cast animation (TASK-093).
        apply_cast(ev, store)

      elseif ev.t == "rng" then
        -- A ranged enemy stops for, or walks on from, a soldier (TASK-116).
        apply_rng_event(ev, store)

      elseif ev.t == "bsig" then
        -- The level boss's next phase (TASK-129).
        apply_boss_signal(ev, store)

      elseif ev.t == "jdy" then
        -- J.T.'s dying (TASK-120).
        apply_jt_dying(ev, store)

      elseif ev.t == "est" then
        -- A sleeper's wake or a boss hold (TASK-272).
        HR.apply_est(ev, store)

      elseif ev.t == "pblk" then
        -- A blighter's plant block (TASK-280).
        HR.apply_pblk(ev, store)

      elseif ev.t == "rev" then
        -- The host's revive roll for a barrack soldier (TASK-245).
        apply_revive_verdict(ev, store)

      elseif ev.t == "hrv" then
        -- A listed hero's revive roll (TASK-251).
        HR.apply_hero_verdict(ev, store)

      elseif ev.t == "srv" then
        -- A barrack soldier another script revived (TASK-251), held to its tick.
        if not HR.hold_srv(ev, store) then M.apply_srv(ev, store, nil) end

      elseif ev.t == "tpk" then
        -- Towers an enemy picked, the host's (TASK-251 gap 5c).
        BL.tpk_keep(ev, store)

      elseif ev.t == "pxp" then
        -- A pixie tower's pick, the host's (TASK-251 gap 5).
        BL.px_keep(ev, store)

      elseif ev.t == "blk" then
        -- An enemy's blink, the host's roll (TASK-251 gap 4).
        BL.keep(ev, store)

      elseif ev.t == "chg" then
        -- An enemy's charge start, the host's (TASK-549).
        M.charge_keep(ev, store)

      elseif ev.t == "pop" then
        -- A host damage pop (TASK-414), held to its tick.
        if not M.hold_pop(ev, store) then M.pop_apply_safe(ev, store) end

      elseif ev.t == "tpm" then
        -- The host's alter-reality teleport (TASK-251), held to its tick.
        if not hold_tpm(ev, store) then M.apply_tpm(ev, store, nil) end

      elseif ev.t == "bmr" then
        -- A Frontiers boss's teleport, tentacle or tower block (TASK-275).
        HR.bm().apply(M, ev, store)

      elseif ev.t == "vmr" then
        -- A host modifier on an enemy, or a hero visual (TASK-275).
        HR.vm().apply(M, ev, store)

      elseif ev.t == "seal" then
        -- The host's power seal, held to its tick (TASK-299).
        HR.ps().apply(M, ev, store)

      elseif ev.t == "lph" then
        -- A Frontiers level script's enemy phase (TASK-172).
        apply_level_phase(ev, store)

      elseif ev.t == "fx" then
        -- A host skill visual (TASK-075): a copy that draws, nothing else.
        fx_n = fx_n + 1
        if M.hold_fx(ev, store) then
          return   -- W23B-03: drawn at its host tick (release_bucket)
        elseif ev.tmpl ~= M.EGG_TEMPLATE then
          apply_fx(ev, store, simulation, E, U, fx_n)
        else
          -- Counted for the level-end egg line (TASK-114): shown, or not
          -- placed with fx_drop's reason ("error" if apply_fx threw).
          local t, dropped = M._tally, M._fx.dropped
          M._fx_drop_why = nil
          local ok, err = pcall(apply_fx, ev, store, simulation, E, U, fx_n)
          local why = not ok and "error" or (M._fx.dropped > dropped and M._fx_drop_why)
          if why then
            t.eggs_not_placed = t.eggs_not_placed + 1
            t.egg_why[why] = (t.egg_why[why] or 0) + 1
          else
            t.eggs_shown = t.eggs_shown + 1
          end
          if not ok then error(err, 0) end
        end

      elseif ev.t == "fxr" then
        apply_fxr(ev, store, simulation, E)
      end
    end)
  end

  -- Log periodically
  if M._events_received <= 50 or M._events_received % 200 == 0 then
    log.info("Applied combat_events batch seq=%d (%d events, total=%d)",
      cmd_data.seq or 0, #cmd_data.ev, M._events_received)
  end
end

--------------------------------------------------------------------------------
-- Init / Update / Reset
--------------------------------------------------------------------------------

function M.init(lockstep_ref)
  M._lockstep = lockstep_ref
  M._is_host = lockstep_ref and lockstep_ref.is_host or false
  M._mp_active = lockstep_ref and lockstep_ref.lobby_ready or false
  M._event_queue = {}
  M._seq = 0
  M._last_send = 0
  M._hooks_installed = false
  M._prev_hp = {}
  M._hero_hit_seen, M._hero_hit_buf = {}, {}   -- TASK-346, level entry
  M._hero_hit_cn = 0                            -- TASK-478
  M._replay_queue = {}
  M._last_replay_seq = 0
  M._bad_events = 0
  M._events_sent = 0
  M._events_received = 0
  M._batches_sent = 0
  -- Soldier death info lines re-arm at level entry only, not in reset(),
  -- which one host start_battle triggers (security S64-2).
  M._soldier_log_n = 0
  M._freeze_walking = 0
  M._freeze_set = 0
  M._freeze_log_n = 0
  M._hero_anim_log_n = 0   -- [HERO_ANIM] lines (TASK-078), init only like the above
  M._deferred = {}         -- deferred hero skill anims (TASK-081)
  M._stomp_fx = {}         -- pending dwaarp stomp effects (TASK-524)
  M._dash_log_n = 0       -- [HERO_DASH] lines and drops (TASK-083), init only
  M._dash_dropped = 0
  M._script_gold_drops = 0 -- [GOLD_GUARD] main_script lines (TASK-112), init only
  M._mute_log_n = 0        -- [ENEMY_CAST] mute lines (TASK-118, S118-1), init only
  M._copy_kill_log_n = 0   -- [COPY_KILL] lines (TASK-239), init only like the above
  M._held_alive_log_n = 0  -- [DEATH_TICK] held alive lines (TASK-239), init only
  M._late_death_log_n = 0  -- [DEATH_TICK] late death lines (TASK-251); also on restart
  -- Mirror counts, the per-level copy cap, the budget, the id maps and the
  -- log lines start over at level entry only (TASK-075), like the above.
  clear_fx_level()
  reset_death_sync()
  clear_revive_verdicts()
  M._blink_pending, M._blink_pending_n = {}, 0
  M._charge_pending, M._charge_pending_n = {}, 0   -- TASK-549
  M._blk_miss_log_n = 0
  M._px_rej_log_n = 0
  M._pixie_picks, M._pixie_pick_n = {}, 0
  BL.count("tpk_dropped_towers", M.tpk_count_left())   -- W22B-02: before the clear
  M._tower_picks, M._tower_pick_n = {}, 0
  M._lp_cache = nil
  pcall(log_cast_total, "reset")
  pcall(log_boss_total, "reset")
  M._boss_log_n = 0        -- [BOSS_SIGNAL] lines (TASK-129), init only
  pcall(function() HR.bm().reset(M, "reset") end)   -- Frontiers bosses (TASK-275)
  pcall(function() HR.vm().reset(M, "reset") end)   -- host mods, hero visuals (TASK-275)
  pcall(function() HR.ps().reset(M, "reset") end)   -- power seals (TASK-299)
  -- W9: lockstep.init runs after game:init and tick 1, so the level-phase
  -- enemies this level's tick 1 noted (L11's queen) are in already: they stay.
  local level_store = lockstep_ref and lockstep_ref.store
  local function this_store_notes(list, store)   -- in order (no top-level local: 200 cap)
    local keep = {}
    if type(store) ~= "table" then return keep end
    for i = 1, #list do
      if list[i].store == store then keep[#keep + 1] = list[i] end
    end
    return keep
  end
  local tracked = this_store_notes(M._phase_tracked, level_store)
  local waiters = this_store_notes(M._phase_waiters, level_store)
  reset_casts()
  M._phase_tracked, M._phase_waiters = tracked, waiters
  M._phase_stats.tracked, M._phase_stats.waiters = #tracked, #waiters
  if #tracked + #waiters > 0 then
    boss_log("[LEVEL_PHASE] %s kept %d level-entry notes past init", M._is_host and "host"
      or "client", #tracked + #waiters)
  end
  -- The last level's egg and soldier counts if it ended with no victory or
  -- defeat (a quit), then new counts for this level (TASK-114).
  pcall(log_level_tally, "level entry")
  M._tally = new_level_tally()
  M._slot_watch, M._slot_copies, M._slot_copies_n = {}, {}, 0   -- TASK-304
  M.path_view_fix(level_store, "level entry")   -- TASK-699: after game:init's P:load
  log.info("Initialized (is_host=%s, active=%s)", tostring(M._is_host), tostring(M._mp_active))
end

function M.install_hooks(simulation)
  if M._hooks_installed then return end
  if not simulation then return end
  pcall(register_cast_signals)   -- level-end count lines (TASK-093), once per process

  -- Host: capture animation + health events. Client: health hook clears damage_queue.
  if M._is_host then
    local anim_ok = pcall(install_animation_hook)
    local health_ok = pcall(install_health_hook, simulation)
    local rev_ok, rev_on = pcall(install_revive_hook)
    pcall(HR.install_hero_respawn_hook)
    pcall(BL.install_tower_pick_hook)
    pcall(function() HR.bm().install(scripts_su()) end)   -- tentacle blocks (TASK-275)
    pcall(function() HR.vm().install(package.loaded["entity_db"]) end)   -- (TASK-275)
    local dn_ok, dn_on = pcall(HR.install_dance_hook)   -- TASK-419
    log.info("[BLADE_DANCE] host dance targets sent with its hit anims: %s",
      (dn_ok and dn_on) and "installed" or "NOT installed")
    log.info("[REVIVE] host revive verdicts %s (TASK-245)",
      (rev_ok and rev_on) and "installed" or "NOT installed")
    local tpm_ok, tpm_n = pcall(install_tpm_hooks)
    log.info("[ALTER_REALITY] host teleport capture on %s templates (TASK-251)",
      tostring(tpm_ok and tpm_n or "error"))
    if anim_ok and health_ok then
      M._hooks_installed = true
      log.info("Combat event capture hooks installed (host)")
    end
  else
    -- Client: hook health system to clear damage_queue before processing.
    -- ALL damage on client comes from host combat events, not local computation.
    local health_ok = pcall(install_health_hook, simulation)
    local guard_ok, guards = pcall(install_gold_guards, simulation)
    local kill_ok, kill_on = pcall(install_copy_kill_open, simulation)
    local rev_ok, rev_on = pcall(install_revive_hook)
    local wb_ok, wb_on = pcall(M.install_wait_blocker_hook)   -- TASK-656
    log.info("[SWING_LAG] client copy fights start on the host's blocker arrival: %s",
      (wb_ok and wb_on) and "installed" or "NOT installed")
    local ls_ok, ls_n = pcall(M.install_lifesteal_hook)   -- TASK-655
    log.info("[LIFESTEAL] client host copy lifesteal heals skipped on %s templates",
      tostring(ls_ok and ls_n or "error"))
    pcall(HR.install_hero_respawn_hook)
    pcall(BL.install_tower_pick_hook)
    pcall(function() HR.bm().install(scripts_su()) end)   -- tentacle blocks (TASK-275)
    pcall(function() HR.vm().install(package.loaded["entity_db"]) end)   -- (TASK-275)
    local tpm_ok, tpm_n = pcall(install_tpm_hooks)
    local pp_ok, pp_n = pcall(BL.install_pickpocket_hooks)
    local sp_ok, sp_on = pcall(HR.install_special_hooks)   -- TASK-418
    log.info("[BARRACK_SPECIAL] client special rolls off for paladins and barbarians: %s",
      (sp_ok and sp_on) and "installed" or "NOT installed")
    local rl_ok, rl_on = pcall(M.install_rng_loop_hook)   -- TASK-543
    log.info("[RANGED_HOLD] client shooting loops end on the host's clear: %s",
      (rl_ok and rl_on) and "installed" or "NOT installed")
    log.info("[PIXIE] client pickpocket gold undo on %s templates (TASK-251)",
      tostring(pp_ok and pp_n or "error"))
    M._hooks_installed = true
    log.info("Combat events ready (client — health hook=%s)", tostring(health_ok))
    log.info("[GOLD_GUARD] client gold guard installed (health=%s, systems wrapped=%s, "
      .. "lives guard on %s)", tostring(health_ok), tostring(guard_ok and guards or "error"),
      LIVES_GUARD_SYSTEM)
    log.info("[DEATH_TICK] client death tick sync %s (host hp events held to their tick)",
      (health_ok and M._health_system_hooked) and "installed" or "NOT installed")
    log.info("[COPY_KILL] client copy kill guard opens at %s (TASK-239)",
      (kill_ok and kill_on) and "the level system" or "main_script")
    log.info("[REVIVE] client barrack revives wait for the host's roll: %s (TASK-245)",
      (rev_ok and rev_on) and "installed" or "NOT installed")
    log.info("[ALTER_REALITY] client takes host teleports, own refused, on %s templates "
      .. "(TASK-251)", tostring(tpm_ok and tpm_n or "error"))
  end
end

function M.update()
  if not M._lockstep then return end

  M._is_host = M._lockstep.is_host or false
  M._mp_active = M._lockstep.lobby_ready or false

  if not M._mp_active then return end

  -- Install hooks if not yet done
  if not M._hooks_installed and M._lockstep.simulation then
    pcall(M.install_hooks, M._lockstep.simulation)
  end

  -- Host: flush event queue
  if M._is_host then
    local store = M._lockstep.store
    if M._fx_tracked_n > 0 and store and store.entities then
      pcall(check_fx_removals, store)
    end
    pcall(M.flush_events)
  elseif next(M._deferred) ~= nil then
    -- Client: deferred hero skill anims (TASK-081).
    local ok, err = pcall(apply_deferred, M._lockstep.store)
    if not ok then
      M._deferred = {}
      log.error("deferred hero anims failed, cleared: %s", tostring(err))
    end
  end
  if not M._is_host and M._dance_live_n > 0 and M._lockstep.store then
    pcall(HR.dance_expire, M._lockstep.store)   -- TASK-419
  end
  if not M._is_host and M._fx_sig ~= nil and M._lockstep.store then
    pcall(M.fx_sig_tick, M._lockstep.store)   -- W23B-03
  end
  if not M._is_host and next(M._stomp_fx) ~= nil and M._lockstep.store then
    local ok, err = pcall(M.stomp_fx_fire, M._lockstep.store, M._lockstep.simulation)
    if not ok then
      M._stomp_fx = {}
      log.error("[STOMP_FX] dwaarp stomp effects failed, cleared: %s", tostring(err))
    end
  end
end

function M.reset()
  log.info("Resetting combat_events...")

  -- Remove hooks
  pcall(remove_animation_hook)
  if M._lockstep and M._lockstep.simulation then
    pcall(remove_health_hook, M._lockstep.simulation)
    pcall(remove_gold_guards, M._lockstep.simulation)
    pcall(remove_copy_kill_open, M._lockstep.simulation)
  end
  pcall(remove_revive_hook)
  pcall(M.remove_wait_blocker_hook)   -- TASK-656
  pcall(M.remove_lifesteal_hook)   -- TASK-655
  pcall(HR.remove_hero_respawn_hook)
  pcall(HR.remove_special_hooks)   -- TASK-418
  pcall(HR.remove_dance_hook)   -- TASK-419
  pcall(M.remove_rng_loop_hook)   -- TASK-543
  pcall(HR.dance_reset)
  pcall(BL.remove_tower_pick_hook)
  pcall(remove_tpm_hooks)
  pcall(BL.remove_pickpocket_hooks)
  pcall(function() HR.vm().uninstall(package.loaded["entity_db"]) end)   -- TASK-275
  if M._gold_suppressed_count > 0 then
    log.info("[GOLD_GUARD] level total: dropped net %+d local gold in %d changes",
      M._gold_suppressed, M._gold_suppressed_count)
  end
  M._gold_suppressed = 0
  M._gold_suppressed_count = 0
  reset_death_sync()
  clear_revive_verdicts()
  M._blink_pending, M._blink_pending_n = {}, 0
  M._charge_pending, M._charge_pending_n = {}, 0   -- TASK-549
  M._blk_miss_log_n = 0
  M._px_rej_log_n = 0
  M._pixie_picks, M._pixie_pick_n = {}, 0
  BL.count("tpk_dropped_towers", M.tpk_count_left())   -- W22B-02: before the clear
  M._tower_picks, M._tower_pick_n = {}, 0
  M._lp_cache = nil
  -- One line per level, at info: debug lines are never written
  -- (mod/logger.lua M.LEVEL = "info").
  if M._freeze_walking + M._freeze_set > 0 then
    log.info("[ANIM_FREEZE] level total: host-spawned soldier anims walking=%d (no freeze) "
      .. "frozen=%d", M._freeze_walking, M._freeze_set)
  end
  M._freeze_walking = 0
  M._freeze_set = 0
  M._deferred = {}
  M._stomp_fx = {}
  log_fx_total()
  pcall(log_cast_total, "reset")
  pcall(log_boss_total, "reset")
  reset_casts()

  -- Clear state
  M._event_queue = {}
  M._seq = 0
  M._last_send = 0
  M._hooks_installed = false
  M._health_system_hooked = false
  M._original_health_update = nil
  M._prev_hp = {}
  M._replay_queue = {}
  M._last_replay_seq = 0
  M._bad_events = 0
  M._events_sent = 0
  M._events_received = 0
  M._batches_sent = 0

  log.info("Reset complete")
end

-- Client, start of the tick (the level system's wrapper): a host teleport
-- due starts the boss copy's in this tick's main_script (TASK-275).
function M.bm_before_scripts(store)
  local bm = package.loaded["mod.net.boss_mirror"]
  if bm and not M._is_host then bm.before_scripts(M, store) end
end

-------------------------------------------------------------------------------
-- TASK-656 decider: the [SWING_LAG] level-end line, host and client. Nothing
-- is sent. A fight is one host enemy (on the client its copy: _host_spawned,
-- the host's id) with one first blocker. Read around the enemy's resume in
-- target_sync's main_script loop:
--   blk  the tick its enemy.blockers[1] became that blocker (client: the
--        target_sync body's U.block_enemy; host: the soldier's own pick)
--   arr  the first tick the blocker's motion.arrived was seen
--   sw   the first melee attack start: a rise of a melee.attacks[i].ts
--        (y_enemy_melee_attacks writes ma.ts = tick_ts, all/script_utils.lua
--        :3001; the wait before it is SU.y_wait_for_blocker, :2791)
-- Per blocker kind: fights, mean arr-blk, sw-blk and sw-arr in ticks, fights
-- with no swing. Samples: the first fight of each of the SWING_LAG_SAMPLES
-- lowest enemy ids, id:kind:blk/arr/sw (kind h hero, r reinforcement, s
-- soldier, o other, g gone; - none), so host and client rows pair up by id.
-- (a) delivery: the client's blk later than the host's for one id with
-- arr-blk alike; (b) the blocker copy's walk: arr-blk larger here.
-- State lives in M._tally.sl (new at each level entry and restart).
-------------------------------------------------------------------------------
M.SWING_LAG_SAMPLES = 16
M.MAX_SWING_LAG_OPEN = 128   -- fights followed at once; past it new ones wait
M.SWING_LAG_TMPL_MAX = 24   -- templates named per line; past it: "other"

function M.swing_lag_state()
  local t = M._tally
  if type(t.sl) ~= "table" then
    t.sl = {open = {}, n_open = 0, fights = 0, over_cap = 0, by = {}, samples = {},
      n_samples = 0, tm = {}, n_tm = 0, early = 0}
  end
  return t.sl
end

-- The newest melee attack start of e, or -1.
function M.swing_lag_ts(e)
  local m = e.melee
  local best = -1
  if type(m) ~= "table" or type(m.attacks) ~= "table" then return best end
  for _, a in pairs(m.attacks) do
    if type(a) == "table" and type(a.ts) == "number" and a.ts > best then best = a.ts end
  end
  return best
end

function M.swing_lag_kind(b)
  if type(b) ~= "table" then return "g" end
  if b.hero then return "h" end
  if b.reinforcement or b._mp_is_reinforcement then return "r" end
  if b.soldier then return "s" end
  return "o"
end

function M.swing_lag_arrived(f, store, now)
  if f.arr then return end
  local b = store.entities[f.bid]
  local m = type(b) == "table" and b.motion or nil
  if type(m) == "table" and m.arrived then f.arr = now end
end

function M.swing_lag_close(sl, id, f)
  sl.open[id] = nil
  sl.n_open = sl.n_open - 1
  sl.fights = sl.fights + 1
  local k = sl.by[f.kind]
  if not k then
    k = {n = 0, arr_n = 0, arr = 0, sw_n = 0, sw = 0, gap_n = 0, gap = 0}
    sl.by[f.kind] = k
  end
  k.n = k.n + 1
  if f.arr then k.arr_n, k.arr = k.arr_n + 1, k.arr + f.arr - f.blk end
  if f.sw then k.sw_n, k.sw = k.sw_n + 1, k.sw + f.sw - f.blk end
  if f.sw and f.arr then k.gap_n, k.gap = k.gap_n + 1, k.gap + f.sw - f.arr end
  local tn = type(f.tm) == "string" and f.tm or "?"
  local tm = sl.tm[tn]
  if not tm and sl.n_tm >= M.SWING_LAG_TMPL_MAX then
    tn = "other"
    tm = sl.tm[tn]
  end
  if not tm then
    tm = {n = 0, sw_n = 0, sw = 0}
    sl.tm[tn], sl.n_tm = tm, sl.n_tm + 1
  end
  tm.n = tm.n + 1
  if f.sw then tm.sw_n, tm.sw = tm.sw_n + 1, tm.sw + f.sw - f.blk end
  if sl.samples[id] then return end
  if sl.n_samples < M.SWING_LAG_SAMPLES then
    sl.n_samples = sl.n_samples + 1
  else
    local hi
    for sid in pairs(sl.samples) do if not hi or sid > hi then hi = sid end end
    if not hi or hi < id then return end
    sl.samples[hi] = nil
  end
  sl.samples[id] = string.format("%d:%s:%d/%s/%s", id, f.kind, f.blk,
    f.arr and tostring(f.arr) or "-", f.sw and tostring(f.sw) or "-")
end

-- S656-1 (TASK-692): at the cap, the open fights whose enemy left the store
-- (an exit at the goal line never resumes dead) or is dead close first, so
-- stale fights cannot fill it. At most one sweep a tick (O(cap)). Each id
-- closes once here, so the close order changes no count or sample.
function M.swing_lag_sweep(sl, store, now)
  if sl.swept_at == now then return end
  sl.swept_at = now
  sl.sweeps = (sl.sweeps or 0) + 1
  local ids = {}
  for id in pairs(sl.open) do
    local e = store.entities[id]
    if type(e) ~= "table" or (type(e.health) == "table" and e.health.dead) then
      ids[#ids + 1] = id
    end
  end
  for _, id in ipairs(ids) do M.swing_lag_close(sl, id, sl.open[id]) end
  sl.swept = (sl.swept or 0) + #ids
end

-- Before an enemy's resume, both sides.
function M.swing_lag_before(e, store)
  if not M._mp_active or type(e.enemy) ~= "table" or type(e.id) ~= "number" then return end
  if not M._is_host and not e._host_spawned then return end
  local sl = M.swing_lag_state()
  local f = sl.open[e.id]
  local bl = e.enemy.blockers
  local bid = type(bl) == "table" and bl[1] or nil
  local dead = type(e.health) == "table" and e.health.dead
  if f and (f.bid ~= bid or dead) then
    M.swing_lag_close(sl, e.id, f)
    f = nil
  end
  if f then
    f.mts = M.swing_lag_ts(e)
    return
  end
  if bid == nil or dead then return end
  local now = store.tick or 0
  if sl.n_open >= M.MAX_SWING_LAG_OPEN then M.swing_lag_sweep(sl, store, now) end
  if sl.n_open >= M.MAX_SWING_LAG_OPEN then
    sl.over_cap = sl.over_cap + 1
    return
  end
  f = {bid = bid, blk = now, kind = M.swing_lag_kind(store.entities[bid]),
    mts = M.swing_lag_ts(e), tm = e.template_name}
  sl.open[e.id] = f
  sl.n_open = sl.n_open + 1
  M.swing_lag_arrived(f, store, now)
end

-- After that resume.
function M.swing_lag_after(e, store)
  local sl = M._mp_active and M._tally.sl
  local f = type(sl) == "table" and sl.open[e.id] or nil
  if not f then return end
  local now = store.tick or 0
  M.swing_lag_arrived(f, store, now)
  if not f.sw and M.swing_lag_ts(e) > f.mts then f.sw = now end
end

-- TASK-691 (F13): one line per side, none if no listed holder was seen. Host:
-- the dodges its holders took, by template (every PARRY_MUTE template, 0s
-- too). Client: its copies' own rolls refused, by template; its dodges are
-- the host's, shown by the anim replay (a copy's own can_dodge always says no).
function M.dodge_log(t, reason)
  local host = M._is_host
  local seen = host and t.dodge_holders or t.parry_muted
  if (seen or 0) == 0 then return end
  local by = (host and t.dodge_yes_by or t.dodge_refused_by) or {}
  local parts = {}
  for tn in pairs(M.PARRY_MUTE_TEMPLATES) do
    parts[#parts + 1] = tn .. "=" .. tostring(by[tn] or 0)
  end
  table.sort(parts)
  log.info("[DODGE] %s level end (%s): holders=%d %s %s", host and "host" or "client",
    tostring(reason), seen, host and "dodges taken" or "own rolls refused",
    table.concat(parts, " "))
end

-- log_level_tally: open fights end here; one line per side, none if no fight.
function M.swing_lag_log(t, reason)
  local role = M._is_host and "host" or "client"
  if not M._is_host and (t.parry_muted or 0) > 0 then
    log.info("[PARRY_MUTE] client level end (%s): soldier copies=%d own rolls refused=%d"
      .. " native errors=%d", tostring(reason), t.parry_muted, t.parry_refused or 0,
      t.parry_orig_err or 0)
  end
  M.dodge_log(t, reason)
  if not M._is_host and (t.lifesteal_skipped or 0) > 0 then   -- TASK-655
    log.info("[LIFESTEAL] client level end (%s): host copy heals skipped=%d",
      tostring(reason), t.lifesteal_skipped)
  end
  local sl = t.sl
  if type(sl) ~= "table" then return end
  local ids = {}
  for id in pairs(sl.open) do ids[#ids + 1] = id end
  table.sort(ids)
  for _, id in ipairs(ids) do M.swing_lag_close(sl, id, sl.open[id]) end
  if sl.fights + sl.over_cap == 0 then return end
  local function mean(sum, n) return n > 0 and string.format("%.1f", sum / n) or "-" end
  local kinds = {}
  for k in pairs(sl.by) do kinds[#kinds + 1] = k end
  table.sort(kinds)
  local parts = {}
  for _, k in ipairs(kinds) do
    local s = sl.by[k]
    parts[#parts + 1] = string.format("%s=%d arr+%s sw+%s gap+%s nosw=%d", k, s.n,
      mean(s.arr, s.arr_n), mean(s.sw, s.sw_n), mean(s.gap, s.gap_n), s.n - s.sw_n)
  end
  local sids = {}
  for id in pairs(sl.samples) do sids[#sids + 1] = id end
  table.sort(sids)
  for i, id in ipairs(sids) do sids[i] = sl.samples[id] end
  local tns = {}
  for tn in pairs(sl.tm or {}) do tns[#tns + 1] = tn end
  table.sort(tns)
  local tparts = {}
  for _, tn in ipairs(tns) do
    local s = sl.tm[tn]
    tparts[#tparts + 1] = string.format("%s:%d/%d/+%s", tn, s.n, s.n - s.sw_n,
      mean(s.sw, s.sw_n))
  end
  log.info("[SWING_LAG] %s level end (%s): fights=%d %s over_cap=%d swept=%d early=%d"
    .. " tmpl %s ids %s",
    role, tostring(reason), sl.fights, table.concat(parts, "; "), sl.over_cap,
    sl.swept or 0, sl.early or 0, table.concat(tparts, " "), table.concat(sids, " "))
end

-------------------------------------------------------------------------------
-- TASK-656 (TASK-262 class): a listed soldier copy's dodge (KRO soldier_blade's
-- perfect parry) is the host's only. unit_dodges (all/script_utils.lua
-- :131-147) rolls math.random() <= dodge.chance for every caller on this
-- side: the enemy copy's own swing (y_enemy_melee_attacks :3057; every melee
-- attack has dodge_time fts(4), all/components.lua:592), an arrow copy
-- (all/scripts.lua arrow.update, SU.unit_dodges) and more. A yes sets
-- dodge.active, and the copy's update (kr3 game_scripts soldier_blade :1887)
-- plays its own perfect_parry. Client: dodge.can_dodge, the roll's last test,
-- says no, so this side never sets active; the host's parry comes as its anim
-- event. mod_spider_web's insert rolls on its own (HR.web_insert pins it).
-- TASK-691: KR1 hero_gerald (kr1 game_scripts :1253, its own math.random()
-- for area and F_BOSS hits) and KRO soldier_ewok (kr3 game_templates :20115,
-- writes dodge.last_hit_ts, read by its update for shield_hit) hold a native
-- can_dodge: it still runs (kept on the dodge table), then the copy says no.
-- assassin/mirage/monk/archer have no native can_dodge (research s2 table), so
-- the plain mute applies.
-------------------------------------------------------------------------------
M.PARRY_MUTE_TEMPLATES = {soldier_blade = true, hero_gerald = true, soldier_ewok = true,
  soldier_assassin = true, hero_mirage = true, hero_monk = true, hero_elves_archer = true}

-- TASK-691 (F13): per-template counts for the [DODGE] level-end line.
function M.dodge_count(field, tmpl)
  local t = M._tally
  local by = t[field]
  if type(by) ~= "table" then
    by = {}
    t[field] = by
  end
  local k = tostring(tmpl)
  by[k] = (by[k] or 0) + 1
end

function M.copy_no_dodge(store, this)
  local t = M._tally
  t.parry_refused = (t.parry_refused or 0) + 1
  M.dodge_count("dodge_refused_by", type(this) == "table" and this.template_name)
  return false
end

-- Host: the listed holder's can_dodge counts the yes verdicts. can_dodge is
-- unit_dodges' last test (all/script_utils.lua:138), so a yes is a dodge the
-- host took. The native one's result is returned as is (errors propagate, as
-- before); none native = true, as an absent can_dodge is.
function M.host_dodge_seen(store, this, ...)
  local d = type(this) == "table" and this.dodge or nil
  local orig = type(d) == "table" and d._mp_orig_can_dodge or nil
  local yes = true
  if type(orig) == "function" then yes = orig(store, this, ...) end
  if yes then M.dodge_count("dodge_yes_by", this.template_name) end
  return yes
end

-- The native can_dodge first (an error is counted, not raised), then no.
function M.copy_chain_no_dodge(store, this, ranged_attack, attack, source)
  local d = type(this) == "table" and this.dodge or nil
  local orig = type(d) == "table" and d._mp_orig_can_dodge or nil
  if type(orig) == "function"
      and not pcall(orig, store, this, ranged_attack, attack, source) then
    local t = M._tally
    t.parry_orig_err = (t.parry_orig_err or 0) + 1
  end
  return M.copy_no_dodge(store, this)
end

-- Before the first resume of an entity with a dodge (target_sync's
-- main_script loop), each entity looked at once; client only.
function M.parry_mute(e)
  if not M._mp_active or e._mp_parry_seen then return end
  e._mp_parry_seen = true
  local d = e.dodge
  if not (M.PARRY_MUTE_TEMPLATES[e.template_name] and (e.soldier or e.hero)
      and type(d) == "table") then
    return
  end
  local cd = d.can_dodge
  if M._is_host then   -- TASK-691 (F13): count only, the verdict is the game's
    if cd == M.host_dodge_seen then return end
    if type(cd) == "function" then d._mp_orig_can_dodge = cd end
    d.can_dodge = M.host_dodge_seen
    local t = M._tally
    t.dodge_holders = (t.dodge_holders or 0) + 1
    return
  end
  if cd == M.copy_chain_no_dodge or cd == M.copy_no_dodge then return end
  if type(cd) == "function" then
    d._mp_orig_can_dodge = cd
    d.can_dodge = M.copy_chain_no_dodge
  else
    d.can_dodge = M.copy_no_dodge
  end
  local t = M._tally
  t.parry_muted = (t.parry_muted or 0) + 1
end

-- For net/boss_mirror.lua (TASK-275).
M.push_event, M.k_in_window, M.holder_ok = push_event, k_in_window, holder_ok

return M
