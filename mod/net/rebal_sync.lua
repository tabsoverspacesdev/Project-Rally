-- mod/net/rebal_sync.lua: the host's per-level rebalance descriptor and the
-- joiner's check of it (W16A-19; wired into the start packet in W16B).
--
-- Plan: docs/design/multiplayer-2p-to-6p-rebalance-plan.md sections 1 and 3.
-- Audit: security/AUDIT-2026-12-23-rebal-architecture.md (section 6).
-- The host picks the ruleset, fixed per level. At level start it sends one
-- compact descriptor (nest it under one packet key; `rs` is already a
-- host_authority field name):
--   { rv = 1, rs = "okr"|"classic", n = 1..6 (MAX_LIVE_PLAYERS), imp = bool,
--     h = H(n), b = B(n), f = f(n), xp = 1/f(n), th = "<16 hex>",
--     rid = round id, li = level index, md = mode }   (last three optional)
-- h, b, f, xp come from mod/content/rebal_scaling.lua (the only data module,
-- never the mod.coop.rebal facade) at n; under classic they are all 1.
-- th is own_hash(): the scaling table plus the tower and hero rebalance tables
-- (EXTRA_MODULES), computed once per process and cached, so a joiner whose
-- build has other numbers refuses the level instead of running them.
--
-- receive() is the joiner's check. A descriptor passes only when every item
-- holds, else it is dropped, counted and logged (error once per reason per
-- round, debug after that, so a flood can't feed the peer log):
--   sender: the transport's sender is the session host (host pid known, not
--     0 before the handshake), and we are not the host. The host never adopts
--     a descriptor from anyone, so a joiner can't overwrite the host's ruleset.
--   body: a plain table (fields read with rawget).
--   rv: exactly RV. rs: exactly "okr" or "classic" (no other string, case or
--     type), and equal to ctx.session_ru when given (reason "ru").
--   n: a finite whole number 1..MAX_LIVE_PLAYERS (never over N_MAX).
--   imp: a boolean.
--   rid / li / md: whole numbers in range when present; equal to
--     ctx.round_id / level_idx / mode when those are given ("round", "level",
--     "mode"). A new ctx.round_id starts a fresh round: its descriptor
--     replaces the last one only once it passes every check (S16F-3).
--   h, b, f, xp: finite numbers inside BOUNDS that equal our own table's
--     values at n (1 each under classic), within EPS.
--   th: a string equal to our own cached own_hash().
--   fixed: a round keeps its first accepted descriptor; a different one later
--     in the same round is refused.
-- The result is a fresh table of the known fields; nothing else of the peer's
-- table goes on. Nothing accepted: verified() is false and the level must not
-- start.

local M = {}

local bit = require("bit")
local log = require("mod.logger").get("REBAL_SYNC")

M.RV = 1
M.RULESETS = { okr = true, classic = true }
M.N_MIN, M.N_MAX = 1, 6
-- R4: seats in a live lobby, on host and joiner (W33C: 6, owner 2026-12-25,
-- = N_MAX and transport.MAX_PLAYERS). allow_six only maps a host count over
-- it to the 6P values (TASK-711 loopback runs); the joiner's n stays <= N_MAX.
M.MAX_LIVE_PLAYERS = 6
M.EPS = 1e-9
-- Round binding ranges, as command_exec.lua's MAX_ROUND_ID, MAX_LEVEL_IDX
-- and MAX_GAME_MODE.
M.MAX_ROUND_ID, M.MAX_LEVEL_IDX, M.MAX_MODE = 2147483647, 99, 4
-- Sanity range of each multiplier before the compare with our own table.
-- Shared with the code that applies the multipliers (R12): use M.in_bounds.
M.BOUNDS = {
  h = { 1, 3 }, b = { 1, 3 }, f = { 0.1, 1 }, xp = { 1, 10 },
}
M.MULTS = { "h", "b", "f", "xp" }
-- Data table field per descriptor multiplier.
M.DATA_FIELD = {
  h = "ENEMY_HP_MULT", b = "BOSS_HP_MULT", f = "HERO_DMG_MULT", xp = "HERO_XP_MULT",
}
-- R3: the one rebalance data module, the same on host and joiner.
M.DATA_MODULES = { "mod.content.rebal_scaling" }
-- C9: tower and hero rebalance tables folded into th, in this order (pure
-- data modules; one that doesn't load hashes as absent).
M.EXTRA_MODULES = {
  "mod.content.rebal_towers_basic", "mod.content.rebal_towers_kr1",
  "mod.content.rebal_towers_krf", "mod.content.rebal_towers_kro",
  "mod.content.rebal_heroes_kr1", "mod.content.rebal_heroes_krf",
  "mod.content.rebal_heroes_kro",
}
M.HASH_DEPTH = 8
-- R7 round binding: descriptor field, ctx / opts field, refusal reason, max.
M.BIND = {
  { "rid", "round_id", "round", M.MAX_ROUND_ID },
  { "li", "level_idx", "level", M.MAX_LEVEL_IDX },
  { "md", "mode", "mode", M.MAX_MODE },
}
-- Every field a descriptor copy carries.
M.FIELDS = { "rv", "rs", "n", "imp", "h", "b", "f", "xp", "th", "rid", "li", "md" }
M.WHY = { body = true, sender = true, host = true, rv = true, rs = true, ru = true,
  n = true, imp = true, round = true, level = true, mode = true, h = true, b = true,
  f = true, xp = true, th = true, data = true, fixed = true }

local function finite(v)
  return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

local function whole_in(v, lo, hi)
  return finite(v) and v >= lo and v <= hi and v == math.floor(v)
end

local function new_stats()
  return { ok = 0, refused = 0, why = {}, logged = {} }
end

M._data = nil      -- set_data() override (tests, W16B)
M._active = nil    -- this round's descriptor (host: own; joiner: accepted)
M._round = nil     -- ctx.round_id of the round being answered
M._hash = nil      -- own_hash() cache: { data = <table or false>, h = "<16 hex>" }
M._hash_runs = 0   -- own_hash() computations in this process
M._hash_extras = 0 -- EXTRA_MODULES that loaded in the last computation
M.stats = new_stats()

-- Level entry, restart and a new round: the next descriptor is accepted
-- fresh. The cached hash stays (it is per process).
function M.reset()
  M._active = nil
  M._round = nil
  M.stats = new_stats()
end

-- Use t as the rebalance data table (nil: look the modules up again). Drops
-- the cached hash.
function M.set_data(t)
  M._data = t
  M._hash = nil
end

-- The rebalance data table, or nil when no data module loads.
function M.data()
  if type(M._data) == "table" then return M._data end
  for _, name in ipairs(M.DATA_MODULES) do
    local ok, t = pcall(require, name)
    if ok and type(t) == "table" then return t end
  end
  return nil
end

-- True when v is a finite number inside BOUNDS[k] (k one of MULTS).
function M.in_bounds(k, v)
  local lim = M.BOUNDS[k]
  return lim ~= nil and finite(v) and v >= lim[1] and v <= lim[2]
end

-- Hashing: FNV-1a and sdbm over a canonical text of the table (sorted keys,
-- numbers as %.17g, functions skipped), 16 hex.
local FNV_BASIS, SDBM_BASIS = bit.tobit(0x811c9dc5), 0

local function mix(h1, h2, s)
  local bxor, lshift, tobit = bit.bxor, bit.lshift, bit.tobit
  for i = 1, #s do
    local c = s:byte(i)
    h1 = bxor(h1, c)
    h1 = tobit(h1 + lshift(h1, 1) + lshift(h1, 4) + lshift(h1, 7)
      + lshift(h1, 8) + lshift(h1, 24))
    h2 = tobit(c + lshift(h2, 6) + lshift(h2, 16) - h2)
  end
  return h1, h2
end

local function scalar_text(v)
  local tv = type(v)
  if tv == "number" then return "n" .. string.format("%.17g", v) end
  if tv == "string" then return "s" .. #v .. ":" .. v end
  if tv == "boolean" then return v and "T" or "F" end
  return nil
end

local function key_less(a, b)
  return a.text < b.text
end

-- Appends the canonical text of t to out; seen guards cycles.
local function canon(t, out, depth, seen)
  if depth > M.HASH_DEPTH or seen[t] then
    out[#out + 1] = "!"
    return
  end
  seen[t] = true
  local keys = {}
  for k, v in pairs(t) do
    local kt = scalar_text(k)
    if kt and (type(v) == "table" or scalar_text(v)) then
      keys[#keys + 1] = { text = kt, v = v }
    end
  end
  table.sort(keys, key_less)
  out[#out + 1] = "{"
  for _, e in ipairs(keys) do
    out[#out + 1] = e.text .. "="
    if type(e.v) == "table" then
      canon(e.v, out, depth + 1, seen)
    else
      out[#out + 1] = scalar_text(e.v)
    end
    out[#out + 1] = ";"
  end
  out[#out + 1] = "}"
  seen[t] = nil
end

local function canon_text(t)
  local out = {}
  canon(t, out, 1, {})
  return table.concat(out)
end

local function hex16(s)
  local h1, h2 = mix(FNV_BASIS, SDBM_BASIS, s)
  return bit.tohex(h1, 8) .. bit.tohex(h2, 8)
end

-- Our own th: the data table plus every EXTRA_MODULES table, computed once
-- per process and data table (set_data drops it). Never per frame.
function M.own_hash()
  local data = M.data() or false
  local c = M._hash
  if c and c.data == data then return c.h end
  local parts = { type(data) == "table" and canon_text(data) or "none" }
  local loaded = 0
  for _, name in ipairs(M.EXTRA_MODULES) do
    local ok, t = pcall(require, name)
    if ok and type(t) == "table" then
      loaded = loaded + 1
      parts[#parts + 1] = scalar_text(name) .. "=" .. canon_text(t)
    else
      parts[#parts + 1] = scalar_text(name) .. "=absent"
    end
  end
  local h = hex16(table.concat(parts, ";"))
  M._hash = { data = data, h = h }
  M._hash_runs = M._hash_runs + 1
  M._hash_extras = loaded
  return h
end

-- 16 hex of table t alone; no argument: own_hash(). "none" for a non-table.
function M.table_hash(t)
  if t == nil then return M.own_hash() end
  if type(t) ~= "table" then return "none" end
  return hex16(canon_text(t))
end

-- Our own multipliers {h, b, f, xp} for rs at n, or nil and a reason.
local function own_mults(rs, n, data)
  local m = {}
  if rs == "classic" then
    for _, k in ipairs(M.MULTS) do m[k] = 1 end
    return m
  end
  if type(data) ~= "table" then return nil, "data" end
  for _, k in ipairs(M.MULTS) do
    local col = data[M.DATA_FIELD[k]]
    local v = type(col) == "table" and col[n] or nil
    if not M.in_bounds(k, v) then return nil, "data" end
    m[k] = v
  end
  return m
end
M._own_mults = own_mults

-- Host: a lobby size as the descriptor's n, or nil for anything that is not
-- a whole number >= 1 or is over MAX_LIVE_PLAYERS without allow_six (with
-- it, 8 is reserved and uses 6P values).
function M.lobby_n(count, allow_six)
  if not whole_in(count, M.N_MIN, math.huge) then return nil end
  if count > M.MAX_LIVE_PLAYERS and allow_six ~= true then return nil end
  return math.min(count, M.N_MAX)
end

-- A fresh copy of a descriptor's known fields.
function M.copy(d)
  local out = {}
  for _, k in ipairs(M.FIELDS) do out[k] = d[k] end
  return out
end

-- Host, at level start: the descriptor for ruleset rs, lobby size count and
-- Impossible flag imp, kept as this round's; nil and a reason on bad input.
-- opts: allow_six, session_ru (rs must equal it), round_id, level_idx, mode.
function M.host_start(rs, count, imp, opts)
  opts = type(opts) == "table" and opts or {}
  if type(rs) ~= "string" or not M.RULESETS[rs] then
    log.error("host descriptor refused: rs")
    return nil, "rs"
  end
  if opts.session_ru ~= nil and rs ~= opts.session_ru then
    log.error("host descriptor refused: ru")
    return nil, "ru"
  end
  local n = M.lobby_n(count, opts.allow_six == true)
  if not n then
    log.error("host descriptor refused: n")
    return nil, "n"
  end
  local data = M.data()
  local m, why = own_mults(rs, n, data)
  if not m then
    log.error("host descriptor refused: %s", why)
    return nil, why
  end
  local d = { rv = M.RV, rs = rs, n = n, imp = imp == true,
    h = m.h, b = m.b, f = m.f, xp = m.xp, th = M.own_hash() }
  for _, bd in ipairs(M.BIND) do
    local v = opts[bd[2]]
    if v ~= nil then
      if not whole_in(v, 1, bd[4]) then
        log.error("host descriptor refused: %s", bd[3])
        return nil, bd[3]
      end
      d[bd[1]] = v
    end
  end
  M._active = d
  M._round = d.rid
  log.info("host level ruleset %s n=%d imp=%s th=%s", rs, n, tostring(d.imp), d.th)
  return M.copy(d)
end

local function same(a, b)
  for _, k in ipairs(M.FIELDS) do
    if M.BOUNDS[k] then
      if math.abs(a[k] - b[k]) > M.EPS then return false end
    elseif a[k] ~= b[k] then
      return false
    end
  end
  return true
end

local function refuse(why)
  local s = M.stats
  s.refused = s.refused + 1
  s.why[why] = (s.why[why] or 0) + 1
  if not s.logged[why] then
    s.logged[why] = true
    log.error("descriptor dropped: %s", why)
  else
    log.debug("descriptor dropped: %s", why)
  end
  return nil, why
end

-- The checks on the body alone (ctx gives session_ru, allow_six and the
-- round binding); a fresh descriptor or nil and a reason.
local function clean(d, data, ctx)
  if type(d) ~= "table" then return nil, "body" end
  local rv, rs, n, imp = rawget(d, "rv"), rawget(d, "rs"), rawget(d, "n"), rawget(d, "imp")
  if rv ~= M.RV or type(rv) ~= "number" then return nil, "rv" end
  if type(rs) ~= "string" or M.RULESETS[rs] ~= true then return nil, "rs" end
  if ctx.session_ru ~= nil and rs ~= ctx.session_ru then return nil, "ru" end
  local n_max = math.min(M.MAX_LIVE_PLAYERS, M.N_MAX)
  if not whole_in(n, M.N_MIN, n_max) then return nil, "n" end
  if type(imp) ~= "boolean" then return nil, "imp" end
  local out = { rv = rv, rs = rs, n = n, imp = imp }
  for _, bd in ipairs(M.BIND) do
    local v, want = rawget(d, bd[1]), ctx[bd[2]]
    if v ~= nil and not whole_in(v, 1, bd[4]) then return nil, bd[3] end
    if want ~= nil and v ~= want then return nil, bd[3] end
    out[bd[1]] = v
  end
  local own, why = own_mults(rs, n, data)
  if not own then return nil, why end
  for _, k in ipairs(M.MULTS) do
    local v = rawget(d, k)
    if not M.in_bounds(k, v) then return nil, k end
    if math.abs(v - own[k]) > M.EPS then return nil, k end
    out[k] = own[k]
  end
  local th = rawget(d, "th")
  if type(th) ~= "string" or th ~= M.own_hash() then return nil, "th" end
  out.th = th
  return out
end
M._clean = clean

-- Joiner: one descriptor d from transport sender from_pid. ctx: is_host,
-- host_pid (the session host's pid; 0/nil before the handshake), session_ru,
-- allow_six, round_id / level_idx / mode of the start being answered.
-- Returns a fresh descriptor, kept as this round's, or nil and the reason.
function M.receive(d, from_pid, ctx)
  ctx = type(ctx) == "table" and ctx or {}
  local rid = ctx.round_id
  -- R7: a new start counts and logs afresh (keyed on stats.rid, so a flood
  -- of refused rounds still logs once per reason). S16F-3: the last valid
  -- descriptor and _round stay latched until a new one passes every check.
  if rid ~= nil and rid ~= M.stats.rid then
    M.stats = new_stats()
    M.stats.rid = rid
  end
  local new_round = rid ~= nil and rid ~= M._round
  if ctx.is_host then return refuse("host") end
  local host_pid = ctx.host_pid
  if not whole_in(host_pid, 1, math.huge) or from_pid ~= host_pid then
    return refuse("sender")
  end
  local out, why = clean(d, M.data(), ctx)
  if not out then return refuse(why) end
  if M._active and not new_round and not same(M._active, out) then
    return refuse("fixed")
  end
  M._active = out
  if rid ~= nil then M._round = rid end
  M.stats.ok = M.stats.ok + 1
  if M.stats.ok == 1 then
    log.info("joined level ruleset %s n=%d imp=%s th=%s (host's setting)",
      out.rs, out.n, tostring(out.imp), out.th)
  end
  return M.copy(out)
end

-- This round's descriptor (a copy), or nil before host_start / receive.
function M.active()
  return M._active and M.copy(M._active) or nil
end

-- S712A-2: the level's latched ruleset ("okr" / "classic"), or nil.
function M.latched_ruleset()
  return M._active and M._active.rs or nil
end

-- True when this round's latched descriptor is okr.
function M.is_coop_okr()
  return M._active ~= nil and M._active.rs == "okr"
end

-- True when this round's descriptor is set and its th is our own (cached)
-- hash, and, with round_id, it is that round's: the level may start.
function M.verified(round_id)
  local a = M._active
  if a == nil or a.th ~= M.own_hash() then return false end
  return round_id == nil or a.rid == round_id
end

-- One info line per level with the counts.
function M.log_totals()
  local s = M.stats
  if s.ok == 0 and s.refused == 0 then return end
  local parts = {}
  for why in pairs(M.WHY) do
    if s.why[why] then parts[#parts + 1] = why .. "=" .. s.why[why] end
  end
  table.sort(parts)
  log.info("[REBAL_SYNC] ok=%d refused=%d %s", s.ok, s.refused, table.concat(parts, " "))
end

return M
