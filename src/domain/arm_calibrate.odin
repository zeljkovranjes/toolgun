package domain

// The Arm Retargeter's calibration (Code/Core/Calibration: HandFrames,
// HandRetargetProfile, HandViewSpace; Code/Target/HandTargetFit). Every
// mapped joint gets a semantic frame on each rig, X along the joint, Z out of
// the back of the hand, Y the curl hinge, so a rotation is carried between
// rigs whatever their bones' local axes are. Digits with different joint
// counts share their curl by chain length.

import "core:math"
import "core:strings"

// A rotation of a source joint carried onto a target joint relative to their
// parents' motion, in their semantic frames.
Rotation_Pair :: struct {
	source, target:               int,
	source_parent, target_parent: int,
	source_frame, target_frame:   quaternion128,
	// A digit joint's rest bend on the source less the target's, about the
	// joint's curl hinge (see rest_bend); 0 for every other joint.
	rest_bend:                    f32,
}

// How a wrist's travel, grip and arm reach carry over.
Wrist_Motion :: struct {
	source, target:       int,
	upper_arm, forearm:   int,
	// The target's clavicle (-1 unmapped), which carries the shoulder.
	clavicle:             int,
	basis:                quaternion128,
	scale:                f32,
	bend_axis:            [3]f32,
	grip_rotation_offset: quaternion128,
	source_grip_local:    [3]f32,
	target_grip_local:    [3]f32,
	has_twist_helpers:    bool,
	// The forearm's twist bones (parents first) and the share of the hand's
	// twist each takes, for a model with nothing to drive them.
	twist:                []Twist_Share,
	source_forearm:       int,
	source_upper_arm:     int,
}

// A digit whose joint counts differ: its curl spread over the target's joints
// by chain length. weights[t * len(source) + s].
Digit_Distribution :: struct {
	source_wrist, target_wrist:  int,
	source, target:              []int,
	source_frames:               []quaternion128,
	target_frames:               []quaternion128,
	weights:                     []f32,
	proximal_source_index:       int,
	// Per target joint: the source's rest bend shared as its curl is, less
	// the target joint's own.
	rest_bend:                   []f32,
}

// A target digit's bending joints, knuckle first, and their semantic frames.
Driven_Digit :: struct {
	wrist:  int,
	joints: []int,
	frames: []quaternion128,
}

Shoulder_Position :: struct {
	bone: int,
	pos:  [3]f32,
}

Twist_Share :: struct {
	bone:     int,
	fraction: f32,
}

// A calibration shared by every pose and clip of these two rigs.
Hand_Profile :: struct {
	source, target: Arm_Skeleton,
	notes:          []string,
	pairs:          []Rotation_Pair,
	distributions:  []Digit_Distribution,
	// Every target digit whose joints the solve bends.
	digits:         []Driven_Digit,
	// Source, target bone.
	preserved:      [][2]int,
	wrist_motion:   []Wrist_Motion,
	fps_shoulders:  []Shoulder_Position,
}

// Palm frames given by hand (model space, X forward, Z out of the back), per side.
Palm_Frames :: [Hand_Side]Maybe(quaternion128)

// A frame with X along primary and Z the part of dorsal across it; false when
// either is zero or they are parallel.
arm_try_basis :: proc(primary, dorsal: [3]f32) -> (frame: quaternion128, ok: bool) {
	frame = 1
	if !arm_finite3(primary) || !arm_finite3(dorsal) || !arm_finite(arm_length2(primary)) || !arm_finite(arm_length2(dorsal)) ||
	   arm_length2(primary) < 1e-12 || arm_length2(dorsal) < 1e-12 {
		return
	}
	x := arm_normalize(primary)
	z := arm_normalize(dorsal)
	z -= x * arm_dot(z, x)
	if arm_length2(z) < 1e-8 {
		return
	}
	z = arm_normalize(z)
	y := arm_cross(z, x)
	return arm_normalize_q(arm_from_rows(x, y, z)), true
}

// A palm frame from manual directions (the mapping dialog's forward and dorsal).
arm_palm_frame :: proc(forward, dorsal: [3]f32) -> (frame: quaternion128, ok: bool) {
	return arm_try_basis(forward, dorsal)
}

// The palm's frame from its knuckles: forward to their middle, dorsal across
// the index to pinky line (a mitten's widest span, turned by the thumb).
arm_try_palm :: proc(rig: Arm_Skeleton, hand: Hand_Rig) -> (frame: quaternion128, ok: bool) {
	frame = 1
	fingers := make([dynamic]Digit_Chain, context.temp_allocator)
	for role in ([4]Digit_Role{.Index, .Middle, .Ring, .Pinky}) {
		for d in hand.digits {
			if d.role == role {
				append(&fingers, d)
			}
		}
	}
	first, last: [3]f32
	if len(fingers) >= 2 {
		first = rig.rest_world[fingers[0].segments[0]].pos
		last = rig.rest_world[fingers[len(fingers) - 1].segments[0]].pos
	} else {
		thumb := -1
		for d, i in hand.digits {
			if d.role == .Thumb {
				thumb = i
				break
			}
		}
		non_thumb := make([dynamic]Digit_Chain, context.temp_allocator)
		for d in hand.digits {
			if d.role != .Thumb {
				append(&non_thumb, d)
			}
		}
		if thumb < 0 || len(non_thumb) < 2 {
			return
		}
		span: f32 = 0
		for a in non_thumb {
			for b in non_thumb {
				pa := rig.rest_world[a.segments[0]].pos
				pb := rig.rest_world[b.segments[0]].pos
				if arm_length2(pa - pb) <= span {
					continue
				}
				span = arm_length2(pa - pb)
				first, last = pa, pb
			}
		}
		thumb_pos := rig.rest_world[hand.digits[thumb].segments[0]].pos
		radial := arm_length2(first - thumb_pos) - arm_length2(last - thumb_pos)
		if abs(radial) < span * 1e-4 {
			return
		}
		if radial > 0 {
			first, last = last, first
		}
	}
	middle: [3]f32
	for d in hand.digits {
		middle += rig.rest_world[d.segments[0]].pos
	}
	middle /= f32(len(hand.digits))
	forward := middle - rig.rest_world[hand.wrist].pos
	dorsal := arm_cross(first - last, forward) * (hand.side == .Left ? 1 : -1)
	return arm_try_basis(forward, dorsal)
}

// A digit's joints that bend with it: its metacarpal, then its segments.
digit_joints :: proc(d: Digit_Chain, allocator := context.temp_allocator) -> []int {
	out := make([dynamic]int, 0, len(d.segments) + 1, allocator)
	if d.metacarpal >= 0 {
		append(&out, d.metacarpal)
	}
	append(&out, ..d.segments)
	return out[:]
}

// Where joint i of a digit points: to the next joint, else its tip, else on
// from the joint before it.
digit_direction :: proc(rig: Arm_Skeleton, hand: Hand_Rig, d: Digit_Chain, joints: []int, i: int) -> [3]f32 {
	current := rig.rest_world[joints[i]].pos
	if i + 1 < len(joints) {
		return rig.rest_world[joints[i + 1]].pos - current
	}
	if d.tip >= 0 && arm_length2(rig.rest_world[d.tip].pos - current) > 1e-12 {
		return rig.rest_world[d.tip].pos - current
	}
	before := i > 0 ? joints[i - 1] : hand.wrist
	return current - rig.rest_world[before].pos
}

// A digit joint's bend at rest about its frame's curl hinge (Y, positive
// towards the palm): from the direction before it (from the wrist to the
// knuckle, for the first segment) to its own, in the plane the hinge turns
// it in. Metacarpals shape the hand rather than bend with a grip: they count
// as straight. The thumb's first segment counts like any other: a thumb
// resting further across the palm than the source's would otherwise lie
// over the slide (the Human arms' rest 15 degrees past the pistol pack's).
rest_bend :: proc(rig: Arm_Skeleton, hand: Hand_Rig, d: Digit_Chain, joints: []int, i: int, frame: quaternion128) -> f32 {
	first := d.metacarpal >= 0 ? 1 : 0
	if i < first {
		return 0
	}
	before := i > first ? digit_direction(rig, hand, d, joints, i - 1) : rig.rest_world[joints[i]].pos - rig.rest_world[hand.wrist].pos
	along := digit_direction(rig, hand, d, joints, i)
	hinge := arm_rotate(frame, {0, 1, 0})
	before -= hinge * arm_dot(before, hinge)
	along -= hinge * arm_dot(along, hinge)
	if arm_length2(before) < 1e-12 || arm_length2(along) < 1e-12 {
		return 0
	}
	return math.atan2(arm_dot(hinge, arm_cross(before, along)), arm_dot(before, along))
}

// Weights conserving a source chain's total curl over a target chain, by how
// their normalised lengths overlap: out[t * len(source) + s].
overlap_weights :: proc(source, target: []f32, allocator := context.allocator) -> []f32 {
	weights := make([]f32, len(source) * len(target), allocator)
	source_total, target_total: f32
	for v in source {source_total += v}
	for v in target {target_total += v}
	s0: f32 = 0
	for s in 0 ..< len(source) {
		s1 := s0 + source[s] / source_total
		t0: f32 = 0
		for t in 0 ..< len(target) {
			t1 := t0 + target[t] / target_total
			weights[t * len(source) + s] = max(0, min(s1, t1) - max(s0, t0)) / (s1 - s0)
			t0 = t1
		}
		s0 = s1
	}
	return weights
}

@(private)
arm_reach_length :: proc(rig: Arm_Skeleton, hand: Hand_Rig) -> f32 {
	if hand.upper_arm >= 0 && hand.forearm >= 0 {
		return arm_distance(rig.rest_world[hand.upper_arm].pos, rig.rest_world[hand.forearm].pos) + arm_distance(rig.rest_world[hand.forearm].pos, rig.rest_world[hand.wrist].pos)
	}
	total: f64 = 0
	count := 0
	for d in hand.digits {
		if len(d.segments) > 0 {
			total += f64(arm_distance(rig.rest_world[d.segments[0]].pos, rig.rest_world[hand.wrist].pos))
			count += 1
		}
	}
	return count == 0 ? 1 : f32(total / f64(count))
}

// Half way from the wrist to the knuckles, in the wrist's frame.
@(private)
grip_local :: proc(rig: Arm_Skeleton, hand: Hand_Rig) -> [3]f32 {
	knuckles: [3]f32
	count := 0
	for d in hand.digits {
		if d.role != .Thumb {
			knuckles += rig.rest_world[d.segments[0]].pos
			count += 1
		}
	}
	if count == 0 {
		return {}
	}
	knuckles /= f32(count)
	return arm_rotate(arm_conj(rig.rest_world[hand.wrist].rot), (knuckles - rig.rest_world[hand.wrist].pos) * 0.5)
}

// The calibration of a source rig onto a target rig. Fails with every issue
// found: an invalid or unconfirmed mapping, a degenerate frame, no common side.
calibrate_hands :: proc(source: Arm_Skeleton, source_map: Hand_Mapping, target: Arm_Skeleton, target_map: Hand_Mapping, source_palms: Palm_Frames = {}, target_palms: Palm_Frames = {}, allocator := context.allocator) -> (profile: Hand_Profile, issues: []Rig_Issue) {
	context.allocator = allocator
	errors := make([dynamic]Rig_Issue)
	append(&errors, ..validate_hands(source, source_map.hands))
	append(&errors, ..validate_hands(target, target_map.hands))
	if source_map.needs_review || target_map.needs_review {
		append(&errors, Rig_Issue{"mapping-review", "Confirm ambiguous source and target roles in Hand Mapping before calibration.", nil, -1})
	}
	if len(errors) > 0 {
		return {}, errors[:]
	}
	pairs := make([dynamic]Rotation_Pair)
	distributions := make([dynamic]Digit_Distribution)
	digits := make([dynamic]Driven_Digit)
	notes := make([dynamic]string)
	wrist_motion := make([dynamic]Wrist_Motion)
	matched := 0
	palm :: proc(rig: Arm_Skeleton, hand: Hand_Rig, overrides: Palm_Frames, label: string, errors: ^[dynamic]Rig_Issue) -> (frame: quaternion128, ok: bool) {
		if given, has := overrides[hand.side].?; has {
			l := given.x * given.x + given.y * given.y + given.z * given.z + given.w * given.w
			if arm_finite(l) && abs(l - 1) < 1e-3 {
				return given, true
			}
		} else if frame, ok = arm_try_palm(rig, hand); ok {
			return
		}
		append(errors, Rig_Issue{"palm-frame", strings.concatenate({label, " ", HAND_SIDE_NAMES[hand.side], " palm orientation cannot be calibrated from this geometry. Correct the digit mapping or provide a palm frame."}), hand.side, -1})
		return 1, false
	}
	digit_frames :: proc(rig: Arm_Skeleton, hand: Hand_Rig, d: Digit_Chain, joints: []int, dorsal: [3]f32, label: string, errors: ^[dynamic]Rig_Issue) -> []quaternion128 {
		out := make([]quaternion128, len(joints))
		for i in 0 ..< len(joints) {
			frame, ok := arm_try_basis(digit_direction(rig, hand, d, joints, i), dorsal)
			if !ok {
				append(errors, Rig_Issue{"digit-frame", strings.concatenate({label, " ", HAND_SIDE_NAMES[hand.side], " ", DIGIT_ROLE_NAMES[d.role], " has a degenerate joint frame. Correct the chain or terminal mapping."}), hand.side, joints[i]})
				return nil
			}
			out[i] = frame
		}
		return out
	}
	same_digit :: proc(a, b: Digit_Chain) -> bool {
		return a.role == b.role && (a.role != .Extra || a.extra_slot == b.extra_slot)
	}
	for target_hand in target_map.hands {
		side := target_hand.side
		side_name := HAND_SIDE_NAMES[side]
		source_hand, found := hand_of(source_map, side)
		if !found {
			append(&notes, strings.concatenate({"No source ", side_name, " hand; target hand remains at its local rest pose."}))
			continue
		}
		matched += 1
		source_palm, source_ok := palm(source, source_hand, source_palms, "Source", &errors)
		target_palm, target_ok := palm(target, target_hand, target_palms, "Target", &errors)
		if !source_ok || !target_ok {
			continue
		}
		source_dorsal := arm_rotate(source_palm, {0, 0, 1})
		target_dorsal := arm_rotate(target_palm, {0, 0, 1})
		twist_helpers := false
		twist := make([dynamic]Twist_Share)
		for h in target_hand.helpers {
			if !strings.contains(strings.to_lower(target.bones[h].name, context.temp_allocator), "twist") {
				continue
			}
			twist_helpers = true
			// A forearm twist bone takes the hand's twist by how far along the
			// forearm the middle of its span lies (WRAD's Twist0 a quarter,
			// Twist1 three quarters).
			lower, wrist := target_hand.forearm, target_hand.wrist
			if lower < 0 || !arm_descends(target, h, lower) || arm_descends(target, h, wrist) {
				continue
			}
			elbow := target.rest_world[lower].pos
			along := target.rest_world[wrist].pos - elbow
			if arm_length2(along) < 1e-8 {
				continue
			}
			tail := target.rest_world[wrist].pos
			if len(target.children[h]) > 0 {
				tail = target.rest_world[target.children[h][0]].pos
			}
			middle := (target.rest_world[h].pos + tail) * 0.5
			append(&twist, Twist_Share{h, clamp(arm_dot(middle - elbow, along) / arm_length2(along), 0, 1)})
		}
		append(&wrist_motion, Wrist_Motion{
			source               = source_hand.wrist,
			target               = target_hand.wrist,
			upper_arm            = target_hand.upper_arm,
			forearm              = target_hand.forearm,
			clavicle             = target_hand.clavicle,
			basis                = arm_normalize_q(target_palm * arm_conj(source_palm)),
			scale                = arm_reach_length(target, target_hand) / max(arm_reach_length(source, source_hand), 1e-5),
			bend_axis            = target_dorsal,
			grip_rotation_offset = arm_normalize_q(arm_conj(source.rest_world[source_hand.wrist].rot) * source_palm * arm_conj(target_palm) * target.rest_world[target_hand.wrist].rot),
			source_grip_local    = grip_local(source, source_hand),
			target_grip_local    = grip_local(target, target_hand),
			has_twist_helpers    = twist_helpers,
			twist                = twist[:],
			source_forearm       = source_hand.forearm,
			source_upper_arm     = source_hand.upper_arm,
		})
		source_arm := [4]int{source_hand.clavicle, source_hand.upper_arm, source_hand.forearm, source_hand.wrist}
		target_arm := [4]int{target_hand.clavicle, target_hand.upper_arm, target_hand.forearm, target_hand.wrist}
		previous_source, previous_target := -1, -1
		for i in 0 ..< 4 {
			sb, tb := source_arm[i], target_arm[i]
			if sb < 0 || tb < 0 {
				continue
			}
			sf, tf := source_palm, target_palm
			if i < 3 {
				sn, tn := -1, -1
				for k in i + 1 ..< 4 {
					if sn < 0 && source_arm[k] >= 0 {sn = source_arm[k]}
					if tn < 0 && target_arm[k] >= 0 {tn = target_arm[k]}
				}
				ok_s, ok_t: bool
				sf, ok_s = arm_try_basis(source.rest_world[sn].pos - source.rest_world[sb].pos, source_dorsal)
				tf, ok_t = arm_try_basis(target.rest_world[tn].pos - target.rest_world[tb].pos, target_dorsal)
				if !ok_s || !ok_t {
					append(&errors, Rig_Issue{"arm-frame", strings.concatenate({side_name, " arm frame is degenerate; correct its mapping or rest pose."}), side, -1})
					continue
				}
			}
			append(&pairs, Rotation_Pair{sb, tb, previous_source, previous_target, sf, tf, 0})
			previous_source, previous_target = sb, tb
		}
		for td in target_hand.digits {
			sd: Digit_Chain
			has := false
			for d in source_hand.digits {
				if same_digit(d, td) {
					sd, has = d, true
					break
				}
			}
			if !has {
				append(&notes, strings.concatenate({"No source ", side_name, " ", DIGIT_ROLE_NAMES[td.role], "; target digit remains at its local rest pose."}))
				continue
			}
			sj := digit_joints(sd, context.allocator)
			tj := digit_joints(td, context.allocator)
			sf := digit_frames(source, source_hand, sd, sj, source_dorsal, "Source", &errors)
			tf := digit_frames(target, target_hand, td, tj, target_dorsal, "Target", &errors)
			if sf == nil || tf == nil {
				continue
			}
			if len(sd.segments) == len(td.segments) && (sd.metacarpal >= 0) == (td.metacarpal >= 0) {
				for i in 0 ..< len(sj) {
					append(&pairs, Rotation_Pair{sj[i], tj[i], i > 0 ? sj[i - 1] : source_hand.wrist, i > 0 ? tj[i - 1] : target_hand.wrist, sf[i], tf[i], rest_bend(source, source_hand, sd, sj, i, sf[i]) - rest_bend(target, target_hand, td, tj, i, tf[i])})
				}
				append(&digits, Driven_Digit{target_hand.wrist, td.segments, tf[td.metacarpal >= 0 ? 1 : 0:]})
			} else if len(sd.segments) == 1 {
				append(&pairs, Rotation_Pair{sd.segments[0], tj[0], source_hand.wrist, target_hand.wrist, sf[len(sf) - 1], tf[0], 0})
				append(&notes, strings.concatenate({side_name, " ", DIGIT_ROLE_NAMES[td.role], ": single source segment drives the target digit root; remaining joints keep rest pose."}))
			} else {
				offset := td.metacarpal >= 0 ? 1 : 0
				source_lengths := make([]f32, len(sj))
				source_bends := make([]f32, len(sj), context.temp_allocator)
				for i in 0 ..< len(sj) {
					source_lengths[i] = arm_length(digit_direction(source, source_hand, sd, sj, i))
					source_bends[i] = rest_bend(source, source_hand, sd, sj, i, sf[i])
				}
				target_lengths := make([]f32, len(td.segments))
				for i in 0 ..< len(td.segments) {
					target_lengths[i] = arm_length(digit_direction(target, target_hand, td, tj, i + offset))
				}
				weights := overlap_weights(source_lengths, target_lengths)
				bends := make([]f32, len(td.segments))
				for t in 0 ..< len(td.segments) {
					for s in 0 ..< len(sj) {
						bends[t] += weights[t * len(sj) + s] * source_bends[s]
					}
					bends[t] -= rest_bend(target, target_hand, td, tj, t + offset, tf[t + offset])
				}
				append(&digits, Driven_Digit{target_hand.wrist, td.segments, tf[offset:]})
				append(&distributions, Digit_Distribution{
					source_wrist          = source_hand.wrist,
					target_wrist          = target_hand.wrist,
					source                = sj,
					target                = td.segments,
					source_frames         = sf,
					target_frames         = tf[offset:],
					weights               = weights,
					proximal_source_index = sd.metacarpal >= 0 ? 1 : 0,
					rest_bend             = bends,
				})
				append(&notes, strings.concatenate({side_name, " ", DIGIT_ROLE_NAMES[td.role], ": curl redistributed by normalized chain length; spread goes to proximal; axial twist is omitted."}))
			}
		}
		for sd in source_hand.digits {
			kept := false
			for td in target_hand.digits {
				kept ||= same_digit(sd, td)
			}
			if !kept {
				append(&notes, strings.concatenate({"Target has no ", side_name, " ", DIGIT_ROLE_NAMES[sd.role], "; source digit skipped."}))
			}
		}
	}
	if matched == 0 {
		append(&errors, Rig_Issue{"no-matching-hands", "Source and target have no matching hand side. Correct the mapping before retargeting.", nil, -1})
	}
	if len(errors) > 0 {
		return {}, errors[:]
	}
	protected :: proc(rig: Arm_Skeleton, mapping: Hand_Mapping) -> []bool {
		out := make([]bool, len(rig.bones), context.temp_allocator)
		mark :: proc(rig: Arm_Skeleton, out: []bool, bone: int) {
			if bone < 0 {
				return
			}
			out[bone] = true
			for p := rig.bones[bone].parent; p >= 0; p = rig.bones[p].parent {
				out[p] = true
			}
		}
		for h in mapping.hands {
			for b in ([4]int{h.wrist, h.clavicle, h.upper_arm, h.forearm}) {
				mark(rig, out, b)
			}
			for d in h.digits {
				for b in digit_bones(d) {
					mark(rig, out, b)
				}
			}
			for b in h.helpers {
				mark(rig, out, b)
			}
		}
		return out
	}
	source_protected := protected(source, source_map)
	target_protected := protected(target, target_map)
	preserved := make([dynamic][2]int)
	for bone, i in target.bones {
		if target_protected[i] {
			continue
		}
		k := arm_bone_index(source, bone.name)
		if k < 0 || source_protected[k] {
			continue
		}
		source_parent := source.bones[k].parent < 0 ? "" : source.bones[source.bones[k].parent].name
		target_parent := bone.parent < 0 ? "" : target.bones[bone.parent].name
		if (source.bones[k].parent < 0) != (bone.parent < 0) || source_parent != target_parent ||
		   arm_distance(source.rest_world[k].pos, target.rest_world[i].pos) > 0.01 ||
		   arm_angle_between_q(source.rest_world[k].rot, target.rest_world[i].rot) > 0.001 {
			continue
		}
		append(&preserved, [2]int{k, i})
	}
	if len(preserved) > 0 {
		buffer: [32]byte
		append(&notes, strings.concatenate({"Preserved ", int_text_buffer(buffer[:], len(preserved)), " compatible non-hand tracks; target deformation helpers remain target-owned."}))
	}
	return {
			source = source,
			target = target,
			notes = notes[:],
			pairs = pairs[:],
			distributions = distributions[:],
			digits = digits[:],
			preserved = preserved[:],
			wrist_motion = wrist_motion[:],
			fps_shoulders = free_shoulder_positions(target, target_map),
		},
		nil
}

@(private)
int_text_buffer :: proc(buffer: []byte, v: int) -> string {
	n := v
	i := len(buffer)
	if n == 0 {
		i -= 1
		buffer[i] = '0'
	}
	for n > 0 {
		i -= 1
		buffer[i] = byte('0' + n % 10)
		n /= 10
	}
	return strings.clone(string(buffer[i:]))
}

// ---- view space -----------------------------------------------------------------------

// Moves an open shoulder back along the view axis until the elbow's inner
// angle is at least 65 degrees, keeping its width and height.
clear_elbow_fold :: proc(shoulder, elbow, wrist, grip: [3]f32) -> [3]f32 {
	upper := arm_distance(shoulder, elbow)
	lower := arm_distance(elbow, wrist)
	minimum := upper * upper + lower * lower - 2 * upper * lower * math.cos(f32(65) * math.PI / 180)
	delta := grip - shoulder
	back := math.sqrt(max(0, minimum - delta.y * delta.y - delta.z * delta.z))
	return {min(shoulder.x, grip.x - back), shoulder.y, shoulder.z}
}

// Detached FPS upper arms (both roots) laid out along X instead of Y: where
// they sit once turned a quarter about Z around their middle.
free_shoulder_positions :: proc(rig: Arm_Skeleton, mapping: Hand_Mapping, allocator := context.allocator) -> []Shoulder_Position {
	left, has_left := hand_of(mapping, .Left)
	right, has_right := hand_of(mapping, .Right)
	if !has_left || !has_right || left.upper_arm < 0 || right.upper_arm < 0 {
		return nil
	}
	l, r := left.upper_arm, right.upper_arm
	if rig.bones[l].parent >= 0 || rig.bones[r].parent >= 0 {
		return nil
	}
	a := rig.rest_world[l].pos
	b := rig.rest_world[r].pos
	lateral := a - b
	if arm_length2(lateral) < 1e-8 || abs(lateral.x) / arm_length(lateral) < 0.9 {
		return nil
	}
	yaw := math.PI * 0.5 - math.atan2(lateral.y, lateral.x)
	rotation := arm_axis_angle({0, 0, 1}, yaw)
	center := (a + b) * 0.5
	out := make([]Shoulder_Position, 2, allocator)
	out[0] = {l, center + arm_rotate(rotation, a - center)}
	out[1] = {r, center + arm_rotate(rotation, b - center)}
	return out
}

// A file's axes: up and front as an axis (0 X, 1 Y, 2 Z) and a sign.
View_Axes :: struct {
	up, up_sign:       int,
	front, front_sign: int,
}

@(private)
axis_vector :: proc(axis, sign: int) -> [3]f32 {
	v: [3]f32
	v[clamp(axis, 0, 2)] = sign < 0 ? -1 : 1
	return v
}

// The rotation taking a rig's file axes to X forward, Y left, Z up: up from
// the file, left from the mapped arms (the file's front for one arm).
view_rotation :: proc(rig: Arm_Skeleton, axes: View_Axes, mapping: Hand_Mapping) -> quaternion128 {
	up := axis_vector(axes.up, axes.up_sign)
	root :: proc(rig: Arm_Skeleton, mapping: Hand_Mapping, side: Hand_Side) -> (pos: [3]f32, ok: bool) {
		hand := hand_of(mapping, side) or_return
		bone := hand.clavicle >= 0 ? hand.clavicle : hand.upper_arm >= 0 ? hand.upper_arm : hand.forearm >= 0 ? hand.forearm : hand.wrist
		return rig.rest_world[bone].pos, true
	}
	left: [3]f32
	if l, ok := root(rig, mapping, .Left); ok {
		if r, ok_r := root(rig, mapping, .Right); ok_r {
			left = l - r
		}
	}
	left -= up * arm_dot(left, up)
	if arm_length2(left) < 1e-6 {
		left = arm_cross(up, axis_vector(axes.front, axes.front_sign))
	}
	frame, ok := arm_try_basis(arm_cross(left, up), up)
	if !ok {
		return 1
	}
	return arm_normalize_q(arm_conj(frame))
}

// Turns the roots of a skeleton (and of every frame of its clips) into view
// space; whether it turned. Bone order and the locals below the roots stay.
to_view_axes :: proc(rig: ^Arm_Skeleton, clips: [][]Arm_XForm, axes: View_Axes, mapping: Hand_Mapping) -> (rotation: quaternion128, turned: bool) {
	rotation = view_rotation(rig^, axes, mapping)
	if arm_angle_between_q(rotation, 1) < 1e-5 && axes.up == 2 {
		return rotation, false
	}
	turn :: proc(rotation: quaternion128, x: Arm_XForm) -> Arm_XForm {
		return {arm_rotate(rotation, x.pos), arm_normalize_q(rotation * x.rot)}
	}
	bones := make([]Arm_Bone, len(rig.bones))
	for b, i in rig.bones {
		bones[i] = b
		if b.parent < 0 {
			bones[i].rest = turn(rotation, b.rest)
		}
	}
	rig^ = arm_skeleton_from(bones)
	n := len(bones)
	for frames in clips {
		for f := 0; f + n <= len(frames); f += n {
			for b, i in bones {
				if b.parent < 0 {
					frames[f + i] = turn(rotation, frames[f + i])
				}
			}
		}
	}
	return rotation, true
}

@(private)
arm_find_fold :: proc(rig: Arm_Skeleton, name: string) -> int {
	for b, i in rig.bones {
		if strings.equal_fold(b.name, name) {
			return i
		}
	}
	return -1
}

// The eye in a rig's view space (the library's HandViewSpace.EyePosition): a
// camera bone, the eyeballs, above the head, above the shoulders, or behind
// and above the wrists.
eye_position :: proc(rig: Arm_Skeleton, mapping: Hand_Mapping) -> [3]f32 {
	if eye, named := named_eye(rig); named {
		return eye
	}
	center, reach, count := shoulders_of(rig, mapping)
	if count > 0 {
		return center + {0, 0, 1} * (reach * 0.3) - {1, 0, 0} * (reach * 0.05)
	}
	wrists: [3]f32
	for h in mapping.hands {
		wrists += rig.rest_world[h.wrist].pos
	}
	if len(mapping.hands) > 0 {
		wrists /= f32(len(mapping.hands))
	}
	return wrists - {1, 0, 0} * 30.48 + {0, 0, 1} * 10.16
}

// The eye a rig's bones name: a camera, the eyeballs, above the head.
@(private)
named_eye :: proc(rig: Arm_Skeleton) -> (eye: [3]f32, ok: bool) {
	for name in ([?]string{"camera", "view_camera", "camera_root"}) {
		if c := arm_find_fold(rig, name); c >= 0 {
			return rig.rest_world[c].pos, true
		}
	}
	for prefix in ([?]string{"ORG-", "DEF-"}) {
		l := arm_find_fold(rig, strings.concatenate({prefix, "eye.L"}, context.temp_allocator))
		r := arm_find_fold(rig, strings.concatenate({prefix, "eye.R"}, context.temp_allocator))
		if l >= 0 && r >= 0 {
			return (rig.rest_world[l].pos + rig.rest_world[r].pos) * 0.5, true
		}
	}
	if eyes := arm_find_fold(rig, "eyes"); eyes >= 0 && arm_find_fold(rig, "MCH-eyes_parent") < 0 {
		return rig.rest_world[eyes].pos, true
	}
	if head := arm_find_fold(rig, "head"); head >= 0 {
		return rig.rest_world[head].pos + {0, 0, 7.62}, true
	}
	return
}

// The middle of the mapped shoulders and the average shoulder-to-wrist reach.
@(private)
shoulders_of :: proc(rig: Arm_Skeleton, mapping: Hand_Mapping) -> (center: [3]f32, reach: f32, count: int) {
	length: f64 = 0
	for h in mapping.hands {
		if h.upper_arm >= 0 {
			center += rig.rest_world[h.upper_arm].pos
			length += f64(arm_distance(rig.rest_world[h.upper_arm].pos, rig.rest_world[h.wrist].pos))
			count += 1
		}
	}
	if count > 0 {
		center /= f32(count)
		reach = f32(length / f64(count))
	}
	return
}

// A source's eye: eye_position's, except where a file's arms hang under a
// camera at its origin (FPS packs made for Unity, Godot and Unreal: no camera
// bone, the shoulders below the origin within an arm's reach of it, as
// bitkiln's PSX pistol has them 27 cm down), where the origin is the eye. A
// body's origin sits below its shoulders; a model keeps the library's eye.
source_eye :: proc(source: Bake_Source) -> [3]f32 {
	if !source.is_model {
		if _, named := named_eye(source.rig); !named {
			if center, reach, count := shoulders_of(source.rig, source.mapping); count > 0 && center.z < 0 && arm_length(center) < reach {
				return {}
			}
		}
	}
	return eye_position(source.rig, source.mapping)
}

// ---- fitting a custom FPS target -------------------------------------------------------

// The scale (a unit conversion) and half turn that bring imported FPS arms to
// s&box's proportions and facing, measured on the compiled skeleton.
Target_Fit :: struct {
	scale:       f32,
	turn_around: bool,
}

fit_target :: proc(rig: Arm_Skeleton, mapping: Hand_Mapping) -> Target_Fit {
	valid :: proc(rig: Arm_Skeleton, i: int) -> bool {return i >= 0 && i < len(rig.bones)}
	arms := make([dynamic]Hand_Rig, context.temp_allocator)
	for h in mapping.hands {
		same := 0
		for other in mapping.hands {
			if other.side == h.side {
				same += 1
			}
		}
		if same == 1 && h.upper_arm >= 0 && h.forearm >= 0 && valid(rig, h.upper_arm) && valid(rig, h.forearm) && valid(rig, h.wrist) &&
		   h.upper_arm != h.forearm && h.forearm != h.wrist && arm_descends(rig, h.forearm, h.upper_arm) {
			append(&arms, h)
		}
	}
	fit := Target_Fit{scale = 1}
	if len(arms) > 0 {
		lengths := make([]f32, len(arms), context.temp_allocator)
		total: f64 = 0
		longest, shortest: f32 = 0, max(f32)
		for h, i in arms {
			lengths[i] = arm_distance(rig.rest_world[h.upper_arm].pos, rig.rest_world[h.forearm].pos) + arm_distance(rig.rest_world[h.forearm].pos, rig.rest_world[h.wrist].pos)
			total += f64(lengths[i])
			longest = max(longest, lengths[i])
			shortest = min(shortest, lengths[i])
		}
		length := f32(total / f64(len(arms)))
		if arm_finite(length) && length > 1e-6 && longest / shortest < 1.5 && (length < 25 || length > 85) {
			best: f32 = 0
			best_error: f32 = max(f32)
			for power in -4 ..= 4 {
				for unit in ([3]f32{1, 2.54, 1 / 2.54}) {
					f := unit * math.pow(f32(10), f32(power))
					e := abs(math.ln(length * f / 55))
					if e < best_error {
						best, best_error = f, e
					}
				}
			}
			if length * best >= 35 && length * best <= 85 {
				fit.scale = best
			}
		}
	}
	left, right: Hand_Rig
	has_left, has_right: bool
	for h in arms {
		if h.side == .Left && !has_left {left, has_left = h, true}
		if h.side == .Right && !has_right {right, has_right = h, true}
	}
	if has_left && has_right {
		lateral := rig.rest_world[left.upper_arm].pos - rig.rest_world[right.upper_arm].pos
		fit.turn_around = arm_length2(lateral) > 1e-8 && lateral.y / arm_length(lateral) < -0.9
	}
	return fit
}

// Turns that bring each mapped upper arm and forearm to point along its +X,
// as s&box's FPS arms do (one per bone, identity elsewhere; any is false when
// they all do). A weapon graph's two-bone IK sets each joint's X at the next
// joint: arms made in Blender, pointing along +Y, came out twisted through
// their sleeves.
arm_x_turns :: proc(rig: Arm_Skeleton, mapping: Hand_Mapping, allocator := context.allocator) -> (turns: []quaternion128, any: bool) {
	turns = make([]quaternion128, len(rig.bones), allocator)
	for &t in turns {
		t = 1
	}
	for h in mapping.hands {
		for pair in ([2][2]int{{h.upper_arm, h.forearm}, {h.forearm, h.wrist}}) {
			bone, child := pair[0], pair[1]
			if bone < 0 || child < 0 || rig.bones[child].parent != bone || arm_length2(rig.bones[child].rest.pos) < 1e-8 {
				continue
			}
			if along := arm_normalize(rig.bones[child].rest.pos); along.x < 0.999 {
				turns[bone] = arm_from_to({1, 0, 0}, along)
				any = true
			}
		}
	}
	return
}

// A pose (locals laid out like the rig's bones) in the bone frames turns
// gives: each bone's frame turned by its own, its local carried into its
// parent's turned frame. Every bone stays where it was in the world.
arm_turn_locals :: proc(rig: Arm_Skeleton, turns: []quaternion128, locals: []Arm_XForm) {
	for b, i in rig.bones {
		into: quaternion128 = b.parent >= 0 ? arm_conj(turns[b.parent]) : 1
		locals[i] = {arm_rotate(into, locals[i].pos), arm_normalize_q(into * locals[i].rot * turns[i])}
	}
}

// The rig with its bones' frames turned (arm_turn_locals on its rest).
arm_turned_rig :: proc(rig: Arm_Skeleton, turns: []quaternion128, allocator := context.allocator) -> Arm_Skeleton {
	locals := arm_rest_locals(rig, context.temp_allocator)
	arm_turn_locals(rig, turns, locals)
	// The skeleton keeps them.
	bones := make([]Arm_Bone, len(rig.bones), allocator)
	for b, i in rig.bones {
		bones[i] = {b.name, b.parent, locals[i]}
	}
	return arm_skeleton_from(bones, allocator)
}
