-- ReBBBorn balance inputs for the 8 Kingdom Rush (KR1) tier-4 towers
-- (TASK-712, step 3.1). Pure data: no requires, no globals, no game calls.
--
-- Source: docs/research/rebbb-balance-reference.md, sheet "All Towers ReBBB"
-- (lines 851-1335); `line` fields point at the sheet row. Cross-checked with
-- docs/research/rebbb-towers-analysis.md section 2 (KR1 table) and the KR1
-- templates in decompiled/kr1/game_templates.lua; `tpl` notes name the
-- template field each value maps to (2021 decompile line numbers).
--
-- Only the sheet's INPUT cells are copied. Never copied: the DPS, DPS/100Gold
-- and Total columns, the EHP column and rows, the "w/ ...", "T1/T3 instakill
-- per second", "Average damage", "Aoe DPS", "Single target DPS" rows, and the
-- "Poison Arrows" 3-target row (it is the 1-target row times an assumed 3).
--
-- Sheet totals on record (none is stored as a value; `tree_parts` lists the
-- input prices a reader may sum):
--   Rangers Total says 2445 (line 860); 570 + 600 + 675 = 1845. Typo fixed.
--   Big Bertha Total 1295 (line 1064) is 958 + 337 and leaves out Cluster 411
--     (the vanilla sheet line 497 does the same); parts add to 1706.
--   Barbarian Total 1770 (line 1162) = 570 + 400 + 350 + 450: it leaves out
--     Hunting Nets, which has no KR1 template (see `skipped` below).
--
-- Price basis (checked against decompiled/kr1/upgrades.lua):
--   tower price = the whole build tree, tier 1 to tier 4 (archer and barrack
--     70 + 110 + 160 + 230 = 570). Mage and engineer trees include the full
--     upgrade discounts: mage_hermetic_study 0.9 (upgrades.lua:126) and
--     engineer_field_logistics 0.9 (:161), so the sheet's 720 = 0.9 * 800.
--   ability price = the full cost of all its tiers (price_base + price_inc
--     per later tier, all-desktop/game_gui.lua:6775). BFG and Tesla powers
--     include engineer_industrialization 0.75 (upgrades.lua:168, :609-610).
--   price_cumulative (Elemental only): the sheet gives one row per tier.
--
-- Conventions:
--   tier arrays are {tier 1, tier 2, tier 3}; `false` marks an empty cell.
--   damage is the sheet's average per hit (the sheet has no min/max cells;
--   the templates' damage_min/damage_max are not in the sheet).
--   percentages are fractions (60% -> 0.6). Times are seconds.
--   unit stats come from "Health Armor MR Dodge Respawn" cells
--   (legend at rebbb-balance-reference.md:1427).
--   changed: the fields ReBBB changes from the vanilla sheet (lines 195-849).

local M = {}

M.SOURCE = "docs/research/rebbb-balance-reference.md#All Towers ReBBB"
M.GAME = "kr1"

M.TOWERS = {
  {
    template = "tower_ranger", sheet_name = "Rangers Hideout", line = 855,
    damage = 17.6, cooldown = 0.4, price = 570,
    tree_parts = {570, 600, 675},
    abilities = {
      -- tpl: powers.poison (price_base 250 / inc 250, :1489-1491);
      -- mod_ranger_poison dps.damage_inc 5 per tier, every 1 s (:9698).
      {key = "poison", sheet_name = "Poison Arrows", line = 857,
        damage_per_target = {5, 10, 15}, cooldown = 1, price = 600,
        changed = {"price"}},
      -- tpl: powers.thorn (300 / 150, :1494-1497), aura_ranger_thorn.
      {key = "thorn", sheet_name = "Wrath of the Forest", line = 858,
        damage = {160, 480, 960}, cooldown = 9.133, price = 675,
        stun_duration = {1, 2, 3}, changed = {"price"},
        note = "1/2/3s Stun"},
    },
  },
  {
    template = "tower_musketeer", sheet_name = "Musketeers", line = 861,
    damage = 60.5, cooldown = 1.5, price = 570, changed = {"damage"},
    tree_parts = {570, 750, 900},
    abilities = {
      -- tpl: powers.sniper (250 / 250, :1552-1557); attacks.list[2]
      -- cooldown 14 (:1620). hp_fraction is the sheet's "average health
      -- damage" per shot (vanilla line 206). The Instant Kills sheet says
      -- 675 for this price (line 1389); this file follows All Towers ReBBB.
      {key = "sniper", sheet_name = "Sniper Shot", line = 862,
        hp_fraction = {0.36, 0.64, 0.84}, cooldown = 14, price = 750},
      -- tpl: powers.shrapnel (300 / 300), attacks.list[4] cooldown 9.
      {key = "shrapnel", sheet_name = "Shrapnel Shot", line = 863,
        damage = {240, 480, 720}, cooldown = 9, price = 900},
    },
  },
  {
    template = "tower_paladin", sheet_name = "Holy Order", line = 1141,
    unit = {hp = 240, armor = 0.6, magic_armor = 0, dodge = 0, respawn = 11},
    damage = 15, cooldown = 0.4767, price = 570,
    tree_parts = {570, 450, 250, 520},
    abilities = {
      -- tpl: powers.healing (150 / 150, :1653-1655).
      {key = "healing", sheet_name = "Healing Light", line = 1142,
        heal = {50, 100, 150}, heal_per_second = {5, 10, 15},
        cooldown = 10, price = 450, note = "Does not remove poison"},
      -- tpl: powers.shield (250, max_level 1, :1657-1660); soldier_paladin
      -- health.armor_inc 0.15.
      {key = "shield", sheet_name = "Shield of Valor", line = 1144,
        armor_inc = 0.15, price = 250},
      -- tpl: powers.holystrike (220 / 150, :1662-1666); soldier_paladin
      -- melee.attacks[3]. 3.178 is the sheet's average cooldown (vanilla
      -- 4.767, line 616); the sheet gives no chance cell.
      {key = "holystrike", sheet_name = "Holy Strike", line = 1147,
        damage = {35, 70, 105}, cooldown = 3.178, price = 520,
        damage_type = "true", changed = {"cooldown", "damage_type"},
        note = "Physical damage => True damage"},
    },
  },
  {
    template = "tower_barbarian", sheet_name = "Barbarian Mead Hall",
    line = 1151,
    unit = {hp = 391, armor = 0.1, magic_armor = 0, dodge = 0, respawn = 8},
    damage = 20, cooldown = 0.4567, price = 570, speed = 85,
    changed = {"hp", "speed"}, tree_parts = {570, 400, 350, 450},
    abilities = {
      -- tpl: powers.throwing (200 / 100, :1698-1702); axe_barbarian.
      {key = "throwing", sheet_name = "Throwing Axes", line = 1152,
        damage = {38, 48, 58}, cooldown = 1.157, price = 400},
      -- tpl: powers.twister (150 / 100, :1694-1696); soldier_barbarian
      -- melee.attacks[2] chance 0.1 / chance_inc 0.05.
      {key = "twister", sheet_name = "Whirlwind Attack", line = 1155,
        damage = {40, 60, 80}, chance = {0.2, 0.25, 0.3}, cooldown = 1.522,
        price = 350, changed = {"damage", "chance", "cooldown"}},
      -- tpl: powers.dual (300 / 100, :1689-1693); melee damage_inc 10.
      {key = "dual", sheet_name = "More Axes", line = 1159,
        damage_inc = {10, 20, 30}, cooldown = 0.4567, price = 450,
        changed = {"price"}},
    },
    -- Rows with no KR1 template: an importer logs them and skips them
    -- (design doc 3.1 item 2). KR1 has 3 barbarian powers (:1689-1702).
    skipped = {
      {sheet_name = "Hunting Nets", line = 1154,
        tier_values = {0.45, 0.6, 0.75}, cooldown = 1, price = 300,
        note = "Slows flying enemies"},
    },
  },
  {
    template = "tower_arcane_wizard", sheet_name = "Arcane Wizard", line = 949,
    damage = 135.5, cooldown = 2, price = 720, changed = {"damage"},
    tree_parts = {720, 750, 500},
    abilities = {
      -- tpl: powers.disintegrate (350 / 200, cooldown_base 22 / inc -2,
      -- :1215-1219); attacks.list[2].
      {key = "disintegrate", sheet_name = "Death Ray", line = 950,
        cooldown = {20, 18, 16}, price = 750},
      -- tpl: powers.teleport (300 / 100, max_count_base 3 / inc 1,
      -- :1222-1226); aura_teleport_arcane aura.radius 32.5 (:9101);
      -- mod_teleport_arcane max_times_applied 3 (:9778).
      {key = "teleport", sheet_name = "Teleport", line = 953,
        max_count = {4, 5, 6}, cooldown = 10, price = 500, radius = 50,
        max_times_applied = 4, changed = {"radius", "max_times_applied"},
        note = "Radius 32.5 => 50 Max times applied 3 => 4"},
    },
  },
  {
    template = "tower_sorcerer", sheet_name = "Sorcerer", line = 955,
    damage = 69.5, cooldown = 1.5, price = 765, changed = {"price"},
    tree_parts = {765, 600, 650},
    note = "Curse halves physical armor",
    abilities = {
      -- tpl: powers.polymorph (300 / 150, cooldown_base 22 / inc -2,
      -- :1297-1303); attacks.list[2].
      {key = "polymorph", sheet_name = "Polymorph", line = 958,
        cooldown = {24, 22, 20}, price = 600, changed = {"cooldown"}},
      -- tpl: powers.elemental (350 / 150, :1304-1306); soldier_elemental
      -- (:1920) health.hp_max/armor, dead_lifetime 8, melee cooldown 2.
      {key = "elemental", sheet_name = "Elemental", line = 961,
        hp = {600, 700, 800}, armor = {0.4, 0.5, 0.6}, magic_armor = 0,
        dodge = 0, respawn = 12, damage = {40, 50, 60}, cooldown = 2,
        price_cumulative = {350, 500, 650}, price = 650,
        changed = {"respawn"}},
    },
  },
  {
    template = "tower_bfg", sheet_name = "500mm Big Bertha", line = 1055,
    damage = 132, cooldown = 3.65, price = 958, radius = 75,
    changed = {"damage", "radius"}, tree_parts = {958, 337, 411},
    note = "Radius 67.5 => 75",
    abilities = {
      -- tpl: powers.missile (250 / 100, range_inc_factor 0.2, damage_inc
      -- 40, :1379-1384); missile_bfg damage_radius 41.25; attacks.list[2]
      -- cooldown_mixed 14.1 / cooldown_flying 6.5 (:1415-1417).
      {key = "missile", sheet_name = "Dragonbreath Launcher", line = 1057,
        damage = {140, 180, 220}, cooldown = 14.1, cooldown_flying = 6.5,
        price = 337, radius = 65, range_factor = {1.25, 1.5, 1.75},
        changed = {"radius", "range_factor"},
        note = "Radius 41.25 => 65"},
      -- tpl: powers.cluster (250 / 150, fragment_count_base 1 / inc 2,
      -- :1385-1390); attacks.list[3] cooldown 17 (:1425);
      -- bomb_bfg_fragment.
      {key = "cluster", sheet_name = "Cluster Launcher Xtreme", line = 1062,
        damage = {80, 80, 80}, cooldown = 15, price = 411,
        fragment_count = {5, 7, 9}, changed = {"cooldown", "fragment_count"},
        note = "Smart Targeting"},
    },
  },
  {
    template = "tower_tesla", sheet_name = "Tesla x104", line = 1065,
    damage = 234, cooldown = 2.2, price = 935, tree_parts = {935, 373, 374},
    -- tpl: ray_tesla bounce_damage_factor 0.5 (:8822). The factors are the
    -- sheet's note, in bounce order.
    bounce_damage_factors = {1, 0.75, 0.5}, changed = {"bounce_damage_factors"},
    note = "Main attack deals 100%/75%/50% damage without Smart Targeting",
    abilities = {
      -- tpl: powers.overcharge (250 / 125, :1449-1451);
      -- aura_tesla_overcharge damage_inc 10 (:9121).
      {key = "overcharge", sheet_name = "Overcharge", line = 1066,
        damage = {15, 20, 25}, cooldown = 2.2, price = 373,
        changed = {"damage"}},
      -- tpl: powers.bolt (250 / 250, max_level 2, jumps_base 3 / inc 1,
      -- :1441-1448); ray_tesla bounces_lvl.
      {key = "bolt", sheet_name = "Supercharged Bolt", line = 1067,
        damage = {false, 78, 156}, cooldown = 2.2, price = 374,
        max_targets = {false, 4, 5}},
    },
  },
}

-- Lookup by template name, built from the ordered list above.
M.BY_TEMPLATE = {}
for i = 1, #M.TOWERS do
  M.BY_TEMPLATE[M.TOWERS[i].template] = M.TOWERS[i]
end

-- Template paths for mod/coop/rebal_towers.lua (Wave 16B). Only the fields
-- ReBBB changes; every other field keeps its vanilla value. Values are in
-- template units, before KR1's star upgrades (the pass runs before
-- UP:patch_templates, rebal-engine-field-map.md section 5). Each comment
-- gives the vanilla value (decompiled/kr1/game_templates.lua line) and the
-- upgraded result that matches the sheet (decompiled/kr1/upgrades.lua).
--
-- The sheet gives one total price per ability. Its price_base/price_inc split
-- is not in the sheet: base and inc are scaled by the total's ratio, or when
-- that is not whole gold, the change is spread evenly over the 3 tiers
-- (cost = price_base + 2 * price_inc, all-desktop/game_gui.lua:6775).
-- min/max damage: both scaled by the sheet's ratio and rounded so the average
-- after upgrades equals the sheet exactly.
local DAMAGE_TRUE = 1  -- all/constants.lua:126 (DAMAGE_PHYSICAL is 2)

M.PATCH = {
  -- Rangers Hideout: Poison Arrows 750 -> 600 (250/250 :1489, x0.8);
  -- Wrath of the Forest 600 -> 675 (300/150 :1494, +25 per tier).
  tower_ranger = {
    ["powers.poison.price_base"] = 200,
    ["powers.poison.price_inc"] = 200,
    ["powers.thorn.price_base"] = 325,
    ["powers.thorn.price_inc"] = 175,
  },
  -- Musketeers 55 -> 60.5: shotgun_musketeer 35-65 (:8877) -> 38-72, average
  -- 55, x1.1 for archer_precision's 10% double damage (upgrades.lua:66-69).
  -- The sniper bullets copied 35-65 at template build and stay vanilla.
  shotgun_musketeer = {
    ["bullet.damage_min"] = 38,
    ["bullet.damage_max"] = 72,
  },
  -- Holy Strike: physical -> true damage; chance 0.1 -> 0.15 (:1974 attacks[3]),
  -- the sheet's average cooldown 0.4767 / 0.15 = 3.178 (vanilla / 0.1 = 4.767).
  soldier_paladin = {
    ["melee.attacks.3.chance"] = 0.15,
    ["melee.attacks.3.damage_type"] = DAMAGE_TRUE,
  },
  -- More Axes 500 -> 450 (300/100 :1689, x0.9).
  tower_barbarian = {
    ["powers.dual.price_base"] = 270,
    ["powers.dual.price_inc"] = 90,
  },
  -- Barbarian (:2038): hp 250 -> 325, which barrack_survival 1.1 and
  -- survival_2 1.0909 (km.round, upgrades.lua:367/397) make 391 (vanilla 300);
  -- speed 75 -> 85 (no upgrade touches it). Whirlwind attacks[2]: chance
  -- 0.1 -> 0.15 (+0.05 per level: 0.2/0.25/0.3); damage_inc 15 -> 20 (10-30 +
  -- inc per level, script_utils.lua:2268: 40/60/80 average).
  soldier_barbarian = {
    ["health.hp_max"] = 325,
    ["motion.max_speed"] = 85,
    ["melee.attacks.2.chance"] = 0.15,
    ["melee.attacks.2.damage_inc"] = 20,
  },
  -- Arcane Wizard 124.5 -> 135.5: mod_ray_arcane dps 76-140 (:9744) -> 83-152;
  -- mage_empowered_magic ceil(x1.15) (upgrades.lua:515) makes 96-175.
  mod_ray_arcane = {
    ["dps.damage_min"] = 83,
    ["dps.damage_max"] = 152,
  },
  -- Teleport radius 32.5 -> 50 (:9101), max times applied 3 -> 4 (:9778).
  aura_teleport_arcane = {
    ["aura.radius"] = 50,
  },
  mod_teleport_arcane = {
    ["max_times_applied"] = 4,
  },
  -- Sorcerer tree 720 -> 765: tower 300 -> 350 (:1282); mage_hermetic_study
  -- ceil(x0.9) (upgrades.lua:498) makes 315, 90 + 144 + 216 + 315 = 765.
  -- Polymorph 20/18/16 -> 24/22/20 s: cooldown_base 22 -> 26 (cooldown =
  -- base + inc * level, game_scripts.lua:561); attacks.list[2] keeps the
  -- level 1 value like vanilla (20 -> 24).
  tower_sorcerer = {
    ["tower.price"] = 350,
    ["powers.polymorph.cooldown_base"] = 26,
    ["attacks.list.2.cooldown"] = 24,
  },
  -- Elemental respawn 8 -> 12 s (:1920; not in the barrack upgrade list).
  soldier_elemental = {
    ["health.dead_lifetime"] = 12,
  },
  -- Big Bertha: Dragonbreath range x1.2/1.4/1.6 -> x1.25/1.5/1.75
  -- (range_base * (1 + factor * level), game_scripts.lua:740); Cluster
  -- bomblets 3/5/7 -> 5/7/9 (base + 2 * level, :797), cooldown 17 -> 15.
  tower_bfg = {
    ["powers.missile.range_inc_factor"] = 0.25,
    ["powers.cluster.fragment_count_base"] = 3,
    ["attacks.list.3.cooldown"] = 15,
  },
  -- Bertha 110 -> 132 (the sheet's value is the max after
  -- engineer_concentrated_fire floor(x1.1), upgrades.lua:569): 50-100 (:8595)
  -- -> 60-120, upgraded 66-132; radius 67.5 -> 75.
  bomb_bfg = {
    ["bullet.damage_min"] = 60,
    ["bullet.damage_max"] = 120,
    ["bullet.damage_radius"] = 75,
  },
  -- Dragonbreath radius 41.25 -> 65 (:8748).
  missile_bfg = {
    ["bullet.damage_radius"] = 65,
  },
  -- Tesla hits 100%/75%/50% without engineer_efficiency (that upgrade makes
  -- every hit 100%, game_scripts.lua:6982): factor 0.5 -> 1, inc 0 -> -0.25,
  -- min 0.5 kept (next = max(factor + inc, min), :7027).
  ray_tesla = {
    ["bounce_damage_factor"] = 1,
    ["bounce_damage_factor_inc"] = -0.25,
  },
  -- Overcharge 15/25/35 -> 15/20/25: aura 0-10 + 10 per level (:9121) ->
  -- 5-15 + 5 per level (script_utils.lua:418 create_attack_damage).
  aura_tesla_overcharge = {
    ["aura.damage_min"] = 5,
    ["aura.damage_max"] = 15,
    ["aura.damage_inc"] = 5,
  },
}

-- Each tower's patched sub-templates (apply_one applies them with the tower).
M.SUBS = {
  tower_ranger = {},
  tower_musketeer = {"shotgun_musketeer"},
  tower_paladin = {"soldier_paladin"},
  tower_barbarian = {"soldier_barbarian"},
  tower_arcane_wizard = {"mod_ray_arcane", "aura_teleport_arcane", "mod_teleport_arcane"},
  tower_sorcerer = {"soldier_elemental"},
  tower_bfg = {"bomb_bfg", "missile_bfg"},
  tower_tesla = {"ray_tesla", "aura_tesla_overcharge"},
}

-- Sheet tree Totals. Left empty on purpose: rebal_towers.lua sums only the
-- parts' tower.price, and every KR1 Total includes ability prices (powers.*
-- price_base/price_inc), which no template's tower.price holds. A Rangers row
-- here would log parts=570 (archer 70+110+160 + ranger 230), not 1845
-- (570 + 600 + 675), so Totals that are right would be flagged too. Needs an
-- applier rule that sums a power's price_base + price_inc * (max_level - 1).
M.TREES = {}

return M
