-- ui/tower_pages.lua: the tower wheel shows at most 5 tower choices, with an
-- arrow tag to the next page; the last page wraps to the first (TASK-479,
-- owner request 2026-12-18: "a max of 5 and then have a little arrow ... just
-- in case people add mods in the future to this that adds more towers").
--
-- The wheel is the game's TowerMenu (all-desktop/game_gui.lua:6566-6697). It
-- draws tower_menus[type][level] (data.tower_menus_data, the table this
-- module swaps for one call), each item at data.tower_menu_button_places
-- [item.place]: 9 fixed places, the same in KR1, KRF and KRO (KR1
-- kr1-desktop/data/game_gui_data.lua:1266-1276).
--
-- A choice is a tw_upgrade item (a tower to build or upgrade to, locked or
-- not). Every other item (sell, rally, powers, soldiers) keeps its place.
-- Choice slots are places 1, 2, 5, 3, 4 in that order, less any taken by a
-- kept item or overlapped by one (6 sits on 1, 7 on 2, rally 8 on 4).
--   * 5 or fewer choices, each on its own free place: the wheel is the
--     game's own; this module changes nothing.
--   * 5 or fewer, some with no place (nil, unknown or shared, as a loader
--     that appends entries leaves them): the placed ones stay, the others
--     take free slots in order.
--   * more than 5, or not enough slots: pages of min(5, free slots), in list
--     order, and the arrow tag right of the ring. A click shows the next page
--     with the menu's own pop-in; the page resets when the menu hides or
--     another tower or level opens it.
-- Each page item is a shallow copy of the menu's item with its slot as
-- place, so the game draws it with its own button, price tag, lock icon
-- (locked_towers, :6613) and disabled look (TowerMenu:update, :6747-6822),
-- and the click runs the game's own button_callback with the item's own
-- action_arg: in co-op that is game_hooks' build intercept, the same
-- build command as page 1. The real menu table is back in place before the
-- show returns, so every other reader (command checks, autotest) sees the
-- full list.
--
-- Arrow tag: the game's price_tag plaque (gui_common) with the right arrow
-- options_difArrows_0002 (view_options); both atlases are game_gui
-- required_textures (game_gui.lua:63-71) in all three games. No drawing of
-- its own: KUI views, children of the TowerMenu.
--
-- Test switch, autotest runs only: `--mp-wheel-pad <n>` (autotest/config.lua,
-- cfg.wheel_pad) adds n copies of the menu's own choices (cycled, same
-- action_arg) to every wheel that has a choice, so the arrow and page 2 can
-- be tested before more towers are ported. A copy builds the real tower it
-- copies. Read from the runner in package.loaded, never required: a
-- player's game has no runner, so the flag alone does nothing there.
--
-- Log (info, one line per show, so at click rate): `<type>/<level> page p/n
-- pad=<n>` for every paged show (open and each arrow click), and once per
-- type/level on each level's wheel for a one-page wheel this module reshaped.
local M = {}

local log = require("mod.logger").get("WHEEL")

M.PAGE_MAX = 5
M.SLOT_ORDER = { 1, 2, 5, 3, 4 }
-- Kept item place -> the choice slot its button overlaps (places above).
M.CLASH = { [6] = 1, [7] = 2, [8] = 4 }
M.CHOICE = "tw_upgrade"

-- Arrow tag centre in place units (the ring is 149 across, places 2..140):
-- right of the ring's right knob, clear of place 2's price tag and place 4.
M.ARROW_X, M.ARROW_Y = 164, 71
M.TAG_IMAGE = "price_tag"               -- 50x31, game_gui.lua:7467
M.ARROW_IMAGE = "options_difArrows_0002"  -- 30x30, arrow trimmed 8..26
M.TAG_SCALE = 1.25
M.ARROW_SCALE = 0.8
M.ARROW_NUDGE = -2                      -- centres the trimmed arrow
M.HOVER_GROW = 1.1
M.TAG_ID = "mp_wheel_next"

M.TEST_RUNNER = "mod.autotest.runner"   -- read from package.loaded only, never required
M.PAD_MAX = 40

--------------------------------------------------------------------------------
-- Pure helpers
--------------------------------------------------------------------------------

local function copy(t)
  local c = {}
  for k, v in pairs(t) do c[k] = v end
  return c
end

local function is_choice(it)
  return type(it) == "table" and it.action == M.CHOICE
end
M.is_choice = is_choice

-- Number of extra copies: the autotest runner's cfg.wheel_pad, 0 when the
-- runner is not loaded (every player's game) or the switch is absent.
function M.pad_count()
  local runner = package.loaded[M.TEST_RUNNER]
  local cfg = type(runner) == "table" and runner.cfg
  local n = math.floor(type(cfg) == "table" and tonumber(cfg.wheel_pad) or 0)
  if n < 0 then n = 0 end
  if n > M.PAD_MAX then n = M.PAD_MAX end
  return n
end

-- The menu's choices plus pad copies (cycled, no place), and the kept items.
-- Nil when the menu is not a plain list (the game reads it with pairs).
local function split(tm, pad)
  local n = 0
  for _ in pairs(tm) do n = n + 1 end
  if n ~= #tm then return nil end
  local choices, kept = {}, {}
  for _, it in ipairs(tm) do
    if is_choice(it) then choices[#choices + 1] = it else kept[#kept + 1] = it end
  end
  local real = #choices
  for i = 1, (real > 0 and pad or 0) do
    local c = copy(choices[(i - 1) % real + 1])
    c.place = nil
    c._mp_pad = true
    choices[#choices + 1] = c
  end
  return choices, kept
end

-- Free choice slots: SLOT_ORDER less kept items' places and the slots they
-- overlap. Also the kept items' own places (a choice there is not on a
-- place of its own; an overlap alone is the game's own layout).
local function free_slots(kept)
  local taken, exact = {}, {}
  for _, it in ipairs(kept) do
    if type(it) == "table" and it.place ~= nil then
      taken[it.place] = true
      exact[it.place] = true
      if M.CLASH[it.place] then taken[M.CLASH[it.place]] = true end
    end
  end
  local slots = {}
  for _, p in ipairs(M.SLOT_ORDER) do
    if not taken[p] then slots[#slots + 1] = p end
  end
  return slots, exact
end

-- What the wheel shows: nil = the menu as it is, else
-- { items = list for TowerMenu:show, page = p, pages = n }.
-- places: data.tower_menu_button_places (a place is valid when it is a key).
function M.plan(tm, page, pad, places)
  if type(tm) ~= "table" or type(places) ~= "table" then return nil end
  local choices, kept = split(tm, pad or 0)
  if not choices or #choices == 0 then return nil end
  local slots, taken = free_slots(kept)

  -- Which choices already sit on a place of their own.
  local seen, own = {}, {}
  for _, it in ipairs(choices) do
    local p = it.place
    if p ~= nil then seen[p] = (seen[p] or 0) + 1 end
  end
  local all_own = true
  for i, it in ipairs(choices) do
    local p = it.place
    own[i] = p ~= nil and places[p] ~= nil and seen[p] == 1 and not taken[p]
    if not own[i] then all_own = false end
  end

  if #choices <= M.PAGE_MAX then
    if all_own then return nil end
    -- Placed ones stay; the others take the free slots in order.
    local used, free = {}, {}
    for i, it in ipairs(choices) do
      if own[i] then used[it.place] = true end
    end
    for _, p in ipairs(slots) do
      if not used[p] then free[#free + 1] = p end
    end
    local unplaced = 0
    for i = 1, #choices do
      if not own[i] then unplaced = unplaced + 1 end
    end
    if unplaced <= #free then
      local items, k = {}, 0
      for _, it in ipairs(kept) do items[#items + 1] = it end
      for i, it in ipairs(choices) do
        if own[i] then
          items[#items + 1] = it
        else
          k = k + 1
          local c = copy(it)
          c.place = free[k]
          items[#items + 1] = c
        end
      end
      return { items = items, page = 1, pages = 1 }
    end
  end

  local per = math.min(M.PAGE_MAX, #slots)
  if per == 0 then return nil end
  local pages = math.ceil(#choices / per)
  page = ((math.floor(tonumber(page) or 1) - 1) % pages) + 1
  local items = {}
  for _, it in ipairs(kept) do items[#items + 1] = it end
  for i = 1, per do
    local it = choices[(page - 1) * per + i]
    if not it then break end
    local c = copy(it)
    c.place = slots[i]
    items[#items + 1] = c
  end
  return { items = items, page = page, pages = pages }
end

--------------------------------------------------------------------------------
-- The wheel
--------------------------------------------------------------------------------

local function game_gui()
  local gg = package.loaded["all-desktop.game_gui"] or package.loaded["game_gui"]
  return type(gg) == "table" and gg or nil
end

-- TASK-710 G6: true only when fuse says Classic Co-op (the game's own
-- wheel, unwrapped). Fails closed: no fuse is okr.
local function classic()
  local fuse = package.loaded["mod.coop.fuse"]
  if type(fuse) ~= "table" or type(fuse.is_classic) ~= "function" then return false end
  local ok, on = pcall(fuse.is_classic)
  return ok and on == true
end
M.classic = classic

-- W15L sibling lock (docs/design/heroic-iron-master-spec.md 4.2), the wheel's
-- reader only. The game greys a choice whose action_arg is in
-- store.level.locked_towers (game_gui.lua:6613), a list that names only the
-- level's own game's towers, so a ported tier 4 (_mp_xgame, appended to the
-- home tier 3's menu by xgame_loader add_menus) was never locked. In heroic
-- and iron (level_mode 2/3) a ported choice in menu tm inherits its family's
-- lock: locked when the tower it hangs on (e.template_name) is locked, or
-- when the menu has home choices and every one of them is locked. Campaign
-- and any other mode: nothing. Returns the list of names to add (maybe empty).
M.LOCK_MODES = { [2] = true, [3] = true }

local function ported(it)
  return is_choice(it) and it._mp_xgame ~= nil
end

function M.sibling_locks(tm, store, e)
  local out = {}
  if type(tm) ~= "table" or type(store) ~= "table" then return out end
  if not M.LOCK_MODES[store.level_mode] then return out end
  local level = store.level
  local list = type(level) == "table" and level.locked_towers
  if type(list) ~= "table" then return out end
  local locked = {}
  for _, name in ipairs(list) do locked[name] = true end
  local homes, open, any_ported = 0, false, false
  for _, it in ipairs(tm) do
    if ported(it) then
      any_ported = true
    elseif is_choice(it) and not it._mp_pad then
      homes = homes + 1
      if not locked[it.action_arg] then open = true end
    end
  end
  if not any_ported then return out end
  local base = type(e) == "table" and e.template_name
  local family_locked = (base ~= nil and locked[base] == true) or (homes > 0 and not open)
  if not family_locked then return out end
  local seen = {}
  for _, it in ipairs(tm) do
    local name = ported(it) and it.action_arg
    if type(name) == "string" and not locked[name] and not seen[name] then
      seen[name] = true
      out[#out + 1] = name
    end
  end
  return out
end

-- Runs fn(...) with names added to store.level.locked_towers, the real list
-- back in place before return (also when fn throws: rethrown). No names: fn
-- runs as it is.
local function with_locks(store, names, fn, ...)
  if #names == 0 then return fn(...) end
  local level = store.level
  local real = level.locked_towers
  local tmp = {}
  for i, name in ipairs(real) do tmp[i] = name end
  for _, name in ipairs(names) do tmp[#tmp + 1] = name end
  level.locked_towers = tmp
  local ok, r = pcall(fn, ...)
  level.locked_towers = real
  if not ok then error(r, 0) end
  return r
end
M.with_locks = with_locks

local function places_table()
  local d = package.loaded["data.game_gui_data"]
  return type(d) == "table" and d.tower_menu_button_places or nil
end

-- The menu list the game shows for e, its holder table and level key.
local function menu_of(e)
  local menus = package.loaded["data.tower_menus_data"]
  local tw = type(e) == "table" and e.tower
  if type(menus) ~= "table" or type(tw) ~= "table" then return nil end
  local by_type = menus[tw.type]
  if type(by_type) ~= "table" or type(by_type[tw.level]) ~= "table" then return nil end
  return by_type[tw.level], by_type, tw.level
end

local function menu_key(e)
  return tostring(e.id) .. "|" .. tostring(e.tower.type) .. "|" .. tostring(e.tower.level)
end

local function add_arrow(view)
  local KImageView = rawget(_G, "KImageView")
  local V = require("klua.vector")
  local tag = KImageView:new(M.TAG_IMAGE)
  tag.id = M.TAG_ID
  tag.anchor = V.v(tag.size.x / 2, tag.size.y / 2)
  tag.pos = V.v(M.ARROW_X, M.ARROW_Y)
  tag.scale = V.v(M.TAG_SCALE, M.TAG_SCALE)
  -- Takes the press like a TowerMenuButton (a KView, kui.lua:618-620): the
  -- map under the wheel never sees it.
  tag.propagate_on_down = false
  tag.propagate_on_up = false
  tag.propagate_on_click = false
  local arrow = KImageView:new(M.ARROW_IMAGE)
  arrow.anchor = V.v(arrow.size.x / 2, arrow.size.y / 2)
  arrow.pos = V.v(tag.size.x / 2 + M.ARROW_NUDGE, tag.size.y / 2)
  arrow.scale = V.v(M.ARROW_SCALE, M.ARROW_SCALE)
  arrow.propagate_on_down = true
  arrow.propagate_on_up = true
  arrow.propagate_on_click = true
  tag:add_child(arrow)
  function tag.on_click()
    if view.tweening then return end
    M.flip(view)
  end
  function tag.on_enter(this)
    this.scale = V.v(M.TAG_SCALE * M.HOVER_GROW, M.TAG_SCALE * M.HOVER_GROW)
  end
  function tag.on_exit(this)
    this.scale = V.v(M.TAG_SCALE, M.TAG_SCALE)
  end
  view:add_child(tag)
  return tag
end

-- The wrapped TowerMenu:show. original is the show this wrap replaced.
function M.show(view, original, ...)
  if classic() then return original(view, ...) end
  local gg = game_gui()
  local e = gg and gg.selected_entity
  local tm, by_type, level = menu_of(e)
  local plan, pad
  local store = type(gg) == "table" and type(gg.game) == "table" and gg.game.store or nil
  local names = {}
  if tm then
    local lok, got = pcall(M.sibling_locks, tm, store, e)
    if lok then
      names = got
    else
      log.error("wheel sibling lock failed: %s", tostring(got))
    end
  end
  if tm then
    local key = menu_key(e)
    if rawget(view, "_mp_wheel_key") ~= key then
      rawset(view, "_mp_wheel_key", key)
      rawset(view, "_mp_wheel_page", 1)
    end
    pad = M.pad_count()
    local ok, p = pcall(M.plan, tm, rawget(view, "_mp_wheel_page") or 1, pad,
      places_table())
    if ok then
      plan = p
    else
      log.error("wheel plan failed: %s", tostring(p))
    end
  end
  if not plan then return with_locks(store, names, original, view, ...) end

  rawset(view, "_mp_wheel_page", plan.page)
  by_type[level] = plan.items
  local ok, r = pcall(with_locks, store, names, original, view, ...)
  by_type[level] = tm
  if not ok then
    -- The real list is back; the game's own error goes on to the caller.
    log.error("wheel show failed: %s", tostring(r))
    error(r, 0)
  end
  -- A show that deselected the tower (a refused plot) is hiding: no arrow.
  if plan.pages > 1 and not view.hidden and gg.selected_entity == e then
    local aok, err = pcall(add_arrow, view)
    if not aok then log.error("wheel arrow failed: %s", tostring(err)) end
  end
  local where = tostring(e.tower.type) .. "/" .. tostring(level)
  local noted = rawget(view, "_mp_wheel_noted")
  if type(noted) ~= "table" then
    noted = {}
    rawset(view, "_mp_wheel_noted", noted)
  end
  if plan.pages > 1 or not noted[where] then
    noted[where] = true
    log.info("%s page %d/%d pad=%d", where, plan.page, plan.pages, pad)
  end
  return r
end

-- Next page (wraps), shown with the menu's own show.
function M.flip(view)
  rawset(view, "_mp_wheel_page", (rawget(view, "_mp_wheel_page") or 1) + 1)
  view:show()
end

-- The wrapped TowerMenu:hide: the next show starts on page 1.
function M.hide(view, original, ...)
  rawset(view, "_mp_wheel_key", nil)
  return original(view, ...)
end

-- Wraps the current level's TowerMenu once (a new level or a restart makes
-- a new one, game_gui.lua:459). Never throws. Called every frame.
function M.update()
  if classic() then return end
  local gg = game_gui()
  local tmv = gg and gg.towermenu
  if type(tmv) ~= "table" or rawget(tmv, "_mp_wheel_show") then return end
  if type(tmv.show) ~= "function" or type(tmv.hide) ~= "function" then return end
  local show, hide = tmv.show, tmv.hide
  rawset(tmv, "_mp_wheel_show", show)
  rawset(tmv, "_mp_wheel_hide", hide)
  rawset(tmv, "show", function(self, ...) return M.show(self, show, ...) end)
  rawset(tmv, "hide", function(self, ...) return M.hide(self, hide, ...) end)
  log.debug("tower wheel paging on")
end

return M
