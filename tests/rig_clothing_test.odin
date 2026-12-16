package tests

import "core:log"
import "core:mem/virtual"
import "core:testing"

import "../src/domain"

@(private = "file")
clothing_solve :: proc(c: ^domain.Rig_Character, input: domain.Rig_Weights, exact: bool) -> domain.Rig_Weights {
	previous := domain.rig_exact_enter(exact)
	defer domain.rig_exact_leave(previous)
	profile := domain.Rig_Profile{maximum_influences = 2}
	rig := domain.Rig_Generated{profile = &profile}
	h := domain.rig_surface_hugging_make(c, &rig)
	return domain.rig_surface_hugging_apply(&h, input, 3, profile.maximum_influences)
}

// Translate the joint 10 cm forward and the unrelated limb 10 cm back.
// The host's joint share rises linearly from zero at x=0 to one at x=100.
@(private = "file")
clothing_error :: proc(t: ^testing.T, vertices: [][3]f32, rows: [][]domain.Rig_Influence) -> f32 {
	translation := [3]f32{0, 10, -10}
	error: f32
	for row, v in rows {
		testing.expect(t, len(row) <= 2)
		total, motion := f32(0), f32(0)
		for w in row {
			testing.expect(t, domain.rig_finite_f(w.weight) && w.weight > 0 && w.weight <= 1)
			total += w.weight
			motion += w.weight * translation[w.bone]
		}
		testing.expect(t, abs(total - 1) < 1e-6)
		error += abs(motion - vertices[v].x * 0.1)
	}
	return error / f32(len(vertices))
}

@(test)
rig_clothing_follows_the_matching_side_of_a_gap :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	// The other limb is only 1 mm away, directly above each garment
	// vertex. The matching body face below has no nearby vertices.
	c := domain.Rig_Character{meshes = {
		{kind = .Body, vertices = {{0, 0, 0}, {100, 0, 0}, {0, 100, 0}, {20, 20, .85}, {60, 20, .85}, {20, 60, .85}}, triangles = {0, 1, 2, 3, 5, 4}},
		{kind = .Clothing, vertices = {{20, 20, .75}, {60, 20, .75}, {20, 60, .75}}, triangles = {0, 1, 2}},
	}}
	input := domain.Rig_Weights{
		{{{0, 1}}, {{1, 1}}, {{0, 1}}, {{2, 1}}, {{2, 1}}, {{2, 1}}},
		{{{0, 1}}, {{0, 1}}, {{0, 1}}},
	}
	before := clothing_error(t, c.meshes[1].vertices, clothing_solve(&c, input, true)[1])
	after := clothing_error(t, c.meshes[1].vertices, clothing_solve(&c, input, false)[1])
	log.infof("Clothing across a narrow gap: mean motion error %.6f -> %.6f cm", before, after)
	testing.expect(t, abs(before - 40.0 / 3.0) < 1e-5, "exact mode no longer copies the nearest vertex")
	testing.expect(t, after < 1e-5, "the garment followed the opposite limb or stepped between joint weights")
}

@(test)
rig_clothing_spans_sparse_body_parts_but_keeps_a_rigid_trim :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	// A finer panel crosses the body's diagonal seam. The trim only
	// touches at its first vertex and the loose flap hangs off the body.
	c := domain.Rig_Character{meshes = {
		{kind = .Clothing, vertices = {{10, 10, .5}, {90, 10, .5}, {90, 90, .5}, {10, 90, .5}, {50, 50, .5}}, triangles = {0, 1, 4, 1, 2, 4, 2, 3, 4, 3, 0, 4}},
		{kind = .Body, vertices = {{0, 0, 0}, {100, 0, 0}, {0, 100, 0}, {50, 0, 0}}, triangles = {0, 3, 2, 3, 1, 2}},
		{kind = .Body, vertices = {{100, 0, 0}, {100, 100, 0}, {0, 100, 0}}, triangles = {0, 1, 2}},
		{kind = .Accessory, vertices = {{0, 0, .2}, {0, 3, .2}, {1, 3, .2}}, triangles = {0, 2, 1}},
		{kind = .Clothing, vertices = {{20, 30, .2}, {50, 30, .2}, {20, 60, 10}}, triangles = {0, 1, 2}},
	}}
	input := domain.Rig_Weights{
		{{{2, 1}}, {{2, 1}}, {{2, 1}}, {{2, 1}}, {{2, 1}}},
		{{{0, 1}}, {{1, 1}}, {{0, 1}}, {{0, .5}, {1, .5}}},
		{{{1, 1}}, {{1, 1}}, {{0, 1}}},
		{{{2, 1}}, {{2, 1}}, {{2, 1}}},
		{{{2, 1}}, {{2, 1}}, {{2, 1}}},
	}
	out := clothing_solve(&c, input, false)
	testing.expect(t, clothing_error(t, c.meshes[0].vertices, out[0]) < 1e-5)
	for row in out[3] {
		testing.expect(t, len(row) == 1 && row[0].bone == 0 && row[0].weight == 1, "trim did not move rigidly with its attachment")
	}
	for row in out[4] {
		testing.expect(t, len(row) == 1 && row[0].bone == 2 && row[0].weight == 1, "a loose flap was treated as a fitted garment")
	}
}
