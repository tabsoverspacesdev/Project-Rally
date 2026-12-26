-- mod/net/shop_item.lua: use_shop_item, the host ledger, the item effects
-- and the post-level gem award (One Kingdom only).
--
-- Flow (the give_gold.lua model, HOST_AUTHORITY_COMPLEX):
--   0. This player (bag_decl_body, local_bag, can_use_at, request_use): the
--      bag body lockstep declares, the counts the bag HUD shows, and the
--      request {i, wx, wy, n} sent with a fresh n.
--   1. A player's bag reaches the host once per level entry (handle_bag_decl):
--      the host's in-memory ledger row for that seat, first one wins, kept
--      across a leave and rejoin and a restart_level (never refilled).
--   2. A request {i, wx, wy, n} is rebuilt by clean() (transport sender,
--      forged from_pid refused, wall-time bucket, catalog id, point) before
--      the handler. The host's own request takes the same clean().
--   3. handle_request (host only) runs its gates in order; a refusal
--      goes to that player alone; a pass takes 1 off the sender's own ledger
--      row and queues one confirmed use_shop_item stamped with the restart
--      count.
--   4. handle_confirmed (every side, at the boundary): host-only sender, same
--      restart count, the host runs the effect; a client pays the coins
--      gold as the host does (from the host's pool stamp), spawns an
--      inert fx and, for its own request (matched by n), takes 1 off its
--      own saved bag.
-- No amount, duration or position from a packet reaches game state: amounts
-- are this file's constants, positions the host's clamped values.
--
-- Dependencies are read lazily (package.loaded, then require under pcall) so
-- a missing module fails closed; tests set M.deps. Contracts:
--   catalog.get(id) -> {template = "user_item_x", level_cap?, cooldown_s?}
--   gems.items_allowed(level_mode) -> true when items may be used
--   gems.outcome_factor(store, won) -> R (first win 1.0, else 0.5), optional
--   gems.add_gems(pay, store) -> new whole gem total
--   gems.bag_take(id) -> true when this player's saved bag lost one
--   gems.get_bag() -> this player's sanitized saved bag {id -> n}
--   gold.credit_caster_bonus(pid, amount, pool, src): caster-only wallet
--     credit; pool is the pool BEFORE amount is added (its remainder turn)
--   rebal.latched_ruleset() -> "okr" | "classic" | nil
--   hud.ITEMS[index] = {key, name}: the bag HUD's slots (its index is an id)
--   hud.notify_partner_use(owner, index, name), hud.notify_refused(id, why),
--   hud.show_level_gems(pay, first_clear) (optional)
--   lockstep: store, local_player_id, send_game_command (this player's side)
--   save_sync.note_gems(total) (optional)

local M = {}

local log = require("mod.logger").get("SHOP_ITEM")

M.CMD = "use_shop_item"
M.BAG_CMD = "shop_bag_decl"
M.MIDAS_CMD = "shop_midas_pay"
M.GEM_CMD = "shop_gem_award"
M.HOST_PID = 1
M.MAX_PID = 8               -- player slots (give_gold.MAX_PID)
M.N_MAX = 2147483647        -- request number 1..2^31-1
M.ID_MAX = 32               -- item id length
M.TEMPLATE_MAX = 64
M.BAG_MAX = 99              -- per item in a declared bag (design P4)
M.BAG_KEYS_MAX = 16
M.BURST = 2                 -- requests at once per sender ...
M.PER_S = 1                 -- ... and a second
M.GAP_S = 1.0               -- per player between own uses (design C2)
M.COOLDOWN_MAX_S = 600
M.DEFAULT_LEVEL_CAP = 99    -- per item per attempt when the catalog names none
M.LEVEL_TOTAL_CAP = 64      -- all items per player per attempt
M.HOST_VALUE_MAX = 10000000 -- command_exec HOST_VALUE_MAX
M.LIVES_CAP = 999           -- no lives above this, whatever the level says
M.START_LIVES_DEFAULT = 20
M.COINS_GOLD = 500
M.HEARTS_LIVES = 5
M.MIDAS_S = 35
M.MIDAS_PAY_MAX = 100000    -- one owner's Midas gold in one flush
M.RC_MAX = 1000000
M.REFUSE_INFO_MAX = 8       -- refusal lines at info per level, then debug
M.INFO_LINES_PER_PID = 64   -- CONFIRMED / ITEM_FX info lines a store per seat
M.PENDING_MAX = 16          -- this player's unanswered requests kept
M.GEMS_LEVEL_MAX = 5000     -- any game's gems_per_level is far below
M.GEMS_MAX = 999999
M.GEM_HEADROOM = 1.0        -- award cap = floor(own B x this)
M.WAVES_MAX = 200
-- The point bound (command_exec ULT: the map is 1024 x 768, a 16:9 screen
-- shows 171 more on each side).
M.X_MIN, M.X_MAX, M.Y_MIN, M.Y_MAX = -256, 1280, -64, 832
M.CENTER = { x = 512, y = 384 }
-- Fat Boy in world coordinates (game_gui.lua:2767-2769 used screen values,
-- which differ per window): plane from left of a 16:9 view to its right,
-- bomb at the map's middle. REF_OX = 170 (constants.lua:8).
M.BOMB = { x0 = -220, y0 = 568, plane_x = 1244, plane_y = 568, bomb_x = 512, bomb_y = 318 }
-- A confirmed use runs on every side at the host-stamped tick `at`:
-- the boundary its tick packet leaves at, plus LEAD_STEPS net ticks, so a
-- joiner that runs a few ticks ahead of the host still has it in time. Until
-- then it waits in a per-store list that each boundary drains (run_held). A
-- body that comes after `at` runs on arrival, as every late command does.
M.LEAD_STEPS = 4            -- net ticks between the send boundary and the effect
                            -- (2 was too few: a joiner can run 16 ticks ahead)
M.STEP_DEFAULT = 6          -- lockstep.NET_TICK_INTERVAL when unreadable
M.STEP_MAX = 60
M.HOLD_MAX = 32             -- held uses a store; past this one runs at once
-- `at` is trusted up to the newest host tick seen ((host net tick + 1) x step)
-- plus this margin (host_authority.TARGET_TICK_MARGIN); an honest one is
-- LEAD_STEPS + 1 steps past it at most.
M.AT_MARGIN = 60

-- The 12 ids and how each runs. targeted = map-click.
M.ITEMS = {
  dynamite = { kind = "entity", targeted = true },
  freeze = { kind = "entity", targeted = true },
  atomic_freeze = { kind = "entity", targeted = false },
  hearts = { kind = "hearts", targeted = false },
  coins = { kind = "coins", targeted = false },
  atomic_bomb = { kind = "bomb", targeted = false },
  teleport_scroll = { kind = "entity", targeted = true },
  -- Targeted: the horn buffs soldiers and towers near its own pos (KR3
  -- GS:18669, radius 250), as shop_catalog says.
  horn_heroism = { kind = "entity", targeted = true },
  gem_timewarp = { kind = "entity", targeted = false },
  rod_dragon_fire = { kind = "entity", targeted = true },
  hand_midas = { kind = "midas", targeted = false },
  wrath_of_elynia = { kind = "entity", targeted = false },
}
-- Client feedback only: a plain fx template (fx base: timed, runs once,
-- all/templates.lua:467-473) at the item's point; effects come from the
-- host's own combat events. The visuals an item's script makes (scroll
-- sphere, timewarp bubbles, Elynia ray and burst, freeze slabs) are
-- combat_events MIRROR rows, not entries here: the client runs
-- no item script, and a local copy would draw at its own random points.
M.CLIENT_FX = { dynamite = "fx_explosion_small" }

M.WHY = { body = true, rate = true, seat = true, item = true, point = true, n = true,
  gated = true, level = true, heroes = true, template = true, count = true,
  cap = true, gap = true, cooldown = true, hp = true, active = true, store = true }

local DEP_PATHS = {
  catalog = "mod.content.shop_catalog", gems = "mod.coop.shop_gems",
  gold = "mod.coop.gold", rebal = "mod.net.rebal_sync", pause = "mod.hooks.pause_sync",
  hero_spawn = "mod.hooks.hero_spawn", hud = "mod.ui.shop_bag_hud",
  save_sync = "mod.coop.save_sync", E = "entity_db", GS = "game_settings", W = "wave_db",
  ls = "mod.net.lockstep",
}

M.deps = nil                -- tests: {name = module}
M._dep_miss = {}

local function weak() return setmetatable({}, { __mode = "k" }) end

local function finite(v)
  return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

local function finite_in(v, lo, hi)
  return finite(v) and v >= lo and v <= hi
end

local function whole_in(v, lo, hi)
  return finite_in(v, lo, hi) and v == math.floor(v)
end

local function new_stats()
  return { ok = 0, refused = 0, confirmed = 0, why = {} }
end

M._buckets = {}             -- sender pid -> {tokens, at}
M.stats = new_stats()
M._ledgers = weak()         -- store -> {rows = {pid -> row}}
M._gates = weak()           -- store -> {rc, ts, per = {pid -> gate}}
M._midas = weak()           -- store -> {owner -> {owner, until_ts, rc}}
M._midas_due = weak()       -- store -> {owner -> gold}
M._gem_awarded = weak()     -- store -> the restart count paid (once per attempt)
M._gem_held = weak()        -- store -> {rc, d}: an award before this side's end
M._refuse_logged = weak()   -- store -> count
M._log_n = weak()           -- store (or M) -> {key -> info lines}
M._pending = {}             -- this player's own requests: n -> id
M._pending_for = weak()     -- the one store _pending belongs to -> true
M._own = weak()             -- store -> this player's declared bag left {id -> n}
M._seq = 0                  -- this player's last request n (request_use)
M._held = weak()            -- store -> {use waiting for its tick `at`}

function M.reset()
  M._buckets = {}
  M.stats = new_stats()
  M._held = weak()
  M._ledgers, M._gates, M._midas, M._own = weak(), weak(), weak(), weak()
  M._midas_due, M._gem_awarded, M._refuse_logged = weak(), weak(), weak()
  M._gem_held, M._log_n, M._pending_for = weak(), weak(), weak()
  M._pending = {}
  M._dep_miss = {}
end

-- The attempt a store is in (game:restart raises it, all/game.lua:187).
local function restart_count(store)
  return store.restart_count or 0
end

-- log.info for the first cap lines of key in store (M when no store), then
-- log.debug: info lines also go to the peer.
local function info_or_debug(store, key, cap)
  local k = type(store) == "table" and store or M
  local c = M._log_n[k]
  if not c then
    c = {}
    M._log_n[k] = c
  end
  c[key] = (c[key] or 0) + 1
  return c[key] <= cap and log.info or log.debug
end

-- EVERY SIDE, from lockstep's "shop_item" restart reset. game:restart keeps
-- the store and starts tick_ts over at 0 (all/game.lua:185-200,
-- all/simulation.lua:18): a Midas window, its unpaid dues, an unpaid held
-- gem award and this player's unanswered requests end with the attempt
-- The ledger stays (never refilled).
-- Runs before game:restart raises restart_count (game_hooks.run_restart).
function M.restart_reset(store, why)
  if type(store) ~= "table" then return end
  pcall(M.note_zero_gems, store, type(why) == "string" and why or "restart")
  M._midas[store], M._midas_due[store] = nil, nil
  M._held[store] = nil
  M._gem_awarded[store], M._gem_held[store] = nil, nil
  M._pending = {}
end

local function dep(name)
  local d = M.deps
  if type(d) == "table" then return d[name] end
  local path = DEP_PATHS[name]
  local m = package.loaded[path]
  if m == nil and not M._dep_miss[name] then
    local ok, r = pcall(require, path)
    if ok then m = r else M._dep_miss[name] = true end
  end
  return m
end

local function call(mod, fn, ...)
  if type(mod) ~= "table" or type(mod[fn]) ~= "function" then return false, nil end
  return pcall(mod[fn], ...)
end

local function pid_text(pid)
  return whole_in(pid, 1, M.MAX_PID) and tostring(pid) or "?"
end

-- A valid id (1..32 [%w_]) in this file's list and the catalog, with
-- a template name from the catalog. Returns the spec or nil.
local function valid_id(id)
  return type(id) == "string" and #id >= 1 and #id <= M.ID_MAX and id:find("^[%w_]+$") ~= nil
end
M.valid_id = valid_id

local function item_of(id)
  if not valid_id(id) then return nil end
  local own = rawget(M.ITEMS, id)
  if not own then return nil end
  local ok, it = call(dep("catalog"), "get", id)
  if not ok or type(it) ~= "table" then return nil end
  local tpl = rawget(it, "template")
  if type(tpl) ~= "string" or #tpl < 1 or #tpl > M.TEMPLATE_MAX or not tpl:find("^[%w_]+$") then
    return nil
  end
  local cap = rawget(it, "level_cap")
  local cd = rawget(it, "cooldown_s")
  return {
    id = id, kind = own.kind, targeted = own.targeted, template = tpl,
    level_cap = whole_in(cap, 1, M.DEFAULT_LEVEL_CAP) and cap or M.DEFAULT_LEVEL_CAP,
    cooldown_s = finite_in(cd, 0, M.COOLDOWN_MAX_S) and cd or 0,
  }
end
M.item_of = item_of

-- The bag HUD's own item list (mod/ui/shop_bag_hud.lua M.ITEMS: index ->
-- {key, name}); nil when the HUD is missing.
local function hud_items()
  local hud = dep("hud")
  local list = type(hud) == "table" and rawget(hud, "ITEMS")
  return type(list) == "table" and list or nil
end

-- A caller's item id: our string id (game_hooks.bag_item_click) or the bag
-- HUD's slot index (shop_bag_hud). Returns the string id in M.ITEMS or nil.
local function resolve_id(id)
  if type(id) == "number" then
    local list = hud_items()
    local it = list and whole_in(id, 1, M.BAG_KEYS_MAX) and list[id]
    id = type(it) == "table" and rawget(it, "key") or nil
  end
  if valid_id(id) and rawget(M.ITEMS, id) then return id end
  return nil
end
M.resolve_id = resolve_id

-- The bag HUD's slot index and name for our string id (its notices take
-- the index), else the id itself.
local function hud_index(id)
  local list = hud_items()
  for i, it in ipairs(list or {}) do
    if type(it) == "table" and rawget(it, "key") == id then return i, rawget(it, "name") end
  end
  return id, nil
end

-- The template is a table in this process.
local function template_live(spec)
  local E = dep("E")
  local ents = type(E) == "table" and rawget(E, "entities")
  return type(ents) == "table" and type(ents[spec.template]) == "table"
end

local function clamp_point(wx, wy)
  return math.floor(math.max(M.X_MIN, math.min(M.X_MAX, wx))),
    math.floor(math.max(M.Y_MIN, math.min(M.Y_MAX, wy)))
end

-- One request from sender at wall time now: true, or false when over the rate.
local function rate_admit(sender, now)
  local b = M._buckets[sender]
  if not b then
    b = { tokens = M.BURST, at = now }
    M._buckets[sender] = b
  elseif now < b.at then
    b.tokens, b.at = M.BURST, now   -- the clock went back: start over
  else
    b.tokens = math.min(M.BURST, b.tokens + (now - b.at) * M.PER_S)
    b.at = now
  end
  if b.tokens < 1 then return false end
  b.tokens = b.tokens - 1
  return true
end

local function count_refusal(why)
  local st = M.stats
  st.refused = st.refused + 1
  st.why[why] = (st.why[why] or 0) + 1
end

-- store: the level's store, for the capped info line of a forged seat;
-- every other reason logs at debug.
local function clean_refuse(why, sender, store)
  count_refusal(why)
  local fn = why == "seat" and info_or_debug(store, "seat", M.REFUSE_INFO_MAX) or log.debug
  fn("[ITEM] request refused from P%s: %s", pid_text(sender), why)
  return nil, why
end

-- A private mark only clean() puts on its tables (a packet can't carry it).
local CLEAN_MARK = {}

-- d: the request body; sender: the transport's sender pid
-- (packet.from_pid, or the host's local_player_id for its own); ls: lockstep;
-- now: wall seconds. Returns a fresh {from_pid, i, wx, wy, n} or nil, why.
function M.clean(d, sender, ls, now)
  if not whole_in(sender, 1, M.MAX_PID) or type(ls) ~= "table" then
    return clean_refuse("body", sender)
  end
  if not finite(now) or not rate_admit(sender, now) then
    return clean_refuse("rate", sender)
  end
  if type(d) ~= "table" then return clean_refuse("body", sender) end
  local claimed = rawget(d, "from_pid")
  if claimed ~= nil and claimed ~= sender then return clean_refuse("seat", sender, ls.store) end
  local spec = item_of(rawget(d, "i"))
  if not spec then return clean_refuse("item", sender) end
  local n = rawget(d, "n")
  if not whole_in(n, 1, M.N_MAX) then return clean_refuse("n", sender) end
  local out = { from_pid = sender, i = spec.id, n = n, _sc = CLEAN_MARK }
  if spec.targeted then
    local wx, wy = rawget(d, "wx"), rawget(d, "wy")
    if not (finite(wx) and finite(wy)) then return clean_refuse("point", sender) end
    out.wx, out.wy = clamp_point(wx, wy)
  end
  M.stats.ok = M.stats.ok + 1
  return out
end

--------------------------------------------------------------------------------
-- Host ledger: store -> rows[pid] = {items = {id -> n}}
--------------------------------------------------------------------------------

local function ledger_for(store)
  local l = M._ledgers[store]
  if not l then
    l = { rows = {} }
    M._ledgers[store] = l
  end
  return l
end

-- The session has a Gnome Shop at all (gems.session_shop_on: a One Kingdom
-- with Frontiers, or standalone Frontiers co-op), the same rule the host pays
-- gems by. Host bag and request, client confirm and the local HUD all read it
-- A gems module without the function leaves the gate open; one
-- that throws or answers anything but true closes it.
local function session_shop_on(store)
  local gems = dep("gems")
  if type(gems) == "table" and gems.session_shop_on == nil then return true end
  local ok, on = call(gems, "session_shop_on", store)
  return ok and on == true
end

-- HOST: one bag declaration per level entry per sender, first one wins. A
-- bad body (not a table, > 16 keys, an unknown id, a count not whole 0..99)
-- or a session with no Gnome Shop latches an empty row; an id whose template
-- this process lacks is dropped. Returns true when this call set the row.
function M.handle_bag_decl(cmd_data, from_pid, store)
  if not whole_in(from_pid, 1, M.MAX_PID) or type(store) ~= "table" then return false end
  local l = ledger_for(store)
  if l.rows[from_pid] then
    log.debug("[ITEM] bag from P%d ignored: declared already", from_pid)
    return false
  end
  local row = { items = {} }
  l.rows[from_pid] = row
  if not session_shop_on(store) then
    count_refusal("gated")
    log.info("[ITEM] bag from P%d refused: gated (no shop this session)", from_pid)
    return true
  end
  local bag = type(cmd_data) == "table" and rawget(cmd_data, "bag")
  local claimed = type(cmd_data) == "table" and rawget(cmd_data, "from_pid")
  local bad = (type(bag) ~= "table" or (claimed ~= nil and claimed ~= from_pid)) and "body"
  local items, keys = {}, 0
  if not bad then
    for _ in next, bag do
      keys = keys + 1
      if keys > M.BAG_KEYS_MAX then
        bad = "keys"
        break
      end
    end
  end
  if not bad then
    for k, v in next, bag do
      local spec = item_of(k)
      if not spec or not whole_in(v, 0, M.BAG_MAX) then
        bad = "item"
        break
      end
      if template_live(spec) and v > 0 then items[spec.id] = v end
    end
  end
  if bad then
    log.info("[ITEM] bag from P%d refused: bad %s (no items this level)", from_pid, bad)
    return true
  end
  row.items = items
  local n = 0
  for _ in pairs(items) do n = n + 1 end
  log.info("[ITEM] bag from P%d: %d item kinds", from_pid, n)
  return true
end

-- The count left for pid's id on the host this level (0 when undeclared).
function M.ledger_count(store, pid, id)
  local l = M._ledgers[store]
  local row = l and l.rows[pid]
  return row and row.items[id] or 0
end

-- Per-attempt gate state: a new restart count or a tick going back starts
-- the caps and cooldowns over (the power1_gate rules); the ledger stays.
local function gate_for(store)
  local g = M._gates[store]
  local rc = store.restart_count or 0
  if not g or g.rc ~= rc or not (finite(g.ts) and store.tick_ts >= g.ts) then
    g = { rc = rc, per = {} }
    M._gates[store] = g
    M._refuse_logged[store] = 0
  end
  g.ts = store.tick_ts
  return g
end

local function lockstep_send(ls, pid, body, store)
  if pid == ls.local_player_id then
    M.handle_confirmed(body, M.HOST_PID, store, ls)
    return
  end
  if type(ls._send_to_pid) == "function" then
    pcall(ls._send_to_pid, pid, M.CMD, body)
  end
end

local function host_refuse(why, from_pid, spec, n, store, ls)
  count_refusal(why)
  local shown = (M._refuse_logged[store] or 0) + 1
  M._refuse_logged[store] = shown
  local fn = shown <= M.REFUSE_INFO_MAX and log.info or log.debug
  fn("[ITEM] REFUSED %s seat=%s item=%s", why, pid_text(from_pid), spec and spec.id or "?")
  lockstep_send(ls, from_pid, {
    refused = true, _confirmed = true, owner = from_pid,
    i = spec and spec.id or nil, n = whole_in(n, 1, M.N_MAX) and n or nil, reason = why,
  }, store)
  return why
end

-- True when the level is really paused. In MP (ls.enabled) a raw
-- store.paused is no proof: a notification panel sets it for a frame and
-- main_hook clears it again; only lockstep's wait (game_paused) or a synced
-- pause (pause_sync) holds there, as main_hook's force-unpause rule says.
-- Solo keeps store.paused.
local function is_paused(store, ls)
  if type(ls) == "table" and ls.enabled == true then
    if ls.game_paused == true then return true end
    -- A missing or throwing pause_sync fails closed in MP, the
    -- way play_locked does below. Solo keeps the open check under it.
    local ok_mp, p_mp = call(dep("pause"), "is_mp_paused")
    return not ok_mp or p_mp == true
  elseif store.paused == true then
    return true
  end
  local ok, p = call(dep("pause"), "is_mp_paused")
  return ok and p == true
end

local function boss(e)
  local F_BOSS = rawget(_G, "F_BOSS")
  local flags = type(e.vis) == "table" and e.vis.flags
  if type(F_BOSS) ~= "number" or type(flags) ~= "number" then return false end
  return bit.band(flags, F_BOSS) ~= 0
end

-- True when every live enemy's hp is finite (Fat Boy does hp x 1000).
local function enemies_finite(store)
  for _, e in pairs(store.entities or {}) do
    if type(e) == "table" and e.enemy and type(e.health) == "table"
        and not e.health.dead and not finite(e.health.hp) then
      return false
    end
  end
  return true
end

local function point_ok(spec, wx, wy, store)
  local E = dep("E")
  local tpl = E.entities[spec.template]
  local us = type(tpl) == "table" and tpl.user_selection
  local fn = type(us) == "table" and us.can_select_point_fn
  if fn == nil then return true end
  if type(fn) ~= "function" then return false end
  local ok, r = pcall(fn, tpl, wx, wy, store)
  return ok and r and true or false
end

-- HOST: the pool stamp for a confirmed gold body, the pool before the add as
-- a whole number 0..HOST_VALUE_MAX. Every side credits the wallet from this
-- one number (credit_caster_bonus's remainder turn), so a client pool that
-- trails the host's (host_state gold applies on arrival) cannot split wallets.
local function pool_stamp(store)
  local p = store.player_gold
  if not finite(p) then return 0 end
  return math.max(0, math.min(M.HOST_VALUE_MAX, math.floor(p)))
end

-- Game ticks a net tick (lockstep.NET_TICK_INTERVAL).
local function net_step(ls)
  local s = ls.NET_TICK_INTERVAL
  return whole_in(s, 1, M.STEP_MAX) and s or M.STEP_DEFAULT
end

-- HOST: the tick a use queued now runs at on every side, the next
-- boundary (main_hook: tick % step == 0, after that tick) plus LEAD_STEPS.
-- nil when the tick is not a whole number (the use then runs on arrival).
local function effect_tick(store, ls)
  local t = store.tick
  if not whole_in(t, 0, M.N_MAX) then return nil end
  local step = net_step(ls)
  return (math.floor(t / step) + 1 + M.LEAD_STEPS) * step
end

-- HOST: cmd_data is clean()'s table. Returns nil when queued,
-- else the refusal reason.
function M.handle_request(cmd_data, from_pid, store, ls)
  if type(ls) ~= "table" or not ls.is_host then return "host" end
  if type(cmd_data) ~= "table" or rawget(cmd_data, "_sc") ~= CLEAN_MARK
      or cmd_data.from_pid ~= from_pid or not whole_in(from_pid, 1, M.MAX_PID) then
    count_refusal("body")
    log.debug("[ITEM] unchecked request from P%s dropped", pid_text(from_pid))
    return "body"
  end
  local spec, n = item_of(cmd_data.i), cmd_data.n
  if not spec then return host_refuse("item", from_pid, nil, n, store, ls) end
  if type(store) ~= "table" or not finite(store.tick_ts) then
    return host_refuse("store", from_pid, spec, n, store or {}, ls)
  end
  -- The latched ruleset decides; anything but okr is off.
  local ok_rs, rs = call(dep("rebal"), "latched_ruleset")
  if not ok_rs or rs ~= "okr" then return host_refuse("gated", from_pid, spec, n, store, ls) end
  local ok_m, allowed = call(dep("gems"), "items_allowed", store.level_mode)
  if not ok_m or allowed ~= true or not session_shop_on(store) then
    return host_refuse("gated", from_pid, spec, n, store, ls)
  end
  local sim = ls.simulation
  if store.game_outcome or not finite(store.lives) or store.lives < 1 or is_paused(store, ls)
      or type(sim) ~= "table" or sim.store ~= store then
    return host_refuse("level", from_pid, spec, n, store, ls)
  end
  local ok_h, locked = call(dep("hero_spawn"), "play_locked")
  if not ok_h or locked then return host_refuse("heroes", from_pid, spec, n, store, ls) end
  if not template_live(spec) then return host_refuse("template", from_pid, spec, n, store, ls) end
  local g = gate_for(store)
  local pg = g.per[from_pid]
  if not pg then
    pg = { total = 0, used = {}, ready = {} }
    g.per[from_pid] = pg
  end
  -- Gap before the ledger: a double tap is "gap" even when the first use
  -- took the player's last one.
  if pg.last and store.tick_ts < pg.last + M.GAP_S then
    return host_refuse("gap", from_pid, spec, n, store, ls)
  end
  local row = ledger_for(store).rows[from_pid]
  if not row or (row.items[spec.id] or 0) < 1 then
    return host_refuse("count", from_pid, spec, n, store, ls)
  end
  if pg.total >= M.LEVEL_TOTAL_CAP or (pg.used[spec.id] or 0) >= spec.level_cap then
    return host_refuse("cap", from_pid, spec, n, store, ls)
  end
  local ready = pg.ready[spec.id]
  if ready and store.tick_ts < ready then
    return host_refuse("cooldown", from_pid, spec, n, store, ls)
  end
  if spec.kind == "midas" then
    local m = M._midas[store]
    local cur = m and m[from_pid]
    if cur and cur.rc == restart_count(store) and store.tick_ts <= cur.until_ts then
      return host_refuse("active", from_pid, spec, n, store, ls)
    end
  end
  if spec.kind == "bomb" and not enemies_finite(store) then
    return host_refuse("hp", from_pid, spec, n, store, ls)
  end
  local wx, wy = cmd_data.wx, cmd_data.wy
  if spec.targeted then
    if not (whole_in(wx, M.X_MIN, M.X_MAX) and whole_in(wy, M.Y_MIN, M.Y_MAX))
        or not point_ok(spec, wx, wy, store) then
      return host_refuse("point", from_pid, spec, n, store, ls)
    end
  else
    wx, wy = nil, nil
  end
  -- Pass: spend the sender's own row, then queue the confirmed use.
  row.items[spec.id] = row.items[spec.id] - 1
  pg.total = pg.total + 1
  pg.used[spec.id] = (pg.used[spec.id] or 0) + 1
  pg.last = store.tick_ts
  pg.ready[spec.id] = store.tick_ts + spec.cooldown_s
  ls.send_game_command(M.CMD, {
    _confirmed = true, owner = from_pid, i = spec.id, wx = wx, wy = wy, n = n,
    rc = store.restart_count or 0, pool = spec.kind == "coins" and pool_stamp(store) or nil,
    at = effect_tick(store, ls),
  })
  return nil
end

--------------------------------------------------------------------------------
-- Effects
--------------------------------------------------------------------------------

local function credit(owner, amount, store, src)
  local ok, err = call(dep("gold"), "credit_caster_bonus", owner, amount, store, src)
  if not ok then
    count_refusal("credit")
    log.debug("[ITEM] wallet credit %s for P%s failed: %s", src, pid_text(owner),
      tostring(err))
  end
  return ok
end

-- Every side, at the same confirmed tick: the caster's wallet is credited
-- from the host's stamped pool as it was BEFORE the gold (credit_caster_bonus
-- rotates the remainder from that pool; pool is checked by the caller), then
-- this side's pool takes the gold, capped.
local function pay_pool(owner, amount, pool, store, src)
  local pre_pool = finite(store.player_gold) and store.player_gold or 0
  local ok = credit(owner, amount, pool, src)
  store.player_gold = math.min(M.HOST_VALUE_MAX, pre_pool + amount)
  return ok
end

local function start_lives(store)
  local W = dep("W")
  local ok, v = call(W, "initial_lives", W)
  if ok and whole_in(v, 1, M.LIVES_CAP) then return v end
  return M.START_LIVES_DEFAULT
end

local function host_hearts(store)
  local before = store.lives
  if not finite_in(before, 1, M.LIVES_CAP) then return end   -- no revive after defeat
  local cap = start_lives(store)
  local after = math.max(before, math.min(before + M.HEARTS_LIVES, cap))
  store.lives = math.min(after, M.LIVES_CAP)
  -- Live boss instances only, never templates.
  local bosses = 0
  for _, e in pairs(store.entities or {}) do
    if type(e) == "table" and type(e.enemy) == "table" and boss(e) then
      e.enemy.lives_cost = store.lives
      bosses = bosses + 1
    end
  end
  -- One line a use (lives_cost -1: no boss written).
  log.info("[ITEM] hearts lives %d->%d start=%d bosses=%d lives_cost=%d", before,
    store.lives, cap, bosses, bosses > 0 and store.lives or -1)
end

local function insert_entity(spec, store, ls, x, y, owner, visual)
  local E, sim = dep("E"), ls.simulation
  if type(E) ~= "table" or type(E.create_entity) ~= "function" or type(sim) ~= "table"
      or sim.store ~= store or type(sim.queue_insert_entity) ~= "function" then
    return false
  end
  local ok, e = pcall(E.create_entity, E, visual or spec.template)
  if not ok or type(e) ~= "table" or type(e.pos) ~= "table" then return false end
  e.pos.x, e.pos.y = x, y
  e._mp_shop_owner = owner
  if visual then
    e._mp_approved = true
    local r = type(e.render) == "table" and e.render.sprites
    if type(r) == "table" and type(r[1]) == "table" then r[1].ts = store.tick_ts end
  elseif spec.kind == "bomb" then
    local b = M.BOMB
    e.pos.x, e.pos.y = b.x0, b.y0
    e.plane_dest = { x = b.plane_x, y = b.plane_y }
    e.bomb_dest = { x = b.bomb_x, y = b.bomb_y }
  end
  local ins_ok = pcall(sim.queue_insert_entity, sim, e)
  return ins_ok
end

local function host_effect(spec, owner, store, ls, x, y, pool)
  local k = spec.kind
  if k == "coins" then
    pay_pool(owner, M.COINS_GOLD, pool, store, "item_coins")
  elseif k == "hearts" then
    host_hearts(store)
  elseif k == "midas" then
    local m = M._midas[store] or {}
    M._midas[store] = m
    m[owner] = { owner = owner, until_ts = store.tick_ts + M.MIDAS_S, rc = restart_count(store) }
  elseif k == "bomb" and not enemies_finite(store) then
    log.error("[ITEM] atomic_bomb skipped: an enemy's hp is not finite")
  elseif not insert_entity(spec, store, ls, x, y, owner) then
    log.error("[ITEM] %s not inserted (template or simulation)", spec.id)
  end
end

local function client_effect(spec, owner, store, ls, x, y, pool)
  if spec.kind == "coins" then
    pay_pool(owner, M.COINS_GOLD, pool, store, "item_coins")   -- as the host, same tick
    return
  end
  local fx = M.CLIENT_FX[spec.id]
  local E = dep("E")
  local ents = type(E) == "table" and rawget(E, "entities")
  if fx and type(ents) == "table" and type(ents[fx]) == "table" then
    insert_entity(spec, store, ls, x, y, owner, fx)
  end
end

local function notify(fn, ...)
  local ok = call(dep("hud"), fn, ...)
  return ok
end

-- EVERY SIDE: one checked confirmed use runs now (its lines, the partner
-- notice, the effect). u = {spec, owner, x, y, pool, rc}.
local function run_use(u, store, ls)
  local spec, owner = u.spec, u.owner
  local tick = finite(store.tick) and store.tick or -1
  local cap = M.INFO_LINES_PER_PID * M.MAX_PID
  M.stats.confirmed = M.stats.confirmed + 1
  info_or_debug(store, "confirmed", cap)("[ITEM] CONFIRMED seat=%d item=%s tick=%d", owner,
    spec.id, tick)
  if owner ~= ls.local_player_id then
    -- No name: the HUD shows P<owner> (it reads the 3rd argument as a player name).
    local idx = hud_index(spec.id)
    notify("notify_partner_use", owner, idx)
  end
  if ls.is_host then
    host_effect(spec, owner, store, ls, u.x, u.y, u.pool)
  else
    client_effect(spec, owner, store, ls, u.x, u.y, u.pool)
  end
  info_or_debug(store, "fx", cap)("[ITEM_FX] item=%s seat=%d tick=%d", spec.id, owner, tick)
  return true
end

-- The newest host tick this side has seen: its own on the host, else the
-- host's last tick_cmds boundary ((net tick + 1) x step, as host_authority's
-- target_sync window). nil when unknown.
local function host_tick_seen(store, ls)
  if ls.is_host then return finite(store.tick) and store.tick or nil end
  local n = ls._host_net_tick
  if not whole_in(n, 0, M.N_MAX) then return nil end
  return (n + 1) * net_step(ls)
end

-- u waits for its tick `at` when that is still ahead here, inside the
-- trust window and under the cap. False = run it now (late, no stamp, a stamp
-- past the window, or a full list).
local function hold_use(u, at, store, ls)
  local t = store.tick
  if at == nil or not finite(t) then return false end
  if not whole_in(at, 0, M.N_MAX) then
    log.debug("[ITEM] %s: bad effect tick, run now", u.spec.id)
    return false
  end
  if t >= at then return false end
  local seen = host_tick_seen(store, ls)
  if not seen or at > seen + M.AT_MARGIN then
    log.debug("[ITEM] %s: effect tick %d past the window (seen %s), run now", u.spec.id, at,
      tostring(seen))
    return false
  end
  local q = M._held[store] or {}
  if #q >= M.HOLD_MAX then
    log.debug("[ITEM] %s: %d uses held, run now", u.spec.id, #q)
    return false
  end
  u.at = at
  q[#q + 1] = u
  M._held[store] = q
  log.debug("[ITEM] %s seat=%d held to tick %d (now %d)", u.spec.id, u.owner, at, t)
  return true
end

-- EVERY SIDE: a confirmed use or a refusal from the host.
-- Returns true when the use ran here.
function M.handle_confirmed(cmd_data, from_pid, store, ls)
  if from_pid ~= M.HOST_PID or type(cmd_data) ~= "table" or type(ls) ~= "table"
      or type(store) ~= "table" then
    count_refusal("seat")
    return false
  end
  local me = ls.local_player_id
  local owner = cmd_data.owner
  if not whole_in(owner, 1, M.MAX_PID) then
    count_refusal("seat")
    return false
  end
  local n = cmd_data.n
  -- This player's own request: sent in this store's level.
  local mine = owner == me and M._pending_for[store] == true
  if cmd_data.refused == true then
    if mine and whole_in(n, 1, M.N_MAX) and M._pending[n] then
      local id = M._pending[n]
      M._pending[n] = nil
      notify("notify_refused", id, type(cmd_data.reason) == "string"
        and M.WHY[cmd_data.reason] and cmd_data.reason or "?")
    end
    return false
  end
  -- No Gnome Shop in this session, so no confirmed use runs here.
  if not session_shop_on(store) then
    count_refusal("gated")
    log.debug("[ITEM] confirmed use dropped: gated (no shop this session)")
    if owner == me and whole_in(n, 1, M.N_MAX) then M._pending[n] = nil end
    return false
  end
  local spec = item_of(cmd_data.i)
  if not spec or not whole_in(n, 1, M.N_MAX) then
    count_refusal("item")
    return false
  end
  if cmd_data.rc ~= (store.restart_count or 0) then
    count_refusal("store")
    log.debug("[ITEM] %s from before a restart dropped", spec.id)
    if owner == me then M._pending[n] = nil end
    return false
  end
  -- Coins: the host's whole pre-add pool stamp, else nothing runs anywhere.
  local pool = cmd_data.pool
  if spec.kind == "coins" and not whole_in(pool, 0, M.HOST_VALUE_MAX) then
    count_refusal("body")
    log.debug("[ITEM] coins without a whole pool stamp dropped")
    if owner == me then M._pending[n] = nil end
    return false
  end
  local x, y = M.CENTER.x, M.CENTER.y
  if spec.targeted then
    if not (finite_in(cmd_data.wx, M.X_MIN, M.X_MAX)
        and finite_in(cmd_data.wy, M.Y_MIN, M.Y_MAX)) then
      count_refusal("point")
      return false
    end
    x, y = cmd_data.wx, cmd_data.wy
  end
  -- Only this player's own request (matched by n) costs its bag,
  -- before the template check: the host spent it already.
  if mine and M._pending[n] == spec.id then
    M._pending[n] = nil
    call(dep("gems"), "bag_take", spec.id)
    local own = M._own[store]
    if own and (own[spec.id] or 0) > 0 then own[spec.id] = own[spec.id] - 1 end
  end
  if not template_live(spec) then
    count_refusal("template")   -- a set that failed here draws nothing
    return false
  end
  local use = { spec = spec, owner = owner, x = x, y = y, pool = pool, rc = cmd_data.rc }
  if hold_use(use, cmd_data.at, store, ls) then return true end
  return run_use(use, store, ls)
end

-- EVERY SIDE, at each net tick boundary before the hash (lockstep): the held
-- uses whose tick has come run, in the order they came; one from before a
-- restart is dropped. Returns how many ran.
function M.run_held(store, ls)
  local q = type(store) == "table" and M._held[store]
  if not q or type(ls) ~= "table" then return 0 end
  local t, rc = store.tick, restart_count(store)
  local keep, ran = {}, 0
  for _, u in ipairs(q) do
    if u.rc ~= rc then
      log.debug("[ITEM] held %s from before a restart dropped", u.spec.id)
    elseif finite(t) and t >= u.at then
      local ok, err = pcall(run_use, u, store, ls)
      if not ok then log.error("[ITEM] held %s failed: %s", u.spec.id, tostring(err)) end
      ran = ran + 1
    else
      keep[#keep + 1] = u
    end
  end
  M._held[store] = #keep > 0 and keep or nil
  return ran
end

-- This player's unanswered requests start over for store (a new level).
local function pending_for(store)
  M._pending, M._pending_for = {}, weak()
  M._pending_for[store] = true
end

-- THIS PLAYER: remember a request it sent (n -> id) in this level's store so
-- only its confirm takes the saved bag down. A request the host dropped
-- unanswered never matches in a later level, and at most PENDING_MAX are
-- kept (the oldest n goes first).
function M.note_local_request(id, n)
  if not (item_of(id) and whole_in(n, 1, M.N_MAX)) then return end
  local ls = dep("ls")
  local store = type(ls) == "table" and ls.store or nil
  if type(store) ~= "table" then return end
  if not M._pending_for[store] then pending_for(store) end
  local kept, oldest = 0, nil
  for k in pairs(M._pending) do
    kept = kept + 1
    if oldest == nil or k < oldest then oldest = k end
  end
  if kept >= M.PENDING_MAX and M._pending[n] == nil then M._pending[oldest] = nil end
  M._pending[n] = id
end

--------------------------------------------------------------------------------
-- This player: the bag body, the HUD counts and the request
--------------------------------------------------------------------------------

-- Items may be used in this store's level (gems.items_allowed: One Kingdom
-- and campaign mode; off in Classic, Heroic, Iron and when unknown), and the
-- session has a Gnome Shop (session_shop_on, above handle_bag_decl).
local function items_on(store)
  if type(store) ~= "table" then return false end
  local ok, allowed = call(dep("gems"), "items_allowed", store.level_mode)
  return ok and allowed == true and session_shop_on(store)
end

-- This player's saved bag as the host would take it: known ids, whole
-- counts 1..BAG_MAX, at most BAG_KEYS_MAX kinds (an honest body is never
-- refused whole by handle_bag_decl).
local function saved_bag()
  local gems = dep("gems")
  local ok, bag = call(gems, "get_bag")
  if not ok or type(bag) ~= "table" then ok, bag = call(gems, "sanitize_bag", nil) end
  local out, kinds = {}, 0
  if not ok or type(bag) ~= "table" then return out end
  for id in pairs(M.ITEMS) do
    local v = rawget(bag, id)
    if whole_in(v, 1, M.BAG_MAX) and kinds < M.BAG_KEYS_MAX then
      out[id] = v
      kinds = kinds + 1
    end
  end
  return out
end

-- lockstep._shop_bag_update, once per level entry: {bag = {id -> n}} for
-- this player, or nil when items are off here. Also keeps this side's copy
-- of the declared bag (first one wins, as the host's ledger row).
function M.bag_decl_body(store, ls)
  if not items_on(store) then return nil end
  local bag = saved_bag()
  if not M._own[store] then
    pending_for(store)   -- a level entry: no earlier level's request is ours
    local own = {}
    for id, v in pairs(bag) do own[id] = v end
    M._own[store] = own
  end
  return { bag = bag }
end

-- The bag HUD: this player's counts {id -> n} in the running level. The
-- host's ledger row once declared (the host), else this side's declared
-- copy (a joiner), else the saved bag (before the declaration); {} when
-- items are off.
function M.local_bag()
  local ls = dep("ls")
  local store = type(ls) == "table" and ls.store or nil
  if not items_on(store) then return {} end
  local out = {}
  local l = M._ledgers[store]
  local row = l and l.rows[ls.local_player_id]
  local src = row and row.items or M._own[store] or saved_bag()
  for id, v in pairs(src) do
    if rawget(M.ITEMS, id) and whole_in(v, 1, M.BAG_MAX) then out[id] = v end
  end
  return out
end

-- True when this player may use id (our string id or the HUD's index) now:
-- a known item, items on, one left, and for a targeted item a finite point
-- on the battle map. Else false, why (a M.WHY reason).
function M.can_use_at(id, wx, wy)
  local sid = resolve_id(id)
  local spec = sid and item_of(sid)
  if not spec then return false, "item" end
  local ls = dep("ls")
  local store = type(ls) == "table" and ls.store or nil
  if not items_on(store) then return false, "gated" end
  if (M.local_bag()[sid] or 0) < 1 then return false, "count" end
  if spec.targeted and not (finite_in(wx, M.X_MIN, M.X_MAX)
      and finite_in(wy, M.Y_MIN, M.Y_MAX)) then
    return false, "point"
  end
  -- The host's point fn on the point clean() makes (handle_request), so an
  -- off-path point is refused here before a request goes out.
  if spec.targeted then
    local okp, pt = pcall(point_ok, spec, math.floor(wx), math.floor(wy), store)
    if not (okp and pt) then return false, "point" end
  end
  return true
end

-- The bag HUD and game_hooks.bag_item_click: one use_shop_item request to
-- the host with a fresh n (clean() reads i, wx, wy, n). Returns true when
-- sent, else false, why.
function M.request_use(id, wx, wy)
  local ok, why = M.can_use_at(id, wx, wy)
  if not ok then return false, why end
  local ls = dep("ls")
  if type(ls) ~= "table" or type(ls.send_game_command) ~= "function" then
    return false, "store"
  end
  local sid = resolve_id(id)
  local n = M._seq + 1
  if n > M.N_MAX then n = 1 end
  M._seq = n
  M.note_local_request(sid, n)
  local body = { i = sid, n = n }
  if M.ITEMS[sid].targeted then body.wx, body.wy = wx, wy end
  local sent_ok, sent = pcall(ls.send_game_command, M.CMD, body)
  if not (sent_ok and sent) then
    if M._pending[n] == sid then M._pending[n] = nil end
    log.debug("[ITEM] request %s not sent: %s", tostring(id), tostring(sent))
    return false, "body"
  end
  return true
end

--------------------------------------------------------------------------------
-- Hand of Midas (design C4): extra kill gold whole to the user's wallet.
--------------------------------------------------------------------------------

-- HOST, per enemy death: books each live Midas owner's bonus (paid into the
-- pool and that owner's wallet by the next flush_midas, at one confirmed
-- tick on every side; the pool is never written mid-tick). Returns the gold
-- booked.
function M.on_host_enemy_killed(enemy, store)
  local m = type(store) == "table" and M._midas[store]
  if not m or not finite(store.tick_ts) or type(enemy) ~= "table"
      or type(enemy.enemy) ~= "table" then
    return 0
  end
  local g = enemy.enemy.gold
  if not finite(g) or g <= 0 then return 0 end
  local b = math.floor(math.min(g, M.MIDAS_PAY_MAX))
  if b < 1 then return 0 end
  local booked = 0
  local due = M._midas_due[store] or {}
  local rc = restart_count(store)
  for owner, a in pairs(m) do
    if a.rc == rc and store.tick_ts <= a.until_ts then   -- this attempt's window
      local before = due[owner] or 0
      due[owner] = math.min(M.MIDAS_PAY_MAX, before + b)
      booked = booked + due[owner] - before
    end
  end
  M._midas_due[store] = due
  return booked
end

-- HOST, once a frame or boundary: one confirmed shop_midas_pay per owner.
function M.flush_midas(store, ls)
  local due = type(store) == "table" and M._midas_due[store]
  if not due or type(ls) ~= "table" or not ls.is_host then return end
  M._midas_due[store] = nil
  -- Each pay's pool stamp is the pool after the pays queued before it, as
  -- every side runs them in queue order.
  local pre_pool = pool_stamp(store)
  for owner, b in pairs(due) do
    ls.send_game_command(M.MIDAS_CMD, { _confirmed = true, owner = owner, b = b,
      rc = store.restart_count or 0, pool = pre_pool })
    pre_pool = math.min(M.HOST_VALUE_MAX, pre_pool + b)
  end
end

-- EVERY SIDE at the boundary (the host too, from the same confirmed
-- command; nothing added before it): the owner's wallet from the pool
-- before the add, then the pool takes the gold.
function M.handle_midas_pay(cmd_data, from_pid, store, ls)
  if from_pid ~= M.HOST_PID or type(cmd_data) ~= "table" or type(store) ~= "table" then
    return false
  end
  if not whole_in(cmd_data.owner, 1, M.MAX_PID) or not whole_in(cmd_data.b, 1, M.MIDAS_PAY_MAX)
      or cmd_data.rc ~= (store.restart_count or 0)
      or not whole_in(cmd_data.pool, 0, M.HOST_VALUE_MAX) then
    count_refusal("body")
    return false
  end
  return pay_pool(cmd_data.owner, cmd_data.b, cmd_data.pool, store, "item_midas")
end

--------------------------------------------------------------------------------
-- Gems: the host's level numbers, each side's own pay, once a store.
--------------------------------------------------------------------------------

local function level_numbers(store)
  local GS, W = dep("GS"), dep("W")
  local per = type(GS) == "table" and GS.gems_per_level
  local fac = type(GS) == "table" and GS.gems_factor_per_mode
  local b = type(per) == "table" and per[store.level_idx]
  local f = type(fac) == "table" and fac[store.level_mode]
  local ok, w = call(W, "waves_count", W)
  if not (whole_in(b, 0, M.GEMS_LEVEL_MAX) and finite_in(f, 0, 1) and ok
      and whole_in(w, 1, M.WAVES_MAX)) then
    return nil
  end
  return b, f, w
end

local function cleared(store, won, w)
  if won then return w end
  local c = (tonumber(store.wave_group_number) or 1) - 1
  return whole_in(c, 0, w) and c or 0
end

-- This side's pay for a body (nil when the body or this side's numbers
-- fail) and its outcome factor R (1 = a first clear).
local function own_pay(d, store)
  local b, f, w = level_numbers(store)
  if not b or d.B ~= b or d.W ~= w or d.F ~= f
      or not whole_in(d.Wc, 0, w) or type(d.won) ~= "boolean" then
    return nil
  end
  local okr, r = call(dep("gems"), "outcome_factor", store, d.won)
  if not okr or not finite_in(r, 0, 1) then r = 0.5 end
  local pay = math.floor(b * f * (d.Wc / w) * r)
  return math.max(0, math.min(pay, math.floor(b * M.GEM_HEADROOM))), r
end

-- This side's own game-victory / game-defeat (all/systems.lua:162-238 sets
-- store.game_outcome, then emits with the store) pays a held award.
local function on_level_end(store)
  pcall(M.flush_gem_award, store)
end

-- Kept on the signal module, so a reloaded copy replaces its old handlers
-- (game_hooks GEM_SIGNALS). True when hooked.
local GEM_FLUSH_SIGNALS = {
  { "game-victory", "_mp_shop_gem_flush_v" }, { "game-defeat", "_mp_shop_gem_flush_d" },
}
local function hook_gem_flush()
  local signal = package.loaded["hump.signal"]
  if type(signal) ~= "table" or type(signal.register) ~= "function" then return false end
  for _, h in ipairs(GEM_FLUSH_SIGNALS) do
    local old = rawget(signal, h[2])
    if old ~= on_level_end then
      if old ~= nil and type(signal.remove) == "function" then signal.remove(h[1], old) end
      signal.register(h[1], on_level_end)
      rawset(signal, h[2], on_level_end)
    end
  end
  return true
end

-- A checked award that came before this side's level ended (the host leads
-- a joiner; a hostile host may send one at tick 1): held, first one per
-- attempt, paid by this side's own end.
local function hold_gem_award(d, store, rc)
  local held = M._gem_held[store]
  if held and held.rc == rc then
    log.debug("[GEMS] second award for this attempt ignored: one is held")
    return
  end
  M._gem_held[store] = { rc = rc,
    d = { B = d.B, F = d.F, W = d.W, Wc = d.Wc, won = d.won, rc = d.rc } }
  local ok, hooked = pcall(hook_gem_flush)
  log.info("[GEMS] award held until this side's level ends (hooked=%s)",
    tostring(ok and hooked))
end

-- EVERY SIDE: award this player's own gems once per store and attempt
-- (game_hooks pays once per store and restart count: one rule, F-2), only
-- after this side's own level has a result.
function M.handle_gem_award(cmd_data, from_pid, store)
  if from_pid ~= M.HOST_PID or type(cmd_data) ~= "table" or type(store) ~= "table" then
    return false
  end
  local rc = restart_count(store)
  if M._gem_awarded[store] == rc then
    log.debug("[GEMS] second award for this attempt ignored")
    return false
  end
  local ok_rs, rs = call(dep("rebal"), "latched_ruleset")
  if not ok_rs or rs ~= "okr" or cmd_data.rc ~= rc or not session_shop_on(store) then
    count_refusal("gated")
    return false
  end
  local pay, r = own_pay(cmd_data, store)
  if not pay then
    count_refusal("body")
    info_or_debug(store, "gems", M.REFUSE_INFO_MAX)(
      "[GEMS] award refused: numbers differ from this side's")
    return false
  end
  if store.game_outcome == nil then
    hold_gem_award(cmd_data, store, rc)
    return false
  end
  M._gem_awarded[store] = rc
  local ok, total = call(dep("gems"), "add_gems", pay, store)
  if ok and whole_in(total, 0, M.GEMS_MAX) then
    call(dep("save_sync"), "note_gems", total)
    -- The gnome's "+N" on the victory or defeat screen (this player's own).
    call(dep("hud"), "show_level_gems", pay, cmd_data.won == true and r >= 1)
  end
  -- GEMS_SEAT: this side's seat and numbers (total -1:
  -- the purse did not answer).
  local ls = dep("ls")
  local seat = type(ls) == "table" and ls.local_player_id
  seat = whole_in(seat, 0, M.MAX_PID) and seat or 0
  log.info("[GEMS] seat=%d B=%d F=%.2f Wc=%d W=%d R=%.2f pay=%d total=%d", seat,
    cmd_data.B, cmd_data.F, cmd_data.Wc, cmd_data.W, r, pay,
    (ok and whole_in(total, 0, M.GEMS_MAX)) and total or -1)
  log.info("[GEMS] award won=%s pay=%d", tostring(cmd_data.won), pay)
  return true
end

-- EVERY SIDE: an attempt left with no award paid
-- (restart, quit, disconnect) logs R=0 in the GEMS_SEAT shape, One Kingdom
-- only. why: restart | quit | disconnect (else "?"). True when logged.
M.ZERO_GEM_WHY = { restart = true, quit = true, disconnect = true }
function M.note_zero_gems(store, why)
  if type(store) ~= "table" or M._gem_awarded[store] == restart_count(store) then
    return false
  end
  local ok_rs, rs = call(dep("rebal"), "latched_ruleset")
  if not ok_rs or rs ~= "okr" then return false end
  local ok, total = call(dep("gems"), "gems")
  local ls = dep("ls")
  local seat = type(ls) == "table" and ls.local_player_id
  seat = whole_in(seat, 0, M.MAX_PID) and seat or 0
  log.info("[GEMS] seat=%d B=0 F=1.00 Wc=0 W=0 R=0.00 pay=0 total=%d why=%s", seat,
    (ok and whole_in(total, 0, M.GEMS_MAX)) and total or -1,
    M.ZERO_GEM_WHY[why] and why or "?")
  return true
end

-- EVERY SIDE at its own level end (on_level_end): the held award through
-- every check again (an old attempt's rc is refused there). True when paid.
function M.flush_gem_award(store)
  local held = type(store) == "table" and M._gem_held[store]
  if not held or store.game_outcome == nil then return false end
  M._gem_held[store] = nil
  return M.handle_gem_award(held.d, M.HOST_PID, store)
end

-- HOST at a won (true) or lost (false) result: the numbers to every peer at
-- once (not tick-bound: the level has ended) and the host's own award.
function M.host_broadcast_gems(store, won, ls)
  if type(store) ~= "table" or type(won) ~= "boolean" or type(ls) ~= "table"
      or not ls.is_host then
    return nil
  end
  local b, f, w = level_numbers(store)
  if not b then return nil end
  local body = { B = b, F = f, W = w, Wc = cleared(store, won, w), won = won,
    rc = store.restart_count or 0, k = finite(store.tick) and store.tick or 0 }
  body.pay = own_pay(body, store) or 0
  local list = {}
  if type(ls.get_connected_player_list) == "function" then
    local ok, l = pcall(ls.get_connected_player_list)
    if ok and type(l) == "table" then list = l end
  end
  for _, pid in ipairs(list) do
    if whole_in(pid, 2, M.MAX_PID) and type(ls._send_to_pid) == "function" then
      pcall(ls._send_to_pid, pid, M.GEM_CMD, body)
    end
  end
  M.handle_gem_award(body, M.HOST_PID, store)
  return body
end

-- One info line of the counts (level end), then they start over.
function M.log_totals(reason)
  local st = M.stats
  if st.ok + st.refused + st.confirmed == 0 then return end
  local parts = {}
  for why, c in pairs(st.why) do parts[#parts + 1] = why .. "=" .. c end
  table.sort(parts)
  log.info("[ITEM] %s: ok=%d confirmed=%d refused=%d%s", tostring(reason), st.ok,
    st.confirmed, st.refused, #parts > 0 and (" (" .. table.concat(parts, " ") .. ")") or "")
  M.stats = new_stats()
end

return M
