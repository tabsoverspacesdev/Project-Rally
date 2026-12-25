-- Cross-game heroes in KR1 (TASK-360a; docs/research/cross-game-heroes.md
-- section 9, slice H1; docs/design/cross-game-heroes.md). First hero:
-- Frontiers' Alric. Each hero is a fixed content set handed to
-- mod/content/xgame_loader.lua (M.add_set): its templates come from the
-- loader's private pass of Frontiers' own files, its art, portraits, sounds
-- and strings from the player's Frontiers install, read at run time and never
-- copied into the mod.
--
-- What a set adds to KR1, per level (loader, after E:load):
--   templates  hero_alric, soldier_sand_warrior (no KR1 name clashes)
--   frames     go_hero_alric (hero_hammerhold_* frames, untagged: KR1 has
--              none), and three gui_portraits frames, tagged krf__ as all
--              GUI frames are: the HUD portrait (info.hero_portrait), the info
--              portraits of the hero and the sand warrior (info.portrait); the
--              loader rewrites those template fields to the tagged names
--   sounds     the six HeroAlric* ids, and the sound group hero_alric (KRF
--              sounds/extra.lua aliases hero_alric to HeroAlric) so the
--              director finds it if hero_alric is ever a slot's selected hero
--   strings    HERO_ALRIC_* of the current locale
--   lobby      once, on the KR1 map (M.lobby_portrait): the tagged face
--              krf__mapButtons_portrait_hero_0001 from Frontiers' screen_map
--   skills     nothing in the template: a Frontiers hero's skills come from
--              the status given at insert (LU.insert_hero / hero_spawn), and
--              its level_up turns flurry and sand warriors on only then
--              (`initial`); level ups in a stage raise stats only, as at home.
--              M.start_status builds that status (design rev 2 L2/L3, the
--              studio default while owner call 1 is open): the record's level
--              and bought skills, raised to the stage floor, unspent points
--              spent round robin in hr_order (mod/autotest/hero_slot.lua's
--              order), xp put on the running game's curve.
--
-- Nothing here sends or reads a packet. Every name is a literal in this file.
local log = require("mod.logger").get("XGAME")

local M = {}

M.SKILL_TOP = 3        -- the hero room's cap (all-desktop/screen_map.lua)
M.MAX_LEVEL = 10
M.KR1_STAGES = 26      -- design L3: the KR1 floor is ceil(stage x 10 / 26)
-- Frontiers kr2/game_settings.lua (2026 exe): skill_points_for_hero_level,
-- hero_xp_thresholds.
-- Origins kr3/game_settings.lua (2026 exe, the same values as TASK-480's
-- KILN-11 table; whichever lands second keeps one copy): the Origins hero
-- room page's curve (TASK-488 step 2). Its xp curve equals Frontiers'.
M.SKILL_POINTS = {
  kr2 = {0, 3, 6, 10, 13, 16, 20, 23, 26, 30},
  kr3 = {0, 4, 8, 12, 16, 20, 24, 28, 32, 36},
}
M.XP_THRESHOLDS = {
  kr2 = {1300, 5300, 11300, 19300, 31800, 46800, 64300, 88300, 115300},
  kr3 = {1300, 5300, 11300, 19300, 31800, 46800, 64300, 88300, 115300},
}

-- A home-game xp's level, as LU.insert_hero reads it (all/level_utils.lua
-- :455-465): the first threshold above xp gives its index, else the cap.
function M.record_level(xp, game)
  local th = M.XP_THRESHOLDS[game]
  xp = tonumber(xp)
  if not th or not xp or xp ~= xp then return 1 end
  for i, t in ipairs(th) do
    if t > xp then return i end
  end
  return M.MAX_LEVEL
end

-- Design L3: a hero's floor in a KR1 stage (1 to 26) is ceil(stage x 10 / 26).
function M.kr1_floor(stage)
  local s = tonumber(stage) or 1
  -- S-W9-1: not finite before the clamp (LuaJIT math.min/max can pass a
  -- NaN through): NaN or -inf reads as stage 1, +inf as the last stage.
  if s ~= s or s == -math.huge then s = 1 end
  if s == math.huge then s = M.KR1_STAGES end
  s = math.max(1, math.min(M.KR1_STAGES, math.floor(s)))
  return math.ceil(s * M.MAX_LEVEL / M.KR1_STAGES)
end

-- TASK-446 W0 (design X3, kr1-persistent-hero-skill-panel.md): the floor of
-- a stage of the running game: in KR1 (running "kr1") M.kr1_floor; in
-- Frontiers or Origins the stage's GS.hero_level_expected (KRF
-- game_settings :51, KRO :54; gs is the running game_settings table, read
-- by the caller), 1 when it has none, at most MAX_LEVEL. start_status takes
-- it as floor. A saved "nan" or "inf" reads as 1 or MAX_LEVEL.
function M.stage_floor(stage, running, gs)
  if running == "kr1" then return M.kr1_floor(stage) end
  local ex = type(gs) == "table" and gs.hero_level_expected or nil
  local n = tonumber(type(ex) == "table" and ex[math.floor(tonumber(stage) or 1)] or nil) or 1
  if n ~= n then n = 1 end
  return math.max(1, math.min(M.MAX_LEVEL, math.floor(n)))
end

-- The hero-room skills of a template's hero.skills in hr_order (then name).
local function room_skills(skills)
  local list = {}
  for name, sk in pairs(type(skills) == "table" and skills or {}) do
    if type(sk) == "table" and type(sk.hr_cost) == "table" and #sk.hr_cost > 0 then
      list[#list + 1] = {name = name, sk = sk}
    end
  end
  table.sort(list, function(a, b)
    local oa, ob = tonumber(a.sk.hr_order) or math.huge, tonumber(b.sk.hr_order) or math.huge
    if oa ~= ob then return oa < ob end
    return a.name < b.name
  end)
  return list
end

-- Skill levels at hero level `level`: `bought` ({[skill] = level}, the
-- record's, may be nil) kept, then the level's unspent points (home table)
-- spent one level at a time, round robin in hr_order, at most 3 each.
-- Returns {[skill] = level} for every hero-room skill.
function M.skill_levels(skills, level, game, bought)
  local points = M.SKILL_POINTS[game]
  local out = {}
  if not points then return out end
  local list = room_skills(skills)
  local spent = 0
  for _, s in ipairs(list) do
    local top = math.min(#s.sk.hr_cost, M.SKILL_TOP)
    -- A saved "nan" reads as NaN, which min/max pass on (TASK-502, S495-1):
    -- 0, as a missing skill. "inf" / "1e999" clamp to top like any over-cap.
    local b = tonumber(type(bought) == "table" and bought[s.name]) or 0
    if b ~= b then b = 0 end
    b = math.max(0, math.min(top, math.floor(b)))
    out[s.name] = b
    for i = 1, b do spent = spent + (tonumber(s.sk.hr_cost[i]) or 0) end
  end
  local lv = math.max(1, math.min(math.floor(tonumber(level) or 1), #points))
  local budget = points[lv]
  local more = true
  while more do
    more = false
    for _, s in ipairs(list) do
      local cur = out[s.name]
      local top = math.min(#s.sk.hr_cost, M.SKILL_TOP)
      local cost = tonumber(s.sk.hr_cost[cur + 1])
      if cur < top and cost and spent + cost <= budget then
        out[s.name], spent, more = cur + 1, spent + cost, true
      end
    end
  end
  return out
end

-- The status a hero of `game` starts a stage with (design rev 2 L2/L3):
-- record = the player's home-save status {xp, skills} or nil; floor = the
-- stage's floor level (M.kr1_floor in KR1); run_thresholds = the running
-- game's GS.hero_xp_thresholds. Returns {xp, skills}, level: xp is the
-- running curve's xp for that level, so LU.insert_hero and hero_spawn read
-- the same level back.
function M.start_status(skills, game, record, floor, run_thresholds)
  local rec = type(record) == "table" and record or nil
  local level = rec and M.record_level(rec.xp, game) or 1
  level = math.max(level, math.min(math.floor(tonumber(floor) or 1), M.MAX_LEVEL))
  local th = type(run_thresholds) == "table" and run_thresholds or {}
  local xp = level > 1 and tonumber(th[level - 1]) or 0
  return {xp = xp, skills = M.skill_levels(skills, level, game, rec and rec.skills)}, level
end

M.SETS = {
  {
    name = "alric",
    game = "kr2",
    templates = {"hero_alric", "soldier_sand_warrior"},
    anim_prefixes = {"hero_alric_", "soldier_sand_warrior_"},
    atlases = {
      {file = "go_hero_alric", ref = "archer_tower_0001",
        ref_kro = "archer_towers_0001", tag = false,
        stems = {"hero_hammerhold_"}},
      {file = "gui_portraits", ref = "info_portraits_towers_0001", tag = true,
        stems = {"hero_portraits_0001", "info_portraits_heroes_0001",
          "info_portraits_heroes_0012"}},
    },
    sounds = {"HeroAlricDeath", "HeroAlricFlurry", "HeroAlricSandwarrior",
      "HeroAlricTaunt", "HeroAlricTauntIntro", "HeroAlricTauntSelect"},
    sound_group = {name = "hero_alric", sounds = {"HeroAlricDeath", "HeroAlricFlurry",
      "HeroAlricSandwarrior", "HeroAlricTaunt", "HeroAlricTauntIntro",
      "HeroAlricTauntSelect"}},
    string_prefix = "HERO_ALRIC_",
    -- The lobby face (TASK-360d/e): Alric's Frontiers map-button portrait
    -- (fullhd screen_map-4, ipad screen_map-2), tagged (KR1 has a frame of
    -- that name: Gerald's). ref: KR1's own frame, loaded only on the map.
    lobby_atlas = {file = "screen_map", ref = "mapButtons_portrait_hero_0001", tag = true,
      stems = {"mapButtons_portrait_hero_0001"}},
  },
  -- TASK-443 (porters' specs 443a-443e, merged). Optional loader fields:
  --   anim_tags      frame prefixes loaded tagged (KR1 has frames of those
  --                  names); the set's animations read the tagged names
  --   sprite_tags    sprite prefixes whose animation keys KR1 has too; the
  --                  set's own copies go in under tagged keys
  --   shared_sounds  ids another set owns (one owner per id); loaded by
  --                  whichever set comes first, never "collides"
  --   sound_mixes    ids made from the set's own ids (KRF extra.lua's)
  --   sound_tags     own or shared ids KR1's own code plays (KR1 has no def):
  --                  loaded under the tagged id, the set's templates and
  --                  scripts play that (TASK-443w; every set playing one tags it)
  -- Every set loads only once its hero is picked (xgame_loader.set_picker).
  --
  -- TASK-443a: Mirage (KRF hero_mirage). Templates: the hero, her bolt and
  -- its hit fx, the shadow dance bullet and its blood fx, the dodge smoke and
  -- her illusion soldier (made in her scripts); KR1 has none of these names.
  -- Her bolt (proy_mirage_*) is in Frontiers' go_towers, untagged (KR1's
  -- go_towers lacks it). HeroMirageDeath (her death sound_event) is not in
  -- Frontiers' sounds.lua either: at home and here the game logs it missing.
  {
    name = "mirage",
    game = "kr2",
    templates = {"hero_mirage", "bullet_mirage", "fx_bullet_mirage_hit", "fx_mirage_blood",
      "fx_mirage_smoke", "mirage_shadow", "soldier_mirage_illusion"},
    anim_prefixes = {"hero_mirage_", "mirage_shadow_", "soldier_mirage_illusion_",
      "mirage_blood_", "fx_bullet_mirage_hit", "fx_hero_mirage_smoke"},
    atlases = {
      {file = "go_hero_mirage", ref = "archer_tower_0001",
        ref_kro = "archer_towers_0001", tag = false,
        stems = {"hero_mirage_"}},
      {file = "go_towers", ref = "archer_tower_0001",
        ref_kro = "archer_towers_0001", tag = false,
        -- TASK-446 W1: Origins' go_towers has proy_mirage_0002-0007, the same
        -- frames (size, trim, quad, 2026 files): the host's stay, ours fill in.
        stems = {"proy_mirage_"}, shared = {"proy_mirage_"}},
      {file = "gui_portraits", ref = "info_portraits_towers_0001", tag = true,
        stems = {"hero_portraits_0002", "info_portraits_heroes_0002"}},
    },
    sounds = {"HeroMirageLethalStrikeCastHit", "HeroMirageLethalStrikeCastVanish",
      "HeroMirageShadowDanceCast", "HeroMirageShadowDanceHit", "HeroMirageShadowDodge",
      "HeroMirageShadowDodgePuff", "HeroMirageTaunt", "HeroMirageTauntIntro",
      "HeroMirageTauntSelect"},
    sound_group = {name = "hero_mirage", sounds = {"HeroMirageLethalStrikeCastHit",
      "HeroMirageLethalStrikeCastVanish", "HeroMirageShadowDanceCast",
      "HeroMirageShadowDanceHit", "HeroMirageShadowDodge", "HeroMirageShadowDodgePuff",
      "HeroMirageTaunt", "HeroMirageTauntIntro", "HeroMirageTauntSelect"}},
    string_prefix = "HERO_MIRAGE_",
    -- W7f: lethal strike (timed_attacks[2], kr2 GS :11088) kills and stuns.
    guards = {{template = "hero_mirage", at = "timed_attacks", index = 2, class = "kill"},
      {template = "hero_mirage", at = "timed_attacks", index = 2, class = "stop"}},
    lobby_atlas = {file = "screen_map", ref = "mapButtons_portrait_hero_0001", tag = true,
      stems = {"mapButtons_portrait_hero_0002"}},
  },
  -- TASK-443a: Captain Blackthorne (KRF hero_pirate). Templates: the hero,
  -- his shotgun, the kraken (aura, slow aura, stun / slow / dps mods, water
  -- decal), the barrel and its fragments and fx, the looting aura and mod;
  -- KR1 has none. RTWaterExplosion: his barrel's water hit (KRF SFX group);
  -- this set owns it, the giant's boulder shares it. Tagged: KR1's bomb
  -- names it for its own water hit (all/templates.lua) and has no def.
  {
    name = "pirate",
    game = "kr2",
    templates = {"hero_pirate", "pirate_shotgun", "kraken_aura", "kraken_aura_slow",
      "mod_stun_kraken", "mod_slow_kraken", "mod_dps_kraken", "decal_kraken",
      "pirate_exploding_barrel", "barrel_fragment", "ps_barrel_fragment",
      "fx_barrel_explosion", "fx_fragment_ground_explosion", "pirate_loot_aura",
      "mod_pirate_loot"},
    anim_prefixes = {"hero_pirate_", "kraken_tentacle_", "kraken_water_", "barrel_explosion",
      "barrel_fragment"},
    atlases = {
      {file = "go_hero_pirate", ref = "archer_tower_0001",
        ref_kro = "archer_towers_0001", tag = false,
        stems = {"hero_pirate_"}},
      {file = "gui_portraits", ref = "info_portraits_towers_0001", tag = true,
        stems = {"hero_portraits_0004", "info_portraits_heroes_0004"}},
    },
    sounds = {"HeroPirateDeath", "HeroPirateExplosiveBarrel", "HeroPirateKraken",
      "HeroPirateTaunt", "HeroPirateTauntIntro", "HeroPirateTauntSelect", "RTWaterExplosion"},
    sound_tags = {"RTWaterExplosion"},
    sound_group = {name = "hero_pirate", sounds = {"HeroPirateDeath",
      "HeroPirateExplosiveBarrel", "HeroPirateKraken", "HeroPirateTaunt",
      "HeroPirateTauntIntro", "HeroPirateTauntSelect"}},
    string_prefix = "HERO_PIRATE_",
    -- W7f: the kraken's stun aura (aura_apply_mod.update tests the aura's flags).
    guards = {{template = "kraken_aura", at = "aura", class = "stop"}},
    lobby_atlas = {file = "screen_map", ref = "mapButtons_portrait_hero_0001", tag = true,
      stems = {"mapButtons_portrait_hero_0004"}},
  },
  -- TASK-443a: Nivus (KRF hero_wizard). He draws with hero_mage_* frames,
  -- the names of KR1 Magnus's (go_hero_magnus), so his atlas loads tagged and
  -- anim_tags points his animations at the tagged names. Templates: the
  -- hero, his ray and chain ray with their mod and fx, his missile with its
  -- hit fx and particle systems, the disintegrate fx; KR1 has none.
  {
    name = "wizard",
    game = "kr2",
    templates = {"hero_wizard", "ray_wizard", "ray_wizard_chain", "mod_ray_wizard",
      "fx_ray_wizard", "missile_wizard", "fx_missile_wizard_hit", "ps_missile_wizard",
      "ps_missile_wizard_sparks", "fx_wizard_disintegrate"},
    anim_prefixes = {"hero_wizard_", "missile_wizard_", "ray_wizard", "fx_wizard_disintegrate"},
    anim_tags = {"hero_mage", "hero_mage_bolt", "hero_mage_bolt_ball", "hero_mage_papers",
      "hero_mage_proy", "hero_mage_proyParticle", "hero_mage_proyParticleSpk1",
      "hero_mage_proyParticleSpk2", "hero_mage_proyParticleSpk3"},
    atlases = {
      {file = "go_hero_wizard", ref = "archer_tower_0001",
        ref_kro = "archer_towers_0001", tag = true,
        stems = {"hero_mage"}},
      {file = "gui_portraits", ref = "info_portraits_towers_0001", tag = true,
        stems = {"hero_portraits_0006", "info_portraits_heroes_0006"}},
    },
    sounds = {"HeroWizardDeath", "HeroWizardDesintegrate", "HeroWizardMissileHit",
      "HeroWizardMissileSummon", "HeroWizardShoot", "HeroWizardTaunt", "HeroWizardTauntIntro",
      "HeroWizardTauntSelect", "HeroWizardTeleport"},
    sound_group = {name = "hero_wizard", sounds = {"HeroWizardDeath", "HeroWizardDesintegrate",
      "HeroWizardMissileHit", "HeroWizardMissileSummon", "HeroWizardShoot", "HeroWizardTaunt",
      "HeroWizardTauntIntro", "HeroWizardTauntSelect", "HeroWizardTeleport"}},
    string_prefix = "HERO_WIZARD_",
    -- TASK-446 W1: disintegrate (timed_attacks[1], vis_flags F_RANGED only)
    -- deals DAMAGE_EAT (kr2 game_scripts hero_wizard :12348): a kill.
    guards = {{template = "hero_wizard", at = "timed_attacks", index = 1, class = "kill"}},
    lobby_atlas = {file = "screen_map", ref = "mapButtons_portrait_hero_0001", tag = true,
      stems = {"mapButtons_portrait_hero_0007"}},
  },
  -- TASK-443b. KRF kr2/game_templates.lua: hero_beastmaster :4430, its
  -- regeneration aura, lash, boar, stampede rhino and its stun, falcon
  -- :4679-4830 (level_up writes the boar, rhino, stun, falcon, lash and aura
  -- templates, game_scripts :12644-12719). Art: go_hero_beastmaster
  -- (hero_beastMaster_* frames: hero, boar, rhino, falcon); the stun is
  -- KR1's own (stun_small/big, KR1 go_towers); fx_bleeding is KR1's.
  {
    name = "beastmaster",
    game = "kr2",
    templates = {"hero_beastmaster", "aura_beastmaster_regeneration", "mod_beastmaster_lash",
      "beastmaster_boar", "beastmaster_rhino", "mod_beastmaster_rhino", "beastmaster_falcon"},
    anim_prefixes = {"hero_beastmaster_", "beastmaster_boar_", "decal_rhino_",
      "decal_falcon_"},
    atlases = {
      {file = "go_hero_beastmaster", ref = "archer_tower_0001",
        ref_kro = "archer_towers_0001", tag = false,
        stems = {"hero_beastMaster_"}},
      {file = "gui_portraits", ref = "info_portraits_towers_0001", tag = true,
        stems = {"hero_portraits_0003", "info_portraits_heroes_0003",
          "info_portraits_heroes_0010", "info_portraits_heroes_0011"}},
    },
    sounds = {"HeroBeastMasterAttack", "HeroBeastMasterBoarAttack", "HeroBeastMasterDeath",
      "HeroBeastMasterFalconAttack", "HeroBeastMasterStampede", "HeroBeastMasterSummonBoar",
      "HeroBeastMasterSummonRhinos", "HeroBeastMasterTaunt", "HeroBeastMasterTauntIntro",
      "HeroBeastMasterTauntSelect"},
    sound_group = {name = "hero_beastmaster", sounds = {"HeroBeastMasterAttack",
      "HeroBeastMasterBoarAttack", "HeroBeastMasterDeath", "HeroBeastMasterFalconAttack",
      "HeroBeastMasterStampede", "HeroBeastMasterSummonBoar", "HeroBeastMasterSummonRhinos",
      "HeroBeastMasterTaunt", "HeroBeastMasterTauntIntro", "HeroBeastMasterTauntSelect"}},
    string_prefix = "HERO_BEASTMASTER_",
    -- KRF hero_data icon 5; KR1's 0005 is another hero's, so tagged.
    lobby_atlas = {file = "screen_map", ref = "mapButtons_portrait_hero_0001", tag = true,
      stems = {"mapButtons_portrait_hero_0005"}},
  },
  -- TASK-443b. KRF hero_voodoo_witch :8305, skull aura, skull spawn, skull,
  -- its explosion and particles, death aura and its slow, bolts, magic and
  -- its slow :8521-8707 (level_up writes the skull bolt, skull, skull aura,
  -- skull spawn and aura slow templates, game_scripts :18274-18343). Art:
  -- go_hero_voodoo_witch (voodoo_* frames); the flying shadow is KR1's.
  {
    name = "voodoo_witch",
    game = "kr2",
    templates = {"hero_voodoo_witch", "voodoo_witch_skull_aura",
      "mod_voodoo_witch_skull_spawn", "voodoo_witch_skull", "fx_voodoo_witch_skull_explosion",
      "ps_voodoo_witch_skull", "voodoo_witch_death_aura", "mod_voodoo_witch_aura_slow",
      "bolt_voodoo_witch", "bolt_voodoo_witch_skull", "ps_bolt_voodoo_witch",
      "ps_bolt_voodoo_witch_skull", "mod_voodoo_witch_magic", "mod_voodoo_witch_magic_slow"},
    anim_prefixes = {"hero_voodoo_witch_", "voodoo_witch_skull_",
      "fx_voodoo_witch_skull_explosion", "decal_voodoo_witch_death_aura",
      "bolt_voodoo_witch_", "mod_voodoo_witch_magic", "voodoo_skull_particle"},
    atlases = {
      {file = "go_hero_voodoo_witch", ref = "archer_tower_0001",
        ref_kro = "archer_towers_0001", tag = false,
        stems = {"voodoo_"}},
      {file = "gui_portraits", ref = "info_portraits_towers_0001", tag = true,
        stems = {"hero_portraits_0019", "info_portraits_heroes_0019"}},
    },
    sounds = {"HeroVoodooWitchAttack", "HeroVoodooWitchDeath", "HeroVoodooWitchSacrificeHit",
      "HeroVoodooWitchSacrificeStart", "HeroVoodooWitchSkullAttack",
      "HeroVoodooWitchTaunt", "HeroVoodooWitchTauntIntro", "HeroVoodooWitchTauntSelect",
      "HeroVoodooWitchVoodooMagic"},
    sound_group = {name = "hero_voodoo_witch", sounds = {"HeroVoodooWitchAttack",
      "HeroVoodooWitchDeath", "HeroVoodooWitchSacrificeHit", "HeroVoodooWitchSacrificeStart",
      "HeroVoodooWitchSkullAttack", "HeroVoodooWitchTaunt", "HeroVoodooWitchTauntIntro",
      "HeroVoodooWitchTauntSelect", "HeroVoodooWitchVoodooMagic"}},
    string_prefix = "HERO_VOODOO_WITCH_",
    -- KRF hero_data icon 15 (KR1 has no 0015; tagged as every GUI frame is).
    lobby_atlas = {file = "screen_map", ref = "mapButtons_portrait_hero_0001", tag = true,
      stems = {"mapButtons_portrait_hero_0015"}},
  },
  -- TASK-443b. KRF hero_priest :5420, bolt, heal, revive fx, heal waves,
  -- blessed armor and consecrate :5686-5770 (level_up writes the bolt, heal,
  -- consecrate and armor templates, game_scripts :13788-13850). Art:
  -- go_hero_priest (hero_priest_* frames) and the bolt's hero_priest_bolt_*
  -- on KRF go_towers. The armor decal's frames hero_barracks_buff_* are also
  -- KR1 Gerald's names (go_hero_gerald): loaded tagged, and anim_tags points
  -- decal_priest_armor at the tagged names.
  {
    name = "priest",
    game = "kr2",
    templates = {"hero_priest", "bolt_priest", "mod_priest_heal", "fx_priest_revive",
      "fx_priest_wave_out", "fx_priest_wave_in", "mod_priest_armor", "mod_priest_consecrate"},
    anim_prefixes = {"hero_priest_", "bolt_priest_", "fx_priest_", "decal_priest_"},
    anim_tags = {"hero_barracks_buff"},
    atlases = {
      {file = "go_hero_priest", ref = "archer_tower_0001",
        ref_kro = "archer_towers_0001", tag = false,
        -- TASK-446 W1: Origins' go_towers has all 17 hero_priest_revive_*
        -- frames, the same (size, trim, quad), and the hero_priest_revive
        -- animation (add_animations keeps the host's): shared there.
        stems = {"hero_priest_"}, shared = {"hero_priest_revive_"}},
      {file = "go_hero_priest", ref = "archer_tower_0001",
        ref_kro = "archer_towers_0001", tag = true,
        stems = {"hero_barracks_buff_"}},
      {file = "go_towers", ref = "archer_tower_0001",
        ref_kro = "archer_towers_0001", tag = false,
        stems = {"hero_priest_bolt_"}},
      {file = "gui_portraits", ref = "info_portraits_towers_0001", tag = true,
        stems = {"hero_portraits_0005", "info_portraits_heroes_0005"}},
    },
    sounds = {"HeroPriestConsecrate", "HeroPriestDeath", "HeroPriestHolyLight",
      "HeroPriestTaunt", "HeroPriestTauntIntro", "HeroPriestTauntSelect", "HeroPriestWings"},
    sound_group = {name = "hero_priest", sounds = {"HeroPriestConsecrate", "HeroPriestDeath",
      "HeroPriestHolyLight", "HeroPriestTaunt", "HeroPriestTauntIntro",
      "HeroPriestTauntSelect", "HeroPriestWings"}},
    string_prefix = "HERO_PRIEST_",
    -- KRF hero_data icon 3; KR1's 0003 is another hero's, so tagged.
    lobby_atlas = {file = "screen_map", ref = "mapButtons_portrait_hero_0001", tag = true,
      stems = {"mapButtons_portrait_hero_0003"}},
  },
  -- TASK-443c: Grawl (kr2 game_templates hero_giant). Templates: the hero and
  -- every Frontiers-only template its fields and scripts name (stomp stun and
  -- slow, boulder, shard punch, bastion aura, death remains). HeroGiantStomp
  -- is named only in hero_giant.update. HeroGiantExplosionRock is also
  -- crab_water_bomb's hit_water (this set owns it); RTWaterExplosion, the
  -- boulder's hit_water, is the pirate's.
  {
    name = "giant",
    game = "kr2",
    templates = {"hero_giant", "giant_boulder", "mod_giant_massivedamage",
      "aura_giant_bastion", "mod_giant_stun", "giant_stomp_decal", "mod_giant_slow",
      "giant_death_remains", "fx_giant_boulder_explosion"},
    anim_prefixes = {"hero_giant_", "giant_ice_", "giant_stomp_stones",
      "giant_boulder_explosion", "giant_bastion_decal"},
    atlases = {
      {file = "go_hero_giant", ref = "archer_tower_0001",
        ref_kro = "archer_towers_0001", tag = false, stems = {"hero_giant_"}},
      {file = "gui_portraits", ref = "info_portraits_towers_0001", tag = true,
        stems = {"hero_portraits_0008", "info_portraits_heroes_0008"}},
    },
    sounds = {"HeroGiantBoulder", "HeroGiantDeath", "HeroGiantExplosionRock",
      "HeroGiantMassiveDamage", "HeroGiantStomp", "HeroGiantTaunt", "HeroGiantTauntIntro",
      "HeroGiantTauntSelect"},
    shared_sounds = {"RTWaterExplosion"},
    sound_tags = {"RTWaterExplosion"},
    sound_group = {name = "hero_giant", sounds = {"HeroGiantBoulder", "HeroGiantDeath",
      "HeroGiantExplosionRock", "HeroGiantMassiveDamage", "HeroGiantStomp", "HeroGiantTaunt",
      "HeroGiantTauntIntro", "HeroGiantTauntSelect"}},
    string_prefix = "HERO_GIANT_",
    -- W7f: massive damage (melee.attacks[2], picked by its vis_flags).
    guards = {{template = "hero_giant", at = "melee", index = 2, class = "kill"}},
    lobby_atlas = {file = "screen_map", ref = "mapButtons_portrait_hero_0001", tag = true,
      stems = {"mapButtons_portrait_hero_0006"}},
  },
  -- TASK-443c: Ashbite (hero_dragon), a flier (vis.flags F_FLYING, every
  -- terrain, no rally node needed). fx_wildfirebarrage_explosion_1/_2 are
  -- named only at run time (wildfirebarrage_dragon.update: name .. 1 or 2).
  -- Its two bullet frames sit in Frontiers' go_towers, not its own atlas.
  -- Reign of fire's burn (mod_dragon_reign: sprite prefix "fire", sizes
  -- small / medium / large) draws fire_small / fire_big / fire_boss_type1:
  -- KR1 has those only in go_enemies_torment (levels 20 and 21), Frontiers
  -- in go_towers. The set loads Frontiers' tagged (sprite_tags, anim_tags).
  {
    name = "dragon",
    game = "kr2",
    templates = {"hero_dragon", "fx_fireball_throw", "fireball_dragon",
      "fx_breath_dragon_mouth_glow", "ps_breath_dragon", "breath_dragon",
      "ps_fierymist_dragon", "fierymist_dragon", "fx_emit_wildfirebarrage",
      "wildfirebarrage_dragon", "mod_slow_fierymist", "aura_fierymist_dragon",
      "mod_dragon_reign", "fx_dragon_feast_explode", "fx_dragon_feast", "ps_fireball_dragon",
      "fx_fireball_dragon_hit", "fx_fireball_explosion_air", "fx_breath_dragon_fire",
      "fx_breath_dragon_fire_decal", "fx_aura_fierymist_dragon", "ps_wildbarrage_dragon",
      "decal_wildfirebarrage_explosion", "fx_wildfirebarrage_explosion_1",
      "fx_wildfirebarrage_explosion_2"},
    anim_prefixes = {"hero_dragon_", "dragon_breath_", "dragon_fierymist_",
      "dragon_wildfirebarrage_", "fx_dragon_", "fx_fierymist_dragon", "fx_fireball_dragon_hit"},
    sprite_tags = {"fire"},
    anim_tags = {"fire_small", "fire_big", "fire_boss_type1"},
    atlases = {
      {file = "go_hero_dragon", ref = "archer_tower_0001",
        ref_kro = "archer_towers_0001", tag = false, stems = {"hero_dragon_"}},
      {file = "go_towers", ref = "archer_tower_0001",
        ref_kro = "archer_towers_0001", tag = false,
        stems = {"hero_dragon_attack_proy", "hero_dragon_fireThrow_proy"}},
      {file = "go_towers", ref = "archer_tower_0001",
        ref_kro = "archer_towers_0001", tag = true,
        stems = {"fire_small_", "fire_big_", "fire_boss_type1_"}},
      {file = "gui_portraits", ref = "info_portraits_towers_0001", tag = true,
        stems = {"hero_portraits_0009", "info_portraits_heroes_0009"}},
    },
    sounds = {"HeroDragonAttackHit", "HeroDragonAttackThrow", "HeroDragonBorn",
      "HeroDragonDeath", "HeroDragonFlame", "HeroDragonNapalm", "HeroDragonSmoke",
      "HeroDragonTaunt", "HeroDragonTauntIntro", "HeroDragonTauntSelect"},
    sound_group = {name = "hero_dragon", sounds = {"HeroDragonAttackHit",
      "HeroDragonAttackThrow", "HeroDragonBorn", "HeroDragonDeath", "HeroDragonFlame",
      "HeroDragonNapalm", "HeroDragonSmoke", "HeroDragonTaunt", "HeroDragonTauntIntro",
      "HeroDragonTauntSelect"}},
    string_prefix = "HERO_DRAGON_",
    -- W7f: feast (timed_attacks[1], kr2 GS :14471) eats and stuns.
    guards = {{template = "hero_dragon", at = "timed_attacks", index = 1, class = "kill"},
      {template = "hero_dragon", at = "timed_attacks", index = 1, class = "stop"}},
    lobby_atlas = {file = "screen_map", ref = "mapButtons_portrait_hero_0001", tag = true,
      stems = {"mapButtons_portrait_hero_0009"}},
  },
  -- TASK-443c: Karkinos (hero_crab). Its burrow-out dust (fx_hero_crab_quake,
  -- made in hero_crab.update) draws hero_reinforce_rocks frames: KR1 has
  -- that name in Malik's go_hero_malik, Frontiers in go_hero_crab. The set
  -- loads its own tagged (anim_tags). Its water bomb's hit_water is the giant
  -- set's HeroGiantExplosionRock (shared).
  {
    name = "crab",
    game = "kr2",
    templates = {"hero_crab", "crab_water_bomb", "aura_crab_invuln", "mod_slow_water_bomb",
      "aura_slow_water_bomb", "fx_crab_water_bomb_explosion"},
    anim_prefixes = {"hero_crab_", "fx_hero_crab_"},
    anim_tags = {"hero_reinforce_rocks"},
    atlases = {
      {file = "go_hero_crab", ref = "archer_tower_0001",
        ref_kro = "archer_towers_0001", tag = false, stems = {"hero_crabman_"}},
      {file = "go_hero_crab", ref = "archer_tower_0001",
        ref_kro = "archer_towers_0001", tag = true,
        stems = {"hero_reinforce_rocks_"}},
      {file = "gui_portraits", ref = "info_portraits_towers_0001", tag = true,
        stems = {"hero_portraits_0012", "info_portraits_heroes_0014"}},
    },
    sounds = {"HeroCrabBurrowIn", "HeroCrabBurrowOut", "HeroCrabCannon",
      "HeroCrabCannonExplosion", "HeroCrabDeath", "HeroCrabPrincer", "HeroCrabShield",
      "HeroCrabTaunt", "HeroCrabTauntIntro", "HeroCrabTauntSelect", "SpecialMermaid"},
    shared_sounds = {"HeroGiantExplosionRock"},
    sound_group = {name = "hero_crab", sounds = {"HeroCrabBurrowIn", "HeroCrabBurrowOut",
      "HeroCrabCannon", "HeroCrabCannonExplosion", "HeroCrabDeath", "HeroCrabPrincer",
      "HeroCrabShield", "HeroCrabTaunt", "HeroCrabTauntIntro", "HeroCrabTauntSelect",
      "SpecialMermaid"}},
    string_prefix = "HERO_CRAB_",
    lobby_atlas = {file = "screen_map", ref = "mapButtons_portrait_hero_0001", tag = true,
      stems = {"mapButtons_portrait_hero_0010"}},
  },
  -- TASK-443d: Kutsao (KRF GT hero_monk; scripts hero_monk, mod_monk_damage_
  -- reduction). Art prefix hero_kungFu (game_animations); fx_hero_monk_particle
  -- is the leopard style's hit spark. HeroMonkMultihitScream comes from KRF
  -- sounds/extra.lua (the two screams, mode random): a sound mix here.
  {
    name = "monk",
    game = "kr2",
    templates = {"hero_monk", "mod_monk_damage_reduction"},
    anim_prefixes = {"hero_monk_", "fx_hero_monk_"},
    atlases = {
      {file = "go_hero_monk", ref = "archer_tower_0001",
        ref_kro = "archer_towers_0001", tag = false, stems = {"hero_kungFu"}},
      {file = "gui_portraits", ref = "info_portraits_towers_0001", tag = true,
        stems = {"hero_portraits_0013", "info_portraits_heroes_0015"}},
    },
    sounds = {"HeroMonkCounter", "HeroMonkDeath", "HeroMonkFiredragon", "HeroMonkHadoken",
      "HeroMonkMultihitPunch", "HeroMonkMultihitScreamOne", "HeroMonkMultihitScreamTwo",
      "HeroMonkSnakeAttack", "HeroMonkTaunt", "HeroMonkTauntIntro", "HeroMonkTauntSelect"},
    sound_mixes = {{id = "HeroMonkMultihitScream", mode = "random",
      from = {"HeroMonkMultihitScreamOne", "HeroMonkMultihitScreamTwo"}}},
    sound_group = {name = "hero_monk", sounds = {"HeroMonkCounter", "HeroMonkDeath",
      "HeroMonkFiredragon", "HeroMonkHadoken", "HeroMonkMultihitPunch",
      "HeroMonkMultihitScreamOne", "HeroMonkMultihitScreamTwo", "HeroMonkSnakeAttack",
      "HeroMonkTaunt", "HeroMonkTauntIntro", "HeroMonkTauntSelect"}},
    string_prefix = "HERO_MONK_",
    lobby_atlas = {file = "screen_map", ref = "mapButtons_portrait_hero_0001", tag = true,
      stems = {"mapButtons_portrait_hero_0011"}},
  },
  -- TASK-443d: Dante (KRF GT hero_van_helsing and his bullets and mods; the
  -- beacon aura and its mod come from his insert script). Art prefix
  -- Halloween_hero_vhelsing. Dead with Beacon of Light he walks as a ghost
  -- and his portraits swap to _dead (hero_portraits_0015,
  -- info_portraits_heroes_0023). Voice files have hyphens (Dante-01a.ogg).
  {
    name = "van_helsing",
    game = "kr2",
    templates = {"hero_van_helsing", "van_helsing_shotgun", "van_helsing_silverbullet",
      "van_helsing_grenade", "van_helsing_grenade_explosion", "mod_van_helsing_crosshair",
      "mod_van_helsing_relic", "mod_van_helsing_silence", "mod_van_helsing_beacon",
      "van_helsing_beacon_aura"},
    anim_prefixes = {"hero_vanhelsing_", "vanhelsing_"},
    atlases = {
      {file = "go_hero_van_helsing", ref = "archer_tower_0001",
        ref_kro = "archer_towers_0001", tag = false,
        stems = {"Halloween_hero_vhelsing"}},
      {file = "gui_portraits", ref = "info_portraits_towers_0001", tag = true,
        stems = {"hero_portraits_0014", "hero_portraits_0015", "info_portraits_heroes_0016",
          "info_portraits_heroes_0023"}},
    },
    -- Not HeroVanHelsingShotgun: no template or script of his names it (his
    -- shots play KR1's ShotgunSound / SniperSound).
    sounds = {"HeroVanHelsingDeath", "HeroVanHelsingHolyWater", "HeroVanHelsingRelic",
      "HeroVanHelsingTaunt", "HeroVanHelsingTauntIntro", "HeroVanHelsingTauntSelect"},
    sound_group = {name = "hero_van_helsing", sounds = {"HeroVanHelsingDeath",
      "HeroVanHelsingHolyWater", "HeroVanHelsingRelic", "HeroVanHelsingTaunt",
      "HeroVanHelsingTauntIntro", "HeroVanHelsingTauntSelect"}},
    string_prefix = "HERO_VAN_HELSING_",
    lobby_atlas = {file = "screen_map", ref = "mapButtons_portrait_hero_0001", tag = true,
      stems = {"mapButtons_portrait_hero_0012"}},
  },
  -- TASK-443d: Bonehart (KRF GT hero_dracolich, a flier with a custom spawn
  -- point; the golem, spines, plague carriers, disease and the fx his script
  -- makes by name). Art prefix Halloween_hero_bones; the plague carriers'
  -- trail is KRF go_towers' proy_Necromancer_particle (a page the crossbow
  -- loads too). His fireball's hit sound HeroDragonAttackHit is the dragon
  -- set's (shared).
  {
    name = "dracolich",
    game = "kr2",
    templates = {"hero_dracolich", "fireball_dracolich", "ps_fireball_dracolich",
      "fx_fireball_dracolich_ground", "fx_fireball_dracolich_decal",
      "fx_fireball_dracolich_air", "soldier_dracolich_golem", "dracolich_spine",
      "mod_dracolich_disease", "fx_dracolich_disease_explosion", "dracolich_plague_carrier",
      "ps_dracolich_plague", "fx_dracolich_nova_cloud", "fx_dracolich_nova_decal",
      "fx_dracolich_nova_explosion", "fx_dracolich_skeleton_glow"},
    anim_prefixes = {"hero_dracolich_", "soldier_dracolich_golem_", "dracolich_",
      "fx_dracolich_"},
    atlases = {
      {file = "go_hero_dracolich", ref = "archer_tower_0001",
        ref_kro = "archer_towers_0001", tag = false,
        stems = {"Halloween_hero_bones"}},
      {file = "go_towers", ref = "archer_tower_0001",
        ref_kro = "archer_towers_0001", tag = false,
        stems = {"proy_Necromancer_particle"}},
      {file = "gui_portraits", ref = "info_portraits_towers_0001", tag = true,
        stems = {"hero_portraits_0016", "info_portraits_heroes_0017",
          "info_portraits_heroes_0022"}},
    },
    sounds = {"HeroDracolichAttack", "HeroDracolichBoneRain", "HeroDracolichDeath",
      "HeroDracolichKamikaze", "HeroDracolichRespawn", "HeroDracolichSoulsPlague",
      "HeroDracolichSpawnDog", "HeroDracolichTaunt", "HeroDracolichTauntIntro",
      "HeroDracolichTauntSelect"},
    shared_sounds = {"HeroDragonAttackHit"},
    sound_group = {name = "hero_dracolich", sounds = {"HeroDracolichAttack",
      "HeroDracolichBoneRain", "HeroDracolichDeath", "HeroDracolichKamikaze",
      "HeroDracolichRespawn", "HeroDracolichSoulsPlague", "HeroDracolichSpawnDog",
      "HeroDracolichTaunt", "HeroDracolichTauntIntro", "HeroDracolichTauntSelect"}},
    string_prefix = "HERO_DRACOLICH_",
    lobby_atlas = {file = "screen_map", ref = "mapButtons_portrait_hero_0001", tag = true,
      stems = {"mapButtons_portrait_hero_0013"}},
  },
  -- TASK-443e. Each set: the hero, every Frontiers-only template its template
  -- names or its scripts create by literal (kr2/game_scripts.lua constants:
  -- mod_minotaur_dust, ps_minotaur_bullrush, decal_minotaur_daedalus,
  -- daedalus_enemy_decal; aura_monkey_god_divinenature, ps_monkey_god_trail;
  -- abducted_enemy_decal). KR1 has the rest (pop_*, stun_* animations,
  -- mod_shock_and_awe, decal_hero_tombstone, fx_unit_explode). Frames: one
  -- untagged go_hero_<name> atlas (no frame clashes KR1's); portraits as
  -- Alric's. Lobby faces: KRF map_data hero_data portrait 14, 16 and 8.
  {
    name = "minotaur",
    game = "kr2",
    templates = {"hero_minotaur", "mod_minotaur_roaroffury", "fx_minotaur_roarofury_scream",
      "mod_minotaur_stun", "mod_minotaur_daedalus", "decal_minotaur_bloodaxe",
      "mod_minotaur_dust", "ps_minotaur_bullrush", "decal_minotaur_daedalus",
      "daedalus_enemy_decal"},
    anim_prefixes = {"hero_minotaur_", "fx_minotaur_", "decal_minotaur_roaroffury_horns"},
    atlases = {
      {file = "go_hero_minotaur", ref = "archer_tower_0001",
        ref_kro = "archer_towers_0001", tag = false,
        stems = {"minotaur"}},
      {file = "gui_portraits", ref = "info_portraits_towers_0001", tag = true,
        stems = {"hero_portraits_0018", "info_portraits_heroes_0018"}},
    },
    sounds = {"HeroMinotaurBloodAxe", "HeroMinotaurBullRush", "HeroMinotaurDaedalusMaze",
      "HeroMinotaurDeath", "HeroMinotaurDoomSpin", "HeroMinotaurRoarOfFury",
      "HeroMinotaurTaunt", "HeroMinotaurTauntIntro", "HeroMinotaurTauntSelect"},
    sound_group = {name = "hero_minotaur", sounds = {"HeroMinotaurBloodAxe",
      "HeroMinotaurBullRush", "HeroMinotaurDaedalusMaze", "HeroMinotaurDeath",
      "HeroMinotaurDoomSpin", "HeroMinotaurRoarOfFury", "HeroMinotaurTaunt",
      "HeroMinotaurTauntIntro", "HeroMinotaurTauntSelect"}},
    string_prefix = "HERO_MINOTAUR_",
    lobby_atlas = {file = "screen_map", ref = "mapButtons_portrait_hero_0001", tag = true,
      stems = {"mapButtons_portrait_hero_0014"}},
  },
  -- TASK-443e: Saitam. Some of his oggs have "-", "[" and "]" in their
  -- names (xgame_loader.SOUND_FILE).
  {
    name = "monkey_god",
    game = "kr2",
    templates = {"hero_monkey_god", "mod_monkey_god_angry", "mod_monkey_god_palm",
      "aura_monkey_god_divinenature", "ps_monkey_god_trail"},
    anim_prefixes = {"hero_monkey_god_", "fx_monkey_god_"},
    atlases = {
      {file = "go_hero_monkey_god", ref = "archer_tower_0001",
        ref_kro = "archer_towers_0001", tag = false,
        stems = {"hero_monkeyGod"}},
      {file = "gui_portraits", ref = "info_portraits_towers_0001", tag = true,
        stems = {"hero_portraits_0020", "info_portraits_heroes_0024"}},
    },
    sounds = {"HeroMonkeyGodAngryGodLoop", "HeroMonkeyGodAngryGodScream",
      "HeroMonkeyGodAttack1", "HeroMonkeyGodAttack2", "HeroMonkeyGodCloudDrop",
      "HeroMonkeyGodCloudJump", "HeroMonkeyGodCloudWalkLoop", "HeroMonkeyGodDeath",
      "HeroMonkeyGodMonkeyPalm", "HeroMonkeyGodSpinningPoleLoop",
      "HeroMonkeyGodSpinningPoleLoopEnd", "HeroMonkeyGodTaunt", "HeroMonkeyGodTauntIntro",
      "HeroMonkeyGodTauntSelect", "HeroMonkeyGodTetsuboStorm"},
    sound_group = {name = "hero_monkey_god", sounds = {"HeroMonkeyGodAngryGodLoop",
      "HeroMonkeyGodAngryGodScream", "HeroMonkeyGodAttack1", "HeroMonkeyGodAttack2",
      "HeroMonkeyGodCloudDrop", "HeroMonkeyGodCloudJump", "HeroMonkeyGodCloudWalkLoop",
      "HeroMonkeyGodDeath", "HeroMonkeyGodMonkeyPalm", "HeroMonkeyGodSpinningPoleLoop",
      "HeroMonkeyGodSpinningPoleLoopEnd", "HeroMonkeyGodTaunt", "HeroMonkeyGodTauntIntro",
      "HeroMonkeyGodTauntSelect", "HeroMonkeyGodTetsuboStorm"}},
    string_prefix = "HERO_MONKEY_GOD_",
    -- TASK-446 W1: monkey palm (melee.attacks[5], vis_flags F_BLOCK) stuns
    -- through mod_shock_and_awe, a mod_stun of modifier vis_flags 0 (kr2
    -- mod_monkey_god_palm.insert :18206 checks no ban): a stop.
    guards = {{template = "hero_monkey_god", at = "melee", index = 5, class = "stop"}},
    lobby_atlas = {file = "screen_map", ref = "mapButtons_portrait_hero_0001", tag = true,
      stems = {"mapButtons_portrait_hero_0016"}},
  },
  {
    name = "alien",
    game = "kr2",
    templates = {"hero_alien", "alien_glaive", "alien_abduction_ship",
      "alien_purification_drone", "ps_alien_glaive_trail", "fx_alien_glaive_hit",
      "abducted_enemy_decal"},
    anim_prefixes = {"hero_alien_", "alien_abduction_ship_", "alien_drone_", "alien_glaive"},
    atlases = {
      {file = "go_hero_alien", ref = "archer_tower_0001",
        ref_kro = "archer_towers_0001", tag = false,
        stems = {"hero_alien"}},
      {file = "gui_portraits", ref = "info_portraits_towers_0001", tag = true,
        stems = {"hero_portraits_0007", "info_portraits_heroes_0007"}},
    },
    sounds = {"HeroAlienAbduction", "HeroAlienDeath", "HeroAlienDiscoBounce",
      "HeroAlienDiscoThrow", "HeroAlienDrone", "HeroAlienDroneLeave", "HeroAlienDroneLoop",
      "HeroAlienExplosion", "HeroAlienTaunt", "HeroAlienTauntIntro", "HeroAlienTauntSelect"},
    -- Tagged (443w): KR1's hacksaw_sawblade names both and has no def.
    sound_tags = {"HeroAlienDiscoBounce", "HeroAlienDiscoThrow"},
    sound_group = {name = "hero_alien", sounds = {"HeroAlienAbduction", "HeroAlienDeath",
      "HeroAlienDiscoBounce", "HeroAlienDiscoThrow", "HeroAlienDrone", "HeroAlienDroneLeave",
      "HeroAlienDroneLoop", "HeroAlienExplosion", "HeroAlienTaunt", "HeroAlienTauntIntro",
      "HeroAlienTauntSelect"}},
    string_prefix = "HERO_ALIEN_",
    -- W7f: abduction (timed_attacks[1], kr2 GS :13426, :13450) eats.
    guards = {{template = "hero_alien", at = "timed_attacks", index = 1, class = "kill"}},
    lobby_atlas = {file = "screen_map", ref = "mapButtons_portrait_hero_0001", tag = true,
      stems = {"mapButtons_portrait_hero_0008"}},
  },
}

-- Roster rows, the shape of game_profile.hero_list() plus where the hero
-- comes from. KRF kr2-desktop/data/map_data.lua hero_data[1]: portrait 1,
-- icon 1; name and desc from KRF strings HERO_ALRIC_NAME / _CLASS (en).
-- portrait / icon are Frontiers numbers: KR1's frames of those numbers are
-- other heroes. hud_frame is the tagged HUD portrait, loaded at level start;
-- lobby_frame the tagged lobby face (M.lobby_portrait).
-- TASK-446 W1: these rows have no hosts, so they count in KR1 and Origins
-- (the module's SET_HOST_GAMES) and in Frontiers as before: a hosts set
-- without kr2 would change home_game and the lobby's reason in a Frontiers
-- run (hero_spawn, save_sync, t360e), which is W0's hero_picks/xhero work.
M.ROSTER = {
  {id = "hero_alric", name = "Alric", desc = "Champion", portrait = 1, icon = 1,
    available_level = 0, game = "kr2", set = "alric", hud_frame = "krf__hero_portraits_0001",
    lobby_frame = "krf__mapButtons_portrait_hero_0001"},
  -- TASK-443: KRF map_data hero_data (portrait, icon, available_level as the
  -- porters read them); names and classes from KRF strings HERO_<X>_NAME /
  -- _CLASS (en). hud_frame is the template's hero_portrait (tagged).
  {id = "hero_mirage", name = "Mirage", desc = "Assassin", portrait = 2, icon = 2,
    available_level = 4, game = "kr2", set = "mirage", hud_frame = "krf__hero_portraits_0002",
    lobby_frame = "krf__mapButtons_portrait_hero_0002"},
  {id = "hero_pirate", name = "Captain Blackthorne", desc = "Corsair", portrait = 4, icon = 4,
    available_level = 5, game = "kr2", set = "pirate", hud_frame = "krf__hero_portraits_0004",
    lobby_frame = "krf__mapButtons_portrait_hero_0004"},
  {id = "hero_wizard", name = "Nivus", desc = "Arch-Wizard", portrait = 7, icon = 7,
    available_level = 9, game = "kr2", set = "wizard", hud_frame = "krf__hero_portraits_0006",
    lobby_frame = "krf__mapButtons_portrait_hero_0007"},
  {id = "hero_beastmaster", name = "Cronan", desc = "Beastmaster", portrait = 5, icon = 5,
    available_level = 7, game = "kr2", set = "beastmaster",
    hud_frame = "krf__hero_portraits_0003", lobby_frame = "krf__mapButtons_portrait_hero_0005"},
  {id = "hero_voodoo_witch", name = "Bruxa", desc = "Voodoo Witch", portrait = 15, icon = 15,
    available_level = 8, game = "kr2", set = "voodoo_witch",
    hud_frame = "krf__hero_portraits_0019", lobby_frame = "krf__mapButtons_portrait_hero_0015"},
  {id = "hero_priest", name = "Dierdre", desc = "Priestess", portrait = 3, icon = 3,
    available_level = 10, game = "kr2", set = "priest",
    hud_frame = "krf__hero_portraits_0005", lobby_frame = "krf__mapButtons_portrait_hero_0003"},
  {id = "hero_giant", name = "Grawl", desc = "Stone Giant", portrait = 6, icon = 6,
    available_level = 12, game = "kr2", set = "giant", hud_frame = "krf__hero_portraits_0008",
    lobby_frame = "krf__mapButtons_portrait_hero_0006"},
  {id = "hero_dragon", name = "Ashbite", desc = "Dragon", portrait = 9, icon = 9,
    available_level = 15, game = "kr2", set = "dragon", hud_frame = "krf__hero_portraits_0009",
    lobby_frame = "krf__mapButtons_portrait_hero_0009"},
  {id = "hero_crab", name = "Karkinos", desc = "Warmaster", portrait = 10, icon = 10,
    available_level = 15, game = "kr2", set = "crab", hud_frame = "krf__hero_portraits_0012",
    lobby_frame = "krf__mapButtons_portrait_hero_0010"},
  {id = "hero_monk", name = "Kutsao", desc = "Monk", portrait = 11, icon = 11,
    available_level = 15, game = "kr2", set = "monk", hud_frame = "krf__hero_portraits_0013",
    lobby_frame = "krf__mapButtons_portrait_hero_0011"},
  {id = "hero_van_helsing", name = "Dante", desc = "Hunter", portrait = 12, icon = 12,
    available_level = 15, game = "kr2", set = "van_helsing",
    hud_frame = "krf__hero_portraits_0014", lobby_frame = "krf__mapButtons_portrait_hero_0012"},
  {id = "hero_dracolich", name = "Bonehart", desc = "Dragon", portrait = 13, icon = 13,
    available_level = 15, game = "kr2", set = "dracolich",
    hud_frame = "krf__hero_portraits_0016", lobby_frame = "krf__mapButtons_portrait_hero_0013"},
  {id = "hero_minotaur", name = "Kahz", desc = "Warlord", portrait = 14, icon = 14,
    available_level = 0, game = "kr2", set = "minotaur", hud_frame = "krf__hero_portraits_0018",
    lobby_frame = "krf__mapButtons_portrait_hero_0014"},
  {id = "hero_monkey_god", name = "Saitam", desc = "Monkey God", portrait = 16, icon = 16,
    available_level = 0, game = "kr2", set = "monkey_god",
    hud_frame = "krf__hero_portraits_0020", lobby_frame = "krf__mapButtons_portrait_hero_0016"},
  {id = "hero_alien", name = "Sha'tra", desc = "Skyhunter", portrait = 8, icon = 8,
    available_level = 0, game = "kr2", set = "alien", hud_frame = "krf__hero_portraits_0007",
    lobby_frame = "krf__mapButtons_portrait_hero_0008"},
}

M.installed = false

local function loader_mod()
  local l = package.loaded["mod.content.xgame_loader"]
  return type(l) == "table" and l or nil
end

-- TASK-446 (B3): a row with hosts (a set of KR_GAME names) is ported only in
-- those games, read on every call: KR1's Gerald is native in KR1. A row
-- without hosts counts everywhere, as before.
local function row_here(row)
  return row.hosts == nil or row.hosts[rawget(_G, "KR_GAME")] == true
end

-- Once per process, after xgame_loader.install(). Hands every set to the
-- loader; a set that can't load is left out (one line). Never throws.
-- Returns the number of sets added.
function M.install()
  if M.installed then return 0 end
  M.installed = true
  local loader = loader_mod()
  if not loader or type(loader.add_set) ~= "function" then
    log.info("heroes not added: no loader")
    return 0
  end
  local n = 0
  for _, spec in ipairs(M.SETS) do
    local ok, added = pcall(loader.add_set, spec)
    if ok and added then n = n + 1 end
  end
  if type(loader.set_picker) == "function" then pcall(loader.set_picker, M.picked_sets) end
  -- TASK-446 W0: KR1's and Origins' hero sets, into their loader instances
  -- (each a no-op until its set file is in the mod).
  for _, f in ipairs({"register_kr1_hero_sets", "register_kro_hero_sets"}) do
    if type(loader[f]) == "function" then pcall(loader[f]) end
  end
  return n
end

-- TASK-446 W0: adds another source's roster rows (xgame_kr1_heroes,
-- xgame_kro_heroes; the loader's register_hero_sets) to M.ROSTER, so
-- row_here, picked_sets, hero_list, home_game and every ROSTER reader know
-- them. A row goes in (a copy) only when its id, set and game are strings,
-- its set is one of `sets` (the names its loader added), its hosts are a
-- set of games without its own (a hero is never ported at home: B3), and
-- no row holds its id or set yet. Returns the rows added. Never throws.
function M.register_roster_rows(rows, sets)
  local ok, n = pcall(function()
    local added, held, n = {}, {}, 0
    for _, s in ipairs(type(sets) == "table" and sets or {}) do added[s] = true end
    for _, r in ipairs(M.ROSTER) do
      held[r.id], held["set:" .. tostring(r.set)] = true, true
    end
    for _, row in ipairs(type(rows) == "table" and rows or {}) do
      local good = type(row) == "table" and type(row.id) == "string"
        and type(row.set) == "string" and type(row.game) == "string"
        and type(row.hosts) == "table" and next(row.hosts) ~= nil
        and row.hosts[row.game] == nil and added[row.set] == true
        and not held[row.id] and not held["set:" .. row.set]
      if good then
        local copy, hosts = {}, {}
        for k, v in pairs(row) do copy[k] = v end
        for g, v in pairs(row.hosts) do hosts[g] = v == true or nil end
        copy.hosts = hosts
        M.ROSTER[#M.ROSTER + 1] = copy
        held[row.id], held["set:" .. row.set] = true, true
        n = n + 1
      else
        log.info("roster row not added: %s", type(row) == "table" and tostring(row.id) or "?")
      end
    end
    return n
  end)
  return ok and n or 0
end

-- The loader's picker (TASK-443, xgame_loader.set_picker): the sets of the
-- heroes the players field at the level now loading, in ROSTER order. Both
-- sides fill mod/coop/hero.lua's player_heroes from the start packet before
-- the level loads, so each side loads its own and the peer's hero. Read
-- through package.loaded only; ROSTER ids are compared, no name is built.
function M.picked_sets()
  local out = {}
  local hero = package.loaded["mod.coop.hero"]
  local ph = type(hero) == "table" and hero.player_heroes
  if type(ph) ~= "table" then return out end
  local want = {}
  for _, t in pairs(ph) do
    if type(t) == "string" then want[t] = true end
  end
  for _, row in ipairs(M.ROSTER) do
    if want[row.id] and row_here(row) then out[#out + 1] = row.set end
  end
  return out
end

-- Roster rows whose set this session added (a new table per call). Before
-- any level; whether the template is in KR1's db now: loader.set_names.
function M.hero_list()
  local out = {}
  local loader = loader_mod()
  if not loader or type(loader.set_list) ~= "function" then return out end
  local ok, names = pcall(loader.set_list)
  if not ok or type(names) ~= "table" then return out end
  local added = {}
  for _, n in ipairs(names) do added[n] = true end
  -- TASK-446 W0: and the sets of every other loader (KR1's, Origins').
  local okl, all = pcall(function() return loader.instances() end)
  for i, l in ipairs(okl and type(all) == "table" and all or {}) do
    if i > 1 and type(l) == "table" and type(l.set_list) == "function" then
      local okn, more = pcall(l.set_list)
      for _, n in ipairs(okn and type(more) == "table" and more or {}) do added[n] = true end
    end
  end
  for _, row in ipairs(M.ROSTER) do
    if added[row.set] and row_here(row) then
      local r = {}
      for k, v in pairs(row) do r[k] = v end
      out[#out + 1] = r
    end
  end
  return out
end

-- The lobby face of a ported hero (TASK-360e; the lobby rows' portrait of a
-- ported pick, mod/ui/lobby.lua):
-- its frame name, loaded by the loader on the KR1 map once and put back on
-- every later call (loader.load_lobby). Or nil and a short reason: not
-- ported, set not added, not on the map yet, the page unreadable. The id is
-- only compared with ROSTER's literals; no name or path is built from it.
-- Never throws.
function M.lobby_portrait(id)
  local row = nil
  for _, r in ipairs(M.ROSTER) do
    if r.id == id then row = r end
  end
  if row and not row_here(row) then row = nil end
  if not row or not row.lobby_frame then return nil, "not ported" end
  local loader = loader_mod()
  if not loader or type(loader.load_lobby) ~= "function" then return nil, "no loader" end
  local ok, done, why = pcall(loader.load_lobby, row.set)
  if not ok then return nil, "lobby portrait failed" end
  if not done then return nil, tostring(why) end
  return row.lobby_frame
end

-- TASK-488 step 2: Origins' room comes from the thunderbolt's module (the
-- Origins reads), which needs the Origins mount only.
local function thunder_mod()
  local ok, t = pcall(require, "mod.content.xgame_thunder")
  return ok and type(t) == "table" and t or nil
end

local function origins_room()
  local x = package.loaded["mod.content.xgame"]
  local res = type(x) == "table" and x.origins_result or nil
  local t = type(res) == "table" and res.rc == 1 and thunder_mod() or nil
  return t and t.ROOM_ATLAS and type(t.load_room) == "function" and t or nil
end

-- TASK-666: KR1's room comes from mod/content/xgame_kr1_room.lua (the
-- kr1x/ reads), only once kr1x/ is mounted (checked without loading it).
local function kr1_room()
  local x = package.loaded["mod.content.xgame"]
  local res = type(x) == "table" and x.kr1_result or nil
  if not (type(res) == "table" and res.rc == 1) then return nil end
  local ok, k = pcall(require, "mod.content.xgame_kr1_room")
  if not ok or type(k) ~= "table" or type(k.load_room) ~= "function"
      or type(k.available) ~= "function" or type(k.template_copy) ~= "function" then
    return nil
  end
  return k
end

-- TASK-446 W0 / TASK-703: a room module loads its room in game g when g is
-- its home (KR1) or in its ROOM_HOST_GAMES (xgame_loader: Origins).
local function room_hosted(m, g)
  return g == "kr1" or (type(m.ROOM_HOST_GAMES) == "table" and m.ROOM_HOST_GAMES[g] == true)
end

-- TASK-704 low2g: frees every foreign room's atlas (Origins, KR1 and, when
-- its loader has the call, Frontiers) so a battle starts without them.
-- Looks only at modules already loaded (loads nothing); the rooms reload
-- on the next open. Returns how many rooms freed something. Never throws.
local ROOM_MODULES = {"mod.content.xgame_thunder", "mod.content.xgame_kr1_room",
  "mod.content.xgame_loader"}

function M.release_room_atlas()
  local n = 0
  for _, name in ipairs(ROOM_MODULES) do
    local m = package.loaded[name]
    if type(m) == "table" and type(m.release_room_atlas) == "function" then
      local ok, freed = pcall(m.release_room_atlas)
      if ok and freed then n = n + 1 end
    end
  end
  return n
end

-- TASK-488 (proposal for the content-porter): the hero room pages
-- (ui/hero_pages.lua). Games whose own room this side can show on the
-- running game's map (TASK-703 ring): KR1's in Frontiers and Origins once
-- kr1x/ is mounted; Frontiers' when its loader is on, has a room and loads
-- it here; Origins' when mounted and its room loads here. Cheap (read every
-- frame by the page arrow); loads nothing.
function M.room_games()
  local running = rawget(_G, "KR_GAME")
  if running ~= "kr1" and running ~= "kr2" and running ~= "kr3" then return {} end
  local out = {}
  if running ~= "kr1" then
    -- TASK-666: KR1's room inside Frontiers and Origins, once kr1x/ is
    -- mounted (and its load has not failed this session).
    local k = kr1_room()
    if k and k.available() then out[#out + 1] = "kr1" end
  end
  -- TASK-703 ring: each other foreign room where its module loads it here.
  local loader = loader_mod()
  if running ~= "kr2" and loader and loader.enabled and loader.ROOM_ATLAS
      and type(loader.load_room) == "function" and room_hosted(loader, running) then
    out[#out + 1] = "kr2"
  end
  local t = running ~= "kr3" and origins_room() or nil
  if t and room_hosted(t, running) then out[#out + 1] = "kr3" end
  return out
end

-- What the page builds game's room from, or nil and a short reason:
-- tag (its frames' tag), rows (its map_data hero_data, as the room reads
-- them), db (its own template db), slot_template, names_config (map_data's
-- hero_names_config), xp_thresholds and skill_points (its curve, as above).
-- Loads on first use (loader.load_room; Origins: xgame_thunder.load_room).
-- Never throws.
function M.room_kit(game)
  local src
  if game == "kr1" then
    -- TASK-666: KR1's room in Frontiers or Origins. Also template: the
    -- checked hero_room_view table, a fresh copy per call (S666 r2 R3); no
    -- skill curve (KR1's room shows stat dots, it buys no skills).
    src = kr1_room()
    if not src then return nil, "no KR1 install" end
    local okk, r, why = pcall(src.load_room)
    if not okk then return nil, "room load failed" end
    if type(r) ~= "table" then return nil, tostring(why) end
    local okt, template = pcall(src.template_copy)
    if not okt or type(template) ~= "table" then return nil, "no template" end
    local md = r.map_data
    return { tag = src.TAG, rows = md.hero_data, db = r.db, slot_template = r.slot_template,
      names_config = type(md.hero_names_config) == "table" and md.hero_names_config
        or { default = {} },
      template = template }
  end
  if game == "kr2" then
    src = loader_mod()
    if not src or type(src.load_room) ~= "function" then return nil, "no loader" end
  elseif game == "kr3" then
    src = origins_room()
    if not src then return nil, "no Origins room" end
  else
    return nil, "no room for " .. tostring(game)
  end
  local ok, r, why = pcall(src.load_room)
  if not ok then return nil, "room load failed" end
  if type(r) ~= "table" then return nil, tostring(why) end
  local md = r.map_data
  return { tag = src.TAG, rows = md.hero_data, db = r.db, slot_template = r.slot_template,
    names_config = type(md.hero_names_config) == "table" and md.hero_names_config
      or { default = {} },
    xp_thresholds = M.XP_THRESHOLDS[game], skill_points = M.SKILL_POINTS[game] }
end

-- The home game ("kr2") of a ported hero template, or nil for any other name.
function M.home_game(template)
  for _, row in ipairs(M.ROSTER) do
    if row.id == template and row_here(row) then return row.game end
  end
  return nil
end

return M
