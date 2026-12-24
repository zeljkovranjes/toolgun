package weapon

import "core:fmt"
import "core:math"
import "core:slice"
import "core:strings"

// ---- grip presets (captured grips that transfer between hands and weapons) ----

Grip_Preset :: struct {
	name:        string,
	source:      string,
	side:        Side,
	style:       Grip_Style,
	// Palm centre in the grip surface frame, over the hand length.
	palm:        Vec3,
	// Anatomical hand frame (x fingers, y out of the palm) in the surface frame.
	orientation: Quat,
	// Each finger's segment directions in the anatomical hand frame.
	directions:  [Finger_Kind][]Vec3,
	has:         bit_set[Finger_Kind],
	priority:    f32,
	weapon_type: string,
}

// The grip surface frame with a canonical sign (GripLibrary.SurfaceFrame).
surface_frame_xf :: proc "contextless" (s: Grip_Surface) -> XForm {
	n := normalize(s.normal)
	axis := s.axis - n * dot(s.axis, n)
	if length_sq(axis) < 1e-6 {
		axis = perpendicular(n)
	}
	axis = normalize(axis)
	if dot(axis, UNIT_Z + UNIT_X * 0.3) < 0 {
		axis = -axis
	}
	return {s.contact, from_axes(axis, cross(n, axis))}
}

anatomical_local :: proc "contextless" (rig: ^Hand_Rig) -> Quat {
	return from_axes(rig.finger_direction, rig.palm_normal)
}

grip_capture :: proc(rig: ^Hand_Rig, world: []XForm, surface: Grip_Surface, style: Grip_Style, name, source: string, allocator := context.allocator) -> Grip_Preset {
	frame := surface_frame_xf(surface)
	wrist := world[rig.hand]
	palm := transform_point(wrist, rig.palm_center)
	anat := q_normalize(q_mul(wrist.rot, anatomical_local(rig)))
	p := Grip_Preset {
		name        = strings.clone(name, allocator),
		source      = strings.clone(source, allocator),
		side        = rig.side,
		style       = style,
		palm        = rotate(conj(frame.rot), palm - frame.pos) / max(0.5, rig.hand_length),
		orientation = q_normalize(q_mul(conj(frame.rot), anat)),
	}
	inv := conj(anat)
	for f in rig.fingers {
		dirs := make([]Vec3, len(f.joints), allocator)
		for j in 0 ..< len(f.joints) {
			along := rotate(world[f.joints[j]].rot, f.along[j])
			dirs[j] = normalize(rotate(inv, along))
		}
		p.directions[f.kind] = dirs
		p.has += {f.kind}
	}
	return p
}

@(private = "file")
fit_fingers :: proc(preset: ^Grip_Preset, rig: ^Hand_Rig, pose: ^Hand_Pose) {
	anat := anatomical_local(rig)
	for &finger in rig.fingers {
		if finger.kind not_in preset.has || len(preset.directions[finger.kind]) < 1 {
			continue
		}
		target := preset.directions[finger.kind]
		n := len(finger.joints)
		thumb := finger.kind == .Thumb
		count := n + 1 + (thumb ? 1 : 0)
		x, lo, hi: [5]f32
		for j in 0 ..< n {
			lo[j] = -0.35
			hi[j] = finger.max_flex[j]
		}
		lo[n], hi[n] = -0.6, 0.6
		if thumb {
			lo[n + 1], hi[n + 1] = -1.2, 1.2
		}
		Fit :: struct {
			rig:    ^Hand_Rig,
			pose:   ^Hand_Pose,
			finger: ^Finger_Rig,
			target: []Vec3,
			anat:   Quat,
		}
		ctx := Fit{rig, pose, &finger, target, anat}
		error_of :: proc(c: ^Fit, x: [5]f32) -> f32 {
			n := len(c.finger.joints)
			for j in 0 ..< n {
				c.pose.flex[c.finger.kind][j] = x[j]
			}
			c.pose.spread[c.finger.kind] = x[n]
			if c.finger.kind == .Thumb {
				c.pose.thumb_opposition = x[n + 1]
			}
			probe := c.pose^
			probe.wrist = XFORM_IDENTITY
			segs := finger_world_rotations(c.rig, &probe, c.finger)
			e: f32
			for j in 0 ..< n {
				t := c.target[min(j, len(c.target) - 1)]
				along := normalize(rotate(conj(c.anat), rotate(segs[j], c.finger.along[j])))
				e += (1 - dot(along, t)) * (j == 0 ? 2 : 1)
			}
			return e
		}
		best := error_of(&ctx, x)
		for step: f32 = 0.5; step > 2e-3; step *= 0.5 {
			improved := true
			for guard := 0; improved && guard < 50; guard += 1 {
				improved = false
				for k in 0 ..< count {
					for sgn in ([2]f32{1, -1}) {
						old := x[k]
						x[k] = clamp(old + sgn * step, lo[k], hi[k])
						if x[k] == old {
							continue
						}
						e := error_of(&ctx, x)
						if e < best - 1e-7 {
							best = e
							improved = true
						} else {
							x[k] = old
						}
					}
				}
			}
		}
		for j in 0 ..< n {
			pose.flex[finger.kind][j] = x[j]
		}
		pose.spread[finger.kind] = x[n]
		if thumb {
			pose.thumb_opposition = x[n + 1]
		}
	}
}

// The world rotation of each joint of a finger.
@(private = "file")
finger_world_rotations :: proc(rig: ^Hand_Rig, pose: ^Hand_Pose, finger: ^Finger_Rig) -> [3]Quat {
	s := rig.skeleton
	chain: [8]int
	n := 0
	for b := s.bones[finger.joints[0]].parent; b >= 0 && b != rig.hand && n < len(chain); b = s.bones[b].parent {
		chain[n] = b
		n += 1
	}
	world := pose.wrist
	for i := n - 1; i >= 0; i -= 1 {
		world = compose(world, s.bones[chain[i]].rest)
	}
	out: [3]Quat
	for j in 0 ..< len(finger.joints) {
		local := s.bones[finger.joints[j]].rest
		local.rot = pose_local_rotation(pose, rig, finger, j)
		world = compose(world, local)
		out[j] = world.rot
	}
	return out
}

// A preset placed on a surface for a (possibly different) hand.
grip_apply :: proc(preset: ^Grip_Preset, rig: ^Hand_Rig, surface: Grip_Surface) -> Hand_Pose {
	frame := surface_frame_xf(surface)
	palm := transform_point(frame, preset.palm * rig.hand_length)
	anat := q_normalize(q_mul(frame.rot, preset.orientation))
	wrist_rot := q_normalize(q_mul(anat, conj(anatomical_local(rig))))
	wrist_pos := palm - rotate(wrist_rot, rig.palm_center)
	pose := hand_pose_open(rig, {wrist_pos, wrist_rot})
	fit_fingers(preset, rig, &pose)
	return pose
}

preset_compatible :: proc(preset, surface: Grip_Style) -> bool {
	return preset == surface || (preset == .Cradle && surface == .Pump) || (preset == .Pump && surface == .Cradle) || (preset == .Wrap && surface == .Handle) || (preset == .Handle && surface == .Wrap)
}

preset_generate :: proc(presets: []Grip_Preset, r: ^Grasp_Request, only := "", allocator := context.allocator) -> []Grasp_Candidate {
	out := make([dynamic]Grasp_Candidate, allocator)
	for &p in presets {
		if p.side != r.hand.side || !preset_compatible(p.style, r.style) {
			continue
		}
		if only != "" && p.name != only {
			continue
		}
		pose := grip_apply(&p, r.hand, r.surface)
		contact_refine(r, &pose)
		append(&out, Grasp_Candidate{pose, grasp_evaluate(r, &pose), p.name, p.priority})
	}
	slice.stable_sort_by(out[:], proc(a, b: Grasp_Candidate) -> bool {return candidate_rank(a) > candidate_rank(b)})
	return out[:]
}

GRIP_PROCEDURAL :: "Procedural"

// Where each hand's grip comes from: "" automatic (library grips and the
// procedural fit compete), "Procedural", or a preset's name.
Grip_Backend :: struct {
	presets: []Grip_Preset,
	right:   string,
	left:    string,
}

backend_generate :: proc(b: ^Grip_Backend, r: ^Grasp_Request, allocator := context.allocator) -> []Grasp_Candidate {
	choice := r.hand.side == .Right ? b.right : b.left
	if choice == GRIP_PROCEDURAL || len(b.presets) == 0 {
		return procedural_generate(r, allocator)
	}
	if choice != "" {
		chosen := preset_generate(b.presets, r, choice, allocator)
		if len(chosen) > 0 {
			return chosen
		}
	}
	all := make([dynamic]Grasp_Candidate, allocator)
	append(&all, ..preset_generate(b.presets, r, "", context.temp_allocator))
	append(&all, ..procedural_generate(r, context.temp_allocator))
	slice.stable_sort_by(all[:], proc(a, b: Grasp_Candidate) -> bool {return candidate_rank(a) > candidate_rank(b)})
	return all[:]
}

backend_generate_library :: proc(b: ^Grip_Backend, r: ^Grasp_Request, allocator := context.allocator) -> []Grasp_Candidate {
	choice := r.hand.side == .Right ? b.right : b.left
	if choice == GRIP_PROCEDURAL {
		return nil
	}
	return preset_generate(b.presets, r, choice, allocator)
}

// ---- the solve ----

Character_Rig :: struct {
	right:     Hand_Rig,
	left:      Hand_Rig,
	has_left:  bool,
	// The bone the weapon follows in game (hold_R, else hand_R).
	hold_bone: int,
	forward:   Vec3,
	up:        Vec3,
}

character_rig_from :: proc(s: ^Skeleton, pinky_follows_ring := false, allocator := context.allocator) -> (c: Character_Rig, ok: bool) {
	right, right_ok := hand_rig_build(s, .Right, allocator)
	if !right_ok {
		return
	}
	left, left_ok := hand_rig_build(s, .Left, allocator)
	right.pinky_follows_ring = pinky_follows_ring
	left.pinky_follows_ring = pinky_follows_ring
	hold := index_of(s^, "hold_R")
	return {right, left, left_ok, hold >= 0 ? hold : right.hand, UNIT_X, UNIT_Z}, true
}

Grip_Options :: struct {
	use_support_hand: bool,
	index_on_trigger: bool,
	// 0 keeps the weapon on the character's aim; 1 keeps the animated wrist.
	wrist_preference: f32,
	weapon_offset:    XForm,
	right_override:   Maybe(Hand_Pose),
	left_override:    Maybe(Hand_Pose),
	backend:          ^Grip_Backend,
	fast:             bool,
	// The support hand stays though the hold pose bends its wrist too far or
	// leaves it short: two-handed clips hold the weapon with both hands, and
	// the character's graph puts the hand on it while they play.
	keep_support:     bool,
	// How the weapon is brought to the shoulder as it is held (shoulder_move):
	// the hands are judged and placed with it there, so the firing hand takes
	// the grip its raised wrist can hold.
	shoulder:         Shoulder_Fit,
	// The character whose head and body the weapon keeps clear of, and the
	// poses besides the hold it is judged in (its clips' frames, in the
	// space of the bone the weapon hangs from: hang_bone); without frames,
	// the hold pose is the weapon's rest.
	body:             Maybe(Character_Kind),
	frames:           []Hold_Frame,
}

// The bone the weapon hangs from in game: the hold bone's parent (the
// prefab hangs the weapon there at the hold bone's place in the hold pose).
hang_bone :: proc(c: ^Character_Rig) -> int {
	p := c.right.skeleton.bones[c.hold_bone].parent
	return p >= 0 ? p : c.hold_bone
}

// The frames a placement is judged in: frames, else the hold pose as the
// weapon's rest.
judged_frames :: proc(kind: Character_Kind, character: ^Character_Rig, world: []XForm, frames: []Hold_Frame, allocator := context.temp_allocator) -> []Hold_Frame {
	if len(frames) > 0 {
		return frames
	}
	s := character.right.skeleton
	facing := body_facing(s, world, character.forward, character.up)
	names := make([]string, len(s.bones), context.temp_allocator)
	for b, i in s.bones {
		names[i] = b.name
	}
	frame, ok := hold_frame(kind, names, world, 1, s.bones[hang_bone(character)].name, s.bones[character.right.lower_arm].name, facing, true)
	if !ok {
		return nil
	}
	out := make([]Hold_Frame, 1, allocator)
	out[0] = frame
	return out
}

// How a weapon is brought to the right shoulder as it is held, the hands
// following it.
Shoulder_Fit :: enum u8 {
	None,
	// A launcher's tube laid on top of the shoulder: the RPG7 was held out in
	// front of the chest like a dart.
	Launcher,
	// A compact SMG raised until its rear end sits in the shoulder pocket: the
	// P90 (a 17 in bullpup) has no stock reaching back under the arm and was
	// held at the belly.
	Pocket,
}

// A compact SMG is shorter than this, in (the P90, 17 in; the Grease Gun is 25).
COMPACT_SMG :: f32(20)

// The top of the shoulder above its joint, in: where a launcher's tube rests.
SHOULDER_TOP :: f32(2.5)

// The shoulder pocket a stock rests in: this far in front of the shoulder
// joint, and this far below it.
SHOULDER_POCKET :: f32(2.5)
POCKET_DROP :: f32(1.5)

// How far a weapon held at weapon_world moves (world space) to come to the
// shoulder. A launcher's tube rests on top of the right shoulder: its
// underside beside the shoulder (the mesh's, from the profile) on the
// shoulder's top, above the joint. A compact SMG's rear end, on its bore,
// goes into the shoulder pocket.
shoulder_move :: proc(weapon: ^Weapon_Analysis, character: ^Character_Rig, world: []XForm, weapon_world: XForm, fit: Shoulder_Fit) -> Vec3 {
	shoulder := world[character.right.upper_arm].pos
	forward := rotate(weapon_world.rot, UNIT_X)
	switch fit {
	case .None:
	case .Launcher:
		bore := transform_point(weapon_world, weapon.bore_start)
		along := dot(shoulder - bore, forward)
		beside := bore + forward * along
		below := max(weapon.bore_diameter * 0.5, 1)
		if p := &weapon.profile; p.count > 0 && p.bin_width > 0 {
			k := clamp(int((weapon.bore_start.x + along - p.min_x) / p.bin_width), 0, p.count - 1)
			if p.samples[k] > 0 {
				below = max(weapon.bore_start.z - p.bottom[k], 0.5)
			}
		}
		return shoulder + UNIT_Z * (SHOULDER_TOP + below) - beside
	case .Pocket:
		butt := transform_point(weapon_world, Vec3{weapon.weapon_bounds.min.x, weapon.bore_start.y, weapon.bore_start.z})
		return shoulder + forward * SHOULDER_POCKET - UNIT_Z * POCKET_DROP - butt
	}
	return {}
}

GRIP_OPTIONS_DEFAULT :: Grip_Options {
	use_support_hand = true,
	index_on_trigger = true,
	wrist_preference = 0.35,
	weapon_offset    = XFORM_IDENTITY,
}

Grip_Solution :: struct {
	weapon_in_hold:   XForm,
	right:            Hand_Pose,
	left:             Maybe(Hand_Pose),
	right_quality:    Grasp_Quality,
	left_quality:     Maybe(Grasp_Quality),
	right_request:    Grasp_Request,
	left_request:     Maybe(Grasp_Request),
	right_reach:      Reach_Result,
	left_reach:       Reach_Result,
	right_correction: f32,
	left_correction:  f32,
	right_bend:       f32,
	left_bend:        f32,
	posed:            Character_Pose,
	right_source:     string,
	left_source:      string,
	notes:            [dynamic]string,
}

MAX_WRIST_BEND :: f32(70)

@(private)
bend_penalty :: proc "contextless" (bend: f32) -> f32 {
	return max(0, bend - 35) * 0.06 + max(0, bend - 60) * 0.2
}

// How far the hand bends against the forearm compared with rest, twist
// about the forearm left out (GripSolver.WristBend).
wrist_bend :: proc(pose: ^Character_Pose, arm: ^Hand_Rig) -> f32 {
	w := pose_world_of(pose)
	rest := arm.skeleton.rest_world
	rel := q_normalize(q_mul(conj(w[arm.lower_arm].rot), w[arm.hand].rot))
	rest_rel := q_normalize(q_mul(conj(rest[arm.lower_arm].rot), rest[arm.hand].rot))
	delta := q_normalize(q_mul(rel, conj(rest_rel)))
	forearm := rotate(conj(rest[arm.lower_arm].rot), rest[arm.hand].pos - rest[arm.lower_arm].pos)
	if length_sq(forearm) < 1e-8 {
		return deg(q_angle_between(QUAT_IDENTITY, delta))
	}
	swing, _ := swing_twist(delta, normalize(forearm))
	return deg(2 * math.acos(clamp(abs(swing.w), 0, 1)))
}

@(private)
Search_Step :: struct {
	stage: int,
	grip:  Grip_Candidate,
	// Index of the stage-0 grip this one varies (stage 1); its own index for stage 0.
	from:  int,
}

@(private)
search_steps :: proc(bvh: ^Mesh_Bvh, grip: Grip_Candidate) -> []Search_Step {
	out := make([dynamic]Search_Step, context.temp_allocator)
	stage0 := make([dynamic]Grip_Candidate, context.temp_allocator)
	rolls: []f32
	if grip.manual {
		around := []f32{0, -20, 20, -40, 40}
		grip_variants(bvh, grip, around, &stage0)
		rolls = []f32{-15, 15, -30, 30}
	} else {
		degrees := grip.style == .Overlay ? []f32{0, -15, 15, -30, 30, -45, 45} : []f32{0, -25, 25, -50, 50, -75, 75}
		if grip.style == .Handle {
			// All the way round a handle: which side of it the palm takes
			// turns a blade's flat and edge.
			degrees = []f32{0, -25, 25, -50, 50, -75, 75, -100, 100, -125, 125, -150, 150, 180}
		}
		grip_variants(bvh, grip, degrees, &stage0)
		if grip.style == .Cradle || grip.style == .Pump {
			for back in ([]f32{1.5, 3, 4.5, 6, 8}) {
				if slid, ok := grip_slide(bvh, grip, -back); ok {
					append(&stage0, slid)
				}
			}
		}
		rolls = []f32{-15, 15, -30, 30, -45, 45, -60, 60}
	}
	for g, i in stage0 {
		append(&out, Search_Step{0, g, i})
	}
	for origin, i in stage0 {
		for roll in rolls {
			s := origin.surface
			v := origin
			v.surface.axis = normalize(rotate(axis_angle_raw(s.normal, rad(roll)), s.axis))
			append(&out, Search_Step{1, v, i})
		}
	}
	return out[:]
}

@(private = "file")
grip_slide :: proc(bvh: ^Mesh_Bvh, grip: Grip_Candidate, dx: f32) -> (Grip_Candidate, bool) {
	s := grip.surface
	centre := s.center + UNIT_X * dx
	probed, ok := probe_from_inside(bvh^, centre, s.normal, s.axis)
	if !ok || dot(probed.normal, s.normal) < 0.5 || distance(probed.contact, s.contact + UNIT_X * dx) > 2.5 {
		return {}, false
	}
	axis := s.axis - probed.normal * dot(s.axis, probed.normal)
	if length_sq(axis) > 1e-4 {
		probed.axis = normalize(axis)
	}
	out := grip
	out.surface = probed
	return out, true
}

@(private = "file")
grip_variants :: proc(bvh: ^Mesh_Bvh, grip: Grip_Candidate, degrees: []f32, out: ^[dynamic]Grip_Candidate) {
	s := grip.surface
	for d in degrees {
		if abs(d) < 1e-3 {
			append(out, grip)
			continue
		}
		n := rotate(axis_angle_raw(s.axis, rad(d)), s.normal)
		probed, ok := probe_from_inside(bvh^, s.center, n, s.axis)
		if !ok || dot(probed.normal, n) <= 0.3 {
			continue
		}
		axis := s.axis - probed.normal * dot(s.axis, probed.normal)
		if length_sq(axis) > 1e-4 {
			probed.axis = normalize(axis)
		}
		v := grip
		v.surface = probed
		append(out, v)
	}
}

build_request :: proc(weapon: ^Weapon_Analysis, grip: Grip_Candidate, hand: ^Hand_Rig, bvh: ^Mesh_Bvh, options: ^Grip_Options, firing: bool, other: ^Hand_Shape, preferred: Maybe(XForm)) -> Grasp_Request {
	s := grip.surface
	index_toward: Vec3
	#partial switch grip.style {
	case .Cradle, .Pump:
		index_toward = UNIT_X
	case .Handle:
		index_toward = s.axis
	case:
		index_toward = normalize(UNIT_Z + UNIT_X * 0.3)
	}
	trigger: Maybe(Vec3)
	if firing && is_firearm(weapon.type.type) && grip.style == .Wrap {
		if t := analysis_part(weapon, .Trigger); t != nil {
			radius: f32 = 0.3
			if index := hand_finger(hand, .Index); index != nil {
				radius = index.radius
			}
			face := t.center
			if rear, ok := bvh_raycast(bvh^, t.center - UNIT_X * 3, UNIT_X, 3.2); ok && distance(rear.point, t.center) < 1.5 {
				face = rear.point
			}
			trigger = face - UNIT_X * radius
		}
	}
	offset: f32
	if grip.style == .Overlay {
		offset = other == nil ? 0.9 : overlay_gap(other, s)
	}
	return {
		hand = hand,
		weapon = bvh,
		surface = s,
		style = grip.style,
		index_toward = index_toward,
		trigger = trigger,
		index_off_trigger = !options.index_on_trigger,
		other_hand = other,
		preferred_wrist = preferred,
		palm_offset = offset,
		search_steps = 2,
	}
}

@(private = "file")
overlay_gap :: proc(other: ^Hand_Shape, s: Grip_Surface) -> f32 {
	gap: f32 = 0.6
	for seg in other.segments {
		gap = max(gap, dot(seg.b - s.contact, s.normal) + seg.radius)
	}
	return min(gap, 2.5)
}

@(private = "file")
quick_pose :: proc(r: ^Grasp_Request) -> Hand_Pose {
	return procedural_solve(r)
}

@(private = "file")
best_candidate :: proc(backend: ^Grip_Backend, r: ^Grasp_Request) -> Grasp_Candidate {
	list := backend_generate(backend, r, context.temp_allocator)
	if len(list) > 0 {
		return list[0]
	}
	pose := procedural_solve(r)
	return {pose, grasp_evaluate(r, &pose), GRIP_PROCEDURAL, 0}
}

// The backend's best candidates re-ranked by what their placement costs the arm.
@(private = "file")
choose :: proc(backend: ^Grip_Backend, requests: []Grasp_Request, penalty: proc(pose: ^Hand_Pose, data: rawptr) -> f32, data: rawptr) -> (Grasp_Candidate, Grasp_Request) {
	best: Grasp_Candidate
	best_request: Grasp_Request
	best_score := -F32_MAX
	for &request, i in requests {
		list := i == 0 ? backend_generate(backend, &request, context.temp_allocator) : backend_generate_library(backend, &request, context.temp_allocator)
		list = list[:min(len(list), 16)]
		if len(list) == 0 && i == 0 {
			one := make([]Grasp_Candidate, 1, context.temp_allocator)
			one[0] = best_candidate(backend, &request)
			list = one
		}
		for &c in list {
			score := candidate_rank(c) - penalty(&c.pose, data)
			if score > best_score {
				best_score = score
				best = c
				best_request = request
			}
		}
	}
	return best, best_request
}

// Weapon placement: barrel along the aim (firearms, a limited roll from the
// animation), grip in the animated palm.
@(private = "file")
place_weapon :: proc(weapon: ^Weapon_Analysis, character: ^Character_Rig, world: []XForm, right: ^Hand_Pose, options: ^Grip_Options) -> (weapon_world, in_hold: XForm) {
	hand_anim := world[character.right.hand]
	aim := from_axes(character.forward, cross(character.up, character.forward))
	implied := q_normalize(q_mul(hand_anim.rot, conj(right.wrist.rot)))
	rot: Quat
	if is_firearm(weapon.type.type) {
		relative := q_normalize(q_mul(conj(aim), implied))
		_, twist := swing_twist(relative, UNIT_X)
		roll := slerp(QUAT_IDENTITY, twist, clamp01(options.wrist_preference))
		angle := 2 * math.acos(clamp(abs(roll.w), 0, 1))
		if angle > rad(20) {
			roll = slerp(QUAT_IDENTITY, roll, rad(20) / angle)
		}
		rot = q_normalize(q_mul(aim, roll))
	} else {
		rot = implied
	}
	pos := hand_anim.pos - rotate(rot, right.wrist.pos)
	weapon_world = compose({pos, rot}, options.weapon_offset)
	if options.shoulder != .None {
		weapon_world.pos += shoulder_move(weapon, character, world, weapon_world, options.shoulder)
	}
	return weapon_world, to_local(world[character.hold_bone], weapon_world)
}

// Replays a solved grip on a pose: weapon on the hold bone, both hands on
// their weapon-space targets (weighted), fingers posed (GripSolver.Apply).
grip_apply_pose :: proc(pose: ^Character_Pose, character: ^Character_Rig, weapon_in_hold: XForm, right: ^Hand_Pose, left: Maybe(Hand_Pose), right_weight, left_weight: f32) -> (rr, lr: Reach_Result, rc, lc: f32) {
	world := pose_world_of(pose)
	weapon_world := compose(world[character.hold_bone], weapon_in_hold)
	right_target := compose(weapon_world, right.wrist)
	rc = deg(q_angle_between(world[character.right.hand].rot, right_target.rot))
	rr = arm_ik_solve(pose, &character.right, right_target, right_weight)
	arm_ik_apply_fingers(pose, &character.right, right, right_weight)
	lr = {true, 0, 0}
	if l, ok := left.?; ok && character.has_left && left_weight > 1e-4 {
		lp := l
		left_target := compose(weapon_world, lp.wrist)
		lc = deg(q_angle_between(pose_world_of(pose)[character.left.hand].rot, left_target.rot))
		lr = arm_ik_solve(pose, &character.left, left_target, left_weight)
		arm_ik_apply_fingers(pose, &character.left, &lp, left_weight)
	}
	return
}

@(private = "file")
Eval_Ctx :: struct {
	weapon:    ^Weapon_Analysis,
	character: ^Character_Rig,
	reference: ^Character_Pose,
	world:     []XForm,
	options:   ^Grip_Options,
	weapon_world: XForm,
	// The firing grip hangs below the bore (a pistol grip, an object's
	// underside): see upside_down_penalty.
	grip_below:   bool,
	// Keeping the weapon clear of the body (weapon_samples, the frames it is
	// judged in, the bone it hangs from) and, for a melee weapon's handle,
	// held as a hand holds one (handle_penalty, rest_penalty).
	points:       []Vec3,
	frames:       []Hold_Frame,
	hang:         int,
	handle:       bool,
	// Which end of it points up in the hand.
	toward:     Vec3,
	blade:        Blade,
	rests:        int,
}

// What a placement costs against the body and, for a handle, against how a
// hand holds a melee weapon.
@(private = "file")
hold_penalty :: proc(c: ^Eval_Ctx, weapon_world: XForm, pose: ^Hand_Pose) -> (penalty: f32) {
	if c.handle {
		penalty += handle_penalty(&c.character.right, pose.wrist, c.blade, c.toward)
	}
	if len(c.frames) == 0 {
		return
	}
	in_hand := to_local(c.world[c.hang], weapon_world)
	penalty += clearance_penalty(c.points, in_hand, c.frames)
	if c.handle && c.rests > 0 {
		for &f in c.frames {
			if f.rest {
				penalty += rest_penalty(in_hand, &f, c.toward) / f32(c.rests)
			}
		}
	}
	return
}

// A firing hand on a grip below the bore keeps its wrist below the bore.
// Palm down over the top, the Citizen's big hand touched as many fingers on
// the P90's receiver and the grenade's top as on their grips, and won: the
// weapon then sat inside its chest, out of sight (the Human's took the grip).
@(private = "file")
upside_down_penalty :: proc(c: ^Eval_Ctx, pose: ^Hand_Pose) -> f32 {
	return c.grip_below && pose.wrist.pos.z > c.weapon.bore_start.z ? 10 : 0
}

@(private = "file")
Search_Result :: struct {
	score:   f32,
	request: Grasp_Request,
	pose:    Hand_Pose,
}

@(private = "file")
Search_Job :: struct {
	steps: []Search_Step,
	idx:   []int,
	out:   []Search_Result,
	ctx:   ^Eval_Ctx,
	bvh:   ^Mesh_Bvh,
}

// Each palm placement judged by grasp quality and the wrist bend its weapon
// placement needs; the placements are independent, so they run in parallel.
@(private = "file")
run_search :: proc(steps: []Search_Step, idx: []int, ctx: ^Eval_Ctx, bvh: ^Mesh_Bvh) -> []Search_Result {
	job := Search_Job{steps, idx, make([]Search_Result, len(idx), context.temp_allocator), ctx, bvh}
	parallel_for(len(idx), proc(i: int, data: rawptr) {
		d := (^Search_Job)(data)
		c := d.ctx
		request := build_request(c.weapon, d.steps[d.idx[i]].grip, &c.character.right, d.bvh, c.options, true, nil, nil)
		pose := quick_pose(&request)
		w, _ := place_weapon(c.weapon, c.character, c.world, &pose, c.options)
		trial := pose_clone(c.reference, context.temp_allocator)
		arm_ik_solve(&trial, &c.character.right, compose(w, pose.wrist))
		bend := wrist_bend(&trial, &c.character.right)
		d.out[i] = {quality_score(grasp_evaluate(&request, &pose)) - bend_penalty(bend) - upside_down_penalty(c, &pose) - hold_penalty(c, w, &pose), request, pose}
	}, &job)
	return job.out
}

@(private = "file")
right_penalty :: proc(pose: ^Hand_Pose, data: rawptr) -> f32 {
	c := (^Eval_Ctx)(data)
	w, _ := place_weapon(c.weapon, c.character, c.world, pose, c.options)
	trial := pose_clone(c.reference, context.temp_allocator)
	arm_ik_solve(&trial, &c.character.right, compose(w, pose.wrist))
	return bend_penalty(wrist_bend(&trial, &c.character.right)) + upside_down_penalty(c, pose) + hold_penalty(c, w, pose)
}

@(private = "file")
left_penalty :: proc(pose: ^Hand_Pose, data: rawptr) -> f32 {
	c := (^Eval_Ctx)(data)
	trial := pose_clone(c.reference, context.temp_allocator)
	reach := arm_ik_solve(&trial, &c.character.left, compose(c.weapon_world, pose.wrist))
	return bend_penalty(wrist_bend(&trial, &c.character.left)) + reach.shortfall * 2
}

// The grip pipeline: hand placement and weapon placement searched together,
// the support hand avoiding the firing hand, then arm IK and fingers on the
// reference pose (GripSolver.Solve).
grip_solve :: proc(weapon: ^Weapon_Analysis, primary: Grip_Candidate, support: Maybe(Grip_Candidate), character: ^Character_Rig, reference: ^Character_Pose, options_in: Grip_Options = GRIP_OPTIONS_DEFAULT, allocator := context.allocator) -> Grip_Solution {
	options := options_in
	default_backend: Grip_Backend
	if options.backend == nil {
		options.backend = &default_backend
	}
	backend := options.backend
	bvh := new(Mesh_Bvh, allocator)
	bvh^ = weapon_bvh(weapon)
	world := slice.clone(pose_world_of(reference), allocator)
	right: Hand_Pose
	right_request: Grasp_Request
	right_source := "Procedural"
	left_source := "Procedural"
	weapon_world, weapon_in_hold: XForm
	ctx := Eval_Ctx{weapon, character, reference, world, &options, {}, primary.surface.contact.z < weapon.bore_start.z - 0.5, nil, nil, hang_bone(character), false, UNIT_X, {}, 0}
	// A firearm is aimed and brought to the shoulder (its seat keeps it out
	// of the body); a melee weapon or an item takes its place from the hand.
	if kind, has := options.body.?; has && !is_firearm(weapon.type.type) {
		ctx.points = weapon_samples(weapon, allocator = context.temp_allocator)
		ctx.frames = judged_frames(kind, character, world, options.frames)
		for f in ctx.frames {
			ctx.rests += f.rest ? 1 : 0
		}
	}
	if primary.style == .Handle && !is_firearm(weapon.type.type) {
		ctx.handle = true
		ctx.toward = primary.surface.axis.x < 0 ? -UNIT_X : UNIT_X
		ctx.blade = blade_of(weapon)
	}
	if fixed, ok := options.right_override.?; ok {
		right_request = build_request(weapon, primary, &character.right, bvh, &options, true, nil, nil)
		right = fixed
		right_source = "Edited"
		weapon_world, weapon_in_hold = place_weapon(weapon, character, world, &right, &options)
	} else {
		steps: []Search_Step
		if options.fast {
			one := make([]Search_Step, 1, context.temp_allocator)
			one[0] = {0, primary, 0}
			steps = one
		} else {
			steps = search_steps(bvh, primary)
		}
		stage0 := make([dynamic]int, context.temp_allocator)
		for s, i in steps {
			if s.stage == 0 {
				append(&stage0, i)
			}
		}
		results0 := run_search(steps, stage0[:], &ctx, bvh)
		win := 0
		for r, i in results0 {
			if r.score > results0[win].score {
				win = i
			}
		}
		best := results0[win]
		win_grip := steps[stage0[win]].from
		stage1 := make([dynamic]int, context.temp_allocator)
		for s, i in steps {
			if s.stage == 1 && s.from == win_grip {
				append(&stage1, i)
			}
		}
		for r in run_search(steps, stage1[:], &ctx, bvh) {
			if r.score > best.score {
				best = r
			}
		}
		right_request = best.request
		if options.fast {
			right = best.pose
		} else {
			base := build_request(weapon, primary, &character.right, bvh, &options, true, nil, nil)
			requests := []Grasp_Request{right_request, base}
			chosen, chosen_request := choose(backend, requests, right_penalty, &ctx)
			right = chosen.pose
			right_source = strings.clone(chosen.source, allocator)
			right_request = chosen_request
		}
		if right_request.style == .Handle {
			fist_onto_axis(&character.right, &right, right_request.surface)
		}
		weapon_world, weapon_in_hold = place_weapon(weapon, character, world, &right, &options)
	}
	ctx.weapon_world = weapon_world
	left: Maybe(Hand_Pose)
	left_quality: Maybe(Grasp_Quality)
	left_request: Maybe(Grasp_Request)
	if sup, has_support := support.?; has_support && options.use_support_hand && character.has_left {
		right_shape := new(Hand_Shape, allocator)
		right_shape^ = hand_shape_of(&character.right, &right, allocator)
		preferred := to_local(weapon_world, world[character.left.hand])
		if fixed, ok := options.left_override.?; ok {
			l := fixed
			req := build_request(weapon, sup, &character.left, bvh, &options, false, right_shape, preferred)
			left = l
			left_request = req
			left_quality = grasp_evaluate(&req, &l)
			left_source = "Edited"
		} else {
			best_score := -F32_MAX
			best_left_request: Maybe(Grasp_Request)
			best_support := 0
			steps: []Search_Step
			if options.fast {
				one := make([]Search_Step, 1, context.temp_allocator)
				one[0] = {0, sup, 0}
				steps = one
			} else {
				steps = search_steps(bvh, sup)
			}
			for step in steps {
				if step.stage == 1 && step.from != best_support {
					continue
				}
				request := build_request(weapon, step.grip, &character.left, bvh, &options, false, right_shape, preferred)
				pose := quick_pose(&request)
				quality := grasp_evaluate(&request, &pose)
				trial := pose_clone(reference, context.temp_allocator)
				reach := arm_ik_solve(&trial, &character.left, compose(weapon_world, pose.wrist))
				bend := wrist_bend(&trial, &character.left)
				score := quality_score(quality) - bend_penalty(bend) - reach.shortfall * 2
				if score > best_score {
					best_score = score
					left = pose
					left_quality = quality
					best_left_request = request
					if step.stage == 0 {
						best_support = step.from
					}
				}
			}
			if blr, have := best_left_request.?; have && !options.fast {
				base := build_request(weapon, sup, &character.left, bvh, &options, false, right_shape, preferred)
				requests := []Grasp_Request{blr, base}
				chosen, chosen_request := choose(backend, requests, left_penalty, &ctx)
				cp := chosen.pose
				left = cp
				left_source = strings.clone(chosen.source, allocator)
				cr := chosen_request
				left_quality = grasp_evaluate(&cr, &cp)
				left_request = cr
			} else if have {
				left_request = blr
			}
		}
		if lp, has := left.?; has {
			if req, has_req := left_request.?; has_req && req.style == .Handle && left_source != "Edited" {
				l := lp
				r := req
				fist_onto_axis(&character.left, &l, r.surface)
				left = l
				left_quality = grasp_evaluate(&r, &l)
			}
		}
	}
	posed := pose_clone(reference, allocator)
	rr, lr, rc, lc := grip_apply_pose(&posed, character, weapon_in_hold, &right, left, 1, 1)
	right_bend := wrist_bend(&posed, &character.right)
	left_bend: f32
	if _, ok := left.?; ok && character.has_left {
		left_bend = wrist_bend(&posed, &character.left)
	}
	one_handed := false
	if _, ok := left.?; ok && !is_firearm(weapon.type.type) && !options.keep_support && (left_bend > MAX_WRIST_BEND || !lr.reached) {
		one_handed = true
		left = nil
		left_quality = nil
		left_request = nil
		posed = pose_clone(reference, allocator)
		rr, lr, rc, lc = grip_apply_pose(&posed, character, weapon_in_hold, &right, nil, 1, 1)
		right_bend = wrist_bend(&posed, &character.right)
		left_bend = 0
	}
	sol := Grip_Solution {
		weapon_in_hold = weapon_in_hold,
		right = right,
		left = left,
		right_quality = grasp_evaluate(&right_request, &right),
		left_quality = left_quality,
		right_request = right_request,
		left_request = left_request,
		right_reach = rr,
		left_reach = lr,
		right_correction = rc,
		left_correction = lc,
		right_bend = right_bend,
		left_bend = left_bend,
		posed = posed,
		right_source = right_source,
		left_source = left == nil ? "" : left_source,
		notes = make([dynamic]string, allocator),
	}
	if !lr.reached && left != nil {
		append(&sol.notes, fmt.aprintf("Left hand falls %.1f in short of the support grip.", lr.shortfall, allocator = allocator))
	}
	if one_handed {
		append(&sol.notes, "Held one-handed: the second hand can't hold on comfortably in this hold.")
	}
	if right_bend > MAX_WRIST_BEND {
		append(&sol.notes, fmt.aprintf("Right wrist bends %.0f° against the forearm.", right_bend, allocator = allocator))
	}
	return sol
}

// A re-fit after an edit: the solved hands kept (or edited ones swapped in),
// the weapon re-placed and the arms solved again; no search (GripSolver.Refit).
grip_refit :: proc(weapon: ^Weapon_Analysis, previous: ^Grip_Solution, character: ^Character_Rig, reference: ^Character_Pose, options_in: Grip_Options, right_edit: Maybe(Hand_Pose) = nil, left_edit: Maybe(Hand_Pose) = nil, allocator := context.allocator) -> Grip_Solution {
	options := options_in
	r := previous.right
	if e, ok := right_edit.?; ok {
		r = e
	}
	l := previous.left
	if e, ok := left_edit.?; ok {
		l = e
	}
	world := pose_world_of(reference)
	_, weapon_in_hold := place_weapon(weapon, character, world, &r, &options)
	posed := pose_clone(reference, allocator)
	rr, lr, rc, lc := grip_apply_pose(&posed, character, weapon_in_hold, &r, l, 1, 1)
	right_quality := previous.right_quality
	if _, ok := right_edit.?; ok {
		req := previous.right_request
		right_quality = grasp_evaluate(&req, &r)
	}
	left_quality := previous.left_quality
	if le, ok := left_edit.?; ok {
		if req, has := previous.left_request.?; has {
			lp := le
			left_quality = grasp_evaluate(&req, &lp)
		}
	}
	right_bend := wrist_bend(&posed, &character.right)
	left_bend: f32
	if _, ok := l.?; ok && character.has_left {
		left_bend = wrist_bend(&posed, &character.left)
	}
	sol := Grip_Solution {
		weapon_in_hold = weapon_in_hold,
		right = r,
		left = l,
		right_quality = right_quality,
		left_quality = left_quality,
		right_request = previous.right_request,
		left_request = previous.left_request,
		right_reach = rr,
		left_reach = lr,
		right_correction = rc,
		left_correction = lc,
		right_bend = right_bend,
		left_bend = left_bend,
		posed = posed,
		right_source = right_edit == nil ? previous.right_source : "Edited",
		left_source = left_edit == nil ? previous.left_source : "Edited",
		notes = make([dynamic]string, allocator),
	}
	if !lr.reached && l != nil {
		append(&sol.notes, fmt.aprintf("Left hand falls %.1f in short of the support grip.", lr.shortfall, allocator = allocator))
	}
	if right_bend > MAX_WRIST_BEND {
		append(&sol.notes, fmt.aprintf("Right wrist bends %.0f° against the forearm.", right_bend, allocator = allocator))
	}
	return sol
}

grip_fit_score :: proc "contextless" (s: ^Grip_Solution) -> f32 {
	score := quality_score(s.right_quality) - bend_penalty(s.right_bend)
	if lq, ok := s.left_quality.?; ok {
		score += quality_score(lq)
	}
	if s.left != nil {
		score -= bend_penalty(s.left_bend) + s.left_reach.shortfall * 2
	}
	return score
}

// Citizen holdtypes worth trying for a weapon type, its default first.
@(private = "file")
HOLDS := [Weapon_Type][]int {
	.Pistol   = {1},
	.Revolver = {1},
	.Smg      = {2, 1},
	.Rifle    = {2, 3},
	.Sniper   = {2, 3},
	.Shotgun  = {3, 2},
	.Launcher = {7, 2},
	.Melee    = {6, 4},
	.Throwable = {4},
	.Item     = {4, 1},
	.Unarmed  = {5},
	.Custom   = {2, 1, 3, 4},
}

// A launcher 32 in or longer is a shoulder-fired tube (an RPG-7 is 37 in,
// the CC0 RPG7 at its real size 36 in) and keeps the Launcher hold: it fits
// the Rifle hold's hands better and was then carried like a rifle. Shorter
// launchers (an M79, 29 in) may still take the Rifle hold.
candidate_holds :: proc(t: Weapon_Type, length_in: f32) -> []int {
	if t == .Launcher && length_in >= 32 {
		return HOLDS[t][:1]
	}
	return HOLDS[t]
}

hold_label :: proc(hold: int) -> string {
	switch hold {
	case 1: return "Pistol"
	case 2: return "Rifle"
	case 3: return "Shotgun"
	case 4: return "Item"
	case 5: return "Fists"
	case 6: return "Melee"
	case 7: return "Launcher"
	}
	return fmt.tprintf("Hold %d", hold)
}

MAX_SLIDE_STEP :: f32(0.2)

// Slides a hand's grasp toward another point of the weapon, continuously
// (GripSolver.Slide): at most MAX_SLIDE_STEP per call.
grip_slide_hand :: proc(bvh: ^Mesh_Bvh, request: Grasp_Request, pose: Hand_Pose, point, normal: Vec3) -> (moved: Hand_Pose, next: Grasp_Request, ok: bool) {
	n := normalize(request.surface.normal)
	contact: Vec3
	if hit, hit_ok := bvh_raycast(bvh^, point + n * 1.5, -n, 3); hit_ok {
		contact = hit.point
	} else {
		nearest, near_ok := surface_from_point(bvh^, point + normal * 0.05, request.surface.axis)
		if !near_ok {
			return
		}
		contact = nearest.contact
	}
	delta := contact - request.surface.contact
	if length(delta) > MAX_SLIDE_STEP {
		contact = request.surface.contact + normalize(delta) * MAX_SLIDE_STEP
	}
	surface := request.surface
	surface.center = request.surface.center + (contact - request.surface.contact)
	surface.contact = contact
	moved = pose
	moved.wrist = {pose.wrist.pos + (surface.contact - request.surface.contact), pose.wrist.rot}
	next = request
	next.surface = surface
	slid := moved.wrist
	contact_refine(&next, &moved, 2)
	seat := moved.wrist.pos - slid.pos
	if length(seat) > MAX_SLIDE_STEP {
		moved.wrist.pos = slid.pos + normalize(seat) * MAX_SLIDE_STEP
	}
	turn := q_angle_between(slid.rot, moved.wrist.rot)
	max_turn := rad(3)
	if turn > max_turn {
		moved.wrist.rot = slerp(slid.rot, moved.wrist.rot, max_turn / turn)
	}
	return moved, next, true
}

// The support hand fitted on another region (the magazine during a reload),
// closest to the wrist the animation already has (GripSolver.SolveOnRegion).
solve_on_region :: proc(weapon: ^Weapon_Analysis, region: ^Grip_Region, character: ^Character_Rig, grip: ^Grip_Solution, preferred: Maybe(XForm), options_in: Grip_Options = GRIP_OPTIONS_DEFAULT) -> (Hand_Pose, bool) {
	options := options_in
	surface, has := region.surface.?
	if !has || !character.has_left {
		return {}, false
	}
	default_backend: Grip_Backend
	backend := options.backend != nil ? options.backend : &default_backend
	style: Grip_Style = surface.normal.z < -0.6 ? .Cradle : .Wrap
	candidate := Grip_Candidate{surface = surface, style = style, confidence = region.confidence, reason = region.reason}
	right_shape := hand_shape_of(&character.right, &grip.right)
	bvh := weapon_bvh(weapon)
	request := build_request(weapon, candidate, &character.left, &bvh, &options, false, &right_shape, preferred)
	if options.fast {
		return procedural_solve(&request), true
	}
	return best_candidate(backend, &request).pose, true
}

// ---- grips of a file's own arms ----

HOLDING_DISTANCE :: f32(2.5)
OWN_PRIORITY :: f32(2.5)

reference_world :: proc(a: ^Weapon_Analysis, allocator := context.temp_allocator) -> []XForm {
	s := a.asset.skeleton
	if clip := find_clip(&a.asset, a.reference_clip); clip != nil && frame_count(clip^) > 0 {
		return pose_world_alloc(s, frame(clip^, clamp(a.reference_frame, 0, frame_count(clip^) - 1)), allocator)
	}
	return slice.clone(s.rest_world, allocator)
}

// The hands of the file's reference pose captured on the surface each holds.
grips_extract :: proc(a: ^Weapon_Analysis, source: string, own := false, allocator := context.allocator) -> []Grip_Preset {
	out := make([dynamic]Grip_Preset, allocator)
	s := &a.asset.skeleton
	if len(s.bones) == 0 || bvh_empty(weapon_bvh(a)) {
		return out[:]
	}
	world := reference_world(a)
	bvh := weapon_bvh(a)
	for side in ([]Side{.Right, .Left}) {
		rig, ok := hand_rig_build(s, side, context.temp_allocator)
		if !ok || len(rig.fingers) < 3 {
			continue
		}
		palm := transform_point(world[rig.hand], rig.palm_center)
		candidate := side == .Right ? a.primary : a.support
		style: Grip_Style = side == .Right ? (a.type.type == .Melee || a.type.type == .Throwable ? .Handle : .Wrap) : .Cradle
		surface: Grip_Surface
		have := false
		if c, has := candidate.?; has && distance(c.surface.contact, palm) < rig.hand_length {
			surface = c.surface
			style = c.style
			have = true
		} else {
			hint := side == .Right ? UNIT_Z : UNIT_X
			surface, have = surface_from_point(bvh, palm, hint)
		}
		if !have || distance(surface.contact, palm) > HOLDING_DISTANCE + palm_thickness(&rig) {
			continue
		}
		name := fmt.tprintf("%s · %s", source, side == .Right ? "right" : "left")
		p := grip_capture(&rig, world, surface, style, name, source, allocator)
		if p.palm.z < -0.12 {
			continue
		}
		p.weapon_type = strings.clone(weapon_type_name(a.type.type), allocator)
		if own {
			p.priority = OWN_PRIORITY
		}
		append(&out, p)
	}
	return out[:]
}

// ---- weapon regions ----

Grip_Region_Kind :: enum u8 {
	Primary_Grip,
	Secondary_Grip,
	Trigger,
	Support,
	Forbidden,
}

Grip_Region :: struct {
	kind:         Grip_Region_Kind,
	center:       Vec3,
	half_extents: Vec3,
	surface:      Maybe(Grip_Surface),
	confidence:   f32,
	reason:       string,
	manual:       bool,
}

region_contains :: proc "contextless" (r: Grip_Region, p: Vec3, margin: f32 = 0) -> bool {
	d := vabs(p - r.center)
	return d.x <= r.half_extents.x + margin && d.y <= r.half_extents.y + margin && d.z <= r.half_extents.z + margin
}

region_label :: proc(k: Grip_Region_Kind) -> string {
	switch k {
	case .Primary_Grip: return "Primary grip"
	case .Secondary_Grip: return "Secondary grip"
	case .Trigger: return "Trigger"
	case .Support: return "Magazine"
	case .Forbidden: return "Keep clear"
	}
	return ""
}

@(private = "file")
region_from_grip :: proc(kind: Grip_Region_Kind, g: Grip_Candidate) -> Grip_Region {
	s := g.surface
	half := Vec3{max(0.5, (s.extent_back + s.extent_forward) * 0.5), max(0.4, s.width * 0.5), max(0.4, s.depth * 0.5)}
	return {kind, s.center, half, s, g.confidence, g.reason, g.manual}
}

regions_detect :: proc(a: ^Weapon_Analysis, allocator := context.allocator) -> []Grip_Region {
	out := make([dynamic]Grip_Region, allocator)
	if p, ok := a.primary.?; ok {
		append(&out, region_from_grip(.Primary_Grip, p))
	}
	if s, ok := a.support.?; ok {
		append(&out, region_from_grip(.Secondary_Grip, s))
	}
	if t := analysis_part(a, .Trigger); t != nil {
		append(&out, Grip_Region{kind = .Trigger, center = t.center, half_extents = {0.35, 0.25, 0.5}, confidence = t.confidence, reason = "trigger"})
	}
	if mag, ok := magazine_region(a); ok {
		append(&out, mag)
	}
	forbidden_regions(a, &out)
	return out[:]
}

// The magazine the support hand grabs during reloads (GripRegions.Magazine).
magazine_region :: proc(a: ^Weapon_Analysis) -> (Grip_Region, bool) {
	t := a.type.type
	bvh := weapon_bvh(a)
	if !is_firearm(t) || t == .Revolver || t == .Launcher || bvh_empty(bvh) {
		return {}, false
	}
	box: Bounds
	has_box := false
	reason := ""
	length := analysis_length(a)
	if part := analysis_part(a, .Magazine); part != nil {
		tris := part_triangles(a, part)
		if len(tris) > 0 {
			box = triangle_bounds(a.asset.mesh, tris)
			has_box = true
			reason = part.bone != "" ? fmt.tprintf("magazine (%s)", part.bone) : "magazine"
		}
	}
	if !has_box && t == .Pistol {
		if grip, ok := a.primary.?; ok {
			z := grip.surface.center.z - 1.5
			if hit, hit_ok := bvh_raycast(bvh, grip.surface.center, -UNIT_Z, 12); hit_ok {
				z = hit.point.z
			}
			c := Vec3{grip.surface.center.x, grip.surface.center.y, z + 0.6}
			box = {c - {0.6, 0.5, 0.6}, c + {0.6, 0.5, 0.6}}
			has_box = true
			reason = "bottom of the grip (magazine well)"
		}
	}
	if !has_box && t == .Shotgun {
		p := a.profile
		grip_x := a.weapon_bounds.min.x + length * 0.35
		if pg, ok := a.primary.?; ok {
			grip_x = pg.surface.center.x
		}
		x := grip_x + 1.5
		if tr := analysis_part(a, .Trigger); tr != nil {
			x = tr.center.x
		}
		x += 2.5
		bin := p_bin(p, x)
		if p_has(p, bin) {
			c := Vec3{x, (p.left[bin] + p.right[bin]) * 0.5, p.bottom[bin] + 0.5}
			box = {c - {1.2, 0.6, 0.5}, c + {1.2, 0.6, 0.5}}
			has_box = true
			reason = "loading port under the receiver"
		}
	}
	if !has_box {
		box, reason, has_box = protrusion_ahead_of_grip(a)
	}
	if !has_box {
		return {}, false
	}
	center := b_center(box)
	half := b_size(box) * 0.5
	inside := Vec3{center.x, center.y, box.min.z + max(0.4, b_size(box).z * 0.35)}
	surface: Maybe(Grip_Surface)
	if t == .Pistol || strings.has_prefix(reason, "loading port") {
		if s, ok := probe_from_inside(bvh, inside + UNIT_Z * 0.3, -UNIT_Z, UNIT_X); ok {
			surface = s
		}
	}
	if surface == nil {
		if s, ok := probe_from_inside(bvh, inside, normalize(Vec3{0.1, 1, -0.15}), UNIT_Z); ok {
			surface = s
		}
	}
	return {.Support, center, half, surface, strings.has_prefix(reason, "magazine") ? 0.8 : 0.5, strings.clone(reason), false}, true
}

@(private = "file")
protrusion_ahead_of_grip :: proc(a: ^Weapon_Analysis) -> (Bounds, string, bool) {
	p := a.profile
	length := analysis_length(a)
	grip_x := a.weapon_bounds.min.x + length * 0.35
	if pg, ok := a.primary.?; ok {
		grip_x = pg.surface.center.x
	}
	trigger_x := grip_x + 1.5
	if tr := analysis_part(a, .Trigger); tr != nil {
		trigger_x = tr.center.x
	}
	from := p_bin(p, max(grip_x + 1, trigger_x + 0.4))
	to := p_bin(p, grip_x + min(12, length * 0.45))
	if to <= from {
		return {}, "", false
	}
	receiver_bottom := p_percentile(p, .Bottom, 0.7, p_bin(p, a.weapon_bounds.min.x + length * 0.2), p_bin(p, a.weapon_bounds.min.x + length * 0.8))
	Run :: struct {
		start, end: int,
	}
	runs := make([dynamic]Run, context.temp_allocator)
	start := -1
	for i in 0 ..= p.count {
		on := i < p.count && p_has(p, i) && i >= from && i <= to && p.bottom[i] < receiver_bottom - 1.2
		if on && start < 0 {
			start = i
		} else if !on && start >= 0 {
			if i - start >= 2 {
				append(&runs, Run{start, i - 1})
			}
			start = -1
		}
	}
	if len(runs) == 0 {
		return {}, "", false
	}
	run := runs[0]
	best := F32_MAX
	for r in runs {
		d := abs(p_x(p, (r.start + r.end) / 2) - trigger_x)
		if d < best {
			best = d
			run = r
		}
	}
	x0 := p_x(p, run.start) - p.bin_width * 0.5
	x1 := p_x(p, run.end) + p.bin_width * 0.5
	bottom, left, right := F32_MAX, -F32_MAX, F32_MAX
	for i in run.start ..= run.end {
		if p_has(p, i) {
			bottom = min(bottom, p.bottom[i])
			left = max(left, p.left[i])
			right = min(right, p.right[i])
		}
	}
	reason := fmt.tprintf("drop below the receiver ahead of the grip (%s in)", num1(receiver_bottom - bottom))
	return {{x0, right, bottom}, {x1, left, receiver_bottom}}, reason, true
}

@(private = "file")
forbidden_regions :: proc(a: ^Weapon_Analysis, out: ^[dynamic]Grip_Region) {
	t := a.type.type
	if is_firearm(t) {
		muzzle := a.bore_end
		if m, ok := a.muzzle.?; ok {
			muzzle = m.model.pos
		}
		l := muzzle_clear_length(a)
		r := max(0.6, a.bore_diameter)
		append(out, Grip_Region{kind = .Forbidden, center = muzzle - UNIT_X * l * 0.5, half_extents = {l * 0.5, r, r}, confidence = 0.8, reason = "muzzle"})
	} else if handle, ok := a.primary.?; t == .Melee && ok {
		axis := handle.surface.axis
		b := a.weapon_bounds
		far := dot(b.max - handle.surface.center, axis) > dot(b.min - handle.surface.center, axis) ? b.max : b.min
		start := handle.surface.center + axis * (handle.surface.extent_forward + 1)
		append(out, Grip_Region{kind = .Forbidden, center = (start + far) * 0.5, half_extents = vabs(far - start) * 0.5 + {0.5, 0.5, 0.5}, confidence = 0.5, reason = "blade / head"})
	}
}

// How far back from the muzzle the hands stay off a firearm.
muzzle_clear_length :: proc(a: ^Weapon_Analysis) -> f32 {
	return min(3, analysis_length(a) * 0.12)
}
