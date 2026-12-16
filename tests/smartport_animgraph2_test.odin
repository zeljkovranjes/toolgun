package tests

// Smart Port with AnimGraph2 (humanoid-retargeter's SmartPortAnimGraph2 and
// SmartPortAnimGraph2Port): extending a target's .ag, rebasing a source's
// .ag, the .skel and .anim sources written for the target, AnimGraph2's
// compiled clips decoded, and whole ports on the install's Human.

import "core:fmt"
import "core:math"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

import "../src/adapters"
import "../src/domain"
import "../src/formats/kv3"
import "../src/formats/resource"
import "../src/jsondoc"
import "../src/usecases"

@(private = "file")
ag_parse :: proc(t: ^testing.T, text: string) -> jsondoc.Value {
	v, e := domain.animgraph2_parse(text)
	testing.expect_value(t, e, "")
	return v
}

@(private = "file")
ag_member :: proc(v: jsondoc.Value, key: string) -> jsondoc.Value {
	o, _ := v.(jsondoc.Object)
	for m in o {
		if m.key == key {
			return m.value
		}
	}
	return nil
}

@(private = "file")
ag_text :: proc(v: jsondoc.Value, key: string) -> string {
	s, _ := ag_member(v, key).(string)
	return s
}

@(private = "file")
ag_items :: proc(v: jsondoc.Value, key: string) -> jsondoc.Array {
	a, _ := ag_member(v, key).(jsondoc.Array)
	return a
}

// Every object under v of a class, in document order.
@(private = "file")
ag_nodes :: proc(v: jsondoc.Value, class: string, out: ^[dynamic]jsondoc.Value) {
	#partial switch x in v {
	case jsondoc.Array:
		for item in x {
			ag_nodes(item, class, out)
		}
	case jsondoc.Object:
		if ag_text(v, "_class") == class {
			append(out, v)
		}
		for m in x {
			ag_nodes(m.value, class, out)
		}
	}
}

@(private = "file")
ag_identifiers :: proc(v: jsondoc.Value, out: ^map[string]int) {
	#partial switch x in v {
	case jsondoc.Array:
		for item in x {
			ag_identifiers(item, out)
		}
	case jsondoc.Object:
		if ag_member(v, "_class") != nil {
			out[ag_text(v, "Identifier")] += 1
		}
		for m in x {
			ag_identifiers(m.value, out)
		}
	}
}

// A small editable graph: its output playing one clip, a parameter already
// named as Smart Port's, and a variation that drives another model.
@(private = "file")
AG_TARGET :: `{
  "Version": 1,
  "Model": {"Id": "a", "Path": "models/old.vmdl"},
  "Skeleton": {"Id": "b", "Path": "models/old.skel"},
  "nodes": [
    {"_class": "PoseResultNode", "Pose": {"Identifier": "clip", "Output": "Result"}, "Identifier": "out"},
    {"_class": "AnimationClipNode", "DefaultVariationData": {"AnimationName": {"Id": "c", "Path": "models/clips/idle.anim"}}, "Overrides": [{"AnimationName": "models/clips/female_idle.anim"}], "Identifier": "clip"}
  ],
  "parameters": [{"Name": "hr_smartport_clip", "Type": "Bool"}],
  "variations": [{"Name": "female"}]
}`

@(test)
smartport_extends_an_animgraph2_graph :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	graph := ag_parse(t, AG_TARGET)
	// 70 clips, past one state machine's 64 states; every fifth additive.
	clips := make([dynamic]domain.Smartport_Clip)
	animations := make(map[string]string)
	// 80 clips, every tenth additive: 72 full clips, past one state
	// machine's 64 states.
	for i in 0 ..< 80 {
		name := fmt.aprintf("clip_%d", i)
		append(&clips, domain.Smartport_Clip{name = name, looping = i % 2 == 0, additive = i % 10 == 9})
		animations[name] = fmt.aprintf("ported/%s.anim", name)
	}
	out, parameter, error := domain.smartport_extend_graph2(graph, "models/ported/x.vmdl", clips[:], animations)
	if !testing.expect_value(t, error, "") {
		return
	}
	testing.expect_value(t, parameter, "hr_smartport_clip_2")
	testing.expect_value(t, ag_text(out, "Model"), "models/ported/x.vmdl")
	testing.expect(t, ag_member(out, "variations") == nil, "variations are dropped")
	parameters := ag_items(out, "parameters")
	testing.expect_value(t, len(parameters), 2)
	testing.expect_value(t, ag_text(parameters[1], "Type"), "ID")
	expected := ag_items(parameters[1], "ExpectedValues")
	testing.expect_value(t, len(expected), 81)
	first, _ := expected[0].(string)
	testing.expect_value(t, first, domain.SMARTPORT_ORIGINAL_OPTION)

	// The output: the base machine layered with the additive one.
	nodes := ag_items(out, "nodes")
	testing.expect_value(t, ag_text(nodes[0], "_class"), "PoseResultNode")
	top := ag_text(ag_member(nodes[0], "Pose"), "Identifier")
	blend: jsondoc.Value
	for n in nodes {
		if ag_text(n, "Identifier") == top {
			blend = n
		}
	}
	testing.expect_value(t, ag_text(blend, "_class"), "LayerBlendNode")
	machines := make([dynamic]jsondoc.Value)
	for n in nodes {
		if ag_text(n, "_class") == "StateMachineNode" {
			append(&machines, n)
		}
	}
	if !testing.expect_value(t, len(machines), 2) {
		return
	}
	// The original graph moves unchanged into the first state, overrides cleared.
	states := ag_items(machines[0], "States")
	testing.expect(t, len(states) <= domain.ANIMGRAPH2_MAX_STATES, "a machine holds at most 64 states")
	testing.expect_value(t, ag_text(states[0], "Name"), domain.SMARTPORT_ORIGINAL_OPTION)
	original := ag_items(ag_member(states[0], "Graph"), "nodes")
	testing.expect_value(t, len(original), 2)
	testing.expect_value(t, ag_text(original[0], "Identifier"), "out")
	testing.expect_value(t, len(ag_items(original[1], "Overrides")), 0)
	testing.expect_value(t, ag_text(machines[0], "DefaultState"), domain.SMARTPORT_ORIGINAL_OPTION)
	// The 72 full clips nest in 36 machines of two under the first state.
	testing.expect_value(t, len(states), 37)
	testing.expect_value(t, ag_text(states[1], "Name"), "Smart Port clips 1")
	additive_states := ag_items(machines[1], "States")
	testing.expect_value(t, ag_text(additive_states[0], "Type"), "Off")
	testing.expect_value(t, len(additive_states), 9)
	// Every clip is played once, on its own .anim, with its loop flag.
	played := make([dynamic]jsondoc.Value)
	ag_nodes(out, "AnimationClipNode", &played)
	count := 0
	for p in played {
		data := ag_member(p, "DefaultVariationData")
		name := domain.animgraph2_reference_path(ag_member(data, "AnimationName"))
		if strings.has_prefix(name, "ported/clip_") {
			count += 1
		}
	}
	testing.expect_value(t, count, 80)
	// Each state has a global transition and an entry condition.
	transitions := make([dynamic]jsondoc.Value)
	ag_nodes(machines[0], "GlobalTransitionNode", &transitions)
	testing.expect(t, len(transitions) >= len(states), "every state has a global transition")
	// New identifiers are unique across the nested graphs.
	ids := make(map[string]int)
	ag_identifiers(out, &ids)
	for id, n in ids {
		testing.expectf(t, n == 1, "identifier %s appears %d times", id, n)
	}

	// The same port writes the same graph.
	again, _, _ := domain.smartport_extend_graph2(graph, "models/ported/x.vmdl", clips[:], animations)
	testing.expect_value(t, jsondoc.to_string(again), jsondoc.to_string(out))

	_, _, error = domain.smartport_extend_graph2(graph, "models/ported/x.vmdl", nil, animations)
	testing.expect_value(t, error, "No visible clips to connect to the graph.")
	delete_key(&animations, "clip_3")
	_, _, error = domain.smartport_extend_graph2(graph, "models/ported/x.vmdl", clips[:], animations)
	testing.expect_value(t, error, "Clip 'clip_3' has no AnimGraph2 animation (.anim).")
	disconnected := ag_parse(t, `{"nodes": [{"_class": "PoseResultNode", "Pose": {"Identifier": "gone", "Output": "Result"}, "Identifier": "out"}]}`)
	_, _, error = domain.smartport_extend_graph2(disconnected, "m.vmdl", clips[:1], animations)
	testing.expect_value(t, error, "The target graph output is disconnected.")
}

@(private = "file")
parse :: proc(t: ^testing.T, text: string) -> kv3.Document {
	doc, e := kv3.parse_document(text)
	testing.expect_value(t, e, "")
	return doc
}

// The library's stable identifiers (its harness printed these).
@(test)
smartport_writes_the_librarys_animgraph2_identifiers :: proc(t: ^testing.T) {
	cases := [?][2]string {
		{"models/ported/x.vmdl/0", "64103c9b-c9f6-ca4d-d300-c5c61a634059"},
		{"models/ported/x.vmdl/1", "64103ae8-c8f6-ca4d-20ff-c4c61a624059"},
		{"abc", "0541574b-a219-e71f-e332-fb0803e5536c"},
		{"", "84222325-9ce4-cbf2-ad34-0000001f0000"},
	}
	for c in cases {
		testing.expect_value(t, domain.animgraph2_stable_guid(c[0], context.temp_allocator), c[1])
	}
}

@(test)
smartport_adds_the_first_graph_parameter_without_losing_the_selector :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	graph := ag_parse(t, `{
		"Model":"actor.vmdl", "Skeleton":"actor.skel",
		"nodes":[
			{"_class":"PoseResultNode","Pose":{"Identifier":"base","Output":"Result"},"Identifier":"out"},
			{"_class":"AnimationClipNode","Identifier":"base","DefaultVariationData":{"AnimationName":"idle.anim"}}
		]
	}`)
	animations := make(map[string]string)
	animations["Wave"] = "new/wave.anim"
	out, parameter, err := domain.smartport_extend_graph2(graph, "new/actor.vmdl", {{name = "Wave"}}, animations)
	if !testing.expect_value(t, err, "") {
		return
	}
	parsed := ag_parse(t, jsondoc.to_string(out))
	nodes := ag_items(parsed, "nodes")
	params := ag_items(parsed, "parameters")
	if !testing.expect_value(t, len(params), 1) || !testing.expect_value(t, len(nodes), 2) {
		return
	}
	testing.expect_value(t, ag_text(params[0], "Name"), parameter)
	testing.expect_value(t, ag_text(nodes[1], "_class"), "StateMachineNode")
	testing.expect_value(t, ag_text(ag_member(nodes[0], "Pose"), "Identifier"), ag_text(nodes[1], "Identifier"))
	testing.expect(t, slice.contains(domain.animgraph2_animations(parsed), "new/wave.anim"))
}

@(test)
smartport_rebases_an_animgraph2_graph :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	graph := ag_parse(t, `{
  "Skeleton": {"Id": "b", "Path": "models/old.skel"},
  "nodes": [
    {"_class": "AnimationClipNode", "DefaultVariationData": {"AnimationName": {"Id": "c", "Path": "models/clips/idle.anim"}}, "Identifier": "1"},
    {"_class": "AnimationPoseNode", "DefaultVariationData": {"AnimationName": "models/clips/aim.anim"}, "Identifier": "2"},
    {"_class": "LookAtNode", "DefaultVariationData": {"Bone": "head", "ReferenceBone": "spine_2"}, "Name": "head", "Identifier": "3"},
    {"_class": "TwoBoneIKNode", "DefaultVariationData": {"EffectorBone": "hand_R"}, "EffectorTarget": {"Identifier": "4", "Output": "Target"}, "Identifier": "5"},
    {"_class": "ConstBoneTargetNode", "Bone": "hand_R_IK_target", "Identifier": "4"},
    {"_class": "AnimationPoseNode", "DefaultVariationData": {"AnimationName": "Models\\Clips\\IDLE.anim"}, "Identifier": "6"}
  ],
  "variations": []
}`)
	animations := make(map[string]string)
	animations["models/clips/idle.anim"] = "ported/idle.anim"
	animations["models/clips/aim.anim"] = "ported/aim.anim"
	bones := make(map[string]string)
	bones["head"] = "Head"
	bones["hand_R"] = "Hand_R"
	out, error := domain.smartport_rebase_graph2(graph, "models/ported/x.vmdl", "ported/x.skel", animations, bones)
	if !testing.expect_value(t, error, "") {
		return
	}
	testing.expect_value(t, ag_text(out, "Skeleton"), "ported/x.skel")
	testing.expect_value(t, ag_text(out, "Model"), "models/ported/x.vmdl")
	nodes := ag_items(out, "nodes")
	testing.expect_value(t, ag_text(ag_member(nodes[0], "DefaultVariationData"), "AnimationName"), "ported/idle.anim")
	testing.expect_value(t, ag_text(ag_member(nodes[1], "DefaultVariationData"), "AnimationName"), "ported/aim.anim")
	testing.expect_value(t, ag_text(ag_member(nodes[5], "DefaultVariationData"), "AnimationName"), "ported/idle.anim")
	look := ag_member(nodes[2], "DefaultVariationData")
	testing.expect_value(t, ag_text(look, "Bone"), "Head")
	testing.expect_value(t, ag_text(look, "ReferenceBone"), "spine_2")
	// A name that is not a bone property stays.
	testing.expect_value(t, ag_text(nodes[2], "Name"), "head")
	testing.expect_value(t, ag_text(ag_member(nodes[3], "DefaultVariationData"), "EffectorBone"), "Hand_R")

	goals := make(map[string]string)
	testing.expect_value(t, domain.animgraph2_ik_targets(graph, &goals), "")
	testing.expect_value(t, goals["hand_R_IK_target"], "hand_R")
	skeleton, _ := domain.animgraph2_skeleton_of(graph)
	testing.expect_value(t, skeleton, "models/old.skel")
	testing.expect_value(t, len(domain.animgraph2_animations(graph)), 2)

	delete_key(&animations, "models/clips/aim.anim")
	_, error = domain.smartport_rebase_graph2(graph, "m.vmdl", "s.skel", animations, bones)
	testing.expect_value(t, error, "No ported clip for the source graph's animation models/clips/aim.anim")
}

@(test)
smartport_writes_an_animgraph2_skeleton_and_clips :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	compiled := parse(t, `<!-- kv3 encoding:text:version{e21c7f3c-8a33-41c5-9977-a76d3a32aa0d} format:generic:version{7412167c-06e9-4698-aff2-e63eb59037e7} -->
{
	m_maskDefinitions = [
		{ m_ID = "upper" m_primaryWeightList = { m_boneIDs = [ "spine_0", "hand_R", "Hand_R", "morph_x" ] m_weights = [ 0.5, 1.0, 0.25, 1.0 ] m_defaultFloatChannelWeight = 0.0 } },
		{ m_ID = "gone" m_primaryWeightList = { m_boneIDs = [ "morph_y" ] m_weights = [ 1.0 ] } },
		{ m_primaryWeightList = { m_boneIDs = [ "spine_0" ] } },
	]
}`)
	bones := make(map[string]string)
	bones["hand_R"] = "Hand_R"
	doc, error := domain.smartport_skeleton2("ported/x_skeleton.dmx", &compiled.root, bones, {"root", "spine_0", "Hand_R"})
	if !testing.expect_value(t, error, "") {
		return
	}
	testing.expect_value(t, kv3.text_of(&doc.root, "m_sourceFilename"), "ported/x_skeleton.dmx")
	masks := kv3.items_of(&doc.root, "m_boneMaskSetDefinitions")
	if !testing.expect_value(t, len(masks), 2) {
		return
	}
	upper := kv3.member(&masks[0], "m_primaryWeightList")
	ids := kv3.items_of(upper, "m_boneIDs")
	weights := kv3.items_of(upper, "m_weights")
	// Renamed, once each (the first wins), the bones the target lacks left out.
	testing.expect_value(t, len(ids), 2)
	testing.expect_value(t, ids[1].text, "Hand_R")
	testing.expect_value(t, kv3.number(&weights[1]), 1)
	testing.expect_value(t, kv3.number_of(upper, "m_defaultFloatChannelWeight", -1), 0)
	// A mask left with no bones keeps its name with a zero weight.
	gone := kv3.member(&masks[1], "m_primaryWeightList")
	testing.expect_value(t, kv3.items_of(gone, "m_boneIDs")[0].text, "root")
	testing.expect_value(t, kv3.number(&kv3.items_of(gone, "m_weights")[0]), 0)

	// A compiled clip's events in frames, the track that matches its sync
	// events marked and given their IDs.
	clip := parse(t, `<!-- kv3 encoding:text:version{e21c7f3c-8a33-41c5-9977-a76d3a32aa0d} format:generic:version{7412167c-06e9-4698-aff2-e63eb59037e7} -->
{
	m_nNumFrames = 21
	m_events = [
		{ m_startTime = 0.5 m_duration = 0.0 m_phase = 2 _class = "CFootEvent" },
		{ m_name = "AE_FOOTSTEP" m_startTime = 0.25 m_duration = 0.0 m_eventData = { attachment = "foot_L" } _class = "CGenericEvent" },
		{ m_startTime = 0.0 m_duration = 0.0 m_phase = 0 _class = "CFootEvent" },
	]
	m_syncTrack = { m_syncEvents = [ { m_startTime = 0.0 m_ID = 11 }, { m_startTime = 0.5 m_ID = 12 } ] }
}`)
	anim := domain.smartport_clip2("ported/run.dmx", "ported/x.skel", {additive_base = "ported/base.dmx", compiled = &clip.root, motion = domain.Animgraph2_Motion{x = true, y = true}})
	testing.expect_value(t, kv3.text_of(&anim.root, "m_additiveType"), "RelativeToClip")
	testing.expect_value(t, kv3.text_of(&anim.root, "m_additiveBaseFilename"), "ported/base.dmx")
	testing.expect(t, kv3.bool_of(&anim.root, "m_bExtractMotionTX") && !kv3.bool_of(&anim.root, "m_bExtractMotionRZ"), "x and y are extracted")
	tracks := kv3.items_of(&anim.root, "m_eventTracks")
	if !testing.expect_value(t, len(tracks), 2) {
		return
	}
	testing.expect_value(t, kv3.text_of(&tracks[0], "m_eventClassName"), "CFootEvent")
	testing.expect(t, kv3.bool_of(&tracks[0], "m_bIsSyncTrack"), "the foot events are the sync track")
	feet := kv3.items_of(&tracks[0], "m_events")
	testing.expect_value(t, kv3.number_of(&feet[0], "m_startTime"), 10)
	testing.expect_value(t, kv3.integer_of(&feet[0], "m_ID"), 12)
	testing.expect_value(t, kv3.integer_of(&feet[1], "m_ID"), 11)
	steps := kv3.items_of(&tracks[1], "m_events")
	testing.expect_value(t, kv3.number_of(&steps[0], "m_startTime"), 5)
	testing.expect_value(t, kv3.text_of(kv3.member(&steps[0], "m_eventData"), "attachment"), "foot_L")
	testing.expect(t, !kv3.bool_of(&tracks[1], "m_bIsSyncTrack"), "the footsteps are not")

	bad := parse(t, `{ m_flGlobalScale = 0 }`)
	_, scale_error := domain.animgraph2_clip_import_scale(&bad.root)
	testing.expect_value(t, scale_error, "The AnimGraph2 skeleton's global scale (0) isn't a positive number.")
}

// The install's Human: its folder of the citizen addon, or "".
@(private = "file")
human_engine :: proc() -> (engine, assets: string) {
	s := adapters.os_services()
	for e in usecases.every_engine(s) {
		folder := join(e.path, "addons/citizen/Assets")
		if os.exists(join(folder, "models/citizen_human/animgraphs/human.ag")) && os.exists(join(folder, "models/citizen_human/animgraphs/human.skel_c")) {
			return e.path, folder
		}
	}
	return "", ""
}

// Compiled clips decode to unit rotations on their skeleton's bones, the
// engine's own reference pose where nothing moves.
@(test)
smartport_decodes_compiled_animgraph2_clips :: proc(t: ^testing.T) {
	_, assets := human_engine()
	if assets == "" {
		return
	}
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	skel_data, _ := os.read_entire_file(join(assets, "models/citizen_human/animgraphs/human.skel_c"), context.allocator)
	skeleton, skeleton_error := resource.read_skeleton2(skel_data)
	if !testing.expect_value(t, skeleton_error, "") {
		return
	}
	testing.expect(t, skeleton.synthetic_root, "the Human's skeleton has a synthetic root")
	testing.expect(t, abs(skeleton.global_scale - 0.3937) < 1e-4, "centimetre art")
	clip_data, _ := os.read_entire_file(join(assets, "models/citizen_human/animations/clips/run_forward.anim_c"), context.allocator)
	clip, clip_error := resource.read_clip2(clip_data)
	if !testing.expect_value(t, clip_error, "") {
		return
	}
	testing.expect_value(t, clip.skeleton, "models/citizen_human/animgraphs/human.skel")
	testing.expect_value(t, clip.tracks, len(skeleton.bones))
	testing.expect(t, clip.frames > 10 && clip.duration > 0, "a run cycle")
	testing.expect_value(t, len(clip.root_motion), clip.frames)
	worst: f32
	for q in clip.rotations {
		worst = max(worst, abs(real(q) * real(q) + imag(q) * imag(q) + jmag(q) * jmag(q) + kmag(q) * kmag(q) - 1))
	}
	testing.expectf(t, worst < 1e-3, "rotations are unit quaternions (off by %v)", worst)
	// aim_matrix_01 is still in a run: it holds its reference pose.
	for b, i in skeleton.bones {
		if b.name == "aim_matrix_01" {
			for f in 0 ..< clip.frames {
				d := clip.translations[f * clip.tracks + i] - b.position
				testing.expect(t, math.sqrt(d.x * d.x + d.y * d.y + d.z * d.z) < 1e-3, "aim_matrix_01 holds its place")
			}
		}
	}
}

@(test)
retarget_plays_compiled_stock_walk_on_the_source_rig :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	engine, assets := human_engine()
	if engine == "" {
		return
	}
	s := adapters.os_services()
	source, problem := usecases.retarget_open(s, join(assets, "models/citizen_human/human.vmdl"), context.allocator, engine, images = false)
	if !testing.expect_value(t, problem, "") {
		return
	}
	for info, i in source.clips {
		if info.name != "walk_forward" {
			continue
		}
		clip, e := usecases.retarget_load_clip(s, source, i)
		if !testing.expect_value(t, e, "") || !testing.expect(t, clip.frames > 1 && clip.fps > 0, "not a playable walk") {
			return
		}
		testing.expect_value(t, clip.bone_count, len(source.skeleton.bones))
		for b, k in source.skeleton.bones {
			if b.name == "leg_upper_L" {
				a, z := clip.rotations[k], clip.rotations[(clip.frames / 2) * clip.bone_count + k]
				testing.expect(t, abs(real(conj(a) * z)) < 0.999, "the left leg stayed in the same pose")
				return
			}
		}
		testing.expect(t, false, "no left leg on the stock rig")
		return
	}
	testing.expect(t, false, "walk_forward missing from the graph")
}

// The Human's AnimGraph2 graph ported onto the Citizen, then the Citizen's
// clips added to that AnimGraph2 model.
@(test)
smartport_ports_animgraph2_graphs :: proc(t: ^testing.T) {
	engine, assets := human_engine()
	if engine == "" {
		return
	}
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	s := adapters.os_services()
	root := temp_folder(t)
	defer os.remove_all(root)
	project := join(root, "Assets")
	target := join(project, "models/targets/citizen.vmdl")
	put_file(t, target, read_text(join(assets, "models/citizen/citizen.vmdl")))

	setup, error := usecases.smartport_port(s, {source = "models/citizen_human/human.vmdl", graph = "models/citizen_human/animgraphs/human.ag", target = target, mode = .Setup, folder = "models/ported", name = "citizen_ag2", engine = engine})
	if !testing.expect_value(t, error, "") {
		return
	}
	testing.expect_value(t, setup.graph2_path, "models/ported/citizen_ag2_smart_port/graphs/citizen_ag2.ag")
	vmdl := parse(t, read_text(setup.model_file))
	testing.expect_value(t, kv3.text_of(domain.vmdl_root(&vmdl), domain.ANIMGRAPH2_VMDL_KEY), setup.graph2_path)
	graph := ag_parse(t, read_text(join(project, setup.graph2_path)))
	skeleton, _ := domain.animgraph2_skeleton_of(graph)
	testing.expect_value(t, skeleton, "models/ported/citizen_ag2_smart_port/animgraph2/citizen_ag2.skel")
	testing.expect(t, os.exists(join(project, skeleton)), "the skeleton is written")
	source_graph := ag_parse(t, read_text(join(assets, "models/citizen_human/animgraphs/human.ag")))
	played := domain.animgraph2_animations(graph)
	// Every clip the source graph plays but its variation overrides (each
	// drives another model, the copy drives one).
	copied := jsondoc.clone(source_graph)
	domain.animgraph2_copy_for_model(&copied, setup.model_path)
	testing.expect_value(t, len(played), len(domain.animgraph2_animations(copied)))
	for clip in played {
		testing.expectf(t, strings.has_prefix(clip, "models/ported/citizen_ag2_smart_port/animgraph2/clips/"), "%s is ported", clip)
		testing.expectf(t, os.exists(join(project, clip)), "%s is written", clip)
		doc := parse(t, read_text(join(project, clip)))
		testing.expectf(t, os.exists(join(project, kv3.text_of(&doc.root, "m_sourceFilename"))), "%s plays a written file", clip)
		if base := kv3.text_of(&doc.root, "m_additiveBaseFilename"); base != "" {
			testing.expectf(t, os.exists(join(project, base)), "%s's additive base is written", clip)
		}
	}
	for f in setup.files {
		testing.expectf(t, os.exists(join(project, f)), "%s was not written", f)
	}
	testing.expect(t, slice.contains(setup.files, setup.graph2_path), "the graph is listed")

	// Added onto that AnimGraph2 model: its .ag gets the selector.
	add, add_error := usecases.smartport_port(s, {source = "models/citizen/citizen.vmdl", target = setup.model_file, mode = .Add, folder = "models/ported", name = "citizen_ag2_add", engine = engine})
	if !testing.expect_value(t, add_error, "") {
		return
	}
	testing.expect_value(t, add.parameter, "hr_smartport_clip")
	testing.expect_value(t, add.graph_path, "")
	extended := ag_parse(t, read_text(join(project, add.graph2_path)))
	machines := make([dynamic]jsondoc.Value)
	ag_nodes(extended, "StateMachineNode", &machines)
	testing.expect(t, len(machines) > 0, "the selector is a state machine")
	for c in add.clips {
		testing.expectf(t, os.exists(join(project, fmt.tprintf("models/ported/citizen_ag2_add_smart_port/clips/%s.anim", c.name))), "%s has an .anim", c.name)
	}
}

@(test)
stock_picker_keeps_one_duplicate_among_the_selected_clips :: proc(t: ^testing.T) {
	catalog := usecases.Stock_Catalog{animations = {
		{name = "idle", graphs = {"base.ag"}, duplicate = -1},
		{name = "idle_2", graphs = {"alt.ag"}, duplicate = 0},
		{name = "idle_3", graphs = {"alt.ag"}, duplicate = 0},
		{name = "walk", graphs = {"alt.ag"}, duplicate = -1},
	}}
	filter := usecases.Stock_Filter{graph = "alt", dedupe = true}
	testing.expect(t, slice.equal(usecases.stock_filter(catalog, filter, context.temp_allocator), []int{1, 3}))
	filter.removed = {false, true, false, false}
	testing.expect(t, slice.equal(usecases.stock_filter(catalog, filter, context.temp_allocator), []int{2, 3}))
	filter = {choice = {only = {"idle_3"}}, dedupe = true}
	testing.expect(t, slice.equal(usecases.stock_filter(catalog, filter, context.temp_allocator), []int{2}))
}

@(test)
stock_variations_inherit_the_clip_loop_but_are_not_ported_in_setup :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	root := temp_folder(t)
	defer os.remove_all(root)

	text := `{"nodes":[
		{"_class":"AnimationClipNode","Loop":true,
		 "DefaultVariationData":{"AnimationName":"a/stand.anim"},
		 "Overrides":[{"AnimationName":{"Path":"a\\stand_alt.anim"}}]},
		{"_class":"AnimationPoseNode","DefaultVariationData":{"AnimationName":"a/pose.anim"}}
	]}`
	put_file(t, join(root, "actors.ag"), text)
	catalog, err := usecases.stock_animations(adapters.os_services(), {roots = {root}})
	if !testing.expect_value(t, err, "") {
		return
	}
	loops := usecases.stock_filter(catalog, {looping = true})
	testing.expect(t, slice.equal(loops, []int{0, 1}))
	played := domain.animgraph2_animations(ag_parse(t, text), variations = false)
	testing.expect(t, slice.equal(played, []string{"a/stand.anim", "a/pose.anim"}))
}

@(test)
stock_animations_survives_temp_allocator_destroy :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	s := adapters.os_services()
	root := temp_folder(t)
	defer os.remove_all(root)
	put_file(t, join(root, "models/test/test.ag"), AG_TARGET)

	scratch: virtual.Arena
	_ = virtual.arena_init_growing(&scratch)
	saved_temp := context.temp_allocator
	context.temp_allocator = virtual.arena_allocator(&scratch)
	catalog, err := usecases.stock_animations(s, {roots = {root}}, virtual.arena_allocator(&arena))
	context.temp_allocator = saved_temp
	// Destroy the call's scratch arena just as the GUI job thread does on return.
	virtual.arena_destroy(&scratch)

	if !testing.expect_value(t, err, "") {
		return
	}
	if !testing.expect_value(t, len(catalog.animations), 2) {
		return
	}
	a := catalog.animations[0]
	testing.expect_value(t, a.name, "idle")
	testing.expect_value(t, a.path, "models/clips/idle.anim")
	testing.expect_value(t, a.folder, "models/clips")
	testing.expect_value(t, len(a.graphs), 1)
	shown := usecases.stock_filter(catalog, {}, context.temp_allocator)
	testing.expect_value(t, len(shown), 2)
	filtered := usecases.stock_filter(catalog, {choice = {only = {"idle"}}}, context.temp_allocator)
	testing.expect_value(t, len(filtered), 1)
}
