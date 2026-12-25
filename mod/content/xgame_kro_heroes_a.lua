-- Origins heroes abroad, part A (TASK-704, TASK-446 W4): Origins (kr3) heroes
-- 1-8 of the Origins hero room as content sets for KR1 and Frontiers hosts.
-- Same set shape as xgame_heroes.lua M.SETS and xgame_kr1_heroes_a.lua
-- (check_spec fields), plus optional fields only tower ports read today.
-- Data only: nothing here is wired. The set path is still Frontiers-bound
-- (xgame_loader M.ASSETS / M.SOUNDS_FILE / M.TAG / run_pass): W4's loader
-- step gives M.ORIGINS (TAG "kro__", kro/ ASSETS, kro chunks) a set path.
--
-- Split (kr3-desktop/data/map_data.lua hero_data, room order): part A is
-- rows 1-8 (M.PART_A), part B rows 9-16 (M.PART_B, xgame_kro_heroes_b).
--
-- Facts: 2026 kr3 decompile, kr3/game_templates.lua (GT), kr3/game_scripts.lua
-- (GSC), kr3/data/game_animations.lua (GA), kr3-desktop images/fullhd atlases,
-- sounds/sounds.lua, strings/en.lua. Clash checks against KR1 (2021 decompile
-- and 2026 exe strings) and Frontiers (2026 exe): no template, anim key or
-- sound id below exists in KR1 or KRF. GUI frames are tagged kro__ as KRF's
-- gui_portraits has hero_portraits_00NN / info_portraits_heroes_00NN too.
--
-- Set fields beyond xgame_heroes' (gaps for the W4 loader step):
--   hosts            KR_GAME names the set is ported in (Origins is home)
--   unused_deps      names a copied template lists only (excluded_templates,
--                    modifier.bans): never made abroad
--   shared_templates host-or-port templates a set needs: copied only where
--                    the name is free (pop_mage: the high elven port's)
--   string_prefixes  extra string key prefixes (summons' names)
--   atlas tag_shared tagged stems another Origins port may have loaded
--                    already (same file, same art): load only where free
-- Nothing here sends or reads a packet. Every name is a literal.
local M = {}

M.PART = "a"
M.FIRST, M.LAST = 1, 8        -- map_data hero_data indices this part holds
M.GAME = "kr3"
M.TAG = "kro__"
M.HOSTS = {kr1 = true, kr2 = true}

-- map_data hero_data order (kr3-desktop/data/map_data.lua:468-596).
M.PART_A = {"hero_elves_archer", "hero_arivan", "hero_catha", "hero_regson",
  "hero_elves_denas", "hero_rag", "hero_bravebark", "hero_veznan"}
M.PART_B = {"hero_xin", "hero_phoenix", "hero_durax", "hero_lynn", "hero_bruce",
  "hero_lilith", "hero_wilbur", "hero_faustus"}

local GO_REF = "archer_tower_0001"
local GUI_REF = "info_portraits_towers_0001"
local ICON_REF = "main_icons_0001"

-- W9h (frame check over every picked animation and still sprite): heroes'
-- projectiles sit in KRO go_towers and their ground decals in go_decals, not
-- on the hero page; those rows are below. Frames two sets load untagged are
-- `shared` in both (arivan_hero_fire_explosion with part B's Lilith,
-- veznan_hero_demon_proyHit with Wilbur). ElvesHeroArivanRegularRay is named
-- by GT:6228/6416 but no KRO sounds.lua defines it (silent at home): left out.
M.SETS = {
  -- Eridan (GT:5209-5553). Arrows and the hail of arrows are in KRO
  -- go_towers (archer_hero_proy_, archer_hero_arrows*), not his page.
  -- aura_elves_archer_regen is made in his insert (GSC:3057).
  {
    name = "kro_elves_archer",
    game = "kr3",
    hosts = M.HOSTS,
    templates = {"hero_elves_archer", "aura_elves_archer_regen", "arrow_hero_elves_archer",
      "hero_elves_archer_ultimate", "arrow_hero_elves_archer_ultimate",
      "mod_hero_elves_archer_slow", "decal_hero_elves_archer_ultimate", "pop_archer"},
    anim_prefixes = {"hero_elves_archer_", "decal_hero_elves_archer_ultimate",
      "fx_hero_elves_archer_ultimate_smoke"},
    atlases = {
      {file = "go_hero_elves_archer", ref = GO_REF, tag = false, stems = {"archer_hero_"}},
      {file = "go_towers", ref = GO_REF, tag = false,
        stems = {"archer_hero_proy_", "archer_hero_arrows", "elven_pops_0002"}},
      {file = "go_decals", ref = GO_REF, tag = false, stems = {"archer_hero_arrows_"}},
      {file = "gui_portraits", ref = GUI_REF, tag = true,
        stems = {"hero_portraits_0001", "info_portraits_heroes_0001"}},
      {file = "gui_common", ref = ICON_REF, tag = true,
        stems = {"power_button_icons_0001", "pointer_hero_power_0001"}},
    },
    sounds = {"ElvesHeroEridanDeath", "ElvesHeroEridanDoubleStrike",
      "ElvesHeroEridanNimbleFencing", "ElvesHeroEridanTaunt", "ElvesHeroEridanTauntIntro",
      "ElvesHeroEridanTauntSelect"},
    string_prefix = "HERO_ELVES_ARCHER_",
  },
  -- Arivan (GT:5901-6427). Stone dance stones are made in scripts
  -- (GSC:3561-3638); the storm is an aura that walks the path (GT:6364).
  {
    name = "kro_arivan",
    game = "kr3",
    hosts = M.HOSTS,
    templates = {"hero_arivan", "ray_arivan_simple", "fx_ray_arivan_simple_hit",
      "lightning_arivan", "fx_lighting_arivan_hit", "bolt_freeze_arivan",
      "fx_bolt_freeze_arivan_hit", "mod_arivan_freeze", "fireball_arivan",
      "fx_fireball_arivan_hit", "ps_fireball_arivan", "ps_freeze_arivan",
      "aura_arivan_stone_dance", "arivan_stone", "fx_arivan_stone_explosion",
      "hero_arivan_ultimate", "lightning_arivan_ultimate", "fx_lighting_arivan_ultimate_hit",
      "mod_arivan_ultimate_freeze"},
    anim_prefixes = {"hero_arivan_", "arivan_"},
    atlases = {
      {file = "go_hero_arivan", ref = GO_REF, tag = false,
        stems = {"arivan_hero_", "arivan_stone_"}, shared = {"arivan_hero_fire_explosion"}},
      {file = "go_towers", ref = GO_REF, tag = false, stems = {"arivan_hero_"}},
      {file = "go_decals", ref = GO_REF, tag = false, stems = {"arivan_hero_freeze_decal"}},
      {file = "gui_portraits", ref = GUI_REF, tag = true,
        stems = {"hero_portraits_0002", "info_portraits_heroes_0002"}},
      {file = "gui_common", ref = ICON_REF, tag = true,
        stems = {"power_button_icons_0002", "pointer_hero_power_0002"}},
    },
    sounds = {"ElvesHeroArivanDeath", "ElvesHeroArivanFireball",
      "ElvesHeroArivanFireballExplode", "ElvesHeroArivanFireballSummon",
      "ElvesHeroArivanIceShoot", "ElvesHeroArivanIceShootHit", "ElvesHeroArivanLightingBolt",
      "ElvesHeroArivanStorm", "ElvesHeroArivanSummonRocks",
      "ElvesHeroArivanTaunt", "ElvesHeroArivanTauntIntro", "ElvesHeroArivanTauntSelect"},
    string_prefix = "HERO_ELVES_ELEMENTALIST_",
  },
  -- Catha (GT:7689-8023). Her soul skill's excluded_templates (GT:7977)
  -- name other heroes' summons: unused_deps.
  {
    name = "kro_catha",
    game = "kr3",
    hosts = M.HOSTS,
    templates = {"hero_catha", "knife_catha", "fx_knife_catha_hit", "catha_fury",
      "mod_catha_curse", "mod_soldier_catha_curse", "mod_catha_soul", "fx_catha_soul",
      "soldier_catha", "knife_soldier_catha", "hero_catha_ultimate", "mod_catha_ultimate",
      "fx_catha_ultimate"},
    unused_deps = {"soldier_druid_bear", "soldier_veznan_demon", "soldier_bravebark",
      "soldier_xin_shadow", "soldier_xin_ultimate", "mod_son_of_mactans_poison",
      "mod_drider_poison", "mod_dark_spitters", "mod_balrog"},
    anim_prefixes = {"hero_catha_", "soldier_catha_", "mod_catha_", "fx_catha_",
      "fx_knife_catha_hit"},
    atlases = {
      {file = "go_hero_catha", ref = GO_REF, tag = false, stems = {"catha_hero_"}},
      {file = "go_towers", ref = GO_REF, tag = false, stems = {"catha_hero_proy"}},
      {file = "go_decals", ref = GO_REF, tag = false, stems = {"catha_hero_cloud_decal"}},
      {file = "gui_portraits", ref = GUI_REF, tag = true,
        stems = {"hero_portraits_0003", "info_portraits_heroes_0003", "portraits_sc_0066"}},
      {file = "gui_common", ref = ICON_REF, tag = true,
        stems = {"power_button_icons_0003", "pointer_hero_power_0003"}},
    },
    sounds = {"ElvesHeroCathaDeath", "ElvesHeroCathaDust", "ElvesHeroCathaFuryHit",
      "ElvesHeroCathaFurySummon", "ElvesHeroCathaSoul", "ElvesHeroCathaTaleDeath",
      "ElvesHeroCathaTaleSummon", "ElvesHeroCathaTaunt", "ElvesHeroCathaTauntIntro",
      "ElvesHeroCathaTauntSelect"},
    string_prefix = "HERO_ELVES_PIXIE_",
  },
  -- Reg'son (GT:6428-6745). Blade, heal ball and heal auras are made in
  -- scripts (GSC:4086-4355). Path of the eldritch: melee[5] instakill.
  {
    name = "kro_regson",
    game = "kr3",
    hosts = M.HOSTS,
    templates = {"hero_regson", "aura_regson_blade", "aura_regson_heal", "mod_regson_heal",
      "decal_regson_heal_ball", "fx_regson_heal_ball_spawn", "fx_regson_heal",
      "mod_regson_slash", "hero_regson_ultimate"},
    anim_prefixes = {"hero_regson_", "regson_heal_ball_travel", "fx_regson_"},
    atlases = {
      {file = "go_hero_regson", ref = GO_REF, tag = false, stems = {"regson_hero_"}},
      {file = "go_towers", ref = GO_REF, tag = false, stems = {"regson_hero_soulProy"}},
      {file = "gui_portraits", ref = GUI_REF, tag = true,
        stems = {"hero_portraits_0004", "info_portraits_heroes_0004"}},
      {file = "gui_common", ref = ICON_REF, tag = true,
        stems = {"power_button_icons_0004", "pointer_hero_power_0004"}},
    },
    sounds = {"ElvesHeroEldritchBlade", "ElvesHeroEldritchDeath", "ElvesHeroEldritchSlash",
      "ElvesHeroEldritchTaunt", "ElvesHeroEldritchTauntIntro", "ElvesHeroEldritchTauntSelect",
      "ElvesHeroEldritchVindicator"},
    string_prefix = "HERO_ELVES_ELDRITCH_",
    guards = {{template = "hero_regson", at = "melee", index = 5, class = "kill"}},
  },
  -- Prince Denas (GT:5554-5900), wealthy (gold per kill). His guards are
  -- reinforcements named ELVES_SOLDIER_IMPERIAL_%i_NAME (GT:5830). The
  -- sybarite mod's bans (GT:5879) are unused_deps. AssassinGold (wealthy)
  -- is left out: Frontiers defines it (sound collides there).
  {
    name = "kro_elves_denas",
    game = "kr3",
    hosts = M.HOSTS,
    templates = {"hero_elves_denas", "mod_elves_denas_celebrity", "mod_elves_denas_sybarite",
      "fx_elves_denas_flash", "shield_elves_denas", "ps_shield_elves_denas",
      "fx_shield_elves_denas_hit", "hero_elves_denas_ultimate", "soldier_elves_denas_guard"},
    unused_deps = {"mod_son_of_mactans_poison", "mod_drider_poison", "mod_dark_spitters",
      "mod_balrog"},
    anim_prefixes = {"hero_elves_denas_", "fx_elves_denas_", "shield_elves_denas_",
      "fx_shield_elves_denas_hit", "elves_denas_guard_"},
    atlases = {
      {file = "go_hero_elves_denas", ref = GO_REF, tag = false,
        stems = {"denas_hero_", "hero_denas_proy"}},
      {file = "go_towers", ref = GO_REF, tag = false, stems = {"hero_denas_proy"}},
      {file = "gui_portraits", ref = GUI_REF, tag = true,
        stems = {"hero_portraits_0005", "info_portraits_heroes_0005", "portraits_sc_0059"}},
      {file = "gui_common", ref = ICON_REF, tag = true,
        stems = {"power_button_icons_0005", "pointer_hero_power_0005"}},
    },
    sounds = {"ElvesHeroDenasCelebrity", "ElvesHeroDenasDeath",
      "ElvesHeroDenasKingsguardTaunt", "ElvesHeroDenasMighty", "ElvesHeroDenasSybarite",
      "ElvesHeroDenasTaunt", "ElvesHeroDenasTauntIntro", "ElvesHeroDenasTauntSelect",
      "ElvesHeroDenasWealthy"},
    string_prefix = "HERO_ELVES_DENAS_",
    string_prefixes = {"ELVES_SOLDIER_IMPERIAL_"},
    guards = {{template = "hero_elves_denas", at = "timed_attacks", index = 1, class = "stop"}},
  },
  -- Razz & Rags (GT:8024-8360). Layered animations (GA hero_rag_layerX_*,
  -- layer_prefix razzAndRaggs_hero_layer%i): the loader expands layerX
  -- as all/animation_db.lua:34-44 does (W10c, TASK-704). Thrown junk bullets are
  -- bullet_rag_throw_ .. name (GT:8267, 15667-15688). Kamihare's rabbit
  -- frames are in go_enemies_common. Raggify's ban (GT:17521) is unused.
  {
    name = "kro_rag",
    game = "kr3",
    hosts = M.HOSTS,
    templates = {"hero_rag", "bullet_rag", "fx_bullet_rag_hit", "ps_bullet_rag_trail",
      "bullet_rag_throw", "bullet_rag_throw_bolso", "bullet_rag_throw_anchor",
      "bullet_rag_throw_fungus", "bullet_rag_throw_pan", "bullet_rag_throw_chair",
      "bullet_kamihare", "rabbit_kamihare", "aura_rabbit_kamihare",
      "fx_rabbit_kamihare_explode", "mod_rag_hammer_time_stun", "ray_rag", "mod_rag_raggified",
      "soldier_rag", "fx_rag_raggified", "hero_rag_ultimate", "fx_rag_ultimate",
      "decal_rag_ultimate"},
    unused_deps = {"mod_twilight_avenger_last_service"},
    anim_prefixes = {"hero_rag_", "rag_polymorphed_", "ray_rag", "bullet_kamihare", "rabbit_",
      "fx_rabbit_kamihare_explode", "fx_bullet_rag_hit", "fx_rag_", "decal_rag_ultimate"},
    atlases = {
      {file = "go_hero_rag", ref = GO_REF, tag = false, stems = {"razzAndRaggs_"}},
      {file = "go_enemies_common", ref = GO_REF, tag = false, stems = {"rabbit_00"}},
      {file = "gui_portraits", ref = GUI_REF, tag = true,
        stems = {"hero_portraits_0010", "info_portraits_heroes_0010", "portraits_sc_0068"}},
      {file = "gui_common", ref = ICON_REF, tag = true,
        stems = {"power_button_icons_0010", "pointer_hero_power_0010"}},
    },
    sounds = {"ElvesHeroRagAttack", "ElvesHeroRagDeath", "ElvesHeroRagGnomeShot",
      "ElvesHeroRagGroundStomp", "ElvesHeroRagHammer", "ElvesHeroRagHammerTime",
      "ElvesHeroRagKamihare", "ElvesHeroRagSpawn", "ElvesHeroRagTaunt",
      "ElvesHeroRagTauntIntro", "ElvesHeroRagTauntSelect", "ElvesHeroRagTransform"},
    string_prefix = "HERO_ELVES_RAG_",
    string_prefixes = {"ELVES_SOLDIER_RAG_DOLL"},
    guards = {{template = "hero_rag", at = "timed_attacks", index = 3, class = "stop"}},
  },
  -- Bravebark (GT:7114-7404). Branchball (melee[2], F_EAT | F_INSTAKILL)
  -- removes its target; root spikes and the clone decal are made in scripts
  -- (GSC:4996, 16805-16828). Springsap's excluded_templates (GT:16273) and
  -- its mod's bans (GT:17373) are unused_deps (hero_alleria is KRO's stage
  -- Alleria, never made here).
  {
    name = "kro_bravebark",
    game = "kr3",
    hosts = M.HOSTS,
    templates = {"hero_bravebark", "hero_bravebark_ultimate", "mod_bravebark_ultimate",
      "fx_bravebark_ultimate", "decal_bravebark_ultimate", "decal_bravebark_ultimate_crater",
      "mod_bravebark_branchball", "fx_bravebark_branchball_hit",
      "decal_bravebark_branchball_enemy_clone", "decal_bravebark_rootspike",
      "decal_bravebark_rootspike_hole", "decal_bravebark_rootspikes_hit",
      "decal_bravebark_melee_hit", "fx_bravebark_melee_hit", "fx_bravebark_teleport_in",
      "fx_bravebark_teleport_out", "bullet_bravebark_seed", "soldier_bravebark",
      "aura_bravebark_springsap", "mod_bravebark_springsap"},
    unused_deps = {"hero_alleria", "soldier_xin_shadow", "soldier_druid_bear",
      "soldier_veznan_demon", "mod_son_of_mactans_poison", "mod_drider_poison",
      "mod_dark_spitters", "mod_balrog"},
    anim_prefixes = {"hero_bravebark_", "bravebark_"},
    atlases = {
      {file = "go_hero_bravebark", ref = GO_REF, tag = false, stems = {"bravebark_hero_"}},
      {file = "gui_portraits", ref = GUI_REF, tag = true,
        stems = {"hero_portraits_0007", "info_portraits_heroes_0007", "portraits_sc_0057"}},
      {file = "gui_common", ref = ICON_REF, tag = true,
        stems = {"power_button_icons_0007", "pointer_hero_power_0007"}},
    },
    sounds = {"ElvesHeroForestElementalAttack", "ElvesHeroForestElementalDeath",
      "ElvesHeroForestElementalHealing", "ElvesHeroForestElementalSpikes",
      "ElvesHeroForestElementalTaunt", "ElvesHeroForestElementalTauntIntro",
      "ElvesHeroForestElementalTauntSelect", "ElvesHeroForestElementalTeleportIn",
      "ElvesHeroForestElementalTeleportOut", "ElvesHeroForestElementalTrees",
      "ElvesHeroForestElementalUltimate"},
    string_prefix = "HERO_ELVES_FOREST_ELEMENTAL_",
    guards = {{template = "hero_bravebark", at = "melee", index = 2, class = "kill"}},
  },
  -- Vez'nan (GT:8361-8658). Soulburn (timed_attacks[1], F_INSTAKILL),
  -- shackles (timed_attacks[2], stun). Dark pact summons soldier_veznan_demon,
  -- whose burn (mod_veznan_demon_fire, sprite prefix "fire") draws KRO
  -- go_towers fire_small / fire_big / fire_boss_type1 (GA:209-220), as the
  -- Origins forest port loads them tagged (tag_shared). KR1's anim key
  -- fx_veznan_demon_fire is its boss's; no prefix below picks it.
  {
    name = "kro_veznan",
    game = "kr3",
    hosts = M.HOSTS,
    templates = {"hero_veznan", "bolt_veznan", "fx_bolt_veznan_hit",
      "decal_veznan_soulburn_ball", "fx_veznan_soulburn", "fx_veznan_soulburn_ball_spawn",
      "ps_veznan_soulburn", "decal_veznan_arcanenova", "fx_veznan_arcanenova",
      "mod_veznan_arcanenova", "mod_veznan_shackles_stun", "mod_veznan_shackles_dps",
      "hero_veznan_ultimate", "mod_veznan_ultimate_stun", "soldier_veznan_demon",
      "fireball_veznan_demon", "ps_fireball_veznan_demon", "fx_fireball_veznan_demon_hit",
      "fx_fireball_veznan_demon_hit_air", "mod_veznan_demon_fire"},
    shared_templates = {"pop_mage"},
    anim_prefixes = {"veznan_hero_", "fx_veznan_arcanenova", "veznan_demon_",
      "fireball_veznan_demon", "fx_fireball_veznan_demon_hit"},
    sprite_tags = {"fire"},
    anim_tags = {"fire_small", "fire_big", "fire_boss_type1"},
    atlases = {
      {file = "go_hero_veznan", ref = GO_REF, tag = false, stems = {"veznan_hero_"}},
      {file = "go_towers", ref = GO_REF, tag = false, stems = {"veznan_hero_"},
        shared = {"veznan_hero_demon_proyHit"}},
      {file = "go_decals", ref = GO_REF, tag = false, stems = {"veznan_hero_arcaneNova_"}},
      {file = "go_towers", ref = GO_REF, tag = true,
        stems = {"fire_small_", "fire_big_", "fire_boss_type1_"},
        tag_shared = {"fire_small_", "fire_big_", "fire_boss_type1_"}},
      {file = "gui_portraits", ref = GUI_REF, tag = true,
        stems = {"hero_portraits_0006", "info_portraits_heroes_0006", "portraits_sc_0058"}},
      {file = "gui_common", ref = ICON_REF, tag = true,
        stems = {"power_button_icons_0006", "pointer_hero_power_0006"}},
    },
    sounds = {"ElvesHeroVeznanArcaneNova", "ElvesHeroVeznanDarkPact", "ElvesHeroVeznanDeath",
      "ElvesHeroVeznanDemonDeath", "ElvesHeroVeznanDemonFireballHit",
      "ElvesHeroVeznanDemonFireballThrow", "ElvesHeroVeznanMagicSchackles",
      "ElvesHeroVeznanRangeShoot", "ElvesHeroVeznanSoulBurn", "ElvesHeroVeznanTaunt",
      "ElvesHeroVeznanTauntIntro", "ElvesHeroVeznanTauntSelect", "ElvesHeroVeznanTeleport"},
    string_prefix = "HERO_ELVES_VEZNAN_",
    string_prefixes = {"ELVES_SOLDIER_VEZNAN_DEMON_"},
    guards = {{template = "hero_veznan", at = "timed_attacks", index = 1, class = "kill"},
      {template = "hero_veznan", at = "timed_attacks", index = 2, class = "stop"}},
  },
}

-- Roster rows, xgame_heroes.ROSTER's shape. portrait / icon /
-- available_level: map_data hero_data; names and desc: KRO en strings
-- HERO_ELVES_<KEY>_NAME / _CLASS (Catha's class string not found: the key).
-- hud_frame: the tagged info.hero_portrait (GT hero_portraits_00NN).
M.ROSTER = {
  {id = "hero_elves_archer", index = 1, name = "Eridan", desc = "Ranger", portrait = 1,
    icon = 1, available_level = 0, game = "kr3", set = "kro_elves_archer", hosts = M.HOSTS,
    hud_frame = "kro__hero_portraits_0001"},
  {id = "hero_arivan", index = 2, name = "Arivan", desc = "Elementalist", portrait = 2,
    icon = 2, available_level = 3, game = "kr3", set = "kro_arivan", hosts = M.HOSTS,
    hud_frame = "kro__hero_portraits_0002"},
  {id = "hero_catha", index = 3, name = "Catha", desc = "Pixie", portrait = 3, icon = 3,
    available_level = 6, game = "kr3", set = "kro_catha", hosts = M.HOSTS,
    hud_frame = "kro__hero_portraits_0003"},
  {id = "hero_regson", index = 4, name = "Reg'son", desc = "Eldritch Blade", portrait = 4,
    icon = 4, available_level = 8, game = "kr3", set = "kro_regson", hosts = M.HOSTS,
    hud_frame = "kro__hero_portraits_0004"},
  {id = "hero_elves_denas", index = 5, name = "Prince Denas", desc = "Noble Knight", portrait = 5,
    icon = 5, available_level = 8, game = "kr3", set = "kro_elves_denas", hosts = M.HOSTS,
    hud_frame = "kro__hero_portraits_0005"},
  {id = "hero_rag", index = 6, name = "Razz & Rags", desc = "Rag", portrait = 10, icon = 10,
    available_level = 10, game = "kr3", set = "kro_rag", hosts = M.HOSTS,
    hud_frame = "kro__hero_portraits_0010"},
  {id = "hero_bravebark", index = 7, name = "Bravebark", desc = "Ent Lord", portrait = 7,
    icon = 7,
    available_level = 11, game = "kr3", set = "kro_bravebark", hosts = M.HOSTS,
    hud_frame = "kro__hero_portraits_0007"},
  {id = "hero_veznan", index = 8, name = "Vez'nan", desc = "Dark Wizard", portrait = 6,
    icon = 6,
    available_level = 15, game = "kr3", set = "kro_veznan", hosts = M.HOSTS,
    hud_frame = "kro__hero_portraits_0006"},
}

-- Hero spell (ultimate, power 3) per set, for a mod Power3 button in KR1 /
-- Frontiers. Origins' own button (all-desktop/game_gui.lua:2417-2487, built
-- only IS_KR3 :3388-3395) makes E:create_entity(controller) at the clicked
-- point, sets owner = hero, level = hero.hero.skills.ultimate.level, inserts
-- it, and takes cooldown_time = e.cooldown. A click is valid when
-- can_fire_fn(template, x, y, store) passes (:6481-6490). The cursor is
-- pointer_hero_power_<icon> drawn as ultimate_pointer_style or "point"
-- (:4534-4535). Every Origins ultimate is cast at a point; "area" and
-- "point" only change the cursor. cooldown_by_level: the controller's
-- cooldown is written by level_up from skills.ultimate.cooldown[level]
-- (GSC:4071-4073), indexed 0-3. The mask frames power_button_mask_ (1-45)
-- are xgame_thunder's (kro__, loaded once); a button reuses them.
M.ULTS = {
  kro_elves_archer = {hero = "hero_elves_archer", controller = "hero_elves_archer_ultimate",
    key = "HAIL", icon = "kro__power_button_icons_0001",
    pointer = "kro__pointer_hero_power_0001", pointer_style = "area", cooldown = 40},
  kro_arivan = {hero = "hero_arivan", controller = "hero_arivan_ultimate",
    key = "ELEMENTAL_STORM", icon = "kro__power_button_icons_0002",
    pointer = "kro__pointer_hero_power_0002", pointer_style = "point", cooldown = 80},
  kro_catha = {hero = "hero_catha", controller = "hero_catha_ultimate",
    key = "DUST", icon = "kro__power_button_icons_0003",
    pointer = "kro__pointer_hero_power_0003", pointer_style = "area", cooldown = 25},
  kro_regson = {hero = "hero_regson", controller = "hero_regson_ultimate",
    key = "VINDICATOR", icon = "kro__power_button_icons_0004",
    pointer = "kro__pointer_hero_power_0004", pointer_style = "point",
    cooldown_by_level = {[0] = 200, 100, 70, 50}},
  kro_elves_denas = {hero = "hero_elves_denas", controller = "hero_elves_denas_ultimate",
    key = "DEFENDER", icon = "kro__power_button_icons_0005",
    pointer = "kro__pointer_hero_power_0005", pointer_style = "point", cooldown = 60},
  kro_rag = {hero = "hero_rag", controller = "hero_rag_ultimate",
    key = "ONE_GNOME_ARMY", icon = "kro__power_button_icons_0010",
    pointer = "kro__pointer_hero_power_0010", pointer_style = "area", cooldown = 60},
  kro_bravebark = {hero = "hero_bravebark", controller = "hero_bravebark_ultimate",
    key = "NATURESWRAITH", icon = "kro__power_button_icons_0007",
    pointer = "kro__pointer_hero_power_0007", pointer_style = "area", cooldown = 40},
  kro_veznan = {hero = "hero_veznan", controller = "hero_veznan_ultimate",
    key = "DARKPACT", icon = "kro__power_button_icons_0006",
    pointer = "kro__pointer_hero_power_0006", pointer_style = "point", cooldown = 120},
}

-- Co-op work per set (network engineer): what each hero spawns or changes
-- that the host must replicate. Every ultimate controller is a host-made
-- entity (use_power_3 route); every level_up writes its numbers into
-- shared templates (E:get_template(...).x = ...), so both sides must climb.
M.SYNC = {
  kro_elves_archer = "ult: arrow rain bullets + slow mod",
  kro_arivan = "stone dance stones (arivan_stone); ult: path-walking aura with freeze",
  kro_catha = "tale clones soldier_catha; curse/ult sleep stun mods",
  kro_regson = "heal balls; melee[5] instakill; ult: point strike",
  kro_elves_denas = "wealthy gold per kill; ult: soldier_elves_denas_guard x2-5",
  kro_rag = "raggify replaces enemy with soldier_rag doll (blocked, 443f)",
  kro_bravebark = "greenlings soldier_bravebark; branchball removes target; ult stun",
  kro_veznan = "soulburn instakill; ult: soldier_veznan_demon + stun",
}

return M
