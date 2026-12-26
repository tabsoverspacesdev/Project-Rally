-- Origins heroes abroad, part B: Origins (kr3) heroes 9-16 of the Origins
-- hero room as content sets for KR1 and Frontiers hosts. Same shape as
-- xgame_kro_heroes_a.lua (heroes 1-8; its header lists the optional fields).
-- xgame_kro_heroes.lua merges both.
--
-- Every template is in the hero's closure (template fields, the scripts they
-- name, names a script builds, e.g. Durax's
-- "fx_durax_ultimate_fang_" .. n); a parent whose fields the
-- child overrides is left out (bolt_elves, rabbit_kamihare, soldier_xin_shadow
-- for Lilith's angel, the veznan demon hit fx for Wilbur's missile hit).
-- No template, anim key or sound id below exists in KR1 or KRF; Phoenix's burn
-- is Vez'nan's mod_veznan_demon_fire (KR1 has fire_* anim keys and frames:
-- tagged, as part A does). Generic ids (MeleeSword, BombExplosionSound,
-- RocketLaunchSound) are the host's. GUI frames are tagged kro__.
-- Nothing here sends or reads a packet. Every name is a literal.
local M = {}

M.PART = "b"
M.FIRST, M.LAST = 9, 16       -- map_data hero_data indices this part holds
M.GAME = "kr3"
M.TAG = "kro__"
M.HOSTS = {kr1 = true, kr2 = true}

local GO_REF = "archer_tower_0001"
local GUI_REF = "info_portraits_towers_0001"
local ICON_REF = "main_icons_0001"

M.SETS = {
  -- Xin. Daring strike (timed_attacks[1]) stuns with
  -- mod_xin_stun; its shadows are soldier_xin_shadow. The drink and inspire decals are go_decals frames.
  {
    name = "kro_xin",
    game = "kr3",
    hosts = M.HOSTS,
    templates = {"hero_xin", "hero_xin_ultimate", "soldier_xin_shadow", "soldier_xin_ultimate",
      "mod_xin_stun", "mod_xin_inspire", "mod_xin_mind_over_body", "fx_xin_panda_style_smoke",
      "fx_xin_smoke_teleport_out", "fx_xin_smoke_teleport_hit", "fx_xin_smoke_teleport_hit_out",
      "fx_xin_smoke_teleport_in", "decal_xin_drink_circle", "decal_xin_inspire"},
    anim_prefixes = {"hero_xin_", "xin_shadow_", "fx_xin_", "mod_xin_inspire"},
    atlases = {
      {file = "go_hero_xin", ref = GO_REF, tag = false, stems = {"xin_hero_"}},
      {file = "go_decals", ref = GO_REF, tag = false, stems = {"xin_hero_"}},
      {file = "gui_portraits", ref = GUI_REF, tag = true,
        stems = {"hero_portraits_0008", "info_portraits_heroes_0008"}},
      {file = "gui_common", ref = ICON_REF, tag = true,
        stems = {"power_button_icons_0008", "pointer_hero_power_0008"}},
    },
    sounds = {"ElvesHeroXinAfterTeleportIn", "ElvesHeroXinAfterTeleportOut",
      "ElvesHeroXinDaringStrikeHit", "ElvesHeroXinDeath", "ElvesHeroXinInspire",
      "ElvesHeroXinMindOverBody", "ElvesHeroXinPandaStyle", "ElvesHeroXinPandamonium",
      "ElvesHeroXinPandamoniumHit", "ElvesHeroXinPoleHit", "ElvesHeroXinTaunt",
      "ElvesHeroXinTauntIntro", "ElvesHeroXinTauntSelect"},
    string_prefix = "HERO_ELVES_PANDA_",
    guards = {{template = "hero_xin", at = "timed_attacks", index = 1, class = "stop"}},
  },
  -- Phoenix. Ring of fire (mod_phoenix_flaming_path, a tower mod) burns with
  -- Vez'nan's mod_veznan_demon_fire (sprite prefix "fire", Origins go_towers
  -- fire_*): shared and tagged as part A's kro_veznan.
  -- The egg is aura_phoenix_egg, purification spawns
  -- missile_phoenix_small. decal_phoenix_ultimate's parent
  -- decal_rock_crater is overridden (name phoenix_hero_egg_decal).
  {
    name = "kro_phoenix",
    game = "kr3",
    hosts = M.HOSTS,
    templates = {"hero_phoenix", "hero_phoenix_ultimate", "ray_phoenix", "fx_ray_phoenix_hit",
      "aura_ray_phoenix", "missile_phoenix", "missile_phoenix_small", "ps_missile_phoenix",
      "ps_missile_phoenix_small", "mod_phoenix_flaming_path", "decal_phoenix_flaming_path_pulse",
      "fx_flaming_path_start", "fx_flaming_path_end", "fx_phoenix_inmolation",
      "fx_phoenix_explosion", "decal_phoenix_ultimate", "aura_phoenix_egg", "mod_phoenix_egg",
      "aura_phoenix_purification", "mod_phoenix_purification"},
    shared_templates = {"mod_veznan_demon_fire"},
    anim_prefixes = {"hero_phoenix_", "phoenix_ultimate_", "ray_phoenix", "fx_ray_phoenix_hit",
      "ps_missile_phoenix", "fx_flaming_path_", "decal_flaming_path_fire"},
    sprite_tags = {"fire"},
    anim_tags = {"fire_small", "fire_big", "fire_boss_type1"},
    atlases = {
      {file = "go_hero_phoenix", ref = GO_REF, tag = false, stems = {"phoenix_hero_"}},
      {file = "go_towers", ref = GO_REF, tag = true,
        stems = {"fire_small_", "fire_big_", "fire_boss_type1_"},
        tag_shared = {"fire_small_", "fire_big_", "fire_boss_type1_"}},
      {file = "gui_portraits", ref = GUI_REF, tag = true,
        stems = {"hero_portraits_0011", "info_portraits_heroes_0011"}},
      {file = "gui_common", ref = ICON_REF, tag = true,
        stems = {"power_button_icons_0011", "pointer_hero_power_0011"}},
    },
    sounds = {"ElvesHeroPhoenixAttack", "ElvesHeroPhoenixBlazingOffspringHit",
      "ElvesHeroPhoenixBlazingOffspringShoot", "ElvesHeroPhoenixDeath",
      "ElvesHeroPhoenixFireEggActivate", "ElvesHeroPhoenixFireEggDrop",
      "ElvesHeroPhoenixFireEggExplosion", "ElvesHeroPhoenixImmolation",
      "ElvesHeroPhoenixRingOfFireExplode", "ElvesHeroPhoenixRingOfFireSpawn",
      "ElvesHeroPhoenixTaunt", "ElvesHeroPhoenixTauntIntro", "ElvesHeroPhoenixTauntSelect"},
    string_prefix = "HERO_ELVES_PHOENIX_",
  },
  -- Durax. Crystallites makes hero_durax_clone (a hero, timed_attacks[2]);
  -- the ultimate's fangs are built names. Its stun checks F_STUN bans
  -- inline: no guard.
  {
    name = "kro_durax",
    game = "kr3",
    hosts = M.HOSTS,
    templates = {"hero_durax", "hero_durax_ultimate", "hero_durax_clone", "ps_durax_transfer",
      "ps_durax_clone_transfer", "spear_durax", "spear_durax_clone", "fx_shardseed_hit",
      "ray_durax", "fx_ray_durax_hit", "decal_durax", "mod_durax_slow", "mod_durax_stun",
      "fx_durax_ultimate_fang_1", "fx_durax_ultimate_fang_2", "fx_durax_ultimate_fang_extra_1",
      "fx_durax_ultimate_fang_extra_2"},
    anim_prefixes = {"durax_hero_", "aura_durax", "ray_durax", "fx_ray_durax_hit",
      "fx_shardseed_hit", "ps_durax_transfer", "fx_durax_ultimate_fang_"},
    atlases = {
      {file = "go_hero_durax", ref = GO_REF, tag = false, stems = {"durax_hero_"}},
      {file = "gui_portraits", ref = GUI_REF, tag = true,
        stems = {"hero_portraits_0012", "info_portraits_heroes_0012"}},
      {file = "gui_common", ref = ICON_REF, tag = true,
        stems = {"power_button_icons_0012", "pointer_hero_power_0012"}},
    },
    sounds = {"ElvesHeroDuraxArmblade", "ElvesHeroDuraxCrystallites", "ElvesHeroDuraxDeath",
      "ElvesHeroDuraxLethalPrismShoot", "ElvesHeroDuraxShardSpearHit",
      "ElvesHeroDuraxShardSpearThrow", "ElvesHeroDuraxTaunt", "ElvesHeroDuraxTauntIntro",
      "ElvesHeroDuraxTauntSelect", "ElvesHeroDuraxUltimate", "ElvesHeroDuraxWalkLoop"},
    string_prefix = "HERO_ELVES_DURAX_",
  },
  -- Lynn. Charm of misfortune is mod_lynn_curse on her melee
  -- (set in level_up); despair slows, weakening lowers armor, fate
  -- sealed (mod_lynn_ultimate) explodes: no stun, kill or move.
  {
    name = "kro_lynn",
    game = "kr3",
    hosts = M.HOSTS,
    templates = {"hero_lynn", "hero_lynn_ultimate", "mod_lynn_curse", "mod_lynn_despair",
      "mod_lynn_weakening", "mod_lynn_ultimate", "fx_lynn_explosion"},
    anim_prefixes = {"hero_lynn_", "mod_lynn_", "fx_lynn_explosion"},
    atlases = {
      {file = "go_hero_lynn", ref = GO_REF, tag = false, stems = {"lynn_hero_", "lynn_explosion"}},
      {file = "gui_portraits", ref = GUI_REF, tag = true,
        stems = {"hero_portraits_0014", "info_portraits_heroes_0014"}},
      {file = "gui_common", ref = ICON_REF, tag = true,
        stems = {"power_button_icons_0013", "pointer_hero_power_0013"}},
    },
    sounds = {"ElvesHeroLynnCurseDespair", "ElvesHeroLynnDeath", "ElvesHeroLynnFateSealed",
      "ElvesHeroLynnHexfury", "ElvesHeroLynnTaunt", "ElvesHeroLynnTauntIntro",
      "ElvesHeroLynnTauntSelect", "ElvesHeroLynnWeakening"},
    string_prefix = "HERO_ELVES_LYNN_",
  },
  -- Bruce. King's roar (timed_attacks[1], F_STUN) stuns;
  -- the ultimate's lions (lion_bruce, custom_attack F_STUN) stun too, from a
  -- spot GUARD_AT has no row for. aura_bruce_hps is made in insert.
  -- mod_bruce_sharp_claws' parent mod_blood_elves is overridden.
  {
    name = "kro_bruce",
    game = "kr3",
    hosts = M.HOSTS,
    templates = {"hero_bruce", "hero_bruce_ultimate", "lion_bruce", "mod_lion_bruce_stun",
      "mod_lion_bruce_damage", "mod_bruce_sharp_claws", "mod_bruce_kings_roar",
      "aura_bruce_hps"},
    anim_prefixes = {"hero_bruce_", "bruce_ultimate_", "mod_bruce_kings_roar_loop"},
    atlases = {
      {file = "go_hero_bruce", ref = GO_REF, tag = false, stems = {"bruce_hero_"}},
      {file = "gui_portraits", ref = GUI_REF, tag = true,
        stems = {"hero_portraits_0015", "info_portraits_heroes_0015"}},
      {file = "gui_common", ref = ICON_REF, tag = true,
        stems = {"power_button_icons_0014", "pointer_hero_power_0014"}},
    },
    sounds = {"ElvesHeroBruceDeath", "ElvesHeroBruceGriveousBites",
      "ElvesHeroBruceGuardianLionsCast", "ElvesHeroBruceGuardianLionsLoop",
      "ElvesHeroBruceGuardianLionsLoopEnd", "ElvesHeroBruceGuardianLionsLoopStart",
      "ElvesHeroBruceKingsRoar", "ElvesHeroBruceTaunt", "ElvesHeroBruceTauntIntro",
      "ElvesHeroBruceTauntSelect"},
    string_prefix = "HERO_ELVES_BRUCE_",
    guards = {{template = "hero_bruce", at = "timed_attacks", index = 1, class = "stop"}},
  },
  -- Lilith. Soul eater (melee[4], F_INSTAKILL) kills. Her
  -- angels override soldier_xin_shadow's sprite and sounds; their stun
  -- checks F_STUN bans inline. The meteor slows with Eridan's
  -- mod_hero_elves_archer_slow: shared. Her go_hero_lilith holds
  -- arivan_hero_fire_explosion_* (14), the same names part A's kro_arivan
  -- loads from go_hero_arivan: shared both ways. The soul eater aura's
  -- excluded_templates is unused_deps.
  {
    name = "kro_lilith",
    game = "kr3",
    hosts = M.HOSTS,
    templates = {"hero_lilith", "hero_lilith_ultimate", "soldier_lilith_angel",
      "mod_lilith_angel_stun", "meteor_lilith", "decal_meteor_lilith_explosion",
      "fx_meteor_lilith_explosion", "bullet_lilith", "fx_lilith_ranged_hit",
      "ps_bullet_lilith_trail", "decal_lilith_reapers_harvest", "aura_lilith_infernal_wheel",
      "mod_lilith_infernal_wheel", "aura_lilith_soul_eater", "mod_lilith_soul_eater_track",
      "mod_lilith_soul_eater_damage_factor", "decal_lilith_soul_eater_ball",
      "fx_lilith_soul_eater_ball_hit"},
    shared_templates = {"mod_hero_elves_archer_slow"},
    unused_deps = {"enemy_hyena"},
    anim_prefixes = {"hero_lilith_", "fx_lilith_ranged_hit", "lilith_infernal_base_",
      "lilith_reapers_harvest_", "lilith_soul_eater_", "lilith_ultimate_"},
    atlases = {
      {file = "go_hero_lilith", ref = GO_REF, tag = false,
        stems = {"fallen_angel_hero_", "arivan_hero_fire_explosion"},
        shared = {"arivan_hero_fire_explosion"}},
      {file = "go_decals", ref = GO_REF, tag = false, stems = {"stage4_fire_decal_0002"}},
      {file = "gui_portraits", ref = GUI_REF, tag = true,
        stems = {"hero_portraits_0016", "info_portraits_heroes_0016"}},
      {file = "gui_common", ref = ICON_REF, tag = true,
        stems = {"power_button_icons_0015", "pointer_hero_power_0015"}},
    },
    sounds = {"ElvesHeroLilithAngelsCast", "ElvesHeroLilithAngelsHit", "ElvesHeroLilithDeath",
      "ElvesHeroLilithInfernalWheel", "ElvesHeroLilithMeteorsHit", "ElvesHeroLilithRangeShoot",
      "ElvesHeroLilithReapersHarvest", "ElvesHeroLilithResurrection", "ElvesHeroLilithSoulEater",
      "ElvesHeroLilithTaunt", "ElvesHeroLilithTauntIntro", "ElvesHeroLilithTauntSelect"},
    string_prefix = "HERO_ELVES_FALLEN_ANGEL_",
    guards = {{template = "hero_lilith", at = "melee", index = 4, class = "kill"}},
  },
  -- Wilbur. Layered body (render prefix "hero_wilbur_layer" .. i; anim keys
  -- hero_wilbur_layerX_*): the loader expands layerX as for part A's kro_rag.
  -- Bombs are bomb_wilbur (parent rabbit_kamihare, sprite, aura and hit fx
  -- overridden). The missile's hit fx inherit the Vez'nan demon fireball hit
  -- sprite: its anim keys and Origins go_towers frames, shared with part A's
  -- kro_veznan. The box drops decal_rock_crater (Origins go_towers
  -- artillery_thrower_explosion_decal, the druid and entwood ports' too): shared.
  {
    name = "kro_wilbur",
    game = "kr3",
    hosts = M.HOSTS,
    templates = {"hero_wilbur", "hero_wilbur_ultimate", "drone_wilbur", "aura_bobbing_wilbur",
      "shot_wilbur", "fx_shot_wilbur_hit", "fx_shot_wilbur_flash", "missile_wilbur",
      "ps_missile_wilbur", "fx_missile_wilbur_hit", "fx_missile_wilbur_hit_air",
      "aura_smoke_wilbur", "mod_slow_wilbur", "box_wilbur", "aura_box_wilbur",
      "fx_box_wilbur_smoke_a", "fx_box_wilbur_smoke_b", "bomb_wilbur", "aura_bomb_wilbur"},
    shared_templates = {"decal_rock_crater"},
    -- The two hit fx's parents. Their names are only the inherited
    -- sprite names and anim keys, never spawned.
    unused_deps = {"fx_fireball_veznan_demon_hit", "fx_fireball_veznan_demon_hit_air"},
    anim_prefixes = {"hero_wilbur_", "wilbur_drone_", "fx_shot_wilbur_", "missile_wilbur_flying",
      "fx_fireball_veznan_demon_hit", "fx_wilbur_smoke_start", "decal_wilbur_smoke",
      "box_wilbur_open", "fx_box_wilbur_smoke_", "bomb_wilbur_"},
    atlases = {
      {file = "go_hero_wilbur", ref = GO_REF, tag = false,
        stems = {"hero_wilburg_", "decal_wilbur_shadow"}},
      {file = "go_towers", ref = GO_REF, tag = false,
        stems = {"veznan_hero_demon_proyHit", "artillery_thrower_explosion_decal"},
        shared = {"veznan_hero_demon_proyHit", "artillery_thrower_explosion_decal"}},
      {file = "gui_portraits", ref = GUI_REF, tag = true,
        stems = {"hero_portraits_0017", "info_portraits_heroes_0017"}},
      {file = "gui_common", ref = ICON_REF, tag = true,
        stems = {"power_button_icons_0016", "pointer_hero_power_0016"}},
    },
    sounds = {"ElvesHeroGyroAttack", "ElvesHeroGyroBombsMarch", "ElvesHeroGyroBoombBox",
      "ElvesHeroGyroBoombBoxTouchdown", "ElvesHeroGyroDeath", "ElvesHeroGyroDronesAttack",
      "ElvesHeroGyroDronesSpawn", "ElvesHeroGyroSmokeLaunch", "ElvesHeroGyroTaunt",
      "ElvesHeroGyroTauntIntro", "ElvesHeroGyroTauntSelect"},
    string_prefix = "HERO_ELVES_GYRO_",
  },
  -- Faustus. Teleport rune (ranged[3] and its aura,
  -- F_TELEPORT) moves enemies. bolt_faustus overrides bolt_elves' sprite,
  -- hit fx and sound; its inherited pop_mage_el_empowerment
  -- {pop_crit_mages} never fires (upgrades_disabled):
  -- unused_deps. Enervation bans F_SPELLCASTER, which KR1 doesn't have.
  {
    name = "kro_faustus",
    game = "kr3",
    hosts = M.HOSTS,
    templates = {"hero_faustus", "hero_faustus_ultimate", "decal_minidragon_faustus",
      "aura_minidragon_faustus", "mod_minidragon_faustus", "ps_minidragon_faustus_fire",
      "bolt_faustus", "fx_bolt_faustus_hit", "ps_bolt_faustus", "fx_faustus_start_attack",
      "bolt_lance_faustus", "fx_bolt_lance_faustus_hit", "ps_bolt_lance_faustus",
      "fx_faustus_start_lance", "aura_teleport_faustus", "mod_teleport_faustus",
      "fx_teleport_faustus", "fx_faustus_start_teleport", "aura_enervation_faustus",
      "mod_enervation_faustus", "fx_faustus_start_enervation", "bullet_liquid_fire_faustus",
      "ps_bullet_liquid_fire_faustus", "fx_bullet_liquid_fire_faustus_hit",
      "aura_liquid_fire_flame_faustus", "mod_liquid_fire_faustus", "fx_faustus_start_liquid_fire"},
    unused_deps = {"pop_crit_mages"},
    anim_prefixes = {"hero_faustus_", "fx_faustus_", "minidragon_faustus_", "bolt_faustus_",
      "bolt_lance_faustus_", "fx_bolt_lance_faustus_hit_", "aura_teleport_faustus",
      "fx_teleport_faustus", "mod_enervation_faustus_", "bullet_liquid_fire_faustus_particle",
      "fx_bullet_liquid_fire_faustus_hit", "aura_liquid_fire_flame_faustus",
      "mod_liquid_fire_faustus_"},
    atlases = {
      {file = "go_hero_faustus", ref = GO_REF, tag = false, stems = {"faustus_hero_"}},
      {file = "go_towers", ref = GO_REF, tag = false, stems = {"faustus_hero_"}},
      {file = "go_decals", ref = GO_REF, tag = false, stems = {"faustus_hero_teleportDecal"}},
      {file = "gui_portraits", ref = GUI_REF, tag = true,
        stems = {"hero_portraits_0009", "info_portraits_heroes_0009"}},
      {file = "gui_common", ref = ICON_REF, tag = true,
        stems = {"power_button_icons_0009", "pointer_hero_power_0009"}},
    },
    sounds = {"ElvesHeroFaustusAttack", "ElvesHeroFaustusDeath", "ElvesHeroFaustusEnervation",
      "ElvesHeroFaustusFire", "ElvesHeroFaustusFireLoop", "ElvesHeroFaustusRayKill",
      "ElvesHeroFaustusTaunt", "ElvesHeroFaustusTauntIntro", "ElvesHeroFaustusTauntSelect",
      "ElvesHeroFaustusTeleport", "ElvesHeroFaustusUltimate"},
    string_prefix = "HERO_ELVES_FAUSTUS_",
    guards = {{template = "hero_faustus", at = "ranged", index = 3, class = "move"},
      {template = "aura_teleport_faustus", at = "aura", class = "move"}},
  },
}

-- Roster rows, part A's shape. index / portrait / icon / available_level:
-- map_data hero_data; name and desc: Origins en HERO_ELVES_<KEY>_NAME /
-- _CLASS. hud_frame: the tagged info.hero_portrait (hero_portraits_00NN).
M.ROSTER = {
  {id = "hero_xin", index = 9, name = "Xin", desc = "Panda Monk", portrait = 8, icon = 8,
    available_level = 15, game = "kr3", set = "kro_xin", hosts = M.HOSTS,
    hud_frame = "kro__hero_portraits_0008"},
  {id = "hero_phoenix", index = 10, name = "Phoenix", desc = "Eternal Bird", portrait = 11,
    icon = 11, available_level = 15, game = "kr3", set = "kro_phoenix", hosts = M.HOSTS,
    hud_frame = "kro__hero_portraits_0011"},
  {id = "hero_durax", index = 11, name = "Durax", desc = "Elemental", portrait = 12, icon = 12,
    available_level = 15, game = "kr3", set = "kro_durax", hosts = M.HOSTS,
    hud_frame = "kro__hero_portraits_0012"},
  {id = "hero_lynn", index = 12, name = "Lynn", desc = "Hexblade", portrait = 13, icon = 13,
    available_level = 15, game = "kr3", set = "kro_lynn", hosts = M.HOSTS,
    hud_frame = "kro__hero_portraits_0014"},
  {id = "hero_bruce", index = 13, name = "Bruce", desc = "Werelion", portrait = 14, icon = 14,
    available_level = 15, game = "kr3", set = "kro_bruce", hosts = M.HOSTS,
    hud_frame = "kro__hero_portraits_0015"},
  {id = "hero_lilith", index = 14, name = "Lilith", desc = "Fallen Angel", portrait = 15,
    icon = 15, available_level = 15, game = "kr3", set = "kro_lilith", hosts = M.HOSTS,
    hud_frame = "kro__hero_portraits_0016"},
  {id = "hero_wilbur", index = 15, name = "Wilbur", desc = "Inventor", portrait = 16, icon = 16,
    available_level = 15, game = "kr3", set = "kro_wilbur", hosts = M.HOSTS,
    hud_frame = "kro__hero_portraits_0017"},
  {id = "hero_faustus", index = 16, name = "Faustus", desc = "Dragon Mage", portrait = 9,
    icon = 9, available_level = 15, game = "kr3", set = "kro_faustus", hosts = M.HOSTS,
    hud_frame = "kro__hero_portraits_0009"},
}

-- Hero spell (ultimate, power 3) per set, part A's shape (see its ULTS
-- note). icon: info.ultimate_icon; pointer_style: info.ultimate_pointer_style
-- or "point" when unset; cooldown: the controller's (no part B level_up
-- writes it; only Reg'son's does).
M.ULTS = {
  kro_xin = {hero = "hero_xin", controller = "hero_xin_ultimate",
    key = "PANDAMONIUM", icon = "kro__power_button_icons_0008",
    pointer = "kro__pointer_hero_power_0008", pointer_style = "area", cooldown = 30},
  kro_phoenix = {hero = "hero_phoenix", controller = "hero_phoenix_ultimate",
    key = "EMBER", icon = "kro__power_button_icons_0011",
    pointer = "kro__pointer_hero_power_0011", pointer_style = "point", cooldown = 18},
  kro_durax = {hero = "hero_durax", controller = "hero_durax_ultimate",
    key = "CRYSTAL_PRISON", icon = "kro__power_button_icons_0012",
    pointer = "kro__pointer_hero_power_0012", pointer_style = "point", cooldown = 45},
  kro_lynn = {hero = "hero_lynn", controller = "hero_lynn_ultimate",
    key = "FATE_SEALED", icon = "kro__power_button_icons_0013",
    pointer = "kro__pointer_hero_power_0013", pointer_style = "point", cooldown = 30},
  kro_bruce = {hero = "hero_bruce", controller = "hero_bruce_ultimate",
    key = "GUARDIAN_LIONS", icon = "kro__power_button_icons_0014",
    pointer = "kro__pointer_hero_power_0014", pointer_style = "point", cooldown = 45},
  kro_lilith = {hero = "hero_lilith", controller = "hero_lilith_ultimate",
    key = "HEAVENLY_CHAOS", icon = "kro__power_button_icons_0015",
    pointer = "kro__pointer_hero_power_0015", pointer_style = "area", cooldown = 50},
  kro_wilbur = {hero = "hero_wilbur", controller = "hero_wilbur_ultimate",
    key = "DRONES", icon = "kro__power_button_icons_0016",
    pointer = "kro__pointer_hero_power_0016", pointer_style = "point", cooldown = 40},
  kro_faustus = {hero = "hero_faustus", controller = "hero_faustus_ultimate",
    key = "DRAGON_RAGE", icon = "kro__power_button_icons_0009",
    pointer = "kro__pointer_hero_power_0009", pointer_style = "area", cooldown = 40},
}

-- Co-op sync notes per set, as part A's M.SYNC.
M.SYNC = {
  kro_xin = "shadows soldier_xin_shadow (GSC:5505) + ult soldier_xin_ultimate: host spawns;"
    .. " daring strike / ult stuns by host finders",
  kro_phoenix = "inmolate selfdestruct; egg respawn at custom_spawn_pos or exit 1;"
    .. " flaming path is a tower mod (TOWER_MODIFIERS keyed by running game)",
  kro_durax = "crystallites spawns hero_durax_clone (a hero; clone keys exist for KRO only);"
    .. " ult is map-bound (command_exec ULT.POINT_ONLY)",
  kro_lynn = "curses and despair by host finders; ult needs an enemy at the point",
  kro_bruce = "aura_bruce_hps self heal; ult lions lion_bruce are host spawns",
  kro_lilith = "revive roll inline in update (HERO_REVIVE); ult angels + meteors host spawns",
  kro_wilbur = "drones, bombs and box are host spawns; smoke slow host-only",
  kro_faustus = "teleport rune moves enemies; liquid fire visual_mirror spec gated to kr3;"
    .. " minidragon damage set only in level_up(initial)",
}

return M
