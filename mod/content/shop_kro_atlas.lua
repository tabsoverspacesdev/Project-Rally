-- TASK-719 (W17A-01): custom atlas for the 6 Origins shop items.
--
-- Origins' own items have no art in any of the three Steam exes
-- (docs/research/shop-and-gems-engine-audit.md section 3), so the mod ships
-- one mod-made 2048x1024 page, shop_kro_custom.png (no vanilla pixels). The
-- 48 frames below are copied from
-- maps/_art_library/shop_kro/packed/shop_kro_custom.lua ({x, y, w, h} of
-- f_quad; every frame is untrimmed, so size = {w, h} and trim = 0).
--
-- Every frame name starts with "kro_", so none can clash with a vanilla frame
-- (KRF gui_common has backPack_icons_0007/0008: ours are kro_backPack_icons_*).
-- A name that is already in image_db and is not ours is left alone and counted.
--
-- register(image_db) follows image_db:add_image / preload_atlas
-- (decompiled/kr1/lib/klove/image_db.lua:604-640, :388-415): one db_images
-- entry {image, w, h} under the page key, then one db_atlas frame per name
-- with quad, atlas, group and ref_scale. Our group is our own, so no vanilla
-- unload_atlas (:312-318) removes our frames, and purge_atlas (:336-353)
-- keeps the page while any frame points at it.
--
-- No fallback: if the page can't be loaded nothing is registered and the
-- caller gets false + a reason (SH-R14: the Origins page is then not offered).

local log = require("mod.logger").get("SHOPART")

local M = {}

M.PAGE_FILE = "shop_kro_custom.png"
M.PAGE_KEY = "shop_kro_custom"            -- db_images key (a_name without .png)
M.IMAGE_PATH = "mod/assets/shop_kro_custom.png"
M.GROUP = "mod_shop_kro_custom"
M.A_SIZE = {2048, 1024}
M.FRAME_COUNT = 48
-- A gui_shop frame from the running game sets the scale when one is loaded
-- (the custom icons are drawn at the size of the vanilla inaps_* frames).
M.REF_FRAME = "inaps_Icons_0001"
-- W17B-05: in a level gui_shop is out (screen_map.required_textures only),
-- so the bag icons take the scale of a game_gui frame: gui_common's
-- main_icons (KR1/KRF _0001, Origins _0005, as xgame_loader SHOP_SETS refs).
-- With none of these in, our live frames keep the scale they have.
M.REF_FRAMES = {M.REF_FRAME, "main_icons_0001", "main_icons_0005"}
-- W22B-01 (BUG-22-3): per-frame factor on that scale. The dome is lent for
-- each of Origins' teleport_bubble frames (xgame_loader SHOP_REMAP_FRAMES),
-- 8 small bubbles per enemy in fx_gem_timewarp_bubble and
-- user_item_teleport_scroll; at 1 each dome hid whole towers (~90 px).
-- W33A-01: every lent VFX frame gets a factor, so its drawn size is that of
-- the vanilla frames in the same role (fullhd px of the 3 games' atlases;
-- our px * factor, then the level scale like theirs). Probe: w33a_01
-- size check. Size per role, vanilla refs in brackets:
M.FRAME_SCALE = {
  -- 8 bubbles per enemy, offsets within +-36: 29 px (unstable heal 28x37)
  kro_vfx_timewarp_dome = 0.16,
  -- teleport_decal + teleport_fx_medium on each warped enemy: 63 px
  -- (mage_teleport_*_big 68x68, crystalUnstable_teleportIn 56x73)
  kro_vfx_teleport_vortex = 0.35,
  -- every elynia_ frame: ray, big explosion, and 3 stacked per creep
  -- (glowDecal, explosion, ashes): 112 px (faustus rayHit_big 113x104)
  kro_vfx_elynia_pillar = 0.62,
  -- rodOfDragonfire_proy and its particles: 58 px
  -- (hero_dragon_attack_proy 59x59, faustus_hero_proy 62x62)
  kro_vfx_dragonfire_fireball = 0.38,
  -- the totem on the path (start, end, flame): 84 px (no vanilla totem
  -- frame; soldier-sized, pixie_teleport_small 87x65)
  kro_vfx_dragonfire_totem = 0.58,
  -- hornOfHeroism_ soldier buff on each soldier, tower buff, guy decal:
  -- 55 px (forestKeeper_soldierBuff 51x39, soldiersBase 56x48)
  kro_vfx_horn_crest = 0.38,
}

-- name = {x, y, w, h}
M.FRAMES = {
  kro_inaps_Icons_0007 = {2, 2, 292, 284},
  kro_inaps_Icons_0008 = {298, 2, 292, 284},
  kro_inaps_Icons_0009 = {594, 2, 292, 284},
  kro_inaps_Icons_0010 = {890, 2, 292, 284},
  kro_inaps_Icons_0011 = {1186, 2, 292, 284},
  kro_inaps_Icons_0012 = {1482, 2, 292, 284},
  kro_inaps_IconsGlow_0007 = {2, 290, 292, 284},
  kro_inaps_IconsGlow_0008 = {298, 290, 292, 284},
  kro_inaps_IconsGlow_0009 = {594, 290, 292, 284},
  kro_inaps_IconsGlow_0010 = {890, 290, 292, 284},
  kro_inaps_IconsGlow_0011 = {1186, 290, 292, 284},
  kro_inaps_IconsGlow_0012 = {1482, 290, 292, 284},
  kro_vfx_elynia_pillar = {1778, 290, 180, 180},
  kro_vfx_teleport_vortex = {2, 578, 180, 180},
  kro_vfx_timewarp_dome = {186, 578, 180, 180},
  kro_inaps_boardDrawings_0007 = {370, 578, 164, 172},
  kro_inaps_boardDrawings_0008 = {538, 578, 164, 172},
  kro_inaps_boardDrawings_0009 = {706, 578, 164, 172},
  kro_inaps_boardDrawings_0010 = {874, 578, 164, 172},
  kro_inaps_boardDrawings_0011 = {1042, 578, 164, 172},
  kro_inaps_boardDrawings_0012 = {1210, 578, 164, 172},
  kro_vfx_dragonfire_fireball = {1378, 578, 152, 152},
  kro_vfx_dragonfire_totem = {1534, 578, 144, 144},
  kro_vfx_horn_crest = {1682, 578, 144, 144},
  kro_pointer_bag_item_0007 = {1830, 578, 88, 100},
  kro_pointer_bag_item_0008 = {1922, 578, 88, 100},
  kro_pointer_bag_item_0009 = {2, 762, 88, 100},
  kro_pointer_bag_item_0010 = {94, 762, 88, 100},
  kro_pointer_bag_item_0011 = {186, 762, 88, 100},
  kro_pointer_bag_item_0012 = {278, 762, 88, 100},
  kro_backPack_icons_0007 = {370, 762, 82, 77},
  kro_backPack_icons_0008 = {456, 762, 82, 77},
  kro_backPack_icons_0009 = {542, 762, 82, 77},
  kro_backPack_icons_0010 = {628, 762, 82, 77},
  kro_backPack_icons_0011 = {714, 762, 82, 77},
  kro_backPack_icons_0012 = {800, 762, 82, 77},
  kro_backPack_icons_off_0007 = {886, 762, 82, 77},
  kro_backPack_icons_off_0008 = {972, 762, 82, 77},
  kro_backPack_icons_off_0009 = {1058, 762, 82, 77},
  kro_backPack_icons_off_0010 = {1144, 762, 82, 77},
  kro_backPack_icons_off_0011 = {1230, 762, 82, 77},
  kro_backPack_icons_off_0012 = {1316, 762, 82, 77},
  kro_inaps_backPackIcons_0007 = {1402, 762, 60, 56},
  kro_inaps_backPackIcons_0008 = {1466, 762, 60, 56},
  kro_inaps_backPackIcons_0009 = {1530, 762, 60, 56},
  kro_inaps_backPackIcons_0010 = {1594, 762, 60, 56},
  kro_inaps_backPackIcons_0011 = {1658, 762, 60, 56},
  kro_inaps_backPackIcons_0012 = {1722, 762, 60, 56},
}

-- Sorted frame names (stable order for logs and tests).
function M.names()
  local out = {}
  for name in pairs(M.FRAMES) do out[#out + 1] = name end
  table.sort(out)
  return out
end

-- True when the db already holds this frame and it is one of ours.
local function is_ours(f)
  return type(f) == "table" and f.group == M.GROUP and f.atlas == M.PAGE_KEY
end

-- Number of our frames live in db.db_atlas.
function M.count_live(db)
  if type(db) ~= "table" or type(db.db_atlas) ~= "table" then return 0 end
  local n = 0
  for name in pairs(M.FRAMES) do
    if is_ours(rawget(db.db_atlas, name)) then n = n + 1 end
  end
  return n
end

local function ref_scale_of(db, opts)
  if opts and type(opts.ref_scale) == "number" and opts.ref_scale > 0
      and opts.ref_scale < math.huge then
    return opts.ref_scale
  end
  local function good(f)
    return type(f) == "table" and type(f.ref_scale) == "number"
      and f.ref_scale > 0 and f.ref_scale < math.huge
  end
  for _, name in ipairs(M.REF_FRAMES) do
    local ref = rawget(db.db_atlas, name)
    if good(ref) then return ref.ref_scale end
  end
  for name in pairs(M.FRAMES) do
    local f = rawget(db.db_atlas, name)
    if is_ours(f) and good(f) then return f.ref_scale / (M.FRAME_SCALE[name] or 1) end
  end
  return 1
end

-- True / false when the file system can tell whether path is a file, nil
-- when it can't. Love 11 has getInfo; Love 0.10.2 (the game) has isFile and
-- exists only. Never throws.
local function page_present(path, fs)
  if type(fs) ~= "table" then return nil end
  if type(fs.getInfo) == "function" then
    local ok, info = pcall(fs.getInfo, path)
    if ok then return info ~= nil end
  end
  for _, k in ipairs({"isFile", "exists"}) do
    if type(fs[k]) == "function" then
      local ok, yes = pcall(fs[k], path)
      if ok then return yes == true end
    end
  end
  return nil
end
M.page_present = page_present

local function do_register(db, opts)
  local G = (opts and opts.gfx) or (love and love.graphics)
  if type(G) ~= "table" or type(G.newImage) ~= "function"
      or type(G.newQuad) ~= "function" then
    return false, "no graphics"
  end
  -- Page: reuse ours if it is still live, else load it once.
  local page = rawget(db.db_images, M.PAGE_KEY)
  if type(page) ~= "table" or page[1] == nil then
    local path = (opts and opts.path) or M.IMAGE_PATH
    local fs = (opts and opts.fs) or (love and love.filesystem)
    if page_present(path, fs) == false then return false, "page file missing" end
    local ok, im = pcall(G.newImage, path)
    if not ok or not im then return false, "page not loaded" end
    local w, h = im:getDimensions()
    if w ~= M.A_SIZE[1] or h ~= M.A_SIZE[2] then return false, "page size" end
    page = {im, w, h}
  end
  local scale = ref_scale_of(db, opts)
  -- Build every frame first; nothing is written if a quad fails.
  local built, clashes = {}, 0
  for name, q in pairs(M.FRAMES) do
    local cur = rawget(db.db_atlas, name)
    if cur ~= nil and not is_ours(cur) then
      clashes = clashes + 1
    else
      built[name] = {
        a_name = M.PAGE_FILE,
        a_size = {M.A_SIZE[1], M.A_SIZE[2]},
        f_quad = {q[1], q[2], q[3], q[4]},
        size = {q[3], q[4]},
        trim = {0, 0, 0, 0},
        alias = {},
        group = M.GROUP,
        atlas = M.PAGE_KEY,
        ref_scale = scale * (M.FRAME_SCALE[name] or 1),
        quad = G.newQuad(q[1], q[2], q[3], q[4], M.A_SIZE[1], M.A_SIZE[2]),
      }
    end
  end
  -- Page first, then frames, so no frame ever points at a missing page.
  db.db_images[M.PAGE_KEY] = page
  local added = 0
  for name, f in pairs(built) do
    db.db_atlas[name] = f
    added = added + 1
  end
  return true, added, clashes
end

-- Registers the page and the 48 frames into image_db. Idempotent: a second
-- call reuses the live page and rewrites only our own frames. Never throws.
-- Returns ok, added (or reason), clashes.
function M.register(image_db, opts)
  if type(image_db) ~= "table" or type(image_db.db_images) ~= "table"
      or type(image_db.db_atlas) ~= "table" then
    return false, "no image_db"
  end
  local ok, a, b, c = pcall(do_register, image_db, opts)
  if not ok then
    log.error("shop_kro_atlas register failed: %s", tostring(a))
    return false, "error"
  end
  return a, b, c
end

return M
