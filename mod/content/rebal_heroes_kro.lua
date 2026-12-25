-- TASK-712: Origins (KRO) hero rebalance data, Option A (owner approved 2026-12-23).
-- Source: docs/research/rebbb-origins-hero-proposal.md section 5.
-- Pure data, no engine access. Nothing applies it yet; a hook that copies
-- `level_stats` into a live hero template belongs to the software engineer.
--
-- Lever: the hero's BASIC attack damage (level_stats.*_damage_min/max, levels 1..10)
-- times k. Skills, spells, HP, armor and cooldowns stay vanilla.
-- Vanilla arrays are the 2026 KRO game_templates.lua (decompiled 2026-12-22, GT line
-- of each hero's register_t given below).
--
-- Rounding: k is kept as whole percent (mult_pct) and every value is
-- floor((v * mult_pct + 50) / 100) in integer math, so 25 x 1.90 = 47.5 -> 48 on
-- every machine (no float half-way drift). Level-10 results equal section 5's table.

local M = {}

M.task = "TASK-712"
M.option = "A"
M.levels = 10

local PCT = 100
local HALF = 50

-- Below-band heroes: buffed. `vanilla` lists the exact level_stats keys scaled.
local BUFFED = {
  hero_xin = { gt = 7405, mult_pct = 190, kind = "melee",
    vanilla = {
      melee_damage_min = { 10, 11, 13, 15, 17, 19, 20, 22, 24, 25 },
      melee_damage_max = { 14, 17, 20, 23, 25, 28, 31, 33, 36, 40 },
    } },
  hero_elves_denas = { gt = 5554, mult_pct = 163, kind = "melee",
    vanilla = {
      melee_damage_min = { 10, 11, 12, 14, 15, 17, 18, 20, 21, 23 },
      melee_damage_max = { 14, 17, 19, 21, 23, 25, 27, 30, 32, 34 },
    } },
  hero_lynn = { gt = 9575, mult_pct = 146, kind = "melee",
    vanilla = {
      melee_damage_min = { 10, 11, 13, 14, 16, 18, 19, 21, 22, 24 },
      melee_damage_max = { 14, 17, 19, 22, 24, 26, 29, 31, 34, 36 },
    } },
  -- Rag's melee (area smash) stays vanilla; only the ranged basic attack is scaled.
  hero_rag = { gt = 8024, mult_pct = 134, kind = "ranged",
    vanilla = {
      ranged_damage_min = { 8, 9, 10, 12, 13, 14, 15, 16, 18, 19 },
      ranged_damage_max = { 12, 14, 16, 17, 19, 21, 23, 25, 26, 28 },
    } },
  hero_bravebark = { gt = 7114, mult_pct = 122, kind = "melee",
    vanilla = {
      melee_damage_min = { 19, 22, 26, 29, 32, 35, 38, 42, 45, 48 },
      melee_damage_max = { 29, 34, 38, 43, 48, 53, 58, 62, 67, 72 },
    } },
  hero_lilith = { gt = 8970, mult_pct = 125, kind = "melee+ranged",
    vanilla = {
      melee_damage_min = { 10, 10, 11, 12, 13, 14, 14, 15, 16, 17 },
      melee_damage_max = { 14, 16, 17, 18, 19, 20, 22, 23, 24, 25 },
      ranged_damage_min = { 10, 10, 11, 12, 13, 14, 14, 15, 16, 17 },
      ranged_damage_max = { 14, 16, 17, 18, 19, 20, 22, 23, 24, 25 },
    } },
  -- Arivan's melee stays vanilla; only the ranged basic attack is scaled.
  hero_arivan = { gt = 5901, mult_pct = 120, kind = "ranged",
    vanilla = {
      ranged_damage_min = { 9, 10, 11, 12, 14, 15, 16, 17, 18, 19 },
      ranged_damage_max = { 27, 30, 34, 37, 41, 44, 47, 51, 54, 57 },
    } },
}

-- On or above the band under Option A: vanilla, no cuts.
local VANILLA = {
  "hero_wilbur", "hero_faustus", "hero_phoenix", "hero_elves_archer", "hero_regson",
  "hero_bruce", "hero_durax", "hero_veznan", "hero_catha",
}

local function scale(v, pct)
  return math.floor((v * pct + HALF) / PCT)
end

-- Fixed iteration order so any consumer walks the same sequence on host and client.
M.order = {
  "hero_xin", "hero_elves_denas", "hero_lynn", "hero_rag", "hero_bravebark",
  "hero_lilith", "hero_arivan",
  "hero_wilbur", "hero_faustus", "hero_phoenix", "hero_elves_archer", "hero_regson",
  "hero_bruce", "hero_durax", "hero_veznan", "hero_catha",
}

local STAT_ORDER = {
  "melee_damage_min", "melee_damage_max", "ranged_damage_min", "ranged_damage_max",
}

M.heroes = {}

for _, name in ipairs(M.order) do
  local b = BUFFED[name]
  if b then
    local stats, keys = {}, {}
    for _, key in ipairs(STAT_ORDER) do
      local src = b.vanilla[key]
      if src then
        local out = {}
        for lvl = 1, M.levels do
          out[lvl] = scale(src[lvl], b.mult_pct)
        end
        stats[key] = out
        keys[#keys + 1] = key
      end
    end
    M.heroes[name] = {
      buffed = true,
      mult = b.mult_pct / PCT,
      mult_pct = b.mult_pct,
      kind = b.kind,
      gt_line = b.gt,
      keys = keys,
      vanilla = b.vanilla,
      level_stats = stats,
    }
  end
end

for _, name in ipairs(VANILLA) do
  M.heroes[name] = { buffed = false, mult = 1.0, mult_pct = PCT, keys = {}, level_stats = {} }
end

-- level_stats value for a hero/key/level after rebalance, or nil when the key is
-- not scaled (caller keeps its vanilla value).
function M.get(name, key, lvl)
  local h = M.heroes[name]
  local t = h and h.level_stats[key]
  return t and t[lvl] or nil
end

return M
