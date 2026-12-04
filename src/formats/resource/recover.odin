package resource

// A compiled model's animation setup as ModelDoc source, as humanoid-
// retargeter's ValveResourceFormat recovers it (ModelExtract.ToValveModel):
// bone markup, attachments, weight lists, the animation list (folders, clips
// with their fades, flags, activities, motion extraction, events and gameplay
// timing), bone constraints, game data (IK chains, look-at chains, feet,
// movement...), the graph and the skeleton. The meshes, body groups, physics
// and hitboxes are left out: Smart Port takes those from the target. Each
// clip's DMX is written by the caller, at the path the list names.

import "core:math"
import "core:strings"

import "../kv3"

Recovered :: struct {
	vmdl:  kv3.Document,
	// For each animation of the model (its index there), the file its
	// AnimFile names: "<model folder>/<name>.dmx".
	files: []string,
}

HEADER_MODELDOC28 :: "<!-- kv3 encoding:text:version{e21c7f3c-8a33-41c5-9977-a76d3a32aa0d} format:modeldoc28:version{fb63b6ca-f435-4aa0-a2c7-c66ddc651dca} -->"

// Pitch, yaw, roll in degrees (ModelExtract.ToEulerAngles): at the poles roll
// is 0 and the yaw keeps the combined turn.
euler_angles :: proc(q: quaternion128) -> [3]f32 {
	x, y, z, w := f64(imag(q)), f64(jmag(q)), f64(kmag(q)), f64(real(q))
	norm := x * x + y * y + z * z + w * w
	if !(norm >= 1e-20) || math.is_inf(norm) {
		return {}
	}
	k := 2 / norm
	sinp := k * (w * y - z * x)
	pole := abs(sinp) > .9999995
	pitch := pole ? math.copy_sign(math.PI / 2, sinp) : math.asin(sinp)
	yaw := pole ? math.atan2(k * (w * z - x * y), 1 - k * (x * x + z * z)) : math.atan2(k * (w * z + x * y), 1 - k * (y * y + z * z))
	roll := pole ? 0 : math.atan2(k * (w * x + y * z), 1 - k * (x * x + y * y))
	degrees := f32(180 / math.PI)
	return {f32(pitch) * degrees, f32(yaw) * degrees, f32(roll) * degrees}
}

// ---- building nodes ---------------------------------------------------------------

@(private)
class_node :: proc(class: string) -> kv3.Node {
	n := kv3.make_object()
	kv3.set(&n, "_class", kv3.make_string(class))
	return n
}

@(private)
put_text :: proc(n: ^kv3.Node, key, value: string) {
	kv3.set(n, key, kv3.make_string(value))
}

@(private)
put_bool :: proc(n: ^kv3.Node, key: string, value: bool) {
	kv3.set(n, key, kv3.make_bool(value))
}

@(private)
put_float :: proc(n: ^kv3.Node, key: string, value: f32) {
	kv3.set(n, key, kv3.make_double(f64(value)))
}

@(private)
put_int :: proc(n: ^kv3.Node, key: string, value: i64) {
	kv3.set(n, key, kv3.make_int(value))
}

@(private)
put_vector :: proc(n: ^kv3.Node, key: string, v: [3]f32) {
	kv3.set(n, key, kv3.make_numbers({f64(v[0]), f64(v[1]), f64(v[2])}))
}

// A list node: its class and an empty children array.
@(private)
list_node :: proc(class: string) -> kv3.Node {
	n := class_node(class)
	kv3.set(&n, "children", kv3.make_array())
	return n
}

@(private)
children :: proc(n: ^kv3.Node) -> ^kv3.Node {
	return kv3.member(n, "children")
}

// The root's lists, made the first time something goes in them, in that order.
@(private)
Lists :: struct {
	root:  ^kv3.Node,
	index: map[string]int,
}

@(private)
list_of :: proc(l: ^Lists, class: string) -> ^kv3.Node {
	all := children(l.root)
	if i, ok := l.index[class]; ok {
		return children(&all.items[i])
	}
	l.index[class] = len(all.items)
	append(&all.items, list_node(class))
	return children(&all.items[len(all.items) - 1])
}

@(private)
add_root :: proc(l: ^Lists, node: kv3.Node) {
	append(&children(l.root).items, node)
}

// ---- the model ----------------------------------------------------------------------

// The ModelDoc source of a compiled model's animation setup.
recover_model :: proc(m: ^Model, allocator := context.allocator) -> (r: Recovered) {
	context.allocator = allocator
	doc := kv3.Document {
		header = HEADER_MODELDOC28,
		root   = kv3.make_object(),
	}
	kv3.set(&doc.root, "rootNode", list_node("RootNode"))
	root := kv3.member(&doc.root, "rootNode")
	lists := Lists {
		root  = root,
		index = make(map[string]int),
	}

	markup := list_node("BoneMarkupList")
	put_text(&markup, "bone_cull_type", "None")
	add_root(&lists, markup)

	for a in m.attachments {
		if len(a.influences) == 0 {
			continue
		}
		main := a.influences[len(a.influences) - 1]
		node := class_node("Attachment")
		put_text(&node, "name", a.name)
		put_bool(&node, "ignore_rotation", a.ignore_rotation)
		put_text(&node, "parent_bone", main.bone)
		put_vector(&node, "relative_origin", main.offset)
		put_vector(&node, "relative_angles", euler_angles(main.rotation))
		put_float(&node, "weight", main.weight)
		if len(a.influences) > 1 {
			kids := kv3.make_array()
			for inf in a.influences[:len(a.influences) - 1] {
				child := class_node("AttachmentInfluence")
				put_text(&child, "parent_bone", inf.bone)
				put_vector(&child, "relative_origin", inf.offset)
				put_vector(&child, "relative_angles", euler_angles(inf.rotation))
				put_float(&child, "weight", inf.weight)
				append(&kids.items, child)
			}
			kv3.set(&node, "children", kids)
		}
		append(&list_of(&lists, "AttachmentList").items, node)
	}

	// Sequence data: bone masks, then the per-sequence keys.
	sequence_keys := make(map[string]^kv3.Node)
	if m.sequences.kind == .Object {
		masks := kv3.items_of(&m.sequences, "m_localBoneMaskArray")
		names := kv3.items_of(&m.sequences, "m_localBoneNameArray")
		for &mask in masks {
			name := kv3.text_of(&mask, "m_sName")
			bones := kv3.items_of(&mask, "m_nLocalBoneArray")
			weights := kv3.items_of(&mask, "m_flBoneWeightArray")
			if name == "default" && len(bones) == 0 {
				continue
			}
			list := kv3.make_array()
			for k in 0 ..< min(len(bones), len(weights)) {
				entry := kv3.make_object()
				bone := int(kv3.integer(&bones[k]))
				put_text(&entry, "bone", bone >= 0 && bone < len(names) ? names[bone].text : "")
				put_float(&entry, "weight", f32(kv3.number(&weights[k])))
				append(&list.items, entry)
			}
			node := class_node("WeightList")
			put_text(&node, "name", name)
			kv3.set(&node, "weights", list)
			append(&list_of(&lists, "WeightListList").items, node)
		}
		for &seq in kv3.items_of(&m.sequences, "m_localS1SeqDescArray") {
			sequence_keys[kv3.text_of(&seq, "m_sName")] = &seq
		}
	}

	r.files = make([]string, len(m.animations))
	folder := m.name
	if slash := strings.last_index_byte(folder, '/'); slash >= 0 {
		folder = folder[:slash]
	} else {
		folder = ""
	}
	if len(m.animations) > 0 {
		// Faceposer folders first, each holding its clips.
		folder_of := make(map[string]int)
		folder_names := make([dynamic]string)
		if keys := kv3.member(&m.sequences, "m_keyValues"); keys != nil {
			if folders := kv3.member(keys, "faceposer_folders"); folders != nil && folders.kind == .Object {
				for &f in folders.members {
					node := list_node("Folder")
					put_text(&node, "name", f.key)
					list := list_of(&lists, "AnimationList")
					append(&list.items, node)
					for &clip in f.value.items {
						folder_of[clip.text] = len(list.items) - 1
					}
					append(&folder_names, f.key)
				}
			}
		}
		for a, i in m.animations {
			file := strings.concatenate({folder, "/", a.name, ".dmx"})
			r.files[i] = file
			node := class_node("AnimFile")
			put_text(&node, "name", a.name)
			put_text(&node, "source_filename", file)
			put_float(&node, "fade_in_time", a.fade_in)
			put_float(&node, "fade_out_time", a.fade_out)
			put_bool(&node, "looping", a.looping)
			put_bool(&node, "delta", a.delta)
			put_bool(&node, "worldSpace", a.worldspace)
			put_bool(&node, "hidden", a.hidden)
			if len(a.activities) > 0 {
				put_text(&node, "activity_name", a.activities[0].name)
				put_int(&node, "activity_weight", i64(a.activities[0].weight))
			}
			kids := kv3.make_array()
			if len(a.movements) > 0 {
				flags := a.movements[0].motion_flags
				motion := class_node("ExtractMotion")
				put_bool(&motion, "extract_tx", flags & MOTION_TX != 0)
				put_bool(&motion, "extract_ty", flags & MOTION_TY != 0)
				put_bool(&motion, "extract_tz", flags & MOTION_TZ != 0)
				put_bool(&motion, "extract_rz", flags & MOTION_RZ != 0)
				put_bool(&motion, "linear", flags & MOTION_LINEAR != 0)
				put_bool(&motion, "quadratic", false)
				put_text(&motion, "motion_type", "uniform")
				append(&kids.items, motion)
			}
			for e in a.events {
				event := class_node("AnimEvent")
				put_text(&event, "event_class", e.name)
				put_int(&event, "event_frame", i64(e.frame))
				if e.data != nil {
					kv3.set(&event, "event_keys", kv3.clone(e.data^))
				}
				append(&kids.items, event)
			}
			if seq, ok := sequence_keys[a.name]; ok {
				if keys := kv3.member(seq, "m_SequenceKeys"); keys != nil {
					if timing := kv3.member(keys, "AnimGameplayTiming"); timing != nil && timing.kind == .Object {
						append(&kids.items, copied_node("AnimGameplayTiming", timing))
					}
				}
			}
			if len(kids.items) > 0 {
				kv3.set(&node, "children", kids)
			}
			list := list_of(&lists, "AnimationList")
			if at, ok := folder_of[a.name]; ok {
				append(&children(&list.items[at]).items, node)
			} else {
				append(&list.items, node)
			}
		}
	}

	recover_key_values(m, &lists, root)

	if len(m.bones) > 0 {
		skeleton := list_of(&lists, "Skeleton")
		for b, i in m.bones {
			if b.parent < 0 {
				append(&skeleton.items, bone_node(m.bones, i))
			}
		}
	}
	r.vmdl = doc
	return
}

@(private)
bone_node :: proc(bones: []Bone, index: int) -> kv3.Node {
	b := bones[index]
	node := class_node("Bone")
	put_text(&node, "name", b.name)
	put_vector(&node, "origin", b.position)
	put_vector(&node, "angles", euler_angles(b.rotation))
	put_bool(&node, "do_not_discard", true)
	kids := kv3.make_array()
	for c, k in bones {
		if c.parent == index {
			append(&kids.items, bone_node(bones, k))
		}
	}
	if len(kids.items) > 0 {
		kv3.set(&node, "children", kids)
	}
	return node
}

// A node of a class with every member of an object but its own _class.
@(private)
copied_node :: proc(class: string, from: ^kv3.Node) -> kv3.Node {
	node := class_node(class)
	for f in from.members {
		if f.key != "_class" {
			append(&node.members, kv3.Field{f.key, kv3.clone(f.value)})
		}
	}
	return node
}

@(private)
GENERIC_DATA_CLASSES := [?]string {
	"prop_data", "character_arm_config", "vr_carry_type", "door_sounds", "nav_data", "npc_foot_sweep", "ai_model_info",
	"breakable_door_model", "dynamic_interactions", "explosion_behavior", "eye_occlusion_renderer", "fire_interactions",
	"gastank_markup", "hand_conform_data", "handpose_data", "ikdata", "physgun_interactions", "weapon_metadata",
	"glove_viewmodel_reference", "composite_material_order", "patch_camera_preset_list", "camera_settings",
	"scene_data_map", "particle_settings", "damage_number_settings", "CitadelCameraSettings_t",
	"CCitadelHeroModelGameData_t", "CCitadelNPCModelGameData_t", "CitadelUnitStatusSettings_t",
	"CitadelModelDamageNumberSettings_t", "CitadelModelParticleSettings_t", "CitadelTaggedSoundSettings_t",
	"CitadelModelSceneData_t", "CitadelMuzzleSettings_t", "CitadelTeamRelativeParticleSettings_t", "CDestructiblePart",
	"CDestructiblePartsSystemData", "DeformablePropModelGameData_t", "CPhysicsBodyGameMarkupData",
	"electrical_interactions", "world_interactions",
}

@(private)
GENERIC_DATA_LISTS := [?][2]string {
	{"ao_proxy_capsule_list", "ao_proxy_capsule"},
	{"ao_proxy_box_list", "ao_proxy_box"},
	{"particles_list", "particle"},
	{"hand_pose_list", "hand_pose_pair"},
	{"eye_data_list", "eye"},
	{"bodygroup_driven_morph_list", "bodygroup_driven_morph"},
	{"materialgroup_driven_morph_list", "materialgroup_driven_morph"},
	{"animating_breakable_stage_list", "animating_breakable_stage"},
	{"cables_list", "cable"},
	{"high_quality_shadows_region_list", "high_quality_shadows_region"},
	{"particle_cfg_list", "particle_cfg"},
	{"snapshot_weights_upperbody_list", "snapshot_weights_upperbody"},
	{"snapshot_weights_all_list", "snapshot_weights_all"},
	{"bodygroup_preset_list", "bodygroup_preset"},
	{"muzzle_desc_list", "muzzle_settings"},
	{"unit_status_settings_list", "unit_status_settings"},
	{"team_relative_particles_cfg_list", "team_relative_particle_settings"},
	{"CNPCPhysicsHull", "CNPCPhysicsHull"},
}

@(private)
recover_key_values :: proc(m: ^Model, lists: ^Lists, root: ^kv3.Node) {
	if includes := kv3.member(&m.data, "m_refAnimIncludeModels"); includes != nil {
		for &include in includes.items {
			node := class_node("AnimIncludeModel")
			put_text(&node, "model", include.text)
			append(&list_of(lists, "AnimationList").items, node)
		}
	}
	kv := &m.keyvalues
	if kv.kind != .Object || len(kv.members) == 0 {
		return
	}
	if graph, ok := kv3.has_text(kv, "anim_graph_resource"); ok {
		put_text(root, "anim_graph_name", graph)
	}
	if constraints := kv3.member(kv, "BoneConstraintList"); constraints != nil {
		tokens := make(map[u32]string)
		for b in m.bones {
			store_token(&tokens, b.name)
		}
		for a in m.attachments {
			store_token(&tokens, a.name)
		}
		list := list_node("AnimConstraintList")
		for &c in constraints.items {
			if node, ok := bone_constraint(&c, tokens); ok {
				append(&children(&list).items, node)
			}
		}
		add_root(lists, list)
	}
	for class in GENERIC_DATA_CLASSES {
		if data := kv3.member(kv, class); data != nil && data.kind == .Object {
			game_data(lists, class, data, "")
		}
	}
	for pair in GENERIC_DATA_LISTS {
		if items := kv3.member(kv, pair[0]); items != nil {
			for &item in items.items {
				if item.kind == .Object {
					game_data(lists, pair[1], &item, "")
				}
			}
		}
	}
	if look := kv3.member(kv, "LookAtList"); look != nil && look.kind == .Object {
		for &f in look.members {
			if f.value.kind == .Object {
				game_data(lists, "LookAtChain", &f.value, "lookat_chain")
			}
		}
	}
	if movement := kv3.member(kv, "MovementSettings"); movement != nil && movement.kind == .Object {
		game_data(lists, "MovementSettings", movement, "movementsettings")
	}
	if feet := kv3.member(kv, "FeetSettings"); feet != nil && feet.kind == .Object {
		if node, ok := feet_node(feet); ok {
			append(&list_of(lists, "GameDataList").items, node)
		}
	}
	if pieces := kv3.member(kv, "break_list"); pieces != nil {
		for &piece in pieces.items {
			if piece.kind == .Object {
				append(&list_of(lists, "BreakPieceList").items, copied_node("BreakPieceExternal", &piece))
			}
		}
	}
}

@(private)
game_data :: proc(lists: ^Lists, class: string, data: ^kv3.Node, key: string) {
	name := kv3.text_of(data, "name")
	node: kv3.Node
	if key == "" {
		node = class_node("GenericGameData")
		put_text(&node, "name", name)
		put_text(&node, "game_class", class)
		kv3.set(&node, "game_keys", kv3.clone(data^))
	} else {
		node = class_node(class)
		put_text(&node, "name", name)
		kv3.set(&node, key, kv3.clone(data^))
	}
	append(&list_of(lists, "GameDataList").items, node)
}

@(private)
feet_node :: proc(feet: ^kv3.Node) -> (node: kv3.Node, ok: bool) {
	FOOT_FIELDS :: [?][2]string {
		{"m_name", "name"},
		{"m_ankleBoneName", "anklebone"},
		{"m_toeBoneName", "toebone"},
		{"m_vBallOffset", "balloffset"},
		{"m_vHeelOffset", "heeloffset"},
		{"m_flTraceHeight", "traceheight"},
		{"m_flTraceRadius", "traceradius"},
	}
	kids := kv3.make_array()
	for &f in feet.members {
		if f.value.kind != .Object {
			continue
		}
		foot := class_node("Foot")
		for pair in FOOT_FIELDS {
			if v := kv3.member(&f.value, pair[0]); v != nil {
				kv3.set(&foot, pair[1], kv3.clone(v^))
			}
		}
		put_bool(&foot, "autolevel", true)
		append(&kids.items, foot)
	}
	if len(kids.items) == 0 {
		return {}, false
	}
	node = class_node("Feet")
	kv3.set(&node, "children", kids)
	PARENT_FIELDS :: [?][2]string {
		{"m_flLockTolerance", "locktolerance"},
		{"m_flHeightTolerance", "heighttolerance"},
		{"m_bSanitizeTrajectories", "sanitizetrajectories"},
	}
	for pair in PARENT_FIELDS {
		if v := kv3.member(feet, pair[0]); v != nil {
			kv3.set(&node, pair[1], kv3.clone(v^))
		}
	}
	return node, true
}

// ---- bone constraints -------------------------------------------------------------

// MurmurHash2 with s&box's string token seed, over a lowercased name.
string_token :: proc(key: string) -> u32 {
	M :: 0x5bd1e995
	data := transmute([]byte)key
	length := len(data)
	if length == 0 {
		return 0
	}
	lower :: proc(c: byte) -> u32 {
		return c >= 'A' && c <= 'Z' ? u32(c + 32) : u32(c)
	}
	h := u32(0x31415926) ~ u32(length)
	i := 0
	for length >= 4 {
		k := lower(data[i]) | lower(data[i + 1]) << 8 | lower(data[i + 2]) << 16 | lower(data[i + 3]) << 24
		k *= M
		k ~= k >> 24
		k *= M
		h *= M
		h ~= k
		i += 4
		length -= 4
	}
	switch length {
	case 3:
		h ~= lower(data[i]) | lower(data[i + 1]) << 8
		h ~= lower(data[i + 2]) << 16
		h *= M
	case 2:
		h ~= lower(data[i]) | lower(data[i + 1]) << 8
		h *= M
	case 1:
		h ~= lower(data[i])
		h *= M
	}
	h ~= h >> 13
	h *= M
	h ~= h >> 15
	return h
}

@(private)
store_token :: proc(tokens: ^map[u32]string, name: string) {
	(tokens^)[string_token(name)] = name
}

@(private)
constraint_class :: proc(class: string) -> string {
	switch class {
	case "CTiltTwistConstraint":
		return "AnimConstraintTiltTwist"
	case "CTwistConstraint":
		return "AnimConstraintTwist"
	case "CAimConstraint":
		return "AnimConstraintAim"
	case "COrientConstraint":
		return "AnimConstraintOrient"
	case "CPointConstraint":
		return "AnimConstraintPoint"
	case "CParentConstraint":
		return "AnimConstraintParent"
	case "CMorphConstraint":
		return "AnimConstraintMorph"
	case "CBoneConstraintPoseSpaceBone":
		return "AnimConstraintPoseSpaceBone"
	case "CBoneConstraintPoseSpaceMorph":
		return "AnimConstraintPoseSpaceMorph"
	case "CBoneConstraintDotToMorph":
		return "AnimConstraintDotToMorph"
	}
	return ""
}

@(private)
Property_Kind :: enum u8 {
	Double,
	Long,
	Bool,
	Text,
	Vector,
	Angles,
}

// Copies a compiled property under its ModelDoc name, as the library's
// AddBoneConstraintProperty<T> converts it.
@(private)
copy_property :: proc(from, to: ^kv3.Node, source, target: string, kind: Property_Kind) {
	v := kv3.member(from, source)
	if v == nil {
		return
	}
	switch kind {
	case .Double:
		kv3.set(to, target, kv3.make_double(kv3.number(v)))
	case .Long:
		kv3.set(to, target, kv3.make_int(kv3.integer(v)))
	case .Bool:
		kv3.set(to, target, kv3.make_bool(kv3.number(v) != 0))
	case .Text:
		kv3.set(to, target, kv3.make_string(v.text))
	case .Vector:
		put_vector(to, target, vector_of(v))
	case .Angles:
		put_vector(to, target, euler_angles(quaternion_of(v)))
	}
}

@(private)
constraint_target :: proc(target: ^kv3.Node, tokens: map[u32]string) -> (node: kv3.Node, ok: bool) {
	attachment := kv3.bool_of(target, "m_bIsAttachment")
	name, known := tokens[u32(kv3.integer_of(target, "m_nBoneHash"))]
	if !known {
		return {}, false
	}
	if attachment {
		node = class_node("AnimConstraintAttachmentInput")
		put_text(&node, "parent_attachment", name)
	} else {
		node = class_node("AnimConstraintBoneInput")
		put_text(&node, "parent_bone", name)
	}
	copy_property(target, &node, "m_flWeight", "weight", .Double)
	copy_property(target, &node, "m_vOffset", "relative_origin", .Vector)
	copy_property(target, &node, "m_qOffset", "relative_angles", .Angles)
	return node, true
}

@(private)
constraint_slave :: proc(slave: ^kv3.Node, tokens: map[u32]string) -> (node: kv3.Node, ok: bool) {
	name, known := tokens[u32(kv3.integer_of(slave, "m_nBoneHash"))]
	if !known {
		return {}, false
	}
	node = class_node("AnimConstraintSlave")
	put_text(&node, "parent_bone", name)
	copy_property(slave, &node, "m_flWeight", "weight", .Double)
	copy_property(slave, &node, "m_vBasePosition", "relative_origin", .Vector)
	copy_property(slave, &node, "m_qBaseOrientation", "relative_angles", .Angles)
	return node, true
}

@(private)
bone_constraint :: proc(c: ^kv3.Node, tokens: map[u32]string) -> (node: kv3.Node, ok: bool) {
	if c.kind != .Object {
		return {}, false
	}
	class := constraint_class(kv3.text_of(c, "_class"))
	if class == "" {
		return {}, false
	}
	switch class {
	case "AnimConstraintPoseSpaceBone", "AnimConstraintPoseSpaceMorph", "AnimConstraintDotToMorph":
		return copied_node(class, c), true
	}
	node = class_node(class)
	kids := kv3.make_array()
	if class == "AnimConstraintParent" {
		for &t in kv3.items_of(c, "m_targets") {
			if n, found := constraint_target(&t, tokens); found {
				append(&kids.items, n)
			}
		}
		slaves := kv3.items_of(c, "m_slaves")
		if len(slaves) > 0 {
			first := &slaves[0]
			if slave, found := constraint_slave(first, tokens); found {
				put_text(&node, "constrained_bone", kv3.text_of(&slave, "parent_bone"))
			}
			copy_property(first, &node, "m_flWeight", "weight", .Double)
			copy_property(first, &node, "m_vBasePosition", "translation_offset", .Vector)
			angles := euler_angles(quaternion_of(kv3.member(first, "m_qBaseOrientation")))
			put_vector(&node, "rotation_offset_xyz", {angles.z, angles.x, angles.y})
		}
	} else {
		for &s in kv3.items_of(c, "m_slaves") {
			if n, found := constraint_slave(&s, tokens); found {
				append(&kids.items, n)
			}
		}
		for &t in kv3.items_of(c, "m_targets") {
			if n, found := constraint_target(&t, tokens); found {
				append(&kids.items, n)
			}
		}
	}
	kv3.set(&node, "children", kids)
	copy_property(c, &node, "m_nTargetAxis", "input_axis", .Long)
	copy_property(c, &node, "m_nSlaveAxis", "slave_axis", .Long)
	copy_property(c, &node, "m_qAimOffset", "aim_offset", .Angles)
	copy_property(c, &node, "m_vUpVector", "up_vector", .Vector)
	copy_property(c, &node, "m_nUpType", "up_type", .Long)
	copy_property(c, &node, "m_qParentBindRotation", "parent_bind_rotation", .Angles)
	copy_property(c, &node, "m_qChildBindRotation", "child_bind_rotation", .Angles)
	copy_property(c, &node, "m_bInverse", "inverse", .Bool)
	copy_property(c, &node, "m_sTargetMorph", "target_morph_control", .Text)
	copy_property(c, &node, "m_nSlaveChannel", "slave_channel", .Long)
	copy_property(c, &node, "m_flMin", "min", .Double)
	copy_property(c, &node, "m_flMax", "max", .Double)
	return node, true
}
