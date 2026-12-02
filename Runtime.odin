// BF_Input/Runtime.odin
//
// Owns the action/context registries, the player array, and the per-player
// action-state table. The resolver walks each player's active contexts in
// priority order, evaluates triggers, applies modifiers, and writes the final
// Input_Action_State values gameplay reads.

package BF_Input

import "base:runtime"
import "core:container/queue"
import "core:log"
import "core:math"
import "core:path/filepath"
import mth "../../Core/BF_Math"

input_runtime_init :: proc(rt: ^Input_Runtime, allocator: runtime.Allocator) {
	rt.allocator        = allocator
	rt.actions          = make([dynamic]^Input_Action, allocator)
	rt.action_by_name   = make(map[string]^Input_Action, allocator)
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
	for _, &state_map in rt.action_state {
		delete(state_map)
	}
	delete(rt.action_state)
	queue.destroy(&rt.backend_drain)
	rt.frame_idx = 0
}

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
		// Map headers are copied on lookup; write back so the player sees it.
		rt.action_state[pi] = player_state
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

// The player starts with no active contexts; gameplay pushes them.
input_add_player :: proc(rt: ^Input_Runtime) -> int {
	p := Local_Player_Input{
		player_index    = len(rt.players),
		active_contexts = make([dynamic]Active_Context_Entry, rt.allocator),
		raw_held        = make(map[Raw_Input_Binding]Input_Action_Value, rt.allocator),
	}
	queue.init(&p.pending_events, allocator = rt.allocator)
	append(&rt.players, p)
	idx := len(rt.players) - 1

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

@(private = "file")
player_at :: proc(rt: ^Input_Runtime, player_index: int) -> ^Local_Player_Input {
	if player_index < 0 || player_index >= len(rt.players) do return nil
	return &rt.players[player_index]
}

input_runtime_push_context :: proc(
	rt: ^Input_Runtime,
	player_index: int,
	ctx: ^Input_Mapping_Context,
) {
	p := player_at(rt, player_index)
	if p == nil || ctx == nil do return
	append(&p.active_contexts, Active_Context_Entry{ctx = ctx, applied_priority = ctx.priority})
}

input_runtime_pop_context :: proc(
	rt: ^Input_Runtime,
	player_index: int,
	ctx: ^Input_Mapping_Context,
) {
	p := player_at(rt, player_index)
	if p == nil do return
	for i := len(p.active_contexts) - 1; i >= 0; i -= 1 {
		if p.active_contexts[i].ctx == ctx {
			ordered_remove(&p.active_contexts, i)
			return
		}
	}
}

input_runtime_get_player :: proc(rt: ^Input_Runtime, player_index: int) -> ^Local_Player_Input {
	return player_at(rt, player_index)
}

input_runtime_get_action :: proc(
	rt: ^Input_Runtime,
	player_index: int,
	action_name: string,
) -> ^Input_Action_State {
	m, ok := rt.action_state[player_index]
	if !ok do return nil
	if _, exists := m[action_name]; !exists do return nil
	return &m[action_name]
}

input_runtime_push_event :: proc(rt: ^Input_Runtime, ev: Raw_Input_Event) {
	queue.push_back(&rt.backend_drain, ev)
}

input_runtime_resolve :: proc(rt: ^Input_Runtime) {
	rt.frame_idx += 1

	for &p, pi in rt.players {
		state_map := rt.action_state[pi] or_continue

		// Snapshot current -> previous so edges can be computed this frame.
		for _, &s in state_map {
			s.previous     = s.current
			s.triggered    = false
			s.time_since_triggered += 1.0 / 60.0
		}

		// The shared backend drain is consumed by the first player only; the
		// per-player queue then holds this frame's events.
		ev_count := queue.len(rt.backend_drain)
		for _ in 0 ..< ev_count {
			ev, ok := queue.pop_front_safe(&rt.backend_drain)
			if !ok do break
			p.raw_held[ev.binding] = ev.value
			queue.push_back(&p.pending_events, ev)
		}

		pending_count := queue.len(p.pending_events)
		for _ in 0 ..< pending_count {
			if _, ok := queue.pop_front_safe(&p.pending_events); !ok do break
		}

		for ctx_entry in p.active_contexts {
			for &m in ctx_entry.ctx.mappings {
				raw, ok := p.raw_held[m.binding]
				if !ok do continue

				trigger_result := evaluate_trigger(&m, 1.0 / 60.0)
				if trigger_result == .None do continue

				value := raw
				for &mod in m.modifiers {
					value = apply_modifier(mod, value)
				}

				s, sok := state_map[m.action.name]
				if !sok do continue
				switch m.action.value_type {
				case .Bool: s.current.bool_value = value.bool_value
				case .Float: s.current.float_value = value.float_value
				case .Vec2: s.current.vec2_value = value.vec2_value
				case .Vec3: s.current.vec3_value = value.vec3_value
				}
				if trigger_result == .Triggered {
					s.triggered = true
					s.time_since_triggered = 0
				}
				s.held_for = m.trigger_state.held_for
				state_map[m.action.name] = s
			}
		}

		// Map headers are copied on lookup; write back so the player sees the
		// updated entries.
		rt.action_state[pi] = state_map
	}
}

@(private)
apply_modifier :: proc(mod: Input_Modifier, raw: Input_Action_Value) -> Input_Action_Value {
	out := raw
	switch mod.kind {
	case .Negate:
		out.bool_value  = !out.bool_value
		out.float_value = -out.float_value
		out.vec2_value  = -out.vec2_value
		out.vec3_value  = -out.vec3_value
	case .DeadZone:
		scale := max(1 - mod.float0, 1e-6)
		if math.abs(out.float_value) < mod.float0 {
			out.float_value = 0
		} else if out.float_value > 0 {
			out.float_value = (out.float_value - mod.float0) / scale
		} else {
			out.float_value = (out.float_value + mod.float0) / scale
		}
		// Vec2 radial deadzone.
		v := out.vec2_value
		r := mth.vec2_len({v.x, v.y})
		if r < mod.float0 {
			out.vec2_value = {0, 0}
		} else {
			scaled := (r - mod.float0) / scale
			out.vec2_value = {v.x / r * scaled, v.y / r * scaled}
		}
	case .Scalar:
		out.float_value *= mod.float0
		out.vec2_value  *= mod.float0
		out.vec3_value  *= mod.float0
	case .Swizzle_Vec2:
		x_src := int(mod.uint0 & 0xFFFF)
		y_src := int((mod.uint0 >> 16) & 0xFFFF)
		out.vec2_value = {out.vec2_value[x_src], out.vec2_value[y_src]}
	case .Clamp:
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
	case .Custom:
		if mod.custom != nil do return mod.custom(raw, nil)
	}
	return out
}

// Updates m.trigger_state in place. A mapping with no triggers always passes.
@(private)
evaluate_trigger :: proc(m: ^Input_Action_Mapping, dt: f32) -> Input_Trigger_Result {
	if len(m.triggers) == 0 do return .Ongoing

	overall: Input_Trigger_Result = .None
	for &t in m.triggers {
		result := evaluate_one_trigger(&t, &m.trigger_state, dt)
		#no_bounds_check switch result {
		case .None:      overall = .None
		case .Triggered: if overall == .None do overall = .Triggered
		case .Ongoing:   if overall == .None || overall == .Ongoing do overall = .Ongoing
		case .Completed: overall = .Completed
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
		was_held := state.was_held_last
		state.was_held_last = true
		return was_held ? .Ongoing : .Triggered
	case .Up, .Released:
		if state.was_held_last {
			state.was_held_last = false
			return .Triggered
		}
		return .None
	case .Hold:
		state.held_for += dt
		return state.held_for >= t.threshold ? .Triggered : .Ongoing
	case .Tap:
		if !state.was_held_last {
			if state.held_for > 0 {
				state.held_for = 0
				return .Triggered
			}
			return .Ongoing
		}
		state.held_for += dt
		if state.held_for > t.threshold {
			// Held too long: not a tap.
			state.was_held_last = false
			return .None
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
	}
	return .None
}

// v1 stubs. The JSON schema (contexts + their mappings; actions are authored
// in code by name) is documented in Types.odin.
input_save_mappings :: proc(rt: ^Input_Runtime, path: string) -> bool {
	log.infof("[BF_Input] save_mappings: %s (stub)", path)
	return true
}

input_load_mappings :: proc(rt: ^Input_Runtime, path: string) -> bool {
	log.infof("[BF_Input] load_mappings: %s (stub)", path)
	return true
}

// v1 resolves to a fixed path under the platform user dir until the SDL backend
// supplies SDL_GetPrefPath; eventually <pref>/Bifrost/Engine/input.json.
input_preferences_path :: proc(allocator := context.allocator) -> string {
	path, _ := filepath.join({"config", "input.json"}, allocator)
	return path
}
