-- TASK-712: ReBBBorn KR1 hero balance data (pure data, no logic, no requires).
--
-- Source: docs/research/rebbb-balance-reference.md, "Hero ReBBB Stats Sheet",
-- KR1 block (lines 1790-1879). Only sheet INPUT values are kept: no EHP, DPS,
-- "Total", "Subtotal", "Average ..." or other derived rows.
--
-- Shape per hero (keys are the real KR1 template names, decompiled/kr1/
-- game_templates.lua:2470-4835):
--   level         = 10 (base stats are the sheet's max-level row)
--   hp            = health.hp_max          armor       = health.armor
--   magic_armor   = health.magic_armor     dodge       = sheet Dodge column
--   respawn       = health.dead_lifetime (s)
--   regen         = nil: the ReBBB sheet gives no KR1 hero regen.
--   regen_vanilla = Lv10 hero.level_stats.regen_health from the 2021 decompile
--                   (NOT a ReBBB number; reference only)
--   speed         = sheet Speed column (raw)
--   melee/ranged  = {damage = per hit, cooldown = s}; nil when the hero has none
--   skills[id]    = per-skill-level arrays {lvl1, lvl2, lvl3}, flat numbers
--                   for values the sheet gives once; cooldown in seconds.
-- Damage type flags: damage_type = "true" | "physical" | "magical".

local M = {}

M.SOURCE = "docs/research/rebbb-balance-reference.md:1790-1879 (Hero ReBBB Stats Sheet, KR1)"
M.LEVEL = 10

-- Fixed iteration order (pairs() order is not deterministic).
M.ORDER = {
  "hero_gerald", "hero_alleria", "hero_malik", "hero_bolin", "hero_magnus",
  "hero_ignus", "hero_denas", "hero_elora", "hero_ingvar", "hero_hacksaw",
  "hero_oni", "hero_thor", "hero_10yr",
}

-- Brief/atlas names -> real KR1 template names.
M.ALIASES = {
  hero_frost = "hero_elora",
  hero_viking = "hero_ingvar",
  hero_robot = "hero_hacksaw",
  hero_samurai = "hero_oni",
}

M.heroes = {
  hero_gerald = {
    sheet_name = "Gerald",
    hp = 580, armor = 0.80, magic_armor = 0, dodge = 0, respawn = 15,
    regen = nil, regen_vanilla = 145, speed = 66,
    melee = {damage = 32, cooldown = 1},
    ranged = nil,
    skills = {
      courage = {
        cooldown = 7.833,
        heal_factor = 0.15,
        damage_boost = {4, 8, 12},
        armor_boost = {0.05, 0.1, 0.15},
      },
      shield_of_retribution = {
        reflect_factor = {1, 1.5, 2},
        reflect_chance = {0.4, 0.5, 0.6},
      },
    },
  },

  hero_alleria = {
    sheet_name = "Alleria",
    hp = 500, armor = 0, magic_armor = 0, dodge = 0, respawn = 15,
    regen = nil, regen_vanilla = 108, speed = 90,
    melee = {damage = 32, cooldown = 0.7},
    ranged = {damage = 32, cooldown = 0.7},
    skills = {
      multishot = {
        cooldown = 3.967,
        count = {3, 4, 5},
        sheet_ranged_value = 160, -- sheet Ranged column; meaning not stated
        damage_type = "true", -- physical => true (marked bug fix)
        xp_gain = {50, 100, 150},
        max_range = 180,
      },
      call_of_the_wild = {
        cooldown = 20,
        hp = {400, 600, 800},
        armor = 0, magic_armor = 0, dodge = 0,
        respawn = 10,
        melee_damage = {20, 25, 30},
        melee_cooldown = 0.6,
      },
    },
  },

  hero_malik = {
    sheet_name = "Malik",
    hp = 720, armor = 0, magic_armor = 0, dodge = 0, respawn = 15, -- armor 50% => 0%
    regen = nil, regen_vanilla = 180, speed = 60,
    melee = {damage = 36, cooldown = 1},
    ranged = nil,
    xp_gain_factor = 3,
    aggro_range = 55,
    skills = {
      hammer_smash = {
        cooldown = 6.933,
        damage = {40, 65, 90},
        min_count = 1,
      },
      earthquake = {
        cooldown = 15.23,
        damage = {80, 120, 160},
        min_count = 1,
        radius = 50,
        secondary_radius = 60,
      },
    },
  },

  hero_bolin = {
    sheet_name = "Bolin",
    hp = 670, armor = 0, magic_armor = 0, dodge = 0, respawn = 15,
    regen = nil, regen_vanilla = 168, speed = 60,
    melee = {damage = 40, cooldown = 1},
    ranged = {damage = 40, cooldown = 3.133},
    skills = {
      mine_layer = {
        cooldown = 6.633,
        damage = {60, 120, 180},
        trigger_radius = 55,
      },
      tar_bomb = {
        cooldown = 12,
        duration = {4, 6, 8},
        slow = 0.5,
        slow_duration = 1,
        min_range = 10,
        max_range = 225,
      },
    },
  },

  hero_magnus = {
    sheet_name = "Magnus",
    hp = 350, armor = 0, magic_armor = 0, dodge = 0, respawn = 15,
    regen = nil, regen_vanilla = 88, speed = 36,
    melee = {damage = 11, cooldown = 1},
    ranged = {damage = 45.5, cooldown = 1.1},
    teleport_min_distance = 50,
    skills = {
      mirage = {
        cooldown = 10.97,
        count = {1, 2, 3},
        health_factor = 0.3,
        damage_factor = 0.2,
      },
      arcane_storm = {
        cooldown = 14.83,
        count = {6, 12, 18},
        damage = {20, 20, 20},
      },
    },
  },

  hero_ignus = {
    sheet_name = "Ignus",
    hp = 670, armor = 0, magic_armor = 0, dodge = 0, respawn = 12,
    regen = nil, regen_vanilla = 168, speed = 90,
    melee = {damage = 42.5, cooldown = 1},
    ranged = nil,
    skills = {
      surge_of_flame = {
        cooldown = 4,
        damage = {15, 25, 35},
        min_range = 40,
        max_range = 130,
      },
      flaming_frenzy = {
        cooldown = 4.8,
        damage = {25, 45, 65},
        use_chance = 0.25,
        heal_factor = 0.2,
      },
    },
  },

  hero_denas = {
    sheet_name = "King Denas",
    hp = 480, armor = 0, magic_armor = 0, dodge = 0, respawn = 15,
    regen = nil, regen_vanilla = 120, speed = 60,
    melee = {damage = 49, cooldown = 0.63},
    ranged = {damage = 49, cooldown = 0.6333},
    skills = {
      royal_edict = {
        cooldown = 11.7,
        duration = {5, 8, 11},
        max_range = 180,
        range_factor = 1.2,
        cooldown_factor = 0.8,
      },
      catapult_barrage = {
        cooldown = 11.33,
        damage = {20, 30, 40},
        count = {5, 7, 9},
      },
    },
  },

  hero_elora = {
    sheet_name = "Elora",
    hp = 450, armor = 0.5, magic_armor = 0, dodge = 0, respawn = 15,
    regen = nil, regen_vanilla = 113, speed = 180,
    melee = {damage = 19, cooldown = 1.5, damage_type = "physical"}, -- magical => physical
    ranged = {damage = 58, cooldown = 1.8, slow = 0.5, slow_duration = 2},
    skills = {
      permafrost = {
        cooldown = 12,
        value = {0.6, 0.6, 0.6}, -- vanilla 0.6/0.7/0.8; sheet: "10% slow efficiency"
        max_range = {153.6, 166.4, 179.2},
      },
      ice_storm = {
        cooldown = 14,
        sheet_ranged_cooldown = 11.3, -- second cooldown in the sheet's Ranged column
        damage = {30, 35, 45},
        count = {3, 5, 8},
      },
    },
  },

  hero_ingvar = {
    sheet_name = "Ingvar",
    hp = 800, armor = 0.3, magic_armor = 0, dodge = 0, respawn = 15,
    regen = nil, regen_vanilla = 175, speed = 75,
    melee = {damage = 57, cooldown = 1.5},
    ranged = nil,
    skills = {
      ancestor_call = {
        cooldown = 17.33,
        count = {1, 2, 3},
        hp = {150, 200, 250},
        armor = 0.25, magic_armor = 0, dodge = 0,
        melee_damage = {8, 10, 12},
        melee_cooldown = 1, -- per ancestor; sheet's 1/0.5/0.333 is 1 / count
        duration = 16,
      },
      bear_form = {
        cooldown = 10,
        duration = {10, 12, 14},
        melee_damage = {90, 120, 150},
        melee_cooldown = 3,
        hp_threshold = 0.75,
        regen_per_second = 2,
      },
    },
  },

  hero_hacksaw = {
    sheet_name = "Hacksaw",
    hp = 600, armor = 0.7, magic_armor = 0, dodge = 0, respawn = 15,
    regen = nil, regen_vanilla = 150, speed = 54,
    melee = {damage = 36, cooldown = 1.2},
    ranged = nil,
    skills = {
      sawblade = {
        cooldown = 9.067,
        damage = {45, 45, 45},
        bounces = {2, 4, 6},
      },
      timber = {
        cooldown = {36.17, 31.17, 26.17},
      },
    },
  },

  hero_oni = {
    sheet_name = "Oni",
    hp = 650, armor = 0.6, magic_armor = 0, dodge = 0, respawn = 18,
    regen = nil, regen_vanilla = 163, speed = 81,
    melee = {damage = 50, cooldown = 1},
    ranged = nil,
    immune_infernal_combustion = true,
    skills = {
      sword_torment = {
        cooldown = 16.3,
        damage = {65, 95, 125},
        min_count = 2,
        radius = 100,
      },
      death_strike = {
        cooldown = 11.6,
        damage = {200, 400, 600},
        instakill_chance = {0, 0, 0}, -- vanilla 0.1/0.15/0.2
      },
    },
  },

  hero_thor = {
    sheet_name = "Thor",
    hp = 650, armor = 0.7, magic_armor = 0.25, dodge = 0, respawn = 15,
    regen = nil, regen_vanilla = 163, speed = 81,
    melee = {damage = 49.5, cooldown = 1.5},
    ranged = nil,
    xp_gain_factor = 2.5,
    skills = {
      mjolnir = {
        cooldown = 3,
        chance = 0.25,
        damage = {40, 60, 80},
        damage_type = "true",
        chain_damage = {40, 40, 40},
        chain_count = {1, 2, 3},
        chain_damage_type = "true", -- magic => true
        chain_min_range = 40,
        chain_max_range = 110,
      },
      thunderclap = {
        cooldown = 12.9,
        damage = {60, 90, 120},
        damage_type = "true",
        aoe_damage = {50, 70, 90},
        aoe_damage_type = "true", -- magic => true
        stun_duration = 2,
        min_range = 40,
        max_range = 250,
      },
    },
  },

  hero_10yr = {
    sheet_name = "Ten'shi",
    hp = 560, armor = 0, magic_armor = 0, dodge = 0, respawn = 15, -- armor 50% => 0%
    regen = nil, regen_vanilla = 140, speed = 48,
    melee = {damage = 40.5, cooldown = 1.35},
    ranged = nil,
    skills = {
      fire_rush = {
        cooldown = 25,
        damage = {45, 60, 65},
        damage_type = "true",
      },
      scorched_earth = {
        damage = 25, -- sheet gives one value (level-3 column)
        damage_type = "physical",
        duration = 10,
        meteor_count = {2, 3, 4},
      },
      iron_time = {
        cooldown = 10, -- starts when the duration ends
        min_count = 3,
        speed = 66,
        invincible = true,
        duration = {6, 9, 12},
        quake_cooldown = 9,
        quake_damage = {60, 70, 80},
        quake_damage_type = "true",
        quake_radius = 80,
        small_quake_damage = {15, 22.5, 30},
        small_quake_damage_type = "physical",
        small_quake_radius = 80,
        small_quake_stun_chance = 0.25,
        small_quake_stun_duration = 3,
        small_quake_count = {4, 5, 7},
        spin_cooldown = 2,
        spin_damage = {108, 136, 162},
        spin_radius = 100,
      },
    },
  },
}

return M
