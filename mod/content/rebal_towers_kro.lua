-- TASK-712 (3.1): ReBBBorn (ReBBB) input numbers for the 8 Origins (kr3)
-- tier-4 towers. Pure data: no requires, no side effects, no game reads.
--
-- Source: docs/research/rebbb-balance-reference.md, sheet "All Towers ReBBB"
-- (lines 851-1335); `line` on each row is that file's line number.
-- Template names match mod/content/xgame_loader.lua (M.ARCANE, M.SILVER,
-- M.BLADE, M.FOREST, M.HIGH_ELVEN, M.WILD_MAGUS, M.DRUID, M.ENTWOOD).
--
-- Only the sheet's INPUT cells are kept. Left out on purpose:
--   * the DPS and DPS/100Gold columns, and the barracks EHP column;
--   * Subtotal, Total and "w/ <upgrade>" sum rows;
--   * the artillery "Average damage" rows (derived from falloff);
--   * the per-tower cooldown on the Runed Bears "2 units"/"3 units" rows
--     (1 / units, derived); their price cells are kept;
--   * KRV/KR5 rows and Origins tier 1-3 rows (Sentinel Arbor).
--
-- Row fields (all optional except key/label/line):
--   t1, t2, t3   the sheet's Tier 1/2/3 cells (meaning given by `what`)
--   damage       per-hit damage (base rows, and barracks "Tier 3" column)
--   cooldown     seconds; for per-tier cooldowns see cooldown_t1..t3
--   price        gold, as the sheet gives it (tower price on base rows)
--   hp, armor, magic_armor, dodge, respawn   barracks unit cell
--                ("Health Armor MR Dodge Respawn"; % stored as 0-1)
--   note         the sheet's Extra cell, verbatim
-- Row keys are sheet-label slugs, NOT kr3 power keys; M.POWER_KEY maps them.
--
-- M.PATCH / M.SUBS (read by mod/coop/rebal_towers.lua) hold only the cells
-- where "All Towers ReBBB" differs from "All Towers Vanilla" (rebbb:195-850);
-- every other cell already equals vanilla. Sheet numbers include star
-- upgrades and the sheet's averaging, so a changed damage or duration is the
-- vanilla template value times ReBBB/vanilla (exact in the sheet's terms).
-- Field names and vanilla values: 2026 KRO kr3/game_templates.lua (GT:line).

local M = {}

M.GAME = "kr3"
M.SOURCE = "docs/research/rebbb-balance-reference.md#All Towers ReBBB"

M.TOWERS = {
  {
    template = "tower_arcane", menu_type = "arcane", name = "Arcane Archer",
    rows = {
      {key = "base", label = "Arcane Archer", line = 903, damage = 15.5,
        cooldown = 0.45, price = 570,
        note = "Armor reduction 3% => 5% (11.1% per second)"},
      {key = "obsidian_heads", label = "Obsidian Heads", line = 904, damage = 19,
        cooldown = 0.45},
      {key = "bloodletting", label = "Bloodletting Shots", line = 905, damage = 46,
        cooldown = 3},
      {key = "bloodletting_obsidian", label = "Bloodletting Shots w/ Obsidian Heads",
        line = 906, damage = 46, cooldown = 3},
      {key = "burst", label = "Burst arrows", line = 908, what = "damage",
        t1 = 88, t2 = 176, t3 = 264, cooldown = 10, price = 600,
        note = "Radius 57.5 => 65"},
      {key = "slumber", label = "Slumber Arrow", line = 909, what = "sleep_duration",
        t1 = 6.6, t2 = 6.6, t3 = 6.6, cooldown_t1 = 20, cooldown_t2 = 16,
        cooldown_t3 = 12, price = 540},
    },
  },
  {
    template = "tower_silver", menu_type = "silver", name = "Golden Longbows",
    rows = {
      {key = "base_long", label = "Golden Longbows, Long Range", line = 911,
        damage = 58.83, cooldown = 1.5, price = 615,
        note = "6% crit, hit distance 22 => Infinite (wouldn't whiff)"},
      {key = "obsidian_heads_long", label = "Obsidian Heads, Long Range", line = 912,
        damage = 66.78, cooldown = 1.5},
      {key = "bloodletting_long", label = "Bloodletting Shots, Long Range", line = 913,
        damage = 145.7, cooldown = 10},
      {key = "bloodletting_obsidian_long",
        label = "Bloodletting Shots w/ Obsidian Heads, Long Range", line = 914,
        damage = 169.3, cooldown = 10},
      {key = "base_short", label = "Golden Longbows, Short Range", line = 916,
        damage = 19.05, cooldown = 0.7, price = 615, note = "1% crit => 3% crit"},
      {key = "obsidian_heads_short", label = "Obsidian Heads, Short Range", line = 917,
        damage = 21.63, cooldown = 0.7},
      {key = "bloodletting_short", label = "Bloodletting Shots, Short Range", line = 918,
        damage = 51.22, cooldown = 4.667},
      {key = "bloodletting_obsidian_short",
        label = "Bloodletting Shots w/ Obsidian Heads, Short Range", line = 919,
        damage = 70.38, cooldown = 4.667},
      {key = "crimson_sentence_long", label = "Crimson Sentence, Long Range", line = 921,
        what = "average_cooldown", t1 = 34.09, t2 = 17.05, t3 = 11.36, price = 900,
        note = "Average cooldown"},
      {key = "crimson_sentence_short", label = "Crimson Sentence, Short Range", line = 922,
        what = "average_cooldown", t1 = 31.82, t2 = 15.91, t3 = 10.61},
      {key = "hunters_mark", label = "Hunter's Mark", line = 923, what = "duration",
        t1 = 5, t2 = 10, t3 = 15, cooldown = 12, price = 675,
        note = "220% damage taken"},
    },
  },
  {
    template = "tower_wild_magus", menu_type = "wild_magus", name = "Wild Magus",
    rows = {
      {key = "base", label = "Wild Magus", line = 1001, damage = 15.95, cooldown = 0.3,
        price = 810},
      {key = "max_stacking", label = "w/ max damage stacking", line = 1002,
        damage = 42.35, cooldown = 0.3, note = "Max out in 14s"},
      {key = "eldritch_doom", label = "Eldritch Doom", line = 1003, what = "cooldown",
        t1 = 28, t2 = 24, t3 = 20, price = 695},
      {key = "eldritch_t1_instakill", label = "T1 instakill per second", line = 1004,
        what = "instakill_chance", t1 = 1, cooldown = 28, price = 325},
      {key = "eldritch_t3_instakill", label = "T3 instakill per second", line = 1005,
        what = "instakill_chance", t1 = 1, cooldown = 20, price = 695},
      {key = "eldritch_aoe", label = "Aoe damage", line = 1006, what = "damage",
        t1 = 200, t2 = 300, t3 = 400, cooldown = 20, price = 695,
        note = "Radius = 87.5"},
      {key = "ward_of_disruption", label = "Ward of Disruption", line = 1007,
        what = "targets", t1 = 2, t2 = 4, t3 = 6, cooldown_text = "10/11s", price = 525},
    },
  },
  {
    template = "tower_high_elven", menu_type = "high_elven", name = "High Elven Mage",
    rows = {
      {key = "base", label = "High Elven Mage", line = 1009, damage = 96.25,
        cooldown = 1.5, price = 810},
      {key = "timelapse", label = "Timelapse", line = 1010, what = "targets",
        t1 = 2, t2 = 3, t3 = 4, cooldown_text = "5/16s", price = 675},
      {key = "timelapse_damage", label = "Timelapse damage", line = 1011,
        what = "damage", t1 = 1000, t2 = 1500, t3 = 2000, cooldown = 16,
        note = "Magic damage => True damage. No Kill => True"},
      {key = "arcane_sentinel", label = "Arcane Sentinel", line = 1012, what = "damage",
        t2 = 250, t3 = 500, cooldown = 9, price = 600,
        note = "4s recharge, last minimum 5s. Max range 200 => 300"},
    },
  },
  {
    template = "tower_druid", menu_type = "druid", name = "Arch-Druid Henge",
    rows = {
      {key = "base", label = "Arch-Druid Henge", line = 1108, damage = 61,
        cooldown = 1.7, price = 1040, note = "Radius 50*1.1 => 60*1.1"},
      {key = "sylvan_curse", label = "Sylvan Curse", line = 1110, t1 = 0.35, t2 = 0.7,
        t3 = 1, cooldown_text = "10/15s", price = 750,
        note = "fission_banned = true, radius 100 => 120"},
      {key = "runed_bears", label = "Runed Bears", line = 1111, hp = 250, armor = 0.2,
        magic_armor = 0, dodge = 0, respawn = 10, damage = 30, cooldown = 1,
        price = 200},
      {key = "runed_bears_2", label = "2 units", line = 1112, units = 2, price = 400},
      {key = "runed_bears_3", label = "3 units", line = 1113, units = 3, price = 600},
    },
  },
  {
    template = "tower_entwood", menu_type = "entwood", name = "Weirdwood",
    rows = {
      {key = "base", label = "Weirdwood", line = 1115, damage = 117, cooldown = 3.5,
        price = 1065, note = "Radius 55*1.1 => 65*1.1"},
      {key = "fiery_nut", label = "Fiery Nut", line = 1117, what = "damage",
        t1 = 355, t2 = 710, t3 = 1065, cooldown = 25.5, price = 750,
        note = "Explosive initial damage Modifier damage per tick 1/2/3 => 2/4/6"},
      {key = "clobber", label = "Clobber", line = 1118, what = "damage",
        t1 = 75, t2 = 100, t3 = 125, cooldown = 14, price = 675,
        note = "Range 195 => 210 Radius 225 => 240"},
      {key = "clobber_stun", label = "Stun durations", line = 1119, what = "duration",
        t1 = 0.5, t2 = 1, t3 = 1.5, note = "All targets 100% stun"},
    },
  },
  {
    template = "tower_blade", menu_type = "blade", name = "Bladesinger Hall",
    rows = {
      {key = "base", label = "Bladesinger Hall", line = 1268, hp = 200, armor = 0.6,
        magic_armor = 0, dodge = 0, respawn = 15, damage = 15, cooldown = 0.3333,
        price = 734},
      {key = "perfect_parry", label = "Perfect Parry", line = 1269, damage = 18,
        cooldown = 0.3333, price = 525,
        note = "Assuming 100% uptime. 2s duration, invulnerable"},
      {key = "perfect_parry_chance", label = "Chance", line = 1270, what = "chance",
        t1 = 0.1, t2 = 0.2, t3 = 0.3},
      {key = "edge_mastery", label = "Edge Mastery", line = 1272, damage = 25,
        cooldown = 0.2667, price = 300},
      {key = "blade_dance", label = "Blade Dance", line = 1274, what = "damage",
        t1 = 60, t2 = 123, t3 = 192, cooldown = 3.333, price = 600},
      {key = "blade_dance_slashes", label = "Number of slashes", line = 1275,
        what = "slashes", t1 = 2, t2 = 3, t3 = 4},
    },
  },
  {
    template = "tower_forest", menu_type = "forest", name = "Forest Keepers",
    rows = {
      {key = "base", label = "Forest Keepers", line = 1277, hp = 300, armor = 0.1,
        magic_armor = 0, dodge = 0, respawn = 12, damage = 35, cooldown = 0.65,
        price = 709, note = "2 units"},
      {key = "ranged", label = "Ranged", line = 1278, damage = 57, cooldown = 1.55},
      {key = "circle_of_life", label = "Circle of Life", line = 1279, what = "heal",
        t1 = 80, t2 = 160, t3 = 240, cooldown = 10, price = 555,
        note = "When HP is below 80%, 4s duration"},
      {key = "circle_of_life_hps", label = "Heal per second", line = 1280,
        what = "heal_per_second", t1 = 8, t2 = 16, t3 = 24},
      {key = "eerie_gardener", label = "Eerie Gardener", line = 1281, what = "damage",
        t2 = 72, t3 = 144, cooldown = 16, price = 570, note = "50% slow"},
      {key = "eerie_gardener_duration", label = "Duration", line = 1282,
        what = "duration", t2 = 3.5, t3 = 5.5,
        note = "Modifier lasts for 0.5s, 4s and 6s duration in total"},
      {key = "oak_spear", label = "Ancient Oak Spear", line = 1283, what = "damage",
        t1 = 90, t2 = 125, t3 = 160, cooldown = 1.55, price = 800},
    },
  },
}

-- Sheet row key -> the real kr3 powers.<key> (GT tower templates). Rows not
-- listed (base, obsidian/bloodletting, max_stacking, ranged) are the base
-- attack, not a power.
M.POWER_KEY = {
  tower_arcane = {burst = "burst", slumber = "slumber"},
  tower_silver = {crimson_sentence_long = "sentence", crimson_sentence_short = "sentence",
    hunters_mark = "mark"},
  tower_wild_magus = {eldritch_doom = "eldritch", eldritch_t1_instakill = "eldritch",
    eldritch_t3_instakill = "eldritch", eldritch_aoe = "eldritch",
    ward_of_disruption = "ward"},
  tower_high_elven = {timelapse = "timelapse", timelapse_damage = "timelapse",
    arcane_sentinel = "sentinel"},
  tower_druid = {sylvan_curse = "sylvan", runed_bears = "nature", runed_bears_2 = "nature",
    runed_bears_3 = "nature"},
  tower_entwood = {fiery_nut = "fiery_nuts", clobber = "clobber", clobber_stun = "clobber"},
  tower_blade = {perfect_parry = "perfect_parry", perfect_parry_chance = "perfect_parry",
    edge_mastery = "swirling", blade_dance = "blade_dance",
    blade_dance_slashes = "blade_dance"},
  tower_forest = {circle_of_life = "circle", circle_of_life_hps = "circle",
    eerie_gardener = "eerie", eerie_gardener_duration = "eerie", oak_spear = "oak"},
}

-- "Infinite" hit distance (rebbb:911): the arrow hit test is
-- dist < bullet.hit_distance (all/scripts.lua:2179); the importer takes
-- finite numbers only, and no map is this wide.
local HIT_ANYWHERE = 1e9

-- A power's total over its levels is price_base + price_inc * (max_level - 1);
-- a changed total keeps vanilla's even split.
M.PATCH = {
  -- Arcane Archer (rebbb:903-909 vs 251-257)
  tower_arcane = {
    ["attacks.list.1.cooldown"] = 0.9,  -- sheet 0.4 => 0.45; GT:2957 0.8
    ["attacks.list.2.cooldown"] = 10,   -- Burst 12 => 10; GT:2967
  },
  mod_arrow_arcane = {                  -- armor reduction 3% => 5%; GT:16828
    ["damage_min"] = 0.05,
    ["damage_max"] = 0.05,
  },
  aura_arcane_burst = {["aura.radius"] = 65},  -- 57.5 => 65; GT:16096
  -- Slumber 4.4 => 6.6 s on the sheet; GT:16832 duration 4 (x1.5)
  mod_arrow_arcane_slumber = {["modifier.duration"] = 6},

  -- Golden Longbows (rebbb:911-923 vs 259-275)
  tower_silver = {
    -- short range crit 1% => 3% (index 1 = short, GT:3006)
    ["attacks.list.1.critical_chances.1"] = 0.03,
    -- Crimson Sentence average cooldown x0.75 => chance x4/3 (GT:3095,
    -- [1] short, [2] long, by level)
    ["powers.sentence.chances.1.1"] = 0.02,
    ["powers.sentence.chances.1.2"] = 0.04,
    ["powers.sentence.chances.1.3"] = 0.06,
    ["powers.sentence.chances.2.1"] = 0.04,
    ["powers.sentence.chances.2.2"] = 0.08,
    ["powers.sentence.chances.2.3"] = 0.12,
  },
  -- Long range "hit distance 22 => Infinite": the three long-range arrows
  arrow_silver_long = {["bullet.hit_distance"] = HIT_ANYWHERE},           -- GT:15226
  arrow_silver_sentence_long = {["bullet.hit_distance"] = HIT_ANYWHERE},  -- GT:15242
  arrow_silver_mark_long = {["bullet.hit_distance"] = HIT_ANYWHERE},      -- GT:15250

  -- Wild Magus (rebbb:1001-1007 vs 378-384)
  tower_wild_magus = {
    -- Ward targets 1/3/6 => 2/4/6, price 675 => 525 (GT:3386-3388)
    ["powers.ward.target_count.1"] = 2,
    ["powers.ward.target_count.2"] = 4,
    ["powers.ward.price_base"] = 175,
    ["powers.ward.price_inc"] = 175,
  },
  mod_eldritch = {                      -- AoE 80/180/260 => 200/300/400; GT:16906
    ["damage_levels.1"] = 200,
    ["damage_levels.2"] = 300,
    ["damage_levels.3"] = 400,
  },

  -- High Elven Mage (rebbb:1009-1012 vs 386-389)
  -- base 74.25 => 96.25 (x35/27) on all three bolts (GT:3574 strong + 2 weak)
  bolt_high_elven_strong = {                                   -- GT:15376
    ["bullet.damage_min"] = 31 * 35 / 27,
    ["bullet.damage_max"] = 54 * 35 / 27,
  },
  bolt_high_elven_weak = {                                     -- GT:15360
    ["bullet.damage_min"] = 5 * 35 / 27,
    ["bullet.damage_max"] = 10 * 35 / 27,
  },
  -- Timelapse 200/405/600 => 1000/1500/2000 over 2/3/4 targets = 500 each;
  -- Magic => True, no-kill kept (DAMAGE_TRUE 1 + DAMAGE_NO_KILL 8388608,
  -- all/constants.lua:126,140). GT:17051
  mod_timelapse = {
    ["damage_levels.1"] = 500,
    ["damage_levels.2"] = 500,
    ["damage_levels.3"] = 500,
    ["damage_type"] = 1 + 8388608,
  },
  -- Arcane Sentinel 240/480 => 250/500 (x25/24), max range 200 => 300
  ray_high_elven_sentinel = {                                  -- GT:15394
    ["bullet.damage_min"] = 16 * 25 / 24,
    ["bullet.damage_max"] = 32 * 25 / 24,
  },
  high_elven_sentinel = {["ranged.attacks.1.max_range"] = 300},  -- GT:3682

  -- Arch-Druid Henge (rebbb:1108-1113 vs 541-545)
  rock_druid = {                         -- 56 => 61 (x61/56), radius 50 => 60
    ["bullet.damage_min"] = 30 * 61 / 56,  -- GT:15426
    ["bullet.damage_max"] = 50 * 61 / 56,
    ["bullet.damage_radius"] = 60,
  },
  mod_druid_sylvan = {                   -- 5/15s => 10/15s, radius 100 => 120
    ["modifier.duration"] = 10,          -- GT:17142
    ["attack.max_range"] = 120,          -- GT:17144
  },
  -- Runed Bears 350/700 => 200/400/600 (3 units: max_soldiers = level,
  -- game_scripts.lua:1270), respawn 20 => 10 s
  tower_druid = {
    ["powers.nature.price_base"] = 200,
    ["powers.nature.price_inc"] = 200,
    ["powers.nature.max_level"] = 3,     -- GT:3848
  },
  soldier_druid_bear = {["health.dead_lifetime"] = 10},  -- GT:4573

  -- Weirdwood (rebbb:1115-1119 vs 547-551)
  rock_entwood = {["bullet.damage_radius"] = 65},  -- 55 => 65; GT:15478
  -- Fiery Nut 245/490/735 => 355/710/1065 (x71/49), price 990 => 750,
  -- burn per tick 1/2/3 => 2/4/6
  rock_firey_nut = {                               -- GT:15487
    ["bullet.damage_max_inc"] = 135 * 71 / 49,
    ["bullet.damage_min_inc"] = 135 * 71 / 49,
  },
  mod_fiery_nut = {["dps.damage_inc"] = 2},        -- GT:17192
  tower_entwood = {
    ["powers.fiery_nuts.price_base"] = 250,        -- GT:3984
    ["powers.fiery_nuts.price_inc"] = 250,
    -- Clobber range 195 => 210, radius 225 => 240 (GT:3953-3957)
    ["attacks.list.3.range"] = 210,
    ["attacks.list.3.damage_radius"] = 240,
    -- stun 1/2/3 => 0.5/1/1.5 s, every target 100% (GT:3959-3972)
    ["attacks.list.3.stun_chances.3"] = 1,
    ["attacks.list.3.stun_chances.4"] = 1,
    ["powers.clobber.stun_durations.1"] = 0.5,
    ["powers.clobber.stun_durations.2"] = 1,
    ["powers.clobber.stun_durations.3"] = 1.5,
  },

  -- Bladesinger Hall (rebbb:1268-1275 vs 737-744)
  tower_blade = {                        -- Blade Dance 750 => 600; GT:4069
    ["powers.blade_dance.price_base"] = 200,
    ["powers.blade_dance.price_inc"] = 200,
  },
  soldier_blade = {                      -- Edge Mastery +5 => +25; GT:4436
    ["melee.attacks.1.damage_inc"] = 25,
    ["melee.attacks.2.damage_inc"] = 25,
    ["melee.attacks.3.damage_inc"] = 25,
  },

  -- Forest Keepers (rebbb:1277-1283 vs 746-752)
  tower_forest = {
    ["tower.price"] = 250,               -- tree 759 => 709; GT:4112 300
    -- Oak Spear 750 => 800: not divisible by 3; tier 1 kept (GT:4104)
    ["powers.oak.price_base"] = 250,
    ["powers.oak.price_inc"] = 275,
  },
}

-- A ported tower's own changed parts (apply_one after xgame_loader loads it).
M.SUBS = {
  tower_arcane = {"mod_arrow_arcane", "aura_arcane_burst", "mod_arrow_arcane_slumber"},
  tower_silver = {"arrow_silver_long", "arrow_silver_sentence_long", "arrow_silver_mark_long"},
  tower_wild_magus = {"mod_eldritch"},
  tower_high_elven = {"bolt_high_elven_strong", "bolt_high_elven_weak", "mod_timelapse",
    "ray_high_elven_sentinel", "high_elven_sentinel"},
  tower_druid = {"rock_druid", "mod_druid_sylvan", "soldier_druid_bear"},
  tower_entwood = {"rock_entwood", "rock_firey_nut", "mod_fiery_nut"},
  tower_blade = {"soldier_blade"},
}

-- Lookups, built once in list order (deterministic).
M.BY_TEMPLATE = {}
for _, tower in ipairs(M.TOWERS) do
  local by_key = {}
  for _, row in ipairs(tower.rows) do
    by_key[row.key] = row
  end
  tower.by_key = by_key
  M.BY_TEMPLATE[tower.template] = tower
end

function M.get(template, key)
  local tower = M.BY_TEMPLATE[template]
  if not tower then return nil end
  if key == nil then return tower end
  return tower.by_key[key]
end

return M
