// BF_Input/Mod.odin
//
// Input module. Provides an Unreal Enhanced Input-style action + mapping
// system. Gameplay code reads named Input_Action values; the mapping
// system resolves raw SDL events through composable modifiers and
// triggers into final action values.
//
// Raw input comes from an Input_Backend service. The default backend
// is BF_SDL3_GPU which polls SDL3 events. Alternative backends (Win32
// raw input, Steam Input, OpenXR) implement the same service.
//
// The module exposes:
//   BF_Input.Player          service   - Local_Player_Input array
//   BF_Input.Action_State    service   - current Input_Action_State table
//   BF_Input.Mapping_Save    service   - JSON save/load of mappings
//
// DAG systems registered:
//   BF_Input.PollEvents      .PreTick  - drains backend events into queue
//   BF_Input.ResolveActions  .PreTick  - walks active contexts, writes state
//
// Mapping contexts are owned by the Local_Player_Input, not by the
// module - the module just owns the registry of contexts and the
// action-state table that all players share.

package BF_Input

import "core:log"
import "base:runtime"
import "../../Core"

// === MODULE_IDENTITY (parsed by rbs) ===
IDENTITY :: Core.Lib_Descriptor {
	api_version      = Core.LIB_API_VERSION,
	name             = "BF_Input",
	version          = Core.Version{0, 0, 1},
	author           = "armscream",
	description      = "Action + mapping input system (Unreal Enhanced Input style). Renderer-agnostic; consumes any registered Input_Backend.",
	component_kind   = .Module,
	type             = .Input,
	flags            = {.Runtime},
	capabilities     = {.Input},
	dependencies     = {
		{
			name = "BF_DAG",
			min_version = Core.Version{0, 0, 1},
			max_version = Core.Version{9, 9, 9},
			has_max_version = true,
			has_min_version = true,
			optional = false,
		},
	},
	dependency_count = 1,
}
// === END MODULE_IDENTITY ===

MODULE_API := Core.LIB_API {
	descriptor = IDENTITY,
	load       = module_load,
	register   = module_register,
	activate   = module_activate,
	deactivate = module_deactivate,
	unload     = module_unload,
}

when #config(BUILDING_BF_INPUT_DLL, false) {
	@(export)
	bifrost_lib_get_api :: proc() -> ^Core.LIB_API {
		return &MODULE_API
	}
}

@(private)
Input_Quit_State :: struct {
	// close_window: a .Quit raw event arrived from the backend (the
	// user pressed the window close button, OS sent terminate, ...).
	close_window: bool,
	// engine_shutdown: gameplay code asked for a graceful shutdown via
	// input_request_engine_shutdown (e.g. main-menu "Quit" button).
	engine_shutdown: bool,
}

@(private)
MODULE_STATE :: struct {
	allocator:    runtime.Allocator,
	backend:      ^Input_Backend,
	runtime:      Input_Runtime,
	lib_ctx:      ^Core.Lib_Context,
	service_reg:  ^Core.Service_Registry,
	initialized:  bool,
	quit:         Input_Quit_State,
}

@(private)
MODULE_STATE_VALUE := MODULE_STATE{}

// ===========================================================================
//* Lifecycle
// ===========================================================================

module_load :: proc(ctx: ^Core.Lib_Context) -> bool {
	_ = ctx
	// Each DLL has its own copy of `context.logger` (Odin duplicates
	// package globals per DLL). Create one so the rest of BF_Input's
	// log calls write to the engine's stdout console alongside every
	// other module.
	context.logger = log.create_console_logger()
	log.info("[BF_Input] loaded")
	return true
}

module_register :: proc(ctx: ^Core.Lib_Context) -> bool {
	MODULE_STATE_VALUE.allocator = context.allocator
	MODULE_STATE_VALUE.lib_ctx   = ctx

	if reg := core_service_registry(ctx); reg != nil {
		MODULE_STATE_VALUE.service_reg = reg

		// Look up the input backend. The default backend is provided
		// by BF_SDL3_GPU; if it isn't loaded yet, BF_Input still
		// initialises but the per-frame systems are no-ops.
		handle, found := Core.service_find(reg, INPUT_BACKEND_SERVICE_NAME)
		if found {
			raw := Core.service_get(reg, handle)
			MODULE_STATE_VALUE.backend = cast(^Input_Backend)raw
		}
	}

	input_runtime_init(&MODULE_STATE_VALUE.runtime, MODULE_STATE_VALUE.allocator)

	// Register the three services gameplay code consumes:
	//   BF_Input.Player         - Local_Player_Input array
	//   BF_Input.Action_State   - shared input-action table
	//   BF_Input.Mapping_Save   - JSON save/load
	register_input_services(ctx, &MODULE_STATE_VALUE)

	// Register the engine-quit provider. The run loop polls this once
	// per frame and exits when it returns true.
	Core.engine_register_quit_provider("BF_Input.Quit", input_quit_poll)

	log.infof("[BF_Input] registered (backend=%v)", MODULE_STATE_VALUE.backend != nil)
	return true
}

module_activate :: proc(ctx: ^Core.Lib_Context) -> bool {
	_ = ctx
	MODULE_STATE_VALUE.initialized = true
	log.info("[BF_Input] activated")
	return true
}

module_deactivate :: proc(ctx: ^Core.Lib_Context) {
	_ = ctx
	MODULE_STATE_VALUE.initialized = false
}

module_unload :: proc(ctx: ^Core.Lib_Context) {
	_ = ctx
	input_runtime_destroy(&MODULE_STATE_VALUE.runtime)
	MODULE_STATE_VALUE.backend = nil
	log.info("[BF_Input] unloaded")
}

// ===========================================================================
//* Public accessors (used by gameplay code via the SDK).
// ===========================================================================

// input_request_engine_shutdown asks the engine to exit on the next
// frame boundary. Gameplay code calls this from an "Exit" menu, a quit
// hotkey mapping, or any flow that wants a graceful shutdown.
input_request_engine_shutdown :: proc() {
	if !MODULE_STATE_VALUE.initialized do return
	MODULE_STATE_VALUE.quit.engine_shutdown = true
}

// input_quit_poll is registered with Core.engine_register_quit_provider.
// Returns true if either a window-close was received from the backend
// or input_request_engine_shutdown was called. The flags are latched -
// the engine exits the run loop the first frame they fire.
@(private)
input_quit_poll :: proc() -> bool {
	if !MODULE_STATE_VALUE.initialized do return false
	return MODULE_STATE_VALUE.quit.close_window || MODULE_STATE_VALUE.quit.engine_shutdown
}

input_get_action_state :: proc(player_index: int, action_name: string) -> ^Input_Action_State {
	if !MODULE_STATE_VALUE.initialized do return nil
	return input_runtime_get_action(&MODULE_STATE_VALUE.runtime, player_index, action_name)
}

input_get_player :: proc(player_index: int) -> ^Local_Player_Input {
	if !MODULE_STATE_VALUE.initialized do return nil
	return input_runtime_get_player(&MODULE_STATE_VALUE.runtime, player_index)
}

input_push_context :: proc(player_index: int, ctx: ^Input_Mapping_Context) {
	if !MODULE_STATE_VALUE.initialized do return
	input_runtime_push_context(&MODULE_STATE_VALUE.runtime, player_index, ctx)
}

input_pop_context :: proc(player_index: int, ctx: ^Input_Mapping_Context) {
	if !MODULE_STATE_VALUE.initialized do return
	input_runtime_pop_context(&MODULE_STATE_VALUE.runtime, player_index, ctx)
}

// ===========================================================================
//* System registration
// ===========================================================================

@(private)
register_systems :: proc() {
	Core.engine_register_system(
		"BF_Input.PollEvents",
		poll_events_step,
		Core.System_Info{stage = .PreUpdate},
	)
	Core.engine_register_system(
		"BF_Input.ResolveActions",
		resolve_actions_step,
		Core.System_Info{stage = .PreUpdate},
	)
}

// poll_events_step drains the input backend into the event queue.
@(private)
poll_events_step :: proc(raw_ctx: rawptr) {
	_ = raw_ctx
	if !MODULE_STATE_VALUE.initialized do return
	if MODULE_STATE_VALUE.backend == nil do return

	ev: Raw_Input_Event
	for MODULE_STATE_VALUE.backend.poll_event(MODULE_STATE_VALUE.backend, &ev) {
		// A window-close request from the OS is the .Quit event kind.
		// Latch it on the module so engine_poll_quit reports it next
		// frame. The raw event is still forwarded to the runtime so
		// any consumer mapping Quit (e.g. an Exit action) can react.
		if ev.kind == .Quit {
			MODULE_STATE_VALUE.quit.close_window = true
		}
		input_runtime_push_event(&MODULE_STATE_VALUE.runtime, ev)
	}
}

// resolve_actions_step walks the active contexts for every player and
// writes the final Input_Action_State values.
@(private)
resolve_actions_step :: proc(raw_ctx: rawptr) {
	_ = raw_ctx
	if !MODULE_STATE_VALUE.initialized do return
	input_runtime_resolve(&MODULE_STATE_VALUE.runtime)
}

//* Service registration
@(private)
register_input_services :: proc(ctx: ^Core.Lib_Context, st: ^MODULE_STATE) {
	api_raw := Core.lib_context_query(
		ctx,
		Core.CORE_LIB_INTERFACE_COMPONENT_REGISTRATION,
		Core.COMPONENT_REGISTRATION_API_VERSION,
	)
	if api_raw == nil {
		log.warn("[BF_Input] component_registration interface unavailable; services not registered")
		return
	}
	api := cast(^Core.Component_Registration_API)api_raw

	sreg_player := Core.Service_Registration {
		name     = INPUT_PLAYER_SERVICE_NAME,
		instance = cast(rawptr)&st.runtime.players,
		destroy  = nil, // owned by runtime
	}
	api.add_service(ctx, sreg_player)

	sreg_state := Core.Service_Registration {
		name     = INPUT_ACTION_STATE_SERVICE_NAME,
		instance = cast(rawptr)&st.runtime.action_state,
		destroy  = nil,
	}
	api.add_service(ctx, sreg_state)

	log.info("[BF_Input] services registered")
}

//* Internal helpers
@(private = "file")
core_service_registry :: proc(ctx: ^Core.Lib_Context) -> ^Core.Service_Registry {
	if ctx == nil do return nil
	raw := Core.lib_context_query(
		ctx,
		Core.CORE_LIB_INTERFACE_SERVICE_REGISTRY,
		Core.SERVICE_REGISTRY_API_VERSION,
	)
	if raw == nil do return nil
	return cast(^Core.Service_Registry)raw
}
