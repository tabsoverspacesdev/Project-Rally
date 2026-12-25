-- mod/util.lua — Shared utilities for multiplayer mod
--
-- Provides deterministic iteration helpers and common lookups.

local M = {}

--------------------------------------------------------------------------------
-- Deterministic Iteration
--------------------------------------------------------------------------------

-- Iterate store.entities in sorted order by entity ID.
-- Prevents desync from non-deterministic pairs() ordering.
--
-- Usage:
--   for id, entity in util.sorted_entity_pairs(store.entities) do
--     ...
--   end
function M.sorted_entity_pairs(entities)
  if not entities then
    return function() end
  end

  local ids = {}
  for id in pairs(entities) do
    ids[#ids + 1] = id
  end
  table.sort(ids)

  local i = 0
  return function()
    i = i + 1
    local id = ids[i]
    if id then
      return id, entities[id]
    end
  end
end

--------------------------------------------------------------------------------
-- Game Object Lookups
--------------------------------------------------------------------------------

-- Find game_gui through multiple search strategies
-- Returns game_gui, store (or nil, nil)
function M.find_game_gui()
  local game_gui = nil
  local store = nil

  pcall(function()
    -- Method 1: package.loaded
    game_gui = package.loaded["game_gui"]
        or package.loaded["all-desktop.game_gui"]

    -- Method 2: globals
    if not game_gui then
      game_gui = rawget(_G, "game_gui")
    end

    -- Method 3: search for tables with power_1 AND game
    if not game_gui then
      for name, mod in pairs(package.loaded) do
        if type(mod) == "table" and mod.power_1 and mod.game then
          game_gui = mod
          break
        end
      end
    end

    -- Method 4: game module back-reference
    if not game_gui then
      local game_mod = package.loaded["game"] or package.loaded["all.game"]
      if game_mod and game_mod.game_gui then
        game_gui = game_mod.game_gui
      end
    end

    -- Method 5: search for game instances
    if not game_gui then
      for name, mod in pairs(package.loaded) do
        if type(mod) == "table" and mod.game_gui and mod.store then
          game_gui = mod.game_gui
          break
        end
      end
    end

    -- Method 6: simulation parent
    if not game_gui then
      for name, mod in pairs(package.loaded) do
        if type(mod) == "table" and mod.simulation and mod.simulation.store then
          if mod.game_gui then
            game_gui = mod.game_gui
            break
          end
        end
      end
    end

    if game_gui and game_gui.game then
      store = game_gui.game.store
    end
  end)

  return game_gui, store
end

-- Find screen_map module
function M.find_screen_map()
  return package.loaded["all-desktop.screen_map"]
      or package.loaded["screen_map"]
end

-- Find a tower entity by its holder_id
function M.find_tower_by_holder(store, holder_id)
  if not store or not store.entities then return nil end
  for _, entity in pairs(store.entities) do
    if entity.tower and entity.tower.holder_id == holder_id then
      return entity
    end
  end
  return nil
end

-- Find hero entity by template_name
-- W14e: a ported hero can sit under a live key (kr1__hero_alleria in Origins,
-- whose own hero_alleria is a stage cameo). Match that key, never the bare name.
-- TASK-469 (W21C-07): stage true is the stage cameo itself (hero.stage_hero,
-- all/templates.lua:1308-1310) by its exact template, never a player's hero
-- and never the live key.
function M.find_hero_by_template(store, template_name, stage)
  if not store or not store.entities then return nil end
  if stage == true then
    for _, entity in pairs(store.entities) do
      if type(entity) == "table" and type(entity.hero) == "table" and entity.hero.stage_hero
          and entity.template_name == template_name then
        return entity
      end
    end
    return nil
  end
  local hs = package.loaded["mod.hooks.hero_spawn"]
  if type(hs) == "table" and type(hs.live_template) == "function" then
    local ok, live = pcall(hs.live_template, template_name)
    if ok and type(live) == "string" then template_name = live end
  end
  for _, entity in pairs(store.entities) do
    if entity.hero and entity.template_name == template_name then
      return entity
    end
  end
  return nil
end

-- Collect all hero entities, sorted by entity id for determinism
function M.get_sorted_heroes(store)
  if not store or not store.entities then return {} end
  local heroes = {}
  for id, entity in pairs(store.entities) do
    if entity.hero then
      heroes[#heroes + 1] = {id = id, entity = entity}
    end
  end
  table.sort(heroes, function(a, b) return a.id < b.id end)
  return heroes
end

--------------------------------------------------------------------------------
-- Build kind
--------------------------------------------------------------------------------

-- True in dev builds and autotest runs, where the debug boxes (the present
-- hook's status box, the CO-OP GOLD box) may show (TASK-311). A dev build is
-- v = "dev": the injector's mod/version.lua, or none (init.lua M.version);
-- the launcher writes its release X.Y.Z. An autotest run has init's
-- M.autotest set (init.lua setup_diagnostics). False when the mod object
-- isn't there.
function M.dev_overlays_on()
  local mp = package.loaded["mod.init"]
  if type(mp) ~= "table" then mp = rawget(_G, "_kr_mp") end
  if type(mp) ~= "table" then return false end
  return mp.version == "dev" or mp.autotest ~= nil
end

--------------------------------------------------------------------------------
-- Log text
--------------------------------------------------------------------------------

-- A Steam ID for a log line: ".." and its last 4 digits (a cdata uint64's
-- ULL suffix dropped), anything else as text. Info lines also go to the peer
-- (TASK-188 S188-8a); same as the short_sid copies in mod/net.
function M.short_sid(v)
  local s = tostring(v):gsub("U?LL$", "")
  if #s > 4 and s:match("^%d+$") then return ".." .. s:sub(-4) end
  return s
end

return M
