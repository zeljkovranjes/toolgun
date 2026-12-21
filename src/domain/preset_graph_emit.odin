package domain

import "core:fmt"
import "core:strconv"
import "core:strings"

import "../jsondoc"

// Smart Port's node builder is file-private. Use the same stable GUIDs and
// jsondoc resource references, but build new graphs without a template.
@(private = "file")
PG_Builder :: struct {
	seed: string,
	next: int,
}

@(private = "file")
pg_id :: proc(b: ^PG_Builder) -> string {
	b.next += 1
	return animgraph2_stable_guid(fmt.tprintf("%s/graph/%d", b.seed, b.next))
}

@(private = "file")
pg_num :: proc(x: f32) -> jsondoc.Number {
	buf: [32]byte
	s := strconv.write_float(buf[:], f64(x), 'g', -1, 32)
	return jsondoc.Number(strings.clone(strings.trim_prefix(s, "+")))
}

@(private = "file")
pg_obj :: proc(members: ..jsondoc.Member) -> jsondoc.Object {
	o := make(jsondoc.Object, 0, len(members))
	append(&o, ..members)
	return o
}

@(private = "file")
pg_resource :: proc(id, path: string) -> jsondoc.Value {
	if id == "" {
		return path
	}
	return pg_obj({"Id", id}, {"Path", path})
}

@(private = "file")
pg_position :: proc(column, row: int) -> string {
	return fmt.aprintf("%d,%d", column*320, row*180)
}

@(private = "file")
pg_node :: proc(b: ^PG_Builder, nodes: ^jsondoc.Array, class, output: string, column, row: int, properties: ..jsondoc.Member) -> jsondoc.Object {
	id := pg_id(b)
	node := make(jsondoc.Object, 0, len(properties)+4)
	append(&node, jsondoc.Member{"_class", class})
	append(&node, ..properties)
	append(&node, jsondoc.Member{"Identifier", id}, jsondoc.Member{"Position", pg_position(column, row)}, jsondoc.Member{"HandleOffsets", make(jsondoc.Object)})
	append(nodes, node)
	if output == "" {
		return nil
	}
	return pg_obj({"Identifier", id}, {"Output", output})
}

@(private = "file")
pg_input :: proc(b: ^PG_Builder, nodes: ^jsondoc.Array, p: ^PG_Parameter, row: int) -> jsondoc.Object {
	p.used = true
	class := p.kind == "bool" ? "BoolParameterNode" : "FloatParameterNode"
	return pg_node(b, nodes, class, "Value", 0, row, {"ParameterIdentifier", p.id}, {"ParameterName", p.name})
}

@(private = "file")
pg_parameters :: proc(p: ^PG_Preset) -> jsondoc.Array {
	parameters := make(jsondoc.Array)
	for a in p.parameters {
		if a.optional && !a.used {
			continue
		}
		// GraphParameters.Set(name, int) forwards to the Float overload.
		kind := a.kind == "bool" ? "Bool" : "Float"
		def := pg_obj({"Identifier", a.id}, {"Type", kind}, {"Name", a.name},
			{strings.concatenate({"RuntimeDefault", kind}), a.initial}, {strings.concatenate({"Default", kind}), a.initial})
		if a.kind != "bool" {
			jsondoc.set(&def, "Min", pg_num(a.low))
			jsondoc.set(&def, "Max", pg_num(a.high))
		}
		append(&parameters, def)
	}
	return parameters
}

@(private = "file")
pg_graph :: proc(nodes: jsondoc.Array, kind := "") -> jsondoc.Object {
	graph := pg_obj({"Version", jsondoc.Number("1")}, {"nodes", nodes})
	if kind != "" {
		jsondoc.set(&graph, "Kind", kind)
	}
	return graph
}

@(private = "file")
pg_clip :: proc(b: ^PG_Builder, nodes: ^jsondoc.Array, slot: ^PG_Slot, loop: bool) -> jsondoc.Object {
	if slot == nil {
		return pg_node(b, nodes, "ZeroPoseNode", "Result", 0, 0)
	}
	clip := slot.clip
	data := pg_obj({"AnimationName", pg_resource(clip.id, clip.path)})
	if slot.additive {
		jsondoc.set(&data, "TimeOverride", jsondoc.Number("-1"))
		return pg_node(b, nodes, "AnimationPoseNode", "Result", 0, 0, {"FixedTime", jsondoc.Number("1")},
			{"DefaultVariationData", data}, {"Overrides", make(jsondoc.Array)})
	}
	jsondoc.set(&data, "SpeedMultiplier", jsondoc.Number("1"))
	jsondoc.set(&data, "StartSyncEventOffset", jsondoc.Number("0"))
	return pg_node(b, nodes, "AnimationClipNode", "Result", 0, 0, {"Loop", loop}, {"SampleRootMotion", false},
		{"DefaultVariationData", data}, {"Overrides", make(jsondoc.Array)})
}

@(private = "file")
pg_pose :: proc(b: ^PG_Builder, nodes: ^jsondoc.Array, pose: PG_Pose, loop: bool, row := 0) -> jsondoc.Object {
	if len(pose.points) == 1 {
		return pg_clip(b, nodes, pose.points[0].slot, loop)
	}
	points := make(jsondoc.Array, 0, len(pose.points))
	for point in pose.points {
		branch := make(jsondoc.Array)
		clip := pg_clip(b, &branch, point.slot, loop)
		pg_node(b, &branch, "PoseResultNode", "", 1, 0, {"Pose", clip})
		name := point.slot == nil ? "Neutral" : point.slot.name
		entry := pg_obj({"Name", name}, {"Graph", pg_graph(branch)})
		if pose.y == nil {
			jsondoc.set(&entry, "Value", pg_num(point.x))
		} else {
			jsondoc.set(&entry, "Position", fmt.aprintf("%s,%s", string(pg_num(point.x)), string(pg_num(point.y))))
		}
		append(&points, entry)
	}
	x := pg_input(b, nodes, pose.x, row)
	if pose.y == nil {
		return pg_node(b, nodes, "Blend1DNode", "Result", 1, row, {"Parameter", x}, {"Points", points}, {"Loop", loop})
	}
	y := pg_input(b, nodes, pose.y, row+1)
	return pg_node(b, nodes, "Blend2DNode", "Result", 1, row, {"X", x}, {"Y", y}, {"Points", points}, {"Loop", loop})
}

@(private = "file")
PG_Machine :: struct {
	builder: ^PG_Builder,
	states, conduits: jsondoc.Array,
	names: map[string]bool,
}

// An Off state contributes no pose, but the machine keeps evaluating. This
// leaves the locomotion clock running under actions and during re-arming.
@(private = "file")
pg_state :: proc(m: ^PG_Machine, name: string, pose: PG_Pose, loop: bool) -> string {
	id := name
	for n := 2; (id in m.names); n += 1 {
		id = fmt.aprintf("%s %d", name, n)
	}
	m.names[id] = true
	nodes := make(jsondoc.Array)
	off := len(pose.points) == 0
	if !off {
		result := pg_pose(m.builder, &nodes, pose, loop)
		pg_node(m.builder, &nodes, "PoseResultNode", "", 2, 0, {"Pose", result})
	} else {
		pg_node(m.builder, &nodes, "PoseResultNode", "", 2, 0)
	}
	i := len(m.states)
	state := pg_obj({"Name", id}, {"Type", string(off ? "Off" : "BlendTree")}, {"Position", pg_position(i%5, i/5)},
		{"Events", make(jsondoc.Array)}, {"TimedEvents", make(jsondoc.Array)}, {"TransitionOrder", make(jsondoc.Array)}, {"Graph", pg_graph(nodes)})
	append(&m.states, state)
	return id
}

@(private = "file")
PG_When :: enum {Active, Inactive, Pulse, Active_Or_Pulse, Complete}

// StateCompletedConditionNode is scoped to a conduit. A global transition
// cannot see its source clip or time its blend to the end of that clip.
@(private = "file")
pg_route :: proc(m: ^PG_Machine, from, to: string, s: ^PG_State, trigger: PG_When) {
	b := m.builder
	nodes := make(jsondoc.Array)
	condition: jsondoc.Object
	switch trigger {
	case .Complete:
		condition = pg_node(b, &nodes, "StateCompletedConditionNode", "Result", 0, 0, {"AtClipEnd", false})
	case .Pulse:
		condition = pg_input(b, &nodes, s.pulse, 0)
	case .Active, .Inactive, .Active_Or_Pulse:
		condition = pg_input(b, &nodes, s.parameter, 0)
		invert := trigger == .Inactive
		if s.parameter.kind == "bool" {
			invert = invert == s.value.(bool)
		} else {
			condition = pg_node(b, &nodes, "FloatComparisonNode", "Result", 1, 0, {"Value", condition},
				{"Comparison", string("NearEqual")}, {"ComparisonValue", s.value}, {"Epsilon", jsondoc.Number("0")})
		}
		if invert {
			condition = pg_node(b, &nodes, "NotNode", "Result", 2, 0, {"Value", condition})
		}
		if trigger == .Active_Or_Pulse {
			pulse := pg_input(b, &nodes, s.pulse, 1)
			condition = pg_node(b, &nodes, "OrNode", "Result", 3, 0, {"A", condition}, {"B", pulse})
		}
	}
	pg_node(b, &nodes, "TransitionNode", "", 4, 0, {"Condition", condition},
		{"TransitionName", fmt.aprintf("%s to %s", from, to)}, {"Duration", jsondoc.Number("0.1")},
		{"TimeMatch", string("None")}, {"BlendWeightEasing", string("OutCubic")}, {"RootMotionBlend", string("Blend")}, {"CanBeForced", true})
	append(&m.conduits, pg_obj({"From", from}, {"To", to}, {"Graph", pg_graph(nodes, "TransitionConduit")}))
}

@(private = "file")
pg_single :: proc(slot: ^PG_Slot) -> PG_Pose {
	if !pg_available(slot) {
		return {}
	}
	points := make([]PG_Point, 1)
	points[0].slot = slot
	return {points = points}
}

@(private = "file")
pg_mode :: proc(m: ^PG_Machine, s: ^PG_State, off: string) {
	if s.once {
		action := pg_state(m, s.name, s.pose, false)
		release := pg_state(m, strings.concatenate({"After ", s.name}), {}, false)
		pg_route(m, off, action, s, .Active)
		pg_route(m, action, release, s, .Complete)
		pg_route(m, release, off, s, .Inactive)
		return
	}

	// A pulse can start an approach while a sustained condition holds its
	// loop. Entering without a pulse (e.g. walking off a ledge) skips takeoff.
	enter, next, exit := pg_available(s.enter), pg_available(s.next), pg_available(s.exit)
	pose := s.pose
	if len(pose.points) == 0 && next {
		pose, next = pg_single(s.next), false
	}
	main := pg_state(m, s.name, pose, !next)
	tail := main
	if next {
		tail = pg_state(m, s.next.name, pg_single(s.next), true)
	}
	if enter {
		start := pg_state(m, s.enter.name, pg_single(s.enter), false)
		pg_route(m, off, start, s, s.pulse == nil ? PG_When.Active : PG_When.Pulse)
		pg_route(m, start, main, s, .Complete)
		if s.pulse != nil {
			pg_route(m, off, tail, s, .Active)
		}
	} else {
		pg_route(m, off, main, s, s.pulse == nil ? PG_When.Active : PG_When.Active_Or_Pulse)
	}
	out := off
	if exit {
		out = pg_state(m, s.exit.name, pg_single(s.exit), false)
		pg_route(m, out, off, s, .Complete)
	}
	pg_route(m, main, out, s, .Inactive)
	if next {
		pg_route(m, main, tail, s, .Complete)
		pg_route(m, tail, out, s, .Inactive)
	}
}

// Consecutive alternatives controlled by the same parameter share a machine.
// Independent modes stack in declaration order (later overlays take priority).
@(private = "file")
pg_modes :: proc(b: ^PG_Builder, nodes, layers: ^jsondoc.Array, states: []PG_State) -> string {
	for first := 0; first < len(states); {
		end := first+1
		for end < len(states) && states[end].parameter == states[first].parameter {
			end += 1
		}
		m := PG_Machine{builder = b, names = make(map[string]bool)}
		off := pg_state(&m, "Off", {}, false)
		for &s in states[first:end] {
			pg_mode(&m, &s, off)
		}
		if len(m.states) > ANIMGRAPH2_MAX_STATES {
			return fmt.aprintf("Parameter '%s' needs more than %d graph states.", states[first].parameter.name, ANIMGRAPH2_MAX_STATES)
		}
		row := 2 + len(layers^)*2
		machine := pg_node(b, nodes, "StateMachineNode", "Result", 1, row, {"States", m.states}, {"Conduits", m.conduits}, {"DefaultState", off})
		layer := pg_node(b, nodes, "StateMachineLayerNode", "Layer", 2, row, {"StateMachine", machine},
			{"BlendMode", string("Overlay")}, {"IsSynchronized", false}, {"IgnoreEvents", false})
		append(layers, layer)
		first = end
	}
	return ""
}

@(private = "file")
pg_additive :: proc(b: ^PG_Builder, nodes, layers: ^jsondoc.Array, l: PG_Layer) {
	negative, positive := pg_available(l.negative), pg_available(l.positive)
	if !negative && !positive {
		return
	}
	points: [3]PG_Point
	points[0] = {slot = l.negative, x = l.parameter.low}
	points[2] = {slot = l.positive, x = l.parameter.high}
	start, end := negative ? 0 : 1, positive ? 3 : 2
	pose := PG_Pose{x = l.parameter, points = points[start:end]}
	row := 2 + len(layers^)*2
	input := pg_pose(b, nodes, pose, false, row)
	layer := pg_node(b, nodes, "LocalLayerNode", "Layer", 2, row, {"Input", input},
		{"BlendMode", string("Additive")}, {"IsSynchronized", false}, {"IgnoreEvents", true})
	append(layers, layer)
}

// Build an editable .ag. Additives are the matched .anim paths that must be
// imported relative to the skeleton, not another copy of the base pose.
build_preset_graph :: proc(preset: string, model_id, model_path, skeleton_id, skeleton_path: string, clips: []Preset_Graph_Clip, slots: []string, allocator := context.allocator) -> (text: string, notes, additives: []string, error: string) {
	context.allocator = context.temp_allocator
	if !strings.has_suffix(strings.to_lower(model_path), ".vmdl") || !strings.has_suffix(strings.to_lower(skeleton_path), ".skel") {
		return "", nil, nil, "A graph requires a .vmdl model and a .skel skeleton."
	}
	p, read_error := pg_read(preset)
	if read_error != "" {
		return "", nil, nil, strings.clone(read_error, allocator)
	}
	paths, bind_error := pg_bind(&p, clips, slots)
	if bind_error != "" {
		return "", nil, nil, strings.clone(bind_error, allocator)
	}
	pg_resolve_pose(&p, &p.base)
	if len(p.base.points) == 0 {
		return "", nil, nil, "No clip matches the graph's base pose."
	}
	count := 0
	for &s in p.states {
		pg_resolve_pose(&p, &s.pose)
		if len(s.pose.points) > 0 || pg_available(s.enter) || pg_available(s.next) || pg_available(s.exit) {
			p.states[count] = s
			count += 1
		}
	}
	b := PG_Builder{seed = model_path}
	for &a in p.parameters {
		a.id = pg_id(&b)
	}
	nodes, layers := make(jsondoc.Array), make(jsondoc.Array)
	pose := pg_pose(&b, &nodes, p.base, true)
	if err := pg_modes(&b, &nodes, &layers, p.states[:count]); err != "" {
		return "", nil, nil, strings.clone(err, allocator)
	}
	for layer in p.layers {
		pg_additive(&b, &nodes, &layers, layer)
	}
	if len(layers) > 0 {
		pose = pg_node(&b, &nodes, "LayerBlendNode", "Result", 3, 0, {"Base", pose}, {"Layers", layers}, {"OnlySampleBaseRootMotion", true})
	}
	pg_node(&b, &nodes, "PoseResultNode", "", 4, 0, {"Pose", pose})
	graph := pg_graph(nodes)
	jsondoc.set(&graph, "Model", pg_resource(model_id, model_path))
	jsondoc.set(&graph, "Skeleton", pg_resource(skeleton_id, skeleton_path))
	jsondoc.set(&graph, "parameters", pg_parameters(&p))
	jsondoc.set(&graph, "virtualParameters", make(jsondoc.Array))
	jsondoc.set(&graph, "variations", make(jsondoc.Array))
	text = jsondoc.to_string(graph, allocator)
	notes = make([]string, len(p.notes), allocator)
	for n, i in p.notes {
		notes[i] = strings.clone(n, allocator)
	}
	additives = make([]string, len(paths), allocator)
	for path, i in paths {
		additives[i] = strings.clone(path, allocator)
	}
	return
}
