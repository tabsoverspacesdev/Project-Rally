-- KR1 heroes abroad, part A (TASK-446 W2): Gerald, Alleria, Bolin, Magnus,
-- Ignus, Malik and Denas as content sets for the KR1-source loader instance
-- (xgame_loader M.KR1: TAG "kr1__", GAME "kr1", ASSETS kr1x/, HOSTS kr2 and
-- kr3). Same set shape as xgame_heroes.lua M.SETS (check_spec fields), plus
-- the optional fields below that only tower ports read today; W0 (software
-- engineer) teaches the set path to read them. check_spec ignores fields it
-- doesn't know, so these sets stay valid either way.
--
-- Facts: 2021 decompile, decompiled/kr1/kr1/game_templates.lua (GT),
-- kr1/game_scripts.lua (GS-scr), kr1/data/game_animations.lua (GA),
-- _assets/kr1-desktop/images/fullhd/*.lua (atlas frames), sounds/sounds.lua,
-- sounds/extra.lua (group aliases hero_X -> HeroY, :204-227),
-- kr1-desktop/data/map_data.lua hero_data (:328-420), strings/en.lua.
--
-- Atlas refs are HOST frames (KRF/KRO), as the KR1 tower ports use:
-- archer_tower_0001 (KRF go_towers), ref_kro archer_towers_0001,
-- info_portraits_towers_0001 (gui_portraits in both).
--
-- Set fields beyond xgame_heroes' (gaps for W0; check_spec reads live_names):
--   frame_tags      still sprite frames of a tag = true atlas: the set's
--                   templates and particle systems name kr1__ .. frame
--   live_names      {[KR1 name] = kr1__ .. name}: templates that go in under
--                   that name where the host has its own (read since w14)
--   script_tags     scripts.<key> tables the live_names templates use
--   file_tags       atlas files registered under kr1__ .. file (the host
--                   has an atlas of that file name)
--   host_sounds     KR1-named generic ids the templates play: the host's
--                   def plays where it has one (port field of TASK-641)
--   unused_deps     template names a copied template names, never made
--   gs_defaults     GS fields KR1 scripts read that KRF/KRO GS lack;
--                   M.private_gs serves them to the set's private pass
--   hosts           KR_GAME names the set is ported in (KR1 is home)
-- Nothing here sends or reads a packet. Every name is a literal.
local M = {}

M.TAG = "kr1__"
M.HOSTS = {kr2 = true, kr3 = true}

-- KR1 kr1/game_settings.lua:9-13 {1.2, 1, 1} (easy, normal, hard). KRF and
-- KRO have a 4th difficulty (impossible); any index without a value reads 1.
local HP_FACTOR = setmetatable({1.2, 1, 1, 1}, {__index = function() return 1 end})
M.GS_DEFAULTS = {difficulty_soldier_hp_max_factor = HP_FACTOR}

-- The GS a set's private pass sees: the running game's GS first, then
-- M.GS_DEFAULTS. soldier_alleria_wildcat.level_up (GS-scr:1117) reads
-- GS.difficulty_soldier_hp_max_factor[store.level_difficulty]; KRF/KRO GS
-- have no such field (nil index error there without this).
function M.private_gs(running_gs)
  local gs = type(running_gs) == "table" and running_gs or {}
  return setmetatable({}, {__index = function(_, k)
    local v = gs[k]
    if v ~= nil then return v end
    return M.GS_DEFAULTS[k]
  end})
end

local GO_REF, GO_REF_KRO = "archer_tower_0001", "archer_towers_0001"
local GUI_REF = "info_portraits_towers_0001"
local MAP_REF = "mapButtons_portrait_hero_0001"

M.SETS = {
  -- Gerald (GT:2470-2625, mod_gerald_courage GT:9914). Body frames
  -- hero_barracks_0001-0140 (97) load untagged by a digit stem (a
  -- "hero_barracks_" stem would also take the buff frames); hero_barracks_buff (26 frames,
  -- the courage mod's, GA:314) clash with the KRF priest: tagged.
  {
    name = "kr1_gerald",
    game = "kr1",
    hosts = M.HOSTS,
    templates = {"hero_gerald", "mod_gerald_courage"},
    anim_prefixes = {"hero_gerald_", "mod_gerald_courage"},
    anim_tags = {"hero_barracks_buff"},
    atlases = {
      {file = "go_hero_gerald", ref = GO_REF, ref_kro = GO_REF_KRO, tag = false,
        stems = {"hero_barracks_0"}},
      {file = "go_hero_gerald", ref = GO_REF, ref_kro = GO_REF_KRO, tag = true,
        stems = {"hero_barracks_buff"}},
      {file = "gui_portraits", ref = GUI_REF, tag = true,
        stems = {"heroPortrait_portraits_0002", "info_portraits_hero_0005"}},
    },
    sounds = {"HeroPaladinDeath", "HeroPaladinDeflect", "HeroPaladinTaunt",
      "HeroPaladinTauntIntro", "HeroPaladinTauntSelect", "HeroPaladinValor"},
    sound_group = {name = "hero_gerald", sounds = {"HeroPaladinDeath", "HeroPaladinDeflect",
      "HeroPaladinTaunt", "HeroPaladinTauntIntro", "HeroPaladinTauntSelect",
      "HeroPaladinValor"}},
    -- MeleeSword (melee sound) is in KR1 sounds/extra.lua only: the host's.
    string_prefix = "HERO_PALADIN_",
    lobby_atlas = {file = "screen_map", ref = MAP_REF, tag = true,
      stems = {"mapButtons_portrait_hero_0001"}},
  },
  -- Alleria (GT:2626-2814; wildcat GT:2342, arrows GT:8413-8425, particles
  -- GT:156). KRO L05 has a stage hero_alleria (4 templates, 2 script keys,
  -- atlas go_hero_alleria; cross-game-heroes.md section 3): everything of
  -- hers goes in tagged in every host, so both run side by side. The save
  -- key stays hero_alleria (ROSTER id). Her arrow frames are in KR1
  -- go_towers (hero_archer_arrow, hero_archer_arrow_particle; still).
  -- Wildcat level_up reads a KR1-only GS field: gs_defaults.
  -- w14 (live R4_V2 "template collides: hero_alleria"): the loader reads
  -- live_names; in Origins (its own of each) the four go in as kr1__ names.
  -- sprite_tags: KRO has anim keys hero_alleria_attack/_death/_idle/
  -- _respawn/_shoot; hers go in as kr1__hero_alleria_* in every host.
  {
    name = "kr1_alleria",
    game = "kr1",
    hosts = M.HOSTS,
    templates = {"hero_alleria", "soldier_alleria_wildcat", "arrow_hero_alleria",
      "arrow_multishot_hero_alleria", "ps_arrow_multishot_hero_alleria"},
    live_names = {hero_alleria = "kr1__hero_alleria",
      arrow_hero_alleria = "kr1__arrow_hero_alleria",
      arrow_multishot_hero_alleria = "kr1__arrow_multishot_hero_alleria",
      ps_arrow_multishot_hero_alleria = "kr1__ps_arrow_multishot_hero_alleria"},
    script_tags = {"hero_alleria", "arrow_multishot_hero_alleria"},
    anim_prefixes = {"hero_alleria_", "soldier_alleria_"},
    anim_tags = {"hero_archer", "hero_archer_wildcat"},
    sprite_tags = {"hero_alleria"},
    frame_tags = {"hero_archer_arrow", "hero_archer_arrow_particle"},
    file_tags = {"go_hero_alleria"},
    atlases = {
      {file = "go_hero_alleria", ref = GO_REF, ref_kro = GO_REF_KRO, tag = true,
        stems = {"hero_archer"}},
      {file = "go_towers", ref = GO_REF, ref_kro = GO_REF_KRO, tag = true,
        stems = {"hero_archer_arrow"}},
      {file = "gui_portraits", ref = GUI_REF, tag = true,
        stems = {"heroPortrait_portraits_0004", "info_portraits_hero_0001",
          "info_portraits_hero_0007"}},
    },
    sounds = {"HeroArcherDeath", "HeroArcherShoot", "HeroArcherSummon", "HeroArcherTaunt",
      "HeroArcherTauntIntro", "HeroArcherTauntSelect", "HeroArcherWildCatHit"},
    -- KRO's Alleria may carry the same ids: all seven go in tagged.
    sound_tags = {"HeroArcherDeath", "HeroArcherShoot", "HeroArcherSummon",
      "HeroArcherTaunt", "HeroArcherTauntIntro", "HeroArcherTauntSelect",
      "HeroArcherWildCatHit"},
    sound_group = {name = "kr1__hero_alleria", sounds = {"HeroArcherDeath",
      "HeroArcherShoot", "HeroArcherSummon", "HeroArcherTaunt", "HeroArcherTauntIntro",
      "HeroArcherTauntSelect", "HeroArcherWildCatHit"}},
    string_prefix = "HERO_ARCHER_",
    gs_defaults = M.GS_DEFAULTS,
    lobby_atlas = {file = "screen_map", ref = MAP_REF, tag = true,
      stems = {"mapButtons_portrait_hero_0003"}},
  },
  -- Bolin (GT:2815-3031; shotgun GT:8897, tar/mine bombs GT:8698-8736, tar
  -- aura GT:9177, slow GT:10004, mine decal GT:9050). His mine shell frame
  -- hero_artillery_mine_proy is in KR1 go_towers; the rest in his atlas.
  {
    name = "kr1_bolin",
    game = "kr1",
    hosts = M.HOSTS,
    templates = {"hero_bolin", "shotgun_bolin", "bomb_tar_bolin", "bomb_mine_bolin",
      "aura_bolin_tar", "mod_bolin_slow", "decal_bolin_mine"},
    anim_prefixes = {"hero_bolin_", "decal_bolin_"},
    atlases = {
      {file = "go_hero_bolin", ref = GO_REF, ref_kro = GO_REF_KRO, tag = false,
        stems = {"hero_artillery"}},
      {file = "go_towers", ref = GO_REF, ref_kro = GO_REF_KRO, tag = false,
        stems = {"hero_artillery_mine_proy"}},
      {file = "gui_portraits", ref = GUI_REF, tag = true,
        stems = {"heroPortrait_portraits_0003", "info_portraits_hero_0002"}},
    },
    sounds = {"HeroRiflemanBrea", "HeroRiflemanBreaHit", "HeroRiflemanDeath",
      "HeroRiflemanMine", "HeroRiflemanTaunt", "HeroRiflemanTauntIntro",
      "HeroRiflemanTauntSelect"},
    host_sounds = {"ShotgunSound", "BombExplosionSound"},
    sound_group = {name = "hero_bolin", sounds = {"HeroRiflemanBrea", "HeroRiflemanBreaHit",
      "HeroRiflemanDeath", "HeroRiflemanMine", "HeroRiflemanTaunt",
      "HeroRiflemanTauntIntro", "HeroRiflemanTauntSelect"}},
    string_prefix = "HERO_RIFLEMAN_",
    lobby_atlas = {file = "screen_map", ref = MAP_REF, tag = true,
      stems = {"mapButtons_portrait_hero_0004"}},
  },
  -- Magnus (GT:3032-3248; bolts GT:8534-8549, hit fx GT:411, illusion
  -- GT:2382, rain GT:492-534). His hero_mage* frames are the KRF wizard's
  -- names: tagged, as Nivus's are in KR1. The illusion's death draws KR1
  -- go_towers states_small 59-72 (GA:5770), which KRO lacks: tagged too.
  -- w28b-01: the KR1 arcane wizard and sorcerer ports load some of them
  -- tagged too (same file, same art): tag_shared, so the first one in keeps
  -- the name ("frame collides: kr1__states_small_0063" in KRF and KRO).
  -- decal_magnus_arcane_rain is named (GT:503) but defined nowhere.
  {
    name = "kr1_magnus",
    game = "kr1",
    hosts = M.HOSTS,
    templates = {"hero_magnus", "bolt_magnus", "bolt_magnus_illusion", "fx_bolt_magnus_hit",
      "soldier_magnus_illusion", "magnus_arcane_rain_controller", "magnus_arcane_rain"},
    unused_deps = {"decal_magnus_arcane_rain"},
    anim_prefixes = {"hero_magnus_", "bolt_magnus_", "magnus_arcane_rain_",
      "soldier_magnus_illusion_"},
    anim_tags = {"hero_mage", "hero_mage_bolt", "hero_mage_rain", "states_small"},
    frame_tags = {"hero_mage_rain_decal"},
    atlases = {
      {file = "go_hero_magnus", ref = GO_REF, ref_kro = GO_REF_KRO, tag = true,
        stems = {"hero_mage"}},
      {file = "go_towers", ref = GO_REF, ref_kro = GO_REF_KRO, tag = true,
        stems = {"states_small"}, tag_shared = {"states_small"}},
      {file = "gui_portraits", ref = GUI_REF, tag = true,
        stems = {"heroPortrait_portraits_0005", "info_portraits_hero_0004"}},
    },
    sounds = {"HeroMageDeath", "HeroMageRainCharge", "HeroMageRainDrop", "HeroMageShadows",
      "HeroMageTaunt", "HeroMageTauntIntro", "HeroMageTauntSelect"},
    host_sounds = {"TeleporthSound"},
    sound_group = {name = "hero_magnus", sounds = {"HeroMageDeath", "HeroMageRainCharge",
      "HeroMageRainDrop", "HeroMageShadows", "HeroMageTaunt", "HeroMageTauntIntro",
      "HeroMageTauntSelect"}},
    string_prefix = "HERO_MAGE_",
    lobby_atlas = {file = "screen_map", ref = MAP_REF, tag = true,
      stems = {"mapButtons_portrait_hero_0005"}},
  },
  -- Ignus (GT:3249-3427; particles GT:274-327, burn fx GT:413, flaming
  -- decal GT:611, auras GT:9237-9264). fx_ignus_burn draws fx_burn_small /
  -- fx_burn_big (GA:6018-6027) from KR1 go_towers burn_small / burn_big,
  -- 30 frames the hosts lack: the keys go in tagged (sprite_tags), their
  -- frames tagged (anim_tags). His smoke (ps_hero_ignus_smoke, GA:6033)
  -- draws KR1 go_towers fireball_particle 1-2: tagged, as a host's
  -- fireball_particle frames may be other art. His melee hit sound is Malik's
  -- (shared), tagged as Malik's set tags it (w28b-01).
  {
    name = "kr1_ignus",
    game = "kr1",
    hosts = M.HOSTS,
    templates = {"hero_ignus", "ps_hero_ignus_idle", "ps_ignus_run", "ps_hero_ignus_smoke",
      "fx_ignus_burn", "decal_ignus_flaming", "aura_ignus_idle", "aura_ignus_surge_of_flame"},
    anim_prefixes = {"hero_ignus_", "ps_hero_ignus_", "decal_ignus_flaming"},
    sprite_tags = {"fx_burn"},
    anim_tags = {"burn_small", "burn_big", "fireball_particle"},
    atlases = {
      {file = "go_hero_ignus", ref = GO_REF, ref_kro = GO_REF_KRO, tag = false,
        stems = {"hero_elemental"}},
      {file = "go_towers", ref = GO_REF, ref_kro = GO_REF_KRO, tag = true,
        stems = {"burn_small", "burn_big", "fireball_particle"}},
      {file = "gui_portraits", ref = GUI_REF, tag = true,
        stems = {"heroPortrait_portraits_0006", "info_portraits_hero_0003"}},
    },
    sounds = {"HeroRainOfFireArea", "HeroRainOfFireDeath", "HeroRainOfFireFireball1",
      "HeroRainOfFireFireball2", "HeroRainOfFireTaunt", "HeroRainOfFireTauntIntro",
      "HeroRainOfFireTauntSelect"},
    shared_sounds = {"HeroReinforcementHit"},
    sound_tags = {"HeroReinforcementHit"},
    sound_group = {name = "hero_ignus", sounds = {"HeroRainOfFireArea", "HeroRainOfFireDeath",
      "HeroRainOfFireFireball1", "HeroRainOfFireFireball2", "HeroRainOfFireTaunt",
      "HeroRainOfFireTauntIntro", "HeroRainOfFireTauntSelect"}},
    string_prefix = "HERO_FIRE_",
    lobby_atlas = {file = "screen_map", ref = MAP_REF, tag = true,
      stems = {"mapButtons_portrait_hero_0006"}},
  },
  -- Malik (GT:3428-3604; ring/earthquake decals GT:471-478, fissure aura
  -- GT:9134, stun GT:9932). The fissure stuns through mod_malik_stun
  -- (F_MOD | F_STUN, insert checks modifier.vis_flags): guard class stop,
  -- so the host's F_STUN bit is ORed in abroad (KRO bandersnatch bans it).
  -- W15l-03: the earthquake's hero_reinforce_rocks_0001-0017 (GA:5251) are
  -- also in Frontiers' go_hero_crab and go_stage14 ("frame collides"):
  -- tagged (anim_tags). Body hero_reinforce_0001-0139 and the ring (no
  -- host has them) stay untagged.
  -- w28b-01: Origins' sounds.lua defines all seven HeroReinforcement* ids
  -- (other ogg bytes; "sound collides: HeroReinforcementDeath"): they go in
  -- tagged in every host (sound_tags), so KR1's files play and Origins'
  -- own defs stay as they are. Ignus's set tags the one it shares.
  {
    name = "kr1_malik",
    game = "kr1",
    hosts = M.HOSTS,
    templates = {"hero_malik", "decal_malik_ring", "decal_malik_earthquake",
      "aura_malik_fissure", "mod_malik_stun"},
    anim_prefixes = {"hero_malik_", "decal_malik_"},
    anim_tags = {"hero_reinforce_rocks"},
    atlases = {
      {file = "go_hero_malik", ref = GO_REF, ref_kro = GO_REF_KRO, tag = false,
        stems = {"hero_reinforce_0", "hero_reinforce_ring"}},
      {file = "go_hero_malik", ref = GO_REF, ref_kro = GO_REF_KRO, tag = true,
        stems = {"hero_reinforce_rocks_"}},
      {file = "gui_portraits", ref = GUI_REF, tag = true,
        stems = {"heroPortrait_portraits_0001", "info_portraits_hero_0006"}},
    },
    sounds = {"HeroReinforcementDeath", "HeroReinforcementHit", "HeroReinforcementJump",
      "HeroReinforcementSpecial", "HeroReinforcementTaunt", "HeroReinforcementTauntIntro",
      "HeroReinforcementTauntSelect"},
    sound_tags = {"HeroReinforcementDeath", "HeroReinforcementHit", "HeroReinforcementJump",
      "HeroReinforcementSpecial", "HeroReinforcementTaunt", "HeroReinforcementTauntIntro",
      "HeroReinforcementTauntSelect"},
    sound_group = {name = "hero_malik", sounds = {"HeroReinforcementDeath",
      "HeroReinforcementHit", "HeroReinforcementJump", "HeroReinforcementSpecial",
      "HeroReinforcementTaunt", "HeroReinforcementTauntIntro",
      "HeroReinforcementTauntSelect"}},
    string_prefix = "HERO_REINFORCEMENT_",
    guards = {{template = "mod_malik_stun", at = "modifier", class = "stop"}},
    lobby_atlas = {file = "screen_map", ref = MAP_REF, tag = true,
      stems = {"mapButtons_portrait_hero_0002"}},
  },
  -- Denas (GT:3605-3823; projectiles GT:8550-8580, catapult GT:542/8737,
  -- buff circle GT:574, buff aura GT:9205, tower mod GT:10007, cursing
  -- GT:535). Every frame is in his atlas (hero_king_*). His insert and
  -- respawn sound is Ignus's HeroRainOfFireTauntIntro (GT:3764-3765).
  -- mod_denas_tower buffs any tower with tower.can_be_mod (GS-scr:2024):
  -- KRF/KRO towers too (range x1.2, cooldown x0.8).
  {
    name = "kr1_denas",
    game = "kr1",
    hosts = M.HOSTS,
    templates = {"hero_denas", "projectile_denas", "projectile_denas_barrell",
      "projectile_denas_chicken", "projectile_denas_bottle", "projectile_denas_melee",
      "projectile_denas_melee_barrell", "projectile_denas_melee_chicken",
      "projectile_denas_melee_bottle", "denas_catapult_rock", "denas_catapult_controller",
      "denas_buffing_circle", "denas_buff_aura", "mod_denas_tower", "denas_cursing"},
    anim_prefixes = {"hero_denas_", "mod_denas_tower"},
    atlases = {
      {file = "go_hero_denas", ref = GO_REF, ref_kro = GO_REF_KRO, tag = false,
        stems = {"hero_king"}},
      {file = "gui_portraits", ref = GUI_REF, tag = true,
        stems = {"heroPortrait_portraits_0007", "info_portraits_hero_0008"}},
    },
    sounds = {"HeroDenasAttack", "HeroDenasBuff", "HeroDenasDeath", "HeroDenasTaunt",
      "HeroDenasTauntIntro", "HeroDenasTauntSelect"},
    shared_sounds = {"HeroRainOfFireTauntIntro"},
    host_sounds = {"AxeSound", "BombShootSound"},
    sound_group = {name = "hero_denas", sounds = {"HeroDenasAttack", "HeroDenasBuff",
      "HeroDenasDeath", "HeroDenasTaunt", "HeroDenasTauntIntro", "HeroDenasTauntSelect"}},
    string_prefix = "HERO_DENAS_",
    lobby_atlas = {file = "screen_map", ref = MAP_REF, tag = true,
      stems = {"mapButtons_portrait_hero_0007"}},
  },
}

-- Roster rows, xgame_heroes.ROSTER's shape. portrait / icon /
-- available_level: KR1 map_data hero_data; names: KR1 strings
-- HERO_<X>_NAME (en); KR1 has no _CLASS strings, desc is the role.
-- hud_frame: the tagged info.hero_portrait; lobby_frame: the tagged lobby
-- face. id is the save key; live_id the template name in the host db.
M.ROSTER = {
  {id = "hero_gerald", name = "Sir Gerald", desc = "Paladin", portrait = 1, icon = 1,
    available_level = 4, game = "kr1", set = "kr1_gerald", hosts = M.HOSTS,
    hud_frame = "kr1__heroPortrait_portraits_0002",
    lobby_frame = "kr1__mapButtons_portrait_hero_0001"},
  {id = "hero_alleria", live_id = "kr1__hero_alleria", name = "Alleria Swiftwind",
    desc = "Archer", portrait = 3, icon = 3, available_level = 6, game = "kr1",
    set = "kr1_alleria", hosts = M.HOSTS, hud_frame = "kr1__heroPortrait_portraits_0004",
    lobby_frame = "kr1__mapButtons_portrait_hero_0003"},
  {id = "hero_malik", name = "Malik Hammerfury", desc = "Warrior", portrait = 2, icon = 2,
    available_level = 8, game = "kr1", set = "kr1_malik", hosts = M.HOSTS,
    hud_frame = "kr1__heroPortrait_portraits_0001",
    lobby_frame = "kr1__mapButtons_portrait_hero_0002"},
  {id = "hero_bolin", name = "Bolin Farslayer", desc = "Rifleman", portrait = 4, icon = 4,
    available_level = 8, game = "kr1", set = "kr1_bolin", hosts = M.HOSTS,
    hud_frame = "kr1__heroPortrait_portraits_0003",
    lobby_frame = "kr1__mapButtons_portrait_hero_0004"},
  {id = "hero_magnus", name = "Magnus Spellbane", desc = "Mage", portrait = 5, icon = 5,
    available_level = 9, game = "kr1", set = "kr1_magnus", hosts = M.HOSTS,
    hud_frame = "kr1__heroPortrait_portraits_0005",
    lobby_frame = "kr1__mapButtons_portrait_hero_0005"},
  {id = "hero_ignus", name = "Ignus", desc = "Fire Elemental", portrait = 6, icon = 6,
    available_level = 11, game = "kr1", set = "kr1_ignus", hosts = M.HOSTS,
    hud_frame = "kr1__heroPortrait_portraits_0006",
    lobby_frame = "kr1__mapButtons_portrait_hero_0006"},
  {id = "hero_denas", name = "King Denas", desc = "King", portrait = 7, icon = 7,
    available_level = 12, game = "kr1", set = "kr1_denas", hosts = M.HOSTS,
    hud_frame = "kr1__heroPortrait_portraits_0007",
    lobby_frame = "kr1__mapButtons_portrait_hero_0007"},
}

return M
