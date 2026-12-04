package vmdl

// The Arm Retargeter's graphs (sbox-humanoid-hand-retargeter's HandAnimGraph,
// WeaponAnimGraph and AnimGraph2Writer): a hands graph playing one looping
// sequence, and a weapon graph whose state machine plays Idle, Fire, Reload,
// ReloadEmpty, Deploy and Holster on b_* parameters, written for AnimGraph1
// (.vanmgrph, KV3) or AnimGraph2 (.ag, JSON) with the same states and
// transitions. Bone names in a copied graph are renamed by a table, and the
// two-bone IK that holds the hands on the weapon is added where it is missing.

import "core:crypto/sha2"
import "core:fmt"
import "core:strings"

import "../kv3"
import "../../jsondoc"

GRAPH1_HEADER :: "<!-- kv3 encoding:text:version{e21c7f3c-8a33-41c5-9977-a76d3a32aa0d} format:animgraph2:version{0f7898b8-5471-45c4-9867-cd9c46bcfdb5} -->"

// Facepunch's easter_bonnet_anim.vanmgrph shape: a root playing one sequence.
@(private = "file")
HAND_GRAPH_TEMPLATE :: `<!-- kv3 encoding:text:version{e21c7f3c-8a33-41c5-9977-a76d3a32aa0d} format:animgraph2:version{0f7898b8-5471-45c4-9867-cd9c46bcfdb5} -->
{
	_class = "CAnimationGraph"
	m_nodeManager =
	{
		_class = "CAnimNodeManager"
		m_nodes =
		[
			{
				key =
				{
					m_id = 1120153906
				}
				value =
				{
					_class = "CRootAnimNode"
					m_sName = "Unnamed"
					m_vecPosition = [ 124.0, -136.0 ]
					m_nNodeID =
					{
						m_id = 1120153906
					}
					m_sNote = ""
					m_inputConnection =
					{
						m_nodeID =
						{
							m_id = 1270187183
						}
						m_outputID =
						{
							m_id = 4294967295
						}
					}
				}
			},
			{
				key =
				{
					m_id = 1270187183
				}
				value =
				{
					_class = "CSequenceAnimNode"
					m_sName = "Unnamed"
					m_vecPosition = [ -157.0, -148.0 ]
					m_nNodeID =
					{
						m_id = 1270187183
					}
					m_sNote = ""
					m_tagSpans = [  ]
					m_sequenceName = "bindPose"
					m_playbackSpeed = 1.0
					m_bLoop = true
				}
			},
		]
	}
	m_pParameterList =
	{
		_class = "CAnimParameterList"
		m_Parameters = [  ]
	}
	m_pTagManager =
	{
		_class = "CAnimTagManager"
		m_tags = [  ]
	}
	m_pMovementManager =
	{
		_class = "CAnimMovementManager"
		m_MotorList =
		{
			_class = "CAnimMotorList"
			m_motors = [  ]
		}
		m_MovementSettings =
		{
			_class = "CAnimMovementSettings"
			m_bShouldCalculateSlope = false
		}
	}
	m_pSettingsManager =
	{
		_class = "CAnimGraphSettingsManager"
		m_settingsGroups =
		[
			{
				_class = "CAnimGraphGeneralSettings"
				m_iGridSnap = 16
			},
		]
	}
	m_pActivityValuesList =
	{
		_class = "CActivityValueList"
		m_activities = [  ]
	}
	m_previewModels =
	[
		"models/hands.vmdl",
	]
	m_boneMergeModels = [  ]
	m_cameraSettings =
	{
		m_flFov = 60.0
		m_sLockBoneName = ""
		m_bLockCamera = false
		m_bViewModelCamera = false
	}
}
`

// The weapon graph's actions in state order, as the library names them.
WEAPON_ACTIONS := [6]string{"Idle", "Fire", "Reload", "ReloadEmpty", "Deploy", "Holster"}

// A sequence playing an action (an index into WEAPON_ACTIONS).
Weapon_Graph_Clip :: struct {
	action:   int,
	sequence: string,
}

WEAPON_PARAMETERS := [6]string{"b_attack", "b_reload", "b_empty", "b_deploy", "b_holster", "b_deploy_skip"}

@(private = "file")
kv_id :: proc(v: i64) -> kv3.Node {
	o := kv3.make_object()
	kv3.set(&o, "m_id", kv3.make_int(v))
	return o
}

@(private = "file")
kv_point :: proc(x, y: f64) -> kv3.Node {
	return kv3.make_numbers({x, y})
}

@(private = "file")
kv_connection :: proc(node: i64) -> kv3.Node {
	o := kv3.make_object()
	kv3.set(&o, "m_nodeID", kv_id(node))
	kv3.set(&o, "m_outputID", kv_id(4294967295))
	return o
}

@(private = "file")
Kv_Field :: struct {
	key:   string,
	value: kv3.Node,
}

@(private = "file")
kv_obj :: proc(fields: ..Kv_Field) -> kv3.Node {
	o := kv3.make_object()
	for f in fields {
		kv3.set(&o, f.key, f.value)
	}
	return o
}

@(private = "file")
kv_node :: proc(id: i64, value: kv3.Node) -> kv3.Node {
	return kv_obj({"key", kv_id(id)}, {"value", value})
}

@(private = "file")
graph_nodes :: proc(root: ^kv3.Node) -> ^kv3.Node {
	return kv3.member(kv3.member(root, "m_nodeManager"), "m_nodes")
}

// The hands graph: one looping sequence, previewed on the model.
write_hand_graph1 :: proc(sequence, model: string, allocator := context.allocator) -> string {
	context.allocator = allocator
	doc, _ := kv3.parse_document(HAND_GRAPH_TEMPLATE)
	return kv3.write_document(hand_graph1_doc(&doc, sequence, model))
}

@(private = "file")
hand_graph1_doc :: proc(doc: ^kv3.Document, sequence, model: string) -> kv3.Document {
	for &n in graph_nodes(&doc.root).items {
		value := kv3.member(&n, "value")
		if kv3.text_of(value, "_class") == "CSequenceAnimNode" {
			kv3.set(value, "m_sequenceName", kv3.make_string(sequence))
		}
	}
	models := kv3.make_array()
	append(&models.items, kv3.make_string(model))
	kv3.set(&doc.root, "m_previewModels", models)
	return doc^
}

// The weapon's action graph; it needs an Idle clip. Idle loops and the graph
// starts in Deploy when there is one; attack, reload and deploy reset by
// themselves, as the library's graph does.
write_weapon_graph1 :: proc(model: string, clips: []Weapon_Graph_Clip, allocator := context.allocator) -> (text: string, error: string) {
	context.allocator = allocator
	sequences: [6]string
	has: [6]bool
	for c in clips {
		if strings.trim_space(c.sequence) == "" {
			return "", "a weapon graph clip has no sequence"
		}
		sequences[c.action] = c.sequence
		has[c.action] = true
	}
	if !has[0] {
		return "", "A weapon graph requires an idle sequence."
	}
	doc, _ := kv3.parse_document(HAND_GRAPH_TEMPLATE)
	doc = hand_graph1_doc(&doc, sequences[0], model)
	nodes := graph_nodes(&doc.root)
	kept := nodes.items[0]
	kv3.set(kv3.member(&kept, "value"), "m_inputConnection", kv_connection(100))
	clear(&nodes.items)
	append(&nodes.items, kept)
	parameters := kv3.make_array()
	for p, i in WEAPON_PARAMETERS {
		append(&parameters.items, kv_obj(
			{"_class", kv3.make_string("CBoolAnimParameter")},
			{"m_name", kv3.make_string(p)},
			{"m_id", kv_id(500 + i64(i))},
			{"m_previewButton", kv3.make_string("ANIMPARAM_BUTTON_NONE")},
			{"m_bUseMostRecentValue", kv3.make_bool(false)},
			{"m_bAutoReset", kv3.make_bool(p == "b_attack" || p == "b_reload" || p == "b_deploy")},
			{"m_bDefaultValue", kv3.make_bool(false)},
		))
	}
	kv3.set(kv3.member(&doc.root, "m_pParameterList"), "m_Parameters", parameters)
	condition :: proc(parameter: int, value := true) -> kv3.Node {
		return kv_obj(
			{"_class", kv3.make_string("CParameterAnimCondition")},
			{"m_comparisonOp", kv3.make_int(0)},
			{"m_paramID", kv_id(500 + i64(parameter))},
			{"m_comparisonValue", kv_obj({"m_nType", kv3.make_int(1)}, {"m_data", kv3.make_bool(value)})},
		)
	}
	finished :: proc() -> kv3.Node {
		return kv_obj(
			{"_class", kv3.make_string("CFinishedCondition")},
			{"m_comparisonOp", kv3.make_int(0)},
			{"m_option", kv3.make_string("FinishedConditionOption_OnAlmostFinished")},
			{"m_bIsFinished", kv3.make_bool(true)},
		)
	}
	transition :: proc(destination: int, conditions: ..kv3.Node) -> kv3.Node {
		list := kv3.make_array()
		append(&list.items, ..conditions)
		return kv_obj(
			{"_class", kv3.make_string("CAnimStateTransition")},
			{"m_conditions", list},
			{"m_blendDuration", kv3.make_double(0.06)},
			{"m_destState", kv_id(200 + i64(destination))},
			{"m_bReset", kv3.make_bool(true)},
			{"m_resetCycleOption", kv3.make_string("Beginning")},
			{"m_flFixedCycleValue", kv3.make_double(0)},
			{"m_bBlendCycle", kv3.make_bool(false)},
			{"m_blendCurve", kv_obj({"m_vControlPoint1", kv_point(0.5, 0)}, {"m_vControlPoint2", kv_point(0.5, 1)})},
			{"m_bForceFootPlant", kv3.make_bool(false)},
			{"m_bDisabled", kv3.make_bool(false)},
			{"m_bRandomTimeBetween", kv3.make_bool(false)},
			{"m_flRandomTimeStart", kv3.make_double(0)},
			{"m_flRandomTimeEnd", kv3.make_double(0)},
		)
	}
	ATTACK, RELOAD, EMPTY, DEPLOY, HOLSTER, DEPLOY_SKIP :: 0, 1, 2, 3, 4, 5
	IDLE, FIRE, RELOAD_ACTION, RELOAD_EMPTY, DEPLOY_ACTION, HOLSTER_ACTION :: 0, 1, 2, 3, 4, 5
	states := kv3.make_array()
	initial := has[DEPLOY_ACTION] ? DEPLOY_ACTION : IDLE
	for action in 0 ..< 6 {
		if !has[action] {
			continue
		}
		sequence_id := 300 + i64(action)
		transitions := kv3.make_array()
		add :: proc(list: ^kv3.Node, t: kv3.Node) {append(&list.items, t)}
		if action == HOLSTER_ACTION {
			add(&transitions, transition(has[DEPLOY_ACTION] ? DEPLOY_ACTION : IDLE, condition(HOLSTER, false)))
		} else {
			if has[HOLSTER_ACTION] {
				add(&transitions, transition(HOLSTER_ACTION, condition(HOLSTER)))
			}
			if action == IDLE || action == FIRE {
				if has[RELOAD_EMPTY] {
					add(&transitions, transition(RELOAD_EMPTY, condition(RELOAD), condition(EMPTY)))
				}
				if has[RELOAD_ACTION] {
					if has[RELOAD_EMPTY] {
						add(&transitions, transition(RELOAD_ACTION, condition(RELOAD), condition(EMPTY, false)))
					} else {
						add(&transitions, transition(RELOAD_ACTION, condition(RELOAD)))
					}
				}
				if has[FIRE] {
					add(&transitions, transition(FIRE, condition(ATTACK)))
				}
				if has[DEPLOY_ACTION] {
					add(&transitions, transition(DEPLOY_ACTION, condition(DEPLOY)))
				}
			}
			if action == DEPLOY_ACTION {
				add(&transitions, transition(IDLE, condition(DEPLOY_SKIP)))
			}
			if action != IDLE {
				add(&transitions, transition(IDLE, finished()))
			}
		}
		append(&states.items, kv_obj(
			{"_class", kv3.make_string("CAnimState")},
			{"m_transitions", transitions},
			{"m_tags", kv3.make_array()},
			{"m_tagBehaviors", kv3.make_array()},
			{"m_name", kv3.make_string(WEAPON_ACTIONS[action])},
			{"m_inputConnection", kv_connection(sequence_id)},
			{"m_stateID", kv_id(200 + i64(action))},
			{"m_position", kv_point(f64(action * 180), 0)},
			{"m_bIsStartState", kv3.make_bool(action == initial)},
			{"m_bIsEndtState", kv3.make_bool(false)},
			{"m_bIsPassthrough", kv3.make_bool(false)},
			{"m_bIsRootMotionExclusive", kv3.make_bool(false)},
			{"m_bAlwaysEvaluate", kv3.make_bool(false)},
		))
		append(&nodes.items, kv_node(sequence_id, kv_obj(
			{"_class", kv3.make_string("CSequenceAnimNode")},
			{"m_sName", kv3.make_string(WEAPON_ACTIONS[action])},
			{"m_vecPosition", kv_point(-450, f64(action * 150))},
			{"m_nNodeID", kv_id(sequence_id)},
			{"m_sNote", kv3.make_string("Generated weapon and hand animation")},
			{"m_tagSpans", kv3.make_array()},
			{"m_sequenceName", kv3.make_string(sequences[action])},
			{"m_playbackSpeed", kv3.make_double(1)},
			{"m_bLoop", kv3.make_bool(action == IDLE)},
		)))
	}
	append(&nodes.items, kv_node(100, kv_obj(
		{"_class", kv3.make_string("CStateMachineAnimNode")},
		{"m_sName", kv3.make_string("Weapon actions")},
		{"m_vecPosition", kv_point(-100, 0)},
		{"m_nNodeID", kv_id(100)},
		{"m_sNote", kv3.make_string("Single clock for weapon and custom hands")},
		{"m_states", states},
		{"m_bBlockWaningTags", kv3.make_bool(false)},
		{"m_bLockStateWhenWaning", kv3.make_bool(false)},
	)))
	return kv3.write_document(doc), ""
}

// ---- AnimGraph2 -----------------------------------------------------------------------

// A resource an AnimGraph2 graph names: its .meta GUID and its path.
Graph_Resource :: struct {
	id, path: string,
}

@(private = "file")
Converter :: struct {
	model:      string,
	next:       int,
	parameters: map[i64][2]string,
	clips:      map[string]Graph_Resource,
	nodes:      map[i64]^kv3.Node,
}

// The library's identifiers: the first 16 bytes of SHA-256("model/n") as a
// .NET Guid prints them.
@(private = "file")
next_id :: proc(c: ^Converter) -> string {
	text := fmt.tprintf("%s/%d", c.model, c.next)
	c.next += 1
	h: sha2.Context_256
	sha2.init_256(&h)
	sha2.update(&h, transmute([]byte)text)
	digest: [32]byte
	sha2.final(&h, digest[:])
	b := digest
	order := [16]int{3, 2, 1, 0, 5, 4, 7, 6, 8, 9, 10, 11, 12, 13, 14, 15}
	hex := "0123456789abcdef"
	out := make([]byte, 36)
	o := 0
	for k, i in order {
		if i == 4 || i == 6 || i == 8 || i == 10 {
			out[o] = '-'
			o += 1
		}
		out[o], out[o + 1] = hex[b[k] >> 4], hex[b[k] & 15]
		o += 2
	}
	return string(out)
}

@(private = "file")
J_Field :: struct {
	key:   string,
	value: jsondoc.Value,
}

@(private = "file")
j_node :: proc(c: ^Converter, class: string, position: string, fields: ..J_Field) -> jsondoc.Object {
	o := make(jsondoc.Object)
	jsondoc.set(&o, "_class", class)
	for f in fields {
		jsondoc.set(&o, f.key, f.value)
	}
	jsondoc.set(&o, "Identifier", next_id(c))
	jsondoc.set(&o, "Position", position)
	jsondoc.set(&o, "HandleOffsets", make(jsondoc.Object))
	return o
}

@(private = "file")
j_ref :: proc(node: jsondoc.Object, output := "Result") -> jsondoc.Object {
	id, _ := jsondoc.get(node, "Identifier")
	r := make(jsondoc.Object)
	jsondoc.set(&r, "Identifier", id)
	jsondoc.set(&r, "Output", output)
	return r
}

@(private = "file")
j_add :: proc(list: ^jsondoc.Array, node: jsondoc.Object, output := "Result") -> jsondoc.Object {
	append(list, node)
	return j_ref(node, output)
}

@(private = "file")
j_num :: proc(v: f64) -> jsondoc.Number {
	return jsondoc.Number(fmt.tprintf("%v", v))
}

@(private = "file")
position_text :: proc(x, y: f64) -> string {
	return fmt.tprintf("%v,%v", x, y)
}

@(private = "file")
j_resource :: proc(r: Graph_Resource) -> jsondoc.Object {
	o := make(jsondoc.Object)
	jsondoc.set(&o, "Id", r.id)
	jsondoc.set(&o, "Path", r.path)
	return o
}

@(private = "file")
input_of :: proc(c: ^Converter, node: ^kv3.Node, key: string) -> (^kv3.Node, string) {
	id := kv3.integer_of(kv3.member(kv3.member(node, key), "m_nodeID"), "m_id")
	if n, ok := c.nodes[id]; ok {
		return n, ""
	}
	return nil, fmt.tprintf("Node '%s' plays node %d, which the graph doesn't have.", kv3.text_of(node, "m_sName"), id)
}

@(private = "file")
clip_node :: proc(c: ^Converter, list: ^jsondoc.Array, node: ^kv3.Node) -> (ref: jsondoc.Object, error: string) {
	class := kv3.text_of(node, "_class")
	if class != "CSequenceAnimNode" {
		return {}, fmt.tprintf("Node '%s' is a %s, which the AnimGraph2 writer doesn't support.", kv3.text_of(node, "m_sName"), class)
	}
	sequence := kv3.text_of(node, "m_sequenceName")
	animation, ok := c.clips[sequence]
	if !ok {
		return {}, fmt.tprintf("Sequence '%s' has no AnimGraph2 animation (.anim).", sequence)
	}
	variation := make(jsondoc.Object)
	jsondoc.set(&variation, "AnimationName", j_resource(animation))
	jsondoc.set(&variation, "SpeedMultiplier", j_num(kv3.number_of(node, "m_playbackSpeed", 1)))
	jsondoc.set(&variation, "StartSyncEventOffset", jsondoc.Number("0"))
	return j_add(list, j_node(c, "AnimationClipNode", position_text(0, 0),
		{"Loop", kv3.bool_of(node, "m_bLoop")},
		{"SampleRootMotion", false},
		{"DefaultVariationData", variation},
		{"Overrides", make(jsondoc.Array)},
	)), ""
}

@(private = "file")
sub_graph :: proc(list: jsondoc.Array, kind: string) -> jsondoc.Object {
	o := make(jsondoc.Object)
	jsondoc.set(&o, "Version", jsondoc.Number("1"))
	jsondoc.set(&o, "nodes", list)
	if kind != "" {
		jsondoc.set(&o, "Kind", kind)
	}
	return o
}

COLUMN :: 320
ROW :: 130

@(private = "file")
condition_node :: proc(c: ^Converter, conduit: ^jsondoc.Array, condition: ^kv3.Node, y: f64) -> (ref: jsondoc.Object, error: string) {
	switch kv3.text_of(condition, "_class") {
	case "CFinishedCondition":
		return j_add(conduit, j_node(c, "StateCompletedConditionNode", position_text(0, y), {"AtClipEnd", kv3.text_of(condition, "m_option") == "FinishedConditionOption_OnFinished"})), ""
	case "CParameterAnimCondition":
		id := kv3.integer_of(kv3.member(condition, "m_paramID"), "m_id")
		parameter, ok := c.parameters[id]
		if !ok {
			return {}, fmt.tprintf("A condition reads parameter %d, which the graph doesn't define.", id)
		}
		if op := kv3.integer_of(condition, "m_comparisonOp"); op != 0 {
			return {}, fmt.tprintf("Parameter '%s' is compared with operator %d; only equality is supported.", parameter[0], op)
		}
		value := j_add(conduit, j_node(c, "BoolParameterNode", position_text(0, y), {"ParameterIdentifier", parameter[1]}, {"ParameterName", parameter[0]}), "Value")
		if kv3.bool_of(kv3.member(condition, "m_comparisonValue"), "m_data") {
			return value, ""
		}
		return j_add(conduit, j_node(c, "NotNode", position_text(COLUMN, y), {"Value", value})), ""
	}
	return {}, fmt.tprintf("Condition %s isn't supported by the AnimGraph2 writer.", kv3.text_of(condition, "_class"))
}

@(private = "file")
transition_node :: proc(c: ^Converter, conduit: ^jsondoc.Array, transition: ^kv3.Node, name: string) -> (id: string, error: string) {
	row := len(conduit)
	conditions := make([dynamic]jsondoc.Object)
	for &k, i in kv3.items_of(transition, "m_conditions") {
		ref, e := condition_node(c, conduit, &k, f64((row + i) * ROW))
		if e != "" {
			return "", e
		}
		append(&conditions, ref)
	}
	condition: jsondoc.Object
	switch len(conditions) {
	case 0:
		condition = j_add(conduit, j_node(c, "ConstBoolNode", position_text(COLUMN, f64(row * ROW)), {"Value", true}))
	case 1:
		condition = conditions[0]
	case:
		inputs := make(jsondoc.Array)
		for k in conditions {
			o := make(jsondoc.Object)
			jsondoc.set(&o, "Input", k)
			append(&inputs, o)
		}
		condition = j_add(conduit, j_node(c, "AndNode", position_text(2 * COLUMN, f64(row * ROW)), {"Conditions", inputs}))
	}
	node := j_node(c, "TransitionNode", position_text(3 * COLUMN, f64(row * ROW)),
		{"Condition", condition},
		{"TransitionName", name},
		{"Duration", j_num(kv3.number_of(transition, "m_blendDuration", 0))},
		{"TimeMatch", string("None")},
		{"BlendWeightEasing", string("Linear")},
		{"RootMotionBlend", string("Blend")},
		{"CanBeForced", true},
	)
	append(conduit, node)
	v, _ := jsondoc.get(node, "Identifier")
	return v.(string), ""
}

@(private = "file")
state_machine :: proc(c: ^Converter, machine: ^kv3.Node) -> (node: jsondoc.Object, error: string) {
	states := kv3.items_of(machine, "m_states")
	if len(states) == 0 {
		return {}, "The AnimGraph1 state machine has no states."
	}
	names := make(map[i64]string)
	for &s in states {
		names[kv3.integer_of(kv3.member(&s, "m_stateID"), "m_id")] = kv3.text_of(&s, "m_name")
	}
	state_list := make(jsondoc.Array)
	Conduit :: struct {
		from, to: string,
		nodes:    jsondoc.Array,
	}
	conduits := make([dynamic]Conduit)
	for &state in states {
		name := kv3.text_of(&state, "m_name")
		order := make(jsondoc.Array)
		for &t in kv3.items_of(&state, "m_transitions") {
			target, ok := names[kv3.integer_of(kv3.member(&t, "m_destState"), "m_id")]
			if !ok {
				return {}, fmt.tprintf("A transition from '%s' leads to a state the graph doesn't have.", name)
			}
			// AnimGraph2 refuses a transition from a state to itself ("A
			// transition must connect different states"): a refire waits
			// for the state to finish.
			if target == name {
				continue
			}
			at := -1
			for k, i in conduits {
				if k.from == name && k.to == target {
					at = i
				}
			}
			if at < 0 {
				append(&conduits, Conduit{name, target, make(jsondoc.Array)})
				at = len(conduits) - 1
			}
			id, e := transition_node(c, &conduits[at].nodes, &t, fmt.tprintf("%s to %s", name, target))
			if e != "" {
				return {}, e
			}
			append(&order, id)
		}
		graph := make(jsondoc.Array)
		input, e := input_of(c, &state, "m_inputConnection")
		if e != "" {
			return {}, e
		}
		pose, clip_error := clip_node(c, &graph, input)
		if clip_error != "" {
			return {}, clip_error
		}
		inject_at(&graph, 0, j_node(c, "PoseResultNode", position_text(2 * COLUMN, 0), {"Pose", pose}))
		at := kv3.items_of(&state, "m_position")
		o := make(jsondoc.Object)
		jsondoc.set(&o, "Name", name)
		jsondoc.set(&o, "Type", string("BlendTree"))
		jsondoc.set(&o, "Events", make(jsondoc.Array))
		jsondoc.set(&o, "TimedEvents", make(jsondoc.Array))
		jsondoc.set(&o, "TransitionOrder", order)
		jsondoc.set(&o, "Position", position_text(kv3.number(&at[0]), kv3.number(&at[1])))
		jsondoc.set(&o, "Graph", sub_graph(graph, ""))
		append(&state_list, o)
	}
	start := &states[0]
	for &s in states {
		if kv3.bool_of(&s, "m_bIsStartState") {
			start = &s
			break
		}
	}
	conduit_list := make(jsondoc.Array)
	for k in conduits {
		o := make(jsondoc.Object)
		jsondoc.set(&o, "From", k.from)
		jsondoc.set(&o, "To", k.to)
		jsondoc.set(&o, "Graph", sub_graph(k.nodes, "TransitionConduit"))
		append(&conduit_list, o)
	}
	return j_node(c, "StateMachineNode", position_text(0, 0), {"States", state_list}, {"Conduits", conduit_list}, {"DefaultState", kv3.text_of(start, "m_name")}), ""
}

// An AnimGraph1 graph written by write_hand_graph1 or write_weapon_graph1 as
// an AnimGraph2 graph animating model on skeleton (a .skel); clips gives each
// sequence's .anim.
write_graph2_from_graph1 :: proc(graph1: string, model, skeleton: Graph_Resource, clips: map[string]Graph_Resource, allocator := context.allocator) -> (text: string, error: string) {
	context.allocator = allocator
	doc, parse_error := kv3.parse_document(graph1)
	if parse_error != "" {
		return "", parse_error
	}
	c := Converter {
		model      = model.path,
		parameters = make(map[i64][2]string),
		clips      = clips,
		nodes      = make(map[i64]^kv3.Node),
	}
	for &entry in graph_nodes(&doc.root).items {
		c.nodes[kv3.integer_of(kv3.member(&entry, "key"), "m_id")] = kv3.member(&entry, "value")
	}
	root: ^kv3.Node
	for _, n in c.nodes {
		if kv3.text_of(n, "_class") == "CRootAnimNode" {
			root = n
		}
	}
	if root == nil {
		return "", "The AnimGraph1 graph has no root node."
	}
	parameters := make(jsondoc.Array)
	for &p in kv3.items_of(kv3.member(&doc.root, "m_pParameterList"), "m_Parameters") {
		name := kv3.text_of(&p, "m_name")
		if kv3.text_of(&p, "_class") != "CBoolAnimParameter" {
			return "", fmt.tprintf("Parameter '%s' is a %s, which the AnimGraph2 writer doesn't support.", name, kv3.text_of(&p, "_class"))
		}
		identifier := next_id(&c)
		c.parameters[kv3.integer_of(kv3.member(&p, "m_id"), "m_id")] = {name, identifier}
		o := make(jsondoc.Object)
		jsondoc.set(&o, "Identifier", identifier)
		jsondoc.set(&o, "Name", name)
		jsondoc.set(&o, "RuntimeDefaultBool", kv3.bool_of(&p, "m_bDefaultValue"))
		jsondoc.set(&o, "Type", string("Bool"))
		append(&parameters, o)
	}
	list := make(jsondoc.Array)
	input, input_error := input_of(&c, root, "m_inputConnection")
	if input_error != "" {
		return "", input_error
	}
	pose: jsondoc.Object
	if kv3.text_of(input, "_class") == "CStateMachineAnimNode" {
		machine, e := state_machine(&c, input)
		if e != "" {
			return "", e
		}
		pose = j_add(&list, machine)
	} else {
		e: string
		if pose, e = clip_node(&c, &list, input); e != "" {
			return "", e
		}
	}
	inject_at(&list, 0, j_node(&c, "PoseResultNode", position_text(COLUMN, 0), {"Pose", pose}))
	out := make(jsondoc.Object)
	jsondoc.set(&out, "Version", jsondoc.Number("1"))
	jsondoc.set(&out, "Model", j_resource(model))
	jsondoc.set(&out, "Skeleton", j_resource(skeleton))
	jsondoc.set(&out, "parameters", parameters)
	jsondoc.set(&out, "nodes", list)
	return jsondoc.to_string(out), ""
}

// ---- copied graphs ----------------------------------------------------------------------

// Renames every string in an AnimGraph1 graph (KV3) equal to a key of names;
// how many it renamed.
rename_bones_graph1 :: proc(doc: ^kv3.Document, names: map[string]string) -> (count: int) {
	walk :: proc(n: ^kv3.Node, names: map[string]string, count: ^int) {
		#partial switch n.kind {
		case .String:
			if to, ok := names[n.text]; ok {
				n.text = to
				count^ += 1
			}
		case .Array:
			for &item in n.items {
				walk(&item, names, count)
			}
		case .Object:
			for &f in n.members {
				walk(&f.value, names, count)
			}
		}
	}
	walk(&doc.root, names, &count)
	return
}

// Renames every string in an AnimGraph2 graph (JSON) equal to a key of names;
// how many it renamed. Keys and identifiers are never bone names.
rename_bones_graph2 :: proc(value: ^jsondoc.Value, names: map[string]string) -> (count: int) {
	walk :: proc(v: ^jsondoc.Value, names: map[string]string, count: ^int) {
		#partial switch &x in v {
		case string:
			if to, ok := names[x]; ok {
				x = to
				count^ += 1
			}
		case jsondoc.Array:
			for &item in x {
				walk(&item, names, count)
			}
		case jsondoc.Object:
			for &m in x {
				walk(&m.value, names, count)
			}
		}
	}
	walk(value, names, &count)
	return
}

// The bone names an AnimGraph2 graph's IK nodes hold the hands with: each
// TwoBoneIKNode's effector and the bone its ConstBoneTargetNode aims at.
Graph2_Ik :: struct {
	effector, target: string,
}

graph2_ik :: proc(root: jsondoc.Value, allocator := context.allocator) -> []Graph2_Ik {
	context.allocator = allocator
	targets := make(map[string]string, 8, context.temp_allocator)
	effectors := make([dynamic][2]string, context.temp_allocator)
	walk :: proc(v: jsondoc.Value, targets: ^map[string]string, effectors: ^[dynamic][2]string) {
		#partial switch x in v {
		case jsondoc.Array:
			for item in x {
				walk(item, targets, effectors)
			}
		case jsondoc.Object:
			class_value, _ := jsondoc.get(x, "_class")
			class, _ := class_value.(string)
			id, _ := jsondoc.get(x, "Identifier")
			switch class {
			case "ConstBoneTargetNode":
				bone, _ := jsondoc.get(x, "Bone")
				ids, _ := id.(string)
				name, _ := bone.(string)
				targets[ids] = name
			case "TwoBoneIKNode":
				variation, _ := jsondoc.get(x, "DefaultVariationData")
				effector, _ := jsondoc.get(variation.(jsondoc.Object) or_else nil, "EffectorBone")
				target, _ := jsondoc.get(x, "EffectorTarget")
				target_id, _ := jsondoc.get(target.(jsondoc.Object) or_else nil, "Identifier")
				e, _ := effector.(string)
				t, _ := target_id.(string)
				append(effectors, [2]string{e, t})
			}
			for m in x {
				walk(m.value, targets, effectors)
			}
		}
	}
	walk(root, &targets, &effectors)
	out := make([dynamic]Graph2_Ik)
	for e in effectors {
		append(&out, Graph2_Ik{e[0], targets[e[1]]})
	}
	return out[:]
}

// Adds a ConstBoneTargetNode and a TwoBoneIKNode per (effector, target) pair
// to an AnimGraph2 graph's top level, between its result and the pose it
// shows, as the sandbox weapons' graphs hold their hands.
append_two_bone_ik_graph2 :: proc(root: ^jsondoc.Value, pairs: []Graph2_Ik, seed: string) -> (error: string) {
	top, ok := &root.(jsondoc.Object)
	if !ok {
		return "the graph is not an object"
	}
	nodes_value: ^jsondoc.Value
	for &m in top {
		if m.key == "nodes" {
			nodes_value = &m.value
		}
	}
	nodes, has_nodes := &nodes_value.(jsondoc.Array)
	if !has_nodes {
		return "the graph has no nodes"
	}
	result: ^jsondoc.Object
	for &n in nodes {
		o, is_object := &n.(jsondoc.Object)
		if !is_object {
			continue
		}
		class, _ := jsondoc.get(o^, "_class")
		if name, is_text := class.(string); is_text && name == "PoseResultNode" {
			result = o
		}
	}
	if result == nil {
		return "the graph has no PoseResultNode"
	}
	pose, _ := jsondoc.get(result^, "Pose")
	for p, i in pairs {
		target_id := node_id(seed, fmt.tprintf("ik target %d", i), context.allocator)
		ik_id := node_id(seed, fmt.tprintf("ik %d", i), context.allocator)
		target := make(jsondoc.Object)
		jsondoc.set(&target, "_class", string("ConstBoneTargetNode"))
		jsondoc.set(&target, "Bone", p.target)
		jsondoc.set(&target, "Identifier", target_id)
		jsondoc.set(&target, "Position", fmt.aprintf("%d,175", 1600 + 320 * i))
		jsondoc.set(&target, "HandleOffsets", make(jsondoc.Object))
		null_ref :: proc() -> jsondoc.Object {
			r := make(jsondoc.Object)
			jsondoc.set(&r, "Identifier", nil)
			jsondoc.set(&r, "Output", nil)
			return r
		}
		effector_target := make(jsondoc.Object)
		jsondoc.set(&effector_target, "Identifier", target_id)
		jsondoc.set(&effector_target, "Output", string("Target"))
		variation := make(jsondoc.Object)
		jsondoc.set(&variation, "EffectorBone", p.effector)
		jsondoc.set(&variation, "BlendTime", jsondoc.Number("0"))
		ik := make(jsondoc.Object)
		jsondoc.set(&ik, "_class", string("TwoBoneIKNode"))
		jsondoc.set(&ik, "Input", pose)
		jsondoc.set(&ik, "EffectorTarget", effector_target)
		jsondoc.set(&ik, "PoleTarget", null_ref())
		jsondoc.set(&ik, "Enable", null_ref())
		jsondoc.set(&ik, "Weight", null_ref())
		jsondoc.set(&ik, "BlendMode", string("Effector"))
		jsondoc.set(&ik, "IsTargetInWorldSpace", false)
		jsondoc.set(&ik, "SwivelMode", string("Parent"))
		jsondoc.set(&ik, "SwivelOffset", jsondoc.Number("0"))
		jsondoc.set(&ik, "ReferencePoseTwistWeight", jsondoc.Number("0"))
		jsondoc.set(&ik, "DefaultVariationData", variation)
		jsondoc.set(&ik, "Overrides", make(jsondoc.Array))
		jsondoc.set(&ik, "Identifier", ik_id)
		jsondoc.set(&ik, "Position", fmt.aprintf("%d,0", 1600 + 320 * i))
		jsondoc.set(&ik, "HandleOffsets", make(jsondoc.Object))
		append(nodes, target)
		append(nodes, ik)
		next := make(jsondoc.Object)
		jsondoc.set(&next, "Identifier", ik_id)
		jsondoc.set(&next, "Output", string("Result"))
		pose = next
	}
	jsondoc.set(result, "Pose", pose)
	return ""
}

// Every resource reference ({"Id", string("Path")} or a bare path) in an AnimGraph2
// graph whose path is a key of paths, pointed at its new resource.
repoint_resources_graph2 :: proc(value: ^jsondoc.Value, paths: map[string]Graph_Resource) -> (count: int) {
	walk :: proc(v: ^jsondoc.Value, paths: map[string]Graph_Resource, count: ^int) {
		#partial switch &x in v {
		case jsondoc.Array:
			for &item in x {
				walk(&item, paths, count)
			}
		case jsondoc.Object:
			path, has_path := jsondoc.get(x, "Path")
			_, has_id := jsondoc.get(x, "Id")
			if p, is_text := path.(string); has_path && has_id && is_text {
				if to, ok := paths[strings.to_lower(p, context.temp_allocator)]; ok {
					jsondoc.set(&x, "Id", to.id)
					jsondoc.set(&x, "Path", to.path)
					count^ += 1
					return
				}
			}
			for &m in x {
				if s, is_text := m.value.(string); is_text && (m.key == "AnimationName" || m.key == "Model" || m.key == "Skeleton" || m.key == "Graph") {
					if to, ok := paths[strings.to_lower(s, context.temp_allocator)]; ok {
						m.value = j_resource(to)
						count^ += 1
						continue
					}
				}
				walk(&m.value, paths, count)
			}
		}
	}
	walk(value, paths, &count)
	return
}
