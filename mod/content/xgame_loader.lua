-- Cross-game content, step P1 (TASK-291a, docs/research/cross-game-content.md
-- section 6, name-translation.md section 4): the Frontiers crossbow in KR1.
--
-- Reads Frontiers' files only through mod/content/xgame.lua (mounted at krf/,
-- every read checked by from_frontiers, sized before reading). Every file and
-- name used is fixed in this file (security checklist C1-C7, the TASK-290
-- security review); nothing comes from a packet, save, level or
-- the peer, and no package.path entry ever points into krf/.
--
-- How it fits KR1 (option B: tag only what collides, prefix "krf__"):
--   templates  Frontiers' components / templates / game_scripts /
--              game_templates run in a private environment against a private
--              entity db; only TEMPLATES are copied into KR1's db at the end
--              of every E:load. Frontiers' scripts get their own scripts table
--              (index falls through to KR1's), so KR1's are never overwritten.
--              At run time their entity_db calls reach KR1's live db.
--   terrain    the crossbow's base sprite becomes KR1's archer base (the plot's
--              terrain style only has KR1 art).
--   animations ANIM_PREFIXES keys added after every A:load (none collide).
--   frames     ATLASES frames picked by stem; colliding GUI icons and the
--              portrait get the tag, png pages always do. Loaded once, kept.
--   sounds     SOUNDS ids added once, their files under tagged source names.
--   strings    STRING_PREFIX keys of the current locale, added when missing.
--   menus      Frontiers' crossbow wheel, and one archer[3] item appended at
--              the first free wheel place (TASK-484, M.WHEEL_PLACES).
-- Anything that fails turns the loader off for the session with one line, and
-- KR1 plays on without the crossbow. TASK-636: a TOWER_PORTS tower that
-- fails alone is off alone (for the session at build or install, named in
-- the id; for the level at a level), and the others stay on.
-- TASK-505: the towers (not the sets) go into Origins levels too, in the
-- same way, with Origins as "the running game" (M.TOWER_GAMES).
--
-- Content sets (TASK-360a, docs/research/cross-game-heroes.md section 9): a
-- module in mod/content (xgame_heroes.lua) hands M.add_set a fixed set
-- (templates, atlases, animation prefixes, sounds, a sound group, a string
-- prefix; optionally a lobby atlas, loaded on the map by M.load_lobby) after
-- install. A set uses the same private pass,
-- readers and tags as the crossbow and adds no Lua file, so M.id is the same.
-- Each set succeeds or fails on its own: a set that fails at a level takes
-- only its own templates back out and stays off for the session (set_list
-- drops it), and the crossbow never depends on a set. A set loads only from
-- the first level its hero is picked at (M.set_picker, TASK-443).
--
-- Not a sandbox (S291a-1, accepted): the private env and the empty data env
-- only keep names apart. The files are bytecode, so the one gate is that they
-- come from the Frontiers exe (xgame.from_frontiers + its allowlist). Never
-- compile a chunk from any other source, and never from bytes a peer sent.
--
-- Read once (S291a-4): every file is read once per session (per texture size
-- or locale for those) and its compiled chunk reused every level. The id
-- covers the bytes of CHUNKS, the animations and the menus, the files that
-- change what the simulation does. Not in it, presentation only and per
-- player: the three atlas tables (texture size), sounds.lua and the strings
-- of the current locale.
--
-- One source game per instance (TASK-446, docs/research/reverse-hero-ports.md
-- section 2 step 1): require() gives the Frontiers instance (the crossbow and
-- the Frontiers sets, KR1 its only host game). M.new(src) runs this file
-- again for another source game: its own state, files, reader (READERS),
-- host games (HOME_GAMES, as xgame_thunder.lua) and E:load / A:load wraps,
-- and no crossbow. src is a fixed table in a mod file, never from a packet,
-- save, level or the peer (C1); M.new checks it (check_source).
-- TASK-603: a source may carry towers (TOWER_PORTS + MENUS_FILE), added in
-- its host games as the crossbow is. The module makes the Origins one
-- (M.ORIGINS: the Bladesinger in KR1 and Frontiers levels) at install. Each
-- level, the outermost loader logs one "xgame towers:" line for all.
local log = require("mod.logger").get("XGAME")
local xlog = require("mod.logger").get("XSOUNDS")   -- TASK-506
local xgame = require("mod.content.xgame")
local xgame_buffs = require("mod.coop.xgame_buffs")
local xgame_upgrades = require("mod.content.xgame_upgrades")   -- TASK-614

local M = {}

-- This file's chunk (M.new runs it again) and its arguments: a source table
-- and the registry from M.new, or the module name when require runs it.
-- REG: one table shared by the module and every instance made from it.
-- taken: source names and TAGs in use (M.new refuses one in it); list: the
-- module, then each instance in the order M.new made them (M.instances).
local SELF = debug.getinfo(1, "f").func
local SRC, REG = ...
if type(SRC) ~= "table" then SRC, REG = nil, nil end
if type(REG) ~= "table" then REG = {taken = {}, list = {}} end

M.TAG = "krf__"
M.GAME = "kr2"                                   -- Frontiers' KR_GAME
M.ASSETS = "krf/_assets/kr2-desktop"

-- C1: the only Lua files run from the mount, in run (and hash) order. Keys
-- are the names Frontiers' chunks require them by.
M.CHUNKS = {
  {key = "components", file = "krf/all/components.lua"},
  {key = "templates", file = "krf/all/templates.lua"},
  {key = "game_scripts", file = "krf/kr2/game_scripts.lua"},
  {key = "game_templates", file = "krf/kr2/game_templates.lua"},
}
M.ANIMATIONS_FILE = "krf/kr2/data/game_animations.lua"
M.MENUS_FILE = "krf/kr2/data/tower_menus_data.lua"
M.SOUNDS_FILE = M.ASSETS .. "/sounds/sounds.lua"
-- TASK-614: the home star tree's module, run as the pass's "upgrades" and
-- hashed after CHUNKS (mod/content/xgame_upgrades.lua applies it).
M.UPGRADES_FILE = "krf/kr2/upgrades.lua"

-- The crossbow chain (name-translation.md section 1).
M.TEMPLATES = {
  "tower_crossbow", "arrow_crossbow", "multishot_crossbow",
  "mod_crossbow_eagle", "decal_crossbow_eagle_preview",
}
M.TOWERS = {"tower_crossbow"}
-- Lists of names that mean "the running game's towers", not templates to load.
-- TASK-443: also the enemy names a hero skips (invalid_templates: the alien's
-- abduction and drone) and the mods a hero's mod removes or keeps off
-- (remove_mods, bans: Van Helsing's relic and silence, the monkey god's palm).
M.NAME_LISTS = {excluded_templates = true, invalid_templates = true, remove_mods = true,
  bans = true}
-- A sound file name (TASK-443, security review): letters, digits, "_", "-",
-- "[" and "]" (Dante-01a.ogg, krf_toee_saitam_attack[op1].ogg), never ".",
-- "/", "\" or ":" before ".ogg". xgame.lua's allowlist pattern is the same.
-- TASK-641: one rule per source game, xgame.lua's OGG_NAMES (its ogg
-- allowlist rows have the same text; sound_file_ok). This is Frontiers'
-- (xgame.OGG_NAMES[1], the same text: test_t641_fields).
M.SOUND_FILE = "^[%w_%-%[%]]+%.ogg$"
M.MODIFIERS = {"mod_crossbow_eagle"}
M.ANIM_PREFIXES = {"shootercrossbow_", "crossbow_eagle_"}
M.SOUNDS = {"CrossbowTauntReady", "CrossbowEagle", "CrossbowTauntMultishoot",
  "CrossbowTauntEagle"}
M.STRING_PREFIX = "TOWER_CROSSBOW_"
-- base: the running game's template whose sprite 1 (the plot's terrain) the
-- tower takes. MENUS: every ported tower's menu, in the order added.
M.MENU = {type = "crossbow", from_type = "archer", from_level = 3, tower = "tower_crossbow",
  base = "tower_archer_1"}
M.MENUS = {M.MENU}
M.STRING_PREFIXES = {"TOWER_CROSSBOW_"}
-- TASK-617: string prefixes whose keys go in tagged (a port's string_tags).
M.STRING_TAGS = {}
-- TASK-620: sprite frame names copied templates name tagged (a port's frame_tags).
M.FRAME_TAGS = {}
-- TASK-632 r2 (design, cross-game-towers.md "Rulings on the researcher's gap
-- table", C0): GUARD[class][host game], the flag names whose bits a ported
-- ability of that class also picks with abroad, so it skips an enemy whose
-- own game guards it (finders test bits: band(e.vis.bans, vis_flags)).
-- Copies only abroad (a loader's towers never go into their own game);
-- home bits stay, guards are only added; F_BOSS stays in the home bans.
M.GUARD = {
  kill = {kr1 = {"F_INSTAKILL", "F_DISINTEGRATED"}, kr2 = {"F_INSTAKILL", "F_DISINTEGRATED"},
    kr3 = {"F_INSTAKILL", "F_DISINTEGRATED"}},
  stop = {kr1 = {"F_STUN"}, kr2 = {"F_STUN"}, kr3 = {"F_STUN"}},
  move = {kr1 = {"F_TELEPORT"}, kr2 = {"F_TWISTER"}, kr3 = {"F_TELEPORT"}},
}
-- Where a guarded check's vis_flags sit in a template: a list (index
-- needed) or one table (no index).
M.GUARD_AT = {attacks = {"attacks", "list"}, melee = {"melee", "attacks"},
  timed_attacks = {"timed_attacks", "list"}, ranged = {"ranged", "attacks"},
  aura = {"aura"}, modifier = {"modifier"}}
-- A port's guards, {template, at, index, class} each (check_port).
M.GUARDS = {}
-- W7f: the host games whose levels a hero set's guards (spec.guards, the
-- port guards' shape) apply in. Origins only: its golem and champion ban
-- F_INSTAKILL, its rolling bandersnatch F_STUN. Read at each level's
-- apply_set (KR_GAME), so a set's home-game templates are never changed.
M.SET_GUARD_GAMES = {kr3 = true}
-- TASK-635: a port's corpse_guards, templates whose update runs in
-- corpse_guard abroad (check_port).
M.CORPSE_GUARDS = {}
-- W9: the crossbow's bullets whose update runs in unit_guard (crossbow
-- loader only, add_templates).
M.UNIT_GUARDS = {"multishot_crossbow"}
-- TASK-484: the wheel places (game_gui_data tower_menu_button_places) a
-- ported build item may take, in order: top, then the lower corners. 1 and 2
-- are the home towers', 6-9 powers', rally's and sell's. An item is appended
-- to the wheel's list at the first place no item takes or covers, else with
-- no place (the TASK-479 pager, mod/ui/tower_pages.lua, gives it a slot or a
-- page), and marked _mp_xgame = SOURCE. Same slot order and overlaps as the
-- pager's SLOT_ORDER (1, 2 home) and CLASH.
M.WHEEL_PLACES = {5, 3, 4}
M.WHEEL_COVERS = {[6] = 1, [7] = 2, [8] = 4}   -- the barracks' rally at 8 sits on 4
-- TASK-641: which port takes which place is this plan's, never the order
-- ports land or loaders run in. Per host game and host line (level 3), every
-- planned port (TASK-481), {source KR_GAME, tower}: first those landed by
-- TASK-641 in the places they had, then the others in TASK-481 row order.
-- In a level, the plan's ports in this build whose loader puts towers into
-- this game (enabled) take, in plan order, the WHEEL_PLACES no native item
-- takes or covers; the ones past those places get none (the pager's). No
-- holes, and natives never move. A port that lands adds its row after the
-- landed ones, so the towers before it keep their places. A tower the plan
-- doesn't list takes a free place no planned one is due.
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
-- ref = a KR1 frame of the same atlas: its ref_scale is the scale to use.
-- ref_kro (TASK-505): the Origins frame used when ref is not loaded (an
-- Origins level; all/game.lua and all-desktop are KR1's, so the same scale).
M.ATLASES = {
  {file = "go_towers", ref = "archer_tower_0001", ref_kro = "archer_towers_0001", tag = false,
    stems = {"CossbowHunter_", "CrossbowHunterDecalDotted", "proy_crossbow_special"}},
  {file = "gui_common", ref = "main_icons_0001", ref_kro = "main_icons_0005", tag = true,
    stems = {"main_icons_0025", "special_icons_0028", "special_icons_0029"}},
  {file = "gui_portraits", ref = "info_portraits_towers_0001", tag = true,
    stems = {"info_portraits_towers_0009"}},
}

-- TASK-641: the fields of a tower port (the specs below: the module's
-- TOWER_PORTS and each source's), one name and one meaning each. check_port
-- checks every port, the module's at install too: fixed shapes, plain names
-- (letters, digits, "_"), nothing built from file data.
-- Required:
--   templates, anim_prefixes, sounds, string_prefixes   lists of names
--   menu = {type, from_type, from_level, tower, base}: type, the tower's
--     wheel; from_type, the source menu's line, which holds the build item
--     at from_level, and the host line unless hosts names another; base, the
--     host line's first tower, whose sprite 1 (the plot terrain) it takes.
--   atlases = {{file, ref, ref_kro?, tag, stems, shared?}, ...}: the frames
--     whose names start with a stem, loaded as TAG .. name when tag is true.
-- Optional:
--   unused_deps  templates a copied one names that are never made abroad
--   modifiers    some of templates: the copied mods and auras visual_mirror's
--                tower = specs ask modifier_names() for (its gate)
--   menu.hosts   {[host KR_GAME] = {from_type, base}}: a host whose line and
--                base have other names, both ways: into Origins (dwaarp:
--                kr3 = rock_thrower) and from it (entwood, druid: from_type
--                rock_thrower, kr1 and kr2 = engineer); its keys are some of
--                the source's host games
--   string_tags  some of string_prefixes: keys (and the tower's i18n_key and
--                wheel text) that go in tagged, a host has them for another thing
--   sound_tags   some of sounds: ids that go in tagged; this port's templates
--                and its source's scripts (sound_proxy) name the tagged id
--   host_sounds  some of sounds, none tagged: ids that go in only where the
--                running game has none of that id, else the host's def plays
--   sound_defs   {{id, files, source_group, gain, loop}, ...}: defs of some
--                of sounds that the source defines only in a file never run
--                (Origins' sounds/extra.lua); its sounds file's def wins;
--                files by the source's own ogg rule, an id in one port only
--   template_tags some of templates, not the tower: copied as name .. "__"
--                .. tag (a host has a template of that name); every copied
--                template's strings naming one are renamed (live_template)
--   frame_tags   still sprite frames (stems of a tag = true atlas): every
--                copied template's sprites and particle systems naming one
--                name TAG .. frame (loader-wide: the names are exact)
--   anim_tags    animation frame prefixes (each meets a tag = true atlas
--                stem): this port's animations (its anim_prefixes and
--                sprite_tags keys) on one read the tagged frames
--   sprite_tags  sprite prefixes whose animation keys (prefix .. "_") a host
--                has too: they go in under TAG .. key, and this port's
--                templates' sprites on that prefix (or with no prefix and a
--                name starting prefix .. "_") read those
--   guards       {{template, at, index, class}, ...} (TASK-632): a check of
--                one of templates (GUARD_AT) whose vis_flags also take the
--                running game's GUARD[class] bits; one that doesn't resolve
--                turns its port off at install
--   polymorph_flyers {mod, sheep} (TASK-639), two of templates: each level,
--                every enemy template of the running game with F_FLYING
--                and no F_POLYMORPH ban turns into sheep (mod's
--                polymorph.custom_entity_names names the source's own only)
--   corpse_guards some of templates (TASK-635): each one's update takes
--                dead enemies (Frontiers' necromancer_aura); abroad it runs
--                in corpse_guard, so no host boss corpse and no corpse whose
--                own script still runs is taken; a template with no update
--                turns its port off at install
--   atlas shared stems (some of that atlas's stems, tag false): frames a host
--                may hold under the same name, same art: ours go in only
--                where the name is free (a host that lacks them gets ours),
--                the host's are never replaced
-- The same name on both sides, frames and sounds alike: a tagged copy
-- (string_tags, sound_tags, frame_tags, anim_tags, sprite_tags, a tag = true
-- atlas) when the host's is other art or another sound, or one host lacks
-- it, and our own data or scripts name it; the host's (shared, host_sounds)
-- when it is the same file in every game that has it, or engine code shared
-- by all games names it literally, so no tag can reach it. Wheel places:
-- WHEEL_PLAN.
-- TASK-491 (port plan TASK-481 T1): Frontiers' templar on the barracks line,
-- offered whenever the loader is on (TASK-484's test-only tower until now):
-- 2 templates, no scripts of its own; revive and mod_blood are the shared
-- engine's, their sync is TASK-487's. Names checked on the real files.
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
-- TASK-637 (port plan TASK-481 rows 21 and 23): Frontiers' Battle-Mecha on
-- the artillery line of KR1 and Origins levels. Names from the real 2026
-- files: 6 templates; tower_mech makes one soldier_mecha (kr2 game_scripts
-- tower_mech.update) that walks to the barracks rally and fires bomb_mecha,
-- missile_mecha and oil_mecha. mod_slow_oil, the fx, bomb, ps_missile and
-- scripts.missile are the shared all/ ones. No template, animation key,
-- string or mech frame name clashes with KR1's or Origins'. The build and
-- power icons and the portrait load tagged; the rally, sell and check icons
-- are the host's. RocketLaunchSound, BombExplosionSound: all three games.
-- menu.hosts: Origins' artillery line is rock_thrower (kr3 game_templates).
-- shared: the shared fx's frames (explosion_fragment_, explosion_air_,
-- particle_smokelet): KR1's go_towers has them, Origins' none; their
-- animation keys likewise (add_animations adds only missing keys).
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
-- TASK-623 (port plan TASK-481 rows 3 and 8): Frontiers' dwaarp on the
-- artillery line of KR1 and Origins levels. Names from a funck closure walk
-- of the real 2026 files: 8 templates; lava, mod_lava, mod_slow_dwaarp and
-- mod_shock_and_awe are the shared all/templates.lua's, in every game. No
-- template or animation key clashes with KR1's or Origins'. The build and
-- power icons and the portrait load tagged.
-- menu.hosts: the line and base a host game names otherwise (Origins'
-- artillery is rock_thrower, tower_rock_thrower_1).
-- An atlas's shared stems: frames a host may already hold under the same
-- name and art (Origins' clobber smoke and hit decals; the lava burn's
-- fire_*, which KR1 has on one level's atlas only): ours go in only where
-- the name is free.
-- guards (r2, research A2, rulings C0 and R1): the drill (attacks.list[3],
-- KRF GT:1568, picked by the tower's find_foremost_enemy twice); the drill
-- bullet has no check of its own) is a kill. Frontiers guards it with
-- F_DRILL; Origins' twilight golem and shadow champion ban F_INSTAKILL only.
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
-- TASK-622 (port plan TASK-481 rows 5 and 10): Frontiers' Tribal
-- Axethrowers (totem) on the archer line of KR1 and Origins levels. Names
-- from a funck closure walk of the real 2026 files: 6 templates; the
-- silence's bans (Frontiers' shaman and Xerxes mods) are a name list, and
-- the mods' scripts are the shared all/scripts.lua's. No template,
-- animation key or tower frame name clashes with KR1's or Origins'.
-- Origins' go_decals has weakness_big_* and weakness_small_* of its own:
-- those frames load tagged, and so does their animations' frame prefix
-- (anim_tags). AxeSound and the GUI sounds are in all three games. The
-- build and power icons and the portrait load tagged.
-- modifiers: the copied auras and mods visual_mirror's totem specs name
-- (tower = "tower_totem"); its gate reads them (modifier_names).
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
-- TASK-624 (port plan TASK-481 rows 4 and 9): Frontiers' archmage on the
-- mage line of KR1 and Origins levels. Names from a funck closure walk of
-- the real 2026 files: 6 templates, the scripts Frontiers' kr2
-- game_scripts.lua (tower, twister) or the shared all/scripts.lua's;
-- pop_zapow, fx_enemy_desintegrate and fx_unit_explode are in all three
-- games (the host's). No template, animation key or other frame name
-- clashes with KR1's or Origins'. Every Archmage* sound is Frontiers' only;
-- the twister's script literal ArchmageTwisterTravel goes in untagged, so
-- the plain sound_db finds it. The GUI icons and the portrait load tagged;
-- the check icons are the host's, as the paladin's.
-- anim_tags: the blast's bolt_blast_hit is states_small_0083-0096, which
-- KR1's go_towers has too: they load tagged and this port's animations read
-- them. guards (ruling R3, a lift holds and carries): the twister's tower
-- attack (attacks.list[2], kr2 game_templates.lua:1330) and its pick-up
-- aura (:951) skip an enemy the host bans F_STUN or its move bit on.
-- modifiers (TASK-674): the twister, so visual_mirror's twister spec (tower =
-- "tower_archmage") and target_sync's cast mute are on abroad (modifier_names).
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
-- TASK-621 (port plan TASK-481 rows 6 and 11): Frontiers' assassin on the
-- barracks line of KR1 and Origins levels. Names from a funck closure walk
-- of the real 2026 files: 2 templates, every script the shared
-- all/scripts.lua's (cloak, dodge, pickpocket: all/script_utils.lua, gold
-- through the host's, TASK-271); fx_coin_jump and pop_instakill are the
-- host's (all/templates.lua, the same in all three games). No template,
-- animation key or go_towers frame clashes with KR1's or Origins'; the
-- tower portrait and the build and power icons do: they load tagged.
-- host_sounds: Origins' extra.lua has AssassinGold (the pickpocket's sound,
-- the same assassin_gold.ogg). SOLDIER_ASSASSIN_RANDOM_1_NAME is in KR1's
-- and Origins' strings too, the same name ("Altair"): the host's.
-- guards (ruling R1): the sneak's instant kill (melee.attacks[3], KRF
-- GT:2264-2279, picked by all/script_utils.lua soldier_pick_melee_attack's
-- vis_flags test) skips Origins' twilight golem and shadow champion.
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
-- TASK-635 (port plan TASK-481 rows 20 and 22): Frontiers' necromancer on
-- the mage line of KR1 and Origins levels. Names from a funck closure walk
-- of the real 2026 files: 11 templates, scripts Frontiers' or the shared
-- all/scripts.lua's; mod_pestilence, pop_sishh, decal_tween, decal_timed and
-- the shared anims and frames they use (poison_*, states_*, pop_*) are in
-- all three games. The skeletons come from the aura (host spawns, TASK-413),
-- the death rider from the tower's barrack, as at home.
-- template_tags: KR1 has an enemy bolt_necromancer (kr1 GT:8487) and its
-- fx_bolt_necromancer_hit (GT:452); ours go in renamed.
-- sprite_tags: KR1's anim keys bolt_necromancer_idle/_flying/_hit are its
-- enemy bolt's (prefix necromancer_bolt); ours go in tagged.
-- anim_tags: KR1's go_enemies_common has skeleton_* and skeleton_warrior_*
-- frames (its enemy skeletons); the skeletons' frames load tagged.
-- frame_tags: the bolt trail's proy_Necromancer_particle loads tagged, as
-- Frontiers' dracolich set loads it untagged (xgame_heroes.lua).
-- corpse_guards: the aura raises skeletons from corpses and has them
-- removed next tick; abroad it takes no boss corpse and none whose own
-- script still runs (KR1's 13 and Origins' 5 bosses that lack the
-- F_SKELETON ban Frontiers' bosses carry).
-- The allowed_templates of death_rider_aura name two hero summons that are
-- never made by this tower (unused_deps).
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
-- The towers ported beside the crossbow, added to its lists at install
-- (add_ports). An M.new instance has its source's (TASK-603), or none.
M.TOWER_PORTS = {M.TEMPLAR, M.MECH, M.DWAARP, M.TOTEM, M.ARCHMAGE, M.ASSASSIN,
  M.NECROMANCER}
-- Templates a copied one names that are never made abroad, so not copied
-- (missing_deps skips them). A port adds its own (add_ports).
M.UNUSED_DEPS = {}

-- TASK-603 (port plan TASK-481 rows 12 and 16, H2): Origins' Bladesinger on
-- the barracks line of KR1 and Frontiers levels, from the Origins instance
-- (M.ORIGINS). Names from a funck closure walk of the real 2026 files:
-- 3 templates; fx_soldier_barrack_revive is named only by revive.fx, and
-- revive is off (disabled in Origins' soldier_barrack_1, a star upgrade
-- turns it on: F4), and its frames are hero_priest_revive_*, Frontiers'
-- priest's. MeleeSword, DeathEplosion and the GUI sounds are in all three
-- games. No template, animation key or frame name clashes with KR1's or
-- Frontiers'; the tower portrait and GUI icons load tagged.
-- TASK-603 follow-up (TASK-614 step 3): the host's Origins barracks 4 and 5
-- (kr3/upgrades.lua patch_templates) put mod_moon_forged_blades_blade on
-- soldier_blade's attacks 1-3 and clear its revive.disabled (revive.fx =
-- fx_soldier_barrack_revive); both carried so the class applies abroad. The
-- fx's animation reads hero_priest_revive_0001-0017, which Frontiers'
-- priest has in go_hero_priest: ours load tagged (anim_tags). A damage mod
-- and a revive of our own soldier: no kill, stop or move guard. The revive
-- roll is the host's (combat_events TASK-245, SU.y_soldier_revive).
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
-- TASK-617 (port plan TASK-481 rows 13 and 17): Origins' arcane archer on
-- the archer line of KR1 and Frontiers levels. Names from a funck closure
-- walk of the real 2026 files: 12 templates, the scripts Origins' or the
-- shared all/scripts.lua's; no template, animation key or frame name
-- clashes with KR1's or Frontiers', and every archer_arcane_* frame is
-- named. ArrowSound and the GUI sounds are in all three games. The
-- portrait and GUI icons load tagged.
-- string_tags: string_prefixes whose keys go in tagged (M.TAG .. key), as
-- does the tower's i18n_key and its wheel's text: KR1's arcane wizard has
-- TOWER_ARCANE_NAME, _DESCRIPTION, ... (i18n_key "TOWER_ARCANE").
-- TASK-617 follow-up (TASK-614 step 3): the host's Origins archers 5
-- (kr3/upgrades.lua patch_templates, bloodletting shoot) adds
-- mod_blood_elves to arrow_arcane, _burst and _slumber; carried so the class
-- applies abroad. A bleed (its base mod_blood and fx_bleeding are in
-- all/templates.lua): no kill, stop or move guard. Its chance is the host's
-- (combat_events TASK-445b, TPM_ROLL_PINS).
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
-- TASK-626 (port plan TASK-481 rows 15 and 19): Origins' wild magus on the
-- mage line of KR1 and Frontiers levels. Names from a funck closure walk of
-- the real 2026 files: 10 templates, the scripts Origins' or the shared
-- all/scripts.lua's; no template, animation key, string or frame name
-- clashes with KR1's or Frontiers', but the portrait (loads tagged).
-- mod_teleport_wild_magus (the bolt's alter_reality_mod) and
-- pop_crit_wild_magus are only made with the star upgrades
-- mage_el_alter_reality and mage_el_empowerment (see below).
-- The ward picks F_SPELLCASTER enemies only: Frontiers flags 11, KR1 none.
-- TASK-626 follow-up (TASK-614 step 3 review r3): the host's Origins tree
-- now reaches the home UP abroad, so tower_wild_magus.update (kr3
-- game_scripts :737-748) makes them at run time: mages 4 (empowerment)
-- pop_crit_wild_magus (frame elven_pops_0024), mages 5 (alter reality)
-- mod_teleport_wild_magus (fx_teleport_orange, frames
-- mage_teleport_orange_big_*); uncarried, sys.pops and bolt.update indexed a
-- nil entity on the host. All carried. The teleport moves an enemy: guard
-- `move` (the arcane wizard's); the joiner gets it as a host tpm event
-- (combat_events TPM_TEMPLATES).
M.WILD_MAGUS = {
  templates = {"tower_wild_magus", "bolt_wild_magus", "ray_wild_magus", "mod_eldritch",
    "mod_ward", "eldritch_enemy_decal", "fx_eldritch_explosion", "fx_ray_wild_magus_hit",
    "fx_wild_magus_hit", "ps_bolt_wild_magus", "pop_crit_wild_magus", "mod_teleport_wild_magus",
    "fx_teleport_orange"},
  -- TASK-653: visual_mirror's mod_ward row (tower = "tower_wild_magus") asks
  -- modifier_names() for it, so the joiner gets the host's wards abroad.
  -- Not in command_exec's TOWER_MODIFIERS (an enemy mod): no tower buff.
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
  -- The ipad go_decals stores mage_wild_silence_decal_0001 as an alias of
  -- mage_wild_silence_decal (fullhd: two frames), so the decal stem has no "_".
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
-- TASK-638 (port plan TASK-481 rows 30 and 31): Origins' druid henge on the
-- artillery line of KR1 and Frontiers levels. Names from a funck closure
-- walk of the real 2026 files: 18 templates, none in KR1 or Frontiers. The
-- bear's update makes its six spawn and death fx by name concat
-- ("fx_druid_bear_spawn_" .. n), so they are listed by hand. No animation
-- key or frame name clashes; the portraits and GUI icons load tagged, the
-- check and rally icons are the host's. Origins' wheel for it is
-- rock_thrower (menu from_type); the hosts' line is engineer (menu.hosts).
-- sound_defs: SoldierDruidBearRallyChange (rally and the nature buy) is only
-- in Origins' sounds/extra.lua, never run. modifiers: mod_druid_sylvan, so
-- visual_mirror's spec (tower = "tower_druid") is on abroad. No guards: no
-- check of its templates kills, stops or moves (no F_INSTAKILL, F_STUN,
-- F_TELEPORT pick). The bear is a barracks soldier (TASK-413's rule).
-- shared: the boulder's explosion frames (artillery_thrower_explosion_*,
-- fx_rock_explosion) are the entwood's too (TASK-625), same file and art:
-- the port listed second must not load them again (frame collides).
-- TASK-614: the host's Origins rocks tree (kr3/upgrades.lua patch_templates,
-- stone_el_druid_shocking_impact) puts mod_shocking_impact on the boulder;
-- uncarried, the needs check drops every Origins class to 0 abroad. A slow
-- (kr3 GT :16810, mod_slow): no kill, stop or move guard.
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
-- TASK-625 (port plan TASK-481 rows 14 and 18): Origins' Weirdwood
-- (tower_entwood) on the artillery line of KR1 and Frontiers levels. Names
-- from the real 2026 files (kr3 game_templates :3921, game_scripts
-- tower_entwood :1455): 14 templates; rock_1, bomb and the scripts are
-- Origins' or the shared all/scripts.lua's. No template, animation key or
-- string clashes with KR1's or Frontiers'. Origins' wheel for it is
-- rock_thrower (menu from_type); the hosts' line is engineer (menu.hosts).
-- Frames that load tagged, as a host has frames of those names (Frontiers'
-- dwaarp: EarthquakeTower_*; fire_* in Frontiers' go_towers and KR1's
-- go_enemies_torment): frame_tags (the clobber decals' still sprites) and
-- anim_tags (the frame prefixes of the clobber smoke and the burn).
-- sprite_tags: the burn's sprite prefix, whose animation keys (fire_small,
-- fire_medium, fire_large) the hosts have too: Origins' go in tagged.
-- modifiers: mod_clobber, so visual_mirror's spec (tower = "tower_entwood")
-- is on abroad (modifier_names). shared: the boulder's explosion frames
-- (artillery_thrower_explosion_*) are the druid's too, same file and art:
-- in whichever list order, the second port must not load them again.
-- TASK-614: mod_shocking_impact as the druid's (Origins' rocks tree).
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
      -- W18-02: rodOfDragonfire_explosion also shop_kro_rod_dragon_fire's.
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
-- TASK-627 (port plan TASK-481 rows 24 and 25): Origins' Golden Longbows
-- (silver) on the archer line of KR1 and Frontiers levels. Names from a
-- funck closure walk of the real 2026 files: 13 templates, the scripts
-- Origins' or the shared all/scripts.lua's; no template, animation key,
-- frame or string key (TOWER_SILVER_*) clashes with KR1's or Frontiers'.
-- pop_crit (a crit's pop) is each running game's own. The portrait and GUI
-- icons load tagged. TowerGoldenBowFlareHit's file has a "." (v2.5): the
-- second row of xgame.ORIGINS_OGG_NAMES (TASK-641) takes it.
-- TASK-614: the host's Origins archers 5 (archer_el_bloodletting_shoot) put
-- mod_blood_elves on arrow_silver, _long, _mark and _mark_long: carried as
-- the arcane's (the same template), so it holds with the arcane off alone.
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
-- TASK-631 (port plan TASK-481 rows 28 and 29): Origins' high elven mage on
-- the mage line of KR1 and Frontiers levels. Names from a funck closure walk
-- of the real 2026 files: 15 templates, the scripts Origins' or the shared
-- all/scripts.lua's; no template, animation key or frame name clashes with
-- KR1's or Frontiers' (decal_flying_shadow, the bolts' and sentinel's
-- shadow, is in all three games: the host's). timelapse_enemy_decal draws a
-- deep copy of the enemy's own render. The portrait and GUI icons load
-- tagged; its strings are in no host game.
-- modifiers: visual_mirror's mod_timelapse spec (tower = "tower_high_elven")
-- is on abroad only through modifier_names().
-- TASK-614 (as the wild magus's follow-up): the host's Origins tree reaches
-- the home UP abroad, so bolt_elves.update (kr3 game_scripts :15283-15296)
-- makes at run time: mages 4 (empowerment) pop_crit_high_elven, mages 5
-- (alter reality) the bolts' alter_reality_mod mod_teleport_high_elven
-- (fx_teleport_blue, frames mage_teleport_lightBlue_big_*). All carried; the
-- teleport moves an enemy: guard `move`; the joiner gets it as a host tpm
-- event (combat_events TPM_TEMPLATES).
-- Ruling R3 (docs/design/cross-game-towers.md, Timelapse): guard `stop` on
-- the timelapse spell (tower attacks[2], kr3 game_scripts :850 picks with its
-- vis_flags) and on mod_timelapse (its queue checks modifier vis_flags,
-- :16316): abroad, an enemy that bans the host's F_STUN is skipped.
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
-- TASK-628 (port plan TASK-481 rows 26 and 27): Origins' Forest Keepers on
-- the barracks line of KR1 and Frontiers levels. Names from a funck closure
-- walk of the real 2026 files, plus decal_eerie_root_1 and _2, which the
-- eerie garden's insert names by concatenation (kr3 game_scripts
-- aura_forest_eerie.insert). The circle's modifier.bans name Origins enemy
-- mods (a NAME_LISTS key, never made). fx_soldier_barrack_revive as the
-- blade's. No template, animation key or frame name clashes with KR1's or
-- Frontiers'; the tower portrait (info_portraits_towers_0006 is KR1's and
-- Frontiers' too) and GUI icons load tagged. modifiers: the eerie garden and
-- its two mods (visual_mirror's tower = "tower_forest" specs, TASK-445b).
-- One sound file is kr3_sfx_forestkeeper_ancientoakspear_LOW_v1+3db.ogg
-- (Origins' ogg rule, ORIGINS_OGG_NAMES).
-- TASK-614: the host's Origins barracks 4 (kr3/upgrades.lua patch_templates)
-- put mod_moon_forged_blades_forest on soldier_forest's attacks: carried (a
-- damage mod, no guard). Barracks 5 clears its revive.disabled (revive.fx =
-- fx_soldier_barrack_revive, the blade's carry); with the blade off alone
-- the 614 applier finds it uncarried ("needs") and applies no Origins home
-- upgrade that session (safe: no run-time create of a missing template).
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
-- The Origins source (M.new): its towers go into KR1 and Frontiers levels,
-- never Origins' own (HOSTS never holds GAME). Made and installed by the
-- module's install (install_origins).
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

-- TASK-604 (port plan TASK-481 rows 32 and 33, H3): KR1's paladin on the
-- barracks line of Frontiers and Origins levels, from the KR1 instance
-- (M.KR1). Names from a funck closure walk of the real 2026 files: 4
-- templates, every script the shared all/scripts.lua's; mod_poison_giant_rat
-- (KR1's) is only in the healing mod's bans, a name list. No template,
-- animation key or frame name clashes with Frontiers' or Origins'. The
-- build and power icons and both portraits do: they load tagged. The check
-- icons (main_icons_0019, special_icons_0020) are the same in all three
-- games' menus, so the host's.
-- MeleeSword, DeathEplosion and the GUI sounds are in all three games.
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
-- TASK-620 (port plan TASK-481 rows 36 and 37): KR1's musketeer on the
-- archer line of Frontiers and Origins levels (M.KR1). Names from a funck
-- closure walk of the real 2026 files: 7 templates, the scripts KR1's
-- kr1/game_scripts.lua (tower) or the shared all/scripts.lua's; pop_aack,
-- pop_headshot, fx_rifle_smoke, fx_smoke_bullet, fx_blood_splat,
-- decal_bomb_crater and fx_explosion_water are in all three games (the
-- host's). No template, animation key or other frame name clashes with
-- Frontiers' or Origins'. ShotgunSound, SniperSound and ShrapnelSound are
-- in all three games (the same files). The GUI icons and the portrait load
-- tagged; the check icons are the host's, as the paladin's.
-- frame_tags: frames of go_towers that copied templates' sprites name and
-- that the host may have or lack (bullet and bombs_0007: Frontiers has both,
-- Origins neither): loaded tagged, and those sprites name the tagged frame.
-- W26C-02: Origins' kr3 game_animations has no fx_rifle_smoke and no
-- smoke_bullet key and no frames for them, so its fx_rifle_smoke and
-- fx_smoke_bullet never ended (A:fn nil, sprite.runs never reaches
-- timed.runs): 600+ immortal fx on KRO L15. KR1's keys fill the missing
-- ones (add_animations), the frames go in shared (Frontiers keeps its own).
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
-- TASK-630 (port plan TASK-481 rows 38 and 39): KR1's rangers on the archer
-- line of Frontiers and Origins levels. Names from a funck closure walk of
-- the real 2026 files: 5 templates, the scripts KR1's game_scripts.lua's
-- (tower_ranger, aura_ranger_thorn, mod_thorn) or all/scripts.lua's. Its
-- frames (shooters, druid, thorns, archer_tower_0005) are in no Frontiers or
-- Origins atlas, so no frame_tags; the arrow and poison bubbles are the
-- host's own (same names and animations in all three games). The build and
-- power icons and the portrait load tagged; KRF and KRO have no
-- TOWER_RANGERS_ string. archer_precision (star upgrade) is not in the
-- host's upgrades: off.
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
-- TASK-629 (port plan TASK-481 rows 34 and 35): KR1's barbarian on the
-- barracks line of Frontiers and Origins levels (M.KR1). Names from a funck
-- closure walk of the real 2026 files: 3 templates, the scripts KR1's
-- kr1/game_scripts.lua (soldier power upgrade, axe insert) or the shared
-- all/scripts.lua's; decal_tween, fx_blood_splat, fx_splash_small and the
-- pops are in all three games (the host's). No template, animation key or
-- frame name clashes with Frontiers' or Origins'; the axe's miss decal is
-- the go_decals frame decal_axe. AxeSound and the GUI sounds are in all
-- three games (the same files). The GUI icons and both portraits load
-- tagged; the check icons are the host's, as the paladin's.
-- Strings: SOLDIER_BARBARIAN_NAME is in all three games, so only the
-- random names (info.random_name_format) are added.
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
-- TASK-632 (port plan TASK-481 rows 40 and 41): KR1's arcane wizard on the
-- mage line of Frontiers and Origins levels (M.KR1). Names from a funck
-- closure walk of the real 2026 files: 8 templates, the scripts KR1's
-- kr1/game_scripts.lua (tower update, both ray mods) or the shared
-- all/scripts.lua's (tower_mage, ray_simple, aura_apply_mod, mod_teleport;
-- there under kr2 and kr3 too); pop_zap_arcane, fx_enemy_desintegrate and
-- mod_teleport are in all three games (the host's). No template or other
-- animation key clashes with Frontiers' or Origins'. The death fx's
-- desintegrate_enemy_big and _air_small are not in Frontiers (only _small)
-- and none is in Origins: their KR1 copies fill the missing keys (a host
-- key stays the host's). The GUI icons and the portrait load tagged; the
-- check icons are the host's, as the paladin's. Its strings go in tagged
-- (string_tags): Origins' arcane archer has TOWER_ARCANE_NAME and others.
-- anim_tags: frame prefixes whose frames load tagged, as a host has frames
-- of those names (Frontiers' states_big_0001-0010, its own copies), and the
-- picked animations on them name the tagged frames (as a set's anim_tags).
-- guards (r2, rulings R1 and R3): the death ray (attacks.list[2], KR1
-- game_templates.lua:1271) is a kill: Origins guards its twilight golem and
-- shadow champion with an F_INSTAKILL ban only. The teleport is a move in
-- its attack (:1280), aura (:9112) and mod (:9781): Frontiers' F_TWISTER.
-- TASK-632 follow-up (TASK-614 step 3): mod_arcane_shatter and
-- mod_slow_curse are the mods KR1's mage upgrades 2 and 5 put on ray_arcane
-- (kr1/upgrades.lua:117, :138, patch_templates); carried so the host's mage
-- tree applies abroad. A damage mod and a slow: no kill, stop or move guard.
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
-- TASK-634 (port plan TASK-481 rows 44 and 45): KR1's tesla on the
-- artillery line of Frontiers and Origins levels (M.KR1). Names from a funck
-- closure walk of the real 2026 files: 6 templates, the scripts KR1's
-- kr1/game_scripts.lua (tower, ray, aura) or the shared all/scripts.lua's
-- (mod_dps, mod_track_target); pop_bzzt is in all three games (the host's);
-- enemy_spectral_knight is only in excluded_templates, a name list. No
-- template, animation key, frame (every exe atlas) or string clashes with
-- Frontiers' or Origins'. Build and power icons and the portrait load
-- tagged; the check icons are the host's, as the paladin's.
-- menu.hosts: Origins' artillery line is rock_thrower, its base
-- tower_rock_thrower_1. sound_tags: TeslaAttack (the shot, played by the
-- tower's script) is a Frontiers id too (other sound), Origins lacks it.
-- modifiers: the overcharge mod, so visual_mirror's mod_tesla_overcharge
-- spec (tower = "tower_tesla", TASK-485) is on abroad (xtower_live).
-- Each chain bounce is the host's find_nearest_enemy pick and its own
-- ray_tesla insert; the client's copy finds none (target_sync's cache).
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
-- TASK-633 (port plan TASK-481 rows 42 and 43): KR1's 500mm Big Bertha on
-- the artillery line of Frontiers and Origins levels (M.KR1). Names from a
-- funck closure walk of the real 2026 files: 5 templates, the scripts KR1's
-- kr1/game_scripts.lua (tower_bfg, bomb_cluster) or the shared
-- all/scripts.lua's (bomb, missile). pop_kboom, decal_bomb_crater, ps_missile
-- and the fx_explosion_* are in all three games (the host's). No template,
-- animation key or tower frame clashes with Frontiers' or Origins'. The
-- bombs' still frames are Frontiers' too and not Origins' (frame_tags);
-- KR1's bombs_0005 is an alias of bombs_0004, so that key loads with it.
-- BombShootSound, BombExplosionSound and RocketLaunchSound are in all three
-- games (the same files). GUI icons and the portrait load tagged; the check
-- icons are the host's. hosts: Origins' artillery line is rock_thrower.
-- W26C-02: Origins has none of the explosion_big, explosion_air and
-- explosion_fragment keys or frames, nor particle_smokelet (ps_missile), so
-- the bombs' and missile's fx never ended there (as M.MECH's, TASK-637):
-- KR1's keys fill the missing ones, the frames go in shared.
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
-- TASK-639 (port plan TASK-481 rows 46 and 47): KR1's sorcerer on the mage
-- line of Frontiers and Origins levels (M.KR1). Names from a funck closure
-- walk of the real 2026 files: 13 templates, the scripts KR1's
-- kr1/game_scripts.lua (tower, sheep) or the shared all/scripts.lua's; no
-- template or animation key clashes with Frontiers' or Origins'. The sheep
-- are enemies: only the host's polymorph makes them, and host_authority
-- sends them as it sends any enemy. pop_puff, pop_zap_sorcerer, the ground
-- hit fx and decal_flying_shadow are in all three games (the host's), so are
-- BoltSorcererSound, AreaAttack and DeathEplosion, and SOLDIER_ELEMENTAL_NAME
-- (the same text). The GUI icons and the portraits load tagged.
-- anim_tags: the polymorph fx frames states_small/big_0011-0021, which
-- Frontiers' go_towers also holds (Origins not): loaded tagged, exact stems
-- (the arcane wizard's take 0001-0010). sound_tags: PolymorphSound is
-- Frontiers' too (Origins lacks it). No guards (ruling R2(e)): the
-- polymorph honours each enemy's own F_POLYMORPH ban and list[2] bans
-- F_BOSS. polymorph_flyers: the running game's flyers turn into the flying
-- sheep (design X2a).
-- W26C-02: the elemental's hit fx_ground_hit (ground_hit_smoke) has no key
-- or frames in Origins, so it never ended there: KR1's key fills the
-- missing one, the frames go in shared.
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
-- The KR1 source (M.new): its towers go into Frontiers and Origins levels,
-- never KR1's own. Its files are the running exe's, mounted at kr1x/
-- (xgame.mount_kr1). Made and installed by the module's install
-- (install_kr1).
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

-- TASK-446: the Frontiers instance's source and host. HOME_GAMES nil: the
-- running exe's game (xgame.RUNNING_GAME, KR1), read on every call.
M.SOURCE = "frontiers"
M.HOME_GAMES = nil
-- TASK-505 (port plan TASK-481 T2, H1): the games whose levels get the
-- crossbow and the TOWER_PORTS towers: KR1 and Origins. The content sets,
-- the room and the lobby stay KR1's (home_game). An instance has none.
M.TOWER_GAMES = {kr1 = true, kr3 = true}
-- TASK-446 W0/W1: the games whose levels get this loader's picked hero sets
-- (sets_game), apart from the towers: the Frontiers module's in KR1 and
-- Origins levels (research w8b D). An instance's are its HOSTS. The room and
-- the lobby face stay KR1's (home_game).
M.SET_HOST_GAMES = {kr1 = true, kr3 = true}
-- TASK-446 W0 / TASK-703: the games apart from KR1 (home_game) where the
-- module's hero room page (load_room) loads too: Origins, whose 3-game
-- ring offers Frontiers' room (xgame_heroes.room_games). KRO's map holds
-- the ref, mapButtons_portrait_hero_0001 (W1). An instance has no room.
M.ROOM_HOST_GAMES = {kr3 = true}
-- TASK-446 W0 (low2g, research w8b section 4): the sets whose art this
-- process keeps loaded, over every loader (REG.list), before a set no player
-- fields at this level is let go (release_set). Two players field two heroes.
M.MAX_KEPT_SETS = 2
-- TASK-446 W0: the hero set modules the module hands to its instances
-- (register_hero_sets), by source name. Each is used once it is in the mod.
M.HERO_SET_MODULES = {kr1 = "mod.content.xgame_kr1_heroes", kro = "mod.content.xgame_kro_heroes"}
-- TASK-505: the shared all/scripts.lua defines these only when KR_GAME is
-- kr1 or kr2 (2026 decompile, its one `if IS_KR1 or IS_KR2` block), and
-- Frontiers' templates (run as kr2) name them. In an Origins level each reads
-- as an empty table in the pass, so it completes; no copied template uses one.
M.KR12_SCRIPTS = {abomination_explosion_aura = true, werewolf_regen_aura = true,
  mod_lycanthropy = true, enemy_lycan = true, user_item_atomic_bomb = true,
  decal_atomic_bomb_plane = true, atomic_bomb = true, user_item_atomic_freeze = true,
  user_item_freeze = true, user_item_dynamite = true}
-- TASK-719 (shop audit W17R-01 sections 2, 3 and 7; security SH-F3, SH-R2,
-- SH-R14): the shop items' content sets, One Kingdom only (shop.on: Classic
-- loads none), added by the module's install (shop.register_sets): krf into
-- this module, kro into the Origins instance. Fields beyond a hero set's:
-- always: picked at every level (no hero picks it), never let go by the low2g
--   cap, never in set_list / picked_list (the hero lists, the join's xs).
-- hosts: the KR_GAMEs whose levels take it (inside SET_HOST_GAMES).
-- frame_gate: before its templates go in, every frame their sprites,
--   animations and particles name must be in the image db, else the set is
--   off for the session with one line naming the frame: no template whose art
--   is missing ever goes in (no missing-frame error at draw). frame_remap:
--   a missing frame or animation of its own reads that prefix .. the name
--   when that is in (shop_kro_atlas' custom frames, SHOP_ATLAS_MODULE).
-- own_scripts: the set's pass runs SHOP_SCRIPTS_FILE as its "scripts" (as
--   kr2), so the KR1/KRF items keep their scripts in an Origins level, whose
--   all/scripts.lua skips them (KR12_SCRIPTS read empty there).
-- KR1's own levels have the KR1/KRF items' templates; they take the art only.
-- Origins' items have no art in any exe (audit 3): they need frame_remap.
M.SHOP_SCRIPTS_FILE = "krf/all/scripts.lua"
M.SHOP_ATLAS_MODULE = "mod.content.shop_kro_atlas"
M.SHOP_REMAP = "kro_vfx_"
-- W18-02 (SHOP-1/SHOP-3): Origins' item frames keep their own names
-- (teleport_decal_0001, elynia_ray), so SHOP_REMAP .. name is in no atlas.
-- Each row: a stem of the missing frame and the shop_kro_atlas frame it
-- draws with; the first row whose stem the name starts with counts.
-- shop.lend_custom puts that frame in under SHOP_REMAP .. name.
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
-- An xgame without SHOP_LEND (a test's stub): no stems, so add_set refuses
-- the art set ("bad atlas"); the rest of the file loads as before.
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
      -- W18-02: decal_elynia_ray's white core is Origins' own square_ffffff
      -- (KRO go_towers-1, the page rod's frames sit on); KR1/KRF lack it.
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
      -- The one Origins item frame any exe ships (audit 3).
      -- W18-02: tower_entwood loads it too (SHOP-1 "frame collides").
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

-- Readers of the other sources, by source name (or SOURCE.READER): xgame.lua
-- field names this file reads, mapped to that game's. Frontiers' are the
-- plain names. The KR1-tree reader (research step 2) comes in as kr1.
-- crop_page reads no file of its own (it runs after the reader's size).
M.READERS = {
  kro = {result = "origins_result", size = "origins_size", load_chunk = "origins_load_chunk",
    TEXTURE_SIZES = "ORIGINS_TEXTURE_SIZES", LOCALES = "ORIGINS_LOCALES",
    crop_page = "crop_page", OGG_NAMES = "ORIGINS_OGG_NAMES"},
  -- TASK-604: the running KR1 exe at kr1x/ (xgame.mount_kr1).
  kr1 = {result = "kr1_result", size = "kr1_size", load_chunk = "kr1_load_chunk",
    TEXTURE_SIZES = "KR1_TEXTURE_SIZES", LOCALES = "KR1_LOCALES", crop_page = "crop_page",
    OGG_NAMES = "KR1_OGG_NAMES"},
}
M.CHUNK_KEYS = {"components", "templates", "game_scripts", "game_templates"}

-- xgame as this instance reads it: names in map go to that game's field,
-- read on every access (a mount result comes later). A name not in map is
-- nil (S446-4), never Frontiers' field of that name.
local function reader_view(map)
  local X = xgame
  return setmetatable({}, {__index = function(_, k) return map[k] ~= nil and X[map[k]] or nil end,
    __newindex = function() error("reader is read-only", 0) end})
end

-- A source's name: its TAG without the "__" (kro__ -> kro).
local function source_name(tag)
  return type(tag) == "string" and tag:match("^(%l+%d*)__$") or nil
end

if SRC then
  M.SOURCE, M.TAG, M.GAME, M.ASSETS = source_name(SRC.TAG), SRC.TAG, SRC.GAME, SRC.ASSETS
  M.CHUNKS = {}
  for i, c in ipairs(SRC.CHUNKS) do M.CHUNKS[i] = {key = c.key, file = c.file} end
  -- TASK-603: a source with TOWER_PORTS has a menus file and adds its
  -- towers in its host games (TOWER_GAMES = HOSTS).
  M.ANIMATIONS_FILE, M.MENUS_FILE = SRC.ANIMATIONS_FILE, SRC.MENUS_FILE
  M.UPGRADES_FILE = SRC.UPGRADES_FILE                   -- TASK-614, optional
  M.SOUNDS_FILE = SRC.SOUNDS_FILE or M.ASSETS .. "/sounds/sounds.lua"
  M.TEMPLATES, M.TOWERS, M.MODIFIERS, M.ANIM_PREFIXES, M.SOUNDS, M.ATLASES = {}, {}, {}, {},
    {}, {}
  M.STRING_PREFIX, M.MENU, M.CROSSBOW = nil, nil, false
  M.MENUS, M.STRING_PREFIXES, M.TOWER_PORTS, M.TOWER_GAMES = {}, {}, SRC.TOWER_PORTS or {}, {}
  M.HOME_GAMES = {}
  -- TASK-446 W0: an instance's hero sets go into its host games, and their
  -- guards (spec.guards) apply there (the host's own enemies' bans).
  M.SET_HOST_GAMES, M.SET_GUARD_GAMES, M.ROOM_HOST_GAMES = {}, {}, {}
  for g in pairs(SRC.HOSTS) do
    M.HOME_GAMES[g] = true
    M.SET_HOST_GAMES[g], M.SET_GUARD_GAMES[g] = true, true
    if #M.TOWER_PORTS > 0 then M.TOWER_GAMES[g] = true end
  end
  M.WRAP_KEY = "_mp_xgame_" .. M.SOURCE .. "_original_load"
  -- TASK-641: one wheel plan for every loader, the module's.
  if type(REG.list[1]) == "table" then M.WHEEL_PLAN = REG.list[1].WHEEL_PLAN end
  xgame = reader_view(M.READERS[SRC.READER or M.SOURCE])
end
REG.taken[M.SOURCE], REG.taken[M.TAG] = true, true
if not SRC then REG.list[1] = M end            -- an instance: M.new adds it once made

M.installed = false
M.enabled = false
M.off_reason = nil
M.id = ""             -- handshake value: "" or "kr2#<12 hex>"
-- TASK-616: the module only: off because the One Kingdom's set holds
-- Origins and not Frontiers (frontiers_out); its instances run all the same.
M.out_of_session = false
-- TASK-636: the ports check_source left out of TOWER_PORTS, {name, reason}.
M.BUILD_OFF = SRC and SRC.PORTS_OFF or {}
-- TASK-636: ports off (port -> reason): port_off for the session (install),
-- level_off for this level only. base_len: every list of M as this file
-- made it, before add_ports (rebuild_ports). all_towers: every TOWERS name,
-- off or not. all_ports: every port, off or not (ports_all); after a
-- rebuild M.TOWER_PORTS holds the ports not off only, so every per-port
-- reader skips one that is off.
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
-- The buff-list line (TASK-298c): logged once the level is in, at info on the
-- first good level of the session, at debug after.
local buffs_logged, buffs_note = false, nil
local flyers_logged = false   -- TASK-639: the polymorph flyers line, info once
local copied = {}     -- name -> template this level added to KR1's db
-- A level load runs A:load() then E:load() (all/systems.lua level init). The
-- map screen calls E:load() alone (screen_map.lua:204, :3929), with no game
-- atlases loaded: that one is not a level and is skipped quietly.
local level_pending = false
-- Content sets (M.add_set), in the order added. Per set: spec, anim (picked
-- animations), assets_done, sounds_done, deps_checked, copied, picked,
-- sounds_readd (TASK-506: its sounds were in an old sound table).
local sets = {}
-- TASK-719: the shop sets' helpers (functions below) and session state:
-- scripts_fn (SHOP_SCRIPTS_FILE compiled once), art_said (the one line when
-- shop_kro_atlas did not register).
local shop = {}
-- Sound ids this loader added from Frontiers' sounds.lua (TASK-443): an id
-- two sets play (one owns it in `sounds`, the others list it in
-- `shared_sounds`) is the same Frontiers def, added once by whichever set
-- loads first. Any other id already in KR1's sound db collides.
local xsounds = {}
-- TASK-443: returns the names of the sets whose hero a player fields this
-- level (M.set_picker). A set loads its art, sounds and templates only once
-- picked, then keeps them for the session. nil: no set is picked.
local picker = nil
-- TASK-505, TASK-506: the S.sounds table this loader's ids (towers, sets)
-- went into; nil before the first. sound_db:init (a campaign switch,
-- fuse_switch.commit) makes new S.sounds and S.groups tables and keeps
-- S.sources, so every id goes in again (sounds_reset).
local sounds_db = nil
local towers_readd = false   -- TASK-506: the towers' sounds were in an old table
local checked_db = nil       -- TASK-506: the table check_sounds last logged at info

-- TASK-505: the running game (KR_GAME, read on every call) when its levels
-- get this module's towers (TOWER_GAMES), else nil.
local function tower_game()
  local g = rawget(_G, "KR_GAME")
  if M.TOWER_GAMES[g] == true then return g end
  return nil
end

-- TASK-641: a menu's wheel line and base template in the running game
-- (KR_GAME, read on every call): its hosts entry for that game, else its
-- own from_type and base. The build item is always read from the source's
-- menus under from_type.
local function host_line(menu)
  local h = type(menu.hosts) == "table" and menu.hosts[rawget(_G, "KR_GAME")] or nil
  if type(h) == "table" then return h.from_type, h.base end
  return menu.from_type, menu.base
end

-- TASK-603: true when this loader has towers: the crossbow's module, or an
-- instance whose source carries TOWER_PORTS.
local function towers_on()
  return M.CROSSBOW or (SRC ~= nil and #ports_all() > 0)   -- TASK-636: off ones too
end

local MAX_REASON_LEN = 80

-- First line of an error, at most MAX_REASON_LEN (C7). A path can hold the
-- user name with spaces (S291a-6), so everything from a drive letter or a
-- UNC "\\" up to the next quote or the end of the line is blanked, and a
-- chunk path Lua shortened to "..." up to its ":<line>:" (or the end).
local function short(err)
  local s = tostring(err):match("^[^\n]*")
  s = s:gsub("%.%.%.[^'\"]-(:%d+:)", "<path>%1")
  s = s:gsub("%.%.%.[^'\"]*", "<path>")
  s = s:gsub("\\\\[^'\"]*", "<path>")
  s = s:gsub("%a:[/\\][^'\"]*", "<path>")
  return s:sub(1, MAX_REASON_LEN)
end

-- A level-time error: fixed text plus a short reason, at error the first
-- time, at debug when the same line comes again (S291a-5).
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

-- TASK-617: the key a source string goes in under: tagged when it starts
-- with one of STRING_TAGS (the running game has the same key for another
-- thing), else the key itself.
local function string_key(k)
  return matches_any(k, M.STRING_TAGS) and M.TAG .. k or k
end

local function list_set(list)
  local set = {}
  for _, v in ipairs(list) do set[v] = true end
  return set
end

-- TASK-641: the name a copied template has in the running game's db: one
-- of a port's template_tags (the running game has its own of that name)
-- goes in as name .. "__" .. source ("bolt_necromancer__krf": a suffix, so
-- every check on a name's start reads it as before), any other its own.
local function tagged_template(name)
  for _, p in ipairs(M.TOWER_PORTS) do
    for _, n in ipairs(p.template_tags or {}) do
      if n == name then return name .. "__" .. M.TAG:sub(1, -3) end
    end
  end
  return name
end
-- The name a TEMPLATES entry has in the running game's db (tests, readers).
function M.live_template(name) return tagged_template(name) end

-- A data chunk compiled from one read per session. Returns fn, bytes.
local function data_fn(name)
  local c = data_fns[name]
  if c then return c.fn, c.data end
  local fn, data = xgame.load_chunk(name, M.MAX_DATA_BYTES)
  if not fn then return nil, data end
  data_fns[name] = {fn = fn, data = data}
  return fn, data
end

-- Runs a data chunk (a plain table) with no globals at all.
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

-- entity_db as Frontiers' chunks see it: the private db while the pass runs,
-- KR1's live db afterwards (their scripts create bullets and mods at run time).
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

-- sound_db as Frontiers' scripts see it (TASK-443w), or nil when no set has
-- sound_tags: a call naming a tagged id (a script's literal, the alien's
-- HeroAlienDiscoBounce) names the set's tagged copy; KR1's id stays KR1's.
-- Methods run on the real sound_db.
local function sound_proxy()
  local S, map = live.S, {}
  for _, set in ipairs(sets) do
    for _, id in ipairs(set.spec.sound_tags or {}) do map[id] = M.TAG .. id end
  end
  -- TASK-641: and every tower port's sound_tags.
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

-- TASK-629 r2: a source game's scripts award its own achievement ids
-- (AC:inc_check("AXE_RAINER"), kr1/game_scripts.lua:6827). An id the running
-- achievements module's data lacks makes A:get_data log an error on every
-- call (all/achievements.lua:65-70). The chunks get this proxy instead: a
-- string id the data (the module's own require, data.achievements_data)
-- doesn't hold is skipped silently; any other call goes to the real module.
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

-- One run of Frontiers' template files. Returns the private db.
-- keep (TASK-488 proposal, the hero room page): the pass's scripts keep
-- seeing the private db after the run (a hero's level_up and info on the
-- map look up Frontiers-only templates), never KR1's live db.
-- own_scripts (TASK-719, a shop set's): "scripts" is SHOP_SCRIPTS_FILE run
-- in the pass (as M.GAME), not the running game's; such a pass is never the
-- upgrades' kept pass (note_pass), which stays the towers' one.
local function run_pass(keep, own_scripts)
  local db = setmetatable({entities = {}, components = {}, last_id = 1},
    {__index = live.E})
  local pass = {db = db, loading = true}
  local shared = live.scripts()
  local loaded = {
    entity_db = make_entity_proxy(pass),
    scripts = setmetatable({}, {__index = function(t, k)
      local v = shared[k]
      if v == nil and M.KR12_SCRIPTS[k] then   -- TASK-505: an Origins level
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
    if not fn and name == M.ACH_MODULE then   -- TASK-629 r2
      loaded[name] = achievements_proxy(live.require(name))
      return loaded[name]
    end
    -- W22B-01 (BUG-22-2): a set's gs_defaults (KR1 Alleria's wildcat reads
    -- GS.difficulty_soldier_hp_max_factor, kr1 game_scripts :1044) back the
    -- running GS in a private view; writes go to the real GS, never defaults.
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
      xgame_upgrades.note_pass(M, pass, db, private_require, live)   -- TASK-614
    end
  end)
  pass.loading = keep == true
  if not ok then error("template pass: " .. tostring(err), 0) end
  for _, name in ipairs(M.TEMPLATES) do
    if type(db.entities[name]) ~= "table" then error("template missing: " .. name, 0) end
  end
  return db
end

-- Names of Frontiers-only templates a copied template refers to (not copied,
-- not in KR1): each would fail at run time with "template not found".
-- templates: the list walked (the crossbow's by default). allow (W10c,
-- optional): more names that are not missing (a set's unused_deps).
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

-- sound_tags (TASK-443w): points every string of a template (its
-- sound_events, sound fields) that names a tagged id at the tagged id.
-- TASK-641: above add_templates, which a port's sound_tags use too.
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

-- TASK-446 W0 (c): clears every string of a template that names one of
-- ids (a set's host_sounds the running game lacks), so S:queue(nil) plays
-- nothing and logs nothing (all/sound_db.lua:428). Returns how many.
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

-- TASK-641: one port's own tags on its own templates only (N625-1): a
-- sprite on a sprite_tags prefix, or with no prefix and a name that is one
-- of that prefix's keys (an fx's "bolt_necromancer_hit"), reads the tagged
-- animation keys; a string naming one of its sound_tags names the tagged id.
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

-- TASK-641: every string in the copied templates naming a template_tags
-- template (its template_name, a tower's bullet, a bullet's hit_fx) names
-- the renamed one (tagged_template); not in render nor a NAME_LISTS list.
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

-- TASK-639 (design X2a): a port's polymorph_flyers. Every enemy template of
-- the running game (the level's live db, host data only) with F_FLYING in
-- vis.flags and no F_POLYMORPH in vis.bans turns into the port's flying
-- sheep, as the source's own flyers do. Returns how many were added.
local function map_polymorph_flyers(db, pf)
  local band, n = require("bit").band, 0
  local fly, ban = rawget(_G, "F_FLYING"), rawget(_G, "F_POLYMORPH")
  local names = db.entities[pf.mod].polymorph.custom_entity_names
  -- S639-1: band only numbers (a bad flag or list: none added, logged).
  if type(names) ~= "table" or type(fly) ~= "number" or type(ban) ~= "number" then
    log.error("%s polymorph flyers: bad flags or names", M.SOURCE)
    return 0
  end
  for name, t in pairs(live.E.entities) do
    local vis = type(t) == "table" and t.enemy and t.vis
    if type(vis) == "table" and type(vis.flags) == "number" and type(vis.bans) == "number"
        and band(vis.flags, fly) ~= 0 and band(vis.bans, ban) == 0 then
      names[name] = tagged_template(pf.sheep)          -- S639-2: the db's name for it
      n = n + 1
    end
  end
  return n
end

-- TASK-635: corpse_guards. Frontiers' necromancer_aura takes any dead enemy
-- in range with no F_SKELETON ban late in its dead_lifetime and has it
-- removed next tick (kr2 game_scripts necromancer_aura.update,
-- all/systems.lua:1109); home bosses carry that ban, KR1's and most of
-- Origins' don't, so a host boss's death script would be cut. The wrapped
-- update runs the original in a coroutine of its own. Around each of its
-- steps, every dead enemy that is a boss (F_BOSS) or whose own main script
-- still runs (main_script.co, all/systems.lua:922-934) and has no
-- F_SKELETON ban gets one, and after the step (also when the step throws)
-- exactly those lose it again: no other corpse or bit is touched, and
-- outside the step the host's state is as it was.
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

-- W9: unit_guards. scripts.shotgun.update (all/scripts.lua) reads
-- store.entities[b.target_id] after each yield and indexes its .unit, so a
-- target with pos but no unit throws (KRO L10, :3169, culprit unknown).
-- The wrapped update runs the original in a coroutine of its own; before
-- each step, a target_id whose entity has no unit table is cleared, so the
-- bullet flies to b.to and misses as for a dead target. The first culprit
-- of a level (game.store is new per level, all/director.lua:470) is logged
-- once at info.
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

-- Runs the pass, fits the crossbow to KR1, then copies TEMPLATES into KR1's
-- db (nothing is copied when a check fails).
local function add_templates()
  local db = run_pass()
  for _, name in ipairs(M.TEMPLATES) do
    local key = tagged_template(name)            -- TASK-641
    if live.E.entities[key] then error("template collides: " .. key, 0) end
  end
  -- Terrain (cross-game-content.md 2.3): each tower takes its line's KR1
  -- base sprite, which fits every KR1 plot (TASK-484: per menu).
  for _, menu in ipairs(M.MENUS) do
    local _, base_name = host_line(menu)        -- TASK-641: the host's base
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
  -- Ruling 3 B1/S1 (TASK-298): Frontiers' name lists gain the running game's
  -- names for the same role (the eagle: KR1's barracks line). home and loaded
  -- are fixed here, never from a packet or the peer (S298a-1).
  -- apply also fills lists of private-db templates that are not copied
  -- (priest, minotaur): `added` counts them, the eagle count is its own.
  -- TASK-505: loaded is the running tower game, a TOWER_GAMES key (Origins:
  -- the blade and forest barracks).
  -- TASK-603: and the game of every other loader whose towers this level
  -- gets (towers_here: the Origins blade in KR1, so the eagle skips it).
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
  -- A portrait loaded tagged (it collides with a KR1 frame of the same name).
  local frame_tags = list_set(M.FRAME_TAGS)
  for _, name in ipairs(M.TEMPLATES) do
    local info = db.entities[name].info
    if type(info) == "table" and frame_loaded(M.TAG .. tostring(info.portrait)) then
      info.portrait = M.TAG .. info.portrait
    end
    -- TASK-617: a name whose strings went in tagged (the info bar reads
    -- i18n_key .. "_NAME", all-desktop/game_gui.lua:3107).
    if type(info) == "table" then
      local key = info.i18n_key or string.upper(name)
      if string_key(key .. "_NAME") ~= key .. "_NAME" then info.i18n_key = M.TAG .. key end
    end
    -- TASK-620: a still sprite whose frame loads tagged (FRAME_TAGS).
    local render = db.entities[name].render
    for _, s in ipairs(type(render) == "table" and type(render.sprites) == "table"
        and render.sprites or {}) do
      if type(s) == "table" and s.prefix == nil and frame_tags[s.name] then
        s.name = M.TAG .. s.name
      end
    end
    -- TASK-641: and a particle system's frame (TASK-635: the dracolich set
    -- loads proy_Necromancer_particle untagged).
    local ps = db.entities[name].particle_system
    if type(ps) == "table" and frame_tags[ps.name] then ps.name = M.TAG .. ps.name end
  end
  for _, p in ipairs(M.TOWER_PORTS) do tag_port(db, p) end   -- TASK-641
  tag_template_names(db)
  -- TASK-632 r2 (rulings C0, R1, R3): each port guard ORs its class's
  -- GUARD bits for the running game into that check's vis_flags. Only this
  -- pass's copies change, never the running game's templates.
  local bit = require("bit")
  for _, k in ipairs(M.GUARDS) do
    local path = M.GUARD_AT[k.at]
    local at = db.entities[k.template][path[1]]
    if path[2] then at = at[path[2]][k.index] end
    for _, f in ipairs(M.GUARD[k.class][tower_game()]) do
      at.vis_flags = bit.bor(at.vis_flags, rawget(_G, f))
    end
  end
  -- TASK-639: polymorph_flyers, the copied mod's flyer map (info once).
  for _, p in ipairs(M.TOWER_PORTS) do
    if p.polymorph_flyers then
      local say = flyers_logged and log.debug or log.info
      flyers_logged = true
      say("%s polymorph flyers +%d", M.SOURCE, map_polymorph_flyers(db, p.polymorph_flyers))
    end
  end
  -- TASK-635: corpse_guards, on this pass's copies only (a level runs
  -- here only abroad: apply_level, tower_game).
  for _, name in ipairs(M.CORPSE_GUARDS) do
    local s = db.entities[name].main_script
    s.update = corpse_guard(s.update)
  end
  -- W9: unit_guards, the crossbow's pass copies only.
  for _, name in ipairs(M.CROSSBOW and M.UNIT_GUARDS or {}) do
    local t = db.entities[name]
    local s = type(t) == "table" and t.main_script
    if type(s) == "table" and type(s.update) == "function" then
      s.update = unit_guard(s.update)
    end
  end
  for _, name in ipairs(M.TEMPLATES) do
    local key = tagged_template(name)            -- TASK-641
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

-- The page images for the picked frames on page a_name when cropped
-- (TASK-437): each frame cut into an image of its own, keyed by the frame's
-- name (as image_db:add_image keys one). Adds the cuts to images and the
-- frame -> key map to cuts. Returns bytes kept, page bytes. kind: "room"
-- for the hero room page's atlas (xgame.crop_page's larger cap), else nil.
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

-- TASK-641: true when a frame name (the atlas file's, untagged) is under one
-- of a tag = false atlas spec's shared stems: the host may hold it, same name
-- and art. W10c (TASK-704): or under a tag = true spec's tag_shared stems:
-- a port or set of this loader may hold its tagged copy, same file and art
-- (Origins' go_towers fire_*: the entwood port's, Vez'nan's, Phoenix's).
local function shared_frame(spec, name)
  if spec.tag == true then
    return type(spec.tag_shared) == "table" and matches_any(name, spec.tag_shared)
  end
  return type(spec.shared) == "table" and matches_any(name, spec.shared)
end

-- TASK-707: true when the running game has no atlas file of this name of
-- its own (KR_PATH_ASSETS_GAME_TARGET, main.lua:94; fuse_switch sets it per
-- game). False when that can't be read (live.FS or the path missing).
local function running_lacks_file(file, size)
  local FS, base = live.FS, rawget(_G, "KR_PATH_ASSETS_GAME_TARGET")
  if type(FS) ~= "table" or type(FS.exists) ~= "function" or type(base) ~= "string" then
    return false
  end
  local ok, has = pcall(FS.exists, base .. "/images/" .. size .. "/" .. file .. ".lua")
  return ok and has == false
end

-- TASK-707: drops the image_db groups of atlas file `file` (name-scale, as
-- image_db:preload_atlas keys them, image_db.lua:359/391) that an earlier
-- game of this session loaded and never unloaded. KR1's director loads
-- go_<slot.heroes.selected> but unloads go_<store.selected_hero>
-- (director.lua:317-318/487-492), so a co-op joiner's slot hero stays in
-- after a fuse switch (live 698 p4: KR1 -> Origins "frame collides:
-- hero_barracks_0007", the host's Gerald never spawned on the client). Only
-- where the running game has no such file: the group is then a leftover of
-- the set's own source atlas (same file, same art), no host frame. Its frames
-- go, then each page no frame uses any more (as image_db:unload_atlas,
-- :309-332), and its atlas_uses count, so the home game loads it again
-- later. Returns the frame count dropped.
local function purge_stale(file, size)
  local I = live.I
  if type(I.atlas_uses) ~= "table" then return 0 end
  local pat = "^" .. file:gsub("%p", "%%%0") .. "%-%d+%.%d+$"
  local groups = {}
  for key in pairs(I.atlas_uses) do
    if type(key) == "string" and key:match(pat) then groups[key] = true end
  end
  -- unload_atlas drops a group's frames with its count (:307-329): no count,
  -- no frames of it (the db_atlas scan below runs only when one is here).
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

-- own (optional): {frames = {}, pages = {}} gets every frame this call adds
-- and every page its frames sit on (TASK-360e: put back by restore_own).
-- crop (TASK-437): each frame gets an image of its own size cut from its
-- page, and the page is never kept. Returns bytes kept and page bytes
-- (cropped only).
local function load_atlas(spec, size, own, crop)
  local dir = M.ASSETS .. "/images/" .. size
  local frames, why = data_table(dir .. "/" .. spec.file .. ".lua")
  if not frames then error("atlas " .. spec.file .. ": " .. why, 0) end
  local ref = live.I.db_atlas[spec.ref]
  if not ref and spec.ref_kro then ref = live.I.db_atlas[spec.ref_kro] end
  if not ref or type(ref.ref_scale) ~= "number" then error("no KR1 scale for " .. spec.file, 0) end
  purge_stale(spec.file, size)                         -- TASK-707
  local page_pat = "^" .. spec.file .. "%-%d+%.png$"
  local picked, pages, src = {}, {}, {}
  for name, f in pairs(frames) do
    if type(name) == "string" and matches_any(name, spec.stems) then
      if type(f) ~= "table" or type(f.a_name) ~= "string" or not f.a_name:match(page_pat)
          or type(f.f_quad) ~= "table" or type(f.a_size) ~= "table" then
        error("bad frame in " .. spec.file, 0)
      end
      local out = spec.tag and (M.TAG .. name) or name
      -- TASK-641: a shared frame the host holds is the host's (no collision).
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
    -- TASK-641: a shared name keeps the host's frame; restore_own puts ours
    -- back only where the name is free (own.shared).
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
      -- TASK-641 (S623-1): an alias inside the stems only, as above.
      if own and own.shared and matches_any(tostring(alias), spec.stems)
          and shared_frame(spec, tostring(alias)) then
        own.frames[a] = nf
        own.shared[a] = true
      end
    end
  end
  return kept, page_bytes
end

-- Puts back what load_atlas recorded in own: the pages first, then the
-- frames, so no frame ever points at a missing page. image_db:purge_atlas
-- drops every db_images page no frame points at (image_db.lua:336-356), so a
-- frame of ours that something took out takes its page with it.
local function restore_own(own)
  local images, db = live.I.db_images, live.I.db_atlas
  for key, rec in pairs(own.pages) do
    if images[key] ~= rec then images[key] = rec end
  end
  -- TASK-641: a shared name goes back only where the name is free.
  local shared = own.shared or {}
  for name, nf in pairs(own.frames) do
    if db[name] ~= nf and not (shared[name] and db[name] ~= nil) then db[name] = nf end
  end
end

-- TASK-603: every frame and page add_assets loaded (load_atlas's own). The
-- Origins blade's frames have Origins' own names (bladeSinger_*): an Origins
-- level's go_towers overwrites them (image_db:preload_atlas merges,
-- image_db.lua:415) and its unload removes them and purges our pages
-- (:312-332). So each later level puts them back (restore_own).
local assets_own = {frames = {}, pages = {}, shared = {}}
local function add_assets()
  if assets_done then
    restore_own(assets_own)
    return
  end
  -- TASK-636: every spec again after a rebuild (rebuild_ports), so a port
  -- off at one level loads at the next. A frame two ports' specs pick (the
  -- same art of one game) is shared: the frames already ours from the same
  -- atlas file (S636-2: nf.group, load_atlas) are out of the db while a spec
  -- loads (not a collision), then ours again. Another file's still collides.
  restore_own(assets_own)
  local size, db = texture_size(), live.I.db_atlas
  for _, spec in ipairs(M.ATLASES) do
    local hidden, group = {}, M.TAG .. spec.file
    for name, nf in pairs(assets_own.frames) do
      if db[name] == nf and nf.group == group then hidden[name], db[name] = nf, nil end
    end
    -- w28b-01: and a frame a set of this loader holds from the same file and
    -- marks shared (Magnus's kr1__states_small, in while the arcane wizard
    -- was off): the port's own goes in; the set's goes back where still free.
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

-- The id a set's sound goes in under: tagged when the set lists it in
-- sound_tags (TASK-443w: KR1's own code plays that id, so it stays KR1's).
local function sound_key(id, tags)
  return tags and tags[id] and M.TAG .. id or id
end

-- TASK-641: a sound file name this source's rule takes: one of its game's
-- OGG_NAMES (xgame.lua, through the reader), the same pattern text as its
-- ogg allowlist rows; SOUND_FILE where the reader has none. names (r2,
-- check_source): another source's rule, checked from this chunk.
local function sound_file_ok(fn, names)
  if type(fn) ~= "string" then return false end
  for _, p in ipairs(names or xgame.OGG_NAMES or {M.SOUND_FILE}) do
    if fn:match(p) then return true end
  end
  return false
end
M.sound_file_ok = sound_file_ok                 -- tests

-- TASK-446 W0 (a): a set's extra_sound_ids defs, id -> def, from the
-- sounds/extra.lua beside the source's sounds file (KR1's returns {sounds,
-- groups}: 2021 decompile _assets/kr1-desktop/sounds/extra.lua:283/:1166;
-- Ten Shi's 18 ids are only there). Empty with none. Throws on a miss.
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

-- Adds sound ids (a fixed list) to KR1's sound db, their files under tagged
-- source names. An id this loader added before (xsounds) is skipped.
-- tags: ids that go in under the tagged id (sound_key). Returns how many
-- went in (TASK-506).
-- host (TASK-641, optional): ids that go in only where the running game has
-- none (a port's host_sounds); where it has one, its def plays.
-- extra (TASK-446 W0, optional): id -> def from set_extra_defs, read first.
local function load_sounds(ids, tags, host, extra)
  local defs, why = data_table(M.SOUNDS_FILE)
  if not defs then error("sounds: " .. why, 0) end
  local S, n = live.S, 0
  -- TASK-641: a port's sound_defs, for ids the source's sounds file lacks.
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

-- TASK-506: called first wherever ids go in (add_sounds, set_assets). On a
-- new S.sounds every "added" flag is cleared: xsounds (shared_sounds of
-- several sets too), the towers' sounds_done, each set's sounds_done. Their
-- next add logs the re-added count. The same table: nothing. The first call
-- of a session finds every flag clear already (only this adds ids).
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
  -- TASK-641: the ports' sound_tags and host_sounds.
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

-- prefix: the crossbow's by default.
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

-- After every A:load: Frontiers' crossbow animations (none of them collide).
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

-- Takes a menu's build item(s) out of the running game's wheel list.
local function remove_item(from, menu)
  for i = #from, 1, -1 do
    if type(from[i]) == "table" and from[i].action_arg == menu.tower then
      table.remove(from, i)
    end
  end
end

-- TASK-484: the first of WHEEL_PLACES no item in from takes or covers, or nil.
-- TASK-641: planned (a set of tower names): their ported items don't count
-- (the plan places them), every other item does (natives, and other ports'
-- items: r2, t630 full_wheel); skip: places not to return (due to planned
-- ports). Returns the place and the list of every such place, in
-- WHEEL_PLACES order.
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

-- TASK-641: the towers that go into the running game (host), "game:tower":
-- each enabled loader's menus, if its TOWER_GAMES holds the host. A loader
-- that runs after this one (REG.list order) has not passed yet this level:
-- its ports off at its last level (level_off, tried again at its pass) keep
-- their rank, so a port of this loader never takes a place one of them takes
-- back in this level (two items on one place).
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

-- TASK-641: a ported build item's wheel place by WHEEL_PLAN (see there),
-- or nil. A host or line with no plan: free_place, as before.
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

-- Frontiers' menu file runs in an env whose only global is _ (KR1's, which
-- has the ported towers' strings by now). Every menu is checked before any
-- is added; then each tower's wheel goes in under its type and its build
-- item is appended to its line's wheel (TASK-484: never refused for a place).
local function add_menus()
  local fn, why = data_fn(M.MENUS_FILE)
  if not fn then error("menus: " .. why, 0) end
  -- TASK-617: a tagged string's text is the tagged key's (string_key).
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
    local line = host_line(menu)                -- TASK-641: the host's line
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
    a.item.place = plan_place(a.from, a.menu)   -- TASK-641
    a.item._mp_xgame = M.SOURCE
    a.from[#a.from + 1] = a.item
  end
end

-- Takes the ported towers back out of KR1's db and build menus (a level that
-- failed).
local function remove_crossbow()
  for name, t in pairs(copied) do
    if live.E.entities[name] == t then live.E.entities[name] = nil end
  end
  if #M.MENUS == 0 then return end              -- TASK-446: no tower here
  local ok, menus = pcall(live.menus)
  if not ok or type(menus) ~= "table" then return end
  for _, menu in ipairs(M.MENUS) do
    local line = host_line(menu)                -- TASK-641
    local from = menus[line] and menus[line][menu.from_level]
    if type(from) == "table" then remove_item(from, menu) end
  end
end

-- Turns the loader off for this session (TASK-412b): the fields as the local
-- off() sets them, and the crossbow out of KR1's cached build menu, where an
-- earlier level's add_menus left it. Never throws.
function M.off(reason)
  off(reason)
  if not live then return end
  local ok, err = pcall(remove_crossbow)
  if not ok then log.error("crossbow not removed: %s", short(err)) end
end

-- Returns the level's private db (content sets reuse it).
local function apply_once()
  copied = {}
  buffs_note = nil
  -- TASK-446: an instance without the crossbow has no level pass of its
  -- own; its picked sets run one (apply_sets with no db). TASK-603: one with
  -- towers (towers_on) runs it as the crossbow's module does.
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

-- TASK-636: runs fn. When it throws, fn runs again with no port, then with
-- each port not off alone (the others in drops for that try; cleanup, if
-- any, after every run): a port whose own try throws goes in drops with
-- that error (on_drop(port, err) first), and fn runs once more over the
-- rest. A throw with no port in (the loader's own items, a file all read)
-- is fn's, as before. Returns fn's result.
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

-- One level: every port in at each level (a port off at the last one is
-- tried again); one that fails alone is out of this level, with one line.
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
-- Content sets (TASK-360a)
--------------------------------------------------------------------------------

-- The info fields that name a GUI frame (game_gui HeroPortrait, the info bar).
-- The _alive / _dead pairs (TASK-443d): Van Helsing's script swaps them in
-- when he turns ghost and back (kr2 game_scripts hero_van_helsing.update).
local PORTRAIT_FIELDS = {"portrait", "hero_portrait", "portrait_alive", "portrait_dead",
  "hero_portrait_alive", "hero_portrait_dead"}

-- A sound a set makes from ids it loads (TASK-443d). Frontiers' extra.lua,
-- which is not read, defines some that way: HeroMonkMultihitScream is the
-- two Multihit scream files, mode random. The def: the first id's
-- source_group, every listed id's (tagged) files in order, the mode.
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

-- A set's sound group, named like the hero template, as KR1's sounds/extra.lua
-- aliases a hero name to its group: director:load_sound_groups({selected
-- hero}) finds it (all/director.lua:493). Its files are the tagged sources
-- already loaded, so loading it only counts uses; keep = never unloaded.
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
  -- TASK-446 W0: set.own holds every frame and page the set's atlases added
  -- (load_atlas), so release_set can take them out. Each later level puts
  -- back any a host level took out (a shared name: KRO's own go_towers
  -- frames of that name go with its unload, restore_own).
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

-- Copies one set's templates from the level's private db into KR1's db.
-- W7f: the check table of a set guard in db (a number vis_flags), or nil.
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

-- W7f: in a SET_GUARD_GAMES level, ORs each spec guard's class bits for the
-- running game into that check's vis_flags (this pass's copies only), so the
-- hero's kill or stop skips an enemy the host game guards. Returns the
-- number of bits added (0 at home, in KR1 and in Frontiers).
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

M.guard_set = guard_set    -- W7f: read by tests (db = {entities = ...}, spec)

-- TASK-446 w14 (live R4_V2 "template collides: hero_alleria"): a set's
-- live_names template goes in under its live name (TAG .. name) where the
-- running game has its own of that name (Origins' stage hero_alleria,
-- arrows and particles, KRO GT:288, :10587-10696), else under its own. The
-- host's own stays as it is. Returns {[name] = live name} of the renamed.
local function set_live_keys(spec, db)
  local out = {}
  for _, name in ipairs(spec.templates) do
    local key = (spec.live_names or {})[name]
    local have = live.E.entities[name]
    if key and have ~= nil and have ~= db.entities[name] then out[name] = key end
  end
  return out
end

-- w14: every string in the set's copies naming a renamed template (its
-- template_name, a bullet, a particles_name) names the live one, as
-- tag_template_names; not in render nor a NAME_LISTS list.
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

-- TASK-719: true in a One Kingdom (fuse: not Classic, a fused set). Never throws.
function shop.on()
  local ok, on = pcall(function() return require("mod.coop.fuse").is_one_kingdom() end)
  return ok and on == true
end

-- TASK-719: the frame names animation a reads (all/animation_db.lua fni:
-- frames, else ranges, else pre, from..to, post; prefix .. "_%04i"), or nil.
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

-- The first of names not in the image db, or nil.
function shop.first_missing(names, pre)
  for _, n in ipairs(names) do
    if not frame_loaded((pre or "") .. n) then return n end
  end
  return nil
end

-- True when animation key k is one a set of this loader added (set.anim),
-- not one of the running game's own (add_animations adds only free keys).
function shop.own_anim(k)
  for _, s in ipairs(sets) do
    if type(s.anim) == "table" and s.anim[k] ~= nil then return true end
  end
  return false
end

-- W18-02: true when remap .. n is in the image db. A name a SHOP_REMAP_FRAMES
-- row covers gets that row's custom frame under remap .. n (set again each
-- call, so it follows a new registration; out when the custom one is out).
-- Only a frame whose name starts with remap (shop_kro_atlas') is lent.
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

-- The first frame animation key k reads that is not in, or nil. One of our
-- animations (own_anim; never the running game's) goes to remap .. its
-- prefix in this level's animation db when every frame is in under that name.
-- W18B-01: native (shop.native_kro), the running game's own too.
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

-- A still frame name: nil when in (or its remap is in: name changed on the
-- holder h[field]), else the name. A format name (freeze_decals_%04d, its
-- script fills the number) is checked by its first frame.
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

-- The first missing frame of template t (render sprites, particle system),
-- or nil. A prefixed sprite reads every animation key of its prefix.
-- native: passed to anim_missing (W18B-01).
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
      -- W18-02: a name no animation has (Origins' fx_elynia_creep_explosion
      -- glowDecal, in no game_animations) draws as the still custom frame.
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

-- frame_gate (TASK-719): every template set puts in (names) has all its
-- frames here, else an error naming the first one missing.
function shop.gate(set, db, names)
  local remap = set.spec.frame_remap
  for _, name in ipairs(names) do
    local miss = shop.template_missing(db.entities[name], remap)
    if miss then error("frame missing: " .. tostring(miss) .. " (" .. name .. ")", 0) end
  end
end

-- own_scripts (SH-F3): each template whose script the running game's
-- all/scripts.lua may skip (KR12_SCRIPTS) has a script function in this pass.
function shop.check_scripts(db, names)
  for _, name in ipairs(names) do
    local ms = M.KR12_SCRIPTS[name] and db.entities[name].main_script
    if ms ~= nil and not (type(ms) == "table" and (type(ms.insert) == "function"
        or type(ms.update) == "function")) then
      error("script missing: " .. name, 0)
    end
  end
end

-- The compiled SHOP_SCRIPTS_FILE, read once per session (as CHUNKS are).
function shop.read_scripts()
  if shop.scripts_fn then return end
  if SRC or type(M.SHOP_SCRIPTS_FILE) ~= "string" then error("no shop scripts", 0) end
  local fn, why = xgame.load_chunk(M.SHOP_SCRIPTS_FILE)
  if not fn then error("shop scripts: " .. tostring(why), 0) end
  shop.scripts_fn = fn
end

-- shop_kro_atlas (SHOP_ATLAS_MODULE) registers the custom kro_* shop, bag
-- and item frames into the image db, in a One Kingdom that holds Origins.
-- Once per E:load over all loaders (REG.shop_art); register must be safe to
-- call again. Until the module is in the mod: one info line a session.
-- W17B-05: the registration itself, any time (register is idempotent): in
-- a One Kingdom with Origins joined. Returns true, or false and a reason.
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

-- W18B-01: on an Origins level the shop_kro sets are not hosted (kr1/kr2
-- only) and Origins' own item templates (the same names) read art the KRO
-- exe lacks (audit 3). Each such frame gets the shop sets' SHOP_REMAP_FRAMES
-- lend (template_missing, native: Origins' own animations too). A frame the
-- image db holds is never changed; only kro_vfx_ names are written. Returns
-- the number of templates still missing a frame (one info line a session).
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
  local keys = set_live_keys(spec, db)                    -- w14
  -- W10c: one a set listing it in shared_templates put in from this pass
  -- (the same table) is no collision.
  for _, name in ipairs(spec.templates) do
    local t = db.entities[name]
    if type(t) ~= "table" then error("template missing: " .. name, 0) end
    local key = keys[name] or name
    local have = live.E.entities[key]
    if have ~= nil and have ~= t then error("template collides: " .. key, 0) end
  end
  -- W10c (TASK-704): shared_templates, a port's or another set's of this
  -- loader. One this level's pass already put in (the same table) stays and
  -- is theirs; a free name takes ours (then this set's like its templates);
  -- a host's own of that name collides.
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
  -- TASK-719: a shop set's templates go in only with all their art here.
  if spec.own_scripts then shop.check_scripts(db, mine) end
  if spec.frame_gate then shop.gate(set, db, mine) end
  local sprite_tags = list_set(spec.sprite_tags or {})
  for _, name in ipairs(mine) do
    local info = db.entities[name].info
    for _, field in ipairs(PORTRAIT_FIELDS) do
      local v = type(info) == "table" and info[field]
      if type(v) == "string" and frame_loaded(M.TAG .. v) then info[field] = M.TAG .. v end
    end
    -- sprite_tags (TASK-443): the set's own copies of animations KR1 also
    -- has under the same keys (add_set picked them under tagged keys).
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
  -- TASK-446 W0 (c): host_sounds play the running game's def; one it lacks
  -- (Hacksaw's sawblade HeroAlienDisco* in Origins) is cleared on our copies.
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
  local guarded = guard_set(db, spec)                       -- W7f
  if guarded > 0 then log.debug("%s guards: +%d bits", spec.name, guarded) end
  if next(keys) then                                        -- w14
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

-- TASK-446 W0 (low2g): a picked set no player fields at this level, while
-- more than MAX_KEPT_SETS sets' art is loaded: its templates out
-- (remove_set) and its frames out of the image db; the caller's
-- image_db:purge_atlas then drops each page no frame points at any more
-- (image_db.lua:336, a page another set or a tower uses stays). Picked again
-- later, it loads again. Its sounds and strings stay (small; ids stay owned).
-- Returns the frames taken out.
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

-- The low 2 GB read of world_cache (free/largest MB), or "n/a".
local function low2g_text()
  local wc = package.loaded["mod.coop.world_cache"]
  if type(wc) ~= "table" or type(wc.low2g) ~= "function" then return "n/a" end
  local ok, free, largest = pcall(wc.low2g)
  if not (ok and type(free) == "number" and type(largest) == "number") then return "n/a" end
  return string.format("%.1f/%.1f", free, largest)
end

-- TASK-446 W0: sets here whose art is in (not failed), for the low2g cap.
-- TASK-719: the shop sets (always) are not counted: they are never let go.
function M.loaded_set_count()
  local n = 0
  for _, set in ipairs(sets) do
    if set.own and not set.failed and not set.spec.always then n = n + 1 end
  end
  return n
end

-- TASK-446 W0 (low2g): when this level's sets would make more than
-- MAX_KEPT_SETS sets' art loaded in this process (every loader's
-- loaded_set_count, plus the sets wanted here and not loaded yet), every
-- set here not wanted at this level is let go (release_set), then one
-- purge and one full collection. Returns the names let go and that total.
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

-- One "low2g sets" line per level with a picked set (after apply_sets):
-- info when a set was let go and on the first such level, else debug.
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

-- Marks the sets the picker names as picked (TASK-443; kept for the session
-- unless release_unwanted lets one go). TASK-446 W0: set.wanted is whether
-- the picker names it at this level. Returns how many sets not failed are
-- picked.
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
  -- TASK-719: a shop set (always) is wanted in a One Kingdom level of one of
  -- its hosts, never in Classic.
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

-- TASK-506 (finish line 1): each picked set's first sound id and its group,
-- read from the live sound tables at level start. Info on the first level
-- with a sound table (each leg), debug after.
local function check_sounds()
  local S, say = live.S, nil
  for _, set in ipairs(sets) do
    -- TASK-719: a shop set only where it goes in, and only with sounds.
    if set.picked and not (set.spec.always and (not set.wanted or #set.spec.sounds == 0)) then
      if not say then
        say = checked_db == S.sounds and xlog.debug or xlog.info
        checked_db = S.sounds
      end
      local spec = set.spec
      local id = spec.sounds[1]
      local key = id and sound_key(id, list_set(spec.sound_tags or {}))
      local g = spec.sound_group and spec.sound_group.name
      -- W23B-04: a set without a sound_group (the shop sets: no hero name
      -- for director:load_sound_groups) has no group to check.
      local gs = g and string.format(", group %s %s", g,
        S.groups[g] ~= nil and "present" or "MISSING") or ""
      say("check %s: sound %s %s%s", spec.name, tostring(key),
        key and S.sounds[key] ~= nil and "present" or "MISSING", gs)
    end
  end
end

-- TASK-446 W0 (d): a set's port_deps names, sorted.
local function port_dep_names(spec)
  local names = {}
  for name in pairs(spec.port_deps or {}) do names[#names + 1] = name end
  table.sort(names)
  return names
end

-- The first port_deps template not in the live db at this level (its port's
-- templates went in before the sets: apply_level, then apply_sets), or nil.
local function port_dep_missing(spec)
  for _, name in ipairs(port_dep_names(spec)) do
    if not live.E.entities[name] then return name end
  end
  return nil
end

-- add_set's check: each port_deps template's port is one of this loader's
-- (menu.tower), carries that template and is not off for the session.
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

-- W21C-02 (TASK-715 #2): the end screen's gems gnome (ui/shop_bag_hud.lua
-- M.GNOME) is a Frontiers gui_common frame KR1 and Origins lack. Lent into
-- their levels as load_map_shop_art lends map frames: cut to an image of its
-- own (crop), a shared name (a game holding it keeps its own), loaded once
-- per session, then put back each level (restore_own) after a Frontiers
-- level took it out. Ref: the shop_krf_art gui_common row's.
shop.GNOME_SPEC = {file = "gui_common", ref = "main_icons_0001", ref_kro = "main_icons_0005",
  tag = false, stems = {"win_Gnome"}, shared = {"win_Gnome"}}
shop.GNOME_GAMES = {kr1 = true, kr3 = true}     -- Frontiers' own gui_common has it
shop.gnome = nil         -- {own}, or {failed = why}: once per session

-- Once per level (apply_sets), One Kingdom only. True, or false and a reason.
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

-- W21C-02 (TASK-719 #1-2): one info line per level of a sets game in One
-- Kingdom: which of the 12 shop_catalog items have their template in live
-- E.entities, and which icon_bag / vfx_frame names image_db lacks.
-- W22A-02: run once per E:load by the outermost loader wrap (REG.shop_cat,
-- depth 0), after every loader's apply_sets, not inside the first one's.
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

-- Every picked set, each on its own. db: the crossbow's pass of this level,
-- or nil when that failed (then the picked sets get a pass of their own).
local function apply_sets(db)
  if #sets == 0 then return end
  -- TASK-707 (low2g): an earlier game's leftover of any set's atlas goes,
  -- picked or not (load_atlas drops it too, before its collision check).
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
  local gone, total = release_unwanted()             -- TASK-446 W0 (low2g)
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
      -- TASK-719: a shop set out of this level (not a host, or Classic).
      remove_set(set)
      log.debug("%s skipped: not a shop host here", set.spec.name)
    elseif port_dep_missing(set.spec) then
      -- TASK-446 W0 (d): its port's template is not in this level (the port
      -- off here): out this level only, back once the port is.
      remove_set(set)
      level_error(set.spec.name .. " not added this level",
        "port template missing: " .. port_dep_missing(set.spec))
    else
      -- TASK-719: an own_scripts set takes its templates from its own pass.
      local ok, err = pcall(function()
        apply_set(set, set.spec.own_scripts and run_pass(false, true) or db)
      end)
      if not ok and set.spec.frame_gate and tostring(err):find("^frame missing: ") then
        -- TASK-719: the gate runs after the set's own load is whole (frames,
        -- sounds, strings), so art missing at this level is out this level
        -- only: the next level checks again.
        remove_set(set)
        level_error(set.spec.name .. " not added this level", err)
      elseif not ok then
        -- Off for the session: a retry would meet its own half load (frames
        -- or sounds already in) and log a wrong reason (WARDEN-247 item 2).
        remove_set(set)
        set.failed = short(err)
        level_error(set.spec.name .. " not added this session", err)
      end
    end
  end
  check_sounds()
  pcall(shop.load_gnome_art)                         -- W21C-02 (TASK-715 #2)
  REG.shop_cat = true                                -- W22A-02: line at depth 0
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
    FS = love.filesystem,                         -- TASK-707 (purge_stale)
    audio = love.audio,
    require = require,
    translate = _G._,
    scripts = function() return package.loaded["scripts"] or require("scripts") end,
    menus = function() return require("data.tower_menus_data") end,
    director = function() return package.loaded["director"] end,
  }
end

-- Compiles CHUNKS and hashes them with the animations and menu files: name,
-- "\n", size, "\n", bytes each, in list order. Returns the 12-hex hash.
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
  if M.UPGRADES_FILE then                       -- TASK-614: the pass's "upgrades"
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

-- prefixes: the crossbow's by default.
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

-- TASK-641: the towers' animations from one read of the file (N625-2):
-- the ANIM_PREFIXES keys, and each port's sprite_tags keys (prefix .. "_")
-- under TAG .. key (as a set's). An animation of a port (its anim_prefixes'
-- or sprite_tags' keys) whose frame prefix is in that port's anim_tags reads
-- the tagged frames (a copy with prefix TAG .. prefix); no other port's.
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

-- Reads this player's presentation files now: the atlas tables for the
-- current texture size, sounds.lua, the current locale's strings.
local function prefetch()
  local size = texture_size()
  for _, spec in ipairs(M.ATLASES) do
    local fn, why = data_fn(M.ASSETS .. "/images/" .. size .. "/" .. spec.file .. ".lua")
    if not fn then error("atlas " .. spec.file .. ": " .. tostring(why), 0) end
  end
  local fn, why = data_fn(M.SOUNDS_FILE)
  if not fn then error("sounds: " .. tostring(why), 0) end
  -- TASK-636 (S636-1): every page the specs' frames sit on and every ogg of
  -- SOUNDS sized now, so a file this player lacks is an install drop (in
  -- the id), not a level one. Shapes are load_atlas' and load_sounds' to refuse.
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
-- TASK-636: a port whose atlas table this player can't read is off for the
-- session (port_off, named in the id: fold_ports).
local prefetch_once = prefetch
prefetch = function() return retry_ports(prefetch_once, port_off) end

-- TASK-603 (finish line 4): this loader's towers for the level line, or two
-- empty lists when its towers don't go into the running game. live: copied
-- this level and still there (tower_names); failed: the others (all of them
-- when the loader is off).
function M.tower_report()
  local live_l, failed = {}, {}
  if not M.installed or not towers_on() or not tower_game() then return live_l, failed end
  if M.out_of_session then return live_l, failed end   -- TASK-616: not offered
  local names = all_towers or M.TOWERS        -- TASK-636: the ports off too
  if #names == 0 then                         -- off before add_ports ran
    names = {}
    for _, t in ipairs(M.TOWER_PORTS) do names[#names + 1] = t.menu.tower end
  end
  local here = list_set(M.tower_names())
  for _, name in ipairs(names) do
    if here[name] then live_l[#live_l + 1] = name else failed[#failed + 1] = name end
  end
  -- TASK-636: a port check_source left out (never in TOWERS).
  for _, d in ipairs(M.BUILD_OFF) do failed[#failed + 1] = d.name end
  return live_l, failed
end

-- TASK-603: true while this loader is on and its towers go into the running
-- game (add_templates' B1 lists read it from the other loaders).
function M.towers_here()
  return M.enabled and towers_on() and tower_game() ~= nil
end

-- One line per level on each side (finish line 4), by the outermost
-- loader's E:load wrap (REG.e_depth 0), after every loader applied: every
-- loader's towers live and failed this level. Only with more than one
-- loader (the Origins one made): the module alone has its own level lines.
-- Never throws.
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

-- TASK-641 follow-up (wheel order): the pager (mod/ui/tower_pages.lua)
-- pages a wheel's choices in list order, and each loader appends its items
-- in install order (module, Origins, KR1). So, by the outermost loader's
-- E:load wrap, after every loader applied: in each host line's wheel lists,
-- the ported items (_mp_xgame) go into the list positions ported items hold
-- (natives never move) in plan order: first those with a place, in
-- WHEEL_PLACES order (a planned port's place is the free place of its plan
-- rank: plan_place), then the pager's, by plan rank, the ones the plan
-- doesn't list last; ties keep their order. A paged wheel then shows each
-- tower on its place, and page 2 in plan order.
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

-- TASK-400: read on every call, not at install. After a campaign switch
-- (KR_GAME kr2 or kr3) the wraps add nothing: no crossbow, no buff lists, no
-- content set in a Frontiers or Origins level or map.
-- TASK-446: an instance with HOME_GAMES adds in those games only.
-- TASK-505: the towers follow tower_game() instead (Origins levels too).
local function home_game()
  local g = rawget(_G, "KR_GAME")
  if M.HOME_GAMES then return M.HOME_GAMES[g] == true end
  return g == xgame.RUNNING_GAME
end

-- TASK-446 W0: the content sets follow SET_HOST_GAMES instead (KR_GAME,
-- read on every call): the Frontiers module's in KR1 and Origins levels, an
-- instance's in its hosts. home_game keeps the room and the lobby face.
local function sets_game()
  return M.SET_HOST_GAMES[rawget(_G, "KR_GAME")] == true
end

local function wrap_loads()
  local E, A, key = live.E, live.A, M.WRAP_KEY
  -- The level lines' subject: the crossbow's, or an instance's (TASK-603).
  local what = M.CROSSBOW and "crossbow" or M.SOURCE .. " towers"
  if not E[key] then
    E[key] = E.load
    E.load = function(self, ...)
      -- TASK-603: depth among the loaders' wraps (A:load resets it, so a
      -- load that threw never leaves it raised past the next level).
      local depth = REG.e_depth or 0
      REG.e_depth = depth + 1
      local r = E[key](self, ...)
      REG.e_depth = depth
      local is_level = level_pending
      level_pending = false
      if M.enabled then shop.register_art() end        -- TASK-719, once per E:load
      -- TASK-505: towers in a tower game (KR1, Origins); TASK-446 W0: sets
      -- in a sets game (SET_HOST_GAMES).
      local home, towers = sets_game(), tower_game() ~= nil
      if M.enabled and not (home or towers) then
        log.debug("E:load outside KR1: nothing added")
        -- W21C-02: Frontiers runs no apply_sets; its own items get the line.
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
        local okw, errw = pcall(order_wheels)       -- TASK-641 follow-up
        if not okw then level_error("wheel order not set this level", errw) end
        report_towers()
        pcall(function() require("mod.coop.rebal_wire").templates(self) end)
      end
      if depth == 0 and REG.shop_cat then              -- W22A-02: after all apply_sets
        REG.shop_cat = nil
        local okc, errc = pcall(shop.catalog_line)
        if not okc then log.error("[SHOP_CAT] line failed: %s", short(errc)) end
      end
      if depth == 0 then REG.shop_art = nil end        -- TASK-719: the next E:load again
      return r
    end
  end
  if not A[key] then
    A[key] = A.load
    A.load = function(self, ...)
      REG.e_depth, REG.shop_art, REG.shop_cat = nil, nil, nil   -- TASK-719, W22A-02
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

-- TASK-641: set where the source checks are (below); do_install calls it.
local check_port

-- Adds each TOWER_PORTS tower's names to this module's lists (the crossbow's
-- module, or an instance with towers (TASK-603), once per process: install
-- runs once, before anything is read), so every pass, reader and check
-- covers it as it covers the crossbow.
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
    append(M.CORPSE_GUARDS, t.corpse_guards or {})   -- TASK-635
    append(M.ATLASES, t.atlases)
    append(M.UNUSED_DEPS, t.unused_deps or {})
    append(M.MODIFIERS, t.modifiers or {})        -- TASK-641
    M.MENUS[#M.MENUS + 1] = t.menu
  end
end
-- r2 (S632r2-1): every guard of port p resolves in the pass db (its check
-- holds a number vis_flags) and its class names a number flag global for
-- every host game, as add_templates' guard loop needs.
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
  -- TASK-635: each corpse_guards template has an update to wrap.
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
  -- TASK-641: the module's own ports pass check_port as a source's do
  -- (check_source), its host games being TOWER_GAMES. TASK-636: a bad one
  -- is left out alone (BUILD_OFF, in the id); the crossbow stays.
  if not SRC then
    local taken, good, towers = {}, {}, {}        -- r2: S641-2; S636-3
    for i, p in ipairs(M.TOWER_PORTS) do
      local bad = check_port(p, M.TOWER_GAMES, nil, taken)
      local m = type(p) == "table" and type(p.menu) == "table" and p.menu.tower
      if not bad and towers[p.menu.tower] then bad = "duplicate tower" end   -- S636-3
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
  -- A dry run: fails here, not in a level. TASK-636: a port that fails
  -- alone is off for the session (port_off), not the loader.
  local db = retry_ports(run_pass, port_off)
  if not db then return off("template pass failed") end
  -- r2 (S632r2-1): a port with a guard that doesn't resolve goes off here,
  -- that port only, not at every level. TASK-636: as a port the dry run
  -- drops (port_off, in the id; the lists rebuilt without it).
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
  anim_data = {}                                -- TASK-446: none without the crossbow
  if towers_on() then anim_data, n_anim = tower_animations() end   -- TASK-641
  prefetch()
  wrap_loads()
  M.id = M.GAME .. "#" .. hash
  M.enabled = true
  log.info("loader on: templates=%d animations=%d id=%s", #M.TEMPLATES, n_anim, M.id)
end

-- TASK-616: One Kingdom fuses two or three of the games. True in a Grand
-- Rally whose set (mod/coop/fuse.lua) holds Origins and not Frontiers: the
-- module stays off, the instances are made all the same. Never throws.
M.FRONTIERS_CAMPAIGN, M.ORIGINS_CAMPAIGN = "kr2", "kr3"
local function frontiers_out()
  local ok, out = pcall(function()
    local fuse = require("mod.coop.fuse")
    return not fuse.campaign_joined(M.FRONTIERS_CAMPAIGN)
      and fuse.campaign_joined(M.ORIGINS_CAMPAIGN) == true
  end)
  return ok and out == true
end

-- TASK-603: the Origins towers' instance (M.ORIGINS), made and installed
-- once, by the module's install only, and only when the module is on (so
-- the join check holds Frontiers and compares o, version_check.lua) or out
-- of the session (TASK-616), and kro/ is mounted for a One Kingdom whose set
-- holds Origins (xgame.from_origins; a thunder-only mount doesn't count). Its own failure
-- is its own: it never turns the module off. opts: the module's (tests).
local function install_origins(opts)
  if SRC or not (M.enabled or M.out_of_session) or M.origins_loader ~= nil then return end
  -- Not mounted for a One Kingdom: xgame's own "mount kro" line says why.
  if not xgame.from_origins(M.ORIGINS.CHUNKS[4].file) then
    M.origins_loader = false
    return
  end
  local inst = M.new(M.ORIGINS)
  M.origins_loader = inst or false
  if inst then inst.install({live = opts.live, hash_string = opts.hash_string}) end
end

-- TASK-604: the KR1 towers' instance (M.KR1), the same way as the Origins
-- one: once, by the module's install only, when the module is on or out of
-- the session (TASK-616: Origins then in the set). It mounts
-- the running KR1 exe at kr1x/ first (xgame.mount_kr1, its own line). A test
-- that hands install its own live (opts.live) mounts only with
-- opts.kr1_mount (the mount's opts), else makes no instance and logs nothing.
-- Returns true when it tried (the join id then carries the outcome).
local function install_kr1(opts)
  if SRC or not (M.enabled or M.out_of_session) or M.kr1_loader ~= nil then return false end
  local mopts = opts.kr1_mount
  if opts.live and not mopts then return false end
  xgame.mount_kr1(mopts)
  -- Not mounted: xgame's "mount kr1x" line says why.
  if not xgame.from_kr1(M.KR1.CHUNKS[4].file) then
    M.kr1_loader = false
    return true
  end
  local inst = M.new(M.KR1)
  M.kr1_loader = inst or false
  if inst then inst.install({live = opts.live, hash_string = opts.hash_string}) end
  return true
end

-- TASK-604: the join id (x, version_check) also covers the KR1 towers: the
-- module's hash folded with the KR1 instance's id and kr1_id_files, or
-- "kr1 off". So a peer whose KR1 towers failed (no kr1x/ mount, a failed
-- pass) or whose KR1 atlases or sounds differ is refused at join, never
-- left without a tower the other side builds.
-- S604-1: the KR1 _assets files the per-level pass reads (each port's atlas
-- tables in every KR1 texture size, then sounds.lua) are in neither the KR1
-- instance's id nor c, so the fold hashes them too, in this order.
function M.kr1_id_files()
  local sizes, files, seen = {}, {}, {}
  for s in pairs(xgame.KR1_TEXTURE_SIZES) do sizes[#sizes + 1] = s end
  table.sort(sizes)
  for _, s in ipairs(sizes) do
    for _, t in ipairs(M.KR1.TOWER_PORTS) do
      -- TASK-636: a port check_source left out may have any shape.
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

-- The KR1 part of the fold: the instance's id, then per file name, "\0",
-- size or "!unread", "\0", bytes (version_check's O_FILES form).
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

-- TASK-616: the join id of a session without Frontiers (M.towers_id), as
-- the fold above: the Origins instance's id or "kro off", then the KR1 part
-- or "kr1 off". The Origins _assets files are o's (version_check O_FILES).
M.TOWERS_ID_GAME = "kr1"
local towers_id = ""
local function make_towers_id(opts)
  local o, k = M.origins_loader, M.kr1_loader
  local opart = type(o) == "table" and o.enabled and o.id or "kro off"
  local part = type(k) == "table" and k.enabled and kr1_part(k.id) or "kr1 off"
  local hash_string = opts.hash_string or require("mod.net.version_check").hash_string
  towers_id = M.TOWERS_ID_GAME .. "#" .. hash_string(opart .. "\n" .. part)
end

-- TASK-636: the ports off for the session (check_source's BUILD_OFF, an
-- install's port_off) go in this loader's id, names sorted, so a peer with
-- another live list has another id and is refused at join. Nothing off:
-- the id as before. One line names each and its reason.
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

-- TASK-636: after a port goes off or comes back (retry_ports, apply_level):
-- every list of M back to its length before add_ports (base_len; only
-- add_ports appends to them), then add_ports over the ports not off alone,
-- which M.TOWER_PORTS holds from then on (all_ports: every port).
-- The towers' sounds and frames are added again (load_sounds skips ids
-- already in; load_atlas reads no page twice and our frames stay ours).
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

-- TASK-719: SHOP_SETS into the loaders that carry them, each through that
-- loader's add_set (its own dry run): krf into this module, kro into the
-- Origins instance, each when that loader is on. One Kingdom only (Classic
-- adds none). The module only, once, from install. One line. Never throws.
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

-- Once per process, after love.load (the engine modules, S:init and i18n are
-- loaded by then) and after xgame.mount(). Never throws. opts: tests only.
function M.install(opts)
  if M.installed then return M.enabled end
  M.installed = true
  if not SRC and frontiers_out() then          -- TASK-616: Frontiers not joined
    M.out_of_session = true
    off("frontiers not in the session")
  else
    local ok, err = pcall(do_install, opts or {})
    if not ok then off(err) end
    local okp, errp = pcall(fold_ports, opts or {})   -- TASK-636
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
  local oks, errs = pcall(shop.register_sets)                -- TASK-719
  if not oks then log.info("shop sets not added: %s", short(errs)) end
  return M.enabled
end

-- For the other parts (TASK-291b/c): what this session added, or empty.
function M.content_id() return M.enabled and M.id or "" end
-- TASK-616: "" unless the module is out of the session (a One Kingdom with
-- Origins and no Frontiers), else "kr1#<12 hex>" over the instances' ids
-- (make_towers_id). The handshake's id for that set (version_check x).
function M.towers_id() return M.out_of_session and towers_id or "" end
-- Names whose template this level copied into KR1's db and is still there
-- (S291a-3): empty before a level, after a failed one, and when off.
-- TASK-641: a template_tags one under its live name (tagged_template).
local function live_names(list)
  local out = {}
  if not M.enabled or not live then return out end
  for _, n in ipairs(list) do
    local name = tagged_template(n)             -- TASK-641: its live name
    local t = copied[name]
    if t ~= nil and live.E.entities[name] == t then out[#out + 1] = name end
  end
  return out
end

function M.tower_names() return live_names(M.TOWERS) end
-- The menus of this loader's ports off for this level only (present_towers).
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

-- add_set's dry run of load_atlas (WARDEN-247 item 1, design P5): the frames
-- the stems pick and every png page they sit on, sized, nothing loaded.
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

-- add_set's dry run of load_sounds, the mixes and add_sound_group: every id
-- (own and shared) defined, free in KR1 unless this loader added it, in a
-- known source group, every file sized; mix ids and the group name free.
-- Live R17 (TASK-446): free in the running game only where it hosts sets
-- (sets_game). At home (KR1 for the KR1 sets) its tables hold the set's own
-- native ids and group; load_sounds and add_sound_group check the host's.
local function check_sound_files(spec)
  local defs, why = data_table(M.SOUNDS_FILE)
  if not defs then error("sounds: " .. tostring(why), 0) end
  local S, tags, host = live.S, list_set(spec.sound_tags or {}), sets_game()
  -- TASK-719: a set with hosts checks only where it goes in (KR1 has the
  -- KR1/KRF items' sounds, which only Origins levels take).
  if spec.hosts and not spec.hosts[rawget(_G, "KR_GAME")] then host = false end
  local extra = set_extra_defs(spec)                    -- TASK-446 W0 (a)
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

-- W10c (TASK-704): Origins' layered heroes (Rag's hero_rag_layerX_*,
-- Wilbur's hero_wilbur_layerX_*) have one animation with layer_from,
-- layer_to and layer_prefix for every layer. A:load makes one per layer
-- (all/animation_db.lua:33-62): key "layerX" -> "layer" .. i, prefix
-- layer_prefix with i, those fields only; expanded keys win. Our picks are
-- added after A:load, so add_set does the same. Returns a new table.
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

-- Checks a set before anything of it is read: fixed fields only, names that
-- are plain identifiers, no name the crossbow or another set already uses.
local function check_spec(spec)
  if type(spec) ~= "table" or type(spec.name) ~= "string" then return "bad set" end
  -- TASK-719: the shop fields (M.SHOP_SETS). An always set may leave
  -- templates, animations or sounds empty; a frame_gate set, its atlases.
  if spec.always ~= nil and spec.always ~= true then return "bad always" end
  -- W21D-01 (F4): hosts on any set (hero sets carry their instance's HOSTS);
  -- every key a SET_HOST_GAMES game, every value true.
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
    -- TASK-446 W1: ref_kro (Origins' scale frame) and shared (host frames of
    -- the same name and art) are optional, as for the ports.
    if (a.ref_kro ~= nil and not is_list_of_names({a.ref_kro}))
        or (a.shared ~= nil and not is_list_of_names(a.shared)) then
      return "bad atlas"
    end
    -- W10c (TASK-704): tag_shared (optional), some of a tag = true atlas's
    -- stems whose tagged frames a port or set of this loader may hold.
    if a.tag_shared ~= nil then
      local stems = list_set(a.stems)
      if a.tag ~= true or not is_list_of_names(a.tag_shared) then return "bad atlas" end
      for _, s in ipairs(a.tag_shared) do
        if not stems[s] then return "bad atlas" end
      end
    end
  end
  -- W10c (TASK-704): shared_templates (a port's or another set's, copied
  -- where free) and unused_deps (names only a name list holds, never made
  -- here): optional, none of them one of templates.
  local tpl = list_set(spec.templates)
  for _, k in ipairs({"shared_templates", "unused_deps"}) do
    if spec[k] ~= nil and not is_list_of_names(spec[k]) then return "bad " .. k end
    for _, n in ipairs(spec[k] or {}) do
      if tpl[n] then return "bad " .. k .. ": " .. n end
    end
  end
  -- TASK-446 w14: live_names (optional), {[one of templates] = TAG .. it}.
  if spec.live_names ~= nil then
    if type(spec.live_names) ~= "table" then return "bad live_names" end
    for n, key in pairs(spec.live_names) do
      if not tpl[n] or key ~= M.TAG .. n then return "bad live_names: " .. tostring(n) end
    end
  end
  -- TASK-446 W0 (b): digits too (KR1's Ten Shi: HERO_10YR_).
  if type(spec.string_prefix) ~= "string" or not spec.string_prefix:match("^[%u%d_]+$") then
    return "bad string prefix"
  end
  -- Optional lists (TASK-443): anim_tags, sprite_tags, shared_sounds,
  -- sound_tags (443w: own or shared ids only, not in a mix).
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
  -- TASK-446 W0 (a, c, d): extra_sound_ids (own or shared ids whose def is
  -- the source's sounds/extra.lua), host_sounds (ids the set's templates
  -- play from the running game, never loaded), port_deps (template ->
  -- port tower: one of this loader's ports carries it).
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
  -- W7f: guards (optional): the port guards' shape, template one of the set's.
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
  -- A sound id is owned by one set (or the crossbow): `sounds` and mix ids.
  -- Another set that plays it lists it in shared_sounds (TASK-443).
  -- Every set that plays an id tags it or none does (443w).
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

-- Adds a content set (TASK-360a), once per session, after install. Dry-runs
-- everything a level will load (atlas tables, png pages, sound defs and ogg
-- files, sized only) and the pass for its templates, so a set that can't
-- load is never added (design P5). Its frames, sounds and templates go in at
-- the next level; a set that still fails there is off for the session.
-- Returns true, or false and a reason (also logged once). Never throws.
function M.add_set(spec)
  if not M.enabled then return false, "loader off" end
  local bad = check_spec(spec)
  if bad then
    log.info("set not added: %s", short(bad))
    return false, bad
  end
  bad = port_deps_off(spec)                             -- TASK-446 W0 (d)
  if bad then
    log.info("set %s not added: %s", spec.name, bad)
    return false, bad
  end
  local ok, res = pcall(function()
    local size = texture_size()
    for _, a in ipairs(spec.atlases) do check_atlas_files(a, size) end
    check_sound_files(spec)
    -- TASK-719: a shop set may have no animations of its own.
    local anim = #spec.anim_prefixes > 0
      and expand_layers(pick_animations(spec.anim_prefixes)) or {}     -- W10c
    -- sprite_tags (TASK-443): sprite prefixes whose animation keys KR1 has
    -- too (the dragon's burn: fire_small, fire_medium, fire_large, KR1's on
    -- one level's atlas). The set's own copies go in under tagged keys, and
    -- apply_set points its templates' sprites at them.
    if spec.sprite_tags then
      local pre = {}
      for i, p in ipairs(spec.sprite_tags) do pre[i] = p .. "_" end
      for k, v in pairs(expand_layers(pick_animations(pre))) do anim[M.TAG .. k] = v end
    end
    -- anim_tags (TASK-443b): frame prefixes a set loads tagged, as they
    -- clash with KR1 frame names; its animations read the tagged names.
    local tags = list_set(spec.anim_tags or {})
    for k, v in pairs(anim) do
      if tags[v.prefix] then
        local c = {}
        for kk, vv in pairs(v) do c[kk] = vv end
        c.prefix = M.TAG .. v.prefix
        anim[k] = c
      end
    end
    if spec.own_scripts then shop.read_scripts() end            -- TASK-719
    local db = run_pass(false, spec.own_scripts == true)
    for _, list in ipairs({spec.templates, spec.shared_templates or {}}) do     -- W10c
      for _, name in ipairs(list) do
        if type(db.entities[name]) ~= "table" then error("template missing: " .. name, 0) end
      end
    end
    if spec.own_scripts then shop.check_scripts(db, spec.templates) end   -- SH-F3
    -- W7f: every guard resolves in the pass and names flags for each guarded host.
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
  -- The lobby portrait's dry run (TASK-360e). It is the lobby's only, so the
  -- set stays: a peer's pick of this hero still needs the set here.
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

-- TASK-446 w14: {[name] = live name} of a set's templates renamed this level
-- (live_names, the running game has its own of that name) and still there;
-- empty elsewhere. For the spawn of such a hero (a hook's change, not here).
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

-- Hero templates of a set copied into KR1's db this level and still there
-- (as tower_names), in set order. Empty before a level and when off. w14d: a
-- renamed one (set_live_names, copied under its kr1__ key) is listed by its
-- template name once the live key still holds our copy, so xhero.spawn_refused
-- lets it spawn (never the host's own template of that name).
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

-- Names of the sets added this session and not failed at a level since, in
-- order (empty when off). TASK-719: hero sets only (no shop set: the join's
-- xs and the hero lists read this).
-- w25a-03 (TASK-703 b): the module (Frontiers, package.loaded's) also lists
-- every M.new instance's sets after its own, each name once, whether or not
-- it is on itself: version_check.own_sets (the join's xs) reads the module
-- only, so a peer saw no KR1 or Origins set and refused their Select ("P1
-- can't load set kro_veznan"). An instance lists its own sets only.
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

-- TASK-443: fn() returns the names of the sets whose hero a player fields
-- at the level now loading (xgame_heroes.picked_sets). Read at each KR1
-- level's E:load; a set it names loads there and stays loaded for the
-- session, a set it never names loads nothing (16 sets' pages at once is
-- too much texture memory). nil or a non-function: no set is picked.
function M.set_picker(fn)
  picker = type(fn) == "function" and fn or nil
end

-- Names of the sets picked this session and not failed, in order.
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

-- TASK-446 W0: hands the hero set module of source (HERO_SET_MODULES: its
-- SETS and ROSTER, xgame_heroes' shapes) to the instance inst (made by
-- install_kr1 / install_origins): each set through inst.add_set (its own
-- dry run, so a set the reader can't read is left out), the picker
-- xgame_heroes.picked_sets, then the rows of the sets it took to
-- xgame_heroes.register_roster_rows. A set whose name a ROSTER row already
-- holds is left out (picked_sets names sets, every loader matches its own).
-- The module (Frontiers) only, after install; required through pcall, so
-- until the file is in the mod nothing happens. Returns sets and rows added,
-- or 0, 0 and a short reason. Never throws.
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

-- TASK-446 W0: true when a loader of this process that is on puts hero sets
-- into game g's levels (its SET_HOST_GAMES; g defaults to the running
-- KR_GAME): the gate hero_picks.ported_ok should read. Never throws.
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

-- TASK-446 W0/W2: KR1's hero sets (xgame_kr1_heroes) into the KR1 instance.
function M.register_kr1_hero_sets() return register_hero_sets("kr1", M.kr1_loader) end
-- TASK-446 W0/W4: Origins' hero sets (xgame_kro_heroes) into the Origins one.
function M.register_kro_hero_sets() return register_hero_sets("kro", M.origins_loader) end

-- The lobby frames of a set this session added (spec.lobby_atlas, TASK-360e):
-- loaded once, on the KR1 map (the ref frame, KR1's own screen_map frame,
-- gives the scale; elsewhere "map not loaded" and a later call tries again),
-- and kept for the session: each frame cut from its page into an image of
-- its own size, the page not kept (TASK-437, review 360de note 1: a whole
-- 2048 px page held about 16 MB). Every later call in KR1 puts this set's cuts
-- back, then its frames (restore_own), as xgame_thunder.load_icons does. A
-- failed load is final for the session (no retry into a half load).
-- Returns true, or false and a short reason. Never throws.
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
  -- Once per session (set.lobby is kept): the tester's proof of a load.
  -- The frames are cut from their pages; the pages are not kept (TASK-437).
  log.info("XHERO lobby portrait loaded: %s (%s; %d bytes kept of %d page bytes)",
    set.spec.templates[1], table.concat(cuts, ","), kept, page_bytes)
  return true
end

--------------------------------------------------------------------------------
-- The hero room page (TASK-488 proposal for the content-porter)
--------------------------------------------------------------------------------

-- ui/hero_pages.lua shows Frontiers' own hero room on KR1's map. Its frames
-- come from Frontiers' screen_map atlas, cropped and all tagged (the room
-- code names 23 frames KR1 also has; the page looks the tagged name up
-- first). Not mapButtons_portrait_hero_: the lobby faces are those, and the
-- page keeps the room's map-button face to itself.
-- Frontiers' instance only (an M.new instance has none until its own files
-- are listed; Origins' room is xgame_thunder.load_room, TASK-488 step 2).
if not SRC then
  -- room: up to 190 frames from one page (screen_map-4), xgame.crop_page's
  -- room cap (TASK-488 step 2; the 64 cap refused it).
  M.ROOM_ATLAS = {file = "screen_map", ref = "mapButtons_portrait_hero_0001", tag = true,
    room = true, stems = {"heroroom_", "hero_bar_", "portrait_notxt_", "levelSelect_closeBtn_"}}
  M.ROOM_SLOT_TEMPLATE = "krf/kr2/data/slot_template.lua"
  M.ROOM_MAP_DATA = "krf/kr2-desktop/data/map_data.lua"
end
-- slot_template.lua is plain data (data_table). map_data.lua is code (S488-3,
-- TASK-488 r1 item 1): at its top it requires data.map_animations_paths,
-- map_decos_functions, klua.vector and i18n, and reads GGLabel.static.ref_h
-- and REF_H (KRF kr2-desktop/data/map_data.lua :3-24). It runs locked
-- (M.room_map_data): an env of its own with no metatable, holding only a
-- `require` that knows those four names and gives a stub made here (never
-- package.loaded, never the live require; any other name throws), and
-- GGLabel / REF_H as copied numbers. Only the hero rows' fixed fields and
-- the names config's plain data come out.
M.ROOM_ROW_NUMBERS = {"thumb", "portrait", "icon", "available_level", "starting_level"}
M.ROOM_ROWS_MAX = 64          -- Frontiers has 16 heroes
M.ROOM_STATS_MAX = 8          -- KR1 rows: 4 stats (TASK-666)
M.ROOM_CONFIG_DEPTH = 8       -- hero_names_config nests 5 deep
M.ROOM_CONFIG_ITEMS = 2048    -- plain values copied from it, at most
local room = nil      -- {own, db, slot_template, map_data}, or {failed = why}

-- i18n:cjk as the game has it (all/i18n.lua:70-86), on a copied locale.
local function stub_cjk(self, default, zh, ja, ko)
  local cl = self.current_locale
  if (cl == "zh-Hans" or cl == "zh-Hant") and zh then return zh end
  if cl == "ja" and ja then return ja end
  if cl == "ko" and ko then return ko end
  return default
end

-- The four modules map_data asks for, each new and inert: no live table,
-- no function but the vector constructors and cjk above.
local function room_stub_modules(locale)
  return {
    ["data.map_animations_paths"] = {},
    -- deco_fn.<deco>.<fn>: each deco an empty table, so every fn is nil.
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

-- One hero row as the room reads it (screen_map.lua:5183-5199, :5401), or nil.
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
  -- TASK-666: KR1's rows also carry stats (4 dot counts, the KR1 room's
  -- HeroStatDots, all-desktop/screen_map.lua:5052), copied as whole numbers
  -- only, else the row is refused. Frontiers and Origins rows have none.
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

-- Runs map_data's compiled chunk fn locked (see above). live: {ref_h, REF_H,
-- locale}, plain values the caller read from KR1's GGLabel, REF_H and i18n.
-- Returns {hero_data, hero_names_config}; throws (error(msg, 0)) on anything
-- else.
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

-- The plain values map_data reads from KR1's globals (M.room_map_data).
local function room_live()
  local gg, i18n = rawget(_G, "GGLabel"), package.loaded["i18n"]
  local st = type(gg) == "table" and rawget(gg, "static") or nil
  return {ref_h = type(st) == "table" and st.ref_h or nil, REF_H = rawget(_G, "REF_H"),
    locale = type(i18n) == "table" and i18n.current_locale or nil}
end

-- w25a-03 (TASK-703 c): a room hero whose info.fn is the running game's
-- scripts.hero_basic.get_info_ranged (all/scripts.lua:1460-1476) looks its
-- bullet up in the live db (that file's E), which lacks this source's
-- bullets: "scripts.lua:1350: attempt to index local 'b'". Each template of
-- db (the room's own pass) with that fn gets a copy of its info table whose
-- fn reads the bullet from db; a bullet db lacks still goes to the game's fn.
-- The info table itself is never changed. Returns how many. Never throws.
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
M._bind_room_info = bind_room_info   -- w25a-03: read by tests
-- w26b-05: the Origins room (xgame_thunder.load_room) binds its own db too.
M.bind_room_info = bind_room_info

-- The room's parts, loaded on the KR1 map once per session (later calls put
-- the frames back, as load_lobby): a template db of its own (run_pass(true),
-- every Frontiers hero), the slot template, map_data, the room frames, and
-- each set's strings. A failed load is final for the session. Returns the
-- parts, or nil and a short reason. Never throws.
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
    -- A fuse switch puts a fresh msgs table in (TASK-665 twin): add_strings
    -- is keyed on the table's own NAME key, so a filled table returns at once.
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

-- w14d (TASK-704 low2g): frees the room page's frames and images (the big
-- screen_map crops) so a battle starts without them, as
-- xgame_thunder.release_room_atlas; load_room puts them back (restore_own).
-- No-op (false) when the room is not loaded. Level atlases are untouched.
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
  -- The records go too (they hold the images); load_room reads the page again.
  r.own, r.released = {frames = {}, pages = {}}, true
  return true
end

--------------------------------------------------------------------------------
-- The map shop's art (W17B-05, TASK-719)
--------------------------------------------------------------------------------

-- ui/shop_pages.lua's Shop button, gem badge and Origins gem pill read
-- Frontiers' screen_map frames (fullhd/ipad atlases of the 2026 exes,
-- matched 2026-12-23): KR1's map lacks mapButtons-notxt_0013/0014 and
-- mapGem; Origins' lacks those and mapStarsContainerEmpty /
-- mapStarsContainerIcons_0002. The inaps_* shop shell and icons are in
-- gui_shop, which every game's map loads (screen_map.required_textures).
-- The ref is a frame all three maps have (levelSelect_closeBtn_0001).
M.SHOP_MAP_REF = "levelSelect_closeBtn_0001"
M.SHOP_MAP_PILL = {"mapStarsContainerEmpty", "mapStarsContainerIcons_0002"}
M.SHOP_MAP_GAMES = {kr1 = true, kr3 = true}    -- Frontiers' own map has them
local map_shop = nil      -- {own}, or {failed = why}: once per session

-- Once per map window (ui/shop_pages.lua load_art), on all three maps, One
-- Kingdom only (Classic: nothing): shop_kro_atlas' kro_* frames (Origins
-- joined), then on a KR1 or Origins map the Frontiers frames above, each
-- cut to an image of its own (load_atlas crop: no 2048 px page kept). All
-- are shared names: a name the running game holds stays the game's (KR1's
-- own pill frames), here and on every later call (restore_own puts ours
-- back only where the name is free, after a Frontiers map took them out).
-- A failed load is final for the session. host_game: the running game
-- (KR_GAME) or nil. Returns true, or false and a short reason. Never throws.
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
-- Another source game (TASK-446)
--------------------------------------------------------------------------------

-- A plain identifier: letters, digits and "_" (a template, menu or frame name).
local function is_name(v)
  return type(v) == "string" and v ~= "" and not v:find("[^%w_]")
end

-- TASK-603: one tower of a source's TOWER_PORTS (M.BLADE's shape): name
-- lists, a menu whose names are plain and whose tower is one of its
-- templates, atlases with plain file, ref and stem names. Nil or a reason.
-- TASK-641: every optional field of the list above the port specs (each
-- its own reason); hosts: the source's host games (a set), menu.hosts keys
-- must be in it. r2: ogg, the source's own sound-file rule (nil: this
-- chunk's); defs_taken, the sound_defs ids earlier ports of the source
-- define (S641-2: a later port's same id is refused, that port's reason).
function check_port(p, hosts, ogg, defs_taken)
  if type(p) ~= "table" then return "bad port" end
  for _, k in ipairs({"templates", "anim_prefixes", "sounds", "string_prefixes"}) do
    if not is_list_of_names(p[k]) then return "bad port " .. k end
  end
  -- Optional lists of names, each some of another list of the port's.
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
  -- sound_defs (optional): {id, files, source_group, gain, loop} for ids of
  -- sounds the source defines only in a file never run; no other keys.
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
  -- TASK-632 r2: guards (optional): {template (one of the port's), at (a
  -- GUARD_AT key), index (1-16 for a list, none for one table), class (a
  -- GUARD key)} each.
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
  -- menu.hosts (optional): some of the source's host games -> {from_type, base}.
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
    -- shared (optional, S623-1): untagged, each under one of the stems.
    if a.shared ~= nil then
      if a.tag or not is_list_of_names(a.shared) then return "bad port atlas shared" end
      for _, s in ipairs(a.shared) do
        if not matches_any(s, a.stems) then return "bad port atlas shared" end
      end
    end
  end
  -- TASK-620: frame_tags (optional) are stems of the port's tagged atlases.
  if p.frame_tags ~= nil then
    if not is_list_of_names(p.frame_tags) then return "bad port frame_tags" end
    for _, s in ipairs(p.frame_tags) do
      if not tagged[s] then return "bad port frame_tags" end
    end
  end
  -- anim_tags (optional, N632-1): frame prefixes whose frames a tagged
  -- atlas stem of the port takes (the stem covers prefix .. "_" or is in it).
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
  -- TASK-639: polymorph_flyers (optional): {mod, sheep}, two of templates.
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

-- Checks a source table (the shape of xgame_kr1_heroes.SOURCE) before M.new
-- runs this file with it. TAG "<name>__" (the name also keys the wrap and,
-- unless READER says otherwise, the reader: a READERS key), GAME (its
-- KR_GAME), HOSTS (set of KR_GAME names, not GAME), ASSETS, CHUNKS
-- ({key, file} in CHUNK_KEYS order), ANIMATIONS_FILE, SOUNDS_FILE
-- (optional). Paths are letters, digits, "_", "-" and "/" (no "." but a
-- file's ".lua") with no empty segment ("//", a leading or trailing "/",
-- "x/.lua"; S446-2); the reader's allowlist still gates every read. A name
-- or TAG already in use (REG.taken) is refused. Returns nil or a reason.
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
  -- TASK-603: towers (optional) need the menus file.
  local ports = src.TOWER_PORTS
  if ports == nil then
    if src.MENUS_FILE ~= nil then return "bad menus file" end
    return nil
  end
  if not lua_file(src.MENUS_FILE) then return "bad menus file" end
  if type(ports) ~= "table" or #ports == 0 then return "bad ports" end
  -- r2 (review 2, N641-3): the source's own ogg rule (its reader's
  -- OGG_NAMES), not this chunk's; sound_defs ids once per source (S641-2).
  local ogg = require("mod.content.xgame")[M.READERS[src.READER or name].OGG_NAMES]
  local taken = {}
  -- TASK-636: a bad port is left out alone (PORTS_OFF); none left: refused.
  -- Past MAX_PORTS: "too many ports" (copy_source keeps one past it).
  local good, offs, first, towers = {}, {}, nil, {}
  for i, p in ipairs(ports) do
    local bad = i > M.MAX_PORTS and "too many ports" or type(p) == "string" and p
      or check_port(p, src.HOSTS, ogg, taken)    -- TASK-641: hosts for menu.hosts
    -- S636-3: a second port on a tower already taken is left out; the first stays.
    if not bad and towers[p.menu.tower] then bad = "duplicate tower" end
    if bad then
      first = first or bad
      local pn = type(src.PORT_NAMES) == "table" and src.PORT_NAMES[i]
      offs[#offs + 1] = {name = is_name(pn) and pn or "#" .. i, reason = bad}   -- S636-3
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

-- TASK-603: a raw copy (next, rawget: no metamethod runs) of a port table,
-- MAX_PORT_DEPTH deep and MAX_PORT_ITEMS values in all; deeper or more
-- throws (TASK-636: that port alone is off, copy_source). Strings, numbers
-- and booleans only.
M.MAX_PORT_DEPTH = 4
-- TASK-636: per port, and for all of a source's ports together. The 23
-- real specs (6 landed, 17 in port diffs, 2026-12-20) count 51 to 114 values
-- (the sorcerer the most); 8 per game come to 551 (KR1), 517 (Frontiers,
-- 7) and 599 (Origins). 256 is over twice the largest port, 2048 over three
-- times the largest game; both bound what a copy reads.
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

-- A plain copy of a source table's fields, read raw (S446-1): no metamethod
-- of src runs, and the check and the build both see this copy. At most one
-- chunk past CHUNK_KEYS and 10 hosts (kr0..kr9) are copied; more hosts
-- leave HOSTS false (refused). TASK-603: MENUS_FILE, and at most MAX_PORTS
-- + 1 ports (plain_port; more is refused by check_source).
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
    -- TASK-636: a budget per port (MAX_PORT_ITEMS) and one for the ports
    -- kept (MAX_SOURCE_ITEMS); at most MAX_PORTS + 1 ports are read. A port
    -- too big or deep, past the total, or not a table, is a reason string:
    -- check_source leaves that port out alone, named by its raw menu.tower.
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

-- A loader instance for another source game (src: check_source), not yet
-- installed; nil and a reason when src is bad. Never throws.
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

-- Every loader made in this process: the module (Frontiers) first, then
-- each M.new instance in the order made, installed or not (check .enabled).
-- A new list on each call; the same from the module and from any instance.
function M.instances()
  local out = {}
  for i, inst in ipairs(REG.list) do out[i] = inst end
  return out
end

return M
