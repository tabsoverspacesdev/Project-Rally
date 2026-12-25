-- Cross-game buff lists (TASK-298a; docs/design/cross-game-towers.md Ruling 3
-- B1 and S1-S3, docs/research/cross-game-buffs.md).
--
-- A buff keeps its home rule and treats another game's entity like its home
-- twin. Most buffs need nothing for that. The ones below pick targets by a
-- name list in their own game's templates, so the names of the other loaded
-- games' entities of the same role are appended to those lists at load, on
-- both machines (the lists also run on the client: table.filter sites and
-- aura_apply_mod).
--
-- S2: every summon a later port adds gets a SUMMONS row (game, source, body,
-- twin) before it ships; the designer signs off new rows. Nothing here writes
-- tower.can_be_mod: each game's own flag decides its camps (Ruling 3 Q1).
--
-- TASK-676 (design rules X1a-X1c, ruling D1): apply also gives KR1's five
-- casters F_SPELLCASTER (both machines), appends the three games' strip lists
-- to every silence and ward template (both machines), and gates the KR1
-- necromancer's summon and the witch's bolt on can_do_magic (both machines:
-- the joiner's copies run their own update on the mirrored silence).
-- All three need another game loaded (a One Kingdom level); X1a and X1c a
-- KR1 home. One info line a level, from the running game's own templates:
-- "xgame casters:".
--
-- Table edits and one template wrap; never throws.
local bit = require("bit")

local M = {}

-- The barracks line of each game (ruling E2, Ruling 3 table): the towers the
-- eagle, consecrate and roar of fury skip at home. tower_barrack_1..3 have the
-- same name in all three games.
M.BARRACKS_LINE = {
  kr1 = { "tower_barrack_1", "tower_barrack_2", "tower_barrack_3",
    "tower_paladin", "tower_barbarian" },
  kr2 = { "tower_barrack_1", "tower_barrack_2", "tower_barrack_3",
    "tower_assassin", "tower_templar" },
  kr3 = { "tower_barrack_1", "tower_barrack_2", "tower_barrack_3",
    "tower_blade", "tower_forest" },
}

-- Summons (Ruling 3 Q3). source: "tower" (a tower spell or its soldier) or
-- "hero" (a hero skill); body: living, undead, construct, illusion, spirit.
-- twin: the entity in the other games that does the same job.
-- KR1 kr1/game_templates.lua: elemental :1920 (tower_sorcerer :1295), wildcat
-- :2342, Magnus illusion :2382, Ingvar ancestor :2437. Frontiers (2026 exe)
-- kr2/game_templates.lua: skeleton :2299, skeleton knight :2325, death rider
-- :2345 (tower_necromancer :1362), Frankenstein :15345 (:15246), sand warrior
-- :2846 (hero_alric :3381), Mirage illusion :2880, dracolich golem :7846
-- (hero_dracolich :7564). Origins (2026 exe) kr3/game_templates.lua: the
-- summons in Catha's list :7977-7983; Vez'nan demon :4844.
M.SUMMONS = {
  soldier_elemental = { game = "kr1", source = "tower", body = "construct",
    twin = "soldier_frankenstein, soldier_druid_bear" },
  soldier_alleria_wildcat = { game = "kr1", source = "hero", body = "living",
    twin = "soldier_druid_bear" },
  soldier_magnus_illusion = { game = "kr1", source = "hero", body = "illusion",
    twin = "soldier_mirage_illusion, soldier_xin_shadow" },
  soldier_ingvar_ancestor = { game = "kr1", source = "hero", body = "undead",
    twin = "soldier_skeleton_knight, soldier_xin_shadow" },
  soldier_skeleton = { game = "kr2", source = "tower", body = "undead",
    twin = "soldier_ingvar_ancestor" },
  soldier_skeleton_knight = { game = "kr2", source = "tower", body = "undead",
    twin = "soldier_ingvar_ancestor" },
  soldier_death_rider = { game = "kr2", source = "tower", body = "undead",
    twin = "soldier_elemental, soldier_druid_bear" },
  soldier_frankenstein = { game = "kr2", source = "tower", body = "construct",
    twin = "soldier_elemental, soldier_druid_bear" },
  soldier_sand_warrior = { game = "kr2", source = "hero", body = "undead",
    twin = "soldier_ingvar_ancestor" },
  soldier_mirage_illusion = { game = "kr2", source = "hero", body = "illusion",
    twin = "soldier_magnus_illusion, soldier_xin_shadow" },
  soldier_dracolich_golem = { game = "kr2", source = "hero", body = "undead",
    twin = "soldier_ingvar_ancestor" },
  soldier_druid_bear = { game = "kr3", source = "tower", body = "living",
    twin = "soldier_elemental, soldier_frankenstein" },
  soldier_bravebark = { game = "kr3", source = "hero", body = "living",
    twin = "soldier_alleria_wildcat" },
  soldier_xin_shadow = { game = "kr3", source = "hero", body = "illusion",
    twin = "soldier_magnus_illusion, soldier_mirage_illusion" },
  soldier_xin_ultimate = { game = "kr3", source = "hero", body = "illusion",
    twin = "soldier_magnus_illusion, soldier_mirage_illusion" },
  soldier_veznan_demon = { game = "kr3", source = "hero", body = "spirit",
    twin = "soldier_mirage_illusion" },
}

-- Names another game `other` adds (apply never asks for the list's own game).
local function barracks_of(other)
  return M.BARRACKS_LINE[other] or {}
end

-- Summons of game `other` whose body is in `bodies` (nil: any body), sorted
-- so both machines append in the same order.
local function summons(bodies)
  return function(other)
    local out = {}
    for name, row in pairs(M.SUMMONS) do
      if row.game == other and (bodies == nil or bodies[row.body]) then
        out[#out + 1] = name
      end
    end
    table.sort(out)
    return out
  end
end

-- The lists: owner template and field path in its home game, and the names
-- each other game adds (Ruling 3 B1 and S1).
M.LISTS = {
  -- B1, the eagle (kr2/game_templates.lua :1815-1821).
  { game = "kr2", template = "tower_crossbow",
    path = { "attacks", "list", 3, "excluded_templates" }, names = barracks_of },
  -- B1, consecrate (hero_priest :5420, list :5675-5681).
  { game = "kr2", template = "hero_priest",
    path = { "timed_attacks", "list", 2, "excluded_templates" }, names = barracks_of },
  -- B1, roar of fury (hero_minotaur :8709, list :8938-8944).
  { game = "kr2", template = "hero_minotaur",
    path = { "timed_attacks", "list", 2, "excluded_templates" }, names = barracks_of },
  -- S1, holy light skips undead and constructs (list :5662-5670).
  { game = "kr2", template = "hero_priest",
    path = { "timed_attacks", "list", 1, "excluded_templates" },
    names = summons({ undead = true, construct = true }) },
  -- S1, the Death Rider aura lifts raised warriors (allow list :749-754).
  { game = "kr2", template = "death_rider_aura",
    path = { "aura", "allowed_templates" }, names = summons({ undead = true }) },
  -- S1, Catha's soul skips every summon (kr3/game_templates.lua hero_catha
  -- :7689, list :7977-7983).
  { game = "kr3", template = "hero_catha",
    path = { "timed_attacks", "list", 2, "excluded_templates" }, names = summons(nil) },
  -- S1, Bravebark's springsap skips every summon (:16265, list :16272).
  { game = "kr3", template = "aura_bravebark_springsap",
    path = { "aura", "excluded_templates" }, names = summons(nil) },
  -- W23C-01 (W23B-04 3b): the arcane crystal's buff (attack 3, kr3
  -- crystal_arcane.update) reads soldier.health.dead on each tower's
  -- barrack.soldiers; the KRF mech's soldier_mecha has no health. Its tower
  -- is skipped (tower_mech has no attack of its own for the buff to lift).
  { game = "kr3", template = "crystal_arcane",
    path = { "attacks", "list", 3, "excluded_templates" },
    names = function(other) return other == "kr2" and { "tower_mech" } or {} end },
}

-- The games appended, in a fixed order (S3: only games whose content is loaded).
local GAME_ORDER = { "kr1", "kr2", "kr3" }

local function list_at(t, path)
  for _, key in ipairs(path) do
    if type(t) ~= "table" then return nil end
    t = t[key]
  end
  return type(t) == "table" and t or nil
end

-- X1a: KR1's casters (design doc KR1 table; kr1/game_templates.lua :5377,
-- :6097, :6251, :6926, :7072). F_SPELLCASTER: all/constants.lua:240.
M.F_SPELLCASTER = 2147483648
M.KR1_CASTERS = { "enemy_shaman", "enemy_troll_chieftain", "enemy_demon_mage",
  "enemy_necromancer", "enemy_witch" }

-- X1b: each game's silence-strip list, home entries of each list first. KR1
-- (new, D1): kr1/game_templates.lua :10035, :10070, :10087, :10088. KRF:
-- mod_silence_totem bans (kr2 GT :145-150). KRO: mod_ward bans (kr3 GT
-- :16981-16986). The silence and ward templates that take the union: a
-- later silence port adds its template here.
M.STRIP = {
  kr1 = { "mod_shaman_heal", "mod_troll_rage", "mod_troll_heal", "mod_demon_shield" },
  kr2 = { "mod_shaman_armor", "mod_shaman_magic_armor", "mod_shaman_priest_heal",
    "mod_xerxes_invisibility" },
  kr3 = { "mod_twilight_evoker_heal", "mod_twilight_heretic_consume", "mod_gnoll_boss",
    "mod_shadow_champion" },
}
M.SILENCERS = { "mod_silence_totem", "mod_ward" }

-- X1c: the KR1 casters whose update never reads can_do_magic (kr1
-- game_scripts :4588-4595 necromancer ready_to_summon; the witch is a plain
-- enemy_mixed, all/scripts.lua :713-731). path/field: what the gate holds
-- while silenced: the summon's cooldown (ready_to_summon reads it each
-- call), the bolt attack's disabled (script_utils y_enemy_walk_until_blocked
-- :2761 and y_enemy_range_attacks :2964 skip a disabled attack).
M.GATES = {
  enemy_necromancer = { path = { "timed_actions", "list", 1 }, field = "cooldown",
    off = math.huge },
  enemy_witch = { path = { "ranged", "attacks", 1 }, field = "disabled", off = true },
}

-- Gate tables held off, weak keys: {[attack or action table] = {v = value}}.
-- On the table, not the coroutine, so a restarted update puts it back.
M._held = setmetatable({}, { __mode = "k" })
-- The wraps this module made (a second apply never wraps a wrap).
M._wraps = setmetatable({}, { __mode = "k" })

local function log_line(fmt, ...)
  local ok, lg = pcall(require, "mod.logger")
  if not ok or type(lg) ~= "table" or type(lg.get) ~= "function" then return end
  local text = string.format(fmt, ...)
  pcall(function() lg.get("XGAME").info("%s", text) end)
end

-- One gate step, before each resume of the update: silenced, the field takes
-- `off` (its value kept); magic back, the kept value returns.
function M.gate_step(this, spec)
  local t = list_at(this, spec.path)
  if not t then return end
  local silenced = type(this.enemy) == "table" and this.enemy.can_do_magic == false
  local held = M._held[t]
  if silenced and not held then
    M._held[t] = { v = t[spec.field] }
    t[spec.field] = spec.off
  elseif not silenced and held then
    t[spec.field] = held.v
    M._held[t] = nil
  end
end

-- The update run as an inner coroutine, one gate step before every resume.
-- An error inside ends it for good, as the game's own path does (main_script
-- runs = 1, all/components.lua:344: systems.lua:922-934 never makes a new
-- one), with one line per template a session in place of the game's
-- traceback (the line also goes to the peer).
M._err_logged = {}

-- An error as the peer may read it: log_line goes to the peer's log, and a
-- Lua error carries the host's file path. At most ERR_MAX characters, cut at
-- the first word holding / \ or : (a drive or user path), "?" in its place;
-- a non-string error (a table with a throwing __tostring) reads "?".
local ERR_MAX = 200
local function clean_err(err)
  local ok, text = pcall(function()
    if type(err) == "string" then return err end
    if type(err) == "number" then return tostring(err) end
    return "?"
  end)
  if not ok or type(text) ~= "string" then return "?" end
  text = text:sub(1, ERR_MAX)
  local head = text:match("^(.-)%S*[/\\:]")
  if head then text = head .. "?" end
  return (text:gsub("[^%w %.%-_?]", "?"))
end

function M.gated(orig, spec, name)
  local f = function(this, store, script)
    local co = coroutine.create(orig)
    while true do
      M.gate_step(this, spec)
      local ok, err = coroutine.resume(co, this, store, script)
      if not ok then
        if not M._err_logged[name] then
          M._err_logged[name] = true
          log_line("xgame casters: %s update stopped: %s", tostring(name), clean_err(err))
        end
        return
      end
      if coroutine.status(co) == "dead" then return end
      coroutine.yield()
    end
  end
  M._wraps[f] = true
  return f
end

-- The client (a session that is not the host): only names the role in the
-- line. X1c wraps on every role: the joiner's necromancer copy runs its own
-- summon timer (not muted in combat_events) on the mirrored silence, and the
-- witch's copy walks past a disabled bolt as the host's does.
local function is_client()
  local ls = package.loaded["mod.net.lockstep"]
  return type(ls) == "table" and ls.enabled == true and ls.is_host ~= true
end

local function foreign(home, loaded)
  for _, g in ipairs(GAME_ORDER) do
    if loaded[g] and g ~= home then return true end
  end
  return false
end

-- The X1b names each ban list holds, weak keys: {[bans] = count}. A loader's
-- private-db apply and the level's apply share one table (the loader copies
-- the template into E), so the line reads the names present, not this call's.
M._stripped = setmetatable({}, { __mode = "k" })

-- X1a, X1b, X1c on `entities` (see the head). Returns flagged, strip parts
-- (names present), gated, strip names this call added.
local function casters(entities, home, loaded)
  local flagged, parts, gated, added = 0, {}, 0, 0
  if not foreign(home, loaded) then return flagged, parts, gated, added end
  for _, name in ipairs(M.SILENCERS) do
    local mod = entities[name]
    local bans = type(mod) == "table" and type(mod.modifier) == "table"
      and mod.modifier.bans
    if type(bans) == "table" then
      local have, n = {}, 0
      for _, b in ipairs(bans) do have[b] = true end
      for _, g in ipairs(GAME_ORDER) do
        for _, b in ipairs(M.STRIP[g]) do
          if not have[b] then
            bans[#bans + 1] = b
            have[b], n = true, n + 1
          end
        end
      end
      M._stripped[bans] = (M._stripped[bans] or 0) + n
      added = added + n
      local present = M._stripped[bans]
      if present > 0 then parts[#parts + 1] = name .. "+" .. present end
    end
  end
  if home ~= "kr1" then return flagged, parts, gated, added end
  for _, name in ipairs(M.KR1_CASTERS) do
    local vis = type(entities[name]) == "table" and entities[name].vis
    if type(vis) == "table" and type(vis.flags) == "number"
        and bit.band(vis.flags, M.F_SPELLCASTER) == 0 then
      vis.flags = bit.bor(vis.flags, M.F_SPELLCASTER)
      flagged = flagged + 1
    end
  end
  for _, name in ipairs({ "enemy_necromancer", "enemy_witch" }) do
    local ms = type(entities[name]) == "table" and entities[name].main_script
    if type(ms) == "table" and type(ms.update) == "function" and not M._wraps[ms.update] then
      ms.update = M.gated(ms.update, M.GATES[name], name)
      gated = gated + 1
    end
  end
  return flagged, parts, gated, added
end

-- Appends to every list of `home` (the game whose templates are in
-- `entities`) the names of the games in `loaded` ({[game] = true}, the
-- running game and every game whose content is loaded), except `home`'s own
-- (its lists are its home rule). A list whose owner
-- template or field is missing is skipped; a name already there is not added
-- again, so a second call adds nothing. Returns the number of names added.
-- TASK-676: then X1a-X1c (casters), not counted in the return.
function M.apply(entities, home, loaded)
  if type(entities) ~= "table" or type(loaded) ~= "table" then return 0 end
  local added = 0
  for _, spec in ipairs(M.LISTS) do
    local list = spec.game == home and list_at(entities[spec.template], spec.path) or nil
    if list then
      local have = {}
      for _, name in ipairs(list) do have[name] = true end
      for _, other in ipairs(GAME_ORDER) do
        if loaded[other] and other ~= home then
          for _, name in ipairs(spec.names(other)) do
            if not have[name] then
              list[#list + 1] = name
              have[name] = true
              added = added + 1
            end
          end
        end
      end
    end
  end
  local ok, flagged, parts, gated, stripped = pcall(casters, entities, home, loaded)
  -- The line once a level: only the running game's own templates (the native
  -- lists call, once per level load); a loader's private db logs nothing.
  local level_db = home == (rawget(_G, "KR_GAME") or "kr1")
  if not ok then
    log_line("xgame casters: %s not applied: %s", tostring(home), tostring(flagged))
  elseif level_db and (flagged > 0 or stripped > 0 or gated > 0) then
    log_line("xgame casters: %s flagged=%d strip=%s gated=%d (%s)", tostring(home), flagged,
      #parts > 0 and table.concat(parts, ",") or "none", gated,
      is_client() and "client" or "host")
  end
  return added
end

return M
