-- KR1 hero skills, 5-slot grid (TASK-702, design option B:
-- docs/design/kr1-persistent-hero-skill-panel.md R2-R6).
--
-- One source of truth for every KR1 hero's 5 skills:
--   * hr_order 1: signature A, the ability vanilla ranks at levels 2/5/8;
--   * hr_order 2: signature B, the ability vanilla ranks at levels 4/7/10;
--   * hr_order 3-5: the shared traits mp_vitality, mp_might, mp_return.
-- Signatures cost 3/4/5 per rank, traits 1/1/2: 36 points for all at rank 3,
-- which is GS.skill_points_for_hero_level[10] (kr1/game_settings.lua:79-90).
--
-- Every signature key, rank value and A/B split below was read from
-- decompiled/kr1/kr1/game_templates.lua (xp_level_steps at the lines in
-- SIG_LINES) and the level-up scripts in kr1/game_scripts.lua.
--
-- What this module does NOT do (other lanes): the entity-side rank and trait
-- scaling at insert (R4.2, hero_spawn), saves (R6, hero_save / save_sync),
-- the room panel and frame registration (R5, mod/ui). They read this file.
--
-- The hero room builds each icon's frame name from hr_icon
-- (all-desktop/screen_map.lua:6285-6288: "heroroom_upgradeIcons00" ..
-- string.format("%02i", hr_icon) [.. "_disabled"]). KR1 has no such frames,
-- so the KR1 numbers are 901..929, far above any KRF/KRO icon number, and
-- the UI registers those names from ICON_SOURCES (icon_frame_name below).

local M = {}

local log = require("mod.logger").get("KR1SKILLS")

M.MAX_RANK = 3
M.MAX_LEVEL = 10
-- GS.hero_xp_thresholds, kr1/game_settings.lua:61-71 (level 2 .. level 10).
M.XP_THRESHOLDS = { 300, 900, 2000, 4000, 8000, 12000, 16000, 20000, 26000 }
M.XP_MAX = 26000
-- GS.skill_points_for_hero_level, kr1/game_settings.lua:79-90.
M.SKILL_POINTS = { 0, 4, 8, 12, 16, 20, 24, 28, 32, 36 }
M.SIG_COST = { 3, 4, 5 }
M.TRAIT_COST = { 1, 1, 2 }

M.ICON_PREFIX = "heroroom_upgradeIcons00"
M.DISABLED_SUFFIX = "_disabled"

-- The 13 KR1 heroes, in the KR1 hero room's order.
M.HEROES = {
  "hero_gerald", "hero_alleria", "hero_bolin", "hero_magnus", "hero_ignus",
  "hero_malik", "hero_denas", "hero_ingvar", "hero_elora", "hero_oni",
  "hero_hacksaw", "hero_thor", "hero_10yr",
}

-- The three shared traits (R3). factor[r] is the scale at rank r; the
-- insert-side code applies it (R4.2). icon/disabled are the mod-art names.
M.TRAITS = {
  { key = "mp_vitality", hr_order = 3, hr_icon = 927, title = "Vitality",
    icon = "mp_trait_vitality", factor = { 1.05, 1.10, 1.15 },
    ranks = {
      "Raises life and life regeneration by 5%.",
      "Raises life and life regeneration by 10%.",
      "Raises life and life regeneration by 15%.",
    } },
  { key = "mp_might", hr_order = 4, hr_icon = 928, title = "Might",
    icon = "mp_trait_might", factor = { 1.05, 1.10, 1.15 },
    ranks = {
      "Basic attacks deal 5% more damage.",
      "Basic attacks deal 10% more damage.",
      "Basic attacks deal 15% more damage.",
    } },
  { key = "mp_return", hr_order = 5, hr_icon = 929, title = "Swift Return",
    icon = "mp_trait_return", factor = { 0.90, 0.80, 0.70 },
    ranks = {
      "Revives 10% sooner after falling.",
      "Revives 20% sooner after falling.",
      "Revives 30% sooner after falling.",
    } },
}

-- Per hero: info.i18n_key (game_templates.lua), atlas ("go_" .. template,
-- lua-mod heroes-and-ownership "Hero Texture Atlas Loading"), the KR1 string
-- that names both abilities (title_src, en.lua) and the two signatures.
-- Each signature: key (the skill's own name in tt.hero.skills), title (KR1's
-- own English ability name from title_src), hr_icon, frame (fullhd size;
-- own key in both fullhd and ipad go_hero_<x>.lua, no alias), src (which
-- in-game entity shows that frame) and one original line per rank.
local DATA = {
  { name = "hero_gerald", i18n = "HERO_PALADIN", title_src = "HERO_PALADIN_SPECIAL",
    a = { key = "courage", title = "Courage", hr_icon = 901,
      frame = "hero_barracks_buff_0010", size = { 132, 73 },
      src = "mod_gerald_courage 1-28, game_animations.lua:314",
      ranks = {
        "Rallies nearby soldiers: heals 15% of their life, +2 damage, +5% armor.",
        "Rallies nearby soldiers: heals 15% of their life, +4 damage, +10% armor.",
        "Rallies nearby soldiers: heals 15% of their life, +6 damage, +15% armor.",
      } },
    b = { key = "block_counter", title = "Shield of Retribution", hr_icon = 902,
      frame = "hero_barracks_0066", size = { 92, 110 },
      src = "hero_gerald_counter 56-76, game_animations.lua:5084",
      ranks = {
        "20% chance to block a melee attack and strike back.",
        "40% chance to block a melee attack and strike back.",
        "60% chance to block a melee attack and strike back.",
      } } },
  { name = "hero_alleria", i18n = "HERO_ARCHER", title_src = "HERO_ARCHER_SPECIAL",
    a = { key = "multishot", title = "Multishot", hr_icon = 903,
      frame = "hero_archer_0066", size = { 86, 108 },
      src = "hero_alleria_multishot 54-79, game_animations.lua:5156",
      ranks = {
        "Shoots a volley with 2 extra arrows.",
        "Shoots a volley with 3 extra arrows.",
        "Shoots a volley with 4 extra arrows.",
      } },
    b = { key = "callofwild", title = "Call of the Wild", hr_icon = 904,
      frame = "hero_archer_wildcat_0001", size = { 82, 60 },
      src = "soldier_alleria_idle, game_animations.lua:5186",
      ranks = {
        "Calls a wildcat with 200 life that deals 6-8 damage.",
        "Calls a wildcat with 400 life that deals 10-12 damage.",
        "Calls a wildcat with 600 life that deals 14-16 damage.",
      } } },
  { name = "hero_bolin", i18n = "HERO_RIFLEMAN", title_src = "HERO_RIFLEMAN_SPECIAL",
    a = { key = "mines", title = "Mine Layer", hr_icon = 905,
      frame = "hero_artillery_mine_0001", size = { 24, 16 },
      src = "decal_bolin_mine 1-30, game_animations.lua:5601",
      ranks = {
        "Plants a mine that deals 30-60 damage.",
        "Plants a mine that deals 60-90 damage.",
        "Plants a mine that deals 90-120 damage.",
      } },
    b = { key = "tar", title = "Tar Bomb", hr_icon = 906,
      frame = "hero_artillery_brea_decal_0011", size = { 162, 86 },
      src = "decal_bolin_tar_start 1-11, game_animations.lua:5586",
      ranks = {
        "Throws tar that slows enemies for 4 seconds.",
        "Throws tar that slows enemies for 6 seconds.",
        "Throws tar that slows enemies for 8 seconds.",
      } } },
  { name = "hero_magnus", i18n = "HERO_MAGE", title_src = "HERO_MAGE_SPECIAL",
    a = { key = "mirage", title = "Mirage", hr_icon = 907,
      frame = "hero_mage_0147", size = { 86, 108 },
      src = "hero_magnus_mirage 143-153, game_animations.lua:5687",
      ranks = {
        "Creates 1 illusion with 30% of his life and 20% of his damage.",
        "Creates 2 illusions with 30% of his life and 20% of his damage.",
        "Creates 3 illusions with 30% of his life and 20% of his damage.",
      } },
    b = { key = "arcane_rain", title = "Arcane Storm", hr_icon = 908,
      frame = "hero_mage_rain_0001", size = { 126, 226 },
      src = "magnus_arcane_rain_idle, game_animations.lua:5755",
      ranks = {
        "Calls 6 arcane drops, 20 damage each.",
        "Calls 12 arcane drops, 20 damage each.",
        "Calls 18 arcane drops, 20 damage each.",
      } } },
  { name = "hero_ignus", i18n = "HERO_FIRE", title_src = "HERO_FIRE_SPECIAL",
    a = { key = "surge_of_flame", title = "Surge of Flame", hr_icon = 909,
      frame = "hero_elemental_0083", size = { 86, 102 },
      src = "hero_ignus_surgeOfFlame 81-85, game_animations.lua:5998",
      ranks = {
        "Surges through enemies, dealing 10-20 damage.",
        "Surges through enemies, dealing 20-30 damage.",
        "Surges through enemies, dealing 30-40 damage.",
      } },
    b = { key = "flaming_frenzy", title = "Flaming Frenzy", hr_icon = 910,
      frame = "hero_elemental_blast_0005", size = { 126, 68 },
      src = "decal_ignus_flaming 1-12, game_animations.lua:6028",
      ranks = {
        "Blasts nearby enemies for 20-30 true damage.",
        "Blasts nearby enemies for 40-50 true damage.",
        "Blasts nearby enemies for 60-70 true damage.",
      } } },
  { name = "hero_malik", i18n = "HERO_REINFORCEMENT",
    title_src = "HERO_REINFORCEMENT_SPECIAL",
    a = { key = "smash", title = "Hammer Smash", hr_icon = 911,
      frame = "hero_reinforce_ring_0006", size = { 170, 88 },
      src = "decal_malik_ring 1-11, game_animations.lua:5246",
      ranks = {
        "Smashes the ground, dealing 20-40 damage around him.",
        "Smashes the ground, dealing 40-60 damage around him.",
        "Smashes the ground, dealing 60-80 damage around him.",
      } },
    b = { key = "fissure", title = "Earthquake", hr_icon = 912,
      frame = "hero_reinforce_rocks_0009", size = { 100, 94 },
      src = "decal_malik_earthquake 1-17, game_animations.lua:5251",
      ranks = {
        "Splits the earth, dealing 10-30 damage.",
        "Splits the earth, dealing 20-40 damage.",
        "Splits the earth, dealing 30-50 damage.",
      } } },
  { name = "hero_denas", i18n = "HERO_DENAS", title_src = "HERO_DENAS_SPECIAL",
    a = { key = "tower_buff", title = "Royal Edict", hr_icon = 913,
      frame = "hero_king_towerBuff_0009", size = { 162, 140 },
      src = "mod_denas_tower 1-18, game_animations.lua:5958",
      ranks = {
        "Empowers a nearby tower for 5 seconds.",
        "Empowers a nearby tower for 8 seconds.",
        "Empowers a nearby tower for 11 seconds.",
      } },
    b = { key = "catapult", title = "Catapult Barrage", hr_icon = 914,
      frame = "hero_king_catapultProjectile", size = { 68, 52 },
      src = "catapult rock bullet sprite, game_templates.lua:8744",
      ranks = {
        "Calls a barrage of 3 rocks, 10-30 damage each.",
        "Calls a barrage of 5 rocks, 20-40 damage each.",
        "Calls a barrage of 7 rocks, 30-50 damage each.",
      } } },
  { name = "hero_ingvar", i18n = "HERO_VIKING", title_src = "HERO_VIKING_SPECIAL",
    a = { key = "ancestors_call", title = "Ancestor Call", hr_icon = 915,
      frame = "hero_viking_ancestor_0001", size = { 102, 86 },
      src = "soldier_ingvar_ancestor_idle, game_animations.lua:6122",
      ranks = {
        "Calls 1 ancestor with 100 life that deals 2-6 damage.",
        "Calls 2 ancestors with 150 life that deal 4-8 damage.",
        "Calls 3 ancestors with 200 life that deal 6-10 damage.",
      } },
    b = { key = "bear", title = "Bear form", hr_icon = 916,
      frame = "hero_viking_0097", size = { 202, 164 },
      src = "hero_ingvar_bear_idle, game_animations.lua:6097",
      ranks = {
        "Becomes a bear for 10 seconds, dealing 20-40 damage.",
        "Becomes a bear for 12 seconds, dealing 30-50 damage.",
        "Becomes a bear for 14 seconds, dealing 40-60 damage.",
      } } },
  { name = "hero_elora", i18n = "HERO_FROST_SORCERER",
    title_src = "HERO_FROST_SORCERER_SPECIAL",
    a = { key = "chill", title = "Permafrost", hr_icon = 917,
      frame = "hero_frost_groundFreeze_1_0011", size = { 120, 58 },
      src = "decal_elora_chill_1_start 1-11, game_animations.lua:5536",
      ranks = {
        "Freezes 6 patches of ground; enemies slow to 40% speed. Range 154.",
        "Freezes 8 patches of ground; enemies slow to 30% speed. Range 166.",
        "Freezes 10 patches of ground; enemies slow to 20% speed. Range 179.",
      } },
    b = { key = "ice_storm", title = "Ice Storm", hr_icon = 918,
      frame = "hero_frost_spikes_1_0040", size = { 170, 148 },
      src = "elora_ice_spike_1_start 1-53, game_animations.lua:5526",
      ranks = {
        "Drops 3 ice shards, 20-40 damage each. Range 154.",
        "Drops 5 ice shards, 20-50 damage each. Range 166.",
        "Drops 8 ice shards, 30-60 damage each. Range 179.",
      } } },
  { name = "hero_oni", i18n = "HERO_SAMURAI", title_src = "HERO_SAMURAI_SPECIAL",
    a = { key = "torment", title = "Sword Torment", hr_icon = 919,
      frame = "hero_oni_sword1_0020", size = { 40, 38 },
      src = "decal_oni_torment_sword_1_in 1-44, game_animations.lua:5426",
      ranks = {
        "Swords burst from the ground, dealing 50-80 damage.",
        "Swords burst from the ground, dealing 80-110 damage.",
        "Swords burst from the ground, dealing 110-140 damage.",
      } },
    b = { key = "death_strike", title = "Death Strike", hr_icon = 920,
      frame = "hero_oni_0137", size = { 182, 158 },
      src = "hero_oni_deathStrike 113-160, game_animations.lua:5416",
      ranks = {
        "10% chance to strike for 180 damage.",
        "15% chance to strike for 260 damage.",
        "20% chance to strike for 340 damage.",
      } } },
  { name = "hero_hacksaw", i18n = "HERO_ROBOT", title_src = "HERO_ROBOT_SPECIAL",
    a = { key = "sawblade", title = "Flying Sawblade", hr_icon = 921,
      frame = "Inferno_hero_Lumberjack_proy_0001", size = { 32, 16 },
      src = "hacksaw_sawblade_idle, game_animations.lua:5296",
      ranks = {
        "Throws a sawblade that bounces 2 times.",
        "Throws a sawblade that bounces 4 times.",
        "Throws a sawblade that bounces 6 times.",
      } },
    b = { key = "timber", title = "Tiiiimber!", hr_icon = 922,
      frame = "Inferno_hero_Lumberjack_0099", size = { 128, 156 },
      src = "hero_hacksaw_timber 85-119, game_animations.lua:5291",
      ranks = {
        "Cuts down one non-boss enemy at once. Ready every 36.2 seconds.",
        "Cuts down one non-boss enemy at once. Ready every 31.2 seconds.",
        "Cuts down one non-boss enemy at once. Ready every 26.2 seconds.",
      } } },
  { name = "hero_thor", i18n = "HERO_THOR", title_src = "HERO_THOR_SPECIAL",
    a = { key = "chainlightning", title = "Mjolnir", hr_icon = 923,
      frame = "thor_0085", size = { 170, 136 },
      src = "hero_thor_chain 69-102, game_animations.lua:5346",
      ranks = {
        "Lightning jumps to 2 enemies, up to 40 damage.",
        "Lightning jumps to 3 enemies, up to 60 damage.",
        "Lightning jumps to 4 enemies, up to 80 damage.",
      } },
    b = { key = "thunderclap", title = "Thunderclap", hr_icon = 924,
      frame = "thor_lightening_layer2_0012", size = { 170, 424 },
      src = "mod_hero_thor_thunderclap 1-24, game_animations.lua:5371",
      ranks = {
        "Up to 60 damage, 50 to enemies within 70, and a 3 second stun.",
        "Up to 80 damage, 70 to enemies within 75, and a 4 second stun.",
        "Up to 120 damage, 90 to enemies within 80, and a 6 second stun.",
      } } },
  { name = "hero_10yr", i18n = "HERO_10YR", title_src = "HERO_10YR_SPECIAL",
    a = { key = "rain", title = "Firerush!", hr_icon = 925,
      frame = "hero_10yr_power_rain_loop_0001", size = { 164, 124 },
      src = "hero_10yr_power_rain_loop 1-10, game_animations.lua:6197",
      ranks = {
        "Rains fire 2 times, 30-60 damage per hit.",
        "Rains fire 3 times, 45-75 damage per hit.",
        "Rains fire 4 times, 50-80 damage per hit.",
      } },
    b = { key = "buffed", title = "Iron Time", hr_icon = 926,
      frame = "hero_10yr_buffed_idle_0001", size = { 164, 124 },
      src = "hero_10yr_buffed_idle, game_animations.lua:6207",
      ranks = {
        "6 seconds of iron form: bomb 50-70, 3 steps of 10-20, spin 18-36.",
        "9 seconds of iron form: bomb 60-80, 4 steps of 15-30, spin 23-45.",
        "12 seconds of iron form: bomb 70-90, 6 steps of 20-40, spin 27-54.",
      } } },
}

-- game_templates.lua lines of each signature's xp_level_steps (A, B).
M.SIG_LINES = {
  hero_gerald = { 2552, 2541 }, hero_alleria = { 2723, 2749 },
  hero_bolin = { 2910, 2941 }, hero_magnus = { 3134, 3160 },
  hero_ignus = { 3351, 3330 }, hero_malik = { 3509, 3535 },
  hero_denas = { 3705, 3736 }, hero_ingvar = { 3917, 3948 },
  hero_elora = { 4148, 4184 }, hero_oni = { 4378, 4357 },
  hero_hacksaw = { 4574, 4558 }, hero_thor = { 4735, 4771 },
  hero_10yr = { 4934, 4990 },
}

local function copy_list(t)
  local out = {}
  for i = 1, #t do out[i] = t[i] end
  return out
end

-- M.HERO_SKILLS[hero] = the 5 skills in hr_order, each
-- { key, hr_order, hr_cost, hr_icon, title, ranks, trait }.
-- M.HERO_INFO[hero] = { i18n, atlas, title_src, by_key = {key -> skill} }.
M.HERO_SKILLS = {}
M.HERO_INFO = {}
-- M.ICON_SOURCES: hero -> skill key -> { atlas, frame, size, src, hr_icon }
-- for the 26 signatures (KR1's own in-game art, read at run time from the
-- player's install), and trait key -> { trait = true, icon, disabled,
-- hr_icon } for the 3 mod-art traits.
M.ICON_SOURCES = {}

for _, d in ipairs(DATA) do
  local list, by_key, icons = {}, {}, {}
  local atlas = "go_" .. d.name
  for i, s in ipairs({ d.a, d.b }) do
    local row = { key = s.key, hr_order = i, hr_cost = M.SIG_COST,
      hr_icon = s.hr_icon, title = s.title, ranks = s.ranks, trait = false }
    list[i], by_key[s.key] = row, row
    icons[s.key] = { atlas = atlas, frame = s.frame, size = s.size, src = s.src,
      hr_icon = s.hr_icon }
  end
  for _, t in ipairs(M.TRAITS) do
    local row = { key = t.key, hr_order = t.hr_order, hr_cost = M.TRAIT_COST,
      hr_icon = t.hr_icon, title = t.title, ranks = t.ranks, trait = true }
    list[t.hr_order], by_key[t.key] = row, row
  end
  M.HERO_SKILLS[d.name] = list
  M.HERO_INFO[d.name] = { i18n = d.i18n, atlas = atlas, title_src = d.title_src,
    by_key = by_key }
  M.ICON_SOURCES[d.name] = icons
end

for _, t in ipairs(M.TRAITS) do
  M.ICON_SOURCES[t.key] = { trait = true, icon = t.icon,
    disabled = t.icon .. M.DISABLED_SUFFIX, hr_icon = t.hr_icon }
end

-- The frame name the hero room asks for (screen_map.lua:6285-6288).
function M.icon_frame_name(hr_icon, disabled)
  if type(hr_icon) ~= "number" or hr_icon % 1 ~= 0 then return nil end
  return M.ICON_PREFIX .. string.format("%02i", hr_icon)
    .. (disabled and M.DISABLED_SUFFIX or "")
end

-- Signature frames the running game lacks. has_frame(atlas, frame) is the
-- caller's check against the live image db (frames above are from the 2021
-- decompile). Returns a sorted list of "hero.key:frame"; empty = all there.
-- R5: a hero whose list isn't empty doesn't get its KR1 panel.
function M.missing_icons(has_frame)
  local out = {}
  for _, hero in ipairs(M.HEROES) do
    for _, s in ipairs(M.HERO_SKILLS[hero]) do
      local src = not s.trait and M.ICON_SOURCES[hero][s.key]
      if src then
        local ok, there = pcall(has_frame, src.atlas, src.frame)
        if not ok or not there then
          out[#out + 1] = hero .. "." .. s.key .. ":" .. src.frame
        end
      end
    end
  end
  table.sort(out)
  return out
end

-- Template patch (R4.1) -------------------------------------------------

local function new_skill(cc)
  if type(cc) == "function" then
    local ok, s = pcall(cc, "hero_skill")
    if ok and type(s) == "table" then return s end
  end
  local okE, E = pcall(require, "entity_db")
  if okE and type(E) == "table" and type(E.clone_c) == "function" then
    local ok, s = pcall(E.clone_c, E, "hero_skill")
    if ok and type(s) == "table" then return s end
  end
  -- all/components.lua:548-557 defaults, for stubs without entity_db.
  return { level = 0, xp_gain_factor = 1, hr_order = 1 }
end

-- Sets hr_order / hr_cost / hr_icon / key on both signatures of every KR1
-- hero template in entities and adds the 3 traits where absent. Leaves the
-- template's xp_level_steps (and every other field) untouched. Idempotent:
-- a second call writes the same values and adds nothing. cc is optional
-- (game_templates' CC; else entity_db:clone_c). Returns heroes patched and
-- a list of problems (a missing hero or signature), each logged.
function M.patch_templates(entities, cc)
  local patched, problems = 0, {}
  if type(entities) ~= "table" then
    problems[1] = "no entities"
    log.error("KR1 SKILLS patch: no entities table")
    return patched, problems
  end
  for _, hero in ipairs(M.HEROES) do
    local tpl = entities[hero]
    local skills = type(tpl) == "table" and type(tpl.hero) == "table"
      and tpl.hero.skills
    if type(skills) ~= "table" then
      problems[#problems + 1] = hero .. ": no hero.skills"
    else
      local ok = true
      for _, s in ipairs(M.HERO_SKILLS[hero]) do
        local sk = skills[s.key]
        if sk == nil and s.trait then
          sk = new_skill(cc)
          sk.xp_level_steps = {}
          sk.xp_gain = { 0, 0, 0 }
          skills[s.key] = sk
        end
        if type(sk) ~= "table" then
          ok = false
          problems[#problems + 1] = hero .. ": no skill " .. s.key
        else
          sk.hr_order = s.hr_order
          sk.hr_cost = copy_list(s.hr_cost)
          sk.hr_icon = s.hr_icon
          sk.key = s.key
        end
      end
      if ok then patched = patched + 1 end
    end
  end
  for _, p in ipairs(problems) do log.error("KR1 SKILLS patch: " .. p) end
  return patched, problems
end

-- Strings (R5) ----------------------------------------------------------

-- The keys the hero room reads (screen_map.lua:6199, 6219):
-- <i18n>_<KEY>_TITLE and <i18n>_<KEY>_DESCRIPTION_<1..3>, upper case.
function M.string_keys(hero, key)
  local info = M.HERO_INFO[hero]
  if not info or type(key) ~= "string" then return nil end
  local base = info.i18n .. "_" .. string.upper(key)
  return base .. "_TITLE", {
    base .. "_DESCRIPTION_1", base .. "_DESCRIPTION_2", base .. "_DESCRIPTION_3" }
end

-- Adds every title and rank line for the 13 heroes' 5 skills to strings_tbl
-- (a locale's msgs table), only where the key is nil: a string the game or
-- another lane already has stays. Returns the count added. A game switch
-- swaps the msgs table (TASK-665), so the caller runs this on each new one.
function M.register_strings(strings_tbl)
  if type(strings_tbl) ~= "table" then return 0 end
  local added = 0
  for _, hero in ipairs(M.HEROES) do
    for _, s in ipairs(M.HERO_SKILLS[hero]) do
      local title, descs = M.string_keys(hero, s.key)
      if strings_tbl[title] == nil then
        strings_tbl[title] = s.title
        added = added + 1
      end
      for r = 1, M.MAX_RANK do
        if strings_tbl[descs[r]] == nil then
          strings_tbl[descs[r]] = s.ranks[r]
          added = added + 1
        end
      end
    end
  end
  return added
end

-- Trait art (R5: original mod art, never a text stand-in) ---------------

-- The injector packs only mod/**/*.lua, so the trait PNGs ship as one Lua
-- module returning { [name] = "<png bytes>" } for the 6 names in
-- trait_icon_names(). Nothing ships until the art lane adds it.
M.TRAIT_ART_MODULE = "mod.content.kr1_trait_art"
M.MAX_TRAIT_PNG_BYTES = 256 * 1024
M.MAX_TRAIT_SIDE = 256
local PNG_SIGNATURE = "\137PNG\r\n\26\n"

function M.trait_icon_names()
  local out = {}
  for _, t in ipairs(M.TRAITS) do
    out[#out + 1] = t.icon
    out[#out + 1] = t.icon .. M.DISABLED_SUFFIX
  end
  return out
end

local function decode_png(live, name, bytes)
  if type(bytes) ~= "string" or #bytes > M.MAX_TRAIT_PNG_BYTES
      or bytes:sub(1, #PNG_SIGNATURE) ~= PNG_SIGNATURE then
    return nil, "not a png"
  end
  local ok, im = pcall(function()
    local fd = live.fs.newFileData(bytes, name .. ".png")
    local data = live.img.newImageData(fd)
    local w, h = data:getDimensions()
    if w < 1 or h < 1 or w > M.MAX_TRAIT_SIDE or h > M.MAX_TRAIT_SIDE then
      return nil
    end
    return { live.gfx.newImage(data), w, h }
  end)
  if not ok or not im then return nil, "not decoded" end
  return im
end

-- Decodes the 6 trait icons, all or none. live: { fs = love.filesystem,
-- img = love.image, gfx = love.graphics, art = optional bytes table }; any
-- module left out comes from love. Returns { [name] = {image, w, h} } or
-- nil and a fixed reason ("no art", "<name>: not a png", ...). Never throws.
function M.load_trait_icons(live)
  live = type(live) == "table" and live or {}
  local lv = rawget(_G, "love")
  local ctx = {
    fs = live.fs or (type(lv) == "table" and lv.filesystem),
    img = live.img or (type(lv) == "table" and lv.image),
    gfx = live.gfx or (type(lv) == "table" and lv.graphics),
  }
  if type(ctx.fs) ~= "table" or type(ctx.img) ~= "table"
      or type(ctx.gfx) ~= "table" then
    return nil, "no image module"
  end
  local art = live.art
  if art == nil then
    local ok, mod = pcall(require, M.TRAIT_ART_MODULE)
    art = ok and mod or nil
  end
  if type(art) ~= "table" then return nil, "no art" end
  local out = {}
  for _, name in ipairs(M.trait_icon_names()) do
    local im, why = decode_png(ctx, name, art[name])
    if not im then
      log.error("KR1 SKILLS trait icon " .. name .. ": " .. why)
      return nil, name .. ": " .. why
    end
    out[name] = im
  end
  return out
end

-- Points and validation (R2, R6) ----------------------------------------

local function is_int(v)
  return type(v) == "number" and v == v and v % 1 == 0
end

-- Level 1..10 from KR1-curve XP (clamped to 0..XP_MAX).
function M.level_of(xp)
  local x = type(xp) == "number" and xp == xp and xp or 0
  if x < 0 then x = 0 elseif x > M.XP_MAX then x = M.XP_MAX end
  local level = 1
  for _, t in ipairs(M.XP_THRESHOLDS) do
    if x >= t then level = level + 1 end
  end
  return level
end

-- Points at a level: SKILL_POINTS[level], level clamped to 1..10; 0 for a
-- value that isn't a number.
function M.skill_budget(level)
  if type(level) ~= "number" or level ~= level then return 0 end
  local l = math.floor(level)
  if l < 1 then l = 1 elseif l > M.MAX_LEVEL then l = M.MAX_LEVEL end
  return M.SKILL_POINTS[l]
end

-- Points spent by a skills table ({key = rank}). Returns spent and the
-- first bad key in sorted order (unknown key, or a rank that isn't an
-- integer 0..3), or nil when all keys are good. Unknown hero: 0, hero.
function M.cost_of(hero_name, skills)
  local info = M.HERO_INFO[hero_name]
  if not info then return 0, tostring(hero_name) end
  if type(skills) ~= "table" then return 0, nil end
  local spent, bad = 0, {}
  for k, v in pairs(skills) do
    local s = type(k) == "string" and info.by_key[k]
    if not s or not is_int(v) or v < 0 or v > M.MAX_RANK then
      bad[#bad + 1] = tostring(k)
    else
      for r = 1, v do spent = spent + s.hr_cost[r] end
    end
  end
  table.sort(bad)
  return spent, bad[1]
end

-- R6 check, on load and on receipt. Returns ok, a fresh skills table with
-- all 5 keys (the bought ranks when ok, all 0 when not: the refund),
-- spent, budget and the reason ("unknown hero", "bad key <k>",
-- "over budget"). xp is clamped as level_of does. The room lists only the
-- keys in status.skills (screen_map.lua:130-136), so callers store all 5.
function M.validate_skills(hero_name, xp, skills)
  local list = M.HERO_SKILLS[hero_name]
  if not list then return false, {}, 0, 0, "unknown hero" end
  local budget = M.skill_budget(M.level_of(xp))
  local spent, bad = M.cost_of(hero_name, skills)
  local why
  if bad then
    why = "bad key " .. bad
  elseif spent > budget then
    why = "over budget"
  end
  local clean = {}
  for _, s in ipairs(list) do
    local v = not why and type(skills) == "table" and skills[s.key] or 0
    clean[s.key] = v
  end
  return why == nil, clean, spent, budget, why
end

-- Every KR1 hero this module knows (for callers gating KR1-only work).
function M.is_kr1_hero(name)
  return M.HERO_INFO[name] ~= nil
end

return M
