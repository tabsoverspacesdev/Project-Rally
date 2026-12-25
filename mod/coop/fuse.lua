-- The One Kingdom gate (TASK-396, docs/design/fuse.md section 5b).
--
-- A session is vanilla (started from a game row's Play, or solo) or a Grand
-- Rally with a set of joined campaigns. Content from another campaign is on
-- only when the session is a One Kingdom and that campaign is in the set
-- (C1). Linirea (kr1, the running game) is always in a One Kingdom's set.
--
-- The autotest switch --mp-fuse <set> turns it on (config.lua cfg.fuse);
-- without it mod/coop/fuse_boot.lua (TASK-385) sets it from the launcher's
-- request file, through M.configure as well. The client
-- following the host's session (C1, C3) is network work, not here.
--
-- TASK-710: the ruleset ("okr" default, or "classic"). In Classic Co-op the
-- One Kingdom is off (is_one_kingdom, campaign_joined false, read live) and
-- the other gates ask is_classic. The first ask loads the local pick once
-- through mod/coop/classic_rules.lua (the one require here, pcall'd).
--
-- Pure data otherwise: no game state, never throws.
local M = {}

M.RULESETS = { okr = true, classic = true }
M.ruleset = nil          -- nil until the local pick is read; then "okr" | "classic"
M.ruleset_src = nil      -- "file" | "default" | "autotest" | "host"
M._ruleset_boot = false  -- the local pick was asked for (once)

local function boot_ruleset()
  if M.ruleset ~= nil or M._ruleset_boot then return end
  M._ruleset_boot = true
  pcall(function() require("mod.coop.classic_rules").boot() end)
end

-- Sets the ruleset; true, or false for any other value (unchanged).
function M.set_ruleset(id, src)
  if not M.RULESETS[id] then return false end
  M._ruleset_boot = true
  M.ruleset, M.ruleset_src = id, src
  return true
end

-- "okr" or "classic"; okr until something says classic.
function M.ruleset_id()
  boot_ruleset()
  return M.ruleset == "classic" and "classic" or "okr"
end

function M.is_classic()
  return M.ruleset_id() == "classic"
end

-- J1 set bits per campaign (fuse.md section 4): 1 Frontiers, 2 Origins.
-- --mp-fuse takes them as a list: "1", "2" or "1,2".
M.BITS = { kr2 = 1, kr3 = 2 }
M.HOME_GAME = "kr1"

-- nil: a vanilla session. Else { kr1 = true, kr2 = true, ... }.
M.joined = nil

-- "1,2" -> { kr1 = true, kr2 = true, kr3 = true }, or nil and why.
function M.parse(value)
  local text = tostring(value)
  local set = { [M.HOME_GAME] = true }
  for part in (text .. ","):gmatch("([^,]*),") do
    local n = tonumber((part:gsub("^%s+", ""):gsub("%s+$", "")))
    local id = nil
    for game, bit in pairs(M.BITS) do
      if bit == n then id = game end
    end
    if not id then
      return nil, "fuse must be 1 (Frontiers), 2 (Origins) or 1,2, got '"
        .. text:sub(1, 20):gsub("%c", " ") .. "'"
    end
    set[id] = true
  end
  return set
end

-- The session from an autotest config (cfg.fuse, from M.parse) or nil:
-- no config or no switch is a vanilla session.
function M.configure(cfg)
  if M.ruleset == nil and not M._ruleset_boot then
    -- First call (init.lua start_xgame): an autotest cfg.ruleset counts.
    M._ruleset_boot = true
    pcall(function() require("mod.coop.classic_rules").boot(cfg) end)
  end
  local set = type(cfg) == "table" and cfg.fuse or nil
  M.joined = type(set) == "table" and set or nil
end

function M.is_one_kingdom()
  return M.joined ~= nil and not M.is_classic()
end

-- True only in a One Kingdom whose set holds campaign id ("kr2", "kr3").
function M.campaign_joined(id)
  return M.joined ~= nil and M.joined[id] == true and not M.is_classic()
end

return M
