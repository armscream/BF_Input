// BF_Input/Backend.odin
//
// Input_Backend is the interface a windowing / device module implements
// to feed raw events into BF_Input. The default backend is BF_SDL3_GPU
// which polls SDL3 events; alternative backends (Win32 raw input,
// Steam Input, OpenXR) implement the same service interface.
//
// BF_Input never imports SDL3 directly. It only sees this interface.

package BF_Input

import "base:runtime"

//* Backend interface
Input_Backend :: struct {
	name: string,
	// poll_event fills `out` with the next pending event and returns
	// true. Returns false when the queue is drained.
	poll_event: proc(backend: ^Input_Backend, out: ^Raw_Input_Event) -> bool,
	// query returns the latest raw value for a binding. The resolver
	// uses this for trigger edge detection even when no event has
	// arrived this frame (e.g. a key is still held across frames).
	query: proc(backend: ^Input_Backend, binding: Raw_Input_Binding) -> Input_Action_Value,
	// connected returns true if the given source has at least one
	// live device (e.g. a gamepad with index == binding.id).
	connected: proc(backend: ^Input_Backend, binding: Raw_Input_Binding) -> bool,
	// shutdown is called when the backend is unloaded. Frees any
	// backend-owned state.
	shutdown: proc(backend: ^Input_Backend),
}

// ===========================================================================
// SDL3 backend stub. BF_SDL3_GPU implements this with the actual
// SDL_PollEvent loop; this skeleton keeps the contract obvious to anyone
// reading the input module without the SDL backend present.
// ===========================================================================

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
	// Backend procs are wired by BF_SDL3_GPU during its register step
	// so this file stays SDL-import-free.
	return b
}

sdl3_input_backend_shutdown :: proc(b: ^SDL3_Input_Backend) {
	if b == nil do return
	b.initialized = false
	if b.shutdown != nil do b.shutdown(cast(^Input_Backend)b)
	free(b, b.allocator)
}

// ===========================================================================
// Convenience constructors for raw bindings. Gameplay / mapping code
// uses these instead of hand-filling Raw_Input_Binding so the source
// enum stays consistent.
// ===========================================================================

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
