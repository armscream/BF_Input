// BF_Input/Types.odin
//
// Public types for the BF_Input action + mapping system.
//
// An Input_Action is a named, typed value (Bool / Float / Vec2 / Vec3).
// An Input_Mapping_Context is a priority-ordered list of bindings that
// map raw inputs (keys, mouse axes, gamepad buttons/axes) to actions
// through composable Modifiers and Triggers. A Local_Player_Input owns
// a stack of active contexts and the resolved Input_Action_State table
// gameplay reads each frame.
//
// Save/load format: a JSON document in the platform user-preferences
// directory. The schema is intentionally small - just contexts and
// their mappings, action names are not persisted because actions are
// authored in code by name.

package BF_Input

import "core:container/queue"
import "base:runtime"
import mth "../../Core/BF_Math"

// Service names
INPUT_BACKEND_SERVICE_NAME      :: "BF_Input.Backend"
INPUT_PLAYER_SERVICE_NAME       :: "BF_Input.Player"
INPUT_ACTION_STATE_SERVICE_NAME :: "BF_Input.Action_State"
INPUT_MAPPING_SAVE_SERVICE_NAME :: "BF_Input.Mapping_Save"

//* Action value type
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

// Action
Input_Action :: struct {
	name:          string,
	value_type:    Input_Value_Type,
	default_value: Input_Action_Value,
}

// ===========================================================================
// Raw input bindings. Backend-specific raw keys are mapped through
// Raw_Input_Binding which BF_Input normalises.
// ===========================================================================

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
	// Source-specific identifier. For Keyboard_Key this is SDL_Scancode;
	// for Mouse_Button this is 0..4; for Mouse_Axis this is 0..1; for
	// Gamepad_Axis this is SDL_GamepadAxis value; etc.
	id: u32,
	// Inverts the raw value when set. Useful for axes where "up" should
	// produce -1 (e.g. gamepad stick Y).
	invert: bool,
}

// ===========================================================================
//* Modifiers
// ===========================================================================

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

// Common modifier constructors.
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

// ===========================================================================
//* Triggers
// ===========================================================================

Input_Trigger_Kind :: enum u8 {
	Down,                // edge: fires once on key-down / button-press
	Up,                  // edge: fires once on key-up
	Hold,                // fires after held for threshold seconds
	Tap,                 // fires on press+release within max seconds
	Pulse,               // fires repeatedly while held at interval
	Pressed,             // level: true while held (alias for Down + latched)
	Released,            // level: true on the frame the key went up
	Custom,
}

Input_Trigger :: struct {
	kind:        Input_Trigger_Kind,
	threshold:   f32, // Hold / Tap thresholds in seconds
	interval:    f32, // Pulse interval in seconds
	custom:      proc(state: ^Input_Trigger_State, dt: f32) -> Input_Trigger_Result,
}

// Per-binding trigger evaluation state. Tracked across frames.
Input_Trigger_State :: struct {
	held_for:        f32,   // seconds since this binding went down
	time_since_pulse: f32,   // seconds since last pulse fired
	was_held_last:   bool,
}

Input_Trigger_Result :: enum u8 {
	None,           // not triggered this frame
	Triggered,      // fired once this frame (edge)
	Ongoing,        // level: still active
	Completed,      // tap/hold satisfied
}

// ===========================================================================
//* Mappings + contexts
// ===========================================================================

Input_Action_Mapping :: struct {
	action:    ^Input_Action,
	binding:   Raw_Input_Binding,
	modifiers: [dynamic]Input_Modifier,
	triggers:  [dynamic]Input_Trigger,
	trigger_state: Input_Trigger_State,
}

Input_Mapping_Context :: struct {
	name:     string,
	priority: i32,
	mappings: [dynamic]Input_Action_Mapping,
}

// Context pool. The module owns the global pool; gameplay code
// references contexts by name through the runtime API.
Context_Registry :: struct {
	by_name: map[string]^Input_Mapping_Context,
	all:     [dynamic]^Input_Mapping_Context,
}

// ===========================================================================
//* Raw event queue
// ===========================================================================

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

// ===========================================================================
//* Local player state
// ===========================================================================

Input_Action_State :: struct {
	action:       ^Input_Action,
	current:      Input_Action_Value,
	previous:     Input_Action_Value,
	triggered:    bool,    // set the frame a Down/Up/Pulse fires
	held_for:     f32,
	time_since_triggered: f32,
}

// Stack entry: context + the priority it was registered with so popping
// doesn't have to search.
Active_Context_Entry :: struct {
	ctx: ^Input_Mapping_Context,
	applied_priority: i32,
}

Local_Player_Input :: struct {
	player_index:     int,
	active_contexts:  [dynamic]Active_Context_Entry,
	// Per-frame event buffer. Events arrive in poll order; the resolver
	// drains this in resolve_actions_step.
	pending_events:   queue.Queue(Raw_Input_Event),
	// Snapshot of per-binding held/raw state so triggers can see edges.
	raw_held:         map[Raw_Input_Binding]Input_Action_Value,
}

// ===========================================================================
//* Module runtime
// ===========================================================================

Input_Runtime :: struct {
	allocator:           runtime.Allocator,
	actions:             [dynamic]^Input_Action,
	action_by_name:      map[string]^Input_Action,
	contexts:            Context_Registry,
	players:             [dynamic]Local_Player_Input,
	action_state:        map[int]map[string]Input_Action_State,
	// Backend event drain queue. The backend writes here; poll_events
	// moves them onto per-player pending_events.
	backend_drain:       queue.Queue(Raw_Input_Event),
	frame_idx:           u64,
}
