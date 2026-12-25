-- mod/autotest/config.lua — Autotest launch configuration
--
-- Reads the autotest settings from the command line, or from
-- _mp_autotest.json in the game folder when no --mp-autotest flag is given.
--
-- Flags:
--   --mp-autotest <host|client|solo>   turn autotest on with this role
--   --mp-join <steam id or lobby id>   client only: who to join (not needed
--                                      with --mp-transport loopback)
--   --mp-ticks <n>                     game ticks to run (default 3000)
--   --mp-plan <name>                   plan module mod/autotest/plan_<name>.lua
--   --mp-heroes <p1>[,<p2>]            replace the plan's heroes: P1's, then
--                                      P2's template ("hero_" may be left
--                                      out), e.g. bolin,magnus. Both sides
--                                      need the same value
--   --mp-hero-level <n>                test only: every hero_level step of the
--                                      plan raises the heroes to level n (2-10)
--                                      instead of the plan's level. The step
--                                      runs on the host only (TASK-105)
--   --mp-hero-insta <1|0>              default 0: on KR1 with the XP ladder the
--                                      plan's hero_level steps are dropped, the
--                                      heroes level naturally. 1 keeps them.
--                                      A pushed level holds the skill wait
--                                      until the skill is used or the
--                                      deadline (60 s, 180 s) passes
--   --mp-hero-xp-step <1|0>            test only (TASK-475s), host and solo:
--                                      1 = the XP ladder sets a hero's xp to
--                                      the threshold of its next skill level
--                                      (KR1 xp_level_steps: 2, 4, 5, 7, 8, 10)
--                                      once the skills of this level were
--                                      used or their wait timed out, so the
--                                      blank levels 3, 6, 9 pass at once.
--                                      Default 0. JSON hero_xp_step
--   --mp-hero-seek <1|0>               test only (TASK-475s), each side: 1 =
--                                      the XP ladder moves this side's hero
--                                      onto live enemies now and then
--                                      (xp_ladder.seek_step), never within a
--                                      plan hero move's hold. Runs only
--                                      while the XP ladder is active
--                                      (xp_ladder ~= false, not finished):
--                                      no SEEK line otherwise. Default 0.
--                                      JSON hero_seek
--   --mp-hero-skills <n>               test only (TASK-478): every hero-room
--                                      skill (KRF, KRO heroes in their own
--                                      game) of the plan's heroes at level n
--                                      (1-3) in this side's autotest slot,
--                                      not 3 (hero_slot.max_heroes). TASK-568:
--                                      a port's (KRF, KRO hero in KR1) too,
--                                      in the same slot status its pick
--                                      sends (none bought without it). KR1
--                                      heroes are left as they are.
--                                      Give it to both sides. JSON hero_skills
--   --mp-host-room-hero <kr1 hero>     test only (TASK-450r), host and client:
--                                      the host writes this KR1 hero into its
--                                      slot's hero room (heroes.selected)
--                                      while its plan hero is a port; the
--                                      client accepts it and changes nothing.
--                                      Not with solo. JSON host_room_hero
--   --mp-difficulty <h>[,<c>]          test only: this side's own slot
--                                      difficulty (1-3), set in the
--                                      autotest's own slot before the level
--                                      (TASK-059): solo and host take h, the
--                                      client c (or h when c is left out),
--                                      e.g. 1,3. A co-op level plays on the
--                                      host's. Another form: ignored (one line)
--   --mp-client-not-ready <1|0>        test only, client only (TASK-111): 1 =
--                                      the client never clicks ready (no
--                                      mp_ready at connect), so the host starts
--                                      without it and the client enters through
--                                      the not-ready delayed start. Host and
--                                      solo ignore it (a local run gives both
--                                      instances the same flags). Also 0/1,
--                                      true/false, on/off; another form stops
--                                      the run. Default 0
--   --mp-save-repair <1|0>             no effect since TASK-145 removed the
--                                      slot 3 repair: 1 only logs one error
--                                      line (runner.lua use_own_save_files).
--                                      Still parsed, same values as above, so
--                                      old rig commands don't stop the run.
--                                      Default 0
--   --mp-ui-shots <1|0>                test only (TASK-150): 1 = on the slots
--                                      screen, before the slot pick, shoot the
--                                      slot panel and its popups on this
--                                      side's own autotest slot files (runner
--                                      step_ui_slots), pick the co-op save by a
--                                      click on the CO-OP tablet, then on the
--                                      map shoot the lobby menu before and
--                                      after a click on its progress toggle.
--                                      Same values as above. Default 0 (slot 9
--                                      picked in the first slots frame)
--   --mp-wheel-pad <0-40>              test only (TASK-479), host and client:
--                                      n copies of each tower wheel's own
--                                      choices, so wheels page (ui/tower_pages
--                                      reads cfg.wheel_pad). Each side pads
--                                      its own wheel. JSON wheel_pad.
--                                      Default 0
--   --mp-coop-session <1|0>            test only (TASK-153), host and client:
--                                      1 = one co-op session of two levels
--                                      (plan level02, then plan level04;
--                                      --mp-plan is not used) on a planted
--                                      slot 9 (host levels 1-3 won, client
--                                      level 1), the client's upgrades screen
--                                      between them, and the client's
--                                      DISCONNECT on the map after the last
--                                      (runner.lua session section). Both
--                                      sides need it. Not with --mp-ui-shots
--                                      or solo. Same values as above.
--                                      Default 0
--   --mp-coop-session-progress <on|off> test only (TASK-154), with
--                                      --mp-coop-session 1: off = the joiner
--                                      plants its own co-op setting file
--                                      ("save progress from other players'
--                                      lobbies" OFF) before the join, and its
--                                      session checks expect nothing recorded
--                                      and slot 9 unchanged; the setting file
--                                      is put back at the end. The host
--                                      accepts it and changes nothing. JSON
--                                      coop_session_progress. Same values as
--                                      above (on = 1). Default on (TASK-153's
--                                      session, no setting file planted)
--   --mp-session-seq <a|b|c|d|all>     test only (TASK-611), both sides: a session path
--                                      (mod/autotest/session_plans.lua SEQ_PATHS) as the list,
--                                      upgrades seeded per game and side, not 5/5
--   --mp-save-stress <a|b|c|d|all>     test only (TASK-698), both sides: as session-seq
--                                      (M.SAVE_STRESS_PATHS), plus each game's save seeded
--                                      once per side (levels, stars, hero xp) and checked
--                                      at every level end; d keeps --mp-session-plans;
--                                      a, c and all need --mp-fuse 1,2, b --mp-fuse 1
--   --mp-session-plans <list>          test only (TASK-441f), host and client:
--                                      the session's plans instead of level02,
--                                      level04; turns --mp-coop-session on.
--                                      Items plan[:win|quit|lose][@p1,p2]
--                                      [#difficulty=n][#popup=upgrades|heroes|
--                                      encyclopedia][#heropage=krf,select=h+j,
--                                      buy=s,reopen], split on ";" when the
--                                      list has one, else on "," (heroes then
--                                      p1/p2). kr2_/kr3_ plans need --mp-fuse
--                                      with that campaign. Rules and lines:
--                                      mod/autotest/session_plans.lua. JSON
--                                      session_plans. Both sides need it
--   --mp-session-plant <n>             test only (TASK-557, row G1), with a
--                                      co-op session: this side's slot 9
--                                      plant has levels 1-n won (1-26)
--                                      instead of the role's default (host
--                                      3, joiner 1), so the KR1 hero room
--                                      unlocks more heroes (hero_data
--                                      available_level). Give it to one side
--                                      (--client-game-arg). JSON
--                                      session_plant. Off when not given
--   --mp-host-kill <1|0>               test only (TASK-157), host and client:
--                                      1 = the rig kills the host mid-level;
--                                      the client's run passes only when it
--                                      ends with outcome host_left (lockstep's
--                                      peer watch tripped, the co-op session
--                                      ended, the map reloaded, the map shot
--                                      shows the host-left line). Without it a
--                                      host_left is a failure. The host
--                                      changes nothing. Not with
--                                      --mp-coop-session or solo. JSON
--                                      host_kill. Same values as above.
--                                      Default 0
--   --mp-withhold-loaded <host|client> test only (TASK-031 M-4): that side
--                                      stays silent in the synced start (no
--                                      level_loaded, no reply, no timeout of
--                                      its own), as a hung game would; the
--                                      other side's timeout ends the wait.
--                                      Both sides get the same value; each
--                                      checks its own role. Not with solo.
--                                      JSON withhold_loaded. Off when not
--                                      given
--   --mp-calloff-wait <s>              test only (TASK-557, row F1), host:
--                                      after a start called off on a silent
--                                      joiner, wait on the map up to s
--                                      seconds (1-600) for it to be heard
--                                      again and ready, then host the level
--                                      again (mod/autotest/calloff_wait.lua).
--                                      A client takes it and does nothing.
--                                      Not with solo. JSON calloff_wait. Off
--                                      when not given
--   --mp-waves-shared <1|0>            test only (TASK-125, for TASK-124): 1 =
--                                      in co-op both players' waves steps call
--                                      every wave group; the plans' groups =
--                                      "odd"/"even" is ignored. Same values as
--                                      above. Default 0 (one caller per group)
--   --mp-xgame-test-tower <1|0>        test only (TASK-484): parsed, no effect
--                                      since TASK-491 (the Frontiers loader
--                                      always ports the templar to KR1's
--                                      barracks line). Same values as above.
--                                      Default 0
--   --mp-fake-build-id <12 hex>        test only (TASK-258): this side's build
--                                      hash b in the version handshake, for
--                                      the wrong-build case (12 lowercase hex)
--   --mp-fake-version <v>              test only (TASK-258): this side's v in
--                                      the handshake (1-16 of [0-9A-Za-z.-])
--   --mp-addons-root <rally-addons-x>  test only (TASK-259): load addons from
--                                      this folder next to rally-addons in
--                                      the save folder (rally-addons- plus
--                                      a-z 0-9, at most 32), so each side of
--                                      a local run has its own. Without it
--                                      an autotest run loads no addons
--   --mp-hop <kr1|kr2|kr3>             test only (TASK-288): when the host's
--                                      run ends, its game hops to this game
--                                      (mod/coop/hop.lua: ticket, Steam
--                                      launch, quit) instead of only
--                                      quitting. The client changes nothing.
--                                      Not with solo. JSON hop
--   --mp-onward <kr1|kr2|kr3>          test only (TASK-297): at the level's
--                                      victory, before the run finishes,
--                                      this side opens the hop's Onward
--                                      screen for that game and takes
--                                      _onward.png. Set it on both sides.
--                                      Not with solo. JSON onward
--   --mp-fuse-proof <kr2|kr3>          test only (TASK-397), solo only, with
--                                      --mp-fuse holding that campaign: on
--                                      KR1's map, switch the campaign to
--                                      this game (mod/coop/fuse_proof.lua),
--                                      shoot
--                                      _fuse_map.png, play --mp-plan (that
--                                      game's: level01 is kr3_level01 with
--                                      kr3, TASK-428) to
--                                      --mp-ticks, switch back to KR1's map
--                                      and shoot _fuse_back.png. JSON
--                                      fuse_proof
--   --mp-fuse-coop <kr2|kr3>           test only (TASK-387c, kr3 TASK-428),
--                                      host and client, with --mp-fuse
--                                      holding that campaign; the plan is
--                                      that game's (level01: kr2_level01 or
--                                      kr3_level01): the host journeys to
--                                      that game and starts there, the client
--                                      follows; at --mp-ticks both go back
--                                      to kr1 and play level01 to --mp-ticks
--                                      (mod/autotest/fuse_coop.lua). JSON
--                                      fuse_coop
--   --mp-fuse-win <1|0>                test only (TASK-387), with
--                                      --mp-fuse-proof kr2: at --mp-ticks
--                                      win the level for real (enemies at
--                                      hp -9999, waves finished), go to the
--                                      Frontiers map (it writes the stars
--                                      to rally_krf_mp_autotest.lua), then
--                                      switch back; logs the hashes of
--                                      slots 1-3 before and after. JSON
--                                      fuse_win
--   --mp-fuse-edge-shots <1|0>         test only (TASK-386), with
--                                      --mp-fuse holding Frontiers (1) and
--                                      not with --mp-fuse-proof, -coop or
--                                      --mp-coop-session. Co-op (TASK-432):
--                                      each side drives its own trip once
--                                      connected, then the plan's level
--                                      (KR1) as usual. From KR1's
--                                      map right along the joined chain and
--                                      left back (TASK-432), each leg's edge
--                                      shot _fuse_edge_<game>_<side>_rest/
--                                      _hover/_pan.png, then
--                                      _fuse_edge_arrive_<leg>_<game>.png on
--                                      the next map; one FUSE: edge frame
--                                      line a leg. JSON fuse_edge_shots
--   --mp-world-flags <1|0>             test only (TASK-647), with
--                                      --mp-world-map and --mp-fuse, not
--                                      with another switch that moves maps:
--                                      on the world map, each side on its
--                                      own, click every level marker of
--                                      every game in the session
--                                      (world_flag_op.lua), one WORLD FLAG
--                                      line each, then end the run (with
--                                      --mp-world-shots: back to the first
--                                      game's map, then the plan's level).
--                                      JSON world_flags
--   --mp-world-shots <1|0>             test only (TASK-647 run W), with
--                                      --mp-world-map and --mp-fuse, not
--                                      with another switch that moves maps:
--                                      on the first world map visit, each
--                                      side on its own, after the fill line
--                                      the camera visits six stops and
--                                      saves _world_<nn>_<stop>.png at each
--                                      (world_shot_op.lua), then the plan
--                                      goes on. JSON world_shots
--   --mp-world-shot-variant <small|nocache>  test only, with --mp-world-shots:
--                                      small = 800x600 window, nocache = no
--                                      tile cache; file names get _<variant>.
--                                      JSON world_shot_variant
--   --mp-world-traverse <1|0>          test only (the owner's 07:14
--                                      seamless world map), with
--                                      --mp-world-map and --mp-fuse, not
--                                      with another switch that moves maps
--                                      nor --mp-world-flags: on the first
--                                      world map visit, each side on its
--                                      own, the camera pans to the world's
--                                      corners and each game, then a click
--                                      on each other game's dark area and
--                                      back to the first game, a
--                                      _traverse_<nn>_<game>.png each; no
--                                      level panel is opened
--                                      (world_traverse_op.lua), then the
--                                      plan goes on. JSON world_traverse
--   --mp-world-traverse 2              the same trip (TASK-660/649), host
--                                      or client only, made once both are
--                                      connected in the lobby (the lobby
--                                      panel closed), so the [NET MOVE]
--                                      lines count a live peer; then the
--                                      client's hero and ready, the host's
--                                      start (runner traverse_joined_step)
--   --mp-world-move-fail <commit|queue|init|prepare>  test only (W21C-08,
--                                      TASK-649/658/659), with --mp-fuse:
--                                      the next world map move fails once at
--                                      that piece (world_move.lua, a covered
--                                      move: cover or seamless), the error
--                                      shown and the way back taken, then the
--                                      flag is cleared. JSON world_move_fail
--   --mp-plant-world <1|0>             test only (TASK-647 run W), with
--                                      --mp-fuse 1,2, both sides: on the
--                                      slots screen, this side's own
--                                      autotest saves get every level of
--                                      all three games won (KR1 slot 9, the
--                                      Frontiers and Origins rally saves),
--                                      kept and put back as session_plant
--                                      (world_plant.lua). Not with
--                                      --mp-ui-shots or --mp-session-plant.
--                                      JSON plant_world
--   --mp-spell-cb-test <rain|thunder|toggle>  test only (TASK-705 R17): on
--                                      the first map visit, each side on
--                                      its own, the Upgrade Tree's power 1
--                                      checkbox of that spell (toggle: the
--                                      other of the saved pick) is clicked,
--                                      with _spell_cb_<spell>_before/_after
--                                      shots (spell_cb_op.lua); Origins or
--                                      a one-spell board skips. In a co-op
--                                      session without --mp-thunder-test it
--                                      arms that switch at 5,<the other
--                                      spell> (Lightning Bolt level 5, in
--                                      memory only, W13). JSON
--                                      spell_cb_test
--   --mp-keep-slots <1|0>              test only (W21C-13): 1 = on exit the
--                                      slot / setting files the run wrote
--                                      stay as written (no put-back) and
--                                      their .ui_kept copies are removed,
--                                      one KEEP SLOTS line each. JSON
--                                      keep_slots
--   --mp-session-resume <1|0>          test only (W23C-01), joiner with a
--                                      co-op session, the rig's relaunched
--                                      second life: slot 9 stays as life 1
--                                      saved it (its .ui_kept not put back,
--                                      no plant; the copy is put back at the
--                                      end) and its co-op record is kept, so
--                                      the record is applied. Not with a slot
--                                      plant. JSON session_resume
--   (mount_mask.lua)                   test only (TASK-409): one more switch,
--                                      read and documented in
--                                      mod/autotest/mount_mask.lua, which
--                                      releases leave out
--   --mp-snapshots <1|0>               test only (TASK-248): 1 = the host
--                                      captures enemy snapshots and sends
--                                      them for the client's playback. The
--                                      host decides; same values as above.
--                                      Default 0 (off)
--   --mp-drop-pct <0-50>               test only (TASK-253): transport drops
--                                      this share of its unreliable sends
--                                      (the host's snap parts, never a
--                                      reliable packet) on its own seeded
--                                      generator. Whole numbers only.
--                                      Default 0 (no loss)
--   --mp-transport <steam|loopback>    host/client backend (default steam).
--                                      loopback = two instances on this PC
--   --mp-port <n>                      loopback TCP port (default: the
--                                      backend's own constant)
--   --mp-loopback-seat <2-6>           test only (W26B): a relaunched loopback
--                                      joiner claims this seat (its killed
--                                      life's pid) in its hello. Role client
--                                      with transport loopback only. JSON
--                                      loopback_seat
--   --mp-players <2-6>                 test only (TASK-711): the host starts
--                                      the level only once this many players
--                                      (itself too) are seated. Above 2 needs
--                                      transport loopback. A joiner takes it
--                                      and ignores it. JSON players
--   --mp-crash-at <tick>               test only: raise a real Lua error at this
--                                      game tick to exercise the crash path
--   --mp-fuse <1|2|1,2>                a One Kingdom session joining Frontiers
--                                      (1) and/or Origins (2): their content
--                                      in KR1 (mod/coop/fuse.lua). Off: a
--                                      vanilla session (TASK-396)
--   --mp-ruleset <okr|classic>         this side's ruleset (TASK-710,
--                                      mod/coop/classic_rules.lua). Off:
--                                      okr (rally-settings.txt not read)
--   --mp-pause-at <tick>              open the pause view at this game tick
--                                      (same call as ESC), hold it a few
--                                      seconds, then close it (ESC again)
--   --mp-pause-role <host|client|solo> only this role does the --mp-pause-at
--                                      pause (default: every role given it)
--   --mp-extra-tick <from>-<to>        test only, client only: ask main_hook
--                                      for one extra sim tick every frame
--                                      while from <= game tick < to (e.g.
--                                      1200-2400). Off when not given
--   --mp-frame-cap <n>                 test only: sleep before each present()
--                                      so this instance draws at most n
--                                      frames a second (1-59). Off when not
--                                      given
--   --mp-log-tag <tag>                 test only (TASK-394a): "_<tag>" after
--                                      the role in every mod log, crash and
--                                      autotest result file name, so two
--                                      runs never share a file. Characters
--                                      other than A-Z a-z 0-9 _ - are
--                                      dropped, then cut to 16. Without it
--                                      (or empty), today's names
--
-- JSON file (same fields, "mp-" prefix optional, "role" accepted for autotest):
--   {"autotest": "client", "join": "7656119...", "ticks": 3000, "plan": "level01"}
-- Steam/lobby IDs must be JSON strings (they don't fit in a double).
-- Two instances in one folder would both read the same JSON file, so
-- loopback runs pass flags on the command line.
--
-- With neither, load() returns nil and autotest stays off.

local M = {}

M.JSON_FILE = "_mp_autotest.json"
M.DEFAULT_TICKS = 3000
M.DEFAULT_PLAN = "level01"
M.DEFAULT_TRANSPORT = "steam"
-- W16B: rally point sweep (rally_sweep.lua), on in every run; ~60 s at 30 ticks/s.
M.DEFAULT_RALLY_SWEEP_INTERVAL = 1800
M.CALLOFF_WAIT_MAX_S = 600   -- --mp-calloff-wait: runner BOOT_TIMEOUT_S caps it anyway
M.SESSION_PLANT_MAX = 26     -- --mp-session-plant: KR1's last level (game_settings last_level)
M.SPELL_CB_THUNDER = 5       -- W13: the thunder column level a session checkbox op plays

local VALID_ROLES = { host = true, client = true, solo = true }
local VALID_TRANSPORTS = { steam = true, loopback = true }
local MAX_PORT = 65535
local MAX_HEROES = 2   -- one hero per player, two players
-- --mp-hero-level range: KR1 heroes start at level 1 and have 9 XP steps
-- (GS.hero_xp_thresholds, kr1/game_settings.lua:61-71), so 10 is the top.
local MIN_HERO_LEVEL = 2
local MAX_HERO_LEVEL = 10
-- --mp-hero-skills range: a hero-room skill's levels (the room's cap is 3,
-- hero_slot.SKILL_TOP).
local MIN_HERO_SKILL = 1
local MAX_HERO_SKILL = 3
-- --mp-difficulty range: DIFFICULTY_EASY..DIFFICULTY_HARD (all/constants.lua
-- :348-350), the ones KR1 plays (GS.max_difficulty, kr1/game_settings.lua:8).
local MIN_DIFFICULTY = 1
local MAX_DIFFICULTY = 3
local MAX_SIDES = 2       -- --mp-difficulty values: host, client
-- --mp-frame-cap top: the game draws at most 60 frames a second
-- (all/director.lua:703-709).
local MAX_FRAME_CAP = 59
local MAX_WHEEL_PAD = 40   -- tower_pages.PAD_MAX
-- --mp-fake-build-id / --mp-fake-version (TASK-258): the shapes
-- mod/net/version_check.lua takes for b and v.
local FAKE_BUILD_ID_HEX = 12
local MAX_FAKE_VERSION = 16
-- --mp-addons-root (TASK-259): the shape mod/coop/addons.lua takes.
local MAX_ADDONS_ROOT = 32
-- --mp-ruleset (TASK-710): the ids mod/coop/fuse.lua RULESETS takes.
local RULESETS = { okr = true, classic = true }
-- --mp-drop-pct top: transport.DROP_PCT_MAX (mod/net/transport.lua), which
-- reads cfg.drop_pct on every unreliable send.
local MAX_DROP_PCT = 50
-- --mp-log-tag (TASK-394a): longest tag kept.
local MAX_LOG_TAG = 16
-- --mp-loopback-seat (W26B): the highest seat a relaunched joiner claims
-- (six players: the 6p stress plan's top).
M.LOOPBACK_SEAT_MAX = 6

-- "bolin,hero_magnus" -> {"hero_bolin", "hero_magnus"}, or nil and why.
-- Only the form is checked here; the runner checks the names are KR1 heroes.
local function parse_heroes(value)
  local list = {}
  for part in (tostring(value) .. ","):gmatch("([^,]*),") do
    local name = part:gsub("^%s+", ""):gsub("%s+$", "")
    if not name:match("^[%w_]+$") then
      return nil, "heroes must be <p1>[,<p2>] template names, got '" .. tostring(value) .. "'"
    end
    if name:sub(1, 5) ~= "hero_" then name = "hero_" .. name end
    list[#list + 1] = name
  end
  if #list > MAX_HEROES then
    return nil, "heroes takes at most " .. MAX_HEROES .. " names, got '" .. tostring(value) .. "'"
  end
  if list[2] and list[1] == list[2] then
    return nil, "the two players can't have the same hero (" .. list[1] .. ")"
  end
  return list
end

-- --mp-difficulty "<host>[,<client>]" -> this role's whole number 1-3, or
-- nil when the value is not that form. One number is both sides' (and
-- solo's); with two, solo and host take the first, the client the second.
-- Both instances of a run get the same flags, so each picks its own.
local function side_difficulty(value, role)
  local parts = {}
  for part in (tostring(value) .. ","):gmatch("([^,]*),") do
    local n = tonumber(part)
    if not (n and n == math.floor(n) and n >= MIN_DIFFICULTY and n <= MAX_DIFFICULTY) then
      return nil
    end
    parts[#parts + 1] = n
  end
  if #parts > MAX_SIDES then return nil end
  if role == "client" then return parts[2] or parts[1] end
  return parts[1]
end

-- --mp-client-not-ready values (flag text or JSON value).
local SWITCH_VALUES = {
  ["1"] = true, ["true"] = true, on = true, yes = true,
  ["0"] = false, ["false"] = false, off = false, no = false,
}

-- A flag or JSON switch -> true/false, or nil when it is none of those.
local function parse_switch(value)
  return SWITCH_VALUES[tostring(value):lower():gsub("^%s+", ""):gsub("%s+$", "")]
end

-- Directory of the game exe with a trailing slash, or "" (process CWD).
function M.game_dir()
  local dir = ""
  pcall(function()
    if love.filesystem.isFused() then
      local base = love.filesystem.getSourceBaseDirectory()
      if base and base ~= "" then
        dir = base .. "/"
      end
    end
  end)
  return dir
end

-- Map a flag or JSON key to its canonical field name.
local function canonical_key(key)
  local k = tostring(key):gsub("^%-+", ""):gsub("^mp[-_]", "")
  if k == "role" then k = "autotest" end
  return k
end

local function parse_args(args)
  if type(args) ~= "table" then return nil end
  local raw = nil
  for i, v in ipairs(args) do
    if type(v) == "string" and v:match("^%-%-mp%-") then
      raw = raw or {}
      raw[canonical_key(v)] = args[i + 1]
    end
  end
  if not raw or raw.autotest == nil then return nil end
  return raw
end

local function read_json_file(path)
  local f = io.open(path, "r")
  if not f then return nil end
  local text = f:read("*a")
  f:close()
  local protocol = require("mod.net.protocol")
  local decoded = protocol.decode(text)
  if type(decoded) ~= "table" then
    return { error = "could not parse " .. path }
  end
  local raw = {}
  for k, v in pairs(decoded) do
    raw[canonical_key(k)] = v
  end
  return raw
end

-- TASK-698: --mp-save-stress's paths (mod/autotest/session_seq.lua checks
-- the saves). Here, as this file loads no autotest file but session_plans.
--   a  KR1 -> KRF -> KRO -> KR1 on the map, short quit legs between swaps
--   b  start, restart (both vote), finish, swap, start a level, swap back
--   c  start, quit to the map, swap, start a level, swap back
--   d  the client leaves and rejoins: the given --mp-session-plans list
--   all  b, then c, then a, in one list of 8 (the session's most): every game
--        played twice, so each one's save is re-checked after a swap
-- Q-Save (TASK-698/20261222-020055): not level03. A quit item ends at the
-- host plan's last step (session_plans level_frame), level03's at tick 8800,
-- while its swap waits at group 6 for P2's chain (to tick 9600) to top its
-- plots: no deal, unswapped. level02 swaps at about tick 4430 (TASK-663,
-- TASK-665, TASK-667 runs) before its last step at tick 5400.
M.SAVE_STRESS_PATHS = {
  a = "level01:quit;kr2_level01:quit;kr3_level01:quit;level02",
  b = "restart_vote;kr2_level02;level02",
  c = "level04:quit;kr3_level02;level05",
  all = "restart_vote;kr2_level02;level02:quit;kr3_level02;level04;kr2_level01:quit;"
    .. "kr3_level01:quit;level05",
}
M.SAVE_STRESS_GAPS = {
  map = "a swap with no level between is the world traverse op (--mp-world-traverse), not a"
    .. " session item: path a swaps on the map between quit legs",
  d = "path d needs the rig's kill (tools/test/client_kill.py reads --mp-session-plans only):"
    .. " run --mp-save-stress d --mp-session-plans 'level13:win;kr2_level04:win;level14'"
    .. " --mp-client-kill level --mp-rejoin level --mp-kill-item 2",
}

-- Turn raw fields into a validated config table.
local function normalize(raw, source)
  local cfg = {
    source = source,
    role = raw.autotest and tostring(raw.autotest) or nil,
    join = nil,
    ticks = tonumber(raw.ticks) or M.DEFAULT_TICKS,
    plan = raw.plan and tostring(raw.plan) or M.DEFAULT_PLAN,
    crash_at = tonumber(raw["crash-at"] or raw.crash_at),
    pause_at = tonumber(raw["pause-at"] or raw.pause_at),
    pause_role = (raw["pause-role"] or raw.pause_role)
        and tostring(raw["pause-role"] or raw.pause_role) or nil,
    transport = raw.transport and tostring(raw.transport):lower() or M.DEFAULT_TRANSPORT,
    port = nil,
    extra_tick_from = nil,
    extra_tick_to = nil,
    rally_sweep = true,
    rally_sweep_interval = M.DEFAULT_RALLY_SWEEP_INTERVAL,
    error = raw.error,
  }
  local extra_tick = raw["extra-tick"] or raw.extra_tick
  if extra_tick ~= nil then
    local from, to = tostring(extra_tick):match("^%s*(%d+)%-(%d+)%s*$")
    from, to = tonumber(from), tonumber(to)
    if from and to and from < to then
      cfg.extra_tick_from, cfg.extra_tick_to = from, to
    else
      cfg.error = cfg.error or ("extra-tick must be <from>-<to> with from < to, got '"
        .. tostring(extra_tick) .. "'")
    end
  end
  local frame_cap = raw["frame-cap"] or raw.frame_cap
  if frame_cap ~= nil then
    local n = tonumber(frame_cap)
    if n and n == math.floor(n) and n >= 1 and n <= MAX_FRAME_CAP then
      cfg.frame_cap = n
    else
      cfg.error = cfg.error or ("frame-cap must be 1-" .. MAX_FRAME_CAP .. ", got '"
        .. tostring(frame_cap):sub(1, 20):gsub("%c", " ") .. "'")
    end
  end
  local hero_level = raw["hero-level"] or raw.hero_level
  if hero_level ~= nil then
    local n = tonumber(hero_level)
    if n and n == math.floor(n) and n >= MIN_HERO_LEVEL and n <= MAX_HERO_LEVEL then
      cfg.hero_level = n
    else
      cfg.error = cfg.error or ("hero-level must be a whole number " .. MIN_HERO_LEVEL .. "-"
        .. MAX_HERO_LEVEL .. ", got '" .. tostring(hero_level) .. "'")
    end
  end
  -- Owner directive (KR1 natural leveling): 1 keeps the plans' hero_level
  -- steps on KR1 with the XP ladder; default 0 drops them.
  local hero_insta = raw["hero-insta"] or raw.hero_insta
  if hero_insta ~= nil then
    local s = tostring(hero_insta)
    if s == "1" or s == "true" then
      cfg.hero_insta = true
    elseif s == "0" or s == "false" then
      cfg.hero_insta = false
    else
      cfg.error = cfg.error or ("hero-insta must be 1 or 0, got '"
        .. s:sub(1, 20):gsub("%c", " ") .. "'")
    end
  end
  -- TASK-475s: the ladder's threshold steps and its enemy seek (xp_ladder).
  for _, key in ipairs({ "hero-xp-step", "hero-seek" }) do
    local value = raw[key]
    if value == nil then value = raw[(key:gsub("%-", "_"))] end
    if value ~= nil then
      local on = parse_switch(value)
      if on == nil then
        cfg.error = cfg.error or (key .. " must be 1 or 0, got '"
          .. tostring(value):sub(1, 20):gsub("%c", " ") .. "'")
      else
        cfg[(key:gsub("%-", "_"))] = on
      end
    end
  end
  local hero_skills = raw["hero-skills"] or raw.hero_skills   -- TASK-478
  if hero_skills ~= nil then
    local n = tonumber(hero_skills)
    if n and n == math.floor(n) and n >= MIN_HERO_SKILL and n <= MAX_HERO_SKILL then
      cfg.hero_skills = n
    else
      cfg.error = cfg.error or ("hero-skills must be a whole number " .. MIN_HERO_SKILL .. "-"
        .. MAX_HERO_SKILL .. ", got '" .. tostring(hero_skills):sub(1, 20):gsub("%c", " ")
        .. "'")
    end
  end
  do  -- TASK-450r: one hero, kept by the host only (runner prepare_save)
    local room = raw["host-room-hero"] or raw.host_room_hero
    if room ~= nil then
      local list, why = parse_heroes(room)
      if not list then
        cfg.error = cfg.error or ("host-room-hero: " .. tostring(why))
      elseif #list ~= 1 then
        cfg.error = cfg.error or "host-room-hero takes one hero"
      elseif cfg.role ~= "host" and cfg.role ~= "client" then
        cfg.error = cfg.error or "host-room-hero is for co-op runs (role host or client)"
      else
        cfg.host_room_hero = list[1]
      end
    end
  end
  if raw.difficulty ~= nil then
    local n = side_difficulty(raw.difficulty, cfg.role)
    if n then
      cfg.difficulty = n
    else
      cfg.difficulty_ignored = tostring(raw.difficulty):sub(1, 20):gsub("%c", " ")
    end
  end
  local not_ready = raw["client-not-ready"]
  if not_ready == nil then not_ready = raw.client_not_ready end
  if not_ready ~= nil then
    local on = parse_switch(not_ready)
    if on == nil then
      cfg.error = cfg.error or ("client-not-ready must be 1 or 0, got '"
        .. tostring(not_ready):sub(1, 20):gsub("%c", " ") .. "'")
    else
      cfg.client_not_ready = on
    end
  end
  local repair = raw["save-repair"]
  if repair == nil then repair = raw.save_repair end
  if repair ~= nil then
    local on = parse_switch(repair)
    if on == nil then
      cfg.error = cfg.error or ("save-repair must be 1 or 0, got '"
        .. tostring(repair):sub(1, 20):gsub("%c", " ") .. "'")
    else
      cfg.save_repair = on
    end
  end
  local shared = raw["waves-shared"]
  if shared == nil then shared = raw.waves_shared end
  if shared ~= nil then
    local on = parse_switch(shared)
    if on == nil then
      cfg.error = cfg.error or ("waves-shared must be 1 or 0, got '"
        .. tostring(shared):sub(1, 20):gsub("%c", " ") .. "'")
    else
      cfg.waves_shared = on
    end
  end
  do  -- W16B: --mp-rally-sweep 0|1 and --mp-rally-sweep-interval <ticks>
    local sweep = raw["rally-sweep"]
    if sweep == nil then sweep = raw.rally_sweep end
    if sweep ~= nil then
      local on = parse_switch(sweep)
      if on == nil then
        cfg.error = cfg.error or ("rally-sweep must be 1 or 0, got '"
          .. tostring(sweep):sub(1, 20):gsub("%c", " ") .. "'")
      else
        cfg.rally_sweep = on
      end
    end
    local every = raw["rally-sweep-interval"]
    if every == nil then every = raw.rally_sweep_interval end
    if every ~= nil then
      local n = tonumber(every)
      if n and n == math.floor(n) and n >= 1 and n < math.huge then
        cfg.rally_sweep_interval = n
      else
        cfg.error = cfg.error or ("rally-sweep-interval must be a whole number >= 1, got '"
          .. tostring(every):sub(1, 20):gsub("%c", " ") .. "'")
      end
    end
  end
  -- TASK-484: once the loader's test-only templar switch; nothing reads
  -- cfg.xgame_test_tower since TASK-491 (kept so old run lines still parse).
  local test_tower = raw["xgame-test-tower"]
  if test_tower == nil then test_tower = raw.xgame_test_tower end
  if test_tower ~= nil then
    local on = parse_switch(test_tower)
    if on == nil then
      cfg.error = cfg.error or ("xgame-test-tower must be 1 or 0, got '"
        .. tostring(test_tower):sub(1, 20):gsub("%c", " ") .. "'")
    else
      cfg.xgame_test_tower = on
    end
  end
  -- TASK-258 test overrides, read by mod/net/version_check.lua at the first
  -- host or join: a wrong build id or version for the mismatch case.
  local fake_b = raw["fake-build-id"]
  if fake_b == nil then fake_b = raw.fake_build_id end
  if fake_b ~= nil then
    local text = tostring(fake_b)
    if text:match("^[0-9a-f]+$") and #text == FAKE_BUILD_ID_HEX then
      cfg.fake_build_id = text
    else
      cfg.error = cfg.error or ("fake-build-id must be " .. FAKE_BUILD_ID_HEX
        .. " lowercase hex, got '" .. text:sub(1, 20):gsub("%c", " ") .. "'")
    end
  end
  local fake_v = raw["fake-version"]
  if fake_v == nil then fake_v = raw.fake_version end
  if fake_v ~= nil then
    local text = tostring(fake_v)
    if text:match("^[0-9A-Za-z.-]+$") and #text <= MAX_FAKE_VERSION then
      cfg.fake_version = text
    else
      cfg.error = cfg.error or ("fake-version must be 1-" .. MAX_FAKE_VERSION
        .. " of [0-9A-Za-z.-], got '" .. text:sub(1, 20):gsub("%c", " ") .. "'")
    end
  end
  local addons_root = raw["addons-root"]
  if addons_root == nil then addons_root = raw.addons_root end
  if addons_root ~= nil then
    local text = tostring(addons_root)
    if text:match("^rally%-addons%-[a-z0-9]+$") and #text <= MAX_ADDONS_ROOT then
      cfg.addons_root = text
    else
      cfg.error = cfg.error or ("addons-root must be rally-addons- plus a-z 0-9 (at most "
        .. MAX_ADDONS_ROOT .. "), got '" .. text:sub(1, 20):gsub("%c", " ") .. "'")
    end
  end
  local snapshots = raw.snapshots
  if snapshots ~= nil then
    local on = parse_switch(snapshots)
    if on == nil then
      cfg.error = cfg.error or ("snapshots must be 1 or 0, got '"
        .. tostring(snapshots):sub(1, 20):gsub("%c", " ") .. "'")
    else
      cfg.snapshots = on
    end
  end
  local drop = raw["drop-pct"]
  if drop == nil then drop = raw.drop_pct end
  if drop ~= nil then
    local n = tonumber(drop)
    if n and n == math.floor(n) and n >= 0 and n <= MAX_DROP_PCT then
      cfg.drop_pct = n
    else
      cfg.error = cfg.error or ("drop-pct must be a whole number 0-" .. MAX_DROP_PCT
        .. ", got '" .. tostring(drop):sub(1, 20):gsub("%c", " ") .. "'")
    end
  end
  local ui_shots = raw["ui-shots"]
  if ui_shots == nil then ui_shots = raw.ui_shots end
  if ui_shots ~= nil then
    local on = parse_switch(ui_shots)
    if on == nil then
      cfg.error = cfg.error or ("ui-shots must be 1 or 0, got '"
        .. tostring(ui_shots):sub(1, 20):gsub("%c", " ") .. "'")
    else
      cfg.ui_shots = on
    end
  end
  -- TASK-479: the tower wheel's test pad (mod/ui/tower_pages.lua pad_count).
  local wheel_pad = raw["wheel-pad"]
  if wheel_pad == nil then wheel_pad = raw.wheel_pad end
  if wheel_pad ~= nil then
    local n = tonumber(wheel_pad)
    if n and n == math.floor(n) and n >= 0 and n <= MAX_WHEEL_PAD then
      cfg.wheel_pad = n
    else
      cfg.error = cfg.error or ("wheel-pad must be 0-" .. MAX_WHEEL_PAD .. ", got '"
        .. tostring(wheel_pad):sub(1, 20):gsub("%c", " ") .. "'")
    end
  end
  local session = raw["coop-session"]
  if session == nil then session = raw.coop_session end
  if session ~= nil then
    local on = parse_switch(session)
    if on == nil then
      cfg.error = cfg.error or ("coop-session must be 1 or 0, got '"
        .. tostring(session):sub(1, 20):gsub("%c", " ") .. "'")
    else
      cfg.coop_session = on
    end
  end
  -- TASK-441f: the session's list (mod/autotest/session_plans.lua); it
  -- turns the session on.
  local session_plans = raw["session-plans"] or raw.session_plans
  if session_plans ~= nil then
    local items, why = require("mod.autotest.session_plans").parse(session_plans, parse_heroes,
      function(name) return (pcall(require, "mod.autotest.plan_" .. name)) end)
    if not items then
      cfg.error = cfg.error or ("session-plans: " .. tostring(why))
    elseif cfg.coop_session == false then
      cfg.error = cfg.error or "session-plans needs coop-session 1 (or no coop-session flag)"
    else
      cfg.session_plans = items
      cfg.coop_session = true
    end
  end
  -- TASK-611: a session path (a, b, c, d or all) as the list, seeded upgrades.
  local seq = raw["session-seq"] or raw.session_seq
  if seq ~= nil then
    local list, gaps = require("mod.autotest.session_plans").seq_expand(seq)
    if not list then
      cfg.error = cfg.error or ("session-seq: " .. tostring(gaps))
    elseif cfg.session_plans or cfg.coop_session == false then
      cfg.error = cfg.error or "session-seq sets the list: not with session-plans or coop-session 0"
    else
      local items, why = require("mod.autotest.session_plans").parse(list, parse_heroes,
        function(name) return (pcall(require, "mod.autotest.plan_" .. name)) end)
      if not items then
        cfg.error = cfg.error or ("session-seq: " .. tostring(why))
      else
        cfg.session_plans, cfg.coop_session = items, true
        cfg.session_seq, cfg.session_seq_gaps = true, gaps
      end
    end
  end
  -- TASK-698: the save-persistence matrix (session_seq's seed and level-end
  -- save check): a path's list, or for d the given session-plans list.
  local stress = raw["save-stress"] or raw.save_stress
  if stress ~= nil then
    local v = (tostring(stress):lower():gsub("%s", ""))
    local list = M.SAVE_STRESS_PATHS[v]
    if v == "d" then
      if not cfg.session_plans or cfg.session_seq then
        cfg.error = cfg.error or ("save-stress d needs --mp-session-plans (the rig's client"
          .. " kill reads only that list), not session-seq")
      else
        cfg.session_seq, cfg.save_stress, cfg.session_seq_gaps = true, "d", {}
      end
    elseif not list then
      cfg.error = cfg.error or ("save-stress must be a, b, c, d or all, got '"
        .. v:sub(1, 12):gsub("%c", " ") .. "'")
    elseif cfg.session_plans or cfg.coop_session == false then
      cfg.error = cfg.error or ("save-stress sets the list: not with session-plans,"
        .. " session-seq or coop-session 0")
    else
      local items, why = require("mod.autotest.session_plans").parse(list, parse_heroes,
        function(name) return (pcall(require, "mod.autotest.plan_" .. name)) end)
      if not items then
        cfg.error = cfg.error or ("save-stress: " .. tostring(why))
      else
        cfg.session_plans, cfg.coop_session = items, true
        cfg.session_seq, cfg.save_stress = true, v
        local gaps = {}
        if v == "a" or v == "all" then
          gaps[#gaps + 1] = { path = "a", cause = M.SAVE_STRESS_GAPS.map }
        end
        if v == "all" then gaps[#gaps + 1] = { path = "d", cause = M.SAVE_STRESS_GAPS.d } end
        cfg.session_seq_gaps = gaps
      end
    end
  end
  -- Both plant and restore this side's slot 9 (.ui_kept copies), and the
  -- session needs a peer.
  if cfg.coop_session and cfg.ui_shots then
    cfg.error = cfg.error or "coop-session and ui-shots can't run together"
  end
  if cfg.coop_session and cfg.role == "solo" then
    cfg.error = cfg.error or "coop-session needs role host or client"
  end
  local plant = raw["session-plant"]   -- TASK-557 G1 (runner session_plant)
  if plant == nil then plant = raw.session_plant end
  if plant ~= nil then
    local n = tonumber(plant)
    if not (n and n == math.floor(n) and n >= 1 and n <= M.SESSION_PLANT_MAX) then
      cfg.error = cfg.error or ("session-plant must be a whole number 1-" .. M.SESSION_PLANT_MAX
        .. ", got '" .. tostring(plant):sub(1, 20):gsub("%c", " ") .. "'")
    elseif not cfg.coop_session then
      cfg.error = cfg.error or "session-plant needs coop-session 1 or session-plans"
    else
      cfg.session_plant = n
    end
  end
  local progress = raw["coop-session-progress"]
  if progress == nil then progress = raw.coop_session_progress end
  if progress ~= nil then
    local on = parse_switch(progress)
    if on == nil then
      cfg.error = cfg.error or ("coop-session-progress must be on or off, got '"
        .. tostring(progress):sub(1, 20):gsub("%c", " ") .. "'")
    elseif not cfg.coop_session then
      cfg.error = cfg.error or "coop-session-progress needs coop-session 1"
    else
      cfg.coop_session_progress = on
    end
  end
  local host_kill = raw["host-kill"]
  if host_kill == nil then host_kill = raw.host_kill end
  if host_kill ~= nil then
    local on = parse_switch(host_kill)
    if on == nil then
      cfg.error = cfg.error or ("host-kill must be 1 or 0, got '"
        .. tostring(host_kill):sub(1, 20):gsub("%c", " ") .. "'")
    else
      cfg.host_kill = on
    end
  end
  -- A session run fails with fewer levels won than it plays; solo has no host.
  if cfg.host_kill and cfg.coop_session then
    cfg.error = cfg.error or "host-kill and coop-session can't run together"
  end
  if cfg.host_kill and cfg.role == "solo" then
    cfg.error = cfg.error or "host-kill needs role host or client"
  end
  local withhold = raw["withhold-loaded"]
  if withhold == nil then withhold = raw.withhold_loaded end
  if withhold ~= nil then
    local text = tostring(withhold)
    if text ~= "host" and text ~= "client" then
      cfg.error = cfg.error or ("withhold-loaded must be host or client, got '"
        .. text:sub(1, 20):gsub("%c", " ") .. "'")
    elseif cfg.role == "solo" then
      cfg.error = cfg.error or "withhold-loaded needs role host or client"
    else
      cfg.withhold_loaded = text
    end
  end
  local calloff = raw["calloff-wait"]   -- TASK-557 F1 (calloff_wait.lua)
  if calloff == nil then calloff = raw.calloff_wait end
  if calloff ~= nil then
    local n = tonumber(calloff)
    if not (n and n == math.floor(n) and n >= 1 and n <= M.CALLOFF_WAIT_MAX_S) then
      cfg.error = cfg.error or ("calloff-wait must be a whole number 1-" .. M.CALLOFF_WAIT_MAX_S
        .. ", got '" .. tostring(calloff):sub(1, 20):gsub("%c", " ") .. "'")
    elseif cfg.role == "solo" then
      cfg.error = cfg.error or "calloff-wait needs role host or client"
    else
      cfg.calloff_wait = n
    end
  end
  if raw.hop ~= nil then
    local text = tostring(raw.hop)
    if not text:match("^kr[123]$") then
      cfg.error = cfg.error or ("hop must be kr1, kr2 or kr3, got '"
        .. text:sub(1, 20):gsub("%c", " ") .. "'")
    elseif cfg.role == "solo" then
      cfg.error = cfg.error or "hop is for co-op runs (role host or client)"
    else
      cfg.hop = text
    end
  end
  if raw.onward ~= nil then
    local text = tostring(raw.onward)
    if not text:match("^kr[123]$") then
      cfg.error = cfg.error or ("onward must be kr1, kr2 or kr3, got '"
        .. text:sub(1, 20):gsub("%c", " ") .. "'")
    elseif cfg.role == "solo" then
      cfg.error = cfg.error or "onward is for co-op runs (role host or client)"
    else
      cfg.onward = text
    end
  end
  -- TASK-396: a One Kingdom session with this set (mod/coop/fuse.lua);
  -- without it the run is vanilla, with no cross-game content.
  if raw.fuse ~= nil then
    local set, why = require("mod.coop.fuse").parse(raw.fuse)
    cfg.fuse = set
    if not set then cfg.error = cfg.error or why end
  end
  -- TASK-710: this side's ruleset (mod/coop/classic_rules.lua local_pick).
  -- W15j: without --mp-ruleset an autotest run is okr, never the player's
  -- rally-settings.txt (a Classic run has no Frontiers or Origins towers).
  -- A host's ru still wins on a joiner.
  if raw.ruleset == nil then
    cfg.ruleset = "okr"
  else
    local text = tostring(raw.ruleset)
    if rawget(RULESETS, text) == true then
      cfg.ruleset = text
    else
      cfg.error = cfg.error or ("ruleset must be okr or classic, got '"
        .. text:sub(1, 20):gsub("%c", " ") .. "'")
    end
  end
  local fuse_proof = raw["fuse-proof"] or raw.fuse_proof
  if fuse_proof ~= nil then
    local text = tostring(fuse_proof)
    if not text:match("^kr[23]$") then
      cfg.error = cfg.error or ("fuse-proof must be kr2 or kr3, got '"
        .. text:sub(1, 20):gsub("%c", " ") .. "'")
    elseif cfg.role ~= "solo" then
      cfg.error = cfg.error or "fuse-proof is for solo runs"
    elseif not (cfg.fuse and cfg.fuse[text]) then
      cfg.error = cfg.error or ("fuse-proof " .. text .. " needs --mp-fuse with that campaign")
    else
      cfg.fuse_proof = text
    end
  end
  -- TASK-387c-1t: the two-player journey (mod/autotest/fuse_coop.lua).
  local fuse_coop = raw["fuse-coop"] or raw.fuse_coop
  if fuse_coop ~= nil then
    local text = tostring(fuse_coop)
    if not text:match("^kr[23]$") then
      cfg.error = cfg.error or ("fuse-coop must be kr2 or kr3, got '"
        .. text:sub(1, 20):gsub("%c", " ") .. "'")
    elseif cfg.role ~= "host" and cfg.role ~= "client" then
      cfg.error = cfg.error or "fuse-coop is for co-op runs (role host or client)"
    elseif not (cfg.fuse and cfg.fuse[text]) then
      cfg.error = cfg.error or ("fuse-coop " .. text .. " needs --mp-fuse with that campaign")
    elseif cfg.fuse_proof or cfg.coop_session then
      cfg.error = cfg.error or "fuse-coop goes with neither --mp-fuse-proof nor"
        .. " --mp-coop-session"
    else
      cfg.fuse_coop = text
    end
  end
  -- TASK-428: a plan name means that game's plan. The proof's level and
  -- fuse-coop's leg 1 are the target game's, so an unprefixed plan (level01)
  -- names its plan (kr3_level01), read directly while KR1 still runs
  -- (runner use_plan prefixes only the running game's).
  -- TASK-441f: a kr2_/kr3_ item journeys to that game.
  for _, item in ipairs(cfg.session_plans or {}) do
    if item.game ~= "kr1" and not (cfg.fuse and cfg.fuse[item.game]) then
      cfg.error = cfg.error or ("session-plans " .. item.plan .. " needs --mp-fuse with that"
        .. " campaign")
    end
  end
  local target = cfg.fuse_proof or cfg.fuse_coop
  if target and not cfg.plan:find("^kr%d_") then cfg.plan = target .. "_" .. cfg.plan end
  local fuse_win = raw["fuse-win"] or raw.fuse_win
  if fuse_win ~= nil then
    local text = tostring(fuse_win)
    if text ~= "1" and text ~= "0" then
      cfg.error = cfg.error or ("fuse-win must be 1 or 0, got '"
        .. text:sub(1, 20):gsub("%c", " ") .. "'")
    elseif text == "1" and cfg.fuse_proof ~= "kr2" then
      cfg.error = cfg.error or "fuse-win needs --mp-fuse-proof kr2"
    else
      cfg.fuse_win = text == "1"
    end
  end
  local edge_shots = raw["fuse-edge-shots"] or raw.fuse_edge_shots
  if edge_shots ~= nil then
    local text = tostring(edge_shots)
    if text ~= "1" and text ~= "0" then
      cfg.error = cfg.error or ("fuse-edge-shots must be 1 or 0, got '"
        .. text:sub(1, 20):gsub("%c", " ") .. "'")
    elseif text == "1" and (cfg.fuse_coop or cfg.coop_session) then
      cfg.error = cfg.error or "fuse-edge-shots goes with neither --mp-fuse-coop nor"
        .. " --mp-coop-session (each switches the map itself)"
    elseif text == "1" and not (cfg.fuse and cfg.fuse.kr2) then
      cfg.error = cfg.error or "fuse-edge-shots needs --mp-fuse with Frontiers (1)"
    elseif text == "1" and cfg.fuse_proof then
      cfg.error = cfg.error or "fuse-edge-shots and fuse-proof both switch: use one"
    else
      cfg.fuse_edge_shots = text == "1"
    end
  end
  local world_flags = raw["world-flags"] or raw.world_flags
  if world_flags ~= nil then
    local text = tostring(world_flags)
    if text ~= "1" and text ~= "0" then
      cfg.error = cfg.error or ("world-flags must be 1 or 0, got '"
        .. text:sub(1, 20):gsub("%c", " ") .. "'")
    elseif text == "1" and not cfg.fuse then
      cfg.error = cfg.error or "world-flags needs --mp-fuse (a One Kingdom session)"
    elseif text == "1" and (cfg.fuse_edge_shots or cfg.fuse_proof or cfg.fuse_coop
        or cfg.coop_session) then
      cfg.error = cfg.error or "world-flags goes with no other switch that moves maps"
    else
      cfg.world_flags = text == "1"
    end
  end
  local world_shots = raw["world-shots"] or raw.world_shots
  if world_shots ~= nil then
    local text = tostring(world_shots)
    if text ~= "1" and text ~= "0" then
      cfg.error = cfg.error or ("world-shots must be 1 or 0, got '"
        .. text:sub(1, 20):gsub("%c", " ") .. "'")
    elseif text == "1" and not cfg.fuse then
      cfg.error = cfg.error or "world-shots needs --mp-fuse (a One Kingdom session)"
    elseif text == "1" and (cfg.fuse_edge_shots or cfg.fuse_proof or cfg.fuse_coop
        or cfg.coop_session) then
      cfg.error = cfg.error or "world-shots goes with no other switch that moves maps"
    else
      cfg.world_shots = text == "1"
    end
  end
  local shot_variant = raw["world-shot-variant"] or raw.world_shot_variant
  if shot_variant ~= nil then
    local text = tostring(shot_variant)
    if text ~= "small" and text ~= "nocache" then
      cfg.error = cfg.error or ("world-shot-variant must be small or nocache, got '"
        .. text:sub(1, 20):gsub("%c", " ") .. "'")
    else
      cfg.world_shot_variant = text
    end
  end
  -- W21C-08: the one-shot forced world move failure (mod/coop/world_move.lua
  -- reads runner.cfg.world_move_fail and clears it when it fires).
  local move_fail = raw["world-move-fail"] or raw.world_move_fail
  if move_fail ~= nil then
    local text = tostring(move_fail)
    if text ~= "commit" and text ~= "queue" and text ~= "init" and text ~= "prepare" then
      cfg.error = cfg.error or ("world-move-fail must be commit, queue, init or prepare, got '"
        .. text:sub(1, 20):gsub("%c", " ") .. "'")
    elseif not cfg.fuse then
      cfg.error = cfg.error or "world-move-fail needs --mp-fuse (a One Kingdom session)"
    else
      cfg.world_move_fail = text
    end
  end
  local world_traverse = raw["world-traverse"] or raw.world_traverse
  if world_traverse ~= nil then
    local text = tostring(world_traverse)
    if text ~= "1" and text ~= "0" and text ~= "2" then
      cfg.error = cfg.error or ("world-traverse must be 1 or 0 (2: after the join), got '"
        .. text:sub(1, 20):gsub("%c", " ") .. "'")
    elseif text ~= "0" and not cfg.fuse then
      cfg.error = cfg.error or "world-traverse needs --mp-fuse (a One Kingdom session)"
    elseif text ~= "0" and (cfg.fuse_edge_shots or cfg.fuse_proof or cfg.fuse_coop
        or cfg.coop_session or cfg.world_flags) then
      cfg.error = cfg.error or "world-traverse goes with no other switch that moves maps"
    elseif text == "2" and cfg.role ~= "host" and cfg.role ~= "client" then
      cfg.error = cfg.error or "world-traverse 2 needs a co-op role (host or client)"
    else
      cfg.world_traverse = text == "1"
      cfg.world_traverse_joined = text == "2" or nil
    end
  end
  local plant_world = raw["plant-world"] or raw.plant_world
  if plant_world ~= nil then
    local text = tostring(plant_world)
    if text ~= "1" and text ~= "0" then
      cfg.error = cfg.error or ("plant-world must be 1 or 0, got '"
        .. text:sub(1, 20):gsub("%c", " ") .. "'")
    elseif text == "1" and not (cfg.fuse and cfg.fuse.kr2 and cfg.fuse.kr3) then
      cfg.error = cfg.error or "plant-world needs --mp-fuse 1,2 (all three games)"
    elseif text == "1" and (cfg.ui_shots or cfg.session_plant) then
      cfg.error = cfg.error
        or "plant-world goes with no other slot plant (ui-shots, session-plant)"
    else
      cfg.plant_world = text == "1"
    end
  end
  local spell_cb = raw["spell-cb-test"] or raw.spell_cb_test
  if spell_cb ~= nil then
    local text = tostring(spell_cb)
    if text ~= "rain" and text ~= "thunder" and text ~= "toggle" then
      cfg.error = cfg.error or ("spell-cb-test must be rain, thunder or toggle, got '"
        .. text:sub(1, 20):gsub("%c", " ") .. "'")
    else
      cfg.spell_cb_test = text
    end
  end
  -- W21C-13: --mp-keep-slots 1 leaves the slot files the run wrote for the
  -- next run (runner ui_restore_on_exit skips the put-back, drops .ui_kept).
  local keep_slots = raw["keep-slots"] or raw.keep_slots
  if keep_slots ~= nil then
    local s = tostring(keep_slots)
    if s == "1" or s == "true" then
      cfg.keep_slots = true
    elseif s ~= "0" and s ~= "false" then
      cfg.error = cfg.error or ("keep-slots must be 1 or 0, got '"
        .. s:sub(1, 20):gsub("%c", " ") .. "'")
    end
  end
  -- W23C-01 (W23B-05): --mp-session-resume 1, a relaunched joiner's second
  -- life: its boot keeps slot 9 as life 1 saved it (no put-back, no plant)
  -- and its co-op record (runner use_own_save_files, session_plant).
  local resume = raw["session-resume"]
  if resume == nil then resume = raw.session_resume end
  if resume ~= nil then
    local s = tostring(resume)
    if s ~= "1" and s ~= "0" then
      cfg.error = cfg.error or ("session-resume must be 1 or 0, got '"
        .. s:sub(1, 20):gsub("%c", " ") .. "'")
    elseif s == "1" and not (cfg.coop_session and cfg.role == "client") then
      cfg.error = cfg.error or "session-resume needs coop-session 1 and role client"
    elseif s == "1" and (cfg.session_plant or cfg.ui_shots or cfg.plant_world) then
      cfg.error = cfg.error
        or "session-resume goes with no slot plant (session-plant, ui-shots, plant-world)"
    else
      cfg.session_resume = s == "1"
    end
  end
  -- W13 (R17): a co-op session's checkbox op plays Lightning Bolt at the top
  -- level, as rain is (runner UPGRADE_TOP): mount_mask's --mp-thunder-test
  -- 5,<the other spell's pick>, in memory only (mp_thunder.txt untouched),
  -- unless that switch is given. Read through a view: raw is not changed.
  local mask_raw = raw
  if cfg.spell_cb_test and cfg.coop_session and raw["thunder-test"] == nil
      and raw.thunder_test == nil then
    local pick = cfg.spell_cb_test == "rain" and "thunder" or "rain"
    mask_raw = setmetatable({ ["thunder-test"] = M.SPELL_CB_THUNDER .. "," .. pick },
      { __index = raw })
  end
  -- TASK-409: the test-run-only mount switch lives in its own file, which
  -- releases leave out; a missing file is a silent no-op.
  pcall(function() require("mod.autotest.mount_mask").configure(cfg, mask_raw) end)
  -- --mp-log-tag: cfg.file_tag goes after the role in every file name.
  cfg.file_tag = ""
  local log_tag = raw["log-tag"] or raw.log_tag
  if log_tag ~= nil then
    local tag = tostring(log_tag):gsub("[^A-Za-z0-9_%-]", ""):sub(1, MAX_LOG_TAG)
    if tag ~= "" then cfg.file_tag = "_" .. tag end
  end
  if raw.heroes ~= nil then
    local list, why = parse_heroes(raw.heroes)
    cfg.heroes = list
    if not list then cfg.error = cfg.error or why end
  end
  if type(raw.join) == "string" then
    cfg.join = raw.join:gsub("%s", "")
  elseif raw.join ~= nil then
    cfg.error = cfg.error or "join must be a string (IDs don't fit in a JSON number)"
  end
  if raw.port ~= nil then
    local port = tonumber(raw.port)
    if port and port == math.floor(port) and port >= 1 and port <= MAX_PORT then
      cfg.port = port
    else
      cfg.error = cfg.error or ("port must be 1-" .. MAX_PORT .. ", got '"
        .. tostring(raw.port) .. "'")
    end
  end
  if not cfg.error and not VALID_ROLES[cfg.role or ""] then
    cfg.error = "unknown role '" .. tostring(cfg.role) .. "' (use host, client or solo)"
  end
  if not cfg.error and cfg.pause_role and not VALID_ROLES[cfg.pause_role] then
    cfg.error = "unknown pause-role '" .. cfg.pause_role .. "' (use host, client or solo)"
  end
  if not cfg.error and not VALID_TRANSPORTS[cfg.transport] then
    cfg.error = "unknown transport '" .. cfg.transport .. "' (use steam or loopback)"
  end
  if not cfg.error and cfg.role == "client" and cfg.transport ~= "loopback"
      and (not cfg.join or cfg.join == "") then
    cfg.error = "client role needs --mp-join <steam id or lobby id>"
  end
  -- W26B (W25A-08): --mp-loopback-seat <2..6>, a relaunched loopback joiner
  -- claims the seat its killed life had (runner: set_backend's opts.seat).
  local seat_raw = raw["loopback-seat"]
  if seat_raw == nil then seat_raw = raw.loopback_seat end
  if seat_raw ~= nil and not cfg.error then
    local seat = tonumber(seat_raw)
    if not (seat and seat % 1 == 0 and seat >= 2 and seat <= M.LOOPBACK_SEAT_MAX) then
      cfg.error = "loopback-seat must be 2-" .. M.LOOPBACK_SEAT_MAX .. ", got '"
        .. tostring(seat_raw):sub(1, 20):gsub("%c", " ") .. "'"
    elseif cfg.role ~= "client" or cfg.transport ~= "loopback" then
      cfg.error = "loopback-seat needs role client and transport loopback"
    else
      cfg.loopback_seat = seat
    end
  end
  -- W32A-01 (TASK-711): --mp-players <2..6>, the seats the host waits for
  -- before it starts (runner step_hosting); without it the first joiner starts.
  local players_raw = raw.players
  if players_raw ~= nil and not cfg.error then
    local n = tonumber(players_raw)
    if not (n and n % 1 == 0 and n >= 2 and n <= M.LOOPBACK_SEAT_MAX) then
      cfg.error = "players must be 2-" .. M.LOOPBACK_SEAT_MAX .. ", got '"
        .. tostring(players_raw):sub(1, 20):gsub("%c", " ") .. "'"
    elseif cfg.role ~= "host" and cfg.role ~= "client" then
      cfg.error = "players needs a co-op role (host or client)"
    elseif n > 2 and cfg.transport ~= "loopback" then
      cfg.error = "players above 2 needs transport loopback"
    else
      cfg.players = n
    end
  end
  if cfg.ticks < 1 then cfg.ticks = M.DEFAULT_TICKS end
  return cfg
end

-- The game's own arguments that make director:init create and activate a
-- slot on the player's save files before the runner's first frame
-- (TASK-084). They also skip the settings dialog, which the boot stub now
-- skips on every boot (TASK-323); the slot and global names are set before
-- love.load (runner M.set_save_names), but slot_1 is activated before the
-- first frame's checks. main_utils.parse_args reads exactly "-level" and
-- "-screen" (has_arg: table.contains(arg, "-" .. key), all/main_utils.lua
-- :17-24, :98-100, :130-132); apply_params then sets skip_settings_dialog
-- (:302-303) and director:init creates and activates slot_1.lua
-- (all/director.lua:117-122). "-level=1" style forms are not read.
local SAVE_SKIPPING_FLAGS = { ["-level"] = true, ["-screen"] = true }

-- Remove those flags and the value after each from args, as the game would
-- read them (any key, as table.contains uses pairs). Returns the flags found.
local function strip_save_skipping_flags(args)
  local found = {}
  if type(args) ~= "table" then return found end
  local again = true
  while again do
    again = false
    for i, v in ipairs(args) do
      if SAVE_SKIPPING_FLAGS[v] then
        found[#found + 1] = v
        if args[i + 1] ~= nil then table.remove(args, i + 1) end
        table.remove(args, i)
        again = true
        break
      end
    end
  end
  for k, v in pairs(args) do      -- keys outside 1..#args (arg[0], negatives)
    if SAVE_SKIPPING_FLAGS[v] then
      found[#found + 1] = v
      args[k] = nil
    end
  end
  return found
end

-- Load the autotest config. Returns nil when autotest is not requested.
-- When requested but invalid, returns a table with .error set.
function M.load()
  local cfg = nil
  local ok, err = pcall(function()
    local dir = M.game_dir()
    local raw = parse_args(rawget(_G, "arg"))
    local source = "args"
    if not raw then
      raw = read_json_file(dir .. M.JSON_FILE)
      source = M.JSON_FILE
    end
    if raw then
      cfg = normalize(raw, source)
      cfg.game_dir = dir
      local found = strip_save_skipping_flags(rawget(_G, "arg"))
      if #found > 0 then
        cfg.error = "game arg " .. table.concat(found, " ") .. " would start the game on the"
          .. " player's save files before the save redirect; removed, not starting"
      end
    end
  end)
  if not ok then
    return { error = "config load failed: " .. tostring(err), game_dir = M.game_dir() }
  end
  return cfg
end

return M
