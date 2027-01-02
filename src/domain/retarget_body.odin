package domain

import "core:math"
import "core:math/linalg"
import "core:slice"

import "../formats/model"

// A character's collision body for steps 3-5 and the final check, fitted to
// its skinned mesh: the parts (the trunk, and each limb the options count as
// a body), a segment per chain bone whose surface is measured all around it,
// the proxy spheres and the ray-cast sensors (MeshRet), and a sample of the
// skinned vertices of each part.
//
// A segment runs from its bone to the next bone of its chain (past a chain's
// end, as far as the bone's vertices reach). Its surface is a radius from the
// axis in SEGMENT_ALONG rings of SEGMENT_AROUND sectors, each the given
// percentile of the vertices' distances there, so a flat chest or a hand is
// not a round tube. A point is inside a part when it is inside any of its
// segments (a sphere cap past either end). The same layout of spheres and
// sensors is built on any rig of a body plan: by arc length along each part's
// chain, so source and target pair up part by part.

SEGMENT_ALONG :: 4
SEGMENT_AROUND :: 8
SEGMENT_CELLS :: SEGMENT_ALONG * SEGMENT_AROUND
// A segment's samples fall in at most this many clusters: a quarter of the
// turn in each ring.
SEGMENT_CLUSTERS :: SEGMENT_ALONG * 4
#assert(SEGMENT_AROUND == 8, "cell_of splits the turn in eighths")

// MeshRet's fixed grid: rays at this many stations along a carrier, this many
// directions around it.
SENSOR_ALONG :: 4
SENSOR_AROUND :: 4
SENSOR_GRID :: SENSOR_ALONG * SENSOR_AROUND

// The part of a bone or vertex that is no body (hair, a strap, a skirt).
PART_NONE :: -1
// A penetration of the ground, in place of a part.
PART_GROUND :: -2

// How a body is fitted. Lengths are fractions of the body's height.
Body_Options :: struct {
	// The limbs that are bodies; other limbs (hair, straps) are ignored.
	limbs:             bit_set[Limb_Role],
	// Proxy spheres: the trunk's, and the total, the limbs sharing the rest
	// (at most max_limb_spheres each, at least 2).
	trunk_spheres:     int,
	sphere_budget:     int,
	max_limb_spheres:  int,
	// Sensor carriers along the trunk and along each limb (MeshRet's bones:
	// 6 + 4 x 3 = 18 for a humanoid, 288 sensors).
	trunk_carriers:    int,
	limb_carriers:     int,
	// How far a sensor ray reaches for the mesh.
	sensor_reach:      f32,
	// 0..1: the percentile of the vertex distances that is a cell's surface.
	radius_percentile: f32,
	// A vertex belongs to a part when at least this much of its weight does.
	min_part_weight:   f32,
	// Vertices this close to where a limb joins the body (an arm's shoulder
	// joint past its clavicle, a leg's hip) are not tested against it: the
	// shoulder and groin fold there (a leg's 1.3 times as far: a thigh raised
	// high folds into the belly).
	attach_margin:     f32,
	// Vertices sampled per limb, and for the trunk (head and torso), for the
	// solves and the check.
	samples_per_part:  int,
	trunk_samples:     int,
}

DEFAULT_BODY :: Body_Options {
	limbs             = {.Leg, .Arm, .Wing, .Tail},
	trunk_spheres     = 8,
	sphere_budget     = 40,
	max_limb_spheres  = 8,
	trunk_carriers    = 6,
	limb_carriers     = 3,
	sensor_reach      = 0.25,
	radius_percentile = 0.4,
	min_part_weight   = 0.8,
	attach_margin     = 0.1,
	samples_per_part  = 512,
	trunk_samples     = 1024,
}

Body_Segment :: struct {
	bone:   int,
	part:   int,
	// Index of bone in its part's solver chain.
	link:   int,
	// The axis's end in bone-local rest space; it starts at the bone.
	axis:   [3]f32,
	// Bone-local unit vectors across the axis: sector 0's and sector 1/4's.
	across: [2][3]f32,
	// Distance of the surface from the axis, ring by ring.
	radii:  [SEGMENT_CELLS]f32,
	// Half the axis plus the largest radius: a bounding sphere about the middle.
	bound:  f32,
	// Its samples (into the body's sample arrays), and how far from its
	// middle they reach at rest (bone-local units, with room to stretch).
	first_sample, sample_count: int,
	sample_bound: f32,
	// Its samples' clusters (into the body's clusters): neighbouring samples,
	// a part of the surface each, tested whole against another segment
	// before any of their samples are.
	first_cluster, cluster_count: int,
	// The largest radius of any cell.
	largest:      f32,
	// A limb's link before the joint where it leaves the body (an arm's
	// clavicle): its flesh is the trunk's shoulder, so it and the trunk are
	// never tested against each other.
	girdle:       bool,
	// For a leg's thigh, the trunk segment it hangs from (-1 otherwise): the
	// two fold into each other at the groin, so they are not tested.
	crease:       i32,
}

// A point carried by a bone, in its rest-local space.
Body_Point :: struct {
	bone:   int,
	part:   int,
	local:  [3]f32,
	// 0..1 along the part's chain, by length.
	along:  f32,
	radius: f32,
}

// A sensor slot of the grid: its ray, and the point it hit (hit false when it
// missed, or when the rig has no mesh).
Body_Sensor :: struct {
	using point: Body_Point,
	station:     [3]f32,
	direction:   [3]f32,
	distance:    f32,
	hit:         bool,
}

// A part's solver chain: the chain bones in order, then a virtual tip past the
// last one (tip, bone-local to the last bone).
Body_Chain :: struct {
	bones:    []int,
	tip:      [3]f32,
	// The slot (limbs) and role, to pair parts between rigs.
	slot:     string,
	role:     Limb_Role,
	// Where the limb joins the body (rest, model space), and the link there.
	attach:   [3]f32,
	attach_link: int,
	// The contact bone of a leg, -1 otherwise.
	contact:  int,
	rule:     Contact_Rule,
	// Into spheres and sensors.
	first_sphere, sphere_count: int,
	first_sensor, sensor_count: int,
	first_segment, segment_count: int,
}

Contact_Body :: struct {
	skeleton:     Skeleton,
	height:       f32,
	up:           [3]f32,
	forward:      [3]f32,
	left:         [3]f32,
	// The ground's height along up (the lowest rest vertex).
	ground:       f32,
	// The trunk's first bone, whose turn is the body's, and its model-space
	// rotation in the pose the profile's axes were read in.
	root:         int,
	root_rest:    quaternion128,
	has_mesh:     bool,
	// Part 0 is the trunk, part 1+k the k-th limb that is a body.
	parts:        []Body_Chain,
	bone_part:    []i32,
	// The segment a bone's vertices lie on (its nearest chain ancestor's), -1.
	bone_segment: []i32,
	rest:         []Transform,
	rest_inverse: []Transform,
	segments:     []Body_Segment,
	spheres:      []Body_Point,
	sensors:      []Body_Sensor,
	// Sampled skinned vertices, structure of arrays.
	sample_rest:    [][3]f32,
	sample_joints:  [][4]u16,
	sample_weights: [][4]f32,
	sample_part:    []i32,
	sample_bone:    []i32,
	// Bit p set: the sample is never tested against part p (it lies inside it
	// at rest, or by where the limb joins). Parts past 63 are always tested.
	sample_skip:    []u64,
	// Each cluster's first sample; one more than there are clusters, the
	// last the sample count.
	cluster_first:  []i32,
	// The bones each cluster's samples are skinned to: cluster c's are
	// cluster_bones[cluster_bone_first[c]:cluster_bone_first[c + 1]]. While
	// none of them moves, its skinned samples stand.
	cluster_bone_first: []i32,
	cluster_bones:      []i32,
}

// The spheres each limb gets for a profile under options.
limb_sphere_count :: proc(profile: Body_Profile, options: Body_Options) -> int {
	n := 0
	for limb in profile.limbs {
		if limb.role in options.limbs {
			n += 1
		}
	}
	if n == 0 {
		return 0
	}
	return clamp(int(f32(options.sphere_budget - options.trunk_spheres) / f32(n) + 0.5), 2, max(options.max_limb_spheres, 2))
}

// Fits a body to skeleton's meshes (none: radii from the profile's spheres,
// sensors missing until body_borrow fills them). Spheres per limb come from
// limb_spheres, the same on both rigs of a retarget.
contact_body :: proc(skeleton: Skeleton, profile: Body_Profile, meshes: []Mesh, options: Body_Options, limb_spheres: int, allocator := context.allocator) -> (body: Contact_Body) {
	context.allocator = allocator
	n := len(skeleton.bones)
	body.skeleton = skeleton
	body.height = max(profile.height, 1e-6)
	body.up = profile.up
	body.forward = profile.forward
	body.left = profile.left
	body.rest = make([]Transform, n)
	body.rest_inverse = make([]Transform, n)
	model.rest_world(skeleton, body.rest)
	for t, i in body.rest {
		body.rest_inverse[i] = model.transform_inverse(t)
	}
	body.bone_part = make([]i32, n)
	body.bone_segment = make([]i32, n)
	if n == 0 || len(profile.trunk) == 0 {
		return
	}
	body.root = profile.trunk[0].bones[0]
	body.root_rest = body.rest[body.root].rotation

	// Parts and their chains.
	parts := make([dynamic]Body_Chain)
	trunk_bones := make([dynamic]int)
	for chain in profile.trunk {
		append(&trunk_bones, ..chain.bones)
	}
	append(&parts, Body_Chain{bones = trunk_bones[:], contact = -1, role = .Other, slot = "trunk"})
	limb_root := make(map[int]i32, 16, context.temp_allocator)
	ignored := make(map[int]bool, 16, context.temp_allocator)
	for limb in profile.limbs {
		if len(limb.chain.bones) == 0 {
			continue
		}
		if limb.role not_in options.limbs {
			ignored[limb.chain.bones[0]] = true
			continue
		}
		limb_root[limb.chain.bones[0]] = i32(len(parts))
		// An arm with a clavicle joins the body at its shoulder joint.
		attach := 0
		if limb.role == .Arm && len(limb.chain.bones) >= 4 {
			attach = 1
		}
		append(&parts, Body_Chain{bones = slice.clone(limb.chain.bones), slot = limb.slot, role = limb.role, contact = limb.contact_bone, rule = limb.contact, attach = body.rest[limb.chain.bones[attach]].translation, attach_link = attach})
	}
	body.parts = parts[:]
	for bone, i in skeleton.bones {
		if p, ok := limb_root[i]; ok {
			body.bone_part[i] = p
		} else if ignored[i] {
			body.bone_part[i] = PART_NONE
		} else {
			body.bone_part[i] = bone.parent >= 0 ? body.bone_part[bone.parent] : 0
		}
	}

	// Vertices that belong to a part, with their strongest bone.
	Vertex :: struct {
		position: [3]f32,
		joints:   [4]u16,
		weights:  [4]f32,
		part:     i32,
		bone:     i32,
	}
	vertices := make([dynamic]Vertex, context.temp_allocator)
	ground := max(f32)
	for mesh in meshes {
		if len(mesh.joints) != len(mesh.positions) || len(mesh.weights) != len(mesh.positions) {
			continue
		}
		for p, v in mesh.positions {
			joints, weights := mesh.joints[v], mesh.weights[v]
			strongest: i32 = -1
			best: f32
			total: f32
			for k in 0 ..< 4 {
				j := int(joints[k])
				if weights[k] <= 0 || j >= n {
					continue
				}
				total += weights[k]
				if weights[k] > best {
					best, strongest = weights[k], i32(j)
				}
			}
			if strongest < 0 || total <= 0 {
				continue
			}
			part := body.bone_part[strongest]
			if part == PART_NONE {
				continue
			}
			own: f32
			for k in 0 ..< 4 {
				j := int(joints[k])
				if weights[k] > 0 && j < n && body.bone_part[j] == part {
					own += weights[k]
				}
			}
			ground = min(ground, linalg.dot(p, body.up))
			if own < options.min_part_weight * total {
				continue
			}
			append(&vertices, Vertex{p, joints, weights / total, part, strongest})
		}
	}
	body.has_mesh = len(vertices) > 0
	if !body.has_mesh {
		ground = max(f32)
		for t in body.rest {
			ground = min(ground, linalg.dot(t.translation, body.up))
		}
	}
	body.ground = ground

	// Segments, one per chain bone.
	segments := make([dynamic]Body_Segment)
	for i in 0 ..< n {
		body.bone_segment[i] = -1
	}
	for &chain, p in body.parts {
		chain.first_segment = len(segments)
		for b, k in chain.bones {
			seg := Body_Segment{bone = b, part = p, link = k, girdle = p > 0 && k < chain.attach_link}
			if k + 1 < len(chain.bones) {
				seg.axis = model.transform_point(body.rest_inverse[b], body.rest[chain.bones[k + 1]].translation)
			}
			body.bone_segment[b] = i32(len(segments))
			append(&segments, seg)
		}
		chain.segment_count = len(segments) - chain.first_segment
	}
	// Bones off the chains lie on their nearest chain ancestor's segment.
	for bone, i in skeleton.bones {
		if body.bone_segment[i] < 0 && bone.parent >= 0 && body.bone_part[i] == body.bone_part[bone.parent] {
			body.bone_segment[i] = body.bone_segment[bone.parent]
		}
	}
	for &chain in body.parts {
		for s in chain.first_segment ..< chain.first_segment + chain.segment_count {
			segments[s].crease = -1
		}
		parent := skeleton.bones[chain.bones[0]].parent
		if chain.role == .Leg && parent >= 0 && body.bone_part[parent] == 0 {
			segments[chain.first_segment + chain.attach_link].crease = body.bone_segment[parent]
		}
	}
	// A chain's last segment reaches as far as its vertices, along the bone.
	reach := make([]f32, len(segments), context.temp_allocator)
	for &chain in body.parts {
		last := chain.first_segment + chain.segment_count - 1
		b := chain.bones[len(chain.bones) - 1]
		direction := body.up
		if len(chain.bones) > 1 {
			direction = body.rest[b].translation - body.rest[chain.bones[len(chain.bones) - 2]].translation
		} else if parent := skeleton.bones[b].parent; parent >= 0 && body.bone_part[b] != 0 {
			direction = body.rest[b].translation - body.rest[parent].translation
		}
		local := unit_or(model.rotate(conj(body.rest[b].rotation), direction), {0, 1, 0})
		segments[last].axis = local
	}
	for v in vertices {
		s := body.bone_segment[v.bone]
		if s < 0 {
			continue
		}
		seg := &segments[s]
		if seg.link + 1 < len(body.parts[seg.part].bones) {
			continue
		}
		local := model.transform_point(body.rest_inverse[seg.bone], v.position)
		reach[s] = max(reach[s], linalg.dot(local, seg.axis))
	}
	for &chain in body.parts {
		last := chain.first_segment + chain.segment_count - 1
		length := reach[last]
		if length <= 0 {
			// As long as the bone before it, or a tenth of the body.
			length = chain.segment_count > 1 ? linalg.length(segments[last - 1].axis) * 0.6 : 0.1 * body.height / max(body.rest[chain.bones[0]].scale.x, 1e-6)
		}
		segments[last].axis *= length
		chain.tip = segments[last].axis
	}
	for &seg in segments {
		axis := unit_or(seg.axis, {0, 1, 0})
		pick := [3]f32{1, 0, 0}
		if abs(axis.y) < abs(axis.x) && abs(axis.y) <= abs(axis.z) {
			pick = {0, 1, 0}
		} else if abs(axis.z) < abs(axis.x) {
			pick = {0, 0, 1}
		}
		a := unit_or(pick - axis * linalg.dot(pick, axis), {1, 0, 0})
		seg.across = {a, linalg.cross(axis, a)}
	}

	// Each cell's radius: a percentile of the distances of its vertices.
	Cell_Distance :: struct {
		key:      i32,
		distance: f32,
	}
	cells := make([dynamic]Cell_Distance, 0, len(vertices), context.temp_allocator)
	for v in vertices {
		s := body.bone_segment[v.bone]
		if s < 0 {
			continue
		}
		seg := segments[s]
		local := model.transform_point(body.rest_inverse[seg.bone], v.position)
		length2 := linalg.dot(seg.axis, seg.axis)
		if length2 <= 0 {
			continue
		}
		t := linalg.dot(local, seg.axis) / length2
		if t < 0 || t > 1 {
			continue
		}
		radial := local - seg.axis * t
		append(&cells, Cell_Distance{s * SEGMENT_CELLS + cell_of(seg, t, radial), linalg.length(radial)})
	}
	slice.sort_by(cells[:], proc(a, b: Cell_Distance) -> bool {
		return a.key < b.key || (a.key == b.key && a.distance < b.distance)
	})
	default_radius := profile_radii(profile, body, len(segments), segments[:])
	for &seg in segments {
		for &r in seg.radii {
			r = -1
		}
	}
	for i := 0; i < len(cells); {
		j := i
		for j < len(cells) && cells[j].key == cells[i].key {
			j += 1
		}
		at := i + clamp(int(f32(j - i - 1) * options.radius_percentile + 0.5), 0, j - i - 1)
		segments[cells[i].key / SEGMENT_CELLS].radii[cells[i].key % SEGMENT_CELLS] = cells[at].distance
		i = j
	}
	for &seg, s in segments {
		fill_cells(&seg, default_radius[s])
	}
	body.segments = segments[:]

	// Spheres and sensors, part by part, by length along each chain.
	spheres := make([dynamic]Body_Point)
	sensors := make([dynamic]Body_Sensor)
	triangles := part_triangles(body, meshes, context.temp_allocator)
	for &chain, p in body.parts {
		count := p == 0 ? options.trunk_spheres : limb_spheres
		carriers := p == 0 ? options.trunk_carriers : options.limb_carriers
		chain.first_sphere = len(spheres)
		for i in 0 ..< count {
			along := (f32(i) + 0.5) / f32(count)
			s, t := chain_at(body, chain, along)
			seg := body.segments[s]
			append(&spheres, Body_Point{bone = seg.bone, part = p, local = seg.axis * t, along = along, radius = ring_radius(seg, t)})
		}
		chain.sphere_count = count
		chain.first_sensor = len(sensors)
		for c in 0 ..< carriers {
			for a in 0 ..< SENSOR_ALONG {
				along := (f32(c) + (f32(a) + 0.5) / SENSOR_ALONG) / f32(carriers)
				s, t := chain_at(body, chain, along)
				seg := body.segments[s]
				station := seg.axis * t
				// Around the axis from the body's forward, in rest model space.
				tangent := unit_or(model.rotate(body.rest[seg.bone].rotation, seg.axis), body.up)
				front := body.forward - tangent * linalg.dot(body.forward, tangent)
				if linalg.length(front) < 0.2 {
					front = body.up - tangent * linalg.dot(body.up, tangent)
				}
				front = unit_or(front, {1, 0, 0})
				side := linalg.cross(tangent, front)
				origin := model.transform_point(body.rest[seg.bone], station)
				for r in 0 ..< SENSOR_AROUND {
					angle := f32(r) * math.TAU / SENSOR_AROUND
					direction := front * math.cos(angle) + side * math.sin(angle)
					sensor := Body_Sensor {
						point = {bone = seg.bone, part = p, along = along},
						station = station,
						direction = model.rotate(conj(body.rest[seg.bone].rotation), direction),
					}
					if distance, hit := cast_ray(triangles[p], origin, direction, options.sensor_reach * body.height); hit {
						sensor.hit = true
						sensor.distance = distance / max(body.rest[seg.bone].scale.x, 1e-6)
						sensor.local = station + sensor.direction * sensor.distance
					}
					append(&sensors, sensor)
				}
			}
		}
		chain.sensor_count = len(sensors) - chain.first_sensor
	}
	body.spheres = spheres[:]
	body.sensors = sensors[:]

	// Samples: an even share of each part's vertices, grouped by segment so
	// a check skips whole segments that are nowhere near another part.
	per_part := make([]int, len(body.parts), context.temp_allocator)
	for v in vertices {
		per_part[v.part] += 1
	}
	stride := make([]int, len(body.parts), context.temp_allocator)
	for count, p in per_part {
		budget := max(p == 0 ? options.trunk_samples : options.samples_per_part, 1)
		stride[p] = max(1, (count + budget - 1) / budget)
	}
	chosen := make([dynamic]int, 0, len(vertices), context.temp_allocator)
	seen := make([]int, len(body.parts), context.temp_allocator)
	for v, i in vertices {
		k := seen[v.part]
		seen[v.part] += 1
		if k % stride[v.part] == 0 && body.bone_segment[v.bone] >= 0 {
			append(&chosen, i)
		}
	}
	// By segment, and within it by cluster: a quarter of the turn about the
	// axis in each of its rings.
	keys := make([]i32, len(vertices), context.temp_allocator)
	for i in chosen {
		v := vertices[i]
		s := body.bone_segment[v.bone]
		seg := body.segments[s]
		local := model.transform_point(body.rest_inverse[seg.bone], v.position)
		length2 := linalg.dot(seg.axis, seg.axis)
		t := length2 > 0 ? clamp(linalg.dot(local, seg.axis) / length2, 0, 1) : 0
		cell := cell_of(seg, t, local - seg.axis * t)
		keys[i] = s * SEGMENT_CLUSTERS + (cell / SEGMENT_AROUND) * (SEGMENT_AROUND / 2) + (cell % SEGMENT_AROUND) / 2
	}
	context.user_ptr = &keys
	slice.stable_sort_by(chosen[:], proc(a, b: int) -> bool {
		k := (^[]i32)(context.user_ptr)
		return k[a] < k[b]
	})
	total := len(chosen)
	body.sample_rest = make([][3]f32, total)
	body.sample_joints = make([][4]u16, total)
	body.sample_weights = make([][4]f32, total)
	body.sample_part = make([]i32, total)
	body.sample_bone = make([]i32, total)
	body.sample_skip = make([]u64, total)
	clusters := make([dynamic]i32, 0, len(body.segments) * SEGMENT_CLUSTERS + 1)
	for i, k in chosen {
		if k == 0 || keys[i] != keys[chosen[k - 1]] {
			s := &body.segments[keys[i] / SEGMENT_CLUSTERS]
			if s.cluster_count == 0 {
				s.first_cluster = len(clusters)
			}
			s.cluster_count += 1
			append(&clusters, i32(k))
		}
		v := vertices[i]
		body.sample_rest[k] = v.position
		body.sample_joints[k] = v.joints
		body.sample_weights[k] = v.weights
		body.sample_part[k] = v.part
		body.sample_bone[k] = v.bone
		s := &body.segments[body.bone_segment[v.bone]]
		if s.sample_count == 0 {
			s.first_sample = k
		}
		s.sample_count += 1
		// How far the segment's samples reach from its middle, with room for
		// the skin to stretch.
		mid := model.transform_point(body.rest[s.bone], s.axis * 0.5)
		s.sample_bound = max(s.sample_bound, linalg.length(v.position - mid) * 1.15 / max(body.rest[s.bone].scale.x, 1e-6))
	}
	append(&clusters, i32(total))
	body.cluster_first = clusters[:]
	influences := make([dynamic]i32, 0, len(clusters) * 4)
	body.cluster_bone_first = make([]i32, len(clusters))
	seen_bone := make([]i32, n, context.temp_allocator)
	for &b in seen_bone {
		b = -1
	}
	for c in 0 ..< len(clusters) - 1 {
		body.cluster_bone_first[c] = i32(len(influences))
		for k in clusters[c] ..< clusters[c + 1] {
			for j in 0 ..< 4 {
				if body.sample_weights[k][j] > 0 {
					if b := int(body.sample_joints[k][j]); seen_bone[b] != i32(c) {
						seen_bone[b] = i32(c)
						append(&influences, i32(b))
					}
				}
			}
		}
	}
	body.cluster_bone_first[len(clusters) - 1] = i32(len(influences))
	body.cluster_bones = influences[:]
	body_mark_rest(&body, options)
	return
}

// The radii a rig without a mesh takes: its profile's spheres, by bone.
@(private = "file")
profile_radii :: proc(profile: Body_Profile, body: Contact_Body, count: int, segments: []Body_Segment) -> []f32 {
	radii := make([]f32, count, context.temp_allocator)
	for &r, s in radii {
		r = (segments[s].part == 0 ? 0.09 : 0.035) * body.height
	}
	visit :: proc(radii: []f32, body: Contact_Body, chain: Chain) {
		for sphere in chain.spheres {
			if sphere.bone >= 0 && sphere.bone < len(body.bone_segment) {
				if s := body.bone_segment[sphere.bone]; s >= 0 {
					radii[s] = sphere.radius
				}
			}
		}
	}
	for chain in profile.trunk {
		visit(radii, body, chain)
	}
	for limb in profile.limbs {
		visit(radii, body, limb.chain)
	}
	for &r, s in radii {
		r /= max(body.rest[segments[s].bone].scale.x, 1e-6)
	}
	return radii
}

// Empty cells take their ring's mean, then the segment's, then fallback.
@(private = "file")
fill_cells :: proc(seg: ^Body_Segment, fallback: f32) {
	sum, count: f32
	for r in seg.radii {
		if r >= 0 {
			sum += r
			count += 1
		}
	}
	whole := count > 0 ? sum / count : fallback
	for ring in 0 ..< SEGMENT_ALONG {
		ring_sum, ring_count: f32
		for sector in 0 ..< SEGMENT_AROUND {
			if r := seg.radii[ring * SEGMENT_AROUND + sector]; r >= 0 {
				ring_sum += r
				ring_count += 1
			}
		}
		mean := ring_count > 0 ? ring_sum / ring_count : whole
		for sector in 0 ..< SEGMENT_AROUND {
			if seg.radii[ring * SEGMENT_AROUND + sector] < 0 {
				seg.radii[ring * SEGMENT_AROUND + sector] = mean
			}
		}
	}
	largest: f32
	for r in seg.radii {
		largest = max(largest, r)
	}
	seg.bound = linalg.length(seg.axis) * 0.5 + largest
	seg.largest = largest
}

@(private = "file")
cell_of :: #force_inline proc "contextless" (seg: Body_Segment, t: f32, radial: [3]f32) -> i32 {
	ring := clamp(int(t * SEGMENT_ALONG), 0, SEGMENT_ALONG - 1)
	// The eighth of the turn about the axis the radial points into, counted
	// from -180 degrees, found without an arctangent.
	x, y := linalg.dot(radial, seg.across[0]), linalg.dot(radial, seg.across[1])
	sector: int
	if y < 0 {
		sector = x < 0 ? (-y < -x ? 0 : 1) : (-y > x ? 2 : 3)
	} else {
		sector = x >= 0 ? (y < x ? 4 : 5) : (y > -x ? 6 : 7)
	}
	return i32(ring * SEGMENT_AROUND + sector)
}

// The mean radius of a segment's ring at t.
@(private = "file")
ring_radius :: proc(seg: Body_Segment, t: f32) -> f32 {
	ring := clamp(int(t * SEGMENT_ALONG), 0, SEGMENT_ALONG - 1)
	sum: f32
	for sector in 0 ..< SEGMENT_AROUND {
		sum += seg.radii[ring * SEGMENT_AROUND + sector]
	}
	return sum / SEGMENT_AROUND
}

// The segment and its 0..1 position at a fraction of a chain's length.
@(private = "file")
chain_at :: proc(body: Contact_Body, chain: Body_Chain, along: f32) -> (segment: int, t: f32) {
	total: f32
	for s in 0 ..< chain.segment_count {
		seg := body.segments[chain.first_segment + s]
		total += linalg.length(seg.axis) * body.rest[seg.bone].scale.x
	}
	at := along * total
	for s in 0 ..< chain.segment_count {
		seg := body.segments[chain.first_segment + s]
		length := linalg.length(seg.axis) * body.rest[seg.bone].scale.x
		if at <= length || s == chain.segment_count - 1 {
			return chain.first_segment + s, length > 0 ? clamp(at / length, 0, 1) : 0
		}
		at -= length
	}
	return chain.first_segment, 0
}

// Each part's triangles (all three corners its own), in rest model space.
@(private = "file")
part_triangles :: proc(body: Contact_Body, meshes: []Mesh, allocator := context.allocator) -> [][][3][3]f32 {
	lists := make([][dynamic][3][3]f32, len(body.parts), allocator)
	for &l in lists {
		l = make([dynamic][3][3]f32, allocator)
	}
	n := len(body.skeleton.bones)
	vertex_part :: proc(body: Contact_Body, mesh: Mesh, v: u32, n: int) -> i32 {
		best: f32
		bone := -1
		for k in 0 ..< 4 {
			if w := mesh.weights[v][k]; w > best && int(mesh.joints[v][k]) < n {
				best, bone = w, int(mesh.joints[v][k])
			}
		}
		return bone < 0 ? PART_NONE : body.bone_part[bone]
	}
	for mesh in meshes {
		if len(mesh.joints) != len(mesh.positions) || len(mesh.weights) != len(mesh.positions) {
			continue
		}
		for i := 0; i + 2 < len(mesh.indices); i += 3 {
			a, b, c := mesh.indices[i], mesh.indices[i + 1], mesh.indices[i + 2]
			p := vertex_part(body, mesh, a, n)
			if p < 0 || vertex_part(body, mesh, b, n) != p || vertex_part(body, mesh, c, n) != p {
				continue
			}
			append(&lists[p], [3][3]f32{mesh.positions[a], mesh.positions[b], mesh.positions[c]})
		}
	}
	out := make([][][3][3]f32, len(body.parts), allocator)
	for l, p in lists {
		out[p] = l[:]
	}
	return out
}

// The nearest hit of a ray from origin along a unit direction, within reach
// (Möller-Trumbore, both faces).
@(private = "file")
cast_ray :: proc(triangles: [][3][3]f32, origin, direction: [3]f32, reach: f32) -> (distance: f32, hit: bool) {
	distance = reach
	for tri in triangles {
		e1, e2 := tri[1] - tri[0], tri[2] - tri[0]
		p := linalg.cross(direction, e2)
		det := linalg.dot(e1, p)
		if abs(det) < 1e-12 {
			continue
		}
		inv := 1 / det
		s := origin - tri[0]
		u := linalg.dot(s, p) * inv
		if u < 0 || u > 1 {
			continue
		}
		q := linalg.cross(s, e1)
		v := linalg.dot(direction, q) * inv
		if v < 0 || u + v > 1 {
			continue
		}
		t := linalg.dot(e2, q) * inv
		if t > 0 && t < distance {
			distance, hit = t, true
		}
	}
	return
}

// Gives a rig without a mesh the surface of one that has: each segment's
// radii, sphere's radius and sensor's hit from the same place along the same
// part of from, scaled by the heights. Parts pair by pair_parts.
body_borrow :: proc(body: ^Contact_Body, from: Contact_Body, pairs: []int) {
	scale := body.height / max(from.height, 1e-6)
	for &chain, p in body.parts {
		q := pairs[p]
		if q < 0 {
			continue
		}
		other := from.parts[q]
		for s in 0 ..< chain.segment_count {
			seg := &body.segments[chain.first_segment + s]
			// The middle of this segment along the chain, and from's there.
			before: f32
			total: f32
			for k in 0 ..< chain.segment_count {
				l := linalg.length(body.segments[chain.first_segment + k].axis) * body.rest[body.segments[chain.first_segment + k].bone].scale.x
				if k < s {
					before += l
				}
				total += l
			}
			middle := (before + linalg.length(seg.axis) * body.rest[seg.bone].scale.x * 0.5) / max(total, 1e-6)
			o, _ := chain_at(from, other, middle)
			unit := scale * from.rest[from.segments[o].bone].scale.x / max(body.rest[seg.bone].scale.x, 1e-6)
			for sector in 0 ..< SEGMENT_CELLS {
				seg.radii[sector] = from.segments[o].radii[sector] * unit
			}
			fill_cells(seg, 0)
		}
		for i in 0 ..< min(chain.sphere_count, other.sphere_count) {
			to, of := &body.spheres[chain.first_sphere + i], from.spheres[other.first_sphere + i]
			to.radius = of.radius * scale * from.rest[of.bone].scale.x / max(body.rest[to.bone].scale.x, 1e-6)
		}
		for i in 0 ..< min(chain.sensor_count, other.sensor_count) {
			to, of := &body.sensors[chain.first_sensor + i], from.sensors[other.first_sensor + i]
			if !of.hit {
				continue
			}
			to.hit = true
			to.distance = of.distance * scale * from.rest[of.bone].scale.x / max(body.rest[to.bone].scale.x, 1e-6)
			to.local = to.station + to.direction * to.distance
		}
	}
}

// For each part of body, the part of other in the same place (the trunk, the
// limb with the same slot and role), or -1.
pair_parts :: proc(body, other: Contact_Body, allocator := context.allocator) -> []int {
	pairs := make([]int, len(body.parts), allocator)
	for chain, p in body.parts {
		pairs[p] = -1
		if p == 0 {
			pairs[p] = len(other.parts) > 0 ? 0 : -1
			continue
		}
		for o, q in other.parts {
			if q > 0 && o.role == chain.role && o.slot == chain.slot {
				pairs[p] = q
				break
			}
		}
	}
	return pairs
}

// The wrist and its descendants against the trunk or a leg. Unlike the
// shoulder and groin, a hand resting there in bind isn't a shared seam.
@(private)
hand_on_body :: #force_inline proc(body: Contact_Body, segment, other: int) -> bool {
	seg := &body.segments[segment]
	chain := &body.parts[seg.part]
	return chain.role == .Arm && seg.link >= chain.attach_link + 2 && (other == 0 || (other > 0 && body.parts[other].role == .Leg))
}

@(private)
hand_allowance :: #force_inline proc(body: Contact_Body, hands: []f32, segment, other: int) -> f32 {
	return hands != nil && hand_on_body(body, segment, other) ? 1 - hands[body.segments[segment].part] : 1
}

@(private)
frame_hands :: #force_inline proc(hands: []f32, frame, parts: int) -> []f32 {
	return (frame + 1) * parts <= len(hands) ? hands[frame * parts:][:parts] : nil
}

// Exclude overlaps at rest and folds near a limb's attachment, but keep
// checking a hand even when the bind pose already puts it inside a hip.
body_mark_rest :: proc(body: ^Contact_Body, options: Body_Options) {
	pose := body_pose_make(body^, context.temp_allocator)
	copy(pose.world, body.rest)
	body_pose_update(body^, &pose)
	body_skin_all(body^, &pose)
	margin := options.attach_margin * body.height
	for k in 0 ..< len(body.sample_rest) {
		part := body.sample_part[k]
		segment := int(body.bone_segment[body.sample_bone[k]])
		v := pose.samples[k]
		mask: u64
		for q in 0 ..< min(len(body.parts), 64) {
			if i32(q) == part || hand_on_body(body^, segment, q) {
				continue
			}
			if depth, _ := part_distance(body^, pose, q, v, 0); depth < 0 {
				mask |= 1 << u64(q)
			}
			// Near where a limb joins the trunk, the two fold into each other;
			// a thigh raised high folds into the belly further from the hip.
			if part > 0 && q == 0 && linalg.length(v - body.parts[part].attach) < fold(body^, int(part), margin) {
				mask |= 1
			}
			if part == 0 && q > 0 && linalg.length(v - body.parts[q].attach) < fold(body^, q, margin) {
				mask |= 1 << u64(q)
			}
		}
		body.sample_skip[k] = mask
	}
}

@(private = "file")
fold :: proc(body: Contact_Body, part: int, margin: f32) -> f32 {
	return body.parts[part].role == .Leg ? margin * 1.3 : margin
}

// A body's pose at one frame: model-space transforms, their inverses, the
// segments' centres, and the samples, skinned segment by segment as a test
// first needs them. Sized once, reused every frame.
Body_Pose :: struct {
	world:   []Transform,
	inverse: []Transform,
	// The inverses as row-major 3x4 matrices, for the many point queries.
	inverse_m: [][12]f32,
	// Row-major 3x4 skinning matrices (pose times inverse rest), per bone.
	skin:    [][12]f32,
	centers: [][3]f32,
	// Each segment's scale (its bone's), for distances in model units.
	scales:  []f32,
	skinned: []bool,
	samples: [][3]f32,
	// Each cluster's skinned samples' centre and how far they reach from it.
	cluster_center: [][3]f32,
	cluster_radius: []f32,
	// The model-space poses the rest was last worked out from, whether they
	// are set, and which bones moved since: an update leaves the others (and
	// the clusters skinned only to them) as they are.
	previous: []Transform,
	known:    bool,
	moved:    []bool,
	// Each cluster's samples skinned at this pose.
	cluster_skinned: []bool,
	// Counts the updates; each segment's and each part's count when it
	// last changed (its bone or a bone its samples are skinned to moved).
	stamp:       u32,
	seg_stamp:   []u32,
	part_stamp:  []u32,
	// body_contacts' hits per segment and part (or the ground), kept while
	// neither changes (nil unless body_pose_keep_hits made it).
	kept:        ^Kept_Hits,
}

// What body_contacts found per pair: a segment against a part (or, last,
// the ground), the update it was found at (0 for not yet) and its hits in
// a fixed pool.
Kept_Hits :: struct {
	within, below:  f32,
	limb_limb:      bool,
	hands:          [^]f32,
	built:          []u32,
	first, count:   []i32,
	pool:           []Body_Hit,
	used:           int,
}

// Makes body_contacts on pose keep its hits between calls for the pairs
// that did not change: for a pose solved again and again, a part at a time.
body_pose_keep_hits :: proc(body: Contact_Body, pose: ^Body_Pose, allocator := context.allocator) {
	pairs := len(body.segments) * (len(body.parts) + 1)
	pose.kept = new(Kept_Hits, allocator)
	pose.kept.built = make([]u32, pairs, allocator)
	pose.kept.first = make([]i32, pairs, allocator)
	pose.kept.count = make([]i32, pairs, allocator)
	pose.kept.pool = make([]Body_Hit, KEPT_HITS, allocator)
}

// Hits kept at most; past it every pair is found again.
@(private = "file")
KEPT_HITS :: 1 << 12

body_pose_make :: proc(body: Contact_Body, allocator := context.allocator) -> Body_Pose {
	n := len(body.skeleton.bones)
	return {
		world = make([]Transform, n, allocator),
		inverse = make([]Transform, n, allocator),
		inverse_m = make([][12]f32, n, allocator),
		skin = make([][12]f32, n, allocator),
		centers = make([][3]f32, len(body.segments), allocator),
		scales = make([]f32, len(body.segments), allocator),
		skinned = make([]bool, len(body.segments), allocator),
		samples = make([][3]f32, len(body.sample_rest), allocator),
		cluster_center = make([][3]f32, max(len(body.cluster_first) - 1, 0), allocator),
		cluster_radius = make([]f32, max(len(body.cluster_first) - 1, 0), allocator),
		previous = make([]Transform, n, allocator),
		moved = make([]bool, n, allocator),
		cluster_skinned = make([]bool, max(len(body.cluster_first) - 1, 0), allocator),
		seg_stamp = make([]u32, len(body.segments), allocator),
		part_stamp = make([]u32, len(body.parts), allocator),
	}
}

// Fills the pose from a clip's frame.
body_pose_frame :: proc(body: Contact_Body, clip: Clip, frame: int, pose: ^Body_Pose) {
	global_pose(body.skeleton, clip, frame, pose.world)
	body_pose_update(body, pose)
}

// Everything else from pose.world, for the bones that moved since the last
// update; the samples wait until a test needs them, and samples skinned only
// to bones that did not move stay skinned.
body_pose_update :: proc(body: Contact_Body, pose: ^Body_Pose) {
	for t, i in pose.world {
		if pose.moved[i] = !pose.known || t != pose.previous[i]; !pose.moved[i] {
			continue
		}
		pose.previous[i] = t
		pose.inverse[i] = model.transform_inverse(t)
		pose.inverse_m[i] = rows_of(pose.inverse[i])
		pose.skin[i] = rows_of(model.transform_mul(t, body.rest_inverse[i]))
	}
	first := !pose.known
	pose.known = true
	pose.stamp += 1
	for seg, s in body.segments {
		pose.centers[s] = model.transform_point(pose.world[seg.bone], seg.axis * 0.5)
		pose.scales[s] = pose.world[seg.bone].scale.x
		pose.skinned[s] = false
		changed := first || pose.moved[seg.bone]
		for c in seg.first_cluster ..< seg.first_cluster + seg.cluster_count {
			if changed {
				break
			}
			for b in body.cluster_bones[body.cluster_bone_first[c]:body.cluster_bone_first[c + 1]] {
				if pose.moved[b] {
					changed = true
					break
				}
			}
		}
		if changed {
			pose.seg_stamp[s] = pose.stamp
		}
	}
	for &stamp in pose.part_stamp {
		stamp = 0
	}
	for seg, s in body.segments {
		pose.part_stamp[seg.part] = max(pose.part_stamp[seg.part], pose.seg_stamp[s])
	}
	for &skinned, c in pose.cluster_skinned {
		if !skinned {
			continue
		}
		for b in body.cluster_bones[body.cluster_bone_first[c]:body.cluster_bone_first[c + 1]] {
			if pose.moved[b] {
				skinned = false
				break
			}
		}
	}
}

// Skins a segment's samples (linear blend) unless done this pose.
body_skin_segment :: proc(body: Contact_Body, pose: ^Body_Pose, segment: int) {
	if pose.skinned[segment] {
		return
	}
	pose.skinned[segment] = true
	seg := body.segments[segment]
	for c in seg.first_cluster ..< seg.first_cluster + seg.cluster_count {
		if pose.cluster_skinned[c] {
			continue
		}
		pose.cluster_skinned[c] = true
		first, last := body.cluster_first[c], body.cluster_first[c + 1]
		for k in first ..< last {
			r := body.sample_rest[k]
			j, w := body.sample_joints[k], body.sample_weights[k]
			m := pose.skin[j[0]] * w[0]
			for i in 1 ..< 4 {
				if w[i] > 0 {
					m += pose.skin[j[i]] * w[i]
				}
			}
			pose.samples[k] = {
				m[0] * r.x + m[1] * r.y + m[2] * r.z + m[3],
				m[4] * r.x + m[5] * r.y + m[6] * r.z + m[7],
				m[8] * r.x + m[9] * r.y + m[10] * r.z + m[11],
			}
		}
		center: [3]f32
		for k in first ..< last {
			center += pose.samples[k]
		}
		center /= f32(last - first)
		reach: f32
		for k in first ..< last {
			reach = max(reach, linalg.length2(pose.samples[k] - center))
		}
		pose.cluster_center[c] = center
		pose.cluster_radius[c] = math.sqrt(reach)
	}
}

// Skins every sample.
body_skin_all :: proc(body: Contact_Body, pose: ^Body_Pose) {
	for s in 0 ..< len(body.segments) {
		body_skin_segment(body, pose, s)
	}
}

// A point's signed distance from a part's surface (negative inside) and the
// direction out of it, in model space; reach skips segments whose surface is
// farther than it (distance max(f32) when all are).
part_distance :: proc(body: Contact_Body, pose: Body_Pose, part: int, point: [3]f32, reach: f32) -> (distance: f32, outward: [3]f32) {
	distance, outward, _ = part_query(body, pose, part, point, reach)
	return
}

// part_distance with the nearest segment (-1 when none is within reach).
part_query :: proc(body: Contact_Body, pose: Body_Pose, part: int, point: [3]f32, reach: f32) -> (distance: f32, outward: [3]f32, segment: int) {
	distance = max(f32)
	segment = -1
	chain := body.parts[part]
	for s in chain.first_segment ..< chain.first_segment + chain.segment_count {
		bound := body.segments[s].bound * pose.scales[s] + reach
		if linalg.length2(point - pose.centers[s]) > bound * bound {
			continue
		}
		if d, out := segment_distance(body, pose, s, point); d < distance {
			distance, outward, segment = d, out, s
		}
	}
	return
}

// A point's signed distance from one segment's surface and the way out
// (model space). A point surely farther than limit (model units) from it
// gives max(f32) at once.
segment_distance :: #force_inline proc(body: Contact_Body, pose: Body_Pose, s: int, point: [3]f32, limit: f32 = max(f32)) -> (distance: f32, outward: [3]f32) {
	local: [3]f32
	distance, local = segment_local(body, pose, s, point, limit)
	if distance == max(f32) {
		return
	}
	return distance, segment_outward(body, pose, s, local)
}

// The way out of a segment from segment_local's radial, in model space.
segment_outward :: #force_inline proc(body: Contact_Body, pose: Body_Pose, s: int, radial: [3]f32) -> [3]f32 {
	seg := &body.segments[s]
	return model.rotate(pose.world[seg.bone].rotation, unit_or(radial, seg.across[0]))
}

// segment_distance with the way out left as the radial in bone space.
segment_local :: #force_inline proc(body: Contact_Body, pose: Body_Pose, s: int, point: [3]f32, limit: f32 = max(f32)) -> (distance: f32, radial: [3]f32) {
	seg := &body.segments[s]
	m := &pose.inverse_m[seg.bone]
	local := [3]f32 {
		m[0] * point.x + m[1] * point.y + m[2] * point.z + m[3],
		m[4] * point.x + m[5] * point.y + m[6] * point.z + m[7],
		m[8] * point.x + m[9] * point.y + m[10] * point.z + m[11],
	}
	scale := pose.scales[s]
	length2 := linalg.dot(seg.axis, seg.axis)
	t := length2 > 0 ? linalg.dot(local, seg.axis) / length2 : 0
	end := t < 0 ? [3]f32{} : seg.axis
	out := t < 0 || t > 1 ? local - end : local - seg.axis * t
	far := seg.largest + limit / scale
	if limit < max(f32) && linalg.dot(out, out) > far * far {
		return max(f32), {}
	}
	if t < 0 || t > 1 {
		distance = linalg.length(out) - ring_radius(seg^, t < 0 ? 0 : 1)
	} else {
		distance = linalg.length(out) - seg.radii[cell_of(seg^, t, out)]
	}
	return distance * scale, out
}

// A pose as row-major 3x4 matrix rows.
@(private = "file")
rows_of :: proc(t: Transform) -> [12]f32 {
	m := model.transform_to_matrix(t)
	return {m[0, 0], m[0, 1], m[0, 2], m[0, 3], m[1, 0], m[1, 1], m[1, 2], m[1, 3], m[2, 0], m[2, 1], m[2, 2], m[2, 3]}
}

// One sample inside a part (or below the ground) deeper than the tolerance.
Body_Hit :: struct {
	sample:  int,
	// The sample's part, and the part it is in (PART_GROUND for the ground).
	part:    i32,
	inside:  i32,
	// How deep past the surface, in skeleton units (depth beyond the tolerance
	// is what fails the check), the way out (model space), and the segment of
	// inside nearest (-1 for the ground).
	depth:   f32,
	out:     [3]f32,
	segment: int,
}

// Every threshold of the penetration check, as fractions of the body's height.
Check_Options :: struct {
	// How deep a vertex may sink into another part (skin presses in on contact).
	tolerance:        f32,
	// Keep hanging hands on the surface of the trunk and legs.
	surface_hands:    bool,
	// How far below the ground a vertex may go.
	ground_tolerance: f32,
	limb_limb:        bool,
	ground:           bool,
	// Threads checking frames besides the caller's.
	threads:          int,
}

DEFAULT_CHECK :: Check_Options {
	tolerance        = 0.006,
	surface_hands    = true,
	ground_tolerance = 0.006,
	limb_limb        = true,
	ground           = true,
	threads          = 7,
}

// Appends every penetration of the posed body to hits (cleared first).
body_penetrations :: proc(body: Contact_Body, pose: ^Body_Pose, options: Check_Options, hits: ^[dynamic]Body_Hit, hands: []f32 = nil) {
	clear(hits)
	floor := options.ground ? options.ground_tolerance * body.height : -1
	body_contacts(body, pose, -options.tolerance * body.height, floor, options.limb_limb, hits, hands)
}

// Appends (without clearing) every sample whose signed distance from another
// part is under within (negative: that deep inside), and, unless below_ground
// is negative, every sample more than below_ground under the ground (depth:
// how far under the ground). Segment pairs whose bounds are apart are skipped
// whole, and only the segments that may touch are skinned.
body_contacts :: proc(body: Contact_Body, pose: ^Body_Pose, within, below_ground: f32, limb_limb: bool, hits: ^[dynamic]Body_Hit, hands: []f32 = nil) {
	// The segments of a part that a segment may reach, and how far from
	// each one's centre its surface (and within) reaches.
	near: [64]int
	near_bound: [64]f32
	kept := pose.kept
	if kept != nil && (kept.within != within || kept.below != below_ground || kept.limb_limb != limb_limb || kept.hands != raw_data(hands) || kept.used > len(kept.pool) / 2) {
		// Other thresholds, or the pool half spent: every pair found again.
		kept.within, kept.below, kept.limb_limb, kept.hands = within, below_ground, limb_limb, raw_data(hands)
		slice.zero(kept.built)
		kept.used = 0
	}
	parts := len(body.parts)
	for &a, sa in body.segments {
		if a.sample_count == 0 {
			continue
		}
		part := a.part
		ca := pose.centers[sa]
		ra := a.sample_bound * pose.scales[sa]
		// A pair found since neither side changed: its hits as they were.
		// Else found now, and kept if the pool has room.
		reuse :: proc(kept: ^Kept_Hits, pose: ^Body_Pose, key: int, other: u32, hits: ^[dynamic]Body_Hit) -> bool {
			if kept == nil || kept.built[key] == 0 || max(pose.seg_stamp[key / (len(pose.part_stamp) + 1)], other) > kept.built[key] {
				return false
			}
			append(hits, ..kept.pool[kept.first[key]:][:kept.count[key]])
			return true
		}
		keep :: proc(kept: ^Kept_Hits, pose: ^Body_Pose, key, from: int, hits: ^[dynamic]Body_Hit) {
			if kept == nil {
				return
			}
			found := hits[from:]
			if kept.used + len(found) > len(kept.pool) {
				kept.built[key] = 0
				return
			}
			copy(kept.pool[kept.used:], found)
			kept.first[key], kept.count[key] = i32(kept.used), i32(len(found))
			kept.used += len(found)
			kept.built[key] = pose.stamp
		}
		if key := sa * (parts + 1) + parts; reuse(kept, pose, key, 0, hits) {
		} else if from := len(hits); below_ground >= 0 && linalg.dot(ca, body.up) - ra < body.ground - below_ground {
			body_skin_segment(body, pose, sa)
			for k in a.first_sample ..< a.first_sample + a.sample_count {
				if h := linalg.dot(pose.samples[k], body.up); h < body.ground - below_ground {
					append(hits, Body_Hit{k, i32(part), PART_GROUND, body.ground - h, body.up, -1})
				}
			}
			keep(kept, pose, key, from, hits)
		} else {
			keep(kept, pose, key, from, hits)
		}
		for chain, q in body.parts {
			if q == part || (!limb_limb && part > 0 && q > 0) || (a.girdle && q == 0) {
				continue
			}
			key := sa * (parts + 1) + q
			if reuse(kept, pose, key, pose.part_stamp[q], hits) {
				continue
			}
			from := len(hits)
			defer keep(kept, pose, key, from, hits)
			limit := within * hand_allowance(body, hands, sa, q)
			count := 0
			for sb in chain.first_segment ..< chain.first_segment + chain.segment_count {
				if (part == 0 && (body.segments[sb].girdle || body.segments[sb].crease == i32(sa))) || a.crease == i32(sb) {
					continue
				}
				bound := body.segments[sb].bound * pose.scales[sb]
				reach := ra + bound + max(limit, 0)
				if linalg.length2(ca - pose.centers[sb]) <= reach * reach && count < len(near) {
					near[count] = sb
					near_bound[count] = bound + max(limit, 0)
					count += 1
				}
			}
			if count == 0 {
				continue
			}
			body_skin_segment(body, pose, sa)
			bit := q < 64 ? u64(1) << u64(q) : 0
			// Cluster by cluster: only the segments its samples may reach.
			for c in a.first_cluster ..< a.first_cluster + a.cluster_count {
				close: [64]int
				close_bound: [64]f32
				nearby := 0
				center, radius := pose.cluster_center[c], pose.cluster_radius[c]
				for i in 0 ..< count {
					// Spheres apart first: cheaper than the segment's own test.
					if r := near_bound[i] + radius; linalg.length2(center - pose.centers[near[i]]) > r * r {
						continue
					}
					if d, _ := segment_local(body, pose^, near[i], center, limit + radius); d != max(f32) {
						close[nearby] = near[i]
						close_bound[nearby] = near_bound[i]
						nearby += 1
					}
				}
				if nearby == 0 {
					continue
				}
				for k in body.cluster_first[c] ..< body.cluster_first[c + 1] {
					if body.sample_skip[k] & bit != 0 {
						continue
					}
					v := pose.samples[k]
					best := max(f32)
					out: [3]f32
					seg := -1
					for i in 0 ..< nearby {
						if linalg.length2(v - pose.centers[close[i]]) > close_bound[i] * close_bound[i] {
							continue
						}
						if d, o := segment_local(body, pose^, close[i], v, limit); d < best {
							best, out, seg = d, o, close[i]
						}
					}
					if best < limit {
						append(hits, Body_Hit{int(k), i32(part), i32(q), -best, segment_outward(body, pose^, seg, out), seg})
					}
				}
			}
		}
	}
}

// What the check found over a clip. Depths in metres (skeleton units when
// the skeleton does not say how long they are).
Penetration_Report :: struct {
	frames:          int,
	// Frames with any penetration, and by kind.
	penetrating:     int,
	limb_body:       int,
	limb_limb:       int,
	ground:          int,
	worst_depth:     f32,
	worst_frame:     int,
	// The parts of the worst one (their slots), "ground" for the ground.
	worst_part:      string,
	worst_inside:    string,
	samples:         int,
	// Per frame, whether it penetrates (nil unless asked for).
	hit:             []bool,
}

// Tests every frame of clip (local poses on body.skeleton) on the skinned
// samples: limb against body, limb against limb, and the ground. Frames are
// checked on options.threads threads. hit, when given (one per frame), is
// kept in the report with the penetrating frames set.
penetration_check :: proc(body: Contact_Body, clip: Clip, options: Check_Options, hit: []bool = nil, hands: []f32 = nil) -> (report: Penetration_Report) {
	unit := body.skeleton.unit_meters > 0 ? body.skeleton.unit_meters : INCH_METERS
	report.frames = clip.frames
	report.samples = len(body.sample_rest)
	report.worst_frame = -1
	// What each frame found, filled in by the workers.
	Frame_Found :: struct {
		kinds:        bit_set[0 ..< 3],
		depth:        f32,
		part, inside: i32,
	}
	Check_Work :: struct {
		body:    ^Contact_Body,
		clip:    ^Clip,
		options: Check_Options,
		hands:   []f32,
		found:   []Frame_Found,
		poses:   []Body_Pose,
		hits:    [][dynamic]Body_Hit,
	}
	workers := parallel_workers(clip.frames, options.threads, 16)
	body, clip := body, clip
	w := Check_Work {
		body    = &body,
		clip    = &clip,
		options = options,
		hands   = hands,
		found   = make([]Frame_Found, clip.frames, context.temp_allocator),
		poses   = make([]Body_Pose, workers + 1, context.temp_allocator),
		hits    = make([][dynamic]Body_Hit, workers + 1, context.temp_allocator),
	}
	for i in 0 ..= workers {
		w.poses[i] = body_pose_make(body, context.temp_allocator)
	}
	parallel_for(clip.frames, workers, &w, proc(data: rawptr, worker, f: int) {
		w := (^Check_Work)(data)
		pose, hits := &w.poses[worker], &w.hits[worker]
		// Each worker's own, from its thread's allocator: they grow.
		if hits.allocator.procedure == nil {
			hits^ = make([dynamic]Body_Hit, 0, 1024, context.temp_allocator)
		}
		body_pose_frame(w.body^, w.clip^, f, pose)
		body_penetrations(w.body^, pose, w.options, hits, frame_hands(w.hands, f, len(w.body.parts)))
		found := &w.found[f]
		for h in hits {
			switch {
			case h.inside == PART_GROUND:
				found.kinds += {2}
			case h.part == 0 || h.inside == 0:
				found.kinds += {0}
			case:
				found.kinds += {1}
			}
			if h.depth > found.depth {
				found.depth, found.part, found.inside = h.depth, h.part, h.inside
			}
		}
	})
	if len(hit) == clip.frames {
		report.hit = hit
	}
	for found, f in w.found {
		if found.kinds == {} {
			continue
		}
		if report.hit != nil {
			report.hit[f] = true
		}
		report.penetrating += 1
		if 0 in found.kinds {report.limb_body += 1}
		if 1 in found.kinds {report.limb_limb += 1}
		if 2 in found.kinds {report.ground += 1}
		if found.depth * unit > report.worst_depth {
			report.worst_depth = found.depth * unit
			report.worst_frame = f
			report.worst_part = body.parts[found.part].slot
			report.worst_inside = found.inside == PART_GROUND ? "ground" : body.parts[found.inside].slot
		}
	}
	return
}

@(private)
unit_or :: #force_inline proc "contextless" (v, fallback: [3]f32) -> [3]f32 {
	l := linalg.length(v)
	return l > 1e-9 ? v / l : fallback
}

// The body's turn at a pose: its root's turn from rest.
body_turn :: proc(body: Contact_Body, world: []Transform) -> quaternion128 {
	return world[body.root].rotation * conj(body.root_rest)
}

// A model-space point on a body point's bone.
body_point :: #force_inline proc(world: []Transform, p: Body_Point) -> [3]f32 {
	return model.transform_point(world[p.bone], p.local)
}
