-- MP Mod: Dynamic overlay in present() hook with debug
_mp_frame = 0
_mp_original_present = love.graphics.present
_mp_original_update = nil
_mp_original_mousepressed = nil
_mp_original_mousereleased = nil
_mp_update_hooked = false
_mp_mouse_hooked = false
_mp_mouserel_hooked = false
_mp_default_font = nil
_mp_debug_info = "init"
_mp_world_map_failed = false

love.graphics.present = function()
	_mp_frame = _mp_frame + 1
	local w = love.graphics.getWidth()
	local h = love.graphics.getHeight()

	-- Try to hook love.update if not already hooked (for wave intercept)
	if not _mp_update_hooked and love.update and love.update ~= _mp_original_update then
		_mp_original_update = love.update
		love.update = function(dt)
			-- Run wave intercept BEFORE game processes
			if _kr_mp and _kr_mp.lockstep and _kr_mp.lockstep.lobby_ready then
				pcall(function() _kr_mp.lockstep.intercept_wave_trigger() end)
			end
			return _mp_original_update(dt)
		end
		_mp_update_hooked = true
	end

	-- Try to hook love.mousepressed if not already hooked (for lobby UI clicks)
	if not _mp_mouse_hooked and love.mousepressed and love.mousepressed ~= _mp_original_mousepressed then
		_mp_original_mousepressed = love.mousepressed
		love.mousepressed = function(x, y, button, istouch, presses)
			-- Handle lobby clicks first
			if _kr_mp and _kr_mp.lobby then
				local ok, handled = pcall(function()
					return _kr_mp.lobby.handle_click(x, y, button)
				end)
				if ok and handled then return end
			end
			-- Pass to original handler
			if _mp_original_mousepressed then
				return _mp_original_mousepressed(x, y, button, istouch, presses)
			end
		end
		_mp_mouse_hooked = true
	end

	-- Try to hook love.mousereleased if not already hooked (for KUI button release)
	if not _mp_mouserel_hooked and love.mousereleased and love.mousereleased ~= _mp_original_mousereleased then
		_mp_original_mousereleased = love.mousereleased
		love.mousereleased = function(x, y, button, istouch, presses)
			-- Handle lobby release first
			if _kr_mp and _kr_mp.lobby then
				local ok, handled = pcall(function()
					return _kr_mp.lobby.handle_release(x, y, button)
				end)
				if ok and handled then return end
			end
			-- Pass to original handler
			if _mp_original_mousereleased then
				return _mp_original_mousereleased(x, y, button, istouch, presses)
			end
		end
		_mp_mouserel_hooked = true
	end

	-- TASK-647: the One Kingdom world map before the lobby. main_hook's
	-- love.update hook runs its frame calls (update_frame) but goes in only
	-- on host or join; until then they run here, never both in one frame
	-- (main_hook.frame_hook_on). Before lockstep and lobby, so a hook that
	-- goes in later in this present() leaves no frame without a call. The
	-- same calls in main_hook's order: the move probe, the map, the move's
	-- clouds (a flag of another game moves under them), then their draw,
	-- which pushes, pcalls its drawing and pops itself (not in a pcall).
	-- Switch off: one require lookup and enabled(), nothing else.
	local _mh = _kr_mp and _kr_mp.main_hook
	if _kr_mp and not (_mh and _mh.frame_hook_on and _mh.frame_hook_on()) then
		local _wok, _wm = pcall(require, "mod.coop.world_map")
		local _on_ok, _on = pcall(function() return _wok and _wm.enabled() end)
		if _on_ok and _on == true then
			local _dt = love.timer.getDelta()
			local _probe = _mh and _mh.world_move
			if _probe then pcall(_probe.frame, love.timer.getTime()) end
			local _ok, _err = pcall(_wm.update, _dt)
			if not _ok and not _mp_world_map_failed then
				_mp_world_map_failed = true
				local f = io.open("_mp_lockstep_log.txt", "a")
				if f then f:write("[PRESENT ERROR] world_map.update: " .. tostring(_err) .. "\n"); f:flush(); f:close() end
			end
			local _mok, _move = pcall(require, "mod.coop.world_move")
			if _mok and type(_move) == "table" then pcall(_move.map_frame, _dt) end
			local _clouds = _mh and _mh.world_clouds
			if _clouds then _clouds() end
		end
	end

	-- Update network every frame (process incoming packets)
	if _kr_mp and _kr_mp.lockstep then
		local _ok, _err = pcall(function() _kr_mp.lockstep.update() end)
		if not _ok and _err then
			local f = io.open("_mp_lockstep_log.txt", "a")
			if f then f:write("[PRESENT ERROR] lockstep.update: " .. tostring(_err) .. "\n"); f:flush(); f:close() end
		end
	end

	-- Update lobby UI
	if _kr_mp and _kr_mp.lobby then
		local _ok, _err = pcall(function() _kr_mp.lobby.update(0.016) end)
		if not _ok and _err then
			local f = io.open("_mp_lockstep_log.txt", "a")
			if f then f:write("[PRESENT ERROR] lobby.update: " .. tostring(_err) .. "\n"); f:flush(); f:close() end
		end
	end

	-- TASK-111: no level start here. The not-ready countdown's one start is
	-- command_exec.check_delayed_start (run from lockstep.update above); the
	-- lobby's bar only displays it.

	-- Try to hook map screen button (keeps trying until screen_map loads)
	if _kr_mp and _kr_mp.map_button then
		pcall(function() _kr_mp.map_button.update() end)
	end

	-- Try to add MP slot to title screen (keeps trying until screen_slots loads)
	pcall(function()
		local mp_slot = require("mod.ui.mp_slot")
		if mp_slot then mp_slot.update() end
	end)

	-- Only draw in final game window
	if w > 500 then
		-- Reset state for overlay
		love.graphics.setCanvas()
		love.graphics.origin()
		love.graphics.setScissor()

		-- W33C-02: the old top-left status box (title, status, key help,
		-- debug and ping lines) is gone from every build.

		-- Draw co-op UI overlays (cursor, ownership indicators, gold)
		if _kr_mp and _kr_mp.lockstep and _kr_mp.lockstep.lobby_ready then
			pcall(function()
				local coop_ui = require("mod.coop.ui")
				if coop_ui and coop_ui.draw then
					coop_ui.draw()
				end
			end)
			pcall(function()
				local p = require("mod.ui.plot_owner_pulse")
				p.update(love.timer.getDelta())
				p.draw()
			end)
		end

		-- "Waiting for all players to load" game label (shown or hidden, TASK-311)
		pcall(function()
			local hero_spawn = require("mod.hooks.hero_spawn")
			if hero_spawn and hero_spawn.draw_waiting_overlay then
				hero_spawn.draw_waiting_overlay()
			end
		end)

		-- Draw MP loading screen (during sync start wait)
		pcall(function()
			local hero_spawn = require("mod.hooks.hero_spawn")
			if hero_spawn and hero_spawn.draw_loading_screen then
				hero_spawn.draw_loading_screen()
			end
		end)

		-- Draw cinematic hero spawn overlay
		pcall(function()
			local hero_spawn = require("mod.hooks.hero_spawn")
			if hero_spawn and hero_spawn.draw_cinematic_overlay then
				hero_spawn.draw_cinematic_overlay()
			end
		end)

		-- Pause resume countdown (option B, mod/hooks/pause_sync.lua sets
		-- _mp_resume_countdown): TASK-311, a game label on the level window
		-- (mod/coop/hud_label.lua), drawn by the game; nil takes it away.
		pcall(function()
			local hud_label = require("mod.coop.hud_label")
			hud_label.update("resume", hud_label.resume_text(_mp_resume_countdown))
		end)

		-- Draw lobby UI (on top of everything)
		if _kr_mp and _kr_mp.lobby then
			pcall(function() _kr_mp.lobby.draw() end)
		end
	end

	return _mp_original_present()
end
