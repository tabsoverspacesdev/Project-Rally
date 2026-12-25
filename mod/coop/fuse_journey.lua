-- One Kingdom journey (TASK-387, docs/research/task-387-krf-level-from-map.md
-- sections 6-7): the thin glue between a campaign name and the switch.
--   M.request(campaign, go): "krf" (or "kr2", "kro"/"kr3", "kr1") to the
--     mounted game, KR1 achievements gated, then mod/coop/fuse_proof.lua's
--     request (switch on the director's next "map" load; go() makes the
--     director load it, M.go_map by default).
--   M.poll(): fuse_proof.map_shown() (true / false / nil, reason); the
--     caller polls it each frame after a request.
-- The rest of the journey is the game's own: the slot file follows the game
-- (fuse_switch commit, rally_krf.lua), level 1's flag, panel and start, the
-- win, and continue -> go_to_map, whose map init writes levels[1].stars
-- (screen_map.lua:244-282). Back to kr1 is a request("kr1") from that map;
-- a slots screen while switched switches back first (fuse_proof).
-- Achievements (fuse_switch header: they stay KR1's): KR1's handlers go by
-- level index and count stars over the slot in use
-- (kr1/achievements_handlers.lua:158-225), so while KR_GAME is not kr1,
-- every achievements method that awards or writes a counter does nothing
-- (M.GATED, all/achievements.lua:88-106, :112-136, :154-174, :215-244,
-- :262-280): no award, no star counter raised by a rally save, and no
-- lifetime counter (kills, heals...) raised by Frontiers play. inc_check
-- awards only when a goal is crossed (:176-186), so a goal crossed while
-- switched would be lost for good. The *_check methods go through these.
-- The One Kingdom set itself is fuse.configure's (mod/coop/fuse.lua); this
-- module never changes it.
-- TASK-706: an id of the switched game's own achievements data that KR1's
-- data lacks (a Frontiers / Origins scenery click: ONEFROGGYEVENING,
-- FOLLOW_RABBIT...) goes to M.LEDGER instead: the achievements methods'
-- rules (all/achievements.lua) on the switched game's rally save (the slot
-- storage hands out; a joiner's refused save lands in its record,
-- save_sync note_achievements). No "got-achievement" signal, so nothing
-- reaches KR1's Steam app or its banner. KR1's ids stay gated as above.
local log = require("mod.logger").get("FUSE")

local M = {}

-- Design names (fuse.md, fuse_edge) to fuse_switch.MOUNTS keys.
M.GAMES = { kr1 = "kr1", krf = "kr2", kr2 = "kr2", kro = "kr3", kr3 = "kr3" }
-- Log names of the games, for "krf:1" style level ids.
M.CAMPAIGN_NAMES = { kr1 = "kr1", kr2 = "krf", kr3 = "kro" }

M.blocked = {}   -- achievement id -> true, logged once each
-- achievements methods that award or write a counter (all/achievements.lua).
M.GATED = { "got", "high", "inc", "flag", "lap_start" }

-- "krf:1" for a level of the running game, or "kr1:1".
function M.level_id(level_idx)
  local game = rawget(_G, "KR_GAME")
  return tostring(M.CAMPAIGN_NAMES[game] or game) .. ":" .. tostring(level_idx)
end

local function switched()
  local game = rawget(_G, "KR_GAME")
  return game ~= nil and game ~= "kr1"
end

--------------------------------------------------------------------------------
-- TASK-706: the switched game's own achievements, into its own save
--------------------------------------------------------------------------------

M.ACH_DATA = "data.achievements_data"   -- fuse_switch leaves KR1's loaded
M.STORAGE = "storage"
M.P_LIFETIME = 1                        -- all/constants.lua:361
M.ACH_LOG_MAX = 60                      -- [ACHIEVE] progress info lines, then debug
M.ACH_UNLOCK_MAX = 60                   -- [ACHIEVE] unlocked info lines, own budget
M.HOME_LOG_MAX = 30                     -- KR1 progress info lines a store, all ids
M._ledger = nil                         -- {game, by_name} of the switched game
M._ach_log_n = 0
M._ach_store = nil                      -- the store the budgets count for
M._home_n = {}                          -- KR1 id -> progress lines this store
M._budget = {}                          -- budget key -> lines counted this store
M.HOME_PROGRESS_MAX = 2                 -- info progress lines per KR1 id and store

-- name freshly required from the current (switched) paths; package.loaded
-- keeps the loaded one. The table or nil.
local function fresh_require(name)
  local old = package.loaded[name]
  package.loaded[name] = nil
  local ok, mod = pcall(require, name)
  package.loaded[name] = old
  return ok and type(mod) == "table" and mod or nil
end

--- The switched game's achievement entries by name, less every name KR1's
--- data has (KR1's handlers still run while switched and award KR1 ids by
--- KR1's level rules). Loaded once per game.
function M.foreign_achievements(game)
  local l = M._ledger
  if l and l.game == game then return l.by_name end
  local home = package.loaded[M.ACH_DATA]
  local own = fresh_require(M.ACH_DATA)
  local kr1, by_name, n = {}, {}, 0
  if type(home) == "table" then
    for i = 1, #home do
      if type(home[i]) == "table" and home[i].name ~= nil then kr1[home[i].name] = true end
    end
  end
  if own and own ~= home then
    for i = 1, #own do
      local ad = own[i]
      if type(ad) == "table" and type(ad.name) == "string" and not kr1[ad.name] then
        by_name[ad.name] = ad
        n = n + 1
      end
    end
  end
  M._ledger = { game = game, by_name = by_name }
  log.info("[ACHIEVE] %s: %d own achievement ids kept in its save (no Steam)",
    tostring(M.CAMPAIGN_NAMES[game] or game), n)
  return by_name
end

-- The running level's store, or nil.
local function current_store()
  local g = rawget(_G, "game")
  return type(g) == "table" and type(g.store) == "table" and g.store or nil
end

-- A new store (a level loads) starts the info budgets again, as
-- interact_sync.note does; without it the 60 lines run out in a level or two.
local function fresh_budget()
  local store = current_store()
  if store ~= M._ach_store then
    M._ach_store, M._ach_log_n, M._home_n, M._budget = store, 0, {}, {}
  end
end

-- One line on budget `key`: info while that budget has room, then debug. The
-- budgets are separate so a kill counter never turns an unlock line to debug.
local function counted_log(key, max, fmt, ...)
  fresh_budget()
  M._budget[key] = (M._budget[key] or 0) + 1
  local write = M._budget[key] <= max and log.info or log.debug
  write(fmt, ...)
end

local function ach_log(fmt, ...)
  counted_log("ach", M.ACH_LOG_MAX, fmt, ...)
end

local function unlock_log(fmt, ...)
  counted_log("unlock", M.ACH_UNLOCK_MAX, fmt, ...)
end

local function home_log(fmt, ...)
  counted_log("home", M.HOME_LOG_MAX, fmt, ...)
end

local function game_name()
  local game = rawget(_G, "KR_GAME")
  return tostring(M.CAMPAIGN_NAMES[game] or game)
end

-- The storage module and the slot it hands out now (the rally save), or nil.
local function rally_slot()
  local storage = package.loaded[M.STORAGE]
  if type(storage) ~= "table" or type(storage.load_slot) ~= "function" then return nil end
  local slot = storage:load_slot()
  if type(slot) ~= "table" then return nil end
  return storage, slot
end

-- ad's counter table: the rally save's lifetime counters, else A's own
-- counters of that period (level, wave..., reset by A's own handlers).
local function counter_of(self, ad)
  local period = ad.period or rawget(_G, "P_LIFETIME") or M.P_LIFETIME
  if period == (rawget(_G, "P_LIFETIME") or M.P_LIFETIME) then
    local _, slot = rally_slot()
    if not slot then return nil end
    if type(slot.achievement_counters) ~= "table" then slot.achievement_counters = {} end
    return slot.achievement_counters
  end
  local c = type(self) == "table" and type(self.counters) == "table" and self.counters[period]
  return type(c) == "table" and c or nil
end

local function finite(v)
  return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

local function progress(ad, c)
  ach_log("[ACHIEVE] %s %s progress %s/%s", game_name(), ad.name, tostring(c),
    tostring(ad.goal))
end

-- KR1's own achievements, after the original ran (so the click ones, SHEEP_KILLER and
-- CATCH_A_FISH, can be graded live): got has no result, so a new entry in A.ach is
-- "unlocked"; inc/flag/high return c, ad. A kill counter would fill the budget, so an
-- id's progress is info only HOME_PROGRESS_MAX times a store, then debug.
local function note_home(method, self, id, had, r1, r2)
  if type(id) ~= "string" then return end
  if method == "got" then
    if not had and type(self) == "table" and type(self.ach) == "table" and self.ach[id] then
      unlock_log("[ACHIEVE] KR1 %s unlocked", id)
    end
    return
  end
  if method == "lap_start" or type(r2) ~= "table" then return end
  fresh_budget()
  local n = (M._home_n[id] or 0) + 1
  M._home_n[id] = n
  if n > M.HOME_PROGRESS_MAX then
    log.debug("[ACHIEVE] KR1 %s progress %s/%s", id, tostring(r1), tostring(r2.goal))
    return
  end
  home_log("[ACHIEVE] KR1 %s progress %s/%s", id, tostring(r1), tostring(r2.goal))
end

-- all/achievements.lua's methods (got :88, flag :112, inc :154, high :215,
-- lap_start :262) on ad, the switched game's entry, with its return values,
-- so A's own *_check methods (:138, :176, :246) award through got here.
M.LEDGER = {}

function M.LEDGER.got(_, ad)
  local storage, slot = rally_slot()
  if not slot then return nil end
  if type(slot.achievements) ~= "table" then slot.achievements = {} end
  if slot.achievements[ad.name] then return nil end
  slot.achievements[ad.name] = true
  local ok, err = pcall(storage.save_slot, storage, slot)
  if not ok then log.error("[ACHIEVE] save failed: %s", tostring(err):sub(1, 120)) end
  unlock_log("[ACHIEVE] %s %s unlocked (its save, no Steam)", game_name(), ad.name)
  return nil
end

function M.LEDGER.inc(self, ad, value)
  value = value or 1
  local counter = finite(value) and counter_of(self, ad)
  if not counter then return nil end
  local c = (finite(counter[ad.name]) and counter[ad.name] or 0) + value
  counter[ad.name] = c
  progress(ad, c)
  return c, ad
end

function M.LEDGER.flag(self, ad, flag)
  local ok_bit, bit = pcall(require, "bit")
  local counter = ok_bit and finite(flag) and counter_of(self, ad)
  if not counter then return nil end
  local c = bit.bor(finite(counter[ad.name]) and counter[ad.name] or 0, flag)
  counter[ad.name] = c
  progress(ad, c)
  return c, ad
end

function M.LEDGER.high(self, ad, value)
  local counter = finite(value) and counter_of(self, ad)
  if not counter then return nil end
  local c = finite(counter[ad.name]) and counter[ad.name] or 0
  if c >= value then return nil end
  counter[ad.name] = value
  progress(ad, value)
  return value, ad
end

function M.LEDGER.lap_start(self, ad, ts)
  if ts == nil then
    local g = rawget(_G, "game")
    ts = type(g) == "table" and type(g.store) == "table" and g.store.tick_ts or nil
  end
  local counter = finite(ts) and counter_of(self, ad)
  if not counter then return nil end
  counter[ad.name] = ts
  return ts, ad
end

-- The ledger's answer for a switched call, or false when id is not the
-- switched game's own.
local function ledger_call(method, self, id, ...)
  if type(id) ~= "string" or type(M.LEDGER[method]) ~= "function" then return false end
  local ad = M.foreign_achievements(rawget(_G, "KR_GAME"))[id]
  if not ad then return false end
  local ok, r1, r2 = pcall(M.LEDGER[method], self, ad, ...)
  if not ok then
    log.error("[ACHIEVE] %s %s failed: %s", method, id, tostring(r1):sub(1, 120))
    return true
  end
  return true, r1, r2
end

-- A KR1 achievement method that does nothing while switched (but the
-- switched game's own ids, ledger_call); the original is kept on the
-- achievements module.
local function gate(A, method)
  local key = "_mp_fuse_original_" .. method
  if A[key] then return end
  A[key] = A[method]
  A[method] = function(self, id, ...)
    if not switched() then
      local had = method == "got" and type(self) == "table" and type(self.ach) == "table"
        and self.ach[id]
      local r1, r2 = A[key](self, id, ...)
      pcall(note_home, method, self, id, had, r1, r2)
      return r1, r2
    end
    local own, r1, r2 = ledger_call(method, self, id, ...)
    if own then return r1, r2 end
    local name = tostring(id)
    if not M.blocked[name] then
      M.blocked[name] = true
      log.info("achievement %s not counted: %s is not Linirea", tostring(id),
        tostring(rawget(_G, "KR_GAME")))
    end
    return nil
  end
end

-- Wraps each M.GATED method once. true when they are all wrapped.
function M.gate_achievements()
  local A = package.loaded["achievements"]
  if type(A) ~= "table" then return false end
  for _, method in ipairs(M.GATED) do
    if type(A[method]) ~= "function" then return false end
  end
  for _, method in ipairs(M.GATED) do gate(A, method) end
  return true
end

-- The director loads the map again (director.lua:624).
function M.go_map()
  local d = require("mod.coop.fuse_switch").director()
  d.next_item_args = {}
  d.next_item_name = "map"
end

-- Starts the switch to campaign. Returns true or nil, reason.
function M.request(campaign, go)
  local game = M.GAMES[campaign]
  if not game then return nil, "unknown campaign " .. tostring(campaign):sub(1, 20) end
  if game ~= "kr1" and not M.gate_achievements() then
    return nil, "no achievements module to gate"
  end
  return require("mod.coop.fuse_proof").request(game, go or M.go_map)
end

-- true once the switched map shows; false while waiting; nil, reason.
function M.poll()
  return require("mod.coop.fuse_proof").map_shown()
end

return M
