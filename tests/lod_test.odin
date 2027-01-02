package tests

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem/virtual"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:testing"

import "../src/adapters"
import "../src/domain"
import "../src/formats/dmx"
import "../src/formats/model"
import "../src/formats/vmdl"
import "../src/usecases"

LOD_SPHERE_RINGS :: 16
LOD_SPHERE_SIDES :: 32
// The rings run from the north pole to 144° south of it, 9° apart: open
// below, the equator at ring 10.
LOD_SPHERE_CUT :: 144.0
LOD_SPHERE_EQUATOR :: 10

// A sphere of radius 10, open below 144° from its north pole (a border), with
// a UV seam at longitude 0 (two vertices there, u 0 and u 1), its north half
// one material and its south part another.
@(private = "file")
lod_sphere :: proc() -> domain.Mesh {
	columns := LOD_SPHERE_SIDES + 1
	count := (LOD_SPHERE_RINGS + 1) * columns
	m := domain.Mesh {
		name      = "sphere",
		positions = make([][3]f32, count),
		normals   = make([][3]f32, count),
		uvs       = make([][2]f32, count),
	}
	for r in 0 ..= LOD_SPHERE_RINGS {
		polar := f32(r) / LOD_SPHERE_RINGS * LOD_SPHERE_CUT * math.RAD_PER_DEG
		for s in 0 ..= LOD_SPHERE_SIDES {
			around := f32(s % LOD_SPHERE_SIDES) / LOD_SPHERE_SIDES * math.TAU
			n := [3]f32{math.sin(polar) * math.cos(around), math.sin(polar) * math.sin(around), math.cos(polar)}
			i := r * columns + s
			m.positions[i] = n * 10
			m.normals[i] = n
			m.uvs[i] = {f32(s) / LOD_SPHERE_SIDES, f32(r) / LOD_SPHERE_RINGS}
		}
	}
	indices := make([dynamic]u32)
	parts := make([dynamic]domain.Mesh_Part)
	for material in 0 ..< 2 {
		first := len(indices)
		for r in 0 ..< LOD_SPHERE_RINGS {
			if (r < LOD_SPHERE_EQUATOR) != (material == 0) {
				continue
			}
			for s in 0 ..< LOD_SPHERE_SIDES {
				a, b := u32(r * columns + s), u32(r * columns + s + 1)
				c, d := u32((r + 1) * columns + s + 1), u32((r + 1) * columns + s)
				// Counter-clockwise seen from outside.
				append(&indices, a, d, c, a, c, b)
			}
		}
		append(&parts, domain.Mesh_Part{first = first, count = len(indices) - first, material = material})
	}
	m.indices = indices[:]
	m.parts = parts[:]
	return m
}

@(private = "file")
Edge :: struct {
	a, b: [3]f32,
}

@(private = "file")
edge_of :: proc(p, q: [3]f32) -> Edge {
	less := p.x < q.x || p.x == q.x && (p.y < q.y || p.y == q.y && p.z < q.z)
	return less ? Edge{p, q} : Edge{q, p}
}

// Every level of a seamed, two-material, open mesh: fewer triangles each
// time, each vertex one of the source's, no face turned over or squashed, the
// open border one loop where it was, the seam's two sides kept together, and
// each material on its own side of their outline.
@(test)
lod_levels_keep_borders_seams_and_materials :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	mesh := lod_sphere()
	source_triangles := len(mesh.indices) / 3
	ratios := [?]f32{0.5, 0.25, 0.12}
	levels := domain.lod_simplify(mesh, {ratios = ratios[:]})
	if !testing.expect_value(t, len(levels), 3) {
		return
	}
	columns := LOD_SPHERE_SIDES + 1
	border_z := 10 * math.cos(f32(LOD_SPHERE_CUT) * math.RAD_PER_DEG)
	before := source_triangles
	worst: f32 = 0
	for level, li in levels {
		triangles := len(level.indices) / 3
		testing.expectf(t, triangles < before, "LOD%d keeps %d triangles of the %d before", li + 1, triangles, before)
		testing.expectf(t, level.limited || f32(triangles) <= ratios[li] * f32(source_triangles) * 1.15, "LOD%d keeps %d triangles for %.0f%%", li + 1, triangles, ratios[li] * 100)
		testing.expectf(t, level.error >= worst, "LOD%d's error %g is under the level before's %g", li + 1, level.error, worst)
		worst = level.error
		kept := make(map[u32]bool)
		for v in level.vertices {
			testing.expectf(t, int(v) < len(mesh.positions), "LOD%d has vertex %d, not one of the source's", li + 1, v)
			kept[v] = true
		}
		edges := make(map[Edge]int)
		for i := 0; i + 2 < len(level.indices); i += 3 {
			p := [3][3]f32{mesh.positions[level.vertices[level.indices[i]]], mesh.positions[level.vertices[level.indices[i + 1]]], mesh.positions[level.vertices[level.indices[i + 2]]]}
			face := linalg.cross(p[1] - p[0], p[2] - p[0])
			centre := (p[0] + p[1] + p[2]) / 3
			testing.expectf(t, linalg.length(face) > 1e-4, "LOD%d has a squashed triangle at %v", li + 1, centre)
			// Turned over, not merely standing on edge (a sliver between three
			// vertices of the kept material outline lies across it).
			testing.expectf(t, linalg.dot(linalg.normalize(face), linalg.normalize(centre)) > -0.05, "LOD%d has a triangle turned inwards at %v", li + 1, centre)
			for k in 0 ..< 3 {
				edges[edge_of(p[k], p[(k + 1) % 3])] += 1
			}
		}
		// Material 0 stays north of the equator, material 1 south of it.
		for part in level.parts {
			for i := part.first; i + 2 < part.first + part.count; i += 3 {
				z := (mesh.positions[level.vertices[level.indices[i]]].z + mesh.positions[level.vertices[level.indices[i + 1]]].z + mesh.positions[level.vertices[level.indices[i + 2]]].z) / 3
				if part.material == 0 {
					testing.expectf(t, z > -1e-3, "LOD%d has material 0 south of the equator (z %g)", li + 1, z)
				} else {
					testing.expectf(t, z < 1e-3, "LOD%d has material 1 north of the equator (z %g)", li + 1, z)
				}
			}
		}
		// The open border: on the cut ring, one loop (two border edges at each vertex).
		ends := make(map[[3]f32]int)
		for e, n in edges {
			testing.expectf(t, n <= 2, "LOD%d has an edge on %d triangles", li + 1, n)
			if n == 1 {
				ends[e.a] += 1
				ends[e.b] += 1
			}
		}
		testing.expectf(t, len(ends) >= 3, "LOD%d has no border left", li + 1)
		for p, n in ends {
			testing.expectf(t, abs(p.z - border_z) < 1e-3, "LOD%d has a hole: a border vertex at %v, off the cut", li + 1, p)
			testing.expectf(t, n == 2, "LOD%d's border meets itself at %v (%d border edges)", li + 1, p, n)
		}
		// The seam: a vertex on it is kept with its twin across the seam.
		for r in 1 ..< LOD_SPHERE_RINGS {
			a, b := u32(r * columns), u32(r * columns + LOD_SPHERE_SIDES)
			testing.expectf(t, kept[a] == kept[b], "LOD%d tears the UV seam at ring %d (u 0 kept %v, u 1 kept %v)", li + 1, r, kept[a], kept[b])
		}
		before = triangles
	}
}

// A faceted mesh (a normal per face) keeps face normals in every level, a
// vertex per corner.
@(test)
lod_level_of_a_faceted_mesh_has_face_normals :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	smooth := lod_sphere()
	// Every triangle its own corners, each with the triangle's normal.
	flat := domain.Mesh {
		positions = make([][3]f32, len(smooth.indices)),
		normals   = make([][3]f32, len(smooth.indices)),
		indices   = make([]u32, len(smooth.indices)),
		parts     = smooth.parts,
	}
	for i := 0; i + 2 < len(smooth.indices); i += 3 {
		p := [3][3]f32{smooth.positions[smooth.indices[i]], smooth.positions[smooth.indices[i + 1]], smooth.positions[smooth.indices[i + 2]]}
		n := linalg.normalize0(linalg.cross(p[1] - p[0], p[2] - p[0]))
		for k in 0 ..< 3 {
			flat.positions[i + k], flat.normals[i + k], flat.indices[i + k] = p[k], n, u32(i + k)
		}
	}
	ratios := [?]f32{0.5}
	levels := domain.lod_simplify(flat, {ratios = ratios[:]})
	if !testing.expect_value(t, len(levels), 1) || !testing.expect(t, levels[0].flat, "the faceted mesh was not seen as faceted") {
		return
	}
	testing.expectf(t, len(levels[0].indices) / 3 <= len(flat.indices) / 3 * 6 / 10, "the faceted level kept %d of %d triangles", len(levels[0].indices) / 3, len(flat.indices) / 3)
	out := domain.lod_level_mesh(flat, levels[0])
	testing.expect_value(t, len(out.positions), len(out.indices))
	for i := 0; i + 2 < len(out.indices); i += 3 {
		face := linalg.normalize0(linalg.cross(out.positions[i + 1] - out.positions[i], out.positions[i + 2] - out.positions[i]))
		for k in 0 ..< 3 {
			testing.expectf(t, linalg.dot(out.normals[i + k], face) > 0.999, "corner %d's normal %v is not its face's %v", i + k, out.normals[i + k], face)
		}
	}
}

// Three boxes making an arch (two pillars and a lintel), the pillars of one
// material and the lintel of another.
@(private = "file")
lod_arch :: proc() -> domain.Mesh {
	boxes := [3][2][3]f32{{{-30, -5, 0}, {-20, 5, 40}}, {{20, -5, 0}, {30, 5, 40}}, {{-30, -5, 40}, {30, 5, 50}}}
	m := domain.Mesh{positions = make([][3]f32, 24), indices = make([]u32, 36 * 3)}
	parts := make([dynamic]domain.Mesh_Part)
	faces := [6][4]int{{0, 2, 3, 1}, {4, 5, 7, 6}, {0, 1, 5, 4}, {2, 6, 7, 3}, {0, 4, 6, 2}, {1, 3, 7, 5}}
	k := 0
	for box, b in boxes {
		for c in 0 ..< 8 {
			m.positions[b * 8 + c] = {box[c & 1].x, box[(c >> 1) & 1].y, box[(c >> 2) & 1].z}
		}
		first := k
		for f in faces {
			q := [4]u32{u32(b * 8 + f[0]), u32(b * 8 + f[1]), u32(b * 8 + f[2]), u32(b * 8 + f[3])}
			m.indices[k], m.indices[k + 1], m.indices[k + 2] = q[0], q[1], q[2]
			m.indices[k + 3], m.indices[k + 4], m.indices[k + 5] = q[0], q[2], q[3]
			k += 6
		}
		if b < 2 && len(parts) > 0 {
			parts[0].count += k - first
		} else {
			append(&parts, domain.Mesh_Part{first = first, count = k - first, material = b < 2 ? 0 : 1})
		}
	}
	m.parts = parts[:]
	return m
}

@(private = "file")
inside_shape :: proc(s: domain.Collision_Shape, p: [3]f32, slack: f32) -> bool {
	switch s.kind {
	case .Hull:
		for tri in s.triangles {
			a, b, c := s.points[tri[0]], s.points[tri[1]], s.points[tri[2]]
			n := linalg.normalize0(linalg.cross(b - a, c - a))
			if linalg.dot(n, p - a) > slack {
				return false
			}
		}
		return len(s.triangles) > 0
	case .Box:
		local := linalg.transpose(s.axes) * (p - s.origin)
		return abs(local.x) <= s.dimensions.x / 2 + slack && abs(local.y) <= s.dimensions.y / 2 + slack && abs(local.z) <= s.dimensions.z / 2 + slack
	case .Sphere:
		return linalg.length(p - s.point0) <= s.radius + slack
	case .Capsule:
		axis := s.point1 - s.point0
		f := clamp(linalg.dot(p - s.point0, axis) / max(linalg.dot(axis, axis), 1e-12), 0, 1)
		return linalg.length(p - (s.point0 + axis * f)) <= s.radius + slack
	}
	return false
}

// V-HACD's hulls of an arch: each closed, convex and within its vertex limit
// and the arch's bounds; together they hold the pillars and the lintel and
// leave the opening free; the surfaces come from the materials they cover.
@(test)
lod_hulls_are_convex_and_keep_an_arch_open :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	meshes := [1]domain.Mesh{lod_arch()}
	materials := [2]domain.Material{{name = "old_wood_planks", texture = -1}, {name = "rusty_metal", texture = -1}}
	options := domain.COLLISION_DEFAULTS
	shapes := domain.collision_build(meshes[:], materials[:], options)
	testing.expectf(t, len(shapes) >= 2 && len(shapes) <= options.max_hulls, "%d hulls for an arch", len(shapes))
	surfaces := make(map[string]bool)
	for s, i in shapes {
		surfaces[s.surface] = true
		testing.expectf(t, len(s.points) <= options.max_vertices, "hull %d has %d vertices", i, len(s.points))
		// Closed: every edge once each way.
		edges := make(map[[2]u32]int)
		for tri in s.triangles {
			for k in 0 ..< 3 {
				edges[{tri[k], tri[(k + 1) % 3]}] += 1
			}
		}
		for e, n in edges {
			testing.expectf(t, n == 1 && edges[{e[1], e[0]}] == 1, "hull %d is open or folded at edge %v", i, e)
		}
		// Convex: every vertex behind every face.
		for p in s.points {
			testing.expectf(t, inside_shape(s, p, 0.05), "hull %d is not convex at %v", i, p)
			testing.expectf(t, p.x >= -31 && p.x <= 31 && p.y >= -6 && p.y <= 6 && p.z >= -1 && p.z <= 51, "hull %d reaches %v, out of the arch", i, p)
		}
	}
	held :: proc(shapes: []domain.Collision_Shape, p: [3]f32) -> bool {
		for s in shapes {
			if inside_shape(s, p, 0.01) {
				return true
			}
		}
		return false
	}
	for p in ([?][3]f32{{-25, 0, 20}, {25, 0, 20}, {0, 0, 45}}) {
		testing.expectf(t, held(shapes, p), "no hull holds %v, inside the arch", p)
	}
	for p in ([?][3]f32{{0, 0, 10}, {0, 0, 30}, {-10, 0, 20}, {10, 0, 20}}) {
		testing.expectf(t, !held(shapes, p), "a hull fills the opening at %v", p)
	}
	testing.expectf(t, surfaces["wood"] && surfaces["metal"], "the surfaces are %v, not wood for the pillars and metal for the lintel", surfaces)

	// The one-shape fits hold every vertex.
	for mode in ([?]domain.Collision_Mode{.Hull, .Box, .Sphere, .Capsule}) {
		o := options
		o.mode = mode
		fitted := domain.collision_build(meshes[:], materials[:], o)
		if !testing.expectf(t, len(fitted) == 1, "%v made %d shapes", mode, len(fitted)) {
			continue
		}
		for p in meshes[0].positions {
			testing.expectf(t, inside_shape(fitted[0], p, 0.05), "the %v leaves out %v", mode, p)
		}
	}
}

// A sphere as an OBJ file, with its UVs and normals and two materials.
@(private = "file")
lod_sphere_obj :: proc() -> string {
	m := lod_sphere()
	b := strings.builder_make()
	strings.write_string(&b, "mtllib sphere.mtl\no sphere\n")
	for p in m.positions {
		fmt.sbprintf(&b, "v %f %f %f\n", p.x, p.y, p.z)
	}
	for uv in m.uvs {
		fmt.sbprintf(&b, "vt %f %f\n", uv.x, 1 - uv.y)
	}
	for n in m.normals {
		fmt.sbprintf(&b, "vn %f %f %f\n", n.x, n.y, n.z)
	}
	for part, k in m.parts {
		fmt.sbprintf(&b, "usemtl %s\n", k == 0 ? "painted_wood" : "rusty_metal")
		for i := part.first; i + 2 < part.first + part.count; i += 3 {
			a, c, d := m.indices[i] + 1, m.indices[i + 1] + 1, m.indices[i + 2] + 1
			fmt.sbprintf(&b, "f %d/%d/%d %d/%d/%d %d/%d/%d\n", a, a, a, c, c, c, d, d, d)
		}
	}
	return strings.to_string(b)
}

// From a mesh file to a model and back: the new model lists LOD0 and each
// level with its threshold and its collision; read again, it is LOD0 alone
// (not its levels), and writing into it again replaces its levels and
// collision instead of adding to them.
@(test)
lod_model_round_trips_through_its_vmdl :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	root := temp_folder(t)
	defer os.remove_all(root)
	s := adapters.os_services()
	obj := join(root, "Assets", "sources", "sphere.obj")
	put_file(t, obj, lod_sphere_obj())
	put_file(t, join(root, "Assets", "sources", "sphere.mtl"), "newmtl painted_wood\nKd 0.8 0.6 0.4\nnewmtl rusty_metal\nKd 0.5 0.3 0.2\n")
	session, open_error := usecases.lod_open(s, obj, "")
	if !testing.expect_value(t, open_error, "") {
		return
	}
	options := usecases.Lod_Options {
		max_error = usecases.LOD_MAX_ERROR,
		collision = domain.COLLISION_DEFAULTS,
	}
	result := usecases.lod_build(session, options)
	testing.expectf(t, len(result.levels) >= 2, "%d levels for a %d-triangle sphere", len(result.levels), session.triangles)
	testing.expectf(t, len(result.shapes) >= 1, "no collision for the sphere")
	model_path := join(root, "Assets", "props", "sphere.vmdl")
	written, write_error := usecases.lod_write(s, session, result, {to = model_path}, "")
	if !testing.expect_value(t, write_error, "") {
		return
	}
	testing.expect_value(t, written.model_file, model_path)

	// Each level's DMX has the level's triangles.
	for l, i in result.levels {
		file := join(filepath.dir(model_path), "sphere", fmt.tprintf("sphere_lod%d.dmx", i + 1))
		data, read_err := os.read_entire_file(file, context.allocator)
		if !testing.expectf(t, read_err == nil, "no %s", file) {
			continue
		}
		scene, dmx_error := dmx.read(data)
		testing.expect_value(t, dmx_error, "")
		triangles := 0
		for m in scene.meshes {
			triangles += len(m.indices) / 3
		}
		testing.expectf(t, triangles == l.triangles, "LOD%d's DMX has %d triangles, the level %d", i + 1, triangles, l.triangles)
	}

	// The model's groups and shapes.
	text := read_text(model_path)
	lods, read_error := vmdl.lod_read(text)
	testing.expect_value(t, read_error, "")
	if !testing.expect_value(t, len(lods.groups), len(result.levels) + 1) {
		return
	}
	testing.expect_value(t, lods.groups[0].threshold, 0)
	for l, i in result.levels {
		testing.expectf(t, abs(lods.groups[i + 1].threshold - l.threshold) < 0.01, "LOD%d's threshold is %g, made %g", i + 1, lods.groups[i + 1].threshold, l.threshold)
	}
	doc, doc_error := vmdl.read(text, {})
	testing.expect_value(t, doc_error, "")
	testing.expect_value(t, len(doc.physics.shapes), len(result.shapes))

	// Read again, the model is its first level only; written into, its
	// levels and collision are replaced.
	again, again_error := usecases.lod_open(s, model_path, "")
	if !testing.expect_value(t, again_error, "") {
		return
	}
	// LOD0's DMX may leave out the pole's squashed triangles, never add a level's.
	testing.expectf(t, again.triangles <= session.triangles && again.triangles >= session.triangles - LOD_SPHERE_SIDES, "read again the model has %d triangles, LOD0 %d", again.triangles, session.triangles)
	rebuilt := usecases.lod_build(again, options)
	into, into_error := usecases.lod_write(s, again, rebuilt, {no_backup = true}, "")
	if !testing.expect_value(t, into_error, "") {
		return
	}
	testing.expect_value(t, into.replaced_levels, len(result.levels))
	testing.expect_value(t, into.replaced_shapes, len(result.shapes))
	after, _ := vmdl.lod_read(read_text(model_path))
	testing.expect_value(t, len(after.groups), len(rebuilt.levels) + 1)
	testing.expect_value(t, len(after.files), len(rebuilt.levels) + 1)
	after_doc, _ := vmdl.read(read_text(model_path), {})
	testing.expect_value(t, len(after_doc.physics.shapes), len(rebuilt.shapes))

	// The levels are in the files they were in, and in no others; one another model
	// uses, or that somebody made anew, is left as it is and named.
	levels :: proc(folder: string) -> (names: [dynamic]string) {
		for sub in ([2]string{"sphere", "sphere_lods"}) {
			entries, _ := os.read_all_directory_by_path(join(folder, sub), context.allocator)
			for e in entries {
				if strings.contains(e.name, "_lod") {
					append(&names, fmt.aprintf("%s/%s", sub, e.name))
				}
			}
		}
		slice.sort(names[:])
		return
	}
	props := filepath.dir(model_path)
	was := levels(props)
	testing.expectf(t, len(was) == len(result.levels), "%v for %d levels", was, len(result.levels))
	put_file(t, join(props, "other.vmdl"), `"props/sphere/SPHERE_lod1.dmx"`)
	put_file(t, join(props, "sphere", "sphere_lod2.dmx"), "made by hand")
	again, _ = usecases.lod_open(s, model_path, "")
	into, into_error = usecases.lod_write(s, again, rebuilt, {no_backup = true}, "")
	testing.expect_value(t, into_error, "")
	now := levels(props)
	testing.expectf(t, slice.contains(now[:], "sphere_lods/sphere_lod1.dmx") && slice.contains(now[:], "sphere_lods/sphere_lod2.dmx"), "%v", now)
	testing.expect_value(t, read_text(join(props, "sphere", "sphere_lod2.dmx")), "made by hand")
	said := strings.join(into.notes, "\n")
	testing.expect(t, strings.contains(said, "sphere_lod1.dmx") && strings.contains(said, "sphere_lod2.dmx"), said)
}

@(test)
lod_write_checks_extra_meshes_and_switch_order_before_export :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	root := temp_folder(t)
	defer os.remove_all(root)
	obj := join(root, "Assets", "prop.obj")
	put_file(t, obj, lod_long_obj())
	s := adapters.os_services()
	session, open_error := usecases.lod_open(s, obj, "")
	if !testing.expect_value(t, open_error, "") {
		return
	}
	model_file := join(root, "Assets", "prop.vmdl")
	level := join(root, "Assets", "prop", "prop_lod1.dmx")
	put_file(t, level, "authored mesh")
	result := usecases.Lod_Result{levels = {{threshold = 3}, {threshold = 2}}}
	_, problem := usecases.lod_write(s, session, result, {to = model_file}, "")
	testing.expect(t, strings.contains(problem, "threshold"), "out-of-order switches cannot be written")
	result.levels[1].threshold = 4
	for dry in ([2]bool{true, false}) {
		_, err := usecases.lod_write(s, session, result, {to = model_file, dry_run = dry}, "")
		testing.expect(t, strings.contains(err, "prop_lod1.dmx"), "preflight names the mesh that would be overwritten")
		testing.expect_value(t, read_text(level), "authored mesh")
		testing.expect(t, !os.exists(model_file), "no partial base model")
	}
}

// A box 1.5 m wide, 1.6 m tall and 3.5 m long, Y up, as Kenney's vehicles
// are: longer along Z than tall, so the rigger's Z-up guess for standing
// figures would stand it on its end.
@(private = "file")
lod_long_obj :: proc() -> string {
	b := strings.builder_make()
	for x in ([2]f32{-0.75, 0.75}) {
		for y in ([2]f32{0, 1.6}) {
			for z in ([2]f32{-1.75, 1.75}) {
				fmt.sbprintf(&b, "v %f %f %f\n", x, y, z)
			}
		}
	}
	strings.write_string(&b, "f 1 2 4 3\nf 5 7 8 6\nf 1 5 6 2\nf 3 4 8 7\nf 1 3 7 5\nf 2 6 8 4\n")
	return strings.to_string(b)
}

// A long Y-up OBJ prop stays on its wheels, and its hull, named after a file
// with a hyphen, is named without one (ModelDoc leaves a hyphenated shape
// out of the model's scale) in the units of the mesh file it is written with.
@(test)
lod_long_obj_prop_stays_upright_and_its_hull_takes_the_model_scale :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	root := temp_folder(t)
	defer os.remove_all(root)
	s := adapters.os_services()
	obj := join(root, "Assets", "sources", "long-car.obj")
	put_file(t, obj, lod_long_obj())
	session, open_error := usecases.lod_open(s, obj, "")
	if !testing.expect_value(t, open_error, "") {
		return
	}
	extent_of :: proc(points: [][3]f32) -> [3]f32 {
		lo, hi := [3]f32{math.F32_MAX, math.F32_MAX, math.F32_MAX}, [3]f32{-math.F32_MAX, -math.F32_MAX, -math.F32_MAX}
		for p in points {
			lo = {min(lo.x, p.x), min(lo.y, p.y), min(lo.z, p.z)}
			hi = {max(hi.x, p.x), max(hi.y, p.y), max(hi.z, p.z)}
		}
		return hi - lo
	}
	// s&box's axes: X forward (the length), Z up (the height).
	engine := extent_of(session.engine[0].positions)
	testing.expectf(t, abs(engine.z / engine.x - 1.6 / 3.5) < 0.01 && abs(engine.y / engine.x - 1.5 / 3.5) < 0.01, "the prop's extent in s&box's axes is %v, not 3.5 long, 1.5 wide and 1.6 tall", engine)

	result := usecases.lod_build(session, {no_lods = true, collision = {mode = .Hull}})
	if !testing.expect_value(t, len(result.shapes), 1) {
		return
	}
	model_path := join(root, "Assets", "props", "long_car.vmdl")
	_, write_error := usecases.lod_write(s, session, result, {to = model_path}, "")
	if !testing.expect_value(t, write_error, "") {
		return
	}
	doc, doc_error := vmdl.read(read_text(model_path), {})
	testing.expect_value(t, doc_error, "")
	if !testing.expect_value(t, len(doc.physics.shapes), 1) {
		return
	}
	hull := doc.physics.shapes[0]
	testing.expect_value(t, hull.name, "long_car_hull")
	// The hull spans the mesh file's model: both scale by the model's
	// ScaleAndMirror alone.
	data, read_err := os.read_entire_file(join(root, "Assets", "props", "long_car", "long_car.dmx"), context.allocator)
	if !testing.expect_value(t, read_err, nil) {
		return
	}
	scene, dmx_error := dmx.read(data)
	testing.expect_value(t, dmx_error, "")
	mesh_size := linalg.length(extent_of(scene.meshes[0].positions))
	hull_size := linalg.length(extent_of(hull.points))
	testing.expectf(t, abs(hull_size / mesh_size - 1) < 0.01, "the hull's diagonal is %g, the mesh file's %g", hull_size, mesh_size)
}

// A model's v grows downwards, as image rows do. A DMX that says
// flipVCoordinates 0 holds it as it is, which is how ModelDoc reads it; one
// that says 1 (Valve's own files) holds it turned over. The wrong way round,
// a Kenney colour atlas is sampled from the wrong rows (black for the castle).
@(test)
lod_dmx_keeps_v_growing_downwards :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	uvs := [][2]f32{{0.1, 0.8}, {0.9, 0.8}, {0.1, 0.55}}
	mesh := model.Mesh {
		name      = "quad",
		positions = {{0, 0, 0}, {1, 0, 0}, {0, 1, 0}},
		uvs       = uvs,
		indices   = {0, 1, 2},
		parts     = {{first = 0, count = 3, material = 0}},
	}
	text := string(dmx.write_model({up_axis = .Z}, {mesh}, {"colormap"}, "quad", .Text))
	testing.expect(t, strings.contains(text, `"flipVCoordinates" "bool" "0"`), "the DMX does not say flipVCoordinates 0")
	turned, _ := strings.replace_all(text, `"flipVCoordinates" "bool" "0"`, `"flipVCoordinates" "bool" "1"`)
	holds :: proc(got: [][2]f32, want: [2]f32) -> bool {
		for uv in got {
			if linalg.length(uv - want) < 1e-5 {
				return true
			}
		}
		return false
	}
	for flip in ([2]bool{false, true}) {
		scene, error := dmx.read(transmute([]byte)(flip ? turned : text))
		testing.expect_value(t, error, "")
		if !testing.expect_value(t, len(scene.meshes), 1) {
			continue
		}
		for uv in uvs {
			want := flip ? [2]f32{uv.x, 1 - uv.y} : uv
			testing.expectf(t, holds(scene.meshes[0].uvs, want), "flipVCoordinates %v: no corner has v %v, read %v", flip, want, scene.meshes[0].uvs)
		}
	}
}
