-- ui/gold_notice.lua: "GOLD ALREADY SPENT" for the buyer of a refused purchase
--
-- The host refuses a build or upgrade when the shared gold was spent first,
-- by the partner or by the buyer's own earlier click in the same net tick
-- (TASK-088, [GOLD_GATE] in mod/net/lockstep.lua). The buyer's counter may
-- still show the old amount for a moment, so the text says the gold is
-- already spent rather than "not enough". lockstep calls the
-- listener this module registers with set_spend_refused_listener(fn) on the
-- buyer's machine only, as fn({cmd, cost, gold, holder_id?, power_name?}).
--
-- Look: the game's own HUD notice. HudCountersView:show_bonus
-- (all-desktop/game_gui.lua:3759) shows a GGShaderLabel with p_outline and
-- p_glow beside the counters and fades it out; this is the same kind of label
-- in red, hung under the gold counter, and the gold number itself turns red
-- while it shows (the game greys out a tower button it cannot afford, and
-- plays no sound for it, game_gui.lua:6762).
--
-- The label is a child of game_gui.hud_counters, so the game's own KWindow
-- draws and updates it (no present hook, no push/pop here), it moves with the
-- HUD, and game_gui:destroy() takes it away at level exit or restart.

local M = {}

local log = require("mod.logger").get("GOLD_UI")

M.TEXT = "GOLD ALREADY SPENT"
M.SHOW_S = 2.0          -- seconds on screen, fade included
M.FADE_S = 0.5          -- last part of SHOW_S fades out
M.POP_S = 0.15          -- pop-in at the start
M.POP_SCALE = 1.25

-- In hud_counters coordinates (GUI ref 1024x768; the HUD is scaled 0.9).
-- lbl_gold sits at (136, 44) size 71x35; the top_left bar ends near y 75.
local LABEL_W, LABEL_H = 190, 24
local LABEL_X, LABEL_Y = 160, 90         -- centre of the label
local FONT_NAME, FONT_SIZE = "h", 14     -- the tower tooltip's title font
local TEXT_COLOR = { 255, 255, 255, 255 }
local GOLD_FLASH_COLOR = { 255, 70, 50, 255 }
-- Shader args are 0..1 floats (shader uniforms), like the game's lbl_bonus.
local OUTLINE = { thickness = 1, outline_color = { 0.55, 0.04, 0.02, 1 } }
local GLOW = { thickness = 0.75, glow_color = { 0.55, 0.04, 0.02, 1 } }
local LOG_INFO_FIRST = 5                 -- later shows log at debug

M._label = nil          -- the GGShaderLabel, while its HUD lives
M._hud = nil            -- the hud_counters it hangs on
M._remaining = 0        -- seconds left; 0 = not showing
M._gold_label = nil     -- the game's lbl_gold while it is tinted
M._gold_color = nil     -- its own colors.text, put back after
M._shown = 0
M._attached = false
M._signals = false

local function get_game_gui()
  return package.loaded["all-desktop.game_gui"] or package.loaded["game_gui"]
end

-- Puts the gold counter's own colour back.
local function restore_gold()
  local lbl = M._gold_label
  if lbl and lbl.colors and M._gold_color then
    lbl.colors.text = M._gold_color
  end
  M._gold_label, M._gold_color = nil, nil
end

local function tint_gold(hud)
  local lbl = hud.lbl_gold
  if not lbl or not lbl.colors or M._gold_label == lbl then return end
  restore_gold()
  M._gold_label, M._gold_color = lbl, lbl.colors.text
  lbl.colors.text = { unpack(GOLD_FLASH_COLOR) }
end

local function hide_now()
  M._remaining = 0
  if M._label then
    M._label.hidden = true
    M._label.alpha = 1
  end
  restore_gold()
end

-- Runs from the label's update (the game's window:update), once per frame.
local function step(lbl, dt)
  if M._remaining <= 0 or lbl ~= M._label then return end
  if type(dt) ~= "number" or dt ~= dt or dt < 0 then return end
  M._remaining = math.max(0, M._remaining - dt)
  local elapsed = M.SHOW_S - M._remaining
  local s = 1
  if elapsed < M.POP_S then
    s = M.POP_SCALE - (M.POP_SCALE - 1) * (elapsed / M.POP_S)
  end
  lbl.scale.x, lbl.scale.y = s, s
  lbl.alpha = math.min(1, M._remaining / M.FADE_S)
  if M._remaining <= 0 then hide_now() end
end

local function build_label(hud)
  local GGShaderLabel = rawget(_G, "GGShaderLabel")
  local V = package.loaded["klua.vector"]
  if not GGShaderLabel or not V then return nil end
  local lbl = GGShaderLabel:new(V.v(LABEL_W, LABEL_H))
  lbl.id = "mp_gold_notice"
  lbl.text = M.TEXT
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
  lbl.anchor = V.v(LABEL_W / 2, LABEL_H / 2)
  lbl.pos = V.v(LABEL_X, LABEL_Y)
  lbl.propagate_on_click = true      -- clicks go through to the map
  lbl.propagate_on_down = true
  lbl.propagate_on_up = true
  lbl.hidden = true
  local class_update = lbl.update
  lbl.update = function(self, dt)
    class_update(self, dt)
    step(self, dt)
  end
  hud:add_child(lbl)
  return lbl
end

-- The label on the current level's HUD, built once per HUD.
local function ensure_label()
  local gg = get_game_gui()
  local hud = gg and gg.game and gg.hud_counters
  if not hud or type(hud.add_child) ~= "function" then return nil end
  if M._label and M._hud == hud and M._label.parent == hud then return M._label end
  M._label, M._hud = nil, nil
  M._remaining = 0
  M._gold_label, M._gold_color = nil, nil   -- the old HUD is gone with its label
  local lbl = build_label(hud)
  if lbl then M._label, M._hud = lbl, hud end
  return lbl
end

local function field(info, k)
  local val = type(info) == "table" and rawget(info, k) or nil
  local t = type(val)
  return (t == "number" or t == "string") and tostring(val) or "?"
end

-- Hides it at once (victory, defeat, or a caller's level reset).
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

-- Shows the notice for SHOW_S; a second call restarts it (never stacks).
-- Returns true when shown. Never throws.
function M.show(info)
  local ok, res = pcall(function()
    listen_level_end()
    local lbl = ensure_label()
    if not lbl then return false end
    M._remaining = M.SHOW_S
    lbl.hidden = false
    lbl.alpha = 1
    lbl.scale.x, lbl.scale.y = M.POP_SCALE, M.POP_SCALE
    tint_gold(M._hud)
    return true
  end)
  if not ok then
    log.error("[GOLD_NOTICE_UI] show failed: %s", tostring(res))
    return false
  end
  M._shown = M._shown + 1
  local out = M._shown <= LOG_INFO_FIRST and log.info or log.debug
  out("[GOLD_NOTICE_UI] %s %s: costs %s, gold %s (#%d)", res and "shown" or "no HUD",
    field(info, "cmd"), field(info, "cost"), field(info, "gold"), M._shown)
  return res == true
end

function M.is_showing()
  local lbl = M._label
  return M._remaining > 0 and lbl ~= nil and lbl.parent ~= nil and not lbl.hidden
end

-- Registers show with lockstep's refusal listener, if lockstep has one.
-- Safe to call more than once and before or after TASK-088's code exists.
function M.attach(lockstep)
  local ok, err = pcall(function()
    listen_level_end()
    if M._attached then return end
    lockstep = lockstep or package.loaded["mod.net.lockstep"]
    local set = type(lockstep) == "table" and lockstep.set_spend_refused_listener
    if type(set) ~= "function" then
      log.debug("[GOLD_NOTICE_UI] lockstep has no set_spend_refused_listener")
      return
    end
    M._attached = set(M.show) ~= false
    log.info("[GOLD_NOTICE_UI] listener %s", M._attached and "registered" or "refused")
  end)
  if not ok then log.error("[GOLD_NOTICE_UI] attach failed: %s", tostring(err)) end
  return M._attached
end

return M
