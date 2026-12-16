package domain

// Smart Port for AnimGraph2 (humanoid-retargeter's AnimGraph2Document,
// AnimGraph2Sources, SmartPortAnimGraph2 and SmartPortAnimGraph2Port): the
// .ag graph sources (JSON) and the .skel and .anim sources (KV3) a graph
// compiles against. Adding clips to an AnimGraph2 target extends its graph
// with a state machine; porting an AnimGraph2 source rebases its graph onto
// a skeleton and clips made for the target. The library writes resource
// references as paths; graphs the editor saved name them as {"Id", "Path"}
// objects, which are read the same way and written back as paths.

import "core:fmt"
import "core:math"
import "core:path/filepath"
import "core:slice"
import "core:strings"

import "../formats/kv3"
import "../jsondoc"

// The vmdl rootNode key that assigns an AnimGraph2 graph, beside AnimGraph1's
// anim_graph_name.
ANIMGRAPH2_VMDL_KEY :: "animation_graph_name"

// The most states one AnimGraph2 state machine compiles with.
ANIMGRAPH2_MAX_STATES :: 64

// The additive type of a clip whose source file already holds deltas:
// relative to a pose of identities, which leaves them as they are.
ANIMGRAPH2_ADDITIVE_TYPE :: "RelativeToClip"

@(private = "file")
AG2_BLEND_SECONDS :: "0.2"
@(private = "file")
AG2_ADDITIVE_NONE :: "No additive clip"
@(private = "file")
AG2_PARAMETER_GROUP :: "Smart Port"
@(private = "file")
AG2_POSE_OUTPUT :: "Result"
@(private = "file")
AG2_VALUE_OUTPUT :: "Value"
@(private = "file")
AG2_LAYER_OUTPUT :: "Layer"
@(private = "file")
AG2_COLUMN_WIDTH :: 320
@(private = "file")
AG2_ROW_HEIGHT :: 180
// Centimetres to engine units: the scale the stock Citizen sources are imported at.
@(private = "file")
AG2_CENTIMETRE_SCALE :: 0.3937
// Frames within which a sync event and an event start together.
@(private = "file")
AG2_SYNC_TOLERANCE :: .01

// The node and parameter properties that name a bone (the AnimGraph2 editor's
// "animgraph.bone" properties).
@(private = "file")
AG2_BONE_PROPERTIES :: [?]string{"Bone", "ReferenceBone", "EffectorBone", "LeftFootBone", "RightFootBone", "AlignmentBone", "PreviewStartBone"}

// ---- AnimGraph2Document ---------------------------------------------------------

// A graph source (.ag) parsed, refused unless it is an editable graph.
animgraph2_parse :: proc(text: string, allocator := context.allocator) -> (graph: jsondoc.Value, error: string) {
	value, parse_error, ok := jsondoc.parse(text, allocator)
	if !ok {
		return nil, fmt.aprintf("Expected an editable s&box AnimGraph2 source (.ag): %s", parse_error, allocator = allocator)
	}
	object, is_object := value.(jsondoc.Object)
	if !is_object {
		return nil, "Expected an editable s&box AnimGraph2 source (.ag)."
	}
	nodes := ag2_member(&object, "nodes")
	if nodes == nil {
		return nil, "Expected an editable s&box AnimGraph2 source (.ag)."
	}
	if _, is_array := nodes.(jsondoc.Array); !is_array {
		return nil, "Expected an editable s&box AnimGraph2 source (.ag)."
	}
	return value, ""
}

// The path a resource reference names: a path, or the {"Id", "Path"} object
// the editor writes; "" for anything else.
animgraph2_reference_path :: proc(v: jsondoc.Value) -> string {
	#partial switch x in v {
	case string:
		return x
	case jsondoc.Object:
		for m in x {
			if m.key == "Path" {
				if s, ok := m.value.(string); ok {
					return s
				}
			}
		}
	}
	return ""
}

// The skeleton (.skel) the graph plays its clips on.
animgraph2_skeleton_of :: proc(graph: jsondoc.Value) -> (skeleton: string, error: string) {
	object, ok := graph.(jsondoc.Object)
	if ok {
		if s := ag2_member(&object, "Skeleton"); s != nil {
			skeleton = animgraph2_reference_path(s^)
		}
	}
	if skeleton == "" {
		return "", "The AnimGraph2 graph names no skeleton."
	}
	return skeleton, ""
}

// The graph made model_path's, in place: variations are dropped with their
// overrides (each drives another model, the copy drives one).
animgraph2_copy_for_model :: proc(graph: ^jsondoc.Value, model_path: string) {
	object, ok := &graph.(jsondoc.Object)
	if !ok {
		return
	}
	jsondoc.set(object, "Model", model_path)
	jsondoc.remove(object, "variations")
	visit :: proc(v: ^jsondoc.Value) {
		#partial switch &x in v {
		case jsondoc.Array:
			for &item in x {
				visit(&item)
			}
		case jsondoc.Object:
			if overrides := ag2_member(&x, "Overrides"); overrides != nil {
				if a, is_array := overrides.(jsondoc.Array); is_array && len(a) > 0 {
					overrides^ = make(jsondoc.Array)
				}
			}
			for &m in x {
				visit(&m.value)
			}
		}
	}
	visit(graph)
}

// Passes every animation the graph plays (each clip and pose node's
// AnimationName, variation overrides included) to replace, and plays the
// path it returns instead when it returns one. Returns how many it replaced.
animgraph2_rewrite_animations :: proc(graph: ^jsondoc.Value, replace: proc(data: rawptr, name: string) -> (string, bool), data: rawptr) -> int {
	count := 0
	visit :: proc(v: ^jsondoc.Value, replace: proc(data: rawptr, name: string) -> (string, bool), data: rawptr, count: ^int) {
		#partial switch &x in v {
		case jsondoc.Array:
			for &item in x {
				visit(&item, replace, data, count)
			}
		case jsondoc.Object:
			if name := ag2_member(&x, "AnimationName"); name != nil {
				if current := animgraph2_reference_path(name^); current != "" {
					if replacement, ok := replace(data, current); ok {
						name^ = replacement
						count^ += 1
					}
				}
			}
			for &m in x {
				visit(&m.value, replace, data, count)
			}
		}
	}
	visit(graph, replace, data, &count)
	return count
}

// Every animation (.anim) the graph plays, once each in document order.
// A copy for a single model drops variations, so their clips need neither
// source files nor porting. The stock picker still lists all variations.
animgraph2_animations :: proc(graph: jsondoc.Value, allocator := context.allocator, variations := true) -> []string {
	names := make([dynamic]string, allocator)
	seen := make(map[string]bool, 64, context.temp_allocator)
	visit :: proc(v: jsondoc.Value, variations: bool, names: ^[dynamic]string, seen: ^map[string]bool) {
		#partial switch x in v {
		case jsondoc.Array:
			for item in x {
				visit(item, variations, names, seen)
			}
		case jsondoc.Object:
			for m in x {
				if !variations && (m.key == "Overrides" || m.key == "variations") {
					continue
				}
				if m.key != "AnimationName" {
					visit(m.value, variations, names, seen)
					continue
				}
				name := animgraph2_reference_path(m.value)
				if name == "" {
					continue
				}
				clean, _ := strings.replace_all(name, `\`, "/", context.temp_allocator)
				key := strings.to_lower(clean, context.temp_allocator)
				if !(key in seen^) {
					seen[key] = true
					append(names, strings.clone(clean, names.allocator))
				}
			}
		}
	}
	visit(graph, variations, &names, &seen)
	return names[:]
}

// An animation reference's asset name, without folder or extension:
// walk_forward for models/.../walk_forward.anim.
animgraph2_animation_stem :: proc(name: string) -> string {
	clean, _ := strings.replace_all(name, `\`, "/", context.temp_allocator)
	return filepath.stem(filepath.base(clean))
}

// ---- AnimGraph2Sources ----------------------------------------------------------

// A .skel with the bones of source_file (an FBX, DMX or SMD), scaled by
// global_scale.
animgraph2_skeleton_source :: proc(source_file: string, global_scale: f64 = 1, allocator := context.allocator) -> kv3.Document {
	context.allocator = allocator
	root := kv3.make_object()
	kv3.set(&root, "m_sourceFilename", kv3.make_string(source_file))
	kv3.set(&root, "m_flGlobalScale", kv3.make_double(global_scale))
	kv3.set(&root, "m_additionalSourceFilenames", kv3.make_array())
	kv3.set(&root, "m_rootBoneName", kv3.make_string(""))
	return {kv3.HEADER_GENERIC, root}
}

// An .anim playing source_file's first take on skeleton (a .skel), scaled by
// import_scale.
animgraph2_clip_source :: proc(source_file, skeleton: string, import_scale: f64 = 1, allocator := context.allocator) -> kv3.Document {
	context.allocator = allocator
	root := kv3.make_object()
	kv3.set(&root, "_class", kv3.make_string("CClipDocument"))
	kv3.set(&root, "m_sourceFilename", kv3.make_string(source_file))
	kv3.set(&root, "m_animationSkeletonName", kv3.make_string(skeleton))
	kv3.set(&root, "m_nTake", kv3.make_int(0))
	kv3.set(&root, "m_flImportScale", kv3.make_double(import_scale))
	return {kv3.HEADER_GENERIC, root}
}

// ---- SmartPortAnimGraph2 --------------------------------------------------------

// The skeleton's global scale (its .skel source or compiled data): 1 when it
// has none.
animgraph2_global_scale :: proc(skeleton: ^kv3.Node) -> (scale: f64, error: string) {
	scale = 1
	if s := kv3.member(skeleton, "m_flGlobalScale"); s != nil {
		#partial switch s.kind {
		case .Double, .Int, .UInt:
			scale = kv3.number(s)
		case:
			scale = math.nan_f64()
		}
	}
	if !(scale > 0) || math.is_inf(scale) {
		return 0, fmt.tprintf("The AnimGraph2 skeleton's global scale (%v) isn't a positive number.", scale)
	}
	return scale, ""
}

// The import scale for clips recovered in engine units on a skeleton:
// AnimGraph2 scales a clip by its skeleton's global scale (0.3937 for
// centimetre art), which recovered clips already carry.
animgraph2_clip_import_scale :: proc(skeleton: ^kv3.Node) -> (scale: f64, error: string) {
	global: f64
	if global, error = animgraph2_global_scale(skeleton); error != "" {
		return
	}
	return 1 / global, ""
}

// The import scale for a clip whose source is in centimetres, the stock
// Citizen units: 1 on the shipped skeletons, 0.3937 on one in engine units.
animgraph2_centimetre_clip_scale :: proc(skeleton: ^kv3.Node) -> (scale: f64, error: string) {
	global: f64
	if global, error = animgraph2_global_scale(skeleton); error != "" {
		return
	}
	return AG2_CENTIMETRE_SCALE / global, ""
}

// The source file each AnimFile in a vmdl plays, by animation name.
animgraph2_animation_files :: proc(vmdl: ^kv3.Node, allocator := context.allocator) -> map[string]string {
	files := make(map[string]string, 16, allocator)
	visit :: proc(n: ^kv3.Node, files: ^map[string]string) {
		#partial switch n.kind {
		case .Object:
			if kv3.text_of(n, "_class") == "AnimFile" {
				name, named := kv3.has_text(n, "name")
				source := kv3.text_of(n, "source_filename")
				if named && source != "" {
					files[name] = source
				}
			}
			for &f in n.members {
				visit(&f.value, files)
			}
		case .Array:
			for &item in n.items {
				visit(&item, files)
			}
		}
	}
	visit(vmdl, &files)
	return files
}

// The graph (an .ag) for model_path with clips added behind one selection:
// an ID parameter whose options keep the AnimGraph1 selector's order (the
// original graph first, then one per clip), so game code picks a clip by the
// same index or option name. AnimGraph2 selectors choose once on entry, so
// the choice is a state machine with a global transition into each state;
// past ANIMGRAPH2_MAX_STATES states the clip list nests. The original graph
// moves unchanged into the first state. Additive clips play in a second
// state machine, layered additively over the first, which then keeps the
// original graph. animations maps each clip's name to its .anim.
smartport_extend_graph2 :: proc(graph: jsondoc.Value, model_path: string, clips: []Smartport_Clip, animations: map[string]string, allocator := context.allocator) -> (out: jsondoc.Value, parameter: string, error: string) {
	context.allocator = allocator
	if len(clips) == 0 {
		return nil, "", "No visible clips to connect to the graph."
	}
	out = jsondoc.clone(graph)
	animgraph2_copy_for_model(&out, model_path)
	root := &out.(jsondoc.Object)
	nodes := &ag2_member(root, "nodes").(jsondoc.Array)
	outputs := make([dynamic]^jsondoc.Object, context.temp_allocator)
	for &n in nodes {
		if o, ok := &n.(jsondoc.Object); ok && ag2_text(o, "_class") == "PoseResultNode" {
			append(&outputs, o)
		}
	}
	input := ""
	if len(outputs) == 1 {
		if pose := ag2_member(outputs[0], "Pose"); pose != nil {
			if p, ok := &pose.(jsondoc.Object); ok {
				input = ag2_text(p, "Identifier")
			}
		}
	}
	if input == "" {
		return nil, "", "This target graph must have one connected output."
	}
	connected := false
	for &n in nodes {
		if o, ok := &n.(jsondoc.Object); ok && ag2_text(o, "Identifier") == input {
			connected = true
		}
	}
	if !connected {
		return nil, "", "The target graph output is disconnected."
	}

	b := Ag2_Builder {
		seed = model_path,
		ids  = make(map[string]bool, 256, context.temp_allocator),
	}
	ag2_identifiers(&out, &b.ids)
	parameters := ag2_member(root, "parameters")
	if parameters == nil {
		jsondoc.set(root, "parameters", make(jsondoc.Array))
		parameters = ag2_member(root, "parameters")
		// Adding the first parameter list may have moved the root members.
		nodes = &ag2_member(root, "nodes").(jsondoc.Array)
	} else if _, ok := parameters.(jsondoc.Array); !ok {
		parameters^ = make(jsondoc.Array)
	}
	used := make(map[string]bool, 16, context.temp_allocator)
	for key in ([?]string{"parameters", "virtualParameters"}) {
		if list := ag2_member(root, key); list != nil {
			if a, ok := list.(jsondoc.Array); ok {
				for &p in a {
					if o, is_object := &p.(jsondoc.Object); is_object {
						if name, has := ag2_string(o, "Name"); has {
							used[strings.to_lower(name, context.temp_allocator)] = true
						}
					}
				}
			}
		}
	}
	parameter = SMARTPORT_PARAMETER
	for suffix := 2; (strings.to_lower(parameter, context.temp_allocator) in used); suffix += 1 {
		parameter = fmt.aprintf("%s_%d", SMARTPORT_PARAMETER, suffix)
	}
	options := make([dynamic]string, 0, len(clips) + 1)
	append(&options, SMARTPORT_ORIGINAL_OPTION)
	for c in clips {
		append(&options, c.name)
	}
	b.parameter_id, b.parameter_name = ag2_new_id(&b), parameter
	definition := make(jsondoc.Object)
	jsondoc.set(&definition, "Identifier", b.parameter_id)
	jsondoc.set(&definition, "Type", string("ID"))
	jsondoc.set(&definition, "Name", parameter)
	jsondoc.set(&definition, "Group", string(AG2_PARAMETER_GROUP))
	jsondoc.set(&definition, "RuntimeDefaultID", string(SMARTPORT_ORIGINAL_OPTION))
	jsondoc.set(&definition, "DefaultID", string(SMARTPORT_ORIGINAL_OPTION))
	jsondoc.set(&definition, "ExpectedValues", ag2_strings(options[:]))
	append(&parameters.(jsondoc.Array), definition)

	for c in clips {
		if !(c.name in animations) {
			return nil, "", fmt.aprintf("Clip '%s' has no AnimGraph2 animation (.anim).", c.name)
		}
	}
	additive := make([dynamic]string, context.temp_allocator)
	for c in clips {
		if c.additive {
			append(&additive, c.name)
		}
	}

	// The original graph, root output and all, becomes the first state's graph.
	original := nodes^
	nodes^ = make(jsondoc.Array)
	full := make([dynamic]Ag2_Choice, context.temp_allocator)
	original_ids := make([dynamic]string, context.temp_allocator)
	append(&original_ids, SMARTPORT_ORIGINAL_OPTION)
	append(&original_ids, ..additive[:])
	append(&full, Ag2_Choice{name = SMARTPORT_ORIGINAL_OPTION, ids = original_ids[:], kind = .Original, original = original})
	for c in clips {
		if !c.additive {
			append(&full, ag2_clip_choice(c, animations[c.name]))
		}
	}
	pose := ag2_machine(&b, full[:], "Smart Port clips", nodes)
	if len(additive) > 0 {
		// An "Off" state adds nothing while no additive clip is selected.
		others := make([dynamic]string, context.temp_allocator)
		for o in options {
			if !slice.contains(additive[:], o) && !slice.contains(others[:], o) {
				append(&others, o)
			}
		}
		layered := make([dynamic]Ag2_Choice, context.temp_allocator)
		append(&layered, Ag2_Choice{name = AG2_ADDITIVE_NONE, ids = others[:], kind = .Off})
		for c in clips {
			if c.additive {
				append(&layered, ag2_clip_choice(c, animations[c.name]))
			}
		}
		machine := ag2_machine(&b, layered[:], "Smart Port additive clips", nodes)
		layer := ag2_node(&b, "StateMachineLayerNode", 1, 1, {"StateMachine", machine}, {"BlendMode", string("Additive")}, {"IsSynchronized", false}, {"IgnoreEvents", false})
		layers := make(jsondoc.Array)
		append(&layers, ag2_ref(ag2_add(nodes, layer), AG2_LAYER_OUTPUT))
		blend := ag2_node(&b, "LayerBlendNode", 2, 0, {"Base", pose}, {"Layers", layers}, {"OnlySampleBaseRootMotion", true})
		pose = ag2_add(nodes, blend, AG2_POSE_OUTPUT)
	}
	inject_at(nodes, 0, ag2_node(&b, "PoseResultNode", 3, 0, {"Pose", pose}))
	return out, parameter, ""
}

// The proportion trick in AnimGraph2: graph made for a model whose skeleton
// matches the graph's .skel by bone names, every clip still the graph's own
// (referenced, none written), with the model's proportions layered over all
// it plays: a pose of proportions (an additive .anim relative to the .skel's
// reference pose, as the Human's female variation layers its skeleton delta)
// added at full weight over the graph's output. The graph keeps its .skel.
smartport_proportions_graph2 :: proc(graph: jsondoc.Value, model_path, proportions: string, allocator := context.allocator) -> (out: jsondoc.Value, error: string) {
	context.allocator = allocator
	out = jsondoc.clone(graph)
	animgraph2_copy_for_model(&out, model_path)
	root := &out.(jsondoc.Object)
	list := ag2_member(root, "nodes")
	if list == nil {
		return nil, "The source graph has no nodes."
	}
	nodes, is_array := &list.(jsondoc.Array)
	if !is_array {
		return nil, "The source graph has no nodes."
	}
	output: ^jsondoc.Object
	count := 0
	for &n in nodes {
		if o, ok := &n.(jsondoc.Object); ok && ag2_text(o, "_class") == "PoseResultNode" {
			output = o
			count += 1
		}
	}
	pose := output != nil ? ag2_member(output, "Pose") : nil
	if count != 1 || pose == nil {
		return nil, "The source graph must have one connected output."
	}
	if _, ok := pose.(jsondoc.Object); !ok {
		return nil, "The source graph's output is disconnected."
	}
	base := jsondoc.clone(pose^)
	b := Ag2_Builder {
		seed = strings.concatenate({model_path, "#proportions"}),
		ids  = make(map[string]bool, 256, context.temp_allocator),
	}
	ag2_identifiers(&out, &b.ids)
	none :: proc() -> jsondoc.Object {
		ref := make(jsondoc.Object, 0, 2)
		append(&ref, jsondoc.Member{"Identifier", nil}, jsondoc.Member{"Output", nil})
		return ref
	}
	data := make(jsondoc.Object, 0, 2)
	append(&data, jsondoc.Member{"AnimationName", proportions}, jsondoc.Member{"TimeOverride", jsondoc.Number("-1")})
	delta := ag2_node(&b, "AnimationPoseNode", 0, 2, {"Time", none()}, {"RemapRangeStart", jsondoc.Number("0")}, {"RemapRangeEnd", jsondoc.Number("1")}, {"FixedTime", jsondoc.Number("0")}, {"UseFramesAsInput", false}, {"DefaultVariationData", data}, {"Overrides", make(jsondoc.Array)})
	weight := ag2_node(&b, "ConstFloatNode", 0, 3, {"Value", jsondoc.Number("1")})
	layer := ag2_node(&b, "LocalLayerNode", 1, 2, {"Input", ag2_add(nodes, delta)}, {"Weight", ag2_add(nodes, weight)}, {"RootMotionWeight", none()}, {"BoneMask", none()}, {"BlendMode", string("Additive")}, {"IsSynchronized", false}, {"IgnoreEvents", true})
	layers := make(jsondoc.Array)
	append(&layers, ag2_ref(ag2_add(nodes, layer), AG2_LAYER_OUTPUT))
	blend := ag2_node(&b, "LayerBlendNode", 2, 0, {"Base", base}, {"Layers", layers}, {"OnlySampleBaseRootMotion", true})
	reference := ag2_add(nodes, blend)
	// The output is found again: nodes moved as they grew.
	for &n in nodes {
		if o, ok := &n.(jsondoc.Object); ok && ag2_text(o, "_class") == "PoseResultNode" {
			jsondoc.set(o, "Pose", reference)
		}
	}
	return out, ""
}

// The .anim source of a one-frame clip of proportions (source_file, in the
// skeleton's units times import_scale) on skeleton, additive relative to the
// skeleton's reference pose.
animgraph2_proportions_clip :: proc(source_file, skeleton: string, import_scale: f64, allocator := context.allocator) -> kv3.Document {
	doc := animgraph2_clip_source(source_file, skeleton, import_scale, allocator)
	kv3.set(&doc.root, "m_additiveType", kv3.make_string("RelativeToSkeleton"))
	return doc
}

// A state to select: its name, the parameter options that select it and what
// it plays.
@(private = "file")
Ag2_Choice_Kind :: enum u8 {
	// The original graph, as it was.
	Original,
	// One clip.
	Clip,
	// A nested state machine of group.
	Group,
	// Nothing.
	Off,
}

@(private = "file")
Ag2_Choice :: struct {
	name:      string,
	ids:       []string,
	kind:      Ag2_Choice_Kind,
	original:  jsondoc.Array,
	clip:      Smartport_Clip,
	animation: string,
	group:     []Ag2_Choice,
}

@(private = "file")
ag2_clip_choice :: proc(c: Smartport_Clip, animation: string) -> Ag2_Choice {
	ids := make([]string, 1)
	ids[0] = c.name
	return {name = c.name, ids = ids, kind = .Clip, clip = c, animation = animation}
}

@(private = "file")
Ag2_Builder :: struct {
	seed:           string,
	// Every identifier in the document, lower case: new ones must be unique
	// across all nested graphs.
	ids:            map[string]bool,
	next:           int,
	parameter_id:   string,
	parameter_name: string,
}

// Stable identifiers: the same port of the same model always writes the
// same graph.
@(private = "file")
ag2_new_id :: proc(b: ^Ag2_Builder) -> string {
	for {
		id := animgraph2_stable_guid(fmt.tprintf("%s/%d", b.seed, b.next))
		b.next += 1
		key := strings.to_lower(id, context.temp_allocator)
		if !(key in b.ids) {
			b.ids[key] = true
			return id
		}
	}
}

// FNV-1a over the text, twice with different bases: a GUID that is the same on
// every run and machine (written as .NET writes a Guid made from those bytes).
animgraph2_stable_guid :: proc(text: string, allocator := context.allocator) -> string {
	bytes: [16]byte
	for half in 0 ..< 2 {
		hash: u64 = half == 0 ? 14695981039346656037 : 1099511628211 * 31
		for c in transmute([]byte)text {
			hash = (hash ~ u64(c)) * 1099511628211
		}
		for k in 0 ..< 8 {
			bytes[half * 8 + k] = byte(hash >> (8 * uint(k)))
		}
	}
	order := [16]int{3, 2, 1, 0, 5, 4, 7, 6, 8, 9, 10, 11, 12, 13, 14, 15}
	hex := "0123456789abcdef"
	out := make([]byte, 36, allocator)
	o := 0
	for index, i in order {
		if i == 4 || i == 6 || i == 8 || i == 10 {
			out[o] = '-'
			o += 1
		}
		out[o], out[o + 1] = hex[bytes[index] >> 4], hex[bytes[index] & 15]
		o += 2
	}
	return string(out)
}

@(private = "file")
ag2_node :: proc(b: ^Ag2_Builder, type: string, column, row: int, properties: ..jsondoc.Member) -> jsondoc.Object {
	node := make(jsondoc.Object, 0, len(properties) + 4)
	append(&node, jsondoc.Member{"_class", type})
	append(&node, ..properties)
	append(&node, jsondoc.Member{"Identifier", ag2_new_id(b)})
	append(&node, jsondoc.Member{"Position", ag2_position(column, row)})
	append(&node, jsondoc.Member{"HandleOffsets", make(jsondoc.Object)})
	return node
}

@(private = "file")
ag2_ref :: proc(node: jsondoc.Object, output: string) -> jsondoc.Object {
	node := node
	ref := make(jsondoc.Object, 0, 2)
	append(&ref, jsondoc.Member{"Identifier", ag2_text(&node, "Identifier")})
	append(&ref, jsondoc.Member{"Output", output})
	return ref
}

@(private = "file")
ag2_add :: proc(nodes: ^jsondoc.Array, node: jsondoc.Object, output := AG2_POSE_OUTPUT) -> jsondoc.Object {
	append(nodes, node)
	return ag2_ref(node, output)
}

@(private = "file")
ag2_position :: proc(column, row: int) -> string {
	return fmt.aprintf("%d,%d", column * AG2_COLUMN_WIDTH, row * AG2_ROW_HEIGHT)
}

@(private = "file")
ag2_strings :: proc(values: []string) -> jsondoc.Array {
	out := make(jsondoc.Array, 0, len(values))
	for v in values {
		append(&out, v)
	}
	return out
}

// A state's graph: what it plays (built into a node list) feeding the graph's
// result node.
@(private = "file")
ag2_state_graph :: proc(b: ^Ag2_Builder, choice: Ag2_Choice) -> jsondoc.Array {
	switch choice.kind {
	case .Original:
		return choice.original
	case .Off:
		nodes := make(jsondoc.Array)
		append(&nodes, ag2_node(b, "PoseResultNode", 2, 0))
		return nodes
	case .Clip:
		nodes := make(jsondoc.Array)
		data := make(jsondoc.Object)
		jsondoc.set(&data, "AnimationName", choice.animation)
		jsondoc.set(&data, "SpeedMultiplier", jsondoc.Number("1"))
		jsondoc.set(&data, "StartSyncEventOffset", jsondoc.Number("0"))
		clip := ag2_node(b, "AnimationClipNode", 0, 0, {"Loop", choice.clip.looping}, {"SampleRootMotion", false}, {"DefaultVariationData", data}, {"Overrides", make(jsondoc.Array)})
		pose := ag2_add(&nodes, clip)
		inject_at(&nodes, 0, ag2_node(b, "PoseResultNode", 2, 0, {"Pose", pose}))
		return nodes
	case .Group:
		nodes := make(jsondoc.Array)
		pose := ag2_machine(b, choice.group, choice.name, &nodes)
		inject_at(&nodes, 0, ag2_node(b, "PoseResultNode", 2, 0, {"Pose", pose}))
		return nodes
	}
	return nil
}

// A state machine (added to nodes) playing the choice the parameter selects.
@(private = "file")
ag2_machine :: proc(b: ^Ag2_Builder, choices: []Ag2_Choice, name: string, nodes: ^jsondoc.Array) -> jsondoc.Object {
	choices := choices
	// The first state (the original graph, or no additive clip) stays at the
	// top; the rest nest in groups.
	if len(choices) > ANIMGRAPH2_MAX_STATES {
		size := (len(choices) - 1 + ANIMGRAPH2_MAX_STATES - 2) / (ANIMGRAPH2_MAX_STATES - 1)
		rest := choices[1:]
		grouped := make([dynamic]Ag2_Choice, context.temp_allocator)
		append(&grouped, choices[0])
		for start, g := 0, 0; start < len(rest); start, g = start + size, g + 1 {
			group := rest[start:min(start + size, len(rest))]
			ids := make([dynamic]string)
			for c in group {
				append(&ids, ..c.ids)
			}
			append(&grouped, Ag2_Choice{name = fmt.aprintf("%s %d", name, g + 1), ids = ids[:], kind = .Group, group = group})
		}
		choices = grouped[:]
	}
	parameter_node :: proc(b: ^Ag2_Builder) -> jsondoc.Object {
		return ag2_node(b, "IDParameterNode", 0, 0, {"ParameterIdentifier", b.parameter_id}, {"ParameterName", b.parameter_name})
	}
	matches :: proc(b: ^Ag2_Builder, id: jsondoc.Object, options: []string, row: int) -> jsondoc.Object {
		return ag2_node(b, "IDComparisonNode", 1, row, {"Id", jsondoc.clone(id)}, {"Comparison", string("Matches")}, {"Ids", ag2_strings(options)})
	}
	global := make(jsondoc.Array)
	entry := make(jsondoc.Array)
	global_id := ag2_add(&global, parameter_node(b), AG2_VALUE_OUTPUT)
	entry_id := ag2_add(&entry, parameter_node(b), AG2_VALUE_OUTPUT)
	states := make(jsondoc.Array)
	conditions := make(jsondoc.Array)
	names := make([dynamic]string, context.temp_allocator)
	for choice, i in choices {
		append(&names, choice.name)
		graph := make(jsondoc.Object)
		jsondoc.set(&graph, "Version", jsondoc.Number("1"))
		jsondoc.set(&graph, "nodes", ag2_state_graph(b, choice))
		state := make(jsondoc.Object)
		jsondoc.set(&state, "Name", choice.name)
		jsondoc.set(&state, "Type", string(choice.kind == .Off ? "Off" : "BlendTree"))
		jsondoc.set(&state, "Events", make(jsondoc.Array))
		jsondoc.set(&state, "TimedEvents", make(jsondoc.Array))
		jsondoc.set(&state, "TransitionOrder", make(jsondoc.Array))
		jsondoc.set(&state, "Position", ag2_position(i % 8, i / 8))
		jsondoc.set(&state, "Graph", graph)
		append(&states, state)
		condition := ag2_add(&global, matches(b, global_id, choice.ids, i))
		append(&global, ag2_node(b, "GlobalTransitionNode", 2, i,
			{"StateName", choice.name}, {"Condition", condition}, {"TransitionName", strings.concatenate({"To ", choice.name})},
			{"Duration", jsondoc.Number(AG2_BLEND_SECONDS)}, {"TimeMatch", string("None")}, {"BlendWeightEasing", string("Linear")},
			{"RootMotionBlend", string("Blend")}, {"CanBeForced", true}))
		append(&conditions, ag2_add(&entry, matches(b, entry_id, choice.ids, i)))
	}
	append(&entry, ag2_node(b, "EntryStateOverrideConditionsNode", 2, 0, {"States", ag2_strings(names[:])}, {"Conditions", conditions}))
	global_graph := make(jsondoc.Object)
	jsondoc.set(&global_graph, "Version", jsondoc.Number("1"))
	jsondoc.set(&global_graph, "nodes", global)
	jsondoc.set(&global_graph, "Kind", string("GlobalTransitions"))
	entry_graph := make(jsondoc.Object)
	jsondoc.set(&entry_graph, "Version", jsondoc.Number("1"))
	jsondoc.set(&entry_graph, "nodes", entry)
	jsondoc.set(&entry_graph, "Kind", string("EntryOverrides"))
	return ag2_add(nodes, ag2_node(b, "StateMachineNode", 0, 0,
		{"States", states}, {"Conduits", make(jsondoc.Array)}, {"GlobalGraph", global_graph}, {"EntryGraph", entry_graph},
		{"DefaultState", choices[0].name}))
}

// Every identifier already in the document.
@(private = "file")
ag2_identifiers :: proc(v: ^jsondoc.Value, ids: ^map[string]bool) {
	#partial switch &x in v {
	case jsondoc.Array:
		for &item in x {
			ag2_identifiers(&item, ids)
		}
	case jsondoc.Object:
		for &m in x {
			if s, ok := m.value.(string); ok && m.key == "Identifier" {
				ids[strings.to_lower(s, context.temp_allocator)] = true
			} else {
				ag2_identifiers(&m.value, ids)
			}
		}
	}
}

// ---- SmartPortAnimGraph2Port ----------------------------------------------------

// The source's graph for model_path on skeleton (the target's .skel): each
// animation it plays becomes its port in animations (keyed by the path the
// graph names), and each bone a node or parameter names becomes its target
// bone in bone_names (source to target). Variations are dropped.
smartport_rebase_graph2 :: proc(graph: jsondoc.Value, model_path, skeleton: string, animations: map[string]string, bone_names: map[string]string, allocator := context.allocator) -> (out: jsondoc.Value, error: string) {
	context.allocator = allocator
	out = jsondoc.clone(graph)
	animgraph2_copy_for_model(&out, model_path)
	Lookup :: struct {
		animations: map[string]string,
		missing:    string,
	}
	lookup := Lookup{animations = make(map[string]string, len(animations), context.temp_allocator)}
	for name, port in animations {
		clean, _ := strings.replace_all(name, `\`, "/", context.temp_allocator)
		lookup.animations[strings.to_lower(clean, context.temp_allocator)] = port
	}
	animgraph2_rewrite_animations(&out, proc(data: rawptr, name: string) -> (string, bool) {
		l := (^Lookup)(data)
		clean, _ := strings.replace_all(name, `\`, "/", context.temp_allocator)
		if port, ok := l.animations[strings.to_lower(clean, context.temp_allocator)]; ok {
			return port, true
		}
		if l.missing == "" {
			l.missing = name
		}
		return "", false
	}, &lookup)
	if lookup.missing != "" {
		return nil, fmt.aprintf("No ported clip for the source graph's animation %s", lookup.missing)
	}
	jsondoc.set(&out.(jsondoc.Object), "Skeleton", skeleton)
	ag2_rename_bones(&out, bone_names)
	return out, ""
}

@(private = "file")
ag2_rename_bones :: proc(v: ^jsondoc.Value, bone_names: map[string]string) {
	#partial switch &x in v {
	case jsondoc.Array:
		for &item in x {
			ag2_rename_bones(&item, bone_names)
		}
	case jsondoc.Object:
		properties := AG2_BONE_PROPERTIES
		for &m in x {
			if bone, ok := m.value.(string); ok && slice.contains(properties[:], m.key) {
				if renamed, found := bone_names[bone]; found {
					m.value = renamed
				}
			} else {
				ag2_rename_bones(&m.value, bone_names)
			}
		}
	}
}

// The .skel source of a skeleton with the bones of source_file (a DMX in
// engine units) and the bone masks of masks (the source skeleton's compiled
// data, or its .skel source), each bone renamed by bone_names. Mask entries
// the target lacks are left out; a mask left with none keeps its name with a
// zero weight, so the graph's mask nodes still compile.
smartport_skeleton2 :: proc(source_file: string, masks: ^kv3.Node, bone_names: map[string]string, target_bones: []string, allocator := context.allocator) -> (doc: kv3.Document, error: string) {
	context.allocator = allocator
	if len(target_bones) == 0 {
		return {}, "The target skeleton has no bones."
	}
	doc = animgraph2_skeleton_source(source_file)
	out := kv3.make_array()
	definitions := kv3.member(masks, "m_maskDefinitions")
	if definitions == nil {
		definitions = kv3.member(masks, "m_boneMaskSetDefinitions")
	}
	if definitions != nil && definitions.kind == .Array {
		for &mask in definitions.items {
			if mask.kind != .Object {
				continue
			}
			id, has_id := kv3.has_text(&mask, "m_ID")
			if !has_id || id == "" {
				continue
			}
			list := kv3.member(&mask, "m_primaryWeightList")
			ids := kv3.items_of(list, "m_boneIDs")
			weights := kv3.items_of(list, "m_weights")
			names := kv3.make_array()
			values := kv3.make_array()
			for &item, i in ids {
				if item.kind != .String {
					continue
				}
				bone := bone_names[item.text] or_else item.text
				if !slice.contains(target_bones, bone) {
					continue
				}
				duplicate := false
				for &n in names.items {
					duplicate ||= n.text == bone
				}
				if duplicate {
					continue
				}
				weight: f64 = 1
				if i < len(weights) {
					if weight, error = ag2_number(&weights[i]); error != "" {
						return
					}
				}
				append(&names.items, kv3.make_string(bone))
				append(&values.items, kv3.make_double(weight))
			}
			if len(names.items) == 0 {
				append(&names.items, kv3.make_string(target_bones[0]))
				append(&values.items, kv3.make_double(0))
			}
			default_weight: f64 = 1
			if d := kv3.member(list, "m_defaultFloatChannelWeight"); d != nil {
				if default_weight, error = ag2_number(d); error != "" {
					return
				}
			}
			primary := kv3.make_object()
			kv3.set(&primary, "m_boneIDs", names)
			kv3.set(&primary, "m_weights", values)
			kv3.set(&primary, "m_defaultFloatChannelWeight", kv3.make_double(default_weight))
			entry := kv3.make_object()
			kv3.set(&entry, "m_ID", kv3.make_string(id))
			kv3.set(&entry, "m_primaryWeightList", primary)
			append(&out.items, entry)
		}
	}
	kv3.set(&doc.root, "m_boneMaskSetDefinitions", out)
	return doc, ""
}

@(private = "file")
ag2_number :: proc(n: ^kv3.Node) -> (value: f64, error: string) {
	#partial switch n.kind {
	case .Double, .Int, .UInt:
		return kv3.number(n), ""
	}
	return 0, "Expected a number in the compiled skeleton's masks."
}

// Root motion axes a clip moves along.
Animgraph2_Motion :: struct {
	x, y, z, yaw: bool,
}

// What an .anim written by smartport_clip2 holds beyond its source.
Animgraph2_Clip_Options :: struct {
	// A pose of identities (a DMX) the clip's deltas are relative to; "" for a
	// full-pose clip.
	additive_base: string,
	// The source clip's compiled data: its events and sync track are kept (the
	// written source has the same frames); nil for none.
	compiled:      ^kv3.Node,
	// The axes extracted from the root bone (the written source carries its
	// root motion in the root), or nil.
	motion:        Maybe(Animgraph2_Motion),
	// Scales the source's translations into the skeleton's units.
	import_scale:  f64,
}

// The .anim source of source_file on skeleton, in engine units.
smartport_clip2 :: proc(source_file, skeleton: string, options: Animgraph2_Clip_Options, allocator := context.allocator) -> kv3.Document {
	context.allocator = allocator
	doc := animgraph2_clip_source(source_file, skeleton, options.import_scale == 0 ? 1 : options.import_scale)
	root := &doc.root
	if options.additive_base != "" {
		kv3.set(root, "m_additiveType", kv3.make_string(ANIMGRAPH2_ADDITIVE_TYPE))
		kv3.set(root, "m_additiveBaseFilename", kv3.make_string(options.additive_base))
		kv3.set(root, "m_nAdditiveBaseTake", kv3.make_int(0))
		kv3.set(root, "m_nAdditiveBaseFrameIdx", kv3.make_int(0))
	}
	if options.compiled != nil {
		if tracks := animgraph2_event_tracks(options.compiled); len(tracks.items) > 0 {
			kv3.set(root, "m_eventTracks", tracks)
		}
	}
	if axes, ok := options.motion.?; ok {
		kv3.set(root, "m_bExtractMotion", kv3.make_bool(true))
		kv3.set(root, "m_motionExtractionBone", kv3.make_string(""))
		kv3.set(root, "m_bExtractMotionTX", kv3.make_bool(axes.x))
		kv3.set(root, "m_bExtractMotionTY", kv3.make_bool(axes.y))
		kv3.set(root, "m_bExtractMotionTZ", kv3.make_bool(axes.z))
		kv3.set(root, "m_bExtractMotionRZ", kv3.make_bool(axes.yaw))
	}
	return doc
}

// A compiled clip's events as source event tracks: one per event class, in
// the order the clip lists them. Compiled times run from 0 to 1 over the
// clip, source times are frames. The sync track is the track whose events
// start where the compiled sync events do; they keep the sync IDs.
animgraph2_event_tracks :: proc(compiled: ^kv3.Node, allocator := context.allocator) -> kv3.Node {
	context.allocator = allocator
	last := max(kv3.number_of(compiled, "m_nNumFrames", 1) - 1, 0)
	tracks := kv3.make_array()
	for &event in kv3.items_of(compiled, "m_events") {
		if event.kind != .Object {
			continue
		}
		type := kv3.text_of(&event, "_class")
		track: ^kv3.Node
		for &t in tracks.items {
			if kv3.text_of(&t, "m_eventClassName") == type {
				track = &t
			}
		}
		if track == nil {
			t := kv3.make_object()
			kv3.set(&t, "m_eventClassName", kv3.make_string(type))
			kv3.set(&t, "m_bIsSyncTrack", kv3.make_bool(false))
			kv3.set(&t, "m_bIsDisabled", kv3.make_bool(false))
			kv3.set(&t, "m_events", kv3.make_array())
			append(&tracks.items, t)
			track = &tracks.items[len(tracks.items) - 1]
		}
		item := kv3.make_object()
		for &f in event.members {
			switch f.key {
			case "_class":
			case "m_startTime", "m_duration":
				kv3.set(&item, f.key, kv3.make_double(kv3.number(&f.value) * last))
			case:
				kv3.set(&item, f.key, ag2_unflagged(f.value))
			}
		}
		append(&kv3.member(track, "m_events").items, item)
	}
	sync := kv3.items_of(kv3.member(compiled, "m_syncTrack"), "m_syncEvents")
	if len(sync) > 0 {
		for &track in tracks.items {
			events := kv3.member(&track, "m_events").items[:]
			if len(events) != len(sync) {
				continue
			}
			order := make([]int, len(events), context.temp_allocator)
			for i in 0 ..< len(order) {
				order[i] = i
			}
			Sorting :: struct {
				events: []kv3.Node,
			}
			sorting := Sorting{events}
			context.user_ptr = &sorting
			slice.stable_sort_by(order, proc(a, b: int) -> bool {
				s := (^Sorting)(context.user_ptr)
				return kv3.number_of(&s.events[a], "m_startTime") < kv3.number_of(&s.events[b], "m_startTime")
			})
			matched := true
			for k, i in order {
				if abs(kv3.number_of(&events[k], "m_startTime") - kv3.number_of(&sync[i], "m_startTime") * last) > AG2_SYNC_TOLERANCE {
					matched = false
				}
			}
			if !matched {
				continue
			}
			kv3.set(&track, "m_bIsSyncTrack", kv3.make_bool(true))
			for k, i in order {
				if id := kv3.member(&sync[i], "m_ID"); id != nil {
					kv3.set(&events[k], "m_ID", ag2_unflagged(id^))
				} else {
					kv3.set(&events[k], "m_ID", kv3.Node{})
				}
			}
			break
		}
	}
	return tracks
}

// A copy without the value flags compiled data marks some values with
// (resource:"path"), which source documents don't use.
@(private = "file")
ag2_unflagged :: proc(n: kv3.Node) -> kv3.Node {
	out := kv3.clone(n)
	clear_flags :: proc(n: ^kv3.Node) {
		n.flag = .None
		for &item in n.items {
			clear_flags(&item)
		}
		for &f in n.members {
			clear_flags(&f.value)
		}
	}
	clear_flags(&out)
	return out
}

// The IK goals of an AnimGraph2 graph: each bone a two-bone IK node reaches
// for (a constant bone target, possibly offset), mapped to the node's
// effector bone.
animgraph2_ik_targets :: proc(graph: jsondoc.Value, goals: ^map[string]string) -> (error: string) {
	nodes := make(map[string]^jsondoc.Object, 256, context.temp_allocator)
	graph := graph
	collect :: proc(v: ^jsondoc.Value, nodes: ^map[string]^jsondoc.Object) {
		#partial switch &x in v {
		case jsondoc.Array:
			for &item in x {
				collect(&item, nodes)
			}
		case jsondoc.Object:
			if ag2_member(&x, "_class") != nil {
				if id, ok := ag2_string(&x, "Identifier"); ok {
					nodes[id] = &x
				}
			}
			for &m in x {
				collect(&m.value, nodes)
			}
		}
	}
	collect(&graph, &nodes)
	input :: proc(nodes: map[string]^jsondoc.Object, node: ^jsondoc.Object, key: string) -> ^jsondoc.Object {
		ref := ag2_member(node, key)
		if ref == nil {
			return nil
		}
		r, ok := &ref.(jsondoc.Object)
		if !ok {
			return nil
		}
		id, has := ag2_string(r, "Identifier")
		return has ? nodes[id] : nil
	}
	ordered := make([dynamic]^jsondoc.Object, context.temp_allocator)
	for _, n in nodes {
		append(&ordered, n)
	}
	for node in ordered {
		if ag2_text(node, "_class") != "TwoBoneIKNode" {
			continue
		}
		data := ag2_member(node, "DefaultVariationData")
		if data == nil {
			continue
		}
		d, is_object := &data.(jsondoc.Object)
		effector := is_object ? ag2_text(d, "EffectorBone") : ""
		if effector == "" {
			continue
		}
		target := input(nodes, node, "EffectorTarget")
		for target != nil && ag2_text(target, "_class") == "TargetOffsetNode" {
			target = input(nodes, target, "Target")
		}
		if target == nil || ag2_text(target, "_class") != "ConstBoneTargetNode" {
			continue
		}
		goal := ag2_text(target, "Bone")
		if goal == "" {
			continue
		}
		if previous, found := goals[goal]; found && previous != effector {
			return fmt.tprintf("Conflicting IK effectors for goal: %s", goal)
		}
		goals[strings.clone(goal)] = strings.clone(effector)
	}
	return ""
}

// ---- JSON helpers ------------------------------------------------------------------

// A member by exact key, or nil.
@(private = "file")
ag2_member :: proc(o: ^jsondoc.Object, key: string) -> ^jsondoc.Value {
	for &m in o {
		if m.key == key {
			return &m.value
		}
	}
	return nil
}

@(private = "file")
ag2_string :: proc(o: ^jsondoc.Object, key: string) -> (s: string, ok: bool) {
	v := ag2_member(o, key)
	if v == nil {
		return "", false
	}
	s, ok = v.(string)
	return
}

@(private = "file")
ag2_text :: proc(o: ^jsondoc.Object, key: string) -> string {
	s, _ := ag2_string(o, key)
	return s
}
