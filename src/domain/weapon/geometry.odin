package weapon

import "core:math"
import "core:slice"
import "core:strings"

Bounds :: struct {
	min, max: Vec3,
}

BOUNDS_EMPTY :: Bounds{{F32_MAX, F32_MAX, F32_MAX}, {-F32_MAX, -F32_MAX, -F32_MAX}}

b_center :: #force_inline proc "contextless" (b: Bounds) -> Vec3 {return (b.min + b.max) * 0.5}
b_size :: #force_inline proc "contextless" (b: Bounds) -> Vec3 {return b.max - b.min}
b_empty :: #force_inline proc "contextless" (b: Bounds) -> bool {return b.min.x > b.max.x}

b_add :: #force_inline proc "contextless" (b: Bounds, p: Vec3) -> Bounds {
	return {vmin(b.min, p), vmax(b.max, p)}
}

b_union :: proc "contextless" (b, o: Bounds) -> Bounds {
	return b_empty(o) ? b : Bounds{vmin(b.min, o.min), vmax(b.max, o.max)}
}

b_dist_sq :: proc "contextless" (b: Bounds, p: Vec3) -> f32 {
	d := vmax({0, 0, 0}, vmax(b.min - p, p - b.max))
	return length_sq(d)
}

b_intersect :: proc "contextless" (b: Bounds, origin, inv_dir: Vec3, max_t: f32) -> f32 {
	t1 := (b.min - origin) * inv_dir
	t2 := (b.max - origin) * inv_dir
	tmin := vmin(t1, t2)
	tmax := vmax(t1, t2)
	enter := max(max(tmin.x, tmin.y), max(tmin.z, 0))
	exit := min(min(tmax.x, tmax.y), min(tmax.z, max_t))
	return enter <= exit ? enter : -1
}

Texture_Channel :: enum u8 {
	All,
	R,
	G,
	B,
	A,
}

// A texture a material uses: a file, or bytes the file embeds.
Texture_Ref :: struct {
	file_path: string,
	bytes:     []byte,
	extension: string,
	name:      string,
	// Several maps share the image's channels (glTF metallic-roughness).
	packed:    bool,
	channel:   Texture_Channel,
}

texture_valid :: proc "contextless" (t: Texture_Ref) -> bool {
	return t.file_path != "" || t.bytes != nil
}

Material_Info :: struct {
	name:              string,
	base_color:        Vec4,
	base_color_texture: Texture_Ref,
	normal_texture:    Texture_Ref,
	roughness_texture: Texture_Ref,
	metalness_texture: Texture_Ref,
	ao_texture:        Texture_Ref,
	emissive_texture:  Texture_Ref,
	opacity_texture:   Texture_Ref,
	alpha_cutoff:      Maybe(f32),
	translucent:       bool,
	double_sided:      bool,
	roughness:         f32,
	metalness:         f32,
	// The normal map is DirectX style (green down, as Unreal and Source 1
	// write them); s&box reads OpenGL style (green up), so the bake flips it.
	normal_directx:    bool,
}

MATERIAL_DEFAULT :: Material_Info {
	name       = "default",
	base_color = {1, 1, 1, 1},
	roughness  = 1,
}

// File name after the last slash or backslash.
file_name_of :: proc(path: string) -> string {
	cut := max(strings.last_index_byte(path, '/'), strings.last_index_byte(path, '\\'))
	return cut >= 0 ? path[cut + 1:] : path
}

extension_of :: proc(path: string, allocator := context.allocator) -> string {
	file := file_name_of(path)
	dot := strings.last_index_byte(file, '.')
	return dot >= 0 ? strings.to_lower(file[dot:], allocator) : ""
}

// Lower-case letters and digits, the rest _, runs collapsed (TextureRef.SafeName).
texture_safe_name :: proc(raw: string, allocator := context.allocator) -> string {
	file := file_name_of(raw)
	if dot := strings.last_index_byte(file, '.'); dot > 0 {
		file = file[:dot]
	}
	b := strings.builder_make(context.temp_allocator)
	last_underscore := false
	for c in strings.to_lower(file, context.temp_allocator) {
		ok := (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')
		if ok {
			strings.write_rune(&b, c)
			last_underscore = false
		} else if !last_underscore {
			strings.write_byte(&b, '_')
			last_underscore = true
		}
	}
	s := strings.trim(strings.to_string(b), "_")
	return strings.clone(s == "" ? "texture" : s, allocator)
}

texture_from_file :: proc(path: string, allocator := context.allocator) -> Texture_Ref {
	return {file_path = strings.clone(path, allocator), extension = extension_of(path, allocator), name = texture_safe_name(path, allocator)}
}

texture_from_bytes :: proc(bytes: []byte, extension, name: string, allocator := context.allocator) -> Texture_Ref {
	e := strings.to_lower(strings.trim_space(extension), context.temp_allocator)
	switch e {
	case "image/png":
		e = ".png"
	case "image/jpeg", "image/jpg":
		e = ".jpg"
	case "image/webp":
		e = ".webp"
	}
	if len(e) > 0 && e[0] != '.' {
		e = strings.concatenate({".", e}, context.temp_allocator)
	}
	if len(e) <= 1 {
		e = ".png"
		if len(bytes) >= 3 && bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF {
			e = ".jpg"
		}
	}
	return {bytes = bytes, extension = strings.clone(e, allocator), name = texture_safe_name(name, allocator)}
}

// A triangle mesh with a dominant bone per vertex, parts and materials.
Tri_Mesh :: struct {
	positions:         []Vec3,
	indices:           []i32,
	vertex_bone:       []i32,
	triangle_part:     []i32,
	part_names:        []string,
	// Per corner; nil when the file has none.
	corner_normals:    []Vec3,
	corner_uvs:        []Vec2,
	triangle_material: []i32,
	materials:         []Material_Info,
	// Up to four bone influences per vertex for export; nil when rigid.
	joints:            [][4]i32,
	weights:           [][4]f32,
	bounds:            Bounds,
}

triangle_count :: #force_inline proc "contextless" (m: Tri_Mesh) -> int {
	return len(m.indices) / 3
}

triangle :: #force_inline proc "contextless" (m: Tri_Mesh, t: int) -> (a, b, c: Vec3) {
	return m.positions[m.indices[t * 3]], m.positions[m.indices[t * 3 + 1]], m.positions[m.indices[t * 3 + 2]]
}

face_normal :: proc "contextless" (m: Tri_Mesh, t: int) -> Vec3 {
	a, b, c := triangle(m, t)
	n := cross(b - a, c - a)
	l := length(n)
	return l > 1e-12 ? n / l : Vec3{}
}

// b when b and c agree, else a (TriMesh.TriangleBone).
triangle_bone :: #force_inline proc "contextless" (m: Tri_Mesh, t: int) -> int {
	a := m.vertex_bone[m.indices[t * 3]]
	b := m.vertex_bone[m.indices[t * 3 + 1]]
	c := m.vertex_bone[m.indices[t * 3 + 2]]
	return int(b == c ? b : a)
}

mesh_bounds :: proc "contextless" (positions: []Vec3) -> Bounds {
	b := BOUNDS_EMPTY
	for p in positions {
		b = b_add(b, p)
	}
	return b
}

// Smooth corner normals: corners at one position average the faces within
// the angle (area weighted); the file's own normals when it has them.
ensure_normals :: proc(m: Tri_Mesh, smoothing_angle: f32 = 60, allocator := context.allocator) -> []Vec3 {
	if m.corner_normals != nil {
		return m.corner_normals
	}
	tris := triangle_count(m)
	area := make([]Vec3, tris, context.temp_allocator)
	unit := make([]Vec3, tris, context.temp_allocator)
	for t in 0 ..< tris {
		a, b, c := triangle(m, t)
		n := cross(b - a, c - a)
		area[t] = n
		l := length(n)
		unit[t] = l > 1e-20 ? n / l : Vec3{}
	}
	groups := make(map[Vec3][dynamic]int, len(m.positions), context.temp_allocator)
	for idx, c in m.indices {
		p := m.positions[idx]
		list, ok := &groups[p]
		if !ok {
			groups[p] = make([dynamic]int, 0, 6, context.temp_allocator)
			list = &groups[p]
		}
		append(list, c)
	}
	cos_limit := math.cos(rad(clamp(smoothing_angle, 0, 180)))
	out := make([]Vec3, len(m.indices), allocator)
	for _, list in groups {
		huge := len(list) > 256
		for c in list {
			own := unit[c / 3]
			sum: Vec3
			if !huge {
				for o in list {
					other := o / 3
					if other == c / 3 || dot(own, unit[other]) >= cos_limit {
						sum += area[other]
					}
				}
			} else {
				sum = area[c / 3]
			}
			l := length(sum)
			out[c] = l > 1e-20 ? sum / l : (length_sq(own) > 0 ? own : UNIT_Z)
		}
	}
	return out
}

// The mesh with new positions and bones, normals turned per vertex.
mesh_with_vertices :: proc(m: Tri_Mesh, positions: []Vec3, vertex_bone: []i32, vertex_rotation: []Quat, allocator := context.allocator) -> Tri_Mesh {
	out := m
	out.positions = positions
	out.vertex_bone = vertex_bone
	if m.corner_normals != nil && vertex_rotation != nil {
		out.corner_normals = make([]Vec3, len(m.corner_normals), allocator)
		for n, c in m.corner_normals {
			r := rotate(vertex_rotation[m.indices[c]], n)
			l := length(r)
			out.corner_normals[c] = l > 1e-20 && is_finite(l) ? r / l : n
		}
	}
	out.bounds = mesh_bounds(positions)
	return out
}

// ---- BVH ----

@(private = "file")
BVH_LEAF :: 6

Bvh_Node :: struct {
	box:         Bounds,
	left, right: i32,
	start, count: i32,
}

Mesh_Bvh :: struct {
	mesh:      ^Tri_Mesh,
	nodes:     []Bvh_Node,
	order:     []i32,
	centroids: []Vec3,
	normals:   []Vec3,
}

Mesh_Hit :: struct {
	distance: f32,
	triangle: int,
	point:    Vec3,
	normal:   Vec3,
}

Surface_Point :: struct {
	point:    Vec3,
	normal:   Vec3,
	distance: f32,
	triangle: int,
	inside:   bool,
}

bvh_empty :: #force_inline proc "contextless" (b: Mesh_Bvh) -> bool {
	return len(b.order) == 0
}

// A BVH over the mesh's triangles, or only those of filter.
bvh_build :: proc(mesh: ^Tri_Mesh, filter: []int = nil, allocator := context.allocator) -> Mesh_Bvh {
	context.allocator = allocator
	b := Mesh_Bvh{mesh = mesh}
	n := triangle_count(mesh^)
	if filter != nil {
		b.order = make([]i32, len(filter))
		for t, i in filter {
			b.order[i] = i32(t)
		}
	} else {
		b.order = make([]i32, n)
		for i in 0 ..< n {
			b.order[i] = i32(i)
		}
	}
	b.centroids = make([]Vec3, n)
	b.normals = make([]Vec3, n)
	for t in 0 ..< n {
		x, y, z := triangle(mesh^, t)
		b.centroids[t] = (x + y + z) / 3
		b.normals[t] = face_normal(mesh^, t)
	}
	nodes := make([dynamic]Bvh_Node, 0, max(1, 2 * len(b.order) / BVH_LEAF + 2))
	if len(b.order) > 0 {
		bvh_split(&b, &nodes, 0, len(b.order))
	}
	b.nodes = nodes[:]
	return b
}

@(private = "file")
tri_bounds :: proc "contextless" (m: Tri_Mesh, t: int) -> Bounds {
	a, b, c := triangle(m, t)
	return {vmin(a, vmin(b, c)), vmax(a, vmax(b, c))}
}

@(private = "file")
bvh_split :: proc(b: ^Mesh_Bvh, nodes: ^[dynamic]Bvh_Node, start, count: int) -> int {
	box := BOUNDS_EMPTY
	cbox := BOUNDS_EMPTY
	for i in start ..< start + count {
		t := int(b.order[i])
		box = b_union(box, tri_bounds(b.mesh^, t))
		cbox = b_add(cbox, b.centroids[t])
	}
	index := len(nodes)
	if count <= BVH_LEAF {
		append(nodes, Bvh_Node{box, -1, -1, i32(start), i32(count)})
		return index
	}
	size := b_size(cbox)
	axis := size.x > size.y ? (size.x > size.z ? 0 : 2) : (size.y > size.z ? 1 : 2)
	Ctx :: struct {
		c:    []Vec3,
		axis: int,
	}
	ctx := Ctx{b.centroids, axis}
	context.user_ptr = &ctx
	slice.sort_by(b.order[start:start + count], proc(x, y: i32) -> bool {
		k := (^Ctx)(context.user_ptr)
		return k.c[x][k.axis] < k.c[y][k.axis]
	})
	append(nodes, Bvh_Node{})
	half := count / 2
	left := bvh_split(b, nodes, start, half)
	right := bvh_split(b, nodes, start + half, count - half)
	nodes[index] = {box, i32(left), i32(right), i32(start), i32(count)}
	return index
}

// Möller-Trumbore, two-sided; t > 1e-5.
ray_triangle :: proc "contextless" (o, d, a, b, c: Vec3) -> (t: f32, ok: bool) {
	e1 := b - a
	e2 := c - a
	p := cross(d, e2)
	det := dot(e1, p)
	if abs(det) < 1e-10 {
		return 0, false
	}
	inv := 1 / det
	s := o - a
	u := dot(s, p) * inv
	if u < 0 || u > 1 {
		return 0, false
	}
	q := cross(s, e1)
	v := dot(d, q) * inv
	if v < 0 || u + v > 1 {
		return 0, false
	}
	t = dot(e2, q) * inv
	return t, t > 1e-5
}

// Ericson, Real-Time Collision Detection 5.1.5.
closest_on_triangle :: proc "contextless" (p, a, b, c: Vec3) -> Vec3 {
	ab := b - a
	ac := c - a
	ap := p - a
	d1 := dot(ab, ap)
	d2 := dot(ac, ap)
	if d1 <= 0 && d2 <= 0 {return a}
	bp := p - b
	d3 := dot(ab, bp)
	d4 := dot(ac, bp)
	if d3 >= 0 && d4 <= d3 {return b}
	vc := d1 * d4 - d3 * d2
	if vc <= 0 && d1 >= 0 && d3 <= 0 {
		return a + ab * (d1 / (d1 - d3))
	}
	cp := p - c
	d5 := dot(ab, cp)
	d6 := dot(ac, cp)
	if d6 >= 0 && d5 <= d6 {return c}
	vb := d5 * d2 - d1 * d6
	if vb <= 0 && d2 >= 0 && d6 <= 0 {
		return a + ac * (d2 / (d2 - d6))
	}
	va := d3 * d6 - d5 * d4
	if va <= 0 && d4 - d3 >= 0 && d5 - d6 >= 0 {
		return b + (c - b) * ((d4 - d3) / (d4 - d3 + (d5 - d6)))
	}
	denom := 1 / (va + vb + vc)
	v := vb * denom
	w := vc * denom
	return a + ab * v + ac * w
}

bvh_raycast :: proc(b: Mesh_Bvh, origin, direction_in: Vec3, max_distance: f32 = F32_MAX, two_sided := true) -> (hit: Mesh_Hit, ok: bool) {
	if bvh_empty(b) || length_sq(direction_in) < 1e-12 {
		return
	}
	direction := normalize(direction_in)
	inv := Vec3{1 / direction.x, 1 / direction.y, 1 / direction.z}
	best_t := max_distance
	stack := make([dynamic]i32, 0, 64, context.temp_allocator)
	append(&stack, 0)
	for len(stack) > 0 {
		node := b.nodes[pop(&stack)]
		if b_intersect(node.box, origin, inv, best_t) < 0 {
			continue
		}
		if node.left < 0 {
			for i in node.start ..< node.start + node.count {
				t := int(b.order[i])
				x, y, z := triangle(b.mesh^, t)
				dist, hit_ok := ray_triangle(origin, direction, x, y, z)
				if !hit_ok || dist > best_t {
					continue
				}
				n := b.normals[t]
				if !two_sided && dot(n, direction) > 0 {
					continue
				}
				best_t = dist
				hit = {dist, t, origin + direction * dist, dot(n, direction) > 0 ? -n : n}
				ok = true
			}
			continue
		}
		append(&stack, node.left)
		append(&stack, node.right)
	}
	return
}

bvh_raycast_all :: proc(b: Mesh_Bvh, origin, direction_in: Vec3, max_distance: f32, allocator := context.temp_allocator) -> []Mesh_Hit {
	hits := make([dynamic]Mesh_Hit, allocator)
	if bvh_empty(b) || length_sq(direction_in) < 1e-12 {
		return hits[:]
	}
	direction := normalize(direction_in)
	inv := Vec3{1 / direction.x, 1 / direction.y, 1 / direction.z}
	stack := make([dynamic]i32, 0, 64, context.temp_allocator)
	append(&stack, 0)
	for len(stack) > 0 {
		node := b.nodes[pop(&stack)]
		if b_intersect(node.box, origin, inv, max_distance) < 0 {
			continue
		}
		if node.left < 0 {
			for i in node.start ..< node.start + node.count {
				t := int(b.order[i])
				x, y, z := triangle(b.mesh^, t)
				if dist, hit_ok := ray_triangle(origin, direction, x, y, z); hit_ok && dist <= max_distance {
					append(&hits, Mesh_Hit{dist, t, origin + direction * dist, b.normals[t]})
				}
			}
			continue
		}
		append(&stack, node.left)
		append(&stack, node.right)
	}
	slice.stable_sort_by(hits[:], proc(x, y: Mesh_Hit) -> bool {return x.distance < y.distance})
	return hits[:]
}

bvh_closest :: proc(b: Mesh_Bvh, p: Vec3, max_distance: f32 = F32_MAX) -> (sp: Surface_Point, ok: bool) {
	if bvh_empty(b) {
		return
	}
	best_sq := max_distance >= F32_MAX ? F32_MAX : max_distance * max_distance
	best_tri := -1
	best_point: Vec3
	stack := make([dynamic]i32, 0, 64, context.temp_allocator)
	append(&stack, 0)
	for len(stack) > 0 {
		node := b.nodes[pop(&stack)]
		if b_dist_sq(node.box, p) > best_sq {
			continue
		}
		if node.left < 0 {
			for i in node.start ..< node.start + node.count {
				t := int(b.order[i])
				x, y, z := triangle(b.mesh^, t)
				q := closest_on_triangle(p, x, y, z)
				d := length_sq(q - p)
				if d < best_sq {
					best_sq = d
					best_tri = t
					best_point = q
				}
			}
			continue
		}
		l := b_dist_sq(b.nodes[node.left].box, p)
		r := b_dist_sq(b.nodes[node.right].box, p)
		if l < r {
			append(&stack, node.right, node.left)
		} else {
			append(&stack, node.left, node.right)
		}
	}
	if best_tri < 0 {
		return
	}
	dist := math.sqrt(best_sq)
	normal := b.normals[best_tri]
	offset := p - best_point
	inside := dist > 1e-5 && dot(offset, normal) < 0
	outward := dist > 1e-5 ? (inside ? -offset / dist : offset / dist) : normal
	return {best_point, dot(outward, normal) < 0 ? normal : outward, dist, best_tri, inside}, true
}

@(private = "file")
PARITY_DIRECTIONS := [3]Vec3{{0.577, 0.211, 0.789}, {-0.613, 0.701, -0.364}, {0.143, -0.883, 0.447}}

bvh_inside :: proc(b: Mesh_Bvh, p: Vec3, max_distance: f32 = 1000) -> bool {
	if bvh_empty(b) {
		return false
	}
	votes := 0
	for d in PARITY_DIRECTIONS {
		if len(bvh_raycast_all(b, p, normalize(d), max_distance)) % 2 == 1 {
			votes += 1
		}
	}
	return votes >= 2
}

bvh_overlap :: proc(b: Mesh_Bvh, center: Vec3, radius: f32, allocator := context.temp_allocator) -> []int {
	out := make([dynamic]int, allocator)
	if bvh_empty(b) {
		return out[:]
	}
	r_sq := radius * radius
	stack := make([dynamic]i32, 0, 64, context.temp_allocator)
	append(&stack, 0)
	for len(stack) > 0 {
		node := b.nodes[pop(&stack)]
		if b_dist_sq(node.box, center) > r_sq {
			continue
		}
		if node.left < 0 {
			for i in node.start ..< node.start + node.count {
				t := int(b.order[i])
				x, y, z := triangle(b.mesh^, t)
				if length_sq(closest_on_triangle(center, x, y, z) - center) <= r_sq {
					append(&out, t)
				}
			}
			continue
		}
		append(&stack, node.left)
		append(&stack, node.right)
	}
	return out[:]
}

// ---- shape profile: slices along X ----

Shape_Profile :: struct {
	min_x:     f32,
	bin_width: f32,
	count:     int,
	bottom:    []f32,
	top:       []f32,
	// +Y
	left:      []f32,
	// -Y
	right:     []f32,
	samples:   []i32,
}

@(private = "file")
profile_make :: proc(min_x, width: f32, count: int, allocator := context.allocator) -> Shape_Profile {
	p := Shape_Profile {
		min_x     = min_x,
		bin_width = width,
		count     = count,
		bottom    = make([]f32, count, allocator),
		top       = make([]f32, count, allocator),
		left      = make([]f32, count, allocator),
		right     = make([]f32, count, allocator),
		samples   = make([]i32, count, allocator),
	}
	for i in 0 ..< count {
		p.bottom[i] = F32_MAX
		p.top[i] = -F32_MAX
		p.left[i] = -F32_MAX
		p.right[i] = F32_MAX
	}
	return p
}

p_has :: #force_inline proc "contextless" (p: Shape_Profile, bin: int) -> bool {
	return bin >= 0 && bin < p.count && p.samples[bin] > 0
}
p_x :: #force_inline proc "contextless" (p: Shape_Profile, bin: int) -> f32 {return p.min_x + (f32(bin) + 0.5) * p.bin_width}
p_max_x :: #force_inline proc "contextless" (p: Shape_Profile) -> f32 {return p.min_x + p.bin_width * f32(p.count)}
p_bin :: #force_inline proc "contextless" (p: Shape_Profile, x: f32) -> int {
	return clamp(int((x - p.min_x) / p.bin_width), 0, p.count - 1)
}
p_height :: #force_inline proc "contextless" (p: Shape_Profile, bin: int) -> f32 {
	return p_has(p, bin) ? p.top[bin] - p.bottom[bin] : 0
}
p_width :: #force_inline proc "contextless" (p: Shape_Profile, bin: int) -> f32 {
	return p_has(p, bin) ? p.left[bin] - p.right[bin] : 0
}

profile_build :: proc(mesh: Tri_Mesh, triangles: []int = nil, bin_width_in: f32 = 0.25, allocator := context.allocator) -> Shape_Profile {
	bin_width := bin_width_in
	tri_at :: proc(triangles: []int, i: int) -> int {return triangles != nil ? triangles[i] : i}
	n := triangles != nil ? len(triangles) : triangle_count(mesh)
	bounds := BOUNDS_EMPTY
	for i in 0 ..< n {
		a, b, c := triangle(mesh, tri_at(triangles, i))
		bounds = b_add(b_add(b_add(bounds, a), b), c)
	}
	if b_empty(bounds) {
		return profile_make(0, bin_width, 1, allocator)
	}
	len_x := max(b_size(bounds).x, bin_width)
	bin_width = max(bin_width, len_x / 400)
	count := max(1, int(math.ceil(len_x / bin_width)) + 1)
	p := profile_make(bounds.min.x, bin_width, count, allocator)
	for i in 0 ..< n {
		a, b, c := triangle(mesh, tri_at(triangles, i))
		// Stepped from the corner between the longest and the shortest
		// edge, at most 3/4 of a bin along each of its two edges: a long
		// thin triangle fills every bin it crosses at a cost that grows with
		// its length, not its square. (One step count for both edges,
		// capped at 64, left every third bin of the Sledgehammer's 24 in
		// handle empty and cut it into 1 in "handles".)
		ab, bc, ca := distance(a, b), distance(b, c), distance(c, a)
		if (ab >= bc) == (ab <= ca) {
			a, b, c = c, a, b
		} else if (ca >= ab) == (ca <= bc) {
			a, b, c = b, c, a
		}
		step := bin_width * 0.75
		su := clamp(int(math.ceil(distance(a, b) / step)), 1, 1024)
		sv := clamp(int(math.ceil(distance(a, c) / step)), 1, 1024)
		for u_i in 0 ..= su {
			u := f32(u_i) / f32(su)
			for v_i in 0 ..= sv {
				v := f32(v_i) / f32(sv)
				if u + v > 1 + 1e-5 {
					break
				}
				q := a + (b - a) * u + (c - a) * v
				bin := p_bin(p, q.x)
				p.samples[bin] += 1
				p.bottom[bin] = min(p.bottom[bin], q.z)
				p.top[bin] = max(p.top[bin], q.z)
				p.left[bin] = max(p.left[bin], q.y)
				p.right[bin] = min(p.right[bin], q.y)
			}
		}
	}
	return p
}

Profile_Value :: enum u8 {
	Bottom,
	Top,
	Left,
	Right,
	Height,
	Width,
	Mid_Z,
	Mid_Y,
}

p_value :: proc "contextless" (p: Shape_Profile, v: Profile_Value, bin: int) -> f32 {
	switch v {
	case .Bottom:
		return p.bottom[bin]
	case .Top:
		return p.top[bin]
	case .Left:
		return p.left[bin]
	case .Right:
		return p.right[bin]
	case .Height:
		return p_height(p, bin)
	case .Width:
		return p_width(p, bin)
	case .Mid_Z:
		return (p.top[bin] + p.bottom[bin]) * 0.5
	case .Mid_Y:
		return (p.left[bin] + p.right[bin]) * 0.5
	}
	return 0
}

p_percentile :: proc(p: Shape_Profile, v: Profile_Value, q: f32, from := 0, to := max(int)) -> f32 {
	values := make([dynamic]f32, context.temp_allocator)
	for i in max(0, from) ..= min(p.count - 1, to) {
		if p_has(p, i) {
			append(&values, p_value(p, v, i))
		}
	}
	if len(values) == 0 {
		return 0
	}
	slice.sort(values[:])
	return values[clamp(int(q * f32(len(values) - 1)), 0, len(values) - 1)]
}

p_median :: proc(p: Shape_Profile, v: Profile_Value, from := 0, to := max(int)) -> f32 {
	values := make([dynamic]f32, context.temp_allocator)
	for i in max(0, from) ..= min(p.count - 1, to) {
		if p_has(p, i) {
			append(&values, p_value(p, v, i))
		}
	}
	if len(values) == 0 {
		return 0
	}
	slice.sort(values[:])
	return values[len(values) / 2]
}

// ---- grip surfaces ----

Grip_Surface :: struct {
	contact:         Vec3,
	normal:          Vec3,
	axis:            Vec3,
	center:          Vec3,
	depth:           f32,
	width:           f32,
	clearance:       f32,
	extent_back:     f32,
	extent_forward:  f32,
	nearby_triangles: int,
	nearby_parts:    []string,
	triangle:        int,
}

surface_radius :: proc "contextless" (s: Grip_Surface) -> f32 {
	return max(0.15, (s.depth + s.width) * 0.25)
}

surface_frame :: proc "contextless" (s: Grip_Surface) -> Quat {
	return from_axes(s.axis, cross(s.normal, s.axis))
}

PATCH_RADIUS :: f32(2.2)

surface_from_ray :: proc(bvh: Mesh_Bvh, origin, direction: Vec3, axis_hint: Maybe(Vec3) = nil) -> (Grip_Surface, bool) {
	hit, ok := bvh_raycast(bvh, origin, direction)
	if !ok {
		return {}, false
	}
	return surface_measure(bvh, hit.point, hit.normal, hit.triangle, axis_hint), true
}

surface_from_point :: proc(bvh: Mesh_Bvh, near: Vec3, axis_hint: Maybe(Vec3) = nil) -> (Grip_Surface, bool) {
	c, ok := bvh_closest(bvh, near)
	if !ok {
		return {}, false
	}
	normal := face_normal(bvh.mesh^, c.triangle)
	if c.distance > 1e-3 && dot(near - c.point, normal) < 0 {
		normal = -normal
	}
	return surface_measure(bvh, c.point, normal, c.triangle, axis_hint), true
}

surface_measure :: proc(bvh: Mesh_Bvh, contact, normal_in: Vec3, tri: int, axis_hint: Maybe(Vec3) = nil) -> Grip_Surface {
	normal := safe_normalize(normal_in, UNIT_Z)
	axis := surface_principal_axis(bvh, contact, normal, axis_hint)
	depth := surface_thickness(bvh, contact, -normal, 12)
	center := contact - normal * (depth * 0.5)
	binormal := safe_normalize(cross(normal, axis), perpendicular(normal))
	width := surface_span(bvh, center, binormal, 12)
	if width <= 0 {
		width = depth
	}
	clearance := surface_clearance(bvh, contact, normal, 8)
	back := surface_run_length(bvh, center, -axis, normal, depth, 14)
	forward := surface_run_length(bvh, center, axis, normal, depth, 14)
	nearby := bvh_overlap(bvh, contact, 3.5)
	parts := make([dynamic]string)
	for t in nearby {
		name := bvh.mesh.part_names[bvh.mesh.triangle_part[t]]
		if !slice.contains(parts[:], name) {
			append(&parts, name)
		}
	}
	return {contact, normal, axis, center, depth, width, clearance, back, forward, len(nearby), parts[:], tri}
}

surface_principal_axis :: proc(bvh: Mesh_Bvh, contact, normal: Vec3, hint: Maybe(Vec3)) -> Vec3 {
	mesh := bvh.mesh^
	tris := bvh_overlap(bvh, contact, PATCH_RADIUS)
	Pw :: struct {
		p: Vec3,
		w: f32,
	}
	points := make([dynamic]Pw, context.temp_allocator)
	for t in tris {
		a, b, c := triangle(mesh, t)
		area := length(cross(b - a, c - a)) * 0.5
		if area <= 0 {
			continue
		}
		centroid := (a + b + c) / 3
		falloff := 1 - min(1, distance(centroid, contact) / PATCH_RADIUS)
		append(&points, Pw{centroid, area * falloff * falloff})
	}
	fallback: Vec3
	h, has_hint := hint.?
	if has_hint && length_sq(h - normal * dot(h, normal)) > 1e-6 {
		fallback = normalize(h - normal * dot(h, normal))
	} else {
		fallback = perpendicular(normal)
	}
	if len(points) < 3 {
		return fallback
	}
	total: f32
	for p in points {total += p.w}
	if total <= 0 {
		return fallback
	}
	mean: Vec3
	for p in points {mean += p.p * p.w}
	mean /= total
	cov: [3][3]f32
	for p in points {
		d := p.p - mean
		for i in 0 ..< 3 {
			for j in 0 ..< 3 {
				cov[i][j] += d[i] * d[j] * p.w
			}
		}
	}
	dir := fallback
	for _ in 0 ..< 32 {
		next := Vec3 {
			cov[0][0] * dir.x + cov[0][1] * dir.y + cov[0][2] * dir.z,
			cov[1][0] * dir.x + cov[1][1] * dir.y + cov[1][2] * dir.z,
			cov[2][0] * dir.x + cov[2][1] * dir.y + cov[2][2] * dir.z,
		}
		next -= normal * dot(next, normal)
		if length_sq(next) < 1e-12 {
			return fallback
		}
		dir = normalize(next)
	}
	if has_hint && dot(dir, h) < 0 {
		dir = -dir
	}
	return dir
}

surface_thickness :: proc(bvh: Mesh_Bvh, entry, dir: Vec3, max_d: f32) -> f32 {
	hit, ok := bvh_raycast(bvh, entry + dir * 0.01, dir, max_d)
	return ok ? hit.distance + 0.01 : 0.8
}

surface_span :: proc(bvh: Mesh_Bvh, center, dir: Vec3, max_d: f32) -> f32 {
	a, ok_a := bvh_raycast(bvh, center, dir, max_d)
	b, ok_b := bvh_raycast(bvh, center, -dir, max_d)
	if !ok_a || !ok_b {
		return 0
	}
	return a.distance + b.distance
}

surface_clearance :: proc(bvh: Mesh_Bvh, contact, normal: Vec3, max_d: f32) -> f32 {
	hit, ok := bvh_raycast(bvh, contact + normal * 0.02, normal, max_d)
	return ok ? hit.distance : max_d
}

surface_run_length :: proc(bvh: Mesh_Bvh, center, axis, normal: Vec3, depth, max_d: f32) -> f32 {
	STEP :: f32(0.25)
	run: f32
	for s := STEP; s <= max_d; s += STEP {
		c := center + axis * s
		outside := c + normal * (depth + 2)
		hit, ok := bvh_raycast(bvh, outside, -normal, depth + 4)
		if !ok {
			break
		}
		local := surface_thickness(bvh, hit.point, -normal, depth * 3 + 2)
		if local < depth * 0.45 || local > depth * 2.2 + 0.5 {
			break
		}
		run = s
	}
	return run
}
