-- mod/shared_state.lua — Centralized multiplayer state (replaces rawset/rawget _G globals)
--
-- All modules should use this instead of rawset(_G, "_mp_*", ...).
-- This makes the shared state explicit, typed, and searchable.

local M = {}

-- Frame counter (incremented in present() hook)
M.frame = 0

-- Overlay messages
M.last_ping = nil           -- String message to show in overlay
M.last_ping_frame = 0       -- Frame when last_ping was set

-- Wave sync guard
M.wave_exec_until = 0       -- Frame until which wave flag changes are from sync (not user)

-- Pause/resume
M.resume_countdown = 0      -- Seconds remaining in resume countdown (0 = not counting)

-- Hook state flags
M.mouse_hooked = false       -- love.mousepressed has been hooked
M.reset_hooks_pending = false -- Hooks need reset next frame (level transition)
M.start_executing = false    -- Currently executing a synced start_battle
M.quit_executing = false     -- Currently executing a synced quit_level
M.send_level_info_pending = false -- Need to send level_info on next update

-- Level mismatch
M.level_mismatch = false     -- Peer is on a different level

-- Pending level start (P2 receives start_battle before map loads)
M.pending_level = nil        -- {idx=N, mode=N} or nil

-- Restore random timing
M.restore_random_at = nil    -- Frame at which to restore original math.random

return M
