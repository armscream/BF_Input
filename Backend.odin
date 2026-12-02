// BF_Input/Backend.odin
//
// Input_Backend is the interface a windowing/device module implements to feed
// raw events into BF_Input. BF_Input never imports SDL3 directly.

package BF_Input

import "base:runtime"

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
