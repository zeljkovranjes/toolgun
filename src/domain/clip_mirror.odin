package domain

import "core:math/linalg"
import "core:strings"

import "../formats/model"

// Mirroring a clip left for right: every bone moves as its twin across the
// body's middle did, reflected in the middle plane, root motion included.
// Twins come from the body profile's limb slots (front-left with front-right,
// leg-2-left with leg-2-right), then the mapping's sides (fingers), then the
// children of twins standing where each other's reflections do (toes, claws),
// then names that differ only in their side, then where the bones stand.
// Bones on the middle line are their own twins. The plane is across the
// profile's left, through the middle of the twins.

// The plane the body is mirrored in: points p with dot(p, normal) == offset.
Mirror_Plane :: struct {
	normal: [3]f32,
	offset: f32,
}

// Each bone's twin (itself on the middle line) and the middle plane, from the
// rest pose, mapping and profile.
mirror_twins :: proc(skeleton: Skeleton, mapping: Bone_Mapping, profile: Body_Profile, allocator := context.allocator) -> (twins: []int, plane: Mirror_Plane) {
	n := len(skeleton.bones)
	twins = make([]int, n, allocator)
	for &t, i in twins {
		t = i
	}
	if n == 0 {
		return
	}
	rig := analyze(skeleton, context.temp_allocator, profile.up, profile.left)
	paired := make([]bool, n, context.temp_allocator)
	pair :: proc(twins: []int, paired: []bool, a, b: int) -> bool {
		if a < 0 || b < 0 || a == b || paired[a] || paired[b] {
			return false
		}
		twins[a], twins[b] = b, a
		paired[a], paired[b] = true, true
		return true
	}

	// Limb slots: a left slot's chain with the right one of the same name,
	// bone for bone.
	for a in profile.limbs {
		other, is_left := right_slot(a.slot)
		if !is_left {
			continue
		}
		for b in profile.limbs {
			if b.role != a.role || b.slot != other {
				continue
			}
			for k in 0 ..< min(len(a.chain.bones), len(b.chain.bones)) {
				pair(twins, paired, a.chain.bones[k], b.chain.bones[k])
			}
		}
	}
	// The mapping's sides.
	for role in Role {
		name := ROLE_NAMES[role]
		if !strings.has_suffix(name, "_l") {
			continue
		}
		if right, ok := role_from_name(strings.concatenate({name[:len(name) - 2], "_r"}, context.temp_allocator)); ok {
			pair(twins, paired, mapping.bones[role], mapping.bones[right])
		}
	}

	// The plane: the profile's left (else the rig's), through the twins' middle.
	plane.normal = linalg.length(profile.left) > 0.5 ? linalg.normalize(profile.left) : rig.left
	if linalg.length(plane.normal) < 0.5 {
		plane.normal = rig.lateral
	}
	plane.offset = middle_of(rig, twins, plane.normal)
	limit := 0.03 * max(rig.height, 1e-6)

	// Children of twins, by where they stand, from the trunk out.
	for b, i in skeleton.bones {
		if paired[i] || b.parent < 0 || twins[b.parent] == b.parent {
			continue
		}
		reflected := reflect_point(plane, rig.position[i])
		best, best_distance := -1, max(f32)
		for c in rig.children[twins[b.parent]] {
			if !paired[c] {
				if d := linalg.length(rig.position[c] - reflected); d < best_distance {
					best, best_distance = c, d
				}
			}
		}
		pair(twins, paired, i, best)
	}
	// Names alike but for their side.
	for a in 0 ..< n {
		na := rig.names[a]
		if paired[a] || na.side == .None {
			continue
		}
		for b in a + 1 ..< n {
			nb := rig.names[b]
			if !paired[b] && nb.side != .None && nb.side != na.side && nb.words == na.words && nb.number == na.number && nb.kind == na.kind && nb.helper == na.helper {
				pair(twins, paired, a, b)
				break
			}
		}
	}
	// Off the middle, a bone nearest another's reflection.
	for a in 0 ..< n {
		if paired[a] || abs(linalg.dot(rig.position[a], plane.normal) - plane.offset) < limit {
			continue
		}
		reflected := reflect_point(plane, rig.position[a])
		best, best_distance := -1, limit
		for b in 0 ..< n {
			if b != a && !paired[b] {
				if d := linalg.length(rig.position[b] - reflected); d < best_distance {
					best, best_distance = b, d
				}
			}
		}
		pair(twins, paired, a, best)
	}
	return
}

// The clip with every bone moving as its twin did, reflected in plane. A
// twin turns from its own rest as the bone turned from its rest, so rests
// that are not quite symmetric still mirror cleanly; mirroring twice gives
// the clip back. Bones past clip.bone_count are not in the clip.
mirror_clip :: proc(skeleton: Skeleton, clip: Clip, twins: []int, plane: Mirror_Plane, allocator := context.allocator) -> Clip {
	n := clip.bone_count
	out := clip
	out.translations = make([][3]f32, len(clip.translations), allocator)
	out.rotations = make([]quaternion128, len(clip.rotations), allocator)
	out.scales = make([][3]f32, len(clip.scales), allocator)
	rest := make([]Transform, len(skeleton.bones), context.temp_allocator)
	model.rest_world(skeleton, rest)
	world := make([]Transform, n, context.temp_allocator)
	mirrored := make([]Transform, n, context.temp_allocator)
	for f in 0 ..< clip.frames {
		frame := f * n
		for b, i in skeleton.bones[:n] {
			o := frame + i
			local := Transform{clip.translations[o], clip.rotations[o], clip.scales[o]}
			world[i] = b.parent >= 0 ? model.transform_mul(world[b.parent], local) : local
		}
		for i in 0 ..< n {
			from := twins[i] < n ? twins[i] : i
			turn := world[from].rotation * linalg.quaternion_inverse(rest[from].rotation)
			mirrored[i] = {
				translation = reflect_point(plane, world[from].translation),
				rotation    = linalg.normalize(reflect_rotation(plane, turn) * rest[i].rotation),
				scale       = world[from].scale,
			}
		}
		for b, i in skeleton.bones[:n] {
			o := frame + i
			local := mirrored[i]
			if b.parent >= 0 {
				local = model.transform_mul(model.transform_inverse(mirrored[b.parent]), mirrored[i])
			}
			out.translations[o], out.rotations[o], out.scales[o] = local.translation, linalg.normalize(local.rotation), local.scale
		}
	}
	return out
}

// A limb slot's mirror: "front-left" for "front-right", "left" for "right".
mirror_slot :: proc(slot: string, allocator := context.allocator) -> string {
	if other, ok := right_slot(slot, allocator); ok {
		return other
	}
	if strings.has_suffix(slot, "right") {
		return strings.concatenate({slot[:len(slot) - len("right")], "left"}, allocator)
	}
	return slot
}

reflect_point :: proc(plane: Mirror_Plane, p: [3]f32) -> [3]f32 {
	return p - 2 * (linalg.dot(p, plane.normal) - plane.offset) * plane.normal
}

// A turn seen in the mirror: reflecting R gives M R M, a turn by the same
// angle the other way about the reflected axis.
reflect_rotation :: proc(plane: Mirror_Plane, q: quaternion128) -> quaternion128 {
	v := [3]f32{imag(q), jmag(q), kmag(q)}
	r := 2 * linalg.dot(v, plane.normal) * plane.normal - v
	return quaternion(w = real(q), x = r.x, y = r.y, z = r.z)
}

// The right slot for a left one ("leg-1-right" for "leg-1-left").
@(private = "file")
right_slot :: proc(slot: string, allocator := context.temp_allocator) -> (string, bool) {
	if !strings.has_suffix(slot, "left") {
		return "", false
	}
	return strings.concatenate({slot[:len(slot) - len("left")], "right"}, allocator), true
}

// Where the middle is along normal: halfway between paired twins, weighted
// alike; the root's place when nothing is paired.
@(private = "file")
middle_of :: proc(rig: Rig, twins: []int, normal: [3]f32) -> f32 {
	sum: f32 = 0
	count := 0
	for t, i in twins {
		if t > i {
			sum += 0.5 * linalg.dot(rig.position[i] + rig.position[t], normal)
			count += 1
		}
	}
	if count == 0 {
		return linalg.dot(rig.position[0], normal)
	}
	return sum / f32(count)
}
