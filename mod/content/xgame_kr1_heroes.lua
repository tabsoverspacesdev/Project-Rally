-- KR1 heroes abroad (TASK-446 W2): the one table the KR1-source loader
-- instance reads, {SETS, ROSTER}, merged from part A (Gerald, Alleria,
-- Bolin, Magnus, Ignus, Malik, Denas: xgame_kr1_heroes_a.lua) and part B
-- (Ingvar, Elora, Oni, Hacksaw, Thor, Ten Shi: xgame_kr1_heroes_b.lua), in
-- that order. Each part loads through pcall: a part that is missing or
-- fails to load is left out (one info line) and the other still counts.
-- A set name or roster id already taken by an earlier part is skipped (one
-- info line): the first one wins. The parts' tables are shared, not copied.
-- Nothing here reads a file, sends or reads a packet.
local log = require("mod.logger").get("XGAME")

local M = {}

M.PARTS = {"mod.content.xgame_kr1_heroes_a", "mod.content.xgame_kr1_heroes_b"}
M.SETS = {}
M.ROSTER = {}
M.parts_loaded = 0

local function load_part(name)
  local ok, part = pcall(require, name)
  if not ok or type(part) ~= "table" then
    log.info("kr1 heroes: part %s not loaded: %s", name, tostring(part))
    return nil
  end
  return part
end

local function merge(part, name)
  local set_names, ids = {}, {}
  for _, s in ipairs(M.SETS) do set_names[s.name] = true end
  for _, r in ipairs(M.ROSTER) do ids[r.id] = true end
  for _, s in ipairs(type(part.SETS) == "table" and part.SETS or {}) do
    if type(s) == "table" and type(s.name) == "string" and not set_names[s.name] then
      set_names[s.name] = true
      M.SETS[#M.SETS + 1] = s
    else
      log.info("kr1 heroes: %s set %s skipped", name, tostring(type(s) == "table" and s.name))
    end
  end
  for _, r in ipairs(type(part.ROSTER) == "table" and part.ROSTER or {}) do
    if type(r) == "table" and type(r.id) == "string" and not ids[r.id] then
      ids[r.id] = true
      M.ROSTER[#M.ROSTER + 1] = r
    else
      log.info("kr1 heroes: %s row %s skipped", name, tostring(type(r) == "table" and r.id))
    end
  end
end

for _, name in ipairs(M.PARTS) do
  local part = load_part(name)
  if part then
    merge(part, name)
    M.parts_loaded = M.parts_loaded + 1
  end
end

return M
