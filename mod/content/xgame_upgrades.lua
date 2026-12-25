-- Home star upgrades for ported towers (TASK-614 step 3; design
-- docs/design/cross-game-towers.md "G1 for every ported tower", research
-- docs/research/home-upgrade-trees-for-ported-towers.md).
--
-- A ported tower plays its HOME game's star tree at the levels the host's
-- session gives that game, capped by this level's cap:
--   level(c) = min(host tree[home][c], this level's max_level)
-- and the same on both sides (host_tree: the host's own trees, the joiner's
-- kept copy of what the host sent at this level's start).
--
-- How, keyed on each loader's home game, never on tower names:
--   pass     each loader's private pass runs its home game's upgrades.lua
--            (the source's UPGRADES_FILE, hashed into the join id) as the
--            pass's "upgrades", so the home game_scripts bind the home UP
--            (the crossbow's twin shot reads Frontiers' list). note_pass
--            keeps the pass, its db and that UP for the level.
--   apply    at difficulty:patch_templates (all/systems.lua:72-73: right
--            after the running UP:patch_templates, before DI), when the
--            running UP's max_level is this level's cap: the home UP gets
--            the clamped levels and runs its own patch_templates with the
--            pass's entity_db pointed at the private db again. Only the
--            private db's templates change; the ported ones are the same
--            tables as their copies in the running game's db, the running
--            game's own templates are never touched (research trap 4).
--   guard    a ported tower whose patched templates now name a template the
--            running game lacks (a mod or fx the port doesn't carry), or
--            whose home patch threw, is put back as it was before the patch
--            (level 0 templates, and its class 0 in the home UP its scripts
--            read, so every port of that class plays 0) with one error line
--            naming what it needs.
--   native   gap A (design Q5): the running game's own name lists (the
--            eagle, consecrate, roar; S1's summon lists) gain the barracks
--            and summons of every game whose towers are in this level
--            (mod/coop/xgame_buffs.lua, the same B1 append the loader does
--            on its private db).
-- S614-2 (receiver checklist): host_tree nil means level 0 on both sides;
-- read only in a level, after the host's start send (a host reads only
-- while a peer is in its session, when _send_upgrades_at_start ran before
-- its start_battle); every level clamped again here; the tree returned is
-- never written or kept.
-- Logs one info line per level and side: "xgame upgrades: <tower>=<game>:
-- <class>=<level> ... cap=<n>", and "xgame native lists: <game> +<n>".
local log = require("mod.logger").get("XGAME")
local xgame_buffs = require("mod.coop.xgame_buffs")

local M = {}

M.LEVEL_MAX = 5
-- Each home game's six classes (lockstep's UPGRADE_ORDER; kr1/kr2 the same,
-- KRO rocks and thunder for engineers and rain).
M.CLASSES = {
  kr1 = {"reinforcements", "archers", "engineers", "rain", "barracks", "mages"},
  kr2 = {"reinforcements", "archers", "engineers", "rain", "barracks", "mages"},
  kr3 = {"reinforcements", "archers", "rocks", "thunder", "barracks", "mages"},
}
-- A port's line (its menu's from_type, the wheel it hangs on) -> that
-- line's class in its home game. The artillery line is "engineer" in KR1 and
-- Frontiers wheels and "rock_thrower" in Origins'; its class is "rocks" in
-- Origins' tree, "engineers" in the others.
M.LINE_CLASS = {archer = "archers", barrack = "barracks", mage = "mages",
  engineer = "artillery", rock_thrower = "artillery"}
M.ARTILLERY = {kr1 = "engineers", kr2 = "engineers", kr3 = "rocks"}
M.SHORT = {reinforcements = "reinf", archers = "arch", engineers = "eng", rain = "rain",
  barracks = "bar", mages = "mage", rocks = "rocks", thunder = "thunder"}
M.WRAP_KEY = "_mp_xupgrades_original_patch"
M.MAX_WALK = 4096       -- tables one dependency walk visits, at most
M.MAX_NEEDS = 4         -- names a line shows per tower

M.MAX_REASON = 80

-- An error's first line for the log (S614-4): the loader's short() scrub,
-- since these lines reach the peer's log stream. Drive and UNC paths and a
-- chunk path Lua shortened to "..." (up to its ":<line>:") are blanked.
function M.short(err)
  local s = tostring(err):match("^[^\n]*")
  s = s:gsub("%.%.%.[^'\"]-(:%d+:)", "<path>%1")
  s = s:gsub("%.%.%.[^'\"]*", "<path>")
  s = s:gsub("\\\\[^'\"]*", "<path>")
  s = s:gsub("%a:[/\\][^'\"]*", "<path>")
  return s:sub(1, M.MAX_REASON)
end

-- Passes kept for this level, one per loader (the latest pass replaces).
local pending, order = {}, {}

-- A whole number 0..max, else nil.
local function whole(v, max)
  if type(v) ~= "number" or v ~= v or v < 0 or v > max then return nil end
  if math.floor(v) ~= v then return nil end
  return v
end

-- This level's cap: the running UP's max_level after its own patch (a level
-- with none keeps the last one, as the running game's towers do), whole
-- 0..LEVEL_MAX, else nil (no upgrade at all, as get_upgrade without a
-- max_level).
function M.level_cap()
  local UP = package.loaded["upgrades"]
  local cap = type(UP) == "table" and rawget(UP, "max_level") or nil
  if type(cap) == "number" and cap > M.LEVEL_MAX and cap == math.floor(cap) then
    cap = M.LEVEL_MAX
  end
  return whole(cap, M.LEVEL_MAX)
end

-- The host's tree for a game (a copy), or nil and why. A host reads only
-- while a peer is in its session (its start sent the trees first); a joiner
-- reads what it kept from the host's sends. Never the local save.
function M.tree_for(game)
  local ls = package.loaded["mod.net.lockstep"]
  if type(ls) ~= "table" or type(ls.host_tree) ~= "function" then return nil, "no session" end
  if not (ls.enabled == true and ls.lobby_ready == true) then return nil, "no session" end
  if ls.is_host then
    local ok, n = pcall(ls.get_connected_player_count)
    if not ok or type(n) ~= "number" or n < 2 then return nil, "no peer" end
  end
  local ok, tree = pcall(ls.host_tree, game)
  if not ok or type(tree) ~= "table" then return nil, "no tree" end
  return tree
end

-- A new table of the home game's six classes: each min(tree level, cap),
-- whole numbers only (anything else 0); all 0 with no tree or no cap. The
-- tree is only read.
function M.clamp_levels(game, tree, cap)
  local out = {}
  for _, class in ipairs(M.CLASSES[game] or {}) do
    local v = type(tree) == "table" and rawget(tree, class) or nil
    local lvl = 0
    -- NaN fails v >= 0; inf is not a level.
    if cap and type(v) == "number" and v >= 0 and v ~= math.huge
        and math.floor(v) == v then
      lvl = math.min(v, cap)
    end
    out[class] = lvl
  end
  return out
end

-- The class a port's line has in its home game, or nil.
function M.line_class(game, line)
  local c = M.LINE_CLASS[line]
  if c == "artillery" then return M.ARTILLERY[game] end
  return c
end

-- A loader's ported towers: {tower, line, templates}. The crossbow's own
-- templates are the module's TEMPLATES no port lists.
local function groups(L)
  local out, in_port = {}, {}
  for _, p in ipairs(type(L.TOWER_PORTS) == "table" and L.TOWER_PORTS or {}) do
    if type(p) == "table" and type(p.menu) == "table" and type(p.templates) == "table" then
      out[#out + 1] = {tower = p.menu.tower, line = p.menu.from_type, templates = p.templates}
      for _, n in ipairs(p.templates) do in_port[n] = true end
    end
  end
  if L.CROSSBOW and type(L.MENU) == "table" then
    local own = {}
    for _, n in ipairs(type(L.TEMPLATES) == "table" and L.TEMPLATES or {}) do
      if not in_port[n] then own[#own + 1] = n end
    end
    table.insert(out, 1, {tower = L.MENU.tower, line = L.MENU.from_type, templates = own})
  end
  return out
end

local function deep_copy(t, seen)
  if type(t) ~= "table" then return t end
  if seen[t] then return seen[t] end
  local c = {}
  seen[t] = c
  for k, v in pairs(t) do c[deep_copy(k, seen)] = deep_copy(v, seen) end
  return setmetatable(c, getmetatable(t))
end

-- Puts a template back as its snapshot, in place (the running game's db and
-- the loader's copied map hold this very table).
local function restore(t, snap)
  for k in pairs(t) do t[k] = nil end
  for k, v in pairs(snap) do t[k] = v end
end

-- Names of templates the private db has and the running game's db lacks,
-- named anywhere in a group's templates (not in name lists, not under a
-- table marked disabled = true: revive.fx while revive is off), as a set.
local function needs(g, db, liveE, name_lists)
  local out, seen, n = {}, {}, 0
  local function walk(t)
    if seen[t] or n >= M.MAX_WALK then return end
    seen[t] = true
    n = n + 1
    if rawget(t, "disabled") == true then return end
    for k, v in pairs(t) do
      if type(v) == "table" then
        if not name_lists[k] then walk(v) end
      elseif type(v) == "string" and rawget(db.entities, v) ~= nil
          and liveE.entities[v] == nil then
        out[v] = true
      end
    end
  end
  for _, name in ipairs(g.templates) do
    local t = rawget(db.entities, name)
    if type(t) == "table" then walk(t) end
  end
  return out
end

local function new_names(pre, post)
  local out = {}
  for name in pairs(post) do if not pre[name] then out[#out + 1] = name end end
  table.sort(out)
  return out
end

-- One loader's level: returns its line parts (one per tower here).
local function apply_one(rec, cap)
  local L, db, liveE = rec.loader, rec.db, rec.live.E
  local here = {}
  for _, g in ipairs(groups(L)) do
    local t = g.tower and rawget(db.entities, g.tower)
    if t ~= nil and liveE.entities[g.tower] == t then here[#here + 1] = g end
  end
  if #here == 0 then return {} end
  local game, parts = L.GAME, {}
  local up = rec.up
  if type(up) ~= "table" or up == package.loaded["upgrades"]
      or type(up.set_levels) ~= "function" or type(up.patch_templates) ~= "function" then
    for _, g in ipairs(here) do
      parts[#parts + 1] = g.tower .. "=" .. tostring(game) .. ":no home tree"
    end
    return parts
  end
  local tree, why = M.tree_for(game)
  local levels = M.clamp_levels(game, tree, cap)
  local name_lists = type(L.NAME_LISTS) == "table" and L.NAME_LISTS or {}
  for _, g in ipairs(here) do
    g.snap, g.pre = {}, needs(g, db, liveE, name_lists)
    for _, name in ipairs(g.templates) do
      local t = rawget(db.entities, name)
      if type(t) == "table" then g.snap[name] = deep_copy(t, {}) end
    end
  end
  -- The home UP's levels are what its scripts read at run time (get_upgrade:
  -- levels and max_level), so a class put back to 0 is 0 in the UP too:
  -- the patch runs again from the snapshots with that class at 0, and every
  -- port of that class plays 0 with it. Each round drops at least one class.
  local run = {}
  for k, v in pairs(levels) do run[k] = v end
  local need, off, ok, err = {}, {}, true, nil
  for round = 0, #(M.CLASSES[game] or {}) do
    for _, g in ipairs(round > 0 and here or {}) do
      for name, snap in pairs(g.snap) do restore(db.entities[name], deep_copy(snap, {})) end
    end
    local before = rec.pass.loading
    rec.pass.loading = true               -- the pass's entity_db: the private db
    ok, err = pcall(function()
      up:set_levels(run)
      up:patch_templates(cap)
    end)
    rec.pass.loading = before
    if not ok then break end
    local dropped, short_of = false, false
    for _, g in ipairs(here) do
      local missing = new_names(g.pre, needs(g, db, liveE, name_lists))
      if #missing > 0 then
        short_of = true
        local class = M.line_class(game, g.line)
        need[g] = need[g] or missing
        -- A class already at 0 (or none): another class's patch named it.
        local drop = class and (run[class] or 0) > 0 and {class} or M.CLASSES[game] or {}
        for _, c in ipairs(drop) do
          if run[c] ~= 0 then run[c], off[c], dropped = 0, off[c] or g.tower, true end
        end
      end
    end
    if not dropped then
      if short_of then ok, err = false, "still needs templates at level 0" end
      break
    end
  end
  if not ok then
    -- Everything back, every class 0 in the home UP.
    for _, g in ipairs(here) do
      for name, snap in pairs(g.snap) do restore(db.entities[name], deep_copy(snap, {})) end
    end
    for k in pairs(run) do run[k] = 0 end
    pcall(up.set_levels, up, run)
    log.error("xgame upgrades: %s home patch failed: %s", tostring(game), M.short(err))
  end
  for _, g in ipairs(here) do
    local class = M.line_class(game, g.line)
    local text = string.format("%s=%s:%s=%d", g.tower, game, M.SHORT[class] or "line?",
      class and levels[class] or 0)
    if not ok then
      text = text .. "(off:patch failed)"
    elseif need[g] then
      local shown = {}
      for i = 1, math.min(#need[g], M.MAX_NEEDS) do shown[i] = need[g][i] end
      local names = table.concat(shown, ",")
      if not rec.warned[g.tower .. names] then
        rec.warned[g.tower .. names] = true
        log.error("xgame upgrades: %s plays level 0, its home tree needs %s", g.tower, names)
      end
      text = text .. "(off:needs " .. names .. ")"
    elseif class and off[class] and (levels[class] or 0) > 0 then
      text = text .. "(off:with " .. off[class] .. ")"
    elseif not tree then
      text = text .. "(" .. tostring(why) .. ")"
    end
    g.snap, g.pre = nil, nil
    parts[#parts + 1] = text
  end
  return parts
end

-- Gap A: the running game's own lists gain the games whose towers are here.
local function native_lists(rec)
  local running = rawget(_G, "KR_GAME") or "kr1"
  local loaded = {[running] = true}
  local list = type(rec.loader.instances) == "function" and rec.loader.instances() or {}
  for _, l in ipairs(list) do
    if type(l.towers_here) == "function" and l.towers_here() == true then loaded[l.GAME] = true end
  end
  local games = {}
  for g in pairs(loaded) do if g ~= running then games[#games + 1] = g end end
  table.sort(games)
  local added = xgame_buffs.apply(rec.live.E.entities, running, loaded)
  return string.format("xgame native lists: %s +%d (%s)", running, added,
    #games > 0 and table.concat(games, ",") or "none")
end

-- The level's apply (the difficulty patch wrap). Every kept pass is used
-- once: a restart or the next level makes new ones.
function M.apply_level()
  local recs = {}
  for _, key in ipairs(order) do
    if pending[key] then recs[#recs + 1] = pending[key] end
  end
  pending, order = {}, {}
  if #recs == 0 then return end
  local cap = M.level_cap()
  local parts, first = {}, nil
  for _, rec in ipairs(recs) do
    local ok, p = pcall(apply_one, rec, cap)
    if not ok then
      log.error("xgame upgrades: %s not applied: %s", tostring(rec.loader.SOURCE), M.short(p))
    else
      for _, s in ipairs(p) do parts[#parts + 1] = s end
      if #p > 0 then first = first or rec end
    end
  end
  if not first then return end
  log.info("xgame upgrades: %s cap=%s", table.concat(parts, " "), tostring(cap or "none"))
  local ok, line = pcall(native_lists, first)
  if ok then log.info("%s", line) else
    log.error("xgame native lists: %s", M.short(line))
  end
end

M._wrapper = function(self, ...)
  local ok, err = pcall(M.apply_level)
  if not ok then log.error("xgame upgrades: %s", M.short(err)) end
  local orig = rawget(self, M.WRAP_KEY)
  if type(orig) ~= "function" then return nil end
  return orig(self, ...)
end

-- Wraps difficulty:patch_templates (all/systems.lua:73, right after the
-- running UP:patch_templates) once per module table; the original stays on
-- the module (WRAP_KEY). Wrapped again only when the original is back in
-- place (a reset took the wrap off). Anything else there is a wrap above
-- ours, which already calls ours: wrapping it would loop (S614-3).
function M.hook(DI)
  if type(DI) ~= "table" or type(DI.patch_templates) ~= "function" then return false end
  local orig, cur = rawget(DI, M.WRAP_KEY), DI.patch_templates
  if orig == nil or cur == orig then
    DI[M.WRAP_KEY] = cur
    DI.patch_templates = M._wrapper
  end
  return true
end

-- A loader's pass (xgame_loader run_pass, inside it, while its entity_db is
-- the private db): kept for this level's apply. require: the pass's own;
-- the home UP is its "upgrades" only when the source has an UPGRADES_FILE.
-- Never throws.
function M.note_pass(L, pass, db, require_fn, live)
  local ok, err = pcall(function()
    local up = nil
    if L.UPGRADES_FILE ~= nil then up = require_fn("upgrades") end
    local key = tostring(L.SOURCE)
    local prev = pending[key]
    if not prev then order[#order + 1] = key end
    pending[key] = {loader = L, pass = pass, db = db, up = up, live = live,
      warned = prev and prev.warned or M._warned_for(key)}
    -- No difficulty module (never in a game: all/systems.lua requires it):
    -- no apply, so no "xgame upgrades" line. Nothing logged at a pass (the
    -- loader's install lines are counted, t291).
    M.hook(package.loaded["difficulty"])
  end)
  if not ok then log.error("xgame upgrades: pass not kept: %s", M.short(err)) end
end

-- Error lines already logged, per loader, for the session.
local warned = {}
function M._warned_for(key)
  warned[key] = warned[key] or {}
  return warned[key]
end

-- Tests: drop every kept pass.
function M._reset()
  pending, order = {}, {}
end

return M
