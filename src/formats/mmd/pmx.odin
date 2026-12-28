// MikuMikuDance models (PMX 2.0/2.1, PMD), motions (VMD) and poses (VPD).
// A model gives its skeleton (with IK and grant/append bones), one skinned
// mesh with a part per material, the textures its materials name and its
// morphs. A motion is baked to a clip at MMD's 30 fps on its model's skeleton,
// or on a built-in standard humanoid when no model goes with it: Bezier keys,
// bone morphs, append bones and IK are evaluated as MMD plays them; rigid-body
// physics is not simulated.
//
// MMD is left-handed: positions are mirrored in Z (rotations follow) into a
// right-handed Y-up frame and keep MMD's unit, 8 cm.
package mmd

import "core:math"
import "core:strings"

import "../model"

// One MMD unit in metres.
UNIT_METERS :: 0.08

Bone_Flag :: enum u16 {
	Tail_Is_Bone     = 0,
	Rotatable        = 1,
	Movable          = 2,
	Visible          = 3,
	Enabled          = 4,
	IK               = 5,
	Append_Local     = 7,
	Append_Rotation  = 8,
	Append_Translate = 9,
	Fixed_Axis       = 10,
	Local_Axis       = 11,
	After_Physics    = 12,
	External_Parent  = 13,
}

Bone_Flags :: bit_set[Bone_Flag;u16]

Ik_Link :: struct {
	bone:    int,
	limited: bool,
	// Euler XYZ limits in MMD's own (left-handed) frame, radians.
	minimum: [3]f32,
	maximum: [3]f32,
}

Bone :: struct {
	name:          string,
	english:       string,
	// Before the bone's own index; -1 for a root.
	parent:        int,
	// Model space, right-handed.
	position:      [3]f32,
	layer:         int,
	flags:         Bone_Flags,
	// The bone whose rotation and/or translation this one takes a share of.
	append_parent: int,
	append_weight: f32,
	// An IK bone: the effector it pulls to itself through its links.
	ik_target:     int,
	ik_iterations: int,
	ik_limit:      f32,
	ik_links:      []Ik_Link,
}

Morph_Kind :: enum u8 {
	Group,
	Vertex,
	Bone,
	UV,
	UV1,
	UV2,
	UV3,
	UV4,
	Material,
	Flip,
	Impulse,
}

Bone_Offset :: struct {
	bone:        int,
	translation: [3]f32,
	rotation:    quaternion128,
}

Morph_Ref :: struct {
	morph:  int,
	weight: f32,
}

Morph :: struct {
	name:     string,
	kind:     Morph_Kind,
	// Vertex morphs: each vertex's offset.
	vertices: []u32,
	offsets:  [][3]f32,
	bones:    []Bone_Offset,
	// Group and flip morphs: the morphs they drive.
	groups:   []Morph_Ref,
	// Offsets of UV, material and impulse morphs, counted but not kept.
	count:    int,
}

// A PMX or PMD model.
Model :: struct {
	bones:     []Bone,
	morphs:    []Morph,
	mesh:      model.Mesh,
	materials: []model.Material,
	textures:  []model.Texture_Source,
}

// Which MMD file the bytes are.
Kind :: enum u8 {
	None,
	PMX,
	PMD,
	VMD,
	VPD,
}

detect :: proc(data: []byte) -> Kind {
	text := string(data[:min(len(data), 32)])
	switch {
	case strings.has_prefix(text, "PMX "):
		return .PMX
	case strings.has_prefix(text, "Pmd"):
		return .PMD
	case strings.has_prefix(text, "Vocaloid Motion Data"):
		return .VMD
	case strings.has_prefix(text, "Vocaloid Pose Data file"), strings.has_prefix(text, "\xef\xbb\xbfVocaloid Pose Data file"):
		return .VPD
	}
	return .None
}

// A model, or a motion or pose on model_data's skeleton (a PMX or PMD), or on
// the standard humanoid when model_data is nil. A motion's scene holds one clip.
read :: proc(data: []byte, model_data: []byte = nil, allocator := context.allocator) -> (scene: model.Scene, error: string) {
	context.allocator = allocator
	kind := detect(data)
	switch kind {
	case .PMX, .PMD:
		m: Model
		if m, error = read_model(data); error != "" {
			return
		}
		return model_scene(m), ""
	case .VMD, .VPD:
		m: Model
		motion: Motion
		if m, motion, error = model_and_motion(data, model_data); error != "" {
			return
		}
		if model_data != nil {
			scene = model_scene(m)
		} else {
			scene.skeleton = skeleton_of(m)
		}
		clips := make([]model.Clip_Info, 1)
		clips[0] = {
			name   = kind == .VMD ? "motion" : "pose",
			frames = motion_frames(motion),
			fps    = FPS,
		}
		scene.clips = clips
		return scene, ""
	case .None:
	}
	return {}, "MMD: not a PMX, PMD, VMD or VPD file"
}

// A motion or pose baked on model_data's skeleton, or the standard humanoid's.
read_clip :: proc(data: []byte, model_data: []byte = nil, allocator := context.allocator) -> (clip: model.Clip, skeleton: model.Skeleton, error: string) {
	context.allocator = allocator
	m: Model
	motion: Motion
	if m, motion, error = model_and_motion(data, model_data); error != "" {
		return
	}
	skeleton = skeleton_of(m)
	clip = bake(m, motion, skeleton)
	clip.name = detect(data) == .VPD ? "pose" : "motion"
	return clip, skeleton, ""
}

@(private)
model_and_motion :: proc(data, model_data: []byte) -> (m: Model, motion: Motion, error: string) {
	if motion, error = read_motion(data); error != "" {
		return
	}
	if model_data != nil {
		if m, error = read_model(model_data); error != "" {
			return
		}
		if !motion_fits(m, motion) {
			return {}, {}, "MMD: the motion moves no bone or morph of its model"
		}
		return m, motion, ""
	}
	m = standard_model(motion)
	if !motion_fits(m, motion) {
		return {}, {}, "MMD: the motion moves no standard humanoid bone (camera or light only?); open it beside its PMX or PMD model"
	}
	return m, motion, ""
}

// The skeleton: bones at their model positions with no rest rotation.
skeleton_of :: proc(m: Model) -> model.Skeleton {
	bones := make([]model.Bone, len(m.bones))
	for b, i in m.bones {
		local := b.position
		if b.parent >= 0 {
			local -= m.bones[b.parent].position
		}
		bones[i] = {
			name = b.name,
			parent = b.parent,
			rest = {translation = local, rotation = 1, scale = {1, 1, 1}},
		}
	}
	return {bones = bones, up_axis = .Y, unit_meters = UNIT_METERS, unit_stated = true}
}

@(private)
model_scene :: proc(m: Model) -> (scene: model.Scene) {
	scene.skeleton = skeleton_of(m)
	if len(m.mesh.indices) > 0 {
		meshes := make([]model.Mesh, 1)
		meshes[0] = m.mesh
		scene.meshes = meshes
	}
	scene.materials = m.materials
	scene.textures = m.textures
	return
}

// Reads a PMX or PMD model.
read_model :: proc(data: []byte, allocator := context.allocator) -> (m: Model, error: string) {
	context.allocator = allocator
	r := Reader {
		data = data,
	}
	skin: Raw_Skin
	switch detect(data) {
	case .PMX:
		error = read_pmx(&r, &m, &skin)
	case .PMD:
		error = read_pmd(&r, &m, &skin)
	case .VMD, .VPD:
		return {}, "MMD: a motion is not a model; pick a PMX or PMD"
	case .None:
		return {}, "MMD: not a PMX or PMD model"
	}
	if error == "" && r.bad {
		error = "MMD: the model ends early or holds a corrupt count"
	}
	if error != "" {
		return {}, error
	}
	if len(m.bones) == 0 {
		return {}, "MMD: the model has no bones"
	}
	if error = check_model(&m, skin); error != "" {
		return {}, error
	}
	unique_names(m.bones)
	if error = order_parents_first(&m, skin); error != "" {
		return {}, error
	}
	return m, ""
}

// MMD's left-handed frame mirrored in Z.
@(private)
to_right :: #force_inline proc(v: [3]f32) -> [3]f32 {
	return {v.x, v.y, -v.z}
}

@(private)
rotation_to_right :: #force_inline proc(q: quaternion128) -> quaternion128 {
	return quaternion(x = -q.x, y = -q.y, z = q.z, w = q.w)
}

// Bone indices per vertex as the file wrote them, -1 for none, until the
// bones are checked and ordered.
@(private)
Raw_Skin :: [][4]i32

@(private)
read_pmx :: proc(r: ^Reader, m: ^Model, skin: ^Raw_Skin) -> (error: string) {
	take(r, 4)
	version := read_f32(r)
	if abs(version - 2) > 0.001 && abs(version - 2.1) > 0.001 {
		return "MMD: only PMX 2.0 and 2.1 are read"
	}
	header := take(r, int(read_u8(r)))
	if len(header) < 8 || header[0] > 1 || header[1] > 4 {
		return "MMD: corrupt PMX header"
	}
	for i in 2 ..< 8 {
		if header[i] != 1 && header[i] != 2 && header[i] != 4 {
			return "MMD: corrupt PMX index width"
		}
	}
	r.utf8 = header[0] == 1
	extra_uvs := int(header[1])
	vertex_size, texture_size, material_size := int(header[2]), int(header[3]), int(header[4])
	bone_size, morph_size, rigid_size := int(header[5]), int(header[6]), int(header[7])
	for _ in 0 ..< 4 {
		take(r, read_count(r))
	}

	// Vertices, straight into the mesh's flat arrays.
	vertex_count := read_count(r, 38)
	mesh := &m.mesh
	mesh.positions = make([][3]f32, vertex_count)
	mesh.normals = make([][3]f32, vertex_count)
	mesh.uvs = make([][2]f32, vertex_count)
	mesh.weights = make([][4]f32, vertex_count)
	skin^ = make(Raw_Skin, vertex_count, context.temp_allocator)
	for v in 0 ..< vertex_count {
		mesh.positions[v] = to_right(read_vec3(r))
		mesh.normals[v] = to_right(read_vec3(r))
		mesh.uvs[v] = {read_f32(r), read_f32(r)}
		take(r, 16 * extra_uvs)
		bones: [4]i32 = -1
		weights: [4]f32
		kind := read_u8(r)
		switch kind {
		case 0:
			bones[0] = i32(read_index(r, bone_size))
			weights[0] = 1
		case 1, 3:
			bones[0] = i32(read_index(r, bone_size))
			bones[1] = i32(read_index(r, bone_size))
			weights[0] = read_f32(r)
			weights[1] = 1 - weights[0]
		case 2, 4:
			for k in 0 ..< 4 {
				bones[k] = i32(read_index(r, bone_size))
			}
			weights = read_vec4(r)
		case:
			return "MMD: unknown PMX skinning type"
		}
		if kind == 3 {
			// SDEF's C, R0 and R1: read as linear blend skinning.
			take(r, 36)
		}
		read_f32(r) // edge scale
		skin[v] = bones
		mesh.weights[v] = weights
		if r.bad {
			return ""
		}
	}

	index_count := read_count(r, vertex_size)
	if index_count % 3 != 0 {
		return "MMD: the triangle list is not whole triangles"
	}
	mesh.indices = make([]u32, index_count)
	for t := 0; t < index_count; t += 3 {
		// Mirroring turns the winding over.
		a := read_vertex_index(r, vertex_size)
		b := read_vertex_index(r, vertex_size)
		c := read_vertex_index(r, vertex_size)
		mesh.indices[t], mesh.indices[t + 1], mesh.indices[t + 2] = u32(a), u32(c), u32(b)
	}

	texture_count := read_count(r, 4)
	m.textures = make([]model.Texture_Source, texture_count)
	for &t in m.textures {
		t.path = texture_path(read_text(r))
	}

	material_count := read_count(r, 70)
	m.materials = make([]model.Material, material_count)
	mesh.parts = make([]model.Mesh_Part, material_count)
	first := 0
	for i in 0 ..< material_count {
		name := read_text(r)
		english := read_text(r)
		diffuse := linear_color(read_vec4(r))
		take(r, 12 + 4 + 12) // specular, power, ambient
		flags := read_u8(r)
		take(r, 16 + 4) // edge colour, size
		texture := read_index(r, texture_size)
		read_index(r, texture_size) // sphere
		read_u8(r) // sphere mode
		if read_u8(r) == 1 {
			read_u8(r) // shared toon
		} else {
			read_index(r, texture_size)
		}
		take(r, read_count(r)) // memo
		count := read_i32(r)
		if count < 0 || count % 3 != 0 || first + count > index_count {
			return "MMD: a material's triangles lie outside the triangle list"
		}
		if texture < -1 || texture >= texture_count {
			return "MMD: a material names a texture the model does not list"
		}
		if name == "" {
			name = english
		}
		m.materials[i] = {
			name         = name,
			base_color   = diffuse,
			texture      = texture,
			alpha        = diffuse.a < 1 ? .Blend : .Auto,
			alpha_cutoff = 0.5,
			// Flag bit 0: draw both faces.
			double_sided = flags & 1 != 0,
		}
		mesh.parts[i] = {
			first    = first,
			count    = count,
			material = i,
		}
		first += count
	}
	if !r.bad && first != index_count {
		return "MMD: the materials do not cover the triangle list"
	}

	bone_count := read_count(r, 22, 65536)
	m.bones = make([]Bone, bone_count)
	for &bone, i in m.bones {
		bone.name = read_text(r)
		bone.english = read_text(r)
		if strings.trim_space(bone.name) == "" {
			bone.name = strings.trim_space(bone.english) != "" ? bone.english : bone_name(i)
		}
		bone.position = to_right(read_vec3(r))
		bone.parent = read_index(r, bone_size)
		bone.layer = read_i32(r)
		bone.flags = transmute(Bone_Flags)u16(read_u16(r))
		bone.append_parent = -1
		bone.ik_target = -1
		take(r, .Tail_Is_Bone in bone.flags ? bone_size : 12)
		if .Append_Rotation in bone.flags || .Append_Translate in bone.flags {
			bone.append_parent = read_index(r, bone_size)
			bone.append_weight = read_f32(r)
		}
		if .Fixed_Axis in bone.flags {
			take(r, 12)
		}
		if .Local_Axis in bone.flags {
			take(r, 24)
		}
		if .External_Parent in bone.flags {
			take(r, 4)
		}
		if .IK in bone.flags {
			bone.ik_target = read_index(r, bone_size)
			bone.ik_iterations = read_i32(r)
			bone.ik_limit = read_f32(r)
			links := make([]Ik_Link, read_count(r, bone_size + 1, 256))
			for &link in links {
				link.bone = read_index(r, bone_size)
				if read_u8(r) != 0 {
					link.limited = true
					link.minimum = read_vec3(r)
					link.maximum = read_vec3(r)
				}
			}
			bone.ik_links = links
		}
		if r.bad {
			return ""
		}
	}

	morph_count := read_count(r, 14, 65536)
	m.morphs = make([]Morph, morph_count)
	for &morph in m.morphs {
		morph.name = read_text(r)
		take(r, read_count(r)) // English name
		read_u8(r) // panel
		kind := read_u8(r)
		if kind > u8(max(Morph_Kind)) {
			return "MMD: unknown PMX morph type"
		}
		morph.kind = Morph_Kind(kind)
		count := read_count(r)
		morph.count = count
		switch morph.kind {
		case .Group, .Flip:
			morph.groups = make([]Morph_Ref, count)
			for &g in morph.groups {
				g = {read_index(r, morph_size), read_f32(r)}
			}
		case .Vertex:
			morph.vertices = make([]u32, count)
			morph.offsets = make([][3]f32, count)
			for j in 0 ..< count {
				v := read_vertex_index(r, vertex_size)
				if v < 0 || v >= vertex_count {
					return "MMD: a vertex morph moves a vertex the model does not have"
				}
				morph.vertices[j] = u32(v)
				morph.offsets[j] = to_right(read_vec3(r))
			}
		case .Bone:
			morph.bones = make([]Bone_Offset, count)
			for &b in morph.bones {
				b.bone = read_index(r, bone_size)
				b.translation = to_right(read_vec3(r))
				b.rotation = rotation_to_right(read_quat(r))
				if b.bone < 0 || b.bone >= bone_count {
					return "MMD: a bone morph moves a bone the model does not have"
				}
			}
		case .UV, .UV1, .UV2, .UV3, .UV4:
			take(r, count * (vertex_size + 16))
		case .Material:
			take(r, count * (material_size + 1 + 112))
		case .Impulse:
			take(r, count * (rigid_size + 1 + 24))
		}
		if r.bad {
			return ""
		}
	}
	// Display frames, rigid bodies, joints and soft bodies follow: physics,
	// which a clip does not simulate.
	return ""
}

@(private)
read_pmd :: proc(r: ^Reader, m: ^Model, skin: ^Raw_Skin) -> (error: string) {
	take(r, 3)
	if read_f32(r) != 1 {
		return "MMD: only PMD 1.0 is read"
	}
	take(r, 20 + 256) // name, comment

	vertex_count := read_count(r, 38)
	mesh := &m.mesh
	mesh.positions = make([][3]f32, vertex_count)
	mesh.normals = make([][3]f32, vertex_count)
	mesh.uvs = make([][2]f32, vertex_count)
	mesh.weights = make([][4]f32, vertex_count)
	skin^ = make(Raw_Skin, vertex_count, context.temp_allocator)
	for v in 0 ..< vertex_count {
		mesh.positions[v] = to_right(read_vec3(r))
		mesh.normals[v] = to_right(read_vec3(r))
		mesh.uvs[v] = {read_f32(r), read_f32(r)}
		a, b := i32(read_u16(r)), i32(read_u16(r))
		w := f32(read_u8(r)) / 100
		read_u8(r) // edge flag
		skin[v] = {a, b, -1, -1}
		mesh.weights[v] = {w, 1 - w, 0, 0}
	}

	index_count := read_count(r, 2)
	if index_count % 3 != 0 {
		return "MMD: the triangle list is not whole triangles"
	}
	mesh.indices = make([]u32, index_count)
	for t := 0; t < index_count; t += 3 {
		a, b, c := read_u16(r), read_u16(r), read_u16(r)
		mesh.indices[t], mesh.indices[t + 1], mesh.indices[t + 2] = u32(a), u32(c), u32(b)
	}

	material_count := read_count(r, 70)
	m.materials = make([]model.Material, material_count)
	mesh.parts = make([]model.Mesh_Part, material_count)
	textures := make([dynamic]model.Texture_Source)
	first := 0
	for i in 0 ..< material_count {
		diffuse := linear_color(read_vec4(r))
		take(r, 4 + 12 + 12 + 1 + 1) // power, specular, ambient, toon, edge
		count := read_i32(r)
		// "colour.bmp*sphere.sph": the sphere map is not the colour.
		texture := -1
		for name in strings.split(read_sjis(r, 20), "*", context.temp_allocator) {
			lower := strings.to_lower(name, context.temp_allocator)
			if name == "" || strings.has_suffix(lower, ".sph") || strings.has_suffix(lower, ".spa") {
				continue
			}
			path := texture_path(name)
			for t, k in textures {
				if t.path == path {
					texture = k
				}
			}
			if texture < 0 {
				texture = len(textures)
				append(&textures, model.Texture_Source{path = path})
			}
			break
		}
		if count < 0 || count % 3 != 0 || first + count > index_count {
			return "MMD: a material's triangles lie outside the triangle list"
		}
		m.materials[i] = {
			name         = material_name(i),
			base_color   = diffuse,
			texture      = texture,
			alpha        = diffuse.a < 1 ? .Blend : .Auto,
			alpha_cutoff = 0.5,
			// PMD draws translucent materials from both sides.
			double_sided = diffuse.a < 1,
		}
		mesh.parts[i] = {
			first    = first,
			count    = count,
			material = i,
		}
		first += count
	}
	m.textures = textures[:]
	if !r.bad && first != index_count {
		return "MMD: the materials do not cover the triangle list"
	}

	bone_count := read_u16(r)
	if bone_count > remaining(r) / 39 {
		return "MMD: corrupt PMD bone count"
	}
	m.bones = make([]Bone, bone_count)
	for &bone, i in m.bones {
		bone.name = read_sjis(r, 20)
		if strings.trim_space(bone.name) == "" {
			bone.name = bone_name(i)
		}
		bone.parent = read_u16(r)
		if bone.parent == 0xffff {
			bone.parent = -1
		}
		read_u16(r) // tail
		kind := read_u8(r)
		source := read_u16(r)
		bone.append_parent = -1
		bone.ik_target = -1
		if kind == 5 {
			// Rotation linked to another bone.
			bone.append_parent = source
			bone.append_weight = 1
			bone.flags = {.Append_Rotation}
		}
		bone.position = to_right(read_vec3(r))
	}

	ik_count := read_u16(r)
	if ik_count > bone_count || ik_count > remaining(r) / 11 {
		return "MMD: corrupt PMD IK count"
	}
	for _ in 0 ..< ik_count {
		controller := read_u16(r)
		if controller >= bone_count {
			return "MMD: a PMD IK names a bone the model does not have"
		}
		bone := &m.bones[controller]
		bone.ik_target = read_u16(r)
		links := make([]Ik_Link, int(read_u8(r)))
		bone.ik_iterations = read_u16(r)
		bone.ik_limit = read_f32(r) * 4
		bone.flags += {.IK}
		for &link in links {
			link.bone = read_u16(r)
			if link.bone >= bone_count {
				return "MMD: a PMD IK link names a bone the model does not have"
			}
			// PMD knees bend one way only.
			if strings.contains(m.bones[link.bone].name, "ひざ") {
				link.limited = true
				link.minimum = {-PI, 0, 0}
				link.maximum = {-0.002, 0, 0}
			}
		}
		bone.ik_links = links
	}

	// Morphs: a base list of vertices, then offsets indexing into it.
	morph_count := read_u16(r)
	morphs := make([dynamic]Morph, 0, morph_count)
	base: []u32
	for _ in 0 ..< morph_count {
		name := read_sjis(r, 20)
		count := read_count(r, 16)
		kind := read_u8(r)
		if kind == 0 {
			base = make([]u32, count, context.temp_allocator)
			for &b in base {
				b = u32(read_i32(r))
				take(r, 12)
				if int(b) >= vertex_count {
					return "MMD: the PMD base morph moves a vertex the model does not have"
				}
			}
			continue
		}
		morph := Morph {
			name     = name,
			kind     = .Vertex,
			count    = count,
			vertices = make([]u32, count),
			offsets  = make([][3]f32, count),
		}
		for j in 0 ..< count {
			k := read_i32(r)
			if k < 0 || k >= len(base) {
				return "MMD: a PMD morph indexes past its base morph"
			}
			morph.vertices[j] = base[k]
			morph.offsets[j] = to_right(read_vec3(r))
		}
		append(&morphs, morph)
		if r.bad {
			break
		}
	}
	m.morphs = morphs[:]
	return ""
}

@(private)
PI :: 3.14159265358979323846

// A texture path as written, Windows separators turned.
@(private)
texture_path :: proc(path: string) -> string {
	p, _ := strings.replace_all(path, `\`, "/")
	return p
}

@(private)
bone_name :: proc(i: int) -> string {
	return strings.concatenate({"bone_", int_text(i)})
}

@(private)
material_name :: proc(i: int) -> string {
	return strings.concatenate({"material_", int_text(i)})
}

@(private)
int_text :: proc(value: int) -> string {
	buffer: [24]byte
	n := len(buffer)
	v := value
	for {
		n -= 1
		buffer[n] = byte('0' + v % 10)
		v /= 10
		if v == 0 {
			break
		}
	}
	return strings.clone(string(buffer[n:]))
}

// Every index the model holds in range, skin weights summing to one.
@(private)
check_model :: proc(m: ^Model, skin: Raw_Skin) -> string {
	n := len(m.bones)
	valid :: proc(i, n: int, optional := true) -> bool {
		return i >= (optional ? -1 : 0) && i < n
	}
	for b, i in m.bones {
		if !valid(b.parent, n) || b.parent == i || !valid(b.append_parent, n) || !valid(b.ik_target, n) {
			return "MMD: a bone names a parent, append or IK bone the model does not have"
		}
		for link in b.ik_links {
			if !valid(link.bone, n, false) {
				return "MMD: an IK link names a bone the model does not have"
			}
		}
	}
	vertex_count := len(m.mesh.positions)
	for i in m.mesh.indices {
		if int(i) >= vertex_count {
			return "MMD: a triangle names a vertex the model does not have"
		}
	}
	for &w, v in m.mesh.weights {
		sum: f32
		for k in 0 ..< 4 {
			if w[k] > 0 && !valid(int(skin[v][k]), n, false) {
				return "MMD: a vertex is skinned to a bone the model does not have"
			}
			// Some exporters write negative BDEF4 weights; linear skinning
			// cannot use them.
			if w[k] < 0 || skin[v][k] < 0 {
				w[k] = 0
			}
			sum += w[k]
		}
		if sum > 0 {
			w /= sum
		} else {
			// Weightless: rigid on its first bone.
			w = {1, 0, 0, 0}
			if !valid(int(skin[v][0]), n, false) {
				skin[v][0] = 0
			}
		}
	}
	for morph in m.morphs {
		for g in morph.groups {
			if !valid(g.morph, len(m.morphs), false) {
				return "MMD: a group morph names a morph the model does not have"
			}
		}
	}
	return ""
}

// MMD addresses bones by index, so names may repeat: later ones get _2, _3...
@(private)
unique_names :: proc(bones: []Bone) {
	used := make(map[string]bool, len(bones), context.temp_allocator)
	for b in bones {
		used[b.name] = true
	}
	seen := make(map[string]bool, len(bones), context.temp_allocator)
	for &b in bones {
		if !seen[b.name] {
			seen[b.name] = true
			continue
		}
		for suffix := 2;; suffix += 1 {
			name := strings.concatenate({b.name, "_", int_text(suffix)})
			if !used[name] {
				used[name] = true
				seen[name] = true
				b.name = name
				break
			}
		}
	}
}

// Puts parents before their children (a PMX may list a child first),
// renumbering every bone index the model holds, and fills the mesh's joints.
@(private)
order_parents_first :: proc(m: ^Model, skin: Raw_Skin) -> string {
	n := len(m.bones)
	remap := make([]int, n, context.temp_allocator)
	ordered := true
	for b, i in m.bones {
		ordered &&= b.parent < i
		remap[i] = i
	}
	if !ordered {
		children := make([][dynamic]int, n, context.temp_allocator)
		roots := make([dynamic]int, context.temp_allocator)
		for b, i in m.bones {
			if b.parent < 0 {
				append(&roots, i)
			} else {
				children[b.parent].allocator = context.temp_allocator
				append(&children[b.parent], i)
			}
		}
		order := make([dynamic]int, 0, n, context.temp_allocator)
		stack := make([dynamic]int, context.temp_allocator)
		#reverse for root in roots {
			append(&stack, root)
		}
		for len(stack) > 0 {
			b := pop(&stack)
			append(&order, b)
			#reverse for c in children[b] {
				append(&stack, c)
			}
		}
		if len(order) != n {
			return "MMD: the bone hierarchy has a cycle"
		}
		for old, new in order {
			remap[old] = new
		}
		bones := make([]Bone, n)
		for old, new in order {
			bones[new] = m.bones[old]
		}
		re :: proc(remap: []int, i: int) -> int {
			return i < 0 ? i : remap[i]
		}
		for &b in bones {
			b.parent = re(remap, b.parent)
			b.append_parent = re(remap, b.append_parent)
			b.ik_target = re(remap, b.ik_target)
			for &link in b.ik_links {
				link.bone = re(remap, link.bone)
			}
		}
		for morph in m.morphs {
			for &o in morph.bones {
				o.bone = re(remap, o.bone)
			}
		}
		m.bones = bones
	}
	m.mesh.joints = make([][4]u16, len(skin))
	for s, v in skin {
		for k in 0 ..< 4 {
			if s[k] >= 0 && m.mesh.weights[v][k] > 0 {
				m.mesh.joints[v][k] = u16(remap[s[k]])
			}
		}
	}
	return ""
}

// MMD writes and mixes colours as they are seen; a material's are linear.
@(private = "file")
linear_color :: proc(c: [4]f32) -> [4]f32 {
	out := c
	for k in 0 ..< 3 {
		v := c[k]
		out[k] = v <= 0.04045 ? max(v, 0) / 12.92 : math.pow((v + 0.055) / 1.055, 2.4)
	}
	return out
}
