package usecases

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

// How wide a cut may be against the length of the limb it takes off.
@(private = "file")
LIMB_STUBBY :: 0.6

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
}

// Whether the model is one that has limbs to cut.
gibs_has_limbs :: proc(session: Gibs_Session) -> bool {
	return len(session.source.skeleton.bones) > 1 && (session.skinned || session.own.joints > 0)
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
	body_of := make([]int, len(skeleton.bones))
	for &b, i in body_of {
		b = -1
		for l, k in limbs {
			if l.bone == i {
				b = k
			}
		}
		if parent := skeleton.bones[i].parent; b < 0 && parent >= 0 {
			b = body_of[parent]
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
		if l.parent < 0 || !limb_wanted(l, level) {
			continue
		}
		name := limb_name(l, skeleton, limbs)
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
			if held < 12 || furthest <= 0 {
				break
			}
			if reach < 0.15 * furthest {
				// An end: on through the middle of its skin.
				to = from + 2 * (sum / f32(held) - from)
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
			// or the headphones around it; a crab's plates have none that does.
			clear(&around)
			for t := 0; t + 2 < len(indices); t += 3 {
				of := shell[indices[t]]
				if mine[of] > 0 && mine[of] < total[of] {
					append(&around, ..indices[t:][:3])
				}
			}
			cut, ok := domain.fracture_limb_slice(points[:], around[:], name, from, to, girth)
			if !ok {
				cut, ok = domain.fracture_limb_slice(points[:], indices[:], name, from, to, girth)
			}
			if ok {
				if l.part == .Limb && cut.reach.x > LIMB_STUBBY * furthest {
					// Wider than it is long, it is a side of the body.
					break
				}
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
	}
	return out[:]
}

// Which bone each point of the session's meshes moves with, by the names s&box
// knows the bones by.
gibs_skin :: proc(session: Gibs_Session, allocator := context.allocator) -> (skin: domain.Fracture_Skin) {
	context.allocator = allocator
	bones := session.source.skeleton.bones
	skin.names, skin.parents = make([]string, len(bones)), make([]int, len(bones))
	for b, i in bones {
		skin.names[i], skin.parents[i] = vmdl.bone_name(b.name), b.parent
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

// "arm_l" for a limb a person has, else the bone's own name.
@(private = "file")
limb_name :: proc(l: Limb, skeleton: domain.Skeleton, limbs: []Limb) -> string {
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

	mapping, _ := retarget_detect(s, skeleton, retarget_presets(s, context.temp_allocator))
	fitted, problem := domain.ragdoll_build(skeleton, source.meshes, mapping, domain.ragdoll_reference_default(), {no_hitboxes = true}, session.unit_meters)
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
		slice.sort(own[:])
		for bone in own {
			append(&limbs, Limb{bone = bone, part = .Limb, parent = -1})
		}
		for &l in limbs {
			for at := skeleton.bones[l.bone].parent; at >= 0 && l.parent < 0; at = skeleton.bones[at].parent {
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
