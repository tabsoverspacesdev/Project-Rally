-- KR1 heroes abroad, part B (TASK-446 W2): Ingvar, Elora, Oni, Hacksaw,
-- Thor and Ten Shi as content sets for the KR1-source loader instance
-- (xgame_loader M.KR1: TAG "kr1__", GAME "kr1", HOSTS kr2 and kr3). Same
-- set shape as xgame_kr1_heroes_a.lua (xgame_heroes.lua M.SETS fields plus
-- part A's gap fields for W0). check_spec ignores fields it doesn't know.
--
-- Facts: 2021 decompile, decompiled/kr1/kr1/game_templates.lua (GT),
-- kr1/game_scripts.lua (GS-scr), kr1/data/game_animations.lua (GA),
-- _assets/kr1-desktop/images/fullhd/*.lua (atlas frames), sounds/sounds.lua,
-- sounds/extra.lua, kr1-desktop/data/map_data.lua hero_data, strings/en.lua.
-- Clash scans: KRF 2026 files (kr2, all) and KRO 2026 files (kr3, all):
-- no template, animation key, sound id or string key of these six heroes
-- is in either host; one frame family is (Thor's, below).
--
-- Gap fields beyond part A's (none read by check_spec or apply_set today):
--   port_deps        {[template] = port}: a template the set's scripts
--                    create that the KR1 tower port `port` owns (M.KR1
--                    TOWER_PORTS); the set must be off where that port is off
--   extra_sound_ids  some of sounds: ids KR1 defines only in sounds/extra.lua
--                    (never in sounds.lua, which check_sound_files reads)
-- Nothing here sends or reads a packet. Every name is a literal.
local M = {}

M.TAG = "kr1__"
M.HOSTS = {kr2 = true, kr3 = true}

local GO_REF, GO_REF_KRO = "archer_tower_0001", "archer_towers_0001"
local GUI_REF = "info_portraits_towers_0001"
local MAP_REF = "mapButtons_portrait_hero_0001"

M.SETS = {
  -- Ingvar (GT:3826-4038; ancestor soldier GT:2437, bear regen aura
  -- GT:9265, axe hit decal GT:614). Bear form is the same template: his
  -- script swaps the sprite prefix to hero_ingvar_bear (GS-scr:2723) and
  -- back (:2741); those keys are under hero_ingvar_. Every frame is in his
  -- atlas (hero_viking_*, 2 pages, incl. the ancestors and axeDecal).
  -- The ancestors swing MeleeSword: the host's.
  {
    name = "kr1_ingvar",
    game = "kr1",
    hosts = M.HOSTS,
    templates = {"hero_ingvar", "soldier_ingvar_ancestor", "aura_ingvar_bear_regenerate",
      "decal_ingvar_attack"},
    anim_prefixes = {"hero_ingvar_", "soldier_ingvar_ancestor_"},
    atlases = {
      {file = "go_hero_ingvar", ref = GO_REF, ref_kro = GO_REF_KRO, tag = false,
        stems = {"hero_viking"}},
      {file = "gui_portraits", ref = GUI_REF, tag = true,
        stems = {"heroPortrait_portraits_0009", "info_portraits_hero_0010",
          "info_portraits_hero_0011"}},
    },
    sounds = {"HeroVikingAttackHit", "HeroVikingBearAttackStart", "HeroVikingBearTransform",
      "HeroVikingCall", "HeroVikingDeath", "HeroVikingTaunt", "HeroVikingTauntIntro",
      "HeroVikingTauntSelect"},
    sound_group = {name = "hero_ingvar", sounds = {"HeroVikingAttackHit",
      "HeroVikingBearAttackStart", "HeroVikingBearTransform", "HeroVikingCall",
      "HeroVikingDeath", "HeroVikingTaunt", "HeroVikingTauntIntro", "HeroVikingTauntSelect"}},
    string_prefix = "HERO_VIKING_",
    lobby_atlas = {file = "screen_map", ref = MAP_REF, tag = true,
      stems = {"mapButtons_portrait_hero_0009"}},
  },
  -- Elora (GT:4039-4275; run particles GT:257, bolts GT:8521/8532 and hit
  -- fx GT:408, ice spike GT:9027, chill aura GT:9149, mods GT:9982-10003).
  -- Frames hero_frost_* in her atlas; her freeze mod draws freeze_creep
  -- (GA common keys, all three games' go_towers): the host's.
  -- guards: the freeze bolt (ranged.attacks[1]) stops its target through
  -- mod_freeze, whose insert tests only the target's flags against the
  -- mod's bans (all/scripts.lua:4543), never its bans: the stop bits go on
  -- the attack's own check (KRO bandersnatch bans F_STUN).
  {
    name = "kr1_elora",
    game = "kr1",
    hosts = M.HOSTS,
    templates = {"hero_elora", "ps_elora_run", "bolt_elora_freeze", "bolt_elora_slow",
      "fx_bolt_elora_hit", "mod_elora_bolt_freeze", "mod_elora_bolt_slow", "elora_ice_spike",
      "aura_chill_elora", "mod_elora_chill"},
    anim_prefixes = {"hero_elora_", "bolt_elora_", "fx_bolt_elora_hit", "elora_ice_spike_",
      "decal_elora_chill_", "ps_hero_elora_run"},
    atlases = {
      {file = "go_hero_elora", ref = GO_REF, ref_kro = GO_REF_KRO, tag = false,
        stems = {"hero_frost"}},
      {file = "gui_portraits", ref = GUI_REF, tag = true,
        stems = {"heroPortrait_portraits_0008", "info_portraits_hero_0009"}},
    },
    sounds = {"HeroFrostDeath", "HeroFrostGroundFreeze", "HeroFrostIceRainBreak",
      "HeroFrostIceRainDrop", "HeroFrostIceRainSummon", "HeroFrostTaunt",
      "HeroFrostTauntIntro", "HeroFrostTauntSelect"},
    sound_group = {name = "hero_elora", sounds = {"HeroFrostDeath", "HeroFrostGroundFreeze",
      "HeroFrostIceRainBreak", "HeroFrostIceRainDrop", "HeroFrostIceRainSummon",
      "HeroFrostTaunt", "HeroFrostTauntIntro", "HeroFrostTauntSelect"}},
    string_prefix = "HERO_FROST_SORCERER_",
    guards = {{template = "hero_elora", at = "ranged", index = 1, class = "stop"}},
    lobby_atlas = {file = "screen_map", ref = MAP_REF, tag = true,
      stems = {"mapButtons_portrait_hero_0008"}},
  },
  -- Oni (GT:4276-4481; torment sword decal GT:479, its script picks one of
  -- decal_oni_torment_sword_1..3 as the prefix, GS-scr:3620). Frames
  -- hero_oni_* (incl. sword1-3) in his atlas.
  -- guards: death strike (melee.attacks[2], DAMAGE_INSTAKILL, vis_flags
  -- F_INSTAKILL, GT:4424-4440) is a kill: F_DISINTEGRATED joins abroad.
  {
    name = "kr1_oni",
    game = "kr1",
    hosts = M.HOSTS,
    templates = {"hero_oni", "decal_oni_torment_sword"},
    anim_prefixes = {"hero_oni_", "decal_oni_torment_sword_"},
    atlases = {
      {file = "go_hero_oni", ref = GO_REF, ref_kro = GO_REF_KRO, tag = false,
        stems = {"hero_oni"}},
      {file = "gui_portraits", ref = GUI_REF, tag = true,
        stems = {"heroPortrait_portraits_0011", "info_portraits_hero_0013"}},
    },
    sounds = {"HeroSamuraiDeath", "HeroSamuraiDeathStrike", "HeroSamuraiTaunt",
      "HeroSamuraiTauntIntro", "HeroSamuraiTauntSelect", "HeroSamuraiTorment"},
    sound_group = {name = "hero_oni", sounds = {"HeroSamuraiDeath", "HeroSamuraiDeathStrike",
      "HeroSamuraiTaunt", "HeroSamuraiTauntIntro", "HeroSamuraiTauntSelect",
      "HeroSamuraiTorment"}},
    string_prefix = "HERO_SAMURAI_",
    guards = {{template = "hero_oni", at = "melee", index = 2, class = "kill"}},
    lobby_atlas = {file = "screen_map", ref = MAP_REF, tag = true,
      stems = {"mapButtons_portrait_hero_0012"}},
  },
  -- Hacksaw (GT:4482-4653; sawblade particles GT:230, hit fx GT:401,
  -- sawblade GT:9066). Frames Inferno_hero_Lumberjack_* in his atlas.
  -- host_sounds: BombExplosionSound (his death, all three games) and the
  -- sawblade's HeroAlienDiscoThrow / HeroAlienDiscoBounce (KRF Sha'tra's
  -- ids; KRF has them, KRO doesn't, KR1's sounds.lua doesn't either).
  -- guards: timber (melee.attacks[2], DAMAGE_INSTAKILL, vis_flags
  -- F_INSTAKILL, GT:4624-4640) is a kill.
  {
    name = "kr1_hacksaw",
    game = "kr1",
    hosts = M.HOSTS,
    templates = {"hero_hacksaw", "hacksaw_sawblade", "ps_hacksaw_sawblade",
      "fx_hacksaw_sawblade_hit"},
    anim_prefixes = {"hero_hacksaw_", "hacksaw_sawblade_", "fx_hacksaw_sawblade_hit",
      "ps_hacksaw_sawblade"},
    atlases = {
      {file = "go_hero_hacksaw", ref = GO_REF, ref_kro = GO_REF_KRO, tag = false,
        stems = {"Inferno_hero_Lumberjack"}},
      {file = "gui_portraits", ref = GUI_REF, tag = true,
        stems = {"heroPortrait_portraits_0010", "info_portraits_hero_0012"}},
    },
    sounds = {"HeroRobotDeath", "HeroRobotDrill", "HeroRobotShoot", "HeroRobotTaunt",
      "HeroRobotTauntIntro", "HeroRobotTauntSelect"},
    host_sounds = {"BombExplosionSound", "HeroAlienDiscoThrow", "HeroAlienDiscoBounce"},
    sound_group = {name = "hero_hacksaw", sounds = {"HeroRobotDeath", "HeroRobotDrill",
      "HeroRobotShoot", "HeroRobotTaunt", "HeroRobotTauntIntro", "HeroRobotTauntSelect"}},
    string_prefix = "HERO_ROBOT_",
    guards = {{template = "hero_hacksaw", at = "melee", index = 2, class = "kill"}},
    lobby_atlas = {file = "screen_map", ref = MAP_REF, tag = true,
      stems = {"mapButtons_portrait_hero_0011"}},
  },
  -- Thor (GT:4654-4834; thunderclap fx GT:404, hammer GT:8506, chain ray
  -- GT:8873 (script ray_thor GS-scr:7160), mods GT:9935-9981). Body frames
  -- thor_* in his atlas; his chain ray draws HalloweenTesla_ray_* (GA:5357),
  -- also in KRF's go_stages_halloween: tagged (anim_tags). The hammer's
  -- thor_hammer_0001 is in KR1 go_towers (neither host has it).
  -- port_deps: chainlightning and thunderclap create mod_tesla_overcharge
  -- (GT:9951/9968, drawn by mod_tesla_hit_* from teslahit_* frames), which
  -- the KR1 tesla port carries (xgame_loader M.TESLA); listing it here would
  -- collide with that port. mod_ray_hero_thor draws mod_tesla_hit too.
  -- No guard: thunderclap stuns through mod_hero_thor_stun (F_MOD | F_STUN),
  -- whose mod_stun insert runs U.flags_pass both ways (all/scripts.lua:4697).
  {
    name = "kr1_thor",
    game = "kr1",
    hosts = M.HOSTS,
    templates = {"hero_thor", "hammer_hero_thor", "mod_hero_thor_thunderclap",
      "mod_hero_thor_chainlightning", "ray_hero_thor", "mod_ray_hero_thor",
      "mod_hero_thor_stun", "fx_hero_thor_thunderclap_disipate"},
    port_deps = {mod_tesla_overcharge = "tower_tesla"},
    anim_prefixes = {"hero_thor_", "hammer_hero_thor_", "ray_hero_thor",
      "mod_hero_thor_thunderclap", "fx_hero_thor_thunderclap_disipate"},
    anim_tags = {"HalloweenTesla_ray"},
    atlases = {
      {file = "go_hero_thor", ref = GO_REF, ref_kro = GO_REF_KRO, tag = false,
        stems = {"thor_"}},
      {file = "go_hero_thor", ref = GO_REF, ref_kro = GO_REF_KRO, tag = true,
        stems = {"HalloweenTesla_ray"}},
      {file = "go_towers", ref = GO_REF, ref_kro = GO_REF_KRO, tag = false,
        stems = {"thor_hammer"}},
      {file = "gui_portraits", ref = GUI_REF, tag = true,
        stems = {"heroPortrait_portraits_0012", "info_portraits_hero_0014"}},
    },
    sounds = {"HeroThorDeath", "HeroThorElectricAttack", "HeroThorHammer", "HeroThorTaunt",
      "HeroThorTauntIntro", "HeroThorTauntSelect", "HeroThorThunder"},
    sound_group = {name = "hero_thor", sounds = {"HeroThorDeath", "HeroThorElectricAttack",
      "HeroThorHammer", "HeroThorTaunt", "HeroThorTauntIntro", "HeroThorTauntSelect",
      "HeroThorThunder"}},
    string_prefix = "HERO_THOR_",
    lobby_atlas = {file = "screen_map", ref = MAP_REF, tag = true,
      stems = {"mapButtons_portrait_hero_0013"}},
  },
  -- Ten Shi (GT:4835-5132; idle particles GT:328 and aura GT:9273, rain
  -- aura and fireball GT:5133-5157, bomb aura GT:5158, stun GT:5178, spike
  -- decal GT:5182). Buffed form is the same template: the script swaps the
  -- prefix to hero_10yr_buffed (GS-scr:3857) and level_stats.regen_health
  -- between the _normal and _buffed tables (:3862/:3887); both tables are
  -- in the template, so any copy works. Frames hero_10yr_* and 10yr_* in
  -- his atlas. The fireball draws fireball_proyectile, hits with
  -- fx_fireball_explosion / decal_bomb_crater and may leave
  -- power_scorched_earth (all/templates.lua, all/scripts.lua:6765): the
  -- host's, as are FireballRelease / FireballHit (host_sounds).
  -- No guard: the bomb's stun (stun.vis_flags F_RANGED | F_STUN) and
  -- mod_10yr_stun (F_MOD | F_STUN, mod_stun insert) already carry F_STUN.
  -- Not addable yet (W0): every TenShi* id is in KR1 sounds/extra.lua only
  -- (:1002-1157; extra_sound_ids), and check_spec's string prefix pattern
  -- ^[%u_]+$ refuses the digits of HERO_10YR_. add_set refuses the set
  -- with one line; hero_list then never offers him.
  {
    name = "kr1_10yr",
    game = "kr1",
    hosts = M.HOSTS,
    templates = {"hero_10yr", "ps_hero_10yr_idle", "aura_10yr_idle", "aura_10yr_fireball",
      "fireball_10yr", "aura_10yr_bomb", "mod_10yr_stun", "decal_10yr_spike"},
    anim_prefixes = {"hero_10yr_", "decal_10yr_bomb_spike", "ps_hero_10yr_particle_fire"},
    atlases = {
      {file = "go_hero_10yr", ref = GO_REF, ref_kro = GO_REF_KRO, tag = false,
        stems = {"hero_10yr", "10yr_"}},
      {file = "gui_portraits", ref = GUI_REF, tag = true,
        stems = {"heroPortrait_portraits_0013", "info_portraits_hero_0015"}},
    },
    sounds = {"TenShiTaunt", "TenShiTauntBuffed", "TenShiTauntIntro", "TenShiTauntSelect",
      "TenShiRespawn", "TenShiTransformToBuffed", "TenShiTransformToNormal", "TenShiAttack1",
      "TenShiAttack2", "TenShiRainOfFireStart", "TenShiRainOfFireEnd",
      "TenShiBuffedSpinAttack", "TenShiBuffedBombAttack", "TenShiBuffedBombAttackLong",
      "TenShiTransformToBuffedSfx", "TenShiTransformToNormalSfx", "TenShiDeathSfx",
      "TenShiTeleportSfx"},
    extra_sound_ids = {"TenShiTaunt", "TenShiTauntBuffed", "TenShiTauntIntro",
      "TenShiTauntSelect", "TenShiRespawn", "TenShiTransformToBuffed",
      "TenShiTransformToNormal", "TenShiAttack1", "TenShiAttack2", "TenShiRainOfFireStart",
      "TenShiRainOfFireEnd", "TenShiBuffedSpinAttack", "TenShiBuffedBombAttack",
      "TenShiBuffedBombAttackLong", "TenShiTransformToBuffedSfx",
      "TenShiTransformToNormalSfx", "TenShiDeathSfx", "TenShiTeleportSfx"},
    host_sounds = {"FireballRelease", "FireballHit"},
    sound_group = {name = "hero_10yr", sounds = {"TenShiTaunt", "TenShiTauntBuffed",
      "TenShiTauntIntro", "TenShiTauntSelect", "TenShiRespawn", "TenShiTransformToBuffed",
      "TenShiTransformToNormal", "TenShiAttack1", "TenShiAttack2", "TenShiRainOfFireStart",
      "TenShiRainOfFireEnd", "TenShiBuffedSpinAttack", "TenShiBuffedBombAttack",
      "TenShiBuffedBombAttackLong", "TenShiTransformToBuffedSfx",
      "TenShiTransformToNormalSfx", "TenShiDeathSfx", "TenShiTeleportSfx"}},
    string_prefix = "HERO_10YR_",
    lobby_atlas = {file = "screen_map", ref = MAP_REF, tag = true,
      stems = {"mapButtons_portrait_hero_0014"}},
  },
}

-- Roster rows, xgame_heroes.ROSTER's shape. portrait / icon /
-- available_level: KR1 map_data hero_data; names: KR1 strings
-- HERO_<X>_NAME (en); desc: mod/coop/game_profile.lua's KR1 list.
-- hud_frame: the tagged info.hero_portrait; lobby_frame: the tagged lobby
-- face (mapButtons_portrait_hero_<icon>).
M.ROSTER = {
  {id = "hero_elora", name = "Elora Wintersong", desc = "Frost Sorcerer", portrait = 8,
    icon = 8, available_level = 12, game = "kr1", set = "kr1_elora", hosts = M.HOSTS,
    hud_frame = "kr1__heroPortrait_portraits_0008",
    lobby_frame = "kr1__mapButtons_portrait_hero_0008"},
  {id = "hero_ingvar", name = "Ingvar Bearclaw", desc = "Viking", portrait = 9, icon = 9,
    available_level = 12, game = "kr1", set = "kr1_ingvar", hosts = M.HOSTS,
    hud_frame = "kr1__heroPortrait_portraits_0009",
    lobby_frame = "kr1__mapButtons_portrait_hero_0009"},
  {id = "hero_hacksaw", name = "Hacksaw", desc = "Robot", portrait = 11, icon = 11,
    available_level = 12, game = "kr1", set = "kr1_hacksaw", hosts = M.HOSTS,
    hud_frame = "kr1__heroPortrait_portraits_0010",
    lobby_frame = "kr1__mapButtons_portrait_hero_0011"},
  {id = "hero_oni", name = "Oni", desc = "Samurai", portrait = 10, icon = 12,
    available_level = 12, game = "kr1", set = "kr1_oni", hosts = M.HOSTS,
    hud_frame = "kr1__heroPortrait_portraits_0011",
    lobby_frame = "kr1__mapButtons_portrait_hero_0012"},
  {id = "hero_thor", name = "Thor", desc = "Thunder", portrait = 12, icon = 13,
    available_level = 12, game = "kr1", set = "kr1_thor", hosts = M.HOSTS,
    hud_frame = "kr1__heroPortrait_portraits_0012",
    lobby_frame = "kr1__mapButtons_portrait_hero_0013"},
  {id = "hero_10yr", name = "Ten'Shi", desc = "Master of Masters", portrait = 14, icon = 14,
    available_level = 12, game = "kr1", set = "kr1_10yr", hosts = M.HOSTS,
    hud_frame = "kr1__heroPortrait_portraits_0013",
    lobby_frame = "kr1__mapButtons_portrait_hero_0014"},
}

return M
