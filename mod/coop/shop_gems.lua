-- coop/shop_gems.lua - per-player gem purse, bag and post-level gem payout
-- (TASK-715; docs/design/shop-gems-3game-design.md G1-G7, P3-P4, C1, C6;
-- security/AUDIT-2026-12-23-shop-gems-threat-model.md SH-F1,
-- SH-R11, SH-R12, SH-R13).
--
-- Owner rules (2026-12-23):
--   * One Kingdom Rebalanced only. Classic Co-op has no gems, shop or items,
--     and an unknown ruleset is treated as off (fail closed, SH-R13).
--   * Each player has their own purse and bag under the mod-owned keys
--     coop_gems / coop_bag of their own record. The vanilla slot.gems and
--     slot.bag are never read or imported (SH-F1: they are uneven between
--     host and joiner). Both start at 0.
--   * Items are off in Heroic, Iron and PvP (items_allowed).
--   * Gems after the level: pay = floor(B * F * (Wc / W) * R), computed in
--     whole numbers (B * F% * Wc * R10 / (W * 1000)) so no float rounding
--     can lose a gem. Every player is paid the full pay into their own purse.
--
-- This module only reads and writes the record table it is given; the caller
-- saves it. It never touches the network.
local M = {}

local function logger()
  local ok, lg = pcall(require, "mod.logger")
  if ok and type(lg) == "table" and type(lg.get) == "function" then
    local okg, l = pcall(lg.get, "SHOP_GEMS")
    if okg and type(l) == "table" then return l end
  end
  local none = function() end
  return { info = none, error = none, debug = none }
end
local log = logger()

M.GEMS_KEY = "coop_gems"
M.BAG_KEY = "coop_bag"
M.GEMS_MAX = 999999        -- SH-R12
M.BAG_MAX = 99             -- design P4: 0..99 per key
M.BAG_KEYS_MAX = 16        -- SH-R12
M.B_MAX = 1000             -- a live GS value above this is not believed
M.WAVES_MAX = 999

-- The allow list, in a fixed order (sanitize_bag walks it, so the result
-- never depends on pairs order). Prices: kr1-desktop/data/iap_data.lua (KR1
-- and KRF identical) and the KRO stock (engine audit section 2). A twin item
-- has one key on the kr1 and krf pages (design P2).
M.ITEM_ORDER = {
  "dynamite", "freeze", "atomic_freeze", "hearts", "coins", "atomic_bomb",
  "teleport_scroll", "horn_heroism", "gem_timewarp", "rod_dragon_fire",
  "hand_midas", "wrath_of_elynia",
}
local TWIN = { kr1 = true, krf = true }
local KRO = { kro = true }
M.ITEMS = {
  dynamite = { price = 50, pages = TWIN },
  freeze = { price = 50, pages = TWIN },
  atomic_freeze = { price = 250, pages = TWIN },
  hearts = { price = 350, pages = TWIN },
  coins = { price = 850, pages = TWIN },
  atomic_bomb = { price = 999, pages = TWIN },
  teleport_scroll = { price = 75, pages = KRO },
  horn_heroism = { price = 125, pages = KRO },
  gem_timewarp = { price = 250, pages = KRO },
  rod_dragon_fire = { price = 450, pages = KRO },
  hand_midas = { price = 750, pages = KRO },
  wrath_of_elynia = { price = 999, pages = KRO },
}

-- GS.gems_per_level of each game (engine audit section 5; KR1 also
-- decompiled/kr1/kr1/game_settings.lua:97-124).
local function rep(t, v, n)
  for _ = 1, n do t[#t + 1] = v end
  return t
end
M.GEMS_PER_LEVEL = {
  kr1 = rep({ 100, 150, 200, 250, 250, 300, 300, 300, 400, 400, 400 }, 500, 15),
  krf = rep({ 100, 150, 200, 250, 250, 300, 300, 300, 400, 400, 400 }, 500, 15),
  kro = rep({ 100, 150, 200, 250, 250, 275, 275, 300, 300, 325, 325, 350, 350 }, 400, 10),
}
local GAME_ALIAS = { kr1 = "kr1", krf = "krf", kr2 = "krf", kro = "kro", kr3 = "kro" }

-- GS.gems_factor_per_mode in percent: campaign 0.8, heroic 0.48, iron 0.48
-- (GAME_MODE_CAMPAIGN 1, HEROIC 2, IRON 3; all/constants.lua:344-346).
-- Endless (4) and PvP have no factor: no gems.
local MODE_NAME = { [1] = "campaign", [2] = "heroic", [3] = "iron",
  campaign = "campaign", heroic = "heroic", iron = "iron" }
local MODE_FACTOR_PCT = { campaign = 80, heroic = 48, iron = 48 }

-- R in tenths, by outcome. Anything not listed (restart, quit, disconnect,
-- nil) pays 0.
local R_FIRST, R_REPEAT = 10, 5

M._bad_logged = {}
M._awarded = setmetatable({}, { __mode = "k" })

local function whole_in(v, lo, hi)
  return type(v) == "number" and v == v and v >= lo and v <= hi and math.floor(v) == v
end

local function bad_once(kind, v)
  if M._bad_logged[kind] then return end
  M._bad_logged[kind] = true
  log.error("[SHOP] bad %s value (%s): read as 0", kind, type(v))
end

-- A stored gem count: a whole number 0..GEMS_MAX, else 0 (SH-R12). nil (a
-- fresh record) is 0 without a log line.
function M.sanitize_gems(v)
  if whole_in(v, 0, M.GEMS_MAX) then return v end
  if v ~= nil then bad_once("gems", v) end
  return 0
end

local function safe_get(t, k)
  local ok, v = pcall(rawget, t, k)
  return ok and v or nil
end

-- A stored bag: a new table of allow-listed keys with whole counts 1..BAG_MAX
-- (a 0 count is left out), at most BAG_KEYS_MAX keys. Unknown keys are
-- dropped; a bad count reads as 0.
function M.sanitize_bag(tbl)
  local out = {}
  if type(tbl) ~= "table" then
    if tbl ~= nil then bad_once("bag", tbl) end
    return out
  end
  local n = 0
  for _, id in ipairs(M.ITEM_ORDER) do
    local c = safe_get(tbl, id)
    if c ~= nil and not whole_in(c, 0, M.BAG_MAX) then
      bad_once("bag count", c)
      c = 0
    end
    if c and c > 0 and n < M.BAG_KEYS_MAX then
      out[id] = c
      n = n + 1
    end
  end
  return out
end

-- The game's storage module (package.loaded, else the global), or nil.
local function storage_mod()
  local st = package.loaded["storage"]
  if type(st) ~= "table" then st = rawget(_G, "storage") end
  return type(st) == "table" and st or nil
end

-- The active save slot (storage:load_slot() under pcall), or nil.
local function active_slot()
  local st = storage_mod()
  if not (st and type(st.load_slot) == "function") then return nil end
  local ok, slot = pcall(st.load_slot, st)
  return ok and type(slot) == "table" and slot or nil
end
M._active_slot = active_slot

-- storage:save_slot(slot) under pcall. Returns true when it ran.
local function save_active(slot)
  local st = storage_mod()
  if not (st and type(st.save_slot) == "function") then return false end
  local ok, err = pcall(st.save_slot, st, slot)
  if not ok then log.error("[SHOP] save_slot failed: %s", tostring(err)) end
  return ok
end

-- slot defaults to the active save slot (the shop page calls gems()).
function M.gems(slot)
  if slot == nil then slot = active_slot() end
  return M.sanitize_gems(type(slot) == "table" and safe_get(slot, M.GEMS_KEY) or nil)
end

-- (slot, item_id) or (item_id): the second form reads the active slot.
function M.bag_count(slot, item_id)
  if type(slot) == "string" and item_id == nil then slot, item_id = nil, slot end
  if M.ITEMS[item_id] == nil then return 0 end
  if slot == nil then slot = active_slot() end
  local bag = M.sanitize_bag(type(slot) == "table" and safe_get(slot, M.BAG_KEY) or nil)
  return bag[item_id] or 0
end

-- A sanitized fresh copy of the (slot or active slot) bag; {} when none.
function M.get_bag(slot)
  if slot == nil then slot = active_slot() end
  return M.sanitize_bag(type(slot) == "table" and safe_get(slot, M.BAG_KEY) or nil)
end

--------------------------------------------------------------------------------
-- Gates
--------------------------------------------------------------------------------

-- The ruleset that decides: opts.ruleset (the caller's latched value), else
-- the level descriptor (mod.net.rebal_sync, latched at the level start),
-- else the session's (fuse.ruleset_id). nil when none can be read.
function M.ruleset(opts)
  local want = type(opts) == "table" and opts.ruleset or nil
  if want ~= nil then return (want == "okr" or want == "classic") and want or nil end
  local ok, rs = pcall(function()
    local m = package.loaded["mod.net.rebal_sync"]
    if type(m) ~= "table" then return nil end
    if type(m.latched_ruleset) == "function" then return m.latched_ruleset() end
    local d = type(m.active) == "function" and m.active() or nil
    return type(d) == "table" and d.rs or nil
  end)
  if ok and (rs == "okr" or rs == "classic") then return rs end
  local okf, id = pcall(function()
    local f = package.loaded["mod.coop.fuse"]
    if type(f) ~= "table" then f = require("mod.coop.fuse") end
    return type(f) == "table" and type(f.ruleset_id) == "function" and f.ruleset_id() or nil
  end)
  if okf and (id == "okr" or id == "classic") then return id end
  return nil
end

-- Gems, shop and bag: One Kingdom Rebalanced only. Unknown is off.
function M.enabled(opts)
  return M.ruleset(opts) == "okr"
end

-- Items in a level: One Kingdom and campaign mode only (off in Heroic, Iron,
-- endless, PvP and any unknown mode).
function M.items_allowed(mode, opts)
  return MODE_NAME[mode] == "campaign" and M.enabled(opts)
end

--------------------------------------------------------------------------------
-- Shop (map) and bag (level)
--------------------------------------------------------------------------------

-- W21C-07 (TASK-718 #2): every refused buy, one info line, then false, why.
M.ID_LOG_MAX = 32
local function refuse(item_id, why)
  local id = type(item_id) == "string" and item_id:sub(1, M.ID_LOG_MAX) or type(item_id)
  log.info("[SHOP] refused item=%s why=%s", id, why)
  return false, why
end

-- W21C-07: a level is running (the director's active item is "game", as
-- gold.in_level). False when the director can't be read.
local function level_running()
  local ok, yes = pcall(function()
    local d = package.loaded["director"]
    local ai = type(d) == "table" and d.active_item or nil
    return type(ai) == "table" and ai.item_name == "game"
  end)
  return ok and yes == true
end

-- A local buy on the world map (design P3). opts: ruleset, page ("kr1" |
-- "krf" | "kro", for the log), in_level (true refuses; nil: read from the
-- director, W21C-07). Returns true, gems, count or false, reason.
function M.buy(slot, item_id, opts)
  local item = type(item_id) == "string" and M.ITEMS[item_id] or nil
  if type(slot) ~= "table" then return refuse(item_id, "no record") end
  if not item then return refuse(item_id, "unknown item") end
  if not M.enabled(opts) then return refuse(item_id, "ruleset") end
  local in_level = nil
  if type(opts) == "table" then in_level = opts.in_level end
  if in_level == nil then in_level = level_running() end
  if in_level == true then return refuse(item_id, "in level") end
  local gems = M.gems(slot)
  local bag = M.sanitize_bag(safe_get(slot, M.BAG_KEY))
  local have = bag[item_id] or 0
  if gems < item.price then return refuse(item_id, "gems") end
  if have >= M.BAG_MAX then return refuse(item_id, "bag full") end
  local page = type(opts) == "table" and opts.page or nil
  if not (type(page) == "string" and item.pages[page]) then
    page = item.pages.kr1 and "kr1" or "kro"
  end
  gems, have = gems - item.price, have + 1
  bag[item_id] = have
  slot[M.GEMS_KEY] = M.sanitize_gems(gems)
  slot[M.BAG_KEY] = M.sanitize_bag(bag)
  log.info("[SHOP] buy item=%s page=%s price=%d gems=%d bag=%d", item_id, page, item.price,
    gems, have)
  return true, gems, have
end

-- The host confirmed this player's own use: one fewer in the bag, never
-- below 0. Returns true, count or false, reason.
function M.consume_own(slot, item_id)
  if type(slot) ~= "table" then return false, "no record" end
  if not (type(item_id) == "string" and M.ITEMS[item_id]) then return false, "unknown item" end
  local bag = M.sanitize_bag(safe_get(slot, M.BAG_KEY))
  local left = math.max(0, (bag[item_id] or 0) - 1)
  bag[item_id] = left > 0 and left or nil
  slot[M.BAG_KEY] = M.sanitize_bag(bag)
  log.info("[SHOP] consume item=%s bag=%d", item_id, left)
  return true, left
end

-- mod.net.shop_item: the host confirmed this player's own use. One fewer
-- in the active slot's bag and the slot saved. true, else false (none left,
-- unknown item or no slot).
-- F-5 (W17C audit): the new bag also goes to save_sync.note_bag (a BAG=
-- line in the KR1 home record, host and joiner alike), so a later apply of
-- that record never gives a used item back.
function M.bag_take(id)
  if not (type(id) == "string" and M.ITEMS[id]) then return false end
  local slot = active_slot()
  if not slot then return false end
  if M.bag_count(slot, id) < 1 then return false end
  local ok = M.consume_own(slot, id)
  if not ok then return false end
  save_active(slot)
  local ss = package.loaded["mod.coop.save_sync"]
  if type(ss) == "table" and type(ss.note_bag) == "function" then
    local okn, err = pcall(ss.note_bag, M.get_bag(slot))
    if not okn then log.error("[SHOP] bag not noted: %s", tostring(err)) end
  end
  return true
end

--------------------------------------------------------------------------------
-- Post-level payout (design G1)
--------------------------------------------------------------------------------

-- B for the level: a whole 1..B_MAX value from the given live GS, else the
-- game's table. nil when neither has the level.
function M.base_gems(game, level_idx, gs)
  if not whole_in(level_idx, 1, 1000) then return nil end
  if type(gs) == "table" then
    local ok, b = pcall(function() return gs.gems_per_level[level_idx] end)
    if ok and whole_in(b, 1, M.B_MAX) then return b end
  end
  local t = M.GEMS_PER_LEVEL[GAME_ALIAS[game] or ""]
  return t and t[level_idx] or nil
end

-- The pay and its parts. opts: game, level_idx, gs, mode, waves (W),
-- waves_cleared, outcome ("victory" | "defeat" | anything else = 0),
-- first_clear (this player's own record, G4). Returns pay, parts.
function M.compute(opts)
  opts = type(opts) == "table" and opts or {}
  local b = M.base_gems(opts.game, opts.level_idx, opts.gs) or 0
  local fp = MODE_FACTOR_PCT[MODE_NAME[opts.mode] or ""] or 0
  local w = whole_in(opts.waves, 1, M.WAVES_MAX) and opts.waves or 0
  local wc = opts.waves_cleared
  wc = (type(wc) == "number" and wc == wc) and math.floor(math.max(0, math.min(wc, w))) or 0
  local r = 0
  if opts.outcome == "victory" then
    wc = w   -- G1: on victory Wc = W
    r = opts.first_clear == true and R_FIRST or R_REPEAT
  elseif opts.outcome == "defeat" then
    r = R_REPEAT
  end
  local pay = 0
  if w > 0 then pay = math.floor((b * fp * wc * r) / (w * 1000)) end
  return pay, { B = b, F = fp / 100, Wc = wc, W = w, R = r / 10 }
end

-- First clear: the active slot has no stars for store.level_idx yet (the
-- game writes stars on the map after the level, screen_map.lua:1030).
local function first_clear(store)
  local slot = active_slot()
  local idx = type(store) == "table" and store.level_idx or nil
  if not (slot and whole_in(idx, 1, 1000)) then return false end
  local lv = safe_get(type(slot.levels) == "table" and slot.levels or {}, idx)
  local stars = type(lv) == "table" and safe_get(lv, "stars") or nil
  return not (type(stars) == "number" and stars >= 1)
end

-- R for mod.net.shop_item (its own pay multiplies Wc / W itself): a win is
-- 1.0 on the first clear, else 0.5; a loss is 0.5. Same R as compute.
function M.outcome_factor(store, won)
  if won == true and first_clear(store) then return R_FIRST / 10 end
  return R_REPEAT / 10
end

-- mod.net.shop_item: add a whole pay to the active slot's purse (clamped
-- 0..GEMS_MAX) and save it. One Kingdom Rebalanced only: Classic or an
-- unknown ruleset adds and saves nothing. Returns the new whole total.
function M.add_gems(pay, store)
  local slot = active_slot()
  local have = M.gems(slot or {})
  if not slot or not M.enabled() then return have end
  if not whole_in(pay, 0, M.GEMS_MAX) then
    bad_once("pay", pay)
    return have
  end
  local total = math.min(M.GEMS_MAX, have + pay)
  slot[M.GEMS_KEY] = total
  save_active(slot)
  log.info("[GEMS] add pay=%d total=%d level=%s", pay, total,
    tostring(type(store) == "table" and store.level_idx or nil))
  return total
end

-- Pay this player once for store (SH-R11): the first call with a store
-- decides, later calls with it pay nothing. opts as compute, plus seat and
-- ruleset. Classic or an unknown ruleset pays nothing. Returns pay, total or
-- false, reason.
function M.award_level(slot, store, opts)
  if type(slot) ~= "table" then return false, "no record" end
  if type(store) ~= "table" then return false, "no level" end
  if M._awarded[store] then return false, "already" end
  M._awarded[store] = true
  opts = type(opts) == "table" and opts or {}
  if not M.enabled(opts) then
    log.info("[GEMS] no award: ruleset %s", tostring(M.ruleset(opts)))
    return false, "ruleset"
  end
  local pay, p = M.compute(opts)
  local total = math.min(M.GEMS_MAX, M.gems(slot) + pay)
  slot[M.GEMS_KEY] = M.sanitize_gems(total)
  local seat = whole_in(opts.seat, 0, 1000) and opts.seat or 0
  log.info("[GEMS] seat=%d B=%d F=%.2f Wc=%d W=%d R=%.1f pay=%d total=%d", seat, p.B, p.F,
    p.Wc, p.W, p.R, pay, total)
  return pay, total
end

return M
