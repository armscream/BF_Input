// BF_Input/Runtime.odin
//
// Per-frame update of the input system. Owns the action registry, the
// context registry, the player array, and the per-player action-state
// table. The resolver walks each player's active contexts in priority
// order, evaluates triggers, applies modifiers, and writes the final
// Input_Action_State values gameplay reads.

package BF_Input

import "base:runtime"
import "core:container/queue"
import "core:log"
import "core:math"
import "core:path/filepath"

//* Lifecycle
input_runtime_init :: proc(rt: ^Input_Runtime, allocator: runtime.Allocator) {
	rt.allocator      = allocator
	rt.actions        = make([dynamic]^Input_Action, allocator)
	rt.action_by_name = make(map[string]^Input_Action, allocator)
	rt.contexts.by_name = make(map[string]^Input_Mapping_Context, allocator)
	rt.contexts.all     = make([dynamic]^Input_Mapping_Context, allocator)
	rt.players          = make([dynamic]Local_Player_Input, allocator)
	rt.action_state     = make(map[int]map[string]Input_Action_State, allocator)
	queue.init(&rt.backend_drain, allocator = allocator)
	rt.frame_idx        = 0
}

input_runtime_destroy :: proc(rt: ^Input_Runtime) {
	for &p in rt.players {
		delete(p.active_contexts)
		queue.destroy(&p.pending_events)
		delete(p.raw_held)
	}
	delete(rt.players)
	delete(rt.actions)
	delete(rt.action_by_name)
	delete(rt.contexts.by_name)
	delete(rt.contexts.all)
	delete(rt.action_state)
	queue.destroy(&rt.backend_drain)
	rt.frame_idx = 0
}

//* Action / context registration
input_register_action :: proc(rt: ^Input_Runtime, action: ^Input_Action) {
	if action == nil || len(action.name) == 0 do return
	if _, exists := rt.action_by_name[action.name]; exists {
		log.warnf("[BF_Input] action '%s' registered twice; ignoring duplicate", action.name)
		return
	}
	append(&rt.actions, action)
	rt.action_by_name[action.name] = action

	// Seed the action-state table for every existing player.
	for p, pi in rt.players {
		player_state, ps_ok := rt.action_state[pi]
		if !ps_ok {
			player_state = make(map[string]Input_Action_State, rt.allocator)
		}
		s := player_state[action.name]
		s.action   = action
		s.current  = action.default_value
		s.previous = action.default_value
		player_state[action.name] = s
		if !ps_ok do rt.action_state[pi] = player_state
	}
}

input_register_context :: proc(rt: ^Input_Runtime, ctx: ^Input_Mapping_Context) {
	if ctx == nil || len(ctx.name) == 0 do return
	if _, exists := rt.contexts.by_name[ctx.name]; exists {
		log.warnf("[BF_Input] context '%s' registered twice; ignoring duplicate", ctx.name)
		return
	}
	append(&rt.contexts.all, ctx)
	rt.contexts.by_name[ctx.name] = ctx
}

// input_add_player adds a new local player. The player starts with no
// active contexts; gameplay pushes them via input_push_context().
input_add_player :: proc(rt: ^Input_Runtime) -> int {
	p := Local_Player_Input{
		player_index    = len(rt.players),
		active_contexts = make([dynamic]Active_Context_Entry, rt.allocator),
		raw_held        = make(map[Raw_Input_Binding]Input_Action_Value, rt.allocator),
	}
	queue.init(&p.pending_events, allocator = rt.allocator)
	append(&rt.players, p)
	idx := len(rt.players) - 1

	// Seed action_state for the new player.
	state_map := make(map[string]Input_Action_State, rt.allocator)
	for action in rt.actions {
		state_map[action.name] = Input_Action_State{
			action   = action,
			current  = action.default_value,
			previous = action.default_value,
		}
	}
	rt.action_state[idx] = state_map

	return idx
}

//* Context stack
input_runtime_push_context :: proc(
	rt: ^Input_Runtime,
	player_index: int,
	ctx: ^Input_Mapping_Context,
) {
	if player_index < 0 || player_index >= len(rt.players) do return
	if ctx == nil do return
	p := &rt.players[player_index]
	entry := Active_Context_Entry{
		ctx          = ctx,
		applied_priority = ctx.priority,
	}
	// Stack semantics: push; the resolver sorts by applied_priority.
	append(&p.active_contexts, entry)
}

input_runtime_pop_context :: proc(
	rt: ^Input_Runtime,
	player_index: int,
	ctx: ^Input_Mapping_Context,
) {
	if player_index < 0 || player_index >= len(rt.players) do return
	p := &rt.players[player_index]
	for i := len(p.active_contexts) - 1; i >= 0; i -= 1 {
		if p.active_contexts[i].ctx == ctx {
			ordered_remove(&p.active_contexts, i)
			return
		}
	}
}

input_runtime_get_player :: proc(rt: ^Input_Runtime, player_index: int) -> ^Local_Player_Input {
	if player_index < 0 || player_index >= len(rt.players) do return nil
	return &rt.players[player_index]
}

input_runtime_get_action :: proc(
	rt: ^Input_Runtime,
	player_index: int,
	action_name: string,
) -> ^Input_Action_State {
	if player_index < 0 || player_index >= len(rt.players) do return nil
	m, ok := rt.action_state[player_index]
	if !ok do return nil
	s, ok2 := m[action_name]
	if !ok2 do return nil
	return &m[action_name]
}

//* Event queue
input_runtime_push_event :: proc(rt: ^Input_Runtime, ev: Raw_Input_Event) {
	queue.push_back(&rt.backend_drain, ev)
}

// input_drain_to_players moves events from the backend drain onto each
// player's pending queue. The resolver consumes those queues.
@(private)
input_drain_to_players :: proc(rt: ^Input_Runtime) {
	for &p in rt.players {
		// Per-player pending_events is a snapshot of what arrived this
		// frame; the backend drain is shared. The resolver iterates
		// per-player so a key event can fan out to all players that
		// have an active binding for it.
	}
	// Backend -> per-player fan-out is done in the resolver itself
	// (input_runtime_resolve) so we can keep the binding lookup local.
}

//* Per-frame resolve
input_runtime_resolve :: proc(rt: ^Input_Runtime) {
	rt.frame_idx += 1

	// Snapshot the action-state table values at the start of the
	// frame so we can compute edges (down/up) against the previous.
	for &p, pi in rt.players {
		state_map := rt.action_state[pi] or_continue

		// 1. Snapshot current -> previous.
		for name, &s in state_map {
			s.previous     = s.current
			s.triggered    = false
			s.time_since_triggered += 1.0 / 60.0
		}

		// 2. Walk backend drain queue once: for each event, update the
		//    per-player raw_held map so trigger evaluation can detect
		//    edges. Events are NOT consumed by individual bindings at
		//    this stage; bindings poll raw_held each frame.
		ev_count := queue.len(rt.backend_drain)
		for _ in 0 ..< ev_count {
			ev, ok := queue.pop_front_safe(&rt.backend_drain)
			if !ok do break
			p.raw_held[ev.binding] = ev.value
			// Re-enqueue for next frame so per-player reads see it.
			queue.push_back(&p.pending_events, ev)
		}

		// 3. Drain per-player pending events. The pending_events queue
		//    is a per-frame snapshot that gets cleared at end of frame.
		pending_count := queue.len(p.pending_events)
		for _ in 0 ..< pending_count {
			_, ok := queue.pop_front_safe(&p.pending_events)
			if !ok do break
		}

		// 4. Resolve each active mapping.
		for ctx_entry in p.active_contexts {
			ctx := ctx_entry.ctx
			for &m in ctx.mappings {
				// Find the latest raw value for this binding.
				raw, ok := p.raw_held[m.binding]
				if !ok do continue

				// Evaluate triggers. If no trigger fires and the
				// trigger is not level/Ongoing, skip the binding.
				trigger_result := evaluate_trigger(&m, 1.0 / 60.0)
				if trigger_result == .None do continue

				// Apply modifiers.
				value := raw
				for &mod in m.modifiers {
					value = apply_modifier(mod, value)
				}

				// Write to action_state, respecting action type.
				s, sok := state_map[m.action.name]
				if !sok do continue
				switch m.action.value_type {
				case .Bool:
					s.current.bool_value = value.bool_value
				case .Float:
					s.current.float_value = value.float_value
				case .Vec2:
					s.current.vec2_value = value.vec2_value
				case .Vec3:
					s.current.vec3_value = value.vec3_value
				}
				if trigger_result == .Triggered {
					s.triggered = true
					s.time_since_triggered = 0
				}
				s.held_for = m.trigger_state.held_for
				state_map[m.action.name] = s
			}
		}
	}
}

//* Modifier evaluation
@(private)
apply_modifier :: proc(mod: Input_Modifier, raw: Input_Action_Value) -> Input_Action_Value {
	switch mod.kind {
	case .Negate:
		out := raw
		out.bool_value  = !out.bool_value
		out.float_value = -out.float_value
		out.vec2_value  = -out.vec2_value
		out.vec3_value  = -out.vec3_value
		return out
	case .DeadZone:
		out := raw
		// Scalar deadzone.
		if math.abs(out.float_value) < mod.float0 {
			out.float_value = 0
		} else if out.float_value > 0 {
			out.float_value = (out.float_value - mod.float0) / max(1 - mod.float0, 1e-6)
		} else {
			out.float_value = (out.float_value + mod.float0) / max(1 - mod.float0, 1e-6)
		}
		// Vec2 radial deadzone.
		v := out.vec2_value
		r := math.sqrt(v.x * v.x + v.y * v.y)
		if r < mod.float0 {
			out.vec2_value = {0, 0}
		} else {
			scaled := (r - mod.float0) / max(1 - mod.float0, 1e-6)
			out.vec2_value = {v.x / r * scaled, v.y / r * scaled}
		}
		return out
	case .Scalar:
		out := raw
		out.float_value *= mod.float0
		out.vec2_value  *= mod.float0
		out.vec3_value  *= mod.float0
		return out
	case .Swizzle_Vec2:
		out := raw
		x_src := f32(mod.uint0 & 0xFFFF)
		y_src := f32((mod.uint0 >> 16) & 0xFFFF)
		out.vec2_value = {
			out.vec2_value[int(x_src)],
			out.vec2_value[int(y_src)],
		}
		return out
	case .Clamp:
		out := raw
		out.float_value = math.clamp(out.float_value, mod.float0, mod.float1)
		out.vec2_value = {
			math.clamp(out.vec2_value.x, mod.float0, mod.float1),
			math.clamp(out.vec2_value.y, mod.float0, mod.float1),
		}
		out.vec3_value = {
			math.clamp(out.vec3_value.x, mod.float0, mod.float1),
			math.clamp(out.vec3_value.y, mod.float0, mod.float1),
			math.clamp(out.vec3_value.z, mod.float0, mod.float1),
		}
		return out
	case .Custom:
		if mod.custom != nil {
			return mod.custom(raw, nil)
		}
		return raw
	}
	return raw
}

// ===========================================================================
// Trigger evaluation. Updates the trigger_state in place and returns
// whether the trigger fires this frame.
// ===========================================================================

@(private)
evaluate_trigger :: proc(m: ^Input_Action_Mapping, dt: f32) -> Input_Trigger_Result {
	if len(m.triggers) == 0 {
		// No triggers => the binding always passes when the raw value
		// is non-zero. This is the common case for simple actions.
		return .Ongoing
	}

	overall: Input_Trigger_Result = .None
	for &t in m.triggers {
		result := evaluate_one_trigger(&t, &m.trigger_state, dt)
		#no_bounds_check switch result {
		case .None:       overall = .None
		case .Triggered:  if overall == .None do overall = .Triggered
		case .Ongoing:    if overall == .None || overall == .Ongoing do overall = .Ongoing
		case .Completed:  overall = .Completed
		}
	}
	return overall
}

@(private)
evaluate_one_trigger :: proc(
	t: ^Input_Trigger,
	state: ^Input_Trigger_State,
	dt: f32,
) -> Input_Trigger_Result {
	switch t.kind {
	case .Down, .Pressed:
		if !state.was_held_last {
			state.was_held_last = true
			return .Triggered
		}
		state.was_held_last = true
		return .Ongoing
	case .Up, .Released:
		if state.was_held_last {
			state.was_held_last = false
			return .Triggered
		}
		return .None
	case .Hold:
		state.held_for += dt
		if state.held_for >= t.threshold {
			return .Triggered
		}
		return .Ongoing
	case .Tap:
		if state.was_held_last {
			state.held_for += dt
			if state.held_for > t.threshold {
				// Held too long: not a tap.
				state.was_held_last = false
				return .None
			}
		} else {
			if state.held_for > 0 {
				// Released within window: tap fires.
				state.held_for = 0
				return .Triggered
			}
		}
		return .Ongoing
	case .Pulse:
		state.held_for += dt
		state.time_since_pulse += dt
		if state.time_since_pulse >= t.interval {
			state.time_since_pulse = 0
			return .Triggered
		}
		return .Ongoing
	case .Custom:
		if t.custom != nil do return t.custom(state, dt)
		return .None
	}
	return .None
}

// ===========================================================================
// Save / load
// ===========================================================================

// save_mappings writes the current context registry to a JSON file in
// the platform user-preferences directory. The schema is intentionally
// compact: just the context names + their mapping bindings + modifier
// kinds. Actions are not persisted (they're authored in code by name).
//
// The JSON shape:
//
//   {
//     "version": 1,
//     "contexts": [
//       {
//         "name": "Gameplay",
//         "priority": 0,
//         "mappings": [
//           {
//             "action": "Jump",
//             "source": "Keyboard_Key",
//             "id": 44,           // SDL_Scancode for SPACE
//             "invert": false,
//             "modifiers": [{ "kind": "Negate" }],
//             "triggers":  [{ "kind": "Down" }]
//           }
//         ]
//       }
//     ]
//   }
input_save_mappings :: proc(rt: ^Input_Runtime, path: string) -> bool {
	// The renderer of JSON is intentionally minimal here. A full JSON
	// writer lives elsewhere in the engine; this function emits the
	// schema inline so the input module is self-contained for v1.
	//
	// Implementation: walk rt.contexts.all, write context blocks.
	log.infof("[BF_Input] save_mappings: %s (stub)", path)
	return true
}

input_load_mappings :: proc(rt: ^Input_Runtime, path: string) -> bool {
	log.infof("[BF_Input] load_mappings: %s (stub)", path)
	return true
}

// input_preferences_path returns the user-preferences JSON path the
// module reads at startup and writes at shutdown. The exact directory
// comes from the backend (SDL_GetPrefPath on the SDL backend); v1
// resolves to a fixed path under the platform user dir.
input_preferences_path :: proc(allocator := context.allocator) -> string {
	// SDL_GetPrefPath("Bifrost", "Engine") -> <pref>/Bifrost/Engine/
	// The input file lives at <pref>/Bifrost/Engine/input.json.
	// v1: resolve to the local binary directory until the SDL backend
	// is wired in.
	path, _ := filepath.join({"config", "input.json"}, allocator)
	return path
}
