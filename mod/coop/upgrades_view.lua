-- coop/upgrades_view.lua — the joiner's map upgrades screen shows the host's
-- upgrades while joined (TASK-151; design docs/design/coop-save.md, "What
-- players see")
--
-- API:
--   M.install()   wraps UpgradesView.draw; save_sync's install_map_hooks calls
--                 it (at its install and after every "map" screen queue)
--
-- The screen (all-desktop/screen_map.lua:3218) is built once per map init from
-- screen_map.user_data.upgrades (:694-702, :3312); what it draws is view
-- state: each bar's scale.y = 0.2 * level (:3517) and each button's hidden
-- flags (set_bought :3745, grey_me :3700). KView:draw (lib/klove/kui.lua:725)
-- draws it. While joined, every draw swaps the host's look into those fields
-- and puts them back after, even when the draw throws. The host's values come
-- from lockstep._session_upgrades (TASK-147) and are never written into
-- bought_list, screen_map.user_data or any storage table: a buy button still
-- acts on this side's own levels, as before.
--
-- TASK-429b, the Thunderbolt's own seventh column (design cross-game-heroes
-- T4.2, map docs/research/thunderbolt-column.md section 1): on KR1's or
-- Frontiers' (TASK-435) co-op slot of a player who earned it, right of rain,
-- reinforcements one place right. The six arches are painted into
-- Upgrades_BG_notxt and no seventh exists, so the board is rebuilt from
-- crops of that same frame (the rain column's slice copied in) with the
-- inside of Origins' own thunder emblem (its Upgrades_BG_notxt, 429a's
-- tagged frame) over the copied fire emblem.
-- The column's level lives in mod/coop/thunder.lua's store, never in the
-- slot: its buttons are kept out of upgrade_buttons and its bar out of
-- upgrade_bars, so the game's own set_bought_levels / reset never see it;
-- the wrappers below add its stars to spent_stars and the map badge.

local M = {}

local log = require("mod.logger").get("UPGRADES_VIEW")
local profile = require("mod.coop.game_profile")
local thunder = require("mod.coop.thunder")

local UPGRADE_LEVEL_MAX = 5    -- every class's upgrades.list runs 1..5
local BAR_STEP = 0.2           -- bar scale.y per level (screen_map.lua:3517)

M._shown = nil                 -- text of the host's levels last drawn, or nil
M._error_logged = false

-- The host's six levels while this side plays in someone's lobby, each a
-- whole 0..5 (else 0), in a new table; or nil. The classes are this game's
-- save-slot six (game_profile.upgrade_order, the list lockstep keeps the
-- host's levels by, TASK-225: Origins rocks and thunder).
local function host_levels()
  local ls = package.loaded["mod.net.lockstep"]
  if type(ls) ~= "table" or ls.is_host then return nil end
  local host = ls._session_upgrades
  if type(host) ~= "table" then return nil end
  local ss = package.loaded["mod.coop.save_sync"]
  if type(ss) ~= "table" or not ss.is_joiner_session() then return nil end
  local levels = {}
  for _, class in ipairs(profile.upgrade_order()) do
    local v = host[class]
    local whole = type(v) == "number" and v == math.floor(v)
      and v >= 0 and v <= UPGRADE_LEVEL_MAX
    levels[class] = whole and v or 0
  end
  return levels
end

-- "reinf=N arch=N ..." in upgrade_order, lockstep upgrades_text's words
-- (KR1: reinf arch eng rain bar mage, as before; Origins: reinf arch rocks
-- thunder bar mage).
local function levels_text(u)
  local parts = {}
  for _, class in ipairs(profile.upgrade_order()) do
    parts[#parts + 1] = string.format("%s=%d", profile.upgrade_short(class), u[class] or 0)
  end
  return table.concat(parts, " ")
end

-- One info line per change of what the screen shows (info lines go to the
-- peer; this is per frame otherwise).
local function note_shown(levels)
  local text = levels and levels_text(levels) or nil
  if text == M._shown then return end
  if text then
    log.info("Upgrades screen shows the host's upgrades: %s", text)
  else
    log.info("Upgrades screen shows this side's own upgrades")
  end
  M._shown = text
end

-- obj[field] = value, the old value kept in `saved` first.
local function set(saved, obj, field, value)
  if type(obj) ~= "table" then return end
  saved[#saved + 1] = { obj, field, obj[field] }
  obj[field] = value
end

-- The bought look (UpgradeButtons:set_bought) or the grey look (grey_me),
-- hidden flags only.
local function set_look(saved, button, bought)
  set(saved, button.cost_panel, "hidden", true)
  set(saved, button.over_circle, "hidden", true)
  set(saved, button.bought_circle, "hidden", not bought)
  set(saved, button.disabled_image, "hidden", bought)
  set(saved, button.disabled_cost_panel, "hidden", bought)
end

-- A host-bought button looks bought; one this side bought and the host did
-- not looks grey; any other keeps its own look (and its own click rule).
local function apply_host_look(view, levels, saved)
  for _, button in pairs(view.upgrade_buttons or {}) do
    local dv = type(button) == "table" and button.data_values or nil
    local host = type(dv) == "table" and levels[dv.class] or nil
    if host and type(dv.level) == "number" then
      if host >= dv.level then
        set_look(saved, button, true)
      elseif button.bought then
        set_look(saved, button, false)
      end
    end
  end
  for class, bar in pairs(view.upgrade_bars or {}) do
    local host = levels[class]
    if host and type(bar) == "table" and type(bar.scale) == "table" then
      set(saved, bar, "scale", { x = bar.scale.x, y = BAR_STEP * host })
    end
  end
end

local function restore(saved)
  for i = #saved, 1, -1 do
    local s = saved[i]
    s[1][s[2]] = s[3]
  end
end

local function log_error_once(what, err)
  if M._error_logged then return end
  M._error_logged = true
  log.error("Upgrades screen: %s: %s", what, tostring(err):sub(1, 120))
end

-- The wrapper pushes nothing itself. The game's draw keeps its own push/pop
-- pairs; an error from it is raised again after the restore, as without the
-- wrapper.
local function draw_with_host_levels(cls, view, ...)
  local original = cls._mp_original_draw
  if type(view) ~= "table" or view.hidden then return original(view, ...) end
  local ok, levels = pcall(host_levels)
  if not ok then
    log_error_once("host levels not read", levels)
    levels = nil
  end
  local noted, nerr = pcall(note_shown, levels)
  if not noted then log_error_once("log line", nerr) end
  if not levels then return original(view, ...) end
  local saved = {}
  local looked, lerr = pcall(apply_host_look, view, levels, saved)
  if not looked then log_error_once("host look not set", lerr) end
  local drawn, err = pcall(original, view, ...)
  restore(saved)   -- the view's own state is back before anything else runs
  if not drawn then error(err, 0) end
end

--------------------------------------------------------------------------------
-- The thunder column (TASK-429b)
--------------------------------------------------------------------------------

-- KR1's Upgrades_BG_notxt is 920x764 (kr1-desktop fullhd screen_map.lua:964);
-- x in its frame pixels, measured on screen_map-3.png: rain's arch 590-682,
-- reinforcements' 710-800, header plate tip ends near 610. Frontiers' fullhd
-- frame is the same picture pixel for pixel (TASK-435), and both games' ipad
-- frame (654x543) is it at 768/1080, drawn at ref_scale 1080/768: so every
-- number here is a board unit (a fullhd pixel), and a crop takes frame
-- pixels, unit / ref_scale rounded (to_px).
local COL = {
  BG = "Upgrades_BG_notxt",
  CUT_X = 696,          -- between the rain and reinforcements arches
  WIDTH = 120,          -- one column (x_offsets step, screen_map.lua:3318-3325)
  SLICE_X = 576,        -- rain's slice [576, 696): arch, slot, emblem
  TOP_X = 740,          -- top rows from a plain stretch of the border, so the
  TOP_H = 90,           -- header plate's tip is not copied (arches start ~100)
  BAR_X = 755, BAR_Y = 538,     -- reinforcements' old bar spot (:3287-3294)
  BAR_ANCHOR_X = 6, BAR_ANCHOR_Y = 372,   -- non-KR3 bar anchor (:3302)
  BUTTON_X = 718,               -- reinforcements' old x_offset
  START_Y = 520, STEP_Y = 80,   -- :3314-3315
  -- Origins' Upgrades_BG_notxt (kr3-desktop fullhd screen_map.lua, trim 20,9):
  -- the thunder emblem's inside, put over the copied fire emblem's inside
  -- (KR1 frame 609-666 x 544-601 in rain's slice, +WIDTH in the copy).
  EMBLEM_X = 612, EMBLEM_Y = 544, EMBLEM_W = 52, EMBLEM_H = 44,
  EMBLEM_AT_X = 729, EMBLEM_AT_Y = 545.5, EMBLEM_SCALE = 1.1,
  -- A board drawn at another size is not this layout: the column stays out.
  BOARD_W = 920, BOARD_H = 764, BOARD_SLACK = 2,
}
M.KRO_TAG = "kro__"   -- 429a's tag on Origins' colliding screen_map frames
local CROP = {
  left = "mp_thunder_bg_left", top = "mp_thunder_bg_top", slice = "mp_thunder_bg_slice",
  right = "mp_thunder_bg_right", emblem = "mp_thunder_emblem",
}
M._column_off = nil   -- why the column was last left out (one line per change)

local function column_off(why)
  if why == M._column_off then return nil end
  M._column_off = why
  if why then log.info("Thunder column not shown: %s", why) end
  return nil
end

local function icon_name(i)
  return M.KRO_TAG .. string.format("Upgrades_Icons_%04i", thunder.ICONS[i])
end

-- A new atlas entry for the rect (x, y, w, h) of frame src's own pixel space
-- (trim included), on the same atlas page: same fields as image_db's own
-- (lib/klove/image_db.lua:388-405), its quad cut to the part the frame has.
local function crop(I, src, name, x, y, w, h)
  local s = I.db_atlas[src]
  if type(s) ~= "table" or type(s.f_quad) ~= "table" or type(s.trim) ~= "table" then
    return nil
  end
  local tx, ty = s.trim[1], s.trim[2]
  local qx, qy, qw, qh = s.f_quad[1], s.f_quad[2], s.f_quad[3], s.f_quad[4]
  local x0, y0 = math.max(x, tx), math.max(y, ty)
  local x1, y1 = math.min(x + w, tx + qw), math.min(y + h, ty + qh)
  if x1 <= x0 or y1 <= y0 then return nil end
  local ax, ay = qx + (x0 - tx), qy + (y0 - ty)
  I.db_atlas[name] = {
    a_name = s.a_name, atlas = s.atlas, a_size = s.a_size, group = s.group,
    ref_scale = s.ref_scale, alias = {}, size = { w, h },
    trim = { x0 - x, y0 - y, x + w - x1, y + h - y1 },
    f_quad = { ax, ay, x1 - x0, y1 - y0 },
    quad = love.graphics.newQuad(ax, ay, x1 - x0, y1 - y0, s.a_size[1], s.a_size[2]),
  }
  return name
end

-- Frame pixels of a board unit u in a frame drawn at ref_scale rs.
local function to_px(u, rs)
  return math.floor(u / rs + 0.5)
end

-- Why a board frame is not the 920x764-unit layout, or nil.
local function board_problem(f, name)
  local rs = f.ref_scale or 1
  local w, h = f.size[1] * rs, f.size[2] * rs
  if math.abs(w - COL.BOARD_W) > COL.BOARD_SLACK
      or math.abs(h - COL.BOARD_H) > COL.BOARD_SLACK then
    return string.format("%s is %.0fx%.0f, not the %dx%d board", name, w, h, COL.BOARD_W,
      COL.BOARD_H)
  end
  return nil
end

-- Why the column is left out of this screen, or nil.
local function column_problem(I)
  local ss = package.loaded["mod.coop.save_sync"]
  if not (type(ss) == "table" and ss.is_on_coop_slot()) then
    thunder.outside_coop()   -- a solo slot: no Origins content in its levels
    return "not the co-op slot"
  end
  if not thunder.COLUMN_GAMES[profile.game()] then return "not KR1 or Frontiers" end
  if not thunder.refresh_earned() then return "thunderbolt not earned" end
  local loaded, why = thunder.ensure_content(true)
  if not loaded then return why end
  local okx, xt = pcall(require, "mod.content.xgame_thunder")
  local icons, iwhy = false, "no xgame_thunder"
  if okx and type(xt) == "table" then icons, iwhy = xt.load_icons() end
  if not icons then return "icons: " .. tostring(iwhy) end
  if type(rawget(_G, "UpgradeButtons")) ~= "table"
      or type(rawget(_G, "KImageView")) ~= "table" then
    return "game classes missing"
  end
  local need = { COL.BG, M.KRO_TAG .. COL.BG, "YellowBar" }
  for i = 1, thunder.LEVEL_MAX do
    need[#need + 1] = icon_name(i)
    need[#need + 1] = M.KRO_TAG .. "Disabled_" .. icon_name(i):sub(#M.KRO_TAG + 1)
  end
  for _, name in ipairs(need) do
    if type(I.db_atlas[name]) ~= "table" then return "frame " .. name .. " missing" end
  end
  return board_problem(I.db_atlas[COL.BG], COL.BG)
    or board_problem(I.db_atlas[M.KRO_TAG .. COL.BG], M.KRO_TAG .. COL.BG)
end

-- The map's star badge with the column's 13 stars in the cap (the game's
-- own sums UPGR.list only, screen_map.lua:3425-3426, :3621-3622).
local function update_badge(view)
  local sm = require("mod.util").find_screen_map()
  local UP = package.loaded["upgrades"]
  if not (type(sm) == "table" and type(UP) == "table" and sm.upgrade_star) then return end
  local cap = UP:get_total_stars()
  for _, p in ipairs(thunder.PRICES) do cap = cap + p end
  local left = math.min(sm.total_stars, cap) - view.spent_stars
  sm.upgrade_star.hidden = left == 0
  sm.upgrade_points.text = left
  sm.upgrade_points.hidden = left == 0
end

-- The column's looks, bar and stars from the stored level; spent_stars =
-- the game's own sum (vanilla_spent) + the column's.
local function refresh(view)
  local t = view._mp_thunder
  local lvl = thunder.level()
  local spent = 0
  for i, b in ipairs(t.buttons) do
    if i <= lvl then spent = spent + b:set_bought() else b:grey_me() end
  end
  view.spent_stars = t.vanilla_spent + spent
  t.bar.scale = t.V.v(1, BAR_STEP * lvl)
  view:set_stars_and_check()
  local sm = require("mod.util").find_screen_map()
  local stars = (type(sm) == "table" and sm.total_stars or 0) - view.spent_stars
  local nxt = t.buttons[lvl + 1]
  if nxt and stars >= nxt.data_values.price then nxt:ungrey_me() end
  update_badge(view)
end

local function log_column_error(what, err)
  if M._column_error_logged then return end
  M._column_error_logged = true
  log.error("Thunder column: %s: %s", what, tostring(err):sub(1, 120))
end

-- A thunder button's click, as UpgradeButtons:on_click (:3720-3725) but the
-- level goes to the thunder store, never upgrade_bought (the slot).
local function thunder_click(view, button)
  local dv = button.data_values
  if button.grey_out or button.bought or not view:rest_stars(dv.price) then return end
  if thunder.level() + 1 ~= dv.level or not thunder.set_level(dv.level) then return end
  local S = package.loaded["sound_db"]
  if type(S) == "table" then pcall(S.queue, S, "GUIBuyUpgrade") end
  view:hide_tip_panel()
  view.undo_button:enable()
  refresh(view)
end

-- Builds the column into a new view. Every frame and class is checked
-- before the view changes.
local function build_column(view)
  local I = package.loaded["klove.image_db"]
  local V = package.loaded["klua.vector"]
  if not (type(I) == "table" and type(I.db_atlas) == "table" and type(V) == "table") then
    return column_off("image db not loaded")
  end
  local why = column_problem(I)
  if why then return column_off(why) end
  local bg = I.db_atlas[COL.BG]
  local w, h = bg.size[1], bg.size[2]   -- frame pixels
  local rs = bg.ref_scale or 1
  local kro_rs = I.db_atlas[M.KRO_TAG .. COL.BG].ref_scale or 1
  -- Crops in frame pixels; spots in board units (pixels * rs), so the pieces
  -- meet edge to edge at every texture size.
  local cut, width = to_px(COL.CUT_X, rs), to_px(COL.WIDTH, rs)
  local top_h = to_px(COL.TOP_H, rs)
  local pieces = {
    { crop(I, COL.BG, CROP.top, to_px(COL.TOP_X, rs), 0, width, top_h), cut * rs, 0, 1 },
    { crop(I, COL.BG, CROP.slice, to_px(COL.SLICE_X, rs), top_h, width, h - top_h), cut * rs,
      top_h * rs, 1 },
    { crop(I, COL.BG, CROP.right, cut, 0, w - cut, h), (cut + width) * rs, 0, 1 },
    { crop(I, M.KRO_TAG .. COL.BG, CROP.emblem, to_px(COL.EMBLEM_X, kro_rs),
      to_px(COL.EMBLEM_Y, kro_rs), to_px(COL.EMBLEM_W, kro_rs), to_px(COL.EMBLEM_H, kro_rs)),
      COL.EMBLEM_AT_X, COL.EMBLEM_AT_Y, COL.EMBLEM_SCALE * rs / kro_rs },
  }
  local left = crop(I, COL.BG, CROP.left, 0, 0, cut, h)
  for _, p in ipairs(pieces) do
    if not (left and p[1]) then return column_off("board crop failed") end
  end
  -- The view changes from here on.
  local back = view.back
  for _, c in ipairs(back.children) do
    if type(c.pos) == "table" and c.pos.x >= COL.CUT_X then c.pos.x = c.pos.x + width * rs end
  end
  back:set_image(left)
  back.size.x, back.size.y = (w + width) * rs, h * rs   -- hit area: the whole board
  back.anchor.x = back.size.x / 2
  for i, p in ipairs(pieces) do
    local iv = KImageView:new(p[1])
    iv.pos = V.v(p[2], p[3])
    iv.scale = V.v(p[4], p[4])
    back:add_child(iv, i)
  end
  local bar = KImageView:new("YellowBar")
  bar.anchor = V.v(COL.BAR_ANCHOR_X, COL.BAR_ANCHOR_Y)
  bar.pos = V.v(COL.BAR_X, COL.BAR_Y)
  back:add_child(bar, #pieces + 1)   -- under every button, as the game's bars
  local t = { buttons = {}, bar = bar, V = V, vanilla_spent = view.spent_stars,
    orig_level = thunder.level() }
  for i = 1, thunder.LEVEL_MAX do
    local dv = { class = thunder.CLASS, level = i, price = thunder.PRICES[i],
      icon = thunder.ICONS[i] }
    local name = icon_name(i)
    -- UpgradeButtons asks for "Disabled_" .. sprite (:3633): that name is
    -- made an alias of 429a's tagged disabled frame.
    local dis = "Disabled_" .. name
    if not I.db_atlas[dis] then
      I.db_atlas[dis] = I.db_atlas[M.KRO_TAG .. "Disabled_" .. name:sub(#M.KRO_TAG + 1)]
    end
    local b = UpgradeButtons:new(name, dv, thunder.IDS[i])
    b.pos = V.v(COL.BUTTON_X, COL.START_Y - i * COL.STEP_Y)
    b.on_click = function(button) thunder_click(view, button) end
    back:add_child(b)
    t.buttons[i] = b
  end
  view._mp_thunder = t
  refresh(view)
  column_off(nil)
  log.info("Thunder column shown: thunder_level=%d, %s board at scale %.3f",
    thunder.level(), tostring(profile.game()), rs)
  return true
end

-- Origins (and a One Kingdom's Origins leg): the earned marker (T1) from the
-- map's own slot, at each map init.
local function note_origins()
  local sm = require("mod.util").find_screen_map()
  local storage = package.loaded["storage"]
  thunder.note_origins(type(sm) == "table" and sm.user_data or nil,
    type(storage) == "table" and storage.active_slot_idx or nil)
end

-- fn(view, ...) of the game's class, then after(view) when the column is on.
local function after_original(cls, key, after)
  return function(view, ...)
    local result = { cls["_mp_original_" .. key](view, ...) }
    if type(view) == "table" and view._mp_thunder then
      local ok, err = pcall(after, view, ...)
      if not ok then log_column_error(key, err) end
    end
    return unpack(result)
  end
end

local COLUMN_WRAPS = {
  -- The game's sum is new: keep it, add the column's.
  set_bought_levels = function(view)
    view._mp_thunder.vanilla_spent = view.spent_stars
    refresh(view)
  end,
  -- show() and reset take the undo point (:3449-3455).
  set_init_values = function(view) view._mp_thunder.orig_level = thunder.level() end,
  -- enable() sets the undo and reset clicks again (:3566-3600) each time.
  enable = function(view)
    local t = view._mp_thunder
    local undo, reset = view.undo_button.on_click, view.reset_button.on_click
    if type(undo) == "function" then
      view.undo_button.on_click = function(...)
        if thunder.level() ~= t.orig_level then thunder.set_level(t.orig_level) end
        return undo(...)
      end
    end
    if type(reset) == "function" then
      view.reset_button.on_click = function(...)
        if thunder.level() ~= 0 then thunder.set_level(0) end
        return reset(...)
      end
    end
  end,
  disable = function(view) update_badge(view) end,
}

local function install_column(cls)
  if type(cls.initialize) ~= "function" then return end
  if not cls._mp_original_initialize then cls._mp_original_initialize = cls.initialize end
  cls.initialize = function(view, ...)
    local result = { cls._mp_original_initialize(view, ...) }
    local ok, err = pcall(function()
      if profile.game() == thunder.ORIGINS then return note_origins() end
      return build_column(view)
    end)
    if not ok then log_column_error("build", err) end
    return unpack(result)
  end
  for key, after in pairs(COLUMN_WRAPS) do
    if type(cls[key]) == "function" then
      if not cls["_mp_original_" .. key] then cls["_mp_original_" .. key] = cls[key] end
      cls[key] = after_original(cls, key, after)
    end
  end
end

-- Original on the game's class, stored once; the wrapper is set again on every
-- call, so a new UpgradesView (a reloaded screen_map) is wrapped too.
function M.install()
  local cls = rawget(_G, "UpgradesView")   -- the game's global class (screen_map.lua:3218)
  if type(cls) ~= "table" or type(cls.draw) ~= "function" then return false end
  if not cls._mp_original_draw then cls._mp_original_draw = cls.draw end
  cls.draw = function(view, ...) return draw_with_host_levels(cls, view, ...) end
  install_column(cls)
  return true
end

return M
