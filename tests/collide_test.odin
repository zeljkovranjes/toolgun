package tests

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem/virtual"
import "core:os"
import "core:strings"


import "core:testing"


import "../src/adapters"
import "../src/domain"
import "../src/formats/dmx"
import "../src/formats/model"
import "../src/formats/vmdl"
import "../src/presenters"
import "../src/usecases"




// Meshes made for these tests, in inches, Z up.
@(private = "file")
Made :: struct {
	positions: [dynamic][3]f32,
	indices:   [dynamic]u32,
}

@(private = "file")
made_quad :: proc(m: ^Made, a, b, c, d: [3]f32) {
	first := u32(len(m.positions))
	append(&m.positions, a, b, c, d)
	append(&m.indices, first, first + 1, first + 2, first, first + 2, first + 3)
}

// A box, its faces out, or in with inward; without are faces left out (0 to 5:
// low and high in X, Y and Z).
@(private = "file")
made_box :: proc(m: ^Made, lo, hi: [3]f32, inward := false, without: bit_set[0 ..= 5] = {}) {
	for axis in 0 ..< 3 {
		u, v := (axis + 1) % 3, (axis + 2) % 3
		for side in 0 ..< 2 {
			if axis * 2 + side in without {
				continue
			}
			q: [4][3]f32
			for k in 0 ..< 4 {
				q[k][axis] = side == 0 ? lo[axis] : hi[axis]
				q[k][u] = k == 1 || k == 2 ? hi[u] : lo[u]
				q[k][v] = k >= 2 ? hi[v] : lo[v]
			}
			if (side == 1) != inward {
				made_quad(m, q[0], q[1], q[2], q[3])
			} else {
				made_quad(m, q[3], q[2], q[1], q[0])
			}
		}
	}
}

// A wall round the Z axis from low to high, open at both ends, or with a
// floor as thick as it.
@(private = "file")
made_tube :: proc(m: ^Made, outer, inner, low, high: f32, floor: f32 = 0) {
	SIDES :: 32
	ring :: proc(r, turn, z: f32) -> [3]f32 {
		return {r * math.cos(turn), r * math.sin(turn), z}
	}
	for i in 0 ..< SIDES {
		a, b := f32(i) / SIDES * math.TAU, f32(i + 1) / SIDES * math.TAU
		made_quad(m, ring(outer, a, low), ring(outer, b, low), ring(outer, b, high), ring(outer, a, high))
		made_quad(m, ring(inner, b, low + floor), ring(inner, a, low + floor), ring(inner, a, high), ring(inner, b, high))
		made_quad(m, ring(outer, a, high), ring(outer, b, high), ring(inner, b, high), ring(inner, a, high))
		if floor == 0 {
			made_quad(m, ring(outer, b, low), ring(outer, a, low), ring(inner, a, low), ring(inner, b, low))
			continue
		}
		made_quad(m, {0, 0, low}, ring(outer, b, low), ring(outer, a, low), {0, 0, low})
		made_quad(m, {0, 0, low + floor}, ring(inner, a, low + floor), ring(inner, b, low + floor), {0, 0, low + floor})
	}
}

@(private = "file")
made_mesh :: proc(m: Made) -> domain.Mesh {
	return {positions = m.positions[:], indices = m.indices[:]}
}

@(private = "file")
Followed :: struct {
	shapes:   []domain.Collision_Shape,
	measures: domain.Collision_Measures,
}

@(private = "file")
followed :: proc(m: Made, within: f64 = 0, max_hulls := domain.FOLLOW_MAX_HULLS) -> (f: Followed) {
	options := domain.collision_defaults(.Follow)
	options.within, options.max_hulls = within, max_hulls
	f.shapes = domain.collision_build({made_mesh(m)}, nil, options, measures = &f.measures)
	return
}

@(private = "file")
filled :: proc(shapes: []domain.Collision_Shape, p: [3]f32) -> bool {
	next: for s in shapes {
		if len(s.triangles) == 0 {
			continue
		}
		for t in s.triangles {
			a := s.points[t[0]]
			n := linalg.normalize0(linalg.cross(s.points[t[1]] - a, s.points[t[2]] - a))
			if linalg.dot(n, p - a) > 0.001 {
				continue next
			}
		}
		return true
	}
	return false
}

// Every made mesh: no hull reaches farther than the tolerance into air somebody
// gets to, the whole surface is covered, the hulls are few and have few
// corners, what is open stays open and what is solid is held, and a second run
// gives the very same.
@(test)
collision_follows_made_meshes :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	domain.rig_cpu_count = os.get_processor_core_count()
	Case :: struct {
		name:       string,
		mesh:       Made,
		least, most: int,
		free, held: [][3]f32,
	}
	cases := make([dynamic]Case)

	table: Made
	made_box(&table, {-24, -14, 28}, {24, 14, 30})
	for x in ([2]f32{-22, 22}) {
		for y in ([2]f32{-12, 12}) {
			made_box(&table, {x - 1, y - 1, 0}, {x + 1, y + 1, 28})
		}
	}
	append(&cases, Case{"table", table, 5, 5, {{0, 0, 14}, {0, 0, 26.5}, {22, 0, 10}, {0, 12, 20}, {0, 0, 32}}, {{0, 0, 29}, {22, 12, 10}, {-22, -12, 1}}})

	u_shape: Made
	// One outline drawn through, no loose parts to take it apart by.
	outline := [8][2]f32{{0, 0}, {30, 0}, {30, 24}, {24, 24}, {24, 6}, {6, 6}, {6, 24}, {0, 24}}
	for p, i in outline {
		q := outline[(i + 1) % 8]
		made_quad(&u_shape, {p.x, -5, p.y}, {p.x, 5, p.y}, {q.x, 5, q.y}, {q.x, -5, q.y})
	}
	for r in ([3][4]f32{{0, 0, 30, 6}, {0, 6, 6, 24}, {24, 6, 30, 24}}) {
		made_quad(&u_shape, {r[0], -5, r[1]}, {r[2], -5, r[1]}, {r[2], -5, r[3]}, {r[0], -5, r[3]})
		made_quad(&u_shape, {r[0], 5, r[3]}, {r[2], 5, r[3]}, {r[2], 5, r[1]}, {r[0], 5, r[1]})
	}
	append(&cases, Case{"U shape", u_shape, 3, 3, {{15, 0, 15}, {15, 0, 23}, {8, 0, 10}}, {{3, 0, 20}, {27, 0, 20}, {15, 0, 3}}})

	tube: Made
	made_tube(&tube, 10, 9, 0, 40)
	append(&cases, Case{"tube", tube, 6, 16, {{0, 0, 20}, {0, 0, 1}, {7, 0, 20}, {0, -7, 39}}, {{9.5, 0, 20}, {-9.4, 0, 5}}})

	bucket: Made
	made_tube(&bucket, 7, 6.5, 0, 14, 0.5)
	append(&cases, Case{"bucket", bucket, 7, 18, {{0, 0, 2}, {0, 0, 13}, {5, 0, 7}}, {{6.7, 0, 7}, {0, 0, 0.3}}})

	box: Made
	made_box(&box, {-10, -10, 0}, {10, 10, 20})
	made_box(&box, {-9, -9, 1}, {9, 9, 19}, inward = true)
	made_box(&box, {-9, -0.2, 1}, {9, 0.2, 12})
	append(&cases, Case{"closed box with inner faces", box, 1, 1, {{0, 0, 22}, {12, 0, 10}}, {{0, 5, 15}, {9.9, 0, 10}}})

	// A rock's or a cupboard's back, left out since nobody sees it.
	open_back: Made
	made_box(&open_back, {0, -10, 0}, {12, 10, 20}, without = {0})
	append(&cases, Case{"box without its back", open_back, 1, 1, {{14, 0, 10}}, {{6, 0, 10}}})

	sheet: Made
	made_quad(&sheet, {-20, -12, 30}, {20, -12, 30}, {20, 12, 30}, {-20, 12, 30})
	append(&cases, Case{"thin sheet", sheet, 1, 1, {{0, 0, 31}, {0, 0, 29}}, {{0, 0, 30}, {19, 11, 30.1}}})

	chair: Made
	made_box(&chair, {-9, -9, 17}, {9, 9, 18.5})
	for x in ([2]f32{-8, 8}) {
		for y in ([2]f32{-8, 8}) {
			made_box(&chair, {x - 0.75, y - 0.75, 0}, {x + 0.75, y + 0.75, 17})
		}
		made_box(&chair, {x - 0.75, -8.75, 18.5}, {x + 0.75, -7.25, 36})
	}
	made_box(&chair, {-7.25, -8.5, 31}, {7.25, -7.5, 35})
	append(&cases, Case{"chair", chair, 6, 9, {{0, 0, 8}, {0, 0, 25}, {0, -8, 25}, {8, 0, 8}}, {{0, 0, 18}, {8, 8, 5}, {0, -8, 33}, {8, -8, 25}}})

	for c in cases {
		f := followed(c.mesh)
		m := f.measures
		testing.expectf(t, m.after.reach <= m.within * 1.01, "%s: a hull reaches %.2f in into open air at %v, %.2f allowed", c.name, m.after.reach, m.after.reach_at, m.within)
		testing.expectf(t, m.after.bare < 0.001 && m.after.gap <= m.within * 1.05, "%s: %.1f%% of its surface is bare, %.2f in at %v", c.name, m.after.bare * 100, m.after.gap, m.after.gap_at)
		testing.expectf(t, len(f.shapes) >= c.least && len(f.shapes) <= c.most, "%s: %d hulls", c.name, len(f.shapes))
		for s in f.shapes {
			testing.expectf(t, len(s.points) <= domain.FOLLOW_CORNERS, "%s: a hull has %d corners", c.name, len(s.points))
		}
		for p in c.free {
			testing.expectf(t, !filled(f.shapes, p), "%s: a hull fills %v", c.name, p)
		}
		for p in c.held {
			testing.expectf(t, filled(f.shapes, p), "%s: no hull holds %v", c.name, p)
		}
		again := followed(c.mesh)
		same := len(again.shapes) == len(f.shapes)
		for s, i in f.shapes {
			same &&= len(again.shapes[i].points) == len(s.points)
			for p, k in s.points {
				same &&= again.shapes[i].points[k] == p
			}
		}
		testing.expectf(t, same, "%s: a second run gives other hulls", c.name)
	}
}

// The most hulls are kept to, and it is said when they are too few; a wider
// tolerance needs fewer.
@(test)
collision_follow_keeps_to_its_limits :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	tube: Made
	made_tube(&tube, 10, 9, 0, 40)
	close := followed(tube)
	capped := followed(tube, max_hulls = 3)
	testing.expectf(t, len(capped.shapes) <= 3, "%d hulls of at most 3", len(capped.shapes))
	testing.expect(t, capped.measures.bound, "3 hulls round a tube are not said to be too few")
	testing.expect(t, capped.measures.after.bare < 0.001, "the capped hulls leave the tube bare")
	testing.expect(t, !close.measures.bound)
	loose := followed(tube, within = 2)
	testing.expectf(t, len(loose.shapes) < len(close.shapes), "%d hulls at 2 in, %d at %.2f in", len(loose.shapes), len(close.shapes), close.measures.within)
	testing.expectf(t, loose.measures.after.reach <= 2.02, "off by %.2f in where 2 are allowed", loose.measures.after.reach)
}

// What a box round a table is off by is the air under it; one that leaves half
// of it out is bare there.
@(test)
collision_is_measured_by_the_air_it_takes_in :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	table: Made
	made_box(&table, {-24, -14, 28}, {24, 14, 30})
	for x in ([2]f32{-22, 22}) {
		for y in ([2]f32{-12, 12}) {
			made_box(&table, {x - 1, y - 1, 0}, {x + 1, y + 1, 28})
		}
	}
	box :: proc(lo, hi: [3]f64) -> domain.Collision_Solid {
		points := make([][3]f64, 8)
		for &p, i in points {
			p = {i & 1 == 0 ? lo.x : hi.x, i & 2 == 0 ? lo.y : hi.y, i & 4 == 0 ? lo.z : hi.z}
		}
		return domain.collision_solid(points)
	}
	measured :: proc(m: Made, own: []domain.Collision_Solid) -> domain.Collision_Measure {
		measures := domain.Collision_Measures {
			own = own,
		}
		domain.collision_build({made_mesh(m)}, nil, {mode = .None}, measures = &measures)
		return measures.before
	}
	whole := measured(table, {box({-24, -14, 0}, {24, 14, 30})})
	// The middle of the floor under it: as far from the legs as it gets.
	legs := math.sqrt(f64(21 * 21 + 11 * 11))
	testing.expectf(t, whole.reach > 20 && whole.reach < legs + 0.5, "the box reaches %.1f in", whole.reach)
	testing.expectf(t, abs(whole.reach_at.x) < 3 && abs(whole.reach_at.y) < 3, "farthest at %v, not under the middle", whole.reach_at)
	testing.expectf(t, whole.bare == 0, "%.1f%% bare within a box round all of it", whole.bare * 100)
	half := measured(table, {box({-24, -14, 28}, {0, 14, 30})})
	testing.expectf(t, half.reach < 0.5, "a box in the top reaches %.2f in", half.reach)
	testing.expectf(t, half.bare > 0.4 && half.bare < 0.8 && half.gap > 24, "%.0f%% bare, %.1f in at most", half.bare * 100, half.gap)
	off, _ := domain.collision_worst(half)
	testing.expect_value(t, off, half.gap)
}

@(private = "file")
made_obj :: proc(m: Made) -> string {
	b := strings.builder_make()
	for p in m.positions {
		// Y up, as an OBJ is.
		fmt.sbprintf(&b, "v %f %f %f\n", p.y, p.z, p.x)
	}
	for i := 0; i < len(m.indices); i += 3 {
		fmt.sbprintf(&b, "f %d %d %d\n", m.indices[i] + 1, m.indices[i + 1] + 1, m.indices[i + 2] + 1)
	}
	return strings.to_string(b)
}

@(private = "file")
collide_model :: proc(mesh, shapes: string, extra := "") -> string {
	return fmt.aprintf(`<!-- kv3 encoding:text:version{{e21c7f3c-8a33-41c5-9977-a76d3a32aa0d}} format:modeldoc29:version{{3cec427c-1b0e-4d48-a90a-0436f33a6041}} -->
{{
	rootNode = 
	{{
		_class = "RootNode"
		children = 
		[
			{{
				_class = "RenderMeshList"
				children = 
				[
					{{
						_class = "RenderMeshFile"
						name = "body"
						filename = "%s"
						import_scale = 1.0
					}},
				]
			}},
			{{
				_class = "PhysicsShapeList"
				children = 
				[
%s
				]
			}},
%s
		]
	}}
}}
`, mesh, shapes, extra)
}

// A folder's models are measured each in its own way, the worst first, and a
// fit puts right what was off: it keeps the shape the user names byte for byte,
// hands on surface and tags, backs the model up and leaves the rest of its text.
@(test)
collide_checks_a_folder_and_fits_a_model :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	root := temp_folder(t)
	defer os.remove_all(root)
	s := adapters.os_services()
	models := join(root, "Assets", "models")
	put_file(t, join(root, "prop.sbproj"), `{"Title":"Prop","Type":"game","Org":"local","Ident":"prop"}`)
	table: Made
	made_box(&table, {-24, -14, 28}, {24, 14, 30})
	legs: Made
	for x in ([2]f32{-22, 22}) {
		for y in ([2]f32{-12, 12}) {
			made_box(&table, {x - 1, y - 1, 0}, {x + 1, y + 1, 28})
			made_box(&legs, {x - 1, y - 1, 0}, {x + 1, y + 1, 28})
		}
	}
	put_file(t, join(models, "table.obj"), made_obj(table))
	put_file(t, join(models, "legs.obj"), made_obj(legs))
	AROUND :: `{ _class = "PhysicsShapeBox" name = "around" parent_bone = "" surface_prop = "wood" collision_tags = "solid prop" origin = [ 0.0, 0.0, 15.0 ] angles = [ 0.0, 0.0, 0.0 ] dimensions = [ 48.0, 28.0, 30.0 ] },`
	TOP :: `{ _class = "PhysicsShapeBox"  name = "Top by hand" parent_bone = "" surface_prop = "glass" origin = [ 0.0, 0.0, 29.0 ] dimensions = [ 48.0, 28.0, 2.0 ] hand_made = true },`
	LEGS :: `{ _class = "PhysicsHullFile" name = "legs" filename = "models/legs.obj" import_scale = 1.0 import_mode = "HullPerElement" },`
	BODY :: `			{ _class = "GameDataList" children = [ { _class = "GenericGameData" name = "mine" } ] },`
	put_file(t, join(models, "around.vmdl"), collide_model("models/table.obj", AROUND + "\n" + TOP, BODY))
	put_file(t, join(models, "good.vmdl"), collide_model("models/table.obj", TOP + "\n" + LEGS))
	put_file(t, join(models, "one_hull.vmdl"), collide_model("models/table.obj", `{ _class = "PhysicsHullFromRender" name = "all" },`))
	put_file(t, join(models, "bare.vmdl"), collide_model("models/table.obj", ""))
	put_file(t, join(models, "drawn.vmdl"), collide_model("models/table.obj", `{ _class = "PhysicsMeshFromRender" name = "drawn" },`))

	for path in ([2]string{join(root, "prop.sbproj"), models}) {
		report, check_error := usecases.collide_check(s, path, 0, "")
		testing.expect_value(t, check_error, "")
		if !testing.expect_value(t, len(report.rows), 5) {
			return
		}
		testing.expect_value(t, report.over, 2)
		testing.expect_value(t, report.counts[.No_Collision], 1)
		for r in report.rows {
			name := slashed(r.path)
			switch {
			case strings.has_suffix(name, "good.vmdl"):
				testing.expectf(t, !r.over && r.shapes == 5, "good: %d shapes, %.2f in, %.1f%% bare", r.shapes, r.measure.reach, r.measure.bare * 100)
			case strings.has_suffix(name, "drawn.vmdl"):
				testing.expectf(t, !r.over && r.measure.reach < 0.01, "what is drawn is %.2f in off itself", r.measure.reach)
			case strings.has_suffix(name, "bare.vmdl"):
				testing.expect_value(t, r.state, usecases.Collide_State.No_Collision)
			case:
				testing.expectf(t, r.over && r.measure.reach > 20, "%s: %.2f in", name, r.measure.reach)
			}
		}
		testing.expect(t, report.rows[0].over && report.rows[1].over && report.rows[0].off >= report.rows[1].off, "the worst are not first")
		testing.expect(t, strings.contains(presenters.collide_summary(report), "2 of 4 models are over the limit."), presenters.collide_summary(report))
	}
	wide, _ := usecases.collide_check(s, join(models, "around.vmdl"), 1, "")
	testing.expect_value(t, wide.over, 0)

	path := join(models, "around.vmdl")
	before := read_text(path)
	session, open_error := usecases.lod_open(s, path, "")
	testing.expect_value(t, open_error, "")
	testing.expect_value(t, usecases.lod_read_collision(s, &session), "")
	// The window builds on another job's session, whose scratch is long gone.
	free_all(context.temp_allocator)
	scribble := make([]u8, 64 * 1024, context.temp_allocator)
	for &b in scribble {
		b = '?'
	}
	testing.expect(t, usecases.lod_keep_problem(session, {"no such"}) != "")
	keep := []string{"by HAND"}
	testing.expect_value(t, usecases.lod_keep_problem(session, keep), "")
	result := usecases.lod_build(session, {no_lods = true, keep = keep, collision = domain.collision_defaults(.Follow)})
	testing.expect_value(t, result.kept, 1)
	testing.expectf(t, len(result.shapes) == 4, "%d hulls for four legs beside a kept top", len(result.shapes))
	testing.expect(t, result.measures.before.reach > 20 && !domain.collision_over(result.measures.after, result.measures.within))
	dry, dry_error := usecases.lod_write(s, session, result, {dry_run = true}, "")
	testing.expect_value(t, dry_error, "")
	testing.expect(t, !dry.written && read_text(path) == before, "a dry run wrote")
	written, write_error := usecases.lod_write(s, session, result, {}, "")
	testing.expect_value(t, write_error, "")
	testing.expect_value(t, written.replaced_shapes, 1)
	backed_up := false
	for f in written.files {
		backed_up ||= f.kind == .Backup && read_text(f.path) == before
	}
	testing.expect(t, backed_up, "no backup of the model as it was")
	after := read_text(path)
	testing.expect(t, strings.contains(after, TOP) && strings.contains(after, BODY) && !strings.contains(after, `"around"`), after)
	doc, _ := vmdl.read(after, {})
	testing.expect_value(t, len(doc.physics.shapes), 5)
	for shape in doc.physics.shapes {
		if shape.class == .Hull {
			testing.expect_value(t, shape.surface, "wood")
			testing.expect_value(t, shape.tags, "solid prop")
		}
	}
	again, _ := usecases.collide_check(s, path, 0, "")
	testing.expectf(t, again.over == 0, "still %.2f in off", again.rows[0].off)

	// What fits is left alone, unless something else than it is asked for.
	session, _ = usecases.lod_open(s, path, "")
	testing.expect_value(t, usecases.lod_read_collision(s, &session), "")
	fit := usecases.Lod_Options{no_lods = true, collision = domain.collision_defaults(.Follow)}
	_, stays := usecases.lod_collision_stays(session, fit, "", false)
	testing.expect(t, stays, "it fits and is made anew")
	_, stays = usecases.lod_collision_stays(session, fit, "", true)
	testing.expect(t, !stays, "--force")
	_, stays = usecases.lod_collision_stays(session, fit, "new.vmdl", false)
	testing.expect(t, !stays, "--to")
	fit.collision.surface = "metal"
	_, stays = usecases.lod_collision_stays(session, fit, "", false)
	testing.expect(t, !stays, "--surface")
	fit.collision = domain.collision_defaults(.Follow)
	fit.collision.max_hulls = 3
	_, stays = usecases.lod_collision_stays(session, fit, "", false)
	testing.expect(t, !stays, "--max-hulls")
}

// A shape to keep that a prefab inside the list brings keeps the whole prefab;
// another prefab there goes with what it holds.
@(test)
collide_keeps_a_prefab_whole :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	root := temp_folder(t)
	defer os.remove_all(root)
	s := adapters.os_services()
	models := join(root, "Assets", "models")
	block: Made
	made_box(&block, {-24, -14, 0}, {24, 14, 30})
	put_file(t, join(models, "block.obj"), made_obj(block))
	shape :: proc(name: string, z: f32) -> string {
		return fmt.aprintf(`{{ _class = "PhysicsShapeBox" name = "%s" parent_bone = "" surface_prop = "metal" origin = [ 0.0, 0.0, %f ] dimensions = [ 4.0, 4.0, 4.0 ] }},`, name, z)
	}
	put_file(t, join(models, "held.vmdl"), collide_model("", strings.concatenate({shape("pre_handle", 10), shape("other", 20)})))
	put_file(t, join(models, "gone.vmdl"), collide_model("", shape("knob", 10)))
	HELD :: `{ _class = "Prefab" target_file = "models/held.vmdl" },`
	GONE :: `{ _class = "Prefab" target_file = "models/gone.vmdl" },`
	path := join(models, "block.vmdl")
	put_file(t, path, collide_model("models/block.obj", strings.concatenate({HELD, "\n", GONE, "\n", shape("own", 15)})))
	session, open_error := usecases.lod_open(s, path, "")
	testing.expect_value(t, open_error, "")
	testing.expect_value(t, usecases.lod_read_collision(s, &session), "")
	keep := []string{"handle"}
	testing.expect_value(t, usecases.lod_keep_problem(session, keep), "")
	result := usecases.lod_build(session, {no_lods = true, keep = keep, collision = domain.collision_defaults(.Follow)})
	testing.expect_value(t, result.kept, 2)
	written, write_error := usecases.lod_write(s, session, result, {}, "")
	testing.expect_value(t, write_error, "")
	testing.expect_value(t, written.replaced_shapes, 2)
	after := read_text(path)
	testing.expect(t, strings.contains(after, HELD) && !strings.contains(after, GONE) && !strings.contains(after, `"own"`), after)
}

// A prop whose shapes hang on its root bone, turned and moved: they are measured
// where that bone has them, and the new hulls are on it too, in its frame.
@(test)
collide_follows_a_turned_root_bone :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	root := temp_folder(t)
	defer os.remove_all(root)
	s := adapters.os_services()
	block: Made
	made_box(&block, {20, 4, 0}, {40, 12, 30})
	mesh := made_mesh(block)
	mesh.name = "body"
	mesh.joints = make([][4]u16, len(mesh.positions))
	mesh.weights = make([][4]f32, len(mesh.positions))
	for &w in mesh.weights {
		w = {1, 0, 0, 0}
	}
	mesh.parts = make([]model.Mesh_Part, 1)
	mesh.parts[0] = {count = len(mesh.indices)}
	bones := make([]model.Bone, 1)
	rest := model.TRANSFORM_IDENTITY
	rest.translation = {30, 8, 0}
	rest.rotation = linalg.quaternion_angle_axis_f32(math.PI / 2, {0, 0, 1})
	bones[0] = {name = "root", parent = -1, rest = rest}
	file := string(dmx.write_model({bones = bones, up_axis = .Z, unit_meters = domain.INCH_METERS}, {mesh}, {"wood"}, "body", .Text))
	path := join(root, "Assets", "models", "block.vmdl")
	put_file(t, join(root, "Assets", "models", "block.dmx"), file)
	// 8 along the bone's X is 8 along the model's Y.
	put_file(t, path, collide_model("models/block.dmx", `{ _class = "PhysicsShapeBox" parent_bone = "root" surface_prop = "metal" origin = [ 0.0, 0.0, 15.0 ] dimensions = [ 8.0, 20.0, 30.0 ] },`))
	report, check_error := usecases.collide_check(s, path, 0, "")
	testing.expect_value(t, check_error, "")
	testing.expectf(t, report.over == 0 && report.rows[0].measure.bare == 0, "the box is %.1f in off, %.0f%% bare", report.rows[0].measure.reach, report.rows[0].measure.bare * 100)

	session, _ := usecases.lod_open(s, path, "")
	testing.expect_value(t, usecases.lod_read_collision(s, &session), "")
	result := usecases.lod_build(session, {no_lods = true, collision = domain.collision_defaults(.Follow)})
	_, write_error := usecases.lod_write(s, session, result, {no_backup = true}, "")
	testing.expect_value(t, write_error, "")
	doc, _ := vmdl.read(read_text(path), {})
	if testing.expect_value(t, len(doc.physics.shapes), 1) {
		testing.expect_value(t, doc.physics.shapes[0].bone, "root")
		testing.expect_value(t, doc.physics.shapes[0].surface, "metal")
	}
	again, _ := usecases.collide_check(s, path, 0, "")
	testing.expectf(t, again.over == 0 && again.rows[0].measure.reach < 0.1, "written back it is %.1f in off, %.0f%% bare", again.rows[0].measure.reach, again.rows[0].measure.bare * 100)
}
