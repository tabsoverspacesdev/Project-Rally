-- ReBBBorn balance inputs for the 8 Kingdom Rush Frontiers tier-4 towers
-- (TASK-712, step 3.1). Pure data: no requires, no globals, no game calls.
--
-- Source: docs/research/rebbb-balance-reference.md, sheet "All Towers ReBBB"
-- (lines 851-1335); `line` fields point at the sheet row. Cross-checked with
-- docs/research/rebbb-towers-analysis.md section 2 (KRF table). Template
-- names match the Frontiers ports in mod/content/xgame_loader.lua.
--
-- Only the sheet's INPUT cells are copied. Never copied: the DPS, DPS/100Gold
-- and Total columns, the EHP rows, the "w/ ..." / "T1" / "Average ..." /
-- "Subtotal" rows, and cooldowns the sheet derives from a chance it also
-- lists (Sneak Attack 1.111 = 0.3333 / 0.3; Counterattack 0.4762 assumes
-- enemies hit every 1 s; Instant Kill average cooldowns).
-- Sheet typo on record: Totem Total says 2830; its prices sum to
-- 1640 = 540 + 650 + 450 (the vanilla sheet's figure). No Total is stored.
--
-- Conventions:
--   tier arrays are {tier 1, tier 2, tier 3}; `false` marks an empty cell.
--   percentages are fractions (60% -> 0.6). Times are seconds.
--   price is the sheet's Price cell (tower: build price; ability: full cost).
--   tier_values: the sheet row gives tier numbers without naming them.
--   unit stats come from "Health Armor MR Dodge Respawn" cells
--   (legend at rebbb-balance-reference.md:1427); respawn false = "-".

local M = {}

M.SOURCE = "docs/research/rebbb-balance-reference.md#All Towers ReBBB"

M.TOWERS = {
  {
    template = "tower_crossbow", sheet_name = "Crossbow Fort", line = 866,
    damage = 25.3, cooldown = 0.5, price = 540,
    abilities = {
      {key = "barrage", sheet_name = "Barrage", line = 867,
        damage = {231, 308, 385}, cooldown = 5, price = 550},
      {key = "falconer", sheet_name = "Falconer, crit chance", line = 871,
        crit_chance = {0.2, 0.3, 0.4}, price = 600},
    },
  },
  {
    template = "tower_totem", sheet_name = "Tribal Axethrowers", line = 874,
    damage = 42.35, cooldown = 0.8, price = 540,
    abilities = {
      {key = "weakness", sheet_name = "Totem of Weakness", line = 875,
        tier_values = {3, 6, 9}, cooldown = 9, price = 650,
        damage_taken_factor = 1.4, melee_damage_factor = 0.5,
        note = "140% damage taken, halves the melee damage"},
      {key = "spirits", sheet_name = "Totem of Spirits", line = 877,
        tier_values = {4, 6, 8}, cooldown = 4, price = 450, radius = 90,
        note = "Radius 76.8 => 90"},
    },
  },
  {
    template = "tower_assassin", sheet_name = "Assassin's Guild", line = 1204,
    unit = {hp = 220, armor = 0.2, magic_armor = 0, dodge = 0.4, respawn = 8},
    damage = 12, cooldown = 0.3333, price = 570,
    abilities = {
      {key = "sneak_attack", sheet_name = "Sneak Attack", line = 1205,
        damage = {30, 40, 50}, chance = {0.2, 0.25, 0.3},
        instakill_chance = {0.03, 0.04, 0.05}, price = 525},
      {key = "counter", sheet_name = "Counterattack", line = 1210,
        damage = {22, 32, 42}, dodge_chance = {0.1, 0.2, 0.3}, price = 350},
      {key = "pickpocket", sheet_name = "Pickpocket", line = 1215,
        chance = {false, 0.3, 0.6}, price = 200,
        gold_min = 3, gold_max = 5, bounty_cap = 0.3,
        note = "Steal 1-3 => 3-5 gold. Cap at 30% of the enemy's bounty"},
    },
  },
  {
    template = "tower_templar", sheet_name = "Knights Templar", line = 1218,
    unit = {hp = 275, armor = 0.6, magic_armor = 0, dodge = 0, respawn = 13},
    damage = 25, cooldown = 0.6433, price = 570, regen = 50,
    abilities = {
      {key = "toughness", sheet_name = "Toughness", line = 1219,
        hp = {350, 425, 500}, price = 600},
      -- cooldown 3.217 is the sheet's average (no chance cell is given).
      {key = "arterial", sheet_name = "Arterial Strike", line = 1221,
        damage = {100, 150, 200}, cooldown = 3.217, price = 450,
        bleed_damage = {75, 120, 165}, bleed_stacks = false},
      {key = "holygrail", sheet_name = "Holy Grail", line = 1225,
        chance = {0.3, 0.4, 0.5}, health_regained = {0.3, 0.4, 0.5},
        price = 550},
    },
  },
  {
    template = "tower_archmage", sheet_name = "Archmage Tower", line = 978,
    damage = 99, cooldown = 1.5, price = 800,
    abilities = {
      {key = "twister", sheet_name = "Twister", line = 979,
        damage = {500, 1200, 2100}, cooldown = 22, price = 630,
        max_enemies = {5, 6, 7}, pickup_range = 65, damage_type = "physical",
        note = "Pickup range 25.6 => 65, physical damage"},
      {key = "critical_mass", sheet_name = "Critical Mass", line = 981,
        damage = {15, 30, 45}, cooldown = 1.5, price = 540,
        radius = {41.6, 44.8, 48}},
    },
  },
  {
    template = "tower_necromancer", sheet_name = "Necromancer Tower", line = 985,
    damage = 49.5, cooldown = 1, price = 800,
    units = {
      {key = "skeleton", sheet_name = "Skeleton", line = 986,
        hp = 40, armor = 0, magic_armor = 0, dodge = 0, respawn = false,
        damage = 3.5, cooldown = 1},
      {key = "skeleton_knight", sheet_name = "Skeleton Knight", line = 988,
        hp = 80, armor = 0.3, magic_armor = 0, dodge = 0, respawn = false,
        damage = 7, cooldown = 1, note = "Enemy has >500 HP"},
    },
    abilities = {
      {key = "pestilence", sheet_name = "Pestilence", line = 990,
        damage = {20, 20, 20}, duration = {4, 6, 8}, cooldown = 12,
        price = 540, radius = 75, note = "Radius 46.6 => 75"},
      -- Price cells per tier row (lines 992-994); 450 is the full cost.
      {key = "rider", sheet_name = "Summon Death Rider", line = 992,
        hp = {250, 300, 350}, armor = {0.4, 0.5, 0.6}, magic_armor = 0,
        dodge = 0, respawn = 12, damage = {20, 30, 40}, cooldown = 1,
        price_by_tier = {270, 360, 450}, price = 450, speed = 100,
        aura_damage_inc = 0.5, aura_armor_inc = 0.3,
        note = "Has an aura that increases nearby undead 50% damage and "
          .. "30% armor. Speed 60 => 100"},
    },
  },
  {
    template = "tower_dwaarp", sheet_name = "DWAARP", line = 1078,
    damage = 39, cooldown = 3, price = 1065,
    abilities = {
      {key = "drill", sheet_name = "Core Drill", line = 1079,
        cooldown = {23.4, 20.7, 18}, price = 750,
        price_by_tier = {350, 200, 200},
        note = "Price 400/200/200 => 350/200/200"},
      {key = "furnace", sheet_name = "Furnace Blast", line = 1082,
        damage = {100, 175, 250}, cooldown = 13.5, price = 800,
        duration = 3, burn_duration = 2,
        note = "Duration 3s, burning lasts for 2s"},
    },
  },
  {
    template = "tower_mech", sheet_name = "Battle-Mecha T200", line = 1085,
    damage = 61, cooldown = 1.2, price = 1040, radius = 57.59,
    walk_distance = 27, walk_interval = 5,
    abilities = {
      {key = "missile", sheet_name = "Wasp Missiles", line = 1087,
        damage = {false, 160, 320}, cooldown = 8.1, price = 550,
        radius = 41.25,
        note = "Radius = 41.25, cooldown starts after the animation ends(~2.7s)"},
      {key = "oil", sheet_name = "Waste Disposal", line = 1091,
        tier_values = {4, 6, 8}, cooldown = 9, price = 825, slow = 0.75,
        note = "75% slow"},
    },
  },
}

-- Lookup by template name, built from the ordered list above.
M.BY_TEMPLATE = {}
for i = 1, #M.TOWERS do
  M.BY_TEMPLATE[M.TOWERS[i].template] = M.TOWERS[i]
end

-- Template-path rows read by mod/coop/rebal_towers.lua (Wave 16B). Only the
-- cells where the ReBBB sheet (lines 866-1095) differs from the vanilla
-- sheet (lines 210-530) are written, converted to template units. Every
-- name and path is from the 2026 Frontiers kr2/game_templates.lua (GT);
-- each formula is from the 2026 kr2/game_scripts.lua (GS) or the shared
-- all/script_utils.lua soldier_power_upgrade (SU:2219), where each power
-- level adds `*_inc` once. None of these sub-templates exists in KR1 or KRO.
-- Mage-line power prices: the sheet shows them after Frontiers' 0.9 mage
-- upgrade (floor(price * 0.9), vanilla twister 350/250 -> 765), so the
-- price_base/price_inc written here are the pre-upgrade values.
-- Where the sheet gives only a total, price_inc stays vanilla and
-- price_base takes the change (twister, pestilence, oil).
local FTS = 1 / 30   -- fts(n) = n / FPS, FPS = 30 (all/constants.lua:4)

M.PATCH = {
  -- Falconer crit 0.15/0.2/0.25 -> 0.2/0.3/0.4: critical_chance + level * inc
  -- (GS:2864; GT:1795-1796).
  tower_crossbow = {
    ["attacks.list.1.critical_chance_inc"] = 0.1,
  },
  -- Weakness cooldown 10 -> 9, Spirits cooldown 8 -> 4 (GT:1734, GT:1738,
  -- read at GS:2494). tower.price is the TREES part (vanilla 230, GT:1712).
  tower_totem = {
    ["tower.price"] = 230,
    ["attacks.list.2.cooldown"] = 9,
    ["attacks.list.3.cooldown"] = 4,
  },
  -- Totem of Spirits radius 76.8 -> 90 (GT:860). totem_weakness copied its
  -- own radius at register time and stays 76.8.
  totem_silence = {
    ["aura.radius"] = 90,
  },
  -- Sneak chance 0.1/0.15/0.2 -> 0.2/0.25/0.3 (attacks[2] chance 0.05 + 0.05
  -- per level, GT:2250-2251). Pickpocket 0.2/0.3 -> 0.3/0.6 (chance 0.1 + 0.1
  -- per level, max_level 2, GT:2283-2284) and steal 1-3 -> 3-5 (GT:2288-2289,
  -- rolled at all/script_utils.lua:1952). The 30% bounty cap is vanilla.
  soldier_assassin = {
    ["melee.attacks.2.chance"] = 0.15,
    ["pickpocket.chance"] = 0,
    ["pickpocket.chance_inc"] = 0.3,
    ["pickpocket.steal_min"] = 3,
    ["pickpocket.steal_max"] = 5,
  },
  -- Regen 25 -> 50. Attack interval 0.81 -> 0.6433 per tower (3 soldiers):
  -- melee.cooldown 2 + fts(13) -> 1.5 + fts(13), used by the shared_cooldown
  -- attacks (SU:2077). Toughness 325/375/425 -> 350/425/500: hp_inc 50 -> 75
  -- (275 = star-upgraded 250). Arterial Strike 25 -> 100/150/200 with
  -- damage_inc 50 (new field, SU:2269) and chance 0.1 -> 0.2 (sheet average
  -- cooldown 3.217 = 0.6433 / 0.2). Holy Grail chance and health regained
  -- 0.2/0.3/0.4 -> 0.3/0.4/0.5: base 0.1 -> 0.2, inc 0.1 (SU:2309-2318).
  soldier_templar = {
    ["regen.health"] = 50,
    ["melee.cooldown"] = 1.5 + 13 * FTS,
    ["health.hp_inc"] = 75,
    ["melee.attacks.2.chance"] = 0.2,
    ["melee.attacks.2.damage_min"] = 45,
    ["melee.attacks.2.damage_max"] = 55,
    ["melee.attacks.2.damage_inc"] = 50,
    ["revive.chance"] = 0.2,
    ["revive.health_recover"] = 0.2,
  },
  -- Twister price 765 -> 630 (after the 0.9 upgrade): 200 + 2 * 250
  -- -> 180 + 225 + 225. Critical Mass cooldown 4.286 -> 1.5 = the tower's
  -- 1.5 s shot, so the payload rolls every shot (GS:3322).
  tower_archmage = {
    ["powers.twister.price_base"] = 200,
    ["attacks.list.1.payload_chance"] = 1,
  },
  -- Twister damage 200/360/560 -> 500/1200/2100 over 5/6/7 enemies = 100/200/
  -- 300 each: damage_min/max + level * damage_inc (GS:4085-4086). Pickup
  -- range 25.6 -> 65 (GS:4137). Magical -> physical: DAMAGE_PHYSICAL = 2
  -- (all/constants.lua:127), dealt at GS:4204.
  twister = {
    ["damage_min"] = 0,
    ["damage_max"] = 0,
    ["damage_inc"] = 100,
    ["pickup_range"] = 65,
    ["damage_type"] = 2,
  },
  -- Critical Mass damage 30/60/90 -> 15/30/45: damage_inc 30 -> 15
  -- (all/scripts.lua:3267-3268).
  bolt_blast = {
    ["bullet.damage_inc"] = 15,
  },
  -- Pestilence price 652 -> 540 (after the 0.9 upgrade): 200 + 2 * 200.
  -- Death Rider 270/405/540 -> 270/360/450 cumulative: price_inc 150 -> 100.
  tower_necromancer = {
    ["powers.pestilence.price_base"] = 200,
    ["powers.rider.price_inc"] = 100,
  },
  -- Radius 46.6 -> 75; duration 4/5/6 -> 4/6/8: duration + level *
  -- duration_inc (GS:4226), 3 + 1 -> 2 + 2.
  pestilence = {
    ["aura.radius"] = 75,
    ["aura.duration"] = 2,
    ["aura.duration_inc"] = 2,
  },
  -- Damage 10/15/20 -> 20/30/40: min 0, max 10 -> 20, damage_inc 5 -> 10
  -- (level applied at GS:2987-2988 and GS:3013-3014). Speed 60 -> 100.
  soldier_death_rider = {
    ["melee.attacks.1.damage_max"] = 20,
    ["melee.attacks.1.damage_inc"] = 10,
    ["motion.max_speed"] = 100,
  },
  -- Core Drill price 400/200/200 -> 350/200/200 (sheet note). tower.price is
  -- the TREES part (vanilla 400, GT:1514).
  tower_dwaarp = {
    ["tower.price"] = 400,
    ["powers.drill.price_base"] = 350,
  },
  -- Waste Disposal price 650 -> 825: 250 + 2 * 200 -> 425 + 2 * 200.
  tower_mech = {
    ["powers.oil.price_base"] = 425,
  },
  -- Attack interval 1 -> 1.2: list[1] cooldown 0.2 + fts(24) -> 0.4 + fts(24).
  soldier_mecha = {
    ["attacks.list.1.cooldown"] = 0.4 + 24 * FTS,
  },
}

-- A ported tower's own patched parts (apply_one). Crossbow and DWAARP have
-- none: their rows are all on the tower.
M.SUBS = {
  tower_totem = {"totem_silence"},
  tower_assassin = {"soldier_assassin"},
  tower_templar = {"soldier_templar"},
  tower_archmage = {"twister", "bolt_blast"},
  tower_necromancer = {"pestilence", "soldier_death_rider"},
  tower_mech = {"soldier_mecha"},
}

-- Sheet tree Totals that are typos. The runtime sums only the parts'
-- tower.price, so these log as typo_fixed; the real trees are 540 + 650 +
-- 450 = 1640 (Totem, vanilla sheet line 222) and 1065 + 750 + 800 = 2615
-- (DWAARP; ReBBB line 1084 says 3815).
M.TREES = {
  {name = "Tribal Axethrowers", parts = {"tower_totem"}, total = 2830},
  {name = "DWAARP", parts = {"tower_dwaarp"}, total = 3815},
}

return M
