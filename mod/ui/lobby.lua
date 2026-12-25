-- ui/lobby.lua — Steam P2P multiplayer lobby UI using native game components
--
-- Uses KWindow as container with KImageView panel (options_bg_notxt sprite),
-- GGPanelHeader for title, GGOptionsButton for buttons to match native game style.

local M = {}

-- TASK-380: the MENU's FRIENDS button (TASK-313 friends tab) waits for
-- account linking and Steam friends lists; until then the lobby has no way
-- into the tab. Set true to bring the button back; M.show_friends is kept.
local SHOW_FRIENDS = false

--------------------------------------------------------------------------------
-- State (no dependencies needed)
--------------------------------------------------------------------------------

M.state = "HIDDEN"
M.window = nil        -- KWindow root
M.panel = nil         -- KImageView panel inside window
M.input_lobby_id = ""
M.lobby_id = nil      -- Current lobby ID (when hosting)
M.error_message = nil
M.status_message = nil
M.local_player_id = nil
M.connected_players = {}
M._built_names = {}
M._deps_loaded = false
M._hidden_from_state = nil  -- State before hiding (for persistence)
M._connected_dirty = false  -- True if connected UI needs rebuild on show

-- Ready-up system
M.local_ready = false         -- This player's ready state
M.peer_ready = {}             -- {[pid] = true/false} peer ready states

-- Portrait data for manual drawing (bypasses KUI to avoid KImageView crash)
M._portraits = {}  -- {[pid] = {sprite_name, x, y, scale}}

-- Level countdown (when host starts level and player isn't ready)
M._countdown_active = false
M._countdown_end_time = nil   -- os.clock() when countdown hits 0
M._countdown_level = nil      -- {idx, mode, hero_selections, hero_statuses}
M._countdown_duration = 10    -- seconds

--------------------------------------------------------------------------------
-- Logging (no dependencies)
--------------------------------------------------------------------------------

local logger_log = require("mod.logger").get("LOBBY")
local name_filter = require("mod.net.name_filter")   -- no requires, no state

local function log(fmt, ...)
  pcall(logger_log.info, fmt, ...)
end

-- A Steam ID for an info line (TASK-188 S188-8a: info lines go to the peer
-- and into copied logs): only its last 4 digits, as in mod/net. Anything that
-- is not an all-digit ID (a loopback key, "?") is shown as is.
local function short_sid(v)
  local s = tostring(v):gsub("U?LL$", "")
  if #s > 4 and s:match("^%d+$") then return ".." .. s:sub(-4) end
  return s
end

log("Module loading...")

--------------------------------------------------------------------------------
-- Lazy-loaded dependencies
--------------------------------------------------------------------------------

local transport = nil
local lockstep = nil
local main_hook = nil
local hero = nil
local Steam = nil
local V = nil
local v = nil

local function load_dependencies()
  if M._deps_loaded then return true end

  log("Loading dependencies...")

  local ok, err = pcall(function()
    transport = require("mod.net.transport")
    lockstep = require("mod.net.lockstep")
    main_hook = require("mod.main_hook")
    hero = require("mod.coop.hero")
    V = require("klua.vector")
    v = V.v

    -- Ensure KUI is loaded
    require("klove.kui")
  end)

  if not ok then
    log("ERROR loading dependencies: %s", tostring(err))
    return false
  end

  -- In-level "NOT ENOUGH GOLD" notice (TASK-089) listens to lockstep.
  pcall(function() require("mod.ui.gold_notice").attach(lockstep) end)

  -- Install main hooks (for love.update/love.draw interception)
  -- This ensures lobby.update() gets called from the game loop
  pcall(function()
    if main_hook and main_hook.install then
      main_hook.install()
      log("Main hooks installed")
    end
  end)

  -- DON'T load luasteam here - let steam_host.lua handle it
  -- We'll get Steam info from the transport layer after it initializes
  Steam = nil
  log("Steam will be initialized by transport layer")

  M._deps_loaded = true
  log("Dependencies loaded OK")
  return true
end

--------------------------------------------------------------------------------
-- Steam helpers
--------------------------------------------------------------------------------

-- Steam info is fetched from transport layer after initialization
local function get_my_steam_id()
  if M.my_steam_id then return M.my_steam_id end
  -- Will be set after transport.init() succeeds
  return "Click Host to connect"
end

local function get_my_steam_name()
  if M.my_steam_name then return M.my_steam_name end
  -- Cached once known; only called when a panel is built, never per frame.
  if transport and transport.get_local_name then
    local ok, name = pcall(transport.get_local_name)
    if ok and type(name) == "string" and name ~= "" then
      M.my_steam_name = name
      return name
    end
  end
  return "Player"
end

local function is_steam_available()
  -- We assume Steam is available since this is a Steam game
  -- Actual availability is confirmed when transport initializes
  return true
end

--------------------------------------------------------------------------------
-- Native UI Helpers
--------------------------------------------------------------------------------

-- TASK-336j: every view is laid out in the map's panel units: the panel is
-- 720x570 and text uses the map's font units (screen_map.lua:59
-- ref_h 1080). In a level the game loads its atlases for GUI_REF_H 768
-- (game_gui.lua:73), so options_bg_notxt, the wood buttons and the header
-- come out 768/1080 the size (the log's "panel size 512x405") while the rows
-- kept their 720x570 places: the Onward screen's STEAM STORE sat off the
-- panel and the lobby rows ran into READY, the hint and CLOSE. fit_panel
-- draws the panel's sprite at PANEL_W wide (KView image_scale, kui.lua:676,
-- :839), 570 high, and M.unit_k scales the game's own views to map size.
local PANEL_W = 720
local MAP_REF_H = 1080
M.unit_k = 1        -- map size / this screen's sprite size (1 on the map)

-- Font units as on the map, whatever screen the lobby is open on.
local function text_rs()
  return MAP_REF_H / REF_H
end

-- A game view (button, header) at map size: its sprite size times unit_k.
local function at_map_size(view, scale)
  local s = (scale or 1) * M.unit_k
  view.scale = v(s, s)
  return view
end

-- Create a button using GGOptionsButton (native game button)
local function create_button(text, on_click_fn)
  if not GGOptionsButton then
    log("ERROR: GGOptionsButton is nil!")
    return nil
  end
  local btn = GGOptionsButton:new(text)
  if on_click_fn then
    btn.on_click = on_click_fn
  end
  return at_map_size(btn)
end

-- The panel's header (GGPanelHeader), centred at the top at y. Without
-- GGPanelHeader the view has no header and still builds: no plain-text
-- stand-in (the mod's no-fallback rule). The old fallback called
-- create_label above its definition, so it threw and the view never built.
local function add_header(text, width, y)
  if not GGPanelHeader then
    log("ERROR: GGPanelHeader is nil; view built without its header")
    return nil
  end
  local header = GGPanelHeader:new(text, width or 170)
  header.pos = v(M.panel.size.x / 2, y)
  header.anchor = v(header.size.x / 2, 0)
  at_map_size(header)
  M.panel:add_child(header)
  return header
end

-- Create a simple text label using GGLabel
local function create_label(text, width, height, font_size)
  local rs = text_rs()
  local lbl = GGLabel:new(v(width or 300, height or 24))
  lbl.text = text or ""
  lbl.font_name = "sans"
  lbl.font_size = (font_size or 14) * rs
  lbl.text_align = "center"
  lbl.vertical_align = "middle"
  -- TASK-311: text drawn at the panel's own scale (fit_panel). The map's
  -- font_scale (h/1080) drew it small and magnified, soft below 1080p.
  if M.panel_scale then lbl._font_scale = M.panel_scale end
  return lbl
end

--------------------------------------------------------------------------------
-- UI State Builders
--------------------------------------------------------------------------------

-- TASK-300b: ms to the host, in the level HUD and the lobby rows.
local function get_ping_display()
  local ok, pd = pcall(require, "mod.ui.ping_display")
  return ok and type(pd) == "table" and pd or nil
end

-- TASK-429d: the power 1 pick (rain or thunder) and the level button's look.
-- Resolved once (M.update runs every frame): nil = not tried yet, false =
-- failed to load (logged once), else the module.
local thunder_pick_mod = nil
local function get_thunder_pick()
  if thunder_pick_mod == nil then
    local ok, tp = pcall(require, "mod.ui.thunder_pick")
    thunder_pick_mod = ok and type(tp) == "table" and tp or false
    if not thunder_pick_mod then log("ui/thunder_pick not loaded: %s", tostring(tp)) end
  end
  return thunder_pick_mod or nil
end

-- TASK-479: the tower wheel's pages (ui/tower_pages.lua). Resolved once.
local tower_pages_mod = nil
local function get_tower_pages()
  if tower_pages_mod == nil then
    local ok, tp = pcall(require, "mod.ui.tower_pages")
    tower_pages_mod = ok and type(tp) == "table" and tp or false
    if not tower_pages_mod then log("ui/tower_pages not loaded: %s", tostring(tp)) end
  end
  return tower_pages_mod or nil
end

-- TASK-488: the hero room's pages per game (ui/hero_pages.lua). Resolved once.
local hero_pages_mod = nil
local function get_hero_pages()
  if hero_pages_mod == nil then
    local ok, hp = pcall(require, "mod.ui.hero_pages")
    hero_pages_mod = ok and type(hp) == "table" and hp or false
    if not hero_pages_mod then log("ui/hero_pages not loaded: %s", tostring(hp)) end
  end
  return hero_pages_mod or nil
end

-- TASK-702: KR1 hero room skill panel (ui/kr1_hero_skills.lua). Resolved once.
local kr1_skills_mod = nil
local function get_kr1_skills()
  if kr1_skills_mod == nil then
    local ok, ks = pcall(require, "mod.ui.kr1_hero_skills")
    kr1_skills_mod = ok and type(ks) == "table" and ks or false
    if not kr1_skills_mod then log("ui/kr1_hero_skills not loaded: %s", tostring(ks)) end
  end
  return kr1_skills_mod or nil
end

-- TASK-708: tutorial balloons hidden during the hero intro
-- (ui/intro_balloons.lua). Resolved once.
local intro_balloons_mod = nil
local function get_intro_balloons()
  if intro_balloons_mod == nil then
    local ok, ib = pcall(require, "mod.ui.intro_balloons")
    intro_balloons_mod = ok and type(ib) == "table" and ib or false
    if not intro_balloons_mod then log("ui/intro_balloons not loaded: %s", tostring(ib)) end
  end
  return intro_balloons_mod or nil
end

-- TASK-704: Origins hero spell HUD button (ui/kro_ult_hud.lua). attach()
-- needs game_gui loaded, so it is retried until it hooks. Keyed on the live
-- game_gui table: fuse_switch.drop_screens reloads it on a game switch, and
-- the new table needs the hooks again.
local kro_ult_mod = nil
local kro_ult_attached = nil  -- the game_gui table attach() last hooked
local function attach_kro_ult()
  local gg = package.loaded["game_gui"] or package.loaded["all-desktop.game_gui"]
  if gg == nil or gg == kro_ult_attached then return end
  if kro_ult_mod == nil then
    local ok, ku = pcall(require, "mod.ui.kro_ult_hud")
    kro_ult_mod = ok and type(ku) == "table" and ku or false
    if not kro_ult_mod then log("ui/kro_ult_hud not loaded: %s", tostring(ku)) end
  end
  if not kro_ult_mod then return end
  local ok, hooked = pcall(kro_ult_mod.attach)
  if ok and hooked == true then kro_ult_attached = gg end
end

-- TASK-718: the in-battle item bag (ui/shop_bag_hud.lua), latched exactly as
-- kro_ult above: keyed on the live game_gui table, retried until attach()
-- hooks it. attach() wraps that table's update (the bag's tick(dt), once a
-- frame), keypressed (on_key: Q, Tab, F1-F6, Esc) and deselect_all, so the
-- lobby adds no tick or key call of its own (a second one would run the
-- notice and gnome timers twice). Attached after kro_ult: its key hook sits
-- outside the ult's, and neither takes the other's keys.
local shop_bag_mod = nil
local shop_bag_attached = nil  -- the game_gui table attach() last hooked
local function attach_shop_bag()
  local gg = package.loaded["game_gui"] or package.loaded["all-desktop.game_gui"]
  if gg == nil or gg == shop_bag_attached then return end
  if shop_bag_mod == nil then
    local ok, sb = pcall(require, "mod.ui.shop_bag_hud")
    shop_bag_mod = ok and type(sb) == "table" and sb or false
    if not shop_bag_mod then log("ui/shop_bag_hud not loaded: %s", tostring(sb)) end
  end
  if not shop_bag_mod then return end
  local ok, hooked = pcall(shop_bag_mod.attach)
  if ok and hooked == true then shop_bag_attached = gg end
end

-- A ported hero in a player row (TASK-360d; TASK-488 step 2: picked on the
-- hero room's pages, ui/hero_pages.lua, no longer in the lobby): its
-- roster row (xgame_heroes.ROSTER, exact id; roster literals only) and the
-- module, or nil.
local function ported_row(t)
  local xh = package.loaded["mod.content.xgame_heroes"]
  if type(t) ~= "string" or type(xh) ~= "table" or type(xh.ROSTER) ~= "table" then return nil end
  for _, row in ipairs(xh.ROSTER) do
    if type(row) == "table" and row.id == t then return row, xh end
  end
  return nil
end

-- The name a ported template shows ("Alric"), or nil for any other name.
local function ported_name(t)
  local row = ported_row(t)
  return row and type(row.name) == "string" and row.name or nil
end

-- The loaded frame of a ported hero's home-game portrait, or nil (then no
-- portrait, P5: no stand-in art). Loads it on first use
-- (xgame_heroes.lobby_portrait, once per session, from the player's own
-- install). Either row, any screen.
local function ported_portrait(t)
  local row, xh = ported_row(t)
  if not row or type(xh.lobby_portrait) ~= "function" then return nil end
  local ok, frame = pcall(xh.lobby_portrait, t)
  if not ok or type(frame) ~= "string" then return nil end
  local I = package.loaded["klove.image_db"]
  local f = type(I) == "table" and type(I.db_atlas) == "table" and I.db_atlas[frame] or nil
  if type(f) ~= "table" or type(f.size) ~= "table" or type(f.trim) ~= "table" then return nil end
  return frame
end

-- TASK-443u: a peer's hero away from Linirea, where it lives only in
-- hero_picks until the next start sets player_heroes: the pick the next
-- start takes first (hero_picks.resolve steps 1-2, as autotest/runner.lua
-- peers_ready counts it), or nil. Read from package.loaded only.
-- TASK-443u2: nil too when another row shows that hero or it is this
-- side's own pick, as resolve's H5 step moves the later claim off it.
local LOBBY_ROWS = 2   -- build_connected draws P1 and P2

local function held_elsewhere(hp, t, pid)
  if t == hp.own_current then return true end
  for other = 1, LOBBY_ROWS do
    if other ~= pid and hero and hero.get_player_hero(other) == t then return true end
  end
  return false
end

local function peer_pick(pid)
  local hp = package.loaded["mod.coop.hero_picks"]
  if type(hp) ~= "table" or type(hp.running) ~= "function"
      or type(hp.current) ~= "table" or type(hp.home) ~= "table" then return nil end
  local ok, t = pcall(function()
    local c = hp.running()
    if c == hp.HOME_GAME then return nil end
    local cur = hp.current[pid]
    local t = nil
    if cur and hp.fieldable(cur.t) then t = cur.t end
    local home = type(hp.home[pid]) == "table" and hp.home[pid][c] or nil
    if not t and type(home) == "table" and home.t and hp.fieldable(home.t)
        and hp.unlocked(home.t, home.opened) then t = home.t end
    if t and held_elsewhere(hp, t, pid) then return nil end
    return t
  end)
  if not ok then log("peer hero pick not read: %s", tostring(t)) end
  return ok and type(t) == "string" and t or nil
end

-- hero_picks' change count off Linirea (it grows on every kept pick,
-- a home pick too, which refreshes nothing), else nil: M.update rebuilds
-- the rows when it differs from its value at build time.
local function picks_seq()
  local hp = package.loaded["mod.coop.hero_picks"]
  if type(hp) ~= "table" or type(hp.running) ~= "function" then return nil end
  local ok, c = pcall(hp.running)
  if not ok or c == hp.HOME_GAME then return nil end
  return tonumber(hp.seq)
end

-- S441-2: a peer that keeps switching picks rebuilds the rows at most once
-- per PICKS_REBUILD_GAP s (the first change at once, the last within a gap).
local PICKS_REBUILD_GAP = 0.2

-- True when M.update should rebuild for seq (picks_seq() now): a change
-- into or out of a campaign at once, a pick off Linirea once per gap.
local function picks_due(seq)
  if seq == M._picks_seq then return false end
  if seq == nil or M._picks_seq == nil then return true end
  local now = love.timer.getTime()
  local last = M._picks_rebuilt_at
  if last and now >= last and now - last < PICKS_REBUILD_GAP then return false end
  M._picks_rebuilt_at = now
  return true
end

local PING_LABEL_W = 110

-- TASK-311 layout (panel units, options_bg_notxt 720x570).
-- Lines that can hold a Steam name (up to 32 characters, any script) are
-- inset from the panel's frame and shrink to one line (GGLabel fit_lines,
-- all/gg_views.lua:88-153) instead of running past it.
local LINE_MARGIN = 60
-- A lobby row's "P1 - name (You)" box: centred, and narrow enough that the
-- ms label (ping_display: name's right + 14, at most panel - 16 - 110)
-- never lands on it: 720/2 + 440/2 + 14 = 594 = 720 - 16 - 110.
local NAME_ROW_W = 440
local ROW_START_Y = 100     -- header plate at 40 ends near 90 (TASK-278 shots)
local ROW_STEP = 130
-- The hint sits above CLOSE/DISCONNECT (centre sh - 90, top about sh - 122),
-- and the client's READY button ends READY_GAP above the hint.
local HINT_OFFSET = 156     -- hint top = sh - 156, 20 high
local HINT_H = 20
local READY_GAP = 12
local READY_H_DEFAULT = 76  -- options_button_bg size if the view has none
-- TASK-710 spec 3.6: the session's rules, read-only, under row 2's status
-- line (row_y + 62, 20 high) and above the client's READY (top near 344).
local RULES_Y = ROW_START_Y + ROW_STEP + 62 + 20 + 4
local RULES_H = 20
local RULES_COLOR = { 230, 224, 212, 255 }
local RULES_NAMES = { okr = "One Kingdom Rebalanced", classic = "Classic Co-op" }

-- W34B-02: 3 to 6 seats. Two seats keep the rows above; more go in a
-- 2-column grid of compact cells (portrait left, three lines right) that
-- ends above the rules line: 3 rows end at 100 + 2 * 70 + 62 = 302 < 316.
-- One table: the main chunk is near Lua's 200-local limit.
local SEATS = {
  min = 2, max = 6, cols = 2, x = LINE_MARGIN,
  col_w = 290, gap = 20,             -- 60 + 290 + 20 + 290 = 660
  step = 70, cell_h = 62, rules_y = RULES_Y,
  portrait = 48,                     -- portrait box, panel units
  text_dx = 58,                      -- text starts right of the portrait
  name_dy = 0, name_h = 22, name_font = 12,
  hero_dy = 22, hero_h = 22, hero_font = 12,
  status_dy = 44, status_h = 18, status_font = 10,
  ping_w = 64,                       -- ">999 ms" at the status line's right
  row_portrait = 80, row_portrait_dx = -100, row_portrait_dy = 55,   -- 2-seat rows
  fallback_color = { 230, 224, 212, 255 },
}
M.SEATS = SEATS

-- Seats shown: the sorted pids every source knows (lockstep's list, which
-- holds the host's roster on a joiner, its connected set, transport peers,
-- the host and our own pid), integers 1..6 only. Pids are never reused, so
-- a leave leaves a gap ({1, 2, 4}): rows go by position, never by pid.
-- Returns the count and the list; fewer than 2 known gives {1, 2}.
local function seat_count()
  local set = {}
  local function take(x)
    if type(x) == "number" and x == x then set[x] = true end   -- the loop below clamps
  end
  take(1)
  take(M.local_player_id)
  if type(lockstep) == "table" then
    if type(lockstep.get_connected_player_list) == "function" then
      local ok, list = pcall(lockstep.get_connected_player_list)
      if ok and type(list) == "table" then
        for _, pid in ipairs(list) do take(pid) end
      end
    end
    if type(lockstep.connected_players) == "table" then
      for pid, on in pairs(lockstep.connected_players) do
        if on == true then take(pid) end
      end
    end
  end
  if type(transport) == "table" and type(transport.peers) == "table" then
    for pid in pairs(transport.peers) do take(pid) end
  end
  local pids = {}
  for pid = 1, SEATS.max do
    if set[pid] then pids[#pids + 1] = pid end
  end
  if #pids < SEATS.min then pids = { 1, 2 } end
  return #pids, pids
end
M.seat_count = seat_count

-- The pid's colour in the top gold bar and the plot pulse, so a player
-- keeps one colour from lobby to level.
local function seat_color(pid)
  local ok, bar = pcall(require, "mod.ui.top_gold_bar")
  if ok and type(bar) == "table" and type(bar.player_color) == "function" then
    local ok_c, c = pcall(bar.player_color, pid)
    if ok_c and type(c) == "table" then return c end
  end
  local c = SEATS.fallback_color
  return { c[1], c[2], c[3], c[4] }
end

-- "Rules: <name>" from fuse.ruleset_id (the host's once the joiner adopts
-- it, version_check.follow_ruleset), or nil without fuse: then no line.
local function rules_text()
  local fuse = package.loaded["mod.coop.fuse"]
  if type(fuse) ~= "table" or type(fuse.ruleset_id) ~= "function" then return nil end
  local ok, id = pcall(fuse.ruleset_id)
  local name = ok and RULES_NAMES[id]
  return name and ("Rules: " .. name) or nil
end
M.rules_text = rules_text
local MAX_INPUT_DIGITS = 20 -- lobby and Steam IDs are 17 to 19 digits

local function fit_one_line(lbl)
  lbl.fit_lines = 1
  return lbl
end

local function clear_panel()
  if not M.panel then return end
  for i = #M.panel.children, 1, -1 do
    M.panel:remove_child(M.panel.children[i])
  end
  M._portraits = {}
  M.message_label = nil
  local pd = get_ping_display()
  if pd then pd.clear_lobby() end
end

-- TASK-148: the player setting "save progress from other players' lobbies to
-- my co-op save" (docs/design/coop-save.md item 9), on by default. No
-- checkbox sprite is loaded on the map screen, so it is an ON/OFF toggle in
-- the READY button's style: gold options_button_bg_0002 = on, dark _0001 = off.
-- The toggle is a GGButton, anchored at its centre (all/gg_views.lua:373-375),
-- so this pos is the CENTRE: the 116x46 box drawn at x 60..176, y 335..381,
-- level with the text. Same centre placing as HOST/JOIN/CLOSE.
local PROGRESS_TOGGLE_POS = { x = 118, y = 358 }
local PROGRESS_TOGGLE_SCALE = 0.6               -- 194x76 -> 116x46
-- TASK-336j: the text wraps to two lines of font 13 (2 x 26.5 = 53 panel
-- units), which ran past the old 46-high box, and a 490-wide line could end
-- at x 680, on the frame (the wood ends near 673). Now 470 x 56, still
-- centred on the toggle (y 358), shrinking only if a line more is needed.
local PROGRESS_TEXT_POS = { x = 190, y = 330 }
local PROGRESS_TEXT_SIZE = { x = 470, y = 56 }
local PROGRESS_TEXT_LINES = 2
local PROGRESS_TEXT = "Save progress from other players' lobbies to my co-op save"

local function get_save_sync()
  local ok, ss = pcall(require, "mod.coop.save_sync")
  if ok and type(ss) == "table" then return ss end
  return nil
end

local function add_progress_toggle(rebuild)
  local ss = get_save_sync()
  if not ss then
    pcall(logger_log.error, "save_sync not loaded; progress toggle not shown")
    return
  end
  local on = ss.get_save_from_others()
  local toggle = create_button(on and "ON" or "OFF", function(self, button, x, y)
    pcall(function() S:queue("GUIButtonCommon") end)
    local now_on = ss.get_save_from_others()
    if not ss.set_save_from_others(not now_on) then
      pcall(logger_log.error, "progress setting not saved")
    end
    rebuild()
  end)
  if not toggle then return end
  toggle.default_image_name = on and "options_button_bg_0002" or "options_button_bg_0001"
  toggle:on_exit()
  at_map_size(toggle, PROGRESS_TOGGLE_SCALE)
  toggle.pos = v(PROGRESS_TOGGLE_POS.x, PROGRESS_TOGGLE_POS.y)
  M.panel:add_child(toggle)

  local text = create_label(PROGRESS_TEXT, PROGRESS_TEXT_SIZE.x, PROGRESS_TEXT_SIZE.y, 13)
  text.pos = v(PROGRESS_TEXT_POS.x, PROGRESS_TEXT_POS.y)
  text.text_align = "left"
  text.fit_lines = PROGRESS_TEXT_LINES
  text.fit_size = true
  text.colors.text = {220, 220, 220, 255}
  M.panel:add_child(text)
end

-- TASK-258: host's refused-joiner lines in HOSTING, below the status line
-- (y 328) and above CANCEL (centre sh - HOST_CANCEL_DY).
-- TASK-311: HOSTING rows re-spaced so each label sits 26 above its value
-- (the Steam ID pair was 25 apart and touched; the lobby pair 35).
local HOST_LOBBY_LABEL_Y = 132
local HOST_LOBBY_VALUE_Y = 158
local HOST_SID_LABEL_Y = 194
local HOST_SID_VALUE_Y = 220
local HOST_COPY_Y = 290           -- GGOptionsButton centre
local HOST_STATUS_Y = 328
local REFUSAL_LINE_Y = 360        -- host: below the status line, above CANCEL
-- TASK-311: 44 held two lines of font 12 only at 15 (2 x 24.4 > 44), and two
-- refusals with 32-character names (4 lines) shrank to 10. With CANCEL at
-- sh - 90 (top ~449, as CLOSE in the lobby) the box is 360..438: two lines
-- at full size, four at about 13 (fit_size).
local REFUSAL_LINE_H = 78
local HOST_CANCEL_DY = 90
-- TASK-319: MENU's message line, below HOST/JOIN (centre 180, about 31 down
-- to the art's edge) and above the help line (280).
local MESSAGE_Y, MESSAGE_H = 232, 24
local MESSAGE_MAX = 40            -- bytes; WARDEN-191: each text 40 or fewer

local function build_menu()
  if not M.panel then return end
  clear_panel()

  local sw = M.panel.size.x
  local sh = M.panel.size.y

  -- Header - centered at top
  add_header("RALLY", 220, 50)

  -- Steam status
  local status_text = is_steam_available()
    and ("Steam: " .. (get_my_steam_name() or "Connected"))
    or "Steam: Not Available"
  local status = fit_one_line(create_label(status_text, sw - 2 * LINE_MARGIN, 30, 14))
  status.pos = v(LINE_MARGIN, 100)
  if is_steam_available() then
    status.colors.text = {100, 220, 100, 255}
  else
    status.colors.text = {220, 100, 100, 255}
  end
  M.panel:add_child(status)

  -- Host button - left of center
  local host_btn = create_button("HOST GAME", function(self, button, x, y)
    pcall(function() S:queue("GUIButtonCommon") end)
    M.start_hosting()
  end)
  host_btn.pos = v(sw / 2 - 110, 180)
  M.panel:add_child(host_btn)

  -- Join button - right of center
  local join_btn = create_button("JOIN GAME", function(self, button, x, y)
    pcall(function() S:queue("GUIButtonCommon") end)
    M.start_joining()
  end)
  join_btn.pos = v(sw / 2 + 110, 180)
  M.panel:add_child(join_btn)

  -- Help text
  local help = create_label("Friends join via Steam overlay (Shift+Tab)", sw, 24, 12)
  help.pos = v(0, 280)
  help.colors.text = {160, 160, 160, 255}
  M.panel:add_child(help)

  -- TASK-319: a short message from outside the lobby (show_message), red
  -- like the join panel's error line, between the buttons and the help line.
  if M.message then
    M.message_label = fit_one_line(create_label(M.message,
      sw - 2 * LINE_MARGIN, MESSAGE_H, 12))
    M.message_label.pos = v(LINE_MARGIN, MESSAGE_Y)
    M.message_label.colors.text = {220, 80, 80, 255}
    M.panel:add_child(M.message_label)
  end

  add_progress_toggle(build_menu)

  -- TASK-313: FRIENDS and CLOSE share the bottom row, under JOIN and HOST.
  -- TASK-380: with SHOW_FRIENDS off, CLOSE sits alone, centred.
  if SHOW_FRIENDS then
    local friends_btn = create_button("FRIENDS", function(self, button, x, y)
      pcall(function() S:queue("GUIButtonCommon") end)
      M.show_friends()
    end)
    friends_btn.pos = v(sw / 2 - 110, sh - 120)
    M.panel:add_child(friends_btn)
  end

  local close_btn = create_button("CLOSE", function(self, button, x, y)
    pcall(function() S:queue("GUIButtonCommon") end)
    M.hide()
  end)
  close_btn.pos = v(SHOW_FRIENDS and sw / 2 + 110 or sw / 2, sh - 120)
  M.panel:add_child(close_btn)
end

local function build_hosting()
  log("build_hosting START")
  if not M.panel then
    log("build_hosting: no panel!")
    return
  end
  clear_panel()
  log("build_hosting: panel cleared")

  local sw = M.panel.size.x
  local sh = M.panel.size.y
  log("build_hosting: sw=%d sh=%d", sw, sh)

  -- Header
  log("build_hosting: creating header")
  add_header("HOSTING", 170, 50)
  log("build_hosting: header added")

  -- Steam persona line, same place and style as the MULTIPLAYER dialog's.
  -- Rows below are shifted 25px down to make room. Name is cached; if it
  -- is not known yet, the host_game callback fills it in once.
  M.steam_name_label = fit_one_line(create_label("Steam: " .. get_my_steam_name(),
    sw - 2 * LINE_MARGIN, 30, 14))
  M.steam_name_label.pos = v(LINE_MARGIN, 100)
  M.steam_name_label.colors.text = {100, 220, 100, 255}
  M.panel:add_child(M.steam_name_label)

  -- Lobby ID label
  log("build_hosting: creating id_label")
  local id_label = create_label("Lobby ID (share with friend):", sw, 24, 14)
  log("build_hosting: id_label created")
  id_label.pos = v(0, HOST_LOBBY_LABEL_Y)
  id_label.colors.text = {180, 180, 180, 255}
  M.panel:add_child(id_label)
  log("build_hosting: id_label added")

  -- Lobby ID value - show placeholder until lobby is created
  log("build_hosting: setting lobby id placeholder")
  local lobby_id = M.lobby_id or "Creating lobby..."
  log("build_hosting: lobby_id = %s", short_sid(lobby_id))
  M.id_value_label = create_label(lobby_id, sw, 28, 14)
  log("build_hosting: id_value created")
  M.id_value_label.pos = v(0, HOST_LOBBY_VALUE_Y)
  M.id_value_label.colors.text = {102, 192, 244, 255}  -- Steam blue
  M.panel:add_child(M.id_value_label)
  log("build_hosting: id_value added")

  -- Steam ID label (for direct connect fallback)
  local my_steam_id = nil
  pcall(function()
    my_steam_id = transport.get_my_steam_id()
  end)
  local sid_label = create_label("Steam ID (if lobby fails):", sw, 24, 14)
  sid_label.pos = v(0, HOST_SID_LABEL_Y)
  sid_label.colors.text = {150, 150, 150, 255}
  M.panel:add_child(sid_label)

  M.steam_id_value_label = create_label(my_steam_id or "Loading...", sw, 28, 14)
  M.steam_id_value_label.pos = v(0, HOST_SID_VALUE_Y)
  M.steam_id_value_label.colors.text = {180, 220, 180, 255}  -- Light green
  M.panel:add_child(M.steam_id_value_label)

  -- Copy buttons (side by side)
  log("build_hosting: creating copy buttons")
  local copy_btn = create_button("COPY LOBBY ID", function(self, button, x, y)
    pcall(function() S:queue("GUIButtonCommon") end)
    if M.lobby_id then
      pcall(function()
        love.system.setClipboardText(M.lobby_id)
      end)
      if M.status_label then
        M.status_label.text = "Lobby ID copied!"
      end
    end
  end)
  if copy_btn then
    copy_btn.pos = v(sw / 2 - 110, HOST_COPY_Y)
    M.panel:add_child(copy_btn)
  end

  local copy_sid_btn = create_button("COPY STEAM ID", function(self, button, x, y)
    pcall(function() S:queue("GUIButtonCommon") end)
    local sid = my_steam_id
    if not sid then pcall(function() sid = transport.get_my_steam_id() end) end
    if sid then
      pcall(function()
        love.system.setClipboardText(sid)
      end)
      if M.status_label then
        M.status_label.text = "Steam ID copied!"
      end
    end
  end)
  if copy_sid_btn then
    copy_sid_btn.pos = v(sw / 2 + 110, HOST_COPY_Y)
    M.panel:add_child(copy_sid_btn)
  end

  -- Status label (below buttons)
  log("build_hosting: creating status_label")
  M.status_label = fit_one_line(create_label(M.status_message or "Waiting for players...",
    sw - 2 * LINE_MARGIN, 28, 14))
  M.status_label.pos = v(LINE_MARGIN, HOST_STATUS_Y)
  M.status_label.colors.text = {255, 215, 0, 255}  -- Gold
  M.panel:add_child(M.status_label)
  log("build_hosting: status_label added")

  -- TASK-258: joiners refused for their build, for 30 s (filled by M.update).
  M.refusal_label = create_label("", sw - 80, REFUSAL_LINE_H, 12)
  M.refusal_label.pos = v(40, REFUSAL_LINE_Y)
  M.refusal_label.colors.text = {220, 80, 80, 255}
  M.refusal_label.fit_size = true
  M.panel:add_child(M.refusal_label)
  M._refusal_polled_at = nil
  M._refusal_names = {}

  -- Cancel button
  log("build_hosting: creating cancel button")
  local cancel_btn = create_button("CANCEL", function(self, button, x, y)
    pcall(function() S:queue("GUIButtonCommon") end)
    M.disconnect()
  end)
  if cancel_btn then
    cancel_btn.pos = v(sw / 2, sh - HOST_CANCEL_DY)
    M.panel:add_child(cancel_btn)
  end
  log("build_hosting: DONE")
end

local function build_joining()
  if not M.panel then return end
  clear_panel()

  local sw = M.panel.size.x
  local sh = M.panel.size.y

  -- Header
  add_header("JOIN GAME", 170, 50)

  -- Prompt
  local prompt = create_label("Enter Lobby ID or Steam ID:", sw, 24, 14)
  prompt.pos = v(0, 120)
  prompt.colors.text = {180, 180, 180, 255}
  M.panel:add_child(prompt)

  -- Input field (simple label that shows typed text)
  M.input_label = fit_one_line(create_label(M.input_lobby_id .. "_", sw - 80, 36, 16))
  M.input_label.pos = v(40, 160)
  M.input_label.colors.text = {255, 255, 255, 255}
  M.input_label.colors.background = {40, 40, 40, 200}
  M.panel:add_child(M.input_label)

  -- Error label
  M.error_label = fit_one_line(create_label(M.error_message or "",
    sw - 2 * LINE_MARGIN, 24, 12))
  M.error_label.pos = v(LINE_MARGIN, 210)
  M.error_label.colors.text = {220, 80, 80, 255}
  M.panel:add_child(M.error_label)

  -- Connect button - left of center
  local connect_btn = create_button("CONNECT", function(self, button, x, y)
    pcall(function() S:queue("GUIButtonCommon") end)
    M.submit_join()
  end)
  connect_btn.pos = v(sw / 2 - 100, 280)
  M.panel:add_child(connect_btn)

  -- Back button - right of center
  local back_btn = create_button("BACK", function(self, button, x, y)
    pcall(function() S:queue("GUIButtonCommon") end)
    M.state = "MENU"
    build_menu()
  end)
  back_btn.pos = v(sw / 2 + 100, 280)
  M.panel:add_child(back_btn)
end

local function build_connected()
  if not M.panel then return end
  clear_panel()

  local sw = M.panel.size.x
  local sh = M.panel.size.y

  -- TASK-429d: the pick's answer now (M.update rebuilds when it changes).
  local tp_now = get_thunder_pick()
  local tp_ok, tp_wanted = false, false
  if tp_now then tp_ok, tp_wanted = pcall(tp_now.shown) end
  M._pick_wanted = tp_ok and tp_wanted == true
  M._picks_seq = picks_seq()   -- TASK-443u: a peer's pick off Linirea

  -- Header
  add_header("LOBBY", 170, 40)

  -- Player list with hero selections: every seat, 2..6 (W34B-02).
  local seats, pids = seat_count()
  M._built_seats = table.concat(pids, ",")
  local compact = seats > SEATS.min
  local start_y = ROW_START_Y
  local text_w = SEATS.col_w - SEATS.text_dx

  -- Snapshot of peer names at build time (false = no name yet) so M.update
  -- rebuilds only when a name or the peer set changes.
  M._built_names = {}
  if transport and transport.peers then
    for tpid, peer in pairs(transport.peers) do
      M._built_names[tpid] = peer.name or false
    end
  end

  for idx, pid in ipairs(pids) do
    local row_y = start_y + (idx - 1) * ROW_STEP
    local col_x = 0
    if compact then
      col_x = SEATS.x + ((idx - 1) % SEATS.cols) * (SEATS.col_w + SEATS.gap)
      row_y = start_y + math.floor((idx - 1) / SEATS.cols) * SEATS.step
    end
    local is_local = (pid == M.local_player_id)
    local color = seat_color(pid)

    -- Player label (P1/P2 + name)
    local player_name = "Player " .. pid
    pcall(function()
      if transport and transport.peers then
        for tpid, peer in pairs(transport.peers) do
          if tpid == pid and peer.name then
            player_name = peer.name
          end
        end
      end
      if transport and transport.get_player_name then
        local name = transport.get_player_name(pid)
        if type(name) == "string" and name ~= "" then
          player_name = name
        end
      end
    end)

    local p_text = "P" .. pid .. " - " .. player_name .. (is_local and " (You)" or "")
    local p_label
    if compact then
      p_label = fit_one_line(create_label(p_text, text_w, SEATS.name_h, SEATS.name_font))
      p_label.pos = v(col_x + SEATS.text_dx, row_y + SEATS.name_dy)
      p_label.text_align = "left"
    else
      p_label = fit_one_line(create_label(p_text, NAME_ROW_W, 22, 13))
      p_label.pos = v((sw - NAME_ROW_W) / 2, row_y)
    end
    p_label.colors.text = {color[1], color[2], color[3], 255}
    -- The game's black 1,1 shadow (gg_views.lua:197): the bar's colours on
    -- the light wood alone are 2.9 to 4.1:1.
    p_label.text_shadow = true
    M.panel:add_child(p_label)

    -- "<ms> ms" right of the name (TASK-300b, ui/ping_display.lua); in a
    -- compact cell at the status line's right end instead.
    local pd = get_ping_display()
    if pd then
      local ms_label
      if compact then
        ms_label = create_label("", SEATS.ping_w, SEATS.status_h, SEATS.status_font)
      else
        ms_label = create_label("", PING_LABEL_W, 22, 13)
      end
      ms_label.pos = v(0, row_y)
      M.panel:add_child(ms_label)
      pd.add_lobby_label(ms_label, pid, p_label, sw)
      if compact then
        ms_label.pos = v(col_x + SEATS.col_w - SEATS.ping_w, row_y + SEATS.status_dy)
        ms_label.text_align = "right"
      end
    end

    -- Hero portrait (using game's heroPortrait_portraits sprites - large portraits)
    local hero_template = hero and hero.get_player_hero(pid)
    if not hero_template and not is_local then hero_template = peer_pick(pid) end
    local hero_portrait_num = nil
    local hero_display_name = "No hero selected"
    -- TASK-360d: a ported hero's home portrait frame (never KR1's icon of
    -- the same number), or nil: then no portrait, as any hero without one.
    local ported_frame = nil

    -- Look up portrait from hero.lua HERO_LIST (has portrait field)
    if hero_template then
      local hero_info = hero.get_hero_info(hero_template)
      local port_name = ported_name(hero_template)
      if port_name then
        hero_display_name = port_name
        ported_frame = ported_portrait(hero_template)
      elseif hero_info and hero_info.portrait then
        hero_portrait_num = hero_info.portrait
        hero_display_name = hero_info.name
      else
        -- Clean up template name for display (hero_thor → Thor)
        hero_display_name = hero_template:gsub("^hero_", "")
        hero_display_name = hero_display_name:sub(1,1):upper() .. hero_display_name:sub(2)
      end
    end

    -- Store portrait info for manual drawing in M.draw() (bypasses KUI entirely)
    -- Using KImageView for portraits caused KUI render state crashes (blue screen)
    -- Portrait centre and box in panel units (M.draw reads them).
    local p_cx, p_cy, p_size = sw / 2 + SEATS.row_portrait_dx,
      row_y + SEATS.row_portrait_dy, SEATS.row_portrait
    if compact then
      p_cx = col_x + SEATS.portrait / 2 + 2
      p_cy = row_y + SEATS.cell_h / 2
      p_size = SEATS.portrait
    end
    if ported_frame then
      M._portraits[pid] = { sprite = ported_frame, row_y = row_y,
        cx = p_cx, cy = p_cy, size = p_size }
    elseif hero_portrait_num then
      pcall(function()
        local hero_info = hero and hero.get_hero_info(hero_template)
        local icon_num = hero_info and hero_info.icon or hero_portrait_num
        local sprite_name = string.format("mapButtons_portrait_hero_%04i", icon_num)
        M._portraits[pid] = {
          sprite = sprite_name,
          row_y = row_y,
          cx = p_cx, cy = p_cy, size = p_size,
        }
      end)
    else
      M._portraits[pid] = nil
    end

    local name_w = sw / 2 - LINE_MARGIN

    -- Hero name (positioned to the right of portrait)
    local name_color = hero_template and {255, 255, 255, 255} or {120, 120, 120, 255}
    local hero_label
    if compact then
      hero_label = fit_one_line(create_label(hero_display_name, text_w, SEATS.hero_h,
        SEATS.hero_font))
      hero_label.pos = v(col_x + SEATS.text_dx, row_y + SEATS.hero_dy)
    else
      hero_label = fit_one_line(create_label(hero_display_name, name_w, 26, 14))
      hero_label.pos = v(sw / 2 - 30, row_y + 35)
    end
    hero_label.text_align = "left"
    hero_label.colors.text = name_color
    M.panel:add_child(hero_label)

    -- Status indicator (ready state from peer_ready or local_ready)
    local is_ready = is_local and M.local_ready or M.peer_ready[pid]
    local status_text = is_ready and "READY" or (hero_template and "Not ready" or "Selecting hero...")
    local status_color = is_ready and {100, 220, 100, 255}
        or (hero_template and {200, 150, 100, 255} or {255, 215, 0, 200})
    local status_label
    if compact then
      status_label = fit_one_line(create_label(status_text, text_w - SEATS.ping_w,
        SEATS.status_h, SEATS.status_font))
      status_label.pos = v(col_x + SEATS.text_dx, row_y + SEATS.status_dy)
    else
      status_label = create_label(status_text, name_w, 20, 11)
      status_label.pos = v(sw / 2 - 30, row_y + 62)
    end
    status_label.text_align = "left"
    status_label.colors.text = status_color
    M.panel:add_child(status_label)

    -- TASK-429d: this player's power 1 pick, left of the portrait, only
    -- while thunder is open in this lobby (ui/thunder_pick.lua). A compact
    -- cell has no room for it (W34B-02): two seats only for now.
    if is_local and M._pick_wanted and not compact then
      local ok, err = pcall(tp_now.add, M.panel, row_y, {
        v = v, unit_k = M.unit_k, label = create_label, rebuild = build_connected })
      if not ok then log("power 1 pick not built: %s", tostring(err)) end
    end
  end

  -- TASK-710: the session's rules, both sides, no picker (owner ruling).
  local rules = rules_text()
  M._rules_built = rules or false
  if rules then
    local rules_label = fit_one_line(create_label(rules, sw - 2 * LINE_MARGIN, RULES_H, 11))
    rules_label.pos = v(LINE_MARGIN, RULES_Y)
    rules_label.colors.text = RULES_COLOR
    rules_label.id = "mp_rules_line"
    M.panel:add_child(rules_label)
  end

  -- Host is always ready (they initiate level start) — only show ready button for non-host
  local is_host = lockstep and lockstep.is_host
  if is_host then M.local_ready = true end

  -- Ready button — only shown for non-host players (host is always ready)
  if not is_host then
    -- Ready button using options_button sprites (view_options atlas, always loaded)
    local ready_default = M.local_ready and "options_button_bg_0002" or "options_button_bg_0001"
    local ready_btn = nil
    pcall(function()
      local KImageButton = rawget(_G, "KImageButton")
      if KImageButton then
        ready_btn = KImageButton:new(ready_default, "options_button_bg_0002", ready_default)
      end
    end)
    if not ready_btn then
      ready_btn = create_button(M.local_ready and "READY" or "READY UP", nil)
    end
    if ready_btn then
      -- Top-centre anchor; its bottom ends READY_GAP above the hint (it
      -- used to start at 365 and run into the hint, TASK-278 client shot).
      -- TASK-336j: map size on every screen (create_button's are already).
      at_map_size(ready_btn)
      local ready_h = ready_btn.size and ready_btn.size.y or READY_H_DEFAULT
      ready_btn.pos = v(sw / 2, sh - HINT_OFFSET - READY_GAP - ready_h * M.unit_k)
      ready_btn.anchor = v(ready_btn.size and ready_btn.size.x / 2 or 97, 0)
      ready_btn.on_click = function(self, button, x, y)
        pcall(function() S:queue("GUIButtonCommon") end)
        M.local_ready = not M.local_ready
        pcall(function()
          if lockstep and lockstep.send_game_command then
            lockstep.send_game_command("mp_ready", {
              ready = M.local_ready,
              pid = M.local_player_id,
            })
          end
        end)
        log("Ready toggled: %s", tostring(M.local_ready))
        build_connected()
      end

      local ready_text = M.local_ready and "READY" or "READY UP"
      local ready_label = create_label(ready_text, ready_btn.size and ready_btn.size.x or 194,
        ready_h, 16)
      ready_label.pos = v(0, 0)
      -- Inside the scaled button: its own units, drawn at panel x unit_k.
      ready_label.font_size = ready_label.font_size / M.unit_k
      ready_label._font_scale = (M.panel_scale or ready_label._font_scale or 1) * M.unit_k
      ready_label.text_align = "center"
      ready_label.vertical_align = "middle"
      if M.local_ready then
        ready_label.colors.text = {100, 255, 100, 255}
      else
        ready_label.colors.text = {255, 100, 100, 255}
      end
      ready_btn:add_child(ready_label)
      M.panel:add_child(ready_btn)
    end
  end

  -- Hint text. Sentences, not " | ": the panel's font draws no "|" and left
  -- a wide gap (TASK-278 shots).
  local hint_text = "Use HERO ROOM to select your hero."
  if M.local_player_id == 1 then
    hint_text = hint_text .. " Close and pick a level."
  else
    hint_text = hint_text .. " Waiting for the host."
  end
  local hint = fit_one_line(create_label(hint_text, sw - 2 * LINE_MARGIN, HINT_H, 11))
  hint.pos = v(LINE_MARGIN, sh - HINT_OFFSET)
  hint.colors.text = {255, 215, 0, 200}
  M.panel:add_child(hint)

  -- Close button
  local close_btn = create_button("CLOSE", function(self, button, x, y)
    pcall(function() S:queue("GUIButtonCommon") end)
    M.hide()
  end)
  close_btn.pos = v(sw / 2 - 100, sh - 90)
  M.panel:add_child(close_btn)

  -- Disconnect button
  local dc_btn = create_button("DISCONNECT", function(self, button, x, y)
    pcall(function() S:queue("GUIButtonCommon") end)
    M.disconnect()
  end)
  dc_btn.pos = v(sw / 2 + 100, sh - 90)
  M.panel:add_child(dc_btn)
end

--------------------------------------------------------------------------------
-- TASK-258: "can't join" view (joiner) and refused-joiner line (host).
-- Texts are docs/design/addons-and-versions.md R3. Reasons and fields come from
-- transport.get_version_refusal() / get_recent_refusals(); every field there
-- already passed version_check's shape checks (nil when it did not).
--------------------------------------------------------------------------------

local VERSION_HEADER = "CAN'T JOIN"
local VERSION_HEADER_W = 220
local VERSION_FRIEND_Y = 105
local VERSION_YOU_Y = 135
local VERSION_MSG_POS = { x = 60, y = 175 }
-- TASK-311: 165 high shrank the longest addon list (6 lines of 32-character
-- ids and 16-character versions, then "and N more") to font 10.7 of 19.7.
-- The button sits at sh - 90 (top ~449, as CLOSE in the lobby), so the box
-- runs 175..425.
local VERSION_MSG_SIZE = { x = 600, y = 250 }
local VERSION_BUTTON_DY = 90
local VERSION_MSG_FONT = 14
local SHORT_BUILD_LEN = 6         -- R3 shows builds as 6 hex
local MAX_ADDON_LINES = 6         -- R3: then "and N more"
local MAX_SHOWN_PATH = 60
local MAX_SHOWN_ADDON_ID = 32     -- S258-3: host text on screen is clipped
local MAX_SHOWN_ADDON_VER = 16
local MAX_SHOWN_NAME = 32
local FRIEND_COLOR = {255, 150, 100, 255}   -- the lobby's peer colour
local YOU_COLOR = {100, 150, 255, 255}      -- the lobby's local colour
local MSG_COLOR = {230, 230, 230, 255}
local REFUSAL_LINES = 2
local REFUSAL_POLL_S = 1

-- Host line: what the refused joiner has to do, from the joiner's side.
local HOST_REFUSAL_TEXT = {
  older = "they need to update (open Rally)",
  newer = "they have a newer version; update yours (open Rally)",
  build = "different co-op files",
  game = "different game version",
  addons = "different Rules addons",
  shadow = "files on their PC change the co-op mod",
  host_shadow = "files in your save folder change the co-op mod",
  content = "different game files; both need the same mods",
  custom_script = "different script mods; both need the same ones",
  ruleset = "they started in Classic Co-op",   -- W15 fix-now 1 (TASK-710)
  bad = "version details this build can't read",
}

local function get_version_check()
  local ok, vc = pcall(require, "mod.net.version_check")
  if ok and type(vc) == "table" then return vc end
  return nil
end

-- Host line for our own shadow files, by kind (TASK-259 WARDEN-179 b).
local HOST_SHADOW_TEXT = {
  boot = "a file in your boot folder changes the co-op mod; delete it, restart",
  capped = "too many files in your save folder to check",
  failed = "your file check failed; restart the game",
}

-- version_check's mark for a module that was loaded before the scan; only
-- debug_eval gets it, and only the boot folder can supply it (main.lua:3).
local PRELOADED_SUFFIX = " (already loaded)"

-- Our shadow file, by kind: "save" (save-folder file), "boot" (the boot
-- folder: version_check BOOT_LABEL, or a module already loaded at boot),
-- "capped" (SHADOW_CAPPED) or "failed" (SHADOW_FAILED), plus the relative
-- path for save and boot hits.
local function shadow_kind()
  local vc = get_version_check()
  local p = vc and vc.shadow_path
  if type(p) ~= "string" then return "save", "mod/" end
  local boot = vc.BOOT_LABEL
  if type(boot) == "string" and boot ~= "" and p:sub(1, #boot) == boot then
    return "boot", p:sub(#boot + 1)
  end
  if #p > #PRELOADED_SUFFIX and p:sub(-#PRELOADED_SUFFIX) == PRELOADED_SUFFIX then
    return "boot", p:sub(1, #p - #PRELOADED_SUFFIX):gsub("%.", "/") .. ".lua"
  end
  if p == vc.SHADOW_FAILED then return "failed" end
  if p == vc.SHADOW_CAPPED then return "capped" end
  return "save", p
end

-- s cut to at most n bytes, "..." marking a cut. A UTF-8 character split by
-- the cut is dropped whole: Love 0.10.2's printf raises on invalid UTF-8.
local function clip(s, n)
  s = tostring(s or "")
  if #s <= n then return s end
  local cut = s:sub(1, n)
  local next_byte = s:byte(n + 1)
  if next_byte >= 0x80 and next_byte <= 0xBF then  -- the cut split a character
    cut = cut:gsub("[\192-\255][\128-\191]*$", "")
  end
  return cut .. "..."
end

-- TASK-311: an error for a one-line label: no control characters (a newline
-- faked a second line) and cut by character, not by byte (see clip).
local function error_text(e, n)
  return clip((tostring(e):gsub("%c", " ")), n)
end

local function short_build(b)
  if type(b) ~= "string" then return "?" end
  if b == "unpinned" then return b end
  return b:sub(1, SHORT_BUILD_LEN)
end

-- "v0.3.0", "v0.3.0 (build a1b2c3)" or "test build a1b2c3".
local function side_text(f, show_build)
  if type(f) ~= "table" or not f.v then return "unknown version" end
  if f.v == "dev" then return "test build " .. short_build(f.b) end
  local s = "v" .. f.v
  if show_build then s = s .. " (build " .. short_build(f.b) .. ")" end
  return s
end

-- "id@1.2.0#hash8,..." -> {id = {ver, hash}}, ids sorted.
local function parse_addons(a)
  local map, ids = {}, {}
  if type(a) ~= "string" then return map, ids end
  for item in a:gmatch("[^,]+") do
    local id, ver, hash = item:match("^([^@#]+)@([^#]*)#?(.*)$")
    if id then id = clip(id, MAX_SHOWN_ADDON_ID) end
    if id and not map[id] then
      map[id] = { ver = clip(ver, MAX_SHOWN_ADDON_VER), hash = hash }
      ids[#ids + 1] = id
    end
  end
  table.sort(ids)
  return map, ids
end

-- R3 addon lines: Missing / Different / Extra, at most MAX_ADDON_LINES.
local function addon_lines(mine_a, host_a)
  local mine, mine_ids = parse_addons(mine_a)
  local host, host_ids = parse_addons(host_a)
  local lines = {}
  for _, id in ipairs(host_ids) do
    local h, m = host[id], mine[id]
    if not m then
      lines[#lines + 1] = string.format("Missing: %s %s (host has it)", id, h.ver)
    elseif m.ver ~= h.ver then
      lines[#lines + 1] = string.format("Different: %s (you %s, host %s)", id, m.ver, h.ver)
    elseif m.hash ~= h.hash then
      lines[#lines + 1] = string.format("Different: %s (your files differ from the host's)", id)
    end
  end
  for _, id in ipairs(mine_ids) do
    if not host[id] then
      lines[#lines + 1] = string.format("Extra: %s (host doesn't have it)", id)
    end
  end
  if #lines == 0 then
    return "Your Rules addons differ from your friend's. Install the same ones on both."
  end
  local shown = {}
  for i = 1, math.min(#lines, MAX_ADDON_LINES) do shown[i] = lines[i] end
  if #lines > MAX_ADDON_LINES then
    shown[#shown + 1] = string.format("and %d more", #lines - MAX_ADDON_LINES)
  end
  return table.concat(shown, "\n")
end

-- TASK-287: the custom_script message. cs_name gives "" for none, nil for a
-- script that side can't check; the name is already a short plain file name.
local function script_lines(mine_cs, host_cs)
  local vc = get_version_check()
  local mn = vc and vc.cs_name and vc.cs_name(mine_cs)
  local hn = vc and vc.cs_name and vc.cs_name(host_cs)
  if vc and mn == nil then
    return "You run a script mod this build can't check.\nRemove it, then join again."
  elseif vc and hn == nil then
    return "Your friend runs a script mod this build can't check.\n"
      .. "They need to remove it, then you can join."
  elseif mn and mn ~= "" and hn == "" then
    return string.format("You run the script mod %s and your friend doesn't.\n"
      .. "Remove it, or both install the same one.", mn)
  elseif mn == "" and hn and hn ~= "" then
    return string.format("Your friend runs the script mod %s and you don't.\n"
      .. "Install the same one, or they remove it.", hn)
  elseif mn and mn ~= "" and mn == hn then
    return string.format("Your script mod %s differs from your friend's.\n"
      .. "Install the same version on both, or remove it.", mn)
  elseif mn and mn ~= "" and hn and hn ~= "" then
    return string.format("You run the script mod %s, your friend runs %s.\n"
      .. "Use the same one on both, or remove them.", mn, hn)
  end
  return "Your script mods differ from your friend's.\n"
    .. "Install the same ones on both, or remove them."
end

-- TASK-405: on-screen campaign names (docs/design/fuse.md: release order,
-- never the series name). The one table for every One Kingdom refusal line.
local CAMPAIGN_NAMES = { kr2 = "Frontiers", kr3 = "Origins" }
local CAMPAIGN_ORDER = { "kr2", "kr3" }

-- "kr2,kr3" -> "Frontiers, Origins" in release order, unknown ids dropped;
-- nil when none is known.
local function campaign_list(ids)
  local seen = {}
  for id in tostring(ids or ""):gmatch("[^,]+") do seen[id] = true end
  local names = {}
  for _, id in ipairs(CAMPAIGN_ORDER) do
    if seen[id] then names[#names + 1] = CAMPAIGN_NAMES[id] end
  end
  if #names == 0 then return nil end
  return table.concat(names, ", ")
end

-- True when this side's session is a One Kingdom (mod/coop/fuse.lua).
local function in_one_kingdom()
  local ok, fuse = pcall(require, "mod.coop.fuse")
  if not ok or type(fuse) ~= "table" then return false end
  local is_on = fuse.is_one_kingdom
  if type(is_on) ~= "function" then return false end
  local ok2, on = pcall(is_on)
  return ok2 and on == true
end

-- TASK-405 (fuse.md J3, WARDEN-281): version_check's "missing=<ids>" and
-- "version=<id>". A One Kingdom fuses every campaign this PC has, so a
-- missing one there is one we don't have. Outside a One Kingdom nothing else
-- is loaded, so the joiner may own it: tell them to start a One Kingdom,
-- never that they don't have it. nil for any other reason.
local function campaign_message(reason)
  local ids = reason:match("^missing=(.*)$")
  if ids then
    local names = campaign_list(ids)
    if not names then return nil end
    if not in_one_kingdom() then
      return "Your friend is playing One Kingdom.\n"
        .. "Start One Kingdom from the launcher to join."
    end
    return "You don't have: " .. names .. "."
  end
  local id = reason:match("^version=(.*)$")
  local name = id and CAMPAIGN_NAMES[id]
  if name then
    return "Your " .. name .. " is a different version from your friend's.\n"
      .. "Let Steam update both copies, then try again."
  end
  return nil
end

-- The R3 message for a refusal. Older/newer break after the first sentence so
-- the action never wraps alone (batch 4 shot: a lone "update.").
local function refusal_message(r)
  local mine, host = r.mine or {}, r.host or {}
  local reason = r.reason
  local campaign = type(reason) == "string" and campaign_message(reason)
  if campaign then
    return campaign
  elseif reason == "older" then
    return string.format("Your friend has %s, you have %s.\nQuit and open Rally to update.",
      side_text(host), side_text(mine))
  elseif reason == "newer" then
    return string.format("Your friend has %s.\nThey need to update to %s (open Rally).",
      side_text(host), side_text(mine))
  elseif reason == "build" then
    return string.format("Your co-op files differ from your friend's (build %s vs %s). "
      .. "Install the same build on both.", short_build(mine.b), short_build(host.b))
  elseif reason == "game" then
    return "Your game versions differ. Let Steam finish updating, then open Rally."
  elseif reason == "addons" then
    return addon_lines(mine.a, host.a)
  elseif reason == "shadow" then
    -- The scan runs once per game start, so every fix ends in a restart.
    local kind, path = shadow_kind()
    if kind == "failed" then
      return "The co-op mod's file check failed.\n"
        .. "Restart the game and try again."
    elseif kind == "capped" then
      return "Your game's save folder has too many files for the co-op mod to check.\n"
        .. "Move them into rally-addons or delete them, then restart the game."
    elseif kind == "boot" then
      return "A file in your game's boot folder changes the co-op mod: "
        .. clip(path, MAX_SHOWN_PATH) .. ".\n"
        .. "That folder is in AppData, named like the game's .exe. "
        .. "Delete the file, then restart the game."
    end
    return "Files in your game's save folder change the co-op mod: "
      .. clip(path, MAX_SHOWN_PATH) .. ".\n"
      .. "Move them into rally-addons or delete them, then restart the game."
  elseif reason == "host_shadow" then
    -- Only s=1 arrives, not the host's kind: keep it general.
    return "Files on the host's PC change the co-op mod.\n"
      .. "They need to fix it before you can join."
  elseif reason == "content" then
    return "Your game files differ from your friend's, likely a mod that changes the game.\n"
      .. "Install the same mods on both, or remove them and verify the game files in Steam."
  elseif reason == "custom_script" then
    return script_lines(mine.cs, host.cs)
  elseif reason == "ruleset" then
    -- W15 fix-now 1 (TASK-710): the text lives with the reason code.
    local vc = get_version_check()
    local text = vc and vc.RULESET_REFUSAL_TEXT
    if type(text) == "string" and text ~= "" then return text end
  end
  return "Your friend's game sent version details this build can't read. "
    .. "Install the same build on both."
end

-- Director quit (services:shutdown, then love.event.quit; all/director.lua:160).
local function quit_game()
  local d = package.loaded["director"]
  local ok = false
  if type(d) == "table" and type(d.quit) == "function" then
    ok = pcall(d.quit, d)
  end
  if not ok then pcall(love.event.quit) end
end

-- R1.3: note the host's release version for the launcher, then quit.
local function quit_and_update(r)
  local vc = get_version_check()
  local host_v = r and r.host and r.host.v
  if vc then
    local ok, err = pcall(vc.write_update_hint, host_v)
    if not ok then pcall(logger_log.error, "update note failed: %s", tostring(err)) end
  end
  log("Quit and update pressed")
  quit_game()
end

local function open_save_folder()
  local ok, err = pcall(function()
    love.system.openURL("file:///" .. love.filesystem.getSaveDirectory())
  end)
  if not ok then pcall(logger_log.error, "open save folder failed: %s", tostring(err)) end
end

local function build_version_refused(r)
  if not M.panel then return end
  clear_panel()

  local sw = M.panel.size.x
  local sh = M.panel.size.y

  add_header(VERSION_HEADER, VERSION_HEADER_W, 50)

  local show_build = r.reason == "build"
  local friend = create_label("Your friend (host): " .. side_text(r.host, show_build), sw, 26, 14)
  friend.pos = v(0, VERSION_FRIEND_Y)
  friend.colors.text = FRIEND_COLOR
  M.panel:add_child(friend)

  local you = create_label("You: " .. side_text(r.mine, show_build), sw, 26, 14)
  you.pos = v(0, VERSION_YOU_Y)
  you.colors.text = YOU_COLOR
  M.panel:add_child(you)

  local msg = create_label(refusal_message(r), VERSION_MSG_SIZE.x, VERSION_MSG_SIZE.y,
    VERSION_MSG_FONT)
  msg.pos = v(VERSION_MSG_POS.x, VERSION_MSG_POS.y)
  msg.colors.text = MSG_COLOR
  msg.fit_size = true          -- shrink rather than run past the box
  M.panel:add_child(msg)

  local text, on_press
  local shadow_in_save = false
  if r.reason == "shadow" then
    local kind = shadow_kind()
    shadow_in_save = kind == "save" or kind == "capped"
  end
  if r.reason == "older" then
    text = "QUIT AND UPDATE"
    on_press = function() quit_and_update(r) end
  elseif shadow_in_save then
    text = "OPEN FOLDER"
    on_press = function()
      open_save_folder()
      M.state = "MENU"
      build_menu()
    end
  else
    text = "OK"
    on_press = function()
      M.state = "MENU"
      build_menu()
    end
  end
  local btn = create_button(text, function(self, button, x, y)
    pcall(function() S:queue("GUIButtonCommon") end)
    on_press()
  end)
  if btn then
    btn.pos = v(sw / 2, sh - VERSION_BUTTON_DY)
    M.panel:add_child(btn)
  end
end

-- Joiner: the host refused our build. Leave the lobby (the refusal survives
-- disconnect) and show why. Runs once per refusal.
local function show_version_refusal(r)
  M._shown_refusal = r
  log("Showing version refusal: %s", tostring(r.reason))
  if not M.panel then
    M.state = "HIDDEN"
    M.show()
  end
  M.disconnect()
  M.state = "VERSION"
  local ok, err = pcall(build_version_refused, r)
  if not ok then
    pcall(logger_log.error, "version view failed: %s", tostring(err))
    M.state = "MENU"
    build_menu()
  end
end

-- Host: the refused-joiner lines for the HOSTING panel, newest last.
-- S258-2: the Steam ID is only a lookup key here; the line shows the Steam
-- name (or "A player") and the ID never reaches the screen or a log line.
-- S258S-2: cleared by build_hosting and M.hide (lobby closed, level start).
M._refusal_names = {}   -- steam_id -> shown name
local UNKNOWN_PLAYER = "A player"

-- S258S-1, TASK-563: a Steam name goes through the shared name filter (bad
-- UTF-8, control, invisible or bidi characters give "A player"). It keeps
-- one character over MAX_SHOWN_NAME so clip still marks a cut with "...".
local function refused_name(sid)
  if M._refusal_names[sid] then return M._refusal_names[sid] end
  local name = nil
  pcall(function()
    local sl = package.loaded["mod.net.steam_lobby"]
    if sl and sl.get_persona_name then name = sl.get_persona_name(sid) end
  end)
  if type(name) ~= "string" or name == "" then return UNKNOWN_PLAYER end
  name = clip(name_filter.sanitize(name, UNKNOWN_PLAYER, MAX_SHOWN_NAME + 1), MAX_SHOWN_NAME)
  M._refusal_names[sid] = name
  return name
end

local function host_refusal_text()
  if not (transport and transport.get_recent_refusals) then return "" end
  local ok, list = pcall(transport.get_recent_refusals)
  if not ok or type(list) ~= "table" then return "" end
  local lines = {}
  for i = math.max(1, #list - REFUSAL_LINES + 1), #list do
    local e = list[i]
    local who = refused_name(e.steam_id)
    if e.v then who = who .. " (" .. (e.v == "dev" and "test build" or ("v" .. e.v)) .. ")" end
    local what = HOST_REFUSAL_TEXT[e.reason] or HOST_REFUSAL_TEXT.bad
    if e.reason == "host_shadow" then
      what = HOST_SHADOW_TEXT[shadow_kind()] or what
    end
    lines[#lines + 1] = "Couldn't join: " .. who .. ": " .. what
  end
  return table.concat(lines, "\n")
end

local function update_host_refusals()
  if not M.refusal_label then return end
  local now = love.timer.getTime()
  if M._refusal_polled_at and now - M._refusal_polled_at < REFUSAL_POLL_S then return end
  M._refusal_polled_at = now
  M.refusal_label.text = host_refusal_text()
end

-- Refresh the connected display (called when hero selections change)
function M.refresh_connected()
  if M.state == "CONNECTED" then
    build_connected()
  elseif M.state == "HIDDEN" then
    -- Mark dirty so we rebuild when lobby is shown again
    M._connected_dirty = true
  end
end

--------------------------------------------------------------------------------
-- Public API
--------------------------------------------------------------------------------

--------------------------------------------------------------------------------
-- TASK-313: the friends tab (docs/design/steam-friends-invites.md build step
-- 5; security S325-2). MENU's FRIENDS button opens it.
-- - A name is only ever a label's text: never a format string, never logged
--   (log lines give counts), clipped by character like the lobby's other
--   peer text. Only the shown page's rows are built, so at most
--   FRIENDS_PAGE_ITEMS names are ever drawn.
-- - With no Steam friend online the tab shows one dim line (FRIENDS_EMPTY).
-- - In an autotest run names show as "Friend 1", "Friend 2" (screenshots).
-- - Steam friends (design R1) come first, from transport.friend_rows()
--   (TASK-313 step 5 reader): groups In Rally, Playing Kingdom Rush and
--   Online, with the reader's own group labels and lines. An In Rally row
--   may have INVITE or JOIN; each runs only from its click (S308-M6), with
--   the row's handle read at click time. Closing the tab calls
--   clear_friend_rows(). Invite and join results show on the tab's own
--   result line in fixed words (show_message works on MENU only).
-- - Pages hold FRIENDS_PAGE_ITEMS lines, headings included; a page that
--   starts inside a group repeats its heading.
-- Names stay in module locals, not fields of M.
--------------------------------------------------------------------------------
local FRIENDS_HEADER, FRIENDS_HEADER_W = "FRIENDS", 200
local FRIENDS_ITEMS_Y, FRIENDS_ROW_STEP, FRIENDS_ROW_H = 100, 36, 28
local FRIENDS_PAGE_ITEMS = 8          -- headings and rows: last ends 100 + 7 x 36 + 28 = 380
local FRIENDS_NAME_W = 270            -- x 60..330
local FRIENDS_LINE_X, FRIENDS_LINE_W = 340, 222    -- x 340..562, right aligned
local FRIENDS_BUTTON_X = 615          -- INVITE/JOIN centre (GGOptionsButton anchor)
local FRIENDS_BUTTON_SCALE = 0.45     -- 194x76 -> 87x34: x 571..659, inside one 36 step
local FRIENDS_RESULT_Y, FRIENDS_RESULT_H = 386, 24   -- 386..410, note at 414
local FRIENDS_RESULT_W = 390          -- x 60..450
local FRIENDS_PAGE_X, FRIENDS_PAGE_W = 460, 200    -- "Page n of m", x 460..660
local FRIENDS_BUTTONS_DY = 90         -- as CLOSE/DISCONNECT in the lobby
local FRIENDS_BUTTONS_DX = 110
local FRIENDS_REFRESH_S = 2
local STEAM_GROUPS = { "rally", "playing", "online" }   -- design R1 order
local FRIENDS_EMPTY = "None of your Steam friends are online."
local FRIENDS_SHOT_NAME = "Friend "
local FRIENDS_RESULT = {
  added = "Invite sent.",
  connecting = "Connecting to your friend...",
  join_failed = "Couldn't reach your friend.",
  invite_failed = "Couldn't send the invite.",
  ["stale row"] = "The list changed. Try again.",
  ["not invitable"] = "They can't be invited right now.",
  ["not joinable"] = "Their game can't be joined now.",
  ["no free seat"] = "No free seat.",
  ["invites full"] = "No free seat.",
  busy = "Leave your game first.",
}
local FRIENDS_RESULT_OK = { added = true, connecting = true }
local FRIENDS_NAME_COLOR = {230, 230, 230, 255}
local FRIENDS_STATE_COLOR = {100, 220, 100, 255}
local FRIENDS_DIM_COLOR = {160, 160, 160, 255}
local FRIENDS_GROUP_COLOR = {255, 215, 0, 255}
local FRIENDS_ERROR_COLOR = {220, 80, 80, 255}

local steam_rows = {}         -- transport.friend_rows() rows, handles current
local friends_sig = nil       -- what the shown rows were built from
local friends_checked_at = nil
M._friends_page = 1
M._friends_result = nil       -- a FRIENDS_RESULT key, or nil

-- An autotest run (init's M.autotest): screenshots show stand-in names.
local function is_shot_mode()
  local mp = package.loaded["mod.init"]
  if type(mp) ~= "table" then mp = rawget(_G, "_kr_mp") end
  return type(mp) == "table" and mp.autotest ~= nil
end

-- The Steam rows with a known group, a name, a line and a handle; never
-- throws. Empty until the reader is in transport.
local function read_steam_rows()
  if not (transport and type(transport.friend_rows) == "function") then return {} end
  local texts = transport.FRIEND_GROUP_TEXT
  if type(texts) ~= "table" then return {} end
  local ok, rows = pcall(transport.friend_rows)
  if not ok or type(rows) ~= "table" then return {} end
  local out = {}
  for _, r in ipairs(rows) do
    if type(r) == "table" and type(r.name) == "string" and r.name ~= ""
        and type(texts[r.group]) == "string" and type(r.line) == "string"
        and r.handle ~= nil then
      out[#out + 1] = { name = r.name, group = r.group, line = r.line,
        can_invite = r.can_invite == true, can_join = r.can_join == true, handle = r.handle }
    end
  end
  return out
end

-- What the page is built from (handles left out: they change each read).
local function rows_sig(srows)
  local parts = {}
  for _, r in ipairs(srows) do
    parts[#parts + 1] = table.concat({ r.group, r.line, tostring(r.can_invite),
      tostring(r.can_join), r.name }, "\0")
  end
  return table.concat(parts, "\1")
end

-- Every line of the tab in order: { head = text }, { empty = text } or a
-- row { steam = i } with n (its number among the rows) and group_head (the
-- heading it sits under).
local function friend_items()
  local items, n = {}, 0
  local texts = transport and transport.FRIEND_GROUP_TEXT or {}
  for _, g in ipairs(STEAM_GROUPS) do
    local head = nil
    for i, r in ipairs(steam_rows) do
      if r.group == g then
        if not head then
          head = texts[g]
          items[#items + 1] = { head = head }
        end
        n = n + 1
        items[#items + 1] = { steam = i, n = n, group_head = head }
      end
    end
  end
  if #items == 0 then items[1] = { empty = FRIENDS_EMPTY } end
  return items
end

-- Items cut into pages: a heading never ends a page, and a page that starts
-- inside a group repeats that group's heading.
local function friend_pages(items)
  local pages, cur = {}, nil
  for _, it in ipairs(items) do
    local full = cur and (#cur >= FRIENDS_PAGE_ITEMS
      or (it.head and #cur >= FRIENDS_PAGE_ITEMS - 1))
    if not cur or full then
      cur = {}
      pages[#pages + 1] = cur
      if not it.head and it.group_head then cur[1] = { head = it.group_head } end
    end
    cur[#cur + 1] = it
  end
  return pages
end

-- Drops the rows (transport forgets its too).
local function drop_friends()
  steam_rows, friends_sig, friends_checked_at = {}, nil, nil
  M._friends_result = nil
  M._friends_result_label = nil
  if transport and type(transport.clear_friend_rows) == "function" then
    pcall(transport.clear_friend_rows)
  end
end

-- The tab's result line: { text, ok } kept across rebuilds until the tab
-- closes. Tab results are fixed words; show_message's text lands here too.
local function show_friends_result(text, ok)
  M._friends_result = { text = text, ok = ok }
  local lbl = M._friends_result_label
  if lbl then
    lbl.text = text
    local c = ok and FRIENDS_GROUP_COLOR or FRIENDS_ERROR_COLOR
    lbl.colors.text = {c[1], c[2], c[3], c[4]}
  end
end

local function set_friends_result(key)
  if not FRIENDS_RESULT[key] then key = "invite_failed" end
  show_friends_result(FRIENDS_RESULT[key], FRIENDS_RESULT_OK[key] == true)
end

-- INVITE on Steam row idx (its click only). "host": we weren't hosting, so
-- the invite is armed and hosting starts now.
local function friends_invite(idx)
  local r = steam_rows[idx]
  if not (r and transport and type(transport.invite_friend_row) == "function") then
    set_friends_result("invite_failed")
    return
  end
  local ok, done, how = pcall(transport.invite_friend_row, r.handle)
  if not ok then
    set_friends_result("invite_failed")
  elseif done and how == "host" then
    log("Friends tab: invite armed, hosting")
    drop_friends()
    M.start_hosting()
  elseif done then
    set_friends_result("added")
  else
    set_friends_result(how)
  end
end

-- JOIN on Steam row idx (its click only): a direct connect, as a typed
-- Steam ID does in submit_join. The peer's error text is never shown.
local function friends_join(idx)
  local r = steam_rows[idx]
  if not (r and transport and type(transport.join_friend_row) == "function") then
    set_friends_result("join_failed")
    return
  end
  pcall(function()
    transport.on_peer_connected = function(pid, steam_id)
      log("Connected to host! pid=%d", pid)
      M.local_player_id = transport.get_player_id()
      M.connected_players[pid] = true
      M.state = "CONNECTED"
      build_connected()
    end
  end)
  set_friends_result("connecting")
  local ok, res, why = pcall(transport.join_friend_row, r.handle, function(success)
    if success then
      pcall(function() lockstep.init_with_transport() end)
    elseif M.state == "FRIENDS" then
      set_friends_result("join_failed")
    elseif M.state == "JOINING" then
      M.error_message = FRIENDS_RESULT.join_failed
      if M.error_label then M.error_label.text = M.error_message end
    end
  end)
  if not ok then
    set_friends_result("join_failed")
  elseif res == false then
    set_friends_result(FRIENDS_RESULT[why] and why or "join_failed")
  elseif M.state == "FRIENDS" then
    -- WARDEN-194: on to JOINING, as a typed Steam ID in submit_join, so
    -- M.update pumps transport.update() (the reply and the timeout). The
    -- connect has started, so the rows (and handles) can go now.
    log("Friends tab: direct connect started")
    drop_friends()
    M.state = "JOINING"
    M.input_lobby_id = ""
    M.error_message = nil
    M.status_message = "Direct connecting..."
    if not pcall(build_joining) then pcall(logger_log.error, "joining view failed") end
  end
end

local function friends_label(text, x, y, w, h, size, color, align)
  local lbl = fit_one_line(create_label(text, w, h, size))
  lbl.pos = v(x, y)
  lbl.text_align = align
  lbl.colors.text = {color[1], color[2], color[3], color[4]}
  M.panel:add_child(lbl)
  return lbl
end

-- SENTINEL-134: a name is cut by pixel width at the label's own font
-- (GGLabel:get_text_width, gg_views.lua:303), a character at a time, so
-- fit_lines never has to shrink it. The text stays the label's text only.
local function clip_name_to_width(lbl, w)
  local text = lbl.text
  local ok, tw = pcall(lbl.get_text_width, lbl, text)
  if not ok or type(tw) ~= "number" or tw <= w then return end
  local base = text
  for _ = 1, MAX_SHOWN_NAME do
    base = base:gsub("[\192-\255][\128-\191]*$", "")
    if base == text then base = base:sub(1, -2) end
    text = base
    local ok2, tw2 = pcall(lbl.get_text_width, lbl, base .. "...")
    if not ok2 or type(tw2) ~= "number" or tw2 <= w or base == "" then break end
  end
  lbl.text = base .. "..."
end

local function build_friends()
  if not M.panel then return end
  clear_panel()
  local sw, sh = M.panel.size.x, M.panel.size.y

  add_header(FRIENDS_HEADER, FRIENDS_HEADER_W, 50)

  local all_pages = friend_pages(friend_items())
  local pages = #all_pages
  local page = math.min(math.max(1, M._friends_page), pages)
  M._friends_page = page

  local shots = is_shot_mode()
  local wide = sw - 2 * LINE_MARGIN
  for k, it in ipairs(all_pages[page]) do
    local y = FRIENDS_ITEMS_Y + (k - 1) * FRIENDS_ROW_STEP
    if it.head then
      friends_label(it.head, LINE_MARGIN, y, wide, FRIENDS_ROW_H, 14, FRIENDS_GROUP_COLOR, "left")
    elseif it.empty then
      friends_label(it.empty, LINE_MARGIN, y, wide, FRIENDS_ROW_H, 13, FRIENDS_DIM_COLOR, "left")
    else
      local r = steam_rows[it.steam]
      local name = shots and (FRIENDS_SHOT_NAME .. it.n) or clip(r.name, MAX_SHOWN_NAME)
      clip_name_to_width(friends_label(name, LINE_MARGIN, y, FRIENDS_NAME_W, FRIENDS_ROW_H,
        14, FRIENDS_NAME_COLOR, "left"), FRIENDS_NAME_W)
      friends_label(r.line, FRIENDS_LINE_X, y, FRIENDS_LINE_W, FRIENDS_ROW_H, 11,
        r.group == "rally" and FRIENDS_STATE_COLOR or FRIENDS_DIM_COLOR, "right")
      if r.can_join or r.can_invite then
        local idx, join = it.steam, r.can_join
        local b = create_button(join and "JOIN" or "INVITE", function(self, button, x, y2)
          pcall(function() S:queue("GUIButtonCommon") end)
          if join then friends_join(idx) else friends_invite(idx) end
        end)
        at_map_size(b, FRIENDS_BUTTON_SCALE)
        b.pos = v(FRIENDS_BUTTON_X, y + FRIENDS_ROW_H / 2)
        M.panel:add_child(b)
      end
    end
  end

  M._friends_result_label = friends_label("", LINE_MARGIN, FRIENDS_RESULT_Y,
    FRIENDS_RESULT_W, FRIENDS_RESULT_H, 12, FRIENDS_GROUP_COLOR, "left")
  if M._friends_result then
    show_friends_result(M._friends_result.text, M._friends_result.ok)
  end
  if pages > 1 then
    friends_label(string.format("Page %d of %d", page, pages), FRIENDS_PAGE_X,
      FRIENDS_RESULT_Y, FRIENDS_PAGE_W, FRIENDS_RESULT_H, 12, FRIENDS_DIM_COLOR, "right")
  end

  local back = create_button("BACK", function(self, button, x, y)
    pcall(function() S:queue("GUIButtonCommon") end)
    M.leave_friends()
  end)
  back.pos = v(pages > 1 and (sw / 2 - FRIENDS_BUTTONS_DX) or sw / 2, sh - FRIENDS_BUTTONS_DY)
  M.panel:add_child(back)
  if pages > 1 then
    local nxt = create_button("NEXT", function(self, button, x, y)
      pcall(function() S:queue("GUIButtonCommon") end)
      M._friends_page = M._friends_page % pages + 1
      build_friends()
    end)
    nxt.pos = v(sw / 2 + FRIENDS_BUTTONS_DX, sh - FRIENDS_BUTTONS_DY)
    M.panel:add_child(nxt)
  end
end

-- Opens the tab from MENU. True when it is on screen.
function M.show_friends()
  if not M.panel then return false end
  M.state = "FRIENDS"
  M._friends_page = 1
  M._friends_result = nil
  steam_rows = read_steam_rows()
  friends_sig = rows_sig(steam_rows)
  friends_checked_at = love.timer.getTime()
  local ok = pcall(build_friends)
  if not ok then
    pcall(logger_log.error, "friends tab failed")
    M.leave_friends()
    return false
  end
  log("Friends tab: %d steam friends", #steam_rows)
  return true
end

-- Back to MENU (BACK, Esc).
function M.leave_friends()
  drop_friends()
  M.state = "MENU"
  build_menu()
end

-- From M.update while the tab is open: new rows rebuild the page.
local function refresh_friends()
  local t = love.timer.getTime()
  if friends_checked_at and t - friends_checked_at < FRIENDS_REFRESH_S
      and t >= friends_checked_at then
    return
  end
  friends_checked_at = t
  local srows = read_steam_rows()
  local sig = rows_sig(srows)
  if sig == friends_sig then
    steam_rows = srows           -- same rows keep the page; handles stay current
    return
  end
  -- S313T-1: the new rows are kept only if the page built from them; a
  -- failed build goes back to the old rows and rebuilds their page, so no
  -- button points at a row it wasn't built for. If that fails too, the
  -- tab closes.
  local old_srows, old_sig = steam_rows, friends_sig
  steam_rows, friends_sig = srows, sig
  if pcall(build_friends) then return end
  pcall(logger_log.error, "friends tab refresh failed")
  steam_rows, friends_sig = old_srows, old_sig
  if not pcall(build_friends) then M.leave_friends() end
end

-- TASK-311: the lobby window is not scaled with the screen; the panel is
-- 720x570 screen px at every size. Below about 590 px high (the game allows
-- windows down to 640x480) its header and bottom row ran off the screen. The
-- panel now shrinks to fit (never grows), and the window is centred on it.
-- KView hit tests divide by a child's scale, so clicks still land.
local PANEL_SCREEN_MARGIN = 8
M.panel_scale = nil

-- TASK-319 (WARDEN-191 item 1): a one-line message in MENU that a release
-- build draws, for callers outside the lobby (the invite code's host
-- failures). Cleared by the next lobby action: a click or key in the lobby,
-- or closing it. The text is shown as plain text only (S325-2): never a
-- format string, never logged.
M.message = nil
M.message_label = nil

local function clear_message()
  M.message = nil
  if M.message_label then M.message_label.text = "" end
end

-- TASK-336j: the panel at map size on this screen. The sprite's size here
-- is ss.size x ss.ref_scale (kui.lua:676-683); image_scale stretches the
-- draw to PANEL_W wide and the panel (and window) take that size, so every
-- view's 720x570 layout fits the wood on the map and in a level alike.
-- Without a sprite frame (stub views) it keeps its size and unit_k is 1.
local function normalise_panel()
  M.unit_k = 1
  local p = M.panel
  local ss = p and p.image_ss
  local rs = ss and (ss.ref_scale or 1)
  local sz = ss and ss.size
  if type(rs) ~= "number" or type(sz) ~= "table" then return end
  local w, h = sz[1] and sz[1] * rs, sz[2] and sz[2] * rs
  if type(w) ~= "number" or type(h) ~= "number" or w <= 0 or h <= 0 then return end
  local k = PANEL_W / w
  if k ~= k or k == math.huge then return end
  M.unit_k = k
  p.image_scale = k
  p.size.x, p.size.y = PANEL_W, h * k
  if M.window and M.window.size then
    M.window.size.x, M.window.size.y = p.size.x, p.size.y
  end
end

local function fit_panel()
  normalise_panel()
  local w, h = love.graphics.getWidth(), love.graphics.getHeight()
  local ps = M.panel.size
  local s = math.min(1, (w - 2 * PANEL_SCREEN_MARGIN) / ps.x,
    (h - 2 * PANEL_SCREEN_MARGIN) / ps.y)
  M.panel_scale = s
  M.panel.scale = v(s, s)
  M.window.origin = v((w - ps.x * s) / 2, (h - ps.y * s) / 2)
end

function M.show()
  log("show() called, state=%s, _hidden_from_state=%s", M.state, tostring(M._hidden_from_state))
  if M.state ~= "HIDDEN" then return end

  if not load_dependencies() then
    log("ERROR: Could not load dependencies")
    return
  end

  -- Note: only use sprites from atlases already loaded on map screen
  -- (screen_map, view_options). Don't load extra atlases — causes KUI conflicts.

  -- Create KWindow as root container, and KImageView panel inside
  if not M.window then
    -- Create the panel with game's options background sprite
    M.panel = KImageView:new("options_bg_notxt")
    M.panel.pos = v(0, 0)

    -- Create KWindow to contain the panel (handles origin and mouse coords)
    M.window = KWindow:new(M.panel.size)
    M.window:add_child(M.panel)
  end
  fit_panel()   -- scale and origin for this screen size, on every open
  log("Window at %d,%d (panel size %dx%d, scale %.2f)",
    M.window.origin.x, M.window.origin.y, M.panel.size.x, M.panel.size.y, M.panel_scale)

  -- Restore CONNECTED state if we were connected before hiding
  -- A hidden hop screen (TASK-297) comes back as the player list; the hop
  -- code shows it again with its next status.
  local should_restore = (M._hidden_from_state == "CONNECTED" or M._hidden_from_state == "HOP")
      and transport and transport.is_connected and transport.is_connected()

  if should_restore then
    M.state = "CONNECTED"
    M._hidden_from_state = nil
    M._connected_dirty = false
    build_connected()
    log("Lobby restored to CONNECTED state")
  else
    M.state = "MENU"
    M._hidden_from_state = nil
    M.error_message = nil
    M.input_lobby_id = ""
    build_menu()
    log("Lobby opened (MENU)")
  end

  log("show() done")
end

function M.hide()
  -- Closing the hop screen (Esc) is leaving it, as BACK is (TASK-297).
  local hop_actions = M.state == "HOP" and M._hop_actions or nil
  M._hop_actions = nil
  if M.state == "FRIENDS" then drop_friends() end   -- TASK-313: tab closed
  M._hidden_from_state = M.state
  M.state = "HIDDEN"
  M._refusal_names = {}
  clear_message()
  log("Lobby closed (was %s)", tostring(M._hidden_from_state))
  if hop_actions and hop_actions.on_back then pcall(hop_actions.on_back) end
end

function M.toggle()
  if M.state == "HIDDEN" then M.show() else M.hide() end
end

-- TASK-319: shows text in MENU's message line, opening the lobby if it is
-- closed. Control characters are dropped and the text is cut by character
-- to MESSAGE_MAX bytes ("..." included), as the lobby's own errors. True
-- when it is on screen; false for no text, or when the lobby is on another
-- view (connected, hosting, joining), which it doesn't leave.
function M.show_message(text)
  if type(text) ~= "string" or text == "" then return false end
  if M.state == "HIDDEN" then M.show() end
  local shown = error_text(text, #text <= MESSAGE_MAX and MESSAGE_MAX or MESSAGE_MAX - 3)
  if M.state == "FRIENDS" and M._friends_result_label then
    -- TASK-313: the friends tab shows it on its own result line.
    show_friends_result(shown, false)
    log("Lobby message shown on the friends tab (%d bytes)", #shown)
    return true
  end
  if M.state ~= "MENU" or not M.panel then return false end
  M.message = shown
  local ok = pcall(build_menu)
  if not ok then
    pcall(logger_log.error, "lobby message not shown")
    return false
  end
  log("Lobby message shown (%d bytes)", #M.message)
  return true
end

-- TASK-297: the hop's Onward screen (ui/hop_panel.lua). The hop code opens
-- it with show_hop(status, actions) and refreshes it with update_hop(status)
-- on each H0 recheck (every 5 s); update_hop never reopens a closed lobby.
-- Leaving the screen, by BACK or by Esc (M.hide), runs actions.on_back once.
local function build_hop(status)
  local ok_r, hop_panel = pcall(require, "mod.ui.hop_panel")
  if not ok_r then
    log("show_hop: %s", tostring(hop_panel))
    return false
  end
  clear_panel()
  local ok, err = pcall(hop_panel.build, M.panel, status, {
    on_onward = function()
      local a = M._hop_actions
      if a and a.on_onward then a.on_onward() end
    end,
    on_back = function()
      if M.state ~= "HOP" then return end
      local a = M._hop_actions
      M._hop_actions = nil
      if transport and transport.is_connected and transport.is_connected() then
        M.state = "CONNECTED"
        build_connected()
      else
        M.state = "MENU"
        build_menu()
      end
      if a and a.on_back then pcall(a.on_back) end
    end,
  }, { unit_k = M.unit_k, text_rs = text_rs() })   -- TASK-336j: map size in a level
  if not ok then log("show_hop: build failed: %s", tostring(err)) end
  return ok
end

function M.show_hop(status, actions)
  if type(status) ~= "table" then return false end
  if M.state == "HIDDEN" then M.show() end
  if not M.panel then return false end
  M._hop_actions = actions or {}
  M.state = "HOP"
  return build_hop(status)
end

-- A recheck's new status: rebuilds only while the hop screen is open.
function M.update_hop(status)
  if M.state ~= "HOP" or type(status) ~= "table" or not M.panel then return false end
  return build_hop(status)
end

function M.start_hosting()
  if not load_dependencies() then return end

  log("Starting Steam Lobby host session")

  M.state = "HOSTING"
  M.local_player_id = 1
  M.connected_players = {}
  M.lobby_id = nil
  M.status_message = "Creating lobby..."

  log("About to build_hosting")
  local build_ok, build_err = pcall(build_hosting)
  if not build_ok then
    log("build_hosting FAILED: %s", tostring(build_err))
    M.status_message = "UI Error"
    return
  end
  log("build_hosting done")

  -- Create lobby via transport layer
  local outer_ok, outer_err = pcall(function()
    transport.host_game(function(success, lobby_id_or_err)
      if success then
        M.lobby_id = lobby_id_or_err
        M.status_message = "Waiting for players..."
        log("Lobby created: %s", short_sid(M.lobby_id))

        -- Update UI with lobby ID
        if M.id_value_label then
          M.id_value_label.text = M.lobby_id
        end
        -- Update Steam ID if it was "Loading..." on first render
        if M.steam_id_value_label and M.steam_id_value_label.text == "Loading..." then
          pcall(function()
            local sid = transport.get_my_steam_id()
            if sid then M.steam_id_value_label.text = sid end
          end)
        end
        -- Same for the Steam persona line if the name was not known yet
        if M.steam_name_label and not M.my_steam_name then
          M.steam_name_label.text = "Steam: " .. get_my_steam_name()
        end
        if M.status_label then
          M.status_label.text = M.status_message
        end
      else
        M.status_message = "Error: " .. error_text(lobby_id_or_err, 30)
        log("Lobby creation failed: %s", short_sid(lobby_id_or_err))
        if M.status_label then
          M.status_label.text = M.status_message
        end
      end
    end)
  end)

  if not outer_ok then
    log("Host init exception: %s", tostring(outer_err))
    M.status_message = "Error: " .. error_text(outer_err, 40)
    if M.status_label then M.status_label.text = M.status_message end
    return
  end

  -- Set up connection callback (will be chained by lockstep.init_with_transport)
  pcall(function()
    transport.on_peer_connected = function(pid, steam_id)
      log("Peer connected: P%d (%s)", pid, short_sid(steam_id))
      M.connected_players[pid] = true
      -- Transition to CONNECTED state and show lobby view
      M.state = "CONNECTED"
      build_connected()
    end
  end)

  -- Initialize lockstep (chains our callback above with its own)
  pcall(function()
    lockstep.init_with_transport()
    lockstep.local_player_id = 1
  end)

  log("Steam Lobby host session started")
end

function M.start_joining()
  if not load_dependencies() then return end

  M.state = "JOINING"
  M.input_lobby_id = ""
  M.error_message = nil
  build_joining()
  log("Join mode")
end

function M.submit_join()
  if not load_dependencies() then return end

  local input = M.input_lobby_id:gsub("%s", "")
  if input == "" then
    M.error_message = "Enter Lobby ID or Steam ID"
    if M.error_label then M.error_label.text = M.error_message end
    return
  end

  -- Detect if input is a Steam ID (starts with 7656) or lobby ID (starts with 1097)
  local is_steam_id = input:match("^7656%d+$") ~= nil
  local is_lobby_id = input:match("^%d+$") ~= nil

  if not is_lobby_id then
    M.error_message = "Invalid ID format"
    if M.error_label then M.error_label.text = M.error_message end
    return
  end

  if is_steam_id then
    M.status_message = "Direct connecting..."
    log("Detected Steam ID: %s — using direct connect", short_sid(input))
  else
    M.status_message = "Joining lobby..."
    log("Detected Lobby ID: %s — using lobby join", short_sid(input))
  end
  if M.error_label then M.error_label.text = "" end

  -- Set up connection callback before joining (will be chained by lockstep.init_with_transport)
  pcall(function()
    transport.on_peer_connected = function(pid, steam_id)
      log("Connected to host! pid=%d", pid)
      M.local_player_id = transport.get_player_id()
      M.connected_players[pid] = true
      M.state = "CONNECTED"
      build_connected()
    end
  end)

  local outer_ok, outer_err = pcall(function()
    if is_steam_id then
      -- Direct connect by Steam ID (bypasses lobby entirely)
      transport.join_direct(input, function(success, err_msg)
        if success then
          log("Direct connect: handshake complete!")
          M.status_message = "Connected!"

          pcall(function()
            lockstep.init_with_transport()
          end)
        else
          M.error_message = error_text(err_msg or "Direct connect failed", 40)
          log("Direct connect failed: %s", M.error_message)
          if M.error_label then M.error_label.text = M.error_message end
        end
      end)
    else
      -- Join lobby via transport layer (original path)
      transport.join_game(input, function(success, err_msg)
        if success then
          log("Joined lobby, waiting for P2P handshake...")
          M.status_message = "Connected! Waiting for host..."

          pcall(function()
            lockstep.init_with_transport()
          end)
        else
          M.error_message = error_text(err_msg or "Join failed", 40)
          log("Join failed: %s", M.error_message)
          if M.error_label then M.error_label.text = M.error_message end
        end
      end)
    end
  end)

  if not outer_ok then
    M.error_message = error_text(outer_err, 40)
    if M.error_label then M.error_label.text = M.error_message end
    return
  end
end

function M.disconnect()
  pcall(function()
    if transport then transport.disconnect("user") end
  end)
  pcall(function()
    if lockstep then lockstep.disconnect() end
  end)
  M.state = "MENU"
  M.local_player_id = nil
  M.lobby_id = nil
  M.my_steam_name = nil
  M._built_names = {}
  M.connected_players = {}
  M.local_ready = false
  M.peer_ready = {}
  M._countdown_active = false
  M._countdown_end_time = nil
  M._countdown_level = nil
  if M.panel then build_menu() end
  log("Disconnected")
end

--------------------------------------------------------------------------------
-- Input Handlers
--------------------------------------------------------------------------------

function M.handle_key(key)
  if M.state == "HIDDEN" then return false end
  clear_message()                -- TASK-319: the next lobby action clears it

  if key == "escape" then
    if M.state == "JOINING" then
      M.state = "MENU"
      build_menu()
    elseif M.state == "FRIENDS" then
      M.leave_friends()          -- TASK-313: Esc is BACK
    else
      M.hide()
    end
    return true
  end

  if M.state == "JOINING" then
    if key == "return" then
      M.submit_join()
      return true
    elseif key == "backspace" and #M.input_lobby_id > 0 then
      M.input_lobby_id = M.input_lobby_id:sub(1, -2)
      if M.input_label then M.input_label.text = M.input_lobby_id .. "_" end
      return true
    elseif key == "v" and love.keyboard.isDown("lctrl", "rctrl") then
      local clip = love.system.getClipboardText() or ""
      M.input_lobby_id = clip:gsub("[^0-9]", ""):sub(1, MAX_INPUT_DIGITS)
      if M.input_label then M.input_label.text = M.input_lobby_id .. "_" end
      return true
    end
  end

  if M.window then
    pcall(function() M.window:keypressed(key, false) end)
  end
  return true
end

function M.handle_textinput(text)
  if M.state ~= "JOINING" then return false end
  for c in text:gmatch("[0-9]") do
    if #M.input_lobby_id >= MAX_INPUT_DIGITS then break end
    M.input_lobby_id = M.input_lobby_id .. c
  end
  if M.input_label then M.input_label.text = M.input_lobby_id .. "_" end
  return true
end

function M.handle_click(x, y, button)
  if M.state == "HIDDEN" or not M.window then return false end
  clear_message()                -- TASK-319: the next lobby action clears it
  pcall(function() M.window:mousepressed(x, y, button, false) end)
  return true
end

function M.handle_release(x, y, button)
  if M.state == "HIDDEN" or not M.window then return false end
  pcall(function() M.window:mousereleased(x, y, button, false) end)
  return true
end

--------------------------------------------------------------------------------
-- Update & Draw
--------------------------------------------------------------------------------

-- Track auto-join state
M._auto_join_checked = false
M._auto_join_lobby_id = nil
M._auto_join_wait_frames = 0

-- TASK-311: the count is a game label on the map (ui/countdown_banner.lua).
local function get_countdown_banner()
  local ok, cb = pcall(require, "mod.ui.countdown_banner")
  return ok and type(cb) == "table" and cb or nil
end

local function update_countdown()
  local banner = get_countdown_banner()
  if not M._countdown_active or not M._countdown_end_time then
    if banner then banner.update(nil) end
    return
  end

  local remaining = M._countdown_end_time - os.clock()
  if remaining <= 0 then
    -- Display only (TASK-111): command_exec's delayed start enters the level.
    M._countdown_active = false
    M._countdown_level = nil
    M._countdown_end_time = nil
    remaining = nil
  end
  if banner then banner.update(remaining) end
end

function M.update(dt)
  -- TASK-441i: one line per lobby state change, from every path that sets
  -- M.state (buttons, Esc, peers, game_hooks.reset), seen once a frame.
  local last_state = M._logged_state or "HIDDEN"
  if M.state ~= last_state then
    log("LOBBY state %s -> %s", tostring(last_state), tostring(M.state))
    M._logged_state = M.state
  end
  -- Loading screen names the co-op level and difficulty (TASK-110).
  -- update() never throws; it only acts while the loading screen is up.
  local ll_ok, loading_label = pcall(require, "mod.ui.loading_label")
  if ll_ok then loading_label.update() end
  -- Map edge fog (TASK-386): its debug switch, or a One Kingdom (TASK-387b).
  local fe_ok, fuse_edge = pcall(require, "mod.ui.fuse_edge")
  if fe_ok then fuse_edge.update(dt) end
  -- World map "Coming soon" (TASK-647); never throws, idle off the world map.
  local ws_ok, world_soon = pcall(require, "mod.ui.world_soon")
  if ws_ok then world_soon.update(dt) end
  local pd = get_ping_display()
  if pd then pd.update() end
  -- TASK-479: wraps each level's tower wheel once; never throws.
  local tw_pages = get_tower_pages()
  if tw_pages then pcall(tw_pages.update) end
  -- TASK-488: the arrow on the map's hero room and its pages; never throws.
  local hr_pages = get_hero_pages()
  if hr_pages then pcall(hr_pages.update) end
  -- TASK-702: KR1 room skill panel hooks and map star; never throws.
  local kr1_skills = get_kr1_skills()
  if kr1_skills then pcall(kr1_skills.update) end
  -- TASK-708: no tutorial balloon over a hero during the intro; never throws.
  local intro_balloons = get_intro_balloons()
  if intro_balloons then intro_balloons.update() end
  -- TASK-704: hooks each game_gui table once it is loaded; no-op after that.
  attach_kro_ult()
  -- TASK-718: the item bag, the same latch; no-op once hooked.
  attach_shop_bag()

  -- Rebuild the player rows once when a peer's Steam name arrives late.
  -- Table reads only; a name that stays nil never triggers a rebuild.
  if M.state == "CONNECTED" and M.panel and transport and transport.peers then
    local changed = false
    for pid, peer in pairs(transport.peers) do
      if M._built_names[pid] ~= (peer.name or false) then changed = true end
    end
    for pid in pairs(M._built_names) do
      if transport.peers[pid] == nil then changed = true end
    end
    -- TASK-429d: the pick comes or goes as thunder opens in the lobby.
    -- Compared with the answer at build time, not with what was added, so a
    -- row that could not take it never rebuilds every frame.
    local tp = get_thunder_pick()
    if tp then
      local ok, shown = pcall(tp.shown)
      if ok and shown ~= M._pick_wanted then changed = true end
    end
    -- TASK-443u: a peer's home pick (send_ahead) arrives without a refresh.
    if not changed and picks_due(picks_seq()) then changed = true end
    -- W34B-02: a seat joined or left (lockstep's list moves after the rows).
    if not changed and M._built_seats ~= nil
        and table.concat(select(2, seat_count()), ",") ~= M._built_seats then
      changed = true
    end
    -- TASK-710: the joiner adopts the host's rules after the rows are up.
    -- nil: no build_connected yet set it (it always does), so no rebuild.
    if not changed and M._rules_built ~= nil
        and (rules_text() or false) ~= M._rules_built then
      changed = true
    end
    if changed then build_connected() end
  end
  -- TASK-429d: power 1 in a level takes the thunderbolt's look when picked.
  local tp_button = get_thunder_pick()   -- the cached module, no require
  if tp_button then pcall(tp_button.update_button) end

  -- TASK-313: the friends tab re-reads its rows while it is open.
  if M.state == "FRIENDS" and M.panel then refresh_friends() end
  -- WARDEN-193: any path that left the tab without BACK, Esc or hide
  -- (show_hop, the auto-joins) drops the names here.
  if M.state ~= "FRIENDS" and friends_sig ~= nil then drop_friends() end

  -- Check for pending auto-join lobby ID (only once)
  if not M._auto_join_checked then
    M._auto_join_checked = true
    pcall(function()
      local steam_lobby = require("mod.net.steam_lobby")
      local lobby_id = steam_lobby.get_connect_lobby_from_args()
      if lobby_id then
        log("AUTO-JOIN: Detected lobby ID from args: %s", short_sid(lobby_id))
        M._auto_join_lobby_id = lobby_id
        M._auto_join_wait_frames = 0
      end
    end)
  end

  -- If we have a pending auto-join, wait for Steam to be ready then join
  if M._auto_join_lobby_id then
    M._auto_join_wait_frames = M._auto_join_wait_frames + 1

    -- Wait at least 60 frames (~1 second) for Steam to initialize
    if M._auto_join_wait_frames >= 60 then
      -- Check if Steam service is ready
      local steam_ready = false
      pcall(function()
        local steam_service = package.loaded["platform_services_steam"]
        if steam_service and type(steam_service) == "table" and steam_service.inited then
          steam_ready = true
        end
      end)

      if steam_ready then
        local lobby_id = M._auto_join_lobby_id
        M._auto_join_lobby_id = nil  -- Clear so we don't retry
        log("AUTO-JOIN: Steam ready, joining lobby %s", short_sid(lobby_id))

        if load_dependencies() then
          log("AUTO-JOIN: Dependencies loaded, submitting join...")
          M.state = "JOINING"
          M.input_lobby_id = lobby_id
          M.submit_join()
        else
          log("AUTO-JOIN: Failed to load dependencies")
        end
      elseif M._auto_join_wait_frames > 300 then
        -- Give up after 5 seconds
        log("AUTO-JOIN: Timeout waiting for Steam, giving up")
        M._auto_join_lobby_id = nil
      end
    end
  end

  -- CRITICAL: Network updates must ALWAYS run when connected, even if lobby UI is hidden
  -- This ensures commands flow between players after they close the lobby UI
  local is_connected = M.connected_players and next(M.connected_players) ~= nil

  if transport and (M.state == "HOSTING" or M.state == "JOINING" or M.state == "CONNECTED" or is_connected) then
    pcall(function() transport.update() end)
  end

  -- CRITICAL: lockstep.update() must run to:
  -- 1. Install the start_level hook (so host can sync level selection)
  -- 2. Process incoming game commands from peer
  -- 3. Handle tick synchronization
  if lockstep and (M.state == "HOSTING" or M.state == "CONNECTED" or is_connected) then
    pcall(function() lockstep.update() end)
  end

  -- TASK-258: a refused join shows why; the host lists refused joiners.
  if M.state == "JOINING" and transport and transport.get_version_refusal then
    local ok, r = pcall(transport.get_version_refusal)
    if ok and type(r) == "table" and r ~= M._shown_refusal then show_version_refusal(r) end
  elseif M.state == "HOSTING" then
    update_host_refusals()
  end

  -- Update level countdown (runs even when lobby is hidden)
  update_countdown()

  -- UI updates only happen when lobby is visible
  if M.state == "HIDDEN" then return end

  if M.window then
    local ok, err = pcall(function() M.window:update(dt or 0.016) end)
    if not ok then
      log("window:update error: %s", tostring(err))
    end
  end
end

--------------------------------------------------------------------------------
-- Level Countdown (non-ready players get 10s before forced into level)
--------------------------------------------------------------------------------

function M.start_level_countdown(level_data)
  M._countdown_active = true
  M._countdown_end_time = os.clock() + M._countdown_duration
  M._countdown_level = level_data
  log("Level countdown started: %d seconds (level=%d mode=%d)",
    M._countdown_duration, level_data.level_idx or 0, level_data.level_mode or 0)
end

function M.cancel_countdown()
  M._countdown_active = false
  M._countdown_end_time = nil
  M._countdown_level = nil
  local banner = get_countdown_banner()
  if banner then banner.update(nil) end
end

function M.draw()
  -- The level countdown is a game label on the map window, drawn by the
  -- game (ui/countdown_banner.lua, TASK-311), not here.
  if M.state == "HIDDEN" or not M.window then return end

  -- Draw semi-transparent overlay (0-255 color range for older Love2D)
  pcall(function()
    love.graphics.setColor(0, 0, 0, 153)  -- 60% opacity
    love.graphics.rectangle("fill", 0, 0, love.graphics.getWidth(), love.graphics.getHeight())
    love.graphics.setColor(255, 255, 255, 255)
  end)

  -- Draw the window (KWindow handles origin translation)
  -- CRITICAL: If window:draw() errors partway through, Love2D's push/pop stack
  -- leaks (push without matching pop). Pushes accumulate each frame until
  -- stack overflow (~30 frames = crash). Fix: pop all leaked pushes on error.
  local push_count = 0
  local orig_push = love.graphics.push
  love.graphics.push = function(...)
    push_count = push_count + 1
    return orig_push(...)
  end
  local orig_pop = love.graphics.pop
  love.graphics.pop = function(...)
    push_count = push_count - 1
    return orig_pop(...)
  end

  local ok, err = pcall(function() M.window:draw() end)

  -- Restore original push/pop
  love.graphics.push = orig_push
  love.graphics.pop = orig_pop

  if not ok then
    -- Pop any leaked pushes to prevent accumulation
    for i = 1, push_count do
      pcall(orig_pop)
    end
    -- Once per error, not per frame (info lines also go to the peer).
    local text = tostring(err)
    if text ~= M._last_draw_error then
      M._last_draw_error = text
      log("window:draw error (popped %d leaked pushes): %s", push_count, text)
    end
  else
    M._last_draw_error = nil
  end

  -- Draw hero portraits manually (bypasses KUI to avoid KImageView crash)
  if M.state == "CONNECTED" and M._portraits and M.window then
    pcall(function()
      local I = require("klove.image_db")
      if not I then return end
      local G = love.graphics
      local ox = M.window.origin.x
      local oy = M.window.origin.y
      local sw = M.panel and M.panel.size.x or 400

      for pid, info in pairs(M._portraits) do
        local frame = I:s(info.sprite, true)
        if frame and frame.quad then
          local atlas_key = frame.atlas
          local img_data = I.db_images and I.db_images[atlas_key]
          if img_data and img_data[1] then
            local img = img_data[1]
            local ref_scale = frame.ref_scale or 1
            local fw = (frame.size and frame.size[1] or 64) * ref_scale
            local fh = (frame.size and frame.size[2] or 64) * ref_scale
            local target_size = info.size or SEATS.row_portrait
            local ps = M.panel_scale or 1           -- TASK-311 fit_panel
            local scale = target_size / math.max(fw, fh) * ps
            local dx = ox + (info.cx or (sw / 2 + SEATS.row_portrait_dx)) * ps
            local dy = oy + (info.cy or (info.row_y + SEATS.row_portrait_dy)) * ps
            local tx = (frame.trim and frame.trim[1] or 0) * ref_scale * scale
            local ty = (frame.trim and frame.trim[2] or 0) * ref_scale * scale
            G.setColor(255, 255, 255, 255)
            G.draw(img, frame.quad, dx - fw * scale / 2 + tx, dy - fh * scale / 2 + ty, 0, ref_scale * scale, ref_scale * scale)
          end
        end
      end
    end)
  end
end

function M.init()
  M.state = "HIDDEN"
  M.window = nil
  M.panel = nil
  log("Lobby initialized")

  -- Check for auto-join from Steam "Join Game"
  M.check_auto_join()
end

-- Check if we should auto-join a lobby (from Steam "Join Game" click)
function M.check_auto_join()
  pcall(function()
    -- Check if _kr_mp has a pending auto-join lobby
    if _kr_mp and _kr_mp._auto_join_lobby then
      local lobby_id = _kr_mp._auto_join_lobby
      _kr_mp._auto_join_lobby = nil  -- Clear it
      log("Auto-joining lobby: %s", short_sid(lobby_id))

      -- Initialize and join
      if load_dependencies() then
        M.state = "JOINING"
        M.input_lobby_id = lobby_id
        M.submit_join()
      end
    end

    -- Also check command line directly
    local steam_lobby = require("mod.net.steam_lobby")
    local lobby_id = steam_lobby.get_connect_lobby_from_args()
    if lobby_id and M.state == "HIDDEN" then
      log("Auto-joining lobby from args: %s", short_sid(lobby_id))
      if load_dependencies() then
        M.state = "JOINING"
        M.input_lobby_id = lobby_id
        M.submit_join()
      end
    end
  end)
end

log("Module loaded OK")

return M
