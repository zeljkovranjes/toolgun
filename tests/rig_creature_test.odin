package tests

import "core:math"
import "core:mem/virtual"
import "core:strings"
import "core:testing"

import "../src/domain"
import "../src/presenters"

// Separate shells, no armature, skin, object-name hints or coincident seams
// between the legs and trunk. A far-side hoof must not follow a bent knee.
@(private)
hoofed_character :: proc() -> ^domain.Rig_Character {
	return character_of({
		{{0, 60, 0}, {20, 19, 52}}, {{0, 81, 39}, {13, 25, 12}}, {{0, 101, 53}, {14, 16, 24}},
		{{13, 27, 35}, {6, 28, 6}}, {{-13, 27, 35}, {6, 28, 6}},
		{{13, 27, -35}, {6, 28, 6}}, {{-13, 27, -35}, {6, 28, 6}},
	})
}

// A mesh of ellipsoids: the middle and the half sizes of each.
@(private)
character_of :: proc(body: [][2][3]f32) -> ^domain.Rig_Character {
	verts := make([dynamic][3]f32)
	indices := make([dynamic]i32)
	for part in body {
		start := i32(len(verts))
		for y in 0 ..= 12 {
			r := f32(y)*math.PI/12
			for x in 0 ..< 16 {
				a := f32(x)*math.PI/8
				p := [3]f32{math.sin(r)*math.cos(a), -math.cos(r), math.sin(r)*math.sin(a)}
				append(&verts, part[0] + p*part[1])
				if y > 0 {
					v, u := start + i32(16*y+x), start + i32(16*y+(x+1)%16)
					if y != 1 {
						append(&indices, v-16, v, u-16)
					}
					if y != 12 {
						append(&indices, v, u, u-16)
					}
				}
			}
		}
	}
	c := new(domain.Rig_Character)
	c.meshes = make([]domain.Rig_Mesh_Part, 1)
	c.meshes[0] = {name = "mesh", vertices = verts[:], triangles = indices[:]}
	return c
}

// Six legs under a narrow body with a long neck and a tail: its high end is the
// front. Six legs out to the sides and a heavy abdomen: the heavy end is the rear.
@(test)
creature_with_six_legs_faces_its_head :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	grazer := [][2][3]f32{
		{{0, 86, 0}, {18, 17, 75}}, {{0, 118, 90}, {9, 38, 12}}, {{0, 150, 112}, {9, 9, 22}},
		{{0, 75, -115}, {7, 8, 60}},
		{{19, 40, 48}, {6, 41, 6}}, {{-19, 40, 48}, {6, 41, 6}}, {{19, 40, 0}, {6, 41, 6}}, {{-19, 40, 0}, {6, 41, 6}},
		{{19, 40, -48}, {6, 41, 6}}, {{-19, 40, -48}, {6, 41, 6}},
	}
	insect := [][2][3]f32{
		{{0, 26, 10}, {11, 10, 22}}, {{0, 24, 42}, {9, 8, 12}}, {{0, 34, -66}, {38, 27, 52}},
		{{44, 9, 12}, {38, 9, 2.5}}, {{-44, 9, 12}, {38, 9, 2.5}}, {{44, 9, -6}, {38, 9, 2.5}}, {{-44, 9, -6}, {38, 9, 2.5}},
		{{44, 9, -24}, {38, 9, 2.5}}, {{-44, 9, -24}, {38, 9, 2.5}},
	}
	for shape, which in ([2][][2][3]f32{grazer, insect}) {
		for back in ([2]bool{false, true}) {
			c := character_of(shape)
			if back {
				for &v in c.meshes[0].vertices {
					v.x, v.z = -v.x, -v.z
				}
			}
			front := c.meshes[0].vertices[13*16*(which == 0 ? 2 : 1)]
			domain.rig_creature_orient(c, .Auto, .Auto)
			now := c.meshes[0].vertices[13*16*(which == 0 ? 2 : 1)]
			testing.expectf(t, now.z > 0, "shape %d, turned %v: its head went from %v to %v", which, back, front, now)
			w := domain.rig_wizard_make(nil)
			if !testing.expect_value(t, domain.rig_creature_detect(w, c, .Insect), "") {
				continue
			}
			tail := domain.rig_anatomy_get(w.anatomy, which == 0 ? "tail_01" : "abdomen")
			testing.expectf(t, tail.z < -30, "shape %d: its rear is at %v", which, tail)
			if which != 0 {
				continue
			}
			// The joints go up its neck, and the head's is at the skull.
			low, high, head := domain.rig_anatomy_get(w.anatomy, "neck_01"), domain.rig_anatomy_get(w.anatomy, "neck_02"), domain.rig_anatomy_get(w.anatomy, "head")
			testing.expectf(t, low.y > 90 && high.y > low.y + 10 && head.y > high.y + 10 && head.y > 138 && head.z > 78 && head.z < 118, "neck %v %v, head %v", low, high, head)
		}
	}
}

// A tall bird with its weight in a tail of feathers: which end is its head is not
// plain from its shape, so it faces as its file has it.
@(test)
creature_faces_as_its_file_says_when_in_doubt :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	c := character_of({
		{{0, 120, 0}, {28, 30, 42}}, {{0, 165, 48}, {8, 42, 9}}, {{0, 208, 60}, {10, 10, 16}}, {{0, 204, 92}, {3, 4, 28}},
		{{0, 128, -72}, {26, 6, 48}}, {{32, 122, -6}, {5, 16, 26}}, {{-32, 122, -6}, {5, 16, 26}},
		{{14, 48, 2}, {5, 50, 5}}, {{-14, 48, 2}, {5, 50, 5}}, {{14, 3, 10}, {7, 4, 18}}, {{-14, 3, 10}, {7, 4, 18}},
	})
	domain.rig_creature_orient(c, .Bird, .Auto)
	testing.expectf(t, c.meshes[0].vertices[13*16*3].z > 0, "its beak is at %v", c.meshes[0].vertices[13*16*3])
}

// In flight a head is round and a tail is flat, whichever way the file has it.
@(test)
creature_in_flight_faces_its_round_end :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	for back in ([2]bool{false, true}) {
		c := character_of({
			{{0, 40, 0}, {12, 11, 30}}, {{0, 42, 42}, {8, 8, 16}}, {{0, 38, -46}, {22, 2, 24}},
			{{62, 44, 4}, {58, 3, 14}}, {{-62, 44, 4}, {58, 3, 14}}, {{7, 26, -18}, {2, 8, 3}}, {{-7, 26, -18}, {2, 8, 3}},
		})
		if back {
			for &v in c.meshes[0].vertices {
				v.x, v.z = -v.x, -v.z
			}
		}
		domain.rig_creature_orient(c, .Bird, .Auto)
		testing.expectf(t, c.meshes[0].vertices[13*16].z > 0, "turned %v: its head is at %v", back, c.meshes[0].vertices[13*16])
	}
}

@(test)
creature_detects_rotated_ungulate_and_keeps_opposite_hooves_independent :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	for rotation in 0 ..< 4 {
		c := hoofed_character()
		for &v in c.meshes[0].vertices {
			for _ in 0 ..< rotation {
				v.x, v.z = v.z, -v.x
			}
		}
		domain.rig_creature_orient(c, .Auto, .Auto)
		w := domain.rig_wizard_make(nil)
		if !testing.expect_value(t, domain.rig_creature_detect(w, c, .Auto), "") || !testing.expect_value(t, w.creature, domain.Creature_Kind.Quadruped) {
			continue
		}
		front := domain.rig_anatomy_get(w.anatomy, "front_paw_L")
		hind := domain.rig_anatomy_get(w.anatomy, "hind_paw_L")
		testing.expectf(t, front.z > 25 && hind.z < -25 && front.x > 6 && front.y < 15, "turn %d: front %v, rear %v", rotation, front, hind)
		testing.expect(t, domain.rig_anatomy_get(w.anatomy, "head").z > 30)
		if rotation != 0 || !testing.expect_value(t, domain.rig_wizard_continue(w), "") {
			continue
		}
		for v, i in c.meshes[0].vertices {
			if v.y > 6 {
				continue
			}
			share: f32
			for inf in w.rig.weights[0][i] {
				name := w.rig.bones[inf.bone].name
				if strings.has_prefix(name, "front_") && strings.has_suffix(name, "_L") {
					share += inf.weight
				}
			}
			if !testing.expectf(t, v.x > 0 && v.z > 0 ? share > .85 : share < .05, "front-left influence %g at %v", share, v) {
				break
			}
		}
	}
}

@(test)
creature_copy_command_preserves_edit_order :: proc(t: ^testing.T) {
	command := presenters.rig_command({
		path = "body.glb", creature = .Existing, template_path = "base.json",
		bone_edits = {{true, "fin"}, {false, "tail=fin"}, {false, "fin=tip"}},
		points = {{role = "tip", position = {1,2,3}, corrected = true}},
	})
	remaining := command
	for word in ([]string{"--profile", "existing", "--template", "base.json", "--remove-bone", "fin", "--add-bone", "tail=fin", "--add-bone", "fin=tip", "--point", "tip=1.00,2.00,3.00"}) {
		_, sep, after := strings.partition(remaining, word)
		if !testing.expectf(t, sep != "", "missing %s in %s", word, command) {
			return
		}
		remaining = after
	}
}
