-- ui/thunder_pick.lua: the power 1 pick between the game's own Rain of Fire
-- and Origins' Thunderbolt, and the in-level power 1 button's look.
--
-- Lobby (map screen only): in the local player's row, left of the hero
-- portrait, the two powers' upgrade-screen icons. The picked one is lit with
-- the upgrade screen's bought ring; the other shows its Disabled_ twin and
-- lights up on hover. A click saves the pick through thunder.set_pick. Shown
-- only while thunder is open in this lobby (thunder.mount_wanted) and every
-- frame is loaded; otherwise nothing.
--
-- Level: power 1 of a player whose cast is the thunderbolt takes Origins' own
-- button look (the IS_KR3 branch of Power1Button:initialize): icon 17 under
-- the mask animation. Decided once per button; a restart's new button is
-- decided again.
--
-- Upgrade Tree: the same pick as checkboxes under the two spells' emblems,
-- ui/upgrade_spell_checkbox.lua, driven from update_button. A pick made there
-- rebuilds the lobby row (pick_changed). One pick for the whole lobby: on a
-- joined client the row shows the
-- host's pick, captioned "Host: ...", with no clickable icon, and is built
-- again when the host's pick changes (follow_row).
--
-- No drawing of its own: game views only (KImageView, KImageButton, GGLabel),
-- drawn by the lobby window or by game_gui.
local M = {}

local log = require("mod.logger").get("THUNDER_UI")

-- Loaded once with this module (never per frame).
local cb_ok, spell_cb = pcall(require, "mod.ui.upgrade_spell_checkbox")
if not (cb_ok and type(spell_cb) == "table") then
  log.error("ui/upgrade_spell_checkbox not loaded: %s", tostring(spell_cb):sub(1, 120))
  spell_cb = nil
end

M.MAP_ITEM = "map"                     -- director_data item_props key
M.RAIN_CLASS = "rain"
M.ICON_FMT = "Upgrades_Icons_%04i"
M.DISABLED = "Disabled_"
M.ON_RING = "Upgrades_Icons_Bought"
M.PICKS = { "rain", "thunder" }        -- thunder.PICK_RAIN, thunder.PICK_THUNDER
M.NAMES = { rain = "Rain of Fire", thunder = "Thunderbolt" }

-- Layout in the lobby panel's units (options_bg_notxt 720x570; rows at
-- ROW_START_Y + n * ROW_STEP, name at row_y, portrait centred at x 260,
-- row_y + 55, hero name and status from x 330). The icons are 76x78 frames
-- at 0.6 (46x47) and sit left of the portrait: x 72..118 and 132..178, the
-- portrait's 80 target box starts at 220. Caption under them ends at
-- row_y + 98, before the next row's name (row_y + 130) and the client's
-- READY (top sh - 226 = 344, row 2 caption ends 328).
M.ICON_SCALE = 0.6
M.ICON_X = { 72, 132 }
M.ICON_DY = 30
M.CAPTION_X, M.CAPTION_W = 60, 130
M.CAPTION_DY, M.CAPTION_H = 80, 18
M.CAPTION_FONT = 11
M.CAPTION_COLOR = { 255, 215, 0, 230 }   -- the lobby hint's gold
M.HOST_PREFIX = "Host: "                 -- a joined client's caption

-- Power1Button's IS_KR3 animations.
M.MASK_LAST = 45
-- MousePointer's KR1/Frontiers power 1 pin; Origins casts no Rain of Fire,
-- so only these two games ever swap it.
M.RAIN_POINTER = "pointer_user_power_0001"

M._why = nil          -- last reason the pick was left out (logged on change)
M._button_why = nil   -- last reason a button kept the game's look

local function info_on_change(field, why)
  if why == M[field] then return end
  M[field] = why
  if why then log.info("%s", why) end
end

-- Loaded at start by powers.lua and upgrades_view.lua. Read from
-- package.loaded only: a failed require every frame would search the files.
local function thunder()
  local th = package.loaded["mod.coop.thunder"]
  return type(th) == "table" and th or nil
end

local function xthunder()
  local xt = package.loaded["mod.content.xgame_thunder"]
  return type(xt) == "table" and xt or nil
end

local function atlas()
  local I = package.loaded["klove.image_db"]
  return type(I) == "table" and type(I.db_atlas) == "table" and I.db_atlas or nil
end

-- The director's shown item ("map", "game", ...), or nil.
local function shown_item()
  local d = package.loaded["director"]
  local ai = type(d) == "table" and d.active_item or nil
  return type(ai) == "table" and ai.item_name or nil
end

-- The running game's rain level 1 icon frame (each game numbers it in its
-- own upgrades list), or nil.
local function rain_icon()
  local UP = package.loaded["upgrades"]
  if type(UP) ~= "table" or type(UP.list) ~= "table" then return nil end
  for _, u in pairs(UP.list) do
    if type(u) == "table" and u.class == M.RAIN_CLASS and u.level == 1
        and type(u.icon) == "number" then
      return string.format(M.ICON_FMT, u.icon)
    end
  end
  return nil
end

local function missing_frame(db, names)
  for _, name in ipairs(names) do
    if type(name) ~= "string" or type(db[name]) ~= "table" then
      return "frame " .. tostring(name) .. " missing"
    end
  end
  return nil
end

-- The pick's frames and the saved pick, or nil, why.
function M.pick_state()
  if shown_item() ~= M.MAP_ITEM then return nil, "pick: not on the map" end
  local th = thunder()
  if not th then return nil, "pick: no thunder module" end
  local ok, open = pcall(th.mount_wanted)
  if not (ok and open) then return nil, "pick: thunder not open in this lobby" end
  local xt = xthunder()
  if not xt then return nil, "pick: thunder content not loaded" end
  local iok, icons, iwhy = pcall(xt.load_icons)
  if not (iok and icons) then return nil, "pick: icons " .. tostring(iok and iwhy or icons) end
  local db = atlas()
  if not db then return nil, "pick: no image db" end
  local rain = rain_icon()
  if not rain then return nil, "pick: no rain level 1 icon" end
  local f = {
    rain = { on = rain, off = M.DISABLED .. rain },
    thunder = { on = xt.icon_frame(1, false), off = xt.icon_frame(1, true) },
  }
  local miss = missing_frame(db, { f.rain.on, f.rain.off, f.thunder.on, f.thunder.off, M.ON_RING })
  if miss then return nil, "pick: " .. miss end
  if type(rawget(_G, "KImageView")) ~= "table" or type(rawget(_G, "KImageButton")) ~= "table" then
    return nil, "pick: game classes missing"
  end
  local pick, client
  if spell_cb then
    pick, client = spell_cb.active_pick(th), spell_cb.joined_client()
  else
    pick, client = th.pick() == "thunder" and "thunder" or "rain", false
  end
  return { pick = pick, frames = f, client = client }
end

-- True while the pick would be shown (lobby.update rebuilds on a change).
function M.shown()
  local st, why = M.pick_state()
  info_on_change("_why", why)
  return st ~= nil
end

local function play_click()
  local S = rawget(_G, "S")
  if type(S) == "table" then pcall(function() S:queue("GUIButtonCommon") end) end
end

local function set_children_propagate(view)
  view.propagate_on_click, view.propagate_on_down, view.propagate_on_up = true, true, true
end

-- Adds the pick to the local player's row. u: { v = vector ctor, unit_k,
-- label = fn(text, w, h, font) -> GGLabel, rebuild = fn() }. Returns true
-- when added.
function M.add(panel, row_y, u)
  local st, why = M.pick_state()
  info_on_change("_why", why)
  if not st then return false end
  M._lobby_rebuild = u.rebuild
  M._row_pick = st.pick
  local KImageView, KImageButton = rawget(_G, "KImageView"), rawget(_G, "KImageButton")
  local s = M.ICON_SCALE * (u.unit_k or 1)
  for i, p in ipairs(M.PICKS) do
    local fr = st.frames[p]
    local view
    if p == st.pick then
      view = KImageView:new(fr.on)
      local ring = KImageView:new(M.ON_RING)
      set_children_propagate(ring)
      view:add_child(ring)
    elseif st.client then
      -- the host picks for the lobby: the other power shows, unclickable
      view = KImageView:new(fr.off)
      set_children_propagate(view)
    else
      view = KImageButton:new(fr.off, fr.on)
      view.on_click = function()
        play_click()
        local th = thunder()
        local ok = th and th.set_pick(p)
        if not ok then log.error("Power 1 pick %s not saved", p) end
        u.rebuild()
      end
    end
    view.scale = u.v(s, s)
    view.pos = u.v(M.ICON_X[i], row_y + M.ICON_DY)
    panel:add_child(view)
  end
  local text = (st.client and M.HOST_PREFIX or "") .. M.NAMES[st.pick]
  local cap = u.label(text, M.CAPTION_W, M.CAPTION_H, M.CAPTION_FONT)
  cap.pos = u.v(M.CAPTION_X, row_y + M.CAPTION_DY)
  cap.fit_lines = 1
  cap.colors.text = M.CAPTION_COLOR
  panel:add_child(cap)
  return true
end

-- The Upgrade Tree saved a new pick: the lobby row, when it is
-- up, is built again with it. Only in the connected lobby, the one state
-- whose rows the rebuild draws.
function M.pick_changed()
  local L = package.loaded["mod.ui.lobby"]
  if type(M._lobby_rebuild) ~= "function" or type(L) ~= "table" then return false end
  if L.state ~= "CONNECTED" or not L.panel then return false end
  local ok, err = pcall(M._lobby_rebuild)
  if not ok then log.error("Lobby pick not rebuilt: %s", tostring(err):sub(1, 120)) end
  return ok
end

--------------------------------------------------------------------------------
-- The level's power 1 button
--------------------------------------------------------------------------------

-- Power1Button's IS_KR3 animation set on the mask.
local function kr3_animations(prefix)
  return {
    default = { from = 1, to = 1, prefix = prefix },
    highlighted = { from = 45, to = 45, prefix = prefix },
    cooldown = { from = 1, to = 1, prefix = prefix },
    locked = { from = 30, to = 30, prefix = prefix },
    unlocked = { from = 30, to = 44, prefix = prefix },
    selected = { from = 29, to = 29, prefix = prefix },
    ready = { from = 1, to = 28, prefix = prefix, post = { 1 } },
  }
end

-- nil when this button should look like Origins' thunder, else why not.
local function button_problem()
  local th = thunder()
  if not th then return "button: no thunder module" end
  local ok, pick = pcall(th.cast_pick)
  if not (ok and pick == "thunder") then return nil, true end   -- the game's own power 1
  local xt = xthunder()
  if not (xt and type(xt.ready) == "function" and xt.ready()) then
    return "button: thunder content not ready"
  end
  local db = atlas()
  if not db then return "button: no image db" end
  local names = { xt.POWER_ICON }
  for i = 1, M.MASK_LAST do
    names[#names + 1] = string.format("%s_%04i", xt.POWER_MASK_PREFIX, i)
  end
  local miss = missing_frame(db, names)
  if miss then return "button: " .. miss end
  if type(rawget(_G, "KImageView")) ~= "table" then return "button: game classes missing" end
  return nil
end

-- Origins' look on a KR1/Frontiers Power1Button: its own image becomes
-- icon 17 (anchor kept at the bottom-left, as PowerButton:initialize sets
-- it), the fire animation on the button goes, and a mask view child runs
-- the KR3 animations (PowerButton:set_mode drives self.mask once it exists).
local function apply_look(btn, xt)
  btn:set_image(xt.POWER_ICON)
  btn.anchor.x, btn.anchor.y = 0, btn.size.y
  -- The cooldown shade from the new size, as PowerButton:initialize does.
  local cv = btn.cooldown_view
  if type(cv) == "table" and cv.size and cv.pos then
    cv.size.x, cv.size.y = btn.size.x - 18, btn.size.y - 19
    cv.pos.x, cv.pos.y = 9, 10 + cv.size.y
  end
  btn.animation = nil
  btn.animations = kr3_animations(xt.POWER_MASK_PREFIX)
  local mask = rawget(_G, "KImageView"):new(xt.POWER_MASK_PREFIX .. "_0001")
  set_children_propagate(mask)
  btn:add_child(mask)
  btn.mask = mask
  mask.animation = btn.animations[btn.mode] or btn.animations.default
  mask.ts = 0
end

-- The power 1 aiming pin (MousePointer:initialize's p1i, the child of the
-- GUI_MODE_POWER_1 pointer view) and its parent, or nil.
local function power_pin()
  local gg = package.loaded["game_gui"]
  local mp = type(gg) == "table" and gg.mouse_pointer or nil
  local ptrs = type(mp) == "table" and mp.pointers or nil
  local mode = rawget(_G, "GUI_MODE_POWER_1")
  local set = type(ptrs) == "table" and mode ~= nil and ptrs[mode] or nil
  local p1b = type(set) == "table" and set.default or nil
  if type(p1b) ~= "table" or type(p1b.children) ~= "table" then return nil end
  for _, c in ipairs(p1b.children) do
    if type(c) == "table" and (c.image_name == M.RAIN_POINTER or c._mp_thunder_pin) then
      return c, p1b
    end
  end
  return nil
end

-- Origins' pin on the power 1 pointer, anchored as MousePointer:initialize
-- does: bottom centre on the target circle's centre. nil, or why not.
local function apply_pointer(xt)
  local name = xt.POWER_POINTER
  if type(name) ~= "string" then return "pointer: no thunder pin name" end
  local db = atlas()
  if not db then return "pointer: no image db" end
  local miss = missing_frame(db, { name })
  if miss then return "pointer: " .. miss end
  local pin, p1b = power_pin()
  if not pin then return "pointer: no power 1 pin" end
  if pin._mp_thunder_pin then return nil end
  pin:set_image(name)
  pin.anchor.x, pin.anchor.y = pin.size.x / 2, pin.size.y
  pin.pos.x, pin.pos.y = p1b.size.x / 2, p1b.size.y / 2
  pin._mp_thunder_pin = true
  return nil
end

-- Retried each frame until the pin is swapped; a failure never touches the
-- button's own look.
local function update_pointer(btn)
  local ok, why = pcall(apply_pointer, xthunder())
  if not ok then why = "pointer: " .. tostring(why):sub(1, 120) end
  if why then
    info_on_change("_pointer_why", why)
    return
  end
  btn._mp_thunder_pin = true
  M._pointer_why = nil
  log.info("Power 1 pointer: Origins' thunderbolt pin")
end

-- Once per new power 1 button.
local function update_power_button()
  local gg = package.loaded["game_gui"]
  local btn = type(gg) == "table" and gg.power_1 or nil
  if type(btn) ~= "table" then return end
  if btn._mp_thunder_look ~= nil then
    if btn._mp_thunder_look == true and not btn._mp_thunder_pin then update_pointer(btn) end
    return
  end
  local why, own = button_problem()
  if why or own then
    btn._mp_thunder_look = false
    info_on_change("_button_why", why)
    return
  end
  local ok, err = pcall(apply_look, btn, xthunder())
  btn._mp_thunder_look = ok
  if ok then
    M._button_why = nil
    log.info("Power 1 button: Origins' thunderbolt look")
    update_pointer(btn)
  else
    log.error("Power 1 button look failed: %s", tostring(err):sub(1, 120))
  end
end

M._cb_error_logged = false

-- A built lobby row follows the lobby's pick: the host's pick reaching a
-- client (or a pick made elsewhere) rebuilds the row once.
local function follow_row()
  if M._row_pick == nil then return end
  local th = thunder()
  if not th then return end
  local now = spell_cb.active_pick(th)
  if now == M._row_pick then return end
  M._row_pick = now
  M.pick_changed()
end

-- Every frame (lobby.update): the Upgrade Tree's checkboxes and
-- the lobby row's pick, then the power 1 button.
function M.update_button()
  if spell_cb then
    local ok, err = pcall(spell_cb.update)
    if ok then ok, err = pcall(follow_row) end
    if not ok and not M._cb_error_logged then
      M._cb_error_logged = true
      log.error("Spell checkboxes: %s", tostring(err):sub(1, 120))
    end
  end
  return update_power_button()
end

return M
