package usecases

import "core:fmt"
import "core:math/linalg"
import "core:slice"
import "core:strings"

import "../domain"
import "../formats/model"
import "../formats/vmdl"

// Where a character comes apart: a cut at each joint of its ragdoll. A model
// with a ragdoll of its own is cut where that one bends; another is cut where
// Toolgun would put one.

// How finely: the limbs whole; each cut once more in its middle; at every
// joint.
GIBS_LIMB_LEVELS :: 3

// How wide a cut may be against the length of the limb it takes off, and one
// that is known to be a limb but has no narrow place.
@(private = "file")
LIMB_STUBBY :: 0.6
@(private = "file")
LIMB_STUBBIEST :: 1.1

// A body of the ragdoll as the cuts need it, parents first.
@(private = "file")
Limb :: struct {
	bone:   int,
	part:   domain.Ragdoll_Part,
	side:   domain.Side,
	parent: int,
	// How far from the trunk: 0 for the trunk itself.
	depth:  int,
	// The deepest body that hangs from it, counted as depth is.
	deepest: int,
	// The head hangs from it: a neck.
	neck:    bool,
	// The named limb it is on, -1 for none, and which of its bodies it is.
	named:   int,
	place:   int,
}

// Whether the model is one that has limbs to cut.
gibs_has_limbs :: proc(session: Gibs_Session) -> bool {
	return len(session.source.skeleton.bones) > 1 && (session.skinned || session.own.joints > 0)
}

// Which of session.named a cut takes something off: the one its bone is on, or,
// for a cut drawn by hand that names none, the one it goes through. -1 is the
// body.
gibs_limb_of_cut :: proc(session: Gibs_Session, cut: domain.Fracture_Slice) -> int {
	bones := session.source.skeleton.bones
	if cut.bone != "" {
		for b, i in bones {
			if vmdl.bone_name(b.name, context.temp_allocator) == cut.bone {
				return domain.limb_of_bone(session.named, i)
			}
		}
	}
	rest := gibs_rest_points(session)
	parents := domain.limb_parents(session.source.skeleton, session.named)
	best, nearest := -1, max(f32)
	for p, i in parents {
		from := p >= 0 ? rest[p] : rest[i]
		if d := domain.ragdoll_segment_distance(cut.at, from, rest[i]); d < nearest {
			best, nearest = p >= 0 ? p : i, d
		}
	}
	return best >= 0 ? domain.limb_of_bone(session.named, best) : -1
}

// The joints' cuts, from the trunk outwards; none when nothing bends.
gibs_limb_slices :: proc(s: Services, session: Gibs_Session, level: int, allocator := context.allocator) -> []domain.Fracture_Slice {
	out := make([dynamic]domain.Fracture_Slice, allocator)
	if level <= 0 || !gibs_has_limbs(session) {
		return out[:]
	}
	context.allocator = context.temp_allocator
	source := session.source
	skeleton := source.skeleton
	limbs := limbs_of(s, session)
	if len(limbs) < 2 {
		return out[:]
	}

	// The skin in inches as the cutter has it, and each point's strongest bone.
	points := make([dynamic][3]f32)
	indices := make([dynamic]u32)
	strongest := make([dynamic]i32)
	skin := gibs_skin(session)
	for m, i in session.whole {
		if skin.strongest[i] == nil {
			continue
		}
		base := u32(len(points))
		for p in m.positions {
			append(&points, p * session.inches)
		}
		append(&strongest, ..skin.strongest[i])
		for i in m.indices {
			append(&indices, base + i)
		}
	}
	if len(points) == 0 {
		return out[:]
	}
	rest := gibs_rest_points(session)
	shell, shells := domain.fracture_shells(points[:], indices[:])
	around := make([dynamic]u32)
	total, mine := make([]int, shells), make([]int, shells)

	// The body each bone's skin moves with.
	parents := domain.limb_parents(skeleton, session.named)
	body_of := make([]int, len(skeleton.bones))
	for &b, i in body_of {
		b = -1
		for at := i; at >= 0 && b < 0; at = parents[at] {
			for l, k in limbs {
				if l.bone == at {
					b = k
				}
			}
		}
	}
	under :: proc(limbs: []Limb, body, of: int) -> bool {
		for at := body; at >= 0; at = limbs[at].parent {
			if at == of {
				return true
			}
		}
		return false
	}

	for l, k in limbs {
		if l.parent < 0 && l.named < 0 || !limb_wanted(l, level) {
			continue
		}
		// The best of the places that are too wide, used when there is no other.
		wide: domain.Fracture_Slice
		wide_bone, put := -1, false
		name := limb_name(l, skeleton, limbs, session.named)
		trunk := l.part == .Chest || l.part == .Spine
		// An animal's upper arm lies in its body: then the leg is cut where it
		// comes out, one joint on.
		for at := k; at >= 0; {
			from := rest[limbs[at].bone]
			// Its far end: the joint its limb goes on at, else its skin's.
			to, reach, next := from, f32(0), -1
			for c, i in limbs {
				// The trunk goes on to the head, not out along an arm.
				if c.parent == at && (trunk ? c.side == .None : c.deepest == l.deepest) {
					if d := linalg.length(rest[c.bone] - from); d > reach {
						to, reach, next = rest[c.bone], d, i
					}
				}
			}
			furthest: f32
			sum: [3]f32
			held := 0
			slice.zero(total)
			slice.zero(mine)
			for p, v in points {
				total[shell[v]] += 1
				if strongest[v] < 0 || !under(limbs, body_of[strongest[v]], at) {
					continue
				}
				held += 1
				mine[shell[v]] += 1
				sum += p
				furthest = max(furthest, linalg.length(p - from))
			}
			if held < (l.named >= 0 ? 4 : 12) || furthest <= 0 {
				break
			}
			if reach < 0.15 * furthest {
				// An end: on through the middle of its skin.
				to = from + 2 * (sum / f32(held) - from)
			}
			cut: domain.Fracture_Slice
			ok := false
			if l.parent >= 0 && l.named >= 0 && session.named[l.named].kind == .Head {
				// A crest or a beak pulls the middle of a head's skin to one side
				// of the way its neck comes: then it is cut across the neck, where
				// that is thinnest below the skull.
				neck := rest[limbs[l.parent].bone]
				if linalg.dot(linalg.normalize0(to - from), linalg.normalize0(from - neck)) < .5 {
					cut, ok = domain.fracture_limb_slice(points[:], indices[:], name, (neck + from) / 2, from, 0, loose = true)
					// Without a neck that is thinner than it, it is the body.
					ok &&= cut.reach.x < LIMB_STUBBY * furthest && cut.reach.x < .5 * linalg.length(from - neck)
				}
			}
			// How thick it is past its joint, but for the widest few points.
			way := linalg.normalize0(to - from)
			apart := make([dynamic]f32)
			for p, v in points {
				if strongest[v] < 0 || body_of[strongest[v]] != at {
					continue
				}
				q := p - from
				along := linalg.dot(q, way)
				if along > 0.25 * linalg.length(to - from) {
					append(&apart, linalg.length(q - way * along))
				}
			}
			girth: f32
			if len(apart) >= 12 {
				slice.sort(apart[:])
				girth = 1.15 * apart[len(apart) * 9 / 10]
			}
			// Measured on the skin that goes on over the joint, not on the hair
			// or the headphones around it; armour plates have none that does.
			clear(&around)
			for t := 0; t + 2 < len(indices); t += 3 {
				of := shell[indices[t]]
				if mine[of] > 0 && mine[of] < total[of] {
					append(&around, ..indices[t:][:3])
				}
			}
			if !ok {
				cut, ok = domain.fracture_limb_slice(points[:], around[:], name, from, to, girth)
			}
			if !ok {
				cut, ok = domain.fracture_limb_slice(points[:], indices[:], name, from, to, girth)
			}
			if !ok && l.named >= 0 && at == k && len(around) == 0 {
				// It touches nothing with its skin, as a head on a bare neck
				// does: it comes off whole, before where it begins.
				dir := linalg.normalize0(l.parent >= 0 ? from - rest[limbs[l.parent].bone] : to - from)
				near := max(f32)
				for p, v in points {
					if strongest[v] >= 0 && under(limbs, body_of[strongest[v]], at) {
						near = min(near, linalg.dot(p - from, dir))
					}
				}
				if dir != {} {
					along := linalg.normalize(abs(dir.z) < .9 ? linalg.cross(dir, [3]f32{0, 0, 1}) : linalg.cross(dir, [3]f32{1, 0, 0}))
					cut, ok = {name = name, at = from + dir * (near - .01 * furthest), normal = dir, along = along, reach = .5 * furthest}, true
				}
			}
			if !ok && l.named >= 0 && !trunk {
				// Along the limb, or the way it is come to.
				ways := [2][3]f32{to, from}
				if l.parent >= 0 {
					ways[1] += from - rest[limbs[l.parent].bone]
				}
				for end in ways {
					if other, found := domain.fracture_limb_slice(points[:], indices[:], name, from, end, 0, loose = true); found && other.reach.x < LIMB_STUBBIEST * furthest && (wide_bone < 0 || other.reach.x < wide.reach.x) {
						wide, wide_bone = other, limbs[at].bone
					}
				}
			}
			if ok && l.part == .Limb && l.named >= 0 && cut.reach.x > LIMB_STUBBY * furthest {
				// Through the body the limb begins in: on to its next joint.
				if cut.reach.x < LIMB_STUBBIEST * furthest && (wide_bone < 0 || cut.reach.x < wide.reach.x) {
					wide, wide_bone = cut, limbs[at].bone
				}
				ok = false
			}
			if ok {
				if l.part == .Limb && l.named < 0 && cut.reach.x > LIMB_STUBBY * furthest {
					// Wider than it is long, it is a side of the body.
					break
				}
				put = true
				same := false
				for other in out {
					same ||= linalg.length(other.at - cut.at) < 0.25 * cut.reach.x
				}
				if !same {
					cut.name = strings.clone(name, allocator)
					cut.bone = vmdl.bone_name(skeleton.bones[limbs[at].bone].name, allocator)
					append(&out, cut)
				}
				break
			}
			at = trunk ? -1 : next
		}
		if !put && wide_bone >= 0 {
			wide.name = strings.clone(name, allocator)
			wide.bone = vmdl.bone_name(skeleton.bones[wide_bone].name, allocator)
			append(&out, wide)
		}
	}
	return out[:]
}

// Which bone each point of the session's meshes moves with, by the names s&box
// knows the bones by.
gibs_skin :: proc(session: Gibs_Session, allocator := context.allocator) -> (skin: domain.Fracture_Skin) {
	context.allocator = allocator
	bones := session.source.skeleton.bones
	skin.names, skin.parents = make([]string, len(bones)), make([]int, len(bones))
	parents := domain.limb_parents(session.source.skeleton, session.named, context.temp_allocator)
	for b, i in bones {
		skin.names[i], skin.parents[i] = vmdl.bone_name(b.name), parents[i]
	}
	skin.strongest = make([][]i32, len(session.whole))
	for m, i in session.whole {
		if len(m.joints) != len(m.positions) || len(m.weights) != len(m.positions) || len(bones) == 0 {
			continue
		}
		skin.strongest[i] = make([]i32, len(m.positions))
		for &best, v in skin.strongest[i] {
			best = -1
			weight: f32
			for k in 0 ..< 4 {
				if j := int(m.joints[v][k]); m.weights[v][k] > weight && j < len(bones) {
					best, weight = i32(j), m.weights[v][k]
				}
			}
		}
	}
	return
}

// Each bone's place at rest, inches, in the space the cutter has the meshes.
gibs_rest_points :: proc(session: Gibs_Session, allocator := context.temp_allocator) -> [][3]f32 {
	source := session.source
	world := make([]domain.Transform, len(source.skeleton.bones), context.temp_allocator)
	model.rest_world(source.skeleton, world)
	points := make([][3]f32, len(world), allocator)
	for w, i in world {
		points[i] = w.translation
	}
	// The way the skinned mesh is turned as the model is compiled.
	index := 0
	for m, i in source.meshes {
		if len(m.joints) > 0 {
			index = i
			break
		}
	}
	turned := lod_engine_mesh(source, index, {positions = points}, false, context.temp_allocator)
	for p, i in turned.positions {
		points[i] = p * session.inches
	}
	return points
}

@(private = "file")
limb_wanted :: proc(l: Limb, level: int) -> bool {
	if l.named >= 0 && l.place == 0 {
		return true
	}
	#partial switch l.part {
	case .Pelvis, .Clavicle:
		return false
	case .Head, .Upper_Arm, .Thigh:
		return true
	case .Neck:
		return false
	case .Forearm, .Calf, .Chest, .Spine:
		// One cut through the waist: at the chest, or at the spine under it.
		return level >= 2 && (l.part != .Spine || l.deepest == l.depth)
	case .Hand, .Foot:
		return level >= 3
	}
	if l.depth <= 0 {
		return false
	}
	switch level {
	case 1:
		// A neck comes off with its head.
		return l.depth == 1 && !l.neck
	case 2:
		return l.depth == 1 || l.deepest >= 3 && l.depth == (l.deepest + 2) / 2
	}
	return true
}

// "arm_l" for a limb a person has, which games take off by that name; else the
// limb's own, or the bone's. What the user calls it goes before all.
@(private = "file")
limb_name :: proc(l: Limb, skeleton: domain.Skeleton, limbs: []Limb, named: []domain.Named_Limb) -> string {
	if l.named >= 0 && (named[l.named].said || l.part == .Limb || l.part == .Tail) {
		name := named[l.named].name
		return l.place > 0 ? fmt.tprintf("%s %d", name, l.place + 1) : name
	}
	name := ""
	#partial switch l.part {
	case .Head:
		return "head"
	case .Chest, .Spine:
		name = "chest"
	case .Upper_Arm:
		name = "arm"
	case .Forearm:
		name = "forearm"
	case .Hand:
		name = "hand"
	case .Thigh:
		name = "leg"
	case .Calf:
		name = "shin"
	case .Foot:
		name = "foot"
	case:
		return vmdl.bone_name(skeleton.bones[l.bone].name, context.temp_allocator)
	}
	// Two on one side (a horse's legs) go by their bones.
	for other in limbs {
		if other.bone != l.bone && other.part == l.part && other.side == l.side && other.depth == l.depth {
			return vmdl.bone_name(skeleton.bones[l.bone].name, context.temp_allocator)
		}
	}
	switch l.side {
	case .Left:
		return strings.concatenate({name, "_l"}, context.temp_allocator)
	case .Right:
		return strings.concatenate({name, "_r"}, context.temp_allocator)
	case .None:
	}
	return name
}

@(private = "file")
limbs_of :: proc(s: Services, session: Gibs_Session) -> []Limb {
	source := session.source
	skeleton := source.skeleton
	limbs := make([dynamic]Limb)

	fitted, problem := domain.ragdoll_build(skeleton, source.meshes, session.mapping, domain.ragdoll_reference_default(), {no_hitboxes = true, limbs = session.named}, session.unit_meters)
	parents := domain.limb_parents(skeleton, session.named)
	own := make([dynamic]int)
	if session.own.joints > 0 {
		for shape in source.physics.shapes {
			for b, i in skeleton.bones {
				if shape.bone != "" && strings.equal_fold(vmdl.bone_name(b.name, context.temp_allocator), vmdl.bone_name(shape.bone, context.temp_allocator)) && !slice.contains(own[:], i) {
					append(&own, i)
				}
			}
		}
	}
	switch {
	case problem == "" && fitted.humanoid:
		// A person's parts have names whatever ragdoll the model has.
		for b in fitted.bodies {
			append(&limbs, Limb{bone = b.bone, part = b.part, side = b.side, parent = b.parent})
		}
	case len(own) > 1:
		// Each limb is cut where it begins, whether the ragdoll bends there or
		// not.
		for limb in session.named {
			if !slice.contains(own[:], limb.chain[0]) {
				append(&own, limb.chain[0])
			}
		}
		depth := make([]int, len(own))
		for bone, i in own {
			for at := parents[bone]; at >= 0; at = parents[at] {
				depth[i] += 1
			}
		}
		// Parents first.
		for i in 1 ..< len(own) {
			for k := i; k > 0 && (depth[k] < depth[k - 1] || depth[k] == depth[k - 1] && own[k] < own[k - 1]); k -= 1 {
				own[k], own[k - 1] = own[k - 1], own[k]
				depth[k], depth[k - 1] = depth[k - 1], depth[k]
			}
		}
		for bone in own {
			append(&limbs, Limb{bone = bone, part = .Limb, parent = -1})
		}
		for &l in limbs {
			for at := parents[l.bone]; at >= 0 && l.parent < 0; at = parents[at] {
				for other, k in limbs {
					if other.bone == at {
						l.parent = k
					}
				}
			}
		}
	case problem == "":
		for b in fitted.bodies {
			part := b.part
			if part != .Head {
				part = .Limb
			}
			append(&limbs, Limb{bone = b.bone, part = part, side = b.side, parent = b.parent})
		}
	}

	for &l in limbs {
		l.named = domain.limb_of_bone(session.named, l.bone)
		if l.parent >= 0 && l.named >= 0 && limbs[l.parent].named == l.named {
			l.place = limbs[l.parent].place + 1
		}
	}
	if len(session.named) > 0 && !(problem == "" && fitted.humanoid) {
		// What is on no limb is the body.
		for &l in limbs {
			if l.named >= 0 {
				l.depth = l.parent >= 0 ? limbs[l.parent].depth + 1 : 1
			}
			l.deepest = l.depth
		}
		for i := len(limbs) - 1; i >= 0; i -= 1 {
			if p := limbs[i].parent; p >= 0 && limbs[i].named >= 0 && limbs[p].named == limbs[i].named {
				limbs[p].deepest = max(limbs[p].deepest, limbs[i].deepest)
			}
		}
		return limbs[:]
	}

	// The trunk: the body the others hang from, on along the only body that
	// hangs from it while there is one, and along a spine to where the front
	// legs and the neck part.
	children, tall, long := make([]int, len(limbs)), make([]int, len(limbs)), make([]int, len(limbs))
	forks := make([]bool, len(limbs))
	for i := len(limbs) - 1; i >= 0; i -= 1 {
		forks[i] ||= long[i] >= 2
		if p := limbs[i].parent; p >= 0 {
			children[p] += 1
			tall[p] = max(tall[p], tall[i] + 1)
			long[p] += tall[i] >= 1 ? 1 : 0
			forks[p] ||= forks[i]
		}
	}
	for &l, i in limbs {
		if l.parent >= 0 {
			up := limbs[l.parent]
			trunk := up.depth == 0 && (children[l.parent] == 1 || forks[i])
			l.depth = trunk ? 0 : up.depth + 1
		}
		l.deepest = l.depth
	}
	for i := len(limbs) - 1; i >= 0; i -= 1 {
		if p := limbs[i].parent; p >= 0 {
			limbs[p].deepest = max(limbs[p].deepest, limbs[i].deepest)
			limbs[p].neck ||= limbs[i].neck || limbs[i].part == .Head
		}
	}
	return limbs[:]
}
