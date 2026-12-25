-- Origins heroes abroad (TASK-704 W4): one table from the two parts,
-- xgame_kro_heroes_a (map_data heroes 1-8) and xgame_kro_heroes_b (9-16):
--   SETS    loader sets (xgame_heroes.SETS shape), ready heroes only
--   ROSTER  one row per hero in the Origins hero room's order
--   ULTS    [set name] = the hero's ultimate (hero, controller, key, icon,
--           pointer, pointer_style, cooldown or cooldown_by_level)
-- Data only: the loader's register_kro_hero_sets reads it; the kro reader
-- allowlist and the HUD button are other files' work.
--
-- A part is a module with PART, FIRST, LAST, SETS, ROSTER and ULTS. Each
-- roster row's id must be CANON[row.index] and inside the part's FIRST..LAST;
-- a row outside, a duplicate id, or two parts over one index is refused (one
-- entry in M.problems) and left out. A row whose set or ultimate is missing
-- is a problem too. A part that is missing or fails to load is listed in
-- M.missing; the other part still merges.
local log = require("mod.logger").get("XGAME")

local M = {}

-- KRO kr3-desktop/data/map_data.lua hero_data order (:468-598;
-- docs/research/origins-inventory.md section 4).
M.CANON = {"hero_elves_archer", "hero_arivan", "hero_catha", "hero_regson",
  "hero_elves_denas", "hero_rag", "hero_bravebark", "hero_veznan",
  "hero_xin", "hero_phoenix", "hero_durax", "hero_lynn",
  "hero_bruce", "hero_lilith", "hero_wilbur", "hero_faustus"}
M.PARTS = {"mod.content.xgame_kro_heroes_a", "mod.content.xgame_kro_heroes_b"}

M.SETS, M.ROSTER, M.ULTS = {}, {}, {}
M.problems, M.missing = {}, {}

local function problem(fmt, ...)
  M.problems[#M.problems + 1] = string.format(fmt, ...)
end

local function load_part(name)
  local ok, part = pcall(require, name)
  if ok and type(part) == "table" then return part end
  M.missing[#M.missing + 1] = name
  log.info("kro heroes: part %s not loaded (%s)", name, tostring(part))
  return nil
end

-- Merges one part into M; owner[index] = the part that holds that index.
local function merge(part, name, owner, rows_by_index)
  local first, last = tonumber(part.FIRST), tonumber(part.LAST)
  if not first or not last then
    problem("%s: no FIRST/LAST", name)
    return
  end
  for i = first, last do
    if owner[i] then problem("%s: index %d also in %s", name, i, owner[i]) end
    owner[i] = owner[i] or name
  end
  for _, row in ipairs(type(part.ROSTER) == "table" and part.ROSTER or {}) do
    local i = tonumber(row.index)
    if not i or i < first or i > last or owner[i] ~= name then
      problem("%s: row %s index %s outside its part", name, tostring(row.id), tostring(i))
    elseif row.id ~= M.CANON[i] then
      problem("%s: row %d is %s, map_data has %s", name, i, tostring(row.id), M.CANON[i])
    elseif rows_by_index[i] then
      problem("%s: index %d twice", name, i)
    else
      rows_by_index[i] = row
    end
  end
  for id, ult in pairs(type(part.ULTS) == "table" and part.ULTS or {}) do
    if M.ULTS[id] then problem("%s: ultimate %s twice", name, id) else M.ULTS[id] = ult end
  end
  for _, set in ipairs(type(part.SETS) == "table" and part.SETS or {}) do
    M.SETS[#M.SETS + 1] = set
  end
end

local owner, rows_by_index = {}, {}
for _, name in ipairs(M.PARTS) do
  local part = load_part(name)
  if part then merge(part, name, owner, rows_by_index) end
end
for i = 1, #M.CANON do
  if rows_by_index[i] then M.ROSTER[#M.ROSTER + 1] = rows_by_index[i] end
end
-- Set names are unique across both parts (the loader keys sets by name).
local seen = {}
for _, set in ipairs(M.SETS) do
  if seen[set.name] then problem("set %s twice", tostring(set.name)) end
  seen[set.name] = true
end
-- Every row's set is a merged set and has its ultimate (keyed by set name).
for _, row in ipairs(M.ROSTER) do
  if not seen[row.set] then problem("row %s: set %s missing", row.id, tostring(row.set)) end
  local ult = M.ULTS[row.set]
  if type(ult) ~= "table" or ult.hero ~= row.id then
    problem("row %s: ultimate for %s missing", row.id, tostring(row.set))
  end
end

-- True when both parts loaded and every one of the 16 heroes has a row, a set
-- and an ultimate.
function M.complete()
  return #M.missing == 0 and #M.problems == 0 and #M.ROSTER == #M.CANON
    and #M.SETS == #M.CANON
end

return M
