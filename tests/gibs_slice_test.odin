package tests

import "core:math"
import "core:testing"

import "../src/domain"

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
