-- Group votes: restart, call a wave early, quit (TASK-327a; design
-- docs/design/synced-restart.md V2, V3, V9, V10).
--
-- The host is the judge. Players send vote_start {action, args},
-- vote_cast {vote_id, yes} and vote_cancel {vote_id} on lockstep's immediate
-- path; the voter is the transport's from_pid (lockstep checks it), never a
-- body field. The host keeps one open vote, its wall-clock timer and the
-- tally, and broadcasts vote_state {vote_id, action, args, by, yes_ids,
-- no_ids, need, seconds_left, result} after each change; its own card
-- (mod/ui/vote_card.lua) gets the same table. A passed vote runs through the
-- runner lockstep gives init.
--
-- Rules:
--   need = ceil(N / 2), N = players connected (self included). Only yes votes
--     cast by players other than the starter count; the starter can't vote.
--   pass as soon as yes >= need; fail as soon as yes + unanswered < need, or
--     after VOTE_SECONDS; with N = 1 at the start the action runs at once.
--   one vote at a time; a starter whose vote failed or who cancelled waits
--     RETRY_SECONDS before starting any vote again; no restart vote for
--     RESTART_GAP_SECONDS after a restart, nor before the host's tick moved.
--   closed with no result: the starter cancels or leaves, the level ends or
--     changes, or a call_wave's group went out on its own. When the last
--     other voter leaves, the starter is alone and the vote passes (N = 1).
--   a player who leaves loses their vote, and N and need are recomputed (V10).
-- The card may answer from inside on_vote_state (the autotest bots do), so a
-- broadcast can re-enter handle(); the open vote is cleared before each
-- final broadcast and nothing reads it after one.

local M = {}

local log = require("mod.logger").get("VOTE")

M.ACTIONS = { call_wave = true, restart = true, quit = true }
M.REQUESTS = { vote_start = true, vote_cast = true, vote_cancel = true }
M.VOTE_SECONDS = 10      -- V2 timeout, wall time; silence counts as no
M.RETRY_SECONDS = 5      -- V9 retry wait after a failed or cancelled vote, any action (S327a-4)
M.RESTART_GAP_SECONDS = 3  -- no restart vote this long after a restart (S327a-1)
M.MAX_GROUP = 1000       -- call_wave group: a whole number from 1 (levels have tens)
M.MAX_PID = 64           -- player ids are small whole numbers (lockstep MAX_PLAYERS 8)
M.DROP_INFO_MAX = 5      -- VOTE drop info lines per reason per level, then debug

M._open = nil            -- the open vote (host only)
M._seq = 0               -- last vote id handed out; per process, never reset
M._retry = {}            -- [pid] = wall time the starter's retry wait ends
M._last_restart = nil    -- {at = wall time, tick = store.tick after it}: the host's last restart this level entry
M._drops = {}            -- [reason] = drops this level
M._gone = {}             -- [pid] = true: left this level by a forced exit (V10)
M._hooks = nil           -- {send, run, now, level_running}, from lockstep
M._ls = nil              -- lockstep

local function finite(v)
  return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

local function whole_in(v, lo, hi)
  return finite(v) and v == math.floor(v) and v >= lo and v <= hi
end

-- reason is a fixed string; detail a number or a fixed string, never packet text.
local function drop(reason, pid, detail)
  local n = (M._drops[reason] or 0) + 1
  M._drops[reason] = n
  local write = n <= M.DROP_INFO_MAX and log.info or log.debug
  write("VOTE drop %s from P%s (%s) #%d", reason, tostring(tonumber(pid)), tostring(detail), n)
end

local function now()
  local h = M._hooks
  return h and h.now() or os.clock()
end

local function connected()
  local ls = M._ls
  local set = {}
  if type(ls) ~= "table" or type(ls.connected_players) ~= "table" then return set end
  -- a peer the peer watch reports silent counts as gone while it stays silent
  local silent = type(ls._peer_silent) == "table" and ls._peer_silent or {}
  -- TASK-442 (d): a rejoined pid sits on the map until its level_loaded
  local away = type(ls._rejoin_away) == "table" and ls._rejoin_away or {}
  for pid, on in pairs(ls.connected_players) do
    if on == true and whole_in(pid, 1, M.MAX_PID) and not M._gone[pid] and not silent[pid]
        and away[pid] == nil then
      set[pid] = true
    end
  end
  return set
end

local function count(set)
  local n = 0
  for _ in pairs(set) do n = n + 1 end
  return n
end

local function sorted_ids(set)
  local ids = {}
  for pid in pairs(set) do ids[#ids + 1] = pid end
  table.sort(ids)
  return ids
end

-- The card on this side (mod/ui/vote_card.lua, TASK-327b), if it loads.
-- Callers read on_vote_state off the module at call time, never a cached
-- copy, so a wrapper put on the field (the autotest bots') runs.
local function card()
  local ok, c = pcall(require, "mod.ui.vote_card")
  if ok and type(c) == "table" and type(c.on_vote_state) == "function" then return c end
  return nil
end

local function state_of(v, result)
  local left = M.VOTE_SECONDS - (now() - v.started)
  left = math.max(0, math.min(M.VOTE_SECONDS, math.floor(left * 10 + 0.5) / 10))
  local args = {}
  if v.args.group then args.group = v.args.group end
  return {
    vote_id = v.id, action = v.action, args = args, by = v.by,
    yes_ids = sorted_ids(v.yes), no_ids = sorted_ids(v.no), need = v.need,
    seconds_left = left, result = result,
  }
end

-- To the peers first, then our own card (which may answer at once).
local function broadcast(v, result)
  local st = state_of(v, result)
  local h = M._hooks
  if h then
    local ok, err = pcall(h.send, "vote_state", st)
    if not ok then log.error("VOTE vote_state send failed: %s", tostring(err)) end
  end
  local c = card()
  if c then
    local ok, err = pcall(c.on_vote_state, st)
    if not ok then log.error("VOTE own card failed: %s", tostring(err)) end
  end
end

-- Per starter, whatever the action: cycling call_wave, restart and quit
-- can't put up a card faster than one per RETRY_SECONDS (S327a-4).
local function set_retry(v)
  M._retry[v.by] = now() + M.RETRY_SECONDS
end

local function finish(v, result, why)
  M._open = nil
  local ms = math.floor((now() - v.started) * 1000 + 0.5)
  log.info("VOTE %s %s by P%d (id %d, %s, yes %d no %d need %d, %d ms)", result, v.action,
    v.by, v.id, why, count(v.yes), count(v.no), v.need, ms)
  if result == "fail" or why == "cancelled" then set_retry(v) end
  broadcast(v, result)
  if result == "pass" and M._hooks then
    local ok, err = pcall(M._hooks.run, v.action, v.args, v.by)
    if not ok then log.error("VOTE %s run failed: %s", v.action, tostring(err)) end
  end
end

-- call_wave: the group is offered on the host, or is the first one the host
-- has not offered yet (command_exec holds such a call until it is: the
-- caller's schedule can run ahead). command_exec's first_unoffered_group rule.
local function wave_callable(store, group)
  local offered = store.next_wave_group_ready
  if type(offered) == "table" then
    local idx = offered.group_idx
    return finite(idx) and (group == idx or group == idx + 1)
  end
  local sent = store.wave_group_number
  return whole_in(sent, 0, M.MAX_GROUP) and group == sent + 1
end

-- The group went out (wave_group_number is the last group sent,
-- all/systems.lua:388-389).
local function wave_gone(store, group)
  local sent = store.wave_group_number
  return finite(sent) and sent >= group
end

-- V10 and V2: drop the votes of players who left, recompute need, and pass or
-- fail when the tally or the timer decides it. True when the vote finished.
local function evaluate(v)
  local players = connected()
  for _, set in ipairs({ v.yes, v.no }) do
    for pid in pairs(set) do
      if not players[pid] then set[pid] = nil end
    end
  end
  if not players[v.by] then
    finish(v, "closed", "starter left")
    return true
  end
  if count(players) <= 1 then
    -- the last other voter left: the starter is alone, and a vote at N = 1
    -- passes, as a fresh one does (the manager's call, 2026-12-17)
    finish(v, "pass", "alone")
    return true
  end
  v.need = math.ceil(count(players) / 2)
  local yes, unanswered = count(v.yes), 0
  for pid in pairs(players) do
    if pid ~= v.by and not v.yes[pid] and not v.no[pid] then unanswered = unanswered + 1 end
  end
  if yes >= v.need then
    finish(v, "pass", "yes")
    return true
  end
  if yes + unanswered < v.need then
    finish(v, "fail", "can't pass")
    return true
  end
  local t = now()
  if t - v.started >= M.VOTE_SECONDS or t < v.started then
    finish(v, "fail", "timeout")
    return true
  end
  return false
end

local function start(body, pid)
  local action = body.action
  if not M.ACTIONS[action] then
    return drop("bad action", pid, type(action) == "string" and "unknown" or type(action))
  end
  local args = {}
  if action == "call_wave" then
    local group = type(body.args) == "table" and body.args.group or nil
    if not whole_in(group, 1, M.MAX_GROUP) then return drop("bad group", pid, action) end
    args.group = group
  end
  local h, ls = M._hooks, M._ls
  local store = ls and ls.store
  if type(store) ~= "table" or not h or not h.level_running() then
    return drop("no level", pid, action)
  end
  if M._gone[pid] then return drop("left the level", pid, action) end
  -- S442-1: a rejoined pid is out of N, so its own start would pass alone
  if type(ls._rejoin_away) == "table" and ls._rejoin_away[pid] ~= nil then
    return drop("rejoining", pid, action)
  end
  if M._open then return drop("busy", pid, action) end
  local t = now()
  local wait = M._retry[pid]
  if wait and t < wait and t >= wait - M.RETRY_SECONDS then
    return drop("retry wait", pid, action)
  end
  -- S327a-1: the joiner applies a restart at most once a second and only once
  -- its tick moved since the last one, so the host never asks for one sooner
  -- (N-327a-4: paused at the restart's tick, the 3 s alone would split).
  local last = M._last_restart
  if action == "restart" and last and ((t < last.at + M.RESTART_GAP_SECONDS and t >= last.at)
      or store.tick == last.tick) then
    return drop("too soon", pid, action)
  end
  if action == "call_wave" and (store.game_outcome ~= nil
      or not wave_callable(store, args.group)) then
    return drop("group not callable", pid, args.group)
  end
  M._seq = M._seq + 1
  local n = count(connected())
  local v = { id = M._seq, action = action, args = args, by = pid, yes = {}, no = {},
    started = t, store = store, ended = store.game_outcome ~= nil,
    need = math.ceil(n / 2) }
  M._open = v
  log.info("VOTE start %s by P%d (id %d, N=%d, need %d%s)", action, pid, v.id, n, v.need,
    args.group and (", group " .. args.group) or "")
  if n <= 1 then
    finish(v, "pass", "alone")
    return
  end
  if not evaluate(v) then broadcast(v, "open") end
end

local function cast(body, pid)
  local v = M._open
  if not v or body.vote_id ~= v.id then return drop("no such vote", pid, "cast") end
  if pid == v.by then return drop("starter cast", pid, v.id) end
  if v.yes[pid] or v.no[pid] then return drop("second cast", pid, v.id) end
  if type(body.yes) ~= "boolean" then return drop("bad yes", pid, v.id) end
  if body.yes then v.yes[pid] = true else v.no[pid] = true end
  log.info("VOTE cast %s P%d %s (id %d)", v.action, pid, body.yes and "yes" or "no", v.id)
  if not evaluate(v) then broadcast(v, "open") end
end

local function cancel(body, pid)
  local v = M._open
  if not v or body.vote_id ~= v.id then return drop("no such vote", pid, "cancel") end
  if pid ~= v.by then return drop("cancel by a voter", pid, v.id) end
  finish(v, "closed", "cancelled")
end

-- lockstep, at every level entry: hooks = {send(cmd_type, body),
-- run(action, args, by), now(), level_running()}.
function M.init(ls, hooks)
  M._ls = ls
  M._hooks = hooks
end

-- HOST: a vote request from pid (the transport's sender, or our own id).
function M.handle(kind, body, pid)
  local ls = M._ls
  if type(ls) ~= "table" or not ls.is_host then return drop("not the host", pid, "request") end
  if not whole_in(pid, 1, M.MAX_PID) then return drop("bad sender", pid, "request") end
  if type(body) ~= "table" then return drop("bad body", pid, "request") end
  if kind == "vote_start" then
    start(body, pid)
  elseif kind == "vote_cast" then
    cast(body, pid)
  elseif kind == "vote_cancel" then
    cancel(body, pid)
  else
    drop("bad request", pid, "request")
  end
end

-- HOST, every frame (also while paused: the timer is wall time).
function M.update()
  local v = M._open
  if not v then return end
  local ls = M._ls
  if type(ls) ~= "table" or not ls.is_host then
    M._open = nil
    return
  end
  local store = ls.store
  if store ~= v.store then return finish(v, "closed", "level changed") end
  if not v.ended and store.game_outcome ~= nil then
    return finish(v, "closed", "level ended")
  end
  if v.action == "call_wave" and wave_gone(store, v.args.group) then
    return finish(v, "closed", "wave came")
  end
  evaluate(v)
end

-- CLIENT: the host's vote_state (lockstep took it from the host only), for
-- the card, which checks every field.
function M.on_state(st)
  local c = card()
  if not c then
    log.debug("VOTE vote_state with no card")
    return
  end
  local ok, err = pcall(c.on_vote_state, st)
  if not ok then log.error("VOTE card failed: %s", tostring(err)) end
end

-- HOST: a raw call_wave or quit_level from a joiner (V9), dropped by lockstep.
-- A joiner's quit_level is its forced exit (game_hooks.quit_now: the
-- sync-start timeout or an addon guard's refusal): the manager's decision of
-- 2026-12-17 counts it as a V10 leave for the rest of this level, so N and
-- need are recomputed and that player's vote is dropped.
function M.note_raw_drop(cmd_type, pid)
  drop(cmd_type == "call_wave" and "raw call_wave" or "raw quit_level", pid, "not voted")
  if cmd_type ~= "quit_level" or not whole_in(pid, 1, M.MAX_PID) or M._gone[pid] then return end
  M._gone[pid] = true
  log.info("VOTE P%d left the level (forced exit); N now %d", pid, count(connected()))
  local v = M._open
  if v then evaluate(v) end
end

-- Level entry and restart (V8): the open vote ends here with no broadcast
-- (every side closes its own card), and retry waits and drop counts start
-- over. Players gone by a forced exit stay gone until the next level entry.
function M.reset(reason)
  local v = M._open
  if v then
    log.info("VOTE closed %s by P%d (id %d, %s)", v.action, v.by, v.id, tostring(reason))
  end
  M._open = nil
  M._retry = {}
  M._drops = {}
  if reason ~= "restart" then
    M._gone = {}
    M._last_restart = nil
  end
end

-- HOST (S327a-1): lockstep's host_restart, after the restart ran; tick is
-- the new level's store.tick.
function M.note_restart(tick)
  M._last_restart = {at = now(), tick = tick}
end

-- HOST: a peer left or went silent (lockstep's peer watch). The open vote is
-- re-evaluated at once: closed if its starter left, passed if the starter
-- is now alone.
function M.peer_left()
  local v = M._open
  if v then evaluate(v) end
end

-- Our own session ended: an open vote closes with a broadcast (our card
-- closes with it); on a joiner an open card closes.
function M.close(reason)
  local v = M._open
  if v then return finish(v, "closed", reason) end
  local c = card()
  if c and type(c.is_open) == "function" and type(c.close) == "function" then
    local ok, open = pcall(c.is_open)
    if ok and open then pcall(c.close, reason) end
  end
end

function M.is_open()
  return M._open ~= nil
end

return M
