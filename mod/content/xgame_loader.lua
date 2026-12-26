-- Ports towers and hero sets from another game's packed files into the running
-- game: templates run in a private pass, then only the listed names are copied
-- into the live db; colliding frames, sounds and strings go in under a tag.
-- Not a sandbox: the one gate is that every file comes from the source exe's
-- allowlist. Never compile a chunk from any other source or from peer bytes.
local log = require("mod.logger").get("XGAME")
local xlog = require("mod.logger").get("XSOUNDS")
local xgame = require("mod.content.xgame")
local xgame_buffs = require("mod.coop.xgame_buffs")
local xgame_upgrades = require("mod.content.xgame_upgrades")

local M = {}

-- M.new re-runs this chunk with (source, registry); require passes a module name.
local SELF = debug.getinfo(1, "f").func
local SRC, REG = ...
if type(SRC) ~= "table" then SRC, REG = nil, nil end
if type(REG) ~= "table" then REG = {taken = {}, list = {}} end

M.TAG = "krf__"
M.GAME = "kr2"                                   -- Frontiers' KR_GAME
M.ASSETS = "krf/_assets/kr2-desktop"

-- The only Lua files run from the mount, in run (and hash) order.
M.CHUNKS = {
  {key = "components", file = "krf/all/components.lua"},
  {key = "templates", file = "krf/all/templates.lua"},
  {key = "game_scripts", file = "krf/kr2/game_scripts.lua"},
  {key = "game_templates", file = "krf/kr2/game_templates.lua"},
}
M.ANIMATIONS_FILE = "krf/kr2/data/game_animations.lua"
M.MENUS_FILE = "krf/kr2/data/tower_menus_data.lua"
M.SOUNDS_FILE = M.ASSETS .. "/sounds/sounds.lua"
M.UPGRADES_FILE = "krf/kr2/upgrades.lua"

M.TEMPLATES = {
  "tower_crossbow", "arrow_crossbow", "multishot_crossbow",
  "mod_crossbow_eagle", "decal_crossbow_eagle_preview",
}
M.TOWERS = {"tower_crossbow"}
-- Template fields holding name lists (towers, enemies, mods), not templates to load.
M.NAME_LISTS = {excluded_templates = true, invalid_templates = true, remove_mods = true,
  bans = true}
-- Must match xgame.OGG_NAMES[1]; no ".", "/", "\" or ":" before ".ogg".
M.SOUND_FILE = "^[%w_%-%[%]]+%.ogg$"
M.MODIFIERS = {"mod_crossbow_eagle"}
M.ANIM_PREFIXES = {"shootercrossbow_", "crossbow_eagle_"}
M.SOUNDS = {"CrossbowTauntReady", "CrossbowEagle", "CrossbowTauntMultishoot",
  "CrossbowTauntEagle"}
M.STRING_PREFIX = "TOWER_CROSSBOW_"
-- base: the host template whose sprite 1 (the plot terrain) the tower takes.
M.MENU = {type = "crossbow", from_type = "archer", from_level = 3, tower = "tower_crossbow",
  base = "tower_archer_1"}
M.MENUS = {M.MENU}
M.STRING_PREFIXES = {"TOWER_CROSSBOW_"}
M.STRING_TAGS = {}
M.FRAME_TAGS = {}
-- GUARD[class][host game]: flags a ported ability also picks with abroad, so it
-- skips an enemy its own game guards against that class (bits are only added).
M.GUARD = {
  kill = {kr1 = {"F_INSTAKILL", "F_DISINTEGRATED"}, kr2 = {"F_INSTAKILL", "F_DISINTEGRATED"},
    kr3 = {"F_INSTAKILL", "F_DISINTEGRATED"}},
  stop = {kr1 = {"F_STUN"}, kr2 = {"F_STUN"}, kr3 = {"F_STUN"}},
  move = {kr1 = {"F_TELEPORT"}, kr2 = {"F_TWISTER"}, kr3 = {"F_TELEPORT"}},
}
-- Where a guarded check's vis_flags sit: a list (index needed) or one table.
M.GUARD_AT = {attacks = {"attacks", "list"}, melee = {"melee", "attacks"},
  timed_attacks = {"timed_attacks", "list"}, ranged = {"ranged", "attacks"},
  aura = {"aura"}, modifier = {"modifier"}}
M.GUARDS = {}
-- Read per level, so a set's home-game templates are never changed.
M.SET_GUARD_GAMES = {kr3 = true}
M.CORPSE_GUARDS = {}
M.UNIT_GUARDS = {"multishot_crossbow"}
-- Wheel places a ported build item may take, in order; must match the pager's
-- SLOT_ORDER and CLASH. Items with no free place get none (the pager's).
M.WHEEL_PLACES = {5, 3, 4}
M.WHEEL_COVERS = {[6] = 1, [7] = 2, [8] = 4}   -- the barracks' rally at 8 sits on 4
-- Places follow this plan's order, never load order. New ports append rows
-- after existing ones so earlier towers keep their places.
M.WHEEL_PLAN = {
  kr1 = {
    archer = {{"kr2", "tower_crossbow"}, {"kr3", "tower_arcane"}, {"kr3", "tower_silver"},
      {"kr2", "tower_totem"}},
    barrack = {{"kr2", "tower_templar"}, {"kr3", "tower_blade"}, {"kr3", "tower_forest"},
      {"kr2", "tower_assassin"}},
    mage = {{"kr3", "tower_wild_magus"}, {"kr3", "tower_high_elven"},
      {"kr2", "tower_archmage"}, {"kr2", "tower_necromancer"}},
    engineer = {{"kr3", "tower_druid"}, {"kr3", "tower_entwood"}, {"kr2", "tower_mech"},
      {"kr2", "tower_dwaarp"}},
  },
  kr2 = {
    archer = {{"kr3", "tower_arcane"}, {"kr1", "tower_musketeer"}, {"kr1", "tower_ranger"},
      {"kr3", "tower_silver"}},
    barrack = {{"kr3", "tower_blade"}, {"kr1", "tower_paladin"}, {"kr1", "tower_barbarian"},
      {"kr3", "tower_forest"}},
    mage = {{"kr3", "tower_wild_magus"}, {"kr1", "tower_arcane_wizard"},
      {"kr1", "tower_sorcerer"}, {"kr3", "tower_high_elven"}},
    engineer = {{"kr1", "tower_tesla"}, {"kr1", "tower_bfg"}, {"kr3", "tower_druid"},
      {"kr3", "tower_entwood"}},
  },
  kr3 = {
    archer = {{"kr2", "tower_crossbow"}, {"kr1", "tower_musketeer"}, {"kr1", "tower_ranger"},
      {"kr2", "tower_totem"}},
    barrack = {{"kr2", "tower_templar"}, {"kr1", "tower_paladin"}, {"kr1", "tower_barbarian"},
      {"kr2", "tower_assassin"}},
    mage = {{"kr1", "tower_arcane_wizard"}, {"kr1", "tower_sorcerer"},
      {"kr2", "tower_archmage"}, {"kr2", "tower_necromancer"}},
    rock_thrower = {{"kr1", "tower_tesla"}, {"kr1", "tower_bfg"}, {"kr2", "tower_mech"},
      {"kr2", "tower_dwaarp"}},
  },
}
-- ref / ref_kro: a host frame of the same atlas whose ref_scale is used.
M.ATLASES = {
  {file = "go_towers", ref = "archer_tower_0001", ref_kro = "archer_towers_0001", tag = false,
    stems = {"CossbowHunter_", "CrossbowHunterDecalDotted", "proy_crossbow_special"}},
  {file = "gui_common", ref = "main_icons_0001", ref_kro = "main_icons_0005", tag = true,
    stems = {"main_icons_0025", "special_icons_0028", "special_icons_0029"}},
  {file = "gui_portraits", ref = "info_portraits_towers_0001", tag = true,
    stems = {"info_portraits_towers_0009"}},
}

-- Tower port spec: templates, anim_prefixes, sounds, string_prefixes, menu and
-- atlases are required; check_port validates every optional field. A name
-- the host also has goes in tagged when its art or sound differs, and uses
-- the host's (shared, host_sounds) when identical or named by shared engine code.
M.TEMPLAR = {
  templates = {"tower_templar", "soldier_templar"},
  anim_prefixes = {"soldiertemplar_", "towertemplar_door_", "towertemplar_fire_"},
  sounds = {"TemplarTauntReady", "TemplarTaunt", "TemplarArterial", "TemplarHolygrail",
    "TemplarTauntTauntOne", "TemplarTauntTauntTwo", "TemplarTauntThree"},
  string_prefixes = {"TOWER_TEMPLAR_", "SOLDIER_TEMPLAR_"},
  menu = {type = "templar", from_type = "barrack", from_level = 3, tower = "tower_templar",
    base = "tower_barrack_1"},
  atlases = {
    {file = "go_towers", ref = "archer_tower_0001", ref_kro = "archer_towers_0001", tag = false,
      stems = {"Templar_", "TemplarTower_Fire_", "tower_templars_layer"}},
    {file = "gui_common", ref = "main_icons_0001", ref_kro = "main_icons_0005", tag = true,
      stems = {"main_icons_0023", "special_icons_0025", "special_icons_0026",
        "special_icons_0027"}},
    {file = "gui_portraits", ref = "info_portraits_towers_0001", tag = true,
      stems = {"info_portraits_towers_0007", "info_portraits_soldiers_0004"}},
  },
}
M.MECH = {
  templates = {"tower_mech", "soldier_mecha", "bomb_mecha", "missile_mecha", "oil_mecha",
    "ps_missile_mecha"},
  anim_prefixes = {"towermecha_layer", "soldiermecha_", "soldiermechaoil_",
    "missile_mecha_", "explosion_fragment", "explosion_air"},
  sounds = {"MechTauntReady", "MechSpawn", "MechTaunt", "MechWalk", "MechSteam", "MechOil",
    "MechTauntMissile", "MechTauntSlow"},
  string_prefixes = {"TOWER_MECH_"},
  menu = {type = "mecha", from_type = "engineer", from_level = 3, tower = "tower_mech",
    base = "tower_engineer_1",
    hosts = {kr3 = {from_type = "rock_thrower", base = "tower_rock_thrower_1"}}},
  atlases = {
    {file = "go_towers", ref = "archer_tower_0001", ref_kro = "archer_towers_0001", tag = false,
      stems = {"Mecha_", "mech_bomb", "mech_missile_", "tower_mechs_layer9_"}},
    {file = "go_towers", ref = "archer_tower_0001", ref_kro = "archer_towers_0001", tag = false,
      stems = {"explosion_fragment_", "explosion_air_", "particle_smokelet"},
      shared = {"explosion_fragment_", "explosion_air_", "particle_smokelet"}},
    {file = "go_decals", ref = "archer_tower_0001", ref_kro = "archer_towers_0001", tag = false,
      stems = {"Mecha_Shit", "tower_mechs_layer"}},
    {file = "gui_common", ref = "main_icons_0001", ref_kro = "main_icons_0005", tag = true,
      stems = {"main_icons_0028", "special_icons_0038", "special_icons_0039"}},
    {file = "gui_portraits", ref = "info_portraits_towers_0001", tag = true,
      stems = {"info_portraits_towers_0012"}},
  },
}
M.DWAARP = {
  templates = {"tower_dwaarp", "drill", "decal_dwaarp_pulse", "decal_dwaarp_scorched",
    "decal_dwaarp_scorched_water", "decal_dwaarp_smoke", "decal_dwaarp_smoke_water",
    "decal_dwaarp_tower_scorched"},
  anim_prefixes = {"towerdwaarp_", "drill_ground", "drill_water"},
  guards = {{template = "tower_dwaarp", at = "attacks", index = 3, class = "kill"}},
  sounds = {"EarthquakeTauntReady", "EarthquakeTauntDrill", "EarthquakeTauntScorched",
    "EarthquakeAttack", "EarthquakeLavaSmash", "EarthquakeDrillIn", "EarthquakeDrillOut"},
  string_prefixes = {"TOWER_DWAARP_"},
  menu = {type = "dwaarp", from_type = "engineer", from_level = 3, tower = "tower_dwaarp",
    base = "tower_engineer_1",
    hosts = {kr3 = {from_type = "rock_thrower", base = "tower_rock_thrower_1"}}},
  atlases = {
    {file = "go_towers", ref = "archer_tower_0001", ref_kro = "archer_towers_0001", tag = false,
      stems = {"EarthquakeTower_0", "EarthquakeTower_Base", "EarthquakeTower_Glow_",
        "EarthquakeTower_HitSmoke_", "EarthquakeTower_drill", "EarthquakeTower_lights",
        "fire_small_", "fire_big_", "fire_boss_type1_"},
      shared = {"EarthquakeTower_HitSmoke_0", "fire_small_", "fire_big_", "fire_boss_type1_"}},
    {file = "go_decals", ref = "archer_tower_0001", ref_kro = "archer_towers_0001", tag = false,
      stems = {"EarthquakeTower_HitDecal", "EarthquakeTower_Lava"},
      shared = {"EarthquakeTower_HitDecal1", "EarthquakeTower_HitDecal2"}},
    {file = "gui_common", ref = "main_icons_0001", ref_kro = "main_icons_0005", tag = true,
      stems = {"main_icons_0027", "special_icons_0036", "special_icons_0037"}},
    {file = "gui_portraits", ref = "info_portraits_towers_0001", tag = true,
      stems = {"info_portraits_towers_0011"}},
  },
}
M.TOTEM = {
  templates = {"tower_totem", "axe_totem", "totem_weakness", "totem_silence",
    "mod_weakness_totem", "mod_silence_totem"},
  modifiers = {"totem_weakness", "totem_silence", "mod_weakness_totem", "mod_silence_totem"},
  anim_prefixes = {"shootertotem_", "totem_eyes_", "totem_fire", "totem_red_",
    "totem_violet_", "totem_water_fx_", "weakness_", "silence_"},
  anim_tags = {"weakness_big", "weakness_small"},
  sounds = {"TotemTauntReady", "TotemTauntTotemOne", "TotemTauntTotemTwo", "TotemSpirits",
    "TotemVanish", "TotemWeakness"},
  string_prefixes = {"TOWER_TOTEM_"},
  menu = {type = "totem", from_type = "archer", from_level = 3, tower = "tower_totem",
    base = "tower_archer_1"},
  atlases = {
    {file = "go_towers", ref = "archer_tower_0001", ref_kro = "archer_towers_0001", tag = false,
      stems = {"TotemTower", "TotemAxe_0001", "silence_"}},
    {file = "go_decals", ref = "archer_tower_0001", ref_kro = "archer_towers_0001", tag = false,
      stems = {"TotemAxe_0002", "TotemTower_GroundEffect"}},
    {file = "go_decals", ref = "archer_tower_0001", ref_kro = "archer_towers_0001", tag = true,
      stems = {"weakness_"}},
    {file = "gui_common", ref = "main_icons_0001", ref_kro = "main_icons_0005", tag = true,
      stems = {"main_icons_0026", "special_icons_0030", "special_icons_0031"}},
    {file = "gui_portraits", ref = "info_portraits_towers_0001", tag = true,
      stems = {"info_portraits_towers_0010"}},
  },
}
M.ARCHMAGE = {
  templates = {"tower_archmage", "bolt_archmage", "bolt_blast", "twister",
    "fx_bolt_archmage_hit", "ps_bolt_archmage_trail"},
  modifiers = {"twister"},
  anim_prefixes = {"shooterarchmage_", "bolt_archmage_", "bolt_blast_", "twister_"},
  anim_tags = {"states_small"},
  guards = {{template = "tower_archmage", at = "attacks", index = 2, class = "stop"},
    {template = "tower_archmage", at = "attacks", index = 2, class = "move"},
    {template = "twister", at = "aura", class = "stop"},
    {template = "twister", at = "aura", class = "move"}},
  sounds = {"ArchmageTauntReady", "ArchmageTauntTwister", "ArchmageTauntExplosion",
    "ArchmageBoltSummon", "ArchmageBoltTravel", "ArchmageCriticalExplosion",
    "ArchmageTwisterTravel"},
  string_prefixes = {"TOWER_ARCHMAGE_"},
  menu = {type = "archmage", from_type = "mage", from_level = 3, tower = "tower_archmage",
    base = "tower_mage_1"},
  atlases = {
    {file = "go_towers", ref = "archer_tower_0001", ref_kro = "archer_towers_0001", tag = false,
      stems = {"ArchMageGuy_", "ArchMageTower", "ArchMageTwister_", "proy_archbolt_"}},
    {file = "go_towers", ref = "archer_tower_0001", ref_kro = "archer_towers_0001", tag = true,
      stems = {"states_small_0083", "states_small_0084", "states_small_0085",
        "states_small_0086", "states_small_0087", "states_small_0088", "states_small_0089",
        "states_small_0090", "states_small_0091", "states_small_0092", "states_small_0093",
        "states_small_0094", "states_small_0095", "states_small_0096"}},
    {file = "gui_common", ref = "main_icons_0001", ref_kro = "main_icons_0005", tag = true,
      stems = {"main_icons_0022", "special_icons_0032", "special_icons_0033"}},
    {file = "gui_portraits", ref = "info_portraits_towers_0001", tag = true,
      stems = {"info_portraits_towers_0006"}},
  },
}
M.ASSASSIN = {
  templates = {"tower_assassin", "soldier_assassin"},
  anim_prefixes = {"soldierassassin_", "towerassassin_door_"},
  sounds = {"AssassinTauntReady", "AssassinTaunt", "AssassinSneakAttack", "AssassinGold",
    "AssassinTauntSneak", "AssassinTauntGold", "AssassinTauntCounter"},
  host_sounds = {"AssassinGold"},
  guards = {{template = "soldier_assassin", at = "melee", index = 3, class = "kill"}},
  string_prefixes = {"TOWER_ASSASSIN_", "SOLDIER_ASSASSIN_"},
  menu = {type = "assassin", from_type = "barrack", from_level = 3, tower = "tower_assassin",
    base = "tower_barrack_1"},
  atlases = {
    {file = "go_towers", ref = "archer_tower_0001", ref_kro = "archer_towers_0001", tag = false,
      stems = {"Soldier_Assassin", "tower_assasins_layer"}},
    {file = "gui_common", ref = "main_icons_0001", ref_kro = "main_icons_0005", tag = true,
      stems = {"main_icons_0024", "special_icons_0022", "special_icons_0023",
        "special_icons_0024"}},
    {file = "gui_portraits", ref = "info_portraits_towers_0001", tag = true,
      stems = {"info_portraits_towers_0008", "info_portraits_soldiers_0005"}},
  },
}
M.NECROMANCER = {
  templates = {"tower_necromancer", "bolt_necromancer", "fx_bolt_necromancer_hit",
    "ps_bolt_necromancer_trail", "pestilence", "necromancer_aura", "death_rider_aura",
    "mod_death_rider", "soldier_death_rider", "soldier_skeleton", "soldier_skeleton_knight"},
  unused_deps = {"soldier_sand_warrior", "soldier_dracolich_golem"},
  template_tags = {"bolt_necromancer", "fx_bolt_necromancer_hit"},
  sprite_tags = {"bolt_necromancer"},
  anim_tags = {"skeleton", "skeleton_warrior"},
  frame_tags = {"proy_Necromancer_particle"},
  corpse_guards = {"necromancer_aura"},
  anim_prefixes = {"shooternecromancer_", "towernecromancer_fx", "pestilence_fx_",
    "soldier_death_rider_", "soldier_skeleton_"},
  sounds = {"NecromancerTauntReady", "NecromancerBolt", "NecromancerPestilence",
    "NecromancerSummon", "DeathKnightTaunt", "NecromancerTauntDeath_Knight",
    "NecromancerTauntPestilence"},
  string_prefixes = {"TOWER_NECROMANCER_", "SOLDIER_SKELETON_", "SOLDIER_DEATH_RIDER_"},
  menu = {type = "necromancer", from_type = "mage", from_level = 3, tower = "tower_necromancer",
    base = "tower_mage_1"},
  atlases = {
    {file = "go_towers", ref = "archer_tower_0001", ref_kro = "archer_towers_0001", tag = false,
      stems = {"NecomancerMage_", "NecromancerTower", "NecromancerDeathKnight_",
        "NecroPestilenceDecalSmoke_", "NecroPestilenceSmoke_", "proy_Necromancer_0"}},
    {file = "go_towers", ref = "archer_tower_0001", ref_kro = "archer_towers_0001", tag = true,
      stems = {"skeleton_", "proy_Necromancer_particle"}},
    {file = "go_decals", ref = "archer_tower_0001", ref_kro = "archer_towers_0001", tag = false,
      stems = {"NecroPestilenceDecal", "NecromancerDeathKnight_Aura_",
        "NecromancerSkeletonAura"}},
    {file = "gui_common", ref = "main_icons_0001", ref_kro = "main_icons_0005", tag = true,
      stems = {"main_icons_0021", "special_icons_0034", "special_icons_0035"}},
    {file = "gui_portraits", ref = "info_portraits_towers_0001", tag = true,
      stems = {"info_portraits_towers_0005", "info_portraits_soldiers_0006",
        "info_portraits_soldiers_0007", "info_portraits_soldiers_0008"}},
  },
}
M.TOWER_PORTS = {M.TEMPLAR, M.MECH, M.DWAARP, M.TOTEM, M.ARCHMAGE, M.ASSASSIN,
  M.NECROMANCER}
-- Templates a copied one names but that are never made abroad (not copied).
M.UNUSED_DEPS = {}

-- Carries the mod and revive fx that Origins' barracks star upgrades add.
M.BLADE = {
  templates = {"tower_blade", "soldier_blade", "pop_bladesinger", "mod_moon_forged_blades_blade",
    "fx_soldier_barrack_revive"},
  anim_prefixes = {"soldier_blade_", "tower_blade_door_", "fx_soldier_barrack_revive"},
  anim_tags = {"hero_priest_revive"},
  sounds = {"ElvesBarrackBladesingerTaunt", "ElvesBarrackBladesingerPerfectParryTaunt",
    "ElvesBarrackBladesingerBladeDanceTaunt", "ElvesBarrackBladesingerSwirlingEdge",
    "TowerBladesingerBladedance", "TowerBladesingerPerfectParry"},
  string_prefixes = {"TOWER_BLADE_", "TOWER_BARRACKS_BLADE_", "ELVES_SOLDIER_BARRACKS_"},
  menu = {type = "blade", from_type = "barrack", from_level = 3, tower = "tower_blade",
    base = "tower_barrack_1"},
  -- Door frames 0080 and 0097-0100 are aliases of 0076-0079.
  atlases = {
    {file = "go_towers", ref = "archer_tower_0001", tag = false,
      stems = {"bladeSinger_", "barracks_towers_layer1_0076", "barracks_towers_layer2_0076",
        "barracks_towers_layer2_0077", "barracks_towers_layer2_0078",
        "barracks_towers_layer2_0079", "barracks_towers_layer2_0080",
        "barracks_towers_layer2_0097", "barracks_towers_layer2_0098",
        "barracks_towers_layer2_0099", "barracks_towers_layer2_0100", "elven_pops_0014"}},
    {file = "go_towers", ref = "archer_tower_0001", tag = true, stems = {"hero_priest_revive_"}},
    {file = "gui_common", ref = "main_icons_0001", tag = true,
      stems = {"main_icons_0104", "special_icons_0104", "special_icons_0105",
        "special_icons_0106"}},
    {file = "gui_portraits", ref = "info_portraits_towers_0001", tag = true,
      stems = {"info_portraits_towers_0005", "portraits_sc_0036"}},
  },
}
-- string_tags: KR1's arcane wizard already owns the TOWER_ARCANE_* keys.
M.ARCANE = {
  templates = {"tower_arcane", "arrow_arcane", "arrow_arcane_burst", "arrow_arcane_slumber",
    "aura_arcane_burst", "decal_arcane_burst_ground", "fx_arcane_slumber_explosion",
    "fx_arrow_arcane_hit", "mod_arrow_arcane", "mod_arrow_arcane_slumber", "pop_arcane",
    "ps_arrow_arcane_special", "mod_blood_elves"},
  anim_prefixes = {"tower_arcane_shooter_", "tower_arcane_bubbles", "arcane_slumber_",
    "arcane_burst_explosion", "fx_arrow_arcane_hit"},
  sounds = {"ElvesArcherArcaneTaunt", "ElvesArcherArcaneBurstTaunt",
    "ElvesArcherArcaneSleepTaunt", "TowerArcaneExplotion", "TowerArcanePreloadAndTravel",
    "TowerArcaneWaterEnergyBlast"},
  string_prefixes = {"TOWER_ARCANE_"},
  string_tags = {"TOWER_ARCANE_"},
  menu = {type = "arcane", from_type = "archer", from_level = 3, tower = "tower_arcane",
    base = "tower_archer_1"},
  atlases = {
    {file = "go_towers", ref = "archer_tower_0001", tag = false,
      stems = {"archer_arcane_", "archer_towers_0004", "elven_pops_0009"}},
    {file = "go_decals", ref = "archer_tower_0001", tag = false,
      stems = {"archer_arcane_"}},
    {file = "gui_common", ref = "main_icons_0001", tag = true,
      stems = {"main_icons_0108", "special_icons_0100", "special_icons_0101"}},
    {file = "gui_portraits", ref = "info_portraits_towers_0001", tag = true,
      stems = {"info_portraits_towers_0009"}},
  },
}
-- Star-upgrade templates are made at run time by the tower's update, so they
-- must be carried or the host indexes a nil entity.
M.WILD_MAGUS = {
  templates = {"tower_wild_magus", "bolt_wild_magus", "ray_wild_magus", "mod_eldritch",
    "mod_ward", "eldritch_enemy_decal", "fx_eldritch_explosion", "fx_ray_wild_magus_hit",
    "fx_wild_magus_hit", "ps_bolt_wild_magus", "pop_crit_wild_magus", "mod_teleport_wild_magus",
    "fx_teleport_orange"},
  modifiers = {"mod_ward"},
  anim_prefixes = {"tower_wild_magus_", "bolt_wild_magus_", "ray_wild_magus", "mod_eldritch",
    "mod_ward_decal", "fx_eldritch_explosion", "fx_ray_wild_magus_hit", "fx_teleport_orange"},
  guards = {{template = "mod_teleport_wild_magus", at = "modifier", class = "move"}},
  sounds = {"ElvesMageWildMagusTaunt", "ElvesMageWildMagusDoomTaunt",
    "ElvesMageWildMagusSilenceTaunt", "TowerWildMagusBoltcast", "TowerWildMagusDisruptionCast",
    "TowerWildMagusDoomCast", "TowerWildMagusDoomExplote", "TowerWildMagusDoomLoop"},
  string_prefixes = {"TOWER_MAGE_WILD_MAGUS_"},
  menu = {type = "wild_magus", from_type = "mage", from_level = 3, tower = "tower_wild_magus",
    base = "tower_mage_1"},
  -- No "_" on the decal stem: ipad stores _0001 as an alias of the bare name.
  atlases = {
    {file = "go_towers", ref = "archer_tower_0001", tag = false,
      stems = {"mage_wild_", "mage_towers_layer1_0097", "mage_towers_layer2_0097",
        "elven_pops_0024", "mage_teleport_orange_big_"}},
    {file = "go_decals", ref = "archer_tower_0001", tag = false,
      stems = {"mage_wild_silence_decal"}},
    {file = "gui_common", ref = "main_icons_0001", tag = true,
      stems = {"main_icons_0106", "special_icons_0115", "special_icons_0116"}},
    {file = "gui_portraits", ref = "info_portraits_towers_0001", tag = true,
      stems = {"info_portraits_towers_0007"}},
  },
}
-- The bear's spawn and death fx are named by string concat, so listed by hand.
-- shared: the explosion frames are the entwood's too; loading twice collides.
M.DRUID = {
  templates = {"tower_druid", "rock_druid", "druid_shooter_nature", "druid_shooter_sylvan",
    "soldier_druid_bear", "ray_druid_sylvan", "mod_druid_sylvan", "mod_druid_sylvan_affected",
    "pop_druid_henge", "fx_rock_druid_launch", "fx_rock_explosion", "decal_rock_crater",
    "fx_druid_bear_spawn_effect", "fx_druid_bear_spawn_rune", "fx_druid_bear_spawn_decal",
    "fx_druid_bear_death_effect", "fx_druid_bear_death_rune", "fx_druid_bear_death_decal",
    "mod_shocking_impact"},
  modifiers = {"mod_druid_sylvan"},
  anim_prefixes = {"tower_druid_shooter_", "druid_stone", "soldier_druid_bear_",
    "fx_druid_bear_", "fx_rock_druid_launch", "fx_rock_explosion", "mod_druid_sylvan",
    "ray_druid_sylvan"},
  sounds = {"ElvesRockHengeTaunt", "ElvesRockHengeSylvanCurseTaunt",
    "TowerDruidHengeBearAttack", "TowerDruidHengeBearDeath", "TowerDruidHengeBearSummon",
    "TowerDruidHengeRockSummon", "TowerDruidHengeRockThrow", "TowerDruidHengeSylvanCurseCast",
    "TowerStoneDruidBoulderExplote", "TowerStoneDruidBoulderThrow",
    "SoldierDruidBearRallyChange"},
  sound_defs = {{id = "SoldierDruidBearRallyChange", files = {"Viking_Transform.ogg"},
    source_group = "TAUNTS", gain = 1, loop = false}},
  string_prefixes = {"TOWER_DRUID_HENGE_", "TOWER_STONE_DRUID_", "ELVES_SOLDIER_BEAR_"},
  menu = {type = "druid", from_type = "rock_thrower", from_level = 3, tower = "tower_druid",
    base = "tower_rock_thrower_1",
    hosts = {kr1 = {from_type = "engineer", base = "tower_engineer_1"},
      kr2 = {from_type = "engineer", base = "tower_engineer_1"}}},
  atlases = {
    {file = "go_towers", ref = "archer_tower_0001", tag = false,
      stems = {"artillery_henge_", "artillery_thrower_explosion_", "artillery_base_0005",
        "elven_pops_0016"},
      shared = {"artillery_thrower_explosion_"}},
    {file = "go_decals", ref = "archer_tower_0001", tag = false,
      stems = {"artillery_henge_curse_decal"}},
    {file = "gui_common", ref = "main_icons_0001", tag = true,
      stems = {"main_icons_0111", "special_icons_0111", "special_icons_0112"}},
    {file = "gui_portraits", ref = "info_portraits_towers_0001", tag = true,
      stems = {"info_portraits_towers_0012", "portraits_sc_0065"}},
  },
}
M.ENTWOOD = {
  templates = {"tower_entwood", "rock_entwood", "rock_firey_nut", "aura_fiery_nut",
    "mod_fiery_nut", "mod_clobber", "decal_clobber_1", "decal_clobber_2", "fx_clobber_smoke",
    "fx_clobber_smoke_ring", "fx_fiery_nut_explosion", "fx_rock_explosion", "decal_rock_crater",
    "pop_entwood", "mod_shocking_impact"},
  modifiers = {"mod_clobber"},
  anim_prefixes = {"tower_entwood_", "fx_clobber_smoke", "fx_fiery_nut_explosion",
    "decal_fiery_nut_scorched", "fx_rock_explosion"},
  frame_tags = {"EarthquakeTower_HitDecal1", "EarthquakeTower_HitDecal2"},
  anim_tags = {"EarthquakeTower_HitSmoke", "fire_small", "fire_big", "fire_boss_type1"},
  sprite_tags = {"fire"},
  sounds = {"ElvesRockEntwoodTaunt", "ElvesRockEntwoodClobberingTaunt",
    "ElvesRockEntwoodFieryNutsTaunt", "TowerEntwoodClobber", "TowerEntwoodLeaves",
    "TowerEntwoodCocoThrow", "TowerEntwoodCocoExplosion", "TowerEntwoodFieryExplote"},
  string_prefixes = {"TOWER_ENTWOOD_", "TOWER_FIERY_NUTS_"},
  menu = {type = "entwood", from_type = "rock_thrower", from_level = 3, tower = "tower_entwood",
    base = "tower_rock_thrower_1",
    hosts = {kr1 = {from_type = "engineer", base = "tower_engineer_1"},
      kr2 = {from_type = "engineer", base = "tower_engineer_1"}}},
  atlases = {
    {file = "go_towers", ref = "archer_tower_0001", tag = false,
      stems = {"artillery_tree_", "artillery_thrower_explosion", "rodOfDragonfire_explosion",
        "elven_pops_0017"},
      shared = {"artillery_thrower_explosion_", "rodOfDragonfire_explosion"}},
    {file = "go_towers", ref = "archer_tower_0001", tag = true,
      stems = {"EarthquakeTower_HitSmoke", "fire_small", "fire_big", "fire_boss_type1"}},
    {file = "go_decals", ref = "archer_tower_0001", tag = false,
      stems = {"artillery_tree_scorched", "artillery_tree_smoke"}},
    {file = "go_decals", ref = "archer_tower_0001", tag = true,
      stems = {"EarthquakeTower_HitDecal1", "EarthquakeTower_HitDecal2"}},
    {file = "gui_common", ref = "main_icons_0001", tag = true,
      stems = {"main_icons_0110", "special_icons_0113", "special_icons_0114"}},
    {file = "gui_portraits", ref = "info_portraits_towers_0001", tag = true,
      stems = {"info_portraits_towers_0011"}},
  },
}
M.SILVER = {
  templates = {"tower_silver", "arrow_silver", "arrow_silver_long", "arrow_silver_mark",
    "arrow_silver_mark_long", "arrow_silver_sentence", "arrow_silver_sentence_long",
    "fx_arrow_silver_mark_hit", "fx_arrow_silver_sentence_hit", "fx_arrow_silver_sentence_shot",
    "mod_arrow_silver_mark", "pop_golden", "ps_arrow_silver_mark", "mod_blood_elves"},
  anim_prefixes = {"tower_silver_shooter_", "arrow_silver_mark_particle_",
    "fx_arrow_silver_"},
  sounds = {"ElvesArcherGoldenBowTaunt", "ElvesArcherGoldenBowCrimsonTaunt",
    "ElvesArcherGoldenBowMarkTaunt", "TowerGoldenBowArrowShot", "TowerGoldenBowFlareHit",
    "TowerGoldenBowFlareShot", "TowerGoldenBowInstakillArrowShot", "TowerGoldenBowInstakill"},
  string_prefixes = {"TOWER_SILVER_"},
  menu = {type = "silver", from_type = "archer", from_level = 3, tower = "tower_silver",
    base = "tower_archer_1"},
  atlases = {
    {file = "go_towers", ref = "archer_tower_0001", tag = false,
      stems = {"archer_silver_", "archer_towers_0005", "elven_pops_0010"}},
    {file = "go_decals", ref = "archer_tower_0001", tag = false,
      stems = {"archer_silver_"}},
    {file = "gui_common", ref = "main_icons_0001", tag = true,
      stems = {"main_icons_0109", "special_icons_0102", "special_icons_0103"}},
    {file = "gui_portraits", ref = "info_portraits_towers_0001", tag = true,
      stems = {"info_portraits_towers_0010"}},
  },
}
-- Star-upgrade templates are made at run time by bolt_elves.update: carried.
M.HIGH_ELVEN = {
  templates = {"tower_high_elven", "bolt_high_elven_strong", "bolt_high_elven_weak",
    "fx_bolt_high_elven_strong_hit", "fx_bolt_high_elven_weak_hit", "high_elven_sentinel",
    "mod_ray_high_elven_sentinel_hit", "mod_timelapse", "pop_crit_high_elven",
    "pop_high_elven", "pop_mage", "ps_bolt_high_elven", "ps_high_elven_sentinel",
    "ray_high_elven_sentinel", "timelapse_enemy_decal", "mod_teleport_high_elven",
    "fx_teleport_blue"},
  modifiers = {"mod_timelapse"},
  anim_prefixes = {"tower_high_elven_shooter_", "bolt_high_elven_", "high_elven_sentinel_",
    "ray_high_elven_sentinel", "fx_ray_high_elven_sentinel_hit", "mod_timelapse_",
    "fx_teleport_blue"},
  guards = {{template = "mod_teleport_high_elven", at = "modifier", class = "move"},
    {template = "tower_high_elven", at = "attacks", index = 2, class = "stop"},
    {template = "mod_timelapse", at = "modifier", class = "stop"}},
  sounds = {"ElvesMageHighElvenTaunt", "ElvesMageHighElvenSentinelTaunt",
    "ElvesMageHighElvenTimelapseTaunt", "TowerHighMageBoltCast", "TowerWizardBasicBolt",
    "TowerHighMageSentinelActivate", "TowerHighMageSentinelShot", "TowerHighMageTimecast",
    "TowerHighMageTimeCastEnd"},
  string_prefixes = {"TOWER_MAGE_HIGH_ELVEN_"},
  menu = {type = "high_elven", from_type = "mage", from_level = 3, tower = "tower_high_elven",
    base = "tower_mage_1"},
  atlases = {
    {file = "go_towers", ref = "archer_tower_0001", tag = false,
      stems = {"mage_highElven_", "mage_towers_layer1_0098", "elven_pops_0001",
        "elven_pops_0007", "elven_pops_0025", "mage_teleport_lightBlue_big_"}},
    {file = "go_decals", ref = "archer_tower_0001", tag = false,
      stems = {"mage_highElven_"}},
    {file = "gui_common", ref = "main_icons_0001", tag = true,
      stems = {"main_icons_0107", "special_icons_0117", "special_icons_0118"}},
    {file = "gui_portraits", ref = "info_portraits_towers_0001", tag = true,
      stems = {"info_portraits_towers_0008"}},
  },
}
-- decal_eerie_root_1/_2 are named by string concat in the garden's insert.
M.FOREST = {
  templates = {"tower_forest", "soldier_forest", "spear_forest", "spear_forest_oak",
    "fx_spear_forest_oak_hit", "fx_forest_circle", "mod_forest_circle", "aura_forest_eerie",
    "mod_forest_eerie_slow", "mod_forest_eerie_dps", "decal_eerie_root_1",
    "decal_eerie_root_2", "pop_forest_keeper", "mod_moon_forged_blades_forest"},
  unused_deps = {"fx_soldier_barrack_revive"},
  modifiers = {"aura_forest_eerie", "mod_forest_eerie_slow", "mod_forest_eerie_dps"},
  anim_prefixes = {"soldier_forest_", "tower_forest_door_", "fx_spear_forest_oak_hit",
    "decal_mod_forest_circle", "decal_eerie_roots_"},
  sounds = {"ElvesBarrackForestKeeperTaunt", "ElvesBarrackForestKeeperCircleOfLifeTaunt",
    "ElvesBarrackForestKeeperEerieTaunt", "ElvesBarrackForestKeeperOakSpearTaunt",
    "TowerForestKeeperNormalSpear", "TowerForestKeeperAncientSpear",
    "TowerForestKeeperCircleOfHealing", "TowerForestKeeperEerieGarden"},
  string_prefixes = {"TOWER_FOREST_KEEPERS_", "ELVES_SOLDIER_FOREST_KEEPER_"},
  menu = {type = "forest", from_type = "barrack", from_level = 3, tower = "tower_forest",
    base = "tower_barrack_1"},
  atlases = {
    {file = "go_towers", ref = "archer_tower_0001", tag = false,
      stems = {"forestKeeper_", "barracks_towers_layer1_0101", "barracks_towers_layer2_0101",
        "elven_pops_0015"}},
    {file = "go_decals", ref = "archer_tower_0001", tag = false,
      stems = {"forestKeeper_soldierBuff_decal_"}},
    {file = "gui_common", ref = "main_icons_0001", tag = true,
      stems = {"main_icons_0105", "special_icons_0107", "special_icons_0109",
        "special_icons_0110"}},
    {file = "gui_portraits", ref = "info_portraits_towers_0001", tag = true,
      stems = {"info_portraits_towers_0006", "portraits_sc_0037"}},
  },
}
-- HOSTS never holds GAME: a source's towers never go into its own game.
M.ORIGINS = {
  TAG = "kro__", GAME = "kr3", ASSETS = "kro/_assets/kr3-desktop",
  CHUNKS = {
    {key = "components", file = "kro/all/components.lua"},
    {key = "templates", file = "kro/all/templates.lua"},
    {key = "game_scripts", file = "kro/kr3/game_scripts.lua"},
    {key = "game_templates", file = "kro/kr3/game_templates.lua"},
  },
  ANIMATIONS_FILE = "kro/kr3/data/game_animations.lua",
  MENUS_FILE = "kro/kr3/data/tower_menus_data.lua",
  UPGRADES_FILE = "kro/kr3/upgrades.lua",
  HOSTS = {kr1 = true, kr2 = true},
  TOWER_PORTS = {M.BLADE, M.ARCANE, M.WILD_MAGUS, M.DRUID, M.ENTWOOD, M.SILVER,
    M.HIGH_ELVEN, M.FOREST},
}

M.PALADIN = {
  templates = {"tower_paladin", "soldier_paladin", "mod_healing_paladin",
    "decal_paladin_holystrike"},
  anim_prefixes = {"soldier_paladin_", "towerbarracklvl4_paladin_door_", "tower_paladin_flag",
    "decal_paladin_holystrike"},
  sounds = {"BarrackPaladinTaunt", "BarrackPaladinHealingTaunt",
    "BarrackPaladinHolyStrikeTaunt", "BarrackPaladinShieldTaunt", "HealingSound"},
  string_prefixes = {"TOWER_PALADINS_", "SOLDIER_PALADIN_"},
  menu = {type = "paladin", from_type = "barrack", from_level = 3, tower = "tower_paladin",
    base = "tower_barrack_1"},
  atlases = {
    {file = "go_towers", ref = "archer_tower_0001", ref_kro = "archer_towers_0001", tag = false,
      stems = {"soldier_lvl4_paladin_", "tower_barracks_lvl4_Paladins_layer", "paladinFlag_"}},
    {file = "go_decals", ref = "archer_tower_0001", ref_kro = "archer_towers_0001", tag = false,
      stems = {"decal_holystrike_"}},
    {file = "gui_common", ref = "main_icons_0001", ref_kro = "main_icons_0005", tag = true,
      stems = {"main_icons_0008", "special_icons_0006", "special_icons_0007",
        "special_icons_0009"}},
    {file = "gui_portraits", ref = "info_portraits_towers_0001", tag = true,
      stems = {"info_portraits_towers_0005", "info_portraits_sc_0004"}},
  },
}
-- Origins lacks the smoke fx animations; without KR1's keys and frames those
-- fx never end (a timed fx with no animation is never removed).
M.MUSKETEER = {
  templates = {"tower_musketeer", "shotgun_musketeer", "shotgun_musketeer_sniper",
    "shotgun_musketeer_sniper_instakill", "bomb_musketeer", "fx_explosion_shrapnel",
    "ps_shotgun_musketeer"},
  anim_prefixes = {"tower_musketeer_shooter_", "ps_shotgun_musketeer", "explosion_shrapnel",
    "fx_rifle_smoke", "smoke_bullet"},
  sounds = {"ArcherMusketeerTaunt", "ArcherMusketeerSniperTaunt",
    "ArcherMusketeerShrapnelTaunt"},
  string_prefixes = {"TOWER_MUSKETEERS_"},
  frame_tags = {"bullet", "bombs_0007"},
  menu = {type = "musketeer", from_type = "archer", from_level = 3, tower = "tower_musketeer",
    base = "tower_archer_1"},
  atlases = {
    {file = "go_towers", ref = "archer_tower_0001", ref_kro = "archer_towers_0001", tag = false,
      stems = {"tower_archer_musketeer_shooter_", "archer_tower_0004", "explosion_shrapnel_",
        "particle_sniper_bullet_"}},
    {file = "go_towers", ref = "archer_tower_0001", ref_kro = "archer_towers_0001", tag = true,
      stems = {"bullet", "bombs_0007"}},
    {file = "go_towers", ref = "archer_tower_0001", ref_kro = "archer_towers_0001", tag = false,
      stems = {"fx_rifle_smoke_", "fx_bullet_smoke_"},
      shared = {"fx_rifle_smoke_", "fx_bullet_smoke_"}},
    {file = "gui_common", ref = "main_icons_0001", ref_kro = "main_icons_0005", tag = true,
      stems = {"main_icons_0010", "special_icons_0003", "special_icons_0005"}},
    {file = "gui_portraits", ref = "info_portraits_towers_0001", tag = true,
      stems = {"info_portraits_towers_0004"}},
  },
}
M.RANGER = {
  templates = {"tower_ranger", "arrow_ranger", "aura_ranger_thorn", "mod_ranger_poison",
    "mod_thorn"},
  anim_prefixes = {"tower_ranger_shooter_", "tower_ranger_druid_", "mod_thorn_small_",
    "mod_thorn_big_"},
  sounds = {"ArcherRangerTaunt", "ArcherRangerPoisonTaunt", "ArcherRangerThornTaunt",
    "ThornSound"},
  string_prefixes = {"TOWER_RANGERS_"},
  menu = {type = "ranger", from_type = "archer", from_level = 3, tower = "tower_ranger",
    base = "tower_archer_1"},
  atlases = {
    {file = "go_towers", ref = "archer_tower_0001", ref_kro = "archer_towers_0001", tag = false,
      stems = {"tower_archer_ranger_shooter_", "tower_archer_druid_", "thorn_small_",
        "thorn_big_", "archer_tower_0005"}},
    {file = "gui_common", ref = "main_icons_0001", ref_kro = "main_icons_0005", tag = true,
      stems = {"main_icons_0011", "special_icons_0008", "special_icons_0002"}},
    {file = "gui_portraits", ref = "info_portraits_towers_0001", tag = true,
      stems = {"info_portraits_towers_0006"}},
  },
}
-- SOLDIER_BARBARIAN_NAME is in every game; only the random names are added.
M.BARBARIAN = {
  templates = {"tower_barbarian", "soldier_barbarian", "axe_barbarian"},
  anim_prefixes = {"soldier_barbarian_", "towerbarracklvl4_barbarian_door_"},
  sounds = {"BarrackBarbarianTaunt", "BarrackBarbarianDoubleAxesTaunt",
    "BarrackBarbarianTwisterTaunt", "BarrackBarbarianThrowingAxesTaunt"},
  string_prefixes = {"TOWER_BARBARIANS_", "SOLDIER_BARBARIAN_RANDOM_"},
  menu = {type = "barbarian", from_type = "barrack", from_level = 3, tower = "tower_barbarian",
    base = "tower_barrack_1"},
  atlases = {
    {file = "go_towers", ref = "archer_tower_0001", ref_kro = "archer_towers_0001", tag = false,
      stems = {"soldier_lvl4_barbarian_", "tower_barrack_lvl4_Barbarians_layer",
        "barbarian_axe_"}},
    {file = "go_decals", ref = "archer_tower_0001", ref_kro = "archer_towers_0001", tag = false,
      stems = {"decal_axe"}},
    {file = "gui_common", ref = "main_icons_0001", ref_kro = "main_icons_0005", tag = true,
      stems = {"main_icons_0009", "special_icons_0012", "special_icons_0013",
        "special_icons_0019"}},
    {file = "gui_portraits", ref = "info_portraits_towers_0001", tag = true,
      stems = {"info_portraits_towers_0012", "info_portraits_sc_0005"}},
  },
}
-- string_tags: Origins' arcane archer already owns the TOWER_ARCANE_* keys.
M.ARCANE_WIZARD = {
  templates = {"tower_arcane_wizard", "ray_arcane", "ray_arcane_disintegrate", "mod_ray_arcane",
    "mod_ray_arcane_disintegrate", "aura_teleport_arcane", "mod_teleport_arcane",
    "fx_teleport_arcane", "mod_arcane_shatter", "mod_slow_curse"},
  anim_prefixes = {"tower_arcane_wizard_", "fx_tower_arcane_wizard_teleport",
    "fx_teleport_arcane_", "aura_teleport_arcane", "mod_ray_arcane", "ray_arcane",
    "desintegrate_enemy_"},
  anim_tags = {"states_big", "states_small"},
  guards = {{template = "tower_arcane_wizard", at = "attacks", index = 2, class = "kill"},
    {template = "tower_arcane_wizard", at = "attacks", index = 3, class = "move"},
    {template = "aura_teleport_arcane", at = "aura", class = "move"},
    {template = "mod_teleport_arcane", at = "modifier", class = "move"}},
  sounds = {"MageArcaneTaunt", "MageArcaneDesintegrateTaunt", "MageArcaneTeleporthTaunt",
    "ArcaneRaySound", "DesintegrateSound", "TeleporthSound"},
  string_prefixes = {"TOWER_ARCANE_"},
  string_tags = {"TOWER_ARCANE_"},
  menu = {type = "arcane_wizard", from_type = "mage", from_level = 3,
    tower = "tower_arcane_wizard", base = "tower_mage_1"},
  atlases = {
    {file = "go_towers", ref = "archer_tower_0001", ref_kro = "archer_towers_0001", tag = false,
      stems = {"arcane_tower_", "arcane_shooter_", "arcane_teleport_effect_", "arcanehit_",
        "ray_arcane_", "ray_desintegrate_"}},
    -- states_big 1-10 (teleport), 33-47 (death); states_small 1-10, 33-47,
    -- 59-72 (air death). The stems also take 30-32 and 48-49, unused.
    {file = "go_towers", ref = "archer_tower_0001", ref_kro = "archer_towers_0001", tag = true,
      stems = {"states_big_000", "states_big_0010", "states_big_003", "states_big_004",
        "states_small_000", "states_small_0010", "states_small_003", "states_small_004",
        "states_small_0059", "states_small_006", "states_small_0070", "states_small_0071",
        "states_small_0072"}},
    {file = "go_decals", ref = "archer_tower_0001", ref_kro = "archer_towers_0001", tag = false,
      stems = {"decal_teleportal_"}},
    {file = "gui_common", ref = "main_icons_0001", ref_kro = "main_icons_0005", tag = true,
      stems = {"main_icons_0006", "special_icons_0015", "special_icons_0016"}},
    {file = "gui_portraits", ref = "info_portraits_towers_0001", tag = true,
      stems = {"info_portraits_towers_0008"}},
  },
}
-- sound_tags: Frontiers has a different TeslaAttack sound.
M.TESLA = {
  templates = {"tower_tesla", "ray_tesla", "mod_ray_tesla", "aura_tesla_overcharge",
    "mod_tesla_overcharge", "ps_tesla_overcharge"},
  modifiers = {"mod_tesla_overcharge"},
  anim_prefixes = {"tower_tesla_", "ray_tesla", "mod_tesla_hit_", "decal_tesla_overcharge"},
  sounds = {"EngineerTeslaTaunt", "EngineerTeslaChargedBoltTaunt",
    "EngineerTeslaOverchargeTaunt", "TeslaAttack"},
  sound_tags = {"TeslaAttack"},
  string_prefixes = {"TOWER_TESLA_"},
  menu = {type = "tesla", from_type = "engineer", from_level = 3, tower = "tower_tesla",
    base = "tower_engineer_1",
    hosts = {kr3 = {from_type = "rock_thrower", base = "tower_rock_thrower_1"}}},
  atlases = {
    {file = "go_towers", ref = "archer_tower_0001", ref_kro = "archer_towers_0001", tag = false,
      stems = {"artillery_lvl4_tesla_", "ray_tesla_", "teslahit_", "static_particle_"}},
    {file = "gui_common", ref = "main_icons_0001", ref_kro = "main_icons_0005", tag = true,
      stems = {"main_icons_0012", "special_icons_0010", "special_icons_0011"}},
    {file = "gui_portraits", ref = "info_portraits_towers_0001", tag = true,
      stems = {"info_portraits_towers_0009"}},
  },
}
-- Origins lacks the explosion fx animations; KR1's fill them or the fx never end.
M.BFG = {
  templates = {"tower_bfg", "bomb_bfg", "bomb_bfg_cluster", "bomb_bfg_fragment", "missile_bfg"},
  anim_prefixes = {"tower_bfg_", "missile_bfg_", "explosion_big", "explosion_air",
    "explosion_fragment"},
  sounds = {"EngineerBfgTaunt", "EngineerBfgMissileTaunt", "EngineerBfgClusterTaunt"},
  string_prefixes = {"TOWER_BFG_"},
  frame_tags = {"bombs_0005", "bombs_0006"},
  menu = {type = "bfg", from_type = "engineer", from_level = 3, tower = "tower_bfg",
    base = "tower_engineer_1",
    hosts = {kr3 = {from_type = "rock_thrower", base = "tower_rock_thrower_1"}}},
  atlases = {
    {file = "go_towers", ref = "archer_tower_0001", ref_kro = "archer_towers_0001", tag = false,
      stems = {"artillery_lvl4_bfg_", "missile_000"}},
    {file = "go_towers", ref = "archer_tower_0001", ref_kro = "archer_towers_0001", tag = true,
      stems = {"bombs_0004", "bombs_0005", "bombs_0006"}},
    {file = "go_towers", ref = "archer_tower_0001", ref_kro = "archer_towers_0001", tag = false,
      stems = {"explosion_big_", "explosion_air_", "explosion_fragment_", "particle_smokelet"},
      shared = {"explosion_big_", "explosion_air_", "explosion_fragment_", "particle_smokelet"}},
    {file = "gui_common", ref = "main_icons_0001", ref_kro = "main_icons_0005", tag = true,
      stems = {"main_icons_0013", "special_icons_0017", "special_icons_0018"}},
    {file = "gui_portraits", ref = "info_portraits_towers_0001", tag = true,
      stems = {"info_portraits_towers_0002"}},
  },
}
-- The sheep are enemies, so only the host's polymorph makes them.
M.SORCERER = {
  templates = {"tower_sorcerer", "bolt_sorcerer", "ray_sorcerer_polymorph",
    "mod_polymorph_sorcerer", "mod_sorcerer_curse_dps", "mod_sorcerer_curse_armor",
    "enemy_sheep_ground", "enemy_sheep_fly", "soldier_elemental", "fx_bolt_sorcerer_hit",
    "fx_mod_polymorph_sorcerer_small", "fx_mod_polymorph_sorcerer_big", "ps_bolt_sorcerer"},
  anim_prefixes = {"tower_sorcerer_", "bolt_sorcerer_", "enemy_sheep_",
    "fx_mod_polymorph_sorcerer_", "fx_tower_sorcerer_polymorph", "mod_sorcerer_curse_",
    "ray_sorcerer_polymorph", "soldier_elemental_", "ground_hit_smoke"},
  anim_tags = {"states_small", "states_big"},
  sounds = {"MageSorcererTaunt", "RockElementalRally", "RockElementalDeath", "Sheep",
    "PolymorphSound"},
  sound_tags = {"PolymorphSound"},
  string_prefixes = {"TOWER_SORCERER_", "ENEMY_SHEEP_"},
  polymorph_flyers = {mod = "mod_polymorph_sorcerer", sheep = "enemy_sheep_fly"},
  menu = {type = "sorcerer", from_type = "mage", from_level = 3, tower = "tower_sorcerer",
    base = "tower_mage_1"},
  atlases = {
    {file = "go_towers", ref = "archer_tower_0001", ref_kro = "archer_towers_0001", tag = false,
      stems = {"sorcerer_shooter_", "sorcerer_tower_", "sorcererbolt", "ray_polymorph_",
        "fx_polymorph_", "curse_small_", "curse_big_", "curse_boss_type1_",
        "soldier_elemental_"}},
    {file = "go_towers", ref = "archer_tower_0001", ref_kro = "archer_towers_0001", tag = true,
      stems = {"states_small_0011", "states_small_0012", "states_small_0013",
        "states_small_0014", "states_small_0015", "states_small_0016", "states_small_0017",
        "states_small_0018", "states_small_0019", "states_small_0020", "states_small_0021",
        "states_big_0011", "states_big_0012", "states_big_0013", "states_big_0014",
        "states_big_0015", "states_big_0016", "states_big_0017", "states_big_0018",
        "states_big_0019", "states_big_0020", "states_big_0021"}},
    {file = "go_towers", ref = "archer_tower_0001", ref_kro = "archer_towers_0001", tag = false,
      stems = {"fx_smoke_hitground_"}, shared = {"fx_smoke_hitground_"}},
    {file = "go_enemies_common", ref = "archer_tower_0001", ref_kro = "archer_towers_0001",
      tag = false, stems = {"sheep_"}},
    {file = "gui_common", ref = "main_icons_0001", ref_kro = "main_icons_0005", tag = true,
      stems = {"main_icons_0007", "special_icons_0001", "special_icons_0004"}},
    {file = "gui_portraits", ref = "info_portraits_towers_0001", tag = true,
      stems = {"info_portraits_towers_0011", "info_portraits_sc_0013",
        "info_portraits_sc_0017"}},
  },
}
-- Its files are the running exe's own, mounted at kr1x/.
M.KR1 = {
  TAG = "kr1__", GAME = "kr1", ASSETS = "kr1x/_assets/kr1-desktop",
  CHUNKS = {
    {key = "components", file = "kr1x/all/components.lua"},
    {key = "templates", file = "kr1x/all/templates.lua"},
    {key = "game_scripts", file = "kr1x/kr1/game_scripts.lua"},
    {key = "game_templates", file = "kr1x/kr1/game_templates.lua"},
  },
  ANIMATIONS_FILE = "kr1x/kr1/data/game_animations.lua",
  MENUS_FILE = "kr1x/kr1/data/tower_menus_data.lua",
  UPGRADES_FILE = "kr1x/kr1/upgrades.lua",
  HOSTS = {kr2 = true, kr3 = true},
  TOWER_PORTS = {M.PALADIN, M.MUSKETEER, M.RANGER, M.BARBARIAN, M.ARCANE_WIZARD, M.TESLA,
    M.BFG, M.SORCERER},
}
M.MAX_PORTS = 8                -- towers one source may carry (check_source)

M.MAX_DATA_BYTES = 1024 * 1024        -- atlas, sound and string tables
M.MAX_PNG_BYTES = 16 * 1024 * 1024
M.MAX_OGG_BYTES = 1024 * 1024
M.MAX_HASH_BYTES = 8 * 1024 * 1024    -- all CHUNKS + animations + menus

-- HOME_GAMES nil: the running exe's game, read on every call.
M.SOURCE = "frontiers"
M.HOME_GAMES = nil
M.TOWER_GAMES = {kr1 = true, kr3 = true}
M.SET_HOST_GAMES = {kr1 = true, kr3 = true}
M.ROOM_HOST_GAMES = {kr3 = true}
-- Hero sets whose art stays loaded at once, across all loaders (one per player).
M.MAX_KEPT_SETS = 2
M.HERO_SET_MODULES = {kr1 = "mod.content.xgame_kr1_heroes", kro = "mod.content.xgame_kro_heroes"}
-- all/scripts.lua defines these only for kr1/kr2; Origins passes read them as
-- empty tables so the pass completes (no copied template uses one).
M.KR12_SCRIPTS = {abomination_explosion_aura = true, werewolf_regen_aura = true,
  mod_lycanthropy = true, enemy_lycan = true, user_item_atomic_bomb = true,
  decal_atomic_bomb_plane = true, atomic_bomb = true, user_item_atomic_freeze = true,
  user_item_freeze = true, user_item_dynamite = true}
-- Shop item sets. frame_gate: a set whose templates name a frame missing from
-- the image db stays off, so no missing-frame error at draw. own_scripts: run
-- this file as the pass's scripts so KR1/KRF items keep them in Origins levels.
M.SHOP_SCRIPTS_FILE = "krf/all/scripts.lua"
M.SHOP_ATLAS_MODULE = "mod.content.shop_kro_atlas"
M.SHOP_REMAP = "kro_vfx_"
-- {stem of a missing Origins item frame, shop_kro_atlas frame}; first match wins.
M.SHOP_REMAP_FRAMES = {
  {"teleport_decal", "kro_vfx_teleport_vortex"},
  {"teleport_fx_medium", "kro_vfx_teleport_vortex"},
  {"teleport_bubble", "kro_vfx_timewarp_dome"},
  {"elynia_", "kro_vfx_elynia_pillar"},
  {"hornOfHeroism_", "kro_vfx_horn_crest"},
  {"rodOfDragonfire_totem", "kro_vfx_dragonfire_totem"},
  {"rodOfDragonfire_proy", "kro_vfx_dragonfire_fireball"},
}
do
local lend = type(xgame.SHOP_LEND) == "table" and xgame.SHOP_LEND or {}
M.SHOP_SETS = {
  krf = {
    {name = "shop_krf_art", always = true, hosts = {kr1 = true, kr3 = true}, templates = {},
      anim_prefixes = {"atomic_bomb_plane_", "small_freeze_explosion"}, sounds = {},
      string_prefix = "INAPP_",
      atlases = {
        {file = "go_towers", ref = "archer_tower_0001", ref_kro = "archer_towers_0001",
          tag = false, stems = lend.go_towers},
        {file = "go_decals", ref = "archer_tower_0001", ref_kro = "archer_towers_0001",
          tag = false, stems = lend.go_decals},
        {file = "gui_common", ref = "main_icons_0001", ref_kro = "main_icons_0005",
          tag = false, stems = lend.gui_common},
      }},
    {name = "shop_krf_items", always = true, hosts = {kr3 = true}, frame_gate = true,
      own_scripts = true, atlases = {}, anim_prefixes = {}, string_prefix = "INAPP_",
      templates = {"user_item_atomic_bomb", "decal_atomic_bomb_plane", "atomic_bomb",
        "decal_atomic_bomb_crater", "user_item_atomic_freeze", "decal_user_item_atomic_freeze_slab",
        "user_item_freeze", "mod_user_item_freeze", "decal_user_item_freeze",
        "fx_user_item_freeze_explosion", "user_item_hearts", "user_item_coins",
        "user_item_dynamite"},
      sounds = {"InAppAtomicBomb", "InAppAtomicBombFalling", "InAppFreeze",
        "InAppAtomicFreezeStart", "InAppAtomicFreezeEnd"}},
  },
  kro = {
    {name = "shop_kro_teleport_scroll", always = true, hosts = {kr1 = true, kr2 = true},
      frame_gate = true, frame_remap = M.SHOP_REMAP, atlases = {}, string_prefix = "INAPP_",
      templates = {"user_item_teleport_scroll", "mod_teleport_scroll", "fx_teleport_scroll"},
      anim_prefixes = {"decal_user_power_teleport", "fx_user_power_teleport"},
      sounds = {"ElvesInAppTeleportScroll"}},
    {name = "shop_kro_gem_timewarp", always = true, hosts = {kr1 = true, kr2 = true},
      frame_gate = true, frame_remap = M.SHOP_REMAP, atlases = {}, string_prefix = "INAPP_",
      templates = {"user_item_gem_timewarp", "mod_teleport_gem", "mod_slow_gem",
        "fx_gem_timewarp_bubble"},
      shared_templates = {"fx_teleport_scroll"},     -- mod_teleport_gem's fx (inherited)
      anim_prefixes = {"fx_user_power_teleport"},
      sounds = {"ElvesInAppTeleportGemEnemiesOut", "ElvesInAppTeleportGemEnemiesIn"}},
    {name = "shop_kro_wrath_of_elynia", always = true, hosts = {kr1 = true, kr2 = true},
      frame_gate = true, frame_remap = M.SHOP_REMAP, string_prefix = "INAPP_",
      -- decal_elynia_ray's white core is Origins' square_ffffff; KR1/KRF lack it.
      atlases = {{file = "go_towers", ref = "archer_tower_0001", tag = false,
        stems = {"square_ffffff"}, shared = {"square_ffffff"}}},
      templates = {"user_item_wrath_of_elynia", "mod_slow_elynia", "mod_kill_elynia",
        "decal_elynia_ray", "decal_elynia_big_explosion", "fx_elynia_creep_explosion",
        "fx_elynia_creep_ashes"},
      anim_prefixes = {"fx_elynia_particle", "decal_elynia_ray_hit",
        "fx_wrath_of_elynia_creep_explosion"},
      sounds = {"ElvesInAppTearOfElynie"}},
    {name = "shop_kro_horn_heroism", always = true, hosts = {kr1 = true, kr2 = true},
      frame_gate = true, frame_remap = M.SHOP_REMAP, atlases = {}, string_prefix = "INAPP_",
      templates = {"user_item_horn_heroism", "mod_horn_heroism_soldier", "mod_horn_heroism_tower"},
      anim_prefixes = {"mod_horn_heroism_", "decal_horn_heroism_guy_layerX"},
      sounds = {"ElvesInAppHornOfHeroism"}},
    {name = "shop_kro_rod_dragon_fire", always = true, hosts = {kr1 = true, kr2 = true},
      frame_gate = true, frame_remap = M.SHOP_REMAP, string_prefix = "INAPP_",
      templates = {"user_item_rod_dragon_fire", "bullet_rod_dragon_fire",
        "fx_bullet_rod_dragon_fire_hit", "ps_bullet_rod_dragon_fire"},
      anim_prefixes = {"rod_dragon_fire_", "bullet_rod_dragon_fire_", "ps_rod_dragon_fire_particle"},
      sounds = {"ElvesInAppRodDragon"},
      -- tower_entwood loads this frame too, hence shared.
      atlases = {{file = "go_towers", ref = "archer_tower_0001", tag = false,
        stems = {"rodOfDragonfire_explosion"}, shared = {"rodOfDragonfire_explosion"}}}},
    {name = "shop_kro_hand_midas", always = true, hosts = {kr1 = true, kr2 = true},
      frame_gate = true, frame_remap = M.SHOP_REMAP, atlases = {}, string_prefix = "INAPP_",
      templates = {"user_item_hand_midas"}, anim_prefixes = {},
      sounds = {"ElvesInAppHandOfMidas", "ElvesInAppHandOfMidasLoop"}},
  },
}
end
M.CROSSBOW = true
M.WRAP_KEY = "_mp_xgame_original_load"   -- E / A field holding the original load

-- Per source: xgame.lua field names this file reads, mapped to that game's.
M.READERS = {
  kro = {result = "origins_result", size = "origins_size", load_chunk = "origins_load_chunk",
    TEXTURE_SIZES = "ORIGINS_TEXTURE_SIZES", LOCALES = "ORIGINS_LOCALES",
    crop_page = "crop_page", OGG_NAMES = "ORIGINS_OGG_NAMES"},
  kr1 = {result = "kr1_result", size = "kr1_size", load_chunk = "kr1_load_chunk",
    TEXTURE_SIZES = "KR1_TEXTURE_SIZES", LOCALES = "KR1_LOCALES", crop_page = "crop_page",
    OGG_NAMES = "KR1_OGG_NAMES"},
}
M.CHUNK_KEYS = {"components", "templates", "game_scripts", "game_templates"}

-- A name not in map reads nil, never Frontiers' field of that name.
local function reader_view(map)
  local X = xgame
  return setmetatable({}, {__index = function(_, k) return map[k] ~= nil and X[map[k]] or nil end,
    __newindex = function() error("reader is read-only", 0) end})
end

local function source_name(tag)
  return type(tag) == "string" and tag:match("^(%l+%d*)__$") or nil
end

if SRC then
  M.SOURCE, M.TAG, M.GAME, M.ASSETS = source_name(SRC.TAG), SRC.TAG, SRC.GAME, SRC.ASSETS
  M.CHUNKS = {}
  for i, c in ipairs(SRC.CHUNKS) do M.CHUNKS[i] = {key = c.key, file = c.file} end
  M.ANIMATIONS_FILE, M.MENUS_FILE = SRC.ANIMATIONS_FILE, SRC.MENUS_FILE
  M.UPGRADES_FILE = SRC.UPGRADES_FILE                   -- optional
  M.SOUNDS_FILE = SRC.SOUNDS_FILE or M.ASSETS .. "/sounds/sounds.lua"
  M.TEMPLATES, M.TOWERS, M.MODIFIERS, M.ANIM_PREFIXES, M.SOUNDS, M.ATLASES = {}, {}, {}, {},
    {}, {}
  M.STRING_PREFIX, M.MENU, M.CROSSBOW = nil, nil, false
  M.MENUS, M.STRING_PREFIXES, M.TOWER_PORTS, M.TOWER_GAMES = {}, {}, SRC.TOWER_PORTS or {}, {}
  M.HOME_GAMES = {}
  M.SET_HOST_GAMES, M.SET_GUARD_GAMES, M.ROOM_HOST_GAMES = {}, {}, {}
  for g in pairs(SRC.HOSTS) do
    M.HOME_GAMES[g] = true
    M.SET_HOST_GAMES[g], M.SET_GUARD_GAMES[g] = true, true
    if #M.TOWER_PORTS > 0 then M.TOWER_GAMES[g] = true end
  end
  M.WRAP_KEY = "_mp_xgame_" .. M.SOURCE .. "_original_load"
  if type(REG.list[1]) == "table" then M.WHEEL_PLAN = REG.list[1].WHEEL_PLAN end
  xgame = reader_view(M.READERS[SRC.READER or M.SOURCE])
end
REG.taken[M.SOURCE], REG.taken[M.TAG] = true, true
if not SRC then REG.list[1] = M end            -- an instance: M.new adds it once made

M.installed = false
M.enabled = false
M.off_reason = nil
M.id = ""             -- handshake value: "" or "kr2#<12 hex>"
M.out_of_session = false
M.BUILD_OFF = SRC and SRC.PORTS_OFF or {}
-- port_off: for the session; level_off: this level only. After a rebuild
-- M.TOWER_PORTS holds only ports that are on; all_ports holds every port.
local port_off, level_off = {}, {}
local rebuild_ports   -- defined above M.install
local all_towers, all_ports = nil, nil
local function ports_all() return all_ports or M.TOWER_PORTS end
local base_len = {}
for k, v in pairs(M) do
  if type(v) == "table" then base_len[k] = #v end
end
base_len.BUILD_OFF = nil   -- grows at install (the module's ports), not by add_ports

local live = nil      -- engine modules (install opts in tests)
local chunks = {}     -- key -> compiled chunk
local data_fns = {}   -- file -> compiled data chunk, read once
local reported = {}   -- level error lines already logged at error
local anim_data = nil -- Frontiers' animations table (picked keys only)
local assets_done, sounds_done, deps_checked = false, false, false
local buffs_logged, buffs_note = false, nil
local flyers_logged = false
local copied = {}     -- name -> template this level added to KR1's db
-- A level runs A:load() then E:load(); the map screen calls E:load() alone
-- with no game atlases loaded, which is skipped quietly.
local level_pending = false
local sets = {}
local shop = {}
-- An id shared by several sets is the same def, added once; any other id
-- already in the host's sound db collides.
local xsounds = {}
local picker = nil
-- sound_db:init (campaign switch) makes new S.sounds tables, so every id
-- must go in again when this changes.
local sounds_db = nil
local towers_readd = false
local checked_db = nil

local function tower_game()
  local g = rawget(_G, "KR_GAME")
  if M.TOWER_GAMES[g] == true then return g end
  return nil
end

local function host_line(menu)
  local h = type(menu.hosts) == "table" and menu.hosts[rawget(_G, "KR_GAME")] or nil
  if type(h) == "table" then return h.from_type, h.base end
  return menu.from_type, menu.base
end

local function towers_on()
  return M.CROSSBOW or (SRC ~= nil and #ports_all() > 0)   -- off ones too
end

local MAX_REASON_LEN = 80

-- First line of an error, capped. Paths are blanked: they can hold the user name.
local function short(err)
  local s = tostring(err):match("^[^\n]*")
  s = s:gsub("%.%.%.[^'\"]-(:%d+:)", "<path>%1")
  s = s:gsub("%.%.%.[^'\"]*", "<path>")
  s = s:gsub("\\\\[^'\"]*", "<path>")
  s = s:gsub("%a:[/\\][^'\"]*", "<path>")
  return s:sub(1, MAX_REASON_LEN)
end

-- Logs at error the first time, at debug on repeats.
local function level_error(what, err)
  local line = what .. ": " .. short(err)
  if reported[line] then
    log.debug("%s", line)
  else
    reported[line] = true
    log.error("%s", line)
  end
end

local function off(reason)
  reason = short(reason)
  M.enabled = false
  M.off_reason = reason
  M.id = ""
  log.info("loader off: %s", reason)
end

local function starts_with(s, pre)
  return type(s) == "string" and s:sub(1, #pre) == pre
end

local function matches_any(name, stems)
  for _, stem in ipairs(stems) do
    if starts_with(name, stem) then return true end
  end
  return false
end

local function string_key(k)
  return matches_any(k, M.STRING_TAGS) and M.TAG .. k or k
end

local function list_set(list)
  local set = {}
  for _, v in ipairs(list) do set[v] = true end
  return set
end

-- A suffix, not a prefix, so checks on a name's start still match.
local function tagged_template(name)
  for _, p in ipairs(M.TOWER_PORTS) do
    for _, n in ipairs(p.template_tags or {}) do
      if n == name then return name .. "__" .. M.TAG:sub(1, -3) end
    end
  end
  return name
end
function M.live_template(name) return tagged_template(name) end

local function data_fn(name)
  local c = data_fns[name]
  if c then return c.fn, c.data end
  local fn, data = xgame.load_chunk(name, M.MAX_DATA_BYTES)
  if not fn then return nil, data end
  data_fns[name] = {fn = fn, data = data}
  return fn, data
end

local function data_table(name)
  local fn, why = data_fn(name)
  if not fn then return nil, why end
  setfenv(fn, {})
  local ok, t = pcall(fn)
  if not ok or type(t) ~= "table" then return nil, "bad data" end
  return t
end

--------------------------------------------------------------------------------
-- Templates: the private pass
--------------------------------------------------------------------------------

-- The private db during the pass, the live db after (scripts create at run time).
local function make_entity_proxy(pass)
  local wrapped = {}
  local proxy = {}
  setmetatable(proxy, {__index = function(_, k)
    local target = pass.loading and pass.db or live.E
    local v = target[k]
    if type(v) ~= "function" then return v end
    local cache = wrapped[target] or {}
    wrapped[target] = cache
    if not cache[k] then
      cache[k] = function(self, ...)
        if self == proxy then self = target end
        return v(self, ...)
      end
    end
    return cache[k]
  end, __newindex = function() error("entity_db is read-only here") end})
  return proxy
end

-- Redirects script literals naming a tagged sound id to the tagged copy.
local function sound_proxy()
  local S, map = live.S, {}
  for _, set in ipairs(sets) do
    for _, id in ipairs(set.spec.sound_tags or {}) do map[id] = M.TAG .. id end
  end
  for _, p in ipairs(M.TOWER_PORTS) do
    for _, id in ipairs(p.sound_tags or {}) do map[id] = M.TAG .. id end
  end
  if next(map) == nil then return nil end
  local proxy = {}
  return setmetatable(proxy, {__newindex = S, __index = function(_, k)
    local v = S[k]
    if type(v) ~= "function" then return v end
    return function(self, id, ...)
      if self == proxy then self = S end
      return v(self, map[id] or id, ...)
    end
  end})
end

-- Source scripts award their own achievement ids; an id the running game
-- lacks would log an error on every call, so the proxy skips it.
M.ACH_MODULE, M.ACH_DATA = "achievements", "data.achievements_data"
local function ach_known(id)
  local ok, data = pcall(live.require, M.ACH_DATA)
  if not ok or type(data) ~= "table" then return false end
  if type(data[id]) == "table" then return true end      -- by name after A:init
  for i = 1, #data do
    if type(data[i]) == "table" and data[i].name == id then return true end
  end
  return false
end
local function achievements_proxy(real)
  if type(real) ~= "table" then return real end
  local proxy, wrapped = {}, {}
  return setmetatable(proxy, {__newindex = real, __index = function(_, k)
    if type(real[k]) ~= "function" then return real[k] end
    wrapped[k] = wrapped[k] or function(self, id, ...)
      if self == proxy then self = real end
      if type(id) == "string" and not ach_known(id) then return nil end
      return real[k](self, id, ...)
    end
    return wrapped[k]
  end})
end

-- One run of the source's template files; returns the private db.
-- keep: scripts keep seeing the private db afterwards (hero room on the map).
local function run_pass(keep, own_scripts)
  local db = setmetatable({entities = {}, components = {}, last_id = 1},
    {__index = live.E})
  local pass = {db = db, loading = true}
  local shared = live.scripts()
  local loaded = {
    entity_db = make_entity_proxy(pass),
    scripts = setmetatable({}, {__index = function(t, k)
      local v = shared[k]
      if v == nil and M.KR12_SCRIPTS[k] then   -- an Origins level
        v = {}
        rawset(t, k, v)
      end
      return v
    end}),
    sound_db = sound_proxy(),
  }
  if own_scripts then
    if not shop.scripts_fn then error("template pass: shop scripts not read", 0) end
    loaded.scripts = nil
  end
  local env = setmetatable({KR_GAME = M.GAME}, {__index = _G})
  local function private_require(name)
    local v = loaded[name]
    if v ~= nil then return v end
    local fn = chunks[name]
    if not fn and own_scripts and name == "scripts" then fn = shop.scripts_fn end
    if not fn and name == M.ACH_MODULE then
      loaded[name] = achievements_proxy(live.require(name))
      return loaded[name]
    end
    -- A set's gs_defaults back the running GS in a private view; writes go to the real GS.
    if not fn and name == "game_settings" then
      local real, defs = live.require(name), {}
      for _, set in ipairs(sets) do
        local g = set.spec.gs_defaults
        for k, v in pairs(type(g) == "table" and g or {}) do defs[k] = v end
      end
      if type(real) ~= "table" or next(defs) == nil then return real end
      loaded[name] = setmetatable({}, {__newindex = real, __index = function(_, k)
        local v = real[k]
        if v == nil then v = defs[k] end
        return v
      end})
      return loaded[name]
    end
    if not fn then return live.require(name) end
    loaded[name] = true                    -- a cycle sees true, as require does
    setfenv(fn, env)
    local r = fn(name)
    if r ~= nil then loaded[name] = r end
    return loaded[name]
  end
  env.require = private_require
  local ok, err = pcall(function()
    private_require("components")
    private_require("templates")
    private_require("game_templates")
    if not own_scripts then
      xgame_upgrades.note_pass(M, pass, db, private_require, live)
    end
  end)
  pass.loading = keep == true
  if not ok then error("template pass: " .. tostring(err), 0) end
  for _, name in ipairs(M.TEMPLATES) do
    if type(db.entities[name]) ~= "table" then error("template missing: " .. name, 0) end
  end
  return db
end

-- Source-only templates a copied one names; each would fail at run time.
local function missing_deps(db, templates, allow)
  templates = templates or M.TEMPLATES
  local allowed, missing, seen = list_set(templates), {}, {}
  for _, name in ipairs(M.UNUSED_DEPS) do allowed[name] = true end
  for _, name in ipairs(allow or {}) do allowed[name] = true end
  local function walk(t)
    if seen[t] then return end
    seen[t] = true
    for k, v in pairs(t) do
      if type(v) == "table" and not M.NAME_LISTS[k] then
        walk(v)
      elseif type(v) == "string" and db.entities[v] and not allowed[v]
          and not live.E.entities[v] then
        missing[v] = true
      end
    end
  end
  for _, name in ipairs(templates) do walk(db.entities[name]) end
  local out = {}
  for name in pairs(missing) do out[#out + 1] = name end
  table.sort(out)
  return out
end

local function frame_loaded(name)
  return live.I.db_atlas[name] ~= nil
end

local function tag_sound_ids(t, tags, seen)
  if seen[t] then return end
  seen[t] = true
  for k, v in pairs(t) do
    if type(v) == "table" and not M.NAME_LISTS[k] then
      tag_sound_ids(v, tags, seen)
    elseif type(v) == "string" and tags[v] then
      t[k] = M.TAG .. v
    end
  end
end

-- Clears sound ids the running game lacks: S:queue(nil) is silent, no log.
local function mute_sound_ids(t, ids, seen)
  if seen[t] then return 0 end
  seen[t] = true
  local n = 0
  for k, v in pairs(t) do
    if type(v) == "table" and not M.NAME_LISTS[k] then
      n = n + mute_sound_ids(v, ids, seen)
    elseif type(v) == "string" and ids[v] then
      t[k] = nil
      n = n + 1
    end
  end
  return n
end

-- A port's tags apply to its own templates only.
local function tag_port(db, p)
  local sprite, sound, seen = list_set(p.sprite_tags or {}), list_set(p.sound_tags or {}), {}
  local keys = {}
  for i, s in ipairs(p.sprite_tags or {}) do keys[i] = s .. "_" end
  for _, name in ipairs(p.templates) do
    local t = db.entities[name]
    local render = t.render
    for _, s in ipairs(type(render) == "table" and type(render.sprites) == "table"
        and render.sprites or {}) do
      if type(s) == "table" and s.prefix ~= nil then
        if sprite[s.prefix] then s.prefix = M.TAG .. s.prefix end
      elseif type(s) == "table" and matches_any(s.name, keys) then
        s.name = M.TAG .. s.name
      end
    end
    if p.sound_tags then tag_sound_ids(t, sound, seen) end
  end
end

-- Skips render and NAME_LISTS fields.
local function tag_template_names(db)
  local map, seen = {}, {}
  for _, name in ipairs(M.TEMPLATES) do
    local key = tagged_template(name)
    if key ~= name then map[name] = key end
  end
  if next(map) == nil then return end
  local function walk(t)
    if seen[t] then return end
    seen[t] = true
    for k, v in pairs(t) do
      if type(v) == "table" and k ~= "render" and not M.NAME_LISTS[k] then
        walk(v)
      elseif type(v) == "string" and map[v] then
        t[k] = map[v]
      end
    end
  end
  for _, name in ipairs(M.TEMPLATES) do walk(db.entities[name]) end
end

-- Host flyers without an F_POLYMORPH ban turn into the port's flying sheep.
local function map_polymorph_flyers(db, pf)
  local band, n = require("bit").band, 0
  local fly, ban = rawget(_G, "F_FLYING"), rawget(_G, "F_POLYMORPH")
  local names = db.entities[pf.mod].polymorph.custom_entity_names
  if type(names) ~= "table" or type(fly) ~= "number" or type(ban) ~= "number" then
    log.error("%s polymorph flyers: bad flags or names", M.SOURCE)
    return 0
  end
  for name, t in pairs(live.E.entities) do
    local vis = type(t) == "table" and t.enemy and t.vis
    if type(vis) == "table" and type(vis.flags) == "number" and type(vis.bans) == "number"
        and band(vis.flags, fly) ~= 0 and band(vis.bans, ban) == 0 then
      names[name] = tagged_template(pf.sheep)          -- the db's name for it
      n = n + 1
    end
  end
  return n
end

-- Host bosses lack the F_SKELETON ban, so the necromancer aura would eat their
-- corpses mid death script. Each step of the wrapped update temporarily bans
-- bosses and corpses whose main script still runs, then restores exactly those.
local function corpse_guard(update)
  local bit = require("bit")
  return function(this, store, script)
    local co = coroutine.create(update)
    while true do
      local skel, boss = rawget(_G, "F_SKELETON"), rawget(_G, "F_BOSS")
      local marked = {}
      for _, e in pairs(store.entities) do
        local h, v, s = e.health, e.vis, e.main_script
        if e.enemy and type(h) == "table" and h.dead and type(v) == "table"
            and type(v.bans) == "number" and bit.band(v.bans, skel) == 0
            and (type(v.flags) == "number" and bit.band(v.flags, boss) ~= 0
              or type(s) == "table" and s.co ~= nil) then
          v.bans = bit.bor(v.bans, skel)
          marked[#marked + 1] = v
        end
      end
      local ok, err = coroutine.resume(co, this, store, script)
      for _, v in ipairs(marked) do v.bans = bit.band(v.bans, bit.bnot(skel)) end
      if not ok then error(debug.traceback(co, tostring(err)), 0) end
      if coroutine.status(co) == "dead" then return end
      coroutine.yield()
    end
  end
end
M.corpse_guard = corpse_guard                    -- tests

-- scripts.shotgun.update indexes its target's .unit after each yield and throws
-- on a target with none; the guard clears such a target_id so the bullet misses.
local unit_logged = setmetatable({}, {__mode = "k"})
local function unit_guard(update)
  return function(this, store, script)
    local co = coroutine.create(update)
    while true do
      local b = this.bullet
      local id = type(b) == "table" and b.target_id or nil
      local t = id ~= nil and store.entities[id] or nil
      if type(t) == "table" and type(t.unit) ~= "table" then
        b.target_id = nil
        if not unit_logged[store] then
          unit_logged[store] = true
          log.info("[UNIT_GUARD] %s target id=%s tmpl=%s has no unit: target cleared",
            tostring(this.template_name), tostring(id), tostring(t.template_name))
        end
      end
      local ok, err = coroutine.resume(co, this, store, script)
      if not ok then error(debug.traceback(co, tostring(err)), 0) end
      if coroutine.status(co) == "dead" then return end
      coroutine.yield()
    end
  end
end
M.unit_guard = unit_guard                        -- tests

-- Nothing is copied when a check fails.
local function add_templates()
  local db = run_pass()
  for _, name in ipairs(M.TEMPLATES) do
    local key = tagged_template(name)
    if live.E.entities[key] then error("template collides: " .. key, 0) end
  end
  -- Each tower takes its host line's base sprite, which fits every host plot.
  for _, menu in ipairs(M.MENUS) do
    local _, base_name = host_line(menu)
    local home = live.E.entities[base_name]
    local base = home and home.render and home.render.sprites[1]
    if not base then error("KR1 " .. base_name .. " missing", 0) end
    local s1 = db.entities[menu.tower].render.sprites[1]
    s1.name = base.name
    s1.offset = {x = base.offset.x, y = base.offset.y}
  end
  if not deps_checked then
    deps_checked = true
    local missing = missing_deps(db)
    if #missing > 0 then
      log.error("%s refers to templates KR1 lacks: %s",
        M.CROSSBOW and "crossbow" or M.SOURCE .. " towers", short(table.concat(missing, ",")))
    end
  end
  local tc = M.CROSSBOW and db.entities["tower_crossbow"] or nil
  -- Source name lists gain the host's names for the same role. home and
  -- loaded are fixed here, never from a packet or the peer.
  local eagle = tc and tc.attacks and tc.attacks.list and tc.attacks.list[3]
  local ex = eagle and type(eagle.excluded_templates) == "table" and eagle.excluded_templates
  local before = ex and #ex or 0
  local loaded = {[tower_game() or xgame.RUNNING_GAME] = true}
  for _, l in ipairs(REG.list) do
    if l ~= M and type(l.towers_here) == "function" and l.towers_here() then
      loaded[l.GAME] = true
    end
  end
  local added = xgame_buffs.apply(db.entities, M.GAME, loaded)
  buffs_note = tc and string.format("eagle skips +%d: %s (all lists +%d)",
    ex and #ex - before or 0, ex and table.concat(ex, ",") or "none", added)
    or string.format("%s lists +%d", M.SOURCE, added)
  local frame_tags = list_set(M.FRAME_TAGS)
  for _, name in ipairs(M.TEMPLATES) do
    local info = db.entities[name].info
    if type(info) == "table" and frame_loaded(M.TAG .. tostring(info.portrait)) then
      info.portrait = M.TAG .. info.portrait
    end
    if type(info) == "table" then
      local key = info.i18n_key or string.upper(name)
      if string_key(key .. "_NAME") ~= key .. "_NAME" then info.i18n_key = M.TAG .. key end
    end
    local render = db.entities[name].render
    for _, s in ipairs(type(render) == "table" and type(render.sprites) == "table"
        and render.sprites or {}) do
      if type(s) == "table" and s.prefix == nil and frame_tags[s.name] then
        s.name = M.TAG .. s.name
      end
    end
    local ps = db.entities[name].particle_system
    if type(ps) == "table" and frame_tags[ps.name] then ps.name = M.TAG .. ps.name end
  end
  for _, p in ipairs(M.TOWER_PORTS) do tag_port(db, p) end
  tag_template_names(db)
  -- Guards change only this pass's copies, never the running game's templates.
  local bit = require("bit")
  for _, k in ipairs(M.GUARDS) do
    local path = M.GUARD_AT[k.at]
    local at = db.entities[k.template][path[1]]
    if path[2] then at = at[path[2]][k.index] end
    for _, f in ipairs(M.GUARD[k.class][tower_game()]) do
      at.vis_flags = bit.bor(at.vis_flags, rawget(_G, f))
    end
  end
  for _, p in ipairs(M.TOWER_PORTS) do
    if p.polymorph_flyers then
      local say = flyers_logged and log.debug or log.info
      flyers_logged = true
      say("%s polymorph flyers +%d", M.SOURCE, map_polymorph_flyers(db, p.polymorph_flyers))
    end
  end
  for _, name in ipairs(M.CORPSE_GUARDS) do
    local s = db.entities[name].main_script
    s.update = corpse_guard(s.update)
  end
  for _, name in ipairs(M.CROSSBOW and M.UNIT_GUARDS or {}) do
    local t = db.entities[name]
    local s = type(t) == "table" and t.main_script
    if type(s) == "table" and type(s.update) == "function" then
      s.update = unit_guard(s.update)
    end
  end
  for _, name in ipairs(M.TEMPLATES) do
    local key = tagged_template(name)
    live.E.entities[key] = db.entities[name]
    copied[key] = db.entities[name]
  end
  return db
end

--------------------------------------------------------------------------------
-- Frames and png pages (loaded once, kept for the session)
--------------------------------------------------------------------------------

local function texture_size()
  local d = live.director()
  local size = d and d.params and d.params.texture_size
  if not xgame.TEXTURE_SIZES[size] then error("texture size unknown", 0) end
  return size
end

-- Cuts each picked frame into its own image so the full page is never kept.
local function crop_frames(picked, a_name, path, images, cuts, kind)
  if not xgame.size(path, M.MAX_PNG_BYTES) then error("page unreadable", 0) end
  local names, rects = {}, {}
  for out, f in pairs(picked) do
    if f.a_name == a_name then names[#names + 1] = out end
  end
  table.sort(names)
  for i, out in ipairs(names) do rects[i] = picked[out].f_quad end
  local res, kept, page_bytes = xgame.crop_page(live.IM, live.G, path, rects, kind)
  if not res then error(kept, 0) end
  for i, out in ipairs(names) do
    if live.I.db_images[out] then error("image collides: " .. out, 0) end
    images[out] = res[i]
    cuts[out] = out
  end
  return kept, page_bytes
end

local function shared_frame(spec, name)
  if spec.tag == true then
    return type(spec.tag_shared) == "table" and matches_any(name, spec.tag_shared)
  end
  return type(spec.shared) == "table" and matches_any(name, spec.shared)
end

local function running_lacks_file(file, size)
  local FS, base = live.FS, rawget(_G, "KR_PATH_ASSETS_GAME_TARGET")
  if type(FS) ~= "table" or type(FS.exists) ~= "function" or type(base) ~= "string" then
    return false
  end
  local ok, has = pcall(FS.exists, base .. "/images/" .. size .. "/" .. file .. ".lua")
  return ok and has == false
end

-- Drops atlas groups an earlier game of this session left loaded: the director
-- loads go_<slot hero> but unloads go_<selected hero>, so after a game switch
-- a joiner's slot hero stays in and later collides.
local function purge_stale(file, size)
  local I = live.I
  if type(I.atlas_uses) ~= "table" then return 0 end
  local pat = "^" .. file:gsub("%p", "%%%0") .. "%-%d+%.%d+$"
  local groups = {}
  for key in pairs(I.atlas_uses) do
    if type(key) == "string" and key:match(pat) then groups[key] = true end
  end
  if next(groups) == nil or not running_lacks_file(file, size) then return 0 end
  local names, pages = {}, {}
  for name, f in pairs(I.db_atlas) do
    if type(f) == "table" and type(f.group) == "string" and f.group:match(pat) then
      groups[f.group] = true
      names[#names + 1] = name
      if f.atlas ~= nil then pages[f.atlas] = true end
    end
  end
  for key in pairs(groups) do I.atlas_uses[key] = nil end
  for _, name in ipairs(names) do I.db_atlas[name] = nil end
  for _, f in pairs(I.db_atlas) do
    if type(f) == "table" and f.atlas ~= nil then pages[f.atlas] = nil end
  end
  local page_n = 0
  for key in pairs(pages) do
    I.db_images[key] = nil
    page_n = page_n + 1
  end
  if #names > 0 then
    log.info("stale atlas %s dropped: %d frames, %d pages (an earlier game's)",
      file, #names, page_n)
  end
  return #names
end

-- own (optional) records every frame and page added, for restore_own.
local function load_atlas(spec, size, own, crop)
  local dir = M.ASSETS .. "/images/" .. size
  local frames, why = data_table(dir .. "/" .. spec.file .. ".lua")
  if not frames then error("atlas " .. spec.file .. ": " .. why, 0) end
  local ref = live.I.db_atlas[spec.ref]
  if not ref and spec.ref_kro then ref = live.I.db_atlas[spec.ref_kro] end
  if not ref or type(ref.ref_scale) ~= "number" then error("no KR1 scale for " .. spec.file, 0) end
  purge_stale(spec.file, size)
  local page_pat = "^" .. spec.file .. "%-%d+%.png$"
  local picked, pages, src = {}, {}, {}
  for name, f in pairs(frames) do
    if type(name) == "string" and matches_any(name, spec.stems) then
      if type(f) ~= "table" or type(f.a_name) ~= "string" or not f.a_name:match(page_pat)
          or type(f.f_quad) ~= "table" or type(f.a_size) ~= "table" then
        error("bad frame in " .. spec.file, 0)
      end
      local out = spec.tag and (M.TAG .. name) or name
      if live.I.db_atlas[out] and not shared_frame(spec, name) then
        error("frame collides: " .. out, 0)
      end
      picked[out], src[out] = f, name
      pages[f.a_name] = true
    end
  end
  if next(picked) == nil then error("no frames in " .. spec.file, 0) end
  local images, cuts, kept, page_bytes = {}, {}, 0, 0
  for a_name in pairs(pages) do
    local path = dir .. "/" .. a_name
    local key = M.TAG .. a_name:gsub("%.png$", "")
    if crop then
      local k, pb = crop_frames(picked, a_name, path, images, cuts, spec.room and "room" or nil)
      kept, page_bytes = kept + k, page_bytes + pb
    -- A page another spec this session already loaded is not read again.
    elseif not live.I.db_images[key] then
      if not xgame.size(path, M.MAX_PNG_BYTES) then error("page unreadable", 0) end
      local ok, im = pcall(live.G.newImage, path)
      if not ok or not im then error("page not loaded", 0) end
      local w, h = im:getDimensions()
      images[key] = {im, w, h}
    end
  end
  -- Pages first, then frames, so no frame ever points at a missing page.
  for key, rec in pairs(images) do live.I.db_images[key] = rec end
  if own and crop then
    for key in pairs(images) do own.pages[key] = live.I.db_images[key] end
  elseif own then
    for a_name in pairs(pages) do
      local key = M.TAG .. a_name:gsub("%.png$", "")
      own.pages[key] = live.I.db_images[key]
    end
  end
  local group = M.TAG .. spec.file
  for out, f in pairs(picked) do
    local nf = {}
    for k, v in pairs(f) do nf[k] = v end
    nf.alias = {}
    nf.group = group
    nf.atlas = M.TAG .. f.a_name:gsub("%.png$", "")
    nf.ref_scale = ref.ref_scale
    if cuts[out] then
      -- The frame is its whole cut image (trim and size unchanged).
      local w, h = f.f_quad[3], f.f_quad[4]
      nf.atlas, nf.f_quad, nf.a_size = cuts[out], {0, 0, w, h}, {w, h}
    end
    nf.quad = live.G.newQuad(nf.f_quad[1], nf.f_quad[2], nf.f_quad[3], nf.f_quad[4],
      nf.a_size[1], nf.a_size[2])
    local shared = shared_frame(spec, src[out])
    if not (shared and live.I.db_atlas[out]) then live.I.db_atlas[out] = nf end
    if own then own.frames[out] = nf end
    if shared and own and own.shared then own.shared[out] = true end
    -- Repeated animation frames are stored once, under alias names (as
    -- image_db:preload_atlas does).
    for _, alias in ipairs(type(f.alias) == "table" and f.alias or {}) do
      local a = spec.tag and (M.TAG .. tostring(alias)) or tostring(alias)
      if matches_any(tostring(alias), spec.stems) and not live.I.db_atlas[a] then
        live.I.db_atlas[a] = nf
        if own then own.frames[a] = nf end
      end
      if own and own.shared and matches_any(tostring(alias), spec.stems)
          and shared_frame(spec, tostring(alias)) then
        own.frames[a] = nf
        own.shared[a] = true
      end
    end
  end
  return kept, page_bytes
end

-- Pages first, then frames: purge_atlas drops pages no frame points at.
local function restore_own(own)
  local images, db = live.I.db_images, live.I.db_atlas
  for key, rec in pairs(own.pages) do
    if images[key] ~= rec then images[key] = rec end
  end
  local shared = own.shared or {}
  for name, nf in pairs(own.frames) do
    if db[name] ~= nf and not (shared[name] and db[name] ~= nil) then db[name] = nf end
  end
end

-- A host level loading an atlas of the same file overwrites and later unloads
-- our frames, so each level puts them back.
local assets_own = {frames = {}, pages = {}, shared = {}}
local function add_assets()
  if assets_done then
    restore_own(assets_own)
    return
  end
  -- Our own frames from the same atlas file are out of the db while a spec
  -- loads, so two ports picking one frame is not a collision.
  restore_own(assets_own)
  local size, db = texture_size(), live.I.db_atlas
  for _, spec in ipairs(M.ATLASES) do
    local hidden, group = {}, M.TAG .. spec.file
    for name, nf in pairs(assets_own.frames) do
      if db[name] == nf and nf.group == group then hidden[name], db[name] = nf, nil end
    end
    -- A frame a set of this loader holds as shared yields to the port's own.
    local lent = {}
    for _, set in ipairs(sets) do
      local own = set.own or {}
      for name, nf in pairs(own.frames or {}) do
        if db[name] == nf and nf.group == group and own.shared and own.shared[name] then
          lent[name], db[name] = nf, nil
        end
      end
    end
    local ok, err = pcall(load_atlas, spec, size, assets_own)
    for name, nf in pairs(hidden) do db[name], assets_own.frames[name] = nf, nf end
    for name, nf in pairs(lent) do
      if db[name] == nil then db[name] = nf end
    end
    if not ok then error(err, 0) end
  end
  assets_done = true
end

--------------------------------------------------------------------------------
-- Sounds (once), strings, animations, menus
--------------------------------------------------------------------------------

local function sound_key(id, tags)
  return tags and tags[id] and M.TAG .. id or id
end

-- Must use the same patterns as the source's ogg allowlist rows.
local function sound_file_ok(fn, names)
  if type(fn) ~= "string" then return false end
  for _, p in ipairs(names or xgame.OGG_NAMES or {M.SOUND_FILE}) do
    if fn:match(p) then return true end
  end
  return false
end
M.sound_file_ok = sound_file_ok                 -- tests

-- Defs from sounds/extra.lua, which the source game never runs. Throws on a miss.
local function set_extra_defs(spec)
  local out = {}
  if not spec.extra_sound_ids then return out end
  local file = M.SOUNDS_FILE:gsub("sounds%.lua$", "extra.lua")
  if file == M.SOUNDS_FILE then error("extra sounds: no extra.lua", 0) end
  local t, why = data_table(file)
  if not t then error("extra sounds: " .. tostring(why), 0) end
  local defs = type(t.sounds) == "table" and t.sounds or {}
  for _, id in ipairs(spec.extra_sound_ids) do
    local d = defs[id]
    if type(d) ~= "table" or type(d.files) ~= "table" then
      error("extra sound missing: " .. id, 0)
    end
    out[id] = d
  end
  return out
end

-- host: ids added only where the running game has none. Returns how many went in.
local function load_sounds(ids, tags, host, extra)
  local defs, why = data_table(M.SOUNDS_FILE)
  if not defs then error("sounds: " .. why, 0) end
  local S, n = live.S, 0
  local port_defs = {}
  for _, p in ipairs(M.TOWER_PORTS) do
    for _, d in ipairs(p.sound_defs or {}) do
      port_defs[d.id] = {files = d.files, source_group = d.source_group, gain = d.gain,
        loop = d.loop}
    end
  end
  for _, id in ipairs(ids) do
    local key = sound_key(id, tags)
    if xsounds[key] then goto continue end
    if host and host[key] and S.sounds[key] then goto continue end
    local d = (extra and extra[id]) or defs[id] or port_defs[id]
    if type(d) ~= "table" or type(d.files) ~= "table" then error("sound missing: " .. id, 0) end
    if S.sounds[key] then error("sound collides: " .. key, 0) end
    if not S.source_groups[d.source_group] then error("sound group unknown: " .. id, 0) end
    local files = {}
    for i, fn in ipairs(d.files) do
      if not sound_file_ok(fn) then error("bad sound file", 0) end
      local tagged = M.TAG .. fn
      if not S.sources[tagged] then
        local path = M.ASSETS .. "/sounds/files/" .. fn
        if not xgame.size(path, M.MAX_OGG_BYTES) then error("sound unreadable", 0) end
        local ok, src = pcall(live.audio.newSource, path, "static")
        if not ok or not src then error("sound not loaded", 0) end
        S.sources[tagged] = {src}
        S.source_uses[tagged] = 1
      end
      files[i] = tagged
    end
    local def = {}
    for k, v in pairs(d) do def[k] = v end
    def.files = files
    S.sounds[key] = def
    S.sound_extras[key] = {}
    xsounds[key] = true
    n = n + 1
    ::continue::
  end
  return n
end

-- Call before any id goes in: a new S.sounds table clears every "added" flag.
local function sounds_reset()
  local now = live.S.sounds
  if now == sounds_db then return end
  xsounds = {}
  if sounds_done then sounds_done, towers_readd = false, true end
  for _, set in ipairs(sets) do
    if set.sounds_done then set.sounds_done, set.sounds_readd = false, true end
  end
  sounds_db = now
end

local function add_sounds()
  sounds_reset()
  if sounds_done then return end
  local tags, host = {}, {}
  for _, p in ipairs(M.TOWER_PORTS) do
    for _, id in ipairs(p.sound_tags or {}) do tags[id] = true end
    for _, id in ipairs(p.host_sounds or {}) do host[id] = true end
  end
  local n = load_sounds(M.SOUNDS, tags, host)
  sounds_done = true
  if towers_readd then
    towers_readd = false
    xlog.info("re-added %d sounds after a sound_db reset: towers", n)
  end
end

local function add_strings(prefix)
  prefix = prefix or M.STRING_PREFIX
  local i18n = live.i18n
  local locale = i18n.current_locale
  if not xgame.LOCALES[locale] then error("locale unknown", 0) end
  local msgs = i18n.msgs[locale]
  if type(msgs) ~= "table" or msgs[string_key(prefix .. "NAME")] then return end
  local t, why = data_table(M.ASSETS .. "/strings/" .. locale .. ".lua")
  if not t then error("strings: " .. why, 0) end
  for k, v in pairs(t) do
    local key = string_key(k)
    if starts_with(k, prefix) and type(v) == "string" and msgs[key] == nil then
      msgs[key] = v
    end
  end
end

local function add_animations(adb, data)
  for k, v in pairs(data or anim_data) do
    if adb.db[k] == nil then
      local c = {}
      for kk, vv in pairs(v) do c[kk] = vv end
      adb.db[k] = c
    end
  end
end

local function retag_images(t)
  for k, v in pairs(t) do
    if type(v) == "table" then
      retag_images(v)
    elseif k == "image" and type(v) == "string" and frame_loaded(M.TAG .. v) then
      t[k] = M.TAG .. v
    end
  end
end

local function remove_item(from, menu)
  for i = #from, 1, -1 do
    if type(from[i]) == "table" and from[i].action_arg == menu.tower then
      table.remove(from, i)
    end
  end
end

-- First WHEEL_PLACES slot no item takes or covers (planned ports' items
-- don't count), plus every such slot in order.
local function free_place(from, planned, skip)
  local taken = {}
  for _, it in ipairs(from) do
    if type(it) == "table" and it.place ~= nil
        and not (planned and it._mp_xgame and planned[it.action_arg]) then
      taken[it.place] = true
      local covered = M.WHEEL_COVERS[it.place]
      if covered then taken[covered] = true end
    end
  end
  local all = {}
  for _, p in ipairs(M.WHEEL_PLACES) do
    if not taken[p] and not (skip and skip[p]) then all[#all + 1] = p end
  end
  return all[1], all
end

-- Loaders that run later keep their level_off ports' rank, so two items
-- never land on one place when those come back this level.
local function present_towers(host)
  local towers, after = {}, false
  for _, l in ipairs(REG.list) do
    if l == M then after = true end
    if type(l) == "table" and l.enabled == true and type(l.TOWER_GAMES) == "table"
        and l.TOWER_GAMES[host] == true and type(l.MENUS) == "table" then
      local off = after and l ~= M and type(l.level_off_menus) == "function"
        and l.level_off_menus() or {}
      for _, list in ipairs({l.MENUS, off}) do
        for _, m in ipairs(list) do
          if type(m) == "table" then towers[tostring(l.GAME) .. ":" .. tostring(m.tower)] = true end
        end
      end
    end
  end
  return towers
end

local function plan_place(from, menu)
  local host = rawget(_G, "KR_GAME")
  local lines = M.WHEEL_PLAN[host]
  local plan = type(lines) == "table" and lines[(host_line(menu))] or nil
  if type(plan) ~= "table" then return (free_place(from)) end
  local towers, rank, mine, planned = present_towers(host), 0, nil, {}
  for _, e in ipairs(plan) do
    if towers[e[1] .. ":" .. e[2]] then
      rank = rank + 1
      planned[e[2]] = true
      if e[1] == M.GAME and e[2] == menu.tower then mine = rank end
    end
  end
  local _, free = free_place(from, planned)
  if mine then return free[mine] end
  local due = {}
  for i = 1, math.min(rank, #free) do due[free[i]] = true end
  return (free_place(from, false, due))
end

-- The menu file's only global is _. Every menu is checked before any is added.
local function add_menus()
  local fn, why = data_fn(M.MENUS_FILE)
  if not fn then error("menus: " .. why, 0) end
  setfenv(fn, {_ = function(k) return live.translate(string_key(k)) end})
  local ok, krf = pcall(fn)
  if not ok or type(krf) ~= "table" then error("menus: bad data", 0) end
  local menus = live.menus()
  local adds = {}
  for _, menu in ipairs(M.MENUS) do
    if type(krf[menu.type]) ~= "table" then error("menus: bad data", 0) end
    local item
    for _, it in ipairs((krf[menu.from_type] or {})[menu.from_level] or {}) do
      if type(it) == "table" and it.action_arg == menu.tower then item = it end
    end
    if not item then error("menus: no build item", 0) end
    local line = host_line(menu)
    local from = menus[line] and menus[line][menu.from_level]
    if type(from) ~= "table" then error("menus: KR1 " .. line .. " menu missing", 0) end
    adds[#adds + 1] = {menu = menu, item = item, from = from}
  end
  for _, a in ipairs(adds) do
    local wheel = krf[a.menu.type]
    retag_images(wheel)
    retag_images(a.item)
    menus[a.menu.type] = wheel
    remove_item(a.from, a.menu)
    a.item.place = plan_place(a.from, a.menu)
    a.item._mp_xgame = M.SOURCE
    a.from[#a.from + 1] = a.item
  end
end

local function remove_crossbow()
  for name, t in pairs(copied) do
    if live.E.entities[name] == t then live.E.entities[name] = nil end
  end
  if #M.MENUS == 0 then return end
  local ok, menus = pcall(live.menus)
  if not ok or type(menus) ~= "table" then return end
  for _, menu in ipairs(M.MENUS) do
    local line = host_line(menu)
    local from = menus[line] and menus[line][menu.from_level]
    if type(from) == "table" then remove_item(from, menu) end
  end
end

-- Off for the session, also out of the cached build menu. Never throws.
function M.off(reason)
  off(reason)
  if not live then return end
  local ok, err = pcall(remove_crossbow)
  if not ok then log.error("crossbow not removed: %s", short(err)) end
end

local function apply_once()
  copied = {}
  buffs_note = nil
  if not towers_on() then return nil end
  add_assets()
  add_sounds()
  for _, prefix in ipairs(M.STRING_PREFIXES) do add_strings(prefix) end
  local db = add_templates()
  add_menus()
  local say = buffs_logged and log.debug or log.info
  buffs_logged = true
  say("%s", buffs_note)
  return db
end

-- On a throw, retries with no port, then each port alone, dropping the ones
-- that fail by themselves; a throw with no port in is fn's own.
local function retry_ports(fn, drops, on_drop, cleanup)
  local ok, r = pcall(fn)
  if ok then return r end
  local on = {}
  for _, t in ipairs(M.TOWER_PORTS) do
    if not (port_off[t] or level_off[t]) then on[#on + 1] = t end
  end
  if cleanup then cleanup() end
  local function try(alone)
    for _, t in ipairs(on) do drops[t] = t ~= alone and "" or nil end
    rebuild_ports()
    local okt, err = pcall(fn)
    if cleanup then cleanup() end
    return okt, err
  end
  local bad = {}
  local base_ok = try(nil)
  for _, t in ipairs(base_ok and on or {}) do
    local okt, err = try(t)
    if not okt then bad[t] = err end
  end
  for _, t in ipairs(on) do drops[t] = nil end
  if not base_ok then
    rebuild_ports()
    error(r, 0)
  end
  for _, t in ipairs(on) do
    if bad[t] then
      if on_drop then on_drop(t, bad[t]) end
      drops[t] = short(bad[t])
    end
  end
  rebuild_ports()
  return fn()
end

local function apply_level()
  if next(level_off) then
    remove_crossbow()      -- every item out: wheel places as if none was off
    level_off = {}
    rebuild_ports()
  end
  return retry_ports(apply_once, level_off, function(t, err)
    level_error(M.SOURCE .. " " .. t.menu.tower .. " not added this level", err)
  end, remove_crossbow)
end

--------------------------------------------------------------------------------
-- Content sets
--------------------------------------------------------------------------------

-- Info fields that name a GUI frame; some scripts swap the _alive/_dead pair.
local PORTRAIT_FIELDS = {"portrait", "hero_portrait", "portrait_alive", "portrait_dead",
  "hero_portrait_alive", "hero_portrait_dead"}

-- Sounds a set builds from ids it loads, as the unread extra.lua defines them.
M.MIX_MODES = {random = true}
local function add_sound_mix(m)
  local S = live.S
  if S.sounds[m.id] then error("sound collides: " .. m.id, 0) end
  local files = {}
  for _, id in ipairs(m.from) do
    local d = S.sounds[id]
    if type(d) ~= "table" or type(d.files) ~= "table" then
      error("sound mix id missing: " .. id, 0)
    end
    for _, f in ipairs(d.files) do files[#files + 1] = f end
  end
  S.sounds[m.id] = {files = files, source_group = S.sounds[m.from[1]].source_group, mode = m.mode}
  S.sound_extras[m.id] = {}
  xsounds[m.id] = true
end

-- Named like the hero template so director:load_sound_groups finds it.
local function add_sound_group(g, tags)
  local S = live.S
  if S.groups[g.name] then error("sound group collides: " .. g.name, 0) end
  local list = {}
  for i, id in ipairs(g.sounds) do
    local key = sound_key(id, tags)
    if not S.sounds[key] then error("sound group id missing: " .. key, 0) end
    list[i] = key
  end
  S.groups[g.name] = {sounds = list, keep = true}
end

local function set_assets(set)
  local spec = set.spec
  if not set.assets_done then
    local size = texture_size()
    set.own = {frames = {}, pages = {}, shared = {}}
    for _, a in ipairs(spec.atlases) do load_atlas(a, size, set.own) end
    set.assets_done = true
  elseif set.own then
    restore_own(set.own)
  end
  sounds_reset()
  if not set.sounds_done then
    local tags, extra = list_set(spec.sound_tags or {}), set_extra_defs(spec)
    local n = load_sounds(spec.sounds, tags, nil, extra)
      + load_sounds(spec.shared_sounds or {}, tags, nil, extra)
    for _, m in ipairs(spec.sound_mixes or {}) do
      add_sound_mix(m)
      n = n + 1
    end
    if spec.sound_group then add_sound_group(spec.sound_group, tags) end
    set.sounds_done = true
    if set.sounds_readd then
      set.sounds_readd = false
      xlog.info("re-added %d sounds after a sound_db reset: %s%s", n, spec.name,
        spec.sound_group and " + group" or "")
    end
  end
  add_strings(spec.string_prefix)
end

local function set_guard_check(db, k)
  local path = M.GUARD_AT[k.at]
  local at = db.entities[k.template]
  at = type(at) == "table" and at[path[1]] or nil
  if path[2] then
    at = type(at) == "table" and type(at[path[2]]) == "table" and at[path[2]][k.index] or nil
  end
  if type(at) ~= "table" or type(at.vis_flags) ~= "number" then return nil end
  return at
end

local function guard_set(db, spec)
  local game = rawget(_G, "KR_GAME")
  if not spec.guards or M.SET_GUARD_GAMES[game] ~= true then return 0 end
  local bit, n = require("bit"), 0
  for _, k in ipairs(spec.guards) do
    local at = set_guard_check(db, k)
    if not at then error("guard missing: " .. k.template, 0) end
    for _, f in ipairs(M.GUARD[k.class][game]) do
      local v = rawget(_G, f)
      if type(v) ~= "number" then error("guard flag missing: " .. f, 0) end
      at.vis_flags = bit.bor(at.vis_flags, v)
      n = n + 1
    end
  end
  return n
end

M.guard_set = guard_set    -- read by tests

-- live_names go in under TAG .. name where the host has its own of that name.
local function set_live_keys(spec, db)
  local out = {}
  for _, name in ipairs(spec.templates) do
    local key = (spec.live_names or {})[name]
    local have = live.E.entities[name]
    if key and have ~= nil and have ~= db.entities[name] then out[name] = key end
  end
  return out
end

local function rename_set_strings(db, names, keys)
  local seen = {}
  local function walk(t)
    if seen[t] then return end
    seen[t] = true
    for k, v in pairs(t) do
      if type(v) == "table" and k ~= "render" and not M.NAME_LISTS[k] then
        walk(v)
      elseif type(v) == "string" and keys[v] then
        t[k] = keys[v]
      end
    end
  end
  for _, name in ipairs(names) do walk(db.entities[name]) end
end

function shop.on()
  local ok, on = pcall(function() return require("mod.coop.fuse").is_one_kingdom() end)
  return ok and on == true
end

-- Same frame order as animation_db's fni.
function shop.anim_frames(a)
  if type(a) ~= "table" or type(a.prefix) ~= "string" then return nil end
  local out = {}
  local function add(i)
    if type(i) == "number" then out[#out + 1] = string.format("%s_%04i", a.prefix, i) end
  end
  local function span(from, to)
    if type(from) == "number" and type(to) == "number" then
      for i = from, to, from > to and -1 or 1 do add(i) end
    end
  end
  if type(a.frames) == "table" then
    for _, i in ipairs(a.frames) do add(i) end
  elseif type(a.ranges) == "table" then
    for _, r in pairs(a.ranges) do
      if type(r) == "table" and #r == 2 then span(r[1], r[2])
      elseif type(r) == "table" then for _, i in ipairs(r) do add(i) end end
    end
  else
    for _, i in ipairs(type(a.pre) == "table" and a.pre or {}) do add(i) end
    span(a.from, a.to)
    for _, i in ipairs(type(a.post) == "table" and a.post or {}) do add(i) end
  end
  return #out > 0 and out or nil
end

function shop.first_missing(names, pre)
  for _, n in ipairs(names) do
    if not frame_loaded((pre or "") .. n) then return n end
  end
  return nil
end

function shop.own_anim(k)
  for _, s in ipairs(sets) do
    if type(s.anim) == "table" and s.anim[k] ~= nil then return true end
  end
  return false
end

-- Set again each call so it follows a new registration of the custom frame.
function shop.lend_custom(n, remap)
  local db = live.I.db_atlas
  for _, row in ipairs(M.SHOP_REMAP_FRAMES or {}) do
    if starts_with(n, row[1]) then
      local f = starts_with(row[2], remap) and db[row[2]] or nil
      db[remap .. n] = f
      return f ~= nil
    end
  end
  return db[remap .. n] ~= nil
end

function shop.anim_missing(k, remap, native)
  local adb = live.A.db
  local a = adb[k]
  local names = shop.anim_frames(a)
  if not names then return k end
  local miss = shop.first_missing(names)
  if not miss then return nil end
  if not (remap and (native or shop.own_anim(k)) and not starts_with(a.prefix, remap)) then
    return miss
  end
  for _, n in ipairs(names) do
    if not shop.lend_custom(n, remap) then return miss end
  end
  local c = {}
  for kk, vv in pairs(a) do c[kk] = vv end
  c.prefix = remap .. a.prefix
  adb[k] = c
  return nil
end

-- A format name (its script fills the number) is checked by its first frame.
function shop.still_missing(h, field, remap)
  local n = h[field]
  if type(n) ~= "string" then return nil end
  local probe = n
  if n:find("%", 1, true) then
    local ok, s = pcall(string.format, n, 1)
    probe = ok and s or n
  end
  if frame_loaded(probe) then return nil end
  if remap and shop.lend_custom(probe, remap) then
    h[field] = remap .. n
    return nil
  end
  return probe
end

function shop.template_missing(t, remap, native)
  local render = type(t) == "table" and t.render
  for _, s in ipairs(type(render) == "table" and type(render.sprites) == "table"
      and render.sprites or {}) do
    local miss = nil
    if type(s) ~= "table" then
      miss = "bad sprite"
    elseif s.animation ~= nil then
      local names = shop.anim_frames(s.animation)
      miss = names and shop.first_missing(names) or "inline animation"
    elseif s.animated and type(s.prefix) == "string" then
      local pre, any = s.prefix .. "_", false
      for k in pairs(live.A.db) do
        if not miss and starts_with(k, pre) then
          any = true
          miss = shop.anim_missing(k, remap, native)
        end
      end
      if not any then miss = s.prefix end
    elseif s.animated then
      miss = type(s.name) == "string" and shop.anim_missing(s.name, remap, native) or nil
      -- A name no animation has draws as the still custom frame.
      if miss and miss == s.name and remap and live.A.db[s.name] == nil
          and shop.lend_custom(s.name, remap) then
        s.animated, s.name, miss = false, remap .. s.name, nil
      end
    else
      miss = shop.still_missing(s, "name", remap)
    end
    if miss then return miss end
  end
  local ps = type(t) == "table" and t.particle_system
  if type(ps) == "table" then
    local list = type(ps.names) == "table" and ps.names or {ps.name}
    for i in ipairs(list) do
      local miss
      if ps.animated then
        miss = type(list[i]) == "string" and shop.anim_missing(list[i], remap, native) or nil
      else
        miss = shop.still_missing(list, i, remap)
      end
      if miss then return miss end
    end
    if list ~= ps.names and list[1] ~= ps.name then ps.name = list[1] end
  end
  return nil
end

function shop.gate(set, db, names)
  local remap = set.spec.frame_remap
  for _, name in ipairs(names) do
    local miss = shop.template_missing(db.entities[name], remap)
    if miss then error("frame missing: " .. tostring(miss) .. " (" .. name .. ")", 0) end
  end
end

function shop.check_scripts(db, names)
  for _, name in ipairs(names) do
    local ms = M.KR12_SCRIPTS[name] and db.entities[name].main_script
    if ms ~= nil and not (type(ms) == "table" and (type(ms.insert) == "function"
        or type(ms.update) == "function")) then
      error("script missing: " .. name, 0)
    end
  end
end

function shop.read_scripts()
  if shop.scripts_fn then return end
  if SRC or type(M.SHOP_SCRIPTS_FILE) ~= "string" then error("no shop scripts", 0) end
  local fn, why = xgame.load_chunk(M.SHOP_SCRIPTS_FILE)
  if not fn then error("shop scripts: " .. tostring(why), 0) end
  shop.scripts_fn = fn
end

-- register must be idempotent: it may run again any time.
function shop.kro_art()
  if not shop.on() then return false, "not one kingdom" end
  local okj, joined = pcall(function()
    return require("mod.coop.fuse").campaign_joined(M.ORIGINS_CAMPAIGN)
  end)
  if not (okj and joined == true) then return false, "origins not joined" end
  local ok, done, why = pcall(function() return require(M.SHOP_ATLAS_MODULE).register(live.I) end)
  if ok and done == true then return true end
  local reason = ok and tostring(why) or short(done)
  if not shop.art_said then
    shop.art_said = true
    log.info("shop art not registered: %s", reason)
  end
  return false, reason
end

-- Origins' native shop item templates read art its own exe lacks; they get the
-- same lends. Only kro_vfx_ names are ever written.
M.SHOP_NATIVE_GAME = "kr3"
function shop.native_kro()
  if rawget(_G, "KR_GAME") ~= M.SHOP_NATIVE_GAME then return 0 end
  local ents, done, bad = live.E.entities, {}, {}
  for _, spec in ipairs(M.SHOP_SETS.kro or {}) do
    for _, list in ipairs({spec.templates, spec.shared_templates or {}}) do
      for _, name in ipairs(list) do
        local t = ents[name]
        if type(t) == "table" and not done[name] then
          done[name] = true
          local miss = shop.template_missing(t, M.SHOP_REMAP, true)
          if miss then bad[#bad + 1] = name .. ": " .. tostring(miss) end
        end
      end
    end
  end
  if #bad > 0 and not shop.native_said then
    shop.native_said = true
    log.info("Origins item frames missing: %s", short(table.concat(bad, ", ")))
  end
  return #bad
end

function shop.register_art()
  if REG.shop_art or not shop.on() then return end
  REG.shop_art = true
  if shop.kro_art() then
    local ok, err = pcall(shop.native_kro)
    if not ok then level_error("Origins item frames not lent", err) end
  end
end

local function apply_set(set, db)
  local spec = set.spec
  set.copied = {}
  set_assets(set)
  local keys = set_live_keys(spec, db)
  -- A shared_templates entry from this same pass is not a collision.
  for _, name in ipairs(spec.templates) do
    local t = db.entities[name]
    if type(t) ~= "table" then error("template missing: " .. name, 0) end
    local key = keys[name] or name
    local have = live.E.entities[key]
    if have ~= nil and have ~= t then error("template collides: " .. key, 0) end
  end
  -- shared_templates: one already in from this pass stays theirs; a host's collides.
  local mine = {}
  for i, name in ipairs(spec.templates) do mine[i] = name end
  for _, name in ipairs(spec.shared_templates or {}) do
    local t = db.entities[name]
    if type(t) ~= "table" then error("template missing: " .. name, 0) end
    local have = live.E.entities[name]
    if have == nil then
      mine[#mine + 1] = name
    elseif have ~= t then
      error("template collides: " .. name, 0)
    end
  end
  if not set.deps_checked then
    set.deps_checked = true
    local allow = {}
    for _, list in ipairs({spec.shared_templates or {}, spec.unused_deps or {}}) do
      for _, name in ipairs(list) do allow[#allow + 1] = name end
    end
    local missing = missing_deps(db, spec.templates, allow)
    if #missing > 0 then
      log.error("%s refers to templates KR1 lacks: %s", spec.name,
        short(table.concat(missing, ",")))
    end
  end
  if spec.own_scripts then shop.check_scripts(db, mine) end
  if spec.frame_gate then shop.gate(set, db, mine) end
  local sprite_tags = list_set(spec.sprite_tags or {})
  for _, name in ipairs(mine) do
    local info = db.entities[name].info
    for _, field in ipairs(PORTRAIT_FIELDS) do
      local v = type(info) == "table" and info[field]
      if type(v) == "string" and frame_loaded(M.TAG .. v) then info[field] = M.TAG .. v end
    end
    local render = db.entities[name].render
    for _, s in ipairs(type(render) == "table" and type(render.sprites) == "table"
        and render.sprites or {}) do
      if type(s) == "table" and sprite_tags[s.prefix] then s.prefix = M.TAG .. s.prefix end
    end
  end
  if spec.sound_tags then
    local tags, seen = list_set(spec.sound_tags), {}
    for _, name in ipairs(mine) do tag_sound_ids(db.entities[name], tags, seen) end
  end
  -- host_sounds the running game lacks are cleared on our copies.
  local gone, seen = {}, {}
  for _, id in ipairs(spec.host_sounds or {}) do
    if not live.S.sounds[id] then gone[id] = true end
  end
  if next(gone) then
    local n = 0
    for _, name in ipairs(mine) do
      n = n + mute_sound_ids(db.entities[name], gone, seen)
    end
    log.debug("%s host sounds missing here: %d cleared", spec.name, n)
  end
  local guarded = guard_set(db, spec)
  if guarded > 0 then log.debug("%s guards: +%d bits", spec.name, guarded) end
  if next(keys) then
    rename_set_strings(db, mine, keys)
    local n = 0
    for _ in pairs(keys) do n = n + 1 end
    log.debug("%s live names here: %d renamed", spec.name, n)
  end
  set.live_keys = keys
  for _, name in ipairs(mine) do
    local key = keys[name] or name
    live.E.entities[key] = db.entities[name]
    set.copied[key] = db.entities[name]
  end
end

local function remove_set(set)
  for name, t in pairs(set.copied or {}) do
    if live.E.entities[name] == t then live.E.entities[name] = nil end
  end
  set.copied, set.live_keys = {}, nil
end

-- Sounds and strings stay (small); the caller's purge_atlas frees the pages.
local function release_set(set)
  remove_set(set)
  local db, n = live.I.db_atlas, 0
  for name, nf in pairs(set.own and set.own.frames or {}) do
    if db[name] == nf then
      db[name] = nil
      n = n + 1
    end
  end
  set.own, set.assets_done, set.picked = nil, false, false
  return n
end

local function low2g_text()
  local wc = package.loaded["mod.coop.world_cache"]
  if type(wc) ~= "table" or type(wc.low2g) ~= "function" then return "n/a" end
  local ok, free, largest = pcall(wc.low2g)
  if not (ok and type(free) == "number" and type(largest) == "number") then return "n/a" end
  return string.format("%.1f/%.1f", free, largest)
end

-- Shop sets are never let go, so they don't count.
function M.loaded_set_count()
  local n = 0
  for _, set in ipairs(sets) do
    if set.own and not set.failed and not set.spec.always then n = n + 1 end
  end
  return n
end

-- Over MAX_KEPT_SETS across all loaders: release every set not wanted here.
local function release_unwanted()
  local total = 0
  for _, l in ipairs(REG.list) do
    local ok, n = pcall(l.loaded_set_count)
    if ok and type(n) == "number" then total = total + n end
  end
  for _, set in ipairs(sets) do
    if set.wanted and not set.own and not set.failed and not set.spec.always then
      total = total + 1
    end
  end
  local gone = {}
  if total <= M.MAX_KEPT_SETS then return gone, total end
  for _, set in ipairs(sets) do
    if set.own and not set.wanted and not set.failed and not set.spec.always then
      local n = release_set(set)
      gone[#gone + 1] = set.spec.name
      log.debug("low2g: %s let go, %d frames out", set.spec.name, n)
    end
  end
  if #gone > 0 then
    if type(live.I.purge_atlas) == "function" then pcall(live.I.purge_atlas, live.I) end
    pcall(collectgarbage, "collect")
  end
  return gone, total
end

local low2g_said = false
local function low2g_line(gone, total)
  if M.loaded_set_count() == 0 and #gone == 0 then return end
  local say = (#gone > 0 or not low2g_said) and log.info or log.debug
  low2g_said = true
  say("low2g sets: %d loaded here, %d over all loaders (max %d), released %s, "
    .. "lua_mb %.1f, free/largest %s", M.loaded_set_count(), total, M.MAX_KEPT_SETS,
    #gone > 0 and table.concat(gone, ",") or "none", collectgarbage("count") / 1024,
    low2g_text())
end

-- picked: kept for the session; wanted: named by the picker at this level.
local function refresh_picks()
  local want = {}
  if picker then
    local ok, names = pcall(picker)
    if ok and type(names) == "table" then
      for _, n in ipairs(names) do
        if type(n) == "string" then want[n] = true end
      end
    elseif not ok then
      level_error("hero picks not read", names)
    end
  end
  local shop_ok, here = shop.on(), rawget(_G, "KR_GAME")
  local n = 0
  for _, set in ipairs(sets) do
    local hosts = set.spec.hosts
    if set.spec.always then
      want[set.spec.name] = shop_ok and (hosts == nil or hosts[here] == true)
    end
    set.wanted = want[set.spec.name] == true
    if set.wanted and not set.picked and not set.failed then
      set.picked = true
      log.info("set %s picked: loaded from this level on", set.spec.name)
    end
    if set.picked and not set.failed then n = n + 1 end
  end
  return n
end

local function check_sounds()
  local S, say = live.S, nil
  for _, set in ipairs(sets) do
    if set.picked and not (set.spec.always and (not set.wanted or #set.spec.sounds == 0)) then
      if not say then
        say = checked_db == S.sounds and xlog.debug or xlog.info
        checked_db = S.sounds
      end
      local spec = set.spec
      local id = spec.sounds[1]
      local key = id and sound_key(id, list_set(spec.sound_tags or {}))
      local g = spec.sound_group and spec.sound_group.name
      local gs = g and string.format(", group %s %s", g,
        S.groups[g] ~= nil and "present" or "MISSING") or ""
      say("check %s: sound %s %s%s", spec.name, tostring(key),
        key and S.sounds[key] ~= nil and "present" or "MISSING", gs)
    end
  end
end

local function port_dep_names(spec)
  local names = {}
  for name in pairs(spec.port_deps or {}) do names[#names + 1] = name end
  table.sort(names)
  return names
end

-- Ports go in before sets, so a missing dep means its port is off this level.
local function port_dep_missing(spec)
  for _, name in ipairs(port_dep_names(spec)) do
    if not live.E.entities[name] then return name end
  end
  return nil
end

local function port_deps_off(spec)
  for _, name in ipairs(port_dep_names(spec)) do
    local tower, port = spec.port_deps[name], nil
    for _, p in ipairs(ports_all()) do
      if p.menu.tower == tower then port = p end
    end
    if not port or not list_set(port.templates)[name] then return "port missing: " .. tower end
    if port_off[port] then return "port off: " .. tower end
  end
  return nil
end

-- The end screen's gems gnome is a Frontiers frame KR1 and Origins lack.
shop.GNOME_SPEC = {file = "gui_common", ref = "main_icons_0001", ref_kro = "main_icons_0005",
  tag = false, stems = {"win_Gnome"}, shared = {"win_Gnome"}}
shop.GNOME_GAMES = {kr1 = true, kr3 = true}     -- Frontiers' own gui_common has it
shop.gnome = nil         -- {own}, or {failed = why}: once per session

function shop.load_gnome_art()
  if SRC then return false, "not the module" end
  if not shop.on() then return false, "not one kingdom" end
  local g = rawget(_G, "KR_GAME")
  if shop.GNOME_GAMES[g] ~= true then return true end
  local st, spec, db = shop.gnome, shop.GNOME_SPEC, live.I.db_atlas
  if st and st.failed then return false, st.failed end
  if not (db[spec.ref] or db[spec.ref_kro]) then return false, "level gui not loaded" end
  if st then
    restore_own(st.own)
    return true
  end
  local own = {frames = {}, pages = {}, shared = {}}
  local ok, err = pcall(function() load_atlas(spec, texture_size(), own, true) end)
  if not ok then
    shop.gnome = {failed = short(err)}
    level_error("shop gnome frame not loaded", err)
    return false, shop.gnome.failed
  end
  shop.gnome = {own = own}
  local nf = own.frames[spec.stems[1]]
  log.info("shop gnome frame on %s: %s", tostring(g),
    nf and db[spec.stems[1]] == nf and "win_Gnome lent" or "the game's own kept")
  return true
end

-- Must run after every loader's apply_sets, from the outermost wrap.
function shop.catalog_line()
  if not shop.on() then return end
  local cat = require("mod.content.shop_catalog")
  local ents, atlas = live.E.entities or {}, live.I.db_atlas
  local n, miss, fmiss = 0, {}, {}
  for _, id in ipairs(cat.ORDER) do
    local it = cat.ITEMS[id]
    if ents[it.template] then n = n + 1 else miss[#miss + 1] = id end
    for _, f in ipairs({it.icon_bag or "", it.vfx_frame or ""}) do
      if f ~= "" and not atlas[f] then fmiss[#fmiss + 1] = f end
    end
  end
  local d = live.director()
  local args = type(d) == "table" and d.next_item_args
  local idx = type(args) == "table" and args.level_idx
  log.info("[SHOP_CAT] game=%s level=%s templates=%d/%d missing=%s frames_missing=%s",
    tostring(rawget(_G, "KR_GAME")), tostring(idx or "?"), n, #cat.ORDER,
    #miss > 0 and table.concat(miss, ",") or "none",
    #fmiss > 0 and table.concat(fmiss, ",") or "none")
end

-- db nil: the towers' pass failed, so the sets run a pass of their own.
local function apply_sets(db)
  if #sets == 0 then return end
  local ok_size, size = pcall(texture_size)
  if ok_size then
    local seen = {}
    for _, set in ipairs(sets) do
      for _, a in ipairs(set.spec.atlases or {}) do
        if type(a.file) == "string" and not seen[a.file] then
          seen[a.file] = true
          pcall(purge_stale, a.file, size)
        end
      end
    end
  end
  local picked_n = refresh_picks()
  local gone, total = release_unwanted()
  if picked_n - #gone > 0 and not db then
    local ok, r = pcall(run_pass)
    if not ok then
      for _, set in ipairs(sets) do remove_set(set) end
      level_error("content sets not added this level", r)
      return
    end
    db = r
  end
  for _, set in ipairs(sets) do
    if set.failed then
      log.debug("%s skipped: failed earlier this session", set.spec.name)
    elseif not set.picked then
      log.debug("%s skipped: not picked this session", set.spec.name)
    elseif set.spec.always and not set.wanted then
      remove_set(set)
      log.debug("%s skipped: not a shop host here", set.spec.name)
    elseif port_dep_missing(set.spec) then
      remove_set(set)
      level_error(set.spec.name .. " not added this level",
        "port template missing: " .. port_dep_missing(set.spec))
    else
      local ok, err = pcall(function()
        apply_set(set, set.spec.own_scripts and run_pass(false, true) or db)
      end)
      if not ok and set.spec.frame_gate and tostring(err):find("^frame missing: ") then
        -- Missing art is out this level only; the next level checks again.
        remove_set(set)
        level_error(set.spec.name .. " not added this level", err)
      elseif not ok then
        -- Off for the session: a retry would meet its own half load and log
        -- a wrong reason.
        remove_set(set)
        set.failed = short(err)
        level_error(set.spec.name .. " not added this session", err)
      end
    end
  end
  check_sounds()
  pcall(shop.load_gnome_art)
  REG.shop_cat = true                                -- catalog line logs at depth 0
  pcall(low2g_line, gone, total)
end

--------------------------------------------------------------------------------
-- Install
--------------------------------------------------------------------------------

local function default_live()
  return {
    E = require("entity_db"),
    A = require("klove.animation_db"),
    I = require("klove.image_db"),
    S = require("sound_db"),
    i18n = require("i18n"),
    G = love.graphics,
    IM = love.image,
    FS = love.filesystem,                         -- for purge_stale
    audio = love.audio,
    require = require,
    translate = _G._,
    scripts = function() return package.loaded["scripts"] or require("scripts") end,
    menus = function() return require("data.tower_menus_data") end,
    director = function() return package.loaded["director"] end,
  }
end

-- Hash input per file: name, "\n", size, "\n", bytes, in list order.
local function read_chunks(hash_string)
  local parts, total = {}, 0
  local function add(name, data)
    total = total + #data
    if total > M.MAX_HASH_BYTES then error("files too large", 0) end
    parts[#parts + 1] = name .. "\n" .. #data .. "\n" .. data
  end
  for _, c in ipairs(M.CHUNKS) do
    local fn, data = xgame.load_chunk(c.file)
    if not fn then error(c.file:match("[^/]+$") .. ": " .. tostring(data), 0) end
    chunks[c.key] = fn
    add(c.file, data)
  end
  if M.UPGRADES_FILE then                       -- the pass's "upgrades"
    local fn, data = xgame.load_chunk(M.UPGRADES_FILE)
    if not fn then error(M.UPGRADES_FILE:match("[^/]+$") .. ": " .. tostring(data), 0) end
    chunks.upgrades = fn
    add(M.UPGRADES_FILE, data)
  end
  for _, name in ipairs({M.ANIMATIONS_FILE, M.MENUS_FILE}) do
    local fn, data = data_fn(name)
    if not fn then error(name:match("[^/]+$") .. ": " .. tostring(data), 0) end
    add(name, data)
  end
  return hash_string(table.concat(parts))
end

local function pick_animations(prefixes)
  prefixes = prefixes or M.ANIM_PREFIXES
  local t, why = data_table(M.ANIMATIONS_FILE)
  if not t or type(t.animations) ~= "table" then error("animations: " .. tostring(why), 0) end
  local out, n = {}, 0
  for k, v in pairs(t.animations) do
    if type(k) == "string" and type(v) == "table" and matches_any(k, prefixes) then
      out[k] = v
      n = n + 1
    end
  end
  if n == 0 then error("animations: none", 0) end
  return out, n
end

-- A port's anim_tags retarget only its own animations to the tagged frames.
local function tower_animations()
  local sprite, own = {}, {}
  for i, p in ipairs(M.TOWER_PORTS) do
    own[i] = {}
    for _, s in ipairs(p.sprite_tags or {}) do
      sprite[#sprite + 1] = s .. "_"
      own[i][#own[i] + 1] = s .. "_"
    end
  end
  local all = {}
  for _, s in ipairs(M.ANIM_PREFIXES) do all[#all + 1] = s end
  for _, s in ipairs(sprite) do all[#all + 1] = s end
  local t = pick_animations(all)
  local out, n = {}, 0
  for k, v in pairs(t) do
    if matches_any(k, M.ANIM_PREFIXES) then
      out[k] = v
      n = n + 1
    end
    if matches_any(k, sprite) then
      out[M.TAG .. k] = v
      n = n + 1
    end
  end
  if n == 0 then error("animations: none", 0) end
  for i, p in ipairs(M.TOWER_PORTS) do
    local tags = list_set(p.anim_tags or {})
    local function retag(key)
      local v = out[key]
      if v ~= nil and tags[v.prefix] then
        local c = {}
        for kk, vv in pairs(v) do c[kk] = vv end
        c.prefix = M.TAG .. v.prefix
        out[key] = c
      end
    end
    if next(tags) ~= nil then
      for k in pairs(t) do
        if matches_any(k, p.anim_prefixes) then retag(k) end
        if matches_any(k, own[i]) then retag(M.TAG .. k) end
      end
    end
  end
  return out, n
end

local function prefetch()
  local size = texture_size()
  for _, spec in ipairs(M.ATLASES) do
    local fn, why = data_fn(M.ASSETS .. "/images/" .. size .. "/" .. spec.file .. ".lua")
    if not fn then error("atlas " .. spec.file .. ": " .. tostring(why), 0) end
  end
  local fn, why = data_fn(M.SOUNDS_FILE)
  if not fn then error("sounds: " .. tostring(why), 0) end
  -- Size every page and ogg now, so a missing file drops the port at install
  -- (and shows in the join id) rather than mid level.
  local seen = {}
  for _, spec in ipairs(M.ATLASES) do
    local dir = M.ASSETS .. "/images/" .. size .. "/"
    local page_pat = "^" .. spec.file .. "%-%d+%.png$"
    for name, f in pairs(data_table(dir .. spec.file .. ".lua") or {}) do
      local a = type(name) == "string" and matches_any(name, spec.stems) and type(f) == "table"
        and type(f.a_name) == "string" and f.a_name:match(page_pat) and dir .. f.a_name
      if a and not seen[a] then
        seen[a] = true
        if not xgame.size(a, M.MAX_PNG_BYTES) then error("page unreadable: " .. f.a_name, 0) end
      end
    end
  end
  local defs = data_table(M.SOUNDS_FILE) or {}
  local port_defs = {}
  for _, p in ipairs(M.TOWER_PORTS) do
    for _, d in ipairs(p.sound_defs or {}) do port_defs[d.id] = d end
  end
  for _, id in ipairs(M.SOUNDS) do
    local d = defs[id] or port_defs[id]
    for _, f in ipairs(type(d) == "table" and type(d.files) == "table" and d.files or {}) do
      local path = sound_file_ok(f) and M.ASSETS .. "/sounds/files/" .. f
      if path and not seen[path] then
        seen[path] = true
        if not xgame.size(path, M.MAX_OGG_BYTES) then error("sound unreadable: " .. id, 0) end
      end
    end
  end
  local locale = live.i18n.current_locale
  if xgame.LOCALES[locale] then
    fn, why = data_fn(M.ASSETS .. "/strings/" .. locale .. ".lua")
    if not fn then error("strings: " .. tostring(why), 0) end
  end
end
local prefetch_once = prefetch
prefetch = function() return retry_ports(prefetch_once, port_off) end

function M.tower_report()
  local live_l, failed = {}, {}
  if not M.installed or not towers_on() or not tower_game() then return live_l, failed end
  if M.out_of_session then return live_l, failed end   -- not offered
  local names = all_towers or M.TOWERS        -- the ports off too
  if #names == 0 then                         -- off before add_ports ran
    names = {}
    for _, t in ipairs(M.TOWER_PORTS) do names[#names + 1] = t.menu.tower end
  end
  local here = list_set(M.tower_names())
  for _, name in ipairs(names) do
    if here[name] then live_l[#live_l + 1] = name else failed[#failed + 1] = name end
  end
  for _, d in ipairs(M.BUILD_OFF) do failed[#failed + 1] = d.name end
  return live_l, failed
end

function M.towers_here()
  return M.enabled and towers_on() and tower_game() ~= nil
end

-- Run by the outermost E:load wrap, after every loader applied. Never throws.
local function report_towers()
  if #REG.list < 2 then return end
  local live_l, failed = {}, {}
  for _, l in ipairs(REG.list) do
    if type(l.tower_report) == "function" then
      local ok, a, b = pcall(l.tower_report)
      if ok and type(a) == "table" and type(b) == "table" then
        for _, n in ipairs(a) do live_l[#live_l + 1] = n end
        for _, n in ipairs(b) do failed[#failed + 1] = n end
      end
    end
  end
  if #live_l + #failed == 0 then return end
  log.info("xgame towers: %s live, %s failed",
    #live_l > 0 and table.concat(live_l, ",") or "none",
    #failed > 0 and table.concat(failed, ",") or "none")
end

-- The pager pages choices in list order but loaders append in install order,
-- so ported items are re-sorted into plan order (natives never move).
local function order_wheels()
  local lines = M.WHEEL_PLAN[rawget(_G, "KR_GAME")]
  if type(lines) ~= "table" then return end
  local game_of, any = {}, false      -- an item's _mp_xgame (SOURCE) -> KR_GAME
  for _, l in ipairs(REG.list) do
    if type(l) == "table" and l.SOURCE ~= nil then
      game_of[l.SOURCE] = l.GAME
      if type(l.towers_here) == "function" and l.towers_here() then any = true end
    end
  end
  if not any then return end          -- no loader's towers in this game
  local ok, menus = pcall(live.menus)   -- as remove_crossbow: no menus, nothing to order
  if not ok or type(menus) ~= "table" then return end
  local at_place = {}
  for i, p in ipairs(M.WHEEL_PLACES) do at_place[p] = i end
  for line, plan in pairs(lines) do
    local wheel = menus[line]
    if type(plan) == "table" and type(wheel) == "table" then
      local rank = {}
      for i, e in ipairs(plan) do rank[e[1] .. ":" .. e[2]] = i end
      for _, from in ipairs(wheel) do
        local at, its = {}, {}
        for i, it in ipairs(type(from) == "table" and from or {}) do
          if type(it) == "table" and it._mp_xgame ~= nil then
            at[#at + 1] = i
            local r = rank[tostring(game_of[it._mp_xgame]) .. ":" .. tostring(it.action_arg)]
            its[#its + 1] = {it = it, n = #its + 1,
              r = at_place[it.place] or #M.WHEEL_PLACES + (r or #plan + 1)}
          end
        end
        table.sort(its, function(a, b)
          if a.r ~= b.r then return a.r < b.r end
          return a.n < b.n
        end)
        for k, i in ipairs(at) do from[i] = its[k].it end
      end
    end
  end
end
M.order_wheels = order_wheels

-- Read on every call, not at install: KR_GAME changes on a campaign switch.
local function home_game()
  local g = rawget(_G, "KR_GAME")
  if M.HOME_GAMES then return M.HOME_GAMES[g] == true end
  return g == xgame.RUNNING_GAME
end

local function sets_game()
  return M.SET_HOST_GAMES[rawget(_G, "KR_GAME")] == true
end

local function wrap_loads()
  local E, A, key = live.E, live.A, M.WRAP_KEY
  local what = M.CROSSBOW and "crossbow" or M.SOURCE .. " towers"
  if not E[key] then
    E[key] = E.load
    E.load = function(self, ...)
      -- A:load resets the depth, so a load that threw never leaves it raised.
      local depth = REG.e_depth or 0
      REG.e_depth = depth + 1
      local r = E[key](self, ...)
      REG.e_depth = depth
      local is_level = level_pending
      level_pending = false
      if M.enabled then shop.register_art() end        -- once per E:load
      local home, towers = sets_game(), tower_game() ~= nil
      if M.enabled and not (home or towers) then
        log.debug("E:load outside KR1: nothing added")
        if is_level then REG.shop_cat = true end
      elseif M.enabled and not is_level then
        log.debug("E:load outside a level: crossbow not added")
      elseif M.enabled then
        local db = nil
        if towers then
          local ok
          ok, db = pcall(apply_level)
          if not ok then
            remove_crossbow()
            level_error(what .. " not added this level", db)
            db = nil
          end
        end
        if home then apply_sets(db) end
      end
      if depth == 0 and REG.level_any then
        REG.level_any = false
        local okw, errw = pcall(order_wheels)
        if not okw then level_error("wheel order not set this level", errw) end
        report_towers()
        pcall(function() require("mod.coop.rebal_wire").templates(self) end)
      end
      if depth == 0 and REG.shop_cat then              -- after all apply_sets
        REG.shop_cat = nil
        local okc, errc = pcall(shop.catalog_line)
        if not okc then log.error("[SHOP_CAT] line failed: %s", short(errc)) end
      end
      if depth == 0 then REG.shop_art = nil end        -- the next E:load again
      return r
    end
  end
  if not A[key] then
    A[key] = A.load
    A.load = function(self, ...)
      REG.e_depth, REG.shop_art, REG.shop_cat = nil, nil, nil
      local r = A[key](self, ...)
      local home, towers = sets_game(), tower_game() ~= nil
      level_pending = home or towers
      REG.level_any = true                     -- a level: the next E:load reports
      if M.enabled and towers then
        local ok, err = pcall(add_animations, self)
        if not ok then level_error(what .. " animations not added", err) end
      end
      if M.enabled and home then
        for _, set in ipairs(sets) do
          if not set.failed then
            local ok, err = pcall(add_animations, self, set.anim)
            if not ok then level_error(set.spec.name .. " animations not added", err) end
          end
        end
      end
      return r
    end
  end
end

local check_port

local function add_ports()
  local function append(dst, src)
    for _, v in ipairs(src) do dst[#dst + 1] = v end
  end
  for _, t in ipairs(M.TOWER_PORTS) do
    append(M.TEMPLATES, t.templates)
    M.TOWERS[#M.TOWERS + 1] = t.menu.tower
    append(M.ANIM_PREFIXES, t.anim_prefixes)
    append(M.SOUNDS, t.sounds)
    append(M.STRING_PREFIXES, t.string_prefixes)
    append(M.STRING_TAGS, t.string_tags or {})
    append(M.FRAME_TAGS, t.frame_tags or {})
    append(M.GUARDS, t.guards or {})
    append(M.CORPSE_GUARDS, t.corpse_guards or {})
    append(M.ATLASES, t.atlases)
    append(M.UNUSED_DEPS, t.unused_deps or {})
    append(M.MODIFIERS, t.modifiers or {})
    M.MENUS[#M.MENUS + 1] = t.menu
  end
end
local function guards_ok(db, p)
  for _, k in ipairs(p.guards or {}) do
    local path = M.GUARD_AT[k.at]
    local at = db.entities[k.template]
    at = type(at) == "table" and at[path[1]] or nil
    if path[2] then
      at = type(at) == "table" and type(at[path[2]]) == "table" and at[path[2]][k.index] or nil
    end
    if type(at) ~= "table" or type(at.vis_flags) ~= "number" then return false end
    for g in pairs(M.TOWER_GAMES) do
      local flags = M.GUARD[k.class][g]
      if type(flags) ~= "table" then return false end
      for _, f in ipairs(flags) do
        if type(rawget(_G, f)) ~= "number" then return false end
      end
    end
  end
  for _, name in ipairs(p.corpse_guards or {}) do
    local t = db.entities[name]
    local s = type(t) == "table" and t.main_script
    if type(s) ~= "table" or type(s.update) ~= "function" then return false end
  end
  return true
end

local function do_install(opts)
  local res = xgame.result
  if not (res and res.rc == 1) then return off(M.SOURCE .. " not mounted") end
  -- A bad port is left out alone; the crossbow stays.
  if not SRC then
    local taken, good, towers = {}, {}, {}
    for i, p in ipairs(M.TOWER_PORTS) do
      local bad = check_port(p, M.TOWER_GAMES, nil, taken)
      local m = type(p) == "table" and type(p.menu) == "table" and p.menu.tower
      if not bad and towers[p.menu.tower] then bad = "duplicate tower" end
      m = type(m) == "string" and m:match("^[%w_]+$")       -- is_name (defined below)
      if bad then M.BUILD_OFF[#M.BUILD_OFF + 1] = {name = m or "#" .. i, reason = bad}
      else
        good[#good + 1] = p
        towers[p.menu.tower] = true
        for _, d in ipairs(p.sound_defs or {}) do taken[d.id] = true end
      end
    end
    M.TOWER_PORTS = good
  end
  if towers_on() then add_ports() end
  live = opts.live or default_live()
  local hash_string = opts.hash_string
  if not hash_string then hash_string = require("mod.net.version_check").hash_string end
  local hash = read_chunks(hash_string)
  -- A dry run, so failures happen here rather than in a level.
  local db = retry_ports(run_pass, port_off)
  if not db then return off("template pass failed") end
  local bad_guards = false
  for _, p in ipairs(M.TOWER_PORTS) do
    if not guards_ok(db, p) then
      port_off[p], bad_guards = "bad guards", true
      log.info("%s port off at install: %s (bad guards)", M.SOURCE, p.menu.tower)
    end
  end
  if bad_guards then
    rebuild_ports()
    db = run_pass()
    if not db then return off("template pass failed") end
  end
  local n_anim = 0
  anim_data = {}
  if towers_on() then anim_data, n_anim = tower_animations() end
  prefetch()
  wrap_loads()
  M.id = M.GAME .. "#" .. hash
  M.enabled = true
  log.info("loader on: templates=%d animations=%d id=%s", #M.TEMPLATES, n_anim, M.id)
end

M.FRONTIERS_CAMPAIGN, M.ORIGINS_CAMPAIGN = "kr2", "kr3"
local function frontiers_out()
  local ok, out = pcall(function()
    local fuse = require("mod.coop.fuse")
    return not fuse.campaign_joined(M.FRONTIERS_CAMPAIGN)
      and fuse.campaign_joined(M.ORIGINS_CAMPAIGN) == true
  end)
  return ok and out == true
end

-- Its own failure never turns the module off.
local function install_origins(opts)
  if SRC or not (M.enabled or M.out_of_session) or M.origins_loader ~= nil then return end
  if not xgame.from_origins(M.ORIGINS.CHUNKS[4].file) then
    M.origins_loader = false
    return
  end
  local inst = M.new(M.ORIGINS)
  M.origins_loader = inst or false
  if inst then inst.install({live = opts.live, hash_string = opts.hash_string}) end
end

-- Returns true when it tried (the join id then carries the outcome).
local function install_kr1(opts)
  if SRC or not (M.enabled or M.out_of_session) or M.kr1_loader ~= nil then return false end
  local mopts = opts.kr1_mount
  if opts.live and not mopts then return false end
  xgame.mount_kr1(mopts)
  if not xgame.from_kr1(M.KR1.CHUNKS[4].file) then
    M.kr1_loader = false
    return true
  end
  local inst = M.new(M.KR1)
  M.kr1_loader = inst or false
  if inst then inst.install({live = opts.live, hash_string = opts.hash_string}) end
  return true
end

-- The join id covers these too, so a peer whose KR1 towers failed or differ
-- is refused at join instead of missing a tower the other side builds.
function M.kr1_id_files()
  local sizes, files, seen = {}, {}, {}
  for s in pairs(xgame.KR1_TEXTURE_SIZES) do sizes[#sizes + 1] = s end
  table.sort(sizes)
  for _, s in ipairs(sizes) do
    for _, t in ipairs(M.KR1.TOWER_PORTS) do
      -- A port check_source left out may have any shape.
      for _, a in ipairs(type(t) == "table" and type(t.atlases) == "table" and t.atlases or {}) do
        local name = type(a) == "table" and type(a.file) == "string"
          and M.KR1.ASSETS .. "/images/" .. s .. "/" .. a.file .. ".lua"
        if name and not seen[name] then
          seen[name] = true
          files[#files + 1] = name
        end
      end
    end
  end
  files[#files + 1] = M.KR1.ASSETS .. "/sounds/sounds.lua"
  return files
end

-- Same form as version_check's O_FILES: name, "\0", size or "!unread", "\0", bytes.
local function kr1_part(id)
  local parts = {id}
  for _, name in ipairs(M.kr1_id_files()) do
    local ok, data = pcall(xgame.kr1_read, name, M.MAX_DATA_BYTES)
    if not (ok and type(data) == "string") then data = nil end
    parts[#parts + 1] = name .. "\0" .. (data and tostring(#data) or "!unread") .. "\0"
      .. (data or "")
  end
  return table.concat(parts, "\n")
end

local function fold_kr1_id(opts)
  if not M.enabled then return end
  local k = M.kr1_loader
  local part = type(k) == "table" and k.enabled and kr1_part(k.id) or "kr1 off"
  local hash_string = opts.hash_string or require("mod.net.version_check").hash_string
  M.id = M.GAME .. "#" .. hash_string(M.id .. "\n" .. part)
end

-- Join id for a session without Frontiers.
M.TOWERS_ID_GAME = "kr1"
local towers_id = ""
local function make_towers_id(opts)
  local o, k = M.origins_loader, M.kr1_loader
  local opart = type(o) == "table" and o.enabled and o.id or "kro off"
  local part = type(k) == "table" and k.enabled and kr1_part(k.id) or "kr1 off"
  local hash_string = opts.hash_string or require("mod.net.version_check").hash_string
  towers_id = M.TOWERS_ID_GAME .. "#" .. hash_string(opart .. "\n" .. part)
end

-- Session-off ports go in the id, so a peer with another live list is refused.
local function fold_ports(opts)
  if not M.enabled then return end
  local offs, why = {}, {}
  for _, d in ipairs(M.BUILD_OFF) do
    offs[#offs + 1] = d.name
    why[#why + 1] = d.name .. " (" .. d.reason .. ")"
  end
  for _, t in ipairs(ports_all()) do
    if port_off[t] then
      offs[#offs + 1] = t.menu.tower
      why[#why + 1] = t.menu.tower .. " (" .. port_off[t] .. ")"
    end
  end
  if #offs == 0 then return end
  table.sort(offs)
  local hash_string = opts.hash_string or require("mod.net.version_check").hash_string
  M.id = M.GAME .. "#" .. hash_string(M.id:sub(#M.GAME + 2) .. "\nports off\n"
    .. table.concat(offs, "\n"))
  log.info("%s ports off: %s", M.SOURCE, table.concat(why, ", "))
end

-- Truncates every list of M to its pre-add_ports length, then re-adds the
-- ports that are on.
function rebuild_ports()
  if all_towers == nil then
    all_towers = {}
    for i, n in ipairs(M.TOWERS) do all_towers[i] = n end
  end
  all_ports = ports_all()
  for k, n in pairs(base_len) do
    local v = M[k]
    if type(v) == "table" then
      for i = #v, n + 1, -1 do v[i] = nil end
    end
  end
  local on = {}
  for _, t in ipairs(all_ports) do
    if not (port_off[t] or level_off[t]) then on[#on + 1] = t end
  end
  M.TOWER_PORTS = on
  add_ports()
  sounds_done, assets_done = false, false
end

-- Never throws.
function shop.register_sets()
  if SRC or not shop.on() then return end
  local added, out = 0, {}
  for _, row in ipairs({{"krf", M}, {"kro", M.origins_loader}}) do
    local l = row[2]
    if type(l) == "table" and l.enabled == true and type(l.add_set) == "function" then
      for _, spec in ipairs(M.SHOP_SETS[row[1]]) do
        local ok, done = pcall(l.add_set, spec)
        if ok and done == true then added = added + 1 else out[#out + 1] = spec.name end
      end
    end
  end
  log.info("shop sets: %d added, not added: %s", added, #out > 0 and table.concat(out, ",")
    or "none")
end

-- Once per process, after love.load and xgame.mount(). Never throws.
function M.install(opts)
  if M.installed then return M.enabled end
  M.installed = true
  if not SRC and frontiers_out() then          -- Frontiers not joined
    M.out_of_session = true
    off("frontiers not in the session")
  else
    local ok, err = pcall(do_install, opts or {})
    if not ok then off(err) end
    local okp, errp = pcall(fold_ports, opts or {})
    if not okp then off("join id: " .. tostring(errp)) end
  end
  local oko, erro = pcall(install_origins, opts or {})
  if not oko then log.info("origins towers not started: %s", short(erro)) end
  local okk, tried = pcall(install_kr1, opts or {})
  if not okk then log.info("kr1 towers not started: %s", short(tried)) end
  if M.out_of_session then
    -- A failed id fails closed: no towers on this side, the id "".
    local okt, errt = pcall(make_towers_id, opts or {})
    if not okt then
      towers_id = ""
      for i = 2, #REG.list do pcall(REG.list[i].off, "join id") end
      log.info("towers off: join id: %s", short(errt))
    end
  elseif not okk or tried then
    local okf, errf = pcall(fold_kr1_id, opts or {})
    if not okf then off("join id: " .. tostring(errf)) end
  end
  local oks, errs = pcall(shop.register_sets)
  if not oks then log.info("shop sets not added: %s", short(errs)) end
  return M.enabled
end

function M.content_id() return M.enabled and M.id or "" end
function M.towers_id() return M.out_of_session and towers_id or "" end
local function live_names(list)
  local out = {}
  if not M.enabled or not live then return out end
  for _, n in ipairs(list) do
    local name = tagged_template(n)             -- its live name
    local t = copied[name]
    if t ~= nil and live.E.entities[name] == t then out[#out + 1] = name end
  end
  return out
end

function M.tower_names() return live_names(M.TOWERS) end
function M.level_off_menus()
  local out = {}
  for t in pairs(level_off) do
    if type(t) == "table" and type(t.menu) == "table" then out[#out + 1] = t.menu end
  end
  return out
end
function M.modifier_names() return live_names(M.MODIFIERS) end

local function is_list_of_names(t)
  if type(t) ~= "table" or #t == 0 then return false end
  for _, v in ipairs(t) do
    if type(v) ~= "string" or v == "" or v:find("[^%w_]") then return false end
  end
  return true
end

-- Dry run of load_atlas: sizes every page, loads nothing.
local function check_atlas_files(a, size)
  local dir = M.ASSETS .. "/images/" .. size
  local frames, why = data_table(dir .. "/" .. a.file .. ".lua")
  if not frames then error("atlas " .. a.file .. ": " .. tostring(why), 0) end
  local page_pat = "^" .. a.file .. "%-%d+%.png$"
  local pages, n = {}, 0
  for name, f in pairs(frames) do
    if type(name) == "string" and matches_any(name, a.stems) then
      if type(f) ~= "table" or type(f.a_name) ~= "string" or not f.a_name:match(page_pat) then
        error("bad frame in " .. a.file, 0)
      end
      pages[f.a_name] = true
      n = n + 1
    end
  end
  if n == 0 then error("no frames in " .. a.file, 0) end
  for a_name in pairs(pages) do
    if not xgame.size(dir .. "/" .. a_name, M.MAX_PNG_BYTES) then
      error("page unreadable in " .. a.file, 0)
    end
  end
end

-- Dry run of load_sounds. Ids must be free only where the game hosts sets: at
-- home its tables already hold the set's own native ids.
local function check_sound_files(spec)
  local defs, why = data_table(M.SOUNDS_FILE)
  if not defs then error("sounds: " .. tostring(why), 0) end
  local S, tags, host = live.S, list_set(spec.sound_tags or {}), sets_game()
  if spec.hosts and not spec.hosts[rawget(_G, "KR_GAME")] then host = false end
  local extra = set_extra_defs(spec)
  for _, list in ipairs({spec.sounds, spec.shared_sounds or {}}) do
    for _, id in ipairs(list) do
      local d, key = extra[id] or defs[id], sound_key(id, tags)
      if type(d) ~= "table" or type(d.files) ~= "table" then error("sound missing: " .. id, 0) end
      if host and S.sounds[key] and not xsounds[key] then
        error("sound collides: " .. key, 0)
      end
      if not S.source_groups[d.source_group] then error("sound group unknown: " .. id, 0) end
      for _, fn in ipairs(d.files) do
        if not sound_file_ok(fn) then error("bad sound file", 0) end
        if not xgame.size(M.ASSETS .. "/sounds/files/" .. fn, M.MAX_OGG_BYTES) then
          error("sound unreadable: " .. id, 0)
        end
      end
    end
  end
  for _, m in ipairs(spec.sound_mixes or {}) do
    if (host and S.sounds[m.id]) or defs[m.id] then error("sound collides: " .. m.id, 0) end
  end
  local g = spec.sound_group
  if g and host and S.groups[g.name] then error("sound group collides: " .. g.name, 0) end
end

-- Our picks are added after A:load, so "layerX" animations are expanded per
-- layer here the same way animation_db does it.
M.MAX_LAYERS = 16
local function expand_layers(anim)
  local out, layered = {}, {}
  for k, v in pairs(anim) do
    if v.layer_from ~= nil or v.layer_to ~= nil or v.layer_prefix ~= nil then
      layered[k] = v
    else
      out[k] = v
    end
  end
  for k, v in pairs(layered) do
    local from, to, pre = v.layer_from, v.layer_to, v.layer_prefix
    if type(from) ~= "number" or type(to) ~= "number" or type(pre) ~= "string"
        or from % 1 ~= 0 or to % 1 ~= 0 or from > to or to - from >= M.MAX_LAYERS
        or not k:find("layerX", 1, true) then
      error("bad layered animation: " .. k, 0)
    end
    for i = from, to do
      local nk = k:gsub("layerX", "layer" .. i)
      out[nk] = {pre = v.pre, post = v.post, from = v.from, to = v.to, ranges = v.ranges,
        frames = v.frames, prefix = string.format(pre, i)}
    end
  end
  return out
end

-- Runs before anything of the set is read.
local function check_spec(spec)
  if type(spec) ~= "table" or type(spec.name) ~= "string" then return "bad set" end
  if spec.always ~= nil and spec.always ~= true then return "bad always" end
  if spec.hosts ~= nil then
    if type(spec.hosts) ~= "table" or next(spec.hosts) == nil then
      return "bad hosts"
    end
    for g, v in pairs(spec.hosts) do
      if v ~= true or M.SET_HOST_GAMES[g] ~= true then return "bad hosts" end
    end
  end
  if spec.frame_gate ~= nil and spec.frame_gate ~= true then return "bad frame_gate" end
  local remap = spec.frame_remap
  if remap ~= nil and (spec.frame_gate ~= true or type(remap) ~= "string"
      or not remap:match("^%l[%l%d_]*_$")) then
    return "bad frame_remap"
  end
  if spec.own_scripts ~= nil and (spec.own_scripts ~= true or SRC
      or type(M.SHOP_SCRIPTS_FILE) ~= "string") then
    return "bad own_scripts"
  end
  for _, k in ipairs({"templates", "anim_prefixes", "sounds"}) do
    local v = spec[k]
    if not is_list_of_names(v) and not (spec.always == true and type(v) == "table" and #v == 0
        and next(v) == nil) then
      return "bad " .. k
    end
  end
  if type(spec.atlases) ~= "table" or (#spec.atlases == 0 and spec.frame_gate ~= true) then
    return "bad atlases"
  end
  for _, a in ipairs(spec.atlases) do
    if type(a) ~= "table" or type(a.file) ~= "string" or type(a.ref) ~= "string"
        or not is_list_of_names(a.stems) then
      return "bad atlas"
    end
    if (a.ref_kro ~= nil and not is_list_of_names({a.ref_kro}))
        or (a.shared ~= nil and not is_list_of_names(a.shared)) then
      return "bad atlas"
    end
    if a.tag_shared ~= nil then
      local stems = list_set(a.stems)
      if a.tag ~= true or not is_list_of_names(a.tag_shared) then return "bad atlas" end
      for _, s in ipairs(a.tag_shared) do
        if not stems[s] then return "bad atlas" end
      end
    end
  end
  local tpl = list_set(spec.templates)
  for _, k in ipairs({"shared_templates", "unused_deps"}) do
    if spec[k] ~= nil and not is_list_of_names(spec[k]) then return "bad " .. k end
    for _, n in ipairs(spec[k] or {}) do
      if tpl[n] then return "bad " .. k .. ": " .. n end
    end
  end
  if spec.live_names ~= nil then
    if type(spec.live_names) ~= "table" then return "bad live_names" end
    for n, key in pairs(spec.live_names) do
      if not tpl[n] or key ~= M.TAG .. n then return "bad live_names: " .. tostring(n) end
    end
  end
  -- Digits too: KR1's Ten Shi uses HERO_10YR_.
  if type(spec.string_prefix) ~= "string" or not spec.string_prefix:match("^[%u%d_]+$") then
    return "bad string prefix"
  end
  for _, k in ipairs({"anim_tags", "sprite_tags", "shared_sounds", "sound_tags"}) do
    if spec[k] ~= nil and not is_list_of_names(spec[k]) then return "bad " .. k end
  end
  local own = list_set(spec.sounds)
  for _, id in ipairs(spec.shared_sounds or {}) do
    if own[id] then return "sound both own and shared: " .. id end
  end
  local shared, tagged = list_set(spec.shared_sounds or {}), list_set(spec.sound_tags or {})
  for _, id in ipairs(spec.sound_tags or {}) do
    if not own[id] and not shared[id] then return "bad sound_tags: " .. id end
  end
  for _, k in ipairs({"extra_sound_ids", "host_sounds"}) do
    if spec[k] ~= nil and not is_list_of_names(spec[k]) then return "bad " .. k end
  end
  for _, id in ipairs(spec.extra_sound_ids or {}) do
    if not own[id] and not shared[id] then return "bad extra_sound_ids: " .. id end
  end
  for _, id in ipairs(spec.host_sounds or {}) do
    if own[id] or shared[id] then return "bad host_sounds: " .. id end
  end
  if spec.port_deps ~= nil then
    if type(spec.port_deps) ~= "table" or next(spec.port_deps) == nil then
      return "bad port_deps"
    end
    local mine = list_set(spec.templates)
    for name, tower in pairs(spec.port_deps) do
      if not is_list_of_names({name}) or not is_list_of_names({tower}) or mine[name] then
        return "bad port_deps"
      end
    end
  end
  local mixes = spec.sound_mixes
  if mixes ~= nil and type(mixes) ~= "table" then return "bad sound mix" end
  for _, m in ipairs(mixes or {}) do
    if type(m) ~= "table" or type(m.id) ~= "string" or m.id == "" or m.id:find("[^%w_]")
        or not is_list_of_names(m.from) or not M.MIX_MODES[m.mode] then
      return "bad sound mix"
    end
    for _, id in ipairs(m.from) do
      if not own[id] or tagged[id] then return "bad sound mix" end
    end
  end
  local la = spec.lobby_atlas
  if la ~= nil and (type(la) ~= "table" or type(la.file) ~= "string"
      or type(la.ref) ~= "string" or not is_list_of_names(la.stems)) then
    return "bad lobby atlas"
  end
  if spec.guards ~= nil then
    local mine = list_set(spec.templates)
    if type(spec.guards) ~= "table" or #spec.guards == 0 then return "bad guards" end
    for _, k in ipairs(spec.guards) do
      if type(k) ~= "table" or not mine[k.template] or not M.GUARD_AT[k.at]
          or not M.GUARD[k.class] then
        return "bad guards"
      end
      local i = k.index
      if M.GUARD_AT[k.at][2] then
        if type(i) ~= "number" or i % 1 ~= 0 or i < 1 or i > 16 then return "bad guards" end
      elseif i ~= nil then
        return "bad guards"
      end
    end
  end
  -- A sound id is owned by one set; others list it in shared_sounds, and
  -- either every set that plays an id tags it or none does.
  local used, owned = list_set(M.TEMPLATES), list_set(M.SOUNDS)
  for _, set in ipairs(sets) do
    if set.spec.name == spec.name then return "set added twice" end
    for _, n in ipairs(set.spec.templates) do used[n] = true end
    for _, id in ipairs(set.spec.sounds) do owned[id] = true end
    for _, m in ipairs(set.spec.sound_mixes or {}) do owned[m.id] = true end
    local their = list_set(set.spec.sound_tags or {})
    for _, list in ipairs({set.spec.sounds, set.spec.shared_sounds or {}}) do
      for _, id in ipairs(list) do
        if (own[id] or shared[id]) and not their[id] ~= not tagged[id] then
          return "sound tagged in one set only: " .. id
        end
      end
    end
  end
  for _, n in ipairs(spec.templates) do
    if used[n] then return "template in two sets: " .. n end
  end
  for _, id in ipairs(spec.sounds) do
    if owned[id] then return "sound in two sets: " .. id end
  end
  for _, m in ipairs(mixes or {}) do
    if owned[m.id] then return "sound in two sets: " .. m.id end
  end
  return nil
end

-- Dry-runs everything a level will load, so a set that can't load is never
-- added. Returns true, or false and a reason. Never throws.
function M.add_set(spec)
  if not M.enabled then return false, "loader off" end
  local bad = check_spec(spec)
  if bad then
    log.info("set not added: %s", short(bad))
    return false, bad
  end
  bad = port_deps_off(spec)
  if bad then
    log.info("set %s not added: %s", spec.name, bad)
    return false, bad
  end
  local ok, res = pcall(function()
    local size = texture_size()
    for _, a in ipairs(spec.atlases) do check_atlas_files(a, size) end
    check_sound_files(spec)
    local anim = #spec.anim_prefixes > 0
      and expand_layers(pick_animations(spec.anim_prefixes)) or {}
    if spec.sprite_tags then
      local pre = {}
      for i, p in ipairs(spec.sprite_tags) do pre[i] = p .. "_" end
      for k, v in pairs(expand_layers(pick_animations(pre))) do anim[M.TAG .. k] = v end
    end
    local tags = list_set(spec.anim_tags or {})
    for k, v in pairs(anim) do
      if tags[v.prefix] then
        local c = {}
        for kk, vv in pairs(v) do c[kk] = vv end
        c.prefix = M.TAG .. v.prefix
        anim[k] = c
      end
    end
    if spec.own_scripts then shop.read_scripts() end
    local db = run_pass(false, spec.own_scripts == true)
    for _, list in ipairs({spec.templates, spec.shared_templates or {}}) do
      for _, name in ipairs(list) do
        if type(db.entities[name]) ~= "table" then error("template missing: " .. name, 0) end
      end
    end
    if spec.own_scripts then shop.check_scripts(db, spec.templates) end
    for _, k in ipairs(spec.guards or {}) do
      if not set_guard_check(db, k) then error("guard missing: " .. k.template, 0) end
      for g in pairs(M.SET_GUARD_GAMES) do
        for _, f in ipairs(M.GUARD[k.class][g] or {false}) do
          if type(rawget(_G, f)) ~= "number" then
            error("guard flag missing: " .. tostring(f), 0)
          end
        end
      end
    end
    return anim
  end)
  if not ok then
    log.info("set %s not added: %s", spec.name, short(res))
    return false, short(res)
  end
  local set = {spec = spec, anim = res, copied = {}}
  -- A failed lobby portrait keeps the set: a peer's pick still needs it here.
  if spec.lobby_atlas then
    local lok, lerr = pcall(function() check_atlas_files(spec.lobby_atlas, texture_size()) end)
    if not lok then
      set.lobby_failed = short(lerr)
      log.info("set %s lobby portrait off: %s", spec.name, set.lobby_failed)
    end
  end
  sets[#sets + 1] = set
  log.info("set %s added: templates=%d", spec.name, #spec.templates)
  return true
end

function M.set_live_names(set_name)
  local out = {}
  if not M.enabled or not live then return out end
  for _, set in ipairs(sets) do
    if set.spec.name == set_name and not set.failed then
      for name, key in pairs(set.live_keys or {}) do
        local t = set.copied[key]
        if t ~= nil and live.E.entities[key] == t then out[name] = key end
      end
    end
  end
  return out
end

-- A renamed template is listed by its own name while the live key holds our copy.
function M.set_names(set_name)
  local out = {}
  if not M.enabled or not live then return out end
  for _, set in ipairs(sets) do
    if set.spec.name == set_name and not set.failed then
      for _, name in ipairs(set.spec.templates) do
        local key = (set.live_keys or {})[name] or name
        local t = set.copied[key]
        if t ~= nil and live.E.entities[key] == t then out[#out + 1] = name end
      end
    end
  end
  return out
end

-- Hero sets only. The module also lists every instance's sets: the join check
-- reads the module alone.
function M.set_list()
  local out, seen = {}, {}
  if M.enabled then
    for _, set in ipairs(sets) do
      if not set.failed and not set.spec.always then
        out[#out + 1] = set.spec.name
        seen[set.spec.name] = true
      end
    end
  end
  if SRC then return out end
  for i = 2, #REG.list do
    local inst = REG.list[i]
    local ok, more = pcall(function() return inst.set_list() end)
    for _, n in ipairs(ok and type(more) == "table" and more or {}) do
      if type(n) == "string" and not seen[n] then
        out[#out + 1] = n
        seen[n] = true
      end
    end
  end
  return out
end

-- Only picked sets load: every set's pages at once is too much texture memory.
function M.set_picker(fn)
  picker = type(fn) == "function" and fn or nil
end

function M.picked_list()
  local out = {}
  if not M.enabled then return out end
  for _, set in ipairs(sets) do
    if set.picked and not set.failed and not set.spec.always then
      out[#out + 1] = set.spec.name
    end
  end
  return out
end

-- Returns sets and rows added, or 0, 0 and a short reason. Never throws.
local function register_hero_sets(source, inst)
  if SRC then return 0, 0, "not the module" end
  if not inst then return 0, 0, source .. " loader off" end
  local ok, hm = pcall(require, M.HERO_SET_MODULES[source])
  if not ok or type(hm) ~= "table" or type(hm.SETS) ~= "table" then
    return 0, 0, source .. " hero sets not in the mod"
  end
  local xh = package.loaded["mod.content.xgame_heroes"]
  local taken = {}
  for _, row in ipairs(type(xh) == "table" and type(xh.ROSTER) == "table" and xh.ROSTER or {}) do
    if type(row) == "table" and type(row.set) == "string" then taken[row.set] = true end
  end
  local n = 0
  for _, spec in ipairs(hm.SETS) do
    if type(spec) == "table" and not taken[spec.name] then
      local oks, added = pcall(inst.add_set, spec)
      if oks and added == true then n = n + 1 end
    end
  end
  if n == 0 then return 0, 0, "no " .. source .. " set added" end
  if type(xh) == "table" and type(xh.picked_sets) == "function" then
    pcall(inst.set_picker, xh.picked_sets)
  end
  local rows = 0
  if type(xh) == "table" and type(xh.register_roster_rows) == "function" then
    local okl, names = pcall(inst.set_list)
    local okr, r = pcall(xh.register_roster_rows, hm.ROSTER, okl and names or {})
    if okr and type(r) == "number" then rows = r end
  end
  log.info("%s hero sets: %d added, %d roster rows", source, n, rows)
  return n, rows
end

-- g defaults to the running KR_GAME. Never throws.
function M.sets_host(g)
  g = g or rawget(_G, "KR_GAME")
  for _, l in ipairs(REG.list) do
    if type(l) == "table" and l.enabled == true and type(l.SET_HOST_GAMES) == "table"
        and rawget(l.SET_HOST_GAMES, g) == true then
      return true
    end
  end
  return false
end

function M.register_kr1_hero_sets() return register_hero_sets("kr1", M.kr1_loader) end
function M.register_kro_hero_sets() return register_hero_sets("kro", M.origins_loader) end

-- Frames are cropped: a whole 2048 px page holds about 16 MB. A failed load is
-- final for the session (no retry into a half load). Never throws.
function M.load_lobby(set_name)
  if not M.enabled or not live then return false, "loader off" end
  local set = nil
  for _, s in ipairs(sets) do
    if s.spec.name == set_name then set = s end
  end
  if not set or set.failed then return false, "set not added" end
  local la = set.spec.lobby_atlas
  if not la then return false, "no lobby atlas" end
  if set.lobby_failed then return false, set.lobby_failed end
  if not home_game() then return false, "not in KR1" end
  if set.lobby then
    restore_own(set.lobby)
    return true
  end
  if not live.I.db_atlas[la.ref] then return false, "map not loaded" end
  local own = {frames = {}, pages = {}}
  local kept, page_bytes = 0, 0
  local ok, err = pcall(function()
    kept, page_bytes = load_atlas(la, texture_size(), own, true)
  end)
  if not ok then
    set.lobby_failed = short(err)
    level_error(set.spec.name .. " lobby portrait not loaded", err)
    return false, set.lobby_failed
  end
  set.lobby = own
  local cuts = {}
  for key in pairs(own.pages) do cuts[#cuts + 1] = key end
  table.sort(cuts)
  log.info("XHERO lobby portrait loaded: %s (%s; %d bytes kept of %d page bytes)",
    set.spec.templates[1], table.concat(cuts, ","), kept, page_bytes)
  return true
end

--------------------------------------------------------------------------------
-- The hero room page
--------------------------------------------------------------------------------

-- All room frames load tagged: the room code names frames KR1 also has.
if not SRC then
  M.ROOM_ATLAS = {file = "screen_map", ref = "mapButtons_portrait_hero_0001", tag = true,
    room = true, stems = {"heroroom_", "hero_bar_", "portrait_notxt_", "levelSelect_closeBtn_"}}
  M.ROOM_SLOT_TEMPLATE = "krf/kr2/data/slot_template.lua"
  M.ROOM_MAP_DATA = "krf/kr2-desktop/data/map_data.lua"
end
-- map_data.lua is code, so it runs locked: its own env, a `require` that only
-- returns inert stubs for its four modules, and copied numbers. Only plain
-- row fields come out.
M.ROOM_ROW_NUMBERS = {"thumb", "portrait", "icon", "available_level", "starting_level"}
M.ROOM_ROWS_MAX = 64          -- Frontiers has 16 heroes
M.ROOM_STATS_MAX = 8          -- KR1 rows: 4 stats
M.ROOM_CONFIG_DEPTH = 8       -- hero_names_config nests 5 deep
M.ROOM_CONFIG_ITEMS = 2048    -- plain values copied from it, at most
local room = nil      -- {own, db, slot_template, map_data}, or {failed = why}

-- i18n:cjk as the game has it, on a copied locale.
local function stub_cjk(self, default, zh, ja, ko)
  local cl = self.current_locale
  if (cl == "zh-Hans" or cl == "zh-Hant") and zh then return zh end
  if cl == "ja" and ja then return ja end
  if cl == "ko" and ko then return ko end
  return default
end

local function room_stub_modules(locale)
  return {
    ["data.map_animations_paths"] = {},
    map_decos_functions = setmetatable({}, {__index = function() return {} end}),
    ["klua.vector"] = {
      v = function(x, y) return {x = x, y = y} end,
      r = function(x, y, w, h) return {pos = {x = x, y = y}, size = {x = w, y = h}} end,
    },
    i18n = {current_locale = locale, cjk = stub_cjk},
  }
end

local function plain_copy(t, depth, budget)
  if depth > M.ROOM_CONFIG_DEPTH then error("names config too deep", 0) end
  local out = {}
  for k, v in pairs(t) do
    budget.n = budget.n + 1
    if budget.n > M.ROOM_CONFIG_ITEMS then error("names config too big", 0) end
    local kt, vt = type(k), type(v)
    if (kt == "string" or kt == "number") then
      if vt == "table" then
        out[k] = plain_copy(v, depth + 1, budget)
      elseif vt == "string" or vt == "number" or vt == "boolean" then
        out[k] = v
      end
    end
  end
  return out
end

local function whole(v)
  return type(v) == "number" and v == v and v == math.floor(v) and v >= 0 and v < 1000
end

local function room_row(r)
  if type(r) ~= "table" or type(r.name) ~= "string" or #r.name > 64
      or not r.name:match("^[%a_][%w_]*$") then
    return nil
  end
  local out = {name = r.name, coming_soon = r.coming_soon == true}
  for _, k in ipairs(M.ROOM_ROW_NUMBERS) do
    if not whole(r[k]) then return nil end
    out[k] = r[k]
  end
  -- KR1 rows carry stat dot counts: whole numbers only, else the row is refused.
  if r.stats ~= nil then
    if type(r.stats) ~= "table" or #r.stats > M.ROOM_STATS_MAX then return nil end
    local s = {}
    for i = 1, #r.stats do
      if not whole(r.stats[i]) then return nil end
      s[i] = r.stats[i]
    end
    out.stats = s
  end
  return out
end

-- Returns {hero_data, hero_names_config}; throws on anything else.
function M.room_map_data(fn, live)
  live = type(live) == "table" and live or {}
  local ref_h, ref = tonumber(live.ref_h), tonumber(live.REF_H)
  if not (ref_h and ref and ref ~= 0) then error("no label scale", 0) end
  local mods = room_stub_modules(type(live.locale) == "string" and live.locale or "en")
  local env = {
    require = function(name)
      local m = mods[name]
      if m == nil then error("map data require refused: " .. tostring(name), 0) end
      return m
    end,
    GGLabel = {static = {ref_h = ref_h}},
    REF_H = ref,
  }
  setfenv(fn, env)
  local ok, t = pcall(fn)
  if not ok then error("map data: " .. short(t), 0) end
  if type(t) ~= "table" or type(t.hero_data) ~= "table" then error("map data: no hero_data", 0) end
  local rows = {}
  for i, r in ipairs(t.hero_data) do
    if i > M.ROOM_ROWS_MAX then error("map data: too many heroes", 0) end
    rows[i] = room_row(r)
    if not rows[i] then error("map data: bad hero row " .. i, 0) end
  end
  if #rows == 0 then error("map data: no heroes", 0) end
  local config = type(t.hero_names_config) == "table"
    and plain_copy(t.hero_names_config, 1, {n = 0}) or {default = {}}
  return {hero_data = rows, hero_names_config = config}
end

local function room_live()
  local gg, i18n = rawget(_G, "GGLabel"), package.loaded["i18n"]
  local st = type(gg) == "table" and rawget(gg, "static") or nil
  return {ref_h = type(st) == "table" and st.ref_h or nil, REF_H = rawget(_G, "REF_H"),
    locale = type(i18n) == "table" and i18n.current_locale or nil}
end

-- get_info_ranged looks the bullet up in the live db, which lacks this
-- source's bullets; bound copies of info read it from the room's db instead.
local function bind_room_info(db, hero_basic)
  local own = type(hero_basic) == "table" and hero_basic.get_info_ranged
  if type(own) ~= "function" or type(db) ~= "table" or type(db.entities) ~= "table" then
    return 0
  end
  local function ranged(this)
    local a = this.ranged.attacks[1]
    local b = type(a) == "table" and rawget(db.entities, a.bullet)
    if type(b) ~= "table" or type(b.bullet) ~= "table" then return own(this) end
    return {
      type = rawget(_G, "STATS_TYPE_SOLDIER"),
      hp = this.health.hp,
      hp_max = this.health.hp_max,
      damage_min = b.bullet.damage_min,
      damage_max = b.bullet.damage_max,
      damage_type = b.bullet.damage_type,
      damage_icon = this.info.damage_icon,
      armor = this.health.armor,
      respawn = this.health.dead_lifetime,
    }
  end
  local n = 0
  pcall(function()
    for _, t in pairs(db.entities) do
      local info = type(t) == "table" and rawget(t, "info")
      if type(info) == "table" and rawget(info, "fn") == own then
        local copy = {}
        for k, v in pairs(info) do copy[k] = v end
        copy.fn = ranged
        t.info = copy
        n = n + 1
      end
    end
  end)
  return n
end
M._bind_room_info = bind_room_info   -- read by tests
M.bind_room_info = bind_room_info

-- A failed load is final for the session. Never throws.
function M.load_room()
  if not M.enabled or not live then return nil, "loader off" end
  if not M.ROOM_ATLAS then return nil, "no room for this source" end
  if room and room.failed then return nil, room.failed end
  if not home_game() and M.ROOM_HOST_GAMES[rawget(_G, "KR_GAME")] ~= true then
    return nil, "not in KR1"
  end
  if room then
    if room.released then
      local oka, aerr = pcall(load_atlas, M.ROOM_ATLAS, texture_size(), room.own, true)
      if oka then
        room.released = nil
      else
        level_error("hero room frames not reloaded", aerr)
      end
    end
    restore_own(room.own)
    -- A campaign switch swaps in a fresh msgs table; add_strings refills it.
    for _, set in ipairs(sets) do
      if set.spec.string_prefix then
        local oks, serr = pcall(add_strings, set.spec.string_prefix)
        if not oks then level_error("hero room strings not refilled", serr) end
      end
    end
    return room
  end
  if not live.I.db_atlas[M.ROOM_ATLAS.ref] then return nil, "map not loaded" end
  local r = {own = {frames = {}, pages = {}}}
  local ok, err = pcall(function()
    local why
    r.slot_template, why = data_table(M.ROOM_SLOT_TEMPLATE)
    if not r.slot_template then error("slot template: " .. tostring(why), 0) end
    local md_fn
    md_fn, why = data_fn(M.ROOM_MAP_DATA)
    if not md_fn then error("map data: " .. tostring(why), 0) end
    r.map_data = M.room_map_data(md_fn, room_live())
    r.db = run_pass(true)
    local oks, shared = pcall(live.scripts)
    bind_room_info(r.db, oks and type(shared) == "table" and shared.hero_basic or nil)
    for _, set in ipairs(sets) do
      if set.spec.string_prefix then add_strings(set.spec.string_prefix) end
    end
    load_atlas(M.ROOM_ATLAS, texture_size(), r.own, true)
  end)
  if not ok then
    room = {failed = short(err)}
    level_error("hero room page not loaded", err)
    return nil, room.failed
  end
  room = r
  log.info("XHERO room page loaded: %d heroes", #r.map_data.hero_data)
  return room
end

-- Frees the big room crops before a battle; load_room puts them back.
function M.release_room_atlas()
  local r = room
  if not (live and r and r.own and not r.failed) then return false end
  if r.released then return false end
  local own, db, images = r.own, live.I.db_atlas, live.I.db_images
  for k, nf in pairs(own.frames) do
    if db[k] == nf then db[k] = nil end
  end
  for k, rec in pairs(own.pages) do
    if images[k] == rec then images[k] = nil end
  end
  r.own, r.released = {frames = {}, pages = {}}, true
  return true
end

--------------------------------------------------------------------------------
-- The map shop's art
--------------------------------------------------------------------------------

-- The map shop UI reads Frontiers screen_map frames KR1 and Origins lack.
-- The ref is a frame all three maps have.
M.SHOP_MAP_REF = "levelSelect_closeBtn_0001"
M.SHOP_MAP_PILL = {"mapStarsContainerEmpty", "mapStarsContainerIcons_0002"}
M.SHOP_MAP_GAMES = {kr1 = true, kr3 = true}    -- Frontiers' own map has them
local map_shop = nil      -- {own}, or {failed = why}: once per session

-- All shared names: one the running game holds stays the game's. A failed
-- load is final for the session. Never throws.
function M.load_map_shop_art(host_game)
  if SRC then return false, "not the module" end
  if not M.enabled or not live then return false, "loader off" end
  if not shop.on() then return false, "not one kingdom" end
  local g = rawget(_G, "KR_GAME")
  if host_game ~= nil and host_game ~= g then return false, "not the running game" end
  pcall(shop.kro_art)
  if M.SHOP_MAP_GAMES[g] ~= true then return true end
  if map_shop and map_shop.failed then return false, map_shop.failed end
  if not live.I.db_atlas[M.SHOP_MAP_REF] then return false, "map not loaded" end
  if map_shop then
    restore_own(map_shop.own)
    return true
  end
  local lend = type(xgame.SHOP_LEND) == "table" and xgame.SHOP_LEND.screen_map
  local stems = {}
  for _, list in ipairs({type(lend) == "table" and lend or {}, M.SHOP_MAP_PILL}) do
    for _, s in ipairs(list) do stems[#stems + 1] = s end
  end
  local own = {frames = {}, pages = {}, shared = {}}
  local spec = {file = "screen_map", ref = M.SHOP_MAP_REF, tag = false, stems = stems,
    shared = stems}
  local ok, err = pcall(function()
    if #stems == #M.SHOP_MAP_PILL then error("no shop frames to lend", 0) end
    load_atlas(spec, texture_size(), own, true)
  end)
  if not ok then
    map_shop = {failed = short(err)}
    level_error("shop map frames not loaded", err)
    return false, map_shop.failed
  end
  map_shop = {own = own}
  local lent = {}
  for name, nf in pairs(own.frames) do
    if live.I.db_atlas[name] == nf then lent[#lent + 1] = name end
  end
  table.sort(lent)
  log.info("shop map frames loaded on %s: %s", tostring(g),
    #lent > 0 and table.concat(lent, ",") or "none lent")
  return true
end

--------------------------------------------------------------------------------
-- Another source game
--------------------------------------------------------------------------------

local function is_name(v)
  return type(v) == "string" and v ~= "" and not v:find("[^%w_]")
end

-- Returns nil or a reason. defs_taken: sound_defs ids earlier ports defined.
function check_port(p, hosts, ogg, defs_taken)
  if type(p) ~= "table" then return "bad port" end
  for _, k in ipairs({"templates", "anim_prefixes", "sounds", "string_prefixes"}) do
    if not is_list_of_names(p[k]) then return "bad port " .. k end
  end
  for _, f in ipairs({{"unused_deps"}, {"string_tags", "string_prefixes"},
      {"modifiers", "templates"}, {"template_tags", "templates"}, {"sound_tags", "sounds"},
      {"host_sounds", "sounds"}, {"sprite_tags"}, {"corpse_guards", "templates"}}) do
    local sub = p[f[1]]
    if sub ~= nil then
      if not is_list_of_names(sub) then return "bad port " .. f[1] end
      local own = f[2] and list_set(p[f[2]])
      for _, s in ipairs(sub) do
        if own and not own[s] then return "bad port " .. f[1] end
      end
    end
  end
  local tagged_ids = list_set(p.sound_tags or {})
  for _, id in ipairs(p.host_sounds or {}) do
    if tagged_ids[id] then return "bad port host_sounds" end
  end
  if p.sound_defs ~= nil then
    if type(p.sound_defs) ~= "table" or #p.sound_defs == 0 then return "bad port sound_defs" end
    local own, seen = list_set(p.sounds), {}
    for _, d in ipairs(p.sound_defs) do
      local ok = type(d) == "table" and is_name(d.id) and own[d.id] and not seen[d.id]
        and not (defs_taken and defs_taken[d.id])
        and type(d.files) == "table" and #d.files > 0 and is_name(d.source_group)
        and type(d.gain) == "number" and d.gain >= 0 and d.gain <= 1
        and type(d.loop) == "boolean"
      for _, f in ipairs(ok and d.files or {}) do
        if not sound_file_ok(f, ogg) then ok = false end
      end
      for k in pairs(ok and d or {}) do
        if k ~= "id" and k ~= "files" and k ~= "source_group" and k ~= "gain" and k ~= "loop" then
          ok = false
        end
      end
      if not ok then return "bad port sound_defs" end
      seen[d.id] = true
    end
  end
  if p.guards ~= nil then
    local own = list_set(p.templates)
    if type(p.guards) ~= "table" or #p.guards == 0 then return "bad port guards" end
    for _, k in ipairs(p.guards) do
      if type(k) ~= "table" or not own[k.template] or not M.GUARD_AT[k.at]
          or not M.GUARD[k.class] then
        return "bad port guards"
      end
      local i = k.index
      if M.GUARD_AT[k.at][2] then
        if type(i) ~= "number" or i % 1 ~= 0 or i < 1 or i > 16 then return "bad port guards" end
      elseif i ~= nil then
        return "bad port guards"
      end
    end
  end
  local m = p.menu
  if type(m) ~= "table" or not (is_name(m.type) and is_name(m.from_type) and is_name(m.tower)
      and is_name(m.base)) or type(m.from_level) ~= "number" or m.from_level % 1 ~= 0
      or m.from_level < 1 or m.from_level > 4 or not list_set(p.templates)[m.tower] then
    return "bad port menu"
  end
  for _, s in ipairs(p.template_tags or {}) do
    if s == m.tower then return "bad port template_tags" end   -- the wheel's and commands'
  end
  if m.hosts ~= nil then
    if type(m.hosts) ~= "table" or next(m.hosts) == nil or type(hosts) ~= "table" then
      return "bad port menu hosts"
    end
    for g, h in pairs(m.hosts) do
      if type(g) ~= "string" or not g:match("^kr%d$") or hosts[g] ~= true or type(h) ~= "table"
          or not (is_name(h.from_type) and is_name(h.base)) then
        return "bad port menu hosts"
      end
      for k in pairs(h) do
        if k ~= "from_type" and k ~= "base" then return "bad port menu hosts" end
      end
    end
  end
  if type(p.atlases) ~= "table" or #p.atlases == 0 then return "bad port atlases" end
  local tagged, tag_stems = {}, {}
  for _, a in ipairs(p.atlases) do
    if type(a) ~= "table" or not is_name(a.file) or not is_name(a.ref)
        or (a.ref_kro ~= nil and not is_name(a.ref_kro)) or type(a.tag) ~= "boolean"
        or not is_list_of_names(a.stems) then
      return "bad port atlas"
    end
    if a.tag then
      for _, s in ipairs(a.stems) do
        tagged[s] = true
        tag_stems[#tag_stems + 1] = s
      end
    end
    if a.shared ~= nil then
      if a.tag or not is_list_of_names(a.shared) then return "bad port atlas shared" end
      for _, s in ipairs(a.shared) do
        if not matches_any(s, a.stems) then return "bad port atlas shared" end
      end
    end
  end
  if p.frame_tags ~= nil then
    if not is_list_of_names(p.frame_tags) then return "bad port frame_tags" end
    for _, s in ipairs(p.frame_tags) do
      if not tagged[s] then return "bad port frame_tags" end
    end
  end
  if p.anim_tags ~= nil then
    if not is_list_of_names(p.anim_tags) then return "bad port anim_tags" end
    for _, a in ipairs(p.anim_tags) do
      local met = false
      for _, s in ipairs(tag_stems) do
        if starts_with(a .. "_", s) or starts_with(s, a .. "_") then met = true end
      end
      if not met then return "bad port anim_tags" end
    end
  end
  local pf = p.polymorph_flyers
  if pf ~= nil then
    local own = list_set(p.templates)
    if type(pf) ~= "table" or not own[pf.mod] or not own[pf.sheep] then
      return "bad port polymorph_flyers"
    end
    for k in pairs(pf) do
      if k ~= "mod" and k ~= "sheep" then return "bad port polymorph_flyers" end
    end
  end
  return nil
end

-- Paths allow no "." but the ".lua" suffix and no empty segment; the reader's
-- allowlist still gates every read. Returns nil or a reason.
local function check_source(src)
  if type(src) ~= "table" then return "bad source" end
  local name = source_name(src.TAG)
  if not name then return "bad tag" end
  if REG.taken[name] or REG.taken[src.TAG] then return "source in use" end
  if type(src.GAME) ~= "string" or not src.GAME:match("^kr%d$") then return "bad game" end
  if not M.READERS[src.READER or name] then return "bad reader" end
  local function segments(p)
    return not ("/" .. p .. "/"):find("//", 1, true)
  end
  if type(src.ASSETS) ~= "string" or not src.ASSETS:match("^[%w_][%w_/%-]*$")
    or not segments(src.ASSETS) then
    return "bad assets"
  end
  local function lua_file(f)
    return type(f) == "string" and f:match("^[%w_][%w_/%-]*%.lua$") ~= nil
      and segments(f:sub(1, -5))
  end
  local chunks = src.CHUNKS
  if type(chunks) ~= "table" or #chunks ~= #M.CHUNK_KEYS then return "bad chunks" end
  for i, key in ipairs(M.CHUNK_KEYS) do
    local c = chunks[i]
    if type(c) ~= "table" or c.key ~= key or not lua_file(c.file) then return "bad chunks" end
  end
  if not lua_file(src.ANIMATIONS_FILE) then return "bad animations file" end
  if src.SOUNDS_FILE ~= nil and not lua_file(src.SOUNDS_FILE) then return "bad sounds file" end
  if src.UPGRADES_FILE ~= nil and not lua_file(src.UPGRADES_FILE) then
    return "bad upgrades file"
  end
  if type(src.HOSTS) ~= "table" or next(src.HOSTS) == nil then return "bad hosts" end
  for g, v in pairs(src.HOSTS) do
    if type(g) ~= "string" or not g:match("^kr%d$") or g == src.GAME or v ~= true then
      return "bad hosts"
    end
  end
  local ports = src.TOWER_PORTS
  if ports == nil then
    if src.MENUS_FILE ~= nil then return "bad menus file" end
    return nil
  end
  if not lua_file(src.MENUS_FILE) then return "bad menus file" end
  if type(ports) ~= "table" or #ports == 0 then return "bad ports" end
  -- The source's own ogg rule, not this chunk's.
  local ogg = require("mod.content.xgame")[M.READERS[src.READER or name].OGG_NAMES]
  local taken = {}
  -- A bad port is left out alone; none left: refused.
  local good, offs, first, towers = {}, {}, nil, {}
  for i, p in ipairs(ports) do
    local bad = i > M.MAX_PORTS and "too many ports" or type(p) == "string" and p
      or check_port(p, src.HOSTS, ogg, taken)
    if not bad and towers[p.menu.tower] then bad = "duplicate tower" end
    if bad then
      first = first or bad
      local pn = type(src.PORT_NAMES) == "table" and src.PORT_NAMES[i]
      offs[#offs + 1] = {name = is_name(pn) and pn or "#" .. i, reason = bad}
    else
      good[#good + 1] = p
      towers[p.menu.tower] = true
      for _, d in ipairs(p.sound_defs or {}) do taken[d.id] = true end
    end
  end
  if #good == 0 then return first end
  src.TOWER_PORTS, src.PORTS_OFF = good, offs
  return nil
end

-- Port tables are copied raw (no metamethod runs), bounded in depth and size.
M.MAX_PORT_DEPTH = 4
-- Real specs hold at most ~114 values per port and ~600 per game.
M.MAX_PORT_ITEMS = 256
M.MAX_SOURCE_ITEMS = 2048
local function plain_port(t, depth, budget)
  if depth > M.MAX_PORT_DEPTH then error("port too deep", 0) end
  local out = {}
  for k, v in next, t do
    budget.n = budget.n + 1
    if budget.n > M.MAX_PORT_ITEMS then error("port too big", 0) end
    local vt = type(v)
    if vt == "table" then
      out[k] = plain_port(v, depth + 1, budget)
    elseif vt == "string" or vt == "number" or vt == "boolean" then
      out[k] = v
    end
  end
  return out
end

-- Read raw so no metamethod of src runs; the check and the build see this copy.
local function copy_source(src)
  if type(src) ~= "table" then return src end
  local c = {}
  for _, k in ipairs({"TAG", "GAME", "READER", "ASSETS", "ANIMATIONS_FILE", "SOUNDS_FILE",
      "MENUS_FILE", "UPGRADES_FILE"}) do
    c[k] = rawget(src, k)
  end
  local ports = rawget(src, "TOWER_PORTS")
  c.TOWER_PORTS = ports
  if type(ports) == "table" then
    c.TOWER_PORTS, c.PORT_NAMES = {}, {}
    -- A port over budget becomes a reason string that check_source leaves out.
    local total = 0
    for i = 1, M.MAX_PORTS + 1 do
      local p = rawget(ports, i)
      if p == nil then break end
      local okp, cp = false, "bad port"
      if type(p) == "table" then
        local budget = {n = 0}
        okp, cp = pcall(plain_port, p, 1, budget)
        if okp and total + budget.n > M.MAX_SOURCE_ITEMS then okp, cp = false, "ports too big" end
        if okp then total = total + budget.n end
        local m = rawget(p, "menu")
        local tower = type(m) == "table" and rawget(m, "tower")
        if is_name(tower) then c.PORT_NAMES[i] = tower end
      end
      c.TOWER_PORTS[i] = okp and cp
        or (cp == "port too big" or cp == "port too deep" or cp == "ports too big") and cp
        or "bad port"
    end
  end
  local chunks = rawget(src, "CHUNKS")
  c.CHUNKS = chunks
  if type(chunks) == "table" then
    c.CHUNKS = {}
    for i = 1, #M.CHUNK_KEYS + 1 do
      local e = rawget(chunks, i)
      if e == nil then break end
      c.CHUNKS[i] = type(e) == "table" and {key = rawget(e, "key"), file = rawget(e, "file")} or e
    end
  end
  local hosts = rawget(src, "HOSTS")
  c.HOSTS = hosts
  if type(hosts) == "table" then
    c.HOSTS = {}
    local n = 0
    for g, v in next, hosts do
      n = n + 1
      if n > 10 then c.HOSTS = false break end
      c.HOSTS[g] = v
    end
  end
  return c
end

-- Not yet installed; nil and a reason when src is bad. Never throws.
function M.new(src)
  local okc, copy = pcall(copy_source, src)
  local bad = not okc and "bad source" or check_source(copy)
  if bad then
    log.info("loader not made: %s", bad)
    return nil, bad
  end
  local ok, inst = pcall(SELF, copy, REG)
  if not ok or type(inst) ~= "table" then
    local why = short(ok and "no module" or inst)
    log.info("loader not made: %s", why)
    return nil, why
  end
  REG.list[#REG.list + 1] = inst
  return inst
end

-- The module first, then instances in the order made. A new list each call.
function M.instances()
  local out = {}
  for i, inst in ipairs(REG.list) do out[i] = inst end
  return out
end

return M
