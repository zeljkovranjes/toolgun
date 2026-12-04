package tests

import "core:encoding/json"
import "core:math"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"

import "../src/adapters"
import "../src/domain"
import "../src/usecases"

// The humanoid-rigger library's own results on a fixture (its C# Editor/Core
// on .NET 10, through RigDump), stored under the fixtures' parity/ folder.
@(private = "file")
Parity :: struct {
	model:     string,
	profile:   string,
	landmarks: []struct {
		role:     string,
		position: [3]f32,
	},
	bones:     []struct {
		name:     string,
		position: [3]f32,
		rotation: [4]f32,
	},
	passed:    bool,
	stress:    []struct {
		pose:     string,
		stretch:  f32,
		area:     f32,
		reversed: int,
	},
	// (bone, weight) pairs per vertex, every part in order: the envelope
	// skinning of the fitted skeleton and the heat candidates.
	raw:       [][]f32,
	heat:      [][][]f32,
}

@(private = "file")
FIXTURES :: "/tmp/toolgun-fixtures/rigger/"

// Positions in centimetres; rotations are unit quaternions.
@(private = "file")
POSITION_TOLERANCE :: 1e-4

@(private = "file")
fixture :: proc(folder, name: string) -> string {
	return strings.concatenate({folder, name})
}

@(private = "file")
parity_read :: proc(name: string) -> (p: Parity, ok: bool) {
	data, read_error := os.read_entire_file(fixture(FIXTURES + "parity/", name), context.allocator)
	if read_error != nil {
		return
	}
	return p, json.unmarshal(data, &p) == nil
}

@(private = "file")
parity_profile :: proc(word: string) -> domain.Rig_Profile_Kind {
	switch word {
	case "human-male":
		return .Human_Male
	case "human-female":
		return .Human_Female
	}
	return .Citizen
}

// The wizard taken through the body and both hands, as toolgun rig does,
// stopping before the rig itself.
@(private = "file")
parity_anatomy :: proc(t: ^testing.T, s: usecases.Services, p: Parity, engine: string, exact: bool) -> (w: ^domain.Rig_Wizard, ok: bool) {
	character, error := usecases.rig_open_character(s, fixture(FIXTURES, p.model), exact)
	if !testing.expectf(t, error == "", "%s", error) {
		return
	}
	defer if !ok {
		usecases.rig_close_character(character)
	}
	profile, profile_error := usecases.rig_load_profile(s, parity_profile(p.profile), engine)
	if !testing.expectf(t, profile_error == "", "%s", profile_error) {
		return
	}
	w = domain.rig_wizard_make(profile)
	w.exact = exact
	if error = domain.rig_wizard_load(w, character); !testing.expectf(t, error == "", "%s", error) {
		return
	}
	for _ in 0 ..< 3 {
		if error = domain.rig_wizard_continue(w); !testing.expectf(t, error == "", "%s", error) {
			return
		}
	}
	return w, true
}

@(private = "file")
expect_landmarks :: proc(t: ^testing.T, p: Parity, anatomy: ^domain.Rig_Anatomy) {
	testing.expect_value(t, len(anatomy.points), len(p.landmarks))
	for expected in p.landmarks {
		found := false
		for point in anatomy.points {
			if point.role != expected.role {
				continue
			}
			found = true
			testing.expectf(t, close3(point.position, expected.position, POSITION_TOLERANCE), "%s at %v, the library puts it at %v", expected.role, point.position, expected.position)
		}
		testing.expectf(t, found, "no %s landmark", expected.role)
	}
}

@(private = "file")
expect_bones :: proc(t: ^testing.T, p: Parity, bones: []domain.Rig_Bone) {
	if !testing.expect_value(t, len(bones), len(p.bones)) {
		return
	}
	for b, i in bones {
		e := p.bones[i]
		testing.expect_value(t, b.name, e.name)
		testing.expectf(t, close3(b.position, e.position, POSITION_TOLERANCE), "%s at %v, the library puts it at %v", b.name, b.position, e.position)
		q := [4]f32{b.rotation.x, b.rotation.y, b.rotation.z, b.rotation.w}
		// q and -q are the same rotation.
		same := true
		opposite := true
		for k in 0 ..< 4 {
			same &&= abs(q[k] - e.rotation[k]) <= 1e-4
			opposite &&= abs(q[k] + e.rotation[k]) <= 1e-4
		}
		testing.expectf(t, same || opposite, "%s turned %v, the library turns it %v", b.name, q, e.rotation)
	}
}

@(private = "file")
close3 :: proc(a, b: [3]f32, tolerance: f32) -> bool {
	return abs(a.x - b.x) <= tolerance && abs(a.y - b.y) <= tolerance && abs(a.z - b.z) <= tolerance
}

// The largest difference of one bone's weight on any vertex, and where.
@(private = "file")
weights_difference :: proc(weights: domain.Rig_Weights, expected: [][]f32, bone_count: int) -> (worst: f32, at: int, count_ok: bool) {
	values := make([]f32, bone_count, context.temp_allocator)
	v := 0
	for part in weights {
		for row in part {
			if v >= len(expected) {
				return
			}
			for &x in values {
				x = 0
			}
			for w in row {
				values[w.bone] += w.weight
			}
			pairs := expected[v]
			for k := 0; k + 1 < len(pairs); k += 2 {
				// A bone the rig lacks: another skeleton than the library's.
				if int(pairs[k]) >= bone_count {
					return math.INF_F32, v, false
				}
				values[int(pairs[k])] -= pairs[k + 1]
			}
			for x in values {
				if abs(x) > worst {
					worst, at = abs(x), v
				}
			}
			v += 1
		}
	}
	return worst, at, v == len(expected)
}

// Every stress pose deforms no worse than the library's rig of the same
// character: no more folded triangles, no further stretch, no smaller area.
@(private = "file")
expect_quality :: proc(t: ^testing.T, p: Parity, rig: ^domain.Rig_Generated) {
	testing.expectf(t, domain.rig_report_passed(rig.report) || !p.passed, "the library's rig passes, this one has %v", rig.report.issues)
	for expected in p.stress {
		found := false
		for r in rig.report.stress_tests {
			if r.pose != expected.pose {
				continue
			}
			found = true
			testing.expectf(t, r.reversed_triangles <= expected.reversed, "%s folds %d triangles, the library %d", r.pose, r.reversed_triangles, expected.reversed)
			testing.expectf(t, r.maximum_stretch <= max(expected.stretch, 4), "%s stretches %v, the library %v", r.pose, r.maximum_stretch, expected.stretch)
			testing.expectf(t, r.minimum_area_ratio >= min(expected.area, .025), "%s keeps %v of an area, the library %v", r.pose, r.minimum_area_ratio, expected.area)
		}
		testing.expectf(t, found, "no %s stress test", expected.pose)
	}
}

@(private = "file")
first_engine :: proc(s: usecases.Services) -> (string, bool) {
	engines := usecases.every_engine(s)
	if len(engines) == 0 {
		return "", false
	}
	return engines[0].path, true
}

// CesiumMan with Human Male, against the library on its exact path: the
// same landmarks and bones, the same envelope skinning and heat candidates
// (the solves every repair starts from), and a rig that deforms no worse
// than the library's; the fast path's rig deforms no worse either. The
// repaired weights are judged by their deformation, not value by value: the
// trunk repair turns a last-bit difference in the heat solve into a
// different twist bone on a few hip vertices.
@(test)
rig_matches_the_library_on_cesium_man :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	s := adapters.os_services()
	p, found := parity_read("cesium_man_human-male.json")
	engine, has_engine := first_engine(s)
	if !found || !has_engine || !os.exists(fixture(FIXTURES, p.model)) {
		return
	}
	domain.rig_cpu_count = os.get_processor_core_count()

	exact, ok := usecases.rig_run(s, {path = fixture(FIXTURES, p.model), profile = parity_profile(p.profile), fingers = {.L = -1, .R = -1}, exact = true, engine_path = engine})
	if !testing.expectf(t, ok == "", "%s", ok) {
		return
	}
	defer usecases.rig_close_character(exact.wizard.character)
	w := exact.wizard
	expect_landmarks(t, p, w.anatomy)
	expect_bones(t, p, w.rig.bones)
	expect_quality(t, p, w.rig)

	// The skeleton's envelope and heat skinning, candidate by candidate.
	{
		previous := domain.rig_exact_enter(true)
		defer domain.rig_exact_leave(previous)
		raw, error := domain.rig_skeleton_solver_create(w.anatomy, w.profile)
		if !testing.expectf(t, error == "", "%s", error) {
			return
		}
		cache := domain.rig_skinning_cache_make(w.character)
		defer domain.rig_skinning_cache_release(cache)
		raw.weights, error = domain.rig_skinning_solve(w.character, raw, cache)
		testing.expectf(t, error == "", "%s", error)
		worst, at, complete := weights_difference(raw.weights, p.raw, len(raw.bones))
		testing.expect(t, complete, "the rig has another vertex count than the library's")
		testing.expectf(t, worst <= 1e-3, "envelope skinning: vertex %d differs from the library's by %v", at, worst)
		heat, heat_error := domain.rig_heat_skinning_candidates(w.character, raw, false, cache.trunk)
		testing.expectf(t, heat_error == "", "%s", heat_error)
		if testing.expect_value(t, len(heat), len(p.heat)) {
			for candidate, k in heat {
				difference, vertex, same_count := weights_difference(candidate, p.heat[k], len(raw.bones))
				testing.expect(t, same_count, "a heat candidate has another vertex count than the library's")
				testing.expectf(t, difference <= 1e-4, "heat candidate %d: vertex %d differs from the library's by %v", k, vertex, difference)
			}
		}
	}

	fast, fast_error := usecases.rig_run(s, {path = fixture(FIXTURES, p.model), profile = parity_profile(p.profile), fingers = {.L = -1, .R = -1}, engine_path = engine})
	if !testing.expectf(t, fast_error == "", "%s", fast_error) {
		return
	}
	defer usecases.rig_close_character(fast.wizard.character)
	expect_bones(t, p, fast.wizard.rig.bones)
	expect_quality(t, p, fast.wizard.rig)
}

// The glTF reader lands on the library's vertices bit for bit: the first
// three of each mesh, as RigDump's GltfMeshImporter gives them (float bits),
// on Soldier (rotated and scaled nodes over a skin) and CesiumMan. Node
// matrices composed in another order or without .NET 10's fused
// multiply-adds move them by about 3e-5 cm, enough to fail a head repair.
@(test)
rig_import_matches_the_library_vertices :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	data, read_error := os.read_entire_file(fixture(FIXTURES + "parity/", "import_first_vertices.json"), context.allocator)
	if read_error != nil {
		return
	}
	Expected :: []struct {
		model:  string,
		meshes: []struct {
			name:  string,
			first: []u32,
		},
	}
	expected: Expected
	if !testing.expect(t, json.unmarshal(data, &expected) == nil, "import_first_vertices.json does not parse") {
		return
	}
	s := adapters.os_services()
	for model in expected {
		path := fixture(FIXTURES, model.model)
		if !os.exists(path) {
			continue
		}
		character, error := usecases.rig_open_character(s, path)
		if !testing.expectf(t, error == "", "%s: %s", model.model, error) {
			continue
		}
		defer usecases.rig_close_character(character)
		if !testing.expect_value(t, len(character.meshes), len(model.meshes)) {
			continue
		}
		for want, m in model.meshes {
			mesh := character.meshes[m]
			testing.expect_value(t, mesh.name, want.name)
			for bits, k in want.first {
				got := mesh.vertices[k / 3][k % 3]
				testing.expectf(t, transmute(u32)got == bits, "%s %s vertex %d axis %d: %v, the library has %v", model.model, want.name, k / 3, k % 3, got, transmute(f32)bits)
			}
		}
	}
}

// The list of cut indexes outlives the allocator each character registers
// with: a test's arena is gone before the next test registers (appending to
// the list grown in a destroyed arena segfaulted the serial run in
// rig_matches_the_library_on_cesium_man). Each round registers a hexagonal
// tube from an arena of its own, cuts it through its index and releases it;
// the arena's pages then allow no access, as a freed arena's may not.
@(test)
section_indexes_outlive_the_registering_arena :: proc(t: ^testing.T) {
	gone: [3][]byte
	defer for pages in gone {
		virtual.release(raw_data(pages), uint(len(pages)))
	}
	for &pages, round in gone {
		pages, _ = virtual.reserve_and_commit(mem.Megabyte)
		arena: mem.Arena
		mem.arena_init(&arena, pages)
		context.allocator = mem.arena_allocator(&arena)
		character := new(domain.Rig_Character)
		vertices := make([][3]f32, 12)
		triangles := make([dynamic]i32, 0, 36)
		for i in 0 ..< 6 {
			angle := f32(i) * math.TAU / 6
			vertices[i] = {math.cos(angle), math.sin(angle), 0}
			vertices[6 + i] = {math.cos(angle), math.sin(angle), 1}
			j := (i + 1) % 6
			append(&triangles, i32(i), i32(j), i32(6 + i), i32(j), i32(6 + j), i32(6 + i))
		}
		character.meshes = make([]domain.Rig_Mesh_Part, 1)
		character.meshes[0] = {name = "body", vertices = vertices, triangles = triangles[:], kind = .Body}
		domain.rig_sections_register(character)
		sections := domain.rig_mesh_sections_cut(character, {0, 0, 0.5}, {0, 0, 1}, 10, 1e-3)
		testing.expectf(t, len(sections) == 1, "round %d: %d sections across the tube, not 1", round, len(sections))
		domain.rig_sections_release(character)
		virtual.protect(raw_data(pages), uint(len(pages)), virtual.Protect_No_Access)
	}
}

// A dense character (xbot subdivided, 155k vertices) with Human Male: the
// same landmarks and skeleton as the library.
@(test)
rig_matches_the_library_landmarks_on_a_dense_mesh :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	s := adapters.os_services()
	p, found := parity_read("xbot_subd1_155k_human-male.json")
	engine, has_engine := first_engine(s)
	if !found || !has_engine || !os.exists(fixture(FIXTURES, p.model)) {
		return
	}
	domain.rig_cpu_count = os.get_processor_core_count()
	w, ok := parity_anatomy(t, s, p, engine, true)
	if !ok {
		return
	}
	defer usecases.rig_close_character(w.character)
	expect_landmarks(t, p, w.anatomy)
	rig, error := domain.rig_skeleton_solver_create(w.anatomy, w.profile)
	if testing.expectf(t, error == "", "%s", error) {
		expect_bones(t, p, rig.bones)
	}
}
