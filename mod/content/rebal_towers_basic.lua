-- TASK-712: ReBBBorn basic towers (tiers 1-3), pure data.
-- Source: docs/research/rebbb-balance-reference.md, sheet "Basic towers".
--   kr1 = sheet "KR1" (:9-25), kr2 = "KRF" (:26-45), kr3 = "KRO ReBBB" (:80-113).
--   ReBBB has no KR1/KRF basic section, so those are unchanged (towers-analysis :35).
-- Only the sheet's input columns are kept. Dropped as derived: DPS, DPS/100Gold,
-- EHP, KRO archer "Total" rows, the second artillery row (average AoE damage,
-- towers-analysis :104). KRV, KRC and KR5 rows are left out.
-- Template names are per game and the same strings repeat across games, so
-- always look up by game first. Names: decompiled/kr1/game_templates.lua
-- :945-1200 (kr1); kr2/kr3 per docs/research/tower-ability-matrix.md :158-288
-- (2026 decompiles; KRO artillery is tower_rock_thrower_N, kr3 GT:3735-3802).
-- No requires, no globals, no randomness.

local M = {}

M.META = {
  source = "ReBBBorn",
  game_scope = {"kr1", "kr2", "kr3"},
  typo_fixes = {},
  sheet = "Basic towers",
  -- Field meanings (all values are the sheet's own, not template values):
  --   price        cumulative gold to reach this tier (KR1 archer 70/180/340 =
  --                70 + 110 + 160), not the tower.price upgrade step.
  --   damage       average damage per hit with home-game star upgrades
  --                (KR1 arrow_1 4-6, avg 5, x1.1 = 5.5).
  --   damage_min/max  only where the sheet gives a range (KRO ReBBB mage note
  --                column, "4-6 => 5-7": the value after "=>").
  --   cooldown     seconds; for barracks the sheet's per-tower value
  --                (sheet DPS = soldier damage / cooldown).
  --   range        with star upgrades (KR1 archer 140 x1.21 = 169.4); for
  --                barracks the rally range, given for tier 1 only.
  --   aoe_radius   artillery "AOE" column.
  --   soldier      hp, armor, magic_armor (0-1), dodge (the sheet's third %
  --                column, 0 in all three games), respawn (s), damage (avg).
  --   ranged       KRO barracks soldier ranged attack (damage, cooldown).
  --   variants     KRO archer sub-rows (Obsidian Heads, Bloodletting Shots).
  price_is_cumulative = true,
  includes_star_upgrades = true,
}

M.GAMES = {"kr1", "kr2", "kr3"}

-- Stable iteration order per game (as the sheet lists the lines).
M.ORDER = {
  kr1 = {"tower_archer_1", "tower_archer_2", "tower_archer_3",
    "tower_mage_1", "tower_mage_2", "tower_mage_3",
    "tower_engineer_1", "tower_engineer_2", "tower_engineer_3",
    "tower_barrack_1", "tower_barrack_2", "tower_barrack_3"},
  kr2 = {"tower_archer_1", "tower_archer_2", "tower_archer_3",
    "tower_mage_1", "tower_mage_2", "tower_mage_3",
    "tower_engineer_1", "tower_engineer_2", "tower_engineer_3",
    "tower_barrack_1", "tower_barrack_2", "tower_barrack_3"},
  kr3 = {"tower_archer_1", "tower_archer_2", "tower_archer_3",
    "tower_mage_1", "tower_mage_2", "tower_mage_3",
    "tower_rock_thrower_1", "tower_rock_thrower_2", "tower_rock_thrower_3",
    "tower_barrack_1", "tower_barrack_2", "tower_barrack_3"},
}

M.TOWERS = {
  -- KR1 (sheet :9-25)
  kr1 = {
    tower_archer_1 = {price = 70, damage = 5.5, cooldown = 0.8, range = 169.4},
    tower_archer_2 = {price = 180, damage = 9.9, cooldown = 0.6, range = 193.6},
    tower_archer_3 = {price = 340, damage = 14.3, cooldown = 0.5, range = 217.8},
    tower_mage_1 = {price = 90, damage = 15.5, cooldown = 1.5, range = 154},
    tower_mage_2 = {price = 234, damage = 38.5, cooldown = 1.5, range = 176},
    tower_mage_3 = {price = 450, damage = 66, cooldown = 1.5, range = 198},
    tower_engineer_1 = {price = 112, damage = 17, cooldown = 3, range = 176,
      aoe_radius = 62.4},
    tower_engineer_2 = {price = 310, damage = 44, cooldown = 3, range = 176,
      aoe_radius = 62.4},
    tower_engineer_3 = {price = 598, damage = 66, cooldown = 3, range = 197.1,
      aoe_radius = 67.2},
    tower_barrack_1 = {price = 70, cooldown = 0.3333, range = 174,
      soldier = {hp = 60, armor = 0.10, magic_armor = 0, dodge = 0, respawn = 8,
        damage = 2}},
    tower_barrack_2 = {price = 180, cooldown = 0.3333,
      soldier = {hp = 120, armor = 0.25, magic_armor = 0, dodge = 0, respawn = 8,
        damage = 3.5}},
    tower_barrack_3 = {price = 340, cooldown = 0.3333,
      soldier = {hp = 180, armor = 0.40, magic_armor = 0, dodge = 0, respawn = 8,
        damage = 8}},
  },
  -- KRF (sheet :26-45)
  kr2 = {
    tower_archer_1 = {price = 60, damage = 7.7, cooldown = 0.8, range = 161.7},
    tower_archer_2 = {price = 160, damage = 12.65, cooldown = 0.6, range = 184.8},
    tower_archer_3 = {price = 310, damage = 17.6, cooldown = 0.5, range = 207.9},
    tower_mage_1 = {price = 100, damage = 14.5, cooldown = 1.5, range = 154},
    tower_mage_2 = {price = 260, damage = 37, cooldown = 1.5, range = 176},
    tower_mage_3 = {price = 500, damage = 63, cooldown = 1.5, range = 198},
    tower_engineer_1 = {price = 125, damage = 17, cooldown = 3, range = 176,
      aoe_radius = 62.4},
    tower_engineer_2 = {price = 345, damage = 44, cooldown = 3, range = 176,
      aoe_radius = 62.4},
    tower_engineer_3 = {price = 665, damage = 66, cooldown = 3, range = 197.1,
      aoe_radius = 67.2},
    tower_barrack_1 = {price = 70, cooldown = 0.3333, range = 174,
      soldier = {hp = 55, armor = 0.20, magic_armor = 0, dodge = 0, respawn = 8,
        damage = 2}},
    tower_barrack_2 = {price = 180, cooldown = 0.3333,
      soldier = {hp = 110, armor = 0.35, magic_armor = 0, dodge = 0, respawn = 8,
        damage = 3.5}},
    tower_barrack_3 = {price = 340, cooldown = 0.3333,
      soldier = {hp = 165, armor = 0.50, magic_armor = 0, dodge = 0, respawn = 8,
        damage = 8}},
  },
  -- KRO ReBBB (sheet :80-113)
  kr3 = {
    tower_archer_1 = {price = 70, damage = 4.5, cooldown = 0.7, range = 176,
      variants = {
        obsidian_heads = {damage = 6, cooldown = 0.7},
        bloodletting_shots = {damage = 23, cooldown = 4.667},
        bloodletting_shots_obsidian_heads = {damage = 23, cooldown = 4.667},
      }},
    tower_archer_2 = {price = 180, damage = 7.5, cooldown = 0.6, range = 198,
      variants = {
        obsidian_heads = {damage = 10, cooldown = 0.6},
        bloodletting_shots = {damage = 23, cooldown = 4},
        bloodletting_shots_obsidian_heads = {damage = 23, cooldown = 4},
      }},
    tower_archer_3 = {price = 340, damage = 9, cooldown = 0.4, range = 220,
      variants = {
        obsidian_heads = {damage = 12, cooldown = 0.4},
        bloodletting_shots = {damage = 29.57, cooldown = 2.667},
        bloodletting_shots_obsidian_heads = {damage = 46, cooldown = 2.667},
      }},
    tower_mage_1 = {price = 100, damage = 16.5, damage_min = 5, damage_max = 7,
      cooldown = 1.5, range = 154.3},
    tower_mage_2 = {price = 260, damage = 37.4, damage_min = 11, damage_max = 18,
      cooldown = 1.5, range = 176.4},
    tower_mage_3 = {price = 510, damage = 67.1, damage_min = 20, damage_max = 33,
      cooldown = 1.5, range = 198.4},
    tower_rock_thrower_1 = {price = 125, damage = 14, cooldown = 3, range = 165,
      aoe_radius = 66},
    tower_rock_thrower_2 = {price = 345, damage = 33, cooldown = 3, range = 187,
      aoe_radius = 66},
    tower_rock_thrower_3 = {price = 665, damage = 56, cooldown = 3, range = 209,
      aoe_radius = 66},
    tower_barrack_1 = {price = 90, cooldown = 0.3333, range = 159.5,
      soldier = {hp = 50, armor = 0.40, magic_armor = 0, dodge = 0, respawn = 12,
        damage = 3.5}},
    tower_barrack_2 = {price = 234, cooldown = 0.3333,
      soldier = {hp = 90, armor = 0.50, magic_armor = 0, dodge = 0, respawn = 12,
        damage = 7},
      ranged = {damage = 5, cooldown = 0.5667}},
    tower_barrack_3 = {price = 459, cooldown = 0.3333,
      soldier = {hp = 140, armor = 0.60, magic_armor = 0, dodge = 0, respawn = 12,
        damage = 12},
      ranged = {damage = 10, cooldown = 0.5667}},
  },
}

-- Template fields for mod/coop/rebal_towers.lua (Wave 16B). PATCH has no game
-- key: a row lands on whatever game's template has that name. The M.TOWERS
-- rows above, taken back to template units (star upgrades and upgrade
-- discounts removed), equal vanilla in all three games except two KRO ReBBB
-- changes, so only those are written. Rows under a name more than one game
-- uses (tower_archer_N, tower_mage_N, tower_barrack_N, arrow_N, soldier_*)
-- would break the other games' towers (KR1 archer range 140 is 160 in KRO),
-- so none is here; they are all vanilla anyway.
-- Checked against kr3 game_templates.lua (2026, scratch decompile); the names
-- below exist only in KRO (0 hits in KR1 and KRF game_templates).
--   bolt_elves_N  kr3 GT:15304/15311/15316, vanilla 4-6, 9-15, 17-28. The
--     sheet's mage note gives the new range itself ("4-6 => 5-7"), so its
--     min/max are used as given, not scaled from the average column.
--   soldier_barrack_N  kr3 GT:4314 sets health.dead_lifetime = 14 (barracks
--     respawn, all/scripts.lua:1868); _2 and _3 copy it (entity_db copy()).
--     Sheet: KRO 14s, KRO ReBBB 12s.
M.PATCH = {
  bolt_elves_1 = {["bullet.damage_min"] = 5, ["bullet.damage_max"] = 7},
  bolt_elves_2 = {["bullet.damage_min"] = 11, ["bullet.damage_max"] = 18},
  bolt_elves_3 = {["bullet.damage_min"] = 20, ["bullet.damage_max"] = 33},
  soldier_barrack_1 = {["health.dead_lifetime"] = 12},
  soldier_barrack_2 = {["health.dead_lifetime"] = 12},
  soldier_barrack_3 = {["health.dead_lifetime"] = 12},
}

-- Each basic tower's bullet or soldier template in every game that has the
-- tower name (attacks.list[1].bullet / barrack.soldier_type; KR1 GT:945-1200,
-- KRF GT:1187-1902, KRO GT:2818-4050). A part with no PATCH row writes nothing.
M.SUBS = {
  tower_archer_1 = {"arrow_1"},
  tower_archer_2 = {"arrow_2"},
  tower_archer_3 = {"arrow_3"},
  tower_mage_1 = {"bolt_1", "bolt_elves_1"},
  tower_mage_2 = {"bolt_2", "bolt_elves_2"},
  tower_mage_3 = {"bolt_3", "bolt_elves_3"},
  tower_engineer_1 = {"bomb"},
  tower_engineer_2 = {"bomb_dynamite"},
  tower_engineer_3 = {"bomb_black"},
  tower_rock_thrower_1 = {"rock_1"},
  tower_rock_thrower_2 = {"rock_2"},
  tower_rock_thrower_3 = {"rock_3"},
  tower_barrack_1 = {"soldier_militia", "soldier_barrack_1"},
  tower_barrack_2 = {"soldier_footmen", "soldier_barrack_2"},
  tower_barrack_3 = {"soldier_knight", "soldier_barrack_3"},
}

-- Returns the row for a game ("kr1"/"kr2"/"kr3") and template name, or nil.
function M.get(game, template_name)
  local g = M.TOWERS[game]
  return g and g[template_name] or nil
end

return M
