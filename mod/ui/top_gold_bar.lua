-- ui/top_gold_bar.lua: the split-gold top bar for 2 to 6 players (TASK-713)
--
-- Spec: the split-gold top bar design spec, sections 1 and 3.
-- The game's own top_left plate (HudCountersView, all-desktop/game_gui.lua:
-- 3569) grows to the right inside its gold well: it is drawn as three quads
-- of its own frame, the left part [0, col), the column col stretched by dx,
-- and the rest moved by dx (col 193 of the fullhd canvas, 158 of the ipad
-- one; every well column equals its neighbour). The plate children right of
-- col (lbl_wave, the endless score) move by dx too; lbl_gold is hidden.
-- One slot per player: a colour tab, the gold in the hud font, and line 2
-- with YOU / P# in the player colour and the ms (HOST for P1).
--
-- Everything is a KUI child of game_gui.hud_counters, so the game's KWindow
-- draws it, it slides with the HUD, and game_gui:destroy() takes it away.
-- The plate's _draw_self runs inside KView:draw's own push/pop; ours has no
-- push/pop and pcalls its drawing, so a failure can't leak a push.
--
-- Wiring (SE / NE, not designer files): install{players, gold, local_pid,
-- ping} once, update() every frame in a level, set_sender(fn(to, amount)),
-- on_donate(from, to, amount) when the host confirms a gift, on_refused(from,
-- to), destroy(). Until install() gets a players list of 2 or more, the
-- game's HUD is untouched. ping_display.lua hides its level pills while
-- is_active() is true.

local M = {}

local log = require("mod.logger").get("GOLD_BAR")
local donate = require("mod.ui.gold_donate")

-- Fullhd plate px (the top_left canvas is 524x108 in all three games).
M.PLATE_W = 524
M.SLOT_W = 82                      -- max(w("99999"), w("YOU HOST")) + 14
M.SLOTS_X = 190                    -- the first slot's left edge in the well
M.WELL_FREE = 265 - 190            -- what the well already holds (75)
M.MAX_SLOTS = 6
M.SPLIT_COL = 193
-- The split column per canvas width: fullhd, KRF endless, ipad, endless ipad.
local SPLIT_COLS = { [524] = 193, [558] = 193, [373] = 158, [397] = 158 }

local WELL_Y, WELL_H = 52, 40
local TAB_INSET, TAB_H = 4, 3
local TEXT_X = 7
local LINE1_CY, LINE1_H = 66, 22
local LINE2_CY, LINE2_H = 84, 16
-- Line 2 is two columns that never overlap (W31A-01, QA w30a-03: the 711p
-- client read "YOU34MS"): the badge in [TEXT_X, +BADGE_W), a LINE2_GAP
-- gap (about 0.5 em at size 9), then the ms right-aligned in the rest. Both
-- are fit_lines = 1, so a long text ("199ms", ">999ms", size 10.5) shrinks
-- inside its column. BADGE_W holds "YOU" at size 9 (18.3 GUI = 25.7 px).
M.BADGE_W, M.LINE2_GAP = 26, 7
local BADGE_W, LINE2_GAP = M.BADGE_W, M.LINE2_GAP
local GROOVE_Y, GROOVE_H, GROOVE_W = 58, 30, 2
local FONT = "hud"
local LINE1_SIZE = 12              -- lbl_gold's own size
local LINE2_SIZE, LINE2_SIZE_SMALL = 9, 10.5
local SMALL_WINDOW_H = 900         -- below this line 2 grows (spec section 1)
local FLOAT_Y, FLOAT_DRIFT = 100, 24
local FLOAT_SCALE, FLOAT_TIME = 0.8, 1.5
local MAX_SHOWN_MS = 999
local COINS_SOUND = "GUICoins"     -- the early-wave reward's sound, game_gui.lua:1540

local OWN_GOLD = { 255, 255, 255, 255 }
local TEAM_GOLD = { 230, 224, 212, 255 }
local CREAM = TEAM_GOLD
local HOVER_COLOR = { 255, 236, 190, 33 }
local GROOVE_COLOR = { 18, 14, 11, 255 }
M.MINUS_TINT = { 255, 120, 72, 255 }
-- P1 blue, P2 orange, P3 magenta, P4 teal, P5 violet, P6 sand (6.2 to 8.8:1).
M.PLAYER_COLORS = {
  { 110, 160, 255, 255 }, { 255, 154, 92, 255 }, { 224, 123, 224, 255 },
  { 79, 210, 200, 255 }, { 180, 140, 255, 255 }, { 216, 184, 120, 255 },
}

M._opts = nil          -- providers from install()
M._send = nil          -- fn(to, amount) from set_sender()
M._bar = nil           -- the built bar on the current hud_counters
M._floats = {}         -- {view, t0, y0}
M._last_err = nil

function M._now()
  local lt = love and love.timer
  return lt and type(lt.getTime) == "function" and lt.getTime() or 0
end

-- Added plate width in fullhd px for n players.
function M.dx_for(n)
  n = math.max(0, math.min(M.MAX_SLOTS, n or 0))
  return math.max(0, n * M.SLOT_W - M.WELL_FREE)
end

function M.ping_text(ms)
  if ms > MAX_SHOWN_MS then return ">" .. MAX_SHOWN_MS .. "ms" end
  return string.format("%dms", ms)
end

function M.player_color(pid)
  local c = M.PLAYER_COLORS[((pid - 1) % #M.PLAYER_COLORS) + 1]
  return { c[1], c[2], c[3], c[4] }
end

local function get_game_gui()
  return package.loaded["all-desktop.game_gui"] or package.loaded["game_gui"]
end

local function whole(n)
  if type(n) ~= "number" or n ~= n or n == math.huge or n == -math.huge then return nil end
  return math.floor(n)
end

local function to_ms(val)
  if type(val) ~= "number" or val ~= val or val < 0 or val == math.huge then return nil end
  return math.floor(val + 0.5)
end

local function call(fn, ...)
  if type(fn) ~= "function" then return nil end
  local ok, res = pcall(fn, ...)
  if ok then return res end
  return nil
end

local function default_local_pid()
  local tr = package.loaded["mod.net.transport"]
  if type(tr) ~= "table" or type(tr.get_player_id) ~= "function" then return nil end
  local pid = call(tr.get_player_id)
  return type(pid) == "number" and pid or nil
end

local function default_ping(pid)
  local ok, ss = pcall(require, "mod.shared_state")
  local t = ok and type(ss) == "table" and rawget(ss, "ping_ms") or nil
  return type(t) == "table" and t[pid] or nil
end

local function ms_color(ms)
  local ok, pd = pcall(require, "mod.ui.ping_display")
  if ok and type(pd) == "table" and type(pd.ms_color) == "function" then return pd.ms_color(ms) end
  return { CREAM[1], CREAM[2], CREAM[3], CREAM[4] }
end

-- Sorted, unique whole pids of 1 or more, at most MAX_SLOTS.
local function player_list()
  local raw = M._opts and call(M._opts.players)
  local out, seen = {}, {}
  if type(raw) ~= "table" then return out end
  for _, pid in ipairs(raw) do
    if type(pid) == "number" and pid >= 1 and pid % 1 == 0 and not seen[pid] then
      seen[pid] = true
      out[#out + 1] = pid
    end
  end
  table.sort(out)
  for i = #out, M.MAX_SLOTS + 1, -1 do out[i] = nil end
  return out
end

local function local_pid()
  local fn = M._opts and M._opts.local_pid or default_local_pid
  local pid = call(fn)
  return type(pid) == "number" and pid or nil
end

local function gold_of(pid)
  return whole(M._opts and call(M._opts.gold, pid))
end

local function ping_of(pid)
  return to_ms(call(M._opts and M._opts.ping or default_ping, pid))
end

local function pass_clicks(view)
  view.propagate_on_click = true
  view.propagate_on_down = true
  view.propagate_on_up = true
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

-- The three quads of the plate frame for this bar (cached per frame data).
local function plate_quads(bar, ss, G)
  if bar.q_ss == ss then return bar.quads end
  bar.q_ss, bar.quads = ss, nil
  local fq, as, tr = ss.f_quad, ss.a_size, ss.trim
  if not (fq and as and tr) then return nil end
  local off = bar.col - tr[1]
  if off <= 0 or off >= fq[3] then return nil end
  bar.quads = {
    left = G.newQuad(fq[1], fq[2], off, fq[4], as[1], as[2]),
    mid = G.newQuad(fq[1] + off, fq[2], 1, fq[4], as[1], as[2]),
    right = G.newQuad(fq[1] + off, fq[2], fq[3] - off, fq[4], as[1], as[2]),
  }
  return bar.quads
end

local function draw_wide(self, bar, q, G)
  local ss = self.image_ss
  local rs = (ss.ref_scale or 1) * (self.image_scale or 1)
  local top = ss.trim[2] * rs
  G.draw(self.image, q.left, ss.trim[1] * rs, top, 0, rs, rs)
  G.draw(self.image, q.mid, bar.col * rs, top, 0, rs * bar.dx_c, rs)
  G.draw(self.image, q.right, (bar.col + bar.dx_c) * rs, top, 0, rs, rs)
end

-- hud_counters' _draw_self while the bar is up. Called inside KView:draw's
-- push/pop; the drawing is pcalled so an error can never skip that pop.
local function plate_draw(self)
  local bar = M._bar
  local G = love and love.graphics
  local q = nil
  if bar and bar.hud == self and not bar.draw_broken and bar.dx_c > 0 and G
      and self.image_ss and self.image then
    local ok, res = pcall(plate_quads, bar, self.image_ss, G)
    q = ok and res or nil
  end
  if q then
    local ok, err = pcall(draw_wide, self, bar, q, G)
    if ok then return end
    bar.draw_broken = true
    log.error("[GOLD_BAR] plate draw failed: %s", tostring(err))
  end
  local orig = self._mp_tgb_orig_draw
  if type(orig) == "function" then return orig(self) end
end

local function new_label(parent, x, y, w, h, size, align, color)
  local V = require("klua.vector")
  local lbl = rawget(_G, "GGLabel"):new(V.v(w, h))
  lbl.pos = V.v(x, y)
  lbl.font_name = FONT
  lbl.font_size = size
  lbl.colors.text = { color[1], color[2], color[3], color[4] }
  lbl.text_align = align
  lbl.vertical_align = "middle"
  lbl.fit_lines = 1
  lbl.text = ""
  pass_clicks(lbl)
  parent:add_child(lbl)
  return lbl
end

local function new_rect(parent, x, y, w, h, color)
  local V = require("klua.vector")
  local r = rawget(_G, "KView"):new(V.v(w, h))
  r.pos = V.v(x, y)
  r.colors.background = { color[1], color[2], color[3], color[4] }
  pass_clicks(r)
  parent:add_child(r)
  return r
end

-- Forward-declared: the slot's click opens the popover (defined below it).
local open_donate

local function build_slot(bar, i, pid, me)
  local V = require("klua.vector")
  local u, n = bar.u, #bar.pids
  local w, h = M.SLOT_W * u, WELL_H * u
  local x0 = (M.SLOTS_X + (i - 1) * M.SLOT_W) * u
  local slot = rawget(_G, "KView"):new(V.v(w, h))
  slot.id = "mp_gold_slot_" .. pid
  slot.pos = V.v(x0, WELL_Y * u)
  slot._mp_tgb = true
  pass_clicks(slot)
  local color = M.player_color(pid)
  new_rect(slot, TAB_INSET * u, 0, w - 2 * TAB_INSET * u, TAB_H * u, color)
  local mine = pid == me
  local gold_lbl = new_label(slot, TEXT_X * u, (LINE1_CY - WELL_Y) * u - LINE1_H * u / 2,
    w - 2 * TEXT_X * u, LINE1_H * u, LINE1_SIZE, "left", mine and OWN_GOLD or TEAM_GOLD)
  local size2 = bar.small and LINE2_SIZE_SMALL or LINE2_SIZE
  local y2 = (LINE2_CY - WELL_Y) * u - LINE2_H * u / 2
  local badge = new_label(slot, TEXT_X * u, y2, BADGE_W * u, LINE2_H * u, size2, "left", color)
  badge.text = mine and "YOU" or ("P" .. pid)
  local ms_x = (TEXT_X + BADGE_W + LINE2_GAP) * u
  local ms_lbl = new_label(slot, ms_x, y2, w - TEXT_X * u - ms_x, LINE2_H * u, size2,
    "right", CREAM)
  if pid == 1 then ms_lbl.text = "HOST" end
  if i < n then
    new_rect(slot, w - GROOVE_W * u / 2, (GROOVE_Y - WELL_Y) * u, GROOVE_W * u,
      GROOVE_H * u, GROOVE_COLOR)
  end
  local rec = { pid = pid, view = slot, gold_lbl = gold_lbl, badge = badge, ms_lbl = ms_lbl,
    x = x0, y = WELL_Y * u, w = w, h = h, cx = x0 + w / 2 }
  if not mine then
    slot.on_enter = function()
      slot.colors.background = { HOVER_COLOR[1], HOVER_COLOR[2], HOVER_COLOR[3], HOVER_COLOR[4] }
    end
    slot.on_exit = function() slot.colors.background = nil end
    slot.on_click = function()
      local ok, err = pcall(open_donate, pid)
      if not ok then log.error("[GOLD_BAR] open failed: %s", tostring(err)) end
    end
    slot.propagate_on_click = false
  end
  bar.hud:add_child(slot)
  return rec
end

local function slot_of(bar, pid)
  for _, s in ipairs(bar and bar.slots or {}) do
    if s.pid == pid then return s end
  end
  return nil
end

local function teardown()
  local bar = M._bar
  M._bar = nil
  donate.close("bar down")
  for i = #M._floats, 1, -1 do detach(M._floats[i].view) end
  M._floats = {}
  if not bar then return end
  for _, s in ipairs(bar.slots) do detach(s.view) end
  for _, m in ipairs(bar.moved) do
    if type(m.view.pos) == "table" and m.view.pos.x == m.x + bar.shift then m.view.pos.x = m.x end
  end
  local hud = bar.hud
  if bar.lbl_gold then bar.lbl_gold.hidden = bar.gold_was_hidden end
  if rawget(hud, "hit_rect") == bar.hit_rect then hud.hit_rect = bar.prev_hit_rect end
  if rawget(hud, "_draw_self") == plate_draw then
    hud._draw_self = hud._mp_tgb_prev_draw
    hud._mp_tgb_prev_draw, hud._mp_tgb_orig_draw = nil, nil
  end
end

local function window_small()
  local lg = love and love.graphics
  local h = lg and type(lg.getHeight) == "function" and call(lg.getHeight) or nil
  return type(h) == "number" and h < SMALL_WINDOW_H
end

local function build(hud, pids, me, small, sig)
  local ss = hud.image_ss
  if type(ss) ~= "table" or type(ss.size) ~= "table" or type(ss.size[1]) ~= "number" then
    return nil
  end
  local rs = (ss.ref_scale or 1) * (hud.image_scale or 1)
  local canvas_w = ss.size[1]
  local c = canvas_w / M.PLATE_W            -- canvas px per fullhd px
  local u = canvas_w * rs / M.PLATE_W       -- hud units per fullhd px
  local col = SPLIT_COLS[canvas_w] or math.floor(M.SPLIT_COL * c + 0.5)
  local dx = M.dx_for(#pids)
  local bar = { hud = hud, pids = pids, me = me, small = small, sig = sig, u = u, dx = dx,
    dx_c = dx * c, col = col, shift = dx * u, split_x = col * rs,
    plate_h = (ss.size[2] or 0) * rs, slots = {}, moved = {} }
  M._bar = bar
  if rawget(hud, "_draw_self") ~= plate_draw then
    hud._mp_tgb_prev_draw = rawget(hud, "_draw_self")
    hud._mp_tgb_orig_draw = hud._draw_self
    hud._draw_self = plate_draw
  end
  -- The plate blocks clicks (KView propagate_on_click false); KUI hits it by
  -- its size, so the drawn widening gets a hit_rect too, or a click there
  -- (an own slot, the moved wave box) would fall through to the map.
  local size = hud.size
  if type(size) == "table" and type(size.x) == "number" and type(size.y) == "number" then
    local V = require("klua.vector")
    bar.prev_hit_rect = rawget(hud, "hit_rect")
    bar.hit_rect = { pos = V.v(0, 0), size = V.v(size.x + bar.shift, size.y) }
    hud.hit_rect = bar.hit_rect
  end
  local lbl = hud.lbl_gold
  if type(lbl) == "table" then
    bar.lbl_gold, bar.gold_was_hidden = lbl, lbl.hidden
    lbl.hidden = true
  end
  for _, ch in ipairs(hud.children or {}) do
    local p = type(ch) == "table" and ch.pos
    if not ch._mp_tgb and ch ~= lbl and type(p) == "table" and type(p.x) == "number"
        and p.x >= bar.split_x and type(p.y) == "number" and p.y < bar.plate_h then
      bar.moved[#bar.moved + 1] = { view = ch, x = p.x }
      p.x = p.x + bar.shift
    end
  end
  for i, pid in ipairs(pids) do bar.slots[i] = build_slot(bar, i, pid, me) end
  log.debug("[GOLD_BAR] built %d slots, dx %d", #pids, dx)
  return bar
end

local function refresh_slots(bar)
  for _, s in ipairs(bar.slots) do
    local g = gold_of(s.pid)
    if g ~= s.gold then
      s.gold = g
      s.gold_lbl.text = g and string.format("%d", g) or ""
    end
    if s.pid ~= 1 then
      local ms = ping_of(s.pid)
      if ms ~= s.ms then
        s.ms = ms
        s.ms_lbl.text = ms and M.ping_text(ms) or ""
        if ms then s.ms_lbl.colors.text = ms_color(ms) end
      end
    end
  end
end

local function send_gift(to, amount)
  if type(M._send) ~= "function" then
    log.error("[GOLD_BAR] no sender for a gift to P%s", tostring(to))
    return false
  end
  local ok, res = pcall(M._send, to, amount)
  if not ok then
    log.error("[GOLD_BAR] sender failed: %s", tostring(res))
    return false
  end
  return res ~= false
end

open_donate = function(pid)
  local bar = M._bar
  local slot = slot_of(bar, pid)
  if not slot or pid == bar.me then return false end
  if donate.is_open() and donate.target() == pid then
    donate.close("same slot")
    return false
  end
  local gg = get_game_gui()
  bar.open_sel = gg and gg.selected_entity
  return donate.open({ parent = bar.hud, u = bar.u, cx = slot.cx, x_min = M.SLOTS_X * bar.u,
    to = pid, to_label = "P" .. pid, gold = gold_of(bar.me) or 0, send = send_gift,
    now = M._now })
end
M.open_donate = function(pid) return open_donate(pid) end

-- Mouse and keys in hud units; nil without love.mouse.
local function read_input(hud, keep)
  local lm, lk = love and love.mouse, love and love.keyboard
  if not lm or type(lm.getPosition) ~= "function" or type(hud.screen_to_view) ~= "function" then
    return nil
  end
  local x, y = lm.getPosition()
  local win = type(hud.get_window) == "function" and hud:get_window() or nil
  local o = win and win.origin
  if o then x, y = x - o.x, y - o.y end
  local lx, ly = hud:screen_to_view(x, y)
  return { x = lx, y = ly, left = lm.isDown(1) == true, right = lm.isDown(2) == true,
    esc = lk ~= nil and type(lk.isDown) == "function" and lk.isDown("escape") == true,
    keep = keep }
end

local function update_donate(bar, gg)
  if not donate.is_open() then return end
  local to = donate.target()
  local store = gg.game and gg.game.store
  local slot = slot_of(bar, to)
  if not slot then donate.close("teammate left"); return end
  if store and store.paused then donate.close("paused"); return end
  -- game_gui:hide() (victory, defeat, cinematics) slides the plate away.
  if gg.manual_gui_hide then donate.close("hud hidden"); return end
  if gg.selected_entity ~= bar.open_sel then donate.close("selection"); return end
  donate.update(gold_of(bar.me) or 0, read_input(bar.hud, slot))
end

local function step_floats(now)
  for i = #M._floats, 1, -1 do
    local f = M._floats[i]
    local p = (now - f.t0) / FLOAT_TIME
    if p >= 1 or f.view.parent == nil then
      detach(f.view)
      table.remove(M._floats, i)
    else
      local e = 1 - (1 - p) * (1 - p)      -- out-quad, the native fade
      f.view.alpha = 1 - e
      f.view.pos.y = f.y0 + FLOAT_DRIFT * f.u * e
    end
  end
end

local function update_body()
  local gg = get_game_gui()
  local hud = gg and gg.game and gg.hud_counters
  if not M._opts or type(hud) ~= "table" or type(hud.add_child) ~= "function" then
    if M._bar then teardown() end
    return
  end
  local pids = player_list()
  if #pids < 2 then
    if M._bar then teardown() end
    return
  end
  local me = local_pid()
  local small = window_small()
  local sig = table.concat(pids, ",") .. "|" .. tostring(me) .. "|" .. tostring(small)
  local bar = M._bar
  if not bar or bar.hud ~= hud or bar.sig ~= sig then
    teardown()
    bar = build(hud, pids, me, small, sig)
    if not bar then return end
  end
  refresh_slots(bar)
  update_donate(bar, gg)
  step_floats(M._now())
end

-- Providers: players() -> list of pids, gold(pid) -> number, local_pid() and
-- ping(pid) -> ms (both optional: transport and shared_state.ping_ms).
function M.install(opts)
  if type(opts) ~= "table" or type(opts.players) ~= "function"
      or type(opts.gold) ~= "function" then
    log.error("[GOLD_BAR] install needs players() and gold(pid)")
    return false
  end
  M._opts = { players = opts.players, gold = opts.gold,
    local_pid = type(opts.local_pid) == "function" and opts.local_pid or nil,
    ping = type(opts.ping) == "function" and opts.ping or nil }
  log.info("[GOLD_BAR] installed")
  return true
end

function M.set_sender(fn)
  M._send = type(fn) == "function" and fn or nil
end

-- Up on the level's live plate: after the level ends update() is no longer
-- called, so a bar on a gone hud_counters doesn't count.
function M.is_active()
  local bar = M._bar
  if not bar then return false end
  local gg = get_game_gui()
  return gg ~= nil and gg.game ~= nil and gg.hud_counters == bar.hud
end

-- Every frame in a level. Never throws; logs each new error once.
function M.update()
  local ok, err = pcall(update_body)
  if not ok and tostring(err) ~= M._last_err then
    M._last_err = tostring(err)
    log.error("[GOLD_BAR] update failed: %s", M._last_err)
  end
end

local function spawn_float(bar, pid, text, tint)
  local slot = slot_of(bar, pid)
  if not slot then return nil end
  local V = require("klua.vector")
  local box, w = donate.digits(text, FLOAT_SCALE, tint)
  box._mp_tgb = true
  box.id = "mp_gold_float"
  local y0 = FLOAT_Y * bar.u
  box.pos = V.v(slot.cx - w / 2, y0)
  box.alpha = 1
  bar.hud:add_child(box)
  M._floats[#M._floats + 1] = { view = box, t0 = M._now(), y0 = y0, u = bar.u }
  return box
end

local function play_coins()
  local S = package.loaded["sound_db"]
  if type(S) == "table" and type(S.queue) == "function" then pcall(S.queue, S, COINS_SOUND) end
end

-- The host confirmed a gift: +amount under the receiver, -amount (warm red)
-- under the giver, the coins sound for the receiver. Returns true if shown.
function M.on_donate(from, to, amount)
  local ok, res = pcall(function()
    local a = whole(amount)
    if type(from) ~= "number" or type(to) ~= "number" or from == to or not a or a < 1 then
      return false
    end
    local bar = M._bar
    if not bar then return false end
    spawn_float(bar, to, "+" .. a, nil)
    spawn_float(bar, from, "-" .. a, M.MINUS_TINT)
    if from == bar.me then donate.on_sent(to) end
    if to == bar.me then play_coins() end
    log.debug("[GOLD_BAR] gift P%d > P%d %d", from, to, a)
    return true
  end)
  if not ok then log.error("[GOLD_BAR] on_donate failed: %s", tostring(res)) end
  return ok and res == true
end

-- The host refused this player's gift: the popover closes.
function M.on_refused(from, to)
  local bar = M._bar
  if bar and from == bar.me and donate.target() == to then donate.close("refused") end
end

function M.destroy()
  teardown()
  M._opts, M._send, M._last_err = nil, nil, nil
end

return M
