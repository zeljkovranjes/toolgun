package tests

import "core:math"
import "core:mem/virtual"
import "core:math/linalg"
import "core:os"
import "core:strings"
import "core:testing"

import "../src/adapters"
import "../src/domain"
import "../src/formats/dmx"
import "../src/formats/kv3"
import "../src/formats/model"
import "../src/formats/vmdl"
import "../src/usecases"

// A closed UV sphere of radius r about center, rings from pole to pole.
@(private = "file")
face_sphere :: proc(r: f32, center: [3]f32, rings, sides: int) -> domain.Mesh {
	positions := make([dynamic][3]f32)
	indices := make([dynamic]u32)
	append(&positions, center + {0, r, 0})
	for ring in 1 ..< rings {
		polar := f32(ring) / f32(rings) * math.PI
		for s in 0 ..< sides {
			around := f32(s) / f32(sides) * math.TAU
			append(&positions, center + r * [3]f32{math.sin(polar) * math.sin(around), math.cos(polar), math.sin(polar) * math.cos(around)})
		}
	}
	append(&positions, center - {0, r, 0})
	bottom := u32(len(positions) - 1)
	at :: proc(ring, s, sides: int) -> u32 {
		return u32(1 + (ring - 1) * sides + s % sides)
	}
	for s in 0 ..< sides {
		append(&indices, 0, at(1, s, sides), at(1, s + 1, sides))
		append(&indices, bottom, at(rings - 1, s + 1, sides), at(rings - 1, s, sides))
	}
	for ring in 1 ..< rings - 1 {
		for s in 0 ..< sides {
			a, b, c, d := at(ring, s, sides), at(ring, s + 1, sides), at(ring + 1, s + 1, sides), at(ring + 1, s, sides)
			append(&indices, a, d, c, a, c, b)
		}
	}
	parts := make([]domain.Mesh_Part, 1)
	parts[0] = {first = 0, count = len(indices), material = -1}
	return {name = "head", positions = positions[:], indices = indices[:], parts = parts}
}

// A smile-like shape on the unit sphere: the lower front pulled down and
// forward, fading with distance from the mouth.
@(private = "file")
face_bump :: proc(p: [3]f32, strength: f32) -> [3]f32 {
	mouth := linalg.normalize([3]f32{0, -0.45, 0.9})
	d2 := linalg.length2(linalg.normalize(p) - mouth)
	return strength * math.exp(-d2 / 0.08) * [3]f32{0, -0.08, 0.04}
}

// Every marker, on the unit sphere's front.
@(private = "file")
face_sphere_markers :: proc(scale: f32, center: [3]f32) -> (m: domain.Face_Markers) {
	directions := [domain.Face_Landmark][3]f32 {
		.Eye_Outer_Left  = {0.45, 0.3, 0.84},
		.Eye_Inner_Left  = {0.15, 0.28, 0.95},
		.Eye_Inner_Right = {-0.15, 0.28, 0.95},
		.Eye_Outer_Right = {-0.45, 0.3, 0.84},
		.Lid_Upper_Left  = {0.3, 0.38, 0.87},
		.Lid_Lower_Left  = {0.3, 0.2, 0.93},
		.Lid_Upper_Right = {-0.3, 0.38, 0.87},
		.Lid_Lower_Right = {-0.3, 0.2, 0.93},
		.Brow_Mid        = {0, 0.5, 0.86},
		.Nose_Tip        = {0, 0, 1},
		.Lip_Upper       = {0, -0.35, 0.94},
		.Mouth_Left      = {0.25, -0.45, 0.86},
		.Mouth_Right     = {-0.25, -0.45, 0.86},
		.Lip_Lower       = {0, -0.55, 0.83},
		.Chin            = {0, -0.8, 0.6},
		.Ear_Left        = {1, 0.1, 0},
		.Ear_Right       = {-1, 0.1, 0},
	}
	for d, l in directions {
		m[l] = {position = center + scale * linalg.normalize(d), found = true, manual = true}
	}
	return
}

@(private = "file")
face_sphere_request :: proc(target_scale: f32, target_center: [3]f32) -> domain.Face_Request {
	return {
		source_up = .Y,
		target_up = .Y,
		source_front = .Pos_Z,
		target_front = .Pos_Z,
		source_markers = face_sphere_markers(1, {}),
		target_markers = face_sphere_markers(target_scale, target_center),
		workers = 2,
	}
}

// A head twice the size, finer and elsewhere, takes the shape twice as far:
// deformation transfer carries how the skin bends, and a uniformly scaled
// copy bends the same.
@(test)
face_transfer_carries_a_shape_onto_a_scaled_head :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	source := []domain.Mesh{face_sphere(1, {}, 24, 32)}
	deltas := make([][3]f32, len(source[0].positions))
	for p, v in source[0].positions {
		deltas[v] = face_bump(p, 1)
	}
	shape_deltas := make([][][3]f32, 1)
	shape_deltas[0] = deltas
	shapes := []domain.Face_Source_Shape{{name = "smile", deltas = shape_deltas}}
	center := [3]f32{0.5, 3, -1}
	target := []domain.Mesh{face_sphere(2, center, 30, 40)}
	result, error := domain.face_transfer(source, nil, shapes, target, nil, nil, face_sphere_request(2, center))
	if !testing.expect_value(t, error, "") {
		return
	}
	testing.expect_value(t, len(result.shapes), 1)
	moved := result.shapes[0].deltas[0]
	if !testing.expect(t, moved != nil, "the target does not move") {
		return
	}
	worst, largest: f32
	for p, v in target[0].positions {
		expected := 2 * face_bump((p - center) / 2, 1)
		largest = max(largest, linalg.length(expected))
		worst = max(worst, linalg.length(moved[v] - expected))
	}
	testing.expectf(t, worst < largest * 0.2, "off by %.4f where the shape moves %.4f at most", worst, largest)
	testing.expect_value(t, result.shapes[0].quality.flipped, 0)
}

@(test)
face_auxiliary_exports_preview_and_protect_source_files :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	root := temp_folder(t)
	defer os.remove_all(root)
	s := adapters.os_services()
	folder := join(root, "preview")
	markers := join(root, "markers.txt")
	head := domain.Face_Head{
		front = .Pos_Z,
		rotation = domain.face_frame(.Y, .Pos_Z),
		points = {{0, 0, 1}, {1, 0, 0}, {0, 1, 0}},
		triangles = {{0, 1, 2}},
		point_of = {{0, 1, 2}},
		component = {0, 0, 0},
		components = {{part = .Skin}},
		part = {.Skin, .Skin, .Skin},
	}
	result := usecases.Face_Result{transfer = {
		source = head,
		target = head,
		fitted = head.points,
		source_markers = face_sphere_markers(1, {}),
		shapes = {{name = "../../smile", deltas = {{{0, 0, 0.25}, {}, {}}}}},
	}}
	testing.expect_value(t, usecases.face_markers_write(s, markers, result.transfer, dry_run = true), "")
	testing.expect_value(t, usecases.face_write_obj(s, folder, result, dry_run = true), "")
	testing.expect(t, !os.exists(markers) && !os.exists(folder), "a preview writes neither markers nor OBJ files")
	testing.expect_value(t, usecases.face_markers_write(s, markers, result.transfer), "")
	options: usecases.Face_Options
	testing.expect_value(t, usecases.face_markers_read(s, markers, &options), "")
	testing.expect_value(t, options.source_markers[.Nose_Tip].position, [3]f32{0, 0, 1})
	testing.expect(t, usecases.face_markers_write(s, markers, {}) != "", "an existing marker file is protected")
	put_file(t, markers, "source front +z ignored\n")
	testing.expect(t, usecases.face_markers_read(s, markers, &options) != "", "front lines may not silently ignore tokens")
	file := join(folder, "target.obj")
	put_file(t, file, "original head")
	testing.expect(t, usecases.face_write_obj(s, folder, result) != "", "OBJ outputs may not replace input heads")
	testing.expect_value(t, read_text(file), "original head")
	testing.expect(t, !os.exists(join(folder, "source.obj")), "conflict detected before the first write")
	safe := join(root, "safe")
	testing.expect_value(t, usecases.face_write_obj(s, safe, result), "")
	shape := read_text(join(safe, "shape-00-smile.obj"))
	testing.expect(t, strings.contains(shape, "1.25000"), "the sanitized shape file contains the moved nose")
	testing.expect(t, strings.contains(read_text(join(safe, "target.obj")), "f 1 2 3"), "the neutral OBJ carries topology")
}

// Shapes solved together, back-substituted against one factorization, come
// out as each solved alone.
@(test)
face_transfer_solves_shapes_alike_together_and_alone :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	source := []domain.Mesh{face_sphere(1, {}, 24, 32)}
	make_shape :: proc(name: string, mesh: domain.Mesh, strength: f32) -> domain.Face_Source_Shape {
		deltas := make([][3]f32, len(mesh.positions))
		for p, v in mesh.positions {
			deltas[v] = face_bump(p, strength)
		}
		all := make([][][3]f32, 1)
		all[0] = deltas
		return {name = name, deltas = all}
	}
	a := make_shape("a", source[0], 1)
	b := make_shape("b", source[0], -0.5)
	target := []domain.Mesh{face_sphere(1.5, {}, 28, 36)}
	request := face_sphere_request(1.5, {})
	together, e1 := domain.face_transfer(source, nil, {a, b}, target, nil, nil, request)
	alone, e2 := domain.face_transfer(source, nil, {b}, target, nil, nil, request)
	if !testing.expect_value(t, e1, "") || !testing.expect_value(t, e2, "") {
		return
	}
	worst, largest: f32
	for d, v in alone.shapes[0].deltas[0] {
		largest = max(largest, linalg.length(d))
		worst = max(worst, linalg.length(d - together.shapes[1].deltas[0][v]))
	}
	// Single precision: the same to a thousandth of the largest move.
	testing.expectf(t, largest > 0 && worst < largest * 1e-3, "shape b differs by %g solved with a (its largest move %g)", worst, largest)
}

// Factoring a matrix again with its ordering kept gives the solutions a
// fresh factorization does.
@(test)
face_cholesky_refactor_matches_a_fresh_factor :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	SIDE :: 24
	n := SIDE * SIDE
	points := make([][3]f32, n)
	offsets := make([]i32, n + 1)
	list := make([dynamic]i32)
	for y in 0 ..< SIDE {
		for x in 0 ..< SIDE {
			i := y * SIDE + x
			points[i] = {f32(x), f32(y), 0}
			for d in ([4][2]int{{-1, 0}, {1, 0}, {0, -1}, {0, 1}}) {
				nx, ny := x + d.x, y + d.y
				if nx >= 0 && nx < SIDE && ny >= 0 && ny < SIDE {
					append(&list, i32(ny * SIDE + nx))
				}
			}
			offsets[i + 1] = i32(len(list))
		}
	}
	// Conductances alike both ways, the diagonal above their sum.
	values :: proc(n: int, offsets, list: []i32, k: f64) -> (weights, diagonal: []f64) {
		weights = make([]f64, len(list))
		diagonal = make([]f64, n)
		for i in 0 ..< n {
			diagonal[i] = 0.1 + k
			for e in offsets[i] ..< offsets[i + 1] {
				j := int(list[e])
				weights[e] = 1 + k * f64((min(i, j) * 7 + max(i, j) * 3) % 5)
				diagonal[i] += weights[e]
			}
		}
		return
	}
	w0, d0 := values(n, offsets, list[:], 0)
	w1, d1 := values(n, offsets, list[:], 0.7)
	kept, ok0 := domain.rig_cholesky_make(points, offsets, list[:], w0, d0, 2, keep_plan = true)
	defer domain.rig_cholesky_destroy(&kept)
	testing.expect(t, ok0)
	testing.expect(t, domain.rig_cholesky_refactor(&kept, offsets, list[:], w1, d1, 2))
	fresh, ok1 := domain.rig_cholesky_make(points, offsets, list[:], w1, d1, 2)
	defer domain.rig_cholesky_destroy(&fresh)
	testing.expect(t, ok1)
	a := make([]domain.Rig_Cholesky_Lanes, n)
	b := make([]domain.Rig_Cholesky_Lanes, n)
	for k in 0 ..< n {
		for lane in 0 ..< domain.RIG_CHOLESKY_LANES {
			value := f64((k * 13 + lane * 5) % 11) - 5
			a[k][lane] = value
		}
	}
	// Each in its own factor order.
	for k in 0 ..< n {
		b[k] = a[k]
	}
	position_a := make([]int, n)
	position_b := make([]int, n)
	for node, k in kept.order {
		position_a[node] = k
	}
	for node, k in fresh.order {
		position_b[node] = k
	}
	ra := make([]domain.Rig_Cholesky_Lanes, n)
	rb := make([]domain.Rig_Cholesky_Lanes, n)
	for node in 0 ..< n {
		ra[position_a[node]] = a[node]
		rb[position_b[node]] = b[node]
	}
	domain.rig_cholesky_solve(&kept, ra)
	domain.rig_cholesky_solve(&fresh, rb)
	worst: f64
	for node in 0 ..< n {
		for lane in 0 ..< domain.RIG_CHOLESKY_LANES {
			worst = max(worst, abs(ra[position_a[node]][lane] - rb[position_b[node]][lane]))
		}
	}
	testing.expectf(t, worst < 1e-9, "the solutions differ by %g", worst)
}

@(test)
face_partial_transfer_keeps_other_target_shapes :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	folder := temp_folder(t)
	defer os.remove_all(folder)
	s := adapters.os_services()
	mesh := face_sphere(1, {}, 8, 12)
	blink, smile := make([][3]f32, len(mesh.positions)), make([][3]f32, len(mesh.positions))
	for p, i in mesh.positions {
		if p.y > 0 {
			blink[i] = {0, -.05, 0}
		}
		smile[i] = face_bump(p, 1)
	}
	mesh.morphs = {{name = "blink", deltas = blink}, {name = "smile", deltas = blink}}
	target := usecases.Face_File{source = {meshes = {mesh}}, unit_meters = .0254}
	result := usecases.Face_Result{transfer = {shapes = {{name = "smile", deltas = {smile}, normal_deltas = {nil}}}}}
	out := join(folder, "head.vmdl")
	_, err := usecases.face_write(s, &target, &result, out, "")
	if !testing.expect_value(t, err, "") {
		return
	}
	head, problem := usecases.face_open(s, out, "", images = false)
	if !testing.expect_value(t, problem, "") || !testing.expect_value(t, len(head.shapes), 2) {
		return
	}
	for shape in head.shapes {
		testing.expect(t, shape.name == "blink" || shape.name == "smile")
		for p, i in head.source.meshes[0].positions {
			want := shape.name == "smile" ? face_bump(p, 1) : (p.y > 0 ? [3]f32{0, -.05, 0} : [3]f32{})
			testing.expect(t, linalg.length(shape.deltas[0][i] - want) < .0001)
		}
	}
}

// A target is written with its mesh: of an s&box model its own mesh file is
// opened, or it is said at once that there is not one.
@(test)
face_target_model_opens_its_mesh_file :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	root := temp_folder(t)
	defer os.remove_all(root)
	s := adapters.os_services()
	models := join(root, "Assets", "models", "hero")
	head, far := face_sphere(1, {}, 8, 12), face_sphere(1, {}, 4, 6)
	head.name, far.name = "head", "head_far"
	head.parts[0].material, far.parts[0].material = 0, 0
	skeleton := model.Skeleton{bones = {{name = "root", parent = -1, rest = model.TRANSFORM_IDENTITY}}, up_axis = .Y, unit_meters = 1}
	put_file(t, join(models, "hero.dmx"), string(dmx.write_model(skeleton, {head, far}, {"skin"}, "hero")))
	path := join(models, "hero.vmdl")
	text :: proc(nodes: string) -> string {
		return strings.concatenate({`<!-- kv3 encoding:text:version{e21c7f3c-8a33-41c5-9977-a76d3a32aa0d} format:modeldoc29:version{3cec427c-1b0e-4d48-a90a-0436f33a6041} -->
{ rootNode = { _class = "RootNode" children = [ `, nodes, ` ] } }`})
	}
	file :: proc(name, filename, more: string) -> string {
		return strings.concatenate({`{ _class = "RenderMeshFile" name = "`, name, `" filename = "`, filename, `" import_scale = 2.0 `, more, ` }, `})
	}
	HERO :: "models/hero/hero.dmx"

	// The far mesh lies in the same file, as a level of detail; the model's
	// break piece is no part of it.
	put_file(t, path, text(strings.concatenate({
		`{ _class = "RenderMeshList" children = [ `,
		file("near", HERO, `import_filter = { exclude_by_default = true exception_list = [ "head" ] }`),
		file("far", HERO, `import_filter = { exclude_by_default = true exception_list = [ "head_far" ] }`),
		file("spare", "models/hero/spare.dmx", "disabled = true"),
		` ] }, { _class = "LODGroupList" children = [ { _class = "LODGroup" switch_threshold = 0.0 meshes = [ "near" ] }, { _class = "LODGroup" switch_threshold = 9.0 meshes = [ "far" ] } ] },`,
		` { _class = "BreakPieceList" children = [ { _class = "BreakPieceEmbedded" children = [ `, file("gib", "models/hero/gib.dmx", ""), ` ] } ] }`,
	})))
	put_file(t, join(models, "materials", "skin.vmat"), vmdl.write_material({tint = {.2, .5, .1}}))
	target, error := usecases.face_open_target(s, path, "", images = false)
	if testing.expect_value(t, error, "") {
		// Its materials come along, and the written model uses the same.
		if testing.expect_value(t, len(target.source.materials), 1) {
			testing.expect(t, linalg.length(target.source.materials[0].base_color.rgb - {.2, .5, .1}) < .001)
		}
		result := usecases.Face_Result{}
		result.transfer.shapes = {{name = "smile", deltas = make([][][3]f32, 1), normal_deltas = make([][][3]f32, 1)}}
		_, write_error := usecases.face_write(s, &target, &result, join(root, "Assets", "faces", "hero_face.vmdl"), "")
		testing.expect_value(t, write_error, "")
		written, read_error := vmdl.read(read_text(join(root, "Assets", "faces", "hero_face.vmdl")), {})
		testing.expect_value(t, read_error, "")
		if testing.expect_value(t, len(written.material_remaps), 1) {
			testing.expect_value(t, written.material_remaps[0].to, "models/hero/materials/skin.vmat")
		}
		testing.expect_value(t, target.path, join(models, "hero.dmx"))
		testing.expect(t, target.source.kind != .VMDL)
		if testing.expect_value(t, len(target.source.meshes), 1) {
			testing.expect_value(t, target.source.meshes[0].name, "head")
		}
		// Twice the size of the file, as the model is.
		testing.expect(t, abs(domain.inch_scale(target.unit_meters) - 2) < .0001)
	}

	// Several files, none, and one that is gone.
	Case :: struct {
		nodes, says: string,
	}
	for c in ([]Case {
		{strings.concatenate({`{ _class = "RenderMeshList" children = [ `, file("head", HERO, ""), file("body", "models/hero/body.dmx", ""), ` ] }`}), "models/hero/body.dmx"},
		{"", "mesh file"},
		{strings.concatenate({`{ _class = "RenderMeshList" children = [ `, file("head", "models/hero/gone.dmx", ""), ` ] }`}), "not found"},
	}) {
		put_file(t, path, text(c.nodes))
		_, problem := usecases.face_open_target(s, path, "", images = false)
		testing.expectf(t, strings.contains(problem, c.says), "%q does not say %q", problem, c.says)
	}
}

@(test)
face_vowels_resolve_to_the_original_mesh_controls :: proc(t: ^testing.T) {
	mesh := model.Mesh{morphs = {{name = "lowerLip"}, {name = "jaw"}}}
	frames := domain.model_face_frames({mesh}, {
		{name = "aa", binds = {{0, 0, .25}, {0, 1, .8}}},
		{name = "ou", binds = {{0, 0, .5}}},
		{name = "ih", binds = {{0, 1, .5}}},
	})
	for f in frames {
		if f.name == "viseme_AA" {
			if testing.expect_value(t, len(f.weights), 2) {
				testing.expect_value(t, f.weights[0], vmdl.Morph_Weight{"lowerLip", .25})
				testing.expect_value(t, f.weights[1], vmdl.Morph_Weight{"jaw", .8})
			}
			return
		}
	}
	testing.expect(t, false, "the authored vowel was unavailable to lip sync")
}

// A head's morphs written as DMX delta states read back as they were.
@(test)
face_dmx_morphs_read_back :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	mesh := face_sphere(1, {}, 8, 12)
	smile := make([][3]f32, len(mesh.positions))
	open := make([][3]f32, len(mesh.positions))
	for p, v in mesh.positions {
		smile[v] = face_bump(p, 1)
		if p.y < -0.3 {
			open[v] = {0, -0.1, 0}
		}
	}
	morphs := make([]model.Morph, 2)
	morphs[0] = {name = "smile", deltas = smile}
	morphs[1] = {name = "jaw_open", deltas = open}
	mesh.morphs = morphs
	mesh.parts[0].material = 0
	bones := make([]model.Bone, 1)
	bones[0] = {name = "root", parent = -1, rest = model.TRANSFORM_IDENTITY}
	data := dmx.write_model({bones = bones}, {mesh}, {"skin"}, "head")
	scene, error := dmx.read(data)
	if !testing.expect_value(t, error, "") || !testing.expect_value(t, len(scene.meshes), 1) {
		return
	}
	read := scene.meshes[0]
	if !testing.expect_value(t, len(read.morphs), 2) {
		return
	}
	for m, k in read.morphs {
		testing.expect_value(t, m.name, morphs[k].name)
		worst: f32
		for p, v in read.positions {
			// The vertex written at this place.
			best, best_d := 0, f32(max(f32))
			for q, u in mesh.positions {
				if d := linalg.length2(q - p); d < best_d {
					best, best_d = u, d
				}
			}
			worst = max(worst, linalg.length(m.deltas[v] - morphs[k].deltas[best]))
		}
		testing.expectf(t, worst < 1e-4, "%s reads back off by %g", m.name, worst)
	}
}

// Viseme frames written into a model read back with their morphs and weights,
// beside a key value of the model's own: without one the compiler drops the
// frames' key values and lipsync finds no visemes.
@(test)
face_vmdl_viseme_frames_read_back :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	weights := []vmdl.Morph_Weight{{morph = "jawOpen", weight = 0.6}, {morph = "mouthFunnel", weight = 0.25}}
	frames := []vmdl.Morph_Frame{{name = "viseme_AA", weights = weights}, {name = "viseme_sil"}}
	text := vmdl.write_model({mesh_file = "models/head/head.dmx", mesh_name = "head", morph_frames = frames})
	root, error := kv3.parse(text)
	if !testing.expect_value(t, error, "") {
		return
	}
	found := make([dynamic]kv3.Value)
	game_data := make([dynamic]string)
	visit :: proc(v: kv3.Value, found: ^[dynamic]kv3.Value, game_data: ^[dynamic]string) {
		#partial switch n in v {
		case kv3.Array:
			for item in n {
				visit(item, found, game_data)
			}
		case kv3.Object:
			switch kv3.get_string(v, "_class") {
			case "MorphFrame":
				append(found, v)
			case "GenericGameData":
				append(game_data, kv3.get_string(v, "game_class"))
			}
			for m in n {
				visit(m.value, found, game_data)
			}
		}
	}
	visit(root, &found, &game_data)
	testing.expect_value(t, len(game_data), 1)
	if !testing.expect_value(t, len(found), 2) {
		return
	}
	testing.expect_value(t, kv3.get_string(found[0], "name"), "viseme_AA")
	read := kv3.get_array(found[0], "morph_weights")
	if !testing.expect_value(t, len(read), 2) {
		return
	}
	testing.expect_value(t, kv3.get_string(read[1], "morph"), "mouthFunnel")
	testing.expect(t, abs(kv3.get_number(read[0], "weight", 0) - 0.6) < 1e-6)
}

// The markers found on three.js's Michelle (a Mixamo character with round
// glasses, eyes as domes behind them, and lips closed over a mouth bag).
@(test)
face_markers_found_on_michelle :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	file, error := usecases.face_open(adapters.os_services(), "/tmp/toolgun-fixtures/threejs/gltf/Michelle.glb", "", images = false)
	if !testing.expect_value(t, error, "") {
		return
	}
	head, head_error := domain.face_head_make(file.source.meshes, file.source.materials, {up = file.up, skeleton = &file.source.skeleton})
	if !testing.expect_value(t, head_error, "") {
		return
	}
	testing.expect_value(t, head.front, domain.Face_Front.Pos_Z)
	testing.expect(t, head.eye_round[0] && head.eye_round[1], "the eyes are not found as balls")
	markers, notes := domain.face_landmarks_detect(&head)
	testing.expect_value(t, notes.eyes, "eyeballs")
	testing.expect_value(t, notes.mouth, "lip crease")
	near :: proc(t: ^testing.T, markers: domain.Face_Markers, l: domain.Face_Landmark, at: [3]f32) {
		m := markers[l]
		testing.expectf(t, m.found && linalg.length(m.position - at) < 0.006, "%s at %v, not near %v", domain.FACE_LANDMARK_NAMES[l], m.position, at)
	}
	near(t, markers, .Eye_Outer_Left, {0.0614, 1.4532, 0.0589})
	near(t, markers, .Eye_Inner_Left, {0.0263, 1.4503, 0.0654})
	near(t, markers, .Eye_Outer_Right, {-0.0614, 1.4532, 0.0589})
	near(t, markers, .Lid_Upper_Left, {0.0458, 1.4573, 0.0710})
	near(t, markers, .Lid_Lower_Left, {0.0393, 1.4398, 0.0690})
	near(t, markers, .Nose_Tip, {0, 1.4309, 0.1101})
	near(t, markers, .Mouth_Left, {0.0212, 1.3984, 0.0915})
	near(t, markers, .Mouth_Right, {-0.0212, 1.3984, 0.0916})
	near(t, markers, .Chin, {0, 1.3786, 0.0980})
}

// A jaw opening carries the lower teeth down with the chin, rigidly; the
// upper teeth stay with the skull.
@(test)
face_jaw_open_moves_the_lower_teeth_with_the_chin :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	source := []domain.Mesh{face_sphere(1, {}, 24, 32)}
	deltas := make([][3]f32, len(source[0].positions))
	for p, v in source[0].positions {
		deltas[v] = {0, -0.12 * clamp((-0.3 - p.y) / 0.3, 0, 1), 0}
	}
	all := make([][][3]f32, 1)
	all[0] = deltas
	shapes := []domain.Face_Source_Shape{{name = "jawOpen", deltas = all}}
	// Small boxes behind the lips: the lower teeth below the mouth line,
	// the upper above it.
	box :: proc(name: string, center, half: [3]f32) -> domain.Mesh {
		positions := make([][3]f32, 8)
		for i in 0 ..< 8 {
			positions[i] = center + half * {i & 1 == 0 ? -1 : 1, i & 2 == 0 ? -1 : 1, i & 4 == 0 ? -1 : 1}
		}
		indices := make([]u32, 36)
		faces := [12][3]u32{{0, 2, 1}, {1, 2, 3}, {4, 5, 6}, {5, 7, 6}, {0, 1, 4}, {1, 5, 4}, {2, 6, 3}, {3, 6, 7}, {0, 4, 2}, {2, 4, 6}, {1, 3, 5}, {3, 7, 5}}
		for f, k in faces {
			indices[k * 3], indices[k * 3 + 1], indices[k * 3 + 2] = f[0], f[1], f[2]
		}
		parts := make([]domain.Mesh_Part, 1)
		parts[0] = {first = 0, count = 36, material = -1}
		return {name = name, positions = positions, indices = indices, parts = parts}
	}
	scale: f32 = 1.5
	target := []domain.Mesh{face_sphere(scale, {}, 28, 36), box("lower_teeth", scale * [3]f32{0, -0.5, 0.75}, scale * [3]f32{0.12, 0.03, 0.05}), box("upper_teeth", scale * [3]f32{0, -0.38, 0.8}, scale * [3]f32{0.12, 0.03, 0.05})}
	result, error := domain.face_transfer(source, nil, shapes, target, nil, nil, face_sphere_request(scale, {}))
	if !testing.expect_value(t, error, "") {
		return
	}
	sh := result.shapes[0]
	// The chin's skin: the target's lowest front points.
	chin: [3]f32
	count := 0
	for p, v in target[0].positions {
		if p.z > scale * 0.5 && p.y < -scale * 0.6 && p.y > -scale * 0.8 {
			chin += sh.deltas[0][v]
			count += 1
		}
	}
	chin /= f32(max(count, 1))
	testing.expectf(t, chin.y < -0.05, "the chin does not open (%v)", chin)
	if !testing.expect(t, sh.deltas[1] != nil, "the lower teeth do not move") {
		return
	}
	for d in sh.deltas[1] {
		testing.expectf(t, d.y < chin.y * 0.4, "a lower tooth point moves %v while the chin moves %v", d, chin)
	}
	if sh.deltas[2] != nil {
		for d in sh.deltas[2] {
			testing.expectf(t, linalg.length(d) < 1e-4, "an upper tooth point moves %v", d)
		}
	}
}
