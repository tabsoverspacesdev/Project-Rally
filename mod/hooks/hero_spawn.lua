-- hooks/hero_spawn.lua — Multi-hero spawning with cinematic intro
--
-- Spawns heroes sequentially with a camera zoom effect:
-- 1. Dim overlay fades in, notifications suppressed
-- 2. Camera zooms to each hero's spawn position (4 seconds per hero)
-- 3. Steam player name + hero name displayed
-- 4. Camera returns to normal, overlay fades out, notifications released
--
-- Usage:
--   hero_spawn.check_spawn_additional_heroes()
--   hero_spawn.update_cinematic()           -- call from lockstep.update
--   hero_spawn.apply_cinematic_camera()     -- call in love.draw (before original)
--   hero_spawn.restore_cinematic_camera()   -- call in love.draw (after original)
--   hero_spawn.draw_cinematic_overlay()     -- call from present()

local M = {}

local hero = require("mod.coop.hero")
local profile = require("mod.coop.game_profile")
local util = require("mod.util")
local xhero = require("mod.coop.xhero")
local hero_save = require("mod.coop.hero_save")
local intro_art = require("mod.ui.hero_intro_art")
local log = require("mod.logger").get("HERO_SPAWN")

--------------------------------------------------------------------------------
-- State
--------------------------------------------------------------------------------

M._heroes_spawned = false
M._hero_diag_frame = nil
M._peer_hero_statuses = nil

-- Notification dismiss/restore (notifications show naturally, dismissed for cinematic)

-- Loading screen state
M._loading_screen = false   -- True when showing MP loading screen (sync start wait)
M._loading_level_idx = nil  -- Level index for themed background

-- Cinematic state
M._cin = {
  active = false,
  phase = "idle",       -- idle, fade_in, hero, fade_out, done
  start_frame = 0,      -- _mp_frame when current phase started
  hero_idx = 0,
  hero_spawned = false,
  hero_wait = 0,        -- frames the current hero's panel has held (arrival)
  hero_wait_frame = 0,  -- _mp_frame hero_wait last counted
  hero_arrived = false,
  hero_holding = false,
  heroes = {},          -- [{pid, hero_template, spawn_pos, steam_name, already_exists}]
  overlay_alpha = 0,

  -- Camera: centre (world units) and zoom this frame, the eased leg it is on,
  -- and the game's own view when the intro started (M._camera_origin).
  cam_x = 0,
  cam_y = 0,
  cam_zoom = 1,
  cam_leg = nil,
  cam_view = nil,
  cam_orig_scale = nil,
  cam_orig_origin_x = nil,
  cam_orig_origin_y = nil,
}

-- Timing constants (using _mp_frame which ticks once per present() at ~60fps)
local FADE_IN_FRAMES = 50        -- ~0.8 second
local HERO_FRAMES = 180           -- 3 seconds per hero
local HERO_SPAWN_FRAME = 30       -- spawn hero ~0.5s in
local FADE_OUT_FRAMES = 70        -- ~1.2 seconds
local CAMERA_ZOOM = 1.8
local CAMERA_PAN_FRAMES = 60      -- one eased move to a hero (~1 second)
-- A hero still playing its arrival animation holds its panel (TASK-187):
local ARRIVE_ANIMATION = "respawn" -- KRF/KRO heroes teleport in with it
local HERO_HOLD_FRAME = 45         -- panel clock stops here (text fully in)
local HERO_ARRIVE_MAX_FRAMES = 240 -- longest hold (~4 s), then go on anyway

-- Player colors
local PLAYER_COLORS = {
  {100, 180, 255},  -- P1: Blue
  {255, 160, 60},   -- P2: Orange
  {100, 255, 100},  -- P3: Green
  {255, 100, 100},  -- P4: Red
}

-- Hero portrait indices come from hero.get_hero_info(template).portrait
-- which is the authoritative source (matches map_data.lua hero_data table).
-- DO NOT use a separate lookup table — it WILL get out of sync.

M.lobby_ready = false
M.player_count = 1
M.local_player_id = 1

--------------------------------------------------------------------------------
-- Initialization
--------------------------------------------------------------------------------

function M.init(opts)
  if not opts then return end
  if opts.lobby_ready ~= nil then M.lobby_ready = opts.lobby_ready end
  if opts.player_count then M.player_count = opts.player_count end
  if opts.local_player_id then M.local_player_id = opts.local_player_id end
end

function M.set_state(opts)
  if not opts then return end
  if opts.lobby_ready ~= nil then M.lobby_ready = opts.lobby_ready end
  if opts.player_count then M.player_count = opts.player_count end
  if opts.local_player_id then M.local_player_id = opts.local_player_id end
  if opts.peer_hero_statuses then M._peer_hero_statuses = opts.peer_hero_statuses end
end

function M.set_peer_hero_status(pid, status)
  if not M._peer_hero_statuses then M._peer_hero_statuses = {} end
  M._peer_hero_statuses[pid] = {
    xp = status.xp or 0,
    skills = status.skills or {},
  }
  log.info("Stored hero status for P%d: xp=%d", pid, status.xp or 0)
end

--------------------------------------------------------------------------------
-- Notification Dismiss & Restore
--
-- In multiplayer, notifications (NEW TOWER UPGRADES, INSTRUCTIONS, etc.) show
-- normally while waiting for players. When all players load in:
--   1. Dismiss the notification (if open) and save its ID
--   2. Play the cinematic hero spawn animation
--   3. After cinematic, re-show the notification IF the user hadn't closed it
--
-- Notifications never pause the game in MP (force-unpause handles that).
--------------------------------------------------------------------------------

-- Track notification state for dismiss/restore
M._noti_saved_id = nil          -- The notification ID that was open when we dismissed
M._noti_user_closed = false     -- True if user manually closed the notification
M._noti_hook_installed = false  -- True if we hooked hide() to detect user close

local function get_notiview()
  local game_gui = package.loaded["all-desktop.game_gui"] or package.loaded["game_gui"]
  if game_gui and game_gui.notiview then return game_gui.notiview end
  return nil
end

-- Hook notiview show/hide to track the current notification ID and user closes.
-- These hooks DON'T block anything — just observe.
local function hook_notiview_tracking()
  if M._noti_hook_installed then return end

  pcall(function()
    local notiview = get_notiview()
    if not notiview then return end
    if notiview._mp_tracking_hooked then
      M._noti_hook_installed = true
      return
    end

    -- Hook show() to record the current notification ID
    notiview._mp_original_show = notiview.show
    notiview.show = function(self, id, no_transition, force_show)
      M._noti_current_id = id  -- Track what's being shown
      return notiview._mp_original_show(self, id, no_transition, force_show)
    end

    -- Hook hide() to detect user-initiated close
    notiview._mp_original_hide = notiview.hide
    notiview.hide = function(self, no_transition)
      if not M._noti_force_dismissing then
        M._noti_user_closed = true
        log.info("User manually closed notification")
      end
      M._noti_current_id = nil
      return notiview._mp_original_hide(self, no_transition)
    end

    notiview._mp_tracking_hooked = true
    M._noti_hook_installed = true
    log.info("NotificationView show/hide hooked for tracking (no blocking)")
  end)
end

-- Force-dismiss any open notification, saving its ID for later restore
function M.dismiss_notification_for_cinematic()
  pcall(function()
    local notiview = get_notiview()
    if not notiview then return end

    -- Check if notification is currently visible
    if notiview.hidden == false and M._noti_current_id then
      M._noti_saved_id = M._noti_current_id
      M._noti_force_dismissing = true  -- Flag so hide() hook knows it's us
      notiview:hide(true)              -- Instant dismiss (no_transition=true)
      M._noti_force_dismissing = false
      log.info("Dismissed notification for cinematic (saved id=%s)", tostring(M._noti_saved_id))
    else
      M._noti_saved_id = nil
      log.info("No notification open to dismiss")
    end
  end)
end

-- Re-show the saved notification after cinematic (if user didn't close it)
function M.restore_notification_after_cinematic()
  if M._noti_user_closed then
    log.info("Not restoring notification — user already closed it")
    M._noti_saved_id = nil
    return
  end
  if not M._noti_saved_id then
    log.info("No saved notification to restore")
    return
  end

  pcall(function()
    local notiview = get_notiview()
    if not notiview then return end

    log.info("Restoring notification after cinematic: %s", tostring(M._noti_saved_id))
    notiview:show(M._noti_saved_id)
    M._noti_saved_id = nil
  end)
end

-- Public: initialize notification state for a new level
function M.init_notifications()
  M._noti_saved_id = nil
  M._noti_current_id = nil
  M._noti_user_closed = false
  M._noti_force_dismissing = false
  hook_notiview_tracking()
  log.info("Notification dismiss/restore initialized")
end

--------------------------------------------------------------------------------
-- Steam Name + Hero Name Helpers
--------------------------------------------------------------------------------

-- Display name for a player: transport's name API (Steam persona, or the
-- loopback "Host"/"Player N"), with "Player N" as the final fallback.
local function get_player_name(pid)
  local ok, name = pcall(function()
    return require("mod.net.transport").get_player_name(pid)
  end)
  if ok and type(name) == "string" and name ~= "" then return name end
  return "Player " .. tostring(pid)
end

local function get_hero_display_name(template)
  if not template then return "Unknown" end
  local name = template:gsub("hero_", ""):gsub("_", " ")
  return name:gsub("(%a)([%w_']*)", function(first, rest)
    return first:upper() .. rest:lower()
  end)
end

-- TASK-482 (BATCH-15, r2 note 1): the record this player's own ported hero
-- t was picked with. lockstep.send_hero_select sends the running map's save
-- status, so a pick on its home game's map sent that game's save (the rally
-- save in a session, hero_picks.save_name); a pick on KR1's map sent this
-- save's `running`. As in xhero.start_status, xp 0 is no record. Never throws.
local function own_pick_record(t, running)
  local ok, rec = pcall(function()
    local storage = package.loaded["storage"]
    local name = require("mod.coop.hero_picks").save_name(xhero.home(t))
    if not name or type(storage) ~= "table" or type(storage.load_lua) ~= "function" then
      return nil
    end
    local ud = storage:load_lua(name)
    local st = type(ud) == "table" and type(ud.heroes) == "table"
      and type(ud.heroes.status) == "table" and ud.heroes.status[t] or nil
    if type(st) == "table" and type(st.xp) == "number" and st.xp > 0 then return st end
    return nil
  end)
  if ok and rec then return rec end
  return running
end

-- TASK-507: player pid's stored status for hero t, or nil when it was kept
-- for another hero (a pick of an earlier leg: its xp and skills are not t's).
-- A status without a hero (start_battle's) is taken as before.
local function peer_status(pid, t)
  local st = M._peer_hero_statuses and M._peer_hero_statuses[pid]
  if type(st) == "table" and type(st.hero) == "string" and st.hero ~= t then return nil end
  return st
end

-- Lookup hero stats from map_data (health, damage, range, speed as 1-8 values;
-- nil when the game's hero_data has none, as in KRF and KRO: never invented).
-- Also gets skill names and player's skill levels from save data
local function lookup_hero_stats(hero_template, pid)
  local stats = nil
  local skills = {}  -- {name = level}
  local hero_level = 1

  pcall(function()
    -- Get fixed stats from screen_map.hero_data
    local screen_map = package.loaded["all-desktop.screen_map"] or package.loaded["screen_map"]
    if screen_map and screen_map.hero_data then
      for _, hd in ipairs(screen_map.hero_data) do
        if hd.name == hero_template and type(hd.stats) == "table" then
          stats = {
            health = hd.stats[1] or 0, damage = hd.stats[2] or 0,
            range = hd.stats[3] or 0, speed = hd.stats[4] or 0,
          }
          break
        end
      end
    end

    -- TASK-480: a ported hero in a KR1 stage shows the level and skills it
    -- spawns with, xhero.start_status of its player's record (the raw xp is
    -- on its home game's curve, not KR1's).
    local ported = xhero.fresh_start(hero_template)
    local own_record = nil   -- this save's status of the hero

    -- Get skill levels and hero level from save data
    if screen_map and screen_map.user_data and screen_map.user_data.heroes then
      local hero_status = screen_map.user_data.heroes.status
      if hero_status and hero_status[hero_template] then
        local hs = hero_status[hero_template]
        own_record = hs
        -- Compute level from XP
        local xp = M.start_xp(hero_template, hs.xp or 0)  -- TASK-399
        local GS = require("game_settings")
        if GS and GS.hero_xp_thresholds then
          hero_level = #GS.hero_xp_thresholds + 1  -- max
          for i, th in ipairs(GS.hero_xp_thresholds) do
            if th > xp then hero_level = i; break end
          end
        end
        -- Get skill levels
        if hs.skills then
          for skill_name, skill_level in pairs(hs.skills) do
            if type(skill_level) == "number" and skill_level > 0 then
              -- W23C-01: the game's own skill name (KR1 Might, not Mp Might).
              local display = intro_art.skill_title(hero_template, skill_name) or skill_name
              skills[display] = skill_level
            end
          end
        end
      end
    end

    -- For peers, read from peer_hero_statuses instead
    local ps = peer_status(pid, hero_template)
    if ported then
      -- TASK-482: a player's own pick has no peer status on its own machine;
      -- an entry that is there (the host's borrow record, hero_picks) is
      -- kept, and a peer's hero with none stays at the floor.
      if ps == nil and pid == M.local_player_id then
        ps = own_pick_record(hero_template, own_record)
      end
      ps = xhero.start_status(hero_template, ps, nil)
    end
    if ps then
      local xp = M.start_xp(hero_template, ps.xp or 0)  -- TASK-399
      pcall(function()
        local GS = require("game_settings")
        if GS and GS.hero_xp_thresholds then
          hero_level = #GS.hero_xp_thresholds + 1
          for i, th in ipairs(GS.hero_xp_thresholds) do
            if th > xp then hero_level = i; break end
          end
        end
      end)
      if ps.skills then
        skills = {}
        for skill_name, skill_level in pairs(ps.skills) do
          if type(skill_level) == "number" and skill_level > 0 then
            local display = intro_art.skill_title(hero_template, skill_name) or skill_name
            skills[display] = skill_level
          end
        end
      end
    end
  end)

  return stats, skills, hero_level
end

--------------------------------------------------------------------------------
-- Find Spawn Position on Nearest Walkable Path
--
-- Given a tower position, find the closest point on a walkable path.
-- Uses path_db:nearest_nodes() (same system fireballs use for terrain).
--------------------------------------------------------------------------------

local function find_path_spawn_near(tower_pos, store)
  local spawn = nil
  pcall(function()
    local P = package.loaded["path_db"] or rawget(_G, "P")
    if not P or not P.nearest_nodes then return end

    -- Find nearest path nodes to the tower position
    local results = P:nearest_nodes(tower_pos.x, tower_pos.y)
    if not results or #results == 0 then return end

    -- Use the closest node on the center subpath (spi=1)
    for _, r in ipairs(results) do
      local pi, spi, ni, dist = r[1], r[2], r[3], r[4]
      -- Get the world position of this path node
      local pos = P:node_pos(pi, spi, ni)
      if pos then
        spawn = {x = pos.x, y = pos.y}
        log.info("Found path spawn near tower (%d,%d): path=%d node=%d pos=(%d,%d) dist=%d",
          tower_pos.x, tower_pos.y, pi, ni, pos.x, pos.y, dist or 0)
        break
      end
    end
  end)
  return spawn
end

-- Challenge hero lock (TASK-320a, TASK-338). Heroic and iron levels that lock
-- heroes get no hero on either side, as in solo (all/systems.lua:211, 2026).
-- Campaign keeps the lift in spawn_single_hero, and so does a challenge level
-- that allows heroes (KR1 L12 iron).
-- The lock is the one the level holds when its init is done, the same on
-- both sides (same level files and level_mode):
--   * LU.load_level copies data.locked_hero onto the level (2026
--     all/level_utils.lua:82-99); KR1 L1-9 set it in level_mode_overrides,
--     applied by LU.load_data (:197-214);
--   * sys.level:init then runs the level's own init (all/systems.lua:105-106),
--     where KRF L1-4 set self.locked_hero = true in heroic and iron (kr2
--     level01.lua:50/59, level02 :38/47, level03 :41/54, level04 :39/50).
--     KRF has no levelNN_data.lua for L1-22, so level.data is nil there.
-- It is kept then, not read live: LU.insert_hero also sets
-- store.level.locked_hero at run time when no hero is picked
-- (level_utils.lua:421-427), which would differ per machine. Only the first
-- init counts: a restart runs init again on the same level table.
local CHALLENGE_MODES = {[2] = true, [3] = true}  -- GAME_MODE_HEROIC, _IRON

local function keep_init_lock(level)
  level._mp_init_locked_hero = level.locked_hero and true or false
  local init = level.init
  if type(init) ~= "function" then return end
  level.init = function(self, store, ...)
    init(self, store, ...)   -- sys.level:init ignores what init returns
    if not self._mp_init_seen then
      self._mp_init_seen = true
      self._mp_init_locked_hero = self.locked_hero and true or false
    end
  end
end

-- The hero room atlas (heroroom_bigportraits + name frames) for the intro
-- panel, taken at the map's own scale 1 so it shares the map's copy.
-- TASK-468: taken while a co-op level loads, before the map is unloaded
-- (director.lua:477 runs before unload_item, :651/:692), so image_db only
-- counts one more use (image_db.lua:363-368) instead of reading the images
-- again at the intro (a 1-2 s hitch on a slow client). The one use taken is
-- never given back, so the map's unload (image_db.lua:297-303) keeps it.
-- Games without it (KRF, KRO) skip it: their panel has no big portrait.
local HERO_ROOM_ATLAS = "screen_map_hero_room"
local HERO_ROOM_NAME_FRAME = "heroroom_bigportraits_name_0001"

local function take_hero_room_atlas(when)
  local ok, err = pcall(function()
    local texture_path = profile.assets_path()
    if not love.filesystem.isFile(texture_path .. "/" .. HERO_ROOM_ATLAS .. ".lua") then
      log.info("No hero room atlas in this game; hero panel without big portrait")
      return
    end
    local I = require("klove.image_db")
    if M._hero_room_atlas_held and I:s(HERO_ROOM_NAME_FRAME, true) then
      log.info("Loaded hero room atlas OK (%s, held since an earlier level)", when)
      return
    end
    I:load_atlas(1, texture_path, HERO_ROOM_ATLAS)
    if I:s(HERO_ROOM_NAME_FRAME, true) then
      M._hero_room_atlas_held = true
      log.info("Loaded hero room atlas OK (%s, name sprites available)", when)
    else
      log.error("Hero room atlas loaded but name sprites NOT found")
    end
  end)
  if not ok then log.error("Failed to load hero room atlas: %s", tostring(err)) end
end

-- A level loading in a co-op session takes the atlas for its intro; the
-- level table (store.level, director.lua:477) marks the intro as served,
-- held weakly so a left level is not kept alive.
M._hero_room_atlas_levels = setmetatable({}, {__mode = "k"})

local function preload_hero_room_atlas(level)
  local ls = package.loaded["mod.net.lockstep"]
  if type(level) ~= "table" or type(ls) ~= "table" or not ls.lobby_ready then return end
  M._hero_room_atlas_levels[level] = true
  take_hero_room_atlas("level load")
end

-- Wraps LU.load_level (all/director.lua:477) once. Called from save_sync's
-- install (save_sync.init, at every session connect), before a co-op level loads.
function M.install_level_lock_hook()
  M.install_insert_hero_hook()  -- TASK-399: the hero start level, same install point
  M.install_entrance_sound_hook()  -- W28B-02 (TASK-708 item 3)
  local LU = package.loaded["level_utils"]
  if type(LU) ~= "table" or type(LU.load_level) ~= "function" then
    log.error("level_utils not loaded: challenge hero locks read level data only")
    return false
  end
  if LU._mp_original_load_level then return true end
  LU._mp_original_load_level = LU.load_level
  LU.load_level = function(...)
    -- TASK-702 R1: before this level's hero insert and its stage-end saves.
    local ss = package.loaded["mod.coop.save_sync"]
    if type(ss) == "table" and type(ss.keep_hero_xp) == "function" then
      local kept, kerr = pcall(ss.keep_hero_xp)
      if not kept then log.error("KR1 hero xp switch failed: %s", tostring(kerr)) end
    end
    -- W28B-02: each level, so a game switch's fresh systems table is wrapped too.
    local sok, serr = pcall(M.install_entrance_sound_hook)
    if not sok then log.error("entrance sound hook: %s", tostring(serr)) end
    local level = LU._mp_original_load_level(...)
    if type(level) == "table" then
      local ok, err = pcall(keep_init_lock, level)
      if not ok then log.error("challenge lock hook: %s", tostring(err)) end
    end
    preload_hero_room_atlas(level)
    return level
  end
  log.info("LU.load_level HOOKED for challenge hero locks")
  return true
end

local function challenge_hero_locked(store)
  local level = store ~= nil and store.level or nil
  if type(level) ~= "table" or not CHALLENGE_MODES[store.level_mode] then return false end
  local lock = level._mp_init_locked_hero
  if lock == nil then   -- hook not installed: the data lock only
    lock = type(level.data) == "table" and level.data.locked_hero
  end
  return lock and true or false
end

--------------------------------------------------------------------------------
-- Hero start level (TASK-399)
--
-- Vanilla KR1 keeps no hero XP: GS.hero_xp_ephemeral = true
-- (kr1/game_settings.lua:72; all/systems.lua:110 skips the save), so a KR1
-- hero starts every level at 1. A slot status can still hold XP (co-op
-- records merged it into slot 9 before TASK-399), and LU.insert_hero reads
-- it (all/level_utils.lua:455-466), as spawn_single_hero reads a peer's. In
-- such a game a KR1-style hero (skills on xp_level_steps) starts with xp 0;
-- the save itself is not changed. The autotest plants top heroes in its own
-- slot (TASK-262) and keeps them, unless its plan sets slot_hero_xp = false.
-- TASK-702: in a save the mod manages the flag is off (save_sync
-- .keep_hero_xp, at each level load), so start_xp keeps the xp there.
--
-- A hero inserted past level 1 gets fn_level_up once, at that level
-- (all/scripts.lua:1479). A KR1 skill takes its level and turns its attack on
-- only at its own xp_level_steps (kr1/game_scripts.lua, Bolin's mines at 2,
-- 5, 8, :1591-1603), so the skills of lower levels stayed 0. In play
-- SU.hero_level_up calls fn_level_up once per level (all/script_utils.lua
-- :744-746), as the client's copies do while they follow the host (TASK-063).
-- climb does that at once (TASK-373 t373f): fn_level_up at each level 1..L;
-- the insert's own call then runs L again. Host and solo only.
--------------------------------------------------------------------------------

local climbed = setmetatable({}, { __mode = "k" })

-- True when a skill of this hero (entity or template) follows xp_level_steps
-- (KR1 heroes; KRF and KRO heroes buy skills with hr_cost).
local function has_level_steps(e)
  local skills = type(e) == "table" and type(e.hero) == "table" and e.hero.skills
  for _, sk in pairs(type(skills) == "table" and skills or {}) do
    if type(sk) == "table" and type(sk.xp_level_steps) == "table" then return true end
  end
  return false
end

-- Climb one hero, once. Returns true when it ran.
function M.climb(e, store)
  if type(e) ~= "table" or climbed[e] or type(e.hero) ~= "table" then return false end
  local top = tonumber(e.hero.level) or 1
  if top <= 1 or type(e.hero.fn_level_up) ~= "function" or not has_level_steps(e) then
    return false
  end
  climbed[e] = true
  for lv = 1, top do
    e.hero.level = lv
    e.hero.fn_level_up(e, store)
  end
  return true
end

local function autotest_keeps_xp()
  local mp = package.loaded["mod.init"]
  if type(mp) ~= "table" then mp = rawget(_G, "_kr_mp") end
  local at = type(mp) == "table" and mp.autotest
  if type(at) ~= "table" then return false end
  return not (type(at.plan) == "table" and at.plan.slot_hero_xp == false)
end

-- The XP a hero of this template starts a level with: 0 for a KR1-style
-- hero in a game that keeps no hero XP, else xp as given.
function M.start_xp(template_name, xp)
  local gs = package.loaded["game_settings"]
  if not (type(gs) == "table" and gs.hero_xp_ephemeral) or autotest_keeps_xp() then
    return xp
  end
  local E = package.loaded["entity_db"] or rawget(_G, "E")
  local tpl = type(E) == "table" and type(E.entities) == "table" and E.entities[template_name]
  return has_level_steps(tpl) and 0 or xp
end

-- A client's heroes are the host's copies (host_spawns); it never climbs.
local function is_client()
  local ls = package.loaded["mod.net.lockstep"]
  return type(ls) == "table" and ls.lobby_ready and not ls.is_host or false
end

local function climb_logged(e, store)
  if is_client() then return end
  local ok, ran = pcall(M.climb, e, store)
  if not ok then
    log.error("hero climb failed: %s", tostring(ran))
  elseif ran then
    log.info("hero %s climbed levels 1-%d", tostring(e.template_name), e.hero.level)
  end
end

--------------------------------------------------------------------------------
-- TASK-702: KR1 hero builds (hero_save.kr1_build, design R4, R6, X3)
--------------------------------------------------------------------------------

-- [store] = {["pid:hero"] = true}: its KR1 SKILLS line is out in that level
M._kr1_logged = setmetatable({}, { __mode = "k" })

-- X3: the stage floor of store's level, 1 when not known: KR1's
-- (xgame_heroes.kr1_floor) at home; abroad (X1) the running game's own
-- (xgame_heroes.stage_floor, as xhero's), so both read the same floor.
local function kr1_floor(store, abroad, gs)
  local ok, h = pcall(require, "mod.content.xgame_heroes")
  if not ok or type(h) ~= "table" then return 1 end
  local idx = type(store) == "table" and store.level_idx or 1
  local fok, f
  if abroad then
    fok, f = pcall(h.stage_floor, idx, profile.game(), gs)
  else
    fok, f = pcall(h.kr1_floor, idx)
  end
  return fok and tonumber(f) or 1
end

-- W23B-09 (TASK-446): abroad (X1) build b's points up to budget go to its
-- two signatures, round robin in hr_order (as X3's floor points; for this
-- stage only, never saved: skills are the room's). b.ranks and b.spent move.
-- True when a rank went up.
function M.kr1_abroad_spend(b, budget)
  if type(b) ~= "table" or not b.abroad or type(b.ranks) ~= "table" then return false end
  local sig = hero_save.KR1_SIGNATURES[b.hero]
  if type(sig) ~= "table" or type(budget) ~= "number" then return false end
  local spent, grew, more = tonumber(b.spent) or 0, false, true
  while more do
    more = false
    for _, key in ipairs(sig) do
      local r = tonumber(b.ranks[key]) or 0
      local cost = hero_save.KR1_SIG_COST[r + 1]
      if cost and spent + cost <= budget then
        b.ranks[key], spent, grew, more = r + 1, spent + cost, true, true
      end
    end
  end
  b.spent = spent
  return grew
end

-- The build KR1 hero t plays with from its player's status (its KR1 record
-- abroad), or nil: not a KR1 hero whose template has both signature skills,
-- or in KR1 a save that keeps no hero xp (save_sync.keep_hero_xp leaves
-- hero_xp_ephemeral on there). X1: in a KRF or KRO stage it plays its bought
-- ranks too, on KR1's own curve and points (hero_save.kr1_build abroad).
local function kr1_build_for(t, status, store)
  local gs = package.loaded["game_settings"]
  if type(gs) ~= "table" then return nil end
  local abroad = not profile.is_kr1()
  if not abroad and gs.hero_xp_ephemeral ~= nil then return nil end
  local sig = type(t) == "string" and hero_save.KR1_SIGNATURES[t] or nil
  local E = package.loaded["entity_db"]
  -- TASK-704 B1: abroad under its live key (kr1__hero_alleria in Origins,
  -- M.live_template); the bare name there is the stage's own hero.
  local tpl = sig and type(E) == "table" and type(E.entities) == "table"
    and E.entities[M.live_template(t)] or nil
  local sk = type(tpl) == "table" and type(tpl.hero) == "table" and tpl.hero.skills or nil
  if type(sk) ~= "table" or type(sk[sig[1]]) ~= "table" or type(sk[sig[2]]) ~= "table" then
    return nil
  end
  return hero_save.kr1_build(t, status, kr1_floor(store, abroad, gs), abroad)
end

local function kr1_log_once(b, pid, store)
  local done = type(store) == "table" and (M._kr1_logged[store] or {}) or {}
  if type(store) == "table" then M._kr1_logged[store] = done end
  local key = tostring(pid) .. ":" .. b.hero
  if done[key] then return end
  done[key] = true
  hero_save.kr1_log(b, pid)
end

-- W23B-09 (TASK-446): abroad build b, applied on hero e, plays its bought
-- ranks at its spawn level (X1); the KR1 points each later level of this
-- stage adds (KR1_POINTS[lv] - KR1_POINTS[spawn level]) are spent by
-- kr1_abroad_spend on a copy (b keeps the spawn's ranks, its kr1b), and each
-- rank that goes up goes into e's own xp_level_steps, which kr1_apply made,
-- so the game's level_up (kr1/game_scripts.lua:1217-1250: sl =
-- s.xp_level_steps[hl]) turns it on as the hero levels, and the ladder's
-- step mode (xp_ladder.next_skill_level) sees it. Returns "lv:key=rank" parts.
-- from_level (W26B, a client copy: M.kr1_copy_grow): the host's spawn level,
-- when e has climbed past it; default e's level now.
function M.kr1_abroad_steps(e, b, from_level)
  local out = {}
  if type(e) ~= "table" or type(b) ~= "table" or not b.abroad or e._mp_kr1_build ~= b then
    return out
  end
  local sig = hero_save.KR1_SIGNATURES[b.hero]
  local skills = type(e.hero) == "table" and e.hero.skills or nil
  local lv0 = math.floor(tonumber(from_level)
    or tonumber(type(e.hero) == "table" and e.hero.level) or b.level or 1)
  local base = hero_save.KR1_POINTS[lv0]
  if type(sig) ~= "table" or type(skills) ~= "table" or type(base) ~= "number" then return out end
  local spent0 = tonumber(b.spent) or 0
  local g = { hero = b.hero, abroad = true, spent = spent0, ranks = {} }
  for _, key in ipairs(sig) do g.ranks[key] = tonumber(b.ranks[key]) or 0 end
  for lv = lv0 + 1, hero_save.LEVEL_MAX do
    local was = { g.ranks[sig[1]], g.ranks[sig[2]] }
    if M.kr1_abroad_spend(g, spent0 + hero_save.KR1_POINTS[lv] - base) then
      for i, key in ipairs(sig) do
        local sk = skills[key]
        if g.ranks[key] > was[i] and type(sk) == "table" and type(sk.xp_level_steps) == "table" then
          sk.xp_level_steps[lv] = g.ranks[key]
          out[#out + 1] = string.format("%d:%s=%d", lv, key, g.ranks[key])
        end
      end
    end
  end
  return out
end

-- Build b onto spawned hero e (before its first fn_level_up), its start
-- noted for the level-end xp and its line written. Never throws. Abroad
-- (X1) nothing is noted: its start is on the running curve, not KR1's.
local function kr1_applied(e, b, store, pid)
  local ok, err = pcall(function()
    hero_save.kr1_apply(e, b)
    if not b.abroad then hero_save.note_kr1_start(store, b) end
    kr1_log_once(b, pid, store)
    local steps = M.kr1_abroad_steps(e, b)
    if #steps > 0 then
      log.info("KR1 SKILLS abroad %s P%s grows in this stage: %s", tostring(b.hero),
        tostring(pid), table.concat(steps, " "))
    end
  end)
  if not ok then log.error("KR1 build of %s not applied: %s", tostring(b.hero), tostring(err)) end
end

-- TASK-467: a host hero's start line, "name=level ..." of its skills sorted.
local function start_skills_logged(e, pid)
  if is_client() or type(e) ~= "table" or type(e.hero) ~= "table" then return end
  local skills = type(e.hero.skills) == "table" and e.hero.skills or {}
  local out = {}
  for name, sk in pairs(skills) do
    out[#out + 1] = string.format("%s=%s", tostring(name),
      tostring(type(sk) == "table" and sk.level or "?"))
  end
  table.sort(out)
  log.info("HERO START SKILLS %s P%s level=%s %s", tostring(e.template_name), tostring(pid),
    tostring(e.hero.level), #out > 0 and table.concat(out, " ") or "none")
end

-- LU.insert_hero with no name inserts this side's own hero from
-- store.selected_hero_status (all/systems.lua:66, :159; level_utils.lua
-- :419-466). The store gets a copy of that status with start_xp, and the
-- hero climbs. A named insert (a peer's hero, a stage hero) passes as is.
-- TASK-450: a host whose pick is a ported hero gets no room hero (the save's
-- heroes.selected, all/systems.lua:65): the game's own no-hero branch
-- (level_utils.lua:424-427) locks it, and check_spawn_additional_heroes
-- spawns each pick. A client's own heroes are blocked (host_authority).
-- TASK-467: the same whenever the room hero (or GS.default_hero, :422) is
-- not the host's final pick: a player who won or was moved onto it gets it
-- from spawn_single_hero with that player's own status, not the host's
-- slot status (all/systems.lua:66, level_utils.lua:456-476).
local function room_hero_skipped(store)
  local ls = package.loaded["mod.net.lockstep"]
  if not (type(ls) == "table" and ls.lobby_ready and ls.is_host) then return false end
  local gs = package.loaded["game_settings"]
  local room = store.selected_hero or (type(gs) == "table" and gs.default_hero) or nil
  if room == nil then return false end   -- the game locks the level itself
  local pick = hero.get_player_hero(ls.local_player_id)
  if pick == room then return false end
  local holder = "none"
  for pid = 1, M.player_count do
    if pid ~= ls.local_player_id and hero.get_player_hero(pid) == room then
      holder = "P" .. pid
    end
  end
  -- No host pick at all (none noted): kept unless a player holds the room hero.
  -- TASK-482: not once the host's start resolve ran (hero_picks.last): its
  -- "none" means no hero for that player in this level.
  local picks = package.loaded["mod.coop.hero_picks"]
  local resolved = type(picks) == "table" and picks.last ~= nil
  if pick == nil and holder == "none" and not resolved then return false end
  local ported = require("mod.coop.hero_picks").ported_ok(pick)
  if type(store.level) ~= "table" then return false end
  store.level.locked_hero = true
  log.info("room hero %s not inserted: P%s plays %s%s (room hero held by %s)",
    tostring(room), tostring(ls.local_player_id), ported and "ported " or "",
    tostring(pick or "none"), holder)
  return true
end

-- TASK-482: a hero already on the map (the game's own room hero) stays hidden
-- from its insert, or else from the intro start, until the intro camera
-- reaches it. The render system copies each sprite's hidden onto its frame
-- every tick and health_bar.hidden onto the bar frames (all/systems.lua
-- :2000-2001, 2062, 2075-2088); frames are set here too, as the intro can
-- hold the store paused. Returns the flags it changed, for show_hero.
local function hide_hero(e)
  local saved = { sprites = {} }
  local r = e.render
  if r and r.sprites then
    for i, s in ipairs(r.sprites) do
      saved.sprites[i] = s.hidden
      s.hidden = true
      local f = r.frames and r.frames[i]
      if f then f.hidden = true end
    end
  end
  local hb = e.health_bar
  if hb then
    saved.bar = hb.hidden
    hb.hidden = true
    for _, f in pairs(hb.frames or {}) do f.hidden = true end
  end
  return saved
end

-- Puts back the flags hide_hero changed; frames as the render system's next
-- tick sets them.
local function show_hero(e, saved)
  local r = e.render
  if r and r.sprites then
    for i, s in ipairs(r.sprites) do
      s.hidden = saved.sprites[i]
      local f = r.frames and r.frames[i]
      if f then f.hidden = s.hidden end
    end
  end
  local hb = e.health_bar
  if hb then
    hb.hidden = saved.bar
    for _, f in pairs(hb.frames or {}) do f.hidden = hb.hidden end
  end
end

-- TASK-708: the room hero (in at the level load) waits for its intro stop to
-- make its entrance, as a hero the intro spawns does: its update starts with
-- that entrance (kr1/game_scripts.lua:1266 hero_gerald "levelup", :2309
-- hero_elora "levelUp"; KRF/KRO "respawn", ARRIVE_ANIMATION) and its insert
-- sound plays on insert (all/systems.lua:2165-2180). The update runs from its
-- first line at the stop (no restart: hero_elora's update inserts a particle
-- system first, :2303-2308); the sound is kept off the load and queued then.
-- INTRO_HOLD_MAX_S of game time ends the wait anyway.
local INTRO_HOLD_MAX_S = 60

-- Puts the held insert sound back and queues it (all/systems.lua:2165-2180).
-- tick: the game tick for the queued line (W21C-07, TASK-708 #3; -1 unknown).
local function queue_insert_sound(e, tick)
  local snd, se = e._mp_intro_sound, e.sound_events
  e._mp_intro_sound = nil
  if snd == nil or type(se) ~= "table" then return end
  se.insert = snd
  local S = package.loaded["sound_db"]
  if type(S) ~= "table" or type(S.queue) ~= "function" then return end
  for _, name in pairs(type(snd) == "table" and snd or { snd }) do
    local ok, err = pcall(S.queue, S, name, se.insert_args)
    if not ok then
      log.error("entrance sound %s: %s", tostring(name), tostring(err))
    else
      log.info("[HERO_SPAWN] entrance sound %s queued for %s at tick %d", tostring(name),
        tostring(e.template_name), math.floor(tonumber(tick) or -1))
    end
  end
end

local function hold_entrance(e)
  local s = e.main_script
  if type(s) ~= "table" or type(s.update) ~= "function" or e._mp_intro_hold then return end
  local update = s.update
  s.update = function(this, store, ms)
    local t0 = tonumber(store and store.tick_ts) or 0
    while this._mp_intro_hold and (tonumber(store.tick_ts) or t0) - t0 < INTRO_HOLD_MAX_S do
      coroutine.yield()
    end
    if this._mp_intro_hold then   -- the cap ended the wait, not release_entrance
      log.info("[HERO_SPAWN] hold_entrance cap hit: %s after %d s, entering now",
        tostring(this.template_name), INTRO_HOLD_MAX_S)
      queue_insert_sound(this, store and store.tick)
    end
    this._mp_intro_hold, this._mp_intro_entering = nil, nil
    return update(this, store, ms)
  end
  e._mp_intro_hold = true
  local se = e.sound_events
  if type(se) == "table" and se.insert ~= nil then
    e._mp_intro_sound, se.insert = se.insert, nil
  end
end

-- Ends hold_entrance's wait (the update goes on next tick, _mp_intro_entering
-- till then) and queues the insert sound as all/systems.lua:2165-2180 does.
-- W28B-02: also a hero whose insert sound alone was held (no update hold:
-- the client's copy of the host's room hero, M.install_entrance_sound_hook).
local function release_entrance(e, tick)
  if type(e) ~= "table" then return end
  if e._mp_intro_hold then
    e._mp_intro_hold, e._mp_intro_entering = nil, true
  elseif e._mp_intro_sound == nil then
    return
  end
  queue_insert_sound(e, tick)
end

-- W28B-02 (TASK-708 item 3): the game's insert sound system, wrapped once
-- per systems table (sys.sound_events:on_insert, all/systems.lua:2165-2180;
-- simulation calls it as a method, all/simulation.lua:163-164). In a co-op
-- level a player hero inserted before the intro check (M._heroes_spawned
-- false) keeps its insert sound for its stop, as hold_entrance does on the
-- host: on the client that is the copy of the host's room hero, which lands
-- at the level load (the host's own copy comes in with insert nil). A later
-- player hero insert (spawned at its stop, abroad legs, the client's copies
-- of those) plays as the game plays it, with the entrance line. Adds no
-- throw of its own (the game's on_insert runs as before).
local function entrance_sound_on_insert(self, e, store)
  local orig = self._mp_original_on_insert
  local se = type(e) == "table" and e.sound_events or nil
  local snd = type(se) == "table" and se.insert or nil
  local hero_in = snd ~= nil and M.lobby_ready == true and type(e.hero) == "table"
    and not e.hero.stage_hero
  if hero_in and not M._heroes_spawned then
    e._mp_intro_sound, se.insert = snd, nil
    log.debug("[HERO_SPAWN] entrance sound of %s held for its intro stop",
      tostring(e.template_name))
  end
  local r = orig(self, e, store)
  if hero_in and M._heroes_spawned then
    local names = type(snd) == "table" and snd or { snd }
    for _, name in pairs(names) do
      log.info("[HERO_SPAWN] entrance sound %s queued for %s at tick %d (on insert)",
        tostring(name), tostring(e.template_name),
        math.floor(tonumber(type(store) == "table" and store.tick) or -1))
    end
  end
  return r
end

-- Wraps the running game's sound_events system once (its original kept on
-- that system table). True when in place.
function M.install_entrance_sound_hook()
  local sys = package.loaded["systems"]
  local s = type(sys) == "table" and sys.sound_events or nil
  if type(s) ~= "table" or type(s.on_insert) ~= "function" then return false end
  if s._mp_original_on_insert then return true end
  s._mp_original_on_insert = s.on_insert
  s.on_insert = entrance_sound_on_insert
  log.info("sound_events.on_insert HOOKED for hero entrance sounds")
  return true
end

-- TASK-482: a level script's own insert after the intro check (KRF
-- level01:222 at wave 4, KRO level01:64 at wave 5, both with
-- manual_hero_insertion) writes hero.pos and hero.nav_rally on what it gets,
-- so nil would end the level coroutine (systems.lua:129-137). It gets a
-- stand-in that is never inserted: no second hero, and the heroes in play
-- keep their spot and rally on both sides.
local function late_stand_in(store)
  local gs = package.loaded["game_settings"]
  log.info("CINEMATIC late insert of %s: a stand-in, no hero moved or added",
    tostring(store.selected_hero or (type(gs) == "table" and gs.default_hero)))
  return { pos = {}, nav_rally = {} }
end

-- TASK-710 G4: true in KR1 under Classic Co-op (classic_rules.active, read
-- live). Never throws; false when the ruleset can't be read (okr).
local function classic_kr1()
  if not profile.is_kr1() then return false end
  local ok, cr = pcall(require, "mod.coop.classic_rules")
  if not ok or type(cr) ~= "table" or type(cr.active) ~= "function" then return false end
  local aok, on = pcall(cr.active)
  return aok and on == true
end

-- A new table for the room insert only, as vanilla's new slot has it
-- (kr1/data/slot_template.lua:19-22: xp 0, skills {}), so LU.insert_hero
-- (level_utils.lua:455-476) sets level 1 and no bought rank. own (the save's
-- status) is never written.
local function vanilla_status(own)
  local copy = {}
  for k, v in pairs(own) do copy[k] = v end
  copy.xp, copy.skills = 0, {}
  return copy
end

local function insert_hero_hooked(store, name, pos)
  local LU = package.loaded["level_utils"]
  local ls = package.loaded["mod.net.lockstep"]
  local late = name == nil and type(store) == "table" and M._heroes_spawned == true
    and type(ls) == "table" and ls.lobby_ready
  if name == nil and type(store) == "table" then
    local ok, skip = pcall(room_hero_skipped, store)
    if not ok then log.error("room hero check failed: %s", tostring(skip)) end
    if ok and skip then
      -- TASK-477 L1: the engine saves no xp without main_hero; hero_save does.
      local noted, nerr = pcall(hero_save.note_skip, store)
      if not noted then log.error("host hero xp save not set: %s", tostring(nerr)) end
      if late then return late_stand_in(store) end
      return nil
    end
  end
  if late then return late_stand_in(store) end
  local status = name == nil and type(store) == "table" and store.selected_hero_status
  if type(status) == "table" and type(status.xp) == "number" then
    local gs = package.loaded["game_settings"]
    local tn = store.selected_hero or (type(gs) == "table" and gs.default_hero)
    local ok, xp = pcall(M.start_xp, tn, status.xp)
    if ok and xp ~= status.xp then
      local copy = {}
      for k, v in pairs(status) do copy[k] = v end
      copy.xp = xp
      store.selected_hero_status = copy
      log.info("hero %s starts at level 1 (slot xp %d not kept)", tostring(tn), status.xp)
    end
  end
  -- TASK-702: a KR1 room hero's build; the insert reads its status (start
  -- xp, signature ranks), then the store's own is put back.
  local kb, own = nil, type(store) == "table" and store.selected_hero_status or nil
  if name == nil and type(own) == "table" and not is_client() then
    local gs = package.loaded["game_settings"]
    local ok, b = pcall(kr1_build_for, store.selected_hero
      or (type(gs) == "table" and gs.default_hero), own, store)
    if not ok then log.error("KR1 build failed: %s", tostring(b)) end
    if ok and b then
      kb = b
      store.selected_hero_status = hero_save.kr1_status(b, own)
    end
  end
  -- TASK-710 G4: in Classic Co-op the KR1 room hero comes in as vanilla's.
  local vanilla = false
  if name == nil and not kb and type(own) == "table" then
    local cok, on = pcall(classic_kr1)
    if cok and on then
      vanilla = true
      store.selected_hero_status = vanilla_status(own)
      log.info("hero %s starts vanilla: Classic Co-op (level 1, no bought skills)",
        tostring(store.selected_hero))
    end
  end
  local hero = LU._mp_original_insert_hero(store, name, pos)
  if kb or vanilla then store.selected_hero_status = own end
  if name == nil and type(hero) == "table" then
    -- W16B: queued, not inserted yet (level_utils.lua:482), so the scaled
    -- sources are in place for hero_basic.insert's first level_up.
    pcall(function() require("mod.coop.rebal").on_hero_spawn(hero) end)
    if kb then
      local ls_k = package.loaded["mod.net.lockstep"]
      kr1_applied(hero, kb, store, type(ls_k) == "table" and ls_k.local_player_id or 1)
    end
    climb_logged(hero, store)
    local ls = package.loaded["mod.net.lockstep"]
    if type(ls) == "table" and ls.lobby_ready then
      start_skills_logged(hero, ls.local_player_id)
      -- TASK-482: hidden from the level load until its intro stop; not once
      -- the intro check has run (a restart without one would keep it hidden).
      if not M._heroes_spawned then hero._mp_intro_hidden = hide_hero(hero) end
      if not M._heroes_spawned then hold_entrance(hero) end   -- TASK-708
    end
  end
  return hero
end

-- Wraps LU.insert_hero once; install_level_lock_hook calls it (session connect)
-- and logs the error when level_utils is not there.
function M.install_insert_hero_hook()
  local LU = package.loaded["level_utils"]
  if type(LU) ~= "table" or type(LU.insert_hero) ~= "function" then return false end
  if LU._mp_original_insert_hero then return true end
  LU._mp_original_insert_hero = LU.insert_hero
  LU.insert_hero = insert_hero_hooked
  log.info("LU.insert_hero HOOKED for the hero start level")
  return true
end

--------------------------------------------------------------------------------
-- Spawn Single Hero
--------------------------------------------------------------------------------

-- TASK-507: this side's own hero t inserted by name has no status of its own
-- (nobody runs their own hero_select), and a named insert reads none
-- (level_utils.lua:453). When t is this save's room hero, the record the
-- game's unnamed insert would apply (store.selected_hero_status,
-- systems.lua:66; level_utils.lua:455-476); else nil. KRF level01 and KRO
-- level01 insert their hero only at a later wave (manual_hero_insertion),
-- so this spawn comes first there.
local function own_room_status(store, t)
  local st = type(store) == "table" and store.selected_hero == t
    and store.selected_hero_status or nil
  if type(st) == "table" and type(st.xp) == "number" and type(st.skills) == "table" then
    return st
  end
  return nil
end

-- W14e (review blocker): a ported hero whose running game has its own template
-- of that name (KR1's hero_alleria in Origins) sits under its set's live key
-- (kr1__hero_alleria). The template to create is that key, never the bare
-- name, which is the host game's own stage hero. Returns t when none applies.
function M.live_template(t)
  local h = package.loaded["mod.content.xgame_heroes"]
  local l = package.loaded["mod.content.xgame_loader"]
  if type(t) ~= "string" or type(h) ~= "table" or type(h.ROSTER) ~= "table"
      or type(l) ~= "table" or type(l.instances) ~= "function" then
    return t
  end
  local set
  for _, row in ipairs(h.ROSTER) do
    if type(row) == "table" and row.id == t then set = row.set break end
  end
  if type(set) ~= "string" then return t end
  local ok, list = pcall(l.instances)
  if not (ok and type(list) == "table") then return t end
  for _, inst in ipairs(list) do
    if type(inst) == "table" and inst.enabled == true
        and type(inst.set_live_names) == "function" then
      local got, names = pcall(inst.set_live_names, set)
      if got and type(names) == "table" and type(names[t]) == "string" then
        return names[t]
      end
    end
  end
  return t
end

function M.spawn_single_hero(hero_template, spawn_pos, pid)
  local game_gui = package.loaded["all-desktop.game_gui"] or package.loaded["game_gui"]
  if not game_gui or not game_gui.game then return nil end

  local store = game_gui.game.store
  local simulation = game_gui.game.simulation
  if not store or not simulation then return nil end
  -- Neither the lift below nor the manual insert may bypass a challenge lock.
  if challenge_hero_locked(store) then
    log.info("challenge hero lock: %s not spawned for P%s", tostring(hero_template), tostring(pid))
    return nil
  end
  -- TASK-360b (SENTINEL-167 N-2): a ported hero only while its set put the
  -- template into KR1's db at this level.
  local refused = xhero.spawn_refused(hero_template)
  if refused then
    log.info("XHERO %s not spawned for P%s: %s", tostring(hero_template), tostring(pid), refused)
    return nil
  end

  local E = package.loaded["entity_db"] or rawget(_G, "E")
  if not E then return nil end

  local LU, signal, I
  pcall(function()
    LU = require("level_utils")
    signal = require("hump.signal")
    I = require("klove.image_db")
  end)

  -- Load hero texture atlas; a ported hero's frames are its set's, loaded by
  -- mod/content/xgame_loader.lua at the level start (TASK-360b).
  if I and I.load_atlas and not xhero.home(hero_template) then
    pcall(function()
      local texture_path = profile.assets_path()
      local scale = 1
      pcall(function()
        if game_gui.game.ref_res then
          scale = game_gui.game.ref_res / 1024
        end
      end)
      I:load_atlas(scale, texture_path, "go_" .. hero_template)
      log.info("Loaded texture atlas for %s (scale=%.3f)", hero_template, scale)
    end)
  end

  local hero_entity = nil
  if LU and LU.insert_hero then
    local ok, result = pcall(function()
      local V = nil
      pcall(function() V = require("klua.vector") end)
      local hero_pos = V and V.vclone and V.vclone(spawn_pos) or {x = spawn_pos.x, y = spawn_pos.y}

      local was_locked = store.level and store.level.locked_hero
      if store.level then store.level.locked_hero = false end

      hero_entity = LU.insert_hero(store, M.live_template(hero_template), hero_pos)

      if store.level and was_locked then store.level.locked_hero = was_locked end

      if hero_entity then
        -- W16B: before the level_up below and the queued insert's own.
        pcall(function() require("mod.coop.rebal").on_hero_spawn(hero_entity) end)
        if hero_entity.nav_rally then
          hero_entity.nav_rally.center = {x = hero_pos.x, y = hero_pos.y}
          hero_entity.nav_rally.pos = {x = hero_pos.x, y = hero_pos.y}
        end

        -- Apply peer XP/skills. A ported hero (TASK-360b) always gets its
        -- design L2/L3 start status, the peer's sent status as its record
        -- (its XHERO line is written at its arrival, on both sides); in a
        -- KR1 stage its saved level and skills (TASK-480).
        local status = peer_status(pid, hero_template)
        if status == nil and pid == M.local_player_id then
          status = own_room_status(store, hero_template)   -- TASK-507
        end
        local record = status
        status = xhero.start_status(hero_template, status, store) or status
        -- TASK-702: a KR1 hero plays its checked build (R6, X3); abroad (X1)
        -- the build reads its KR1 record, not xhero's running-curve start.
        local bok, kb = pcall(kr1_build_for, hero_template,
          profile.is_kr1() and status or record, store)
        if not bok then log.error("KR1 build failed: %s", tostring(kb)) end
        kb = bok and kb or nil
        if kb then status = hero_save.kr1_status(kb, status) end
        if status then
          pcall(function()
            local GS = require("game_settings")
            hero_entity.hero.xp = M.start_xp(hero_template, status.xp or 0)  -- TASK-399
            hero_entity.hero.level = 10
            if GS and GS.hero_xp_thresholds then
              for i, th in ipairs(GS.hero_xp_thresholds) do
                if th > hero_entity.hero.xp then
                  hero_entity.hero.level = i
                  break
                end
              end
            end
            if status.skills then
              for skill_name, skill_level in pairs(status.skills) do
                if hero_entity.hero.skills and hero_entity.hero.skills[skill_name] then
                  hero_entity.hero.skills[skill_name].level = skill_level
                end
              end
            end
            if kb then kr1_applied(hero_entity, kb, store, pid) end
            if hero_entity.hero.fn_level_up then
              hero_entity.hero.fn_level_up(hero_entity, store, true)
            end
            log.info("  Applied peer status: xp=%d level=%d", hero_entity.hero.xp, hero_entity.hero.level)
          end)
          climb_logged(hero_entity, store)  -- TASK-399: each level's skills, not only L's
        end
        start_skills_logged(hero_entity, pid)
        local saved = xhero.saved_line(hero_entity, pid)   -- TASK-480
        if saved then log.info("%s", saved) end

        log.info("Hero spawned for P%d: %s at (%d, %d)", pid, hero_template, hero_pos.x, hero_pos.y)
        -- TASK-482: the host's own hero by name leaves main_hero nil (only the
        -- unnamed insert sets it, level_utils.lua:453-454), so hero_save keeps
        -- this level's xp (KRF/KRO level01's manual insertion, now a stand-in).
        local ls = package.loaded["mod.net.lockstep"]
        if store.main_hero == nil and type(ls) == "table" and ls.lobby_ready and ls.is_host
            and pid == ls.local_player_id then
          hero_save.note_skip(store)
        end
      end
    end)
    if not ok then
      log.error("spawn_single_hero failed: %s", tostring(result))
    end
  end

  if not hero_entity then
    pcall(function()
      hero_entity = E:create_entity(M.live_template(hero_template))
      if hero_entity then
        hero_entity.pos = {x = spawn_pos.x, y = spawn_pos.y}
        if hero_entity.nav_rally then
          hero_entity.nav_rally.center = {x = spawn_pos.x, y = spawn_pos.y}
          hero_entity.nav_rally.pos = {x = spawn_pos.x, y = spawn_pos.y}
        end
        pcall(function() require("mod.coop.rebal").on_hero_spawn(hero_entity) end)
        simulation:queue_insert_entity(hero_entity)
        if signal then signal.emit("hero-added", hero_entity) end
        log.info("Hero spawned (manual) for P%d: %s", pid, hero_template)
      end
    end)
  end

  -- Design L8 K2: a ported hero's in-stage level-ups raise its skills.
  if xhero.watch_level_ups(hero_entity) then
    log.info("ported hero %s P%s: skills grow with its level (L8)", hero_template,
      tostring(pid))
  end

  return hero_entity
end

--------------------------------------------------------------------------------
-- Check & Queue Heroes for Cinematic Spawn
--------------------------------------------------------------------------------

-- A player's hero, not a scripted stage hero: levels insert those with
-- LU.insert_hero from a "stage_hero" template (all/templates.lua:1308-1310,
-- hero.stage_hero = true; the game skips them the same way, all/game.lua:688).
local function is_player_hero(e)
  return e.hero ~= nil and not e.hero.stage_hero
end

-- TASK-461: a player's hero by template, never a stage hero of the same
-- template (KRO L05's stage hero is hero_alleria, KR1's Alleria too). The
-- shared lookup first; a stage-hero hit falls back to a scan.
local function find_player_hero(store, tmpl)
  local e = util.find_hero_by_template(store, tmpl)
  if e == nil or is_player_hero(e) then return e end
  local live = M.live_template(tmpl)
  for _, o in pairs(store.entities) do
    if type(o) == "table" and is_player_hero(o) and o.template_name == live then return o end
  end
  return nil
end

-- TASK-482: puts back every hero still hidden since its insert that gets no
-- intro stop (no intro, or not a player's pick).
local function reveal_hidden_heroes(store)
  for _, e in pairs(store.entities) do
    if type(e) == "table" and e._mp_intro_hidden then
      show_hero(e, e._mp_intro_hidden)
      e._mp_intro_hidden = nil
    end
    if type(e) == "table" and not e._mp_intro_stop then release_entrance(e, store.tick) end
  end
end

-- TASK-482: why spawn_single_hero would refuse t (nil: it spawns): a ported
-- hero whose set is not in this level, or no template in the db.
local function spawn_refusal(t)
  local refused = xhero.spawn_refused(t)
  if refused then return refused end
  local E = package.loaded["entity_db"]
  if type(E) == "table" and type(E.entities) == "table" and E.entities[t] == nil then
    return "no template"
  end
  return nil
end

-- TASK-702: a client's KR1 SKILLS line for a host hero copy that is already
-- here (no spawn on this side writes it), from the status this side holds
-- for that player, as the host's spawn read it; its start noted for the
-- joiner's record (save_sync own_hero). Never throws.
local function kr1_copy_line(pid, t, store)
  local st = peer_status(pid, t)
  if st == nil and pid == M.local_player_id then st = own_room_status(store, t) end
  local ok, b = pcall(kr1_build_for, t, st, store)
  if ok and b then
    if not b.abroad then pcall(hero_save.note_kr1_start, store, b) end
    pcall(kr1_log_once, b, pid, store)
  end
end

-- W26B (TASK-446 Run 5, TASK-446/20261224-035257): a client's KR1 hero copy
-- in a KRF or KRO stage carries the host's bought ranks (host_authority
-- apply_kr1_build runs kr1_apply; its build has no .abroad) but not the
-- ranks this stage grows them by (kr1_abroad_steps, run on the host's
-- spawn only), so as it followed the host's levels (command_exec
-- follow_host_level, the game's level_up reading xp_level_steps) its skills
-- stayed 0: "courage locked" on the client while the host's was 1. Once per
-- copy: the host's steps, from the spawn level the host's build had
-- (kr1_build_for on this side's status of that player, as kr1_copy_line),
-- go into the copy's own xp_level_steps for its next level-ups, and a level
-- it already passed sets that rank at once (copies never cast: the level-up
-- switches stay held, command_exec save_start_switches). Client only.
-- Returns the "lv:key=rank" parts (empty: nothing grows), or nil.
M._kr1_grown = setmetatable({}, { __mode = "k" })

function M.kr1_copy_grow(e, store, pid)
  if type(e) ~= "table" or M._kr1_grown[e] or not is_client() or profile.is_kr1() then
    return nil
  end
  local b = e._mp_kr1_build
  if type(b) ~= "table" or b.abroad or type(e.hero) ~= "table" then return nil end
  M._kr1_grown[e] = true
  local t = b.hero
  local st = peer_status(pid, t)
  if st == nil and pid == M.local_player_id then st = own_room_status(store, t) end
  local lb = kr1_build_for(t, st, store)
  if type(lb) ~= "table" or not lb.abroad then return nil end
  b.abroad = true
  local steps = M.kr1_abroad_steps(e, b, lb.level)
  local now_lv = math.floor(tonumber(e.hero.level) or 1)
  local skills = type(e.hero.skills) == "table" and e.hero.skills or {}
  for _, key in ipairs(hero_save.KR1_SIGNATURES[t] or {}) do
    local sk = skills[key]
    local xs = type(sk) == "table" and sk.xp_level_steps or nil
    for lv = math.floor(tonumber(lb.level) or 1) + 1, now_lv do
      local r = type(xs) == "table" and tonumber(xs[lv]) or nil
      if r and r > (tonumber(sk.level) or 0) then sk.level = r end
    end
  end
  if #steps > 0 then
    log.info("KR1 SKILLS abroad %s P%s copy grows in this stage: %s (level %d now)",
      tostring(t), tostring(pid), table.concat(steps, " "), now_lv)
  end
  return steps
end

function M.check_spawn_additional_heroes()
  if not M.lobby_ready then return end
  if M._heroes_spawned then return end

  local game_gui = package.loaded["all-desktop.game_gui"] or package.loaded["game_gui"]
  if not game_gui or not game_gui.game then return end

  local store = game_gui.game.store
  local simulation = game_gui.game.simulation
  if not store or not simulation or not store.entities then return end
  if not store.tick_ts or store.tick_ts < 1 then return end

  -- Initialize notification tracking for dismiss/restore during cinematic
  M.init_notifications()

  if challenge_hero_locked(store) then
    M._heroes_spawned = true
    log.info("challenge mode %s locks heroes: none spawned", tostring(store.level_mode))
    -- TASK-482: no hero to show; this lock kept LU.insert_hero out
    -- (level_utils.lua:413), so none was hidden at its insert.
    log.info("CINEMATIC skipped (no heroes)")
    return
  end

  local existing_templates = {}
  local existing_hero = nil
  for id, entity in pairs(store.entities) do
    if is_player_hero(entity) then
      existing_templates[entity.template_name] = entity
      existing_hero = entity
    end
  end

  local hero_count = 0
  for _ in pairs(existing_templates) do hero_count = hero_count + 1 end

  if hero_count >= M.player_count then
    M._heroes_spawned = true
    reveal_hidden_heroes(store)
    return
  end

  -- Get spawn positions: tower position → nearest walkable path point
  local ownership = require("mod.coop.ownership")
  local player_spawn_positions = {}
  for pid = 1, M.player_count do
    local tower_pos = ownership.get_player_spawn_position(pid, store)
    if tower_pos then
      -- Find nearest walkable path point to the tower
      local path_pos = find_path_spawn_near(tower_pos, store)
      player_spawn_positions[pid] = path_pos or tower_pos
    end
  end

  -- Fallback
  local fallback_spawn = nil
  if existing_hero and existing_hero.pos then
    fallback_spawn = {x = existing_hero.pos.x, y = existing_hero.pos.y}
  end
  if not fallback_spawn then fallback_spawn = {x = 500, y = 500} end

  -- Build cinematic queue for ALL heroes (including existing for camera intro)
  local cin_queue = {}
  for pid = 1, M.player_count do
    local hero_template = hero.get_player_hero(pid)
    if not hero_template then goto continue_spawn end

    local base_pos = player_spawn_positions[pid] or fallback_spawn
    local already_exists = existing_templates[hero_template] ~= nil
    -- TASK-482: no stop for a hero its spawn would refuse
    local refused = not already_exists and spawn_refusal(hero_template)
    if refused then
      log.info("CINEMATIC hero %s P%d no stop: %s", hero_template, pid, refused)
      goto continue_spawn
    end

    -- Reposition existing hero to path spawn point
    if already_exists then
      local existing = existing_templates[hero_template]
      if base_pos and existing.pos then
        existing.pos.x = base_pos.x
        existing.pos.y = base_pos.y
        if existing.nav_rally then
          existing.nav_rally.center = {x = base_pos.x, y = base_pos.y}
          existing.nav_rally.pos = {x = base_pos.x, y = base_pos.y}
        end
      end
    end
    local entity = existing_templates[hero_template]
    if entity and is_client() then kr1_copy_line(pid, hero_template, store) end
    local hidden = entity and (entity._mp_intro_hidden or hide_hero(entity))
    if entity then entity._mp_intro_hidden = nil end
    if entity then entity._mp_intro_stop = true end   -- TASK-708: entrance at its stop

    local h_stats, h_skills, h_level = lookup_hero_stats(hero_template, pid)
    table.insert(cin_queue, {
      pid = pid,
      hero_template = hero_template,
      spawn_pos = {x = base_pos.x, y = base_pos.y},
      steam_name = get_player_name(pid),
      already_exists = already_exists,
      stats = h_stats,
      skills = h_skills,
      hero_level = h_level,
      _entity = entity,
      _hidden = hidden or nil,
    })

    ::continue_spawn::
  end
  reveal_hidden_heroes(store)

  -- Start cinematic
  if #cin_queue > 0 then
    local cin = M._cin
    cin.active = true
    cin.phase = "fade_in"
    cin.start_frame = rawget(_G, "_mp_frame") or 0
    cin.hero_idx = 0
    cin.hero_spawned = false
    cin.heroes = cin_queue
    cin.overlay_alpha = 0

    -- Save the game's own view (game.lua:64-93); the camera starts there and
    -- returns there.
    local game = game_gui.game
    cin.cam_orig_scale = game.game_scale
    cin.cam_orig_origin_x = game.game_ref_origin.x
    cin.cam_orig_origin_y = game.game_ref_origin.y
    local vis = store.visible_coords
    cin.cam_view = {
      scale = game.game_scale, ox = game.game_ref_origin.x, oy = game.game_ref_origin.y,
      sw = game.screen_w, sh = game.screen_h, ref_h = game.ref_h,
      vis = vis and {left = vis.left, right = vis.right, bottom = vis.bottom, top = vis.top},
    }
    cin.cam_x, cin.cam_y = M._camera_home(cin.cam_view)
    cin.cam_zoom = 1
    cin.cam_leg = nil

    M._heroes_spawned = true
    if store then store.paused = true end

    log.info("Cinematic started: %d heroes queued", #cin_queue)
  else
    M._heroes_spawned = true
    log.info("CINEMATIC skipped (no heroes)")
  end
end

--------------------------------------------------------------------------------
-- Play lock (TASK-032): no building, wave calls, powers or hero moves until
-- every player's hero is in (entity exists and the intro has finished).
--
-- Host:   unlocks when its own heroes are in, or after HEROES_IN_TIMEOUT_S of
--         (non-paused) level time, then tells peers with "heroes_in".
-- Client: unlocks only after the host's "heroes_in" AND its own intro is over
--         (or the host released by timeout). It never unlocks on its own.
--         Its own hero count is logged; a hero missing only here does not
--         keep it locked once the host has said heroes are in.
-- Solo / no lobby: never locked.
--------------------------------------------------------------------------------

local HEROES_IN_TIMEOUT_S = 45     -- host releases the lock after this long
local HEROES_IN_RESEND_S = 5       -- host repeats "heroes_in" this often...
local HEROES_IN_RESENDS = 3        -- ...this many extra times (late peers)

local function new_play_lock()
  return {
    heroes_in = false,    -- every player's hero exists and the intro is over
    unlocked = false,     -- play allowed on this machine
    host_said = nil,      -- client: cmd_data of the host's heroes_in
    waited = 0,           -- host: non-paused seconds since the level began
    last_clock = nil,
    sends = 0,            -- host: heroes_in packets sent
    next_send_at = nil,
  }
end

M._play_lock = new_play_lock()

local function now_s()
  if love and love.timer and love.timer.getTime then return love.timer.getTime() end
  return os.clock()
end

-- MP level store and lockstep, or nil when not in an MP level.
local function mp_level()
  local ls = package.loaded["mod.net.lockstep"]
  if not (ls and ls.lobby_ready) then return nil end
  local game_gui = package.loaded["all-desktop.game_gui"] or package.loaded["game_gui"]
  local store = game_gui and game_gui.game and game_gui.game.store
  if not (store and store.entities) then return nil end
  return store, ls
end

-- k = players whose hero entity exists, n = players with a hero. Read-only
-- count. A challenge hero lock expects no heroes: 0/0, so the lock opens at
-- once. TASK-387c (fuse.md 4c H4 step 3): a player the start gave no hero
-- is not waited for (it never gets one in the level: S268-1).
local function count_player_heroes(store, ls)
  if challenge_hero_locked(store) then return 0, 0 end
  local players = ls.player_count or M.player_count or 1
  local present = {}
  for _, e in pairs(store.entities) do
    if is_player_hero(e) and e.template_name then present[e.template_name] = true end
  end
  local k, n = 0, 0
  for pid = 1, players do
    local tmpl = hero.get_player_hero(pid)
    if tmpl then
      n = n + 1
      if present[M.live_template(tmpl)] then k = k + 1 end
    end
  end
  return k, n
end
M._count_player_heroes = count_player_heroes

local function send_heroes_in(ls, pl, store)
  local ok, err = pcall(ls.send_game_command, "heroes_in", {
    tick = store.tick or 0,
    by_timeout = pl.by_timeout or false,
    level_idx = store.level_idx,
  }, true)
  if not ok then log.error("heroes_in send failed: %s", tostring(err)) end
  pl.sends = pl.sends + 1
  pl.next_send_at = now_s() + HEROES_IN_RESEND_S
end

local function unlock(pl, store, why)
  pl.unlocked = true
  log.info("play unlocked at tick %d (%s)", store.tick or 0, why)
end

-- True while gameplay input must be refused on this machine.
function M.play_locked()
  if not mp_level() then return false end
  return not M._play_lock.unlocked
end

-- Client: the host says its heroes are in (or it released by timeout).
function M.on_host_heroes_in(cmd_data, from_pid)
  local store, ls = mp_level()
  if not store or ls.is_host then return end
  local pl = M._play_lock
  if pl.host_said then return end  -- resend
  if cmd_data.level_idx and store.level_idx and cmd_data.level_idx ~= store.level_idx then
    log.info("heroes_in for level %s ignored (this level is %s)",
      tostring(cmd_data.level_idx), tostring(store.level_idx))
    return
  end
  pl.host_said = cmd_data
  log.info("host P%d says heroes in at its tick %s (by_timeout=%s)", from_pid or 0,
    tostring(cmd_data.tick), tostring(cmd_data.by_timeout))
end

-- Called every frame (from update_cinematic) while in an MP level.
function M.update_play_lock()
  local store, ls = mp_level()
  if not store then return end
  local pl = M._play_lock

  if not pl.heroes_in and not pl.unlocked and M._heroes_spawned and not M._cin.active then
    local k, n = count_player_heroes(store, ls)
    if k >= n then
      pl.heroes_in = true
      log.info("all heroes in (%d/%d) at tick %d", k, n, store.tick or 0)
    end
  end

  if ls.is_host then
    if not pl.unlocked then
      local t = now_s()
      local paused = false
      pcall(function() paused = require("mod.hooks.pause_sync").is_mp_paused() end)
      if (store.tick_ts or 0) >= 1 and pl.last_clock and not paused then
        pl.waited = pl.waited + (t - pl.last_clock)
      end
      pl.last_clock = t
      if pl.heroes_in then
        unlock(pl, store, "all heroes in")
      elseif pl.waited >= HEROES_IN_TIMEOUT_S then
        local k, n = count_player_heroes(store, ls)
        log.info("lock released by timeout (%d/%d heroes)", k, n)
        pl.by_timeout = true
        unlock(pl, store, "timeout")
      end
      if pl.unlocked then send_heroes_in(ls, pl, store) end
    elseif pl.sends <= HEROES_IN_RESENDS and now_s() >= pl.next_send_at then
      send_heroes_in(ls, pl, store)
    end
    return
  end

  -- Client: never unlocks without the host's word. With it, the client's
  -- own intro must be over (unless the host released by timeout).
  local hs = pl.host_said
  local intro_over = M._heroes_spawned and not M._cin.active
  if not pl.unlocked and hs and (intro_over or hs.by_timeout) then
    local k, n = count_player_heroes(store, ls)
    unlock(pl, store, string.format("%s, local %d/%d",
      hs.by_timeout and "host released by timeout" or "host says heroes in", k, n))
  end
end

--------------------------------------------------------------------------------
-- Client hero portraits (TASK-063)
--
-- The game binds a HUD portrait to an entity id once, when LU.insert_hero
-- emits "hero-added" (all/level_utils.lua:482-483; game_gui.lua:179-181,
-- :1822), and reads store.entities[hero_id] every frame for the picture,
-- level badge, XP bar and health (game_gui.lua:1998-2041). On the client both
-- inserts that make portraits (the game's own start hero, spawn_single_hero)
-- are blocked by the host-spawn filter, and the host's copies arrive without
-- "hero-added". So portrait i is bound here to player i's hero, found by
-- template: a GUI field only. Heroes are never removed on death
-- (all/systems.lua:1109 skips e.hero) and respawn as the same entity.
--------------------------------------------------------------------------------

-- A missing hero is looked for every 30 calls (lockstep.update: one or two a
-- frame at 60 fps, so 2 to 4 times a second).
local PORTRAIT_SEARCH_FRAMES = 30
M._portrait_frames = 0
M._portrait_errors = 0     -- update_hero_portraits threw (first 3 logged)
M._portrait_added = nil    -- {store, restarts, ids}: ids given a portrait here, per level

-- TASK-352: a player whose hero is on the map but has no portrait at all gets
-- one through the game's own game_gui:add_hero (game_gui.lua:1414-1418, which
-- reads e.info.hero_portrait at :1823). That happens when the client never
-- runs a portrait-making insert: an unlocked heroic/iron run, or the host's
-- copy already here before the intro. Waits for the intro to end, which makes
-- its own portraits. Player portrait i stays player i's: stops at the first
-- player with no hero yet. Each hero id is added at most once per level.
-- have = the bar's player portraits (TASK-461: stage-hero portraits not counted).
local function add_missing_portraits(store, ls, game_gui, portraits, have)
  if not M._heroes_spawned or M._cin.active then return end
  if type(game_gui.add_hero) ~= "function" then return end
  local added = M._portrait_added
  -- game:restart keeps the store and bumps restart_count (all/game.lua:187);
  -- the heroes come back with the same ids and need portraits again.
  if not added or added.store ~= store or added.restarts ~= store.restart_count then
    added = { store = store, restarts = store.restart_count, ids = {} }
    M._portrait_added = added
  end
  local n = ls.player_count or M.player_count or 1
  for pid = have + 1, n do
    local tmpl = hero.get_player_hero(pid)
    local e = tmpl and find_player_hero(store, tmpl)
    if not (e and is_player_hero(e) and e.id ~= nil and e.info and e.info.hero_portrait) then
      return
    end
    for _, p in ipairs(portraits) do
      if type(p) == "table" and p.hero_id == e.id then return end
    end
    if added.ids[e.id] then return end
    added.ids[e.id] = true
    game_gui:add_hero(e)
    log.debug("[PORTRAIT] P%d had no portrait: added for %s id %s", pid, tmpl, tostring(e.id))
  end
end

-- TASK-451: the client's blocked hero inserts (its own room hero, the intro's
-- local spawns) still emit "hero-added" (all/level_utils.lua:483), so the HUD
-- gets portraits bound to ids never in the store, each keeping the picture it
-- was made with (game_gui.lua:1823; HeroPortrait:update skips a missing id,
-- :1999-2003). Portrait i shows only while its id is a hero on the map, once
-- per hero, and past the player count only for a stage hero. Hidden skips the
-- draw and clicks (kui.lua:726, :981); update still runs, so the picture
-- follows the bound hero once it is here (game_gui.lua:2038-2042).
-- TASK-461: stage heroes are deduped apart from player heroes (shown.stage),
-- so a stage hero sharing a player's template keeps its own portrait.
local function show_portrait(i, portrait, store, n, shown)
  local e = store.entities[portrait.hero_id]
  if type(e) == "table" and e.hero and not is_player_hero(e) then shown = shown.stage end
  local why = nil
  if not (type(e) == "table" and e.hero) then
    why = "not on the map"
  elseif shown[e.template_name] then
    why = "a second portrait of " .. tostring(e.template_name)
  elseif i > n and is_player_hero(e) then
    why = "past the player count " .. tostring(n)
  else
    shown[e.template_name] = true
  end
  local hide = why ~= nil
  if (portrait.hidden == true) == hide then return end
  portrait.hidden = hide
  if hide then
    log.info("[PORTRAIT] portrait %d hidden: id %s %s", i, tostring(portrait.hero_id), why)
  else
    log.info("[PORTRAIT] portrait %d shown: %s id %s", i, tostring(e.template_name),
      tostring(portrait.hero_id))
  end
end

-- TASK-461: a portrait bound to a stage hero (KRF L17's frigate, KRO
-- kr3_level06's hero_alleria_fixed) is never a player's. Marked on the
-- portrait once seen, so it stays the stage hero's for the level.
local function stage_portrait(portrait, store)
  if portrait._mp_stage_hero then return true end
  local e = store.entities[portrait.hero_id]
  if type(e) == "table" and e.hero and not is_player_hero(e) then
    portrait._mp_stage_hero = true
    return true
  end
  return false
end

-- TASK-461: the game's HudBottomView:add_hero (game_gui.lua:3528-3566) lays
-- out two portraits; each one from the third on gets the second's x and covers
-- it (KRF L17: P2's hero over the frigate). With BAR_MIN_PORTRAITS or more,
-- the shown portraits go side by side with the game's own spacing (first at
-- x 8, each next one portrait width - 18 to the right, separator between them
-- at width - 9, :3539-3557) and the powers move right one step per portrait
-- past the second (175 with two, :3536). Done again when the count or a
-- hidden flag changes; each new add_hero call moves them back.
local BAR_MIN_PORTRAITS = 3
local BAR_FIRST_X = 8
local BAR_OVERLAP = 18
local BAR_POWERS_X = 175

-- TASK-713 (spec 4b): players 3 to 6 get the same portraits in a second
-- group along the bottom border, EXTRA_GAP right of the power bar's end
-- (powers.pos.x + size.x, anchor x 0, game_gui.lua:3358-3363), in pid order,
-- each with a P# badge in the top bar's player colour. The group never
-- reaches the next-wave box (anchor = its size, at sw + 6, :3330-3334): the
-- step shrinks to fit, down to EXTRA_MIN_STEP. While the unit info bar is up
-- over them (InfoBar:show tweens pos.y from pos_hidden.y up by its height,
-- :3096-3135), they rise by as much as it is up. P1, P2 and stage heroes keep
-- the bar above.
local EXTRA_FIRST_PLAYER = 3
local EXTRA_GAP = 12
local EXTRA_MIN_STEP = 60
local STYLE_ALONE = "alone"        -- any other style name: the plain frame (:1908-1917)
-- Badge over the picture's top-left corner (picture 63 x 63 from x 19, y 15:
-- ov_cooldown, game_gui.lua:1829-1831), the portrait's own level font.
local BADGE_X, BADGE_Y, BADGE_W, BADGE_H = 20, 16, 26, 13
local BADGE_FONT, BADGE_FONT_SIZE = "TOONISH", 11
local BADGE_BACK = { 0, 0, 0, 170 }
-- The top bar's player colours (mod/ui/top_gold_bar.lua PLAYER_COLORS).
local BADGE_COLORS = {
  { 110, 160, 255, 255 }, { 255, 154, 92, 255 }, { 224, 123, 224, 255 },
  { 79, 210, 200, 255 }, { 180, 140, 255, 255 }, { 216, 184, 120, 255 },
}
M.BADGE_COLORS = BADGE_COLORS

-- The player (1..n) whose pick the portrait's hero is, or nil. Kept on the
-- portrait while it stays bound to the same id.
local function portrait_player(p, store, n)
  if p._mp_pid ~= nil and p._mp_pid_id == p.hero_id then return p._mp_pid end
  local e = store and store.entities[p.hero_id]
  if not (type(e) == "table" and e.hero and is_player_hero(e)) then return nil end
  for pid = 1, n do
    local tmpl = hero.get_player_hero(pid)
    if tmpl and e.template_name == M.live_template(tmpl) then
      p._mp_pid, p._mp_pid_id = pid, p.hero_id
      return pid
    end
  end
  return nil
end

local function by_player(a, b)
  if a.pid ~= b.pid then return a.pid < b.pid end
  return a.place < b.place
end

-- Takes players 3+ out of shown (P1, P2 and stage heroes stay) and returns
-- them as {p, pid} in player order. A portrait with no known player counts as
-- its place among the shown player portraits.
local function split_extra_players(game_gui, shown)
  local store = game_gui.game and game_gui.game.store
  local ls = package.loaded["mod.net.lockstep"]
  local n = type(ls) == "table" and ls.player_count or M.player_count or 1
  local keep, extras, place = {}, {}, 0
  for _, p in ipairs(shown) do
    if store and stage_portrait(p, store) then
      keep[#keep + 1] = p
    else
      place = place + 1
      local pid = portrait_player(p, store, n) or place
      if pid >= EXTRA_FIRST_PLAYER then
        extras[#extras + 1] = { p = p, pid = pid, place = place }
      else
        keep[#keep + 1] = p
      end
    end
  end
  table.sort(extras, by_player)
  for i = #shown, 1, -1 do shown[i] = nil end
  for i, p in ipairs(keep) do shown[i] = p end
  return extras
end

-- The P# badge on an extra portrait: a KUI view added once as its child
-- (drawn and hidden with it; clicks go through to the portrait).
local function set_badge(p, pid)
  local b = p._mp_badge
  if b == nil and pid ~= nil then
    local KView, GGLabel = rawget(_G, "KView"), rawget(_G, "GGLabel")
    if not (KView and GGLabel and type(p.add_child) == "function") then return end
    local V = require("klua.vector")
    b = KView:new(V.v(BADGE_W, BADGE_H))
    b.pos = V.v(BADGE_X, BADGE_Y)
    b.colors.background = { BADGE_BACK[1], BADGE_BACK[2], BADGE_BACK[3], BADGE_BACK[4] }
    local l = GGLabel:new(V.v(BADGE_W, BADGE_H))
    l.font_name, l.font_size = BADGE_FONT, BADGE_FONT_SIZE
    l.text_align, l.vertical_align, l.fit_lines = "center", "middle", 1
    for _, v in ipairs({ b, l }) do
      v.propagate_on_click, v.propagate_on_down, v.propagate_on_up = true, true, true
    end
    b:add_child(l)
    p:add_child(b)
    b._mp_label = l
    p._mp_badge = b
  end
  if b == nil then return end
  b.hidden = pid == nil
  if pid == nil then return end
  local c = BADGE_COLORS[((pid - 1) % #BADGE_COLORS) + 1]
  b._mp_label.text = "P" .. pid
  b._mp_label.colors.text = { c[1], c[2], c[3], c[4] }
end

-- How far the extra group rises: as far as the info bar is up, while it is
-- shown and overlaps the group across.
local function extras_lift(hud, ex)
  local ib = hud.infobar
  if not (type(ib) == "table" and not ib.hidden and type(ib.pos) == "table"
      and type(ib.pos_hidden) == "table" and type(ib.size) == "table") then
    return 0
  end
  local left = ib.pos.x - (type(ib.anchor) == "table" and ib.anchor.x or 0)
  if left >= ex.right or left + ib.size.x <= ex.left then return 0 end
  return math.max(0, ib.pos_hidden.y - ib.pos.y)
end

-- Every frame: moves the extra group (and its separators) to the current lift.
local function lift_extras(hud, bar)
  local ex = bar._mp_extras
  if not ex or #ex.views == 0 then return end
  local lift = extras_lift(hud, ex)
  if lift == bar._mp_lift then return end
  bar._mp_lift = lift
  for _, v in ipairs(ex.views) do v.pos.y = v._mp_y0 - lift end
end

-- A view's own y before any lift (portraits 0, separators 3: game_gui.lua:3546, :3553).
local function base_y(v)
  if v._mp_y0 == nil then v._mp_y0 = v.pos.y or 0 end
  return v._mp_y0
end

-- Lays the extras out right of the power bar; spare = separators the first
-- group left hidden.
local function lay_out_extras(hud, bar, extras, spare)
  local ex = { views = {}, left = 0, right = 0 }
  bar._mp_extras, bar._mp_lift = ex, nil
  if #extras == 0 then return end
  local powers, nw = hud.powers, hud.next_wave
  local w = extras[1].p.size.x
  local x0 = powers.pos.x + (type(powers.size) == "table" and powers.size.x or 0) + EXTRA_GAP
  local step = w - BAR_OVERLAP
  if #extras > 1 and type(nw) == "table" and type(nw.pos) == "table"
      and type(nw.size) == "table" then
    local hi = nw.pos.x - (type(nw.anchor) == "table" and nw.anchor.x or nw.size.x) - EXTRA_GAP
    if x0 + step * (#extras - 1) + w > hi then
      step = math.max(EXTRA_MIN_STEP, math.floor((hi - x0 - w) / (#extras - 1)))
    end
  end
  local where = {}
  for k, r in ipairs(extras) do
    local p = r.p
    if type(p.set_style) == "function" then
      p:set_style(#extras == 1 and STYLE_ALONE or (k == 1 and "left" or "right"))
    end
    p.pos.x = x0 + (k - 1) * step
    base_y(p)
    ex.views[#ex.views + 1] = p
    set_badge(p, r.pid)
    local s = k < #extras and spare[k]
    if s then
      s.hidden = false
      s.pos.x = p.pos.x + (w + step) / 2
      base_y(s)
      ex.views[#ex.views + 1] = s
    end
    where[#where + 1] = string.format("P%d@%s", r.pid, tostring(p.pos.x))
  end
  ex.left, ex.right = x0, x0 + (#extras - 1) * step + w
  log.info("[PORTRAIT] extra players right of the powers: %s, step %s",
    table.concat(where, ","), tostring(step))
end

local function lay_out_hero_bar(game_gui, portraits)
  if #portraits < BAR_MIN_PORTRAITS then return end
  local hud = game_gui.hud_bottom
  local bar = type(hud) == "table" and hud.herobar
  local powers = type(hud) == "table" and hud.powers
  if not (type(bar) == "table" and type(bar.children) == "table" and type(powers) == "table"
      and type(powers.pos) == "table") then
    return
  end
  local shown, is_portrait, key = {}, {}, {}
  for _, p in ipairs(portraits) do
    if type(p) == "table" and type(p.pos) == "table" and type(p.size) == "table" then
      is_portrait[p] = true
      if not p.hidden then shown[#shown + 1] = p end
      key[#key + 1] = p.hidden and "h" or "s"
    end
  end
  local extras = split_extra_players(game_gui, shown)
  for _, r in ipairs(extras) do key[#key + 1] = ":" .. r.pid end
  key = table.concat(key)
  lift_extras(hud, bar)
  if bar._mp_layout_key == key then return end
  bar._mp_layout_key = key
  local x = BAR_FIRST_X
  for k, p in ipairs(shown) do
    if type(p.set_style) == "function" then p:set_style(k == 1 and "left" or "right") end
    p.pos.x = x
    x = x + p.size.x - BAR_OVERLAP
    if p._mp_y0 ~= nil then p.pos.y = p._mp_y0 end
    set_badge(p, nil)
  end
  local k, spare = 0, {}
  for _, c in ipairs(bar.children) do
    if type(c) == "table" and not is_portrait[c] and type(c.pos) == "table" then
      k = k + 1
      c.hidden = k >= #shown
      if not c.hidden then c.pos.x = shown[k].pos.x + shown[k].size.x - BAR_OVERLAP / 2 end
      if c._mp_y0 ~= nil then c.pos.y = c._mp_y0 end
      if c.hidden then spare[#spare + 1] = c end
    end
  end
  powers.pos.x = BAR_POWERS_X
  if #shown > 2 then powers.pos.x = BAR_POWERS_X + shown[#shown].pos.x - shown[2].pos.x end
  if type(hud.update_bars_pos) == "function" then hud:update_bars_pos() end
  lay_out_extras(hud, bar, extras, spare)
  lift_extras(hud, bar)
  log.info("[PORTRAIT] bar laid out: %d of %d portraits shown (%s), powers at x %s",
    #shown + #extras, #portraits, key, tostring(powers.pos.x))
end

-- Called every frame (from update_cinematic). A portrait already bound to its
-- player's hero costs one table read; the entity search runs only for a
-- portrait that is not, and at most every PORTRAIT_SEARCH_FRAMES calls.
-- TASK-461: player k's portrait is the k-th one not bound to a stage hero
-- (pid below is the portrait's place in the bar, pid - stages the player);
-- a stage hero's portrait is never rebound. On the host only the bar layout.
function M.update_hero_portraits()
  local store, ls = mp_level()
  if not store then return end
  local game_gui = package.loaded["all-desktop.game_gui"] or package.loaded["game_gui"]
  local portraits = game_gui and game_gui.heroes
  if type(portraits) ~= "table" then return end
  if ls.is_host then
    lay_out_hero_bar(game_gui, portraits)
    return
  end
  M._portrait_frames = M._portrait_frames + 1
  local search = M._portrait_frames % PORTRAIT_SEARCH_FRAMES == 0
  -- n grows by one after each stage-hero portrait, so a player's portrait
  -- placed after one is still within the count for show_portrait.
  local n = ls.player_count or M.player_count or 1
  local shown = { stage = {} }
  local stages = 0
  for pid, portrait in ipairs(portraits) do
    local stage = type(portrait) == "table" and stage_portrait(portrait, store)
    local player = pid - stages
    local tmpl = not stage and hero.get_player_hero(player) or nil
    if tmpl and type(portrait) == "table" then
      local bound = store.entities[portrait.hero_id]
      if not (bound and is_player_hero(bound) and bound.template_name == M.live_template(tmpl)) and search then
        local e = find_player_hero(store, tmpl)
        if e and e.id ~= nil and e.id ~= portrait.hero_id then
          log.info("[PORTRAIT] P%d portrait bound to %s id %s (was id %s)",
            player, tmpl, tostring(e.id), tostring(portrait.hero_id))
          portrait.hero_id = e.id
        end
      end
      -- W26B (TASK-446): the bound copy's abroad KR1 steps, once per copy.
      if bound and not M._kr1_grown[bound] and is_player_hero(bound)
          and bound.template_name == M.live_template(tmpl) then
        local ok, err = pcall(M.kr1_copy_grow, bound, store, player)
        if not ok then log.error("KR1 copy steps of %s failed: %s", tmpl, tostring(err)) end
      end
    end
    if type(portrait) == "table" then show_portrait(pid, portrait, store, n, shown) end
    if stage then stages, n = stages + 1, n + 1 end
  end
  lay_out_hero_bar(game_gui, portraits)
  if search then add_missing_portraits(store, ls, game_gui, portraits, #portraits - stages) end
end

--------------------------------------------------------------------------------
-- Camera maths (TASK-187). The game draws world point (x, y) at
-- origin + (x, ref_h - y) * scale (game.lua:1140-1141). `view` is the game's
-- own view when the intro started: {scale, ox, oy, sw, sh, ref_h, vis}, vis =
-- store.visible_coords {left, right, bottom, top}, the world the game shows
-- (game.lua:79-93).
--------------------------------------------------------------------------------

-- World point at the centre of the game's own view.
function M._camera_home(view)
  local x = (view.sw / 2 - view.ox) / view.scale
  local y = view.ref_h - (view.sh / 2 - view.oy) / view.scale
  return x, y
end

-- Keep a centre coordinate inside [lo, hi]; the home value always counts as
-- inside, and a range the screen is wider than gives home.
local function clamp_camera_axis(c, lo, hi, home)
  if lo > hi then return home end
  lo, hi = math.min(lo, home), math.max(hi, home)
  return math.max(lo, math.min(hi, c))
end

-- Origin and scale for a camera centred on world (x, y) at `zoom`, moved in
-- so the screen never shows past the visible world.
function M._camera_origin(x, y, zoom, view)
  local s = view.scale * zoom
  local vis = view.vis
  if vis then
    local hx, hy = M._camera_home(view)
    local half_w, half_h = view.sw / (2 * s), view.sh / (2 * s)
    x = clamp_camera_axis(x, vis.left + half_w, vis.right - half_w, hx)
    y = clamp_camera_axis(y, vis.bottom + half_h, vis.top - half_h, hy)
  end
  return view.sw / 2 - x * s, view.sh / 2 - (view.ref_h - y) * s, s
end

-- Camera centre and zoom at frame `now`: smoothstep along cin.cam_leg; the
-- leg's end values exactly once it is over.
function M._camera_at(cin, now)
  local leg = cin.cam_leg
  if not leg then return cin.cam_x, cin.cam_y, cin.cam_zoom end
  local t = leg.frames > 0 and (now - leg.start) / leg.frames or 1
  if t >= 1 then return leg.to_x, leg.to_y, leg.to_zoom end
  t = math.max(0, t)
  local e = t * t * (3 - 2 * t)
  return leg.from_x + (leg.to_x - leg.from_x) * e,
    leg.from_y + (leg.to_y - leg.from_y) * e,
    leg.from_zoom + (leg.to_zoom - leg.from_zoom) * e
end

local function start_camera_leg(cin, now, x, y, zoom, frames)
  cin.cam_leg = {
    from_x = cin.cam_x, from_y = cin.cam_y, from_zoom = cin.cam_zoom,
    to_x = x, to_y = y, to_zoom = zoom, start = now, frames = frames,
  }
end

-- Camera centre that puts hero hd on focus pixel f, and how far (pixels) the
-- hero then lands outside the strip once the visible_coords clamp has moved
-- the camera (0 = inside).
local function aim_at_focus(hd, v, f, strip)
  local s = v.scale * CAMERA_ZOOM
  local x = hd.spawn_pos.x + (v.sw / 2 - f.x) / s
  local y = hd.spawn_pos.y + (f.y - v.sh / 2) / s
  local ox = M._camera_origin(x, y, CAMERA_ZOOM, v)
  local hx = ox + hd.spawn_pos.x * s
  return x, y, math.max(0, strip.x0 - hx, hx - strip.x1)
end

-- Camera centre for hero hd: the hero lands on the panel layout's focus point
-- (the free strip beside the panel, M._hero_focus) instead of the screen
-- centre. When the map edge clamp keeps the hero out of the strip, the
-- mirrored layout (panel on the left) is used if it fits the hero better;
-- the choice is kept on hd._mirror for the panel draw.
local function hero_camera_target(cin, hd)
  local v = cin.cam_view
  hd._mirror = false
  if not v then return hd.spawn_pos.x, hd.spawn_pos.y end
  local ok, f, strip = pcall(M._hero_focus, hd, v.sw, v.sh, false)
  if not ok then log.error("hero focus: %s", tostring(f)) end
  if not (ok and f) then return hd.spawn_pos.x, hd.spawn_pos.y end
  local x, y, miss = aim_at_focus(hd, v, f, strip)
  if miss > 0 then
    local ok_m, f_m, strip_m = pcall(M._hero_focus, hd, v.sw, v.sh, true)
    if ok_m and f_m then
      local xm, ym, miss_m = aim_at_focus(hd, v, f_m, strip_m)
      if miss_m < miss then
        hd._mirror = true
        x, y = xm, ym
      end
    end
  end
  return x, y
end

-- True while hero h is in but still arriving: its first sprite is on the
-- arrival animation and hasn't finished a run (the hero's update starts with
-- U.y_animation_play(this, "respawn", ...), 2026 kr2/game_scripts.lua:12284
-- hero_wizard and 8 more; U.animation_finished: runs > 0, all/utils.lua:247).
-- A spawned hero not in the store yet counts as arriving too.
local function hero_arriving(h)
  local game_gui = package.loaded["all-desktop.game_gui"] or package.loaded["game_gui"]
  local store = game_gui and game_gui.game and game_gui.game.store
  if not store then return false end
  local e = util.find_hero_by_template(store, h.hero_template)
  if not e then return true end
  if e._mp_intro_entering then return true end   -- TASK-708: entrance starts next tick
  local sp = e.render and e.render.sprites and e.render.sprites[1]
  return sp ~= nil and sp.name == ARRIVE_ANIMATION and (sp.runs or 0) == 0
end

-- Hold hero h's panel while the hero arrives: the intro pauses the game, so
-- the game runs during the hold (unless an MP pause is on) and the panel
-- clock stays at HERO_HOLD_FRAME; once the hero is visible, or after
-- HERO_ARRIVE_MAX_FRAMES, the game pauses again and the panel goes on.
-- cin.hero_holding tells the autotest to wait with its shot.
-- hero_wait counts frames, not calls: lockstep.update (and so this) runs up to
-- four times a frame (main_hook love.update and the present hook, each direct
-- and through lobby.update). Counting calls ended the hold after ~60 frames,
-- before the KRF Wizard's 39-frame respawn at 30 fps (~78 ticks) was over.
local function update_arrival_hold(cin, h, now)
  if cin.hero_arrived then return end
  local game_gui = package.loaded["all-desktop.game_gui"] or package.loaded["game_gui"]
  local store = game_gui and game_gui.game and game_gui.game.store
  local new_frame = cin.hero_wait_frame ~= now
  if (cin.hero_wait < HERO_ARRIVE_MAX_FRAMES or not new_frame) and hero_arriving(h) then
    if new_frame then
      cin.hero_wait_frame = now
      cin.hero_wait = cin.hero_wait + 1
    end
    cin.hero_holding = true
    local mp_paused = false
    pcall(function() mp_paused = require("mod.hooks.pause_sync").is_mp_paused() end)
    if store and not mp_paused then store.paused = false end
    if now - cin.start_frame > HERO_HOLD_FRAME then cin.start_frame = now - HERO_HOLD_FRAME end
    return
  end
  cin.hero_arrived = true
  cin.hero_holding = false
  -- TASK-360b: a ported hero's XHERO line, once per spawn on both sides.
  local xline = store and xhero.line(util.find_hero_by_template(store, h.hero_template), store)
  if xline then log.info("%s P%s", xline, tostring(h.pid)) end
  if cin.hero_wait > 0 then
    if store then store.paused = true end
    log.info("Cinematic: P%d hero %s %s after %d frames", h.pid, h.hero_template,
      cin.hero_wait >= HERO_ARRIVE_MAX_FRAMES and "still arriving, going on" or "arrived",
      cin.hero_wait)
  end
end

-- Back to the player's own view, arriving as the fade-out ends.
local function start_camera_home_leg(cin, now)
  if not cin.cam_view then return end
  local hx, hy = M._camera_home(cin.cam_view)
  start_camera_leg(cin, now, hx, hy, 1, FADE_OUT_FRAMES)
end

local function game_store()
  local game_gui = package.loaded["all-desktop.game_gui"] or package.loaded["game_gui"]
  return game_gui and game_gui.game and game_gui.game.store
end

-- TASK-482: the camera is at its leg's end (M._camera_at gives the end values).
local function camera_arrived(cin, now)
  local leg = cin.cam_leg
  return leg == nil or now - leg.start >= leg.frames
end

-- TASK-482: hero h's CINEMATIC line, once, when it is in the store after the
-- camera arrived (the spawn's queued insert lands on a later tick); "none"
-- when its panel ends (gone) without it.
local function log_hero_in(h, store, gone)
  if h._logged or h._arrived_tick == nil then return end
  local e = store and store.entities and find_player_hero(store, h.hero_template)
  if not (e or gone) then return end
  h._logged = true
  log.info("CINEMATIC hero %s P%s camera arrived t=%s spawned t=%s", h.hero_template,
    tostring(h.pid), tostring(h._arrived_tick), e and tostring(store.tick) or "none")
end

--------------------------------------------------------------------------------
-- Cinematic Update (called every frame from lockstep.update)
-- Uses _mp_frame as authoritative timer (ticks once per present())
--------------------------------------------------------------------------------

-- TASK-482: true while the hero intro (camera zoom) runs; read by the autotest.
function M.cinematic_active()
  return M._cin ~= nil and M._cin.active == true
end

function M.update_cinematic()
  local lock_ok, lock_err = pcall(M.update_play_lock)
  if not lock_ok then log.error("update_play_lock: %s", tostring(lock_err)) end
  local portraits_ok, portraits_err = pcall(M.update_hero_portraits)
  if not portraits_ok then
    M._portrait_errors = M._portrait_errors + 1
    if M._portrait_errors <= 3 then
      log.error("update_hero_portraits: %s", tostring(portraits_err))
    end
  end

  local cin = M._cin
  if not cin.active then return end

  local now = rawget(_G, "_mp_frame") or 0
  local elapsed = now - cin.start_frame

  -- Camera on its eased leg
  cin.cam_x, cin.cam_y, cin.cam_zoom = M._camera_at(cin, now)

  -- Phase: FADE_IN
  if cin.phase == "fade_in" then
    cin.overlay_alpha = math.min(1, elapsed / FADE_IN_FRAMES)
    if elapsed >= FADE_IN_FRAMES then
      cin.phase = "hero"
      cin.start_frame = now
      cin.hero_idx = 1
      cin.hero_spawned = false
      cin.hero_wait, cin.hero_arrived, cin.hero_holding = 0, false, false
      if cin.heroes[1] then
        local tx, ty = hero_camera_target(cin, cin.heroes[1])
        start_camera_leg(cin, now, tx, ty, CAMERA_ZOOM, CAMERA_PAN_FRAMES)
      end
      log.info("Cinematic: fade_in done, showing hero 1")
    end

  -- Phase: HERO (4 seconds per hero)
  elseif cin.phase == "hero" then
    local h = cin.heroes[cin.hero_idx]
    if not h then
      cin.phase = "fade_out"
      cin.start_frame = now
      start_camera_home_leg(cin, now)
      return
    end

    -- Spawn hero at the right moment, never before the camera is on its spot
    -- (TASK-482: the pan takes CAMERA_PAN_FRAMES, longer than HERO_SPAWN_FRAME)
    local store = game_store()
    if elapsed >= HERO_SPAWN_FRAME and not cin.hero_spawned and camera_arrived(cin, now) then
      cin.hero_spawned = true
      h._arrived_tick = store and store.tick or -1
      if h._hidden then
        show_hero(h._entity, h._hidden)
        h._hidden = nil
      end
      if type(h._entity) == "table" then   -- TASK-708: its own entrance now
        h._entity._mp_intro_stop = nil
        release_entrance(h._entity, store and store.tick)
      end
      if not h.already_exists then
        local spawned = M.spawn_single_hero(h.hero_template, h.spawn_pos, h.pid)
        log.info("Cinematic: spawned P%d hero %s", h.pid, h.hero_template)
        if not spawned then   -- TASK-482: refused after all, its stop ends now
          cin.hero_arrived = true
          cin.start_frame = now - HERO_FRAMES
        end
      end
    end
    if cin.hero_spawned then
      update_arrival_hold(cin, h, now)
      elapsed = now - cin.start_frame
      log_hero_in(h, store, false)
    end

    -- Next hero after HERO_FRAMES. TASK-482: h is shown by now; its leg
    -- started with its turn and ends at CAMERA_PAN_FRAMES < HERO_FRAMES, and
    -- the check above runs first in the same call.
    if elapsed >= HERO_FRAMES then
      log_hero_in(h, store, true)
      cin.hero_idx = cin.hero_idx + 1
      cin.start_frame = now
      cin.hero_spawned = false
      cin.hero_wait, cin.hero_arrived, cin.hero_holding = 0, false, false

      if cin.hero_idx <= #cin.heroes then
        local next_h = cin.heroes[cin.hero_idx]
        local tx, ty = hero_camera_target(cin, next_h)
        start_camera_leg(cin, now, tx, ty, CAMERA_ZOOM, CAMERA_PAN_FRAMES)
        log.info("Cinematic: moving to hero %d (P%d)", cin.hero_idx, next_h.pid)
      else
        cin.phase = "fade_out"
        cin.start_frame = now
        start_camera_home_leg(cin, now)
        log.info("Cinematic: all heroes shown, fading out")
      end
    end

  -- Phase: FADE_OUT: the camera eases back to the player's own view, arriving
  -- on the last frame (start_camera_home_leg)
  elseif cin.phase == "fade_out" then
    cin.overlay_alpha = math.max(0, 1 - elapsed / FADE_OUT_FRAMES)
    if elapsed >= FADE_OUT_FRAMES then
      cin.active = false
      cin.phase = "done"
      cin.overlay_alpha = 0
      cin.cam_zoom = 1

      -- Unpause game
      pcall(function()
        local game_gui = package.loaded["all-desktop.game_gui"] or package.loaded["game_gui"]
        if game_gui and game_gui.game and game_gui.game.store then
          game_gui.game.store.paused = false
        end
      end)

      -- Re-show notification if user hadn't closed it before cinematic
      M.restore_notification_after_cinematic()

      M._hero_diag_frame = now + 120
      log.info("Cinematic complete — game unpaused")
    end
  end
end

--------------------------------------------------------------------------------
-- Camera: Apply before draw, Restore after draw
--------------------------------------------------------------------------------

function M.apply_cinematic_camera()
  local cin = M._cin
  if not cin.active or not cin.cam_orig_scale then return end
  if cin.cam_zoom <= 1.01 and cin.phase == "fade_in" then return end

  local game_gui = package.loaded["all-desktop.game_gui"] or package.loaded["game_gui"]
  if not game_gui or not game_gui.game then return end
  local game = game_gui.game

  if not cin.cam_view then return end

  local origin_x, origin_y, new_scale =
    M._camera_origin(cin.cam_x, cin.cam_y, cin.cam_zoom, cin.cam_view)
  game.game_scale = new_scale
  game.game_ref_origin.x = origin_x
  game.game_ref_origin.y = origin_y
end

function M.restore_cinematic_camera()
  local cin = M._cin
  if not cin.cam_orig_scale then return end

  local game_gui = package.loaded["all-desktop.game_gui"] or package.loaded["game_gui"]
  if not game_gui or not game_gui.game then return end
  local game = game_gui.game

  game.game_scale = cin.cam_orig_scale
  game.game_ref_origin.x = cin.cam_orig_origin_x
  game.game_ref_origin.y = cin.cam_orig_origin_y

  if not cin.active then
    cin.cam_orig_scale = nil
    cin.cam_orig_origin_x = nil
    cin.cam_orig_origin_y = nil
  end
end

--------------------------------------------------------------------------------
-- Draw Cinematic Overlay
--------------------------------------------------------------------------------

-- Resolve a sprite name to the pieces needed to draw or measure it.
-- Returns nil if the sprite is unknown or its atlas PNG isn't in memory.
local function resolve_sprite(name, scale)
  local I = nil
  pcall(function() I = require("klove.image_db") end)
  if not I then return nil end

  local frame = I:s(name, true)  -- true = optional (no error if missing)
  if not frame or not frame.quad then return nil end

  local img_data = I.db_images and I.db_images[frame.atlas]
  if not img_data or not img_data[1] then return nil end

  return frame, img_data[1], (frame.ref_scale or 1) * (scale or 1)
end

-- Draw a sprite positioned by its PADDED frame origin, offsetting by trim.
-- Returns the padded frame size — use for sprites the game itself lays out this way.
local function draw_sprite(G, name, x, y, scale, alpha)
  local frame, img, ref_scale = resolve_sprite(name, scale)
  if not frame then return 0, 0 end

  local tx = (frame.trim and frame.trim[1] or 0) * ref_scale
  local ty = (frame.trim and frame.trim[2] or 0) * ref_scale

  G.setColor(255, 255, 255, math.floor((alpha or 1) * 255))
  G.draw(img, frame.quad, x + tx, y + ty, 0, ref_scale, ref_scale)

  local sw = (frame.size and frame.size[1] or 0) * ref_scale
  local sh = (frame.size and frame.size[2] or 0) * ref_scale
  return sw, sh
end

--------------------------------------------------------------------------------
-- Loading Screen (drawn during sync start wait)
--------------------------------------------------------------------------------

function M.show_loading_screen(level_idx)
  M._loading_screen = true
  M._loading_level_idx = level_idx
  log.info("Loading screen shown (level_idx=%s)", tostring(level_idx))
end

function M.hide_loading_screen()
  M._loading_screen = false
  M._loading_level_idx = nil
end

-- Label alpha while waiting: a slow pulse between these, so a long wait
-- doesn't look frozen (the text itself never changes, so it doesn't shift).
local WAITING_ALPHA_MIN, WAITING_ALPHA_MAX = 0.6, 1
local WAITING_PULSE_PER_FRAME = 0.06

-- Name kept for the present hook (tools/stub/overlay.lua), which calls it every
-- frame. TASK-311: no Love drawing any more; it shows or hides the game label
-- "WAITING FOR ALL PLAYERS TO LOAD" on the level window (mod/coop/hud_label),
-- centred in the upper part of the screen, clear of the HUD and the unit info
-- panel at the bottom that the old black bar covered.
function M.draw_waiting_overlay()
  local main_hook = package.loaded["mod.main_hook"]
  local waiting = type(main_hook) == "table" and main_hook._waiting_for_sync_start
  local ok, hud_label = pcall(require, "mod.coop.hud_label")
  if not ok or type(hud_label) ~= "table" then return end
  if not waiting then
    hud_label.update("waiting", nil)
    return
  end
  local frame = tonumber(rawget(_G, "_mp_frame")) or 0
  local pulse = 0.5 + 0.5 * math.sin(frame * WAITING_PULSE_PER_FRAME)
  hud_label.update("waiting", hud_label.WAITING_TEXT,
    WAITING_ALPHA_MIN + (WAITING_ALPHA_MAX - WAITING_ALPHA_MIN) * pulse)
end

function M.draw_loading_screen()
  if not M._loading_screen then return end

  pcall(function()
    local G = love.graphics
    local sw, sh = G.getWidth(), G.getHeight()

    G.setCanvas()
    G.origin()
    G.setScissor()

    -- Pick themed background based on level region
    local idx = M._loading_level_idx or 1
    local bg_name = "loading_grass"  -- default
    if idx >= 13 then bg_name = "loading_blackburn"
    elseif idx >= 10 then bg_name = "loading_wasteland"
    elseif idx >= 6 then bg_name = "loading_ice"
    end

    -- No background sprite, no loading screen (TASK-311, no fallbacks): the
    -- bar and text are drawn only over the game's own loading art.
    if not resolve_sprite(bg_name, 1) then return end

    -- Draw loading background (scaled to fill screen)
    draw_sprite(G, bg_name, 0, 0, 1, 1)

    -- Vignette overlay
    draw_sprite(G, "loading_vignette_small", 0, 0, 1, 1)

    -- Progress bar background (centered near bottom)
    local bar_scale = 1.2
    local bar_y = sh - 100
    local bar_bg_w, bar_bg_h = draw_sprite(G, "loading_barBg_0001",
      (sw - 422 * bar_scale) / 2, bar_y, bar_scale, 1)

    -- Progress bar fill (pulse animation)
    local pulse = 0.5 + 0.5 * math.sin((rawget(_G, "_mp_frame") or 0) * 0.08)
    G.setColor(255, 255, 255, math.floor(150 + 105 * pulse))
    draw_sprite(G, "loading_bar",
      (sw - 396 * bar_scale) / 2 + 13 * bar_scale,
      bar_y + 10 * bar_scale, bar_scale, 1)

    -- "Waiting for players..." text
    if not M._font_loading then M._font_loading = G.newFont(22) end
    local old_font = G.getFont()
    G.setFont(M._font_loading)

    local wait_text = "Waiting for all players to load..."
    local tw = M._font_loading:getWidth(wait_text)
    G.setColor(0, 0, 0, 180)
    G.print(wait_text, (sw - tw) / 2 + 1, bar_y - 40 + 1)
    G.setColor(255, 230, 160, 255)
    G.print(wait_text, (sw - tw) / 2, bar_y - 40)

    if old_font then G.setFont(old_font) end
    G.setColor(255, 255, 255, 255)
  end)
end

--------------------------------------------------------------------------------
-- Cinematic Hero Spawn Overlay: hero panel layout (TASK-187)
--
-- Laid out the way game_gui lays out its own views: a virtual space of
-- game_gui.ref_w x ref_h (1024x768) fitted to the window by the game's
-- SU.clamp_window_aspect (game_gui.lua:398; 4:3 to 16:9, letterboxed outside
-- that), so a pixel is origin + units * scale. A sprite's size in units is its
-- frame size times its ref_scale (image_db.lua:408). Everything below is in
-- units unless named _px.
--------------------------------------------------------------------------------

local PANEL_MARGIN = 24          -- window edge to panel / portrait
local PANEL_GAP = 24             -- portrait column to the hero strip
local PANEL_MAX_SCALE = 1.2      -- the wood is never drawn bigger than this
local BIG_NAME_GAP = 10          -- big portrait to its name sprite
-- Free strip between the portrait column (or the left margin) and the panel;
-- the intro camera puts the hero in its middle (L.focus), never under the panel.
local HERO_STRIP = 160

-- Hero room frames are loaded at scale 1 in screen_map's 1080-high space
-- (screen_map.lua:58-60); this converts them to game_gui's units.
local HERO_ROOM_REF_H = 1080

-- The wood (options_bg_notxt) as the game's own PauseView uses it, in KR1
-- units (720x570 frame at 768/1080 = 512x405.3, game_gui.lua:3863-3945):
-- header plate (172, 30) 170x32; controls from x 45 to 467, y 100 to 368.
-- Scaled by the measured frame size, so another game's wood keeps the ratios.
local WOOD_W, WOOD_H = 512, 405.33
local WOOD_HEADER = { x = 172, y = 30, w = 170, h = 32 }
local WOOD_CONTENT = { x0 = 48, y0 = 84, x1 = 464, y1 = 356 }

-- Rows inside the wood's content box (wood units). Row heights and gaps grow
-- up to ROW_GROW_MAX to fill the box; fonts and text columns never grow. Both
-- shrink together when the rows are taller than the box.
local ROW_PLAYER = 28
local ROW_PORTRAIT = 56
local ROW_STAT = 26
local ROW_SKILL_TITLE = 22
local ROW_SKILL = 22
local ROW_GAP = 6
local ROW_GROW_MAX = 1.3
local LEVEL_W = 70               -- "Lv N" at the right of the player row
local LABEL_W = 92               -- stat label column (bar rows)
local VALUE_LABEL_W = 120        -- stat label column (value rows, "Attack rate")
local VALUE_W = 40               -- "6/8" column
local BAR_GAP = 8
local BAR_ROW_FILL = 0.85        -- stat bar height / row height
local SKILL_LABEL_W = 220
local SKILL_BAR_ROW_FILL = 0.7   -- skill bar height / row height
local STAT_ROWS = 4

-- Font sizes (wood units), font_db aliases the game's own views use: "h"
-- (GGPanelHeader, gg_views_custom.lua:428), "body_bold" / "body" (hero room,
-- hero_room_view.lua:829-854), "infobar_stats" (InfoBar, game_gui.lua:3027).
local FONT_HEADER = 22
local FONT_PLAYER = 20
local FONT_LEVEL = 16
local FONT_DESC = 16
local FONT_STAT = 15
local FONT_SKILL_TITLE = 17
local FONT_SKILL = 15
local FONT_MIN_PX = 8            -- text shrinks to fit its box down to this

local STAT_MAX = 8               -- hero_data stats are 0..8 (hero room dots)
local SKILL_MAX = 3
local STAT_LABELS = { "Health", "Damage", "Range", "Speed" }
local STAT_KEYS = { "health", "damage", "range", "speed" }
-- Games whose hero_data has no stats (KRF, KRO) show what their own hero room
-- shows, as text: hp_max, damage min - max, armor and attack rate words
-- (2026 all-desktop/screen_map.lua get_hero_stats, from the hero's info.fn).
local VALUE_LABELS = { "Health", "Damage", "Armor", "Attack rate" }

-- The game's slider bar (VolumeSlider, gg_views_custom.lua:139-144): the
-- fill sits at this fraction of the background and is scaled in x by value.
local BAR_BG_FRAME, BAR_FILL_FRAME = "options_barBg", "options_bar"
local BAR_FILL_OX, BAR_FILL_OY = 0.02666666666666667, 0.3333333333333333
local PANEL_FRAME = "options_bg_notxt"

-- Text colours of the hero room (hero_room_view.lua:836-880).
local COLOR_TITLE = { 155, 78, 29 }
local COLOR_TEXT = { 231, 225, 181 }
local COLOR_HEADER = { 250, 250, 250 }   -- GGPanelHeader (gg_views_custom.lua:422)

-- Pixel layout of the hero panel for a win_w x win_h window.
--   parts.gui_ref_w, gui_ref_h  game_gui.ref_w / ref_h
--   parts.panel_w, panel_h      the wood's frame size in units
--   parts.bar_aspect            options_barBg height / width
--   parts.big                   nil, or {w, h, name_w, name_h} in units: the
--                               big portrait and its name sprite (KR1)
--   parts.stat_mode             "bars" (hero_data stats, KR1), "values" (the
--                               hero's info, KRF/KRO) or nil (no stat rows)
--   parts.skills                number of skill rows
--   parts.mirror                true: panel at the left edge, portrait column
--                               at the right (a hero the map edge keeps right)
--   su                          the game's screen_utils module
-- Returns a table of {x, y, w, h} pixel rects, font sizes in pixels,
-- L.strip {x0, x1}: the free strip's pixel span, and L.focus {x, y}: the
-- pixel the camera puts the hero on (the strip's middle).
function M._panel_layout(win_w, win_h, parts, su)
  local vw, vh, s, origin = su.clamp_window_aspect(win_w, win_h, parts.gui_ref_w,
    parts.gui_ref_h)
  local function rect(x, y, w, h)
    return { x = origin.x + x * s, y = origin.y + y * s, w = w * s, h = h * s }
  end

  local pw, ph = parts.panel_w, parts.panel_h
  local big = parts.big
  local col_w, col_h, gap = 0, 0, 0
  if big then
    col_w = math.max(big.w, big.name_w)
    col_h = big.h + BIG_NAME_GAP + big.name_h
    gap = PANEL_GAP
  end
  local k = math.min(PANEL_MAX_SCALE,
    (vw - 2 * PANEL_MARGIN - gap - HERO_STRIP) / (col_w + pw),
    (vh - 2 * PANEL_MARGIN) / math.max(col_h, ph))

  local L = { scale = s, k = k, stats = {}, skills = {}, fonts = {} }

  -- Panel at one edge (right, or left when mirrored), the portrait column at
  -- the other, the hero strip between them.
  local mirror = parts.mirror == true
  local px0 = mirror and PANEL_MARGIN or (vw - PANEL_MARGIN - pw * k)
  local py0 = (vh - ph * k) / 2
  L.panel = rect(px0, py0, pw * k, ph * k)
  local col_x = mirror and (vw - PANEL_MARGIN - col_w * k) or PANEL_MARGIN
  if big then
    local by = (vh - col_h * k) / 2
    L.big = rect(col_x + (col_w - big.w) * k / 2, by, big.w * k, big.h * k)
    L.big_name = rect(col_x + (col_w - big.name_w) * k / 2,
      by + (big.h + BIG_NAME_GAP) * k, big.name_w * k, big.name_h * k)
  end
  local strip_x0, strip_x1
  if mirror then
    strip_x0, strip_x1 = px0 + pw * k, big and col_x or (vw - PANEL_MARGIN)
  else
    strip_x0, strip_x1 = big and (col_x + col_w * k) or PANEL_MARGIN, px0
  end
  L.strip = { x0 = origin.x + strip_x0 * s, x1 = origin.x + strip_x1 * s }
  L.focus = { x = (L.strip.x0 + L.strip.x1) / 2, y = win_h / 2 }

  -- Wood units to virtual units.
  local fu, fv = pw * k / WOOD_W, ph * k / WOOD_H
  L.header = rect(px0 + WOOD_HEADER.x * fu, py0 + WOOD_HEADER.y * fv,
    WOOD_HEADER.w * fu, WOOD_HEADER.h * fv)
  local cx, cy = px0 + WOOD_CONTENT.x0 * fu, py0 + WOOD_CONTENT.y0 * fv
  local cw = (WOOD_CONTENT.x1 - WOOD_CONTENT.x0) * fu
  local ch = (WOOD_CONTENT.y1 - WOOD_CONTENT.y0) * fv
  L.content = rect(cx, cy, cw, ch)

  local n_skills = parts.skills or 0
  local n_stats = parts.stat_mode and STAT_ROWS or 0
  local need = ROW_PLAYER + ROW_GAP + ROW_PORTRAIT + n_stats * ROW_STAT
  if n_stats > 0 then need = need + ROW_GAP end
  if n_skills > 0 then
    need = need + ROW_GAP + ROW_SKILL_TITLE + n_skills * ROW_SKILL
  end
  local fit = ch / (need * fu)
  local rr = fu * math.min(ROW_GROW_MAX, fit)   -- row heights and gaps
  local rf = fu * math.min(1, fit)              -- fonts and text columns

  local y = cy
  L.player = rect(cx, y, cw - LEVEL_W * rf, ROW_PLAYER * rr)
  L.level = rect(cx + cw - LEVEL_W * rf, y, LEVEL_W * rf, ROW_PLAYER * rr)
  y = y + (ROW_PLAYER + ROW_GAP) * rr
  L.portrait = rect(cx, y, ROW_PORTRAIT * rr, ROW_PORTRAIT * rr)
  L.desc = rect(cx + ROW_PORTRAIT * rr + BAR_GAP * rf, y,
    cw - ROW_PORTRAIT * rr - BAR_GAP * rf, ROW_PORTRAIT * rr)
  y = y + ROW_PORTRAIT * rr
  if n_stats > 0 then y = y + ROW_GAP * rr end

  if parts.stat_mode == "bars" then
    -- Stat bars keep the game's bar proportions: as wide as the row allows,
    -- no taller than BAR_ROW_FILL of the row.
    local rest = cw - (LABEL_W + VALUE_W + 2 * BAR_GAP) * rf
    local bar_h = math.min(rest * parts.bar_aspect, ROW_STAT * rr * BAR_ROW_FILL)
    local bar_w = bar_h / parts.bar_aspect
    for i = 1, n_stats do
      local bx = cx + (LABEL_W + BAR_GAP) * rf
      L.stats[i] = {
        label = rect(cx, y, LABEL_W * rf, ROW_STAT * rr),
        bar = rect(bx, y + (ROW_STAT * rr - bar_h) / 2, bar_w, bar_h),
        value = rect(bx + bar_w + BAR_GAP * rf, y, VALUE_W * rf, ROW_STAT * rr),
      }
      y = y + ROW_STAT * rr
    end
  elseif parts.stat_mode == "values" then
    for i = 1, n_stats do
      local vx = (VALUE_LABEL_W + BAR_GAP) * rf
      L.stats[i] = {
        label = rect(cx, y, VALUE_LABEL_W * rf, ROW_STAT * rr),
        value = rect(cx + vx, y, cw - vx, ROW_STAT * rr),
      }
      y = y + ROW_STAT * rr
    end
  end

  if n_skills > 0 then
    y = y + ROW_GAP * rr
    L.skills_title = rect(cx, y, cw, ROW_SKILL_TITLE * rr)
    y = y + ROW_SKILL_TITLE * rr
    local sk_label = math.min(SKILL_LABEL_W * rf, cw / 2)
    local sk_rest = cw - sk_label - BAR_GAP * rf
    local sk_h = math.min(sk_rest * parts.bar_aspect, ROW_SKILL * rr * SKILL_BAR_ROW_FILL)
    for i = 1, n_skills do
      L.skills[i] = {
        label = rect(cx, y, sk_label, ROW_SKILL * rr),
        bar = rect(cx + sk_label + BAR_GAP * rf, y + (ROW_SKILL * rr - sk_h) / 2,
          sk_h / parts.bar_aspect, sk_h),
      }
      y = y + ROW_SKILL * rr
    end
  end

  L.fonts = {
    header = FONT_HEADER * fu * s, player = FONT_PLAYER * rf * s, level = FONT_LEVEL * rf * s,
    desc = FONT_DESC * rf * s, stat = FONT_STAT * rf * s,
    skill_title = FONT_SKILL_TITLE * rf * s, skill = FONT_SKILL * rf * s,
  }
  return L
end

-- A frame's padded size and its visible (trimmed) offset and size, in frame
-- pixels; nil when the frame is not loaded.
local function frame_box(name)
  local frame, img = resolve_sprite(name, 1)
  if not frame then return nil end
  local fw = frame.size and frame.size[1] or 0
  local fh = frame.size and frame.size[2] or 0
  local tx = frame.trim and frame.trim[1] or 0
  local ty = frame.trim and frame.trim[2] or 0
  local qw = frame.f_quad and frame.f_quad[3] or fw
  local qh = frame.f_quad and frame.f_quad[4] or fh
  return { frame = frame, img = img, w = fw, h = fh, tx = tx, ty = ty, qw = qw, qh = qh }
end

-- Draw a frame's padded box stretched (uniformly, by width) over rect.
-- Returns the pixels per frame pixel, or nil if the frame is not loaded.
local function draw_frame_box(G, name, rect, alpha, x_fill)
  local b = frame_box(name)
  if not b or b.w <= 0 then return nil end
  local sc = rect.w / b.w
  G.setColor(255, 255, 255, math.floor(alpha * 255))
  G.draw(b.img, b.frame.quad, rect.x + b.tx * sc, rect.y + b.ty * sc, 0,
    sc * (x_fill or 1), sc)
  return sc
end

-- Draw a frame's visible pixels as large as fit in rect, centred.
local function draw_frame_fit(G, name, rect, alpha)
  local b = frame_box(name)
  if not b or b.qw <= 0 or b.qh <= 0 then return end
  local sc = math.min(rect.w / b.qw, rect.h / b.qh)
  G.setColor(255, 255, 255, math.floor(alpha * 255))
  G.draw(b.img, b.frame.quad, rect.x + (rect.w - b.qw * sc) / 2,
    rect.y + (rect.h - b.qh * sc) / 2, 0, sc, sc)
end

-- The game's slider bar over rect, filled to value / max_val.
local function draw_bar(G, rect, value, max_val, alpha)
  local sc = draw_frame_box(G, BAR_BG_FRAME, rect, alpha)
  if not sc then return end
  local fill = math.max(0, math.min(1, (value or 0) / max_val))
  if fill <= 0 then return end
  local fb = frame_box(BAR_FILL_FRAME)
  if not fb then return end
  G.draw(fb.img, fb.frame.quad, rect.x + BAR_FILL_OX * rect.w + fb.tx * sc * fill,
    rect.y + BAR_FILL_OY * rect.h + fb.ty * sc, 0, sc * fill, sc)
end

-- The game's font (font_db alias) at size_px, shrunk until text fits max_w.
local function fit_font(alias, size_px, text, max_w)
  local F = package.loaded["klove.font_db"]
  if not F then return nil end
  local size = math.floor(size_px)
  local font = nil
  while true do
    font = F:f(alias, size)
    if not font or font:getWidth(text) <= max_w or size <= FONT_MIN_PX then break end
    size = size - 1
  end
  return font
end

-- Text in rect (vertically centred), shrunk to its width, with a shadow.
local function draw_text(G, text, alias, size_px, rect, align, color, alpha)
  local font = fit_font(alias, size_px, text, rect.w)
  if not font then return end
  G.setFont(font)
  local y = math.floor(rect.y + (rect.h - font:getHeight()) / 2)
  local x = math.floor(rect.x)
  G.setColor(0, 0, 0, math.floor(alpha * 150))
  G.printf(text, x + 1, y + 1, rect.w, align)
  G.setColor(color[1], color[2], color[3], math.floor(alpha * 255))
  G.printf(text, x, y, rect.w, align)
end

-- The hero's own portrait frame: the one the in-level HUD draws
-- (template info.hero_portrait, game_gui.lua:1823), so every game has it.
local function hud_portrait_frame(template)
  local E = package.loaded["entity_db"]
  local tpl = E and E.entities and E.entities[template]
  return tpl and tpl.info and tpl.info.hero_portrait
end

-- A string of the running game's own text table, nil when it has none
-- (the game's _() would return the key itself, all/i18n.lua:38-52).
local function game_text(key)
  local i18n = package.loaded["i18n"]
  local msgs = i18n and i18n.msgs and i18n.msgs[i18n.current_locale]
  local text = msgs and msgs[key]
  return type(text) == "string" and text or nil
end

-- The hero's text key prefix as the game's hero room builds it
-- (string.upper(info.i18n_key or name), 2026 all-desktop/screen_map.lua
-- get_hero_stats).
local function hero_text_prefix(template)
  local E = package.loaded["entity_db"]
  local tpl = E and E.entities and E.entities[template]
  local key = tpl and tpl.info and tpl.info.i18n_key or template
  return string.upper(tostring(key))
end

-- Class line: the game's own "<HERO>_CLASS" string (KRF, KRO); else the
-- hero list's desc (KR1's table; nil in other games). get_hero_info's stand-in
-- for a hero not in the list (no portrait) is never shown.
local function hero_class_line(template, hero_info)
  local text = game_text(hero_text_prefix(template) .. "_CLASS")
  if text then return text end
  return hero_info and hero_info.portrait and hero_info.desc or nil
end

-- How the panel shows stats: "bars" for hero_data stats (KR1), "values" when
-- the hero has an info function (the in-level numbers KRF/KRO's hero room
-- shows), nil when the game has neither (no stat rows, nothing invented).
local function stat_mode(hd)
  if hd.stats then return "bars" end
  local E = package.loaded["entity_db"]
  local tpl = E and E.entities and E.entities[hd.hero_template]
  if tpl and tpl.info and type(tpl.info.fn) == "function" then return "values" end
  return nil
end

-- The value rows from the live hero (after its level-up), as the game's own
-- hero room words them: hp_max, "min - max", armor word, attack rate word.
-- Read once, when the hero exists (it spawns early in its panel); a value the
-- game has no text for stays nil.
local function hero_value_rows(hd)
  if hd._value_rows then return hd._value_rows end
  local game_gui = package.loaded["all-desktop.game_gui"] or package.loaded["game_gui"]
  local store = game_gui and game_gui.game and game_gui.game.store
  local e = util.find_hero_by_template(store, hd.hero_template)
  if not (e and e.info and type(e.info.fn) == "function") then return nil end
  local rows = {}
  local ok, err = pcall(function()
    -- W23C-01: a client's unscaled copy shows the host's f(N) numbers.
    local info = intro_art.card_values(e, e.info.fn(e))
    rows[1] = info.hp_max and tostring(info.hp_max)
    if info.damage_min and info.damage_max then
      rows[2] = info.damage_min .. " - " .. info.damage_max
    end
    local GU = package.loaded["gui_utils"]
    if GU and GU.armor_value_desc then rows[3] = GU.armor_value_desc(info.armor) end
    rows[4] = game_text(hero_text_prefix(hd.hero_template) .. "_ATTACKRATE")
  end)
  if not ok then log.error("hero panel values for %s: %s", hd.hero_template, tostring(err)) end
  hd._value_rows = rows
  return rows
end

-- Size of a frame in game_gui units (frame px * ref_scale * extra).
local function frame_units(name, extra)
  local b = frame_box(name)
  if not b then return nil end
  local rs = (b.frame.ref_scale or 1) * (extra or 1)
  return b.w * rs, b.h * rs, b.qw * rs, b.qh * rs
end

-- Sorted skill rows {name, level}, so the panel order never changes.
local function sorted_skills(skills)
  local out = {}
  for name, level in pairs(skills or {}) do out[#out + 1] = { name = name, level = level } end
  table.sort(out, function(a, b) return a.name < b.name end)
  return out
end

-- Layout parts from the loaded frames (bp_idx: the hero's hero-room portrait
-- number, nil for none); nil if the wood or the bar is not loaded (then there
-- is no panel).
local function panel_parts(bp_idx, skill_count, mode)
  local game_gui = package.loaded["all-desktop.game_gui"] or package.loaded["game_gui"]
  if not (game_gui and game_gui.ref_w and game_gui.ref_h) then return nil end
  local pw, ph = frame_units(PANEL_FRAME)
  local bw, bh = frame_units(BAR_BG_FRAME)
  if not (pw and bw and bw > 0) then return nil end
  local parts = {
    gui_ref_w = game_gui.ref_w, gui_ref_h = game_gui.ref_h,
    panel_w = pw, panel_h = ph, bar_aspect = bh / bw, skills = skill_count,
    stat_mode = mode,
  }
  if not bp_idx then return parts end
  local hr = game_gui.ref_h / HERO_ROOM_REF_H
  local _, _, big_w, big_h = frame_units(string.format("heroroom_bigportraits_%04d", bp_idx), hr)
  local _, _, name_w, name_h = frame_units(
    string.format("heroroom_bigportraits_name_%04d", bp_idx), hr)
  if big_w and name_w then
    parts.big = { w = big_w, h = big_h, name_w = name_w, name_h = name_h }
  end
  return parts
end

-- The pixel the intro camera puts hero hd on in a w x h window (L.focus) and
-- the strip around it (L.strip), for the normal or mirrored layout; nil when
-- the panel can't be laid out (then the camera centres the hero).
function M._hero_focus(hd, w, h, mirror)
  local su = package.loaded["screen_utils"]
  if not (su and su.clamp_window_aspect) then return nil end
  local parts = panel_parts(intro_art.big_index(hd.hero_template), 0, nil)
  if not parts then return nil end
  parts.mirror = mirror == true
  local L = M._panel_layout(w, h, parts, su)
  return L.focus, L.strip
end

-- Draw hero panel number cin.hero_idx for a w x h target (the window, or a
-- shot canvas). The caller has set the canvas and reset the transform.
local function draw_hero_panel(G, w, h)
  local cin = M._cin
  local hd = cin.heroes[cin.hero_idx]
  local su = package.loaded["screen_utils"]
  if not (hd and su and su.clamp_window_aspect) then return end

  local color = PLAYER_COLORS[hd.pid] or { 255, 255, 255 }
  local hero_info = hero.get_hero_info(hd.hero_template)
  local bp_idx = intro_art.big_index(hd.hero_template)  -- TASK-708: KR1 heroes in KR1 only
  local skills = sorted_skills(hd.skills)
  local mode = stat_mode(hd)
  local parts = panel_parts(bp_idx, #skills, mode)
  if not parts then return end
  parts.mirror = hd._mirror == true
  local L = M._panel_layout(w, h, parts, su)

  local now = rawget(_G, "_mp_frame") or 0
  local elapsed = now - cin.start_frame
  local alpha = 1
  if elapsed < 40 then
    alpha = elapsed / 40
  elseif elapsed > HERO_FRAMES - 25 then
    alpha = (HERO_FRAMES - elapsed) / 25
  end
  alpha = math.max(0, math.min(1, alpha))

  -- The hero room's big portrait and name (KR1 only), sliding in from its edge.
  if L.big then
    local slide = math.min(1, elapsed / 35)
    G.origin()
    local off = parts.mirror and (w - L.big.x) or -(L.big.x + L.big.w)
    G.translate(math.floor((1 - slide) * off), 0)
    draw_frame_fit(G, string.format("heroroom_bigportraits_%04d", bp_idx), L.big, alpha)
    draw_frame_fit(G, string.format("heroroom_bigportraits_name_%04d", bp_idx), L.big_name,
      alpha)
  end

  -- The wood panel, sliding in from its own edge.
  local slide_r = math.min(1, elapsed / 30)
  local off_r = parts.mirror and -(L.panel.x + L.panel.w) or (w - L.panel.x)
  G.origin()
  G.translate(math.floor((1 - slide_r) * off_r), 0)
  draw_frame_box(G, PANEL_FRAME, L.panel, alpha)
  draw_text(G, get_hero_display_name(hd.hero_template), "h", L.fonts.header, L.header,
    "center", COLOR_HEADER, alpha)

  draw_text(G, hd.steam_name or ("Player " .. hd.pid), "body_bold", L.fonts.player, L.player,
    "left", color, alpha)
  -- W23C-01: the live hero's level (the HUD badge's), else the save's guess.
  local gg = package.loaded["all-desktop.game_gui"] or package.loaded["game_gui"]
  local live = util.find_hero_by_template(gg and gg.game and gg.game.store, hd.hero_template)
  local card_lv = intro_art.card_level(live, hd.hero_level)
  if card_lv then
    draw_text(G, "Lv " .. card_lv, "body_bold", L.fonts.level, L.level, "right",
      COLOR_TEXT, alpha)
  end

  local portrait = hud_portrait_frame(hd.hero_template)
  if portrait then draw_frame_fit(G, portrait, L.portrait, alpha) end
  local class_line = hero_class_line(hd.hero_template, hero_info)
  if class_line then
    draw_text(G, class_line, "body", L.fonts.desc, L.desc, "left", COLOR_TEXT, alpha)
  end

  if mode == "bars" then
    for i, row in ipairs(L.stats) do
      local val = hd.stats[STAT_KEYS[i]] or 0
      draw_text(G, STAT_LABELS[i], "infobar_stats", L.fonts.stat, row.label, "left",
        COLOR_TEXT, alpha)
      draw_bar(G, row.bar, val, STAT_MAX, alpha)
      draw_text(G, tostring(val) .. "/" .. STAT_MAX, "infobar_stats", L.fonts.stat, row.value,
        "left", COLOR_TEXT, alpha)
    end
  elseif mode == "values" then
    local values = hero_value_rows(hd) or {}
    for i, row in ipairs(L.stats) do
      if values[i] then
        draw_text(G, VALUE_LABELS[i], "infobar_stats", L.fonts.stat, row.label, "left",
          COLOR_TEXT, alpha)
        draw_text(G, values[i], "infobar_stats", L.fonts.stat, row.value, "left",
          COLOR_TEXT, alpha)
      end
    end
  end

  if L.skills_title then
    draw_text(G, "Special Abilities", "body_bold", L.fonts.skill_title, L.skills_title, "left",
      COLOR_TITLE, alpha)
    for i, row in ipairs(L.skills) do
      draw_text(G, skills[i].name, "body", L.fonts.skill, row.label, "left", COLOR_TEXT, alpha)
      draw_bar(G, row.bar, skills[i].level, SKILL_MAX, alpha)
    end
  end
  G.origin()
end

-- The intro takes the hero room atlas itself only when its level's load
-- did not (preload_hero_room_atlas); once per intro, not every frame.
local function load_hero_room_atlas(cin)
  if cin._hero_room_atlas_loaded then return end
  cin._hero_room_atlas_loaded = true  -- don't retry every frame
  local game_gui = package.loaded["all-desktop.game_gui"] or package.loaded["game_gui"]
  local store = game_gui and game_gui.game and game_gui.game.store
  if store and type(store.level) == "table" and M._hero_room_atlas_levels[store.level] then
    return
  end
  take_hero_room_atlas("intro")
end

-- The dim and, in the hero phase, the hero panel, for a w x h target.
local function draw_cinematic_contents(G, w, h)
  local cin = M._cin
  G.setColor(0, 0, 0, math.floor(cin.overlay_alpha * 0.55 * 255))
  G.rectangle("fill", 0, 0, w, h)
  if cin.phase == "hero" and cin.hero_idx >= 1 and cin.hero_idx <= #cin.heroes then
    draw_hero_panel(G, w, h)
  end
end

function M.draw_cinematic_overlay()
  local cin = M._cin
  if not cin.active and cin.phase ~= "done" then return end
  if cin.overlay_alpha <= 0 and not cin.active then return end

  load_hero_room_atlas(cin)

  local G = love.graphics
  local old_font = G.getFont()
  local ok, err = pcall(function()
    G.setCanvas()
    G.origin()
    G.setScissor()
    draw_cinematic_contents(G, G.getWidth(), G.getHeight())
  end)
  G.origin()
  if old_font then G.setFont(old_font) end
  G.setColor(255, 255, 255, 255)
  if not ok then
    M._panel_errors = (M._panel_errors or 0) + 1
    if M._panel_errors <= 3 then log.error("draw_cinematic_overlay: %s", tostring(err)) end
  end
end

-- Autotest (TASK-187): the hero panel drawn into a w x h canvas over `back`
-- (ImageData of the frame before the overlay, scaled to cover; optional), so
-- the layout can be checked at a size the window isn't. Returns ImageData,
-- or nil and a reason.
function M.render_panel_shot(w, h, back)
  local cin = M._cin
  if not (cin.active and cin.phase == "hero") then return nil, "no hero panel on screen" end
  local G = love.graphics
  local canvas = G.newCanvas(w, h)
  local old_font = G.getFont()
  G.setCanvas(canvas)
  local ok, err = pcall(function()
    G.origin()
    G.setScissor()
    G.clear(0, 0, 0, 255)
    if back then
      local img = G.newImage(back)
      local bw, bh = img:getDimensions()
      local cover = math.max(w / bw, h / bh)
      G.setColor(255, 255, 255, 255)
      G.draw(img, (w - bw * cover) / 2, (h - bh * cover) / 2, 0, cover, cover)
    end
    draw_cinematic_contents(G, w, h)
  end)
  G.setCanvas()
  G.origin()
  if old_font then G.setFont(old_font) end
  G.setColor(255, 255, 255, 255)
  if not ok then return nil, tostring(err) end
  return canvas:newImageData()
end

--------------------------------------------------------------------------------
-- Hero Diagnostic
--------------------------------------------------------------------------------

function M.check_hero_diagnostic()
  if not M._hero_diag_frame then return end
  local frame = rawget(_G, "_mp_frame") or 0
  if frame < M._hero_diag_frame then return end
  M._hero_diag_frame = nil

  pcall(function()
    local game_gui = package.loaded["all-desktop.game_gui"] or package.loaded["game_gui"]
    if not game_gui or not game_gui.game then return end
    local store = game_gui.game.store
    if not store or not store.entities then return end

    log.info("=== HERO DIAGNOSTIC ===")
    for id, entity in pairs(store.entities) do
      if entity.hero then
        log.info("Hero: %s pos=(%s,%s) level=%s hp=%s/%s",
          entity.template_name,
          tostring(entity.pos and entity.pos.x), tostring(entity.pos and entity.pos.y),
          tostring(entity.hero.level),
          tostring(entity.health and entity.health.hp),
          tostring(entity.health and entity.health.hp_max))
      end
    end
    log.info("=== END DIAGNOSTIC ===")
  end)
end

--------------------------------------------------------------------------------
-- Reset
--------------------------------------------------------------------------------

function M.reset_hero_spawning()
  M._heroes_spawned = false
  M._noti_saved_id = nil
  M._noti_user_closed = false
  M._noti_force_dismissing = false
  M._cin = {
    active = false, phase = "idle", start_frame = 0,
    hero_idx = 0, hero_spawned = false, heroes = {}, overlay_alpha = 0,
    hero_wait = 0, hero_wait_frame = 0, hero_arrived = false, hero_holding = false,
    cam_x = 0, cam_y = 0, cam_zoom = 1, cam_leg = nil, cam_view = nil,
    cam_orig_scale = nil, cam_orig_origin_x = nil, cam_orig_origin_y = nil,
  }
  M._play_lock = new_play_lock()
  log.info("Hero spawning reset (play locked until all heroes are in)")
end

return M
