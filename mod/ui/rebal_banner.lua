-- ui/rebal_banner.lua: the Rebalanced start notice and the star stamp (TASK-712, plan 1)
--
-- docs/design/multiplayer-2p-to-6p-rebalance-plan.md section 1: at level
-- start, One Kingdom Rebalanced shows
--   host:   LEVEL 5 - VETERAN - REBALANCED 2P
--   client: JOINING LEVEL 5 - VETERAN - REBALANCED 2P (host's setting)
-- and Classic Co-op shows no tag. Stars and records earned under Rebalanced
-- carry the stamp "Rebalanced" (stamp_label) and never overwrite Classic.
--
-- Look: the game's own HUD notice (HudCountersView:show_bonus, all-desktop/
-- game_gui.lua): a GGShaderLabel in the heading font "h" (ObelixPro, data/
-- font_subst.lua) with p_outline + p_glow, so it reads over any battlefield
-- without a box. Text is the game's heading gold (252,219,139), outline dark
-- wood brown (#FCDB8B on #3A2410 = 10.9:1). It fades in, holds, fades out
-- after SHOW_S seconds and never takes a click (propagate_on_down/up/click).
--
-- It is a child of game_gui.layer_gui_hud (sw x sh, GUI ref height 768), so
-- the game's KWindow draws and updates it: no present hook, no push/pop here.
-- game_gui:destroy() takes it away at level exit or restart; a new level's
-- layer builds a new label. It hides on hump.signal game-victory/defeat.
-- Placement: top centre at 0.24 sh (GUI y 164..204, 156..212 with the shader
-- margin). Clear of: the achievement banner (layer_gui_game, bottom ~100),
-- the split-gold plate for 2P-6P (top_gold_bar, bottom ~47 GUI) and its
-- donate popover (gold_donate, bottom ~148 GUI: -22 + 0.9 * 768/1080 * 265),
-- the top-right pause/encyclopedia buttons (y < ~80), and the 0.3 sh co-op
-- line (230). Vertical clearance holds at every width because the HUD scales
-- by height. The label box is 0.8 sw wide; fit_lines 1 shrinks the font for
-- the long client line at 4:3.
--
-- Wiring (software engineer, not in this file): at level start call
-- M.show({ ruleset = "okr"|"rebal"|"classic", level = n, difficulty = d,
--          players = N, is_host = bool }). "okr" (the facade/sync name) and
-- "rebal" both mean One Kingdom Rebalanced; "classic" shows nothing.

local M = {}

local log = require("mod.logger").get("REBAL_UI")

M.STAMP = "Rebalanced"
M.SHOW_S = 4.5         -- seconds on screen, fades included
M.FADE_IN_S = 0.25
M.FADE_OUT_S = 0.6
M.MAX_PLAYERS = 6

-- KR1 difficulty names (constants.lua DIFFICULTY_EASY..IMPOSSIBLE = 1..4).
M.DIFF_NAMES = { "CASUAL", "NORMAL", "VETERAN", "IMPOSSIBLE" }

local HOST_FMT = "LEVEL %d - %s - REBALANCED %dP"
local CLIENT_FMT = "JOINING LEVEL %d - %s - REBALANCED %dP (host's setting)"

local WIDTH_K, TOP_K = 0.8, 0.24         -- of sw / of sh
local LABEL_H = 40
local FONT_NAME, FONT_SIZE = "h", 24
local TEXT_COLOR = { 252, 219, 139, 255 }
-- Shader args are 0..1 floats (shader uniforms), like the game's lbl_bonus.
local OUTLINE = { thickness = 1.5, outline_color = { 0.23, 0.14, 0.06, 1 } }
local GLOW = { thickness = 1, glow_color = { 0, 0, 0, 0.8 } }

M._label = nil          -- the GGShaderLabel while its layer lives
M._layer = nil          -- the layer_gui_hud it hangs on
M._remaining = 0        -- seconds left; 0 = not showing
M._signals = false

local function int_in(x, lo, hi)
  if type(x) ~= "number" or x ~= x or x % 1 ~= 0 or x < lo or x > hi then return nil end
  return x
end

local function diff_name(d)
  if type(d) == "number" then
    return int_in(d, 1, #M.DIFF_NAMES) and M.DIFF_NAMES[d] or nil
  end
  if type(d) == "string" then
    local up = d:upper()
    for _, n in ipairs(M.DIFF_NAMES) do
      if n == up then return n end
    end
  end
  return nil
end

-- Pure: the banner line for info, or nil (Classic, a bad ruleset or bad fields).
function M.text_for(info)
  if type(info) ~= "table" then return nil end
  local rs = rawget(info, "ruleset")
  if rs ~= "okr" and rs ~= "rebal" then return nil end
  local level = int_in(rawget(info, "level"), 1, 999)
  local players = int_in(rawget(info, "players"), 1, M.MAX_PLAYERS)
  local diff = diff_name(rawget(info, "difficulty"))
  if not level or not players or not diff then return nil end
  local fmt = rawget(info, "is_host") == true and HOST_FMT or CLIENT_FMT
  return string.format(fmt, level, diff, players)
end

-- Pure: the stamp for a star or record badge; nil under Classic.
function M.stamp_label(is_rebal)
  if is_rebal == true then return M.STAMP end
  return nil
end

local function get_game_gui()
  return package.loaded["all-desktop.game_gui"] or package.loaded["game_gui"]
end

local function hide_now()
  M._remaining = 0
  if M._label then
    M._label.hidden = true
    M._label.alpha = 1
  end
end

-- Runs from the label's update (the game's window:update), once per frame.
local function step(lbl, dt)
  if M._remaining <= 0 or lbl ~= M._label then return end
  if type(dt) ~= "number" or dt ~= dt or dt < 0 then return end
  M._remaining = math.max(0, M._remaining - dt)
  local elapsed = M.SHOW_S - M._remaining
  lbl.alpha = math.max(0, math.min(1, elapsed / M.FADE_IN_S, M._remaining / M.FADE_OUT_S))
  if M._remaining <= 0 then hide_now() end
end

local function build_label(layer)
  local GGShaderLabel = rawget(_G, "GGShaderLabel")
  local V = package.loaded["klua.vector"]
  if not GGShaderLabel or not V then return nil end
  local sw = layer.size and layer.size.x or 1024
  local sh = layer.size and layer.size.y or 768
  local w = math.floor(sw * WIDTH_K)
  local lbl = GGShaderLabel:new(V.v(w, LABEL_H))
  lbl.id = "mp_rebal_banner"
  lbl.text = ""
  lbl.text_align = "center"
  lbl.vertical_align = "middle"
  lbl.font_name = FONT_NAME
  lbl.font_size = FONT_SIZE
  lbl.fit_lines = 1
  lbl.colors.text = { unpack(TEXT_COLOR) }
  lbl.colors.background = { 0, 0, 0, 0 }
  lbl.shaders = { "p_outline", "p_glow" }
  lbl.shader_margin = 8
  lbl.shader_args = { OUTLINE, GLOW }
  lbl.anchor = V.v(w / 2, LABEL_H / 2)
  lbl.pos = V.v(sw / 2, math.floor(sh * TOP_K))
  lbl.propagate_on_click = true      -- clicks go through to the map
  lbl.propagate_on_down = true
  lbl.propagate_on_up = true
  lbl.hidden = true
  local class_update = lbl.update
  lbl.update = function(self, dt)
    class_update(self, dt)
    step(self, dt)
  end
  layer:add_child(lbl)
  return lbl
end

-- The label on the current level's HUD layer, built once per layer.
local function ensure_label()
  local gg = get_game_gui()
  local layer = gg and gg.game and gg.layer_gui_hud
  if not layer or type(layer.add_child) ~= "function" then return nil end
  if M._label and M._layer == layer and M._label.parent == layer then return M._label end
  M._label, M._layer, M._remaining = nil, nil, 0
  local lbl = build_label(layer)
  if lbl then M._label, M._layer = lbl, layer end
  return lbl
end

function M.hide()
  pcall(hide_now)
end

local function listen_level_end()
  if M._signals then return end
  local signal = package.loaded["hump.signal"]
  if not signal or type(signal.register) ~= "function" then return end
  M._signals = true
  signal.register("game-victory", M.hide)
  signal.register("game-defeat", M.hide)
end

-- Shows the start notice for SHOW_S; a second call restarts it (never stacks).
-- Returns true when shown, false for Classic or no HUD. Never throws.
function M.show(info)
  local text = M.text_for(info)
  if not text then
    hide_now()
    log.debug("[REBAL_BANNER] no banner (classic or bad info)")
    return false
  end
  local ok, res = pcall(function()
    listen_level_end()
    local lbl = ensure_label()
    if not lbl then return false end
    if lbl.text ~= text then
      lbl.text = text
      if type(lbl.redraw) == "function" then lbl:redraw() end
    end
    M._remaining = M.SHOW_S
    lbl.hidden = false
    lbl.alpha = 0
    return true
  end)
  if not ok then
    log.error("[REBAL_BANNER] show failed: %s", tostring(res))
    return false
  end
  log.info("[REBAL_BANNER] %s: %s", res and "shown" or "no HUD", text)
  return res == true
end

function M.is_showing()
  local lbl = M._label
  return M._remaining > 0 and lbl ~= nil and lbl.parent ~= nil and not lbl.hidden
end

return M
