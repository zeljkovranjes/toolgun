package weapon

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:slice"
import "core:strings"

// ---- the world model's rig (ExportRig) -----------------------------------------------------------

// The rig a world model ships with: the weapon body becomes the fixed root,
// only bones the weapon uses are kept (arms, cameras and scene helpers are
// dropped) and parts parented elsewhere are re-parented under the body with
// their motion relative to it preserved. Root motion of the body is
// removed, so a first-person sway never moves the weapon in third person.
Export_Rig :: struct {
	asset:     Weapon_Asset,
	triangles: []int,
	root_name: string,
	// Old bone index to new (-1 when dropped).
	bone_map:  []int,
}

@(private = "file")
is_descendant :: proc(s: ^Skeleton, bone, ancestor: int) -> bool {
	for p := s.bones[bone].parent; p >= 0; p = s.bones[p].parent {
		if p == ancestor {
			return true
		}
	}
	return false
}

export_rig_build :: proc(a: ^Weapon_Analysis, keep_names: []string = nil, hold_clips: []string = nil, allocator := context.allocator) -> Export_Rig {
	context.allocator = allocator
	source := &a.asset
	skeleton := &source.skeleton
	mesh := source.mesh
	n := len(skeleton.bones)
	// Body: the bone most weapon triangles are skinned to.
	counts := make([]int, n, context.temp_allocator)
	any_counted := false
	for t in a.weapon_triangles {
		b := triangle_bone(mesh, t)
		if b >= 0 && b < n {
			counts[b] += 1
			any_counted = true
		}
	}
	body := a.root_bone
	if any_counted {
		best := -1
		for c, b in counts {
			if c > 0 && (best < 0 || c > counts[best]) {
				best = b
			}
		}
		body = best
	}
	keep := make([]bool, n, context.temp_allocator)
	keep[body] = true
	for c, b in counts {
		if c > 0 {
			keep[b] = true
		}
	}
	for p in a.parts {
		if p.bone != "" {
			if pi := index_of(skeleton^, p.bone); pi >= 0 {
				keep[pi] = true
			}
		}
	}
	second := a.second_weapon_bone != "" ? index_of(skeleton^, a.second_weapon_bone) : -1
	if second >= 0 {
		keep[second] = true
		for t in a.second_weapon_triangles {
			if sb := triangle_bone(mesh, t); sb >= 0 {
				keep[sb] = true
			}
		}
	}
	under :: proc(s: ^Skeleton, bone, body, second: int) -> bool {
		return bone == body || is_descendant(s, bone, body) || (second >= 0 && (bone == second || is_descendant(s, bone, second)))
	}
	for name in keep_names {
		if name == "" {
			continue
		}
		if ki := index_of(skeleton^, name); ki >= 0 && !(ki < len(a.arm_bones) && a.arm_bones[ki]) {
			keep[ki] = true
		}
	}
	// Close over ancestors between the body and a kept bone.
	kept_now := slice.clone(keep, context.temp_allocator)
	for k, b in kept_now {
		if !k {
			continue
		}
		for p := skeleton.bones[b].parent; p >= 0 && p != body && p != second; p = skeleton.bones[p].parent {
			if !under(skeleton, p, body, second) {
				break
			}
			keep[p] = true
		}
	}
	new_parent :: proc(s: ^Skeleton, keep: []bool, b, body, second: int) -> int {
		if b == body {
			return -1
		}
		if b == second {
			return body
		}
		for p := s.bones[b].parent; p >= 0; p = s.bones[p].parent {
			if keep[p] && under(s, p, body, second) {
				return p
			}
		}
		return body
	}
	// Body first, then topological by new parent, in source order.
	order := make([dynamic]int, 0, n, context.temp_allocator)
	placed := make([]bool, n, context.temp_allocator)
	append(&order, body)
	placed[body] = true
	remaining := make([dynamic]int, context.temp_allocator)
	for i in 0 ..< n {
		if keep[i] && i != body {
			append(&remaining, i)
		}
	}
	for len(remaining) > 0 {
		progress := false
		for k := 0; k < len(remaining); {
			b := remaining[k]
			if placed[new_parent(skeleton, keep, b, body, second)] {
				append(&order, b)
				placed[b] = true
				ordered_remove(&remaining, k)
				progress = true
			} else {
				k += 1
			}
		}
		if !progress {
			break
		}
	}
	rest := skeleton.rest_world
	defs := make([]Bone_Def, len(order), context.temp_allocator)
	for b, i in order {
		parent := new_parent(skeleton, keep, b, body, second)
		local := parent < 0 ? rest[b] : to_local(rest[parent], rest[b])
		defs[i] = {skeleton.bones[b].name, parent < 0 ? "" : skeleton.bones[parent].name, local}
	}
	export_skeleton, _ := skeleton_create(defs)
	bone_map := make([]int, n)
	for i in 0 ..< n {
		bone_map[i] = keep[i] && placed[i] ? index_of(export_skeleton, skeleton.bones[i].name) : -1
	}
	map_bone :: proc(s: ^Skeleton, bone_map: []int, b, body: int) -> i32 {
		for x := b; x >= 0; x = s.bones[x].parent {
			if bone_map[x] >= 0 {
				return i32(bone_map[x])
			}
		}
		return i32(bone_map[body])
	}
	vertex_bone := make([]i32, len(mesh.vertex_bone))
	for b, v in mesh.vertex_bone {
		vertex_bone[v] = b >= 0 && int(b) < n ? map_bone(skeleton, bone_map, int(b), body) : i32(bone_map[body])
	}
	export_mesh := mesh_with_vertices(mesh, mesh.positions, vertex_bone, nil)
	// Rigid: each vertex follows its kept bone.
	export_mesh.joints = make([][4]i32, len(vertex_bone))
	export_mesh.weights = make([][4]f32, len(vertex_bone))
	for b, v in vertex_bone {
		export_mesh.joints[v] = {b, 0, 0, 0}
		export_mesh.weights[v] = {1, 0, 0, 0}
	}
	// Loose pieces (a shell, no part of the action) that the file's own hand
	// carries away from the weapon in a hold clip (a reload) would float
	// beside the character's hand: held at their nearest frame on the body
	// (their centre within `reach` of its mesh) instead.
	loose := make([dynamic]int, context.temp_allocator)
	centre := make([]Vec3, n, context.temp_allocator)
	body_points := make([dynamic]Vec3, context.temp_allocator)
	if len(hold_clips) > 0 {
		corners := make([]int, n, context.temp_allocator)
		for t in a.weapon_triangles {
			b := triangle_bone(mesh, t)
			if b < 0 || b >= n {
				continue
			}
			for c in 0 ..< 3 {
				p := mesh.positions[mesh.indices[t * 3 + c]]
				if b == body {
					append(&body_points, p)
				} else {
					centre[b] += p
					corners[b] += 1
				}
			}
		}
		is_part :: proc(a: ^Weapon_Analysis, name: string) -> bool {
			for p in a.parts {
				if p.bone == name {
					return true
				}
			}
			return false
		}
		for c, b in corners {
			if c > 0 && bone_map[b] >= 0 && !is_part(a, skeleton.bones[b].name) {
				centre[b] /= f32(c)
				append(&loose, b)
			}
		}
	}
	reach :: 1.5
	on_body :: proc(points: []Vec3, p: Vec3) -> bool {
		for q in points {
			if length_sq(q - p) < reach * reach {
				return true
			}
		}
		return false
	}
	ne := len(export_skeleton.bones)
	clips := make([]Clip, len(source.clips))
	world := make([]XForm, n, context.temp_allocator)
	insides := make([][]bool, len(source.clips), context.temp_allocator)
	fallback := make([]Maybe(XForm), len(loose), context.temp_allocator)
	for c, k in source.clips {
		frames := frame_count(c)
		out := c
		out.bones = ne
		out.frames = make([]XForm, frames * ne)
		if len(loose) > 0 && slice.contains(hold_clips, c.name) {
			insides[k] = make([]bool, frames * len(loose), context.temp_allocator)
		}
		inside := insides[k]
		for f in 0 ..< frames {
			locals := frame(c, f)
			pose_world(skeleton^, locals, world)
			to_rest := compose(rest[body], inverse(world[body]))
			for b in order {
				nb := bone_map[b]
				if nb < 0 {
					continue
				}
				parent := new_parent(skeleton, keep, b, body, second)
				if parent < 0 {
					out.frames[f * ne + nb] = rest[body]
				} else {
					out.frames[f * ne + nb] = to_local(compose(to_rest, world[parent]), compose(to_rest, world[b]))
				}
			}
			for b, li in loose {
				if inside == nil {
					break
				}
				p := transform_point(compose(compose(to_rest, world[b]), inverse(rest[b])), centre[b])
				in_body := on_body(body_points[:], p)
				inside[f * len(loose) + li] = in_body
				if _, has := fallback[li].?; in_body && !has {
					fallback[li] = out.frames[f * ne + bone_map[b]]
				}
			}
		}
		clips[k] = out
	}
	// Each frame outside takes the clip's nearest frame inside, or, in a clip
	// never inside, the first frame inside of any of them.
	for c, k in clips {
		inside := insides[k]
		if inside == nil {
			continue
		}
		frames := frame_count(c)
		for b, li in loose {
			nb := int(bone_map[b])
			for f in 0 ..< frames {
				if inside[f * len(loose) + li] {
					continue
				}
				found := false
				for d in 1 ..< frames {
					if g := f - d; g >= 0 && inside[g * len(loose) + li] {
						c.frames[f * ne + nb] = c.frames[g * ne + nb]
						found = true
						break
					}
					if g := f + d; g < frames && inside[g * len(loose) + li] {
						c.frames[f * ne + nb] = c.frames[g * ne + nb]
						found = true
						break
					}
				}
				if x, has := fallback[li].?; has && !found {
					c.frames[f * ne + nb] = x
				}
			}
		}
	}
	triangles := make([dynamic]int, 0, len(a.weapon_triangles) + len(a.second_weapon_triangles))
	append(&triangles, ..a.weapon_triangles)
	append(&triangles, ..a.second_weapon_triangles)
	asset := Weapon_Asset {
		name         = source.name,
		kind         = source.kind,
		source_path  = source.source_path,
		skeleton     = export_skeleton,
		mesh         = export_mesh,
		clips        = clips,
		attachments  = source.attachments,
		camera_views = source.camera_views,
	}
	return {asset, triangles[:], strings.clone(skeleton.bones[body].name), bone_map}
}

// ---- the first-person viewmodel (FirstPersonRig) ------------------------------------------------

// A file's own arms, weapon and camera as authored, for <name>_fp.vmdl.
First_Person_Rig :: struct {
	asset:       Weapon_Asset,
	triangles:   []int,
	camera_bone: string,
	// The camera bone's frame onto a view frame (X forward, Z up).
	camera_axes: Quat,
	// Where the player's eye is in the viewmodel's space, looking along +X.
	eye:         XForm,
	eye_source:  string,
}

VIEW_ABOVE_BORE :: f32(3.5)
VIEW_LEFT_OF_BORE :: f32(4)

@(private = "file")
BODY_TOKENS := [?]string{"spine", "neck", "head", "pelvis", "hip", "hips", "thigh", "leg", "shin", "calf", "knee", "foot", "toe", "toes", "heel", "eye", "eyes", "jaw", "teeth", "tongue", "breast", "chest", "torso", "shoulder", "clavicle", "upperarm", "forehead", "brow", "lid", "ear", "nose", "cheek", "lip", "lips", "chin", "hair", "face", "belly", "butt"}

@(private = "file")
TORSO_TOKENS := [?]string{"spine", "neck", "head", "pelvis", "hip", "hips", "chest", "torso", "belly", "face", "jaw"}

@(private = "file")
name_words :: proc(name: string) -> []string {
	words := make([dynamic]string, context.temp_allocator)
	for t in split_tokens(name) {
		if !(t[0] >= '0' && t[0] <= '9') {
			append(&words, t)
		}
	}
	return words[:]
}

@(private = "file")
any_of :: proc(words: []string, list: []string) -> bool {
	for w in words {
		if slice.contains(list, w) {
			return true
		}
	}
	return false
}

is_body_bone :: proc(s: ^Skeleton, bone: int) -> bool {
	if bone < 0 || bone >= len(s.bones) {
		return false
	}
	words := name_words(s.bones[bone].name)
	if len(words) == 0 || (len(words) == 1 && words[0] == "root") {
		return false
	}
	for w, i in words {
		if slice.contains(BODY_TOKENS[:], w) {
			return true
		}
		if i + 1 < len(words) {
			pair := strings.concatenate({w, words[i + 1]}, context.temp_allocator)
			if pair == "upperarm" || pair == "armupper" || pair == "upleg" {
				return true
			}
		}
	}
	return false
}

is_camera_name :: proc(name: string) -> bool {
	lower := strings.to_lower(name, context.temp_allocator)
	return !strings.has_suffix(lower, "_end") && (strings.contains(lower, "camera") || slice.contains(name_words(name), "cam"))
}

// The mid-point of a character's eyes (or its head) at a pose.
eye_point :: proc(s: ^Skeleton, world: []XForm) -> (point: Vec3, ok: bool) {
	eyes := make([dynamic]Vec3, context.temp_allocator)
	head := -1
	for b, i in s.bones {
		if strings.has_suffix(strings.to_lower(b.name, context.temp_allocator), "_end") {
			continue
		}
		words := name_words(b.name)
		if slice.contains(words, "eye") && !slice.contains(words, "lid") && !slice.contains(words, "brow") {
			append(&eyes, world[i].pos)
		} else if head < 0 && slice.contains(words, "head") && !slice.contains(words, "cam") {
			head = i
		}
	}
	near := make([dynamic]Vec3, context.temp_allocator)
	for e in eyes {
		if head < 0 || distance(e, world[head].pos) < 8 {
			append(&near, e)
		}
	}
	if len(near) >= 2 {
		sum: Vec3
		for e in near {
			sum += e
		}
		return sum / f32(len(near)), true
	}
	if head >= 0 {
		return world[head].pos, true
	}
	return {}, false
}

// The triangles a viewmodel shows, by bone: scene dressing (huge
// triangles) dropped, and a full character's body dropped so it does not
// block the view (ViewmodelParts.TrianglesByBone).
viewmodel_triangles :: proc(a: ^Weapon_Analysis, allocator := context.allocator) -> []int {
	mesh := a.asset.mesh
	s := &a.asset.skeleton
	n := len(s.bones)
	max_edge := max(f32(40), 2 * b_size(a.weapon_bounds).x)
	by_bone := make([]bool, n, context.temp_allocator)
	tri_bone := make([]int, triangle_count(mesh), context.temp_allocator)
	for t in 0 ..< triangle_count(mesh) {
		p, q, r := triangle(mesh, t)
		tri_bone[t] = -1
		if max(distance(p, q), max(distance(q, r), distance(r, p))) > max_edge {
			continue
		}
		bone := clamp(triangle_bone(mesh, t), 0, max(0, n - 1))
		tri_bone[t] = bone
		by_bone[bone] = true
	}
	torso, other := false, false
	for has, b in by_bone {
		if !has {
			continue
		}
		torso ||= any_of(name_words(s.bones[b].name), TORSO_TOKENS[:])
		other ||= !is_body_bone(s, b)
	}
	out := make([dynamic]int, allocator)
	for b, t in tri_bone {
		if b < 0 || (torso && other && is_body_bone(s, b)) {
			continue
		}
		append(&out, t)
	}
	return out[:]
}

@(private = "file")
arm_hands :: proc(a: ^Weapon_Analysis) -> (r, l: Hand_Rig, has_r, has_l: bool) {
	s := &a.asset.skeleton
	is_arm :: proc(a: ^Weapon_Analysis, b: int) -> bool {return b >= 0 && b < len(a.arm_bones) && a.arm_bones[b]}
	r, has_r = hand_rig_build(s, .Right, context.temp_allocator)
	l, has_l = hand_rig_build(s, .Left, context.temp_allocator)
	has_r = has_r && is_arm(a, r.hand)
	has_l = has_l && is_arm(a, l.hand)
	return
}

@(private = "file")
hands_center :: proc(a: ^Weapon_Analysis, world: []XForm) -> (Vec3, bool) {
	r, l, has_r, has_l := arm_hands(a)
	if !has_r {
		return {}, false
	}
	return has_l ? (world[r.hand].pos + world[l.hand].pos) * 0.5 : world[r.hand].pos, true
}

@(private = "file")
pick_camera :: proc(a: ^Weapon_Analysis) -> int {
	s := &a.asset.skeleton
	cameras := make([dynamic]int, context.temp_allocator)
	for b, i in s.bones {
		if is_camera_name(b.name) {
			append(&cameras, i)
		}
	}
	if len(cameras) <= 1 {
		return len(cameras) == 1 ? cameras[0] : -1
	}
	world := reference_world(a)
	target, ok := hands_center(a, world)
	if !ok {
		target = b_center(a.weapon_bounds)
	}
	score :: proc(a: ^Weapon_Analysis, world: []XForm, target: Vec3, i: int) -> f32 {
		d := distance(world[i].pos, target)
		view, has := a.asset.camera_views[a.asset.skeleton.bones[i].name]
		if !has || d < 1e-3 {
			return 1000 + d
		}
		look := normalize(rotate(world[i].rot, view.forward))
		angle := math.acos(clamp(dot(look, (target - world[i].pos) / d), -1, 1)) * 57.29578
		return angle + (d > 60 ? 500 : d * 0.2)
	}
	best := cameras[0]
	for c in cameras[1:] {
		if score(a, world, target, c) < score(a, world, target, best) {
			best = c
		}
	}
	return best
}

@(private = "file")
sees_the_hands :: proc(a: ^Weapon_Analysis, camera: int) -> bool {
	s := &a.asset.skeleton
	view, has := a.asset.camera_views[s.bones[camera].name]
	if !has {
		return true
	}
	r, l, has_r, has_l := arm_hands(a)
	if !has_r {
		return true
	}
	fov := view.fov > 1 ? view.fov : 60
	half_diagonal := math.atan(math.tan(fov * math.PI / 360) * math.sqrt(f32(1 + (16.0 / 9) * (16.0 / 9)))) * 180 / math.PI
	angles := make([dynamic]f32, context.temp_allocator)
	world := make([]XForm, len(s.bones), context.temp_allocator)
	for c in a.asset.clips {
		if strings.has_suffix(c.name, " start pose") {
			continue
		}
		frames := frame_count(c)
		for f := 0; f < frames; f += max(1, frames / 12) {
			pose_world(s^, frame(c, f), world)
			hands := has_l ? (world[r.hand].pos + world[l.hand].pos) * 0.5 : world[r.hand].pos
			to := hands - world[camera].pos
			if length(to) < 1e-3 {
				continue
			}
			look := normalize(rotate(world[camera].rot, view.forward))
			append(&angles, math.acos(clamp(dot(look, normalize(to)), -1, 1)) * 180 / math.PI)
		}
	}
	if len(angles) == 0 {
		return true
	}
	slice.sort(angles[:])
	return angles[len(angles) / 2] < half_diagonal
}

find_camera :: proc(a: ^Weapon_Analysis) -> int {
	camera := pick_camera(a)
	return camera >= 0 && !sees_the_hands(a, camera) ? -1 : camera
}

arms_up :: proc(reach: Vec3, rightward: Maybe(Vec3)) -> Vec3 {
	if length(reach) < 1e-4 {
		return UNIT_Z
	}
	r := normalize(reach)
	right: Maybe(Vec3)
	if rv, ok := rightward.?; ok && length(rv) > 1e-4 {
		right = normalize(rv)
	}
	reads :: proc(r: Vec3, right: Maybe(Vec3), up: Vec3) -> (ok: bool, forwardness: f32) {
		if rt, has := right.?; has && abs(dot(rt, up)) > 0.5 {
			return false, 0
		}
		f := r - up * dot(r, up)
		if length(f) < 0.2 {
			return false, 0
		}
		f = normalize(f)
		forwardness = dot(r, f)
		if side, has := right.?; has && dot(cross(up, f), side) > -0.5 {
			return false, forwardness
		}
		below := math.asin(clamp(-dot(r, up), -1, 1)) * 180 / math.PI
		return below > -10 && below < 70, forwardness
	}
	if ok, _ := reads(r, right, UNIT_Z); ok {
		return UNIT_Z
	}
	best := UNIT_Z
	best_forward := -F32_MAX
	for up in ([5]Vec3{-UNIT_Z, UNIT_Y, -UNIT_Y, UNIT_X, -UNIT_X}) {
		if ok, forwardness := reads(r, right, up); ok && forwardness > best_forward {
			best, best_forward = up, forwardness
		}
	}
	return best
}

@(private = "file")
arms_eye :: proc(a: ^Weapon_Analysis, world: []XForm) -> (axes: Quat, eye: XForm, source: string, ok: bool) {
	r, l, has_r, has_l := arm_hands(a)
	if !has_r {
		return
	}
	to_file := conj(a.model_to_canonical)
	file :: proc(a: ^Weapon_Analysis, to_file: Quat, c: Vec3) -> Vec3 {return rotate(to_file, (c - a.canonical_offset) / a.scale)}
	canonical :: proc(a: ^Weapon_Analysis, f: Vec3) -> Vec3 {return rotate(a.model_to_canonical, f) * a.scale + a.canonical_offset}
	shoulder_r := file(a, to_file, world[r.upper_arm].pos)
	shoulder_l := has_l ? file(a, to_file, world[l.upper_arm].pos) : shoulder_r
	hand_r := file(a, to_file, world[r.hand].pos)
	hands := has_l ? (hand_r + file(a, to_file, world[l.hand].pos)) * 0.5 : hand_r
	shoulders := (shoulder_r + shoulder_l) * 0.5
	reach := hands - shoulders
	rightward: Maybe(Vec3)
	if has_l {
		rightward = shoulder_r - shoulder_l
	}
	up := arms_up(reach, rightward)
	forward := reach - up * dot(reach, up)
	forward = length(forward) > 1 / a.scale ? normalize(forward) : -UNIT_Y
	eye_pos := hands - forward * (11 / a.scale) + up * (5 / a.scale)
	source = "the arms (the file has no camera)"
	origin := file(a, to_file, a.source_origin)
	to_hands := hands - origin
	behind := dot(to_hands, forward) * a.scale
	above := -dot(to_hands, up) * a.scale
	aside := length(to_hands - forward * dot(to_hands, forward) - up * dot(to_hands, up)) * a.scale
	if behind > 8 && behind < 30 && above > 1 && above < 14 && aside < 10 {
		eye_pos = origin
		source = "the file's origin (a viewmodel's eye)"
	}
	if dot(hands - eye_pos, forward) < 1 / a.scale {
		return
	}
	view := from_axes(forward, cross(up, forward))
	return QUAT_IDENTITY, {canonical(a, eye_pos), q_normalize(a.model_to_canonical * view)}, source, true
}

// The library's rule for a file without a camera (FirstPersonRig.EyeOf).
@(private = "file")
library_eye :: proc(a: ^Weapon_Analysis, world: []XForm) -> (eye: XForm, source: string) {
	s := &a.asset.skeleton
	eyes, has_eyes := eye_point(s, world)
	if !has_eyes {
		if _, e, src, ok := arms_eye(a, world); ok {
			return e, src
		}
	}
	if has_eyes {
		framed := Vec3{eyes.x, max(eyes.y, a.bore_start.y + VIEW_LEFT_OF_BORE), min(eyes.z, a.bore_start.z + VIEW_ABOVE_BORE)}
		return {framed, QUAT_IDENTITY}, "the character's eyes, framed like a viewmodel"
	}
	o := a.source_origin
	b := a.weapon_bounds
	to_object := b_center(b) - o
	d := length(to_object)
	if o.x < b_center(b).x - 1 && d > 3 && d < 48 && o.z > b.min.z - 2 && abs(to_object.y) < to_object.x * 1.2 && to_object.z < to_object.x {
		return {o, QUAT_IDENTITY}, "the file's origin"
	}
	rear := Vec3{a.weapon_bounds.min.x, a.bore_start.y, a.bore_start.z}
	return {rear + {-6, 6, 5}, QUAT_IDENTITY}, "behind the weapon"
}

// ---- the automatic eye (toolgun's extension of the library) -------------------------------------
//
// The library's rule alone frames some files badly (the backs of the
// hands, a view rolled 90 degrees, the eye between the shoulders), and it
// drops a camera bone whose authored view misses the hands even when a
// target bone shows where it looks. toolgun scores candidate eyes on the
// standard viewmodel framing and keeps the best: the hands and the whole
// weapon inside a 90 degree (horizontal, 16:9) view, the weapon in the
// lower right, the eye above the bore, nothing of the arms right in front
// of the eye and no roll against the file's up. Each is judged at the rest
// pose (idle), since the reference pose can be a reload's with the weapon
// on its side. A camera bone aimed at a target is the author's eye and is
// kept unless it frames far worse.

// Horizontal field of view the automatic eye frames for, in degrees.
EYE_FRAMING_FOV :: f32(90)
// The default first-person field of view (horizontal, s&box's convention).
EYE_DEFAULT_FOV :: f32(90)
// The authored cameras of the test files that ship one (colt, remington,
// revolver, scar; veresk held out to check), in the level view's frame
// (inches: forward, left, up). From the middle of the shoulders:
EYE_FROM_SHOULDERS :: Vec3{7.09, 1.0, 4.04}
// Forward from the trigger hand, and left and up from the weapon's centre
// line at its rear:
EYE_BEHIND_HAND :: f32(-4.74)
EYE_ABOVE_LINE :: [2]f32{2.45, 5.19}
// How much worse an aimed camera bone may frame than the best candidate
// and still be kept.
EYE_CAMERA_MARGIN :: f32(0.5)

Eye_Candidate :: struct {
	name:     string,
	eye:      XForm,
	score:    f32,
	// What the score holds against it, for the notes and the window.
	problems: string,
	// A camera bone aimed at a target bone: the author's eye.
	aimed:    bool,
}

// A view looking along look with up as the screen's up (no roll).
level_view :: proc "contextless" (look: Vec3, up := UNIT_Z) -> Quat {
	l := safe_normalize(look, UNIT_X)
	left := cross(up, l)
	if length_sq(left) < 1e-6 {
		left = cross(up, perpendicular(up))
	}
	return from_axes(l, left)
}

// The file's up in the weapon's canonical space: a viewmodel's camera is
// level against it, whatever way the weapon itself is turned.
file_up :: proc "contextless" (a: ^Weapon_Analysis) -> Vec3 {
	return safe_normalize(rotate(a.model_to_canonical, UNIT_Z), UNIT_Z)
}

// Where the weapon's barrel points at a pose, level against the file's up.
rest_forward :: proc(a: ^Weapon_Analysis, world: []XForm) -> Vec3 {
	reference := reference_world(a)
	move := compose(world[a.root_bone], inverse(reference[a.root_bone]))
	up := file_up(a)
	f := rotate(move.rot, UNIT_X)
	f -= up * dot(f, up)
	return safe_normalize(f, UNIT_X)
}

// Where a point lands on a view of the given horizontal field of view at
// 16:9: x right and y up, -1..1 across the screen; ahead is its distance
// along the view.
view_point :: proc "contextless" (eye: XForm, fov: f32, p: Vec3) -> (screen: [2]f32, ahead: f32) {
	d := rotate(conj(eye.rot), p - eye.pos)
	tan_h := math.tan(fov * math.PI / 360)
	tan_v := tan_h * 9 / 16
	if d.x < 1e-3 {
		return {2, 2}, d.x
	}
	return {-d.y / (d.x * tan_h), d.z / (d.x * tan_v)}, d.x
}

// What an eye is judged against at a pose: the hands (wrists and finger
// joints), points along the arms, the weapon's triangle corners (sampled,
// moved from the reference pose where the mesh is to this pose with the
// weapon's root bone), the file's own arm triangles by part (upper arm,
// forearm, hand; sampled and moved with their bones), the bore's start,
// the file's up and the barrel.
@(private = "file")
Eye_Scene :: struct {
	hands:    []Vec3,
	arm_line: []Vec3,
	weapon:   []Vec3,
	// Corners of the coverage triangles, three a triangle, and each one's
	// part.
	cover:      []Vec3,
	cover_part: []Cover_Part,
	bore:       Vec3,
	up:         Vec3,
	forward:    Vec3,
}

@(private = "file")
Cover_Part :: enum u8 {
	Upper,
	Fore,
	Hand,
	Weapon,
}

@(private = "file")
eye_scene :: proc(a: ^Weapon_Analysis, world: []XForm, allocator := context.temp_allocator) -> Eye_Scene {
	r, l, has_r, has_l := arm_hands(a)
	s := &a.asset.skeleton
	hands := make([dynamic]Vec3, allocator)
	arm_line := make([dynamic]Vec3, allocator)
	// Each arm bone's part: the hand and below it, the forearm down to the
	// hand, the rest (upper arm, shoulder, clavicle) upper.
	part := make([]Cover_Part, len(s.bones), context.temp_allocator)
	for rig, k in ([2]Hand_Rig{r, l}) {
		if !(k == 0 ? has_r : has_l) {
			continue
		}
		append(&hands, world[rig.hand].pos)
		for f in rig.fingers {
			for j in f.joints {
				append(&hands, world[j].pos)
			}
		}
		if rig.upper_arm >= 0 && rig.lower_arm >= 0 {
			for t in 0 ..= 4 {
				append(&arm_line, world[rig.upper_arm].pos + (world[rig.lower_arm].pos - world[rig.upper_arm].pos) * (f32(t) / 4))
			}
		}
		for b in 0 ..< len(s.bones) {
			if b == rig.hand || is_descendant(s, b, rig.hand) {
				part[b] = .Hand
			} else if rig.lower_arm >= 0 && (b == rig.lower_arm || is_descendant(s, b, rig.lower_arm)) {
				part[b] = .Fore
			}
		}
	}
	mesh := a.asset.mesh
	tris := a.weapon_triangles
	step := max(1, len(tris) / 300)
	reference := reference_world(a)
	move := compose(world[a.root_bone], inverse(reference[a.root_bone]))
	weapon_points := make([dynamic]Vec3, 0, 3 * (len(tris) / step + 1), allocator)
	for i := 0; i < len(tris); i += step {
		p, q, w := triangle(mesh, tris[i])
		for v0 in ([3]Vec3{p, q, w}) {
			append(&weapon_points, transform_point(move, v0))
		}
	}
	// The coverage triangles: the largest of the weapon's and the arms'
	// (small ones hardly change a coarse coverage), each corner moved with
	// its own bone.
	moves := make([]XForm, len(s.bones), context.temp_allocator)
	for b in 0 ..< len(s.bones) {
		moves[b] = compose(world[b], inverse(reference[b]))
	}
	cover := make([dynamic]Vec3, allocator)
	cover_part := make([dynamic]Cover_Part, allocator)
	add :: proc(mesh: Tri_Mesh, t: int, moves: []XForm, rigid: Maybe(XForm), part: Cover_Part, cover: ^[dynamic]Vec3, cover_part: ^[dynamic]Cover_Part) {
		b := triangle_bone(mesh, t)
		p, q, w := triangle(mesh, t)
		for v0, c in ([3]Vec3{p, q, w}) {
			x, is_rigid := rigid.?
			if !is_rigid {
				vb := int(mesh.vertex_bone[mesh.indices[t * 3 + c]])
				x = moves[vb >= 0 && vb < len(moves) ? vb : max(b, 0)]
			}
			append(cover, transform_point(x, v0))
		}
		append(cover_part, part)
	}
	for t in cover_triangles(mesh, tris) {
		add(mesh, t, moves, move, .Weapon, &cover, &cover_part)
	}
	if has_r && len(mesh.vertex_bone) > 0 {
		arm := make([dynamic]int, context.temp_allocator)
		for t in 0 ..< triangle_count(mesh) {
			if b := triangle_bone(mesh, t); b >= 0 && b < len(a.arm_bones) && a.arm_bones[b] {
				append(&arm, t)
			}
		}
		for t in cover_triangles(mesh, arm[:]) {
			add(mesh, t, moves, nil, part[triangle_bone(mesh, t)], &cover, &cover_part)
		}
	}
	return {hands[:], arm_line[:], weapon_points[:], cover[:], cover_part[:], transform_point(move, a.bore_start), file_up(a), rest_forward(a, world)}
}

// How many of the weapon's and of the arms' triangles the coverage keeps:
// the largest, then an even spread of the rest up to the total.
@(private = "file")
EYE_COVER_LARGEST :: 500
@(private = "file")
EYE_COVER_TRIANGLES :: 4000

// The triangles the coverage rasterises: all when few, else the largest
// (by area) and an even spread of the others.
@(private = "file")
cover_triangles :: proc(mesh: Tri_Mesh, tris: []int) -> []int {
	if len(tris) <= EYE_COVER_TRIANGLES {
		return tris
	}
	Keyed :: struct {
		t:    int,
		area: f32,
	}
	keyed := make([]Keyed, len(tris), context.temp_allocator)
	for t, i in tris {
		p, q, w := triangle(mesh, t)
		keyed[i] = {t, length_sq(cross(q - p, w - p))}
	}
	slice.sort_by(keyed, proc(x, y: Keyed) -> bool {return x.area > y.area})
	out := make([dynamic]int, 0, EYE_COVER_TRIANGLES, context.temp_allocator)
	for k in keyed[:EYE_COVER_LARGEST] {
		append(&out, k.t)
	}
	rest := keyed[EYE_COVER_LARGEST:]
	step := f32(len(rest)) / f32(EYE_COVER_TRIANGLES - EYE_COVER_LARGEST)
	for i := f32(0); int(i) < len(rest) && len(out) < EYE_COVER_TRIANGLES; i += step {
		append(&out, rest[int(i)].t)
	}
	return out[:]
}

// The share of a view the arms and the weapon cover, rasterised coarsely
// without occlusion: the upper arms, the arms (upper and forearms) and the
// subject (the hands and the weapon) as fractions of the screen, and the
// share of their corners closer to the eye than EYE_NEAR_MARGIN.
@(private = "file")
Eye_Coverage :: struct {
	upper, arms, subject, near: f32,
}

// How close geometry may come to the eye before the near plane cuts it or
// it fills the lens, in inches.
EYE_NEAR_MARGIN :: f32(3)
// The screen shares a viewmodel's framing allows: the upper arms at most,
// the arms (upper and forearms) at most, and the hands and the weapon
// between the two (lower, upper).
EYE_UPPER_ARM_SHARE :: f32(0.015)
EYE_ARMS_SHARE :: f32(0.12)
EYE_SUBJECT_SHARE :: [2]f32{0.2, 0.6}

@(private = "file")
EYE_GRID :: [2]int{32, 18}

@(private = "file")
eye_coverage :: proc(scene: ^Eye_Scene, eye: XForm) -> Eye_Coverage {
	// Each cell's parts, a bit each: 1 upper arm, 2 forearm, 4 hand or weapon.
	grid: [EYE_GRID.x * EYE_GRID.y]u8
	raster :: proc(grid: ^[EYE_GRID.x * EYE_GRID.y]u8, eye: XForm, tri: [3]Vec3, mark: u8) -> (near: int) {
		W :: f32(EYE_GRID.x)
		H :: f32(EYE_GRID.y)
		// Clipped against the near plane (0.5 in ahead) in the eye's frame,
		// so an arm reaching back past the eye still covers what it covers.
		CLIP :: f32(0.5)
		to_eye := conj(eye.rot)
		tan_h := math.tan(EYE_FRAMING_FOV * math.PI / 360)
		tan_v := tan_h * 9 / 16
		d: [3]Vec3
		for v, k in tri {
			d[k] = rotate(to_eye, v - eye.pos)
			in_frame := d[k].x > 0 && abs(d[k].y) <= d[k].x * tan_h && abs(d[k].z) <= d[k].x * tan_v
			if length(d[k]) < EYE_NEAR_MARGIN || (in_frame && d[k].x < EYE_NEAR_MARGIN + 1) {
				near += 1
			}
		}
		poly: [4][2]f32
		n := 0
		for k in 0 ..< 3 {
			a, b := d[k], d[(k + 1) % 3]
			if a.x >= CLIP {
				poly[n] = {-a.y / (a.x * tan_h), a.z / (a.x * tan_v)}
				n += 1
			}
			if (a.x >= CLIP) != (b.x >= CLIP) {
				c := a + (b - a) * ((CLIP - a.x) / (b.x - a.x))
				poly[n] = {-c.y / (CLIP * tan_h), c.z / (CLIP * tan_v)}
				n += 1
			}
		}
		edge :: proc "contextless" (a, b, p: [2]f32) -> f32 {return (b.x - a.x) * (p.y - a.y) - (b.y - a.y) * (p.x - a.x)}
		for f in 1 ..< n - 1 {
			sp := [3][2]f32{poly[0], poly[f], poly[f + 1]}
			area := edge(sp[0], sp[1], sp[2])
			if abs(area) < 1e-9 {
				continue
			}
			lo := [2]f32{clamp(min(sp[0].x, sp[1].x, sp[2].x), -2, 2), clamp(min(sp[0].y, sp[1].y, sp[2].y), -2, 2)}
			hi := [2]f32{clamp(max(sp[0].x, sp[1].x, sp[2].x), -2, 2), clamp(max(sp[0].y, sp[1].y, sp[2].y), -2, 2)}
			x0 := max(0, int(math.floor((lo.x + 1) * W / 2)))
			x1 := min(EYE_GRID.x - 1, int(math.floor((hi.x + 1) * W / 2)))
			y0 := max(0, int(math.floor((lo.y + 1) * H / 2)))
			y1 := min(EYE_GRID.y - 1, int(math.floor((hi.y + 1) * H / 2)))
			// A triangle within a cell or two holds no cell centre: its
			// corners' cells are what it covers.
			if x1 - x0 <= 1 && y1 - y0 <= 1 {
				for c in sp {
					cx, cy := int(math.floor((c.x + 1) * W / 2)), int(math.floor((c.y + 1) * H / 2))
					if cx >= 0 && cx < EYE_GRID.x && cy >= 0 && cy < EYE_GRID.y {
						grid[cy * EYE_GRID.x + cx] |= mark
					}
				}
				continue
			}
			for y in y0 ..= y1 {
				for x in x0 ..= x1 {
					p := [2]f32{(f32(x) + 0.5) * 2 / W - 1, (f32(y) + 0.5) * 2 / H - 1}
					if edge(sp[1], sp[2], p) / area >= 0 && edge(sp[2], sp[0], p) / area >= 0 && edge(sp[0], sp[1], p) / area >= 0 {
						grid[y * EYE_GRID.x + x] |= mark
					}
				}
			}
		}
		return
	}
	near, corners := 0, 0
	for p, k in scene.cover_part {
		i := k * 3
		mark := u8(p == .Upper ? 1 : (p == .Fore ? 2 : 4))
		near += raster(&grid, eye, {scene.cover[i], scene.cover[i + 1], scene.cover[i + 2]}, mark)
		corners += 3
	}
	upper, arms, subject := 0, 0, 0
	for cell in grid {
		upper += cell & 1 != 0 ? 1 : 0
		arms += cell & 3 != 0 ? 1 : 0
		subject += cell & 4 != 0 ? 1 : 0
	}
	n := f32(len(grid))
	return {f32(upper) / n, f32(arms) / n, f32(subject) / n, corners > 0 ? f32(near) / f32(corners) : 0}
}

// How much of an eye's view the upper arms, the arms and the hands with the
// weapon fill at the rest pose (fractions of the screen), and the share of
// their corners within EYE_NEAR_MARGIN of the eye.
eye_shares :: proc(a: ^Weapon_Analysis, eye: XForm) -> (upper, arms, subject, near: f32) {
	scene := eye_scene(a, rest_world(a))
	c := eye_coverage(&scene, eye)
	return c.upper, c.arms, c.subject, c.near
}

// Where the weapon's middle sits on the standard viewmodel framing (x
// right, y up, -1..1 across the screen): the lower right, its top and the
// firing hand in view, as s&box's own viewmodels sit.
EYE_WEAPON_CENTRE :: [2]f32{0.3, -0.3}

// An eye's score on a scene (lower is better); notes, when given, gets
// what holds it back.
@(private = "file")
eye_scene_score :: proc(scene: ^Eye_Scene, eye: XForm, notes: ^[dynamic]string) -> (score: f32) {
	note :: proc(notes: ^[dynamic]string, text: string) {
		if notes != nil {
			append(notes, text)
		}
	}
	inside :: proc(eye: XForm, p: Vec3) -> bool {
		sp, ahead := view_point(eye, EYE_FRAMING_FOV, p)
		return ahead > 1 && abs(sp.x) <= 1 && abs(sp.y) <= 1
	}
	hands_out := 0
	for p in scene.hands {
		hands_out += inside(eye, p) ? 0 : 1
	}
	weapon_out := 0
	centre: [2]f32
	lo_x, hi_x := f32(F32_MAX), f32(-F32_MAX)
	for v in scene.weapon {
		sp, ahead := view_point(eye, EYE_FRAMING_FOV, v)
		if !(ahead > 1 && abs(sp.x) <= 1 && abs(sp.y) <= 1) {
			weapon_out += 1
		}
		if ahead > 1 {
			centre += {clamp(sp.x, -2, 2), clamp(sp.y, -2, 2)}
			lo_x, hi_x = min(lo_x, sp.x), max(hi_x, sp.x)
		}
	}
	// Fingers cut at the screen's edge are normal; most of the hands are
	// not, and every hand out of view costs a little.
	if len(scene.hands) > 0 && hands_out > 0 {
		frac := f32(hands_out) / f32(len(scene.hands))
		score += frac + 8 * max(0, frac - 0.5)
		note(notes, fmt.tprintf("%.0f%% of the hands out of view", frac * 100))
	}
	if n := len(scene.weapon); n > 0 {
		frac := f32(weapon_out) / f32(n)
		if frac > 0 {
			score += 3 * frac
			note(notes, fmt.tprintf("%.0f%% of the weapon out of view", frac * 100))
		}
		centre /= f32(n)
		quadrant := max(0, -centre.x) + max(0, centre.y)
		if quadrant > 0 {
			score += 2 * quadrant
			note(notes, "the weapon is not in the lower right")
		}
		// Off its place on screen; low (only its top seen at the bottom
		// edge) is the usual fault of an eye right above the bore.
		off := centre - EYE_WEAPON_CENTRE
		score += 0.5 * math.sqrt(off.x * off.x + off.y * off.y) + 2 * max(0, -off.y - 0.15)
		if off.y < -0.15 {
			note(notes, "the weapon sits low on screen")
		}
		if hi_x > lo_x && hi_x - lo_x < 0.35 {
			score += 4 * (0.35 - (hi_x - lo_x))
			note(notes, "the weapon is small on screen")
		}
	}
	// The eye above the bore, so the weapon's top is seen.
	if low := 1 - (dot(eye.pos, scene.up) - dot(scene.bore, scene.up)); low > 0 {
		score += 0.5 * min(low, 8)
		note(notes, "the eye is not above the bore")
	}
	// The arms right in front of the eye fill the frame.
	near := 0
	for p in scene.arm_line {
		sp, ahead := view_point(eye, EYE_FRAMING_FOV, p)
		if (ahead > 0 && ahead < 6 && abs(sp.x) < 1.2 && abs(sp.y) < 1.2) || distance(p, eye.pos) < 2.5 {
			near += 1
		}
	}
	if len(scene.arm_line) > 0 && near > 0 {
		score += 3 * f32(near) / f32(len(scene.arm_line))
		note(notes, "the arms are right in front of the eye")
	}
	// A viewmodel shows the forearms and hands, never the upper arm against
	// the lens; the hands and the weapon fill a fair share of the screen,
	// and nothing comes close enough for the near plane to cut it.
	cover := eye_coverage(scene, eye)
	if cover.upper > EYE_UPPER_ARM_SHARE {
		score += 20 * (cover.upper - EYE_UPPER_ARM_SHARE)
		note(notes, fmt.tprintf("the upper arms fill %.0f%% of the view", cover.upper * 100))
	}
	if cover.arms > EYE_ARMS_SHARE {
		score += 8 * (cover.arms - EYE_ARMS_SHARE)
		note(notes, fmt.tprintf("the arms fill %.0f%% of the view", cover.arms * 100))
	}
	if cover.subject < EYE_SUBJECT_SHARE.x {
		score += 10 * (EYE_SUBJECT_SHARE.x - cover.subject)
		note(notes, fmt.tprintf("the hands and the weapon fill only %.0f%% of the view", cover.subject * 100))
	} else if cover.subject > EYE_SUBJECT_SHARE.y {
		score += 5 * (cover.subject - EYE_SUBJECT_SHARE.y)
		note(notes, fmt.tprintf("the hands and the weapon fill %.0f%% of the view", cover.subject * 100))
	}
	if cover.near > 0 {
		score += 1.5 + 10 * cover.near
		note(notes, fmt.tprintf("geometry within %.0f in of the eye", EYE_NEAR_MARGIN))
	}
	// Roll, upside down, and looking away from the weapon.
	look := rotate(eye.rot, UNIT_X)
	left := rotate(eye.rot, UNIT_Y)
	up := rotate(eye.rot, UNIT_Z)
	roll := math.asin(clamp(dot(left, scene.up), -1, 1)) * 180 / math.PI
	if dot(up, scene.up) < 0 {
		score += 5
		note(notes, "the view is upside down")
	} else if abs(roll) > 2 {
		score += abs(roll) / 20
		note(notes, fmt.tprintf("the view is rolled %.0f degrees", roll))
	}
	if off := v_angle_between(look, scene.forward) * 180 / math.PI; off > 30 {
		score += (off - 30) / 30
		note(notes, fmt.tprintf("the view looks %.0f degrees off the barrel", off))
	}
	return score
}

@(private = "file")
eye_score :: proc(a: ^Weapon_Analysis, world: []XForm, eye: XForm, allocator := context.allocator) -> (score: f32, problems: string) {
	scene := eye_scene(a, world)
	notes := make([dynamic]string, context.temp_allocator)
	score = eye_scene_score(&scene, eye, &notes)
	return score, strings.join(notes[:], ", ", allocator)
}

// How far the refinement moves an eye in its own frame (inches: back and
// forward, to each side, down and up) and the cost per inch it moves, so
// an eye that already frames well stays where it is.
EYE_REFINE_BACK :: f32(8)
EYE_REFINE_FORWARD :: f32(4)
EYE_REFINE_SIDE :: f32(6)
EYE_REFINE_DOWN :: f32(6)
EYE_REFINE_UP :: f32(4)
EYE_REFINE_COST :: f32(0.03)

// The eye moved, keeping its look, to where it frames the weapon best at
// the rest pose: an authored camera or a pick right above the bore shows
// only the weapon's top at the screen's bottom edge. Returns the eye
// unmoved when no place frames better.
eye_refine :: proc(a: ^Weapon_Analysis, eye: XForm) -> (refined: XForm, moved: bool) {
	world := rest_world(a)
	scene := eye_scene(a, world)
	refined = eye
	best := eye_scene_score(&scene, eye, nil)
	// Coarse, then fine around the coarse best.
	centre := Vec3{}
	for pass in 0 ..< 2 {
		step := pass == 0 ? f32(2) : f32(0.5)
		lo := pass == 0 ? Vec3{-EYE_REFINE_BACK, -EYE_REFINE_SIDE, -EYE_REFINE_DOWN} : centre - 1.5
		hi := pass == 0 ? Vec3{EYE_REFINE_FORWARD, EYE_REFINE_SIDE, EYE_REFINE_UP} : centre + 1.5
		found := centre
		for x := lo.x; x <= hi.x + 1e-4; x += step {
			for y := lo.y; y <= hi.y + 1e-4; y += step {
				for z := lo.z; z <= hi.z + 1e-4; z += step {
					offset := Vec3{x, y, z}
					candidate := XForm{eye.pos + rotate(eye.rot, offset), eye.rot}
					s := eye_scene_score(&scene, candidate, nil) + EYE_REFINE_COST * length(offset)
					if s < best - 1e-4 {
						best, refined, found, moved = s, candidate, offset, true
					}
				}
			}
		}
		centre = found
	}
	return
}

// The pose a viewmodel rests in, where its eye is judged: the first frame of
// idle, else of fire, else the last of draw, else the reference pose (which
// for a weapon without idle can be a reload's, a shotgun rolled on its side).
rest_world :: proc(a: ^Weapon_Analysis, allocator := context.temp_allocator) -> []XForm {
	for pick in ([3]struct {
			role: Animation_Role,
			last: bool,
		}{{.Idle, false}, {.Fire, false}, {.Draw, true}}) {
		g, has := a.assigned[pick.role]
		if !has {
			continue
		}
		if c := find_clip(&a.asset, g.animation); c != nil && frame_count(c^) > 0 {
			return pose_world_alloc(a.asset.skeleton, frame(c^, pick.last ? frame_count(c^) - 1 : 0), allocator)
		}
	}
	return reference_world(a, allocator)
}

// How well an eye frames the weapon on the standard viewmodel framing at
// the rest pose (lower is better) and what holds it back.
score_eye :: proc(a: ^Weapon_Analysis, eye: XForm, allocator := context.allocator) -> (score: f32, problems: string) {
	return eye_score(a, rest_world(a), eye, allocator)
}

// Where a viewmodel's firing hand and muzzle sit on the 16:9 screen (x
// right, y up, -1..1): the hand low on the right, the muzzle just below and
// right of the centre, as s&box's own viewmodels frame them.
EYE_FRAME_HAND :: [2]f32{0.34, -0.5}
EYE_FRAME_MUZZLE :: [2]f32{0.1, -0.05}
// The least distance ahead of the eye the firing hand is framed at, inches.
EYE_FRAME_MIN_AHEAD :: f32(9)

// The eye, looking along view, that puts hand and muzzle at their places on
// the screen (least squares on the two projections), moved back along the
// look when the hand would come closer than EYE_FRAME_MIN_AHEAD.
eye_framing :: proc(view: Quat, hand, muzzle: Vec3) -> (eye: Vec3, ok: bool) {
	tan_h := math.tan(EYE_FRAMING_FOV * math.PI / 360)
	tan_v := tan_h * 9 / 16
	to_view := conj(view)
	// Rows a.e = b for the eye e in the view's frame (x ahead, y left, z up).
	ata: matrix[3, 3]f32
	atb: [3]f32
	add :: proc(ata: ^matrix[3, 3]f32, atb: ^[3]f32, row: [3]f32, b: f32) {
		for i in 0 ..< 3 {
			for j in 0 ..< 3 {
				ata[i, j] += row[i] * row[j]
			}
			atb[i] += row[i] * b
		}
	}
	for p in ([2]struct {
			q: Vec3,
			s: [2]f32,
		}{{rotate(to_view, hand), EYE_FRAME_HAND}, {rotate(to_view, muzzle), EYE_FRAME_MUZZLE}}) {
		add(&ata, &atb, {p.s.x * tan_h, 1, 0}, p.q.y + p.s.x * tan_h * p.q.x)
		add(&ata, &atb, {p.s.y * tan_v, 0, -1}, -p.q.z + p.s.y * tan_v * p.q.x)
	}
	if abs(linalg.determinant(ata)) < 1e-6 {
		return
	}
	e := linalg.inverse(ata) * atb
	if ahead := rotate(to_view, hand).x - e.x; ahead < EYE_FRAME_MIN_AHEAD {
		e.x -= EYE_FRAME_MIN_AHEAD - ahead
	}
	return rotate(view, Vec3(e)), true
}

// The middle of the shoulders and the arms' frame there: X along the
// reach, Y from the right shoulder to the left, Z up across them.
shoulder_frame :: proc(a: ^Weapon_Analysis, world: []XForm) -> (origin: Vec3, frame: Quat, ok: bool) {
	r, l, has_r, has_l := arm_hands(a)
	if !has_r || !has_l || r.upper_arm < 0 || l.upper_arm < 0 {
		return
	}
	origin = (world[r.upper_arm].pos + world[l.upper_arm].pos) * 0.5
	left := world[l.upper_arm].pos - world[r.upper_arm].pos
	reach := (world[r.hand].pos + world[l.hand].pos) * 0.5 - origin
	if length(left) < 1e-4 || length(reach - normalize(left) * dot(reach, normalize(left))) < 1e-4 {
		return
	}
	return origin, from_axes(reach, left), true
}

// The frame a viewmodel's eye looks in at a pose: along the barrel, level
// against the file's up.
eye_frame :: proc(a: ^Weapon_Analysis, world: []XForm) -> Quat {
	return level_view(rest_forward(a, world), file_up(a))
}

// Every candidate eye for a file without a usable camera, scored at the
// rest pose (lowest first). with_cameras adds the file's camera bones'
// places, which the library rejects when their authored view misses the
// hands.
eye_candidates :: proc(a: ^Weapon_Analysis, with_cameras := true, allocator := context.allocator) -> []Eye_Candidate {
	world := rest_world(a)
	out := make([dynamic]Eye_Candidate, allocator)
	view := eye_frame(a, world)
	lib, lib_source := library_eye(a, world)
	append(&out, Eye_Candidate{name = fmt.aprintf("the library's rule (%s)", lib_source, allocator = allocator), eye = lib})
	append(&out, Eye_Candidate{name = "the file's origin, looking down the barrel", eye = {a.source_origin, view}})
	if origin, _, ok := shoulder_frame(a, world); ok {
		append(&out, Eye_Candidate{name = "above the shoulders, looking down the barrel", eye = {origin + rotate(view, EYE_FROM_SHOULDERS), view}})
	}
	if r, _, has_r, _ := arm_hands(a); has_r {
		// Forward from the trigger hand, left and up from the weapon's
		// centre line at its rear, in the level view's frame.
		reference := reference_world(a)
		move := compose(world[a.root_bone], inverse(reference[a.root_bone]))
		c := b_center(a.weapon_bounds)
		line := transform_point(move, {a.weapon_bounds.min.x, c.y, c.z})
		local_hand := rotate(conj(view), world[r.hand].pos - line)
		at := line + rotate(view, Vec3{local_hand.x + EYE_BEHIND_HAND, EYE_ABOVE_LINE.x, EYE_ABOVE_LINE.y})
		append(&out, Eye_Candidate{name = "behind the trigger hand, above the weapon", eye = {at, view}})
		muzzle := transform_point(move, a.bore_end)
		if framed, ok := eye_framing(view, world[r.hand].pos, muzzle); ok {
			append(&out, Eye_Candidate{name = "framed like a viewmodel (the firing hand low right, the muzzle below the centre)", eye = {framed, view}})
		}
	}
	if with_cameras {
		s := &a.asset.skeleton
		for b, i in s.bones {
			lower := strings.to_lower(b.name, context.temp_allocator)
			if !is_camera_name(b.name) || strings.contains(lower, "target") {
				continue
			}
			// A camera aimed at a target bone looks at it.
			look := view
			how := "looking down the barrel"
			aimed := false
			for t, k in s.bones {
				tl := strings.to_lower(t.name, context.temp_allocator)
				if k != i && strings.contains(tl, "target") && (strings.has_prefix(tl, lower) || strings.contains(tl, "cam")) && distance(world[k].pos, world[i].pos) > 1 {
					look = level_view(world[k].pos - world[i].pos, file_up(a))
					how = fmt.tprintf("looking at %s", t.name)
					aimed = true
					break
				}
			}
			append(&out, Eye_Candidate{name = fmt.aprintf("the file's camera bone %s, %s", b.name, how, allocator = allocator), eye = {world[i].pos, look}, aimed = aimed})
		}
	}
	for &c in out {
		c.score, c.problems = eye_score(a, world, c.eye, allocator)
	}
	slice.stable_sort_by(out[:], proc(x, y: Eye_Candidate) -> bool {return x.score < y.score})
	return out[:]
}

// The automatic eye of a file without a usable camera: the best candidate,
// or a camera bone aimed at a target when it frames nearly as well.
auto_eye :: proc(a: ^Weapon_Analysis) -> (eye: XForm, source: string) {
	candidates := eye_candidates(a, allocator = context.temp_allocator)
	best := candidates[0]
	for c in candidates {
		if c.aimed && c.score <= candidates[0].score + EYE_CAMERA_MARGIN {
			best = c
			break
		}
	}
	return best.eye, fmt.aprintf("%s, picked automatically", best.name)
}

// An eye's rotation from s&box angles in degrees (pitch down, yaw left, roll).
eye_rotation :: proc "contextless" (angles: Vec3) -> Quat {
	r :: math.PI / 180
	return q_normalize(q_mul(q_mul(axis_angle(UNIT_Z, angles.y * r), axis_angle(UNIT_Y, angles.x * r)), axis_angle(UNIT_X, angles.z * r)))
}

// s&box angles in degrees (pitch, yaw, roll) of an eye's rotation.
eye_angles :: proc "contextless" (q: Quat) -> Vec3 {
	f := rotate(q, UNIT_X)
	left := rotate(q, UNIT_Y)
	d :: 180 / math.PI
	pitch := math.asin(clamp(-f.z, -1, 1)) * d
	yaw := math.atan2(f.y, f.x) * d
	// Roll: the left axis against the level left of this look.
	level := level_view(f)
	level_left := rotate(level, UNIT_Y)
	level_up := rotate(level, UNIT_Z)
	roll := math.atan2(dot(left, level_up), dot(left, level_left)) * d
	return {pitch, yaw, roll}
}

// The eye a viewmodel is placed for: the file's camera when it sees the
// hands, else the automatic pick, moved to frame the weapon when it frames
// it badly; camera is "" without one.
first_person_eye :: proc(a: ^Weapon_Analysis) -> (eye: XForm, source: string, camera: string) {
	c := find_camera(a)
	_, eye, source = eye_of(a, c)
	if refined, moved := eye_refine(a, eye); moved {
		offset := rotate(conj(eye.rot), refined.pos - eye.pos)
		source = fmt.aprintf("%s, moved %.1f in back, %.1f in left and %.1f in up to frame the weapon", source, -offset.x, offset.y, offset.z)
		eye = refined
	}
	return eye, source, c >= 0 ? a.asset.skeleton.bones[c].name : ""
}

@(private = "file")
eye_of :: proc(a: ^Weapon_Analysis, camera: int) -> (axes: Quat, eye: XForm, source: string) {
	world := reference_world(a)
	s := &a.asset.skeleton
	center := b_center(a.weapon_bounds)
	if camera < 0 {
		e, src := auto_eye(a)
		return QUAT_IDENTITY, e, src
	}
	cam := world[camera]
	name := s.bones[camera].name
	if authored, ok := a.asset.camera_views[name]; ok {
		look := normalize(rotate(cam.rot, authored.forward))
		above := rotate(cam.rot, authored.up)
		view := from_axes(look, normalize(cross(above, look)))
		return q_normalize(conj(cam.rot) * view), {cam.pos, view}, fmt.aprintf("camera %s", name)
	}
	to_weapon := center - cam.pos
	to_weapon = length(to_weapon) > 1e-3 ? normalize(to_weapon) : UNIT_X
	axes_list: [6]Vec3
	for v, i in ([6]Vec3{UNIT_X, -UNIT_X, UNIT_Y, -UNIT_Y, UNIT_Z, -UNIT_Z}) {
		axes_list[i] = rotate(cam.rot, v)
	}
	seen := make([dynamic]Vec3, context.temp_allocator)
	for side in Side {
		if hand, ok := hand_rig_build(s, side, context.temp_allocator); ok && hand.hand < len(a.arm_bones) && a.arm_bones[hand.hand] {
			append(&seen, world[hand.hand].pos, world[hand.lower_arm].pos)
			for f in hand.fingers {
				for j in f.joints {
					append(&seen, world[j].pos)
				}
			}
		}
	}
	for _ in 0 ..< max(5, len(seen) / 2) {
		append(&seen, center)
	}
	sights := make([dynamic]Vec3, context.temp_allocator)
	for p in seen {
		if distance(p, cam.pos) > 1 {
			append(&sights, normalize(p - cam.pos))
		}
	}
	in_view :: proc(sights: []Vec3, axis: Vec3) -> int {
		n := 0
		for d in sights {
			if dot(d, axis) > 0.8 {
				n += 1
			}
		}
		return n
	}
	forward := axes_list[0]
	for v in axes_list[1:] {
		a1, a0 := in_view(sights[:], v), in_view(sights[:], forward)
		if a1 > a0 || (a1 == a0 && dot(v, to_weapon) > dot(forward, to_weapon)) {
			forward = v
		}
	}
	if in_view(sights[:], forward) == 0 {
		if len(sights) > 0 {
			sum: Vec3
			for d in sights {
				sum += d
			}
			forward = normalize(sum)
		} else {
			forward = to_weapon
		}
	}
	up := UNIT_Z
	best := -F32_MAX
	for v in axes_list {
		if abs(dot(v, forward)) < 0.5 && v.z > best {
			up, best = v, v.z
		}
	}
	view := from_axes(forward, cross(up, forward))
	return q_normalize(conj(cam.rot) * view), {cam.pos, view}, fmt.aprintf("camera bone %s", name)
}

// The file's own arms as a viewmodel: every bone the shown triangles, the
// camera and the kept names use, with their ancestors, and the mesh with
// its real skin weights. Built from the bind pose (the analysis re-poses
// rigidly, which bends skinned arms), placed in canonical space.
first_person_build :: proc(a: ^Weapon_Analysis, keep_names: []string = nil, allocator := context.allocator) -> (fp: First_Person_Rig, ok: bool) {
	context.allocator = allocator
	if a.arm_count == 0 {
		return
	}
	triangles := viewmodel_triangles(a)
	if len(triangles) == 0 {
		return
	}
	source := &a.asset
	s := &source.skeleton
	mesh := source.mesh
	keep := make([]bool, len(s.bones), context.temp_allocator)
	up :: proc(s: ^Skeleton, keep: []bool, bone: int) {
		for b := bone; b >= 0 && !keep[b]; b = s.bones[b].parent {
			keep[b] = true
		}
	}
	for t in triangles {
		for k in 0 ..< 3 {
			vb := int(mesh.vertex_bone[mesh.indices[t * 3 + k]])
			if vb >= 0 {
				up(s, keep, vb)
			}
			if mesh.joints != nil {
				v := mesh.indices[t * 3 + k]
				for j in 0 ..< 4 {
					if mesh.weights[v][j] > 0 && mesh.joints[v][j] >= 0 && int(mesh.joints[v][j]) < len(s.bones) {
						up(s, keep, int(mesh.joints[v][j]))
					}
				}
			}
		}
	}
	camera := find_camera(a)
	if camera >= 0 {
		up(s, keep, camera)
	}
	for name in keep_names {
		if name != "" {
			if i := index_of(s^, name); i >= 0 {
				up(s, keep, i)
			}
		}
	}
	any_kept := false
	for k in keep {
		any_kept ||= k
	}
	if !any_kept {
		up(s, keep, 0)
	}
	// The bind pose in canonical space: the source as loaded, moved where the
	// analysis moved the re-posed copy, turned, scaled and centred.
	loaded := a.source
	bind := loaded^
	if reference := find_clip(loaded, a.reference_clip); reference != nil {
		arms, _ := find_arm_bones(&loaded.skeleton, context.temp_allocator)
		dropped := make([dynamic]string, context.temp_allocator)
		tris := weapon_triangles(loaded, arms, &dropped, context.temp_allocator)
		root := len(tris) > 0 ? weapon_root(loaded, arms, tris) : 0
		posed := asset_with_reference_pose(loaded, reference, a.reference_frame, context.temp_allocator)
		back := compose(loaded.skeleton.rest_world[root], inverse(posed.skeleton.rest_world[root]))
		bind = asset_moved(loaded, back, context.temp_allocator)
	}
	if abs(a.scale - 1) > 1e-6 || abs(a.model_to_canonical.w) < 0.99999 {
		bind = asset_transformed(&bind, a.model_to_canonical, a.scale, context.temp_allocator)
	}
	if length(a.canonical_offset) > 1e-6 {
		bind = asset_moved(&bind, {a.canonical_offset, QUAT_IDENTITY}, context.temp_allocator)
	}
	bs := &bind.skeleton
	// The kept bones, by name, in the bind skeleton's order.
	defs := make([dynamic]Bone_Def, context.temp_allocator)
	for b in bs.bones {
		i := index_of(s^, b.name)
		if i < 0 || !keep[i] {
			continue
		}
		append(&defs, Bone_Def{b.name, b.parent >= 0 ? bs.bones[b.parent].name : "", b.rest})
	}
	export_skeleton, error := skeleton_create(defs[:])
	if error != "" {
		return
	}
	bind_map := make([]int, len(bs.bones), context.temp_allocator)
	for b, i in bs.bones {
		bind_map[i] = index_of(export_skeleton, b.name)
	}
	nearest :: proc(bs: ^Skeleton, bind_map: []int, b: int) -> i32 {
		for x := b; x >= 0; x = bs.bones[x].parent {
			if bind_map[x] >= 0 {
				return i32(bind_map[x])
			}
		}
		return 0
	}
	bmesh := bind.mesh
	vertex_bone := make([]i32, len(bmesh.vertex_bone))
	joints := make([][4]i32, len(bmesh.vertex_bone))
	weights := make([][4]f32, len(bmesh.vertex_bone))
	for vb, v in bmesh.vertex_bone {
		vertex_bone[v] = vb >= 0 && int(vb) < len(bs.bones) ? nearest(bs, bind_map, int(vb)) : 0
		joints[v] = {vertex_bone[v], 0, 0, 0}
		weights[v] = {1, 0, 0, 0}
		if bmesh.joints != nil && bmesh.weights != nil {
			total: f32
			jw: [4]i32
			ww: [4]f32
			for k in 0 ..< 4 {
				j := bmesh.joints[v][k]
				w := bmesh.weights[v][k]
				if w > 0 && j >= 0 && int(j) < len(bs.bones) {
					jw[k] = nearest(bs, bind_map, int(j))
					ww[k] = w
					total += w
				}
			}
			if total > 1e-6 {
				joints[v] = jw
				weights[v] = ww / total
			}
		}
	}
	export_mesh := mesh_with_vertices(bmesh, bmesh.positions, vertex_bone, nil)
	export_mesh.joints = joints
	export_mesh.weights = weights
	ne := len(export_skeleton.bones)
	clips := make([]Clip, len(bind.clips))
	for c, k in bind.clips {
		frames := frame_count(c)
		out := c
		out.bones = ne
		out.frames = make([]XForm, frames * ne)
		for f in 0 ..< frames {
			locals := frame(c, f)
			for i in 0 ..< min(len(locals), len(bind_map)) {
				if bind_map[i] >= 0 {
					out.frames[f * ne + bind_map[i]] = locals[i]
				}
			}
		}
		clips[k] = out
	}
	axes, eye, eye_source := eye_of(a, camera)
	fp = {
		asset = {
			name = source.name,
			kind = source.kind,
			source_path = source.source_path,
			skeleton = export_skeleton,
			mesh = export_mesh,
			clips = clips,
			attachments = source.attachments,
			camera_views = source.camera_views,
		},
		triangles = triangles,
		camera_bone = camera >= 0 ? strings.clone(s.bones[camera].name) : "",
		camera_axes = axes,
		eye = eye,
		eye_source = eye_source,
	}
	return fp, true
}
