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

// Bounded, allocation-free open-addressed table: last raw value per binding.
// Replaces the per-player map so the per-frame resolver never walks hash
// buckets. Keys pack (source, invert, id) into a u64; slot lookups are a single
// multiply + mask + linear probe. No deletion is needed (values are only
// overwritten), so probe termination on an empty slot is correct.
RAW_HELD_CAPACITY :: 512

Raw_Held_Slot :: struct {
	key:    u64,
	value:  Input_Action_Value,
	filled: bool,
}

Raw_Held_Table :: struct {
	slots: [RAW_HELD_CAPACITY]Raw_Held_Slot,
	count: int,
}

raw_binding_key :: #force_inline proc(b: Raw_Input_Binding) -> u64 {
	return (u64(b.source) << 33) | (b.invert ? (u64(1) << 32) : u64(0)) | u64(b.id)
}

@(private = "file")
raw_held_probe :: #force_inline proc(key: u64) -> int {
	h := key * u64(0x9E3779B97F4A7C15)
	return int((h >> 40) & u64(RAW_HELD_CAPACITY - 1))
}

raw_held_init :: proc(t: ^Raw_Held_Table) {
	t^ = {}
}

raw_held_destroy :: proc(t: ^Raw_Held_Table) {
	t^ = {}
}

raw_held_set :: proc(t: ^Raw_Held_Table, b: Raw_Input_Binding, v: Input_Action_Value) {
	key := raw_binding_key(b)
	i := raw_held_probe(key)
	for _ in 0 ..< RAW_HELD_CAPACITY {
		slot := &t.slots[i]
		if !slot.filled {
			slot.key = key
			slot.value = v
			slot.filled = true
			t.count += 1
			return
		}
		if slot.key == key {
			slot.value = v
			return
		}
		i = (i + 1) & (RAW_HELD_CAPACITY - 1)
	}
	// Table full (cannot happen with <capacity/2 distinct held inputs): overwrite
	// the home slot rather than dropping the value.
	t.slots[raw_held_probe(key)].value = v
}

raw_held_get :: proc(t: ^Raw_Held_Table, b: Raw_Input_Binding) -> (Input_Action_Value, bool) {
	key := raw_binding_key(b)
	i := raw_held_probe(key)
	for _ in 0 ..< RAW_HELD_CAPACITY {
		slot := &t.slots[i]
		if !slot.filled do return {}, false
		if slot.key == key do return slot.value, true
		i = (i + 1) & (RAW_HELD_CAPACITY - 1)
	}
	return {}, false
}

Local_Player_Input :: struct {
	player_index:    int,
	active_contexts: [dynamic]Active_Context_Entry,
	// Per-frame event buffer, drained by the resolver.
	pending_events:  queue.Queue(Raw_Input_Event),
	// Last raw value per binding, kept so triggers can detect edges. Heap-owned
	// per player so the dynamic player array stays small.
	raw_held:        ^Raw_Held_Table,
	// Dense action state, parallel to Input_Runtime.actions. Indexed by the
	// action's dense id; no per-frame map lookups or header copies.
	states:          [dynamic]Input_Action_State,
}

Input_Runtime :: struct {
	allocator:      runtime.Allocator,
	actions:        [dynamic]^Input_Action,
	action_by_name: map[string]^Input_Action,
	// Dense action id (index into actions / every player's states).
	action_ids:     map[string]int,
	action_id_by_ptr: map[^Input_Action]int,
	contexts:       Context_Registry,
	players:        [dynamic]Local_Player_Input,
	// Backend writes events here; the resolver fans them onto player queues.
	backend_drain:  queue.Queue(Raw_Input_Event),
	frame_idx:      u64,
}
Input_Backend :: struct {
	name: string,
	// poll_event fills `out` with the next pending event; false when drained.
	poll_event: proc(backend: ^Input_Backend, out: ^Raw_Input_Event) -> bool,
	// query returns the latest raw value even when no event arrived this frame,
	// so trigger edges still see a key held across frames.
	query: proc(backend: ^Input_Backend, binding: Raw_Input_Binding) -> Input_Action_Value,
	connected: proc(backend: ^Input_Backend, binding: Raw_Input_Binding) -> bool,
	// set_relative_mouse enables pointer capture + relative motion for camera
	// look. Optional; backends without a pointer return false.
	set_relative_mouse: proc(backend: ^Input_Backend, enabled: bool) -> bool,
	relative_mouse:     proc(backend: ^Input_Backend) -> bool,
	shutdown: proc(backend: ^Input_Backend),
}

SDL3_Input_Backend :: struct {
	using _: Input_Backend,
	allocator: runtime.Allocator,
	initialized: bool,
}

sdl3_input_backend_init :: proc(allocator := context.allocator) -> ^SDL3_Input_Backend {
	b := new(SDL3_Input_Backend, allocator)
	b.name        = "BF_SDL3_GPU.InputBackend"
	b.allocator   = allocator
	b.initialized = true
	// Backend procs are wired by BF_SDL3_GPU at registration so this file stays
	// SDL-import-free.
	return b
}

sdl3_input_backend_shutdown :: proc(b: ^SDL3_Input_Backend) {
	if b == nil do return
	b.initialized = false
	if b.shutdown != nil do b.shutdown(cast(^Input_Backend)b)
	free(b, b.allocator)
}

raw_key :: proc(scancode: u32) -> Raw_Input_Binding {
	return Raw_Input_Binding{source = .Keyboard_Key, id = scancode}
}
raw_mouse_button :: proc(button: u32) -> Raw_Input_Binding {
	return Raw_Input_Binding{source = .Mouse_Button, id = button}
}
raw_mouse_axis :: proc(axis: u32, invert: bool = false) -> Raw_Input_Binding {
	return Raw_Input_Binding{source = .Mouse_Axis, id = axis, invert = invert}
}
raw_gamepad_button :: proc(button: u32) -> Raw_Input_Binding {
	return Raw_Input_Binding{source = .Gamepad_Button, id = button}
}
raw_gamepad_axis :: proc(axis: u32, invert: bool = false) -> Raw_Input_Binding {
	return Raw_Input_Binding{source = .Gamepad_Axis, id = axis, invert = invert}
}
raw_gamepad_trigger :: proc(trigger: u32) -> Raw_Input_Binding {
	return Raw_Input_Binding{source = .Gamepad_Trigger, id = trigger}
}
