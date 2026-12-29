package domain

import "core:fmt"
import "core:math/linalg"
import "core:strings"

import "../formats/vmdl"
import "../formats/model"

// Hitboxes changed by hand, the surfaces of a ragdoll's bodies and hitboxes,
// and which body or hitbox is another's on the other side of the character.

// A change to one hitbox. Zero leaves a value as it is.
Ragdoll_Hitbox_Edit :: struct {
	// Factors of the size it had.
	radius_scale: f32,
	length_scale: f32,
	// How far each end moves, in centimetres forward, to the left and up, the
	// character at rest.
	start, end:   [3]f32,
	surface:      string,
	// What game code reads, in place of the tags it had ("" for none).
	tags:         Maybe(string),
	removed:      bool,
}

// Whether an edit changes anything.
ragdoll_hitbox_edited :: proc(e: Ragdoll_Hitbox_Edit) -> bool {
	return e.radius_scale > 0 || e.length_scale > 0 || e.start != {} || e.end != {} || e.surface != "" || e.tags != nil || e.removed
}

// The character's forward, left and up.
Ragdoll_Axes :: [3][3]f32

// Applies an edit to a hitbox on a bone whose rest pose in the model is rest.
ragdoll_edit_hitbox :: proc(h: ^Ragdoll_Hitbox, e: Ragdoll_Hitbox_Edit, axes: Ragdoll_Axes, rest: Transform, unit_meters: f32) {
	radius := e.radius_scale > 0 ? e.radius_scale : 1
	length := e.length_scale > 0 ? e.length_scale : 1
	back := linalg.quaternion_inverse(rest.rotation)
	units := unit_meters > 0 ? 0.01 / unit_meters : 1
	start := model.rotate(back, (axes[0] * e.start.x + axes[1] * e.start.y + axes[2] * e.start.z) * units)
	end := model.rotate(back, (axes[0] * e.end.x + axes[1] * e.end.y + axes[2] * e.end.z) * units)
	mid, half := (h.a + h.b) / 2, (h.b - h.a) / 2
	if h.shape == .Box {
		long := 0
		for k in 1 ..< 3 {
			if half[k] > half[long] {
				long = k
			}
		}
		for k in 0 ..< 3 {
			half[k] *= k == long ? length : radius
		}
		// Its sides stay along the bone's axes: it moves as a whole.
		start = (start + end) / 2
		end = start
	} else {
		half *= length
		h.radius *= radius
	}
	h.a, h.b = mid - half + start, mid + half + end
	if h.shape == .Sphere && h.a != h.b {
		h.shape = .Capsule
	}
	if e.surface != "" {
		h.surface = e.surface
	}
	if tags, given := e.tags.?; given {
		h.tags = tags
	}
}

// A hitbox made by hand on a bone: a capsule around the skin the bone
// carries, else along it to its furthest child.
ragdoll_new_hitbox :: proc(skeleton: Skeleton, meshes: []Mesh, r: Ragdoll, reference: Ragdoll_Reference, bone: int, rest: []Transform, height: f32, allocator := context.allocator) -> (h: Ragdoll_Hitbox) {
	h.bone = bone
	h.name = strings.concatenate({"HB_", skeleton.bones[bone].name}, allocator)
	name := read_name(skeleton.bones[bone].name)
	h.part, h.side = part_of_kind(name.kind), name.side
	if body := ragdoll_body_above(r, skeleton, bone); body >= 0 && (r.bodies[body].bone == bone || h.part == .Other) {
		h.part, h.side = r.bodies[body].part, r.bodies[body].side
	}
	h.tags = reference.tags[h.part][h.side]
	for other in r.hitboxes {
		if other.bone == bone {
			h.tags, h.part, h.side = other.tags, other.part, other.side
		}
		// One list of a model's: an added hitbox goes where the last one is.
		h.set = other.set
	}
	points := make([dynamic][3]f32, context.temp_allocator)
	areas := make([dynamic]f32, context.temp_allocator)
	for m in meshes {
		if len(m.joints) != len(m.positions) || len(m.weights) != len(m.positions) {
			continue
		}
		// By the skin each stands for, as a body is fitted: dense insides (teeth,
		// eyes) count for little.
		area := make([]f32, len(m.positions), context.temp_allocator)
		for t := 0; t + 2 < len(m.indices); t += 3 {
			corners := [3]u32{m.indices[t], m.indices[t + 1], m.indices[t + 2]}
			if int(max(corners[0], corners[1], corners[2])) >= len(area) {
				continue
			}
			size := linalg.length(linalg.cross(m.positions[corners[1]] - m.positions[corners[0]], m.positions[corners[2]] - m.positions[corners[0]]))
			for c in corners {
				area[c] += size
			}
		}
		for p, v in m.positions {
			if area[v] <= 0 {
				continue
			}
			best, most := -1, f32(0)
			for k in 0 ..< 4 {
				if m.weights[v][k] > most {
					best, most = int(m.joints[v][k]), m.weights[v][k]
				}
			}
			if best == bone {
				append(&points, bone_local(rest[bone], p))
				append(&areas, area[v])
			}
		}
	}
	if len(points) >= 8 {
		fitted := Ragdoll_Body{rotation = 1}
		fit_shape(&fitted, points[:], areas[:], {}, RAGDOLL_PERCENTILE, false, height)
		h.a, h.b, h.radius = fitted.a, fitted.b, fitted.radius
		return
	}
	for b, i in skeleton.bones {
		if b.parent == bone {
			if to := bone_local(rest[bone], rest[i].translation); linalg.length(to) > linalg.length(h.b) {
				h.b = to
			}
		}
	}
	h.radius = clamp(linalg.length(h.b) * 0.25, height * 0.01, height * 0.05)
	return
}

// The body on a bone, or on the nearest bone above it that has one; -1 for none.
ragdoll_body_above :: proc(r: Ragdoll, skeleton: Skeleton, bone: int) -> int {
	for at := bone; at >= 0; at = skeleton.bones[at].parent {
		if i := ragdoll_body_of(r, at); i >= 0 {
			return i
		}
	}
	return -1
}

// Gives every hitbox a key of its own: its name, numbered where two have the
// same.
ragdoll_hitbox_keys :: proc(hitboxes: []Ragdoll_Hitbox, allocator := context.allocator) {
	for &h, i in hitboxes {
		h.key = ragdoll_hitbox_key(hitboxes[:i], h.name != "" ? h.name : "hitbox", allocator)
	}
}

// name, or name_2 and on when a hitbox has it already.
ragdoll_hitbox_key :: proc(hitboxes: []Ragdoll_Hitbox, name: string, allocator := context.allocator) -> string {
	key := name
	for n := 2; ; n += 1 {
		taken := false
		for h in hitboxes {
			taken ||= strings.equal_fold(h.key, key)
		}
		if !taken {
			return strings.clone(key, allocator)
		}
		key = fmt.tprintf("%s_%d", name, n)
	}
}

// A model's own hitboxes (ModelDoc nodes in the mesh file's units, scale the
// model's ScaleAndMirror) on the skeleton's bones. missed counts those on a
// bone it lacks.
ragdoll_own_hitboxes :: proc(own: []vmdl.Hitbox, skeleton: Skeleton, scale: f32, allocator := context.allocator) -> (hitboxes: []Ragdoll_Hitbox, missed: int) {
	out := make([dynamic]Ragdoll_Hitbox, 0, len(own), allocator)
	names := make([]string, len(skeleton.bones), context.temp_allocator)
	for b, i in skeleton.bones {
		names[i] = vmdl.bone_name(b.name, context.temp_allocator)
	}
	for o in own {
		bone := -1
		for name, i in names {
			if o.bone == name || o.bone == skeleton.bones[i].name {
				bone = i
				break
			}
		}
		if bone < 0 {
			missed += 1
			continue
		}
		read := read_name(skeleton.bones[bone].name)
		h := Ragdoll_Hitbox {
			bone             = bone,
			name             = strings.clone(o.name, allocator),
			tags             = strings.clone(o.tags, allocator),
			surface          = strings.clone(o.surface, allocator),
			set              = strings.clone(o.set, allocator),
			translation_only = o.translation_only,
			part             = part_of_kind(read.kind),
			side             = read.side,
			a                = o.point0 * scale,
			b                = o.point1 * scale,
			radius           = o.radius * scale,
		}
		switch o.class {
		case .Capsule:
		case .Sphere:
			h.shape, h.b = .Sphere, h.a
		case .Box:
			h.shape = .Box
		}
		append(&out, h)
	}
	ragdoll_hitbox_keys(out[:], allocator)
	return out[:], missed
}

// ---- the other side ------------------------------------------------------------

// How far from its mirrored place, for the character's height, the same part
// on the other side may be, and how near the middle a part is on neither side.
@(private = "file")
TWIN_NEAR :: 0.05
@(private = "file")
TWIN_MIDDLE :: 0.01

// Finds each body's and hitbox's counterpart on the other side, by place: the
// nearest to where it would be mirrored, when each is the other's nearest.
ragdoll_find_twins :: proc(r: ^Ragdoll, rig: Rig) {
	mirrored :: proc(rig: Rig, p: [3]f32) -> [3]f32 {
		return p - rig.lateral * (2 * (linalg.dot(p, rig.lateral) - rig.center))
	}
	pair :: proc(rig: Rig, middles: [][3]f32, twins: []int) {
		nearest := make([]int, len(middles), context.temp_allocator)
		for p, i in middles {
			nearest[i] = -1
			if abs(linalg.dot(p, rig.lateral) - rig.center) < TWIN_MIDDLE * rig.height {
				continue
			}
			to, best := mirrored(rig, p), TWIN_NEAR * rig.height
			for q, j in middles {
				if d := linalg.length(q - to); j != i && d < best {
					nearest[i], best = j, d
				}
			}
		}
		for j, i in nearest {
			twins[i] = j >= 0 && nearest[j] == i ? j : -1
		}
	}
	twins := make([]int, max(len(r.bodies), len(r.hitboxes)), context.temp_allocator)
	middles := make([][3]f32, len(r.bodies), context.temp_allocator)
	for b, i in r.bodies {
		middles[i] = ragdoll_point(rig.world[b.bone], b.shape == .Box ? b.center : (b.a + b.b) / 2)
	}
	pair(rig, middles, twins)
	for &b, i in r.bodies {
		b.twin = twins[i]
	}
	middles = make([][3]f32, len(r.hitboxes), context.temp_allocator)
	for h, i in r.hitboxes {
		middles[i] = ragdoll_point(rig.world[h.bone], (h.a + h.b) / 2)
	}
	pair(rig, middles, twins)
	for &h, i in r.hitboxes {
		h.twin = ""
		if twins[i] < 0 {
			continue
		}
		o := r.hitboxes[twins[i]]
		h.twin = o.key
		start := mirrored(rig, ragdoll_point(rig.world[h.bone], h.a))
		h.twin_turned = linalg.length(start - ragdoll_point(rig.world[o.bone], o.b)) < linalg.length(start - ragdoll_point(rig.world[o.bone], o.a))
	}
}

// What an edit is on the other side: its moves mirrored, its ends swapped
// where the counterpart's run the other way. The tags stay the counterpart's:
// they say which side it is on.
ragdoll_mirror_edit :: proc(e: Ragdoll_Hitbox_Edit, turned: bool, keep: Ragdoll_Hitbox_Edit) -> (out: Ragdoll_Hitbox_Edit) {
	out = e
	out.start.y, out.end.y = -e.start.y, -e.end.y
	if turned {
		out.start, out.end = out.end, out.start
	}
	out.tags = keep.tags
	// One taken out alone stays out.
	out.removed ||= keep.removed
	return
}
