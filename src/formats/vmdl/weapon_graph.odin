package vmdl

import "core:math"
import "core:slice"
import "core:strings"

import "../kv3"

// The Weapon Importer's action graph (WeaponGraphGenerator, AnimGraphBuilder
// and StateMachineBuilder): one state per action the weapon has, driven by
// the parameters Facepunch's first-person weapons use (b_attack, b_reload,
// b_empty, b_deploy, ironsights...), with shell-by-shell reloads looping two
// insert states while b_reload stays on.

Weapon_Slot :: enum u8 {
	Idle,
	Fire,
	Fire_Last,
	Fire_Ads,
	Dry_Fire,
	Reload,
	Reload_Empty,
	Reload_Start,
	Reload_Insert,
	Reload_End,
	Deploy,
	Holster,
	Inspect,
	Walk,
	Sprint,
	Ads_In,
	Ads_Idle,
	Ads_Out,
	Fire_Mode,
	Pump,
	Bolt,
	Melee,
	Jump,
	Attack2,
	Block_Start,
	Block,
	Block_End,
	Use,
	Use_Start,
	Use_Loop,
	Use_End,
	Throw,
}

Action_Graph_Clip :: struct {
	slot:     Weapon_Slot,
	sequence: string,
	loop:     bool,
	variants: []string,
	// A tactical reload fills the Reload slot only without a plain one.
	tactical: bool,
}

Weapon_Graph_Summary :: struct {
	states:     []string,
	parameters: []string,
	tags:       []string,
}

@(private = "file")
NO_OUTPUT :: i64(4294967295)

@(private = "file")
Builder :: struct {
	salt:       string,
	nodes:      kv3.Node,
	parameters: kv3.Node,
	tags:       kv3.Node,
	used:       map[i64]bool,
	param_ids:  map[string]i64,
	param_list: [dynamic]string,
	tag_ids:    map[string]i64,
}

@(private = "file")
State :: struct {
	name:           string,
	id:             i64,
	input:          i64,
	has_input:      bool,
	start:          bool,
	always:         bool,
	x, y:           f64,
	transitions:    kv3.Node,
	tags:           [dynamic]i64,
}

@(private = "file")
F :: struct {
	key:   string,
	value: kv3.Node,
}

@(private = "file")
o :: proc(fields: ..F) -> kv3.Node {
	n := kv3.make_object()
	for f in fields {
		kv3.set(&n, f.key, f.value)
	}
	return n
}

@(private = "file")
s :: proc(v: string) -> kv3.Node {return kv3.make_string(v)}
@(private = "file")
i :: proc(v: i64) -> kv3.Node {return kv3.make_int(v)}
@(private = "file")
d :: proc(v: f64) -> kv3.Node {return kv3.make_double(v)}
@(private = "file")
b :: proc(v: bool) -> kv3.Node {return kv3.make_bool(v)}
@(private = "file")
id_node :: proc(v: i64) -> kv3.Node {return o({"m_id", i(v)})}
@(private = "file")
pair :: proc(x, y: f64) -> kv3.Node {return kv3.make_numbers({x, y})}

@(private = "file")
round_to :: proc(v: f64, places: int) -> f64 {
	p := math.pow(10, f64(places))
	return math.round(v * p) / p
}

// FNV-1a of salt/name over UTF-16 units, as the library's IdFor.
@(private = "file")
id_for :: proc(g: ^Builder, name: string) -> i64 {
	h := u32(2166136261)
	text := strings.concatenate({g.salt, "/", name}, context.temp_allocator)
	for c in text {
		if c < 0x10000 {
			h ~= u32(c)
			h *= 16777619
		} else {
			// A surrogate pair, as .NET's string enumerates it.
			v := u32(c) - 0x10000
			for unit in ([2]u32{0xD800 + (v >> 10), 0xDC00 + (v & 0x3FF)}) {
				h ~= unit
				h *= 16777619
			}
		}
	}
	id := i64(h & 0x7FFFFFFF) | 0x10000000
	for g.used[id] {
		id = (id * 31 + 7) & 0x7FFFFFFF
	}
	g.used[id] = true
	return id
}

@(private = "file")
bool_param :: proc(g: ^Builder, name: string, auto_reset: bool) -> i64 {
	if id, ok := g.param_ids[name]; ok {
		return id
	}
	id := id_for(g, strings.concatenate({"param:", name}, context.temp_allocator))
	g.param_ids[name] = id
	append(&g.param_list, name)
	append(&g.parameters.items, o({"_class", s("CBoolAnimParameter")}, {"m_name", s(name)}, {"m_id", id_node(id)}, {"m_previewButton", s("ANIMPARAM_BUTTON_NONE")}, {"m_bUseMostRecentValue", b(false)}, {"m_bAutoReset", b(auto_reset)}, {"m_bDefaultValue", b(false)}))
	return id
}

@(private = "file")
float_param :: proc(g: ^Builder, name: string, lo, hi, def: f32) -> i64 {
	if id, ok := g.param_ids[name]; ok {
		return id
	}
	id := id_for(g, strings.concatenate({"param:", name}, context.temp_allocator))
	g.param_ids[name] = id
	append(&g.param_list, name)
	append(&g.parameters.items, o({"_class", s("CFloatAnimParameter")}, {"m_name", s(name)}, {"m_id", id_node(id)}, {"m_previewButton", s("ANIMPARAM_BUTTON_NONE")}, {"m_bUseMostRecentValue", b(false)}, {"m_bAutoReset", b(false)}, {"m_fDefaultValue", d(f64(def))}, {"m_fMinValue", d(f64(lo))}, {"m_fMaxValue", d(f64(hi))}))
	return id
}

@(private = "file")
enum_param :: proc(g: ^Builder, name: string, options: []string) -> i64 {
	if id, ok := g.param_ids[name]; ok {
		return id
	}
	id := id_for(g, strings.concatenate({"param:", name}, context.temp_allocator))
	g.param_ids[name] = id
	append(&g.param_list, name)
	list := kv3.make_array()
	for option in options {
		append(&list.items, s(option))
	}
	append(&g.parameters.items, o({"_class", s("CEnumAnimParameter")}, {"m_name", s(name)}, {"m_id", id_node(id)}, {"m_previewButton", s("ANIMPARAM_BUTTON_NONE")}, {"m_bUseMostRecentValue", b(false)}, {"m_bAutoReset", b(false)}, {"m_defaultValue", i(0)}, {"m_enumOptions", list}))
	return id
}

@(private = "file")
tag :: proc(g: ^Builder, name: string, event: bool) -> i64 {
	if id, ok := g.tag_ids[name]; ok {
		return id
	}
	id := id_for(g, strings.concatenate({"tag:", name}, context.temp_allocator))
	g.tag_ids[name] = id
	append(&g.tags.items, o({"_class", s(event ? "CEventAnimTag" : "CStringAnimTag")}, {"m_name", s(name)}, {"m_tagID", id_node(id)}))
	return id
}

@(private = "file")
connection :: proc(node: i64) -> kv3.Node {
	return o({"m_nodeID", id_node(node)}, {"m_outputID", id_node(NO_OUTPUT)})
}

@(private = "file")
node_base :: proc(class, name: string, id: i64, x, y: f64) -> kv3.Node {
	return o({"_class", s(class)}, {"m_sName", s(name)}, {"m_vecPosition", pair(x, y)}, {"m_nNodeID", id_node(id)}, {"m_sNote", s("")})
}

@(private = "file")
add_node :: proc(g: ^Builder, id: i64, value: kv3.Node) {
	append(&g.nodes.items, o({"key", id_node(id)}, {"value", value}))
}

@(private = "file")
Span :: struct {
	tag:             i64,
	start, duration: f32,
}

@(private = "file")
sequence_node :: proc(g: ^Builder, label, sequence: string, loop: bool, x, y: f64, spans: []Span = nil) -> i64 {
	id := id_for(g, strings.concatenate({"seq:", label}, context.temp_allocator))
	n := node_base("CSequenceAnimNode", label, id, x, y)
	list := kv3.make_array()
	for sp in spans {
		append(&list.items, o({"_class", s("CAnimTagSpan")}, {"m_id", id_node(sp.tag)}, {"m_fStartCycle", d(round_to(f64(clamp(sp.start, 0, 1)), 6))}, {"m_fDuration", d(round_to(f64(clamp(sp.duration, 0, 1)), 6))}))
	}
	kv3.set(&n, "m_tagSpans", list)
	kv3.set(&n, "m_sequenceName", s(sequence))
	kv3.set(&n, "m_playbackSpeed", d(1))
	kv3.set(&n, "m_bLoop", b(loop))
	add_node(g, id, n)
	return id
}

@(private = "file")
speed_scale :: proc(g: ^Builder, label: string, input, param: i64, x, y: f64) -> i64 {
	id := id_for(g, strings.concatenate({"speed:", label}, context.temp_allocator))
	n := node_base("CSpeedScaleAnimNode", label, id, x, y)
	kv3.set(&n, "m_inputConnection", connection(input))
	kv3.set(&n, "m_param", id_node(param))
	add_node(g, id, n)
	return id
}

@(private = "file")
Machine :: struct {
	g:      ^Builder,
	states: [dynamic]^State,
}

@(private = "file")
add_state :: proc(m: ^Machine, name: string, input: i64, has_input: bool, x, y: f64, start := false, always := false) -> ^State {
	st := new(State, context.temp_allocator)
	st^ = {
		name        = name,
		id          = id_for(m.g, strings.concatenate({"state:", name}, context.temp_allocator)),
		input       = input,
		has_input   = has_input,
		start       = start,
		always      = always,
		x           = x,
		y           = y,
		transitions = kv3.make_array(),
		tags        = make([dynamic]i64, context.temp_allocator),
	}
	append(&m.states, st)
	return st
}

@(private = "file")
transition :: proc(from, to: ^State, blend: f32, reset: bool, conditions: ..kv3.Node) {
	list := kv3.make_array()
	append(&list.items, ..conditions)
	append(&from.transitions.items, o(
		{"_class", s("CAnimStateTransition")},
		{"m_conditions", list},
		{"m_blendDuration", d(round_to(f64(blend), 4))},
		{"m_destState", id_node(to.id)},
		{"m_bReset", b(reset)},
		{"m_resetCycleOption", s("Beginning")},
		{"m_flFixedCycleValue", d(0)},
		{"m_bBlendCycle", b(false)},
		{"m_blendCurve", o({"m_vControlPoint1", pair(0.5, 0)}, {"m_vControlPoint2", pair(0.5, 1)})},
		{"m_bForceFootPlant", b(false)},
		{"m_bDisabled", b(false)},
		{"m_bRandomTimeBetween", b(false)},
		{"m_flRandomTimeStart", d(0)},
		{"m_flRandomTimeEnd", d(0)},
	))
}

@(private = "file")
Compare :: enum i64 {
	Equal          = 0,
	Not_Equal      = 1,
	Greater        = 2,
	Greater_Equal  = 3,
	Less           = 4,
	Less_Equal     = 5,
}

@(private = "file")
c_bool :: proc(param: i64, value: bool) -> kv3.Node {
	return o({"_class", s("CParameterAnimCondition")}, {"m_comparisonOp", i(0)}, {"m_paramID", id_node(param)}, {"m_comparisonValue", o({"m_nType", i(1)}, {"m_data", b(value)})})
}

@(private = "file")
c_enum :: proc(param: i64, op: Compare, value: i64) -> kv3.Node {
	return o({"_class", s("CParameterAnimCondition")}, {"m_comparisonOp", i(i64(op))}, {"m_paramID", id_node(param)}, {"m_comparisonValue", o({"m_nType", i(2)}, {"m_data", i(value)})})
}

@(private = "file")
c_float :: proc(param: i64, op: Compare, value: f32) -> kv3.Node {
	return o({"_class", s("CParameterAnimCondition")}, {"m_comparisonOp", i(i64(op))}, {"m_paramID", id_node(param)}, {"m_comparisonValue", o({"m_nType", i(4)}, {"m_data", d(round_to(f64(value), 4))})})
}

@(private = "file")
c_finished :: proc() -> kv3.Node {
	return o({"_class", s("CFinishedCondition")}, {"m_comparisonOp", i(0)}, {"m_option", s("FinishedConditionOption_OnAlmostFinished")}, {"m_bIsFinished", b(true)})
}

@(private = "file")
c_tag :: proc(t: i64, active: bool) -> kv3.Node {
	return o({"_class", s("CTagCondition")}, {"m_comparisonOp", i(0)}, {"m_tagID", id_node(t)}, {"m_comparisonValue", b(active)})
}

@(private = "file")
QUICK_BLEND :: f32(0.05)
@(private = "file")
BLEND :: f32(0.15)
@(private = "file")
LOCOMOTION_BLEND :: f32(0.25)
@(private = "file")
HOLSTER_FINISH_CYCLE :: f32(0.9)
@(private = "file")
INSERT_CYCLE :: f32(0.55)

// The graph for a weapon's clips (WeaponGraphGenerator.Generate); error when
// there is no idle clip to build it around. camera_bone locks the editor's
// preview camera to the viewmodel's camera ("" for none).
write_weapon_action_graph :: proc(weapon_name: string, clips: []Action_Graph_Clip, camera_bone: string, preview_model: string, allocator := context.allocator) -> (text: string, summary: Weapon_Graph_Summary, error: string) {
	context.allocator = allocator
	g := Builder {
		salt       = weapon_name,
		nodes      = kv3.make_array(),
		parameters = kv3.make_array(),
		tags       = kv3.make_array(),
		used       = make(map[i64]bool, 64, context.temp_allocator),
		param_ids  = make(map[string]i64, 32, context.temp_allocator),
		param_list = make([dynamic]string, context.temp_allocator),
		tag_ids    = make(map[string]i64, 16, context.temp_allocator),
	}
	by_slot: [Weapon_Slot]Action_Graph_Clip
	has_slot: [Weapon_Slot]bool
	// A plain reload beats a tactical one; the first clip per slot wins.
	for pass in 0 ..< 2 {
		for c in clips {
			if c.sequence == "" || c.tactical != (pass == 1) || c.slot == .Walk || c.slot == .Sprint {
				continue
			}
			if !has_slot[c.slot] {
				by_slot[c.slot], has_slot[c.slot] = c, true
			}
		}
	}
	if !has_slot[.Idle] {
		return "", {}, "The weapon has no idle animation to build the graph around."
	}
	has :: proc(h: ^[Weapon_Slot]bool, sl: Weapon_Slot) -> bool {return h[sl]}
	busy := tag(&g, "Busy", false)
	has_ads := has_slot[.Ads_Idle] || has_slot[.Ads_In]
	aiming := has_ads ? tag(&g, "Aiming", false) : 0
	holstering := has_slot[.Holster] ? tag(&g, "Holstering", false) : 0
	discouraged := tag(&g, "attack_discouraged", true)
	holster_finished := has_slot[.Holster] ? tag(&g, "holster_finished", true) : 0
	shell_reload := has_slot[.Reload_Insert]
	reload_increment := shell_reload ? tag(&g, "reload_increment", true) : 0

	p_attack := has_slot[.Fire] || has_slot[.Fire_Ads] || (has_slot[.Melee] && !has_slot[.Fire]) ? bool_param(&g, "b_attack", true) : 0
	p_dry := has_slot[.Dry_Fire] ? bool_param(&g, "b_attack_dry", true) : 0
	p_empty := has_slot[.Reload_Empty] || has_slot[.Fire_Last] ? bool_param(&g, "b_empty", false) : 0
	has_reload := has_slot[.Reload] || has_slot[.Reload_Empty] || shell_reload
	p_reload := has_reload ? bool_param(&g, "b_reload", !shell_reload) : 0
	p_speed_reload := has_reload ? float_param(&g, "speed_reload", 0.1, 4, 1) : 0
	p_skip := has_slot[.Deploy] ? bool_param(&g, "b_deploy_skip", false) : 0
	p_speed_deploy := has_slot[.Deploy] ? float_param(&g, "speed_deploy", 0.1, 4, 1) : 0
	p_holster := has_slot[.Holster] ? bool_param(&g, "b_holster", false) : 0
	p_inspect := has_slot[.Inspect] ? bool_param(&g, "b_inspect", true) : 0
	p_sprint := has_slot[.Sprint] ? bool_param(&g, "b_sprint", false) : 0
	p_bob := has_slot[.Walk] ? float_param(&g, "move_bob", 0, 1, 0) : 0
	p_iron := has_ads ? enum_param(&g, "ironsights", {"None", "Normal"}) : 0
	p_speed_iron := has_ads ? float_param(&g, "speed_ironsights", 0.1, 4, 1) : 0
	p_mode := has_slot[.Fire_Mode] ? bool_param(&g, "b_firemode", true) : 0
	p_pump := has_slot[.Pump] || has_slot[.Bolt] ? bool_param(&g, "b_pump", true) : 0
	p_melee := has_slot[.Melee] && has_slot[.Fire] ? bool_param(&g, "b_melee", true) : 0
	p_jump := has_slot[.Jump] ? bool_param(&g, "b_jump", true) : 0
	p_attack2 := has_slot[.Attack2] ? bool_param(&g, "b_attack2", true) : 0
	has_block := has_slot[.Block] || has_slot[.Block_Start]
	p_block := has_block ? bool_param(&g, "b_block", false) : 0
	held_use := has_slot[.Use_Loop] || (has_slot[.Use_Start] && has_slot[.Use_End])
	p_use := has_slot[.Use] || has_slot[.Use_Start] || has_slot[.Use_Loop] ? bool_param(&g, "b_use", !held_use) : 0
	p_throw := has_slot[.Throw] ? bool_param(&g, "b_throw", true) : 0
	variant_count := 1
	for sl in ([3]Weapon_Slot{.Fire, .Melee, .Attack2}) {
		if has_slot[sl] {
			variant_count = max(variant_count, 1 + len(by_slot[sl].variants))
		}
	}
	p_variant: i64 = 0
	if variant_count > 1 {
		options := make([]string, variant_count, context.temp_allocator)
		for k in 0 ..< variant_count {
			options[k] = int_text(k + 1)
		}
		p_variant = enum_param(&g, "attack_variant", options)
	}

	m := Machine{&g, make([dynamic]^State, context.temp_allocator)}
	y := f64(0)
	column := 0
	state_names := make([dynamic]string, context.temp_allocator)
	Ctx :: struct {
		g:          ^Builder,
		m:          ^Machine,
		y:          ^f64,
		column:     ^int,
		names:      ^[dynamic]string,
		by_slot:    ^[Weapon_Slot]Action_Graph_Clip,
	}
	ctx := Ctx{&g, &m, &y, &column, &state_names, &by_slot}
	node :: proc(c: Ctx, sl: Weapon_Slot, speed: i64 = 0, spans: []Span = nil) -> i64 {
		seq := c.by_slot[sl]
		n := sequence_node(c.g, seq.sequence, seq.sequence, seq.loop, -600, c.y^, spans)
		c.y^ += 96
		return speed != 0 ? speed_scale(c.g, strings.concatenate({seq.sequence, " speed"}, context.temp_allocator), n, speed, -380, c.y^ - 96) : n
	}
	variant_node :: proc(c: Ctx, sequence: string) -> i64 {
		n := sequence_node(c.g, sequence, sequence, false, -600, c.y^)
		c.y^ += 96
		return n
	}
	state :: proc(c: Ctx, name: string, input: i64, start := false, tags: ..i64) -> ^State {
		col := c.column^
		st := add_state(c.m, name, input, true, f64(200 + (col % 4) * 220), f64(80 + (col / 4) * 140), start)
		c.column^ += 1
		for t in tags {
			if t != 0 {
				append(&st.tags, t)
			}
		}
		append(c.names, name)
		return st
	}
	first :: proc(p_variant: i64, seq: Action_Graph_Clip, conditions: ..kv3.Node) -> []kv3.Node {
		out := make([dynamic]kv3.Node, context.temp_allocator)
		append(&out, ..conditions)
		if p_variant != 0 && len(seq.variants) > 0 {
			append(&out, c_enum(p_variant, .Equal, 0))
		}
		return out[:]
	}
	idle := state(ctx, "Idle", node(ctx, .Idle), !has_slot[.Deploy])
	any := add_state(&m, "Any", 0, false, 40, -80, false, true)

	deploy: ^State
	if has_slot[.Deploy] {
		deploy = state(ctx, "Deploy", node(ctx, .Deploy, p_speed_deploy, {{discouraged, 0, 0.9}}), true, busy)
		transition(deploy, idle, BLEND, false, c_finished())
		transition(deploy, idle, QUICK_BLEND, false, c_bool(p_skip, true))
		p_deploy := bool_param(&g, "b_deploy", true)
		transition(any, deploy, 0, true, c_bool(p_deploy, true))
	}
	if has_slot[.Holster] {
		holster := state(ctx, "Holster", node(ctx, .Holster, 0, {{holster_finished, HOLSTER_FINISH_CYCLE, 0.02}, {discouraged, 0, 1}}), false, busy, holstering)
		transition(any, holster, BLEND, true, c_bool(p_holster, true), c_tag(holstering, false))
		transition(holster, deploy != nil ? deploy : idle, BLEND, true, c_bool(p_holster, false))
	}
	ads_idle: ^State
	if has_ads {
		ads_role: Weapon_Slot = has_slot[.Ads_Idle] ? .Ads_Idle : .Ads_In
		ads_idle = state(ctx, "Aim", node(ctx, ads_role), false, aiming)
		if has_slot[.Ads_In] && ads_role == .Ads_Idle {
			aim_in := state(ctx, "Aim In", node(ctx, .Ads_In, p_speed_iron), false, aiming)
			transition(idle, aim_in, QUICK_BLEND, true, c_enum(p_iron, .Not_Equal, 0))
			transition(aim_in, ads_idle, QUICK_BLEND, false, c_finished())
			transition(aim_in, idle, BLEND, false, c_enum(p_iron, .Equal, 0))
		} else {
			transition(idle, ads_idle, BLEND, true, c_enum(p_iron, .Not_Equal, 0))
		}
		if has_slot[.Ads_Out] {
			aim_out := state(ctx, "Aim Out", node(ctx, .Ads_Out, p_speed_iron))
			transition(ads_idle, aim_out, QUICK_BLEND, true, c_enum(p_iron, .Equal, 0))
			transition(aim_out, idle, BLEND, false, c_finished())
			transition(aim_out, ads_idle, QUICK_BLEND, true, c_enum(p_iron, .Not_Equal, 0))
		} else {
			transition(ads_idle, idle, BLEND, false, c_enum(p_iron, .Equal, 0))
		}
		if has_slot[.Fire_Ads] && p_attack != 0 {
			fire_ads := state(ctx, "Fire Aimed", node(ctx, .Fire_Ads), false, aiming)
			transition(any, fire_ads, 0, true, c_bool(p_attack, true), c_tag(aiming, true), c_tag(busy, false))
			transition(fire_ads, ads_idle, BLEND, false, c_finished())
		}
	}
	if has_reload && !shell_reload {
		if has_slot[.Reload_Empty] {
			empty := state(ctx, "Reload Empty", node(ctx, .Reload_Empty, p_speed_reload, {{discouraged, 0, 0.9}}), false, busy)
			transition(any, empty, BLEND, true, c_bool(p_reload, true), c_bool(p_empty, true), c_tag(busy, false))
			transition(empty, idle, BLEND, false, c_finished())
		}
		reload_role: Weapon_Slot = has_slot[.Reload] ? .Reload : .Reload_Empty
		reload := state(ctx, "Reload", node(ctx, reload_role, p_speed_reload, {{discouraged, 0, 0.9}}), false, busy)
		transition(any, reload, BLEND, true, c_bool(p_reload, true), c_tag(busy, false))
		transition(reload, idle, BLEND, false, c_finished())
	} else if shell_reload {
		insert_seq := by_slot[.Reload_Insert]
		start: ^State
		if has_slot[.Reload_Start] {
			start = state(ctx, "Reload Start", node(ctx, .Reload_Start, p_speed_reload), false, busy)
		}
		insert_a := state(ctx, "Reload Insert A", sequence_node(&g, "reload_insert_a", insert_seq.sequence, false, -600, y, {{reload_increment, INSERT_CYCLE, 0.02}}), false, busy)
		y += 96
		insert_b := state(ctx, "Reload Insert B", sequence_node(&g, "reload_insert_b", insert_seq.sequence, false, -600, y, {{reload_increment, INSERT_CYCLE, 0.02}}), false, busy)
		y += 96
		end: ^State
		if has_slot[.Reload_End] {
			end = state(ctx, "Reload End", node(ctx, .Reload_End, p_speed_reload), false, busy)
		}
		after := end != nil ? end : idle
		entry := start != nil ? start : insert_a
		transition(any, entry, BLEND, true, c_bool(p_reload, true), c_tag(busy, false))
		if start != nil {
			transition(start, insert_a, QUICK_BLEND, true, c_finished(), c_bool(p_reload, true))
			transition(start, after, BLEND, true, c_finished(), c_bool(p_reload, false))
		}
		transition(insert_a, insert_b, QUICK_BLEND, true, c_finished(), c_bool(p_reload, true))
		transition(insert_b, insert_a, QUICK_BLEND, true, c_finished(), c_bool(p_reload, true))
		transition(insert_a, after, BLEND, true, c_finished(), c_bool(p_reload, false))
		transition(insert_b, after, BLEND, true, c_finished(), c_bool(p_reload, false))
		if end != nil {
			transition(end, idle, BLEND, false, c_finished())
		}
		if (has_slot[.Reload] || has_slot[.Reload_Empty]) && p_empty != 0 {
			full_role: Weapon_Slot = has_slot[.Reload_Empty] ? .Reload_Empty : .Reload
			full := state(ctx, "Reload Full", node(ctx, full_role, p_speed_reload), false, busy)
			transition(any, full, BLEND, true, c_bool(p_reload, true), c_bool(p_empty, true), c_tag(busy, false))
			transition(full, idle, BLEND, false, c_finished())
		}
	}
	if p_dry != 0 {
		dry := state(ctx, "Dry Fire", node(ctx, .Dry_Fire))
		transition(any, dry, 0, true, c_bool(p_dry, true), c_tag(busy, false))
		transition(dry, idle, BLEND, false, c_finished())
	}
	if has_slot[.Fire] && p_attack != 0 {
		hip_only := ads_idle != nil && !has_slot[.Fire_Ads]
		fire := state(ctx, "Fire", node(ctx, .Fire))
		for v, k in by_slot[.Fire].variants {
			other := state(ctx, strings.concatenate({"Fire ", int_text(k + 2)}, context.temp_allocator), variant_node(ctx, v))
			transition(any, other, 0, true, c_bool(p_attack, true), c_enum(p_variant, .Equal, i64(k + 1)), c_tag(busy, false))
			transition(other, idle, BLEND, false, c_finished())
		}
		if has_slot[.Fire_Last] && p_empty != 0 {
			last := state(ctx, "Fire Last", node(ctx, .Fire_Last))
			if hip_only {
				transition(any, last, 0, true, c_bool(p_attack, true), c_bool(p_empty, true), c_tag(busy, false), c_tag(aiming, false))
			} else {
				transition(any, last, 0, true, c_bool(p_attack, true), c_bool(p_empty, true), c_tag(busy, false))
			}
			transition(last, idle, BLEND, false, c_finished())
		}
		if hip_only {
			transition(any, fire, 0, true, ..first(p_variant, by_slot[.Fire], c_bool(p_attack, true), c_tag(busy, false), c_tag(aiming, false)))
		} else {
			transition(any, fire, 0, true, ..first(p_variant, by_slot[.Fire], c_bool(p_attack, true), c_tag(busy, false)))
		}
		if has_slot[.Pump] || has_slot[.Bolt] {
			role: Weapon_Slot = has_slot[.Pump] ? .Pump : .Bolt
			action := state(ctx, role == .Pump ? "Pump" : "Bolt", node(ctx, role), false, busy)
			transition(any, action, BLEND, true, c_bool(p_pump, true), c_tag(busy, false))
			transition(action, idle, BLEND, false, c_finished())
		}
		if ads_idle != nil {
			transition(fire, ads_idle, BLEND, false, c_finished(), c_enum(p_iron, .Not_Equal, 0))
		}
		transition(fire, idle, BLEND, false, c_finished())
	} else if has_slot[.Melee] && p_attack != 0 {
		swing := state(ctx, "Melee", node(ctx, .Melee))
		transition(any, swing, 0, true, ..first(p_variant, by_slot[.Melee], c_bool(p_attack, true), c_tag(busy, false)))
		transition(swing, idle, BLEND, false, c_finished())
		for v, k in by_slot[.Melee].variants {
			other := state(ctx, strings.concatenate({"Melee ", int_text(k + 2)}, context.temp_allocator), variant_node(ctx, v))
			transition(any, other, 0, true, c_bool(p_attack, true), c_enum(p_variant, .Equal, i64(k + 1)), c_tag(busy, false))
			transition(other, idle, BLEND, false, c_finished())
		}
	}
	if p_attack2 != 0 {
		heavy := state(ctx, "Heavy Attack", node(ctx, .Attack2), false, busy)
		transition(any, heavy, QUICK_BLEND, true, ..first(p_variant, by_slot[.Attack2], c_bool(p_attack2, true), c_tag(busy, false)))
		transition(heavy, idle, BLEND, false, c_finished())
		for v, k in by_slot[.Attack2].variants {
			other := state(ctx, strings.concatenate({"Heavy Attack ", int_text(k + 2)}, context.temp_allocator), variant_node(ctx, v), false, busy)
			transition(any, other, QUICK_BLEND, true, c_bool(p_attack2, true), c_enum(p_variant, .Equal, i64(k + 1)), c_tag(busy, false))
			transition(other, idle, BLEND, false, c_finished())
		}
	}
	if has_block {
		guard := tag(&g, "Blocking", false)
		hold_role: Weapon_Slot = has_slot[.Block] ? .Block : .Block_Start
		hold := state(ctx, "Block", node(ctx, hold_role), false, guard)
		start: ^State
		if has_slot[.Block_Start] && has_slot[.Block] {
			start = state(ctx, "Block Start", node(ctx, .Block_Start), false, guard)
		}
		end: ^State
		if has_slot[.Block_End] {
			end = state(ctx, "Block End", node(ctx, .Block_End), false, busy)
		}
		after := end != nil ? end : idle
		transition(any, start != nil ? start : hold, BLEND, true, c_bool(p_block, true), c_tag(busy, false), c_tag(guard, false))
		if start != nil {
			transition(start, hold, QUICK_BLEND, false, c_finished())
			transition(start, after, BLEND, true, c_bool(p_block, false))
		}
		transition(hold, after, BLEND, true, c_bool(p_block, false))
		if end != nil {
			transition(end, idle, BLEND, false, c_finished())
		}
	}
	if p_use != 0 {
		in_use := tag(&g, "Using", false)
		if !held_use {
			use_role: Weapon_Slot = has_slot[.Use] ? .Use : has_slot[.Use_Start] ? .Use_Start : .Use_Loop
			use := state(ctx, "Use", node(ctx, use_role), false, busy, in_use)
			transition(any, use, BLEND, true, c_bool(p_use, true), c_tag(busy, false))
			transition(use, idle, BLEND, false, c_finished())
		} else {
			start, loop, end: ^State
			if has_slot[.Use_Start] {
				start = state(ctx, "Use Start", node(ctx, .Use_Start), false, busy, in_use)
			}
			if has_slot[.Use_Loop] {
				loop = state(ctx, "Use Loop", node(ctx, .Use_Loop), false, busy, in_use)
			}
			if has_slot[.Use_End] {
				end = state(ctx, "Use End", node(ctx, .Use_End), false, busy, in_use)
			}
			after := end != nil ? end : idle
			transition(any, start != nil ? start : loop, BLEND, true, c_bool(p_use, true), c_tag(busy, false))
			if start != nil && loop != nil {
				transition(start, loop, QUICK_BLEND, false, c_finished())
			}
			if start != nil {
				transition(start, after, BLEND, true, c_finished(), c_bool(p_use, false))
			}
			if loop != nil {
				transition(loop, after, BLEND, true, c_bool(p_use, false))
			}
			if end != nil {
				transition(end, idle, BLEND, false, c_finished())
			}
		}
	}
	if p_throw != 0 {
		toss := state(ctx, "Throw", node(ctx, .Throw), false, busy)
		transition(any, toss, QUICK_BLEND, true, c_bool(p_throw, true), c_tag(busy, false))
		transition(toss, idle, BLEND, false, c_finished())
	}
	if p_melee != 0 {
		melee := state(ctx, "Melee", node(ctx, .Melee), false, busy)
		transition(any, melee, QUICK_BLEND, true, c_bool(p_melee, true), c_tag(busy, false))
		transition(melee, idle, BLEND, false, c_finished())
	}
	if p_inspect != 0 {
		inspect := state(ctx, "Inspect", node(ctx, .Inspect), false, busy)
		transition(any, inspect, BLEND, true, c_bool(p_inspect, true), c_tag(busy, false))
		transition(inspect, idle, BLEND, false, c_finished())
		if p_attack != 0 {
			transition(inspect, idle, QUICK_BLEND, false, c_bool(p_attack, true))
		}
	}
	if p_mode != 0 {
		mode := state(ctx, "Fire Mode", node(ctx, .Fire_Mode), false, busy)
		transition(any, mode, BLEND, true, c_bool(p_mode, true), c_tag(busy, false))
		transition(mode, idle, BLEND, false, c_finished())
	}
	if p_jump != 0 {
		jump := state(ctx, "Jump", node(ctx, .Jump))
		transition(idle, jump, QUICK_BLEND, true, c_bool(p_jump, true))
		transition(jump, idle, BLEND, false, c_finished())
	}
	walk: ^State
	if p_bob != 0 {
		walk = state(ctx, "Walk", node(ctx, .Walk))
		transition(idle, walk, LOCOMOTION_BLEND, false, c_float(p_bob, .Greater, 0.1))
		transition(walk, idle, LOCOMOTION_BLEND, false, c_float(p_bob, .Less_Equal, 0.1))
		if ads_idle != nil {
			transition(walk, idle, QUICK_BLEND, false, c_enum(p_iron, .Not_Equal, 0))
		}
	}
	if p_sprint != 0 {
		sprint := state(ctx, "Sprint", node(ctx, .Sprint), false, discouraged)
		transition(idle, sprint, LOCOMOTION_BLEND, false, c_bool(p_sprint, true))
		if walk != nil {
			transition(walk, sprint, LOCOMOTION_BLEND, false, c_bool(p_sprint, true))
		}
		if ads_idle != nil {
			transition(ads_idle, sprint, LOCOMOTION_BLEND, false, c_bool(p_sprint, true))
		}
		transition(sprint, walk != nil ? walk : idle, LOCOMOTION_BLEND, false, c_bool(p_sprint, false))
	}
	// The state machine and the root.
	states := kv3.make_array()
	for st in m.states {
		tags := kv3.make_array()
		behaviors := kv3.make_array()
		for t in st.tags {
			append(&tags.items, id_node(t))
			append(&behaviors.items, i(0))
		}
		append(&states.items, o(
			{"_class", s("CAnimState")},
			{"m_transitions", st.transitions},
			{"m_tags", tags},
			{"m_tagBehaviors", behaviors},
			{"m_name", s(st.name)},
			{"m_inputConnection", connection(st.has_input ? st.input : NO_OUTPUT)},
			{"m_stateID", id_node(st.id)},
			{"m_position", pair(st.x, st.y)},
			{"m_bIsStartState", b(st.start)},
			{"m_bIsEndtState", b(false)},
			{"m_bIsPassthrough", b(false)},
			{"m_bIsRootMotionExclusive", b(false)},
			{"m_bAlwaysEvaluate", b(st.always)},
		))
	}
	machine_id := id_for(&g, "sm:Weapon")
	machine := node_base("CStateMachineAnimNode", "Weapon", machine_id, -100, 0)
	kv3.set(&machine, "m_states", states)
	kv3.set(&machine, "m_bBlockWaningTags", b(false))
	kv3.set(&machine, "m_bLockStateWhenWaning", b(false))
	add_node(&g, machine_id, machine)
	root_id := id_for(&g, "root")
	root := node_base("CRootAnimNode", "Unnamed", root_id, 200, 0)
	kv3.set(&root, "m_inputConnection", connection(machine_id))
	add_node(&g, root_id, root)
	previews := kv3.make_array()
	if preview_model != "" {
		append(&previews.items, s(preview_model))
	}
	settings := kv3.make_array()
	append(&settings.items, o({"_class", s("CAnimGraphGeneralSettings")}, {"m_iGridSnap", i(16)}), o({"_class", s("CAnimGraphNetworkSettings")}))
	doc_root := o(
		{"_class", s("CAnimationGraph")},
		{"m_nodeManager", o({"_class", s("CAnimNodeManager")}, {"m_nodes", g.nodes})},
		{"m_pParameterList", o({"_class", s("CAnimParameterList")}, {"m_Parameters", g.parameters})},
		{"m_pTagManager", o({"_class", s("CAnimTagManager")}, {"m_tags", g.tags})},
		{"m_pMovementManager", o({"_class", s("CAnimMovementManager")}, {"m_MotorList", o({"_class", s("CAnimMotorList")}, {"m_motors", kv3.make_array()})}, {"m_MovementSettings", o({"_class", s("CAnimMovementSettings")}, {"m_bShouldCalculateSlope", b(false)})})},
		{"m_pSettingsManager", o({"_class", s("CAnimGraphSettingsManager")}, {"m_settingsGroups", settings})},
		{"m_pActivityValuesList", o({"_class", s("CActivityValueList")}, {"m_activities", kv3.make_array()})},
		{"m_previewModels", previews},
		{"m_boneMergeModels", kv3.make_array()},
		{"m_cameraSettings", o({"m_flFov", d(70)}, {"m_sLockBoneName", s(camera_bone)}, {"m_bLockCamera", b(camera_bone != "")}, {"m_bViewModelCamera", b(false)})},
	)
	text = kv3.write_document({GRAPH1_HEADER, doc_root})
	params := slice.clone(g.param_list[:])
	slice.sort(params)
	tag_list := make([dynamic]string)
	append(&tag_list, "attack_discouraged")
	if holster_finished != 0 {
		append(&tag_list, "holster_finished")
	}
	if reload_increment != 0 {
		append(&tag_list, "reload_increment")
	}
	return text, {slice.clone(state_names[:]), params, tag_list[:]}, ""
}

@(private = "file")
int_text :: proc(v: int) -> string {
	buf: [24]byte
	return strings.clone(strconv_itoa(buf[:], v), context.temp_allocator)
}

@(private = "file")
strconv_itoa :: proc(buf: []byte, v: int) -> string {
	n := v
	k := len(buf)
	neg := n < 0
	if neg {
		n = -n
	}
	for {
		k -= 1
		buf[k] = byte('0' + n % 10)
		n /= 10
		if n == 0 {
			break
		}
	}
	if neg {
		k -= 1
		buf[k] = '-'
	}
	return string(buf[k:])
}

// ---- the weapon's model (VmdlBuilder) ---------------------------------------------------------------

Weapon_Model_Anim :: struct {
	name:        string,
	file:        string,
	looping:     bool,
	frame_count: int,
	fps:         f32,
	// AE_GENERIC_EVENT name and normalized time.
	events:      []Weapon_Model_Event,
}

Weapon_Model_Event :: struct {
	name: string,
	time: f32,
}

Weapon_Model_Attachment :: struct {
	name:     string,
	bone:     string,
	position: [3]f32,
	rotation: quaternion128,
}

// Another look of the model: a material group of this name.
Weapon_Model_Skin :: struct {
	name:   string,
	remaps: []Material_Remap,
}

Weapon_Model :: struct {
	mesh_file:   string,
	remaps:      []Material_Remap,
	skins:       []Weapon_Model_Skin,
	animations:  []Weapon_Model_Anim,
	attachments: []Weapon_Model_Attachment,
	keep_bones:  []string,
	anim_graph:  string,
}

// Euler angles (pitch, yaw, roll in degrees) of a rotation, as ModelDoc's
// relative_angles take them (VmdlBuilder.ToAngles).
angles_of :: proc(q_in: quaternion128) -> [3]f32 {
	q := q_in
	l := math.sqrt(real(q) * real(q) + imag(q) * imag(q) + jmag(q) * jmag(q) + kmag(q) * kmag(q))
	if l > 0 {
		q = quaternion(w = real(q) / l, x = imag(q) / l, y = jmag(q) / l, z = kmag(q) / l)
	}
	rot :: proc(q: quaternion128, v: [3]f32) -> [3]f32 {
		u := [3]f32{imag(q), jmag(q), kmag(q)}
		w := real(q)
		t := 2 * [3]f32{u.y * v.z - u.z * v.y, u.z * v.x - u.x * v.z, u.x * v.y - u.y * v.x}
		return v + w * t + [3]f32{u.y * t.z - u.z * t.y, u.z * t.x - u.x * t.z, u.x * t.y - u.y * t.x}
	}
	f := rot(q, {1, 0, 0})
	l2 := rot(q, {0, 1, 0})
	u := rot(q, {0, 0, 1})
	pitch := math.asin(clamp(-f.z, -1, 1))
	yaw, roll: f32
	if abs(f.z) < 0.9999 {
		yaw = math.atan2(f.y, f.x)
		roll = math.atan2(l2.z, u.z)
	} else {
		yaw = math.atan2(-l2.x, l2.y)
	}
	deg :: f32(180 / math.PI)
	return {pitch * deg, yaw * deg, roll * deg}
}

// A ModelDoc AnimFile: the animation of a file (Assets-relative), by name.
anim_file_node :: proc(name, file: string, looping: bool, allocator := context.allocator) -> kv3.Node {
	context.allocator = allocator
	return o(
		{"_class", s("AnimFile")},
		{"name", s(name)},
		{"activity_name", s("")},
		{"activity_weight", i(1)},
		{"weight_list_name", s("")},
		{"fade_in_time", d(looping ? 0.2 : 0.1)},
		{"fade_out_time", d(looping ? 0.2 : 0.1)},
		{"looping", b(looping)},
		{"delta", b(false)},
		{"worldSpace", b(false)},
		{"hidden", b(false)},
		{"anim_markup_ordered", b(false)},
		{"disable_compression", b(false)},
		{"disable_interpolation", b(false)},
		{"enable_scale", b(false)},
		{"source_filename", s(file)},
		{"start_frame", i(-1)},
		{"end_frame", i(-1)},
		{"framerate", d(-1)},
		{"take", i(0)},
		{"reverse", b(false)},
	)
}

// A ModelDoc Attachment: a transform in a bone's space.
attachment_node :: proc(at: Weapon_Model_Attachment, allocator := context.allocator) -> kv3.Node {
	context.allocator = allocator
	an := angles_of(at.rotation)
	return o(
		{"_class", s("Attachment")},
		{"name", s(at.name)},
		{"parent_bone", s(at.bone)},
		{"relative_origin", kv3.make_numbers({f64(at.position.x), f64(at.position.y), f64(at.position.z)})},
		{"relative_angles", kv3.make_numbers({f64(an.x), f64(an.y), f64(an.z)})},
		{"weight", d(1)},
		{"ignore_rotation", b(false)},
	)
}

// A ModelDoc WeightList: these bones at full weight, every other at none.
weight_list_node :: proc(name: string, bones: []string, allocator := context.allocator) -> kv3.Node {
	context.allocator = allocator
	weights := kv3.make_array()
	for bone in bones {
		append(&weights.items, o({"bone", s(bone)}, {"weight", d(1)}))
	}
	return o({"_class", s("WeightList")}, {"name", s(name)}, {"default_weight", d(0)}, {"weights", weights})
}

write_weapon_model :: proc(m: Weapon_Model, allocator := context.allocator) -> string {
	context.allocator = allocator
	children := kv3.make_array()
	if m.mesh_file != "" {
		stem := m.mesh_file
		if k := strings.last_index_byte(stem, '/'); k >= 0 {
			stem = stem[k + 1:]
		}
		if k := strings.last_index_byte(stem, '.'); k >= 0 {
			stem = stem[:k]
		}
		file := o(
			{"_class", s("RenderMeshFile")},
			{"name", s(stem)},
			{"filename", s(m.mesh_file)},
			{"import_translation", kv3.make_numbers({0, 0, 0})},
			{"import_rotation", kv3.make_numbers({0, 0, 0})},
			{"import_scale", d(1)},
			{"align_origin_x_type", s("None")},
			{"align_origin_y_type", s("None")},
			{"align_origin_z_type", s("None")},
			{"parent_bone", s("")},
			{"import_filter", o({"exclude_by_default", b(false)}, {"exception_list", kv3.make_array()})},
		)
		list := kv3.make_array()
		append(&list.items, file)
		append(&children.items, o({"_class", s("RenderMeshList")}, {"children", list}))
	}
	if len(m.remaps) > 0 || len(m.skins) > 0 {
		remaps := kv3.make_array()
		for r in m.remaps {
			append(&remaps.items, o({"from", s(r.from)}, {"to", s(r.to)}))
		}
		group := kv3.make_array()
		append(&group.items, o({"_class", s("DefaultMaterialGroup")}, {"remaps", remaps}, {"use_global_default", b(false)}, {"global_default_material", s("")}))
		for skin in m.skins {
			changes := kv3.make_array()
			for r in skin.remaps {
				append(&changes.items, o({"from", s(r.from)}, {"to", s(r.to)}))
			}
			append(&group.items, o({"_class", s("MaterialGroup")}, {"name", s(skin.name)}, {"remaps", changes}))
		}
		append(&children.items, o({"_class", s("MaterialGroupList")}, {"children", group}))
	}
	markup := kv3.make_array()
	seen := make(map[string]bool, 16, context.temp_allocator)
	for bone in m.keep_bones {
		if bone == "" || seen[bone] {
			continue
		}
		seen[bone] = true
		append(&markup.items, o({"_class", s("BoneMarkup")}, {"target_bone", s(bone)}, {"ignore_Translation", b(false)}, {"ignore_rotation", b(false)}, {"do_not_discard", b(true)}))
	}
	append(&children.items, o({"_class", s("BoneMarkupList")}, {"children", markup}, {"bone_cull_type", s("None")}))
	if len(m.animations) > 0 {
		anims := kv3.make_array()
		for a in m.animations {
			anim := anim_file_node(a.name, a.file, a.looping)
			if len(a.events) > 0 {
				events := kv3.make_array()
				last := max(0, a.frame_count - 2)
				for e in a.events {
					f := clamp(int(math.round(e.time * f32(max(1, a.frame_count - 1)))), 0, last)
					append(&events.items, o(
						{"_class", s("AnimEvent")},
						{"event_class", s("AE_GENERIC_EVENT")},
						{"event_frame", i(i64(f))},
						{"event_keys", o({"TypeName", s(e.name)}, {"Int", i(i64(f))}, {"Float", d(f64(f32(f) / max(f32(1), a.fps)))}, {"StringData", s(a.name)})},
					))
				}
				kv3.set(&anim, "children", events)
			}
			append(&anims.items, anim)
		}
		append(&children.items, o({"_class", s("AnimationList")}, {"children", anims}, {"default_root_bone_name", s("")}))
	}
	if len(m.attachments) > 0 {
		list := kv3.make_array()
		for at in m.attachments {
			append(&list.items, attachment_node(at))
		}
		append(&children.items, o({"_class", s("AttachmentList")}, {"children", list}))
	}
	root := o(
		{"_class", s("RootNode")},
		{"children", children},
		{"model_archetype", s("")},
		{"primary_associated_entity", s("")},
		{"anim_graph_name", s(m.anim_graph)},
		{"base_model_name", s("")},
	)
	return kv3.write_document({MODELDOC_HEADER, o({"rootNode", root})})
}
