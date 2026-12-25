-- coop/hero_save.lua - the HERO SAVE proof line, and the co-op host's xp save
-- for a hero that isn't its hero-room pick (TASK-477 L1).
--
-- The engine saves hero xp only for store.main_hero, at a victory or a
-- defeat, by max (all/systems.lua:109-120, :179, :236). main_hero is set only
-- by the unnamed LU.insert_hero (level_utils.lua:453-454). A co-op host whose
-- pick isn't its room hero gets no room insert (hooks/hero_spawn.lua
-- room_hero_skipped) and plays its pick from spawn_single_hero, a named
-- insert, so main_hero stays nil and that level's xp was never saved.
-- hero_spawn calls M.note_skip(store) there. On "game-victory" and
-- "game-defeat", emitted after store_hero_xp and before the slot save
-- (systems.lua:202-204, :240-242), the same max rule writes the pick's xp
-- into the slot table the engine saves next: load_slot returns the storage
-- cache's table (all/storage_io_generic.lua:26-29). On "game-quit" and
-- "game-restart" the game also keeps main_hero's xp (all-desktop/
-- game_gui.lua:1505-1511, :1523-1529), but saves before it emits them
-- (:1511 before :1516), so there the slot is saved here (r1 item 1). Never in
-- a challenge level (store.level_challenge: the 2026 store_hero_xp skips it,
-- GAME_INTERNALS level_challenge). This is the one writer of the host's own
-- borrowed hero's xp too (TASK-455 fix 2: a borrow is never the room hero),
-- with its BORROW SAVE line. A ported pick in a KR1 level goes to its home
-- game's record instead (save_sync.record_ported, TASK-480 item 3).
--
-- Line, one per hero whose saved status is written or merged:
--   HERO SAVE <hero> P<n> xp=<before>-><after> lvl=<level> pts=<skill ranks>
-- lvl is the level the game gives that xp (level_utils.lua:459-468); pts is
-- the sum of the hero's skill ranks in the save.
--
-- TASK-702 (docs/design/kr1-persistent-hero-skill-panel.md, option B): in a
-- save the mod manages, a KR1 hero keeps its xp (save_sync.keep_hero_xp) and
-- plays its bought ranks: two signatures and three shared traits (R3), set
-- on the spawned entity only (R4), checked against the level's points (R6).

local M = {}

local log = require("mod.logger").get("HERO_SAVE")

M.LEVEL_MAX = 10              -- level_utils.lua:459: 10 above every threshold
M.XP_MAX = 10000000           -- save_sync XP_MAX
M.RANK_MAX = 99               -- a skill rank counted in pts at most

M._skipped = setmetatable({}, { __mode = "k" })  -- [store] = true: room insert skipped
-- TASK-702: [store] = {[hero] = {saved = record xp, start = xp it spawned with}}
M._kr1_starts = setmetatable({}, { __mode = "k" })

M.KR1_XP_TOP = 26000          -- R1: kr1/game_settings.lua:61-71, level 10's xp
M.KR1_XP_GAIN = 1.0           -- R1 knob: xp earned in a KR1 stage counts this much
M.KR1_RANK_MAX = 3            -- screen_map.lua:6284; all/storage.lua:240-248
-- R2: GS.skill_points_for_hero_level (kr1/game_settings.lua:79-90).
M.KR1_POINTS = { 0, 4, 8, 12, 16, 20, 24, 28, 32, 36 }
-- X1 abroad: KR1's own GS.hero_xp_thresholds (kr1/game_settings.lua:61-71).
M.KR1_THRESHOLDS = { 300, 900, 2000, 4000, 8000, 12000, 16000, 20000, 26000 }
M.KR1_SIG_COST = { 3, 4, 5 }     -- R3: a signature's ranks 1, 2, 3
M.KR1_TRAIT_COST = { 1, 1, 2 }   -- R3: a trait's ranks 1, 2, 3
M.KR1_TRAITS = { "mp_vitality", "mp_might", "mp_return" }   -- hr_order 3, 4, 5
-- R3: signature A (vanilla ranks at levels 2/5/8), then B (4/7/10).
M.KR1_SIGNATURES = {
  hero_gerald = { "courage", "block_counter" },
  hero_alleria = { "multishot", "callofwild" },
  hero_bolin = { "mines", "tar" },
  hero_magnus = { "mirage", "arcane_rain" },
  hero_ignus = { "surge_of_flame", "flaming_frenzy" },
  hero_malik = { "smash", "fissure" },
  hero_denas = { "tower_buff", "catapult" },
  hero_ingvar = { "ancestors_call", "bear" },
  hero_elora = { "chill", "ice_storm" },
  hero_oni = { "torment", "death_strike" },
  hero_hacksaw = { "sawblade", "timber" },
  hero_thor = { "chainlightning", "thunderclap" },
  hero_10yr = { "rain", "buffed" },
}
-- R3 trait factors by rank: Vitality and Might add, Swift Return takes off.
M.KR1_VITALITY = { 0.05, 0.10, 0.15 }
M.KR1_MIGHT = { 0.05, 0.10, 0.15 }
M.KR1_RETURN = { 0.10, 0.20, 0.30 }
-- hero.level_stats lists each trait scales. hero_10yr's regen_health is its
-- regen_health_normal (kr1 game_templates.lua:4893; game_scripts.lua:3862,
-- :3887 swap it): each distinct list is scaled once.
local VITALITY_STATS = { "hp_max", "regen_health", "regen_health_normal", "regen_health_buffed" }
local MIGHT_STATS = { "melee_damage_min", "melee_damage_max", "ranged_damage_min",
  "ranged_damage_max" }
local LIFETIME_STEPS = 10     -- dead_lifetime is rounded to 0.1 s

-- TASK-710 G4: in Classic Co-op a KR1 hero plays as shipped: no build, no
-- bought ranks, no kept xp. The kept record on disk is neither written nor
-- cleared here (nothing below runs for it). Read live.
local function classic()
  local ok, on = pcall(function() return require("mod.coop.classic_rules").active() end)
  return ok and on == true
end

--------------------------------------------------------------------------------
-- The line
--------------------------------------------------------------------------------

local function whole(v, hi)
  return type(v) == "number" and v == v and v >= 0 and v <= hi and v == math.floor(v)
end

-- S-W9-1: v a number, not NaN and not +-inf (LuaJIT's math.min(10, NaN) is
-- NaN, so a clamp alone lets a NaN through).
local function is_finite(v)
  return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

-- The level the game gives xp (level_utils.lua:459-468), 0 when unknown.
function M.level_of(xp)
  local gs = package.loaded["game_settings"]
  local th = type(gs) == "table" and gs.hero_xp_thresholds or nil
  if type(th) ~= "table" or type(xp) ~= "number" then return 0 end
  for i, t in ipairs(th) do
    if type(t) == "number" and t > xp then return i end
  end
  return M.LEVEL_MAX
end

-- Sum of the skill ranks (whole numbers only).
function M.points(skills)
  local n = 0
  if type(skills) ~= "table" then return n end
  for _, v in pairs(skills) do
    if whole(v, M.RANK_MAX) then n = n + v end
  end
  return n
end

local function xp_text(v)
  return whole(v, M.XP_MAX) and string.format("%d", v) or "?"
end

function M.line(hero, pid, xp_before, xp_after, skills)
  log.info("HERO SAVE %s P%s xp=%s->%s lvl=%d pts=%d", tostring(hero), tostring(pid),
    xp_text(xp_before), xp_text(xp_after), M.level_of(xp_after), M.points(skills))
end

-- {[hero] = {xp, pts}} of a heroes.status table.
function M.snapshot(status)
  local out = {}
  if type(status) ~= "table" then return out end
  for name, st in pairs(status) do
    if type(name) == "string" and type(st) == "table" then
      out[name] = { xp = st.xp, pts = M.points(st.skills) }
    end
  end
  return out
end

-- One line per hero whose xp or skill ranks differ from the snapshot, in
-- name order. Returns the number of lines.
function M.log_changes(before, status, pid)
  if type(status) ~= "table" then return 0 end
  before = type(before) == "table" and before or {}
  local names = {}
  for name, st in pairs(status) do
    if type(name) == "string" and type(st) == "table" then names[#names + 1] = name end
  end
  table.sort(names)
  local n = 0
  for _, name in ipairs(names) do
    local st, old = status[name], before[name] or {}
    if st.xp ~= old.xp or M.points(st.skills) ~= old.pts then
      M.line(name, pid, old.xp, st.xp, st.skills)
      n = n + 1
    end
  end
  return n
end

--------------------------------------------------------------------------------
-- TASK-702: a KR1 hero's build (R2, R3, R6) and its entity (R4)
--------------------------------------------------------------------------------

-- R2: the points of hero level lv (GS's table when the game has it).
local function points_at(lv)
  local gs = package.loaded["game_settings"]
  local t = type(gs) == "table" and gs.skill_points_for_hero_level or nil
  if type(t) ~= "table" or #t < M.LEVEL_MAX then t = M.KR1_POINTS end
  return tonumber(t[lv]) or 0
end

-- The xp of hero level lv's start on the running curve (the xp itself at 1).
local function level_xp(lv, xp)
  local gs = package.loaded["game_settings"]
  local th = type(gs) == "table" and gs.hero_xp_thresholds or nil
  local v = lv > 1 and type(th) == "table" and tonumber(th[lv - 1]) or nil
  return v or xp
end

-- X1 abroad: the hero level of xp on KR1's own curve.
local function kr1_level_of(xp)
  for i, t in ipairs(M.KR1_THRESHOLDS) do
    if t > xp then return i end
  end
  return M.LEVEL_MAX
end

-- X1 abroad: the points of hero level lv in KR1's own table.
local function kr1_points_at(lv)
  return M.KR1_POINTS[lv] or 0
end

-- R3: hero t's five skills in hr_order, {key, cost} each; nil for no KR1 hero.
local function skill_order(t)
  local sig = M.KR1_SIGNATURES[t]
  if not sig then return nil end
  local out = { { key = sig[1], cost = M.KR1_SIG_COST }, { key = sig[2], cost = M.KR1_SIG_COST } }
  for _, key in ipairs(M.KR1_TRAITS) do out[#out + 1] = { key = key, cost = M.KR1_TRAIT_COST } end
  return out
end

-- R6: {[key] = rank} of a status's skills for t's five keys, the cost, and
-- why they can't be bought (a key not among the five, a rank not 0..3).
local function bought(order, skills)
  local ranks, spent, bad, by_key = {}, 0, nil, {}
  for _, s in ipairs(order) do
    ranks[s.key] = 0
    by_key[s.key] = s
  end
  for k, v in pairs(type(skills) == "table" and skills or {}) do
    local s = by_key[k]
    if not s then
      bad = "key"
    elseif not whole(v, M.KR1_RANK_MAX) then
      bad = "rank"
    else
      ranks[k] = v
      for i = 1, v do spent = spent + s.cost[i] end
    end
  end
  return ranks, spent, bad
end

-- X3: the points up to budget spent one rank at a time, round robin in
-- hr_order, at most 3 each (as xgame_heroes.skill_levels). Returns spent.
local function spend_round_robin(order, ranks, spent, budget)
  local more = true
  while more do
    more = false
    for _, s in ipairs(order) do
      local cost = s.cost[ranks[s.key] + 1]
      if cost and spent + cost <= budget then
        ranks[s.key], spent, more = ranks[s.key] + 1, spent + cost, true
      end
    end
  end
  return spent
end

-- The build hero t plays a KR1 stage with, from its player's status
-- {xp, skills} and the stage floor (X3), or nil for a hero not from KR1.
-- xp is clamped to 0..KR1_XP_TOP; ranks over the record level's budget, or
-- any unknown key, are all refunded (R6, `reset`). Below the floor the hero
-- plays the floor level, its free points spent round robin for this stage
-- only; start_xp is the xp it spawns with, never saved as such (kept_xp).
-- abroad (X1, a KRF or KRO stage): status is the KR1 record, read on KR1's
-- own curve and points table; start_xp is the play level's start on the
-- running curve (the insert reads it there), and b.abroad is set.
function M.kr1_build(t, status, floor, abroad)
  if classic() then return nil end
  local order = skill_order(t)
  if not order then return nil end
  -- X1: KR1's points abroad (the running game's table at home).
  local points_at = abroad and kr1_points_at or points_at
  local st = type(status) == "table" and status or {}
  local xp = tonumber(st.xp) or 0
  if xp ~= xp then xp = 0 end
  xp = math.floor(math.max(0, math.min(M.KR1_XP_TOP, xp)))
  local lv = math.max(1, abroad and kr1_level_of(xp) or M.level_of(xp))
  local ranks, spent, bad = bought(order, st.skills)
  local reset = nil
  if bad or spent > points_at(lv) then
    reset = { spent = spent, budget = points_at(lv), why = bad or "budget" }
    for k in pairs(ranks) do ranks[k] = 0 end
    spent = 0
  end
  local fl = tonumber(floor)
  if not is_finite(fl) then fl = 1 end   -- S-W9-1: before the clamp
  local play = math.max(lv, math.min(M.LEVEL_MAX, math.floor(fl)))
  if play > lv then spent = spend_round_robin(order, ranks, spent, points_at(play)) end
  local start = play > lv and level_xp(play, xp) or xp
  if abroad then start = level_xp(play, 0) end
  return { hero = t, xp = xp, record_level = lv, level = play,
    start_xp = start, ranks = ranks, spent = spent,
    budget = points_at(play), reset = reset, abroad = abroad == true or nil }
end

-- The R6 reset line (when there is one), then the build line (T1).
function M.kr1_log(b, pid)
  if type(b) ~= "table" then return end
  local sig, r = M.KR1_SIGNATURES[b.hero], b.ranks
  if b.reset then
    log.info("KR1 SKILLS reset %s P%s spent=%d budget=%d (%s)", b.hero, tostring(pid),
      b.reset.spent, b.reset.budget, b.reset.why)
  end
  log.info("KR1 SKILLS %s P%s lvl=%d sig=%d,%d traits=%d,%d,%d spent=%d/%d", b.hero,
    tostring(pid), b.level, r[sig[1]], r[sig[2]], r.mp_vitality, r.mp_might, r.mp_return,
    b.spent, b.budget)
end

-- The status the game's insert reads for build b (level_utils.lua:455-476):
-- the start xp and only the two signatures (the template has no trait keys,
-- so they would log "status missing skill").
function M.kr1_status(b, status)
  local out = {}
  for k, v in pairs(type(status) == "table" and status or {}) do out[k] = v end
  local sig = M.KR1_SIGNATURES[b.hero]
  out.xp = b.start_xp
  out.skills = { [sig[1]] = b.ranks[sig[1]], [sig[2]] = b.ranks[sig[2]] }
  return out
end

-- parent[key], first copied (one level) when it is the template's own table:
-- the entity never writes into E.entities (R4 check 1).
local function unshared(parent, key, tpl_parent)
  local v = type(parent) == "table" and parent[key] or nil
  if type(v) == "table" and type(tpl_parent) == "table" and rawequal(v, tpl_parent[key]) then
    local c = {}
    for k, x in pairs(v) do c[k] = x end
    parent[key] = c
    return c
  end
  return v
end

-- Each number of list times f, rounded to a whole number, once per list.
local function scale_list(list, f, seen)
  if type(list) ~= "table" or seen[list] then return end
  seen[list] = true
  for i, v in pairs(list) do
    if type(v) == "number" then list[i] = math.floor(v * f + 0.5) end
  end
end

local function scale_stats(ls, names, tpl_ls, f, seen)
  if not f then return end
  for _, name in ipairs(names) do scale_list(unshared(ls, name, tpl_ls), 1 + f, seen) end
end

-- R4 on spawned hero e, before its first fn_level_up: each signature's
-- xp_level_steps becomes {[level] = rank} ({} at rank 0: a 0 there is true
-- in Lua and Gerald's courage would turn on), and the traits scale e's own
-- level_stats and dead_lifetime once. True when applied (once per entity).
function M.kr1_apply(e, b)
  if type(e) ~= "table" or type(b) ~= "table" or e._mp_kr1_build then return false end
  if classic() then return false end
  local E = package.loaded["entity_db"]
  local tpl = type(E) == "table" and type(E.entities) == "table"
    and E.entities[e.template_name] or nil
  local th = type(tpl) == "table" and tpl.hero or nil
  local he = unshared(e, "hero", tpl)
  if type(he) ~= "table" or type(he.skills) ~= "table" then return false end
  local skills = unshared(he, "skills", th)
  local lv = tonumber(he.level) or b.level
  for _, key in ipairs(M.KR1_SIGNATURES[b.hero] or {}) do
    local sk = unshared(skills, key, type(th) == "table" and th.skills or nil)
    if type(sk) == "table" then
      local r = b.ranks[key] or 0
      sk.xp_level_steps = r > 0 and { [lv] = r } or {}
      sk.level = r
    end
  end
  -- The trait skills the patched template carries show their bought rank too
  -- (HERO START SKILLS, saves reading the entity); their effect is the scaling below.
  for _, key in ipairs(M.KR1_TRAITS) do
    local sk = unshared(skills, key, type(th) == "table" and th.skills or nil)
    if type(sk) == "table" then sk.level = b.ranks[key] or 0 end
  end
  local tpl_ls = type(th) == "table" and th.level_stats or nil
  local ls = unshared(he, "level_stats", th)
  if type(ls) == "table" then
    local seen = {}
    scale_stats(ls, VITALITY_STATS, tpl_ls, M.KR1_VITALITY[b.ranks.mp_vitality], seen)
    scale_stats(ls, MIGHT_STATS, tpl_ls, M.KR1_MIGHT[b.ranks.mp_might], seen)
  end
  local back = M.KR1_RETURN[b.ranks.mp_return]
  local health = back and unshared(e, "health", tpl) or nil
  if type(health) == "table" and type(health.dead_lifetime) == "number" then
    health.dead_lifetime = math.floor(health.dead_lifetime * (1 - back) * LIFETIME_STEPS + 0.5)
      / LIFETIME_STEPS
  end
  e._mp_kr1_build = b
  return true
end

--------------------------------------------------------------------------------
-- TASK-702 R1: the xp a KR1 hero keeps at a stage end
--------------------------------------------------------------------------------

-- R1 write rule for hero name of store, now at xp: the record plus the xp
-- earned since its spawn (times KR1_XP_GAIN), never below the record and at
-- most KR1_XP_TOP, so a floor start (X3) raises nothing. xp as given (whole)
-- for a hero with no noted start; nil for no number.
function M.kept_xp(store, name, xp)
  if type(xp) ~= "number" or xp ~= xp then return nil end
  local starts = type(store) == "table" and M._kr1_starts[store] or nil
  local n = starts and starts[name]
  if not n or classic() then return math.floor(math.max(0, xp)) end
  local earned = math.max(0, xp - n.start) * M.KR1_XP_GAIN
  return math.floor(math.max(n.saved, math.min(M.KR1_XP_TOP, n.saved + earned)))
end

--------------------------------------------------------------------------------
-- L1: the host's pick when the room insert was skipped
--------------------------------------------------------------------------------

local function own_pick()
  local ls = package.loaded["mod.net.lockstep"]
  if type(ls) ~= "table" or ls.is_host ~= true then return nil end
  local hero = package.loaded["mod.coop.hero"]
  if type(hero) ~= "table" or type(hero.get_player_hero) ~= "function" then return nil end
  return hero.get_player_hero(ls.local_player_id), ls.local_player_id
end

-- The status of hero name in the running slot, and that slot.
local function slot_status(name)
  local storage = package.loaded["storage"]
  if type(storage) ~= "table" or type(storage.load_slot) ~= "function" then return nil end
  local slot = storage:load_slot()
  local heroes = type(slot) == "table" and slot.heroes or nil
  local status = type(heroes) == "table" and heroes.status or nil
  local st = type(status) == "table" and status[name] or nil
  return type(st) == "table" and st or nil, slot
end

-- TASK-455 fix 2: the BORROW SAVE line when pick is this side's borrow.
local function borrow_line(pick, pid, before, after, slot)
  local hp = package.loaded["mod.coop.hero_picks"]
  if type(hp) ~= "table" or type(hp.borrowed) ~= "function" or hp.borrowed(pid) ~= pick then
    return
  end
  local opened = type(slot) == "table" and type(slot.levels) == "table" and #slot.levels or 0
  log.info("BORROW SAVE %s P%s xp=%s->%s unlocked=%s", pick, tostring(pid), xp_text(before),
    xp_text(after), tostring(hp.unlocked(pick, opened)))
end

-- save_now: the game has saved already (quit, restart), so save here.
local function save_pick_xp(store, save_now)
  if type(store) ~= "table" or not M._skipped[store] then return end
  M._skipped[store] = nil
  if store.level_challenge then return end
  local ss = package.loaded["mod.coop.save_sync"]
  if type(ss) == "table" and type(ss.is_joiner_session) == "function"
      and ss.is_joiner_session() then
    return
  end
  local pick, pid = own_pick()
  -- TASK-480 item 3: a ported pick in a KR1 level (which keeps no hero xp,
  -- below) goes to its home game's record instead.
  if type(ss) == "table" and type(ss.record_ported) == "function"
      and ss.record_ported(store, pick, pid) then
    return
  end
  local gs = package.loaded["game_settings"]
  if type(gs) == "table" and gs.hero_xp_ephemeral then return end
  if type(pick) ~= "string" then return end
  local e = require("mod.util").find_hero_by_template(store, pick)
  local xp = type(e) == "table" and type(e.hero) == "table" and e.hero.xp or nil
  if not (type(xp) == "number" and xp == xp and xp >= 0 and xp <= M.XP_MAX) then return end
  local st, slot = slot_status(pick)
  if not st or type(st.xp) ~= "number" then
    log.info("HERO SAVE %s P%s not saved: the save has no status for it", pick, tostring(pid))
    return
  end
  local before = st.xp
  xp = M.kept_xp(store, pick, xp)   -- TASK-702 R1: a KR1 start's rule
  if xp > before then st.xp = math.floor(xp) end
  if save_now and st.xp ~= before then
    local storage = package.loaded["storage"]
    if not storage:save_slot(slot) then
      log.error("HERO SAVE %s P%s: the slot was not written", pick, tostring(pid))
    end
  end
  M.line(pick, pid, before, st.xp, st.skills)
  borrow_line(pick, pid, before, st.xp, slot)
end

-- TASK-702 R1: the room hero (store.main_hero) of a noted KR1 start. With
-- hero_xp_ephemeral off the engine has just written its raw xp (victory and
-- defeat by max, systems.lua:109-119; quit and restart as is, game_gui.lua
-- :1504-1529); the slot gets kept_xp instead, the record in a challenge
-- level. save_now: the game has saved already (quit, restart).
local function save_main_kr1(store, save_now)
  local starts = type(store) == "table" and M._kr1_starts[store] or nil
  local e = starts and store.main_hero
  local name = type(e) == "table" and e.template_name or nil
  local n = name and starts[name]
  if not n or type(e.hero) ~= "table" then return end
  local ss = package.loaded["mod.coop.save_sync"]
  -- The joiner's xp goes to the session record (save_sync own_hero).
  if type(ss) == "table" and type(ss.is_joiner_session) == "function"
      and ss.is_joiner_session() == true then
    return
  end
  local after = n.saved
  if not store.level_challenge then after = M.kept_xp(store, name, e.hero.xp) or n.saved end
  -- The note stays (a new start or store replaces it): after a victory or
  -- defeat, CONTINUE and RETRY write the raw xp again (go_to_map,
  -- restart_game, game_gui.lua:1504-1535), and their game-quit and
  -- game-restart put kept_xp back. kept_xp is the same on each call.
  local st, slot = slot_status(name)
  if not st then return end
  local wrote = st.xp
  st.xp = after
  if save_now and st.xp ~= wrote then
    local storage = package.loaded["storage"]
    if not storage:save_slot(slot) then
      log.error("HERO SAVE %s: the slot was not written", name)
    end
  end
  local ls = package.loaded["mod.net.lockstep"]
  M.line(name, type(ls) == "table" and ls.local_player_id or 1, n.saved, st.xp, st.skills)
end

local function guarded(store)
  local ok, err = pcall(save_pick_xp, store)
  if not ok then log.error("host hero xp save failed: %s", tostring(err):sub(1, 120)) end
  ok, err = pcall(save_main_kr1, store)
  if not ok then log.error("KR1 hero xp save failed: %s", tostring(err):sub(1, 120)) end
end

local function guarded_save(store)
  local ok, err = pcall(save_pick_xp, store, true)
  if not ok then log.error("host hero xp save failed: %s", tostring(err):sub(1, 120)) end
  ok, err = pcall(save_main_kr1, store, true)
  if not ok then log.error("KR1 hero xp save failed: %s", tostring(err):sub(1, 120)) end
end

-- Kept on the signal module, so a reloaded copy replaces its old handlers.
local SIGNAL_HANDLERS = {
  { "game-victory", "_mp_hs_victory", guarded },
  { "game-defeat", "_mp_hs_defeat", guarded },
  { "game-quit", "_mp_hs_quit", guarded_save },
  { "game-restart", "_mp_hs_restart", guarded_save },
}

local function install_signals()
  local signal = package.loaded["hump.signal"]
  if type(signal) ~= "table" or type(signal.register) ~= "function" then return false end
  for _, h in ipairs(SIGNAL_HANDLERS) do
    local name, key, fn = h[1], h[2], h[3]
    local old = rawget(signal, key)
    if old ~= fn then
      if old ~= nil and type(signal.remove) == "function" then signal.remove(name, old) end
      signal.register(name, fn)
      rawset(signal, key, fn)
    end
  end
  return true
end

-- hero_spawn: the host's room insert was skipped for this level.
function M.note_skip(store)
  if type(store) ~= "table" then return end
  M._skipped[store] = true
  if not install_signals() then log.debug("host hero xp save: no hump.signal") end
end

-- TASK-702: KR1 build b was spawned in store (hero_spawn): its record xp and
-- the xp it started with, for kept_xp at the level end.
function M.note_kr1_start(store, b)
  if type(store) ~= "table" or type(b) ~= "table" or type(b.hero) ~= "string" then return end
  if classic() then return end
  local starts = M._kr1_starts[store] or {}
  M._kr1_starts[store] = starts
  starts[b.hero] = { saved = b.xp, start = b.start_xp }
  if not install_signals() then log.debug("KR1 hero xp save: no hump.signal") end
end

return M
