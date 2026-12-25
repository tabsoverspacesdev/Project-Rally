-- ui/hop_panel.lua: the hop's Onward screen inside the lobby panel (TASK-297)
--
-- docs/design/full-game-vision.md B4 H0: Onward to the next game works only
-- when every player owns it, has it installed, and has co-op of this build
-- in it. Until then the host's Onward stays greyed (the game's own disabled
-- tint) and one line per player says who is missing what, worded as H0's
-- table and H0a's install row. Only the host can press Onward (H1); a
-- joiner's stays greyed. A player with no answer yet shows "Checking <name>..."
-- on the host and nothing on a joiner (H0: "nothing extra").
--
-- When anyone lacks the game, a STEAM STORE button sits next to the first
-- such line. It opens a fixed https store URL from STORE_URLS on this PC,
-- nothing else: the destination only picks a key in that table, and no text
-- from a peer is ever part of a URL.
--
-- lobby.lua's show_hop(status, actions) (first open) and update_hop(status)
-- (each recheck, only while the screen is open) clear its panel and call
-- build().
-- status (filled by the hop code, see TASK-297 Log):
--   to       destination game key: "kr1" | "kr2" | "kr3"
--   is_host  true on the host
--   players  list of { slot, me, name, code } (mod/net/hop_status.lua
--            players() plus a name); code is hop_status's CODE: 0 ready,
--            1 not owned, 2 not installed, 3 needs co-op, 4 other build;
--            nil or any other value = no answer yet. Only code is read.
-- actions: on_onward() (host, Onward pressed), on_back() (BACK pressed).

local M = {}

local log = require("mod.logger").get("HOP_UI")
local name_filter = require("mod.net.name_filter")   -- no requires, no state

-- Fixed store pages; the app ids are mod/coop/hop.lua's GAMES.
local STORE_URLS = {
  kr1 = "https://store.steampowered.com/app/246420/",
  kr2 = "https://store.steampowered.com/app/458710/",
  kr3 = "https://store.steampowered.com/app/816340/",
}
local STORE_APPS = { kr1 = 246420, kr2 = 458710, kr3 = 816340 }
local GAME_NAMES = { kr1 = "Kingdom Rush", kr2 = "Frontiers", kr3 = "Origins" }

-- Panel layout (options_bg_notxt, 720x570; lobby rows use the same units).
local HEADER_TEXT, HEADER_W, HEADER_Y = "ONWARD", 200, 40
local NEXT_Y, NEXT_H = 100, 30
-- TASK-311: a friend's line with a long name ("<24 chars>...'s co-op for
-- Kingdom Rush is a different version") shrank to under half size in one
-- 420-wide line. Rows are now two lines tall when there is room (2 players:
-- 60 high, 64 apart), and only the row with the store button is 420 wide.
-- With more players the rows share the room down to one line each.
local LINES_X, LINES_Y, LINES_W = 60, 145, 420
local LINES_BOTTOM_DY = 130               -- rows end above ONWARD/BACK (top ~sh-121)
local LINE_GAP = 4
local MAX_LINE_STEP = 64                  -- two lines of font 14 (2 x 28.5) + gap
local TWO_LINE_H = 56
local MAX_LINES = 8                       -- 8 players: 36 apart, one line each
local FONT_NEXT, FONT_LINE = 16, 14
local STORE_X = 590                       -- GGOptionsButton anchors at its centre
local STORE_SCALE = 0.8
local STORE_REACH = 64                    -- 76 x 0.8 = 61 tall, centred on its row
local BUTTONS_DY = 90                     -- from the panel bottom, as CLOSE
local BUTTONS_DX = 100
local MAX_NAME_CHARS = 24

local NEXT_COLOR = { 255, 215, 0, 255 }       -- lobby gold
local PROBLEM_COLOR = { 255, 150, 100, 255 }  -- lobby's peer orange
local CHECKING_COLOR = { 200, 200, 200, 255 }
local READY_COLOR = { 100, 220, 100, 255 }    -- lobby READY green

-- hop_status.lua's codes (R1); each side words them with its own table.
local CODE_OK, CODE_NOT_OWNED, CODE_NOT_INSTALLED = 0, 1, 2
local CODE_NEEDS_COOP, CODE_OTHER_BUILD = 3, 4
-- code -> {own line (campaign), friend line (name, campaign)}.
local REASONS = {
  [CODE_NOT_OWNED] = { "You don't have %s", "%s doesn't have %s" },
  [CODE_NOT_INSTALLED] = { "Install %s on Steam", "%s needs to install %s" },
  [CODE_NEEDS_COOP] = { "Install co-op for %s in the launcher", "%s needs co-op for %s" },
  [CODE_OTHER_BUILD] = { "Update co-op for %s in the launcher",
    "%s's co-op for %s is a different version" },
}

M.STORE_URLS = STORE_URLS
M.GAME_NAMES = GAME_NAMES

local function v(x, y) return require("klua.vector").v(x, y) end

local function create_label(panel, text, w, h, size, rs)
  local lbl = GGLabel:new(v(w, h))
  -- Text drawn at the panel's own scale (lobby.lua fit_panel), not the map's.
  if panel.scale and type(panel.scale.x) == "number" then lbl._font_scale = panel.scale.x end
  lbl.text = text
  lbl.font_name = "sans"
  lbl.font_size = size * rs
  lbl.text_align = "center"
  lbl.vertical_align = "middle"
  lbl.fit_lines = 1
  return lbl
end

-- A peer's name for the screen, through the shared name filter (TASK-563:
-- bad UTF-8, control, invisible or bidi characters give the fallback), at
-- most MAX_NAME_CHARS characters with "..." marking a cut.
function M.safe_name(name, slot)
  local fallback = "Player " .. (tonumber(slot) and math.floor(slot) or "?")
  name = name_filter.sanitize(name, nil, MAX_NAME_CHARS + 1)
  if not name then return fallback end
  local shown = name_filter.cut_chars(name, MAX_NAME_CHARS)
  if shown ~= name then return shown .. "..." end
  return name
end

-- One line per player not ready for game `to`: {text, color, missing}.
-- missing = the player doesn't own the game (the store button's line).
function M.lines(status)
  local out = {}
  local game = GAME_NAMES[status.to]
  if not game then return out end
  for _, p in ipairs(status.players or {}) do
    if #out >= MAX_LINES then break end
    local text, color = nil, PROBLEM_COLOR
    local reason = REASONS[p.code]
    if reason then
      text = p.me and string.format(reason[1], game)
        or string.format(reason[2], M.safe_name(p.name, p.slot), game)
    elseif p.code ~= CODE_OK and status.is_host then
      text = p.me and "Checking your games..."
        or string.format("Checking %s...", M.safe_name(p.name, p.slot))
      color = CHECKING_COLOR
    end
    if text then
      out[#out + 1] = { text = text, color = color, missing = p.code == CODE_NOT_OWNED }
    end
  end
  return out
end

-- Every player has answered ready (code 0) for a known game.
local function all_ready(status)
  if not GAME_NAMES[status.to] then return false end
  local players = status.players or {}
  if #players == 0 then return false end
  for _, p in ipairs(players) do
    if p.code ~= CODE_OK then return false end
  end
  return true
end

-- Onward can be pressed: the host, and every player ready.
function M.can_onward(status)
  return status.is_host == true and all_ready(status)
end

-- Opens the store page of game key `game` on this PC. Never throws.
function M.open_store(game)
  local url = STORE_URLS[game]
  if not url then return false end
  local sys = love and love.system
  local ok, opened = pcall(function() return sys.openURL(url) end)
  if ok and opened then
    log.info("[HOP_UI] store page opened: app %d", STORE_APPS[game])
    return true
  end
  log.error("[HOP_UI] store page not opened: app %d", STORE_APPS[game])
  return false
end

local function button(text, on_click, scale)
  local btn = GGOptionsButton:new(text)
  btn.on_click = function()
    pcall(function() S:queue("GUIButtonCommon") end)
    on_click()
  end
  btn.scale = v(scale, scale)
  return btn
end

-- Builds the screen into panel (already cleared). Returns its views:
-- {next, lines = {labels}, store, onward, back}.
-- units (TASK-336j, from lobby.lua): unit_k scales the game's views (header,
-- buttons) to map size, text_rs is the map's font unit. A level loads their
-- sprites at 768/1080 size; without units they keep this screen's size.
function M.build(panel, status, actions, units)
  actions = actions or {}
  units = units or {}
  local k = tonumber(units.unit_k) or 1
  local rs = tonumber(units.text_rs) or GGLabel.static.ref_h / REF_H
  local sw, sh = panel.size.x, panel.size.y
  local game = GAME_NAMES[status.to] or "?"
  local views = { lines = {} }

  local header = GGPanelHeader:new(HEADER_TEXT, HEADER_W)
  header.pos = v(sw / 2, HEADER_Y)
  header.anchor = v(header.size.x / 2, 0)
  header.scale = v(k, k)
  panel:add_child(header)

  local nxt = create_label(panel, "Next: " .. game, sw, NEXT_H, FONT_NEXT, rs)
  nxt.pos = v(0, NEXT_Y)
  nxt.colors.text = { unpack(NEXT_COLOR) }
  panel:add_child(nxt)
  views.next = nxt

  local lines = M.lines(status)
  local ready = M.can_onward(status)
  -- The ready line only once every player has answered ready; a joiner
  -- waiting for the host's first relay sees no line at all.
  if #lines == 0 and all_ready(status) then
    local text = status.is_host and ("Everyone has " .. game .. ". Onward when ready.")
      or ("Everyone has " .. game .. ". The host chooses the road.")
    lines = { { text = text, color = READY_COLOR } }
  end
  local room = sh - LINES_BOTTOM_DY - LINES_Y
  local step = math.min(MAX_LINE_STEP, math.floor(room / math.max(#lines, 1)))
  local line_h = step - LINE_GAP
  local store_row = nil
  for i, l in ipairs(lines) do
    if l.missing then store_row = i; break end
  end
  for i, l in ipairs(lines) do
    local y = LINES_Y + (i - 1) * step
    -- Rows the store button reaches (its row, and with many rows its
    -- neighbours) leave room on the right for it.
    local near_store = store_row and math.abs(i - store_row) * step < STORE_REACH
    local w = near_store and LINES_W or (sw - 2 * LINES_X)
    local lbl = create_label(panel, l.text, w, line_h, FONT_LINE, rs)
    lbl.pos = v(LINES_X, y)
    lbl.text_align = "left"
    lbl.fit_lines = line_h >= TWO_LINE_H and 2 or 1
    lbl.fit_size = true                   -- shrink only when it can't fit
    lbl.colors.text = { unpack(l.color) }
    panel:add_child(lbl)
    views.lines[i] = lbl
    if i == store_row then
      local to = status.to
      local store = button("STEAM STORE", function() M.open_store(to) end, STORE_SCALE * k)
      store.pos = v(STORE_X, y + line_h / 2)
      panel:add_child(store)
      views.store = store
    end
  end

  local onward = button("ONWARD", function()
    if M.can_onward(status) and actions.on_onward then actions.on_onward() end
  end, k)
  onward.pos = v(sw / 2 - BUTTONS_DX, sh - BUTTONS_DY)
  panel:add_child(onward)
  if not ready then onward:disable() end
  views.onward = onward

  local back = button("BACK", function()
    if actions.on_back then actions.on_back() end
  end, k)
  back.pos = v(sw / 2 + BUTTONS_DX, sh - BUTTONS_DY)
  panel:add_child(back)
  views.back = back
  return views
end

return M
