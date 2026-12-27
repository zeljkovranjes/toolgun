package weapon

import "core:fmt"
import "core:math"
import "core:slice"
import "core:strings"
import "core:unicode"

Side :: enum u8 {
	Right,
	Left,
}

Finger_Kind :: enum u8 {
	Thumb,
	Index,
	Middle,
	Ring,
	Pinky,
}

// One finger: its joints from the knuckle outward (up to three), with flex axes.
Finger_Rig :: struct {
	kind:        Finger_Kind,
	joints:      []int,
	lengths:     []f32,
	// Each joint's flexion axis in its own rest-local frame.
	flex_axes:   []Vec3,
	spread_axis: Vec3,
	max_flex:    []f32,
	radius:      f32,
	// The direction a joint points along, rest frame.
	along:       []Vec3,
}

// A character's hand and arm, read from bone names and the rest pose.
Hand_Rig :: struct {
	side:             Side,
	skeleton:         ^Skeleton,
	hand:             int,
	lower_arm:        int,
	upper_arm:        int,
	clavicle:         int,
	helpers:          []int,
	fingers:          []Finger_Rig,
	metacarpals:      []int,
	// Hand-local (relative to the hand bone's rest).
	palm_center:      Vec3,
	palm_normal:      Vec3,
	finger_direction: Vec3,
	knuckle_line:     Vec3,
	knuckle_center:   Vec3,
	hand_length:      f32,
	palm_width:       f32,
	pinky_follows_ring: bool,
}

palm_thickness :: proc "contextless" (r: ^Hand_Rig) -> f32 {
	return r.hand_length * 0.14
}

palm_frame :: proc "contextless" (r: ^Hand_Rig) -> Quat {
	return from_axes(r.finger_direction, cross(r.palm_normal, r.finger_direction))
}

hand_finger :: proc(r: ^Hand_Rig, kind: Finger_Kind) -> ^Finger_Rig {
	for &f in r.fingers {
		if f.kind == kind {
			return &f
		}
	}
	return nil
}

// Every bone the rig may rotate: clavicle, arm, hand, helpers and fingers.
hand_bones :: proc(r: ^Hand_Rig, allocator := context.temp_allocator) -> []int {
	out := make([dynamic]int, allocator)
	if r.clavicle >= 0 {
		append(&out, r.clavicle)
	}
	append(&out, r.upper_arm, r.lower_arm, r.hand)
	append(&out, ..r.helpers)
	for f in r.fingers {
		append(&out, ..f.joints)
	}
	return out[:]
}

// A hand pose: wrist plus per-joint flexion and base spread angles.
Hand_Pose :: struct {
	wrist:           XForm,
	has:             bit_set[Finger_Kind],
	flex:            [Finger_Kind][3]f32,
	flex_count:      [Finger_Kind]int,
	spread:          [Finger_Kind]f32,
	thumb_opposition: f32,
}

hand_pose_open :: proc(rig: ^Hand_Rig, wrist: XForm) -> Hand_Pose {
	p := Hand_Pose{wrist = wrist}
	for f in rig.fingers {
		p.has += {f.kind}
		p.flex_count[f.kind] = len(f.joints)
	}
	return p
}

flex_of :: proc(p: ^Hand_Pose, kind: Finger_Kind) -> []f32 {
	if kind not_in p.has {
		return nil
	}
	return p.flex[kind][:p.flex_count[kind]]
}

// A finger joint's local rotation for the pose.
pose_local_rotation :: proc(p: ^Hand_Pose, rig: ^Hand_Rig, finger: ^Finger_Rig, j: int) -> Quat {
	rest := rig.skeleton.bones[finger.joints[j]].rest.rot
	kind := rig.pinky_follows_ring && finger.kind == .Pinky && .Ring in p.has ? Finger_Kind.Ring : finger.kind
	fl: f32
	if kind in p.has && j < p.flex_count[kind] {
		fl = p.flex[kind][j]
	}
	q := axis_angle_raw(finger.flex_axes[j], fl)
	if j == 0 {
		spread := kind in p.has ? p.spread[kind] : 0
		if abs(spread) > 1e-5 {
			q = q_mul(axis_angle_raw(finger.spread_axis, spread), q)
		}
		if finger.kind == .Thumb && abs(p.thumb_opposition) > 1e-5 {
			s: f32 = rig.side == .Right ? 1 : -1
			q = q_mul(q_mul(axis_angle_raw(finger.along[0], p.thumb_opposition * 0.6), axis_angle_raw(finger.spread_axis, -p.thumb_opposition * s * 0.5)), q)
		}
	}
	return q_normalize(q_mul(rest, q))
}

hand_pose_lerp :: proc(a, b: Hand_Pose, t: f32) -> Hand_Pose {
	r := Hand_Pose {
		wrist           = {lerp3(a.wrist.pos, b.wrist.pos, t), slerp(a.wrist.rot, b.wrist.rot, t)},
		has             = a.has,
		flex_count      = a.flex_count,
		thumb_opposition = a.thumb_opposition + (b.thumb_opposition - a.thumb_opposition) * t,
	}
	for k in a.has {
		for i in 0 ..< a.flex_count[k] {
			v := a.flex[k][i]
			fb := k in b.has && i < b.flex_count[k] ? b.flex[k][i] : v
			r.flex[k][i] = v + (fb - v) * t
		}
		sa := a.spread[k]
		sb := k in b.has ? b.spread[k] : sa
		r.spread[k] = sa + (sb - sa) * t
	}
	return r
}

// ---- building a hand rig ----

@(private = "file")
find_bone_any :: proc(s: ^Skeleton, names: ..string) -> int {
	for n in names {
		if i := index_of(s^, n); i >= 0 {
			return i
		}
	}
	for n in names {
		for b, i in s.bones {
			if strings.equal_fold(b.name, n) {
				return i
			}
		}
	}
	return -1
}

@(private = "file")
is_helper_name :: proc(name: string) -> bool {
	n := strings.to_lower(name, context.temp_allocator)
	for w in ([]string{"twist", "helper", "roll", "ikrule", "_ik", "ik_", "hold", "attach", "target"}) {
		if strings.contains(n, w) {
			return true
		}
	}
	return false
}

descends :: proc(s: ^Skeleton, bone, ancestor: int) -> bool {
	for b := s.bones[bone].parent; b >= 0; b = s.bones[b].parent {
		if b == ancestor {
			return true
		}
	}
	return false
}

@(private = "file")
safe_normal :: proc "contextless" (v, fallback: Vec3) -> Vec3 {
	return length_sq(v) > 1e-10 ? normalize(v) : fallback
}

// Lower-case word tokens of a bone name (HandRig.Tokens): camel case and
// letter/digit boundaries split.
hand_tokens :: proc(name: string, allocator := context.temp_allocator) -> []string {
	tokens := make([dynamic]string, allocator)
	b := strings.builder_make(context.temp_allocator)
	last: rune
	for c in name {
		if !(unicode.is_letter(c) || unicode.is_digit(c)) {
			if strings.builder_len(b) > 0 {
				append(&tokens, strings.to_lower(strings.to_string(b), allocator))
			}
			strings.builder_reset(&b)
			continue
		}
		if strings.builder_len(b) > 0 && ((unicode.is_upper(c) && unicode.is_lower(last)) || unicode.is_digit(c) != unicode.is_digit(last)) {
			append(&tokens, strings.to_lower(strings.to_string(b), allocator))
			strings.builder_reset(&b)
		}
		strings.write_rune(&b, c)
		last = c
	}
	if strings.builder_len(b) > 0 {
		append(&tokens, strings.to_lower(strings.to_string(b), allocator))
	}
	return tokens[:]
}

@(private = "file")
CONTROL_TOKENS := []string{"ik", "ctrl", "cntrl", "control", "mch", "org", "drv", "master", "tweak", "vis", "pole", "target", "end", "helper", "twist", "hold", "attach", "widget", "parent", "socket", "nub"}

@(private = "file")
is_side_token :: proc(tokens: []string, side: Side) -> bool {
	for t in tokens {
		if side == .Right && (t == "r" || t == "right" || t == "rt" || t == "righthand") {return true}
		if side == .Left && (t == "l" || t == "left" || t == "lt" || t == "lefthand") {return true}
	}
	return false
}

// The s&box editor lists characters by the same words (HoldBones.cs).
@(private = "file")
find_hand_by_tokens :: proc(s: ^Skeleton, side: Side) -> int {
	best, best_score := -1, 0
	for _, b in s.bones {
		tokens := hand_tokens(s.bones[b].name)
		named := false
		control := false
		for t in tokens {
			if t == "hand" || t == "wrist" || t == "lefthand" || t == "righthand" {
				named = true
			}
			for c in CONTROL_TOKENS {
				if strings.equal_fold(t, c) {
					control = true
				}
			}
		}
		if !named || !is_side_token(tokens, side) || control {
			continue
		}
		descendants := 0
		for c in 0 ..< len(s.bones) {
			if descends(s, c, b) {
				descendants += 1
			}
		}
		if descendants < 6 {
			continue
		}
		score := descendants + (slice.contains(tokens, "def") ? 1000 : 0)
		if score > best_score {
			best_score = score
			best = b
		}
	}
	return best
}

@(private = "file")
fingers_by_shape :: proc(s: ^Skeleton, hand: int) -> (result: [Finger_Kind][dynamic]int, ok: bool) {
	usable :: proc(s: ^Skeleton, b: int) -> bool {
		for t in hand_tokens(s.bones[b].name) {
			switch t {
			case "end", "nub", "tip", "mch", "org", "ik", "ctrl", "cntrl", "drv", "master", "tweak", "vis", "helper", "twist":
				return false
			}
		}
		return true
	}
	children :: proc(s: ^Skeleton, b: int) -> [dynamic]int {
		out := make([dynamic]int, context.temp_allocator)
		for c in 0 ..< len(s.bones) {
			if s.bones[c].parent == b && usable(s, c) {
				append(&out, c)
			}
		}
		return out
	}
	roots := make([dynamic]int, context.temp_allocator)
	collect :: proc(s: ^Skeleton, b, depth: int, roots: ^[dynamic]int) {
		for c in children(s, b) {
			kids := children(s, c)
			if len(kids) >= 2 && depth == 0 {
				collect(s, c, depth + 1, roots)
			} else if len(kids) >= 1 {
				append(roots, c)
			}
		}
	}
	collect(s, hand, 0, &roots)
	if len(roots) < 3 {
		return
	}
	raw := make([dynamic][dynamic]int, context.temp_allocator)
	for r in roots {
		chain := make([dynamic]int, context.temp_allocator)
		append(&chain, r)
		for len(chain) < 5 {
			kids := children(s, chain[len(chain) - 1])
			if len(kids) == 0 {
				break
			}
			append(&chain, kids[0])
		}
		if len(chain) >= 2 {
			append(&raw, chain)
		}
	}
	if len(raw) < 3 {
		return
	}
	chains := make([dynamic][]int, context.temp_allocator)
	for c in raw {
		from := len(c) >= 4 ? 1 : 0
		append(&chains, c[from:min(len(c), from + 3)])
	}
	rest := s.rest_world
	dir_of :: proc(rest: []XForm, c: []int) -> Vec3 {
		return safe_normal(rest[c[len(c) - 1]].pos - rest[c[0]].pos, UNIT_X)
	}
	shortest := max(int)
	for c in raw {shortest = min(shortest, len(c))}
	n_short, n_long := 0, 0
	short_index := -1
	for c, i in raw {
		if len(c) == shortest {
			n_short += 1
			short_index = i
		} else if len(c) > shortest {
			n_long += 1
		}
	}
	thumb_i: int
	if n_short == 1 && n_long >= 3 {
		thumb_i = short_index
	} else {
		best := F32_MAX
		for c, i in chains {
			sum: f32
			for o, k in chains {
				if k != i {
					sum += 1 - dot(dir_of(rest, c), dir_of(rest, o))
				}
			}
			v := distance(rest[c[0]].pos, rest[hand].pos) - 0.3 * sum
			if v < best {
				best = v
				thumb_i = i
			}
		}
	}
	thumb := chains[thumb_i]
	others := make([dynamic][]int, context.temp_allocator)
	for c, i in chains {
		if i != thumb_i {
			append(&others, c)
		}
	}
	near, far := others[0], others[0]
	near_d, far_d := F32_MAX, -F32_MAX
	for c in others {
		d := distance(rest[c[0]].pos, rest[thumb[0]].pos)
		if d < near_d {near_d = d; near = c}
		if d > far_d {far_d = d; far = c}
	}
	line := rest[far[0]].pos - rest[near[0]].pos
	Keyed :: struct {
		c: []int,
		k: f32,
	}
	keyed := make([]Keyed, len(others), context.temp_allocator)
	for c, i in others {
		keyed[i] = {c, dot(rest[c[0]].pos - rest[near[0]].pos, line)}
	}
	slice.stable_sort_by(keyed, proc(a, b: Keyed) -> bool {return a.k < b.k})
	result[.Thumb] = make([dynamic]int, context.temp_allocator)
	append(&result[.Thumb], ..thumb)
	kinds := [4]Finger_Kind{.Index, .Middle, .Ring, .Pinky}
	for i in 0 ..< min(len(keyed), 4) {
		result[kinds[i]] = make([dynamic]int, context.temp_allocator)
		append(&result[kinds[i]], ..keyed[i].c)
	}
	return result, true
}

// A hand by the s&box names (hand_R, arm_lower_R, finger_index_0_R...) with
// fallbacks for Mixamo, UE, Rigify and Biped rigs; false without one.
hand_rig_build :: proc(s: ^Skeleton, side: Side, allocator := context.allocator) -> (rig: Hand_Rig, ok: bool) {
	context.allocator = allocator
	sx := side == .Right ? "R" : "L"
	lower := side == .Right ? "r" : "l"
	full := side == .Right ? "Right" : "Left"
	t :: fmt.tprintf
	hand := find_bone_any(s, t("hand_%s", sx), t("Hand_%s", sx), t("hand.%s", sx), t("hand_%s", lower), t("%sHand", full), t("mixamorig:%sHand", full), t("hand_%s", lower), t("DEF-hand.%s", sx), t("Bip01 %s Hand", sx))
	if hand < 0 {
		hand = find_hand_by_tokens(s, side)
	}
	if hand < 0 {
		return
	}
	lower_arm := s.bones[hand].parent
	for lower_arm >= 0 && is_helper_name(s.bones[lower_arm].name) {
		lower_arm = s.bones[lower_arm].parent
	}
	if lower_arm < 0 {
		return
	}
	upper_arm := s.bones[lower_arm].parent
	for upper_arm >= 0 && is_helper_name(s.bones[upper_arm].name) {
		upper_arm = s.bones[upper_arm].parent
	}
	if upper_arm < 0 || s.bones[upper_arm].parent < 0 {
		named := find_bone_any(s, t("%sArm", full), t("mixamorig:%sArm", full), t("upperarm_%s", lower), t("UpperArm_%s", sx), t("arm_upper_%s", sx), t("upper_arm.%s", sx), t("DEF-upper_arm.%s", sx), t("Bip01 %s UpperArm", sx))
		if named < 0 {
			for b, i in s.bones {
				colon := strings.last_index_byte(b.name, ':')
				if colon >= 0 && strings.equal_fold(b.name[colon + 1:], t("%sArm", full)) {
					named = i
					break
				}
			}
		}
		if named >= 0 {
			upper_arm = named
		}
	}
	if upper_arm < 0 {
		return
	}
	clavicle := s.bones[upper_arm].parent
	helpers := make([dynamic]int)
	for b, i in s.bones {
		if (b.parent == upper_arm || b.parent == lower_arm) && is_helper_name(b.name) {
			append(&helpers, i)
		}
	}
	rest := s.rest_world
	hand_rest := rest[hand]
	cap :: proc(s: string) -> string {
		return strings.concatenate({strings.to_upper(s[:1], context.temp_allocator), s[1:]}, context.temp_allocator)
	}
	chain_of :: proc(s: ^Skeleton, finger, sx, lower, full: string) -> [dynamic]int {
		chain := make([dynamic]int, context.temp_allocator)
		for k in 0 ..< 4 {
			b := find_bone_any(s, t("finger_%s_%d_%s", finger, k, sx), t("%s_%d_%s", finger, k, sx), t("%sHand%s%d", full, cap(finger), k + 1), t("mixamorig:%sHand%s%d", full, cap(finger), k + 1), t("%s_%02d_%s", finger, k + 1, lower), t("DEF-f_%s.%02d.%s", finger, k + 1, sx), t("DEF-%s.%02d.%s", finger, k + 1, sx), t("%s.%02d.%s", finger, k + 1, sx), t("f_%s.%02d.%s", finger, k + 1, sx))
			if b < 0 {
				break
			}
			append(&chain, b)
		}
		return chain
	}
	joints: [Finger_Kind][dynamic]int
	has: bit_set[Finger_Kind]
	metas := make([dynamic]int)
	for kind in Finger_Kind {
		name := strings.to_lower(fmt.tprint(kind), context.temp_allocator)
		chain := chain_of(s, name, sx, lower, full)
		if len(chain) == 0 && kind == .Pinky {
			chain = chain_of(s, "little", sx, lower, full)
		}
		kept := make([dynamic]int, context.temp_allocator)
		for b in chain {
			if descends(s, b, hand) && len(kept) < 3 {
				append(&kept, b)
			}
		}
		if len(kept) > 0 {
			joints[kind] = kept
			has += {kind}
		}
		if meta := find_bone_any(s, t("finger_%s_meta_%s", name, sx)); meta >= 0 {
			append(&metas, meta)
		}
	}
	if .Index not_in has || .Middle not_in has {
		if shaped, shaped_ok := fingers_by_shape(s, hand); shaped_ok {
			joints = shaped
			has = {}
			for k in Finger_Kind {
				if len(joints[k]) > 0 {
					has += {k}
				}
			}
		}
	}
	if .Index not_in has || .Middle not_in has {
		return
	}
	inv_hand := inverse(hand_rest)
	local :: proc(inv_hand: XForm, rest: []XForm, bone: int) -> Vec3 {
		return transform_point(inv_hand, rest[bone].pos)
	}
	index_base := local(inv_hand, rest, joints[.Index][0])
	outer := .Pinky in has ? joints[.Pinky] : (.Ring in has ? joints[.Ring] : joints[.Middle])
	outer_base := local(inv_hand, rest, outer[0])
	knuckle_sum: Vec3
	knuckles := 0
	for k in ([]Finger_Kind{.Index, .Middle, .Ring, .Pinky}) {
		if k in has {
			knuckle_sum += local(inv_hand, rest, joints[k][0])
			knuckles += 1
		}
	}
	knuckle_center := knuckle_sum / f32(knuckles)
	wrist := Vec3{}
	finger_dir := safe_normal(knuckle_center - wrist, UNIT_X)
	kl := outer_base - index_base
	knuckle_line := safe_normal(kl - finger_dir * dot(kl, finger_dir), perpendicular(finger_dir))
	normal := normalize(cross(finger_dir, knuckle_line))
	vote: f32
	if .Thumb in has {
		th := joints[.Thumb]
		vote += dot(local(inv_hand, rest, th[len(th) - 1]) - wrist, normal) * 2
	}
	for k in ([]Finger_Kind{.Index, .Middle, .Ring}) {
		if k in has && len(joints[k]) >= 2 {
			c := joints[k]
			vote += dot(local(inv_hand, rest, c[len(c) - 1]) - local(inv_hand, rest, c[0]), normal) - dot(local(inv_hand, rest, c[1]) - local(inv_hand, rest, c[0]), normal) * 0.5
		}
	}
	if abs(vote) < 1e-3 {
		vote = side == .Right ? -1 : 1
	}
	if vote < 0 {
		normal = -normal
	}
	mc := joints[.Middle]
	middle_tip := local(inv_hand, rest, mc[len(mc) - 1])
	last_seg: f32 = len(mc) >= 2 ? distance(local(inv_hand, rest, mc[len(mc) - 1]), local(inv_hand, rest, mc[len(mc) - 2])) : 1
	hand_length := distance(wrist, middle_tip) + last_seg * 0.8
	palm_width := max(1e-3, distance(index_base, outer_base)) * 1.25
	palm_center := lerp3(wrist, knuckle_center, 0.55)
	fingers := make([dynamic]Finger_Rig)
	for kind in Finger_Kind {
		if kind not_in has {
			continue
		}
		chain := joints[kind]
		n := len(chain)
		lengths := make([]f32, n)
		axes := make([]Vec3, n)
		along := make([]Vec3, n)
		for j in 0 ..< n {
			head := local(inv_hand, rest, chain[j])
			tail: Vec3
			if j + 1 < n {
				tail = local(inv_hand, rest, chain[j + 1])
			} else {
				prev := j > 0 ? chain[j - 1] : hand
				tail = head + (head - local(inv_hand, rest, prev)) * 0.8
			}
			dir := safe_normal(tail - head, finger_dir)
			lengths[j] = max(0.05, distance(head, tail))
			axis_hand := safe_normal(cross(dir, normal), knuckle_line)
			if kind == .Thumb {
				axis_hand = safe_normal(cross(dir, safe_normal(knuckle_center + knuckle_line * palm_width * 0.5 - head, normal)), axis_hand)
			}
			probe := kind == .Thumb ? safe_normal(knuckle_center + knuckle_line * palm_width * 0.5 - head, normal) : normal
			rotated := rotate(axis_angle_raw(axis_hand, 0.3), dir)
			if dot(rotated - dir, probe) < 0 {
				axis_hand = -axis_hand
			}
			joint_in_hand := compose(inv_hand, rest[chain[j]])
			axes[j] = normalize(rotate(conj(joint_in_hand.rot), axis_hand))
			along[j] = normalize(rotate(conj(joint_in_hand.rot), dir))
		}
		base_rest := compose(inv_hand, rest[chain[0]])
		spread_local := normalize(rotate(conj(base_rest.rot), normal))
		thumb_flex := [3]f32{0.9, 1.0, 1.3}
		finger_flex := [3]f32{1.55, 1.9, 1.4}
		mf := make([]f32, n)
		copy(mf, kind == .Thumb ? thumb_flex[:n] : finger_flex[:n])
		js := make([]int, n)
		copy(js, chain[:])
		append(&fingers, Finger_Rig{kind, js, lengths, axes, spread_local, mf, hand_length * (kind == .Thumb ? 0.058 : 0.05), along})
	}
	return {
		side = side,
		skeleton = s,
		hand = hand,
		lower_arm = lower_arm,
		upper_arm = upper_arm,
		clavicle = clavicle,
		helpers = helpers[:],
		fingers = fingers[:],
		metacarpals = metas[:],
		palm_center = palm_center,
		palm_normal = normal,
		finger_direction = finger_dir,
		knuckle_line = knuckle_line,
		knuckle_center = knuckle_center,
		hand_length = hand_length,
		palm_width = palm_width,
	}, true
}

// ---- hand shape: posed samples for contact tests ----

Hand_Segment :: struct {
	finger: Finger_Kind,
	joint:  int,
	a, b:   Vec3,
	radius: f32,
}

Hand_Shape :: struct {
	segments:    [dynamic]Hand_Segment,
	palm_points: [dynamic]Vec3,
	palm_normal: Vec3,
	joint_world: map[int]XForm,
}

segment_radius :: proc "contextless" (f: ^Finger_Rig, joint: int) -> f32 {
	return f.radius * (1 - 0.12 * f32(joint)) * (f.kind == .Thumb && joint == 0 ? 0.55 : 1)
}

hand_shape_of :: proc(rig: ^Hand_Rig, pose: ^Hand_Pose, allocator := context.temp_allocator) -> Hand_Shape {
	context.allocator = allocator
	shape := Hand_Shape {
		segments    = make([dynamic]Hand_Segment, 0, 16),
		palm_points = make([dynamic]Vec3, 0, 16),
		joint_world = make(map[int]XForm, 32),
	}
	s := rig.skeleton
	hand_world := pose.wrist
	shape.joint_world[rig.hand] = hand_world
	for &finger in rig.fingers {
		chain := make([dynamic]int, context.temp_allocator)
		for b := s.bones[finger.joints[0]].parent; b >= 0 && b != rig.hand; b = s.bones[b].parent {
			append(&chain, b)
		}
		world := hand_world
		for i := len(chain) - 1; i >= 0; i -= 1 {
			world = compose(world, s.bones[chain[i]].rest)
			shape.joint_world[chain[i]] = world
		}
		for j in 0 ..< len(finger.joints) {
			local := s.bones[finger.joints[j]].rest
			local.rot = pose_local_rotation(pose, rig, &finger, j)
			world = compose(world, local)
			shape.joint_world[finger.joints[j]] = world
			a := world.pos
			b := transform_point(world, finger.along[j] * finger.lengths[j])
			append(&shape.segments, Hand_Segment{finger.kind, j, a, b, segment_radius(&finger, j)})
		}
	}
	n := transform_vector(hand_world, rig.palm_normal)
	shape.palm_normal = n
	k := rig.knuckle_line
	skin := rig.palm_normal * (palm_thickness(rig) * 0.5)
	for u in 0 ..= 3 {
		for v in 0 ..= 3 {
			along := lerp3(rig.palm_center - (rig.knuckle_center - rig.palm_center) * 0.6, rig.knuckle_center, f32(u) / 3)
			across := k * (rig.palm_width * (f32(v) / 3 - 0.5) * 0.85)
			append(&shape.palm_points, transform_point(hand_world, along + across + skin))
		}
	}
	return shape
}

shape_tip :: proc(shape: ^Hand_Shape, finger: Finger_Kind) -> Vec3 {
	best := -1
	tip: Vec3
	for seg in shape.segments {
		if seg.finger == finger && seg.joint > best {
			best = seg.joint
			tip = seg.b
		}
	}
	return tip
}

// ---- character poses and arm IK ----

Character_Pose :: struct {
	skeleton: ^Skeleton,
	locals:   []XForm,
	world:    []XForm,
	dirty:    bool,
}

character_pose :: proc(s: ^Skeleton, locals: []XForm, allocator := context.allocator) -> Character_Pose {
	return {s, locals, make([]XForm, len(s.bones), allocator), true}
}

character_rest :: proc(s: ^Skeleton, allocator := context.allocator) -> Character_Pose {
	return character_pose(s, rest_locals(s^, allocator), allocator)
}

pose_clone :: proc(p: ^Character_Pose, allocator := context.allocator) -> Character_Pose {
	return character_pose(p.skeleton, slice.clone(p.locals, allocator), allocator)
}

pose_world_of :: proc(p: ^Character_Pose) -> []XForm {
	if p.dirty {
		pose_world(p.skeleton^, p.locals, p.world)
		p.dirty = false
	}
	return p.world
}

pose_set_world_rotation :: proc(p: ^Character_Pose, bone: int, world: Quat) {
	parent := p.skeleton.bones[bone].parent
	parent_rot := parent < 0 ? QUAT_IDENTITY : pose_world_of(p)[parent].rot
	p.locals[bone].rot = q_normalize(q_mul(conj(parent_rot), world))
	p.dirty = true
}

pose_set_world :: proc(p: ^Character_Pose, bone: int, world: XForm) {
	parent := p.skeleton.bones[bone].parent
	p.locals[bone] = parent < 0 ? world : to_local(pose_world_of(p)[parent], world)
	p.dirty = true
}

// The upper body (upper_root's subtree) replaced by model-space transforms
// matched by name, anchored at the upper root (CharacterPose.WithUpperBody).
pose_with_upper_body :: proc(p: ^Character_Pose, overlay: map[string]XForm, upper_root := "spine_0", allocator := context.allocator) -> Character_Pose {
	s := p.skeleton
	root := index_of(s^, upper_root)
	if root < 0 {
		root = index_of(s^, "spine_1")
	}
	if root < 0 || len(overlay) == 0 {
		return pose_clone(p, allocator)
	}
	inside := make([]bool, len(s.bones), context.temp_allocator)
	inside[root] = true
	for b, i in s.bones {
		if b.parent >= 0 && inside[b.parent] {
			inside[i] = true
		}
	}
	world := slice.clone(pose_world_of(p), context.temp_allocator)
	offset: Vec3
	if anchor, ok := overlay[s.bones[root].name]; ok {
		offset = world[root].pos - anchor.pos
	}
	for b, i in s.bones {
		if !inside[i] {
			continue
		}
		if w, ok := overlay[b.name]; ok {
			world[i] = {w.pos + offset, w.rot}
		} else if b.parent >= 0 {
			world[i] = compose(world[b.parent], p.locals[i])
		}
	}
	locals := slice.clone(p.locals, allocator)
	for b, i in s.bones {
		if inside[i] {
			locals[i] = b.parent >= 0 ? to_local(world[b.parent], world[i]) : world[i]
		}
	}
	return character_pose(s, locals, allocator)
}

Reach_Result :: struct {
	reached:      bool,
	shortfall:    f32,
	elbow_bend:   f32,
}

// Analytic two-bone IK keeping the animation's elbow plane (ArmIk.Solve).
arm_ik_solve :: proc(pose: ^Character_Pose, arm: ^Hand_Rig, target: XForm, weight: f32 = 1) -> Reach_Result {
	if weight <= 1e-4 {
		return {true, 0, 0}
	}
	world := pose_world_of(pose)
	upper := world[arm.upper_arm]
	lower := world[arm.lower_arm]
	hand := world[arm.hand]
	desired := weight >= 0.9999 ? target : XForm{lerp3(hand.pos, target.pos, weight), slerp(hand.rot, target.rot, weight)}
	s := upper.pos
	e := lower.pos
	w := hand.pos
	a := distance(s, e)
	b := distance(e, w)
	to_target := desired.pos - s
	dist := length(to_target)
	reach := a + b
	shortfall := max(0, dist - reach * 0.999)
	c := clamp(dist, abs(a - b) + 1e-3, reach * 0.999)
	d := dist > 1e-5 ? to_target / dist : normalize(w - s)
	anim_reach := w - s
	anim_pole: Vec3
	if length_sq(anim_reach) > 1e-8 {
		nr := normalize(anim_reach)
		anim_pole = (e - s) - nr * dot(e - s, nr)
	}
	relaxed := normalize(Vec3{-0.2, 0, -0.8})
	straightness := clamp(length(anim_pole) / ((a + b) * 0.08), 0, 1)
	bend := (length_sq(anim_pole) > 1e-10 ? normalize(anim_pole) : relaxed) * straightness + relaxed * (1 - straightness)
	bend -= d * dot(bend, d)
	if length_sq(bend) < 1e-8 {
		bend = cross(d, cross(-UNIT_Z, d))
		if length_sq(bend) < 1e-8 {
			bend = perpendicular(d)
		}
	}
	bend = normalize(bend)
	cos_a := clamp((a * a + c * c - b * b) / (2 * a * c), -1, 1)
	sin_a := math.sqrt(max(0, 1 - cos_a * cos_a))
	new_elbow := s + (d * cos_a + bend * sin_a) * a
	upper_delta := from_to(e - s, new_elbow - s)
	pose_set_world_rotation(pose, arm.upper_arm, q_normalize(q_mul(upper_delta, upper.rot)))
	world = pose_world_of(pose)
	elbow_now := world[arm.lower_arm].pos
	wrist_now := world[arm.hand].pos
	clamped := s + d * c
	lower_delta := from_to(wrist_now - elbow_now, clamped - elbow_now)
	pose_set_world_rotation(pose, arm.lower_arm, q_normalize(q_mul(lower_delta, world[arm.lower_arm].rot)))
	pose_set_world_rotation(pose, arm.hand, desired.rot)
	bend_deg := 180 - deg(math.acos(clamp((a * a + b * b - c * c) / (2 * a * b), -1, 1)))
	return {shortfall < 0.05, shortfall, bend_deg}
}

arm_ik_apply_fingers :: proc(pose: ^Character_Pose, rig: ^Hand_Rig, hand: ^Hand_Pose, weight: f32 = 1) {
	for &finger in rig.fingers {
		for j in 0 ..< len(finger.joints) {
			bone := finger.joints[j]
			target := pose_local_rotation(hand, rig, &finger, j)
			pose.locals[bone].rot = weight >= 0.9999 ? target : slerp(pose.locals[bone].rot, target, weight)
		}
	}
	pose.dirty = true
}
