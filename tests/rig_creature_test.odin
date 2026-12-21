package tests

import "core:math"
import "core:mem/virtual"
import "core:strings"
import "core:testing"

import "../src/domain"
import "../src/presenters"

// Separate shells, no armature, skin, object-name hints or coincident seams
// between the legs and trunk. A far-side hoof must not follow a bent knee.
@(private = "file")
hoofed_character :: proc() -> ^domain.Rig_Character {
	verts := make([dynamic][3]f32)
	indices := make([dynamic]i32)
	body := [][2][3]f32{
		{{0, 60, 0}, {20, 19, 52}}, {{0, 81, 39}, {13, 25, 12}}, {{0, 101, 53}, {14, 16, 24}},
		{{13, 27, 35}, {6, 28, 6}}, {{-13, 27, 35}, {6, 28, 6}},
		{{13, 27, -35}, {6, 28, 6}}, {{-13, 27, -35}, {6, 28, 6}},
	}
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
