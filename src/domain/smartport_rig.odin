package domain

// Smart Port's rig (humanoid-retargeter's SmartPortRig): a source animation
// rig fitted around an unchanged target skin skeleton. Both rigs are mapped to
// the humanoid; the source's bones the target lacks (graph IK goals, weapon
// sockets, extra helpers) are added to the target at the source's binds,
// scaled by the ratio of leg lengths. A clip moves the mapped bones through
// toolgun's retargeter (the baseline pass), every other bone by the source's
// delta from its rest carried into the target's frames, then fits copied hand
// sockets to the target's knuckles, keeps IK goals where the source holds them
// relative to their effectors and moves a two-handed grip into the arms'
// reach. Additive clips are carried as absolute poses and made relative to
// the carried rest again, so a zero delta stays zero.

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:strings"

import "../formats/kv3"
import "../formats/model"
import "../formats/resource"

Smartport_Rig :: struct {
	source:       Skeleton,
	// The target's bones, then the source's copied helpers.
	target:       Skeleton,
	// Each source bone's target bone (its role's, its namesake, or its copy).
	bone_names:   map[string]string,
	// Target to source leg length: how translations and root motion scale.
	motion_scale: f32,
	source_mapping, target_mapping: Bone_Mapping,
	source_profile, target_profile: Body_Profile,
	target_twists: []Twist_Target,
	// Per target bone: its source bone (-1 for none), the source bone its
	// delta is taken relative to, whether a role maps it, whether it was
	// copied from the source, whether it is a fitted hand socket or an
	// existing socket refitted to the knuckles.
	source_index:  []int,
	source_parent: []int,
	role_bone:     []bool,
	copied:        []bool,
	hand_socket:   []bool,
	refit_socket:  []bool,
	palms:         [dynamic]Smartport_Palm,
	goals:         [dynamic]Smartport_Goal,
	limb_ends:     [8]int,
	source_world:  []Transform,
	target_world:  []Transform,
	// The source's rest carried (no goal fitting): additive clips are
	// relative to it.
	reference:     []Transform,
}

// A hand that holds a socket.
Smartport_Palm :: struct {
	source_hand: int,
	target_hand, upper, lower: int,
	// The knuckles' centre in each hand's rest frame.
	source_palm, target_palm: [3]f32,
	// The socket's offset scale from the knuckles.
	scale:       f32,
	// The target hand's world rotation relative to the source's (fitted only).
	align:       quaternion128,
	has_align:   bool,
	// The grip socket nearest the source knuckles, or -1.
	source_socket: int,
	copied:      bool,
}

Smartport_Goal :: struct {
	source_goal, source_end, target_goal, target_end: int,
	cross_hand, rigid: bool,
}

Smartport_Rig_Request :: struct {
	source:  Skeleton,
	target:  Skeleton,
	presets: []Preset,
	// IK goal bone to the end effector it holds, by source name.
	goals:   map[string]string,
	// The source's attachment bones; with use_attachments false, no socket
	// fitting (adding clips to the target's own setup).
	attachment_bones: []string,
	use_attachments:  bool,
	// Target bones for roles the mapping misses, by role.
	target_roles: map[Role]string,
}

// The local rigid transform type the rig works in: translation and rotation.
@(private = "file")
compose :: proc(parent, child: Transform) -> Transform {
	return {parent.translation + model.rotate(parent.rotation, child.translation), linalg.normalize(parent.rotation * child.rotation), {1, 1, 1}}
}

@(private = "file")
inverse :: proc(t: Transform) -> Transform {
	r := conj(linalg.normalize(t.rotation))
	return {-model.rotate(r, t.translation), r, {1, 1, 1}}
}

@(private = "file")
to_local :: proc(parent, world: Transform) -> Transform {
	return compose(inverse(parent), world)
}

@(private = "file")
world_of :: proc(bones: []model.Bone, local: []Transform, out: []Transform) {
	for b, i in bones {
		out[i] = b.parent < 0 ? local[i] : compose(out[b.parent], local[i])
	}
}

@(private = "file")
rest_locals :: proc(skeleton: Skeleton, allocator := context.temp_allocator) -> []Transform {
	out := make([]Transform, len(skeleton.bones), allocator)
	for b, i in skeleton.bones {
		out[i] = {b.rest.translation, b.rest.rotation, {1, 1, 1}}
	}
	return out
}

@(private = "file")
find_fold :: proc(skeleton: Skeleton, name: string) -> int {
	for b, i in skeleton.bones {
		if strings.equal_fold(b.name, name) {
			return i
		}
	}
	return -1
}

SMARTPORT_REQUIRED_ROLES :: [?]Role{.Hips, .Head, .Upper_Arm_L, .Upper_Arm_R, .Forearm_L, .Forearm_R, .Hand_L, .Hand_R, .Thigh_L, .Thigh_R, .Calf_L, .Calf_R, .Foot_L, .Foot_R}

smartport_rig_make :: proc(request: Smartport_Rig_Request, allocator := context.allocator) -> (rig: Smartport_Rig, error: string) {
	context.allocator = allocator
	source, target := request.source, request.target
	for b in source.bones {
		if !rest_valid(b.rest) {
			return {}, fmt.aprintf("Invalid bind transform: %s", b.name)
		}
	}
	for b in target.bones {
		if !rest_valid(b.rest) {
			return {}, fmt.aprintf("Invalid bind transform: %s", b.name)
		}
	}
	source_map, _ := detect_mapping(source, request.presets)
	target_map, target_preset := detect_mapping(target, request.presets)
	for role, name in request.target_roles {
		index := model.find_bone(target, name)
		if index < 0 {
			return {}, fmt.aprintf("Role %s names a bone the target does not have: %s", ROLE_NAMES[role], name)
		}
		for &b in target_map.bones {
			if b == index {
				b = -1
			}
		}
		target_map.bones[role] = index
	}
	for role in SMARTPORT_REQUIRED_ROLES {
		if source_map.bones[role] < 0 || target_map.bones[role] < 0 {
			return {}, fmt.aprintf("Smart Port could not match humanoid role %s on both models.", ROLE_NAMES[role])
		}
	}
	ends := [8]Role{.Forearm_L, .Forearm_R, .Hand_L, .Hand_R, .Calf_L, .Calf_R, .Foot_L, .Foot_R}
	for r, i in ends {
		rig.limb_ends[i] = source_map.bones[r]
	}

	names := make(map[string]string)
	for b in source.bones {
		if t := find_fold(target, b.name); t >= 0 {
			names[b.name] = target.bones[t].name
		}
	}
	for b, role in source_map.bones {
		if b >= 0 && target_map.bones[role] >= 0 {
			names[source.bones[b].name] = target.bones[target_map.bones[role]].name
		}
	}
	{
		taken := make(map[string]bool, context.temp_allocator)
		for _, v in names {
			if taken[v] {
				return {}, "Smart Port bone mapping is ambiguous."
			}
			taken[v] = true
		}
	}
	leg :: proc(s: Skeleton, m: Bone_Mapping) -> f32 {
		sum: f32
		for role in ([?]Role{.Calf_L, .Calf_R, .Foot_L, .Foot_R}) {
			sum += linalg.length(s.bones[m.bones[role]].rest.translation)
		}
		return sum
	}
	rig.motion_scale = leg(target, target_map) / leg(source, source_map)
	if !(rig.motion_scale > 0) || math.is_inf(rig.motion_scale) {
		return {}, "Invalid humanoid proportions."
	}

	// The target, then the source's helpers it lacks at the source's binds.
	bones := make([dynamic]model.Bone, 0, len(target.bones) + len(source.bones))
	for b in target.bones {
		append(&bones, model.Bone{name = b.name, parent = b.parent, rest = {b.rest.translation, b.rest.rotation, {1, 1, 1}}})
	}
	for b in source.bones {
		if b.name in names {
			continue
		}
		if find_fold(target, b.name) >= 0 {
			return {}, fmt.aprintf("Conflicting graph bone: %s", b.name)
		}
		names[b.name] = b.name
		parent := -1
		if b.parent >= 0 {
			parent_name := names[source.bones[b.parent].name]
			for k in 0 ..< len(bones) {
				if bones[k].name == parent_name {
					parent = k
				}
			}
		}
		append(&bones, model.Bone{name = b.name, parent = parent, rest = {b.rest.translation * rig.motion_scale, b.rest.rotation, {1, 1, 1}}})
	}
	rig.source = source
	rig.target = {bones = bones[:], up_axis = target.up_axis, unit_meters = target.unit_meters, unit_stated = target.unit_stated}
	rig.bone_names = names
	n := len(rig.target.bones)
	rig.copied = make([]bool, n)
	for k in len(target.bones) ..< n {
		rig.copied[k] = true
	}
	rig.source_mapping = source_map
	rig.target_mapping = target_map
	rig.role_bone = make([]bool, n)
	for b in target_map.bones {
		if b >= 0 {
			rig.role_bone[b] = true
		}
	}
	rig.source_profile = build_profile(source, source_map)
	rig.target_profile = build_profile(rig.target, target_map)
	// The baseline distributes bend over every vertebra, not just the
	// three named roles. Resetting an intermediate link to bind in
	// carry_helpers also rotates every child solved relative to that link.
	if rig.source_profile.kind == .Humanoid && rig.target_profile.kind == .Humanoid && len(spine_chain(source, source_map)) > 0 {
		for b in spine_chain(rig.target, target_map) {
			rig.role_bone[b] = true
		}
	}
	twist_preset: Preset
	for p in request.presets {
		if p.name == target_preset {
			twist_preset = p
		}
	}
	rig.target_twists = twist_targets(rig.target, target_map, twist_preset)

	rig.source_index = make([]int, n)
	for &s in rig.source_index {
		s = -1
	}
	for b, i in source.bones {
		rig.source_index[model.find_bone(rig.target, names[b.name])] = i
	}
	rig.source_world = make([]Transform, len(source.bones))
	world_of(source.bones, rest_locals(source), rig.source_world)
	rig.target_world = make([]Transform, n)
	world_of(rig.target.bones, rest_locals(rig.target), rig.target_world)
	rig.hand_socket = make([]bool, n)
	rig.refit_socket = make([]bool, n)
	rig.palms = make([dynamic]Smartport_Palm)
	if request.use_attachments {
		fit_hands(&rig, request.attachment_bones)
	}

	rig.source_parent = make([]int, n)
	for s, i in rig.source_index {
		rig.source_parent[i] = s < 0 ? -1 : source.bones[s].parent
	}
	for b, i in rig.target.bones {
		if b.parent < 0 || rig.source_index[b.parent] < 0 {
			continue
		}
		parent := rig.source_index[b.parent]
		for ancestor := rig.source_parent[i]; ancestor >= 0; ancestor = source.bones[ancestor].parent {
			if ancestor == parent {
				rig.source_parent[i] = parent
				break
			}
		}
	}

	rig.goals = make([dynamic]Smartport_Goal)
	hands := [2]int{source_map.bones[.Hand_L], source_map.bones[.Hand_R]}
	for goal, end in request.goals {
		source_goal := model.find_bone(source, goal)
		source_end := model.find_bone(source, end)
		if source_goal < 0 || source_end < 0 {
			return {}, "IK goal or effector is missing from the source skeleton."
		}
		target_goal := model.find_bone(rig.target, names[goal])
		if rig.role_bone[target_goal] {
			continue
		}
		parent := source.bones[source_goal].parent
		cross := parent != source_end && (parent == hands[0] || parent == hands[1]) && (source_end == hands[0] || source_end == hands[1])
		held, has_held := palm_of(&rig, parent)
		_, has_end := palm_of(&rig, source_end)
		rigid := cross && has_held && held.source_socket >= 0 && has_end
		append(&rig.goals, Smartport_Goal{source_goal, source_end, target_goal, model.find_bone(rig.target, names[end]), rig.copied[target_goal] && cross, rigid})
	}

	rest_clip := pose_clip(source, rest_locals(source), context.temp_allocator)
	carried := smartport_transfer_absolute(&rig, rest_clip, false, allocator)
	rig.reference = make([]Transform, n)
	for i in 0 ..< n {
		rig.reference[i] = {carried.translations[i], carried.rotations[i], {1, 1, 1}}
	}
	return rig, ""
}

@(private = "file")
rest_valid :: proc(t: Transform) -> bool {
	p := linalg.length2(t.translation)
	q := quaternion_length2(t.rotation)
	return !math.is_nan(p) && !math.is_inf(p) && !math.is_nan(q) && q >= .0001
}

@(private = "file")
quaternion_length2 :: proc(q: quaternion128) -> f32 {
	return real(q) * real(q) + imag(q) * imag(q) + jmag(q) * jmag(q) + kmag(q) * kmag(q)
}

@(private = "file")
palm_of :: proc(rig: ^Smartport_Rig, source_hand: int) -> (palm: ^Smartport_Palm, ok: bool) {
	for &p in rig.palms {
		if p.source_hand == source_hand {
			return &p, true
		}
	}
	return nil, false
}

// A one-frame clip of local poses on a skeleton.
@(private = "file")
pose_clip :: proc(skeleton: Skeleton, pose: []Transform, allocator := context.allocator) -> Clip {
	n := len(skeleton.bones)
	c := Clip {
		fps          = 30,
		frames       = 1,
		bone_count   = n,
		translations = make([][3]f32, n, allocator),
		rotations    = make([]quaternion128, n, allocator),
		scales       = make([][3]f32, n, allocator),
	}
	for i in 0 ..< n {
		c.translations[i] = pose[i].translation
		c.rotations[i] = pose[i].rotation
		c.scales[i] = {1, 1, 1}
	}
	return c
}

// Hand-local palm axes: wrist to knuckle centre, then across the knuckles.
@(private = "file")
palm_frame :: proc(hand: Transform, knuckles: [][3]f32) -> (q: quaternion128, ok: bool) {
	centre: [3]f32
	for k in knuckles {
		centre += k
	}
	centre /= f32(len(knuckles))
	along := centre - hand.translation
	across := knuckles[0] - knuckles[len(knuckles) - 1]
	if linalg.length2(along) < 1e-8 {
		return 1, false
	}
	along = linalg.normalize(along)
	across -= along * linalg.dot(across, along)
	if linalg.length2(across) < 1e-8 {
		return 1, false
	}
	across = linalg.normalize(across)
	normal := linalg.cross(along, across)
	// Rows along, across, normal as System.Numerics builds it: the basis
	// taking x to along, y to across, z to normal.
	m := matrix[3, 3]f32{
		along.x, across.x, normal.x,
		along.y, across.y, normal.y,
		along.z, across.z, normal.z,
	}
	world := linalg.normalize(linalg.quaternion_from_matrix3(m))
	return linalg.normalize(conj(hand.rotation) * world), true
}

KNUCKLES_L :: [3]Role{.Index_1_L, .Middle_1_L, .Ring_1_L}
KNUCKLES_R :: [3]Role{.Index_1_R, .Middle_1_R, .Ring_1_R}

@(private = "file")
fit_hands :: proc(rig: ^Smartport_Rig, attachment_bones: []string) {
	source := rig.source
	sm, tm := rig.source_mapping, rig.target_mapping
	for side in 0 ..< 2 {
		hand_role: Role = side == 0 ? .Hand_L : .Hand_R
		sh := sm.bones[hand_role]
		th := tm.bones[hand_role]
		socket_root :: proc(rig: ^Smartport_Rig, index: int, sh: int) -> int {
			i := index
			for i >= 0 {
				if !rig.copied[model.find_bone(rig.target, rig.bone_names[rig.source.bones[i].name])] {
					return -1
				}
				if rig.source.bones[i].parent == sh {
					return i
				}
				i = rig.source.bones[i].parent
			}
			return -1
		}
		attachment_indices := make([dynamic]int, context.temp_allocator)
		for name in attachment_bones {
			append(&attachment_indices, model.find_bone(source, name))
		}
		sockets := make([dynamic]int, context.temp_allocator)
		for a in attachment_indices {
			if r := socket_root(rig, a, sh); r >= 0 {
				append(&sockets, model.find_bone(rig.target, rig.bone_names[source.bones[r].name]))
			}
		}
		knuckle_roles := side == 0 ? KNUCKLES_L : KNUCKLES_R
		knuckles := make([dynamic]Role, context.temp_allocator)
		for r in knuckle_roles {
			if sm.bones[r] >= 0 && tm.bones[r] >= 0 {
				append(&knuckles, r)
			}
		}
		if len(knuckles) < 2 {
			continue
		}
		source_knuckles := make([][3]f32, len(knuckles), context.temp_allocator)
		target_knuckles := make([][3]f32, len(knuckles), context.temp_allocator)
		sp, tp: [3]f32
		for r, k in knuckles {
			source_knuckles[k] = rig.source_world[sm.bones[r]].translation
			target_knuckles[k] = rig.target_world[tm.bones[r]].translation
			sp += source_knuckles[k]
			tp += target_knuckles[k]
		}
		sp /= f32(len(knuckles))
		tp /= f32(len(knuckles))
		// How far the fingers reach from the wrist.
		reach: f32
		for b, role in tm.bones {
			if b < 0 || role < .Thumb_1_L {
				continue
			}
			left := role <= .Pinky_3_L
			if left != (side == 0) {
				continue
			}
			reach = max(reach, linalg.length(rig.target_world[b].translation - rig.target_world[th].translation))
		}
		off_grip := make([dynamic]int, context.temp_allocator)
		for a in attachment_indices {
			if a < 0 || source.bones[a].parent < 0 {
				continue
			}
			t := model.find_bone(rig.target, rig.bone_names[source.bones[a].name])
			if t < 0 || rig.copied[t] || source.bones[a].parent != sh || rig.target.bones[t].parent != th {
				continue
			}
			if reach > 1e-4 && linalg.length(rig.target_world[t].translation - tp) > reach {
				append(&off_grip, t)
			}
		}
		existing := make([dynamic]int, context.temp_allocator)
		for a in attachment_indices {
			if a < 0 || source.bones[a].parent != sh {
				continue
			}
			t := model.find_bone(rig.target, rig.bone_names[source.bones[a].name])
			if t < 0 || rig.target.bones[t].parent != th || rig.copied[t] {
				continue
			}
			in_off := false
			for o in off_grip {
				in_off |= o == t
			}
			if !in_off {
				append(&existing, a)
			}
		}
		if len(sockets) == 0 && len(off_grip) == 0 && len(existing) == 0 {
			continue
		}
		for o in off_grip {
			rig.refit_socket[o] = true
			rig.hand_socket[o] = true
		}
		source_frame, source_ok := palm_frame(rig.source_world[sh], source_knuckles)
		target_frame, target_ok := palm_frame(rig.target_world[th], target_knuckles)
		source_size := linalg.length(rig.source_world[sh].translation - sp)
		hand_scale: f32 = source_size > 1e-4 ? linalg.length(rig.target_world[th].translation - tp) / source_size : 0
		fitted := len(sockets) > 0 && source_ok && target_ok && hand_scale > 1e-4
		nearest := -1
		if fitted {
			best := f32(math.F32_MAX)
			for s in sockets {
				si := rig.source_index[s]
				d := linalg.length(rig.source_world[si].translation - sp)
				if d < best {
					best, nearest = d, si
				}
			}
		} else if len(sockets) == 0 && len(existing) > 0 {
			best := f32(math.F32_MAX)
			for e in existing {
				d := linalg.length(rig.source_world[e].translation - sp)
				if d < best {
					best, nearest = d, e
				}
			}
		}
		upper_role: Role = side == 0 ? .Upper_Arm_L : .Upper_Arm_R
		lower_role: Role = side == 0 ? .Forearm_L : .Forearm_R
		append(&rig.palms, Smartport_Palm{
			source_hand   = sh,
			target_hand   = th,
			upper         = tm.bones[upper_role],
			lower         = tm.bones[lower_role],
			source_palm   = inverse_point(rig.source_world[sh], sp),
			target_palm   = inverse_point(rig.target_world[th], tp),
			scale         = fitted ? hand_scale : rig.motion_scale,
			align         = fitted ? linalg.normalize(source_frame * conj(target_frame)) : 1,
			has_align     = fitted,
			source_socket = nearest,
			copied        = fitted,
		})
		for s in sockets {
			rig.hand_socket[s] = true
		}
	}
}

@(private = "file")
inverse_point :: proc(t: Transform, p: [3]f32) -> [3]f32 {
	return model.rotate(conj(t.rotation), p - t.translation)
}

@(private = "file")
transform_point :: proc(t: Transform, p: [3]f32) -> [3]f32 {
	return t.translation + model.rotate(t.rotation, p)
}

// A skeleton read in its file's frame, turned into s&box's engine space as a
// model compiles it: a Y-up file's (x, y, z) become (z, x, y), so its forward
// +Z faces +X and its up +Y is +Z. A Z-up skeleton is returned as it is.
engine_space :: proc(skeleton: Skeleton, allocator := context.allocator) -> Skeleton {
	if skeleton.up_axis != .Y {
		return skeleton
	}
	turn := quaternion128(quaternion(x = 0.5, y = 0.5, z = 0.5, w = 0.5))
	out := skeleton
	out.bones = make([]model.Bone, len(skeleton.bones), allocator)
	copy(out.bones, skeleton.bones)
	for &b in out.bones {
		if b.parent < 0 {
			b.rest.translation = model.rotate(turn, b.rest.translation)
			b.rest.rotation = linalg.normalize(turn * b.rest.rotation)
		}
	}
	out.up_axis = .Z
	return out
}

// Whether a pose (local, on the source) is an additive delta: compiled
// additive sequences may lack the delta flag, but their limb translations are
// offsets near zero, not lengths.
smartport_is_delta_pose :: proc(rig: ^Smartport_Rig, positions: [][3]f32) -> bool {
	offsets := 0
	for i in rig.limb_ends {
		rest := linalg.length2(rig.source.bones[i].rest.translation)
		if rest > .0001 && linalg.length2(positions[i]) < rest * .0625 {
			offsets += 1
		}
	}
	return offsets >= len(rig.limb_ends) * 3 / 4
}

// Carries a clip of local poses on the source onto rig.target. A delta clip's
// poses are additive: they are carried as rest + delta and returned relative
// to the carried rest.
smartport_transfer :: proc(rig: ^Smartport_Rig, clip: Clip, delta: bool, allocator := context.allocator) -> Clip {
	if !delta {
		return smartport_transfer_absolute(rig, clip, true, allocator)
	}
	ns := len(rig.source.bones)
	absolute := Clip {
		name         = clip.name,
		fps          = clip.fps,
		frames       = clip.frames,
		bone_count   = ns,
		translations = make([][3]f32, len(clip.translations), context.temp_allocator),
		rotations    = make([]quaternion128, len(clip.rotations), context.temp_allocator),
		scales       = make([][3]f32, len(clip.scales), context.temp_allocator),
	}
	for f in 0 ..< clip.frames {
		for b in 0 ..< ns {
			k := f * ns + b
			rest := rig.source.bones[b].rest
			absolute.translations[k] = rest.translation + clip.translations[k]
			absolute.rotations[k] = linalg.normalize(rest.rotation * clip.rotations[k])
			absolute.scales[k] = {1, 1, 1}
		}
	}
	// Additive goal channels act on an already fitted grip: no goal fitting.
	out := smartport_transfer_absolute(rig, absolute, false, allocator)
	nt := len(rig.target.bones)
	for f in 0 ..< out.frames {
		for i in 0 ..< nt {
			k := f * nt + i
			out.translations[k] = out.translations[k] - rig.reference[i].translation
			out.rotations[k] = linalg.normalize(conj(rig.reference[i].rotation) * out.rotations[k])
		}
	}
	return out
}

// The baseline job carrying the source's mapped bones onto the target.
smartport_job :: proc(rig: ^Smartport_Rig, clip: Clip) -> Retarget_Job {
	options := Retarget_Options {
		passes   = {.Baseline},
		baseline = DEFAULT_BASELINE,
	}
	options.baseline.root_scale = rig.motion_scale
	return {
		source         = rig.source,
		target         = rig.target,
		source_mapping = rig.source_mapping,
		target_mapping = rig.target_mapping,
		source_profile = rig.source_profile,
		target_profile = rig.target_profile,
		target_twists  = rig.target_twists,
		source_clip    = clip,
		options        = options,
	}
}

smartport_transfer_absolute :: proc(rig: ^Smartport_Rig, clip: Clip, fit_goals: bool, allocator := context.allocator) -> Clip {
	job := smartport_job(rig, clip)
	out, _ := retarget_run(&job, allocator)
	ns, nt := len(rig.source.bones), len(rig.target.bones)
	pose := make([]Transform, ns, context.temp_allocator)
	result := make([]Transform, nt, context.temp_allocator)
	source_world := make([]Transform, ns, context.temp_allocator)
	for f in 0 ..< out.frames {
		for b in 0 ..< ns {
			k := f * ns + b
			pose[b] = {clip.translations[k], clip.rotations[k], {1, 1, 1}}
		}
		for i in 0 ..< nt {
			k := f * nt + i
			result[i] = {out.translations[k], out.rotations[k], {1, 1, 1}}
		}
		carry_helpers(rig, pose, result)
		if fit_goals && (len(rig.goals) > 0 || has_any(rig.copied) || has_any(rig.refit_socket)) {
			world_of(rig.source.bones, pose, source_world)
			fit_frame(rig, result, source_world)
		}
		for i in 0 ..< nt {
			k := f * nt + i
			out.translations[k] = result[i].translation
			out.rotations[k] = result[i].rotation
			out.scales[k] = {1, 1, 1}
		}
	}
	return out
}

@(private = "file")
has_any :: proc(flags: []bool) -> bool {
	for f in flags {
		if f {
			return true
		}
	}
	return false
}

// Bones no role maps: the source's delta from its rest in the target's
// frames, translations scaled; bones without a source bone at rest.
@(private = "file")
carry_helpers :: proc(rig: ^Smartport_Rig, pose, result: []Transform) {
	for i in 0 ..< len(result) {
		if rig.role_bone[i] {
			continue
		}
		target_bone := rig.target.bones[i]
		s := rig.source_index[i]
		if s < 0 {
			result[i] = {target_bone.rest.translation, target_bone.rest.rotation, {1, 1, 1}}
			continue
		}
		sp := rig.source_parent[i]
		tp := target_bone.parent
		local := pose[s]
		rest := Transform{rig.source.bones[s].rest.translation, rig.source.bones[s].rest.rotation, {1, 1, 1}}
		// A helper with fewer ancestors on the target folds in the skipped
		// source drivers.
		for ancestor := rig.source.bones[s].parent; ancestor != sp && ancestor >= 0; ancestor = rig.source.bones[ancestor].parent {
			local = compose(pose[ancestor], local)
			rest = compose({rig.source.bones[ancestor].rest.translation, rig.source.bones[ancestor].rest.rotation, {1, 1, 1}}, rest)
		}
		basis: quaternion128 = 1
		if sp >= 0 && tp >= 0 {
			basis = linalg.normalize(conj(rig.target_world[tp].rotation) * rig.source_world[sp].rotation)
		}
		delta := linalg.normalize(local.rotation * conj(rest.rotation))
		result[i] = {
			target_bone.rest.translation + model.rotate(basis, local.translation - rest.translation) * rig.motion_scale,
			linalg.normalize(basis * delta * conj(basis) * target_bone.rest.rotation),
			{1, 1, 1},
		}
	}
}

@(private = "file")
fit_frame :: proc(rig: ^Smartport_Rig, result: []Transform, source_world: []Transform) {
	align_palms(rig, result, source_world)
	fit_grip_reach(rig, result, source_world)
	nt := len(result)
	target_world := make([]Transform, nt, context.temp_allocator)
	for b, i in rig.target.bones {
		parent := b.parent
		if rig.copied[i] {
			// Copied graph frames keep their animated model-space axes and
			// offset from the mapped parent.
			s := rig.source_index[i]
			frame := source_world[s]
			if parent < 0 {
				frame.translation *= rig.motion_scale
			} else {
				frame.translation = target_world[parent].translation + (frame.translation - source_world[rig.source.bones[s].parent].translation) * rig.motion_scale
			}
			if rig.hand_socket[i] {
				frame = socket_frame(rig, s, source_world, target_world)
			}
			result[i] = parent < 0 ? frame : to_local(target_world[parent], frame)
		} else if rig.refit_socket[i] && parent >= 0 {
			// An off-grip existing socket: its own axes, the source grip's place.
			s := rig.source_index[i]
			frame := compose(target_world[parent], result[i])
			frame.translation = target_world[parent].translation + (source_world[s].translation - source_world[rig.source.bones[s].parent].translation) * rig.motion_scale + palm_shift(rig, rig.source.bones[s].parent, source_world, target_world)
			result[i] = to_local(target_world[parent], frame)
		}
		target_world[i] = parent < 0 ? result[i] : compose(target_world[parent], result[i])
	}
	for g in rig.goals {
		// Goals are effector frames: their offset from the effector, scaled.
		offset := to_local(source_world[g.source_end], source_world[g.source_goal])
		offset.translation *= rig.motion_scale
		goal := compose(target_world[g.target_end], offset)
		if g.cross_hand || g.rigid {
			goal.translation = support_goal(rig, rig.source.bones[g.source_goal].parent, g.source_end, target_world[g.target_goal].translation, goal.rotation, source_world, target_world)
		}
		parent := rig.target.bones[g.target_goal].parent
		result[g.target_goal] = parent < 0 ? goal : to_local(target_world[parent], goal)
	}
}

@(private = "file")
align_palms :: proc(rig: ^Smartport_Rig, pose: []Transform, source_world: []Transform) {
	world := make([]Transform, len(pose), context.temp_allocator)
	world_of(rig.target.bones, pose, world)
	for p in rig.palms {
		parent := rig.target.bones[p.target_hand].parent
		if !p.has_align || parent < 0 {
			continue
		}
		pose[p.target_hand].rotation = linalg.normalize(conj(world[parent].rotation) * source_world[p.source_hand].rotation * p.align)
	}
}

@(private = "file")
palm_shift :: proc(rig: ^Smartport_Rig, source_hand: int, source_world, target_world: []Transform) -> [3]f32 {
	p, ok := palm_of(rig, source_hand)
	if !ok {
		return {}
	}
	return model.rotate(target_world[p.target_hand].rotation, p.target_palm) - model.rotate(source_world[source_hand].rotation, p.source_palm) * rig.motion_scale
}

@(private = "file")
socket_frame :: proc(rig: ^Smartport_Rig, source_socket: int, source_world, target_world: []Transform) -> Transform {
	hand := rig.source.bones[source_socket].parent
	p, _ := palm_of(rig, hand)
	if !p.copied && p.source_socket == source_socket {
		return target_world[model.find_bone(rig.target, rig.bone_names[rig.source.bones[source_socket].name])]
	}
	frame := source_world[source_socket]
	frame.translation = transform_point(target_world[p.target_hand], p.target_palm) + (frame.translation - transform_point(source_world[hand], p.source_palm)) * p.scale
	return frame
}

@(private = "file")
support_goal :: proc(rig: ^Smartport_Rig, anchor, end: int, copied: [3]f32, rotation: quaternion128, source_world, target_world: []Transform) -> [3]f32 {
	held, has_held := palm_of(rig, anchor)
	support, has_support := palm_of(rig, end)
	if !has_held || held.source_socket < 0 || !has_support {
		return copied + palm_shift(rig, anchor, source_world, target_world) - palm_shift(rig, end, source_world, target_world)
	}
	contact_source := support.source_socket >= 0 ? source_world[support.source_socket] : Transform{transform_point(source_world[end], support.source_palm), 1, {1, 1, 1}}
	grip := to_local(source_world[held.source_socket], contact_source).translation
	place := transform_point(socket_frame(rig, held.source_socket, source_world, target_world), grip)
	hand := target_world[support.target_hand]
	contact := support.source_socket >= 0 ? socket_frame(rig, support.source_socket, source_world, target_world).translation : transform_point(hand, support.target_palm)
	return place - model.rotate(rotation * conj(hand.rotation), contact - hand.translation)
}

@(private = "file")
fit_grip_reach :: proc(rig: ^Smartport_Rig, pose: []Transform, source_world: []Transform) {
	if len(rig.palms) != 2 {
		return
	}
	contact: Smartport_Goal
	found := false
	for g in rig.goals {
		if (g.cross_hand || g.rigid) && linalg.length(source_world[g.source_goal].translation - source_world[g.source_end].translation) < .01 {
			contact, found = g, true
			break
		}
	}
	if !found {
		return
	}
	anchor := rig.source.bones[contact.source_goal].parent
	held, _ := palm_of(rig, anchor)
	support, _ := palm_of(rig, contact.source_end)
	hands := [2]Smartport_Palm{held^, support^}
	world := make([]Transform, len(pose), context.temp_allocator)
	world_of(rig.target.bones, pose, world)
	anchored := world[hands[0].target_hand].translation
	turn := to_local(source_world[contact.source_end], source_world[contact.source_goal]).rotation
	goals := [2][3]f32 {
		anchored,
		support_goal(rig, anchor, contact.source_end, anchored + (source_world[contact.source_goal].translation - source_world[anchor].translation) * rig.motion_scale, linalg.normalize(world[hands[1].target_hand].rotation * turn), source_world, world),
	}
	radii: [2]f32
	for h, i in hands {
		radii[i] = (linalg.length(world[h.upper].translation - world[h.lower].translation) + linalg.length(world[h.lower].translation - world[h.target_hand].translation)) * .98
	}
	source_upper := rig.source_index[hands[1].upper]
	source_lower := rig.source_index[hands[1].lower]
	source_reach := linalg.length(source_world[source_upper].translation - source_world[source_lower].translation) + linalg.length(source_world[source_lower].translation - source_world[contact.source_end].translation)
	if source_reach < .0001 {
		return
	}
	source_distance := linalg.length(source_world[source_upper].translation - source_world[contact.source_end].translation)
	extension := source_distance / source_reach
	arm := radii[1] / .98
	radii[1] *= min(1, extension / .98)
	radii[1] = min(radii[1], max(arm * .5, arm - (source_reach - source_distance) * rig.motion_scale))
	if linalg.length(goals[1] - world[hands[1].upper].translation) <= radii[1] + .001 {
		return
	}
	shift: [3]f32
	for _ in 0 ..< 8 {
		for h, i in hands {
			offset := goals[i] + shift - world[h.upper].translation
			distance := linalg.length(offset)
			if distance > radii[i] {
				shift -= offset * (1 - radii[i] / distance)
			}
		}
	}
	for h, i in hands {
		if linalg.length(goals[i] + shift - world[h.upper].translation) > radii[i] + .001 {
			return
		}
	}
	for h, i in hands {
		world_of(rig.target.bones, pose, world)
		upper_delta, lower_delta := two_bone_deltas(world[h.upper].translation, world[h.lower].translation, world[h.target_hand].translation, goals[i] + shift)
		apply_world_deltas(rig.target.bones, pose, h.upper, h.lower, h.target_hand, upper_delta, lower_delta)
	}
}

// World rotation deltas for the upper and lower bones of a two-bone chain
// a-b-c to reach target (humanoid-retargeter's TwoBoneIk.Solve, no softening).
@(private = "file")
two_bone_deltas :: proc(a, b, c, target: [3]f32) -> (upper, lower: quaternion128) {
	EPS :: 1e-5
	lab := linalg.length(b - a)
	lcb := linalg.length(c - b)
	max_ext := lab + lcb
	if max_ext < 1e-4 {
		return 1, 1
	}
	at := target - a
	dist := linalg.length(at)
	if dist < EPS {
		return 1, 1
	}
	lat := clamp(min(dist, max_ext), EPS, max_ext - EPS * max_ext)
	ab := b - a
	ac := c - a
	bc := c - b
	raw := linalg.cross(ac, ab)
	axis: [3]f32
	if linalg.length(raw) < EPS * lab * lcb || linalg.length(raw) < 1e-8 {
		n := linalg.normalize(ac)
		p := linalg.cross(n, [3]f32{1, 0, 0})
		if linalg.length2(p) < 1e-6 {
			p = linalg.cross(n, [3]f32{0, 1, 0})
		}
		axis = linalg.normalize(p)
	} else {
		axis = linalg.normalize(raw)
	}
	angle_between :: proc(x, y: [3]f32) -> f32 {
		if linalg.length2(x) < 1e-12 || linalg.length2(y) < 1e-12 {
			return 0
		}
		return math.atan2(linalg.length(linalg.cross(x, y)), linalg.dot(x, y))
	}
	ac_ab0 := angle_between(ac, ab)
	ba_bc0 := angle_between(-ab, bc)
	ac_ab1 := math.acos(clamp((lcb * lcb - lab * lab - lat * lat) / (-2 * lab * lat), -1, 1))
	ba_bc1 := math.acos(clamp((lat * lat - lab * lab - lcb * lcb) / (-2 * lab * lcb), -1, 1))
	r0 := linalg.quaternion_angle_axis_f32(ac_ab1 - ac_ab0, axis)
	r1 := linalg.quaternion_angle_axis_f32(ba_bc1 - ba_bc0, axis)
	r2 := rotation_between(ac, at)
	return linalg.normalize(r2 * r0), linalg.normalize(r2 * r0 * r1)
}

// Folds world rotation deltas into a chain's locals, keeping the end bone's
// world rotation (humanoid-retargeter's EffectorIk.ApplyWorldDeltas).
@(private = "file")
apply_world_deltas :: proc(bones: []model.Bone, locals: []Transform, upper, lower, end: int, upper_delta, lower_delta: quaternion128) {
	if bones[lower].parent < 0 || bones[end].parent < 0 {
		return
	}
	world := make([]Transform, len(locals), context.temp_allocator)
	world_of(bones, locals, world)
	lower_world0 := world[lower].rotation
	end_world0 := world[end].rotation
	upper_parent := bones[upper].parent
	upper_parent_rotation: quaternion128 = upper_parent < 0 ? 1 : world[upper_parent].rotation
	locals[upper].rotation = linalg.normalize(conj(upper_parent_rotation) * linalg.normalize(upper_delta * world[upper].rotation))
	world_of(bones, locals, world)
	locals[lower].rotation = linalg.normalize(conj(world[bones[lower].parent].rotation) * linalg.normalize(lower_delta * lower_world0))
	world_of(bones, locals, world)
	locals[end].rotation = linalg.normalize(conj(world[bones[end].parent].rotation) * end_world0)
}

// ---- attachments ------------------------------------------------------------------

// relative_angles (pitch, yaw, roll in degrees) as a rotation.
@(private = "file")
angles_rotation :: proc(n: ^kv3.Node) -> (q: quaternion128, ok: bool) {
	angles := kv3.member(n, "relative_angles")
	if angles == nil || angles.kind != .Array || len(angles.items) != 3 {
		return 1, false
	}
	r: [3]f32
	for i in 0 ..< 3 {
		r[i] = f32(kv3.number(&angles.items[i])) * math.PI / 180
	}
	q = linalg.quaternion_angle_axis_f32(r[1], {0, 0, 1}) * linalg.quaternion_angle_axis_f32(r[0], {0, 1, 0}) * linalg.quaternion_angle_axis_f32(r[2], {1, 0, 0})
	return q, true
}

@(private = "file")
attachment_nodes :: proc(doc: ^kv3.Document) -> []kv3.Node {
	list := vmdl_list(doc, "AttachmentList")
	items := kv3.member(list, "children")
	return items != nil && items.kind == .Array ? items.items[:] : nil
}

@(private = "file")
influences_of :: proc(n: ^kv3.Node, out: ^[dynamic]^kv3.Node) {
	children := kv3.member(n, "children")
	if children == nil || children.kind != .Array {
		return
	}
	for &c in children.items {
		if kv3.text_of(&c, "_class") == "AttachmentInfluence" {
			append(out, &c)
		}
	}
}

// The source's rest carried onto the target (with goal fitting), in world
// space: the frames the source's attachment angles are re-expressed in.
@(private = "file")
transferred_rest :: proc(rig: ^Smartport_Rig) -> []Transform {
	clip := pose_clip(rig.source, rest_locals(rig.source), context.temp_allocator)
	carried := smartport_transfer(rig, clip, false, context.temp_allocator)
	local := make([]Transform, len(rig.target.bones), context.temp_allocator)
	for i in 0 ..< len(local) {
		local[i] = {carried.translations[i], carried.rotations[i], {1, 1, 1}}
	}
	world := make([]Transform, len(local), context.temp_allocator)
	world_of(rig.target.bones, local, world)
	return world
}

// Re-expresses angles of an attachment (or influence) the source wrote
// against its bone in the target bone's frame (frame), so it points the way
// the source's does. Positions are kept.
@(private = "file")
rebase_angles :: proc(rig: ^Smartport_Rig, node, original: ^kv3.Node, frames: []Transform, use_rest: bool) {
	source_bone := find_fold(rig.source, kv3.text_of(original, "parent_bone"))
	if source_bone < 0 {
		return
	}
	mapped, ok := rig.bone_names[rig.source.bones[source_bone].name]
	if !ok || !strings.equal_fold(mapped, kv3.text_of(node, "parent_bone")) {
		return
	}
	index := model.find_bone(rig.target, mapped)
	angles, has := angles_rotation(original)
	if index < 0 || !has {
		return
	}
	frame := use_rest ? rig.target_world[index].rotation : frames[index].rotation
	rotation := linalg.normalize(conj(frame) * rig.source_world[source_bone].rotation * angles)
	e := resource.euler_angles(rotation)
	kv3.set(node, "relative_angles", kv3.make_numbers({f64(e.x), f64(e.y), f64(e.z)}))
}

// Fitted sockets keep their positions but adopt the source's attachment axes
// (SmartPortAttachments.Align): each attachment the source also has, on the
// bone its source bone maps to, that neither ignores rotation nor blends
// several bones.
smartport_align_attachments :: proc(rig: ^Smartport_Rig, vmdl, source: kv3.Document, allocator := context.allocator) -> kv3.Document {
	context.allocator = allocator
	out := kv3.Document{vmdl.header, kv3.clone(vmdl.root)}
	src := source
	originals := make(map[string]^kv3.Node, context.temp_allocator)
	for &n in attachment_nodes(&src) {
		originals[strings.to_lower(kv3.text_of(&n, "name"), context.temp_allocator)] = &n
	}
	world := transferred_rest(rig)
	for &attachment in attachment_nodes(&out) {
		original, ok := originals[strings.to_lower(kv3.text_of(&attachment, "name"), context.temp_allocator)]
		if !ok || kv3.bool_of(&attachment, "ignore_rotation") || kv3.bool_of(original, "ignore_rotation") {
			continue
		}
		if c := kv3.member(&attachment, "children"); c != nil && len(c.items) > 0 {
			continue
		}
		if c := kv3.member(original, "children"); c != nil && len(c.items) > 0 {
			continue
		}
		rebase_angles(rig, &attachment, original, world, false)
	}
	return out
}

// The attachments smartport_align_attachments leaves - those that ignore
// their bones' rotation and those blended from several bones - re-expressed
// in the target's frames too, and each of their influences: against the
// target's bind when the rotation is ignored, the carried source rest
// otherwise (SmartPortAttachments.AlignInfluencesAndFixedAxes).
smartport_align_influences :: proc(rig: ^Smartport_Rig, vmdl, source: kv3.Document, allocator := context.allocator) -> kv3.Document {
	context.allocator = allocator
	out := kv3.Document{vmdl.header, kv3.clone(vmdl.root)}
	src := source
	originals := make(map[string]^kv3.Node, context.temp_allocator)
	for &n in attachment_nodes(&src) {
		originals[strings.to_lower(kv3.text_of(&n, "name"), context.temp_allocator)] = &n
	}
	world := transferred_rest(rig)
	for &attachment in attachment_nodes(&out) {
		original, ok := originals[strings.to_lower(kv3.text_of(&attachment, "name"), context.temp_allocator)]
		if !ok {
			continue
		}
		ignore := kv3.bool_of(&attachment, "ignore_rotation") || kv3.bool_of(original, "ignore_rotation")
		influences := make([dynamic]^kv3.Node, context.temp_allocator)
		originals_of := make([dynamic]^kv3.Node, context.temp_allocator)
		influences_of(&attachment, &influences)
		influences_of(original, &originals_of)
		if !ignore && len(influences) == 0 && len(originals_of) == 0 {
			continue
		}
		if len(influences) != len(originals_of) {
			continue
		}
		rebase_angles(rig, &attachment, original, world, ignore)
		for i in 0 ..< len(influences) {
			rebase_angles(rig, influences[i], originals_of[i], world, ignore)
		}
	}
	return out
}
