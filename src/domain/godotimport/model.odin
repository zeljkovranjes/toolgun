package godotimport

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:strings"

import gd "../../formats/godot"
import "../../formats/model"

// A model put together from a scene's nodes, as an imported model file's
// scene (.godot/imported/x.glb-<hash>.scn) holds it: every MeshInstance3D
// under the root, skinned to its Skeleton3D through its Skin or placed by
// its node, the clips of its AnimationPlayers. A model that moves (a
// skeleton, or clips on its nodes) gets a bone per node, the skeletons'
// bones under theirs; a still one is baked into the root's space. Godot's
// space and units; the use case takes it into s&box's.

Material_Slot :: struct {
	// The material resource; file nil for none (s&box's default).
	res:  Res,
	key:  string,
	name: string,
}

Model :: struct {
	skeleton:  model.Skeleton,
	meshes:    [dynamic]model.Mesh,
	// Mesh parts' material indices point here.
	materials: [dynamic]Material_Slot,
	clips:     [dynamic]model.Clip,
	loops:     [dynamic]bool,
	// The clip an AnimationPlayer plays on its own ("" for none).
	autoplay:  string,
	skinned:   bool,
	notes:     [dynamic]string,
}

@(private)
Builder :: struct {
	l:          Loader,
	t:          ^Tree,
	m:          ^Model,
	major:      int,
	// Bones by tree node (-1 for none), and each skeleton node's bones.
	node_bone:  map[int]int,
	skel_bones: map[int][]int,
	// A skeleton bone's own name (bones get unique names in the model).
	bone_names: map[int]string,
	// Each node's transform from the model's root.
	world:      map[int]gd.Transform,
	material_of: map[string]int,
	bones:      [dynamic]model.Bone,
	names:      map[string]bool,
}

@(private)
is_3d :: proc(type: string) -> bool {
	switch type {
	case "Node", "AnimationPlayer", "AnimationTree", "Timer", "AudioStreamPlayer", "CanvasLayer", "":
		return false
	}
	return !strings.has_prefix(type, "Control") && !strings.has_suffix(type, "2D") && !strings.has_suffix(type, "Container")
}

@(private)
unique_bone_name :: proc(b: ^Builder, name: string) -> string {
	base := name != "" ? name : "bone"
	out := base
	for k := 1; (out in b.names); k += 1 {
		out = fmt.aprintf("%s_%d", base, k)
	}
	b.names[out] = true
	return out
}

// Builds the model of a tree's subtree from root.
build_model :: proc(l: Loader, t: ^Tree, root: int, major: int, allocator := context.allocator) -> (m: Model) {
	context.allocator = allocator
	m.meshes = make([dynamic]model.Mesh)
	m.materials = make([dynamic]Material_Slot)
	m.clips = make([dynamic]model.Clip)
	m.loops = make([dynamic]bool)
	m.notes = make([dynamic]string)
	b := Builder {
		l           = l,
		t           = t,
		m           = &m,
		major       = major,
		node_bone   = make(map[int]int),
		skel_bones  = make(map[int][]int),
		bone_names  = make(map[int]string),
		world       = make(map[int]gd.Transform),
		material_of = make(map[string]int),
		bones       = make([dynamic]model.Bone),
		names       = make(map[string]bool),
	}
	order := make([dynamic]int, context.temp_allocator)
	collect :: proc(t: ^Tree, i: int, order: ^[dynamic]int) {
		append(order, i)
		for c in t.nodes[i].children {
			collect(t, c, order)
		}
	}
	collect(t, root, &order)
	// Transforms from the root.
	b.world[root] = gd.TRANSFORM_IDENTITY
	for i in order[1:] {
		b.world[i] = gd.transform_mul(b.world[t.nodes[i].parent], local_transform(&t.nodes[i]))
	}
	moving := false
	for i in order {
		switch t.nodes[i].type {
		case "Skeleton3D":
			moving = true
		case "AnimationPlayer":
			if libs := animation_resources(&b, i); len(libs) > 0 {
				moving = true
			}
		}
	}
	if moving {
		// A bone per 3D node, parents first; a skeleton's bones under it.
		for i in order {
			n := &t.nodes[i]
			if i != root && !is_3d(n.type) {
				continue
			}
			parent := -1
			ancestor := -1
			for p := n.parent; i != root && p >= 0; p = t.nodes[p].parent {
				if bone, ok := b.node_bone[p]; ok {
					parent, ancestor = bone, p
					break
				}
			}
			rest := model.TRANSFORM_IDENTITY
			if ancestor >= 0 {
				rest = to_model_transform(gd.transform_mul(transform_inverse(b.world[ancestor]), b.world[i]))
			}
			b.node_bone[i] = len(b.bones)
			append(&b.bones, model.Bone{name = unique_bone_name(&b, n.name), parent = parent, rest = rest})
			if n.type == "Skeleton3D" {
				skeleton_bones(&b, i)
			}
		}
		m.skeleton = {bones = b.bones[:], up_axis = .Y, unit_meters = 1}
	} else {
		m.skeleton = {up_axis = .Y, unit_meters = 1}
	}
	for i in order {
		n := &t.nodes[i]
		if n.type != "MeshInstance3D" || !gd.as_bool(prop_value(n, "visible"), true) {
			continue
		}
		add_mesh_instance(&b, i)
	}
	if moving {
		for i in order {
			if t.nodes[i].type == "AnimationPlayer" {
				add_clips(&b, i)
			}
		}
	}
	return m
}

// A Skeleton3D's bones (bones/N/name, parent, rest), as bones under the
// skeleton node's own.
@(private)
skeleton_bones :: proc(b: ^Builder, node: int) {
	n := &b.t.nodes[node]
	count := 0
	for p in n.props {
		if strings.has_prefix(p.name, "bones/") {
			rest := p.name[6:]
			slash := strings.index_byte(rest, '/')
			if slash > 0 {
				count = max(count, gd.parse_int(rest[:slash]) + 1)
			}
		}
	}
	if count <= 0 {
		return
	}
	names := make([]string, count, context.temp_allocator)
	parents := make([]int, count, context.temp_allocator)
	rests := make([]gd.Transform, count, context.temp_allocator)
	for k in 0 ..< count {
		parents[k] = -1
		rests[k] = gd.TRANSFORM_IDENTITY
	}
	for p in n.props {
		if !strings.has_prefix(p.name, "bones/") {
			continue
		}
		rest := p.name[6:]
		slash := strings.index_byte(rest, '/')
		if slash <= 0 {
			continue
		}
		k := gd.parse_int(rest[:slash])
		if k < 0 || k >= count {
			continue
		}
		switch rest[slash + 1:] {
		case "name":
			names[k] = gd.as_text(p.value)
		case "parent":
			parents[k] = int(gd.as_int(p.value, -1))
		case "rest":
			if v, ok := gd.transform(p.value); ok {
				rests[k] = v
			}
		}
	}
	own := b.node_bone[node]
	list := make([]int, count)
	for k in 0 ..< count {
		parent := own
		if parents[k] >= 0 && parents[k] < k {
			parent = list[parents[k]]
		}
		list[k] = len(b.bones)
		name := names[k] != "" ? names[k] : fmt.aprintf("bone_%d", k)
		b.bone_names[list[k]] = name
		append(&b.bones, model.Bone{name = unique_bone_name(b, name), parent = parent, rest = to_model_transform(rests[k])})
	}
	b.skel_bones[node] = list
}

// A bone's transform from the model's root, at rest.
@(private)
bone_world :: proc(b: ^Builder, bone: int) -> gd.Transform {
	w := from_model_transform(b.bones[bone].rest)
	for p := b.bones[bone].parent; p >= 0; p = b.bones[p].parent {
		w = gd.transform_mul(from_model_transform(b.bones[p].rest), w)
	}
	return w
}

// The material slot for a resource value, registering it.
@(private)
material_slot :: proc(b: ^Builder, file: ^File, v: gd.Value) -> int {
	r, ok := resolve(b.l, file, v)
	key := ok ? res_key(r) : "none"
	if i, has := b.material_of[key]; has {
		return i
	}
	name := "default"
	if ok {
		res := res_resource(r)
		name = gd.text_of(res.props, "resource_name")
		if name == "" {
			name = r.index < 0 ? strings.trim_suffix(r.file.path[strings.last_index_byte(r.file.path, '/') + 1:], ".tres") : res.id
		}
	}
	i := len(b.m.materials)
	append(&b.m.materials, Material_Slot{res = ok ? r : {}, key = key, name = name})
	b.material_of[key] = i
	return i
}

@(private)
add_mesh_instance :: proc(b: ^Builder, node: int) {
	t := b.t
	n := &t.nodes[node]
	mesh_bound, has_mesh := prop(n, "mesh")
	if !has_mesh {
		return
	}
	r, ok := resolve(b.l, mesh_bound.file, mesh_bound.value)
	if !ok {
		append(&b.m.notes, fmt.aprintf("%s: its mesh cannot be read", n.name))
		return
	}
	surfaces, error := gd.read_mesh(res_resource(r), r.file.doc.major)
	if error != "" {
		append(&b.m.notes, fmt.aprintf("%s: %s", n.name, error))
		return
	}
	// The skeleton and skin, when it has them.
	skeleton := -1
	skin: gd.Resource
	has_skin := false
	if s, has := prop(n, "skeleton"); has && gd.as_text(s.value) != "" {
		skeleton = node_from(t, node, gd.as_text(s.value))
	} else if n.parent >= 0 && t.nodes[n.parent].type == "Skeleton3D" {
		skeleton = n.parent
	}
	if s, has := prop(n, "skin"); has {
		if sr, sok := resolve(b.l, s.file, s.value); sok {
			skin = res_resource(sr)
			has_skin = true
		}
	}
	skel_list, skel_ok := b.skel_bones[skeleton]
	skinned := skel_ok && len(surfaces) > 0 && len(surfaces[0].joints) > 0
	// Per skin bind: the bone and the matrix from mesh space to the bone's.
	binds: [dynamic]int
	bind_poses: [dynamic]matrix[4, 4]f32
	if skinned {
		binds = make([dynamic]int, context.temp_allocator)
		bind_poses = make([dynamic]matrix[4, 4]f32, context.temp_allocator)
		if has_skin {
			count := gd.int_of(skin.props, "bind_count", 0)
			for k in 0 ..< count {
				name := gd.text_of(skin.props, fmt.tprintf("bind/%d/name", k))
				bone := -1
				if name != "" {
					for sb in skel_list {
						if b.bone_names[sb] == name {
							bone = sb
							break
						}
					}
				}
				if bone < 0 {
					index := gd.int_of(skin.props, fmt.tprintf("bind/%d/bone", k), -1)
					if index >= 0 && index < len(skel_list) {
						bone = skel_list[index]
					}
				}
				pose, _ := gd.transform_of(skin.props, fmt.tprintf("bind/%d/pose", k))
				append(&binds, bone)
				append(&bind_poses, gd_matrix(pose))
			}
		} else {
			// Without a skin a mesh's bone indices are the skeleton's and its
			// points are at rest.
			skel_world := gd_matrix(b.world[skeleton])
			for sb in skel_list {
				append(&binds, sb)
				append(&bind_poses, linalg.inverse(gd_matrix(bone_world(b, sb))) * skel_world)
			}
		}
	}
	// Materials: the node's override for every surface, its per-surface
	// overrides, else the mesh's own.
	override, has_override := prop(n, "material_override")
	if has_override && override.value.kind == .Nil {
		has_override = false
	}
	world := b.world[node]
	world_m := gd_matrix(world)
	normal_m := linalg.transpose(linalg.inverse(world_m))
	node_bone, node_has_bone := b.node_bone[node]
	for s, k in surfaces {
		material := -1
		if has_override {
			material = material_slot(b, override.file, override.value)
		} else if o, has := prop(n, fmt.tprintf("surface_material_override/%d", k)); has && o.value.kind != .Nil {
			material = material_slot(b, o.file, o.value)
		} else if o3, has3 := prop(n, fmt.tprintf("material/%d", k)); has3 && o3.value.kind != .Nil {
			material = material_slot(b, o3.file, o3.value)
		} else {
			material = material_slot(b, r.file, s.material)
		}
		mesh := model.Mesh {
			name    = n.name,
			uvs     = s.uvs,
			colors  = s.colors,
			indices = s.indices,
		}
		parts := make([]model.Mesh_Part, 1)
		parts[0] = {first = 0, count = len(s.indices), material = material}
		mesh.parts = parts
		count := len(s.positions)
		mesh.positions = make([][3]f32, count)
		if len(s.normals) == count {
			mesh.normals = make([][3]f32, count)
		}
		if skinned && len(s.joints) == count {
			mesh.joints = make([][4]u16, count)
			mesh.weights = s.weights
			// Each bind's matrix from mesh space to the model's at rest.
			to_rest := make([]matrix[4, 4]f32, len(binds), context.temp_allocator)
			for bone, k2 in binds {
				if bone >= 0 {
					to_rest[k2] = gd_matrix(bone_world(b, bone)) * bind_poses[k2]
				} else {
					to_rest[k2] = world_m
				}
			}
			for v in 0 ..< count {
				p := [4]f32{s.positions[v].x, s.positions[v].y, s.positions[v].z, 1}
				blended: [4]f32
				nb: [3]f32
				for c in 0 ..< 4 {
					w := s.weights[v][c]
					j := int(s.joints[v][c])
					if w <= 0 || j >= len(binds) {
						continue
					}
					blended += (to_rest[j] * p) * w
					if len(mesh.normals) > 0 {
						nn := s.normals[v]
						nb += (to_rest[j] * [4]f32{nn.x, nn.y, nn.z, 0}).xyz * w
					}
					bone := binds[j]
					mesh.joints[v][c] = u16(max(bone, 0))
				}
				mesh.positions[v] = blended.xyz
				if len(mesh.normals) > 0 {
					mesh.normals[v] = linalg.normalize0(nb)
				}
			}
			b.m.skinned = true
		} else {
			for v in 0 ..< count {
				mesh.positions[v] = (world_m * [4]f32{s.positions[v].x, s.positions[v].y, s.positions[v].z, 1}).xyz
				if len(mesh.normals) > 0 {
					nn := s.normals[v]
					mesh.normals[v] = linalg.normalize0((normal_m * [4]f32{nn.x, nn.y, nn.z, 0}).xyz)
				}
			}
			if node_has_bone {
				mesh.joints = make([][4]u16, count)
				mesh.weights = make([][4]f32, count)
				for v in 0 ..< count {
					mesh.joints[v] = {u16(node_bone), 0, 0, 0}
					mesh.weights[v] = {1, 0, 0, 0}
				}
			}
		}
		append(&b.m.meshes, mesh)
	}
}

// A node by a path from another node (a NodePath property's value).
node_from :: proc(t: ^Tree, from: int, path: string) -> int {
	if strings.has_prefix(path, "/") {
		return -1
	}
	at := from
	for part in strings.split(path, "/", context.temp_allocator) {
		switch part {
		case "", ".":
		case "..":
			at = t.nodes[at].parent
		case:
			at = child_named(t, at, part)
		}
		if at < 0 {
			return -1
		}
	}
	return at
}

// ---- clips ------------------------------------------------------------------------------------

@(private)
Named_Animation :: struct {
	name: string,
	res:  Res,
}

// The Animation resources an AnimationPlayer has: its libraries' (4.x) or
// its anims/ (3.x).
@(private)
animation_resources :: proc(b: ^Builder, node: int) -> []Named_Animation {
	n := &b.t.nodes[node]
	out := make([dynamic]Named_Animation, context.temp_allocator)
	// Libraries: one dictionary property (4.0 to 4.6), or a property each,
	// "libraries/NAME" (4.7).
	Library :: struct {
		name:  string,
		value: gd.Value,
		file:  ^File,
	}
	libraries := make([dynamic]Library, context.temp_allocator)
	if libs, has := prop(n, "libraries"); has && libs.value.kind == .Dictionary {
		for k := 0; k + 1 < len(libs.value.list); k += 2 {
			append(&libraries, Library{gd.as_text(libs.value.list[k]), libs.value.list[k + 1], libs.file})
		}
	}
	for p in n.props {
		if strings.has_prefix(p.name, "libraries/") {
			append(&libraries, Library{p.name[len("libraries/"):], p.value, p.file})
		}
	}
	for library in libraries {
		lib_name := library.name
		lr, ok := resolve(b.l, library.file, library.value)
		if !ok {
			continue
		}
		lib := res_resource(lr)
		data, _ := gd.get(lib.props, "_data")
		if data.kind == .Dictionary {
			for a := 0; a + 1 < len(data.list); a += 2 {
				ar, aok := resolve(b.l, lr.file, data.list[a + 1])
				if !aok {
					continue
				}
				name := gd.as_text(data.list[a])
				if lib_name != "" {
					name = strings.concatenate({lib_name, "_", name}, context.temp_allocator)
				}
				append(&out, Named_Animation{name, ar})
			}
		}
		// 4.0's and 4.7's libraries list their animations one property each.
		for p in lib.props {
			if strings.has_prefix(p.name, "animations/") {
				if ar, aok := resolve(b.l, lr.file, p.value); aok {
					name := p.name[11:]
					if lib_name != "" {
						name = strings.concatenate({lib_name, "_", name}, context.temp_allocator)
					}
					append(&out, Named_Animation{name, ar})
				}
			}
		}
	}
	for p in n.props {
		if strings.has_prefix(p.name, "anims/") {
			if ar, ok := resolve(b.l, p.file, p.value); ok {
				append(&out, Named_Animation{p.name[6:], ar})
			}
		}
	}
	return out[:]
}

@(private)
CLIP_FPS :: 30

@(private)
add_clips :: proc(b: ^Builder, player: int) {
	t := b.t
	n := &t.nodes[player]
	root_path := gd.as_text(prop_value(n, "root_node"))
	if root_path == "" {
		root_path = ".."
	}
	anim_root := node_from(t, player, root_path)
	if anim_root < 0 {
		anim_root = n.parent
	}
	if b.m.autoplay == "" {
		b.m.autoplay = gd.as_text(prop_value(n, "autoplay"))
	}
	for a in animation_resources(b, player) {
		res := res_resource(a.res)
		if res.type != "Animation" {
			continue
		}
		clip, loop, ok := sample_animation(b, anim_root, a.name, res)
		if ok {
			append(&b.m.clips, clip)
			append(&b.m.loops, loop)
		}
	}
}

@(private)
Track :: struct {
	kind:   enum u8 {
		Position,
		Rotation,
		Scale,
		Transform,
	},
	bone:   int,
	// Godot 3's skeleton tracks are relative to the bone's rest.
	relative: bool,
	interp: int,
	times:  []f32,
	// 3 or 4 numbers a key (a transform track: 10, position, rotation, scale).
	values: []f32,
	stride: int,
}

@(private)
sample_animation :: proc(b: ^Builder, anim_root: int, name: string, res: gd.Resource) -> (clip: model.Clip, loop: bool, ok: bool) {
	t := b.t
	props := res.props
	length := gd.f32_of(props, "length", 1)
	if lm, has := gd.get(props, "loop_mode"); has {
		loop = gd.as_int(lm) != 0
	} else {
		loop = gd.bool_of(props, "loop", false)
	}
	tracks := make([dynamic]Track, context.temp_allocator)
	compressed := false
	for p in props {
		if !strings.has_prefix(p.name, "tracks/") || !strings.has_suffix(p.name, "/type") {
			continue
		}
		prefix := p.name[:len(p.name) - 4]
		get :: proc(props: []gd.Prop, prefix, what: string) -> gd.Value {
			v, _ := gd.get(props, strings.concatenate({prefix, what}, context.temp_allocator))
			return v
		}
		if !gd.as_bool(get(props, prefix, "enabled"), true) {
			continue
		}
		if get(props, prefix, "compressed_track").kind != .Nil {
			compressed = true
			continue
		}
		type := gd.as_text(p.value)
		path := gd.as_text(get(props, prefix, "path"))
		node_part := path
		sub := ""
		if colon := strings.index_byte(path, ':'); colon >= 0 {
			node_part, sub = path[:colon], path[colon + 1:]
		}
		target := node_from(t, anim_root, node_part)
		if target < 0 {
			continue
		}
		bone := -1
		relative := false
		property := ""
		if list, is_skel := b.skel_bones[target]; is_skel && sub != "" && type != "value" {
			for sb in list {
				if b.bone_names[sb] == sub {
					bone = sb
				}
			}
			relative = type == "transform"
		} else {
			bone = b.node_bone[target] or_else -1
			property = sub
		}
		if bone < 0 {
			continue
		}
		keys := get(props, prefix, "keys")
		tr := Track {
			bone     = bone,
			relative = relative,
			interp   = int(gd.as_int(get(props, prefix, "interp"), 1)),
		}
		switch type {
		case "position_3d", "rotation_3d", "scale_3d", "transform":
			if keys.kind != .Floats {
				continue
			}
			stride := 5
			switch type {
			case "position_3d":
				tr.kind = .Position
			case "rotation_3d":
				tr.kind, stride = .Rotation, 6
			case "scale_3d":
				tr.kind = .Scale
			case "transform":
				tr.kind, stride = .Transform, 12
			}
			count := len(keys.f32s) / stride
			tr.times = make([]f32, count, context.temp_allocator)
			tr.stride = stride - 2
			tr.values = make([]f32, count * tr.stride, context.temp_allocator)
			for k in 0 ..< count {
				tr.times[k] = keys.f32s[k * stride]
				copy(tr.values[k * tr.stride:][:tr.stride], keys.f32s[k * stride + 2:][:tr.stride])
			}
		case "value":
			// Hand-made clips on a node's transform properties.
			times, _ := gd.dict_get(keys, "times")
			values, _ := gd.dict_get(keys, "values")
			if times.kind != .Floats || values.kind != .Array {
				continue
			}
			count := min(len(times.f32s), len(values.list))
			tr.times = times.f32s[:count]
			switch property {
			case "position", "translation":
				tr.kind, tr.stride = .Position, 3
			case "rotation", "rotation_degrees":
				tr.kind, tr.stride = .Rotation, 4
			case "quaternion":
				tr.kind, tr.stride = .Rotation, 4
			case "scale":
				tr.kind, tr.stride = .Scale, 3
			case:
				continue
			}
			tr.values = make([]f32, count * tr.stride, context.temp_allocator)
			for k in 0 ..< count {
				v := values.list[k]
				switch property {
				case "rotation", "rotation_degrees":
					e := gd.vec3(v, {})
					if property == "rotation_degrees" {
						e *= math.PI / 180
					}
					q := euler(e)
					tr.values[k * 4], tr.values[k * 4 + 1], tr.values[k * 4 + 2], tr.values[k * 4 + 3] = q.x, q.y, q.z, q.w
				case "quaternion":
					for c in 0 ..< 4 {
						tr.values[k * 4 + c] = len(v.nums) >= 4 ? f32(v.nums[c]) : 0
					}
				case:
					p := gd.vec3(v, {})
					tr.values[k * 3], tr.values[k * 3 + 1], tr.values[k * 3 + 2] = p.x, p.y, p.z
				}
			}
			if gd.as_int(get(props, prefix, "update")) == 1 || gd.as_int(get(props, prefix, "interp")) == 0 {
				tr.interp = 0
			}
		case:
			continue
		}
		if len(tr.times) > 0 {
			append(&tracks, tr)
		}
	}
	if compressed {
		append(&b.m.notes, fmt.aprintf("%s: compressed animation tracks are left out (re-import it with compression off)", name))
	}
	if len(tracks) == 0 {
		return
	}
	bones := len(b.bones)
	frames := max(int(math.round(length * CLIP_FPS)) + 1, 1)
	clip = model.Clip {
		name         = name,
		fps          = CLIP_FPS,
		frames       = frames,
		bone_count   = bones,
		translations = make([][3]f32, frames * bones),
		rotations    = make([]quaternion128, frames * bones),
		scales       = make([][3]f32, frames * bones),
	}
	for f in 0 ..< frames {
		time := f32(f) / CLIP_FPS
		for bone in 0 ..< bones {
			k := f * bones + bone
			r := b.bones[bone].rest
			clip.translations[k], clip.rotations[k], clip.scales[k] = r.translation, r.rotation, r.scale
		}
		for &tr in tracks {
			k := f * bones + tr.bone
			lo, hi, w := key_span(tr.times, time)
			if tr.interp == 0 {
				w = 0
			}
			at :: proc(tr: ^Track, i: int) -> []f32 {return tr.values[i * tr.stride:][:tr.stride]}
			a, c := at(&tr, lo), at(&tr, hi)
			switch tr.kind {
			case .Position:
				clip.translations[k] = linalg.lerp([3]f32{a[0], a[1], a[2]}, [3]f32{c[0], c[1], c[2]}, w)
			case .Scale:
				clip.scales[k] = linalg.lerp([3]f32{a[0], a[1], a[2]}, [3]f32{c[0], c[1], c[2]}, w)
			case .Rotation:
				qa := quaternion(w = a[3], x = a[0], y = a[1], z = a[2])
				qc := quaternion(w = c[3], x = c[0], y = c[1], z = c[2])
				clip.rotations[k] = linalg.normalize(linalg.quaternion_slerp(qa, qc, w))
			case .Transform:
				pos := linalg.lerp([3]f32{a[0], a[1], a[2]}, [3]f32{c[0], c[1], c[2]}, w)
				qa := quaternion(w = a[6], x = a[3], y = a[4], z = a[5])
				qc := quaternion(w = c[6], x = c[3], y = c[4], z = c[5])
				rot := linalg.normalize(linalg.quaternion_slerp(qa, qc, w))
				scl := linalg.lerp([3]f32{a[7], a[8], a[9]}, [3]f32{c[7], c[8], c[9]}, w)
				pose := model.Transform{pos, rot, scl}
				if tr.relative {
					pose = model.transform_mul(b.bones[tr.bone].rest, pose)
				}
				clip.translations[k], clip.rotations[k], clip.scales[k] = pose.translation, pose.rotation, pose.scale
			}
		}
	}
	return clip, loop, true
}

// The keys around a time, and how far between them it is.
@(private)
key_span :: proc(times: []f32, time: f32) -> (lo, hi: int, w: f32) {
	if len(times) == 0 || time <= times[0] {
		return 0, 0, 0
	}
	last := len(times) - 1
	if time >= times[last] {
		return last, last, 0
	}
	a, b := 0, last
	for b - a > 1 {
		mid := (a + b) / 2
		if times[mid] <= time {
			a = mid
		} else {
			b = mid
		}
	}
	span := times[b] - times[a]
	return a, b, span > 0 ? (time - times[a]) / span : 0
}
