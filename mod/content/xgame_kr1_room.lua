-- KR1's hero room page inside Frontiers and Origins (TASK-666; security
-- review S666 r2, conditions R1-R11). The KR1 exe of a One Kingdom session,
-- with KR_GAME kr2 or kr3 loaded, shows KR1's own hero room as a page of
-- mod/ui/hero_pages.lua (TASK-665, the designer's). This file gives that page
-- its parts (xgame_heroes.room_kit("kr1")); it builds no view and touches no
-- KUI class, no live kui_db and no _G name (R4, R5 are the page's).
--
-- Every read is under kr1x/ (xgame.mount_kr1, the running KR1 exe mounted
-- again) through xgame.kr1_size / kr1_read / kr1_load_chunk, gated on
-- xgame.kr1_result.rc == 1 (R9, round-1 C1):
--   template   kr1-desktop/data/kui_templates/hero_room_view.lua, 64 KiB cap,
--              a leading UTF-8 BOM stripped, run once in a locked sandbox
--              (R2: v and ctx.cjk only), its output walked and checked (R3),
--              then a fresh plain copy per kit call
--   map_data   kr1-desktop/data/map_data.lua, code: run only through
--              xgame_loader.room_map_data's sandbox (S488-3)
--   slot       kr1/data/slot_template.lua, plain data (empty env)
--   templates  all/components, all/templates, kr1/game_templates in a
--              private pass against a private db (run_pass(true)): the room
--              reads each hero's template (info.i18n_key ...), never the
--              running game's db; KR1's game_scripts is not run (the room
--              runs no hero script), so a script name reads as an empty table
--   strings    the room's keys and its heroes' keys of the current locale,
--              only where the running game has none (msgs[k] == nil), and
--              again into each new msgs table a game switch puts in
--   frames     every frame of screen_map_hero_room, each page kept whole
--              (xgame.whole_page, R7 option a: Elora's page has 782 frames),
--              and screen_map's heroroom_ and levelSelect_closeBtn_ frames
--              (the thumbs, the lock, the back, the close button) cut from
--              their pages (xgame.crop_page, room cap); all tagged kr1__ (R8:
--              Frontiers and Origins have heroroom_bg and
--              levelSelect_closeBtn_ too); any name already in db_atlas or
--              db_images is an error, never a fallback
-- Loaded on first use, once per session; a failed load is final.
--
-- Nothing here sends or reads a packet. Every file name is a literal here or
-- built from a checked texture size and a checked atlas page name.
local log = require("mod.logger").get("XGAME")
local xgame = require("mod.content.xgame")

local M = {}

M.TAG = "kr1__"
M.GAME = "kr1"                               -- KR1's KR_GAME (the pass's)
M.HOME_GAMES = {kr2 = true, kr3 = true}      -- games that show the KR1 page
M.ASSETS = "kr1x/_assets/kr1-desktop"

M.CHUNKS = {
  {key = "components", file = "kr1x/all/components.lua"},
  {key = "templates", file = "kr1x/all/templates.lua"},
  {key = "game_templates", file = "kr1x/kr1/game_templates.lua"},
}
M.ROOM_MAP_DATA = "kr1x/kr1-desktop/data/map_data.lua"
M.ROOM_SLOT_TEMPLATE = "kr1x/kr1/data/slot_template.lua"

-- R1: the template, read under a fixed chunk name with its own cap (the
-- 2026 file is 11,591 bytes of bytecode; the 2021 source 21,634 with a BOM).
M.TEMPLATE_FILE = "kr1x/kr1-desktop/data/kui_templates/hero_room_view.lua"
M.TEMPLATE_CHUNK = "=kr1_hero_room_view"
M.MAX_TEMPLATE_BYTES = 64 * 1024
local BOM = "\239\187\191"

-- R3: the walk's caps and the classes the template may name.
M.TEMPLATE_DEPTH = 16
M.TEMPLATE_TABLES = 4096
M.TEMPLATE_STRING_MAX = 256
M.TEMPLATE_ROOT_CLASS = "HeroRoomViewKR1"
M.TEMPLATE_CLASSES = {KView = true, KImageView = true, KImageButton = true, GGLabel = true,
  GGPanelHeader = true, GGDoneButton = true, HPAni = true, HeroNameLabel = true,
  HeroStatDots = true, GGKR1SelectButton = true}
M.TEMPLATE_KEYS_REFUSED = {WHEN = true, UNLESS = true, template_name = true,
  _template_table = true}

M.MAX_DATA_BYTES = 1024 * 1024        -- atlas (430,121), strings (159,270 ru)
M.MAX_PNG_BYTES = 16 * 1024 * 1024    -- the largest page is 4,692,022
-- The running game's map frames whose ref_scale the KR1 frames take (the
-- first one loaded): the map must be loaded first.
M.MAP_REFS = {"mapButtons_portrait_hero_0001", "Upgrades_Icons_0001"}
M.ROOM_ATLAS = "screen_map_hero_room"            -- every frame, whole pages
M.MAP_ATLAS = {file = "screen_map", stems = {"heroroom_", "levelSelect_closeBtn_"}}
M.FRAME_NAME = "^[%a_][%w_]*$"
M.FRAME_NAME_MAX = 64

-- The room's own text keys (template text_key / label_text_key, and
-- all-desktop/screen_map.lua:5031 MAP_HERO_ROOM_UNLOCK); the heroes' keys
-- come from each row (<KEY>_NAME, _DESCRIPTION, _SPECIAL ...).
M.STRING_KEYS = {"BUTTON_DONE", "HERO ROOM", "MAP_HEROROOM_BIO", "MAP_HERO_ROOM_DESELECT",
  "MAP_HERO_ROOM_SELECT", "MAP_HERO_ROOM_UNLOCK", "Select hero", "Special abilities"}
M.ROOM_STRING_KEY = "^[%u%d_]+$"
M.STRING_FALLBACK_LOCALE = "en"
M.NO_INSTALL = "no KR1 install"

local MAX_REASON_LEN = 80

local live = nil         -- engine modules (load_room opts in tests)
local chunks = {}        -- key -> compiled chunk
local room = nil         -- the parts, or {failed = why}
local own_frames = {}    -- tagged frame name -> the frame this file added
local own_images = {}    -- tagged page key -> the page record this file added
local no_install_said = false
local reported = {}

-- First line of an error, paths blanked, at most MAX_REASON_LEN (as the
-- thunder file's).
local function short(err)
  local s = tostring(err):match("^[^\n]*")
  s = s:gsub("%.%.%.[^'\"]-(:%d+:)", "<path>%1")
  s = s:gsub("%.%.%.[^'\"]*", "<path>")
  s = s:gsub("\\\\[^'\"]*", "<path>")
  s = s:gsub("%a:[/\\][^'\"]*", "<path>")
  return s:sub(1, MAX_REASON_LEN)
end

local function once_error(what, err)
  local line = what .. ": " .. short(err)
  if reported[line] then
    log.debug("%s", line)
  else
    reported[line] = true
    log.error("%s", line)
  end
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

-- The running game, read on every call (the campaign switch).
local function home_game()
  return M.HOME_GAMES[rawget(_G, "KR_GAME")] == true
end

local function mounted()
  local res = xgame.kr1_result
  return type(res) == "table" and res.rc == 1
end

local function default_live()
  return {
    E = require("entity_db"),
    I = require("klove.image_db"),
    i18n = require("i18n"),
    G = love.graphics,
    IM = love.image,
    require = require,
    scripts = function() return package.loaded["scripts"] or require("scripts") end,
    director = function() return package.loaded["director"] end,
  }
end

-- A data chunk (a plain table) run with no globals at all.
local function data_table(name)
  local fn, why = xgame.kr1_load_chunk(name, M.MAX_DATA_BYTES)
  if not fn then return nil, why end
  setfenv(fn, {})
  local ok, t = pcall(fn)
  if not ok or type(t) ~= "table" then return nil, "bad data" end
  return t
end

--------------------------------------------------------------------------------
-- The template (R1-R3)
--------------------------------------------------------------------------------

local function sandbox_v(x, y)
  if type(x) ~= "number" or type(y) ~= "number" then error("v: not two numbers", 0) end
  return {x = x, y = y}
end

-- ctx.cjk(default, zh, ja, ko) as i18n:cjk picks (all/i18n.lua:70-86), on
-- a copied locale string; all four must be numbers.
local function make_cjk(locale)
  return function(default, zh, ja, ko)
    if type(default) ~= "number" or type(zh) ~= "number" or type(ja) ~= "number"
        or type(ko) ~= "number" then
      error("cjk: not four numbers", 0)
    end
    if locale == "zh-Hans" or locale == "zh-Hant" then return zh end
    if locale == "ja" then return ja end
    if locale == "ko" then return ko end
    return default
  end
end

local function key_ok(k)
  if type(k) == "string" then return #k <= M.TEMPLATE_STRING_MAX end
  return type(k) == "number" and k >= 1 and k % 1 == 0
end

local function value_ok(v)
  local t = type(v)
  if t == "string" then return #v <= M.TEMPLATE_STRING_MAX end
  if t == "number" then return v == v end
  return t == "boolean"
end

-- R3: an iterative walk (no recursion), at most TEMPLATE_DEPTH deep and
-- TEMPLATE_TABLES tables visited (a table reached twice counts twice, so a
-- shared or cyclic table ends at the caps). Throws on the first refusal.
function M.check_template(root)
  if type(root) ~= "table" then error("template: not a table", 0) end
  local stack, n = {{root, 1}}, 0
  while #stack > 0 do
    local item = table.remove(stack)
    local t, depth = item[1], item[2]
    n = n + 1
    if n > M.TEMPLATE_TABLES then error("template: too many tables", 0) end
    if depth > M.TEMPLATE_DEPTH then error("template: too deep", 0) end
    if getmetatable(t) ~= nil then error("template: metatable", 0) end
    for k, v in next, t do
      if not key_ok(k) then error("template: bad key", 0) end
      if M.TEMPLATE_KEYS_REFUSED[k] then error("template: refused key " .. k, 0) end
      if type(v) == "table" then
        stack[#stack + 1] = {v, depth + 1}
      elseif not value_ok(v) then
        error("template: bad value", 0)
      end
    end
    local class = rawget(t, "class")
    if t == root then
      if class ~= M.TEMPLATE_ROOT_CLASS then error("template: bad root class", 0) end
    elseif class ~= nil and not M.TEMPLATE_CLASSES[class] then
      error("template: class refused", 0)
    end
  end
  return true
end

-- A fresh copy of a checked template (depth already capped by the walk).
local function plain_copy(t)
  local out = {}
  for k, v in next, t do
    if type(v) == "table" then out[k] = plain_copy(v) else out[k] = v end
  end
  return out
end

-- R1, R2: read, strip the BOM, compile under the fixed name, run in an env
-- of exactly {v, ctx = {cjk}} with no metatable, check (R3).
local function eval_template(locale)
  local data, why = xgame.kr1_read(M.TEMPLATE_FILE, M.MAX_TEMPLATE_BYTES)
  if not data then error("template: " .. tostring(why), 0) end
  if data:sub(1, #BOM) == BOM then data = data:sub(#BOM + 1) end
  local fn = loadstring(data, M.TEMPLATE_CHUNK)
  if not fn then error("template: compile failed", 0) end
  setfenv(fn, {v = sandbox_v, ctx = {cjk = make_cjk(locale)}})
  local ok, t = pcall(fn)
  if not ok then error("template: " .. short(t), 0) end
  M.check_template(t)
  return t
end

--------------------------------------------------------------------------------
-- The private template pass (KR1's heroes for the room)
--------------------------------------------------------------------------------

-- entity_db as KR1's chunks see it: the private db while the pass runs (and
-- after it, keep), else the running game's live db.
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
  end, __newindex = function() error("entity_db is read-only here", 0) end})
  return proxy
end

-- The running game's scripts, and an empty table for a script name it lacks
-- (KR1's hero scripts): the room never runs a script.
local function scripts_proxy()
  local shared = live.scripts()
  return setmetatable({}, {__index = function(t, k)
    local v = type(shared) == "table" and shared[k] or nil
    if v == nil then
      v = {}
      rawset(t, k, v)
    end
    return v
  end})
end

local function read_chunks()
  if chunks.game_templates then return end
  for _, c in ipairs(M.CHUNKS) do
    local fn, why = xgame.kr1_load_chunk(c.file)
    if not fn then error(c.file:match("[^/]+$") .. ": " .. tostring(why), 0) end
    chunks[c.key] = fn
  end
end

-- One run of KR1's template files. Returns the private db. keep: entity_db
-- stays the private db after the pass.
local function run_pass(keep)
  local db = setmetatable({entities = {}, components = {}, last_id = 1},
    {__index = live.E})
  local pass = {db = db, loading = true}
  local scripts = scripts_proxy()
  local loaded = {entity_db = make_entity_proxy(pass), scripts = scripts,
    game_scripts = scripts}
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
  return db
end

--------------------------------------------------------------------------------
-- Strings
--------------------------------------------------------------------------------

-- The heroes' key prefixes: each row's info.i18n_key (HERO_PALADIN) and its
-- name upper-cased (HeroNameLabel's fallback).
local function hero_prefixes(rows, db)
  local out = {}
  for _, r in ipairs(rows) do
    local t = db.entities[r.name]
    if type(t) ~= "table" or type(t.info) ~= "table" then
      error("hero template missing: " .. r.name, 0)
    end
    for _, key in ipairs({t.info.i18n_key, r.name}) do
      key = string.upper(tostring(key))
      if not key:match(M.ROOM_STRING_KEY) then error("bad hero key: " .. r.name, 0) end
      out[#out + 1] = key .. "_"
    end
  end
  return out
end

-- The KR1 strings the room shows, per KR1 locale (read once each), and the
-- running game's msgs tables already filled. A fuse switch puts a fresh
-- strings table in i18n.msgs (fuse_switch commit:strings), so a table not
-- seen yet is filled again (TASK-665: Frontiers then Origins).
local room_strings = {}
local filled = setmetatable({}, {__mode = "k"})

local function add_strings(prefixes)
  local i18n = live.i18n
  local msgs = type(i18n) == "table" and type(i18n.msgs) == "table"
    and i18n.msgs[i18n.current_locale] or nil
  if type(msgs) ~= "table" or filled[msgs] then return end
  local locale = i18n.current_locale
  if not xgame.KR1_LOCALES[locale] then locale = M.STRING_FALLBACK_LOCALE end
  local picked = room_strings[locale]
  if not picked then
    local t, why = data_table(M.ASSETS .. "/strings/" .. locale .. ".lua")
    if not t then error("strings: " .. tostring(why), 0) end
    local fixed = {}
    for _, k in ipairs(M.STRING_KEYS) do fixed[k] = true end
    picked = {}
    for k, v in pairs(t) do
      if type(k) == "string" and type(v) == "string"
          and (fixed[k] or matches_any(k, prefixes)) then
        picked[k] = v
      end
    end
    room_strings[locale] = picked
  end
  for k, v in pairs(picked) do
    if msgs[k] == nil then msgs[k] = v end
  end
  filled[msgs] = true
end

--------------------------------------------------------------------------------
-- Frames (loaded once, kept for the session)
--------------------------------------------------------------------------------

local function texture_size()
  local d = live.director()
  local size = d and d.params and d.params.texture_size
  if not xgame.KR1_TEXTURE_SIZES[size] then error("texture size unknown", 0) end
  return size
end

-- nil when the running game's map frames are not loaded yet.
local function ref_scale()
  for _, name in ipairs(M.MAP_REFS) do
    local f = live.I.db_atlas[name]
    if f and type(f.ref_scale) == "number" then return f.ref_scale end
  end
  return nil
end

local function whole_list(t, n)
  if type(t) ~= "table" then return false end
  for i = 1, n do
    if type(t[i]) ~= "number" or t[i] % 1 ~= 0 then return false end
  end
  return true
end

-- R6: every hero-room frame's page is one of the R6 page names.
local function room_page_ok(a_name)
  if a_name:match("^screen_map_hero_room%-%d+%.png$") then return true end
  for _, h in ipairs(xgame.KR1_ROOM_HEROES) do
    if h:match("^[%l%d]+$") and a_name:match("^screen_map_hero_room_" .. h .. "%-%d+%.png$") then
      return true
    end
  end
  return false
end

local function map_page_ok(a_name)
  return a_name:match("^screen_map%-%d+%.png$") ~= nil
end

local function frame_name_ok(name)
  return type(name) == "string" and #name <= M.FRAME_NAME_MAX
    and name:match(M.FRAME_NAME) ~= nil
end

-- The frames of one KR1 atlas the stems pick (every frame when stems is
-- nil), checked, grouped by page: picked name -> frame, pages a_name ->
-- sorted names.
local function pick_frames(file, size, stems, page_ok)
  local frames, why = data_table(M.ASSETS .. "/images/" .. size .. "/" .. file .. ".lua")
  if not frames then error("atlas " .. file .. ": " .. tostring(why), 0) end
  local picked, pages = {}, {}
  for name, f in pairs(frames) do
    if stems == nil or matches_any(name, stems) then
      if not frame_name_ok(name) then error("bad frame name in " .. file, 0) end
      if type(f) ~= "table" or type(f.a_name) ~= "string" or not page_ok(f.a_name)
          or not whole_list(f.f_quad, 4) or not whole_list(f.a_size, 2)
          or (f.alias ~= nil and type(f.alias) ~= "table") then
        error("bad frame in " .. file, 0)
      end
      picked[name] = f
      pages[f.a_name] = pages[f.a_name] or {}
      table.insert(pages[f.a_name], name)
    end
  end
  if next(picked) == nil then error("no frames in " .. file, 0) end
  for _, names in pairs(pages) do table.sort(names) end
  return picked, pages
end

-- A tagged frame (kind "frame": db_atlas) or page (kind "image": db_images)
-- name not taken yet, in the running game or this load (R8: a collision is
-- an error, never a fallback).
local function claim(pending, out, kind)
  local db = kind == "frame" and live.I.db_atlas or live.I.db_images
  local set = pending.names[kind]
  if db[out] ~= nil or set[out] then error(kind .. " collides: " .. out, 0) end
  set[out] = true
end

-- The frame records of one atlas into pending (frames, images), tagged.
-- page_of(name, f) -> page key, f_quad, a_size the frame uses.
local function add_frames(pending, file, picked, stems, scale, page_of)
  local group = M.TAG .. file
  for name, f in pairs(picked) do
    local nf = {}
    for k, v in pairs(f) do nf[k] = v end
    nf.atlas, nf.f_quad, nf.a_size = page_of(name, f)
    nf.alias, nf.group, nf.ref_scale = {}, group, scale
    nf.quad = live.G.newQuad(nf.f_quad[1], nf.f_quad[2], nf.f_quad[3], nf.f_quad[4],
      nf.a_size[1], nf.a_size[2])
    local out = M.TAG .. name
    claim(pending, out, "frame")
    pending.frames[out] = nf
    for _, alias in ipairs(type(f.alias) == "table" and f.alias or {}) do
      if not frame_name_ok(alias) then error("bad alias in " .. file, 0) end
      if stems == nil or matches_any(alias, stems) then
        local a = M.TAG .. alias
        claim(pending, a, "frame")
        pending.frames[a] = nf
      end
    end
  end
end

-- screen_map_hero_room: each page whole (xgame.whole_page), every frame a
-- quad into it; a frame's a_size must be its decoded page's size.
local function load_room_atlas(pending, size, scale)
  local picked, pages = pick_frames(M.ROOM_ATLAS, size, nil, room_page_ok)
  local dir = M.ASSETS .. "/images/" .. size .. "/"
  local keys = {}
  for a_name, names in pairs(pages) do
    local path = dir .. a_name
    if not xgame.kr1_size(path, M.MAX_PNG_BYTES) then error("page unreadable", 0) end
    local quads = {}
    for i, name in ipairs(names) do quads[i] = picked[name].f_quad end
    local im, pw, ph = xgame.whole_page(live.IM, live.G, path, quads)
    if not im then error(tostring(pw), 0) end
    for _, name in ipairs(names) do
      local as = picked[name].a_size
      if as[1] ~= pw or as[2] ~= ph then error("page size differs", 0) end
    end
    local key = M.TAG .. a_name:gsub("%.png$", "")
    claim(pending, key, "image")
    pending.images[key] = {im, pw, ph}
    keys[a_name] = key
  end
  add_frames(pending, M.ROOM_ATLAS, picked, nil, scale, function(_, f)
    return keys[f.a_name], f.f_quad, f.a_size
  end)
end

-- screen_map: the stems' frames cut from their pages (xgame.crop_page, the
-- room cap; 2026: at most 29 from one page), each cut keyed by its tagged
-- frame name.
local function load_map_atlas(pending, size, scale)
  local spec = M.MAP_ATLAS
  local picked, pages = pick_frames(spec.file, size, spec.stems, map_page_ok)
  local dir = M.ASSETS .. "/images/" .. size .. "/"
  for a_name, names in pairs(pages) do
    local path = dir .. a_name
    if not xgame.kr1_size(path, M.MAX_PNG_BYTES) then error("page unreadable", 0) end
    local rects = {}
    for i, name in ipairs(names) do rects[i] = picked[name].f_quad end
    local res, why = xgame.crop_page(live.IM, live.G, path, rects, "room")
    if not res then error(tostring(why), 0) end
    for i, name in ipairs(names) do
      local key = M.TAG .. name
      claim(pending, key, "image")
      pending.images[key] = res[i]
    end
  end
  add_frames(pending, spec.file, picked, spec.stems, scale, function(name, f)
    local w, h = f.f_quad[3], f.f_quad[4]
    return M.TAG .. name, {0, 0, w, h}, {w, h}
  end)
end

-- Pages first, then frames, so no frame ever points at a missing page.
local function commit(pending)
  for key, rec in pairs(pending.images) do
    live.I.db_images[key] = rec
    own_images[key] = rec
  end
  for name, nf in pairs(pending.frames) do
    live.I.db_atlas[name] = nf
    own_frames[name] = nf
  end
end

-- A campaign switch's atlas unload and purge drop frames by group and pages
-- no frame points at (image_db.lua:336-356): later calls put ours back.
local function restore_frames()
  local images, atlas = live.I.db_images, live.I.db_atlas
  for key, rec in pairs(own_images) do
    if images[key] ~= rec then images[key] = rec end
  end
  for name, nf in pairs(own_frames) do
    if atlas[name] ~= nf then atlas[name] = nf end
  end
end

-- The room atlas (map crops and whole pages), noted in room.atlas so
-- release_room_atlas drops exactly these. Needs live and the map's scale.
local function load_room_frames()
  local scale = ref_scale()
  if not scale then error("map not loaded", 0) end
  local size = texture_size()
  local pending = {images = {}, frames = {}, names = {frame = {}, image = {}}}
  load_map_atlas(pending, size, scale)
  load_room_atlas(pending, size, scale)
  commit(pending)
  return {frames = pending.frames, images = pending.images}
end

-- Frees the room's frames and pages (the screen_map crops and the whole
-- hero room pages) so they leave memory; load_room puts them back on the
-- next open. Call when a battle starts (low2g: they cost the largest free
-- block). Safe any time: false if nothing is loaded. Level atlases are
-- untouched (only what this file committed, and only while still ours).
function M.release_room_atlas()
  local a = type(room) == "table" and room.atlas or nil
  if not a or not live then return false end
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

--------------------------------------------------------------------------------
-- The room
--------------------------------------------------------------------------------

-- The plain values map_data reads from the running game's globals.
local function room_live()
  local gg, i18n = rawget(_G, "GGLabel"), live.i18n
  local st = type(gg) == "table" and rawget(gg, "static") or nil
  return {ref_h = type(st) == "table" and st.ref_h or nil, REF_H = rawget(_G, "REF_H"),
    locale = type(i18n) == "table" and i18n.current_locale or nil}
end

-- Cheap (the page arrow reads it every frame): true when the KR1 page may
-- be offered here, loads nothing.
function M.available()
  return home_game() and mounted() and not (room and room.failed)
end

-- The room's parts, loaded on the Frontiers or Origins map once per session
-- (later calls put the frames back): {db, slot_template, map_data,
-- template}. template is the checked master; hand out M.template_copy().
-- Returns the parts, or nil and a short reason. A failed load is final;
-- "map not loaded" is not (tried again on the map). Never throws.
-- opts (tests only, first call): live.
function M.load_room(opts)
  if not home_game() then return nil, "not in Frontiers or Origins" end
  if not mounted() then
    if not no_install_said then
      no_install_said = true
      log.info("KR1 room page: %s", M.NO_INSTALL)
    end
    return nil, M.NO_INSTALL
  end
  if room and room.failed then return nil, room.failed end
  if room then
    if room.atlas then
      restore_frames()
    else
      -- Released at a battle start: back on the map (not final if it is not).
      local oka, a = pcall(load_room_frames)
      if not oka then
        if a == "map not loaded" then return nil, a end
        once_error("KR1 hero room frames not reloaded", a)
        return nil, short(a)
      end
      room.atlas = a
    end
    local oks, serr = pcall(add_strings, room.string_prefixes)
    if not oks then once_error("KR1 hero room strings", serr) end
    return room
  end
  local ok, err = pcall(function()
    live = live or (type(opts) == "table" and opts.live) or default_live()
    local scale = ref_scale()
    if not scale then error("map not loaded", 0) end
    local okl, loader = pcall(require, "mod.content.xgame_loader")
    if not okl or type(loader) ~= "table" or type(loader.room_map_data) ~= "function" then
      error("no map data sandbox", 0)
    end
    local r, why = {}, nil
    r.slot_template, why = data_table(M.ROOM_SLOT_TEMPLATE)
    if not r.slot_template then error("slot template: " .. tostring(why), 0) end
    local md_fn
    md_fn, why = xgame.kr1_load_chunk(M.ROOM_MAP_DATA, M.MAX_DATA_BYTES)
    if not md_fn then error("map data: " .. tostring(why), 0) end
    r.map_data = loader.room_map_data(md_fn, room_live())
    local locale = type(live.i18n) == "table" and live.i18n.current_locale or nil
    r.template = eval_template(type(locale) == "string" and locale or "en")
    read_chunks()
    r.db = run_pass(true)
    r.string_prefixes = hero_prefixes(r.map_data.hero_data, r.db)
    add_strings(r.string_prefixes)
    r.atlas = load_room_frames()
    room = r
  end)
  if not ok then
    if err == "map not loaded" then return nil, err end
    room = {failed = short(err)}
    once_error("KR1 hero room page not loaded", err)
    return nil, room.failed
  end
  log.info("XHERO KR1 room page loaded: %d heroes", #room.map_data.hero_data)
  return room
end

-- A fresh plain copy of the checked template per build (R3: kui's
-- deserialize merges into it and filter_table rewrites children), or nil.
function M.template_copy()
  if type(room) ~= "table" or type(room.template) ~= "table" then return nil end
  return plain_copy(room.template)
end

return M
