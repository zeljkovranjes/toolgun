// Face shapes: a head prepared for deformation transfer. Every mesh's
// vertices are welded by position (UV seams, hard edges and the seam of
// mirrored halves become one point), turned into a canonical frame (Y up,
// Z the way the face looks, X the character's left, the file's units), split
// into connected parts (skin, eyes, teeth, tongue, lashes and brows) and
// limited to the head when the mesh is a whole character.
package domain

import "core:math"
import "core:math/linalg"
import "core:slice"
import "core:strings"

// What a connected part of a head is, and so how its shapes are carried over.
Face_Part :: enum u8 {
	// The face's surface: deformation transfer.
	Skin,
	// Eyeballs: turned rigidly, as the source's turn.
	Eye_Left,
	Eye_Right,
	// Upper teeth stay with the skull; lower teeth and the tongue follow the jaw.
	Teeth_Upper,
	Teeth_Lower,
	Tongue,
	// Lashes, brows, hair, beards and other cards on the skin: they ride the
	// skin under them.
	Attached,
	// Far from the face (a body's clothes): not moved.
	Other,
}

FACE_PART_NAMES := [Face_Part]string {
	.Skin        = "skin",
	.Eye_Left    = "left eye",
	.Eye_Right   = "right eye",
	.Teeth_Upper = "upper teeth",
	.Teeth_Lower = "lower teeth",
	.Tongue      = "tongue",
	.Attached    = "on the skin",
	.Other       = "not moved",
}

// Parts in the command line's words (--part NAME=KIND).
FACE_PART_KEYS := [Face_Part]string {
	.Skin        = "skin",
	.Eye_Left    = "eye-l",
	.Eye_Right   = "eye-r",
	.Teeth_Upper = "teeth-upper",
	.Teeth_Lower = "teeth-lower",
	.Tongue      = "tongue",
	.Attached    = "attached",
	.Other       = "other",
}

// Which way a file's face looks; Auto finds it.
Face_Front :: enum u8 {
	Auto,
	Pos_X,
	Neg_X,
	Pos_Y,
	Neg_Y,
	Pos_Z,
	Neg_Z,
}

FACE_FRONT_NAMES := [Face_Front]string {
	.Auto  = "auto",
	.Pos_X = "+x",
	.Neg_X = "-x",
	.Pos_Y = "+y",
	.Neg_Y = "-y",
	.Pos_Z = "+z",
	.Neg_Z = "-z",
}

Face_Component :: struct {
	part:      Face_Part,
	// The mesh and material it comes from (the first triangle's).
	mesh:      int,
	name:      string,
	material:  string,
	points:    int,
	triangles: int,
	center:    [3]f32,
	low, high: [3]f32,
	// Chosen by name, or by place and shape.
	by_name:   bool,
}

Face_Head :: struct {
	// Welded points in the canonical frame (file units).
	points:     [][3]f32,
	normals:    [][3]f32,
	triangles:  [][3]i32,
	// Per input mesh, its vertices' welded point (-1 for a mesh left out).
	point_of:   [][]i32,
	// Per triangle, the mesh it came from.
	mesh_of:    []i32,
	component:  []i32,
	components: []Face_Component,
	part:       []Face_Part,
	// Points on an open edge (a neck cut, the rim of an eye hole).
	boundary:   []bool,
	// Points of the head (all of them for a head on its own; above the
	// neck for a whole character).
	in_head:    []bool,
	// Neighbours along edges: points of i at neighbor_list[neighbor_offsets[i]:][..].
	neighbor_offsets: []i32,
	neighbor_list:    []i32,
	// Canonical = rotation * (file - origin).
	rotation:   matrix[3, 3]f32,
	origin:     [3]f32,
	front:      Face_Front,
	// The head's height and width (top of the head to its lowest point,
	// left to right) in file units.
	height:     f32,
	width:      f32,
	center:     [3]f32,
	// The head's bounds in the canonical frame.
	low, high:  [3]f32,
	// Per side (left, right), the eye's centre of turning and radius in the
	// canonical frame (zero without an eye), and whether the eye is a ball
	// (a sphere fits it) rather than a flat or painted shape.
	eye_centers: [2][3]f32,
	eye_radii:   [2]f32,
	eye_round:   [2]bool,
}

// The canonical frame of a file whose up axis is up and whose face looks
// along front (Auto is not allowed here).
face_frame :: proc(up: Up_Axis, front: Face_Front) -> matrix[3, 3]f32 {
	y := face_up_vector(up)
	z := face_front_vector(front)
	x := linalg.cross(y, z)
	return {x.x, x.y, x.z, y.x, y.y, y.z, z.x, z.y, z.z}
}

@(private = "file")
face_up_vector :: proc(up: Up_Axis) -> [3]f32 {
	switch up {
	case .X:
		return {1, 0, 0}
	case .Z:
		return {0, 0, 1}
	case .Y:
	}
	return {0, 1, 0}
}

@(private = "file")
face_front_vector :: proc(front: Face_Front) -> [3]f32 {
	switch front {
	case .Pos_X:
		return {1, 0, 0}
	case .Neg_X:
		return {-1, 0, 0}
	case .Pos_Y:
		return {0, 1, 0}
	case .Neg_Y:
		return {0, -1, 0}
	case .Neg_Z:
		return {0, 0, -1}
	case .Pos_Z, .Auto:
	}
	return {0, 0, 1}
}

// The fronts possible with an up axis: the four horizontal directions.
@(private = "file")
fronts_for :: proc(up: Up_Axis) -> [4]Face_Front {
	switch up {
	case .X:
		return {.Pos_Z, .Neg_Z, .Pos_Y, .Neg_Y}
	case .Z:
		return {.Pos_X, .Neg_X, .Pos_Y, .Neg_Y}
	case .Y:
	}
	return {.Pos_Z, .Neg_Z, .Pos_X, .Neg_X}
}

Face_Head_Options :: struct {
	up:            Up_Axis,
	front:         Face_Front,
	// Meshes left out (a source's meshes without shapes): skipped entirely.
	skip:          []bool,
	// The skeleton, to find the head of a whole character (nil for none).
	skeleton:      ^Skeleton,
	// Per-component part overrides by mesh or material name, lower case.
	overrides:     []Face_Part_Override,
}

Face_Part_Override :: struct {
	name: string,
	part: Face_Part,
}

// Welds, frames and splits the meshes of a head.
face_head_make :: proc(meshes: []Mesh, materials: []Material, options: Face_Head_Options, allocator := context.allocator) -> (head: Face_Head, error: string) {
	context.allocator = allocator
	// Bounds of everything, for the weld's tolerance.
	low, high := [3]f32{math.F32_MAX, math.F32_MAX, math.F32_MAX}, [3]f32{-math.F32_MAX, -math.F32_MAX, -math.F32_MAX}
	total := 0
	for m, i in meshes {
		if i < len(options.skip) && options.skip[i] {
			continue
		}
		for p in m.positions {
			low = linalg.min(low, p)
			high = linalg.max(high, p)
		}
		total += len(m.positions)
	}
	if total == 0 {
		return {}, "no mesh to read a face from"
	}
	diagonal := linalg.length(high - low)
	tolerance := max(diagonal * 1e-5, 1e-9)

	// Weld: points within the tolerance of each other become one.
	Cell :: [3]i32
	cells := make(map[Cell][dynamic]i32, total, context.temp_allocator)
	points := make([dynamic][3]f32, 0, total)
	head.point_of = make([][]i32, len(meshes))
	for m, i in meshes {
		head.point_of[i] = make([]i32, len(m.positions))
		if i < len(options.skip) && options.skip[i] {
			slice.fill(head.point_of[i], -1)
			continue
		}
		for p, v in m.positions {
			c := Cell{i32(math.floor(p.x / tolerance)), i32(math.floor(p.y / tolerance)), i32(math.floor(p.z / tolerance))}
			found := i32(-1)
			search: for dx in -1 ..= 1 {
				for dy in -1 ..= 1 {
					for dz in -1 ..= 1 {
						if list, ok := cells[c + {i32(dx), i32(dy), i32(dz)}]; ok {
							for k in list {
								if linalg.length2(points[k] - p) <= tolerance * tolerance {
									found = k
									break search
								}
							}
						}
					}
				}
			}
			if found < 0 {
				found = i32(len(points))
				append(&points, p)
				list := cells[c] or_else make([dynamic]i32, 0, 2, context.temp_allocator)
				append(&list, found)
				cells[c] = list
			}
			head.point_of[i][v] = found
		}
	}
	n := len(points)

	// Triangles on welded points; those the weld collapsed are dropped.
	triangles := make([dynamic][3]i32, 0, total * 2)
	mesh_of := make([dynamic]i32, 0, total * 2)
	material_of := make([dynamic]i32, 0, total * 2, context.temp_allocator)
	for m, i in meshes {
		if i < len(options.skip) && options.skip[i] {
			continue
		}
		for part in m.parts {
			for t := part.first; t + 2 < part.first + part.count; t += 3 {
				a, b, c := head.point_of[i][m.indices[t]], head.point_of[i][m.indices[t + 1]], head.point_of[i][m.indices[t + 2]]
				if a == b || b == c || a == c {
					continue
				}
				append(&triangles, [3]i32{a, b, c})
				append(&mesh_of, i32(i))
				append(&material_of, i32(part.material))
			}
		}
	}
	head.triangles = triangles[:]
	head.mesh_of = mesh_of[:]

	// Components: triangles joined by shared points.
	parent := make([]i32, n, context.temp_allocator)
	for &p, i in parent {
		p = i32(i)
	}
	find :: proc(parent: []i32, i: i32) -> i32 {
		r := i
		for parent[r] != r {
			r = parent[r]
		}
		for k := i; parent[k] != r; {
			next := parent[k]
			parent[k] = r
			k = next
		}
		return r
	}
	for t in head.triangles {
		a, b, c := find(parent, t[0]), find(parent, t[1]), find(parent, t[2])
		parent[b] = a
		parent[find(parent, c)] = a
	}
	head.component = make([]i32, n)
	index_of := make(map[i32]i32, 64, context.temp_allocator)
	components := make([dynamic]Face_Component)
	for i in 0 ..< n {
		r := find(parent, i32(i))
		k, seen := index_of[r]
		if !seen {
			k = i32(len(components))
			index_of[r] = k
			append(&components, Face_Component{mesh = -1, low = {math.F32_MAX, math.F32_MAX, math.F32_MAX}, high = {-math.F32_MAX, -math.F32_MAX, -math.F32_MAX}})
		}
		head.component[i] = k
	}
	for t, i in head.triangles {
		c := &components[head.component[t[0]]]
		c.triangles += 1
		if c.mesh < 0 {
			c.mesh = int(head.mesh_of[i])
			c.name = meshes[c.mesh].name
			if m := int(material_of[i]); m >= 0 && m < len(materials) {
				c.material = materials[m].name
			}
		}
	}

	// Frame: up from the file, the front found unless given (from the
	// components' centres in the file's frame).
	for p, i in points {
		c := &components[head.component[i]]
		c.points += 1
		c.center += p
	}
	for &c in components {
		if c.points > 0 {
			c.center /= f32(c.points)
		}
	}
	head.front = options.front
	if head.front == .Auto {
		head.front = find_front(points[:], components[:], meshes, options.skeleton, options.up)
	}
	head.rotation = face_frame(options.up, head.front)
	head.origin = 0
	for &p in points {
		p = head.rotation * p
	}
	head.points = points[:]
	for &c in components {
		c.center = head.rotation * c.center
	}
	for p, i in head.points {
		c := &components[head.component[i]]
		c.low = linalg.min(c.low, p)
		c.high = linalg.max(c.high, p)
	}
	head.components = components[:]
	head.normals = face_normals(head.points, head.triangles)
	face_neighbors(&head)
	head.boundary = face_boundary(head.points, head.triangles)

	// The head of a whole character: above its neck.
	head.in_head = make([]bool, n)
	find_head_region(&head, meshes, options.skeleton)
	if !classify_parts(&head, options.overrides) {
		return head, "the head has no height"
	}
	return head, ""
}

// The head's bounds, height, width and centre from its points in the head
// that are of a part (skin), or all of them when none is.
@(private = "file")
head_bounds :: proc(head: ^Face_Head, skin_only: bool) {
	head.low, head.high = {math.F32_MAX, math.F32_MAX, math.F32_MAX}, {-math.F32_MAX, -math.F32_MAX, -math.F32_MAX}
	for p, i in head.points {
		if head.in_head[i] && (!skin_only || head.components[head.component[i]].part == .Skin) {
			head.low = linalg.min(head.low, p)
			head.high = linalg.max(head.high, p)
		}
	}
	head.height = head.high.y - head.low.y
	head.width = head.high.x - head.low.x
	head.center = (head.low + head.high) * 0.5
}

// Area-weighted point normals.
face_normals :: proc(points: [][3]f32, triangles: [][3]i32, allocator := context.allocator) -> [][3]f32 {
	normals := make([][3]f32, len(points), allocator)
	for t in triangles {
		a, b, c := points[t[0]], points[t[1]], points[t[2]]
		n := linalg.cross(b - a, c - a)
		normals[t[0]] += n
		normals[t[1]] += n
		normals[t[2]] += n
	}
	for &n in normals {
		n = linalg.normalize0(n)
	}
	return normals
}

@(private = "file")
face_neighbors :: proc(head: ^Face_Head) {
	n := len(head.points)
	Edge :: [2]i32
	edges := make([dynamic]Edge, 0, len(head.triangles) * 3, context.temp_allocator)
	for t in head.triangles {
		for k in 0 ..< 3 {
			a, b := t[k], t[(k + 1) % 3]
			append(&edges, Edge{min(a, b), max(a, b)})
		}
	}
	slice.sort_by(edges[:], proc(a, b: Edge) -> bool {return a[0] < b[0] || a[0] == b[0] && a[1] < b[1]})
	unique := make([dynamic]Edge, 0, len(edges), context.temp_allocator)
	for e, i in edges {
		if i == 0 || e != edges[i - 1] {
			append(&unique, e)
		}
	}
	counts := make([]i32, n + 1, context.temp_allocator)
	for e in unique {
		counts[e[0]] += 1
		counts[e[1]] += 1
	}
	head.neighbor_offsets = make([]i32, n + 1)
	for i in 0 ..< n {
		head.neighbor_offsets[i + 1] = head.neighbor_offsets[i] + counts[i]
	}
	head.neighbor_list = make([]i32, head.neighbor_offsets[n])
	fill := make([]i32, n, context.temp_allocator)
	for e in unique {
		head.neighbor_list[head.neighbor_offsets[e[0]] + fill[e[0]]] = e[1]
		fill[e[0]] += 1
		head.neighbor_list[head.neighbor_offsets[e[1]] + fill[e[1]]] = e[0]
		fill[e[1]] += 1
	}
}

// A point's neighbours along edges.
face_neighbors_of :: proc(head: ^Face_Head, i: int) -> []i32 {
	return head.neighbor_list[head.neighbor_offsets[i]:head.neighbor_offsets[i + 1]]
}

// Points on an edge only one triangle uses.
face_boundary :: proc(points: [][3]f32, triangles: [][3]i32, allocator := context.allocator) -> []bool {
	Edge :: [2]i32
	count := make(map[Edge]i32, len(triangles) * 2, context.temp_allocator)
	for t in triangles {
		for k in 0 ..< 3 {
			a, b := t[k], t[(k + 1) % 3]
			e := Edge{min(a, b), max(a, b)}
			count[e] = (count[e] or_else 0) + 1
		}
	}
	boundary := make([]bool, len(points), allocator)
	for e, c in count {
		if c == 1 {
			boundary[e[0]] = true
			boundary[e[1]] = true
		}
	}
	return boundary
}

// Lower-case name tests for a component's mesh and material.
@(private = "file")
named :: proc(c: Face_Component, words: ..string) -> bool {
	for w in words {
		if contains_fold(c.name, w) || contains_fold(c.material, w) {
			return true
		}
	}
	return false
}

@(private = "file")
contains_fold :: proc(s, word: string) -> bool {
	lower := strings.to_lower(s, context.temp_allocator)
	return strings.contains(lower, word)
}

// What a component is named as, or Skin when its name says nothing.
@(private = "file")
part_by_name :: proc(c: Face_Component) -> (part: Face_Part, ok: bool) {
	switch {
	case named(c, "lash", "brow", "eyeline", "eye_line", "hair", "beard", "mustache", "moustache", "stubble", "eyeshadow", "blush", "cheek_", "highlight", "tear"):
		return .Attached, true
	case named(c, "tongue"):
		return .Tongue, true
	case named(c, "lowerteeth", "lower_teeth", "teeth_lower", "teeth_down", "teethlower", "teethdown", "bottomteeth", "teeth_bottom"):
		return .Teeth_Lower, true
	case named(c, "upperteeth", "upper_teeth", "teeth_upper", "teeth_up", "teethupper", "teethup", "topteeth", "teeth_top"):
		return .Teeth_Upper, true
	case named(c, "teeth", "tooth", "gum", "dental"):
		// Which jaw by place, once the mouth is known.
		return .Teeth_Upper, true
	case named(c, "eyeball", "eye_ball", "iris", "pupil", "cornea", "sclera", "eyewhite", "eye_white", "eyes", "eye_l", "eye_r", "eyeleft", "eyeright", "lefteye", "righteye", "eye"):
		if named(c, "eyelid", "eye_lid", "eyesocket", "eyebag") {
			return .Skin, false
		}
		return .Eye_Left, true
	}
	return .Skin, false
}

// Parts by name first (eyes, teeth, tongue, lashes and hair); then the skin:
// the component with the most points in the head, three times over when it
// carries on below the head (a body's skin through the neck) and when its
// mesh or material is named as skin; then, measured on the skin, the eyes:
// the largest mirrored pair of round parts sunk into the face's upper half
// (glasses float in front of it), with the small parts inside each (irises,
// highlights). The rest of the head rides the skin (hair, helmets, lashes),
// and what lies outside the head is not moved.
@(private = "file")
classify_parts :: proc(head: ^Face_Head, overrides: []Face_Part_Override) -> bool {
	head_bounds(head, false)
	if head.height <= 0 {
		return false
	}
	in_head := make([]int, len(head.components), context.temp_allocator)
	out_of_head := make([]int, len(head.components), context.temp_allocator)
	for _, i in head.points {
		if head.in_head[i] {
			in_head[head.component[i]] += 1
		} else {
			out_of_head[head.component[i]] += 1
		}
	}
	decided := make([]bool, len(head.components), context.temp_allocator)
	for &c, i in head.components {
		for o in overrides {
			if strings.equal_fold(o.name, c.name) || strings.equal_fold(o.name, c.material) {
				c.part, c.by_name, decided[i] = o.part, true, true
			}
		}
		if !decided[i] {
			if part, ok := part_by_name(c); ok {
				c.part, c.by_name, decided[i] = part, true, true
			}
		}
	}
	skin_named :: proc(c: Face_Component) -> bool {
		return named(c, "head", "face", "skin", "body")
	}
	score :: proc(c: Face_Component, in_head, out_of_head: int) -> int {
		s := in_head
		if out_of_head > in_head / 8 {
			s *= 3
		}
		if skin_named(c) {
			s *= 3
		}
		return s
	}
	skin := -1
	for c, i in head.components {
		if decided[i] && c.part != .Skin || in_head[i] == 0 {
			continue
		}
		if skin < 0 || score(c, in_head[i], out_of_head[i]) > score(head.components[skin], in_head[skin], out_of_head[skin]) {
			skin = i
		}
	}
	if skin < 0 {
		return false
	}
	head.components[skin].part = .Skin
	decided[skin] = true
	// Other large parts named as skin (a face mesh beside a body's), when
	// their mesh or material is not the skin's own: at least half its size
	// in the head (a face's small painted features share a "face" material).
	main := head.components[skin]
	for &c, i in head.components {
		if !decided[i] && skin_named(c) && (c.name != main.name || c.material != main.material) && in_head[i] * 2 >= in_head[skin] {
			c.part, c.by_name, decided[i] = .Skin, true, true
		}
	}
	// The rest rides the skin, or is not moved outside the head, unless it
	// turns out to be an eye below.
	for &c, i in head.components {
		if !decided[i] {
			c.part = in_head[i] == 0 ? .Other : .Attached
		}
	}
	// Measured on the skin from here on.
	head_bounds(head, true)
	if head.height <= 0 {
		head_bounds(head, false)
	}
	front := skin_front_grid(head)

	// Eyes: named ones go by side; else the best mirrored pair.
	named_eyes := false
	for &c in head.components {
		if c.by_name && (c.part == .Eye_Left || c.part == .Eye_Right) {
			c.part = c.center.x >= head.center.x ? .Eye_Left : .Eye_Right
			named_eyes = true
		}
	}
	if !named_eyes {
		is_eye := make([]bool, len(head.components), context.temp_allocator)
		for _, i in head.components {
			is_eye[i] = !decided[i] && in_head[i] > 0 && eye_like(head, front, i)
		}
		best, best_a, best_b := f32(-1), -1, -1
		for a in 0 ..< len(head.components) {
			ca := head.components[a]
			if !is_eye[a] || ca.center.x <= head.center.x {
				continue
			}
			for b in 0 ..< len(head.components) {
				cb := head.components[b]
				if !is_eye[b] || cb.center.x >= head.center.x {
					continue
				}
				ea, eb := ca.high - ca.low, cb.high - cb.low
				mirror := abs((ca.center.x - head.center.x) + (cb.center.x - head.center.x)) + abs(ca.center.y - cb.center.y) + abs(ca.center.z - cb.center.z) + abs(ea.x - eb.x) + abs(ea.y - eb.y)
				size := ea.x + eb.x
				if mirror < head.width * 0.08 && size > best {
					best, best_a, best_b = size, a, b
				}
			}
		}
		if best_a >= 0 {
			head.components[best_a].part = .Eye_Left
			head.components[best_b].part = .Eye_Right
			decided[best_a], decided[best_b] = true, true
			// Small parts inside an eye (irises, pupils, highlights) are of it.
			for &c, i in head.components {
				if decided[i] {
					continue
				}
				for e in ([2]int{best_a, best_b}) {
					eye := head.components[e]
					margin := (eye.high - eye.low) * 0.15
					if c.points < eye.points * 2 && linalg.all(linalg.greater_than_equal(c.low, eye.low - margin)) && linalg.all(linalg.less_than_equal(c.high, eye.high + margin)) {
						c.part, decided[i] = eye.part, true
					}
				}
			}
		}
	}
	head.part = make([]Face_Part, len(head.points))
	for &p, i in head.part {
		p = head.components[head.component[i]].part
	}
	for side in 0 ..< 2 {
		head.eye_centers[side], head.eye_radii[side], head.eye_round[side] = eye_center(head, side == 0 ? .Eye_Left : .Eye_Right)
	}
	return head.height > 0
}

// The front of the skin seen from ahead: the head's skin triangles in
// buckets over its width and height, to find the most forward skin over a
// place exactly.
FRONT_CELLS :: 128

@(private)
Front_Grid :: struct {
	head:      ^Face_Head,
	low, size: [2]f32,
	// The triangles over bucket k: list[offsets[k]:offsets[k + 1]].
	offsets:   []i32,
	list:      []i32,
}

@(private)
skin_front_grid :: proc(head: ^Face_Head) -> (g: ^Front_Grid) {
	g = new(Front_Grid, context.temp_allocator)
	g.head = head
	g.low = head.low.xy
	g.size = linalg.max(head.high.xy - head.low.xy, [2]f32{1e-6, 1e-6}) / FRONT_CELLS
	g.offsets = make([]i32, FRONT_CELLS * FRONT_CELLS + 1, context.temp_allocator)
	span :: proc(g: ^Front_Grid, t: [3]i32) -> (x0, x1, y0, y1: int, ok: bool) {
		h := g.head
		if h.components[h.component[t[0]]].part != .Skin || !h.in_head[t[0]] {
			return
		}
		a, b, c := h.points[t[0]], h.points[t[1]], h.points[t[2]]
		low, high := linalg.min(a.xy, b.xy, c.xy), linalg.max(a.xy, b.xy, c.xy)
		x0, x1 = max(int((low.x - g.low.x) / g.size.x), 0), min(int((high.x - g.low.x) / g.size.x), FRONT_CELLS - 1)
		y0, y1 = max(int((low.y - g.low.y) / g.size.y), 0), min(int((high.y - g.low.y) / g.size.y), FRONT_CELLS - 1)
		return x0, x1, y0, y1, x0 <= x1 && y0 <= y1
	}
	for t in head.triangles {
		if x0, x1, y0, y1, ok := span(g, t); ok {
			for y in y0 ..= y1 {
				for x in x0 ..= x1 {
					g.offsets[y * FRONT_CELLS + x + 1] += 1
				}
			}
		}
	}
	for k in 0 ..< FRONT_CELLS * FRONT_CELLS {
		g.offsets[k + 1] += g.offsets[k]
	}
	g.list = make([]i32, g.offsets[FRONT_CELLS * FRONT_CELLS], context.temp_allocator)
	fill := make([]i32, FRONT_CELLS * FRONT_CELLS, context.temp_allocator)
	for t, i in head.triangles {
		if x0, x1, y0, y1, ok := span(g, t); ok {
			for y in y0 ..= y1 {
				for x in x0 ..= x1 {
					k := y * FRONT_CELLS + x
					g.list[g.offsets[k] + fill[k]] = i32(i)
					fill[k] += 1
				}
			}
		}
	}
	return
}

// The depth of the most forward skin over (p.x, p.y) (ok false where there
// is no skin).
@(private)
skin_front_at :: proc(g: ^Front_Grid, p: [3]f32) -> (z: f32, ok: bool) {
	x, y := int((p.x - g.low.x) / g.size.x), int((p.y - g.low.y) / g.size.y)
	if p.x < g.low.x || p.y < g.low.y || x >= FRONT_CELLS || y >= FRONT_CELLS {
		return
	}
	k := y * FRONT_CELLS + x
	z = -math.F32_MAX
	for t in g.list[g.offsets[k]:g.offsets[k + 1]] {
		tri := g.head.triangles[t]
		a, b, c := g.head.points[tri[0]], g.head.points[tri[1]], g.head.points[tri[2]]
		area := (b.x - a.x) * (c.y - a.y) - (c.x - a.x) * (b.y - a.y)
		if abs(area) < 1e-24 {
			continue
		}
		u := ((b.x - p.x) * (c.y - p.y) - (c.x - p.x) * (b.y - p.y)) / area
		v := ((c.x - p.x) * (a.y - p.y) - (a.x - p.x) * (c.y - p.y)) / area
		w := 1 - u - v
		if u >= -1e-5 && v >= -1e-5 && w >= -1e-5 {
			z = max(z, u * a.z + v * b.z + w * c.z)
		}
	}
	return z, z > -math.F32_MAX
}

// Could be an eye: small, round seen from the front, off the midline in the
// upper front of the head, and sunk into the face: most of its points that
// have skin in front of them are not ahead of that skin (glasses and decals
// float in front of the face).
@(private = "file")
eye_like :: proc(head: ^Face_Head, front: ^Front_Grid, component: int) -> bool {
	c := head.components[component]
	e := c.high - c.low
	if e.x > head.width * 0.35 || e.x < head.width * 0.03 || e.y < e.x * 0.4 || e.y > e.x * 2.5 {
		return false
	}
	off := abs(c.center.x - head.center.x)
	if off < head.width * 0.05 || off > head.width * 0.45 || c.center.y < head.low.y + head.height * 0.35 || c.center.z < head.center.z {
		return false
	}
	tolerance := head.height * 0.01
	over, ahead := 0, 0
	for p, i in head.points {
		if head.component[i] != i32(component) {
			continue
		}
		if z, ok := skin_front_at(front, p); ok {
			over += 1
			if p.z > z + tolerance {
				ahead += 1
			}
		}
	}
	return ahead * 2 <= over
}

// An eye's centre of turning and radius: the sphere through its largest
// part's points (round); a flat part (a painted disc) turns about a point
// behind it by its half width.
@(private = "file")
eye_center :: proc(head: ^Face_Head, part: Face_Part) -> (center: [3]f32, radius: f32, round: bool) {
	largest := -1
	for c, i in head.components {
		if c.part == part && (largest < 0 || c.points > head.components[largest].points) {
			largest = i
		}
	}
	if largest < 0 {
		return
	}
	c := head.components[largest]
	e := c.high - c.low
	half := max(e.x, e.y) * 0.5
	fallback := [3]f32{c.center.x, c.center.y, c.high.z - half}
	// A long capsule or a flat disc is a painted or cartoon eye, not an
	// eyeball: a sphere fits its end, which lids cannot close over.
	if max(e.x, e.y) > min(e.x, e.y) * 1.5 {
		return fallback, half, false
	}
	// Least squares: |p|^2 = 2 p.c + k, around the part's centre.
	ata: matrix[4, 4]f64
	atb: [4]f64
	for p, i in head.points {
		if head.component[i] != i32(largest) {
			continue
		}
		q := linalg.to_f64(p - c.center)
		row := [4]f64{2 * q.x, 2 * q.y, 2 * q.z, 1}
		r := linalg.dot(q, q)
		for a in 0 ..< 4 {
			for b in 0 ..< 4 {
				ata[a, b] += row[a] * row[b]
			}
			atb[a] += row[a] * r
		}
	}
	if abs(linalg.determinant(ata)) < 1e-30 {
		return fallback, half, false
	}
	s := linalg.inverse(ata) * atb
	r2 := s[3] + s[0] * s[0] + s[1] * s[1] + s[2] * s[2]
	if r2 <= 0 || math.sqrt(r2) > f64(half) * 1.6 {
		return fallback, half, false
	}
	return c.center + {f32(s[0]), f32(s[1]), f32(s[2])}, f32(math.sqrt(r2)), true
}

// Splits named teeth into upper and lower by height once the mouth line is
// known, and takes unnamed small parts inside the mouth as teeth. A tooth
// that stands out past the lips (a goblin's tusk, a vampire's fang) belongs
// to the jaw it grows from: its points crowd at its root, so its centre lies
// on the root's side of its middle.
face_assign_mouth_parts :: proc(head: ^Face_Head, mouth: [3]f32, mouth_width: f32) {
	for &c in head.components {
		// Behind the lips, about the mouth's height and no wider than it (a
		// mouth painted on the lips' front is not inside it).
		inside := abs(c.center.x - mouth.x) < mouth_width * 0.6 && abs(c.center.y - mouth.y) < mouth_width * 0.5 && c.high.z < mouth.z - mouth_width * 0.02 && c.high.x - c.low.x < mouth_width * 1.6
		lower := c.center.y < mouth.y
		if c.high.z >= mouth.z - mouth_width * 0.02 && c.high.y - c.low.y > 1e-6 {
			lower = c.center.y < (c.low.y + c.high.y) * 0.5
		}
		switch {
		case c.part == .Teeth_Upper && c.by_name && !named(c, "upper", "_up", "top"):
			c.part = lower ? .Teeth_Lower : .Teeth_Upper
			// One mesh for both jaws: its components split by height above.
		case c.part == .Attached && !c.by_name && inside:
			c.part = lower ? .Teeth_Lower : .Teeth_Upper
		}
	}
	for &p, i in head.part {
		p = head.components[head.component[i]].part
	}
}

// The way the face looks: where a skeleton's toes point from its feet (the
// toe bones, else the skin the feet carry, which reaches further forward
// than back), else the eyes' side when eyes are named, else the side the
// nose sticks out on (the midline's front ahead of the cheeks' at mid-head),
// the denser half of the head breaking a tie.
@(private = "file")
find_front :: proc(points: [][3]f32, components: []Face_Component, meshes: []Mesh, skeleton: ^Skeleton, up: Up_Axis) -> Face_Front {
	fronts := fronts_for(up)
	y := face_up_vector(up)
	low, high := [3]f32{math.F32_MAX, math.F32_MAX, math.F32_MAX}, [3]f32{-math.F32_MAX, -math.F32_MAX, -math.F32_MAX}
	for p in points {
		low = linalg.min(low, p)
		high = linalg.max(high, p)
	}
	center := (low + high) * 0.5
	height := linalg.dot(high - low, y)
	top := linalg.dot(high, y)
	horizontal := linalg.length((high - low) - y * height)
	body := height > horizontal * 2.2
	band := body ? height * 0.13 : height

	// Toes ahead of feet.
	if skeleton != nil && len(skeleton.bones) > 0 {
		world := make([]Transform, len(skeleton.bones), context.temp_allocator)
		model_rest_world(skeleton^, world)
		ahead: [3]f32
		count := 0
		for b, i in skeleton.bones {
			lower := lower_name(b.name)
			if !contains_word(lower, "toe") || b.parent < 0 {
				continue
			}
			parent := lower_name(skeleton.bones[b.parent].name)
			if contains_word(parent, "foot") || contains_word(parent, "ankle") {
				d := world[i].translation - world[b.parent].translation
				ahead += d - y * linalg.dot(d, y)
				count += 1
			}
		}
		// No toe bones: the skin each foot bone (and the bones under it)
		// carries lies mostly ahead of its ankle.
		if count < 2 {
			ahead, count = {}, 0
			for b, i in skeleton.bones {
				lower := lower_name(b.name)
				if !contains_word(lower, "foot") || contains_word(lower, "pole") || contains_word(lower, "ik") {
					continue
				}
				under := make([]bool, len(skeleton.bones), context.temp_allocator)
				under[i] = true
				for c, k in skeleton.bones {
					if c.parent >= 0 && under[c.parent] {
						under[k] = true
					}
				}
				sum: [3]f32
				carried := 0
				for m in meshes {
					if len(m.joints) != len(m.positions) {
						continue
					}
					for v in 0 ..< len(m.positions) {
						w: f32 = 0
						for k in 0 ..< 4 {
							if int(m.joints[v][k]) < len(under) && under[m.joints[v][k]] {
								w += m.weights[v][k]
							}
						}
						if w >= 0.5 {
							sum += m.positions[v]
							carried += 1
						}
					}
				}
				if carried >= 4 {
					d := sum / f32(carried) - world[i].translation
					ahead += linalg.normalize0(d - y * linalg.dot(d, y))
					count += 1
				}
			}
		}
		if count >= 2 && linalg.length(ahead) > 1e-6 {
			best, best_dot := fronts[0], f32(-2)
			direction := linalg.normalize(ahead)
			for f in fronts {
				if d := linalg.dot(face_front_vector(f), direction); d > best_dot {
					best, best_dot = f, d
				}
			}
			if best_dot > 0.7 {
				return best
			}
		}
	}

	head_center: [3]f32
	head_count := 0
	for p in points {
		if linalg.dot(p, y) > top - band {
			head_center += p
			head_count += 1
		}
	}
	head_center = head_count > 0 ? head_center / f32(head_count) : center
	// Eyes by name.
	eye_sum: [3]f32
	eye_count := 0
	for c in components {
		if part, ok := part_by_name(c); ok && (part == .Eye_Left || part == .Eye_Right) && linalg.dot(c.center, y) > top - band {
			eye_sum += c.center
			eye_count += 1
		}
	}
	if eye_count > 0 {
		best, best_dot := fronts[0], f32(-math.F32_MAX)
		for f in fronts {
			if d := linalg.dot(eye_sum / f32(eye_count) - head_center, face_front_vector(f)); d > best_dot {
				best, best_dot = f, d
			}
		}
		if best_dot > 0 {
			return best
		}
	}
	// The nose: at mid-head, the midline's front ahead of the cheeks'.
	head_low := top - band
	head_height := band
	if body {
		head_low = top - band
	} else {
		head_low = linalg.dot(low, y)
	}
	best, best_score := fronts[0], f32(-math.F32_MAX)
	for f in fronts {
		axis := face_front_vector(f)
		side := linalg.cross(y, axis)
		width: f32 = 0
		for p in points {
			if h := linalg.dot(p, y); h > head_low + head_height * 0.3 && h < head_low + head_height * 0.75 {
				width = max(width, abs(linalg.dot(p - head_center, side)))
			}
		}
		mid, cheek := f32(-math.F32_MAX), f32(-math.F32_MAX)
		ahead := 0
		for p in points {
			h := linalg.dot(p, y)
			if h < head_low + head_height * 0.25 || h > head_low + head_height * 0.8 {
				continue
			}
			across := abs(linalg.dot(p - head_center, side))
			forward := linalg.dot(p - head_center, axis)
			if across < width * 0.08 {
				mid = max(mid, forward)
			} else if across > width * 0.35 && across < width * 0.6 {
				cheek = max(cheek, forward)
			}
			ahead += forward > 0 ? 1 : -1
		}
		score: f32 = 0
		if mid > -math.F32_MAX && cheek > -math.F32_MAX {
			score = (mid - cheek) / max(width, 1e-6)
		}
		score += 0.05 * f32(ahead) / f32(max(head_count, 1))
		if score > best_score {
			best, best_score = f, score
		}
	}
	return best
}

@(private = "file")
lower_name :: proc(name: string) -> string {
	return strings.to_lower(name, context.temp_allocator)
}

@(private = "file")
contains_word :: proc(s, word: string) -> bool {
	return strings.contains(s, word)
}

@(private = "file")
model_rest_world :: proc(skeleton: Skeleton, out: []Transform) {
	for b, i in skeleton.bones {
		out[i] = b.parent >= 0 ? transform_mul_rest(out[b.parent], b.rest) : b.rest
	}
}

@(private = "file")
transform_mul_rest :: proc(parent, child: Transform) -> Transform {
	return {translation = parent.translation + linalg.quaternion128_mul_vector3(parent.rotation, parent.scale * child.translation), rotation = parent.rotation * child.rotation, scale = parent.scale * child.scale}
}

// The head of a whole character: the points its head bone (and the bones
// under it) carry, else the top seventh of a figure whose top is much
// narrower than the whole (standing, or in a T or A pose). A head alone is
// all head.
@(private = "file")
find_head_region :: proc(head: ^Face_Head, meshes: []Mesh, skeleton: ^Skeleton) {
	low, high := [3]f32{math.F32_MAX, math.F32_MAX, math.F32_MAX}, [3]f32{-math.F32_MAX, -math.F32_MAX, -math.F32_MAX}
	for p in head.points {
		low = linalg.min(low, p)
		high = linalg.max(high, p)
	}
	height := high.y - low.y
	// Bones under the head bone.
	under: []bool
	if skeleton != nil && len(skeleton.bones) > 0 {
		head_bone := -1
		for b, i in skeleton.bones {
			lower := strings.to_lower(b.name, context.temp_allocator)
			if strings.has_suffix(lower, "head") || lower == "head" || strings.has_suffix(lower, "head_jnt") {
				head_bone = i
				break
			}
		}
		if head_bone >= 0 {
			under = make([]bool, len(skeleton.bones), context.temp_allocator)
			under[head_bone] = true
			for b, i in skeleton.bones {
				if b.parent >= 0 && under[b.parent] {
					under[i] = true
				}
			}
		}
	}
	marked := 0
	if under != nil {
		for m, mi in meshes {
			if len(m.joints) != len(m.positions) {
				continue
			}
			for v in 0 ..< len(m.positions) {
				p := head.point_of[mi][v]
				if p < 0 {
					continue
				}
				w: f32 = 0
				for k in 0 ..< 4 {
					if int(m.joints[v][k]) < len(under) && under[m.joints[v][k]] {
						w += m.weights[v][k]
					}
				}
				if w >= 0.5 && !head.in_head[p] {
					head.in_head[p] = true
					marked += 1
				}
			}
		}
	}
	if marked >= 50 {
		// Meshes bound to no head bone (eyeballs and teeth placed under
		// nodes beside the head's) belong to the head when they lie inside
		// it.
		in_low, in_high := [3]f32{math.F32_MAX, math.F32_MAX, math.F32_MAX}, [3]f32{-math.F32_MAX, -math.F32_MAX, -math.F32_MAX}
		for p, i in head.points {
			if head.in_head[i] {
				in_low = linalg.min(in_low, p)
				in_high = linalg.max(in_high, p)
			}
		}
		for _, mi in meshes {
			inside := true
			for p in head.point_of[mi] {
				if p >= 0 && (head.in_head[p] || linalg.any(linalg.less_than(head.points[p], in_low)) || linalg.any(linalg.greater_than(head.points[p], in_high))) {
					inside = false
					break
				}
			}
			if inside {
				for p in head.point_of[mi] {
					if p >= 0 {
						head.in_head[p] = true
					}
				}
			}
		}
		return
	}
	if face_is_body(head.points, low, high) {
		for p, i in head.points {
			head.in_head[i] = p.y > high.y - height * 0.14
		}
	} else {
		slice.fill(head.in_head, true)
	}
}

// A whole figure rather than a head: much taller than wide, or its top
// (the head) much narrower than its widest (arms out, a body below).
face_is_body :: proc(points: [][3]f32, low, high: [3]f32) -> bool {
	height := high.y - low.y
	width := max(high.x - low.x, high.z - low.z)
	if height > width * 2.2 {
		return true
	}
	top_low, top_high := [2]f32{math.F32_MAX, math.F32_MAX}, [2]f32{-math.F32_MAX, -math.F32_MAX}
	for p in points {
		if p.y > high.y - height * 0.14 {
			top_low = linalg.min(top_low, p.xz)
			top_high = linalg.max(top_high, p.xz)
		}
	}
	top := max(top_high.x - top_low.x, top_high.y - top_low.y)
	return height > width * 0.9 && top < width * 0.45
}
