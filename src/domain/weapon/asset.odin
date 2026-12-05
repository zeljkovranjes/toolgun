package weapon

Source_Kind :: enum u8 {
	Fbx,
	Gltf,
	Vmdl,
	Synthetic,
}

Source_Attachment :: struct {
	name:  string,
	bone:  string,
	local: XForm,
}

// A camera object kept as a bone: the local axes it looks along and holds up.
Source_Camera :: struct {
	forward: Vec3,
	up:      Vec3,
	fov:     f32,
}

// Everything known about a weapon, in s&box model space (inches, Z up).
Weapon_Asset :: struct {
	name:         string,
	kind:         Source_Kind,
	source_path:  string,
	// A static prop has one root bone.
	skeleton:     Skeleton,
	mesh:         Tri_Mesh,
	clips:        []Clip,
	attachments:  []Source_Attachment,
	camera_views: map[string]Source_Camera,
	notes:        [dynamic]string,
}

find_clip :: proc(a: ^Weapon_Asset, name: string) -> ^Clip {
	for &c in a.clips {
		if equal_fold(c.name, name) {
			return &c
		}
	}
	return nil
}

// A bone's world transform at a clip frame (rest when clip is nil).
bone_world :: proc(a: ^Weapon_Asset, bone: int, clip: ^Clip = nil, f := 0) -> XForm {
	if clip == nil || frame_count(clip^) == 0 {
		return a.skeleton.rest_world[bone]
	}
	locals := frame(clip^, f)
	chain := make([dynamic]int, 0, 16, context.temp_allocator)
	for b := bone; b >= 0; b = a.skeleton.bones[b].parent {
		append(&chain, b)
	}
	world := XFORM_IDENTITY
	for i := len(chain) - 1; i >= 0; i -= 1 {
		world = compose(world, locals[chain[i]])
	}
	return world
}

@(private = "file")
copy_asset :: proc(a: ^Weapon_Asset, skeleton: Skeleton, mesh: Tri_Mesh, clips: []Clip, attachments: []Source_Attachment, allocator := context.allocator) -> Weapon_Asset {
	out := Weapon_Asset {
		name         = a.name,
		kind         = a.kind,
		source_path  = a.source_path,
		skeleton     = skeleton,
		mesh         = mesh,
		clips        = clips,
		attachments  = attachments,
		camera_views = a.camera_views,
		notes        = make([dynamic]string, allocator),
	}
	append(&out.notes, ..a.notes[:])
	return out
}

@(private = "file")
skeleton_mapped :: proc(a: ^Weapon_Asset, root_xf: proc(x: XForm, data: rawptr) -> XForm, child_xf: proc(x: XForm, data: rawptr) -> XForm, data: rawptr, allocator := context.allocator) -> (Skeleton, []int) {
	defs := make([]Bone_Def, len(a.skeleton.bones), context.temp_allocator)
	for b, i in a.skeleton.bones {
		parent := b.parent < 0 ? "" : a.skeleton.bones[b.parent].name
		x := b.parent < 0 ? root_xf(b.rest, data) : (child_xf != nil ? child_xf(b.rest, data) : b.rest)
		defs[i] = {b.name, parent, x}
	}
	s, _ := skeleton_create(defs, allocator)
	m := make([]int, len(a.skeleton.bones), allocator)
	for b, i in a.skeleton.bones {
		m[i] = index_of(s, b.name)
	}
	return s, m
}

@(private = "file")
Rot_Scale :: struct {
	rot:   Quat,
	scale: f32,
}

// A copy rotated about the origin and scaled: mesh, skeleton roots and clip
// root tracks move together.
asset_transformed :: proc(a: ^Weapon_Asset, rotation_in: Quat, scale: f32, allocator := context.allocator) -> Weapon_Asset {
	context.allocator = allocator
	rs := Rot_Scale{q_normalize(rotation_in), scale}
	root_xf :: proc(x: XForm, data: rawptr) -> XForm {
		r := (^Rot_Scale)(data)
		return {rotate(r.rot, x.pos) * r.scale, q_normalize(q_mul(r.rot, x.rot))}
	}
	child_xf :: proc(x: XForm, data: rawptr) -> XForm {
		r := (^Rot_Scale)(data)
		return {x.pos * r.scale, x.rot}
	}
	skeleton, mapping := skeleton_mapped(a, root_xf, child_xf, &rs)
	n := len(skeleton.bones)
	clips := make([]Clip, len(a.clips))
	for c, k in a.clips {
		out := c
		out.bones = n
		frames := frame_count(c)
		out.frames = make([]XForm, frames * n)
		for f in 0 ..< frames {
			src := frame(c, f)
			for i in 0 ..< min(len(src), len(mapping)) {
				x := a.skeleton.bones[i].parent < 0 ? root_xf(src[i], &rs) : child_xf(src[i], &rs)
				out.frames[f * n + mapping[i]] = x
			}
		}
		clips[k] = out
	}
	positions := make([]Vec3, len(a.mesh.positions))
	for p, i in a.mesh.positions {
		positions[i] = rotate(rs.rot, p) * scale
	}
	bones := make([]i32, len(a.mesh.vertex_bone))
	for b, i in a.mesh.vertex_bone {
		bones[i] = b >= 0 ? i32(mapping[b]) : b
	}
	rots := make([]Quat, len(positions), context.temp_allocator)
	for &r in rots {
		r = rs.rot
	}
	mesh := mesh_with_vertices(a.mesh, positions, bones, rots)
	mesh.joints = remap_joints(a.mesh.joints, mapping)
	attachments := make([]Source_Attachment, len(a.attachments))
	for at, i in a.attachments {
		attachments[i] = {at.name, at.bone, {at.local.pos * scale, at.local.rot}}
	}
	return copy_asset(a, skeleton, mesh, clips, attachments)
}

@(private)
remap_joints :: proc(joints: [][4]i32, mapping: []int, allocator := context.allocator) -> [][4]i32 {
	if joints == nil {
		return nil
	}
	out := make([][4]i32, len(joints), allocator)
	for j, i in joints {
		for k in 0 ..< 4 {
			out[i][k] = j[k] >= 0 && int(j[k]) < len(mapping) ? i32(mapping[j[k]]) : j[k]
		}
	}
	return out
}

// A copy whose rest pose is a clip frame; every vertex follows its dominant
// bone rigidly.
asset_with_reference_pose :: proc(a: ^Weapon_Asset, clip: ^Clip, f := 0, allocator := context.allocator) -> Weapon_Asset {
	context.allocator = allocator
	if frame_count(clip^) == 0 {
		return a^
	}
	locals := frame(clip^, f)
	defs := make([]Bone_Def, len(a.skeleton.bones), context.temp_allocator)
	for b, i in a.skeleton.bones {
		local := i < len(locals) && q_length_sq(locals[i].rot) > 0.5 ? locals[i] : b.rest
		defs[i] = {b.name, b.parent < 0 ? "" : a.skeleton.bones[b.parent].name, local}
	}
	skeleton, _ := skeleton_create(defs)
	n := len(a.skeleton.bones)
	mapping := make([]int, n)
	delta := make([]XForm, n, context.temp_allocator)
	for b, i in a.skeleton.bones {
		mapping[i] = index_of(skeleton, b.name)
		delta[i] = compose(skeleton.rest_world[mapping[i]], inverse(a.skeleton.rest_world[i]))
	}
	positions := make([]Vec3, len(a.mesh.positions))
	rots := make([]Quat, len(positions), context.temp_allocator)
	bones := make([]i32, len(positions))
	for p, v in a.mesh.positions {
		bone := int(a.mesh.vertex_bone[v])
		if bone >= 0 && bone < n {
			positions[v] = transform_point(delta[bone], p)
			rots[v] = delta[bone].rot
			bones[v] = i32(mapping[bone])
		} else {
			positions[v] = p
			rots[v] = QUAT_IDENTITY
			bones[v] = a.mesh.vertex_bone[v]
		}
	}
	mesh := mesh_with_vertices(a.mesh, positions, bones, rots)
	mesh.joints = remap_joints(a.mesh.joints, mapping)
	return copy_asset(a, skeleton, mesh, a.clips, a.attachments)
}

// A copy moved rigidly: mesh, skeleton roots and clip root tracks.
asset_moved :: proc(a: ^Weapon_Asset, move: XForm, allocator := context.allocator) -> Weapon_Asset {
	context.allocator = allocator
	mv := move
	root_xf :: proc(x: XForm, data: rawptr) -> XForm {
		return compose((^XForm)(data)^, x)
	}
	skeleton, mapping := skeleton_mapped(a, root_xf, nil, &mv)
	n := len(skeleton.bones)
	clips := make([]Clip, len(a.clips))
	for c, k in a.clips {
		out := c
		out.bones = n
		frames := frame_count(c)
		out.frames = make([]XForm, frames * n)
		for f in 0 ..< frames {
			src := frame(c, f)
			for i in 0 ..< min(len(src), len(mapping)) {
				out.frames[f * n + mapping[i]] = a.skeleton.bones[i].parent < 0 ? compose(mv, src[i]) : src[i]
			}
		}
		clips[k] = out
	}
	r := q_normalize(move.rot)
	positions := make([]Vec3, len(a.mesh.positions))
	rots := make([]Quat, len(positions), context.temp_allocator)
	for p, i in a.mesh.positions {
		positions[i] = transform_point(move, p)
		rots[i] = r
	}
	bones := make([]i32, len(a.mesh.vertex_bone))
	for b, i in a.mesh.vertex_bone {
		bones[i] = b >= 0 ? i32(mapping[b]) : b
	}
	mesh := mesh_with_vertices(a.mesh, positions, bones, rots)
	mesh.joints = remap_joints(a.mesh.joints, mapping)
	return copy_asset(a, skeleton, mesh, clips, a.attachments)
}

// Triangles whose dominant bone is the bone or (with children) under it.
triangles_of_bone :: proc(a: ^Weapon_Asset, bone: int, include_children := true, allocator := context.temp_allocator) -> []int {
	set := make([]bool, len(a.skeleton.bones), context.temp_allocator)
	set[bone] = true
	if include_children {
		for b, i in a.skeleton.bones {
			if b.parent >= 0 && set[b.parent] {
				set[i] = true
			}
		}
	}
	out := make([dynamic]int, allocator)
	for t in 0 ..< triangle_count(a.mesh) {
		tb := triangle_bone(a.mesh, t)
		if tb >= 0 && tb < len(set) && set[tb] {
			append(&out, t)
		}
	}
	return out[:]
}
