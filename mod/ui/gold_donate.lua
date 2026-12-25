-- ui/gold_donate.lua: the gold-give popover under a teammate's top-bar slot (TASK-713)
--
-- Spec: the split-gold top bar design spec, section 2 (v2, the
-- owner's tweaks): two rows of chips, +25 +50 +100 and -25 -50 -100, that
-- add to or take from one pending gift. A + step past your gold gives all
-- you have left (Give-All); a - step floors at 0. The line under the chips
-- reads "Give 43 | You 43 > 0". The red X closes, the green check sends.
--
-- Real sprites only, from atlases every level loads: tooltip_bg_small and
-- tooltip_arrow (gui_common), select_bg (view_options), the WaveRewardFx
-- digits waveReward_0000..0011, error_feedback_0001 (red X) and the tower
-- menu's main_icons_0019 / 0020 (green / grey check). The gold minus is the
-- plus sign's own bar (rows 19-24 of its 24x44 canvas): the game has none.
--
-- top_gold_bar.lua owns the bar and opens this on its hud_counters; the
-- popover is a KUI child there, so the game's KWindow draws it inside
-- KView:draw's own push/pop (no present hook, no push/pop here).
-- Coordinates below are fullhd plate px; ctx.u turns them into hud units.

local M = {}

local log = require("mod.logger").get("GOLD_GIVE")

M.STEPS = { 25, 50, 100 }
M.SEND_TIMEOUT = 3                   -- seconds the check waits for the host

local PLATE_RIM_Y = 100              -- the plate's bottom rim, the arrow tip
local ARROW_H, ARROW_OVERLAP = 34, 8
local ARROW_INSET = 40               -- arrow tip this far right of the panel edge
local PANEL_W, PANEL_H = 272, 139    -- tooltip_bg_small
local TITLE_Y, TITLE_H = 8, 20
local CHIP_W, CHIP_H = 64, 30
local CHIP_X = { 12, 82, 152 }
local CHIP_ROW_Y = { 32, 66 }        -- row 1 the + steps, row 2 the - steps
local PREVIEW_Y, PREVIEW_H = 104, 24
local TEXT_PAD = 8
local BTN_CX = 242                   -- the X / check column, x 222..262
local CLOSE_CY, CHECK_CY = 47, 83
local CLOSE_SCALE, CHECK_SCALE = 0.44, 0.46
local HOVER_K, PRESS_K = 1.1, 0.95   -- the tower menu's hover, GGButton's press
local DIGIT_SCALE = 0.5
local DISABLED_ALPHA = 0.45

local PANEL_IMAGE = "tooltip_bg_small"
local ARROW_IMAGE = "tooltip_arrow"
local CHIP_IMAGE = "select_bg"
local CLOSE_IMAGE = "error_feedback_0001"
local CHECK_ON, CHECK_OFF = "main_icons_0019", "main_icons_0020"
local DIGIT_FMT = "waveReward_00%02i" -- game_gui.lua:1786
local PLUS_INDEX = 11
local GLYPH_ADVANCE = 0.7            -- km.round(0.7 * w), game_gui.lua:1794
local PLUS_CANVAS_H, BAR_ROW0, BAR_ROW1 = 44, 19, 25

local TEXT_FONT = "hud"
local TITLE_SIZE, PREVIEW_SIZE = 10.5, 10
local CREAM = { 230, 224, 212, 255 } -- 12.3:1 on the panel's dark brown

M._s = nil             -- the open popover's state, nil when closed

-- Whole gold of 0 or more from any value.
local function whole(n)
  if type(n) ~= "number" or n ~= n or n == math.huge then return 0 end
  return math.max(0, math.floor(n))
end

-- The pending gift after one chip: + clamps to all your gold, - floors at 0.
function M.step_pending(pending, step, your_gold)
  local gold = whole(your_gold)
  local p = math.min(whole(pending), gold)
  if type(step) ~= "number" or step ~= step then return p end
  if step > 0 then return math.min(p + step, gold) end
  return math.max(0, p + step)
end

-- A + chip is live while there is gold left to add; a - chip while pending.
function M.chip_enabled(step, pending, your_gold)
  if step > 0 then return whole(pending) < whole(your_gold) end
  return whole(pending) > 0
end

function M.preview_text(pending, your_gold)
  local p, g = whole(pending), whole(your_gold)
  if p <= 0 then return "Pick an amount" end
  return string.format("Give %d | You %d > %d", p, g, math.max(0, g - p))
end

local function pass_clicks(view, on)
  view.propagate_on_click = on
  view.propagate_on_down = on
  view.propagate_on_up = on
end

local function now_of(s)
  if s and type(s.now) == "function" then
    local ok, t = pcall(s.now)
    if ok and type(t) == "number" then return t end
  end
  local lt = love and love.timer
  return lt and type(lt.getTime) == "function" and lt.getTime() or 0
end

local function detach(view)
  local p = view and view.parent
  if not p then return end
  if type(view.remove_from_parent) == "function" then
    pcall(view.remove_from_parent, view)
  elseif type(p.children) == "table" then
    for i = #p.children, 1, -1 do
      if p.children[i] == view then table.remove(p.children, i) end
    end
  end
  view.parent = nil
end

-- The minus: rows BAR_ROW0..BAR_ROW1 of the plus's canvas, as a quad of the
-- plus frame (cached on the view).
local function bar_quad(self, ss, G)
  if self._mp_bar_quad then return self._mp_bar_quad end
  local ch, t2, fq, as = ss.size[2], ss.trim[2], ss.f_quad, ss.a_size
  local y0 = math.max(math.floor(BAR_ROW0 * ch / PLUS_CANVAS_H), t2)
  local y1 = math.min(math.ceil(BAR_ROW1 * ch / PLUS_CANVAS_H), t2 + fq[4])
  if y1 <= y0 then return nil end
  self._mp_bar_quad = G.newQuad(fq[1], fq[2] + (y0 - t2), fq[3], y1 - y0, as[1], as[2])
  self._mp_bar_y = y0
  return self._mp_bar_quad
end

-- _draw_self of a minus glyph: the bar only, tinted like KView:_draw_self.
local function minus_draw(self)
  local G = love and love.graphics
  local ss, img = self.image_ss, self.image
  if not (G and ss and img and ss.f_quad and ss.a_size and ss.trim and ss.size) then return end
  local q = bar_quad(self, ss, G)
  if not q then return end
  local pr, pg, pb, pa = G.getColor()
  local tint = self.colors and self.colors.tint
  if tint then G.setColor(tint[1], tint[2], tint[3], tint[4] * pa / 255) end
  local rs = (ss.ref_scale or 1) * (self.image_scale or 1)
  G.draw(img, q, ss.trim[1] * rs, self._mp_bar_y * rs, 0, rs, rs)
  G.setColor(pr, pg, pb, pa)
end

-- "+50" / "-50" in the WaveRewardFx glyphs, the native advance; returns the
-- box (scaled) and its scaled width and height. tint: {r,g,b,a} or nil.
function M.digits(text, scale, tint)
  local V = require("klua.vector")
  local KView, KImageView = rawget(_G, "KView"), rawget(_G, "KImageView")
  local box = KView:new(V.v(0, 0))
  pass_clicks(box, true)
  local x, h = 0, 0
  for i = 1, #text do
    local c = text:sub(i, i)
    local index = (c == "+" or c == "-") and PLUS_INDEX or tonumber(c)
    if index then
      local g = KImageView:new(string.format(DIGIT_FMT, index))
      if c == "-" then
        g._draw_self = minus_draw
        g.is_minus = true
      end
      g.pos = V.v(x, 0)
      if tint then g.colors.tint = { tint[1], tint[2], tint[3], tint[4] or 255 } end
      pass_clicks(g, true)
      box:add_child(g)
      x = x + math.floor(GLYPH_ADVANCE * g.size.x + 0.5)
      h = math.max(h, g.size.y)
    end
  end
  box.size = V.v(x, h)
  box.scale = V.v(scale, scale)
  return box, x * scale, h * scale
end

local function new_label(parent, x, y, w, h, size, align)
  local V = require("klua.vector")
  local lbl = rawget(_G, "GGLabel"):new(V.v(w, h))
  lbl.pos = V.v(x, y)
  lbl.font_name = TEXT_FONT
  lbl.font_size = size
  lbl.colors.text = { CREAM[1], CREAM[2], CREAM[3], CREAM[4] }
  lbl.text_align = align
  lbl.vertical_align = "middle"
  lbl.fit_lines = 1
  lbl.text = ""
  pass_clicks(lbl, true)
  parent:add_child(lbl)
  return lbl
end

-- Hover 1.1, press 0.95 around the view's centre (its anchor). live(): may
-- it react now.
local function add_feel(view, base, live, on_click)
  local V = require("klua.vector")
  local function set(k) view.scale = V.v(base * k, base * k) end
  view.on_enter = function() if live() then set(HOVER_K) end end
  view.on_exit = function() set(1) end
  view.on_down = function() if live() then set(PRESS_K) end end
  view.on_up = function() if live() then set(HOVER_K) end end
  view.on_click = function()
    local ok, err = pcall(on_click)
    if not ok then log.error("[GOLD_GIVE] click failed: %s", tostring(err)) end
  end
  pass_clicks(view, false)
end

local function centred_image(parent, name, cx, cy, scale)
  local V = require("klua.vector")
  local img = rawget(_G, "KImageView"):new(name)
  img.anchor = V.v(img.size.x / 2, img.size.y / 2)
  img.pos = V.v(cx, cy)
  img.scale = V.v(scale, scale)
  parent:add_child(img)
  return img
end

local function refresh(s)
  for _, c in ipairs(s.chips) do
    local on = M.chip_enabled(c.step, s.pending, s.gold)
    c.view.alpha = on and 1 or DISABLED_ALPHA
    if not on then c.view.scale.x, c.view.scale.y = 1, 1 end
  end
  local want = (s.pending > 0 or s.sending_at) and CHECK_ON or CHECK_OFF
  if s.check.image_name ~= want and type(s.check.set_image) == "function" then
    s.check:set_image(want)
  end
  s.preview.text = M.preview_text(s.pending, s.gold)
end

function M.is_open() return M._s ~= nil end
function M.target() return M._s and M._s.to or nil end
function M.pending() return M._s and M._s.pending or nil end
function M.is_sending() return M._s ~= nil and M._s.sending_at ~= nil end

function M.close(reason)
  local s = M._s
  if not s then return end
  M._s = nil
  detach(s.view)
  log.debug("[GOLD_GIVE] closed (%s)", tostring(reason))
end

function M.click_step(step)
  local s = M._s
  if not s or s.sending_at or not M.chip_enabled(step, s.pending, s.gold) then return false end
  s.pending = M.step_pending(s.pending, step, s.gold)
  refresh(s)
  return true
end

-- Sends the pending gift once; the popover waits for the host's answer.
function M.click_check()
  local s = M._s
  if not s or s.sending_at or s.pending <= 0 then return false end
  local amount = math.min(s.pending, s.gold)
  local ok, res = pcall(s.send, s.to, amount)
  if not ok or res == false then
    log.error("[GOLD_GIVE] send to P%s failed: %s", tostring(s.to), tostring(res))
    M.close("send failed")
    return false
  end
  s.sending_at = now_of(s)
  refresh(s)
  return true
end

function M.click_close()
  M.close("red X")
  return true
end

-- The host confirmed a gift to `to` from this player.
function M.on_sent(to)
  local s = M._s
  if s and s.sending_at and s.to == to then M.close("sent") end
end

local function build_chip(s, pop, u, row, i)
  local V = require("klua.vector")
  local KView, KImageView = rawget(_G, "KView"), rawget(_G, "KImageView")
  local step = row == 1 and M.STEPS[i] or -M.STEPS[i]
  local w, h = CHIP_W * u, CHIP_H * u
  local chip = KView:new(V.v(w, h))
  chip.anchor = V.v(w / 2, h / 2)
  chip.pos = V.v((CHIP_X[i] + CHIP_W / 2) * u, (CHIP_ROW_Y[row] + CHIP_H / 2) * u)
  chip.id = "mp_give_chip_" .. (row == 1 and "plus_" or "minus_") .. M.STEPS[i]
  local bg = KImageView:new(CHIP_IMAGE)
  bg.scale = V.v(w / bg.size.x, h / bg.size.y)
  pass_clicks(bg, true)
  chip:add_child(bg)
  local text = (step > 0 and "+" or "-") .. M.STEPS[i]
  local digits, dw, dh = M.digits(text, DIGIT_SCALE, nil)
  digits.pos = V.v((w - dw) / 2, (h - dh) / 2)
  chip:add_child(digits)
  add_feel(chip, 1, function()
    return M._s == s and not s.sending_at and M.chip_enabled(step, s.pending, s.gold)
  end, function() M.click_step(step) end)
  pop:add_child(chip)
  s.chips[#s.chips + 1] = { step = step, view = chip, digits = digits }
end

local function build_view(s, ctx)
  local V = require("klua.vector")
  local KView, KImageView = rawget(_G, "KView"), rawget(_G, "KImageView")
  local u = s.u
  local px = math.max(ctx.x_min or 0, ctx.cx - ARROW_INSET * u)
  local py = (PLATE_RIM_Y + ARROW_H - ARROW_OVERLAP) * u
  s.x, s.y, s.w, s.h = px, py, PANEL_W * u, PANEL_H * u
  local pop = KView:new(V.v(s.w, s.h))
  pop.id = "mp_give_popover"
  pop.pos = V.v(px, py)
  pop._mp_tgb = true
  pass_clicks(pop, true)
  local panel = KImageView:new(PANEL_IMAGE)
  panel.scale = V.v(s.w / panel.size.x, s.h / panel.size.y)
  pass_clicks(panel, false)          -- a click on the panel never reaches the map
  pop:add_child(panel)
  local arrow = KImageView:new(ARROW_IMAGE)
  arrow.pos = V.v(ctx.cx - px, (PLATE_RIM_Y * u) - py)
  pass_clicks(arrow, false)
  pop:add_child(arrow)
  local title = new_label(pop, TEXT_PAD * u, TITLE_Y * u, s.w - 2 * TEXT_PAD * u,
    TITLE_H * u, TITLE_SIZE, "center")
  title.text = "GIVE GOLD TO " .. tostring(ctx.to_label or ("P" .. tostring(s.to)))
  s.title = title
  for row = 1, 2 do
    for i = 1, #M.STEPS do build_chip(s, pop, u, row, i) end
  end
  s.close_btn = centred_image(pop, CLOSE_IMAGE, BTN_CX * u, CLOSE_CY * u, CLOSE_SCALE)
  add_feel(s.close_btn, CLOSE_SCALE, function() return M._s == s end, M.click_close)
  s.check = centred_image(pop, CHECK_OFF, BTN_CX * u, CHECK_CY * u, CHECK_SCALE)
  add_feel(s.check, CHECK_SCALE, function()
    return M._s == s and not s.sending_at and s.pending > 0
  end, M.click_check)
  s.preview = new_label(pop, TEXT_PAD * u, PREVIEW_Y * u, s.w - 2 * TEXT_PAD * u,
    PREVIEW_H * u, PREVIEW_SIZE, "center")
  ctx.parent:add_child(pop)
  s.view = pop
end

-- ctx: parent (hud_counters), u (hud units per fullhd px), cx (slot centre,
-- parent units), x_min, to (pid), to_label, gold (your gold now),
-- send(to, amount) -> false on failure, now() -> seconds (optional).
function M.open(ctx)
  M.close("reopen")
  if type(ctx) ~= "table" or type(ctx.parent) ~= "table" or type(ctx.send) ~= "function"
      or type(ctx.u) ~= "number" or type(ctx.cx) ~= "number" or ctx.to == nil then
    return false
  end
  local s = { to = ctx.to, u = ctx.u, pending = 0, gold = whole(ctx.gold), chips = {},
    send = ctx.send, now = ctx.now, primed = false }
  local ok, err = pcall(build_view, s, ctx)
  if not ok then
    log.error("[GOLD_GIVE] popover failed: %s", tostring(err))
    detach(s.view)
    return false
  end
  M._s = s
  refresh(s)
  return true
end

-- In the popover or its arrow (parent units).
function M.inside(x, y)
  local s = M._s
  if not s or type(x) ~= "number" or type(y) ~= "number" then return false end
  return x >= s.x and x <= s.x + s.w and y >= PLATE_RIM_Y * s.u and y <= s.y + s.h
end

local function in_rect(r, x, y)
  return type(r) == "table" and type(x) == "number" and type(y) == "number"
    and x >= r.x and x <= r.x + r.w and y >= r.y and y <= r.y + r.h
end

-- Every frame while open. gold: your gold now. input: {x, y (parent units),
-- left, right, esc (held), keep = rect that doesn't count as away}. A new
-- press of Esc, the right button, or the left button away from the popover
-- and keep closes it; the first frame only records what is held.
function M.update(gold, input)
  local s = M._s
  if not s then return end
  local g = whole(gold)
  local dirty = false
  if g ~= s.gold then
    s.gold = g
    if s.pending > g then s.pending = g end
    dirty = true
  end
  if s.sending_at and now_of(s) - s.sending_at >= M.SEND_TIMEOUT then
    M.close("no answer")
    return
  end
  if type(input) == "table" then
    local l, r, e = input.left == true, input.right == true, input.esc == true
    if s.primed then
      if e and not s.last_esc then M.close("esc"); return end
      if r and not s.last_right then M.close("right click"); return end
      if l and not s.last_left and not M.inside(input.x, input.y)
          and not in_rect(input.keep, input.x, input.y) then
        M.close("click away")
        return
      end
    end
    s.primed, s.last_left, s.last_right, s.last_esc = true, l, r, e
  end
  if dirty then refresh(s) end
end

return M
