package tests

import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

import "../src/adapters"
import "../src/domain"
import "../src/formats/vmdl"
import "../src/usecases"

// A closed mesh of unit cubes: rows of text, '#' where one is, X to the right
// and Z up, one deep.
@(private = "file")
blocks :: proc(rows: []string, allocator := context.temp_allocator) -> domain.Mesh {
	context.allocator = allocator
	positions := make([dynamic][3]f32)
	indices := make([dynamic]u32)
	filled :: proc(rows: []string, x, z: int) -> bool {
		row := len(rows) - 1 - z
		return row >= 0 && row < len(rows) && x >= 0 && x < len(rows[row]) && rows[row][x] == '#'
	}
	quad :: proc(positions: ^[dynamic][3]f32, indices: ^[dynamic]u32, a, b, c, d: [3]f32) {
		base := u32(len(positions))
		append(positions, a, b, c, d)
		append(indices, base, base + 1, base + 2, base, base + 2, base + 3)
	}
	for z in 0 ..< len(rows) {
		for x in 0 ..< len(rows[len(rows) - 1 - z]) {
			if !filled(rows, x, z) {
				continue
			}
			p := [3]f32{f32(x), 0, f32(z)}
			quad(&positions, &indices, p, p + {1, 0, 0}, p + {1, 0, 1}, p + {0, 0, 1})
			quad(&positions, &indices, p + {0, 1, 0}, p + {0, 1, 1}, p + {1, 1, 1}, p + {1, 1, 0})
			if !filled(rows, x - 1, z) {
				quad(&positions, &indices, p, p + {0, 0, 1}, p + {0, 1, 1}, p + {0, 1, 0})
			}
			if !filled(rows, x + 1, z) {
				quad(&positions, &indices, p + {1, 0, 0}, p + {1, 1, 0}, p + {1, 1, 1}, p + {1, 0, 1})
			}
			if !filled(rows, x, z - 1) {
				quad(&positions, &indices, p, p + {0, 1, 0}, p + {1, 1, 0}, p + {1, 0, 0})
			}
			if !filled(rows, x, z + 1) {
				quad(&positions, &indices, p + {0, 0, 1}, p + {1, 0, 1}, p + {1, 1, 1}, p + {0, 1, 1})
			}
		}
	}
	parts := make([]domain.Mesh_Part, 1)
	parts[0] = {first = 0, count = len(indices), material = 0}
	return {name = "blocks", positions = positions[:], indices = indices[:], parts = parts}
}

@(private = "file")
cut :: proc(rows: []string, slices: []domain.Fracture_Slice, choices: []domain.Fracture_Choice = nil, count := 0) -> domain.Fracture_Result {
	o := domain.FRACTURE_DEFAULTS
	o.style, o.slices, o.choices, o.count, o.rough = .Cuts, slices, choices, count, 0
	return domain.fracture_build({blocks(rows)}, {{name = "skin"}}, 1, o, context.temp_allocator)
}

@(private = "file")
volumes_add_up :: proc(t: ^testing.T, r: domain.Fracture_Result, loc := #caller_location) {
	total: f64
	for p in r.pieces {
		total += p.volume
		testing.expect(t, p.volume > 0, "a piece holds something", loc = loc)
	}
	testing.expectf(t, math.abs(total - r.volume) < 1e-3 * r.volume, "the pieces hold %v of %v", total, r.volume, loc = loc)
}

// Two arms standing on a body.
@(private = "file")
FORK := []string{"#...#", "#...#", "#...#", "#####", "#####"}

@(test)
a_slice_takes_off_only_what_it_reaches :: proc(t: ^testing.T) {
	r := cut(FORK, {{name = "arm", at = {0.5, 0.5, 3.5}, normal = {0, 0, 1}, along = {1, 0, 0}, reach = {1, 1}}})
	testing.expect_value(t, r.error, "")
	testing.expect_value(t, len(r.pieces), 2)
	testing.expect_value(t, len(r.sections), 2)
	testing.expect_value(t, r.sections[1].name, "arm")
	testing.expect(t, r.sliced[0].cut)
	volumes_add_up(t, r)
	small := r.pieces[1]
	testing.expectf(t, math.abs(small.volume - 1.5) < 1e-3, "the arm above the cut holds %v", small.volume)
	testing.expect(t, small.hi.x < 1.01, "the other arm stays on")

	// Without an end it takes both off, as one part.
	r = cut(FORK, {{at = {0.5, 0.5, 3.5}, normal = {0, 0, 1}}})
	testing.expect_value(t, len(r.sections), 2)
	volumes_add_up(t, r)
}

@(test)
a_slice_that_only_slits_cuts_nothing :: proc(t: ^testing.T) {
	// A ring: one side alone parts nothing.
	ring := []string{"####", "#..#", "#..#", "####"}
	one := domain.Fracture_Slice{at = {0.5, 0.5, 2}, normal = {0, 0, 1}, along = {1, 0, 0}, reach = {1, 1}}
	r := cut(ring, {one})
	testing.expect_value(t, len(r.pieces), 1)
	testing.expect(t, !r.sliced[0].cut)
	volumes_add_up(t, r)
	r = cut(ring, {{at = {2, 0.5, 2.1}, normal = {0, 0, 1}}})
	testing.expect_value(t, len(r.pieces), 2)
	testing.expect(t, r.sliced[0].cut)
	volumes_add_up(t, r)
}

@(test)
slices_follow_each_other_and_small_parts_stay_apart :: proc(t: ^testing.T) {
	arm := domain.Fracture_Slice{name = "arm", at = {0.5, 0.5, 2.5}, normal = {0, 0, 1}, along = {1, 0, 0}, reach = {1, 1}}
	tip := arm
	tip.name, tip.at = "tip", {0.5, 0.5, 4.95}
	r := cut(FORK, {arm, tip})
	// The tip is far below the smallest piece a style would leave.
	testing.expect_value(t, len(r.pieces), 3)
	volumes_add_up(t, r)
	names: [3]bool
	for s in r.sections {
		names[s.name == "arm" ? 0 : s.name == "tip" ? 1 : 2] = true
	}
	testing.expect_value(t, names, [3]bool{true, true, true})
}

@(test)
one_part_breaks_in_its_own_way :: proc(t: ^testing.T) {
	arm := domain.Fracture_Slice{name = "arm", at = {0.5, 0.5, 2.5}, normal = {0, 0, 1}, along = {1, 0, 0}, reach = {1, 1}}
	r := cut(FORK, {arm}, {{at = {0, 0.5, 4}, style = .Wood, count = 5}})
	body, splinters := 0, 0
	for p in r.pieces {
		if r.sections[p.section].name == "arm" {
			splinters += 1
			testing.expect_value(t, p.style, domain.Fracture_Style.Wood)
			testing.expect_value(t, p.choice, 0)
		} else {
			body += 1
			testing.expect_value(t, p.choice, -1)
		}
	}
	testing.expect_value(t, body, 1)
	testing.expectf(t, splinters >= 3, "the arm breaks into %d", splinters)
	volumes_add_up(t, r)
}

@(test)
a_limb_is_cut_clear_of_the_body :: proc(t: ^testing.T) {
	// The left arm's joint lies in the body.
	mesh := blocks(FORK)
	s, ok := domain.fracture_limb_slice(mesh.positions, mesh.indices, "arm", {0.5, 0.5, 1}, {0.5, 0.5, 5}, 0.71)
	testing.expect(t, ok)
	testing.expectf(t, s.at.z > 2 && s.at.z < 3, "cut at %v", s.at)
	r := cut(FORK, {s})
	testing.expect_value(t, len(r.pieces), 2)
	testing.expect(t, r.pieces[1].hi.x < 1.01)
	volumes_add_up(t, r)
}

// The meshes cut as a body: bones 0 the trunk and 1 the limb, one a mesh or
// one a point.
@(private = "file")
cut_body :: proc(meshes: []domain.Mesh, bones: [][]i32, slices: []domain.Fracture_Slice) -> domain.Fracture_Result {
	o := domain.FRACTURE_DEFAULTS
	o.style, o.slices, o.rough = .Cuts, slices, 0
	o.skin = {{"trunk", "limb"}, {-1, 0}, bones}
	return domain.fracture_build(meshes, {{name = "skin", double_sided = true}}, 1, o, context.temp_allocator)
}

@(private = "file")
moved :: proc(mesh: domain.Mesh, by: [3]f32, scale: f32 = 1) -> domain.Mesh {
	for &p in mesh.positions {
		p = p * scale + by
	}
	return mesh
}

@(private = "file")
on_bone :: proc(mesh: domain.Mesh, bone: i32) -> []i32 {
	out := make([]i32, len(mesh.positions), context.temp_allocator)
	slice.fill(out, bone)
	return out
}

@(test)
a_body_is_cut_as_a_solid_and_its_hair_comes_along :: proc(t: ^testing.T) {
	// A post whose foot is open, as skin under clothes is; its top is the limb.
	skin := blocks({"#", "#", "#", "#", "#", "#"})
	open := make([dynamic]u32, context.temp_allocator)
	for k := 0; k < len(skin.indices); k += 3 {
		foot := true
		for i in skin.indices[k:][:3] {
			foot &&= skin.positions[i].z == 0
		}
		if !foot {
			append(&open, ..skin.indices[k:][:3])
		}
	}
	skin.indices = open[:]
	skin.parts[0].count = len(open)
	weights := make([]i32, len(skin.positions), context.temp_allocator)
	for p, i in skin.positions {
		weights[i] = p.z > 4 ? 1 : 0
	}
	// Hair of the limb alone, wider than the cut and hanging below it.
	hair := moved(blocks({"#####", "#...#"}), {-1.99, 0.013, 3.017})
	r := cut_body({skin, hair}, {weights, on_bone(hair, 1)}, {{name = "head", bone = "limb", at = {0.5, 0.5, 4.1}, normal = {0, 0, 1}, along = {1, 0, 0}, reach = {1, 1}}})
	testing.expect_value(t, r.error, "")
	testing.expectf(t, math.abs(r.volume - 13) < 1e-2, "the post is filled: %v", r.volume)
	if !testing.expect_value(t, len(r.pieces), 2) {
		return
	}
	volumes_add_up(t, r)
	trunk, head := r.pieces[0], r.pieces[1]
	if r.sections[trunk.section].name == "head" {
		trunk, head = head, trunk
	}
	testing.expectf(t, math.abs(trunk.volume - 4.1) < 1e-2, "the trunk holds %v", trunk.volume)
	testing.expectf(t, math.abs(head.volume - 8.9) < 1e-2, "the head and its hair hold %v", head.volume)
}

@(test)
sliced_pieces_break_again :: proc(t: ^testing.T) {
	o := domain.FRACTURE_DEFAULTS
	o.style, o.rough, o.second_count, o.second_share = .Stone, 0, 4, 0.01
	o.slices = {{name = "arm", at = {0.5, 0.5, 2.5}, normal = {0, 0, 1}, along = {1, 0, 0}, reach = {1, 1}}}
	r := domain.fracture_build({blocks(FORK)}, {{name = "skin"}}, 1, o, context.temp_allocator)
	testing.expect_value(t, r.error, "")
	again := 0
	for p in r.pieces {
		again += len(p.pieces) > 0 ? 1 : 0
	}
	testing.expect(t, again > 0, "a large piece breaks again")
	volumes_add_up(t, r)
}

@(test)
cuts_and_choices_read_back :: proc(t: ^testing.T) {
	s := usecases.gibs_defaults()
	s.cut.slices = {{name = "arm_l", bone = "a;b|c", at = {1, 2, 3}, normal = {0, 0, 1}, along = {1, 0, 0}, reach = {4, 5}, on = [3]f32{7, 8, 9}}}
	s.cut.choices = {{at = {1, 2, 3}, style = .Wood, count = 4, inside = "C:\\art;v2\\100%|cut.png", surface = "flesh"}}
	back := usecases.gibs_defaults()
	for key in ([?]string{"slices", "choices"}) {
		testing.expect_value(t, usecases.gibs_set(&back, key, usecases.gibs_get(s, key), context.temp_allocator), "")
	}
	if testing.expect_value(t, len(back.cut.slices), 1) && testing.expect_value(t, len(back.cut.choices), 1) {
		testing.expect_value(t, back.cut.slices[0], s.cut.slices[0])
		testing.expect_value(t, back.cut.choices[0], s.cut.choices[0])
	}
}

@(test)
what_lies_before_a_cut_stays_on_the_body :: proc(t: ^testing.T) {
	// A leg of three shells on a trunk, as armoured animals have: the cut goes
	// through the second.
	trunk := blocks({"###", "###"})
	near := moved(blocks({"#"}), {1, 0, 2.05})
	middle := moved(blocks({"#", "#"}), {1, 0, 3.1})
	far := moved(blocks({"#", "#"}), {1, 0, 5.15})
	meshes := []domain.Mesh{trunk, near, middle, far}
	bones := [][]i32{on_bone(trunk, 0), on_bone(near, 1), on_bone(middle, 1), on_bone(far, 1)}
	r := cut_body(meshes, bones, {{name = "leg", bone = "limb", at = {1.5, 0.5, 4}, normal = {0, 0, 1}, along = {1, 0, 0}, reach = {1, 1}}})
	if !testing.expect_value(t, len(r.pieces), 2) {
		return
	}
	volumes_add_up(t, r)
	leg := r.pieces[r.sections[r.pieces[0].section].name == "leg" ? 0 : 1]
	testing.expectf(t, math.abs(leg.volume - 3.1) < 1e-2, "what falls off holds %v", leg.volume)
	testing.expect(t, leg.lo.z > 3.9, "nothing before the cut falls off with it")

	// Cut at its very root, nothing is left hanging in the air.
	r = cut_body(meshes, bones, {{name = "leg", bone = "limb", at = {1.5, 0.5, 3.3}, normal = {0, 0, 1}, along = {1, 0, 0}, reach = {1, 1}}})
	leg = r.pieces[r.sections[r.pieces[0].section].name == "leg" ? 0 : 1]
	testing.expectf(t, math.abs(leg.volume - 4) < 1e-2, "the leg holds %v", leg.volume)
}

@(test)
a_drawn_line_cuts_across_and_faces_out :: proc(t: ^testing.T) {
	// Seen from -Y, a line drawn over the left arm.
	view := [3]f32{0, -1, 0}
	middle := [3]f32{2.5, 0.5, 2.5}
	line, ok := domain.fracture_line_slice({-0.5, -9, 3}, {1.5, -9, 3.2}, view, middle, {0, 0, 0}, {5, 1, 5})
	testing.expect(t, ok)
	testing.expectf(t, line.normal.z > 0.9, "it takes the arm's end off: %v", line.normal)
	r := cut(FORK, {line})
	testing.expect_value(t, len(r.pieces), 2)
	testing.expect(t, r.pieces[1].hi.x < 1.01 && r.pieces[1].lo.z > 2.9)
	volumes_add_up(t, r)
	_, ok = domain.fracture_line_slice({1, 0, 1}, {1, 0, 1}, view, middle, {}, {5, 1, 5})
	testing.expect(t, !ok, "a click is no line")

	// Meant for one part it leaves what lies behind that alone, however far
	// it reaches.
	r = cut(FORK, {{name = "left", at = {0.5, 0.5, 2.5}, normal = {0, 0, 1}, along = {1, 0, 0}, reach = {1, 1}}, {name = "right", at = {4.5, 0.5, 2.5}, normal = {0, 0, 1}, along = {1, 0, 0}, reach = {1, 1}}, {at = {2.5, 0.5, 4}, normal = {0, 0, 1}, on = [3]f32{0, 0.5, 4.5}}})
	testing.expect_value(t, len(r.pieces), 4)
	volumes_add_up(t, r)
	for p in r.pieces {
		testing.expectf(t, r.sections[p.section].name != "right" || p.hi.z - p.lo.z > 2.4, "the other arm was cut as well: %v to %v", p.lo, p.hi)
	}
}

// A box of a mesh with every point on one joint, glTF's Y up and metres.
@(private = "file")
limb_box :: proc(positions: ^[dynamic][3]f32, indices: ^[dynamic]u16, joints: ^[dynamic][4]u8, lo, hi: [3]f32, joint: u8) {
	base := u16(len(positions))
	for k in 0 ..< 8 {
		append(positions, [3]f32{k & 1 == 0 ? lo.x : hi.x, k & 2 == 0 ? lo.y : hi.y, k & 4 == 0 ? lo.z : hi.z})
		append(joints, [4]u8{joint, 0, 0, 0})
	}
	for i in ([?]u16{0, 2, 1, 1, 2, 3, 4, 5, 6, 5, 7, 6, 0, 1, 4, 1, 5, 4, 2, 6, 3, 3, 6, 7, 0, 4, 2, 2, 4, 6, 1, 3, 5, 3, 7, 5}) {
		append(indices, base + i)
	}
}

@(test)
a_character_is_written_in_its_parts :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	folder := temp_folder(t)
	defer os.remove_all(folder)

	positions: [dynamic][3]f32
	indices: [dynamic]u16
	joints: [dynamic][4]u8
	limb_box(&positions, &indices, &joints, {-0.3, 0, -0.2}, {0.3, 1.8, 0.2}, 0)
	limb_box(&positions, &indices, &joints, {0.2, 1.2, -0.1}, {1.2, 1.4, 0.1}, 1)
	weights := make([][4]f32, len(positions))
	slice.fill(weights, [4]f32{1, 0, 0, 0})
	bytes: [dynamic]u8
	append(&bytes, ..slice.to_bytes(positions[:]))
	append(&bytes, ..slice.to_bytes(weights))
	append(&bytes, ..slice.to_bytes(joints[:]))
	append(&bytes, ..slice.to_bytes(indices[:]))
	n := len(positions)
	encoded, _ := base64.encode(bytes[:])
	gltf := fmt.aprintf(
		`{{"asset":{{"version":"2.0"}},"scene":0,"scenes":[{{"nodes":[0,2]}}],"nodes":[{{"name":"trunk","children":[1]}},{{"name":"arm","translation":[0.3,1.3,0]}},{{"name":"body","mesh":0,"skin":0}}],"skins":[{{"joints":[0,1]}}],"materials":[{{"name":"skin"}}],"meshes":[{{"primitives":[{{"attributes":{{"POSITION":0,"WEIGHTS_0":1,"JOINTS_0":2}},"indices":3,"material":0}}]}}],"buffers":[{{"byteLength":%d,"uri":"data:application/octet-stream;base64,%s"}}],"bufferViews":[{{"buffer":0,"byteOffset":0,"byteLength":%d}},{{"buffer":0,"byteOffset":%d,"byteLength":%d}},{{"buffer":0,"byteOffset":%d,"byteLength":%d}},{{"buffer":0,"byteOffset":%d,"byteLength":%d}}],"accessors":[{{"bufferView":0,"componentType":5126,"count":%d,"type":"VEC3","min":[-0.3,0,-0.2],"max":[1.2,1.8,0.2]}},{{"bufferView":1,"componentType":5126,"count":%d,"type":"VEC4"}},{{"bufferView":2,"componentType":5121,"count":%d,"type":"VEC4"}},{{"bufferView":3,"componentType":5123,"count":%d,"type":"SCALAR"}}]}}`,
		len(bytes), encoded, 12 * n, 12 * n, 16 * n, 28 * n, 4 * n, 32 * n, 2 * len(indices), n, n, n, len(indices),
	)
	source := join(folder, "source", "person.gltf")
	put_file(t, source, gltf)
	put_file(t, join(folder, "game.sbproj"), "{}")
	s := adapters.os_services()
	session, problem := usecases.gibs_open(s, source, "")
	if !testing.expect_value(t, problem, "") {
		return
	}
	// Across the arm, halfway along it.
	reach := session.hi - session.lo
	side := reach.y > reach.x ? 1 : 0
	at := (session.lo + session.hi) / 2
	normal: [3]f32
	far := abs(session.hi[side]) > abs(session.lo[side]) ? session.hi[side] : session.lo[side]
	at[side] = far * 0.6
	normal[side] = far > 0 ? 1 : -1
	settings := session.settings
	settings.cut.style, settings.made_for = .Cuts, .Character
	settings.cut.slices = {{name = "arm_l", bone = "arm", at = at, normal = normal}}
	result := usecases.gibs_build(session, settings)
	testing.expect_value(t, result.error, "")
	testing.expect(t, result.character)
	if !testing.expect_value(t, len(result.bodies), 2) {
		return
	}
	// Its pieces alone are models of their own, and the project gets no more.
	alone := join(folder, "Assets", "loose", "person.vmdl")
	pieces, pieces_error := usecases.gibs_write(s, session, settings, result, {to = alone, pieces_only = true}, "")
	testing.expect_value(t, pieces_error, "")
	testing.expect_value(t, len(pieces.pieces), 2)
	for piece in pieces.pieces {
		own, _ := vmdl.break_read(read_text(piece))
		testing.expectf(t, own.has_shapes && own.mass > 0, "%s has no body", piece)
	}
	testing.expect(t, !os.exists(join(folder, "Code")), "a component is written")
	testing.expect(t, !os.exists(alone) && !os.exists(join(folder, "Assets", "loose", "person.gibs")) && !os.exists(join(folder, "Assets", "loose", "person_gibs.prefab")))
	out := join(folder, "Assets", "models", "person.vmdl")
	_, problem = usecases.gibs_write(s, session, settings, result, {to = out}, "")
	if !testing.expect_value(t, problem, "") {
		return
	}

	parted := read_text(join(folder, "Assets", "models", "gibs", "person_gibs.vmdl"))
	Piece :: struct {
		Group: string,
	}
	Part :: struct {
		Name, Bone, ComesOff: string,
		Pieces:               []Piece,
	}
	set: struct {
		Parts: []Part,
	}
	testing.expect(t, json.unmarshal_string(read_text(join(folder, "Assets", "models", "person.gibs")), &set) == nil)
	if !testing.expect_value(t, len(set.Parts), 2) {
		return
	}
	for part in set.Parts {
		testing.expect_value(t, part.Bone, part.Name == "arm_l" ? "arm" : "trunk")
		testing.expect_value(t, part.ComesOff, part.Name == "arm_l" ? "Shot" : "Death")
		for piece in part.Pieces {
			testing.expectf(t, strings.count(parted, fmt.tprintf("name = %q", piece.Group)) == 1, "the model has no group %s of its own", piece.Group)
		}
	}
	// ModelDoc renames a node that shares its name with another, and the
	// component then hides nothing.
	names := make(map[string]int)
	for line in strings.split_lines(parted) {
		if text := strings.trim_space(line); strings.has_prefix(text, "name = ") {
			names[text] += 1
		}
	}
	for name, times in names {
		testing.expectf(t, times == 1, "%d nodes have %s", times, name)
	}
	testing.expect(t, !strings.contains(read_text(out), "BreakPiece"), "a character is not a prop as well")
	testing.expect(t, strings.contains(read_text(join(folder, "Code", "Toolgun", "ToolgunGibs.cs")), "class ToolgunGibs"))
	testing.expect(t, strings.contains(read_text(join(folder, "Assets", "models", "person_gibs.prefab")), "ToolgunGibs"))

	// As a prop it breaks by itself, and as a character again nothing of that
	// is left in it.
	settings.made_for = .Prop
	result = usecases.gibs_build(session, settings)
	_, problem = usecases.gibs_write(s, session, settings, result, {to = out, no_backup = true}, "")
	testing.expect_value(t, problem, "")
	testing.expect(t, strings.contains(read_text(out), "BreakPiece") && strings.contains(read_text(out), "prop_data"))
	settings.made_for = .Character
	result = usecases.gibs_build(session, settings)
	_, problem = usecases.gibs_write(s, session, settings, result, {to = out, no_backup = true}, "")
	testing.expect_value(t, problem, "")
	text := read_text(out)
	testing.expect(t, !strings.contains(text, "BreakPiece") && !strings.contains(text, "prop_data") && !strings.contains(text, "_gib_01"), "the prop's pieces are still listed")
	for file in ([?]string{"person_gibs.vmdl", "person_gibs.dmx"}) {
		testing.expect(t, read_text(join(folder, "Assets", "models", "gibs", file)) != "")
	}
}
