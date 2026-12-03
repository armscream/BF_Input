// BF_Input/Mod.odin
//
// Action + mapping input module (Unreal Enhanced Input style). Consumes any
// registered Input_Backend and exposes BF_Input.Player / BF_Input.Action_State /
// BF_Input.Mapping_Save services plus the BF_Input.Update system.
//
// Poll and resolve are one system on purpose: the DAG only serialises
// same-stage systems on a declared resource conflict, and the event queue /
// action-state table are module-private.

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
	description      = "Action + mapping input system (Unreal Enhanced Input style). Consumes any registered Input_Backend.",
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
	close_window:    bool, // .Quit event from the backend
	engine_shutdown: bool, // input_request_engine_shutdown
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

module_load :: proc(ctx: ^Core.Lib_Context) -> bool {
	_ = ctx
	// Each DLL has its own copy of `context.logger` (Odin duplicates package
	// globals per DLL). Create one so BF_Input logs to the engine console.
	context.logger = log.create_console_logger()
	log.info("[BF_Input] loaded")
	return true
}

module_register :: proc(ctx: ^Core.Lib_Context) -> bool {
	MODULE_STATE_VALUE.allocator = context.allocator
	MODULE_STATE_VALUE.lib_ctx   = ctx

	if reg := core_service_registry(ctx); reg != nil {
		MODULE_STATE_VALUE.service_reg = reg

		// Backend may not be loaded yet; the per-frame systems become no-ops
		// until it is.
		handle, found := Core.service_find(reg, INPUT_BACKEND_SERVICE_NAME)
		if found {
			raw := Core.service_get(reg, handle)
			MODULE_STATE_VALUE.backend = cast(^Input_Backend)raw
		}
	}

	input_runtime_init(&MODULE_STATE_VALUE.runtime, MODULE_STATE_VALUE.allocator)
	register_input_services(ctx, &MODULE_STATE_VALUE)

	if !register_systems(ctx) {
		log.warn("[BF_Input] DAG system registration skipped")
	}

	// The run loop polls this once per frame and exits when it returns true.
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

// input_request_engine_shutdown asks the engine to exit on the next frame
// boundary (e.g. a main-menu "Quit" button).
input_request_engine_shutdown :: proc() {
	if !MODULE_STATE_VALUE.initialized do return
	MODULE_STATE_VALUE.quit.engine_shutdown = true
}

// input_quit_poll reports either a backend window-close or a requested
// graceful shutdown. Both flags are latched for the process lifetime.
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

@(private)
register_systems :: proc(ctx: ^Core.Lib_Context) -> bool {
	api := component_registration_api(ctx)
	if api == nil {
		log.error("[BF_Input] component_registration interface unavailable")
		return false
	}
	registration := Core.System_Registration {
		name    = "BF_Input.Update",
		execute = input_update_step,
		info    = Core.System_Info{stage = .PreUpdate},
	}
	if !api.add_system(ctx, registration) {
		log.errorf("[BF_Input] failed to register %s", registration.name)
		return false
	}
	return true
}

// Drains the backend then resolves every action. The two halves must stay
// ordered: resolve consumes the queue that poll fills.
@(private)
input_update_step :: proc(raw_ctx: rawptr) {
	input_game_begin_frame()
	poll_events_step(raw_ctx)
	if MODULE_STATE_VALUE.initialized {
		dt: f32 = 1.0 / 60.0
		if raw_ctx != nil {
			if ctx := cast(^Core.Scheduler_System_Context)raw_ctx;
			   ctx.frame != nil && ctx.frame.dt > 0 {
				dt = ctx.frame.dt
			}
		}
		input_runtime_resolve(&MODULE_STATE_VALUE.runtime, dt)
	}
}

@(private)
poll_events_step :: proc(raw_ctx: rawptr) {
	_ = raw_ctx
	if !MODULE_STATE_VALUE.initialized || MODULE_STATE_VALUE.backend == nil do return

	backend := MODULE_STATE_VALUE.backend
	ev: Raw_Input_Event
	for backend.poll_event(backend, &ev) {
		// A window-close request arrives as .Quit: latch it but still forward
		// the event so a mapping can react to it.
		if ev.kind == .Quit {
			MODULE_STATE_VALUE.quit.close_window = true
		}
		// Mouse events bypass the UI pointer-capture flag so an RMB look starts
		// even when the press lands on a UI widget that consumes pointer input.
		#partial switch ev.kind {
		case .Mouse_Button_Down:
			input_game_note_mouse_button(ev.binding.id, true)
		case .Mouse_Button_Up:
			input_game_note_mouse_button(ev.binding.id, false)
		case .Mouse_Motion:
			input_game_note_mouse_motion(ev.value.vec2_value.x, ev.value.vec2_value.y)
		case .Window_Focus_Lost:
			input_game_reset_mouse()
			_ = input_game_set_mouse_capture(false)
		}
		input_runtime_push_event(&MODULE_STATE_VALUE.runtime, ev)
	}
}

@(private)
register_input_services :: proc(ctx: ^Core.Lib_Context, st: ^MODULE_STATE) {
	api := component_registration_api(ctx)
	if api == nil {
		log.warn("[BF_Input] component_registration interface unavailable; services not registered")
		return
	}

	api.add_service(ctx, Core.Service_Registration{
		name     = INPUT_PLAYER_SERVICE_NAME,
		instance = cast(rawptr)&st.runtime.players,
	})
	api.add_service(ctx, Core.Service_Registration{
		name     = INPUT_ACTION_STATE_SERVICE_NAME,
		// Dense per-player action state now lives on each player; the service
		// exposes the player array so consumers can reach `states` directly.
		instance = cast(rawptr)&st.runtime.players,
	})
	game_service := new_input_game_service()
	api.add_service(ctx, Core.Service_Registration{
		name     = Core.INPUT_SERVICE_NAME,
		instance = cast(rawptr)game_service,
		destroy  = destroy_input_game_service,
	})

	log.info("[BF_Input] services registered")
}

@(private = "file")
core_interface :: proc(ctx: ^Core.Lib_Context, interface_id: cstring, version: u32) -> rawptr {
	if ctx == nil do return nil
	return Core.lib_context_query(ctx, interface_id, version)
}

@(private = "file")
component_registration_api :: proc(ctx: ^Core.Lib_Context) -> ^Core.Component_Registration_API {
	return cast(^Core.Component_Registration_API)core_interface(
		ctx,
		Core.CORE_LIB_INTERFACE_COMPONENT_REGISTRATION,
		Core.COMPONENT_REGISTRATION_API_VERSION,
	)
}

@(private = "file")
core_service_registry :: proc(ctx: ^Core.Lib_Context) -> ^Core.Service_Registry {
	return cast(^Core.Service_Registry)core_interface(
		ctx,
		Core.CORE_LIB_INTERFACE_SERVICE_REGISTRY,
		Core.SERVICE_REGISTRY_API_VERSION,
	)
}
