-- coop/rebal_towers.lua - the ReBBBorn tower values on live templates
-- (docs/design/multiplayer-2p-to-6p-rebalance-plan.md section 3.1).
--
-- One Kingdom Rebalanced co-op only (R9/R10, S712A-2/-5). The gate is the
-- level's latched descriptor, mod.net.rebal_sync.active().rs, fixed from
-- level start to level end; fuse and classic_rules are never read. No
-- descriptor (solo, map, no session), rs "classic", or a ctx.latched_rs that
-- differs from the descriptor's: nothing is applied and every value already
-- applied is put back.
--
-- Ported copies (Grand Rally): xgame_loader puts a port's template that
-- clashes with the running game's in as base .. "__" .. src (TASK-641
-- tagged_template, "bolt_necromancer__krf") and a content set's live_names
-- one as src .. "__" .. base (TASK-446); src is kr1, krf or kro. Such a
-- live copy gets the row of base from its own source part only (never the
-- running game's row), is snapshotted under its live name and restored too.
--
-- Data: mod.content.rebal_towers_{basic,kr1,krf,kro}, each loaded once with
-- pcall(require) (a missing module is logged once and counts as empty).
-- Their sheet-shaped M.TOWERS rows are the importer's input (spec section 5:
-- "a new data table plus an importer in tools/") and are not read here; the
-- runtime reads the template-path tables:
--   PATCH = { [template] = { ["tower.price"] = 70,
--                            ["attacks.list.1.cooldown"] = 0.8, ... } }
--     A path is dot-separated; an all-digit segment is an array index.
--     Values are finite numbers or booleans (input fields only). A field
--     named as a derived column (DPS, EHP, Total, Subtotal) is never set.
--     Soldier, bullet and power templates are rows like any other.
--   SUBS  = { [tower template] = { "<soldier/bullet/power template>", ... } }
--     apply_one(E, tower) applies these too (a ported tower's own parts).
--   TREES = { { name = "Rangers Hideout", parts = { tmpl, ... }, total = 2445 } }
--     The sheet's tree Total. Never set; recomputed from the parts'
--     tower.price, and a mismatch is logged once as typo_fixed.
-- A later module wins a template's field (basic, kr1, krf, kro order).
--
-- Snapshot: before the first write to a field, its vanilla value (or its
-- absence) goes into M._vanilla[template] together with the template table
-- written to. restore() puts every one back and forgets the snapshot, so a
-- later apply snapshots again. Only leaves whose parent tables already exist
-- and whose vanilla value is nil or of the data's type are written; no table
-- is ever created or replaced, so restore is exact.
-- Never throws: errors are logged and the call returns 0.
local M = {}

local function logger()
  local ok, lg = pcall(require, "mod.logger")
  if ok and type(lg) == "table" and type(lg.get) == "function" then
    local okg, l = pcall(lg.get, "REBAL")
    if okg and type(l) == "table" then return l end
  end
  local none = function() end
  return { info = none, error = none, debug = none }
end
local log = logger()

M.PARTS = { "basic", "kr1", "krf", "kro" }
-- Parts that are a game: xgame_loader's source names (its TAG without "__").
M.SOURCES = { "kr1", "krf", "kro" }
M.MODULE_PREFIX = "mod.content.rebal_towers_"
M.SYNC_MODULE = "mod.net.rebal_sync"
M.OKR = "okr"
-- Derived sheet columns (3.1 item 3): never imported.
M.DERIVED = { dps = true, dps_per_100g = true, ehp = true, total = true, subtotal = true,
  total_price = true }

M._vanilla = {}      -- template -> { ref = <template table>, fields = { [path] = { had, v } } }
M._index = nil       -- built once from the data modules
M._by_part = nil     -- part -> template -> that part's own row (ported copies)
M._passes = setmetatable({}, { __mode = "k" })  -- entities table -> applied once
M._skipped = {}      -- "<kind> <name>" already logged once
M.typo_fixed = {}    -- tree name -> { sheet = n, parts = n }

local function once(key, fmt, ...)
  if M._skipped[key] then return end
  M._skipped[key] = true
  log.info(fmt, ...)
end

local function sorted_keys(t)
  local keys = {}
  for k in pairs(t) do keys[#keys + 1] = k end
  table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
  return keys
end

-- "attacks.list.1.cooldown" -> { "attacks", "list", 1, "cooldown" }, or nil.
local function split_path(path)
  if type(path) ~= "string" or path == "" then return nil end
  local segs = {}
  for seg in (path .. "."):gmatch("([^.]*)%.") do
    if seg:match("^%d+$") then
      segs[#segs + 1] = tonumber(seg)
    elseif seg:match("^[%a_][%w_]*$") then
      segs[#segs + 1] = seg
    else
      return nil
    end
  end
  return segs
end

local function good_value(v)
  if type(v) == "boolean" then return true end
  return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

local function load_part(part)
  local name = M.MODULE_PREFIX .. part
  local ok, data = pcall(require, name)
  if not ok or type(data) ~= "table" then
    once("data " .. part, "[REBAL] no data %s", name)
    return nil
  end
  if type(data.PATCH) ~= "table" then
    once("patch " .. part, "[REBAL] no PATCH table in %s", name)
  end
  return data
end

-- The sheet's tree Totals against the sum of the parts' prices (3.1 item 3).
local function check_trees(part, data, towers)
  if type(data.TREES) ~= "table" then return end
  for i, tree in ipairs(data.TREES) do
    local name = type(tree) == "table" and tostring(tree.name or (part .. ":" .. i)) or nil
    if name and type(tree.parts) == "table" and type(tree.total) == "number" then
      local sum, whole = 0, true
      for _, p in ipairs(tree.parts) do
        local row = towers[p]
        local price = row and row.fields["tower.price"]
        if type(price) == "number" then sum = sum + price else whole = false end
      end
      if not whole then
        once("tree " .. name, "[REBAL] import skip tree %s (a part has no price)", name)
      elseif sum ~= tree.total then
        M.typo_fixed[name] = { sheet = tree.total, parts = sum }
        once("typo " .. name, "[REBAL] typo_fixed %s sheet=%s parts=%s", name,
          tostring(tree.total), tostring(sum))
      end
    end
  end
end

local function row_of(rows, tmpl)
  local row = rows[tmpl] or { fields = {}, subs = {} }
  rows[tmpl] = row
  return row
end

-- template -> { fields = { [path] = value }, paths = { sorted }, subs = { ... } },
-- merged over the parts; and part -> the same shape with that part's rows only.
local function build_index()
  local towers, by_part = {}, {}
  for _, part in ipairs(M.PARTS) do
    local data = load_part(part)
    local own = {}
    by_part[part] = own
    if data and type(data.PATCH) == "table" then
      for _, tmpl in ipairs(sorted_keys(data.PATCH)) do
        local rows = data.PATCH[tmpl]
        if type(tmpl) == "string" and type(rows) == "table" then
          local row = row_of(towers, tmpl)
          local prow = row_of(own, tmpl)
          for _, path in ipairs(sorted_keys(rows)) do
            local v = rows[path]
            local segs = split_path(path)
            if not segs or not good_value(v) then
              once("bad " .. tmpl .. " " .. tostring(path),
                "[REBAL] import skip %s %s (bad path or value)", tmpl, tostring(path))
            elseif M.DERIVED[tostring(segs[#segs]):lower()] then
              once("derived " .. tmpl .. " " .. path,
                "[REBAL] import skip %s %s (derived column)", tmpl, path)
            else
              row.fields[path] = v
              prow.fields[path] = v
            end
          end
        end
      end
      if type(data.SUBS) == "table" then
        for _, tower in ipairs(sorted_keys(data.SUBS)) do
          local list = data.SUBS[tower]
          if type(tower) == "string" and type(list) == "table" then
            local row = row_of(towers, tower)
            local prow = row_of(own, tower)
            for _, sub in ipairs(list) do
              if type(sub) == "string" then
                row.subs[#row.subs + 1] = sub
                prow.subs[#prow.subs + 1] = sub
              end
            end
          end
        end
      end
      check_trees(part, data, towers)
    end
  end
  for _, row in pairs(towers) do row.paths = sorted_keys(row.fields) end
  for _, own in pairs(by_part) do
    for _, row in pairs(own) do row.paths = sorted_keys(row.fields) end
  end
  return towers, by_part
end

local function index()
  if not M._index then M._index, M._by_part = build_index() end
  return M._index
end

-- A ported copy's live name -> base, src, the src part's row of base; or nil.
local function ported_of(name)
  index()
  for _, src in ipairs(M.SOURCES) do
    local own = M._by_part[src] or {}
    local tail, head = "__" .. src, src .. "__"
    local base
    if #name > #tail and name:sub(-#tail) == tail then
      base = name:sub(1, -#tail - 1)
    elseif #name > #head and name:sub(1, #head) == head then
      base = name:sub(#head + 1)
    end
    if base and own[base] then return base, src, own[base] end
  end
  return nil
end

-- The level's latched ruleset (R9/R10): rs, or nil and why it is not there.
-- Only rebal_sync's descriptor counts; fuse and classic_rules are not read.
local function latched(ctx)
  local ok, rsync = pcall(require, M.SYNC_MODULE)
  local d
  if ok and type(rsync) == "table" and type(rsync.active) == "function" then
    local okd, v = pcall(rsync.active)
    if okd and type(v) == "table" then d = v end
  end
  if not d or type(d.rs) ~= "string" then return nil, "no descriptor" end
  local want = type(ctx) == "table" and ctx.latched_rs or nil
  if want ~= nil and want ~= d.rs then return nil, "ctx latched_rs mismatch" end
  return d.rs, d.rs
end

local function entities(E)
  if type(E) == "table" and type(E.entities) == "table" then return E.entities end
  return nil
end

-- The parent table of a path inside t, or nil when a step is missing.
local function parent_of(t, segs)
  local cur = t
  for i = 1, #segs - 1 do
    cur = cur[segs[i]]
    if type(cur) ~= "table" then return nil end
  end
  return cur
end

-- One row into the template E names tmpl (snapshot keyed by that live name).
-- optional: an absent template is not logged (a ported copy not loaded).
-- Returns the number of fields written.
local function apply_row(ents, tmpl, row, optional)
  if not row or #row.paths == 0 then return 0 end
  local t = ents[tmpl]
  if type(t) ~= "table" then
    if not optional then once("tmpl " .. tmpl, "[REBAL] import skip %s", tmpl) end
    return 0
  end
  local snap = M._vanilla[tmpl]
  if snap and snap.ref ~= t then
    log.debug("[REBAL] %s template table replaced: new snapshot", tmpl)
    snap = nil
  end
  if not snap then
    snap = { ref = t, fields = {} }
    M._vanilla[tmpl] = snap
  end
  local n = 0
  for _, path in ipairs(row.paths) do
    local v = row.fields[path]
    local segs = split_path(path)
    local parent = parent_of(t, segs)
    local key = segs[#segs]
    local old = parent and parent[key]
    if not parent then
      once("field " .. tmpl .. " " .. path, "[REBAL] import skip %s %s (no such field)", tmpl,
        path)
    elseif old ~= nil and type(old) ~= type(v) and not snap.fields[path] then
      once("field " .. tmpl .. " " .. path, "[REBAL] import skip %s %s (vanilla is %s)", tmpl,
        path, type(old))
    else
      if not snap.fields[path] then snap.fields[path] = { had = old ~= nil, v = old } end
      parent[key] = v
      n = n + 1
    end
  end
  if not next(snap.fields) then M._vanilla[tmpl] = nil end
  return n
end

-- The live copies of base ported from each source that has a row for it.
-- Returns fields written, templates written.
local function apply_ported(ents, base)
  local n, m = 0, 0
  for _, src in ipairs(M.SOURCES) do
    local row = M._by_part[src] and M._by_part[src][base]
    if row then
      for _, live in ipairs({ base .. "__" .. src, src .. "__" .. base }) do
        local w = apply_row(ents, live, row, true)
        if w > 0 then n, m = n + w, m + 1 end
      end
    end
  end
  return n, m
end

-- A sub of a tower ported from src: its live copy from src when E has one
-- (with src's row), else its plain name (merged row). Returns name, row.
local function live_sub(ents, sub, src)
  local row = src and M._by_part[src] and M._by_part[src][sub]
  if row then
    for _, live in ipairs({ sub .. "__" .. src, src .. "__" .. sub }) do
      if type(ents[live]) == "table" then return live, row end
    end
  end
  return sub, index()[sub]
end

local function do_restore()
  local n, m = 0, 0
  for _, tmpl in ipairs(sorted_keys(M._vanilla)) do
    local snap = M._vanilla[tmpl]
    m = m + 1
    for _, path in ipairs(sorted_keys(snap.fields)) do
      local f = snap.fields[path]
      local segs = split_path(path)
      local parent = segs and parent_of(snap.ref, segs)
      if parent then
        if f.had then parent[segs[#segs]] = f.v else parent[segs[#segs]] = nil end
        n = n + 1
      end
    end
  end
  M._vanilla = {}
  M._passes = setmetatable({}, { __mode = "k" })
  if n > 0 then log.info("[REBAL] restored %d fields in %d templates", n, m) end
  return n
end

-- Every vanilla value back, bit for bit. Returns the number of fields restored.
function M.restore(E)
  local ok, n = pcall(do_restore)
  if not ok then
    log.error("[REBAL] restore failed: %s", tostring(n):sub(1, 160))
    return 0
  end
  return n
end

-- Not a co-op okr level (no latched descriptor, classic, ctx mismatch):
-- restore and refuse. Returns true when the caller must stop.
local function refuse_inactive(E, what, ctx)
  local rs, why = latched(ctx)
  if rs == M.OKR then return false end
  M.restore(E)
  once("inactive " .. what .. " " .. why, "[REBAL] inactive (%s): %s refused, vanilla towers",
    why, what)
  return true
end

-- Every data template present in E (boot / level start), and every ported
-- copy of one. Returns fields written. The summary is info on the first pass
-- over an entities table and debug on a re-apply (R20).
function M.apply_all(E, ctx)
  local ok, n = pcall(function()
    if refuse_inactive(E, "apply_all", ctx) then return 0 end
    local ents = entities(E)
    if not ents then
      log.error("[REBAL] apply_all: no entity_db")
      return 0
    end
    local total, tmpls = 0, 0
    for _, tmpl in ipairs(sorted_keys(index())) do
      local w = apply_row(ents, tmpl, index()[tmpl], false)
      if w > 0 then total, tmpls = total + w, tmpls + 1 end
      local pw, pm = apply_ported(ents, tmpl)
      total, tmpls = total + pw, tmpls + pm
    end
    local say = M._passes[ents] and log.debug or log.info
    M._passes[ents] = true
    say("[REBAL] applied %d fields in %d templates", total, tmpls)
    return total
  end)
  if not ok then
    log.error("[REBAL] apply_all failed: %s", tostring(n):sub(1, 160))
    return 0
  end
  return n
end

-- One template and its data subs (right after xgame_loader loads a ported
-- tower). tmpl is a plain name or a ported copy's live name (its source
-- part's row; its subs' live copies from that source when E has them).
-- Returns fields written.
function M.apply_one(E, tmpl, ctx)
  local ok, n = pcall(function()
    if refuse_inactive(E, "apply_one", ctx) then return 0 end
    local ents = entities(E)
    if not ents or type(tmpl) ~= "string" then
      log.error("[REBAL] apply_one: no entity_db or template")
      return 0
    end
    local _, src, prow = ported_of(tmpl)
    local row = prow or index()[tmpl]
    if not row then return 0 end
    local total = apply_row(ents, tmpl, row, false)
    for _, sub in ipairs(row.subs) do
      local live, srow = live_sub(ents, sub, src)
      total = total + apply_row(ents, live, srow, false)
    end
    log.debug("[REBAL] applied %s: %d fields", tmpl, total)
    return total
  end)
  if not ok then
    log.error("[REBAL] apply_one failed: %s", tostring(n):sub(1, 160))
    return 0
  end
  return n
end

-- The coop/rebal.lua facade's names: apply(E, ctx) -> count, and
-- apply_template(E, template table or name, ctx) -> true when it wrote a field.
function M.apply(E, ctx)
  return M.apply_all(E, ctx)
end

function M.apply_template(E, t, ctx)
  local name = t
  if type(t) == "table" then
    name = t.template_name
    local ents = entities(E)
    if type(name) ~= "string" or not ents or ents[name] ~= t then return false end
  end
  return M.apply_one(E, name, ctx) > 0
end

return M
