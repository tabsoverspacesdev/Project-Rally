-- coop/xhero.lua — a ported hero (mod/content/xgame_heroes.lua) at a KR1
-- level's spawn (TASK-360b; docs/design/cross-game-heroes.md L2, L3, P5;
-- SENTINEL-167 N-2, TASK-360 Log).
--
-- The content modules are only read when already loaded (mod/init.lua loads
-- them in a One Kingdom with Frontiers only), never required here: in any
-- other session no template is ported and every function says so.
--   M.home(t)           the home game ("kr2") of a ported template, else nil
--   M.spawn_refused(t)  N-2 rule 2: nil when t is not ported, or when its set
--                       copied t into KR1's db at this level (set_names
--                       of an enabled loader instance); else why not (a
--                       fixed text)
--   M.start_status(t, record, store)  the L2/L3 status of a ported hero
--                       (in a KR1 stage: TASK-480, its saved level and skills)
--   M.line(e, store)    the design's XHERO line of a ported hero entity
--   M.fresh_start(t)    true for a ported hero in a KR1 stage (design L8)
--   M.saved_line(e, pid)  TASK-480's HERO START line of such a hero
--   M.watch_level_ups(e)  K2-K4: its in-stage level-ups raise its skills
-- The pick side of N-2 (rule 1, this side's set_list has the set) is
-- mod/coop/hero_picks.lua ported_ok, read by command_exec. Every name used
-- comes from the roster row found by the exact template; no path is built.
local log = require("mod.logger").get("XHERO")

local M = {}

-- The design's log names of the home games (cross-game-heroes "How to test").
M.HOME_NAMES = { kr1 = "kr1", kr2 = "krf", kr3 = "kro" }

local function heroes_mod()
  local h = package.loaded["mod.content.xgame_heroes"]
  return type(h) == "table" and h or nil
end

local function loader_mod()
  local l = package.loaded["mod.content.xgame_loader"]
  return type(l) == "table" and l or nil
end

-- TASK-446 (B3, as xgame_heroes row_here): a row with `hosts` (a set of
-- KR_GAME names) is ported only in those games; KR1's Gerald is native in KR1.
-- TASK-482: never in its own game (Alric in KRF after a fuse switch), as
-- hero_picks.ported_ok.
local function row_here(row)
  if row.game == rawget(_G, "KR_GAME") then return false end
  return row.hosts == nil
    or type(row.hosts) == "table" and row.hosts[rawget(_G, "KR_GAME")] == true
end

-- t's roster row (exact id) in the running game, or nil.
local function row_of(t)
  local h = heroes_mod()
  if type(t) ~= "string" or not h or type(h.ROSTER) ~= "table" then return nil end
  for _, row in ipairs(h.ROSTER) do
    if type(row) == "table" and row.id == t and row_here(row) then return row end
  end
  return nil
end

local function listed(list, name)
  for _, v in ipairs(type(list) == "table" and list or {}) do
    if v == name then return true end
  end
  return false
end

function M.home(t)
  local row = row_of(t)
  return row and row.game or nil
end

-- True while a KR1 stage runs (game_profile, as host_authority kr1_levels).
local function in_kr1()
  local ok, gp = pcall(require, "mod.coop.game_profile")
  return ok and type(gp) == "table" and type(gp.is_kr1) == "function" and gp.is_kr1() == true
end

-- A KRF or KRO hero in a KR1 stage (design L8: its in-stage level-ups grow
-- its skills). TASK-480 (owner decision 2026-12-18 ~23:25) replaced L8 K1:
-- it starts at its saved level, not 1 (start_status). KRF and KRO stages
-- keep L2/L3.
function M.fresh_start(t)
  return M.home(t) ~= nil and in_kr1()
end

-- The floor level of any hero in this stage, design X3 (TASK-702, replacing
-- L3 and TASK-480's floor of 1 in KR1): xgame_heroes.stage_floor of the
-- running game, KR1's ceil(stage x 10 / 26) in a KR1 stage, else the running
-- game's own GS.hero_level_expected[stage] (KRF game_settings :51, KRO :54),
-- 1 when the stage has none. `game` (the hero's home) no longer matters.
local function stage_floor(h, game, store)
  local idx = type(store) == "table" and store.level_idx or 1
  local running = in_kr1() and "kr1" or rawget(_G, "KR_GAME")
  return h.stage_floor(idx, running, package.loaded["game_settings"])
end

-- KR1's hero_xp_thresholds (kr1/game_settings.lua:61-71): a KR1 hero's
-- record level abroad (TASK-702 R1 keeps that xp; X1).
local KR1_THRESHOLDS = { 300, 900, 2000, 4000, 8000, 12000, 16000, 20000, 26000 }

local function kr1_record_level(record, top)
  local xp = tonumber(type(record) == "table" and record.xp or nil)
  if not xp or xp ~= xp then return 1 end
  for i, t in ipairs(KR1_THRESHOLDS) do
    if t > xp then return i end
  end
  return top
end

-- X3 (TASK-702): [store] = {[template] = {start = xp, home = record xp}},
-- the start of a ported hero the floor raised above its record (host side:
-- every spawn reads start_status there). save_sync record_ported reads it
-- (M.floor_start) so the floor never raises the home record.
M._floor_starts = setmetatable({}, { __mode = "k" })

local function note_floor_start(store, t, start, record)
  if type(store) ~= "table" then return end
  local all = M._floor_starts[store] or {}
  M._floor_starts[store] = all
  all[t] = { start = start, home = tonumber(type(record) == "table" and record.xp or nil) or 0 }
end

-- {start, home} of ported hero t's floor start in store, or nil.
function M.floor_start(store, t)
  local all = type(store) == "table" and M._floor_starts[store] or nil
  return all and all[t] or nil
end

-- TASK-446: t's set may sit in any loader instance (xgame_loader.instances:
-- the Frontiers module, then each M.new one, e.g. KR1's own tree). Only an
-- enabled instance whose set_names lists t this level lets it spawn; the
-- set name is the roster row's, never a packet's.
function M.spawn_refused(t)
  local row = row_of(t)
  if not row then return nil end
  local l = loader_mod()
  if not (l and type(l.instances) == "function") then return "no loader" end
  local ok, list = pcall(l.instances)
  if not (ok and type(list) == "table") then return "no loader" end
  for _, inst in ipairs(list) do
    if type(inst) == "table" and inst.enabled == true and type(inst.set_names) == "function" then
      local got, names = pcall(inst.set_names, row.set)
      if got and listed(names, t) then return nil end
    end
  end
  return "its set is not in this level"
end

-- TASK-508: the most xp a carry may hold (hero_picks XP_MAX).
local CARRY_MAX = 10000000

-- TASK-508: the KR1-curve xp this hero ended its last KR1 level of the
-- session with (record.kr1_xp, the host's hero_picks carry) and the level it
-- gives on th (as hero_spawn reads a level back), when above xp; else nil.
local function kr1_carry(record, xp, th)
  local c = type(record) == "table" and record.kr1_xp or nil
  if type(c) ~= "number" or c ~= math.floor(c) or c <= (tonumber(xp) or 0)
      or c > CARRY_MAX then
    return nil
  end
  local lv = 1
  for i, x in ipairs(type(th) == "table" and th or {}) do
    if type(x) == "number" and c >= x then lv = i + 1 end
  end
  return c, lv
end

-- TASK-508: the skills a hero that grows (K2, watch_level_ups: it started its
-- first KR1 level at 1) has reached at level `level`: from `skills` (level
-- 1's), each level-up 2..level as grow() runs it (one level at a time, the
-- room skills less KRO's ultimate). A single skill_levels call at `level`
-- can spend the points in another order.
local function grown_skills(h, tpl_skills, game, skills, level)
  local room = {}
  for name, s in pairs(tpl_skills) do
    if type(s) == "table" and name ~= M.ULTIMATE then room[name] = s end
  end
  local out = {}
  for name, lv in pairs(skills) do out[name] = lv end
  for n = 2, level do
    for name, lv in pairs(h.skill_levels(room, n, game, out)) do out[name] = lv end
  end
  return out
end

-- The status a ported hero starts this level with (design rev 2 L2/L3, the
-- studio default while owner call 1 is open): `record` is the status its
-- player sent with the pick (lockstep.send_hero_select reads it from the
-- map's save: on Frontiers' map the hero's home record; command_exec keeps
-- that record when a pick of the same hero comes again from KR1's map),
-- read on the home curve; nil or xp 0 counts as no record. Raised to the
-- stage floor of store.level_idx (X3, stage_floor). Returns {xp, skills} with
-- xp on the running curve, the level, and "record" or "floor"; nil when t is
-- not ported, not in the running db, or on any error. Never throws. In a KR1
-- stage (X2, TASK-480) a hero at its record's level keeps the skills as
-- bought (no unspent point spent); one the floor lifted gets its free points
-- spent round robin for this stage, and its start is noted (floor_start) so
-- the record is never raised by it. `record` is the status
-- the caller found for that player (hero_spawn: _peer_hero_statuses[pid],
-- from the player's own hero_select). A KR1 hero
-- abroad (X1, TASK-702 R1 keeps its xp) starts at its KR1 record's level
-- (KR1's curve), at least the floor; its skills list is empty (its bought
-- ranks need hero_save.kr1_apply on the entity, hero_spawn's step).
-- TASK-508: in a KR1 stage, a record's kr1_xp above that start is the start
-- (xp exact, its level). Its skills are the ones it had reached there: as
-- bought for a record above level 1 (never watched), else grown to that
-- level (grown_skills).
function M.start_status(t, record, store)
  local game, h = M.home(t), heroes_mod()
  if not game then return nil end
  local ok, status, level, from = pcall(function()
    local E = package.loaded["entity_db"]
    local GS = package.loaded["game_settings"]
    local tpl = type(E) == "table" and type(E.entities) == "table" and E.entities[t] or nil
    if type(tpl) ~= "table" or type(tpl.hero) ~= "table" then return nil end
    local floor = stage_floor(h, game, store)
    local th = type(GS) == "table" and GS.hero_xp_thresholds or nil
    local st, lv = h.start_status(tpl.hero.skills, game, record, floor, th)
    if game == "kr1" then   -- X1: its KR1 record's level, at least the floor
      local klv = math.max(kr1_record_level(record, h.MAX_LEVEL), lv)
      local kxp = klv > 1 and type(th) == "table" and tonumber(th[klv - 1]) or nil
      if klv > lv and kxp then st.xp, lv = kxp, klv end
      return st, lv, lv > floor and "record" or "floor"
    end
    local rec_lv = type(record) == "table" and h.record_level(record.xp, game) or 1
    -- X3: the floor lifted it (its free points spent round robin by
    -- h.start_status, for this stage only).
    local raised = lv > rec_lv
    if in_kr1() then   -- level 1's budget is 0 points: only the bought levels (max 3)
      if not raised then   -- X2: at its record's level, the skills as bought
        st.skills = h.skill_levels(tpl.hero.skills, 1, game,
          type(record) == "table" and record.skills or nil)
      end
      local cxp, clv = kr1_carry(record, st.xp, th)
      if cxp then
        clv = math.min(clv, h.MAX_LEVEL)
        if lv == 1 then st.skills = grown_skills(h, tpl.hero.skills, game, st.skills, clv) end
        st.xp, lv = cxp, clv
        return st, lv, lv > floor and "record" or "floor"
      end
      if raised then note_floor_start(store, t, st.xp, record) end
    end
    return st, lv, rec_lv > floor and "record" or "floor"
  end)
  if not ok or type(status) ~= "table" then return nil end
  return status, level, from
end

-- The design's level-start line ("How to test") of ported hero entity `e`
-- in KR1's store, or nil (not ported, no level, any error). lvl is the
-- entity's own level, and a client's copy carries the host's
-- (host_authority hlv), so host and client write the same line. from is
-- "record" when lvl is above the floor of store.level_idx (start_status
-- raises a lower record to the floor), else "floor". Fixed in KR1:
-- tag=none (the template is untagged, no KR1 clash, 360a), owner=own (no
-- temp unlock is built, design P3/L6), scale=1.00/1.00 (B2: every pair into
-- KR1 is 1.00), p3=none (U2: no ultimate abroad). Never throws.
function M.line(e, store)
  local t = type(e) == "table" and e.template_name or nil
  local game, h = M.home(t), heroes_mod()
  if not game then return nil end
  local ok, text = pcall(function()
    local lvl = type(e.hero) == "table" and tonumber(e.hero.level) or nil
    if not lvl then return nil end
    local floor = stage_floor(h, game, store)
    return string.format("XHERO %s home=%s tag=none lvl=%d from=%s owner=own"
      .. " scale=1.00/1.00 p3=none", t, M.HOME_NAMES[game] or "?", lvl,
      lvl > floor and "record" or "floor")
  end)
  return ok and text or nil
end

--------------------------------------------------------------------------------
-- In-stage growth (design L8 K2-K4, "Ported hero skills in KR1")
--
-- A KRF hero's level_up raises stats only; only its insert's call (`initial`)
-- turns a skill on (kr2 game_scripts hero_mirage.level_up :10915-10968). K2:
-- after each level-up to level n the skills become xgame_heroes.skill_levels
-- (room skills, n, home game, current levels); KRO's ultimate is left out
-- (U2). K3: what level_up(initial) does for the raised skills is put on the
-- live hero. The level_up runs on two scratch copies of the hero template at
-- level n with `initial` (old skills, new skills) while E's template lookups
-- read copies of the stage's first-seen templates. Every value that differs
-- is written: on the hero as the difference (its mods may have moved a
-- number since), on a template as the new value. Both sides run it from the
-- same level, which the client takes from the host (host_state xp,
-- command_exec follow_host_level), so the lists match; K4 logs them. A
-- client copy keeps its switches (host_authority SWITCH_KEEP/CHANCES): it
-- never fights.
--------------------------------------------------------------------------------

M.ULTIMATE = "ultimate"   -- KRO's ultimate skill (kr3 game_templates hero_*.hero.skills)
-- host_authority's lists, used when it is not loaded (stub tests).
local SWITCH_KEEP = { render = true, tween = true, ui = true, health_bar = true, burrow = true }
local SWITCH_CHANCES = { "dodge", "revive" }

local function is_client()
  local ls = package.loaded["mod.net.lockstep"]
  return type(ls) == "table" and ls.lobby_ready and not ls.is_host or false
end

-- A client copy's switch (host_authority hold_switches): `disabled` outside
-- the kept components, `chance` of dodge and revive.
local function held_switch(top, key)
  local ha = package.loaded["mod.net.host_authority"]
  local keep = type(ha) == "table" and type(ha.SWITCH_KEEP) == "table" and ha.SWITCH_KEEP
    or SWITCH_KEEP
  local chances = type(ha) == "table" and type(ha.SWITCH_CHANCES) == "table"
    and ha.SWITCH_CHANCES or SWITCH_CHANCES
  if key == "disabled" then return not keep[top] end
  if key == "chance" then return listed(chances, top) end
  return false
end

local function deep_copy(v, seen)
  if type(v) ~= "table" then return v end
  if seen[v] then return seen[v] end
  local out = {}
  seen[v] = out
  for k, x in pairs(v) do out[k] = deep_copy(x, seen) end
  return out
end

-- First-seen templates of a stage, keyed by its E.entities (E:load makes a
-- new one each level): {name = copy}.
local first_seen = setmetatable({}, { __mode = "k" })

-- tpl's level_up(initial) on a copy at `level` with skill levels `levels`,
-- E.entities pointed at fresh copies of the first-seen templates while it
-- runs (entity_db:get_template reads self.entities, all/entity_db.lua:189).
-- Returns the hero copy and {name = template copy} of what it looked up.
local function probe(E, tpl, level, levels, store)
  local real = E.entities
  local first = first_seen[real] or {}
  first_seen[real] = first
  local copies = {}
  local view = setmetatable({}, { __index = function(_, name)
    if copies[name] == nil then
      local t = real[name]
      if type(t) ~= "table" then return t end
      if first[name] == nil then first[name] = deep_copy(t, {}) end
      copies[name] = deep_copy(first[name], {})
    end
    return copies[name]
  end })
  local e = deep_copy(tpl, {})
  e.hero.level = level
  for name, lv in pairs(levels) do
    if type(e.hero.skills[name]) == "table" then e.hero.skills[name].level = lv end
  end
  E.entities = view
  local ok, err = pcall(e.hero.fn_level_up, e, store, true)
  E.entities = real
  if not ok then error(err, 0) end
  return e, copies, first
end

-- Every key of a and of b, a's first (each once).
local function union_keys(a, b)
  local keys, seen = {}, {}
  for k in pairs(a) do keys[#keys + 1], seen[k] = k, true end
  for k in pairs(b) do
    if not seen[k] then keys[#keys + 1] = k end
  end
  return keys
end

-- The live hero: each value b changed from a, numbers as the difference.
-- top = the component the value is under; a client skips its switches.
local function put_on_hero(live, a, b, client, top)
  for _, k in ipairs(union_keys(a, b)) do
    local x, y, at = a[k], b[k], top or k
    if type(x) == "table" and type(y) == "table" then
      if type(live[k]) == "table" then put_on_hero(live[k], x, y, client, at) end
    elseif x ~= y and not (client and held_switch(at, k)) then
      if type(x) == "number" and type(y) == "number" and type(live[k]) == "number" then
        live[k] = live[k] + (y - x)
      else
        live[k] = deep_copy(y, {})
      end
    end
  end
end

-- A live template: each value b changed from a, as b has it.
local function put_on_template(live, a, b)
  for _, k in ipairs(union_keys(a, b)) do
    local x, y = a[k], b[k]
    if type(x) == "table" and type(y) == "table" then
      if type(live[k]) == "table" then put_on_template(live[k], x, y) end
    elseif x ~= y then
      live[k] = deep_copy(y, {})
    end
  end
end

-- "name:level,..." of a hero's skills in hr_order, then name.
local function skills_text(skills)
  local names = {}
  for name, s in pairs(skills) do
    if type(s) == "table" then names[#names + 1] = name end
  end
  table.sort(names, function(a, b)
    local oa = tonumber(skills[a].hr_order) or math.huge
    local ob = tonumber(skills[b].hr_order) or math.huge
    if oa ~= ob then return oa < ob end
    return a < b
  end)
  for i, name in ipairs(names) do
    names[i] = name .. ":" .. tostring(skills[name].level)
  end
  return table.concat(names, ",")
end

-- K2-K4 for hero e, just levelled up to e.hero.level.
local function grow(e, store)
  local t = e.template_name
  local game, h = M.home(t), heroes_mod()
  if not (game and h) then return end   -- watched only in a KR1 stage
  local he = e.hero
  local n = math.floor(tonumber(he.level) or 1)
  local room, old = {}, {}
  for name, s in pairs(type(he.skills) == "table" and he.skills or {}) do
    if type(s) == "table" then
      old[name] = tonumber(s.level) or 0
      if name ~= M.ULTIMATE then room[name] = s end
    end
  end
  local new = h.skill_levels(room, n, game, old)
  local want, raised = {}, false
  for name, lv in pairs(old) do want[name] = lv end
  for name, lv in pairs(new) do
    if lv ~= old[name] then want[name], raised = lv, true end
  end
  if raised then
    local E = package.loaded["entity_db"]
    local tpl = E.entities[t]
    local a, ta, first = probe(E, tpl, n, old, store)
    local b, tb = probe(E, tpl, n, want, store)
    put_on_hero(e, a, b, is_client(), nil)   -- the skill levels too (a's to b's)
    for name, copy in pairs(tb) do
      local base = ta[name] or first[name]
      if type(E.entities[name]) == "table" and type(base) == "table" then
        put_on_template(E.entities[name], base, copy)
      end
    end
  end
  log.info("XHERO LEVELUP %s lvl=%d skills=%s", t, n, skills_text(he.skills))
end

-- e's level_up, watched: the game's, then (not `initial`) the growth.
local function level_up_watched(this, store, initial)
  this.hero._mp_xhero_level_up(this, store, initial)
  if initial then return end
  local ok, err = pcall(grow, this, store)
  if not ok then
    log.error("XHERO LEVELUP %s failed: %s", tostring(this.template_name), tostring(err))
  end
end

-- K2: hero entity e's in-stage level-ups raise its skills, when it is a
-- ported hero in a KR1 stage. Once per entity; true when watched.
-- TASK-480 r2: not a hero that starts above level 1 (from its saved record,
-- start_status; a client's copy carries the host's level, hlv): its skills
-- stay as bought. Both sides see the spawn level at their first call.
function M.watch_level_ups(e)
  if type(e) ~= "table" or type(e.hero) ~= "table" then return false end
  local he = e.hero
  if he.fn_level_up == level_up_watched then return true end
  if type(he.fn_level_up) ~= "function" or not M.fresh_start(e.template_name)
      or (tonumber(he.level) or 1) > 1 then
    return false
  end
  he._mp_xhero_level_up = he.fn_level_up
  he.fn_level_up = level_up_watched
  return true
end

-- TASK-480: the host's start line of a ported hero e in a KR1 stage, from
-- the entity (its saved level and skills, start_status; TASK-508 its xp),
-- for player pid.
-- nil for any other hero, or on a client (its copy carries the host's
-- levels, host_authority hsk/hlv; its XHERO line shows them). Never throws.
function M.saved_line(e, pid)
  if type(e) ~= "table" or type(e.hero) ~= "table" or is_client()
      or not M.fresh_start(e.template_name) then
    return nil
  end
  local ok, text = pcall(function()
    return string.format("HERO START %s P%s lvl=%d skills=%s (saved, %s) xp=%d",
      e.template_name, tostring(pid), math.floor(tonumber(e.hero.level) or 1),
      skills_text(type(e.hero.skills) == "table" and e.hero.skills or {}),
      M.HOME_NAMES[M.home(e.template_name)] or "?", math.floor(tonumber(e.hero.xp) or 0))
  end)
  return ok and text or nil
end

return M
