-- net/snapshot.lua - snapshot playback for host-driven units (TASK-248, TASK-253)
--
-- The logic only: no game module, no transport, no store writes.
-- host_authority captures and drives; lockstep carries the parts and the ack.
--
-- Host: capture_parts(store, ht) every SNAP_INTERVAL_TICKS reads each unit the
-- filter takes (prototype: enemy_goblin) and returns one capture as 1 to
-- MAX_PARTS parts, each under PART_MAX_BYTES so it fits one unreliable Steam
-- packet (1200 B) with its envelope. Each part is a delta against the last
-- capture the client acked (b, its tick bt), or against nothing (b = 0, every
-- field), and covers the id range [lo, hi]; the parts of one capture cover
-- 1 .. ID_TOP without gaps. Values are absolute, so a record costs
-- the same whatever the baseline; the baseline only leaves unchanged fields out.
--
-- Part (JSON-friendly, integers and short strings only, no nil holes):
--   { s = seq, t = host tick, b = baseline seq or 0, bt = its tick,
--     p = part index, n = parts, lo, hi = id range, u = {rec...}, g = {id...} }
--   rec = { id, mask, fields in MASK order for each bit set }
--   x, y: floor(px * Q_POS); hp: floor(hp * Q_HP), 1 for 0 < hp < 1/Q_HP;
--   anim: sprite 1 name; ats: sprite 1 start tick; flip, dead, loop: 0/1;
--   pi, spi, ni: nav_path. g: ids in [lo, hi] gone since the baseline.
-- floor quantizing keeps sync_check's floor(x / 8) cell and floor(hp) exact.
--
-- Client: receive_part(part, now) checks every field and builds the capture's
-- frame from its own copy of the baseline. A part is readable alone: a lost
-- one costs only its own id range for that capture. A frame with every part
-- in is complete; the newest complete one is acked (ack_state) and may become
-- a baseline. unit_at_tick(id, T) draws by the client's own tick: between the
-- two frames around T that hold that id's range, then past the newest for
-- EXTRAP_TICKS, then nil (the copy's script takes over).

local M = {}

local log = require("mod.logger").get("SNAP")

M.Q_POS = 16                 -- position steps per px
M.Q_HP = 16                  -- hp steps per point
-- Top of the id ranges (TASK-487 r2): every host id, with no top at 99999 (an
-- honest host passes it in long levels). The client drives only host copies
-- (host_authority snap_drive), never a client-local id.
M.ID_TOP = 2147483647
M.POS_LIMIT = 16384          -- px, either sign
M.HP_LIMIT = 1000000
M.ATS_AHEAD = 600            -- ticks an animation start may lead the part's tick
M.MAX_TICK = 100000000       -- about 19 days at 60 ticks/s
M.MAX_UNITS = 512            -- records, gone ids and units held, per frame
M.ANIM_MAX_LEN = 48
M.TICK_LENGTH = 1 / 60
M.SNAP_INTERVAL_TICKS = 3    -- 20 captures a second (3 divides the net tick, 6)
M.PART_MAX_BYTES = 1100      -- a part's JSON; the snap envelope stays under 1199
M.MAX_PARTS = 8              -- per capture: at most 8.8 KB
M.RING = 32                  -- captures the host keeps as baselines (1.6 s)
M.FRAME_CAP = 64             -- frames the client keeps (3.2 s)
M.BUDGET_BURST = 32          -- client: parts taken at once (S248-1)
M.BUDGET_PER_S = 160         -- client: parts per second refill (honest: <= 8 x 20)

M.F_X, M.F_Y, M.F_ANIM, M.F_ATS, M.F_FLIP, M.F_HP, M.F_DEAD = 1, 2, 4, 8, 16, 32, 64
M.F_PI, M.F_SPI, M.F_NI = 128, 256, 512   -- nav_path (goal_line reads ni)
M.F_LOOP = 1024              -- sprite 1 loops (the copy's own script is off)
M.F_ALL = 2047
M.NAV_LIMIT = 100000         -- pi, spi, ni bound on the wire; the caller checks path_db
M.EXTRAP_TICKS = 6           -- by tick: past the newest frame, go on this far
M.FRESH_TICKS = 60           -- by tick: units are driven while the newest frame is this near
M.FRESH_AHEAD_TICKS = 600    -- ... and no further ahead of T than this (S248-7)
M.SCAN_FRAMES = 8            -- by tick: frames looked at each way for a unit (S253-2)
local FIELDS = {
  {bit = 1, key = "x", kind = "pos"},
  {bit = 2, key = "y", kind = "pos"},
  {bit = 4, key = "anim", kind = "anim"},
  {bit = 8, key = "ats", kind = "ats"},
  {bit = 16, key = "flip", kind = "flag"},
  {bit = 32, key = "hp", kind = "hp"},
  {bit = 64, key = "dead", kind = "flag"},
  {bit = 128, key = "pi", kind = "nav"},
  {bit = 256, key = "spi", kind = "nav"},
  {bit = 512, key = "ni", kind = "nav"},
  {bit = 1024, key = "loop", kind = "flag"},
}

M.TEMPLATES = {enemy_goblin = true}

local function has_bit(mask, bit)
  return math.floor(mask / bit) % 2 == 1
end

local function is_int(v, lo, hi)
  return type(v) == "number" and v == v and v >= lo and v <= hi and math.floor(v) == v
end

-- Default unit filter: the prototype templates, a wire id (the host's ids,
-- TASK-487 r2), with a position.
function M.default_filter(e)
  return type(e) == "table" and M.TEMPLATES[e.template_name] == true
    and is_int(e.id, 1, M.ID_TOP)
    and type(e.pos) == "table"
end

--------------------------------------------------------------------------------
-- Quantizing
--------------------------------------------------------------------------------

local function finite(v)
  return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

local function q_pos(v)
  if not finite(v) then return 0 end
  local q = math.floor(v * M.Q_POS)
  local lim = M.POS_LIMIT * M.Q_POS
  if q > lim then q = lim elseif q < -lim then q = -lim end
  return q
end

local function q_hp(v)
  if not finite(v) or v <= 0 then return 0 end
  local q = math.floor(v * M.Q_HP)
  if q < 1 then q = 1 end   -- alive stays alive (hash: hp <= 0 is "dead")
  local lim = M.HP_LIMIT * M.Q_HP
  if q > lim then q = lim end
  return q
end

-- One unit's quantized state, read from a game entity.
function M.read_unit(e, tick_length)
  local tl = tick_length or M.TICK_LENGTH
  local s = e.render and e.render.sprites and e.render.sprites[1]
  local h = e.health
  local ats = 0
  if s and finite(s.ts) then ats = math.max(0, math.floor(s.ts / tl + 0.5)) end
  local anim = s and type(s.name) == "string" and s.name or ""
  if #anim > M.ANIM_MAX_LEN or not anim:match("^[%w_]*$") then anim = "" end
  local nav = type(e.nav_path) == "table" and e.nav_path or {}
  local function q_nav(v)
    if not finite(v) then return 0 end
    v = math.floor(v)
    if v < 0 then return 0 elseif v > M.NAV_LIMIT then return M.NAV_LIMIT end
    return v
  end
  return {
    pi = q_nav(nav.pi),
    spi = q_nav(nav.spi),
    ni = q_nav(nav.ni),
    x = q_pos(e.pos.x),
    y = q_pos(e.pos.y),
    anim = anim,
    ats = ats,
    flip = (s and s.flip_x) and 1 or 0,
    loop = (s and s.loop) and 1 or 0,
    hp = h and q_hp(h.hp) or 0,
    dead = (h and (h.dead or not finite(h.hp) or h.hp <= 0)) and 1 or 0,
  }
end

--------------------------------------------------------------------------------
-- Host
--------------------------------------------------------------------------------

local PART_HEADER_BYTES = 120  -- {"b":..,"bt":..,"g":[],"hi":..,"lo":..,"n":..,...} and slack

-- JSON size of one record, as protocol.encode writes it, plus its comma.
local function record_bytes(rec)
  local n = 2
  for _, v in ipairs(rec) do
    if type(v) == "string" then n = n + #v + 3 else n = n + #tostring(v) + 1 end
  end
  return n
end

local Host = {}
Host.__index = Host

-- Capture numbers go on across hosts (level entry makes a new one), so a
-- client that has not reset yet sees the new level as a later capture at an
-- earlier tick, and resets (receive_part), never as an old one.
local last_seq = 0

function M.new_host(opts)
  opts = opts or {}
  local h = setmetatable({
    filter = opts.filter or M.default_filter,
    tick_length = opts.tick_length or M.TICK_LENGTH,
    seq = last_seq,
    stats = {captures = 0, parts = 0, full = 0, records = 0, deferred = 0, acks = 0,
      bad_acks = 0},
  }, Host)
  h:restart()
  return h
end

-- A new epoch (game:restart, the tick going back): no baselines, no acks.
-- seq goes on, so a part of the old epoch is never taken for one of the new.
function Host:restart()
  self.ring = {}           -- seq -> {t = tick, states = {id -> state}}
  self.acks = {}           -- pid -> acked seq
  self.last_ht = nil
end

-- A client acked capture seq at tick t (lockstep checked the pid). Only a
-- capture still in the ring with that tick, and never going back. The same
-- ack again (no newer complete capture yet) is fine and changes nothing.
function Host:ack(pid, seq, t)
  local held = self.acks[pid]
  if held and seq == held and self.ring[seq] and self.ring[seq].t == t then return true end
  local r = self.ring[seq]
  if not r or r.t ~= t or (held and seq < held) then
    self.stats.bad_acks = self.stats.bad_acks + 1
    return false
  end
  self.acks[pid] = seq
  self.stats.acks = self.stats.acks + 1
  return true
end

-- The baseline: the oldest ack among the clients, if still in the ring.
local function baseline(h)
  local low
  for _, seq in pairs(h.acks) do
    if low == nil or seq < low then low = seq end
  end
  if low and h.ring[low] then return low end
  return nil
end

-- The delta record of one unit against its baseline state (nil: unchanged).
local function delta_record(id, st, old)
  local mask, rec = 0, {id, 0}
  for _, f in ipairs(FIELDS) do
    if old == nil or old[f.key] ~= st[f.key] then
      mask = mask + f.bit
      rec[#rec + 1] = st[f.key]
    end
  end
  if mask == 0 then return nil end
  rec[2] = mask
  return rec
end

-- One capture at host tick ht, as a list of parts (at least one).
function Host:capture_parts(store, ht)
  if self.last_ht and ht <= self.last_ht then self:restart() end
  self.last_ht = ht
  local now, ids = {}, {}
  for id, e in pairs(store.entities or {}) do
    if self.filter(e) and e.id == id then
      ids[#ids + 1] = id
      now[id] = M.read_unit(e, self.tick_length)
    end
  end
  last_seq = math.max(last_seq, self.seq) + 1
  self.seq = last_seq
  local bseq = baseline(self)
  local base = bseq and self.ring[bseq].states or {}
  for id in pairs(base) do
    if not now[id] then ids[#ids + 1] = id end   -- gone since the baseline
  end
  table.sort(ids)
  local parts = {}
  local cur = {lo = 1, u = {}, g = {}, bytes = PART_HEADER_BYTES}
  local covered_to = M.ID_TOP
  local entries = 0
  for i, id in ipairs(ids) do
    local rec = now[id] and delta_record(id, now[id], base[id]) or nil
    local size = rec and record_bytes(rec) or (not now[id] and #tostring(id) + 1) or nil
    if size then
      if cur.bytes + size > M.PART_MAX_BYTES or entries >= M.MAX_UNITS then
        if #parts + 1 >= M.MAX_PARTS or entries >= M.MAX_UNITS then
          -- no room: the rest are left out of this capture, whose frame is
          -- then never complete (never a baseline); they go in the next
          covered_to = id - 1
          self.stats.deferred = self.stats.deferred + (#ids - i + 1)
          break
        end
        cur.hi = id - 1
        parts[#parts + 1] = cur
        cur = {lo = id, u = {}, g = {}, bytes = PART_HEADER_BYTES}
      end
      cur.bytes = cur.bytes + size
      if rec then cur.u[#cur.u + 1] = rec else cur.g[#cur.g + 1] = id end
      entries = entries + 1
    end
  end
  cur.hi = covered_to
  if cur.hi >= cur.lo then parts[#parts + 1] = cur end
  local out = {}
  local bt = bseq and self.ring[bseq].t or 0
  for p, part in ipairs(parts) do
    out[p] = {s = self.seq, t = ht, b = bseq or 0, bt = bt, p = p, n = #parts,
      lo = part.lo, hi = part.hi, u = part.u, g = part.g}
    self.stats.records = self.stats.records + #part.u
  end
  self.ring[self.seq] = {t = ht, states = now}
  self.ring[self.seq - M.RING] = nil
  for pid, seq in pairs(self.acks) do
    if seq <= self.seq - M.RING then self.acks[pid] = nil end   -- too old to use
  end
  self.stats.captures = self.stats.captures + 1
  self.stats.parts = self.stats.parts + #out
  if not bseq then self.stats.full = self.stats.full + 1 end
  return out
end

--------------------------------------------------------------------------------
-- Client: part checks
--------------------------------------------------------------------------------

local function check_field(kind, v, ht)
  if kind == "pos" then
    local lim = M.POS_LIMIT * M.Q_POS
    return is_int(v, -lim, lim)
  elseif kind == "hp" then
    return is_int(v, 0, M.HP_LIMIT * M.Q_HP)
  elseif kind == "flag" then
    return v == 0 or v == 1
  elseif kind == "ats" then
    return is_int(v, 0, ht + M.ATS_AHEAD)
  elseif kind == "nav" then
    return is_int(v, 0, M.NAV_LIMIT)
  elseif kind == "anim" then
    return type(v) == "string" and #v <= M.ANIM_MAX_LEN and v:match("^[%w_]*$") ~= nil
  end
  return false
end

-- Returns nil when the part is good, else a short reason.
local function part_error(b)
  if type(b) ~= "table" then return "not a table" end
  if not is_int(b.s, 1, M.MAX_TICK) then return "seq" end
  if not is_int(b.t, 0, M.MAX_TICK) then return "tick" end
  if not is_int(b.b, 0, b.s - 1) then return "baseline" end
  if not is_int(b.bt, 0, b.t) then return "baseline tick" end
  if not is_int(b.n, 1, M.MAX_PARTS) or not is_int(b.p, 1, b.n) then return "part" end
  local top = M.ID_TOP
  if not is_int(b.lo, 1, top) or not is_int(b.hi, b.lo, top) then return "range" end
  if type(b.u) ~= "table" or #b.u > M.MAX_UNITS then return "records" end
  if type(b.g) ~= "table" or #b.g > M.MAX_UNITS then return "gone" end
  for _, id in ipairs(b.g) do
    if not is_int(id, b.lo, b.hi) then return "gone id" end
  end
  for _, rec in ipairs(b.u) do
    if type(rec) ~= "table" then return "record" end
    if not is_int(rec[1], b.lo, b.hi) then return "id" end
    local mask = rec[2]
    if not is_int(mask, 1, M.F_ALL) then return "mask" end
    local i = 3
    for _, f in ipairs(FIELDS) do
      if has_bit(mask, f.bit) then
        if not check_field(f.kind, rec[i], b.t) then return "field " .. f.key end
        i = i + 1
      end
    end
    if rec[i] ~= nil then return "extra fields" end
    if #rec ~= i - 1 then return "record length" end
  end
  return nil
end

M.part_error = part_error

--------------------------------------------------------------------------------
-- Client: frames
--------------------------------------------------------------------------------

local Client = {}
Client.__index = Client

function M.new_client(opts)
  opts = opts or {}
  local c = setmetatable({
    tick_length = opts.tick_length or M.TICK_LENGTH,
    stats = {parts = 0, frames = 0, complete = 0, bad = 0, stale = 0, dup = 0, no_base = 0,
      over_budget = 0, restarts = 0, tick_held = 0, tick_extrap = 0, tick_lerp = 0,
      tick_gone = 0},
    budget = M.BUDGET_BURST,
    budget_at = nil,
  }, Client)
  c:reset()
  return c
end

-- Level entry, restart or a new host epoch: forget everything.
function Client:reset()
  self.order = {}          -- frames in seq order (= tick order), oldest first
  self.by_seq = {}
  self.newest_seq, self.newest_t = nil, nil
  self.acked_seq, self.acked_t = nil, nil
  self.tick_cache = nil
end

-- The newest complete capture: what lockstep acks to the host (seq, tick).
function Client:ack_state()
  return self.acked_seq, self.acked_t
end

local function covers(fr, id)
  for _, r in ipairs(fr.ranges) do
    if id >= r[1] and id <= r[2] then return true end
  end
  return false
end

-- Its ranges are 1 .. ID_TOP without a gap.
local function full_cover(fr)
  local rs = {}
  for i, r in ipairs(fr.ranges) do rs[i] = r end
  table.sort(rs, function(a, b) return a[1] < b[1] end)
  local want = 1
  for _, r in ipairs(rs) do
    if r[1] ~= want then return false end
    want = r[2] + 1
  end
  return want == M.ID_TOP + 1
end

-- The frame of capture b.s, made in its place in seq order if new. nil if it
-- would be the oldest of a full window (dropped at once), or if its tick is
-- out of order with its neighbours' (a late part of an older epoch): frames
-- in seq order are in tick order, which the by-tick reads rely on.
local function frame_for(c, b)
  local fr = c.by_seq[b.s]
  if fr then return fr end
  if #c.order >= M.FRAME_CAP and b.s < c.order[1].s then return nil end
  local i = #c.order
  while i >= 1 and c.order[i].s > b.s do i = i - 1 end
  local before, after = c.order[i], c.order[i + 1]
  if (before and before.t >= b.t) or (after and after.t <= b.t) then return nil end
  fr = {s = b.s, t = b.t, b = b.b, n = b.n, got = 0, parts = {}, ranges = {}, units = {},
    count = 0}
  table.insert(c.order, i + 1, fr)
  c.by_seq[b.s] = fr
  c.stats.frames = c.stats.frames + 1
  if #c.order > M.FRAME_CAP then   -- one in, at most one out (64 entries)
    local old = table.remove(c.order, 1)
    c.by_seq[old.s] = nil
  end
  return fr
end

-- This part's units: the baseline's in [lo, hi], then its gone ids and
-- records. Unit states are never changed in place (S248-1). nil, reason when
-- a record names a unit the baseline doesn't have without every field.
local function part_units(b, base)
  local units = {}
  if base then
    for id, st in pairs(base.units) do
      if id >= b.lo and id <= b.hi then units[id] = st end
    end
  end
  for _, id in ipairs(b.g) do units[id] = nil end
  for _, rec in ipairs(b.u) do
    local id, mask = rec[1], rec[2]
    local prev = units[id]
    if not prev and mask ~= M.F_ALL then return nil end
    prev = prev or {}
    local st = {}
    for _, f in ipairs(FIELDS) do st[f.key] = prev[f.key] end
    local i = 3
    for _, f in ipairs(FIELDS) do
      if has_bit(mask, f.bit) then
        st[f.key] = rec[i]
        i = i + 1
      end
    end
    units[id] = st
  end
  return units
end

-- Whether part b may join its frame: same capture, a new part, no overlap.
local function part_fits(c, b)
  local fr = c.by_seq[b.s]
  if not fr then return "ok" end
  if fr.t ~= b.t or fr.b ~= b.b or fr.n ~= b.n then return "bad" end
  if fr.parts[b.p] then return "dup" end
  for _, r in ipairs(fr.ranges) do
    if b.lo <= r[2] and b.hi >= r[1] then return "bad" end
  end
  return "ok"
end

-- Take one part that arrived at time now (seconds, the budget's clock).
-- Returns "ok", "stale", "dropped", "bad" or "no_base".
function Client:receive_part(b, now)
  if not finite(now) then return "dropped" end   -- S248-2
  -- part budget on the client's own clock (S248-1): burst, then a steady rate
  if self.budget_at then
    local refill = (now - self.budget_at) * M.BUDGET_PER_S
    if refill > 0 then
      self.budget = math.min(M.BUDGET_BURST, self.budget + refill)
    end
  end
  self.budget_at = now
  if self.budget < 1 then
    self.stats.over_budget = self.stats.over_budget + 1
    return "dropped"
  end
  self.budget = self.budget - 1
  local err = part_error(b)
  if err then
    self.stats.bad = self.stats.bad + 1
    log.debug("bad part (%s)", err)
    return "bad"
  end
  if self.newest_seq and b.s > self.newest_seq and b.t <= self.newest_t then
    -- a later capture at an earlier tick: the host restarted the level
    self:reset()
    self.stats.restarts = self.stats.restarts + 1
  end
  local fits = part_fits(self, b)
  if fits ~= "ok" then
    if fits == "dup" then self.stats.dup = self.stats.dup + 1
    else self.stats.bad = self.stats.bad + 1 end
    return fits == "dup" and "stale" or "bad"
  end
  local base
  if b.b ~= 0 then
    base = self.by_seq[b.b]
    if not (base and base.complete and base.t == b.bt) then
      self.stats.no_base = self.stats.no_base + 1
      return "no_base"
    end
  end
  local units = part_units(b, base)
  if not units then
    self.stats.bad = self.stats.bad + 1
    return "bad"
  end
  local n = 0
  for _ in pairs(units) do n = n + 1 end
  local fr = frame_for(self, b)
  if not fr then
    self.stats.stale = self.stats.stale + 1
    return "stale"
  end
  if fr.count + n > M.MAX_UNITS then   -- the frame, not just this part, is capped
    self.stats.bad = self.stats.bad + 1
    return "bad"
  end
  for id, st in pairs(units) do fr.units[id] = st end
  fr.count = fr.count + n
  fr.parts[b.p] = true
  fr.ranges[#fr.ranges + 1] = {b.lo, b.hi}
  fr.got = fr.got + 1
  if fr.got == fr.n and full_cover(fr) then
    fr.complete = true
    self.stats.complete = self.stats.complete + 1
    if self.acked_seq == nil or fr.s > self.acked_seq then
      self.acked_seq, self.acked_t = fr.s, fr.t
    end
  end
  if self.newest_seq == nil or b.s > self.newest_seq then
    self.newest_seq, self.newest_t = b.s, b.t
  end
  self.stats.parts = self.stats.parts + 1
  self.tick_cache = nil
  return "ok"
end

--------------------------------------------------------------------------------
-- Client: by tick
--------------------------------------------------------------------------------
-- The client draws by its own tick: TASK-250's accumulator runs 60 steps per
-- real second, and the main_script slot of tick T writes the host's T state,
-- so units line up with tick-stamped events and the state hash sees the
-- host's numbers. Frames are keyed by host tick; a client at tick T shows the
-- host at tick T. Each unit takes the frames that hold its id range, so a
-- lost part costs only the units in it.

-- The newest frame is at most FRESH_TICKS behind tick T: units may be driven.
-- In ticks, not seconds, so a pause (no ticks on either side) costs nothing
-- and a host that stops sending hands the units back to their scripts. A
-- newest frame far ahead of T is not fresh either (S248-7): honest frames
-- lead the client by the transit plus the pacing band, under 1 s.
function Client:is_fresh_at(T)
  if not is_int(T, 0, M.MAX_TICK) or #self.order == 0 then return false end
  local newest = self.order[#self.order].t
  return newest >= T - M.FRESH_TICKS and newest <= T + M.FRESH_AHEAD_TICKS
end

-- Index of the first frame past tick T (frames 1 .. k - 1 are at or before T).
local function split_index(c, T)
  local tc = c.tick_cache
  if tc and tc.T == T then return tc.k end
  local k = #c.order + 1
  while k > 1 and c.order[k - 1].t > T do k = k - 1 end
  c.tick_cache = {T = T, k = k}
  return k
end

-- Frames a (<= T), b (> T) and p (before a) that hold id's range, each
-- within SCAN_FRAMES of where its scan starts: frames that never hold the
-- range (parts lost, or a host's one-id parts) can't make every unit walk
-- the whole window each tick (S253-2). Honest loss misses a range in 8
-- captures in a row (24 ticks) far less often than once a level.
local function unit_bracket(c, id, T)
  local k = split_index(c, T)
  local n = M.SCAN_FRAMES
  local a, ai, b, p
  for i = k - 1, math.max(1, k - n), -1 do
    if covers(c.order[i], id) then
      a, ai = c.order[i], i
      break
    end
  end
  for i = k, math.min(#c.order, k + n - 1) do
    if covers(c.order[i], id) then
      b = c.order[i]
      break
    end
  end
  for i = (ai or 1) - 1, math.max(1, (ai or 1) - n), -1 do
    if covers(c.order[i], id) then
      p = c.order[i]
      break
    end
  end
  return a, b, p
end

-- Extrapolated positions stay inside the wire bound (S248-8).
local function clamp_q(v)
  local lim = M.POS_LIMIT * M.Q_POS
  if v > lim then return lim elseif v < -lim then return -lim end
  return v
end

local function lerp_state(st, x, y)
  return {x = clamp_q(x) / M.Q_POS, y = clamp_q(y) / M.Q_POS, anim = st.anim, ats = st.ats,
    flip = st.flip == 1, hp = st.hp / M.Q_HP, dead = st.dead == 1,
    pi = st.pi, spi = st.spi, ni = st.ni, loop = st.loop == 1}
end

-- A spawn spot to lerp or extrapolate from: whole tick, finite, and not
-- (0, 0). A wave enemy is queued at (0, 0) and its insert script puts it on
-- its path node (all/scripts.lua:586), so a host spawn captured at queue time
-- says (0, 0); a lerp from there flew new goblins in from the corner, 600 px
-- on their first driven tick (batch 5, snaps= with max_step_px=617).
local function spawn_spot(spawn)
  if not (spawn and is_int(spawn.tick, 0, M.MAX_TICK) and finite(spawn.x)
      and finite(spawn.y)) or (spawn.x == 0 and spawn.y == 0) then
    return nil
  end
  return spawn
end

-- The state of unit id at client (= host) tick T, or nil when there is none.
-- spawn: {tick, x, y} of this side's copy at its insert; until the first
-- frame that holds the unit, it moves from there to that frame's state.
-- Without a usable spot (spawn_spot) the copy's script runs until then.
-- Second result: "lerp" or "extrap" with a state; with nil, "gone" (frame b
-- no longer holds the unit: the host's goal line, a tunnel, a removal) or
-- "held" (more than EXTRAP_TICKS past the newest frame, or nothing to
-- extrapolate from). For both the copy's own script takes over from its
-- last driven spot, so it never steps back or stands still (WARDEN-100).
function Client:unit_at_tick(id, T, spawn)
  if not is_int(T, 0, M.MAX_TICK) or #self.order == 0 then return nil end
  local a, b, p = unit_bracket(self, id, T)
  local sa = a and a.units[id]
  local sb = b and b.units[id]
  spawn = spawn_spot(spawn)
  if sa and sb then
    local w = (T - a.t) / (b.t - a.t)
    self.stats.tick_lerp = self.stats.tick_lerp + 1
    return lerp_state(sa, sa.x + (sb.x - sa.x) * w, sa.y + (sb.y - sa.y) * w), "lerp"
  end
  if sb and spawn and spawn.tick <= T and spawn.tick < b.t then
    -- spawned since frame a: from its insert spot to frame b
    local w = (T - spawn.tick) / (b.t - spawn.tick)
    local sx, sy = spawn.x * M.Q_POS, spawn.y * M.Q_POS
    self.stats.tick_lerp = self.stats.tick_lerp + 1
    local st = lerp_state(sb, sx + (sb.x - sx) * w, sy + (sb.y - sy) * w)
    st.anim, st.ats = nil, nil   -- keep the copy's own until the frame
    return st, "lerp"
  end
  if not sa then return nil end
  local ahead = T - a.t
  if ahead <= 0 then return lerp_state(sa, sa.x, sa.y), "lerp" end
  if b then
    self.stats.tick_gone = self.stats.tick_gone + 1
    return nil, "gone"
  end
  -- past the newest frame: on along the last motion, from the frame before
  -- or else from the copy's insert spot
  local sp = p and p.units[id]
  local px, py, pt
  if sp and a.t > p.t then
    px, py, pt = sp.x, sp.y, p.t
  elseif spawn and spawn.tick < a.t then
    px, py, pt = spawn.x * M.Q_POS, spawn.y * M.Q_POS, spawn.tick
  end
  if px and ahead <= M.EXTRAP_TICKS then
    local k = ahead / (a.t - pt)
    self.stats.tick_extrap = self.stats.tick_extrap + 1
    return lerp_state(sa, sa.x + (sa.x - px) * k, sa.y + (sa.y - py) * k), "extrap"
  end
  self.stats.tick_held = self.stats.tick_held + 1
  return nil, "held"
end

-- Where the host's unit lies dead near tick T: frame a (<= T) if it says
-- dead there, else frame b (the host died between the two; a dead unit stays
-- put). A lerp across that gap is not the host's spot, and a copy that dies
-- on it keeps the wrong cell for its whole death (TASK-248 batch 4: 1 px).
function Client:death_spot(id, T)
  if not is_int(T, 0, M.MAX_TICK) or #self.order == 0 then return nil end
  local a, b = unit_bracket(self, id, T)
  local s = a and a.units[id]
  if not (s and s.dead == 1) then
    s = b and b.units[id]
    if not (s and s.dead == 1) then return nil end
  end
  return clamp_q(s.x) / M.Q_POS, clamp_q(s.y) / M.Q_POS
end

return M
