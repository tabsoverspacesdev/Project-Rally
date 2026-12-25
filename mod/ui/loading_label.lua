-- ui/loading_label.lua: the loading screen names the co-op level and its
-- difficulty (TASK-110), for example "Level 5 - Veteran".
--
-- A co-op level plays on the host's difficulty whatever player 2's own
-- setting is. The status box is hidden from the frame a level start is
-- queued (TASK-096), so the line goes on the game's own loading screen.
--
-- Source of the value: while a level loads, the director's active item is
-- the loading screen and its queued item is the game, whose store was built
-- from the start's args (all/director.lua:420-424, :470-474, :514). That
-- store.level_difficulty is what the level really plays (TASK-059 writes the
-- host's value into those args). With a comic first, the queued item is the
-- comic and the game is its game_item (:498-512).
--
-- Look: a GGLabel child of the loading screen's own KWindow, in the game's
-- heading font "h" with the gold text and black shadow of the game's
-- end-of-level labels (kr1-desktop/data/kui_templates/game_gui_defeat_view.lua
-- :154-178), centred above the tips panel (screen_loading.lua:94-152). The
-- words are the game's own: _("Level") and LEVEL_SELECT_DIFFICULTY_*.
--
-- Lifetime: the game's KWindow draws and updates the label (no present-hook
-- drawing, no push/pop here). Each loading screen makes a new window
-- (screen_loading:init); the director destroys it with all its children
-- when the level replaces it (director.lua:692, :362; screen_loading:destroy).
-- update() runs every frame (from lobby.update) and looks at each new
-- loading window once.

local M = {}

local log = require("mod.logger").get("LOADING_UI")

-- The game's string keys for difficulties 1 to 3 (kr1-desktop strings
-- en.lua:873, :1109, :951) and for the word "Level" (en.lua:1721).
local DIFFICULTY_KEYS = {
  "LEVEL_SELECT_DIFFICULTY_CASUAL",
  "LEVEL_SELECT_DIFFICULTY_NORMAL",
  "LEVEL_SELECT_DIFFICULTY_VETERAN",
}
local LEVEL_KEY = "Level"
local MAX_LEVEL_IDX = 99                 -- far above KR1's levels; bounds %d

-- Loading window units: height 1080 (screen_loading.ref_h), so 1440 x 1080
-- at 4:3. The bar and tips panel (loading_barBg_0001, 1200 x 202) sit at the
-- bottom centre; the label's bottom edge stays GAP above the panel's top.
local LABEL_W, LABEL_H = 900, 56
local GAP = 16
local BAR_BG_H = 202                     -- used if the bar view is not found
local FONT_NAME, FONT_SIZE = "h", 36
local TEXT_COLOR = { 252, 219, 139, 255 }
local SHADOW_COLOR = { 0, 0, 0, 255 }
local SHADOW_OFFSET = 2

M._window = nil      -- the loading window last looked at
M._label = nil       -- the label on it, if one was made

local function is_whole(v)
  return type(v) == "number" and v == v and v > -math.huge and v < math.huge
    and v == math.floor(v)
end

local function loading_module()
  return package.loaded["screen_loading"] or package.loaded["all-desktop.screen_loading"]
end

local function coop_active()
  local ls = package.loaded["mod.net.lockstep"]
  return type(ls) == "table" and ls.lobby_ready == true
end

-- The store of the level the director is loading, or nil.
local function queued_level_store(director)
  local qi = director.queued_item
  if type(qi) ~= "table" then return nil end
  local game = qi
  if qi.item_name == "comics" then game = qi.game_item end
  if type(game) ~= "table" or game.item_name ~= "game" then return nil end
  local store = game.store
  if type(store) ~= "table" then return nil end
  return store
end

-- The game's word for a key, or nil when the strings don't have it.
local function game_word(key, may_equal_key)
  local tr = rawget(_G, "_")
  if type(tr) ~= "function" then return nil end
  local ok, word = pcall(tr, key)
  if not ok or type(word) ~= "string" or word == "" then return nil end
  if word == key and not may_equal_key then return nil end
  return word
end

-- "Level 5 - Veteran" for a whole level number and a difficulty of 1 to 3,
-- in the player's language; nil for anything else.
function M.text_for(level_idx, difficulty)
  if not (is_whole(level_idx) and level_idx >= 1 and level_idx <= MAX_LEVEL_IDX) then
    return nil
  end
  if not (is_whole(difficulty) and DIFFICULTY_KEYS[difficulty]) then return nil end
  local diff_word = game_word(DIFFICULTY_KEYS[difficulty], false)
  -- "Level" is its own English text, so the lookup may return the key.
  local level_word = game_word(LEVEL_KEY, true)
  if not diff_word or not level_word then return nil end
  return string.format("%s %d - %s", level_word, level_idx, diff_word)
end

-- Window y of the tips panel's top edge (the bar view's top).
local function bar_top(loading, sh)
  local bar = loading.bar
  local view = type(bar) == "table" and bar.parent or nil
  if type(view) == "table" and type(view.pos) == "table" and type(view.anchor) == "table" then
    local top = view.pos.y - view.anchor.y
    if type(top) == "number" and top == top and top > 0 and top < sh then return top end
  end
  return sh - BAR_BG_H
end

local function build_label(loading, window, text)
  local GGLabel = rawget(_G, "GGLabel")
  local V = package.loaded["klua.vector"]
  if not GGLabel or not V then return nil end
  local size = window.size
  local sw, sh = size and size.x, size and size.y
  if type(sw) ~= "number" or type(sh) ~= "number" or sw <= 0 or sh <= 0 then return nil end

  local lbl = GGLabel:new(V.v(LABEL_W, LABEL_H))
  lbl.id = "mp_loading_level_label"
  lbl.text = text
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
  -- Font made at the window's own scale, as the game's screens do
  -- (screen_map.lua:188), so the text is sharp at any window size.
  local scale = window.scale and window.scale.x
  if type(scale) == "number" and scale > 0 and scale < math.huge then
    lbl._font_scale = scale
  end
  lbl.anchor = V.v(LABEL_W / 2, LABEL_H)
  lbl.pos = V.v(sw / 2, bar_top(loading, sh) - GAP)
  lbl.propagate_on_click = true
  lbl.propagate_on_down = true
  lbl.propagate_on_up = true
  window:add_child(lbl)
  return lbl
end

-- Looks at a new loading window once; adds the label when a co-op level
-- with a valid difficulty is loading. Returns a word for the log.
local function decorate(director, loading, window)
  if not coop_active() then return "solo" end
  local store = queued_level_store(director)
  if not store then return "no level" end
  local text = M.text_for(store.level_idx, store.level_difficulty)
  if not text then
    log.info("[LOADING_UI] no label: level %s difficulty %s", tostring(store.level_idx),
      (tostring(store.level_difficulty):sub(1, 20):gsub("%c", " ")))
    return "bad value"
  end
  local lbl = build_label(loading, window, text)
  if not lbl then
    log.error("[LOADING_UI] no label: KUI classes or window size missing")
    return "no kui"
  end
  M._label = lbl
  log.info("[LOADING_UI] shown: level %d difficulty %d", store.level_idx,
    store.level_difficulty)
  return "shown"
end

-- Once a frame. Never throws.
function M.update()
  local ok, err = pcall(function()
    local director = package.loaded["director"]
    local loading = loading_module()
    local window = type(loading) == "table" and loading.window or nil
    if type(director) ~= "table" or director.active_item ~= loading or type(window) ~= "table" then
      -- No loading screen up: its window, and the label with it, are gone.
      M._window, M._label = nil, nil
      return
    end
    if window == M._window then return end
    M._window, M._label = window, nil
    local res = decorate(director, loading, window)
    log.debug("[LOADING_UI] loading screen: %s", res)
  end)
  if not ok then
    log.error("[LOADING_UI] update failed: %s", (tostring(err):sub(1, 160):gsub("%c", " ")))
  end
end

return M
