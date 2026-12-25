-- Origins' Thunderbolt in KR1 and Frontiers (TASK-429a; docs/design/
-- cross-game-heroes.md T5, docs/research/thunderbolt-column.md section 4).
-- Origins' power 1 (`power_thunder_control`), its script, fx, slow, pops,
-- frames, sound, strings and upgrade icons come from the player's own Origins
-- install, mounted at kro/ by mod/content/xgame.lua, read at run time and
-- never copied into the mod.
--
-- Same pattern as the Frontiers loader (mod/content/xgame_loader.lua): every
-- kro/ read goes through xgame.origins_read (a fixed allowlist, a check that
-- the file comes from the mounted Origins exe, a size cap; not from_origins,
-- whose One Kingdom gate a thunder-only mount never passes). Origins'
-- components, templates, game_scripts and
-- game_templates run in a private environment against a private entity db
-- at every level (E:load rebuilds KR1's scripts and script_utils, so the
-- pass does too); only TEMPLATES are copied into the running game's db at the
-- end of E:load. Origins' all/ files are byte-identical to KR1's (2026 exes),
-- and Frontiers shares the same all/ files.
--
-- What this adds, per level, in KR1 or Frontiers (KR_GAME kr1 or kr2):
--   templates  TEMPLATES (no name clashes with KR1 or Frontiers)
--   frames     go_towers, go_decals stems untagged (neither game has them);
--              the power button icon and masks tagged kro__ (GUI frames);
--              png pages always tagged. Loaded once, kept.
--   animations ANIM_KEYS after every A:load
--   sounds     CommonLightning (Origins' three lightning oggs)
--   strings    POWER_THUNDER_* and thunder_level_* of the current locale
-- And once, on the map screen (M.load_icons): Origins' upgrade icons 21-25,
-- their Disabled_ twins and its Upgrades_BG_notxt (TASK-429a2: the column
-- takes the thunder emblem from it), tagged kro__ (KR1 and Frontiers have
-- their own frames of those names). Each icon is cut from its page into an
-- image of its own size and the page is not kept (TASK-437).
--
-- Levels get it only while xgame.thunder_wanted is on (xgame.want_thunder,
-- read at every A:load and E:load, so a mid-session switch takes effect at
-- the next level).
-- Not here (TASK-429b): calling xgame.want_thunder, the lobby pick, the cast path,
-- the upgrade column, the perks (applied to T("power_thunder_control") after
-- UP:patch_templates, which runs after this file's E:load copy).
--
-- Nothing here sends or reads a packet; every name is a literal in this file.
-- Not a sandbox (S291a-1): the files are bytecode; the one gate is that they
-- come from the Origins exe.
local log = require("mod.logger").get("XGAME")
local xlog = require("mod.logger").get("XSOUNDS")   -- TASK-506
local xgame = require("mod.content.xgame")

local M = {}

M.TAG = "kro__"
M.GAME = "kr3"                                   -- Origins' KR_GAME
M.HOME_GAMES = {kr1 = true, kr2 = true}          -- games that get the thunderbolt
M.ASSETS = "kro/_assets/kr3-desktop"

M.CHUNKS = {
  {key = "components", file = "kro/all/components.lua"},
  {key = "templates", file = "kro/all/templates.lua"},
  {key = "game_scripts", file = "kro/kr3/game_scripts.lua"},
  {key = "game_templates", file = "kro/kr3/game_templates.lua"},
}
M.ANIMATIONS_FILE = "kro/kr3/data/game_animations.lua"
M.SOUNDS_FILE = M.ASSETS .. "/sounds/sounds.lua"

-- kr3/game_templates.lua (2026 exe): the control :18707, the slow :18775, the
-- fx :18778-18842, the pops :111-116.
M.CONTROL = "power_thunder_control"
M.SLOW_MOD = "mod_power_thunder_slow"
M.TEMPLATES = {
  "power_thunder_control", "mod_power_thunder_slow",
  "fx_power_thunder_1", "fx_power_thunder_2",
  "fx_power_thunder_explosion", "fx_power_thunder_explosion_decal",
  "overlay_power_thunder_flash", "fx_power_thunder_drop", "fx_power_thunder_rain_splash",
  "pop_lightning1", "pop_lightning2", "pop_lightning3",
}
M.ANIM_KEYS = {"decal_power_thunder_explosion", "fx_power_thunder_explosion_half",
  "fx_power_thunder_rain_splash"}
M.SOUNDS = {"CommonLightning"}
M.STRING_PREFIXES = {"POWER_THUNDER_", "thunder_level_"}
M.STRING_SENTINEL = "POWER_THUNDER_NAME"
M.STRING_FALLBACK_LOCALE = "en"

-- refs: KR1 / Frontiers frames whose ref_scale is the scale to use (the first
-- one loaded). Level atlases:
M.LEVEL_REFS = {"main_icons_0001", "archer_tower_0001"}
M.ATLASES = {
  {file = "go_towers", tag = false,
    stems = {"ray_0001", "ray_0002", "ray_explosion_half_", "square_ffffff", "square_b8b8b8",
      "lightning_storm_rain_drop", "lightning_storm_rain_splash_", "elven_pops_0018",
      "elven_pops_0019", "elven_pops_0020"},
    -- TASK-705 (R17_V4): the Origins shop set shop_kro_wrath_of_elynia loads
    -- this same go_towers frame (W18-02); a name already held keeps that
    -- frame (same file, same art), as the loader's TASK-641 shared stems.
    shared = {"square_ffffff"}},
  {file = "go_decals", tag = false, stems = {"ray_explosion_decal_"}},
  {file = "gui_common", tag = true,
    stems = {"power_button_icons_0017", "power_button_mask_"}},
}
-- The power button as Origins draws it (all-desktop/game_gui.lua Power1Button,
-- IS_KR3 branch): icon 17 over the mask animation (frames 1-45).
M.POWER_ICON = M.TAG .. "power_button_icons_0017"
M.POWER_MASK_PREFIX = M.TAG .. "power_button_mask"

-- Map screen (load_icons): Origins kr3/upgrades.lua thunder_level_1-5 icons
-- 21-25; the upgrade screen draws "Upgrades_Icons_%04i" and "Disabled_" ..
-- that (all-desktop/screen_map.lua:3330, :3635). Upgrades_BG_notxt is the
-- one Origins screen_map frame of that stem (fullhd page screen_map-3).
M.ICON_REFS = {"Upgrades_Icons_0001"}
M.ICON_ATLAS = {file = "screen_map", tag = true,
  stems = {"Upgrades_Icons_0021", "Upgrades_Icons_0022", "Upgrades_Icons_0023",
    "Upgrades_Icons_0024", "Upgrades_Icons_0025", "Disabled_Upgrades_Icons_0021",
    "Disabled_Upgrades_Icons_0022", "Disabled_Upgrades_Icons_0023",
    "Disabled_Upgrades_Icons_0024", "Disabled_Upgrades_Icons_0025", "Upgrades_BG_notxt"}}
M.ICON_FIRST = 21
M.LEVELS = 5

M.MAX_DATA_BYTES = 1024 * 1024        -- atlas, sound and string tables
M.MAX_PNG_BYTES = 16 * 1024 * 1024
M.MAX_OGG_BYTES = 1024 * 1024
M.MAX_HASH_BYTES = 8 * 1024 * 1024    -- all CHUNKS + animations

M.installed = false
M.enabled = false
M.off_reason = nil
M.id = ""             -- "" or "kr3#<12 hex>"

local live = nil      -- engine modules (install opts in tests)
local chunks = {}     -- key -> compiled chunk
local data_fns = {}   -- file -> compiled data chunk, read once
local reported = {}   -- level error lines already logged at error
local anim_data = nil -- ANIM_KEYS picked from Origins' animations
local assets_done, sounds_done, icons_done, deps_checked = false, false, false, false
-- TASK-506: the S.sounds table the ids went into. sound_db:init (a campaign
-- switch, fuse_switch.commit) makes a new one and keeps S.sources, so they
-- go in again. checked_db: the table check_sounds last logged at info.
local sounds_db, checked_db = nil, nil
local icons_failed = nil  -- short reason once load_icons failed this session
local copied = {}     -- name -> template this level added
local own_frames = {} -- frame name -> the frame this file added (db_atlas)
local own_images = {} -- page key -> the page record this file added (db_images)
local own_shared = {} -- frame name -> true: put back only where the name is free
local level_pending = false

local MAX_REASON_LEN = 80

-- First line of an error, paths blanked, at most MAX_REASON_LEN (C7, S291a-6).
local function short(err)
  local s = tostring(err):match("^[^\n]*")
  s = s:gsub("%.%.%.[^'\"]-(:%d+:)", "<path>%1")
  s = s:gsub("%.%.%.[^'\"]*", "<path>")
  s = s:gsub("\\\\[^'\"]*", "<path>")
  s = s:gsub("%a:[/\\][^'\"]*", "<path>")
  return s:sub(1, MAX_REASON_LEN)
end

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
  log.info("thunder off: %s", reason)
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

-- TASK-705: true when a frame name is under the spec's shared stems: another
-- loader (an Origins shop set or port) may hold it, same file and art.
local function shared_frame(spec, name)
  return type(spec.shared) == "table" and matches_any(name, spec.shared)
end

local function list_set(list)
  local set = {}
  for _, v in ipairs(list) do set[v] = true end
  return set
end

local function data_fn(name)
  local c = data_fns[name]
  if c then return c.fn, c.data end
  local fn, data = xgame.origins_load_chunk(name, M.MAX_DATA_BYTES)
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

-- The running game, read on every call (TASK-400: the campaign switch).
local function home_game()
  return M.HOME_GAMES[rawget(_G, "KR_GAME")] == true
end

-- The lobby's switch (xgame.want_thunder), read on every call.
local function wanted()
  return xgame.thunder_wanted == true
end

--------------------------------------------------------------------------------
-- Templates: the private pass
--------------------------------------------------------------------------------

-- entity_db as Origins' chunks see it: the private db while the pass runs,
-- the running game's live db afterwards (the script creates fx, pops, mods
-- and damage at run time).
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

-- One run of Origins' template files. Returns the private db. keep (the
-- hero room page, TASK-488 step 2): entity_db stays the private db after the
-- pass, so the room's hero scripts find Origins' own templates.
local function run_pass(keep)
  local db = setmetatable({entities = {}, components = {}, last_id = 1},
    {__index = live.E})
  local pass = {db = db, loading = true}
  local loaded = {
    entity_db = make_entity_proxy(pass),
    scripts = setmetatable({}, {__index = live.scripts()}),
  }
  local env = setmetatable({KR_GAME = M.GAME}, {__index = _G})
  local function private_require(name)
    local v = loaded[name]
    if v ~= nil then return v end
    local fn = chunks[name]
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
  end)
  pass.loading = keep == true
  if not ok then error("template pass: " .. tostring(err), 0) end
  for _, name in ipairs(M.TEMPLATES) do
    if type(db.entities[name]) ~= "table" then error("template missing: " .. name, 0) end
  end
  return db
end

-- Origins-only template names the copied ones refer to (each would fail at
-- run time with "template not found"). Logged once, not fatal.
local function missing_deps(db)
  local allowed, missing, seen = list_set(M.TEMPLATES), {}, {}
  local function walk(t)
    if seen[t] then return end
    seen[t] = true
    for _, v in pairs(t) do
      if type(v) == "table" then
        walk(v)
      elseif type(v) == "string" and db.entities[v] and not allowed[v]
          and not live.E.entities[v] then
        missing[v] = true
      end
    end
  end
  for _, name in ipairs(M.TEMPLATES) do walk(db.entities[name]) end
  local out = {}
  for name in pairs(missing) do out[#out + 1] = name end
  table.sort(out)
  return out
end

local function add_templates()
  local db = run_pass()
  for _, name in ipairs(M.TEMPLATES) do
    if live.E.entities[name] then error("template collides: " .. name, 0) end
  end
  if not deps_checked then
    deps_checked = true
    local missing = missing_deps(db)
    if #missing > 0 then
      log.error("thunder refers to templates this game lacks: %s",
        short(table.concat(missing, ",")))
    end
  end
  for _, name in ipairs(M.TEMPLATES) do
    live.E.entities[name] = db.entities[name]
    copied[name] = db.entities[name]
  end
end

local function remove_templates()
  for name, t in pairs(copied) do
    if live.E.entities[name] == t then live.E.entities[name] = nil end
  end
  copied = {}
end

--------------------------------------------------------------------------------
-- Frames and png pages (loaded once, kept for the session)
--------------------------------------------------------------------------------

local function texture_size()
  local d = live.director()
  local size = d and d.params and d.params.texture_size
  if not xgame.ORIGINS_TEXTURE_SIZES[size] then error("texture size unknown", 0) end
  return size
end

local function ref_scale(refs)
  for _, name in ipairs(refs) do
    local f = live.I.db_atlas[name]
    if f and type(f.ref_scale) == "number" then return f.ref_scale end
  end
  error("no scale frame loaded", 0)
end

-- The frames the stems pick from one Origins atlas, and their pages.
local function pick_frames(spec, size)
  local dir = M.ASSETS .. "/images/" .. size
  local frames, why = data_table(dir .. "/" .. spec.file .. ".lua")
  if not frames then error("atlas " .. spec.file .. ": " .. tostring(why), 0) end
  local page_pat = "^" .. spec.file .. "%-%d+%.png$"
  local picked, pages = {}, {}
  for name, f in pairs(frames) do
    if type(name) == "string" and matches_any(name, spec.stems) then
      if type(f) ~= "table" or type(f.a_name) ~= "string" or not f.a_name:match(page_pat)
          or type(f.f_quad) ~= "table" or type(f.a_size) ~= "table" then
        error("bad frame in " .. spec.file, 0)
      end
      picked[name] = f
      pages[f.a_name] = true
    end
  end
  if next(picked) == nil then error("no frames in " .. spec.file, 0) end
  return picked, pages, dir
end

-- The images for the picked frames on page a_name when cropped (TASK-437):
-- each frame cut into an image of its own, keyed by the frame's name out (as
-- image_db:add_image keys one). Adds the cuts to images and name -> key to
-- cuts. Returns bytes kept, page bytes.
local function crop_frames(spec, picked, a_name, path, images, cuts)
  if not xgame.origins_size(path, M.MAX_PNG_BYTES) then error("page unreadable", 0) end
  local names, rects = {}, {}
  for name, f in pairs(picked) do
    if f.a_name == a_name then names[#names + 1] = name end
  end
  table.sort(names)
  for i, name in ipairs(names) do rects[i] = picked[name].f_quad end
  local res, kept, page_bytes = xgame.crop_page(live.IM, live.G, path, rects,
    spec.room and "room" or nil)
  if not res then error(kept, 0) end
  for i, name in ipairs(names) do
    local out = spec.tag and (M.TAG .. name) or name
    if live.I.db_images[out] then error("image collides: " .. out, 0) end
    images[out] = res[i]
    cuts[name] = out
  end
  return kept, page_bytes
end

-- crop (TASK-437): each frame gets an image of its own size cut from its
-- page, and the page is never kept. Returns bytes kept and page bytes
-- (cropped only).
local function load_atlas(spec, size, scale, crop)
  local picked, pages, dir = pick_frames(spec, size)
  for name in pairs(picked) do
    local out = spec.tag and (M.TAG .. name) or name
    if not shared_frame(spec, name) then
      if live.I.db_atlas[out] then error("frame collides: " .. out, 0) end
    end
  end
  local images, cuts, kept, page_bytes = {}, {}, 0, 0
  for a_name in pairs(pages) do
    local path = dir .. "/" .. a_name
    local key = M.TAG .. a_name:gsub("%.png$", "")
    if crop then
      local k, pb = crop_frames(spec, picked, a_name, path, images, cuts)
      kept, page_bytes = kept + k, page_bytes + pb
    elseif not live.I.db_images[key] then
      if not xgame.origins_size(path, M.MAX_PNG_BYTES) then error("page unreadable", 0) end
      local ok, im = pcall(live.G.newImage, path)
      if not ok or not im then error("page not loaded", 0) end
      local w, h = im:getDimensions()
      images[key] = {im, w, h}
    end
  end
  -- Pages first, then frames, so no frame ever points at a missing page.
  for key, rec in pairs(images) do live.I.db_images[key] = rec end
  if crop then
    for key in pairs(images) do own_images[key] = live.I.db_images[key] end
  else
    for a_name in pairs(pages) do
      local key = M.TAG .. a_name:gsub("%.png$", "")
      own_images[key] = live.I.db_images[key]
    end
  end
  local group = M.TAG .. spec.file
  for name, f in pairs(picked) do
    local nf = {}
    for k, v in pairs(f) do nf[k] = v end
    nf.alias = {}
    nf.group = group
    nf.atlas = M.TAG .. f.a_name:gsub("%.png$", "")
    nf.ref_scale = scale
    if cuts[name] then
      -- The frame is its whole cut image (trim and size unchanged).
      local w, h = f.f_quad[3], f.f_quad[4]
      nf.atlas, nf.f_quad, nf.a_size = cuts[name], {0, 0, w, h}, {w, h}
    end
    nf.quad = live.G.newQuad(nf.f_quad[1], nf.f_quad[2], nf.f_quad[3], nf.f_quad[4],
      nf.a_size[1], nf.a_size[2])
    local out = spec.tag and (M.TAG .. name) or name
    -- TASK-705: a shared name keeps the frame already there.
    local shared = shared_frame(spec, name)
    if not (shared and live.I.db_atlas[out]) then live.I.db_atlas[out] = nf end
    own_frames[out] = nf
    if shared then own_shared[out] = true end
    -- Repeated animation frames are stored once, under alias names.
    for _, alias in ipairs(type(f.alias) == "table" and f.alias or {}) do
      local a = spec.tag and (M.TAG .. tostring(alias)) or tostring(alias)
      if matches_any(tostring(alias), spec.stems) and not live.I.db_atlas[a] then
        live.I.db_atlas[a] = nf
        own_frames[a] = nf
      end
    end
  end
  return kept, page_bytes
end

-- The untagged frames share Origins' own names. A One Kingdom stage of
-- Origins in this exe loads and then unloads Origins' go_towers / go_decals,
-- which replaces and then removes frames of those names (image_db
-- unload_atlas drops frames by group). Its purge_atlas then drops every
-- db_images page no frame points at, ours included (image_db.lua:336-356).
-- So every level puts our pages back, then our frames.
local function restore_frames()
  local images = live.I.db_images
  for key, rec in pairs(own_images) do
    if images[key] ~= rec then images[key] = rec end
  end
  local db = live.I.db_atlas
  for name, nf in pairs(own_frames) do
    if db[name] ~= nf and not (own_shared[name] and db[name]) then db[name] = nf end
  end
end

local function add_assets()
  if assets_done then return restore_frames() end
  local size = texture_size()
  local scale = ref_scale(M.LEVEL_REFS)
  for _, spec in ipairs(M.ATLASES) do load_atlas(spec, size, scale) end
  assets_done = true
end

--------------------------------------------------------------------------------
-- Sounds (once), strings, animations
--------------------------------------------------------------------------------

local function sound_defs()
  local defs, why = data_table(M.SOUNDS_FILE)
  if not defs then error("sounds: " .. tostring(why), 0) end
  for _, id in ipairs(M.SOUNDS) do
    local d = defs[id]
    if type(d) ~= "table" or type(d.files) ~= "table" then error("sound missing: " .. id, 0) end
    if live.S.sounds[id] then error("sound collides: " .. id, 0) end
    if not live.S.source_groups[d.source_group] then error("sound group unknown: " .. id, 0) end
    for _, fn in ipairs(d.files) do
      if type(fn) ~= "string" or not fn:match("^[%w_]+%.ogg$") then error("bad sound file", 0) end
      if not xgame.origins_size(M.ASSETS .. "/sounds/files/" .. fn, M.MAX_OGG_BYTES) then
        error("sound unreadable: " .. id, 0)
      end
    end
  end
  return defs
end

local function add_sounds()
  if sounds_done and live.S.sounds == sounds_db then return end
  local again = sounds_done
  local defs = sound_defs()
  local S = live.S
  for _, id in ipairs(M.SOUNDS) do
    local d = defs[id]
    local files = {}
    for i, fn in ipairs(d.files) do
      local tagged = M.TAG .. fn
      if not S.sources[tagged] then
        local ok, src = pcall(live.audio.newSource, M.ASSETS .. "/sounds/files/" .. fn, "static")
        if not ok or not src then error("sound not loaded", 0) end
        S.sources[tagged] = {src}
        S.source_uses[tagged] = 1
      end
      files[i] = tagged
    end
    local def = {}
    for k, v in pairs(d) do def[k] = v end
    def.files = files
    S.sounds[id] = def
    S.sound_extras[id] = {}
  end
  sounds_db = S.sounds
  sounds_done = true
  if again then xlog.info("re-added %d sounds after a sound_db reset: thunder", #M.SOUNDS) end
end

-- TASK-506 (finish line 1): the thunder's sound ids, read from the live
-- sound table at level start. Info on the first level with a sound table
-- (each leg), debug after.
local function check_sounds()
  local S = live.S
  local say = checked_db == S.sounds and xlog.debug or xlog.info
  checked_db = S.sounds
  for _, id in ipairs(M.SOUNDS) do
    say("check thunder: sound %s %s", id, S.sounds[id] ~= nil and "present" or "MISSING")
  end
end

-- Origins' locale of the same name, else English (Origins' own text).
local function strings_locale(locale)
  if xgame.ORIGINS_LOCALES[locale] then return locale end
  return M.STRING_FALLBACK_LOCALE
end

local function add_strings()
  local i18n = live.i18n
  local msgs = i18n.msgs[i18n.current_locale]
  if type(msgs) ~= "table" or msgs[M.STRING_SENTINEL] then return end
  local file = M.ASSETS .. "/strings/" .. strings_locale(i18n.current_locale) .. ".lua"
  local t, why = data_table(file)
  if not t then error("strings: " .. tostring(why), 0) end
  for k, v in pairs(t) do
    if type(v) == "string" and msgs[k] == nil then
      for _, pre in ipairs(M.STRING_PREFIXES) do
        if starts_with(k, pre) then msgs[k] = v end
      end
    end
  end
end

local function add_animations(adb)
  for k, v in pairs(anim_data) do
    if adb.db[k] == nil then
      local c = {}
      for kk, vv in pairs(v) do c[kk] = vv end
      adb.db[k] = c
    end
  end
end

local function pick_animations()
  local t, why = data_table(M.ANIMATIONS_FILE)
  if not t or type(t.animations) ~= "table" then error("animations: " .. tostring(why), 0) end
  local out = {}
  for _, k in ipairs(M.ANIM_KEYS) do
    if type(t.animations[k]) ~= "table" then error("animation missing: " .. k, 0) end
    out[k] = t.animations[k]
  end
  return out
end

local function apply_level()
  copied = {}
  add_assets()
  add_sounds()
  add_strings()
  add_templates()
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
    audio = love.audio,
    require = require,
    scripts = function() return package.loaded["scripts"] or require("scripts") end,
    director = function() return package.loaded["director"] end,
  }
end

-- Compiles CHUNKS and hashes them with the animations: name, "\n", size,
-- "\n", bytes each, in list order. Returns the 12-hex hash.
local function read_chunks(hash_string)
  local parts, total = {}, 0
  local function add(name, data)
    total = total + #data
    if total > M.MAX_HASH_BYTES then error("files too large", 0) end
    parts[#parts + 1] = name .. "\n" .. #data .. "\n" .. data
  end
  for _, c in ipairs(M.CHUNKS) do
    local fn, data = xgame.origins_load_chunk(c.file)
    if not fn then error(c.file:match("[^/]+$") .. ": " .. tostring(data), 0) end
    chunks[c.key] = fn
    add(c.file, data)
  end
  local fn, data = data_fn(M.ANIMATIONS_FILE)
  if not fn then error("game_animations.lua: " .. tostring(data), 0) end
  add(M.ANIMATIONS_FILE, data)
  return hash_string(table.concat(parts))
end

-- A dry run of everything a level loads (design P5): the atlas tables, the
-- frames and every png page sized, the sound defs and every ogg sized, the
-- strings table. Nothing is loaded.
local function dry_run()
  local size = texture_size()
  for _, spec in ipairs(M.ATLASES) do
    local _, pages, dir = pick_frames(spec, size)
    for a_name in pairs(pages) do
      if not xgame.origins_size(dir .. "/" .. a_name, M.MAX_PNG_BYTES) then
        error("page unreadable in " .. spec.file, 0)
      end
    end
  end
  sound_defs()
  local file = M.ASSETS .. "/strings/" .. strings_locale(live.i18n.current_locale) .. ".lua"
  local fn, why = data_fn(file)
  if not fn then error("strings: " .. tostring(why), 0) end
end

local function on_e_load()
  local is_level = level_pending
  level_pending = false
  if not M.enabled then return end
  if not wanted() then
    log.debug("thunder switch off: thunder not added")
  elseif not home_game() then
    log.debug("E:load outside KR1/KRF: thunder not added")
  elseif not is_level then
    log.debug("E:load outside a level: thunder not added")
  else
    local ok, err = pcall(apply_level)
    if not ok then
      -- Off for the session: a retry would meet its own half load (frames or
      -- sounds already in) and log a wrong reason (WARDEN-247 item 2).
      level_error("thunder not added this level", err)
      M.off(err)
    else
      check_sounds()
    end
  end
end

local function wrap_loads()
  local E, A = live.E, live.A
  if not E._mp_xthunder_original_load then
    E._mp_xthunder_original_load = E.load
    E.load = function(self, ...)
      local r = E._mp_xthunder_original_load(self, ...)
      on_e_load()
      return r
    end
  end
  if not A._mp_xthunder_original_load then
    A._mp_xthunder_original_load = A.load
    A.load = function(self, ...)
      local r = A._mp_xthunder_original_load(self, ...)
      level_pending = home_game() and wanted()
      if M.enabled and level_pending then
        local ok, err = pcall(add_animations, self)
        if not ok then level_error("thunder animations not added", err) end
      end
      return r
    end
  end
end

local function do_install(opts)
  local res = xgame.origins_result
  if not (res and res.rc == 1) then return off("origins not mounted") end
  live = opts.live or default_live()
  local hash_string = opts.hash_string
  if not hash_string then hash_string = require("mod.net.version_check").hash_string end
  local hash = read_chunks(hash_string)
  run_pass()                                    -- fails here, not in a level
  anim_data = pick_animations()
  dry_run()
  wrap_loads()
  M.id = M.GAME .. "#" .. hash
  M.enabled = true
  log.info("thunder on: templates=%d animations=%d id=%s", #M.TEMPLATES, #M.ANIM_KEYS, M.id)
end

-- Once per process, after xgame.want_thunder(true) mounted kro/ (TASK-429b
-- decides when; a One Kingdom mount serves too) and after love.load. Never
-- throws. Returns M.enabled.
-- opts: tests only (live, hash_string).
function M.install(opts)
  if M.installed then return M.enabled end
  M.installed = true
  local ok, err = pcall(do_install, opts or {})
  if not ok then off(err) end
  return M.enabled
end

-- Turns the thunderbolt off for the session and takes this level's
-- templates back out. Never throws.
function M.off(reason)
  off(reason)
  if live then pcall(remove_templates) end
end

-- "" or "kr3#<12 hex>" (the Origins files this session runs).
function M.content_id() return M.enabled and M.id or "" end

-- TEMPLATES this level copied into the running game's db and still there
-- (S291a-3): empty before a level, after a failed one, and when off.
function M.template_names()
  local out = {}
  if not M.enabled or not live then return out end
  for _, name in ipairs(M.TEMPLATES) do
    local t = copied[name]
    if t ~= nil and live.E.entities[name] == t then out[#out + 1] = name end
  end
  return out
end

-- True when power_thunder_control is in the running game's db this level.
function M.ready()
  if not M.enabled or not live then return false end
  local t = copied[M.CONTROL]
  return t ~= nil and live.E.entities[M.CONTROL] == t
end

-- The upgrade screen's frame name for thunder level 1-5 (disabled = the
-- greyed twin), or nil. Valid once load_icons returned true.
function M.icon_frame(level, disabled)
  level = tonumber(level)
  if not level or level < 1 or level > M.LEVELS or level % 1 ~= 0 then return nil end
  local name = string.format("Upgrades_Icons_%04i", M.ICON_FIRST + level - 1)
  return M.TAG .. (disabled and "Disabled_" or "") .. name
end

-- Z3 (low-2GB audit 2026-12-21): the cut page (32 MiB of ImageData, Origins
-- screen_map-3) is garbage once crop_page returns, but the game's per-frame
-- GC step only frees it when a cycle ends, so the KR1 map entry still pays
-- it in low 2 GB. load_icons cuts once per session, on the map screen (never
-- in a level), so one full collection right after frees it at once. One
-- info line: the Lua heap and world_cache's low 2 GB read (when loaded)
-- before and after. Never throws.
local function low2g_text()
  local wc = package.loaded["mod.coop.world_cache"]
  if type(wc) ~= "table" or type(wc.low2g) ~= "function" then return "n/a" end
  local ok, free, largest = pcall(wc.low2g)
  if not (ok and type(free) == "number" and type(largest) == "number") then return "n/a" end
  return string.format("%.1f/%.1f", free, largest)
end

local function free_page()
  local lua_mb, low = collectgarbage("count") / 1024, low2g_text()
  local ok = pcall(collectgarbage, "collect")
  log.info("[MEM] thunder page freed%s: lua_mb %.1f -> %.1f, low2g free/largest %s -> %s",
    ok and "" or " (collect failed)", lua_mb, collectgarbage("count") / 1024, low,
    low2g_text())
end

-- Loads Origins' upgrade icons, its Upgrades_BG_notxt and the strings, once,
-- on the map screen (KR1's screen_map frames must be loaded: their scale is
-- used). A later call in KR1 or Frontiers puts our pages and frames back, as
-- a level does. Returns true, or false and a short reason (logged once).
-- Never throws.
function M.load_icons()
  if not M.enabled then return false, "thunder off" end
  if icons_done then
    if home_game() then restore_frames() end
    return true
  end
  if icons_failed then return false, icons_failed end
  local kept, page_bytes = 0, 0
  local ok, err = pcall(function()
    kept, page_bytes = load_atlas(M.ICON_ATLAS, texture_size(), ref_scale(M.ICON_REFS), true)
    add_strings()
  end)
  free_page()   -- Z3: the page and its cuts' ImageData have no reference left
  if not ok then
    -- Failed for the session, as a level does (no retry into a half load).
    icons_failed = short(err)
    level_error("thunder icons not loaded", err)
    return false, icons_failed
  end
  icons_done = true
  -- Once per session: the icons are cut from their pages, the pages not kept.
  log.info("thunder icons loaded: %d bytes kept of %d page bytes", kept, page_bytes)
  return true
end

--------------------------------------------------------------------------------
-- The Origins hero room page (TASK-488 step 2, proposal for the content-porter)
--------------------------------------------------------------------------------

-- ui/hero_pages.lua shows Origins' own hero room on KR1's map, as
-- xgame_loader.load_room serves Frontiers' (step 1). Its frames come from
-- Origins' screen_map atlas, cropped and all tagged kro__ (the room code
-- names frames KR1 and Frontiers also have; the page looks the tagged name
-- up first). kr3_title_bg is the Origins room's skills title
-- (all-desktop/screen_map.lua:5534, IS_KR3). Not mapButtons_portrait_hero_:
-- the page keeps the room's map-button face to itself. room: 196 frames
-- come from one page (screen_map-4), xgame.crop_page's room cap.
M.ROOM_ATLAS = {file = "screen_map", tag = true, room = true,
  stems = {"heroroom_", "hero_bar_", "portrait_notxt_", "levelSelect_closeBtn_", "kr3_title_bg"}}
M.ROOM_SLOT_TEMPLATE = "kro/kr3/data/slot_template.lua"
-- Code, not data, like Frontiers' (the same four requires and two globals):
-- run locked by xgame_loader.room_map_data (S488-3).
M.ROOM_MAP_DATA = "kro/kr3-desktop/data/map_data.lua"
-- TASK-446 W10b: the games apart from KR1 where load_room loads too:
-- Frontiers, so its 3-game ring offers Origins' room (as xgame_loader's
-- ROOM_HOST_GAMES; read by xgame_heroes.room_games).
M.ROOM_HOST_GAMES = {kr2 = true}
M.ROOM_STRING_KEY = "^[%u%d_]+$"      -- a hero's i18n key, upper-cased
local room = nil      -- {db, slot_template, map_data}, or {failed = why}

-- Origins' template files, compiled once (install reads them too).
local function room_chunks()
  if chunks.components then return end
  for _, c in ipairs(M.CHUNKS) do
    local fn, why = xgame.origins_load_chunk(c.file)
    if not fn then error(c.file:match("[^/]+$") .. ": " .. tostring(why), 0) end
    chunks[c.key] = fn
  end
end

-- The plain values map_data reads from KR1's globals.
local function room_live()
  local gg, i18n = rawget(_G, "GGLabel"), live.i18n
  local st = type(gg) == "table" and rawget(gg, "static") or nil
  return {ref_h = type(st) == "table" and st.ref_h or nil, REF_H = rawget(_G, "REF_H"),
    locale = type(i18n) == "table" and i18n.current_locale or nil}
end

-- The room's hero text (<KEY>_CLASS, _NAME, _<SKILL>_TITLE ...;
-- screen_map.lua:149-161, :6219) of each row's hero, from Origins' strings
-- of the current locale: a key KR1 already has stays KR1's.
local function room_prefixes(rows, db)
  local prefixes = {}
  for _, r in ipairs(rows) do
    local t = db.entities[r.name]
    local key = type(t) == "table" and type(t.info) == "table" and t.info.i18n_key or r.name
    key = string.upper(tostring(key))
    if not key:match(M.ROOM_STRING_KEY) then error("bad hero key: " .. r.name, 0) end
    prefixes[#prefixes + 1] = key .. "_"
  end
  return prefixes
end

-- The picks per Origins locale (the file is read once each) and the msgs
-- tables already filled. A fuse switch puts a fresh strings table in
-- i18n.msgs (fuse_switch commit:strings), so a table not seen yet is filled
-- again, cached calls included (TASK-665 twin).
local room_picks = {}
local room_filled = setmetatable({}, {__mode = "k"})

local function add_room_strings(prefixes)
  local i18n = live.i18n
  local msgs = i18n.msgs[i18n.current_locale]
  if type(msgs) ~= "table" or room_filled[msgs] then return end
  local locale = strings_locale(i18n.current_locale)
  local picked = room_picks[locale]
  if not picked then
    local t, why = data_table(M.ASSETS .. "/strings/" .. locale .. ".lua")
    if not t then error("strings: " .. tostring(why), 0) end
    picked = {}
    for k, v in pairs(t) do
      if type(k) == "string" and type(v) == "string" then
        for _, pre in ipairs(prefixes) do
          if starts_with(k, pre) then picked[k] = v end
        end
      end
    end
    room_picks[locale] = picked
  end
  for k, v in pairs(picked) do
    if msgs[k] == nil then msgs[k] = v end
  end
  room_filled[msgs] = true
end

-- The room's parts, loaded on the KR1 map once per session (later calls put
-- the frames back, as load_icons, and the strings into a msgs table a game
-- switch put in): a template db of its own (run_pass(true), every Origins
-- hero), the slot template, map_data, the room frames, the heroes'
-- strings. Needs the Origins mount, not the thunderbolt (install).
-- A failed load is final for the session. Returns the parts, or nil and a
-- short reason. Never throws.
-- The room atlas alone (frames and cropped images), noted in room.atlas so
-- release_room_atlas drops exactly these and nothing the levels use.
local function load_room_frames()
  local before_f, before_i = {}, {}
  for k in pairs(own_frames) do before_f[k] = true end
  for k in pairs(own_images) do before_i[k] = true end
  load_atlas(M.ROOM_ATLAS, texture_size(), ref_scale(M.ICON_REFS), true)
  local a = {frames = {}, images = {}}
  for k, nf in pairs(own_frames) do
    if not before_f[k] then a.frames[k] = nf end
  end
  for k, rec in pairs(own_images) do
    if not before_i[k] then a.images[k] = rec end
  end
  room.atlas = a
end

-- Frees the room page's frames and images (the big screen_map crops) so
-- they leave memory; load_room puts them back on the next open. Call when
-- a battle starts (low2g: they cost the largest free block). Safe any time:
-- no-op if the room is not loaded. Level atlases are untouched.
function M.release_room_atlas()
  local a = room and room.atlas
  if not a then return false end
  local db, images = live.I.db_atlas, live.I.db_images
  for k, nf in pairs(a.frames) do
    if db[k] == nf then db[k] = nil end
    if own_frames[k] == nf then own_frames[k] = nil end
  end
  for k, rec in pairs(a.images) do
    if images[k] == rec then images[k] = nil end
    if own_images[k] == rec then own_images[k] = nil end
  end
  room.atlas = nil
  return true
end

function M.load_room()
  local running = rawget(_G, "KR_GAME")
  if running ~= "kr1" and M.ROOM_HOST_GAMES[running] ~= true then
    return nil, "not in KR1"
  end
  local res = xgame.origins_result
  if not (res and res.rc == 1) then return nil, "origins not mounted" end
  if room and room.failed then return nil, room.failed end
  if room then
    restore_frames()
    if not room.atlas then
      local oka, aerr = pcall(load_room_frames)
      if not oka then level_error("hero room frames not reloaded", aerr) end
    end
    local oks, serr = pcall(add_room_strings, room.string_prefixes)
    if not oks then level_error("hero room strings not refilled", serr) end
    return room
  end
  local ok, err = pcall(function()
    live = live or default_live()
    if not live.I.db_atlas[M.ICON_REFS[1]] then error("map not loaded", 0) end
    local okl, loader = pcall(require, "mod.content.xgame_loader")
    if not okl or type(loader) ~= "table" or type(loader.room_map_data) ~= "function" then
      error("no map data sandbox", 0)
    end
    local r, why = {}, nil
    r.slot_template, why = data_table(M.ROOM_SLOT_TEMPLATE)
    if not r.slot_template then error("slot template: " .. tostring(why), 0) end
    local md_fn
    md_fn, why = data_fn(M.ROOM_MAP_DATA)
    if not md_fn then error("map data: " .. tostring(why), 0) end
    r.map_data = loader.room_map_data(md_fn, room_live())
    room_chunks()
    r.db = run_pass(true)
    -- w26b-05 (TASK-703 c): a ranged hero's info.fn is the running game's
    -- hero_basic.get_info_ranged, whose E lacks Origins' bullets
    -- ("scripts.lua:1350 ... local 'b'"): bound to this db as Frontiers' room.
    if type(loader.bind_room_info) == "function" then
      local oks, shared = pcall(live.scripts)
      loader.bind_room_info(r.db, oks and type(shared) == "table" and shared.hero_basic or nil)
    end
    r.string_prefixes = room_prefixes(r.map_data.hero_data, r.db)
    add_room_strings(r.string_prefixes)
    room = r
    load_room_frames()
  end)
  if not ok then
    if err == "map not loaded" then return nil, err end   -- tried again on the map
    room = {failed = short(err)}
    level_error("hero room page not loaded", err)
    return nil, room.failed
  end
  log.info("XHERO Origins room page loaded: %d heroes", #room.map_data.hero_data)
  return room
end

return M
