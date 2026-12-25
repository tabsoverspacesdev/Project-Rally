-- TASK-712 (3.1): ReBBBorn balance inputs for the 16 Kingdom Rush Frontiers heroes.
--
-- Pure data. No requires, no globals, no side effects. Source:
-- docs/research/rebbb-balance-reference.md, "Hero ReBBB Stats Sheet", KRF block
-- (lines 1922-2081). Template names match mod/content/xgame_heroes.lua.
--
-- Only the sheet's INPUT numbers are here. Derived columns (EHP, DPS, "Total",
-- "w/ upgrades", "Average ..." rows, attack-count products such as Flurry 201
-- or Blood Axe 192) are left out on purpose. Recompute them from these numbers.
--
-- Units:
--   hp, damage      engine units
--   armor, magic_armor, dodge   fractions 0..1 (the sheet's "65%" is 0.65)
--   respawn, cooldown, *_s      seconds
--   speed           sheet "Speed" column (nil where the sheet cell is blank)
--   skill values    {L1, L2, L3} as written in the sheet; meaning is in `label`
--                   and `note`. Sheet typos are kept in `label` (e.g. "Blouder").
--   note            sheet "Extra" text, verbatim.

local M = {}

M.SOURCE = "docs/research/rebbb-balance-reference.md:1922-2081"

-- Fixed iteration order (never iterate M.heroes with pairs for output).
M.ORDER = {
  "hero_alric", "hero_mirage", "hero_beastmaster", "hero_voodoo_witch",
  "hero_pirate", "hero_wizard", "hero_priest", "hero_giant", "hero_alien",
  "hero_crab", "hero_monk", "hero_van_helsing", "hero_minotaur",
  "hero_monkey_god", "hero_dragon", "hero_dracolich",
}

M.heroes = {
  hero_alric = {
    name = "Alric", hp = 380, armor = 0.65, magic_armor = 0, dodge = 0, respawn = 20, speed = 66,
    melee = {damage = 21.5, cooldown = 1},
    skills = {
      swordsmanship = {label = "Swordmanship", values = {2, 6, 12}},
      toughness = {label = "Toughness", values = {30, 90, 180}},
      flurry = {label = "Flurry", values = {2, 4, 6}, cooldown = 6},
      spiked_armor = {label = "Spiked Armor", values = {0.1, 0.3, 0.6}},
      sand_warriors = {label = "Sand Warriors", cooldown = 10, note = "7/8/9s diratopm",
        -- The sheet's EHP column reads 4 on all three summon rows (blank in the
        -- vanilla sheet). Kept raw; meaning unconfirmed.
        unlabeled_col4 = 4,
        summon = {
          hp = {60, 100, 140}, armor = 0, magic_armor = 0, dodge = 0,
          melee_damage = {4, 4, 4}, melee_cooldown = {1, 0.5, 0.3333},
        }},
    },
  },

  hero_mirage = {
    name = "Mirage", hp = 300, armor = 0, magic_armor = 0, dodge = 0, respawn = 15, speed = 72,
    melee = {damage = 19.5, cooldown = 1},
    ranged = {damage = 19.5, cooldown = 0.6},
    note = "Range = 25-140",
    skills = {
      precision = {label = "Precision", values = {14, 28, 42}},
      shadow_dodge = {label = "Shadow Dodge", values = {0.2, 0.4, 0.6},
        clone_melee_damage = 90, note = "Clone damage: 0 => 75-105 true damage"},
      swiftness = {label = "Swiftness", values = {1.2, 1.4, 1.6}},
      shadow_dance = {label = "Shadow Dance", values = {72, 144, 240}, cooldown = 10,
        note = "Range = 40-125"},
      lethal_strike = {label = "Lethal Strike", values = {120, 240, 360}, cooldown = 15,
        instakill_chance = {0.2, 0.3, 0.4}, note = "Range => 20"},
    },
  },

  hero_beastmaster = {
    name = "Cronan", hp = 550, armor = 0, magic_armor = 0, dodge = 0, respawn = 20, speed = 75,
    melee = {damage = 30, cooldown = 1},
    skills = {
      boarmaster = {label = "Boarmaster", cooldown = 10, note = "Max counts 1/2/2",
        summon = {
          hp = {160, 160, 320}, armor = 0, magic_armor = 0, dodge = 0,
          melee_damage = {30, 30, 30}, melee_cooldown = {2, 1, 1},
        }},
      stampede = {label = "Stampede", values = {2, 3, 4}, cooldown = 25,
        duration = {3, 4, 5}, stun_chance = {0.25, 0.3, 0.35}, stun_duration = {1.5, 2.5, 3.5},
        note = "Attack cooldown = fts(6), attack.damage = 15, radius = 32.5"},
      falconer = {label = "Falconer", values = {27, 45, 81}, cooldown = 3},
      deep_lashes = {label = "Deep Lashes", values = {26, 62, 108}, cooldown = 8.9},
      regeneration = {label = "Regeneration", values = {6, 12, 18}},
    },
  },

  hero_voodoo_witch = {
    name = "Bruxa", hp = 350, armor = 0, magic_armor = 0, dodge = 0, respawn = 15, speed = 72,
    melee = {damage = 34.5, cooldown = 1},
    ranged = {damage = 34.5, cooldown = 1.5},
    skills = {
      laughing_skulls = {label = "Laughing Skulls", values = {6, 7, 8}, cooldown = 1.1,
        note = "4 base damage",
        -- "Skulls damage" row: damage 8 every 0.22 s.
        skull_damage = 8, skull_cooldown = 0.22,
        skull_note = "Assuming 100% uptime, magical damage, max shots = 8"},
      skull_sacrifice = {label = "Skull Sacrifice", values = {12, 24, 36},
        ranged_cooldown = 1.76, note = "Assuming 100% uptime, physical damage"},
      bone_dance = {label = "Bone Dance", values = {3, 4, 5}},
      dread_aura = {label = "Dread Aura", values = {0.1, 0.2, 0.3},
        damage = 1, damage_cooldown = 1, note = "True damage"},
      voodoo_doll = {label = "Voodoo Doll", values = {200, 400, 600}, cooldown = 20,
        note = "70% slow, 0.4 duration"},
    },
  },

  hero_pirate = {
    name = "Captain Blackthorne", hp = 450, armor = 0, magic_armor = 0, dodge = 0, respawn = 20,
    speed = 75,
    melee = {damage = 31.5, cooldown = 1},
    ranged = {damage = 109, cooldown = 6},
    note = "30% pickpocket, 5-10 gold",
    skills = {
      swordsmanship = {label = "Swordmanship", values = {3, 9, 18}},
      looting = {label = "Looting", values = {0.1, 0.2, 0.3}},
      toughness = {label = "Toughness", values = {30, 90, 180}},
      rum_and_bang = {label = "Rum and Bang!", values = {48, 84, 120}, cooldown = 12,
        note = "Range = 25.6-140.8, radius = 38.4"},
      kraken = {label = "Release the Kraken", values = {108, 135, 162}, cooldown = 16,
        slow = {0.5, 0.5, 0.5},
        note = "Range = 50-200, 2 min targets in 60 range, radius = 40, 3s duration",
        slow_note = "Radius = 40, 3s duration"},
    },
  },

  hero_wizard = {
    name = "Nivus", hp = 250, armor = 0, magic_armor = 0, dodge = 0, respawn = 18,
    speed = nil, -- blank in the ReBBB sheet (vanilla sheet: 45)
    melee = {damage = 15.5, cooldown = 1},
    ranged = {damage = 63.25, cooldown = 1.5},
    note = "Range = 25-125, range damage 23-68 => 54-90",
    skills = {
      magic_missile = {label = "Magic Missile", values = {45, 125, 245}, cooldown = 10},
      chain_spell = {label = "Chain Spell", values = {126.5, 189.8, 253}, cooldown = 6},
      disintegrate = {label = "Disintegrate", values = {300, 600, 900}, cooldown = 25,
        note = "Max counts 4/6/8"},
      arcane_reach = {label = "Arcane Reach", values = {1.25, 1.5, 1.75}},
      arcane_focus = {label = "Arcane Focus", values = {6, 12, 18}},
    },
  },

  hero_priest = {
    name = "Dierdre", hp = 360, armor = 0, magic_armor = 0, dodge = 0, respawn = 15, speed = 90,
    melee = {damage = 39, cooldown = 1},
    ranged = {damage = 39, cooldown = 1.433},
    skills = {
      holy_light = {label = "Holy Light", values = {2, 3, 4}, cooldown = 6,
        healing = {25, 50, 75}, revive = {0.1, 0.2, 0.3}, note = "Range = 125"},
      consecrate = {label = "Consecrate", values = {1.2, 1.35, 1.5}, cooldown = 8,
        duration = {6, 10, 14}, note = "Doesn't target barracks"},
      wings_of_light = {label = "Wings of Light", values = {2, 4, 6},
        duration = {10, 20, 30}, note = "Min distance = 100, 20% bonus armor"},
      blessed_armor = {label = "Blessed Armor", values = {25, 50, 75}}, -- armor percent
      divine_health = {label = "Divine Health", values = {30, 90, 180}},
    },
  },

  hero_giant = {
    name = "Grawl", hp = 700, armor = 0.5, magic_armor = 0, dodge = 0, respawn = 25, speed = 48,
    melee = {damage = 30.5, cooldown = 1.3},
    note = "Regen 30 => 100 every 1s => 2s",
    skills = {
      boulder_throw = {label = "Blouder Throw", values = {40, 60, 100}, cooldown = 13,
        note = "Range = 100-300, radius = 86.4, explosive damage"},
      stomp = {label = "Stomp", values = {48, 84, 128}, cooldown = 14, stun_duration = {2, 3, 4}},
      bastion = {label = "Bastion", values = {2, 3, 3}, max_bonus_damage = {6, 12, 18},
        note = "Every 5s, max distance = 100"},
      shard_punch = {label = "Shard Punch", values = {90.5, 150.5, 210.5}, cooldown = 12,
        instakill_chance = {1, 1, 1}, note = "Damage adds on a basic attack",
        instakill_note = "If the enemy has lower HP than 1/2x Grawl's max HP, calculate after "
          .. "the punch damage, isn't affected by Hard Rock"},
      hard_rock = {label = "Hard Rock", values = {50, 150, 300}},
    },
  },

  hero_alien = {
    name = "Sha'tra", hp = 400, armor = 0.4, magic_armor = 0, dodge = 0, respawn = 15,
    speed = nil, -- blank in the sheet
    melee = {damage = 28, cooldown = 1},
    skills = {
      energy_glaive = {label = "Energy Glaive", values = {22, 30, 35}, cooldown = 6.933,
        note = "True damage"},
      purification_protocol = {label = "Purification Protocol", values = {80, 160, 240},
        cooldown = 16,
        note = "True damage, range = 125, jump_range = 150, switch_targets_every = fts(31)"},
      abduction = {label = "Abduction", values = {250, 600, 1000}, cooldown = 30,
        max_targets = {1, 2, 3}, instakill_l3 = 1, note = "Range 200 => 50, radius = 33"},
      vibro_blades = {label = "Vibro Blades", values = {5, 10, 15}, note = "True damage"},
      final_countdown = {label = "Final Countdown", values = {100, 200, 300}, cooldown = 25,
        note = "Radius = 75, true damage"},
    },
  },

  hero_crab = {
    name = "Karkinos", hp = 500, armor = 0.75, magic_armor = 0, dodge = 0, respawn = 20,
    speed = 57,
    melee = {damage = 28, cooldown = 1.2},
    skills = {
      iron_pincer = {label = "Iron Pincer", values = {5, 10, 20}},
      battle_hardened = {label = "Battle Hardened", values = {0.35, 0.5, 0.65}, cooldown = 4,
        note = "4s duration, trigger_factor = 0.4"},
      pincer_attack = {label = "Pincer Attack", values = {37.5, 75, 150}, cooldown = 8,
        note = "damage_size = v(120, 25), max_range = 110, min_count = 2",
        open_question = "* Can be buffed by Iron Pincer?"},
      shoulder_cannon = {label = "Shoulder Cannon", values = {30, 45, 70}, cooldown = 10,
        slow = {0.4, 0.5, 0.6}, slow_duration = {4, 5, 8},
        note = "Range = 19.2-256, radius = 65, physical damage",
        slow_note = "Radius = 65, water duration = 0.167s (fts(5))"},
      burrow = {label = "Burrow", values = {33, 54, 87}, note = "min_distance = 100"},
    },
  },

  hero_monk = {
    name = "Kutsao", hp = 400, armor = 0, magic_armor = 0, dodge = 0, respawn = 18, speed = 90,
    melee = {damage = 30, cooldown = 1},
    skills = {
      snake_style = {label = "Snake Style", values = {40, 60, 80}, cooldown = 14,
        damage_reduction = {0.2, 0.4, 0.6}, note = "Can't target boss, stackable, true damage"},
      dragon_style = {label = "Dragon Style", values = {75, 150, 225}, cooldown = 16,
        note = "Radius 50 => 150, true damage"},
      tiger_style = {label = "Tiger Style", values = {100, 200, 300}, cooldown = 16,
        note = "True damage"},
      leopard_style = {label = "Leopard Style", values = {120, 300, 560}, cooldown = 25,
        note = "Range = 100"},
      crane_style = {label = "Crane Style", values = {20, 40, 60}, cooldown = 2,
        dodge_chance = {0.2, 0.4, 0.6}, note = "2s min cooldown"},
    },
  },

  hero_van_helsing = {
    name = "Dante", hp = 500, armor = 0, magic_armor = 0, dodge = 0, respawn = 15, speed = 72,
    melee = {damage = 57, cooldown = 1.033},
    ranged = {damage = 57, cooldown = 1.5},
    note = "Range = 50-140",
    skills = {
      akimbo_style = {label = "Akimbo Style", values = {4, 6, 8}, cooldown = 15,
        note = "Range = 50-140, 2 minimum targets, physical damage"},
      silver_bullet = {label = "Silver Bullet", values = {140, 230, 320}, cooldown = 15,
        note = "Range = 50-210, 2x damage against werewolf, true damage"},
      holy_grenade = {label = "Holy Grenade", values_s = {5, 10, 15}, cooldown = 15,
        note = "Range = 50-150"},
      relic_of_power = {label = "Relic of Power", values = {0.25, 0.5, 1}, cooldown = 20},
      beacon_of_light = {label = "Beacon of Light", values = {1.25, 1.35, 1.5}},
    },
  },

  hero_minotaur = {
    name = "Kahz", hp = 550, armor = 0.4, magic_armor = 0, dodge = 0, respawn = 20, speed = 90,
    melee = {damage = 48, cooldown = 1.067},
    skills = {
      bull_rush = {label = "Bull Rush", values = {20, 35, 60}, cooldown = 10,
        run_damage = {15, 25, 35}, stun_duration = {2, 3, 4},
        note = "Range = 150-350, radius/width = 50"},
      blood_axe = {label = "Blood Axe", values = {2, 3, 4}, note = "True damage"},
      daedalus_maze = {label = "Daedalus' Maze", values_s = {2, 4, 6}, cooldown = 15,
        note = "Range = 200-9000"},
      roar_of_fury = {label = "Roar of Fury", values = {1.25, 1.5, 1.75}, cooldown = 30,
        note = "4s duration, can't target barracks"},
      doom_spin = {label = "Doom Spin", values = {33, 66, 99}, cooldown = 16,
        note = "Radius = 75, 2 min targets, physical damage"},
    },
  },

  hero_monkey_god = {
    name = "Saitam", hp = 400, armor = 0.45, magic_armor = 0, dodge = 0, respawn = 20, speed = 90,
    melee = {damage = 30, cooldown = 1},
    note = "min_distance = 300, extra_speed = 90",
    skills = {
      spinning_pole = {label = "Spinning Pole", values = {40, 75, 120}, cooldown = 20,
        note = "2 min targets, radius = 90, physical damage"},
      tetsubo_storm = {label = "Tetsubo Storm", values = {120, 210, 300}, cooldown = 20,
        note = "Physical damage"},
      monkey_palm = {label = "Monkey Palm", values_s = {1, 2, 3}, cooldown = 14,
        silence_duration_s = {5, 10, 15}},
      angry_god = {label = "Angry God", values = {1.25, 1.45, 1.65}, cooldown = 45,
        note = "5 min targets, 4s =>1s duration, 2s => 5s mod duration"},
      divine_nature = {label = "Divine Nature", values = {3, 6, 9}},
    },
  },

  hero_dragon = {
    name = "Ashbite", hp = 600, armor = 0, magic_armor = 0, dodge = 0, respawn = 30, speed = 90,
    ranged = {damage = 42, cooldown = 1.8},
    note = "Range = 0-140, radius = 40, true damage, random targeting",
    skills = {
      blazing_breath = {label = "Blazing Breath", values = {45, 90, 135}, cooldown = 10,
        note = "Range = 50-180, radius = 60 => 80, true damage"},
      -- Unlabeled sheet row under Feast; the analysis reads it as instakill chance.
      feast = {label = "Feast", values = {250, 500, 750}, cooldown = 30,
        instakill_chance = {0.2, 0.4, 0.6}, note = "Range = 0-60"},
      fiery_mist = {label = "Fiery Mist", values = {0.3, 0.4, 0.5}, cooldown = 14,
        slow_duration_s = {3, 4, 5}, note = "Range = 40-160, radius = 70"},
      wildfire_barrage = {label = "Wildfire Barrage", values = {120, 240, 360}, cooldown = 18,
        note = "Range= 180-375, radius = 40, true damage"},
      reign_of_fire = {label = "Reign of Fire", values = {6, 18, 30}, note = "3s duration"},
    },
  },

  hero_dracolich = {
    name = "Bonehart", hp = 650, armor = 0, magic_armor = 0, dodge = 0, respawn = 30, speed = 90,
    ranged = {damage = 39.5, cooldown = 1.8},
    note = "Range = 0-120, radius = 40, true damage, random targeting Attack rate is slower "
      .. "than the 1.5s cooldown in the code",
    skills = {
      spine_rain = {label = "Spine Rain", values = {144, 224, 320}, cooldown = 20,
        note = "Range = 0-125, radius = 50, true damage"},
      bone_golem = {label = "Bone Golem", cooldown = 15,
        note = "Range = 25-75, 20/30/40s duration",
        summon = {
          hp = {80, 120, 160}, armor = 0, magic_armor = 0, dodge = 0,
          melee_damage = {4, 6, 8}, melee_cooldown = {2, 2, 2},
        }},
      plague_carrier = {label = "Lague Carrier", values = {75, 100, 125}, cooldown = 20,
        duration = {4, 5, 6}, note = "Range nodes = 10-50, radius = 45, true damage",
        -- "Dsease damage" row: only the L3 cell (6) and a 1 s tick are filled.
        disease_damage_l3 = 6, disease_tick = 1, disease_note = "4s duration"},
      disease_nova = {label = "Disease Nova", values = {40, 70, 100}, cooldown = 29,
        note = "Range 0-75, 3 min targets, true damage"},
      unstable_disease = {label = "Unstable Disease", values = {10, 20, 30},
        note = "Radius = 60, true damage"},
    },
  },
}

function M.get(template_name)
  return M.heroes[template_name]
end

return M
