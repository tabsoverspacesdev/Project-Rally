-- coop/hud_label.lua: centred game labels on a level's window (TASK-311)
--
-- Two co-op messages that used to be drawn from the present hook with Love's
-- default font and black rectangles are game labels now:
--   "waiting"  WAITING FOR ALL PLAYERS TO LOAD, while the synced start waits
--              (main_hook._waiting_for_sync_start; hero_spawn updates it)
--   "resume"   RESUMING IN n, the pause resume countdown of option B
--              (pause_sync sets _mp_resume_countdown; the present hook
--              updates it)
-- The look is the countdown banner's (mod/ui/countdown_banner.lua): a GGLabel
-- in the heading font "h", gold text with a black shadow, shrunk to one line.
--
-- Each label is a child of game_gui.window (all-desktop/game_gui.lua:441-452),
-- so the game's KWindow draws it: no present-hook drawing, no push/pop here.
-- Window units are game_gui.sw x game_gui.sh (ref height 768, :398-401).
-- game_gui:destroy (:811-818) drops the window, and the label with it.

local M = {}

local log = require("mod.logger").get("HUD_LABEL")

local TEXT_COLOR = { 252, 219, 139, 255 }   -- countdown_banner / loading_label
local SHADOW_COLOR = { 0, 0, 0, 255 }
local SHADOW_OFFSET = 2
local FONT_NAME = "h"
local MAX_SECONDS = 99

-- Box size, font size and centre height (fraction of sh), in window units.
-- 4:3 gives sw 1024, so every box fits with room on both sides.
M.SPECS = {
  waiting = { w = 720, h = 48, font_size = 28, y_frac = 0.3 },
  resume = { w = 600, h = 72, font_size = 44, y_frac = 0.5 },
  -- TASK-387c (fuse.md 4c): "<hero> stays home this time..." for 4 s at the
  -- level start (mod/coop/hero_picks.lua), low, near the hero portrait row.
  hero_home = { w = 900, h = 40, font_size = 24, y_frac = 0.82 },
}

M.WAITING_TEXT = "WAITING FOR ALL PLAYERS TO LOAD"
M.RESUME_FORMAT = "RESUMING IN %d"

M._labels = {}      -- [key] = { label, window }
M._last_err = {}    -- [key] = last error text, logged once

local function find_level_window()
  local gg = package.loaded["all-desktop.game_gui"] or package.loaded["game_gui"]
  if type(gg) ~= "table" or not gg.game then return nil end
  local window = gg.window
  if type(window) ~= "table" or type(window.add_child) ~= "function" then return nil end
  local sw, sh = gg.sw, gg.sh
  for _, n in ipairs({ sw, sh }) do
    if type(n) ~= "number" or n ~= n or n <= 0 or n == math.huge then return nil end
  end
  return window, sw, sh
end

local function remove(key)
  local entry = M._labels[key]
  M._labels[key] = nil
  local lbl = entry and entry.label
  if lbl and lbl.parent and type(lbl.parent.remove_child) == "function" then
    lbl.parent:remove_child(lbl)
  end
end

local function build(key, spec, window, sw, sh)
  local GGLabel = rawget(_G, "GGLabel")
  local V = package.loaded["klua.vector"]
  if not GGLabel or not V then return nil end
  local lbl = GGLabel:new(V.v(spec.w, spec.h))
  lbl.id = "mp_hud_label_" .. key
  lbl.text = ""
  lbl.font_name = FONT_NAME
  lbl.font_size = spec.font_size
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
  lbl.anchor = V.v(spec.w / 2, spec.h / 2)
  lbl.pos = V.v(sw / 2, sh * spec.y_frac)
  lbl.propagate_on_click = true      -- clicks go through to the game
  lbl.propagate_on_down = true
  lbl.propagate_on_up = true
  window:add_child(lbl)
  return lbl
end

-- "RESUMING IN n" for the seconds left, or nil when nothing counts down.
function M.resume_text(seconds)
  if type(seconds) ~= "number" or seconds ~= seconds or seconds <= 0 then return nil end
  local n = math.ceil(seconds)
  if n > MAX_SECONDS then n = MAX_SECONDS end
  return string.format(M.RESUME_FORMAT, n)
end

-- Every frame: text to show the label key with (alpha 0..1, default 1), or
-- nil to take it away. Nothing shows outside a level. Never throws; logs
-- each new error once.
function M.update(key, text, alpha)
  local ok, err = pcall(function()
    local spec = M.SPECS[key]
    if not spec then return end
    if type(text) ~= "string" or text == "" then remove(key); return end
    local window, sw, sh = find_level_window()
    if not window then remove(key); return end
    local entry = M._labels[key]
    if not entry or entry.window ~= window or entry.label.parent ~= window then
      remove(key)
      local lbl = build(key, spec, window, sw, sh)
      if not lbl then return end
      entry = { label = lbl, window = window }
      M._labels[key] = entry
    end
    local lbl = entry.label
    if lbl.text ~= text then lbl.text = text end
    local a = tonumber(alpha) or 1
    if a ~= a then a = 1 end
    lbl.alpha = math.max(0, math.min(1, a))
  end)
  if not ok and tostring(err) ~= M._last_err[key] then
    M._last_err[key] = tostring(err)
    log.error("[HUD_LABEL] %s update failed: %s", tostring(key),
      (M._last_err[key]:sub(1, 160):gsub("%c", " ")))
  end
end

-- The label shown for key, or nil (tests, autotest shots).
function M.label(key)
  local entry = M._labels[key]
  return entry and entry.label or nil
end

return M
