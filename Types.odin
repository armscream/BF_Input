// BF_Input/Types.odin
//
// Public types for the action + mapping system. An Input_Action is a named,
// typed value; mappings resolve raw inputs to actions through modifiers and
// triggers; a Local_Player_Input owns the active context stack and the
// action-state table gameplay reads each frame. Actions are authored in code by
// name, so save/load persists contexts and mappings only.

package BF_Input

import "core:container/queue"
import "base:runtime"
import mth "../../Core/BF_Math"

INPUT_BACKEND_SERVICE_NAME      :: "BF_Input.Backend"
INPUT_PLAYER_SERVICE_NAME       :: "BF_Input.Player"
INPUT_ACTION_STATE_SERVICE_NAME :: "BF_Input.Action_State"
INPUT_MAPPING_SAVE_SERVICE_NAME :: "BF_Input.Mapping_Save"

Input_Value_Type :: enum u8 {
	Bool,
	Float,
	Vec2,
	Vec3,
}

Input_Action_Value :: struct {
	using _: struct {
		bool_value:  bool,
		float_value: f32,
		vec2_value:  mth.Vec2,
		vec3_value:  mth.Vec3,
	},
}

Input_Action :: struct {
	name:          string,
	value_type:    Input_Value_Type,
	default_value: Input_Action_Value,
}

Raw_Input_Source :: enum u8 {
	Keyboard_Key,
	Mouse_Button,
	Mouse_Axis,
	Mouse_Delta,
	Gamepad_Button,
	Gamepad_Axis,
	Gamepad_Trigger,
	Touch_Finger,
	Custom,
}

Raw_Input_Binding :: struct {
	source: Raw_Input_Source,
	// Source-specific id: SDL_Scancode for Keyboard_Key, 0..4 for
	// Mouse_Button, 0..1 for Mouse_Axis, SDL_GamepadAxis for Gamepad_Axis.
	id: u32,
	// Negates the raw value (e.g. gamepad stick Y where "up" is -1).
	invert: bool,
}

Input_Modifier_Kind :: enum u8 {
	Negate,
	DeadZone,
	Scalar,
	Swizzle_Vec2,
	Clamp,
	Custom,
}

Input_Modifier :: struct {
	kind:   Input_Modifier_Kind,
	float0: f32,
	float1: f32,
	float2: f32,
	uint0:  u32,
	custom: proc(raw: Input_Action_Value, ctx: rawptr) -> Input_Action_Value,
}

mod_negate :: proc() -> Input_Modifier { return Input_Modifier{kind = .Negate} }
mod_dead_zone :: proc(min, max: f32) -> Input_Modifier {
	return Input_Modifier{kind = .DeadZone, float0 = min, float1 = max}
}
mod_scalar :: proc(s: f32) -> Input_Modifier { return Input_Modifier{kind = .Scalar, float0 = s} }
mod_swizzle_vec2 :: proc(x_axis, y_axis: u32) -> Input_Modifier {
	return Input_Modifier{kind = .Swizzle_Vec2, uint0 = x_axis | (y_axis << 16)}
}
mod_clamp :: proc(lo, hi: f32) -> Input_Modifier {
	return Input_Modifier{kind = .Clamp, float0 = lo, float1 = hi}
}

Input_Trigger_Kind :: enum u8 {
	Down,     // edge: once on key-down / button-press
	Up,       // edge: once on key-up
	Hold,     // fires after held for `threshold` seconds
	Tap,      // fires if released within `threshold` seconds
	Pulse,    // fires repeatedly while held every `interval` seconds
	Pressed,  // level: true while held (Down latched)
	Released, // level: true on the frame the key went up
	Custom,
}

Input_Trigger :: struct {
	kind:      Input_Trigger_Kind,
	threshold: f32, // Hold / Tap window in seconds
	interval:  f32, // Pulse interval in seconds
	custom:    proc(state: ^Input_Trigger_State, dt: f32) -> Input_Trigger_Result,
}

// Per-binding state tracked across frames.
Input_Trigger_State :: struct {
	held_for:         f32, // seconds this binding has been held
	time_since_pulse: f32,
	was_held_last:    bool,
}

Input_Trigger_Result :: enum u8 {
	None,      // not triggered this frame
	Triggered, // fired once this frame (edge)
	Ongoing,   // level: still active
	Completed, // tap/hold satisfied
}

Input_Action_Mapping :: struct {
	action:        ^Input_Action,
	binding:       Raw_Input_Binding,
	modifiers:     [dynamic]Input_Modifier,
	triggers:      [dynamic]Input_Trigger,
	trigger_state: Input_Trigger_State,
}

Input_Mapping_Context :: struct {
	name:     string,
	priority: i32,
	mappings: [dynamic]Input_Action_Mapping,
}

// Global context pool; gameplay references contexts by name at runtime.
Context_Registry :: struct {
	by_name: map[string]^Input_Mapping_Context,
	all:     [dynamic]^Input_Mapping_Context,
}

Raw_Input_Event_Kind :: enum u8 {
	Key_Down,
	Key_Up,
	Mouse_Motion,
	Mouse_Button_Down,
	Mouse_Button_Up,
	Mouse_Wheel,
	Gamepad_Button_Down,
	Gamepad_Button_Up,
	Gamepad_Axis_Motion,
	Gamepad_Connected,
	Gamepad_Disconnected,
	Window_Focus_Gained,
	Window_Focus_Lost,
	Quit,
}

Raw_Input_Event :: struct {
	kind:      Raw_Input_Event_Kind,
	binding:   Raw_Input_Binding,
	value:     Input_Action_Value,
	timestamp: f64,
}

Input_Action_State :: struct {
	action:               ^Input_Action,
	current:              Input_Action_Value,
	previous:             Input_Action_Value,
	triggered:            bool, // set the frame a Down/Up/Pulse fires
	held_for:             f32,
	time_since_triggered: f32,
}

// The applied priority is stored so popping doesn't have to search.
Active_Context_Entry :: struct {
	ctx:              ^Input_Mapping_Context,
	applied_priority: i32,
}

Local_Player_Input :: struct {
	player_index:    int,
	active_contexts: [dynamic]Active_Context_Entry,
	// Per-frame event buffer, drained by the resolver.
	pending_events:  queue.Queue(Raw_Input_Event),
	// Last raw value per binding, kept so triggers can detect edges.
	raw_held:        map[Raw_Input_Binding]Input_Action_Value,
}

Input_Runtime :: struct {
	allocator:      runtime.Allocator,
	actions:        [dynamic]^Input_Action,
	action_by_name: map[string]^Input_Action,
	contexts:       Context_Registry,
	players:        [dynamic]Local_Player_Input,
	action_state:   map[int]map[string]Input_Action_State,
	// Backend writes events here; the resolver fans them onto player queues.
	backend_drain:  queue.Queue(Raw_Input_Event),
	frame_idx:      u64,
}
