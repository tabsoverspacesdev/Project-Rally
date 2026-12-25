-- coop/rebal_difficulty.lua - difficulty presets (TASK-712;
-- docs/design/multiplayer-2p-to-6p-rebalance-plan.md section 3.7,
-- docs/design/coop-difficulty.md rule 3).
--
-- Pure and deterministic: no game state, no logging, no globals. The caller
-- passes the running game's facts (game_profile.game() and
-- game_profile.max_difficulty()) and logs a refusal itself.
--
-- API:
--   M.validate(name)          -> preset, ok. preset is "casual" | "normal" |
--                                "veteran" | "impossible"; anything else
--                                (non-string, unknown, too long) gives
--                                "normal", false.
--   M.engine_cap(max, game)   -> the highest difficulty the game may be given:
--                                max when it is a whole number in 1..4, else 3;
--                                never above 3 in KR1 (difficulty 4 crashes it,
--                                difficulty.lua:51).
--   M.resolve(name, opts)     -> { preset, engine_difficulty, hp_extra_mult,
--                                lives }, ok. opts: max_difficulty (GS),
--                                game ("kr1" | "kr2" | "kr3"), players (N),
--                                classic (true = Classic Co-op).
--
-- Presets: casual 1, normal 2, veteran 3, each capped at the game's max;
-- impossible = the game's max x an extra 1.15 on enemy HP, with
-- lives = max(3, N). Classic Co-op is vanilla: the same engine difficulty,
-- hp_extra_mult 1.0 and lives nil (the level's own lives stay).
local M = {}

M.CASUAL, M.NORMAL, M.VETERAN, M.IMPOSSIBLE = "casual", "normal", "veteran", "impossible"
M.DEFAULT = M.NORMAL
M.IMPOSSIBLE_HP_MULT = 1.15
M.MIN_LIVES = 3
M.KR1_MAX = 3          -- kr1/game_settings.lua:8 GS.max_difficulty = DIFFICULTY_HARD
M.TOP_DIFFICULTY = 4   -- all/constants.lua:351 DIFFICULTY_IMPOSSIBLE
M.MAX_PLAYERS = 8      -- lockstep MAX_PLAYERS

-- Engine difficulty asked for by each capped preset (all/constants.lua:348-350).
local WANT = { casual = 1, normal = 2, veteran = 3 }

-- NaN fails every comparison, so it is never in range.
local function whole_in(v, lo, hi)
  return type(v) == "number" and v >= lo and v <= hi and v == math.floor(v)
end

function M.validate(name)
  if type(name) ~= "string" then return M.DEFAULT, false end
  local key = string.lower(name)
  if WANT[key] or key == M.IMPOSSIBLE then return key, true end
  return M.DEFAULT, false
end

function M.engine_cap(max, game)
  local cap = whole_in(max, 1, M.TOP_DIFFICULTY) and max or M.KR1_MAX
  if game == "kr1" and cap > M.KR1_MAX then cap = M.KR1_MAX end
  return cap
end

local function players(n)
  if whole_in(n, 1, M.MAX_PLAYERS) then return n end
  if type(n) == "number" and n > M.MAX_PLAYERS then return M.MAX_PLAYERS end
  return 1
end

function M.resolve(name, opts)
  if type(opts) ~= "table" then opts = {} end
  local preset, ok = M.validate(name)
  local cap = M.engine_cap(opts.max_difficulty, opts.game)
  local out = { preset = preset }
  if preset == M.IMPOSSIBLE then
    out.engine_difficulty = cap
  else
    out.engine_difficulty = math.min(WANT[preset], cap)
  end
  if opts.classic == true then
    out.hp_extra_mult = 1.0
  elseif preset == M.IMPOSSIBLE then
    out.hp_extra_mult = M.IMPOSSIBLE_HP_MULT
    out.lives = math.max(M.MIN_LIVES, players(opts.players))
  else
    out.hp_extra_mult = 1.0
  end
  return out, ok
end

return M
