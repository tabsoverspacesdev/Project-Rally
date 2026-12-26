-- Co-op mod boot stub.
--
-- tools/inject_mod.py packs this file as the exe's main.lua, packs
-- tools/stub/overlay.lua as mod/boot/overlay.lua, and moves the game's own
-- main.lua bytecode, byte for byte, to mod/_game_main.lua. Love's boot runs
-- this with require("main") and calls love.load only after it returns, so the
-- mod is up before the game loads. Order:
--   1. the game's main.lua top level (package.path, love.run, the handlers);
--   2. the present() overlay, BEFORE the mod starts, so the autotest frame
--      hook that _kr_mp:start() installs wraps the overlay;
--   3. the mod (_kr_mp);
--   4. love.keypressed / love.textinput wrapped so the mod sees input first.
-- Love looks up love.graphics.present and the input handlers on every call, so
-- wrapping them here behaves like editing main.lua's text.

-- A file in the game's save folder can shadow the exe's own (setIdentity
-- without the append flag), so each file this stub loads must resolve to the
-- exe; mod/init.lua then guards every later mod file.
local function from_exe(path)
  local rd = love.filesystem.getRealDirectory
  if not rd then return true end
  local src, own = rd("main.lua"), rd(path)
  return not (src and own and src ~= own)
end

local function load_from_exe(path)
  if not from_exe(path) then error("refused " .. path .. ": not from the exe", 0) end
  return assert(love.filesystem.load(path))
end

local game_main = load_from_exe("mod/_game_main.lua")
game_main()

-- Never show the game's settings window; the launcher owns those settings.
-- love.load opens it unless main.params.skip_settings_dialog is set, and
-- main.lua calls MU.apply_params through the shared module table, so wrapping
-- it here (after main's top level, before love.load) sets the flag in time.
-- main_utils._mp_keep_settings_dialog keeps the dialog: set for an autotest
-- launch whose saves are not redirected yet, when the mod did not start, or
-- with KEEP_DIALOG_ARG (a plain launch must not run director:init, which
-- writes the player's global.lua).
local KEEP_DIALOG_ARG = "--mp-keep-settings-dialog"
pcall(function()
  local mu = require("main_utils")
  if type(mu) ~= "table" or type(mu.apply_params) ~= "function" then return end
  local args = rawget(_G, "arg")
  if type(args) == "table" then
    for _, v in pairs(args) do
      if v == KEEP_DIALOG_ARG then mu._mp_keep_settings_dialog = true end
    end
  end
  if mu._mp_original_apply_params then return end
  mu._mp_original_apply_params = mu.apply_params
  mu.apply_params = function(params, ...)
    mu._mp_original_apply_params(params, ...)
    if type(params) == "table" and not mu._mp_keep_settings_dialog then
      params.skip_settings_dialog = true
    end
  end
end)

load_from_exe("mod/boot/overlay.lua")()

-- Global so the overlay can reach it.
_kr_mp = nil
local mod_ok = pcall(function()
  local f = io.open("_mp_mod_loaded.txt", "w")
  if f then f:write("MP mod loaded at " .. os.date()); f:close() end
  if not from_exe("mod/init.lua") then
    local r = io.open("_mp_mod_loaded.txt", "a")
    if r then r:write("\nrefused mod/init.lua: not from the exe"); r:close() end
    -- No mod, so no guard: refuse every later mod.* require (the overlay asks
    -- for mod.ui.mp_slot every frame) so no save-folder copy runs.
    table.insert(package.loaders, 2, function(n)
      if type(n) == "string" and n:sub(1, 4) == "mod." then
        return function() error("refused " .. n .. ": mod not started", 0) end
      end
    end)
    return
  end
  _kr_mp = require("mod.init")
  _kr_mp:start()
end)
-- No mod means no autotest save redirect either: keep the settings dialog.
if not mod_ok or _kr_mp == nil then
  pcall(function() require("main_utils")._mp_keep_settings_dialog = true end)
end

local game_keypressed = love.keypressed
if game_keypressed then
  love.keypressed = function(key, scancode, isrepeat)
    if _kr_mp then
      if _kr_mp:handle_key(key) then return end
    end
    return game_keypressed(key, scancode, isrepeat)
  end
end

local game_textinput = love.textinput
if game_textinput then
  love.textinput = function(t)
    if _kr_mp and _kr_mp.handle_textinput then
      if _kr_mp:handle_textinput(t) then return end
    end
    return game_textinput(t)
  end
end
