// BF_Input/tests_runtime.odin
//
// CPU-only tests for the action resolver: the SDL backend translates key
// events into raw Input_Action_Value levels, and the resolver must turn those
// levels into the boolean action state gameplay reads.

package BF_Input

import "core:testing"

@(test)
pressed_trigger_tracks_key_level :: proc(t: ^testing.T) {
	rt: Input_Runtime
	input_runtime_init(&rt, context.allocator)
	defer input_runtime_destroy(&rt)

	player := input_add_player(&rt)

	action := new(Input_Action)
	defer free(action)
	action.name = "Debug.Next"
	action.value_type = .Bool
	input_register_action(&rt, action)

	ctx := new(Input_Mapping_Context)
	defer free(ctx)
	ctx.name = "Test"
	input_register_context(&rt, ctx)
	input_runtime_push_context(&rt, player, ctx)

	mapping := Input_Action_Mapping {
		action  = action,
		binding = raw_key(58), // SDL_SCANCODE_F1
	}
	mapping.triggers = make([dynamic]Input_Trigger, 0, 1)
	defer delete(mapping.triggers)
	append(&mapping.triggers, Input_Trigger{kind = .Pressed})
	append(&ctx.mappings, mapping)
	defer delete(ctx.mappings)

	binding := raw_key(58)
	input_runtime_push_event(&rt, Raw_Input_Event {
		kind    = .Key_Down,
		binding = binding,
		value   = Input_Action_Value{bool_value = true},
	})
	input_runtime_resolve(&rt)

	raw, has_raw := raw_held_get(rt.players[player].raw_held, binding)
	testing.expect(t, has_raw)
	if has_raw do testing.expect_value(t, raw.bool_value, true)

	state := input_runtime_get_action(&rt, player, "Debug.Next")
	testing.expect(t, state != nil)
	if state != nil do testing.expect_value(t, state.current.bool_value, true)

	input_runtime_push_event(&rt, Raw_Input_Event {
		kind    = .Key_Up,
		binding = binding,
		value   = Input_Action_Value{bool_value = false},
	})
	input_runtime_resolve(&rt)

	state = input_runtime_get_action(&rt, player, "Debug.Next")
	testing.expect(t, state != nil)
	if state != nil do testing.expect_value(t, state.current.bool_value, false)
}

// game_service_bind_and_read_level covers the exact path the sample app uses:
// engine_input_bind_key -> raw key event -> resolve -> engine_input_bool.
@(test)
game_service_bind_and_read_level :: proc(t: ^testing.T) {
	MODULE_STATE_VALUE = {}
	MODULE_STATE_VALUE.initialized = true
	input_runtime_init(&MODULE_STATE_VALUE.runtime, context.allocator)
	GAME_SERVICE_STATE = {}
	defer {
		// The service API has no unbind/destroy entry point (bindings live for
		// the process lifetime), so release the test's allocations explicitly.
		if ctx := GAME_SERVICE_STATE.mapping_context; ctx != nil {
			for &m in ctx.mappings {
				delete(m.triggers)
				delete(m.modifiers)
			}
			delete(ctx.mappings)
			delete(ctx.name)
			free(ctx)
		}
		for action in MODULE_STATE_VALUE.runtime.actions {
			delete(action.name)
			free(action)
		}
		input_runtime_destroy(&MODULE_STATE_VALUE.runtime)
		MODULE_STATE_VALUE = {}
		GAME_SERVICE_STATE = {}
	}

	testing.expect(t, input_game_bind_key("Debug.Next", 58))
	testing.expect_value(t, input_game_action_bool("Debug.Next"), false)

	binding := raw_key(58)
	input_runtime_push_event(&MODULE_STATE_VALUE.runtime, Raw_Input_Event {
		kind    = .Key_Down,
		binding = binding,
		value   = Input_Action_Value{bool_value = true},
	})
	input_runtime_resolve(&MODULE_STATE_VALUE.runtime)
	testing.expect_value(t, input_game_action_bool("Debug.Next"), true)

	input_runtime_push_event(&MODULE_STATE_VALUE.runtime, Raw_Input_Event {
		kind    = .Key_Up,
		binding = binding,
		value   = Input_Action_Value{bool_value = false},
	})
	input_runtime_resolve(&MODULE_STATE_VALUE.runtime)
	testing.expect_value(t, input_game_action_bool("Debug.Next"), false)
}
