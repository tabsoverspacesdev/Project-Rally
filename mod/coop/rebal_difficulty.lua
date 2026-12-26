-- coop/rebal_difficulty.lua - difficulty presets. Pure and deterministic:
-- no game state, no logging, no globals.
--
-- Presets: casual 1, normal 2, veteran 3, each capped at the game's max;
-- impossible = the game's max with extra enemy HP and lives = max(3, N).
-- Classic Co-op is vanilla: hp_extra_mult 1.0 and the level's own lives.
-- KR1 is never given difficulty 4: it crashes the game.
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
