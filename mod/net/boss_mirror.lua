-- net/boss_mirror.lua - Frontiers boss visuals on the client (TASK-275)
--
-- The host's stamped events drive the copy's own script; the copy does no
-- combat of its own. Logic only: combat_events carries the events (`bmr`,
-- its push_event, event_ok and apply_events) and calls the per-tick parts;
-- host_authority calls the insert parts. State lives on the combat_events
-- module (ce._bm), so each side keeps its own.
--
-- KRF L15 Umbra (2026 kr2/game_scripts.lua, "GS", eb_umbra.update :8927):
--   Teleports (GS:9466-9525). The copy's teleport (attacks.list[2]) is off
--   (combat_events.HOST_ONLY_ATTACKS). The host sends `tp` at the tick its
--   teleport starts (sprite 1 starts "teleport_out", GS:9476) and `tpn`, the
--   node it took (0 home, 1-3 nodes_battlefield), at the tick it took it
--   (GS:9483-9507). The client sets the copy's at.cooldown to -1 from tp's
--   tick until the copy starts its own teleport (its update_cooldowns mutes
--   it again, GS:9520). A side jump picks math.random(2, 3) (GS:9487), so the
--   host's node goes into the copy's nodes_battlefield[2] and [3] before the
--   copy picks, or onto the copy (nav_path, pos) when it picked first. Home
--   and the centre are the same pick on both sides (GS:9482-9505).
--   Pieces (GS:9367-9420, :9066-9180). The copy's explode makes its pieces
--   and their flying bombs; the bombs are blocked here, so the copy waited
--   for good for pieces that never went in (TASK-272 Log). host_authority
--   now keeps each blocked bomb's payload and makes it the entity of the
--   host's next piece copy (take_payload), so the copy's own `pieces` list
--   holds the copies the host's die events kill: it regroups and re-forms
--   as the host's does (one piece is as good as another: each is
--   hp_per_piece, GS:8946).
--   Regroup (GS:9089-9156): the copy waits until each piece in its list is
--   within 4 nodes of its path end. A piece copy walks on its own, so it can
--   get there after the host's; the host's die for its recovered piece then
--   met a copy still on its way and killed it, and the copy waited for good
--   (WARDEN-127). A host die for a piece the copy called back (call_back,
--   not recovered) now moves it next to its path end instead (piece_jumped),
--   and a called-back piece of the copy's list that is not in the store (a
--   payload no host piece took, or a copy already removed) is moved there
--   too (payload_unused, piece_gone); the copy's next pass recovers them.
--   HP stays the host's.
--   Break (WARDEN-127 round 4): the copy's own wait ends on its own piece
--   count, on a piece copy reaching 4 nodes from the goal or on its 30 s
--   cooldown (GS:9068-9085), and its piece copies walk on their own, so it
--   broke on other ticks than the host's and its count drifted (it died
--   97 s early, or never). The host now stamps its break: `cb` with its
--   Umbra, k = the tick its pieces were called back (or its cooldown ran
--   out) and the host ids of the pieces it called back, with those it
--   recovers on that same tick. Until then the
--   copy keeps waiting: its ap.ts follows the clock (no cooldown break) and
--   a piece copy near the arrival node stops two nodes short (no arrival
--   break). At cb, a piece of the copy's explode the host did not
--   call back is put down (the health system's death writes, so the
--   copy's last wait pass counts it, as the host's did, and the game
--   removes it), and ap.ts is set so that wait ends:
--   the copy calls its pieces back on the host's tick. A copy that breaks
--   on its own count first (the same deaths as the host's) is left to it;
--   with no cb after its cooldown and CB_WAIT_MAX_TICKS it breaks alone.
--   If the copy leaves mid-wait, the pieces it stopped walk again.
-- target_sync's main_script wrapper (_mp_current_script_entity) tells the
-- copy's own tower blocks from the host's; without it a tentacle copy would
-- block towers itself (inc and dec in pairs).
-- KRF L18 Leviathan (GS:10101-10129, leviathan_tentacle :10154-10194):
--   Each tentacle the host's leviathan queues is sent as `tnt` (pos, flip,
--   its leviathan), and the client queues a copy at the end of the host's
--   tick, so it goes in on the same tick. The copy runs the game's script;
--   its own tower blocks (SU.tower_block_inc/dec) are off here, and the
--   host's come as `tb` (tentacle, holder, +1/-1) and apply on this side's
--   tower at the end of the host's tick, after the copy's own scan of that
--   tick. The host's leviathan interrupts its tentacles when it dies
--   (GS:10086-10090): each interrupt is sent as `ti` and set on the copy at
--   the end of the host's tick; a copy whose leviathan copy left the store
--   stops too. The leviathan copy still stands through the host's
--   tentacles with the est hold/go (combat_events, TASK-272).
-- KRF L15 Umbra's guy (`gd`): the level queues Umbra 4.4 s after its guy
--   reads "death-started" (kr2 level15.lua:351-366). Only the top of the
--   guy's loop turns "death" into "death-started" (GSC:9771-9772), so a
--   4 s taunt (:9790-9821) or an attack (:9824-9867) holds it there, and
--   the client's guy taunts at other times (its U.find_random_target is
--   nil, so it never attacks; its lives come on arrival): its level ran up
--   to 4 s late (batch 10 run 4: 157 ticks). The host sends its guy's
--   "death-started" (k = its tick + 1). At the end of tick k - 1, once this
--   side's level has set "death", the client's guy reads "death-started",
--   so the level goes on at the host's tick; at the end of the next tick
--   it reads "death" again, so the guy still plays its death when its loop
--   gets back to the top (visual only, up to its taunt late).
--
-- Receipt (client): a whole k in the trust window (else due now), at most
-- MAX_HELD held in host order (a new one when full is dropped), each
-- applied at the end of the health pass of k - 1 (tnt and tb: k = the
-- host's tick + 1). A held tpn waits for its copy to start, at most
-- WAIT_MAX_TICKS. A tick going back clears it all.

local M = {}

local log = require("mod.logger").get("BOSS_MIRROR")

M.GAME = "kr2"
M.TP_BOSSES = { eb_umbra = { at = 2, out = "teleport_out", ap = 5 } }   -- attacks.list index
M.TENTACLE = "leviathan_tentacle"
M.TENTACLE_MAKERS = { eb_leviathan = true }
-- Payload template -> its flying bomb and the boss that throws it (GS:9383-9412).
M.ADOPT = { enemy_umbra_piece = { bomb = "enemy_umbra_piece_flying", maker = "eb_umbra" } }
M.VERBS = { tp = true, tpn = true, tnt = true, tb = true, ti = true, cb = true, gd = true }
M.GUY = "umbra_guy"            -- store.level.guy (kr2 level15.lua:309-314)
M.GUY_ASKED = "death"          -- set by the level (level15.lua:351)
M.GUY_STARTED = "death-started"   -- set by the guy's loop top (GSC:9772)
M.MAX_HELD = 32
M.MAX_TRACKED = 4             -- host: teleporting bosses followed
M.TRACK_UNSEEN_TICKS = 600    -- host: one never in the store after this is dropped
M.MAX_PAYLOADS = 16           -- client: an explode makes at most 10 (max_pieces, GS:8939)
M.MAX_PIECES = 32             -- client: the copy's pieces followed for the regroup
M.MAX_CB_IDS = 16             -- cb: pieces called back (max_pieces 10, GS:8939)
M.ARRIVAL_NODE = 4            -- piece_arrival_node (GS:8945)
M.CB_WAIT_MAX_TICKS = 600     -- client: past its own cooldown, a copy with no cb breaks
M.PAYLOAD_MAX_TICKS = 600     -- client: a payload no host piece took in 10 s goes
M.WAIT_MAX_TICKS = 1800       -- client: a due tp/tpn whose copy never gets there goes
M.MAX_TENTACLES = 32          -- client: tentacle copies live at once
M.MAX_BLOCKS = 32             -- client: tower blocks held for tentacles
M.BLOCK_MAX_TICKS = 1800      -- client: a block with no tb off goes (a hold is 8 s, GS:10180)
M.MAX_NODE = 3                -- nodes_battlefield (GT eb_umbra attacks.list[2])
M.COORD_MAX = 4096
-- A host id (TASK-490): an honest host passes 99999 in long levels; every
-- client lookup by one needs a _host_spawned copy (tp_copy).
M.MAX_HOST_ID = 2147483647
M.MAX_TICK = 100000000
M.LOG_MAX = 24                -- info lines per level entry, then debug

local function game_on()
  return rawget(_G, "KR_GAME") == M.GAME
end

local function whole(v, lo, hi)
  return type(v) == "number" and v == math.floor(v) and v >= lo and v <= hi
end

local function new_state()
  return {held = {}, tracked = {}, payloads = {}, pieces = {}, tentacles = {}, blocks = {},
    nblocks = 0, hpieces = {}, pwait = nil,
    host_tentacles = {},
    copies = {}, last_tick = nil, log_n = 0, n = {}}
end

local function state(ce)
  local s = ce._bm
  if type(s) ~= "table" then
    s = new_state()
    ce._bm = s
  end
  return s
end

local function count(s, key, by)
  s.n[key] = (s.n[key] or 0) + (by or 1)
end

local function say(s, fmt, ...)
  s.log_n = s.log_n + 1
  local out = s.log_n <= M.LOG_MAX and log.info or log.debug
  out(fmt, ...)
end

local function sprite1(e)
  local r = type(e) == "table" and e.render
  local sp = type(r) == "table" and r.sprites
  return type(sp) == "table" and sp[1] or nil
end

local function attack(e, i)
  local a = type(e.attacks) == "table" and e.attacks.list
  return type(a) == "table" and a[i] or nil
end

-- The node index of b's nav_path: 0 home, 1..MAX_NODE nodes_battlefield.
local function node_index(b, at)
  local nav = b.nav_path
  if nav ~= nil and nav == b.home_node then return 0 end
  local nodes = type(at) == "table" and at.nodes_battlefield or nil
  if type(nodes) ~= "table" then return nil end
  for i = 1, M.MAX_NODE do
    if nodes[i] ~= nil and nodes[i] == nav then return i end
  end
  return nil
end

--------------------------------------------------------------------------------
-- Level entry and totals
--------------------------------------------------------------------------------

function M.log_total(ce, reason)
  local s = ce._bm
  if type(s) ~= "table" or s.logged then return end
  local keys = {}
  for k in pairs(s.n) do keys[#keys + 1] = k end
  if #keys == 0 then return end
  table.sort(keys)
  local parts = {}
  for _, k in ipairs(keys) do parts[#parts + 1] = k .. "=" .. s.n[k] end
  s.logged = true
  log.info("[BOSS_MIRROR] %s level end (%s): %s", ce._is_host and "host" or "client",
    tostring(reason), table.concat(parts, " "))
end

-- Client: every tower block held for a host tentacle is released (S275b-1).
-- Each release is its own pcall, so one bad entry leaves the rest released.
function M.release_blocks(ce)
  local s = ce._bm
  if type(s) ~= "table" or type(s.blocks) ~= "table" then return 0 end
  local SU = package.loaded["script_utils"] or package.loaded["all.script_utils"]
  local dec = type(SU) == "table" and SU._mp_bm_orig_dec or nil
  local n = 0
  for hid, b in pairs(s.blocks) do
    s.blocks[hid] = nil
    if dec and type(b) == "table" and pcall(dec, b.t) then n = n + 1 end
  end
  s.nblocks = 0
  return n
end

-- Level entry, this side's restart (WARDEN-127) and reset: the totals line,
-- the blocks released, a new state.
function M.reset(ce, reason)
  M.log_total(ce, reason)
  pcall(M.release_blocks, ce)
  ce._bm = new_state()
end

-- Both sides, after a throw in this module: its blocks are released and
-- the state starts again, with the level's info line count kept.
function M.drop_state(ce)
  local s = ce._bm
  local log_n = type(s) == "table" and s.log_n or 0
  pcall(M.release_blocks, ce)
  if type(s) == "table" then pcall(M.free_held, s) end
  ce._bm = new_state()
  ce._bm.log_n = log_n
  count(ce._bm, "state_dropped")
end

--------------------------------------------------------------------------------
-- Host
--------------------------------------------------------------------------------

-- Host, from host_authority as it captures a host enemy spawn.
function M.note_host_enemy(ce, e, store)
  if not ce._is_host or not game_on() or type(e) ~= "table" then return end
  if M.ADOPT[e.template_name] then   -- a piece: its call back is the break (cb)
    local hp = state(ce).hpieces
    if #hp >= M.MAX_PIECES then table.remove(hp, 1) end
    hp[#hp + 1] = e
    return
  end
  if not M.TP_BOSSES[e.template_name] then return end
  local t = state(ce).tracked
  if #t >= M.MAX_TRACKED then table.remove(t, 1) end
  t[#t + 1] = {e = e, at = store and store.tick or 0}
end

local function host_teleport(ce, s, b, store)
  local spec = M.TP_BOSSES[b.template_name]
  local s1 = sprite1(b)
  local name = s1 and s1.name
  if name == spec.out and b._mp_bm_anim ~= spec.out then
    ce.push_event({t = "bmr", s = "tp", eid = b.id, k = store.tick})
    b._mp_bm_tp, b._mp_bm_from = true, b.nav_path
    count(s, "tp_sent")
    say(s, "[BOSS_MIRROR] host sent tp for id=%d %s k=%d", b.id, b.template_name, store.tick)
  end
  b._mp_bm_anim = name
  if b._mp_bm_tp and b.nav_path ~= b._mp_bm_from then
    b._mp_bm_tp = false
    local n = node_index(b, attack(b, spec.at))
    if n ~= nil then
      ce.push_event({t = "bmr", s = "tpn", eid = b.id, n = n, k = store.tick})
      count(s, "tpn_sent")
      say(s, "[BOSS_MIRROR] host sent tpn %d for id=%d k=%d", n, b.id, store.tick)
    else
      count(s, "tpn_unknown")
    end
  end
end

-- Host: the boss's break, once per explode (an explode sets ap.ts,
-- GS:9371): the first tick its pieces are called back (GS:9089-9111), or
-- its cooldown ran out with none left (GS:9068). Sent as cb with the host
-- ids of the pieces it called back.
local function host_break(ce, s, b, store)
  local ap = attack(b, M.TP_BOSSES[b.template_name].ap)
  if type(ap) ~= "table" or type(ap.ts) ~= "number" then return end
  if ap.ts ~= b._mp_bm_apts then
    if b._mp_bm_apts ~= nil then b._mp_bm_cbwait = true end
    b._mp_bm_apts = ap.ts
  end
  if not b._mp_bm_cbwait then return end
  local ids, keep = {}, {}
  for _, p in ipairs(s.hpieces) do
    if p.call_back == true and not p._mp_bm_cb
        and store.entities[p.id] == p and #ids < M.MAX_CB_IDS then
      ids[#ids + 1] = p.id
    end
    if store.entities[p.id] == p or not p._mp_bm_seen then keep[#keep + 1] = p end
    if store.entities[p.id] == p then p._mp_bm_seen = true end
  end
  s.hpieces = keep
  local cd = type(ap.cooldown) == "number" and ap.cooldown or math.huge
  if #ids == 0 and store.tick_ts - ap.ts < cd then return end
  for _, p in ipairs(s.hpieces) do
    if p.call_back == true then p._mp_bm_cb = true end
  end
  b._mp_bm_cbwait = false
  ce.push_event({t = "bmr", s = "cb", eid = b.id, ids = ids, k = store.tick})
  count(s, "cb_sent")
  say(s, "[BOSS_MIRROR] host sent cb for id=%d with %d pieces k=%d", b.id, #ids, store.tick)
end

-- Host: a tentacle its leviathan interrupted goes as ti (GS:10089).
local function host_interrupts(ce, s, store)
  local list = s.host_tentacles
  for i = #list, 1, -1 do
    local e = list[i]
    if e.interrupt and not e._mp_bm_ti then
      e._mp_bm_ti = true
      ce.push_event({t = "bmr", s = "ti", hid = e.id, k = store.tick + 1})
      count(s, "ti_sent")
    end
    if e._mp_bm_ti or (store.entities[e.id] ~= e and store.tick > e._mp_bm_tick + 2) then
      table.remove(list, i)
    end
  end
end

-- Both sides: the level's Umbra guy (kr2 level15.lua:314), or nil.
local function level_guy(store)
  local lv = store.level
  local g = type(lv) == "table" and lv.guy or nil
  if type(g) == "table" and g.template_name == M.GUY then return g end
  return nil
end

-- Host, at the end of each health pass.
function M.host_after_health(ce, store)
  if not ce._is_host or not game_on() or type(store) ~= "table"
      or type(store.tick) ~= "number" then
    return
  end
  local s = state(ce)
  local g = level_guy(store)
  if g and g.phase == M.GUY_STARTED and not g._mp_bm_gd then   -- set in this tick's pass
    g._mp_bm_gd = true
    ce.push_event({t = "bmr", s = "gd", k = store.tick + 1})
    count(s, "gd_sent")
    say(s, "[BOSS_MIRROR] host sent its guy's %s k=%d", M.GUY_STARTED, store.tick + 1)
  end
  if #s.host_tentacles > 0 then host_interrupts(ce, s, store) end
  local t = s.tracked
  for i = #t, 1, -1 do
    local r = t[i]
    local b = r.e
    if store.entities[b.id] == b then
      r.seen = true
      host_teleport(ce, s, b, store)
      host_break(ce, s, b, store)
    elseif r.seen or store.tick - r.at > M.TRACK_UNSEEN_TICKS or store.tick < r.at then
      table.remove(t, i)
    end
  end
end

-- Host, from host_authority's insert filter: a tentacle a leviathan's
-- script queues (LU.queue_insert, GS:10111) is sent as tnt.
function M.capture_insert(ce, e, store)
  if not ce._is_host or not game_on() or type(e) ~= "table" or e.template_name ~= M.TENTACLE
      or type(store) ~= "table" or type(store.tick) ~= "number" then
    return
  end
  local maker = rawget(_G, "_mp_current_script_entity")
  local pos = e.pos
  if type(maker) ~= "table" or not M.TENTACLE_MAKERS[maker.template_name]
      or type(pos) ~= "table" or type(pos.x) ~= "number" or type(pos.y) ~= "number" then
    return
  end
  local s = state(ce)
  ce.push_event({t = "bmr", s = "tnt", hid = e.id, eid = maker.id, x = math.floor(pos.x),
    y = math.floor(pos.y), f = e.flip == true or nil, k = store.tick + 1})
  count(s, "tnt_sent")
  local list = s.host_tentacles
  if #list >= M.MAX_TENTACLES then table.remove(list, 1) end
  e._mp_bm_tick = store.tick
  list[#list + 1] = e
end

--------------------------------------------------------------------------------
-- Tower blocks (both sides): SU.tower_block_inc / dec
--------------------------------------------------------------------------------

local function tower_of(store, h)
  for _, e in pairs(store.entities) do
    if type(e.tower) == "table" and not e.tower_holder and e.tower.holder_id == h
        and not e.pending_removal then
      return e
    end
  end
  return nil
end

local function on_block(SU, t, d, remove_all)
  local orig = d > 0 and SU._mp_bm_orig_inc or SU._mp_bm_orig_dec
  local caller = rawget(_G, "_mp_current_script_entity")
  local ce = package.loaded["mod.hooks.combat_events"]
  if type(caller) ~= "table" or caller.template_name ~= M.TENTACLE or type(ce) ~= "table"
      or not game_on() then
    return orig(t, remove_all)
  end
  local s = state(ce)
  if not ce._is_host then
    if caller._mp_bm_copy then   -- the host's block comes as tb
      count(s, "own_block_off")
      return
    end
    return orig(t, remove_all)
  end
  orig(t, remove_all)
  local store = ce._lockstep and ce._lockstep.store
  local h = type(t) == "table" and type(t.tower) == "table" and t.tower.holder_id or nil
  if type(store) == "table" and type(store.tick) == "number" and ce.holder_ok(h) then
    ce.push_event({t = "bmr", s = "tb", hid = caller.id, h = h, d = d, k = store.tick + 1})
    count(s, d > 0 and "tb_sent_on" or "tb_sent_off")
  end
end

-- Both sides, once: wrap the script_utils table the game's scripts call
-- through. The originals stay on it (reset_hooks never loses them).
function M.install(SU)
  if type(SU) ~= "table" or type(SU.tower_block_inc) ~= "function"
      or type(SU.tower_block_dec) ~= "function" or SU._mp_bm_orig_inc then
    return false
  end
  SU._mp_bm_orig_inc, SU._mp_bm_orig_dec = SU.tower_block_inc, SU.tower_block_dec
  SU.tower_block_inc = function(t) return on_block(SU, t, 1) end
  SU.tower_block_dec = function(t, remove_all) return on_block(SU, t, -1, remove_all) end
  return true
end

--------------------------------------------------------------------------------
-- Client: payload adoption (host_authority)
--------------------------------------------------------------------------------

-- Client, from host_authority as it blocks a local bullet: a listed bomb
-- the boss copy's script throws keeps its payload.
function M.note_payload(ce, bullet, store)
  if ce._is_host or not game_on() or type(bullet) ~= "table" or type(bullet.bullet) ~= "table" then
    return
  end
  local p = bullet.bullet.hit_payload
  local spec = type(p) == "table" and M.ADOPT[p.template_name] or nil
  local maker = rawget(_G, "_mp_current_script_entity")
  if not spec or bullet.template_name ~= spec.bomb or type(maker) ~= "table"
      or maker.template_name ~= spec.maker or not maker._host_spawned then
    return
  end
  local s = state(ce)
  local list = s.payloads
  if #list >= M.MAX_PAYLOADS then
    table.remove(list, 1)
    count(s, "payload_dropped")
  end
  list[#list + 1] = {p = p, tick = type(store) == "table" and store.tick or 0}
  count(s, "payload_kept")
  local pieces = s.pieces   -- the copy's own list holds it (GS:9408)
  if #pieces >= M.MAX_PIECES then table.remove(pieces, 1) end
  pieces[#pieces + 1] = p
  -- Its explode throws them all in one tick (GS:9383-9412): one wait for cb.
  local now = type(store) == "table" and store.tick or 0
  local w = s.pwait
  if w == nil or w.c ~= maker or w.tick ~= now then
    local ap = attack(maker, M.TP_BOSSES[maker.template_name].ap)
    w = {c = maker, tick = now, ts = type(ap) == "table" and ap.ts or nil, list = {}}
    s.pwait = w
    count(s, "cb_wait")
  end
  if #w.list < M.MAX_CB_IDS then w.list[#w.list + 1] = p end
end

-- Client: a piece moved next to its path end, where the copy's regroup
-- recovers it (GS:9124: within piece_arrival_node 4 of the goal). One node
-- short of the end, so the goal line never takes it.
local function piece_to_end(p)
  local nav = p.nav_path
  local P = package.loaded["path_db"]
  if type(nav) ~= "table" or type(P) ~= "table" or type(nav.ni) ~= "number" then return false end
  local ok, last = pcall(P.get_end_node, P, nav.pi)
  if not ok or type(last) ~= "number" then return false end
  if nav.ni < last - 1 then nav.ni = last - 1 end
  return true
end

-- Client, from combat_events as a host die meets a live piece copy: true
-- when the copy called it back and it was moved instead of killed.
function M.piece_die(ce, e, store)
  if ce._is_host or not game_on() or type(e) ~= "table" or not M.ADOPT[e.template_name]
      or e.call_back ~= true or e.recovered then
    return false
  end
  if not piece_to_end(e) then return false end
  count(state(ce), "piece_jumped")
  return true
end

-- Client, each tick: a called-back piece of the copy's list that is not in
-- the store never walks; move it so the copy's regroup ends.
local function unused_pieces(s, store)
  local keep = {}
  for i = 1, #s.pieces do
    local p = s.pieces[i]
    if not p.recovered then
      if p.call_back == true and store.entities[p.id] ~= p then
        if piece_to_end(p) then   -- done with it either way
          count(s, p._mp_bm_adopted and "piece_gone" or "payload_unused")
        end
      else
        keep[#keep + 1] = p
      end
    end
  end
  s.pieces = keep
end

-- Client, from host_authority's insert_spawns: the entity for a host copy of
-- template tn, a kept payload when there is one, else nil.
function M.take_payload(ce, tn, store)
  if ce._is_host or not game_on() or not M.ADOPT[tn] then return nil end
  local s = state(ce)
  local list = s.payloads
  local now = type(store) == "table" and store.tick or 0
  local got, used = nil, 0
  for i = 1, #list do   -- the oldest kept payload in time; older ones go
    local r = list[i]
    used = i
    if r.p.template_name == tn and now >= r.tick and now - r.tick <= M.PAYLOAD_MAX_TICKS then
      got = r.p
      break
    end
    count(s, "payload_stale")
  end
  if used > 0 then
    local rest = {}
    for i = used + 1, #list do rest[#rest + 1] = list[i] end
    s.payloads = rest
  end
  count(s, got and "payload_adopted" or "payload_none")
  if got then got._mp_bm_adopted = true end
  return got
end

--------------------------------------------------------------------------------
-- Client: events
--------------------------------------------------------------------------------

function M.event_ok(ce, ev)
  local s = ev.s
  if not M.VERBS[s] or not (ev.k == nil or whole(ev.k, 0, M.MAX_TICK)) then return false end
  local id_ok = whole(ev.eid, 1, M.MAX_HOST_ID)
  if s == "tp" then
    return id_ok and ev.n == nil and ev.hid == nil
  elseif s == "tpn" then
    return id_ok and whole(ev.n, 0, M.MAX_NODE) and ev.hid == nil
  elseif s == "tnt" then
    return id_ok and whole(ev.hid, 1, M.MAX_HOST_ID) and whole(ev.x, -M.COORD_MAX, M.COORD_MAX)
      and whole(ev.y, -M.COORD_MAX, M.COORD_MAX) and (ev.f == nil or ev.f == true)
  end
  if s == "ti" then
    return ev.eid == nil and whole(ev.hid, 1, M.MAX_HOST_ID) and ev.h == nil and ev.d == nil
  end
  if s == "gd" then
    return ev.eid == nil and ev.hid == nil and ev.n == nil and ev.ids == nil
  end
  if s == "cb" then
    local ids = ev.ids
    if not id_ok or ev.hid ~= nil or type(ids) ~= "table" or #ids > M.MAX_CB_IDS then
      return false
    end
    local n = 0
    for _ in pairs(ids) do n = n + 1 end
    if n ~= #ids then return false end
    for i = 1, #ids do
      if not whole(ids[i], 1, M.MAX_HOST_ID) then return false end
    end
    return true
  end
  return ev.eid == nil and whole(ev.hid, 1, M.MAX_HOST_ID) and ce.holder_ok(ev.h)
    and (ev.d == 1 or ev.d == -1)
end

-- Client: a live host copy of a listed teleporting boss, or nil.
local function tp_copy(store, id)
  local e = store.entities[id]
  if type(e) ~= "table" or not e._host_spawned or e.pending_removal
      or not M.TP_BOSSES[e.template_name] then
    return nil
  end
  return e
end

local function release_tp(s, h, store, now)
  local c = tp_copy(store, h.eid)
  if not c then return store.entities[h.eid] ~= nil and "unknown" or nil end
  c._mp_bm_pending, c._mp_bm_from, c._mp_bm_open = now, c.nav_path, true
  local at = attack(c, M.TP_BOSSES[c.template_name].at)
  if type(at) == "table" then at.cooldown = -1 end   -- before_scripts opens its gate
  s.copies[c] = true
  count(s, "tp_set")
  say(s, "[BOSS_MIRROR] client tp on id=%d at tick %d k=%d", c.id, now, h.k)
  return "done"
end

local function release_tpn(s, h, store, now)
  local c = tp_copy(store, h.eid)
  if not c then return store.entities[h.eid] ~= nil and "unknown" or nil end
  if not c._mp_bm_open then
    -- Its tp was lost (or dropped): this tpn starts the copy's teleport.
    release_tp(s, h, store, now)
    count(s, "tp_from_tpn")
    return nil
  end
  if c._mp_bm_pending then return nil end   -- its teleport has not started
  local spec = M.TP_BOSSES[c.template_name]
  local at = attack(c, spec.at)
  local nodes = type(at) == "table" and (at._mp_bm_nodes or at.nodes_battlefield) or nil
  local node = h.n == 0 and c.home_node or (type(nodes) == "table" and nodes[h.n] or nil)
  if node == nil then return "unknown" end
  if c.nav_path == c._mp_bm_from then
    -- Not picked yet: a side jump takes the host's node either way. Kept
    -- until the copy picks, then checked below.
    if not h.ovr then
      h.ovr = true
      if h.n >= 2 and type(at) == "table" and type(nodes) == "table" then
        at._mp_bm_nodes = nodes
        at.nodes_battlefield = {nodes[1], node, node}
        c._mp_bm_override = true
        s.copies[c] = true
      end
      count(s, "tpn_before")
    end
    return nil
  end
  c._mp_bm_open = nil
  if c.nav_path ~= node then
    local P = package.loaded["path_db"]
    local p = type(P) == "table" and P:node_pos(node) or nil
    c.nav_path = node
    if type(p) == "table" and type(c.pos) == "table" then c.pos.x, c.pos.y = p.x, p.y end
    count(s, "tpn_moved")
    say(s, "[BOSS_MIRROR] client moved id=%d to the host's node %d at tick %d", c.id, h.n, now)
  else
    count(s, "tpn_same")
  end
  return "done"
end

local function release_tnt(ce, s, h, store, now)
  local E = package.loaded["entity_db"]
  local sim = ce._lockstep and ce._lockstep.simulation
  if type(E) ~= "table" or type(sim) ~= "table" or sim.store ~= store then return "gone" end
  for i = #s.tentacles, 1, -1 do   -- purge copies that left
    local t = s.tentacles[i]
    if store.entities[t.id] ~= t and now > (t._mp_bm_tick or 0) + 2 then
      table.remove(s.tentacles, i)
    end
  end
  if #s.tentacles >= M.MAX_TENTACLES then return "overflow" end
  local e = E:create_entity(M.TENTACLE)
  if type(e) ~= "table" then return "gone" end
  e.pos = {x = h.x, y = h.y}
  e.flip = h.f == true or nil
  e._mp_bm_copy, e._mp_bm_maker, e._mp_bm_tick, e._mp_bm_hid = true, h.eid, now, h.hid
  e._mp_filtered, e._mp_approved = true, true
  local ha = package.loaded["mod.net.host_authority"]
  if type(ha) == "table" and type(ha.queue_host_entity) == "function" then
    -- none while the insert hook is off (S053-4, TASK-329)
    if not ha.queue_host_entity(sim, e) then return "gone" end
  elseif type(ha) == "table" and ha._original_queue_insert then
    ha._original_queue_insert(sim, e)
  else
    sim:queue_insert_entity(e)
  end
  s.tentacles[#s.tentacles + 1] = e
  count(s, "tnt_made")
  return "done"
end

local function release_ti(s, h)
  for i = 1, #s.tentacles do
    local t = s.tentacles[i]
    if t._mp_bm_hid == h.hid then
      if not t.interrupt then
        t.interrupt = true
        count(s, "ti_set")
      end
      return "done"
    end
  end
  return "gone"
end

local function release_tb(s, h, store)
  local SU = package.loaded["script_utils"] or package.loaded["all.script_utils"]
  if type(SU) ~= "table" or not SU._mp_bm_orig_inc then return "gone" end
  if h.d > 0 then
    if s.blocks[h.hid] ~= nil or s.nblocks >= M.MAX_BLOCKS then return "overflow" end
    local t = tower_of(store, h.h)
    if not t then return "gone" end
    SU._mp_bm_orig_inc(t)
    s.blocks[h.hid], s.nblocks = {t = t, at = store.tick or 0}, s.nblocks + 1
    count(s, "tb_on")
  else
    local b = s.blocks[h.hid]
    if b == nil then return "gone" end
    s.blocks[h.hid], s.nblocks = nil, s.nblocks - 1
    SU._mp_bm_orig_dec(b.t)
    count(s, "tb_off")
  end
  return "done"
end

-- Client: a block whose tb off never came goes after BLOCK_MAX_TICKS.
local function expire_blocks(s, now)
  local SU = package.loaded["script_utils"] or package.loaded["all.script_utils"]
  for hid, b in pairs(s.blocks) do
    if now - b.at > M.BLOCK_MAX_TICKS or now < b.at then
      s.blocks[hid], s.nblocks = nil, s.nblocks - 1
      if type(SU) == "table" and SU._mp_bm_orig_dec then SU._mp_bm_orig_dec(b.t) end
      count(s, "tb_expired")
    end
  end
end

-- Client: the host's break for its Umbra copy (cb). "done" or nil (not yet).
local function release_cb(s, h, store, now)
  local w = s.pwait
  if w == nil or w.c.id ~= h.eid or store.entities[h.eid] ~= w.c then
    count(s, "cb_no_wait")   -- it broke on its own count first, or no copy
    return "done"
  end
  local alive = {}
  for _, id in ipairs(h.ids) do alive[id] = true end
  for _, p in ipairs(w.list) do
    local hl = p.health
    if not alive[p.id] and type(hl) == "table" and not hl.dead then
      -- Dead in the copy's last pass, as on the host: the health system's
      -- death writes (all/systems.lua:1068-1076) now, as the copy's update
      -- runs before it; delete_after lets it remove the corpse.
      local ts = store.tick_ts or 0
      hl.hp, hl.dead, hl.death_ts = 0, true, ts
      hl.delete_after = ts + (type(hl.dead_lifetime) == "number" and hl.dead_lifetime or 0)
      if type(p.health_bar) == "table" then p.health_bar.hidden = true end
      count(s, "cb_put_down")
    end
  end
  local ap = attack(w.c, M.TP_BOSSES[w.c.template_name].ap)
  if type(ap) == "table" and type(ap.cooldown) == "number" then
    ap.ts = store.tick_ts - ap.cooldown - 1
  end
  s.pwait = nil
  local why = h.untimed and "untimed" or (h.k == now + 1 and "on_time" or "late")
  count(s, "cb_set")
  count(s, "cb_" .. why)
  say(s, "[BOSS_MIRROR] client set cb on id=%d at tick %d k=%d (%s, %d pieces)", h.eid, now,
    h.k, why, #h.ids)
  return "done"
end

-- Client: the pieces a wait stopped walk again at their own speed (the
-- copy left, or the state is dropped); a called-back one has its own.
local function free_held(s)
  local w = s.pwait
  if type(w) ~= "table" or type(w.list) ~= "table" then return end
  for _, p in ipairs(w.list) do
    local m = p.motion
    if p._mp_bm_held and p._mp_bm_speed ~= nil and type(m) == "table" and m.max_speed == 0
        and p.call_back ~= true then
      m.max_speed = p._mp_bm_speed
      count(s, "piece_freed")
    end
    p._mp_bm_held, p._mp_bm_speed = nil, nil
  end
end

M.free_held = free_held

-- Client, each tick while its copy waits for cb: no cooldown break (ap.ts
-- follows the clock) and no arrival break (a piece copy stops two nodes
-- short of the arrival node). It broke on its own count: the wait is over.
-- Past its cooldown and CB_WAIT_MAX_TICKS with no cb, it breaks alone.
local function hold_break(s, store, now)
  local w = s.pwait
  local c = w.c
  local ap = attack(c, M.TP_BOSSES[c.template_name].ap)
  if store.entities[c.id] ~= c or type(ap) ~= "table" or type(w.ts) ~= "number" then
    free_held(s)   -- S275b-6
    s.pwait = nil
    count(s, "cb_wait_gone")
    return
  end
  for _, p in ipairs(w.list) do
    if p.call_back == true then
      s.pwait = nil
      count(s, "cb_own_break")
      return
    end
  end
  local cd = type(ap.cooldown) == "number" and ap.cooldown or 0
  if store.tick_ts - w.ts > cd + M.CB_WAIT_MAX_TICKS * (store.tick_length or 0) then
    ap.ts = w.ts
    s.pwait = nil
    count(s, "cb_timeout")
    say(s, "[BOSS_MIRROR] client copy id=%d broke alone at tick %d: no cb", c.id, now)
    return
  end
  ap.ts = store.tick_ts
  local P = package.loaded["path_db"]
  for _, p in ipairs(w.list) do
    local nav = p.nav_path
    if store.entities[p.id] == p and type(nav) == "table" and type(nav.ni) == "number"
        and type(P) == "table" and not (p.health and p.health.dead) then
      local ok, last = pcall(P.get_end_node, P, nav.pi)
      -- One node more than needed: a piece may walk a node in the next
      -- pass before the copy checks it (script order is not by id).
      local stop = (ok and type(last) == "number") and last - M.ARRIVAL_NODE - 1 or nil
      if stop and nav.ni > stop then
        nav.ni = stop
        local m = p.motion
        if type(m) == "table" then
          if not p._mp_bm_held and m.max_speed ~= 0 then p._mp_bm_speed = m.max_speed end
          m.max_speed = 0
        end
        if not p._mp_bm_held then
          p._mp_bm_held = true
          count(s, "piece_held")
        end
      end
    end
  end
end

-- Client: the host's guy read "death-started" (gd). Held until this side's
-- level has asked its guy (phase "death"); a guy already there is left.
-- Acted on once per level (S275i-1): a gd flood can't keep the guy
-- swapping phases and standing (a new state per level entry or restart).
local function release_gd(s, h, store, now)
  if s.gd_done then
    count(s, "gd_dup")
    return "done"
  end
  local g = level_guy(store)
  if not g then return nil end
  if g.phase == M.GUY_STARTED then
    s.gd_done = true
    count(s, "gd_own")
    return "done"
  end
  if g.phase ~= M.GUY_ASKED then return nil end   -- this side's level is not there yet
  s.gd_done = true
  g.phase = M.GUY_STARTED
  s.gd_back = {g = g, tick = now}
  local why = h.untimed and "untimed" or (h.k == now + 1 and "on_time" or "late")
  count(s, "gd_set")
  count(s, "gd_" .. why)
  say(s, "[BOSS_MIRROR] client set its guy's %s at tick %d k=%d (%s)", M.GUY_STARTED, now, h.k,
    why)
  return "done"
end

-- Client, the tick after release_gd: this side's level has read
-- "death-started"; the guy reads "death" again, so its loop top starts its
-- death (GSC:9771-9790) and the guy leaves as on the host.
local function guy_back(s, now)
  local b = s.gd_back
  if now <= b.tick then return end
  s.gd_back = nil
  if b.g.phase == M.GUY_STARTED then
    b.g.phase = M.GUY_ASKED
    count(s, "gd_death")
  end
end

local function release(ce, s, store)
  local now = store.tick or 0
  local keep = {}
  for i = 1, #s.held do
    local h = s.held[i]
    local why
    if h.k <= now + 1 then
      if h.s == "tp" then why = release_tp(s, h, store, now)
      elseif h.s == "tpn" then why = release_tpn(s, h, store, now)
      elseif h.s == "tnt" then why = release_tnt(ce, s, h, store, now)
      elseif h.s == "ti" then why = release_ti(s, h)
      elseif h.s == "cb" then why = release_cb(s, h, store, now)
      elseif h.s == "gd" then why = release_gd(s, h, store, now)
      else why = release_tb(s, h, store) end
      if not why and now + 1 - h.k > M.WAIT_MAX_TICKS then why = "stale" end
    end
    if not why then
      keep[#keep + 1] = h
    elseif why ~= "done" then
      count(s, h.s .. "_" .. why)
      say(s, "[BOSS_MIRROR] client dropped %s for id=%s at tick %d k=%d: %s", h.s,
        tostring(h.eid or h.hid), now, h.k, why)
    end
  end
  s.held = keep
end

-- Client: a bmr event from a batch (event_ok has checked it).
function M.apply(ce, ev, store)
  if ce._is_host or not game_on() or type(store) ~= "table" then return end
  local s = state(ce)
  local now = store.tick or 0
  local k, untimed = ev.k, nil
  if k == nil or not ce.k_in_window(k, now) then k, untimed = now + 1, true end
  if untimed then count(s, "untimed") end
  if #s.held >= M.MAX_HELD then
    count(s, ev.s .. "_overflow")
    say(s, "[BOSS_MIRROR] client dropped %s at tick %d: hold full", ev.s, now)
    return
  end
  s.held[#s.held + 1] = {s = ev.s, eid = ev.eid, hid = ev.hid, n = ev.n, x = ev.x, y = ev.y,
    f = ev.f, h = ev.h, d = ev.d, ids = ev.ids, k = k, untimed = untimed}
  release(ce, s, store)
end

-- Client, at the start of the tick (before the level and main_script): a
-- copy with a host teleport due opens its action gate this tick (sprite 1
-- sync_flag and runs, GS:9438), as the host's was open when it began; the
-- render pass at the end of the tick sets both again (systems.lua:2029).
function M.before_scripts(ce, store)
  local s = ce._bm
  if ce._is_host or not game_on() or type(s) ~= "table" or next(s.copies) == nil
      or type(store) ~= "table" then
    return
  end
  for c in pairs(s.copies) do
    local s1 = sprite1(c)
    local at = attack(c, M.TP_BOSSES[c.template_name].at)
    if c._mp_bm_pending and s1 and store.entities[c.id] == c and type(at) == "table"
        and at.cooldown == -1 and s1.name ~= M.TP_BOSSES[c.template_name].out then
      s1.sync_flag = true
      if s1.runs == 0 then s1.runs = 1 end
      count(s, "tp_gate")
    end
  end
end

-- Client: each teleport the host started and the copy has not.
local function drive_copies(ce, s, store, now)
  for c in pairs(s.copies) do
    local spec = M.TP_BOSSES[c.template_name]
    local at = attack(c, spec.at)
    if store.entities[c.id] ~= c or type(at) ~= "table" then
      s.copies[c] = nil
    else
      local s1 = sprite1(c)
      if c._mp_bm_pending then
        if s1 and s1.name == spec.out then
          c._mp_bm_pending = nil   -- started: its update_cooldowns mutes it again
        elseif now - c._mp_bm_pending > M.WAIT_MAX_TICKS then
          c._mp_bm_pending = nil
          at.cooldown = ce.MUTED_COOLDOWN
          count(s, "tp_never_started")
        else
          at.cooldown = -1
        end
      end
      if c._mp_bm_override and c.nav_path ~= c._mp_bm_from then
        at.nodes_battlefield, at._mp_bm_nodes = at._mp_bm_nodes, nil
        c._mp_bm_override = nil
      end
      if not c._mp_bm_pending and not c._mp_bm_override then s.copies[c] = nil end
    end
  end
end

-- Client: tentacle copies whose leviathan copy left stop (a lost ti).
local function stop_tentacles(s, store)
  for i = #s.tentacles, 1, -1 do
    local t = s.tentacles[i]
    local mk = store.entities[t._mp_bm_maker]
    if not t.interrupt and (type(mk) ~= "table" or not M.TENTACLE_MAKERS[mk.template_name]) then
      t.interrupt = true
      count(s, "tnt_stopped")
    end
  end
end

-- Client, at the end of each health pass.
function M.client_after_health(ce, store)
  if ce._is_host or not game_on() or type(store) ~= "table" then return end
  local s = state(ce)
  local now = store.tick or 0
  if s.last_tick ~= nil and now < s.last_tick then   -- a restart: a new store
    local n = #s.held
    ce._bm = new_state()
    s = ce._bm
    if n > 0 then count(s, "restart_dropped", n) end
  end
  s.last_tick = now
  if s.gd_back ~= nil then guy_back(s, now) end
  if #s.held > 0 then release(ce, s, store) end
  if s.pwait ~= nil then hold_break(s, store, now) end
  if next(s.copies) ~= nil then drive_copies(ce, s, store, now) end
  if #s.tentacles > 0 then stop_tentacles(s, store) end
  if #s.pieces > 0 then unused_pieces(s, store) end
  if s.nblocks > 0 then expire_blocks(s, now) end
end

return M
