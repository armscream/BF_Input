// Minimal gameplay-facing input service: gameplay binds physical keys to
// boolean actions; the app combines them into axes.

package BF_Input

import "core:strings"
import Core "../../Core"

GAME_SERVICE_STATE: struct {
	player_index: int,
	mapping_context: ^Input_Mapping_Context,
	ready:        bool,
	// Raw mouse state for editor/camera controls, accumulated here so the
	// camera reads one value per frame and UI consumption cannot swallow the
	// RMB look.
	mouse_buttons: [5]bool,
	mouse_dx:      f32,
	mouse_dy:      f32,
}

input_game_ensure :: proc() -> bool {
	if GAME_SERVICE_STATE.ready do return true
	if !MODULE_STATE_VALUE.initialized do return false
	rt := &MODULE_STATE_VALUE.runtime
	if len(rt.players) == 0 {
		input_add_player(rt)
	}
	ctx := new(Input_Mapping_Context)
	ctx.name = strings.clone("Game.Camera")
	input_register_context(rt, ctx)
	input_push_context(0, ctx)
	GAME_SERVICE_STATE.player_index = 0
	GAME_SERVICE_STATE.mapping_context = ctx
	GAME_SERVICE_STATE.ready = true
	return true
}

input_game_bind_key :: proc(name: cstring, scancode: u32) -> bool {
	if !input_game_ensure() do return false
	action_name := strings.clone(string(name))
	if _, exists := MODULE_STATE_VALUE.runtime.action_by_name[action_name]; exists {
		return false
	}
	action := new(Input_Action)
	action.name = action_name
	action.value_type = .Bool
	action.default_value.bool_value = false
	input_register_action(&MODULE_STATE_VALUE.runtime, action)

	mapping := Input_Action_Mapping {
		action  = action,
		binding = raw_key(scancode),
	}
	mapping.modifiers = make([dynamic]Input_Modifier, 0, 1)
	mapping.triggers = make([dynamic]Input_Trigger, 0, 1)
	append(&mapping.triggers, Input_Trigger{kind = .Pressed})
	append(&GAME_SERVICE_STATE.mapping_context.mappings, mapping)
	return true
}

// input_game_rebind_key creates the action if needed and repoints its single key
// mapping. Unlike bind_key it succeeds for an action that already exists, so the
// editor can change a held camera binding without recreating the action.
input_game_rebind_key :: proc(name: cstring, scancode: u32) -> bool {
	if !input_game_ensure() do return false
	action, exists := MODULE_STATE_VALUE.runtime.action_by_name[string(name)]
	if !exists {
		return input_game_bind_key(name, scancode)
	}
	ctx := GAME_SERVICE_STATE.mapping_context
	if ctx == nil do return false
	for &mapping in ctx.mappings {
		if mapping.action == action {
			mapping.binding = raw_key(scancode)
			return true
		}
	}
	mapping := Input_Action_Mapping {
		action  = action,
		binding = raw_key(scancode),
	}
	mapping.modifiers = make([dynamic]Input_Modifier, 0, 1)
	mapping.triggers = make([dynamic]Input_Trigger, 0, 1)
	append(&mapping.triggers, Input_Trigger{kind = .Pressed})
	append(&ctx.mappings, mapping)
	return true
}

input_game_action_bool :: proc(name: cstring) -> bool {
	if !GAME_SERVICE_STATE.ready do return false
	state := input_get_action_state(GAME_SERVICE_STATE.player_index, string(name))
	if state == nil do return false
	return state.current.bool_value
}

// Called by BF_Input.Update before the backend drain, so the delta the app
// reads belongs to the previous frame's events.
input_game_begin_frame :: proc() {
	GAME_SERVICE_STATE.mouse_dx = 0
	GAME_SERVICE_STATE.mouse_dy = 0
}

input_game_note_mouse_button :: proc(button: u32, down: bool) {
	if button >= u32(len(GAME_SERVICE_STATE.mouse_buttons)) do return
	GAME_SERVICE_STATE.mouse_buttons[button] = down
}

input_game_note_mouse_motion :: proc(dx, dy: f32) {
	GAME_SERVICE_STATE.mouse_dx += dx
	GAME_SERVICE_STATE.mouse_dy += dy
}

input_game_reset_mouse :: proc() {
	GAME_SERVICE_STATE.mouse_buttons = {}
	input_game_begin_frame()
}

input_game_mouse_button_down :: proc(button: u32) -> bool {
	if button >= u32(len(GAME_SERVICE_STATE.mouse_buttons)) do return false
	return GAME_SERVICE_STATE.mouse_buttons[button]
}

input_game_mouse_delta :: proc() -> (x, y: f32) {
	return GAME_SERVICE_STATE.mouse_dx, GAME_SERVICE_STATE.mouse_dy
}

input_game_set_mouse_capture :: proc(enabled: bool) -> bool {
	backend := MODULE_STATE_VALUE.backend
	if backend == nil || backend.set_relative_mouse == nil do return false
	return backend.set_relative_mouse(backend, enabled)
}

input_game_mouse_captured :: proc() -> bool {
	backend := MODULE_STATE_VALUE.backend
	if backend == nil || backend.relative_mouse == nil do return false
	return backend.relative_mouse(backend)
}

new_input_game_service :: proc() -> ^Core.Input_Service_ABI {
	svc := new(Core.Input_Service_ABI)
	svc.bind_key = input_game_bind_key
	svc.action_bool = input_game_action_bool
	svc.mouse_button_down = input_game_mouse_button_down
	svc.mouse_delta = input_game_mouse_delta
	svc.set_mouse_capture = input_game_set_mouse_capture
	svc.mouse_captured = input_game_mouse_captured
	svc.rebind_key = input_game_rebind_key
	svc.instance = cast(rawptr)svc
	return svc
}

destroy_input_game_service :: proc(instance: rawptr) {
	if instance == nil do return
	free(cast(^Core.Input_Service_ABI)instance)
}
