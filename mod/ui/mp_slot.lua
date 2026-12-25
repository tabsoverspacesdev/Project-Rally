-- ui/mp_slot.lua — the CO-OP save button on the slots screen (TASK-148;
-- design docs/design/coop-save.md "What players see")
--
-- A fourth slot tablet on top of the game's slot panel, above SLOT 1. It is
-- built from the game's own `slot_view` KUI template (the exact slot look:
-- CSinkButton tablet, star / heroic / iron counts over the baked icons) but
-- as a plain KView: a SlotView with index 9 crashes (`sm[slot_idx]`, all-
-- desktop/screen_slots.lua 2021 :200, 2026 :208). A `select_bg` plate with
-- "CO-OP" covers the tablet's baked "SLOT 1" lettering.
--
-- As a child of `slot_panel` it slides in and out with the slots, hides with
-- them, and sits under the delete / options / quit popups like they do.
-- Picking it is the game's own slot path: screen:handle_slot_button(9)
-- (load_slot or create_slot, set_active_slot, then the map).
--
-- Usage: mp_slot.update() each frame (the present hook in tools/inject_mod.py).

local M = {}

local log = require("mod.logger").get("MP_SLOT")

--------------------------------------------------------------------------------
-- Constants
--------------------------------------------------------------------------------

local VIEW_ID = "mp_coop_slot"
local TEMPLATE = "slot_view"              -- kr1-desktop/data/kui_templates/slot_view.lua
-- Panel-relative position: above SLOT 1 (panel (72,60)), 4 px clear of it,
-- right of the banner's top corner (designer plan, TASK-148 Log).
local POS_X, POS_Y = 64, -64
-- Plate over the tablet's "SLOT 1" lettering (about x 28..125, y 18..52 of
-- the 242x120 tablet). select_bg is 208x38 (view_options atlas).
local PLATE_IMAGE = "select_bg"
local PLATE_X, PLATE_Y = 17, 12
local PLATE_W, PLATE_H = 208, 38
local PLATE_SCALE_Y = 1.1
local LABEL_TEXT = "CO-OP"
local LABEL_FONT = "h"
local LABEL_FONT_SIZE = 22
local LABEL_COLOR = { 252, 219, 139, 255 }   -- the game's gold label text

--------------------------------------------------------------------------------
-- State
--------------------------------------------------------------------------------

M._view = nil          -- our tablet (KView)
M._window = nil        -- the slots window it was built for
M._picked = false      -- handle_slot_button already called for this window
M._panel_hidden = true -- slot_panel.hidden last frame (refresh on show)
M._build_failed = nil  -- window a build failed for (no retry per frame)

--------------------------------------------------------------------------------
-- Game access
--------------------------------------------------------------------------------

-- The slots screen object while it is the active screen, else nil.
local function slots_screen()
  local d = package.loaded["director"]
  if type(d) ~= "table" then return nil, nil end
  local ai = d.active_item
  if type(ai) ~= "table" or ai.item_name ~= "slots" or not ai.window then return nil, d end
  if type(ai.handle_slot_button) ~= "function" then return nil, d end
  return ai, d
end

local function save_sync()
  local ok, ss = pcall(require, "mod.coop.save_sync")
  if ok and type(ss) == "table" then return ss end
  return nil
end

--------------------------------------------------------------------------------
-- Star counts (as SlotView:show, screen_slots.lua 2021 :280-284)
--------------------------------------------------------------------------------

local function refresh_counts()
  local view = M._view
  if not view then return end
  local ss = save_sync()
  if not ss then return end
  local total, heroic, iron = ss.coop_star_total()
  local GS = package.loaded["game_settings"]
  local max_stars = type(GS) == "table" and GS.max_stars or nil
  local l_stars = view:get_child_by_id("l_stars")
  local l_heroic = view:get_child_by_id("l_heroic")
  local l_iron = view:get_child_by_id("l_iron")
  if l_stars then l_stars.text = tostring(total or 0) .. "/" .. tostring(max_stars or "?") end
  if l_heroic then l_heroic.text = tostring(heroic or 0) end
  if l_iron then l_iron.text = tostring(iron or 0) end
end

--------------------------------------------------------------------------------
-- Picking the co-op save
--------------------------------------------------------------------------------

local function pick_coop_save()
  pcall(function()
    local S = package.loaded["sound_db"]
    if S and S.queue then S:queue("GUIButtonCommon") end
  end)
  local screen, d = slots_screen()
  if not screen or M._picked or (d and d.next_item_name ~= nil) then return end
  local ss = save_sync()
  if not ss then
    log.error("CO-OP save not picked: save_sync not loaded")
    return
  end
  if ss.is_joiner_session() then
    -- create_slot would be refused and the game would open the map with no slot.
    log.error("CO-OP save not picked: a joined session is still open")
    return
  end
  M._picked = true
  log.info("CO-OP save picked (slot %d)", ss.COOP_SLOT_IDX)
  screen:handle_slot_button(ss.COOP_SLOT_IDX)
end

--------------------------------------------------------------------------------
-- Building the tablet
--------------------------------------------------------------------------------

local function v(x, y) return { x = x, y = y } end

-- The game's KUI classes are globals (klove/kui.lua, all/gg_views.lua).
local function game_class(name)
  local c = rawget(_G, name)
  if type(c) ~= "table" then error(name .. " not loaded") end
  return c
end

local function add_plate(content)
  local plate = game_class("KImageView"):new(PLATE_IMAGE)
  plate.pos = v(PLATE_X, PLATE_Y)
  plate.scale = v(1, PLATE_SCALE_Y)
  content:add_child(plate)

  local label = game_class("GGLabel"):new(v(PLATE_W, PLATE_H * PLATE_SCALE_Y))
  label.pos = v(PLATE_X, PLATE_Y)
  label.text_size = label.size
  label.text = LABEL_TEXT
  label.font_name = LABEL_FONT
  label.font_size = LABEL_FONT_SIZE
  label.fit_lines = 1
  label.text_align = "center"
  label.vertical_align = "middle"
  label.colors.text = LABEL_COLOR
  content:add_child(label)
end

local function build(slot_panel)
  local kui_db = package.loaded["klove.kui_db"]
  if type(kui_db) ~= "table" then error("klove.kui_db not loaded") end
  local t = kui_db:get_table(TEMPLATE)
  if type(t) ~= "table" then error("template " .. TEMPLATE .. " not found") end
  -- A plain KView, never a SlotView (see the header).
  t.class = nil
  t.slot_idx = nil
  t.id = VIEW_ID
  t.pos = v(POS_X, POS_Y)
  local view = game_class("KView"):new_from_table(t)

  -- No delete for the co-op save; always the "used" tablet.
  local delete_btn = view:get_child_by_id("button_slot_delete")
  if delete_btn and delete_btn.parent then delete_btn.parent:remove_child(delete_btn) end
  local used = view:get_child_by_id("slot_used")
  local empty = view:get_child_by_id("slot_empty")
  if empty then empty.hidden = true end
  if used then used.hidden = false end

  local button = view:get_child_by_id("button_slot")
  if not button then error("button_slot missing in " .. TEMPLATE) end
  button.on_click = function() pick_coop_save() end
  -- children[1] is the view CSinkButton moves on press: the plate sinks with it.
  add_plate(button.children[1] or button)
  button:on_exit()

  slot_panel:add_child(view)
  return view
end

--------------------------------------------------------------------------------
-- Update (each frame)
--------------------------------------------------------------------------------

function M.update()
  local screen = slots_screen()
  if not screen then return end
  local window = screen.window

  if window ~= M._window then
    M._window = window
    M._view = nil
    M._picked = false
    M._panel_hidden = true
    M._build_failed = nil
  end

  local slot_panel = screen.slot_panel
  if type(slot_panel) ~= "table" then return end

  if not M._view or M._view.parent ~= slot_panel then
    if M._build_failed == window then return end
    -- Any pending session record goes into the co-op save before its star
    -- count is drawn (once per process; save_sync guards it).
    local ss = save_sync()
    if ss then pcall(ss.apply_at_startup) end
    local ok, result = pcall(build, slot_panel)
    if not ok then
      M._build_failed = window
      log.error("CO-OP button not built: %s", tostring(result):sub(1, 160))
      return
    end
    M._view = result
    pcall(refresh_counts)
    log.info("CO-OP button added to the slots screen")
  end

  local hidden = slot_panel.hidden and true or false
  if M._panel_hidden and not hidden then pcall(refresh_counts) end
  M._panel_hidden = hidden
end

function M.reset()
  M._view = nil
  M._window = nil
  M._picked = false
  M._panel_hidden = true
  M._build_failed = nil
end

return M
