package hold

import "core:math"
import "core:strings"

import "../weapon"

// What is read off the body in every frame, before anything is changed.
@(private)
Body :: struct {
	rig:     [Side]^weapon.Hand_Rig,
	head:    int,
	neck:    int,
	hips:    int,
	eyes:    [Side]int,
	// The head's facing and the eyes' middle, in the head bone's space.
	look:    Vec3,
	eye:     Vec3,
	// The lowest any joint comes.
	floor:   f32,
	frames:  []Body_Frame,
}

@(private)
Body_Frame :: struct {
	hand:     [Side]XForm,
	palm:     [Side]Vec3,
	elbow:    [Side]Vec3,
	shoulder: [Side]Vec3,
	head:     XForm,
	eye:      [Side]Vec3,
	look:     Vec3,
	hips:     Vec3,
	// The chest's axes.
	forward, up: Vec3,
	// How wide the trunk and head are, 1 for a human.
	wide:     f32,
}

@(private)
find :: proc(s: ^weapon.Skeleton, names: ..string) -> int {
	for name in names {
		for b, i in s.bones {
			if strings.equal_fold(b.name, name) {
				return i
			}
		}
	}
	return -1
}

// The head and the hips by their names in any file: "mixamorig1:Head",
// "Bip01 Head", "DEF-head", "J_Bip_C_Head".
@(private)
find_head :: proc(s: ^weapon.Skeleton) -> int {
	if head := find_word(s, "head"); head >= 0 {
		return head
	}
	// Rigify's is the end of its spine: DEF-spine.006.
	last := -1
	for b, i in s.bones {
		if strings.has_prefix(b.name, "DEF-spine") && (last < 0 || b.name > s.bones[last].name) {
			last = i
		}
	}
	return last
}

@(private)
find_hips :: proc(s: ^weapon.Skeleton) -> int {
	return find_word(s, "pelvis", "hips", "hip")
}

@(private = "file")
find_word :: proc(s: ^weapon.Skeleton, words: ..string) -> int {
	for word in words {
		if i := find(s, word); i >= 0 {
			return i
		}
	}
	for word in words {
		for b, i in s.bones {
			name := strings.trim_right(b.name, "0123456789")
			if len(name) <= len(word) || !strings.equal_fold(name[len(name) - len(word):], word) {
				continue
			}
			// A word of its own: after a sign, or after a small letter in "RigHead".
			before, first := name[len(name) - len(word) - 1], name[len(name) - len(word)]
			small := before >= 'a' && before <= 'z'
			if !small && !(before >= 'A' && before <= 'Z') || small && first >= 'A' && first <= 'Z' {
				return i
			}
		}
	}
	return -1
}

// The chest faces across its shoulders, whatever axes its bone has.
@(private)
chest_axes :: proc "contextless" (left, right, neck, hips: Vec3) -> (forward, up: Vec3) {
	across := weapon.safe_normalize(left - right, weapon.UNIT_Y)
	up = weapon.safe_normalize(neck - hips, weapon.UNIT_Z)
	forward = weapon.safe_normalize(weapon.cross(across, up), weapon.UNIT_X)
	up = weapon.cross(forward, across)
	return
}

// The turn that stands a skeleton of any file up, facing +X, in quarters.
upright :: proc(s: ^weapon.Skeleton, rig: ^weapon.Character_Rig) -> Quat {
	head, hips := find_head(s), find_hips(s)
	if head < 0 || hips < 0 || !rig.has_left {
		return weapon.QUAT_IDENTITY
	}
	forward, up := chest_axes(s.rest_world[rig.left.upper_arm].pos, s.rest_world[rig.right.upper_arm].pos, s.rest_world[head].pos, s.rest_world[hips].pos)
	quarter :: proc(v: Vec3) -> Vec3 {
		best := 0
		for i in 1 ..< 3 {
			if abs(v[i]) > abs(v[best]) {
				best = i
			}
		}
		out: Vec3
		out[best] = v[best] < 0 ? -1 : 1
		return out
	}
	x, z := quarter(forward), quarter(up)
	return weapon.conj(weapon.from_axes(x, weapon.cross(z, x)))
}

@(private)
body_read :: proc(m: ^Motion, rig: ^weapon.Character_Rig, allocator := context.temp_allocator) -> (b: Body, error: string) {
	s := m.skeleton
	b.rig = {.Left = &rig.left, .Right = &rig.right}
	b.head = find_head(s)
	if b.head < 0 {
		return b, "The character has no head bone."
	}
	b.neck = s.bones[b.head].parent
	b.hips = find_hips(s)
	if b.hips < 0 {
		b.hips = 0
	}
	b.eyes = {.Left = find(s, "eye_L"), .Right = find(s, "eye_R")}
	rest := s.rest_world
	forward, up := chest_axes(rest[rig.left.upper_arm].pos, rest[rig.right.upper_arm].pos, rest[b.neck].pos, rest[b.hips].pos)
	inv := weapon.conj(rest[b.head].rot)
	b.look = weapon.rotate(inv, forward)
	size := weapon.distance(rest[b.head].pos, rest[b.neck].pos)
	b.eye = b.eyes[.Left] >= 0 && b.eyes[.Right] >= 0 ? weapon.transform_point(weapon.inverse(rest[b.head]), (rest[b.eyes[.Left]].pos + rest[b.eyes[.Right]].pos) / 2) : weapon.rotate(inv, forward * size + up * size)
	b.floor = max(f32)
	b.frames = make([]Body_Frame, m.frames, allocator)
	n := len(s.bones)
	world := make([]XForm, n, context.temp_allocator)
	for &f, i in b.frames {
		weapon.pose_world(s^, m.locals[i * n:(i + 1) * n], world)
		f.wide = m.wide > 0 ? m.wide : 1
		for side in Side {
			r := b.rig[side]
			f.hand[side] = world[r.hand]
			f.palm[side] = weapon.transform_point(world[r.hand], r.palm_center)
			f.elbow[side] = world[r.lower_arm].pos
			f.shoulder[side] = world[r.upper_arm].pos
		}
		for w in world {
			b.floor = min(b.floor, w.pos.z)
		}
		f.head = world[b.head]
		f.look = weapon.rotate(f.head.rot, b.look)
		for side in Side {
			f.eye[side] = b.eyes[side] >= 0 ? world[b.eyes[side]].pos : weapon.transform_point(f.head, b.eye)
		}
		f.hips = world[b.hips].pos
		f.forward, f.up = chest_axes(f.shoulder[.Left], f.shoulder[.Right], world[b.neck].pos, f.hips)
	}
	return b, ""
}

// Where on the body an item is used.
@(private)
use_place :: proc "contextless" (f: ^Body_Frame, use: Use_Kind, main: Side) -> Vec3 {
	mouth := (f.eye[.Left] + f.eye[.Right]) / 2 - weapon.rotate(f.head.rot, weapon.rotate(weapon.conj(f.head.rot), f.up)) * 3
	switch use {
	case .Shoulder:
		// The pocket inside the shoulder joint, where a stock sits.
		inward := weapon.safe_normalize(f.shoulder[other(main)] - f.shoulder[main], weapon.UNIT_Y)
		return f.shoulder[main] + f.forward * 2.5 * f.wide + inward * 1.5 - f.up * .5
	case .Eyes:
		return (f.eye[.Left] + f.eye[.Right]) / 2 + f.look * 10
	case .Mouth:
		return mouth + f.look * .5
	case .Ear:
		left := weapon.cross(f.up, f.look)
		side := weapon.safe_normalize(f.eye[main] - f.eye[other(main)], main == .Left ? left : -left)
		return (f.eye[.Left] + f.eye[.Right]) / 2 - f.look * 3 + side * 3.5
	case .Chest:
		return (f.shoulder[.Left] + f.shoulder[.Right]) / 2 + f.forward * (TRUNK_RADIUS * f.wide + 4) - f.up * 7
	case .None:
	}
	return f.palm[main]
}

// Where things are used on a body in one frame, by the hand that has them.
use_places :: proc(m: ^Motion, rig: ^weapon.Character_Rig, frame: int, main: Side) -> (at: [Use_Kind]Vec3) {
	n := len(m.skeleton.bones)
	one := m^
	one.frames, one.locals = 1, m.locals[frame * n:(frame + 1) * n]
	body, error := body_read(&one, rig)
	if error != "" {
		return
	}
	for use in Use_Kind {
		at[use] = use_place(&body.frames[0], use, main)
	}
	return
}

// Values smoothed over time by a bell of sigma seconds, no lag; sigma may
// change from frame to frame.
@(private)
smooth_path :: proc(path: []XForm, sigma: []f32, fps: f32) {
	n := len(path)
	source := make([]XForm, n, context.temp_allocator)
	copy(source, path)
	for i in 0 ..< n {
		s := sigma[i] * fps
		if s < .2 {
			continue
		}
		reach := int(math.ceil(s * 3))
		pos: Vec3
		rot: Quat
		total: f32
		for k in max(0, i - reach) ..= min(n - 1, i + reach) {
			d := f32(k - i) / s
			w := math.exp(-.5 * d * d)
			q := source[k].rot
			if weapon.q_dot(q, source[i].rot) < 0 {
				q = weapon.q_neg(q)
			}
			pos += source[k].pos * w
			rot = weapon.q_add(rot, weapon.q_scale(q, w))
			total += w
		}
		path[i] = {pos / total, weapon.q_normalize(rot)}
	}
}

@(private)
smooth_values :: proc(values: []$T, sigma, fps: f32) {
	n := len(values)
	s := sigma * fps
	if s < .2 || n == 0 {
		return
	}
	source := make([]T, n, context.temp_allocator)
	copy(source, values)
	reach := int(math.ceil(s * 3))
	for i in 0 ..< n {
		sum: T
		total: f32
		for k in max(0, i - reach) ..= min(n - 1, i + reach) {
			d := f32(k - i) / s
			w := math.exp(-.5 * d * d)
			sum += source[k] * w
			total += w
		}
		values[i] = sum / total
	}
}
