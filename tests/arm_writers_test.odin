package tests

// The Arm Retargeter's writers: the AnimGraph1 hands and weapon graphs read
// back, converted to AnimGraph2 and read back, bone renames and the grip IK in
// both systems; the hands model's AnimationList rules (VmdlSetupService);
// the weapon and arm skeletons combined into one owner skeleton, a model
// source rested at its compiled bind; keyed clip names s&box compiles; and the
// JSON API's refusals.

import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

import "../src/adapters"
import "../src/domain"
import "../src/formats/kv3"
import "../src/formats/vmdl"
import "../src/jsondoc"
import "../src/usecases"

// ---- helpers -----------------------------------------------------------------------------------

// Every node value of an AnimGraph1 graph, by id.
@(private = "file")
graph1_nodes :: proc(doc: ^kv3.Document) -> map[i64]^kv3.Node {
	out := make(map[i64]^kv3.Node, 16, context.temp_allocator)
	for &entry in kv3.member(kv3.member(&doc.root, "m_nodeManager"), "m_nodes").items {
		out[kv3.integer_of(kv3.member(&entry, "key"), "m_id")] = kv3.member(&entry, "value")
	}
	return out
}

@(private = "file")
graph1_of_class :: proc(doc: ^kv3.Document, class: string) -> []^kv3.Node {
	out := make([dynamic]^kv3.Node, context.temp_allocator)
	for _, n in graph1_nodes(doc) {
		if kv3.text_of(n, "_class") == class {
			append(&out, n)
		}
	}
	return out[:]
}

// The id of the node a connection plays.
@(private = "file")
graph1_input :: proc(n: ^kv3.Node) -> i64 {
	return kv3.integer_of(kv3.member(kv3.member(n, "m_inputConnection"), "m_nodeID"), "m_id")
}

@(private = "file")
j_text :: proc(o: jsondoc.Object, key: string) -> string {
	v, _ := jsondoc.get(o, key)
	s, _ := v.(string)
	return s
}

@(private = "file")
j_object :: proc(o: jsondoc.Object, key: string) -> jsondoc.Object {
	v, _ := jsondoc.get(o, key)
	return v.(jsondoc.Object) or_else nil
}

@(private = "file")
j_array :: proc(o: jsondoc.Object, key: string) -> jsondoc.Array {
	v, _ := jsondoc.get(o, key)
	return v.(jsondoc.Array) or_else nil
}

// The node of an AnimGraph2 node list with this identifier.
@(private = "file")
j_by_id :: proc(nodes: jsondoc.Array, id: string) -> jsondoc.Object {
	for n in nodes {
		if o, ok := n.(jsondoc.Object); ok && j_text(o, "Identifier") == id {
			return o
		}
	}
	return nil
}

@(private = "file")
j_of_class :: proc(nodes: jsondoc.Array, class: string) -> []jsondoc.Object {
	out := make([dynamic]jsondoc.Object, context.temp_allocator)
	for n in nodes {
		if o, ok := n.(jsondoc.Object); ok && j_text(o, "_class") == class {
			append(&out, o)
		}
	}
	return out[:]
}

WEAPON_MODEL :: "models/armret/weapon/animation.vmdl"

@(private = "file")
weapon_clips :: proc() -> []vmdl.Weapon_Graph_Clip {
	@(static) clips := [?]vmdl.Weapon_Graph_Clip{{0, "hr_idle"}, {1, "hr_fire"}, {2, "hr_reload"}, {4, "hr_deploy"}}
	return clips[:]
}

@(private = "file")
weapon_resources :: proc() -> map[string]vmdl.Graph_Resource {
	clips := make(map[string]vmdl.Graph_Resource, 8, context.temp_allocator)
	for c in weapon_clips() {
		clips[c.sequence] = {strings.concatenate({"id-", c.sequence}, context.temp_allocator), strings.concatenate({"models/armret/weapon/", c.sequence, ".anim"}, context.temp_allocator)}
	}
	return clips
}

// ---- AnimGraph1 -------------------------------------------------------------------------------

// The hands graph plays one looping sequence, previews the model and reads
// back as it was written.
@(test)
arm_hand_graph1_round_trips :: proc(t: ^testing.T) {
	// The graph and tree editors allocate in place: everything goes with the test.
	context.allocator = context.temp_allocator
	text := vmdl.write_hand_graph1("Idle_retargeted", "models/armret/hands.vmdl", context.temp_allocator)
	doc, e := kv3.parse_document(text, context.temp_allocator)
	testing.expect_value(t, e, "")
	roots := graph1_of_class(&doc, "CRootAnimNode")
	sequences := graph1_of_class(&doc, "CSequenceAnimNode")
	if !testing.expect_value(t, len(roots), 1) || !testing.expect_value(t, len(sequences), 1) {
		return
	}
	testing.expect_value(t, kv3.text_of(sequences[0], "m_sequenceName"), "Idle_retargeted")
	testing.expect(t, kv3.bool_of(sequences[0], "m_bLoop"))
	testing.expect_value(t, graph1_input(roots[0]), kv3.integer_of(kv3.member(sequences[0], "m_nNodeID"), "m_id"))
	previews := kv3.items_of(&doc.root, "m_previewModels")
	testing.expect(t, len(previews) == 1 && previews[0].text == "models/armret/hands.vmdl")
	again := kv3.write_document(doc, allocator = context.temp_allocator)
	testing.expect_value(t, again, text)
}

// The weapon graph: the six b_* parameters (attack, reload and deploy reset
// themselves), a state per action it has, Deploy first when there is one,
// only Idle looping, actions back to Idle when finished, reload without an
// empty check when there is no ReloadEmpty; no graph without an Idle.
@(test)
arm_weapon_graph1_round_trips :: proc(t: ^testing.T) {
	// The graph and tree editors allocate in place: everything goes with the test.
	context.allocator = context.temp_allocator
	text, e := vmdl.write_weapon_graph1(WEAPON_MODEL, weapon_clips(), context.temp_allocator)
	if !testing.expect_value(t, e, "") {
		return
	}
	doc, parse_error := kv3.parse_document(text, context.temp_allocator)
	testing.expect_value(t, parse_error, "")
	testing.expect_value(t, kv3.write_document(doc, allocator = context.temp_allocator), text)
	parameters := kv3.items_of(kv3.member(&doc.root, "m_pParameterList"), "m_Parameters")
	if !testing.expect_value(t, len(parameters), len(vmdl.WEAPON_PARAMETERS)) {
		return
	}
	parameter_ids := make(map[i64]string, 8, context.temp_allocator)
	for &p, i in parameters {
		name := kv3.text_of(&p, "m_name")
		testing.expect_value(t, name, vmdl.WEAPON_PARAMETERS[i])
		testing.expect_value(t, kv3.text_of(&p, "_class"), "CBoolAnimParameter")
		testing.expect_value(t, kv3.bool_of(&p, "m_bAutoReset"), name == "b_attack" || name == "b_reload" || name == "b_deploy")
		parameter_ids[kv3.integer_of(kv3.member(&p, "m_id"), "m_id")] = name
	}
	machines := graph1_of_class(&doc, "CStateMachineAnimNode")
	roots := graph1_of_class(&doc, "CRootAnimNode")
	if !testing.expect_value(t, len(machines), 1) || !testing.expect_value(t, len(roots), 1) {
		return
	}
	testing.expect_value(t, graph1_input(roots[0]), kv3.integer_of(kv3.member(machines[0], "m_nNodeID"), "m_id"))
	nodes := graph1_nodes(&doc)
	states := kv3.items_of(machines[0], "m_states")
	if !testing.expect_value(t, len(states), 4) {
		return
	}
	state_names := make(map[i64]string, 8, context.temp_allocator)
	for &s in states {
		state_names[kv3.integer_of(kv3.member(&s, "m_stateID"), "m_id")] = kv3.text_of(&s, "m_name")
	}
	want_sequence := make(map[string]string, 4, context.temp_allocator)
	want_sequence["Idle"] = "hr_idle"
	want_sequence["Fire"] = "hr_fire"
	want_sequence["Reload"] = "hr_reload"
	want_sequence["Deploy"] = "hr_deploy"
	// Each state's transitions as "Dest:cond,cond".
	Transition :: struct {
		to:         string,
		conditions: string,
	}
	starts := 0
	for &s in states {
		name := kv3.text_of(&s, "m_name")
		played := nodes[graph1_input(&s)]
		testing.expectf(t, played != nil && kv3.text_of(played, "m_sequenceName") == want_sequence[name], "state %s plays %v", name, kv3.text_of(played, "m_sequenceName"))
		testing.expect_value(t, kv3.bool_of(played, "m_bLoop"), name == "Idle")
		if kv3.bool_of(&s, "m_bIsStartState") {
			starts += 1
			testing.expect_value(t, name, "Deploy")
		}
		transitions := make([dynamic]Transition, context.temp_allocator)
		for &tr in kv3.items_of(&s, "m_transitions") {
			conditions := make([dynamic]string, context.temp_allocator)
			for &c in kv3.items_of(&tr, "m_conditions") {
				switch kv3.text_of(&c, "_class") {
				case "CFinishedCondition":
					append(&conditions, "finished")
				case "CParameterAnimCondition":
					value := kv3.bool_of(kv3.member(&c, "m_comparisonValue"), "m_data")
					append(&conditions, strings.concatenate({value ? "" : "!", parameter_ids[kv3.integer_of(kv3.member(&c, "m_paramID"), "m_id")]}, context.temp_allocator))
				}
			}
			append(&transitions, Transition{state_names[kv3.integer_of(kv3.member(&tr, "m_destState"), "m_id")], strings.join(conditions[:], ",", context.temp_allocator)})
		}
		want: []Transition
		switch name {
		case "Idle":
			want = {{"Reload", "b_reload"}, {"Fire", "b_attack"}, {"Deploy", "b_deploy"}}
		case "Fire":
			want = {{"Reload", "b_reload"}, {"Fire", "b_attack"}, {"Deploy", "b_deploy"}, {"Idle", "finished"}}
		case "Reload":
			want = {{"Idle", "finished"}}
		case "Deploy":
			want = {{"Idle", "b_deploy_skip"}, {"Idle", "finished"}}
		}
		testing.expectf(t, len(transitions) == len(want), "%s: transitions %v, want %v", name, transitions[:], want)
		for w, i in want {
			if i < len(transitions) {
				testing.expectf(t, transitions[i] == w, "%s transition %d: %v, want %v", name, i, transitions[i], w)
			}
		}
	}
	testing.expect_value(t, starts, 1)

	// ReloadEmpty splits reload on b_empty; Holster leaves on !b_holster.
	full, full_error := vmdl.write_weapon_graph1(WEAPON_MODEL, {{0, "i"}, {2, "r"}, {3, "re"}, {5, "h"}}, context.temp_allocator)
	testing.expect_value(t, full_error, "")
	testing.expect(t, strings.contains(full, `m_name = "ReloadEmpty"`))
	full_doc, _ := kv3.parse_document(full, context.temp_allocator)
	for &s in kv3.items_of(graph1_of_class(&full_doc, "CStateMachineAnimNode")[0], "m_states") {
		if kv3.text_of(&s, "m_name") == "Idle" {
			testing.expect(t, kv3.bool_of(&s, "m_bIsStartState"))
			testing.expect_value(t, len(kv3.items_of(&s, "m_transitions")), 3)
			first := kv3.items_of(&s, "m_transitions")[1]
			testing.expect_value(t, len(kv3.items_of(&first, "m_conditions")), 2)
		}
	}

	_, no_idle := vmdl.write_weapon_graph1(WEAPON_MODEL, {{1, "hr_fire"}}, context.temp_allocator)
	testing.expect_value(t, no_idle, "A weapon graph requires an idle sequence.")
	_, unnamed := vmdl.write_weapon_graph1(WEAPON_MODEL, {{0, " "}}, context.temp_allocator)
	testing.expect(t, unnamed != "")
}

// ---- AnimGraph2 -------------------------------------------------------------------------------

// The weapon graph as AnimGraph2: the same parameters, a state machine with
// the same states, default state and transitions (less Fire's refire, which
// AnimGraph2 cannot hold), each clip a {Id, Path}
// reference to its .anim; the conversion is deterministic.
@(test)
arm_weapon_graph2_round_trips :: proc(t: ^testing.T) {
	// The graph and tree editors allocate in place: everything goes with the test.
	context.allocator = context.temp_allocator
	graph1, _ := vmdl.write_weapon_graph1(WEAPON_MODEL, weapon_clips(), context.temp_allocator)
	model := vmdl.Graph_Resource{"model-id", WEAPON_MODEL}
	skeleton := vmdl.Graph_Resource{"skel-id", "models/armret/weapon/skeleton.skel"}
	clips := weapon_resources()
	text, e := vmdl.write_graph2_from_graph1(graph1, model, skeleton, clips, context.temp_allocator)
	if !testing.expect_value(t, e, "") {
		return
	}
	again, _ := vmdl.write_graph2_from_graph1(graph1, model, skeleton, clips, context.temp_allocator)
	testing.expect_value(t, again, text)
	value, parse_error, ok := jsondoc.parse(text, context.temp_allocator)
	if !testing.expectf(t, ok, "%s", parse_error) {
		return
	}
	root := value.(jsondoc.Object)
	testing.expect_value(t, j_text(j_object(root, "Model"), "Path"), WEAPON_MODEL)
	testing.expect_value(t, j_text(j_object(root, "Model"), "Id"), "model-id")
	testing.expect_value(t, j_text(j_object(root, "Skeleton"), "Id"), "skel-id")
	parameters := j_array(root, "parameters")
	if !testing.expect_value(t, len(parameters), len(vmdl.WEAPON_PARAMETERS)) {
		return
	}
	parameter_ids := make(map[string]string, 8, context.temp_allocator)
	for p, i in parameters {
		o := p.(jsondoc.Object)
		testing.expect_value(t, j_text(o, "Name"), vmdl.WEAPON_PARAMETERS[i])
		testing.expect_value(t, j_text(o, "Type"), "Bool")
		parameter_ids[j_text(o, "Identifier")] = j_text(o, "Name")
	}
	nodes := j_array(root, "nodes")
	results := j_of_class(nodes, "PoseResultNode")
	machines := j_of_class(nodes, "StateMachineNode")
	if !testing.expect_value(t, len(results), 1) || !testing.expect_value(t, len(machines), 1) {
		return
	}
	testing.expect_value(t, j_text(j_object(results[0], "Pose"), "Identifier"), j_text(machines[0], "Identifier"))
	machine := machines[0]
	testing.expect_value(t, j_text(machine, "DefaultState"), "Deploy")
	states := j_array(machine, "States")
	if !testing.expect_value(t, len(states), 4) {
		return
	}
	for s in states {
		state := s.(jsondoc.Object)
		name := j_text(state, "Name")
		graph := j_array(j_object(state, "Graph"), "nodes")
		clip_nodes := j_of_class(graph, "AnimationClipNode")
		if !testing.expectf(t, len(clip_nodes) == 1, "state %s has %d clips", name, len(clip_nodes)) {
			continue
		}
		reference := j_object(j_object(clip_nodes[0], "DefaultVariationData"), "AnimationName")
		sequence := strings.concatenate({"hr_", strings.to_lower(name, context.temp_allocator)}, context.temp_allocator)
		testing.expect_value(t, j_text(reference, "Path"), clips[sequence].path)
		testing.expect_value(t, j_text(reference, "Id"), clips[sequence].id)
		loop, _ := jsondoc.get(clip_nodes[0], "Loop")
		testing.expect_value(t, loop.(bool), name == "Idle")
		result := j_of_class(graph, "PoseResultNode")
		testing.expect(t, len(result) == 1 && j_text(j_object(result[0], "Pose"), "Identifier") == j_text(clip_nodes[0], "Identifier"))
	}
	// Conduits: one per (from, to); Idle to Reload on b_reload alone, Fire to
	// Idle when the state completes, Deploy to Idle by both.
	Want :: struct {
		from, to: string,
		classes:  string,
	}
	conduits := j_array(machine, "Conduits")
	found := make(map[string]string, 16, context.temp_allocator)
	for c in conduits {
		o := c.(jsondoc.Object)
		inner := j_array(j_object(o, "Graph"), "nodes")
		testing.expect_value(t, j_text(j_object(o, "Graph"), "Kind"), "TransitionConduit")
		parts := make([dynamic]string, context.temp_allocator)
		for transition in j_of_class(inner, "TransitionNode") {
			condition := j_by_id(inner, j_text(j_object(transition, "Condition"), "Identifier"))
			switch j_text(condition, "_class") {
			case "BoolParameterNode":
				name := parameter_ids[j_text(condition, "ParameterIdentifier")]
				testing.expect_value(t, j_text(condition, "ParameterName"), name)
				append(&parts, name)
			case "StateCompletedConditionNode":
				append(&parts, "completed")
			case:
				append(&parts, j_text(condition, "_class"))
			}
		}
		found[strings.concatenate({j_text(o, "From"), ">", j_text(o, "To")}, context.temp_allocator)] = strings.join(parts[:], ",", context.temp_allocator)
	}
	for w in ([]Want{{"Idle", "Reload", "b_reload"}, {"Idle", "Fire", "b_attack"}, {"Fire", "Idle", "completed"}, {"Deploy", "Idle", "b_deploy_skip,completed"}, {"Reload", "Idle", "completed"}}) {
		got, has := found[strings.concatenate({w.from, ">", w.to}, context.temp_allocator)]
		testing.expectf(t, has && got == w.classes, "%s to %s: %q, want %q", w.from, w.to, got, w.classes)
	}
	// AnimGraph2 refuses a state's transition to itself: Fire's refire is left out.
	testing.expect(t, !("Fire>Fire" in found))
	testing.expect_value(t, len(found), 8)

	// A sequence without its .anim is refused, not written with a hole.
	missing := weapon_resources()
	delete_key(&missing, "hr_fire")
	_, missing_error := vmdl.write_graph2_from_graph1(graph1, model, skeleton, missing, context.temp_allocator)
	testing.expect_value(t, missing_error, "Sequence 'hr_fire' has no AnimGraph2 animation (.anim).")

	// The hands graph converts to one looping clip under the result.
	hands := vmdl.write_hand_graph1("bindPose", "models/armret/hands.vmdl", context.temp_allocator)
	hand_clips := make(map[string]vmdl.Graph_Resource, 1, context.temp_allocator)
	hand_clips["bindPose"] = {"bind-id", "models/armret/hands_animations/bind.anim"}
	hand_text, hand_error := vmdl.write_graph2_from_graph1(hands, {"h", "models/armret/hands.vmdl"}, skeleton, hand_clips, context.temp_allocator)
	testing.expect_value(t, hand_error, "")
	hand_value, _, _ := jsondoc.parse(hand_text, context.temp_allocator)
	hand_nodes := j_array(hand_value.(jsondoc.Object), "nodes")
	hand_clip := j_of_class(hand_nodes, "AnimationClipNode")
	testing.expect(t, len(hand_clip) == 1 && j_text(j_object(j_object(hand_clip[0], "DefaultVariationData"), "AnimationName"), "Id") == "bind-id")
	testing.expect_value(t, len(j_array(hand_value.(jsondoc.Object), "parameters")), 0)
}

// ---- copied graphs: bone renames and the grip IK ------------------------------------------------

// AnimGraph1: grip IK goes between the root and what it played, chained, and
// reads back; renames reach the IK targets.
@(test)
arm_graph1_grip_ik_and_renames :: proc(t: ^testing.T) {
	// The graph and tree editors allocate in place: everything goes with the test.
	context.allocator = context.temp_allocator
	text, _ := vmdl.write_weapon_graph1(WEAPON_MODEL, weapon_clips(), context.temp_allocator)
	doc, _ := kv3.parse_document(text, context.temp_allocator)
	played := graph1_input(graph1_of_class(&doc, "CRootAnimNode")[0])
	chains := []vmdl.Owner_Ik_Chain{{"arm_L", {"arm_upper_L", "arm_lower_L", "hand_L"}, "hr_grip_L"}, {"arm_R", {"arm_upper_R", "arm_lower_R", "hand_R"}, "hr_grip_R"}}
	testing.expect_value(t, vmdl.append_ik_graph1(&doc, chains), "")
	written := kv3.write_document(doc, allocator = context.temp_allocator)
	back, e := kv3.parse_document(written, context.temp_allocator)
	testing.expect_value(t, e, "")
	names, targets := vmdl.graph1_ik_targets(&back, context.temp_allocator)
	testing.expect(t, len(names) == 2 && names[0] == "arm_L" && names[1] == "arm_R")
	testing.expect(t, len(targets) == 2 && targets[0] == "hr_grip_L" && targets[1] == "hr_grip_R")
	// Root -> arm_R's node -> arm_L's node -> the state machine.
	nodes := graph1_nodes(&back)
	at := graph1_input(graph1_of_class(&back, "CRootAnimNode")[0])
	order := make([dynamic]string, context.temp_allocator)
	for steps := 0; steps < 4 && at != played; steps += 1 {
		n := nodes[at]
		if n == nil || kv3.text_of(n, "_class") != "CSolveIKChainAnimNode" {
			break
		}
		append(&order, kv3.text_of(&kv3.items_of(n, "m_IkChains")[0], "m_IkChain"))
		at = graph1_input(n)
	}
	testing.expectf(t, at == played && len(order) == 2 && order[0] == "arm_R" && order[1] == "arm_L", "IK chain order %v ends at %d, want %d", order[:], at, played)

	renames := make(map[string]string, 2, context.temp_allocator)
	renames["hr_grip_L"] = "grip_left"
	renames["Idle"] = "never a bone"
	count := vmdl.rename_bones_graph1(&back, renames)
	_, renamed := vmdl.graph1_ik_targets(&back, context.temp_allocator)
	testing.expect_value(t, renamed[0], "grip_left")
	testing.expect_value(t, renamed[1], "hr_grip_R")
	// State names are strings too; the rename table is for bones, so callers
	// only pass bone names. Count what changed so the table can be checked.
	testing.expect(t, count >= 1)
}

// AnimGraph2: the grip IK reads back as (effector, target) pairs, the result
// shows the last IK, renames reach effectors, and resources are repointed.
@(test)
arm_graph2_grip_ik_and_renames :: proc(t: ^testing.T) {
	// The graph and tree editors allocate in place: everything goes with the test.
	context.allocator = context.temp_allocator
	graph1, _ := vmdl.write_weapon_graph1(WEAPON_MODEL, weapon_clips(), context.temp_allocator)
	text, _ := vmdl.write_graph2_from_graph1(graph1, {"m", WEAPON_MODEL}, {"s", "models/armret/weapon/skeleton.skel"}, weapon_resources(), context.temp_allocator)
	value, _, _ := jsondoc.parse(text, context.temp_allocator)
	pairs := []vmdl.Graph2_Ik{{"hand_L", "hr_grip_L"}, {"hand_R", "hr_grip_R"}}
	testing.expect_value(t, vmdl.append_two_bone_ik_graph2(&value, pairs, "seed"), "")
	back, parse_error, ok := jsondoc.parse(jsondoc.to_string(value, context.temp_allocator), context.temp_allocator)
	if !testing.expectf(t, ok, "%s", parse_error) {
		return
	}
	read := vmdl.graph2_ik(back, context.temp_allocator)
	testing.expect(t, len(read) == 2 && read[0] == pairs[0] && read[1] == pairs[1])
	nodes := j_array(back.(jsondoc.Object), "nodes")
	result := j_of_class(nodes, "PoseResultNode")[0]
	last := j_by_id(nodes, j_text(j_object(result, "Pose"), "Identifier"))
	testing.expect_value(t, j_text(last, "_class"), "TwoBoneIKNode")
	first := j_by_id(nodes, j_text(j_object(last, "Input"), "Identifier"))
	testing.expect_value(t, j_text(first, "_class"), "TwoBoneIKNode")
	machine := j_by_id(nodes, j_text(j_object(first, "Input"), "Identifier"))
	testing.expect_value(t, j_text(machine, "_class"), "StateMachineNode")

	renames := make(map[string]string, 2, context.temp_allocator)
	renames["hand_L"] = "Hand_Left"
	renames["hr_grip_R"] = "grip_right"
	testing.expect_value(t, vmdl.rename_bones_graph2(&back, renames), 2)
	renamed := vmdl.graph2_ik(back, context.temp_allocator)
	testing.expect(t, len(renamed) == 2 && renamed[0] == vmdl.Graph2_Ik{"Hand_Left", "hr_grip_L"} && renamed[1] == vmdl.Graph2_Ik{"hand_R", "grip_right"})

	paths := make(map[string]vmdl.Graph_Resource, 2, context.temp_allocator)
	paths["models/armret/weapon/hr_fire.anim"] = {"new-fire", "models/armret/owner/hr_fire.anim"}
	testing.expect_value(t, vmdl.repoint_resources_graph2(&back, paths), 1)
	testing.expect(t, strings.contains(jsondoc.to_string(back, context.temp_allocator), `"models/armret/owner/hr_fire.anim"`))
}

// ---- the hands model ----------------------------------------------------------------------------

HANDS_VMDL :: `<!-- kv3 encoding:text:version{e21c7f3c-8a33-41c5-9977-a76d3a32aa0d} format:modeldoc30:version{8c2d7a91-9c42-4bf0-883a-5a3b1762d4f1} -->
{
	rootNode =
	{
		_class = "RootNode"
		children =
		[
			{
				_class = "AnimationList"
				children =
				[
					{
						_class = "AnimFile"
						name = "Idle"
						source_filename = "models/authored/idle.dmx"
						looping = true
					},
				]
			},
		]
		model_archetype = ""
	}
}
`

@(private = "file")
hand_options :: proc() -> vmdl.Vmdl_Setup_Options {
	return {model_path = "models/armret/hands.vmdl", bind_source = "models/armret/hands_animations/bind.dmx", auto_graph = true}
}

@(private = "file")
hand_entries :: proc() -> []vmdl.Hand_Anim_Entry {
	entries := [?]vmdl.Hand_Anim_Entry{{"Idle", "models/armret/hands_animations/idle.dmx", true}, {"Fire_delta", "models/armret/hands_animations/fire.dmx", false}}
	return slice.clone(entries[:], context.temp_allocator)
}

// VmdlSetupService's rules: an authored sequence of the same name keeps its
// source and the new one is suffixed; a bind pose is added; the hands graph
// plays the looping idle and is assigned only to a model without a graph and
// without weapon-compatible arms; running again changes nothing.
@(test)
arm_hands_model_rules :: proc(t: ^testing.T) {
	// The graph and tree editors allocate in place: everything goes with the test.
	context.allocator = context.temp_allocator
	setup, e := vmdl.prepare_hand_vmdl(HANDS_VMDL, hand_entries(), hand_options(), context.temp_allocator)
	if !testing.expect_value(t, e, "") {
		return
	}
	testing.expect(t, setup.changed && setup.bind_added)
	testing.expect_value(t, setup.bind_name, "bindPose")
	testing.expect(t, len(setup.animations) == 2)
	testing.expect_value(t, setup.animations[0].sequence, "Idle_retargeted")
	testing.expect_value(t, setup.animations[1].sequence, "Fire_delta")
	testing.expect_value(t, setup.initial, "Idle_retargeted")
	testing.expect_value(t, setup.graph_path, "models/armret/hands_hands.vanmgrph")
	testing.expect(t, strings.contains(setup.graph1, `m_sequenceName = "Idle_retargeted"`))
	root := kv3.member(&setup.doc.root, "rootNode")
	testing.expect_value(t, kv3.text_of(root, "anim_graph_name"), setup.graph_path)
	list: ^kv3.Node
	for &c in kv3.items_of(root, "children") {
		if kv3.text_of(&c, "_class") == "AnimationList" {
			list = &c
		}
	}
	sources := make(map[string]string, 8, context.temp_allocator)
	for &a in kv3.items_of(list, "children") {
		sources[kv3.text_of(&a, "name")] = kv3.text_of(&a, "source_filename")
	}
	testing.expect_value(t, sources["Idle"], "models/authored/idle.dmx")
	testing.expect_value(t, sources["Idle_retargeted"], "models/armret/hands_animations/idle.dmx")
	testing.expect_value(t, sources["bindPose"], "models/armret/hands_animations/bind.dmx")
	testing.expect_value(t, len(sources), 4)

	// Again on what was written: the same sequences, nothing changed.
	written := kv3.write_document(setup.doc, allocator = context.temp_allocator)
	second, second_error := vmdl.prepare_hand_vmdl(written, hand_entries(), hand_options(), context.temp_allocator)
	testing.expect_value(t, second_error, "")
	testing.expectf(t, !second.changed && !second.bind_added, "second run changed: %v", second.changes)
	testing.expect_value(t, second.animations[0].sequence, "Idle_retargeted")
	testing.expect_value(t, second.graph_path, "")

	// A looping change is an update, not a new sequence.
	flipped := hand_entries()
	flipped[1].looping = true
	third, _ := vmdl.prepare_hand_vmdl(written, flipped, hand_options(), context.temp_allocator)
	testing.expect(t, len(third.changes) == 1 && third.changes[0] == "Updated looping for 'Fire_delta'.")

	// Weapon-compatible arms bonemerge onto the weapon: no hands graph.
	options := hand_options()
	options.weapon_compatible = true
	compatible, _ := vmdl.prepare_hand_vmdl(HANDS_VMDL, hand_entries(), options, context.temp_allocator)
	testing.expect_value(t, compatible.graph_path, "")
	testing.expect_value(t, kv3.text_of(kv3.member(&compatible.doc.root, "rootNode"), "anim_graph_name"), "")

	// AnimGraph2: an .ag on animation_graph_name, the .skel beside the
	// skeleton DMX, a clip source per sequence.
	options = hand_options()
	options.graph2_skeleton = "models/armret/hands_animations/skeleton.dmx"
	graph2, graph2_error := vmdl.prepare_hand_vmdl(HANDS_VMDL, hand_entries(), options, context.temp_allocator)
	testing.expect_value(t, graph2_error, "")
	testing.expect(t, graph2.graph2)
	testing.expect_value(t, graph2.graph_path, "models/armret/hands_hands.ag")
	testing.expect_value(t, graph2.graph2_skel, "models/armret/hands_animations/skeleton.skel")
	testing.expect_value(t, graph2.graph2_clips["Idle_retargeted"], "models/armret/hands_animations/idle.dmx")
	testing.expect_value(t, kv3.text_of(kv3.member(&graph2.doc.root, "rootNode"), "animation_graph_name"), graph2.graph_path)

	// Without a looping idle the graph plays the bind pose.
	no_idle, _ := vmdl.prepare_hand_vmdl(HANDS_VMDL, {{"Reload", "models/armret/hands_animations/reload.dmx", false}}, hand_options(), context.temp_allocator)
	testing.expect_value(t, no_idle.initial, "bindPose")

	// A model with a graph keeps it.
	with_graph, _ := strings.replace(HANDS_VMDL, `model_archetype = ""`, `anim_graph_name = "animgraphs/mine.vanmgrph"`, 1, context.temp_allocator)
	kept, _ := vmdl.prepare_hand_vmdl(with_graph, hand_entries(), hand_options(), context.temp_allocator)
	testing.expect_value(t, kept.graph_path, "")
	testing.expect_value(t, kv3.text_of(kv3.member(&kept.doc.root, "rootNode"), "anim_graph_name"), "animgraphs/mine.vanmgrph")

	// Refusals.
	Refusal :: struct {
		text:    string,
		entries: []vmdl.Hand_Anim_Entry,
		want:    string,
	}
	two_lists, _ := strings.replace(HANDS_VMDL, `model_archetype = ""`, `children2 = 0`, 1, context.temp_allocator)
	two_lists, _ = strings.replace(two_lists, "\t\t\t},\n\t\t]\n\t\tchildren2", "\t\t\t},\n\t\t\t{\n\t\t\t\t_class = \"AnimationList\"\n\t\t\t\tchildren = [  ]\n\t\t\t},\n\t\t]\n\t\tchildren2", 1, context.temp_allocator)
	duplicate, _ := strings.replace(HANDS_VMDL, "\t\t\t\t\t},\n\t\t\t\t]", "\t\t\t\t\t},\n\t\t\t\t\t{\n\t\t\t\t\t\t_class = \"AnimFile\"\n\t\t\t\t\t\tname = \"IDLE\"\n\t\t\t\t\t\tsource_filename = \"a.dmx\"\n\t\t\t\t\t},\n\t\t\t\t]", 1, context.temp_allocator)
	refusals := []Refusal {
		{HANDS_VMDL, {{"Idle", "a/idle.dmx", true}, {"IDLE", "a/b.dmx", true}}, "The batch contains duplicate animation names."},
		{HANDS_VMDL, {{"BindPose", "a/idle.dmx", true}}, "The bind-pose name is reserved; rename the input animation."},
		{HANDS_VMDL, {{" ", "a/idle.dmx", true}}, "An animation has no name."},
		{HANDS_VMDL, {{"Idle", "../idle.dmx", true}}, "Expected an assets-relative .dmx path: ../idle.dmx"},
		{HANDS_VMDL, {{"Idle", "a/idle.fbx", true}}, "Expected an assets-relative .dmx path: a/idle.fbx"},
		{two_lists, hand_entries(), "VMDL has multiple AnimationLists; resolve this before setup."},
		{duplicate, hand_entries(), "VMDL contains duplicate sequence name 'IDLE'."},
		{"<!-- kv3 encoding:text:version{e21c7f3c-8a33-41c5-9977-a76d3a32aa0d} format:modeldoc30:version{8c2d7a91-9c42-4bf0-883a-5a3b1762d4f1} -->\n{\n\trootNode = { _class = \"Folder\" }\n}\n", hand_entries(), "VMDL has no ModelDoc RootNode."},
	}
	for r in refusals {
		_, got := vmdl.prepare_hand_vmdl(r.text, r.entries, hand_options(), context.temp_allocator)
		testing.expect_value(t, got, r.want)
	}
}

// The hands model wraps its target (or one mesh), scaled from centimetres to
// inches; a target fit's scale and half turn read back.
@(test)
arm_hands_model_document_fit :: proc(t: ^testing.T) {
	// The graph and tree editors allocate in place: everything goes with the test.
	context.allocator = context.temp_allocator
	doc := vmdl.hand_model_document({base_model = "models/first_person/first_person_arms.vmdl"}, context.temp_allocator)
	root := kv3.member(&doc.root, "rootNode")
	testing.expect_value(t, kv3.text_of(root, "base_model_name"), "models/first_person/first_person_arms.vmdl")
	scale, turn := vmdl.model_scale_and_turn(&doc)
	testing.expect(t, abs(scale - 1 / 2.54) < 1e-12 && !turn)
	vmdl.apply_target_fit(&doc, 2, true)
	back, e := kv3.parse_document(kv3.write_document(doc, allocator = context.temp_allocator), context.temp_allocator)
	testing.expect_value(t, e, "")
	scale, turn = vmdl.model_scale_and_turn(&back)
	testing.expect(t, abs(scale - 2 / 2.54) < 1e-12 && turn)

	mesh := vmdl.hand_model_document({mesh = "models/armret/hands.fbx", mesh_names = {"arms"}, remaps = {{"skin", "materials/skin.vmat"}}}, context.temp_allocator)
	text := kv3.write_document(mesh, allocator = context.temp_allocator)
	testing.expect(t, strings.contains(text, `filename = "models/armret/hands.fbx"`))
	testing.expect(t, strings.contains(text, `exclude_by_default = true`))
	testing.expect(t, strings.contains(text, `use_global_default = false`))
}

// ---- the combined owner skeleton ---------------------------------------------------------------

@(private = "file")
xf :: proc(x, y, z: f32, q: quaternion128 = 1) -> domain.Arm_XForm {
	return {{x, y, z}, q}
}

@(private = "file")
close_xf :: proc(a, b: domain.Arm_XForm) -> bool {
	return domain.arm_distance(a.pos, b.pos) < 1e-3 && domain.arm_angle_between_q(a.rot, b.rot) < 1e-3
}

Weapon_Fixture :: struct {
	source, target:         domain.Arm_Skeleton,
	source_map, target_map: domain.Hand_Mapping,
}

// A weapon (camera, weapon_root, its own right arm) and a target with a
// camera of its own, other arm bone names and hand_R in common.
@(private = "file")
weapon_fixture :: proc(extra_weapon_bone := "") -> (f: Weapon_Fixture) {
	names := make([dynamic]string, context.temp_allocator)
	parents := make([dynamic]string, context.temp_allocator)
	rests := make([dynamic]domain.Arm_XForm, context.temp_allocator)
	append(&names, "camera", "weapon_root", "arm_root", "upperarm_R", "forearm_R", "hand_R", "finger_index_0_R")
	append(&parents, "", "camera", "", "arm_root", "upperarm_R", "forearm_R", "hand_R")
	append(&rests, xf(0, 0, 0), xf(20, -4, -6), xf(0, -10, -10), xf(5, 0, 0), xf(25, 0, 0), xf(24, 0, 0), xf(8, 0, 1))
	if extra_weapon_bone != "" {
		append(&names, extra_weapon_bone)
		append(&parents, "weapon_root")
		append(&rests, xf(1, 1, 1))
	}
	e: string
	f.source, e = domain.arm_skeleton_make(names[:], parents[:], rests[:], context.temp_allocator)
	assert(e == "", e)
	turn := domain.arm_axis_angle({0, 0, 1}, 0.3)
	f.target, e = domain.arm_skeleton_make(
		{"camera", "arm_upper_R", "arm_lower_R", "hand_R", "index_R"},
		{"", "camera", "arm_upper_R", "arm_lower_R", "hand_R"},
		{xf(0, 0, 0), xf(2, -12, -12, turn), xf(28, 0, 0), xf(26, 0, 0), xf(9, 0, 1)},
		context.temp_allocator,
	)
	assert(e == "", e)
	bone :: proc(s: domain.Arm_Skeleton, name: string) -> int {return domain.arm_bone_index(s, name)}
	f.source_map.hands = make([]domain.Hand_Rig, 1, context.temp_allocator)
	f.source_map.hands[0] = {side = .Right, wrist = bone(f.source, "hand_R"), clavicle = -1, upper_arm = bone(f.source, "upperarm_R"), forearm = bone(f.source, "forearm_R"), digits = make([]domain.Digit_Chain, 1, context.temp_allocator)}
	f.source_map.hands[0].digits[0] = {role = .Index, segments = make([]int, 1, context.temp_allocator), metacarpal = -1, tip = -1}
	f.source_map.hands[0].digits[0].segments[0] = bone(f.source, "finger_index_0_R")
	f.target_map.hands = make([]domain.Hand_Rig, 1, context.temp_allocator)
	f.target_map.hands[0] = {side = .Right, wrist = bone(f.target, "hand_R"), clavicle = -1, upper_arm = bone(f.target, "arm_upper_R"), forearm = bone(f.target, "arm_lower_R"), digits = make([]domain.Digit_Chain, 1, context.temp_allocator)}
	f.target_map.hands[0].digits[0] = {role = .Index, segments = make([]int, 1, context.temp_allocator), metacarpal = -1, tip = -1}
	f.target_map.hands[0].digits[0].segments[0] = bone(f.target, "index_R")
	return
}

// The owner skeleton keeps every weapon bone, the target's hand_R takes the
// weapon's place, the weapon's camera keeps its motion while the target's
// arm under its own camera is placed from the target's world pose, and the
// grip bone under weapon_root sits on the wrist; per frame the arms land
// where the target pose puts them (less the offset) whatever the weapon's
// camera does.
@(test)
arm_weapon_and_arm_skeletons_combine :: proc(t: ^testing.T) {
	// The graph and tree editors allocate in place: everything goes with the test.
	context.allocator = context.temp_allocator
	f := weapon_fixture()
	offset := [3]f32{1, 2, 3}
	c, e := domain.combine_rigs(f.source, f.source_map, f.target, f.target_map, offset, true, context.temp_allocator)
	if !testing.expect_value(t, e, "") {
		return
	}
	s := c.skeleton
	index :: proc(s: domain.Arm_Skeleton, name: string) -> int {return domain.arm_bone_index(s, name)}
	for name in ([]string{"camera", "weapon_root", "arm_root", "upperarm_R", "forearm_R", "hand_R", "finger_index_0_R", "arm_upper_R", "arm_lower_R", "index_R", "hr_grip_R"}) {
		testing.expectf(t, index(s, name) >= 0, "the owner has no %s", name)
	}
	testing.expect_value(t, len(s.bones), 11)
	camera, hand, upper, grip := index(s, "camera"), index(s, "hand_R"), index(s, "arm_upper_R"), index(s, "hr_grip_R")
	testing.expect(t, c.from_source[camera] == domain.arm_bone_index(f.source, "camera") && c.from_target[camera] == -1)
	testing.expect(t, c.from_target[hand] == domain.arm_bone_index(f.target, "hand_R") && c.from_source[hand] == domain.arm_bone_index(f.source, "hand_R"))
	testing.expect_value(t, s.bones[s.bones[hand].parent].name, "arm_lower_R")
	testing.expect(t, c.rebased[upper] && !c.rebased[hand])
	testing.expect_value(t, s.bones[grip].parent, index(s, "weapon_root"))
	testing.expect(t, c.grip[.Right] == grip && c.grip_wrist[.Right] == hand && c.grip[.Left] == -1)
	// Rest: the target's arm at its rest less the offset, the grip on the wrist.
	moved :: proc(x: domain.Arm_XForm, offset: [3]f32) -> domain.Arm_XForm {return {x.pos - offset, x.rot}}
	testing.expect(t, close_xf(s.rest_world[hand], moved(f.target.rest_world[domain.arm_bone_index(f.target, "hand_R")], offset)))
	testing.expect(t, close_xf(s.rest_world[grip], s.rest_world[hand]))
	testing.expect(t, close_xf(s.rest_world[index(s, "weapon_root")], f.source.rest_world[domain.arm_bone_index(f.source, "weapon_root")]))

	// A frame: the weapon's camera kicks, the target's elbow bends.
	source_locals := domain.arm_rest_locals(f.source, context.temp_allocator)
	source_locals[domain.arm_bone_index(f.source, "camera")] = xf(3, 1, -2, domain.arm_axis_angle({0, 1, 0}, 0.2))
	target_locals := domain.arm_rest_locals(f.target, context.temp_allocator)
	target_locals[domain.arm_bone_index(f.target, "arm_lower_R")].rot = domain.arm_axis_angle({0, 0, 1}, 0.7)
	out := make([]domain.Arm_XForm, len(s.bones), context.temp_allocator)
	domain.combine_frame(c, f.source, source_locals, f.target, target_locals, out)
	world := make([]domain.Arm_XForm, len(s.bones), context.temp_allocator)
	domain.arm_to_world(s, out, world)
	target_world := make([]domain.Arm_XForm, len(f.target.bones), context.temp_allocator)
	domain.arm_to_world(f.target, target_locals, target_world)
	source_world := make([]domain.Arm_XForm, len(f.source.bones), context.temp_allocator)
	domain.arm_to_world(f.source, source_locals, source_world)
	for name in ([]string{"arm_upper_R", "arm_lower_R", "hand_R", "index_R"}) {
		testing.expectf(t, close_xf(world[index(s, name)], moved(target_world[domain.arm_bone_index(f.target, name)], offset)), "%s is not where the target pose puts it", name)
	}
	testing.expect(t, close_xf(world[index(s, "weapon_root")], source_world[domain.arm_bone_index(f.source, "weapon_root")]))
	testing.expect(t, close_xf(world[grip], world[hand]))

	// No grips: no grip bones.
	plain, plain_error := domain.combine_rigs(f.source, f.source_map, f.target, f.target_map, offset, false, context.temp_allocator)
	testing.expect_value(t, plain_error, "")
	testing.expect(t, domain.arm_bone_index(plain.skeleton, "hr_grip_R") < 0 && plain.grip[.Right] == -1)
}

// A weapon bone that is not an arm's but has a mapped target bone's name (or
// a grip bone's) cannot be told apart by bonemerge: refused, naming it.
@(test)
arm_weapon_bone_name_clashes_are_refused :: proc(t: ^testing.T) {
	// The graph and tree editors allocate in place: everything goes with the test.
	context.allocator = context.temp_allocator
	f := weapon_fixture("index_R")
	_, e := domain.combine_rigs(f.source, f.source_map, f.target, f.target_map, {}, true, context.temp_allocator)
	testing.expect(t, strings.has_prefix(e, "These weapon bones have the names of target arm bones") && strings.has_suffix(e, ": index_R"), e)
	g := weapon_fixture("hr_grip_R")
	_, grip_error := domain.combine_rigs(g.source, g.source_map, g.target, g.target_map, {}, true, context.temp_allocator)
	testing.expect(t, strings.has_suffix(grip_error, ": hr_grip_R"), grip_error)
	_, no_grips := domain.combine_rigs(g.source, g.source_map, g.target, g.target_map, {}, false, context.temp_allocator)
	testing.expect_value(t, no_grips, "")
}

// ---- the JSON API --------------------------------------------------------------------------------

API_SOURCE :: `"sources":[{"path":"weapons/mp5/v_mp5.vmdl"}]`

// Requests the library refuses are refused with its messages; a good one
// reads every field.
@(test)
arm_api_refuses_what_the_library_refuses :: proc(t: ^testing.T) {
	// The graph and tree editors allocate in place: everything goes with the test.
	context.allocator = context.temp_allocator
	Case :: struct {
		request, want: string,
	}
	long := strings.concatenate({`{"operation":"inspectSource","path":"`, strings.repeat("a", usecases.ARM_API_MAX_CHARACTERS, context.temp_allocator), `"}`}, context.temp_allocator)
	cases := []Case {
		{"", "Request must contain 1 to 1000000 characters."},
		{"   ", "Request must contain 1 to 1000000 characters."},
		{long, "Request must contain 1 to 1000000 characters."},
		{"[1]", "Request must be a JSON object."},
		{`{"operation":"inspectSource","path":"a","bogus":1}`, "Unknown or repeated request property: bogus"},
		{`{"operation":"inspectSource","path":"a","PATH":"b"}`, "Unknown or repeated request property: PATH"},
		{`{"version":2,"operation":"inspectSource","path":"a"}`, "Unsupported API version. Expected 1."},
		{`{"operation":"inspect","path":"a"}`, "Unknown operation. Call Describe."},
		{`{"path":"a"}`, "Unknown operation. Call Describe."},
		{`{"operation":"inspectSource"}`, "path is required."},
		{`{"operation":"inspectTarget","path":" "}`, "path is required."},
		{`{"operation":"inspectSource","path":"a","fps":0}`, "fps must be between 1 and 240."},
		{`{"operation":"inspectSource","path":"a","fps":241}`, "fps must be between 1 and 240."},
		{`{"operation":"convert",` + API_SOURCE + `}`, "target is required."},
		{`{"operation":"convert","target":"human"}`, "Supply 1 to 64 sources."},
		{`{"operation":"convert","target":"human","sources":[]}`, "Supply 1 to 64 sources."},
		{`{"operation":"convert","target":"human","outputModel":"../out.vmdl",` + API_SOURCE + `}`, "Expected an assets-relative .vmdl path: ../out.vmdl"},
		{`{"operation":"convert","target":"human","outputModel":"models/out.fbx",` + API_SOURCE + `}`, "Expected an assets-relative .vmdl path: models/out.fbx"},
		{`{"operation":"convert","target":"human","sources":[null]}`, "Source cannot be null."},
		{`{"operation":"convert","target":"human","sources":[{"path":" "}]}`, "source.path is required."},
		{`{"operation":"convert","target":"human","sources":[{"path":"a.vmdl","clips":["Fire","fire"]}]}`, "clips must contain distinct, nonempty sequence names, or []."},
		{`{"operation":"convert","target":"human","sources":[{"path":"a.vmdl","clips":[""]}]}`, "clips must contain distinct, nonempty sequence names, or []."},
		{`{"operation":"convert","target":"human","sources":[{"path":"a.vmdl","extra":1}]}`, "Unknown or repeated request property: extra"},
		{`{"operation":"convert","target":"human","sources":[{"path":"a.vmdl","mapping":[]}]}`, "Omit mapping to use detection, or supply at least one hand."},
		{`{"operation":"convert","target":"human","targetMapping":[],` + API_SOURCE + `}`, "Omit mapping to use detection, or supply at least one hand."},
		{`{"operation":"convert","target":"human","targetMapping":[{"wrist":"hand_R"}],` + API_SOURCE + `}`, "Each mapping hand requires an explicit side."},
		{`{"operation":"convert","target":"human","targetMapping":[null],` + API_SOURCE + `}`, "Mapping hands, digits, segments and helpers cannot be null."},
		{`{"operation":"convert","target":"human","targetMapping":[{"side":"Right","wrist":"hand_R","digits":[{"segments":["a"]}]}],` + API_SOURCE + `}`, "Each digit requires an explicit role."},
		{`{"operation":"convert","target":"human","targetMapping":[{"side":"Right","wrist":"hand_R","digits":[{"role":"Toe"}]}],` + API_SOURCE + `}`, "role must be Thumb, Index, Middle, Ring, Pinky or Extra."},
		{`{"operation":"convert","target":"human","targetMapping":[{"side":"Right","wrist":"hand_R","thumb":"x"}],` + API_SOURCE + `}`, "Unknown or repeated request property: thumb"},
		{`{"operation":"convert","target":"human","motion":null,` + API_SOURCE + `}`, "motion cannot be null."},
		{`{"operation":"convert","target":"human","motion":{"ik":true},` + API_SOURCE + `}`, "Unknown or repeated request property: ik"},
		{`{"operation":"convert","target":"human","motion":{"wristTravelBasis":{"X":0,"Y":0,"Z":0,"W":2}},` + API_SOURCE + `}`, "Quaternion values must be finite and normalized."},
		{`{"operation":"convert","target":"human","motion":{"wristTravelBasis":{"X":0,"Y":0,"Z":0}},` + API_SOURCE + `}`, "Quaternion values must be finite and normalized."},
		{`{"operation":"convert","target":"human","motion":{"wristTravelBasis":{"X":0,"Y":0,"Z":0,"W":1,"V":0}},` + API_SOURCE + `}`, "Unknown or repeated request property: V"},
		{`{"operation":"convert","target":"human","graphSystem":"AnimGraph3",` + API_SOURCE + `}`, "graphSystem must be auto, AnimGraph1 or AnimGraph2."},
	}
	for c in cases {
		_, got := usecases.arm_api_parse(c.request, "/tmp/project", "", context.temp_allocator)
		testing.expectf(t, got == c.want, "%.120s: %q, want %q", c.request, got, c.want)
	}

	good := `{"version":1,"operation":"convert","target":"citizen","outputModel":"models/armret/out.vmdl","fps":24,"dryRun":true,"backup":false,"weaponCompatible":true,"graphSystem":"AnimGraph2",` +
		`"motion":{"solveArmIk":false,"weaponSpaceOffset":{"X":1,"Y":2,"Z":3},"wristTravelBasis":{"X":0,"Y":0,"Z":0,"W":1}},` +
		`"targetMapping":[{"side":"Left","wrist":"hand_L","forearm":"arm_lower_L","digits":[{"role":"Index","segments":["finger_index_0_L","finger_index_1_L"],"tip":"finger_index_2_L"},{"role":4}]}],` +
		`"sources":[{"path":"weapons/mp5/v_mp5.vmdl","clips":["Fire_01","Reload"],"graph":"weapons/mp5/mp5.ag"}]}`
	r, e := usecases.arm_api_parse(good, "/tmp/project", "/engine", context.temp_allocator)
	if !testing.expect_value(t, e, "") {
		return
	}
	testing.expect_value(t, r.operation, usecases.Arm_Api_Operation.Convert)
	c := r.convert
	testing.expect(t, c.target == "citizen" && c.output_model == "models/armret/out.vmdl" && c.fps == 24)
	testing.expect(t, c.dry_run && !c.backup && c.weapon_compatible && c.auto_configure_anim_graph && c.preserve_source_tracks)
	testing.expect_value(t, c.graph_system, usecases.Arm_Graph_System.Anim_Graph_2)
	testing.expect(t, !c.motion.solve_arm_ik && c.motion.preserve_weapon_grip)
	offset, has_offset := c.motion.weapon_space_offset.?
	testing.expect(t, has_offset && offset == {1, 2, 3})
	testing.expect_value(t, c.engine_path, "/engine")
	testing.expect(t, strings.has_suffix(c.assets, "Assets"))
	testing.expect(t, len(c.target_mapping) == 1 && c.target_mapping[0].side == .Left && c.target_mapping[0].wrist == "hand_L")
	digits := c.target_mapping[0].digits
	testing.expect(t, len(digits) == 2 && digits[0].role == .Index && len(digits[0].segments) == 2 && digits[0].tip == "finger_index_2_L" && digits[1].role == .Pinky)
	testing.expect(t, len(c.sources) == 1 && len(c.sources[0].clips) == 2 && c.sources[0].graph == "weapons/mp5/mp5.ag")
}

// ---- the owner model's prefabs ----------------------------------------------------------------

@(private = "file")
PREFAB_IK :: `<!-- kv3 encoding:text:version{e21c7f3c-8a33-41c5-9977-a76d3a32aa0d} format:modeldoc29:version{3cec427c-1b0e-4d48-a90a-0436f33a6041} -->
{
	rootNode =
	{
		_class = "RootNode"
		children =
		[
			{
				_class = "IKData"
				children =
				[
					{
						_class = "IKChain"
						name = "right_arm_IK"
					},
				]
			},
			{
				_class = "AttachmentList"
				children = [  ]
			},
		]
	}
}
`

@(private = "file")
OWNER_WITH_PREFAB :: `<!-- kv3 encoding:text:version{e21c7f3c-8a33-41c5-9977-a76d3a32aa0d} format:modeldoc29:version{3cec427c-1b0e-4d48-a90a-0436f33a6041} -->
{
	rootNode =
	{
		_class = "RootNode"
		children =
		[
			{
				_class = "IKData"
				children =
				[
					{
						_class = "IKChain"
						name = "weapon_IK"
					},
					{
						_class = "Prefab"
						target_file = "prefabs/ik.vmdl_prefab"
					},
				]
			},
			{
				_class = "Prefab"
				target_file = "prefabs/root.vmdl_prefab"
			},
			{
				_class = "Prefab"
				target_file = "prefabs/missing.vmdl_prefab"
			},
		]
	}
}
`

// A prefab placed in a list holds a list of the same class: its children join
// that list, and a prefab at the root brings lists that join the model's own
// (one IKData, as ModelDoc merges them; a nested or second one crashes the
// compiler).
@(test)
arm_inlined_prefab_lists_merge :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	doc, _ := kv3.parse_document(OWNER_WITH_PREFAB)
	read :: proc(data: rawptr, path: string) -> (string, bool) {
		switch path {
		case "prefabs/ik.vmdl_prefab":
			// The IK prefab as the FPS arms ship it: one IKData.
			text, _ := strings.replace(PREFAB_IK, "\t\t\t{\n\t\t\t\t_class = \"AttachmentList\"\n\t\t\t\tchildren = [  ]\n\t\t\t},\n", "", 1)
			return text, true
		case "prefabs/root.vmdl_prefab":
			return PREFAB_IK, true
		}
		return "", false
	}
	missing := vmdl.inline_prefabs(&doc, {nil, read})
	testing.expect(t, len(missing) == 1 && missing[0] == "prefabs/missing.vmdl_prefab")
	children := kv3.items_of(kv3.member(&doc.root, "rootNode"), "children")
	classes := make([dynamic]string)
	for &c in children {
		append(&classes, kv3.text_of(&c, "_class"))
	}
	// One IKData, the root prefab's AttachmentList, the prefab that could not
	// be read.
	testing.expectf(t, strings.join(classes[:], ",") == "IKData,AttachmentList,Prefab", "%v", classes[:])
	chains := kv3.items_of(&children[0], "children")
	names := make([dynamic]string)
	for &c in chains {
		append(&names, strings.concatenate({kv3.text_of(&c, "_class"), ":", kv3.text_of(&c, "name")}))
	}
	testing.expectf(t, strings.join(names[:], ",") == "IKChain:weapon_IK,IKChain:right_arm_IK,IKChain:right_arm_IK", "%v", names[:])
}

// v_mp5.fbx was saved with its bolt, stock and magazine 10-11 cm (the
// magazine also 90 degrees) from the pose their meshes are bound in. s&box
// binds the model at its compiled skeleton, so the source rig, whose rest is
// the owner model's skeleton, takes that bind; otherwise the folding stock,
// bolt and sight float off the gun. The FBX reading agrees: a cluster bound to
// a mesh that stood elsewhere at bind time rests on its TransformLink, which
// for these parts is the compiled bind. The arms' bones are the same in all.
@(test)
arm_model_source_rests_at_compiled_bind :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	source, e := usecases.arm_open_source(adapters.os_services(), "/tmp/toolgun-fixtures/armret/mp5_bind/Assets/weapons/mp5/v_mp5.vmdl")
	if !testing.expect_value(t, e, "") || !testing.expect(t, source.has_compiled) {
		return
	}
	file := domain.engine_space(source.reading.skeleton)
	compiled :: proc(source: usecases.Arm_Source, name: string) -> domain.Arm_XForm {
		for c in source.compiled.bones {
			if c.name == name {
				return {c.position * 2.54, domain.arm_normalize_q(c.rotation)}
			}
		}
		return {}
	}
	for name in ([]string{"bolt", "stock", "magazine"}) {
		i := domain.arm_bone_index(source.rig, name)
		if !testing.expectf(t, i >= 0, "no %s", name) {
			continue
		}
		bind := compiled(source, name)
		rest := source.rig.bones[i].rest
		testing.expectf(t, domain.arm_distance(rest.pos, bind.pos) < 1e-3 && domain.arm_angle_between_q(rest.rot, bind.rot) < 1e-4, "%s rests at %v, the compiled bind %v", name, rest, bind)
		f := file.bones[i].rest
		testing.expectf(t, domain.arm_distance(f.translation * source.to_cm, bind.pos) < 1e-3 && domain.arm_angle_between_q(domain.arm_normalize_q(f.rotation), bind.rot) < 1e-4, "%s: the reading rests at %v, the compiled bind %v", name, f, bind)
	}
	for name in ([]string{"arm_upper_R", "hand_R", "hand_L"}) {
		i := domain.arm_bone_index(source.rig, name)
		if !testing.expectf(t, i >= 0, "no %s", name) {
			continue
		}
		testing.expectf(t, domain.arm_distance(source.rig.bones[i].rest.pos, file.bones[i].rest.translation * source.to_cm) < 1e-3, "%s moved", name)
	}
}

@(test)
arm_clips_keep_their_own_names :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	same :: proc(t: ^testing.T, clips: []usecases.Arm_Named, model: string, want: []string) {
		got := usecases.arm_clip_names(clips, model)
		for name, i in want {
			testing.expect_value(t, got[i], name)
		}
	}
	same(t, {{"/a/rifle.fbx", "Armature|Fire"}, {"/a/rifle.fbx", "Reload empty"}, {"/a/rifle.fbx", "BindPose"}}, "", {"Fire", "Reload_empty", "BindPose_2"})
	// Two of one name are told apart by their files, then by a number.
	same(t, {{"/a/rifle.fbx", "Fire"}, {"/a/pistol.fbx", "fire"}, {"/b/pistol.fbx", "fire"}}, "", {"rifle_Fire", "pistol_fire", "pistol_fire_2"})
	// A model made before has the path's key in its names, and its graph too.
	old := strings.concatenate({usecases.arm_source_key("/a/rifle.fbx"), "_Fire"})
	same(t, {{"/a/rifle.fbx", "Fire"}, {"/a/rifle.fbx", "Draw"}}, strings.concatenate({`name = "`, old, `"`}), {old, "Draw"})
}

// s&box's resource compiler crashed on a baked clip named
// …_Fire_06_delta_30bd5d4133930924.dmx: it reads the number ending a DMX's
// name. A content key ending in a digit takes an x; one ending in a letter
// keeps the library's <name>_<key>.
@(test)
arm_keyed_dmx_never_ends_in_a_digit :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	// SHA-256 of nothing starts e3b0c44298fc1c14, of "a" ca978112ca1bbdca.
	testing.expect_value(t, usecases.arm_keyed_dmx("Fire_06_delta", nil), "Fire_06_delta_e3b0c44298fc1c14x.dmx")
	testing.expect_value(t, usecases.arm_keyed_dmx("Fire_06_delta", transmute([]byte)string("a")), "Fire_06_delta_ca978112ca1bbdca.dmx")
}

// A copied weapon graph names stock subgraphs (v_weapon_shared_*.vsubgrph)
// that a Steam install has and a source checkout lacks; the editor then
// compiles it to a stub without a word. Each one that is in neither the
// written files, the project nor the install is named, once; a model the
// install has compiled only (Steam's on Linux) is there.
@(test)
arm_copied_graph_names_missing_assets :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	root := temp_folder(t)
	defer os.remove_all(root)
	assets := join(root, "game", "Assets")
	engine := join(root, "sbox")
	put_file(t, join(assets, "weapons", "mp5", "v_mp5_reload.vsubgrph"), "")
	put_file(t, join(engine, "addons", "content", "Assets", "weapons", "shared", "first_person", "prefabs", "v_weapon_shared_ik.vsubgrph"), "")
	put_file(t, join(engine, "addons", "content", "Assets", "weapons", "mp5", "v_mp5.vmdl_c"), "")
	graph, parse_error := kv3.parse_document(`<!-- kv3 encoding:text:version{e21c7f3c-8a33-41c5-9977-a76d3a32aa0d} format:animgraph1:version{ed501b4a-4c4b-4832-917c-534fe2787259} -->
{
	m_nodeManager = { m_nodes = [
		{ value = { _class = "CSubGraphAnimNode" m_sName = "IK" m_subGraphFilename = "weapons/shared/first_person/prefabs/v_weapon_shared_ik.vsubgrph" } },
		{ value = { _class = "CSubGraphAnimNode" m_sName = "Grab" m_subGraphFilename = "weapons/shared/first_person/prefabs/v_weapon_shared_grab.vsubgrph" } },
		{ value = { _class = "CSubGraphAnimNode" m_sName = "Grab again" m_subGraphFilename = "weapons\\shared\\first_person\\prefabs\\V_Weapon_Shared_Grab.vsubgrph" } },
		{ value = { _class = "CSubGraphAnimNode" m_sName = "Reload" m_subGraphFilename = "weapons/mp5/v_mp5_reload.vsubgrph" } },
		{ value = { _class = "CSubGraphAnimNode" m_sName = "Adjust" m_subGraphFilename = "weapons/shared/first_person/v_first_person_arms_adjustments.vsubgrph" } },
		{ value = { _class = "CSubGraphAnimNode" m_sName = "Copied" m_subGraphFilename = "models/hands_weapons/mp5/subgraphs/core.vsubgrph" } },
		{ value = { _class = "CSequenceAnimNode" m_sName = "fire" m_sequenceName = "fire" m_boneName = "hand_R" } },
	] }
	m_previewModels = [ "models/hands_weapons/mp5/animation.vmdl", "weapons/mp5/v_mp5.vmdl" ]
}`)
	testing.expect_value(t, parse_error, "")
	references := make([dynamic]string)
	usecases.graph1_asset_paths(&graph.root, &references)
	written := []string{join(assets, "models", "hands_weapons", "mp5", "subgraphs", "core.vsubgrph"), join(assets, "models", "hands_weapons", "mp5", "animation.vmdl")}
	missing := usecases.arm_missing_assets(adapters.os_services(), assets, engine, references[:], written)
	testing.expect_value(t, len(missing), 2)
	if len(missing) == 2 {
		testing.expect_value(t, missing[0], "weapons/shared/first_person/prefabs/v_weapon_shared_grab.vsubgrph")
		testing.expect_value(t, missing[1], "weapons/shared/first_person/v_first_person_arms_adjustments.vsubgrph")
	}
	// Without the install, its subgraph and its model are missing too.
	testing.expect_value(t, len(usecases.arm_missing_assets(adapters.os_services(), assets, "", references[:], written)), 4)
}
