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
import "../src/formats/kv3"
import "../src/formats/vmdl"
import "../src/usecases"

// A box with four vertices a side, as exporters write one: flat normals, a
// side's coordinates 0 to 1. sides is a mask of the sides it has (-x, +x, -y,
// +y, -z, +z).
@(private = "file")
break_box :: proc(lo, hi: [3]f32, material := 0, sides := 63, inwards := false) -> domain.Mesh {
	positions := make([dynamic][3]f32)
	normals := make([dynamic][3]f32)
	uvs := make([dynamic][2]f32)
	indices := make([dynamic]u32)
	for side in 0 ..< 6 {
		if sides & (1 << uint(side)) == 0 {
			continue
		}
		axis := side / 2
		out := side % 2 == 1
		n: [3]f32
		n[axis] = out ? 1 : -1
		u, v: [3]f32
		u[(axis + 1) % 3], v[(axis + 2) % 3] = 1, 1
		first := u32(len(positions))
		for corner in ([4][2]f32{{0, 0}, {1, 0}, {1, 1}, {0, 1}}) {
			at := (out ? hi : lo) * linalg.abs(n) + (lo + (hi - lo) * corner.x) * u + (lo + (hi - lo) * corner.y) * v
			append(&positions, at)
			append(&normals, inwards ? -n : n)
			append(&uvs, corner)
		}
		if out != inwards {
			append(&indices, first, first + 1, first + 2, first, first + 2, first + 3)
		} else {
			append(&indices, first, first + 2, first + 1, first, first + 3, first + 2)
		}
	}
	parts := make([]domain.Mesh_Part, 1)
	parts[0] = {count = len(indices), material = material}
	return {name = "box", positions = positions[:], normals = normals[:], uvs = uvs[:], indices = indices[:], parts = parts}
}

// A torus: closed, smooth, and with a hole every cut has to go round.
@(private = "file")
break_torus :: proc(major, minor: f32, rings, sides: int) -> domain.Mesh {
	m := domain.Mesh {
		name      = "torus",
		positions = make([][3]f32, rings * sides),
		normals   = make([][3]f32, rings * sides),
		uvs       = make([][2]f32, rings * sides),
		indices   = make([]u32, 6 * rings * sides),
		parts     = make([]domain.Mesh_Part, 1),
	}
	at := 0
	for r in 0 ..< rings {
		a := f32(r) / f32(rings) * math.TAU
		out := [3]f32{math.cos(a), math.sin(a), 0}
		for s in 0 ..< sides {
			b := f32(s) / f32(sides) * math.TAU
			n := out * math.cos(b) + {0, 0, math.sin(b)}
			i := r * sides + s
			m.positions[i], m.normals[i] = out * major + n * minor, n
			m.uvs[i] = {f32(r) / f32(rings), f32(s) / f32(sides)}
			p, q := u32(i), u32(((r + 1) % rings) * sides + s)
			p2, q2 := u32(r * sides + (s + 1) % sides), u32(((r + 1) % rings) * sides + (s + 1) % sides)
			copy(m.indices[at:], []u32{p, q, q2, p, q2, p2})
			at += 6
		}
	}
	m.parts[0] = {count = len(m.indices)}
	return m
}

@(private = "file")
Break_Totals :: struct {
	volume, outside: f64,
	smallest:        f32,
}

// Each piece closed: every edge, by its ends' places, walked as often one way
// as the other. Gives the pieces' volume and outside area, measured from the
// meshes themselves.
@(private = "file")
break_check :: proc(t: ^testing.T, name: string, pieces: []domain.Fracture_Piece, materials: int) -> (sum: Break_Totals) {
	sum.smallest = max(f32)
	unlit := 0
	for p, i in pieces {
		edges := make(map[[2][3]f32]int)
		mesh := p.mesh
		testing.expectf(t, len(mesh.normals) == len(mesh.positions) && len(mesh.uvs) == len(mesh.positions), "%s: piece %d lacks normals or coordinates", name, i)
		volume: f64
		for part in mesh.parts {
			for k := part.first; k + 2 < part.first + part.count; k += 3 {
				q: [3][3]f32
				for &x, j in q {
					x = mesh.positions[mesh.indices[k + j]]
					n := mesh.normals[mesh.indices[k + j]]
					unlit += abs(linalg.length(n) - 1) < 1e-3 ? 0 : 1
				}
				for j in 0 ..< 3 {
					edges[{q[j], q[(j + 1) % 3]}] += 1
				}
				wide :: proc(p: [3]f32) -> [3]f64 {
					return {f64(p.x), f64(p.y), f64(p.z)}
				}
				a, b, c := wide(q[0]), wide(q[1]), wide(q[2])
				cross := linalg.cross(b - a, c - a)
				volume += linalg.dot(a, linalg.cross(b, c)) / 6
				if part.material < materials {
					sum.outside += linalg.length(cross) / 2
				}
			}
		}
		open := 0
		for e, n in edges {
			if e[0] != e[1] && n != (edges[{e[1], e[0]}] or_else 0) {
				open += 1
			}
		}
		testing.expectf(t, open == 0, "%s: piece %d of %d is open along %d edges", name, i, len(pieces), open)
		testing.expectf(t, volume > 0, "%s: piece %d holds %g", name, i, volume)
		testing.expectf(t, abs(volume - p.volume) < 1e-3 * abs(volume) + 1e-4, "%s: piece %d says it holds %g and holds %g", name, i, p.volume, volume)
		sum.volume += volume
		sum.smallest = min(sum.smallest, domain.fracture_size(p))
	}
	testing.expectf(t, unlit == 0, "%s: %d corners have no unit normal", name, unlit)
	return
}

@(private = "file")
break_material :: proc(name: string) -> []domain.Material {
	out := make([]domain.Material, 1)
	out[0] = {name = name, texture = -1}
	return out
}

// Closed models in every style, with rough insides: the pieces are closed,
// add up to the model, keep all of its outside, and none is too small.
@(test)
gibs_pieces_add_up_to_the_model :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	Case :: struct {
		name:   string,
		mesh:   domain.Mesh,
		volume: f64,
		area:   f64,
	}
	box := break_box({-10, -8, 0}, {10, 8, 24})
	pane := break_box({-30, -0.125, 0}, {30, 0.125, 50})
	plank := break_box({0, 0, 0}, {60, 6, 1})
	torus := break_torus(20, 6, 48, 24)
	torus_volume, torus_area: f64
	for k := 0; k < len(torus.indices); k += 3 {
		a, b, c := torus.positions[torus.indices[k]], torus.positions[torus.indices[k + 1]], torus.positions[torus.indices[k + 2]]
		torus_volume += f64(linalg.dot(a, linalg.cross(b, c))) / 6
		torus_area += f64(linalg.length(linalg.cross(b - a, c - a))) / 2
	}
	cases := [?]Case {
		{"box", box, 20 * 16 * 24, 2 * (20 * 16 + 20 * 24 + 16 * 24)},
		{"pane", pane, 60 * 0.25 * 50, 2 * (60 * 0.25 + 60 * 50 + 0.25 * 50)},
		{"plank", plank, 360, 2 * (360 + 60 + 6)},
		{"torus", torus, torus_volume, torus_area},
	}
	for c in cases {
		for style in ([?]domain.Fracture_Style{.Glass, .Wood, .Stone, .Metal}) {
			for seed in 1 ..= 3 {
				o := domain.FRACTURE_DEFAULTS
				o.style, o.seed, o.wall = style, seed, 0
				o.rough = seed == 3 ? 1 : 0.4
				if seed == 2 {
					o.impact = c.mesh.positions[0]
				}
				r := domain.fracture_build({c.mesh}, break_material("grey"), 1, o)
				name := fmt.tprintf("%s, %v, seed %d", c.name, style, seed)
				testing.expectf(t, r.error == "" && len(r.pieces) > 3, "%s: %d pieces %s", name, len(r.pieces), r.error)
				sum := break_check(t, name, r.pieces, 1)
				testing.expectf(t, abs(r.volume - c.volume) < 1e-3 * c.volume, "%s: the model holds %g, not %g", name, r.volume, c.volume)
				testing.expectf(t, abs(sum.volume - c.volume) < 0.01 * c.volume, "%s: the pieces hold %g of %g", name, sum.volume, c.volume)
				testing.expectf(t, abs(sum.outside - c.area) < 0.002 * c.area, "%s: the pieces have %g of the outside's %g", name, sum.outside, c.area)
				testing.expectf(t, sum.smallest >= r.smallest, "%s: a piece is %g long, under %g", name, sum.smallest, r.smallest)
			}
		}
	}
}

@(private = "file")
break_same :: proc(a, b: domain.Fracture_Result) -> bool {
	if len(a.pieces) != len(b.pieces) {
		return false
	}
	for p, i in a.pieces {
		if !slice.equal(p.mesh.positions, b.pieces[i].mesh.positions) || !slice.equal(p.mesh.indices, b.pieces[i].mesh.indices) || !slice.equal(p.mesh.uvs, b.pieces[i].mesh.uvs) {
			return false
		}
	}
	return true
}

// A seed gives the same pieces every time, on one thread or eight; another
// seed gives others.
@(test)
gibs_seed_decides_the_pieces :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	mesh := break_torus(20, 6, 32, 16)
	for style in ([?]domain.Fracture_Style{.Glass, .Wood, .Stone}) {
		o := domain.FRACTURE_DEFAULTS
		o.style, o.threads, o.second_count = style, 1, 3
		one := domain.fracture_build({mesh}, nil, 1, o)
		o.threads = 8
		eight := domain.fracture_build({mesh}, nil, 1, o)
		testing.expectf(t, break_same(one, eight), "%v: the same seed gave other pieces on eight threads", style)
		o.seed = 2
		other := domain.fracture_build({mesh}, nil, 1, o)
		testing.expectf(t, !break_same(one, other), "%v: another seed gave the same pieces", style)
	}
}

// A cube has no longest side to split along.
@(test)
gibs_cuts_a_cube :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	result := domain.fracture_build({break_box({0, 0, 0}, {32, 32, 32})}, nil, 1, domain.FRACTURE_DEFAULTS)
	testing.expect_value(t, result.error, "")
	testing.expect(t, len(result.pieces) > 1)
}

// Meshes that are no closed solid as they come: each still gives closed
// pieces that hold what the thing they stand for does.
@(test)
gibs_mends_open_thin_and_inverted_parts :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	lo, hi := [3]f32{0, 0, 0}, [3]f32{20, 16, 12}
	whole := f64(20 * 16 * 12)
	sheet := break_box({0, 0, 0}, {40, 30, 0}, sides = 1 << 5)
	doubled := break_box({0, 0, 0}, {40, 30, 0}, sides = 1 << 5 | 1 << 4)
	glass := break_material("window_glass")
	Case :: struct {
		name:      string,
		meshes:    []domain.Mesh,
		materials: []domain.Material,
		volume:    f64,
		slack:     f64,
	}
	stone := break_material("stone")
	cases := [?]Case {
		{"no underside", {break_box(lo, hi, sides = 63 - 16)}, stone, whole, 0.01},
		{"no side", {break_box(lo, hi, sides = 63 - 1)}, stone, whole, 0.01},
		{"inside out", {break_box(lo, hi, inwards = true)}, stone, whole, 0.01},
		// A cavity is a part facing inwards within another.
		{"hollow", {break_box(lo, hi), break_box(lo + 2, hi - 2, inwards = true)}, stone, whole - 16 * 12 * 8, 0.01},
		// Two boxes that touch along a side, and one apart.
		{"three shells", {break_box(lo, hi), break_box({20, 0, 0}, {40, 16, 12}), break_box({60, 0, 0}, {64, 4, 4})}, stone, 2 * whole + 64, 0.01},
		{"thin pane", {break_box({0, -0.02, 0}, {60, 0.02, 40})}, glass, 60 * 40 * 0.04, 0.01},
		{"open sheet", {sheet}, glass, 40 * 30 * 0.5, 0.01},
		{"two-sided sheet", {doubled}, glass, 40 * 30 * 0.5, 0.01},
	}
	for c in cases {
		o := domain.FRACTURE_DEFAULTS
		o.wall, o.thickness = 0, 0.5
		r := domain.fracture_build(c.meshes, c.materials, 1, o)
		testing.expectf(t, len(r.pieces) > 1, "%s: %d pieces, %s", c.name, len(r.pieces), r.error)
		sum := break_check(t, c.name, r.pieces, 1)
		testing.expectf(t, abs(sum.volume - c.volume) < c.slack * c.volume, "%s: the pieces hold %g of %g", c.name, sum.volume, c.volume)
		// The outside faces out: with its normals, whichever way it came.
		against := 0
		for p in r.pieces {
			for part in p.mesh.parts {
				if part.material >= 1 {
					continue
				}
				for k := part.first; k < part.first + part.count; k += 3 {
					i := p.mesh.indices[k:][:3]
					face := linalg.cross(p.mesh.positions[i[1]] - p.mesh.positions[i[0]], p.mesh.positions[i[2]] - p.mesh.positions[i[0]])
					against += linalg.dot(face, p.mesh.normals[i[0]]) < -1e-6 ? 1 : 0
				}
			}
		}
		testing.expectf(t, against == 0, "%s: %d faces are lit from behind", c.name, against)
	}
	// A side in two halves of unlike height, their edges meeting others half
	// way: the gap is closed as a gap. A face over the side would show as
	// inside area the size of it.
	split := break_box(lo, hi, sides = 63 - 32)
	base := u32(len(split.positions))
	positions, normals, uvs, indices := slice.to_dynamic(split.positions), slice.to_dynamic(split.normals), slice.to_dynamic(split.uvs), slice.to_dynamic(split.indices)
	for x in ([4]f32{0, 9.5, 10, 20}) {
		append(&positions, [3]f32{x, 0, 12}, [3]f32{x, 16, 12})
		append(&normals, [3]f32{0, 0, 1}, [3]f32{0, 0, 1})
		append(&uvs, [2]f32{x, 0}, [2]f32{x, 1})
	}
	for k in ([2]u32{base, base + 4}) {
		append(&indices, k, k + 2, k + 3, k, k + 3, k + 1)
	}
	split.positions, split.normals, split.uvs, split.indices = positions[:], normals[:], uvs[:], indices[:]
	split.parts[0].count = len(indices)
	o := domain.FRACTURE_DEFAULTS
	o.style = .Parts
	gap := domain.fracture_build({split}, stone, 1, o)
	break_check(t, "gap", gap.pieces, 1)
	if testing.expect_value(t, len(gap.pieces), 1) {
		testing.expectf(t, abs(gap.pieces[0].inside_area - 0.5 * 16) < 0.01, "a gap of 8 is closed with %g", gap.pieces[0].inside_area)
	}
	// Nothing to cut is said, not crashed on.
	empty := domain.fracture_build({}, nil, 1, domain.FRACTURE_DEFAULTS)
	testing.expect(t, empty.error != "" && len(empty.pieces) == 0)
}

// Glass breaks smaller where it is hit, and a second break holds what the
// piece did.
@(test)
gibs_follows_the_impact_and_breaks_twice :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	pane := break_box({-40, -0.15, 0}, {40, 0.15, 60})
	o := domain.FRACTURE_DEFAULTS
	o.style, o.count, o.impact = .Glass, 40, [3]f32{-30, 0, 50}
	r := domain.fracture_build({pane}, nil, 1, o)
	near, far: f64
	near_count, far_count := 0, 0
	for p in r.pieces {
		if linalg.length((p.lo + p.hi) / 2 - {-30, 0, 50}) < 20 {
			near += p.volume
			near_count += 1
		} else {
			far += p.volume
			far_count += 1
		}
	}
	if testing.expectf(t, near_count > 0 && far_count > 0, "%d pieces near the hit, %d far", near_count, far_count) {
		testing.expectf(t, near / f64(near_count) < 0.5 * far / f64(far_count), "pieces near the hit hold %g, far ones %g", near / f64(near_count), far / f64(far_count))
	}

	o = domain.FRACTURE_DEFAULTS
	o.style, o.count, o.second_count, o.second_share = .Stone, 6, 5, 0.1
	r = domain.fracture_build({break_box({0, 0, 0}, {30, 20, 25})}, nil, 1, o)
	again := 0
	for p, i in r.pieces {
		if len(p.pieces) == 0 {
			testing.expectf(t, p.volume < 0.1 * r.volume * 1.0001, "piece %d holds %g of %g and does not break again", i, p.volume, r.volume)
			continue
		}
		again += 1
		sum := break_check(t, "second break", p.pieces, 0)
		testing.expectf(t, abs(sum.volume - p.volume) < 0.01 * p.volume, "piece %d holds %g and its own pieces %g", i, p.volume, sum.volume)
	}
	testing.expect(t, again > 0)
}

// The style and the surface come from the names, by whole words where they
// are short.
@(test)
gibs_reads_what_a_model_is_made_of :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	box := break_box({0, 0, 0}, {30, 20, 25})
	for c in ([?]struct {
			material: string,
			style:    domain.Fracture_Style,
		}{{"window_glass", .Glass}, {"crate_planks_wood", .Wood}, {"old_concrete", .Stone}, {"rusty_barrel", .Metal}, {"office_paintings", .Stone}}) {
		r := domain.fracture_build({box}, break_material(c.material), 1, domain.FRACTURE_DEFAULTS)
		testing.expectf(t, r.style == c.style, "%s breaks as %v (%s), not %v", c.material, r.style, r.reason, c.style)
	}
	testing.expect_value(t, domain.surface_guess("ice_block"), "glass")
	testing.expect_value(t, domain.surface_guess("office_chair"), "default")
	testing.expect_value(t, domain.surface_guess("tin02"), "metal.sheet")
}

@(private = "file")
BREAK_OBJ :: `mtllib crate.mtl
o crate
usemtl wood_planks
v 0 0 0
v 100 0 0
v 100 80 0
v 0 80 0
v 0 0 60
v 100 0 60
v 100 80 60
v 0 80 60
vt 0 0
vt 1 0
vt 1 1
vt 0 1
f 1/1 4/4 3/3 2/2
f 5/1 6/2 7/3 8/4
f 1/1 2/2 6/3 5/4
f 4/1 8/2 7/3 3/4
f 1/1 5/2 8/3 4/4
f 2/1 3/2 7/3 6/4
`

// The files under a folder, relative to it.
@(private = "file")
break_files :: proc(folder: string) -> []string {
	out := make([dynamic]string)
	handle, err := os.open(folder)
	if err != nil {
		return nil
	}
	defer os.close(handle)
	entries, _ := os.read_all_directory(handle, context.allocator)
	for e in entries {
		append(&out, strings.clone(e.name))
	}
	slice.sort(out[:])
	return out[:]
}

// A model made of a mesh file, written, read back and written again: health,
// masses and every piece are there; the second time with fewer pieces leaves
// none of the first's behind; the same again changes nothing.
@(test)
gibs_model_is_written_and_replaced :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	folder := temp_folder(t)
	defer os.remove_all(folder)
	obj := join(folder, "source", "crate.obj")
	put_file(t, obj, BREAK_OBJ)
	put_file(t, join(folder, "source", "crate.mtl"), "newmtl wood_planks\nKd 0.6 0.4 0.2\n")
	models := join(folder, "Assets", "models", "props")
	out := join(models, "crate.vmdl")
	s := adapters.os_services()

	session, open_error := usecases.gibs_open(s, obj, "")
	if !testing.expect_value(t, open_error, "") {
		return
	}
	settings := usecases.gibs_preset(.Crate, session.settings)
	settings.cut.count, settings.health, settings.mass, settings.cut.wall = 12, 85, 40, 0
	settings.cut.second_count, settings.second_health, settings.cut.second_share = 3, 17, 0.05
	result := usecases.gibs_build(session, settings)
	written, write_error := usecases.gibs_write(s, session, settings, result, {to = out}, "")
	if !testing.expect_value(t, write_error, "") || !testing.expect(t, written.written) {
		return
	}
	check :: proc(t: ^testing.T, s: usecases.Services, folder, out: string, result: usecases.Gibs_Result, settings: usecases.Gibs_Settings) {
		model, read_error := vmdl.break_read(read_text(out))
		testing.expect_value(t, read_error, "")
		testing.expect_value(t, model.data.health, settings.health)
		testing.expect_value(t, len(model.pieces), len(result.bodies))
		testing.expect(t, model.has_shapes, "the model has no collision to be hit by")
		mass: f32
		expected := 0
		for p, i in model.pieces {
			text := read_text(join(folder, "Assets", p.model))
			testing.expectf(t, text != "", "%s is listed and not there", p.model)
			piece, _ := vmdl.break_read(text)
			mass += piece.mass
			testing.expectf(t, piece.has_shapes && piece.has_materials, "%s lacks collision or materials", p.model)
			testing.expect_value(t, len(piece.pieces), len(result.bodies[i].pieces))
			testing.expect_value(t, piece.has_data, len(piece.pieces) > 0)
			if piece.has_data {
				testing.expect_value(t, piece.data.health, settings.second_health)
			}
			// The mesh it draws is beside it, in s&box's inches.
			opened, problem := usecases.lod_open(s, join(folder, "Assets", p.model), "")
			testing.expectf(t, problem == "", "%s: %s", p.model, problem)
			testing.expectf(t, abs(opened.size - linalg.length(result.cut.pieces[i].hi - result.cut.pieces[i].lo)) < 0.05 * opened.size, "%s is %g across, not %v", p.model, opened.size, result.cut.pieces[i].hi - result.cut.pieces[i].lo)
			expected += 1 + len(piece.pieces)
		}
		testing.expectf(t, abs(mass - settings.mass) < 0.02 * settings.mass, "the pieces weigh %g kg, not %g", mass, settings.mass)
		meshes := 0
		for name in break_files(join(filepath.dir(out), "gibs")) {
			meshes += strings.has_suffix(name, ".dmx") ? 1 : 0
		}
		testing.expectf(t, meshes == expected, "%d piece meshes lie there for %d pieces", meshes, expected)
	}
	testing.expect(t, result.breaking > 0)
	check(t, s, folder, out, result, settings)
	prefab := read_text(join(models, "crate.prefab"))
	testing.expect(t, strings.contains(prefab, "Sandbox.Prop") && strings.contains(prefab, "models/props/crate.vmdl"))
	testing.expect(t, strings.contains(prefab, "\"Health\": 85"), "a Prop from a prefab without health cannot be broken")

	// Opened again it is as it was left.
	reopened, _ := usecases.gibs_open(s, out, "")
	testing.expect(t, reopened.saved)
	for key in usecases.GIBS_KEYS {
		testing.expect_value(t, usecases.gibs_get(reopened.settings, key), usecases.gibs_get(settings, key))
	}

	// The same again: not a byte of the model, and no backup of it.
	first := read_text(out)
	files := break_files(models)
	written, write_error = usecases.gibs_write(s, session, settings, result, {to = out}, "")
	testing.expect_value(t, write_error, "")
	testing.expect_value(t, read_text(out), first)
	testing.expect_value(t, len(break_files(models)), len(files))

	settings.cut.count, settings.cut.second_count = 5, 0
	result = usecases.gibs_build(session, settings)
	written, write_error = usecases.gibs_write(s, session, settings, result, {to = out, no_backup = true}, "")
	testing.expect_value(t, write_error, "")
	testing.expect(t, len(written.removed) > 0)
	check(t, s, folder, out, result, settings)

	// Another file is not written over.
	put_file(t, join(models, "other.vmdl"), "mine")
	_, write_error = usecases.gibs_write(s, session, settings, result, {to = join(models, "other.vmdl")}, "")
	testing.expect(t, write_error != "")
	testing.expect_value(t, read_text(join(models, "other.vmdl")), "mine")
}

// Only the pieces: nothing of the model, its settings or the project changes,
// a second run takes the place of the first, and a break the model has is left
// its own pieces.
@(test)
gibs_pieces_only_writes_nothing_else :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	folder := temp_folder(t)
	defer os.remove_all(folder)
	models := join(folder, "Assets", "models", "props")
	path := join(models, "crate.vmdl")
	obj := join(folder, "source", "box.obj")
	for place in ([2]string{join(models, "crate"), join(folder, "source", "box")}) {
		put_file(t, strings.concatenate({place, ".obj"}), BREAK_OBJ)
		put_file(t, join(filepath.dir(place), "crate.mtl"), "newmtl wood_planks\nKd 0.6 0.4 0.2\n")
	}
	put_file(t, join(folder, "game.sbproj"), "{}")
	put_file(t, path, BREAK_MODEL)
	s := adapters.os_services()
	write :: proc(t: ^testing.T, s: usecases.Services, source: string, count: int, request: usecases.Gibs_Request) -> usecases.Gibs_Written {
		request := request
		request.pieces_only = true
		session, open_error := usecases.gibs_open(s, source, "")
		testing.expect_value(t, open_error, "")
		settings := session.settings
		settings.cut.count = count
		result := usecases.gibs_build(session, settings)
		written, error := usecases.gibs_write(s, session, settings, result, request, "")
		testing.expect_value(t, error, "")
		testing.expect_value(t, len(written.pieces), len(result.bodies))
		// Each one opens by itself with its materials, its collision and its mass.
		for piece in written.pieces {
			if request.dry_run {
				continue
			}
			text := read_text(piece)
			own, _ := vmdl.break_read(text)
			testing.expectf(t, own.has_shapes && own.mass > 0, "%s has no body", piece)
			opened, problem := usecases.lod_open(s, piece, "")
			testing.expectf(t, problem == "" && opened.triangles > 0, "%s: %s", piece, problem)
			root := piece[:strings.index(piece, "Assets") + len("Assets")]
			doc, _ := vmdl.read(text, {})
			testing.expectf(t, len(doc.material_remaps) > 0, "%s has no materials", piece)
			for remap in doc.material_remaps {
				if strings.contains(remap.to, "/gibs/") {
					testing.expectf(t, os.exists(join(root, remap.to)), "%s is not written", remap.to)
				}
			}
		}
		return written
	}
	count :: proc(folder, suffix: string) -> (n: int) {
		for name in break_files(folder) {
			n += strings.has_suffix(name, suffix) ? 1 : 0
		}
		return
	}

	before := break_files(models)
	dry := write(t, s, path, 9, {dry_run = true})
	testing.expect(t, !dry.written && !os.exists(join(models, "gibs")), "a dry run writes")
	first := write(t, s, path, 9, {})
	again := write(t, s, path, 9, {})
	testing.expect(t, first.written && len(again.removed) == 0)
	testing.expect_value(t, again.pieces[0], first.pieces[0])
	fewer := write(t, s, path, 4, {})
	testing.expect(t, len(fewer.removed) > 0)
	testing.expect_value(t, count(join(models, "gibs"), ".vmdl"), len(fewer.pieces))
	testing.expect_value(t, count(join(models, "gibs"), ".dmx"), len(fewer.pieces))
	testing.expect_value(t, read_text(path), BREAK_MODEL)
	after := break_files(models)
	testing.expectf(t, len(after) == len(before) + 1 && slice.contains(after, "gibs"), "beside the model: %v, was %v", after, before)
	testing.expect_value(t, len(break_files(folder)), 3)

	// A piece is a model as any other.
	inner := write(t, s, fewer.pieces[0], 3, {})
	testing.expect(t, len(inner.pieces) > 1)
	testing.expect_value(t, count(join(models, "gibs"), ".vmdl"), len(fewer.pieces))

	// A mesh file's materials come along, the model it names does not.
	box := join(folder, "Assets", "models", "box", "box.vmdl")
	made := write(t, s, obj, 5, {to = box})
	testing.expect_value(t, len(write(t, s, obj, 5, {to = box}).removed), 0)
	testing.expect(t, strings.contains(read_text(join(filepath.dir(box), "gibs", "box", "materials", "wood_planks.vmat")), "Written by toolgun"))
	testing.expect_value(t, len(break_files(filepath.dir(box))), 1)
	write(t, s, obj, 5, {to = box, keep_settings = true})
	_, _, found := usecases.gibs_saved(s, box)
	testing.expect(t, found, "the settings asked for are not kept")

	// A break in the model keeps its pieces beside them, and they theirs.
	session, _ := usecases.gibs_open(s, path, "")
	session.settings.cut.count = 5
	_, error := usecases.gibs_write(s, session, session.settings, usecases.gibs_build(session, session.settings), {no_backup = true}, "")
	testing.expect_value(t, error, "")
	broken, _ := vmdl.break_read(read_text(path))
	kept := read_text(join(folder, "Assets", broken.pieces[0].model))
	text := read_text(path)
	write(t, s, path, 3, {})
	testing.expect_value(t, read_text(path), text)
	testing.expect_value(t, read_text(join(folder, "Assets", broken.pieces[0].model)), kept)
	_ = made
}

@(private = "file")
BREAK_MODEL :: `<!-- kv3 encoding:text:version{e21c7f3c-8a33-41c5-9977-a76d3a32aa0d} format:modeldoc30:version{8c2d7a91-9c42-4bf0-883a-5a3b1762d4f1} -->
{
	rootNode = 
	{
		_class = "RootNode"
		children = 
		[
			{
				_class = "GameDataList"
				children = 
				[
					{
						_class = "GenericGameData"
						game_class = "mine"
						game_keys = { value = 3 }
					},
				]
			},
			{
				_class = "MaterialGroupList"
				children = 
				[
					{
						_class = "DefaultMaterialGroup"
						remaps = 
						[
							{ from = "wood_planks.vmat" to = "materials/planks.vmat" },
						]
					},
					{
						_class = "MaterialGroup"
						name = "wet"
						remaps = 
						[
							{ from = "materials/planks.vmat" to = "materials/planks_wet.vmat" },
						]
					},
				]
			},
			{
				_class = "RenderMeshList"
				children = 
				[
					{
						_class = "RenderMeshFile"
						filename = "models/props/crate.obj"
					},
				]
			},
			{
				_class = "PhysicsShapeList"
				children = 
				[
					{
						_class = "PhysicsShapeBox"
						surface_prop = "wood"
						dimensions = [ 1.0, 1.0, 1.0 ]
					},
				]
			},
			{
				_class = "BreakPieceList"
				children = 
				[
					{
						_class = "BreakPieceExternal"
						model = "models/props/old_gib.vmdl"
					},
				]
			},
		]
	}
}
`

// Written into a model that exists: only its health and pieces change, a
// backup has the rest as it was, and the pieces have its material groups.
@(test)
gibs_leaves_the_rest_of_a_model_alone :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	folder := temp_folder(t)
	defer os.remove_all(folder)
	models := join(folder, "Assets", "models", "props")
	path := join(models, "crate.vmdl")
	put_file(t, path, BREAK_MODEL)
	put_file(t, join(models, "crate.obj"), BREAK_OBJ)
	put_file(t, join(models, "crate.mtl"), "newmtl wood_planks\nKd 0.6 0.4 0.2\n")
	s := adapters.os_services()
	session, open_error := usecases.gibs_open(s, path, "")
	if !testing.expect_value(t, open_error, "") {
		return
	}
	settings := session.settings
	settings.cut.count = 6
	result := usecases.gibs_build(session, settings)
	written, write_error := usecases.gibs_write(s, session, settings, result, {}, "")
	testing.expect_value(t, write_error, "")
	backup := ""
	for f in written.files {
		if f.kind == .Backup {
			backup = f.path
		}
	}
	testing.expect_value(t, read_text(backup), BREAK_MODEL)
	text := read_text(path)
	// Every list but its own two as it was, byte for byte.
	for class in ([?]string{"MaterialGroupList", "RenderMeshList", "PhysicsShapeList"}) {
		node :: proc(text, class: string) -> string {
			at := strings.index(text, strings.concatenate({"_class = \"", class, "\""}))
			end := strings.index(text[at:], "\n\t\t\t}")
			return at < 0 || end < 0 ? "" : text[at:][:end]
		}
		testing.expect(t, node(text, class) != "" && node(text, class) == node(BREAK_MODEL, class), class)
	}
	model, read_error := vmdl.break_read(text)
	testing.expect_value(t, read_error, "")
	testing.expect_value(t, model.data.health, 100)
	testing.expect_value(t, len(model.pieces), len(result.bodies))
	testing.expect(t, strings.contains(text, "game_class = \"mine\""), "the model's other game data went")
	testing.expect(t, !strings.contains(text, "old_gib"))
	piece := read_text(join(folder, "Assets", model.pieces[0].model))
	groups := vmdl.material_group_list(piece)
	testing.expect_value(t, len(kv3.get_array(groups, "children")), 2)
	testing.expect(t, strings.contains(piece, "materials/planks_wet.vmat"))
	testing.expect_value(t, model.surfaces[0], "wood")
}

// Every setting's text reads back as it was written, in every preset.
@(test)
gibs_settings_read_back :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	for preset in usecases.Gibs_Preset {
		s := usecases.gibs_preset(preset, usecases.gibs_defaults())
		s.cut.impact, s.cut.grain, s.surface, s.inside = [3]f32{1.5, -2, 30}, [3]f32{0, 1, 0}, "wood", "materials/x.vmat"
		s.cut.slices = {{name = "arm_l", at = {1, 2, 3}, normal = {0, 0, 1}, along = {1, 0, 0}, reach = {4, 5.5}, bone = "upper_arm"}, {at = {-1, 0, 0.25}, normal = {1, 0, 0}, along = {0, 0, 1}}}
		s.cut.choices = {{at = {1, 2, 4}, style = .Wood, count = 7, inside = "meat.png", surface = "metal"}}
		back := usecases.gibs_defaults()
		for key in usecases.GIBS_KEYS {
			text := usecases.gibs_get(s, key)
			problem := usecases.gibs_set(&back, key, text)
			testing.expectf(t, problem == "" && text != "", "%v: %s %q: %s", preset, key, text, problem)
		}
		testing.expect(t, back.cut.impact == s.cut.impact && back.cut.grain == s.cut.grain && back.cut.second_share == s.cut.second_share && back.inside == s.inside)
		if testing.expect_value(t, len(back.cut.slices), 2) && testing.expect_value(t, len(back.cut.choices), 1) {
			testing.expect_value(t, back.cut.slices[0], s.cut.slices[0])
			testing.expect_value(t, back.cut.slices[1], s.cut.slices[1])
			testing.expect_value(t, back.cut.choices[0], s.cut.choices[0])
		}
	}
	s := usecases.gibs_defaults()
	for bad in ([?][2]string{{"pieces", "0.5"}, {"pieces", "9999"}, {"variation", "2"}, {"impact", "1,2"}, {"grain", "0,0,0"}, {"style", "cheese"}, {"health", "0"}, {"inside", "wood.txt"}, {"flammable", "yes"}, {"nothing", "1"}}) {
		testing.expectf(t, usecases.gibs_set(&s, bad[0], bad[1]) != "", "%s takes %s", bad[0], bad[1])
	}
}
