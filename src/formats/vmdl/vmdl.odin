// s&box ModelDoc files: a model (.vmdl) and the prefabs it pulls in, the
// AnimGraph2 files around it (.ag graphs, .skel skeletons, .anim clips) and the
// materials (.vmat) its meshes use. This reads what they reference; the files
// themselves (meshes, clips, textures) are read by their own readers.
package vmdl

import "core:encoding/json"
import "core:strconv"
import "core:strings"

import "../kv3"
import "../../keyvalues"

// Gives the text of a file named by an s&box path (models/x/y.vmdl_prefab),
// relative to the content roots.
Loader :: struct {
	procedure: proc(data: rawptr, path: string) -> (text: string, ok: bool),
	data:      rawptr,
}

// A mesh file the model renders, and which of its meshes.
Render_Mesh :: struct {
	name:     string,
	filename: string,
	// The file's mesh nodes it keeps; every one when exclude_by_default is false.
	exceptions:         []string,
	exclude_by_default: bool,
	scale:    f32,
	// import_rotation (pitch, yaw, roll in degrees) and import_translation.
	rotation:    [3]f32,
	translation: [3]f32,
}

// An animation the model lists: a clip in a source file.
Animation :: struct {
	name:       string,
	source:     string,
	take:       int,
	// -1 for the clip's own ends and rate.
	start:      int,
	end:        int,
	fps:        f32,
	looping:    bool,
	// The frames go from the last to the first.
	reversed:   bool,
	additive:   bool,
	footsteps:  []Footstep,
	extract_motion: Extract_Motion,
	// ModelDoc's note on it.
	note:       string,
}

Material_Remap :: struct {
	from, to: string,
}

Model :: struct {
	// Meshes shown by default: the first level of detail and each body group's
	// first choice.
	meshes:          []Render_Mesh,
	animations:      []Animation,
	// Rest-pose sequences (AnimBindPose) by name.
	poses:           []string,
	// ScaleAndMirror's scale, 1 when the model has none.
	scale:           f32,
	material_remaps: []Material_Remap,
	// The classic graph (.vanmgrph) and the AnimGraph2 graph (.ag), "" for none.
	anim_graph:      string,
	animation_graph: string,
	base_model:      string,
	// The attachments' names.
	attachments:     []string,
	// Prefabs the loader could not give.
	missing:         []string,
	// The mask a renderer shows by default (each body group's first choice; a
	// bit per choice in file order), 0 for a model without body groups.
	body_groups:     u64,
	// The ragdoll: shapes, joints, masses and hitboxes, prefabs included.
	physics:         Physics,
}

// Reads a model and the prefabs it pulls in, depth first in file order.
read :: proc(text: string, loader: Loader, allocator := context.allocator) -> (result: Model, error: string) {
	context.allocator = allocator
	r := Reading {
		loader = loader,
		scale  = 1,
	}
	r.meshes = make([dynamic]Render_Mesh)
	r.animations = make([dynamic]Animation)
	r.poses = make([dynamic]string)
	r.remaps = make([dynamic]Material_Remap)
	r.missing = make([dynamic]string)
	r.attachments = make([dynamic]string)
	r.lod0 = make(map[string]bool)
	r.lodded = make(map[string]bool)
	r.hidden = make(map[string]bool)
	if error = read_document(&r, text, 0); error != "" {
		return
	}
	meshes := make([dynamic]Render_Mesh, 0, len(r.meshes))
	for m in r.meshes {
		if r.hidden[m.name] || (r.lodded[m.name] && !r.lod0[m.name]) {
			continue
		}
		append(&meshes, m)
	}
	return {
			meshes = meshes[:],
			animations = r.animations[:],
			poses = r.poses[:],
			scale = r.scale,
			material_remaps = r.remaps[:],
			anim_graph = r.anim_graph,
			animation_graph = r.animation_graph,
			base_model = r.base_model,
			attachments = r.attachments[:],
			missing = r.missing[:],
			body_groups = r.body_groups,
			physics = reading_physics(r),
		},
		""
}

@(private)
Reading :: struct {
	loader:          Loader,
	meshes:          [dynamic]Render_Mesh,
	animations:      [dynamic]Animation,
	poses:           [dynamic]string,
	remaps:          [dynamic]Material_Remap,
	attachments:     [dynamic]string,
	missing:         [dynamic]string,
	scale:           f32,
	anim_graph:      string,
	animation_graph: string,
	base_model:      string,
	// Meshes in the nearest level of detail, in any level, and not shown by default.
	lod0:            map[string]bool,
	lodded:          map[string]bool,
	hidden:          map[string]bool,
	lowest_switch:   f64,
	has_lod:         bool,
	// Body group choices so far, and the first choice of each group's bit.
	choices:         int,
	body_groups:     u64,
	physics:         Physics_Reading,
}

@(private)
read_document :: proc(r: ^Reading, text: string, depth: int) -> (error: string) {
	root: kv3.Value
	if root, error = kv3.parse(text); error != "" {
		return
	}
	node := kv3.get(root, "rootNode")
	if node == nil {
		return "VMDL: no rootNode"
	}
	if depth == 0 {
		r.anim_graph = kv3.get_string(node, "anim_graph_name")
		r.animation_graph = kv3.get_string(node, "animation_graph_name")
		r.base_model = kv3.get_string(node, "base_model_name")
	}
	visit(r, node, depth)
	return ""
}

// Which of a mesh file's nodes a node takes: all but the exceptions, or none but
// them when they are excluded by default.
@(private)
import_filter :: proc(node: kv3.Value) -> (exceptions: []string, exclude_by_default: bool) {
	filter := kv3.get(node, "import_filter")
	if filter == nil {
		return
	}
	list := make([dynamic]string)
	for e in kv3.get_array(filter, "exception_list") {
		if s, ok := e.(string); ok {
			append(&list, s)
		}
	}
	return list[:], kv3.get_bool(filter, "exclude_by_default")
}

@(private)
visit :: proc(r: ^Reading, node: kv3.Value, depth: int) {
	if is_disabled(node) {
		return
	}
	class := kv3.get_string(node, "_class")
	if !r.physics.piece && read_physics_node(&r.physics, node, class) {
		return
	}
	switch class {
	case "BreakPieceList":
		saved := r.physics.piece
		r.physics.piece = true
		for c in kv3.get_array(node, "children") {
			visit(r, c, depth)
		}
		r.physics.piece = saved
		return
	case "Folder", "HitboxSet":
		// Folders name the shapes and joints in them; a set names its hitboxes.
		saved_folder, saved_set := r.physics.folder, r.physics.set
		if class == "Folder" {
			r.physics.folder = kv3.get_string(node, "name")
		} else {
			r.physics.set = kv3.get_string(node, "name")
		}
		for c in kv3.get_array(node, "children") {
			visit(r, c, depth)
		}
		r.physics.folder, r.physics.set = saved_folder, saved_set
		return
	case "Prefab":
		path := kv3.get_string(node, "target_file")
		// Prefabs nest; a cycle stops here.
		if path == "" || depth > 16 || r.loader.procedure == nil {
			return
		}
		if text, ok := r.loader.procedure(r.loader.data, path); ok {
			read_document(r, text, depth + 1)
		} else {
			append(&r.missing, path)
		}
		return
	case "RenderMeshFile":
		m := Render_Mesh {
			name     = kv3.get_string(node, "name"),
			filename = kv3.get_string(node, "filename"),
			scale    = f32(kv3.get_number(node, "import_scale", 1)),
			rotation = vec3_of(node, "import_rotation"),
			translation = vec3_of(node, "import_translation"),
		}
		m.exceptions, m.exclude_by_default = import_filter(node)
		if m.filename != "" {
			append(&r.meshes, m)
		}
	case "AnimFile":
		a := Animation {
			name    = kv3.get_string(node, "name"),
			source  = kv3.get_string(node, "source_filename"),
			take    = int(kv3.get_number(node, "take", 0)),
			start   = int(kv3.get_number(node, "start_frame", -1)),
			end     = int(kv3.get_number(node, "end_frame", -1)),
			fps     = f32(kv3.get_number(node, "framerate", -1)),
			looping = kv3.get_bool(node, "looping"),
			reversed = kv3.get_bool(node, "reverse"),
			note    = kv3.get_string(node, "note"),
		}
		steps := make([dynamic]Footstep)
		for c in kv3.get_array(node, "children") {
			switch kv3.get_string(c, "_class") {
			case "AnimEvent":
				if kv3.get_string(c, "event_class") == FOOTSTEP_EVENT {
					append(&steps, footstep_of(kv3.get(c, "event_keys"), f32(kv3.get_number(c, "event_frame", 0))))
				}
			case "AnimSubtract", "AnimSubtractModelSpace":
				a.additive = true
			case "ExtractMotion":
				a.extract_motion = {
					bone   = kv3.get_string(c, "root_bone_name"),
					tx     = kv3.get_bool(c, "extract_tx"),
					ty     = kv3.get_bool(c, "extract_ty"),
					tz     = kv3.get_bool(c, "extract_tz"),
					rz     = kv3.get_bool(c, "extract_rz"),
					linear = kv3.get_bool(c, "linear"),
				}
			}
		}
		a.footsteps = steps[:]
		append(&r.animations, a)
	case "Attachment":
		if name := kv3.get_string(node, "name"); name != "" {
			append(&r.attachments, name)
		}
	case "AnimBindPose":
		append(&r.poses, kv3.get_string(node, "name"))
	case "ModelModifier_ScaleAndMirror":
		r.scale *= f32(kv3.get_number(node, "scale", 1))
	case "DefaultMaterialGroup":
		for remap in kv3.get_array(node, "remaps") {
			append(&r.remaps, Material_Remap{from = kv3.get_string(remap, "from"), to = kv3.get_string(remap, "to")})
		}
	case "LODGroup":
		threshold := kv3.get_number(node, "switch_threshold", 0)
		meshes := kv3.get_array(node, "meshes")
		if !r.has_lod || threshold < r.lowest_switch {
			r.has_lod = true
			r.lowest_switch = threshold
			clear(&r.lod0)
		}
		for m in meshes {
			if s, ok := m.(string); ok {
				r.lodded[s] = true
				if threshold == r.lowest_switch {
					r.lod0[s] = true
				}
			}
		}
	case "BodyGroup":
		first := true
		for choice in kv3.get_array(node, "children") {
			if kv3.get_string(choice, "_class") != "BodyGroupChoice" {
				continue
			}
			if first && r.choices < 64 {
				r.body_groups |= 1 << u64(r.choices)
			}
			first = false
			r.choices += 1
		}
		// Every choice but the first is hidden by default.
		for choice, i in kv3.get_array(node, "children") {
			if i == 0 || kv3.get_string(choice, "_class") != "BodyGroupChoice" {
				continue
			}
			for m in kv3.get_array(choice, "meshes") {
				if s, ok := m.(string); ok {
					r.hidden[s] = true
				}
			}
		}
		// Meshes the first choice shows stay shown, even when a later choice repeats them.
		if choices := kv3.get_array(node, "children"); len(choices) > 0 {
			for m in kv3.get_array(choices[0], "meshes") {
				if s, ok := m.(string); ok {
					r.hidden[s] = false
				}
			}
		}
		return
	}
	for c in kv3.get_array(node, "children") {
		visit(r, c, depth)
	}
}

// An AnimGraph2 skeleton (.skel): the mesh file it takes its bones from, more
// files whose bones it adds, and its scale.
Skeleton_Document :: struct {
	source:     string,
	additional: []string,
	scale:      f32,
}

read_skeleton :: proc(text: string, allocator := context.allocator) -> (result: Skeleton_Document, error: string) {
	context.allocator = allocator
	root: kv3.Value
	if root, error = kv3.parse(text); error != "" {
		return
	}
	result.source = kv3.get_string(root, "m_sourceFilename")
	result.scale = f32(kv3.get_number(root, "m_flGlobalScale", 1))
	list := make([dynamic]string)
	for a in kv3.get_array(root, "m_additionalSourceFilenames") {
		if s, ok := a.(string); ok {
			append(&list, s)
		}
	}
	result.additional = list[:]
	return
}

// An AnimGraph2 clip (.anim): one take of a source file.
read_clip :: proc(text: string, name: string, allocator := context.allocator) -> (result: Animation, skeleton: string, error: string) {
	context.allocator = allocator
	root: kv3.Value
	if root, error = kv3.parse(text); error != "" {
		return
	}
	result = {
		name   = name,
		source = kv3.get_string(root, "m_sourceFilename"),
		take   = int(kv3.get_number(root, "m_nTake", 0)),
		start  = int(kv3.get_number(root, "m_nStartFrame", -1)),
		end    = int(kv3.get_number(root, "m_nEndFrame", -1)),
		fps    = f32(kv3.get_number(root, "m_flImportFrameRate", -1)),
	}
	mode := kv3.get_string(root, "m_additiveType")
	result.additive = mode != "" && mode != "None"
	if kv3.get_bool(root, "m_bExtractMotion") {
		// AnimGraph2 extracts along x and y unless told otherwise.
		x, has_x := kv3.get(root, "m_bExtractMotionTX").(bool)
		y, has_y := kv3.get(root, "m_bExtractMotionTY").(bool)
		result.extract_motion = {
			bone   = kv3.get_string(root, "m_motionExtractionBone"),
			tx     = x || !has_x,
			ty     = y || !has_y,
			tz     = kv3.get_bool(root, "m_bExtractMotionTZ"),
			rz     = kv3.get_bool(root, "m_bExtractMotionRZ"),
			linear = kv3.get_bool(root, "m_bExtractMotionLinear"),
		}
	}
	steps := make([dynamic]Footstep)
	for track in kv3.get_array(root, "m_eventTracks") {
		if kv3.get_string(track, "m_eventClassName") != "CGenericEvent" || kv3.get_bool(track, "m_bIsDisabled") {
			continue
		}
		for e in kv3.get_array(track, "m_events") {
			if kv3.get_string(e, "m_name") == FOOTSTEP_EVENT {
				append(&steps, footstep_of(kv3.get(e, "m_eventData"), f32(kv3.get_number(e, "m_startTime", 0))))
			}
		}
	}
	result.footsteps = steps[:]
	return result, kv3.get_string(root, "m_animationSkeletonName"), ""
}

// A footstep event's keys, written in either casing (models write Foot as a
// string, AnimGraph2 clips as a number).
@(private)
footstep_of :: proc(keys: kv3.Value, frame: f32) -> (f: Footstep) {
	f.frame = frame
	f.volume = 1
	o, _ := keys.(kv3.Object)
	for m in o {
		switch strings.to_lower(m.key, context.temp_allocator) {
		case "foot":
			#partial switch v in m.value {
			case f64:
				f.foot = int(v)
			case i64:
				f.foot = int(v)
			case string:
				f.foot, _ = strconv.parse_int(v)
			}
		case "attachment":
			f.attachment, _ = m.value.(string)
		case "volume":
			#partial switch v in m.value {
			case f64:
				f.volume = f32(v)
			case i64:
				f.volume = f32(v)
			case string:
				f.volume, _ = strconv.parse_f32(v)
			}
		case "leg":
			f.leg, _ = m.value.(string)
		}
	}
	return
}

// What an AnimGraph2 graph (.ag, JSON) uses: its model, its skeleton and every
// clip a node or variation names, each once, in the order they appear.
Graph :: struct {
	model:    string,
	skeleton: string,
	clips:    []string,
}

read_graph :: proc(text: string, allocator := context.allocator) -> (result: Graph, error: string) {
	context.allocator = allocator
	value, err := json.parse_string(text, .JSON5, true)
	if err != nil {
		return {}, "AnimGraph2: the graph does not parse"
	}
	root, ok := value.(json.Object)
	if !ok {
		return {}, "AnimGraph2: the graph is not an object"
	}
	result.model = resource_path(root["Model"])
	result.skeleton = resource_path(root["Skeleton"])
	clips := make([dynamic]string)
	seen := make(map[string]bool, 64, context.temp_allocator)
	collect :: proc(v: json.Value, clips: ^[dynamic]string, seen: ^map[string]bool) {
		#partial switch n in v {
		case json.Object:
			if name, has := n["AnimationName"]; has {
				path := resource_path(name)
				if path != "" && !seen[path] {
					seen[path] = true
					append(clips, path)
				}
			}
			for _, child in n {
				collect(child, clips, seen)
			}
		case json.Array:
			for child in n {
				collect(child, clips, seen)
			}
		}
	}
	// Map order is not file order; walk the nodes array in order instead.
	if nodes, has := root["nodes"].(json.Array); has {
		for n in nodes {
			collect(n, &clips, &seen)
		}
	}
	if variations, has := root["variations"].(json.Array); has {
		for n in variations {
			collect(n, &clips, &seen)
		}
	}
	result.clips = clips[:]
	return result, ""
}

// A resource reference: a plain path or {"Path": ...}.
@(private)
resource_path :: proc(v: json.Value) -> string {
	#partial switch n in v {
	case json.String:
		return string(n)
	case json.Object:
		if p, ok := n["Path"].(json.String); ok {
			return string(p)
		}
	}
	return ""
}

// What a preview takes from a material: its shader, colour texture and tint,
// how see-through it is, and for s&box's procedural eye shader its iris.
Material_Document :: struct {
	shader:          string,
	// A file path, or "" when the colour is the constant in tint.
	color_texture:   string,
	// Linear RGB; alpha 1 (a tint's fourth number is no opacity).
	tint:            [4]f32,
	// Alpha: a texture whose brightness is the opacity ("" for none), times opacity.
	translucency:    string,
	opacity:         f32,
	// Cut out (alpha test, at alpha_reference) or blended (translucent) by that alpha.
	alpha_test:      bool,
	alpha_reference: f32,
	translucent:     bool,
	// Back faces drawn too (F_RENDER_BACKFACES).
	double_sided:    bool,
	// Whether the shader draws an eye procedurally (eye holds its iris).
	procedural_eye:  bool,
	eye:             Eye_Parameters,
}

// shaders/citizen_eye.shader draws the iris itself: its colour (sRGB), its
// radius and centre on the eyeball's UVs, the pupil as a fraction of the
// iris, and the seed of its fibre pattern.
Eye_Parameters :: struct {
	iris_color:  [4]f32,
	iris_radius: f32,
	iris_center: [2]f32,
	pupil:       f32,
	seed:        f32,
}

// Reads a .vmat, in KeyValues (Layer0 { ... }) or KV3 text.
read_material :: proc(text: string, allocator := context.allocator) -> (result: Material_Document, error: string) {
	context.allocator = allocator
	values := make(map[string]string, 32, context.temp_allocator)
	if strings.has_prefix(strings.trim_left_space(text), "<!--") {
		root: kv3.Value
		if root, error = kv3.parse(text); error != "" {
			return
		}
		layer := kv3.get(root, "Layer0")
		if layer == nil {
			layer = root
		}
		for key in ([]string{"shader", "TextureColor", "g_vColorTint", "TextureTranslucency", "g_flOpacityScale", "F_ALPHA_TEST", "g_flAlphaTestReference", "F_TRANSLUCENT", "F_RENDER_BACKFACES", "g_vIrisColor", "g_flIrisRadius", "g_vIrisCenter", "g_flPupilSize", "g_flDetailSeed"}) {
			if v := kv3.get_string(layer, key); v != "" {
				values[key] = v
			}
		}
	} else {
		root, ok := keyvalues.parse(text)
		if !ok {
			return result, "VMAT: the material does not parse"
		}
		layer := root
		if l, found := keyvalues.find(root, "Layer0"); found {
			layer = l
		}
		for child in layer.children {
			values[child.key] = child.value
		}
	}
	result.shader = values["shader"]
	result.tint = {1, 1, 1, 1}
	if tint, found := values["g_vColorTint"]; found {
		result.tint = parse_color(tint)
	}
	result.color_texture = values["TextureColor"]
	// A texture written as a constant colour, "[r g b a]", is a tint too.
	if strings.has_prefix(result.color_texture, "[") {
		result.tint *= parse_color(result.color_texture)
		result.color_texture = ""
	}
	result.tint.a = 1
	result.translucency = values["TextureTranslucency"]
	result.opacity = 1
	if strings.has_prefix(result.translucency, "[") {
		result.opacity = parse_vector(result.translucency).r
		result.translucency = ""
	}
	if scale, found := values["g_flOpacityScale"]; found {
		result.opacity *= parse_vector(scale).r
	}
	result.alpha_test = values["F_ALPHA_TEST"] == "1"
	result.alpha_reference = 0.5
	if reference, found := values["g_flAlphaTestReference"]; found {
		result.alpha_reference = parse_vector(reference).r
	}
	result.translucent = values["F_TRANSLUCENT"] == "1"
	result.double_sided = values["F_RENDER_BACKFACES"] == "1"
	// The eye shader's defaults, from its source (citizen_eye.shader).
	if strings.contains(result.shader, "citizen_eye") {
		result.procedural_eye = true
		result.eye = {
			iris_color  = parse_vector(values["g_vIrisColor"] or_else "[0.28 0.19 0.11]"),
			iris_radius = parse_vector(values["g_flIrisRadius"] or_else "0.20").r,
			iris_center = parse_vector(values["g_vIrisCenter"] or_else "[0.5 0.5]").xy,
			pupil       = parse_vector(values["g_flPupilSize"] or_else "0.30").r,
			seed        = parse_vector(values["g_flDetailSeed"] or_else "1").r,
		}
	}
	return
}

// "[0.8 0.6 0.5 1.0]" as RGBA; missing components stay 1.
// A colour of a .vmat, which is gamma encoded, as linear.
@(private = "file")
parse_color :: proc(text: string) -> [4]f32 {
	c := parse_vector(text)
	return {srgb_to_linear(c.r), srgb_to_linear(c.g), srgb_to_linear(c.b), c.a}
}

@(private)
parse_vector :: proc(text: string) -> (v: [4]f32) {
	v = {1, 1, 1, 1}
	inner := strings.trim(text, "[] \t")
	i := 0
	for part in strings.split_iterator(&inner, " ") {
		if part == "" || i >= 4 {
			continue
		}
		if f, ok := strconv.parse_f32(part); ok {
			v[i] = f
			i += 1
		}
	}
	return
}
