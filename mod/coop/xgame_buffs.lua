-- Cross-game buff lists: buffs that pick targets by a name list get the names
-- of the other loaded games' entities of the same role, on both machines.
local bit = require("bit")

local M = {}

M.BARRACKS_LINE = {
  kr1 = { "tower_barrack_1", "tower_barrack_2", "tower_barrack_3",
    "tower_paladin", "tower_barbarian" },
  kr2 = { "tower_barrack_1", "tower_barrack_2", "tower_barrack_3",
    "tower_assassin", "tower_templar" },
  kr3 = { "tower_barrack_1", "tower_barrack_2", "tower_barrack_3",
    "tower_blade", "tower_forest" },
}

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

local function barracks_of(other)
  return M.BARRACKS_LINE[other] or {}
end

-- Sorted so both machines append in the same order.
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

M.LISTS = {
  { game = "kr2", template = "tower_crossbow",
    path = { "attacks", "list", 3, "excluded_templates" }, names = barracks_of },
  { game = "kr2", template = "hero_priest",
    path = { "timed_attacks", "list", 2, "excluded_templates" }, names = barracks_of },
  { game = "kr2", template = "hero_minotaur",
    path = { "timed_attacks", "list", 2, "excluded_templates" }, names = barracks_of },
  { game = "kr2", template = "hero_priest",
    path = { "timed_attacks", "list", 1, "excluded_templates" },
    names = summons({ undead = true, construct = true }) },
  { game = "kr2", template = "death_rider_aura",
    path = { "aura", "allowed_templates" }, names = summons({ undead = true }) },
  { game = "kr3", template = "hero_catha",
    path = { "timed_attacks", "list", 2, "excluded_templates" }, names = summons(nil) },
  { game = "kr3", template = "aura_bravebark_springsap",
    path = { "aura", "excluded_templates" }, names = summons(nil) },
  -- The arcane crystal buff reads soldier.health.dead on barrack soldiers; the
  -- KRF mech's soldier has no health, so its tower is skipped.
  { game = "kr3", template = "crystal_arcane",
    path = { "attacks", "list", 3, "excluded_templates" },
    names = function(other) return other == "kr2" and { "tower_mech" } or {} end },
}

local GAME_ORDER = { "kr1", "kr2", "kr3" }

local function list_at(t, path)
  for _, key in ipairs(path) do
    if type(t) ~= "table" then return nil end
    t = t[key]
  end
  return type(t) == "table" and t or nil
end

M.F_SPELLCASTER = 2147483648
M.KR1_CASTERS = { "enemy_shaman", "enemy_troll_chieftain", "enemy_demon_mage",
  "enemy_necromancer", "enemy_witch" }

M.STRIP = {
  kr1 = { "mod_shaman_heal", "mod_troll_rage", "mod_troll_heal", "mod_demon_shield" },
  kr2 = { "mod_shaman_armor", "mod_shaman_magic_armor", "mod_shaman_priest_heal",
    "mod_xerxes_invisibility" },
  kr3 = { "mod_twilight_evoker_heal", "mod_twilight_heretic_consume", "mod_gnoll_boss",
    "mod_shadow_champion" },
}
M.SILENCERS = { "mod_silence_totem", "mod_ward" }

M.GATES = {
  enemy_necromancer = { path = { "timed_actions", "list", 1 }, field = "cooldown",
    off = math.huge },
  enemy_witch = { path = { "ranged", "attacks", 1 }, field = "disabled", off = true },
}

-- Gated fields held off, weak keys. Kept on the table, not the coroutine, so a
-- restarted update restores them.
M._held = setmetatable({}, { __mode = "k" })
-- The wraps this module made (a second apply never wraps a wrap).
M._wraps = setmetatable({}, { __mode = "k" })

local function log_line(fmt, ...)
  local ok, lg = pcall(require, "mod.logger")
  if not ok or type(lg) ~= "table" or type(lg.get) ~= "function" then return end
  local text = string.format(fmt, ...)
  pcall(function() lg.get("XGAME").info("%s", text) end)
end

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

-- An error inside ends the update for good, as the game's own main_script does.
M._err_logged = {}

-- Errors are sanitized before logging: log lines reach the peer and a Lua
-- error can carry a local file path.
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

-- Weak keys. A loader's private db shares the template tables with the level,
-- so the log line counts the names present, not this call's additions.
M._stripped = setmetatable({}, { __mode = "k" })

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
