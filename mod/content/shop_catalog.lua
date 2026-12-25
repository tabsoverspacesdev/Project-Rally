-- TASK-719 (W17A-01): static allow-list of the 12 shop items (SH-R2).
--
-- Stock and prices: docs/research/shop-and-gems-engine-audit.md section 2
-- (iap_data.lua of the 2026 exes). KR1 and Frontiers sell the same six items
-- (page "shared"); Origins sells its own six (page "kro"). idx is the
-- engine's item_idx (shop_views.lua:338-355 reads inaps_*_%04i by it; bag
-- icons and pointers use the same number, game_gui.lua:2791, :4630-4652).
--
-- SH-R2: the template name is a literal in this table, never
-- "user_item_" .. id. get(id) accepts only a 1..32 char [%w_] string and
-- looks it up with rawget. This module only describes items: whether the
-- template and art are live in this process (SH-R14) is the caller's check.
--
-- Fields:
--   targeted   the clicked world point is used by the item (pos, aura or
--              radius). The others ignore the click (GG:6491-6502 always
--              sets pos; atomic_bomb then overrides it, GG:2766-2769).
--   class      nuke|freeze|aoe|gold|lives|teleport|timewarp|buff|totem|midas
--   level_cap  uses per player per level; LEVEL_CAP_NONE (0) = no cap
--              (design doc section 5: no per-level caps in 1.0).
--   cooldown_s anti-double-fire gap per player (design C2: 1 s).
--   amount     the item's headline number; unit per class (see each row).
--   icon_*     image_db frame names. Shared page: vanilla gui_shop frames
--              (all three exes) and KRF gui_common bag frames. Origins page:
--              mod/content/shop_kro_atlas.lua frames (all "kro_" prefixed).
--   desc_note  optional co-op rule M.desc appends to the game's or our text.
--   vfx_frame  the item's main in-world sprite, or false when the item has
--              no in-world sprite (hand_midas). KR1/KRF rows name KRF
--              go_towers / go_decals frames (all/templates.lua:1748-1943).

local M = {}

M.LEVEL_CAP_NONE = 0
M.COOLDOWN_S = 1
M.ID_MAX = 32

M.PAGE_SHARED = "shared"
M.PAGE_KRO = "kro"

M.ITEMS = {
  -- Shared page (KR1 + Frontiers), all/templates.lua, IS_KR1 or IS_KR2.
  atomic_bomb = {
    id = "atomic_bomb", idx = 1, page = "shared",
    name = "Fat Boy",
    desc = "The big bad boy of bombs! A plane drops it on the battlefield: "
      .. "every enemy is destroyed and bosses take 3000 damage.",
    price = 999, template = "user_item_atomic_bomb", targeted = false,
    class = "nuke", level_cap = 0, cooldown_s = 1,
    amount = 3000,                                      -- boss damage
    icon_shop = "inaps_Icons_0001", icon_glow = "inaps_IconsGlow_0001",
    icon_board = "inaps_boardDrawings_0001", icon_bp = "inaps_backPackIcons_0001",
    icon_bag = "backPack_icons_0001", icon_bag_off = "backPack_icons_off_0001",
    icon_pointer = "pointer_bag_item_0001", vfx_frame = "atomicBomb_plane",
  },
  atomic_freeze = {
    id = "atomic_freeze", idx = 2, page = "shared",
    name = "Chill Wand",
    desc = "Freeze the world! Every enemy is frozen for 15 seconds "
      .. "(bosses half as long).",
    price = 250, template = "user_item_atomic_freeze", targeted = false,
    class = "freeze", level_cap = 0, cooldown_s = 1,
    amount = 15,                                        -- freeze seconds
    icon_shop = "inaps_Icons_0002", icon_glow = "inaps_IconsGlow_0002",
    icon_board = "inaps_boardDrawings_0002", icon_bp = "inaps_backPackIcons_0002",
    icon_bag = "backPack_icons_0002", icon_bag_off = "backPack_icons_off_0002",
    icon_pointer = "pointer_bag_item_0002", vfx_frame = "freeze_decals_0001",
  },
  dynamite = {
    id = "dynamite", idx = 3, page = "shared",
    name = "Dynamite",
    desc = "Blast your enemies to pieces with gnome explosives: "
      .. "150-250 damage in a small area.",
    price = 50, template = "user_item_dynamite", targeted = true,
    class = "aoe", level_cap = 0, cooldown_s = 1,
    amount = 250,                                       -- max damage
    icon_shop = "inaps_Icons_0003", icon_glow = "inaps_IconsGlow_0003",
    icon_board = "inaps_boardDrawings_0003", icon_bp = "inaps_backPackIcons_0003",
    icon_bag = "backPack_icons_0003", icon_bag_off = "backPack_icons_off_0003",
    icon_pointer = "pointer_bag_item_0003", vfx_frame = "dynamite",
  },
  freeze = {
    id = "freeze", idx = 4, page = "shared",
    name = "Frozotov",
    desc = "This special concoction freezes the enemies where it lands "
      .. "for 5 seconds.",
    price = 50, template = "user_item_freeze", targeted = true,
    class = "freeze", level_cap = 0, cooldown_s = 1,
    amount = 5,                                         -- freeze seconds
    icon_shop = "inaps_Icons_0004", icon_glow = "inaps_IconsGlow_0004",
    icon_board = "inaps_boardDrawings_0004", icon_bp = "inaps_backPackIcons_0004",
    icon_bag = "backPack_icons_0004", icon_bag_off = "backPack_icons_off_0004",
    icon_pointer = "pointer_bag_item_0004", vfx_frame = "small_freeze_bomb",
  },
  hearts = {
    id = "hearts", idx = 5, page = "shared",
    name = "Heartbox",
    desc = "Magical hearts trapped in a box: 5 extra shared lives.",
    desc_note = "Lives above the level's starting lives are lost.",    -- W21C-02
    price = 350, template = "user_item_hearts", targeted = false,
    class = "lives", level_cap = 0, cooldown_s = 1,
    amount = 5,                                         -- lives (template reward)
    icon_shop = "inaps_Icons_0005", icon_glow = "inaps_IconsGlow_0005",
    icon_board = "inaps_boardDrawings_0005", icon_bp = "inaps_backPackIcons_0005",
    icon_bag = "backPack_icons_0005", icon_bag_off = "backPack_icons_off_0005",
    icon_pointer = "pointer_bag_item_0005", vfx_frame = "heart_0001",
  },
  coins = {
    id = "coins", idx = 6, page = "shared",
    name = "Gold Bag",
    desc = "Bring extra gold to the battlefield: 500 gold pieces "
      .. "into your own purse.",
    price = 850, template = "user_item_coins", targeted = false,
    class = "gold", level_cap = 0, cooldown_s = 1,
    amount = 500,                                       -- gold (template reward)
    icon_shop = "inaps_Icons_0006", icon_glow = "inaps_IconsGlow_0006",
    icon_board = "inaps_boardDrawings_0006", icon_bp = "inaps_backPackIcons_0006",
    icon_bag = "backPack_icons_0006", icon_bag_off = "backPack_icons_off_0006",
    icon_pointer = "pointer_bag_item_0006", vfx_frame = "gold_gnome",
  },
  -- Origins page, kr3/game_templates.lua. Art: shop_kro_atlas.lua.
  wrath_of_elynia = {
    id = "wrath_of_elynia", idx = 7, page = "kro",
    name = "Wrath of Elynie",
    desc = "Elynie's holy light slows every enemy, then strikes them all down. "
      .. "Bosses take 3000 damage.",
    price = 999, template = "user_item_wrath_of_elynia", targeted = false,
    class = "nuke", level_cap = 0, cooldown_s = 1,
    amount = 3000,                                      -- boss damage
    icon_shop = "kro_inaps_Icons_0007", icon_glow = "kro_inaps_IconsGlow_0007",
    icon_board = "kro_inaps_boardDrawings_0007",
    icon_bp = "kro_inaps_backPackIcons_0007",
    icon_bag = "kro_backPack_icons_0007", icon_bag_off = "kro_backPack_icons_off_0007",
    icon_pointer = "kro_pointer_bag_item_0007", vfx_frame = "kro_vfx_elynia_pillar",
  },
  rod_dragon_fire = {
    id = "rod_dragon_fire", idx = 8, page = "kro",
    name = "Rod of Dragon Fire",
    desc = "Plant a dragon totem that spits fireballs at the enemies in "
      .. "range for 10 seconds.",
    price = 450, template = "user_item_rod_dragon_fire", targeted = true,
    class = "totem", level_cap = 0, cooldown_s = 1,
    amount = 10,                                        -- totem seconds
    icon_shop = "kro_inaps_Icons_0008", icon_glow = "kro_inaps_IconsGlow_0008",
    icon_board = "kro_inaps_boardDrawings_0008",
    icon_bp = "kro_inaps_backPackIcons_0008",
    icon_bag = "kro_backPack_icons_0008", icon_bag_off = "kro_backPack_icons_off_0008",
    icon_pointer = "kro_pointer_bag_item_0008",
    vfx_frame = "kro_vfx_dragonfire_totem",             -- bullet: kro_vfx_dragonfire_fireball
  },
  horn_heroism = {
    id = "horn_heroism", idx = 9, page = "kro",
    name = "Horn of Heroism",
    desc = "Soldiers near the call fight with double damage and can't be hurt "
      .. "for 10 seconds; nearby towers deal double damage for 15 seconds.",
    price = 125, template = "user_item_horn_heroism", targeted = true,
    class = "buff", level_cap = 0, cooldown_s = 1,
    amount = 10,                                        -- soldier buff seconds
    icon_shop = "kro_inaps_Icons_0009", icon_glow = "kro_inaps_IconsGlow_0009",
    icon_board = "kro_inaps_boardDrawings_0009",
    icon_bp = "kro_inaps_backPackIcons_0009",
    icon_bag = "kro_backPack_icons_0009", icon_bag_off = "kro_backPack_icons_off_0009",
    icon_pointer = "kro_pointer_bag_item_0009", vfx_frame = "kro_vfx_horn_crest",
  },
  teleport_scroll = {
    id = "teleport_scroll", idx = 10, page = "kro",
    name = "Teleport Scroll",
    desc = "Enemies caught in the scroll's circle are sent back along "
      .. "their path.",
    price = 75, template = "user_item_teleport_scroll", targeted = true,
    class = "teleport", level_cap = 0, cooldown_s = 1,
    amount = 35,                                        -- path nodes back
    icon_shop = "kro_inaps_Icons_0010", icon_glow = "kro_inaps_IconsGlow_0010",
    icon_board = "kro_inaps_boardDrawings_0010",
    icon_bp = "kro_inaps_backPackIcons_0010",
    icon_bag = "kro_backPack_icons_0010", icon_bag_off = "kro_backPack_icons_off_0010",
    icon_pointer = "kro_pointer_bag_item_0010", vfx_frame = "kro_vfx_teleport_vortex",
  },
  hand_midas = {
    id = "hand_midas", idx = 11, page = "kro",
    name = "Hand of Midas",
    desc = "For 35 seconds every kill pays you extra gold.",
    price = 750, template = "user_item_hand_midas", targeted = false,
    class = "midas", level_cap = 0, cooldown_s = 1,
    amount = 35,                                        -- effect seconds
    icon_shop = "kro_inaps_Icons_0011", icon_glow = "kro_inaps_IconsGlow_0011",
    icon_board = "kro_inaps_boardDrawings_0011",
    icon_bp = "kro_inaps_backPackIcons_0011",
    icon_bag = "kro_backPack_icons_0011", icon_bag_off = "kro_backPack_icons_off_0011",
    icon_pointer = "kro_pointer_bag_item_0011", vfx_frame = false,
  },
  gem_timewarp = {
    id = "gem_timewarp", idx = 12, page = "kro",
    name = "Gem of Timewarp",
    desc = "Every enemy is sent back along its path and slowed for "
      .. "10 seconds.",
    price = 250, template = "user_item_gem_timewarp", targeted = false,
    class = "timewarp", level_cap = 0, cooldown_s = 1,
    amount = 50,                                        -- path nodes back
    icon_shop = "kro_inaps_Icons_0012", icon_glow = "kro_inaps_IconsGlow_0012",
    icon_board = "kro_inaps_boardDrawings_0012",
    icon_bp = "kro_inaps_backPackIcons_0012",
    icon_bag = "kro_backPack_icons_0012", icon_bag_off = "kro_backPack_icons_off_0012",
    icon_pointer = "kro_pointer_bag_item_0012", vfx_frame = "kro_vfx_timewarp_dome",
  },
}

M.ORDER = {
  "atomic_bomb", "atomic_freeze", "dynamite", "freeze", "hearts", "coins",
  "wrath_of_elynia", "rod_dragon_fire", "horn_heroism", "teleport_scroll",
  "hand_midas", "gem_timewarp",
}

M.PAGES = {
  { id = "shared", title = "Linirea & Frontiers",
    items = { "atomic_bomb", "atomic_freeze", "dynamite", "freeze", "hearts", "coins" } },
  { id = "kro", title = "Origins",
    items = { "wrath_of_elynia", "rod_dragon_fire", "horn_heroism", "teleport_scroll",
      "hand_midas", "gem_timewarp" } },
}

-- Item row for a well-formed id, else nil. Pure; never throws.
function M.get(id)
  if type(id) ~= "string" or #id < 1 or #id > M.ID_MAX
      or not id:match("^[%w_]+$") then
    return nil
  end
  return rawget(M.ITEMS, id)
end

-- True when the item has a per-level cap.
function M.capped(item)
  return type(item) == "table" and type(item.level_cap) == "number"
    and item.level_cap > M.LEVEL_CAP_NONE
end

-- W17B-05: the optional helpers ui/shop_pages.lua reads (its contract, :33).
-- The price as a whole number, or nil for an unknown id.
function M.price(id)
  local item = M.get(id)
  local p = item and item.price
  if type(p) ~= "number" or p ~= p or p <= 0 or p == math.huge then return nil end
  return math.floor(p)
end

-- The running game's string for key (i18n's global _), or nil when it has
-- none (the key comes back) or the lookup fails. Never throws.
local function game_string(key)
  local f = rawget(_G, "_")
  if type(f) ~= "function" then return nil end
  local ok, s = pcall(f, key)
  if ok and type(s) == "string" and s ~= "" and s ~= key then return s end
  return nil
end

-- The item's name: the game's INAPP_NAME_<idx> where it has one (KR1/KRF
-- 1-6, Origins 7-12), else the row's English name. Nil for an unknown id.
function M.name(id)
  local item = M.get(id)
  if not item then return nil end
  return game_string(string.format("INAPP_NAME_%04i", item.idx)) or item.name
end

-- The item's description, as name (INAPP_DESCRIPTION_<idx>). W21C-02
-- (TASK-718 #5): a row's desc_note (the co-op rule) is appended to either
-- text, once (not when the text already holds it).
function M.desc(id)
  local item = M.get(id)
  if not item then return nil end
  local s = game_string(string.format("INAPP_DESCRIPTION_%04i", item.idx)) or item.desc
  local note = item.desc_note
  if type(s) == "string" and type(note) == "string" and note ~= ""
      and not s:find(note, 1, true) then
    s = s .. " " .. note
  end
  return s
end

return M
