// Collision for a model: convex hulls from V-HACD (collision_vhacd.odin) or
// ones that follow the mesh within a tolerance (collision_follow.odin), one
// hull around everything, or a box, sphere or capsule fitted to the mesh. Each
// shape gets a surface (concrete, metal, wood, ...) guessed from the names of
// the materials it covers, and is written as ModelDoc shapes in the model's
// PhysicsShapeList.
package domain

import "core:math"
import "core:math/linalg"
import "core:mem/virtual"
import "core:strings"

import "../formats/vmdl"

Collision_Mode :: enum u8 {
	// A handful of convex hulls (V-HACD).
	Hulls,
	// As many convex hulls as it takes to reach into no open air and leave no
	// surface bare beyond a tolerance.
	Follow,
	// One convex hull around the whole model.
	Hull,
	Box,
	Sphere,
	Capsule,
	// No collision is written; the model keeps its own.
	None,
}

COLLISION_MODE_NAMES := [Collision_Mode]string {
	.Hulls   = "hulls",
	.Follow  = "follow",
	.Hull    = "hull",
	.Box     = "box",
	.Sphere  = "sphere",
	.Capsule = "capsule",
	.None    = "none",
}

Collision_Options :: struct {
	mode:         Collision_Mode,
	// Hulls and Follow: at most this many, of at most max_vertices each
	// (Follow: no more than FOLLOW_CORNERS).
	max_hulls:    int,
	max_vertices: int,
	// Follow: how far a hull may be off the mesh, in the model's units; 0
	// picks it by the model's size (collision_within), its units taken as inches.
	within:       f64,
	// Hulls: voxels in the model's bounds, and how close (percent of its
	// volume) a hull must hold its piece to stop splitting it.
	resolution:   int,
	volume_error: f64,
	// Every shape's surface; "" guesses one per shape from its materials.
	surface:      string,
}

COLLISION_DEFAULTS :: Collision_Options {
	mode         = .Hulls,
	max_hulls    = 16,
	max_vertices = 32,
	resolution   = 400_000,
	volume_error = 1,
}

// The settings a mode starts with.
collision_defaults :: proc(mode: Collision_Mode) -> Collision_Options {
	o := COLLISION_DEFAULTS
	o.mode = mode
	if mode == .Follow {
		o.max_hulls, o.max_vertices = FOLLOW_MAX_HULLS, FOLLOW_CORNERS
	}
	return o
}

// A model within this percentage of its convex hull's volume is near convex:
// one hull (or box) holds it. Measured: a barrel (rims) 5.7%, a cardboard box
// (flaps) 8.8%; a gate 69%, a chair 92%, a boulder 29%, a car 33%. V-HACD's
// 1% per piece would split a barrel for its rims.
COLLISION_CONVEX_ERROR :: 10.0

// The volume a mesh closes, by the divergence theorem about its centre (an
// open mesh's is what its faces would close); 0 for none.
mesh_volume :: proc(positions: [][3]f32, indices: []u32) -> f64 {
	centre: [3]f64
	for p in positions {
		centre += {f64(p.x), f64(p.y), f64(p.z)}
	}
	centre /= f64(max(len(positions), 1))
	total: f64
	for t := 0; t + 2 < len(indices); t += 3 {
		a, b, c := positions[indices[t]], positions[indices[t + 1]], positions[indices[t + 2]]
		pa := [3]f64{f64(a.x), f64(a.y), f64(a.z)} - centre
		pb := [3]f64{f64(b.x), f64(b.y), f64(b.z)} - centre
		pc := [3]f64{f64(c.x), f64(c.y), f64(c.z)} - centre
		total += hull_dot(pa, [3]f64{pb.y * pc.z - pb.z * pc.y, pb.z * pc.x - pb.x * pc.z, pb.x * pc.y - pb.y * pc.x}) / 6
	}
	return abs(total)
}

Collision_Kind :: enum u8 {
	Hull,
	Box,
	Sphere,
	Capsule,
}

// A shape in the model's space and units.
Collision_Shape :: struct {
	kind:       Collision_Kind,
	// A hull's vertices and triangles (for drawing).
	points:     [][3]f32,
	triangles:  [][3]u32,
	// A sphere's centre, a capsule's ends, and their radius.
	point0:     [3]f32,
	point1:     [3]f32,
	radius:     f32,
	// A box: its centre, its axes (columns) and its size along them.
	origin:     [3]f32,
	axes:       matrix[3, 3]f32,
	dimensions: [3]f32,
	surface:    string,
	// Its collision tags and the bone it is on, where it takes the place of one
	// that had some; "" for what ModelDoc gives, and for no bone.
	tags:       string,
	bone:       string,
	// The material whose area it covers most, -1 for none.
	material:   int,
	volume:     f32,
}

// How far off collision is before and after it is made.
Collision_Measures :: struct {
	// What the model collides with now, and which of that stays beside the new
	// shapes: Follow makes no hull where one of those stands already.
	own:        []Collision_Solid,
	stays:      []Collision_Solid,
	// Filled in, in the model's units.
	within:     f64,
	before:     Collision_Measure,
	after:      Collision_Measure,
	has_before: bool,
	has_after:  bool,
	// The most hulls were too few for the tolerance.
	bound:      bool,
}

// Builds the collision of meshes (model space) with their materials' names.
// measures, when given, is told how far it and the model's own are off.
collision_build :: proc(meshes: []Mesh, materials: []Material, options: Collision_Options, allocator := context.allocator, measures: ^Collision_Measures = nil) -> []Collision_Shape {
	context.allocator = allocator
	o := options
	if o.max_hulls <= 0 {
		o.max_hulls = COLLISION_DEFAULTS.max_hulls
	}
	if o.max_vertices <= 0 {
		o.max_vertices = COLLISION_DEFAULTS.max_vertices
	}
	if o.resolution <= 0 {
		o.resolution = COLLISION_DEFAULTS.resolution
	}
	if o.volume_error <= 0 {
		o.volume_error = COLLISION_DEFAULTS.volume_error
	}
	if o.mode == .None && measures == nil {
		return nil
	}
	// Every mesh in one buffer, each triangle with its material.
	count, tri_count := 0, 0
	for m in meshes {
		count += len(m.positions)
		tri_count += len(m.indices) / 3
	}
	if count == 0 || tri_count == 0 {
		return nil
	}
	positions := make([][3]f32, count, context.temp_allocator)
	indices := make([dynamic]u32, 0, 3 * tri_count, context.temp_allocator)
	tri_material := make([dynamic]i32, 0, tri_count, context.temp_allocator)
	base := 0
	for m in meshes {
		copy(positions[base:], m.positions)
		material := make([]i32, len(m.indices) / 3, context.temp_allocator)
		for &x in material {
			x = -1
		}
		for part in m.parts {
			for t := part.first / 3; t < (part.first + part.count) / 3 && t < len(material); t += 1 {
				material[t] = i32(part.material)
			}
		}
		for t := 0; t + 2 < len(m.indices); t += 3 {
			append(&indices, u32(base) + m.indices[t], u32(base) + m.indices[t + 1], u32(base) + m.indices[t + 2])
			append(&tri_material, material[t / 3])
		}
		base += len(m.positions)
	}

	shapes := make([dynamic]Collision_Shape, 0, 16)
	cloud := make([][3]f64, count, context.temp_allocator)
	for p, i in positions {
		cloud[i] = {f64(p.x), f64(p.y), f64(p.z)}
	}
	mode := o.mode
	// The air round the mesh, in an arena of its own: it is by far the largest.
	air_heap: virtual.Arena
	defer virtual.arena_destroy(&air_heap)
	air: Collision_Air
	has_air := false
	if mode == .Follow || measures != nil {
		if o.within <= 0 {
			lo, hi := hull_bounds({points = cloud})
			o.within = collision_within(hull_length(hi - lo) * INCH_METERS) / INCH_METERS
		}
		double_sided := make([]bool, len(tri_material), context.temp_allocator)
		for m, t in tri_material {
			double_sided[t] = m >= 0 && int(m) < len(materials) && materials[m].double_sided
		}
		if o.within > 0 && virtual.arena_init_growing(&air_heap) == nil {
			air, has_air = collision_air(positions, indices[:], double_sided, o.within, virtual.arena_allocator(&air_heap))
		}
	}
	if measures != nil {
		measures.within = o.within
		if has_air && len(measures.own) > 0 {
			measures.before, measures.has_before = collision_measure(&air, measures.own), true
		}
	}
	switch mode {
	case .Follow:
		if has_air {
			// Not in the temp allocator, which it frees on return.
			hulls, bound := collision_follow(&air, measures != nil ? measures.stays : nil, o.max_hulls, o.max_vertices)
			for h in hulls {
				append(&shapes, hull_shape(h))
			}
			if measures != nil {
				measures.bound = bound
			}
		}
		if len(shapes) == 0 && (measures == nil || len(measures.stays) == 0) {
			mode = .Box
		}
	case .Hulls:
		// The fewest shapes that fit: a model whose own volume is within
		// COLLISION_CONVEX_ERROR of its convex hull's is near convex, and gets
		// that one hull (a box when its box is as tight); only a concave model
		// is split by V-HACD.
		whole := convex_hull(cloud, 0, context.temp_allocator)
		whole_volume := len(whole.triangles) > 0 ? hull_volume(whole) : 0
		solid := mesh_volume(positions, indices[:])
		if whole_volume > 0 && solid > 0 && (whole_volume - solid) / whole_volume * 100 <= COLLISION_CONVEX_ERROR {
			box := box_shape(cloud)
			if (f64(box.volume) - whole_volume) / f64(box.volume) * 100 <= COLLISION_CONVEX_ERROR {
				mode = .Box
			} else {
				append(&shapes, hull_shape(convex_hull(cloud, o.max_vertices, context.temp_allocator)))
			}
			break
		}
		// Not in the temp allocator: vhacd frees its scratch on return.
		hulls := vhacd(positions, indices[:], {max_hulls = o.max_hulls, max_vertices = o.max_vertices, resolution = o.resolution, volume_error = o.volume_error, shrink_wrap = true})
		for h in hulls {
			append(&shapes, hull_shape(h))
		}
		if len(shapes) == 0 {
			mode = .Box
		}
	case .Hull:
		h := convex_hull(cloud, o.max_vertices, context.temp_allocator)
		if len(h.triangles) > 0 {
			append(&shapes, hull_shape(h))
		} else {
			mode = .Box
		}
	case .Box, .Sphere, .Capsule, .None:
	}
	#partial switch mode {
	case .Box:
		append(&shapes, box_shape(cloud))
	case .Sphere:
		append(&shapes, sphere_shape(cloud))
	case .Capsule:
		append(&shapes, capsule_shape(cloud))
	}
	if measures != nil && has_air && mode != .None {
		solids := make([dynamic]Collision_Solid, 0, len(shapes) + len(measures.stays), context.temp_allocator)
		for s in shapes {
			append(&solids, collision_shape_solid(s, context.temp_allocator))
		}
		append(&solids, ..measures.stays)
		measures.after, measures.has_after = collision_measure(&air, solids[:]), true
	}
	if len(shapes) == 0 {
		return nil
	}

	// Each triangle's area goes to the shape that holds its centre (the
	// nearest when none does), by material; the largest names the surface.
	// With one material (or none) there is nothing to weigh.
	areas := make([]map[i32]f32, len(shapes), context.temp_allocator)
	for &a in areas {
		a = make(map[i32]f32, 4, context.temp_allocator)
	}
	several := false
	for m in tri_material {
		several ||= m != tri_material[0]
	}
	if !several {
		for &a in areas {
			a[tri_material[0]] = 1
		}
	} else {
		holders := shape_holders(shapes[:])
		for t in 0 ..< len(tri_material) {
			a, b, c := positions[indices[3 * t]], positions[indices[3 * t + 1]], positions[indices[3 * t + 2]]
			area := lod_length(lod_cross(b - a, c - a)) * .5
			centre := (a + b + c) / 3
			owner := shape_of(holders, centre)
			areas[owner][tri_material[t]] += area
		}
	}
	for &s, i in shapes {
		best, most := i32(-1), f32(-1)
		for m, area in areas[i] {
			if area > most || (area == most && m < best) {
				best, most = m, area
			}
		}
		s.material = int(best)
		switch {
		case o.surface != "":
			s.surface = o.surface
		case best >= 0 && int(best) < len(materials):
			s.surface = surface_guess(materials[best].name)
		case:
			s.surface = "default"
		}
	}
	return shapes[:]
}

// A shape to measure. A round one is a hull of many faces, within a hundredth
// of its radius.
collision_shape_solid :: proc(s: Collision_Shape, allocator := context.allocator) -> Collision_Solid {
	points: [dynamic][3]f64
	points.allocator = context.temp_allocator
	switch s.kind {
	case .Hull:
		for p in s.points {
			append(&points, [3]f64{f64(p.x), f64(p.y), f64(p.z)})
		}
	case .Box:
		for i in 0 ..< 8 {
			h := s.dimensions / 2
			p := s.origin + s.axes * [3]f32{i & 1 == 0 ? -h.x : h.x, i & 2 == 0 ? -h.y : h.y, i & 4 == 0 ? -h.z : h.z}
			append(&points, [3]f64{f64(p.x), f64(p.y), f64(p.z)})
		}
	case .Sphere, .Capsule:
		collision_round_points(s.point0, s.point1, s.radius, true, &points)
	}
	return collision_solid(points[:], allocator = allocator)
}

// Points round a capsule (a sphere where its ends are one), or round a cylinder
// with flat ends.
collision_round_points :: proc(a, b: [3]f32, radius: f32, caps: bool, points: ^[dynamic][3]f64) {
	SIDES :: 24
	RINGS :: 6
	p0, p1 := [3]f64{f64(a.x), f64(a.y), f64(a.z)}, [3]f64{f64(b.x), f64(b.y), f64(b.z)}
	up := hull_normalize(p1 - p0)
	if up == {} {
		up = {0, 0, 1}
	}
	side := hull_normalize(hull_cross(up, abs(up.z) < .9 ? [3]f64{0, 0, 1} : [3]f64{1, 0, 0}))
	other := hull_cross(up, side)
	for end in 0 ..< 2 {
		at, out := end == 0 ? p0 : p1, end == 0 ? -up : up
		for ring in 0 ..< (caps ? RINGS : 1) {
			rise := math.PI / 2 * f64(ring) / RINGS
			for i in 0 ..< SIDES {
				turn := math.TAU * f64(i) / SIDES
				append(points, at + f64(radius) * (math.cos(rise) * (math.cos(turn) * side + math.sin(turn) * other) + math.sin(rise) * out))
			}
		}
		if caps {
			append(points, at + f64(radius) * out)
		}
	}
}

// A shape as shape_of tests it: a hull's planes (normal, offset), and the
// centre it is nearest by.
@(private = "file")
Shape_Holder :: struct {
	planes: [][4]f32,
	centre: [3]f32,
}

@(private = "file")
shape_holders :: proc(shapes: []Collision_Shape) -> []Shape_Holder {
	out := make([]Shape_Holder, len(shapes), context.temp_allocator)
	for s, i in shapes {
		h := &out[i]
		switch s.kind {
		case .Hull:
			h.planes = make([][4]f32, len(s.triangles), context.temp_allocator)
			for t, k in s.triangles {
				a, b, c := s.points[t[0]], s.points[t[1]], s.points[t[2]]
				n := lod_normalize(lod_cross(b - a, c - a))
				h.planes[k] = {n.x, n.y, n.z, lod_dot(n, a) + 1e-3 * lod_length(b - a)}
			}
			for q in s.points {
				h.centre += q
			}
			h.centre /= f32(max(len(s.points), 1))
		case .Box:
			h.centre = s.origin
		case .Sphere, .Capsule:
			h.centre = (s.point0 + s.point1) * .5
		}
	}
	return out
}

// The hull holding p, else the shape whose centre is nearest.
@(private = "file")
shape_of :: proc(holders: []Shape_Holder, p: [3]f32) -> int {
	best, nearest := 0, f32(math.F32_MAX)
	for h, i in holders {
		inside := len(h.planes) > 0
		for plane in h.planes {
			if plane.x * p.x + plane.y * p.y + plane.z * p.z > plane.w {
				inside = false
				break
			}
		}
		if inside {
			return i
		}
		if d := lod_length(p - h.centre); d < nearest {
			best, nearest = i, d
		}
	}
	return best
}

@(private = "file")
hull_shape :: proc(h: Hull) -> Collision_Shape {
	s := Collision_Shape {
		kind      = .Hull,
		points    = make([][3]f32, len(h.points)),
		triangles = make([][3]u32, len(h.triangles)),
		volume    = f32(hull_volume(h)),
	}
	for p, i in h.points {
		s.points[i] = {f32(p.x), f32(p.y), f32(p.z)}
	}
	copy(s.triangles, h.triangles)
	return s
}

// The smaller of the bounds along the model's axes and along the points'
// principal axes.
@(private = "file")
box_shape :: proc(cloud: [][3]f64) -> Collision_Shape {
	best := Collision_Shape {
		kind = .Box,
	}
	volume := math.F64_MAX
	for frame in ([2]matrix[3, 3]f64{1, principal_axes(cloud)}) {
		lo := [3]f64{math.F64_MAX, math.F64_MAX, math.F64_MAX}
		hi := -lo
		for p in cloud {
			q := linalg.transpose(frame) * p
			lo = {min(lo.x, q.x), min(lo.y, q.y), min(lo.z, q.z)}
			hi = {max(hi.x, q.x), max(hi.y, q.y), max(hi.z, q.z)}
		}
		d := hi - lo
		if v := d.x * d.y * d.z; v < volume * .97 {
			volume = v
			centre := frame * ((lo + hi) * .5)
			best.origin = {f32(centre.x), f32(centre.y), f32(centre.z)}
			best.dimensions = {f32(d.x), f32(d.y), f32(d.z)}
			for r in 0 ..< 3 {
				for c in 0 ..< 3 {
					best.axes[r, c] = f32(frame[r, c])
				}
			}
			best.volume = f32(v)
		}
	}
	return best
}

@(private = "file")
sphere_shape :: proc(cloud: [][3]f64) -> Collision_Shape {
	lo, hi := cloud[0], cloud[0]
	for p in cloud {
		lo = {min(lo.x, p.x), min(lo.y, p.y), min(lo.z, p.z)}
		hi = {max(hi.x, p.x), max(hi.y, p.y), max(hi.z, p.z)}
	}
	centre := (lo + hi) * .5
	radius: f64
	for p in cloud {
		radius = max(radius, hull_length(p - centre))
	}
	c := [3]f32{f32(centre.x), f32(centre.y), f32(centre.z)}
	return {kind = .Sphere, point0 = c, point1 = c, radius = f32(radius), volume = f32(4.0 / 3.0 * math.PI * radius * radius * radius)}
}

// Along the points' longest principal axis, wide enough for every point.
@(private = "file")
capsule_shape :: proc(cloud: [][3]f64) -> Collision_Shape {
	frame := principal_axes(cloud)
	axis := [3]f64{frame[0, 0], frame[1, 0], frame[2, 0]}
	mean: [3]f64
	for p in cloud {
		mean += p
	}
	mean /= f64(len(cloud))
	lo, hi := math.F64_MAX, -math.F64_MAX
	radius: f64
	for p in cloud {
		t := hull_dot(p - mean, axis)
		lo, hi = min(lo, t), max(hi, t)
		radius = max(radius, hull_length(p - mean - axis * t))
	}
	// Each end as far in as its cap still holds every point: a point at t
	// along the axis and d off it is held by a cap at t ± √(r² − d²).
	a, b := hi, lo
	for p in cloud {
		t := hull_dot(p - mean, axis)
		d := hull_length(p - mean - axis * t)
		reach := math.sqrt(max(radius * radius - d * d, 0))
		a, b = min(a, t + reach), max(b, t - reach)
	}
	if a > b {
		// Shorter than it is wide: a sphere about the middle, wide enough.
		a, b = (lo + hi) * .5, (lo + hi) * .5
		for p in cloud {
			radius = max(radius, hull_length(p - mean - axis * a))
		}
	}
	p0, p1 := mean + axis * a, mean + axis * b
	length := b - a
	return {
		kind = .Capsule,
		point0 = {f32(p0.x), f32(p0.y), f32(p0.z)},
		point1 = {f32(p1.x), f32(p1.y), f32(p1.z)},
		radius = f32(radius),
		volume = f32(math.PI * radius * radius * (length + 4.0 / 3.0 * radius)),
	}
}

// The covariance's eigenvectors as columns, longest spread first, right
// handed (Jacobi rotations).
principal_axes :: proc(cloud: [][3]f64) -> matrix[3, 3]f64 {
	mean: [3]f64
	for p in cloud {
		mean += p
	}
	mean /= f64(max(len(cloud), 1))
	a: matrix[3, 3]f64
	for p in cloud {
		d := p - mean
		for r in 0 ..< 3 {
			for c in 0 ..< 3 {
				a[r, c] += d[r] * d[c]
			}
		}
	}
	v: matrix[3, 3]f64 = 1
	for _ in 0 ..< 32 {
		off := abs(a[0, 1]) + abs(a[0, 2]) + abs(a[1, 2])
		if off < 1e-18 {
			break
		}
		for pair in ([3][2]int{{0, 1}, {0, 2}, {1, 2}}) {
			p, q := pair[0], pair[1]
			if abs(a[p, q]) < 1e-30 {
				continue
			}
			theta := (a[q, q] - a[p, p]) / (2 * a[p, q])
			t := (theta >= 0 ? 1.0 : -1.0) / (abs(theta) + math.sqrt(theta * theta + 1))
			c := 1 / math.sqrt(t * t + 1)
			s := t * c
			j: matrix[3, 3]f64 = 1
			j[p, p], j[q, q], j[p, q], j[q, p] = c, c, s, -s
			a = linalg.transpose(j) * a * j
			v = v * j
		}
	}
	// Sorted by eigenvalue, largest first.
	order := [3]int{0, 1, 2}
	for i in 0 ..< 3 {
		for k in i + 1 ..< 3 {
			if a[order[k], order[k]] > a[order[i], order[i]] {
				order[i], order[k] = order[k], order[i]
			}
		}
	}
	out: matrix[3, 3]f64
	for c in 0 ..< 3 {
		for r in 0 ..< 3 {
			out[r, c] = v[r, order[c]]
		}
	}
	x := [3]f64{out[0, 0], out[1, 0], out[2, 0]}
	y := [3]f64{out[0, 1], out[1, 1], out[2, 1]}
	z := hull_cross(x, y)
	out[0, 2], out[1, 2], out[2, 2] = z.x, z.y, z.z
	return out
}

// The s&box surfaces a material's name suggests, most specific first.
@(private = "file")
SURFACE_WORDS := [?][2]string {
	{"cardboard", "cardboard"},
	{"carton", "cardboard"},
	{"paper", "cardboard"},
	{"sheet_metal", "metal.sheet"},
	{"sheetmetal", "metal.sheet"},
	{"corrugated", "metal.sheet"},
	{"tin", "metal.sheet"},
	{"plywood", "wood.sheet"},
	{"rubber", "rubber"},
	{"tire", "rubber"},
	{"tyre", "rubber"},
	{"glass", "glass"},
	{"window", "glass"},
	{"crystal", "glass"},
	{"ice", "glass"},
	{"ceramic", "ceramic"},
	{"porcelain", "ceramic"},
	{"pottery", "ceramic"},
	{"terracotta", "ceramic"},
	{"plastic", "plastic"},
	{"polymer", "plastic"},
	{"vinyl", "plastic"},
	{"metal", "metal"},
	{"steel", "metal"},
	{"iron", "metal"},
	{"chrome", "metal"},
	{"alumin", "metal"},
	{"copper", "metal"},
	{"brass", "metal"},
	{"bronze", "metal"},
	{"gold", "metal"},
	{"silver", "metal"},
	{"rust", "metal"},
	{"pipe", "metal"},
	{"wood", "wood"},
	{"timber", "wood"},
	{"plank", "wood"},
	{"oak", "wood"},
	{"pine", "wood"},
	{"birch", "wood"},
	{"walnut", "wood"},
	{"bark", "wood"},
	{"log", "wood"},
	{"crate", "wood"},
	{"concrete", "concrete"},
	{"cement", "concrete"},
	{"stone", "concrete"},
	{"rock", "concrete"},
	{"brick", "concrete"},
	{"marble", "concrete"},
	{"granite", "concrete"},
	{"asphalt", "concrete"},
	{"plaster", "concrete"},
	{"cobble", "concrete"},
	{"pavement", "concrete"},
	{"tile", "concrete"},
	{"fabric", "fabric"},
	{"cloth", "fabric"},
	{"cotton", "fabric"},
	{"leather", "fabric"},
	{"carpet", "fabric"},
	{"rug", "fabric"},
	{"curtain", "fabric"},
	{"textile", "fabric"},
	{"cushion", "fabric"},
	{"grass", "grass"},
	{"foliage", "grass"},
	{"leaf", "grass"},
	{"leaves", "grass"},
	{"moss", "grass"},
	{"dirt", "dirt"},
	{"mud", "dirt"},
	{"soil", "dirt"},
	{"sand", "dirt"},
	{"ground", "dirt"},
	{"water", "water"},
	{"flesh", "flesh"},
	{"skin", "flesh"},
}

// The surface a material's name suggests ("default" when nothing does).
surface_guess :: proc(material: string) -> string {
	name := strings.to_lower(material, context.temp_allocator)
	for w in SURFACE_WORDS {
		if surface_word(name, w[0]) {
			return w[1]
		}
	}
	return "default"
}

// Whether a name has the word. One of three letters must stand by itself: an
// office is not of ice, nor a painting of tin.
@(private = "file")
surface_word :: proc(name, word: string) -> bool {
	if len(word) > 3 {
		return strings.contains(name, word)
	}
	letter :: proc(s: string, i: int) -> bool {
		return i >= 0 && i < len(s) && s[i] >= 'a' && s[i] <= 'z'
	}
	for from := 0; from < len(name); {
		at := strings.index(name[from:], word)
		if at < 0 {
			return false
		}
		at += from
		if !letter(name, at - 1) && !letter(name, at + len(word)) {
			return true
		}
		from = at + 1
	}
	return false
}

// The surfaces s&box ships with: what a guess may name.
COLLISION_SURFACES := [?]string{"default", "cardboard", "ceramic", "concrete", "dirt", "fabric", "flesh", "glass", "grass", "metal", "metal.sheet", "plastic", "plastic.sheet", "rubber", "water", "wood", "wood.sheet"}

// The shapes as ModelDoc nodes, in the mesh files' units (model units over
// node_scale, ModelDoc's ScaleAndMirror), on no bone. Hulls are named after
// name in [A-Za-z0-9_]: ModelDoc leaves a shape whose name has a hyphen
// ("siege-tower_hull0") out of the ScaleAndMirror, so it compiles at the
// mesh files' size.
collision_modeldoc :: proc(shapes: []Collision_Shape, node_scale: f32, name: string, allocator := context.allocator) -> vmdl.Physics {
	context.allocator = allocator
	k := node_scale > 0 ? 1 / node_scale : 1
	stem := sanitize_clip_name(name, context.temp_allocator)
	out := make([]vmdl.Physics_Shape, len(shapes))
	for s, i in shapes {
		o := vmdl.Physics_Shape {
			surface = s.surface,
			tags    = s.tags,
		}
		switch s.kind {
		case .Hull:
			o.class = .Hull
			o.name = len(shapes) > 1 ? strings.concatenate({stem, "_hull", itoa(i)}) : strings.concatenate({stem, "_hull"})
			o.points = make([][3]f32, len(s.points))
			for p, j in s.points {
				o.points[j] = p * k
			}
		case .Box:
			o.class = .Box
			o.origin = s.origin * k
			o.dimensions = s.dimensions * k
			o.angles = qangle(linalg.quaternion_from_matrix3_f32(s.axes))
		case .Sphere:
			o.class = .Sphere
			o.point0, o.point1, o.radius = s.point0 * k, s.point1 * k, s.radius * k
		case .Capsule:
			o.class = .Capsule
			o.point0, o.point1, o.radius = s.point0 * k, s.point1 * k, s.radius * k
		}
		out[i] = o
	}
	return {shapes = out}
}

@(private = "file")
itoa :: proc(i: int) -> string {
	buffer: [24]byte
	n := i
	at := len(buffer)
	for {
		at -= 1
		buffer[at] = byte('0' + n % 10)
		n /= 10
		if n == 0 {
			break
		}
	}
	return strings.clone(string(buffer[at:]))
}
