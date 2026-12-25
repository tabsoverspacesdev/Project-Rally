-- coop/thunder.lua — Origins' Thunderbolt as power 1 in KR1 and Frontiers
-- co-op (TASK-429b; design docs/design/cross-game-heroes.md T1-T4 rev 2.1,
-- map docs/research/thunderbolt-column.md).
--
-- What lives here:
--   store     this player's thunder column level (0..5) and power 1 pick
--             ("rain" or "thunder") in mp_thunder.txt in this game's own
--             save folder. Never a key in a save slot: a vanilla screen
--             opening a slot that holds upgrades.thunder throws
--             (all-desktop/screen_map.lua:3517, map section 2).
--   earned    T1: Origins' stage 15 won in the Origins co-op save (slot 9,
--             levels or coop_won). The Origins game writes mp_thunder_earned
--             .txt into its OWN save folder; KR1 and Frontiers read it from
--             there (read only) or from their own folder (a One Kingdom's
--             Origins leg runs in the KR1 process).
--   lobby     each player's {level, earned} (429c carries it with
--             hero_select); the host's lobby_level() = the best level among
--             players who earned it (T4.3); set_session_level() fixes it for
--             the stage at start_battle, on every side.
--   pick      TASK-705: the host's pick is power 1 for the whole lobby
--             (lobby_pick; a client gets it with set_lobby_pick).
--   perks     after UP:patch_templates, Origins' own five steps
--             (kr3/upgrades.lua:533-571) on power_thunder_control, with the
--             cooldown rule of T3/T4.1: the host game's power 1 cooldown,
--             10 s less from level 2.
--   mount     mount_wanted(): anyone in the lobby earned it; ensure_content()
--             asks 429a's xgame.want_thunder and xgame_thunder.install
--             (the earned player's map screen, and every thunder stage).
-- Origins itself keeps its own column and power 1: nothing here runs there
-- but the earned marker.
local M = {}

local log = require("mod.logger").get("THUNDER")
local profile = require("mod.coop.game_profile")

-- The running game ("kr1", "kr2", "kr3"), or nil when the profile can't say
-- (callers sit in the power button hook and the patch wrapper).
local function game()
  local ok, g = pcall(profile.game)
  return ok and g or nil
end

-- TASK-710 G1/G2: Classic Co-op keeps each game's own power 1: no thunder,
-- no Origins mount, no upgrades column (ensure_content), read live.
local function classic()
  local ok, on = pcall(function() return require("mod.coop.classic_rules").active() end)
  return ok and on == true
end

M.CLASS = "thunder"
M.LEVEL_MAX = 5
-- kr3/upgrades.lua:171-201 (2026 decompile): ids, prices, icons, levels 1..5.
M.IDS = { "thunder_level_1", "thunder_level_2", "thunder_level_3", "thunder_level_4",
  "thunder_level_5" }
M.PRICES = { 2, 2, 3, 3, 3 }
M.ICONS = { 21, 22, 23, 24, 25 }
M.CONTROL = "power_thunder_control"     -- kr3/game_templates.lua:18707
M.SLOW_MOD = "mod_power_thunder_slow"   -- kr3/game_templates.lua:18775
M.FIREBALL_CONTROL = "power_fireball_control"   -- KR1's power 1 (kr1 :615)
M.COOLDOWN_CUT_S = 10                   -- T4.1: level 2 takes 10 s off
M.COLUMN_GAMES = { kr1 = true, kr2 = true }
M.ORIGINS = "kr3"
M.ORIGINS_FOLDER = "kingdom_rush_origins"   -- version.identity (hop.lua GAMES)
M.ORIGINS_LAST_LEVEL = 15                   -- T1: GS.main_campaign_levels (kr3 :21)
M.COOP_SLOT_IDX = 9                         -- save_sync.COOP_SLOT_IDX
M.STORE_FILE = "mp_thunder.txt"
M.EARNED_FILE = "mp_thunder_earned.txt"
M.EARNED_TEXT = "thunder earned\n"
M.MAX_FILE_BYTES = 64
M.PICK_RAIN, M.PICK_THUNDER = "rain", "thunder"

M._store = nil          -- {level, pick} once read
M._earned = nil         -- true once seen; false re-read at the next refresh
M._peers = {}           -- [pid] = {level, earned} from the lobby (429c)
M._session_level = nil  -- nil (no thunder this stage) or 0..5
M._applied = nil        -- text of the last perks line
M._errors = {}          -- [what] = true: logged once
-- TASK-705 (owner, 2026-12-22 17:51): the host's pick is the lobby's power 1.
-- A client keeps the host's {pick, source} here (set_lobby_pick); nil until
-- the host's value arrives.
M._lobby_pick = nil
M.SOURCES = { save = true, upgrade_tree = true }
M.SOURCE_HOST = "host"  -- a client's label when the host's source is unknown

local function error_once(what, fmt, ...)
  if M._errors[what] then return end
  M._errors[what] = true
  log.error(fmt, ...)
end

-- First line of a caught error, paths blanked (the rule of xgame_thunder's
-- short()), at most MAX_REASON_LEN: info and error lines go to the peer
-- (S429b-1).
local MAX_REASON_LEN = 80
local function blank_paths(err)
  local s = tostring(err):match("^[^\n]*")
  s = s:gsub("%.%.%.[^'\"]-(:%d+:)", "<path>%1")
  s = s:gsub("%.%.%.[^'\"]*", "<path>")
  s = s:gsub("\\\\[^'\"]*", "<path>")
  s = s:gsub("%a:[/\\][^'\"]*", "<path>")
  return s:sub(1, MAX_REASON_LEN)
end

local function whole_level(v)
  return type(v) == "number" and v == v and v == math.floor(v) and v >= 0
    and v <= M.LEVEL_MAX
end

local function fs()
  local f = love and love.filesystem
  return type(f) == "table" and f or nil
end

local function save_dir()
  local f = fs()
  if not (f and type(f.getSaveDirectory) == "function") then return nil end
  local ok, dir = pcall(f.getSaveDirectory)
  return ok and type(dir) == "string" and dir ~= "" and dir or nil
end

-- A file of this game's own save folder, at most MAX_FILE_BYTES, or nil.
local function read_own(name)
  local f = fs()
  if not (f and type(f.exists) == "function" and type(f.read) == "function") then return nil end
  local ok, there = pcall(f.exists, name)
  if not (ok and there) then return nil end
  local rok, text = pcall(f.read, name, M.MAX_FILE_BYTES)
  return rok and type(text) == "string" and text or nil
end

-- "level N\npick P\n": {level, pick}; anything else reads as level 0, rain.
function M.parse_store(text)
  local out = { level = 0, pick = M.PICK_RAIN }
  if type(text) ~= "string" then return out end
  local lv = tonumber(text:match("^level (%d)\n") or "")
  if whole_level(lv) then out.level = lv end
  local pick = text:match("\npick (%l+)\n$")
  if pick == M.PICK_THUNDER then out.pick = pick end
  return out
end

local function store()
  if not M._store then
    local text = read_own(M.STORE_FILE)
    M._store = M.parse_store(text)
    if text then
      log.info("[POWER_PICK] active=%s source=save", M._store.pick)
    end
  end
  return M._store
end

-- Where this side's pick came from: "save" (read from disk) or
-- "upgrade_tree" (set_pick this session).
function M.pick_source()
  return M._pick_source or "save"
end

-- A power 1 cast really ran: the finish-line evidence line (TASK-705).
-- active: "rain" or "thunder".
function M.log_cast(active)
  log.info("[POWER_PICK] active=%s source=%s", tostring(active), M.pick_source())
end

-- True when this game's own power 1 is the thunderbolt (Origins, or its leg
-- in a One Kingdom): the host casts it with no power1 field
-- (powers.call_power1_with_batches, is_thunder branch).
local function own_power1_is_thunder()
  if game() == M.ORIGINS then return true end
  local ok, name = pcall(profile.power_1_template)
  return ok and name == M.CONTROL
end

-- True on a connected client (lockstep on, not the host).
local function session_client()
  local ls = package.loaded["mod.net.lockstep"]
  return type(ls) == "table" and ls.enabled == true and ls.is_host ~= true
end

-- The client's side of a confirmed power 1 cast (command_exec CONFIRMED,
-- client branch): same line as the host's. power1 is the confirmed
-- command's pick ("thunder" or nil = the game's own power 1, which is the
-- thunderbolt in Origins). The source is the host's when it sent one
-- (set_lobby_pick), else "host".
function M.log_client_cast(power1)
  local active = (power1 == M.PICK_THUNDER or own_power1_is_thunder()) and M.PICK_THUNDER
    or M.PICK_RAIN
  local lp = M._lobby_pick
  log.info("[POWER_PICK] active=%s source=%s", active, lp and lp.source or M.SOURCE_HOST)
end

local function write_store(s)
  local dir = save_dir()
  if not dir then return nil, "no save folder" end
  local okr, sw = pcall(require, "mod.coop.safe_write")
  if not okr or type(sw) ~= "table" then return nil, "no writer" end
  return sw.write(dir, M.STORE_FILE, string.format("level %d\npick %s\n", s.level, s.pick))
end

-- This player's column level, 0..5.
function M.level()
  return store().level
end

-- Sets the column level and writes it; true, or nil, why (level unchanged).
function M.set_level(n)
  if not whole_level(n) then return nil, "bad level" end
  local s = store()
  local ok, why = write_store({ level = n, pick = s.pick })
  if not ok then
    log.error("Thunder level %d not saved: %s", n, tostring(why))
    return nil, why
  end
  s.level = n
  log.info("Thunder column level saved: thunder_level=%d", n)
  return true
end

-- This player's power 1 pick: "rain" or "thunder".
function M.pick()
  return store().pick
end

-- This player's saved pick (the Upgrade Tree tick): rain or thunder; true,
-- or nil, why. On the host (or solo) it is the lobby's pick; a connected
-- client saves it for its own games but keeps casting the host's pick.
function M.set_pick(p)
  if p ~= M.PICK_RAIN and p ~= M.PICK_THUNDER then return nil, "bad pick" end
  -- TASK-705 G1: Classic Co-op keeps each game's own power 1, so a tree
  -- built before Classic went live can't change or send the pick.
  if classic() then return nil, "Classic Co-op" end
  local s = store()
  local ok, why = write_store({ level = s.level, pick = p })
  if not ok then
    log.error("Power 1 pick %s not saved: %s", p, tostring(why))
    return nil, why
  end
  s.pick = p
  M._pick_source = "upgrade_tree"
  if session_client() then
    log.info("Power 1 pick: %s saved; this lobby casts the host's %s", p, M.lobby_pick())
  else
    log.info("Power 1 pick: %s", p)
    -- The host's pick is lobby-wide: tell the connected peers now. The
    -- host enforces it at use_power_1 whatever a client says.
    local ls = package.loaded["mod.net.lockstep"]
    if type(ls) == "table" and ls.enabled == true and ls.is_host == true then
      for _, name in ipairs({ "sync_lobby_pick", "send_session_state" }) do
        if type(ls[name]) == "function" then
          local okc, err = pcall(ls[name])
          if not okc then
            log.error("Lobby pick not sent (%s): %s", name, tostring(err):sub(1, 120))
          elseif err == false then
            -- TASK-705 G3: no live lobby yet; the pick rides the next session_state
            log.debug("Lobby pick not sent now (%s): lobby not ready", name)
          end
          break
        end
      end
    end
  end
  return true
end

-- The lobby's power 1 pick (TASK-705: host-selected, lobby-wide): this
-- side's own pick on the host or solo; on a connected client the host's
-- (set_lobby_pick), rain until it arrives, never the client's own save.
function M.lobby_pick()
  if not session_client() then return M.pick() end
  local lp = M._lobby_pick
  return lp and lp.pick or M.PICK_RAIN
end

-- What the host sends for the lobby (mod/net carries it): {pick, source}.
function M.host_pick_fields()
  return { thunder_pick = M.pick(), thunder_pick_source = M.pick_source() }
end

-- Client: the host's pick (and its source), raw from the host's packet.
-- A bad pick is dropped (the last good one stays); a bad source reads
-- "host". True when taken, else nil, why. Logged only once checked.
function M.set_lobby_pick(p, source)
  if p ~= M.PICK_RAIN and p ~= M.PICK_THUNDER then return nil, "bad pick" end
  local src = M.SOURCES[source] and source or M.SOURCE_HOST
  local old = M._lobby_pick
  M._lobby_pick = { pick = p, source = src }
  if not (old and old.pick == p and old.source == src) then
    log.info("Lobby power 1 pick from the host: %s (source=%s)", p, src)
  end
  return true
end

--------------------------------------------------------------------------------
-- Earned (T1)
--------------------------------------------------------------------------------

-- The marker in the Origins save folder, read only (never written from here).
local function read_origins_marker()
  local dir = save_dir()
  local parent = dir and dir:match("^(.*)[/\\][^/\\]+$")
  if not parent then return nil end
  local f = io.open(parent .. "/" .. M.ORIGINS_FOLDER .. "/" .. M.EARNED_FILE, "rb")
  if not f then return nil end
  local text = f:read(M.MAX_FILE_BYTES + 1)
  f:close()
  return text
end

-- Reads the markers again unless already earned.
function M.refresh_earned()
  if M._earned then return true end
  local own = read_own(M.EARNED_FILE)
  local ok, sibling = pcall(read_origins_marker)
  M._earned = own == M.EARNED_TEXT or (ok and sibling == M.EARNED_TEXT)
  return M._earned
end

-- True once this player has earned the thunderbolt (T1).
function M.earned()
  if M._earned == nil then M.refresh_earned() end
  return M._earned == true
end

-- A level table of the slot counts when it holds at least one star.
local function won(t)
  return type(t) == "table" and type(t.stars) == "number" and t.stars >= 1
end

-- Origins (the game or a One Kingdom's Origins leg), on the co-op slot:
-- writes the marker into this process's own save folder once stage 15 is
-- won there. user_data is the map's loaded slot.
function M.note_origins(user_data, slot_idx)
  if game() ~= M.ORIGINS or slot_idx ~= M.COOP_SLOT_IDX then return false end
  if type(user_data) ~= "table" then return false end
  local L = M.ORIGINS_LAST_LEVEL
  local levels, coop_won = user_data.levels, user_data.coop_won
  if not (won(type(levels) == "table" and levels[L]) or won(type(coop_won) == "table"
      and coop_won[L])) then
    return false
  end
  if read_own(M.EARNED_FILE) == M.EARNED_TEXT then return true end
  local dir = save_dir()
  local okr, sw = pcall(require, "mod.coop.safe_write")
  local ok, why = nil, "no writer"
  if dir and okr and type(sw) == "table" then
    ok, why = sw.write(dir, M.EARNED_FILE, M.EARNED_TEXT)
  end
  if ok then
    log.info("Origins stage %d won on the co-op save: thunderbolt earned", L)
  else
    error_once("marker", "Thunderbolt marker not written: %s", tostring(why))
  end
  return ok == true
end

--------------------------------------------------------------------------------
-- Lobby (T2, T4.3)
--------------------------------------------------------------------------------

-- xgame_thunder.content_id(): "" or "kr3#" .. hex, at most 16 characters
-- (TASK-429a security review, receiver checklist: own field, compared by
-- equality only, the peer's value never logged).
M.MAX_ID_LEN = 16
M.ID_BAD = false   -- a local id that throws or has a bad shape: never matches

local function good_id(id)
  return type(id) == "string" and #id <= M.MAX_ID_LEN
    and (id == "" or id:match("^kr3#[0-9a-f]+$") ~= nil)
end

-- 429a's content id: "" until its thunder content is installed and on.
local function content_id()
  local ok, id = pcall(function()
    local xt = package.loaded["mod.content.xgame_thunder"]
    return type(xt) == "table" and xt.content_id() or ""
  end)
  if ok and good_id(id) then return id end
  return M.ID_BAD
end

local function own_earned()
  return not classic() and M.COLUMN_GAMES[game()] == true and M.earned()
end

-- True when some player in the lobby has earned it (this one or a peer).
function M.lobby_has_thunder()
  if classic() then return false end
  if own_earned() then return true end
  for _, p in pairs(M._peers) do
    if p.earned then return true end
  end
  return false
end

-- What this side sends with hero_select (429c): thunder_lvl, thunder_earned,
-- thunder_id ("" until the content is installed; a bad local id is sent as
-- "", and never matches here).
function M.local_info()
  local earned = own_earned()
  local id = content_id()
  return { thunder_lvl = earned and M.level() or 0, thunder_earned = earned,
    thunder_id = id or "" }
end

-- A peer's hero_select fields (429c). Bad values count as not earned; a bad
-- id counts as one that never matches.
function M.note_peer(pid, lvl, earned, id)
  if type(pid) ~= "number" then return end
  local ok = earned == true and whole_level(lvl)
  M._peers[pid] = { level = ok and lvl or 0, earned = ok, id = good_id(id) and id or M.ID_BAD }
end

function M.forget_peer(pid)
  M._peers[pid] = nil
end

-- Host, at start_battle: the best level among players who earned it, or nil
-- when nobody did (T4.3), or when any player's content id is "" or differs
-- from this side's (429a: thunder stays off for the session, as the
-- crossbow's id).
function M.lobby_level()
  if classic() then
    log.info("Lobby thunder off: Classic Co-op")
    return nil
  end
  local best = nil
  local mine = M.local_info()
  if mine.thunder_earned then best = mine.thunder_lvl end
  for _, p in pairs(M._peers) do
    if p.earned and (best == nil or p.level > best) then best = p.level end
  end
  if best == nil then return nil end
  local own_id = content_id()
  local why = (own_id == "" or own_id == M.ID_BAD) and "no thunder content here" or nil
  for pid, p in pairs(M._peers) do
    if not why and p.id ~= own_id then why = "P" .. pid .. " content id mismatch" end
  end
  if why then
    log.info("Lobby thunder off: %s", why)
    return nil
  end
  return best
end

-- T2 + T5: KR1 and Frontiers mount Origins in a plain co-op lobby once
-- anyone in it has earned the thunderbolt.
function M.mount_wanted()
  return M.COLUMN_GAMES[game()] == true and M.lobby_has_thunder()
end

-- 429a's content: xgame.want_thunder(on) with one boolean only (S429a-1),
-- then, when on, xgame_thunder.install() once. true, or false, why. Called
-- at three points only: the co-op slot's map screen of a player who earned
-- it (own data), any other slot's map screen (off, outside_coop), and
-- set_session_level, before the level loads (the stage's one value).
function M.ensure_content(on)
  local cl = classic()
  if cl then on = false end
  local ok, res, why = pcall(function()
    local xgame = require("mod.content.xgame")
    if type(xgame.want_thunder) ~= "function" then return false, "no want_thunder" end
    xgame.want_thunder(on == true)
    if on ~= true then return false, "thunder not wanted" end
    if require("mod.content.xgame_thunder").install() ~= true then
      return false, "thunder content off"
    end
    return true
  end)
  if not ok then return false, "content not loaded: " .. blank_paths(res) end
  if not res then return false, cl and "Classic Co-op" or why end
  return true
end

--------------------------------------------------------------------------------
-- Perks after UP:patch_templates (T4.1)
--------------------------------------------------------------------------------

local function entity_db()
  local E = package.loaded["entity_db"]
  return type(E) == "table" and type(E.entities) == "table" and E or nil
end

-- A template by name, or nil. Read from E.entities: E:get_template logs an
-- error for a missing name (all/entity_db.lua:198-201).
local function template(E, name)
  local t = E and E.entities[name]
  return type(t) == "table" and t or nil
end

-- The thunder template's level in this stage: the session level, capped by
-- the stage's max_upgrade_level as upgrades:get_upgrade caps every class
-- (kr1/upgrades.lua:265-273: no max_level, no upgrade).
local function stage_level(UP)
  local cap = type(UP) == "table" and UP.max_level or nil
  if type(cap) ~= "number" then return 0 end
  return math.max(0, math.min(M._session_level, cap))
end

-- Origins' patch (kr3/upgrades.lua:533-571) on the fresh templates, then the
-- cooldown: base (the host game's power 1, read before its own patch) less
-- COOLDOWN_CUT_S from level 2 (T3, T4.1). Returns the line's text.
local function apply_perks(UP, E, base_cd, lvl)
  local t = template(E, M.CONTROL)
  local slow = template(E, M.SLOW_MOD)
  if not (t and slow) then
    error_once("templates", "Thunder perks not applied: %s or %s missing", M.CONTROL, M.SLOW_MOD)
    return nil
  end
  t.user_power.level = lvl
  if lvl >= 1 then t.thunders[1].count = 6 end
  if lvl >= 2 then
    t.thunders[1].damage_max = 100
    t.thunders[1].damage_min = 80
  end
  if lvl >= 3 then
    t.thunders[1].count = 8
    t.rain.disabled = nil
    t.slow.disabled = nil
    slow.slow.factor = 0.6
  end
  if lvl >= 4 then
    slow.slow.factor = 0.4
    t.thunders[1].damage_max = 130
    t.thunders[1].damage_min = 110
  end
  if lvl >= 5 then
    t.thunders[1].damage_max = 200
    t.thunders[1].damage_min = 150
    t.thunders[2].count = 6
  end
  if type(base_cd) == "number" then
    t.cooldown = base_cd - (lvl >= 2 and M.COOLDOWN_CUT_S or 0)
  end
  return string.format("thunder_level=%d (lobby %d, stage cap %s) cooldown=%s bolts=%d+%d"
    .. " damage=%d-%d slow=%s", lvl, M._session_level, tostring(UP.max_level),
    tostring(t.cooldown), t.thunders[1].count, t.thunders[2].count, t.thunders[1].damage_min,
    t.thunders[1].damage_max, t.slow.disabled and "off" or tostring(slow.slow.factor))
end

local function patch_templates_wrapper(UP, ...)
  local E = entity_db()
  local base = nil
  if E and M._session_level then
    local f = template(E, M.FIREBALL_CONTROL)
    base = f and f.cooldown or nil
  end
  local result = { UP._mp_original_patch_templates(UP, ...) }
  if E and M._session_level and M.COLUMN_GAMES[game()] then
    local ok, text = pcall(apply_perks, UP, E, base, stage_level(UP))
    if not ok then
      error_once("perks", "Thunder perks failed: %s", tostring(text):sub(1, 120))
    elseif text and text ~= M._applied then
      M._applied = text
      log.info("Thunder perks: %s", text)
    end
  end
  return unpack(result)
end

M._wrapper = function(self, ...) return patch_templates_wrapper(self, ...) end

-- Wraps upgrades:patch_templates (all/systems.lua:72 calls it at every level
-- start, after E:load). Again when the module's function was replaced (a
-- One Kingdom refills the module in place, fuse_switch DATA_MODULES).
function M.install()
  local UP = package.loaded["upgrades"]
  if type(UP) ~= "table" or type(UP.patch_templates) ~= "function" then return false end
  if UP.patch_templates ~= M._wrapper then
    UP._mp_original_patch_templates = UP.patch_templates
    UP.patch_templates = M._wrapper
  end
  return true
end

-- Every side, at start_battle (429c): the stage's thunder level, fixed until
-- the next start; nil = no thunder this stage. Also (re)wraps the patch.
function M.set_session_level(n)
  if n ~= nil and not whole_level(n) then
    -- The type only: n is the host's packet field (S429c-1).
    error_once("session", "Bad session thunder level (%s): no thunder this stage", type(n))
    n = nil
  end
  if n ~= nil and classic() then n = nil end   -- TASK-710 G1
  M._session_level = n
  M._applied = nil
  log.info("Stage thunder: %s", n and ("thunder_level=" .. n) or "none in this lobby")
  local ok, err = pcall(M.install)
  if not ok then error_once("install", "Thunder patch hook: %s", blank_paths(err)) end
  if M.COLUMN_GAMES[game()] then
    local loaded, why = M.ensure_content(n ~= nil)
    if n ~= nil and not loaded then log.error("Stage thunder content: %s", tostring(why)) end
  end
end

function M.session_level()
  return M._session_level
end

-- The power 1 this side casts with its button: "thunder" when the lobby
-- picked it (the host's pick, TASK-705) and the stage has thunder (KR1/KRF
-- only), else nil (the game's own power 1).
function M.cast_pick()
  if not M.COLUMN_GAMES[game()] or M._session_level == nil then return nil end
  if M.lobby_pick() ~= M.PICK_THUNDER then return nil end
  return M.PICK_THUNDER
end

-- Host: may a thunder cast run this stage? true, or false, why.
function M.cast_allowed()
  if not M.COLUMN_GAMES[game()] then return false, "game has its own power 1" end
  if classic() then return false, "Classic Co-op" end
  if M._session_level == nil then return false, "no thunder in this lobby" end
  if not template(entity_db(), M.CONTROL) then return false, "thunder templates missing" end
  -- 429a's own check that the template in the db is its copy this level.
  local xt = package.loaded["mod.content.xgame_thunder"]
  if not (type(xt) == "table" and type(xt.ready) == "function" and xt.ready()) then
    return false, "thunder content not ready"
  end
  return true
end

-- The thunder control's cooldown after the perks, or nil.
function M.cooldown()
  local t = template(entity_db(), M.CONTROL)
  return t and type(t.cooldown) == "number" and t.cooldown or nil
end

-- A map screen off the co-op slot (solo slots 1-3): the switch goes off and
-- the stage level is dropped, so a vanilla level loads no Origins content and
-- gets no perks. A co-op start sets both again (set_session_level).
function M.outside_coop()
  M._session_level = nil
  M._applied = nil
  return M.ensure_content(false)
end

-- Session end: lobby values go; the stored level and pick stay.
function M.reset_session()
  M._peers = {}
  M._lobby_pick = nil
  M._session_level = nil
  M._applied = nil
end

return M
