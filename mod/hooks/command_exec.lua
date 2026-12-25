-- hooks/command_exec.lua — Game command execution engine
--
-- Handles all game-state-mutating commands: build, sell, move, wave, pause,
-- powers, hero selection, level start/quit, and the new rally/upgrade/buy syncs.
--
-- Extracted from lockstep.lua to reduce god-module complexity.

local M = {}

local log = require("mod.logger").get("CMD")
local hero = require("mod.coop.hero")
local profile = require("mod.coop.game_profile")
local coop_ui = require("mod.coop.ui")
local gold = require("mod.coop.gold")
local util = require("mod.util")
local hero_spawn = require("mod.hooks.hero_spawn")

--------------------------------------------------------------------------------
-- Dependencies (set via init)
--------------------------------------------------------------------------------

local lockstep = nil       -- Reference to lockstep module (for state like local_player_id)
local powers = nil         -- Reference to powers module (for call_power1/2)
local pause_sync = nil     -- Reference to pause_sync module

function M.init(lockstep_ref, powers_ref, pause_sync_ref)
  lockstep = lockstep_ref
  powers = powers_ref
  pause_sync = pause_sync_ref
  -- Soldier buffs held for an older level are dropped at level entry.
  M._held_buffs, M._held_buff_n, M._held_buffs_store = {}, 0, nil
  M._buff_stats = { applied = 0, not_found = 0, held = 0, late = 0, bad_stamp = 0,
    overflow = 0, errors = 0, budget = 0, unready = 0 }
  M._soldier_budget_ts = nil   -- the next take refills the budget (S415-2)
  -- Enemy buffs (TASK-092): the last level's count line if no victory or
  -- defeat wrote it, then held buffs, caps and counts start over.
  M.enemy_buffs_level_entry()
  -- Rally/form info lines re-arm here (level entry: lockstep.init from
  -- on_enter_game, and the lobby's connect) only, never on a host packet.
  M._follow_log_n = 0
  -- level_info lines (TASK-059, S106-2) re-arm at level entry only.
  M._level_info_key, M._level_info_lines = nil, 0
  -- Refused-start and release-error lines (TASK-111) re-arm here too.
  M._capped_counts = {}
  -- A held wave call belongs to the level it came in (TASK-124).
  M._held_wave, M._wave_log_n = nil, {}
  -- Taps and held tower buffs (TASK-134): the last level's count line, then
  -- they start over.
  M.taps_level_entry()
  -- The CO-OP GOLD per-player totals (TASK-644): the last level's line, then
  -- they start over (victory, defeat and restart: tap.register_signals).
  -- Only at a level entry: lockstep.init sets a new store before it calls
  -- here; the connect (lockstep.init_with_transport) keeps the old one.
  local level_store = type(lockstep_ref) == "table" and lockstep_ref.store or nil
  if type(level_store) == "table" and level_store ~= M._gold_level_store then
    M._gold_level_store = level_store
    pcall(gold.new_attempt, "level entry")
  end
  -- Power 3 waits and cast times (TASK-268) belong to the level they came in.
  M._ult_ready_at, M._ult_store, M._ult_ts, M._ult_cast_at = {}, nil, nil, {}
  -- Power 1 and 2 waits (S340a-1, TASK-350) too.
  M._p1_ready_at, M._p1_store, M._p1_ts = {}, nil, nil
  -- Powers 1/2 confirmed casts (TASK-299 follow-up) too.
  M._shared_cast = {}
  -- The last level's host_state count line belongs to its store: dropped,
  -- not kept until the next host_state (S41 review).
  M._state_diag = nil
  -- Refused and unlisted hero buffs (TASK-056 item 5) count per level entry.
  M._hero_buff_refused, M._hero_buff_unlisted = 0, 0
  M._hero_buff_logged, M._hero_buff_logged_n = {}, 0
  M._hero_dust_ends = { removed = 0, queued = 0, missing = 0 }   -- TASK-357 item 2
  M._hero_buff_applied = 0
  M._holy_hero_n = 0   -- TASK-579 proof lines
  -- A client start still waiting belongs to the session and screen it came
  -- from (TASK-111, S111-4): a new connection (lockstep.init_with_transport)
  -- or a level entry (lockstep.init) drops it. A start that is taken clears
  -- itself before its level is entered.
  if M._delayed_start_battle then
    M._delayed_start_battle = nil
    local lobby = package.loaded["mod.ui.lobby"]
    if type(lobby) == "table" and lobby.cancel_countdown then pcall(lobby.cancel_countdown) end
  end
  rawset(_G, "_mp_pending_level", nil)
end

--------------------------------------------------------------------------------
-- Packet field checks (TASK-046): values from a peer are checked before any
-- write, log line or _mp_last_ping text. A bad packet is dropped whole.
--------------------------------------------------------------------------------

local MAX_CMD_TYPE_LEN = 32       -- same limit as lockstep.lua is_cmd_type
local MAX_NAME_LEN = 64           -- template / skill names (longest KR1 template: 34)
local MAX_PLAYER_ID = 8           -- lockstep.MAX_PLAYERS, used before init
local HOST_VALUE_MAX = 10000000   -- gold, lives, hp, xp (host_authority.HOST_VALUE_MAX)
local MAX_ENTITY_ID = 2147483647  -- entity ids count up from 1 (entity_db last_id)
local MAX_LEVEL_IDX = 99          -- level files are levelNN (kr1/data/levels; endless 81)
local MAX_ROUND_ID = 2147483647   -- lockstep._sync_round_id: +1 per level entry
local FALLBACK_LAST_LEVEL = 26    -- GS.last_level, kr1/game_settings.lua:25
local MAX_STARS = 3               -- km.clamp(1, 3, ...), all-desktop/screen_map.lua:1030
local MAX_GAME_MODE = 4           -- GAME_MODE_ENDLESS, all/constants.lua:347
-- A victory is saved for campaign, heroic and iron only: endless ends in
-- defeat and keeps its own per-difficulty record (all/systems.lua:180-200).
local MAX_VICTORY_MODE = 3        -- GAME_MODE_IRON, all/constants.lua:346
-- Level difficulty (TASK-059): KR1 plays 1 to 3 (DIFFICULTY_EASY..HARD,
-- all/constants.lua:348-350; GS.max_difficulty = DIFFICULTY_HARD,
-- kr1/game_settings.lua:8). Anything else, 4 included, raises in the level's
-- init (all/difficulty.lua:33, :51), so a start packet must carry 1 to 3.
local DIFFICULTY_MIN = 1
local DIFFICULTY_MAX = 3
-- The game's English words for them (LEVEL_SELECT_DIFFICULTY_CASUAL/NORMAL/
-- VETERAN, _assets/kr1-desktop/strings/en.lua:873, :1109, :951).
local DIFFICULTY_WORDS = { "CASUAL", "NORMAL", "VETERAN" }
-- Not-ready start (TASK-111): a client that has not clicked ready enters the
-- level this many seconds after the host's start_battle, counted on os.clock,
-- the clock the lobby's "LOADING LEVEL IN n" bar counts (lobby.lua
-- _countdown_duration). Wall time on Windows, so the same at any frame rate.
local NOT_READY_START_S = 10
-- A client start held for the map (or due) is dropped this long after its
-- packet (TASK-111, S111-4): a host can vanish with no disconnect reaching
-- lockstep. Honest holds are far shorter: the map's load (seconds), the 10 s
-- countdown, a joiner picking the slot on the title screen; the host waits
-- paused in sync start through all of them.
local HELD_START_MAX_AGE_S = 120
-- level_info lines (security S106-2): one per change of what is compared,
-- at most this many per level entry (M.init clears the allowance).
local LEVEL_INFO_LINES_MAX = 6
local MAX_SKILL_LEVEL = 3         -- sk.level < 3, all-desktop/screen_map.lua:6284
local BAD_LOG_FIRST = 5           -- drop lines logged per reason, then every 100th
local BAD_LOG_EVERY = 100
local MAX_WAVE_GROUP_TEXT = 9999  -- wave group numbers above this log as "?"
local WAVE_CALL_GUARD_FRAMES = 30 -- frames a taken call's flag is not a new click
-- Longest host_state lists an honest host sends (host_authority.scan_entity_state);
-- a longer list drops the packet, which is then never held (security S40-1).
-- `s`: every live entity with health that is not a hero and whose template is
-- not hero_/tower_/re_/fx_/decal_/mod_/pop_, i.e. enemies and barracks soldiers.
-- The biggest KR1 wave group spawns 940 enemies in all (kr1/data/waves,
-- level13_waves_iron group 1) and a level has at most 49 tower holders
-- (kr1/data/levels/level22_data.lua) of at most 4 soldiers (tower_elf), so
-- 940 + 196 = 1136 even if every one were alive at once; 2048 leaves room for
-- enemies that spawn others. Over Steam an honest host_state cannot pass 512
-- entries anyway: 8 KB read buffer (steam_messages.lua), >= 16 bytes an entry.
local MAX_STATE_ENTITIES = 2048
local MAX_STATE_HEROES = 16       -- `h`: one hero per player, lockstep.MAX_PLAYERS = 8
-- Client hero levels (TASK-063). SU.hero_level_up stops at level 10
-- (all/script_utils.lua:740); GS.hero_xp_thresholds has 9 steps.
local MAX_HERO_LEVEL = 10
-- xp_queued for one SU.hero_level_up call: not 0 (it returns at once on 0,
-- script_utils.lua:715) and adds km.round(0.001 * multipliers) = 0 xp
-- (both multipliers are 1 in KR1, game_settings.lua:73-78), so hero.xp stays
-- the host's.
local LEVEL_UP_NUDGE = 0.001
-- Host hero rally `rx, ry` (TASK-073): whole numbers on the map, which is
-- REF_W x REF_H = 1024 x 768 (all/constants.lua:6-7), plus half a map around
-- it for spawn exits off screen (a hero's first rally is exits[1].pos,
-- all/level_utils.lua:445-451). The host sends up to +-10000.
local MAP_W, MAP_H = 1024, 768
local RALLY_MARGIN = 512
-- cursor (TASK-056 item 4): world coords in a level, screen pixels on the map
-- (coop_ui.get_local_cursor); anything beyond this is not a real pointer.
local CURSOR_MAX = 16384
-- client_diag (TASK-056 item 1, T46-4): the client sends one every 3 s
-- (host_authority DIAG_FORWARD_INTERVAL) with up to 5 enemy samples and
-- every frozen entity. The host logs one packet per sender per MIN_GAP_S, at
-- most SAMPLES_MAX + FROZEN_MAX text lines of TEXT_MAX printable characters.
local DIAG = { MIN_GAP_S = 1.5, SAMPLES_MAX = 5, FROZEN_MAX = 10, TEXT_MAX = 200 }
-- A client copy whose rally is this close to the host's is left alone: the
-- host rounds to whole numbers (host_authority.lua rally_coord).
local RALLY_SAME_PX = 2
-- Host hero sprite prefix `pf` (TASK-073). Every KR1 hero is drawn with its
-- template name (kr1/game_templates.lua :2580 ... :5018); two have a second
-- form. Per form, what the hero's own transform sets that the player sees
-- (Ingvar go_bear / go_viking, kr1/game_scripts.lua:2708-2742; 10yr go_buffed
-- / go_normal, :3841-3886): the rally sound, the health bar offset, the walk
-- speed and whether a far rally teleports. Immunity, regen and melee range are
-- fighting and stay as TASK-063 left them. Of the attacks, a form only turns
-- off melee 1 and 2 (FORM_OFF_ATTACKS) as the transform does: their
-- animations are not in the form's sprite set. `flag` (is_bear / is_buffed)
-- is set as the transform sets it, so a copy that dies in the form reverts
-- first, as the host's does (TASK-080, set_form_flag).
local HERO_FORMS = {
  hero_ingvar = { hero = "hero_ingvar", sound = "change_rally_point_viking" },
  hero_ingvar_bear = { hero = "hero_ingvar", sound = "change_rally_point_bear",
    flag = "is_bear" },
  hero_10yr = { hero = "hero_10yr", sound = "change_rally_point_normal",
    bar = "offset_normal", speed = "max_speed_normal", teleport_off = false },
  hero_10yr_buffed = { hero = "hero_10yr", sound = "change_rally_point_buffed",
    bar = "offset_buffed", speed = "max_speed_buffed", teleport_off = true, flag = "is_buffed" },
}
-- The form's timed attack (`ba`, timed_attacks.list[2] in both scripts,
-- kr1/game_scripts.lua:2707, :3837), whose `ts` times the script's own revert.
local FORM_TIMER_ATTACK = 2
-- ba.ts while the copy is in a form: `tick_ts - ts >= duration` never holds,
-- so only the host's pf (or the copy's own death) ends the form.
local FORM_TIMER_HOLD = math.huge
-- go_bear / go_buffed set melee.attacks[1..2].disabled (kr1/game_scripts.lua
-- :2713-2715, :3844-3846): `attack`, `attack2` do not exist under the form's
-- prefix (kr1/data/game_animations.lua :6089-6111, :6207-6244). Attack 3,
-- the form's area attack, is never turned on here (the client never fights).
local FORM_OFF_ATTACKS = 2
-- Rally and form info lines per level (security S73-2), then debug.
local FOLLOW_LOG_MAX = 20
-- Ignored host hero fields (rx/ry/pf) logged at these counts only.
local IGNORED_LOG_AT = { [1] = true, [10] = true, [100] = true, [1000] = true }

-- Modifiers the game puts on a tower, per game (TASK-228; KR_GAME through
-- game_profile.game, an unknown game takes none).
-- KR1, every tower target in kr1/game_scripts.lua: Denas :2064, eb_jt :5054,
-- eb_veznan :5279, eb_blackburn :6396. Frontiers, every modifier
-- kr2/game_scripts.lua (2026 exe, decompiled) puts on a tower, at its insert
-- (templates in kr2/game_templates.lua; none of KR1's four is a KRF template):
-- the blacksurge :1610 (:129, :11704), the crossbow's eagle :2724 (:60,
-- :1810), the black dragon :5751 (:14540, :14439), the efreeti's sand :8452
-- (:12165, :12052), Umbra's tower ray :8979 (ray_umbra_tower :12644-12648,
-- whose bullet.mod the engine's ray_enemy inserts, all/scripts.lua:3639-3645;
-- :12657), the priest's consecrate :14118 (:5761, :5682) and the minotaur's
-- roar of fury :17544 (:9075, :8945).
-- Origins, every modifier kr3/game_scripts.lua (2026 exe, decompiled)
-- puts on a tower, at its insert (templates in kr3/game_templates.lua):
-- the twilight scourger's banshee :10655 (template :18030, the enemy's
-- mod_attack.mod :12026), the drow queen's block :12563 (:13990), the
-- twilight evoker's silence :10920 (:18110, :12279), Mactans's block :11849
-- (:18261), the spider boss's block :13337 (:14198, :14158), Ainyl's block
-- :14272 (:18419, :14875), the arcane crystal's buff :14892 (:18564,
-- :14979), the horn of heroism :18700 (:19357, :19275), the phoenix's
-- flaming path :8352 (:17802, :10192), stage 9's crystal serpent
-- (decal_s09_crystal_serpent_attack :20064-20106 shoots bullet_crystal_serpent,
-- whose update inserts b.mod :20190-20197; bullet.mod :20773, template
-- :20777) and the spider boss's tower kill (y_destroy_tower :13182-13209
-- shoots ray_eb_spider_tower, bullet.mod :14194, template :14202, inserted
-- by the engine's ray_enemy, all/scripts.lua:3639-3645; mod_tower_remove).
local KR1_TOWER_MODIFIERS = {
  mod_denas_tower = true, mod_jt_tower = true,
  mod_veznan_tower = true, mod_blackburn_tower = true,
}
local TOWER_MODIFIERS = {
  kr1 = KR1_TOWER_MODIFIERS,
  kr2 = {
    mod_blacksurge = true, mod_crossbow_eagle = true, mod_black_dragon = true,
    mod_efreeti = true, mod_umbra = true, mod_priest_consecrate = true,
    mod_minotaur_roaroffury = true,
  },
  kr3 = {
    mod_twilight_scourger_banshee = true, mod_drow_queen_tower_block = true,
    mod_twilight_evoker_silence = true, mod_mactans_tower_block = true,
    mod_eb_spider_tower_block = true, mod_block_tower_ainyl = true,
    mod_crystal_arcane_buff = true, mod_horn_heroism_tower = true,
    mod_phoenix_flaming_path = true, mod_crystal_serpent = true,
    mod_eb_spider_tower_remove = true,
  },
}

-- Cross-game content loaders (each has GAME and a live modifier_names()).
-- Read through package.loaded only: mod/init.lua loads them. TASK-484: every
-- enabled instance (xgame_loader.instances(), the module first), or none;
-- never one picked by a packet value. One local (the chunk's 200 limit).
local function xgame_loaders()
  local m = package.loaded["mod.content.xgame_loader"]
  if type(m) ~= "table" or type(m.instances) ~= "function" then return {} end
  local ok, list = pcall(m.instances)
  if not ok or type(list) ~= "table" then return {} end
  local out = {}
  for _, l in ipairs(list) do
    if type(l) == "table" and l.enabled == true then out[#out + 1] = l end
  end
  return out
end

-- TASK-443c3 (S443c2-1): the names of the loader's live hero sets, as a set,
-- or nil (no set_list / set_names, or set_list throws or gives no table).
-- Kept while the loader, its two functions, its set list and the entity db's
-- entities table are the same: the loader copies set templates only in
-- E:load, which makes a new entities table, and a set added or failed
-- changes the list. A scan that throws keeps the names read before the throw
-- (what the old early-return scan matched) and is not kept. The entities
-- table is held weakly (S443c3-1): an old level's db is not kept alive; once
-- collected it reads nil and misses.
function M.live_set_names(loader)
  local list_fn, names_fn = loader.set_list, loader.set_names
  if type(list_fn) ~= "function" or type(names_fn) ~= "function" then return nil end
  local ok, list = pcall(list_fn)
  if not ok or type(list) ~= "table" then return nil end
  local E = package.loaded["entity_db"]
  local db = type(E) == "table" and E.entities or false
  local c = M._live_set_cache
  if c and c.loader == loader and c.list_fn == list_fn and c.names_fn == names_fn
      and c.ref.db == db and #c.list == #list then
    local i = 1
    while i <= #list and c.list[i] == list[i] do i = i + 1 end
    if i > #list then return c.names end
  end
  local names = {}
  local built = pcall(function()
    for _, set in ipairs(list) do
      for _, name in ipairs(names_fn(set)) do
        if type(name) == "string" then names[name] = true end
      end
    end
  end)
  M._live_set_cache = built and { loader = loader, list_fn = list_fn, names_fn = names_fn,
    ref = setmetatable({ db = db }, { __mode = "v" }), list = list, names = names } or nil
  return names
end

-- R1 (TASK-298a, research cross-game-buffs.md section 3): the union over the
-- loaded games. The running game's list, plus each loader's modifiers that its
-- template is in the game now (S291a-3) and are tower modifiers at home.
local function is_tower_modifier(template)
  if (TOWER_MODIFIERS[profile.game()] or {})[template] then return true end
  for _, loader in ipairs(xgame_loaders()) do
    if (TOWER_MODIFIERS[loader.GAME] or {})[template] then
      if type(loader.modifier_names) == "function" then
        local ok, names = pcall(loader.modifier_names)
        if ok and type(names) == "table" then
          for _, name in ipairs(names) do
            if name == template then return true end
          end
        end
      end
      -- TASK-443c2: or in a hero set the loader copied into this level's db
      -- and still holds (set_list, then set_names; visual_mirror's
      -- xset_live): the priest's consecrate, the minotaur's roar.
      local live = M.live_set_names(loader)
      if live and live[template] then return true end
    end
  end
  return false
end

-- Auras the game aims at a hero: only Denas's buff aura targets its hero
-- (kr1/game_scripts.lua:2055). Malik's and 10yr's hit_aura (all/script_utils.lua
-- :1583) and the tower aura at :492 target enemies, which host_aura never sends.
local HERO_AURAS = { denas_buff_aura = true }

-- Modifiers the game can put on a hero (TASK-056 item 5; the trace with
-- every file:line is docs/research/hero-modifiers-allowlist-2026-12-17.md).
-- level: enemies, bosses and level objects of the game whose level runs.
-- player: a player's heroes, towers and items and the heroes' self-buffs,
-- by the game the hero comes from (KR1 has none: courage bans F_HERO).
local HERO_BUFFS = {
  level = {
    kr1 = { mod_poison_giant_rat = true, mod_wererat_poison = true, mod_witch_frog = true,
      mod_flareon_burn = true, mod_rotten_lesser_pestilence = true,
      mod_myconid_poison = true, mod_blackburn_stun = true, mod_burning_floor_burn = true,
      mod_elder_shaman_damage = true },
    kr2 = { mod_alien_spit = true, mod_dart_poison = true, mod_dracula_lifesteal = true,
      mod_elvira_lifesteal = true, mod_greenfin_net = true, mod_myrmidon_lifesteal = true,
      mod_poison = true, mod_saurian_king_tongue = true, mod_bluegale_damage = true },
    kr3 = { mod_bram_slap = true, mod_dark_spitters = true, mod_drider_poison = true,
      mod_gnoll_burner = true, mod_razorboar_rampage_soldier = true,
      mod_screecher_bat_stun = true, mod_son_of_mactans_poison = true,
      mod_spider_web = true, mod_twilight_elf_harasser = true,
      mod_mactans_spider_web = true, mod_snare_hee_haw = true, mod_balrog = true },
  },
  player = {
    kr1 = {},
    kr2 = { mod_priest_armor = true, mod_priest_heal = true, mod_van_helsing_beacon = true,
      mod_minotaur_dust = true },
    kr3 = { mod_xin_inspire = true, mod_catha_soul = true, mod_forest_circle = true,
      mod_bravebark_springsap = true, mod_horn_heroism_soldier = true,
      mod_elves_denas_sybarite = true, mod_xin_mind_over_body = true,
      mod_lilith_soul_eater_damage_factor = true },
  },
  GAMES = { "kr1", "kr2", "kr3" },
  LOG_MAX = 20,   -- templates with their own info line per level entry
}

-- Soldier buffs (TASK-086, the host side is TASK-085's send_soldier_buff):
-- the modifiers host_authority.SOLDIER_MODIFIERS sends on a soldier. Gerald's
-- courage (kr1/game_scripts.lua:1337-1344); the burning floor's burn
-- (:9239-9248) and the Myconid's spore poison (:6251-6260), TASK-415. Their
-- damage is inert here (soldier HP comes from the host's hp events).
-- KRO's Forest Keepers' circle of life (TASK-424), a mod_hps: drawn here,
-- its heal zeroed (SOLDIER_HEALS), since the host's heal events set the HP.
local SOLDIER_MODIFIERS = { mod_gerald_courage = true,
  mod_burning_floor_burn = true, mod_myconid_poison = true, mod_forest_circle = true,
  mod_spider_web = true,    -- KRO webspitting spider (kr3 GS:10710-10747, TASK-445b)
  mod_twilight_heretic_servant = true,   -- KRO heretic (kr3 GS:11093-11131, TASK-465)
  mod_priest_armor = true,  -- KRF priest's wings of light (kr2 GS:13869-13890, TASK-443c2)
  mod_priest_heal = true }  -- KRF priest's holy light halo, a mod_hps (kr2 GT:5691, TASK-575)
-- TASK-716: the KRO Horn's soldier glow (shop desync audit section 5); its
-- x2 and immunity are inert here (soldier HP comes from the host).
SOLDIER_MODIFIERS.mod_horn_heroism_soldier = true
M.SOLDIER_HEALS = { mod_forest_circle = true, mod_priest_heal = true }
-- TASK-465: soldier modifiers drawn at m.pos that only their maker sets (the
-- heretic's m.pos = t.pos, kr3 GS:11124; its update never sets it, :17696).
-- On M: the main chunk is at Lua's 200-local limit.
M.SOLDIER_AT_TARGET = { mod_twilight_heretic_servant = true }
-- TASK-443c2: soldier modifiers whose modifier.duration only the hero's
-- level_up(initial) writes (hero_priest.level_up, kr2 GS:13832-13838; the
-- template ships nil, GT:5746). mod_armor_buff.update compares it every tick
-- (all/scripts.lua:5164-5181), so a nil one throws there each frame.
-- On M: the main chunk is at Lua's 200-local limit.
M.SOLDIER_NEEDS_DURATION = { mod_priest_armor = true }
-- The priest's site lifts the wings fx over the target's health bar (kr2
-- GS:13888): sprites[2].offset.y = health_bar.offset.y + this.
M.PRIEST_ARMOR_FX_LIFT = 7
-- Courage skill levels; the insert multiplies by it (kr1/game_scripts.lua:8345-8353).
local MAX_BUFF_LEVEL = 3
-- Barrack slot keys as the soldier hp events check them (combat_events
-- MAX_BARRACK_SLOT, MAX_HOLDER_LEN, MAX_HOLDER_NUMBER).
local MAX_BARRACK_SLOT = 8
local MAX_HOLDER_LEN = 16
local MAX_HOLDER_NUMBER = 1000000
-- A buff stamp more than this ahead of the client tick is not trusted and is
-- applied on arrival (host_authority.VALUE_TICK_AHEAD, the same host lead cap).
local BUFF_TICK_AHEAD = 9000
-- Held buffs at most: courage buffs a handful of soldiers every 7.8 s; the
-- burning floor burns each soldier on it every 0.3 s (TASK-415), about 30 a
-- second for 9 soldiers, so 256 covers a host lead of about 8 s there; a
-- full queue applies the new one on arrival.
local MAX_HELD_BUFFS = 256
-- Soldier buff applies (S415-2): a burst of one full hold, refilled at about
-- twice the burning floor's honest 30 a second. On M: the main chunk is at
-- LuaJIT's 200-local limit.
M.SOLDIER_BUFF_BURST = 256
M.SOLDIER_BUFF_PER_S = 64
local BUFF_INFO_FIRST = 10          -- info count lines per level, then every 25th
local BUFF_INFO_EVERY = 25
-- Enemy buffs (TASK-092, the host side is TASK-091's send_enemy_buff): the
-- modifiers host_authority.ENEMY_MODIFIERS sends on an enemy, none of them a
-- soldier modifier. Shaman heal kr1/game_scripts.lua:4106-4122, Malik's
-- fissure :7336-7343, 10yr's bomb :7841-7848, Elora's chill :7424-7443; the
-- troll chieftain's rage and heal :4239-4246 (TASK-122); the demon mage's
-- shield :4336-4357 (TASK-130); the Kingpin's heals :5906-5923 (TASK-316).
local ENEMY_MODIFIERS = {
  mod_shaman_heal = true, mod_malik_stun = true, mod_10yr_stun = true, mod_elora_chill = true,
  mod_troll_rage = true, mod_troll_heal = true, mod_demon_shield = true,
  mod_kingpin_heal_self = true, mod_kingpin_heal_others = true,
  -- Gul'Thak's heal (TASK-351): enemy_shaman.update's cast (:4102-4119).
  mod_gulthak_heal = true,
  -- KRO L17/L18 unstable crystal's infuse (TASK-337a-3, kr3/game_scripts.lua
  -- :15007-15033): stun and hide; its damage never runs here.
  mod_crystal_unstable_infuse = true,
  -- TASK-415: the ranger's thorns (aura_ranger_thorn :7253-7262, a stun) and
  -- the rocketeer's speed-up (enemy_rocketeer.on_damage :4190-4198).
  mod_thorn = true, mod_rocketeer_speed_buff = true,
  -- TASK-445b: the KRF dwaarp's stomp slow (kr2 GS:3472-3500).
  mod_slow_dwaarp = true,
  -- TASK-500: the dwaarp lava's burn (all/templates.lua:792-806), level 1..3.
  mod_lava = true,
  -- TASK-472: the KRF mecha's oil slow (oil_mecha, kr2 GT:689-701), Thor's
  -- thunderclap stun (kr1 GS:8457-8533), KRO baby Malik's fissure stun
  -- (kr3 GS:9321-9358).
  mod_slow_oil = true, mod_hero_thor_stun = true, mod_baby_malik_stun = true,
  -- TASK-483: Bolin's tar slow (aura_bolin_tar, kr1 GT:9177, GS:7452-7486);
  -- Elora's bolt freeze and slow (bullet.mod, GT:8521-8533).
  mod_bolin_slow = true, mod_elora_bolt_freeze = true, mod_elora_bolt_slow = true,
  -- TASK-487: the KRF templar's bleed (its blood strike, kr2 GT:2182-2194;
  -- mod_blood all/templates.lua:702-719, a dps whose damage never runs here).
  mod_blood = true,
  -- TASK-465: KRO Wilbur's smoke slow (aura_smoke_wilbur, kr3 GT:16457; GS:8597-8611).
  mod_slow_wilbur = true,
  -- TASK-547: the KRO poison pumpkin's slow and poison (plant_poison_pumpkin
  -- ca.mods, kr3 GS:14697-14707, GT:17262-17272); level the modifier default 1.
  mod_plant_poison_pumpkin_slow = true, mod_plant_poison_pumpkin = true,
}
-- Modifiers whose maker adds duration_inc * level to the template's duration
-- before the queue (aura_ranger_thorn :7260; mod_thorn duration 0, inc 1).
local LEVEL_DURATION_MODIFIERS = { mod_thorn = true }
-- Enemy modifiers whose maker sets no level (S415-1): the host sends none, and
-- one with a level is refused. Two rocketeer speed-ups of different levels
-- would let replaces_lower save the fast walk angles as the copy's own
-- (kr1/game_scripts.lua:8175), so it would walk fast for life. On M (200-local limit).
M.ENEMY_NO_LEVEL = { mod_rocketeer_speed_buff = true }
-- The heals, zeroed here (enemy HP comes from the host). mod_troll_heal is
-- RT of mod_shaman_heal (kr1/game_templates.lua:10087), the Kingpin's two
-- register_t of it (:10280, :10284), as Gul'Thak's (:10277, heals 200), so
-- all share its fts(24) life. Each maps to the copies one enemy may take per
-- HEAL_GAP_TICKS (TASK-596). A shaman heals up to 3 hurt enemies in 95 px
-- every 8 s (:5403-5407) and a ready shaman retries every 0.5 s
-- (kr1/game_scripts.lua:4086-4121), so all shamans within 95 px of it heal
-- one enemy together: at most 6 in the wave files (L04, L06, L14, walking
-- 1 px a frame without stops). The other heals have one caster in reach
-- (Gul'Thak, the Kingpin, cooldowns 8 and 5 s) or wait out a 6 s rage (the
-- chieftain skips a raged troll, :4220-4224).
local SHAMAN_HEAL_COPIES = 6
-- Chieftains spawn in pairs and up to 4 live at once on L13 (W12 audit), each
-- healing one troll at most once per 6 s rage: 4 copies per HEAL_GAP_TICKS
-- (48 ticks). Heals are zeroed here, so HP is unchanged. The 4 is inline:
-- one more main-chunk local passes Lua's 200-local limit.
local HEAL_MODIFIERS = { mod_shaman_heal = SHAMAN_HEAL_COPIES, mod_troll_heal = 4,
  mod_kingpin_heal_self = 1, mod_kingpin_heal_others = 1, mod_gulthak_heal = 1 }
local RAGE_MODIFIER = "mod_troll_rage"
local CHILL_MODIFIER = "mod_elora_chill"
-- The demon shield (TASK-130) and its one caster, whose allowed_templates
-- (kr1/game_templates.lua:6290-6298) are the only enemies it shields.
local SHIELD_MODIFIER = "mod_demon_shield"
local SHIELD_CASTER = "enemy_demon_mage"
-- apply_enemy_buff's answer for a shield add that must wait one tick.
local SHIELD_REHOLD = "rehold"
-- Heal copies per enemy are capped per its life, fts(24) = 48 ticks
-- (kr1/game_templates.lua:10052): the heal allows duplicates, and with its
-- heal zeroed here the enemy never reaches the full HP that stops the
-- game's own repeats (security S91 checklist item 6). HEAL_MODIFIERS has the cap.
local HEAL_GAP_TICKS = 48
local DEFAULT_NET_TICK_INTERVAL = 6   -- lockstep.NET_TICK_INTERVAL when lockstep has none
-- Held enemy buffs at most: the host sends the chill about 3.7 times a second
-- per enemy (its CHILL_RESEND_GAP), 185 a second for 50 chilled enemies, so
-- 1024 covers a host lead of about 5 s; a full queue applies on arrival.
local MAX_HELD_ENEMY_BUFFS = 1024
-- Enemy buff applies, a budget on this side's own clock (the shape of
-- combat_events fx_budget_take): BURST at most, refilled PER_S per second of
-- tick_ts, about twice the honest peak above.
local ENEMY_BUFF_BURST = 512
local ENEMY_BUFF_PER_S = 360
-- Routed taps (TASK-134, the receivers of TASK-120's `tap`). The clickable
-- tower modifiers: J.T.'s ice (kr1/game_scripts.lua:5139-5205) and Vez'nan's
-- trap (:5602-5665), the trap only while lockstep.TAP_VEZNAN_TRAPS is on.
-- One table: this file's main chunk is at Lua's 200-local limit.
local TAP = {
  ICE = "mod_jt_tower",
  TRAP = "mod_veznan_tower",
  -- J.T. (eb_jt.update :4988-5016) waits for a click on his body after his
  -- death animation, next to his tap decal (eb_jt.tap_decal,
  -- kr1/game_templates.lua:7377); he is only in level 9's campaign waves.
  BOSS = "eb_jt",
  DECAL = "decal_jt_tap",
  DECAL_PX = 2,                 -- the decal is inserted at the body's pos
  BOSS_LEVEL_IDX = 9,
  BOSS_LEVEL_MODE = 1,          -- GAME_MODE_CAMPAIGN, all/constants.lua:344
  BOSS_CLICKS = 1,
  -- required_clicks: 3 on desktop, 5 on phone and tablet (game_templates.lua:10235)
  CLICKS_DEFAULT = 3,
  CLICKS_MAX = 5,
  MAX_BOSS_ID = 99999,          -- a host id, below CLIENT_ID_OFFSET (100000)
  -- Entities with taps waiting at most: the iced towers (3 per freeze) plus J.T.
  MAX_DRAIN = 16,
  -- Tower host_buffs held to their host tick at most (3 per freeze every
  -- 11 s), and the remembered holder|template|k keys that drop an exact repeat.
  MAX_HELD_BUFFS = 32,
  MAX_BUFF_KEYS = 256,
  -- A tower host_buff's duration (s) when the game site set one (TASK-275):
  -- the drow queen's last webs last 1e9 s (kr3/game_scripts.lua :12591-12599
  -- block_all_towers), her others the template's 8.
  MAX_BUFF_DURATION = 1e9,
  -- Level objects (TASK-269a, tap.OBJECTS): {obj = template, n = its rank by
  -- place among the live entities of that template} (level objects have no
  -- shared id; tap.obj_list says why the rank holds on both sides). At most
  -- OBJ_MAX_N of one template (KRO L81: 6 blossoms) and OBJ_CAP pending taps
  -- on one (each script reads one click, then plays). lockstep.lua's
  -- TAP_OBJ_MAX_N / TAP_OBJ_MAX_LEN copy OBJ_MAX_N and MAX_NAME_LEN.
  OBJ_MAX_N = 16,
  OBJ_CAP = 1,
  -- KR1's sheep (TASK-376) counts every click, 8 to kill (clicks_to_destroy,
  -- kr1/game_templates.lua:5210): pending taps up to that whole need (a tap
  -- past it can never count). Not lockstep's 3 a boundary: a late client
  -- runs two or more boundaries' packets before one drain (WARDEN-274).
  SHEEP_CAP = 8,
  -- A clickable prop's taps (interact_sync rows, TASK-706 F1) wait up to this
  -- long (s, store.tick_ts) on a side where the prop is live but outside its
  -- click window: each side rolls its windows on its own (delayed_play
  -- U.frandom, the gnome's table.random), so a drop there would click on one
  -- side only. Gnome teleport 5-10 s plus its animations; relic book, vulture,
  -- tucan, obelix play windows. Past it the taps drop as before.
  OBJ_WAIT_S = 12,
}

-- Per-packet "Executing command" line at debug for these (security S91-2):
-- an info line is also sent to the peer. A tap comes many times a second;
-- session_state logs its own line when its values change (S147-1). cursor
-- comes 5 times a second, client_diag every 3 s and logs its own lines (S056-2).
local DEBUG_LOG_CMDS = {
  host_buff = true, level_info = true, tap = true, session_state = true,
  cursor = true, client_diag = true,
}

-- A sender's packets write at most PER_S info lines a second here (S326-1,
-- lockstep's cmd_log_admit cap, CMD_INFO_PER_S): every other "Executing
-- command" line and the lines a joiner's packet writes in its handler (ready
-- state, level_loaded, ready_to_start, hero_select) go through
-- log_cap.note for the sender execute runs now (pid). Past the cap the
-- rest of that second goes to debug, with one info line saying how many.
-- Seconds on os.clock, read at the call. One local for all of it: this
-- file's main chunk sits at Lua's 200-local limit. The host (HOST_PID 1,
-- lockstep.lua:985) is never capped: its lines are the proof the tester and
-- plans read on the client, and a hostile host controls the game anyway.
local log_cap = { PER_S = 20, HOST_PID = 1, pid = nil }
M._exec_log = {}   -- [tostring(pid)] = {at, n, cut}; one per sender id

-- A window's count line, once: by the sender's next command or by flush.
function log_cap.count_line(key, w)
  if w.cut > 0 then
    log.info("Command log lines from P%s over %d/s: %d went to debug", key,
      log_cap.PER_S, w.cut)
    w.cut = 0
  end
end

-- Once a frame (check_delayed_start, S336b-2): the count line of a window
-- whose second is over shows even when that sender sent nothing since.
-- Log lines only, so the table's order doesn't matter.
function log_cap.flush()
  local now = os.clock()
  for key, w in pairs(M._exec_log) do
    if now - w.at >= 1 or now < w.at then log_cap.count_line(key, w) end
  end
end

function log_cap.admit(pid)
  if pid == log_cap.HOST_PID then return true end
  local now = os.clock()
  local key = tostring(pid)
  local w = M._exec_log[key]
  if w == nil or now - w.at >= 1 or now < w.at then
    if w ~= nil then log_cap.count_line(key, w) end
    w = { at = now, n = 0, cut = 0 }
    M._exec_log[key] = w
  end
  w.n = w.n + 1
  if w.n <= log_cap.PER_S then return true end
  w.cut = w.cut + 1
  return false
end

function log_cap.note(fmt, ...)
  if log_cap.admit(log_cap.pid) then log.info(fmt, ...) else log.debug(fmt, ...) end
end

M._bad_counts = {}
M._capped_counts = {}   -- capped_error counts (TASK-111), cleared in M.init
M._held_wave = nil      -- held wave call (TASK-124), see M.apply_held_wave_call
M._wave_log_n = {}      -- wave call drop / hold line counts, cleared in M.init
M._level_info_key, M._level_info_lines = nil, 0   -- level_info lines (TASK-059)
M._lock_check_logged = false   -- the play lock check threw once (logged once)
M._client_diag_at = {}         -- [pid] = os.clock of the last client_diag logged
M._hero_buff_refused = 0       -- host_buff on a hero refused (HERO_BUFFS), per level
M._hero_buff_unlisted = 0      -- host_buff on a hero applied though not listed, per level
-- TASK-357 item 2: the minotaur's bull-rush dust (KRF, kr2/game_templates.lua
-- :9030-9035, duration 999) ends only by the game's own queue_remove at the
-- rush's end (kr2/game_scripts.lua :17604-17650), which this side's copy
-- never reaches for the host's dust; the host sends that end as
-- {template, hero_template, rm = true}. Kept on M: the main chunk is at
-- Lua's 200-local limit.
M.HERO_DUST_MODIFIER = "mod_minotaur_dust"
M._hero_dust_ends = { removed = 0, queued = 0, missing = 0 }   -- per level
M.HERO_BUFF_INFO_MAX = 3   -- "Applied host buff" lines at info per level (N-357-1)
M._hero_buff_applied = 0   -- hero host_buffs applied, per level
M._hero_buff_logged = {}       -- [template] = true once it had its info line, per level
M._hero_buff_logged_n = 0      -- templates in _hero_buff_logged

local function is_finite(v)
  return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

local function is_whole(v)
  return is_finite(v) and v == math.floor(v)
end

local function whole_in(v, lo, hi)
  return is_whole(v) and v >= lo and v <= hi
end

local function finite_in(v, lo, hi)
  return is_finite(v) and v >= lo and v <= hi
end

local function is_name(v)
  return type(v) == "string" and #v <= MAX_NAME_LEN and v:match("^[%a_][%w_]*$") ~= nil
end

local function is_cmd_type(v)
  return type(v) == "string" and #v <= MAX_CMD_TYPE_LEN and v:match("^[%a_][%w_]*$") ~= nil
end

local function is_pid(v)
  local max = lockstep and tonumber(lockstep.MAX_PLAYERS) or MAX_PLAYER_ID
  return whole_in(v, 1, max)
end

-- A pid for log and ping text: the number, or "?" for anything else.
local function pid_text(v)
  if is_whole(v) then return string.format("%d", v) end
  return "?"
end

-- A plot holder for log text (T46-7): a short [%w_] string as level data
-- holds, or a whole number; "?" for anything else.
local function holder_text(v)
  if type(v) == "string" and #v <= MAX_HOLDER_LEN and v:match("^[%w_]+$") then return v end
  return pid_text(v)
end

-- Ping text for a host result: the requester it names (cmd_data.from_pid)
-- when that is a player id, else the sender.
local function result_pid_text(cmd_data, from_pid)
  if is_pid(cmd_data.from_pid) then return pid_text(cmd_data.from_pid) end
  return pid_text(from_pid)
end

-- hero.HERO_LIST on kr1; (TASK-387c) the running game's list only after a
-- campaign switch: that is a new table (game_profile._reset), while
-- hero.HERO_LIST stays KR1's, read at load (S387c1-4: no KR1 name there).
local function is_known_hero(v)
  if type(v) ~= "string" then return false end
  local function listed(list)
    if type(list) ~= "table" then return false end
    for _, h in ipairs(list) do
      if type(h) == "table" and h.id == v then return true end
    end
    return false
  end
  if M.running_campaign() == "kr1" then return listed(hero.HERO_LIST) end
  local ok, list = pcall(profile.hero_list)
  return ok and listed(list)
end

-- TASK-628: a ported tower's buff that its home game puts on a hero (the
-- Origins forest keepers' circle of life, kr3 player list). Fixed names:
-- [modifier] = the tower's home game and tower template. On M: the main
-- chunk is at Lua's 200-local limit.
M.PORT_HERO_BUFFS = { mod_forest_circle = { game = "kr3", tower = "tower_forest" } }

-- True while `template` is a PORT_HERO_BUFFS name in its game's HERO_BUFFS
-- player list and an enabled loader of that game has the tower live this
-- level (tower_names: copied and still in the db). The apply drops a
-- template the db lacks ("not a modifier template").
function M.port_hero_buff(template)
  local spec = M.PORT_HERO_BUFFS[template]
  if not spec or not (HERO_BUFFS.player[spec.game] or {})[template] then return false end
  for _, loader in ipairs(xgame_loaders()) do
    if loader.GAME == spec.game and type(loader.tower_names) == "function" then
      local ok, names = pcall(loader.tower_names)
      if ok and type(names) == "table" then
        for _, name in ipairs(names) do
          if name == spec.tower then return true end
        end
      end
    end
  end
  return false
end

-- How a host_buff `template` on a hero is taken (HERO_BUFFS): "listed" when
-- it is in the running game's level or player list, or in any game's player
-- list while a picked hero is not one of this game's (a cross-game hero: its
-- game is not recorded yet), or a ported tower's live hero buff
-- (M.port_hero_buff, TASK-628). Else "unlisted" (applied all the same) in KRF,
-- KRO or with a cross-game hero, where the trace is not complete, until rig
-- runs confirm the lists; nil (refused) in KR1 with KR1 heroes only.
local function hero_buff_rule(template)
  local game = profile.game()
  if (HERO_BUFFS.level[game] or {})[template] or (HERO_BUFFS.player[game] or {})[template] then
    return "listed"
  end
  local max = lockstep and tonumber(lockstep.MAX_PLAYERS) or MAX_PLAYER_ID
  for pid = 1, max do
    local pick = hero.get_player_hero(pid)
    if type(pick) == "string" and not is_known_hero(pick) then
      for _, g in ipairs(HERO_BUFFS.GAMES) do
        if HERO_BUFFS.player[g][template] then return "listed" end
      end
      return "unlisted"
    end
  end
  if M.port_hero_buff(template) then return "listed" end
  if game ~= "kr1" then return "unlisted" end
  return nil
end

-- One info line per new template per level entry, at most HERO_BUFFS.LOG_MAX
-- templates; the rest at debug. `template` passed is_name.
local function hero_buff_note(template, fmt, ...)
  local write = log.debug
  if not M._hero_buff_logged[template] and M._hero_buff_logged_n < HERO_BUFFS.LOG_MAX then
    M._hero_buff_logged[template] = true
    M._hero_buff_logged_n = M._hero_buff_logged_n + 1
    write = log.info
  end
  write(fmt, ...)
end

-- Highest level index the game saves (GS.last_level), read at run time.
local function last_level()
  local gs = package.loaded["game_settings"]
  local n = type(gs) == "table" and gs.last_level
  if whole_in(n, 1, MAX_LEVEL_IDX) then return n end
  return FALLBACK_LAST_LEVEL
end

-- An error line per key for the first few, then every 100th (TASK-111:
-- refused level starts, buff release throws). Counts clear in M.init.
-- `key` and `fmt` are literals from this file.
local function capped_error(key, fmt, ...)
  local n = (M._capped_counts[key] or 0) + 1
  M._capped_counts[key] = n
  if n <= BAD_LOG_FIRST or n % BAD_LOG_EVERY == 0 then
    log.error("%s (#%d)", string.format(fmt, ...), n)
  end
end

-- One info line per reason for the first few drops, then every 100th.
-- `what` and `field` are literals from this file, never packet text.
local function drop_bad(what, field, from_pid)
  local key = what .. ":" .. field
  local n = (M._bad_counts[key] or 0) + 1
  M._bad_counts[key] = n
  if n <= BAD_LOG_FIRST or n % BAD_LOG_EVERY == 0 then
    log.info("DROPPED %s from P%s: bad %s (#%d)", what, pid_text(from_pid), field, n)
  end
end

-- TASK-587 (N581-2): a host hero_path whose rally or a waypoint is off the
-- map or not a number is dropped whole. The bound is move_hero's own; honest
-- points are grid cell centres (grid_db.lua:388-397) or the checked click.
-- The cap is above any honest path: find_waypoints returns one point per A*
-- cell after the start (grid_db.lua:382-399), A* stays inside the grid's
-- border (grid_a_star.lua:37), and KR1's largest grid is 88 x 48 cells, so
-- at most 86 x 46 = 3956 points. Kept on M: the main chunk is at 200 locals.
M.HERO_PATH_MAX_WAYPOINTS = 4096

-- The bad field's name, or nil when the whole hero_path may apply.
function M.hero_path_bad(d)
  if not (finite_in(d.wx, -RALLY_MARGIN, MAP_W + RALLY_MARGIN)
      and finite_in(d.wy, -RALLY_MARGIN, MAP_H + RALLY_MARGIN)) then
    return "point"
  end
  local list = d.waypoints
  if list == nil then return nil end
  if type(list) ~= "table" then return "waypoints" end
  local n = 0
  for _, p in ipairs(list) do
    n = n + 1
    if n > M.HERO_PATH_MAX_WAYPOINTS then return "count" end
    if type(p) ~= "table" or not (finite_in(p.x, -RALLY_MARGIN, MAP_W + RALLY_MARGIN)
        and finite_in(p.y, -RALLY_MARGIN, MAP_H + RALLY_MARGIN)) then
      return "waypoint"
    end
  end
  return nil
end

-- client_diag values for a log line: a whole number within +-1e9 (ids and
-- counts; S056-1: 1e308 would print 309 digits), a boolean as itself,
-- anything else "?" (no peer text).
local function diag_value(v)
  if whole_in(v, -1e9, 1e9) then return string.format("%d", v) end
  if type(v) == "boolean" then return tostring(v) end
  return "?"
end

-- A client_diag text entry: printable ASCII only, at most DIAG.TEXT_MAX
-- characters; not a string: "?".
local function diag_text(v)
  if type(v) ~= "string" then return "?" end
  return (v:sub(1, DIAG.TEXT_MAX):gsub("[^%w%p ]", "?"))
end

-- host_state (host_authority.scan_entity_state): nil when every value is
-- usable, else the name of the first bad field. gold and lives finite within
-- +-HOST_VALUE_MAX (shared gold can go below zero); `s` entries {id, hp, d};
-- `h` entries {t, id, hp, xp, d} (x and y are not read); at most MAX_STATE_ENTITIES
-- and MAX_STATE_HEROES entries. `ht` is left to host_authority's hold: a bad
-- stamp is applied on arrival and counted there, never dropped here.
local function host_state_problem(cmd_data)
  if cmd_data.gold ~= nil and not finite_in(cmd_data.gold, -HOST_VALUE_MAX, HOST_VALUE_MAX) then
    return "gold"
  end
  if cmd_data.lives ~= nil
      and not finite_in(cmd_data.lives, -HOST_VALUE_MAX, HOST_VALUE_MAX) then
    return "lives"
  end
  if cmd_data.s ~= nil then
    if type(cmd_data.s) ~= "table" then return "s" end
    for i, e in ipairs(cmd_data.s) do
      if i > MAX_STATE_ENTITIES then return "s count" end
      if type(e) ~= "table" then return "s entry" end
      if not whole_in(e.id, 1, MAX_ENTITY_ID) then return "s id" end
      if e.hp ~= nil and not finite_in(e.hp, -HOST_VALUE_MAX, HOST_VALUE_MAX) then
        return "s hp"
      end
      if e.d ~= nil and type(e.d) ~= "boolean" then return "s d" end
    end
  end
  if cmd_data.h ~= nil then
    if type(cmd_data.h) ~= "table" then return "h" end
    for i, h in ipairs(cmd_data.h) do
      if i > MAX_STATE_HEROES then return "h count" end
      if type(h) ~= "table" then return "h entry" end
      if not is_name(h.t) then return "h t" end
      if h.hp ~= nil and not finite_in(h.hp, -HOST_VALUE_MAX, HOST_VALUE_MAX) then
        return "h hp"
      end
      if h.xp ~= nil and not finite_in(h.xp, 0, HOST_VALUE_MAX) then return "h xp" end
      if h.d ~= nil and type(h.d) ~= "boolean" then return "h d" end
      if h.id ~= nil and not whole_in(h.id, 1, MAX_ENTITY_ID) then return "h id" end
    end
  end
  return nil
end

-- Host hero rx/ry/pf left out by clean_host_state. Never reset, so its info
-- lines (IGNORED_LOG_AT) come at most four times per run.
M._hero_fields_ignored = 0

-- `tmpl` is the entry's `t`, checked by host_state_problem (is_name); the
-- refused value itself is never printed.
local function count_ignored(field, tmpl)
  M._hero_fields_ignored = M._hero_fields_ignored + 1
  local n = M._hero_fields_ignored
  if IGNORED_LOG_AT[n] then
    log.info("[HOST_STATE] host hero %s of %s ignored (%d ignored so far)", field,
      tostring(tmpl), n)
  end
end

-- The hero's base-form sprite prefix: its template's sprites[1].prefix,
-- which is the template name for KR1's heroes (kr1/game_templates.lua e.g.
-- :2580) but not for every KRO one (Rag's is hero_rag_layer1 and Wilbur's
-- hero_wilbur_layer1, kr3/game_templates.lua: one layer per sprite). The
-- template name when the template can't be read.
local function hero_base_prefix(tmpl)
  local E = package.loaded["entity_db"]
  local t = type(E) == "table" and type(E.entities) == "table" and E.entities[tmpl] or nil
  local sprites = type(t) == "table" and type(t.render) == "table" and t.render.sprites
  local s = type(sprites) == "table" and sprites[1]
  local pf = type(s) == "table" and s.prefix
  return type(pf) == "string" and pf or tmpl
end

-- A hero sprite prefix the template `tmpl` can have: its base form's, or a
-- form's (HERO_FORMS).
local function hero_prefix_ok(tmpl, pf)
  if type(pf) ~= "string" then return false end
  if pf == hero_base_prefix(tmpl) then return true end
  local form = HERO_FORMS[pf]
  return form ~= nil and form.hero == tmpl
end

-- A hero entry as kept: t, id, hp, xp, d (checked by host_state_problem), and
-- rx, ry, pf (TASK-073) and a boolean sd (TASK-422) only when usable; an
-- unusable one is left out and
-- counted, never dropping the packet.
local function clean_hero_entry(e)
  -- st: 1 for a stage cameo hero (TASK-469), anything else dropped.
  local out = { t = e.t, id = e.id, hp = e.hp, xp = e.xp, d = e.d, st = e.st == 1 and 1 or nil }
  if whole_in(e.rx, -RALLY_MARGIN, MAP_W + RALLY_MARGIN)
      and whole_in(e.ry, -RALLY_MARGIN, MAP_H + RALLY_MARGIN) then
    out.rx, out.ry = e.rx, e.ry
  elseif e.rx ~= nil or e.ry ~= nil then
    count_ignored("rally", e.t)
  end
  if hero_prefix_ok(e.t, e.pf) then
    out.pf = e.pf
  elseif e.pf ~= nil then
    count_ignored("form", e.t)
  end
  if type(e.sd) == "boolean" then   -- selfdestruct verdict (TASK-422)
    out.sd = e.sd
  elseif e.sd ~= nil then
    count_ignored("selfdestruct", e.t)
  end
  -- its death's skip types (TASK-422b), checked bit by bit in host_authority
  if type(e.sdt) == "number" and out.sd ~= nil then
    out.sdt = e.sdt
  elseif e.sdt ~= nil then
    count_ignored("selfdestruct types", e.t)
  end
  return out
end

-- A checked host_state as a new table holding only what apply_host_state
-- reads (security S40-1): the tick hold keeps this, not the packet body, so
-- unknown keys and hero x/y are gone. `ht` is passed as sent: host_authority
-- checks it and applies a bad stamp on arrival (counted), so only a whole
-- number in its window is ever held.
local function clean_host_state(cmd_data)
  local out = { gold = cmd_data.gold, lives = cmd_data.lives, ht = cmd_data.ht }
  if cmd_data.s ~= nil then
    local s = {}
    for i, e in ipairs(cmd_data.s) do s[i] = { id = e.id, hp = e.hp, d = e.d } end
    out.s = s
  end
  if cmd_data.h ~= nil then
    local h = {}
    for i, e in ipairs(cmd_data.h) do h[i] = clean_hero_entry(e) end
    out.h = h
  end
  return out
end

-- [DIAG:HOST_STATE] summary: one line per client tick for all the host_state
-- snapshots applied in it, written once a host_state of a later tick comes in.
-- Up to host_authority.MAX_HELD_STATES held snapshots can release in one tick
-- (security S40-4), so the apply writes no info line per entry.
M._state_diag = nil

local function flush_state_diag()
  local d = M._state_diag
  M._state_diag = nil
  if d and (d.missing > 0 or d.wrong_type > 0) then
    log.info("[DIAG:HOST_STATE] corrections=%d found=%d missing=%d wrong_type=%d kills=%d "
      .. "snapshots=%d tick=%s", d.corrections, d.found, d.missing, d.wrong_type, d.kills,
      d.snapshots, tostring(d.tick))
  end
end

-- Write out the summary when it belongs to another store or tick.
local function flush_old_state_diag(store)
  local d = M._state_diag
  if d and (d.store ~= store or d.tick ~= store.tick) then flush_state_diag() end
end

local function state_diag_for(store)
  flush_old_state_diag(store)
  if not M._state_diag then
    M._state_diag = { store = store, tick = store.tick, snapshots = 0, corrections = 0,
      found = 0, missing = 0, wrong_type = 0, kills = 0 }
  end
  return M._state_diag
end

M._level_up_errors = 0     -- SU.hero_level_up threw on a client hero

-- The level the game gives `xp` (SU.hero_level_up: level L goes up while
-- xp >= GS.hero_xp_thresholds[L]), at most MAX_HERO_LEVEL; nil without the
-- thresholds. xp is checked finite and >= 0 by host_state_problem.
local function hero_level_for_xp(xp)
  local gs = package.loaded["game_settings"]
  local steps = type(gs) == "table" and gs.hero_xp_thresholds
  if type(steps) ~= "table" or type(xp) ~= "number" then return nil end
  local level = 1
  while level < MAX_HERO_LEVEL do
    local need = steps[level]
    if type(need) ~= "number" or xp < need then break end
    level = level + 1
  end
  return level
end

-- Switches a level-up turns on that would start an ability on the client:
-- `disabled` of every timed, melee and ranged attack (each KR1 hero
-- level_up unlocks its skills there, kr1/game_scripts.lua e.g. :1247, :2572,
-- :3388) and Gerald's dodge chance (block_counter, :1236). Kept as they were
-- so a levelled-up client hero still starts nothing itself (settled: the
-- client never fights; the host's anim and proj events show the skills).
local function save_start_switches(e)
  local saved = {}
  local lists = { e.timed_attacks and e.timed_attacks.list,
    e.melee and e.melee.attacks, e.ranged and e.ranged.attacks }
  for i = 1, 3 do   -- not ipairs: a hero may lack the first list
    local list = lists[i]
    if type(list) == "table" then
      for _, a in ipairs(list) do
        if type(a) == "table" then saved[#saved + 1] = { a, a.disabled } end
      end
    end
  end
  if type(e.dodge) == "table" then saved.dodge = e.dodge.chance end
  return saved
end

local function restore_start_switches(e, saved)
  for _, s in ipairs(saved) do s[1].disabled = s[2] end
  if type(e.dodge) == "table" then e.dodge.chance = saved.dodge end
end

-- Raise a client hero to the level its host xp gives, through the game's own
-- SU.hero_level_up (one level and that level's fn_level_up per call; hero.level
-- is never set here). Called with hero.xp just set to the host's. The host's
-- level-ups also run only while its hero is alive, so a dead copy waits.
local function follow_host_level(hero_entity, store)
  local he = hero_entity.hero
  if type(he.level) ~= "number" then return end
  -- One throw stops this copy's level-ups (S63-2): not retried per packet.
  if hero_entity._mp_level_up_failed then return end
  if hero_entity.health and hero_entity.health.dead then return end
  -- Design L8 K2: a ported copy's level-ups raise its skills as the host's do.
  require("mod.coop.xhero").watch_level_ups(hero_entity)
  local target = hero_level_for_xp(he.xp)
  if not target or he.level >= target then return end
  local su = package.loaded["script_utils"]
  if type(su) ~= "table" or type(su.hero_level_up) ~= "function" then return end
  local old = he.level
  for _ = 1, MAX_HERO_LEVEL do
    if he.level >= target then break end
    local before = he.level
    local saved = save_start_switches(hero_entity)
    he.xp_queued = LEVEL_UP_NUDGE
    local ok, err = pcall(su.hero_level_up, store, hero_entity)
    he.xp_queued = 0
    restore_start_switches(hero_entity, saved)
    if not ok then
      hero_entity._mp_level_up_failed = true
      M._level_up_errors = M._level_up_errors + 1
      local n = M._level_up_errors
      if n <= BAD_LOG_FIRST or n % BAD_LOG_EVERY == 0 then
        log.error("[HOST_STATE] hero %s level-up failed (#%d): %s",
          tostring(hero_entity.template_name), n, tostring(err):sub(1, 200))
      end
      break
    end
    if he.level ~= before + 1 then break end
  end
  if he.level ~= old then
    log.info("[HOST_STATE] hero %s level %s -> %s (host xp %d)",
      tostring(hero_entity.template_name), tostring(old), tostring(he.level), he.xp)
  end
end

local function coord_text(v)
  if type(v) == "number" and v == v and v > -math.huge and v < math.huge then
    return string.format("%.0f", v)
  end
  return "?"
end

-- Rally and form info lines: FOLLOW_LOG_MAX per level at info, then debug
-- (security S73-2); M._follow_log_n is cleared in M.init only.
M._follow_log_n = 0

local function follow_log(fmt, ...)
  M._follow_log_n = M._follow_log_n + 1
  if M._follow_log_n <= FOLLOW_LOG_MAX then
    log.info(fmt, ...)
  else
    log.debug(fmt, ...)
  end
end

-- Move a client hero's rally point to the host hero's (TASK-073), e.g. after
-- Ignus's surge, which sets the host hero's nav_rally.pos and .center to where
-- he stopped and nothing else (kr1/game_scripts.lua:2992-2993). The same two
-- fields here, as new tables like the hero_path handler: the hero's own script
-- walks back to nav_rally.pos whenever it has no melee target
-- (SU.soldier_go_back_step, all/script_utils.lua:2154-2174), as the host's
-- does. No `nav_rally.new` and never a position write: `new` would run
-- y_hero_new_rally (:543), which unblocks his target (leaves a fight the host
-- hero is still in), plays the rally sound and teleports a hero with a
-- teleport (:495-500). hero_path keeps setting `new` for player moves.
-- Only a snapshot whose host tick is no older than the client tick at which
-- this hero's last hero_path ran here (`_mp_path_tick`, set from the client's
-- own store.tick) and no newer than now: the host ran that move at its
-- command tick, no later than the client did, so every such snapshot already
-- has it and an older one never sends the hero back. That holds whether the
-- client trails (snapshots held to their tick by TASK-041, released after
-- do_tick(T) and before boundary T's commands, as the host read them) or leads
-- (late snapshots applied on arrival). A same-tick snapshot writes first and
-- the hero_path then sets the same point with `new`: one walk. whole_in also
-- refuses a stamp that is not a number (a bad one is applied on arrival).
-- A dead copy is skipped (both sides' respawn rewrites the rally, :871-876),
-- and so is one whose `new` is still waiting for its script.
-- TASK-581: a move that ran inside the host hero's bullrush. The rush's walk
-- never reads nav_rally.new, and where it stops becomes the rally (kr2
-- game_scripts.lua :17619-17648, scripts.hero_minotaur.update), so the
-- host's hero stays there: its y_hero_new_rally then walks 0 px. The copy
-- walks the move (y_hero_walk_waypoints, all/script_utils.lua:510-541), which
-- holds `dest = r.pos` and reads only `new`, so a new r.pos never turned it.
-- While the copy still walks that hero_path (its rally the path's table,
-- motion.dest one of the path's points), the walk is turned in place to the
-- host's rally, as combat_events.lunge_walk_end does: the held dest and
-- motion.dest moved there and the points left dropped (an unsnapped step past
-- a point takes the next one, all/utils.lua:552-556). No `new`, no pos write.
-- Inline, no upvalue: TASK-578's net test compiles this function alone.
local function follow_host_rally(hero_entity, h, ht, store)
  if h.rx == nil or h.ry == nil then return end
  local since = hero_entity._mp_path_tick
  if type(since) ~= "number" then since = 0 end
  if not whole_in(ht, since, store.tick) then return end
  local r = hero_entity.nav_rally
  if type(r) ~= "table" or r.new then return end
  if hero_entity.health and hero_entity.health.dead then return end
  local p = r.pos
  local px = type(p) == "table" and p.x or nil
  local py = type(p) == "table" and p.y or nil
  if type(px) == "number" and type(py) == "number"
      and math.abs(px - h.rx) <= RALLY_SAME_PX and math.abs(py - h.ry) <= RALLY_SAME_PX then
    return
  end
  local w, m, turned = hero_entity._mp_path_walk, hero_entity.motion, false
  if type(w) == "table" and type(p) == "table" and w.pos == p and type(m) == "table"
      and m.arrived == false and type(m.dest) == "table" then
    local on = m.dest.x == p.x and m.dest.y == p.y
    for _, q in ipairs(w.pts) do
      if on then break end
      on = q.x == m.dest.x and q.y == m.dest.y
    end
    if on then
      p.x, p.y = h.rx, h.ry
      m.dest.x, m.dest.y = h.rx, h.ry
      if type(hero_entity.nav_grid) == "table" then hero_entity.nav_grid.waypoints = {} end
      hero_entity._mp_path_walk = nil
      turned = true
    end
  end
  r.pos = { x = h.rx, y = h.ry }
  r.center = { x = h.rx, y = h.ry }
  follow_log("[HOST_STATE] hero %s rally (%s,%s) -> (%d,%d) tick=%d%s",
    tostring(hero_entity.template_name), coord_text(px), coord_text(py), h.rx, h.ry, store.tick,
    turned and " walk=turned" or "")
end

-- A form's melee switches (FORM_OFF_ATTACKS): turned off on the step from the
-- base form into a form, with the values they had saved on the entity, and
-- put back on the step out. Saved only on that step, so flipping forms can
-- never save an "off" and the way back only restores what the base form had
-- (TASK-063's level-ups keep these switches as they are). Attack 3 is untouched.
local function form_attacks_off(hero_entity)
  local melee = hero_entity.melee
  local list = type(melee) == "table" and melee.attacks or nil
  if type(list) ~= "table" then return end
  local saved = {}
  for i = 1, FORM_OFF_ATTACKS do
    local a = list[i]
    if type(a) == "table" then
      saved[#saved + 1] = { a, a.disabled }
      a.disabled = true
    end
  end
  hero_entity._mp_form_attacks = saved
end

local function form_attacks_back(hero_entity)
  local saved = hero_entity._mp_form_attacks
  hero_entity._mp_form_attacks = nil
  if type(saved) ~= "table" then return end
  for _, s in ipairs(saved) do s[1].disabled = s[2] end
end

-- After a prefix change: the sprite's animation name (e.g. the host's
-- `toBear` or `normal_to_buffed`) may not exist under the new prefix, and a
-- missing one makes the hero's script throw for good (render sets runs = nil,
-- all/systems.lua:2018-2019; U.animation_finished then compares nil). Then
-- restart "idle", which every form has (kr1/data/game_animations.lua :6064,
-- :6097, :6152, :6207). True when restarted.
local function restart_idle_if_missing(hero_entity, sprite, store)
  -- The 2026 game loads it as klove.animation_db (lib/klove/), 2021 as animation_db.
  local adb = package.loaded["klove.animation_db"] or package.loaded["animation_db"]
  local u = package.loaded["utils"]
  if type(adb) ~= "table" or type(adb.has_animation) ~= "function" then return false end
  if type(u) ~= "table" or type(u.animation_start) ~= "function" then return false end
  if type(store.tick_ts) ~= "number" then return false end
  local name = sprite.name   -- a host `anim` event writes it: check before use
  if type(name) == "string" and adb:has_animation(sprite.prefix .. "_" .. name) then
    return false
  end
  u.animation_start(hero_entity, "idle", nil, store.tick_ts, true, 1, true)
  return true
end

-- Draw a client hero in the host hero's form (TASK-073): the sprite prefix,
-- plus what that hero's transform sets that the player sees (HERO_FORMS) and
-- its melee 1 and 2 turned off. `pf` is one of this template's prefixes
-- (clean_hero_entry), or the base form's (hero_base_prefix). The transform
-- animation itself comes as the host's `anim` event (combat_events).
-- The form flag on a copy, as go_bear / go_buffed set it (kr1/game_scripts.lua
-- :2725, :3860) and go_viking / go_normal clear it (:2737, :3876). With it the
-- copy's own script, when the copy dies in the form, plays the way back first
-- and then dies in the base set (:2758-2763, :3904-3909) as the host's does;
-- death, respawn and levelup exist in the base set only. Its own timed revert
-- (:2785, :3989) is held off by FORM_TIMER_HOLD; on the way out ba.ts is the
-- tick, as go_viking / go_normal set it (:2742, :3890). The flag gates no
-- attack the client could start: the bear and spin are melee 3 (never on
-- here), the 10yr bomb looks for enemies through U.find_enemies_in_paths,
-- which is nil on the client (target_sync).
local function form_timer(hero_entity)
  local ta = hero_entity.timed_attacks
  local list = type(ta) == "table" and ta.list or nil
  local ba = type(list) == "table" and list[FORM_TIMER_ATTACK] or nil
  return type(ba) == "table" and ba or nil
end

local function set_form_flag(hero_entity, flag, on, store)
  if not flag then return end
  hero_entity[flag] = on
  local ba = form_timer(hero_entity)
  if not ba then return end
  if on then
    ba.ts = FORM_TIMER_HOLD
  elseif type(store.tick_ts) == "number" then
    ba.ts = store.tick_ts
  end
end

-- True when a dead copy is in a form and its script still runs: the script
-- reverts it (set_form_flag), so a death snapshot leaves the form alone. The
-- flag alone can't tell: go_viking / go_normal clear it before the way-back
-- animation and set the base prefix after it (kr1/game_scripts.lua :2737-2741,
-- :3876-3884). A copy whose script died gets the base form here.
local function form_reverts_itself(hero_entity)
  local render = hero_entity.render
  local sprite = type(render) == "table" and type(render.sprites) == "table"
    and render.sprites[1] or nil
  local form = type(sprite) == "table" and type(sprite.prefix) == "string"
    and HERO_FORMS[sprite.prefix] or nil
  local ms = hero_entity.main_script
  return type(form) == "table" and form.flag ~= nil
    and form.hero == hero_entity.template_name and type(ms) == "table" and ms.co ~= nil
end

local function follow_host_form(hero_entity, pf, store)
  local tmpl = hero_entity.template_name
  if not hero_prefix_ok(tmpl, pf) then return end
  local render = hero_entity.render
  local sprite = type(render) == "table" and type(render.sprites) == "table"
    and render.sprites[1] or nil
  if type(sprite) ~= "table" or sprite.prefix == pf then return end
  local old = sprite.prefix
  local base = hero_base_prefix(tmpl)
  local was_form = old ~= base and hero_prefix_ok(tmpl, old)
  local is_form = pf ~= base
  local form = HERO_FORMS[pf]
  -- Security S80-1: a flagged form only once the copy has learned it. Its
  -- `duration` is nil until the level-up unlocks the skill at hero level 4
  -- (kr1/game_templates.lua:4035, :5094; game_scripts.lua:2692, :3806), and
  -- with the flag set the script's revert line compares against it (:2785,
  -- :3989) and stops for the level. A form without the flag is TASK-080's bug.
  if is_form and form and form.flag then
    local ba = form_timer(hero_entity)
    if not (ba and type(ba.duration) == "number") then
      count_ignored("form", tmpl)
      return
    end
  end
  sprite.prefix = pf
  if is_form and not was_form then
    form_attacks_off(hero_entity)
    set_form_flag(hero_entity, form and form.flag, true, store)
  elseif was_form and not is_form then
    form_attacks_back(hero_entity)
    set_form_flag(hero_entity, HERO_FORMS[old].flag, false, store)
  end
  if form then
    local se, bar, motion = hero_entity.sound_events, hero_entity.health_bar, hero_entity.motion
    if type(se) == "table" and se[form.sound] ~= nil then
      se.change_rally_point = se[form.sound]
    end
    if form.bar and type(bar) == "table" and bar[form.bar] ~= nil then
      bar.offset = bar[form.bar]
    end
    if form.speed and type(motion) == "table" and type(motion[form.speed]) == "number" then
      motion.max_speed = motion[form.speed]
    end
    if form.teleport_off ~= nil and type(hero_entity.teleport) == "table" then
      hero_entity.teleport.disabled = form.teleport_off or nil
    end
  end
  local idle = restart_idle_if_missing(hero_entity, sprite, store)
  follow_log("[HOST_STATE] hero %s form %s -> %s%s", tostring(tmpl), tostring(old), pf,
    idle and " (idle restarted)" or "")
end

-- Write one host_state built by clean_host_state. Runs right after the
-- client's do_tick(ht) (host_authority's tick hold, under its pcall) or on
-- arrival, so it can run long after the packet came in: it reads only its
-- two arguments and store.entities as they are now. Enemies are found by the
-- host id they were spawned with (host_authority.apply_spawns), heroes by
-- template; an entity that is gone by now counts as missing.
-- S120-1 (TASK-120 security): a J.T. copy whose `dying` is not set gets
-- on_damage's writes before an hp <= 0 or a death lands on it, so its script
-- takes the dying branch, which yields (combat_events.jt_dying_first; a no-op
-- for anything else and on the host). Without it the copy's update loops
-- without a yield (kr1/game_scripts.lua:5076-5077) and the game hangs.
local function jt_dying_before_death(entity, store)
  local ce = package.loaded["mod.hooks.combat_events"]
  if type(ce) ~= "table" or type(ce.jt_dying_first) ~= "function" then return end
  local ok, err = pcall(ce.jt_dying_first, entity, store, "host_state")
  if not ok then
    capped_error("jt_dying_first", "[HOST_STATE] jt_dying_first failed: %s",
      (tostring(err):sub(1, 160):gsub("%c", " ")))
  end
end

local function apply_host_state(data, store)
  local diag = state_diag_for(store)
  diag.snapshots = diag.snapshots + 1

  -- Apply gold and lives
  if data.gold then store.player_gold = data.gold end
  if data.lives then store.lives = data.lives end

  local entities = store.entities
  if type(entities) ~= "table" then return end

  -- Apply enemy state: HP and death only (no position snap — causes jitter)
  if data.s then
    diag.corrections = diag.corrections + #data.s
    for _, e in ipairs(data.s) do
      local entity = entities[e.id]
      -- A hero or tower is never in `s` (heroes go in `h`, towers are not
      -- synced, host_authority scan_entity_state): one at this id gets no
      -- write (S41-2). Soldiers stay: hero summons and other host-spawned
      -- soldiers come in `s`.
      local foreign = entity and (entity.hero or entity.tower)
      if entity and entity.health then
        diag.found = diag.found + 1
        -- Check if the entity at this ID is actually what the host thinks it is
        if entity.hero or entity.tower or entity.soldier then
          diag.wrong_type = diag.wrong_type + 1
          log.debug("[DIAG:STATE_MISMATCH] id=%d host_expects=enemy actual=%s tmpl=%s",
            e.id, entity.hero and "HERO" or entity.tower and "TOWER" or "SOLDIER",
            tostring(entity.template_name or "?"))
        end
        -- Sync HP from host
        if not foreign and e.hp and not entity.health.dead then
          if e.hp <= 0 then jt_dying_before_death(entity, store) end
          entity.health.hp = e.hp
        end
        -- Death
        if not foreign and e.d and not entity.health.dead then
          jt_dying_before_death(entity, store)
          entity.health.hp = -9999
          diag.kills = diag.kills + 1
        end
      elseif entity then
        -- Entity exists but has no health component — wrong entity at this ID
        diag.wrong_type = diag.wrong_type + 1
        log.debug("[DIAG:STATE_MISMATCH] id=%d entity_exists=%s but NO health component",
          e.id, tostring(entity.template_name or "?"))
      else
        diag.missing = diag.missing + 1
      end
    end
  end

  -- Apply hero state (matched by template_name — IDs may differ)
  -- Position corrections DISABLED: with host-authoritative targeting (target_sync),
  -- both clients' heroes walk toward the same enemy, so positions converge naturally.
  -- Position lerping was causing jitter (local movement AI fights corrections every tick).
  if data.h then
    for _, h in ipairs(data.h) do
      -- TASK-469: st = 1 is a stage cameo (KRO L05 hero_alleria): its own
      -- entity, never a player's hero under the same name (kr1__hero_alleria).
      local hero_entity = util.find_hero_by_template(store, h.t, h.st == 1)
      -- A hero clone (KRO hero_durax_clone, the only hero with a `clone`
      -- table: kr3 game_templates :8936-8941) shares its template with the
      -- other clones alive (cooldown 50 s, life up to 75 s), so a template
      -- match writes one clone's state into another (TASK-453). Its hp and
      -- death come by host id (combat_events dmg/die), its end by its timer.
      if hero_entity and hero_entity.clone ~= nil then hero_entity = nil end
      -- Its xp and the level it gives (hashed, sync_check `H`) come here, by
      -- the host id its entry carries (TASK-453 r3): a clone of h.t only.
      local clone = h.id ~= nil and store.entities[h.id] or nil
      if type(clone) == "table" and clone.clone ~= nil and clone.template_name == h.t
          and type(clone.hero) == "table" and h.xp then
        clone.hero.xp = h.xp
        follow_host_level(clone, store)
      end
      if hero_entity then
        -- XP, then the level it gives (TASK-063). A level-up sets hp to the
        -- new hp_max, so the host's HP is written after it.
        if h.xp and hero_entity.hero then
          hero_entity.hero.xp = h.xp
          follow_host_level(hero_entity, store)
        end
        -- h.d is the host's death state at ht, not an event. The copy
        -- respawns on its own timer, often a few ticks before the host, and
        -- a state stamped before the host's respawn still says dead (hp 0):
        -- it killed the fresh copy, which then waited a whole respawn again
        -- (TASK-456). Take the death on its edge (h.d after a live or no
        -- last value on this copy); while it holds, the hp is left alone.
        local host_dead = h.d == true
        local death_edge = host_dead and not hero_entity._mp_host_hd
        hero_entity._mp_host_hd = host_dead
        local hl = hero_entity.health
        -- A copy alive at the edge whose hp 0 missed (ignore_damage, a heal
        -- in main_script before the health step, all/systems.lua:1068) is
        -- killed again while h.d holds, until it has died since the edge
        -- (death_ts, :1071). One dead at the edge is left to its own timer.
        if death_edge then
          hero_entity._mp_hd_edge_ts = hl and not hl.dead and store.tick_ts or nil
        end
        local edge_ts = host_dead and hero_entity._mp_hd_edge_ts
        local kill = death_edge or (edge_ts and hl and (hl.death_ts or 0) < edge_ts)
        -- HP
        if hl and h.hp and (death_edge or not host_dead) then
          if hero_entity._mp_heal_note then M.holy_hero_note(hero_entity, hl.hp, h.hp) end
          hl.hp = h.hp
        end
        -- Death: set HP to 0, let game handle death pipeline
        if kill and hl and not hl.dead then
          hl.hp = 0
        end
        -- The host's selfdestruct verdict for this death (TASK-422).
        local ha = h.sd ~= nil and package.loaded["mod.net.host_authority"]
        if type(ha) == "table" and type(ha.selfdestruct_verdict) == "function" then
          pcall(ha.selfdestruct_verdict, hero_entity, h.sd, h.sdt)
        end
        -- The host hero's rally point and form (TASK-073). Dead (here or on
        -- the host): the base form, whose set has death and respawn. A copy
        -- in a form with its flag set is left to its own script, which plays
        -- the way back before the death as the host's does (TASK-080;
        -- kr1/game_scripts.lua:2758-2763, :3904-3909).
        local dead = h.d or (hero_entity.health and hero_entity.health.dead)
        if not dead then
          follow_host_rally(hero_entity, h, data.ht, store)
          follow_host_form(hero_entity, h.pf, store)
        elseif not form_reverts_itself(hero_entity) then
          follow_host_form(hero_entity, hero_base_prefix(hero_entity.template_name), store)
        end
      end
    end
  end
end

M._hold_fallbacks = 0      -- host_state applied on arrival because the hold was not usable
M._apply_errors = 0        -- such an on-arrival apply threw

-- Hand a checked host_state to host_authority's tick hold (TASK-040), which
-- applies it after the client's do_tick(ht), or at once for no or a bad
-- stamp. If the hold is missing, refuses it or throws, apply it now as before
-- TASK-041: one info line the first time, never an error in the packet path.
local function hold_host_state(data, store)
  flush_old_state_diag(store)
  local reason
  local loaded, ha = pcall(require, "mod.net.host_authority")
  if not loaded or type(ha) ~= "table" or type(ha.hold_host_state) ~= "function" then
    reason = "no host_authority.hold_host_state"
  else
    local called, held = pcall(ha.hold_host_state, data, store, apply_host_state)
    if called and held then return end
    reason = called and "refused" or ("threw: " .. tostring(held):sub(1, 200))
  end
  M._hold_fallbacks = M._hold_fallbacks + 1
  if M._hold_fallbacks == 1 then
    log.info("[HOST_STATE] tick hold not used (%s): host_state applied on arrival", reason)
  else
    log.debug("[HOST_STATE] tick hold not used (%s) #%d", reason, M._hold_fallbacks)
  end
  local applied, err = pcall(apply_host_state, data, store)
  if not applied then
    M._apply_errors = M._apply_errors + 1
    if M._apply_errors <= BAD_LOG_FIRST then
      log.error("[HOST_STATE] applying host_state failed: %s", tostring(err):sub(1, 200))
    end
  end
end

-- Hero XP and skill levels from a peer (hero_select, start_battle):
-- xp whole in [0, HOST_VALUE_MAX] (the game adds km.round(net_xp),
-- all/script_utils.lua:737), skills nil or {name = 0..3}.
local function hero_status_ok(xp, skills)
  if xp ~= nil and not whole_in(xp, 0, HOST_VALUE_MAX) then return false end
  if skills == nil then return true end
  if type(skills) ~= "table" then return false end
  for k, v in pairs(skills) do
    if not is_name(k) or not whole_in(v, 0, MAX_SKILL_LEVEL) then return false end
  end
  return true
end

-- A start_battle pid key: a pid number, or exactly its tostring form
-- (security S057-1: "01", "0x1", " 1", "+1" and "1.0" are one pid to
-- tonumber and would let one packet repeat a pid many times).
local function pid_key_ok(k)
  if type(k) == "string" then
    local n = tonumber(k)
    return n ~= nil and tostring(n) == k and is_pid(n)
  end
  return is_pid(k)
end

-- At most one entry per player (S057-1).
local function too_many_pids(t)
  local max = lockstep and tonumber(lockstep.MAX_PLAYERS) or MAX_PLAYER_ID
  local n = 0
  for _ in pairs(t) do
    n = n + 1
    if n > max then return true end
  end
  return false
end

-- start_battle (game_hooks start_level hook): nil when usable, else the first
-- bad field. Hero selections and statuses are keyed by pid (number or its
-- exact string form, at most one per player); a selection must be a hero of
-- the game, since spawning loads the atlas named after it (TASK-046 items 2
-- and 5a).
local function start_battle_problem(cmd_data)
  -- TASK-387c: the host's game, one of fuse_journey.CAMPAIGN_NAMES' keys
  -- (a fixed name, never a path). Required (the same build sends it), and
  -- checked last; until then an unknown one is checked as this game. When it
  -- is another game, or a campaign switch is running here (its game data is
  -- refilled only at the commit: S387c1-1), the level and heroes are that
  -- game's: checked again there after the travel (M.travel_for_start).
  local campaign = cmd_data.campaign
  local known = type(campaign) == "string"
    and require("mod.coop.fuse_journey").CAMPAIGN_NAMES[campaign] ~= nil
  local here = not known or M.campaign_here(campaign)
  -- Up to GS.last_level of the game running here (TASK-056): the host's
  -- start_level hook sends only levels open in its co-op save
  -- (save_sync.host_has_level, 1..last_level), so never an endless level
  -- (81, 82) and never past the campaign.
  if not whole_in(cmd_data.level_idx, 1, here and last_level() or MAX_LEVEL_IDX) then
    return "level_idx"
  end
  if cmd_data.level_mode ~= nil and not whole_in(cmd_data.level_mode, 1, MAX_GAME_MODE) then
    return "level_mode"
  end
  -- Required (TASK-059): the level is built with it, and the game raises on
  -- anything but 1 to 3. No tonumber: "3" is not a difficulty.
  if not whole_in(cmd_data.level_difficulty, DIFFICULTY_MIN, DIFFICULTY_MAX) then
    return "level_difficulty"
  end
  -- TASK-031 case 2: the host's round id for this level (game_hooks).
  if cmd_data.round_id ~= nil and not whole_in(cmd_data.round_id, 1, MAX_ROUND_ID) then
    return "round_id"
  end
  local sel = cmd_data.hero_selections
  if sel ~= nil then
    if type(sel) ~= "table" then return "hero_selections" end
    if too_many_pids(sel) then return "hero_selections count" end
    -- TASK-455 (S441-1): one hero per player, never the same hero twice.
    local seen = {}
    for pid, tmpl in pairs(sel) do
      if not pid_key_ok(pid) then return "hero_selections pid" end
      if type(tmpl) == "string" and tmpl ~= "" then
        if seen[tmpl] then return "hero_selections twice" end
        seen[tmpl] = true
      end
      -- TASK-387c (fuse.md 4c H6): a ported hero this One Kingdom lets
      -- Linirea field (hero_picks.ported_ok) passes too.
      if tmpl ~= "" and not (here and (is_known_hero(tmpl)
          or require("mod.coop.hero_picks").ported_ok(tmpl)) or not here and is_name(tmpl)) then
        return "hero_selections hero"
      end
    end
  end
  local statuses = cmd_data.hero_statuses
  if statuses ~= nil then
    if type(statuses) ~= "table" then return "hero_statuses" end
    if too_many_pids(statuses) then return "hero_statuses count" end
    for pid, status in pairs(statuses) do
      if not pid_key_ok(pid) then return "hero_statuses pid" end
      if type(status) ~= "table" or not hero_status_ok(status.xp, status.skills) then
        return "hero_statuses status"
      end
    end
  end
  if not known then return "campaign" end
  return nil
end

--------------------------------------------------------------------------------
-- TASK-426 (fuse.md 4c H6, 4b load failure): a client that drops the host's
-- start tells the host (start_refused, client to host, immediate), and the
-- host calls the round off (main_hook.on_start_refused) instead of waiting
-- for its 30 s timeout. Numbers and fixed words only.
--------------------------------------------------------------------------------

M.REFUSE_WHY = { level = true, hero = true, journey = true, screen = true }

-- start_refused's fields from a table of them (a start_battle's cmd_data or
-- a received start_refused): round_id, level_idx, campaign; nil and the bad
-- field's name when one is out of shape.
function M.refused_fields(t)
  if not whole_in(t.round_id, 1, MAX_ROUND_ID) then return nil, "round_id" end
  if not whole_in(t.level_idx, 1, MAX_LEVEL_IDX) then return nil, "level_idx" end
  local c = t.campaign
  if not (type(c) == "string"
      and require("mod.coop.fuse_journey").CAMPAIGN_NAMES[c] ~= nil) then
    return nil, "campaign"
  end
  return { round_id = t.round_id, level_idx = t.level_idx, campaign = c }
end

-- "Frontiers 3" for a known campaign and level.
function M.refused_level_text(f)
  local names = require("mod.coop.hero_picks").NAMES
  return tostring(names[f.campaign] or f.campaign) .. " " .. pid_text(f.level_idx)
end

-- The why for a start_battle_problem field.
function M.refuse_why(field)
  if type(field) == "string" and field:sub(1, 5) == "hero_" then return "hero" end
  return "level"
end

-- Client: the host's start (its start_battle cmd_data) is dropped here for
-- `why`. Sends start_refused once per round id, and keeps the line for this
-- side's map (the host's call-off quit_level then keeps it too). False when
-- nothing was sent (the host, no round id, a bad field, already sent).
function M.send_start_refused(cmd_data, why)
  if not (lockstep and not lockstep.is_host and type(cmd_data) == "table"
      and M.REFUSE_WHY[why]) then
    return false
  end
  local f = M.refused_fields(cmd_data)
  if not f or M._refused_round == f.round_id then return false end
  M._refused_round = f.round_id
  f.why = why
  local ok, sent = pcall(lockstep.send_game_command, "start_refused", f, true)
  local line = M.refused_level_text(f) .. " couldn't load here. Back to the map."
  M._refused_line = line
  rawset(_G, "_mp_last_ping", line)
  rawset(_G, "_mp_last_ping_frame", rawget(_G, "_mp_frame") or 0)
  if not (ok and sent ~= false) then
    capped_error("start_refused_send", "start_refused for round %d not sent: %s", f.round_id,
      (tostring(ok and "refused by lockstep" or sent):sub(1, 120):gsub("%c", " ")))
    return false
  end
  log.info("start_refused sent: round %d level %s:%d (%s)", f.round_id, f.campaign,
    f.level_idx, why)
  return true
end

-- Host: a peer's start_refused. Checked here as well as in lockstep (step 1):
-- only on the host, from a connected peer, every field in shape; then
-- main_hook calls the round off.
function M.receive_start_refused(cmd_data, from_pid)
  if not (lockstep and lockstep.is_host) then
    return drop_bad("start_refused", "receiver", from_pid)
  end
  local connected = lockstep.connected_players
  if type(from_pid) ~= "number" or from_pid == 0 or from_pid == lockstep.local_player_id
      or type(connected) ~= "table" or not connected[from_pid] then
    return drop_bad("start_refused", "sender", from_pid)
  end
  local f, bad = M.refused_fields(cmd_data)
  if not f then return drop_bad("start_refused", bad, from_pid) end
  if not M.REFUSE_WHY[cmd_data.why] then return drop_bad("start_refused", "why", from_pid) end
  f.why = cmd_data.why
  f.level = M.refused_level_text(f)
  local main_hook = package.loaded["mod.main_hook"]
  if type(main_hook) ~= "table" or type(main_hook.on_start_refused) ~= "function" then
    return capped_error("start_refused_hook", "start_refused from P%s: no main_hook to call"
      .. " the round off", pid_text(from_pid))
  end
  main_hook.on_start_refused(from_pid, f)
end

--------------------------------------------------------------------------------
-- Level difficulty (TASK-059): a co-op level is played on the host's value
--------------------------------------------------------------------------------

-- A difficulty KR1 can play: a whole number 1 to 3.
function M.is_difficulty(v)
  return whole_in(v, DIFFICULTY_MIN, DIFFICULTY_MAX)
end

-- " - VETERAN" for a playable difficulty, "" for anything else.
function M.difficulty_suffix(v)
  local word = M.is_difficulty(v) and DIFFICULTY_WORDS[v]
  if not word then return "" end
  return " - " .. word
end

-- The game's director (tools/game_src/main.lua:226, require("director")).
local function game_director()
  local ok, director = pcall(require, "director")
  if ok and type(director) == "table" then return director end
  return nil
end

-- Research attach point 2 (docs/research/difficulty.md, section 5): after
-- screen_map:start_level(idx, mode) the director keeps the start's table as
-- next_item_args (all/director.lua:243-246; 2026 :273) until its next update
-- builds the level's store from it (store.level_difficulty =
-- args.level_difficulty, 2026 :503). Set the difficulty there, and only in
-- the table this start just made: next_item_name "game", a new table, same
-- level and mode. item_done_callback ignores a second call (:214-218), so
-- an old table is never written. Nothing is saved: the player's own
-- setting (slot and map button) stays as it is. Returns true when written.
function M.set_start_difficulty(director, before, idx, mode, difficulty)
  local args = type(director) == "table" and director.next_item_args or nil
  if not (M.is_difficulty(difficulty) and type(director) == "table"
      and director.next_item_name == "game" and type(args) == "table" and args ~= before
      and args.level_idx == idx and args.level_mode == mode) then
    capped_error("difficulty_not_applied", "DIFFICULTY not applied: no new start of level %s"
      .. " mode %s with the director", pid_text(idx), pid_text(mode))
    return false
  end
  args.level_difficulty = difficulty
  return true
end

-- Where a client level start would land (TASK-111, security S111-1). The map
-- module keeps its director callback after the map is closed
-- (all-desktop/screen_map.lua:795-809), and the director applies it to
-- whatever screen is active: on a running level or the loading screen that
-- ends in the game's error screen. The director's map item is the module
-- util.find_screen_map returns (require("screen_map"),
-- kr1-desktop/data/director_data.lua:22, all/director.lua:371-380, :428).
--   "map":  the map is the active screen and has not handed off yet
--           (done_callback_called is cleared when it is shown, director.lua:671)
--   "wait": no map module yet (title or slot screen), or the director is
--           bringing the map up (next_item_name "map", or the map queued)
--   "no":   anything else: a level, the loading screen of a level, a comic,
--           or a map that already handed off
function M.level_start_place(screen_map)
  if not (type(screen_map) == "table" and screen_map.start_level) then return "wait" end
  local director = game_director()
  if not director then return "no" end
  if director.active_item == screen_map then
    if screen_map.done_callback_called then return "no" end
    return "map"
  end
  if director.next_item_name == "map" or director.queued_item == screen_map then
    return "wait"
  end
  return "no"
end

-- A held or due client start may run only while the co-op session it came
-- from is on and within HELD_START_MAX_AGE_S of its packet (TASK-111,
-- S111-4). DISCONNECT and a lost connection clear lockstep.enabled and
-- lobby_ready (lockstep.lua disconnect, handle_disconnect); a host that
-- vanishes silently is caught by the age. `armed_at` is the os.clock at the
-- packet. Returns true, or logs one capped line and returns false.
function M.held_start_ok(armed_at, idx, path)
  local why
  if not (lockstep and lockstep.enabled and lockstep.lobby_ready) then
    why = "the co-op session is over"
  elseif not is_finite(armed_at) or os.clock() - armed_at > HELD_START_MAX_AGE_S then
    why = string.format("older than %d s", HELD_START_MAX_AGE_S)
  end
  if not why then return true end
  capped_error("start_dropped", "Level %s %s start dropped: %s", pid_text(idx), path, why)
  return false
end

-- The capped line for a start the guard refuses: the level and the screen
-- the director is on (a game-set item name).
local function refuse_start(idx, path)
  local director = game_director()
  local ai = director and director.active_item
  local on = type(ai) == "table" and ai.item_name or nil
  capped_error("start_refused", "Level %s %s start refused: the map is not the active"
    .. " screen (director on %s)", pid_text(idx), path,
    (tostring(on):sub(1, 20):gsub("%c", " ")))
end

-- Client: enter level idx/mode from the map on the host's difficulty (the
-- ready, pending and delayed paths). Without a playable difficulty nothing
-- starts, and only from the active map (TASK-111): anywhere else the start
-- is refused with a capped line. The caller sets _mp_start_executing and
-- holds the pcall. round_id (TASK-031 case 2) is the host's start_battle
-- round id (checked by start_battle_problem) or nil. start (TASK-426): the
-- start_battle's cmd_data, or nil; a refusal tells the host through it.
function M.start_level_with_difficulty(screen_map, idx, mode, difficulty, round_id, start)
  if not M.is_difficulty(difficulty) then
    capped_error("start_no_difficulty", "Level %s start refused: no difficulty from the host",
      pid_text(idx))
    M.send_start_refused(start, "level")
    return false
  end
  -- TASK-387c r2 (S387c1-1): every client start, at the moment it runs, is a
  -- level of the game running now (a held start can outlive a switch).
  if not whole_in(idx, 1, last_level()) then
    capped_error("start_level_range", "Level %s start refused: past this game's last level"
      .. " %d", pid_text(idx), last_level())
    M.send_start_refused(start, "level")
    return false
  end
  if M.level_start_place(screen_map) ~= "map" then
    refuse_start(idx, "client")
    M.send_start_refused(start, "screen")
    return false
  end
  -- Taken only here, at a start that goes ahead: this level's lockstep.init
  -- (+1 at entry) then arms the host's round whatever each side played
  -- before. A refused start leaves the counter alone (a level already on
  -- its way keeps its own round).
  if round_id ~= nil and lockstep then
    lockstep._sync_round_id = round_id - 1
    log.info("Sync start round_id %d taken from the host's start_battle (level %d)",
      round_id, idx)
  end
  -- TASK-429c: the stage's thunder level, only at a start that goes ahead and
  -- after a travel's switch (S429c-2: lockstep checked outside the pcall).
  if lockstep then pcall(lockstep.apply_start_thunder, start, log_cap.HOST_PID) end
  local director = game_director()
  local before = director and director.next_item_args
  screen_map:start_level(idx, mode)
  if not M.set_start_difficulty(director, before, idx, mode, difficulty) then return false end
  local ud = screen_map.user_data
  local own = type(ud) == "table" and ud.difficulty or nil
  log.info("DIFFICULTY level %d mode %d: playing the host's %d (own setting %s,"
    .. " setting left unchanged)", idx, mode, difficulty,
    (tostring(own):sub(1, 20):gsub("%c", " ")))
  return true
end

--------------------------------------------------------------------------------
-- Play lock (TASK-032): host drops gameplay requests until its heroes are in
--------------------------------------------------------------------------------

-- Commands the host refuses while hero_spawn.play_locked() holds on the host.
-- start_countdown is not here: it is the pause-resume countdown (PAUSE_CONTROL
-- in lockstep.lua), not a round start; the round starts with call_wave.
-- set_rally/set_tower_point are here because some levels start with towers
-- already placed (level 5 archers, level 7 iron barracks, level 9 mages).
-- hero_path is the host's own result; a client never sends it legitimately.
M.HERO_LOCKED_COMMANDS = {
  build_tower = true, sell_tower = true, upgrade_power = true,
  buy_soldier = true, call_wave = true,
  set_rally = true, set_tower_point = true,
  use_power_1 = true, use_power_2 = true, use_power_3 = true,
  move_hero = true, hero_path = true,
  use_shop_item = true,   -- TASK-716 (SH-R7): items wait for the heroes too
  buy_attack = true,
}

-- DROPPED lines logged per level; later drops are only counted.
local MAX_DROP_LOGS_PER_LEVEL = 20
M._drops = { lock = nil, count = 0 }

-- Host only: true (and a log line, up to MAX_DROP_LOGS_PER_LEVEL per level)
-- when a gameplay command must be dropped because the host's own "all heroes
-- in" has not happened yet. lockstep.lua calls it for every client command
-- before relaying or storing it; execute() below calls it for everything.
function M.host_drops_before_heroes_in(cmd_type, from_pid)
  if not M.HERO_LOCKED_COMMANDS[cmd_type] then return false end
  if not (lockstep and lockstep.is_host) then return false end
  if not hero_spawn.play_locked() then return false end
  local d = M._drops
  if d.lock ~= hero_spawn._play_lock then  -- new level: new lock object
    d.lock, d.count = hero_spawn._play_lock, 0
  end
  d.count = d.count + 1
  if d.count <= MAX_DROP_LOGS_PER_LEVEL then
    log.info("DROPPED %s from P%s: heroes not in yet (host lock)", tostring(cmd_type),
      tostring(from_pid))
  elseif d.count == MAX_DROP_LOGS_PER_LEVEL + 1 then
    log.info("DROPPED more than %d commands this level; further drops are only counted",
      MAX_DROP_LOGS_PER_LEVEL)
  end
  return true
end

-- Host requests that are handled on the host only (they produce a _confirmed
-- result or a hero_path later), so dropping them here is the same on every side.
local HOST_ONLY_REQUESTS = {
  move_hero = true, use_power_1 = true, use_power_2 = true, use_power_3 = true,
  buy_soldier = true,   -- TASK-119 step B: a client ignores the request
  use_shop_item = true,   -- TASK-716: the host's own request is gated too
}

-- True for a command from the host's own pid that must not be gated at
-- execution: the host already queued it into tick-sync, the client runs it
-- too, so dropping it only here would split the two sides. That covers its
-- confirmed powers, hero_path and its own simple commands (e.g. call_wave).
-- Only an unconfirmed move/power/buy request from the host is still gated.
-- Anything from another pid is gated like a request (security G-3).
local function is_own_host_result(cmd_type, cmd_data, from_pid)
  if not (lockstep and from_pid == lockstep.local_player_id) then return false end
  local confirmed = type(cmd_data) == "table" and cmd_data._confirmed == true
  return not (HOST_ONLY_REQUESTS[cmd_type] and not confirmed)
end

--------------------------------------------------------------------------------
-- Soldier buffs from the host (TASK-086). A buff names a barrack soldier by
-- holder and slot (bh/bs) or a host-spawned soldier by host id (tid), with
-- the host tick k it was queued at; the host's modifier enters at the start
-- of k+1. It is held until the client's tick reaches k, so the slot is read
-- when this side's soldier in it is the one the host buffed (a soldier can be
-- replaced in a slot while the host leads), and the game's own courage
-- insert then runs on the same tick as the host's. That insert's 15% heal is
-- kept: the host sends no heal event for it (the modifier inserts before the
-- host's HP snapshot of that tick, combat_events snapshot_hp), so the local
-- heal is the only way this side's HP gets it.
--------------------------------------------------------------------------------

M._held_buffs, M._held_buff_n, M._held_buffs_store = {}, 0, nil
M._buff_stats = { applied = 0, not_found = 0, held = 0, late = 0, bad_stamp = 0,
  overflow = 0, errors = 0, budget = 0, unready = 0 }
-- Soldier buff applies, a budget on this side's tick_ts (S415-2, the enemy
-- path's shape): M.SOLDIER_BUFF_BURST at most, refilled M.SOLDIER_BUFF_PER_S
-- a second; full again when the clock goes back (a new store or a restart).
-- On M, not a local (the 200-local limit).
M._soldier_budget, M._soldier_budget_ts = M.SOLDIER_BUFF_BURST, nil

function M._soldier_budget_take(now_ts)
  if not is_finite(now_ts) then now_ts = 0 end
  local last = M._soldier_budget_ts
  if last == nil or now_ts < last then
    M._soldier_budget = M.SOLDIER_BUFF_BURST
  else
    M._soldier_budget = math.min(M.SOLDIER_BUFF_BURST,
      M._soldier_budget + (now_ts - last) * M.SOLDIER_BUFF_PER_S)
  end
  M._soldier_budget_ts = now_ts
  if M._soldier_budget < 1 then return false end
  M._soldier_budget = M._soldier_budget - 1
  return true
end

-- Holder id and slot as combat_events holder_ok / slot_ok check them.
local function buff_holder_ok(v)
  if type(v) == "string" then
    return #v >= 1 and #v <= MAX_HOLDER_LEN and v:match("^[%w_]+$") ~= nil
  end
  return whole_in(v, 0, MAX_HOLDER_NUMBER)
end

-- This side's live barrack soldier in slot bs of the barrack on holder bh, by
-- the same rule as the soldier hp events (combat_events find_slot_soldier):
-- listed in that slot by its tower, naming that tower back, alive, in the store.
local function find_slot_soldier(store, bh, bs)
  for _, t in pairs(store.entities) do
    if t.tower and t.tower.holder_id == bh and t.barrack and not t.pending_removal then
      local soldiers = t.barrack.soldiers
      local sl = type(soldiers) == "table" and soldiers[bs] or nil
      if type(sl) == "table" and not sl.hero and type(sl.soldier) == "table"
          and (sl.soldier.tower_id == t.id or sl.soldier.tower_id == t)   -- kr3 :1406
          and type(sl.health) == "table"
          and not sl.health.dead and not sl.pending_removal
          and sl.id ~= nil and store.entities[sl.id] == sl then
        return sl
      end
      return nil
    end
  end
  return nil
end

-- The soldier a checked buff names, or nil: a host id only for a live
-- host-spawned soldier that is not a hero.
local function soldier_buff_target(store, b)
  if b.bh ~= nil then return find_slot_soldier(store, b.bh, b.bs) end
  local e = store.entities[b.tid]
  if type(e) == "table" and e._host_spawned and not e.hero and type(e.soldier) == "table"
      and type(e.health) == "table" and not e.health.dead and not e.pending_removal then
    return e
  end
  return nil
end

-- A soldier buff body as kept (no holder_id, no hero_template), or nil and
-- the bad field: template on SOLDIER_MODIFIERS; exactly one of bh+bs and tid;
-- level 1..3; source_id absent or an id. k is checked where it is held.
local function clean_soldier_buff(d)
  if not SOLDIER_MODIFIERS[d.template] then return nil, "soldier modifier" end
  local by_slot = d.bh ~= nil or d.bs ~= nil
  if by_slot == (d.tid ~= nil) then return nil, "soldier target" end
  if by_slot and not (buff_holder_ok(d.bh) and whole_in(d.bs, 1, MAX_BARRACK_SLOT)) then
    return nil, "soldier slot"
  end
  if not by_slot and not whole_in(d.tid, 1, MAX_ENTITY_ID) then return nil, "soldier tid" end
  if not whole_in(d.level, 1, MAX_BUFF_LEVEL) then return nil, "level" end
  if d.source_id ~= nil and not whole_in(d.source_id, 1, MAX_ENTITY_ID) then
    return nil, "source_id"
  end
  return { template = d.template, bh = d.bh, bs = d.bs, tid = d.tid, level = d.level,
    source_id = d.source_id, k = d.k }
end

local function buff_text(b)
  if b.bh ~= nil then return "h:" .. tostring(b.bh) .. ":" .. tostring(b.bs) end
  return "id=" .. tostring(b.tid)
end

-- Queue a modifier made from a host buff past host_authority's insert filter.
-- Its insert then runs under host_authority's pcall with rollback (H-3).
-- S122-1: the game's remove finds its target by id (mod_troll_rage.remove
-- kr1/game_scripts.lua:8223-8240, mod_gerald_courage.remove :8372-8389), and
-- a host spawn can give that id to another unit, whose missing melee or
-- damage fields throw inside do_tick with no pcall. So the remove undoes
-- only on the unit the insert changed, while that unit still holds the id.
-- main_script is this entity's own table (create_entity copies it).
local function bind_modifier_target(m)
  local ms = m.main_script
  if type(ms) ~= "table" or type(ms.insert) ~= "function"
      or type(ms.remove) ~= "function" then
    return
  end
  local game_insert, game_remove = ms.insert, ms.remove
  ms.insert = function(this, st, script)
    this._mp_target = st.entities[this.modifier.target_id]
    return game_insert(this, st, script)
  end
  ms.remove = function(this, st, script)
    if this._mp_target == nil or st.entities[this.modifier.target_id] ~= this._mp_target then
      return true
    end
    return game_remove(this, st, script)
  end
end

local function queue_host_modifier(m)
  m._mp_filtered = true   -- skip the insert_entity hook
  m._mp_approved = true   -- inserted under host_authority's pcall with rollback (H-3)
  bind_modifier_target(m)
  local loaded, ha = pcall(require, "mod.net.host_authority")
  if loaded and type(ha) == "table" and type(ha.queue_host_entity) == "function" then
    -- none while the insert hook is off (S053-4, TASK-329)
    ha.queue_host_entity(lockstep.simulation, m)
  elseif loaded and type(ha) == "table" and ha._original_queue_insert then
    ha._original_queue_insert(lockstep.simulation, m)
  else
    lockstep.simulation:queue_insert_entity(m)
  end
end

-- TASK-443c2: a soldier's or hero's host buff modifier made from `tpl`, or
-- nil. Refused (debug, counted as _buff_stats.unready) when the template
-- lacks the duration only level_up(initial) writes (SOLDIER_NEEDS_DURATION).
-- The priest's wings fx goes over the target's health bar as the game's
-- site puts it (S443c2-2: the hero path shares this).
function M.ready_modifier(E, template, tpl, target)
  if M.SOLDIER_NEEDS_DURATION[template] and type(tpl.modifier.duration) ~= "number" then
    local st = M._buff_stats
    st.unready = st.unready + 1
    log.debug("[BUFF] %s on id=%s refused: its duration is not set here (unready=%d)",
      template, tostring(target.id), st.unready)
    return nil
  end
  local m = E:create_entity(template)
  if not (m and m.modifier) then return nil end
  if template == "mod_priest_armor" then
    local s2 = type(m.render) == "table" and type(m.render.sprites) == "table"
      and m.render.sprites[2]
    local bar = type(target.health_bar) == "table" and target.health_bar.offset
    if type(s2) == "table" and type(s2.offset) == "table" and type(bar) == "table"
        and is_finite(bar.y) then
      s2.offset.y = bar.y + M.PRIEST_ARMOR_FX_LIFT
    end
  end
  return m
end

-- TASK-579: the proof line for a zeroed heal on a hero. At the first host_state
-- HP write after a SOLDIER_HEALS host_buff, both HP values (equal when the
-- copy added nothing). Info for the first HOLY_HERO_LOG_MAX per level, then debug.
M.HOLY_HERO_LOG_MAX = 300
M._holy_hero_n = 0
function M.holy_hero_note(hero_entity, before, host_hp)
  local heal = hero_entity._mp_heal_note
  hero_entity._mp_heal_note = nil
  M._holy_hero_n = M._holy_hero_n + 1
  local write = M._holy_hero_n <= M.HOLY_HERO_LOG_MAX and log.info or log.debug
  write("[HOLY] hero %s client_before=%s host=%s (%s, #%d this level)",
    tostring(hero_entity.template_name), tostring(before), tostring(host_hp),
    tostring(heal), M._holy_hero_n)
end

-- Insert the game's own modifier on the soldier (its insert script draws the
-- glow, adds damage and armor, and heals 15%; mod_track_target removes it
-- after 6 s). The damage and armor are inert here: the client clears
-- damage_queue and its soldiers fight only through the host's events.
local function apply_soldier_buff(b, store)
  local st = M._buff_stats
  local target = soldier_buff_target(store, b)
  if not target then
    st.not_found = st.not_found + 1
    log.debug("[BUFF] %s on %s: no such soldier here (not found=%d)", b.template,
      buff_text(b), st.not_found)
    return
  end
  if not M._soldier_budget_take(store.tick_ts) then
    st.budget = st.budget + 1
    local write = st.budget <= BAD_LOG_FIRST and log.info or log.debug
    write("[BUFF] soldier buff refused (budget, #%d this level): %s", st.budget, b.template)
    return
  end
  local E = package.loaded["entity_db"]
  local tpl = type(E) == "table" and type(E.entities) == "table" and E.entities[b.template]
  if type(tpl) ~= "table" or not tpl.modifier then return end
  local m = M.ready_modifier(E, b.template, tpl, target)
  if not (m and m.modifier) then return end
  if M.SOLDIER_HEALS[b.template] then
    if type(m.hps) ~= "table" then return end
    -- All four: its update adds level x heal_inc to the 0s (all/scripts.lua:5043-5051).
    m.hps.heal_min, m.hps.heal_max = 0, 0
    m.hps.heal_inc, m.hps.heal_min_inc, m.hps.heal_max_inc = nil, nil, nil
  end
  m.modifier.target_id = target.id
  m.modifier.source_id = b.source_id
  m.modifier.level = b.level
  if M.SOLDIER_AT_TARGET[b.template] then m.pos = target.pos end   -- TASK-465
  queue_host_modifier(m)
  st.applied = st.applied + 1
  log.debug("[BUFF] applied %s level %d on %s id=%s tick=%s k=%s", b.template, b.level,
    buff_text(b), tostring(target.id), tostring(store.tick), tostring(b.k))
  -- info for the first BUFF_INFO_FIRST per level, then debug (S415-4: the
  -- burning floor sends about 30 a second, and info lines go to the peer).
  local write = st.applied <= BUFF_INFO_FIRST and log.info or log.debug
  write("[BUFF] client soldier buffs applied=%d this level (not found=%d, held=%d, "
    .. "late=%d, bad stamp=%d, overflow=%d, budget=%d)", st.applied, st.not_found, st.held,
    st.late, st.bad_stamp, st.overflow, st.budget)
end

local function apply_soldier_buff_safe(b, store)
  local ok, err = pcall(apply_soldier_buff, b, store)
  if not ok then
    local st = M._buff_stats
    st.errors = st.errors + 1
    if st.errors <= BAD_LOG_FIRST then
      log.error("[BUFF] applying %s failed: %s", b.template, tostring(err):sub(1, 200))
    end
  end
end

-- Hold a checked buff until the client tick reaches k, or apply it now: k
-- missing or not a whole number in 0..tick+BUFF_TICK_AHEAD (counted), k
-- already reached, or a full queue (O(1)).
local function hold_soldier_buff(b, store)
  local st = M._buff_stats
  local now = store.tick
  if not is_whole(now) or not whole_in(b.k, 0, now + BUFF_TICK_AHEAD) then
    st.bad_stamp = st.bad_stamp + 1
    return apply_soldier_buff_safe(b, store)
  end
  if b.k <= now then
    st.late = st.late + 1
    return apply_soldier_buff_safe(b, store)
  end
  if M._held_buffs_store ~= store then
    M._held_buffs, M._held_buff_n, M._held_buffs_store = {}, 0, store
  end
  if M._held_buff_n >= MAX_HELD_BUFFS then
    st.overflow = st.overflow + 1
    return apply_soldier_buff_safe(b, store)
  end
  M._held_buff_n = M._held_buff_n + 1
  M._held_buffs[M._held_buff_n] = b
  st.held = st.held + 1
end

-- Apply the held buffs whose k the client tick has reached. Called once a
-- frame (check_delayed_start, from lockstep.update in the present hook, after
-- the frame's tick): one queued at tick k enters at the start of k+1, as the
-- host's did. A held buff of another store (a new level) is dropped.
local function release_held_buffs()
  if M._held_buff_n == 0 then return end
  local store = lockstep and lockstep.store
  if type(store) ~= "table" or store ~= M._held_buffs_store then
    M._held_buffs, M._held_buff_n, M._held_buffs_store = {}, 0, nil
    return
  end
  local now = store.tick
  if not is_whole(now) then return end
  local keep = {}
  for i = 1, M._held_buff_n do
    local b = M._held_buffs[i]
    if b.k <= now then apply_soldier_buff_safe(b, store) else keep[#keep + 1] = b end
  end
  M._held_buffs, M._held_buff_n = keep, #keep
end

--------------------------------------------------------------------------------
-- Enemy buffs from the host (TASK-092). The host's host_buff for a modifier on
-- a synced enemy (TASK-091): {template, tid, level, source_id, k}, tid the
-- host id that host_spawns gave this side's copy. Held to k in its own queue,
-- with the soldier buffs' trust window, then the game's own modifier runs on
-- the copy through the game's insert, so the game refuses one where it
-- refuses the host's (a dead target, vis bans, the heal on full HP,
-- mod_lifecycle's same-template reset). What each one does here:
--   stuns  mod_stun (all/scripts.lua:4689-4838): unit.stun_count and
--          is_stunned, which stand the enemy in its idle animation
--          (script_utils.lua:3184-3189), and the stun sprite.
--   chill  mod_slow (all/scripts.lua:5309-5344): motion.max_speed times this
--          side's own template factor, divided back on remove.
--   heals  mod_hps (all/scripts.lua:5000-5107) with heal_min = heal_max = 0:
--          the effect is drawn and the HP left alone, since enemy HP comes
--          from the host's heal events (shaman and troll heal alike).
--   rage   mod_troll_rage (kr1/game_scripts.lua:8199-8240): max_speed plus
--          extra_speed for 6 s and the glow, as on the host; its armor and
--          melee damage are inert here (the copy fights only through the
--          host's events).
--   shield mod_demon_shield (kr1/game_scripts.lua:8245-8306): the glow, and
--          on_damage set on the copy, inert here (enemy HP comes from the
--          host). It ends by hits on the host, which this side never runs,
--          so the host sends the end too: {template, tid, k, rm = true}
--          (TASK-130), held in the same list as the adds.
--   thorns mod_thorn (kr1/game_scripts.lua:7914-8010): the vines and a stun
--          for 1 s per thorn level, the level-scaled duration set here as
--          the aura does (TASK-415); its damage is inert here.
--   speed  mod_rocketeer_speed_buff (:8164-8195): max_speed x3.6 and the
--          fast walk angles for 2 s (TASK-415).
-- source_id is never read (for stuns and the chill it is a host aura id this
-- side doesn't have), and level is written only when the packet has one
-- (never on a shield: security C6d).
--------------------------------------------------------------------------------

local function new_enemy_buff_stats()
  return { applied = 0, held = 0, on_time = 0, late = 0, bad_stamp = 0, overflow = 0,
    not_found = 0, not_found_dead = 0, not_found_absent = 0, store_gap = 0, repeats = 0,
    heal_gap = 0, budget = 0, errors = 0, shield_ends = 0, shield_ends_queued = 0,
    shield_ends_missing = 0, shield_adds_cancelled = 0, shield_bad_target = 0, bad_factor = 0,
    by_tmpl = {}, diag = {}, logged = false }
end
M._enemy_buff_stats = new_enemy_buff_stats()
-- TASK-472: the oil slick's slow and the two hero stuns get a per-id info
-- line (first ENEMY_DIAG_FIRST per template per level, then debug) so the
-- tester can pair the client's copy with the host's id and tick. On M: the
-- main chunk is at Lua's 200-local limit.
M.ENEMY_DIAG_TEMPLATES = { mod_slow_oil = true, mod_hero_thor_stun = true,
  mod_baby_malik_stun = true }
M.ENEMY_DIAG_FIRST = 30
-- The hold, keyed on its store, that store's restart_count and the last tick
-- seen (a game:restart keeps the store and starts the ticks over, S130-1).
M._held_enemy_buffs, M._held_enemy_buff_n, M._held_enemy_buffs_store = {}, 0, nil
M._held_enemy_buffs_restarts, M._held_enemy_buffs_tick = nil, nil
-- Shield adds held per tid, and per tid the highest k of an end applied
-- while one was held: held adds at or below it are dropped (security C8).
-- Entries exist only while the tid has a held add.
M._held_shield_adds, M._shield_cancel_k = {}, {}
-- Repeat keys applied in net tick _enemy_seen_nt of this side's tick
-- ("tid:template", the chill "tid:template:tick"); replaced when the net
-- tick moves on.
M._enemy_seen_nt, M._enemy_seen = nil, {}
-- ["tid:template"] = this side's ticks of its heal copies, oldest first; ticks
-- older than HEAL_GAP_TICKS are dropped when the net tick moves on.
M._heal_last = {}
M._enemy_budget, M._enemy_budget_ts = ENEMY_BUFF_BURST, nil
M._enemy_buff_signals = false   -- game-victory / game-defeat registered (once per process)

-- An enemy buff body as kept, or nil and the bad field. The template has
-- passed ENEMY_MODIFIERS; no bh or bs; tid an id; level absent or 1..3, and
-- absent for ENEMY_NO_LEVEL. source_id is not read. k is checked where it is held.
local function clean_enemy_buff(d)
  if d.bh ~= nil or d.bs ~= nil then return nil, "enemy target" end
  if not whole_in(d.tid, 1, MAX_ENTITY_ID) then return nil, "enemy tid" end
  if d.level ~= nil and (M.ENEMY_NO_LEVEL[d.template]
      or not whole_in(d.level, 1, MAX_BUFF_LEVEL)) then
    return nil, "enemy level"
  end
  return { template = d.template, tid = d.tid, level = d.level, k = d.k }
end

-- A shield end as kept, rebuilt (security C2): the caller has checked
-- rm == true and the template. level and source_id are not read.
local function clean_shield_end(d)
  if d.bh ~= nil or d.bs ~= nil then return nil, "enemy target" end
  if not whole_in(d.tid, 1, MAX_ENTITY_ID) then return nil, "enemy tid" end
  return { template = SHIELD_MODIFIER, tid = d.tid, k = d.k, rm = true }
end

-- This side's copy of host enemy tid, or nil: a live host-spawned enemy, not
-- leaving, with the tables the modifiers' scripts read (health, unit,
-- motion, vis, render.sprites[1]; security S91 checklist item 2, after
-- combat_events fx_enemy). A flyer is not refused: the gulaemon turns
-- F_FLYING on and off as it runs (kr1/game_scripts.lua:4515, :4537), so the
-- host can chill one and this side's copy may fly when the host's walks.
local function enemy_buff_target(store, b)
  local e = store.entities[b.tid]
  if type(e) ~= "table" or not e._host_spawned or type(e.enemy) ~= "table"
      or e.pending_removal or type(e.health) ~= "table" or e.health.dead
      or type(e.unit) ~= "table" or type(e.motion) ~= "table" or type(e.vis) ~= "table"
      or type(e.render) ~= "table" or type(e.render.sprites) ~= "table"
      or type(e.render.sprites[1]) ~= "table" then
    return nil
  end
  -- The rage's insert raises motion.max_speed before it reads melee.attacks
  -- (kr1/game_scripts.lua:8199-8221): without them a throw would leave the
  -- speed raised with no modifier to lower it.
  if b.template == RAGE_MODIFIER and (type(e.melee) ~= "table"
      or type(e.melee.attacks) ~= "table" or type(e.health.armor) ~= "number") then
    return nil
  end
  -- The Kingpin's heal on himself (TASK-316, S316-1): his copy only
  -- (targets = {this}, kr1/game_scripts.lua:5906-5909).
  if b.template == "mod_kingpin_heal_self" and e.template_name ~= "eb_kingpin" then
    return nil
  end
  -- The unstable crystal's infuse (TASK-337a-3, S337a-2): only the gnolls
  -- its attack allows (kr3/game_templates.lua crystal_unstable
  -- attacks.list[2].allowed_templates), and only with the ui its script
  -- writes (kr3/game_scripts.lua :17942).
  if b.template == "mod_crystal_unstable_infuse" and (type(e.ui) ~= "table"
      or (e.template_name ~= "enemy_gnoll_reaver" and e.template_name ~= "enemy_gnoll_burner")) then
    return nil
  end
  return e
end

-- Take one apply from the budget, refilled on this side's tick_ts; full
-- again when the clock goes back (a new store or a restart).
local function enemy_budget_take(now_ts)
  if not is_finite(now_ts) then now_ts = 0 end
  local last = M._enemy_budget_ts
  if last == nil or now_ts < last then
    M._enemy_budget = ENEMY_BUFF_BURST
  else
    M._enemy_budget = math.min(ENEMY_BUFF_BURST,
      M._enemy_budget + (now_ts - last) * ENEMY_BUFF_PER_S)
  end
  M._enemy_budget_ts = now_ts
  if M._enemy_budget < 1 then return false end
  M._enemy_budget = M._enemy_budget - 1
  return true
end

-- The caps (security S91 checklist item 6), before create_entity: nil when
-- the buff may go in now, else the stats key of the refusal. One apply per
-- tid and template per net tick of this side's tick, the chill once per tid
-- per tick of this side (the host sends a skipped chill later with its own
-- k, TASK-091 round 3, so two honest chills can share a net tick: the second
-- renews the first's life as on the host); HEAL_MODIFIERS copies per enemy
-- and template per HEAL_GAP_TICKS; then the budget. No packet value is part of a key.
local function enemy_buff_refused(b, store)
  local now = is_whole(store.tick) and store.tick or 0
  local interval = lockstep and lockstep.NET_TICK_INTERVAL
  if not whole_in(interval, 1, MAX_ENTITY_ID) then interval = DEFAULT_NET_TICK_INTERVAL end
  local nt = math.floor(now / interval)
  if nt ~= M._enemy_seen_nt then
    M._enemy_seen_nt, M._enemy_seen = nt, {}
    for id, ticks in pairs(M._heal_last) do
      local kept = {}
      for _, at in ipairs(ticks) do
        if at <= now and now - at < HEAL_GAP_TICKS then kept[#kept + 1] = at end
      end
      M._heal_last[id] = kept[1] and kept or nil
    end
  end
  local key = string.format("%d:%s", b.tid, b.template)
  if b.template == CHILL_MODIFIER then key = string.format("%s:%d", key, now) end
  -- Heals skip the repeat key (W12): paired chieftains heal one troll on the
  -- same net tick; the heal_gap cap per tid below bounds them.
  local copies = HEAL_MODIFIERS[b.template]
  local heal = copies ~= nil
  if M._enemy_seen[key] and not heal then return "repeats" end
  -- Per tid and template (TASK-351): a shaman's heal must not refuse
  -- Gul'Thak's on the same enemy, as on the host.
  local heal_key = string.format("%d:%s", b.tid, b.template)
  local ticks = M._heal_last[heal_key] or {}
  if heal then
    local live = 0
    for _, at in ipairs(ticks) do
      if at <= now and now - at < HEAL_GAP_TICKS then live = live + 1 end
    end
    if live >= copies then return "heal_gap" end
  end
  if not enemy_budget_take(store.tick_ts) then return "budget" end
  M._enemy_seen[key] = true
  if heal then
    ticks[#ticks + 1] = now
    M._heal_last[heal_key] = ticks
  end
  return nil
end

-- Refusal info lines: the first BAD_LOG_FIRST of a kind per level, then at
-- 100, 1000, 10000 ... (security S92-2), so a level has a handful per kind.
local function refusal_logged_at(n)
  if n <= BAD_LOG_FIRST then return true end
  if n < BAD_LOG_EVERY then return false end
  while n % 10 == 0 do n = n / 10 end
  return n == 1
end

-- `k` for a log line: the number when whole, else "?" (security S92-3).
local function k_text(k)
  if is_whole(k) then return string.format("%d", k) end
  return "?"
end

-- A refused shield add or end: counted under `why`, info thinned as above.
local function note_shield_refusal(why, b)
  local st = M._enemy_buff_stats
  local n = st[why] + 1
  st[why] = n
  if refusal_logged_at(n) then
    log.info("[BUFF] enemy buff refused (%s, #%d this level): %s", why, n, b.template)
  else
    log.debug("[BUFF] %s on enemy id=%d refused: %s", b.template, b.tid, why)
  end
end

-- Whether the demon mage may shield enemy e: its template is on the mage's
-- allowed_templates, read from the game's template (security C7). Another
-- enemy's own health.on_damage would be overwritten by the shield's insert.
local function shield_target_allowed(e)
  local E = package.loaded["entity_db"]
  local mage = type(E) == "table" and type(E.entities) == "table" and E.entities[SHIELD_CASTER]
  local ta = type(mage) == "table" and mage.timed_attacks
  local a = type(ta) == "table" and type(ta.list) == "table" and ta.list[1]
  local names = type(a) == "table" and a.allowed_templates
  if type(names) ~= "table" then return false end
  for _, name in ipairs(names) do
    if name == e.template_name then return true end
  end
  return false
end

-- The shield this side put on enemy e (host id tid) that the engine holds
-- now, found by the pointer the game's insert sets (kr1/game_scripts.lua:8259;
-- security C4a), or nil. May be pending_removal.
local function live_shield(store, e, tid)
  local m = e._shield_mod
  if type(m) == "table" and m.template_name == SHIELD_MODIFIER and m._mp_approved
      and type(m.modifier) == "table" and m.modifier.target_id == tid
      and m.id ~= nil and store.entities[m.id] == m then
    return m
  end
  return nil
end

-- The shield this side queued on e this tick, which the engine has not
-- inserted yet (do_tick inserts every pending one at the next tick,
-- all/simulation.lua:103-107; security C4b), or nil.
local function queued_shield(store, e, tid)
  local m = e._mp_shield_queued
  if type(m) == "table" and m.template_name == SHIELD_MODIFIER and m._mp_approved
      and not m._mp_cancelled and not m.pending_removal
      and type(m.modifier) == "table" and m.modifier.target_id == tid
      and m._mp_queued_tick == store.tick and store.entities[m.id] ~= m then
    return m
  end
  return nil
end

-- A cancelled queued shield never goes in: its insert refuses it, which the
-- engine handles as any refused insert (all/simulation.lua:163-171).
-- A modifier with no insert of its own (the minotaur dust, TASK-357) gets
-- one that accepts, as the engine does then (all/systems.lua:905-911).
local function cancellable_insert(m)
  local ms = m.main_script
  if type(ms) ~= "table" then return end
  local game_insert = ms.insert
  if game_insert ~= nil and type(game_insert) ~= "function" then return end
  ms.insert = function(this, st, script)
    if this._mp_cancelled then return false end
    if game_insert == nil then return true end
    return game_insert(this, st, script)
  end
end

-- A shield add on this side's copy `target` (checked by enemy_buff_target).
-- No net-tick repeat key (security C6a): the host sends add, end, add in one
-- net tick. A shield already there or queued: the game would refuse this one
-- by resets_same (all/systems.lua:610-620) as the host's did, so nothing is
-- made (C6b). A shield there but leaving this tick: the engine inserts before
-- it removes (all/simulation.lua:103-116), so the add waits a tick (C6c).
-- The template level stands (C6d). Returns SHIELD_REHOLD for the wait.
local function apply_shield_add(b, store, target)
  local st = M._enemy_buff_stats
  if not shield_target_allowed(target) then
    return note_shield_refusal("shield_bad_target", b)
  end
  local present = target._shield_mod
  if type(present) == "table" and present.id ~= nil
      and store.entities[present.id] == present then
    if present.pending_removal then return SHIELD_REHOLD end
    st.repeats = st.repeats + 1
    log.debug("[BUFF] %s on enemy id=%d: shield there (repeats=%d)", b.template, b.tid,
      st.repeats)
    return
  end
  if queued_shield(store, target, b.tid) then
    st.repeats = st.repeats + 1
    log.debug("[BUFF] %s on enemy id=%d: shield queued (repeats=%d)", b.template, b.tid,
      st.repeats)
    return
  end
  if not enemy_budget_take(store.tick_ts) then return note_shield_refusal("budget", b) end
  local E = package.loaded["entity_db"]
  local tpl = type(E) == "table" and type(E.entities) == "table" and E.entities[b.template]
  if type(tpl) ~= "table" or not tpl.modifier then return end
  local m = E:create_entity(b.template)
  if not (m and m.modifier) then return end
  m.modifier.target_id = target.id
  cancellable_insert(m)
  queue_host_modifier(m)
  m._mp_queued_tick = store.tick
  target._mp_shield_queued = m
  st.applied = st.applied + 1
  st.by_tmpl[b.template] = (st.by_tmpl[b.template] or 0) + 1
  log.debug("[BUFF] applied %s on enemy id=%d tick=%s k=%s", b.template, b.tid,
    k_text(store.tick), k_text(b.k))
end

-- A shield end: remove only the shield this side put on that enemy, found by
-- pointer in O(1) (security C4); never anything found by a scan. Held shield
-- adds of that tid with k at or below the end's are dropped at their release
-- (C8: an end applied early must not be overtaken by its own add).
local function apply_shield_end(b, store)
  local st = M._enemy_buff_stats
  if M._held_shield_adds[b.tid] then
    local cut = is_whole(b.k) and b.k or math.huge
    local old = M._shield_cancel_k[b.tid]
    if old == nil or cut > old then M._shield_cancel_k[b.tid] = cut end
  end
  local e = store.entities[b.tid]
  if type(e) ~= "table" or not e._host_spawned or type(e.enemy) ~= "table" then
    st.not_found, st.not_found_absent = st.not_found + 1, st.not_found_absent + 1
    st.shield_ends_missing = st.shield_ends_missing + 1
    log.debug("[BUFF] %s end on enemy id=%d: no such enemy here (not found=%d)",
      b.template, b.tid, st.not_found)
    return
  end
  local m = live_shield(store, e, b.tid)
  if m and m.pending_removal then m = nil end   -- already leaving (simulation.lua:136-141)
  local queued = not m and queued_shield(store, e, b.tid)
  if not m and not queued then
    st.shield_ends_missing = st.shield_ends_missing + 1
    log.debug("[BUFF] %s end on enemy id=%d: no shield here (missing=%d)", b.template,
      b.tid, st.shield_ends_missing)
    return
  end
  if not enemy_budget_take(store.tick_ts) then return note_shield_refusal("budget", b) end
  if m then
    lockstep.simulation:queue_remove_entity(m)
    st.shield_ends = st.shield_ends + 1
  else
    queued._mp_cancelled = true
    e._mp_shield_queued = nil
    st.shield_ends_queued = st.shield_ends_queued + 1
  end
  log.debug("[BUFF] %s end on enemy id=%d tick=%s k=%s (%s)", b.template, b.tid,
    k_text(store.tick), k_text(b.k), m and "removed" or "queued one dropped")
end

-- A hero dust end (TASK-357 item 2), the shield end's pattern: remove only
-- the dust this side put on that hero from the host's host_buff, found by
-- pointer (hero._mp_host_dust), never by a scan, so the copy's own dust and
-- anything else stay. A dust still in pending_inserts is cancelled
-- (cancellable_insert) rather than removed: remove_entity on an entity not
-- in store.entities would still lower entity_count (all/simulation.lua:183-202).
function M.hero_dust_end(hero_template)
  local st = M._hero_dust_ends
  local store, simulation = lockstep and lockstep.store, lockstep and lockstep.simulation
  if type(store) ~= "table" or type(store.entities) ~= "table" or type(simulation) ~= "table"
      or simulation.store ~= store then
    st.missing = st.missing + 1
    return
  end
  local hero = util.find_hero_by_template(store, hero_template)
  local m = type(hero) == "table" and hero._mp_host_dust
  if type(m) ~= "table" or m.template_name ~= M.HERO_DUST_MODIFIER or not m._mp_approved
      or m._mp_cancelled or m.pending_removal or type(m.modifier) ~= "table"
      or m.modifier.target_id ~= hero.id then
    st.missing = st.missing + 1
    log.debug("[BUFF] %s end on hero=%s: no host dust here (missing=%d)",
      M.HERO_DUST_MODIFIER, hero_template, st.missing)
    return
  end
  hero._mp_host_dust = nil
  if m.id ~= nil and store.entities[m.id] == m then
    simulation:queue_remove_entity(m)
    st.removed = st.removed + 1
  else
    m._mp_cancelled = true
    st.queued = st.queued + 1
  end
  log.debug("[BUFF] %s end on hero=%s tick=%s (%s)", M.HERO_DUST_MODIFIER, hero_template,
    k_text(store.tick), m._mp_cancelled and "queued one dropped" or "removed")
end

-- TASK-472: one line for a diag template's buff: `what` is "applied" or "not
-- found (dead|absent)". id and k are the host's (the key to the host's send);
-- dt is this side's tick minus k (0 = on the host's tick); pos and nav are
-- this copy's (census compare, 40 px). Info for the first ENEMY_DIAG_FIRST of
-- each template per level (info lines reach the peer), debug after.
function M.diag_enemy_buff(b, store, target, what)
  if not M.ENEMY_DIAG_TEMPLATES[b.template] then return end
  local st = M._enemy_buff_stats
  local n = (st.diag[b.template] or 0) + 1
  st.diag[b.template] = n
  local pos = type(target) == "table" and type(target.pos) == "table" and target.pos or {}
  local nav = type(target) == "table" and type(target.nav_path) == "table"
    and target.nav_path or {}
  local dt = (is_whole(store.tick) and is_whole(b.k)) and (store.tick - b.k) or "?"
  local emit = n <= M.ENEMY_DIAG_FIRST and log.info or log.debug
  emit("[BUFF] diag %s %s on enemy id=%s level=%s tick=%s k=%s dt=%s pos=%s,%s pi=%s "
    .. "spi=%s ni=%s (#%d this level)", b.template, what, tostring(b.tid),
    tostring(b.level), k_text(store.tick), k_text(b.k), tostring(dt),
    is_finite(pos.x) and string.format("%.0f", pos.x) or "?",
    is_finite(pos.y) and string.format("%.0f", pos.y) or "?",
    tostring(nav.pi), tostring(nav.spi), tostring(nav.ni), n)
end

-- Insert the game's own modifier on this side's copy of the enemy.
local function apply_enemy_buff(b, store)
  local st = M._enemy_buff_stats
  -- While the next level loads, simulation.store is already the new store
  -- and store the old one (S75-6, security S92-1): the target would be found
  -- in one and the modifier land in the other. Counted, no line.
  local simulation = lockstep and lockstep.simulation
  if type(simulation) ~= "table" or simulation.store ~= store then
    st.store_gap = st.store_gap + 1
    return
  end
  if b.rm then return apply_shield_end(b, store) end
  local target = enemy_buff_target(store, b)
  if not target then
    st.not_found = st.not_found + 1
    -- Split for the count line (TASK-098): this side's copy is there but
    -- dead or leaving, or there is no host-spawned enemy under that id.
    local e = store.entities[b.tid]
    if type(e) == "table" and e._host_spawned and type(e.enemy) == "table"
        and (e.pending_removal or (type(e.health) == "table" and e.health.dead)) then
      st.not_found_dead = st.not_found_dead + 1
      M.diag_enemy_buff(b, store, e, "not found (dead)")
    else
      st.not_found_absent = st.not_found_absent + 1
      M.diag_enemy_buff(b, store, e, "not found (absent)")
    end
    log.debug("[BUFF] %s on enemy id=%d: no such enemy here (not found=%d)", b.template,
      b.tid, st.not_found)
    return
  end
  if b.template == SHIELD_MODIFIER then return apply_shield_add(b, store, target) end
  local why = enemy_buff_refused(b, store)
  if why then
    -- Thinned info (security re-check of TASK-091): with the per-packet line
    -- at debug, a refused flood would otherwise leave no line until level end.
    local n = st[why] + 1
    st[why] = n
    if refusal_logged_at(n) then
      log.info("[BUFF] enemy buff refused (%s, #%d this level): %s", why, n, b.template)
    else
      log.debug("[BUFF] %s on enemy id=%d refused: %s", b.template, b.tid, why)
    end
    return
  end
  local E = package.loaded["entity_db"]
  local tpl = type(E) == "table" and type(E.entities) == "table" and E.entities[b.template]
  if type(tpl) ~= "table" or not tpl.modifier then return end
  local m = E:create_entity(b.template)
  if not (m and m.modifier) then return end
  if HEAL_MODIFIERS[b.template] then
    if type(m.hps) ~= "table" then return end
    -- Not heal_every = nil: the game's insert does arithmetic on it
    -- (all/scripts.lua:5023). heal 0: math.random(0, 0) at :5085.
    m.hps.heal_min, m.hps.heal_max = 0, 0
  end
  m.modifier.target_id = target.id
  if b.level ~= nil then m.modifier.level = b.level end
  local mm = m.modifier
  if LEVEL_DURATION_MODIFIERS[b.template] and type(mm.duration) == "number"
      and type(mm.duration_inc) == "number" and type(mm.level) == "number" then
    mm.duration = mm.duration + mm.duration_inc * mm.level
  end
  -- S465w-1: mod_slow.insert multiplies max_speed by this side's template
  -- factor (all/scripts.lua:5324) and remove divides it back (:5336). One
  -- never written here (mod_slow_wilbur's ships nil, kr3 GT:17874) or not a
  -- finite number in (0, 1] is refused before the game's code runs.
  local slow = m.slow
  if type(slow) == "table" and not (is_finite(slow.factor) and slow.factor > 0
      and slow.factor <= 1) then
    st.bad_factor = st.bad_factor + 1
    log.debug("[BUFF] %s on enemy id=%d refused: slow factor %s (bad_factor=%d)",
      b.template, b.tid, tostring(slow.factor), st.bad_factor)
    return
  end
  queue_host_modifier(m)
  st.applied = st.applied + 1
  st.by_tmpl[b.template] = (st.by_tmpl[b.template] or 0) + 1
  M.diag_enemy_buff(b, store, target, "applied")
  log.debug("[BUFF] applied %s level %s on enemy id=%d tick=%s k=%s", b.template,
    tostring(b.level), b.tid, k_text(store.tick), k_text(b.k))
end

-- The answer of apply_enemy_buff (SHIELD_REHOLD or nil); nil after a throw.
local function apply_enemy_buff_safe(b, store)
  local ok, res = pcall(apply_enemy_buff, b, store)
  if not ok then
    local st = M._enemy_buff_stats
    st.errors = st.errors + 1
    if st.errors <= BAD_LOG_FIRST then
      log.error("[BUFF] applying %s on an enemy failed: %s", b.template,
        (tostring(res):sub(1, 200):gsub("%c", " ")))
    end
    return nil
  end
  return res
end

-- Empty the hold, then key it on `store` (nil: none).
local function reset_enemy_hold(store)
  M._held_enemy_buffs, M._held_enemy_buff_n, M._held_enemy_buffs_store = {}, 0, store
  M._held_enemy_buffs_restarts = type(store) == "table" and store.restart_count or nil
  M._held_enemy_buffs_tick = nil
  M._held_shield_adds, M._shield_cancel_k = {}, {}
end

-- Drop the hold when it belongs to another store, or to this store before a
-- game:restart (restart_count went up, or the tick went back: all/game.lua
-- :185-190; security S130-1, the _held_wave rule), then note the tick.
local function enemy_hold_for(store)
  local now = store.tick
  if M._held_enemy_buffs_store ~= store or M._held_enemy_buffs_restarts ~= store.restart_count
      or (is_whole(now) and M._held_enemy_buffs_tick ~= nil
        and now < M._held_enemy_buffs_tick) then
    reset_enemy_hold(store)
  end
  if is_whole(now) then M._held_enemy_buffs_tick = now end
end

-- Append b to the hold (the caller has checked its store); false when full.
local function push_held_enemy_buff(b)
  if M._held_enemy_buff_n >= MAX_HELD_ENEMY_BUFFS then return false end
  M._held_enemy_buff_n = M._held_enemy_buff_n + 1
  M._held_enemy_buffs[M._held_enemy_buff_n] = b
  if b.template == SHIELD_MODIFIER and not b.rm then
    M._held_shield_adds[b.tid] = (M._held_shield_adds[b.tid] or 0) + 1
  end
  return true
end

-- A held shield add of tid left the hold (applied or dropped).
local function held_shield_add_done(tid)
  local n = (M._held_shield_adds[tid] or 1) - 1
  if n > 0 then
    M._held_shield_adds[tid] = n
  else
    M._held_shield_adds[tid], M._shield_cancel_k[tid] = nil, nil
  end
end

-- The host k a re-held shield add keeps in hk for the C8 cut: only a whole
-- number, else this side's tick `now` (security S130-2: a bad-stamp k would
-- throw in the release compare and keep a host string held).
local function keep_host_k(b, now)
  if not is_whole(b.hk) then b.hk = is_whole(b.k) and b.k or now end
end

-- Apply now; a shield add that must wait a tick (C6c) is held to the next
-- tick, keeping its host k in hk. With the hold full it is dropped and
-- counted overflow: queued now, the game would refuse it.
local function apply_enemy_buff_now(b, store)
  if apply_enemy_buff_safe(b, store) ~= SHIELD_REHOLD then return end
  if not is_whole(store.tick) then return end
  keep_host_k(b, store.tick)
  b.k = store.tick + 1
  if not push_held_enemy_buff(b) then
    local st = M._enemy_buff_stats
    st.overflow = st.overflow + 1
  end
end

-- Hold a checked enemy buff (an add, or a shield end) until this side's tick
-- reaches k, or apply it now, by the soldier buffs' rule (hold_soldier_buff)
-- with its own cap. Ends share the list, so arrival order (an add before its
-- end) is kept (security C3).
local function hold_enemy_buff(b, store)
  local st = M._enemy_buff_stats
  local now = store.tick
  enemy_hold_for(store)
  if not is_whole(now) or not whole_in(b.k, 0, now + BUFF_TICK_AHEAD) then
    st.bad_stamp = st.bad_stamp + 1
    return apply_enemy_buff_now(b, store)
  end
  -- k == now: queued now, it enters at k+1 as the host's did (on time);
  -- late only when this side's tick is already past k.
  if b.k <= now then
    if b.k < now then st.late = st.late + 1 else st.on_time = st.on_time + 1 end
    return apply_enemy_buff_now(b, store)
  end
  if not push_held_enemy_buff(b) then
    st.overflow = st.overflow + 1
    return apply_enemy_buff_now(b, store)
  end
  st.held = st.held + 1
end

-- One held buff whose k this side's tick has reached; true when it stays
-- held (a shield add waiting one tick, C6c). A shield add at or below an
-- early end's k of its tid is dropped (C8).
local function release_enemy_buff(b, store, now)
  local shield_add = b.template == SHIELD_MODIFIER and not b.rm
  if shield_add then
    local cut = M._shield_cancel_k[b.tid]
    if cut ~= nil and (b.hk or b.k) <= cut then
      local st = M._enemy_buff_stats
      st.shield_adds_cancelled = st.shield_adds_cancelled + 1
      held_shield_add_done(b.tid)
      log.debug("[BUFF] %s on enemy id=%d dropped: its end came first", b.template, b.tid)
      return false
    end
  end
  if apply_enemy_buff_safe(b, store) == SHIELD_REHOLD then
    keep_host_k(b, now)
    b.k = now + 1
    return true
  end
  if shield_add then held_shield_add_done(b.tid) end
  return false
end

-- release_enemy_buff under a pcall: an entry that throws is dropped and
-- counted, so the loop below still compacts the list (security S130-2, low).
-- Its held_shield_add count is left as is: a stale count only keeps the C8
-- cut of that tid, which drops no add the host showed.
local function release_enemy_buff_safe(b, store, now)
  local ok, res = pcall(release_enemy_buff, b, store, now)
  if ok then return res end
  local st = M._enemy_buff_stats
  st.errors = st.errors + 1
  if st.errors <= BAD_LOG_FIRST then
    log.error("[BUFF] releasing %s on an enemy failed: %s", b.template,
      (tostring(res):sub(1, 200):gsub("%c", " ")))
  end
  return false
end

-- Apply the held enemy buffs whose k this side's tick has reached, kept in
-- place (no new table a frame); those of another store or of the run before
-- a restart are dropped. A buff that stays held goes back at `kept`, never
-- past the compaction (the loop's bound is fixed).
local function release_held_enemy_buffs()
  if M._held_enemy_buff_n == 0 then return end
  local store = lockstep and lockstep.store
  if type(store) ~= "table" then
    reset_enemy_hold(nil)
    return
  end
  enemy_hold_for(store)
  local now = store.tick
  if not is_whole(now) then return end
  local list, kept = M._held_enemy_buffs, 0
  for i = 1, M._held_enemy_buff_n do
    local b = list[i]
    list[i] = nil
    if b.k > now or release_enemy_buff_safe(b, store, now) then
      kept = kept + 1
      list[kept] = b
    end
  end
  M._held_enemy_buff_n = kept
end
-- Also called by host_authority's do_tick wrapper before each tick (TASK-351b).
M.release_held_enemy_buffs = release_held_enemy_buffs

-- The level's one count line: at victory or defeat, else at the next level
-- entry. `reason` is a literal from this file.
local function log_enemy_buff_total(reason)
  local st = M._enemy_buff_stats
  if st.logged or st.applied + st.held + st.on_time + st.late + st.bad_stamp + st.overflow
      + st.not_found + st.store_gap + st.repeats + st.heal_gap + st.budget + st.errors
      + st.shield_ends + st.shield_ends_queued + st.shield_ends_missing
      + st.shield_adds_cancelled + st.shield_bad_target + st.bad_factor == 0 then
    return
  end
  st.logged = true
  local parts = {}
  for tmpl in pairs(ENEMY_MODIFIERS) do
    parts[#parts + 1] = tmpl .. "=" .. tostring(st.by_tmpl[tmpl] or 0)
  end
  table.sort(parts)
  log.info("[BUFF] client enemy buffs level end (%s): applied=%d %s held=%d on_time=%d "
    .. "late=%d bad_stamp=%d overflow=%d not_found=%d not_found_dead=%d "
    .. "not_found_absent=%d store_gap=%d repeats=%d heal_gap=%d budget=%d errors=%d "
    .. "shield_ends=%d shield_ends_queued=%d shield_ends_missing=%d "
    .. "shield_adds_cancelled=%d shield_bad_target=%d bad_factor=%d",
    reason, st.applied, table.concat(parts, " "), st.held, st.on_time, st.late,
    st.bad_stamp, st.overflow, st.not_found, st.not_found_dead, st.not_found_absent,
    st.store_gap, st.repeats, st.heal_gap, st.budget, st.errors, st.shield_ends,
    st.shield_ends_queued, st.shield_ends_missing, st.shield_adds_cancelled,
    st.shield_bad_target, st.bad_factor)
end

-- host_corrections packets (TASK-593): the per-packet line is debug (info
-- lines go to the peer); one info count line per level, at victory, defeat,
-- the first packet after a game:restart (keeps the store, bumps
-- restart_count: all/game.lua:187) or the next level entry. A new store
-- comes only with M.init (lockstep.init sets it, then calls M.init), so the
-- restart count alone tells runs apart; M.init leaves `restarts` false, which
-- no store's count equals, so the level's first packet starts the count.
-- On M: the main chunk is at Lua's 200-local limit.
function M.new_host_corrections_stats(store)
  return { packets = 0, events = 0, kills = 0, hp = 0, gold = 0, other = 0,
    logged = false, restarts = type(store) == "table" and store.restart_count }
end
M._hc_stats = M.new_host_corrections_stats(nil)

function M.host_corrections_total(reason)
  local hc = M._hc_stats
  if hc.logged or hc.packets == 0 then return end
  hc.logged = true
  log.info("[DIAG:HOST_CORRECTIONS] client level end (%s): packets=%d events=%d kills=%d "
    .. "hp=%d gold=%d other=%d", reason, hc.packets, hc.events, hc.kills, hc.hp, hc.gold,
    hc.other)
end

local function register_enemy_buff_signals()
  if M._enemy_buff_signals then return end
  local signal = package.loaded["hump.signal"]
  if type(signal) ~= "table" or type(signal.register) ~= "function" then return end
  M._enemy_buff_signals = true
  signal.register("game-victory", function()
    pcall(log_enemy_buff_total, "victory")
    pcall(M.host_corrections_total, "victory")
  end)
  signal.register("game-defeat", function()
    pcall(log_enemy_buff_total, "defeat")
    pcall(M.host_corrections_total, "defeat")
  end)
  -- game:restart keeps the store and never reaches M.init: the diag cap is
  -- per attempt, as on the host (TASK-472).
  signal.register("game-start", function(store)
    if type(store) == "table" and store.restarted then
      M._enemy_buff_stats.diag = {}
    end
  end)
end

-- Level entry (M.init): the last level's line, then everything starts over.
function M.enemy_buffs_level_entry()
  pcall(log_enemy_buff_total, "level entry")
  M._enemy_buff_stats = new_enemy_buff_stats()
  pcall(M.host_corrections_total, "level entry")
  M._hc_stats = M.new_host_corrections_stats(nil)
  reset_enemy_hold(nil)
  M._enemy_seen_nt, M._enemy_seen = nil, {}
  M._heal_last = {}
  M._enemy_budget, M._enemy_budget_ts = ENEMY_BUFF_BURST, nil
  pcall(register_enemy_buff_signals)
end

--------------------------------------------------------------------------------
-- Routed taps (TASK-134, the receivers of TASK-120's `tap`; security
-- checklist 2026-12-15 items 6-13 and 18-25). A player's click on J.T.'s ice
-- or his dying body goes to the host as `tap` {holder_id} / {boss_id}
-- (game_hooks) and runs on every side at the host's boundary.
-- The game counts a click as a flag its script reads once per resume
-- (mod_jt_tower.update kr1/game_scripts.lua:5171-5176, eb_jt.update
-- :4997-5001), so taps that run in one net tick would merge into one count.
-- The handler keeps a pending count on the entity itself (`_mp_taps`, item
-- 11), and drain_taps, called by host_authority's do_tick wrapper before each
-- tick, sets ui.clicked from it once per entity per tick.
-- The tower's host_buff carries the host tick k (TASK-120) and is held to it
-- here, so both ice copies start, show their tap sprite and count the same
-- taps on the same ticks.
--------------------------------------------------------------------------------

-- The functions below live in one table (this file's main chunk is at
-- Lua's 200-local limit).
local tap = {}
-- TASK-706: the level props tap.OBJECTS does not list (tap.obj_spec).
tap.interact = require("mod.coop.interact_sync")

function tap.new_stats()
  return { ice = 0, body = 0, clicks = 0, gone = 0, over = 0, full = 0, dropped = 0,
    bad = 0, store_gap = 0, errors = 0, buffs = 0, held = 0, on_time = 0, late = 0,
    bad_stamp = 0, overflow = 0, not_found = 0, repeats = 0, buff_errors = 0, refused = 0,
    -- Per player (tap.who: P1, P2, any other pid), log only (checklist item
    -- 6): _in = taps of that player this side's handler ran (any outcome;
    -- the host's drops before queueing are in lockstep's line), _took = those
    -- that became pending on a target that counts, _ice / _body (ice_clicks /
    -- body_clicks in the line) = flags the drain set from that player's taps,
    -- each one click the game's script counts (3 free an ice, 1 ends J.T.).
    p1_in = 0, p1_took = 0, p1_ice = 0, p1_body = 0,
    p2_in = 0, p2_took = 0, p2_ice = 0, p2_body = 0,
    px_in = 0, px_took = 0, px_ice = 0, px_body = 0,
    -- Level objects (TASK-269a): taps that became pending, and the flags the
    -- drain set from each player's taps.
    obj = 0, p1_obj = 0, p2_obj = 0, px_obj = 0,
    -- Sunray aims (TASK-135, aim.run), their own [AIM] line: aims set per
    -- player, set on the named enemy or on the point, and the drops.
    aim_p1 = 0, aim_p2 = 0, aim_px = 0, aim_enemy = 0, aim_point = 0, aim_not_ready = 0,
    aim_no_tower = 0, aim_bad = 0, aim_store_gap = 0,
    logged = false }
end

-- The per-player count prefix for a tap's sender (log only).
function tap.who(from_pid)
  if from_pid == 1 then return "p1" end
  if from_pid == 2 then return "p2" end
  return "px"
end

M._tap_stats = tap.new_stats()   -- per level attempt, see tap.log_total
M._tap_signals = false           -- game-victory / defeat / start registered (once)
M._tap_drain, M._tap_drain_n, M._tap_drain_store = {}, 0, nil
M._tap_dragon_lent = false       -- tap.dragon_force's stand-in, until read
M._held_tower_buffs, M._held_tower_buff_n, M._held_tower_buffs_store = {}, 0, nil
M._held_tower_buffs_restarts, M._held_tower_buffs_tick = nil, nil
M._tower_buff_keys, M._tower_buff_key_n = {}, 0

-- The running level's store, only while lockstep's simulation runs it
-- (the S92-1 guard): nil during a level load.
function tap.store()
  local store = lockstep and lockstep.store
  local sim = lockstep and lockstep.simulation
  if type(store) ~= "table" or type(store.entities) ~= "table" or type(sim) ~= "table"
      or sim.store ~= store then
    return nil
  end
  return store
end

-- A clickable tower modifier routed as a tap (one flag for Vez'nan's trap,
-- read here and by game_hooks through M.tap_takes_click).
function tap.modifier_ok(name)
  if name == TAP.ICE then return true end
  return name == TAP.TRAP and lockstep ~= nil and lockstep.TAP_VEZNAN_TRAPS == true
end

-- The tap sprite (render.sprites[2]) shows exactly while the script counts
-- (:5156-5185; the trap's also hides when its 4 s are up, :5653).
function tap.sprite_shown(m)
  local sprites = type(m.render) == "table" and m.render.sprites
  local s = type(sprites) == "table" and sprites[2]
  return type(s) == "table" and s.hidden ~= true
end

-- This side's live tower on holder h: not a plot, not leaving. One pass.
function tap.tower(store, h)
  for _, t in pairs(store.entities) do
    if type(t) == "table" and type(t.tower) == "table" and t.tower.holder_id == h
        and not t.tower_holder and not t.pending_removal then
      return t
    end
  end
  return nil
end

-- Item 8: m is an ice (or trap) of tower t that counts a click now.
function tap.ice_counts(store, t, m)
  return type(m) == "table" and m.id ~= nil and store.entities[m.id] == m
    and not m.pending_removal and tap.modifier_ok(m.template_name)
    and type(m.modifier) == "table" and m.modifier.target_id == t.id
    and type(m.ui) == "table" and m.ui.can_click ~= false and tap.sprite_shown(m)
end

-- The game's own list of what a click on tower t counts for (SU.ui_click_proxy_add,
-- all/script_utils.lua:43-53, added when the tap sprite shows and removed when
-- done), in insertion order, so stacked ices resolve alike on every side.
function tap.tower_proxies(t)
  local list = type(t.ui) == "table" and t.ui.click_proxies
  if type(list) == "table" then return list end
  return nil
end

function tap.first_counting_ice(store, t)
  local list = tap.tower_proxies(t)
  if not list then return nil end
  for i = 1, #list do
    if tap.ice_counts(store, t, list[i]) then return list[i] end
  end
  return nil
end

function tap.tower_has_proxy(t, m)
  local list = tap.tower_proxies(t)
  if not list then return false end
  for i = 1, #list do
    if list[i] == m then return true end
  end
  return false
end

-- Item 9: e is J.T. dying (on_damage, :4957-4970) on level 9 campaign; on a
-- client only the host's copy.
function tap.boss_ok(store, e)
  return type(e) == "table" and e.template_name == TAP.BOSS and e.dying == true
    and e.id ~= nil and store.entities[e.id] == e and not e.pending_removal
    and type(e.ui) == "table" and type(e.health) == "table" and not e.health.dead
    and store.level_idx == TAP.BOSS_LEVEL_IDX and store.level_mode == TAP.BOSS_LEVEL_MODE
    and lockstep ~= nil and (lockstep.is_host == true or e._host_spawned == true)
end

-- J.T.'s tap decal shows: the script inserted it after his death animation and
-- cleared ui.clicked (:4993-4997), so a click from now on counts.
function tap.boss_decal_shown(store, e)
  local p = e.pos
  if type(p) ~= "table" or not is_finite(p.x) or not is_finite(p.y) then return false end
  local px = TAP.DECAL_PX
  for _, d in pairs(store.entities) do
    if type(d) == "table" and d.template_name == TAP.DECAL and not d.pending_removal
        and type(d.pos) == "table" and is_finite(d.pos.x) and is_finite(d.pos.y)
        and math.abs(d.pos.x - p.x) <= px and math.abs(d.pos.y - p.y) <= px then
      return true
    end
  end
  return false
end

-- Pending taps one entity keeps at most (item 11).
function tap.cap(e)
  if e.template_name == TAP.BOSS then return TAP.BOSS_CLICKS end
  local spec = tap.obj_spec(e.template_name)
  if spec then return spec.cap or TAP.OBJ_CAP end
  if whole_in(e.required_clicks, 1, TAP.CLICKS_MAX) then return e.required_clicks end
  return TAP.CLICKS_DEFAULT
end

-- The entity a checked tap names on this side and the kind, or nil.
function tap.target(store, h, b, o, n)
  if h ~= nil then
    local t = tap.tower(store, h)
    return t and tap.first_counting_ice(store, t), "ice"
  end
  if o ~= nil then
    local spec = tap.obj_spec(o)
    local e = spec and tap.obj_at(store, o, n, spec)
    if e and (tap.obj_counts(store, e, spec) or tap.obj_waits(store, e, spec)) then
      return e, "obj"
    end
    return nil, "obj"
  end
  local e = store.entities[b]
  if tap.boss_ok(store, e) and e.id == b then return e, "body" end
  return nil, "body"
end

function tap.target_text(h, b, o, n)
  if h ~= nil then return "holder " .. tostring(h) end
  if o ~= nil then return string.format("%s #%d", o, n) end
  return "boss id=" .. string.format("%d", b)
end

--------------------------------------------------------------------------------
-- Level objects (TASK-269a; map: docs/research/level-objects-krf-kro.md).
-- Frontiers and Origins objects whose script reads ui.clicked and changes
-- the game for everyone. Each `ready` is true exactly while the object's
-- script waits for that click (a click at another time is wiped or ignored
-- by the script). `group`: objects one script reads together in a fixed
-- order (KRF L11's level loop reads buttons a, b, c each tick, level11.lua
-- update, and resets each to false): the drain sets one flag per group per
-- tick, in arrival order, and only while no flag in the group is unread.
--------------------------------------------------------------------------------

-- The first sprite and its animation name.
function tap.sprite1(e)
  local sprites = type(e.render) == "table" and e.render.sprites
  local s = type(sprites) == "table" and sprites[1]
  if type(s) ~= "table" then return nil, nil end
  return s, s.name
end

-- Origins plants (kr3/game_scripts.lua plant_magic_blossom.update :14433-14441,
-- plant_poison_pumpkin.update :14672-14680): "idle" only in the click loop,
-- which a blocked plant leaves.
function tap.plant_ready(e)
  local _, name = tap.sprite1(e)
  return name == "idle" and not (type(e.plant) == "table" and e.plant.blocked)
end

-- Paralyzing tree (:15154-15162): "ready" while it waits for the click.
function tap.tree_ready(e)
  local _, name = tap.sprite1(e)
  return name == "ready"
end

-- Gryphon (:19693-19700): landed, its "layers" group idles until clicked.
function tap.gryphon_ready(e)
  local _, name = tap.sprite1(e)
  return name == "idle"
end

-- Magic bean (:19826-19843): grow step 1-3 shown; steps 2 and 3 only once
-- their grow animation ended (the script wipes ui.clicked then). Step 1
-- replays its animation while it waits, so it counts throughout.
function tap.bean_ready(e)
  local s, name = tap.sprite1(e)
  if name == "step1" then return true end
  return (name == "step2" or name == "step3") and is_whole(s.runs) and s.runs > 0
end

-- Mactans (:11777-11810): from her web start until the touch wait ends.
function tap.mactans_ready(e)
  local _, name = tap.sprite1(e)
  return name == "startingWeb" or name == "web"
end

-- Arcane crystal (KRO L12-15; kr3/game_scripts.lua crystal_arcane.update
-- :14729-14923): "idle" only in its click loop (:14790-14793); clicks
-- during "loading" are wiped (:14780), and after a click it plays one of
-- lightning / freeze_* / buff and goes back to "loading" (:14918).
function tap.crystal_ready(e)
  local _, name = tap.sprite1(e)
  return name == "idle"
end

-- KRF L11 puzzle buttons: clickable from wave group 6 in campaign only, until
-- solved (level11.lua update; template ui.can_click = false).
function tap.puzzle_ready(e)
  return e.ui.can_click == true
end

-- Objects whose script reads ui.clicked whenever it checks (TASK-337a): KRO
-- L03's river objects (decal_river_object.update check_clicked, kr3/
-- game_scripts.lua :19078-19098, each travel step; a click during a fall is
-- wiped at :19102) and L10's simon mushrooms (simon_controller get_touched
-- :20673-20683 in its wait loops; clear_touches wipes the rest).
function tap.always_ready()
  return true
end

-- KR1's sheep (TASK-376; scripts.enemy_sheep.update, kr1/game_scripts.lua
-- :4031-4060): it reads ui.clicked every loop while alive, also while it
-- walks (the walk breaks on the flag) or is stunned; at clicks_to_destroy it
-- sets hp 0.
function tap.sheep_ready(e)
  local h = e.health
  return type(h) == "table" and not h.dead and type(h.hp) == "number" and h.hp > 0
end

-- KRF L13 dragon gold (kr2/game_scripts.lua :5835-5845): while the dragon is
-- out and once per flight (level13.lua:553-554 clears already_stolen at each
-- flight request).
function tap.dragon_gold_ready(e)
  local d = e.dragon
  return type(d) == "table" and d.can_steal_gold == true and not e.already_stolen
end

-- The routed test (TASK-353b, spec.open): each side's dragon wakes on its own
-- roll, so its window opens at its own ticks. The host judges each tap
-- against its own window (lockstep stamps dg) and every side applies only
-- that, so a tap is sent, run and drained while this flight's gold is not
-- taken here, whatever this side's window.
function tap.dragon_gold_open(e)
  return type(e.dragon) == "table" and not e.already_stolen
end

-- A stamped steal (dg = 1) at the drain: the button's script steals only
-- while this.dragon.can_steal_gold when it reads the flag (:5841), and adds
-- its own gold_to_steal. If this side's window is shut, the button sees a
-- stand-in dragon whose window is open (other reads fall through to the real
-- one) until the flag is read; tap.dragon_restore puts the real one back.
-- The dragon itself is not touched.
function tap.dragon_force(e)
  tap.dragon_restore(true)
  local real = e.dragon
  if type(real) ~= "table" or real.can_steal_gold == true then return end
  local stand_in = setmetatable({ can_steal_gold = true }, { __index = real, __newindex = real })
  e.dragon = stand_in
  M._tap_dragon_lent = { e = e, real = real, stand_in = stand_in }
end

-- Each drain (and force): the real dragon back once the flag was read, or
-- once the button left the drain's store (level end, restart: S353b-1).
function tap.dragon_restore(force, store)
  local l = M._tap_dragon_lent
  if not l then return end
  local ui = l.e.ui
  local gone = type(store) == "table" and type(store.entities) == "table"
    and store.entities[l.e.id] ~= l.e
  if not force and not gone and type(ui) == "table" and ui.clicked == true then return end
  M._tap_dragon_lent = false
  if l.e.dragon == l.stand_in then l.e.dragon = l.real end
end

tap.OBJECTS = {
  -- KR1's sheep (TASK-376): an enemy (KR1 L26 iron waves, or the
  -- sorcerer's polymorph, mod_polymorph_sorcerer, all/scripts.lua:5971), so
  -- a host spawn under the host's id on both sides: n is that id (by_id;
  -- lockstep TAP_OBJ_BY_ID lists the same).
  kr1 = {
    enemy_sheep_ground = { ready = tap.sheep_ready, by_id = true, cap = TAP.SHEEP_CAP },
    enemy_sheep_fly = { ready = tap.sheep_ready, by_id = true, cap = TAP.SHEEP_CAP },
  },
  kr2 = {
    indiana_puzzle_button_a = { ready = tap.puzzle_ready, group = "puzzle" },
    indiana_puzzle_button_b = { ready = tap.puzzle_ready, group = "puzzle" },
    indiana_puzzle_button_c = { ready = tap.puzzle_ready, group = "puzzle" },
    button_steal_dragon_gold = { ready = tap.dragon_gold_ready, open = tap.dragon_gold_open },
    -- KR1's sheep from the ported sorcerer (TASK-639, xgame_loader M.SORCERER):
    -- KR1's rows as they are. Only that port's copy makes one here, so with
    -- no sheep in the store a tap names nothing (tap.obj_at by id).
    enemy_sheep_ground = { ready = tap.sheep_ready, by_id = true, cap = TAP.SHEEP_CAP },
    enemy_sheep_fly = { ready = tap.sheep_ready, by_id = true, cap = TAP.SHEEP_CAP },
  },
  kr3 = {
    -- KR1's sheep from the ported sorcerer (TASK-639), as under kr2.
    enemy_sheep_ground = { ready = tap.sheep_ready, by_id = true, cap = TAP.SHEEP_CAP },
    enemy_sheep_fly = { ready = tap.sheep_ready, by_id = true, cap = TAP.SHEEP_CAP },
    plant_magic_blossom = { ready = tap.plant_ready },
    plant_poison_pumpkin = { ready = tap.plant_ready },
    paralyzing_tree = { ready = tap.tree_ready },
    -- Gryphons fly about, so they rank by side (left first; at most one per
    -- side, KRO level06.lua gryphon_waves).
    decal_gryphon = { ready = tap.gryphon_ready,
      place = function(e) return e.side == "right" and 2 or 1, 0 end },
    decal_s08_magic_bean = { ready = tap.bean_ready },
    enemy_mactans = { ready = tap.mactans_ready },
    crystal_arcane = { ready = tap.crystal_ready },
    -- KRO L10 simon (TASK-337a-2): one controller reads all five and keeps
    -- the lowest flagged (get_touched), so one flag a tick, as the puzzle.
    -- The gnome's tap carries the host's sequence (lockstep TAP_SIMON).
    simon_mushroom_1 = { ready = tap.always_ready, group = "simon" },
    simon_mushroom_2 = { ready = tap.always_ready, group = "simon" },
    simon_mushroom_3 = { ready = tap.always_ready, group = "simon" },
    simon_mushroom_4 = { ready = tap.always_ready, group = "simon" },
    simon_gnome_mushrooom_glow = { ready = tap.always_ready, group = "simon" },
    -- KRO L03 river objects (TASK-337a-1): host spawns under the host's id,
    -- so n is that id (by_id; lockstep TAP_OBJ_BY_ID lists the same).
    decal_river_object_hobbit = { ready = tap.always_ready, by_id = true },
    decal_river_object_barrel = { ready = tap.always_ready, by_id = true },
    decal_river_object_chest = { ready = tap.always_ready, by_id = true },
    decal_river_object_wilson = { ready = tap.always_ready, by_id = true },
    decal_river_object_submarine = { ready = tap.always_ready, by_id = true },
  },
}

-- The object entry for a template in the running game, or nil. TASK-706:
-- else the game's clickable props (mod/coop/interact_sync.lua rows).
function tap.obj_spec(name)
  local g = tap.OBJECTS[profile.game()]
  local prop = tap.interact.spec(profile.game(), name)
  if prop and not (g and g[name]) then return prop end
  return type(name) == "string" and g and g[name] or nil
end

-- e is live in store and its script counts a click now (a host-judged
-- object: its spec.open, TASK-353b).
function tap.obj_counts(store, e, spec)
  return type(e) == "table" and e.id ~= nil and store.entities[e.id] == e
    and not e.pending_removal and type(e.ui) == "table" and e.ui.can_click ~= false
    and (spec.open or spec.ready)(e) == true
end

-- A clickable prop row (spec.interact) live in store and clickable, whatever
-- its window now: its taps are kept to wait for the window (TAP.OBJ_WAIT_S).
function tap.obj_waits(store, e, spec)
  return spec.interact == true and type(e) == "table" and e.id ~= nil
    and store.entities[e.id] == e and not e.pending_removal and type(e.ui) == "table"
    and e.ui.can_click ~= false
end

-- An object's place for its rank: spec.place, or its position.
function tap.obj_place(e, spec)
  if spec and spec.place then return spec.place(e) end
  local p = e.pos
  if type(p) == "table" and is_finite(p.x) and is_finite(p.y) then return p.x, p.y end
  return 0, 0
end

-- Live entities of template name in place order (x, then y; id only between
-- two at one place). Ids are not shared and a client's ids are pushed past
-- CLIENT_ID_OFFSET (host_authority.lua:3710-3718), so the rank never reads
-- them. It holds on both sides because the place does: puzzle buttons a/b/c,
-- dragon gold, the bean and Mactans are one per level (n = 1); blossoms,
-- pumpkins and trees sit where the level data puts them and their scripts
-- never remove them (endless loops, kr3 game_scripts :14376-14490,
-- :14495-14724, :15122-15193), and so do crystals (level data
-- entities_list; the script loops back to "loading", :14918); a gryphon is
-- never removed either (:19579ff) and ranks by its side.
function tap.obj_list(store, name)
  local spec = tap.obj_spec(name)
  local list, key = {}, {}
  for _, e in pairs(store.entities) do
    if type(e) == "table" and e.template_name == name and not e.pending_removal
        and is_finite(e.id) then
      list[#list + 1] = e
      local x, y = tap.obj_place(e, spec)
      key[e] = { x, y }
    end
  end
  table.sort(list, function(a, b)
    local ka, kb = key[a], key[b]
    if ka[1] ~= kb[1] then return ka[1] < kb[1] end
    if ka[2] ~= kb[2] then return ka[2] < kb[2] end
    return a.id < b.id
  end)
  return list
end

-- e's rank (1-based) among the live entities of its template, or nil.
function tap.obj_rank(store, e)
  local list = tap.obj_list(store, e.template_name)
  for i = 1, #list do
    if list[i] == e then return i end
  end
  return nil
end

-- The object of template o that key n names here, or nil: n is its rank,
-- or for a by_id object (TASK-337a-1, a host spawn under the host's id on
-- both sides) its id.
function tap.obj_at(store, o, n, spec)
  if spec and spec.by_id then
    local e = store.entities[n]
    if type(e) == "table" and e.template_name == o and not e.pending_removal then return e end
    return nil
  end
  return tap.obj_list(store, o)[n]
end

-- n for a click on e (its rank, or its id when by_id), or nil.
function tap.obj_key(store, e, spec)
  if spec.by_id then return whole_in(e.id, 1, MAX_ENTITY_ID) and e.id or nil end
  local n = tap.obj_rank(store, e)
  return n and n <= TAP.OBJ_MAX_N and n or nil
end

-- The group's members on this side have an unread flag (the level has not
-- read the last click yet).
function tap.group_busy(store, group)
  local g = tap.OBJECTS[profile.game()] or {}
  for _, e in pairs(store.entities) do
    local spec = type(e) == "table" and g[e.template_name]
    if spec and spec.group == group and type(e.ui) == "table" and e.ui.clicked == true then
      return true
    end
  end
  return false
end

--- Click side (game_hooks): true when a plain click on e must not set its
--- ui.clicked here (an ice or trap in any state, J.T. dying), because the
--- click counts only as a routed tap.
function M.tap_takes_click(e)
  if type(e) ~= "table" then return false end
  if tap.modifier_ok(e.template_name) then return true end
  if tap.obj_spec(e.template_name) then return true end
  return e.template_name == TAP.BOSS and e.dying == true
end

--- Autotest (TASK-269a): name is a routed level object in this game.
function M.is_tap_object(name)
  return tap.obj_spec(name) ~= nil
end

--- Autotest (TASK-269a): whether the game counts a click on level object e
--- now, or nil when e is no routed level object in this game.
function M.tap_object_ready(e)
  local spec = type(e) == "table" and tap.obj_spec(e.template_name)
  if not spec then return nil end
  return type(e.ui) == "table" and e.ui.can_click ~= false and spec.ready(e) == true
end

--- Click side (game_hooks, item 14): the tap body to send for a click on e,
--- or nil when a click on e counts for nothing now. The same tests the
--- receivers run, plus J.T.'s decal (a click before it is wiped, :4997).
function M.tap_for_click(e)
  local store = tap.store()
  if not store or type(e) ~= "table" then return nil end
  if tap.modifier_ok(e.template_name) then
    local t = type(e.modifier) == "table" and store.entities[e.modifier.target_id]
    if type(t) == "table" and type(t.tower) == "table" and buff_holder_ok(t.tower.holder_id)
        and tap.tower(store, t.tower.holder_id) == t and tap.ice_counts(store, t, e)
        and tap.tower_has_proxy(t, e) then
      return { holder_id = t.tower.holder_id }
    end
    return nil
  end
  local spec = tap.obj_spec(e.template_name)
  if spec then
    local n = tap.obj_counts(store, e, spec) and tap.obj_key(store, e, spec)
    if n then return { obj = e.template_name, n = n } end
    return nil
  end
  if tap.boss_ok(store, e) and whole_in(e.id, 1, TAP.MAX_BOSS_ID)
      and tap.boss_decal_shown(store, e) then
    return { boss_id = e.id }
  end
  return nil
end

-- A checked level-object key (TASK-269a): an object of this game and a rank.
function tap.obj_key_ok(o, n)
  local spec = is_name(o) and tap.obj_spec(o)
  if not spec then return false end
  return whole_in(n, 1, spec.by_id and MAX_ENTITY_ID or TAP.OBJ_MAX_N)
end

--- Host pre-filter (checklist item 4, for lockstep's tap gate): true when a
--- rebuilt tap names a target that counts on this side now. A level object
--- only has to be listed for this game and exist: the click side checked it
--- was ready at its own tick, and the drain checks again at the run tick.
function M.tap_target_here(cmd_data)
  local store = tap.store()
  if not store or type(cmd_data) ~= "table" then return false end
  local h, b, o = cmd_data.holder_id, cmd_data.boss_id, cmd_data.obj
  if h ~= nil then
    return buff_holder_ok(h) and tap.target(store, h, nil) ~= nil
  end
  if o ~= nil then
    local n = cmd_data.n
    return tap.obj_key_ok(o, n) and tap.obj_at(store, o, n, tap.obj_spec(o)) ~= nil
  end
  return whole_in(b, 1, TAP.MAX_BOSS_ID) and tap.target(store, nil, b) ~= nil
end

-- e's pending taps are gone, and with them their effect indexes (TASK-335).
function tap.clear_pending(e)
  if type(e) ~= "table" then return end
  e._mp_taps = nil
  e._mp_tap_r = nil
  e._mp_tap_dg = nil
  e._mp_tap_wait_ts = nil
end

-- Empty the drain list (its entities lose their pending taps), keyed on store.
function tap.drain_reset(store)
  for i = 1, M._tap_drain_n do
    tap.clear_pending(M._tap_drain[i])
  end
  M._tap_drain, M._tap_drain_n, M._tap_drain_store = {}, 0, store
end

-- One drain entry; true when it stays (taps still pending). The flag is set
-- only when the last one was read (ui.clicked nil), so an unread flag never
-- counts twice and no tap is lost; J.T. waits for his decal.
function tap.drain_one(e, store, used)
  local st = M._tap_stats
  local n = type(e) == "table" and e._mp_taps
  if not is_whole(n) or n < 1 or e.id == nil or store.entities[e.id] ~= e then
    tap.clear_pending(e)
    st.dropped = st.dropped + (is_whole(n) and n or 0)
    return false
  end
  local ready
  local spec = tap.obj_spec(e.template_name)
  if e.template_name == TAP.BOSS then
    if tap.boss_ok(store, e) then ready = tap.boss_decal_shown(store, e) end
  elseif spec then
    -- A level object: its own flag unread (true) waits, false counts as read
    -- (L11 resets to false); a group takes one flag per tick, in drain order.
    if tap.obj_counts(store, e, spec) then
      local group = spec.group
      ready = e.ui.clicked ~= true
        and not (group and (used[group] or tap.group_busy(store, group)))
      if ready and group then used[group] = true end
    elseif tap.obj_waits(store, e, spec) and is_finite(store.tick_ts) then
      -- Outside this side's window (TASK-706 F1): keep the taps, from the
      -- first wait, until TAP.OBJ_WAIT_S has run.
      local t0 = e._mp_tap_wait_ts
      if not is_finite(t0) then
        t0 = store.tick_ts
        e._mp_tap_wait_ts = t0
      end
      if store.tick_ts - t0 <= TAP.OBJ_WAIT_S then ready = false end
    end
  else
    local t = type(e.modifier) == "table" and store.entities[e.modifier.target_id]
    if type(t) == "table" and type(t.tower) == "table" and not t.pending_removal
        and tap.ice_counts(store, t, e) and tap.tower_has_proxy(t, e) then
      ready = true
    end
  end
  if ready == nil then
    tap.clear_pending(e)
    st.dropped = st.dropped + n
    log.debug("[TAP] %s id=%s: %d pending tap(s) dropped, it counts no more (tick %s)",
      tostring(e.template_name), tostring(e.id), n, tostring(store.tick))
    return false
  end
  -- An object's ready already means its flag was read (false or nil).
  local take = ready and spec ~= nil
  if ready and e.ui.clicked == nil then take = true end
  if take then
    e.ui.clicked = true
    e._mp_tap_wait_ts = nil
    n = n - 1
    st.clicks = st.clicks + 1
    -- Whose tap this flag is: the oldest pending one (tap.run's list).
    local by = e._mp_tap_by
    local who = type(by) == "table" and by[1] or "px"
    if type(by) == "table" then table.remove(by, 1) end
    -- That tap's effect index (TASK-335, the arcane crystal's host roll)
    -- goes with its flag; lockstep.crystal_take reads it at the roll.
    local rq = e._mp_tap_r
    local r = type(rq) == "table" and rq[1] or nil
    if type(rq) == "table" then table.remove(rq, 1) end
    e._mp_crystal_r = is_whole(r) and r or nil
    -- A dragon gold tap's host verdict (TASK-353b, its own list): 1 takes the
    -- steal now, whatever this side's window.
    local dq = e._mp_tap_dg
    local dg = type(dq) == "table" and dq[1] or nil
    if type(dq) == "table" then table.remove(dq, 1) end
    if dg == 1 then tap.dragon_force(e) end
    -- The simon gnome's: its sequence becomes the controller's now, on both
    -- sides, with its flag (TASK-337a-2, lockstep.simon_take checks it).
    if type(r) == "table" and lockstep and type(lockstep.simon_take) == "function" then
      local ok, err = pcall(lockstep.simon_take, e, r, store)
      if not ok then
        capped_error("simon_take", "[SIMON] sequence write failed: %s",
          (tostring(err):sub(1, 160):gsub("%c", " ")))
      end
    end
    local key = who .. (e.template_name == TAP.BOSS and "_body" or spec and "_obj" or "_ice")
    st[key] = (st[key] or 0) + 1
    -- TASK-706: a prop's flag, the same [INTERACT] line on both sides.
    if spec and spec.interact then
      tap.interact.note(profile.game(), e, tap.obj_key(store, e, spec), who, store)
    end
    log.debug("[TAP] %s id=%s clicked at tick %s (%d pending)", tostring(e.template_name),
      tostring(e.id), tostring(store.tick), n)
  end
  if n > 0 then
    e._mp_taps = n
    return true
  end
  tap.clear_pending(e)
  return false
end

--- host_authority's do_tick wrapper, host and client, before each tick
--- (checklist item 12): at most one ui.clicked per tapped entity, read by
--- this tick's main_script pass. Each entry under its own pcall; the list is
--- compacted in place after each decision.
function M.drain_taps(store)
  tap.dragon_restore(false, store)
  local n = M._tap_drain_n
  if n == 0 then return end
  if type(store) ~= "table" or type(store.entities) ~= "table"
      or store ~= M._tap_drain_store then
    tap.drain_reset(nil)
    return
  end
  local list, kept, used = M._tap_drain, 0, {}
  for i = 1, n do
    local e = list[i]
    local ok, keep = pcall(tap.drain_one, e, store, used)
    if not ok then
      local st = M._tap_stats
      st.errors = st.errors + 1
      capped_error("drain_taps", "[TAP] drain failed: %s",
        (tostring(keep):sub(1, 160):gsub("%c", " ")))
      tap.clear_pending(e)
      keep = false
    end
    if keep then
      kept = kept + 1
      list[kept] = e
    end
  end
  for i = kept + 1, n do list[i] = nil end
  M._tap_drain_n = kept
end

-- The tap handler (items 6, 7, 11). Reads holder_id or boss_id only; from_pid
-- only for log text and the per-player counts.
function tap.run(cmd_data, from_pid)
  local st = M._tap_stats
  local who = tap.who(from_pid)
  st[who .. "_in"] = st[who .. "_in"] + 1
  local h, b, o, on = cmd_data.holder_id, cmd_data.boss_id, cmd_data.obj, cmd_data.n
  local fields = (h ~= nil and 1 or 0) + (b ~= nil and 1 or 0) + (o ~= nil and 1 or 0)
  if fields ~= 1 then
    st.bad = st.bad + 1
    return drop_bad("tap", "target", from_pid)
  end
  if h ~= nil and not buff_holder_ok(h) then
    st.bad = st.bad + 1
    return drop_bad("tap", "holder_id", from_pid)
  end
  if b ~= nil and not whole_in(b, 1, TAP.MAX_BOSS_ID) then
    st.bad = st.bad + 1
    return drop_bad("tap", "boss_id", from_pid)
  end
  if o ~= nil and not tap.obj_key_ok(o, on) then
    st.bad = st.bad + 1
    return drop_bad("tap", "obj", from_pid)
  end
  local store = tap.store()
  if not store then
    st.store_gap = st.store_gap + 1
    return
  end
  local text = tap.target_text(h, b, o, on)
  -- A host-judged object (KRF L13 dragon gold, TASK-353b): only the host's
  -- stamp in this relayed tap counts, on every side; anything but dg = 1
  -- steals nothing, whatever this side's window.
  local ospec = o ~= nil and tap.obj_spec(o)
  local dg = ospec and ospec.open and cmd_data.dg or nil
  if ospec and ospec.open and dg ~= 1 then
    st.gone = st.gone + 1
    log.debug("[TAP] P%s tap on %s: the host's verdict is no steal (dg=%s, tick %s)",
      pid_text(from_pid), text, tostring(dg), tostring(store.tick))
    return
  end
  local e, kind = tap.target(store, h, b, o, on)
  if not e then
    st.gone = st.gone + 1
    log.debug("[TAP] P%s tap on %s: nothing counts a click there (tick %s)",
      pid_text(from_pid), text, tostring(store.tick))
    return
  end
  local n = e._mp_taps
  if not is_whole(n) or n < 0 then n = 0 end
  if n >= tap.cap(e) then
    st.over = st.over + 1
    log.debug("[TAP] P%s tap on %s: %d already pending (tick %s)", pid_text(from_pid),
      text, n, tostring(store.tick))
    return
  end
  if n == 0 then
    if M._tap_drain_store ~= store then tap.drain_reset(store) end
    if M._tap_drain_n >= TAP.MAX_DRAIN then
      st.full = st.full + 1
      log.debug("[TAP] P%s tap on %s: drain list full (tick %s)", pid_text(from_pid),
        text, tostring(store.tick))
      return
    end
    M._tap_drain_n = M._tap_drain_n + 1
    M._tap_drain[M._tap_drain_n] = e
  end
  e._mp_taps = n + 1
  st[kind] = st[kind] + 1
  st[who .. "_took"] = st[who .. "_took"] + 1
  -- The senders of the pending taps, oldest first (at most tap.cap).
  if n == 0 or type(e._mp_tap_by) ~= "table" then e._mp_tap_by = {} end
  e._mp_tap_by[#e._mp_tap_by + 1] = who
  -- Their effect indexes in the same order (TASK-335): the host's roll on an
  -- arcane crystal tap (lockstep checked it), false for any other tap.
  -- A simon gnome tap's host sequence (TASK-337a-2, lockstep checked it on a
  -- client and made it on the host) goes in the same slot.
  if n == 0 or type(e._mp_tap_r) ~= "table" then e._mp_tap_r = {} end
  local r = is_whole(cmd_data.r) and cmd_data.r or false
  if type(cmd_data.sq) == "table" then r = cmd_data.sq end
  e._mp_tap_r[#e._mp_tap_r + 1] = r
  -- A dragon gold tap's verdict (1 here) in its own list, same order.
  if n == 0 or type(e._mp_tap_dg) ~= "table" then e._mp_tap_dg = {} end
  e._mp_tap_dg[#e._mp_tap_dg + 1] = dg or false
  log.debug("[TAP] P%s tap on %s -> %s id=%s at tick %s (%d pending)", pid_text(from_pid),
    text, tostring(e.template_name), tostring(e.id), tostring(store.tick), n + 1)
end

-- Tower host_buff (items 18-25): {template, holder_id, source_id, k,
-- duration, level} rebuilt from checked fields; k kept only when whole (the window
-- is checked when it is held); duration (optional, TASK-275) finite in
-- (0, MAX_BUFF_DURATION]. The template is checked by the caller.
function tap.clean_tower_buff(d)
  if not buff_holder_ok(d.holder_id) then return nil, "holder_id" end
  if d.source_id ~= nil and not whole_in(d.source_id, 1, MAX_ENTITY_ID) then
    return nil, "source_id"
  end
  if d.duration ~= nil and not (finite_in(d.duration, 0, TAP.MAX_BUFF_DURATION)
      and d.duration > 0) then
    return nil, "duration"
  end
  -- level (optional, TASK-291n): the host's modifier level, 1..MAX_BUFF_LEVEL.
  if d.level ~= nil and not whole_in(d.level, 1, MAX_BUFF_LEVEL) then
    return nil, "level"
  end
  return { template = d.template, holder_id = d.holder_id, source_id = d.source_id,
    k = is_whole(d.k) and d.k or nil, duration = d.duration, level = d.level }
end

-- S228-2: template fields a Frontiers hero's level_up(initial) fills in only
-- when that skill is learnt (kr2/game_scripts.lua :13819-13826 consecrate,
-- :17373-17380 roar; templates :5761 and :9075 ship them nil). Their shared
-- script adds extra_damage and waits out modifier.duration (:14158-14184),
-- so without numbers it throws and leaves the modifier and its decal.
tap.NEEDS_NUMBERS = {
  mod_priest_consecrate = { extra_damage = true, duration = true },
  mod_minotaur_roaroffury = { extra_damage = true },
}

-- Template `name` (tpl) has every number its script needs on this side.
function tap.template_ready(name, tpl)
  local needs = tap.NEEDS_NUMBERS[name]
  if not needs then return true end
  if needs.extra_damage and type(tpl.extra_damage) ~= "number" then return false end
  if needs.duration and type(tpl.modifier.duration) ~= "number" then return false end
  return true
end

-- The four whose game site picks towers without tower.can_be_mod, so the
-- host's lands on build sites and level towers too (TASK-228 round 3):
-- kr2/game_scripts.lua black dragon :5747, efreeti :8437 / :8447, Umbra
-- :9532; kr3/game_scripts.lua Mactans :11727.
tap.ANY_TOWER = { mod_black_dragon = true, mod_efreeti = true, mod_umbra = true,
  mod_mactans_tower_block = true }

-- The game's own modifier on this side's tower, inserted under
-- host_authority's pcall (queue_host_modifier). The ice's script then blocks
-- the tower and counts the routed taps. Refused (counted, debug): a tower the
-- game never mods (S228-1: every other game site filters tower.can_be_mod,
-- kr1 :2024, kr2 :1552, kr3 :13185 and the rest; false on build sites, all/
-- templates.lua:1145, and level towers like KRF's Neptune) unless the name is
-- in tap.ANY_TOWER, and a template not ready here (tap.template_ready).
function tap.apply_tower_buff(b, store)
  local st = M._tap_stats
  if tap.store() ~= store then
    st.store_gap = st.store_gap + 1
    return
  end
  local t = tap.tower(store, b.holder_id)
  if not t then
    st.not_found = st.not_found + 1
    log.debug("[BUFF] %s on tower holder=%s: no such tower here", b.template,
      tostring(b.holder_id))
    return
  end
  if t.tower.can_be_mod == false and not tap.ANY_TOWER[b.template] then
    st.refused = st.refused + 1
    log.debug("[BUFF] %s on tower holder=%s refused: the game never mods %s", b.template,
      tostring(b.holder_id), tostring(t.template_name))
    return
  end
  local E = package.loaded["entity_db"]
  local tpl = type(E) == "table" and type(E.entities) == "table" and E.entities[b.template]
  if type(tpl) ~= "table" or type(tpl.modifier) ~= "table" then return end
  if not tap.template_ready(b.template, tpl) then
    st.refused = st.refused + 1
    log.debug("[BUFF] %s on tower holder=%s refused: its template is not set here",
      b.template, tostring(b.holder_id))
    return
  end
  local m = E:create_entity(b.template)
  if not (m and m.modifier) then return end
  m.modifier.target_id = t.id
  m.modifier.source_id = b.source_id
  -- On the tower, as the game sites put it (kr3/game_scripts.lua :12566
  -- drow queen, :11851 Mactans); mod_tower_block (all/scripts.lua:5427)
  -- never moves it, the others set the same spot in their own update.
  if type(m.pos) == "table" and type(t.pos) == "table" and is_finite(t.pos.x)
      and is_finite(t.pos.y) then
    m.pos.x, m.pos.y = t.pos.x, t.pos.y
  end
  if b.duration then m.modifier.duration = b.duration end
  if b.level then m.modifier.level = b.level end
  queue_host_modifier(m)
  st.buffs = st.buffs + 1
  local out = (st.buffs <= BUFF_INFO_FIRST or st.buffs % BUFF_INFO_EVERY == 0) and log.info
    or log.debug
  out("Applied host buff: %s on tower holder=%s at tick %s k=%s (#%d this level)", b.template,
    tostring(b.holder_id), tostring(store.tick), tostring(b.k), st.buffs)
end

function tap.apply_tower_buff_safe(b, store)
  local ok, err = pcall(tap.apply_tower_buff, b, store)
  if not ok then
    local st = M._tap_stats
    st.buff_errors = st.buff_errors + 1
    if st.buff_errors <= BAD_LOG_FIRST then
      log.error("[BUFF] applying %s on a tower failed: %s", b.template,
        (tostring(err):sub(1, 200):gsub("%c", " ")))
    end
  end
end

-- Empty the tower hold, then key it on `store` (nil: none).
function tap.tower_hold_reset(store)
  M._held_tower_buffs, M._held_tower_buff_n, M._held_tower_buffs_store = {}, 0, store
  M._held_tower_buffs_restarts = type(store) == "table" and store.restart_count or nil
  M._held_tower_buffs_tick = nil
  M._tower_buff_keys, M._tower_buff_key_n = {}, 0
end

-- Item 22, the enemy hold's rule (enemy_hold_for): another store, a restart
-- (restart_count went up) or a tick that went back drops the hold.
function tap.tower_hold_for(store)
  local now = store.tick
  if M._held_tower_buffs_store ~= store or M._held_tower_buffs_restarts ~= store.restart_count
      or (is_whole(now) and M._held_tower_buffs_tick ~= nil
        and now < M._held_tower_buffs_tick) then
    tap.tower_hold_reset(store)
  end
  if is_whole(now) then M._held_tower_buffs_tick = now end
end

-- Hold a checked tower buff until this side's tick reaches k (queued then, it
-- enters at k+1 as the host's did), or apply it now: no stamp or one outside
-- 0..tick+BUFF_TICK_AHEAD (counted), k reached, or a full hold (O(1)).
-- An exact repeat of holder|template|k is dropped (item 23).
function tap.hold_tower_buff(b, store)
  local st = M._tap_stats
  tap.tower_hold_for(store)
  local now = store.tick
  if not is_whole(now) or not whole_in(b.k, 0, now + BUFF_TICK_AHEAD) then
    st.bad_stamp = st.bad_stamp + 1
    b.k = nil
    return tap.apply_tower_buff_safe(b, store)
  end
  local key = tostring(b.holder_id) .. "|" .. b.template .. "|" .. string.format("%d", b.k)
  if M._tower_buff_keys[key] then
    st.repeats = st.repeats + 1
    log.debug("[BUFF] %s on tower holder=%s k=%d dropped: a repeat", b.template,
      tostring(b.holder_id), b.k)
    return
  end
  if M._tower_buff_key_n >= TAP.MAX_BUFF_KEYS then
    M._tower_buff_keys, M._tower_buff_key_n = {}, 0
  end
  M._tower_buff_keys[key] = true
  M._tower_buff_key_n = M._tower_buff_key_n + 1
  if b.k <= now then
    if b.k < now then st.late = st.late + 1 else st.on_time = st.on_time + 1 end
    return tap.apply_tower_buff_safe(b, store)
  end
  if M._held_tower_buff_n >= TAP.MAX_HELD_BUFFS then
    st.overflow = st.overflow + 1
    return tap.apply_tower_buff_safe(b, store)
  end
  M._held_tower_buff_n = M._held_tower_buff_n + 1
  M._held_tower_buffs[M._held_tower_buff_n] = b
  st.held = st.held + 1
end

-- Once a frame (check_delayed_start, after the frame's tick): the held tower
-- buffs whose k this side's tick has reached, each under its own pcall,
-- compacted in place.
function tap.release_held_tower_buffs()
  if M._held_tower_buff_n == 0 then return end
  local store = tap.store()
  if not store then
    tap.tower_hold_reset(nil)
    return
  end
  tap.tower_hold_for(store)
  local now = store.tick
  local n = M._held_tower_buff_n
  if n == 0 or not is_whole(now) then return end
  local list, kept = M._held_tower_buffs, 0
  for i = 1, n do
    local b = list[i]
    if b.k > now then
      kept = kept + 1
      list[kept] = b
    else
      tap.apply_tower_buff_safe(b, store)
    end
  end
  for i = kept + 1, n do list[i] = nil end
  M._held_tower_buff_n = kept
end

-- The level attempt's one count line (taps on both roles, the tower buffs on
-- a client), and the [AIM] line when a sunray or Neptune aim ran (TASK-135,
-- TASK-334): at victory or defeat, at a restart, else at the next level
-- entry. Each line only when
-- its counts are not all zero. `reason` is a literal from this file.
function tap.log_total(reason)
  local st = M._tap_stats
  if st.logged then return end
  local sum, aims = 0, 0
  for k, v in pairs(st) do
    if k:sub(1, 4) == "aim_" then
      aims = aims + v
    elseif k ~= "logged" then
      sum = sum + v
    end
  end
  if sum == 0 and aims == 0 then return end
  st.logged = true
  local role = (lockstep and lockstep.is_host) and "host" or "client"
  if aims > 0 then
    log.info("[AIM] %s level end (%s): tower aims set=%d (P1=%d P2=%d other=%d) "
      .. "on_enemy=%d on_point=%d; dropped not_ready=%d no_tower=%d bad=%d store_gap=%d",
      role, reason, st.aim_p1 + st.aim_p2 + st.aim_px, st.aim_p1, st.aim_p2, st.aim_px,
      st.aim_enemy, st.aim_point, st.aim_not_ready, st.aim_no_tower, st.aim_bad,
      st.aim_store_gap)
  end
  if sum == 0 then return end
  -- The last part says whose taps ran and counted (see tap.new_stats), so a
  -- rig log shows both players' clicks.
  log.info("[TAP] %s level end (%s): taps ice=%d body=%d clicks=%d gone=%d over=%d full=%d "
    .. "dropped=%d bad=%d store_gap=%d errors=%d; tower buffs applied=%d held=%d on_time=%d "
    .. "late=%d bad_stamp=%d overflow=%d not_found=%d refused=%d repeats=%d errors=%d; "
    .. "by player "
    .. "P1 in=%d took=%d ice_clicks=%d body_clicks=%d, "
    .. "P2 in=%d took=%d ice_clicks=%d body_clicks=%d, "
    .. "other in=%d took=%d ice_clicks=%d body_clicks=%d",
    role, reason, st.ice, st.body,
    st.clicks, st.gone, st.over, st.full, st.dropped, st.bad, st.store_gap, st.errors,
    st.buffs, st.held, st.on_time, st.late, st.bad_stamp, st.overflow, st.not_found,
    st.refused, st.repeats, st.buff_errors, st.p1_in, st.p1_took, st.p1_ice, st.p1_body, st.p2_in,
    st.p2_took, st.p2_ice, st.p2_body, st.px_in, st.px_took, st.px_ice, st.px_body)
  -- Level objects (TASK-269a), their own line so the one above keeps its shape.
  if st.obj > 0 then
    log.info("[TAP] %s level end (%s): level objects taps=%d clicks P1=%d P2=%d other=%d",
      role, reason, st.obj, st.p1_obj, st.p2_obj, st.px_obj)
  end
end

-- Once per process (hump.signal handlers are never cleared). game:restart
-- keeps the store, never reaches M.init, sets store.restarted and emits
-- game-start (all/game.lua:185-200): the retry counts afresh.
function tap.register_signals()
  if M._tap_signals then return end
  local signal = package.loaded["hump.signal"]
  if type(signal) ~= "table" or type(signal.register) ~= "function" then return end
  M._tap_signals = true
  -- The CO-OP GOLD level total rides these too (TASK-644).
  signal.register("game-victory", function()
    pcall(tap.log_total, "victory")
    pcall(gold.log_level_total, "victory")
  end)
  signal.register("game-defeat", function()
    pcall(tap.log_total, "defeat")
    pcall(gold.log_level_total, "defeat")
  end)
  signal.register("game-start", function(store)
    if type(store) == "table" and store.restarted then
      pcall(tap.log_total, "restart")
      M._tap_stats = tap.new_stats()
      pcall(gold.new_attempt, "restart")
    end
  end)
end

-- Level entry (M.init): the last attempt's line if none was written, then the
-- counts, the drain list and the tower hold start over.
function M.taps_level_entry()
  pcall(tap.log_total, "level entry")
  M._tap_stats = tap.new_stats()
  tap.drain_reset(nil)
  tap.tower_hold_reset(nil)
  pcall(tap.register_signals)
end

--------------------------------------------------------------------------------
-- Delayed start_battle (non-ready player 10s countdown)
--------------------------------------------------------------------------------

-- The only start of the not-ready path (TASK-111): the lobby's bar only
-- displays the count; the present hook no longer starts a level from it.
M._delayed_start_battle = nil

-- TASK-387c: the game running here as a start_battle `campaign` ("kr1",
-- "kr2", "kr3"; KR_GAME, which a campaign switch sets), else "kr1".
function M.running_campaign()
  local game = rawget(_G, "KR_GAME")
  if type(game) == "string" and require("mod.coop.fuse_journey").CAMPAIGN_NAMES[game] then
    return game
  end
  return "kr1"
end

-- TASK-387c r2 (S387c1-1/2): true while a campaign switch is running here
-- (mod/coop/fuse_proof.lua pending: requested, not yet shown).
function M.switch_pending()
  local proof = package.loaded["mod.coop.fuse_proof"]
  return type(proof) == "table" and proof.pending ~= nil
end

-- A start for campaign is checked and started here as it is: it is the
-- running game and no switch is running.
function M.campaign_here(campaign)
  return campaign == M.running_campaign() and not M.switch_pending()
end

M.TRAVEL_MAX_LEGS = 2   -- a running switch, then the start's own journey

-- TASK-387c (docs/research/task-387c-coop-journey.md section 2): a client's
-- way to a host start in another game, or any start while a switch runs;
-- d is the delayed start, d.campaign the host's game. Each frame:
--   a switch running (the player's own, an earlier start's): it is polled
--     to its end first, whatever its game (r2, S387c1-1/2), never orphaned;
--   then, still not on the campaign: only from the active map (WARDEN-294:
--     "wait" holds, "no" is refused as on HEAD, refuse_start), refused
--     unless it is kr1 (home) or a campaign the One Kingdom joined
--     (mod/coop/fuse.lua; the door check J2 should make that unreachable),
--     else fuse_journey.request, the switch on the director's next map
--     load, polled the same way;
--   "no switch running" counts as the end (someone else polled it, 387a
--   review note a). At most TRAVEL_MAX_LEGS switches per start.
-- On the campaign with no switch running, the start is checked again there
-- (its levels and heroes). Returns false while on the way, true to start,
-- nil when dropped (one capped line; d.refused: start_refused's why, TASK-426,
-- "journey" when unset).
function M.travel_for_start(d)
  local journey = require("mod.coop.fuse_journey")
  local c = d.campaign
  local name = tostring(journey.CAMPAIGN_NAMES[c])
  local id = name .. ":" .. pid_text(d.level_idx)
  if not d.travelling and M.switch_pending() then
    d.travelling = true
    M._travel_switch = true
    d.legs = (d.legs or 0) + 1
    log.info("journey %s for host start %s: a switch is running; waiting for its end", name, id)
  end
  if d.travelling then
    local ok, done, why = pcall(journey.poll)
    if ok and done == false then return false end
    d.travelling = nil
    M._travel_switch = nil
    if not (ok and (done == true or why == "no switch running")) then
      capped_error("journey_failed", "Host start %s: switch failed: %s", id,
        (tostring(ok and why or done):sub(1, 120):gsub("%c", " ")))
      if c ~= M.running_campaign() then return nil end
    end
  end
  if c ~= M.running_campaign() then
    if (d.legs or 0) >= M.TRAVEL_MAX_LEGS then
      capped_error("journey_failed", "Host start %s dropped: still on %s after %d switches",
        id, M.running_campaign(), d.legs)
      return nil
    end
    local place = M.level_start_place(util.find_screen_map())
    if place == "wait" then return false end
    if place ~= "map" then
      refuse_start(d.level_idx, "delayed")
      d.refused = "screen"
      return nil
    end
    local why = nil
    local ok_f, fuse = pcall(require, "mod.coop.fuse")
    if c ~= "kr1" and not (ok_f and type(fuse) == "table" and fuse.campaign_joined(c)) then
      why = "the One Kingdom session did not join it"
    end
    if not why then
      local ok, res, rwhy = pcall(journey.request, c)
      if not (ok and res) then why = ok and tostring(rwhy) or tostring(res) end
    end
    if why then
      capped_error("journey_refused", "Host start %s dropped: no journey to %s: %s", id, name,
        (why:sub(1, 120):gsub("%c", " ")))
      return nil
    end
    d.travelling = true
    M._travel_switch = true
    d.legs = (d.legs or 0) + 1
    log.info("journey %s for host start %s", name, id)
    return false
  end
  local bad = start_battle_problem(d.cmd_data)
  if bad then
    drop_bad("start_battle", bad, d.from_pid)
    d.refused = M.refuse_why(bad)
    return nil
  end
  d.campaign = nil
  return true
end

-- TASK-387c r3 (S387c1-2 residual): a switch a host start asked for or
-- joined (M._travel_switch) is polled to its end here when that start is
-- gone (quit_level, the session's end, its age, init, a throw); a newer
-- travelling start polls it itself. Its end with the co-op session over,
-- outside kr1: the journey home from the map (M._travel_home), polled the
-- same way. The player's own journeys (fuse_edge) never set the flag.
M._travel_switch = nil
M._travel_home = nil

function M.session_on()
  return lockstep and lockstep.enabled and lockstep.lobby_ready and true or false
end

function M.finish_orphan_switch()
  local journey = require("mod.coop.fuse_journey")
  if M._travel_switch then
    local ok, done, why = pcall(journey.poll)
    if ok and done == false then return end
    M._travel_switch = nil
    log.info("Host start switch ended with no start waiting (%s); on %s",
      ok and (done == true and "arrived" or (tostring(why):sub(1, 80):gsub("%c", " ")))
        or "poll threw", M.running_campaign())
    if not M.session_on() and M.running_campaign() ~= "kr1" then M._travel_home = true end
    return
  end
  if not M._travel_home then return end
  if M.session_on() or M.running_campaign() == "kr1" then
    M._travel_home = nil
    return
  end
  local place = M.level_start_place(util.find_screen_map())
  if place == "wait" then return end
  M._travel_home = nil
  if place ~= "map" then
    capped_error("journey_refused", "No journey home to kr1: the map is not the active screen")
    return
  end
  local ok, res, rwhy = pcall(journey.request, "kr1")
  if not (ok and res) then
    capped_error("journey_refused", "No journey home to kr1: %s",
      (tostring(ok and rwhy or res):sub(1, 120):gsub("%c", " ")))
    return
  end
  M._travel_switch = true
  log.info("journey kr1 home: the co-op session ended during a host start's switch")
end

function M.check_delayed_start()
  -- Called once a frame by lockstep.update: also the release point of the
  -- held soldier buffs (TASK-086) and enemy buffs (TASK-092). Each release is
  -- isolated, so a throw there cannot stop the start below (S111-2).
  local ok, err = pcall(release_held_buffs)
  if not ok then
    capped_error("release_buffs", "Held soldier buff release failed: %s",
      (tostring(err):sub(1, 160):gsub("%c", " ")))
  end
  ok, err = pcall(release_held_enemy_buffs)
  if not ok then
    capped_error("release_enemy_buffs", "Held enemy buff release failed: %s",
      (tostring(err):sub(1, 160):gsub("%c", " ")))
  end
  -- A flooded second's "went to debug" line (S336b-2).
  pcall(log_cap.flush)
  -- Tower buffs held to their host tick (TASK-134).
  ok, err = pcall(tap.release_held_tower_buffs)
  if not ok then
    capped_error("release_tower_buffs", "Held tower buff release failed: %s",
      (tostring(err):sub(1, 160):gsub("%c", " ")))
  end
  -- TASK-387c r3: a host start's switch with nobody polling it.
  local cur = M._delayed_start_battle
  if (M._travel_switch or M._travel_home) and not (cur and cur.travelling) then
    ok, err = pcall(M.finish_orphan_switch)
    if not ok then
      M._travel_switch, M._travel_home = nil, nil
      capped_error("journey_failed", "Host start switch poll failed: %s",
        (tostring(err):sub(1, 160):gsub("%c", " ")))
    end
  end
  if not M._delayed_start_battle then return end
  local frame = rawget(_G, "_mp_frame") or 0
  local d = M._delayed_start_battle
  if os.clock() < d.fire_at then return end

  -- Due: dropped once its session is over or it is too old (S111-4).
  if not M.held_start_ok(d.armed_at, d.level_idx, "delayed") then
    M._delayed_start_battle = nil
    pcall(function() require("mod.ui.lobby").cancel_countdown() end)
    return
  end

  -- TASK-387c: a start in another game travels there first.
  if d.campaign then
    local ok_t, arrived = pcall(M.travel_for_start, d)
    if not ok_t then
      capped_error("journey_failed", "Host start journey failed: %s",
        (tostring(arrived):sub(1, 160):gsub("%c", " ")))
    end
    if ok_t and arrived == false then return end
    if not (ok_t and arrived) then
      M._delayed_start_battle = nil
      pcall(function() require("mod.ui.lobby").cancel_countdown() end)
      M.send_start_refused(d.cmd_data, d.refused or "journey")
      return
    end
  end

  -- Due (TASK-111): held while the map is not up yet or is on its way,
  -- refused (and dropped) when another screen runs, started from the map.
  local place = M.level_start_place(util.find_screen_map())
  if place == "wait" then return end
  M._delayed_start_battle = nil
  if place ~= "map" then
    pcall(function() require("mod.ui.lobby").cancel_countdown() end)
    refuse_start(d.level_idx, "delayed")
    M.send_start_refused(d.cmd_data, "screen")
    return
  end

  -- Time's up — fire the EXACT same code as the ready path
  log.info("DELAYED START: forcing entry to level %d mode %d difficulty %d NOW (frame %d)",
    d.level_idx, d.level_mode, d.level_difficulty, frame)

  -- Close menus
  pcall(function()
    local lobby = require("mod.ui.lobby")
    if lobby.state ~= "HIDDEN" then lobby.hide() end
    lobby.cancel_countdown()
  end)
  pcall(function()
    local screen_map = util.find_screen_map()
    if screen_map and screen_map.hero_room and not screen_map.hero_room.hidden then
      screen_map.hero_room:hide()
    end
  end)

  -- Apply hero data from the original start_battle packet
  if d.cmd_data and d.cmd_data.hero_selections then
    pcall(function()
      -- TASK-387c (4c): this side's 4 s line, before its own entry changes.
      require("mod.coop.hero_picks").note_start(d.cmd_data.hero_selections,
        lockstep and lockstep.local_player_id or 1)
      for pid_str, tmpl in pairs(d.cmd_data.hero_selections) do
        hero.set_player_hero(tonumber(pid_str) or pid_str, tmpl)
      end
    end)
  end
  if d.cmd_data and d.cmd_data.hero_statuses and lockstep then
    pcall(function()
      if not lockstep._peer_hero_statuses then lockstep._peer_hero_statuses = {} end
      for pid_str, status in pairs(d.cmd_data.hero_statuses) do
        lockstep._peer_hero_statuses[tonumber(pid_str) or pid_str] = {
          xp = status.xp or 0, skills = status.skills or {},
        }
      end
    end)
  end

  -- Enter level — the EXACT code that works in the ready path
  rawset(_G, "_mp_start_executing", true)
  rawset(_G, "_mp_reset_hooks_pending", true)
  local started, err = pcall(function()
    local screen_map = util.find_screen_map()
    if screen_map and screen_map.start_level then
      M.start_level_with_difficulty(screen_map, d.level_idx, d.level_mode, d.level_difficulty,
        d.cmd_data and d.cmd_data.round_id, d.cmd_data)
    end
  end)
  rawset(_G, "_mp_start_executing", false)
  if not started then
    log.error("Delayed level start failed: %s", (tostring(err):sub(1, 160):gsub("%c", " ")))
  end
  rawset(_G, "_mp_last_ping", "JOINING LEVEL " .. d.level_idx
    .. M.difficulty_suffix(d.level_difficulty))
  rawset(_G, "_mp_last_ping_frame", frame)
end

--------------------------------------------------------------------------------
-- Execute a game command (central dispatcher)
--------------------------------------------------------------------------------

function M.execute(cmd_type, cmd_data, from_pid)
  -- cmd_type is checked before it is logged or used (TASK-046 item 4).
  if not is_cmd_type(cmd_type) then
    drop_bad("command", "cmd_type", from_pid)
    return
  end
  -- A missing cmd_data is an empty one, as in lockstep.handle_game_cmd.
  if cmd_data == nil then cmd_data = {} end
  if type(cmd_data) ~= "table" then
    drop_bad(cmd_type, "cmd_data", from_pid)
    return
  end
  log_cap.pid = from_pid
  if DEBUG_LOG_CMDS[cmd_type] then
    log.debug("Executing command: %s from P%s", cmd_type, pid_text(from_pid))
  else
    log_cap.note("Executing command: %s from P%s", cmd_type, pid_text(from_pid))
  end

  -- Play lock (host): gates every client command (requests, _confirmed
  -- powers, hero_path) and the host's own unconfirmed move/power requests.
  -- Whatever the host itself queued into tick-sync passes (see above).
  -- A check that throws lets the command through, as the client runs it
  -- too (TASK-046 item 3, same rule as lockstep.host_drops_client_cmd).
  if M.HERO_LOCKED_COMMANDS[cmd_type]
      and not is_own_host_result(cmd_type, cmd_data, from_pid) then
    local ok, drop = pcall(M.host_drops_before_heroes_in, cmd_type, from_pid)
    if not ok then
      if not M._lock_check_logged then
        M._lock_check_logged = true
        log.error("[PLAY_LOCK] heroes-in check failed (%s); %s from P%s not gated",
          (tostring(drop):sub(1, 160):gsub("%c", " ")), cmd_type, pid_text(from_pid))
      end
    elseif drop then
      return
    end
  end

  -- Fast path: cursor updates don't need game_gui
  if cmd_type == "cursor" then
    -- Checked (TASK-056 item 4): the sender's pid and two finite coordinates.
    if not is_pid(from_pid) then return drop_bad("cursor", "sender", from_pid) end
    if not (finite_in(cmd_data.x, -CURSOR_MAX, CURSOR_MAX)
        and finite_in(cmd_data.y, -CURSOR_MAX, CURSOR_MAX)) then
      return drop_bad("cursor", "x/y", from_pid)
    end
    coop_ui.update_remote_cursor(cmd_data.x, cmd_data.y, from_pid)
    return
  end

  -- Fast path: hero_select doesn't need game_gui
  if cmd_type == "hero_select" then
    M._exec_hero_select(cmd_data, from_pid)
    return
  end

  -- Fast path: host says every hero is in (play lock, TASK-032)
  if cmd_type == "heroes_in" then
    hero_spawn.on_host_heroes_in(cmd_data or {}, from_pid)
    return
  end

  -- Fast path: ready state toggle
  if cmd_type == "mp_ready" then
    -- The pid is the sender's, not the body's (TASK-046 item 5a).
    if not is_pid(from_pid) then return drop_bad("mp_ready", "sender", from_pid) end
    if cmd_data.ready ~= nil and type(cmd_data.ready) ~= "boolean" then
      return drop_bad("mp_ready", "ready", from_pid)
    end
    pcall(function()
      local lobby = require("mod.ui.lobby")
      local pid = from_pid
      lobby.peer_ready[pid] = cmd_data.ready or false
      log_cap.note("P%d ready state: %s", pid, tostring(cmd_data.ready))
      -- Refresh lobby UI if visible
      if lobby.state == "CONNECTED" and lobby.panel then
        pcall(function() lobby.refresh_connected() end)
      end
    end)
    return
  end

  -- Fast path: client diagnostic forwarding (client → host, logged here)
  -- Host only, one packet per sender per DIAG.MIN_GAP_S, every value checked
  -- or replaced by "?" and the text lists capped (TASK-056 item 1, T46-4).
  if cmd_type == "client_diag" then
    if not (lockstep and lockstep.is_host) then
      return drop_bad("client_diag", "on client", from_pid)
    end
    if not is_pid(from_pid) then return drop_bad("client_diag", "sender", from_pid) end
    local now = os.clock()
    local last = M._client_diag_at[from_pid]
    if last and now >= last and now - last < DIAG.MIN_GAP_S then
      -- Debug only: two honest packets can arrive together after a stall.
      log.debug("[CLIENT_DIAG:P%d] skipped: %.1f s after the last one", from_pid, now - last)
      return
    end
    M._client_diag_at[from_pid] = now
    local d = cmd_data
    local c = type(d.counts) == "table" and d.counts or {}
    local r = type(d.id_ranges) == "table" and d.id_ranges or {}
    log.info("[CLIENT_DIAG:P%d] E.last_id=%s offset_applied=%s total=%s enemy=%s hero=%s"
      .. " tower=%s soldier=%s proj=%s mod=%s fx=%s other=%s dead=%s host_spawned=%s",
      from_pid, diag_value(d.last_id), diag_value(d.offset_applied), diag_value(c.total),
      diag_value(c.enemy), diag_value(c.hero), diag_value(c.tower), diag_value(c.soldier),
      diag_value(c.projectile), diag_value(c.modifier), diag_value(c.fx), diag_value(c.other),
      diag_value(c.dead), diag_value(c.host_spawned))
    log.info("[CLIENT_DIAG:P%d] ID_RANGES enemy=[%s..%s] local=[%s..%s] recv=%s blocked=%s"
      .. " collisions=%s", from_pid, diag_value(r.enemy_min), diag_value(r.enemy_max),
      diag_value(r.local_min), diag_value(r.local_max), diag_value(d.spawns_recv),
      diag_value(d.spawns_blocked), diag_value(d.collisions))
    if type(d.enemy_samples) == "table" then
      for i, sample in ipairs(d.enemy_samples) do
        if i > DIAG.SAMPLES_MAX then break end
        log.info("[CLIENT_DIAG:P%d] Enemy: %s", from_pid, diag_text(sample))
      end
    end
    local frozen = type(d.frozen) == "table" and d.frozen or {}
    if #frozen > 0 then
      log.info("[CLIENT_DIAG:P%d] FROZEN entities (%d):", from_pid, #frozen)
      for i, f in ipairs(frozen) do
        if i > DIAG.FROZEN_MAX then
          log.info("[CLIENT_DIAG:P%d] FROZEN: %d more not logged", from_pid,
            #frozen - DIAG.FROZEN_MAX)
          break
        end
        log.info("[CLIENT_DIAG:P%d] FROZEN: %s", from_pid, diag_text(f))
      end
    end
    return
  end

  -- Fast path: host state snapshot
  -- Enemies: HP/death only (no position snap — they walk their own paths)
  -- Heroes: position correction with drift threshold + HP/XP sync
  if cmd_type == "host_state" then
    -- The host never applies a host_state (security P-3, P-5).
    if lockstep and lockstep.is_host then return drop_bad("host_state", "on host", from_pid) end
    local store = lockstep and lockstep.store
    if not store then return end
    -- Every value is checked before the first write (TASK-046 item 1).
    local bad = host_state_problem(cmd_data)
    if bad then return drop_bad("host_state", bad, from_pid) end

    -- Held until the client's own tick reaches the host's (TASK-041)
    hold_host_state(clean_host_state(cmd_data), store)

    return
  end

  -- Fast path: host spawns entities on clients
  if cmd_type == "host_spawns" then
    if cmd_data.entities then
      -- Log ID range of incoming batch
      local min_id, max_id = 999999, 0
      for _, e in ipairs(cmd_data.entities) do
        if e.id < min_id then min_id = e.id end
        if e.id > max_id then max_id = e.id end
      end
      log.info("[DIAG:HOST_SPAWNS] Receiving %d entities, ID range=[%d..%d]",
        #cmd_data.entities, min_id, max_id)

      local host_auth
      pcall(function() host_auth = require("mod.net.host_authority") end)
      if host_auth and lockstep then
        host_auth.apply_spawns(cmd_data.entities, lockstep.store, lockstep.simulation)
      end
    end
    return
  end

  -- Fast path: full target sync from host (replaces old hero_targets)
  -- All targeting decisions come from host. Client applies to target cache
  -- and physical blocking. See mod/hooks/target_sync.lua for details.
  if cmd_type == "target_sync" then
    if lockstep and lockstep.store then
      local target_sync
      pcall(function() target_sync = require("mod.hooks.target_sync") end)
      if target_sync then
        pcall(function() target_sync.apply_target_data(cmd_data, lockstep.store) end)
      end
    end
    return
  end

  -- Fast path: combat events (host sends attack anims, projectiles, damage, death)
  if cmd_type == "combat_events" then
    if lockstep and lockstep.store then
      pcall(function()
        local combat_ev = require("mod.hooks.combat_events")
        combat_ev.apply_events(cmd_data, lockstep.store, lockstep.simulation)
      end)
    end
    return
  end

  -- Fast path: host buff applied (modifier entity created on host, replicate on client)
  if cmd_type == "host_buff" then
    -- template: a modifier the game really puts on that kind of target
    -- (TASK-046 item 5a): a tower takes only TOWER_MODIFIERS; a hero is
    -- checked against HERO_BUFFS (TASK-056 item 5, hero_buff_rule).
    local template = cmd_data.template
    if not is_name(template) then return drop_bad("host_buff", "template", from_pid) end
    -- A shield end (TASK-130), before the shape split so that an end can
    -- never become an add (security C1): only rm == true on the shield, in
    -- the enemy shape; any other rm is dropped. The one hero rm is the
    -- minotaur dust's end (TASK-357 item 2): rm == true, hero_template only.
    if cmd_data.rm ~= nil then
      if cmd_data.rm == true and template == M.HERO_DUST_MODIFIER and cmd_data.holder_id == nil
          and cmd_data.tid == nil and cmd_data.hero_template ~= nil then
        if not is_name(cmd_data.hero_template) then
          return drop_bad("host_buff", "hero_template", from_pid)
        end
        if not lockstep or lockstep.is_host then return end   -- the host sends with skip_local
        return M.hero_dust_end(cmd_data.hero_template)
      end
      if cmd_data.rm ~= true or template ~= SHIELD_MODIFIER or cmd_data.holder_id ~= nil
          or cmd_data.hero_template ~= nil then
        return drop_bad("host_buff", "enemy rm", from_pid)
      end
      if not lockstep or lockstep.is_host then return end   -- the host sends with skip_local
      local b, bad = clean_shield_end(cmd_data)
      if not b then return drop_bad("host_buff", bad, from_pid) end
      local store = lockstep.store
      if type(store) == "table" and type(store.entities) == "table" and lockstep.simulation then
        hold_enemy_buff(b, store)
      end
      return
    end
    -- A soldier (TASK-086) or an enemy (TASK-092): neither holder_id nor
    -- hero_template; the enemy shape by its template, before any lookup.
    if cmd_data.holder_id == nil and cmd_data.hero_template == nil then
      if ENEMY_MODIFIERS[template] then
        if not lockstep or lockstep.is_host then return end   -- the host sends with skip_local
        local b, bad = clean_enemy_buff(cmd_data)
        if not b then return drop_bad("host_buff", bad, from_pid) end
        local store = lockstep.store
        if type(store) == "table" and type(store.entities) == "table" and lockstep.simulation then
          hold_enemy_buff(b, store)
        end
        return
      end
      local b, bad = clean_soldier_buff(cmd_data)
      if not b then return drop_bad("host_buff", bad, from_pid) end
      if not lockstep or lockstep.is_host then return end   -- the host sends with skip_local
      local store = lockstep.store
      if type(store) == "table" and type(store.entities) == "table" and lockstep.simulation then
        hold_soldier_buff(b, store)
      end
      return
    end
    if cmd_data.holder_id ~= nil and not is_tower_modifier(template) then
      return drop_bad("host_buff", "tower modifier", from_pid)
    end
    if cmd_data.holder_id == nil and not is_name(cmd_data.hero_template) then
      return drop_bad("host_buff", "hero_template", from_pid)
    end
    -- A hero's buff against HERO_BUFFS (TASK-056 item 5): refused ones are
    -- dropped and counted, unlisted ones applied and counted; each new
    -- template gets one info line (hero_buff_note). template passed is_name.
    if cmd_data.holder_id == nil then
      local rule = hero_buff_rule(template)
      if rule == nil then
        M._hero_buff_refused = M._hero_buff_refused + 1
        hero_buff_note(template, "[BUFF] hero buff %s refused: not a modifier the game puts"
          .. " on a hero (#%d)", template, M._hero_buff_refused)
        return
      elseif rule == "unlisted" then
        M._hero_buff_unlisted = M._hero_buff_unlisted + 1
        hero_buff_note(template, "[BUFF] hero buff %s not in HERO_BUFFS (allowed, game %s)",
          template, tostring(profile.game()))
      end
    end
    if cmd_data.source_id ~= nil and not whole_in(cmd_data.source_id, 1, MAX_ENTITY_ID) then
      return drop_bad("host_buff", "source_id", from_pid)
    end
    -- A tower (TASK-134, checklist items 18-25): rebuilt, then held to the
    -- host tick k (tap.hold_tower_buff), so J.T.'s ice starts and counts
    -- the routed taps on the host's ticks.
    if cmd_data.holder_id ~= nil then
      if not lockstep or lockstep.is_host then return end   -- the host sends with skip_local
      local b, bad = tap.clean_tower_buff(cmd_data)
      if not b then return drop_bad("host_buff", bad, from_pid) end
      local E = package.loaded["entity_db"]
      local tpl = type(E) == "table" and type(E.entities) == "table" and E.entities[template]
      if type(tpl) ~= "table" or not tpl.modifier then
        return drop_bad("host_buff", "not a modifier template", from_pid)
      end
      local store = tap.store()
      if store then
        tap.hold_tower_buff(b, store)
      else
        M._tap_stats.store_gap = M._tap_stats.store_gap + 1
      end
      return
    end
    if lockstep and lockstep.store and lockstep.simulation then
      pcall(function()
        local store = lockstep.store
        -- Find the hero by hero_template
        local target = util.find_hero_by_template(store, cmd_data.hero_template)
        if target then
          local E = package.loaded["entity_db"] or rawget(_G, "E")
          local tpl = E and type(E.entities) == "table" and E.entities[template]
          if type(tpl) ~= "table" or not tpl.modifier then
            return drop_bad("host_buff", "not a modifier template", from_pid)
          end
          if E then
            local mod_entity = M.ready_modifier(E, template, tpl, target)   -- S443c2-2
            -- A heal zeroed as on a soldier (:2009-2013): the hero's HP is the
            -- host's (host_state h), so its own 25 would land twice (TASK-579).
            local hps = mod_entity and M.SOLDIER_HEALS[template] and mod_entity.hps
            if type(hps) == "table" then
              hps.heal_min, hps.heal_max = 0, 0
              hps.heal_inc, hps.heal_min_inc, hps.heal_max_inc = nil, nil, nil
            end
            if mod_entity and M.SOLDIER_HEALS[template] then target._mp_heal_note = template end
            if mod_entity and mod_entity.modifier then
              mod_entity.modifier.target_id = target.id
              mod_entity.modifier.source_id = cmd_data.source_id
              mod_entity._mp_filtered = true  -- Skip insert_entity hook
              -- Insert runs under host_authority's pcall with rollback (H-3).
              mod_entity._mp_approved = true
              -- The host's dust, kept by pointer for its end (TASK-357 item 2).
              if template == M.HERO_DUST_MODIFIER then
                cancellable_insert(mod_entity)
                target._mp_host_dust = mod_entity
              end
              local host_auth = require("mod.net.host_authority")
              if host_auth and type(host_auth.queue_host_entity) == "function" then
                -- none while the insert hook is off (S053-4, TASK-329)
                host_auth.queue_host_entity(lockstep.simulation, mod_entity)
              elseif host_auth and host_auth._original_queue_insert then
                host_auth._original_queue_insert(lockstep.simulation, mod_entity)
              else
                lockstep.simulation:queue_insert_entity(mod_entity)
              end
              -- info for the first HERO_BUFF_INFO_MAX per level, then debug
              -- (N-357-1: one line per packet otherwise).
              M._hero_buff_applied = M._hero_buff_applied + 1
              if M._hero_buff_applied <= M.HERO_BUFF_INFO_MAX then
                log.info("Applied host buff: %s on hero=%s (#%d)", cmd_data.template,
                  tostring(cmd_data.hero_template), M._hero_buff_applied)
              else
                log.debug("Applied host buff: %s on hero=%s (#%d)", cmd_data.template,
                  tostring(cmd_data.hero_template), M._hero_buff_applied)
              end
            end
          end
        end
      end)
    end
    return
  end

  -- Fast path: host aura applied (visual aura entity like Denas buff circle)
  if cmd_type == "host_aura" then
    -- Only the auras the game aims at a hero (TASK-046 item 5a).
    if not HERO_AURAS[cmd_data.template] then
      return drop_bad("host_aura", "template", from_pid)
    end
    if not is_name(cmd_data.hero_template) then
      return drop_bad("host_aura", "hero_template", from_pid)
    end
    if cmd_data.source_id ~= nil and not whole_in(cmd_data.source_id, 1, MAX_ENTITY_ID) then
      return drop_bad("host_aura", "source_id", from_pid)
    end
    if lockstep and lockstep.store and lockstep.simulation then
      pcall(function()
        local store = lockstep.store
        local hero = util.find_hero_by_template(store, cmd_data.hero_template)
        if hero then
          local E = package.loaded["entity_db"] or rawget(_G, "E")
          if E then
            local aura = E:create_entity(cmd_data.template)
            if aura and aura.aura then
              aura.aura.target_id = hero.id
              aura.aura.source_id = cmd_data.source_id
              aura._mp_filtered = true
              -- Insert runs under host_authority's pcall with rollback (H-3).
              aura._mp_approved = true
              local host_auth = require("mod.net.host_authority")
              if host_auth and type(host_auth.queue_host_entity) == "function" then
                -- none while the insert hook is off (S053-4, TASK-329)
                host_auth.queue_host_entity(lockstep.simulation, aura)
              elseif host_auth and host_auth._original_queue_insert then
                host_auth._original_queue_insert(lockstep.simulation, aura)
              else
                lockstep.simulation:queue_insert_entity(aura)
              end
              log.info("Applied host aura: %s on hero=%s",
                cmd_data.template, tostring(cmd_data.hero_template))
            end
          end
        end
      end)
    end
    return
  end

  -- Fast path: multiplayer victory from the host. Checked, then nothing is
  -- saved (TASK-145): the joiner's own level end goes to its session record
  -- (save_sync), and no field of this packet reaches a save.
  if cmd_type == "mp_victory" then
    if not whole_in(cmd_data.level_idx, 1, last_level()) then
      return drop_bad("mp_victory", "level_idx", from_pid)
    end
    if cmd_data.stars ~= nil and not whole_in(cmd_data.stars, 0, MAX_STARS) then
      return drop_bad("mp_victory", "stars", from_pid)
    end
    if cmd_data.level_mode ~= nil and not whole_in(cmd_data.level_mode, 1, MAX_VICTORY_MODE) then
      return drop_bad("mp_victory", "level_mode", from_pid)
    end
    log.debug("mp_victory level %d from P%s: not saved", cmd_data.level_idx, tostring(from_pid))
    return
  end

  -- Fast path: host authority corrections (entity kill, hp, gold, lives)
  if cmd_type == "host_corrections" then
    if cmd_data.events then
      local kills, hps, golds, others = 0, 0, 0, 0
      for _, ev in ipairs(cmd_data.events) do
        if ev.type == "kill" then kills = kills + 1
        elseif ev.type == "hp" then hps = hps + 1
        elseif ev.type == "gold" then golds = golds + 1
        else others = others + 1 end
      end
      log.debug("[DIAG:HOST_CORRECTIONS] %d events: kills=%d hp=%d gold=%d other=%d",
        #cmd_data.events, kills, hps, golds, others)
      -- The level's count (TASK-593); a restart writes the last run's line first.
      local cs = lockstep and lockstep.store
      local hc = M._hc_stats
      if hc.restarts ~= (type(cs) == "table" and cs.restart_count) then
        pcall(M.host_corrections_total, "restart")
        hc = M.new_host_corrections_stats(cs)
        M._hc_stats = hc
      end
      hc.packets, hc.events = hc.packets + 1, hc.events + #cmd_data.events
      hc.kills, hc.hp, hc.gold = hc.kills + kills, hc.hp + hps, hc.gold + golds
      hc.other = hc.other + others

      local host_auth
      pcall(function() host_auth = require("mod.net.host_authority") end)
      if host_auth then
        local store = lockstep and lockstep.store
        if store then
          host_auth.apply_corrections(cmd_data.events, store)
        end
      end
    end
    return
  end

  -- Fast path: hero_path (tick-synced — host computed waypoints, all clients execute together)
  if cmd_type == "hero_path" then
    local store = lockstep and lockstep.store
    if store and store.entities and cmd_data.hero_template then
      -- The name is checked before the lookup and the applied line (L587-1).
      local bad = M.hero_path_bad(cmd_data)
        or not is_name(cmd_data.hero_template) and "hero" or nil
      if bad then
        local key = "hero_path:" .. bad
        local n = (M._bad_counts[key] or 0) + 1
        M._bad_counts[key] = n
        if n <= BAD_LOG_FIRST or n % BAD_LOG_EVERY == 0 then
          log.info("DROPPED hero_path for %s: bad %s (#%d)",
            is_name(cmd_data.hero_template) and cmd_data.hero_template or "?", bad, n)
        end
        return
      end
      local found_hero = util.find_hero_by_template(store, cmd_data.hero_template)
      if found_hero and found_hero.nav_rally then
        -- Set host-computed waypoints
        local pts = {}   -- this walk's points, for follow_host_rally (TASK-581)
        if found_hero.nav_grid and cmd_data.waypoints then
          local wp = {}
          for _, p in ipairs(cmd_data.waypoints) do
            table.insert(wp, {x = p.x, y = p.y})
            pts[#pts + 1] = {x = p.x, y = p.y}
          end
          found_hero.nav_grid.waypoints = wp
        end
        -- Trigger rally — all clients start walking at the same tick
        found_hero.nav_rally.new = true
        found_hero.nav_rally.pos = {x = cmd_data.wx, y = cmd_data.wy}
        found_hero.nav_rally.center = {x = cmd_data.wx, y = cmd_data.wy}
        -- The client tick of this move: older host rallies are not followed
        -- (follow_host_rally, TASK-073)
        found_hero._mp_path_tick = store.tick
        found_hero._mp_path_walk = { pos = found_hero.nav_rally.pos, pts = pts }
        log_cap.note("Hero %s path applied (%d waypoints) [tick-synced]",
          cmd_data.hero_template, cmd_data.waypoints and #cmd_data.waypoints or 0)
        rawset(_G, "_mp_last_ping", "HERO MOVE by P" .. pid_text(cmd_data.from_pid))
        rawset(_G, "_mp_last_ping_frame", rawget(_G, "_mp_frame") or 0)
      end
    end
    return
  end

  -- TASK-426 (fuse.md 4c H6): a peer refused the host's start.
  if cmd_type == "start_refused" then
    local ok, err = pcall(M.receive_start_refused, cmd_data, from_pid)
    if not ok then
      capped_error("start_refused", "start_refused from P%s failed: %s", pid_text(from_pid),
        (tostring(err):sub(1, 160):gsub("%c", " ")))
    end
    return
  end

  -- Fast path: level_loaded (synced start — peer confirms they loaded)
  if cmd_type == "level_loaded" then
    pcall(function()
      local main_hook = require("mod.main_hook")
      if main_hook then
        -- Validate round_id to reject stale level_loaded from previous levels
        local expected_round = main_hook._sync_start_round_id or 0
        local received_round = cmd_data.round_id
        if type(received_round) ~= "number" or received_round ~= expected_round then
          log_cap.note("REJECTED stale level_loaded from P%s: round_id=%s expected=%d",
            pid_text(from_pid), pid_text(received_round), expected_round)
          return
        end
        -- from_pid is the transport's sender pid (transport/loopback
        -- receive_all overwrite packet.from_pid). Only a connected peer
        -- other than us counts.
        local ready = main_hook._sync_start_ready_pids
        local replied = main_hook._sync_start_replied_pids
        local connected = lockstep and lockstep.connected_players
        if type(from_pid) ~= "number" or from_pid == 0 or not connected
            or not connected[from_pid] or from_pid == lockstep.local_player_id then
          log_cap.note("REJECTED level_loaded from P%s: not a connected peer (round_id=%d)",
            tostring(from_pid), received_round)
          return
        end
        if not ready or not replied then
          log_cap.note("REJECTED level_loaded from P%d: no sync start armed (round_id=%d)",
            from_pid, received_round)
          return
        end
        -- Readiness and the reply are per pid; main_hook makes new tables
        -- when it arms a round, so this is per round.
        if not ready[from_pid] then
          ready[from_pid] = true
          log.info("Peer P%d confirmed level loaded (tick=%s, round_id=%d)",
            from_pid, pid_text(cmd_data.tick), received_round)
        end

        -- Send our own level_loaded back so this peer knows we're ready too
        -- (our original may have reached it before its round was armed, and
        -- it rejected it as stale). At most one reply per peer per round:
        -- the reply is itself a level_loaded, so replying every time
        -- ping-pongs for the whole level.
        if main_hook._sync_start_local_ready and not replied[from_pid] and lockstep then
          replied[from_pid] = true
          lockstep.send_game_command("level_loaded", {
            tick = main_hook.store and main_hook.store.tick or 0,
            round_id = expected_round,
          }, true)
          log.info("Re-sent level_loaded back to P%d (they may have missed ours)", from_pid)
        end
      end
    end)
    return
  end

  -- Fast path: session_state (the host's upgrades). lockstep keeps them in
  -- memory for its upgrades.set_levels hook (TASK-147); no slot or map table
  -- gets them. This line is debug always: lockstep logs at info when the
  -- kept values change (S147-1, S146-2).
  if cmd_type == "session_state" then
    if lockstep and cmd_data.upgrades then
      lockstep._session_upgrades = cmd_data.upgrades
      lockstep.apply_session_upgrades(cmd_data.upgrades)
      log.debug("Received session state from host")
      rawset(_G, "_mp_last_ping", "Host upgrades synced!")
      rawset(_G, "_mp_last_ping_frame", rawget(_G, "_mp_frame") or 0)
    end
    return
  end

  -- Find game_gui and store
  local game_gui, store = util.find_game_gui()

  -- Commands that work without game_gui (map screen commands)
  local no_gui_needed = {
    start_battle = true,
    quit_level = true,
    start_countdown = true,
  }

  if not game_gui and not no_gui_needed[cmd_type] then
    local frame = rawget(_G, "_mp_frame") or 0
    if frame % 60 == 0 then
      log.info("game_gui not found for cmd=%s (on map screen?)", cmd_type)
    end
    return
  end

  -- Dispatch to handler
  local handler = M._handlers[cmd_type]
  if handler then
    handler(cmd_data, from_pid, game_gui, store)
  else
    log.info("Unknown command type: %s", cmd_type)
  end
end

--------------------------------------------------------------------------------
-- Command Handlers
--------------------------------------------------------------------------------

M._handlers = {}

-- The store of the level running now (the director's active item is the
-- game module, all/director.lua:465), or nil on the map or loading.
local function running_level_store()
  local director = game_director()
  local ai = director and director.active_item
  if type(ai) == "table" and ai.item_name == "game" and type(ai.store) == "table" then
    return ai.store
  end
  return nil
end

-- The player is the sender (from_pid), never the body's player_id, so a peer
-- can only set its own hero; the template must be a KR1 hero (it reaches
-- hero_spawn's load_atlas path) (TASK-046 items 2 and 5a).
function M._exec_hero_select(cmd_data, from_pid)
  local local_pid = lockstep and lockstep.local_player_id or 1
  if not is_pid(from_pid) or from_pid == local_pid then
    return drop_bad("hero_select", "sender", from_pid)
  end
  local player_id = from_pid
  -- TASK-387c (fuse.md 4c H3): a home pick sent ahead, kept for the host's
  -- start (mod/coop/hero_picks.lua), checked against the session's campaigns,
  -- not this map's; it never reaches player_heroes from here.
  if cmd_data.pick ~= nil then
    local why = require("mod.coop.hero_picks").receive(cmd_data, player_id)
    if why then return drop_bad("hero_select", why, from_pid) end
    return
  end
  local hero_template = cmd_data.hero_template
  -- A deselect in the hero room sends "" (game_hooks.lua:580-583): an
  -- honest packet that has always been a no-op here. TASK-387c r3
  -- (WARDEN-295 1): it ends that player's current pick (4c H1).
  if hero_template == "" then
    require("mod.coop.hero_picks").clear_current(player_id)
    return
  end
  -- TASK-360b (SENTINEL-167 N-2): a ported hero only when this side's loader
  -- has its set (hero_picks.ported_ok reads xgame_heroes.hero_list, which
  -- lists only loader.set_list's sets). is_known_hero stays KR1's list:
  -- hero_buff_rule reads a ported pick as a cross-game hero.
  local ported = not is_known_hero(hero_template)
  -- W12: a KR1 hero picked on KR1's hero page while kr2/kr3 runs (map only; in
  -- a level the "in level" rule below still binds the peer). Exact list check;
  -- the start's resolve (fieldable) never fields it in kr2/kr3.
  if ported and require("mod.coop.hero_picks").kr1_hero(hero_template)
      and not running_level_store() then
    ported = false
  end
  if ported and not require("mod.coop.hero_picks").ported_ok(hero_template) then
    return drop_bad("hero_select", "hero_template", from_pid)
  end
  -- While this side runs a level a peer keeps its hero (S268-1): a change
  -- would take another player's hero, and with it their ultimate.
  if running_level_store() and hero.get_player_hero(player_id) ~= hero_template then
    return drop_bad("hero_select", "in level", from_pid)
  end
  if not hero_status_ok(cmd_data.hero_xp, cmd_data.hero_skills) then
    return drop_bad("hero_select", "hero status", from_pid)
  end
  do
    -- If peer picked the same hero as local player, clear local selection
    if player_id ~= local_pid then
      local local_hero = hero.get_player_hero(local_pid)
      -- TASK-455: only the host's pick takes this side's hero (pid 1,
      -- lockstep.lua HOST_PID). The host keeps its own pick, a client keeps
      -- its pick against another client's: at the start hero_picks.resolve
      -- (H5) keeps the earlier claim and moves the later one to a free hero.
      local host_took = lockstep ~= nil and not lockstep.is_host and player_id == 1
      if local_hero and local_hero == hero_template and not host_took then
        log_cap.note("P%d picked %s too: kept here, the start moves the later pick",
          player_id, hero_template)
      elseif local_hero and local_hero == hero_template then
        hero.set_player_hero(local_pid, nil)
        -- TASK-387c r3: the hero room drops it below: no current pick here.
        require("mod.coop.hero_picks").on_local_deselect()
        -- Update the game's hero room selection
        pcall(function()
          local screen_map = require("mod.util").find_screen_map()
          -- TASK-360f (S360de-1): only when the room hero (the save's
          -- heroes.selected) is the hero taken. A ported pick (a hero room
          -- page, ui/hero_pages) is never in KR1's save: player_heroes and
          -- the lobby refresh clear it.
          local heroes = screen_map and screen_map.user_data and screen_map.user_data.heroes
          if not (type(heroes) == "table" and heroes.selected == hero_template) then
            log.info("Room hero %s kept: P%d took %s, not saved here",
              tostring(type(heroes) == "table" and heroes.selected or "none"),
              player_id, hero_template)
            return
          end
          if screen_map.hero_room and screen_map.hero_room.deselect_hero then
            local orig = screen_map.hero_room._mp_original_deselect_hero
                or screen_map.hero_room.deselect_hero
            orig(screen_map.hero_room, local_hero)
          end
          heroes.selected = nil
        end)
        rawset(_G, "_mp_last_ping", "P" .. player_id .. " took your hero! Pick another.")
        rawset(_G, "_mp_last_ping_frame", rawget(_G, "_mp_frame") or 0)
        log.info("Peer P%d took %s — cleared local selection", player_id, hero_template)
      end
    end
    hero.set_player_hero(player_id, hero_template,
      not log_cap.admit(from_pid))
    -- TASK-387c (4c H1): the peer's current pick, in confirm order (H5).
    require("mod.coop.hero_picks").note_current(player_id, hero_template)
    -- Store hero status (XP, skills) for later application during spawn
    if cmd_data.hero_xp or cmd_data.hero_skills then
      -- TASK-360b: a ported pick comes from KR1's map, whose save holds no
      -- home record (xp 0 there); it never replaces the record this player's
      -- same hero already has (a pick on its home map, design L2).
      -- TASK-488: unless the body says it is that record (hero_rec, exactly
      -- true: a pick or buy on the hero's own room page, lockstep
      -- _hero_select_body). Anything else keeps the rule above.
      local statuses = lockstep and lockstep._peer_hero_statuses
      local had = statuses and statuses[player_id]
      if ported and type(had) == "table" and had.hero == hero_template
          and cmd_data.hero_rec ~= true then
        log.debug("P%d keeps %s's record (xp=%d)", player_id, hero_template, had.xp or 0)
      elseif statuses then
        statuses[player_id] = {
          xp = cmd_data.hero_xp or 0,
          skills = cmd_data.hero_skills or {},
          hero = hero_template,
        }
      end
      log_cap.note("Player %d selected hero: %s (xp=%d)", player_id, hero_template,
        cmd_data.hero_xp or 0)
    else
      log_cap.note("Player %d selected hero: %s", player_id, hero_template)
    end
    rawset(_G, "_mp_last_ping", "P" .. player_id .. " picked " .. hero_template)
    rawset(_G, "_mp_last_ping_frame", rawget(_G, "_mp_frame") or 0)
    pcall(function()
      local lobby = require("mod.ui.lobby")
      if lobby.refresh_connected then lobby.refresh_connected() end
    end)
  end
end

-- Wave group number for a log line: the number when whole in
-- 1..MAX_WAVE_GROUP_TEXT, else "?".
local function wave_group_text(v)
  if whole_in(v, 1, MAX_WAVE_GROUP_TEXT) then return string.format("%d", v) end
  return "?"
end

-- Drop / hold lines for wave calls: the first few of a kind per level, then
-- at 100, 1000 ... (security S124-1). `kind` is a literal from this file.
local function wave_call_log(kind, fmt, ...)
  local n = (M._wave_log_n[kind] or 0) + 1
  M._wave_log_n[kind] = n
  if refusal_logged_at(n) then log.info("%s (#%d)", string.format(fmt, ...), n) end
end

-- The first group this side has not offered yet. Groups go out in order:
-- group i is offered at all/systems.lua:364 (group_idx = i, :363), goes out
-- at :388-389 (offer cleared, wave_group_number = i), and i + 1 is offered
-- only after group i has spawned (:461-467). wave_group_number starts at 0
-- (:340, also on game:restart, which re-inits the systems).
local function first_unoffered_group(store)
  local offered = store.next_wave_group_ready
  if type(offered) == "table" then
    return is_whole(offered.group_idx) and offered.group_idx + 1 or nil
  end
  local sent = store.wave_group_number
  return is_whole(sent) and sent + 1 or nil
end

-- What a wave call does on this side (TASK-124): "take", "hold" or "drop".
-- The wave thread reads store.send_next_wave only while a group is offered
-- (all/systems.lua:375, :381) and clears it when the group goes out (:429).
-- A flag set at any other time stays set: intercept_wave_trigger re-sent it
-- every 30 frames and it fired the next group early. So a call is taken
-- only while a group is offered and, when it names one (cmd_data.group, the
-- group the caller saw), only for that group. A named group this side has
-- not offered yet because its schedule runs behind the caller's is held
-- (see M._held_wave). `group` comes from the peer: it is only compared for
-- equality and logged through wave_group_text, never used as a key or number.
local function wave_call_action(cmd_data, from_pid, store)
  local group = cmd_data.group
  local offered = store.next_wave_group_ready
  if type(offered) == "table" and (group == nil or group == offered.group_idx) then
    return "take"
  end
  if group ~= nil and group == first_unoffered_group(store) then return "hold" end
  if type(offered) == "table" then
    wave_call_log("drop", "call_wave for group %s from P%s dropped: group %s offered",
      wave_group_text(group), pid_text(from_pid), wave_group_text(offered.group_idx))
  else
    wave_call_log("drop", "call_wave for group %s from P%s dropped: no group offered",
      wave_group_text(group), pid_text(from_pid))
  end
  return "drop"
end

-- Set the flag the wave thread reads, with the guard that keeps
-- intercept_wave_trigger from taking it for a new local click.
local function arm_wave_call(store, what)
  local frame = rawget(_G, "_mp_frame") or 0
  rawset(_G, "_mp_wave_exec_until", frame + WAVE_CALL_GUARD_FRAMES)
  store.send_next_wave = true
  log.info("Wave called! (%sguard until frame %d)", what, frame + WAVE_CALL_GUARD_FRAMES)
end

-- A held call: { store, group, tick, restarts }. Only the first group this
-- side has not offered yet is ever held, and that is one group, so one
-- record per side is enough; a later call for it replaces the record. It
-- fires only when this side offers exactly that group (a group a player
-- called), and is cleared when the store changes (level change), on
-- game:restart (keeps the store, bumps restart_count, ticks start over:
-- all/game.lua:185-190), when the group went out without it (the interval
-- timer), or at level entry (M.init). Run every frame from
-- game_hooks.intercept_wave_trigger, before the game's tick.
function M.apply_held_wave_call(store)
  local h = M._held_wave
  if not h then return end
  local tick = store and store.tick
  local sent = store and store.wave_group_number
  if h.store ~= store or store.restart_count ~= h.restarts
      or not is_finite(tick) or tick < h.tick
      or not is_finite(sent) or sent >= h.group then
    M._held_wave = nil
    log.info("Held call for group %s cleared (level changed or group sent)",
      wave_group_text(h.group))
    return
  end
  local offered = store.next_wave_group_ready
  if type(offered) == "table" and offered.group_idx == h.group then
    M._held_wave = nil
    arm_wave_call(store, "held call for group " .. wave_group_text(h.group) .. ", ")
  end
end

M._handlers["call_wave"] = function(cmd_data, from_pid, game_gui, store)
  if store then
    -- A hold whose group was offered since the last intercept fires first,
    -- so a call for the next group doesn't replace it (review round 2).
    M.apply_held_wave_call(store)
    local action = wave_call_action(cmd_data, from_pid, store)
    if action == "drop" then return end
    if action == "hold" then
      local tick = is_finite(store.tick) and store.tick or 0
      M._held_wave = { store = store, group = first_unoffered_group(store), tick = tick,
        restarts = store.restart_count }
      wave_call_log("hold", "call_wave for group %s from P%s held until offered",
        wave_group_text(M._held_wave.group), pid_text(from_pid))
      return
    end
    arm_wave_call(store, "")
    rawset(_G, "_mp_last_ping", "WAVE CALLED by P" .. pid_text(from_pid))
    rawset(_G, "_mp_last_ping_frame", rawget(_G, "_mp_frame") or 0)
  else
    log_cap.note("Cannot call wave - store not found")
    for name, mod in pairs(package.loaded) do
      if type(mod) == "table" and mod.game and mod.game.store then
        if wave_call_action(cmd_data, from_pid, mod.game.store) == "take" then
          mod.game.store.send_next_wave = true
          log_cap.note("Wave called via module: %s", name)
        end
        return
      end
    end
  end
end

M._handlers["pause"] = function(cmd_data, from_pid, game_gui, store)
  if pause_sync then
    pause_sync.handle_pause(from_pid, game_gui, store)
  end
end

M._handlers["mp_pause"] = M._handlers["pause"]

M._handlers["resume"] = function(cmd_data, from_pid, game_gui, store)
  if pause_sync then
    pause_sync.handle_resume_legacy(from_pid)
  end
end

M._handlers["start_countdown"] = function(cmd_data, from_pid, game_gui, store)
  if pause_sync then
    pause_sync.handle_start_countdown(cmd_data.duration or 3, game_gui, store)
  end
end

-- build_tower's whole check, on this side's live plot. Only what the tower
-- menus can ask for may reach tower.upgrade_to: the game's tower system reads
-- the new template and, for a build animation, its build_name template with
-- no check (all/systems.lua:700-728) (TASK-046 item 2, security T46-2).
--   1. The name is one of the running game's menu towers (TASK-223,
--      game_profile.menu_towers: every tw_upgrade / tw_unblock action_arg of
--      its own tower_menus_data, the only actions game_hooks.lua:261 sends as
--      build_tower). KR1 keeps its fixed 22 names; Frontiers and Origins read
--      theirs from the loaded menu data, and refuse every build until then.
--   2. The build menu of the tower on the plot now offers it, or the menu of
--      the tower the plot is about to become (game_profile.plot_offers:
--      tower_menus_data[type][level], the menu the game shows there; the
--      pending tower keeps a late client's same-frame chain in step with the
--      host, round 3). A pair no menu offers can throw in the tower
--      system's soldier copy on both sides (all/systems.lua:751-776; KRO
--      baby ashbite, KRF mecha), or build a level-only tower anywhere or skip
--      tiers (security S223-1, S223-3).
-- Returns the plot entity, or nil and the refusal:
-- "tower_type", "no_plot" or "plot_menu". Lockstep's gate may call it
-- before queueing, as it does buy_attack_check.
function M.build_tower_check(store, cmd_data)
  local tower_type = type(cmd_data) == "table" and cmd_data.tower_type or nil
  if type(tower_type) ~= "string" or not profile.menu_towers()[tower_type] then
    return nil, "tower_type"
  end
  local entity = util.find_tower_by_holder(store, cmd_data.holder_id)
  if not entity then return nil, "no_plot" end
  if not profile.plot_offers(entity, tower_type) then
    return nil, "plot_menu"
  end
  return entity
end

-- Per live plot entity: the part of its pending same-frame chain's price
-- charged ahead of the swap (TASK-226; game_profile.build_charge's held).
-- Weak keys: an entry goes with the entity, which the swap removes.
M._chain_held = setmetatable({}, { __mode = "k" })

-- The price the build_tower handler would charge for tower_type on the live
-- plot e, in all (TASK-226, for lockstep's gold gate): one menu step's price,
-- also on a construction site and for a chained tier (security S223-5). Never
-- below 0 (a refund is not counted, as the gate counts no sell). nil when
-- neither menu offers it or a price can't be read. Pure: writes nothing.
function M.build_tower_price(e, tower_type)
  local cost = profile.build_charge(e, tower_type, M._chain_held[e] or 0)
  if type(cost) ~= "number" then return nil end
  return math.max(cost, 0)
end

-- Charges now what the swap will not take of a same-frame chain or a step
-- on a construction site (TASK-226), into the shared gold and tower.spent
-- (the swap adds the plot's spent to the new tower's, all/systems.lua:737-
-- 738, so a sell refunds it). Runs the same on both sides; host_state sets
-- the client's gold to the host's anyway.
local function charge_chain(entity, tower_type, holder_id, store)
  local held = M._chain_held[entity] or 0
  local _, after = profile.build_charge(entity, tower_type, held)
  if type(after) ~= "number" or after == held then return end
  local d = after - held
  store.player_gold = (tonumber(store.player_gold) or 0) - d
  entity.tower.spent = (tonumber(entity.tower.spent) or 0) + d
  M._chain_held[entity] = after ~= 0 and after or nil
  log_cap.note("Tower chain on holder %s: %s charged %d ahead of the swap (%d held)",
    holder_text(holder_id), tower_type, d, after)
end

M._handlers["build_tower"] = function(cmd_data, from_pid, game_gui, store)
  local holder_id = cmd_data.holder_id
  local tower_type = cmd_data.tower_type
  local entity, why = M.build_tower_check(store, cmd_data)
  if why == "no_plot" then
    log_cap.note("Tower holder not found: %s", holder_text(holder_id))
    return
  end
  if not entity then return drop_bad("build_tower", why, from_pid) end

  -- TASK-644: the issuer, at the price the gold gate counts (read before
  -- charge_chain moves the held part). G-3: booked to the plot too, so a sell
  -- refunds the payers; a plot with no spent and no pending build is empty
  -- again (a destroyed tower leaves a fresh holder), so its old record goes.
  if (tonumber(entity.tower.spent) or 0) == 0 and entity.tower.upgrade_to == nil then
    gold.plot_reset(holder_id)
  end
  gold.record_plot(from_pid, M.build_tower_price(entity, tower_type), holder_id)
  gold.record_spend(from_pid, M.build_tower_price(entity, tower_type), "tower:" .. tower_type)
  charge_chain(entity, tower_type, holder_id, store)
  entity.tower.upgrade_to = tower_type
  -- A construction site's script sets upgrade_to = build_name the tick its
  -- build ends (all/scripts.lua:1503), in main_script, before tower_upgrade
  -- swaps (all/game.lua:47-55): it would undo a paid step. It sets this one.
  if entity.tower.type == "build_animation" then entity.build_name = tower_type end
  log_cap.note("Tower build queued: %s on holder %s", tower_type, holder_text(holder_id))
  rawset(_G, "_mp_last_ping", "BUILD " .. tower_type .. " by P" .. pid_text(from_pid))
  rawset(_G, "_mp_last_ping_frame", rawget(_G, "_mp_frame") or 0)
end

M._handlers["sell_tower"] = function(cmd_data, from_pid, game_gui, store)
  local holder_id = cmd_data.holder_id
  if store and store.entities then
    local entity = util.find_tower_by_holder(store, holder_id)
    if entity then
      -- TASK-713: the refund is booked once per sell (G-3: to the plot's payers).
      if not entity.tower.sell then pcall(gold.record_sell, from_pid, entity, store) end
      entity.tower.sell = true
      log_cap.note("Tower sell queued: holder %s", holder_text(holder_id))
      rawset(_G, "_mp_last_ping", "SELL tower by P" .. pid_text(from_pid))
      rawset(_G, "_mp_last_ping_frame", rawget(_G, "_mp_frame") or 0)
    else
      log_cap.note("Tower holder not found for sell: %s", holder_text(holder_id))
    end
  end
end

-- give_gold (TASK-713): a gift from one wallet to another (mod/coop/gold.lua).
-- A request runs on the host only, with the transport's sender as the giver:
-- the host clamps the amount to the giver's wallet (gold.give_result) and
-- queues the confirmed gift, which every side runs at one boundary, moving
-- exactly the host's amount. A client ignores requests: its wallets can
-- trail the host's, so its own clamp could differ. lockstep relays a
-- client's request once give_gold is one of its HOST_AUTHORITY_COMPLEX types.
M._handlers["give_gold"] = function(cmd_data, from_pid, game_gui, store)
  if cmd_data._confirmed == true then
    if not gold.donate(cmd_data.from_pid, cmd_data.to_pid, cmd_data.amount) then
      return drop_bad("give_gold", "gift", from_pid)
    end
    return
  end
  if not (lockstep and lockstep.is_host) then return end
  if not is_pid(from_pid) then return drop_bad("give_gold", "sender", from_pid) end
  local gift, why = gold.give_result(from_pid, cmd_data.to_pid, cmd_data.amount, store)
  if not gift then
    log_cap.note("give_gold from P%s refused: %s", pid_text(from_pid), tostring(why))
    pcall(gold.refused, from_pid, cmd_data.to_pid)
    return
  end
  lockstep.send_game_command("give_gold", gift)
end

-- TASK-716 (SH-R1..R11): shop items, wired like give_gold. mod/net/shop_item
-- owns every check; lockstep has rebuilt a request with shop_item.clean
-- before it gets here. Loaded at call time (no top-level local: this file
-- is at the 200-local limit); a missing module or a throw refuses (fail
-- closed) with one capped line.
function M._shop_call(fn_name, ...)
  local ok, res = pcall(function(...)
    return require("mod.net.shop_item")[fn_name](...)
  end, ...)
  if not ok then
    log_cap.note("[ITEM] shop_item.%s failed: %s", fn_name,
      (tostring(res):sub(1, 160):gsub("%c", " ")))
    return nil
  end
  return res
end

-- A confirmed use (or a refusal) runs on every side; shop_item takes it
-- only from the host. A request runs on the host only.
M._handlers["use_shop_item"] = function(cmd_data, from_pid, game_gui, store)
  if cmd_data._confirmed == true then
    M._shop_call("handle_confirmed", cmd_data, from_pid, store, lockstep)
    return
  end
  if not (lockstep and lockstep.is_host) then return end
  if not is_pid(from_pid) then return drop_bad("use_shop_item", "sender", from_pid) end
  M._shop_call("handle_request", cmd_data, from_pid, store, lockstep)
end

-- Host only: a bag declaration into the ledger (lockstep takes them before
-- execute today; first one per seat wins, so a second path cannot refill).
M._handlers["shop_bag_decl"] = function(cmd_data, from_pid, game_gui, store)
  if not (lockstep and lockstep.is_host) then return end
  M._shop_call("handle_bag_decl", cmd_data, from_pid, store)
end

-- From the host only (SH-R11): this player's gems for the level, once per store.
M._handlers["shop_gem_award"] = function(cmd_data, from_pid, game_gui, store)
  if from_pid ~= log_cap.HOST_PID then return drop_bad("shop_gem_award", "sender", from_pid) end
  M._shop_call("handle_gem_award", cmd_data, from_pid, store)
end

-- From the host only: one owner's Midas gold, credited at the boundary.
M._handlers["shop_midas_pay"] = function(cmd_data, from_pid, game_gui, store)
  if from_pid ~= log_cap.HOST_PID then return drop_bad("shop_midas_pay", "sender", from_pid) end
  M._shop_call("handle_midas_pay", cmd_data, from_pid, store, lockstep)
end

-- move_hero: immediate request from any client → host processes → queues hero_path
M._handlers["move_hero"] = function(cmd_data, from_pid, game_gui, store)
  local is_host = lockstep and lockstep.is_host

  -- Only the host processes move requests
  if not is_host then
    log_cap.note("move_hero request from P%d (client ignoring, waiting for hero_path)",
      from_pid)
    return
  end

  local hero_template = cmd_data.hero_template
  local wx = cmd_data.wx
  local wy = cmd_data.wy

  -- Checked against the sender (TASK-056 item 2, T46-5): a hero name, a
  -- point on or near the map (the bound the client keeps for host rallies),
  -- and not a hero another player picked (game_hooks' NOT YOUR HERO rule:
  -- a hero no player picked stays open, as in the click hook).
  if not is_name(hero_template) then return drop_bad("move_hero", "hero", from_pid) end
  if not (finite_in(wx, -RALLY_MARGIN, MAP_W + RALLY_MARGIN)
      and finite_in(wy, -RALLY_MARGIN, MAP_H + RALLY_MARGIN)) then
    return drop_bad("move_hero", "point", from_pid)
  end
  local max = tonumber(lockstep.MAX_PLAYERS) or MAX_PLAYER_ID
  for pid = 1, max do
    if hero.get_player_hero(pid) == hero_template then
      if pid ~= from_pid then return drop_bad("move_hero", "hero owner", from_pid) end
      break
    end
  end

  if not (store and store.entities) then return end

  local found_hero = util.find_hero_by_template(store, hero_template)
  if not found_hero or not found_hero.nav_rally then
    log_cap.note("Hero not found by template: %s", tostring(hero_template))
    return
  end

  -- Compute waypoints from host's hero position
  local waypoints = nil
  pcall(function()
    local GR = package.loaded["grid_db"]
    if GR and GR.find_waypoints and found_hero.nav_grid
        and not found_hero.nav_grid.ignore_waypoints then
      waypoints = GR:find_waypoints(
        found_hero.pos,
        found_hero.nav_rally.pos,
        {x = wx, y = wy},
        found_hero.nav_grid.valid_terrains
      )
    end
  end)

  -- Serialize waypoints for network
  local wp_data = {}
  if waypoints then
    for _, wp in ipairs(waypoints) do
      table.insert(wp_data, {x = math.floor(wp.x), y = math.floor(wp.y)})
    end
  end

  -- Queue hero_path as tick-synced → all clients (including host) execute at same tick
  if lockstep and lockstep.send_game_command then
    lockstep.send_game_command("hero_path", {
      hero_template = hero_template,
      wx = wx, wy = wy,
      waypoints = wp_data,
      from_pid = from_pid,
    })
    log_cap.note("Host computed path for %s (%d waypoints), queued hero_path",
      hero_template, #wp_data)
  end
end

-- Powers 1 and 2 are shared: a confirmed cast puts every side's button in
-- cooldown (the client's branch below, the host's through the button's own
-- fire). When the host refuses a sealed request (TASK-299, lockstep's
-- seal_refused_reply), the caster's side ends the optimistic cooldown its
-- click started (powers.lua fire hooks), as ULT.reset_button does for power
-- 3. A cooldown that a confirmed cast started here after that click is kept:
-- PowerButton:set_mode stamps cooldown_view.start_ts (GG:2101), and a click's
-- start is later than the last cast's. Keyed by button, so a restart's new
-- HUD (game_gui:init, GG:499) drops it. A still-sealed button stays disabled
-- through set_mode (net/power_seal.lua's guard).
M._shared_cast = {}   -- slot -> {btn, ts}: this side's last confirmed cast

local function gui_ts(game_gui)
  local g = type(game_gui) == "table" and game_gui.game
  local st = type(g) == "table" and g.store
  local ts = type(st) == "table" and st.ts
  return is_finite(ts) and ts or nil
end

local function shared_cast_mark(slot, game_gui)
  local btn = type(game_gui) == "table" and game_gui["power_" .. slot]
  local ts = gui_ts(game_gui)
  if type(btn) == "table" and ts then M._shared_cast[slot] = { btn = btn, ts = ts } end
end

-- A confirmed refusal (refused exactly true): true, and the caster's own
-- button is put back. Anything else: false, the handler goes on.
local function shared_refused(slot, cmd_data, game_gui)
  if cmd_data.refused ~= true then return false end
  local caster = cmd_data.from_pid
  if not (is_pid(caster) and lockstep ~= nil and caster == lockstep.local_player_id) then
    return true
  end
  drop_bad(slot == 1 and "use_power_1" or "use_power_2", "host refusal", caster)
  local btn = type(game_gui) == "table" and game_gui["power_" .. slot]
  if not (type(btn) == "table" and btn.mode == "cooldown" and type(btn.set_mode) == "function") then
    return true
  end
  local cast = M._shared_cast[slot]
  if cast and cast.btn == btn then
    local cv = btn.cooldown_view
    local start = type(cv) == "table" and cv.start_ts
    if not (is_finite(start) and start > cast.ts) then return true end
  end
  pcall(btn.set_mode, btn, "default")
  return true
end

-- use_power_1: host generates random fireball batches, only host spawns them.
-- Client receives fireballs via combat events (proj type).
M._handlers["use_power_1"] = function(cmd_data, from_pid, game_gui, store)
  local wx = cmd_data.wx
  local wy = cmd_data.wy

  -- Confirmed: only HOST spawns fireballs. Client just does UI.
  -- Fireballs flow to client as combat events (proj) from host.
  if cmd_data._confirmed then
    if shared_refused(1, cmd_data, game_gui) then return end
    -- TASK-337b-1: KRO L17's cage is set free here on every side (each frees
    -- Malik in its next ready window, game_hooks.free_cage).
    local gh = package.loaded["mod.hooks.game_hooks"]
    if type(gh) == "table" and gh.free_cage then pcall(gh.free_cage, store, wx, wy) end
    local batches = cmd_data.batches or {}
    -- TASK-429b: a KR1/KRF thunder cast (the host set power1), with the
    -- stage's thunder level on both sides' logs.
    local power1 = cmd_data.power1 == "thunder" and "thunder" or nil
    local t_level = power1 and require("mod.coop.thunder").session_level()
    log_cap.note("use_power_1 CONFIRMED: center=(%s,%s) batches=%d from P%s (is_host=%s)%s",
        tostring(wx), tostring(wy), #batches, result_pid_text(cmd_data, from_pid),
        tostring(lockstep and lockstep.is_host),
        power1 and (" power1=thunder thunder_level=" .. tostring(t_level)) or "")

    if lockstep and lockstep.is_host then
      -- HOST: spawn fireballs — they get captured as combat events and sent to client
      -- (Origins: the game's own thunder control, host only, TASK-340a)
      if powers then
        powers.call_power1_with_batches(wx, wy, batches, game_gui, power1)
      end
    else
      -- CLIENT: just trigger cooldown UI, fireballs arrive via combat events
      pcall(function()
        if game_gui and game_gui.set_mode then game_gui:set_mode() end
        if game_gui and game_gui.power_1 and game_gui.power_1.set_mode then
          game_gui.power_1:set_mode("cooldown")
        end
        local signal = package.loaded["signal"] or rawget(_G, "signal")
        if signal and signal.emit then signal.emit("power-used", 1) end
      end)
      pcall(require("mod.coop.thunder").log_client_cast, power1)
    end
    shared_cast_mark(1, game_gui)

    rawset(_G, "_mp_last_ping", "METEOR by P" .. result_pid_text(cmd_data, from_pid))
    rawset(_G, "_mp_last_ping_frame", rawget(_G, "_mp_frame") or 0)
    return
  end

  -- Request: only host processes
  if not (lockstep and lockstep.is_host) then return end
  -- S705-1: the host's own lobby pick decides, never the request's power1 (a
  -- modified client can't override the lobby-wide pick). Origins' own power 1
  -- is the thunder already and ignores it.
  local thunder = require("mod.coop.thunder")
  local power1 = thunder.cast_pick() == thunder.PICK_THUNDER
    and not (powers and powers.is_thunder()) and thunder.PICK_THUNDER or nil
  local why
  if power1 then
    local allowed, t_why = thunder.cast_allowed()
    if not allowed then why = t_why end
  end
  if not why then
    why, wx, wy = M.power1_gate(store, from_pid, wx, wy, nil, power1 and thunder.CONTROL)
  end
  if why then
    log.debug("use_power_1 from P%s refused: %s", pid_text(from_pid), why)
    lockstep.send_game_command("use_power_1",
      { from_pid = from_pid, refused = true, _confirmed = true })
    return
  end

  -- Host generates random fireball batches (none for Origins' thunder,
  -- which the host's own script places: powers.spawn_power1_thunder)
  local seed = (os.time() % 100000) * 1000 + math.random(1, 999)
  local batches = powers and not power1 and not powers.is_thunder()
    and powers.generate_fireball_batches(wx, wy, seed) or {}
  log_cap.note("Host generated %d fireball batches for power_1 (seed=%d)", #batches, seed)

  -- Queue confirmed command for tick-sync
  lockstep.send_game_command("use_power_1", {
    wx = wx, wy = wy,
    batches = batches,
    from_pid = from_pid,
    power1 = power1,
    _confirmed = true,
  })
end

-- use_power_2: host generates random soldier type, only host spawns reinforcements.
-- Client receives reinforcement entities via host_spawns pipeline.
M._handlers["use_power_2"] = function(cmd_data, from_pid, game_gui, store)
  local wx = cmd_data.wx
  local wy = cmd_data.wy

  -- Confirmed: only HOST spawns reinforcements. Client just does UI.
  -- Reinforcement entities flow to client via host_spawns with host-assigned IDs.
  if cmd_data._confirmed then
    if shared_refused(2, cmd_data, game_gui) then return end
    -- N349-2: a non-finite point never reaches the game's fire (the host
    -- clamps its own; this guards the cast itself).
    if not (is_finite(wx) and is_finite(wy)) then
      drop_bad("use_power_2", "point", cmd_data.from_pid)
      return
    end
    local soldier_types = cmd_data.soldier_types or {cmd_data.soldier_type or 1}
    log_cap.note("use_power_2 CONFIRMED: pos=(%s,%s) types={%s} from P%s (is_host=%s)",
        tostring(wx), tostring(wy), table.concat(soldier_types, ","),
        result_pid_text(cmd_data, from_pid), tostring(lockstep and lockstep.is_host))

    if lockstep and lockstep.is_host then
      -- HOST: spawn reinforcements — they get captured and sent to client via host_spawns
      if powers then
        powers.call_power2_original(wx, wy, game_gui, soldier_types)
      end
    else
      -- CLIENT: just trigger cooldown UI, reinforcements arrive via host_spawns
      pcall(function()
        if game_gui and game_gui.set_mode then game_gui:set_mode() end
        if game_gui and game_gui.power_2 and game_gui.power_2.set_mode then
          game_gui.power_2:set_mode("cooldown")
        end
        local signal = package.loaded["signal"] or rawget(_G, "signal")
        if signal and signal.emit then signal.emit("power-used", 2) end
      end)
    end
    shared_cast_mark(2, game_gui)

    rawset(_G, "_mp_last_ping", "REINFORCE by P" .. result_pid_text(cmd_data, from_pid))
    rawset(_G, "_mp_last_ping_frame", rawget(_G, "_mp_frame") or 0)
    return
  end

  -- Request: only host processes
  if not (lockstep and lockstep.is_host) then return end
  local why
  why, wx, wy = M.power1_gate(store, from_pid, wx, wy, 2)
  if why then
    log.debug("use_power_2 from P%s refused: %s", pid_text(from_pid), why)
    lockstep.send_game_command("use_power_2",
      { from_pid = from_pid, refused = true, _confirmed = true })
    return
  end

  -- Host generates random soldier types (2 soldiers per reinforcement)
  local soldier_types = {math.random(1, 3), math.random(1, 3)}
  log_cap.note("Host generated soldier_types={%d,%d} for power_2", soldier_types[1],
    soldier_types[2])

  -- Queue confirmed command for tick-sync
  lockstep.send_game_command("use_power_2", {
    wx = wx, wy = wy,
    soldier_types = soldier_types,
    from_pid = from_pid,
    _confirmed = true,
  })
end

-- use_power_3 (KRO hero ultimate, TASK-268): each player casts their own
-- hero's ultimate and keeps their own cooldown. The desktop game takes the
-- hero from HUD portrait 1 (Power3Button:fire, all-desktop/game_gui.lua:
-- 2470-2487), P1's hero on every side, so the host names the caster's hero
-- by template and each side finds its own copy of it.
-- One table: this file's main chunk is near Lua's 200-local limit.
local ULT = {
  -- Ultimates whose can_fire_fn needs a live enemy at the point (KRO
  -- kr3/game_scripts.lua: Regson :4413 and Durax :7091 scan store.entities,
  -- Rag :6367 calls U.find_enemies_in_range, which is nil on a client by
  -- design, target_sync.lua:625-628). Enemies walk on between a client's
  -- click and the host's check, and each script copes with no target
  -- (Regson :4436, Durax :7106, Rag :6388), so the host checks only the
  -- point: false = no check beyond the map bound; a template name = that
  -- template's can_fire_fn (Bruce's :7711 is Rag's node and land test
  -- without the enemy part). A client clicking Rag is checked that way too
  -- (game_hooks, M.ultimate_click_check); Regson's and Durax's own checks
  -- read store.entities and work on a client, so its click keeps them.
  POINT_ONLY = { hero_regson_ultimate = false, hero_durax_ultimate = false,
    hero_rag_ultimate = "hero_bruce_ultimate" },
  -- Map bound for the point (S268-5): the sunray aim's (AIM below; the map
  -- is 1024 x 768 and a 16:9 screen shows 171 more on each side).
  X_MIN = -256, X_MAX = 1280, Y_MIN = -64, Y_MAX = 832,
  -- Host gate (S268-2): a player casts again COOLDOWN_SHARE x `cooldown`
  -- after their last queued cast, at least MIN_GAP_S (also when the template
  -- has no usable cooldown). The gate counts game time (tick_ts); a button
  -- counts frame time (store.ts, game_gui.lua:2110), and a host over its step
  -- budget drops steps, so game time can lag (WARDEN-117 r2 item 2): the
  -- share leaves 20% for that, and a flood still gets one cast per 0.8
  -- cooldown. The early-wave bonus takes remaining_time off, as the button
  -- does (game_gui.lua:155-161, :2173-2176). KRO ultimates: cooldown 25-80.
  COOLDOWN_SHARE = 0.8,
  MIN_GAP_S = 5,
  -- Receiver floor (S268-4): a second cast of one hero's ultimate within this
  -- is skipped (keyed by hero, so no from_pid also counts, S268-4b).
  CONFIRM_GAP_S = 1,
}
M._ult_ready_at, M._ult_store, M._ult_ts = {}, nil, nil   -- host gate: pid -> tick_ts
M._ult_cast_at = {}        -- receiver: hero template -> tick_ts of its last cast here
M._p1_ready_at, M._p1_store, M._p1_ts = {}, nil, nil   -- power 1 host gate (S340a-1)
M._ult_signals = false     -- early-wave-called registered (once per process)

-- The hero named by template and its ultimate skill, or nil.
function ULT.of(store, hero_template)
  if not is_name(hero_template) or not (store and store.entities) then return nil end
  local he = util.find_hero_by_template(store, hero_template)
  local skills = he and type(he.hero) == "table" and he.hero.skills
  local u = type(skills) == "table" and skills.ultimate
  if type(u) ~= "table" or not is_name(u.controller_name) then return nil end
  return he, u
end

-- The function the point is checked with for controller `name` (template
-- ut), or nil for none (POINT_ONLY).
function ULT.point_fn(name, ut)
  local sub = ULT.POINT_ONLY[name]
  if sub == false then return nil end
  if sub then
    local E = package.loaded["entity_db"]
    local st = E and E:get_template(sub)
    return type(st) == "table" and st.can_fire_fn or nil
  end
  return ut.can_fire_fn
end

-- Host gate state belongs to one store; a new store, a new restart_count
-- (game:restart keeps the store, all/game.lua:187) or a tick going back
-- starts it over.
function ULT.gate_for(store)
  if M._ult_store ~= store or M._ult_restarts ~= store.restart_count
      or not (is_finite(M._ult_ts) and store.tick_ts >= M._ult_ts) then
    M._ult_ready_at, M._ult_store, M._ult_restarts = {}, store, store.restart_count
  end
  M._ult_ts = store.tick_ts
end

-- Once per process: the early-wave bonus shortens every player's wait.
function ULT.register_signals()
  if M._ult_signals then return end
  local signal = package.loaded["hump.signal"]
  if type(signal) ~= "table" or type(signal.register) ~= "function" then return end
  M._ult_signals = true
  signal.register("early-wave-called", function(_, _, remaining_time)
    if not (is_finite(remaining_time) and remaining_time > 1) then return end
    for pid, t in pairs(M._ult_ready_at) do M._ult_ready_at[pid] = t - remaining_time end
    for pid, t in pairs(M._p1_ready_at) do M._p1_ready_at[pid] = t - remaining_time end
  end)
end

-- Host: the reason a request may not be cast now (a literal), or nil and the
-- controller template. In order: the map bound (S268-5); the game's own
-- rules, wave 1 sent and power 3 not locked (S268-7): the host's own power 3
-- button is "locked" exactly while the game locks power 3 (Power3Button
-- starts locked, game_gui.lua:2467; wave 1 or a level's `unlock-user-power`
-- unlocks it, :81-88, :120-133; KRO level01.lua unlocks 3 at wave 6), and
-- only without a button the level's start list is read;
-- the hero only this player's (S268-1; the host's own pick, store.
-- selected_hero, level_utils.lua:422, is the host's whatever a hero_select
-- during loading said, S268-1b); the player's own wait (S268-2); the
-- receiver floor (W28A-01); then the point check (POINT_ONLY).
function ULT.refusal(game_gui, store, pid, tmpl, u, wx, wy)
  if not (finite_in(wx, ULT.X_MIN, ULT.X_MAX) and finite_in(wy, ULT.Y_MIN, ULT.Y_MAX)) then
    return "point"
  end
  if not (is_finite(store.wave_group_number) and store.wave_group_number >= 1) then
    return "before wave 1"
  end
  local btn = type(game_gui) == "table" and game_gui.power_3
  if type(btn) == "table" then
    if btn.mode == "locked" then return "locked" end
  else
    local locks = type(store.level) == "table" and store.level.locked_powers
    if type(locks) == "table" and #locks > 0 and locks[3] ~= false then return "locked" end
  end
  if tmpl == store.selected_hero then
    if pid ~= lockstep.local_player_id then return "host hero" end
  else
    for p, t in pairs(hero.player_heroes) do
      if p ~= pid and t == tmpl then return "hero of another player" end
    end
  end
  local E = package.loaded["entity_db"]
  local ut = E and E:get_template(u.controller_name)
  if type(ut) ~= "table" or not is_finite(store.tick_ts) then return "controller" end
  local ready = M._ult_ready_at[pid]
  if ready and store.tick_ts < ready then return "cooldown" end
  -- W28A-01: the receiver floor's own test (the handler's "gap"), so the host
  -- never confirms a cast every side skips, nor starts a wait for it. An early
  -- wave right after a cast emptied the wait above.
  local last = M._ult_cast_at[tmpl]
  if is_finite(last) and store.tick_ts >= last and store.tick_ts - last < ULT.CONFIRM_GAP_S then
    return "cooldown"
  end
  local fn = ULT.point_fn(u.controller_name, ut)
  if fn then
    local ok, res = pcall(fn, ut, wx, wy, store)
    if not (ok and res) then return "point check" end
  end
  return nil, ut
end

-- Host: refuse a request; the caster's own side puts its button back.
function ULT.refuse(pid, why)
  drop_bad("use_power_3", why, pid)
  lockstep.send_game_command("use_power_3", { from_pid = pid, refused = true, _confirmed = true })
end

-- The caster's side after a refusal: the optimistic cooldown (powers.lua)
-- ends, nothing else. A cooldown that a confirmed cast started here after
-- the refused click is kept (TASK-370): shared_refused's rule for powers 1
-- and 2, keyed on the button through M._shared_cast[3].
function ULT.reset_button(game_gui, caster)
  drop_bad("use_power_3", "host refusal", caster)
  local btn = game_gui and game_gui.power_3
  if type(btn) == "table" and btn.mode == "cooldown" and btn.set_mode then
    local cast = M._shared_cast[3]
    if cast and cast.btn == btn then
      local cv = btn.cooldown_view
      local start = type(cv) == "table" and cv.start_ts
      if not (is_finite(start) and start > cast.ts) then return end
    end
    pcall(btn.set_mode, btn, "default")
  end
end

-- The caster's side runs the button's own fire with portrait 1 swapped for
-- the caster's hero: deselect, cooldown, the controller, power-used and the
-- controller's cooldown_time. Any other side inserts the controller only
-- (Power3Button:fire's own lines), so its player's button is left alone.
-- Only into the simulation that runs this store (S268-6).
function ULT.cast(game_gui, store, he, u, wx, wy, own)
  local sim = game_gui and game_gui.game and game_gui.game.simulation
  if not (sim and sim.store == store) then return false end
  local btn = game_gui.power_3
  if own and btn then
    local orig = btn._mp_original_fire or btn.fire
    local saved = game_gui.heroes
    game_gui.heroes = { { hero_id = he.id } }
    local ok, err = pcall(orig, btn, wx, wy)
    game_gui.heroes = saved
    if not ok then capped_error("use_power_3", "use_power_3 fire failed: %s",
      (tostring(err):sub(1, 160):gsub("%c", " "))) end
    return ok
  end
  local E = package.loaded["entity_db"]
  if not E then return false end
  local ok, err = pcall(function()
    local e = E:create_entity(u.controller_name)
    e.pos.x, e.pos.y = wx, wy
    e.owner = he
    e.level = u.level
    sim:insert_entity(e)
  end)
  if not ok then capped_error("use_power_3", "use_power_3 insert failed: %s",
      (tostring(err):sub(1, 160):gsub("%c", " "))) end
  return ok
end

--- Client click (game_hooks, WARDEN-117 item 1): for an own hero whose
--- ultimate's check needs the client's hooked finder (Rag), the controller
--- template and the point-only check to use for this click; else nil.
function M.ultimate_click_check(he)
  local skills = type(he) == "table" and type(he.hero) == "table" and he.hero.skills
  local u = type(skills) == "table" and skills.ultimate
  local name = type(u) == "table" and u.controller_name
  if not (is_name(name) and type(ULT.POINT_ONLY[name]) == "string") then return nil end
  local E = package.loaded["entity_db"]
  local ut = E and E:get_template(name)
  if type(ut) ~= "table" then return nil end
  return ut, ULT.point_fn(name, ut)
end

-- Host gate for a use_power_1 request (S340a-1, closes S337b-2), every game:
-- a player casts power 1 again ULT.COOLDOWN_SHARE x the game's own power 1
-- cooldown after their last confirmed cast (the button's time, user_power_1
-- .cooldown, game_gui.lua:3376: 80 in KR1/KRF, 70 in KRO; upgrades patch
-- the template), at least ULT.MIN_GAP_S; the early-wave bonus shortens it as
-- for power 3, and it starts over as ULT.gate_for's does (a new store, a
-- restart or a tick going back). A non-finite point is refused, an off-map one clamped to
-- ULT's bound (S340a-2). Returns the reason, or nil and the point to cast.
-- slot 2 (TASK-350, use_power_2): the same gate with its own wait per player,
-- from re_current_1.cooldown (the button's time, game_gui.lua:3383: 10 in KR1).
-- template (TASK-429b, slot 1): the cast's template when it is not
-- user_power_1 (a KR1/KRF thunder caster: power_thunder_control, its
-- cooldown after the thunder perks).
function M.power1_gate(store, from_pid, wx, wy, slot, template)
  if not (is_pid(from_pid) and type(store) == "table" and is_finite(store.tick_ts)) then
    return "sender or store"
  end
  if not (is_finite(wx) and is_finite(wy)) then return "point" end
  pcall(ULT.register_signals)
  if M._p1_store ~= store or M._p1_restarts ~= store.restart_count
      or not (is_finite(M._p1_ts) and store.tick_ts >= M._p1_ts) then
    M._p1_ready_at, M._p1_store, M._p1_restarts = {}, store, store.restart_count
  end
  M._p1_ts = store.tick_ts
  local key = slot == 2 and ("p2:" .. from_pid) or from_pid
  local ready = M._p1_ready_at[key]
  if ready and store.tick_ts < ready then return "cooldown" end
  local E = package.loaded["entity_db"]
  local t = type(E) == "table" and type(E.get_template) == "function"
    and E:get_template(slot == 2 and "re_current_1" or template or "user_power_1")
  local cd = type(t) == "table" and t.cooldown
  M._p1_ready_at[key] = store.tick_ts
    + (is_finite(cd) and math.max(cd * ULT.COOLDOWN_SHARE, ULT.MIN_GAP_S) or ULT.MIN_GAP_S)
  return nil, math.max(ULT.X_MIN, math.min(ULT.X_MAX, wx)),
    math.max(ULT.Y_MIN, math.min(ULT.Y_MAX, wy))
end

M._handlers["use_power_3"] = function(cmd_data, from_pid, game_gui, store)
  local wx = cmd_data.wx
  local wy = cmd_data.wy

  -- Confirmed: tick-synced execution on ALL clients
  if cmd_data._confirmed then
    local caster = cmd_data.from_pid
    local own = is_pid(caster) and lockstep ~= nil and caster == lockstep.local_player_id
    if cmd_data.refused == true then
      if own then ULT.reset_button(game_gui, caster) end
      return
    end
    local tmpl = cmd_data.hero_template
    local he, u = ULT.of(store, tmpl)
    local now = type(store) == "table" and store.tick_ts
    local last = he and M._ult_cast_at[tmpl]
    local success, why = false, "hero or point"
    if he and is_finite(wx) and is_finite(wy) then
      if is_finite(last) and is_finite(now) and now >= last and now - last < ULT.CONFIRM_GAP_S then
        why = "gap"
      else
        success = ULT.cast(game_gui, store, he, u, wx, wy, own)
        why = "simulation"
      end
    end
    if success then
      if is_finite(now) then M._ult_cast_at[tmpl] = now end
      if own then shared_cast_mark(3, game_gui) end   -- TASK-370: ULT.reset_button keeps it
      log.info("use_power_3 CONFIRMED: cast %s at (%s,%s) from P%s (own=%s)", tmpl,
        coord_text(wx), coord_text(wy), result_pid_text(cmd_data, from_pid), tostring(own))
    else
      drop_bad("use_power_3", why, caster)
    end
    rawset(_G, "_mp_last_ping", (success and "HERO ULT" or "HERO ULT FAIL") ..
        " by P" .. result_pid_text(cmd_data, from_pid))
    rawset(_G, "_mp_last_ping_frame", rawget(_G, "_mp_frame") or 0)
    return
  end

  -- Request: only host processes
  if not (lockstep and lockstep.is_host) then return end
  if not (is_pid(from_pid) and type(store) == "table" and is_finite(store.tick_ts)) then
    return drop_bad("use_power_3", "sender or store", from_pid)
  end
  pcall(ULT.register_signals)
  ULT.gate_for(store)

  -- The caster's hero comes from the transport pid, never from the body. The
  -- host keeps its own pick if a peer's hero_select cleared it (S268-1b).
  local tmpl = hero.get_player_hero(from_pid)
  if tmpl == nil and from_pid == lockstep.local_player_id then tmpl = store.selected_hero end
  local he, u = ULT.of(store, tmpl)
  if not he then return ULT.refuse(from_pid, "hero") end
  local why, ut = ULT.refusal(game_gui, store, from_pid, tmpl, u, wx, wy)
  if why then return ULT.refuse(from_pid, why) end
  local cd = ut.cooldown
  local wait = is_finite(cd) and math.max(cd * ULT.COOLDOWN_SHARE, ULT.MIN_GAP_S)
    or ULT.MIN_GAP_S
  M._ult_ready_at[from_pid] = store.tick_ts + wait
  log.info("Host confirming power_3 from P%d: %s at (%s,%s)", from_pid, tmpl,
    coord_text(wx), coord_text(wy))

  -- Queue confirmed command for tick-sync
  lockstep.send_game_command("use_power_3", {
    wx = wx, wy = wy,
    hero_template = tmpl,
    from_pid = from_pid,
    _confirmed = true,
  })
end

-- A side's difficulty for a level_info line: the number, or "?".
local function difficulty_text(v)
  if M.is_difficulty(v) then return string.format("%d", v) end
  return "?"
end

-- level_info (lockstep.send_level_info, once per level entry; TASK-106 adds
-- level_difficulty): compare and log only. Never writes the store, the
-- director, the map or a slot. Lines only when what is compared changes, at
-- most LEVEL_INFO_LINES_MAX per level entry (security S106-2).
M._handlers["level_info"] = function(cmd_data, from_pid, game_gui, store)
  local own_pid = lockstep and lockstep.local_player_id
  if own_pid ~= nil and from_pid == own_pid then return end
  local peer_level_idx = cmd_data.level_idx
  local peer_level_mode = cmd_data.level_mode
  local peer_difficulty = cmd_data.level_difficulty
  -- Checked before they are stored, logged or shown (TASK-046 item 2).
  if peer_level_idx ~= nil and not whole_in(peer_level_idx, 1, MAX_LEVEL_IDX) then
    return drop_bad("level_info", "level_idx", from_pid)
  end
  if peer_level_mode ~= nil and not whole_in(peer_level_mode, 1, MAX_GAME_MODE) then
    return drop_bad("level_info", "level_mode", from_pid)
  end
  -- Missing = unknown (an older sender, or its store had none), not a mismatch.
  if peer_difficulty ~= nil and not M.is_difficulty(peer_difficulty) then
    return drop_bad("level_info", "level_difficulty", from_pid)
  end

  if lockstep then
    lockstep.peer_level_idx = peer_level_idx
    lockstep.peer_level_mode = peer_level_mode
  end
  -- Compared only with the level running now: no level, no compare, no line.
  if type(store) ~= "table" or store ~= running_level_store() then return end

  local my_level_idx = store.level_idx or 0
  local my_level_mode = store.level_mode or 0
  local my_difficulty = store.level_difficulty
  if not M.is_difficulty(my_difficulty) then my_difficulty = nil end
  local level_ok = my_level_idx == peer_level_idx and my_level_mode == peer_level_mode
  local key = string.format("%s/%s/%s %s/%s/%s", pid_text(peer_level_idx),
    pid_text(peer_level_mode), difficulty_text(peer_difficulty), pid_text(my_level_idx),
    pid_text(my_level_mode), difficulty_text(my_difficulty))
  local write = key ~= M._level_info_key and M._level_info_lines < LEVEL_INFO_LINES_MAX
  if write then
    M._level_info_key = key
    M._level_info_lines = M._level_info_lines + 1
  end

  if not level_ok then
    if lockstep then lockstep.level_mismatch = true end
    rawset(_G, "_mp_level_mismatch", true)
    rawset(_G, "_mp_last_ping", "LEVEL MISMATCH! You: " .. pid_text(my_level_idx)
      .. " Peer: " .. pid_text(peer_level_idx))
    rawset(_G, "_mp_last_ping_frame", rawget(_G, "_mp_frame") or 0)
    if write then
      log.error("LEVEL MISMATCH! Local=%s/%s, Peer=%s/%s", pid_text(my_level_idx),
        pid_text(my_level_mode), pid_text(peer_level_idx), pid_text(peer_level_mode))
    end
    return
  end
  if lockstep then lockstep.level_mismatch = false end
  rawset(_G, "_mp_level_mismatch", false)
  if not write then return end
  if peer_difficulty == nil or my_difficulty == nil then
    log.info("Level validated: both on level %d mode %d; difficulty unknown (local %s,"
      .. " peer %s)", my_level_idx, my_level_mode, difficulty_text(my_difficulty),
      difficulty_text(peer_difficulty))
  elseif peer_difficulty ~= my_difficulty then
    log.error("DIFFICULTY MISMATCH on level %d mode %d: local %d, peer %d", my_level_idx,
      my_level_mode, my_difficulty, peer_difficulty)
  else
    log.info("Level validated: both on level %d mode %d, difficulty matched (%d)",
      my_level_idx, my_level_mode, my_difficulty)
  end
end

M._handlers["ready_to_start"] = function(cmd_data, from_pid, game_gui, store)
  if lockstep then
    lockstep.peer_ready = true
    log_cap.note("Peer is ready to start!")
    rawset(_G, "_mp_last_ping", "PEER READY!")
    rawset(_G, "_mp_last_ping_frame", rawget(_G, "_mp_frame") or 0)

    if lockstep.local_ready and lockstep.peer_ready then
      lockstep.both_ready = true
      if store then
        store.paused = false
        log_cap.note("Both players ready - game starting!")
        rawset(_G, "_mp_last_ping", "GAME STARTING!")
        rawset(_G, "_mp_last_ping_frame", rawget(_G, "_mp_frame") or 0)
      end
    end
  end
end

M._handlers["start_battle"] = function(cmd_data, from_pid, game_gui, store)
  local level_idx = cmd_data.level_idx
  local level_mode = cmd_data.level_mode or 1
  local local_pid = lockstep and lockstep.local_player_id or 1
  local bad = start_battle_problem(cmd_data)
  if bad then
    M.send_start_refused(cmd_data, M.refuse_why(bad))
    return drop_bad("start_battle", bad, from_pid)
  end
  -- TASK-712 R6: this start's rebalance descriptor, checked with the
  -- transport's sender. Refused, missing or a throw: fail closed.
  if lockstep then
    local ok, accepted = pcall(function()
      return require("mod.coop.rebal_wire").apply_start(cmd_data, from_pid)
    end)
    if not (ok and accepted) then
      M.send_start_refused(cmd_data, "level")
      return drop_bad("start_battle", "rebal", from_pid)
    end
  end
  M._refused_line = nil   -- TASK-426: a new start; an older refusal's line is done
  -- TASK-452: host spawns kept before this start are an older round's (the
  -- channel is ordered); ones after it wait for this level's init, however
  -- late this side's reset_hooks runs (a travel start: ~2.5 s).
  if from_pid ~= local_pid then
    local ha = package.loaded["mod.net.host_authority"]
    if type(ha) == "table" and type(ha.clear_prelevel_spawns) == "function" then
      pcall(ha.clear_prelevel_spawns, "start_battle")
    end
  end

  local difficulty = cmd_data.level_difficulty
  -- TASK-387c: the host plays another game, or a switch runs here (r2,
  -- S387c1-1); its heroes are applied after the travel (check_delayed_start),
  -- once that game's list checks them.
  local travel = not M.campaign_here(cmd_data.campaign)
  log_cap.note("Received start_battle: level=%d mode=%d difficulty=%d campaign %s from P%s"
      .. " (I am P%s)", level_idx, level_mode, difficulty, cmd_data.campaign,
      pid_text(from_pid), pid_text(local_pid))

  -- Force-close open menus
  pcall(function()
    local lobby = require("mod.ui.lobby")
    if lobby.state ~= "HIDDEN" then
      lobby.hide()
      log.info("Force-closed lobby for start_battle")
    end
  end)
  pcall(function()
    local screen_map = util.find_screen_map()
    if screen_map and screen_map.hero_room and not screen_map.hero_room.hidden then
      screen_map.hero_room:hide()
      log.info("Force-closed hero room for start_battle")
    end
  end)

  -- Apply hero selections from packet
  if cmd_data.hero_selections and not travel then
    pcall(function()   -- TASK-387c (4c): the line first, from this side's own pick
      require("mod.coop.hero_picks").note_start(cmd_data.hero_selections, local_pid)
    end)
    for pid_str, tmpl in pairs(cmd_data.hero_selections) do
      local pid = tonumber(pid_str) or pid_str
      if tmpl and tmpl ~= "" then
        hero.set_player_hero(pid, tmpl, not log_cap.admit(from_pid))
        log_cap.note("Applied hero selection from start_battle: P%s = %s", tostring(pid), tmpl)
      elseif tmpl == "" then
        -- TASK-387c (4c H4 step 3): the host resolved no hero for this player.
        hero.set_player_hero(pid, nil, not log_cap.admit(from_pid))
      end
    end
  end

  -- Store hero statuses
  if cmd_data.hero_statuses and lockstep and not travel then
    if not lockstep._peer_hero_statuses then lockstep._peer_hero_statuses = {} end
    for pid_str, status in pairs(cmd_data.hero_statuses) do
      local pid = tonumber(pid_str) or pid_str
      lockstep._peer_hero_statuses[pid] = {
        xp = status.xp or 0,
        skills = status.skills or {},
      }
      log_cap.note("Applied hero status from start_battle: P%s xp=%d", tostring(pid),
        status.xp or 0)
    end
  end

  -- Execute if we're NOT the sender. The hook reset is scheduled only for a
  -- start that is taken or held for the map (TASK-111, S111-5): a refused
  -- one must not reset the level the client is playing. The delayed start
  -- schedules its own when it fires.
  if from_pid ~= local_pid then
    -- Check ready state: if ready, enter immediately. If not, start
    -- countdown. (No `_force` from the packet: nothing sends it, S111-3.)
    local lobby_ok, lobby = pcall(require, "mod.ui.lobby")
    local is_ready = lobby_ok and lobby.local_ready

    -- This start replaces any older one still waiting (TASK-111): the
    -- not-ready timer, its bar and a pending start.
    M._delayed_start_battle = nil
    rawset(_G, "_mp_pending_level", nil)
    if lobby_ok and lobby.cancel_countdown then pcall(lobby.cancel_countdown) end

    if is_ready and not travel then
      -- Ready — enter level immediately, or once the map is up (pending)
      rawset(_G, "_mp_start_executing", true)
      local started, err = pcall(function()
        local screen_map = util.find_screen_map()
        local place = M.level_start_place(screen_map)
        if place ~= "wait" then
          if place == "map" then
            log_cap.note("READY — entering level %d mode %d immediately (P%s started)", level_idx,
              level_mode, pid_text(from_pid))
            rawset(_G, "_mp_reset_hooks_pending", true)
          end
          -- Refuses with a capped line when the map is not the active screen.
          M.start_level_with_difficulty(screen_map, level_idx, level_mode, difficulty,
            cmd_data.round_id, cmd_data)
        else
          log_cap.note("READY — level %d mode %d starts once the map is up (P%s started)",
            level_idx, level_mode, pid_text(from_pid))
          rawset(_G, "_mp_reset_hooks_pending", true)
          rawset(_G, "_mp_pending_level",
            { idx = level_idx, mode = level_mode, difficulty = difficulty, at = os.clock(),
              round = cmd_data.round_id, start = cmd_data })
        end
      end)
      rawset(_G, "_mp_start_executing", false)
      if not started then
        log.error("Level start failed: %s", (tostring(err):sub(1, 160):gsub("%c", " ")))
      end
      rawset(_G, "_mp_last_ping", "JOINING LEVEL " .. level_idx
        .. M.difficulty_suffix(difficulty))
      rawset(_G, "_mp_last_ping_frame", rawget(_G, "_mp_frame") or 0)
    else
      -- Not ready — forced entry NOT_READY_START_S seconds of wall time from
      -- now (TASK-111). check_delayed_start fires it; a newer packet replaces
      -- it whole. Set before the lobby's bar so its deadline is never later.
      -- TASK-387c: a start in another game always goes this way (due now
      -- when ready), so its travel runs in one place (M.travel_for_start).
      local frame = rawget(_G, "_mp_frame") or 0
      M._delayed_start_battle = {
        level_idx = level_idx,
        level_mode = level_mode,
        level_difficulty = difficulty,
        from_pid = from_pid,
        cmd_data = cmd_data,
        armed_at = os.clock(),
        fire_at = os.clock() + (is_ready and 0 or NOT_READY_START_S),
        campaign = travel and cmd_data.campaign or nil,
      }
      if is_ready then
        log_cap.note("READY — level %d mode %d starts after the journey to %s (P%s started)",
          level_idx, level_mode, cmd_data.campaign, pid_text(from_pid))
        return
      end
      log_cap.note("NOT READY — will force enter level %d in %d seconds (frame %d)",
        level_idx, NOT_READY_START_S, frame)
      -- Show countdown via lobby (display only: it starts nothing)
      if lobby_ok and lobby.start_level_countdown then
        lobby.start_level_countdown({level_idx = level_idx, level_mode = level_mode})
      end
      rawset(_G, "_mp_last_ping", "HOST STARTED — Loading in 10s...")
      rawset(_G, "_mp_last_ping_frame", frame)
    end
  else
    log_cap.note("Ignoring own start_battle command")
  end
end

M._handlers["quit_level"] = function(cmd_data, from_pid, game_gui, store)
  log_cap.note("Received quit_level from P%d", from_pid)
  -- TASK-031 M-4: on a client still in the synced start, this is the host
  -- calling the round off (main_hook logs it and keeps the reason line).
  local main_hook = package.loaded["mod.main_hook"]
  if type(main_hook) == "table" and type(main_hook.on_quit_level) == "function" then
    local ok, err = pcall(main_hook.on_quit_level, from_pid)
    if not ok then log.error("main_hook.on_quit_level failed: %s", tostring(err)) end
  end
  rawset(_G, "_mp_reset_hooks_pending", true)

  -- A client's start still waiting (not-ready timer or held for the map) is
  -- called off by the host's quit (TASK-111 review round 2: the quit comes
  -- in order with start_battle, so it can't be a newer start's).
  if not (lockstep and lockstep.is_host) then
    if M._delayed_start_battle then
      M._delayed_start_battle = nil
      local lobby = package.loaded["mod.ui.lobby"]
      if type(lobby) == "table" and lobby.cancel_countdown then pcall(lobby.cancel_countdown) end
    end
    rawset(_G, "_mp_pending_level", nil)
  end

  if pause_sync then
    pause_sync.reset()
  end

  rawset(_G, "_mp_quit_executing", true)
  pcall(function()
    if game_gui then
      if game_gui._mp_original_go_to_map then
        game_gui._mp_original_go_to_map(game_gui)
      elseif game_gui.go_to_map then
        game_gui:go_to_map()
      end
    end
  end)
  rawset(_G, "_mp_quit_executing", false)

  -- TASK-426: the host calling off a start this side refused keeps our line.
  local refused_line = not (lockstep and lockstep.is_host) and M._refused_line or nil
  M._refused_line = nil
  rawset(_G, "_mp_last_ping", refused_line or ("QUIT by P" .. pid_text(from_pid)))
  rawset(_G, "_mp_last_ping_frame", rawget(_G, "_mp_frame") or 0)
end

-- New synced actions (Phase 7B)

-- Rally ellipse aspect: U.is_inside_ellipse's default (all/utils.lua:155-162),
-- which the game's rally click uses (all-desktop/game_gui.lua:6420).
local RALLY_ELLIPSE_ASPECT = 0.7

-- Barracks rally point (TASK-071), sent by the pickview hook (game_hooks.lua)
-- with the point the game's own rally click accepted. Applied as that click
-- applies it (all-desktop/game_gui.lua:6423-6424): barrack.rally_pos and
-- barrack.rally_new. The tower's script then sends every soldier in
-- barrack.soldiers walking there (all/scripts.lua:1960-1976 barracks,
-- :2047-2073 tower_elf, kr1/game_scripts.lua:612-626 tower_sorcerer).
-- Runs on host and client at the tick the command runs. The holder must be a
-- barracks and the point inside its rally ellipse (rally_range around
-- pos + tower.range_offset, game_gui.lua:6418-6420); terrain is not
-- rechecked here (the host's admission does it: M.set_rally_admit). Plot
-- ownership is not checked, as in the other tower handlers.
M._handlers["set_rally"] = function(cmd_data, from_pid, game_gui, store)
  local tower, why = M.set_rally_check(cmd_data, store)
  if not tower then
    if why then return drop_bad("set_rally", why, from_pid) end
    return
  end
  local b, holder_id = tower.barrack, cmd_data.holder_id
  local rally_x, rally_y = cmd_data.rally_x, cmd_data.rally_y
  b.rally_pos = {x = rally_x, y = rally_y}
  b.rally_new = true
  log_cap.note("[RALLY] holder=%s %s at (%.1f,%.1f) tick=%d by P%s", holder_id,
    tostring(tower.template_name), rally_x, rally_y, store.tick or 0, pid_text(from_pid))
end

-- set_rally's execute checks: the barracks to rally, or nil and the drop
-- reason (no reason: no level here, nothing to log).
function M.set_rally_check(cmd_data, store)
  local holder_id = cmd_data.holder_id
  local rally_x = cmd_data.rally_x
  local rally_y = cmd_data.rally_y
  if type(holder_id) ~= "string" or #holder_id > MAX_NAME_LEN
      or not holder_id:match("^[%w_]+$") then
    return nil, "holder_id"
  end
  -- Whole pixels only, as the pickview hook sends them (a fraction would
  -- reach the client as a different number through the host's relay).
  if not (is_whole(rally_x) and is_whole(rally_y)) then
    return nil, "rally point"
  end
  if not (store and store.entities) then return nil end

  -- One pass, no sort: the barracks with this holder_id and the lowest id, so
  -- both sides pick the same one whatever order pairs() gives.
  local tower, tower_id = nil, nil
  for id, e in pairs(store.entities) do
    if type(id) == "number" and type(e.tower) == "table" and e.tower.holder_id == holder_id
        and type(e.barrack) == "table" and (not tower_id or id < tower_id) then
      tower, tower_id = e, id
    end
  end
  if not tower then return nil, "holder (no barracks)" end

  local b, pos, off = tower.barrack, tower.pos, tower.tower.range_offset
  local r = b.rally_range
  if not (is_finite(r) and r > 0 and type(pos) == "table" and type(off) == "table"
      and is_finite(pos.x) and is_finite(pos.y)
      and is_finite(off.x) and is_finite(off.y)) then
    return nil, "tower rally range"
  end
  local dx = (rally_x - (pos.x + off.x)) / r
  local dy = (rally_y - (pos.y + off.y)) / (r * RALLY_ELLIPSE_ASPECT)
  if dx * dx + dy * dy > 1 then
    return nil, "rally point out of range"
  end
  return tower
end

-- all/constants.lua:245, the path node flag the game's rally click asks for.
M.NF_RALLY = 1

-- S27R-1: the host's admission of a set_rally, before the queue (lockstep,
-- after plot_admit). The execute checks, then the game's own click terrain
-- test (all-desktop/game_gui.lua:6420): rally_anywhere, or a rally path
-- node nearby and only the barracks' rally terrains in the cell. A throw
-- counts as a refusal. No path_db / grid_db (offline tests): execute checks
-- only. Never run at execute: path state can differ between the sides.
function M.set_rally_admit(cmd_data, store, from_pid)
  if type(cmd_data) ~= "table" then return false end
  local tower, why = M.set_rally_check(cmd_data, store)
  if not tower then
    if why then drop_bad("set_rally admit", why, from_pid) end
    return false
  end
  local b = tower.barrack
  if b.rally_anywhere then return true end
  local P, GR = package.loaded["path_db"], package.loaded["grid_db"]
  if not (type(P) == "table" and type(P.valid_node_nearby) == "function"
      and type(GR) == "table" and type(GR.cell_is_only) == "function") then
    return true
  end
  local x, y = cmd_data.rally_x, cmd_data.rally_y
  local ok, pass = pcall(function()
    return P:valid_node_nearby(x, y, nil, M.NF_RALLY)
      and GR:cell_is_only(x, y, b.rally_terrains)
  end)
  if ok and pass then return true end
  drop_bad("set_rally admit", ok and "rally terrain" or "rally terrain (error)", from_pid)
  return false
end

-- TASK-712 G-1 (owner, 02:15) and S712A-10: a player left mid-level, so
-- their wallet is dealt to the seats left. Host only: the host builds it
-- from its transport event and stamps its tick; any other sender's copy is
-- dropped. Runs on every side at that tick. gold.redistribute_leaver takes
-- the store (its get_wallets reads store.player_gold).
M._handlers["rebal_leaver_split"] = function(cmd_data, from_pid, game_gui, store)
  if from_pid ~= log_cap.HOST_PID then
    return drop_bad("rebal_leaver_split", "sender", from_pid)
  end
  local pid = type(cmd_data) == "table" and cmd_data.leaver_pid
  if not whole_in(pid, log_cap.HOST_PID + 1, gold.MAX_WALLETS) then
    return drop_bad("rebal_leaver_split", "leaver_pid", from_pid)
  end
  local ok, err = pcall(gold.redistribute_leaver, pid, store)
  if not ok then log.error("rebal_leaver_split P%d: %s", pid, tostring(err)) end
end

-- S712A-1: a player who left rejoined; their pid gets its seat back with a
-- wallet of exactly 0 (gold.rejoin). Host only, as rebal_leaver_split.
M._handlers["rebal_rejoin_wallet"] = function(cmd_data, from_pid, game_gui, store)
  if from_pid ~= log_cap.HOST_PID then
    return drop_bad("rebal_rejoin_wallet", "sender", from_pid)
  end
  local pid = type(cmd_data) == "table" and cmd_data.pid
  if not whole_in(pid, log_cap.HOST_PID + 1, gold.MAX_WALLETS) then
    return drop_bad("rebal_rejoin_wallet", "pid", from_pid)
  end
  local ok, err = pcall(gold.rejoin, pid, store)
  if not ok then log.error("rebal_rejoin_wallet P%d: %s", pid, tostring(err)) end
end

-- Buys one level of a tower power, the same way TowerMenu:button_callback does
-- (decompiled all-desktop/game_gui.lua:6980-7018): power.level + 1,
-- power.changed = true (tower scripts pick it up), tower.spent += price,
-- store.player_gold -= price, signal "tower-power-upgraded".
-- Price: power.price_base for level 1, power.price_inc after that.
-- Gold is charged on the host only. This handler runs outside the game
-- systems, so the client gold guard (combat_events) does not see it; the
-- client skips the charge and takes the host's absolute gold from host_state.
-- tower.spent is still added on both, so later sell refunds match.
M._handlers["upgrade_power"] = function(cmd_data, from_pid, game_gui, store)
  local holder_id = cmd_data.holder_id
  local power_name = cmd_data.power_name
  if not (store and store.entities) then return end

  local entity = util.find_tower_by_holder(store, holder_id)
  local power = entity and type(power_name) == "string"
      and entity.powers and entity.powers[power_name]
  if not power then
    log_cap.note("upgrade_power ignored: no power %s on holder %s (P%d)",
      is_name(power_name) and power_name or "?", holder_text(holder_id), from_pid or 0)
    return
  end
  if power.level >= power.max_level then
    log_cap.note("upgrade_power ignored: %s on holder %s already level %d/%d (P%d)",
      power_name, holder_text(holder_id), power.level, power.max_level, from_pid or 0)
    return
  end

  power.level = power.level + 1
  power.changed = true

  local spent = (power.level == 1) and power.price_base or power.price_inc
  spent = spent or 0
  local is_client = lockstep and lockstep.enabled and not lockstep.is_host
  if not is_client then
    store.player_gold = store.player_gold - spent
  end
  entity.tower.spent = (entity.tower.spent or 0) + spent
  gold.record_spend(from_pid, spent, "power:" .. power_name)   -- TASK-644, both sides
  gold.record_plot(from_pid, spent, holder_id)   -- G-3: into the plot's record, as tower.spent

  pcall(function()
    local signal = package.loaded["hump.signal"]
    if signal and signal.emit then
      signal.emit("tower-power-upgraded", entity, power)
    end
  end)

  log_cap.note("[POWER_UPGRADE] holder=%s power=%s level=%d/%d price=%d charged=%s gold=%d"
    .. " tick=%d by P%d",
    holder_text(holder_id), power_name, power.level, power.max_level, spent,
    tostring(not is_client), store.player_gold or 0, store.tick or 0, from_pid or 0)
  rawset(_G, "_mp_last_ping", "UPGRADE " .. power_name .. " by P" .. pid_text(from_pid))
  rawset(_G, "_mp_last_ping_frame", rawget(_G, "_mp_frame") or 0)
end

--------------------------------------------------------------------------------
-- Mercenary buy (TASK-112)
--
-- The game's buy button sets barrack.unit_bought (all-desktop/game_gui.lua
-- :7026-7028); the camp's own script then makes the soldier, charges its
-- unit.price and clears the field (all/scripts.lua:2008-2037). The script
-- never checks max_soldiers (only the menu does, game_gui.lua:6789-6797), so
-- the cap is checked here. No gold check here: the gold gate is lockstep's.
-- The host decides (TASK-119 step B, the _confirmed shape of the powers): a
-- request runs on the host only and queues a confirmed result; the result
-- runs on every side at its net tick. The host's camp makes the soldier,
-- which reaches the client as a host spawn on its plot (host_authority,
-- step A). The client's camp only opens its door: the soldier it makes is
-- blocked there and its charge put back (combat_events gold guard).
--------------------------------------------------------------------------------

-- Camp template -> the soldier it sells, or the set {[soldier] = true} of a
-- camp that sells several (TASK-270; host_authority's camp_sells reads the
-- same shape, lockstep only the keys). KR1: game_templates.lua:1764, :1830,
-- menus kr1/data/tower_menus_data.lua:965-1008. KRF (kr2 game_templates.lua
-- :2045-2066, menus kr2/data/tower_menus_data.lua :958-1085): L04 desert, L05
-- and L08 flamer, L16 anchor pirates, L07 amazons. KRO (TASK-289; kr3
-- game_templates.lua :20061-20105, barrack.soldier_type soldier_ewok, 4 at
-- most; menu kr3/data/tower_menus_data.lua `ewok` tw_buy_soldier): L04's
-- ewok hut, once repaired from tower_ewok_holder.
M.MERCENARY_CAMPS = {
  tower_elf = "soldier_elf", tower_sasquash = "soldier_sasquash",
  tower_barrack_mercenaries = { soldier_legionnaire = true, soldier_djinn = true },
  tower_barrack_pirates_w_flamer = { soldier_pirate_captain = true, soldier_pirate_flamer = true },
  tower_barrack_pirates_w_anchor = { soldier_pirate_captain = true, soldier_pirate_anchor = true },
  tower_barrack_amazonas = "soldier_amazona",
  tower_ewok = "soldier_ewok",
}

--- Whether camp template camp_tn sells soldier (one name, or a set whose
--- value is true; host_authority camp_sells is the same rule).
function M.camp_sells(camp_tn, soldier)
  local v = M.MERCENARY_CAMPS[camp_tn]
  if type(v) == "table" then return type(soldier) == "string" and v[soldier] == true end
  return v ~= nil and v == soldier
end
local MAX_HOLDER_LEN = 16       -- level data holder ids are short strings ("5")
local MAX_CAMP_SOLDIERS = 8     -- KR1 camps hold 4 and 1 (game_templates.lua:1761, :1827)
local BUY_LOG_FIRST = 40        -- buy lines per outcome per level, then every 100th

local function holder_ok(v)
  if type(v) == "string" then
    return #v >= 1 and #v <= MAX_HOLDER_LEN and v:match("^[%w_]+$") ~= nil
  end
  return whole_in(v, 0, MAX_ENTITY_ID)
end

-- `key` and `fmt` are literals from this file; counts clear in M.init.
local function buy_log(key, fmt, ...)
  local n = (M._capped_counts[key] or 0) + 1
  M._capped_counts[key] = n
  if n <= BUY_LOG_FIRST or n % BAD_LOG_EVERY == 0 then
    log.info("%s (#%d)", string.format(fmt, ...), n)
  end
end

-- Whether e is a live mercenary camp (not being removed) on plot holder_id.
local function is_live_camp(e, holder_id)
  return type(e) == "table" and type(e.tower) == "table" and e.tower.holder_id == holder_id
    and M.MERCENARY_CAMPS[e.template_name] ~= nil and not e.pending_removal
    and type(e.barrack) == "table" and type(e.barrack.soldiers) == "table"
end

-- The mercenary camp on plot holder_id, or nil (none, or being removed).
local function mercenary_camp(store, holder_id)
  for _, e in pairs(store.entities) do
    if is_live_camp(e, holder_id) then return e end
  end
  return nil
end

-- What the camp counts toward max_soldiers, as its menu does: its list
-- entries still in store.entities (the filter its script runs each update,
-- scripts.lua:1998-2000), dead ones included until they are removed, and
-- one it made this tick: its queue_insert (scripts.lua:2029) leaves it in
-- store.pending_inserts until the next do_tick (simulation.lua:105-109),
-- and commands run after do_tick.
local function camp_soldier_count(camp, store)
  local queued = {}
  if type(store.pending_inserts) == "table" then
    for _, e in ipairs(store.pending_inserts) do queued[e] = true end
  end
  local n = 0
  for _, s in ipairs(camp.barrack.soldiers) do
    if type(s) == "table" and (queued[s] or (s.id ~= nil and store.entities[s.id] == s)) then
      n = n + 1
    end
  end
  return n
end

--- The unit.price of an allowlisted mercenary, or nil.
function M.mercenary_price(soldier)
  local known = false
  for tn in pairs(M.MERCENARY_CAMPS) do
    if M.camp_sells(tn, soldier) then known = true end
  end
  local E = package.loaded["entity_db"]
  local list = known and type(E) == "table" and E.entities
  local t = type(list) == "table" and list[soldier]
  local price = type(t) == "table" and type(t.unit) == "table" and t.unit.price
  if is_finite(price) and price > 0 then return price end
  return nil
end

--- Whether a buy_soldier for soldier_type on plot holder_id may run now.
--- The gold gate (lockstep, TASK-112 step 2) calls this instead of repeating
--- it; it keeps at most one buy per camp per boundary ("busy" after one).
--- @param camp table|nil  the plot's camp if the caller already has it (the
---                    gate's per-boundary index); it gets the same live-camp
---                    test as the scan. nil: search store.entities.
--- @return table|nil  {camp, soldier (allowlisted name), price (nil if the
---                    template is missing), free (slots left)}
--- @return string     the refusal reason when nil: "bad holder", "no camp",
---                    "wrong soldier", "busy", "no cap", "full", "no store"
function M.mercenary_buy_check(store, holder_id, soldier_type, camp)
  if type(store) ~= "table" or type(store.entities) ~= "table" then return nil, "no store" end
  if not holder_ok(holder_id) then return nil, "bad holder" end
  if camp == nil then
    camp = mercenary_camp(store, holder_id)
  elseif not is_live_camp(camp, holder_id) then
    camp = nil
  end
  if not camp then return nil, "no camp" end
  local b = camp.barrack
  -- One of the camp's soldiers (its menu items); a one-soldier camp also
  -- makes it its barrack.soldier_type (KR1). A KRF camp's soldier_type is
  -- only its first item (kr2 game_templates.lua:2042, :2053, :2066).
  if not M.camp_sells(camp.template_name, soldier_type) then return nil, "wrong soldier" end
  local soldier = soldier_type
  if type(M.MERCENARY_CAMPS[camp.template_name]) == "string" and b.soldier_type ~= soldier then
    return nil, "wrong soldier"
  end
  -- A buy the camp's script has not taken yet (its door is opening): a
  -- second one would only overwrite the field, so it is refused instead.
  if b.unit_bought ~= nil then return nil, "busy" end
  if not whole_in(b.max_soldiers, 1, MAX_CAMP_SOLDIERS) then return nil, "no cap" end
  local free = b.max_soldiers - camp_soldier_count(camp, store)
  if free < 1 then return nil, "full" end
  return { camp = camp, soldier = soldier, price = M.mercenary_price(soldier), free = free }
end

-- Request (host only): check, then queue the confirmed result. A client
-- ignores a request (it runs only the host's result). Confirmed: the host's
-- camp takes the buy; a client's camp opens its door when its own check
-- passes, and otherwise stays shut (its line says "door only", never
-- "refused": the host's copy comes either way).
M._handlers["buy_soldier"] = function(cmd_data, from_pid, game_gui, store)
  local holder_id = cmd_data.holder_id
  local holder = holder_ok(holder_id) and tostring(holder_id) or "?"
  local is_host = lockstep and lockstep.is_host
  local confirmed = cmd_data._confirmed == true
  if not confirmed and not is_host then
    log.debug("Buy soldier request on plot %s by P%s ignored here: the host decides", holder,
      pid_text(from_pid))
    return
  end
  local buyer = confirmed and result_pid_text(cmd_data, from_pid) or pid_text(from_pid)
  local tick = k_text(type(store) == "table" and store.tick)
  -- TASK-644: the host's result books for its requester on both sides, before
  -- this side's door check (a joiner's shut door still gets the host's buy).
  if confirmed then
    gold.record_spend(is_pid(cmd_data.from_pid) and cmd_data.from_pid or from_pid,
      M.mercenary_price(cmd_data.soldier_type), "soldier")
  end
  local buy, why = M.mercenary_buy_check(store, holder_id, cmd_data.soldier_type)
  if not buy then
    if confirmed and not is_host then
      buy_log("buy_door_shut:" .. why, "Buy soldier on plot %s by P%s: door only, stays shut"
        .. " here (%s) tick=%s", holder, buyer, why, tick)
    else
      buy_log("buy_refused:" .. why, "Buy soldier refused on plot %s by P%s: %s tick=%s", holder,
        buyer, why, tick)
    end
    return
  end
  if not confirmed then
    -- The allowlisted name, never the packet's string (security N1).
    local queued = lockstep.send_game_command("buy_soldier", { holder_id = holder_id,
      soldier_type = buy.soldier, from_pid = from_pid, _confirmed = true })
    buy_log(queued and "buy_request" or "buy_request_lost", "Buy soldier request %s on plot %s"
      .. " by P%s: %s tick=%s", buy.soldier, holder, buyer, queued
      and "confirmed for the next boundary" or "result not queued (lockstep refused it)", tick)
    return
  end
  buy.camp.barrack.unit_bought = buy.soldier
  local b = buy.camp.barrack
  if is_host then
    buy_log("buy_taken", "Buy soldier %s on plot %s by P%s (%d of %d) tick=%s", buy.soldier,
      holder, buyer, b.max_soldiers - buy.free + 1, b.max_soldiers, tick)
  else
    buy_log("buy_door", "Buy soldier %s on plot %s by P%s: door only, opens here (%d of %d)"
      .. " tick=%s", buy.soldier, holder, buyer, b.max_soldiers - buy.free + 1, b.max_soldiers,
      tick)
  end
end

--------------------------------------------------------------------------------
-- Sunray aim (TASK-135; TASK-120 design (d)). Level 9's sunray tower
-- (tower_sunray, kr1/game_templates.lua:1858-1919, holder "71") fires when its
-- script finds user_selection.new_pos while charged (scripts.tower_sunray.update,
-- kr1/game_scripts.lua:1039-1075): it resets the cooldown, plays `shoot` and
-- shoots the enemy at that point. The player's map click sets new_pos
-- (all-desktop/game_gui.lua:6452-6465) on the clicker's machine only, so
-- game_hooks puts it back and sends set_tower_point {holder_id, x, y,
-- target_id} instead, and this handler sets new_pos on every side at the tick
-- the command runs. The host's ray does the damage; the client's is blocked
-- like every client bullet and the host's replays there.
-- target_id is the enemy the click took (the game's can_select_point, :994):
-- the point alone would miss a moving enemy, which walks up to 12 px (wolf,
-- 2 * FPS) in the net tick the command waits, more with a client's trip, and
-- small enemies are 20 px wide. When that enemy is still a target here, the
-- point is the middle of its click rect; else the sent point.
-- TASK-334: KRF's Neptune shrine the same way. tower_neptune (kr2/
-- game_templates.lua:2088-2183, 2026 KRF decompile) fires when its script
-- finds user_selection.new_pos while charged (scripts.tower_neptune.update,
-- kr2/game_scripts.lua:3797-3895: allowed, tick_ts - a.ts > a.cooldown) and
-- shoots ray_neptune at that point. It has no point check, so its click
-- sends no target_id and the point is used as sent.
--------------------------------------------------------------------------------

local AIM = {
  -- Per game: aim tower -> the levels that place it. KR1 the sunray (only
  -- level 9, level09_data.lua:788); KRF the shrine, bought on
  -- tower_neptune_holder or prebuilt (kr2/data/levels/level17.lua:73-78,
  -- level18.lua:83-94; no other KRF level names it).
  TOWERS = {
    kr1 = { tower_sunray = { [9] = true } },
    kr2 = { tower_neptune = { [17] = true, [18] = true } },
  },
  -- The map is REF_W x REF_H (1024 x 768, all/constants.lua:6-7) and a 16:9
  -- screen shows REF_OX (171) more on each side; with some room around it.
  X_MIN = -256, X_MAX = 1280, Y_MIN = -64, Y_MAX = 832,
  MAX_TARGET_ID = 99999,        -- a host id, below CLIENT_ID_OFFSET (100000)
  F_RANGED = 2,                 -- all/constants.lua:204, if the global is missing
}
local aim = {}

function aim.bad(field, from_pid)
  M._tap_stats.aim_bad = M._tap_stats.aim_bad + 1
  drop_bad("set_tower_point", field, from_pid)
end

-- This side's aim tower on holder h, on a level of this game that places
-- it, or nil. A level with no aim tower of this game returns before the
-- store scan (tap.tower walks store.entities; S334-1).
function aim.tower(store, h)
  local here, any = {}, false
  for name, levels in pairs(AIM.TOWERS[profile.game()] or {}) do
    if levels[store.level_idx] then here[name], any = true, true end
  end
  if not any then return nil end
  local t = tap.tower(store, h)
  if type(t) ~= "table" or not here[t.template_name] or t.id == nil
      or store.entities[t.id] ~= t or type(t.user_selection) ~= "table"
      or type(t.attacks) ~= "table" or type(t.attacks.list) ~= "table" then
    return nil
  end
  return t
end

-- Charged now, by the script's own tests: it sets user_selection.allowed when
-- charged (:1039-1050) and fires only while tick_ts - a.ts > a.cooldown
-- (:1039, :1053). The second test drops an aim that lands during the shot,
-- when allowed is still true but new_pos would wait for the next charge and
-- fire by itself at a stale point.
function aim.ready(store, t)
  local a = t.attacks.list[1]
  return t.user_selection.allowed == true and type(a) == "table" and is_finite(a.ts)
    and is_finite(a.cooldown) and is_finite(store.tick_ts)
    and store.tick_ts - a.ts > a.cooldown
end

-- The middle of the click rect of entity `id` on this side when it is an
-- enemy the sunray may shoot (the filter of can_select_point, :994-998) that
-- a click can find (U.find_entity_at_pos, all/utils.lua:816-826; on a client
-- only the host's copy), else nil.
function aim.enemy_point(store, id)
  local e = store.entities[id]
  if type(e) ~= "table" or e.id ~= id or e.pending_removal or not e.enemy
      or type(e.health) ~= "table" or e.health.dead or type(e.ui) ~= "table"
      or not e.ui.can_click or type(e.pos) ~= "table"
      or not (e._host_spawned == true or (lockstep and lockstep.is_host == true)) then
    return nil
  end
  local f = rawget(_G, "F_RANGED")
  if type(f) ~= "number" then f = AIM.F_RANGED end
  local bans = type(e.vis) == "table" and e.vis.bans or 0
  if not is_whole(bans) or require("bit").band(bans, f) ~= 0 then return nil end
  local r = e.ui.click_rect
  local rp, rs = type(r) == "table" and r.pos, type(r) == "table" and r.size
  if type(rp) ~= "table" or type(rs) ~= "table" or not (is_finite(e.pos.x)
      and is_finite(e.pos.y) and is_finite(rp.x) and is_finite(rp.y)
      and is_finite(rs.x) and is_finite(rs.y) and rs.x > 0 and rs.y > 0) then
    return nil
  end
  return { x = e.pos.x + rp.x + rs.x / 2, y = e.pos.y + rp.y + rs.y / 2 }
end

-- set_tower_point {holder_id, x, y, target_id?}: the only fields read. Sets
-- only the tower's user_selection.new_pos. Runs on host and client.
function aim.run(cmd_data, from_pid)
  local st = M._tap_stats
  local h, x, y, tid = cmd_data.holder_id, cmd_data.x, cmd_data.y, cmd_data.target_id
  if not buff_holder_ok(h) then return aim.bad("holder_id", from_pid) end
  -- Whole pixels, as game_hooks sends them (a fraction would reach the
  -- client as a different number through the host's relay).
  if not (whole_in(x, AIM.X_MIN, AIM.X_MAX) and whole_in(y, AIM.Y_MIN, AIM.Y_MAX)) then
    return aim.bad("point", from_pid)
  end
  if tid ~= nil and not whole_in(tid, 1, AIM.MAX_TARGET_ID) then
    return aim.bad("target_id", from_pid)
  end
  local store = tap.store()
  if not store then
    st.aim_store_gap = st.aim_store_gap + 1
    return
  end
  local t = aim.tower(store, h)
  if not t then
    st.aim_no_tower = st.aim_no_tower + 1
    log.debug("[AIM] P%s aim on holder %s: no aim tower there (tick %s)",
      pid_text(from_pid), tostring(h), k_text(store.tick))
    return
  end
  if not aim.ready(store, t) then
    st.aim_not_ready = st.aim_not_ready + 1
    log.debug("[AIM] P%s aim on holder %s: not charged (tick %s)", pid_text(from_pid),
      tostring(h), k_text(store.tick))
    return
  end
  local pos = tid and aim.enemy_point(store, tid) or nil
  if pos then
    st.aim_enemy = st.aim_enemy + 1
  else
    pos = { x = x, y = y }
    st.aim_point = st.aim_point + 1
  end
  t.user_selection.new_pos = pos
  local w = "aim_" .. tap.who(from_pid)
  st[w] = st[w] + 1
  log.debug("[AIM] P%s aim on holder %s at (%.1f,%.1f) target %s at tick %s",
    pid_text(from_pid), tostring(h), pos.x, pos.y, tid and pid_text(tid) or "none",
    k_text(store.tick))
end

M._handlers["set_tower_point"] = function(cmd_data, from_pid)
  aim.run(cmd_data, from_pid)
end

--------------------------------------------------------------------------------
-- Buy attack (TASK-170). The menu button tw_buy_attack (all-desktop/
-- game_gui.lua:7030-7045) writes user_selection.arg = action_arg; a tower
-- with ignore_point stops there (KRO tower_black_baby_dragon), any other
-- waits for a map click, which sets in_progress = false and new_pos once
-- can_select_point_fn takes the point (:6452-6465; KRF tower_pirate_camp).
-- The tower's own script then fires and takes attacks.list[arg].price from
-- the gold; the GUI never charges (TASK-170 Log, ORACLE-5), so neither does
-- this handler. game_hooks sends buy_attack {holder_id, arg, x?, y?} instead
-- of the local writes and this handler makes them on every side at the tick
-- the command runs. KR1 has no tw_buy_attack item, so it refuses everything.
--------------------------------------------------------------------------------

local BUY_ATTACK_MAX_ARG = 16   -- menu action_args are 1..3 (TASK-170 Log)

-- Points this handler wrote into a user_selection.new_pos (weak keys):
-- game_hooks keeps them through local UI that would clear them on one side
-- only (pending_aim), as it keeps a sunray aim.
M._buy_attack_points = setmetatable({}, { __mode = "k" })

-- Whether the game's menu for tower t (tower_menus[type][level], the lookup
-- of TowerMenu:show, game_gui.lua:6600-6608) has a tw_buy_attack item with
-- action_arg arg.
local function buy_attack_offered(t, arg)
  local menus = package.loaded["data.tower_menus_data"]
  local by_type = type(menus) == "table" and menus[t.tower.type]
  local items = type(by_type) == "table" and by_type[t.tower.level]
  if type(items) ~= "table" then return false end
  for _, item in pairs(items) do
    if type(item) == "table" and item.action == "tw_buy_attack" and item.action_arg == arg then
      return true
    end
  end
  return false
end

-- Whether the handler would take buy_attack cmd_data on this side now, with
-- no side effects (TASK-170b; lockstep's gold gate asks it before queueing,
-- and the handler runs nothing else, so the two can't drift).
-- store: the running level's store (the handler passes tap.store()).
-- Reads only cmd_data.holder_id, .arg, .x, .y. Calls nothing but the tower's
-- own user_selection.can_select_point_fn, under pcall (the camp's is
-- P:valid_node_nearby, a read).
-- Returns, when the handler would take it:
--   { tower = the live tower on holder_id, arg = arg, price =
--     tower.attacks.list[arg].price (finite, >= 0; never from the packet),
--     point = true when the buy carries x and y, unspent = true while the
--     tower still holds a buy its script hasn't taken (a point tower's
--     user_selection.new_pos, an ignore_point tower's user_selection.arg) }
-- else nil, why (a literal), kind: "shape" (a bad field; why names it),
-- "no_level" (no running level), or "refused" (this side's state says no).
-- The handler takes a buy on top of an unspent one (the camp then fires once
-- at the last point); refusing that is the gate's call.
function M.buy_attack_check(store, cmd_data)
  if type(cmd_data) ~= "table" then return nil, "cmd_data", "shape" end
  local h, arg, x, y = cmd_data.holder_id, cmd_data.arg, cmd_data.x, cmd_data.y
  if not holder_ok(h) then return nil, "holder_id", "shape" end
  if not whole_in(arg, 1, BUY_ATTACK_MAX_ARG) then return nil, "arg", "shape" end
  -- Both or neither; whole pixels in the aim bounds, as game_hooks sends them.
  if (x == nil) ~= (y == nil) or (x ~= nil and not (whole_in(x, AIM.X_MIN, AIM.X_MAX)
      and whole_in(y, AIM.Y_MIN, AIM.Y_MAX))) then
    return nil, "point", "shape"
  end
  if type(store) ~= "table" or type(store.entities) ~= "table" then
    return nil, "no level", "no_level"
  end
  local t = tap.tower(store, h)
  local us = type(t) == "table" and t.user_selection
  local list = type(t) == "table" and type(t.attacks) == "table" and t.attacks.list
  if type(us) ~= "table" or type(list) ~= "table" then return nil, "no buy tower", "refused" end
  if type(list[arg]) ~= "table" or not buy_attack_offered(t, arg) then
    return nil, "arg not offered", "refused"
  end
  local price = list[arg].price
  if not (is_finite(price) and price >= 0) then return nil, "no price", "refused" end
  -- A tower the player can't select has no menu (KRO's dragon while its
  -- attack runs, kr3/game_scripts.lua:21582).
  if type(t.ui) == "table" and t.ui.can_select == false then
    return nil, "not selectable", "refused"
  end
  local has_point = x ~= nil
  if us.ignore_point then
    if has_point then return nil, "point on ignore_point", "refused" end
  else
    if not has_point then return nil, "no point", "refused" end
    local fn = us.can_select_point_fn
    if fn ~= nil then
      local ok, takes = pcall(fn, t, x, y, store)
      if not ok or not takes then return nil, "point refused", "refused" end
    end
  end
  local unspent
  if us.ignore_point then unspent = us.arg ~= nil else unspent = us.new_pos ~= nil end
  return { tower = t, arg = arg, price = price, point = has_point, unspent = unspent }
end

M._handlers["buy_attack"] = function(cmd_data, from_pid)
  local store = tap.store()
  local buy, why, kind = M.buy_attack_check(store, cmd_data)
  if not buy then
    if kind == "shape" then return drop_bad("buy_attack", why, from_pid) end
    if kind == "refused" then
      buy_log("buy_attack_refused:" .. why, "Buy attack %s refused on plot %s by P%s: %s"
        .. " tick=%s", tostring(cmd_data.arg), tostring(cmd_data.holder_id),
        pid_text(from_pid), why, k_text(store.tick))
    end
    return
  end
  local us, x, y = buy.tower.user_selection, cmd_data.x, cmd_data.y
  -- TASK-644: the price the tower's script takes (the gold gate refuses a
  -- buy on top of an unspent one before it is queued).
  gold.record_spend(from_pid, buy.price, "attack")
  us.arg = buy.arg
  if buy.point then
    local pos = { x = x, y = y }
    us.in_progress = false
    us.new_pos = pos
    M._buy_attack_points[pos] = true
  end
  buy_log("buy_attack", "Buy attack %s on plot %s by P%s at %s tick=%s", tostring(buy.arg),
    tostring(cmd_data.holder_id), pid_text(from_pid), buy.point
    and string.format("(%d,%d)", x, y) or "no point", k_text(store.tick))
end

-- A routed click on J.T.'s ice or body (TASK-134, see tap.run). The store is
-- lockstep's, checked against its simulation (item 7), not the one passed.
M._handlers["tap"] = function(cmd_data, from_pid)
  tap.run(cmd_data, from_pid)
end

return M
