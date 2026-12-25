-- ui/intro_balloons.lua: tutorial balloons out of the way of the hero intro
-- (TASK-708).
--
-- KR1 level 1 (data/levels/level01.lua:24-25) shows its "TB_START" and
-- "TB_BUILD" ("Build here") balloons as the level starts; a co-op hero intro
-- (hooks/hero_spawn.lua, camera zoom to each hero) then runs under them, and
-- the Build here balloon sits over the hero. Each balloon is a TutorialBalloon
-- (all-desktop/game_gui.lua:5897, a global class) on game_gui.layer_gui_game
-- (game_gui.lua:1562-1566).
--
-- While hero_spawn.cinematic_active() is true, update() hides every shown
-- balloon on that layer, including any that appear or show again during the
-- intro (TutorialBalloon:show on "tower-menu-hiding", a balloon_on_hide chain).
-- When the intro ends, each balloon it hid and still on screen gets the game's
-- own TutorialBalloon:show (game_gui.lua:6140), the fade-in the game uses.
-- A balloon the game had hidden itself is never touched; a removed one
-- (no parent) is not shown again. The notification panel is hero_spawn's own
-- (dismiss_notification_for_cinematic), not this module's.
--
-- Called every frame from lobby.update. Never throws.

local M = {}

local log = require("mod.logger").get("UI")

M._hidden = setmetatable({}, { __mode = "k" })  -- balloons this module hid
M._count = 0           -- how many are in M._hidden
M._active = false      -- the intro was running at the last update

local function intro_active()
  local hs = package.loaded["mod.hooks.hero_spawn"]
  if type(hs) ~= "table" or type(hs.cinematic_active) ~= "function" then return false end
  local ok, on = pcall(hs.cinematic_active)
  return ok and on == true
end

local function game_gui()
  return package.loaded["game_gui"] or package.loaded["all-desktop.game_gui"]
end

-- The game tick for the log lines (game_gui.game.store.tick); -1 if unknown.
local function tick()
  local gg = game_gui()
  local game = type(gg) == "table" and gg.game or nil
  local store = type(game) == "table" and game.store or nil
  local t = type(store) == "table" and store.tick or nil
  return type(t) == "number" and t or -1
end

local function balloon_layer()
  local gg = game_gui()
  local layer = type(gg) == "table" and gg.layer_gui_game or nil
  if type(layer) ~= "table" or type(layer.children) ~= "table" then return nil end
  return layer
end

-- A TutorialBalloon instance (middleclass instance.class, lib/middleclass.lua).
local function is_balloon(v, cls)
  return type(v) == "table" and v.class == cls
end

local function hide_shown(layer, cls)
  local n = 0
  for _, c in ipairs(layer.children) do
    if is_balloon(c, cls) and not c.hidden then
      c.hidden = true
      if not M._hidden[c] then M._count = M._count + 1 end
      -- tween handle at hide time: a new one with alpha falling means the
      -- game dismissed the balloon (hide/remove tween) while we held it
      M._hidden[c] = { handle = c.tween_handle }
      n = n + 1
    end
  end
  return n
end

local function restore_hidden()
  local shown = 0
  for b, rec in pairs(M._hidden) do
    local dismissed = type(b.alpha) == "number" and b.alpha < 1
      and b.tween_handle ~= rec.handle
    if b.parent ~= nil and b.hidden == true and not dismissed then
      if type(b.show) == "function" then
        local ok, err = pcall(b.show, b)
        if not ok then
          log.error("tutorial balloon %s not shown again: %s", tostring(b.id), tostring(err))
          b.hidden = false
        end
      else
        b.hidden = false
      end
      shown = shown + 1
    end
  end
  M._hidden = setmetatable({}, { __mode = "k" })
  M._count = 0
  return shown
end

function M.update()
  local ok, err = pcall(function()
    local active = intro_active()
    if active then
      local cls = rawget(_G, "TutorialBalloon")
      local layer = cls ~= nil and balloon_layer() or nil
      local hid = layer and hide_shown(layer, cls) or 0
      if hid > 0 and not M._active then
        log.info("[INTRO] %d tutorial balloon(s) hidden for the hero intro at tick %d",
          hid, tick())
      end
    elseif M._active or M._count > 0 then
      local shown = restore_hidden()
      if shown > 0 then
        log.info("[INTRO] %d tutorial balloon(s) shown again after the hero intro at tick %d",
          shown, tick())
      end
      -- every active -> inactive edge, 0 balloons hidden included
      if M._active then log.info("[INTRO] zoom ended at tick %d", tick()) end
    end
    M._active = active
  end)
  if not ok then log.error("intro balloons: %s", tostring(err)) end
end

return M
