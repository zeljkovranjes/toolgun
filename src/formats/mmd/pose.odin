package mmd

import "base:runtime"
import "core:math"
import "core:math/linalg"
import "core:slice"
import "core:strings"

import "../model"

// Bakes a motion onto a model's skeleton (skeleton_of(m)) at 30 fps: each
// frame's Bezier-interpolated keys, then its bone morphs, append bones and IK
// as MMD evaluates them. Bones the motion does not name hold their rest.
bake :: proc(m: Model, motion: Motion, skeleton: model.Skeleton, allocator := context.allocator) -> (clip: model.Clip) {
	context.allocator = allocator
	n := len(m.bones)
	frames := motion_frames(motion)
	clip = {
		fps          = FPS,
		frames       = frames,
		bone_count   = n,
		translations = make([][3]f32, frames * n),
		rotations    = make([]quaternion128, frames * n),
		scales       = make([][3]f32, frames * n),
	}
	context.allocator = context.temp_allocator

	bone_of := make(map[string]int, n)
	for b, i in m.bones {
		bone_of[b.name] = i
	}
	// Per bone its track (-1 for none) and the key the clock has reached.
	track := make([]int, n)
	slice.fill(track, -1)
	cursor := make([]int, n)
	for t, i in motion.bone_tracks {
		if b, ok := bone_of[t.name]; ok && t.count > 0 {
			track[b] = i
		}
	}
	morph_of := make(map[string]int, len(m.morphs))
	for morph, i in m.morphs {
		morph_of[morph.name] = i
	}
	// Morph tracks that move bones, through groups or directly.
	Morph_Track :: struct {
		morph:  int,
		track:  Track,
		cursor: int,
	}
	morph_tracks := make([dynamic]Morph_Track)
	for t in motion.morph_tracks {
		if i, ok := morph_of[t.name]; ok && moves_bones(m, i, 0) {
			append(&morph_tracks, Morph_Track{i, t, 0})
		}
	}
	// IK bones in evaluation order, each with its on/off track.
	order := make([]int, n)
	for &o, i in order {
		o = i
	}
	layers := make([]int, n)
	for b, i in m.bones {
		layers[i] = b.layer
	}
	sort_by_layer(order, layers)
	ik_track := make([]int, n)
	slice.fill(ik_track, -1)
	for t, i in motion.ik_tracks {
		if b, ok := bone_of[t.name]; ok {
			ik_track[b] = i
		}
	}

	rest := make([]model.Transform, n)
	for b, i in skeleton.bones {
		rest[i] = b.rest
	}
	pose := make([]model.Transform, n)
	world := make([]model.Transform, n)
	state := make([]u8, n)
	for f in 0 ..< frames {
		copy(pose, rest)
		for t, b in track {
			if t < 0 {
				continue
			}
			keys := motion.bone_keys[motion.bone_tracks[t].first:][:motion.bone_tracks[t].count]
			translation, rotation := sample_bone(keys, &cursor[b], f)
			pose[b].translation += translation
			pose[b].rotation = rotation
		}
		for &mt in morph_tracks {
			keys := motion.morph_keys[mt.track.first:][:mt.track.count]
			if w := sample_morph(keys, &mt.cursor, f); w != 0 {
				apply_bone_morph(m, mt.morph, w, pose, 0)
			}
		}
		slice.zero(state)
		for b in order {
			append_bone(m, b, pose, rest, state)
		}
		for b in order {
			bone := m.bones[b]
			if bone.ik_target < 0 || len(bone.ik_links) == 0 || !ik_enabled(motion, ik_track[b], f) {
				continue
			}
			solve_ik(m, b, pose, world)
		}
		base := f * n
		for p, i in pose {
			clip.translations[base + i] = p.translation
			clip.rotations[base + i] = p.rotation
			clip.scales[base + i] = {1, 1, 1}
		}
	}
	clip.morphs = bake_morphs(m, motion, morph_of, frames, allocator)
	return clip
}

// A model's vertex morphs, dense, as its mesh's; read leaves them out.
mesh_morphs :: proc(m: Model, allocator := context.allocator) -> []model.Morph {
	context.allocator = allocator
	out := make([dynamic]model.Morph)
	for morph in m.morphs {
		if len(morph.vertices) == 0 {
			continue
		}
		deltas := make([][3]f32, len(m.mesh.positions))
		for v, i in morph.vertices {
			deltas[v] += morph.offsets[i]
		}
		append(&out, model.Morph{name = morph.name, deltas = deltas})
	}
	return out[:]
}

// How a motion moves the vertex morphs (as mesh_morphs numbers them), itself
// or through group morphs.
@(private)
bake_morphs :: proc(m: Model, motion: Motion, morph_of: map[string]int, frames: int, allocator := context.allocator) -> []model.Morph_Track {
	place := make([]int, len(m.morphs), context.temp_allocator)
	count := 0
	for morph, i in m.morphs {
		place[i] = -1
		if len(morph.vertices) > 0 {
			place[i] = count
			count += 1
		}
	}
	weights := make([][]f32, count, context.temp_allocator)
	add :: proc(m: Model, morph: int, w: f32, frame, frames: int, place: []int, weights: [][]f32, depth: int, allocator: runtime.Allocator) {
		if depth > 16 {
			return
		}
		if at := place[morph]; at >= 0 {
			if weights[at] == nil {
				weights[at] = make([]f32, frames, allocator)
			}
			weights[at][frame] += w
		}
		for g in m.morphs[morph].groups {
			add(m, g.morph, w * g.weight, frame, frames, place, weights, depth + 1, allocator)
		}
	}
	for t in motion.morph_tracks {
		morph, ok := morph_of[t.name]
		if !ok || t.count == 0 {
			continue
		}
		keys := motion.morph_keys[t.first:][:t.count]
		cursor := 0
		for f in 0 ..< frames {
			if w := sample_morph(keys, &cursor, f); w != 0 {
				add(m, morph, w, f, frames, place, weights, 0, allocator)
			}
		}
	}
	tracks := make([dynamic]model.Morph_Track, allocator)
	for w, i in weights {
		if w != nil {
			append(&tracks, model.Morph_Track{0, i, w})
		}
	}
	return tracks[:]
}

@(private)
sort_by_layer :: proc(order, layers: []int) {
	// Insertion sort: stable, and layers are nearly always already in order.
	for i in 1 ..< len(order) {
		v := order[i]
		j := i
		for j > 0 && layers[order[j - 1]] > layers[v] {
			order[j] = order[j - 1]
			j -= 1
		}
		order[j] = v
	}
}

@(private)
moves_bones :: proc(m: Model, morph, depth: int) -> bool {
	if depth > 16 {
		return false
	}
	if len(m.morphs[morph].bones) > 0 {
		return true
	}
	for g in m.morphs[morph].groups {
		if moves_bones(m, g.morph, depth + 1) {
			return true
		}
	}
	return false
}

@(private)
apply_bone_morph :: proc(m: Model, morph: int, weight: f32, pose: []model.Transform, depth: int) {
	if depth > 16 {
		return
	}
	for o in m.morphs[morph].bones {
		pose[o.bone].translation += o.translation * weight
		pose[o.bone].rotation = linalg.normalize(pose[o.bone].rotation * quat_pow(o.rotation, weight))
	}
	for g in m.morphs[morph].groups {
		apply_bone_morph(m, g.morph, weight * g.weight, pose, depth + 1)
	}
}

// A bone takes a share of its append parent's rotation and movement.
@(private)
append_bone :: proc(m: Model, b: int, pose, rest: []model.Transform, state: []u8) {
	if state[b] != 0 {
		// Done, or a cycle, which MMD itself leaves unresolved.
		return
	}
	state[b] = 1
	bone := m.bones[b]
	if source := bone.append_parent; source >= 0 {
		append_bone(m, source, pose, rest, state)
		if .Append_Rotation in bone.flags {
			pose[b].rotation = linalg.normalize(pose[b].rotation * quat_pow(pose[source].rotation, bone.append_weight))
		}
		if .Append_Translate in bone.flags {
			pose[b].translation += (pose[source].translation - rest[source].translation) * bone.append_weight
		}
	}
	state[b] = 2
}

@(private)
ik_enabled :: proc(motion: Motion, track, frame: int) -> bool {
	if track < 0 {
		return true
	}
	t := motion.ik_tracks[track]
	enabled := true
	for k in motion.ik_keys[t.first:][:t.count] {
		if k.frame > frame {
			break
		}
		enabled = k.enabled
	}
	return enabled
}

// Cyclic coordinate descent: each link in turn turns the effector toward the
// IK bone, within the step and joint limits.
@(private)
solve_ik :: proc(m: Model, ik: int, pose, world: []model.Transform) {
	bone := m.bones[ik]
	for p, i in pose {
		parent := m.bones[i].parent
		world[i] = parent < 0 ? p : model.transform_mul(world[parent], p)
	}
	goal := world[ik].translation
	effector := bone.ik_target
	max_angle := clamp(bone.ik_limit, 0, PI)
	lowest := effector
	for link in bone.ik_links {
		lowest = min(lowest, link.bone)
	}
	for _ in 0 ..< clamp(bone.ik_iterations, 0, 128) {
		for link in bone.ik_links {
			if linalg.length2(goal - world[effector].translation) < 1e-4 {
				return
			}
			joint := link.bone
			inverse := linalg.quaternion_inverse(world[joint].rotation)
			from := model.rotate(inverse, world[effector].translation - world[joint].translation)
			to := model.rotate(inverse, goal - world[joint].translation)
			if linalg.length2(from) < 1e-10 || linalg.length2(to) < 1e-10 {
				continue
			}
			from = linalg.normalize(from)
			to = linalg.normalize(to)
			angle := min(math.acos(clamp(linalg.dot(from, to), -1, 1)), max_angle)
			if angle < 1e-6 {
				continue
			}
			axis := linalg.cross(from, to)
			if linalg.length2(axis) < 1e-10 {
				axis = linalg.cross(from, abs(from.x) < 0.9 ? [3]f32{1, 0, 0} : [3]f32{0, 0, 1})
			}
			rotation := linalg.normalize(pose[joint].rotation * linalg.quaternion_angle_axis_f32(angle, linalg.normalize(axis)))
			if link.limited {
				rotation = limit(rotation, link)
			}
			pose[joint].rotation = rotation
			// Bones from the lowest link to the effector are all that moved.
			for i in min(joint, lowest) ..= effector {
				parent := m.bones[i].parent
				world[i] = parent < 0 ? pose[i] : model.transform_mul(world[parent], pose[i])
			}
		}
	}
}

// A link's Euler XYZ limits, authored in MMD's left-handed frame.
@(private)
limit :: proc(value: quaternion128, link: Ik_Link) -> quaternion128 {
	q := rotation_to_right(value)
	angles := [3]f32 {
		math.atan2(2 * (q.w * q.x + q.y * q.z), 1 - 2 * (q.x * q.x + q.y * q.y)),
		math.asin(clamp(2 * (q.w * q.y - q.z * q.x), -1, 1)),
		math.atan2(2 * (q.w * q.z + q.x * q.y), 1 - 2 * (q.y * q.y + q.z * q.z)),
	}
	// A straight knee has no bend direction: reflect it into the allowed half.
	if link.maximum.x <= 0 && angles.x > 0 {
		angles.x = -angles.x
	}
	angles = linalg.clamp(angles, link.minimum, link.maximum)
	r :=
		linalg.quaternion_angle_axis_f32(angles.z, {0, 0, 1}) *
		linalg.quaternion_angle_axis_f32(angles.y, {0, 1, 0}) *
		linalg.quaternion_angle_axis_f32(angles.x, {1, 0, 0})
	return rotation_to_right(linalg.normalize(r))
}

@(private)
sample_bone :: proc(keys: []Bone_Key, cursor: ^int, frame: int) -> (translation: [3]f32, rotation: quaternion128) {
	c := cursor^
	if c >= len(keys) || keys[c].frame > frame {
		c = 0
	}
	for c + 1 < len(keys) && keys[c + 1].frame <= frame {
		c += 1
	}
	cursor^ = c
	a := keys[c]
	if frame <= a.frame || c + 1 == len(keys) {
		return a.translation, a.rotation
	}
	b := keys[c + 1]
	t := f32(frame - a.frame) / f32(b.frame - a.frame)
	if b.linear {
		return math.lerp(a.translation, b.translation, t), slerp(a.rotation, b.rotation, t)
	}
	delta := b.translation - a.translation
	translation = a.translation + delta * [3]f32{curve(b.curve, 0, t), curve(b.curve, 1, t), curve(b.curve, 2, t)}
	return translation, slerp(a.rotation, b.rotation, curve(b.curve, 3, t))
}

@(private)
sample_morph :: proc(keys: []Morph_Key, cursor: ^int, frame: int) -> f32 {
	c := cursor^
	if c >= len(keys) || keys[c].frame > frame {
		c = 0
	}
	for c + 1 < len(keys) && keys[c + 1].frame <= frame {
		c += 1
	}
	cursor^ = c
	a := keys[c]
	if frame <= a.frame || c + 1 == len(keys) {
		return a.weight
	}
	b := keys[c + 1]
	return math.lerp(a.weight, b.weight, f32(frame - a.frame) / f32(b.frame - a.frame))
}

// MMD's cubic Bezier from (0,0) to (1,1): the curve's y where its x is time.
@(private)
curve :: proc(c: [16]u8, channel: int, time: f32) -> f32 {
	x1, y1 := f32(c[channel]) / 127, f32(c[channel + 4]) / 127
	x2, y2 := f32(c[channel + 8]) / 127, f32(c[channel + 12]) / 127
	if x1 == y1 && x2 == y2 {
		return time
	}
	bezier :: #force_inline proc(t, a, b: f32) -> f32 {
		s := 1 - t
		return 3 * s * s * t * a + 3 * s * t * t * b + t * t * t
	}
	lo, hi: f32 = 0, 1
	for _ in 0 ..< 20 {
		t := (lo + hi) * 0.5
		if bezier(t, x1, x2) < time {
			lo = t
		} else {
			hi = t
		}
	}
	return bezier((lo + hi) * 0.5, y1, y2)
}

// The short way from a to b.
@(private)
slerp :: proc(a, b: quaternion128, t: f32) -> quaternion128 {
	b := b
	d := a.x * b.x + a.y * b.y + a.z * b.z + a.w * b.w
	if d < 0 {
		b, d = -b, -d
	}
	if d > 0.9995 {
		return linalg.normalize(a + (b - a) * quaternion128(t))
	}
	theta := math.acos(d)
	s := math.sin(theta)
	wa, wb := math.sin((1 - t) * theta) / s, math.sin(t * theta) / s
	return a * quaternion128(wa) + b * quaternion128(wb)
}

// q raised to t: the identity slerped toward q, t may be negative or past 1.
@(private)
quat_pow :: proc(q: quaternion128, t: f32) -> quaternion128 {
	q := q
	if q.w < 0 {
		q = -q
	}
	v := [3]f32{q.x, q.y, q.z}
	s := linalg.length(v)
	if s < 1e-7 {
		return 1
	}
	angle := math.atan2(s, q.w) * t
	axis := v / s * math.sin(angle)
	return quaternion(x = axis.x, y = axis.y, z = axis.z, w = math.cos(angle))
}

// Whether a motion moves any bone or morph of a model.
@(private)
motion_fits :: proc(m: Model, motion: Motion) -> bool {
	for t in motion.bone_tracks {
		for b in m.bones {
			if b.name == t.name {
				return true
			}
		}
	}
	for t in motion.morph_tracks {
		for morph in m.morphs {
			if morph.name == t.name {
				return true
			}
		}
	}
	return false
}

// A generic humanoid in MMD's units and names, for a motion with no model:
// optional bones exist when the motion moves them.
standard_model :: proc(motion: Motion) -> (m: Model) {
	Builder :: struct {
		bones:  [dynamic]Bone,
		motion: Motion,
	}
	has :: proc(b: ^Builder, name: string) -> bool {
		for t in b.motion.bone_tracks {
			if t.name == name {
				return true
			}
		}
		return false
	}
	has_any :: proc(b: ^Builder, name: string) -> bool {
		if has(b, name) {
			return true
		}
		for t in b.motion.ik_tracks {
			if t.name == name {
				return true
			}
		}
		return false
	}
	// The first of a bone's spellings the motion uses.
	pick :: proc(b: ^Builder, names: ..string) -> string {
		for n in names {
			if has_any(b, n) {
				return n
			}
		}
		return names[0]
	}
	add :: proc(b: ^Builder, name: string, parent: int, position: [3]f32) -> int {
		append(&b.bones, Bone{name = name, parent = parent, position = to_right(position), append_parent = -1, ik_target = -1})
		return len(b.bones) - 1
	}
	optional :: proc(b: ^Builder, name: string, parent: int, position: [3]f32) -> int {
		return has(b, name) ? add(b, name, parent, position) : parent
	}
	b := Builder {
		motion = motion,
	}
	root := add(&b, "全ての親", -1, {})
	center := add(&b, "センター", root, {0, 8, 0})
	groove := optional(&b, "グルーブ", center, {0, 8, 0})
	waist := optional(&b, "腰", groove, {0, 11.5, 0})
	hips := add(&b, "下半身", waist, {0, 11.5, 0})
	spine := add(&b, "上半身", waist, {0, 12, 0})
	spine = optional(&b, pick(&b, "上半身2", "上半身２"), spine, {0, 14, 0})
	spine = optional(&b, pick(&b, "上半身3", "上半身３"), spine, {0, 15, 0})
	neck := add(&b, "首", spine, {0, 16, 0})
	head := add(&b, "頭", neck, {0, 17.3, 0})
	eyes := optional(&b, "両目", head, {0, 18, -0.7})

	Side :: struct {
		prefix: string,
		x:      f32,
		// Spellings by finger joint, full-width digits first.
		thumb:  [3][2]string,
		finger: [4][3][2]string,
		names:  [16]string,
	}
	sides := [2]Side {
		{
			prefix = "左",
			x = 1,
			thumb = {{"左親指０", "左親指0"}, {"左親指１", "左親指1"}, {"左親指２", "左親指2"}},
			finger = {
				{{"左人指１", "左人指1"}, {"左人指２", "左人指2"}, {"左人指３", "左人指3"}},
				{{"左中指１", "左中指1"}, {"左中指２", "左中指2"}, {"左中指３", "左中指3"}},
				{{"左薬指１", "左薬指1"}, {"左薬指２", "左薬指2"}, {"左薬指３", "左薬指3"}},
				{{"左小指１", "左小指1"}, {"左小指２", "左小指2"}, {"左小指３", "左小指3"}},
			},
			names = {
				"左目", "左肩P", "左肩", "左肩C", "左腕", "左腕捩", "左ひじ", "左手捩", "左手首",
				"左足", "左ひざ", "左足首", "左つま先", "左足IK親", "左足ＩＫ", "左つま先ＩＫ",
			},
		},
		{
			prefix = "右",
			x = -1,
			thumb = {{"右親指０", "右親指0"}, {"右親指１", "右親指1"}, {"右親指２", "右親指2"}},
			finger = {
				{{"右人指１", "右人指1"}, {"右人指２", "右人指2"}, {"右人指３", "右人指3"}},
				{{"右中指１", "右中指1"}, {"右中指２", "右中指2"}, {"右中指３", "右中指3"}},
				{{"右薬指１", "右薬指1"}, {"右薬指２", "右薬指2"}, {"右薬指３", "右薬指3"}},
				{{"右小指１", "右小指1"}, {"右小指２", "右小指2"}, {"右小指３", "右小指3"}},
			},
			names = {
				"右目", "右肩P", "右肩", "右肩C", "右腕", "右腕捩", "右ひじ", "右手捩", "右手首",
				"右足", "右ひざ", "右足首", "右つま先", "右足IK親", "右足ＩＫ", "右つま先ＩＫ",
			},
		},
	}
	for side in sides {
		x := side.x
		at :: proc(x: f32, px, py: f32, pz: f32 = 0) -> [3]f32 {
			return {x * px, py, pz}
		}
		n := side.names
		optional(&b, n[0], eyes, at(x, 0.35, 18, -0.7))
		shoulder_parent := optional(&b, n[1], spine, at(x, 1, 15.8))
		shoulder := add(&b, n[2], shoulder_parent, at(x, 1, 15.8))
		cancel := optional(&b, n[3], shoulder, at(x, 1.9, 15.8))
		if shoulder_parent != spine && cancel != shoulder {
			// The shoulder cancel undoes the shoulder parent's turn.
			b.bones[cancel].flags = {.Append_Rotation}
			b.bones[cancel].append_parent = shoulder_parent
			b.bones[cancel].append_weight = -1
		}
		arm := add(&b, n[4], cancel, at(x, 1.9, 15.8))
		arm = optional(&b, n[5], arm, at(x, 3.4, 14.7))
		elbow := add(&b, n[6], arm, at(x, 4.9, 13.6))
		elbow = optional(&b, n[7], elbow, at(x, 6.2, 12.6))
		hand := add(&b, n[8], elbow, at(x, 7.5, 11.6))
		thumb := add(&b, pick(&b, side.thumb[0][0], side.thumb[0][1]), hand, at(x, 7.7, 11.4, -0.3))
		thumb = add(&b, pick(&b, side.thumb[1][0], side.thumb[1][1]), thumb, at(x, 8, 11.1, -0.6))
		add(&b, pick(&b, side.thumb[2][0], side.thumb[2][1]), thumb, at(x, 8.3, 10.9, -0.7))
		for finger, k in side.finger {
			parent := hand
			for joint in 1 ..= 3 {
				j := f32(joint)
				parent = add(&b, pick(&b, finger[joint - 1][0], finger[joint - 1][1]), parent, at(x, 7.8 + j * 0.3, 11.4 - j * 0.22, -0.35 + f32(k) * 0.25))
			}
		}

		thigh := add(&b, n[9], hips, at(x, 0.9, 11.3))
		knee := add(&b, n[10], thigh, at(x, 0.9, 6.5, -0.1))
		ankle_at, toe_at := at(x, 0.9, 1.5), at(x, 0.9, 0.3, -1.4)
		ankle := add(&b, n[11], knee, ankle_at)
		toe := add(&b, n[12], ankle, toe_at)
		ik_parent := optional(&b, pick(&b, n[13], side.prefix == "左" ? "左足ＩＫ親" : "右足ＩＫ親"), root, at(x, 0.9, 0))
		foot_ik := add(&b, pick(&b, n[14], side.prefix == "左" ? "左足IK" : "右足IK"), ik_parent, ankle_at)
		toe_ik := add(&b, pick(&b, n[15], side.prefix == "左" ? "左つま先IK" : "右つま先IK"), foot_ik, toe_at)
		// A pose with only forward keys must not be pulled to idle IK bones.
		if has_any(&b, b.bones[foot_ik].name) {
			links := make([]Ik_Link, 2)
			links[0] = {bone = knee, limited = true, minimum = {-PI, 0, 0}}
			links[1] = {bone = thigh}
			c := &b.bones[foot_ik]
			c.flags += {.IK}
			c.ik_target, c.ik_iterations, c.ik_limit, c.ik_links = ankle, 64, 0.5, links
		}
		if has(&b, b.bones[toe_ik].name) {
			links := make([]Ik_Link, 1)
			links[0] = {bone = ankle}
			c := &b.bones[toe_ik]
			c.flags += {.IK}
			c.ik_target, c.ik_iterations, c.ik_limit, c.ik_links = toe, 16, 0.5, links
		}
	}
	m.bones = b.bones[:]
	return m
}

// What a model has that no other format takes, a line each.
left_out :: proc(m: Model, allocator := context.temp_allocator) -> []string {
	out := make([dynamic]string, allocator)
	append(&out, "MMD's physics, IK and toon shading: motions are written with the IK already solved, without the physics.")
	others := 0
	for morph in m.morphs {
		if len(morph.vertices) == 0 && (morph.count > 0 || len(morph.groups) > 0 || len(morph.bones) > 0) {
			others += 1
		}
	}
	if others > 0 {
		append(&out, strings.concatenate({int_text(others), " morphs that change materials, UVs or bones or drive others: only those that move the mesh are kept."}, allocator))
	}
	return out[:]
}
