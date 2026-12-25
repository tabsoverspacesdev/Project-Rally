-- ui/countdown_banner.lua: "LEVEL STARTS IN n" on the map screen (TASK-311)
--
-- When the host starts a level and this player isn't ready, command_exec
-- enters the level after a few seconds (TASK-111) and lobby.lua counts down.
-- This draws that count. It used to be a black bar and Love's default font
-- drawn from the present hook; now it is a game label: the heading font "h"
-- with the gold text and black shadow of the game's end-of-level labels
-- (kr1-desktop/data/kui_templates/game_gui_defeat_view.lua:154-178), the same
-- style as ui/loading_label.lua.
--
-- It is a child of screen_map.window, so the game's KWindow draws it (no
-- present-hook drawing, no push/pop here). Map window units are sw x sh with
-- height 1080 (screen_map.lua:59, :178-189). It sits at the top centre; the
-- stars banner is at (sw - 190, 30) (screen_map.lua:679), so the label box
-- stays narrower than the gap to it even at 4:3 (sw 1440).

local M = {}

local log = require("mod.logger").get("COUNTDOWN_UI")

M.TEXT_FORMAT = "LEVEL STARTS IN %d"
local LABEL_W, LABEL_H = 640, 64          -- 4:3: x 400..1040, stars from ~1085
local TOP_Y = 26
local FONT_NAME, FONT_SIZE = "h", 40
local TEXT_COLOR = { 252, 219, 139, 255 }
local SHADOW_COLOR = { 0, 0, 0, 255 }
local SHADOW_OFFSET = 2
local MAX_SECONDS = 99                     -- bounds %d; the wait is 10 s

M._label = nil
M._window = nil
M._last_err = nil

local function find_map_window()
  local sm = package.loaded["all-desktop.screen_map"] or package.loaded["screen_map"]
  local window = type(sm) == "table" and sm.window or nil
  if type(window) ~= "table" or type(window.add_child) ~= "function" then return nil end
  local sw = sm.sw
  if type(sw) ~= "number" or sw ~= sw or sw <= 0 or sw == math.huge then
    sw = window.size and window.size.x
  end
  if type(sw) ~= "number" or sw ~= sw or sw <= 0 or sw == math.huge then return nil end
  return window, sw
end

local function remove()
  local lbl = M._label
  M._label, M._window = nil, nil
  if lbl and lbl.parent and type(lbl.parent.remove_child) == "function" then
    lbl.parent:remove_child(lbl)
  end
end

local function build(window, sw)
  local GGLabel = rawget(_G, "GGLabel")
  local V = require("klua.vector")
  if not GGLabel then return nil end
  local lbl = GGLabel:new(V.v(LABEL_W, LABEL_H))
  lbl.id = "mp_countdown_label"
  lbl.text = ""
  lbl.font_name = FONT_NAME
  lbl.font_size = FONT_SIZE
  lbl.fit_lines = 1
  lbl.text_align = "center"
  lbl.vertical_align = "middle"
  lbl.text_shadow = true
  lbl.text_shadow_offset = V.v(SHADOW_OFFSET, SHADOW_OFFSET)
  lbl.colors.text = { unpack(TEXT_COLOR) }
  lbl.colors.text_shadow = { unpack(SHADOW_COLOR) }
  lbl.colors.background = { 0, 0, 0, 0 }
  local scale = window.scale and window.scale.x
  if type(scale) == "number" and scale > 0 and scale < math.huge then
    lbl._font_scale = scale
  end
  lbl.anchor = V.v(LABEL_W / 2, 0)
  lbl.pos = V.v(sw / 2, TOP_Y)
  lbl.propagate_on_click = true
  lbl.propagate_on_down = true
  lbl.propagate_on_up = true
  window:add_child(lbl)
  return lbl
end

-- "LEVEL STARTS IN n" for a whole number of seconds left, or nil.
function M.text_for(seconds)
  if type(seconds) ~= "number" or seconds ~= seconds then return nil end
  local n = math.ceil(seconds)
  if n < 0 then n = 0 end
  if n > MAX_SECONDS then n = MAX_SECONDS end
  return string.format(M.TEXT_FORMAT, n)
end

-- Every frame from lobby.lua: seconds left while the countdown runs, nil to
-- take the label away. Never throws; logs each new error once.
function M.update(seconds)
  local ok, err = pcall(function()
    local text = M.text_for(seconds)
    if not text then remove(); return end
    local window, sw = find_map_window()
    if not window then remove(); return end
    if not M._label or M._window ~= window or M._label.parent ~= window then
      remove()
      M._label = build(window, sw)
      M._window = M._label and window or nil
      if not M._label then return end
    end
    if M._label.text ~= text then M._label.text = text end
  end)
  if not ok and tostring(err) ~= M._last_err then
    M._last_err = tostring(err)
    log.error("[COUNTDOWN_UI] update failed: %s", (M._last_err:sub(1, 160):gsub("%c", " ")))
  end
end

return M
