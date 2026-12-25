-- coop/gold.lua — Shared gold pool system for multiplayer
--
-- In co-op mode, both players share a single gold pool. This module tracks
-- spending per player for display purposes and provides helpers for the UI.
--
-- Design: The game's store.player_gold is already shared - both players see
-- and spend from the same pool. This module adds:
-- - Per-player spending tracking
-- - Gold change notifications for UI
-- - Optional split pool mode (if hogging becomes a problem)
--
-- TASK-713: per-player wallets on top of the pool (see "Wallets" below).
-- store.player_gold stays the pool, which the host corrects and the state
-- hash reads; the wallets always add up to it.

local M = {}

local util = require("mod.util")

--------------------------------------------------------------------------------
-- Configuration
--------------------------------------------------------------------------------

M.enabled = false           -- Gold tracking active
M.mode = "shared"           -- "shared" or "split"
M.local_player_id = 1       -- This client's player ID

-- Spending tracking
M.player_spent = {          -- Gold spent by each player this level
  [1] = 0,
  [2] = 0,
}

M.player_earned = {         -- Gold earned by each player (for split mode)
  [1] = 0,
  [2] = 0,
}

-- TASK-713: the attempt's players in pid order (fixed per attempt), the
-- sell refunds each one booked, and the gold each one got by gift (given is
-- negative). Slots exist for these players only.
M.MAX_WALLETS = 8
M.GIVE_MAX = 1000000        -- the most one gift moves (a sane bound, not a rule)
M.DONATE_INFO_MAX = 50      -- [DONATE] lines per attempt at info, the rest at debug
M.players = { 1, 2 }
M.player_refund = { [1] = 0, [2] = 0 }
M.player_moved = { [1] = 0, [2] = 0 }
-- G-3: per plot (holder_id), the gold each player paid into its tower.spent
-- since the plot was last empty: holder_id -> {pid = gold}.
M.plot_paid = {}
-- TASK-712 3.4: the seat position (1..N) the next remainder gold goes to.
M.rem_ptr = 1
-- TASK-712 3.4: the gold that buys a T1 archer in all three games (rebbb:11, 28, 48).
-- S712A-13: one source, rebal_scaling.FIRST_TOWER_FLOOR; 70 when it can't load.
M.FIRST_TOWER_GOLD = 70
do
  local ok, rs = pcall(require, "mod.content.rebal_scaling")
  local v = ok and type(rs) == "table" and rs.FIRST_TOWER_FLOOR or nil
  if type(v) == "number" and v == math.floor(v) and v >= 0 and v < math.huge then
    M.FIRST_TOWER_GOLD = v
  end
end
-- S712A-1: the attempt began with 2+ seats (set_players), and the debt (a
-- negative wallet) each leaver took out, kept for their rejoin.
M._started_multi = false
M._leaver_debt = {}
-- R20: [GOLD_LEAVER] / [GOLD_REJOIN] lines per attempt at info, the rest at debug.
M.LEAVER_INFO_MAX = 16
M._leaver_n = 0
M._sell_n = 0               -- [SELL_SPLIT] lines this attempt (info up to DONATE_INFO_MAX)
M._split_logged = true      -- the attempt's [GOLD_SPLIT] line is written
M._donate_n = 0
M._bar = nil                -- mod.ui.top_gold_bar, false when the build has none

-- Last known gold value (for change detection)
M.last_gold = 0

-- TASK-644: the level's one total line is written (true until a level starts).
M._total_logged = true

-- Recent transactions for display
M.recent_transactions = {}  -- {player_id, amount, time, type}
M.TRANSACTION_DISPLAY_TIME = 3.0  -- Seconds to show recent transactions

--------------------------------------------------------------------------------
-- Logging
--------------------------------------------------------------------------------

-- Centralized logger: writes "[GOLD HH:MM:SS] ..." to the (per-role) MP log
local _logger = require("mod.logger").get("GOLD")
local function log(fmt, ...)
  pcall(_logger.info, fmt, ...)
end
-- Per spend (info lines also go to the peer, TASK-644).
local function log_debug(fmt, ...)
  pcall(_logger.debug, fmt, ...)
end

--------------------------------------------------------------------------------
-- Gold Tracking
--------------------------------------------------------------------------------

-- Record a gold expenditure by a player (TASK-644): called by the spend
-- handlers in command_exec when the command runs, on host and joiner alike,
-- with the player who issued it and the price the command costs. Books
-- nothing for a player id that has no slot or an amount that is not a
-- finite number above 0.
function M.record_spend(player_id, amount, item_type)
  if not M.enabled then return end
  if M.player_spent[player_id] == nil or type(amount) ~= "number"
      or not (amount > 0 and amount < math.huge) then
    return
  end
  M.player_spent[player_id] = M.player_spent[player_id] + amount

  -- Add to recent transactions
  table.insert(M.recent_transactions, {
    player_id = player_id,
    amount = -amount,
    time = os.clock(),
    item_type = item_type or "unknown",
  })

  log_debug("P%d spent %d gold on %s (total spent: %d)",
    player_id, amount, item_type or "unknown", M.player_spent[player_id])
end

-- Record gold earned by a player (for split mode or tracking). S712A-11: books
-- nothing for a pid with no wallet or an amount that is not a finite number
-- above 0, and logs at debug (one line per kill must not reach the peer).
function M.record_earn(player_id, amount, source)
  if not M.enabled or not M.is_player(player_id) or type(amount) ~= "number"
      or not (amount > 0 and amount < math.huge) then
    return
  end
  M.player_earned[player_id] = (M.player_earned[player_id] or 0) + amount

  -- Add to recent transactions
  table.insert(M.recent_transactions, {
    player_id = player_id,
    amount = amount,
    time = os.clock(),
    source = source or "enemy",
  })

  log_debug("P%d earned %d gold from %s (total earned: %d)",
    player_id, amount, source or "enemy", M.player_earned[player_id])
end

-- Get current gold from store
function M.get_current_gold()
  local gold = 0
  pcall(function()
    local game_gui = package.loaded["game_gui"]
    if game_gui and game_gui.game and game_gui.game.store then
      gold = game_gui.game.store.player_gold or 0
    end
  end)
  return gold
end

--------------------------------------------------------------------------------
-- Wallets (TASK-713)
--
-- Each player's wallet is their even share of the attempt's income E, less
-- what they spent, plus their sell refunds and gifts. E is the pool plus all
-- booked spends less all booked refunds, so it holds the starting gold and
-- every kill, wave and early-call reward, and the wallets add up to the pool.
-- E is handed out one gold at a time in pid order, starting with the first
-- player: each gets floor(E/N), and the first E % N players (the rotating
-- remainder, rem_idx) get 1 more. That depends on E only, never on how the
-- gold came in lumps, so a joiner that got two kills in one host correction
-- has the host's wallets once its pool and commands match the host's.
--------------------------------------------------------------------------------

local function is_whole_in(v, lo, hi)
  return type(v) == "number" and v == math.floor(v) and v >= lo and v <= hi
end

-- True for a player of this attempt (a pid with a wallet).
function M.is_player(pid)
  return is_whole_in(pid, 1, M.MAX_WALLETS) and M.player_spent[pid] ~= nil
end

local function zero_slots(players)
  local t = {}
  for _, pid in ipairs(players) do t[pid] = 0 end
  return t
end

-- The connected players in pid order (lockstep.connected_players, read via
-- package.loaded: lockstep requires this file), or P1 and P2 without any.
local function active_players()
  local ls = package.loaded["mod.net.lockstep"]
  local cp = type(ls) == "table" and ls.connected_players or nil
  local list = {}
  if type(cp) == "table" then
    for pid = 1, M.MAX_WALLETS do
      if cp[pid] == true then list[#list + 1] = pid end
    end
  end
  -- W34B-03 (TASK-711): a joiner is linked to the host only; its seats are
  -- the host's start's (rebal_wire.seats), every side the same wallets.
  local rw = package.loaded["mod.coop.rebal_wire"]
  local seats = type(ls) == "table" and ls.is_host ~= true and type(rw) == "table"
    and rw.seats or nil
  if type(seats) == "table" and #seats > #list then
    list = {}
    for _, pid in ipairs(seats) do
      if pid >= 1 and pid <= M.MAX_WALLETS then list[#list + 1] = pid end
    end
  end
  if #list == 0 then list = { 1, 2 } end
  return list
end

-- The attempt's players: the given pid list (tests), else the connected ones.
-- Every slot starts over at 0.
function M.set_players(list)
  local players = {}
  if type(list) == "table" then
    for pid = 1, M.MAX_WALLETS do
      for _, p in ipairs(list) do
        if p == pid then players[#players + 1] = pid break end
      end
    end
  end
  if #players == 0 then players = active_players() end
  M.players = players
  M.player_spent = zero_slots(players)
  M.player_earned = zero_slots(players)
  M.player_refund = zero_slots(players)
  M.player_moved = zero_slots(players)
  M._started_multi = #players >= 2
  M._leaver_debt = {}
  M.rem_ptr = 1
  M.plot_paid = {}
end

-- S712A-1: whether this attempt began with 2+ seats. Then a buyer with no
-- wallet (a leaver not yet back) is refused, never paid from the pool.
function M.had_multi_seats()
  return M.enabled == true and M._started_multi == true
end

-- G-3: the plot is empty again (command_exec build_tower on a plot with no
-- spent and no pending build, e.g. after a tower was destroyed): drop its record.
function M.plot_reset(holder_id)
  if holder_id ~= nil then M.plot_paid[holder_id] = nil end
end

-- G-3: pid paid amount into plot holder_id's tower.spent (command_exec
-- build_tower and upgrade_power, next to their record_spend), so its sell
-- refunds the payers. Same checks as record_spend: nothing for a pid with no
-- wallet, no holder_id, or an amount that is not a finite number above 0.
function M.record_plot(player_id, amount, holder_id)
  if not M.enabled or not M.is_player(player_id) or holder_id == nil
      or type(amount) ~= "number" or not (amount > 0 and amount < math.huge) then
    return
  end
  local paid = M.plot_paid[holder_id] or {}
  M.plot_paid[holder_id] = paid
  paid[player_id] = (paid[player_id] or 0) + amount
end

-- Player pos's share of E with n players (pos 1..n).
local function share(e, pos, n)
  local base = math.floor(e / n)
  return base + (pos <= e - base * n and 1 or 0)
end

-- TASK-712 3.4: one payout of amount gold over n seats, the remainder from
-- seat pointer: parts[pos] (pos 1..n) is floor(amount/n), plus 1 for the
-- amount % n seats from pointer on, wrapping round; and the next pointer,
-- ((pointer - 1 + r) % n) + 1. A pointer outside 1..n counts as 1. nil for
-- an n that is not a whole number from 1 or an amount that is not finite.
-- Dealing the same gold in any lumps this way gives what share gives.
function M.split_payout(amount, n, pointer)
  if not is_whole_in(n, 1, M.MAX_WALLETS) or type(amount) ~= "number"
      or amount ~= amount or amount == math.huge or amount == -math.huge then
    return nil
  end
  amount = math.floor(amount)
  local p = is_whole_in(pointer, 1, n) and pointer or 1
  local base = math.floor(amount / n)
  local r = amount - base * n
  local parts = {}
  for pos = 1, n do
    parts[pos] = base + ((pos - p) % n < r and 1 or 0)
  end
  return parts, ((p - 1 + r) % n) + 1
end

-- TASK-712 3.4 First Tower floor: the pool a level starts with for n
-- players, so every wallet starts with at least FIRST_TOWER_GOLD. Same as
-- each wallet at max(floor(S/n), 70): it only lifts a start below 70*n, never
-- a 2P normal level. initial_gold as given for one player or bad input.
-- S712A-13 / Q5: One Kingdom Rebalanced only (opts.rebalanced == true, the
-- level's latched ruleset); anything else is Classic and keeps the vanilla start.
function M.first_tower_floor(initial_gold, n, opts)
  if type(opts) ~= "table" or opts.rebalanced ~= true then return initial_gold end
  if not is_whole_in(n, 2, M.MAX_WALLETS) or type(initial_gold) ~= "number"
      or initial_gold ~= initial_gold or initial_gold == math.huge then
    return initial_gold
  end
  return math.max(initial_gold, M.FIRST_TOWER_GOLD * n)
end

-- Wallets {pid = gold}, the income E and rem_idx (E % N, the next position
-- that gets the remainder). Pool: store.player_gold if a store is given,
-- else the running level's; a pool that is not a finite number counts as 0.
-- The wallets of the given seat list over a finite pool. Reads the slots,
-- never writes them (the leaver and rejoin rules compute with it first).
local function wallets_for(players, pool)
  local e = math.floor(pool)
  local n = #players
  for _, pid in ipairs(players) do
    e = e + (M.player_spent[pid] or 0) - (M.player_refund[pid] or 0)
  end
  local w = {}
  for pos, pid in ipairs(players) do
    w[pid] = share(e, pos, n) - (M.player_spent[pid] or 0) + (M.player_refund[pid] or 0)
      + (M.player_moved[pid] or 0)
  end
  return w, e, n > 0 and e % n or 0
end

local function is_finite(v)
  return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

function M.get_wallets(store)
  local pool = type(store) == "table" and tonumber(store.player_gold) or M.get_current_gold()
  if not is_finite(pool) then pool = 0 end
  return wallets_for(M.players, pool)
end

function M.get_wallet(pid, store)
  return (M.get_wallets(store))[pid]
end

-- TASK-712 3.4 leaver (every side, at the same tick, once wired): leaver_pid
-- drops out of the attempt. Their wallet is dealt to the seats left by
-- split_payout, ending where the next income's remainder starts, and they
-- get no further share. Each stayer's moved takes up the difference, so the
-- wallets still add up to the pool. A negative wallet (pool below the
-- shares) is dealt the same way: dropping it would break that sum.
-- Returns {pid = gold dealt}, or nil when leaver_pid is not one of 2+ players.
-- S712A-10: current_pool is the pool (a number, or a store whose player_gold
-- it reads) and must be finite. Everything is computed and checked first;
-- a refusal changes nothing. A negative wallet is also kept as the leaver's
-- debt {left, parts = {stayer pid = part dealt}}, which their rejoin undoes.
local function pool_of(current_pool)
  local pool = current_pool
  if type(pool) == "table" then pool = tonumber(pool.player_gold) end
  return is_finite(pool) and math.floor(pool) or nil
end

local function say_leaver(fmt, ...)
  M._leaver_n = M._leaver_n + 1
  local out = M._leaver_n <= M.LEAVER_INFO_MAX and log or log_debug
  out(fmt, ...)
end

function M.redistribute_leaver(leaver_pid, current_pool)
  local pool = pool_of(current_pool)
  if not M.enabled or pool == nil or not M.is_player(leaver_pid) then return nil end
  local players, seated = {}, false
  for _, pid in ipairs(M.players) do
    if pid == leaver_pid then seated = true else players[#players + 1] = pid end
  end
  local n = #players
  if not seated or n < 1 then return nil end
  local before = wallets_for(M.players, pool)
  local after, _, rem = wallets_for(players, pool)
  local left = before[leaver_pid]
  if not is_finite(left) then return nil end
  local r = left - math.floor(left / n) * n
  local parts, ptr = M.split_payout(left, n, ((rem - r) % n) + 1)
  if not parts then return nil end
  local moved, dealt, owed, out = {}, {}, {}, {}
  for pos, pid in ipairs(players) do
    moved[pid] = (M.player_moved[pid] or 0) + before[pid] + parts[pos] - after[pid]
    if not is_finite(moved[pid]) then return nil end
    dealt[pid], owed[pid] = parts[pos], parts[pos]
    out[#out + 1] = string.format("P%d=%d", pid, parts[pos])
  end
  -- Commit: nothing below can fail.
  M.players = players
  M.player_spent[leaver_pid], M.player_earned[leaver_pid] = nil, nil
  M.player_refund[leaver_pid], M.player_moved[leaver_pid] = nil, nil
  for pid, v in pairs(moved) do M.player_moved[pid] = v end
  -- S16F-1: a part the leaver took of another's debt went out with its
  -- wallet just now, so that debt's rejoin no longer pays it back.
  for _, debt in pairs(M._leaver_debt) do debt.parts[leaver_pid] = nil end
  M._leaver_debt[leaver_pid] = left < 0 and { left = left, parts = owed } or nil
  M.rem_ptr = ptr
  say_leaver("[GOLD_LEAVER] P%d wallet=%d dealt %s next=%d", leaver_pid, left,
    table.concat(out, " "), ptr)
  return dealt
end

-- S712A-1 rejoin (every side, same tick, like the leaver rule): pid takes
-- its seat again (pid order) with a wallet of exactly 0 and every other
-- wallet unchanged: moved offsets take up the new split, so no gold is
-- minted or taken. S16F-1: a debt rejoin is the inverse of the leave: each
-- stayer still seated gets back the part it was dealt and pid's wallet is
-- those parts (the whole debt when all are seated); the sum stays the pool. Future
-- income is split over the seats again. current_pool as for
-- redistribute_leaver. Returns the rejoined wallet, or nil (nothing changed)
-- when gold is off, pid is a player already or not a seat id, or the pool is bad.
function M.rejoin(pid, current_pool)
  local pool = pool_of(current_pool)
  if not M.enabled or pool == nil or not is_whole_in(pid, 1, M.MAX_WALLETS)
      or M.is_player(pid) then
    return nil
  end
  local players, put = {}, false
  for _, p in ipairs(M.players) do
    if not put and p > pid then players[#players + 1], put = pid, true end
    players[#players + 1] = p
  end
  if not put then players[#players + 1] = pid end
  -- S16F-1: a debt rejoin pays each stayer still seated its part back and
  -- takes those parts as pid's wallet (the whole debt when all are seated).
  local debt, back, target = M._leaver_debt[pid], {}, 0
  if type(debt) == "table" then
    for _, p in ipairs(M.players) do
      local part = debt.parts[p]
      if is_finite(part) then back[p], target = part, target + part end
    end
  end
  -- pid has no slots (nil reads as 0), so after[pid] is its plain share.
  local before = wallets_for(M.players, pool)
  local after, _, rem = wallets_for(players, pool)
  local moved = {}
  for _, p in ipairs(players) do
    local want = p == pid and target or before[p] - (back[p] or 0)
    moved[p] = (M.player_moved[p] or 0) + want - after[p]
    if not is_finite(moved[p]) then return nil end
  end
  -- Commit: nothing below can fail.
  M.players = players
  M.player_spent[pid], M.player_earned[pid], M.player_refund[pid] = 0, 0, 0
  for p, v in pairs(moved) do M.player_moved[p] = v end
  M._leaver_debt[pid] = nil
  M._started_multi = M._started_multi or #players >= 2
  M.rem_ptr = rem + 1
  say_leaver("[GOLD_REJOIN] P%d wallet=%d seats=%d next=%d", pid, target, #players,
    M.rem_ptr)
  return target
end

-- TASK-717 Gold Bag (+500) and Hand of Midas: the bonus goes to the caster's
-- wallet alone (owner rule 2026-12-23). The caller adds amount to
-- store.player_gold; this books the wallets for it and never writes the pool.
-- store_or_pool is the pool BEFORE that credit (a number, or a store whose
-- player_gold it reads) and must be finite: every side passes the host's
-- stamped value so all compute the same parts. A pool raised by amount gives
-- each seat its split_payout part, the remainder from E % N + 1 (where share
-- puts the next gold; rem_ptr is not moved by income), so moved takes the
-- others' parts back to the caster: caster +amount exactly, every other wallet
-- unchanged, sum == pool. Returns amount, or nil (nothing changed) when gold is
-- off, caster_pid has no wallet (S712A-1), amount is not a whole number
-- 1..BONUS_MAX, the pool is bad or the new pool would pass POOL_MAX.
M.BONUS_MAX = 100000
M.POOL_MAX = 10000000       -- host_authority.HOST_VALUE_MAX
M._pay_n = 0                -- [GOLD_PAY] lines this attempt (info up to DONATE_INFO_MAX)
-- W21C-07 (TASK-717 #2): the sources whose [GOLD_PAY] lines go out at info.
M.PAY_INFO_SRC = { item_coins = true, item_midas = true }

-- Wallets w as "a,b,..." in seat order (the [GOLD_PAY] wallets field).
local function wallet_text(w)
  local parts = {}
  for i, pid in ipairs(M.players) do parts[i] = tostring(w[pid]) end
  return table.concat(parts, ",")
end

function M.credit_caster_bonus(caster_pid, amount, store_or_pool, src)
  local pool = pool_of(store_or_pool)
  if not M.enabled or pool == nil or not M.is_player(caster_pid)
      or not is_whole_in(amount, 1, M.BONUS_MAX) or pool + amount > M.POOL_MAX then
    return nil
  end
  local was, _, rem = wallets_for(M.players, pool)
  local parts, ptr = M.split_payout(amount, #M.players, rem + 1)
  if not parts then return nil end
  local moved = {}
  for pos, pid in ipairs(M.players) do
    local back = pid == caster_pid and amount - parts[pos] or -parts[pos]
    moved[pid] = (M.player_moved[pid] or 0) + back
    if not is_finite(moved[pid]) then return nil end
  end
  -- Commit: nothing below can fail.
  for pid, v in pairs(moved) do M.player_moved[pid] = v end
  M.rem_ptr = ptr
  M._pay_n = M._pay_n + 1
  local out = (M.PAY_INFO_SRC[src] and M._pay_n <= M.DONATE_INFO_MAX) and log or log_debug
  out("[GOLD_PAY] src=%s seat=%d +%d wallets=%s->%s", tostring(src), caster_pid, amount,
    wallet_text(was), wallet_text((wallets_for(M.players, pool + amount))))
  return amount
end

-- Whether pid can pay cost (TASK-713). With gold on, 2+ players and pid one
-- of them, from pid's own wallet only: a teammate's share never pays, however
-- much the pool holds. Otherwise (pid nil, gold off, one player) from the
-- pool. Pool: store.player_gold if a store is given, else the running
-- level's. A cost that is not a finite number is refused.
function M.can_afford(pid, cost, store)
  if type(cost) ~= "number" or cost ~= cost or cost == math.huge then return false end
  if M.enabled and #M.players >= 2 and M.is_player(pid) then
    local have = M.get_wallet(pid, store)
    return type(have) == "number" and have >= cost
  end
  local pool = type(store) == "table" and tonumber(store.player_gold) or M.get_current_gold()
  return type(pool) == "number" and pool >= cost
end

-- A sell refund booked to the seller (TASK-713). Books nothing for a pid
-- with no wallet or an amount that is not a finite number above 0.
function M.record_refund(player_id, amount, item_type)
  if not M.enabled or not M.is_player(player_id) or type(amount) ~= "number"
      or not (amount > 0 and amount < math.huge) then
    return
  end
  M.player_refund[player_id] = M.player_refund[player_id] + amount
  log_debug("P%d refunded %d gold from %s", player_id, amount, item_type or "unknown")
end

-- The refund the tower system pays when it sells this tower (all/systems.lua:
-- 639: all of tower.spent before the first wave, else km.round of
-- refund_factor * spent). command_exec's sell_tower calls it once per sell,
-- before it sets tower.sell. G-3: booked to the players who paid into the
-- plot (plot_paid), not to the seller: payer p gets floor(refund * paid[p] / D)
-- with D = max(spent, all paid), the gold those floors leave of the payers'
-- part goes one at a time to the payers in pid order, and the part nobody paid
-- for (a tower the level gave) goes to the seller, as does all of it with no
-- record. Clears the plot's record. Whole numbers in pid order: every side
-- books the same.
function M.record_sell(player_id, entity, store)
  local t = type(entity) == "table" and entity.tower or nil
  if type(t) ~= "table" or type(store) ~= "table" then return end
  local spent = tonumber(t.spent) or 0
  local refund = spent
  if store.wave_group_number ~= 0 then
    refund = math.floor((tonumber(t.refund_factor) or 0) * spent + 0.5)
  end
  local hid = t.holder_id
  local paid = hid ~= nil and M.plot_paid[hid] or {}
  M.plot_reset(hid)
  local total = 0
  for _, pid in ipairs(M.players) do total = total + (paid[pid] or 0) end
  if total <= 0 or not (refund > 0 and refund < math.huge) then
    M.record_refund(player_id, refund, "sell")
    return
  end
  refund = math.floor(refund)
  local d = math.max(spent, total)
  local owed = math.floor(refund * total / d)
  local parts, given = {}, 0
  for _, pid in ipairs(M.players) do
    parts[pid] = math.floor(refund * (paid[pid] or 0) / d)
    given = given + parts[pid]
  end
  for _, pid in ipairs(M.players) do
    if given >= owed then break end
    if (paid[pid] or 0) > 0 then parts[pid], given = parts[pid] + 1, given + 1 end
  end
  local out = {}
  for _, pid in ipairs(M.players) do
    M.record_refund(pid, parts[pid], "sell")
    out[#out + 1] = string.format("P%d=%d", pid, parts[pid])
  end
  M.record_refund(player_id, refund - owed, "sell")
  M._sell_n = M._sell_n + 1
  local say = M._sell_n <= M.DONATE_INFO_MAX and log or log_debug
  say("[SELL_SPLIT] plot=%s seller=P%s refund=%d %s seller_part=%d", tostring(hid),
    tostring(player_id), refund, table.concat(out, " "), refund - owed)
end

-- mod.ui.top_gold_bar when the build has it (looked up once), else nil.
function M.gold_bar()
  if M._bar == nil then
    local ok, bar = pcall(require, "mod.ui.top_gold_bar")
    M._bar = ok and type(bar) == "table" and bar or false
  end
  return M._bar or nil
end

-- Host: the confirmed give_gold body for a gift request from from_pid (the
-- transport's sender), clamped to the giver's wallet: a 50 asked with 15 left
-- gives 15. nil and why when it gives nothing.
function M.give_result(from_pid, to_pid, amount, store)
  if not M.enabled then return nil, "off" end
  if type(store) ~= "table" then return nil, "no level" end
  if not M.is_player(from_pid) then return nil, "giver" end
  if not M.is_player(to_pid) or to_pid == from_pid then return nil, "receiver" end
  if type(amount) ~= "number" or not (amount >= 1 and amount < math.huge) then
    return nil, "amount"
  end
  local have = math.floor(M.get_wallet(from_pid, store) or 0)
  local actual = math.min(math.floor(amount), have, M.GIVE_MAX)
  if actual < 1 then return nil, "no gold" end
  return { from_pid = from_pid, to_pid = to_pid, amount = actual, _confirmed = true }
end

-- Host: its own gift was refused, so the bar closes its popover. (A joiner's
-- refusal reaches the joiner only once a refusal notice exists.)
function M.refused(from_pid, to_pid)
  local bar = M.gold_bar()
  if from_pid == M.local_player_id and bar and type(bar.on_refused) == "function" then
    pcall(bar.on_refused, from_pid, to_pid)
  end
end

-- Every side: move exactly amount from one wallet to another (the host's
-- clamped gift; no clamp here, so all sides move the same). Returns the
-- amount, or nil when the gift is not a valid one.
function M.donate(from_pid, to_pid, amount)
  if not M.enabled or not M.is_player(from_pid) or not M.is_player(to_pid)
      or from_pid == to_pid or not is_whole_in(amount, 1, M.GIVE_MAX) then
    return nil
  end
  M.player_moved[from_pid] = M.player_moved[from_pid] - amount
  M.player_moved[to_pid] = M.player_moved[to_pid] + amount
  M._donate_n = M._donate_n + 1
  local out = M._donate_n <= M.DONATE_INFO_MAX and log or log_debug
  out("[DONATE] from=%d to=%d amt=%d", from_pid, to_pid, amount)
  local bar = M.gold_bar()
  if bar and type(bar.on_donate) == "function" then
    local ok, err = pcall(bar.on_donate, from_pid, to_pid, amount)
    if not ok then log_debug("top_gold_bar.on_donate failed: %s", tostring(err)) end
  end
  return amount
end

-- Get spending summary
function M.get_spending_summary()
  return {
    player_1_spent = M.player_spent[1] or 0,
    player_2_spent = M.player_spent[2] or 0,
    total_spent = (M.player_spent[1] or 0) + (M.player_spent[2] or 0),
    current_gold = M.get_current_gold(),
  }
end

--------------------------------------------------------------------------------
-- Transaction Display
--------------------------------------------------------------------------------

-- Clean up old transactions
function M.cleanup_transactions()
  local now = os.clock()
  local new_list = {}

  for _, tx in ipairs(M.recent_transactions) do
    if now - tx.time < M.TRANSACTION_DISPLAY_TIME then
      table.insert(new_list, tx)
    end
  end

  M.recent_transactions = new_list
end

-- Get recent transactions for display
function M.get_recent_transactions()
  M.cleanup_transactions()
  return M.recent_transactions
end

--------------------------------------------------------------------------------
-- Gold Change Detection
--------------------------------------------------------------------------------

-- W20B-03: the level's start gold as the game set it (sys.level:init,
-- all/systems.lua:88: wave_db:initial_gold()), lifted to the First Tower
-- floor under Rebalanced as rebal_wire lift_floor does. Every side has it
-- before an autotest run's planted gold or a host gold correction lands, so
-- the [GOLD_SPLIT] line is the same on all sides. nil when not known.
local function start_pool(n)
  local W = package.loaded["wave_db"]
  local ok, v = pcall(function() return W:initial_gold() end)
  if not ok or not is_finite(v) then return nil end
  local rebal = package.loaded["mod.coop.rebal"]
  local rok, on = pcall(function() return rebal.is_active() end)
  return M.first_tower_floor(v, n, { rebalanced = rok and on == true })
end

-- Update tracking - call each frame. Books nothing (TASK-644): a drop of the
-- shared gold doesn't say who spent it, and on the joiner most drops are the
-- host's gold corrections; the spend handlers book instead.
function M.update()
  if not M.enabled then return end
  M.last_gold = M.get_current_gold()
  M.cleanup_transactions()
  -- TASK-713: the attempt's one split line, at the first frame in a level,
  -- of the level's start gold (W20B-03), else of the pool.
  if not M._split_logged and M.in_level() then
    M._split_logged = true
    local n = #M.players
    local pool = start_pool(n)
    local _, e, rem = M.get_wallets(pool and { player_gold = pool } or nil)
    log("[GOLD_SPLIT] players=%d each=%d rem=%d (gold %d)", n, math.floor(e / n), rem, e)
  end
end

--------------------------------------------------------------------------------
-- UI Helpers
--------------------------------------------------------------------------------

-- Get color for player
function M.get_player_color(player_id)
  if player_id == 1 then
    return {100, 150, 255}  -- Blue for P1
  else
    return {255, 150, 100}  -- Orange/red for P2
  end
end

-- Format gold amount with sign
function M.format_gold(amount)
  if amount >= 0 then
    return "+" .. tostring(amount)
  else
    return tostring(amount)
  end
end

-- Cached font for overlay
M._overlay_font = nil

-- Draw gold overlay (call from present hook). A debug box (TASK-311): dev
-- builds and autotest runs only. Players see the shared gold in the game's
-- own HUD counter (store.player_gold is the pool, game_gui hud_counters).
-- True only while a level is running (director's active item is "game"),
-- so the box is hidden on the map, slots and hero room.
function M.in_level()
  local d = package.loaded["director"]
  local ai = type(d) == "table" and d.active_item or nil
  return type(ai) == "table" and ai.item_name == "game"
end

function M.draw_overlay()
  if not M.enabled or not util.dev_overlays_on() then return end
  if not M.in_level() then return end
  -- TASK-713: the top bar shows the wallets; the old box retires while it is up.
  local bar = M.gold_bar()
  if bar and (type(bar.is_active) ~= "function" or bar.is_active()) then return end

  local ok = pcall(function()
    local summary = M.get_spending_summary()
    local w = love.graphics.getWidth()

    -- Create our own font once (prevents font changes from affecting us)
    if not M._overlay_font then
      M._overlay_font = love.graphics.newFont(12)
    end

    -- Save current font and set ours
    local old_font = love.graphics.getFont()
    love.graphics.setFont(M._overlay_font)

    -- Position in top-right area (below the standard gold display)
    local x = w - 200
    local y = 120

    -- Background
    love.graphics.setColor(0, 0, 0, 160)
    love.graphics.rectangle("fill", x - 5, y - 5, 195, 50)

    -- Title
    love.graphics.setColor(255, 215, 0, 255)  -- Gold color
    love.graphics.print("CO-OP GOLD", x, y)

    -- P1 spending
    local p1_color = M.get_player_color(1)
    love.graphics.setColor(p1_color[1], p1_color[2], p1_color[3], 255)
    local p1_spent = summary.player_1_spent
    love.graphics.print(p1_spent > 0 and string.format("P1: -%d", p1_spent) or "P1: 0",
      x, y + 15)

    -- P2 spending
    local p2_color = M.get_player_color(2)
    love.graphics.setColor(p2_color[1], p2_color[2], p2_color[3], 255)
    local p2_spent = summary.player_2_spent
    love.graphics.print(p2_spent > 0 and string.format("P2: -%d", p2_spent) or "P2: 0",
      x + 80, y + 15)

    -- Current gold
    love.graphics.setColor(255, 255, 255, 255)
    love.graphics.print(string.format("Pool: %d", summary.current_gold), x, y + 30)

    -- Restore original font
    if old_font then
      love.graphics.setFont(old_font)
    end

    -- Reset color
    love.graphics.setColor(255, 255, 255, 255)
  end)
end

--------------------------------------------------------------------------------
-- Initialization
--------------------------------------------------------------------------------

function M.init(local_player_id)
  M.local_player_id = local_player_id or 1
  M.enabled = true
  M.mode = "shared"

  -- Reset tracking (TASK-713: a slot per connected player)
  M.set_players(nil)
  M.recent_transactions = {}
  M.last_gold = M.get_current_gold()
  -- TASK-644: a connection starts from 0, with no level line owed (an
  -- offline level entered before it had no totals).
  M._total_logged = true

  log("Initialized for player %d (mode: %s)", M.local_player_id, M.mode)
  -- TASK-311: whether this build shows the debug boxes (status, CO-OP GOLD).
  log("[UI] dev overlays %s", util.dev_overlays_on() and "on" or "off")
end

function M.reset_level()
  -- Reset spending for new level (TASK-713: and the wallets, per player)
  M.set_players(nil)
  M.recent_transactions = {}
  M.last_gold = M.get_current_gold()

  log("Reset for new level")
end

-- The level attempt's one total line (TASK-644): at victory or defeat, at a
-- restart, else at the next level entry. `reason` is a literal from this file.
function M.log_level_total(reason)
  if M._total_logged or not M.enabled then return end
  M._total_logged = true
  log("level end (%s) on P%d: spent P1=%d P2=%d", reason, M.local_player_id,
    M.player_spent[1] or 0, M.player_spent[2] or 0)
end

-- A new attempt (command_exec: level entry from lockstep.init on both sides,
-- or a game:restart, which keeps the store): the last attempt's line if none
-- was written, then the totals start over. `reason` as for log_level_total.
function M.new_attempt(reason)
  pcall(M.log_level_total, reason)
  M.reset_level()
  M._total_logged = false
  M._split_logged, M._donate_n, M._sell_n = false, 0, 0   -- TASK-713, G-3
  M._leaver_n = 0                                           -- R20
  M._pay_n = 0                                              -- TASK-717
end

function M.disable()
  M.enabled = false
  log("Disabled")
end

return M
