package main

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem/virtual"
import "core:slice"
import "core:strings"

import sdl "vendor:sdl3"

import "../domain"
import "../presenters"
import "../usecases"
import clay "../vendor/clay"
import "raster"

// The retargeter's preview: a rig's textured mesh and skeleton, posed at rest
// or at a clip's frame, drawn with an orthographic camera. The mesh is skinned
// on the CPU once per pose and drawn by a software rasterizer (raster) with a
// depth buffer, into an image the window's renderer shows; the skeleton is
// drawn over it. A still frame is drawn once, supersampled; while the pose or
// the camera moves, at the screen's resolution.

View_Angle :: enum {
	Front,
	Side,
	Free,
}

Camera :: struct {
	angle:      View_Angle,
	// The free view's turn about the rig's up axis and its tilt, in radians.
	yaw:        f32,
	pitch:      f32,
	zoom:       f32,
	show_mesh:  bool,
	show_bones: bool,
	// Retarget Guard's skin contact deformer on the target (preview only).
	skin_contact: bool,
	// A press on the preview: an orbit once it moves, a click on a bone if not.
	dragging:   bool,
	moved:      bool,
	press:      [2]f32,
	last:       [2]f32,
	hover:      int,
	// A bone the camera centres on by name (a close-up of the head); "" for the body.
	focus:      string,
}

CAMERA_DEFAULT :: Camera {
	angle      = .Front,
	yaw        = 0.6,
	pitch      = 0.25,
	zoom       = 1,
	show_mesh  = true,
	show_bones = true,
	hover      = -1,
}

// A rig's preview buffers, sized once when the rig is shown, in one arena.
Rig_View :: struct {
	arena:        virtual.Arena,
	source:       ^usecases.Retarget_Source,
	// The source's meshes, or a stand-in body for a file without any.
	meshes:       []domain.Mesh,
	stand_in:     bool,
	rest_inverse: []matrix[4, 4]f32,
	local:        []domain.Transform,
	world:        []matrix[4, 4]f32,
	skin:         []matrix[4, 4]f32,
	// Joint positions at rest and in the pose, and on screen as last drawn.
	rest_joints:  [][3]f32,
	joints:       [][3]f32,
	screen:       [][2]f32,
	// Whether some vertex follows each bone (every bone for a stand-in body
	// or meshes without skin): helpers and IK targets do not, and are drawn
	// only when they play a role or the bone picker points at them.
	weighted:     []bool,
	// Every mesh's vertices one after another: at rest, and posed.
	rest_positions: [][3]f32,
	rest_normals: [][3]f32,
	positions:    [][3]f32,
	normals:      [][3]f32,
	uvs:          [][2]f32,
	// Each vertex's colour from its material, before light; whether its
	// material shows both faces (its normal then turns to the viewer).
	tints:        [][4]f32,
	two_sided:    []bool,
	triangles:    [][3]i32,
	// Each triangle's material in materials; the last is the plain one for
	// parts without a material.
	triangle_material: []u16,
	materials:    []raster.Material,
	textures:     []raster.Texture,
	// Each vertex on screen with its depth, and lit, for the rasterizer.
	projected:    [][3]f32,
	lit:          [][4]f32,
	// Whether positions hold a pose other than rest, and which.
	posed:        bool,
	pose_clip:    ^Job,
	pose_trims:   int,
	pose_time:    f32,
	// Bumped whenever positions change, so a still frame is drawn once.
	pose_version: int,
	// The frame the rig stands in and its size, in skeleton units: at rest,
	// or in its first clip's first frame when its rest does not stand.
	up:           [3]f32,
	forward:      [3]f32,
	left:         [3]f32,
	center:       [3]f32,
	// Each joint where that frame was measured, to follow the hips from.
	frame_joints: [][3]f32,
	// Where the camera looks: the centre, carried along with the hips.
	look:         [3]f32,
	ground:       f32,
	height:       f32,
	half:         [2]f32,
	// The clip (its job and trims) the size above was measured over; nil
	// while it is the rest's or the standing frame's.
	framed_clip:  ^Job,
	framed_trims: int,
	// Landings in the framed clip, in time order. A paused frame or a seek
	// needs only the events in its short exposure, not another pose history.
	plants:       [dynamic]domain.Foot_Plant,
	// The skin contact deformer, and whether positions hold its result.
	contact:      Skin_Contact,
	pose_contact: bool,
}

Preview_Draw :: struct {
	rig: ^Retarget_Rig,
}

// Sizes a rig's buffers, computes its rest pose and makes its textures.
view_build :: proc(view: ^Rig_View, source: ^usecases.Retarget_Source) {
	virtual.arena_free_all(&view.arena)
	context.allocator = virtual.arena_allocator(&view.arena)
	view.source = source
	view.pose_clip, view.posed = nil, false
	view.plants = nil
	view.contact = {}
	view.pose_version += 1
	bones := source.skeleton.bones
	n := len(bones)
	view.local = make([]domain.Transform, n)
	view.world = make([]matrix[4, 4]f32, n)
	view.skin = make([]matrix[4, 4]f32, n)
	view.rest_inverse = make([]matrix[4, 4]f32, n)
	view.joints = make([][3]f32, n)
	view.rest_joints = make([][3]f32, n)
	view.screen = make([][2]f32, n)
	for bone, i in bones {
		view.local[i] = bone.rest
	}
	pose_world(view, bones)
	for m, i in view.world {
		view.rest_inverse[i] = linalg.matrix4_inverse_f32(m)
	}
	copy(view.rest_joints, view.joints)
	view.frame_joints = view.rest_joints

	view.meshes, view.stand_in = source.meshes, false
	vertex_count := 0
	for mesh in source.meshes {
		vertex_count += len(mesh.positions)
	}
	if vertex_count == 0 && n > 1 {
		view.meshes, view.stand_in = stand_in_body(source.skeleton, view.rest_joints, stand_in_bones(source^)), true
	}
	view.weighted = make([]bool, n)
	skinned := false
	for mesh in view.meshes {
		if view.stand_in || len(mesh.joints) != len(mesh.positions) || len(mesh.weights) != len(mesh.positions) {
			continue
		}
		for joints, v in mesh.joints {
			for j, k in joints {
				if mesh.weights[v][k] > 0 && int(j) < n {
					view.weighted[j], skinned = true, true
				}
			}
		}
	}
	if !skinned {
		slice.fill(view.weighted, true)
	}
	vertex_count = 0
	triangle_count := 0
	for mesh in view.meshes {
		vertex_count += len(mesh.positions)
		triangle_count += len(mesh.indices) / 3
	}
	view.rest_positions = make([][3]f32, vertex_count)
	view.rest_normals = make([][3]f32, vertex_count)
	view.positions = make([][3]f32, vertex_count)
	view.normals = make([][3]f32, vertex_count)
	view.uvs = make([][2]f32, vertex_count)
	view.tints = make([][4]f32, vertex_count)
	view.two_sided = make([]bool, vertex_count)
	view.projected = make([][3]f32, vertex_count)
	view.lit = make([][4]f32, vertex_count)
	view.triangles = make([][3]i32, triangle_count)
	view.triangle_material = make([]u16, triangle_count)

	// The materials as the rasterizer draws them, and a plain one last.
	view.textures = make([]raster.Texture, len(source.images))
	for image, i in source.images {
		view.textures[i] = raster.texture_make(image.pixels, image.width, image.height)
	}
	plain := len(source.materials)
	view.materials = make([]raster.Material, plain + 1)
	for m, i in source.materials {
		out := &view.materials[i]
		if m.texture >= 0 && m.texture < len(view.textures) && len(view.textures[m.texture].levels) > 0 {
			out.texture = &view.textures[m.texture]
		}
		#partial switch m.alpha {
		case .Mask:
			out.blend, out.cutoff = .Mask, m.alpha_cutoff
		case .Blend:
			out.blend = .Blend
		}
		out.two_sided = m.double_sided
	}

	base, tri := 0, 0
	for mesh in view.meshes {
		count := len(mesh.positions)
		copy(view.rest_positions[base:], mesh.positions)
		if len(mesh.uvs) == count {
			copy(view.uvs[base:], mesh.uvs)
		}
		for &tint in view.tints[base:][:count] {
			tint = {-1, -1, -1, 1}
		}
		if len(mesh.normals) == count {
			copy(view.rest_normals[base:], mesh.normals)
		} else {
			smooth_normals(view.rest_positions[base:][:count], mesh.indices, view.rest_normals[base:][:count])
		}
		// Faces wound against their normals (a mirrored export) turn round,
		// so culling keeps the outside.
		flip := len(mesh.normals) == count && wound_inside_out(mesh)
		parts := mesh.parts
		whole := [1]domain.Mesh_Part{{first = 0, count = len(mesh.indices), material = -1}}
		if len(parts) == 0 {
			parts = whole[:]
		}
		for part in parts {
			material := plain
			tint := [4]f32{-1, -1, -1, 1}
			two_sided := false
			if part.material >= 0 && part.material < plain {
				material = part.material
				tint = source.materials[material].base_color
				two_sided = source.materials[material].double_sided
			}
			last := min(part.first + part.count, len(mesh.indices))
			for i := part.first; i + 2 < last; i += 3 {
				corners := [3]i32{i32(base) + i32(mesh.indices[i]), i32(base) + i32(mesh.indices[i + 1]), i32(base) + i32(mesh.indices[i + 2])}
				if int(max(corners[0], corners[1], corners[2])) >= base + count {
					continue
				}
				if flip {
					corners[1], corners[2] = corners[2], corners[1]
				}
				view.triangles[tri] = corners
				view.triangle_material[tri] = u16(material)
				for c in corners {
					view.tints[c] = tint
					view.two_sided[c] = two_sided
				}
				tri += 1
			}
		}
		base += count
	}
	view.triangles = view.triangles[:tri]
	view.triangle_material = view.triangle_material[:tri]
	copy(view.positions, view.rest_positions)
	copy(view.normals, view.rest_normals)
	// A screenshot's --plain on: light untextured skin, so contacts and
	// penetrations show.
	if shot.plain {
		for &m in view.materials {
			m.texture = nil
		}
		for &t in view.tints {
			t = {0.85, 0.78, 0.7, 1}
		}
	}
}

// Whether most of a mesh's faces are wound clockwise against the normals its
// file gives, by area.
@(private = "file")
wound_inside_out :: proc(mesh: domain.Mesh) -> bool {
	agree: f32
	for i := 0; i + 2 < len(mesh.indices); i += 3 {
		a, b, c := mesh.indices[i], mesh.indices[i + 1], mesh.indices[i + 2]
		if int(max(a, b, c)) >= len(mesh.positions) {
			continue
		}
		face := linalg.cross(mesh.positions[b] - mesh.positions[a], mesh.positions[c] - mesh.positions[a])
		agree += linalg.dot(face, mesh.normals[a] + mesh.normals[b] + mesh.normals[c])
	}
	return agree < 0
}

// The bones a stand-in body shows, each by the line from its parent. A
// humanoid's are those that lead to a role or hang from one (finger tips, a held
// weapon), below the bone they all hang from: the line down to a root on the
// floor and the targets of hand and foot IK are no part of a body, not those that
// hang from a hand either. Of any other creature it is every bone.
@(private = "file")
stand_in_bones :: proc(source: usecases.Retarget_Source) -> []bool {
	bones := source.skeleton.bones
	body := make([]bool, len(bones), context.temp_allocator)
	mapping, _ := domain.detect_mapping(source.skeleton, nil)
	if usecases.retarget_profile(source, mapping, context.temp_allocator).kind != .Humanoid {
		slice.fill(body, true)
		return body
	}
	// How many of the roles' bones each bone has at or under it, and whether it
	// is at or under one. Parents come before their children.
	roles := make([]int, len(bones), context.temp_allocator)
	under := make([]bool, len(bones), context.temp_allocator)
	total := 0
	for bone in mapping.bones {
		if bone >= 0 && !under[bone] {
			roles[bone], under[bone] = 1, true
			total += 1
		}
	}
	if total == 0 {
		slice.fill(body, true)
		return body
	}
	#reverse for bone, i in bones {
		if bone.parent >= 0 {
			roles[bone.parent] += roles[i]
		}
	}
	for bone, i in bones {
		hangs := bone.parent >= 0 && under[bone.parent] && (roles[i] > 0 || !ik_named(bone.name))
		under[i] ||= hangs
		body[i] = hangs || roles[i] > 0 && roles[i] < total
	}
	return body
}

// Whether a word of a bone's name says it is for IK: hand_R_to_L_ikrule.
@(private = "file")
ik_named :: proc(name: string) -> bool {
	rest := strings.to_lower(name, context.temp_allocator)
	for word in strings.split_multi_iterate(&rest, {"_", "-", ".", ":", " "}) {
		if word == "ik" || word == "ikrule" {
			return true
		}
	}
	return false
}

// A body for a file with a skeleton and no mesh (a BVH, a clip exported
// without its skin): a capsule along each bone, moving rigidly with it, as
// thick as the bone is long within limits set by the skeleton's size. Bones
// that are not in body get none.
@(private = "file")
stand_in_body :: proc(skeleton: domain.Skeleton, joints: [][3]f32, body: []bool) -> []domain.Mesh {
	SIDES :: 8
	lo, hi := joints[0], joints[0]
	for p in joints {
		lo, hi = linalg.min(lo, p), linalg.max(hi, p)
	}
	size := max(linalg.length(hi - lo), 1e-3)
	segments := 0
	for bone, i in skeleton.bones {
		if bone.parent >= 0 && body[i] && linalg.length(joints[i] - joints[bone.parent]) > size * 0.004 {
			segments += 1
		}
	}
	mesh := domain.Mesh {
		name      = "stand-in body",
		positions = make([][3]f32, segments * (SIDES * 2 + 2)),
		normals   = make([][3]f32, segments * (SIDES * 2 + 2)),
		joints    = make([][4]u16, segments * (SIDES * 2 + 2)),
		weights   = make([][4]f32, segments * (SIDES * 2 + 2)),
		indices   = make([]u32, segments * SIDES * 4 * 3),
	}
	v, k := 0, 0
	for bone, i in skeleton.bones {
		if bone.parent < 0 || !body[i] {
			continue
		}
		a, b := joints[bone.parent], joints[i]
		axis := b - a
		length := linalg.length(axis)
		if length <= size * 0.004 {
			continue
		}
		axis /= length
		radius := clamp(length * 0.16, size * 0.008, size * 0.035)
		side := linalg.normalize(linalg.cross(axis, abs(axis.y) < 0.9 ? [3]f32{0, 1, 0} : [3]f32{1, 0, 0}))
		other := linalg.cross(axis, side)
		first := v
		for end in 0 ..< 2 {
			at := end == 0 ? a : b
			for s in 0 ..< SIDES {
				angle := f32(s) / SIDES * math.TAU
				out := side * math.cos(angle) + other * math.sin(angle)
				mesh.positions[v] = at + out * radius
				mesh.normals[v] = out
				v += 1
			}
		}
		// Rounded ends: a point a radius beyond each joint.
		mesh.positions[v], mesh.normals[v] = a - axis * radius, -axis
		mesh.positions[v + 1], mesh.normals[v + 1] = b + axis * radius, axis
		tip_a, tip_b := u32(v), u32(v + 1)
		v += 2
		for j in first ..< v {
			mesh.joints[j], mesh.weights[j] = {u16(bone.parent), 0, 0, 0}, {1, 0, 0, 0}
		}
		for s in 0 ..< SIDES {
			p0, p1 := u32(first + s), u32(first + (s + 1) % SIDES)
			q0, q1 := p0 + SIDES, p1 + SIDES
			// Counter-clockwise seen from outside.
			faces := [4][3]u32{{p0, p1, q1}, {p0, q1, q0}, {tip_a, p1, p0}, {tip_b, q0, q1}}
			for f in faces {
				mesh.indices[k], mesh.indices[k + 1], mesh.indices[k + 2] = f[0], f[1], f[2]
				k += 3
			}
		}
	}
	meshes := make([]domain.Mesh, 1)
	meshes[0] = mesh
	return meshes
}

// Normals for a mesh whose file has none: each vertex the sum of its
// triangles' area-weighted normals.
@(private = "file")
smooth_normals :: proc(positions: [][3]f32, indices: []u32, normals: [][3]f32) {
	for i := 0; i + 2 < len(indices); i += 3 {
		a, b, c := indices[i], indices[i + 1], indices[i + 2]
		if int(max(a, b, c)) >= len(positions) {
			continue
		}
		n := linalg.cross(positions[b] - positions[a], positions[c] - positions[a])
		normals[a] += n
		normals[b] += n
		normals[c] += n
	}
	for &n in normals {
		n = linalg.normalize0(n)
	}
}

// The frame a rig stands in, from its body profile (or its up axis when the
// profile has none), and its size in that frame: at rest, or for a rig whose
// rest does not stand (LaFAN1's lies along a line), in its first clip's first
// frame, the pose the profile was read from.
view_frame :: proc(view: ^Rig_View, source: ^usecases.Retarget_Source, profile: domain.Body_Profile) {
	view.up, view.forward, view.left = profile.up, profile.forward, profile.left
	if linalg.length2(view.up) < 0.5 || linalg.length2(view.forward) < 0.5 {
		switch source.skeleton.up_axis {
		case .Y:
			view.up, view.forward, view.left = {0, 1, 0}, {0, 0, 1}, {1, 0, 0}
		case .Z:
			view.up, view.forward, view.left = {0, 0, 1}, {1, 0, 0}, {0, 1, 0}
		case .X:
			view.up, view.forward, view.left = {1, 0, 0}, {0, 0, 1}, {0, 1, 0}
		}
	}
	// The camera's frame turns, never mirrors: its left is up × forward even
	// when the profile's left is the other way (a mirrored rig).
	view.left = linalg.normalize0(linalg.cross(view.up, view.forward))
	view.frame_joints = view.rest_joints
	standing := len(source.standing.bones) == len(source.skeleton.bones) && len(view.rest_joints) > 0
	if standing {
		worlds := make([]matrix[4, 4]f32, len(source.standing.bones), context.temp_allocator)
		view.frame_joints = make([][3]f32, len(worlds), virtual.arena_allocator(&view.arena))
		for bone, i in source.standing.bones {
			t := bone.rest
			worlds[i] = linalg.matrix4_from_trs_f32(t.translation, t.rotation, t.scale)
			if bone.parent >= 0 {
				worlds[i] = worlds[bone.parent] * worlds[i]
			}
			view.frame_joints[i] = worlds[i][3].xyz
		}
	}
	lo := [3]f32{max(f32), max(f32), max(f32)}
	hi := -lo
	extend :: proc(view: ^Rig_View, p: [3]f32, lo, hi: ^[3]f32) {
		q := [3]f32{linalg.dot(p, view.left), linalg.dot(p, view.up), linalg.dot(p, view.forward)}
		lo^ = linalg.min(lo^, q)
		hi^ = linalg.max(hi^, q)
	}
	for p in view.frame_joints {
		extend(view, p, &lo, &hi)
	}
	if standing {
		// Joints only: leave room for the flesh around them.
		pad := (hi.y - lo.y) * 0.06
		lo -= pad
		hi += pad
	} else {
		for p in view.rest_positions {
			extend(view, p, &lo, &hi)
		}
	}
	if lo.x > hi.x {
		lo, hi = {-1, -1, -1}, {1, 1, 1}
	}
	mid := (lo + hi) / 2
	view.center = view.left * mid.x + view.up * mid.y + view.forward * mid.z
	view.ground = lo.y - mid.y
	view.height = max(hi.y - lo.y, 1e-3)
	view.half = {max((hi.x - lo.x) / 2, 1e-3), max((hi.z - lo.z) / 2, 1e-3)}
	// The pose shown without a clip may be that frame.
	view.posed, view.pose_clip = true, nil
	view.framed_clip, view.framed_trims = nil, 0
	clear(&view.plants)
}

@(private)
pose_world :: proc(view: ^Rig_View, bones: []domain.Bone) {
	for bone, i in bones {
		t := view.local[i]
		m := linalg.matrix4_from_trs_f32(t.translation, t.rotation, t.scale)
		if bone.parent >= 0 {
			m = view.world[bone.parent] * m
		}
		view.world[i] = m
		view.joints[i] = m[3].xyz
	}
}

// Poses a rig at a clip's time, or without one at rest (or, when its rest
// does not stand, in the pose its frame was measured in), and skins its mesh
// when the pose changed.
@(private)
view_pose :: proc(rig: ^Retarget_Rig) {
	view := &rig.view
	source := view.source
	if source == nil {
		return
	}
	bones := source.skeleton.bones
	clip, trims := shown_clip(rig)
	if clip == nil || clip.bone_count != len(bones) || clip.frames == 0 {
		if !view.posed && view.pose_clip == nil {
			return
		}
		if view.framed_clip != nil {
			view_frame(view, source, rig.profile)
		}
		view.posed, view.pose_clip = false, nil
		view.pose_version += 1
		standing := len(source.standing.bones) == len(bones)
		for bone, i in (standing ? source.standing.bones : bones) {
			view.local[i] = bone.rest
		}
		apply_adjustments(rig)
		pose_world(view, bones)
		if standing || rig == &app.retarget.rigs[.Target] && len(app.retarget.adjust.changes) > 0 {
			view_skin(view)
		} else {
			copy(view.positions, view.rest_positions)
			copy(view.normals, view.rest_normals)
		}
		return
	}
	duration := clip_duration(clip)
	// Only playback wraps. A scrub to the right edge holds the last pose.
	rig.time = rig.playing && duration > 0 ? math.mod(rig.time, duration) : clamp(rig.time, 0, duration)
	made_by := clip_job_of(rig)
	if view.framed_clip != made_by || view.framed_trims != trims {
		lowest := frame_clip(view, bones, clip^, max(rig.mapping.bones[.Hips], 0))
		context.allocator = virtual.arena_allocator(&view.arena)
		domain.foot_plants(source.skeleton, clip^, rig.mapping, rig.profile, view.frame_joints, lowest, &view.plants)
		view.framed_clip, view.framed_trims = made_by, trims
	}
	contact := app.retarget.camera.skin_contact && rig == &app.retarget.rigs[.Target]
	if view.posed && view.pose_clip == made_by && view.pose_trims == trims && view.pose_time == rig.time && view.pose_contact == contact {
		return
	}
	view.posed, view.pose_clip, view.pose_trims, view.pose_time, view.pose_contact = true, made_by, trims, rig.time, contact
	view.pose_version += 1
	domain.clip_pose(clip^, rig.time, view.local)
	// A mirrored variant has already had its corrections baked before
	// reflection. The ordinary path touches only the joints being edited.
	if trims == 0 {
		apply_adjustments(rig)
	}
	pose_world(view, bones)
	view_skin(view)
	if contact {
		skin_contact_apply(rig)
	}
}

// Sizes the view to the joints over a clip, the hips' travel across the
// ground taken out as the camera follows it: a clip whose root sits far from
// the rest (a BVH's hips at their height, the rest's at the origin) stays in
// view. The floor keeps the rest's gap between the lowest joint and the sole.
// With seen, only those bones count: one that holds no skin may stay behind.
@(private)
frame_clip :: proc(view: ^Rig_View, bones: []domain.Bone, clip: domain.Clip, hips: int, seen: []bool = nil) -> (lowest: f32) {
	lo := [3]f32{max(f32), max(f32), max(f32)}
	hi := -lo
	hips_ok := hips >= 0 && hips < len(view.frame_joints)
	frames := clip.frames
	step := max(1, frames / 240)
	// Exact keys, including the end of a long take even between sample steps.
	for f := 0; ; f = min(f + step, frames - 1) {
		base := f * clip.bone_count
		for &t, i in view.local {
			t = {clip.translations[base + i], clip.rotations[base + i], clip.scales[base + i]}
		}
		pose_world(view, bones)
		shift: [3]f32
		if hips_ok {
			d := view.joints[hips] - view.frame_joints[hips]
			shift = d - view.up * linalg.dot(d, view.up)
		}
		for p, i in view.joints {
			if seen != nil && !seen[i] {
				continue
			}
			q := p - shift
			v := [3]f32{linalg.dot(q, view.left), linalg.dot(q, view.up), linalg.dot(q, view.forward)}
			lo, hi = linalg.min(lo, v), linalg.max(hi, v)
		}
		if f == frames - 1 {
			break
		}
	}
	lowest = lo.y
	if lo.x > hi.x {
		return
	}
	// Below the lowest joint as far as the rest's flesh reaches below its own.
	sole: f32
	if len(view.rest_positions) > 0 {
		lowest_joint, lowest_skin := max(f32), max(f32)
		for p, i in view.rest_joints {
			if seen != nil && !seen[i] {
				continue
			}
			lowest_joint = min(lowest_joint, linalg.dot(p, view.up))
		}
		for p in view.rest_positions {
			lowest_skin = min(lowest_skin, linalg.dot(p, view.up))
		}
		sole = max(lowest_joint - lowest_skin, 0)
	}
	pad := (hi.y - lo.y) * 0.06
	floor := lo.y - sole
	lo -= pad
	hi += pad
	lo.y = min(lo.y, floor)
	mid := (lo + hi) / 2
	view.center = view.left * mid.x + view.up * mid.y + view.forward * mid.z
	view.ground = floor - mid.y
	view.height = max(hi.y - lo.y, 1e-3)
	view.half = {max((hi.x - lo.x) / 2, 1e-3), max((hi.z - lo.z) / 2, 1e-3)}
	return
}

// Skins the meshes by the posed bones.
@(private)
view_skin :: proc(view: ^Rig_View) {
	for m, i in view.world {
		view.skin[i] = m * view.rest_inverse[i]
	}
	base := 0
	for mesh in view.meshes {
		count := len(mesh.positions)
		if len(mesh.joints) != count || len(mesh.weights) != count {
			copy(view.positions[base:], view.rest_positions[base:][:count])
			copy(view.normals[base:], view.rest_normals[base:][:count])
			base += count
			continue
		}
		for v in 0 ..< count {
			p := view.rest_positions[base + v]
			n := view.rest_normals[base + v]
			sum_p, sum_n: [3]f32
			total: f32
			for k in 0 ..< 4 {
				w := mesh.weights[v][k]
				j := int(mesh.joints[v][k])
				if w <= 0 || j >= len(view.skin) {
					continue
				}
				m := view.skin[j]
				sum_p += w * (m * [4]f32{p.x, p.y, p.z, 1}).xyz
				sum_n += w * (m * [4]f32{n.x, n.y, n.z, 0}).xyz
				total += w
			}
			if total > 0 {
				view.positions[base + v] = sum_p / total
				view.normals[base + v] = linalg.normalize0(sum_n)
			} else {
				view.positions[base + v] = p
				view.normals[base + v] = n
			}
		}
		base += count
	}
}

// A rig's previewed clip as the export writes it, with its trims and cuts
// and, when the source clip is mirrored, its mirror (the target's preview
// mirrored on the target), rebuilt when any of that changes; version tells one
// build from the next (0 for the clip as read).
@(private = "file")
Shown_Clip :: struct {
	arena:   virtual.Arena,
	ready:   bool,
	from:    ^Job,
	edits:   [dynamic]domain.Frame_Range,
	mirror:  bool,
	mapping: int,
	adjustment_revision: int,
	clip:    domain.Clip,
	version: int,
}

@(private = "file")
shown: [Retarget_Side]Shown_Clip

retarget_preview_release :: proc() {
	for side in Retarget_Side {
		view_release_textures(&app.retarget.rigs[side].view)
		virtual.arena_destroy(&shown[side].arena)
	}
	shown = {}
	canvases = {}
	canvas = &canvases[.Source]
	toolbar_narrow = false
}

shown_clip :: proc(rig: ^Retarget_Rig) -> (clip: ^domain.Clip, version: int) {
	s := &app.retarget
	target := rig == &s.rigs[.Target]
	if !target && rig != &s.rigs[.Source] {
		return rig_clip(rig), 0
	}
	// The target plays the source's clip retargeted onto it, already trimmed;
	// the clip editor shows both untrimmed.
	clip = target ? target_clip() : rig_clip(rig)
	edits := clip_edits(s.rigs[.Source].clip)
	if clip == nil || edits == nil {
		return clip, 0
	}
	trims := target || clip_editor_shown() ? nil : edits.done[:]
	if len(trims) == 0 && !edits.mirror {
		return clip, 0
	}
	t := &shown[target ? .Target : .Source]
	from := target ? target_job() : rig.clip_job
	revision := target ? s.adjust.revision : 0
	if t.from != from || !slice.equal(t.edits[:], trims) || t.mirror != edits.mirror || (edits.mirror && t.mapping != rig.version) || t.adjustment_revision != revision {
		if t.ready {
			virtual.arena_free_all(&t.arena)
		} else {
			_ = virtual.arena_init_growing(&t.arena)
			t.ready = true
		}
		allocator := virtual.arena_allocator(&t.arena)
		t.clip = clip^
		for range in trims {
			if out, ok := domain.trim_clip(t.clip, range, allocator); ok {
				t.clip = out
			}
		}
		if source := rig_source(rig); edits.mirror && source != nil && t.clip.bone_count == len(source.skeleton.bones) {
			if target && len(s.adjust.changes) > 0 {
				t.clip.rotations = make([]quaternion128, len(clip.rotations), allocator)
				copy(t.clip.rotations, clip.rotations)
				for edit in s.adjust.changes {
					domain.adjust_clip(source.skeleton, t.clip, {edit.turn})
				}
			}
			twins, plane := domain.mirror_twins(source.skeleton, rig.mapping, rig.profile, allocator)
			t.clip = domain.mirror_clip(source.skeleton, t.clip, twins, plane, allocator)
		}
		t.from, t.mirror, t.mapping = from, edits.mirror, rig.version
		t.adjustment_revision = revision
		clear(&t.edits)
		append(&t.edits, ..trims)
		t.version += 1
	}
	return &t.clip, t.version
}

// The job whose clip a rig shows: the retargeted preview's for the target
// (the clip editor's own while it is open).
@(private = "file")
clip_job_of :: proc(rig: ^Retarget_Rig) -> ^Job {
	return rig == &app.retarget.rigs[.Target] ? target_job() : rig.clip_job
}

@(private = "file")
target_job :: proc() -> ^Job {
	return clip_editor_shown() ? clip_editor_target() : app.retarget.preview_shown
}

// The retargeted clip the target plays, or nil.
@(private = "file")
target_clip :: proc() -> ^domain.Clip {
	job := target_job()
	return job_done(job) && job.ok ? &job.clip : nil
}

clip_duration :: proc(clip: ^domain.Clip) -> f32 {
	return clip.fps > 0 ? f32(clip.frames) / clip.fps : 0
}

// Frees what the window's renderer holds for a rig's preview.
view_release_textures :: proc(view: ^Rig_View) {
	c := &canvases[view == &app.retarget.rigs[.Target].view ? .Target : .Source]
	if c.texture != nil {
		sdl.DestroyTexture(c.texture)
		c.texture = nil
	}
	c.shown = {}
}

// The camera's axes in the rig's space: right, up and towards the viewer.
@(private)
camera_rows :: proc(view: ^Rig_View, camera: Camera) -> (rows: [3][3]f32) {
	yaw, pitch: f32
	switch camera.angle {
	case .Front:
	case .Side:
		yaw = math.PI / 2
	case .Free:
		yaw, pitch = camera.yaw, camera.pitch
	}
	right := math.cos(yaw) * view.left - math.sin(yaw) * view.forward
	toward := math.sin(yaw) * view.left + math.cos(yaw) * view.forward
	up := math.cos(pitch) * view.up - math.sin(pitch) * toward
	toward = math.sin(pitch) * view.up + math.cos(pitch) * toward
	return {right, up, toward}
}

// Where the camera puts the rig's centre on screen, and its pixels per unit.
@(private)
camera_fit :: proc(view: ^Rig_View, camera: Camera, box: clay.BoundingBox) -> (origin: [2]f32, scale: f32) {
	across: f32
	switch camera.angle {
	case .Front:
		across = view.half.x
	case .Side:
		across = view.half.y
	case .Free:
		across = math.sqrt(view.half.x * view.half.x + view.half.y * view.half.y)
	}
	scale = min(box.height * 0.86 / view.height, box.width * 0.45 / across) * camera.zoom
	return {box.x + box.width / 2, box.y + box.height / 2}, scale
}

@(private)
project :: proc(rows: [3][3]f32, origin: [2]f32, scale: f32, center, p: [3]f32) -> (screen: [2]f32, depth: f32) {
	d := p - center
	return {origin.x + linalg.dot(rows[0], d) * scale, origin.y - linalg.dot(rows[1], d) * scale}, linalg.dot(rows[2], d)
}

// The centre column: preview toolbar, the preview (one rig, or source and
// target side by side), its legend and the clip's timeline.
retarget_center :: proc() {
	work_viewport()
	s := &app.retarget
	t := ui.theme
	camera := &s.camera
	both := extras_side_by_side()
	if clay.UI()({layout = {sizing = {grow(), grow()}, childGap = pxu(SPACE_1), layoutDirection = .TopToBottom}}) {
		// The toolbar on one row, or on two when the column is narrower than
		// it (as last laid out): the view toggles go to the second.
		toolbar := clay.ID("retarget-toolbar")
		narrow := false
		if data := clay.GetElementData(toolbar); data.found && data.boundingBox.width > 0 {
			narrow = toolbar_width(both) > data.boundingBox.width
		}
		if narrow != toolbar_narrow {
			toolbar_narrow = narrow
			windows[.Retarget].again = true
		}
		if clay.UI(toolbar)({layout = {sizing = {grow(), fit()}, padding = pad(SPACE_2, SPACE_1), childGap = pxu(SPACE_1), layoutDirection = .TopToBottom}, backgroundColor = t.header}) {
			if row() {
				extras_layout_switch()
				if !both && (ui.hide_tree || stock_picker_shown()) {
					side := int(s.side)
					if segmented("retarget-preview-side", PREVIEW_SIDES[:], &side) {
						s.side = Retarget_Side(side)
						s.selected_role, s.picker_role = -1, -1
					}
				}
				angle := int(camera.angle)
				if segmented("retarget-angle", PREVIEW_ANGLES[:], &angle) {
					camera.angle = View_Angle(angle)
				}
				if !narrow {
					view_toggles(camera)
				}
			}
			if narrow {
				if row() {
					view_toggles(camera)
				}
			}
		}

		// Side by side, the pane under the pointer takes the input and is the
		// side the mapping table shows.
		sides := both ? []Retarget_Side{.Source, .Target} : []Retarget_Side{s.side}
		if both && !camera.dragging && !s.adjust.drag.active && hovered(clay.ID("retarget-canvas", u32(Retarget_Side.Target))) {
			s.side = .Target
		} else if both && !camera.dragging && !s.adjust.drag.active && hovered(clay.ID("retarget-canvas", u32(Retarget_Side.Source))) {
			s.side = .Source
		}
		// The clip editor draws the preview while it is open.
		editing := clip_editor_shown()
		if clay.UI()({layout = {sizing = {grow(), grow()}, childGap = pxu(SPACE_2)}}) {
			for side in sides {
				rig := &s.rigs[side]
				canvas := clay.ID("retarget-canvas", u32(side))
				draw: ^Custom_Draw
				if !editing {
					if side == s.side {
						preview_input(rig, canvas)
					}
					view_pose(rig)
					draw = new(Custom_Draw, context.temp_allocator)
					draw^ = Preview_Draw{rig}
				}
				if clay.UI(clay.ID("retarget-viewport", u32(side)))({
					layout = {sizing = {grow(), grow()}, childAlignment = {x = .Center, y = .Center}},
					backgroundColor = t.viewport,
					border = action_focus(both && side == s.side),
					clip = {horizontal = true, vertical = true},
				}) {
					if clay.UI(canvas)({layout = {sizing = {grow(), grow()}}, custom = {customData = draw}}) {
						if side == s.side {
							preview_overlay(rig)
						}
						if both {
							if clay.UI()({layout = {sizing = {fit(), fit()}, padding = pad(SPACE_2, SPACE_1)}, floating = {attachTo = .Parent, attachment = {element = .LeftTop, parent = .LeftTop}, offset = {px(SPACE_2), px(SPACE_2)}}}) {
								label(side == .Source ? "Source" : "Target", t.text_muted, SIZE_SMALL, .Semibold, .None)
							}
						}
					}
				}
			}
		}
		if clay.UI()({layout = {sizing = {grow(), fit()}, padding = pad(SPACE_2, SPACE_1), layoutDirection = .TopToBottom, childGap = pxu(SPACE_1)}, backgroundColor = t.surface}) {
			if colorblind {
				preview_legend()
			}
			timeline(both ? &s.rigs[.Source] : &s.rigs[s.side])
		}
	}
}

@(private)
PREVIEW_SIDES := [?]string{"Source", "Target"}
@(private)
PREVIEW_ANGLES := [?]string{"Front", "Side", "Orbit"}

// Whether the toolbar took two rows when last laid out.
@(private = "file")
toolbar_narrow: bool

// The preview toolbar's width on one row.
@(private = "file")
toolbar_width :: proc(both: bool) -> f32 {
	gap := px(SPACE_2)
	small := pxu(SIZE_SMALL)
	width := segmented_width(PREVIEW_LAYOUTS[:]) + gap * 3 + segmented_width(PREVIEW_ANGLES[:])
	if !both && (ui.hide_tree || stock_picker_shown()) {
		width += gap + segmented_width(PREVIEW_SIDES[:])
	}
	// Three checkboxes and their labels, the spacer and Reset view.
	width += 6 * gap + 3 * px(16) + text_width("Mesh", .Regular, small) + text_width("Bones", .Regular, small) + text_width("Skin contact", .Regular, small)
	width += 2 * gap + text_width("Reset view", .Regular, small)
	return math.ceil(width)
}

// Show the mesh and bones, the target's skin pressed in where it touches
// itself (Retarget Guard's Layer 2, preview only), and reset the camera.
@(private = "file")
view_toggles :: proc(camera: ^Camera) {
	t := ui.theme
	_ = checkbox("retarget-show-mesh", &camera.show_mesh)
	label("Mesh", t.text, SIZE_SMALL, wrap = .None)
	_ = checkbox("retarget-show-bones", &camera.show_bones)
	label("Bones", t.text, SIZE_SMALL, wrap = .None)
	_ = checkbox("retarget-skin-contact", &camera.skin_contact)
	label("Skin contact", t.text, SIZE_SMALL, wrap = .None)
	if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
	if link("retarget-reset-view", "Reset view", size = SIZE_SMALL) {
		hide := camera^
		camera^ = CAMERA_DEFAULT
		camera.show_mesh, camera.show_bones, camera.skin_contact = hide.show_mesh, hide.show_bones, hide.skin_contact
	}
}

// Orbit by dragging, zoom with the wheel, and a click on a bone: it takes the
// role selected in the mapping table, or selects its own role.
@(private = "file")
preview_input :: proc(rig: ^Retarget_Rig, canvas: clay.ElementId) {
	s := &app.retarget
	camera := &s.camera
	over := hovered(canvas)
	if rig == &s.rigs[.Target] && adjustment_input(rig, over) {
		camera.hover = -1
		return
	}
	camera_input(camera, over)
	// The bone under the pointer, from where the last frame drew the joints.
	camera.hover = -1
	if over && camera.show_bones && rig.view.source != nil && !camera.moved {
		best := px(10) * px(10)
		for p, i in rig.view.screen {
			d := linalg.length2(p - ui.pointer)
			if d < best && bone_shown(rig, i) {
				best, camera.hover = d, i
			}
		}
	}
	if ui.released && camera.dragging {
		// A bone clicked: one of a patch-matching pair being added, the role
		// selected in the mapping table, or a selection of its own role.
		if !camera.moved && camera.hover >= 0 && !patch_preview_click(s.side, camera.hover) {
			if adjusting_bones() && s.side == .Target {
				retarget_tree_select(&rig.tree, camera.hover)
			} else if s.selected_role >= 0 {
				rig_assign(rig, domain.Role(s.selected_role), camera.hover)
			} else if role := rig.role_of[camera.hover]; role >= 0 {
				s.selected_role = role
				s.tab = .Mapping
			}
		}
		camera.dragging, camera.moved = false, false
	}
}

// Orbit by dragging and zoom with the wheel over a preview; the release is
// the caller's, which may take it as a click.
camera_input :: proc(camera: ^Camera, over: bool) {
	if over && ui.wheel.y != 0 {
		camera.zoom = clamp(camera.zoom * math.pow(1.15, ui.wheel.y), 0.2, 8)
		ui.wheel = {}
	}
	if ui.pressed && over {
		camera.dragging, camera.moved = true, false
		camera.press, camera.last = ui.pointer, ui.pointer
	}
	if camera.dragging && ui.down {
		if linalg.length(ui.pointer - camera.press) > px(4) && !camera.moved {
			camera.moved = true
			// An orbit starts from the angle shown.
			switch camera.angle {
			case .Front:
				camera.yaw, camera.pitch = 0, 0
			case .Side:
				camera.yaw, camera.pitch = math.PI / 2, 0
			case .Free:
			}
			camera.angle = .Free
		}
		if camera.moved {
			d := ui.pointer - camera.last
			camera.yaw += d.x * 0.01
			camera.pitch = clamp(camera.pitch + d.y * 0.01, -1.45, 1.45)
		}
		camera.last = ui.pointer
	}
}

// What shows over the preview: why it is empty, and the bone under the pointer.
@(private = "file")
preview_overlay :: proc(rig: ^Retarget_Rig) {
	s := &app.retarget
	t := ui.theme
	source := rig.view.source
	if rig_source(rig) == nil {
		text := s.side == .Source ? "Open a source rig or clip to preview it." : "Choose a target armature to preview it."
		if rig.loading != nil {
			text = "Reading…"
		}
		if clay.UI()({layout = {sizing = {fit(), fit()}}, floating = {attachTo = .Parent, attachment = {element = .CenterCenter, parent = .CenterCenter}}}) {
			muted(text)
		}
		return
	}
	hint := patch_preview_hint()
	if hint == "" && s.selected_role >= 0 {
		hint = fmt.tprintf("Click a bone to make it %s", presenters.role_label(domain.Role(s.selected_role)))
	}
	if hint != "" {
		if clay.UI()({
			layout = {sizing = {fit(), fit()}, padding = pad(SPACE_2, SPACE_1)},
			floating = {attachTo = .Parent, attachment = {element = .CenterTop, parent = .CenterTop}, offset = {0, px(SPACE_2)}},
			backgroundColor = t.raised,
			cornerRadius = clay.CornerRadiusAll(px(CORNER)),
			border = {color = t.border, width = clay.BorderOutside(1)},
		}) {
			label(hint, t.text, SIZE_SMALL, wrap = .None)
		}
	}
	if hover := s.camera.hover; hover >= 0 && hover < len(source.skeleton.bones) {
		if clay.UI()({
			layout = {sizing = {fit(), fit()}, padding = pad(SPACE_2, SPACE_1), layoutDirection = .TopToBottom},
			floating = {attachTo = .Root, offset = ui.pointer + {px(14), px(10)}, zIndex = 30, pointerCaptureMode = .Passthrough},
			backgroundColor = t.raised,
			cornerRadius = clay.CornerRadiusAll(px(CORNER)),
			border = {color = t.border_strong, width = clay.BorderOutside(1)},
		}) {
			label(source.skeleton.bones[hover].name, t.text, SIZE_SMALL, .Mono, .None)
			if role := rig.role_of[hover]; role >= 0 {
				label(presenters.role_label(domain.Role(role)), t.bones[presenters.role_group(domain.Role(role))], SIZE_SMALL, .Semibold, .None)
			} else {
				label("No role", t.text_muted, SIZE_SMALL, wrap = .None)
			}
		}
	}
}

@(private = "file")
preview_legend :: proc() {
	t := ui.theme
	if row(SPACE_3) {
		for name, group in presenters.ROLE_GROUP_NAMES {
			if group == .Extra {
				continue
			}
			if row(SPACE_1) {
				swatch(t.bones[group], 8)
				label(name, t.text_muted, SIZE_SMALL, wrap = .None)
			}
		}
		if row(SPACE_1) {
			swatch(t.bone, 8)
			label("No role", t.text_muted, SIZE_SMALL, wrap = .None)
		}
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		label("Drag to orbit · wheel to zoom", t.text_muted, SIZE_SMALL, wrap = .None)
	}
}

// Play and scrub the clip shown: the source's clip, or the target's rest pose
// until retargeted motion comes; at a speed, a frame at a time if asked. The
// clip editor trims, cuts and splits it.
@(private = "file")
timeline :: proc(rig: ^Retarget_Rig) {
	s := &app.retarget
	t := ui.theme
	if rig == &s.rigs[.Target] {
		target_timeline(rig)
		return
	}
	source := rig_source(rig)
	if source == nil || len(source.clips) == 0 {
		if source != nil {
			if row() {
				muted("This file has no clips: the source shows its rest pose.", SIZE_SMALL)
			}
		}
		return
	}
	clip, _ := shown_clip(rig)
	edits := clip_edits(rig.clip)
	if row() {
		if button("retarget-play", rig.playing ? "Pause" : "Play", enabled = clip != nil) {
			rig.playing = !rig.playing
		}
		if clip == nil {
			muted(rig.clip_job != nil && !job_done(rig.clip_job) ? "Loading the clip…" : "The clip could not be read.", SIZE_SMALL)
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		} else {
			duration := clip_duration(clip)
			fraction := duration > 0 ? clamp(rig.time / duration, 0, 1) : 0
			if f, scrubbed := scrubber("retarget-scrub", fraction, extras_marker_fractions(clip.frames)); scrubbed {
				rig.time = f * duration
				rig.playing = false
			}
			frame := clip.fps > 0 ? min(int(rig.time * clip.fps), clip.frames - 1) : 0
			label(fmt.tprintf("%d / %d", frame + 1, clip.frames), t.text_muted, SIZE_SMALL, .Mono, .None)
		}
		// E opens the clip editor too, unless a field (here or in a column
		// laid out after this one) is being typed in.
		if button("retarget-edit-clip", "Edit clip…", enabled = clip != nil) || clip != nil && !ui.text_field && !ui.text_input && key_pressed(sdl.K_E) {
			clip_editor_start(rig.clip)
		}
	}
	if row() {
		extras_play_controls(clip)
	}
	if row() {
		label(source.clips[max(rig.clip, 0)].name, t.text, SIZE_SMALL, .Mono, .None)
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		if edits != nil && len(edits.done) > 0 {
			muted(presenters.trims_text(edits.done[:]), SIZE_SMALL)
		} else {
			muted("Edit clip… (E) trims, cuts and splits it.", SIZE_SMALL)
		}
	}
}

// Each run of set flags as a bar over its frames' share of a bar width wide.
@(private = "file")
hit_runs :: proc(hit: []bool, width: f32, color: clay.Color, height: f32) {
	frames := len(hit)
	for f := 0; f < frames; {
		if !hit[f] {
			f += 1
			continue
		}
		first := f
		for f < frames && hit[f] {
			f += 1
		}
		x := f32(first) / f32(frames) * width
		w := max(f32(f - first) / f32(frames) * width, 2)
		if clay.UI()({
			layout = {sizing = {clay.SizingFixed(w), fixed(height)}},
			floating = {attachTo = .Parent, offset = {x, 0}, attachment = {element = .LeftCenter, parent = .LeftCenter}, zIndex = 1},
			backgroundColor = color,
		}) {}
	}
}

// A bar that sets a fraction by clicking or dragging on it; marks (fractions)
// tick it; hit_before and hit_after (a flag per frame) light the frames that
// penetrate before steps 3-5 (faint) and after them (strong).
scrubber :: proc(id: string, fraction: f32, marks: []f32 = nil, hit_before: []bool = nil, hit_after: []bool = nil) -> (value: f32, changed: bool) {
	t := ui.theme
	eid := clay.ID(id)
	if ui.pressed && hovered(eid) {
		ui.scrubber_drag = true
	}
	if !ui.down {
		ui.scrubber_drag = false
	}
	value = fraction
	// The bar's width in the last frame, for the marks on it.
	width: f32
	if data := clay.GetElementData(eid); data.found {
		width = data.boundingBox.width
	}
	if ui.scrubber_drag {
		if data := clay.GetElementData(eid); data.found && data.boundingBox.width > 0 {
			value = clamp((ui.pointer.x - data.boundingBox.x) / data.boundingBox.width, 0, 1)
			changed = true
		}
	}
	if clay.UI(eid)({layout = {sizing = {grow(), fixed(CONTROL_HEIGHT)}, childAlignment = {y = .Center}}}) {
		if clay.UI()({layout = {sizing = {grow(), fixed(4)}}, backgroundColor = t.border, cornerRadius = clay.CornerRadiusAll(px(2))}) {
			hit_runs(hit_before, width, {t.error.r, t.error.g, t.error.b, 70}, 10)
			hit_runs(hit_after, width, t.error, 14)
			for m in marks {
				if clay.UI()({
					layout = {sizing = {fixed(2), fixed(16)}},
					floating = {attachTo = .Parent, offset = {m * width - 1, 0}, attachment = {element = .LeftCenter, parent = .LeftCenter}, zIndex = 2},
					backgroundColor = t.warning,
				}) {}
			}
			if clay.UI()({layout = {sizing = {clay.SizingPercent(value), grow()}}, backgroundColor = t.accent, cornerRadius = clay.CornerRadiusAll(px(2))}) {
				if clay.UI()({
					layout = {sizing = {fixed(12), fixed(12)}},
					floating = {attachTo = .Parent, attachment = {element = .CenterCenter, parent = .RightCenter}},
					backgroundColor = t.accent,
					cornerRadius = clay.CornerRadiusAll(px(6)),
					border = {color = t.surface, width = clay.BorderOutside(2)},
				}) {}
			}
		}
	}
	return
}

// Draws a rig into the preview's box: the floor, the mesh, then the skeleton
// over it.
preview_draw :: proc(box: clay.BoundingBox, d: Preview_Draw) {
	rig := d.rig
	view := &rig.view
	// Each rig draws into its own image, so both can show side by side.
	canvas = &canvases[rig == &app.retarget.rigs[.Target] ? .Target : .Source]
	if view.source == nil || box.width <= 0 || box.height <= 0 {
		return
	}
	s := &app.retarget
	t := ui.theme
	camera := s.camera
	rows := camera_rows(view, camera)
	origin, scale := camera_fit(view, camera, box)

	// The camera follows the hips across the ground, so a clip that travels
	// stays in view while the floor slides under it.
	view.look = view.center
	focused := false
	if camera.focus != "" {
		if bone := domain.find_bone(view.source.skeleton, camera.focus); bone >= 0 && bone < len(view.joints) {
			view.look, focused = view.joints[bone], true
		}
	}
	if !focused {
		hips := max(rig.mapping.bones[.Hips], 0)
		if hips < len(view.joints) && hips < len(view.frame_joints) {
			d := view.joints[hips] - view.frame_joints[hips]
			view.look += d - view.up * linalg.dot(d, view.up)
		}
	}

	draw_floor(view, rows, origin, scale, to_fcolor(t.floor))
	if show_footfalls {
		draw_foot_pulses(view, rows, origin, scale, rig.profile.height)
	}
	if camera.show_mesh && len(view.triangles) > 0 {
		draw_mesh(view, rows, origin, scale, box, t.mesh)
	}
	for p, i in view.joints {
		view.screen[i], _ = project(rows, origin, scale, view.look, p)
	}
	if camera.show_bones {
		draw_skeleton(rig, view)
	}
	if rig == &s.rigs[.Target] {
		draw_adjustment(rig, rows)
	}
	studio_axes(box, rows)
	studio_mesh_stats(box, len(view.triangles), extras_side_by_side() ? px(20) : 0)
}

// A grid on the ground, its lines fixed to the ground as the camera follows.
@(private)
draw_floor :: proc(view: ^Rig_View, rows: [3][3]f32, origin: [2]f32, scale: f32, color: sdl.FColor) {
	LINES :: 8
	reach := max(view.height * 0.6, max(view.half.x, view.half.y) * 1.4)
	spacing := reach * 2 / LINES
	moved := view.look - view.center
	snap :: proc(v, step: f32) -> f32 {
		return math.round(v / step) * step
	}
	ground := view.center + view.up * view.ground + view.left * snap(linalg.dot(moved, view.left), spacing) + view.forward * snap(linalg.dot(moved, view.forward), spacing)
	for i in 0 ..= LINES {
		f := (f32(i) / LINES * 2 - 1) * reach
		a, _ := project(rows, origin, scale, view.look, ground + view.left * f - view.forward * reach)
		b, _ := project(rows, origin, scale, view.look, ground + view.left * f + view.forward * reach)
		stroke(a, b, 1, color)
		a, _ = project(rows, origin, scale, view.look, ground + view.forward * f - view.left * reach)
		b, _ = project(rows, origin, scale, view.look, ground + view.forward * f + view.left * reach)
		stroke(a, b, 1, color)
	}
}

@(private)
LIGHT_DIRECTION :: [3]f32{-0.36, 0.56, 0.74}

// The image a rig's mesh is drawn into, and what it shows, so a still frame
// is drawn once more supersampled and then kept.
@(private = "file")
Canvas :: struct {
	target:      raster.Target,
	texture:     ^sdl.Texture,
	// The texture's size, and pixels per screen pixel along each side.
	width:       int,
	height:      int,
	supersample: int,
	shown:       Studio_Key,
}

// One image per rig, the one drawn into now, and the threads that draw them.
@(private = "file")
canvases: [Retarget_Side]Canvas

@(private = "file")
canvas: ^Canvas = &canvases[.Source]

// All tools can share the pool: rendering finishes before another window
// draws. Its threads and scratch arrays must outlive the first preview.
@(private)
raster_pool: struct {
	pool:    raster.Pool,
	started: bool,
}

shared_raster_start :: proc() {
	if !raster_pool.started {
		context = windows[.Main].ctx
		raster.pool_init(&raster_pool.pool)
		raster_pool.started = true
	}
}

// Pixels a still frame may take when supersampled; larger frames draw at
// the screen's resolution.
@(private = "file")
SUPERSAMPLE_LIMIT :: 8_000_000

@(private = "file")
draw_mesh :: proc(view: ^Rig_View, rows: [3][3]f32, origin: [2]f32, scale: f32, box: clay.BoundingBox, plain: clay.Color) {
	key := studio_key(view, rows, origin, scale, box)
	width, height := int(math.ceil(box.width)), int(math.ceil(box.height))
	same := key == canvas.shown && canvas.texture != nil && canvas.target.graphite == ui.graphite
	supersample := 1
	if same {
		if canvas.supersample == 1 && width * height * 4 <= SUPERSAMPLE_LIMIT {
			// Still since the last frame: draw it once more, smoother.
			supersample = 2
		} else {
			show_canvas(box)
			return
		}
	} else {
		// Moving: come back next frame to draw the still one.
		windows[.Retarget].again = true
	}
	render_mesh(view, rows, origin, scale, box, plain, supersample)
	canvas.shown, canvas.supersample = key, supersample
	show_canvas(box)
}

@(private = "file")
show_canvas :: proc(box: clay.BoundingBox) {
	if canvas.texture == nil {
		return
	}
	ss := f32(canvas.supersample)
	destination := sdl.FRect{box.x, box.y, f32(canvas.width) / ss, f32(canvas.height) / ss}
	_ = sdl.RenderTexture(ui.renderer, canvas.texture, nil, &destination)
}

// Lights and projects the posed mesh, rasterizes it at a supersampling and
// hands the image to the window's renderer.
@(private = "file")
render_mesh :: proc(view: ^Rig_View, rows: [3][3]f32, origin: [2]f32, scale: f32, box: clay.BoundingBox, plain: clay.Color, supersample: int) {
	shared_raster_start()
	ss := f32(supersample)
	width, height := int(math.ceil(box.width)) * supersample, int(math.ceil(box.height)) * supersample
	if width != canvas.width || height != canvas.height || canvas.texture == nil {
		if canvas.texture != nil {
			sdl.DestroyTexture(canvas.texture)
		}
		canvas.texture = sdl.CreateTexture(ui.renderer, .RGBA32, .STREAMING, i32(width), i32(height))
		if canvas.texture == nil {
			return
		}
		_ = sdl.SetTextureBlendMode(canvas.texture, sdl.BLENDMODE_BLEND_PREMULTIPLIED)
		_ = sdl.SetTextureScaleMode(canvas.texture, .LINEAR)
		delete(canvas.target.color)
		delete(canvas.target.depth)
		canvas.width, canvas.height = width, height
		canvas.target = {
			width  = width,
			height = height,
			color  = make([]u32, width * height),
			depth  = make([]f32, width * height),
		}
	}

	default_tint := [4]f32{srgb_to_linear(plain.r / 255), srgb_to_linear(plain.g / 255), srgb_to_linear(plain.b / 255), 1}
	canvas.target.wire = ui.wireframe ? 0.6 * ss * ui.scale : 0
	canvas.target.graphite = ui.graphite
	// Positions in the image's pixels: the screen's, less the box's corner,
	// times the supersampling.
	corner := [2]f32{box.x, box.y}
	for p, i in view.positions {
		screen, depth := project(rows, origin, scale, view.look, p)
		screen = (screen - corner) * ss
		view.projected[i] = {screen.x, screen.y, depth}
		n := view.normals[i]
		facing := [3]f32{linalg.dot(rows[0], n), linalg.dot(rows[1], n), linalg.dot(rows[2], n)}
		if view.two_sided[i] && facing.z < 0 {
			// The back of a two-sided surface is lit as its front.
			facing = -facing
		}
		tint := view.tints[i]
		if tint.r < 0 {
			tint = default_tint
		}
		if ui.graphite {
			tint = {0.14, 0.165, 0.205, tint.a}
		}
		view.lit[i] = studio_light(facing, tint)
	}
	mesh := raster.Mesh {
		screen    = view.projected,
		uv        = view.uvs,
		color     = view.lit,
		triangles = view.triangles,
		material  = view.triangle_material,
		materials = view.materials,
	}
	raster.draw(&raster_pool.pool, canvas.target, mesh)
	_ = sdl.UpdateTexture(canvas.texture, nil, raw_data(canvas.target.color), i32(width * 4))
}

// Whether the skeleton shows a bone: one with a role or skin, or the one the
// bone picker points at.
@(private = "file")
bone_shown :: proc(rig: ^Retarget_Rig, bone: int) -> bool {
	s := &app.retarget
	if rig.role_of[bone] >= 0 || bone < len(rig.view.weighted) && rig.view.weighted[bone] {
		return true
	}
	return rig == &s.rigs[s.side] && (bone == s.picker_bone || bone == retarget_tree_selected())
}

@(private = "file")
draw_skeleton :: proc(rig: ^Retarget_Rig, view: ^Rig_View) {
	s := &app.retarget
	t := ui.theme
	bones := view.source.skeleton.bones
	selected := -1
	if s.selected_role >= 0 {
		selected = rig.mapping.bones[domain.Role(s.selected_role)]
	}
	if i := retarget_tree_selected(); rig == &s.rigs[s.side] && i >= 0 {
		selected = i
	}
	// Bones without a role (twist bones, a hand's attachment) stay faint, so
	// the mapped skeleton reads first.
	color_of :: proc(rig: ^Retarget_Rig, bone: int) -> sdl.FColor {
		if bone >= 0 && bone < len(rig.role_of) && rig.role_of[bone] >= 0 {
			return to_fcolor(ui.theme.bones[presenters.role_group(domain.Role(rig.role_of[bone]))])
		}
		faint := to_fcolor(ui.theme.bone)
		faint.a = 0.45
		return faint
	}
	for i in 0 ..< len(bones) {
		if !bone_shown(rig, i) {
			continue
		}
		// From the nearest shown ancestor: a helper between two bones does
		// not break the line, and none leads out to a hidden one.
		parent := bones[i].parent
		for parent >= 0 && !bone_shown(rig, parent) {
			parent = bones[parent].parent
		}
		if parent < 0 {
			continue
		}
		// A segment is the parent's bone when both ends have roles; one to a
		// bone without a role stays faint.
		if parent == selected || i == selected || rig.role_of[parent] >= 0 && rig.role_of[i] >= 0 {
			studio_bone(view.screen[parent], view.screen[i], color_of(rig, parent), parent == selected || i == selected)
		} else {
			stroke(view.screen[parent], view.screen[i], max(1, px(1)), color_of(rig, -1))
		}
	}
	// The role selected or hovered in the mapping table shows on both rigs;
	// the bone under the pointer, and on the other rig the bone of its role.
	hover := -1
	shown_side: Retarget_Side = rig == &s.rigs[.Target] ? .Target : .Source
	switch {
	case s.hover_role >= 0:
		hover = rig.mapping.bones[domain.Role(s.hover_role)]
	case shown_side == s.side:
		hover = s.camera.hover
	case:
		hover = domain.partner_bone(s.rigs[s.side].mapping, rig.mapping, s.camera.hover)
	}
	for p, i in view.screen {
		if !bone_shown(rig, i) {
			continue
		}
		r := rig.role_of[i] >= 0 ? px(3) : px(2)
		disc(p, r, color_of(rig, i))
		if i == selected || i == hover || i == s.picker_bone && shown_side == s.side {
			ring(p, px(7), max(1.5, px(2)), to_fcolor(i == selected ? t.focus : t.text))
		}
	}
}

// A line of a width.
@(private)
stroke :: proc(a, b: [2]f32, width: f32, color: sdl.FColor) {
	d := b - a
	length := linalg.length(d)
	if length < 0.01 {
		return
	}
	n := [2]f32{-d.y, d.x} / length * width / 2
	vertices := [4]sdl.Vertex{{sdl.FPoint(a + n), color, {}}, {sdl.FPoint(b + n), color, {}}, {sdl.FPoint(b - n), color, {}}, {sdl.FPoint(a - n), color, {}}}
	indices := [6]i32{0, 1, 2, 0, 2, 3}
	_ = sdl.RenderGeometry(ui.renderer, nil, &vertices[0], 4, &indices[0], 6)
}

@(private = "file")
CIRCLE :: [?][2]f32 {
	{1, 0}, {0.8660254, 0.5}, {0.5, 0.8660254}, {0, 1}, {-0.5, 0.8660254}, {-0.8660254, 0.5},
	{-1, 0}, {-0.8660254, -0.5}, {-0.5, -0.8660254}, {0, -1}, {0.5, -0.8660254}, {0.8660254, -0.5},
}
@(private = "file")
SIDES :: len(CIRCLE)

@(private)
disc :: proc(c: [2]f32, r: f32, color: sdl.FColor) {
	vertices: [SIDES + 1]sdl.Vertex
	indices: [SIDES * 3]i32
	vertices[0] = {sdl.FPoint(c), color, {}}
	for dir, i in CIRCLE {
		vertices[i + 1] = {sdl.FPoint(c + r * dir), color, {}}
		indices[i * 3 + 0] = 0
		indices[i * 3 + 1] = i32(i + 1)
		indices[i * 3 + 2] = i32((i + 1) % SIDES + 1)
	}
	_ = sdl.RenderGeometry(ui.renderer, nil, &vertices[0], len(vertices), &indices[0], len(indices))
}

@(private)
ring :: proc(c: [2]f32, r, width: f32, color: sdl.FColor) {
	vertices: [SIDES * 2]sdl.Vertex
	indices: [SIDES * 6]i32
	for dir, i in CIRCLE {
		vertices[i * 2] = {sdl.FPoint(c + (r + width / 2) * dir), color, {}}
		vertices[i * 2 + 1] = {sdl.FPoint(c + (r - width / 2) * dir), color, {}}
		a, b := i32(i * 2), i32((i + 1) % SIDES * 2)
		indices[i * 6 + 0], indices[i * 6 + 1], indices[i * 6 + 2] = a, b, a + 1
		indices[i * 6 + 3], indices[i * 6 + 4], indices[i * 6 + 5] = b, b + 1, a + 1
	}
	_ = sdl.RenderGeometry(ui.renderer, nil, &vertices[0], len(vertices), &indices[0], len(indices))
}

@(private)
srgb_to_linear :: proc(c: f32) -> f32 {
	return c <= 0.04045 ? c / 12.92 : math.pow((c + 0.055) / 1.055, 2.4)
}

@(private = "file")
linear_to_srgb :: proc(value: f32) -> f32 {
	c := clamp(value, 0, 1)
	return c <= 0.0031308 ? c * 12.92 : 1.055 * math.pow(c, 1 / 2.4) - 0.055
}

// The target's timeline: the source's previewed clip retargeted onto it, with
// how the passes went; its rest pose until one is made.
@(private = "file")
target_timeline :: proc(rig: ^Retarget_Rig) {
	s := &app.retarget
	t := ui.theme
	clip := preview_clip()
	if clip == nil {
		if row() {
			switch {
			case s.preview != nil && !job_done(s.preview):
				muted("Retargeting the source's clip…", SIZE_SMALL)
			case s.preview != nil && !s.preview.ok:
				muted(s.preview.error, SIZE_SMALL)
			case:
				muted("The target shows its rest pose until the source has a clip to retarget.", SIZE_SMALL)
			}
		}
		return
	}
	if row() {
		if button("retarget-target-play", rig.playing ? "Pause" : "Play") {
			rig.playing = !rig.playing
		}
		duration := clip_duration(clip)
		fraction := duration > 0 ? clamp(rig.time / duration, 0, 1) : 0
		report := &s.preview_shown.retarget_report
		if f, scrubbed := scrubber("retarget-target-scrub", fraction, hit_before = report.check_before.hit, hit_after = report.check.hit); scrubbed {
			rig.time = f * duration
			rig.playing = false
		}
		frame := clip.fps > 0 ? min(int(rig.time * clip.fps), clip.frames - 1) : 0
		label(fmt.tprintf("%d / %d", frame + 1, clip.frames), t.text_muted, SIZE_SMALL, .Mono, .None)
	}
	if row() {
		extras_play_controls(clip)
	}
	if report := &s.preview_shown.retarget_report; report.check_before.hit != nil || report.check.hit != nil {
		if row() {
			muted(fmt.tprintf("Penetrating frames: %d before steps 3-5 (faint), %d after (strong).", report.check_before.penetrating, report.check.penetrating), SIZE_SMALL)
		}
	}
	if row() {
		p := s.preview_shown
		label(p.title, t.text, SIZE_SMALL, .Mono, .None)
		report := &p.retarget_report
		step := .Patch_Match in report.passes_run ? presenters.patch_text(report.patch_match) : presenters.baseline_text(report.baseline)
		muted(fmt.tprintf("retargeted in %.1f ms; %s", p.map_ms, step), SIZE_SMALL)
	}
	if report := &s.preview_shown.retarget_report; .Reach in report.passes_run {
		muted(presenters.reach_text(report.reach), SIZE_SMALL)
	}
}
