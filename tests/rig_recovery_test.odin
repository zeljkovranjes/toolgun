package tests

import "core:mem/virtual"
import "core:slice"
import "core:strings"
import "core:testing"

import "../src/domain"
import "../src/formats/model"
import "../src/usecases"

@(private = "file")
recovery_character :: proc() -> ^domain.Rig_Character {
	c := long_eared_character()
	c.existing_skin = make([][]model.Source_Influence, len(c.meshes))
	// The skull, left forearm and left palm carry their own mapped bones.
	bones := [3]u16{5, 13, 14}
	for part, i in ([3]int{1, 6, 7}) {
		bone := bones[i]
		c.existing_skin[part] = make([]model.Source_Influence, len(c.meshes[part].vertices))
		for &row in c.existing_skin[part] {
			row.joints[0], row.weights[0] = bone, 1
		}
	}
	return c
}

@(test)
rig_one_bad_pivot_keeps_the_other_authored_landmarks :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	bones := [3]int{5, 13, 14}
	expected := [3][3]f32{{0, 122, 0}, {27, 106, 1}, {43, 105, 2}}
	for role, i in ([3]string{"Head", "LowerArm.L", "Hand.L"}) {
		c := recovery_character()
		defer usecases.rig_close_character(c)
		bone := bones[i]
		broken := c.existing_bones[bone].position
		if role == "Head" {
			broken.y = 86 // Inside the torso, below the neck.
		} else {
			broken.z += 40
		}
		c.existing_bones[bone].position = broken
		w := domain.rig_wizard_make(nil)
		if !testing.expect_value(t, usecases.rig_load_landmarks(source_services(), w, c), "") || !testing.expect(t, w.anatomy.source != nil, role) {
			continue
		}
		want := expected[i]
		testing.expect_value(t, domain.rig_anatomy_get(w.anatomy, role), want)
		testing.expect_value(t, domain.rig_anatomy_get(w.anatomy, "Neck"), c.existing_bones[4].position)
		testing.expect_value(t, domain.rig_anatomy_get(w.anatomy, "LowerLeg.R"), c.existing_bones[29].position)
		testing.expect_value(t, c.existing_bones[bone].position, broken)
		testing.expect(t, w.anatomy.source.head_share != nil)
		warning := w.anatomy.source.repair_warning
		testing.expect(t, strings.contains(warning, role) && slice.contains(w.anatomy.warnings[:], warning))
		if testing.expect_value(t, domain.rig_wizard_reset(w), "") {
			testing.expect_value(t, domain.rig_anatomy_get(w.anatomy, role), want)
			testing.expect(t, slice.contains(w.anatomy.warnings[:], warning))
		}
	}
}

@(test)
rig_pivot_repair_requires_one_fault_and_matching_skin :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	for problem in ([?]string{"headless", "cyclic", "mirrored", "sparse", "unweighted hand", "two faults", "exact"}) {
		c := recovery_character()
		defer usecases.rig_close_character(c)
		w := domain.rig_wizard_make(nil)
		c.existing_bones[5].position.y = 86
		switch problem {
		case "headless":
			c.existing_bones[5].name = "EarBase"
		case "cyclic":
			c.existing_bones[0].parent = 5
		case "mirrored":
			for &b in c.existing_bones {
				b.position.x = -b.position.x
			}
		case "sparse":
			for &row in c.existing_skin[1][1:] {
				row = {}
			}
		case "unweighted hand":
			c.existing_bones[5].position.y = 117
			c.existing_bones[14].position.z += 40
			c.existing_skin[7] = nil
		case "two faults":
			c.existing_bones[13].position.z += 40
		case "exact":
			w.exact = true
		}
		if testing.expect_value(t, usecases.rig_load_landmarks(source_services(), w, c), "") {
			testing.expect(t, w.anatomy.source == nil, problem)
			testing.expect_value(t, slice.contains(w.anatomy.warnings[:], domain.RIG_SOURCE_UNVERIFIED_WARNING), !w.exact)
		}
	}
}
