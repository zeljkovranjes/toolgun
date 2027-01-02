package domain

import "core:math"
import "core:math/linalg"
import "core:slice"

import "../formats/model"

// A ragdoll whose limbs are known: each has bodies of its own and joints that
// suit it. A hip or a shoulder is a cone, a knee and every other middle joint
// bends one way from straight, a tail hangs loose and a pincer's finger closes.
// How far is measured from the rest pose and from the model's clips.

// Bodies a limb has at most: more make a long chain that shakes, and say no
// more of how it lies.
@(private = "file")
LIMB_MOST_BODIES := [Limb_Kind]int {
	.Head    = 1,
	.Arm     = 4,
	.Leg     = 4,
	.Wing    = 4,
	.Antenna = 2,
	.Tail    = 6,
	.Other   = 4,
}

// A stretch shorter than this share of its limb moves as one with the one
// before it: an insect's first segments pivot together at the socket.
@(private = "file")
LIMB_SHORT :: f32(.12)
// Skin points a limb's body needs: a low model has few.
@(private = "file")
LIMB_POINTS :: 4

// What a joint may do that no clip shows, in degrees.
@(private = "file")
Limb_Swing :: struct {
	swing, twist: f32,
}
@(private = "file")
LIMB_SWINGS := [Limb_Kind]Limb_Swing {
	.Head    = {35, 25},
	.Arm     = {55, 20},
	.Leg     = {45, 15},
	.Wing    = {60, 25},
	.Antenna = {40, 20},
	.Tail    = {40, 25},
	.Other   = {40, 20},
}
@(private = "file")
LIMB_FOLD :: f32(130)
@(private = "file")
LIMB_BACK :: f32(25)
// How far past what its clips do a dead body's joint still goes.
@(private = "file")
LIMB_PAST :: f32(20)
// Joints holding a person's 70 kg have the reference's friction; what a
// joint carries grows with the weight and the length of what hangs on it.
@(private = "file")
LIMB_FRICTION_MOST :: f32(10)

// How long a neck is, of the body's height, from where even a person's gets
// bodies of its own: a dead one hangs.
RAGDOLL_LONG_NECK :: f32(.12)
// A neck's bones shorter than this share of the height, or of the neck, move
// with the one before.
@(private = "file")
NECK_SHORT :: f32(.03)
@(private = "file")
NECK_MOST_BODIES :: 6
// How far a neck bends over all its joints, in degrees.
@(private = "file")
NECK_BEND :: f32(120)

@(private)
Ragdoll_Neck :: struct {
	// Those that get a body, from the chest on.
	bones:  []int,
	// From the first of its bones to the head.
	length: f32,
	// Every bone between the body and the head.
	all:    []int,
}

// The neck: what the trunk has between its last arm, front leg or wing (or its
// last bone called a spine) and the head.
@(private)
neck_bones :: proc(skeleton: Skeleton, rig: Rig, mapping: Bone_Mapping, profile: Body_Profile, strongest: []i32, swayed: []int) -> (neck: Ragdoll_Neck) {
	trunk := make([dynamic]int, context.temp_allocator)
	for segment in profile.trunk {
		append(&trunk, ..segment.bones)
	}
	head := len(trunk) - 1
	if at, has := slice.linear_search(trunk[:], mapping.bones[.Head]); has {
		head = at
	}
	first := 0
	for b, k in trunk {
		held := rig.names[b].kind == .Spine || rig.names[b].kind == .Hips
		for limb in profile.limbs {
			#partial switch limb.role {
			case .Arm, .Leg, .Wing:
				held ||= skeleton.bones[limb.chain.bones[0]].parent == b
			}
		}
		if held {
			first = k + 1
		}
	}
	// Hips alone say nothing of where the body ends.
	if first < 2 && first < len(trunk) && rig.names[trunk[first]].kind != .Neck || first >= head {
		return
	}
	neck.all = trunk[first:head]
	places := rig.position
	for b, k in trunk[first + 1:head + 1] {
		neck.length += linalg.length(places[b] - places[trunk[first + k]])
	}
	least := max(NECK_SHORT * rig.height, neck.length / (NECK_MOST_BODIES + .5))
	kept := make([dynamic]int, context.temp_allocator)
	left := neck.length
	for b, k in neck.all {
		skinned := slice.contains(strongest, i32(b)) || len(strongest) == 0
		if skinned && !slice.contains(swayed, b) && left >= least && (len(kept) == 0 || linalg.length(places[b] - places[kept[len(kept) - 1]]) >= least) {
			append(&kept, b)
		}
		left -= linalg.length(places[trunk[first + k + 1]] - places[b])
	}
	neck.bones = kept[:]
	return
}

// Gives a neck the bodies it is to have, in place of those its skin made.
@(private)
neck_bodies :: proc(neck: Ragdoll_Neck, bones: ^[dynamic]int, parts: ^[dynamic]Ragdoll_Part, sides: ^[dynamic]Side) {
	if len(neck.bones) == 0 {
		return
	}
	for i := len(bones) - 1; i >= 0; i -= 1 {
		if slice.contains(neck.all, bones[i]) {
			ordered_remove(bones, i)
			ordered_remove(parts, i)
			ordered_remove(sides, i)
		}
	}
	for b in neck.bones {
		append(bones, b)
		append(parts, Ragdoll_Part.Neck)
		append(sides, Side.None)
	}
	sorted_by_bone(bones, parts, sides)
}

// A neck bends every way, the less at each joint the more of them it has, and
// a long one hangs as loose as a tail.
@(private)
neck_joints :: proc(r: ^Ragdoll, skeleton: Skeleton, world: []Transform, neck: Ragdoll_Neck, height: f32, poses: []Transform) {
	for &j in r.joints {
		c, p := r.bodies[j.child], r.bodies[j.parent]
		if !slice.contains(neck.bones, c.bone) {
			continue
		}
		next := -1
		for b, i in r.bodies {
			if b.parent == j.child && (b.part == .Neck || b.part == .Head) {
				next = i
			}
		}
		j.kind = .Cone
		j.swing = clamp(NECK_BEND / f32(len(neck.bones)), 25, 45)
		if swing, _, moved := limb_swung(skeleton, world, p.bone, c.bone, ragdoll_way(r.bodies, j.child, next, world), poses); moved {
			j.swing = clamp(swing + LIMB_PAST * .5, j.swing, 75)
		}
		j.twist_min, j.twist_max = -20, 20
		if neck.length >= RAGDOLL_LONG_NECK * height {
			j.friction *= .25
		}
	}
}

// Puts the limbs' own bodies in the place of those found by skin alone. swayed
// bones are Sway's. parents is the tree the bodies hang in.
@(private)
limb_bodies :: proc(skeleton: Skeleton, world: []Transform, parents: []int, points: [][3]f32, strongest: []i32, limbs: []Named_Limb, swayed: []int, bones: ^[dynamic]int, parts: ^[dynamic]Ragdoll_Part, sides: ^[dynamic]Side) {
	n := len(skeleton.bones)
	own, under := make([]int, n, context.temp_allocator), make([]int, n, context.temp_allocator)
	for b in strongest {
		own[b] += 1
		for at := int(b); at >= 0; at = parents[at] {
			under[at] += 1
		}
	}
	for i := len(bones) - 1; i >= 0; i -= 1 {
		if limb_of_bone(limbs, bones[i]) >= 0 {
			ordered_remove(bones, i)
			ordered_remove(parts, i)
			ordered_remove(sides, i)
		}
	}
	if len(bones) == 0 {
		// The body itself has too little skin to count: where the limbs meet.
		trunk := -1
		for i in 0 ..< n {
			if limb_of_bone(limbs, i) < 0 && own[i] > 0 && (trunk < 0 || own[i] > own[trunk]) {
				trunk = i
			}
		}
		if trunk < 0 {
			trunk = max(parents[limbs[0].chain[0]], 0)
		}
		append(bones, trunk)
		append(parts, Ragdoll_Part.Chest)
		append(sides, Side.None)
	}
	next: for limb in limbs {
		for b in limb.bones {
			if slice.contains(swayed, b) {
				continue next
			}
		}
		if under[limb.chain[0]] == 0 {
			continue
		}
		chain := limb.chain
		for g in limb.grips {
			if at, has := slice.linear_search(chain, parents[g.bone]); has {
				chain = chain[:at + 1]
			}
		}
		end := chain[len(chain) - 1]
		far := world[end].translation
		for p, v in points {
			if int(strongest[v]) == end && linalg.length2(p - world[end].translation) > linalg.length2(far - world[end].translation) {
				far = p
			}
		}
		kept := make([dynamic]int, context.temp_allocator)
		append(&kept, chain[0])
		if limb.kind != .Head {
			for b in chain[1:] {
				kind := read_name(skeleton.bones[b].name).kind
				finger := kind == .Thumb || kind == .Index || kind == .Middle || kind == .Ring || kind == .Pinky
				last := world[kept[len(kept) - 1]].translation
				at := world[b].translation
				gripping := b == end && len(limb.grips) > 0
				if finger || under[b] < LIMB_POINTS || !gripping && (linalg.length(at - last) < LIMB_SHORT * limb.length || linalg.length(far - at) < .1 * limb.length) {
					continue
				}
				append(&kept, b)
			}
		}
		for len(kept) > LIMB_MOST_BODIES[limb.kind] {
			short, least := 1, max(f32)
			for k in 1 ..< len(kept) - int(len(limb.grips) > 0) {
				if d := linalg.length(world[kept[k]].translation - world[kept[k - 1]].translation); d < least {
					short, least = k, d
				}
			}
			ordered_remove(&kept, short)
		}
		for b, k in kept {
			part: Ragdoll_Part
			#partial switch limb.kind {
			case .Head:
				part = .Head
			case .Tail:
				part = .Tail
			case .Leg:
				part = k == 0 ? .Thigh : k == len(kept) - 1 && k >= 2 ? .Foot : .Calf
			case .Arm:
				part = k == 0 ? .Upper_Arm : k == len(kept) - 1 && (k >= 2 || len(limb.grips) > 0) ? .Hand : .Forearm
			case:
				part = .Limb
			}
			append(bones, b)
			append(parts, part)
			append(sides, limb.side)
		}
		for g in limb.grips {
			if under[g.bone] >= LIMB_POINTS {
				append(bones, g.bone)
				append(parts, Ragdoll_Part.Hand)
				append(sides, limb.side)
			}
		}
	}
	sorted_by_bone(bones, parts, sides)
}

// Gives the joints of the limbs the limits that suit them. poses are
// model-space poses out of the model's clips, one after the other, none
// without clips.
@(private)
limb_joints :: proc(r: ^Ragdoll, skeleton: Skeleton, rig: Rig, world: []Transform, limbs: []Named_Limb, poses: []Transform) {
	weight := clamp(math.pow(max(r.total_mass, 1e-3) / RAGDOLL_PERSON_MASS, 4.0 / 3), 1e-3, LIMB_FRICTION_MOST)
	legless := true
	for limb in limbs {
		legless &&= limb.kind != .Leg
	}
	for &j in r.joints {
		c, p := r.bodies[j.child], r.bodies[j.parent]
		if !r.humanoid {
			j.friction *= weight
		}
		at := limb_of_bone(limbs, c.bone)
		if at < 0 {
			// A back gives a little at each joint; one without legs under it is
			// all there is to bend.
			if !r.humanoid && c.part != .Neck {
				most := legless ? LIMB_BACK * 1.6 : LIMB_BACK
				j.kind, j.swing = .Cone, min(j.swing, most)
				j.twist_min, j.twist_max = max(j.twist_min, -20), min(j.twist_max, 20)
				if legless {
					j.swing = most
				}
			}
			continue
		}
		limb := limbs[at]
		next := -1
		for b, i in r.bodies {
			if b.parent == j.child && limb_of_bone(limbs, b.bone) == at {
				next = i
				break
			}
		}
		origin := world[c.bone].translation
		way := ragdoll_way(r.bodies, j.child, next, world)
		for g in limb.grips {
			if g.bone != c.bone {
				continue
			}
			a, b, _ := world_capsule(c, world[c.bone])
			on := g.on - (a + b) * .5
			on -= way * linalg.dot(on, way)
			if linalg.length(on) < 1e-4 * rig.height {
				on = any_perpendicular(way)
			}
			closed := math.acos(clamp(linalg.dot(way, linalg.normalize0(g.on - origin)), -1, 1)) * math.DEG_PER_RAD
			limb_hinge(&j, skeleton, world, p.bone, c.bone, linalg.normalize(linalg.cross(way, on)), way, 0, -LIMB_PAST, clamp(closed + 5, 15, 90), poses)
		}
		if slice.contains(limb_grip_bones(limb), c.bone) {
			continue
		}
		middle := limb_of_bone(limbs, p.bone) == at && (limb.kind == .Leg || limb.kind == .Arm)
		if middle && c.part == .Foot && next < 0 {
			// A foot that lies along the ground tips every way; a limb that only
			// goes on down to its point bends as its middle does.
			middle = abs(linalg.dot(way, rig.up)) > .6
		}
		if middle {
			upper := linalg.normalize0(origin - world[p.bone].translation)
			bend := math.acos(clamp(linalg.dot(upper, way), -1, 1)) * math.DEG_PER_RAD
			axis := linalg.cross(upper, way)
			if next < 0 && bend > 100 {
				// Skin of the limb above says where this end points, not the end.
				way, bend = upper, 0
			}
			if bend < 5 {
				// Straight, and so without a side of its own to fold to.
				flex := limb.kind == .Arm ? rig.forward : -rig.forward
				if axis = linalg.cross(way, flex); linalg.length(axis) < .1 {
					axis = any_perpendicular(way)
				}
				bend = 0
			}
			limb_hinge(&j, skeleton, world, p.bone, c.bone, linalg.normalize(axis), way, bend, -bend, max(LIMB_FOLD - bend, 30), poses, straight = bend == 0)
			continue
		}
		limits := LIMB_SWINGS[limb.kind]
		if c.part == .Foot || c.part == .Hand {
			limits = {30, 15}
		}
		j.kind, j.swing, j.twist_min, j.twist_max = .Cone, limits.swing, -limits.twist, limits.twist
		if limb.kind == .Tail || limb.kind == .Antenna {
			j.friction *= .25
		}
		turn := linalg.quaternion_inverse(world[p.bone].rotation)
		x := rig.forward - way * linalg.dot(rig.forward, way)
		if linalg.length(x) < .2 {
			x = rig.up - way * linalg.dot(rig.up, way)
		}
		x = linalg.normalize(x)
		j.rotation = linalg.normalize(turn * basis_rotation(x, linalg.cross(way, x)))
		if swing, twist, moved := limb_swung(skeleton, world, p.bone, c.bone, way, poses); moved {
			j.swing = clamp(max(swing + LIMB_PAST * .5, limits.swing * .75), 15, 75)
			most := clamp(twist + 10, 10, 60)
			j.twist_min, j.twist_max = -most, most
		}
	}
}

// How thin a body may get to be clear of another.
@(private = "file")
CLEAR_THINNEST :: f32(.4)

// Takes out what separate leaves of bodies in each other, which would throw a
// creature apart as it goes limp: one deep in the body its own hangs from, or
// in one beside it, hangs from that instead, as jointed bodies pass through
// each other; others get thinner until there is air between them.
@(private)
clear_bodies :: proc(bodies: []Ragdoll_Body, world: []Transform, height: f32) {
	thinned := make([]f32, len(bodies), context.temp_allocator)
	slice.fill(thinned, 1)
	for _ in 0 ..< 8 {
		changed := false
		for j in 1 ..< len(bodies) {
			for i in 0 ..< j {
				a, b := &bodies[i], &bodies[j]
				if b.parent == i || a.parent == j {
					continue
				}
				a1, b1, r1 := world_capsule(a^, world[a.bone])
				a2, b2, r2 := world_capsule(b^, world[b.bone])
				apart := segments_distance(a1, b1, a2, b2)
				if r1 + r2 - apart <= height * .002 {
					continue
				}
				changed = true
				factor := .97 * apart / (r1 + r2)
				// Parents come first, so the later one is never above the other.
				above := b.parent >= 0 ? bodies[b.parent].parent : -1
				if factor < .7 && (above == i || b.parent == a.parent) {
					b.parent = i
					continue
				}
				for k in ([2]int{i, j}) {
					least := clamp(factor, CLEAR_THINNEST / thinned[k], 1)
					thinned[k] *= least
					bodies[k].radius *= least
					bodies[k].half *= least
				}
			}
		}
		if !changed {
			break
		}
	}
}

// What the skin itself holds, in cubed model units: capsules about a thin or a
// hollow creature hold far more. ok is false for a skin too open to tell by.
@(private)
skin_volume :: proc(meshes: []Mesh, shapes: f32) -> (volume: f32, ok: bool) {
	middle: [3]f64
	count := 0
	for m in meshes {
		for p in m.positions {
			middle += {f64(p.x), f64(p.y), f64(p.z)}
			count += 1
		}
	}
	middle /= f64(max(count, 1))
	total: f64
	for m in meshes {
		for t := 0; t + 2 < len(m.indices); t += 3 {
			corner: [3][3]f64
			for &c, k in corner {
				p := m.positions[m.indices[t + k]]
				c = [3]f64{f64(p.x), f64(p.y), f64(p.z)} - middle
			}
			total += linalg.dot(corner[0], linalg.cross(corner[1], corner[2])) / 6
		}
	}
	volume = f32(abs(total))
	return volume, volume > .15 * shapes && volume < 1.5 * shapes
}

@(private = "file")
limb_grip_bones :: proc(limb: Named_Limb) -> []int {
	bones := make([]int, len(limb.grips), context.temp_allocator)
	for g, i in limb.grips {
		bones[i] = g.bone
	}
	return bones
}

// A hinge about an axis of model space, low and high from the rest pose. What
// the clips show narrows it, and turns it where the rest pose is straight.
@(private = "file")
limb_hinge :: proc(j: ^Ragdoll_Joint, skeleton: Skeleton, world: []Transform, parent, child: int, axis, way: [3]f32, bend, low, high: f32, poses: []Transform, straight := false) {
	axis, bend, low, high := axis, bend, low, high
	turns := limb_turns(skeleton, world, parent, child, poses)
	if straight && len(turns) > 0 {
		// The line it turns about most.
		sum: matrix[3, 3]f64
		for q in turns {
			v := [3]f64{f64(imag(q)), f64(jmag(q)), f64(kmag(q))}
			for r in 0 ..< 3 {
				for c in 0 ..< 3 {
					sum[r, c] += v[r] * v[c]
				}
			}
		}
		values, vectors := symmetric_eigen(sum)
		most, rest := 0, f64(0)
		for v, i in values {
			if v > values[most] {
				most = i
			}
			rest += v
		}
		found := [3]f32{f32(vectors[0, most]), f32(vectors[1, most]), f32(vectors[2, most])}
		// A few degrees say nothing, and a turn about itself is a twist.
		if values[most] > .7 * rest && values[most] / f64(len(turns)) > 4e-4 && abs(linalg.dot(linalg.normalize(found), way)) < .7 {
			axis = linalg.normalize(found)
			if least, furthest := limb_range(turns, axis); -least > furthest {
				axis = -axis
			}
		}
	}
	if len(turns) > 0 {
		lo, hi := limb_range(turns, axis)
		if -lo > bend + LIMB_PAST && -lo - bend > hi + bend {
			// It rests a little the other way, and folds through straight.
			axis, bend = -axis, -bend
			lo, hi = -hi, -lo
			low, high = lo, LIMB_FOLD
		}
		if hi - lo > 8 {
			// Straight is as far as it goes the other way, unless it is seen to
			// go further. One far from straight is not pulled all the way there.
			low = lo < low ? lo : max(low, lo - LIMB_PAST)
			high = clamp(hi + LIMB_PAST, 25, max(high, hi))
		}
	}
	j.kind = .Hinge
	j.rest_bend, j.min_angle, j.max_angle = bend, low, high
	x := way - axis * linalg.dot(way, axis)
	x = linalg.length(x) < 1e-3 ? any_perpendicular(axis) : linalg.normalize(x)
	j.rotation = linalg.normalize(linalg.quaternion_inverse(world[parent].rotation) * basis_rotation(x, linalg.cross(axis, x)))
}

// How a bone is turned against the one its joint is on, pose after pose, from
// how it rests; in model space at rest.
@(private = "file")
limb_turns :: proc(skeleton: Skeleton, world: []Transform, parent, child: int, poses: []Transform) -> []quaternion128 {
	n := len(skeleton.bones)
	turns := make([]quaternion128, len(poses) / n, context.temp_allocator)
	rest := linalg.quaternion_inverse(world[child].rotation)
	for &q, f in turns {
		pose := poses[f * n:][:n]
		q = linalg.normalize(world[parent].rotation * linalg.quaternion_inverse(pose[parent].rotation) * pose[child].rotation * rest)
	}
	return turns
}

// The turns about an axis in degrees, without the farthest hundredth each way.
@(private = "file")
limb_range :: proc(turns: []quaternion128, axis: [3]f32) -> (low, high: f32) {
	angles := make([]f32, len(turns), context.temp_allocator)
	for q, i in turns {
		angles[i] = anim_turn_about(q, axis) * math.DEG_PER_RAD
	}
	slice.sort(angles)
	cut := len(angles) / 100
	return angles[cut], angles[len(angles) - 1 - cut]
}

// How far a limb swings from its rest and turns about itself, in degrees.
@(private = "file")
limb_swung :: proc(skeleton: Skeleton, world: []Transform, parent, child: int, way: [3]f32, poses: []Transform) -> (swing, twist: f32, moved: bool) {
	turns := limb_turns(skeleton, world, parent, child, poses)
	if len(turns) == 0 {
		return
	}
	swings := make([]f32, len(turns), context.temp_allocator)
	for q, i in turns {
		swings[i] = math.acos(clamp(linalg.dot(model.rotate(q, way), way), -1, 1)) * math.DEG_PER_RAD
	}
	slice.sort(swings)
	swing = swings[len(swings) - 1 - len(swings) / 100]
	low, high := limb_range(turns, way)
	twist = max(-low, high)
	return swing, twist, swing > 4
}
