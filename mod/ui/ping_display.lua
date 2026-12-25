-- ui/ping_display.lua: the ms to the host, in the level HUD and the lobby (TASK-300b)
--
-- Values come from shared_state.ping_ms (TASK-300a): keyed by transport player
-- id (1 = host), whole ms or nil while unknown, smoothed and updated about
-- once a second. The host's own entry is nil.
--
-- In a level: one small pill per player under the wave counter at the top
-- left. A client sees its own ms to the host; the host sees each player's
-- ("P2 42 ms"). The pill is the options screen's select_bg (view_options is
-- loaded in every level, game_gui.lua:71), the text the HUD's own "hud" font.
-- It is a child of game_gui.hud_counters, so the game's KWindow draws it (no
-- present hook, no push/pop here), it slides with the HUD, and
-- game_gui:destroy() takes it away at level exit or restart.
--
-- The launcher's "Ping in game" setting (TASK-300c) is show_ping in
-- rally-settings.txt in the save folder. It is read as data at each level
-- start (a new HUD), so a change in the launcher shows at the next level.
-- The lobby's ms always shows.
--
-- In the lobby: lobby.lua makes one label per player row and hands it here
-- with add_lobby_label; update() keeps its text current.

local M = {}

local log = require("mod.logger").get("PING_UI")

-- rally-settings.txt (TASK-300 Log, 300c): ASCII, at most 1024 bytes, one
-- "<key> = true|false" line each, LF ends, last repeat wins. Data only.
M.SETTINGS_FILE = "rally-settings.txt"
local SETTINGS_MAX_BYTES = 1024
local SETTINGS_LINE = "^[ \t]*([a-z_]+)[ \t]*=[ \t]*(%a+)[ \t]*\r?$"
local SETTINGS_MAX_KEY = 32
-- Like the launcher: a control byte (0x00-0x1F but tab, LF and CR), DEL or a
-- non-ASCII byte anywhere means no options. %z is NUL in Lua 5.1 patterns.
local SETTINGS_BAD_BYTE = "[%z\1-\8\11\12\14-\31\127-\255]"
local SHOW_PING_KEY = "show_ping"

-- In hud_counters coordinates (GUI ref 1024x768; the HUD is scaled 0.9).
-- The top_left bar is about 372x77 here; the wave box's frame ends near
-- x 321 and y 70. The gold notice's text (gold_notice.lua) ends near x 227
-- at y 78..102, so the pills sit right of it, flush with the wave box.
local HUD_X, HUD_Y = 233, 73
local PILL_IMAGE = "select_bg"       -- 208x38 fullhd (148x27 here), dark pill
local PILL_W = 88                    -- "P4  >999 ms" is about 66 wide
local PILL_SCALE_Y = 0.75            -- 20 high here, 18 on the GUI
local ROW_GAP = 3
local MAX_HUD_ROWS = 7               -- host with up to 8 players
local HUD_FONT, HUD_FONT_SIZE = "hud", 11   -- lbl_wave's font is "hud" 12
local TEXT_PAD_X = 6

-- Lobby label: right of the centred name, in the name's font and size.
local LOBBY_GAP = 14
local LOBBY_EDGE = 16                -- keep clear of the panel's right edge
local LOBBY_NAME_W_DEFAULT = 220     -- when the name's width can't be measured

local MAX_SHOWN_MS = 999
local GOOD_MS, FAIR_MS = 100, 200    -- below GOOD green, below FAIR gold, else red
local GOOD_COLOR = { 120, 220, 100, 255 }
local FAIR_COLOR = { 255, 215, 0, 255 }
local BAD_COLOR = { 255, 100, 80, 255 }

M._hud = nil           -- the hud_counters the box hangs on
M._box = nil           -- KView holding the pills
M._rows = {}           -- {pill, label, slot, ms}
M._show_ping = true    -- read from the settings file at each level start
M._lobby = {}          -- {label, slot, ms}
M._slots = {}          -- reused list of slots to show in the HUD
M._last_err = nil

local function get_game_gui()
  return package.loaded["all-desktop.game_gui"] or package.loaded["game_gui"]
end

-- show_ping from the settings file: true unless a valid line says false.
-- Anything odd (too big, a control or non-ASCII byte) means no options; a
-- line not in the form is skipped.
function M.parse_show_ping(s)
  if type(s) ~= "string" or #s > SETTINGS_MAX_BYTES or s:find(SETTINGS_BAD_BYTE) then
    return true
  end
  local show = true
  -- Every piece between LFs, the last one too (the launcher splits on LF).
  for line in (s .. "\n"):gmatch("([^\n]*)\n") do
    local key, val = line:match(SETTINGS_LINE)
    if key == SHOW_PING_KEY and #key <= SETTINGS_MAX_KEY then
      if val == "true" then show = true elseif val == "false" then show = false end
    end
  end
  return show
end

-- Reads the file at most SETTINGS_MAX_BYTES + 1 bytes, so a bigger file is
-- seen as too big without reading all of it. Only the save folder's own file
-- counts: an add-on mounted before it could ship one (S300b-1; the same
-- getRealDirectory guard as in_save in coop/addons.lua). Never throws.
local function read_show_ping()
  local lf = love and love.filesystem
  if not lf then return true end
  for _, name in ipairs({ "exists", "read", "getRealDirectory", "getSaveDirectory" }) do
    if type(lf[name]) ~= "function" then return true end
  end
  local ok, exists = pcall(lf.exists, M.SETTINGS_FILE)
  if not ok or not exists then return true end
  local ok_s, save = pcall(lf.getSaveDirectory)
  local ok_d, dir = pcall(lf.getRealDirectory, M.SETTINGS_FILE)
  if not ok_s or not ok_d or type(save) ~= "string" or save == "" or dir ~= save then
    return true
  end
  local ok_r, s = pcall(lf.read, M.SETTINGS_FILE, SETTINGS_MAX_BYTES + 1)
  if not ok_r then return true end
  return M.parse_show_ping(s)
end

-- Whole ms from a ping_ms value, or nil when it isn't a usable number.
local function to_ms(val)
  if type(val) ~= "number" or val ~= val or val < 0 or val == math.huge then return nil end
  return math.floor(val + 0.5)
end

function M.ms_text(ms)
  if ms > MAX_SHOWN_MS then return ">" .. MAX_SHOWN_MS .. " ms" end
  return string.format("%d ms", ms)
end

function M.ms_color(ms)
  local c = ms < GOOD_MS and GOOD_COLOR or (ms < FAIR_MS and FAIR_COLOR or BAD_COLOR)
  return { c[1], c[2], c[3], c[4] }
end

local function ping_table()
  local ok, ss = pcall(require, "mod.shared_state")
  local t = ok and type(ss) == "table" and rawget(ss, "ping_ms") or nil
  return type(t) == "table" and t or nil
end

-- This player's id while connected, else nil.
local function local_pid()
  local tr = package.loaded["mod.net.transport"]
  if type(tr) ~= "table" or type(tr.get_player_id) ~= "function" then return nil end
  if type(tr.is_connected) == "function" and not tr.is_connected() then return nil end
  local pid = tr.get_player_id()
  return type(pid) == "number" and pid >= 1 and pid or nil
end

-- Fills M._slots with the slots the HUD shows; returns how many.
local function hud_slots(t)
  local list, n = M._slots, 0
  local pid = t and local_pid()
  if pid == 1 then
    for slot, val in pairs(t) do
      if type(slot) == "number" and slot >= 2 and slot % 1 == 0 and to_ms(val) then
        n = n + 1
        list[n] = slot
      end
    end
    for i = #list, n + 1, -1 do list[i] = nil end
    table.sort(list)
    n = math.min(n, MAX_HUD_ROWS)
  elseif pid and to_ms(t[pid]) then
    n = 1
    list[1] = pid
  end
  for i = #list, n + 1, -1 do list[i] = nil end
  return n
end

local function pass_clicks(view)
  view.propagate_on_click = true      -- clicks go through to the map
  view.propagate_on_down = true
  view.propagate_on_up = true
end

local function build_row(box, i)
  local V = require("klua.vector")
  local KImageView, GGLabel = rawget(_G, "KImageView"), rawget(_G, "GGLabel")
  -- The pill is scaled to PILL_W wide; the label is its sibling so the text
  -- keeps its own proportions.
  local pill = KImageView:new(PILL_IMAGE)
  local h = pill.size.y * PILL_SCALE_Y
  local y = (i - 1) * (h + ROW_GAP)
  pill.scale = V.v(PILL_W / pill.size.x, PILL_SCALE_Y)
  pill.pos = V.v(0, y)
  pill.id = "mp_ping_pill_" .. i
  pass_clicks(pill)
  local lbl = GGLabel:new(V.v(PILL_W - 2 * TEXT_PAD_X, h))
  lbl.pos = V.v(TEXT_PAD_X, y)
  lbl.id = "mp_ping_label_" .. i
  lbl.font_name = HUD_FONT
  lbl.font_size = HUD_FONT_SIZE
  lbl.text_align = "center"
  lbl.vertical_align = "middle"
  lbl.fit_lines = 1
  lbl.text = ""
  pass_clicks(lbl)
  box:add_child(pill)
  box:add_child(lbl)
  local row = { pill = pill, label = lbl }
  M._rows[i] = row
  return row
end

-- The box on the current level's HUD; a new HUD is a new level (or a
-- restart), so the setting is read again there.
local function ensure_box()
  local gg = get_game_gui()
  local hud = gg and gg.game and gg.hud_counters
  if not hud or type(hud.add_child) ~= "function" then return nil end
  if M._box and M._hud == hud and M._box.parent == hud then return M._box end
  M._box, M._hud, M._rows = nil, nil, {}
  M._show_ping = read_show_ping()
  local V = require("klua.vector")
  local KView = rawget(_G, "KView")
  local box = KView:new(V.v(0, 0))
  box.id = "mp_ping_box"
  box.pos = V.v(HUD_X, HUD_Y)
  box.hidden = true
  pass_clicks(box)
  hud:add_child(box)
  M._box, M._hud = box, hud
  log.info("[PING_UI] level HUD counter %s", M._show_ping and "on" or "off (setting)")
  return box
end

local function set_row(row, slot, ms, is_host)
  if row.slot == slot and row.ms == ms then return end
  row.slot, row.ms = slot, ms
  local text = M.ms_text(ms)
  row.label.text = is_host and string.format("P%d  %s", slot, text) or text
  row.label.colors.text = M.ms_color(ms)
end

-- True while the split-gold top bar (TASK-713) is up: its slots carry each
-- player's ms, so the pills would show it twice.
local function gold_bar_active()
  local bar = package.loaded["mod.ui.top_gold_bar"]
  if type(bar) ~= "table" or type(bar.is_active) ~= "function" then return false end
  local ok, on = pcall(bar.is_active)
  return ok and on == true
end

local function update_hud(t)
  local box = ensure_box()
  if not box then return end
  local n = (M._show_ping and not gold_bar_active()) and hud_slots(t) or 0
  box.hidden = n == 0
  local is_host = n > 0 and local_pid() == 1
  for i = 1, math.max(n, #M._rows) do
    if i <= n then
      local row = M._rows[i] or build_row(box, i)
      row.pill.hidden, row.label.hidden = false, false
      set_row(row, M._slots[i], to_ms(t[M._slots[i]]), is_host)
    elseif M._rows[i] then
      M._rows[i].pill.hidden, M._rows[i].label.hidden = true, true
    end
  end
end

local function update_lobby(t)
  for _, e in ipairs(M._lobby) do
    local ms = t and to_ms(t[e.slot]) or nil
    if ms ~= e.ms then
      e.ms = ms
      e.label.hidden = ms == nil
      e.label.text = ms and M.ms_text(ms) or ""
      if ms then e.label.colors.text = M.ms_color(ms) end
    end
  end
end

-- Lobby rows: label is a GGLabel the lobby made in the name's font, already
-- on the panel; name_label is the centred "P1 - name" label across panel_w.
function M.add_lobby_label(label, slot, name_label, panel_w)
  local ok, err = pcall(function()
    local name_w = LOBBY_NAME_W_DEFAULT
    local ok_w, w = pcall(name_label.get_text_width, name_label, name_label.text)
    if ok_w and type(w) == "number" and w > 0 then name_w = w end
    local x = math.min(panel_w / 2 + name_w / 2 + LOBBY_GAP,
      panel_w - LOBBY_EDGE - label.size.x)
    label.pos.x, label.pos.y = x, name_label.pos.y
    label.text_align = "left"
    label.hidden = true
    local e = { label = label, slot = slot, ms = nil }
    M._lobby[#M._lobby + 1] = e
    update_lobby(ping_table())
  end)
  if not ok then log.error("[PING_UI] lobby label failed: %s", tostring(err)) end
end

-- The lobby panel was cleared; its labels are gone.
function M.clear_lobby()
  M._lobby = {}
end

-- Every frame from lobby.update. Never throws; logs each new error once.
function M.update()
  local ok, err = pcall(function()
    local t = ping_table()
    update_hud(t)
    if #M._lobby > 0 then update_lobby(t) end
  end)
  if not ok and tostring(err) ~= M._last_err then
    M._last_err = tostring(err)
    log.error("[PING_UI] update failed: %s", M._last_err)
  end
end

return M
