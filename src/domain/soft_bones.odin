// Soft bones: loose bones put into a model that has none where it should give,
// a chest, a belly or a butt. Each lies a little under a spot on the surface
// and takes the skin around it over, less the further from the spot. The skin
// is given back by taking the bone's share out again.
package domain

import "core:fmt"
import "core:math/linalg"
import "core:slice"
import "core:strings"

import "../formats/model"

// A place made soft, as it was asked for.
Soft_Spot :: struct {
	// Its bone's name; one on each side ends in _l and _r.
	name:   string,
	// On the surface at rest, in model units, and the way out of the body.
	at:     [3]f32,
	normal: [3]f32,
	// How far from the spot the skin still gives.
	radius: f32,
	// The spot alone, not its mirror image as well.
	alone:  bool,
}

// A bone a spot becomes.
Soft_Bone :: struct {
	name:   string,
	parent: int,
	// Where its joint is, and the spot over it.
	joint:  [3]f32,
	at:     [3]f32,
	radius: f32,
}

// The most of its skin a soft bone takes: some is left, so that taking the
// bone out gives the rest back exactly.
@(private = "file")
SOFT_MOST :: f32(0.95)
// How deep under the spot the joint lies, against the radius.
@(private = "file")
SOFT_DEEP :: f32(0.75)
// A spot nearer the middle than this, against the radius, is one for both sides.
@(private = "file")
SOFT_MIDDLE :: f32(0.45)

SOFT_PREFIX :: "soft_"

// Whether a bone is one of these, by its name.
soft_is :: proc(name: string) -> bool {
	local := name[strings.last_index_any(name, ":|") + 1:]
	if len(local) <= len(SOFT_PREFIX) || !strings.equal_fold(local[:len(SOFT_PREFIX)], SOFT_PREFIX) {
		return false
	}
	c := local[len(SOFT_PREFIX)]
	return c >= '0' && c <= '9'
}

// A soft bone's name without its side: a pair and a single one of a name are
// the same spot's.
soft_stem :: proc(name: string) -> string {
	local := name[strings.last_index_any(name, ":|") + 1:]
	if n := len(local) - 2; n > 0 && (strings.equal_fold(local[n:], "_l") || strings.equal_fold(local[n:], "_r")) {
		return local[:n]
	}
	return local
}

// Whether a bone of the model, but for those that go, has a spot's name.
soft_taken :: proc(skeleton: Skeleton, name: string, out: []string = nil) -> bool {
	search: for b in skeleton.bones {
		if !strings.equal_fold(soft_stem(b.name), soft_stem(name)) {
			continue
		}
		for o in out {
			if o == b.name {
				continue search
			}
		}
		return true
	}
	return false
}

// A name no bone of the model and no spot has.
soft_name :: proc(skeleton: Skeleton, spots: []Soft_Spot, allocator := context.allocator) -> string {
	search: for n := 1;; n += 1 {
		name := fmt.tprintf("%s%d", SOFT_PREFIX, n)
		for s in spots {
			if strings.equal_fold(soft_stem(s.name), name) {
				continue search
			}
		}
		if soft_taken(skeleton, name) {
			continue
		}
		return strings.clone(name, allocator)
	}
}

// How much of the skin at a point a bone takes: most of it at the spot, none
// from the radius on, and level at both ends so no crease shows.
@(private = "file")
soft_share :: proc(p, at: [3]f32, radius: f32) -> f32 {
	t := linalg.length(p - at) / max(radius, 1e-6)
	if t >= 1 {
		return 0
	}
	return SOFT_MOST * (1 - t * t * (3 - 2 * t))
}

// Bones whose skin a soft bone on parent may take: the parent, what it hangs
// from and what hangs right off it, and on along the trunk. An arm that rests
// against the hip keeps its own.
@(private = "file")
soft_near :: proc(skeleton: Skeleton, parent: int) -> []bool {
	near := make([]bool, len(skeleton.bones), context.temp_allocator)
	at := parent
	for _ in 0 ..< 3 {
		if at < 0 {
			break
		}
		near[at] = true
		at = skeleton.bones[at].parent
	}
	for b, i in skeleton.bones {
		near[i] ||= b.parent == parent
	}
	return near
}

// How much each bone of the model moves the skin around a spot.
@(private = "file")
soft_parent :: proc(skeleton: Skeleton, meshes: []Mesh, at: [3]f32, radius: f32) -> int {
	held := make([]f32, len(skeleton.bones), context.temp_allocator)
	for m in meshes {
		if len(m.joints) != len(m.positions) || len(m.weights) != len(m.positions) {
			continue
		}
		for p, v in m.positions {
			share := soft_share(p, at, radius)
			if share <= 0 {
				continue
			}
			for k in 0 ..< 4 {
				if j := int(m.joints[v][k]); j < len(held) {
					held[j] += share * m.weights[v][k]
				}
			}
		}
	}
	best := -1
	for h, i in held {
		if h > 0 && !soft_is(skeleton.bones[i].name) && (best < 0 || h > held[best]) {
			best = i
		}
	}
	return best
}

// The bones the spots become. A spot no skinned bone holds makes none; one
// whose mirror image lies off the model stays alone.
soft_bones :: proc(skeleton: Skeleton, meshes: []Mesh, spots: []Soft_Spot, allocator := context.allocator) -> []Soft_Bone {
	out := make([dynamic]Soft_Bone, allocator)
	if len(skeleton.bones) == 0 || len(spots) == 0 {
		return out[:]
	}
	rig := analyze(skeleton, context.temp_allocator)
	// The plane between the body's two sides, along its left.
	middle := rig.center * linalg.dot(rig.lateral, rig.left)
	add :: proc(out: ^[dynamic]Soft_Bone, skeleton: Skeleton, meshes: []Mesh, name: string, at, normal: [3]f32, radius: f32) -> bool {
		parent := soft_parent(skeleton, meshes, at, radius)
		if parent < 0 {
			return false
		}
		append(out, Soft_Bone{name = name, parent = parent, joint = at - normal * radius * SOFT_DEEP, at = at, radius = radius})
		return true
	}
	for s in spots {
		normal := linalg.normalize0(s.normal)
		if normal == {} || !(s.radius > 0) {
			continue
		}
		off := linalg.dot(s.at, rig.left) - middle
		if s.alone || rig.left == {} {
			_ = add(&out, skeleton, meshes, strings.clone(s.name, allocator), s.at, normal, s.radius)
			continue
		}
		if abs(off) < SOFT_MIDDLE * s.radius {
			// One for both sides lies between them.
			between := linalg.normalize0(normal - linalg.dot(normal, rig.left) * rig.left)
			_ = add(&out, skeleton, meshes, strings.clone(s.name, allocator), s.at - off * rig.left, between != {} ? between : normal, s.radius)
			continue
		}
		over := s.at - 2 * off * rig.left
		over_normal := normal - 2 * linalg.dot(normal, rig.left) * rig.left
		near := max(f32)
		for m in meshes {
			for p in m.positions {
				near = min(near, linalg.length(p - over))
			}
		}
		if near > 0.6 * s.radius {
			_ = add(&out, skeleton, meshes, strings.clone(s.name, allocator), s.at, normal, s.radius)
			continue
		}
		sides := off > 0 ? [2]string{"_l", "_r"} : [2]string{"_r", "_l"}
		_ = add(&out, skeleton, meshes, strings.concatenate({s.name, sides[0]}, allocator), s.at, normal, s.radius)
		_ = add(&out, skeleton, meshes, strings.concatenate({s.name, sides[1]}, allocator), over, over_normal, s.radius)
	}
	return out[:]
}

// The model with soft bones put in after its own, and the ones named in taken
// out. moved says where each of its bones is now, -1 for one taken out, and
// changed which meshes have other skin than before. Nothing of the model given
// is written to; what did not change is shared with it.
soft_apply :: proc(skeleton: Skeleton, meshes: []Mesh, bones: []Soft_Bone, out: []string, allocator := context.allocator) -> (result: Skeleton, skins: []Mesh, moved: []int, changed: []bool) {
	context.allocator = allocator
	count := len(skeleton.bones)
	moved = make([]int, count)
	changed = make([]bool, len(meshes))
	kept := make([dynamic]Bone, 0, count + len(bones))
	gone := make([]bool, count, context.temp_allocator)
	for b, i in skeleton.bones {
		gone[i] = soft_is(b.name) && slice.contains(out, b.name)
		if gone[i] {
			moved[i] = -1
			continue
		}
		moved[i] = len(kept)
		own := b
		// Nothing hangs from a soft bone but what someone hung there by hand:
		// it goes on to what the soft bone hung from.
		for own.parent >= 0 && gone[own.parent] {
			own.rest = model.transform_mul(skeleton.bones[own.parent].rest, own.rest)
			own.parent = skeleton.bones[own.parent].parent
		}
		if own.parent >= 0 {
			own.parent = moved[own.parent]
		}
		append(&kept, own)
	}
	world := make([]Transform, count, context.temp_allocator)
	model.rest_world(skeleton, world)
	near := make([][]bool, len(bones), context.temp_allocator)
	for b, i in bones {
		near[i] = soft_near(skeleton, b.parent)
		append(&kept, Bone{name = strings.clone(b.name), parent = moved[b.parent], rest = {translation = model.transform_point(model.transform_inverse(world[b.parent]), b.joint), rotation = 1, scale = {1, 1, 1}}})
	}
	result = skeleton
	result.bones = kept[:]
	first := len(kept) - len(bones)

	Pull :: struct {
		bone:   int,
		weight: f32,
	}
	skins = make([]Mesh, len(meshes))
	pulls := make([dynamic]Pull, 0, 16, context.temp_allocator)
	for m, at in meshes {
		skins[at] = m
		if len(m.joints) != len(m.positions) || len(m.weights) != len(m.positions) || len(m.positions) == 0 {
			continue
		}
		// Its joints are the model's own: they move with the bones' numbers.
		renumbered := false
		for i in 0 ..< count {
			renumbered ||= moved[i] != i
		}
		joints, weights := m.joints, m.weights
		own := false
		take :: proc(joints: ^[][4]u16, weights: ^[][4]f32, own: ^bool) {
			if !own^ {
				joints^, weights^, own^ = slice.clone(joints^), slice.clone(weights^), true
			}
		}
		if renumbered {
			take(&joints, &weights, &own)
		}
		for p, v in m.positions {
			clear(&pulls)
			sum, lost: f32
			parent := -1
			for k in 0 ..< 4 {
				j, w := int(m.joints[v][k]), m.weights[v][k]
				if w <= 0 || j >= count {
					continue
				}
				if gone[j] {
					lost += w
					parent = skeleton.bones[j].parent
					continue
				}
				sum += w
				append(&pulls, Pull{j, w})
			}
			if sum <= 0 && lost > 0 && parent >= 0 {
				append(&pulls, Pull{parent, 1})
				sum = 1
			}
			if sum <= 0 {
				continue
			}
			for &pull in pulls {
				pull.weight /= sum
			}
			skinned := len(pulls)
			taken: f32
			for b, i in bones {
				share := soft_share(p, b.at, b.radius)
				if share <= 0 {
					continue
				}
				held: f32
				for pull in pulls[:skinned] {
					held += near[i][pull.bone] ? pull.weight : 0
				}
				if share *= held; share > 1e-4 {
					append(&pulls, Pull{first + i, share})
					taken += share
				}
			}
			if taken <= 0 && lost <= 0 {
				if renumbered {
					for k in 0 ..< 4 {
						if j := int(m.joints[v][k]); m.weights[v][k] > 0 && j < count {
							joints[v][k] = u16(moved[j])
						}
					}
				}
				continue
			}
			take(&joints, &weights, &own)
			changed[at] = true
			// Two bones side by side share where they meet.
			if taken > SOFT_MOST {
				for &pull in pulls[skinned:] {
					pull.weight *= SOFT_MOST / taken
				}
				taken = SOFT_MOST
			}
			for &pull in pulls[:skinned] {
				pull.weight *= 1 - taken
				pull.bone = moved[pull.bone]
			}
			slice.sort_by(pulls[:], proc(a, b: Pull) -> bool {
				return a.weight != b.weight ? a.weight > b.weight : a.bone < b.bone
			})
			total: f32
			for pull in pulls[:min(4, len(pulls))] {
				total += pull.weight
			}
			joints[v], weights[v] = {}, {}
			for pull, k in pulls[:min(4, len(pulls))] {
				joints[v][k], weights[v][k] = u16(pull.bone), pull.weight / total
			}
		}
		skins[at].joints, skins[at].weights = joints, weights
	}
	return
}
