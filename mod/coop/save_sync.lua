-- coop/save_sync.lua — the co-op save (slot 9), the joiner's save block, the
-- session record (TASK-145; design docs/design/coop-save.md rules 1-5, 7-9)
-- and co-op wins beyond your own progress on the map (TASK-146, item 6)
--
-- API (designer TASK-148, network-engineer TASK-147):
--   M.COOP_SLOT_IDX            9: the co-op save is the game's own slot_9.lua
--   M.is_on_coop_slot()        true when the active slot is the co-op slot
--   M.is_joiner_session()      true while this side joined someone's lobby;
--                              every slot save, create and delete is refused
--   M.get_save_from_others()   the player setting "save progress from other
--                              players' lobbies"; missing or unreadable = true
--   M.set_save_from_others(on) the checkbox only: writes the setting file, ok
--   M.coop_star_total()        total, heroic, iron of the co-op save
--                              (U.count_stars of `levels` plus `coop_won`)
--   M.apply_at_startup()       applies a pending session record, once per
--                              process; call before drawing the CO-OP button
--   M.apply_after_switch()     applies the switched game's pending record
--                              (fuse_switch commit); while joined, merges it
--                              into the loaded slot only (never saved)
--   M.on_session_end(reason)   the joiner's session is over (left, host gone):
--                              the record is applied now, or at the next
--                              screen change when a level is up
--   M.host_has_level(idx)      the host's level gate: its own slot 9 only
--   M.init(lockstep)           lockstep.init_with_transport; a client is
--                              "joined" from here until the session ends
--
-- Save block states (M._save_state), all set on this side, never by a packet:
--   "none"    the game saves as always (solo, host)
--   "joined"  every storage save_slot / create_slot / delete_slot is refused
--   "ended"   after the apply and a drop of every slot's storage cache: a
--             slot save passes only with the table the cache holds now (read
--             from disk after the session), so a stale map table from the
--             session is never written; "slot-changed" -> "none"
--
-- Session record: one line per level end on the joiner, appended and closed
-- at once (love.filesystem.append), merged into the joiner's own slot 9 by
-- max (so applying it twice changes nothing), then deleted:
--   1 L=<level> M=<mode> R=<won|lost|quit> S=<stars> D=<difficulty> H=<hero> X=<xp>
-- TASK-712 S712A-3 (R14-R18): the line's ruleset is the level's, latched per
-- store at game start (latch_ruleset). A version 1 line is One Kingdom
-- Rebalanced ("okr", the bucket today's slot 9 holds) and is what an okr
-- level end writes; a Classic Co-op level end writes version 2, whose U=
-- must be exactly "okr" or "classic" (else the line is dropped):
--   2 L=<level> M=<mode> R=<result> S=<stars> D=<difficulty> H=<hero> X=<xp> U=<ruleset>
-- A Classic line merges into coop_classic_won / coop_classic_xp only, never
-- into levels, coop_won or heroes.status (merge_classic); an okr line never
-- into those two keys.
-- and one line per hero-room skill change refused while joined (TASK-477
-- L3), the hero's ranks as they are, the last line for a hero wins:
--   K H=<hero> <skill>=<rank> ...
-- TASK-480: a ported hero's xp from a KR1 level goes to its home game's
-- record, on the joiner and the host (record_ported):
--   1 L=1 M=1 R=quit S=0 D=1 H=<hero> X=<xp on the home curve>
-- TASK-706: and per refused save of the co-op save, each achievement got and
-- each lifetime counter changed since its last line this session (A:save's
-- slot.achievements / achievement_counters, all/achievements.lua:50-62),
-- merged as got / by max:
--   A G=<id>
--   A C=<id> V=<count>

local M = {}

local log = require("mod.logger").get("SAVE_SYNC")
local slot_log = require("mod.logger").get("SLOT")
local profile = require("mod.coop.game_profile")
local hero_save = require("mod.coop.hero_save")

--------------------------------------------------------------------------------
-- Constants
--------------------------------------------------------------------------------

M.COOP_SLOT_IDX = 9

-- Record and setting file names, by the slot file format the storage module
-- uses (all/storage.lua:23). The autotest switches the format in its first
-- frame (runner.lua OWN_SAVE / CLIENT_SAVE), so the name is looked up at every
-- file call. Any other format touches no file.
local FILE_NAMES = {
  ["slot_%d.lua"] = {
    record = "coop_session.txt", setting = "coop_settings.lua" },
  ["slot_%d_mp_autotest.lua"] = {
    record = "coop_session_mp_autotest.txt", setting = "coop_settings_mp_autotest.lua" },
  ["slot_%d_mp_client.lua"] = {
    record = "coop_session_mp_client.txt", setting = "coop_settings_mp_client.lua" },
}

-- The setting file holds one of two fixed texts and is compared as text,
-- never run as Lua.
local SETTING_ON_TEXT = "return { save_from_others = true }\n"
local SETTING_OFF_TEXT = "return { save_from_others = false }\n"
local SETTING_ON_TRIMMED = "return { save_from_others = true }"
local SETTING_OFF_TRIMMED = "return { save_from_others = false }"
local SETTING_MAX_BYTES = 256

local RECORD_VERSION = 1
local RECORD_MAX_BYTES = 65536     -- at most 1,872 lines (35 bytes); cleared at every session end
local RECORD_MAX_LINE = 160
local RECORD_MAX_LINES = 2048      -- above what RECORD_MAX_BYTES holds (S145-2)
local RECORD_PATTERN =
  "^1 L=(%d%d?) M=(%d) R=(%l+) S=(%d) D=(%d) H=([%w_]+) X=(%d+)$"
-- TASK-712 R16: version 2 carries the ruleset; matched exactly (RULESETS).
local RECORD_VERSION_RULESET = 2
local RECORD_PATTERN_V2 =
  "^2 L=(%d%d?) M=(%d) R=(%l+) S=(%d) D=(%d) H=([%w_]+) X=(%d+) U=(%l+)$"
local RULESET_OKR = "okr"           -- One Kingdom Rebalanced: levels, coop_won, heroes
local RULESET_CLASSIC = "classic"   -- Classic Co-op: its own keys below
local RULESETS = { okr = true, classic = true }
local RULESET_ORDER = { RULESET_OKR, RULESET_CLASSIC }
local CLASSIC_WON_KEY = "coop_classic_won"   -- [level] = {stars, [mode] = difficulty}
local CLASSIC_XP_KEY = "coop_classic_xp"     -- [hero] = xp (max)
local HERO_NAME_MAX = 32
local XP_DIGITS_MAX = 8
local XP_MAX = 10000000            -- command_exec HOST_VALUE_MAX
local MODE_MAX = 3                 -- campaign, heroic, iron (all/constants.lua:344-346)
local STARS_MAX = 3
local MODE_CAMPAIGN = 1
local MODE_HEROIC = 2
local MODE_IRON = 3
local NO_HERO = "none"             -- the mod's own no-hero word (mod/coop/hero.lua:121)
local RESULTS = { won = true, lost = true, quit = true }
local BAD_LINE_LOG_FIRST = 5
local SKILL_LINE_PREFIX = "K H="
local SKILL_LINE_MAX = 320         -- a 32-byte hero and 8 skills of 32 bytes fit
local SKILL_NAME_MAX = 32
local SKILL_RANK_MAX = 3           -- all-desktop/screen_map.lua:6284 (rank < 3 buys)
local SKILLS_PER_LINE_MAX = 8
local SKILL_RECORD_MAX = 49152     -- S455b-1: K lines only below this record size
-- TASK-706 achievement lines (A lines stop at SKILL_RECORD_MAX too).
local ACH_LINE_PREFIX = "A "
local ACH_LINE_MAX = 80            -- "A C=" + a 48-byte id + " V=" + 10 digits
local ACH_ID_MAX = 48
local ACH_COUNT_DIGITS_MAX = 10
local ACH_COUNT_MAX = 1000000000
-- TASK-715 (SH-R12, SH-R13): the shop's gem purse and bag, One Kingdom
-- Rebalanced only, under mod-owned keys (never vanilla's gems / bag). Record
-- lines are absolute, the last one wins, and always carry U=okr:
--   GEM=<gems> U=okr
--   BAG=<item>:<count>,... U=okr     (keys sorted; "BAG= U=okr" is empty)
local GEMS_KEY = "coop_gems"
local BAG_KEY = "coop_bag"         -- [item key] = count
local GEMS_MAX = 999999
local GEMS_DIGITS_MAX = 6
local BAG_COUNT_MAX = 99
local BAG_COUNT_DIGITS_MAX = 2
local BAG_KEYS_MAX = 16
local BAG_ITEM_MAX = 32
local GEM_LINE_PREFIX = "GEM="
local BAG_LINE_PREFIX = "BAG="
local SHOP_LINE_MAX = 640          -- "BAG=" + 16 x (32 + ":" + 2) + 15 commas + " U=okr"
-- Shop lines only below this record size, as K and A lines: the top 16 KB
-- stays for level ends.
local SHOP_RECORD_MAX = 49152
local SHOP_CATALOG = "mod.content.shop_catalog"   -- .get(key): the item, or nil

--------------------------------------------------------------------------------
-- State
--------------------------------------------------------------------------------

M._lockstep = nil

M._save_state = "none"       -- "none" | "joined" | "ended"
M._end_pending = false       -- session over while a level was up
M._door = nil                -- the apply's one save: {data = t} or {create = true}
M._applying = false          -- inside the apply: no delete passes
M._in_create = false         -- inside a create_slot that was let through
M._signals_installed = false
M._refused = 0               -- slot calls refused this session
M._append_capped = false     -- the record-full error was logged this session
M._names_error_logged = false
M._startup_done = false
M._startup_result = nil
M._stars = nil               -- cached {total, heroic, iron}
M._recorded = setmetatable({}, { __mode = "k" })  -- [store] = true: line written
-- TASK-712 R14: [store] = "okr" | "classic", latched at that level's game
-- start and read at its end; a new game start clears the older stores'.
M._store_ruleset = setmetatable({}, { __mode = "k" })
M._unlatched_logged = false  -- an end with no latched ruleset was logged
-- TASK-712 S16F-2 (R17): the host's own Classic level: {levels, xp} of the
-- co-op slot at its game start, held until the next map init.
M._classic_hold = nil
M._skills_noted = {}         -- [record name] = {[hero] = K line written this session}
M._ach_noted = {}            -- [record name] = {["G id"] = true, ["C id"] = count written}
M._shop_noted = {}           -- [record name] = {G = GEM line, B = BAG line written}
M._shop_bad_logged = false   -- a bad stored gem or bag value was logged

--------------------------------------------------------------------------------
-- Game module access
--------------------------------------------------------------------------------

local function get_storage()
  local storage = nil
  pcall(function()
    storage = package.loaded["storage"] or require("storage")
  end)
  return storage
end

local function get_director()
  local d = package.loaded["director"]
  if type(d) == "table" then return d end
  return nil
end

local function lockstep_enabled()
  local ls = M._lockstep
  return type(ls) == "table" and ls.enabled == true
end

local function whole_in(v, lo, hi)
  return type(v) == "number" and v == v and v == math.floor(v) and v >= lo and v <= hi
end

local function file_names()
  local storage = get_storage()
  -- TASK-387: a One Kingdom switch's rally save (mod/coop/fuse_switch.lua
  -- rally_fmt) uses the setting of the slot format it came from and its own
  -- record, "_krf" / "_kro" before ".txt" (S387a-1: record lines name no
  -- game, so one game's wins must never merge into the other's save).
  local raw_fmt = tostring(storage and storage.SLOT_FILE_FMT)
  local campaign = raw_fmt:match("^rally_(kr[fo])")
  local fmt = (raw_fmt:gsub("^rally_kr[fo]", "slot_%%d"))
  local names = storage and FILE_NAMES[fmt]
  -- TASK-394a: a tagged autotest format (runner M.tag_save_files) gets its
  -- own tagged record and setting; the player's slot_%d.lua is never tagged.
  local kind, tag = fmt:match("^slot_%%d_mp_(%l+)(_[%w_%-]+)%.lua$")
  local base = not names and kind and #tag <= 17 and FILE_NAMES["slot_%d_mp_" .. kind .. ".lua"]
  if base then
    names = { record = base.record:sub(1, -5) .. tag .. ".txt",
      setting = base.setting:sub(1, -5) .. tag .. ".lua" }
  end
  if names and campaign then
    names = { record = names.record:sub(1, -5) .. "_" .. campaign .. ".txt",
      setting = names.setting }
  end
  if not names and not M._names_error_logged then
    M._names_error_logged = true
    log.error("Co-op record and setting files not used: unknown slot file format")
  end
  return names
end

-- The session record's name for the slot file format in use now, or nil.
function M.session_file()
  local names = file_names()
  return names and names.record or nil
end

-- love.filesystem call under pcall: ok, result1, result2.
local function fs_call(fn_name, ...)
  local fs = love and love.filesystem
  local f = fs and fs[fn_name]
  if type(f) ~= "function" then return false end
  return pcall(f, ...)
end

local function file_exists(name)
  local ok, r = fs_call("exists", name)
  return ok and r == true
end

local function file_size(name)
  local ok, r = fs_call("getSize", name)
  if ok and type(r) == "number" then return r end
  return nil
end

local function read_file(name, max_bytes)
  local ok, text = fs_call("read", name, max_bytes)
  if ok and type(text) == "string" then return text end
  return nil
end

--------------------------------------------------------------------------------
-- Shop gems and bag values (TASK-715, SH-R12)
--------------------------------------------------------------------------------

-- The item catalog, or nil (not loaded: no bag line is written or read).
local function shop_catalog()
  local c = package.loaded[SHOP_CATALOG]
  if type(c) ~= "table" then
    local ok, m = pcall(require, SHOP_CATALOG)
    c = ok and m or nil
  end
  return type(c) == "table" and type(c.get) == "function" and c or nil
end

local function bag_item_ok(k)
  return type(k) == "string" and #k >= 1 and #k <= BAG_ITEM_MAX and not k:find("[^%w_]")
end

-- true or false; nil with no catalog.
local function known_item(k)
  if not bag_item_ok(k) then return false end
  local c = shop_catalog()
  if not c then return nil end
  local ok, item = pcall(c.get, k)
  return ok and item ~= nil and item ~= false
end

-- The bag's entries a shop line may hold: a catalog item with a whole count
-- in 1..BAG_COUNT_MAX (0 is no entry), at most BAG_KEYS_MAX in key order;
-- and the number of others dropped. lenient: an item of the right shape is
-- kept while no catalog is loaded (the write-side check never empties a bag
-- for that). nil for a non-table.
local function clean_bag(bag, lenient)
  if type(bag) ~= "table" then return nil, 0 end
  local keys, dropped = {}, 0
  for k, v in pairs(bag) do
    local known = known_item(k)
    if known == nil and lenient then known = true end
    if known and whole_in(v, 1, BAG_COUNT_MAX) then
      keys[#keys + 1] = k
    elseif not (known and v == 0) then
      dropped = dropped + 1
    end
  end
  table.sort(keys)
  local out = {}
  for i, k in ipairs(keys) do
    if i > BAG_KEYS_MAX then dropped = dropped + 1 else out[k] = bag[k] end
  end
  return out, dropped
end

local function shop_bad(what)
  if M._shop_bad_logged then return end
  M._shop_bad_logged = true
  log.error("[SHOP_SAVE] bad stored %s: read as 0 / dropped", what)
end

-- Write side: lib/klua/persistence.lua writes tostring(number), so inf or
-- nan in a slot table makes the whole file unreadable. Just before a slot
-- table is written, a coop_gems not whole in 0..GEMS_MAX becomes 0 and a
-- coop_bag keeps its valid entries (clean_bag, lenient). Vanilla's gems and
-- bag keys are never read. Values fixed.
local function clean_shop_keys(data)
  if type(data) ~= "table" then return 0 end
  local fixed = 0
  local g = data[GEMS_KEY]
  if g ~= nil and not whole_in(g, 0, GEMS_MAX) then
    data[GEMS_KEY] = 0
    fixed = fixed + 1
    shop_bad("gems")
  end
  local b = data[BAG_KEY]
  if b ~= nil then
    local bag, dropped = clean_bag(b, true)
    if not bag or dropped > 0 then
      data[BAG_KEY] = bag or {}
      fixed = fixed + math.max(dropped, 1)
      shop_bad("bag")
    end
  end
  return fixed
end

--------------------------------------------------------------------------------
-- The save block (storage sink)
--------------------------------------------------------------------------------

local function cache_table_for(storage, idx)
  local sio = package.loaded["storage_io_generic"]
  if type(sio) ~= "table" or type(sio.cache_data) ~= "table" then return nil end
  return sio.cache_data[storage:get_slot_name(idx)]
end

-- Drop the storage cache of every slot file (1 to the co-op slot, and the
-- active one), so the next load_slot reads the file: a table changed while
-- joined (a level end's last_victory and hero XP, refused by the sink) is then
-- never the cache table the "ended" rule admits. Host upgrades never reach
-- these tables (TASK-147 keeps them in lockstep._session_upgrades and applies
-- them through an upgrades.set_levels hook). Slot files were never written
-- while joined, so what they hold is the joiner's own.
-- TASK-698 BUG-5: all_formats (the session end): the home format's slots and
-- both rally saves too (fuse_switch.home_fmt, rally_fmt), not only the format
-- in use, so no game's session table outlives the session as its cache.
local OTHER_RALLY_GAMES = { "kr2", "kr3" }   -- fuse_switch.RALLY_NAMES keys

local function slot_formats(storage, all_formats)
  local out, seen = {}, {}
  local function add(f)
    if type(f) == "string" and not seen[f] then
      seen[f] = true
      out[#out + 1] = f
    end
  end
  local cur = storage.SLOT_FILE_FMT
  add(cur)
  local sw = package.loaded["mod.coop.fuse_switch"]
  if not all_formats or type(sw) ~= "table" then return out end
  local home = type(cur) == "string" and not cur:find("^rally_") and cur or sw.home_fmt
  add(home)
  if type(sw.rally_fmt) == "function" then
    for _, g in ipairs(OTHER_RALLY_GAMES) do
      local ok, f = pcall(sw.rally_fmt, home, g)
      if ok then add(f) end
    end
  end
  return out
end

local function drop_slot_caches(storage, all_formats)
  local sio = package.loaded["storage_io_generic"]
  if type(sio) ~= "table" or type(sio.cache_data) ~= "table"
      or type(sio.cache_str) ~= "table" then
    return false
  end
  local active = storage.active_slot_idx
  for _, fmt in ipairs(slot_formats(storage, all_formats)) do
    local function drop(idx)
      local ok, name = pcall(string.format, fmt, idx)
      if ok then
        sio.cache_data[name] = nil
        sio.cache_str[name] = nil
      end
    end
    for idx = 1, M.COOP_SLOT_IDX do drop(idx) end
    if type(active) == "number" and (active < 1 or active > M.COOP_SLOT_IDX) then drop(active) end
  end
  return true
end

-- true when the call must not reach the game's storage.
local function refuses(storage, kind, data, idx)
  idx = idx or storage.active_slot_idx
  local door = M._door
  if door then
    if kind == "delete" or idx ~= M.COOP_SLOT_IDX then return true end
    if door.create then return false end
    return kind ~= "save" or data ~= door.data
  end
  if M._applying then return true end
  if M._save_state == "joined" then return true end
  if M._save_state == "ended" and kind == "save" and not M._in_create then
    return data == nil or data ~= cache_table_for(storage, idx)
  end
  return false
end

local function refused(kind, idx)
  M._refused = M._refused + 1
  log.debug("Slot %s %s refused (%s)", tostring(idx), kind, M._save_state)
end

local function check_refuses(storage, kind, data, idx)
  local ok, no = pcall(refuses, storage, kind, data, idx)
  if not ok then
    log.error("Save block check failed; slot %s refused", kind)
    return true
  end
  return no
end

local note_skills   -- set below the record writer (TASK-477 L3)
local note_achievements   -- set below note_skills (TASK-706)
local note_shop   -- set below note_achievements (TASK-715)
local hold_classic_save, close_classic_hold   -- set below on_level_end (S16F-2)

local function install_sink()
  local storage = get_storage()
  if type(storage) ~= "table" or type(storage.save_slot) ~= "function" then return false end
  if not storage._mp_original_save_slot then
    storage._mp_original_save_slot = storage.save_slot
    storage._mp_original_create_slot = storage.create_slot
    storage._mp_original_delete_slot = storage.delete_slot
  end
  storage.save_slot = function(self, data, idx, sync)
    if check_refuses(self, "save", data, idx) then
      refused("save", idx)
      if M._save_state == "joined" and note_skills then
        local ok, err = pcall(note_skills, self, data, idx)
        if not ok then
          log.error("Co-op record: skills not noted: %s", tostring(err):sub(1, 120))
        end
      end
      if M._save_state == "joined" and note_achievements then
        local ok, err = pcall(note_achievements, self, data, idx)
        if not ok then
          log.error("Co-op record: achievements not noted: %s", tostring(err):sub(1, 120))
        end
      end
      if M._save_state == "joined" and note_shop then
        local ok, err = pcall(note_shop, self, data, idx)
        if not ok then
          log.error("[SHOP_SAVE] gems and bag not noted: %s", tostring(err):sub(1, 120))
        end
      end
      return false
    end
    local cok, cerr = pcall(clean_shop_keys, data)
    if not cok then
      log.error("[SHOP_SAVE] gem check failed: %s", tostring(cerr):sub(1, 120))
    end
    if M._classic_hold and hold_classic_save then
      local ok, err = pcall(hold_classic_save, self, data, idx)
      if not ok then
        log.error("[SAVE_RULESET] host Classic hold failed: %s", tostring(err):sub(1, 120))
      end
    end
    return storage._mp_original_save_slot(self, data, idx, sync)
  end
  storage.create_slot = function(self, idx)
    if check_refuses(self, "create", nil, idx) then
      refused("create", idx)
      return nil
    end
    M._in_create = true
    local ok, result = pcall(storage._mp_original_create_slot, self, idx)
    M._in_create = false
    if not ok then error(result, 0) end
    return result
  end
  storage.delete_slot = function(self, idx)
    if check_refuses(self, "delete", nil, idx) then
      refused("delete", idx)
      return nil
    end
    return storage._mp_original_delete_slot(self, idx)
  end
  return true
end

--------------------------------------------------------------------------------
-- Co-op slot heroes the game doesn't have (TASK-184)
--------------------------------------------------------------------------------
-- Outside KR1 the map's init indexes the game's hero_data with the slot's
-- selected hero (all-desktop/screen_map.lua:588-589 -> get_hero_stats :86-97,
-- only when not IS_KR1); a name the game lacks (a KR1 hero, kept from a run
-- in another game) throws there. load_slot returns the storage cache's table
-- (all/storage.lua:198-252), so a name cleared here is what the map reads
-- and what the next save writes. Only once the game's hero list is read: the
-- map requires map_data (:199) before its load_slot (:239). KR1 is left as
-- it was (the check skips it). An empty name ("") is unknown too: :97
-- throws on it the same way.

M._cleared_logged = {}       -- {[name] = true}: one line per name per process
M._slot_check_error = false  -- the check's error was logged

-- Names in the slot that aren't heroes of this game, cleared in data:
-- selected becomes the game's default hero (else its first), and an unknown
-- heroes.status entry is removed. Nothing before the list is read.
local function clear_unknown_heroes(data)
  local heroes = type(data) == "table" and data.heroes
  if type(heroes) ~= "table" then return end
  local list = profile.hero_list()
  if #list == 0 then return end
  local known = {}
  for _, h in ipairs(list) do known[h.id] = true end
  local cleared = {}
  if heroes.selected ~= nil and not known[heroes.selected] then
    cleared[#cleared + 1] = heroes.selected
    local default = profile.default_hero()
    heroes.selected = known[default] and default or list[1].id
  end
  if type(heroes.status) == "table" then
    for name in pairs(heroes.status) do
      if not known[name] then
        cleared[#cleared + 1] = name
        heroes.status[name] = nil
      end
    end
  end
  local names = {}
  for _, name in ipairs(cleared) do
    local text = (tostring(name):sub(1, HERO_NAME_MAX):gsub("[^%w_]", "?"))
    if not M._cleared_logged[text] then
      M._cleared_logged[text] = true
      names[#names + 1] = text
    end
  end
  table.sort(names)
  for _, text in ipairs(names) do slot_log.info("cleared unknown hero %s", text) end
end

-- The check on one loaded co-op slot table; its error is logged once.
local function check_slot(data)
  local ok, err = pcall(clear_unknown_heroes, data)
  if not ok and not M._slot_check_error then
    M._slot_check_error = true
    log.error("Co-op slot hero check failed: %s", (tostring(err):sub(1, 160):gsub("%c", " ")))
  end
end

-- One loaded slot: the co-op slot is checked while the game at load time is
-- not KR1 (a run that starts in KR1 and switches is covered).
function M._on_slot_load(self, idx, data)
  if (idx or self.active_slot_idx) == M.COOP_SLOT_IDX and not profile.is_kr1() then
    check_slot(data)
  end
end

-- Every load_slot goes on to M._on_slot_load (looked up at call time, so a
-- reloaded copy of this file is the one called). Once per storage table: a
-- second call (fuse_switch's after a switch) never wraps again, so a wrapper
-- put on top later (fuse_switch's memory load) stays.
local function install_slot_check()
  local storage = get_storage()
  if type(storage) ~= "table" or type(storage.load_slot) ~= "function" then return false end
  if storage._mp_slot_check_on and storage._mp_original_load_slot then return true end
  storage._mp_original_load_slot = storage.load_slot
  storage._mp_slot_check_on = true
  storage.load_slot = function(self, idx, force)
    local data = storage._mp_original_load_slot(self, idx, force)
    local ss = package.loaded["mod.coop.save_sync"]
    local hook = type(ss) == "table" and ss._on_slot_load or nil
    if type(hook) == "function" then pcall(hook, self, idx, data) end
    return data
  end
  return true
end

-- TASK-698 BUG-3: the game force-loads the slot at every level start
-- (all/systems.lua:55 load_slot(nil, true), then reads the hero's status at
-- :65-66), which drops the cache table the joined switch merged the record
-- into. Every forced load goes on to M._on_forced_load (below; looked up at
-- call time, so a reloaded copy of this file is the one called), which
-- merges the waiting record into the new table again. Installed once per
-- storage table and before the slot check, whose wrapper then calls it.
local function install_forced_load_merge()
  local storage = get_storage()
  if type(storage) ~= "table" or type(storage.load_slot) ~= "function" then return false end
  if storage._mp_ss_original_load_slot then return true end
  storage._mp_ss_original_load_slot = storage.load_slot
  storage.load_slot = function(self, idx, force)
    local data = storage._mp_ss_original_load_slot(self, idx, force)
    local ss = package.loaded["mod.coop.save_sync"]
    local hook = force and type(ss) == "table" and ss._on_forced_load or nil
    if type(hook) == "function" then
      local ok, err = pcall(hook, self, idx, data)
      if not ok then
        log.error("Co-op record after a forced slot load: %s", tostring(err):sub(1, 120))
      end
    end
    return data
  end
  return true
end

function M.install_slot_check()
  return install_slot_check()
end

-- One call through the door; the door is shut on every exit.
local function through_door(door, fn, ...)
  M._door = door
  local ok, result = pcall(fn, ...)
  M._door = nil
  return ok, result
end

--------------------------------------------------------------------------------
-- Setting file
--------------------------------------------------------------------------------

function M.get_save_from_others()
  local names = file_names()
  if not names or not file_exists(names.setting) then return true end
  local text = read_file(names.setting, SETTING_MAX_BYTES + 1)
  if not text or #text > SETTING_MAX_BYTES then
    log.debug("Co-op setting file unreadable or too long; taken as on")
    return true
  end
  local trimmed = (text:gsub("%s+$", ""))
  if trimmed == SETTING_OFF_TRIMMED then return false end
  if trimmed ~= SETTING_ON_TRIMMED then
    log.debug("Co-op setting file holds unknown text; taken as on")
  end
  return true
end

function M.set_save_from_others(on)
  local names = file_names()
  if not names then return false end
  local ok, written = fs_call("write", names.setting, on and SETTING_ON_TEXT or SETTING_OFF_TEXT)
  if not ok or not written then
    log.error("Co-op setting not saved")
    return false
  end
  log.info("Co-op setting: save progress from other players' lobbies %s", on and "on" or "off")
  return true
end

--------------------------------------------------------------------------------
-- Record lines: one checker for the writer and the reader
--------------------------------------------------------------------------------

-- The running game's heroes (TASK-477 L6): game_profile's list, which is
-- KR1's in KR1 (the table hero.HERO_LIST holds) and the game's own after a
-- switch, where hero.HERO_LIST stays KR1's (command_exec, S387c1-4), so a
-- Frontiers or Origins line never held its hero or xp.
local function is_known_hero(name)
  local ok, list = pcall(profile.hero_list)
  if not ok or type(list) ~= "table" then return false end
  for _, h in ipairs(list) do
    if h.id == name then return true end
  end
  return false
end

-- true, or false and the name of the first bad field. known (TASK-480,
-- optional): the hero list check for another campaign's record, as
-- make_skills_line's; the running game's list (is_known_hero) when nil.
-- limits (TASK-698, optional): {last_level, max_difficulty} of a game that
-- is not running (OTHER_LIMITS); the running game's (game_profile) when nil.
local function record_fields_ok(f, known, limits)
  if type(f) ~= "table" then return false, "line" end
  local last = limits and limits.last_level or profile.last_level()
  local top = limits and limits.max_difficulty or profile.max_difficulty()
  if not whole_in(f.level, 1, last) then return false, "level" end
  if not whole_in(f.mode, 1, MODE_MAX) then return false, "mode" end
  if type(f.result) ~= "string" or not RESULTS[f.result] then return false, "result" end
  if not whole_in(f.stars, 0, STARS_MAX) then return false, "stars" end
  if not whole_in(f.difficulty, 1, top) then return false, "difficulty" end
  local h = f.hero
  if type(h) ~= "string" or #h < 1 or #h > HERO_NAME_MAX or h:find("[^%w_]") then
    return false, "hero"
  end
  if h == NO_HERO then
    if f.xp ~= 0 then return false, "xp" end
  elseif not (known or is_known_hero)(h) then
    return false, "hero"
  elseif not whole_in(f.xp, 0, XP_MAX) then
    return false, "xp"
  end
  -- TASK-712 R16: nil is okr (the version 1 rule), else exactly a known one.
  if f.ruleset ~= nil and RULESETS[f.ruleset] ~= true then return false, "ruleset" end
  return true
end

-- TASK-712 R16: an okr line is version 1, as it always was (so the record
-- and save of today read the same); a Classic line is version 2 with U=.
local function make_record_line(f, known, limits)
  local ok, bad = record_fields_ok(f, known, limits)
  if not ok then return nil, bad end
  if f.ruleset == RULESET_CLASSIC then
    return string.format("%d L=%d M=%d R=%s S=%d D=%d H=%s X=%d U=%s\n",
      RECORD_VERSION_RULESET, f.level, f.mode, f.result, f.stars, f.difficulty, f.hero, f.xp,
      f.ruleset)
  end
  return string.format("%d L=%d M=%d R=%s S=%d D=%d H=%s X=%d\n", RECORD_VERSION,
    f.level, f.mode, f.result, f.stars, f.difficulty, f.hero, f.xp)
end

-- TASK-712 R16: the seven field texts of a version 1 or 2 line and its
-- ruleset (version 1: okr), or nil and "format" / "ruleset". Shape only.
local function match_record_line(line)
  local l, m, r, s, d, h, x = line:match(RECORD_PATTERN)
  if l then return l, m, r, s, d, h, x, RULESET_OKR end
  local u
  l, m, r, s, d, h, x, u = line:match(RECORD_PATTERN_V2)
  if not l then return nil, "format" end
  if RULESETS[u] ~= true then return nil, "ruleset" end
  return l, m, r, s, d, h, x, u
end

-- fields, or nil and the name of the first bad field.
local function parse_record_line(line, known, limits)
  if #line > RECORD_MAX_LINE then return nil, "length" end
  if line:sub(-1) == "\r" then line = line:sub(1, -2) end
  local l, m, r, s, d, h, x, u = match_record_line(line)
  if not l then return nil, m end
  if #h > HERO_NAME_MAX then return nil, "hero" end
  if #x > XP_DIGITS_MAX then return nil, "xp" end
  local f = {
    level = tonumber(l), mode = tonumber(m), result = r, stars = tonumber(s),
    difficulty = tonumber(d), hero = h, xp = tonumber(x), ruleset = u,
  }
  local ok, bad = record_fields_ok(f, known, limits)
  if not ok then return nil, bad end
  return f
end

local function skill_name_ok(k)
  return type(k) == "string" and #k >= 1 and #k <= SKILL_NAME_MAX and not k:find("[^%w_]")
end

-- TASK-477 L3: the K line of a hero's ranks, or nil and the bad field. One
-- checker for the writer and the reader. known (TASK-488, optional): the
-- hero list check for another campaign's record; the running game's list
-- (is_known_hero) when nil.
local function make_skills_line(hero, skills, known)
  if type(hero) ~= "string" or #hero < 1 or #hero > HERO_NAME_MAX or hero:find("[^%w_]")
      or not (known or is_known_hero)(hero) then
    return nil, "hero"
  end
  if type(skills) ~= "table" then return nil, "skills" end
  local keys = {}
  for k, v in pairs(skills) do
    if not skill_name_ok(k) then return nil, "skill" end
    if not whole_in(v, 0, SKILL_RANK_MAX) then return nil, "rank" end
    keys[#keys + 1] = k
  end
  if #keys == 0 or #keys > SKILLS_PER_LINE_MAX then return nil, "skills" end
  table.sort(keys)
  local parts = { SKILL_LINE_PREFIX .. hero }
  for _, k in ipairs(keys) do parts[#parts + 1] = string.format("%s=%d", k, skills[k]) end
  return table.concat(parts, " ") .. "\n"
end

-- {hero, skills = {[skill] = rank}}, or nil and the bad field. known: as
-- make_skills_line's.
local function parse_skills_line(line, known)
  if #line > SKILL_LINE_MAX then return nil, "length" end
  if line:sub(-1) == "\r" then line = line:sub(1, -2) end
  local hero, rest = line:match("^K H=([%w_]+)(.*)$")
  if not hero then return nil, "format" end
  local skills, n, seen = {}, 0, 0
  for k, v in rest:gmatch(" ([%w_]+)=(%d+)") do
    n = n + 1
    seen = seen + 2 + #k + #v
    if n > SKILLS_PER_LINE_MAX then return nil, "skills" end
    if skills[k] ~= nil or #v > 1 then return nil, "skill" end
    skills[k] = tonumber(v)
  end
  if seen ~= #rest then return nil, "format" end
  local again, why = make_skills_line(hero, skills, known)
  if not again then return nil, why end
  return { hero = hero, skills = skills }
end

-- TASK-706: the A line of {id} (got) or {id, v} (a lifetime counter), or nil
-- and the bad field. One checker for the writer and the reader.
local function make_ach_line(a)
  local id = type(a) == "table" and a.id
  if type(id) ~= "string" or #id < 1 or #id > ACH_ID_MAX or id:find("[^%w_]") then
    return nil, "achievement"
  end
  if a.v == nil then return ACH_LINE_PREFIX .. "G=" .. id .. "\n" end
  if not whole_in(a.v, 0, ACH_COUNT_MAX) then return nil, "count" end
  return string.format("%sC=%s V=%d\n", ACH_LINE_PREFIX, id, a.v)
end

-- {id} or {id, v}, or nil and the bad field.
local function parse_ach_line(line)
  if #line > ACH_LINE_MAX then return nil, "length" end
  if line:sub(-1) == "\r" then line = line:sub(1, -2) end
  local a
  local id = line:match("^A G=([%w_]+)$")
  if id then
    a = { id = id }
  else
    local cid, v = line:match("^A C=([%w_]+) V=(%d+)$")
    if not cid then return nil, "format" end
    if #v > ACH_COUNT_DIGITS_MAX then return nil, "count" end
    a = { id = cid, v = tonumber(v) }
  end
  local again, why = make_ach_line(a)
  if not again then return nil, why end
  return a
end

-- TASK-715: the GEM line of a purse, or nil and the bad field. One checker
-- for the writer and the reader.
local function make_gem_line(gems)
  if not whole_in(gems, 0, GEMS_MAX) then return nil, "gems" end
  return string.format("%s%d U=%s\n", GEM_LINE_PREFIX, gems, RULESET_OKR)
end

-- The BAG line of a bag as it is (every entry a catalog item, count 0 to
-- BAG_COUNT_MAX; 0 is no entry), or nil and the bad field.
local function make_bag_line(bag)
  local clean, dropped = clean_bag(bag)
  if not clean then return nil, "bag" end
  if dropped > 0 then return nil, "item" end
  local keys = {}
  for k in pairs(clean) do keys[#keys + 1] = k end
  table.sort(keys)
  for i, k in ipairs(keys) do keys[i] = string.format("%s:%d", k, clean[k]) end
  return string.format("%s%s U=%s\n", BAG_LINE_PREFIX, table.concat(keys, ","), RULESET_OKR)
end

-- {gems = n} or {bag = t}, or nil and the bad field. Numbers by digit
-- pattern only (never a bare tonumber: no inf, nan, sign or exponent). U
-- must be okr: a Classic line is never read.
local function parse_shop_line(line)
  if #line > SHOP_LINE_MAX then return nil, "length" end
  if line:sub(-1) == "\r" then line = line:sub(1, -2) end
  local g, gu = line:match("^GEM=(%d+) U=(%l+)$")
  if g then
    if gu ~= RULESET_OKR then return nil, "ruleset" end
    if #g > GEMS_DIGITS_MAX then return nil, "gems" end
    local again, why = make_gem_line(tonumber(g))
    if not again then return nil, why end
    return { gems = tonumber(g) }
  end
  local body, bu = line:match("^BAG=([%w_:,]*) U=(%l+)$")
  if not body then return nil, "format" end
  if bu ~= RULESET_OKR then return nil, "ruleset" end
  local bag, n = {}, 0
  if body ~= "" then
    for part in (body .. ","):gmatch("([^,]*),") do
      local k, v = part:match("^([%w_]+):(%d+)$")
      n = n + 1
      if not k or #v > BAG_COUNT_DIGITS_MAX then return nil, "count" end
      if n > BAG_KEYS_MAX or bag[k] ~= nil then return nil, "bag" end
      bag[k] = tonumber(v)
    end
  end
  local again, why = make_bag_line(bag)
  if not again then return nil, why end
  return { bag = (clean_bag(bag)) }
end

-- Every complete line of the text: entries, bad count. A plain find per
-- line keeps this linear, also for text with no newline at all. known,
-- limits (TASK-698, optional): another game's checks (record_fields_ok).
-- TASK-715: and shop = {lines, gems, bag}, the last valid GEM and BAG lines.
local function parse_record(text, known, limits)
  local entries, bad, n, skills, achs = {}, 0, 0, {}, {}
  local shop = { lines = 0 }
  local function bad_line(what)
    bad = bad + 1
    if bad <= BAD_LINE_LOG_FIRST then log.error("Co-op record line %d: bad %s", n, what) end
  end
  local pos, len = 1, #text
  while pos <= len do
    if n >= RECORD_MAX_LINES then
      log.error("Co-op record: only the first %d lines read", RECORD_MAX_LINES)
      break
    end
    n = n + 1
    local nl = text:find("\n", pos, true)
    if not nl then
      bad_line("end (no newline)")
      break
    end
    local line = text:sub(pos, nl - 1)
    if line:sub(1, #SKILL_LINE_PREFIX) == SKILL_LINE_PREFIX then
      local k, kwhy = parse_skills_line(line, known)
      if k then skills[#skills + 1] = k else bad_line(kwhy) end
    elseif line:sub(1, #ACH_LINE_PREFIX) == ACH_LINE_PREFIX then
      local a, awhy = parse_ach_line(line)
      if a then achs[#achs + 1] = a else bad_line(awhy) end
    elseif line:sub(1, #GEM_LINE_PREFIX) == GEM_LINE_PREFIX
        or line:sub(1, #BAG_LINE_PREFIX) == BAG_LINE_PREFIX then
      local s, swhy = parse_shop_line(line)
      if s then
        shop.lines = shop.lines + 1
        if s.gems ~= nil then shop.gems = s.gems else shop.bag = s.bag end
      else
        bad_line(swhy)
      end
    else
      local f, why = parse_record_line(line, known, limits)
      if f then entries[#entries + 1] = f else bad_line(why) end
    end
    pos = nl + 1
  end
  if bad > BAD_LINE_LOG_FIRST then
    log.error("Co-op record: %d bad lines skipped in all", bad)
  end
  return entries, bad, skills, achs, shop
end

-- TASK-455 fix 2 (B): campaign c's session record name ("_krf" / "_kro"
-- before ".txt", as file_names gives it while c runs), from any format.
-- TASK-480: fuse_switch is required here (its load is data only), as
-- nothing else loads it before the session's first campaign switch.
local function record_of(c)
  local ok, sw = pcall(require, "mod.coop.fuse_switch")
  if not ok then sw = nil end
  local rally = type(sw) == "table" and type(sw.RALLY_NAMES) == "table" and sw.RALLY_NAMES[c]
  local tag = type(rally) == "string" and rally:match("^rally_(kr[fo])$") or nil
  local names = tag and file_names() or nil
  if not names then return nil end
  local base = names.record:gsub("_kr[fo]%.txt$", ".txt")
  return base:sub(1, -5) .. "_" .. tag .. ".txt"
end

-- TASK-698: campaign c's record from any format, KR1's too (record_of has
-- rally games only): the record name with no "_krf" / "_kro".
local HOME_CAMPAIGN = "kr1"
local function record_name_for(c)
  if c ~= HOME_CAMPAIGN then return record_of(c) end
  local names = file_names()
  return names and (names.record:gsub("_kr[fo]%.txt$", ".txt")) or nil
end

-- TASK-698: the hero check of campaign c's record when c is not running
-- (page_skills' rule): KR1's fixed roster (hero_picks.kr1_hero), else a
-- hero whose home game is c (xgame_heroes.home_game).
local function hero_of(c)
  return function(h)
    if c == HOME_CAMPAIGN then
      local hp = package.loaded["mod.coop.hero_picks"]
      return type(hp) == "table" and type(hp.kr1_hero) == "function" and hp.kr1_hero(h) == true
    end
    local xh = package.loaded["mod.content.xgame_heroes"]
    if type(xh) ~= "table" or type(xh.home_game) ~= "function" then return false end
    local ok, g = pcall(xh.home_game, h)
    return ok and g == c
  end
end

local function any_hero() return true end

-- TASK-698 BUG-3: the ranks campaign c's record holds and its save may not
-- yet ({[hero] = {[skill] = rank}}, the last K line per skill wins, as the
-- merge sets them; empty when there is none). Only the line shape is
-- checked (the record is c's own). Quiet: hero_picks.own_home reads it.
function M.pending_skills(c)
  local out = {}
  local name = record_name_for(c)
  if not name or not file_exists(name) then return out end
  local text = read_file(name, RECORD_MAX_BYTES)
  if not text then return out end
  local n = 0
  for line in text:gmatch("([^\n]*)\n") do
    n = n + 1
    if n > RECORD_MAX_LINES then break end
    if line:sub(1, #SKILL_LINE_PREFIX) == SKILL_LINE_PREFIX then
      local k = parse_skills_line(line, any_hero)
      if k then
        local have = out[k.hero] or {}
        out[k.hero] = have
        for skill, rank in pairs(k.skills) do have[skill] = rank end
      end
    end
  end
  return out
end

-- B: the highest xp per hero in campaign c's record not applied yet
-- ({[hero] = xp}; empty when there is none). Only the line shape, hero and
-- xp are checked: c may not be the running game, whose hero list and level
-- count the full check reads; the apply checks every line in c. Quiet
-- (hero_picks' send ahead reads it every 2 s). w26b-03 bug 3: KR1's record
-- too (record_name_for, as pending_skills), so a joiner's KR1 room counts it.
function M.pending_xp(c)
  local out = {}
  local name = record_name_for(c)
  if not name or not file_exists(name) then return out end
  local text = read_file(name, RECORD_MAX_BYTES)
  if not text then return out end
  local n = 0
  for line in text:gmatch("([^\n]*)\n") do
    n = n + 1
    if n > RECORD_MAX_LINES then break end
    if #line <= RECORD_MAX_LINE then
      -- TASK-712 R18: okr lines only; a Classic line's xp is never this xp.
      local _, _, _, _, _, h, x, u = match_record_line((line:gsub("\r$", "")))
      if u ~= RULESET_OKR then h = nil end
      local xp = tonumber(x)
      if h and h ~= NO_HERO and #h <= HERO_NAME_MAX and #x <= XP_DIGITS_MAX
          and xp <= XP_MAX and xp > (out[h] or 0) then
        out[h] = xp
      end
    end
  end
  return out
end

--------------------------------------------------------------------------------
-- Merge (design rule 5): max only, whole numbers only
--------------------------------------------------------------------------------

-- "changed", "same" or "skip" (the slot holds something else there).
local function max_into(t, key, value)
  local old = t[key]
  if old == nil then
    t[key] = value
    return "changed"
  end
  if type(old) ~= "number" or old ~= old or old == math.huge or old == -math.huge then
    return "skip"
  end
  if value > old then
    t[key] = value
    return "changed"
  end
  return "same"
end

-- A won line: into levels[L] when that level is there, else into coop_won[L]
-- (design item 6; the map section below draws and merges it). The next
-- level opens at the next map init (U.unlock_next_levels_in_ranges,
-- screen_map.lua:292), as after a solo win; mode 1 is the campaign
-- difficulty flags and the unlock need (screen_map.lua:277, :1577;
-- utils.lua:1213).
local function merge_win(data, f, count)
  local level = type(data.levels) == "table" and data.levels[f.level]
  if level == nil then
    if data.coop_won == nil then data.coop_won = {} end
    if type(data.coop_won) ~= "table" then return count("skip") end
    level = data.coop_won[f.level]
    if level == nil then
      level = {}
      data.coop_won[f.level] = level
      count("changed")
    end
  end
  if type(level) ~= "table" then return count("skip") end
  if f.mode == MODE_CAMPAIGN then count(max_into(level, "stars", f.stars)) end
  count(max_into(level, f.mode, f.difficulty))
end

-- TASK-712: true for a Classic Co-op line; a line with no ruleset is okr.
local function classic_line(f)
  return f.ruleset ~= nil and f.ruleset == RULESET_CLASSIC
end

-- data[key] as a table (made when missing), or nil when it holds something else.
local function own_table(data, key)
  if data[key] == nil then data[key] = {} end
  return type(data[key]) == "table" and data[key] or nil
end

-- TASK-712 R15/R18: a Classic Co-op line into its own keys only, by the same
-- max rules: a won line into coop_classic_won[L] (stars, [mode] =
-- difficulty), the hero's xp into coop_classic_xp[hero]. Nothing the map,
-- the star count, the unlocks or the hero room read (levels, coop_won,
-- heroes.status) changes, and no okr line reaches these keys.
local function merge_classic(data, f, count)
  if f.hero ~= NO_HERO then
    local xps = own_table(data, CLASSIC_XP_KEY)
    if xps then count(max_into(xps, f.hero, f.xp)) else count("skip") end
  end
  if f.result ~= "won" then return end
  local won = own_table(data, CLASSIC_WON_KEY)
  if not won then return count("skip") end
  local level = won[f.level]
  if level == nil then
    level = {}
    won[f.level] = level
    count("changed")
  end
  if type(level) ~= "table" then return count("skip") end
  if f.mode == MODE_CAMPAIGN then count(max_into(level, "stars", f.stars)) end
  count(max_into(level, f.mode, f.difficulty))
end

-- TASK-702 R1 (owner, 2026-12-22): every save a record merges into is one the
-- mod manages (slot 9, a rally save), and there KR1 heroes keep their xp as
-- Frontiers and Origins heroes do, whatever GS.hero_xp_ephemeral says now
-- (TASK-399 took none in KR1).
local function hero_xp_kept()
  return true
end

-- other (TASK-698 BUG-2, optional): {xp_kept} of a game that is not running,
-- whose save this merges into (flush_record); no borrow lines then.
local function merge_entries(data, entries, other)
  local changed, skipped = 0, 0
  local function count(r)
    if r == "changed" then changed = changed + 1 elseif r == "skip" then skipped = skipped + 1 end
  end
  local xp_kept = hero_xp_kept()
  if other then xp_kept = other.xp_kept == true end
  local raised = {}   -- B: [hero] = xp before this apply
  for _, f in ipairs(entries) do
    if classic_line(f) then
      merge_classic(data, f, count)
    elseif f.hero ~= NO_HERO and xp_kept then
      local status = type(data.heroes.status) == "table" and data.heroes.status[f.hero]
      local old = type(status) == "table" and status.xp or nil
      if type(status) == "table" then
        local r = max_into(status, "xp", f.xp)
        if r == "changed" and raised[f.hero] == nil then raised[f.hero] = old or 0 end
        count(r)
      else
        count("skip")
      end
    end
    if f.result == "won" and not classic_line(f) then merge_win(data, f, count) end
  end
  -- B (TASK-455 fix 2): a hero this save has locked got xp (a borrow); the
  -- apply writes no unlock, only the won levels above.
  local hp = package.loaded["mod.coop.hero_picks"]
  if other or not (type(hp) == "table" and type(hp.BORROW_GAMES) == "table"
      and hp.BORROW_GAMES[hp.running()]) then
    return changed, skipped
  end
  local opened = type(data.levels) == "table" and #data.levels or 0
  local heroes = {}
  for name in pairs(raised) do heroes[#heroes + 1] = name end
  table.sort(heroes)
  for _, name in ipairs(heroes) do
    if not hp.unlocked(name, opened) then
      log.info("BORROW APPLY %s xp=%s->%s unlocked=false", name, tostring(raised[name]),
        tostring(data.heroes.status[name].xp))
    end
  end
  return changed, skipped
end

-- TASK-477 L3: K lines in order, so a hero's last line wins (a reset lowers
-- ranks). Only a skill the save already holds for that hero is set: the map
-- reads every key there as a skill of the hero (screen_map.lua:130-140).
-- TASK-702: one of KR1's 3 trait keys (hero_save.KR1_TRAITS) for a KR1 hero
-- whose save holds its first signature skill: KR1's own status has only the
-- two signatures until the KR1 room first writes the 5 (kr1_skill_save).
-- W25B-03: in KR1's own save (kr1) any of the hero's 5 keys, whatever the
-- save holds: a vanilla KR1 status has skills {} (slot_template.lua). Any
-- other key stays skipped; parse_skills_line already caps ranks at 0..3.
local function kr1_trait(hero, have, skill, kr1)
  local sig = hero_save.KR1_SIGNATURES[hero]
  if type(sig) ~= "table" then return false end
  if kr1 and (skill == sig[1] or skill == sig[2]) then return true end
  if not kr1 and type(have[sig[1]]) ~= "number" then return false end
  for _, key in ipairs(hero_save.KR1_TRAITS) do
    if key == skill then return true end
  end
  return false
end

-- kr1: data is KR1's own save (W25B-03).
local function merge_skills(data, lines, kr1)
  local changed, skipped = 0, 0
  local status = type(data.heroes.status) == "table" and data.heroes.status or {}
  for _, k in ipairs(lines) do
    local st = status[k.hero]
    local have = type(st) == "table" and type(st.skills) == "table" and st.skills or nil
    for skill, rank in pairs(k.skills) do
      if have and have[skill] == nil and kr1_trait(k.hero, have, skill, kr1) then
        have[skill] = 0
      end
      if not have or type(have[skill]) ~= "number" then
        skipped = skipped + 1
      elseif have[skill] ~= rank then
        have[skill] = rank
        changed = changed + 1
      end
    end
  end
  return changed, skipped
end

-- TASK-706: A lines into the save's achievements (got stays got) and
-- achievement_counters (max), the tables A:load reads (achievements.lua:45-46).
local function merge_ach(data, lines)
  local changed, skipped = 0, 0
  for _, a in ipairs(lines) do
    local key = a.v == nil and "achievements" or "achievement_counters"
    if data[key] == nil then data[key] = {} end
    local t = data[key]
    if type(t) ~= "table" then
      skipped = skipped + 1
    elseif a.v == nil then
      if t[a.id] == nil or t[a.id] == false then
        t[a.id] = true
        changed = changed + 1
      elseif t[a.id] ~= true then
        skipped = skipped + 1
      end
    else
      local r = max_into(t, a.id, a.v)
      if r == "changed" then changed = changed + 1 elseif r == "skip" then skipped = skipped + 1 end
    end
  end
  return changed, skipped
end

-- TASK-715 SH-R12: the record's last GEM and BAG lines set coop_gems and
-- coop_bag (absolute: a record applied twice, or again after a crash before
-- its delete, gives the same values), checked again just before they enter
-- the table. changed, skipped.
local function merge_shop(data, shop)
  local changed, skipped = 0, 0
  if type(shop) ~= "table" then return 0, 0 end
  if shop.gems ~= nil then
    if not whole_in(shop.gems, 0, GEMS_MAX) then
      skipped = skipped + 1
    elseif data[GEMS_KEY] ~= shop.gems then
      data[GEMS_KEY] = shop.gems
      changed = changed + 1
    end
  end
  if shop.bag ~= nil then
    local bag, dropped = clean_bag(shop.bag)
    local old = data[BAG_KEY]
    local same = type(old) == "table"
    if bag and same then
      for k, v in pairs(old) do same = same and bag[k] == v end
      for k, v in pairs(bag) do same = same and old[k] == v end
    end
    if not bag or dropped > 0 then
      skipped = skipped + 1
    elseif not same then
      data[BAG_KEY] = bag
      changed = changed + 1
    end
  end
  return changed, skipped
end

--------------------------------------------------------------------------------
-- Apply (design rule 4)
--------------------------------------------------------------------------------

local function remove_record(name)
  local ok, removed = fs_call("remove", name)
  if not ok or not removed then log.error("Co-op record could not be deleted") end
end

-- Lines applied, or nil when the record is kept for the next try.
local function apply_record_now()
  local storage = get_storage()
  local names = file_names()
  if not storage or not names then return nil end
  if not file_exists(names.record) then return 0 end
  local size = file_size(names.record)
  local text = read_file(names.record, RECORD_MAX_BYTES)
  if not text then
    log.debug("Co-op record not readable")
    return nil
  end
  if size and size > RECORD_MAX_BYTES then
    log.error("Co-op record is %d bytes; only the first %d read", size, RECORD_MAX_BYTES)
  end
  local entries, bad, skill_lines, ach_lines, shop = parse_record(text)
  if #entries == 0 and #skill_lines == 0 and #ach_lines == 0 then
    if shop.lines == 0 then   -- TASK-715: GEM / BAG lines alone are applied too
      remove_record(names.record)
      log.info("Co-op record: nothing to apply (%d bad lines)", bad)
      return 0
    end
  end
  if not install_sink() then return nil end
  local slot_name = storage:get_slot_name(M.COOP_SLOT_IDX)
  if not file_exists(slot_name) then
    local ok, made = through_door({ create = true }, storage.create_slot, storage, M.COOP_SLOT_IDX)
    if not (ok and made) then
      log.error("Co-op save could not be created; the record is kept")
      return nil
    end
  end
  -- TASK-455 r3 (S455r2-1, N-r2-1): the file itself. fuse_switch's wrapper
  -- ignores force and hands a joiner with no save of its own the memory slot:
  -- the joined session's table, with the host's opened levels in it and the
  -- record already merged (TASK-477 r1 item 3), so a merge there changes
  -- nothing and the record is lost. The original under that wrapper may be
  -- the one from before the slot check, so the check runs here too.
  local read_slot = storage._mp_fuse_original_load_slot or storage.load_slot
  local data = read_slot(storage, M.COOP_SLOT_IDX, true)
  if not profile.is_kr1() then check_slot(data) end
  if type(data) ~= "table" or type(data.levels) ~= "table"
      or type(data.upgrades) ~= "table" or type(data.heroes) ~= "table" then
    log.error("Co-op save could not be read; the record is kept")
    return nil
  end
  local heroes_before = hero_save.snapshot(data.heroes.status)
  local changed, skipped = merge_entries(data, entries)
  local s_changed, s_skipped = merge_skills(data, skill_lines, profile.is_kr1())
  local a_changed, a_skipped = merge_ach(data, ach_lines)
  local g_changed, g_skipped = merge_shop(data, shop)
  changed, skipped = changed + s_changed + a_changed, skipped + s_skipped + a_skipped
  changed, skipped = changed + g_changed, skipped + g_skipped
  if changed > 0 then
    local ok, saved = through_door({ data = data }, storage.save_slot, storage, data,
      M.COOP_SLOT_IDX, true)
    if not (ok and saved) then
      log.error("Co-op save not written; the record is kept")
      return nil
    end
  end
  remove_record(names.record)
  M._stars = nil
  log.info("Co-op record applied: %d lines, %d changes, %d bad, %d skipped",
    #entries + #skill_lines + #ach_lines + shop.lines, changed, bad, skipped)
  if #ach_lines > 0 then
    log.info("[ACHIEVE] record: %d achievement lines, %d changes into the save", #ach_lines,
      a_changed)
  end
  if shop.lines > 0 then
    log.info("[SHOP_SAVE] record: %d lines, GEM=%s, %d changes into the save", shop.lines,
      tostring(data[GEMS_KEY]), g_changed)
  end
  -- TASK-477: HERO SAVE per hero the record changed (P0: outside a session).
  local ls = M._lockstep
  hero_save.log_changes(heroes_before, data.heroes.status,
    type(ls) == "table" and ls.local_player_id or 0)
  return #entries + #skill_lines + #ach_lines + shop.lines
end

local function apply_record()
  M._applying = true
  local ok, result = pcall(apply_record_now)
  M._applying = false
  M._door = nil
  if not ok then
    log.error("Co-op record apply failed: %s", tostring(result):sub(1, 120))
    return nil
  end
  return result
end

--------------------------------------------------------------------------------
-- The other games' records (TASK-698 BUG-2)
--------------------------------------------------------------------------------
-- apply_record takes the running game's record only, as its lines are
-- checked against the loaded game. A joiner whose sessions end elsewhere
-- (a joiner-only friend: always on KR1) would keep the Frontiers and Origins
-- records until it enters that game alone, while they grow to the 64 KB cap
-- (append_line). So the session end and the startup apply flush every other
-- game's record into that game's own save file (hero_picks.save_name; the
-- slot functions run on the loaded game's format only, so load_lua /
-- write_lua, as page_save), with the hero checked against that game's roster
-- (hero_of) and the bounds any game's record line has (OTHER_LIMITS). With
-- no save of that game yet, the record is compacted instead: one line per
-- won level and mode, per hero's xp and per hero's ranks, merged by the same
-- max and last-rank rules, so applying it later gives the same save and it
-- stays far below the cap. A record with a line not readable here is left as
-- it is (that game's own apply reads it).
-- game_profile LEVEL_LIMIT and DIFFICULTY_LIMIT: the bounds of any game's line.
local OTHER_LIMITS = { last_level = 99, max_difficulty = 9 }
local CAMPAIGNS = { "kr1", "kr2", "kr3" }
-- Every game's rally save keeps hero xp (TASK-702 R1 for KR1, hero_xp_kept).
local XP_KEPT = { kr1 = true, kr2 = true, kr3 = true }
local LEVEL_KEY_SCALE = 10   -- won line key: level * 10 + mode (MODE_MAX < 10)

local function sorted_keys(t)
  local keys = {}
  for k in pairs(t) do keys[#keys + 1] = k end
  table.sort(keys)
  return keys
end

-- The compacted text of a record's lines, or nil and the bad field.
-- TASK-715: shop (parse_record's): its last GEM and BAG lines.
local function compact_text(entries, skill_lines, known, ach_lines, shop)
  -- TASK-712 R15: wins and xp per ruleset, so compacting never merges the two.
  local by_rs, ranks, got, counts = {}, {}, {}, {}
  for _, rs in ipairs(RULESET_ORDER) do by_rs[rs] = { wins = {}, xps = {} } end
  for _, f in ipairs(entries) do
    local b = by_rs[classic_line(f) and RULESET_CLASSIC or RULESET_OKR]
    local wins, xps = b.wins, b.xps
    if f.hero ~= NO_HERO and f.xp > (xps[f.hero] or -1) then xps[f.hero] = f.xp end
    if f.result == "won" then
      local key = f.level * LEVEL_KEY_SCALE + f.mode
      local w = wins[key] or { level = f.level, mode = f.mode, stars = 0, difficulty = 1 }
      wins[key] = w
      w.stars = math.max(w.stars, f.stars)
      w.difficulty = math.max(w.difficulty, f.difficulty)
    end
  end
  for _, k in ipairs(skill_lines) do
    local have = ranks[k.hero] or {}
    ranks[k.hero] = have
    for skill, rank in pairs(k.skills) do have[skill] = rank end
  end
  local out = {}
  local function add(line, bad)
    if not line then return false, bad end
    out[#out + 1] = line
    return true
  end
  for _, rs in ipairs(RULESET_ORDER) do
    local wins, xps = by_rs[rs].wins, by_rs[rs].xps
    for _, key in ipairs(sorted_keys(wins)) do
      local w = wins[key]
      local ok, bad = add(make_record_line({ level = w.level, mode = w.mode, result = "won",
        stars = w.stars, difficulty = w.difficulty, hero = NO_HERO, xp = 0, ruleset = rs },
        known, OTHER_LIMITS))
      if not ok then return nil, bad end
    end
    for _, h in ipairs(sorted_keys(xps)) do
      local ok, bad = add(make_record_line({ level = 1, mode = MODE_CAMPAIGN, result = "quit",
        stars = 0, difficulty = 1, hero = h, xp = xps[h], ruleset = rs }, known, OTHER_LIMITS))
      if not ok then return nil, bad end
    end
  end
  for _, h in ipairs(sorted_keys(ranks)) do
    local chunk, n = {}, 0
    for _, skill in ipairs(sorted_keys(ranks[h])) do
      chunk[skill], n = ranks[h][skill], n + 1
      if n == SKILLS_PER_LINE_MAX then
        local ok, bad = add(make_skills_line(h, chunk, known))
        if not ok then return nil, bad end
        chunk, n = {}, 0
      end
    end
    if n > 0 then
      local ok, bad = add(make_skills_line(h, chunk, known))
      if not ok then return nil, bad end
    end
  end
  -- TASK-706: one A line per achievement got and per counter (its max).
  for _, a in ipairs(ach_lines or {}) do
    if a.v == nil then got[a.id] = true elseif a.v > (counts[a.id] or -1) then counts[a.id] = a.v end
  end
  for _, id in ipairs(sorted_keys(got)) do
    local ok, bad = add(make_ach_line({ id = id }))
    if not ok then return nil, bad end
  end
  for _, id in ipairs(sorted_keys(counts)) do
    local ok, bad = add(make_ach_line({ id = id, v = counts[id] }))
    if not ok then return nil, bad end
  end
  if type(shop) == "table" and shop.gems ~= nil then
    local ok, bad = add(make_gem_line(shop.gems))
    if not ok then return nil, bad end
  end
  if type(shop) == "table" and shop.bag ~= nil then
    local ok, bad = add(make_bag_line(shop.bag))
    if not ok then return nil, bad end
  end
  return table.concat(out)
end

-- Campaign c's record (c not running) into its save: lines flushed, 0 when
-- there was nothing, nil when the record is kept (also when compacted).
local function flush_record(c, storage, hp)
  local rec = record_name_for(c)
  if type(rec) ~= "string" or not file_exists(rec) then return 0 end
  local size = file_size(rec)
  local text = read_file(rec, RECORD_MAX_BYTES)
  if not text or (size and size > RECORD_MAX_BYTES) then
    log.info("Co-op record of %s kept: not readable whole here", c)
    return nil
  end
  local known = hero_of(c)
  local entries, bad, skill_lines, ach_lines, shop = parse_record(text, known, OTHER_LIMITS)
  if bad > 0 then
    log.info("Co-op record of %s kept for its own apply: %d lines not readable here", c, bad)
    return nil
  end
  local n = #entries + #skill_lines + #ach_lines + shop.lines
  if n == 0 then
    remove_record(rec)
    return 0
  end
  local save = hp.save_name(c)
  if type(save) ~= "string" or not file_exists(save) then
    local compact, why = compact_text(entries, skill_lines, known, ach_lines, shop)
    if not compact then
      log.error("Co-op record of %s kept as it is: bad %s", c, tostring(why))
    elseif #compact < #text then
      local ok, written = fs_call("write", rec, compact)
      if ok and written then
        log.info("Co-op record of %s compacted (no save of that game yet): %d -> %d bytes", c,
          #text, #compact)
      else
        log.error("Co-op record of %s: compacted text not written", c)
      end
    end
    return nil
  end
  local lok, data = pcall(storage.load_lua, storage, save, true)
  if not lok or type(data) ~= "table" or type(data.levels) ~= "table"
      or type(data.heroes) ~= "table" then
    log.error("Co-op record of %s kept: its save could not be read", c)
    return nil
  end
  local changed = merge_entries(data, entries, { xp_kept = XP_KEPT[c] })
  changed = changed + merge_skills(data, skill_lines, c == HOME_CAMPAIGN)
  changed = changed + merge_ach(data, ach_lines)
  changed = changed + merge_shop(data, shop)
  if changed > 0 then
    clean_shop_keys(data)   -- TASK-715: write_lua passes no sink
    local ok, written = pcall(storage.write_lua, storage, save, data)
    if not ok or not written then
      log.error("Co-op record of %s kept: its save was not written", c)
      return nil
    end
  end
  remove_record(rec)
  log.info("Co-op record of %s flushed into its save: %d lines, %d changes", c, n, changed)
  return n
end

-- Every record of a game that is not running (the session end, the startup
-- apply): lines flushed. Needs hero_picks (save_name, running); without it
-- the records wait, as before.
local function flush_other_records()
  local storage = get_storage()
  local hp = package.loaded["mod.coop.hero_picks"]
  if type(storage) ~= "table" or type(storage.load_lua) ~= "function"
      or type(storage.write_lua) ~= "function" or type(hp) ~= "table"
      or type(hp.save_name) ~= "function" or type(hp.running) ~= "function" then
    return 0
  end
  local running, n = hp.running(), 0
  for _, c in ipairs(CAMPAIGNS) do
    if c ~= running then
      local ok, r = pcall(flush_record, c, storage, hp)
      if not ok then
        log.error("Co-op record of %s not flushed: %s", c, tostring(r):sub(1, 120))
      elseif r then
        n = n + r
      end
    end
  end
  return n
end

-- TASK-698 BUG-1: a joiner with no save of its own for the game it is on
-- plays fuse_switch's memory slot (the session's table, the host's opened
-- levels in it). The session end takes it back once the apply is done, so
-- every later load_slot reads the file: the apply wrote it, or, with nothing
-- to apply, it is created now as a solo entry would (fuse_switch open_rally:
-- the template, the memory slot's difficulty), through the one-save door.
local function release_memory_slot(storage)
  local sw = package.loaded["mod.coop.fuse_switch"]
  if type(sw) ~= "table" or type(sw.end_memory_slot) ~= "function" then return nil end
  local mem = sw.end_memory_slot()
  if type(mem) ~= "table" or storage.SLOT_FILE_FMT ~= mem.fmt then return nil end
  if storage:load_slot(M.COOP_SLOT_IDX) ~= nil then
    log.info("Co-op session end: memory slot released (save file read)")
    return "file"
  end
  local ok, made = through_door({ create = true }, storage.create_slot, storage, M.COOP_SLOT_IDX)
  if not (ok and type(made) == "table") then
    log.error("Co-op session end: memory slot released, no save file created")
    return nil
  end
  local diff = type(mem.data) == "table" and mem.data.difficulty or nil
  if diff ~= nil and made.difficulty ~= diff then
    made.difficulty = diff
    local sok, saved = through_door({ data = made }, storage.save_slot, storage, made,
      M.COOP_SLOT_IDX, true)
    if not (sok and saved) then
      log.error("Co-op session end: new save's difficulty not written")
    end
  end
  log.info("Co-op session end: memory slot released (save file created, difficulty %s)",
    tostring(diff))
  return "created"
end

--------------------------------------------------------------------------------
-- Co-op wins on the map (design item 6, TASK-146)
--------------------------------------------------------------------------------
-- coop_won[L] is a co-op win of a level `levels` does not hold (merge_win).
-- Nothing of it is written into `levels` until the player's own progress
-- opens L, so `#levels` (hero locks, 4th difficulty, START HERE) stays the
-- player's own:
--   stars     U.count_stars adds the coop_won-only entries (utils.lua:1121)
--   reaching  map init's unlock pass (screen_map.lua:292) merges a coop_won
--             entry into its level once that level is open, then runs again
--   solo win  a last_victory on a coop_won level max-merges into coop_won
--             before map init drops it (screen_map.lua:247-250)
--   drawing   MapView:show_flags reads user_data.levels once (:1519) and its
--             first pass runs at once (hump Timer:script), so a copy holding
--             the coop_won flags is swapped in for that call only; the road
--             into a coop_won-only flag is hidden again after it

local function get_screen_map()
  return package.loaded["all-desktop.screen_map"] or package.loaded["screen_map"]
end

-- The steps that write: on the co-op slot, not while joined (the sink
-- refuses every save then, and the session record is the path).
local function map_rules_on()
  return M.is_on_coop_slot() and M._save_state ~= "joined"
end

-- coop_won[idx] when it is a table and `levels` has no idx, else nil.
local function coop_only(levels, coop_won, idx)
  local w = coop_won[idx]
  if type(w) == "table" and levels[idx] == nil then return w end
  return nil
end

-- The game's star count plus the coop_won-only entries, by its own rule
-- (stars, +1 per heroic and iron mark). Only slot 9 holds coop_won.
local function count_with_coop_won(U, slot)
  local count = U._mp_original_count_stars or U.count_stars
  local total, heroic, iron = count(slot)
  local cw = type(slot) == "table" and slot.coop_won or nil
  if type(cw) ~= "table" or type(slot.levels) ~= "table" then return total, heroic, iron end
  total, heroic, iron = total or 0, heroic or 0, iron or 0
  for idx = 1, profile.last_level() do
    local w = coop_only(slot.levels, cw, idx)
    if w then
      local h = whole_in(w[MODE_HEROIC], 1, profile.max_difficulty()) and 1 or 0
      local i = whole_in(w[MODE_IRON], 1, profile.max_difficulty()) and 1 or 0
      local s = whole_in(w.stars, 0, STARS_MAX) and w.stars or 0
      total, heroic, iron = total + s + h + i, heroic + h, iron + i
    end
  end
  return total, heroic, iron
end

-- A merged level draws as a beaten flag, not as this visit's new flag; the
-- next unlock pass picks the next new level (screen_map.lua:1731, :1747).
local function drop_from_unlocks(unlock_data, idx)
  if type(unlock_data) ~= "table" then return end
  local list = unlock_data.unlocked_levels
  if type(list) == "table" then
    for i = #list, 1, -1 do
      if list[i] == idx then table.remove(list, i) end
    end
  end
  if unlock_data.new_level == idx then unlock_data.new_level = nil end
end

-- Every coop_won entry whose level is open now merges into it by max and
-- leaves coop_won. Returns how many merged.
local function merge_reached(levels, cw, unlock_data)
  local merged = 0
  for idx = 1, profile.last_level() do
    local level, w = levels[idx], cw[idx]
    if type(level) == "table" and type(w) == "table" then
      if whole_in(w.stars, 0, STARS_MAX) then max_into(level, "stars", w.stars) end
      for mode = MODE_CAMPAIGN, MODE_MAX do
        if whole_in(w[mode], 1, profile.max_difficulty()) then max_into(level, mode, w[mode]) end
      end
      cw[idx] = nil
      drop_from_unlocks(unlock_data, idx)
      merged = merged + 1
      log.info("Co-op win of level %d merged: your own progress reached it", idx)
    end
  end
  return merged
end

-- After the game's unlock pass on the map's own levels (map init and the
-- debug key, screen_map.lua:292, :1013): merge, run the pass again so a
-- merged campaign win opens the next level, until nothing merges.
local function merge_after_unlock(unlock, unlock_data, levels, gs)
  local sm = get_screen_map()
  local ud = type(sm) == "table" and sm.user_data or nil
  if type(ud) ~= "table" or type(levels) ~= "table" or ud.levels ~= levels then return 0 end
  local cw = ud.coop_won
  if type(cw) ~= "table" or not map_rules_on() then return 0 end
  local total = 0
  for _ = 1, profile.last_level() do
    local n = merge_reached(levels, cw, unlock_data)
    if n == 0 then break end
    total = total + n
    unlock(unlock_data, levels, gs)
  end
  if total > 0 and next(cw) == nil then ud.coop_won = nil end
  return total
end

local function unlock_with_coop_won(U, unlock_data, levels, gs)
  local unlock = U._mp_original_unlock_next_levels_in_ranges
  local dirty = unlock(unlock_data, levels, gs)
  local ok, merged = pcall(merge_after_unlock, unlock, unlock_data, levels, gs)
  if not ok then
    log.error("Co-op wins not merged: %s", tostring(merged):sub(1, 120))
    return dirty
  end
  return dirty or merged > 0   -- true: the game saves the slot (screen_map.lua:293)
end

local function ignore_count() end

-- Before map init (screen_map.lua:244): a solo win on a level only coop_won
-- holds goes into coop_won, as the game merges a win into `levels`
-- (:252-278), and is saved; the star animation is skipped.
local function take_coop_won_victory()
  if not map_rules_on() then return end
  local storage = get_storage()
  local data = storage and storage:load_slot()   -- the table map init reads (:239)
  if type(data) ~= "table" or type(data.levels) ~= "table"
      or type(data.coop_won) ~= "table" then
    return
  end
  local v = data.last_victory
  if type(v) ~= "table" or not whole_in(v.level_idx, 1, profile.last_level())
      or not coop_only(data.levels, data.coop_won, v.level_idx) then
    return
  end
  local f = { level = v.level_idx, mode = v.level_mode, stars = v.stars,
    difficulty = v.level_difficulty }
  if not (whole_in(f.mode, 1, MODE_MAX) and whole_in(f.stars, 0, STARS_MAX)
      and whole_in(f.difficulty, 1, profile.max_difficulty())) then
    return
  end
  merge_win(data, f, ignore_count)
  data.last_victory = nil
  if not storage:save_slot(data) then
    log.error("Solo win of co-op level %d not saved", f.level)
    return
  end
  log.info("Solo win of co-op level %d kept (mode %d, stars %d)", f.level, f.mode, f.stars)
end

-- What the flag pass reads of a coop_won entry, whole values only: the pass
-- loops to `stars` (screen_map.lua:1580) and the panel shows [1..3] (security
-- S146-1).
local function clean_entry(w)
  local out = {}
  if whole_in(w.stars, 0, STARS_MAX) then out.stars = w.stars end
  for mode = MODE_CAMPAIGN, MODE_MAX do
    if whole_in(w[mode], 1, profile.max_difficulty()) then out[mode] = w[mode] end
  end
  return out
end

-- user_data, the drawing copy and the coop_won-only indexes, or nil.
local function overlay_levels()
  if not M.is_on_coop_slot() then return nil end
  local sm = get_screen_map()
  local ud = type(sm) == "table" and sm.user_data or nil
  if type(ud) ~= "table" or type(ud.levels) ~= "table" or type(ud.coop_won) ~= "table" then
    return nil
  end
  local copy, extra = {}, {}
  for k, level in pairs(ud.levels) do copy[k] = level end
  for idx = 1, profile.last_level() do
    local w = coop_only(ud.levels, ud.coop_won, idx)
    if w then
      copy[idx] = clean_entry(w)
      extra[#extra + 1] = idx
    end
  end
  if #extra == 0 then return nil end
  return ud, copy, extra
end

-- A coop_won-only flag stands alone: its trail would start at a level the
-- player has not opened (design item 6 allows hiding it). In KR1 the trail
-- into level N is the road deco with trigger_level N (map_data.lua:1976-2186,
-- `hidden = true` in its data), built per show_flags call by load_level_decos
-- (screen_map.lua:1516, keyed by trigger_level) and opened at once by the
-- first pass for every drawn level not in unlocked_levels (:1535-1537). It
-- goes back to hidden; the second pass opens only unlocked_levels (:1725), and
-- once merged the level opens its road as a beaten one. KR1's map_points has
-- no dots (`points` nil, :207), so point_groups stay empty there.
local function hide_coop_trails(view, extra)
  if type(view) ~= "table" then return end
  local groups, decos = view.point_groups, view.level_decos
  for _, idx in ipairs(extra) do
    local group = type(groups) == "table" and groups[idx] or nil
    if type(group) == "table" then
      for _, point in ipairs(group) do
        if type(point) == "table" then point.hidden = true end
      end
    end
    local deco = type(decos) == "table" and decos[idx] or nil
    if type(deco) == "table" and type(deco.view) == "table" then deco.view.hidden = true end
  end
end

local function show_flags_with_coop_won(cls, view, ...)
  local original = cls._mp_original_show_flags
  local ok, ud, copy, extra = pcall(overlay_levels)
  if not ok then
    log.error("Co-op flags not drawn: %s", tostring(ud):sub(1, 120))
    ud = nil
  end
  if not ud then return original(view, ...) end
  local real = ud.levels
  ud.levels = copy
  local drawn, err = pcall(original, view, ...)
  ud.levels = real   -- the saved table never holds the copy
  if not drawn then error(err, 0) end
  local hid, herr = pcall(hide_coop_trails, view, extra)
  if not hid then log.error("Co-op flag trails not hidden: %s", tostring(herr):sub(1, 120)) end
  log.debug("Map: %d co-op flags drawn", #extra)
end

-- Originals on the game objects, stored once; the wrappers are set again on
-- every call, so a reloaded copy of this file or of screen_map takes over.
local function install_map_hooks()
  local U = package.loaded["utils"]
  if type(U) == "table" then
    if type(U.count_stars) == "function" then
      if not U._mp_original_count_stars then U._mp_original_count_stars = U.count_stars end
      U.count_stars = function(slot) return count_with_coop_won(U, slot) end
    end
    if type(U.unlock_next_levels_in_ranges) == "function" then
      if not U._mp_original_unlock_next_levels_in_ranges then
        U._mp_original_unlock_next_levels_in_ranges = U.unlock_next_levels_in_ranges
      end
      U.unlock_next_levels_in_ranges = function(unlock_data, levels, gs)
        return unlock_with_coop_won(U, unlock_data, levels, gs)
      end
    end
  end
  local sm = get_screen_map()
  if type(sm) == "table" and type(sm.init) == "function" then
    if not sm._mp_original_init then sm._mp_original_init = sm.init end
    sm.init = function(self, ...)
      if M._classic_hold and close_classic_hold then
        local hok, herr = pcall(close_classic_hold)
        if not hok then
          log.error("[SAVE_RULESET] host Classic hold not closed: %s", tostring(herr):sub(1, 120))
        end
      end
      local ok, err = pcall(take_coop_won_victory)
      if not ok then log.error("Solo win on a co-op level: %s", tostring(err):sub(1, 120)) end
      return sm._mp_original_init(self, ...)
    end
  end
  local cls = rawget(_G, "MapView")   -- the game's global class (screen_map.lua:1082)
  if type(cls) == "table" and type(cls.show_flags) == "function" then
    if not cls._mp_original_show_flags then cls._mp_original_show_flags = cls.show_flags end
    cls.show_flags = function(view, ...) return show_flags_with_coop_won(cls, view, ...) end
  end
  -- The joiner's upgrades screen draws the host's levels (TASK-151).
  local ok, err = pcall(function() return require("mod.coop.upgrades_view").install() end)
  if not ok then log.error("Co-op upgrades screen hook: %s", tostring(err):sub(1, 120)) end
end

--------------------------------------------------------------------------------
-- Session end
--------------------------------------------------------------------------------

-- W15k-18 S18K-1: the game's achievement tables (all/achievements.lua A.ach
-- and the lifetime counters) still hold the joined session's values, and
-- A:save copies them into the slot table the "ended" rule lets through. They
-- are loaded from the slot file again, as the game's slot change does
-- (A:load, :40-48). No active slot or no slot file: A:save has nothing to
-- write into, and the next set_active_slot's "slot-changed" loads them
-- (storage.lua:323-338). Throws when A:load does.
local function reload_achievements(storage)
  local A = package.loaded["achievements"]
  if type(A) ~= "table" or type(A.load) ~= "function" then return "no module" end
  if storage.active_slot_idx == nil or storage:load_slot() == nil then return "no slot" end
  A:load()
  return "reloaded"
end

-- The cache drop runs whatever the apply returned (no record, setting off, no
-- valid line, unreadable record or slot). If it or the achievement reload
-- fails the side stays "joined" (saves refused) and the next screen change
-- tries again.
-- TASK-698: the other games' records are flushed (BUG-2), the caches of
-- every format dropped (BUG-5) and fuse_switch's memory slot taken back
-- (BUG-1) before the state is "ended".
local function end_now(reason)
  apply_record()
  local fok, ferr = pcall(flush_other_records)
  if not fok then
    log.error("Co-op session end: records not flushed: %s", tostring(ferr):sub(1, 120))
  end
  local storage = get_storage()
  local ok, dropped = pcall(drop_slot_caches, storage, true)
  if not (storage and ok and dropped) then
    M._end_pending = true
    log.error("Co-op session end: slot cache not cleared; slot saves stay refused")
    return
  end
  local rok, rerr = pcall(release_memory_slot, storage)
  if not rok then log.error("Co-op session end: memory slot: %s", tostring(rerr):sub(1, 120)) end
  local aok, ach = pcall(reload_achievements, storage)
  if not aok then
    M._end_pending = true
    log.error("Co-op session end: achievements not reloaded (%s); slot saves stay refused",
      tostring(ach):sub(1, 120))
    return
  end
  if ach == "reloaded" then
    log.info("Co-op session end: achievements reloaded from the slot")
  end
  M._save_state = "ended"
  M._end_pending = false
  M._append_capped = false
  log.info("Co-op session ended (%s): %d slot saves refused while joined",
    tostring(reason):sub(1, 40), M._refused)
  M._refused = 0
end

-- "map", "menu" (slots or title) or "busy" (a level, loading, or a change).
local function screen_place()
  local d = get_director()
  local ai = d and d.active_item
  if type(ai) ~= "table" or d.next_item_name ~= nil or d.queued_item ~= nil then
    return "busy"
  end
  if ai.item_name == "map" and not ai.done_callback_called then return "map" end
  if ai.item_name == "slots" or ai.item_name == "splash" then return "menu" end
  return "busy"
end

-- The map still shows the host's session; load it again from the co-op save
-- (screen_map:init reads load_slot(), all-desktop/screen_map.lua:239).
local function reload_map()
  local d = get_director()
  local sm = d and d.active_item
  if type(sm) == "table" and type(sm.done_callback) == "function" then
    local ok = pcall(sm.done_callback, { next_item_name = "map" })
    if not ok then log.error("Map reload after the co-op session failed") end
  end
end

function M.on_session_end(reason)
  if M._save_state ~= "joined" then return end
  local place = screen_place()
  if place == "busy" then
    M._end_pending = true
    log.info("Co-op session ended (%s); record applied at the next screen change",
      tostring(reason):sub(1, 40))
    return
  end
  end_now(reason)
  if place == "map" then reload_map() end
end

-- director-item-shown (all/director.lua:698, after the new item's init): an
-- end that arrived while a screen was loading runs now on the map or a menu
-- (the map reloads); in a level it stays pending until the level is left.
local function on_item_shown()
  if M._save_state == "joined" and M._end_pending and screen_place() ~= "busy" then
    M.on_session_end("pending")
  end
end

-- director:queue_load_item_named (all/director.lua:370): every screen change.
local function on_screen_change(name)
  if M._save_state ~= "joined" then return end
  if M._end_pending or not lockstep_enabled() then
    end_now("screen change")
  elseif name == "slots" or name == "splash" then
    apply_record()   -- still connected: stays joined (rule 2)
  end
end

local function install_director_hook()
  local d = get_director()
  if not d or type(d.queue_load_item_named) ~= "function" then return end
  -- TASK-387c r4: once per module. install runs at every session connect;
  -- wrapping again dropped any wrapper put over this one since (fuse_proof's
  -- campaign switch: after a connect on the Frontiers map no journey home
  -- ever switched). Again only when the game's own function is back or
  -- this module was loaded anew.
  if d._mp_save_sync_owner == M
      and d.queue_load_item_named ~= d._mp_original_queue_load_item_named then
    return
  end
  if not d._mp_original_queue_load_item_named then
    d._mp_original_queue_load_item_named = d.queue_load_item_named
  end
  d._mp_save_sync_owner = M
  d.queue_load_item_named = function(self, name, force_reload)
    local ok, err = pcall(on_screen_change, name)
    if not ok then log.error("Co-op screen change check failed: %s", tostring(err):sub(1, 120)) end
    local result = d._mp_original_queue_load_item_named(self, name, force_reload)
    if name == "map" then
      -- screen_map is required now (a new table on force_reload,
      -- director.lua:371-380); its init runs later (director.lua:660).
      local hooked, herr = pcall(install_map_hooks)
      if not hooked then log.error("Co-op map hooks: %s", tostring(herr):sub(1, 120)) end
    end
    return result
  end
end

--------------------------------------------------------------------------------
-- Writing the record (design rule 3)
--------------------------------------------------------------------------------

-- TASK-712 R14: the ruleset of the level starting now, and where it came
-- from. The level's own descriptor first (rebal_sync, net lane: its
-- latched_ruleset() when there is one, else active().rs), else the ruleset
-- picked for this side (classic_rules.active(), when that module is loaded).
-- Read at game start only: never at the level end or the apply, so a
-- disconnect or a ruleset change mid-level can't move a result's bucket.
local function latch_ruleset()
  local ok, rs = pcall(function()
    local m = package.loaded["mod.net.rebal_sync"]
    if type(m) ~= "table" then return nil end
    if type(m.latched_ruleset) == "function" then return m.latched_ruleset() end
    local d = type(m.active) == "function" and m.active() or nil
    return type(d) == "table" and d.rs or nil
  end)
  if ok and type(rs) == "string" and RULESETS[rs] == true then return rs, "level descriptor" end
  local cr = package.loaded["mod.coop.classic_rules"]
  local cok, classic = false, false
  if type(cr) == "table" and type(cr.active) == "function" then cok, classic = pcall(cr.active) end
  return (cok and classic == true) and RULESET_CLASSIC or RULESET_OKR, "ruleset pick"
end

-- The ruleset latched for store at its game start. A store with none (the
-- game start came before this module's signals): okr, the version 1 rule.
local function ruleset_for(store)
  local rs = type(store) == "table" and M._store_ruleset[store] or nil
  if type(rs) == "string" and RULESETS[rs] == true then return rs end
  if not M._unlatched_logged then
    M._unlatched_logged = true
    log.info("Co-op record: no ruleset latched for this level; okr (the version 1 rule)")
  end
  return RULESET_OKR
end

local function own_hero(store)
  local ls = M._lockstep
  local ok, hero = pcall(require, "mod.coop.hero")
  local name = nil
  if ok and type(hero) == "table" and type(hero.get_player_hero) == "function"
      and type(ls) == "table" then
    name = hero.get_player_hero(ls.local_player_id)
  end
  if type(name) ~= "string" or #name > HERO_NAME_MAX or name:find("[^%w_]")
      or not is_known_hero(name) then
    return NO_HERO, 0, name   -- TASK-480: name, for record_ported
  end
  local xp = 0
  local util_ok, util = pcall(require, "mod.util")
  local e = util_ok and util.find_hero_by_template(store, name) or nil
  local v = type(e) == "table" and type(e.hero) == "table" and e.hero.xp or nil
  if type(v) == "number" and v == v and v >= 0 and v <= XP_MAX then xp = math.floor(v) end
  -- TASK-702 R1: a KR1 hero's record plus what it earned (no floor start).
  return name, hero_save.kept_xp(store, name, xp) or xp
end

-- file (TASK-480, optional): another campaign's record (record_of).
local function append_line(line, file)
  local names = file and { record = file } or file_names()
  if not names then return end
  local size = file_size(names.record) or 0
  if size + #line > RECORD_MAX_BYTES then
    if not M._append_capped then
      M._append_capped = true
      log.error("Co-op record is full (%d bytes); level ends not recorded", RECORD_MAX_BYTES)
    end
    return false
  end
  local ok, appended = fs_call("append", names.record, line)
  if not ok or not appended then
    log.error("Co-op record: append failed")
    return false
  end
  return true
end

-- TASK-455 fix 2 (B): when hero is this joiner's borrow this level, its own
-- record before this line ({pid, xp, unlocked}: the save, raised by the
-- record not applied yet), else nil.
local function borrow_before(hero)
  local hp = package.loaded["mod.coop.hero_picks"]
  local ls = M._lockstep
  if type(hp) ~= "table" or type(hp.borrowed) ~= "function" or type(ls) ~= "table" then
    return nil
  end
  local pid = ls.local_player_id
  if hero == NO_HERO or hp.borrowed(pid) ~= hero then return nil end
  local storage = get_storage()
  local ok, ud = pcall(function() return storage:load_slot() end)
  local xps = hp.own_xps(hp.running(), ok and ud or nil)
  return { pid = pid, xp = xps[hero] or 0, unlocked = hp.unlocked(hero, hp.own_open()) }
end

-- TASK-480 item 3: KR1-curve xp on the home curve, keeping the level and the
-- share of it. Xp x in level l (run_th[l-1] <= x < run_th[l]) becomes
-- home_th[l-1] plus the same share of that level's span (so the home curve
-- reads level l back); at the top level, the top threshold. Nil when a curve
-- is missing, the two differ in length, or the level's span is not above 0.
local function home_curve_xp(xp, run_th, home_th)
  if type(run_th) ~= "table" or type(home_th) ~= "table" or #run_th ~= #home_th
      or #run_th == 0 then
    return nil
  end
  for i = 1, #run_th do
    if type(run_th[i]) ~= "number" or type(home_th[i]) ~= "number" then return nil end
  end
  for i, t in ipairs(run_th) do
    if xp < t then
      local r0, h0 = run_th[i - 1] or 0, home_th[i - 1] or 0
      if t <= r0 or home_th[i] <= h0 then return nil end
      return h0 + math.floor((xp - r0) * (home_th[i] - h0) / (t - r0))
    end
  end
  return home_th[#home_th]
end

-- TASK-480 item 3 (owner decision 2026-12-18 ~23:25; manager reading
-- 2026-12-19: xp earned abroad is kept, on the home game's curve). A ported
-- KRF/KRO hero (xgame_heroes.home_game) in a KR1 level: KR1 keeps no hero xp
-- (GS.hero_xp_ephemeral) and its save holds no status for that hero, so its
-- xp goes to its home game's record (record_of), which that game's apply
-- merges by max (merge_entries) when it next runs (apply_after_switch), and
-- which pending_xp reads before that. The line is L=1 R=quit S=0 D=1: a
-- quit line opens and wins nothing (merge_win reads won lines only), and
-- L=1, D=1 pass any game's check. The joiner's on_level_end and the host's
-- hero_save call it, once per level end each, and only when the line raises
-- the record's xp for the hero (S480c-1). Not in a challenge level (the
-- game keeps no xp there). True when name is such a hero (line written or
-- not), else false.
local function record_ported(store, name, pid)
  if type(store) ~= "table" or type(name) ~= "string" or not profile.is_kr1() then
    return false
  end
  local xh = package.loaded["mod.content.xgame_heroes"]
  local ok, home = pcall(function() return xh.home_game(name) end)
  if not ok or type(home) ~= "string" then return false end
  if store.level_challenge then return true end
  -- TASK-712 R18: ported xp is okr's (Classic has no cross-game heroes), so
  -- a Classic level writes no ported line and never raises okr hero xp.
  if ruleset_for(store) == RULESET_CLASSIC then
    log.info("Co-op record: ported %s P%s not recorded (Classic Co-op)", name, tostring(pid))
    return true
  end
  local util_ok, util = pcall(require, "mod.util")
  local e = util_ok and util.find_hero_by_template(store, name) or nil
  local x = type(e) == "table" and type(e.hero) == "table" and e.hero.xp or nil
  if not (type(x) == "number" and x == x and x >= 0 and x <= XP_MAX) then
    log.info("Co-op record: ported %s P%s not recorded (no xp)", name, tostring(pid))
    return true
  end
  x = math.floor(x)
  local gs = package.loaded["game_settings"]
  local home_th = type(xh.XP_THRESHOLDS) == "table" and xh.XP_THRESHOLDS[home] or nil
  local run_th = type(gs) == "table" and gs.hero_xp_thresholds or nil
  local home_xp = home_curve_xp(x, run_th, home_th)
  -- TASK-702 X3: a start the floor lifted above the record (xhero
  -- floor_start) raises the record by the xp earned since, never by the floor.
  local xm = package.loaded["mod.coop.xhero"]
  local fs = home_xp and type(xm) == "table" and type(xm.floor_start) == "function"
    and xm.floor_start(store, name) or nil
  local from = type(fs) == "table" and type(fs.start) == "number"
    and home_curve_xp(fs.start, run_th, home_th) or nil
  if from then
    local rec = tonumber(fs.home) or 0
    if rec ~= rec or rec < 0 then rec = 0 end
    home_xp = math.floor(math.min(home_xp, rec + math.max(0, home_xp - from)))
  end
  local file = record_of(home)
  local line, bad = nil, home_xp and "record name" or "curve"
  if home_xp and file then
    line, bad = make_record_line({ level = 1, mode = MODE_CAMPAIGN, result = "quit", stars = 0,
      difficulty = 1, hero = name, xp = home_xp }, function(h) return h == name end)
  end
  -- S480c-1: no line unless it raises the record's xp for the hero (an X=0
  -- line raises nothing), so a restart loop can't fill the record.
  local have = line and (M.pending_xp(home)[name] or 0) or 0
  if not line then
    log.error("Co-op record: ported %s P%s not recorded (bad %s)", name, tostring(pid), bad)
  elseif have >= home_xp then
    log.info("Co-op record: ported %s P%s X=%d not written (record has X=%d)", name,
      tostring(pid), home_xp, have)
  elseif append_line(line, file) then
    log.info("Co-op record: ported %s P%s xp=%d lvl=%d (kr1) -> X=%d (%s record)", name,
      tostring(pid), x, hero_save.level_of(x), home_xp, home)
  end
  return true
end
M.record_ported = record_ported

local function on_level_end(store, result)
  if M._save_state ~= "joined" or type(store) ~= "table" or M._recorded[store] then return end
  M._recorded[store] = true
  if not M.get_save_from_others() then
    log.info("Co-op record: setting off, this level end is not recorded")
    return
  end
  local stars = 0
  if result == "won" then
    stars = type(store.game_outcome) == "table" and store.game_outcome.stars or nil
  end
  local hero, xp, other = own_hero(store)
  if hero == NO_HERO then   -- TASK-480 item 3: a ported pick's xp, to its home record
    record_ported(store, other, type(M._lockstep) == "table" and M._lockstep.local_player_id)
  end
  local f = {
    level = store.level_idx, mode = store.level_mode, result = result, stars = stars,
    difficulty = store.level_difficulty, hero = hero, xp = xp,
    ruleset = ruleset_for(store),   -- TASK-712 R14: latched at game start
  }
  local line, bad = make_record_line(f)
  if not line then
    log.error("Co-op record: level end not recorded (bad %s)", bad)
    return
  end
  local was = borrow_before(hero)
  if append_line(line) then
    -- TASK-478 (M6): the hero and xp the line holds, for before/after reads.
    log.info("Co-op record: level %d %s recorded (stars %d) H=%s X=%d", f.level, result, stars,
      f.hero, f.xp)
    log.info("[SAVE_RULESET] level %d %s recorded as %s", f.level, result, f.ruleset)
    if was then
      log.info("BORROW SAVE %s P%s xp=%d->%d unlocked=%s", hero, tostring(was.pid), was.xp,
        math.max(was.xp, xp), tostring(was.unlocked))
    end
  end
end

-- TASK-712 S16F-2 (R17): the host's own Classic Co-op level. The game writes
-- its result into the slot itself: last_victory and the hero's xp before
-- save_slot (all/systems.lua:109-119, :174-243), the hero's xp before the
-- quit or restart save (all-desktop/game_gui.lua:1504-1535), and map init
-- merges last_victory into levels (screen_map.lua:244-281). So from a level
-- latched classic on the co-op slot, not joined (ruleset_for, never the live
-- pick), until the next map init, every save of the co-op slot first moves a
-- last_victory into coop_classic_won and a hero's changed xp into
-- coop_classic_xp (merge_classic's max rules), then puts levels and hero xp
-- back as they were at the game start. An okr level holds nothing.
local function copy_tree(t)
  local out = {}
  for k, v in pairs(t) do out[k] = type(v) == "table" and copy_tree(v) or v end
  return out
end

local function hold_classic_start(store)
  M._classic_hold = nil
  if ruleset_for(store) ~= RULESET_CLASSIC or not map_rules_on() then return end
  local storage = get_storage()
  local data = storage and storage:load_slot()
  if type(data) ~= "table" or type(data.levels) ~= "table" then
    log.error("[SAVE_RULESET] host Classic level %s: no co-op slot to hold",
      tostring(store.level_idx))
    return
  end
  local xp = {}
  local st = type(data.heroes) == "table" and data.heroes.status or nil
  if type(st) == "table" then
    for name, s in pairs(st) do
      if type(name) == "string" and type(s) == "table" then xp[name] = s.xp end
    end
  end
  M._classic_hold = { levels = copy_tree(data.levels), xp = xp }
  log.info("[SAVE_RULESET] host Classic level %s: co-op slot levels and hero xp held",
    tostring(store.level_idx))
end

local function apply_classic_hold(data)
  local hold = M._classic_hold
  if not hold or type(data) ~= "table" then return end
  local v = data.last_victory
  if type(v) == "table" then
    local f = { level = v.level_idx, mode = v.level_mode, result = "won", stars = v.stars,
      difficulty = v.level_difficulty, hero = NO_HERO, xp = 0, ruleset = RULESET_CLASSIC }
    local ok, bad = record_fields_ok(f)
    if ok then
      merge_classic(data, f, ignore_count)
      log.info("[SAVE_RULESET] host level %d won recorded as classic (stars %d, D%d)",
        f.level, f.stars, f.difficulty)
    else
      log.error("[SAVE_RULESET] host Classic win not recorded (bad %s)", bad)
    end
    data.last_victory = nil
  end
  local st = type(data.heroes) == "table" and data.heroes.status or nil
  if type(st) == "table" then
    for name, s in pairs(st) do
      local was = hold.xp[name]
      if type(s) == "table" and was ~= nil and s.xp ~= was then
        local xps = whole_in(s.xp, 0, XP_MAX) and own_table(data, CLASSIC_XP_KEY) or nil
        if xps then max_into(xps, name, s.xp) end
        s.xp = was
      end
    end
  end
  data.levels = copy_tree(hold.levels)
end

hold_classic_save = function(storage, data, idx)
  if storage:get_slot_name(idx or storage.active_slot_idx)
      == storage:get_slot_name(M.COOP_SLOT_IDX) then
    apply_classic_hold(data)
  end
end

-- Map init (before the game's own, which merges last_victory): the slot
-- table it reads gets the hold once more, then the hold ends.
close_classic_hold = function()
  local storage = get_storage()
  if storage and M.is_on_coop_slot() then apply_classic_hold(storage:load_slot()) end
  M._classic_hold = nil
  log.info("[SAVE_RULESET] host Classic hold closed at map init")
end

local function on_game_start(store)
  if type(store) == "table" then
    M._recorded[store] = nil
    -- TASK-712 R14: this level's ruleset; any older store's latch goes.
    local rs, source = latch_ruleset()
    M._store_ruleset = setmetatable({ [store] = rs }, { __mode = "k" })
    log.info("[SAVE_RULESET] level %s latched %s (%s)", tostring(store.level_idx), rs, source)
    hold_classic_start(store)
  end
  local hp = package.loaded["mod.coop.hero_picks"]
  if type(hp) == "table" and type(hp.on_game_start) == "function" then hp.on_game_start(store) end
end

-- B, host: its own borrow's xp at a win, a loss, a quit or a restart, as the
-- game keeps the main hero's (all/systems.lua store_hero_xp; all-desktop/
-- game_gui.lua go_to_map / restart_game, :1505-1530, also in the 2026
-- build). hero_picks.on_level_end; a joiner's goes in the record above.
local function borrow_end(store)
  local hp = package.loaded["mod.coop.hero_picks"]
  if type(hp) == "table" and type(hp.on_level_end) == "function" then hp.on_level_end(store) end
end

local function on_slot_changed()
  if M._save_state == "ended" then M._save_state = "none" end
  M._stars = nil
  M._classic_hold = nil   -- S16F-2: the held levels were another slot's
end

local function on_slot_written(idx)
  if idx == M.COOP_SLOT_IDX then M._stars = nil end
end

-- TASK-477 L3: a hero-room buy or reset saves the map's slot table at once
-- (all-desktop/screen_map.lua:5935-5937, :5850-5853). While joined the sink
-- refuses that save and the session end drops the table (drop_slot_caches),
-- so a refused save of the co-op save writes a K line for each hero whose
-- ranks differ from its last K line this session (the first save notes
-- every hero once). The setting off records nothing, as for level ends.
note_skills = function(storage, data, idx)
  if storage:get_slot_name(idx or storage.active_slot_idx)
      ~= storage:get_slot_name(M.COOP_SLOT_IDX) then
    return
  end
  local heroes = type(data) == "table" and type(data.heroes) == "table" and data.heroes.status
  local names = file_names()
  if type(heroes) ~= "table" or not names or not M.get_save_from_others() then return end
  local noted = M._skills_noted[names.record] or {}
  M._skills_noted[names.record] = noted
  local order = {}
  for hero in pairs(heroes) do
    if type(hero) == "string" then order[#order + 1] = hero end
  end
  table.sort(order)
  for _, hero in ipairs(order) do
    local st = heroes[hero]
    local line = type(st) == "table" and make_skills_line(hero, st.skills) or nil
    -- S455b-1: K lines stop at SKILL_RECORD_MAX, so level-end lines always
    -- keep the last 16 KB of the record.
    local size = line and noted[hero] ~= line and (file_size(names.record) or 0) or 0
    if line and noted[hero] ~= line and size + #line > SKILL_RECORD_MAX then
      if not noted[true] then   -- true: the full line logged (never a hero name)
        noted[true] = true
        log.error("Co-op record: skill lines stop at %d bytes (level ends still recorded)",
          SKILL_RECORD_MAX)
      end
    elseif line and noted[hero] ~= line and append_line(line) then
      noted[hero] = line
      log.debug("Co-op record: %s", line:sub(1, -2))
    end
  end
end

-- TASK-706: the same refused save of the co-op save also carries A:save's
-- achievements and lifetime counters (all/achievements.lua:50-62, which then
-- clears dirty), lost with the session otherwise: an A line for each one got
-- and each counter whose value differs from its last line this session.
-- Ids in key order; under SKILL_RECORD_MAX as K lines; setting off: nothing.
local function string_keys(t)
  local keys = {}
  for k in pairs(t) do
    if type(k) == "string" then keys[#keys + 1] = k end
  end
  table.sort(keys)
  return keys
end

note_achievements = function(storage, data, idx)
  local coop_name = storage:get_slot_name(M.COOP_SLOT_IDX)
  if storage:get_slot_name(idx or storage.active_slot_idx) ~= coop_name then return end
  local names = file_names()
  if type(data) ~= "table" or not names then return end
  if not M.get_save_from_others() then return end
  local noted = M._ach_noted[names.record] or {}
  M._ach_noted[names.record] = noted
  local todo = {}
  local got, counts = data.achievements, data.achievement_counters
  if type(got) == "table" then
    for _, id in ipairs(string_keys(got)) do
      if got[id] == true and noted["G " .. id] == nil then
        todo[#todo + 1] = { key = "G " .. id, value = true, a = { id = id } }
      end
    end
  end
  if type(counts) == "table" then
    for _, id in ipairs(string_keys(counts)) do
      local v = counts[id]
      if whole_in(v, 0, ACH_COUNT_MAX) and noted["C " .. id] ~= v then
        todo[#todo + 1] = { key = "C " .. id, value = v, a = { id = id, v = v } }
      end
    end
  end
  if #todo == 0 then return end
  -- One append for all of them (the first save notes every id at once).
  local size = file_size(names.record) or 0
  local parts, taken = {}, {}
  for _, t in ipairs(todo) do
    local line = make_ach_line(t.a)
    if line and size + #line > SKILL_RECORD_MAX then
      if not noted[true] then
        noted[true] = true
        log.error("Co-op record: achievement lines stop at %d bytes", SKILL_RECORD_MAX)
      end
      break
    elseif line then
      size = size + #line
      parts[#parts + 1] = line
      taken[#taken + 1] = t
    end
  end
  if #parts == 0 or not append_line(table.concat(parts)) then return end
  for _, t in ipairs(taken) do noted[t.key] = t.value end
  log.debug("Co-op record: %d achievement lines", #parts)
end

-- TASK-715 SH-R13, fail closed: "okr", "classic", or nil when it can't be
-- read (then no shop value is read or written). With a store: the ruleset
-- latched at its game start only. Without (the map): fuse's ruleset, and
-- classic while any latched level is.
local function shop_ruleset(store)
  if store ~= nil then
    local rs = type(store) == "table" and M._store_ruleset[store] or nil
    return RULESETS[rs] == true and rs or nil
  end
  local fuse = package.loaded["mod.coop.fuse"]
  local ok, rs = false, nil
  if type(fuse) == "table" and type(fuse.ruleset_id) == "function" then
    ok, rs = pcall(fuse.ruleset_id)
  end
  if not ok or RULESETS[rs] ~= true then return nil end
  for _, latched in pairs(M._store_ruleset) do
    if latched == RULESET_CLASSIC then return RULESET_CLASSIC end
  end
  return rs
end

-- The purse and bag go to the KR1 home record (design G7), from any game.
local function shop_record()
  local name = record_name_for(HOME_CAMPAIGN)
  return type(name) == "string" and name or nil
end

-- key "G" or "B": the line, unless it is the last one written there. Below
-- SHOP_RECORD_MAX only. true when the record holds it.
local function append_shop_line(key, line)
  local rec = shop_record()
  if not rec then return false end
  if not file_exists(rec) then M._shop_noted[rec] = nil end   -- applied since
  local noted = M._shop_noted[rec] or {}
  M._shop_noted[rec] = noted
  if noted[key] == line then return true end
  if (file_size(rec) or 0) + #line > SHOP_RECORD_MAX then
    if not noted[true] then
      noted[true] = true
      log.error("[SHOP_SAVE] gem and bag lines stop at %d bytes (level ends still recorded)",
        SHOP_RECORD_MAX)
    end
    return false
  end
  if not append_line(line, rec) then return false end
  noted[key] = line
  log.info("[SHOP_SAVE] %s", line:sub(1, -2))
  return true
end

-- The co-op slot table the game holds now (the storage cache) gets the value
-- too when it is the KR1 save, so its next save or refused save carries it.
local function set_loaded(key, value)
  local storage = get_storage()
  local names = file_names()
  if type(storage) ~= "table" or not names or names.record ~= shop_record() then return end
  local t = cache_table_for(storage, M.COOP_SLOT_IDX)
  if type(t) == "table" then t[key] = value end
end

local function shop_open(store, what)
  local rs = shop_ruleset(store)
  if rs == RULESET_OKR then
    if M._save_state ~= "joined" or M.get_save_from_others() then return true end
    log.info("[SHOP_SAVE] %s not recorded: setting off", what)
    return false
  end
  log.info("[SHOP_SAVE] %s not recorded: ruleset %s", what, tostring(rs or "unknown"))
  return false
end

-- F-3 (W17C audit): on another game's save the values are absolute only
-- when fuse_switch carried KR1's purse and bag into it (shop_live); else
-- that save's total (0 on a fresh rally save) would replace KR1's purse.
local function shop_carried(what)
  local names = file_names()
  if names and names.record == shop_record() then return true end
  local fsw = package.loaded["mod.coop.fuse_switch"]
  local live = type(fsw) == "table" and fsw.shop_live or nil
  local storage = get_storage()
  if type(live) == "table" and type(storage) == "table"
      and live.fmt == storage.SLOT_FILE_FMT then
    return true
  end
  log.info("[SHOP_SAVE] %s not recorded: the purse was not carried into this game", what)
  return false
end

local function note_gems_now(gems, store)
  if not shop_open(store, "gems") or not shop_carried("gems") then return false end
  local line = make_gem_line(gems)
  if not line then
    log.error("[SHOP_SAVE] gems not recorded: not a whole number in 0..%d", GEMS_MAX)
    return false
  end
  set_loaded(GEMS_KEY, gems)
  return append_shop_line("G", line)
end

local function note_bag_now(bag, store)
  if not shop_open(store, "bag") or not shop_carried("bag") then return false end
  if not shop_catalog() then
    log.error("[SHOP_SAVE] bag not recorded: no item catalog")
    return false
  end
  local clean, dropped = clean_bag(bag)
  if not clean then
    log.error("[SHOP_SAVE] bag not recorded: not a table")
    return false
  end
  if dropped > 0 then log.error("[SHOP_SAVE] bag: %d bad entries dropped", dropped) end
  local line = make_bag_line(clean)
  if not line then return false end
  local copy = {}
  for k, v in pairs(clean) do copy[k] = v end
  set_loaded(BAG_KEY, copy)
  return append_shop_line("B", line)
end

-- TASK-715 (SH-R12): the player's new purse, an absolute whole number in
-- 0..GEMS_MAX, into the KR1 home record (and the KR1 co-op table held now),
-- host and joiner alike: the joiner's slot saves are refused, and the line
-- is applied at its session end or the next start. store: the level's (its
-- latched ruleset decides), nil on the map. Never in Classic Co-op. true
-- when recorded.
function M.note_gems(gems, store)
  local ok, r = pcall(note_gems_now, gems, store)
  if not ok then
    log.error("[SHOP_SAVE] gems not recorded: %s", tostring(r):sub(1, 120))
    return false
  end
  return r == true
end

-- The bag as it is now ({[item] = count}); bad and unknown entries dropped.
function M.note_bag(bag, store)
  local ok, r = pcall(note_bag_now, bag, store)
  if not ok then
    log.error("[SHOP_SAVE] bag not recorded: %s", tostring(r):sub(1, 120))
    return false
  end
  return r == true
end

-- Read side (SH-R12): data's purse and bag checked (a bad purse reads 0;
-- bad and unknown items are dropped), nil, nil when the shop is off.
function M.read_shop(data, store)
  if shop_ruleset(store) ~= RULESET_OKR or type(data) ~= "table" then return nil, nil end
  local g, b = data[GEMS_KEY], data[BAG_KEY]
  local gems = whole_in(g, 0, GEMS_MAX) and g or 0
  if g ~= nil and gems ~= g then shop_bad("gems") end
  local bag, dropped = clean_bag(b)
  if (b ~= nil and not bag) or dropped > 0 then shop_bad("bag") end
  return gems, bag or {}
end

-- TASK-715: a refused save of the co-op save carries the purse and bag as
-- the game holds them (a shop that set them and saved, as the hero room
-- does): a GEM / BAG line when they differ from the last ones written.
-- The KR1 save only (the record the lines go to), One Kingdom only.
note_shop = function(storage, data, idx)
  local coop_name = storage:get_slot_name(M.COOP_SLOT_IDX)
  if storage:get_slot_name(idx or storage.active_slot_idx) ~= coop_name then return end
  local names = file_names()
  if type(data) ~= "table" or not names or names.record ~= shop_record() then return end
  if shop_ruleset(nil) ~= RULESET_OKR or not M.get_save_from_others() then return end
  if data[GEMS_KEY] ~= nil then
    local line = make_gem_line(data[GEMS_KEY])
    if line then append_shop_line("G", line) else shop_bad("gems") end
  end
  if data[BAG_KEY] ~= nil and shop_catalog() then
    local bag, dropped = clean_bag(data[BAG_KEY])
    if not bag or dropped > 0 then shop_bad("bag") end
    local line = bag and make_bag_line(bag)
    if line then append_shop_line("B", line) end
  end
end

local function guarded(fn, ...)
  local ok, err = pcall(fn, ...)
  if not ok then log.error("Co-op save signal failed: %s", tostring(err):sub(1, 120)) end
end

-- Handlers are kept on the signal module, so a reloaded copy of this file
-- replaces its old ones instead of adding a second set.
local SIGNAL_HANDLERS = {
  { "game-start", "_mp_ss_game_start", function(store) guarded(on_game_start, store) end },
  { "game-victory", "_mp_ss_victory", function(store)
    guarded(on_level_end, store, "won"); guarded(borrow_end, store) end },
  { "game-defeat", "_mp_ss_defeat", function(store)
    guarded(on_level_end, store, "lost"); guarded(borrow_end, store) end },
  { "game-quit", "_mp_ss_quit", function(store)
    guarded(on_level_end, store, "quit"); guarded(borrow_end, store) end },
  { "game-restart", "_mp_ss_restart", function(store)
    guarded(on_level_end, store, "quit"); guarded(borrow_end, store) end },
  { "slot-changed", "_mp_ss_slot_changed", function() guarded(on_slot_changed) end },
  { "slot-saved", "_mp_ss_slot_saved", function(idx) guarded(on_slot_written, idx) end },
  { "slot-deleted", "_mp_ss_slot_deleted", function(idx) guarded(on_slot_written, idx) end },
  { "director-item-shown", "_mp_ss_item_shown", function() guarded(on_item_shown) end },
}

local function install_signals()
  local signal = package.loaded["hump.signal"]
  if type(signal) ~= "table" or type(signal.register) ~= "function" then return end
  M._signals_installed = true
  for _, h in ipairs(SIGNAL_HANDLERS) do
    local name, key, fn = h[1], h[2], h[3]
    local old = rawget(signal, key)
    if old ~= nil and old ~= fn and type(signal.remove) == "function" then
      signal.remove(name, old)
    end
    if old ~= fn then signal.register(name, fn) end
    rawset(signal, key, fn)
  end
end

local function install()
  install_sink()
  install_forced_load_merge()   -- TASK-698 BUG-3: before the slot check wraps it
  install_slot_check()
  install_director_hook()
  install_signals()
  local ok, err = pcall(install_map_hooks)
  if not ok then log.error("Co-op map hooks: %s", tostring(err):sub(1, 120)) end
  -- Challenge hero lock as the level's init sets it (TASK-338); before a level loads.
  local hs = package.loaded["mod.hooks.hero_spawn"]
  if hs and hs.install_level_lock_hook then
    local hs_ok, hs_err = pcall(hs.install_level_lock_hook)
    if not hs_ok then log.error("Challenge lock hook: %s", tostring(hs_err)) end
  end
end

--------------------------------------------------------------------------------
-- Co-op slot, startup apply, stars
--------------------------------------------------------------------------------

function M.is_on_coop_slot()
  local storage = get_storage()
  if not storage then return false end
  return storage.active_slot_idx == M.COOP_SLOT_IDX
end

-- TASK-702 R1: the one switch of KR1's GS.hero_xp_ephemeral (kr1/
-- game_settings.lua:72; read by all/systems.lua:110 and all-desktop/
-- game_gui.lua:1505, :1523). Off for a save the mod manages (the co-op slot,
-- a joined session, One Kingdom), vanilla's value back for any other save.
-- hero_spawn calls it at each level load, after any game switch refilled
-- game_settings. Returns true when the running save keeps KR1 hero xp.
-- TASK-710 G4: never in Classic Co-op (fuse.is_classic, read live): KR1
-- heroes keep vanilla's ephemeral xp there, on any slot.
function M.keep_hero_xp()
  local gs = package.loaded["game_settings"]
  if type(gs) ~= "table" or not profile.is_kr1() then return false end
  local fuse = package.loaded["mod.coop.fuse"]
  local classic = type(fuse) == "table" and type(fuse.is_classic) == "function"
    and fuse.is_classic() == true
  local managed = (M.is_on_coop_slot() or M._save_state == "joined"
    or (type(fuse) == "table" and type(fuse.is_one_kingdom) == "function"
      and fuse.is_one_kingdom() == true)) and not classic
  if managed and gs.hero_xp_ephemeral ~= nil then
    gs._mp_vanilla_hero_xp_ephemeral = gs.hero_xp_ephemeral
    gs.hero_xp_ephemeral = nil
    log.info("KR1 hero xp kept in this save (hero_xp_ephemeral off)")
  elseif not managed and gs._mp_vanilla_hero_xp_ephemeral ~= nil then
    gs.hero_xp_ephemeral = gs._mp_vanilla_hero_xp_ephemeral
    gs._mp_vanilla_hero_xp_ephemeral = nil
    log.info("KR1 hero xp: vanilla rule for this save")
  end
  return managed
end

function M.is_joiner_session()
  return M._save_state == "joined"
end

-- TASK-488 (proposal for the software-engineer): a hero room page's save
-- (ui/hero_pages.lua: another game's room shown on KR1's map). c is that
-- game ("kr2", "kr3"), data its save table as the room changed it (Select,
-- a skill buy or reset). Written to c's rally save (hero_picks.save_name),
-- never to the running game's slot, and only over a rally save that is
-- there and loads (S488-2: a template-only file would pass for a campaign
-- open_rally never made); its version_string is kept. Never inside the apply
-- or its one-save door. While joined (no own saves, TASK-477), a K line for
-- each of c's heroes whose ranks changed since its last K line this session
-- goes to c's own record (record_of(c)), the hero checked against c's list
-- (xgame_heroes.home_game), not the running game's; c's apply takes it when
-- c runs (477c). Returns true, or false and a reason.
-- TASK-702: c "kr1" too (kr1_skill_save): KR1's own record, KR1's roster.
local function page_skills(c, data)
  if not M.get_save_from_others() then return false, "setting off" end
  local name = record_name_for(c)
  local heroes = data.heroes.status
  if type(name) ~= "string" or type(heroes) ~= "table" then return false, "no record" end
  local of_c = hero_of(c)
  local noted = M._skills_noted[name] or {}
  M._skills_noted[name] = noted
  local order = {}
  for hero in pairs(heroes) do
    if type(hero) == "string" then order[#order + 1] = hero end
  end
  table.sort(order)
  local n = 0
  for _, hero in ipairs(order) do
    local st = heroes[hero]
    local line = type(st) == "table" and make_skills_line(hero, st.skills, of_c) or nil
    if line and noted[hero] ~= line then
      if (file_size(name) or 0) + #line > SKILL_RECORD_MAX then
        return false, "record full"
      end
      local ok, appended = fs_call("append", name, line)
      if not ok or not appended then return false, "append failed" end
      noted[hero] = line
      n = n + 1
    end
  end
  return true, n
end

-- TASK-698 BUG-4: a page save outside a session writes c's save at once, so
-- the K lines c's record still holds (a joined session's, set by rank, not
-- by max, when c's apply runs) would later undo the page's newer edit. Per
-- hero with such lines (in data, with skills): when the page left its ranks
-- as the file has them (disk, read again from the file), the lines are
-- merged into data now (as the apply would); when the page changed them,
-- the page wins. Either way those lines leave the record; every other line
-- stays. Returns the record's new text (nil: no change) and the heroes done.
local function settle_page_skills(name, data, disk)
  if not file_exists(name) then return nil end
  local text = read_file(name, RECORD_MAX_BYTES)
  if not text then return nil end
  local status = type(data.heroes.status) == "table" and data.heroes.status or {}
  local was = type(disk.heroes) == "table" and type(disk.heroes.status) == "table"
    and disk.heroes.status or {}
  local function skills_at(st, hero)
    local s = st[hero]
    return type(s) == "table" and type(s.skills) == "table" and s.skills or nil
  end
  local edited = {}
  local function is_edited(hero)
    if edited[hero] == nil then
      local now, old = skills_at(status, hero), skills_at(was, hero) or {}
      edited[hero] = false
      for skill, rank in pairs(now) do
        if rank ~= (old[skill] or 0) then edited[hero] = true end
      end
    end
    return edited[hero]
  end
  local keep, done, pos = {}, {}, 1
  while pos <= #text do
    local nl = text:find("\n", pos, true)
    local line = text:sub(pos, (nl or #text + 1) - 1)
    local k = nl and line:sub(1, #SKILL_LINE_PREFIX) == SKILL_LINE_PREFIX
      and parse_skills_line(line, any_hero) or nil
    local have = k and skills_at(status, k.hero) or nil
    if have then
      if not is_edited(k.hero) then
        for skill, rank in pairs(k.skills) do
          if type(have[skill]) == "number" then have[skill] = rank end
        end
      end
      done[k.hero] = true
    else
      keep[#keep + 1] = text:sub(pos, nl or #text)
    end
    pos = (nl or #text) + 1
  end
  if next(done) == nil then return nil end
  return table.concat(keep), done
end

function M.page_save(c, data)
  local hp = package.loaded["mod.coop.hero_picks"]
  if type(data) ~= "table" or type(data.heroes) ~= "table" then return false, "no save table" end
  if type(hp) ~= "table" or type(hp.save_name) ~= "function" then return false, "no hero_picks" end
  if c == hp.running() or not record_of(c) then return false, "not another campaign" end
  if M._applying or M._door then return false, "in an apply" end
  if M._save_state == "joined" then return page_skills(c, data) end
  local storage = get_storage()
  local name = hp.save_name(c)
  if not storage or type(name) ~= "string" then return false, "no save name" end
  -- TASK-698 BUG-4: forced, so have is the file, not the page's own table
  -- (load_lua hands out the storage cache, which the page edits).
  local lok, have = pcall(storage.load_lua, storage, name, true)
  if not lok or type(have) ~= "table" or type(have.heroes) ~= "table" then
    return false, "no rally save yet"
  end
  data.version_string = have.version_string
  local rec = record_name_for(c)
  local sok, settled, done = false, nil, nil
  if type(rec) == "string" then sok, settled, done = pcall(settle_page_skills, rec, data, have) end
  if not sok and type(rec) == "string" then
    log.error("hero page %s: record K lines not settled: %s", c, tostring(settled):sub(1, 120))
    settled = nil
  end
  local ok, written = pcall(storage.write_lua, storage, name, data)
  if not ok or not written then return false, "write failed" end
  if settled then
    local wok, wrote = false, false
    if settled == "" then
      wok, wrote = fs_call("remove", rec)
    else
      wok, wrote = fs_call("write", rec, settled)
    end
    if not (wok and wrote) then
      log.error("hero page %s: older K lines not removed from the record", c)
    else
      local noted = M._skills_noted[rec] or {}
      for hero in pairs(done) do noted[hero] = nil end
      log.info("hero page %s: the record's older K lines settled into the save", c)
    end
  end
  return true
end

-- TASK-702: a joiner's buy or Reset in KR1's own Hero Room on KR1's map
-- (ui/kr1_hero_skills writer; data is the map's save table). A joined
-- session has no own save (TASK-477), so the slot is never written: each
-- KR1 hero whose ranks changed since its last K line goes to KR1's own record
-- (page_skills "kr1", KR1's roster), and apply_record_now merges it into
-- this player's slot 9 at the session end (merge_skills: the 3 trait keys
-- too). The host and solo slots keep the slot writer. Returns true (and the
-- lines written), or false and a reason. Never throws.
function M.kr1_skill_save(data)
  if type(data) ~= "table" or type(data.heroes) ~= "table" then return false, "no save table" end
  if not profile.is_kr1() then return false, "not on KR1" end
  if M._save_state ~= "joined" then return false, "not joined" end
  if M._applying or M._door then return false, "in an apply" end
  local ok, saved, why = pcall(page_skills, HOME_CAMPAIGN, data)
  if not ok then return false, "K lines failed: " .. tostring(saved):sub(1, 120) end
  return saved, why
end

function M.apply_at_startup()
  if M._startup_done then return M._startup_result end
  if M._save_state == "joined" then return nil end
  local d = get_director()
  local ai = d and d.active_item
  if type(ai) == "table" and ai.item_name == "game" then return nil end
  M._startup_done = true
  install()
  M._startup_result = apply_record()
  -- TASK-698 BUG-2: and the other games' records (a crash, or a session that
  -- ended before this fix).
  local ok, err = pcall(flush_other_records)
  if not ok then
    log.error("Co-op startup: records not flushed: %s", tostring(err):sub(1, 120))
  end
  return M._startup_result
end

-- TASK-477 r1 item 3: a joined switch into a game whose record waits (a
-- crash, or a session that ended on another game). Its lines go into the
-- slot table storage hands out (the cache, or fuse_switch's memory slot),
-- never to disk, and the file stays: the session end applies it with this
-- session's lines after it. Lines merged, else nil.
-- The running game's record: entries, bad, skill lines; nil when there is
-- none or it can't be read.
local function waiting_record()
  local names = file_names()
  if not names or not file_exists(names.record) then return nil end
  local text = read_file(names.record, RECORD_MAX_BYTES)
  if not text then return nil end
  return parse_record(text)
end

local function merge_into_loaded()
  local storage = get_storage()
  if not storage then return nil end
  local entries, bad, skill_lines, _, shop = waiting_record()
  if not entries then return nil end
  if #entries + #skill_lines + shop.lines == 0 then return 0 end
  local ok, data = pcall(function() return storage:load_slot() end)
  if not ok or type(data) ~= "table" or type(data.levels) ~= "table"
      or type(data.heroes) ~= "table" then
    log.error("Co-op record: the switched save could not be read; kept for the session end")
    return nil
  end
  local changed = merge_entries(data, entries)
  changed = changed + merge_skills(data, skill_lines, profile.is_kr1())
  -- TASK-715: the purse and bag too, so a refused save never notes older ones.
  changed = changed + merge_shop(data, shop)
  log.info("Co-op record merged while joined (not saved): %d lines, %d changes, %d bad",
    #entries + #skill_lines + shop.lines, changed, bad)
  return #entries + #skill_lines + shop.lines
end

-- TASK-698 BUG-3 (install_forced_load_merge): a forced load of the co-op
-- slot while joined, outside the apply and its door (the apply reads the
-- file to merge into it), gets the waiting record's skill ranks (K lines,
-- the last rank wins) set into the table it returns, as merge_into_loaded
-- does at the switch: memory only, the file stays. Only the K lines: they
-- are what the level reads from that table (the hero's status) and what
-- reverted; won levels and xp reach the save at the session end anyway
-- (xp counts before that through pending_xp), and a forced load stays the
-- file's levels and xp for every other reader.
function M._on_forced_load(storage, idx, data)
  if M._save_state ~= "joined" or M._applying or M._door then return end
  if type(data) ~= "table" or type(data.heroes) ~= "table" then return end
  local coop_name = storage:get_slot_name(M.COOP_SLOT_IDX)
  if storage:get_slot_name(idx or storage.active_slot_idx) ~= coop_name then return end
  local entries, bad, skill_lines, _, shop = waiting_record()
  if not entries then return end
  -- TASK-715: the record's purse and bag too (the file's are older), so the
  -- next refused save of this table never notes them.
  if shop.lines > 0 then merge_shop(data, shop) end
  if #skill_lines == 0 then return end
  local changed = merge_skills(data, skill_lines, profile.is_kr1())
  log.info("Co-op record: %d skill lines set again after a forced slot load (not saved): "
    .. "%d changes, %d bad", #skill_lines, changed, bad)
end

-- TASK-477 L4: a record (coop_session.txt, _krf, _kro: file_names) is read
-- against the loaded game's levels and heroes (record_fields_ok), so a
-- campaign's record can be applied only while that game is loaded.
-- fuse_switch's commit calls this once the game's data and slot file are in,
-- before anything reads that save: a record left by a crash, or by a session
-- that ended on another game (TASK-455 fix 2: a borrow's xp too), is applied
-- then, and the slot caches are dropped so the map reads the file.
-- While joined (TASK-477 r1 item 3) the save is never written: the record is
-- merged into the slot table the game holds (load_slot: the map, the hero
-- room and the refused saves' K lines read it) and the file stays for the
-- session end. Lines applied or merged, else nil.
function M.apply_after_switch()
  if M._save_state == "joined" then return merge_into_loaded() end
  local applied = apply_record()
  if applied and applied > 0 then
    local ok, dropped = pcall(drop_slot_caches, get_storage())
    if not (ok and dropped) then log.error("Co-op record apply: slot cache not cleared") end
  end
  return applied
end

function M.coop_star_total()
  if not M._signals_installed then install_signals() end   -- slot-saved clears the cache
  if M._stars then return M._stars[1], M._stars[2], M._stars[3] end
  local total, heroic, iron = 0, 0, 0
  local storage = get_storage()
  local U = package.loaded["utils"]
  if storage and type(U) == "table" and type(U.count_stars) == "function"
      and file_exists(storage:get_slot_name(M.COOP_SLOT_IDX)) then
    local ok, data = pcall(storage.load_slot, storage, M.COOP_SLOT_IDX)
    if ok and type(data) == "table" and type(data.levels) == "table" then
      local counted, t, h, i = pcall(count_with_coop_won, U, data)
      if counted then total, heroic, iron = t or 0, h or 0, i or 0 end
    end
  end
  M._stars = { total, heroic, iron }
  return total, heroic, iron
end

--------------------------------------------------------------------------------
-- The host's level gate
--------------------------------------------------------------------------------

-- The host's level gate (design rule 8): the level is open in the host's own
-- co-op save (`levels` or `coop_won`). A peer's summary never opens a level.
function M.host_has_level(level_idx)
  if not whole_in(level_idx, 1, profile.last_level()) then return false end
  local storage = get_storage()
  if not storage then return false end
  local data = storage:load_slot(M.COOP_SLOT_IDX)
  if type(data) ~= "table" then return false end
  for _, key in ipairs({ "levels", "coop_won" }) do
    local t = data[key]
    if type(t) == "table" and type(t[level_idx]) == "table" then return true end
  end
  return false
end

--------------------------------------------------------------------------------
-- Level complete
--------------------------------------------------------------------------------

-- No save from here (design rule 1, TASK-145): the host's own victory save
-- and map init write its slot; the joiner's level end goes to the record.
-- Nothing calls it since TASK-147 (host_authority sends no mp_victory).
function M.on_level_complete(level_idx)
  log.debug("Level %s complete: nothing saved here", tostring(level_idx))
end

--------------------------------------------------------------------------------
-- Init
--------------------------------------------------------------------------------

function M.init(lockstep_ref)
  M._lockstep = lockstep_ref
  install()
  local is_host = type(lockstep_ref) == "table" and lockstep_ref.is_host == true
  if is_host and M._save_state == "joined" then
    -- A join that never finished, then Host: end that session first.
    M.on_session_end("now hosting")
    if M._save_state == "joined" then end_now("now hosting") end
  elseif not is_host then
    if M._save_state ~= "joined" then
      M._refused = 0
      M._append_capped = false
      M._skills_noted = {}
      M._ach_noted = {}
      M._shop_noted = {}
    end
    M._save_state = "joined"
    M._end_pending = false
  end
  log.info("Initialized (%s)", M._save_state)
end

return M
