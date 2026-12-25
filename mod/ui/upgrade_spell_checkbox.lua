-- ui/upgrade_spell_checkbox.lua: the power 1 pick inside the Upgrade Tree
-- (TASK-705). On KR1's and Frontiers' tree with Origins' thunder column
-- (coop/upgrades_view.lua, TASK-429b), a round checkbox sits under each of
-- the two spells' emblems: Rain of Fire's and Thunderbolt's. Exactly one is
-- checked, the player's power 1 (mod/coop/thunder.lua pick/set_pick, the
-- same store as the lobby pick in ui/thunder_pick.lua).
--
-- Look, from the tree's own state art (no checkbox frame is loaded on any
-- map screen): checked = the bought ring (Upgrades_Icons_Bought, gold) with
-- the level select's gold star inside; unchecked = the same ring dimmed with
-- the game's disabled tint, empty; hover on the unchecked one = the hover
-- ring (Upgrades_Icons_over, green) with the grey star; pressed = 0.9 scale.
-- Hover shows the tree's own tip panel with the spell's name and what a
-- click does.
--
-- Shown only while both spells exist on this board (the thunder column is
-- built). Origins (its own Thunderbolt, no Rain of Fire), a solo slot, or a
-- player who has not earned thunder: nothing is added. A missing frame or
-- class, or a board whose Undo/Done or upgrade icons would touch a box:
-- nothing is added, one log line per new reason.
--
-- Driven every frame by thunder_pick.update_button (lobby.update).
-- One pick for the whole lobby (owner, 2026-12-22 17:51): solo and the host
-- click as above, and set_pick sends the host's pick to the lobby
-- (mod/coop/thunder.lua). A joined client's boxes show the host's pick
-- (thunder.lobby_pick when the module has it, else thunder.pick) and are
-- read only: no hover ring, no press, a click changes nothing, and the tip
-- says the host picks. A pick the host makes while the tree is open is
-- followed the next frame.
-- No drawing of its own: KView/KImageView children of the board.
local M = {}

local log = require("mod.logger").get("SPELL_PICK")

M.MAP_ITEM = "map"
M.SPELLS = { "rain", "thunder" }          -- thunder.PICK_RAIN, PICK_THUNDER
M.NAMES = { rain = "Rain of Fire", thunder = "Thunderbolt" }
M.TIP_ON = "Power 1 in co-op levels. As host, your pick is the whole lobby's."
M.TIP_OFF = "Click to make this power 1 instead. As host, it is the whole lobby's."
M.HOST_PICKS = "Host picks the lobby spell."
M.TIP_CLIENT_ON = M.HOST_PICKS .. " This is power 1 for everyone."
M.TIP_CLIENT_OFF = M.HOST_PICKS .. " Only the host can switch to this one."
M.RAIN_CLASS = "rain"                     -- kr1/upgrades.lua:179-215 (KRF: same)
M.ORIGINS = "kr3"

-- Frames (all used by the shared all-desktop/screen_map.lua, so every game's
-- map atlas has them): rings :3640/:3647, stars :2715.
M.RING = "Upgrades_Icons_Bought"          -- 76x78 frame, 72 ring
M.HOVER_RING = "Upgrades_Icons_over"      -- 82x82 frame, 80 ring
M.STAR_ON = "levelSelect_badges_0001"     -- gold, 34x32 frame
M.STAR_OFF = "levelSelect_badges_0002"    -- grey
M.FRAMES = { M.RING, M.HOVER_RING, M.STAR_ON, M.STAR_OFF }
M.RING_PX, M.HOVER_PX = 72, 80

-- GGUpgradesButton's disabled_tint_color is 150 (gg_views_custom.lua:303);
-- 180 keeps the empty ring at 4.3:1 on the board's wood (3:1 needed).
M.OFF_TINT = { 180, 180, 180, 255 }

-- Board units (fullhd pixels of Upgrades_BG_notxt; every texture size draws
-- the board in these units). Measured on the KR1 frame: an emblem's frame
-- and shadow end at y 607; Undo/Done sit at y 630 (screen_map.lua:3254-3265)
-- and paint from 637 (Upgrades_Btns_notxt trim 7). The box: 26 across,
-- centred at 622 (609..635 painted); clicks only in 609..629, so the Undo
-- and Done frames (from 630) keep every click of theirs.
M.BOX = 26
M.CENTER_Y = 622
M.HIT_H = 20
M.STAR_SCALE = 0.6
M.PRESS_SCALE = 0.9
M.EMBLEM_BOTTOM = 607

M._why = nil

local function info_on_change(why, is_error)
  if why == M._why then return end
  M._why = why
  if not why then return end
  if is_error then log.error("Spell checkboxes not shown: %s", why)
  else log.info("Spell checkboxes not shown: %s", why) end
end

local function thunder()
  local th = package.loaded["mod.coop.thunder"]
  return type(th) == "table" and th or nil
end

local function atlas()
  local I = package.loaded["klove.image_db"]
  return type(I) == "table" and type(I.db_atlas) == "table" and I.db_atlas or nil
end

local function shown_item()
  local d = package.loaded["director"]
  local ai = type(d) == "table" and d.active_item or nil
  return type(ai) == "table" and ai.item_name or nil
end

-- The map screen's Upgrade Tree view (screen_map.lua:694-700), or nil.
local function tree_view()
  local sm = package.loaded["all-desktop.screen_map"] or package.loaded["screen_map"]
  local view = type(sm) == "table" and sm.upgrades or nil
  return type(view) == "table" and view or nil
end

local function running_game()
  local p = package.loaded["mod.coop.game_profile"]
  if type(p) ~= "table" or type(p.game) ~= "function" then return nil end
  local ok, g = pcall(p.game)
  return ok and g or nil
end

-- A lockstep field that may be a value or a function: true or false.
local function flag(ls, key)
  local v = ls[key]
  if type(v) == "function" then
    local ok, r = pcall(v)
    return ok and r == true
  end
  return v == true
end

-- True on a joined co-op client: connected, not the host.
function M.joined_client()
  local ls = package.loaded["mod.net.lockstep"]
  if type(ls) ~= "table" then return false end
  local on
  if ls.is_connected ~= nil then on = flag(ls, "is_connected")
  else on = flag(ls, "enabled") end
  return on and not flag(ls, "is_host")
end

local function read_pick(f)
  if type(f) ~= "function" then return nil end
  local ok, p = pcall(f)
  if ok and (p == "rain" or p == "thunder") then return p end
  return nil
end

-- The lobby's power 1, "rain" unless it reads "thunder": on a joined
-- client the host's (thunder.lobby_pick, else thunder.pick), elsewhere
-- this side's own saved pick.
function M.active_pick(th)
  if type(th) ~= "table" then return "rain" end
  local p = M.joined_client() and read_pick(th.lobby_pick) or nil
  p = p or read_pick(th.pick)
  return p == "thunder" and "thunder" or "rain"
end

-- A view's frame rect in its parent's units: x1, y1, x2, y2.
local function rect_of(c)
  local sx, sy = c.scale and c.scale.x or 1, c.scale and c.scale.y or 1
  local ax, ay = c.anchor and c.anchor.x or 0, c.anchor and c.anchor.y or 0
  local x, y = c.pos.x - ax * sx, c.pos.y - ay * sy
  return x, y, x + c.size.x * sx, y + c.size.y * sy
end

local function rects_touch(a, b)
  return a[1] < b[3] and b[1] < a[3] and a[2] < b[4] and b[2] < a[4]
end

-- The clickable rect of a box centred at cx (board units).
function M.hit_rect_at(cx)
  local half = M.BOX / 2
  return { cx - half, M.CENTER_Y - half, cx + half, M.CENTER_Y - half + M.HIT_H }
end

-- The painted rect of a box centred at cx.
function M.paint_rect_at(cx)
  local half = M.BOX / 2
  return { cx - half, M.CENTER_Y - half, cx + half, M.CENTER_Y + half }
end

local function centre_x(button)
  local x1, _, x2 = rect_of(button)
  return (x1 + x2) / 2
end

-- The rain column's level 1 button (the game's own), or nil.
local function rain_button(view)
  for _, b in pairs(view.upgrade_buttons or {}) do
    local dv = type(b) == "table" and b.data_values or nil
    if type(dv) == "table" and dv.class == M.RAIN_CLASS and dv.level == 1
        and type(b.pos) == "table" and type(b.size) == "table" then
      return b
    end
  end
  return nil
end

-- Every view of the board a box must stay clear of.
local function board_views(view)
  local out = {}
  for _, b in pairs(view.upgrade_buttons or {}) do out[#out + 1] = b end
  local t = view._mp_thunder
  for _, b in ipairs(type(t) == "table" and t.buttons or {}) do out[#out + 1] = b end
  for _, key in ipairs({ "undo_button", "done_button", "reset_button", "star_container",
      "stars_label", "close_button" }) do
    if type(view[key]) == "table" then out[#out + 1] = view[key] end
  end
  return out
end

-- {rain = cx, thunder = cx}, or nil, why.
local function placement(view)
  local rb = rain_button(view)
  local t = view._mp_thunder
  local tb = type(t) == "table" and type(t.buttons) == "table" and t.buttons[1] or nil
  if not rb then return nil, "no Rain of Fire level 1 button" end
  if type(tb) ~= "table" or type(tb.pos) ~= "table" or type(tb.size) ~= "table" then
    return nil, "no Thunderbolt level 1 button"
  end
  local xs = { rain = centre_x(rb), thunder = centre_x(tb) }
  local a, b = M.paint_rect_at(xs.rain), M.paint_rect_at(xs.thunder)
  if rects_touch(a, b) then return nil, "layout: the two boxes touch" end
  for _, v in ipairs(board_views(view)) do
    if type(v.pos) == "table" and type(v.size) == "table" then
      local r = { rect_of(v) }
      for _, spell in ipairs(M.SPELLS) do
        if rects_touch(M.hit_rect_at(xs[spell]), r) then
          return nil, "layout: a box would touch " .. tostring(v.my_id or v.id or "a button")
        end
      end
    end
  end
  return xs
end

-- Why the boxes stay off this board, or nil (and whether it is an error).
local function problem(view)
  if type(view._mp_thunder) ~= "table" then
    return "one power 1 on this board (no thunder column)"
  end
  if running_game() == M.ORIGINS then return "Origins has its own power 1" end
  local th = thunder()
  if not (th and type(th.pick) == "function" and type(th.set_pick) == "function") then
    return "no thunder module"
  end
  local db = atlas()
  if not db then return "no image db", true end
  for _, name in ipairs(M.FRAMES) do
    if type(db[name]) ~= "table" then return "frame " .. name .. " missing", true end
  end
  if type(rawget(_G, "KView")) ~= "table" or type(rawget(_G, "KImageView")) ~= "table" then
    return "game classes missing", true
  end
  return nil
end

local function play_click()
  local S = rawget(_G, "S")
  if type(S) == "table" then pcall(function() S:queue("GUIButtonCommon") end) end
end

local function passive(v)
  v.propagate_on_click, v.propagate_on_down, v.propagate_on_up = true, true, true
  v.propagate_on_enter = true
end

local function image(V, name, s, half)
  local iv = rawget(_G, "KImageView"):new(name)
  iv.anchor = V.v(iv.size.x / 2, iv.size.y / 2)
  iv.pos = V.v(half, half)
  iv.scale = V.v(s, s)
  passive(iv)
  return iv
end

-- Looks of one box from the state.
local function set_look(st, box)
  local checked = st.pick == box.spell
  local hover = st.hover == box.spell and not st.client
  local t = M.OFF_TINT
  box.ring.colors.tint = (not checked) and { t[1], t[2], t[3], t[4] } or nil
  box.over.hidden = checked or not hover
  box.star_on.hidden = not checked
  box.star_off.hidden = checked or not hover
end

local function set_looks(st)
  for _, spell in ipairs(M.SPELLS) do set_look(st, st.boxes[spell]) end
end

-- The tree's tip panel (UpgradesView:set_tip_panel, screen_map.lua:3433)
-- with no price: its star is hidden while a box owns the panel.
local function show_tip(view, st, spell)
  local tp = view.tip_panel
  if type(view.set_tip_panel) ~= "function" or type(tp) ~= "table" then return end
  local desc
  if st.client then desc = st.pick == spell and M.TIP_CLIENT_ON or M.TIP_CLIENT_OFF
  else desc = st.pick == spell and M.TIP_ON or M.TIP_OFF end
  view:set_tip_panel(M.NAMES[spell], desc, "")
  if type(tp.star) == "table" then
    tp.star.hidden = true
    st.tip_star = tp.star
  end
end

local function hide_tip(view, st)
  if st.tip_star then
    st.tip_star.hidden = false
    st.tip_star = nil
    if type(view.hide_tip_panel) == "function" then view:hide_tip_panel() end
  end
end

-- The lobby row's pick shows the same answer (ui/thunder_pick.lua).
local function tell_lobby()
  local tp = package.loaded["mod.ui.thunder_pick"]
  if type(tp) == "table" and type(tp.pick_changed) == "function" then
    pcall(tp.pick_changed)
  end
end

-- A click on spell's box: an unchecked box becomes the pick (saved first);
-- the checked one stays checked. Always exactly one checked. A joined
-- client's click changes nothing (the host picks for the lobby).
function M.choose(view, spell)
  local st = type(view) == "table" and view._mp_spell_cb or nil
  if type(st) ~= "table" or not st.boxes[spell] then return false end
  if st.client or M.joined_client() then return false end
  if st.pick == spell then return false end
  local th = thunder()
  local ok, saved, why = false, nil, "no thunder module"
  if th then ok, saved, why = pcall(th.set_pick, spell) end
  if not (ok and saved) then
    if not ok then
      log.error("Power 1 pick %s threw: %s", spell, tostring(saved))
    else
      log.error("Power 1 pick %s not saved: %s", spell, tostring(why))
    end
    return false
  end
  play_click()
  st.pick = spell
  set_looks(st)
  if st.tip_star and st.hover == spell then show_tip(view, st, spell) end
  log.info("Upgrade Tree: power 1 is %s", spell)
  tell_lobby()
  return true
end

local function make_box(V, view, st, spell, cx)
  local half = M.BOX / 2
  local root = rawget(_G, "KView"):new(V.v(M.BOX, M.BOX))
  root.anchor = V.v(half, half)
  root.pos = V.v(cx, M.CENTER_Y)
  root.hit_rect = { pos = V.v(0, 0), size = V.v(M.BOX, M.HIT_H) }
  root.propagate_on_click, root.propagate_on_down, root.propagate_on_up = false, false, false
  local box = { spell = spell, root = root }
  box.ring = image(V, M.RING, M.BOX / M.RING_PX, half)
  box.over = image(V, M.HOVER_RING, M.BOX / M.HOVER_PX, half)
  box.star_off = image(V, M.STAR_OFF, M.STAR_SCALE, half)
  box.star_on = image(V, M.STAR_ON, M.STAR_SCALE, half)
  for _, k in ipairs({ "ring", "over", "star_off", "star_on" }) do root:add_child(box[k]) end
  local function rest() root.scale = V.v(1, 1) end
  root.on_enter = function()
    st.hover = spell
    set_looks(st)
    show_tip(view, st, spell)
  end
  root.on_exit = function()
    rest()
    if st.hover == spell then st.hover = nil end
    set_looks(st)
    hide_tip(view, st)
  end
  root.on_down = function()
    if not st.client then root.scale = V.v(M.PRESS_SCALE, M.PRESS_SCALE) end
  end
  root.on_up = function() rest() end
  root.on_click = function()
    rest()
    if st.client then
      show_tip(view, st, spell)   -- read only: the click repeats the hint
      return
    end
    M.choose(view, spell)
  end
  return box
end

-- Builds both boxes on the board; true, or nil, why, is_error.
local function attach(view)
  local why, is_error = problem(view)
  if why then return nil, why, is_error end
  local xs, lwhy = placement(view)
  if not xs then return nil, lwhy, true end
  local back = view.back
  if type(back) ~= "table" or type(back.add_child) ~= "function" then
    return nil, "no board view", true
  end
  local V = package.loaded["klua.vector"]
  if type(V) ~= "table" or type(V.v) ~= "function" then return nil, "no vector module", true end
  local client = M.joined_client()
  local st = { pick = M.active_pick(thunder()), boxes = {}, hover = nil, client = client }
  for _, spell in ipairs(M.SPELLS) do
    st.boxes[spell] = make_box(V, view, st, spell, xs[spell])
  end
  set_looks(st)
  for _, spell in ipairs(M.SPELLS) do back:add_child(st.boxes[spell].root) end
  view._mp_spell_cb = st
  log.info("Upgrade Tree spell checkboxes: %s checked%s", st.pick,
    client and " (host's pick, read only)" or "")
  return true
end

-- Every frame: builds the boxes once per tree view, then follows the lobby's
-- pick (a lobby click or the host's pick changes it) and the role (a join
-- or a leave with the tree open), and gives the tip star back.
function M.update()
  if shown_item() ~= M.MAP_ITEM then return end
  local view = tree_view()
  if not view then return end
  local st = view._mp_spell_cb
  if st == nil then
    local ok, why, is_error = attach(view)
    if ok then
      info_on_change(nil)
    else
      -- latch: a board that failed its layout is not rebuilt every frame
      if is_error then view._mp_spell_cb = false end
      info_on_change(why, is_error)
    end
    return
  end
  if st == false then return end
  local th = thunder()
  if not th then return end
  local client = M.joined_client()
  local now = M.active_pick(th)
  -- W23B: the tree's show() runs UpgradesView:enable(), whose KView
  -- remove_disabled_tint clears every child's tint (kui.lua:1127-1135), so
  -- the unchecked ring lost its dim on each open: put the looks back.
  local off = st.boxes[now == "rain" and "thunder" or "rain"]
  local wiped = off ~= nil and off.ring.colors.tint == nil
  if now ~= st.pick or client ~= st.client or wiped then
    st.pick, st.client = now, client
    set_looks(st)
    if st.tip_star and st.hover then show_tip(view, st, st.hover) end
  end
  if st.tip_star and st.hover == nil then hide_tip(view, st) end
end

return M
