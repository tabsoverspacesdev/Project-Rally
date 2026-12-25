-- mod/net/power_seal.lua: a boss's power seal hits every player (TASK-299).
--
-- The game (all-desktop/game_gui.lua:1588-1613, block_random_power): the KRO
-- drow queen and eb_spider emit "block-random-power"; the GUI picks one
-- power button of 1..3 that is enabled and in default/unlocked/ready
-- (table.random) and webs it with a PowerButtonBlock for `duration` seconds.
-- The pick is in the GUI, not the store, so on its own it webs the host's
-- buttons only and player 2 can still fire a sealed power.
-- Co-op (the owner's option A): the host rolls one slot as in solo and that
-- slot is sealed for every player (powers 1/2 are shared; slot 3 is each
-- player's own hero ultimate, so every ultimate is sealed).
--   Host: block_random_power is wrapped; the game's own pick runs (same
--     math.random draws as solo), the slot it webbed is found, recorded and
--     sent as {t = "seal", slot, d, st, k} (k = the host tick).
--   Client: the wrapper does nothing (its boss copy is muted anyway); the
--     host's event is held to tick k and then webs the same slot on this
--     side with the game's own PowerButtonBlock.
--   Both: `seals[slot]` = {k, ts0, d}: sealed from host tick k while
--     store.ts - ts0 <= d, the web's own clock and test (PowerButtonBlock:
--     update, GG:2525-2531, store.ts grows by each frame's dt). Ticks would
--     be a second clock: the game runs at most one tick a frame, so under
--     60 fps a tick end outlasts the web (WARDEN-158 item 2). The client's
--     web starts after the host's cast, so it ends after the host's refusal.
--     lockstep.host_drops_client_cmd asks refusal(): the host drops any
--     use_power_<slot> request, its own or a client's, while it lasts.
--     A restart (game:restart keeps the store, sends tick and ts back to 0)
--     clears the seals (combat_events' restart branch calls reset), and a
--     tick before k or a ts before ts0 is never sealed.
--   One block per button (S299-1): a seal on a button still webbed extends
--     that block's duration, it adds no second one.
-- Traps: PowerButton:set_mode (GG:2081) calls enable() for every mode, so a
-- cooldown end or the mod's own set_mode lifts the web early; a sealed
-- button's set_mode is wrapped (on that button) to disable it again while
-- its seal lasts. PowerButtonBlock:unblock (GG:2513) calls enable(false)
-- whatever the mode, and clicks test only _disabled (kui.lua:981), so the
-- block's unblock is wrapped (on that block) to disable a button that is in
-- "cooldown" or "locked", as set_mode would. A button that was aiming is set
-- back to default first as game_gui:deselect_powers does (GG:1370-1381), or
-- its map click would still fire.

local M = {}

local log = require("mod.logger").get("POWER_SEAL")

M.SLOTS = 3
M.MAX_DURATION_S = 60     -- the game's are 5, 8 and 15 s
M.MAX_HELD = 8            -- client: seal events waiting for their tick
M.STYLES = {drow_queen = true, eb_spider = true}   -- KRO power_button_block_styles
M.ELIGIBLE = {default = true, unlocked = true, ready = true}   -- GG:1594-1598
M.DISABLED_MODES = {cooldown = true, locked = true}   -- set_mode disables these (GG:2093-2097)
M.LOG_MAX = 20            -- seal info lines per level, then debug
M.REFUSE_LOG_MAX = 10     -- refusal info lines per level, then debug (S299-2)

M._seals = {}             -- slot -> {k = host tick, ts0 = store.ts at the web, d = s}
M._held = {}              -- client: events before their tick, host order
M._bare = {}              -- client: slot -> button sealed with no live block (no web art)
M._n = {sent = 0, applied = 0, extended = 0, refused = 0, late = 0, dropped = 0, none = 0}
M._log_n = 0
M._refuse_log_n = 0

local function game_gui()
  return package.loaded["game_gui"] or package.loaded["all-desktop.game_gui"]
end

local function whole(v)
  return type(v) == "number" and v == v and v == math.floor(v)
end

local function num(v)
  return type(v) == "number" and v == v
end

local function say(fmt, ...)
  M._log_n = M._log_n + 1
  local out = M._log_n <= M.LOG_MAX and log.info or log.debug
  out(fmt, ...)
end

-- True while `slot` is sealed on this side's store (tick and ts).
function M.sealed(slot, store)
  local s = M._seals[slot]
  if not s or type(store) ~= "table" then return false end
  local tick, ts = store.tick, store.ts
  if not num(tick) or not num(ts) then return false end
  if tick < s.k or ts < s.ts0 then return false end   -- before the cast (a restart)
  return not (ts - s.ts0 > s.d)   -- PowerButtonBlock:update's own test (GG:2526)
end

local function store_of_gui()
  local gg = game_gui()
  return gg and gg.game and gg.game.store
end

-- Keeps a sealed button disabled through set_mode (GG:2081 enables it).
local function guard_button(p)
  if type(p) ~= "table" or p._mp_seal_set_mode then return end
  local orig = p.set_mode
  if type(orig) ~= "function" then return end
  p._mp_seal_set_mode = orig
  p.set_mode = function(self, mode, ...)
    local r = orig(self, mode, ...)
    if self._mp_seal_slot and M.sealed(self._mp_seal_slot, store_of_gui())
        and type(self.disable) == "function" then
      self:disable(false)
    end
    return r
  end
end

-- A block's end leaves a cooling-down or locked button disabled (GG:2513).
local function own_block(p, pbb)
  p._mp_seal_pbb = pbb
  if type(pbb) ~= "table" or pbb._mp_seal_unblock then return end
  local orig = pbb.unblock
  if type(orig) ~= "function" then return end
  pbb._mp_seal_unblock = orig
  pbb.unblock = function(self, ...)
    local r = orig(self, ...)
    local b = self.power_button
    if type(b) == "table" and M.DISABLED_MODES[b.mode] and type(b.disable) == "function" then
      b:disable(false)
    end
    return r
  end
end

-- The live block on button p (start_ts set: not yet unblocked), or nil.
local function live_block(p)
  local b = p._mp_seal_pbb
  if type(b) == "table" and b.power_button == p and num(b.start_ts) then return b end
  return nil
end

-- The block the game's pick just added to p (its last PowerButtonBlock child).
local function new_block(p)
  local ch = type(p.children) == "table" and p.children or {}
  for i = #ch, 1, -1 do
    local c = ch[i]
    if type(c) == "table" and c.power_button == p and num(c.start_ts) then return c end
  end
  return nil
end

-- The seal record of `slot` from its block (or from ts and d with none).
local function record(slot, k, d, store, pbb)
  local old = M._seals[slot]
  local first = old and old.k <= k and M.sealed(slot, store) and old.k or k
  if pbb then
    M._seals[slot] = {k = first, ts0 = pbb.start_ts, d = pbb.duration}
  else
    local ts0, dd = store.ts, d
    if old and M.sealed(slot, store) then   -- keep the later end
      dd = math.max(d, old.d - (store.ts - old.ts0))
    end
    M._seals[slot] = {k = first, ts0 = ts0, d = dd}
  end
end

local function until_text(slot)
  local s = M._seals[slot]
  return s and string.format("%.2f", s.ts0 + s.d) or "?"
end

-- Host: the game's pick, then the slot it webbed goes to everyone.
local function host_block(orig, gg, duration, style)
  local before = {}
  for i = 1, M.SLOTS do
    local p = gg["power_" .. i]
    before[i] = p and p.is_disabled and p:is_disabled() or false
  end
  orig(gg, duration, style)
  local store = gg.game and gg.game.store
  if type(store) ~= "table" or not num(store.tick) or not num(store.ts) then return end
  local slot
  for i = 1, M.SLOTS do
    local p = gg["power_" .. i]
    if p and not before[i] and p.is_disabled and p:is_disabled() then
      slot = i
      break
    end
  end
  if not slot then
    M._n.none = M._n.none + 1   -- nothing eligible: nothing sealed (GG:1607)
    return
  end
  local d = tonumber(duration)
  if not d or d ~= d or d <= 0 then return end
  d = math.min(d, M.MAX_DURATION_S)
  local k = store.tick
  local p = gg["power_" .. slot]
  local pbb = new_block(p)
  if pbb and not (num(pbb.duration) and pbb.duration <= d) then pbb.duration = d end
  if pbb then own_block(p, pbb) end
  record(slot, k, d, store, pbb)
  p._mp_seal_slot = slot
  guard_button(p)
  local ce = package.loaded["mod.hooks.combat_events"]
  if type(ce) == "table" and type(ce.push_event) == "function" then
    ce.push_event({t = "seal", slot = slot, d = d,
      st = M.STYLES[style] and style or nil, k = k})
    M._n.sent = M._n.sent + 1
  end
  say("[POWER_SEAL] host sealed power %d for %.1f s at tick %d (until ts %s)", slot, d, k,
    until_text(slot))
end

-- Wraps game_gui.block_random_power once (both sides; the host's wrapper
-- runs the game's pick, the client's none).
function M.install()
  local gg = game_gui()
  if type(gg) ~= "table" or type(gg.block_random_power) ~= "function" then return false end
  if gg._mp_seal_original then return true end
  local orig = gg.block_random_power
  gg._mp_seal_original = orig
  gg.block_random_power = function(self, duration, style)
    local ce = package.loaded["mod.hooks.combat_events"]
    local mp = type(ce) == "table" and ce._mp_active
    if not mp then return orig(self, duration, style) end
    if not ce._is_host then return end   -- the host's seal comes as an event
    local ok, err = pcall(host_block, orig, self, duration, style)
    if not ok then log.error("[POWER_SEAL] host seal failed: %s", tostring(err):sub(1, 120)) end
  end
  return true
end

function M.uninstall()
  local gg = game_gui()
  if type(gg) == "table" and gg._mp_seal_original then
    gg.block_random_power = gg._mp_seal_original
    gg._mp_seal_original = nil
  end
end

-- Level entry (combat_events init) and restart (its game-start branch): no
-- seal carries over; the GUI is new.
function M.reset(ce, reason)
  if M._log_n + M._refuse_log_n > 0 or M._n.sent + M._n.applied > 0 then
    log.info("[POWER_SEAL] level end (%s): sent=%d applied=%d extended=%d refused=%d late=%d "
      .. "dropped=%d none=%d", tostring(reason), M._n.sent, M._n.applied, M._n.extended,
      M._n.refused, M._n.late, M._n.dropped, M._n.none)
  end
  M._seals, M._held, M._bare = {}, {}, {}
  M._n = {sent = 0, applied = 0, extended = 0, refused = 0, late = 0, dropped = 0, none = 0}
  M._log_n = 0
  M._refuse_log_n = 0
  pcall(M.install)
end

-- Host: the power command sealed right now, or nil. cmd_type use_power_N.
function M.refusal(cmd_type, store)
  if type(cmd_type) ~= "string" or type(store) ~= "table" then return nil end
  local slot = tonumber(cmd_type:match("^use_power_(%d)$"))
  if not slot or not M.sealed(slot, store) then return nil end
  M._n.refused = M._n.refused + 1
  M._refuse_log_n = M._refuse_log_n + 1
  local out = M._refuse_log_n <= M.REFUSE_LOG_MAX and log.info or log.debug
  out("[POWER_SEAL] host refused %s at tick %d (sealed until ts %s) #%d", cmd_type,
    store.tick, until_text(slot), M._n.refused)
  return slot
end

-- Client: a seal event's fields (no ids, a listed style or none).
function M.event_ok(ce, ev)
  return whole(ev.slot) and ev.slot >= 1 and ev.slot <= M.SLOTS
    and type(ev.d) == "number" and ev.d == ev.d and ev.d > 0 and ev.d <= M.MAX_DURATION_S
    and (ev.st == nil or M.STYLES[ev.st] == true)
    and whole(ev.k) and ev.k >= 0
end

-- Client: web this side's button of that slot (the game's own block), or
-- extend the block it already has. Returns the block, or nil with none
-- (nil, "stale" when nothing was touched).
local function web(ev, store)
  -- A seal arriving in a level-load gap carries the old store: its ts would
  -- stretch the new GUI's web (S299-5). The new GUI's buttons are left alone.
  if store_of_gui() ~= store then return nil, "stale" end
  local gg = game_gui()
  local p = type(gg) == "table" and gg["power_" .. ev.slot] or nil
  if type(p) ~= "table" then return nil end
  p._mp_seal_slot = ev.slot
  guard_button(p)
  if p.mode == "selected" and type(p.set_mode) == "function" then
    -- stop aiming as game_gui:deselect_powers does (GG:1376-1378)
    if type(gg.set_mode) == "function" then pcall(gg.set_mode, gg) end
    pcall(p.set_mode, p, "default")
  end
  local live = live_block(p)
  if live then
    local need = (store.ts - live.start_ts) + ev.d
    if not (num(live.duration) and live.duration >= need) then live.duration = need end
    if type(p.disable) == "function" then p:disable(false) end
    M._n.extended = M._n.extended + 1
    return live
  end
  -- The web's styles are game_gui's own local `data` (GG:60, read at
  -- GG:2495), not a global: the game's constructor finds them itself, and
  -- fails in a game that has none.
  local PBB = rawget(_G, "PowerButtonBlock")
  if type(PBB) == "table" and type(PBB.new) == "function" and type(p.add_child) == "function" then
    local ok, pbb = pcall(PBB.new, PBB, p, ev.d, ev.st or "drow_queen")
    if ok and type(pbb) == "table" then
      p:add_child(pbb)
      own_block(p, pbb)
      pbb:block()
      if num(pbb.start_ts) then return pbb end
      return nil
    end
  end
  if type(p.disable) == "function" then
    p:disable(false)   -- no web art in this game: the seal still holds
  end
  return nil
end

-- Client: a button sealed with no live block has nothing to enable it when
-- the seal ends (only PowerButtonBlock:update does, GG:2525-2531), so it is
-- remembered and released by client_after_health (WARDEN-263).
local function keep_bare(slot)
  local gg = game_gui()
  local p = type(gg) == "table" and gg["power_" .. slot] or nil
  if type(p) == "table" then M._bare[slot] = p end
end

-- Client, each tick: a bare-sealed button whose seal has ended is enabled,
-- as a block's unblock would, unless its mode keeps it disabled (GG:2093-2097).
local function release_bare(store)
  for slot, p in pairs(M._bare) do
    if not M.sealed(slot, store) then
      M._bare[slot] = nil
      if not M.DISABLED_MODES[p.mode] and type(p.enable) == "function" then p:enable(false) end
    end
  end
end

local function apply_now(ev, store)
  M._n.applied = M._n.applied + 1
  local ok, pbb, why = pcall(web, ev, store)
  if not ok then
    log.error("[POWER_SEAL] client web failed: %s", tostring(pbb):sub(1, 120))
    pbb = nil
  end
  if num(store.ts) then record(ev.slot, ev.k, ev.d, store, pbb) end
  if pbb then M._bare[ev.slot] = nil elseif why ~= "stale" then keep_bare(ev.slot) end
  say("[POWER_SEAL] client sealed power %d for %.1f s at tick %d (host tick %d, until ts %s,"
    .. " web %s)", ev.slot, ev.d, store.tick, ev.k, until_text(ev.slot),
    pbb and "yes" or (why == "stale" and "stale" or "no"))
end

-- Client: a seal event from a batch (event_ok has checked it).
function M.apply(ce, ev, store)
  if type(store) ~= "table" or type(store.tick) ~= "number" then return end
  local k = ev.k
  if type(ce.k_in_window) == "function" and not ce.k_in_window(k, store.tick) then
    k = store.tick
  end
  local h = {slot = ev.slot, d = ev.d, st = ev.st, k = k}
  if k <= store.tick then
    if k < store.tick then M._n.late = M._n.late + 1 end
    apply_now(h, store)
  elseif #M._held >= M.MAX_HELD then
    M._n.dropped = M._n.dropped + 1
  else
    M._held[#M._held + 1] = h
  end
end

-- Client, each tick (after the health pass): seals due now.
function M.client_after_health(ce, store)
  if type(store) ~= "table" or type(store.tick) ~= "number" then return end
  if next(M._bare) ~= nil then release_bare(store) end
  if #M._held == 0 then return end
  local keep = {}
  for _, h in ipairs(M._held) do
    if h.k <= store.tick then apply_now(h, store) else keep[#keep + 1] = h end
  end
  M._held = keep
end

return M
