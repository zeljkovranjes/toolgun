package tests

import "core:fmt"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:testing"

import "../src/domain"
import "../src/jsondoc"

@(private = "file")
preset_clips :: proc(names: ..string) -> []domain.Preset_Graph_Clip {
	clips := make([]domain.Preset_Graph_Clip, len(names))
	for name, i in names {
		clips[i] = {name = name, id = domain.animgraph2_stable_guid(name), path = fmt.aprintf("models/unit/%s.anim", name)}
	}
	return clips
}

@(private = "file")
preset_build :: proc(preset: string, clips: []domain.Preset_Graph_Clip, slots: []string = nil) -> (string, []string, []string, string) {
	return domain.build_preset_graph(preset, domain.animgraph2_stable_guid("model"), "models/unit/unit.vmdl",
		domain.animgraph2_stable_guid("skeleton"), "models/unit/unit.skel", clips, slots)
}

@(private = "file")
preset_get :: proc(v: jsondoc.Value, field: string) -> jsondoc.Value {
	o, _ := v.(jsondoc.Object)
	x, _ := jsondoc.get(o, field)
	return x
}

@(private = "file")
preset_str :: proc(v: jsondoc.Value, field: string) -> string {
	return preset_get(v, field).(string) or_else ""
}

@(private = "file")
preset_list :: proc(v: jsondoc.Value, field: string) -> jsondoc.Array {
	return preset_get(v, field).(jsondoc.Array) or_else nil
}

@(private = "file")
preset_lookup :: proc(items: jsondoc.Array, field, match: string) -> jsondoc.Value {
	for item in items {
		if preset_str(item, field) == match {
			return item
		}
	}
	return nil
}

@(private = "file")
preset_node :: proc(graph: jsondoc.Value, class: string) -> jsondoc.Value {
	return preset_lookup(preset_list(graph, "nodes"), "_class", class)
}

@(private = "file")
preset_machine :: proc(graph: jsondoc.Value, state: string) -> jsondoc.Value {
	for node in preset_list(graph, "nodes") {
		if preset_lookup(preset_list(node, "States"), "Name", state) != nil {
			return node
		}
	}
	return nil
}

@(private = "file")
preset_number :: proc(v: jsondoc.Value) -> f32 {
	n, _ := v.(jsondoc.Number)
	return strconv.parse_f32(string(n)) or_else -1
}

// Follow actual conduit links, including polarity, float comparisons and
// completion gates. An action cannot re-trigger until the input is released.
@(private = "file")
preset_step :: proc(t: ^testing.T, machine: jsondoc.Value, from: string, inputs: map[string]f32, complete := false) -> string {
	for conduit in preset_list(machine, "Conduits") {
		if preset_str(conduit, "From") != from {
			continue
		}
		graph := preset_get(conduit, "Graph")
		testing.expect_value(t, preset_str(graph, "Kind"), "TransitionConduit")
		values := make(map[string]f32)
		for n in preset_list(graph, "nodes") {
			id := preset_str(n, "Identifier")
			input :: proc(n: jsondoc.Value, key: string, values: map[string]f32, t: ^testing.T) -> f32 {
				ref := preset_get(n, key)
				value, found := values[preset_str(ref, "Identifier")]
				testing.expect(t, found, "Disconnected transition input")
				return value
			}
			switch preset_str(n, "_class") {
			case "BoolParameterNode", "FloatParameterNode": values[id] = inputs[preset_str(n, "ParameterName")]
			case "NotNode": values[id] = 1-input(n, "Value", values, t)
			case "OrNode": values[id] = max(input(n, "A", values, t), input(n, "B", values, t))
			case "FloatComparisonNode":
				testing.expect_value(t, preset_str(n, "Comparison"), "NearEqual")
				values[id] = input(n, "Value", values, t) == preset_number(preset_get(n, "ComparisonValue")) ? 1 : 0
			case "StateCompletedConditionNode": values[id] = complete ? 1 : 0
			case "TransitionNode":
				if input(n, "Condition", values, t) != 0 {
					return preset_str(conduit, "To")
				}
			case: testing.expect(t, false, "Unexpected conduit node")
			}
		}
	}
	return from
}

@(test)
preset_graph_sparse_gaits_and_overrides :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	clips := preset_clips("Motion_A", "Idle", "Motion_B", "Walk_N", "renamed")
	clips[0].kind = .Idle
	clips[1].from = "Armature:Sit-Idle"
	clips[1].kind = .Idle
	clips[2].kind = .Run
	clips[2].speed = 170
	clips[4].from, clips[4].speed = "Slow gait", 37.5
	overrides := []string{"walk=Slow gait"}
	text, _, additives, err := preset_build("pet-locomotion", clips, overrides)
	if !testing.expect_value(t, err, "") {return}
	again, _, _, _ := preset_build("pet-locomotion", clips, overrides)
	testing.expect_value(t, again, text)
	graph, parse_error := domain.animgraph2_parse(text)
	if !testing.expect_value(t, parse_error, "") {return}
	animations := domain.animgraph2_animations(graph)
	testing.expect(t, !slice.contains(animations, clips[3].path))
	for i in ([?]int{0, 1, 2, 4}) {
		testing.expect(t, slice.contains(animations, clips[i].path))
	}
	testing.expect_value(t, len(additives), 0)
	testing.expect(t, preset_node(graph, "LocalLayerNode") == nil)
	parameters := preset_list(graph, "parameters")
	testing.expect(t, preset_lookup(parameters, "Name", "emote") == nil)
	grounded := preset_lookup(parameters, "Name", "grounded")
	testing.expect(t, preset_get(grounded, "RuntimeDefaultBool").(bool) or_else false)
	direction := preset_lookup(parameters, "Name", "move_direction")
	testing.expect_value(t, preset_number(preset_get(direction, "Min")), f32(-180))
	testing.expect_value(t, preset_number(preset_get(direction, "Max")), f32(180))
	points := preset_list(preset_node(graph, "Blend1DNode"), "Points")
	testing.expect_value(t, preset_number(preset_get(preset_lookup(points, "Name", "walk"), "Value")), f32(37.5))
	testing.expect_value(t, preset_number(preset_get(preset_lookup(points, "Name", "run"), "Value")), f32(170))
}

@(test)
preset_graph_phases_and_one_shots :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	clips := preset_clips("idle", "jump_start", "jump_air", "fall", "jump_land", "sit_enter", "sit_idle", "sit_exit", "happy", "stretch", "sleep_curl")
	text, _, _, err := preset_build("pet-locomotion", clips)
	if !testing.expect_value(t, err, "") {return}
	graph, _ := domain.animgraph2_parse(text)
	air := preset_machine(graph, "Air")
	inputs := make(map[string]f32)
	inputs["grounded"], inputs["jump"] = 1, 1
	testing.expect_value(t, preset_step(t, air, "Off", inputs), "jump_start")
	inputs["jump"], inputs["grounded"] = 0, 0
	testing.expect_value(t, preset_step(t, air, "Off", inputs), "fall")
	testing.expect_value(t, preset_step(t, air, "jump_start", inputs), "jump_start")
	testing.expect_value(t, preset_step(t, air, "jump_start", inputs, true), "Air")
	testing.expect_value(t, preset_step(t, air, "Air", inputs, true), "fall")
	inputs["grounded"] = 1
	testing.expect_value(t, preset_step(t, air, "fall", inputs), "jump_land")
	testing.expect_value(t, preset_step(t, air, "jump_land", inputs, true), "Off")
	sit := preset_machine(graph, "Sit")
	inputs["is_sitting"] = 1
	testing.expect_value(t, preset_step(t, sit, "Off", inputs), "sit_enter")
	testing.expect_value(t, preset_step(t, sit, "sit_enter", inputs, true), "Sit")
	testing.expect_value(t, preset_step(t, sit, "Sit", inputs, true), "Sit")
	inputs["is_sitting"] = 0
	testing.expect_value(t, preset_step(t, sit, "Sit", inputs), "sit_exit")
	testing.expect_value(t, preset_step(t, sit, "sit_exit", inputs, true), "Off")
	emotes := preset_machine(graph, "Stretch")
	inputs["emote"] = 2 // no speak clip: do not renumber stretch
	testing.expect_value(t, preset_step(t, emotes, "Off", inputs), "Off")
	inputs["emote"] = 3
	testing.expect_value(t, preset_step(t, emotes, "Off", inputs), "Stretch")
	testing.expect_value(t, preset_step(t, emotes, "Stretch", inputs), "Stretch")
	held := preset_step(t, emotes, "Stretch", inputs, true)
	testing.expect_value(t, preset_str(preset_lookup(preset_list(emotes, "States"), "Name", held), "Type"), "Off")
	testing.expect_value(t, preset_step(t, emotes, held, inputs), held)
	inputs["emote"] = 0
	testing.expect_value(t, preset_step(t, emotes, held, inputs), "Off")
	inputs["emote"] = 7
	testing.expect_value(t, preset_step(t, emotes, "Off", inputs), "Sleep Curl")
}

@(test)
preset_graph_blender_actions_distinguish_flight_from_sitting :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	clips := preset_clips("Rig|Imp_Attack", "Rig|Imp_Sit_Idle", "Rig|Imp_Flying", "Rig|Imp_Idle", "Rig|Imp_Walk", "Rig|Imp_Fly_Forward")
	clips[0].kind = .Idle
	text, notes, _, err := preset_build("pet-locomotion", clips)
	if !testing.expect_value(t, err, "") {return}
	for assignment in ([?]string{"idle = Rig|Imp_Idle", "sit_idle = Rig|Imp_Sit_Idle", "fly = Rig|Imp_Flying", "fly_forward = Rig|Imp_Fly_Forward", "walk = Rig|Imp_Walk"}) {
		testing.expectf(t, slice.contains(notes, assignment), "missing %s from %v", assignment, notes)
	}
	graph, _ := domain.animgraph2_parse(text)
	inputs := make(map[string]f32)
	inputs["is_flying"] = 1
	flight := preset_machine(graph, "Flight")
	testing.expect_value(t, preset_step(t, flight, "Off", inputs), "Flight")
	inputs["is_flying"] = 0
	testing.expect_value(t, preset_step(t, flight, "Flight", inputs), "Off")
}

@(test)
preset_graph_direction_and_additive_import :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	clips := preset_clips("idle", "walk_n", "walk_w", "look_left", "look_right", "fly", "swim", "carry", "rest")
	for preset in ([?]string{"citizen", "pet-locomotion"}) {
		text, _, additives, err := preset_build(preset, clips)
		if !testing.expect_value(t, err, "") {return}
		graph, _ := domain.animgraph2_parse(text)
		testing.expect(t, preset_node(graph, "Blend2DNode") != nil)
		testing.expect_value(t, len(additives), 2)
		testing.expect(t, slice.contains(additives, clips[3].path) && slice.contains(additives, clips[4].path))
		layer := preset_node(graph, "LocalLayerNode")
		testing.expect_value(t, preset_str(layer, "BlendMode"), "Additive")
		x := preset_lookup(preset_list(graph, "nodes"), "Identifier", preset_str(preset_get(layer, "Input"), "Identifier"))
		neutral := preset_lookup(preset_list(x, "Points"), "Name", "Neutral")
		testing.expect(t, preset_node(preset_get(neutral, "Graph"), "ZeroPoseNode") != nil)
		if preset == "pet-locomotion" {
			for state in ([?]string{"Flight", "Swim", "Carry", "Rest"}) {
				testing.expect(t, preset_machine(graph, state) != nil)
			}
		}
	}
}

@(private = "file")
PRESET_CONVEYOR :: `{
  "parameters":{"rpm":{"type":"float","min":0,"max":240,"default":20},"jammed":{"type":"bool","default":false}},
  "slots":{"still":{"required":true},"slow":{},"fast":{},"brake":{}},
  "base":{"x":"rpm","points":[{"slot":"still","x":0},{"slot":"slow","x":48},{"slot":"fast","x":120,"measured":true}]},
  "states":[{"name":"Brake","parameter":"jammed","value":true,"pose":{"slot":"brake"}}]
}`

@(test)
preset_graph_custom_machine :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	clips := preset_clips("still", "slow", "fast", "brake")
	clips[1].speed, clips[2].speed = 31, 48
	text, notes, _, err := preset_build(PRESET_CONVEYOR, clips)
	if !testing.expect_value(t, err, "") {return}
	graph, _ := domain.animgraph2_parse(text)
	points := preset_list(preset_node(graph, "Blend1DNode"), "Points")
	testing.expect_value(t, preset_number(preset_get(preset_lookup(points, "Name", "slow"), "Value")), f32(48))
	testing.expect_value(t, preset_number(preset_get(preset_lookup(points, "Name", "fast"), "Value")), f32(120))
	testing.expect(t, strings.contains(strings.join(notes, " "), "coincide"))
	brake := preset_machine(graph, "Brake")
	inputs := make(map[string]f32)
	inputs["jammed"] = 1
	testing.expect_value(t, preset_step(t, brake, "Off", inputs), "Brake")
	testing.expect_value(t, preset_step(t, brake, "Brake", nil), "Off")
}

@(test)
preset_graph_rejects_invalid_assignments_and_schema :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	clips := preset_clips("idle", "move A", "move_A")
	for pairs in ([][]string{{"absent=idle"}, {"walk=unknown"}, {"walk=movea"}, {"look_left=idle", "idle=idle"}, {"walk=idle", "walk=move A"}, {"idle"}}) {
		text, _, _, err := preset_build("npc-basic", clips, pairs)
		testing.expect(t, text == "" && err != "")
	}
	for preset in ([?]string{
		`{"slots":{"idle":{}},"parameters":{},"base":{"slot":"unlisted"}}`,
		`{"slots":{"idle":{}},"parameters":{"n":{"type":"int","min":0,"max":1,"default":0.5}},"base":{"slot":"idle"}}`,
		`{"slots":{"idle":{}},"parameters":{"b":{"type":"bool","default":"true"}},"base":{"slot":"idle"}}`,
		`{"slots":{"idle":{}},"parameters":{"b":{"type":"bool","default":false}},"base":{"slot":"idle"},"states":[{"name":"A","parameter":"b","value":true,"pose":{"slot":"idle"}},{"name":"B","parameter":"b","value":true,"pose":{"slot":"idle"}}]}`,
		`{"slots":{"idle":{}},"parameters":{},"base":{"slot":"idle","typo":true}}`,
		`{"slots":{"idle":{},"idle":{}},"parameters":{},"base":{"slot":"idle"}}`,
		`{"slots":{"idle":{}},"parameters":{"n":{"type":"float","min":0,"max":1,"default":0}},"base":{"x":"n","points":[{"slot":"idle","x":1},{"slot":"idle","x":1}]}}`,
	}) {
		_, _, _, err := preset_build(preset, clips)
		testing.expect(t, err != "", preset)
	}
	_, _, _, missing := preset_build("npc-basic", clips[1:])
	testing.expect(t, strings.contains(missing, "idle"))
}
