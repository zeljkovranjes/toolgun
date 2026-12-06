package domain

// The Arm Retargeter's solve (Code/Core/Retargeting: HandRetargeter, TwoBoneIk,
// HandMotionOptions; Code/Core/Animation/QuaternionContinuity; and the bake
// options of the editor's HandEditorPipeline.Bake). Each mapped joint's
// rotation from its rest is carried through its semantic frames; digits with
// other joint counts share their curl; then the wrist follows the source's
// travel or its grip on the weapon, the arm reaching it with two-bone IK.

import "core:math"
import "core:strings"

Hand_Motion_Options :: struct {
	transfer_wrist_position: bool,
	scale_wrist_travel:      bool,
	// Source-to-target model axes for wrist travel, when known.
	wrist_travel_basis:      Maybe(quaternion128),
	solve_arm_ik:            bool,
	preserve_weapon_grip:    bool,
	// The source weapon's offset onto the target eye, in centimetres; the grip
	// is locked to it and never scaled per arm.
	weapon_space_offset:     Maybe([3]f32),
	// A full-body source's eye as its head carries it: the weapon space
	// follows it frame by frame, weapon_space_offset holding at its rest.
	carried_eye:             Maybe(Carried_Eye),
	// Puts each shoulder where the source holds its own against the grip,
	// scaled by arm length, so the elbow folds as the source's does (s&box's
	// weapon clips move the clavicles back; off: the library keeps the rest).
	place_shoulders:         bool,
	// A target with forearm twist bones keeps its forearm a hinge under the
	// upper arm; the hand carries the pronation and the model's twist
	// constraints spread it along the forearm (off: the library's roll).
	hinge_forearm:           bool,
	// Poses the forearm twist bones (Wrist_Motion.twist) from the hand's
	// twist, for a model with no constraint driving them (an FBX's arms).
	bake_twist_bones:        bool,
	// Bends each finger joint as far as the source's bends against the palm
	// (its rest bend and its motion from rest), not by the source's motion
	// alone: s&box's FPS arms rest with their fingers bent 20 to 30 degrees a
	// joint, and a source resting straight curled them that much past it,
	// the index through the gun (off: the library's, motion from rest).
	match_finger_bend:       bool,
}

// An eye carried by a bone: where it sits in the bone's rest frame, and where
// it is at rest.
Carried_Eye :: struct {
	bone:  int,
	local: [3]f32,
	rest:  [3]f32,
}

HAND_MOTION_DEFAULTS :: Hand_Motion_Options {
	transfer_wrist_position = true,
	scale_wrist_travel      = true,
	solve_arm_ik            = true,
	preserve_weapon_grip    = true,
	place_shoulders         = true,
	hinge_forearm           = true,
	match_finger_bend       = true,
}

// A sampled clip: the locals of frame f's bone b at f * bones + b.
Arm_Clip :: struct {
	name:    string,
	fps:     f32,
	looping: bool,
	frames:  int,
	locals:  []Arm_XForm,
}

arm_clip_frame :: proc(clip: Arm_Clip, bones, frame: int) -> []Arm_XForm {
	return clip.locals[frame * bones:(frame + 1) * bones]
}

// One stream of poses: digit angles unwrap against the frames before them.
Pose_Stream :: struct {
	profile: ^Hand_Profile,
	options: Hand_Motion_Options,
	curl:    [][]f32,
	spread:  [][]f32,
}

pose_stream_make :: proc(profile: ^Hand_Profile, options: Hand_Motion_Options, allocator := context.allocator) -> Pose_Stream {
	context.allocator = allocator
	s := Pose_Stream {
		profile = profile,
		options = options,
		curl    = make([][]f32, len(profile.distributions)),
		spread  = make([][]f32, len(profile.distributions)),
	}
	for d, i in profile.distributions {
		s.curl[i] = make([]f32, len(d.source))
		s.spread[i] = make([]f32, len(d.source))
		for k in 0 ..< len(d.source) {
			s.curl[i][k] = math.nan_f32()
			s.spread[i][k] = math.nan_f32()
		}
	}
	return s
}

@(private)
unwrap :: proc(values: [][]f32, digit, joint: int, angle: f32) -> f32 {
	a := angle
	previous := values[digit][joint]
	if arm_finite(previous) {
		// MathF.Round rounds half to even.
		a += 2 * math.PI * round_half_even((previous - a) / (2 * math.PI))
	}
	values[digit][joint] = a
	return a
}

// Rounds to the nearest integer, a half to the even one (MathF.Round).
@(private)
round_half_even :: proc(x: f32) -> f32 {
	r := math.floor(x + 0.5)
	if r - x == 0.5 && math.mod(r, 2) != 0 {
		r -= 1
	}
	return r
}

@(private)
signed_angle :: proc(twist: quaternion128, axis: [3]f32) -> f32 {
	angle := 2 * math.atan2(twist.x * axis.x + twist.y * axis.y + twist.z * axis.z, twist.w)
	if angle > math.PI {
		angle -= 2 * math.PI
	}
	if angle < -math.PI {
		angle += 2 * math.PI
	}
	return angle
}

// The target pose for a source pose (locals in, locals out): rotations only;
// unmapped bones and every translation keep the target's rest. stream nil
// solves a single pose without angle history.
solve_hands :: proc(profile: ^Hand_Profile, source_locals: []Arm_XForm, stream: ^Pose_Stream, out: []Arm_XForm) -> (error: string) {
	p := profile
	if issues := validate_pose(p.source, source_locals, context.temp_allocator); len(issues) > 0 {
		return issues_text(issues)
	}
	ns := len(p.source.bones)
	nt := len(p.target.bones)
	source_world := make([]Arm_XForm, ns, context.temp_allocator)
	arm_to_world(p.source, source_locals, source_world)
	if issues := validate_pose(p.source, source_world, context.temp_allocator); len(issues) > 0 {
		return issues_text(issues)
	}
	source_deltas := make([]quaternion128, ns, context.temp_allocator)
	for i in 0 ..< ns {
		source_deltas[i] = arm_normalize_q(source_world[i].rot * arm_conj(p.source.rest_world[i].rot))
	}
	target_deltas := make([]quaternion128, nt, context.temp_allocator)
	for &d in target_deltas {
		d = 1
	}
	solved := make([]bool, nt, context.temp_allocator)
	bend := stream != nil && stream.options.match_finger_bend
	for pair in p.pairs {
		parent_source: quaternion128 = pair.source_parent >= 0 ? source_deltas[pair.source_parent] : 1
		parent_target: quaternion128 = pair.target_parent >= 0 ? target_deltas[pair.target_parent] : 1
		canonical := arm_normalize_q(arm_conj(pair.source_frame) * arm_conj(parent_source) * source_deltas[pair.source] * pair.source_frame)
		if bend && pair.rest_bend != 0 {
			// First bent to where the source's joint rests, then moved as it moves.
			canonical = arm_normalize_q(arm_axis_angle({0, 1, 0}, pair.rest_bend) * canonical)
		}
		target_deltas[pair.target] = arm_normalize_q(parent_target * pair.target_frame * canonical * arm_conj(pair.target_frame))
		solved[pair.target] = true
	}
	for digit, d in p.distributions {
		curls := make([]f32, len(digit.source), context.temp_allocator)
		spread: f32 = 0
		previous := source_deltas[digit.source_wrist]
		for s in 0 ..< len(digit.source) {
			frame := digit.source_frames[s]
			delta := source_deltas[digit.source[s]]
			canonical := arm_normalize_q(arm_conj(frame) * arm_conj(previous) * delta * frame)
			swing, curl := arm_swing_twist(canonical, {0, 1, 0})
			curls[s] = signed_angle(curl, {0, 1, 0})
			if stream != nil {
				curls[s] = unwrap(stream.curl, d, s, curls[s])
			}
			if s <= digit.proximal_source_index {
				_, splay := arm_swing_twist(swing, {0, 0, 1})
				angle := signed_angle(splay, {0, 0, 1})
				if stream != nil {
					angle = unwrap(stream.spread, d, s, angle)
				}
				spread += angle
			}
			previous = delta
		}
		accumulated := target_deltas[digit.target_wrist]
		for t in 0 ..< len(digit.target) {
			angle: f32 = 0
			for s in 0 ..< len(curls) {
				angle += digit.weights[t * len(digit.source) + s] * curls[s]
			}
			if bend {
				angle += digit.rest_bend[t]
			}
			motion := arm_axis_angle({0, 1, 0}, angle)
			if t == 0 {
				motion = arm_axis_angle({0, 0, 1}, spread) * motion
			}
			frame := digit.target_frames[t]
			accumulated = arm_normalize_q(accumulated * frame * motion * arm_conj(frame))
			target_deltas[digit.target[t]] = accumulated
			solved[digit.target[t]] = true
		}
	}
	target_world := make([]Arm_XForm, nt, context.temp_allocator)
	for b, i in p.target.bones {
		out[i] = b.rest
		if solved[i] {
			desired := target_deltas[i] * p.target.rest_world[i].rot
			out[i].rot = arm_normalize_q(b.parent < 0 ? desired : arm_conj(target_world[b.parent].rot) * desired)
		}
		target_world[i] = b.parent < 0 ? out[i] : arm_compose(target_world[b.parent], out[i])
	}
	if issues := validate_pose(p.target, out, context.temp_allocator); len(issues) > 0 {
		return issues_text(issues)
	}
	if issues := validate_pose(p.target, target_world, context.temp_allocator); len(issues) > 0 {
		return issues_text(issues)
	}
	return ""
}

// Holden's analytic two-bone IK: world deltas for the upper and lower joint
// bringing c onto target (b' = a + upper (b - a), c' = b' + lower (c - b)).
two_bone_ik :: proc(a, b, c, target: [3]f32, soften: f32 = 0.02, stable_bend_axis: Maybe([3]f32) = nil) -> (upper, lower: quaternion128) {
	EPS :: 1e-5
	lab := arm_distance(a, b)
	lcb := arm_distance(b, c)
	max_ext := lab + lcb
	if max_ext < 1e-4 {
		return 1, 1
	}
	at := target - a
	dist := arm_length(at)
	if dist < EPS {
		return 1, 1
	}
	lat := soft_clamp(dist, max_ext, soften)
	lat = clamp(lat, EPS, max_ext - EPS * max_ext)
	ab := b - a
	ac := c - a
	bc := c - b
	axis_raw := arm_cross(ac, ab)
	axis0: [3]f32
	if arm_length(axis_raw) < EPS * lab * lcb || arm_length(axis_raw) < 1e-8 {
		acn := arm_normalize(ac)
		fallback, has := stable_bend_axis.?
		if !has {
			fallback = arm_perpendicular(acn)
		}
		projection := fallback - arm_dot(fallback, acn) * acn
		axis0 = arm_length(projection) > 1e-8 ? arm_normalize(projection) : arm_perpendicular(acn)
	} else {
		axis0 = arm_normalize(axis_raw)
	}
	ac_ab0 := arm_angle_between(ac, ab)
	ba_bc0 := arm_angle_between(-ab, bc)
	ac_ab1 := math.acos(clamp((lcb * lcb - lab * lab - lat * lat) / (-2 * lab * lat), -1, 1))
	ba_bc1 := math.acos(clamp((lat * lat - lab * lab - lcb * lcb) / (-2 * lab * lcb), -1, 1))
	r0 := arm_axis_angle(axis0, ac_ab1 - ac_ab0)
	r1 := arm_axis_angle(axis0, ba_bc1 - ba_bc0)
	r2 := arm_from_to(ac, at)
	return arm_normalize_q(r2 * r0), arm_normalize_q(r2 * r0 * r1)
}

@(private)
soft_clamp :: proc(d, maximum, soften: f32) -> f32 {
	s := clamp(soften, 0, 0.5)
	start := maximum * (1 - s)
	if s <= 0 {
		return min(d, maximum)
	}
	if d <= start {
		return d
	}
	r := maximum - start
	return start + r * (1 - math.exp(-(d - start) / r))
}

@(private)
set_world_rotation :: proc(rig: Arm_Skeleton, locals, world: []Arm_XForm, bone: int, rotation: quaternion128) {
	parent := rig.bones[bone].parent
	locals[bone].rot = arm_normalize_q(parent < 0 ? rotation : arm_conj(world[parent].rot) * rotation)
	arm_to_world(rig, locals, world)
}

// The end of an arm chain: the wrist, or for a hand that hangs under an IK
// control instead of its forearm (para's FPS arms), where the forearm's rest
// relation to the hand puts it.
@(private)
chain_end :: proc(rig: Arm_Skeleton, world: []Arm_XForm, lower, wrist: int) -> [3]f32 {
	if arm_descends(rig, wrist, lower) {
		return world[wrist].pos
	}
	local := arm_rotate(arm_conj(rig.rest_world[lower].rot), rig.rest_world[wrist].pos - rig.rest_world[lower].pos)
	return world[lower].pos + arm_rotate(world[lower].rot, local)
}

// The wrist where the source's travel or grip puts it, the arm reaching it.
apply_wrist_motion :: proc(profile: ^Hand_Profile, source_locals, target: []Arm_XForm, options: Hand_Motion_Options) -> (error: string) {
	p := profile
	offset, has_offset := options.weapon_space_offset.?
	if has_offset && options.solve_arm_ik {
		for s in p.fps_shoulders {
			target[s.bone].pos = s.pos
		}
	}
	source_world := make([]Arm_XForm, len(p.source.bones), context.temp_allocator)
	arm_to_world(p.source, source_locals, source_world)
	world := make([]Arm_XForm, len(p.target.bones), context.temp_allocator)
	for pair in p.wrist_motion {
		arm_to_world(p.target, target, world)
		basis, has_basis := options.wrist_travel_basis.?
		if !has_basis {
			basis = pair.basis
		}
		travel := arm_rotate(basis, source_world[pair.source].pos - p.source.rest_world[pair.source].pos)
		desired := p.target.rest_world[pair.target].pos + travel * (options.scale_wrist_travel ? pair.scale : 1)
		wrist_rotation := world[pair.target].rot
		if has_offset {
			wrist_rotation = arm_normalize_q(source_world[pair.source].rot * pair.grip_rotation_offset)
			desired = source_world[pair.source].pos + offset + arm_rotate(source_world[pair.source].rot, pair.source_grip_local) - arm_rotate(wrist_rotation, pair.target_grip_local)
		}
		upper, lower := pair.upper_arm, pair.forearm
		if options.solve_arm_ik && upper >= 0 && lower >= 0 {
			if has_offset && options.place_shoulders && pair.source_upper_arm >= 0 {
				shoulder := desired + (source_world[pair.source_upper_arm].pos - source_world[pair.source].pos) * pair.scale
				moved := pair.clavicle >= 0 ? pair.clavicle : upper
				at := world[moved].pos + shoulder - world[upper].pos
				parent := p.target.bones[moved].parent
				target[moved].pos = parent < 0 ? at : arm_rotate(arm_conj(world[parent].rot), at - world[parent].pos)
				arm_to_world(p.target, target, world)
			}
			if has_offset {
				if p.target.bones[upper].parent < 0 {
					target[upper].pos = clear_elbow_fold(world[upper].pos, world[lower].pos, chain_end(p.target, world, lower, pair.target), desired)
					arm_to_world(p.target, target, world)
				}
				upper_length, lower_length := arm_distance(world[upper].pos, world[lower].pos), arm_distance(world[lower].pos, chain_end(p.target, world, lower, pair.target))
				reach := upper_length + lower_length
				// The span the arm has folded tight: unequal segments (the
				// Drillimpact PSX arms' upper arm is 8 cm the longer) cannot
				// bring the wrist nearer the shoulder than their difference.
				nearest := abs(upper_length - lower_length) * 1.02
				to_grip := desired - world[upper].pos
				distance := arm_length(to_grip)
				shoulder, moved := world[upper].pos, false
				if distance > reach * 0.98 && distance > 1e-5 {
					shoulder, moved = world[upper].pos + to_grip / distance * (distance - reach * 0.98), true
				} else if distance < nearest && distance > 1e-5 {
					// A grip at the shoulder (a holster): the shoulder end backs
					// off rather than the arm stretching through itself.
					shoulder, moved = world[upper].pos - to_grip / distance * (nearest - distance), true
				}
				if moved {
					parent := p.target.bones[upper].parent
					target[upper].pos = parent < 0 ? shoulder : arm_rotate(arm_conj(world[parent].rot), shoulder - world[parent].pos)
					arm_to_world(p.target, target, world)
				}
			}
			upper_delta, lower_delta := two_bone_ik(world[upper].pos, world[lower].pos, chain_end(p.target, world, lower, pair.target), desired, 0, pair.bend_axis)
			old_lower := world[lower].rot
			set_world_rotation(p.target, target, world, upper, upper_delta * world[upper].rot)
			set_world_rotation(p.target, target, world, lower, lower_delta * old_lower)
			if has_offset && pair.source_forearm >= 0 && pair.source_upper_arm >= 0 {
				// The source's bend plane, carried between the shoulder-to-wrist axes.
				axis := chain_end(p.target, world, lower, pair.target) - world[upper].pos
				source_axis := source_world[pair.source].pos - source_world[pair.source_upper_arm].pos
				if arm_length2(axis) > 1e-8 && arm_length2(source_axis) > 1e-8 {
					axis = arm_normalize(axis)
					source_axis = arm_normalize(source_axis)
					actual := world[lower].pos - world[upper].pos
					wanted := source_world[pair.source_forearm].pos - source_world[pair.source_upper_arm].pos
					wanted -= source_axis * arm_dot(wanted, source_axis)
					wanted = arm_rotate(arm_from_to(source_axis, axis), wanted)
					actual -= axis * arm_dot(actual, axis)
					if arm_length2(actual) > 1e-6 && arm_length2(wanted) > 1e-6 {
						actual = arm_normalize(actual)
						wanted = arm_normalize(wanted)
						angle := math.atan2(arm_dot(axis, arm_cross(actual, wanted)), arm_dot(actual, wanted))
						pole := arm_axis_angle(axis, angle)
						old_lower = world[lower].rot
						set_world_rotation(p.target, target, world, upper, pole * world[upper].rot)
						set_world_rotation(p.target, target, world, lower, pole * old_lower)
					}
				}
			}
			if has_offset && !pair.has_twist_helpers {
				// Pronation in the forearm, about elbow to wrist, so the grip stays.
				axis := chain_end(p.target, world, lower, pair.target) - world[lower].pos
				if arm_length2(axis) > 1e-8 {
					rest_relative := arm_normalize_q(arm_conj(p.target.rest_world[lower].rot) * p.target.rest_world[pair.target].rot)
					relaxed_lower := arm_normalize_q(wrist_rotation * arm_conj(rest_relative))
					delta := arm_normalize_q(relaxed_lower * arm_conj(world[lower].rot))
					_, roll := arm_swing_twist(delta, arm_normalize(axis))
					set_world_rotation(p.target, target, world, lower, roll * world[lower].rot)
				}
			}
			if options.hinge_forearm && pair.has_twist_helpers {
				// No roll at the elbow beyond the hinge: the forearm where the
				// upper arm's rest relation carries it, swung onto its direction.
				// The wrist's rotation set below puts the pronation in the hand.
				end := chain_end(p.target, world, lower, pair.target)
				local := arm_rotate(arm_conj(world[lower].rot), end - world[lower].pos)
				if arm_length2(local) > 1e-8 {
					hinge := arm_normalize_q(world[upper].rot * arm_conj(p.target.rest_world[upper].rot) * p.target.rest_world[lower].rot)
					swing := arm_from_to(arm_rotate(hinge, local), end - world[lower].pos)
					set_world_rotation(p.target, target, world, lower, arm_normalize_q(swing * hinge))
				}
			}
			if !arm_descends(p.target, pair.target, lower) {
				at := chain_end(p.target, world, lower, pair.target)
				parent := p.target.bones[pair.target].parent
				target[pair.target].pos = parent < 0 ? at : arm_rotate(arm_conj(world[parent].rot), at - world[parent].pos)
				arm_to_world(p.target, target, world)
			}
			set_world_rotation(p.target, target, world, pair.target, wrist_rotation)
			if options.bake_twist_bones && len(pair.twist) > 0 {
				// The hand's twist against the forearm, about the forearm, spread
				// over its twist bones by their share.
				axis := chain_end(p.target, world, lower, pair.target) - world[lower].pos
				if arm_length2(axis) > 1e-8 {
					axis = arm_normalize(axis)
					carried := arm_normalize_q(world[lower].rot * arm_conj(p.target.rest_world[lower].rot))
					relaxed := arm_normalize_q(carried * p.target.rest_world[pair.target].rot)
					_, hand_twist := arm_swing_twist(arm_normalize_q(world[pair.target].rot * arm_conj(relaxed)), axis)
					angle := signed_angle(hand_twist, axis)
					for share in pair.twist {
						if arm_descends(p.target, pair.target, share.bone) {
							continue
						}
						set_world_rotation(p.target, target, world, share.bone, arm_normalize_q(arm_axis_angle(axis, angle * share.fraction) * carried * p.target.rest_world[share.bone].rot))
					}
				}
			}
			if has_offset && arm_distance(world[pair.target].pos, desired) > 0.1 {
				return "The target arm cannot reach the weapon grip without stretching. Adjust the rig's shoulder placement or disable Preserve weapon grip."
			}
		} else {
			parent := p.target.bones[pair.target].parent
			target[pair.target].pos = parent < 0 ? desired : arm_rotate(arm_conj(world[parent].rot), desired - world[parent].pos)
			target[pair.target].rot = arm_normalize_q(parent < 0 ? wrist_rotation : arm_conj(world[parent].rot) * wrist_rotation)
		}
	}
	if issues := validate_pose(p.target, target, context.temp_allocator); len(issues) > 0 {
		return issues_text(issues)
	}
	return ""
}

@(private)
preserve_tracks :: proc(profile: ^Hand_Profile, source_locals, target: []Arm_XForm) {
	if len(profile.preserved) == 0 {
		return
	}
	source_world := make([]Arm_XForm, len(profile.source.bones), context.temp_allocator)
	arm_to_world(profile.source, source_locals, source_world)
	world := make([]Arm_XForm, len(profile.target.bones), context.temp_allocator)
	for pair in profile.preserved {
		arm_to_world(profile.target, target, world)
		parent := profile.target.bones[pair[1]].parent
		target[pair[1]] = parent < 0 ? source_world[pair[0]] : arm_to_local(world[parent], source_world[pair[0]])
	}
}

// The next pose of a stream: the solve, the wrist motion, the preserved tracks.
pose_stream_step :: proc(s: ^Pose_Stream, source_locals: []Arm_XForm, out: []Arm_XForm) -> (error: string) {
	if error = solve_hands(s.profile, source_locals, s, out); error != "" {
		return
	}
	if s.options.transfer_wrist_position {
		if error = apply_wrist_motion(s.profile, source_locals, out, s.options); error != "" {
			return
		}
	}
	preserve_tracks(s.profile, source_locals, out)
	return ""
}

// One pose without history and without wrist motion.
retarget_pose :: proc(profile: ^Hand_Profile, source_locals: []Arm_XForm, out: []Arm_XForm) -> (error: string) {
	return solve_hands(profile, source_locals, nil, out)
}

// Every bone's rotation track on one hemisphere from frame to frame.
align_frames :: proc(locals: []Arm_XForm, bones: int) {
	frames := bones > 0 ? len(locals) / bones : 0
	for b in 0 ..< bones {
		if frames < 2 {
			return
		}
		previous := locals[b].rot
		for f in 1 ..< frames {
			q := locals[f * bones + b].rot
			if arm_q_dot(previous, q) < 0 {
				q = arm_q(-q.x, -q.y, -q.z, -q.w)
			}
			locals[f * bones + b].rot = q
			previous = q
		}
	}
}

// A clip on the target: every frame through one stream, signs made continuous.
// A carried eye moves the weapon space with the source's eye, frame by frame.
// A weapon given (in weapon space) keeps each digit out of it; contact, when
// given, receives how deep they were and are.
bake_clip :: proc(profile: ^Hand_Profile, clip: Arm_Clip, options: Hand_Motion_Options, allocator := context.allocator, weapon: ^Weapon_Shape = nil, contact: ^Contact_Report = nil) -> (out: Arm_Clip, error: string) {
	if clip.frames == 0 {
		return {}, "Source animation has no frames."
	}
	ns := len(profile.source.bones)
	nt := len(profile.target.bones)
	stream := pose_stream_make(profile, options, context.temp_allocator)
	offsets := weapon_offsets(profile.source, clip, options, context.temp_allocator)
	out = {
		name    = clip.name,
		fps     = clip.fps,
		looping = clip.looping,
		frames  = clip.frames,
		locals  = make([]Arm_XForm, clip.frames * nt, allocator),
	}
	for f in 0 ..< clip.frames {
		if offsets != nil {
			stream.options.weapon_space_offset = offsets[f]
		}
		frame_error := pose_stream_step(&stream, clip.locals[f * ns:(f + 1) * ns], out.locals[f * nt:(f + 1) * nt])
		if frame_error != "" {
			delete(out.locals, allocator)
			return {}, frame_error
		}
	}
	if offset, has := options.weapon_space_offset.?; has && weapon != nil {
		report := keep_digits_outside(profile, clip, &out, offsets, offset, weapon)
		if contact != nil {
			contact^ = report
		}
	}
	align_frames(out.locals, nt)
	return out, ""
}

// The weapon space offset of each frame of a clip on the source when a
// carried eye moves it (nil when it is fixed): the rest offset less the eye's
// travel from its rest, the eye's path averaged over the frames within a
// tenth of a second either side (around the loop for a looping clip) so the
// head's frame-to-frame jitter does not shake the hands.
weapon_offsets :: proc(rig: Arm_Skeleton, clip: Arm_Clip, options: Hand_Motion_Options, allocator := context.allocator) -> [][3]f32 {
	offset, has_offset := options.weapon_space_offset.?
	eye, carried := options.carried_eye.?
	if !has_offset || !carried || clip.frames == 0 || eye.bone < 0 || eye.bone >= len(rig.bones) {
		return nil
	}
	n := len(rig.bones)
	world := make([]Arm_XForm, n, context.temp_allocator)
	path := make([][3]f32, clip.frames, context.temp_allocator)
	for f in 0 ..< clip.frames {
		arm_to_world(rig, arm_clip_frame(clip, n, f), world)
		x := world[eye.bone]
		path[f] = x.pos + arm_rotate(x.rot, eye.local)
	}
	half := max(int(math.round((clip.fps > 0 ? clip.fps : 30) * 0.1)), 0)
	out := make([][3]f32, clip.frames, allocator)
	for f in 0 ..< clip.frames {
		sum: [3]f32
		for k in -half ..= half {
			i := f + k
			i = clip.looping ? (i % clip.frames + clip.frames) % clip.frames : clamp(i, 0, clip.frames - 1)
			sum += path[i]
		}
		out[f] = offset - (sum / f32(2 * half + 1) - eye.rest)
	}
	return out
}

// The bone carrying a full-body source's eye: its head, the one nearest the
// root among bones with "head" in their names (mixamorig:Head, Bip01 Head,
// DEF-head), on a rig that also has legs; -1 for a view-space FPS rig (one
// with a camera or weapon_root bone) or a rig without a head or legs.
body_head :: proc(rig: Arm_Skeleton) -> int {
	head, depth, legs := -1, max(int), false
	for b, i in rig.bones {
		for name in ([?]string{"camera", "view_camera", "camera_root", "weapon_root"}) {
			if strings.equal_fold(b.name, name) {
				return -1
			}
		}
		for word in arm_tokenize(b.name) {
			switch word {
			case "head":
				d := 0
				for p := b.parent; p >= 0; p = rig.bones[p].parent {
					d += 1
				}
				if d < depth {
					head, depth = i, d
				}
			case "foot", "toe", "thigh", "calf", "shin", "knee", "leg", "upleg":
				legs = true
			}
		}
	}
	return legs ? head : -1
}

// The options a bake runs with: a weapon source (a model, a file in view
// space, or a rig with weapon_root) keeps both palms on its grip, offset by
// the difference of the two eyes; wrist travel in view space keeps its axes.
// The library fixes that offset at the source's rest eye; a full-body source
// (body_head) kneels, crouches and walks away from it, so its weapon space
// follows the eye as the head carries it (an offset given stays fixed).
Bake_Source :: struct {
	rig:        Arm_Skeleton,
	mapping:    Hand_Mapping,
	axes:       View_Axes,
	// A compiled or source model (VMDL), not a file of animation.
	is_model:   bool,
}

bake_options :: proc(source: Bake_Source, target: Arm_Skeleton, target_map: Hand_Mapping, options: Hand_Motion_Options) -> (out: Hand_Motion_Options, note: string) {
	out = options
	view_space := source.is_model || (source.axes.up == 2 && source.axes.front == 0)
	weapon := false
	for b in source.rig.bones {
		weapon ||= strings.equal_fold(b.name, "weapon_root")
	}
	if options.preserve_weapon_grip && options.transfer_wrist_position && ((!source.is_model && view_space) || weapon) {
		if _, given := options.weapon_space_offset.?; !given {
			eye := source_eye(source)
			out.weapon_space_offset = eye_position(target, target_map) - eye
			if head := body_head(source.rig); head >= 0 && !source.is_model {
				r := source.rig.rest_world[head]
				out.carried_eye = Carried_Eye{head, arm_rotate(arm_conj(r.rot), eye - r.pos), eye}
			}
		}
	}
	if _, given := options.wrist_travel_basis.?; !given && view_space {
		out.wrist_travel_basis = quaternion128(1)
	}
	if _, carried := out.carried_eye.?; carried {
		note = "Preserved both palm grip anchors in a weapon space that follows the source's eye as its head carries it through the clip; weapon motion is not scaled per arm."
	} else if _, has := out.weapon_space_offset.?; has {
		note = "Preserved both palm grip anchors in one fixed weapon space; weapon motion is not scaled per arm."
	}
	return
}

// ---- MANO hands ---------------------------------------------------------------------------

MANO_JOINTS := [16]string{"wrist", "index1", "index2", "index3", "middle1", "middle2", "middle3", "pinky1", "pinky2", "pinky3", "ring1", "ring2", "ring3", "thumb1", "thumb2", "thumb3"}
MANO_PARENTS := [16]int{-1, 0, 1, 2, 0, 4, 5, 0, 7, 8, 0, 10, 11, 0, 13, 14}
MANO_TIPS := [5]string{"thumb", "index", "middle", "ring", "pinky"}

mano_bone_name :: proc(side: Hand_Side, joint: string, allocator := context.allocator) -> string {
	return strings.concatenate({"mano_", side == .Left ? "l" : "r", "_", joint}, allocator)
}

// A MANO hand's skeleton from its rest joints and tips (metres; identity rest
// rotations), in centimetres.
mano_skeleton :: proc(side: Hand_Side, joints: [16][3]f32, tips: [5][3]f32, allocator := context.allocator) -> Arm_Skeleton {
	context.allocator = allocator
	bones := make([]Arm_Bone, 21)
	for j in 0 ..< 16 {
		parent := MANO_PARENTS[j]
		offset := parent < 0 ? joints[j] : joints[j] - joints[parent]
		bones[j] = {mano_bone_name(side, MANO_JOINTS[j]), parent, {offset * 100, 1}}
	}
	for t in 0 ..< 5 {
		last := -1
		for name, j in MANO_JOINTS {
			if name == strings.concatenate({MANO_TIPS[t], "3"}, context.temp_allocator) {
				last = j
			}
		}
		bones[16 + t] = {mano_bone_name(side, strings.concatenate({MANO_TIPS[t], "_tip"}, context.temp_allocator)), last, {(tips[t] - joints[last]) * 100, 1}}
	}
	return arm_skeleton_from(bones)
}

mano_hand :: proc(side: Hand_Side, rig: Arm_Skeleton, allocator := context.allocator) -> Hand_Rig {
	context.allocator = allocator
	find :: proc(rig: Arm_Skeleton, side: Hand_Side, joint: string) -> int {
		return arm_bone_index(rig, mano_bone_name(side, joint, context.temp_allocator))
	}
	roles := [5]Digit_Role{.Thumb, .Index, .Middle, .Ring, .Pinky}
	names := [5]string{"thumb", "index", "middle", "ring", "pinky"}
	digits := make([]Digit_Chain, 5)
	for k in 0 ..< 5 {
		segments := make([]int, 3)
		for j in 0 ..< 3 {
			segments[j] = find(rig, side, strings.concatenate({names[k], j == 0 ? "1" : j == 1 ? "2" : "3"}, context.temp_allocator))
		}
		digits[k] = {role = roles[k], segments = segments, metacarpal = -1, tip = find(rig, side, strings.concatenate({names[k], "_tip"}, context.temp_allocator))}
	}
	return {side = side, wrist = find(rig, side, "wrist"), clavicle = -1, upper_arm = -1, forearm = -1, digits = digits}
}

// A right MANO hand mirrored across X = 0 into a left one.
mano_mirror :: proc(joints: ^[16][3]f32, tips: ^[5][3]f32, rotations: ^[16]quaternion128) {
	for &j in joints {j.x = -j.x}
	for &t in tips {t.x = -t.x}
	for &q in rotations {q = arm_q(q.x, -q.y, -q.z, q.w)}
}

// A MANO pose onto a target skeleton's hand of that side: the target's locals
// (bones the hand does not move keep their rest).
mano_retarget :: proc(left: bool, joints: [16][3]f32, tips: [5][3]f32, rotations: [16]quaternion128, target: Arm_Skeleton, out: []Arm_XForm) -> (error: string) {
	context.allocator = context.temp_allocator
	joints, tips, rotations := joints, tips, rotations
	side := left ? Hand_Side.Left : Hand_Side.Right
	if left {
		mano_mirror(&joints, &tips, &rotations)
	}
	source := mano_skeleton(side, joints, tips)
	source_map := detect_hands(source, {mano_hand(side, source)})
	target_map := detect_hands(target)
	hand, found := hand_of(target_map, side)
	if !found {
		return strings.concatenate({"The target has no ", left ? "left" : "right", " hand the retargeter recognizes."})
	}
	profile, issues := calibrate_hands(source, source_map, target, detect_hands(target, {hand}))
	if len(issues) > 0 {
		return issues_text(issues)
	}
	locals := arm_rest_locals(source)
	for j in 0 ..< 16 {
		locals[j].rot = arm_normalize_q(rotations[j])
	}
	return retarget_pose(&profile, locals, out)
}
