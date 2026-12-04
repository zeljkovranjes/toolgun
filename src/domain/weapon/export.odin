package weapon

import "core:fmt"
import "core:math"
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

export_rig_build :: proc(a: ^Weapon_Analysis, keep_names: []string = nil, allocator := context.allocator) -> Export_Rig {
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
	// Clips: every kept bone relative to its new parent, frame by frame,
	// the body held at its rest placement.
	ne := len(export_skeleton.bones)
	clips := make([]Clip, len(source.clips))
	world := make([]XForm, n, context.temp_allocator)
	for c, k in source.clips {
		frames := frame_count(c)
		out := c
		out.bones = ne
		out.frames = make([]XForm, frames * ne)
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
		}
		clips[k] = out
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

@(private = "file")
eye_of :: proc(a: ^Weapon_Analysis, camera: int) -> (axes: Quat, eye: XForm, source: string) {
	world := reference_world(a)
	s := &a.asset.skeleton
	center := b_center(a.weapon_bounds)
	_, has_eyes := eye_point(s, world)
	if camera < 0 && !has_eyes {
		if ax, e, src, ok := arms_eye(a, world); ok {
			return ax, e, src
		}
	}
	if camera < 0 {
		if eyes, ok := eye_point(s, world); ok {
			framed := Vec3{eyes.x, max(eyes.y, a.bore_start.y + VIEW_LEFT_OF_BORE), min(eyes.z, a.bore_start.z + VIEW_ABOVE_BORE)}
			return QUAT_IDENTITY, {framed, QUAT_IDENTITY}, "the character's eyes, framed like a viewmodel"
		}
		o := a.source_origin
		b := a.weapon_bounds
		to_object := b_center(b) - o
		d := length(to_object)
		if o.x < b_center(b).x - 1 && d > 3 && d < 48 && o.z > b.min.z - 2 && abs(to_object.y) < to_object.x * 1.2 && to_object.z < to_object.x {
			return QUAT_IDENTITY, {o, QUAT_IDENTITY}, "the file's origin"
		}
		rear := Vec3{a.weapon_bounds.min.x, a.bore_start.y, a.bore_start.z}
		return QUAT_IDENTITY, {rear + {-6, 6, 5}, QUAT_IDENTITY}, "behind the weapon"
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
