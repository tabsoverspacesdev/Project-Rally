-- ui/vote_card.lua: the vote card for restart, call wave early and quit (TASK-327b)
--
-- Design: docs/design/synced-restart.md V1-V5 and V9. The owner's rule
-- (2026-12-17): these three actions are team votes. A small card at the top
-- centre asks every player to accept or decline; the host judges, keeps the
-- 10 s timer and sends vote_state; the action runs once enough players said
-- yes. The game never pauses for a vote.
--
-- Entry points (game_hooks' go_to_map and wave trigger, a restart_game hook,
-- the init.lua hotkey, coop/commands) call M.request(action, args):
--   "run"   nobody to ask (not connected, or no peer): run the action now;
--   "sent"  vote_start went to the host; do NOT run the action;
--   "busy"  a vote is open or on its way; its card is already up;
--   "error" unknown action, bad args or no sender (logged).
-- The network side sets the sender with M.set_sender(fn(kind, body)), where
-- kind is "vote_start" {action, args}, "vote_cast" {vote_id, yes} or
-- "vote_cancel" {vote_id}, and hands every host vote_state to
-- M.on_vote_state(st). M.close() takes the card down at once (V8 reset).
--
-- Look (TASK-714, the owner's pick): the pause view's own wood and iron
-- (options_bg_notxt, PauseView, game_gui.lua:3863; each game's art, so KR1,
-- Frontiers and Origins each get theirs) as a compact dialog. The frame is
-- drawn at one scale, CARD_W wide, never stretched, and cut into two strips
-- by KUI clip views (the victory view's own trick, game_gui.lua:4319): its
-- top (iron frame, corner pieces, header plate) and its bottom (the rim).
-- The title (LEAVE LEVEL?) sits on the header plate where PauseView puts
-- OPTIONS, in the hero name look (font hero_name_label_kr1, shaders p_bands,
-- p_outline, p_drop_shadow); a locale whose font lacks one of its glyphs
-- (Font:hasGlyphs) gets the pause header's "h" font, which the game maps per
-- language. The body ("Host wants to leave for the map") and the tally and
-- countdown row are PauseView's own label look (GGOptionsLabel: "h", cream,
-- black glow), the buttons its wood GGOptionsButton, centred on the rim.
-- The card is a child of game_gui.layer_gui_top, added after the pause,
-- victory and defeat views, so it shows over them; the game's KWindow draws
-- and updates it (no present hook, no push/pop here) and game_gui:destroy()
-- removes it at level exit or restart.
--
-- Where it sits (GUI units, the same at 640x480 and 1080p; only sw differs),
-- re-checked every frame so it never covers other UI (M.place):
--   victory or defeat view up: under it at y END_Y (victory's lowest button
--     ends near 563, defeat's view near 521); the endless defeat view's Quit
--     ends near 631, so there it sits at ENDLESS_END_Y;
--   pause view up: top centre at y 10 (the pause panel starts near 181, 131
--     at the start of its slide in); the HUD under the overlay doesn't count;
--   in play: top centre at y 10, moved straight down below any wave flag,
--     achievement banner, tower menu, tower tooltip, notification or co-op
--     label (WAITING FOR ALL PLAYERS TO LOAD, RESUMING IN n) it would cover
--     (level 1's flag sits at top centre).
--
-- The vote counter (TASK-374, the owner's request): call wave, quit and
-- (w26b-04, one layout for every vote) restart votes show "VOTE 1/2"
-- (players for it / players in the game; the starter counts
-- as one) in the hero name look of the hero room (HeroNameLabel,
-- all-desktop/screen_map.lua:4698-4775: font alias hero_name_label_kr1, the
-- same ObelixPro as the loader's "h", and the shaders p_bands, p_outline,
-- p_glow, p_drop_shadow with map_data's default hero colours,
-- kr1-desktop/data/map_data.lua:28-46). It is a GGShaderLabel on
-- layer_gui_top, over the card, and goes up live with each vote_state. Where:
--   call wave: centred just above the HUD's next wave button (the skull,
--     game_gui.next_wave_button, bottom right, game_gui.lua:3345-3349);
--   quit: above the Quit (or victory Continue) button of the pause, defeat
--     or victory view on screen; with none up, above the skull too;
--   restart: the same, above that view's Restart (endless: Try again).
-- For those votes the card, without its tally row, shows while the vote
-- is open to the starter (Cancel) and to a player who still has to answer
-- (Yes / No); once answered, the counter alone. The counter shows the final
-- count for RESULT_SECONDS, then goes. ObelixPro
-- has every glyph the counter uses (V O T E, digits, "/", checked in the
-- font's cmap); if a locale's font lacks one (Font:hasGlyphs), that vote
-- keeps the full card and the error is logged, never a stand-in drawing.

local M = {}

local log = require("mod.logger").get("VOTE_UI")

M.VOTE_SECONDS = 10       -- V2: the host's timer; seconds_left is clamped to it
M.RESULT_SECONDS = 1      -- V4: "Yes" / "Not this time" stays up this long
M.PENDING_SECONDS = 2     -- a vote_start with no vote_state back is dropped
M.PASS_TEXT = "Yes"
M.FAIL_TEXT = "Not this time"
M.CANCEL_TEXT = "Cancel"

-- V4 wording. Others see "Host wants to <what>" (or "P<n> ..."), the starter
-- "You want to ...". The title goes on the header plate (TASK-714).
M.ACTIONS = {
  call_wave = { what = "call the next wave early", yes = "Call it", no = "Not yet",
    title = "CALL WAVE EARLY?" },
  restart = { what = "restart the level", yes = "Restart", no = "No",
    title = "RESTART LEVEL?" },
  quit = { what = "leave for the map", yes = "Leave", no = "Stay", title = "LEAVE LEVEL?" },
}
M.HOST_PID = 1                  -- the host is player 1 (mod/net/transport.lua:137)

-- Every character the titles use, for the title font's glyph check.
M.TITLE_GLYPHS = (function()
  local seen, out = {}, {}
  for _, key in ipairs({ "call_wave", "restart", "quit" }) do
    for ch in M.ACTIONS[key].title:gmatch(".") do
      if not seen[ch] then seen[ch], out[#out + 1] = true, ch end
    end
  end
  return table.concat(out)
end)()

local RESULTS = { open = true, pass = true, fail = true, closed = true }
local MAX_IDS = 64              -- ids read from one vote_state list
local MAX_NEED = 64
local MAX_ID_LEN = 32           -- string vote ids
local MAX_CHILDREN = 64         -- children read when sizing a game view
local INFO_PER_LEVEL = 8        -- host-driven info lines a level (start + end of 4)

-- Card units are the level GUI's (1024x768 reference height).
local CARD_W, CARD_H = 340, 100
local CARD_Y = 10               -- top centre, clear of the pause view (top ~181)
local END_Y = 588               -- under the victory / defeat view, above the bottom HUD
-- Endless defeat: its Quit button rests at y 570 with anchor y 0 and is
-- 205x86 fullhd (61.2 here), so it ends at 631.2; the bottom HUD's centre
-- piece starts at 740 (bg_bottom_center, 40 fullhd high).
local ENDLESS_END_Y = 638
local HUD_LABEL_KEYS = { "waiting", "resume" }
local GAP = 6                   -- space kept to anything the card steps around
local MAX_STEPS = 8             -- moves down past things at the top, at most
local MAX_Y = 768 - CARD_H - 76 -- never into the bottom HUD (powers, unit panel)
local BANNER_TOP = 10           -- AchievementBanner's resting top (game_gui.lua)
-- The wood (TASK-714). Cut lines are fractions of the frame's height (the
-- same layout in all three games, 720x570 fullhd): the top strip ends at
-- 160 px, under KR1's corner pieces (125) and Origins' corner vines (155);
-- the bottom strip ends at 545 px, under the rim and its shadow (KR1 535,
-- Origins 532). At CARD_W the plate ends near y 44 and the rim starts
-- near 87.
local WOOD_IMAGE = "options_bg_notxt"
local WOOD_TOP_END = 160 / 570
local WOOD_BOTTOM_END = 545 / 570
-- PauseView's header (GGPanelHeader 170x32 at (172, 30), 16 higher in
-- Origins, game_gui.lua:3865-3867) in the frame's own 512-wide units; the
-- title gets the plate's dark face (about 181 wide) less a little.
local WOOD_UNITS_W = 512
local HEADER_Y, HEADER_Y_KR3, HEADER_H = 30, 14, 32
local TITLE_UNITS_W = 176
local PAD_X = 24                -- the wood's face starts 18 in
local LINE_Y, LINE_H = 43, 13   -- the body line, under the plate
local ROW_Y, ROW_H = 57, 9      -- the tally (left) and countdown (right), above the buttons
local BUTTON_Y = 83             -- button centre on the rim (GGButton anchors at its centre)
local BUTTON_DX = 70            -- yes / no centres sit this far left / right
local BUTTON_SCALE = 0.6        -- options button 138x54 -> 83x32
local RESULT_Y, RESULT_H = 56, 28
-- PauseView's labels (GGOptionsLabel, all-desktop/gg_views_custom.lua: font
-- "h", 233,233,178, a black p_glow 1.8 * rs; rs = GGLabel ref_h / REF_H is 1
-- in a level, game_gui.lua:453, all/constants.lua:7). Cream on the woods is
-- 10.3:1 (KR1 #3A3022) to 12.1:1 (Origins #28261C).
local TEXT_FONT = "h"
local LINE_SIZE, ROW_SIZE, RESULT_SIZE = 13, 11, 16
local TEXT_COLOR = { 233, 233, 178, 255 }
local TEXT_SHADERS = { "p_glow" }
local TEXT_SHADER_ARGS = { { glow_color = { 0, 0, 0, 1 }, thickness = 1.8 } }
local TEXT_MARGIN = 3
-- The title: the hero name look (as the counter, minus the glow, the
-- owner's list); "h" when the hero font lacks a glyph.
local TITLE_FONT, TITLE_FALLBACK_FONT, TITLE_SIZE = "hero_name_label_kr1", "h", 16
local TITLE_SHADERS = { "p_bands", "p_outline", "p_drop_shadow" }
local TITLE_MARGIN = 8

-- The counter (TASK-374). Votes shown by it instead of the card's tally.
-- Restart too since w26b-04: every vote has one layout (the chip, no tally
-- row, the countdown centred).
M.COUNTER_ACTIONS = { call_wave = true, quit = true, restart = true }
M.COUNTER_FORMAT = "VOTE %d/%d"
M.COUNTER_GLYPHS = "VOTE 0123456789/"     -- every character the format can print
-- GUI units. ObelixPro at 30: "VOTE 1/2" is 126 wide, "VOTE 10/10" 158, 24 high.
local COUNTER_W, COUNTER_H = 180, 40
local COUNTER_FONT, COUNTER_SIZE = "hero_name_label_kr1", 30
local COUNTER_GAP = 4                     -- between the counter and its button
local COUNTER_EDGE = 6                    -- kept from the screen's edges
local COUNTER_MARGIN = 12                 -- canvas room for outline, glow, shadow
local COUNTER_SHADERS = { "p_bands", "p_outline", "p_glow", "p_drop_shadow" }
local MAX_COUNT = 99                      -- bounds both %d
local SEARCH_DEPTH = 4                    -- victory's Continue: view > v_c > chains > button
-- The end and pause views a quit can come from, front first, and the game
-- words on their quit buttons (game_gui.lua:3920 pause, :4148 defeat, :4300
-- victory's Continue; the endless defeat template's Quit is
-- BUTTON_ENDLESS_QUIT, kr1-desktop/data/kui_templates/game_gui_defeat_view.lua:91).
local QUIT_VIEWS = { "victoryview", "defeatview", "pauseview" }
-- The words per vote whose chip stands on a view button: quit as above;
-- restart on the pause (:3934), defeat (:4137) and victory (:4329)
-- Restart, the endless defeat's BUTTON_ENDLESS_TRYAGAIN (template :114).
local BUTTON_KEYS = {
  quit = { "BUTTON_QUIT", "Quit", "BUTTON_CONTINUE", "BUTTON_ENDLESS_QUIT" },
  restart = { "BUTTON_RESTART", "BUTTON_ENDLESS_TRYAGAIN" },
}

-- map_data's fc(): 0..255 colours to the 0..1 floats shaders take.
local function fc(r, g, b, a)
  return { r / 255, g / 255, b / 255, a / 255 }
end

-- p_drop_shadow's values spelled out (w26b-04). A shader is one object for
-- every label and keeps the last values sent to it; the shader uses its own
-- defaults (0.5, 2, black) only while they are zero. So an empty {} took
-- the last sender's shadow: the Origins pause header's pale 238,232,155
-- (GGPanelHeader, gg_views_custom.lua:413) drew a beige box round the
-- title and counter on whichever side drew that header last. These are
-- the shader's defaults (p_drop_shadow.c) and map_data.lua:300-302's.
M.DROP_SHADOW_ARGS = { shadow_width = 0.5, shadow_height = 2, shadow_color = fc(0, 0, 0, 255) }
local DROP_SHADOW_ARGS = M.DROP_SHADOW_ARGS

-- hero_names_config.default (map_data.lua:28-46; rs = 1 since GGLabel's
-- ref_h is REF_H, gg_views.lua:22; p2 is CJK(0.48, 0.5, ...), Latin 0.48).
local COUNTER_SHADER_ARGS = {
  { margin = 0, p1 = 0, p2 = 0.48, c1 = fc(0, 0, 0, 255), c2 = fc(255, 183, 95, 255),
    c3 = fc(255, 98, 0, 255) },
  { thickness = 2.5, outline_color = fc(88, 19, 0, 255) },
  { thickness = 1.5, glow_color = fc(88, 19, 0, 255) },
  DROP_SHADOW_ARGS,
}
-- The title's: the same bands and outline, then the drop shadow.
local TITLE_SHADER_ARGS = { COUNTER_SHADER_ARGS[1], COUNTER_SHADER_ARGS[2], DROP_SHADOW_ARGS }

M._card = nil       -- root KView while its layer lives
M._layer = nil      -- the layer_gui_top it hangs on
M._parts = nil      -- {strips, woods, title, line, tally, timer, result, yes, no, cancel}
M._counter = nil    -- the counter label on the same layer, nil if it can't show
M._vote = nil       -- {id, action, by, need, yes_n, no_n, secs, result, mine, cast}
M._pending = nil    -- {action, at} after a vote_start, until vote_state
M._result_left = 0  -- seconds the pass/fail text stays up
M._last_done = nil  -- id of the last vote that closed, its late states ignored
M._send = nil
M._last_err = nil
M._info_left = INFO_PER_LEVEL   -- host-driven info lines left this level (note)

local function get_game_gui()
  return package.loaded["all-desktop.game_gui"] or package.loaded["game_gui"]
end

local function transport()
  local tr = package.loaded["mod.net.transport"]
  return type(tr) == "table" and tr or nil
end

local function local_pid()
  local tr = transport()
  local pid = tr and type(tr.get_player_id) == "function" and tr.get_player_id()
  return type(pid) == "number" and pid >= 1 and pid or nil
end

-- Other players in the session; 0 when not connected.
local function peer_count()
  local tr = transport()
  if not tr or type(tr.is_connected) ~= "function" or not tr.is_connected() then return 0 end
  if type(tr.get_player_count) ~= "function" then return 0 end
  local n = tr.get_player_count()
  return type(n) == "number" and n or 0
end

local function finite(x)
  return type(x) == "number" and x == x and x ~= math.huge and x ~= -math.huge
end

-- Players in the game, self included: lockstep's connected set, the one
-- mod/net/vote.lua counts N from (lockstep.lua:1178). Not the transport's
-- peer table, which holds the host itself on the host's side. 0 if unknown.
local function players_in_game()
  local ls = package.loaded["mod.net.lockstep"]
  if type(ls) ~= "table" or type(ls.get_connected_player_count) ~= "function" then return 0 end
  local ok, n = pcall(ls.get_connected_player_count)
  return ok and finite(n) and n or 0
end

-- Wall-clock seconds: love.timer.getTime (Love 0.10.2), else os.time.
local function now()
  local lv = rawget(_G, "love")
  local get = type(lv) == "table" and type(lv.timer) == "table" and lv.timer.getTime
  if type(get) == "function" then
    local ok, t = pcall(get)
    if ok and finite(t) then return t end
  end
  return os.time()
end

local function visible(view)
  return type(view) == "table" and view.hidden == false
end

-- A view's rect in its parent's units from its pos, anchor, size and scale
-- (k, when given, stands in for the scale), plus the scale used.
local function rect_of(view, k)
  local p, s, a, sc = view.pos, view.size, view.anchor, view.scale
  if type(p) ~= "table" or type(s) ~= "table" then return nil end
  local kx, ky = type(sc) == "table" and sc.x or 1, type(sc) == "table" and sc.y or 1
  if k then kx, ky = k, k end
  local ax, ay = type(a) == "table" and a.x or 0, type(a) == "table" and a.y or 0
  local r = { x = p.x - ax * kx, y = p.y - ay * ky, w = s.x * kx, h = s.y * ky }
  for _, n in pairs(r) do
    if not finite(n) then return nil end
  end
  if not finite(kx) or not finite(ky) then return nil end
  return r, kx, ky
end

-- rect_of grown to hold the view's shown direct children, which can sit
-- outside its own size: the tower menu's buttons round the ring, the
-- notification's title above its paper. Nil when nothing has a size.
local function bounds_of(view, k)
  local r, kx, ky = rect_of(view, k)
  if not r then return nil end
  local x0, y0, x1, y1 = math.huge, math.huge, -math.huge, -math.huge
  if r.w > 0 and r.h > 0 then x0, y0, x1, y1 = r.x, r.y, r.x + r.w, r.y + r.h end
  local kids = type(view.children) == "table" and view.children or {}
  for i = 1, math.min(#kids, MAX_CHILDREN) do
    local c = visible(kids[i]) and rect_of(kids[i]) or nil
    if c and c.w > 0 and c.h > 0 then
      x0, y0 = math.min(x0, r.x + c.x * kx), math.min(y0, r.y + c.y * ky)
      x1, y1 = math.max(x1, r.x + (c.x + c.w) * kx), math.max(y1, r.y + (c.y + c.h) * ky)
    end
  end
  if not (x1 > x0 and y1 > y0) then return nil end
  return { x = x0, y = y0, w = x1 - x0, h = y1 - y0 }
end

-- True when r comes within GAP of the card placed at (x, y).
local function covers(r, x, y)
  return r.x < x + CARD_W + GAP and r.x + r.w + GAP > x
    and r.y < y + CARD_H + GAP and r.y + r.h + GAP > y
end

-- Things on the play field the card must step around: the wave flags and
-- the achievement banner (both in layer_gui_game, game_gui.lua:1224, 1582).
local function play_obstacles(gg)
  local list = {}
  local flags = type(gg.wave_flags) == "table" and gg.wave_flags or {}
  for _, wf in pairs(flags) do
    if visible(wf) then list[#list + 1] = rect_of(wf) end
  end
  local banner = gg.achievement_banner
  if visible(banner) then
    local r = rect_of(banner)
    if r then
      r.y = BANNER_TOP          -- where its slide in ends, so the card moves once
      list[#list + 1] = r
    end
  end
  -- The tower menu ring and its buttons, centred on the tower; it pops in
  -- from scale 0.6 to 1 (game_gui.lua:6675-6690), so it counts at 1.
  if visible(gg.towermenu) then list[#list + 1] = bounds_of(gg.towermenu, 1) end
  -- The tower tooltip, above the tower or under it near the top (:7303-7309).
  if visible(gg.towertooltip) then list[#list + 1] = bounds_of(gg.towertooltip) end
  -- A notification (new enemy, tower, power, tip), centred with its title on
  -- top (:534, :5372-5399, :5509); in co-op it shows without pausing.
  if visible(gg.notiview) then list[#list + 1] = bounds_of(gg.notiview) end
  -- The co-op labels on the level window, same units (mod/coop/hud_label:
  -- WAITING FOR ALL PLAYERS TO LOAD at 0.3 sh, RESUMING IN n at 0.5 sh).
  local hl = package.loaded["mod.coop.hud_label"]
  if type(hl) == "table" and type(hl.label) == "function" then
    for _, key in ipairs(HUD_LABEL_KEYS) do
      local lbl = hl.label(key)
      if visible(lbl) and lbl.parent ~= nil then list[#list + 1] = rect_of(lbl) end
    end
  end
  return list
end

-- The endless mode defeat view (kui template game_gui_defeat_view, used when
-- level_mode is GAME_MODE_ENDLESS, game_gui.lua:545) reaches lower.
local function endless(gg)
  local store = type(gg.game) == "table" and gg.game.store
  local mode = rawget(_G, "GAME_MODE_ENDLESS")
  return type(store) == "table" and mode ~= nil and store.level_mode == mode
end

-- The card's top left in layer_gui_top units for the screen now up.
function M.place(gg)
  local sw = type(gg.sw) == "number" and gg.sw or 1024
  local x = math.floor((sw - CARD_W) / 2)
  if visible(gg.defeatview) and endless(gg) then return x, ENDLESS_END_Y end
  if visible(gg.victoryview) or visible(gg.defeatview) then return x, END_Y end
  if visible(gg.pauseview) then return x, CARD_Y end
  local obstacles = play_obstacles(gg)
  local y = CARD_Y
  for _ = 1, MAX_STEPS do
    local below = nil
    for _, r in ipairs(obstacles) do
      if covers(r, x, y) then below = math.max(below or 0, r.y + r.h + GAP) end
    end
    if not below then return x, y end
    y = math.min(below, MAX_Y)
  end
  return x, y
end

-- "VOTE 1/2": players for it (yes_n others plus the starter) out of the
-- players in the game (never fewer than those for it).
function M.counter_text(yes_n, players)
  local yes = math.min(MAX_COUNT, math.max(0, math.floor(yes_n)) + 1)
  local all = math.min(MAX_COUNT, math.max(yes, math.floor(players)))
  return string.format(M.COUNTER_FORMAT, yes, all)
end

-- The characters of text the font has no glyph for ("" when all are
-- there), or nil when the font can't be asked (Font:hasGlyphs, Love 0.9+).
function M.missing_glyphs(font, text)
  if font == nil or type(text) ~= "string" then return nil end
  local missing = {}
  for ch in text:gmatch(".") do
    local ok, has = pcall(function() return font:hasGlyphs(ch) end)
    if not ok then return nil end
    if has == false then missing[#missing + 1] = ch end
  end
  return table.concat(missing)
end

-- The top centre of a shown view in layer units (the game's view_to_view
-- walks pos, anchor and scale up to the window and back down).
local function top_centre(v, layer)
  if not visible(v) or type(v.view_to_view) ~= "function" or type(v.size) ~= "table" then
    return nil
  end
  local ok, x, y = pcall(v.view_to_view, v, v.size.x / 2, 0, layer)
  if ok and finite(x) and finite(y) then return x, y end
  return nil
end

-- The game's words on keys' buttons, in the player's language.
local function button_words(keys)
  local words, tr = {}, rawget(_G, "_")
  for _, key in ipairs(keys) do
    if type(tr) == "function" then
      local ok, w = pcall(tr, key)
      if ok and type(w) == "string" and w ~= "" then words[w] = true end
    end
    words[key] = true
  end
  return words
end

-- The first shown button under view whose label reads one of words.
local function find_button(view, words, depth)
  local kids = type(view.children) == "table" and view.children or {}
  for i = 1, math.min(#kids, MAX_CHILDREN) do
    local c = kids[i]
    if visible(c) then
      local lbl = type(c.label) == "table" and c.label or nil
      if lbl and type(lbl.text) == "string" and words[lbl.text] then return c end
      if depth > 1 then
        local found = find_button(c, words, depth - 1)
        if found then return found end
      end
    end
  end
  return nil
end

-- The counter's centre x and bottom y in layer units for action, or nil:
-- above the Quit / Continue button on screen for a quit, the Restart / Try
-- again button for a restart, else above the HUD's next wave button; kept
-- COUNTER_EDGE inside the screen.
function M.counter_place(gg, action, layer)
  local x, y
  local keys = BUTTON_KEYS[action]
  if keys then
    local words = button_words(keys)
    for _, key in ipairs(QUIT_VIEWS) do
      local v = gg[key]
      local b = visible(v) and find_button(v, words, SEARCH_DEPTH) or nil
      if b then x, y = top_centre(b, layer) end
      if x then break end
    end
  end
  if not x then x, y = top_centre(gg.next_wave_button, layer) end
  if not x then return nil end
  local sw = type(gg.sw) == "number" and gg.sw or 1024
  local half = COUNTER_W / 2
  x = math.max(half + COUNTER_EDGE, math.min(sw - half - COUNTER_EDGE, x))
  y = math.max(COUNTER_H + COUNTER_EDGE, y - COUNTER_GAP)
  return math.floor(x), math.floor(y)
end

local function send(kind, body)
  local fn = M._send
  if type(fn) ~= "function" then
    local ls = package.loaded["mod.net.lockstep"]
    fn = type(ls) == "table" and ls.send_vote or nil
  end
  if type(fn) ~= "function" then
    log.error("[VOTE_UI] no vote sender, %s not sent", kind)
    return false
  end
  local ok, err = pcall(fn, kind, body)
  if not ok then
    log.error("[VOTE_UI] %s send failed: %s", kind, tostring(err))
    return false
  end
  return true
end

function M.set_sender(fn)
  M._send = fn
end

-- Drops a vote_start that got no vote_state back within PENDING_SECONDS of
-- wall time (the host dropped it: retry wait, spam, a vote already open).
local function expire_pending()
  local p = M._pending
  if not p then return end
  local age = now() - p.at
  if age >= M.PENDING_SECONDS or age < 0 then
    log.debug("[VOTE_UI] no answer to vote_start %s", tostring(p.action))
    M._pending = nil
  end
end

-- The level the card was built on is gone (game_gui:destroy at level exit
-- or restart drops layer_gui_top with every KView field, game_gui.lua:821,
-- screen_utils.lua:32; a new level builds a new one): its vote and card
-- go with it, so a vote left open there never reads "busy" on the next
-- level or comes back up on it. Net side: lockstep's vote.reset("level
-- entry") only clears the host's judge, not this card.
local function drop_dead_level()
  if not M._layer then return end
  local gg = get_game_gui()
  local layer = gg and gg.layer_gui_top or nil
  if layer == M._layer then return end
  if M._vote or M._pending then log.debug("[VOTE_UI] level gone: its vote dropped") end
  if M._vote then M._last_done = M._vote.id end
  M._card, M._layer, M._parts, M._counter = nil, nil, nil, nil
  M._vote, M._pending, M._result_left = nil, nil, 0
end

-- True while a vote is open or a vote_start waits for its answer.
function M.is_open()
  drop_dead_level()
  expire_pending()
  return M._pending ~= nil or (M._vote ~= nil and M._vote.result == "open")
end

function M.line_text(action, by, mine)
  local a = M.ACTIONS[action]
  if not a then return "" end
  if mine then return "You want to " .. a.what end
  if by == M.HOST_PID then return "Host wants to " .. a.what end
  return string.format("P%d wants to %s", by, a.what)
end

function M.tally_text(yes_n, no_n, need)
  local s = string.format("Yes %d of %d needed", yes_n, need)
  -- need = ceil(N / 2) is 2 or more exactly when N >= 3 (V2, V4).
  if need >= 2 then s = s .. string.format(", No %d", no_n) end
  return s
end

function M.timer_text(secs)
  return string.format("%d s", math.max(0, math.ceil(secs - 1e-6)))
end

-- A one-line GGShaderLabel on the card; clicks pass to the card.
local function shader_label(card, x, y, w, h, font, size)
  local V = require("klua.vector")
  local lbl = rawget(_G, "GGShaderLabel"):new(V.v(w, h))
  lbl.pos = V.v(x, y)
  lbl.font_name = font
  lbl.font_size = size
  lbl.vertical_align = "middle"
  lbl.fit_lines = 1
  lbl.text = ""
  lbl.propagate_on_click = true
  lbl.propagate_on_down = true
  lbl.propagate_on_up = true
  card:add_child(lbl)
  return lbl
end

-- Text on the wood in PauseView's label look.
local function new_label(card, x, y, w, h, size, align)
  local lbl = shader_label(card, x, y, w, h, TEXT_FONT, size)
  lbl.colors.text = { TEXT_COLOR[1], TEXT_COLOR[2], TEXT_COLOR[3], TEXT_COLOR[4] }
  lbl.shaders = TEXT_SHADERS
  lbl.shader_args = TEXT_SHADER_ARGS
  lbl.shader_margin = TEXT_MARGIN
  lbl.text_align = align
  return lbl
end

-- The title's font: the hero name face when it has every glyph the titles
-- use, else the pause header's "h" (font_db maps it per language). A font
-- that can't be asked counts as lacking.
local function title_font()
  local F = package.loaded["klove.font_db"]
  local font = nil
  if type(F) == "table" and type(F.f) == "function" then
    local ok, f = pcall(F.f, F, TITLE_FONT, TITLE_SIZE)
    font = ok and f or nil
  end
  local missing = M.missing_glyphs(font, M.TITLE_GLYPHS)
  if missing == "" then return TITLE_FONT end
  log.info("[VOTE_UI] font %s lacks %q: titles in %s", TITLE_FONT,
    tostring(missing or "(no font)"), TITLE_FALLBACK_FONT)
  return TITLE_FALLBACK_FONT
end

-- The title on the header plate, where PauseView puts its header (16
-- higher in Origins, as the game does: IS_KR3 / KR_GAME "kr3").
local function new_title(card)
  local k = CARD_W / WOOD_UNITS_W
  local kr3 = rawget(_G, "IS_KR3") == true or rawget(_G, "KR_GAME") == "kr3"
  local w, h = TITLE_UNITS_W * k, HEADER_H * k
  local y = (kr3 and HEADER_Y_KR3 or HEADER_Y) * k
  local lbl = shader_label(card, math.floor((CARD_W - w) / 2), y, w, h, title_font(), TITLE_SIZE)
  lbl.id = "mp_vote_title"
  lbl.colors.text = { 255, 255, 255, 255 }
  lbl.shaders = TITLE_SHADERS
  lbl.shader_args = TITLE_SHADER_ARGS
  lbl.shader_margin = TITLE_MARGIN
  lbl.text_align = "center"
  return lbl
end

-- The wood: two clip strips of options_bg_notxt at one scale (CARD_W
-- wide), the frame's top down to WOOD_TOP_END and, under it to the card's
-- bottom, the frame's part that ends at WOOD_BOTTOM_END. Returns the strips
-- and the two images, or nil when the frame has no size.
local function build_wood(card)
  local V = require("klua.vector")
  local strips, woods, cut = {}, {}, nil
  for i = 1, 2 do
    local wood = rawget(_G, "KImageView"):new(WOOD_IMAGE)
    local fw, fh = wood.size and wood.size.x, wood.size and wood.size.y
    if not (finite(fw) and finite(fh) and fw > 0 and fh > 0) then
      log.error("[VOTE_UI] %s has no size: the card has no wood", WOOD_IMAGE)
      return nil
    end
    local k = CARD_W / fw
    wood.scale = V.v(k, k)
    wood.propagate_on_click = true
    cut = cut or math.min(CARD_H, math.floor(WOOD_TOP_END * fh * k + 0.5))
    local top = i == 1 and 0 or cut
    local strip = rawget(_G, "KView"):new(V.v(CARD_W, i == 1 and cut or CARD_H - cut))
    strip.pos = V.v(0, top)
    strip.clip = true
    strip.propagate_on_click = true
    wood.pos = V.v(0, i == 1 and 0 or CARD_H - WOOD_BOTTOM_END * fh * k - top)
    strip:add_child(wood)
    card:add_child(strip)
    strips[i], woods[i] = strip, wood
  end
  return strips, woods
end

-- The countdown: right of the tally, or centred on its row when the tally
-- is hidden (counter votes). An alignment change needs a redraw (the
-- canvases, as GGButton:on_enter does, all/gg_views.lua:451).
local function align_timer(timer, alone)
  local align = alone and "center" or "right"
  if timer.text_align ~= align then
    timer.text_align = align
    timer.canvases_drawn = nil
  end
end

local function new_button(card, x, on_click)
  local V = require("klua.vector")
  local b = rawget(_G, "GGOptionsButton"):new("")
  b.scale = V.v(BUTTON_SCALE, BUTTON_SCALE)
  b.pos = V.v(x, BUTTON_Y)
  b.on_click = function()
    local ok, err = pcall(on_click)
    if not ok then log.error("[VOTE_UI] button failed: %s", tostring(err)) end
  end
  card:add_child(b)
  return b
end

local function set_button(b, text, shown)
  b.hidden = not shown
  if shown and b.label then b.label.text = text end
end

local function set_enabled(b, on)
  if on and b:is_disabled() then
    b:enable()
  elseif not on and not b:is_disabled() then
    b:disable()
  end
end

local function hide_card()
  if M._card then M._card.hidden = true end
  if M._counter then M._counter.hidden = true end
end

-- True when this vote shows on the counter (TASK-374) and the counter can.
local function uses_counter(action)
  return M.COUNTER_ACTIONS[action] == true and M._counter ~= nil
end

-- The vote is over on this side: card down, its late states ignored.
local function finish()
  if M._vote then M._last_done = M._vote.id end
  M._vote, M._result_left = nil, 0
  hide_card()
end

local function cast(yes)
  local vote = M._vote
  if not vote or vote.result ~= "open" or vote.mine or vote.cast then return end
  if not send("vote_cast", { vote_id = vote.id, yes = yes }) then return end
  vote.cast = true
  log.info("[VOTE_UI] cast %s on %s", yes and "yes" or "no", vote.action)
  if M._parts then
    set_enabled(M._parts.yes, false)
    set_enabled(M._parts.no, false)
  end
  -- Answered: nothing left to press, the counter carries the vote.
  if uses_counter(vote.action) and M._card then M._card.hidden = true end
end

local function cancel()
  local vote = M._vote
  if not vote or vote.result ~= "open" or not vote.mine or vote.cancelled then return end
  if not send("vote_cancel", { vote_id = vote.id }) then return end
  vote.cancelled = true
  log.info("[VOTE_UI] cancel %s", vote.action)
  if M._parts then set_enabled(M._parts.cancel, false) end
end

-- Puts a shown card where it covers nothing (M.place) on its own layer.
local function move_card()
  local card, gg = M._card, get_game_gui()
  if not card or card.hidden or not gg or card.parent ~= gg.layer_gui_top then return end
  local x, y = M.place(gg)
  card.pos.x, card.pos.y = x, y
end

-- Puts a shown counter above its button (M.counter_place); with no button
-- to stand on this frame it hides until there is one.
local function move_counter()
  local lbl, gg, vote = M._counter, get_game_gui(), M._vote
  if not lbl or not vote or not uses_counter(vote.action) then return end
  if not gg or lbl.parent ~= gg.layer_gui_top then return end
  local x, y = M.counter_place(gg, vote.action, lbl.parent)
  lbl.hidden = x == nil
  if x then lbl.pos.x, lbl.pos.y = x, y end
end

local function tick(dt)
  if not finite(dt) or dt < 0 then return end
  move_card()
  move_counter()
  expire_pending()
  local vote = M._vote
  if not vote then return end
  if vote.result == "open" then
    vote.secs = math.max(0, vote.secs - dt)
    if M._parts then M._parts.timer.text = M.timer_text(vote.secs) end
  elseif M._result_left > 0 then
    M._result_left = M._result_left - dt
    if M._result_left <= 0 then finish() end
  end
end

-- The counter label on layer (after the card, so it draws over it), or nil
-- when the game has no GGShaderLabel or the font lacks a glyph it needs;
-- those votes then keep the full card.
local function build_counter(layer)
  local V = require("klua.vector")
  local GGShaderLabel = rawget(_G, "GGShaderLabel")
  if not GGShaderLabel then
    log.error("[VOTE_UI] no GGShaderLabel: votes keep the card")
    return nil
  end
  local F = package.loaded["klove.font_db"]
  local font = nil
  if type(F) == "table" and type(F.f) == "function" then
    local ok, f = pcall(F.f, F, COUNTER_FONT, COUNTER_SIZE)
    font = ok and f or nil
  end
  local missing = M.missing_glyphs(font, M.COUNTER_GLYPHS)
  if missing and missing ~= "" then
    log.error("[VOTE_UI] font %s lacks %q: votes keep the card", COUNTER_FONT, missing)
    return nil
  end
  local lbl = GGShaderLabel:new(V.v(COUNTER_W, COUNTER_H))
  lbl.id = "mp_vote_counter"
  lbl.font_name = COUNTER_FONT
  lbl.font_size = COUNTER_SIZE
  lbl.fit_lines = 1
  lbl.text_align = "center"
  lbl.vertical_align = "middle"
  lbl.colors.text = { 255, 255, 255, 255 }
  lbl.shaders = COUNTER_SHADERS
  lbl.shader_args = COUNTER_SHADER_ARGS
  lbl.shader_margin = COUNTER_MARGIN
  lbl.anchor = V.v(COUNTER_W / 2, COUNTER_H)   -- placed by its bottom centre
  lbl.text = ""
  lbl.hidden = true
  lbl.propagate_on_click = true
  lbl.propagate_on_down = true
  lbl.propagate_on_up = true
  -- Hover passes through to what is under it (a wave flag's tooltip): the
  -- KWindow hover pick skips views that propagate enter (kui.lua:1513-1515).
  lbl.propagate_on_enter = true
  layer:add_child(lbl)
  return lbl
end

local function build_card(layer, sw)
  local V = require("klua.vector")
  local card = rawget(_G, "KView"):new(V.v(CARD_W, CARD_H))
  card.id = "mp_vote_card"
  card.pos = V.v(math.floor((sw - CARD_W) / 2), CARD_Y)
  card.hidden = true
  -- A press, release or click anywhere on the card stops here, never
  -- reaching a tower, path or flag under it (KWindow walks hits front to
  -- back until a view that doesn't propagate, kui.lua:1265-1288, 1337-1367;
  -- the wood and labels pass to the card). Hidden, it takes nothing
  -- (KView:hit_all skips hidden children, kui.lua:968).
  card.propagate_on_down = false
  card.propagate_on_up = false
  card.propagate_on_click = false
  card.propagate_on_scroll = false
  local p = {}
  p.strips, p.woods = build_wood(card)
  local inner = CARD_W - 2 * PAD_X
  p.title = new_title(card)
  p.line = new_label(card, PAD_X, LINE_Y, inner, LINE_H, LINE_SIZE, "center")
  -- The tally takes the row's left; the countdown spans the row (right
  -- aligned, or centred alone), so either can show without the other.
  p.tally = new_label(card, PAD_X, ROW_Y, inner / 2, ROW_H, ROW_SIZE, "left")
  p.timer = new_label(card, PAD_X, ROW_Y, inner, ROW_H, ROW_SIZE, "right")
  p.result = new_label(card, PAD_X, RESULT_Y, inner, RESULT_H, RESULT_SIZE, "center")
  p.yes = new_button(card, CARD_W / 2 - BUTTON_DX, function() cast(true) end)
  p.no = new_button(card, CARD_W / 2 + BUTTON_DX, function() cast(false) end)
  p.cancel = new_button(card, CARD_W / 2, cancel)
  local class_update = card.update
  card.update = function(this, dt)
    if class_update then class_update(this, dt) end
    local ok, err = pcall(tick, dt)
    if not ok and tostring(err) ~= M._last_err then
      M._last_err = tostring(err)
      log.error("[VOTE_UI] update failed: %s", M._last_err)
    end
  end
  layer:add_child(card)
  M._card, M._layer, M._parts = card, layer, p
  M._counter = build_counter(layer)
  M._info_left = INFO_PER_LEVEL   -- a new layer is a new level
  log.debug("[VOTE_UI] card built")
  return card
end

-- The card on the current level's top layer; a new layer is a new level.
local function ensure_card()
  local gg = get_game_gui()
  local layer = gg and gg.game and gg.layer_gui_top
  if not layer or type(layer.add_child) ~= "function" then return nil end
  if M._card and M._layer == layer and M._card.parent == layer then return M._card end
  M._card, M._layer, M._parts, M._counter = nil, nil, nil, nil
  return build_card(layer, type(gg.sw) == "number" and gg.sw or 1024)
end

local function draw_vote(vote)
  local card = ensure_card()
  if not card then return end
  local p, a = M._parts, M.ACTIONS[vote.action]
  local open = vote.result == "open"
  p.title.text = a.title
  p.line.text = M.line_text(vote.action, vote.by, vote.mine)
  p.tally.hidden, p.timer.hidden, p.result.hidden = not open, not open, open
  if open then
    p.tally.text = M.tally_text(vote.yes_n, vote.no_n, vote.need)
    p.timer.text = M.timer_text(vote.secs)
    set_button(p.yes, a.yes, not vote.mine)
    set_button(p.no, a.no, not vote.mine)
    set_button(p.cancel, M.CANCEL_TEXT, vote.mine)
    set_enabled(p.yes, not vote.cast)
    set_enabled(p.no, not vote.cast)
    set_enabled(p.cancel, not vote.cancelled)
  else
    p.result.text = vote.result == "pass" and M.PASS_TEXT or M.FAIL_TEXT
    p.yes.hidden, p.no.hidden, p.cancel.hidden = true, true, true
  end
  if uses_counter(vote.action) then
    -- The card while the vote is open and this player still has a button:
    -- the starter's Cancel, the others' Yes / No until they answer. No tally
    -- row (the counter is the tally); the counter for everyone.
    p.tally.hidden = true
    card.hidden = not (open and not vote.cast)
    M._counter.text = M.counter_text(vote.yes_n, players_in_game())
    M._counter.hidden = false
    move_counter()
  else
    card.hidden = false
    if M._counter then M._counter.hidden = true end
  end
  align_timer(p.timer, p.tally.hidden)
  move_card()
end

-- Counts numeric ids in a host list and whether pid is one of them.
local function read_ids(list, pid)
  if type(list) ~= "table" then return nil end
  local n, has = 0, false
  for i = 1, MAX_IDS do
    local id = list[i]
    if id == nil then break end
    if type(id) == "number" then
      n = n + 1
      if id == pid then has = true end
    end
  end
  return n, has
end

local function valid_id(id)
  return finite(id) or (type(id) == "string" and #id > 0 and #id <= MAX_ID_LEN)
end

-- A line about a host vote_state: info only while this level's card is up
-- for the player, and at most INFO_PER_LEVEL of them; the rest go to debug.
-- Info lines also go to the peer's log, so a host flooding vote_state with
-- new ids must not turn each packet into one (S327a-3).
local function note(line)
  local card, counter = M._card, M._counter
  local shown = (card and not card.hidden) or (counter and not counter.hidden)
  if shown and M._info_left > 0 then
    M._info_left = M._info_left - 1
    log.info("%s", line)
  else
    log.debug("%s", line)
  end
end

-- V9 vote_state {vote_id, action, args, by, yes_ids, no_ids, need,
-- seconds_left, result}. Returns the parsed vote or nil.
local function parse_state(st)
  if type(st) ~= "table" or not valid_id(st.vote_id) then return nil end
  if not M.ACTIONS[st.action] or not RESULTS[st.result] then return nil end
  if not finite(st.by) or st.by < 1 or st.by % 1 ~= 0 then return nil end
  if not finite(st.need) or st.need < 1 or st.need > MAX_NEED then
    return nil
  end
  if not finite(st.seconds_left) then return nil end
  local pid = local_pid()
  local yes_n, in_yes = read_ids(st.yes_ids, pid)
  local no_n, in_no = read_ids(st.no_ids, pid)
  if not yes_n or not no_n then return nil end
  return {
    id = st.vote_id, action = st.action, by = st.by, need = math.floor(st.need),
    yes_n = yes_n, no_n = no_n, result = st.result,
    secs = math.min(M.VOTE_SECONDS, math.max(0, st.seconds_left)),
    mine = pid ~= nil and st.by == pid, cast = in_yes or in_no,
  }
end

function M.on_vote_state(st)
  local ok, err = pcall(function()
    drop_dead_level()
    local vote = parse_state(st)
    if not vote then
      log.debug("[VOTE_UI] bad vote_state ignored")
      return
    end
    if vote.id == M._last_done then return end
    local cur = M._vote
    if cur and cur.id ~= vote.id and cur.result == "open" and vote.result ~= "open" then
      return     -- the end of some other vote; the open one stays up
    end
    M._pending = nil
    if vote.result == "closed" then
      if cur and cur.id == vote.id then
        log.debug("[VOTE_UI] %s closed", vote.action)
        finish()
      end
      return
    end
    local line
    if cur and cur.id == vote.id then
      vote.cast = vote.cast or cur.cast
      vote.cancelled = cur.cancelled
    elseif vote.result == "open" then
      line = string.format("[VOTE_UI] card %s by P%d", vote.action, vote.by)
    end
    M._vote = vote
    if vote.result ~= "open" then
      M._result_left = M.RESULT_SECONDS
      line = string.format("[VOTE_UI] %s %s", vote.action, vote.result)
    end
    draw_vote(vote)
    if line then note(line) end
  end)
  if not ok then log.error("[VOTE_UI] vote_state failed: %s", tostring(err)) end
end

function M.request(action, args)
  local a = M.ACTIONS[action]
  if not a then
    log.error("[VOTE_UI] unknown vote action %s", tostring(action))
    return "error"
  end
  local body_args = {}
  if action == "call_wave" then
    local group = type(args) == "table" and args.group or nil
    if not finite(group) then
      log.error("[VOTE_UI] call_wave vote without a group")
      return "error"
    end
    body_args.group = group
  end
  if peer_count() < 1 then return "run" end
  if M.is_open() then
    log.debug("[VOTE_UI] %s while a vote is open", action)
    if M._vote and M._card then draw_vote(M._vote) end   -- the card or counter up again
    return "busy"
  end
  -- Stamped before the send, so an answer that comes back inside the send
  -- finds it, and timed by the wall clock: the card may not exist yet to
  -- tick it (no vote_state has come), and a host drop sends nothing back.
  M._pending = { action = action, at = now() }
  if not send("vote_start", { action = action, args = body_args }) then
    M._pending = nil
    return "error"
  end
  log.info("[VOTE_UI] asked for a %s vote", action)
  return "sent"
end

-- V8: a restart or level change closes any vote on this side at once.
function M.close(reason)
  if M._vote or M._pending then
    log.info("[VOTE_UI] card closed (%s)", tostring(reason or "reset"))
  end
  M._pending = nil
  finish()
end

return M
