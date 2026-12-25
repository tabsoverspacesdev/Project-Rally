-- One Kingdom boot (TASK-385, docs/design/fuse.md 2c and 2d): the game side
-- of the launcher's One Kingdom button.
--
--   request  mp_fuse_request.txt in KR1's own save folder, read once, right
--            after love.load sets that folder (setIdentity, the first line
--            of main.lua love.load, before the title screen). At most
--            MAX_REQUEST_BYTES, parsed exactly, never run, no path taken from
--            it, and never written (S385-1). Valid: t at most MAX_AGE_S old
--            and at most MAX_AHEAD_S ahead. Every request looked at is
--            recorded in the mod's own SEEN file (its nonce, or a hash of a
--            file that doesn't parse) before anything acts on it, and a
--            recorded one is skipped without a line: used once, logged once
--            (hop.lua's shape, S384-2(d)). A valid request that can't be
--            recorded is ignored (fail closed). A valid one becomes the
--            session's set through fuse.configure (the only setter) and logs
--            "request ok"; another logs "request ignored: <why>"; no file and
--            a recorded one log nothing and write nothing.
--   progress mp_fuse_progress.txt, written whole at each stage start and once
--            at the end (s=7 p=100, r=done, or r=fail with the first code).
--            SEEN and progress go through mod/coop/safe_write.lua (a new
--            temp file renamed over the name), never through a planted link.
--            Stages (2c):
--              1 the request read             (M.read)
--              2 Frontiers mounted at krf/    (M.stage_mounts, codes 1/3)
--              3 Origins mounted at kro/      (M.stage_mounts, codes 2/4)
--              4 Frontiers data: the loader on (M.finish, code 3; 6 no loader)
--              5 Origins data: its probe file  (M.finish, code 4)
--              6 campaign saves: nothing to read yet (TASK-388)
--              7 done
--            A campaign outside the set passes its stages with no code. A
--            campaign that fails leaves the set at that stage (S385-2),
--            through fuse.configure; with only Linirea left, or on code 6,
--            the session is plain.
-- No valid request: plain co-op, nothing here runs past the read. Logs give
-- fixed words and numbers only, never the nonce or a path. Never throws.
local log = require("mod.logger").get("FUSE")

local M = {}

M.REQUEST = "mp_fuse_request.txt"
M.PROGRESS = "mp_fuse_progress.txt"
M.SEEN = "mp_fuse_seen.txt"
M.LEGACY_USED = "mp_fuse used\n"   -- what r1 builds wrote into the request
M.MAX_REQUEST_BYTES = 64
M.MAX_SEEN_BYTES = 64
M.MAX_AGE_S = 120
M.MAX_AHEAD_S = 10
M.MAX_TIME_DIGITS = 12
M.NONCE_LEN = 16
M.SAVE_FOLDER = "kingdom_rush"   -- KR1's version.identity
M.LAST_STAGE = 7
M.DONE_PCT = 100

-- Reason codes (fuse.md 2d).
M.C_KRF_MISSING, M.C_KRO_MISSING = 1, 2
M.C_KRF_UNREADABLE, M.C_KRO_UNREADABLE = 3, 4
M.C_FAILED = 6

-- g -> the --mp-fuse list fuse.parse takes.
local SET_LISTS = { ["1"] = "1", ["2"] = "2", ["3"] = "1,2" }
local NOT_INSTALLED = "not installed"   -- xgame.lua check_readable's ENOENT words
local HASH_MUL, HASH_MOD = 31, 2147483629

M._checked = false  -- the request was looked at (once per process)
M.request = nil     -- {n, t, g} of the valid request, or nil
M.save_dir = nil    -- the save folder the request came from
M.code = 0          -- the first failure code, 0 while fine
M.finished = false
M.mount_stub = nil  -- test runs only: fn(id) -> a result standing in for id's mount, or nil

local function fs()
  local l = rawget(_G, "love")
  return type(l) == "table" and type(l.filesystem) == "table" and l.filesystem or nil
end

local function safe_write(name, text)
  local ok, w = pcall(require, "mod.coop.safe_write")
  if not (ok and type(w) == "table") then return false end
  return w.write(M.save_dir, name, text) == true
end

-- {n, t, g} from a request's text, or nil, why. Exact: the four lines the
-- launcher writes, size checked before any match.
function M.parse(text)
  if type(text) ~= "string" then return nil, "malformed" end
  if #text > M.MAX_REQUEST_BYTES then return nil, "oversized" end
  local n, t, g = text:match("^mp_fuse 1\nn=([0-9a-f]+)\nt=(%d+)\ng=([123])\n$")
  if not n or #n ~= M.NONCE_LEN or #t > M.MAX_TIME_DIGITS then return nil, "malformed" end
  return { n = n, t = tonumber(t), g = g }
end

-- What SEEN keeps for a request: "n<nonce>" for one that parses, else the
-- size and a hash of the bytes read ("u" when nothing could be read).
function M.key(text, req)
  if req then return "n" .. req.n end
  if type(text) ~= "string" then return "u" end
  local h = 0
  for i = 1, #text do h = (h * HASH_MUL + text:byte(i)) % HASH_MOD end
  return "x" .. #text .. "-" .. h
end

-- The key SEEN holds, or nil (none, not the save folder's own file, bad).
local function read_seen(f, save)
  local ok_e, there = pcall(f.exists, M.SEEN)
  if not (ok_e and there) then return nil end
  local ok_d, real = pcall(f.getRealDirectory, M.SEEN)
  if not ok_d or real ~= save then return nil end
  local ok_r, text = pcall(f.read, M.SEEN, M.MAX_SEEN_BYTES)
  return ok_r and type(text) == "string" and text:match("^([%w%-]+)\n$") or nil
end

-- Writes the progress file; false when it couldn't.
function M.write_progress(stage, pct, result, code)
  local req = M.request
  if not req then return false end
  local text = string.format("mp_fuse 1\nn=%s\ns=%d\np=%d\nr=%s\nc=%d\n", req.n, stage, pct,
    result, code)
  if not safe_write(M.PROGRESS, text) then
    log.error("progress not written (stage %d)", stage)
    return false
  end
  return true
end

local function stage(s)
  log.info("stage %d", s)
  M.write_progress(s, 0, "run", 0)
end

local function fail(code)
  if M.code == 0 then M.code = code end
end

local function the_fuse()
  local fuse = package.loaded["mod.coop.fuse"]
  return type(fuse) == "table" and fuse or nil
end

-- S385-2: campaign id leaves the session (fuse.configure, the one setter);
-- id nil, or only Linirea left: a plain session.
local function drop(id)
  local fuse = the_fuse()
  if not fuse then return end
  local set, left = nil, false
  if id and type(fuse.joined) == "table" then
    set = {}
    for k, v in pairs(fuse.joined) do
      if k ~= id then
        set[k] = v
        if k ~= fuse.HOME_GAME then left = true end
      end
    end
  end
  pcall(fuse.configure, left and { fuse = set } or nil)
end

-- Reads the request once the save folder is KR1's. now: os.time() (tests
-- pass their own). Returns the session set (fuse.parse) of a valid request,
-- else nil, why.
function M.read(now)
  if M._checked then return nil, "checked" end
  local f = fs()
  if not (f and type(f.getSaveDirectory) == "function") then return nil, "no fs" end
  local save = f.getSaveDirectory()
  local leaf = type(save) == "string" and save:match("([^/\\]+)$") or nil
  if not leaf or leaf:lower() ~= M.SAVE_FOLDER then return nil, "save folder not set" end
  M._checked = true
  local ok_e, there = pcall(f.exists, M.REQUEST)
  if not (ok_e and there) then return nil, "none" end
  -- Only the save folder's own file, never one an add-on or the exe ships
  -- at the same name (S319-1).
  local ok_d, real = pcall(f.getRealDirectory, M.REQUEST)
  if not ok_d or type(real) ~= "string" or real ~= save then
    log.info("request ignored: not in the save folder")
    return nil, "not in the save folder"
  end
  local ok_r, text = pcall(f.read, M.REQUEST, M.MAX_REQUEST_BYTES + 1)
  if not ok_r then text = nil end
  if text == M.LEGACY_USED then return nil, "used" end
  local req, why = nil, "unreadable"
  if type(text) == "string" then req, why = M.parse(text) end
  local key = M.key(text, req)
  if read_seen(f, save) == key then return nil, "used" end
  now = now or os.time()
  if req and req.t - now > M.MAX_AHEAD_S then req, why = nil, "from the future" end
  if req and now - req.t > M.MAX_AGE_S then req, why = nil, "too old" end
  M.save_dir = save
  local recorded = safe_write(M.SEEN, key .. "\n")
  if not req then
    log.info("request ignored: %s", why)
    return nil, why
  end
  if not recorded then
    log.error("request not recorded as used: ignored")
    return nil, "not recorded"
  end
  local fuse = the_fuse()
  local set = fuse and fuse.parse(SET_LISTS[req.g]) or nil
  if not set then return nil, "bad set" end
  M.request = req
  log.info("request ok g=%s age %d", req.g, now - req.t)
  stage(1)
  return set
end

local function joined(id)
  local fuse = the_fuse()
  return fuse ~= nil and fuse.campaign_joined(id) == true
end

-- N-385-4 (TASK-408): Frontiers left the set (a failed stage or a throw)
-- after the loader went on: the loader goes off too. Every content path
-- (towers, heroes, buff lists, level wraps, the handshake's x) reads its
-- enabled, so plain co-op offers nothing from Frontiers. Through the
-- loader's off() (TASK-412b), which also takes the crossbow out of the build
-- menu. At boot no level has run add_menus yet (it runs in E:load of a
-- level), so the item cannot be there now; off() covers it anyway.
local function loader_off_unless_joined(loader)
  if joined("kr2") then return end
  local l = type(loader) == "table" and loader or package.loaded["mod.content.xgame_loader"]
  if type(l) ~= "table" or l.enabled ~= true then return end
  local ok, err = pcall(l.off, "not in the session")
  if not ok then   -- fail closed: every content path reads enabled
    l.enabled = false
    log.error("Frontiers content off failed: %s", tostring(err))
    return
  end
  log.info("Frontiers content off: not in the session")
end

-- The code for a mount outcome: nil when mounted, missing for an exe that
-- isn't there, unreadable for anything else.
local function mount_code(res, missing, unreadable)
  if type(res) == "table" and res.rc then return nil end
  local why = type(res) == "table" and tostring(res.skipped) or ""
  if why:sub(-#NOT_INSTALLED) == NOT_INSTALLED then return missing end
  return unreadable
end

-- A failed campaign: its code (the first one wins) and out of the set.
local function campaign_failed(id, code)
  fail(code)
  drop(id)
end

-- M.mount_stub's stand-in for campaign id, or nil (always nil in players' games).
local function stub_result(id)
  local f = M.mount_stub
  if type(f) ~= "function" then return nil end
  return f(id)
end

local function do_mounts()
  local xgame = require("mod.content.xgame")
  stage(2)
  if joined("kr2") then
    local res = stub_result("kr2") or xgame.result
    local code = mount_code(res, M.C_KRF_MISSING, M.C_KRF_UNREADABLE)
    if code then campaign_failed("kr2", code) end
  end
  stage(3)
  if joined("kr3") then
    local res = stub_result("kr3") or xgame.mount_origins()
    local code = mount_code(res, M.C_KRO_MISSING, M.C_KRO_UNREADABLE)
    if code then campaign_failed("kr3", code) end
  end
end

-- Stages 2 and 3, right after xgame.mount() ran (or would have: a set
-- without Frontiers never mounts it). Only with a valid request.
function M.stage_mounts()
  if not M.request or M.finished then return end
  local ok = pcall(do_mounts)
  if not ok then
    log.error("mount stages failed")
    fail(M.C_FAILED)
    drop(nil)
  end
end

local function do_finish(loader)
  local xgame = require("mod.content.xgame")
  stage(4)
  if joined("kr2") then
    if type(loader) ~= "table" then
      fail(M.C_FAILED)
      drop(nil)
    elseif loader.enabled ~= true then
      campaign_failed("kr2", M.C_KRF_UNREADABLE)
    end
  end
  stage(5)
  local kro = xgame.origins_result
  if joined("kr3") and not (kro and kro.rc and kro.templates == true) then
    campaign_failed("kr3", M.C_KRO_UNREADABLE)
  end
  stage(6)
end

-- Stages 4 to 7 once, after the Frontiers loader's install ran (loader: the
-- xgame_loader module, nil when it didn't load or isn't in the set).
function M.finish(loader)
  if not M.request or M.finished then return end
  M.finished = true
  if not pcall(do_finish, loader) then
    log.error("data stages failed")
    fail(M.C_FAILED)
    drop(nil)
  end
  loader_off_unless_joined(loader)
  local result = M.code == 0 and "done" or "fail"
  M.write_progress(M.LAST_STAGE, M.DONE_PCT, result, M.code)
  if M.code == 0 then log.info("done") else log.info("fail %d", M.code) end
end

-- At mod start (before love.load): read the request right after the game
-- sets its save folder. on_request(): called after a valid request set the
-- session, still inside love.load. False when there's no setIdentity.
function M.install(on_request)
  local f = fs()
  if not (f and type(f.setIdentity) == "function") then return false end
  if f._mp_fuse_original_setIdentity then return true end
  f._mp_fuse_original_setIdentity = f.setIdentity
  f.setIdentity = function(...)
    local result = { f._mp_fuse_original_setIdentity(...) }
    if not M._checked then
      local ok, set = pcall(M.read)
      if not ok then
        log.error("request check failed")
      elseif set then
        local fuse = the_fuse()
        local started = fuse ~= nil and pcall(fuse.configure, { fuse = set })
        if started and on_request then started = pcall(on_request) end
        if not started then
          -- Fail closed: a plain session, and the launcher hears it.
          drop(nil)
          log.error("One Kingdom start failed")
          fail(M.C_FAILED)
          M.finish(nil)
        end
      end
    end
    return unpack(result)
  end
  return true
end

return M
