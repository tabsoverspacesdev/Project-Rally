-- ui/hero_intro_art.lua: which hero room art the hero intro card may show
-- (TASK-708).
--
-- The intro card (hooks/hero_spawn.lua draw_hero_panel) draws a big portrait
-- and name plate, "heroroom_bigportraits_%04d" and "..._name_%04d", from
-- KR1's hero room atlas (screen_map_hero_room). Only KR1 has that atlas, and
-- its numbers are KR1's own (map_data hero_data portrait). The intro keeps
-- the atlas for the session once a KR1 level took it (hero_spawn
-- take_hero_room_atlas, never given back). In a Frontiers or Origins level
-- the old lookup used that game's own portrait number, so Alric (KRF
-- portrait 1) or Eridan (KRO portrait 1) drew KR1's frame 1: Gerald.
--
-- The rule: a big portrait only for a KR1 hero, by KR1's number. In a KR1
-- level that is KR1's own list. In a Frontiers or Origins level (w28c-03,
-- TASK-708 item 1) it is a ported KR1 hero, found by its live template name
-- in the KR1 roster (content/xgame_kr1_heroes ROSTER, portrait = KR1's
-- number), and only while KR1's own frames are still in image_db: both
-- frames from the screen_map_hero_room group with their page loaded.
-- Every other hero (Frontiers, Origins, a Frontiers/Origins hero in KR1)
-- gets none; the card still shows the hero's own HUD portrait
-- (info.hero_portrait), so each hero has its own picture and never another's.
--
-- Lookups never throw; the only state is the once-per-result log line.

local M = {}

local profile = require("mod.coop.game_profile")
local log = require("mod.logger").get("INTRO")

M.BIG_FRAME = "heroroom_bigportraits_%04d"
M.NAME_FRAME = "heroroom_bigportraits_name_%04d"
-- image_db's group of a frame from KR1's hero room atlas (preload_atlas:
-- "<name>-<scale>"); Frontiers and Origins have no such atlas file.
M.KR1_ROOM_GROUP = "^screen_map_hero_room%-%d"
M.KR1_ROSTER = "mod.content.xgame_kr1_heroes"
M._said = {}

-- A whole hero room number, else nil.
local function room_number(n)
  if type(n) == "number" and n >= 1 and n == math.floor(n) then return n end
  return nil
end

-- True when frame `name` is KR1's hero room frame with its page in memory,
-- so it draws KR1's own art (never a blank, never another game's frame).
local function kr1_room_frame(name)
  local I = package.loaded["klove.image_db"]
  if type(I) ~= "table" or type(I.db_atlas) ~= "table" or type(I.db_images) ~= "table" then
    return false
  end
  local f = I.db_atlas[name]
  if type(f) ~= "table" or type(f.group) ~= "string" or type(f.atlas) ~= "string"
      or not f.group:match(M.KR1_ROOM_GROUP) then
    return false
  end
  local page = I.db_images[f.atlas]
  return type(page) == "table" and page[1] ~= nil
end

-- The KR1 roster row whose live template in this game is `template`, nil
-- when none (the roster is loaded only where KR1 heroes are ported).
local function kr1_abroad_row(template)
  local m = package.loaded[M.KR1_ROSTER]
  local roster = type(m) == "table" and m.ROSTER
  if type(roster) ~= "table" then return nil end
  local g = profile.game()
  for _, r in ipairs(roster) do
    if type(r) == "table" and type(r.id) == "string" and type(r.hosts) == "table"
        and r.hosts[g] == true then
      local live = type(r.live_id) == "string" and r.live_id or r.id
      if live == template then return r end
    end
  end
  return nil
end

-- KR1's number for a ported KR1 hero in a Frontiers or Origins level, nil
-- when it is not one or KR1's frames are not in memory.
local function abroad_index(template)
  local ok, r = pcall(kr1_abroad_row, template)
  local n = ok and type(r) == "table" and room_number(r.portrait) or nil
  if n and not (kr1_room_frame(string.format(M.BIG_FRAME, n))
      and kr1_room_frame(string.format(M.NAME_FRAME, n))) then
    n = nil
  end
  local key = template .. "=" .. tostring(n)
  if ok and type(r) == "table" and not M._said[key] then
    M._said[key] = true
    if n then
      log.info("Intro card %s: KR1 big portrait %d (KR1 hero room frames held)", template, n)
    else
      log.info("Intro card %s: KR1 hero room frames not in memory; own HUD portrait only",
        template)
    end
  end
  return n
end

-- KR1's hero room number of hero `template`, nil when the card must not draw
-- a big portrait for it (see the rule above). In KR1, profile.hero_list() is
-- KR1's own list (coop/game_profile.lua KR1_HERO_LIST); a ported hero's id is
-- never in it (KR1 rows are ported only to kr2/kr3, xgame_kr1_heroes_a HOSTS).
local function kr1_home_index(template)
  local ok, list = pcall(profile.hero_list)
  if not (ok and type(list) == "table") then return nil end
  for _, h in ipairs(list) do
    if type(h) == "table" and h.id == template then return room_number(h.portrait) end
  end
  return nil
end

-- The big portrait number for `template` in the running game, or nil.
function M.big_index(template)
  if type(template) ~= "string" then return nil end
  if profile.is_kr1() then return kr1_home_index(template) end
  return abroad_index(template)
end

-- The big portrait and name plate frame names for `template`, or nil.
function M.frames(template)
  local n = M.big_index(template)
  if not n then return nil end
  return string.format(M.BIG_FRAME, n), string.format(M.NAME_FRAME, n)
end

--------------------------------------------------------------------------------
-- W23B: the card's level, skill names and stat values (TASK-446 / TASK-469
-- shots: "Lv 1" under a Lv 10 HUD badge, raw ids "Mp Might" and
-- "Chainlightning", an Origins hero's numbers x0.78 on the host only).
--------------------------------------------------------------------------------

local function loaded_or_require(name)
  local m = package.loaded[name]
  if type(m) == "table" then return m end
  local ok, r = pcall(require, name)
  return ok and type(r) == "table" and r or nil
end

local function whole_level(v)
  return type(v) == "number" and v >= 1 and v == math.floor(v)
end

-- The level the card shows: live hero entity e's own hero.level (the one the
-- HUD badge draws), else fallback (the save-based guess).
function M.card_level(e, fallback)
  local h = type(e) == "table" and e.hero
  local lv = type(h) == "table" and h.level
  if whole_level(lv) then return lv end
  return fallback
end

-- A string of the running game's own text table, nil when it has none.
local function game_text(key)
  local i18n = package.loaded["i18n"]
  local msgs = type(i18n) == "table" and type(i18n.msgs) == "table"
    and i18n.msgs[i18n.current_locale]
  local text = type(msgs) == "table" and msgs[key]
  return type(text) == "string" and text ~= "" and text or nil
end

-- The template without a live-name tag (kr1__hero_thor, hero_x__krf).
local function base_name(template)
  local rh = package.loaded["mod.coop.rebal_heroes"]
  if type(rh) == "table" and type(rh.split_live_name) == "function" then
    local ok, b = pcall(rh.split_live_name, template)
    if ok and type(b) == "string" then return b end
  end
  return (template:gsub("^%w+__", ""):gsub("__%w+$", ""))
end

-- The last resort: words from the key, without the mod's "mp_" trait prefix.
local function key_words(key)
  local s = key:gsub("^mp_", ""):gsub("_", " ")
  s = s:gsub("(%a)([%w']*)", function(f, r) return f:upper() .. r:lower() end)
  return s
end

-- The player-facing name of skill `key` of hero `template`:
--  1. the game's own <I18N>_<KEY>_TITLE string (the hero room's key,
--     screen_map.lua:6219), with KR1's hero prefix for a KR1 hero;
--  2. a KR1 hero's title from mod/content/kr1_hero_skills (its signatures'
--     KR1 names, the traits Vitality, Might, Swift Return);
--  3. the template's info.i18n_key (or its name) prefix;
--  4. the key's words ("arcane_rain" -> "Arcane Rain").
function M.skill_title(template, key)
  if type(key) ~= "string" or key == "" then return nil end
  local base = type(template) == "string" and base_name(template) or nil
  local ks = base and loaded_or_require("mod.content.kr1_hero_skills")
  local info = ks and type(ks.HERO_INFO) == "table" and ks.HERO_INFO[base]
  local up = string.upper(key)
  if type(info) == "table" then
    local t = type(info.i18n) == "string" and game_text(info.i18n .. "_" .. up .. "_TITLE")
    if t then return t end
    local row = type(info.by_key) == "table" and info.by_key[key]
    if type(row) == "table" and type(row.title) == "string" then return row.title end
  end
  if base then
    local E = package.loaded["entity_db"]
    local tpl = type(E) == "table" and type(E.entities) == "table" and E.entities[template]
    local ik = type(tpl) == "table" and type(tpl.info) == "table" and tpl.info.i18n_key
    local prefix = string.upper(type(ik) == "string" and ik or base)
    local t = game_text(prefix .. "_" .. up .. "_TITLE")
    if t then return t end
  end
  return key_words(key)
end

-- The card's values from info = e.info.fn(e) (hp_max, damage_min/max), the
-- same on host and client. The host's own player heroes are scaled by the
-- rebalance f(N) at spawn (coop/rebal_heroes.scale_hero_entity marks them
-- _mp_rebal_n); a client's copy of a hero is not, so its card read the
-- vanilla numbers (Lilith 420 / 21-31 vs the host's 328 / 16-24). An
-- unmarked hero's values get the same f(N) and rounding here; a marked one
-- and every level outside the okr ruleset are shown as they are. Returns a
-- new table (info is never written).
function M.card_values(e, info)
  if type(info) ~= "table" then return info end
  local out = {}
  for k, v in pairs(info) do out[k] = v end
  if type(e) ~= "table" or type(e.hero) ~= "table" or e._mp_rebal_n ~= nil then return out end
  local rh = loaded_or_require("mod.coop.rebal_heroes")
  local rebal = loaded_or_require("mod.coop.rebal")
  if not (rh and rebal and type(rh.is_active) == "function" and type(rh.mults) == "function"
      and type(rh.whole) == "function" and type(rebal.status) == "function") then
    return out
  end
  local ok, on = pcall(rh.is_active)
  if not (ok and on) then return out end
  local oks, st = pcall(rebal.status)
  local okm, mu = pcall(rh.mults, oks and type(st) == "table" and st.n or 1)
  if not (okm and type(mu) == "table" and type(mu.n) == "number" and mu.n > 1) then
    return out
  end
  if type(out.hp_max) == "number" then out.hp_max = rh.whole(out.hp_max, mu.hp) end
  for _, k in ipairs({ "damage_min", "damage_max" }) do
    if type(out[k]) == "number" then out[k] = rh.whole(out[k], mu.dmg) end
  end
  return out
end

return M
