package fbx

import "core:math"
import "core:math/linalg"
import "core:slice"
import "core:strings"

import "../model"

// FBX time units per second.
TICKS_PER_SECOND :: 46_186_158_000

// Reads a file's skeleton, its meshes in the skeleton's rest pose, their
// materials and the textures those use, and the takes it holds. Units and axes
// stay the file's; the skeleton records them.
// allow_static reads a file without bones (a prop): its meshes in model
// space, with no skeleton.
read :: proc(data: []byte, allocator := context.allocator, allow_static := false) -> (scene: model.Scene, error: string) {
	context.allocator = allocator
	s: Loaded
	if error = load(&s, data, allow_static); error != "" {
		return
	}
	scene.skeleton = s.skeleton
	scene.clips = clip_infos(&s)
	read_meshes(&s, &scene)
	return scene, ""
}

// Decodes one take, sampled at the file's frame rate, together with the
// skeleton its poses are for (the same read gives).
read_clip :: proc(data: []byte, index: int, allocator := context.allocator) -> (clip: model.Clip, skeleton: model.Skeleton, error: string) {
	takes: ^Takes
	if takes, error = open_takes(data, allocator); error != "" {
		return
	}
	return read_take(takes, index, allocator)
}

// A file parsed once for as many of its takes as are wanted.
Takes :: struct {
	loaded: Loaded,
	axes:   Axes,
}

// data has to stay as long as the takes do.
open_takes :: proc(data: []byte, allocator := context.allocator) -> (takes: ^Takes, error: string) {
	context.allocator = allocator
	root: Node
	if root, error = parse(data); error != "" {
		return
	}
	takes = new(Takes)
	takes.axes = axes_of(root)
	if error = load_objects(&takes.loaded, root); error != "" {
		return nil, error
	}
	if error = load_skeleton(&takes.loaded, root); error != "" {
		return nil, error
	}
	return
}

// read_clip of a file that is open.
read_take :: proc(takes: ^Takes, index: int, allocator := context.allocator) -> (clip: model.Clip, skeleton: model.Skeleton, error: string) {
	context.allocator = allocator
	s := &takes.loaded
	if index < 0 || index >= len(s.stacks) {
		return {}, s.skeleton, "FBX: no such take"
	}
	return sample_stack(s, s.stacks[index]), s.skeleton, ""
}

// The names of the mesh nodes, as a model's import filter lists them.
mesh_names :: proc(data: []byte, allocator := context.allocator) -> (names: []string, error: string) {
	context.allocator = allocator
	s: Loaded
	if error = load(&s, data); error != "" {
		return
	}
	list := make([dynamic]string)
	for o in s.objects {
		if o.class == "Model" && o.sub == "Mesh" {
			append(&list, o.name)
		}
	}
	return list[:], ""
}

// A file's axes from its GlobalSettings: up, front and coordinate axis (0 X,
// 1 Y, 2 Z) with their signs; FBX's defaults (Y up, Z front, X coordinate,
// all positive) for what it does not state.
Axes :: struct {
	up, up_sign:       int,
	front, front_sign: int,
	coord, coord_sign: int,
}

read_axes :: proc(data: []byte) -> (axes: Axes, error: string) {
	root: Node
	if root, error = parse(data, context.temp_allocator); error != "" {
		return {1, 1, 2, 1, 0, 1}, error
	}
	return axes_of(root), ""
}

@(private)
axes_of :: proc(root: Node) -> (axes: Axes) {
	axes = {1, 1, 2, 1, 0, 1}
	settings, ok := child(root, "GlobalSettings")
	if !ok {
		return
	}
	properties, has := child(settings, "Properties70")
	if !has {
		return
	}
	for p in properties.children {
		switch prop_string(p, 0) {
		case "UpAxis":
			axes.up = int(prop_int(p, 4))
		case "UpAxisSign":
			axes.up_sign = int(prop_int(p, 4))
		case "FrontAxis":
			axes.front = int(prop_int(p, 4))
		case "FrontAxisSign":
			axes.front_sign = int(prop_int(p, 4))
		case "CoordAxis":
			axes.coord = int(prop_int(p, 4))
		case "CoordAxisSign":
			axes.coord_sign = int(prop_int(p, 4))
		}
	}
	return
}

// The front a file states, 0 for the usual one.
@(private)
front_of :: proc(axes: Axes) -> (front: [3]f32) {
	if axes.front == axes.up || axes.front < 0 || axes.front > 2 || (axes.up == 2 ? axes.front == 1 && axes.front_sign < 0 : axes.front == 2 && axes.front_sign >= 0) {
		return
	}
	front[axes.front] = axes.front_sign < 0 ? -1 : 1
	return
}

// A binary file's takes from its Takes and GlobalSettings records only, for
// listing clips without reading their keys. ok is false when the file has to
// be read whole (ASCII, or no Takes record).
read_takes :: proc(reader: Range_Reader, allocator := context.allocator) -> (clips: []model.Clip_Info, ok: bool) {
	context.allocator = allocator
	root: Node
	root, ok = read_top_level(reader, {"GlobalSettings", "Takes"}, context.temp_allocator)
	if !ok {
		return
	}
	time_mode: i64
	custom: f64 = -1
	if settings, has := child(root, "GlobalSettings"); has {
		if properties, has_properties := child(settings, "Properties70"); has_properties {
			for p in properties.children {
				switch prop_string(p, 0) {
				case "TimeMode":
					time_mode = prop_int(p, 4)
				case "CustomFrameRate":
					custom = prop_f64(p, 4)
				}
			}
		}
	}
	fps := time_mode_fps(time_mode, custom)
	takes, has_takes := child(root, "Takes")
	if !has_takes {
		return nil, false
	}
	list := make([dynamic]model.Clip_Info)
	for take in takes.children {
		if take.name != "Take" {
			continue
		}
		info := model.Clip_Info {
			name = strings.clone(split_name(prop_string(take, 0))),
			fps  = fps,
		}
		if local, has_local := child(take, "LocalTime"); has_local && len(local.props) >= 2 {
			info.frames = frame_count(prop_id(local, 0), prop_id(local, 1), fps)
			info.start = f32(f64(prop_id(local, 0)) / TICKS_PER_SECOND * f64(fps))
		}
		append(&list, info)
	}
	return list[:], len(list) > 0
}

@(private)
Object :: struct {
	node:  Node,
	id:    i64,
	name:  string,
	// The node's name (Model, Geometry, Material, ...) and its subclass (LimbNode, Mesh, ...).
	class: string,
	sub:   string,
}

@(private)
Connection :: struct {
	child:    int,
	parent:   int,
	property: string,
}

@(private)
Loaded :: struct {
	objects:      []Object,
	by_id:        map[i64]int,
	connections:  []Connection,
	// The connections by their parent and by their child, each list in the
	// file's order; first has where the list of object i begins, the parents'
	// one on, for those under no object of the file.
	by_parent:    []Connection,
	parent_first: []int,
	by_child:     []Connection,
	child_first:  []int,
	// Each model's parent model, or -1 under the scene root.
	parent_model: []int,
	template:     Node,
	fps:          f32,
	stacks:       []int,
	// World matrices of every model in the rest pose, filled on demand.
	world:        []matrix[4, 4]f32,
	world_done:   []bool,
	// The models that are bones, parents first, and the bone of each model (-1).
	bones:        []int,
	bone_of:      []int,
	skeleton:     model.Skeleton,
	// Rest worlds of the bones, which may come from the bind pose.
	bone_world:   []matrix[4, 4]f32,
	// Weapon files (read_weapon): animated models (a magazine mesh keyed
	// without a bone) and cameras are bones too, and a file without any
	// is a static prop rather than an error.
	weapon:       bool,
}

@(private)
load :: proc(s: ^Loaded, data: []byte, allow_static := false) -> (error: string) {
	root: Node
	if root, error = parse(data); error != "" {
		return
	}
	if error = load_objects(s, root); error != "" {
		return
	}
	return load_skeleton(s, root, allow_static)
}

// The objects, their connections, the model hierarchy and the model
// template: everything a reader needs before choosing what to take.
@(private)
load_objects :: proc(s: ^Loaded, root: Node) -> (error: string) {
	objects_node, has_objects := child(root, "Objects")
	if !has_objects {
		return "FBX: the file has no objects"
	}
	objects := make([dynamic]Object, 0, len(objects_node.children))
	s.by_id = make(map[i64]int, len(objects_node.children))
	for node in objects_node.children {
		if len(node.props) < 2 {
			continue
		}
		o := Object {
			node  = node,
			id    = prop_id(node, 0),
			class = node.name,
			sub   = prop_string(node, 2),
		}
		o.name = split_name(prop_string(node, 1))
		s.by_id[o.id] = len(objects)
		append(&objects, o)
	}
	s.objects = objects[:]

	if connections, ok := child(root, "Connections"); ok {
		list := make([dynamic]Connection, 0, len(connections.children))
		for c in connections.children {
			if c.name != "C" || len(c.props) < 3 {
				continue
			}
			from, has_from := s.by_id[prop_id(c, 1)]
			to, has_to := s.by_id[prop_id(c, 2)]
			if !has_from {
				continue
			}
			append(&list, Connection{child = from, parent = has_to ? to : -1, property = prop_string(c, 3)})
		}
		s.connections = list[:]
	}
	s.by_parent, s.parent_first = sorted_connections(s.connections, len(s.objects) + 1, proc(c: Connection) -> int {return c.parent + 1})
	s.by_child, s.child_first = sorted_connections(s.connections, len(s.objects), proc(c: Connection) -> int {return c.child})

	s.parent_model = make([]int, len(s.objects))
	slice.fill(s.parent_model, -1)
	for c in s.connections {
		if c.parent >= 0 && s.objects[c.child].class == "Model" && s.objects[c.parent].class == "Model" && c.property == "" {
			s.parent_model[c.child] = c.parent
		}
	}

	if definitions, ok := child(root, "Definitions"); ok {
		for d in definitions.children {
			if d.name == "ObjectType" && prop_string(d, 0) == "Model" {
				for t in d.children {
					if t.name == "PropertyTemplate" {
						s.template, _ = child(t, "Properties70")
					}
				}
			}
		}
	}
	s.world = make([]matrix[4, 4]f32, len(s.objects))
	s.world_done = make([]bool, len(s.objects))
	return ""
}

@(private = "file")
sorted_connections :: proc(connections: []Connection, count: int, key: proc(c: Connection) -> int) -> (sorted: []Connection, first: []int) {
	first = make([]int, count + 1)
	for c in connections {
		first[key(c) + 1] += 1
	}
	for i in 1 ..= count {
		first[i] += first[i - 1]
	}
	sorted = make([]Connection, len(connections))
	next := slice.clone(first, context.temp_allocator)
	for c in connections {
		at := key(c)
		sorted[next[at]] = c
		next[at] += 1
	}
	return
}

// What is connected under an object, or under none of the file's (-1).
@(private)
connected_under :: proc(s: ^Loaded, parent: int) -> []Connection {
	return s.by_parent[s.parent_first[parent + 1]:s.parent_first[parent + 2]]
}

// What an object is connected to.
@(private)
connected_over :: proc(s: ^Loaded, child: int) -> []Connection {
	return s.by_child[s.child_first[child]:s.child_first[child + 1]]
}

@(private)
load_skeleton :: proc(s: ^Loaded, root: Node, allow_static := false) -> (error: string) {
	up_axis := model.Up_Axis.Y
	// Centimetres per unit: UnitScaleFactor, what the file's numbers are in;
	// OriginalUnitScaleFactor when only the authoring tool's is written; FBX's
	// default, centimetres, when neither is (then not stated: files break it).
	unit_scale, original_scale: f64
	time_mode: i64 = 0
	custom_fps: f64 = -1
	if settings, ok := child(root, "GlobalSettings"); ok {
		if properties, has := child(settings, "Properties70"); has {
			for p in properties.children {
				switch prop_string(p, 0) {
				case "UpAxis":
					switch prop_int(p, 4) {
					case 0:
						up_axis = .X
					case 2:
						up_axis = .Z
					}
				case "UnitScaleFactor":
					unit_scale = prop_f64(p, 4)
				case "OriginalUnitScaleFactor":
					original_scale = prop_f64(p, 4)
				case "TimeMode":
					time_mode = prop_int(p, 4)
				case "CustomFrameRate":
					custom_fps = prop_f64(p, 4)
				}
			}
		}
	}
	s.fps = time_mode_fps(time_mode, custom_fps)

	stacks := make([dynamic]int)
	for o, i in s.objects {
		if o.class == "AnimationStack" {
			append(&stacks, i)
		}
	}
	s.stacks = stacks[:]

	select_bones(s)
	if len(s.bones) == 0 && !allow_static && !s.weapon {
		return "FBX: the file has no skeleton"
	}
	stated := unit_scale > 0 || original_scale > 0
	if unit_scale <= 0 {
		unit_scale = original_scale > 0 ? original_scale : 1
	}
	build_skeleton(s, up_axis, f32(unit_scale * 0.01), stated)
	s.skeleton.front = front_of(axes_of(root))
	return ""
}

// "Name\x00\x01Class" in binary files, "Class::Name" in ASCII ones.
@(private)
split_name :: proc(full: string) -> string {
	if i := strings.index(full, "\x00\x01"); i >= 0 {
		return full[:i]
	}
	if i := strings.index(full, "::"); i >= 0 {
		return full[i + 2:]
	}
	return full
}

@(private)
time_mode_fps :: proc(mode: i64, custom: f64) -> f32 {
	switch mode {
	case 1:
		return 120
	case 2:
		return 100
	case 3:
		return 60
	case 4:
		return 50
	case 5:
		return 48
	case 6, 7:
		return 30
	case 8, 9:
		return 30 / 1.001
	case 10:
		return 25
	case 11:
		return 24
	case 12:
		return 1000
	case 13:
		return 24 / 1.001
	case 14:
		return custom > 0 ? f32(custom) : 30
	case 15:
		return 96
	case 16:
		return 72
	case 17:
		return 60 / 1.001
	case 18:
		return 120 / 1.001
	}
	return 30
}

// A Properties70 entry of an object, or of the model template when the object
// does not set it.
@(private)
property :: proc(s: ^Loaded, o: Object, name: string) -> (p: Node, ok: bool) {
	if properties, has := child(o.node, "Properties70"); has {
		for c in properties.children {
			if prop_string(c, 0) == name {
				return c, true
			}
		}
	}
	if o.class == "Model" {
		for c in s.template.children {
			if prop_string(c, 0) == name {
				return c, true
			}
		}
	}
	return {}, false
}

@(private)
property_vector :: proc(s: ^Loaded, o: Object, name: string, fallback: [3]f32) -> [3]f32 {
	p, ok := property(s, o, name)
	if !ok || len(p.props) < 7 {
		return fallback
	}
	return {f32(prop_f64(p, 4)), f32(prop_f64(p, 5)), f32(prop_f64(p, 6))}
}

@(private)
property_number :: proc(s: ^Loaded, o: Object, name: string, fallback: f64) -> f64 {
	p, ok := property(s, o, name)
	return ok && len(p.props) >= 5 ? prop_f64(p, 4) : fallback
}

// The parts of a model's transform that animation does not change.
@(private)
Static_Transform :: struct {
	pre, post:                          quaternion128,
	rotation_offset, rotation_pivot:    [3]f32,
	scaling_offset, scaling_pivot:      [3]f32,
	order:                              int,
}

@(private)
static_transform :: proc(s: ^Loaded, o: Object) -> (x: Static_Transform) {
	// Pre and post rotations count only while RotationActive is set; exporters
	// that drop the property but keep PreRotation expect it applied.
	active := property_number(s, o, "RotationActive", 1) != 0
	x.pre, x.post = 1, 1
	if active {
		x.pre = euler(property_vector(s, o, "PreRotation", {}), 0)
		x.post = euler(property_vector(s, o, "PostRotation", {}), 0)
	}
	x.rotation_offset = property_vector(s, o, "RotationOffset", {})
	x.rotation_pivot = property_vector(s, o, "RotationPivot", {})
	x.scaling_offset = property_vector(s, o, "ScalingOffset", {})
	x.scaling_pivot = property_vector(s, o, "ScalingPivot", {})
	x.order = int(property_number(s, o, "RotationOrder", 0))
	return
}

// FBX's node transform, column vectors: T * Roff * Rp * Rpre * R * Rpost^-1 *
// Rp^-1 * Soff * Sp * S * Sp^-1.
@(private)
local_matrix :: proc(x: Static_Transform, translation, rotation_degrees, scaling: [3]f32) -> matrix[4, 4]f32 {
	r := linalg.normalize(x.pre * euler(rotation_degrees, x.order) * conj(x.post))
	m := translate(translation + x.rotation_offset + x.rotation_pivot)
	m *= linalg.matrix4_from_quaternion_f32(r)
	m *= translate(x.scaling_offset + x.scaling_pivot - x.rotation_pivot)
	m *= linalg.matrix4_scale_f32(scaling)
	m *= translate(-x.scaling_pivot)
	return m
}

@(private)
translate :: #force_inline proc(t: [3]f32) -> matrix[4, 4]f32 {
	return linalg.matrix4_translate_f32(t)
}

// Euler angles in degrees, applied in the order FBX's RotationOrder names (0 is
// XYZ: X first).
@(private)
euler :: proc(degrees: [3]f32, order: int) -> quaternion128 {
	qx := linalg.quaternion_angle_axis_f32(math.to_radians(degrees.x), {1, 0, 0})
	qy := linalg.quaternion_angle_axis_f32(math.to_radians(degrees.y), {0, 1, 0})
	qz := linalg.quaternion_angle_axis_f32(math.to_radians(degrees.z), {0, 0, 1})
	switch order {
	case 1:
		return qy * qz * qx
	case 2:
		return qx * qz * qy
	case 3:
		return qz * qx * qy
	case 4:
		return qy * qx * qz
	case 5:
		return qx * qy * qz
	}
	return qz * qy * qx
}

@(private)
rest_local :: proc(s: ^Loaded, index: int) -> matrix[4, 4]f32 {
	o := s.objects[index]
	return local_matrix(
		static_transform(s, o),
		property_vector(s, o, "Lcl Translation", {}),
		property_vector(s, o, "Lcl Rotation", {}),
		property_vector(s, o, "Lcl Scaling", {1, 1, 1}),
	)
}

@(private)
rest_world :: proc(s: ^Loaded, index: int) -> matrix[4, 4]f32 {
	if s.world_done[index] {
		return s.world[index]
	}
	m := rest_local(s, index)
	if parent := s.parent_model[index]; parent >= 0 {
		m = rest_world(s, parent) * m
	}
	s.world[index] = m
	s.world_done[index] = true
	return m
}

// The models that make the skeleton: every LimbNode and Root and their model
// ancestors. Files without limbs fall back to the models curves animate (a
// rig of nulls, or meshes moved whole), then to every null; lights and
// cameras are never bones.
@(private)
select_bones :: proc(s: ^Loaded) {
	kept := make([]bool, len(s.objects), context.temp_allocator)
	any_kept := false
	keep :: proc(s: ^Loaded, kept: []bool, index: int) -> bool {
		for m := index; m >= 0 && !kept[m]; m = s.parent_model[m] {
			kept[m] = true
		}
		return true
	}
	for o, i in s.objects {
		if o.class == "Model" && (o.sub == "LimbNode" || o.sub == "Root") {
			any_kept |= keep(s, kept, i)
		}
	}
	if s.weapon {
		// Weapons key part meshes directly, and their cameras are the
		// first-person view (FbxImporter.SelectSkeletonModels).
		for c in s.connections {
			if c.parent >= 0 && s.objects[c.child].class == "AnimationCurveNode" && s.objects[c.parent].class == "Model" {
				any_kept |= keep(s, kept, c.parent)
			}
		}
		if any_kept {
			for o, i in s.objects {
				if o.class == "Model" && o.sub == "Camera" {
					keep(s, kept, i)
				}
			}
		}
	}
	if !any_kept {
		// Models a curve node animates.
		for c in s.connections {
			if c.parent >= 0 && s.objects[c.child].class == "AnimationCurveNode" && s.objects[c.parent].class == "Model" && !is_scene_prop(s.objects[c.parent]) {
				any_kept |= keep(s, kept, c.parent)
			}
		}
	}
	if !any_kept {
		for o, i in s.objects {
			if o.class == "Model" && o.sub != "Mesh" && !is_scene_prop(o) {
				kept[i] = true
			}
		}
	}
	// Parents before children: depth-first from the roots in file order.
	children := make([][dynamic]int, len(s.objects), context.temp_allocator)
	for p, i in s.parent_model {
		if p >= 0 {
			append(&children[p], i)
		}
	}
	bones := make([dynamic]int)
	visit :: proc(s: ^Loaded, kept: []bool, children: [][dynamic]int, bones: ^[dynamic]int, index: int) {
		if kept[index] {
			append(bones, index)
		}
		for c in children[index] {
			visit(s, kept, children, bones, c)
		}
	}
	for o, i in s.objects {
		if o.class == "Model" && s.parent_model[i] < 0 {
			visit(s, kept, children, &bones, i)
		}
	}
	s.bones = bones[:]
	s.bone_of = make([]int, len(s.objects))
	slice.fill(s.bone_of, -1)
	for m, b in s.bones {
		s.bone_of[m] = b
	}
}

// A light or camera: placed in the scene, never part of a rig.
@(private)
is_scene_prop :: proc(o: Object) -> bool {
	return o.sub == "Light" || o.sub == "Camera" || o.sub == "CameraSwitcher"
}

// The bone a model hangs from: itself or its nearest ancestor that is a bone.
@(private)
nearest_bone :: proc(s: ^Loaded, index: int) -> int {
	for m := index; m >= 0; m = s.parent_model[m] {
		if s.bone_of[m] >= 0 {
			return s.bone_of[m]
		}
	}
	return -1
}

@(private)
bone_rest_worlds :: proc(s: ^Loaded) {
	n := len(s.bones)
	s.bone_world = make([]matrix[4, 4]f32, n)
	for m, b in s.bones {
		s.bone_world[b] = rest_world(s, m)
	}
	// Some exporters leave every node at the origin and keep the rest only in the
	// bind pose; others save the armature posed. Either way the skinned bones
	// rest as their meshes were bound.
	if n >= 3 && rest_is_degenerate(s.bone_world) {
		bind_pose(s)
	} else {
		cluster_rest(s)
	}
}

@(private)
build_skeleton :: proc(s: ^Loaded, up_axis: model.Up_Axis, unit_meters: f32, unit_stated: bool) {
	bone_rest_worlds(s)
	limb :: proc(o: Object) -> bool {
		return o.sub == "LimbNode" || o.sub == "Root"
	}
	limbs := false
	for m in s.bones {
		limbs ||= limb(s.objects[m])
	}
	bones := make([]model.Bone, len(s.bones))
	for m, b in s.bones {
		parent := s.parent_model[m] >= 0 ? nearest_bone(s, s.parent_model[m]) : -1
		local := s.bone_world[b]
		if parent >= 0 {
			local = linalg.inverse(s.bone_world[parent]) * local
		}
		bones[b] = {
			name   = s.objects[m].name,
			parent = parent,
			rest   = model.transform_from_matrix(local),
			holder = limbs && !s.weapon && !limb(s.objects[m]) && (parent < 0 || bones[parent].holder),
		}
	}
	s.skeleton = {
		bones       = bones,
		up_axis     = up_axis,
		unit_meters = unit_meters,
		unit_stated = unit_stated,
	}
}

@(private)
rest_is_degenerate :: proc(worlds: []matrix[4, 4]f32) -> bool {
	first := worlds[0][3].xyz
	for w in worlds[1:] {
		if linalg.length(w[3].xyz - first) > 1e-4 {
			return false
		}
	}
	return true
}

// Rest worlds from the BindPose, or else from the skin clusters' links.
@(private)
bind_pose :: proc(s: ^Loaded) {
	for o in s.objects {
		if o.class != "Pose" {
			continue
		}
		for p in o.node.children {
			if p.name != "PoseNode" {
				continue
			}
			node_child, has_node := child(p, "Node")
			matrix_child, has_matrix := child(p, "Matrix")
			if !has_node || !has_matrix {
				continue
			}
			index, found := s.by_id[prop_id(node_child, 0)]
			if found && s.bone_of[index] >= 0 {
				s.bone_world[s.bone_of[index]] = read_matrix(node_array(matrix_child))
			}
		}
	}
	for c in s.connections {
		if c.parent >= 0 && s.objects[c.child].class == "Model" && s.objects[c.parent].sub == "Cluster" {
			if b := s.bone_of[c.child]; b >= 0 {
				if link, ok := child(s.objects[c.parent].node, "TransformLink"); ok {
					s.bone_world[b] = read_matrix(node_array(link))
				}
			}
		}
	}
}

// Bones that skin a mesh take the pose it was bound in as their rest, so the
// mesh stands at rest as it was modelled rather than bent by a pose the file
// was saved in. A cluster's Transform is TransformLink^-1 * the mesh's world
// at bind time, so bone b's bound world is M * Transform_b^-1 for the mesh's
// world M; M is placed so the topmost skinning bone keeps its own rest. A
// bone bound to a mesh that stood elsewhere at bind time (the female Human
// reference's parts do) is carried by the difference of the two meshes'
// worlds (TransformLink * Transform), which keeps it on its TransformLink.
// Bones without clusters keep their local rest under their parents.
@(private)
cluster_rest :: proc(s: ^Loaded) {
	n := len(s.bones)
	offset := make([]matrix[4, 4]f32, n, context.temp_allocator)
	bound := make([]matrix[4, 4]f32, n, context.temp_allocator)
	clustered := make([]bool, n, context.temp_allocator)
	has_bound := make([]bool, n, context.temp_allocator)
	any_cluster := false
	for c in s.connections {
		if c.parent < 0 || s.objects[c.child].class != "Model" || s.objects[c.parent].sub != "Cluster" {
			continue
		}
		b := s.bone_of[c.child]
		if b < 0 || clustered[b] {
			continue
		}
		node := s.objects[c.parent].node
		t, ok := child(node, "Transform")
		if !ok {
			continue
		}
		m := read_matrix(node_array(t))
		if abs(linalg.determinant(m)) > 1e-12 {
			offset[b], clustered[b], any_cluster = m, true, true
			if link, has_link := child(node, "TransformLink"); has_link {
				bound[b], has_bound[b] = read_matrix(node_array(link)) * m, true
			}
		}
	}
	if !any_cluster {
		return
	}
	// Bones come parents first.
	parents := make([]int, n, context.temp_allocator)
	depth := make([]int, n, context.temp_allocator)
	top := -1
	for m, b in s.bones {
		parents[b] = s.parent_model[m] >= 0 ? nearest_bone(s, s.parent_model[m]) : -1
		depth[b] = parents[b] >= 0 ? depth[parents[b]] + 1 : 0
		if clustered[b] && (top < 0 || depth[b] < depth[top]) {
			top = b
		}
	}
	mesh_world := s.bone_world[top] * offset[top]
	original := make([]matrix[4, 4]f32, n, context.temp_allocator)
	copy(original, s.bone_world)
	for parent, b in parents {
		switch {
		case clustered[b]:
			world := mesh_world
			if has_bound[b] && has_bound[top] && !same_matrix(bound[b], bound[top]) {
				world = mesh_world * (linalg.inverse(bound[top]) * bound[b])
			}
			s.bone_world[b] = world * linalg.inverse(offset[b])
		case parent >= 0:
			s.bone_world[b] = s.bone_world[parent] * (linalg.inverse(original[parent]) * original[b])
		}
	}
}

@(private)
same_matrix :: proc(a, b: matrix[4, 4]f32) -> bool {
	for column in 0 ..< 4 {
		for row in 0 ..< 4 {
			if abs(a[row, column] - b[row, column]) > 1e-4 * (1 + abs(a[row, column])) {
				return false
			}
		}
	}
	return true
}

// FBX writes matrices column by column.
@(private)
read_matrix :: proc(p: Prop) -> (m: matrix[4, 4]f32) {
	if p.count < 16 {
		return 1
	}
	for column in 0 ..< 4 {
		for row in 0 ..< 4 {
			m[row, column] = f32(element(p, column * 4 + row))
		}
	}
	return
}

// ---- takes --------------------------------------------------------------------

@(private)
stack_range :: proc(s: ^Loaded, stack: int) -> (start, stop: i64) {
	o := s.objects[stack]
	declared_start, declared_stop: i64
	if p, ok := property(s, o, "LocalStart"); ok {
		declared_start = prop_id(p, 4)
	}
	if p, ok := property(s, o, "LocalStop"); ok {
		declared_stop = prop_id(p, 4)
	}
	first, last := max(i64), min(i64)
	for curve in stack_curves(s, stack) {
		times, has := child(s.objects[curve].node, "KeyTime")
		if !has {
			continue
		}
		t := node_array(times)
		if t.count > 0 {
			first = min(first, element_int(t, 0))
			last = max(last, element_int(t, t.count - 1))
		}
	}
	if declared_stop > declared_start {
		// A declared range shorter than the keys (Unity's mocap takes say
		// 0.8 s over minutes of keys) runs on to the last key, as Unity and
		// Blender read it.
		return declared_start, last > declared_stop ? last : declared_stop
	}
	// No range: the keys' own.
	if last < first {
		return 0, 0
	}
	return first, last
}

// The curves of a take's first layer.
@(private)
stack_curves :: proc(s: ^Loaded, stack: int) -> []int {
	curves := make([dynamic]int, context.temp_allocator)
	layer := first_child_of(s, stack, "AnimationLayer")
	for c in connected_under(s, layer) {
		if s.objects[c.child].class == "AnimationCurveNode" {
			for d in connected_under(s, c.child) {
				if s.objects[d.child].class == "AnimationCurve" {
					append(&curves, d.child)
				}
			}
		}
	}
	return curves[:]
}

@(private)
first_child_of :: proc(s: ^Loaded, parent: int, class: string) -> int {
	for c in connected_under(s, parent) {
		if s.objects[c.child].class == class {
			return c.child
		}
	}
	return -1
}

@(private)
clip_infos :: proc(s: ^Loaded) -> []model.Clip_Info {
	clips := make([]model.Clip_Info, len(s.stacks))
	for stack, i in s.stacks {
		start, stop := stack_range(s, stack)
		clips[i] = {
			name   = s.objects[stack].name,
			frames = frame_count(start, stop, s.fps),
			fps    = s.fps,
			start  = f32(f64(start) / TICKS_PER_SECOND * f64(s.fps)),
		}
	}
	return clips
}

@(private)
frame_count :: proc(start, stop: i64, fps: f32) -> int {
	return int(math.round(f64(stop - start) / TICKS_PER_SECOND * f64(fps))) + 1
}

@(private)
Channel :: enum {
	Translation,
	Rotation,
	Scaling,
}

// One animated value of a bone: a curve, or the curve node's constant.
@(private)
Track :: struct {
	times:    Prop,
	values:   Prop,
	constant: f32,
	animated: bool,
}

@(private)
sample_stack :: proc(s: ^Loaded, stack: int) -> model.Clip {
	start, stop := stack_range(s, stack)
	frames := frame_count(start, stop, s.fps)
	n := len(s.bones)
	clip := model.Clip {
		name         = s.objects[stack].name,
		fps          = s.fps,
		frames       = frames,
		bone_count   = n,
		translations = make([][3]f32, frames * n),
		rotations    = make([]quaternion128, frames * n),
		scales       = make([][3]f32, frames * n),
	}

	// Each bone's nine tracks; a channel stays at rest when nothing drives it.
	tracks := make([][Channel][3]Track, n, context.temp_allocator)
	driven := make([][Channel]bool, n, context.temp_allocator)
	layer := first_child_of(s, stack, "AnimationLayer")
	for c in connected_under(s, layer) {
		if s.objects[c.child].class != "AnimationCurveNode" {
			continue
		}
		curve_node := c.child
		for d in connected_over(s, curve_node) {
			if d.parent < 0 || s.objects[d.parent].class != "Model" {
				continue
			}
			bone := s.bone_of[d.parent]
			if bone < 0 {
				continue
			}
			channel: Channel
			switch d.property {
			case "Lcl Translation":
				channel = .Translation
			case "Lcl Rotation":
				channel = .Rotation
			case "Lcl Scaling":
				channel = .Scaling
			case:
				continue
			}
			driven[bone][channel] = true
			node := s.objects[curve_node]
			keys := [3]string{"d|X", "d|Y", "d|Z"}
			for key, axis in keys {
				tracks[bone][channel][axis].constant = f32(property_number(s, node, key, 0))
			}
			for e in connected_under(s, curve_node) {
				if s.objects[e.child].class != "AnimationCurve" {
					continue
				}
				axis := -1
				switch e.property {
				case "d|X":
					axis = 0
				case "d|Y":
					axis = 1
				case "d|Z":
					axis = 2
				}
				if axis < 0 {
					continue
				}
				curve := s.objects[e.child].node
				times, has_times := child(curve, "KeyTime")
				values, has_values := child(curve, "KeyValueFloat")
				if has_times && has_values && node_array(times).count > 0 {
					tracks[bone][channel][axis] = {
						times    = node_array(times),
						values   = node_array(values),
						animated = true,
					}
				}
			}
		}
	}

	statics := make([]Static_Transform, n, context.temp_allocator)
	rest := make([][Channel][3]f32, n, context.temp_allocator)
	for m, b in s.bones {
		o := s.objects[m]
		statics[b] = static_transform(s, o)
		rest[b] = {
			.Translation = property_vector(s, o, "Lcl Translation", {}),
			.Rotation    = property_vector(s, o, "Lcl Rotation", {}),
			.Scaling     = property_vector(s, o, "Lcl Scaling", {1, 1, 1}),
		}
	}
	// Bones under models that are not bones: the rest offset from the bone above
	// (or the scene) to the model they hang from.
	between := make([]matrix[4, 4]f32, n, context.temp_allocator)
	for m, b in s.bones {
		between[b] = 1
		parent := s.parent_model[m]
		if parent >= 0 && s.bone_of[parent] < 0 {
			between[b] = rest_world(s, parent)
			if above := nearest_bone(s, parent); above >= 0 {
				between[b] = linalg.inverse(rest_world(s, s.bones[above])) * between[b]
			}
		}
	}

	for f in 0 ..< frames {
		time := start + i64(math.round(f64(f) / f64(s.fps) * TICKS_PER_SECOND))
		for b in 0 ..< n {
			values := rest[b]
			for channel in Channel {
				if !driven[b][channel] {
					continue
				}
				for axis in 0 ..< 3 {
					t := tracks[b][channel][axis]
					values[channel][axis] = t.animated ? evaluate(t, time) : t.constant
				}
			}
			local := between[b] * local_matrix(statics[b], values[.Translation], values[.Rotation], values[.Scaling])
			pose := model.transform_from_matrix(local)
			clip.translations[f * n + b] = pose.translation
			clip.rotations[f * n + b] = pose.rotation
			clip.scales[f * n + b] = pose.scale
		}
	}
	clip.morphs = sample_morphs(s, layer, start, frames)
	return clip
}

// The blend shape channels a take's layer moves, by the scene's meshes and
// their morphs (read_meshes).
@(private)
sample_morphs :: proc(s: ^Loaded, layer: int, start: i64, frames: int) -> []model.Morph_Track {
	curve_of := make(map[int]int, 16, context.temp_allocator)
	for c in connected_under(s, layer) {
		if s.objects[c.child].class != "AnimationCurveNode" {
			continue
		}
		for d in connected_over(s, c.child) {
			if d.parent < 0 || s.objects[d.parent].sub != "BlendShapeChannel" {
				continue
			}
			for e in connected_under(s, c.child) {
				if s.objects[e.child].class == "AnimationCurve" {
					curve_of[d.parent] = e.child
				}
			}
		}
	}
	if len(curve_of) == 0 {
		return nil
	}
	tracks := make([dynamic]model.Morph_Track)
	mesh := -1
	for o, i in s.objects {
		if o.class != "Model" || o.sub != "Mesh" {
			continue
		}
		geometry := first_child_of(s, i, "Geometry")
		if geometry < 0 {
			continue
		}
		vertices, has_vertices := child(s.objects[geometry].node, "Vertices")
		polygons, has_polygons := child(s.objects[geometry].node, "PolygonVertexIndex")
		if !has_vertices || !has_polygons || node_array(vertices).count < 3 || node_array(polygons).count < 3 {
			continue
		}
		mesh += 1
		shapes, _ := read_blend_shapes(s, geometry, node_array(vertices).count / 3)
		for shape, morph in shapes {
			curve, found := curve_of[shape.channel]
			if !found {
				continue
			}
			times, has_times := child(s.objects[curve].node, "KeyTime")
			values, has_values := child(s.objects[curve].node, "KeyValueFloat")
			if !has_times || !has_values || node_array(times).count == 0 {
				continue
			}
			track := Track{times = node_array(times), values = node_array(values), animated = true}
			weights := make([]f32, frames)
			for &w, f in weights {
				w = evaluate(track, start + i64(math.round(f64(f) / f64(s.fps) * TICKS_PER_SECOND))) / 100
			}
			append(&tracks, model.Morph_Track{mesh, morph, weights})
		}
	}
	return tracks[:]
}

// A curve's value at a time, straight between keys.
@(private)
evaluate :: proc(t: Track, time: i64) -> f32 {
	n := t.times.count
	if time <= element_int(t.times, 0) {
		return f32(element(t.values, 0))
	}
	if time >= element_int(t.times, n - 1) {
		return f32(element(t.values, n - 1))
	}
	lo, hi := 0, n - 1
	for hi - lo > 1 {
		mid := (lo + hi) / 2
		if element_int(t.times, mid) <= time {
			lo = mid
		} else {
			hi = mid
		}
	}
	a, b := element_int(t.times, lo), element_int(t.times, hi)
	k := b > a ? f64(time - a) / f64(b - a) : 0
	va, vb := element(t.values, lo), element(t.values, hi)
	return f32(va + (vb - va) * k)
}

// ---- meshes -------------------------------------------------------------------

@(private)
Mapping :: enum {
	Polygon_Vertex,
	Control_Point,
	Polygon,
	All_Same,
}

@(private)
Layer :: struct {
	values:  Prop,
	index:   Prop,
	mapping: Mapping,
	indexed: bool,
	present: bool,
}

@(private)
read_layer :: proc(geometry: Node, layer_name, values_name, index_name: string) -> (l: Layer) {
	node, ok := child(geometry, layer_name)
	if !ok {
		return
	}
	values, has_values := child(node, values_name)
	if !has_values {
		return
	}
	l.values = node_array(values)
	l.present = l.values.count > 0
	if mapping, has := child(node, "MappingInformationType"); has {
		switch prop_string(mapping, 0) {
		case "ByVertice", "ByVertex", "ByControlPoint":
			l.mapping = .Control_Point
		case "ByPolygon":
			l.mapping = .Polygon
		case "AllSame":
			l.mapping = .All_Same
		}
	}
	if reference, has := child(node, "ReferenceInformationType"); has {
		kind := prop_string(reference, 0)
		l.indexed = kind == "IndexToDirect" || kind == "Index"
	}
	if l.indexed {
		if index, has := child(node, index_name); has {
			l.index = node_array(index)
		} else {
			l.indexed = false
		}
	}
	return
}

// Which element of a layer a polygon corner takes.
@(private)
layer_element :: #force_inline proc(l: Layer, corner, point, polygon: int) -> int {
	i: int
	switch l.mapping {
	case .Polygon_Vertex:
		i = corner
	case .Control_Point:
		i = point
	case .Polygon:
		i = polygon
	case .All_Same:
		i = 0
	}
	if l.indexed {
		i = i < l.index.count ? int(element_int(l.index, i)) : 0
	}
	return i
}

@(private)
Corner :: struct {
	point:  i32,
	normal: [3]f32,
	uv:     [2]f32,
}

@(private)
Influence :: model.Source_Influence

@(private)
read_meshes :: proc(s: ^Loaded, scene: ^model.Scene) {
	meshes := make([dynamic]model.Mesh)
	materials := make([dynamic]model.Material)
	textures := make([dynamic]model.Texture_Source)
	material_of := make(map[int]int, 16, context.temp_allocator)
	for o, i in s.objects {
		if o.class != "Model" || o.sub != "Mesh" {
			continue
		}
		geometry := -1
		model_materials := make([dynamic]int, context.temp_allocator)
		for c in s.connections {
			if c.parent != i {
				continue
			}
			switch s.objects[c.child].class {
			case "Geometry":
				geometry = c.child
			case "Material":
				index, seen := material_of[c.child]
				if !seen {
					index = len(materials)
					material_of[c.child] = index
					append(&materials, read_material(s, c.child, &textures))
				}
				append(&model_materials, index)
			}
		}
		if geometry < 0 {
			continue
		}
		if mesh, ok := read_mesh(s, i, geometry, model_materials[:]); ok {
			append(&meshes, mesh)
		}
	}
	scene.meshes = meshes[:]
	scene.materials = materials[:]
	scene.textures = textures[:]
}

@(private)
read_mesh :: proc(s: ^Loaded, mesh_model, geometry: int, model_materials: []int) -> (mesh: model.Mesh, ok: bool) {
	g := s.objects[geometry].node
	vertices_node := child(g, "Vertices") or_return
	polygons_node := child(g, "PolygonVertexIndex") or_return
	vertices := node_array(vertices_node)
	polygons := node_array(polygons_node)
	point_count := vertices.count / 3
	if point_count == 0 || polygons.count < 3 {
		return {}, false
	}
	normals := read_layer(g, "LayerElementNormal", "Normals", "NormalsIndex")
	uvs := read_layer(g, "LayerElementUV", "UV", "UVIndex")
	material_layer := read_layer(g, "LayerElementMaterial", "Materials", "")

	// Where each control point goes in the rest pose, and which bones move it.
	to_rest: []matrix[4, 4]f32
	slot_bone: []u16
	influences := make([]Influence, point_count, context.temp_allocator)
	skinned := read_skin(s, geometry, influences, &to_rest, &slot_bone)
	geometry_offset := geometric(s, s.objects[mesh_model])
	mesh_world := rest_world(s, mesh_model) * geometry_offset
	// A cluster binds the mesh as its node placed it, before the node's
	// geometric transform moves the control points (the FBX SDK's skinning:
	// Transform * Geometry); Maya's Citizen FPS arms hold a 40 cm one.
	for &m in to_rest {
		m = m * geometry_offset
	}
	rigid_bone := nearest_bone(s, mesh_model)

	corner_of := make(map[Corner]u32, polygons.count, context.temp_allocator)
	positions := make([dynamic][3]f32, 0, point_count)
	// Each vertex carried by its strongest cluster alone; kept only when that
	// differs from the blend somewhere.
	bind_positions := make([dynamic][3]f32, 0, skinned ? point_count : 0)
	bind_differs := false
	normal_list := make([dynamic][3]f32, 0, normals.present ? point_count : 0)
	uv_list := make([dynamic][2]f32, 0, uvs.present ? point_count : 0)
	joints := make([dynamic][4]u16, 0, point_count)
	weights := make([dynamic][4]f32, 0, point_count)
	triangles := make([dynamic][4]u32, 0, polygons.count, context.temp_allocator) // three corners and the material
	// A sparse shape moves every seam copy of its control point. Link the
	// copies as we make them, with one-based vertex indices (zero ends a list).
	shapes, shape_normals := read_blend_shapes(s, geometry, point_count)
	first_vertex, next_vertex: []int
	normal_lengths: []f32
	if len(shapes) > 0 {
		first_vertex = make([]int, point_count, context.temp_allocator)
		next_vertex = make([]int, polygons.count, context.temp_allocator)
		if shape_normals && normals.present {
			normal_lengths = make([]f32, polygons.count, context.temp_allocator)
		}
	}

	polygon_start := 0
	polygon := 0
	fan := make([dynamic]u32, context.temp_allocator)
	for corner in 0 ..< polygons.count {
		raw := element_int(polygons, corner)
		last := raw < 0
		point := int(last ? ~raw : raw)
		if point >= point_count {
			return {}, false
		}
		key := Corner {
			point = i32(point),
		}
		if normals.present {
			e := layer_element(normals, corner, point, polygon)
			if (e + 1) * 3 <= normals.values.count {
				key.normal = {f32(element(normals.values, e * 3)), f32(element(normals.values, e * 3 + 1)), f32(element(normals.values, e * 3 + 2))}
			}
		}
		if uvs.present {
			e := layer_element(uvs, corner, point, polygon)
			if (e + 1) * 2 <= uvs.values.count {
				key.uv = {f32(element(uvs.values, e * 2)), 1 - f32(element(uvs.values, e * 2 + 1))}
			}
		}
		index, seen := corner_of[key]
		if !seen {
			index = u32(len(positions))
			corner_of[key] = index
			p := [3]f32{f32(element(vertices, point * 3)), f32(element(vertices, point * 3 + 1)), f32(element(vertices, point * 3 + 2))}
			influence := influences[point]
			world, normal_world: [3]f32
			rigid: [3]f32
			if skinned && influence.weights[0] > 0 {
				for k in 0 ..< 4 {
					w := influence.weights[k]
					if w <= 0 {
						break
					}
					m := to_rest[influence.joints[k]]
					world += w * (m * [4]f32{p.x, p.y, p.z, 1}).xyz
					normal_world += w * (m * [4]f32{key.normal.x, key.normal.y, key.normal.z, 0}).xyz
				}
				rigid = (to_rest[influence.joints[0]] * [4]f32{p.x, p.y, p.z, 1}).xyz
				bind_differs ||= linalg.length2(rigid - world) > 1e-10 * max(linalg.length2(world), 1)
				for k in 0 ..< 4 {
					influence.joints[k] = influence.weights[k] > 0 ? slot_bone[influence.joints[k]] : 0
				}
			} else {
				world = (mesh_world * [4]f32{p.x, p.y, p.z, 1}).xyz
				normal_world = (mesh_world * [4]f32{key.normal.x, key.normal.y, key.normal.z, 0}).xyz
				influence = {}
				if rigid_bone >= 0 {
					influence = {joints = {u16(rigid_bone), 0, 0, 0}, weights = {1, 0, 0, 0}}
				}
				rigid = world
			}
			append(&positions, world)
			if len(shapes) > 0 {
				next_vertex[index] = first_vertex[point]
				first_vertex[point] = int(index) + 1
				if normal_lengths != nil {
					normal_lengths[index] = linalg.length(normal_world)
				}
			}
			if skinned {
				append(&bind_positions, rigid)
			}
			if normals.present {
				append(&normal_list, linalg.normalize0(normal_world))
			}
			if uvs.present {
				append(&uv_list, key.uv)
			}
			append(&joints, influence.joints)
			append(&weights, influence.weights)
		}
		append(&fan, index)
		if last {
			material := 0
			if material_layer.present {
				material = int(element_int(material_layer.values, layer_element(material_layer, corner, point, polygon)))
			}
			for k in 1 ..< len(fan) - 1 {
				append(&triangles, [4]u32{fan[0], fan[k], fan[k + 1], u32(material)})
			}
			clear(&fan)
			polygon_start = corner + 1
			polygon += 1
		}
	}
	_ = polygon_start

	// Triangles grouped by material, one part per material used.
	slice.sort_by(triangles[:], proc(a, b: [4]u32) -> bool {return a[3] < b[3]})
	indices := make([]u32, len(triangles) * 3)
	parts := make([dynamic]model.Mesh_Part)
	for t, k in triangles {
		indices[k * 3], indices[k * 3 + 1], indices[k * 3 + 2] = t[0], t[1], t[2]
		slot := int(t[3])
		material := slot < len(model_materials) ? model_materials[slot] : -1
		if len(parts) == 0 || parts[len(parts) - 1].material != material {
			append(&parts, model.Mesh_Part{first = k * 3, material = material})
		}
		parts[len(parts) - 1].count += 3
	}
	has_joints := skinned || rigid_bone >= 0
	// Blend shapes: each channel's deltas per control point, carried to the
	// rest as its point is (the blend of its clusters, or the mesh's world).
	morphs := make([]model.Morph, len(shapes))
	for shape, i in shapes {
		morph := &morphs[i]
		morph.name = shape.name
		morph.deltas = make([][3]f32, len(positions))
		if shape.normals.count > 0 {
			morph.normal_deltas = make([][3]f32, len(positions))
		}
		for row in 0 ..< shape.count {
			point, d, dn := shape_offset(shape, row)
			if point < 0 || point >= point_count || first_vertex[point] == 0 {
				continue
			}
			influence := influences[point]
			out, turn: [3]f32
			if skinned && influence.weights[0] > 0 {
				for k in 0 ..< 4 {
					w := influence.weights[k]
					if w <= 0 {
						break
					}
					m := to_rest[influence.joints[k]]
					out += w * (m * d).xyz
					if dn != {} {
						turn += w * (m * dn).xyz
					}
				}
			} else {
				out = (mesh_world * d).xyz
				if dn != {} {
					turn = (mesh_world * dn).xyz
				}
			}
			for v := first_vertex[point] - 1; v >= 0; v = next_vertex[v] - 1 {
				morph.deltas[v] = out
				if dn != {} {
					// Apply the same normalization as the neutral normal.
					length := normal_lengths != nil ? normal_lengths[v] : 0
					morph.normal_deltas[v] = length > 0 ? turn / length : turn
				}
			}
		}
	}
	return {
			name = s.objects[mesh_model].name,
			positions = positions[:],
			normals = normal_list[:],
			uvs = uv_list[:],
			joints = has_joints ? joints[:] : nil,
			weights = has_joints ? weights[:] : nil,
			bind_positions = bind_differs ? bind_positions[:] : nil,
			indices = indices,
			parts = parts[:],
			morphs = morphs,
		},
		true
}

@(private)
Blend_Shape :: struct {
	name:                       string,
	count:                      int,
	indexes, offsets, normals: Prop,
	// Its BlendShapeChannel among the objects.
	channel:                    int,
}

// Shape vertices and normals are offsets, not absolute points. Keep w = 0
// so neither a node's translation nor a cluster's bind origin affects them.
@(private)
shape_offset :: proc(shape: Blend_Shape, row: int) -> (point: int, d, dn: [4]f32) {
	point = shape.indexes.count > 0 ? int(element_int(shape.indexes, row)) : row
	for axis in 0 ..< 3 {
		d[axis] = f32(element(shape.offsets, row * 3 + axis))
		if shape.normals.count > 0 {
			dn[axis] = f32(element(shape.normals, row * 3 + axis))
		}
	}
	return
}

// A geometry's blend shapes: the channels of its BlendShape deformers, each
// with its full-weight target (the last; in-betweens before it are left),
// kept sparse until each reader maps them to its own vertices.
@(private)
read_blend_shapes :: proc(s: ^Loaded, geometry: int, point_count: int) -> (result: []Blend_Shape, has_normals: bool) {
	shapes := make([dynamic]Blend_Shape, context.temp_allocator)
	for c in s.connections {
		if c.parent != geometry || s.objects[c.child].class != "Deformer" || s.objects[c.child].sub != "BlendShape" {
			continue
		}
		for channel in s.connections {
			if channel.parent != c.child || s.objects[channel.child].sub != "BlendShapeChannel" {
				continue
			}
			target := -1
			for t in s.connections {
				if t.parent == channel.child && s.objects[t.child].class == "Geometry" {
					target = t.child
				}
			}
			if target < 0 {
				continue
			}
			node := s.objects[target].node
			indexes_node, has_indexes := child(node, "Indexes")
			vertices_node, has_vertices := child(node, "Vertices")
			if !has_vertices {
				continue
			}
			indexes, offsets := node_array(indexes_node), node_array(vertices_node)
			count := has_indexes ? indexes.count : point_count
			if offsets.count != count * 3 {
				continue
			}
			normals: Prop
			if n, ok := child(node, "Normals"); ok && node_array(n).count == offsets.count {
				normals = node_array(n)
				has_normals ||= normals.count > 0
			}
			name := s.objects[channel.child].name
			// Only strip Maya's deformer prefix (blendShape1.browDown_L).
			// Dots inside an authored name, e.g. smile.L, are significant.
			prefix := s.objects[c.child].name
			if name == "" {
				name = s.objects[target].name
			} else if name != s.objects[target].name && len(prefix) > 0 && len(name) > len(prefix) + 1 && strings.has_prefix(name, prefix) && name[len(prefix)] == '.' {
				name = name[len(prefix) + 1:]
			}
			append(&shapes, Blend_Shape{name = strings.clone(name), count = count, indexes = indexes, offsets = offsets, normals = normals, channel = channel.child})
		}
	}
	return shapes[:], has_normals
}

// The mesh-only offset a node applies to its geometry.
@(private)
geometric :: proc(s: ^Loaded, o: Object) -> matrix[4, 4]f32 {
	t := property_vector(s, o, "GeometricTranslation", {})
	r := property_vector(s, o, "GeometricRotation", {})
	sc := property_vector(s, o, "GeometricScaling", {1, 1, 1})
	return translate(t) * linalg.matrix4_from_quaternion_f32(euler(r, 0)) * linalg.matrix4_scale_f32(sc)
}

// Fills each control point's four strongest clusters, strongest first, with
// weights summing to one; to_rest gets each cluster's matrix that carries a
// point from the bind pose to the skeleton's rest, slot_bone its bone. A
// cluster's Transform is the mesh-to-bone offset at bind time (exporters write
// TransformLink^-1 * mesh world there), so rest = bone rest world * Transform.
@(private)
read_skin :: proc(s: ^Loaded, geometry: int, influences: []Influence, to_rest: ^[]matrix[4, 4]f32, slot_bone: ^[]u16) -> bool {
	skin := -1
	for c in s.connections {
		if c.parent == geometry && s.objects[c.child].sub == "Skin" {
			skin = c.child
		}
	}
	if skin < 0 {
		return false
	}
	matrices := make([dynamic]matrix[4, 4]f32, context.temp_allocator)
	bones := make([dynamic]u16, context.temp_allocator)
	for c in s.connections {
		if c.parent != skin || s.objects[c.child].sub != "Cluster" {
			continue
		}
		cluster := c.child
		bone := -1
		for d in s.connections {
			if d.parent == cluster && s.objects[d.child].class == "Model" {
				bone = s.bone_of[d.child]
			}
		}
		node := s.objects[cluster].node
		indexes, has_indexes := child(node, "Indexes")
		weights, has_weights := child(node, "Weights")
		if bone < 0 || !has_indexes || !has_weights {
			continue
		}
		offset: matrix[4, 4]f32
		if t, ok := child(node, "Transform"); ok {
			offset = read_matrix(node_array(t))
		} else if l, has_link := child(node, "TransformLink"); has_link {
			offset = linalg.inverse(read_matrix(node_array(l)))
		} else {
			offset = linalg.inverse(s.bone_world[bone])
		}
		slot := u16(len(matrices))
		append(&matrices, s.bone_world[bone] * offset)
		append(&bones, u16(bone))
		index_array, weight_array := node_array(indexes), node_array(weights)
		for k in 0 ..< min(index_array.count, weight_array.count) {
			point := int(element_int(index_array, k))
			w := f32(element(weight_array, k))
			if point < 0 || point >= len(influences) || w <= 0 {
				continue
			}
			model.add_influence(&influences[point], slot, w)
		}
	}
	if len(matrices) == 0 {
		return false
	}
	to_rest^ = matrices[:]
	slot_bone^ = bones[:]
	for &influence in influences {
		total := influence.weights[0] + influence.weights[1] + influence.weights[2] + influence.weights[3]
		if total > 0 {
			influence.weights /= total
		}
	}
	return true
}

@(private)
read_material :: proc(s: ^Loaded, material: int, textures: ^[dynamic]model.Texture_Source) -> model.Material {
	o := s.objects[material]
	color := property_vector(s, o, "DiffuseColor", {-1, -1, -1})
	if color.x < 0 {
		color = property_vector(s, o, "Diffuse", {0.8, 0.8, 0.8})
	} else {
		color *= f32(property_number(s, o, "DiffuseFactor", 1))
	}
	// FBX says nothing reliable about blending (exporters disagree on what
	// TransparencyFactor means): the texture's own alpha decides.
	result := model.Material {
		name         = o.name,
		id           = material + 1,
		base_color   = {clamp(color.x, 0, 1), clamp(color.y, 0, 1), clamp(color.z, 0, 1), 1},
		texture      = -1,
		alpha        = .Auto,
		alpha_cutoff = 0.5,
	}
	// The colour texture: the one on a diffuse or base colour slot, else the
	// first that is not a normal, bump, roughness or opacity map; and an
	// opacity map on a transparency slot.
	texture, fallback, opacity := -1, -1, -1
	for c in s.connections {
		if c.parent != material || s.objects[c.child].class != "Texture" {
			continue
		}
		slot := strings.to_lower(c.property, context.temp_allocator)
		if strings.contains(slot, "transparen") || strings.contains(slot, "opacity") {
			opacity = c.child
			continue
		}
		if texture < 0 && (strings.contains(slot, "diffuse") || strings.contains(slot, "basecolor") || strings.contains(slot, "base_color") || strings.contains(slot, "albedo")) {
			texture = c.child
			continue
		}
		if fallback < 0 && !strings.contains(slot, "normal") && !strings.contains(slot, "bump") && !strings.contains(slot, "rough") && !strings.contains(slot, "specular") && !strings.contains(slot, "metal") {
			fallback = c.child
		}
	}
	if texture < 0 {
		texture = fallback
	}
	if texture >= 0 {
		source := texture_source(s, texture)
		if opacity >= 0 && opacity != texture {
			source.alpha_path = texture_source(s, opacity).path
		}
		if source.path != "" || len(source.data) > 0 {
			for t, i in textures {
				if t.path == source.path && t.alpha_path == source.alpha_path && len(t.data) == len(source.data) {
					result.texture = i
				}
			}
			if result.texture < 0 {
				result.texture = len(textures)
				append(textures, source)
			}
			// The texture carries the colour; FBX's diffuse colour is mostly an
			// exporter default beside it.
			result.base_color = {1, 1, 1, 1}
		}
	}
	return result
}

@(private)
texture_source :: proc(s: ^Loaded, texture: int) -> (source: model.Texture_Source) {
	node := s.objects[texture].node
	if relative, ok := child(node, "RelativeFilename"); ok {
		source.path = prop_string(relative, 0)
	}
	if source.path == "" {
		if absolute, ok := child(node, "FileName"); ok {
			source.path = prop_string(absolute, 0)
		}
	}
	for c in s.connections {
		if c.parent == texture && s.objects[c.child].class == "Video" {
			if content, ok := child(s.objects[c.child].node, "Content"); ok && len(content.props) > 0 {
				source.data = content.props[0].data
			}
		}
	}
	return
}

// What of a model's file read does not take, so that writing the model again
// would lose it; "" for nothing.
kept_out :: proc(data: []byte) -> string {
	context.allocator = context.temp_allocator
	s: Loaded
	if load(&s, data, true) != "" {
		return ""
	}
	for object in s.objects {
		if object.class != "Geometry" {
			continue
		}
		uvs := 0
		for c in object.node.children {
			switch c.name {
			case "LayerElementColor":
				return "vertex colours"
			case "LayerElementUV":
				uvs += 1
			}
		}
		if uvs > 1 {
			return "a second set of texture coordinates"
		}
	}
	return ""
}
