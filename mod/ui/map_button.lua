-- ui/map_button.lua — the MULTIPLAYER button on the map screen.
--
-- screen_map's init runs before the mod loads, so update() waits for
-- screen_map.window and adds the button to it.

local M = {}

--------------------------------------------------------------------------------
-- State
--------------------------------------------------------------------------------

M._button_added = false
M._button = nil
M._last_window = nil

--------------------------------------------------------------------------------
-- Logging
--------------------------------------------------------------------------------

local logger_log = require("mod.logger").get("MAP_BTN")

local function log(fmt, ...)
  pcall(logger_log.info, fmt, ...)
end

--------------------------------------------------------------------------------
-- Button Creation
--------------------------------------------------------------------------------

-- The KUI vector constructor. Not the global `v`: the game's image_db:add_image
-- leaks a global table named v when a level shows text entities.
local function vector()
  return require("klua.vector").v
end

--------------------------------------------------------------------------------
-- The mod's own MULTIPLAYER art
--------------------------------------------------------------------------------
-- mod/assets/mp_map_button.png is a 2x2 page of untrimmed 226x184 frames, the
-- canvas of every native mapButtons-notxt_* frame. Registered like
-- image_db:add_image / preload_atlas: one db_images page, then one db_atlas
-- frame per name in our own group. KImageView draws size * ref_scale, so our
-- ref_scale = native ref_scale * native width / 226: the same on-screen size
-- as the game's own map buttons at every texture scale.

M.PAGE_FILE = "mp_map_button.png"
M.PAGE_KEY = "mp_map_button"              -- db_images key (a_name without .png)
M.IMAGE_PATH = "mod/assets/mp_map_button.png"
M.GROUP = "mod_mp_map_button"
M.A_SIZE = {452, 368}
M.FRAME_W, M.FRAME_H = 226, 184

-- name = {x, y, w, h}
M.FRAMES = {
  mp_btn_kr_normal = {0, 0, 226, 184},
  mp_btn_kr_hover = {226, 0, 226, 184},
  mp_btn_kro_normal = {0, 184, 226, 184},
  mp_btn_kro_hover = {226, 184, 226, 184},
}

-- Native frames that give the map buttons' scale (first one live wins).
M.FALLBACK_SPRITE = "mapButtons-notxt_0003"
M.REF_FRAMES = {M.FALLBACK_SPRITE, "mapButtons-notxt_0001", "mapButtons-notxt_0010"}

-- Per art set: frames and the label box inside its plaque (canvas units).
-- KR uses the native HERO ROOM label box; Origins' plaque is wider, with the
-- same 10 px side margin and y.
M.STYLES = {
  kr = {normal = "mp_btn_kr_normal", hover = "mp_btn_kr_hover",
        label_pos = {50, 121}, label_size = {126, 30}},
  kro = {normal = "mp_btn_kro_normal", hover = "mp_btn_kro_hover",
         label_pos = {46, 121}, label_size = {132, 30}},
}
M.LABEL_FONT_SIZE = 16

-- "kro" on Origins (KR_GAME kr3), "kr" on KR1 and Frontiers (kr1, kr2).
function M.style_key(game)
  if game == nil then game = rawget(_G, "KR_GAME") end
  return game == "kr3" and "kro" or "kr"
end

local function is_ours(f)
  return type(f) == "table" and f.group == M.GROUP and f.atlas == M.PAGE_KEY
end

local function good_scale(s)
  return type(s) == "number" and s > 0 and s < math.huge
end

-- Scale so our 226-wide frame draws as wide as the live native map button.
local function ref_scale_of(db)
  for _, name in ipairs(M.REF_FRAMES) do
    local f = rawget(db.db_atlas, name)
    if type(f) == "table" and good_scale(f.ref_scale) and type(f.size) == "table"
        and good_scale(f.size[1]) then
      return f.ref_scale * f.size[1] / M.FRAME_W
    end
  end
  for name in pairs(M.FRAMES) do
    local f = rawget(db.db_atlas, name)
    if is_ours(f) and good_scale(f.ref_scale) then return f.ref_scale end
  end
  return 1
end

-- false when Love can tell the file is missing, else true. Love 0.10.2 has
-- isFile / exists only (no getInfo).
local function page_missing(path, fs)
  if type(fs) ~= "table" then return false end
  for _, k in ipairs({"isFile", "exists"}) do
    if type(fs[k]) == "function" then
      local ok, yes = pcall(fs[k], path)
      if ok then return yes ~= true end
    end
  end
  return false
end

local function do_ensure(db, opts)
  local G = opts.gfx or (love and love.graphics)
  if type(G) ~= "table" or type(G.newImage) ~= "function"
      or type(G.newQuad) ~= "function" then
    return false, "no graphics"
  end
  -- Page: the live one, else the image we loaded before (a game switch can
  -- swap the db tables), else load it once.
  local page = rawget(db.db_images, M.PAGE_KEY)
  if type(page) ~= "table" or page[1] == nil then
    page = M._page
  end
  if page == nil then
    local path = opts.path or M.IMAGE_PATH
    if page_missing(path, opts.fs or (love and love.filesystem)) then
      return false, "page file missing"
    end
    local ok, im = pcall(G.newImage, path)
    if not ok or not im then return false, "page not loaded" end
    local w, h = im:getDimensions()
    if w ~= M.A_SIZE[1] or h ~= M.A_SIZE[2] then return false, "page size" end
    page = {im, w, h}
  end
  -- A name already taken by a frame that is not ours: leave it, use native.
  for name in pairs(M.FRAMES) do
    local cur = rawget(db.db_atlas, name)
    if cur ~= nil and not is_ours(cur) then return false, "name clash " .. name end
  end
  local scale = ref_scale_of(db)
  local built = {}
  for name, q in pairs(M.FRAMES) do
    built[name] = {
      a_name = M.PAGE_FILE,
      a_size = {M.A_SIZE[1], M.A_SIZE[2]},
      f_quad = {q[1], q[2], q[3], q[4]},
      size = {q[3], q[4]},
      trim = {0, 0, 0, 0},
      alias = {},
      group = M.GROUP,
      atlas = M.PAGE_KEY,
      ref_scale = scale,
      quad = G.newQuad(q[1], q[2], q[3], q[4], M.A_SIZE[1], M.A_SIZE[2]),
    }
  end
  -- Page first, then frames, so no frame ever points at a missing page.
  M._page = page
  db.db_images[M.PAGE_KEY] = page
  for name, f in pairs(built) do db.db_atlas[name] = f end
  return true
end

-- Registers (or refreshes) the page and our 4 frames in image_db, before
-- each new button: after a seamless game switch the db may have lost them
-- and the native scale may differ. Never throws. Returns ok, reason.
-- opts (tests): image_db, gfx, fs, path.
function M.ensure_sprites(opts)
  opts = opts or {}
  local db = opts.image_db
  if db == nil then
    local ok, I = pcall(require, "klove.image_db")
    db = ok and I or nil
  end
  if type(db) ~= "table" or type(db.db_images) ~= "table"
      or type(db.db_atlas) ~= "table" then
    return false, "no image_db"
  end
  local ok, done, why = pcall(do_ensure, db, opts)
  if not ok then return false, "error: " .. tostring(done) end
  return done, why
end

-- The sprite pair and label box for this game; the native frame 0003 (label
-- box as before) when our art could not be registered.
function M.pick_style(opts)
  local ok, why = M.ensure_sprites(opts)
  if ok then return M.STYLES[M.style_key(opts and opts.game)], true end
  if M._art_said ~= why then
    M._art_said = why
    log("MP button art not registered (%s): using %s", tostring(why), M.FALLBACK_SPRITE)
  end
  return {normal = M.FALLBACK_SPRITE, hover = M.FALLBACK_SPRITE,
          label_pos = M.STYLES.kr.label_pos, label_size = M.STYLES.kr.label_size}, false
end

function M.create_button()
  log("Creating MULTIPLAYER button...")

  local ok, result = pcall(function()
    local GGButton = rawget(_G, "GGButton")

    if not GGButton then
      log("ERROR: GGButton not found!")
      return nil
    end

    -- Our art, or the native mapButtons-notxt_0003 when it could not be
    -- registered.
    local style = M.pick_style()
    log("Creating GGButton with %s / %s", style.normal, style.hover)
    M._button = GGButton:new(style.normal, style.hover)

    if not M._button then
      log("ERROR: GGButton:new() returned nil")
      return nil
    end

    local v = vector()

    if M._button.label then
      M._button.label.pos = v(style.label_pos[1], style.label_pos[2])
      M._button.label.size = v(style.label_size[1], style.label_size[2])
      M._button.label.text_size = M._button.label.size
      M._button.label.font_size = M.LABEL_FONT_SIZE
      M._button.label.vertical_align = "middle"
      M._button.label.text_align = "center"
      M._button.label.text = "MULTIPLAYER"
      M._button.label.fit_lines = 1
      log("Label configured")
    else
      log("WARNING: Button has no label property")
    end

    M._button.on_click = function(this, button, x, y)
      log("MULTIPLAYER button clicked!")

      pcall(function()
        local S = rawget(_G, "S") or package.loaded["sound_db"]
        if S and S.queue then
          S:queue("GUIButtonCommon")
        end
      end)

      -- Online play only on the co-op save (slot 9, the slots screen's CO-OP)
      local on_coop_slot = false
      pcall(function()
        local save_sync = require("mod.coop.save_sync")
        on_coop_slot = save_sync.is_on_coop_slot()
      end)

      if not on_coop_slot then
        -- Same message as the M key (mod/init.lua)
        log("Blocked — not on the co-op save")
        rawset(_G, "_mp_last_ping", "Use the CO-OP save for online play")
        rawset(_G, "_mp_last_ping_frame", rawget(_G, "_mp_frame") or 0)
        return
      end

      pcall(function()
        local lobby = require("mod.ui.lobby")
        lobby.show()
      end)
    end

    log("Button created successfully")
    return M._button
  end)

  if not ok then
    log("ERROR creating button: %s", tostring(result))
    return nil
  end

  return result
end

-- MULTIPLAYER's centre x: one slot (170) left of the Shop at sw-780; at 4:3
-- (sw 1024) clamped to MIN_X, which still clears the Shop's 160.7 width.
M.SLOT_DX, M.MIN_X = 950, 82

function M.button_x(sw)
  return math.max(sw - M.SLOT_DX, M.MIN_X)
end

function M.add_button_to_window(window, sw, sh)
  if not M._button then
    M._button = M.create_button()
    if not M._button then
      return false
    end
  end

  local v = vector()

  -- Button bar: UPGRADES sw-440, HERO ROOM sw-610, SHOP sw-780, so
  -- MULTIPLAYER sw-950. Same y and centre anchor as the others.
  local button_x = M.button_x(sw)
  local button_y = sh - 90

  if M._button.size then
    M._button.anchor = v(M._button.size.x / 2, M._button.size.y / 2)
  end
  M._button.pos = v(button_x, button_y)

  window:add_child(M._button)

  log("Button added to window at (%d, %d)", button_x, button_y)
  return true
end

--------------------------------------------------------------------------------
-- Update (called each frame)
--------------------------------------------------------------------------------

function M.update()
  -- The shop runs first so it also sees the map go and closes itself.
  if M._shop == nil then
    local ok, sp = pcall(require, "mod.ui.shop_pages")
    M._shop = ok and type(sp) == "table" and sp or false
    if not M._shop then log("ERROR loading ui/shop_pages: %s", tostring(sp)) end
  end
  if M._shop then M._shop.update() end

  local screen_map = rawget(_G, "screen_map")

  if not screen_map then
    return
  end

  local window = screen_map.window

  if not window then
    return
  end

  -- A new window means we returned to the map from a level.
  if window ~= M._last_window then
    log("Window changed, resetting button state")
    M._button_added = false
    M._button = nil
    M._last_window = window
  end

  if not M._button_added then
    local sw = screen_map.sw or 1920
    local sh = screen_map.sh or 1080

    log("Attempting to add button (sw=%d, sh=%d)", sw, sh)

    if M.add_button_to_window(window, sw, sh) then
      M._button_added = true
      log("SUCCESS: Button added to map screen!")
    end
  end
end

return M
