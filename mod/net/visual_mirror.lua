-- net/visual_mirror.lua - host modifiers and hero visuals the client shows (TASK-275)
--
-- Gaps the TASK-274 and TASK-276 fixes left: the client made these entities
-- with its own targeting (aura_apply_mod picks victims with table.filter,
-- all/scripts.lua:4054), so its copies were switched off and the client
-- showed nothing. Now the host's inserts drive them, stamped with its tick:
--   mod  a modifier the host's aura put on a host enemy: KRF Ashbite's
--        fierymist slow (mod_slow_fierymist, a mod_slow; slow.factor is
--        written only by hero_dragon.level_up(initial) on the host, kr2
--        game_scripts :14382-14395, so the host sends it as `v`), KRO
--        Faustus's liquid-fire burn (mod_liquid_fire_faustus, a mod_dps;
--        the client's copy does no damage: damage 0, and the client's health
--        hook clears its damage queue anyway).
--   copy an entity that only draws: KRO Faustus's liquid-fire flames
--        (aura_liquid_fire_flame_faustus, kr3 :15457-15474). The copy is
--        inert (interrupt, all/scripts.lua:3999-4001: no victims, it plays
--        its tween and leaves at its duration).
--   node a host summon whose insert rolls its own start node: KRF Alric's
--        sand warriors (soldier_sand_warrior.insert, kr2 game_scripts
--        :10808-10821, ni + math.random(3, 6)). The host rolls the offset
--        at the queue and its insert uses it; host_authority sends it with
--        the spawn (nof) and the copy's insert uses it too, so both stand on
--        the same node. A queue the host did not see (insert_entity) keeps
--        the game's own roll, which is sent the same way.
--   path a draw-and-walk copy of a host summon that starts on a path node:
--        KRF beastmaster's stampede rhinos (beastmaster_rhino, a
--        decal_scripted; kr2 hero_beastmaster.update sets nav pi/spi/ni and
--        queues them). Its update walks the path and hits through
--        U.find_enemies_in_range, nil on the client, so the copy only walks
--        (TASK-293). Its stun on a host enemy (mod_beastmaster_rhino, a
--        mod_stun) comes as a mod, with the host's duration as v.
--   tpl  a number only the host's hero level_up(initial) writes into a
--        template (TEMPLATE_FIELDS, TASK-293). The host sends each one when
--        it first has it in a level (and when it changes); the client
--        writes it into its own template. KRF consecrate's duration and
--        extra_damage, which the client's host_buff copy needs before it
--        can be made (command_exec tap.template_ready), and the rhino's
--        duration (its tween keys read this.duration).
--   roll an enemy's spell whose script rolls its own layout: KRF Bluegale's
--        storm (bluegale_clouds_aura, kr2 game_scripts bluegale_clouds
--        .update: 6 cloud spots from U.frandom). The host records the
--        U.frandom values its update draws and sends them with the aura's
--        spot when it queues its first child; the client's copy replays
--        them, so its clouds stand where the host's do. Its heal and damage
--        auras (children, aura_apply_mod: table.filter) are refused on the
--        client; their effects reach it as the host's hp (TASK-293).
-- Each listed template gets a main_script.queue and its insert is wrapped
-- on both sides (the game calls them through the entity's copy of the
-- template's main_script, all/systems.lua:893-911). Host: each one queued
-- is sent (a mod on a host enemy only). That is every aura cycle, not only
-- the inserts that take: a mod's resets_same (all/components.lua:945)
-- makes mod_lifecycle refuse a repeat and reset the live one's ts instead
-- (systems.lua:607-616), and the client's copy needs those resets too.
-- Client: one made here (not from a host event) is refused at its insert,
-- and an own mod's target is cleared at its queue, so it resets nothing.
-- The client never picks its own victims.
-- A queued entity goes in at the start of the next tick (pending_inserts,
-- simulation.lua do_tick), so the client queues its copy at the end of the
-- host's tick k (health pass, or on arrival once k is reached), and it goes
-- in at k + 1 as the host's did (a roll template is stamped with its queue
-- tick, one before the child queue it is sent at). Mods queued in one host
-- tick go as one event per template, value and level (ids listed).
-- Client receipt: a whole k in the trust window (else due now), at most
-- MAX_HELD events held in host order (a new one when full is dropped), a
-- budget on created mods and a smaller one on draw-only copies (S275c-1),
-- a tick going back clears the hold.
-- A listed mod or copy template never comes through host_spawns:
-- host_authority sends no modifier or aura there (host_spawn_kind_ok), so
-- the refusal of one without _mp_vm drops no host spawn (S275c-3). A node
-- template does come that way and is never refused.

local M = {}

local log = require("mod.logger").get("VISUAL_MIRROR")

-- game: KR_GAME the template is in. kind "mod" (on a host enemy) or "copy".
-- field/lo/hi: a number the host sends as v and the client sets on its
-- copy, at that path. zero_dps: the client's copy does 0 damage.
-- tower (TASK-484): the tower template that makes it. In another game the
-- spec is on while an enabled loader of the spec's game has that tower live
-- this level (tower_names) and this side's db has the template.
-- TASK-443n2 options (client side, no packet field unless named):
--   hero  (copy) the copy's aura.source_id is this side's hero of that
--         template (identity across machines), its aura.ts this tick's.
--   tid   (copy) the host's target_id goes as tid: a live host enemy here.
--   targets (copy) the copy gets an empty targets list (its update reads it).
--   needs (copy, path) a template number the hero's level_up(initial) writes
--         (hsk); no copy until this side has it.
--   src   (mod) the mod's source is this side's nearest live copy of that
--         template (its insert reads the source aura).
--   size  (mod) sprite 1 named by the target's size, as its maker sets it.
--   pos / dir / dl (path) x, y, nav dir and delay (0..dl s) go too.
--   lv / ni_in (path, TASK-674) aura.level goes as lv (lv_min..lv_max); the
--         node must lie on the subpath here (1..its length).
--   npos / subs (path, TASK-674 r2) npos: the copy starts on its node here
--         (no x, y sent; S674-1); subs: subpaths 1..subs, the path's terrain
--         and invalid ranges must exist here (its script reads them; S674-2).
-- TASK-443m options (copy):
--   pick  the host entity's id goes as hid; each enemy its own update finds
--         (U.find_random_enemy / find_nearest_enemy, target_sync) goes as a
--         `pick` event {hid, tid}, and the copy's same finder call returns
--         it here (M.pick_take). Its end (`ends`: a sprite's name or hidden)
--         goes as {hid, fin}; the copy then gets `end_set`, so its own loop
--         ends as the host's did.
--   wait  (pick) a finder call with no filter waits up to PICK_WAIT_TICKS for
--         the host's pick (the drone's target died; the host picks at k).
--   sp    the host's spawner_id (an enemy, dead allowed) goes as sp.
--   owner the copy's owner_id is this side's aura of that template whose
--         source is this side's hero of that template.
--   no_xp a skill name field set to nil on the copy (its xp is the host's).
-- TASK-465 options (mod, client side):
--   zero_hps  the copy's mod_hps heals 0 (enemy HP comes from the host).
--   zero_explode  the copy's explode_range and explode_damage are 0: its
--             remove finds no one, so it deals nothing and calls no
--             achievement check (S465-1); its explode_fx still shows.
--   on        target templates the mod is made on; any other is refused.
--   caster    (TASK-668 S653-1) made only on a target whose own vis.flags
--             here carry F_SPELLCASTER (the host's pick filter); any other
--             is refused and counted as mod_not_caster.
M.SPECS = {
  mod_slow_fierymist = {game = "kr2", kind = "mod", field = {"slow", "factor"},
    lo = 0.1, hi = 1},   -- slow_factor {0.7, 0.6, 0.5} (kr2 game_templates :5870)
  mod_liquid_fire_faustus = {game = "kr3", kind = "mod", zero_dps = true},
  aura_liquid_fire_flame_faustus = {game = "kr3", kind = "copy", inert = true},
  -- TASK-340b: KRO power 1's slow upgrade (mod_power_thunder_slow, a mod_slow,
  -- 0.25 s at 0.4, kr3 game_templates :18775-18777), queued on every enemy
  -- every 0.24 s while the host's thunder runs (game_scripts :18344-18358).
  -- xthunder (TASK-429c): also on in KR1 and Frontiers while Origins' thunder
  -- content is this level's (429a, xgame_thunder.ready()), on each side.
  mod_power_thunder_slow = {game = "kr3", kind = "mod", xthunder = true},
  -- TASK-417: KRO host-only stuns and hides. The client's finders are nil
  -- (entwood clobber, kr3 game_scripts :1594-1660; paralyzing tree
  -- :15122-15180), or its copy picks its own victim at its own time (high
  -- elven timelapse, find_foremost_enemy :848-873), so its enemies kept
  -- walking or hid another one. Clobber's duration is set at the site
  -- (stun_durations {1, 2, 3}, game_templates :3972); both stuns skip
  -- bosses and F_STUN bans as the host's finders do. Timelapse (:16303)
  -- hides the target in its own queue; its level is the power's (1..3).
  mod_clobber = {game = "kr3", kind = "mod", field = {"modifier", "duration"},
    lo = 1, hi = 3, stun = true, tower = "tower_entwood"},
  mod_paralyzing_tree = {game = "kr3", kind = "mod", stun = true},
  -- lv_min (S417-2): its update reads damage_levels[m.level] {100, 135, 150}.
  mod_timelapse = {game = "kr3", kind = "mod", lv_min = 1, tower = "tower_high_elven"},
  -- TASK-360c: also in KR1 while the loader's alric set has it this level.
  soldier_sand_warrior = {game = "kr2", kind = "node", lo = 3, hi = 6},
  -- TASK-293: stampede (kr2 hero_beastmaster stampede: duration {3, 4, 5},
  -- stun_duration fts(45/75/105), game_templates :4508-4527)
  beastmaster_rhino = {game = "kr2", kind = "path", needs = {"duration"}},
  mod_beastmaster_rhino = {game = "kr2", kind = "mod", field = {"modifier", "duration"},
    lo = 0.5, hi = 4, stun = true},   -- the rhino skips bosses and F_STUN bans (S293-3)
  -- TASK-293: Bluegale's storm (kr2 game_templates :762-771, bluegale_heal_aura
  -- and bluegale_damage_aura :827-850; game_scripts bluegale_clouds :4525-4677)
  bluegale_clouds_aura = {game = "kr2", kind = "roll", max = 16},
  bluegale_heal_aura = {game = "kr2", kind = "child"},
  bluegale_damage_aura = {game = "kr2", kind = "child"},
  -- TASK-445a: the Tribal Axethrowers' totems (tower_totem.update, kr2
  -- game_scripts :2453-2521: own finder pick, own node roll, aura.level =
  -- the power's level, aura.ts = the queue tick). The client's tower made
  -- its own (KRF L13: 20 of the host's 71). A totem has no insert, so the
  -- wrap brings one (bare); the copy gets the host's level as lv (its life
  -- is duration + duration_inc * level, aura_totem.update :4395) and its ts
  -- from the tick it goes in. Its own silence and weakness (aura_totem's
  -- table.filter) are refused: the host's come as mods by enemy id, so
  -- can_do_magic (mod_silence.insert, all/scripts.lua) is the host's.
  totem_silence = {game = "kr2", kind = "copy", bare = true, lv = true, tower = "tower_totem"},
  totem_weakness = {game = "kr2", kind = "copy", bare = true, lv = true, tower = "tower_totem"},
  mod_silence_totem = {game = "kr2", kind = "mod", lv_min = 1, tower = "tower_totem"},
  mod_weakness_totem = {game = "kr2", kind = "mod", lv_min = 1, tower = "tower_totem"},
  -- TASK-445b: KRO Forest Keepers' eerie garden (soldier_forest.update, kr3
  -- game_scripts :2122-2156: find_random_enemy, the host's cached target on
  -- the client, so its copy cast its own at its own time). Its insert lays
  -- roots from pos_pi and pos_ni (:15823-15860), sent as pi and ni (pn); its
  -- life is duration + duration_inc * level (lv, power max_level 2, kr3
  -- game_templates :4101: lv_max, S445b-2). Its slow and dps (aura_apply_mod's
  -- table.filter) come as the host's mods, so the copy is inert (S445b-1):
  -- it has no render, it only lays its roots in its insert and ends at its
  -- duration, and it runs no scan of its own.
  aura_forest_eerie = {game = "kr3", kind = "copy", lv = true, lv_max = 2, pn = true,
    inert = true, tower = "tower_forest"},
  mod_forest_eerie_slow = {game = "kr3", kind = "mod", lv_min = 1, lv_max = 2,
    tower = "tower_forest"},
  mod_forest_eerie_dps = {game = "kr3", kind = "mod", lv_min = 1, lv_max = 2,
    zero_dps = true, tower = "tower_forest"},
  -- TASK-445b: KRF monkey god's palm (melee attacks[5], kr2 game_templates
  -- :9407-9417, mod :9457-9478). Only the host's hero level_up(initial) turns
  -- the attack on and writes its silence (modifier.duration 5/10/15, kr2
  -- game_scripts :17938-17948), so the client made none: its copies stayed
  -- silenced by a totem the palm removes (remove_banned) and never showed its
  -- own silence. Its stun is the host's mod_shock_and_awe (combat_events tpm).
  mod_monkey_god_palm = {game = "kr2", kind = "mod", field = {"modifier", "duration"},
    lo = 5, hi = 15},
  -- TASK-443n: slows a KRF hero's aura or stomp puts on host enemies with the
  -- host's own picks. The crab's water bomb payload aura_slow_water_bomb
  -- (aura_apply_mod: table.filter, kr2 game_templates :7203-7215; its
  -- duration and factor come from hero_crab.level_up(initial), which the
  -- client's hero copy runs with the host's hsk). The giant's stomp,
  -- mod_giant_slow on every stomped enemy (kr2 game_scripts do_stomp
  -- :11485-11504, duration 1 and factor 0.5 in its template :4061-4063).
  -- The client's own (its bomb copy's aura) are refused at the insert.
  mod_slow_water_bomb = {game = "kr2", kind = "mod", field = {"slow", "factor"},
    lo = 0.1, hi = 1},   -- shouldercannon slow_factor {0.6, 0.5, 0.4} (GT :7023)
  mod_giant_slow = {game = "kr2", kind = "mod"},
  -- TASK-443n2: KRF hero visuals the client never made (its hero copy's
  -- finders are nil, or the maker is host only). kr2 = 2026 game_scripts /
  -- game_templates line numbers.
  -- The crab's shell: hero_crab.on_damage (host only) sets invuln.pending,
  -- its update queues aura_crab_invuln with ts and source (:15796-15811).
  -- No insert; its update follows the hero and fades (:15947-15980).
  aura_crab_invuln = {game = "kr2", kind = "copy", bare = true, hero = "hero_crab"},
  -- The alien's ship (:13470-13477, targets from host finders) and drone
  -- (:13508-13514, target_id; duration from level_up(initial) :13341-13351).
  -- The ship's update eats its targets (damage cleared here, their deaths
  -- are the host's die events), so the copy has none. The drone follows its
  -- target. TASK-443m: its jumps (find_random_enemy, :13660-13683, every
  -- switch_targets_every and when its target dies) come as picks; its end
  -- (disappear_long on sprite 2, :13717-13720) ends the copy (duration 0).
  -- tid_dead (TASK-443d): the alien picks the target at its anim start and
  -- queues the drone fts(34) later (:13491-13512); a target dead by then is
  -- still the host drone's, which waits 0.3 s on it, then jumps (:13675).
  alien_abduction_ship = {game = "kr2", kind = "copy", bare = true, targets = true},
  alien_purification_drone = {game = "kr2", kind = "copy", bare = true, tid = true,
    tid_dead = true, needs = {"duration"}, pick = true, wait = true,
    ends = {sprite = 2, name = "disappear_long"}, end_set = {{{"duration"}, 0}}},
  -- TASK-443m: the voodoo witch's skulls (mod_voodoo_witch_skull_spawn
  -- :18577-18605 queues one, owner its skull aura, spawner the dead enemy;
  -- voodoo_witch_skull.update :18610-18775 orbits by the aura's rot_dest and
  -- shoots or sacrifices on find_nearest_enemy picks). Its shots and its
  -- sacrifice come as picks (the bolts are the host's proj); its end (sprite
  -- 1 hidden, :18763) sets max_shots 0 and sacrifice off. The sacrifice's xp
  -- is the host's: the copy's xp_from_skill is nil.
  voodoo_witch_skull = {game = "kr2", kind = "copy", bare = true, pick = true, sp = true,
    owner = {aura = "voodoo_witch_skull_aura", hero = "hero_voodoo_witch"},
    no_xp = {"sacrifice", "xp_from_skill"}, ends = {sprite = 1, hidden = true},
    end_set = {{{"max_shots"}, 0}, {{"sacrifice", "disabled"}, true}}},
  -- The pirate's kraken (:11958-11978): kraken_aura (aura_apply_mod; its
  -- insert lays decal_kraken :12087-12096) holds enemies with mod_stun_kraken,
  -- whose insert reads its source aura (:14238-14278); kraken_aura_slow
  -- (no render) slows them. The copy is inert, the host's mods come by id.
  kraken_aura = {game = "kr2", kind = "copy", inert = true},
  mod_stun_kraken = {game = "kr2", kind = "mod", stun = true, src = "kraken_aura"},
  mod_slow_kraken = {game = "kr2", kind = "mod"},
  -- The dracolich's plague carriers (:16368-16380): pos, path, subpath,
  -- node, dir and delay set before the queue (delay 0 + fts(1..3) a carrier,
  -- count {6, 8, 10}: under 1 s). Its walk rolls its own wiggle; its damage
  -- is a host finder (nil here), so the copy draws only.
  dracolich_plague_carrier = {game = "kr2", kind = "path", needs = {"aura", "duration"},
    pos = true, dir = true, dl = 1},
  -- The voodoo witch's magic (:18459-18488, host finder picks) and her death
  -- aura's slow (:18827-18836; finder nil here, sprite by target size, its
  -- factor from level_up(initial) {0.9, 0.8, 0.7} :18325-18330).
  mod_voodoo_witch_magic = {game = "kr2", kind = "mod"},
  mod_voodoo_witch_magic_slow = {game = "kr2", kind = "mod"},
  mod_voodoo_witch_aura_slow = {game = "kr2", kind = "mod", field = {"slow", "factor"},
    lo = 0.1, hi = 1, size = true},
  -- TASK-465: KRO twilight casters' mods on host enemies. Their makers'
  -- finders are nil on the client, so the copies never cast them (their stands
  -- are combat_events ecast). kr3 game_scripts / game_templates lines. Makers
  -- set no level (component level 1), so lv 1 only.
  -- Evoker heal (:10889-10895, a mod_hps 16 HP each 0.2 s for 1 s,
  -- GT :18152-18160): drawn here, its heal zeroed (enemy HP is the host's).
  mod_twilight_evoker_heal = {game = "kr3", kind = "mod", lv_min = 1, lv_max = 1,
    zero_hps = true},
  -- Scourger lash (:10567-10572, each loop on each enemy in 75 px): x1.4
  -- max_speed and x2 damage_factor for 5 s (insert :17537-17557), so the
  -- lashed copies walk as fast as the host's.
  mod_twilight_scourger_lash = {game = "kr3", kind = "mod", lv_min = 1, lv_max = 1},
  -- Avenger last service (:10441-10446, duration -1, mod_track_target): its
  -- remove at the target's death shows the explosion (:17478-17532). Its
  -- range and damage are 0 here (GT :18000-18001 ship 60 and 80): no damage
  -- and no AC:inc_check("LAST_SERVICE") (:17517-17519) on this side (S465-1).
  mod_twilight_avenger_last_service = {game = "kr3", kind = "mod", lv_min = 1, lv_max = 1,
    zero_explode = true},
  -- Heretic consume, on the heretic itself (:11074-11080): x1.9 speed, flying
  -- walk angles and ranged.attacks[1].disabled for 3 s (:17624-17640). Its
  -- insert indexes target.ranged.attacks[1], so only on a heretic (`on`).
  mod_twilight_heretic_consume = {game = "kr3", kind = "mod", lv_min = 1, lv_max = 1,
    on = {enemy_twilight_heretic = true}},
  -- W15C (TASK-275 20261222-205357 KRO L17, 37 of 86 split rows): the
  -- bloodsydian warlock's convert (enemy_bloodsydian_warlock.update, kr3
  -- game_scripts :11888-11963; Bram's the same, GT :14511-14516) queues
  -- mod_bloodsydian_warlock on gnolls U.find_enemies_in_range finds, nil
  -- here, so its copies walked on 60+ px while the host's stood converting.
  -- Its update (:17929-17995): stun_inc, hide, wait 1.5 s, then the eat and
  -- the spawn (the host's death and enemy_gnoll_bloodsydian come as usual;
  -- this side's damage and enemy inserts never run). No insert (bare, GT
  -- :18297-18306), no level set (component 1); only the gnolls of its
  -- allowed_templates (GT :13012-13015).
  mod_bloodsydian_warlock = {game = "kr3", kind = "mod", bare = true, lv_min = 1, lv_max = 1,
    on = {enemy_gnoll_burner = true, enemy_gnoll_reaver = true}},
  -- TASK-485: two tower mods whose maker's finder is nil on the client, so
  -- it showed none (host 42 / client 0, host 20 / client 0).
  -- KR1 tesla overcharge: tower_tesla.update queues aura_tesla_overcharge
  -- after each shot (kr1 game_scripts.lua:902-910); its update puts
  -- mod_tesla_overcharge on each enemy U.find_enemies_in_range finds
  -- (:7278-7305). A mod_track_target (game_templates.lua:9872-9887): its
  -- insert names the sprite by the target's size. The aura sets no level
  -- (component level 1); its damage reaches this side as the host's hp.
  -- Thor makes it too: chainlightning at level 1 (:8410-8416), thunderclap
  -- at its skill level 1..3 (:8504-8516, steps GT:4771-4775), so lv 1..3.
  -- Nothing in the mod reads its level but mod_lifecycle (as on the host).
  mod_tesla_overcharge = {game = "kr1", kind = "mod", lv_min = 1, lv_max = 3,
    tower = "tower_tesla"},
  -- KRO druid sylvan curse: druid_shooter_sylvan.update queues
  -- mod_druid_sylvan on the first enemy its finder picks, level = the sylvan
  -- power 1..3 (kr3 game_scripts :1235-1268, filter :1248-1251; game_templates
  -- :3852-3856). It has no insert (bare, GT :17126-17152). Its update draws
  -- the curse and makes rays on its target's hp loss through
  -- U.find_enemies_in_range (:15052-15114), nil on this side, so the copy
  -- only draws; the host's rays and damage come as proj and hp.
  mod_druid_sylvan = {game = "kr3", kind = "mod", bare = true, lv_min = 1,
    tower = "tower_druid"},
  -- TASK-653: KRO wild magus ward. tower_wild_magus.update picks casters
  -- with a filtered U.find_foremost_enemy (F_SPELLCASTER and can_do_magic,
  -- kr3 game_scripts :658-660) and queues mod_ward on up to target_count
  -- {1, 3, 6} of the list (GT :3388-3392), level = the ward power 1..3
  -- (:679-684). The client's finder gives one cached target per tower, so
  -- its copy never cast (host 11 / client 0). mod_silence.insert silences
  -- the copy as the host's (kr3 GT :16971-16990); its remove_banned clears
  -- the same listed mods. Abroad only while the kr3 loader holds mod_ward
  -- in modifier_names (xtower_live, S484-1). caster (S653-1): the host's
  -- filter's flag; can_do_magic is not checked (the host reads it at the
  -- pick, a cast_time before the queue). Abroad, KR1 casters carry the flag
  -- on both machines (TASK-676 xgame_buffs).
  mod_ward = {game = "kr3", kind = "mod", lv_min = 1, tower = "tower_wild_magus",
    caster = true},
  -- TASK-674: KRF archmage twister. tower_archmage.update casts it on the
  -- foremost enemy its filtered finder takes (kr2 game_scripts :3214-3252:
  -- nav pi/spi/ni and pos set before the queue, aura.level = the twister
  -- power 1..3). The client's finder gave its copy one cached target per
  -- tower (the bolt's), so it cast late or not at all (run 22-4: 18 / 12);
  -- target_sync mutes that cast (M.cast_muted) while this spec is on. The
  -- copy walks the host's nodes (the same walk, it ends as the host's); its
  -- pick-ups are the host's tw die events (TASK-489), its own finder is nil.
  -- ni_in: the node must be on the subpath here (the host's node_pos read it).
  -- npos: the copy starts at P:node_pos(pi, spi, ni) as the host's does (:3249),
  -- so its walk stays the honest one (S674-1). subs: the walk switches spi 2/3,
  -- reads subpath 1, terrains[pi] and invalid_ranges[pi] (:4105-4124, S674-2).
  twister = {game = "kr2", kind = "path", npos = true, subs = 3, lv = true, lv_min = 1,
    ni_in = true, tower = "tower_archmage"},
}
-- Copy templates a mod spec names as its `src` (TASK-443n2): kept on the client.
M.SRC_OF = {}
for _, spec in pairs(M.SPECS) do
  if spec.src then M.SRC_OF[spec.src] = true end
end
M.VERBS = {mod = true, copy = true, path = true, tpl = true, roll = true,   -- node: the spawn
  pick = true}
M.ROLL_ABS = 10000            -- a recorded U.frandom value (angles, radii, waits)
M.ROLL_BURST = 12             -- client: storm copies at once, and a second (S293-1): each
M.ROLL_PER_S = 2              -- makes 18 decals for 10 s. A Bluegale casts every 5 s
                              -- (KRF GT :11537-11543) and L18's late waves bring about 10.
-- kr1 all/constants.lua (the same in KRF): F_BOSS 32, F_STUN 4194304,
-- F_SPELLCASTER 2^31 (:240).
M.F_BOSS, M.F_STUN, M.F_SPELLCASTER = 32, 4194304, 2147483648
-- U.frandom record (host) or replay (client) per coroutine of a roll
-- template's update: {mode, rolls, i, this, sent}. Weak keys: a removed
-- entity's coroutine never returns.
M._co = setmetatable({}, {__mode = "k"})
-- Template numbers the host's hero level_up(initial) writes (TASK-293), by
-- template: the field path and its range. kr2 game_scripts: consecrate
-- :13819-13826 (duration {6, 10, 14}, extra_damage {0.15, 0.2, 0.25},
-- game_templates :5527-5537), roar of fury :17373-17380 (extra_damage
-- {0.25, 0.5, 0.75}, :8817), stampede :12668-12680.
M.TEMPLATE_FIELDS = {
  mod_priest_consecrate = {game = "kr2", fields = {
    {path = {"modifier", "duration"}, lo = 1, hi = 30},
    {path = {"extra_damage"}, lo = 0, hi = 2}}},
  mod_minotaur_roaroffury = {game = "kr2", fields = {
    {path = {"extra_damage"}, lo = 0, hi = 2}}},
  beastmaster_rhino = {game = "kr2", fields = {
    {path = {"duration"}, lo = 1, hi = 10}}},
}
M.MAX_PATH_INDEX = 64         -- path and subpath numbers in a path event
M.MAX_NODE = 100000
-- Held vmr events (TASK-445b): an eerie garden sends 2 mod events each
-- fts(5) (12 a second), a totem one each 0.3 s, a mist 6 a second; at a host
-- lead of 5 s that was the old 64. 256 holds about 20 s of the busiest.
M.MAX_HELD = 256
M.MAX_IDS = 64                -- ids in one mod event (the host splits a larger tick)
M.MAX_SRC_COPIES = 8          -- client: copies kept as `src` sources (TASK-443n2; a
                              -- kraken lives 3 s, the pirate's cooldown is 16 s)
M.MAX_PICKERS = 16            -- pick copies tracked a side (TASK-443m: a drone, and
                              -- skull_count {3, 4, 5} skulls a witch, kr2 GT :8409)
M.PICK_WAIT_TICKS = 15        -- client: a drone copy waits this long for the host's pick
M.MAX_SENT_LIVE = 4096        -- host: (mod, enemy) pairs tracked for the level-end "sent"
M.MAX_BATCHES = 64            -- host: mod batches waiting for the end of the tick
M.MAX_LEVEL = 3
-- A host id (TASK-490): an honest host passes 99999 in long levels; every
-- client lookup by one needs a _host_spawned copy (host_enemy, host_body,
-- the spawner, pick_take).
M.MAX_HOST_ID = 2147483647
M.COORD_MAX = 4096
M.MAX_TICK = 100000000
M.BUDGET_BURST = 512          -- client: mods made at once ...
M.BUDGET_PER_S = 512          -- ... and a second on this side's clock (a mist
                              -- cycle is fts(5): 30 enemies in it are 180 a second)
M.COPY_BURST = 36             -- client: draw-only copies at once (two level-3 bullets,
M.COPY_PER_S = 8              -- 18 flames each) and a second (a flame each 0.25 s;
                              -- each lives 6 s: at most 36 + 48 live, S275c-1)
M.PN_BURST = 12               -- client: path-node copies (eerie gardens, up to 15
M.PN_PER_S = 1                -- roots each) at once and a second, their own budget
                              -- (S445b-1): a Forest Keeper casts every 16 s, 2 a tower
M.LOG_MAX = 12                -- info lines per level entry, then debug

local function whole(v, lo, hi)
  return type(v) == "number" and v == math.floor(v) and v >= lo and v <= hi
end

local function finite_in(v, lo, hi)
  return type(v) == "number" and v == v and v >= lo and v <= hi
end

-- True while 429a's thunder templates are the running game's this level.
local function xthunder_ready()
  local xt = package.loaded["mod.content.xgame_thunder"]
  if type(xt) ~= "table" or type(xt.ready) ~= "function" then return false end
  local ok, ready = pcall(xt.ready)
  return ok and ready == true
end

-- The content loaders, one per source game (TASK-446: the Frontiers module
-- first, then each instance, e.g. KR1's for Gerald in a KRF level), or {}.
local function xgame_loaders()
  local m = package.loaded["mod.content.xgame_loader"]
  if type(m) ~= "table" or type(m.instances) ~= "function" then return {} end
  local ok, list = pcall(m.instances)
  return ok and type(list) == "table" and list or {}
end

-- True while a content set of an enabled loader whose game is the spec's
-- (TASK-360c) has `tmpl` in this side's db this level (set_names: copied and
-- still there; TASK-360a, e.g. Alric in KR1). Every loader is asked
-- (TASK-446), never one picked by a packet value (S446 checklist item 8).
local function xset_live(tmpl, game)
  for _, l in ipairs(xgame_loaders()) do
    if type(l) == "table" and l.enabled == true and l.GAME == game
        and type(l.set_list) == "function" and type(l.set_names) == "function" then
      local ok, live = pcall(function()
        for _, set in ipairs(l.set_list()) do
          -- w14e: a renamed hero (kr1__hero_alleria) is listed by its bare
          -- name; the bare name is then the running game's own template,
          -- the live one is the renamed key.
          local ren = type(l.set_live_names) == "function" and l.set_live_names(set) or {}
          for _, name in ipairs(l.set_names(set)) do
            if (ren[name] or name) == tmpl then return true end
          end
        end
        return false
      end)
      if ok and live == true then return true end
    end
  end
  return false
end

-- TASK-484: true while an enabled loader whose game is `game` has the tower
-- template `tower` (the spec's own literal, never a packet value) live this
-- level (tower_names: copied and still there) and this side's db has `tmpl`.
-- S484-1 (TASK-487): that same loader also copied `tmpl` and still holds it
-- (modifier_names, as xset_live's set_names), so a spec template that
-- shares a name with a native template of the running game never takes the
-- host's lv / v. Every loader is asked, as xset_live.
local function xtower_live(tmpl, tower, game)
  local E = package.loaded["entity_db"]
  local db = type(E) == "table" and E.entities or nil
  if type(tower) ~= "string" or type(db) ~= "table" or type(db[tmpl]) ~= "table" then
    return false
  end
  for _, l in ipairs(xgame_loaders()) do
    if type(l) == "table" and l.enabled == true and l.GAME == game
        and type(l.tower_names) == "function" and type(l.modifier_names) == "function" then
      local ok, live = pcall(function()
        local held = false
        for _, name in ipairs(l.modifier_names()) do
          if name == tmpl then held = true end
        end
        if not held then return false end
        for _, name in ipairs(l.tower_names()) do
          if name == tower then return true end
        end
        return false
      end)
      if ok and live == true then return true end
    end
  end
  return false
end

-- TASK-704: a loader's own TAG ("kr1__", "kro__", "krf__"), or nil.
local function tag_of(l)
  local tag = type(l) == "table" and l.TAG or nil
  if type(tag) ~= "string" or #tag < 3 or tag:sub(-2) ~= "__" then return nil end
  return tag
end

-- TASK-704: the names a source template `name` of `game` may have in the
-- running game's db when that game has its own of the name (a stage hero
-- clash: KR1 Alleria in an Origins level): TAG .. name (kr1__hero_alleria)
-- and name .. "__" .. source (a port's template_tags, xgame_loader
-- tagged_template). Only loaders' own TAGs, never a packet value.
local function tag_forms(name, game)
  local out = {}
  for _, l in ipairs(xgame_loaders()) do
    local tag = tag_of(l)
    if tag and l.GAME == game then
      out[#out + 1] = tag .. name
      out[#out + 1] = name .. "__" .. tag:sub(1, -3)
    end
  end
  return out
end

-- TASK-704: the entry of `tbl` (SPECS, TEMPLATE_FIELDS) a loader-tagged
-- name stands for: its untagged name's, when that entry's game is the
-- tagging loader's and not the running game. nil for any other name.
local function untag(tmpl, tbl)
  local running = rawget(_G, "KR_GAME")
  for _, l in ipairs(xgame_loaders()) do
    local tag = tag_of(l)
    if tag and l.GAME ~= running then
      local suffix, base = "__" .. tag:sub(1, -3), nil
      if #tmpl > #tag and tmpl:sub(1, #tag) == tag then
        base = tmpl:sub(#tag + 1)
      elseif #tmpl > #suffix and tmpl:sub(-#suffix) == suffix then
        base = tmpl:sub(1, -#suffix - 1)
      end
      local t = base and tbl[base] or nil
      if type(t) == "table" and t.game == l.GAME then return t end
    end
  end
  return nil
end

local function spec_on(tmpl)
  local spec = type(tmpl) == "string" and M.SPECS[tmpl] or nil
  if spec and rawget(_G, "KR_GAME") == spec.game then return spec end
  if spec and spec.xthunder and xthunder_ready() then return spec end
  if spec and xset_live(tmpl, spec.game) then return spec end
  if spec and spec.tower and xtower_live(tmpl, spec.tower, spec.game) then return spec end
  if spec or type(tmpl) ~= "string" then return nil end
  -- TASK-704: a tagged copy is on only while its loader holds that name live.
  spec = untag(tmpl, M.SPECS)
  if spec and xset_live(tmpl, spec.game) then return spec end
  if spec and spec.tower and xtower_live(tmpl, spec.tower, spec.game) then return spec end
  return nil
end

-- TASK-704: the name this side's db has for the source template `base` of
-- `game` this level (a spec's hero option): base in that game, or held live
-- by a loader; else a tagged form a loader holds live; else base.
function M.live_name(base, game)
  if type(base) ~= "string" or rawget(_G, "KR_GAME") == game or xset_live(base, game) then
    return base
  end
  for _, n in ipairs(tag_forms(base, game)) do
    if xset_live(n, game) then return n end
  end
  return base
end

-- TASK-674: true while this side mirrors `tmpl` (target_sync's cast mute).
function M.spec_live(tmpl)
  return spec_on(tmpl) ~= nil
end

local function tpl_on(tmpl)
  local t = type(tmpl) == "string" and M.TEMPLATE_FIELDS[tmpl] or nil
  if t and rawget(_G, "KR_GAME") == t.game then return t end
  if t and xset_live(tmpl, t.game) then return t end   -- TASK-443n (360c note 1)
  if t or type(tmpl) ~= "string" then return nil end
  t = untag(tmpl, M.TEMPLATE_FIELDS)   -- TASK-704
  if t and xset_live(tmpl, t.game) then return t end
  return nil
end

-- TASK-704: a SPECS / TEMPLATE_FIELDS name and the tagged forms its game's
-- loaders could give it here (the ones this side's db has are wrapped/sent).
local function spec_names(name, game)
  local out = {name}
  for _, n in ipairs(tag_forms(name, game)) do out[#out + 1] = n end
  return out
end

local function new_state()
  return {held = {}, batch = {}, batch_keys = {}, last_tick = nil, log_n = 0, n = {},
    tpl_sent = {}, sent_live = {}, sent_live_n = 0, srcs = {}, pickers = {}, picks = {}, fin_wait = {},
    budget = {mod = {n = M.BUDGET_BURST, ts = nil}, copy = {n = M.COPY_BURST, ts = nil},
      roll = {n = M.ROLL_BURST, ts = nil}, pn = {n = M.PN_BURST, ts = nil}}}
end

local function state(ce)
  local s = ce._vm
  if type(s) ~= "table" then
    s = new_state()
    ce._vm = s
  end
  return s
end

local function count(s, key, by)
  s.n[key] = (s.n[key] or 0) + (by or 1)
end

local function say(s, fmt, ...)
  s.log_n = s.log_n + 1
  local out = s.log_n <= M.LOG_MAX and log.info or log.debug
  out(fmt, ...)
end

local function get_field(e, path)
  local t = e
  for i = 1, #path - 1 do
    t = type(t) == "table" and t[path[i]] or nil
  end
  return type(t) == "table" and t[path[#path]] or nil, t
end

--------------------------------------------------------------------------------
-- Level entry and totals
--------------------------------------------------------------------------------

function M.log_total(ce, reason)
  local s = ce._vm
  if type(s) ~= "table" or s.logged then return end
  local keys = {}
  for k in pairs(s.n) do keys[#keys + 1] = k end
  if #keys == 0 then return end
  table.sort(keys)
  local parts = {}
  for _, k in ipairs(keys) do parts[#parts + 1] = k .. "=" .. s.n[k] end
  s.logged = true
  log.info("[VISUAL_MIRROR] %s level end (%s): %s", ce._is_host and "host" or "client",
    tostring(reason), table.concat(parts, " "))
end

function M.reset(ce, reason)
  M.log_total(ce, reason)
  ce._vm = new_state()
  M._co = setmetatable({}, {__mode = "k"})   -- no coroutine outlives its level (N-293)
end

--------------------------------------------------------------------------------
-- Host
--------------------------------------------------------------------------------

local function host_mod(ce, s, spec, this, store)
  local m = this.modifier
  local target = type(m) == "table" and store.entities[m.target_id] or nil
  if type(target) ~= "table" or not target.enemy or not whole(target.id, 1, M.MAX_HOST_ID) then
    count(s, "mod_not_enemy")
    return
  end
  local v = nil
  if spec.field then
    v = get_field(this, spec.field)
    if not finite_in(v, spec.lo, spec.hi) then
      count(s, "mod_bad_value")
      return
    end
  end
  local lv = m.level
  if not whole(lv, spec.lv_min or 0, M.MAX_LEVEL) then
    count(s, "mod_bad_level")
    return
  end
  local k = store.tick
  local key = this.template_name .. "|" .. tostring(v) .. "|" .. lv .. "|" .. k
  local b = s.batch[key]
  if b == nil then
    if #s.batch_keys >= M.MAX_BATCHES then
      count(s, "mod_batch_full")
      return
    end
    b = {tmpl = this.template_name, v = v, lv = lv, k = k, ids = {}, has = {}}
    s.batch[key] = b
    s.batch_keys[#s.batch_keys + 1] = key
  end
  if b.has[target.id] then return end   -- two auras on one enemy in a tick
  b.has[target.id] = true
  b.ids[#b.ids + 1] = target.id
  -- TASK-662: a refresh (the game's mod_lifecycle drops the new entity and resets the
  -- old one, all/systems.lua:611) still goes out above, but the level-end "sent"
  -- counts entities: first send per live (template, enemy, level) only.
  local tmpl = this.template_name
  local lkey = tmpl .. "|" .. target.id
  local prev = s.sent_live[lkey]
  if prev ~= nil and prev.lv == lv and prev.e ~= this
      and (store.entities[prev.e.id] == prev.e or store.tick - prev.k <= 1) then
    count(s, "mod_refresh:" .. tmpl)
    return
  end
  if prev == nil then
    if s.sent_live_n >= M.MAX_SENT_LIVE then
      for key, p in pairs(s.sent_live) do   -- sweep the gone ones
        if store.entities[p.e.id] ~= p.e and store.tick - p.k > 1 then
          s.sent_live[key] = nil
          s.sent_live_n = s.sent_live_n - 1
        end
      end
    end
    if s.sent_live_n < M.MAX_SENT_LIVE then s.sent_live_n = s.sent_live_n + 1
    else lkey = nil end   -- full of live ones: count it, don't track it
  end
  if lkey then s.sent_live[lkey] = {e = this, lv = lv, k = k} end
  count(s, "mod_sent:" .. tmpl)
end

local function host_copy(ce, s, spec, this, store)
  local pos = this.pos
  if type(pos) ~= "table" or not finite_in(pos.x, -M.COORD_MAX, M.COORD_MAX)
      or not finite_in(pos.y, -M.COORD_MAX, M.COORD_MAX) then
    count(s, "copy_bad_pos")
    return
  end
  -- TASK-445a: the totem's level (its life); the client checks it.
  local lv = spec.lv and type(this.aura) == "table" and this.aura.level or nil
  -- TASK-445b: the eerie garden's path node (its roots).
  local pi, ni = nil, nil
  if spec.pn then
    pi, ni = this.pos_pi, this.pos_ni
    if not whole(pi, 1, M.MAX_PATH_INDEX) or not whole(ni, -M.MAX_NODE, M.MAX_NODE) then
      count(s, "copy_bad_node")
      return
    end
  end
  -- TASK-443n2: the alien drone's target, a host enemy.
  local tid = nil
  if spec.tid then
    tid = this.target_id
    local t = whole(tid, 1, M.MAX_HOST_ID) and store.entities[tid] or nil
    if type(t) ~= "table" or not t.enemy then
      count(s, "copy_bad_tid")
      return
    end
  end
  -- TASK-443m: the skull's spawner, a host enemy (dead: it spawns from one).
  local sp = nil
  if spec.sp then
    sp = this.spawner_id
    local t = whole(sp, 1, M.MAX_HOST_ID) and store.entities[sp] or nil
    if type(t) ~= "table" or not t.enemy then
      count(s, "copy_bad_sp")
      return
    end
  end
  -- TASK-443m: its id names it in its picks; tracked for its end.
  local hid = nil
  if spec.pick then
    hid = this.id
    if not whole(hid, 1, M.MAX_HOST_ID) then
      count(s, "copy_bad_hid")
      return
    end
    local list = s.pickers
    if not this._mp_vm_pick then   -- once an entity
      if #list >= M.MAX_PICKERS then
        count(s, "pick_host_full")
        return
      end
      this._mp_vm_pick, this._mp_vm_at = true, store.tick
      list[#list + 1] = this
    end
  end
  ce.push_event({t = "vmr", s = "copy", tmpl = this.template_name, x = math.floor(pos.x),
    y = math.floor(pos.y), lv = lv, pi = pi, ni = ni, tid = tid, sp = sp, hid = hid,
    k = store.tick})
  count(s, "copy_sent:" .. this.template_name)
end

-- Host (TASK-443m): a pick copy's own finder found `result` (target_sync's
-- host finder hooks call this). Sent at this tick: the copy's same call
-- returns it here one tick later.
function M.host_pick(this, result, store)
  local ce = package.loaded["mod.hooks.combat_events"]
  local spec = type(this) == "table" and spec_on(this.template_name) or nil
  if not spec or not spec.pick or type(ce) ~= "table" or not ce._mp_active or not ce._is_host
      or not this._mp_vm_pick or type(store) ~= "table" or type(store.tick) ~= "number" then
    return
  end
  local s = state(ce)
  if type(result) ~= "table" or not result.enemy or not whole(result.id, 1, M.MAX_HOST_ID) then
    count(s, "pick_not_enemy")
    return
  end
  ce.push_event({t = "vmr", s = "pick", tmpl = this.template_name, hid = this.id,
    tid = result.id, k = store.tick})
  count(s, "pick_sent:" .. this.template_name)
end

-- True when the host entity shows its spec's end: a sprite's name, or hidden.
local function at_end(spec, e)
  local sp = type(e.render) == "table" and e.render.sprites or nil
  local s1 = type(sp) == "table" and sp[spec.ends.sprite] or nil
  if type(s1) ~= "table" then return false end
  if spec.ends.hidden then return s1.hidden == true end
  return s1.name == spec.ends.name
end

-- Host, each health pass: a tracked pick copy that reached its end, or left
-- the store after it was in, goes as {hid, fin}. One queued and never in
-- (its insert said no) is dropped after a tick.
local function host_ends(ce, s, store)
  local list, keep = s.pickers, {}
  for i = 1, #list do
    local e = list[i]
    local spec = spec_on(e.template_name)
    local inside = store.entities[e.id] == e
    if inside then e._mp_vm_seen = true end
    if spec and spec.ends and ((inside and at_end(spec, e)) or (not inside and e._mp_vm_seen)) then
      ce.push_event({t = "vmr", s = "pick", tmpl = e.template_name, hid = e.id, fin = true,
        k = store.tick})
      count(s, "pick_end_sent:" .. e.template_name)
    elseif inside or (not e._mp_vm_seen and store.tick - (e._mp_vm_at or 0) <= 1) then
      keep[#keep + 1] = e
    end
  end
  s.pickers = keep
end

-- Host: a path summon as its script queued it (nav set before the queue).
local function host_path(ce, s, spec, this, store)
  local nav = this.nav_path
  if type(nav) ~= "table" or not whole(nav.pi, 1, M.MAX_PATH_INDEX)
      or not whole(nav.spi, 1, M.MAX_PATH_INDEX) or not whole(nav.ni, -M.MAX_NODE, M.MAX_NODE) then
    count(s, "path_bad_nav")
    return
  end
  -- TASK-443n2: the plague carrier's spot, direction and delay.
  local x, y, dir, dl = nil, nil, nil, nil
  if spec.pos then
    local pos = this.pos
    if type(pos) ~= "table" or not finite_in(pos.x, -M.COORD_MAX, M.COORD_MAX)
        or not finite_in(pos.y, -M.COORD_MAX, M.COORD_MAX) then
      count(s, "path_bad_pos")
      return
    end
    x, y = math.floor(pos.x), math.floor(pos.y)
  end
  if spec.dir then
    dir = nav.dir
    if dir ~= 1 and dir ~= -1 then
      count(s, "path_bad_dir")
      return
    end
  end
  if spec.dl then
    dl = this.delay or 0
    if not finite_in(dl, 0, spec.dl) then
      count(s, "path_bad_delay")
      return
    end
  end
  local lv = nil
  if spec.lv then   -- TASK-674: the twister's power level
    lv = type(this.aura) == "table" and this.aura.level or nil
    if not whole(lv, spec.lv_min or 1, spec.lv_max or M.MAX_LEVEL) then
      count(s, "path_bad_lv")
      return
    end
  end
  ce.push_event({t = "vmr", s = "path", tmpl = this.template_name, pi = nav.pi, spi = nav.spi,
    ni = nav.ni, x = x, y = y, dir = dir, dl = dl, lv = lv, k = store.tick})
  count(s, "path_sent:" .. this.template_name)
end

-- Host: a roll template's child is queued from its update: the rolls it
-- has drawn so far go out with its spot, once.
local function host_roll(ce, s, store)
  local co = coroutine.running()
  local st = co and M._co[co] or nil
  if type(st) ~= "table" or st.mode ~= "rec" or st.sent then return end
  st.sent = true
  if type(st.tmpl) ~= "string" or not finite_in(st.x, -M.COORD_MAX, M.COORD_MAX)
      or not finite_in(st.y, -M.COORD_MAX, M.COORD_MAX) or #st.rolls < 1 then
    count(s, "roll_bad")
    return
  end
  local r = {}
  for i = 1, #st.rolls do r[i] = st.rolls[i] end
  -- Its first update runs in the tick it went in, so its queue tick is
  -- tick - 1 (as tpm, combat_events tpm_host_sent): the copy goes in when
  -- the host's did.
  ce.push_event({t = "vmr", s = "roll", tmpl = st.tmpl, x = st.x, y = st.y, r = r,
    k = store.tick - 1})
  count(s, "roll_sent:" .. st.tmpl)
end

-- Host: each TEMPLATE_FIELDS number this side has, the first time in a
-- level and when it changes.
local function host_templates(ce, s, store)
  local E = package.loaded["entity_db"]
  local ents = type(E) == "table" and E.entities or nil
  if type(ents) ~= "table" then return end
  local names = {}
  for base, t0 in pairs(M.TEMPLATE_FIELDS) do   -- TASK-704: tagged forms too
    for _, n in ipairs(spec_names(base, t0.game)) do names[#names + 1] = n end
  end
  for _, name in ipairs(names) do
    local t = tpl_on(name)
    local tpl = t and ents[name] or nil
    if type(tpl) == "table" then
      for i, f in ipairs(t.fields) do
        local v = get_field(tpl, f.path)
        local key = name .. "|" .. i
        if finite_in(v, f.lo, f.hi) and s.tpl_sent[key] ~= v then
          s.tpl_sent[key] = v
          ce.push_event({t = "vmr", s = "tpl", tmpl = name, f = i, v = v, k = store.tick})
          count(s, "tpl_sent")
          say(s, "[VISUAL_MIRROR] host %s.%s = %s sent", name, table.concat(f.path, "."),
            tostring(v))
        end
      end
    end
  end
end

-- Host, at the end of each health pass: template numbers, then this tick's
-- mod batches go out.
function M.host_after_health(ce, store)
  local s = ce._vm
  if not ce._is_host or type(s) ~= "table" then return end
  if type(store) == "table" and type(store.tick) == "number" then
    host_templates(ce, s, store)
    if #s.pickers > 0 then host_ends(ce, s, store) end   -- TASK-443m
  end
  if #s.batch_keys == 0 then return end
  for _, key in ipairs(s.batch_keys) do
    local b = s.batch[key]
    for i = 1, #b.ids, M.MAX_IDS do
      local ids = {}
      for j = i, math.min(#b.ids, i + M.MAX_IDS - 1) do ids[#ids + 1] = b.ids[j] end
      ce.push_event({t = "vmr", s = "mod", tmpl = b.tmpl, v = b.v,
        lv = b.lv ~= 1 and b.lv or nil, ids = ids, k = b.k})
      count(s, "mod_events")
    end
  end
  s.batch, s.batch_keys = {}, {}
end

--------------------------------------------------------------------------------
-- Both sides: the insert wrap
--------------------------------------------------------------------------------

-- The listed entity and the combat_events module when this side is in a
-- game of the template's, else nil.
local function listed(this, store)
  local ce = package.loaded["mod.hooks.combat_events"]
  local spec = type(this) == "table" and spec_on(this.template_name) or nil
  if not spec or type(ce) ~= "table" or not ce._mp_active or type(store) ~= "table" then
    return nil
  end
  return spec, ce
end

-- Both sides: the insert of a `node` template. Its own roll is replaced by
-- the host's offset; the host records the game's own roll when it had none.
-- The game's insert fails only on a node past the path end (nil pos, kr2
-- game_scripts :10817-10819), so with the host's offset that node alone
-- decides whether it goes in, not this side's own roll (WARDEN-134).
local function node_insert(ce, spec, oi, this, store, script)
  local nav = this.nav_path
  local ni0 = type(nav) == "table" and nav.ni or nil
  local ok = oi(this, store, script)
  if type(ni0) ~= "number" or type(nav.ni) ~= "number" then return ok end
  local off = this._mp_node_off
  local s = state(ce)
  if off == nil then
    if ok and ce._is_host then
      this._mp_node_off = nav.ni - ni0
      count(s, "node_own_roll")
    elseif this._host_spawned then
      count(s, "node_none")
    end
    return ok
  end
  if not whole(off, spec.lo, spec.hi) then
    count(s, "node_bad")
    return ok
  end
  local P = package.loaded["path_db"]
  local got, pos = pcall(function() return P:node_pos(nav.pi, nav.spi, ni0 + off) end)
  if got and type(pos) == "table" then
    nav.ni = ni0 + off
    this.pos = pos
    count(s, ce._is_host and "node_rolled" or "node_set")
    return true
  end
  count(s, "node_no_pos")
  return false
end

local function on_queue(oq, this, store, insertion)
  local spec, ce = listed(this, store)
  if spec and insertion and spec.kind == "node" then
    if ce._is_host and this._mp_node_off == nil then
      this._mp_node_off = math.random(spec.lo, spec.hi)   -- the game's own range
    end
  elseif spec and insertion then
    if ce._is_host then
      if type(store.tick) == "number" then
        local s = state(ce)
        if spec.kind == "mod" then host_mod(ce, s, spec, this, store)
        elseif spec.kind == "path" then host_path(ce, s, spec, this, store)
        elseif spec.kind == "child" then host_roll(ce, s, store)
        elseif spec.kind == "copy" then host_copy(ce, s, spec, this, store) end
      end
    elseif not this._mp_vm and spec.kind == "mod" and type(this.modifier) == "table" then
      this.modifier.target_id = nil   -- an own mod resets no live one (mod_lifecycle)
    end
  end
  if oq then return oq(this, store, insertion) end
end

local function on_insert(oi, this, store, script)
  local spec, ce = listed(this, store)
  if spec and spec.kind == "node" then return node_insert(ce, spec, oi, this, store, script) end
  if spec and not ce._is_host and not this._mp_vm then
    count(state(ce), "own_refused:" .. this.template_name)
    return false
  end
  return oi(this, store, script)
end

-- Both sides: a roll template's update. Host: its U.frandom draws are
-- recorded. Client: a copy from the host replays the host's draws; one
-- made here never gets this far (refused at its insert).
local function on_update(ou, this, store, script)
  local co = coroutine.running()
  local spec, ce = listed(this, store)
  if co and spec then
    if ce._is_host then
      -- No entity here (N-293): a storm still running at level end would
      -- keep its store alive; M.reset drops the table too.
      local p = type(this.pos) == "table" and this.pos or {}
      M._co[co] = {mode = "rec", rolls = {}, x = p.x, y = p.y, tmpl = this.template_name,
        max = spec.max}
    elseif this._mp_vm and type(this._mp_rolls) == "table" then
      M._co[co] = {mode = "play", rolls = this._mp_rolls, i = 0}
    end
  end
  return ou(this, store, script)
end

-- U.frandom (all/utils.lua: math.random() * (to - from) + from), wrapped
-- while the mirror is installed: inside a roll template's update it records
-- (host) or replays (client, a value inside [from, to] only); elsewhere it
-- is the game's.
local function wrap_frandom()
  local U = package.loaded["utils"]
  if type(U) ~= "table" or type(U.frandom) ~= "function" or U._mp_vm_orig_frandom then return end
  local orig = U.frandom
  U._mp_vm_orig_frandom = orig
  U.frandom = function(from, to)
    local co = coroutine.running()
    local st = co and M._co[co] or nil
    if type(st) ~= "table" then return orig(from, to) end
    if st.mode == "play" then
      st.i = st.i + 1
      local v = st.rolls[st.i]
      local lo, hi = math.min(from, to), math.max(from, to)
      if type(v) == "number" and v >= lo and v <= hi then return v end
      return orig(from, to)
    end
    local v = orig(from, to)
    if #st.rolls < (st.max or 0) then st.rolls[#st.rolls + 1] = v end
    return v
  end
end

local function unwrap_frandom()
  local U = package.loaded["utils"]
  if type(U) == "table" and U._mp_vm_orig_frandom then
    U.frandom, U._mp_vm_orig_frandom = U._mp_vm_orig_frandom, nil
  end
end

-- Both sides, once a level: wrap each listed template the game has.
function M.install(E)
  if type(E) ~= "table" or type(E.entities) ~= "table" then return 0 end
  local n, list = 0, {}
  for base, spec in pairs(M.SPECS) do   -- TASK-704: and the tagged forms the db has
    for _, nm in ipairs(spec_names(base, spec.game)) do list[#list + 1] = {nm, spec} end
  end
  for _, item in ipairs(list) do
    local name, spec = item[1], item[2]
    local tpl = E.entities[name]
    local ms = type(tpl) == "table" and tpl.main_script or nil
    -- bare (TASK-445a): no insert of its own; sys.main_script:on_insert then
    -- takes it (all/systems.lua:905-911), so the wrap's original says yes.
    local bare = spec.bare and type(ms) == "table" and ms.insert == nil
    if type(ms) == "table" and (type(ms.insert) == "function" or bare)
        and not ms._mp_vm_wrapped then
      local oi, oq = ms.insert or function() return true end, ms.queue
      ms._mp_vm_wrapped, ms._mp_vm_original_insert, ms._mp_vm_original_queue = true,
        ms.insert, oq
      ms.insert = function(this, store, script) return on_insert(oi, this, store, script) end
      ms.queue = function(this, store, insertion) return on_queue(oq, this, store, insertion) end
      if spec.kind == "roll" and type(ms.update) == "function" then
        local ou = ms.update
        ms._mp_vm_original_update = ou
        ms.update = function(this, store, script) return on_update(ou, this, store, script) end
      end
      n = n + 1
    end
  end
  wrap_frandom()
  return n
end

function M.uninstall(E)
  if type(E) ~= "table" or type(E.entities) ~= "table" then return end
  local names = {}
  for base, spec in pairs(M.SPECS) do   -- TASK-704: the tagged forms too
    for _, nm in ipairs(spec_names(base, spec.game)) do names[#names + 1] = nm end
  end
  for _, name in ipairs(names) do
    local tpl = E.entities[name]
    local ms = type(tpl) == "table" and tpl.main_script or nil
    if type(ms) == "table" and ms._mp_vm_wrapped then
      ms.insert, ms.queue = ms._mp_vm_original_insert, ms._mp_vm_original_queue
      ms._mp_vm_wrapped, ms._mp_vm_original_insert, ms._mp_vm_original_queue = nil, nil, nil
      if ms._mp_vm_original_update then
        ms.update, ms._mp_vm_original_update = ms._mp_vm_original_update, nil
      end
    end
  end
  unwrap_frandom()
end

--------------------------------------------------------------------------------
-- Client
--------------------------------------------------------------------------------

function M.event_ok(ce, ev)
  if ev.s == "tpl" then
    local t = tpl_on(ev.tmpl)
    local f = t and whole(ev.f, 1, #t.fields) and t.fields[ev.f] or nil
    return f ~= nil and finite_in(ev.v, f.lo, f.hi) and (ev.k == nil or whole(ev.k, 0, M.MAX_TICK))
      and ev.ids == nil and ev.x == nil and ev.y == nil
  end
  local spec = spec_on(ev.tmpl)
  -- A pick (TASK-443m) is for a copy template with the pick option.
  local kind_ok = spec and (spec.kind == ev.s or (ev.s == "pick" and spec.pick == true))
  if not M.VERBS[ev.s] or not kind_ok or not (ev.k == nil or whole(ev.k, 0, M.MAX_TICK)) then
    return false
  end
  if ev.s == "copy" then
    -- lv only for a template that has one (TASK-445a), then 1..its lv_max.
    local lv_ok = (spec.lv and whole(ev.lv, 1, spec.lv_max or M.MAX_LEVEL))
      or (not spec.lv and ev.lv == nil)
    -- pi and ni only for a template that has them (TASK-445b).
    local pn_ok = (spec.pn and whole(ev.pi, 1, M.MAX_PATH_INDEX)
      and whole(ev.ni, -M.MAX_NODE, M.MAX_NODE)) or (not spec.pn and ev.pi == nil
      and ev.ni == nil)
    -- tid only for a template that has one (TASK-443n2), a host id.
    local tid_ok = (spec.tid and whole(ev.tid, 1, M.MAX_HOST_ID))
      or (not spec.tid and ev.tid == nil)
    -- sp and hid only for a template that has them (TASK-443m), host ids.
    local sp_ok = (spec.sp and whole(ev.sp, 1, M.MAX_HOST_ID)) or (not spec.sp and ev.sp == nil)
    local hid_ok = (spec.pick and whole(ev.hid, 1, M.MAX_HOST_ID))
      or (not spec.pick and ev.hid == nil)
    return whole(ev.x, -M.COORD_MAX, M.COORD_MAX) and whole(ev.y, -M.COORD_MAX, M.COORD_MAX)
      and ev.ids == nil and ev.v == nil and ev.fin == nil and lv_ok and pn_ok and tid_ok
      and sp_ok and hid_ok
  end
  if ev.s == "pick" then
    -- TASK-443m: a pick copy's host id and either a host enemy id or its end.
    local what_ok = (whole(ev.tid, 1, M.MAX_HOST_ID) and ev.fin == nil)
      or (ev.fin == true and ev.tid == nil)
    return spec.pick == true and whole(ev.hid, 1, M.MAX_HOST_ID) and what_ok
      and ev.x == nil and ev.y == nil and ev.ids == nil and ev.v == nil and ev.lv == nil
  end
  if ev.s == "roll" then
    local r = ev.r
    local c = M.COORD_MAX
    if not (finite_in(ev.x, -c, c) and finite_in(ev.y, -c, c) and type(r) == "table"
        and #r >= 1 and #r <= spec.max and ev.ids == nil and ev.v == nil) then
      return false
    end
    local n = 0
    for _ in pairs(r) do n = n + 1 end
    if n ~= #r then return false end
    for i = 1, #r do
      if not finite_in(r[i], -M.ROLL_ABS, M.ROLL_ABS) then return false end
    end
    return true
  end
  if ev.s == "path" then
    -- x, y, dir and dl only for a template that has them (TASK-443n2).
    local pos_ok = (spec.pos and whole(ev.x, -M.COORD_MAX, M.COORD_MAX)
      and whole(ev.y, -M.COORD_MAX, M.COORD_MAX)) or (not spec.pos and ev.x == nil
      and ev.y == nil)
    local dir_ok = (spec.dir and (ev.dir == 1 or ev.dir == -1)) or (not spec.dir and ev.dir == nil)
    local dl_ok = (spec.dl and finite_in(ev.dl, 0, spec.dl)) or (not spec.dl and ev.dl == nil)
    -- lv only for a template that has one (TASK-674), lv_min..lv_max.
    local lv_ok = (spec.lv and whole(ev.lv, spec.lv_min or 1, spec.lv_max or M.MAX_LEVEL))
      or (not spec.lv and ev.lv == nil)
    return whole(ev.pi, 1, M.MAX_PATH_INDEX) and whole(ev.spi, 1, M.MAX_PATH_INDEX)
      and whole(ev.ni, -M.MAX_NODE, M.MAX_NODE) and ev.ids == nil and ev.v == nil
      and pos_ok and dir_ok and dl_ok and lv_ok
  end
  if ev.x ~= nil or ev.y ~= nil
      or not (ev.lv == nil or whole(ev.lv, spec.lv_min or 0, spec.lv_max or M.MAX_LEVEL)) then
    return false
  end
  if spec.field then
    if not finite_in(ev.v, spec.lo, spec.hi) then return false end
  elseif ev.v ~= nil then
    return false
  end
  local ids = ev.ids
  if type(ids) ~= "table" or #ids < 1 or #ids > M.MAX_IDS then return false end
  local n = 0
  for _ in pairs(ids) do n = n + 1 end
  if n ~= #ids then return false end
  for i = 1, #ids do
    if not whole(ids[i], 1, M.MAX_HOST_ID) then return false end
  end
  return true
end

-- Client: one unit of the mod or copy budget, refilled on this side's own
-- tick_ts.
local function budget_take(s, kind, now_ts)
  local b = s.budget[kind]
  local burst, per_s = M.BUDGET_BURST, M.BUDGET_PER_S
  if kind == "copy" then burst, per_s = M.COPY_BURST, M.COPY_PER_S
  elseif kind == "roll" then burst, per_s = M.ROLL_BURST, M.ROLL_PER_S
  elseif kind == "pn" then burst, per_s = M.PN_BURST, M.PN_PER_S end
  if type(now_ts) ~= "number" or now_ts ~= now_ts then now_ts = 0 end
  local last = b.ts
  if last == nil or now_ts < last then
    b.n = burst
  else
    b.n = math.min(burst, b.n + (now_ts - last) * per_s)
  end
  b.ts = now_ts
  if b.n < 1 then return false end
  b.n = b.n - 1
  return true
end

local function queue_copy(sim, e)
  e._mp_vm, e._mp_filtered, e._mp_approved = true, true, true
  local ha = package.loaded["mod.net.host_authority"]
  if type(ha) == "table" and type(ha.queue_host_entity) == "function" then
    ha.queue_host_entity(sim, e)   -- none while the insert hook is off (S053-4, TASK-329)
  elseif type(ha) == "table" and ha._original_queue_insert then
    ha._original_queue_insert(sim, e)
  else
    sim:queue_insert_entity(e)
  end
end

-- A live host-spawned enemy here under host id `id`, or nil.
local function host_enemy(store, id)
  local target = store.entities[id]
  if type(target) ~= "table" or not target.enemy or not target._host_spawned
      or type(target.health) ~= "table" or target.health.dead or target.pending_removal then
    return nil
  end
  return target
end

-- Client (TASK-443d): a host enemy still in the store, dead or not (its body
-- until the game removes it).
local function host_body(store, id)
  local target = store.entities[id]
  if type(target) ~= "table" or not target.enemy or not target._host_spawned
      or type(target.health) ~= "table" or target.pending_removal then
    return nil
  end
  return target
end

-- Client (TASK-443n2): this side's copy of template `name` nearest to the
-- target, among the MAX_SRC_COPIES last made here; one queued this tick or
-- the last counts (it goes in before a mod queued after it).
local function src_copy(s, name, target, store)
  local list = s.srcs[name]
  if type(list) ~= "table" or type(target.pos) ~= "table" then return nil end
  local best, best_d = nil, nil
  for i = #list, 1, -1 do
    local e = list[i]
    local live = store.entities[e.id] == e or (store.entities[e.id] == nil
      and (store.tick or 0) - e._mp_vm_at <= 1)
    if not live or e.pending_removal or type(e.pos) ~= "table" then
      table.remove(list, i)
    else
      local dx, dy = e.pos.x - target.pos.x, e.pos.y - target.pos.y
      local d = dx * dx + dy * dy
      if best_d == nil or d < best_d then best, best_d = e, d end
    end
  end
  return best
end

local function make_mod(s, spec, h, id, store, E, sim)
  local target = host_enemy(store, id)
  if not target then
    count(s, "mod_gone")
    -- TASK-504: per template (a SPECS key, so capped) for the parity grade;
    -- the target died here at or before the host's tick k.
    count(s, "mod_gone:" .. h.tmpl)
    return
  end
  if spec.on and not spec.on[target.template_name] then
    count(s, "mod_wrong_target")   -- TASK-465: its insert reads that template's fields
    return
  end
  local vis = target.vis
  if spec.stun and (type(vis) ~= "table" or bit.band(vis.flags or 0, M.F_BOSS) ~= 0
      or bit.band(vis.bans or 0, M.F_STUN) ~= 0) then
    count(s, "mod_no_stun")   -- KRF game_scripts.lua:13161 stuns neither (S293-3)
    return
  end
  if spec.caster and (type(vis) ~= "table" or type(vis.flags) ~= "number"
      or bit.band(vis.flags, M.F_SPELLCASTER) == 0) then
    count(s, "mod_not_caster")   -- S653-1: kr3 game_scripts :658-660 picks casters only
    log.debug("[VISUAL_MIRROR] %s refused on host id %d: not a caster", h.tmpl, id)
    return
  end
  local src = nil
  if spec.src then
    src = src_copy(s, spec.src, target, store)
    if not src then
      count(s, "mod_no_src")   -- its insert would read a nil source (kraken :14248)
      return
    end
  end
  if not budget_take(s, "mod", store.tick_ts) then
    count(s, "budget")
    return
  end
  local m = E:create_entity(h.tmpl)
  if type(m) ~= "table" or type(m.modifier) ~= "table" then
    count(s, "mod_gone")
    return
  end
  m.modifier.target_id = id
  m.modifier.level = h.lv or 1
  if spec.field then
    local _, parent = get_field(m, spec.field)
    if type(parent) ~= "table" then
      count(s, "mod_gone")
      return
    end
    parent[spec.field[#spec.field]] = h.v
  end
  if spec.zero_dps and type(m.dps) == "table" then
    m.dps.damage_min, m.dps.damage_max, m.dps.damage_inc = 0, 0, 0
    m.dps.damage_first, m.dps.damage_last = nil, nil
  end
  if spec.zero_hps then
    if type(m.hps) ~= "table" then
      count(s, "mod_gone")
      return
    end
    -- All four (TASK-465, as command_exec's SOLDIER_HEALS): mod_hps.update
    -- adds level x heal_inc to them (all/scripts.lua:5043-5051).
    m.hps.heal_min, m.hps.heal_max = 0, 0
    m.hps.heal_inc, m.hps.heal_min_inc, m.hps.heal_max_inc = nil, nil, nil
  end
  -- S465-1: U.is_inside_ellipse with radius 0 is false for every point
  -- (x/0 is inf or nan), so the remove's target list is empty.
  if spec.zero_explode then m.explode_range, m.explode_damage = 0, 0 end
  if src then m.modifier.source_id = src.id end
  if spec.size then
    -- As the death aura sets them before its queue (kr2 :18827-18833).
    local sp = type(m.render) == "table" and m.render.sprites or nil
    local s1 = type(sp) == "table" and sp[1] or nil
    local names = type(s1) == "table" and s1.size_names or nil
    local size = type(target.unit) == "table" and target.unit.size or nil
    if type(names) == "table" and type(names[size]) == "string" then s1.name = names[size] end
    local tsp = type(target.render) == "table" and target.render.sprites or nil
    if type(s1) == "table" and type(tsp) == "table" and type(tsp[1]) == "table" then
      s1.flip_x = tsp[1].flip_x
    end
    if type(m.tween) == "table" then m.tween.ts = store.tick_ts end
  end
  queue_copy(sim, m)
  count(s, "mod_made:" .. h.tmpl)
end

-- Client (TASK-443m): a pick copy still in the store, or queued at most a
-- tick ago (it goes in at the next tick).
local function pick_live(e, store)
  return type(e) == "table" and not e.pending_removal and (store.entities[e.id] == e
    or (store.entities[e.id] == nil and (store.tick or 0) - (e._mp_vm_at or 0) <= 1))
end

local function set_path(e, path, v)
  local _, parent = get_field(e, path)
  if type(parent) == "table" then parent[path[#path]] = v end
end

-- Client (TASK-443m): this side's aura of spec.owner.aura whose source is
-- this side's live hero of spec.owner.hero, or nil.
local function own_aura(spec, store)
  local util = package.loaded["mod.util"]
  local hero = type(util) == "table" and type(util.find_hero_by_template) == "function"
    and util.find_hero_by_template(store, M.live_name(spec.owner.hero, spec.game)) or nil
  if type(hero) ~= "table" or store.entities[hero.id] ~= hero or type(hero.health) ~= "table"
      or hero.health.dead then
    return nil
  end
  for _, e in pairs(store.entities) do
    if e.template_name == spec.owner.aura and type(e.aura) == "table"
        and e.aura.source_id == hero.id and not e.pending_removal then
      return e
    end
  end
  return nil
end

-- Client (TASK-443m): the host's end on copy e: its end_set, so its own
-- loop ends.
local function end_now(s, spec, e)
  for _, set in ipairs(spec.end_set or {}) do set_path(e, set[1], set[2]) end
  count(s, "pick_end:" .. e.template_name)
end

-- Client (TASK-443m): a host pick for copy hid: the target its finder takes
-- next, or its end.
local function release_pick(s, spec, h, store)
  local e = s.picks[h.hid]
  if not pick_live(e, store) then
    s.picks[h.hid] = nil
    count(s, "pick_no_copy")
    return
  end
  if e.template_name ~= h.tmpl then   -- S443m-1: another spec's end or pick; slot kept
    count(s, "pick_wrong_tmpl")
    return
  end
  if h.fin then
    s.picks[h.hid] = nil
    e._mp_vm_fin = true
    if e._mp_vm_next ~= nil and #s.fin_wait < M.MAX_PICKERS then
      -- Its last pick is not taken yet (a skull's sacrifice next to its
      -- target hits and ends in the host's one tick, kr2 :18676-18708): the
      -- end waits for it (client_after_health), at most PICK_WAIT_TICKS.
      e._mp_vm_fin_at = store.tick or 0
      s.fin_wait[#s.fin_wait + 1] = e
      count(s, "pick_end_waits")
      return
    end
    end_now(s, spec, e)
    return
  end
  if not host_enemy(store, h.tid) then
    count(s, "pick_gone")
    return
  end
  if e._mp_vm_next ~= nil then count(s, "pick_overwrite") end
  e._mp_vm_next = h.tid
  count(s, "pick_set")
end

-- Client (TASK-443m): a free pick slot for hid, or false. Entries whose copy
-- has left are dropped first (at most MAX_PICKERS).
local function pick_slot(s, hid, store)
  local n = 0
  for k, e in pairs(s.picks) do
    if pick_live(e, store) then n = n + 1 else s.picks[k] = nil end
  end
  if s.picks[hid] ~= nil then
    count(s, "copy_dup_hid")
    return false
  end
  if n >= M.MAX_PICKERS then
    count(s, "copy_pick_full")
    return false
  end
  return true
end

-- S674-2: what a path copy's walk reads besides its own subpath: subpaths
-- 1..subs (is_node_valid reads 1, the twister switches spi 2/3), the path's
-- terrain (band(nil) throws) and invalid ranges (pairs(nil) throws);
-- all/path_db.lua :366-368, :415-432.
local function path_walk_ok(P, path, pi, subs)
  for k = 1, subs do
    if type(path[k]) ~= "table" or #path[k] < 1 then return false end
  end
  return type(P.terrains) == "table" and type(P.terrains[pi]) == "number"
    and type(P.invalid_ranges) == "table" and type(P.invalid_ranges[pi]) == "table"
end

local function release_one(ce, s, h, store)
  local E = package.loaded["entity_db"]
  local sim = ce._lockstep and ce._lockstep.simulation
  if type(E) ~= "table" or type(sim) ~= "table" or sim.store ~= store then
    count(s, h.s .. "_level_changing")
    return
  end
  if h.s == "tpl" then
    local t = tpl_on(h.tmpl)
    local f = t and t.fields[h.f]
    local tpl = f and type(E.entities) == "table" and E.entities[h.tmpl] or nil
    local _, parent = get_field(tpl, f and f.path or {})
    if type(parent) ~= "table" then
      count(s, "tpl_gone")
      return
    end
    parent[f.path[#f.path]] = h.v
    count(s, "tpl_set")
    say(s, "[VISUAL_MIRROR] client %s.%s = %s (host's)", h.tmpl, table.concat(f.path, "."),
      tostring(h.v))
    return
  end
  local spec = spec_on(h.tmpl)
  if not spec then return end
  if h.s == "roll" then
    if not budget_take(s, "roll", store.tick_ts) then   -- its own (S293-1)
      count(s, "roll_budget")
      return
    end
    local e = E:create_entity(h.tmpl)
    if type(e) ~= "table" then return end
    e.pos = {x = h.x, y = h.y}
    local r = {}
    for i = 1, #h.r do r[i] = h.r[i] end
    e._mp_rolls = r
    queue_copy(sim, e)
    count(s, "roll_made:" .. h.tmpl)
    return
  end
  if h.s == "path" then
    local tpl = type(E.entities) == "table" and E.entities[h.tmpl] or nil
    if type(tpl) ~= "table" or (spec.needs and type(get_field(tpl, spec.needs)) ~= "number") then
      count(s, "path_no_tpl")   -- its numbers not here yet: a tween key would throw
      return
    end
    -- The level's own path and subpath, or the insert's P:node_pos throws
    -- (all/path_db.lua:155-162 indexes paths[pi][spi], then path[ni]; S293-2).
    local P = package.loaded["path_db"]
    local paths = type(P) == "table" and P.paths or nil
    local path = type(paths) == "table" and paths[h.pi] or nil
    if type(path) ~= "table" or type(path[h.spi]) ~= "table" or #path[h.spi] < 1 then
      count(s, "path_bad")
      return
    end
    if spec.ni_in and not whole(h.ni, 1, #path[h.spi]) then   -- TASK-674
      count(s, "path_bad_node")
      return
    end
    if spec.subs and not path_walk_ok(P, path, h.pi, spec.subs) then   -- S674-2
      count(s, "path_bad_walk")
      return
    end
    local npos = nil
    if spec.npos then   -- S674-1: the node's own spot, never a host x, y
      local n = path[h.spi][h.ni]
      if type(n) ~= "table" or not finite_in(n.x, -M.COORD_MAX, M.COORD_MAX)
          or not finite_in(n.y, -M.COORD_MAX, M.COORD_MAX) then
        count(s, "path_bad_spot")
        return
      end
      npos = {x = n.x, y = n.y}
    end
    if not budget_take(s, "copy", store.tick_ts) then
      count(s, "copy_budget")
      return
    end
    local e = E:create_entity(h.tmpl)
    if type(e) ~= "table" or type(e.nav_path) ~= "table" then return end
    e.nav_path.pi, e.nav_path.spi, e.nav_path.ni = h.pi, h.spi, h.ni
    if spec.pos then e.pos = {x = h.x, y = h.y} end   -- TASK-443n2
    if npos then e.pos = npos end
    if spec.dir then e.nav_path.dir = h.dir end
    if spec.dl then e.delay = h.dl end
    if spec.lv and type(e.aura) == "table" then e.aura.level = h.lv end   -- TASK-674
    e.shared_enemies_hit = {}
    queue_copy(sim, e)
    count(s, "path_made:" .. h.tmpl)
    return
  end
  if h.s == "mod" then
    for i = 1, #h.ids do make_mod(s, spec, h, h.ids[i], store, E, sim) end
    return
  end
  if h.s == "pick" then
    release_pick(s, spec, h, store)
    return
  end
  if spec.pn then
    -- The level's own path (TASK-445b), or the insert's P:path throws
    -- (all/path_db.lua is_node_valid :415-418, S293-2's check).
    local P = package.loaded["path_db"]
    local paths = type(P) == "table" and P.paths or nil
    if type(paths) ~= "table" or type(paths[h.pi]) ~= "table" then
      count(s, "copy_bad_path")
      return
    end
  end
  -- TASK-443n2: what the copy's update reads, checked before it is made.
  if spec.needs then
    local tpl = type(E.entities) == "table" and E.entities[h.tmpl] or nil
    if type(get_field(tpl, spec.needs)) ~= "number" then
      count(s, "copy_no_tpl")   -- its numbers not here yet: its update would throw
      return
    end
  end
  local hero, tgt = nil, nil
  if spec.hero then
    local util = package.loaded["mod.util"]
    hero = type(util) == "table" and type(util.find_hero_by_template) == "function"
      and util.find_hero_by_template(store, M.live_name(spec.hero, spec.game)) or nil
    if type(hero) ~= "table" or store.entities[hero.id] ~= hero or type(hero.health) ~= "table"
        or hero.health.dead then
      count(s, "copy_no_hero")   -- its update reads the hero's pos (kr2 :15947-15951)
      return
    end
    -- S443n2-1: one shell at a time on a hero. Each saves the hero's vis.bans
    -- and puts them back at its end (kr2 :15955-15972), so a second started
    -- before the first ends would put F_STUN back for good. One past its
    -- duration has already put them back (its fade only).
    local function live_shell(e)
      local a = type(e) == "table" and e.template_name == h.tmpl and not e.pending_removal
        and e.aura or nil
      return type(a) == "table" and a.source_id == hero.id
        and not (type(a.ts) == "number" and type(a.duration) == "number"
          and store.tick_ts - a.ts >= a.duration)
    end
    for _, e in pairs(store.entities) do
      if live_shell(e) then
        count(s, "copy_dup_hero")
        return
      end
    end
    for _, e in ipairs(type(store.pending_inserts) == "table" and store.pending_inserts or {}) do
      if live_shell(e) then
        count(s, "copy_dup_hero")
        return
      end
    end
  end
  if spec.tid then
    tgt = host_enemy(store, h.tid)
    if not tgt and spec.tid_dead then tgt = host_body(store, h.tid) end   -- TASK-443d
    if not tgt then
      count(s, "copy_no_target")
      return
    end
  end
  -- TASK-443m: the skull's owner (its update reads owner.skulls and the
  -- hero through owner.aura.source_id, kr2 :18610-18628) and its spawner (a
  -- host enemy, dead allowed: its pos and mod_offset, :18624-18631).
  local owner, spawner = nil, nil
  if spec.owner then
    owner = own_aura(spec, store)
    if not owner then
      count(s, "copy_no_owner")
      return
    end
  end
  if spec.sp then
    spawner = store.entities[h.sp]
    if type(spawner) ~= "table" or not spawner.enemy or not spawner._host_spawned
        or spawner.pending_removal or type(spawner.pos) ~= "table"
        or type(spawner.unit) ~= "table" then
      count(s, "copy_no_spawner")
      return
    end
  end
  if spec.pick and not pick_slot(s, h.hid, store) then return end
  local kind = spec.pn and "pn" or "copy"   -- a garden on its own budget (S445b-1)
  if not budget_take(s, kind, store.tick_ts) then
    count(s, kind .. "_budget")
    return
  end
  local e = E:create_entity(h.tmpl)
  if type(e) ~= "table" then return end
  e.pos = {x = h.x, y = h.y}
  if spec.pn then e.pos_pi, e.pos_ni = h.pi, h.ni end
  if spec.inert then e.interrupt = true end
  if spec.lv and type(e.aura) == "table" then   -- S445a-1
    -- The host's maker writes these before its queue (tower_totem.update):
    -- its life is aura.ts + duration + duration_inc * level.
    e.aura.level, e.aura.ts = h.lv, store.tick_ts
  end
  if hero and type(e.aura) == "table" then e.aura.source_id, e.aura.ts = hero.id, store.tick_ts end
  if tgt then e.target_id = tgt.id end
  if spec.targets then e.targets = {} end
  if owner then e.owner_id = owner.id end
  if spawner then e.spawner_id = spawner.id end
  if spec.no_xp then set_path(e, spec.no_xp, nil) end
  if spec.pick then
    e._mp_vm_hid, e._mp_vm_at = h.hid, store.tick or 0
    s.picks[h.hid] = e
  end
  queue_copy(sim, e)
  if M.SRC_OF[h.tmpl] then
    local list = s.srcs[h.tmpl] or {}
    s.srcs[h.tmpl] = list
    e._mp_vm_at = store.tick or 0
    list[#list + 1] = e
    if #list > M.MAX_SRC_COPIES then table.remove(list, 1) end
  end
  count(s, "copy_made:" .. h.tmpl)
end

local function release(ce, s, store)
  local now = store.tick or 0
  local keep = {}
  for i = 1, #s.held do
    local h = s.held[i]
    if h.k <= now then
      if h.k < now then count(s, "late") end
      release_one(ce, s, h, store)
    else
      keep[#keep + 1] = h
    end
  end
  s.held = keep
end

-- Client (TASK-443m): a pick copy's own U.find_random_enemy or
-- find_nearest_enemy (target_sync's client hooks call this instead of the
-- target cache). It returns the host's pick for it when one came and is a
-- live host enemy its filter takes, else nil. A `wait` copy's call with no
-- filter (its target died or left) yields until the pick, its end, or
-- PICK_WAIT_TICKS: the host's pick for that tick is released at the end of
-- the same tick here.
function M.pick_take(caller, entities, filter)
  local spec = type(caller) == "table" and spec_on(caller.template_name) or nil
  local ce = package.loaded["mod.hooks.combat_events"]
  local s = type(ce) == "table" and ce._vm or nil
  if not spec or not spec.pick or type(s) ~= "table" or type(entities) ~= "table" then
    return nil
  end
  local waited = 0
  while true do
    local tid = caller._mp_vm_next
    if tid ~= nil then
      caller._mp_vm_next = nil
      local t = entities[tid]
      local ok, keep = true, true
      if filter ~= nil then ok, keep = pcall(filter, t, caller.pos) end
      if type(t) == "table" and t.enemy and t._host_spawned and type(t.health) == "table"
          and not t.health.dead and not t.pending_removal and ok and keep then
        count(s, "pick_made:" .. caller.template_name)
        return t
      end
      count(s, "pick_stale")
    end
    if filter ~= nil or not spec.wait or caller._mp_vm_fin or waited >= M.PICK_WAIT_TICKS
        or coroutine.running() == nil then
      return nil
    end
    if waited == 0 then count(s, "pick_waits") end
    waited = waited + 1
    coroutine.yield()
  end
end

-- Client: a vmr event from a batch (event_ok has checked it).
function M.apply(ce, ev, store)
  if ce._is_host or type(store) ~= "table" then return end
  local s = state(ce)
  local now = store.tick or 0
  local k = ev.k
  if k == nil or not ce.k_in_window(k, now) then
    k = now
    count(s, "untimed")
  end
  if #s.held >= M.MAX_HELD then
    count(s, ev.s .. "_overflow")
    say(s, "[VISUAL_MIRROR] client dropped %s %s at tick %d: hold full", ev.s,
      tostring(ev.tmpl), now)
    return
  end
  -- Only the fields event_ok checked for this verb (S293-4).
  local h = {s = ev.s, tmpl = ev.tmpl, k = k}
  if ev.s == "mod" then h.ids, h.v, h.lv = ev.ids, ev.v, ev.lv
  elseif ev.s == "copy" then
    h.x, h.y, h.lv, h.pi, h.ni, h.tid = ev.x, ev.y, ev.lv, ev.pi, ev.ni, ev.tid
    h.sp, h.hid = ev.sp, ev.hid
  elseif ev.s == "pick" then h.hid, h.tid, h.fin = ev.hid, ev.tid, ev.fin
  elseif ev.s == "path" then
    h.pi, h.spi, h.ni, h.x, h.y, h.dir, h.dl = ev.pi, ev.spi, ev.ni, ev.x, ev.y, ev.dir, ev.dl
    h.lv = ev.lv   -- TASK-674
  elseif ev.s == "roll" then h.x, h.y, h.r = ev.x, ev.y, ev.r
  elseif ev.s == "tpl" then h.f, h.v = ev.f, ev.v end
  s.held[#s.held + 1] = h
  release(ce, s, store)
end

-- Client, at the end of each health pass.
function M.client_after_health(ce, store)
  if ce._is_host or type(store) ~= "table" then return end
  local s = state(ce)
  local now = store.tick or 0
  if s.last_tick ~= nil and now < s.last_tick then   -- a restart: a new store
    local n = #s.held
    ce._vm = new_state()
    s = ce._vm
    if n > 0 then count(s, "restart_dropped", n) end
  end
  s.last_tick = now
  if #s.held > 0 then release(ce, s, store) end
  if #s.fin_wait > 0 then   -- TASK-443m: ends waiting on a last pick
    local keep = {}
    for _, e in ipairs(s.fin_wait) do
      local spec = spec_on(e.template_name)
      if e._mp_vm_next ~= nil and now - e._mp_vm_fin_at < M.PICK_WAIT_TICKS then
        keep[#keep + 1] = e
      elseif spec then
        end_now(s, spec, e)
      end
    end
    s.fin_wait = keep
  end
end

return M
