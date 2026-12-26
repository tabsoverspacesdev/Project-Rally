-- ui/mp_slot.lua — the CO-OP save button on the slots screen.
--
-- A fourth slot tablet on top of the game's slot panel, above SLOT 1. It is
-- built from the game's own `slot_view` KUI template but as a plain KView:
-- a SlotView with index 9 crashes (`sm[slot_idx]` in screen_slots). A
-- `select_bg` plate with "CO-OP" covers the tablet's baked "SLOT 1" lettering.
--
-- As a child of `slot_panel` it slides in and out with the slots, hides with
-- them, and sits under the delete / options / quit popups like they do.
-- Picking it is the game's own slot path: screen:handle_slot_button(9)
-- (load_slot or create_slot, set_active_slot, then the map).
--
-- Usage: mp_slot.update() each frame from the present hook.

local M = {}

local log = require("mod.logger").get("MP_SLOT")

--------------------------------------------------------------------------------
-- Constants
--------------------------------------------------------------------------------

local VIEW_ID = "mp_coop_slot"
local TEMPLATE = "slot_view"              -- <game>-desktop/data/kui_templates/slot_view.lua
-- select_bg is 208x38 (view_options atlas, loaded by the slots screen in
-- all three games).
local PLATE_IMAGE = "select_bg"
local PLATE_W, PLATE_H = 208, 38
local LABEL_TEXT = "CO-OP"
local LABEL_FONT = "h"
local LABEL_FONT_SIZE = 22
local LABEL_COLOR = { 252, 219, 139, 255 }   -- the game's gold label text

-- Per game: the panel-relative place (pos), the plate over the slot's
-- lettering (plate: x, y, w, h in the tablet), a plate behind the stars row
-- (row_plate, in the row) and the template child to hide (hide). Each
-- game's slot_view differs:
-- kr1: a 242x120 CSinkButton tablet with "SLOT 1" baked in (about x
--   28..125, y 18..52); above SLOT 1 (panel (72,60)), 4 px clear of it,
--   right of the banner's top corner.
-- kr2: the slot is only "SLOT n" lettering (a 159x54 KImageButton, art x
--   5..139, y 3..47) on the panel art's own hanging boards, stars row at y
--   54 (default black counts); there is no blank board frame, so a plate
--   over the lettering and one behind the row (counts in gold), above the
--   stick the boards hang from (panel art top y 66, slot 1 at (503,141)).
-- kr3: a 204x109 textless stone CSinkButton; its lettering is the
--   CHoverImage l_slot (138x42 at (16,15)), hidden for the plate; one step
--   up and left of slot 1 (427,92) as the slots step, 4 px clear of it.
M.LAYOUT = {
  kr1 = { pos = { 64, -64 }, plate = { 17, 12, 208, 38 * 1.1 } },
  kr2 = { pos = { 503, -20 }, plate = { 0, 2, 159, 46 }, row_plate = { -6, -2, 200, 34 },
    row = "l_stars", counts_color = LABEL_COLOR },
  kr3 = { pos = { 423, -17 }, plate = { 17, 14, 172, 40 }, hide = "l_slot" },
}

-- The running game's layout (kr1 for an unknown game).
function M.layout()
  local g = rawget(_G, "KR_GAME")
  return M.LAYOUT[g] or M.LAYOUT.kr1
end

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
-- Star counts (as SlotView:show)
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

-- The game's KUI classes are globals.
local function game_class(name)
  local c = rawget(_G, name)
  if type(c) ~= "table" then error(name .. " not loaded") end
  return c
end

-- A select_bg plate x, y, w, h (r = { x, y, w, h }) in parent, at index idx
-- (nil: on top).
local function plate_view(parent, r, idx)
  local plate = game_class("KImageView"):new(PLATE_IMAGE)
  plate.pos = v(r[1], r[2])
  plate.scale = v(r[3] / PLATE_W, r[4] / PLATE_H)
  parent:add_child(plate, idx)
  return plate
end

local function add_plate(content, r)
  plate_view(content, r)
  local label = game_class("GGLabel"):new(v(r[3], r[4]))
  label.pos = v(r[1], r[2])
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
  local lay = M.layout()
  t.pos = v(lay.pos[1], lay.pos[2])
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
  if lay.hide then
    local h = view:get_child_by_id(lay.hide)
    if h then h.hidden = true end
  end
  -- children[1] is the view CSinkButton moves on press: the plate sinks with
  -- it (Frontiers' KImageButton has none: on the button).
  add_plate(button.children[1] or button, lay.plate)
  local first = lay.row and view:get_child_by_id(lay.row)
  local row = first and first.parent
  if row and lay.row_plate then plate_view(row, lay.row_plate, 1) end
  if lay.counts_color then
    for _, id in ipairs({ "l_stars", "l_heroic", "l_iron" }) do
      local l = view:get_child_by_id(id)
      if l and type(l.colors) == "table" then l.colors.text = lay.counts_color end
    end
  end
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
