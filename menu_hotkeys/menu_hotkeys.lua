-- menu_hotkeys.lua
local mod = get_mod("menu_hotkeys")

local Views = require("scripts/ui/views/views")
local Missions = require("scripts/settings/mission/mission_templates")
local Promise = require("scripts/foundation/utilities/promise")
local UIWidget = require("scripts/managers/ui/ui_widget")
local MissionTemplates = require("scripts/settings/mission/mission_templates")
local MissionTypes = require("scripts/settings/mission/mission_types")
local Zones = require("scripts/settings/zones/zones")
local CircumstanceTemplates = require("scripts/settings/circumstance/circumstance_templates")
local ColorUtilities = require("scripts/utilities/ui/colors")
local UISoundEvents = require("scripts/settings/ui/ui_sound_events")
local DangerSettings = require("scripts/settings/difficulty/danger_settings")

-- ============================================================================
-- Cached globals and hoisted constants
-- ============================================================================

local table_insert			= table.insert
local pcall					= pcall

local COOP_MISSIONS = {
	coop_complete_objective = true,
	survival				= true,
	expedition				= true,
}

local RESOLVED_PROMISE = Promise.resolved()

-- Lazy cache for the SoloPlay mod reference (avoids repeated get_mod()).
local _soloplay_mod			= nil
local _soloplay_resolved	= false

local function get_soloplay_mod()
	if not _soloplay_resolved then
		_soloplay_mod		= get_mod("SoloPlay")
		_soloplay_resolved	= true
	end
	return _soloplay_mod
end

-- ################## Helper functions #############################

local function get_current_state()
	local ui_manager = Managers.ui
	if not ui_manager then
		return "unknown"
	end

	local current_state_name = ui_manager:get_current_state_name()
	if current_state_name == "StateMainMenu" then
		return "main_menu"
	elseif ui_manager:view_active("lobby_view") then
		return "lobby"
	end

	local game_mode_manager = Managers.state and Managers.state.game_mode
	local gamemode_name = game_mode_manager and game_mode_manager:game_mode_name() or "unknown"

	if COOP_MISSIONS[gamemode_name] then
		return "mission"
	elseif gamemode_name == "training_grounds" then
		return "shooting_range"
	end
	return gamemode_name
end

local function is_soloplay_active()
	local soloplay_mod = get_soloplay_mod()
	if soloplay_mod and soloplay_mod.is_soloplay then
		return soloplay_mod:is_soloplay()
	end
	return false
end

-- Fix for the Havoc Party Finder button: opens the Group Finder without closing the Havoc view.
local function _open_group_finder_from_havoc()
	local ui_manager = Managers.ui
	if not ui_manager then
		return
	end

	if ui_manager:view_active("havoc_background_view") then
		local context = {
			can_exit			= true,
			parent_view			= "havoc_background_view",
			allow_close_parent	= false,
		}
		local delay_ms = mod:get("group_finder_open_delay") or 500
		Promise.delay(delay_ms / 1000):next(function ()
			if ui_manager and ui_manager:view_active("havoc_background_view") then
				ui_manager:open_view("group_finder_view", nil, nil, nil, nil, context)
			end
		end)
	else
		ui_manager:open_view("group_finder_view")
	end
end

-- Use `mod:hook` (not `hook_safe`) because we intentionally *replace* the
-- vanilla Party Finder callback. The original `func` is deliberately not
-- called, otherwise the Havoc view would still close on vanilla code paths.
mod:hook(CLASS.HavocPlayView, "_cb_on_party_finder_pressed", function (func, self)
	if self._widgets_by_name.party_finder_button.content.hotspot.disabled then
		return
	end
	Managers.ui:play_2d_sound(UISoundEvents.default_click)
	_open_group_finder_from_havoc()
end)

-- Launch state for "Meat Grinder directly from the main menu".
local _meatgrinder_launch = nil

local function is_game_ready_for_hotkeys()
	local ui_manager = Managers.ui
	if not ui_manager then
		return false
	end

	-- Ignore input on the title and splash screens.
	local current_state = ui_manager:get_current_state_name()
	if current_state == "StateTitle" or current_state == "StateSplash" then
		return false
	end

	-- The local player must exist.
	local player = Managers.player and Managers.player:local_player(1)
	if not player then
		return false
	end

	return true
end

-- ################## Text input detection #############################

-- Safe access to widget content: only returns true when the widget is
-- actually being typed into. Never indexes a non-table value.
local function widget_is_writing(widget)
	if type(widget) ~= "table" then return false end
	local content = widget.content
	if type(content) ~= "table" then return false end
	return content.is_writing == true
end

-- Walks standard UI containers only (no arbitrary field traversal).
-- Covers vanilla views, DMF grids, view elements and popups.
local function container_has_writing(t, visited)
	if type(t) ~= "table" then return false end
	if visited[t] then return false end
	visited[t] = true

	-- The container itself is a widget with active text input.
	if widget_is_writing(t) then return true end

	-- DMF stores the currently edited widget here.
	local selected = t._selected_settings_widget
	if type(selected) == "table" and widget_is_writing(selected) then
		return true
	end

	-- Widgets (arrays and dicts).
	local c = t._widgets
	if type(c) == "table" then
		for _, w in pairs(c) do
			if widget_is_writing(w) then return true end
		end
	end
	c = t._widgets_by_name
	if type(c) == "table" then
		for _, w in pairs(c) do
			if widget_is_writing(w) then return true end
		end
	end

	-- Grids.
	c = t._grids
	if type(c) == "table" then
		for _, g in pairs(c) do
			if container_has_writing(g, visited) then return true end
		end
	end
	c = t._grids_by_name
	if type(c) == "table" then
		for _, g in pairs(c) do
			if container_has_writing(g, visited) then return true end
		end
	end

	-- View / constant elements (array and dict forms).
	c = t._elements
	if type(c) == "table" then
		for _, e in pairs(c) do
			if container_has_writing(e, visited) then return true end
		end
	end
	c = t._elements_by_name
	if type(c) == "table" then
		for _, e in pairs(c) do
			if container_has_writing(e, visited) then return true end
		end
	end

	return false
end

-- Known view-specific fields that hold widgets/grids/elements directly.
-- Only these are probed; we never traverse arbitrary fields on the view.
local VIEW_EXTRA_FIELDS = {
	"_profile_presets_element",  -- LoadoutNames
	"_top_panel",                -- Archivum Messelina
	"_categories_tab_bar",       -- Archivum Messelina
	"_penance_grid",             -- penance / Archivum
	"_input_legend_element",     -- various
	"_settings_grid",            -- DMF options (best-effort)
}

local function view_has_writing(view)
	if type(view) ~= "table" then return false end
	local visited = {}

	if container_has_writing(view, visited) then return true end

	for i = 1, #VIEW_EXTRA_FIELDS do
		local f = rawget(view, VIEW_EXTRA_FIELDS[i])
		if type(f) == "table" and container_has_writing(f, visited) then
			return true
		end
	end

	return false
end

-- Fallback list in case active_views() is unavailable.
local KNOWN_TEXT_INPUT_VIEWS = {
	"dmf_options_view",
	"group_finder_view",
	"social_menu_view",
}

local function is_text_input_active()
	local ui_manager = Managers.ui
	if not ui_manager then return false end

	-- Chat: covers vanilla chat and any mod hooking chat_using_input (name_it).
	local ok_chat, chat = pcall(ui_manager.chat_using_input, ui_manager)
	if ok_chat and chat then return true end

	-- Preferred path: iterate active views.
	local ok_av, active_views = pcall(ui_manager.active_views, ui_manager)
	if ok_av and type(active_views) == "table" then
		for _, entry in pairs(active_views) do
			local view
			if type(entry) == "string" then
				local ok_vi, v = pcall(ui_manager.view_instance, ui_manager, entry)
				if ok_vi then view = v end
			elseif type(entry) == "table" then
				view = entry
			end
			if view then
				local ok_vw, result = pcall(view_has_writing, view)
				if ok_vw and result then return true end
			end
		end
	else
		-- Fallback: check a known list of views with text input.
		for i = 1, #KNOWN_TEXT_INPUT_VIEWS do
			local ok_vi, view = pcall(ui_manager.view_instance, ui_manager, KNOWN_TEXT_INPUT_VIEWS[i])
			if ok_vi and view then
				local ok_vw, result = pcall(view_has_writing, view)
				if ok_vw and result then return true end
			end
		end
	end

	-- Constant elements (popups, name_it's ConstantElementPopupHandler, etc.).
	local ok_ce, ce = pcall(ui_manager.ui_constant_elements, ui_manager)
	if ok_ce and ce then
		local ok_c, result = pcall(container_has_writing, ce, {})
		if ok_c and result then return true end
	end

	return false
end

-- ################## Core open/close logic #############################

-- Views that expect a clean context (nothing on top of the hub or main
-- menu). Opening them while another menu is already open gives visual
-- overlap, conflicting hotkeys, and half-initialized widgets.
local EXCLUSIVE_VIEWS = {
	havoc_background_view		= true,
	mission_board_view			= true,
	contracts_background_view	= true,
	expedition_view				= true,
	crafting_view				= true,
	penance_overview_view		= true,
}

local MAIN_MENU_BASE = "main_menu_view"

local function has_clean_context(ui_manager, state)
	local top = ui_manager:active_top_view()
	if not top then
		return true
	end
	if state == "main_menu" and top == MAIN_MENU_BASE then
		return true
	end
	return false
end

local function can_activate_view(ui_manager, view)
	if not ui_manager then return false end
	if is_text_input_active() then return false end
	if ui_manager:has_active_view(view) then return false end

	if Views and Views[view] and Views[view].validation_function then
		local ok, result = pcall(Views[view].validation_function)
		if not ok or not result then
			return false
		end
	end
	return true
end

-- Unified function to open or close a view.
-- Works everywhere (main menu, psykhanium, hub, solo play).
-- In the main menu, validation is bypassed to allow opening all views.
local function open_or_close_view(view_name, context_override)
	if not is_game_ready_for_hotkeys() then
		return
	end
	local ui_manager = Managers.ui
	if not ui_manager then
		return
	end

	-- Do not react to hotkeys while the player is typing anywhere
	-- (chat, DMF search bar, text input widgets). Placed before the
	-- toggle branch so typing can't accidentally close an open menu.
	if is_text_input_active() then
		return
	end

	local state = get_current_state()

	-- Toggle: if the view is active and closing is enabled, close it.
	if mod:get("close_menu_with_hotkey") and ui_manager:view_active(view_name) then
		ui_manager:close_view(view_name)
		return
	end

	-- Exclusive views: refuse to stack on top of something else.
	if EXCLUSIVE_VIEWS[view_name] and not has_clean_context(ui_manager, state) then
		mod:debug(
			"Not opening %s: %s is on top",
			view_name,
			tostring(ui_manager:active_top_view()))
		return
	end

	-- Evaluate the SoloPlay checks only once per invocation.
	local soloplay_active  = is_soloplay_active()
	local soloplay_enabled = mod:get("enable_in_soloplay")

	-- Prohibited in normal missions, except for solo play with permission.
	if state == "mission" then
		if not (soloplay_active and soloplay_enabled) then
			return
		end
	end

	-- Respect user settings.
	if state == "shooting_range" and not mod:get("enable_in_psykhanium") then
		return
	end
	if soloplay_active and not soloplay_enabled then
		return
	end

	-- For the main menu, bypass validation.
	if state == "main_menu" then
		local context = context_override or { hub_interaction = true }
		ui_manager:open_view(view_name, nil, nil, nil, nil, context)
		return
	end

	-- Otherwise use the normal validation check.
	if can_activate_view(ui_manager, view_name) then
		local context = context_override or { hub_interaction = true }
		ui_manager:open_view(view_name, nil, nil, nil, nil, context)
	end
end

-- ################## Data loading utilities #############################

local function safe_promise(p)
	if p and p.next then
		return p
	end
	return RESOLVED_PROMISE
end

-- One loader per view that actually needs character data. Each fetches only
-- what its view reads, so opening Havoc never waits for narrative, contracts
-- or expedition, and training grounds never wait for havoc.
local _loading  = {}   -- key -> promise (loader in flight)
local _loaded   = {}   -- key -> true (loader succeeded for this character)
local _pending  = {}   -- key -> { callbacks waiting on the loader }
local _loaded_character = nil

local function _reset_data_state(character_id)
	_loading          = {}
	_loaded           = {}
	_pending          = {}
	_loaded_character = character_id
end

local function _run_callbacks(key, callbacks)
	for i = 1, #callbacks do
		local ok, err = pcall(callbacks[i])
		if not ok then
			mod:debug("%s callback error: %s", key, tostring(err))
		end
	end
end

local function _ensure_loaded(key, loader, profile, callback)
	if not profile or not profile.character_id then
		callback()
		return
	end

	-- Character changed: drop everything cached for the previous one.
	if _loaded_character ~= profile.character_id then
		_reset_data_state(profile.character_id)
	end

	-- Already loaded for this character: no promise needed.
	if _loaded[key] then
		callback()
		return
	end

	-- Loader already running: queue the callback.
	if _loading[key] then
		local queue = _pending[key] or {}
		_pending[key] = queue
		table_insert(queue, callback)
		return
	end

	_loading[key] = loader(profile)
		:next(function ()
			_loading[key] = nil
			_loaded[key]  = true
			local callbacks = _pending[key] or {}
			_pending[key]   = nil
			_run_callbacks(key, callbacks)
			local ok, err = pcall(callback)
			if not ok then
				mod:debug("%s callback error: %s", key, tostring(err))
			end
		end)
		:catch(function (err)
			-- Not marked loaded: the next press will retry.
			_loading[key] = nil
			local callbacks = _pending[key] or {}
			_pending[key]   = nil
			mod:debug("Failed to load %s: %s", key, tostring(err))
			_run_callbacks(key, callbacks)
			local ok, e = pcall(callback)
			if not ok then
				mod:debug("%s callback error: %s", key, tostring(e))
			end
		end)
end

-- Per-view loaders. Each returns only what its view reads.
local function _load_havoc(profile)
	local havoc_service = Managers.data_service and Managers.data_service.havoc
	if not havoc_service then
		return RESOLVED_PROMISE
	end
	local promises = {
		safe_promise(havoc_service:refresh_havoc_status()),
		safe_promise(havoc_service:refresh_havoc_rank()),
		safe_promise(havoc_service:refresh_ever_received_havoc_order()),
		safe_promise(havoc_service:refresh_havoc_unlock_status()),
		safe_promise(havoc_service:refresh_havoc_cadence_status()),
	}
	return Promise.all(unpack(promises))
end

local function _load_training_grounds(profile)
	local player = Managers.player and Managers.player:local_player(1)
	if not player then
		return RESOLVED_PROMISE
	end
	local account_id   = player:account_id()
	local character_id = profile.character_id
	local promises     = {}

	table_insert(promises, safe_promise(
		Managers.narrative:load_character_narrative(character_id)))

	local mission_board_service = Managers.data_service and Managers.data_service.mission_board
	if mission_board_service then
		table_insert(promises, safe_promise(
			mission_board_service:fetch_player_journey_data(account_id, character_id, false)))
		table_insert(promises, safe_promise(
			mission_board_service:fetch_character_campaign_skip_data(account_id, character_id)))
	end

	return Promise.all(unpack(promises))
end

-- Warm start: preload the views players are most likely to open first. Each
-- goes through _ensure_loaded, so nothing blocks anything else.
local function _preload_all(profile)
	if not profile or not profile.character_id then
		return
	end
	_ensure_loaded("havoc", _load_havoc, profile, function ()
		mod:debug("Havoc data preloaded for character %s", profile.character_id)
	end)
	_ensure_loaded("training_grounds", _load_training_grounds, profile, function ()
		mod:debug("Training grounds data preloaded for character %s", profile.character_id)
	end)
end

-- ################## Hotkey functions #############################

local view_function_map = {
	barber_vendor_background_view	 = "activate_barber_vendor_background_view",
	contracts_background_view		 = "activate_contracts_background_view",
	crafting_view					 = "activate_crafting_view",
	credits_vendor_background_view	 = "activate_credits_vendor_background_view",
	mission_board_view				 = "activate_mission_board_view",
	store_view						 = "activate_store_view",
	social_menu_view				 = "activate_social_view",
	cosmetics_vendor_background_view = "activate_commissary_view",
	penance_overview_view			 = "activate_penance_overview_view",
	havoc_background_view			 = "activate_havoc_view",
	expedition_view					 = "activate_expedition_view",
	inventory_background_view		 = "activate_inventory_view",
}

for view_name, func_name in pairs(view_function_map) do
	mod[func_name] = function (self)
		open_or_close_view(view_name)
	end
end

-- Shared logic for training grounds (Mortis Trials / Meat Grinder).
local function open_training_grounds_with_button(button_name)
	local ui_manager = Managers.ui
	if not ui_manager then
		return
	end

	-- Toggle: close the options and/or background view.
	if ui_manager:view_active("training_grounds_options_view") then
		ui_manager:close_view("training_grounds_options_view")
		if ui_manager:view_active("training_grounds_view") then
			ui_manager:close_view("training_grounds_view")
		end
		return
	end
	if ui_manager:view_active("training_grounds_view") then
		ui_manager:close_view("training_grounds_view")
		return
	end

	local player  = Managers.player and Managers.player:local_player(1)

	local profile = player and player:profile()

	local open_callback = function ()
		open_or_close_view("training_grounds_view", { hub_interaction = true })
		Promise.delay(0.5):next(function ()
			if not ui_manager or not ui_manager:view_active("training_grounds_view") then
				return
			end
			local view_instance = ui_manager:view_instance("training_grounds_view")
			if not view_instance then
				return
			end

			local button_widget = view_instance._widgets_by_name and
				view_instance._widgets_by_name[button_name]
			if button_widget and button_widget.content and button_widget.content.hotspot then
				local hotspot = button_widget.content.hotspot
				if hotspot.pressed_callback then
					hotspot.pressed_callback()
				end
			end
		end)
	end

	if profile and profile.character_id then
		_ensure_loaded("training_grounds", _load_training_grounds, profile, open_callback)
	else
		open_callback()
	end
end

mod.activate_training_grounds_view = function (self)
	open_training_grounds_with_button("option_button_1")
end

mod.activate_meatgrinder_view = function (self)
	open_training_grounds_with_button("option_button_4")
end

-- Sire Melk's Requisitorium / Contracts
local CONTRACTS_OPTION_BUTTON = "option_button_1"

mod.activate_requisitorium_view = function (self)
	open_or_close_view("contracts_background_view")
end

mod.activate_contracts_view = function (self)
	local ui_manager = Managers.ui
	if not ui_manager then
		return
	end

	if mod:get("close_menu_with_hotkey") and ui_manager:view_active("contracts_background_view") then
		ui_manager:close_view("contracts_background_view")
		return
	end

	open_or_close_view("contracts_background_view")

	local delay_setting = mod:get("contracts_open_delay") or 900
	local delay			= delay_setting / 1000

	Promise.delay(delay):next(function ()
		if not ui_manager:view_active("contracts_background_view") then
			return
		end

		local view_instance = ui_manager:view_instance("contracts_background_view")
		if not view_instance then
			return
		end

		local widget = view_instance._widgets_by_name and
			view_instance._widgets_by_name[CONTRACTS_OPTION_BUTTON]
		if not widget then
			mod:debug(
				"Contracts option button '%s' not found in contracts_background_view",
				CONTRACTS_OPTION_BUTTON)
			return
		end

		local hotspot = widget.content and widget.content.hotspot
		if hotspot and hotspot.pressed_callback then
			hotspot.pressed_callback()
		end
	end)
end

-- Havoc Mode - opens havoc_background_view (available everywhere).
mod.activate_havoc_view = function (self)
	local ui_manager = Managers.ui
	if not ui_manager then
		return
	end

	if mod:get("close_menu_with_hotkey") and ui_manager:view_active("havoc_background_view") then
		ui_manager:close_view("havoc_background_view")
		return
	end

	local player  = Managers.player and Managers.player:local_player(1)
	local profile = player and player:profile()

	-- Preload Group Finder data in the background (non-blocking).
	local social_service = Managers.data_service and Managers.data_service.social
	local region_service = Managers.data_service and Managers.data_service.region_latency
	if social_service then
		social_service:get_group_finder_tags():catch(function () return {} end)
	end
	if region_service then
		region_service:fetch_regions_latency():catch(function () return {} end)
	end

	local open_callback = function ()
		open_or_close_view("havoc_background_view", { hub_interaction = true })
	end

	if profile and profile.character_id then
		_ensure_loaded("havoc", _load_havoc, profile, open_callback)
	else
		open_callback()
	end
end

-- Party Finder (Group Finder) - opens the group finder view directly.
-- When the Havoc view is open, delegates to the Havoc-aware path so the
-- parent view is preserved instead of being torn down.
mod.activate_group_finder_view = function (self)
	local ui_manager = Managers.ui
	if not ui_manager then
		return
	end

	if mod:get("close_menu_with_hotkey") and ui_manager:view_active("group_finder_view") then
		ui_manager:close_view("group_finder_view")
		return
	end

	if ui_manager:view_active("havoc_background_view") then
		_open_group_finder_from_havoc()
		return
	end

	local social_service = Managers.data_service and Managers.data_service.social
	local region_service = Managers.data_service and Managers.data_service.region_latency
	if social_service then
		social_service:get_group_finder_tags():catch(function () return {} end)
	end
	if region_service then
		region_service:fetch_regions_latency():catch(function () return {} end)
	end

	open_or_close_view("group_finder_view", { hub_interaction = true })
end

-- ################## Hooks #############################

-- Launch Meat Grinder directly from the main menu.
mod:hook(CLASS.StateMainMenu, "update", function (func, self, main_dt, main_t)
	local launch = _meatgrinder_launch

	if launch and self._continue then
		local profiles_syncing, character_syncing = self:_waiting_for_synchronizations()

		if not profiles_syncing and not character_syncing then
			_meatgrinder_launch = nil
			self._continue = false
			self._onboarding_mission_name = nil

			local mechanism_manager = Managers.mechanism
			local session_manager = Managers.multiplayer_session
			local mission_settings = mechanism_manager and Missions[launch.mission_name]

			if mechanism_manager and session_manager and mission_settings then
				if session_manager:has_session() or session_manager:is_booting_session() then
					session_manager:reset("menu_hotkeys: Meat Grinder from main menu")
				end

				session_manager:boot_singleplayer_session()

				mechanism_manager:change_mechanism(mission_settings.mechanism_name, launch)

				mod:debug("Going to Meat Grinder from main menu with challenge [%s]",
						  tostring(launch.challenge_level))

				local next_state, state_context = mechanism_manager:wanted_transition()
				if next_state then
					return next_state, state_context
				end
			end
		end
	end

	return func(self, main_dt, main_t)
end)

-- Route the training grounds options view's Play button through our own
-- main-menu launch path. Vanilla's _start_training_grounds calls
-- Level.trigger_event on Managers.state.mission:mission_level(), which
-- doesn't exist in the main menu, so without this the Play press would fail
-- before booting anything. In the hub the vanilla flow is kept as-is.
local _hooked_grounds_screens = {}

mod:hook_require("scripts/ui/views/training_grounds_options_view/training_grounds_options_view", function (screen_class)
	if _hooked_grounds_screens[screen_class] then
		return
	end
	_hooked_grounds_screens[screen_class] = true

	mod:hook(CLASS.TrainingGroundsOptionsView, "_start_training_grounds", function (func, self, mechanism_context, danger_level)
		if get_current_state() ~= "main_menu" then
			return func(self, mechanism_context, danger_level)
		end

		-- Only the Meat Grinder (shooting range) is routed through the main-menu
		-- path. Basic / advanced training (Mortis Trials) don't carry a mission_name
		-- in their context, so leave them to vanilla.
		if not mechanism_context or mechanism_context.mission_name ~= "tg_shooting_range" then
			return func(self, mechanism_context, danger_level)
		end

		-- The difficulty stepper is what the player picked in the options view.
		local stepper = self:_element("difficulty_selector")
		local danger_index = stepper and stepper:get_current_selected_difficulty() or 1
		local level = DangerSettings.danger_levels[danger_index] or DangerSettings.danger_levels[1]

		local context = table.clone(mechanism_context)
		context.challenge_level = level.challenge

		-- Close the training grounds views, then hand the launch to the main
		-- menu's own continue flow (event_state_main_menu_continue ->
		-- StateMainMenu.update waits for _continue + profile syncs -> boot).
		local ui_manager = Managers.ui
		if ui_manager then
			if ui_manager:view_active("training_grounds_options_view") then
				ui_manager:close_view("training_grounds_options_view")
			end
			if ui_manager:view_active("training_grounds_view") then
				ui_manager:close_view("training_grounds_view")
			end
		end

		_meatgrinder_launch = context
		Managers.event:trigger("event_state_main_menu_continue")
	end)
end)

-- Menu entry: forget any stale Meat Grinder launch.
mod:hook_safe(CLASS.StateMainMenu, "on_enter", function (self, parent, params, creation_context)
	_meatgrinder_launch = nil
end)

-- Normal Play press must never pick up a stale Meat Grinder launch.
mod:hook_safe(CLASS.MainMenuView, "_on_play_pressed", function (self)
	_meatgrinder_launch = nil
end)

-- Force the "hub" presence when in the main menu or the shooting range.
mod:hook(CLASS.PresenceEntryMyself, "activity_id", function (func, self)
	local activity_id = func(self)
	local state		  = get_current_state()
	if state == "shooting_range" or state == "main_menu" then
		activity_id = "hub"
	end
	return activity_id
end)

-- Minimal patch for HavocPlayView.
local function safe_setup_current_havoc_mission_data(self)
	local current_havoc_order = self._parent.havoc_order
	local widgets_by_name	  = self._widgets_by_name
	local definitions		  = self._definitions
	local rank_badge_definitions = definitions.badge_definitions
	local rank_badge_size		 = rank_badge_definitions.size
	local rank_badge_passes		 = rank_badge_definitions.pass_template_function(self, {
		rank = current_havoc_order.data.rank,
	})
	local rank_badge_widget_definition = UIWidget.create_definition(
		rank_badge_passes, "current_rank", nil, rank_badge_size)
	local widget = UIWidget.init("rank_badge", rank_badge_widget_definition)

	self._widgets_by_name.rank_badge = widget
	self._widgets[1 + #self._widgets] = widget

	local charges_widget = widgets_by_name.current_order_charges_remaining_description
	charges_widget.content.visible = current_havoc_order.data.rank > 1

	local num_charges = current_havoc_order.charges
	for i = 1, 3 do
		local destination_color = charges_widget.style["havoc_charge_" .. i].color
		if i <= num_charges then
			ColorUtilities.color_copy(Color.terminal_text_header(255, true), destination_color)
		else
			ColorUtilities.color_copy({ 255, 74, 21, 21 }, destination_color)
		end
	end

	-- SAFETY: compute stat_id with a fallback when no player unit exists yet.
	local _player	 = self:_player()
	local player_unit = _player and _player.player_unit
	local stat_id
	if player_unit then
		local player_owner = Managers.state.player_unit_spawn:owner(player_unit)
		stat_id = player_owner.remote and player_owner.stat_id or player_owner:local_player_id()
	else
		stat_id = 1 -- Fallback for the main menu.
	end
	self._user_stat_id = stat_id

	local highest_reached = self._parent._havoc_week_data and self._parent._havoc_week_data.all_time or 0
	if highest_reached == 0 then
		highest_reached = Localize("loc_generic_interaction")
	end

	self._reward_end_time = self._parent._havoc_week_end_time

	local mission = current_havoc_order.blueprint.template
	self._mission = mission

	if not self._initialized then
		self._initialized = true
		if self._play_fast_enter_animation then
			self._enter_animation_id = self:_start_animation("on_enter_fast", widgets_by_name, self)
		else
			self._enter_animation_id = self:_start_animation("on_enter", widgets_by_name, self)
		end
	end

	local map			   = mission.id
	local mission_template = MissionTemplates[map]
	local widget_detail	   = widgets_by_name.detail
	widget_detail.visible  = true

	local content			 = widget_detail.content
	local mission_type		 = MissionTypes[mission_template.mission_type or "undefined"]
	content.header_icon		 = mission_type.icon
	content.header_subtitle	 = Localize(Zones[mission_template.zone_id].name)
	content.header_title	 = Localize(mission_template.mission_name)

	local location_image_material_values = widget_detail.style.location_image.material_values
	location_image_material_values.texture_map = mission_template.texture_big
	location_image_material_values.show_static = 0

	local objective_widget					= widgets_by_name.objective
	objective_widget.content.header_icon	= mission_type.icon
	objective_widget.content.header_title	= Localize("loc_misison_board_main_objective_title")
	objective_widget.content.header_subtitle = Localize(mission_type.name)
	objective_widget.content.body_text		= Localize(mission_template.mission_description)

	local havoc_mission_flag_data = self:_extract_havoc_flags_data()
	local circumstances			  = havoc_mission_flag_data.circumstances
	if circumstances then
		local mission_circumstances_presentation_data = {}
		for key, _ in pairs(circumstances) do
			local circumstance_presentation_data = CircumstanceTemplates[key]
			table_insert(mission_circumstances_presentation_data, circumstance_presentation_data.ui)
		end
		self:_setup_mission_detail_grid(mission_circumstances_presentation_data)
	end

	local participants = current_havoc_order.participants
	self:_update_mission_participants(participants)
	self.can_start_mission = true
end

mod:hook(CLASS.HavocPlayView, "_setup_current_havoc_mission_data", function (func, self, ...)
	-- Vanilla works when a player unit exists (the hub). Outside the hub
	-- (main menu, hub before spawn) it crashes on stat_id lookup; there our
	-- patched version supplies a fallback stat_id and nil-guards the week
	-- data. Use each in the context it was written for.
	local player      = self:_player()
	local player_unit = player and player.player_unit

	if player_unit then
		return func(self, ...)
	end

	local ok, err = pcall(safe_setup_current_havoc_mission_data, self)
	if not ok then
		mod:error("safe_setup_current_havoc_mission_data failed: %s", tostring(err))
	end
end)

-- Quit game immediately.
mod.quit_game = function (self)
	if not is_game_ready_for_hotkeys() then
		return
	end
	Application.quit()
end

-- ################## Lifecycle callbacks #############################
local _profile_changed_event_handle = nil

mod.on_all_mods_loaded = function ()
	-- Re-resolve the SoloPlay mod reference now that every mod has been loaded.
	_soloplay_mod	   = get_mod("SoloPlay")
	_soloplay_resolved = true

	_profile_changed_event_handle = Managers.event:register(
		"event_main_menu_selected_profile_changed",
		function (profile)
			if not profile or not profile.character_id then
				return
			end
			_preload_all(profile)
		end
	)
end

mod.on_unload = function ()
	if _profile_changed_event_handle then
		Managers.event:unregister(_profile_changed_event_handle)
		_profile_changed_event_handle = nil
	end
	_meatgrinder_launch = nil
	_reset_data_state(nil)
end

mod.on_settings_reset = function ()
	_reset_data_state(nil)
end
