-- mod/init.lua — Rally initialization
--
-- Usage: Place mod/ folder in KR install directory, then:
--   require("mod.init"):start()
--
-- Or in KR's main.lua after load_director():
--   local mp = require("mod.init")
--   mp:start()
--
-- Keyboard shortcuts (after starting):
--   M   - Open Steam multiplayer lobby
--   F4  - Unlock all levels (for testing)
--   F5  - Toggle multiplayer overlay
--   F6  - Save command log
--   F7  - Send test ping
--   F11 - Call wave (synced)
--   F12 - Toggle pause (synced)
--   R   - Signal ready to start (synced)
--
-- Steam P2P Multiplayer:
--   - Host a game and friends can join via Steam overlay (Shift+Tab > Join Game)
--   - Or share your Steam ID for manual connection
--   - No external relay server needed!

local M = {}

M.version = "dev"   -- set from mod/version.lua below (TASK-258), after the loader guard
M.name = "Rally"   -- the owner's pick (TASK-203); the project is Project Rally

-- Logger (loaded early, before sub-modules)
local log
local log_real = false   -- false while log is unset or the no-op stand-in

--------------------------------------------------------------------------------
-- Loader guard (TASK-259). The game sets its identity without the append flag
-- (tools/game_src/main.lua:272), so a file in its save folder can come before
-- the exe's own. Every mod.* module must resolve, by
-- love.filesystem.getRealDirectory (as all/main_utils.lua:413 uses it), to
-- the same place main.lua does: the exe. Anything else is refused, with one
-- info line naming the mod path (never the folder: info lines go to the peer).
-- A mod/x.dll anywhere (love's C loader skips the exe, so any is foreign), a
-- name the plain Lua or C search paths (the game folder) would find, and a
-- name found nowhere (fail closed, S259-1) are refused too. This guard sits
-- ahead of love's loader; it loads nothing itself.
--------------------------------------------------------------------------------

M._loader_refused = {}      -- mod path -> true once refused (one line each)
M.LOADER_NOTE_FILE = "_mp_mod_loaded.txt"   -- the boot stub's local marker file

-- An info line, or while the real logger isn't loaded (a refused mod/logger.lua
-- is the first guarded require, and the no-op stand-in that replaces it would
-- drop every later line), a line appended to the local marker file, which is
-- never sent to the peer.
local function loader_note(fmt, ...)
  local text = string.format(fmt, ...)
  if log_real then
    pcall(log.info, "%s", text)
    return
  end
  pcall(function()
    local f = io.open(M.LOADER_NOTE_FILE, "a")
    if f then
      f:write("\n" .. text)
      f:close()
    end
  end)
end

local function refuse_module(path, where)
  if not M._loader_refused[path] then
    M._loader_refused[path] = true
    loader_note("Loader guard: refused %s (it resolves to %s, not the exe)", path, where)
  end
  return function() error("loader guard: refused " .. path .. " (not from the exe)", 0) end
end

local function make_loader_guard(fs)
  local ref = nil
  local off_logged = false
  return function(name)
    if type(name) ~= "string" or name:sub(1, 4) ~= "mod." then return nil end
    if not ref then
      local ok, dir = pcall(fs.getRealDirectory, "main.lua")
      ref = ok and dir or nil
      if not ref then
        if not off_logged then
          off_logged = true
          loader_note("Loader guard off: main.lua has no real directory")
        end
        return nil
      end
    end
    local base = name:gsub("%.", "/")
    local repl = base:gsub("%%", "%%%%")   -- base as a gsub replacement
    local ok_rp, req_path = pcall(fs.getRequirePath)
    if not ok_rp or type(req_path) ~= "string" then req_path = "?.lua;?/init.lua" end
    local save_ok, save = pcall(fs.getSaveDirectory)
    local function where(dir)
      return (save_ok and dir == save) and "the save folder" or "a folder outside the exe"
    end
    for template in req_path:gmatch("[^;]+") do
      local path = template:gsub("%?", repl)
      local ok, dir = pcall(fs.getRealDirectory, path)
      if ok and dir then
        if dir == ref then return nil end   -- the exe's file: love's loader takes it
        return refuse_module(path, where(dir))
      end
    end
    local ok_d, dll_dir = pcall(fs.getRealDirectory, base .. ".dll")
    if ok_d and dll_dir then return refuse_module(base .. ".dll", where(dll_dir)) end
    if type(package.searchpath) == "function" then
      for _, search in ipairs({ package.path, package.cpath }) do
        local found = type(search) == "string" and package.searchpath(name, search)
        if found then return refuse_module(base, "a file on the Lua search path") end
      end
    end
    -- Not in the exe at all (S259-1): fail closed, so no later loader looks
    -- elsewhere. A normal run has such names (optional modules), so no line.
    return function() error("loader guard: " .. name .. " is not in the exe", 0) end
  end
end

-- Insert the guard ahead of love's own loader (package.loaders[2]); preload
-- stays first. Without love.filesystem (stub tests) nothing is installed.
local function install_loader_guard()
  local fs = love and love.filesystem
  if type(fs) ~= "table" or type(fs.getRealDirectory) ~= "function" then return false end
  if type(package.loaders) ~= "table" then return false end
  table.insert(package.loaders, 2, make_loader_guard(fs))
  return true
end
M._loader_guard_installed = install_loader_guard()

pcall(function() log = require("mod.logger").get("INIT") end)
log_real = log ~= nil
if not log then
  log = { info = function() end, error = function() end, debug = function() end }
end

-- A lobby id for a log line: its last 4 digits (TASK-309, util.short_sid).
local function short_sid(v)
  local ok, s = pcall(function() return require("mod.util").short_sid(v) end)
  return ok and s or "?"
end

-- The build's v from the installer-written mod/version.lua (TASK-258), checked by
-- version_check.pick; "dev" without one. Not version_check.fields(): that caches
-- once per process, and at boot neither the save folder (its shadow scan; the
-- game sets its identity in love.load) nor the autotest's test overrides are set.
local function pinned_version()
  local v = "dev"
  pcall(function()
    local vc = require("mod.net.version_check")
    local ok, pinned = pcall(require, "mod.version")
    v = (ok and vc.pick(pinned).v) or vc.DEV or v
  end)
  return v
end
M.version = pinned_version()

-- Module references
M.main_hook = nil
M.commands = nil
M.protocol = nil
M.transport = nil   -- Steam P2P transport layer
M.lockstep = nil
M.lobby = nil
M.map_button = nil
M.autotest = nil    -- mod.autotest.runner when autotest is active

-- State
M.initialized = false
M.running = false
M.hooks_installed = false

-- Network config (Steam P2P is the transport layer)
M.default_lobby = nil

--------------------------------------------------------------------------------
-- Initialization
--------------------------------------------------------------------------------

function M:init()
  if self.initialized then
    return true
  end

  log.info("Initializing %s v%s...", self.name, self.version)

  -- Load sub-modules
  local ok, err = pcall(function()
    self.main_hook = require("mod.main_hook")
    self.commands = require("mod.coop.commands")
    self.protocol = require("mod.net.protocol")
    self.lockstep = require("mod.net.lockstep")
    self.lobby = require("mod.ui.lobby")
    self.map_button = require("mod.ui.map_button")

    -- Transport layer (Steam P2P)
    self.transport = require("mod.net.transport")
  end)

  if not ok then
    log.error("Failed to load modules: %s", tostring(err))
    return false
  end

  -- Connect modules
  self.commands.local_player_id = 1  -- Default to player 1

  self.initialized = true
  log.info("Modules loaded successfully")
  return true
end

--------------------------------------------------------------------------------
-- Start/Stop
--------------------------------------------------------------------------------

function M:start()
  self:setup_diagnostics()

  if not self.initialized then
    if not self:init() then
      return false
    end
  end

  if self.running then
    log.info("Already running")
    return true
  end

  self:start_ruleset()
  self:start_addons()
  self:start_xgame()
  self:start_hop()
  self:start_invite()
  self:start_cursor_lock()

  log.info("Multiplayer mod ready")
  log.info("Press M to open multiplayer lobby")

  -- Don't install hooks yet - love.update/love.draw aren't defined yet
  -- Hooks will be installed on first connect attempt
  self.running = true

  -- Check for auto-join from Steam "Join Game" (command line args)
  self:check_auto_join()

  return true
end

-- Crash capture (always) and autotest (only with --mp-autotest or
-- _mp_autotest.json). Runs before anything else logs so the per-role log
-- file is used from the first line.
function M:setup_diagnostics()
  if self._diagnostics_ready then return end
  self._diagnostics_ready = true

  local config = nil
  local cfg = nil
  local cfg_ok = pcall(function()
    config = require("mod.autotest.config")
    cfg = config.load()
  end)

  local role = cfg and cfg.role
  -- TASK-323 (S323-1): a config that can't be read may hide an autotest
  -- launch, so it keeps the settings dialog too (below).
  local requested = cfg ~= nil or not cfg_ok
  self._autotest_requested = requested  -- W24C-02: cursor lock stays off
  if cfg and not (role == "host" or role == "client" or role == "solo") then
    log.error("Autotest disabled: %s", tostring(cfg.error))
    cfg = nil
    -- An autotest launch with a bad role (rig.py passes --game-arg after its
    -- own --mp-autotest, and the last one wins) has no save redirect:
    -- quit before anyone can press Play (T58-7).
    pcall(function() love.event.quit() end)
  end

  if cfg then
    -- TASK-394a: --mp-log-tag's "_<tag>" goes after the role in the names.
    pcall(function()
      require("mod.logger").set_role(cfg.role .. (cfg.file_tag or ""), cfg.game_dir)
    end)
  end

  local crash = nil
  local ok, err = pcall(function()
    crash = require("mod.autotest.crash")
    crash.install({
      role = cfg and cfg.role or nil,
      autotest = cfg ~= nil,
      game_dir = (cfg and cfg.game_dir) or (config and config.game_dir()) or "",
      file_tag = cfg and cfg.file_tag or nil,
      version = self.version,
    })
  end)
  if not ok then
    log.error("Crash capture not installed: %s", tostring(err))
  end

  local names_set = false
  if cfg then
    local started, start_err = pcall(function()
      local runner = require("mod.autotest.runner")
      if crash then crash.on_crash = runner.on_crash end
      -- TASK-323: before love.load, where director:init writes global.lua.
      if type(runner.set_save_names) == "function" then
        names_set = runner.set_save_names(cfg) == true
      end
      runner.start(cfg)
      self.autotest = runner
    end)
    if not started then
      log.error("Autotest start failed: %s", tostring(start_err))
      -- No runner, no redirect: quit, as for a bad role above (T58-7).
      pcall(function() love.event.quit() end)
    end
  end
  -- TASK-323: an autotest launch whose save names are not set by now keeps
  -- the settings dialog (the stub's wrap reads this flag), so director:init
  -- waits for the first-frame redirect or the quit above.
  if requested and not names_set then
    pcall(function() require("main_utils")._mp_keep_settings_dialog = true end)
  end
end

-- Players' addons (TASK-259 step 2, mod/coop/addons.lua): wraps
-- love.filesystem.mount and love.load, so it has to run before love.load. An
-- autotest run loads addons only from its --mp-addons-root folder.
-- TASK-710: the local ruleset, once, in every game (start_xgame's
-- fuse.configure runs in KR1 only): an autotest cfg.ruleset counts here.
-- classic_rules.boot never throws; a second boot does nothing.
function M:start_ruleset()
  local ok, err = pcall(function()
    local cfg = self.autotest and self.autotest.cfg or nil
    require("mod.coop.classic_rules").boot(cfg)
  end)
  if not ok then log.error("Ruleset not read: %s", tostring(err)) end
end

-- TASK-710 G9: true when the session is Classic Co-op. W15k-18 S18K-4: true
-- too when the ruleset can't be read (fails closed: a Rules addon runs only
-- in a session fuse says is okr). Asks fuse.is_classic itself, as
-- classic_rules.active reads an error as okr. Never throws.
local function classic_on()
  local ok, fuse = pcall(require, "mod.coop.fuse")
  if not ok or type(fuse) ~= "table" or type(fuse.is_classic) ~= "function" then return true end
  local aok, on = pcall(fuse.is_classic)
  return not (aok and on == false)
end

-- TASK-710 G9: in Classic Co-op every Rules addon scan finds is refused, so
-- mount_all mounts, runs and lists none (its a field stays ""). Look addons
-- are kept. The original stays on the addons module, wrapped once.
-- W15k-18 S18K-4: the ruleset can turn Classic after the scan (a joiner
-- adopts the host's). Then run_all runs no addon.lua, and call_all first
-- turns every Rules addon's callbacks off for the session. Kinds and the a
-- field stay as they are: an addon that ran is still named in a, so the
-- handshake's a compare (version_check.check) still refuses it.
local function gate_rules_addons(addons)
  if type(addons) ~= "table" or type(addons.scan) ~= "function" then return end
  if addons._mp_original_scan then return end
  if type(addons.run_all) == "function" and not addons._mp_original_run_all then
    addons._mp_original_run_all = addons.run_all
    addons.run_all = function(...)
      if classic_on() then
        addons.ran = true
        log.info("ADDON Classic Co-op: no Rules addon runs")
        return
      end
      return addons._mp_original_run_all(...)
    end
  end
  if type(addons.call_all) == "function" and not addons._mp_original_call_all then
    addons._mp_original_call_all = addons.call_all
    addons.call_all = function(...)
      local live = false
      for _, a in ipairs(type(addons.list) == "table" and addons.list or {}) do
        if type(a) == "table" and a.kind == "rules" and a.callbacks and not a.callbacks_off then
          live = true
          break
        end
      end
      if live and classic_on() then
        for _, a in ipairs(addons.list) do
          if type(a) == "table" and a.kind == "rules" and a.callbacks then
            a.callbacks_off = true
          end
        end
        log.info("ADDON Classic Co-op: Rules addon callbacks off for the session")
      end
      return addons._mp_original_call_all(...)
    end
  end
  addons._mp_original_scan = addons.scan
  addons.scan = function(...)
    local list, found, bad = addons._mp_original_scan(...)
    if type(list) == "table" and classic_on() then
      for _, a in ipairs(list) do
        if type(a) == "table" and a.kind == "rules" then
          a.kind, a.why = "refused", "Classic Co-op runs no Rules addons"
        end
      end
    end
    return list, found, bad
  end
end

function M:start_addons()
  if self._addons_started then return end
  self._addons_started = true
  local ok, err = pcall(function()
    local cfg = self.autotest and self.autotest.cfg or nil
    local addons = require("mod.coop.addons")
    gate_rules_addons(addons)
    addons.install({
      autotest = self.autotest ~= nil,
      root = type(cfg) == "table" and cfg.addons_root or nil,
    })
  end)
  if not ok then log.error("Addons not started: %s", tostring(err)) end
end

-- The loader's engine is up once director:init has set director.params
-- (all/director.lua:80, after S:init at :55). The boot stub skips the
-- settings dialog (TASK-323), so love.load ends with it set
-- (tools/game_src/main.lua:363-367). A boot that shows the dialog
-- (text-patch mode) runs director:init only from its Play (:242-252).
local function director_ready()
  local d = package.loaded["director"]
  return type(d) == "table" and type(d.params) == "table"
end

local XGAME_HOME = "kr2"   -- the campaign xgame_loader brings in (its M.GAME)
local XGAME_ORIGINS = "kr3"  -- Origins in fuse.lua's set (TASK-430)

-- Cross-game content, KR1 only (TASK-290/291c, mod/content/): the only place
-- that loads mod/content/xgame_loader.lua; KRF and KRO never load it.
--   now (before love.load): require the loader. Until install() runs,
--     version_check.fields() gives x = not-ready and caches nothing
--     (S291b-1), so a hello sent before then is refused as "bad".
--   when the game's love.load returns (the wrap below, outside the addons'
--     one): Frontiers mounts read-only at krf/.
--   install(): once, in its own pcall, mounted or not (S291b-2: a loader
--     loaded but never installed refuses every join), on the first of these
--     where director_ready(): the end of love.load (-level / -screen), else
--     before or after the game's love.update of a frame (one wrap, kept on
--     love; Play may run director:init from an event or from the update).
--     That is the frame Play is pressed or the next, before that frame's
--     present: Steam services and so the lobby's auto-join start only in
--     director:init, and the lobby key needs the co-op slot screen.
-- Without a love.load to wrap the loader is never loaded: x stays "".
-- TASK-396 (fuse.md 5b C1): only in a One Kingdom whose set holds
-- Frontiers (mod/coop/fuse.lua); a vanilla session never loads the loader,
-- so no crossbow, no buff list additions, no ported heroes and x = "".
-- TASK-616: or whose set holds Origins (no krf mount then; the loader
-- carries the KR1 and Origins towers into each other's levels).
-- TASK-385: without --mp-fuse the launcher's request (mod/coop/fuse_boot.lua)
-- may start a One Kingdom. It is read when love.load sets the save folder,
-- so that session requires the loader there and mounts on the first frame
-- (start_fuse_request); a start without a valid request stays as above
-- (its "Frontiers content off" line is logged at start, as before).

-- Fixed texts: a require error lists the search path (the game folder).
local function require_loader()
  local ok, loader = pcall(require, "mod.content.xgame_loader")
  if ok and type(loader) == "table" then return loader end
  log.error("Frontiers content not started (xgame_loader failed to load)")
  return nil
end

-- After love.load: the Frontiers mount, then the loader's install once
-- director_ready(): at once, else before or after the game's love.update of
-- a later frame (one wrap, kept on love). boot (TASK-385, or nil): its
-- stage_mounts after the mount, its finish(loader) after the install.
-- origins (TASK-430, only without boot): an --mp-fuse set with Origins
-- mounts it here, where stage_mounts would (the Frontiers map's edge reads it).
-- krf (TASK-616): the set holds Frontiers. Without it krf/ is never mounted
-- (a Frontiers exe on disk but not in the session stays out); the loader
-- still installs for the other games' towers.
local function mount_and_install(loader, boot, origins, krf)
  local installed = false
  local function install_once()
    if installed then return end
    installed = true
    if loader and not pcall(loader.install) then log.error("Frontiers loader install failed") end
    -- TASK-360b: the ported heroes' sets go to the installed loader, once
    -- (a set that can't load is left out with its own line).
    if loader and not pcall(function() require("mod.content.xgame_heroes").install() end) then
      log.error("Ported heroes not added (xgame_heroes failed)")
    end
    if boot then boot.finish(loader) end
  end
  if krf then
    local mounted = pcall(function() require("mod.content.xgame").mount() end)
    if not mounted then log.error("Frontiers mount not started (xgame failed to load)") end
  end
  if boot then
    boot.stage_mounts()
  elseif origins and not pcall(function() require("mod.content.xgame").mount_origins() end) then
    log.error("Origins mount not started (xgame failed to load)")
  end
  if not loader or director_ready() or type(love.update) ~= "function" then
    return install_once()
  end
  if love._mp_xgame_original_update then return install_once() end
  love._mp_xgame_original_update = love.update
  love.update = function(...)
    if not installed and director_ready() then install_once() end
    love._mp_xgame_original_update(...)
    if not installed and director_ready() then install_once() end
  end
end

-- TASK-385: called by fuse_boot inside love.load, right after a valid
-- request set the session. With Frontiers the loader is required now; the
-- first frame (one wrap, kept on love) mounts and installs as above.
-- TASK-616: with Origins and no Frontiers too (the towers of KR1 and Origins
-- go into each other's levels), with no krf mount. A set with neither runs
-- the stages there with no loader.
local function start_fuse_request(boot, fuse)
  if type(love) ~= "table" or type(love.update) ~= "function" then
    error("no love.update to wrap")
  end
  if love._mp_fuse_original_update then return end
  local with_krf = fuse.campaign_joined(XGAME_HOME)
  local with_towers = with_krf or fuse.campaign_joined(XGAME_ORIGINS)
  local loader = with_towers and require_loader() or nil
  local done = false
  love._mp_fuse_original_update = love.update
  love.update = function(...)
    if not done then
      done = true
      if with_towers then
        mount_and_install(loader, boot, nil, with_krf)
      else
        boot.stage_mounts()
        boot.finish(nil)
      end
    end
    return love._mp_fuse_original_update(...)
  end
end

function M:start_xgame()
  if rawget(_G, "KR_GAME") ~= "kr1" then return end
  local fused, fuse = pcall(require, "mod.coop.fuse")
  if not fused or type(fuse) ~= "table" then
    log.error("Frontiers content not started (fuse failed to load)")
    return
  end
  fuse.configure(self.autotest and self.autotest.cfg or nil)
  if not fuse.is_one_kingdom() then
    local ok_b, boot = pcall(require, "mod.coop.fuse_boot")
    if not (ok_b and type(boot) == "table") then
      log.error("One Kingdom request not read (fuse_boot failed to load)")
    else
      boot.mount_stub = self.autotest and self.autotest.cfg and self.autotest.cfg.mount_stub or nil
      boot.install(function() start_fuse_request(boot, fuse) end)
    end
  end
  -- TASK-616: a set with Origins and no Frontiers starts the loader too,
  -- for the towers of KR1 and Origins (Frontiers content itself stays off).
  local with_krf = fuse.campaign_joined(XGAME_HOME)
  if not with_krf then
    log.info("Frontiers content off (not a One Kingdom session with Frontiers)")
    if not fuse.campaign_joined(XGAME_ORIGINS) then return end
  end
  if type(love) ~= "table" or type(love.load) ~= "function" then
    log.error("Frontiers content not started (no love.load to wrap)")
    return
  end
  local loader = require_loader()
  if love._mp_xgame_original_load then return end
  love._mp_xgame_original_load = love.load
  love.load = function(...)
    love._mp_xgame_original_load(...)
    mount_and_install(loader, nil, fuse.campaign_joined(XGAME_ORIGINS), with_krf)
  end
end

-- Cross-game hop (TASK-288, mod/coop/hop.lua): wraps
-- love.filesystem.setIdentity, so it has to run before love.load; the
-- tickets of the other games are read as soon as this game's save folder
-- is set.
function M:start_hop()
  -- A fixed text: a require error lists the search path (the game folder).
  local ok = pcall(function() require("mod.coop.hop").install() end)
  if not ok then log.error("Hop not started (hop failed to load)") end
end

-- W24C-02 "Lock cursor to window" (mod/coop/cursor_lock.lua): wraps
-- love.filesystem.setIdentity like the hop, so it runs before love.load.
-- Any autotest launch (a runner or a requested config) keeps it off.
function M:start_cursor_lock()
  local ok = pcall(function()
    require("mod.coop.cursor_lock").boot({
      autotest = self.autotest ~= nil or self._autotest_requested == true,
    })
  end)
  if not ok then log.error("Cursor lock not started (cursor_lock failed to load)") end
end

-- The launcher's invite ticket (TASK-319 step 3, mod/coop/invite.lua): wraps
-- love.filesystem.setIdentity like the hop, so it also runs before love.load.
-- An autotest run only logs the ticket (its runner drives slots and lobby).
-- Its frame hook also runs mod/coop/presence.lua: rich presence published
-- once Steam is up, and the level set on entry and cleared on exit.
function M:start_invite()
  local ok = pcall(function()
    require("mod.coop.invite").install({ autotest = self.autotest ~= nil })
  end)
  if not ok then log.error("Invite ticket not started (invite failed to load)") end
end

-- Check command line for +connect_lobby from Steam "Join Game"
function M:check_auto_join()
  pcall(function()
    local steam_lobby = require("mod.net.steam_lobby")
    local lobby_id = steam_lobby.get_connect_lobby_from_args()
    if lobby_id then
      log.info("Auto-joining lobby from Steam: %s", short_sid(lobby_id))
      -- Store for later as backup
      self._auto_join_lobby = lobby_id

      -- Also initialize lobby UI and trigger join immediately
      if self.lobby then
        self.lobby.init()  -- Initialize lobby module
        -- Trigger auto-join via lobby UI
        if self.lobby.state == "HIDDEN" then
          self.lobby.state = "JOINING"
          self.lobby.input_lobby_id = lobby_id
          -- Delay submit_join slightly to ensure everything is loaded
          self._pending_auto_join = lobby_id
        end
      end
    end
  end)
end

-- Called from main_hook update to complete pending auto-join
function M:process_pending_auto_join()
  if self._pending_auto_join and self.lobby then
    local lobby_id = self._pending_auto_join
    self._pending_auto_join = nil
    log.info("Executing pending auto-join: %s", short_sid(lobby_id))
    pcall(function()
      self.lobby.input_lobby_id = lobby_id
      self.lobby.submit_join()
    end)
  end
end

function M:ensure_hooks_installed()
  if self.hooks_installed then
    return true
  end

  log.info("Installing hooks...")

  -- Install main hook (now love.update/love.draw should exist)
  if not self.main_hook.install() then
    log.error("Failed to install main hook")
    return false
  end

  -- Install command hooks
  self.commands:install_hooks(self.main_hook)

  self.hooks_installed = true
  log.info("Hooks installed successfully")
  return true
end

function M:stop()
  if not self.running then
    log.info("Not running")
    return true
  end

  log.info("Stopping multiplayer...")

  -- Disable multiplayer mode
  if self.main_hook then
    self.main_hook.disable()
    self.main_hook.uninstall()
  end

  -- Remove command hooks
  if self.commands then
    self.commands:remove_hooks()
  end

  self.running = false
  log.info("Multiplayer stopped")
  return true
end

--------------------------------------------------------------------------------
-- Configuration
--------------------------------------------------------------------------------

function M:set_player_id(player_id)
  if player_id ~= 1 and player_id ~= 2 then
    log.error("Player ID must be 1 or 2")
    return false
  end

  self.commands.local_player_id = player_id
  if self.main_hook then
    self.main_hook.local_player_id = player_id
  end

  log.info("Set local player ID to %d", player_id)
  return true
end

--------------------------------------------------------------------------------
-- Debug Commands
--------------------------------------------------------------------------------

-- Unlock all 26 levels with 3 stars each (for testing)
function M:unlock_all_levels()
  log.info("Unlocking all levels...")

  local ok, err = pcall(function()
    local storage = require("storage")
    local GS = require("game_settings")

    -- Load current save slot
    local user_data = storage:load_slot()
    if not user_data then
      log.error("Could not load save slot")
      return
    end

    -- Ensure levels table exists
    user_data.levels = user_data.levels or {}

    -- Unlock all 26 levels with 3 stars
    local last_level = GS.last_level or 26
    for i = 1, last_level do
      user_data.levels[i] = user_data.levels[i] or {}
      user_data.levels[i].stars = 3  -- 3 stars
      user_data.levels[i][2] = 2     -- Heroic mode complete
      user_data.levels[i][3] = 2     -- Iron mode complete
    end

    -- Give some gems and upgrades too
    user_data.gems = user_data.gems or 0
    user_data.gems = user_data.gems + 1000

    -- Max out upgrades
    user_data.upgrades = user_data.upgrades or {}
    user_data.upgrades.reinforcements = 3
    user_data.upgrades.archers = 3
    user_data.upgrades.engineers = 3
    user_data.upgrades.rain = 3
    user_data.upgrades.barracks = 3
    user_data.upgrades.mages = 3

    -- Save
    storage:save_slot(user_data, nil, true)

    log.info("All levels unlocked! Restart the game or go to map screen.")
  end)

  if not ok then
    log.error("Error unlocking levels: %s", tostring(err))
  end
end

function M:save_log(filename)
  if self.main_hook then
    self.main_hook.save_command_log(filename)
  else
    log.info("Not initialized")
  end
end

function M:test_json()
  -- Test JSON encoding/decoding
  local test_data = {
    action = "tick_cmds",
    net_tick = 42,
    state_hash = 12345,
    cmds = {
      {type = 1, holder_id = "5", tower_type = "tower_archer_1"},
      {type = 7},  -- call_wave
    }
  }

  log.info("Testing JSON...")
  local encoded = self.protocol.encode(test_data)
  log.debug("Encoded: %s", encoded)

  local decoded, err = self.protocol.decode(encoded)
  if decoded then
    log.info("Decoded successfully")
    log.debug("Action: %s", tostring(decoded.action))
    log.debug("Net Tick: %s", tostring(decoded.net_tick))
    log.debug("Commands: %s", tostring(#decoded.cmds))
  else
    log.error("Decode ERROR: %s", tostring(err))
  end
end

--------------------------------------------------------------------------------
-- Network Functions
--------------------------------------------------------------------------------

function M:connect(player_id, host, port, lobby_id)
  if not self.initialized then
    log.info("Not initialized")
    return false
  end

  -- Install hooks now (love.update/love.draw should exist by now)
  if not self:ensure_hooks_installed() then
    return false
  end

  player_id = player_id or 1
  host = host or "127.0.0.1"
  port = port or 7878
  lobby_id = lobby_id or self.default_lobby or ("kr_" .. os.time())

  log.info("Connecting as Player %d to %s:%d (lobby: %s)",
        player_id, host, port, short_sid(lobby_id))

  self:set_player_id(player_id)
  self.main_hook.connect(host, port, lobby_id, player_id)

  return true
end

function M:disconnect()
  if not self.initialized then
    log.info("Not initialized")
    return false
  end

  log.info("Disconnecting...")
  self.main_hook.disconnect_network()

  return true
end

function M:set_lobby(lobby_id)
  self.default_lobby = lobby_id
  log.info("Default lobby set to: %s", short_sid(lobby_id or "(auto)"))
end

--------------------------------------------------------------------------------
-- Keyboard shortcuts (to be hooked into love.keypressed)
--------------------------------------------------------------------------------

function M:handle_key(key)
  -- Pass to lobby first (handles its own input when visible)
  if self.lobby and self.lobby.handle_key(key) then
    return true
  end

  if key == "m" then
    -- Toggle multiplayer lobby UI (only on the co-op save, slot 9)
    local on_coop_slot = false
    pcall(function()
      local save_sync = require("mod.coop.save_sync")
      on_coop_slot = save_sync.is_on_coop_slot()
    end)
    if on_coop_slot then
      if self.lobby then
        self.lobby.toggle()
      end
    else
      rawset(_G, "_mp_last_ping", "Use the CO-OP save for online play")
      rawset(_G, "_mp_last_ping_frame", rawget(_G, "_mp_frame") or 0)
    end
    return true
  -- W33C-02: the old dev F3-F12 keys (demo, unlock, overlay, log, ping,
  -- connect, disconnect, wave, pause) are gone; F12 is Steam's screenshot.
  elseif key == "r" then
    -- Signal ready to start (both players must press to begin)
    if self.lockstep and self.lockstep.lobby_ready then
      self.lockstep.send_ready_to_start()
      log.info("Signaled ready to start!")
    end
    return true
  end
  return false
end

function M:handle_textinput(text)
  -- Pass to lobby for Steam ID input
  if self.lobby and self.lobby.handle_textinput then
    return self.lobby.handle_textinput(text)
  end
  return false
end

function M:handle_click(x, y, button)
  -- Pass to lobby for button clicks
  if self.lobby and self.lobby.handle_click then
    return self.lobby.handle_click(x, y, button)
  end
  return false
end

--------------------------------------------------------------------------------
-- Status Display
--------------------------------------------------------------------------------

function M:status()
  log.info("=== Status ===")
  log.info("  Version: %s", self.version)
  log.info("  Initialized: %s", tostring(self.initialized))
  log.info("  Running: %s", tostring(self.running))

  if self.main_hook then
    local state = self.main_hook.get_state_summary()
    log.info("  In Game: %s", tostring(state.in_game))
    log.info("  Net Tick: %d", state.net_tick)
    log.info("  Game Tick: %d", state.game_tick)
    log.info("  State Hash: %d", state.state_hash)
    log.info("  Local Commands: %d", state.local_commands)
    log.info("  Gold: %d", state.gold)
    log.info("  Lives: %d", state.lives)

    -- Network status
    if state.lockstep then
      local ls = state.lockstep
      log.info("  --- Network ---")
      log.info("  Connected: %s", tostring(ls.connected))
      log.info("  Lobby Ready: %s", tostring(ls.lobby_ready))
      log.info("  Local Player: %d", ls.local_player_id or 0)
      log.info("  Lobby ID: %s", short_sid(ls.lobby_id or "(none)"))
      log.info("  Current Net Tick: %d", ls.current_net_tick or 0)
      log.info("  Game Paused: %s", tostring(ls.game_paused))
      log.info("  Desync Count: %d", ls.desync_count or 0)

      if ls.network_stats then
        log.info("  Packets TX/RX: %d/%d",
              ls.network_stats.packets_sent or 0,
              ls.network_stats.packets_received or 0)
      end
    end
  end
end

return M
