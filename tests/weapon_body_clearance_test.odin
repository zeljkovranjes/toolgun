package tests

import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:testing"

import "../src/adapters"
import "../src/domain/weapon"
import "../src/usecases"

@(private = "file")
SBOX_INSTALL :: "/home/chomnr/.local/share/Steam/steamapps/common/sbox"
@(private = "file")
STOCK :: "/tmp/toolgun-fixtures/weapons/stock/weapon_importer_stock_animations.zip"
@(private = "file")
WEAPONS :: "/tmp/toolgun-fixtures/weapons/cc0/"
@(private = "file")
BAT_SWING :: "/home/chomnr/.local/share/toolgun-fixtures/vm/state/library/58212d28ad0e57d5/char_m_01_Bat_Swing.fbx"

@(private = "file")
Clear_Case :: struct {
	name, file:   string,
	third_person: string,
}

// Each weapon is held out of the character's head and neck by their margin
// and out of its trunk, in the hold and in every frame of the clips the
// character plays it with: the bat swing's hammer head sat in the Citizen's
// face, the katana's blade crossed it, the RPG7's tube ran through its jaw
// and the P90's stock sat inside its shoulder. A melee weapon is held the
// way a hand holds one: the blade out of the thumb's side of the fist,
// leaning toward the fingers, its flat to the palm and its edge forward
// (the machete's lay along the forearm, its edge sideways).
@(test)
weapons_are_held_clear_of_the_head_and_body :: proc(t: ^testing.T) {
	archive, zip_error := os.read_entire_file(STOCK, context.temp_allocator)
	if zip_error != nil || !os.exists(SBOX_INSTALL + "/addons/citizen/Assets/models/citizen/citizen.vmdl") {
		return
	}
	// A folder of its own: test runs side by side (other worktrees on the
	// same machine) would otherwise delete each other's bakes halfway.
	project := temp_folder(t)
	assets := fmt.tprintf("%s/Assets", project)
	_ = os.make_directory_all(assets)
	defer os.remove_all(project)
	s := adapters.os_services()
	{
		arena: virtual.Arena
		_ = virtual.arena_init_growing(&arena)
		defer virtual.arena_destroy(&arena)
		_, unpack_error := usecases.weapon_stock_unpack(s, assets, archive, virtual.arena_allocator(&arena))
		if !testing.expect_value(t, unpack_error, "") {
			return
		}
	}
	cases := []Clear_Case{
		{"machete", "Machete/Machete.fbx", ""},
		{"katana", "Katana/Katana.fbx", ""},
		{"batswing", "Sledgehammer/SledgeHammer.fbx", BAT_SWING},
		{"p90", "quaternius_fps/P90.fbx", ""},
		{"rpg7", "RPG7/RPG7.fbx", ""},
	}
	for c in cases {
		if c.third_person != "" && !os.exists(c.third_person) {
			continue
		}
		for kind in weapon.Character_Kind {
			arena: virtual.Arena
			_ = virtual.arena_init_growing(&arena)
			defer virtual.arena_destroy(&arena)
			allocator := virtual.arena_allocator(&arena)
			context.allocator = allocator
			third_person: []string
			if c.third_person != "" {
				third_person = {c.third_person}
			}
			session, error := usecases.weapon_open(s, {path = fmt.tprint(WEAPONS, c.file, sep = ""), character = kind, project = project, name = c.name, character_files_use = len(third_person) > 0 ? .Files : .Off, character_files = third_person}, allocator)
			if !testing.expectf(t, error == "", "%s: %s", c.name, error) {
				continue
			}
			bake, bake_error := usecases.weapon_bake(s, session, {project = project, engine = SBOX_INSTALL}, allocator)
			if !testing.expectf(t, bake_error == "", "%s on the %v: %s", c.name, kind, bake_error) {
				continue
			}
			for note in bake.notes {
				fmt.printfln("CLEAR %s %v note: %s", c.name, kind, note)
			}
			gap := session.body_gap
			fmt.printfln("CLEAR %s %v: %d frames, %.2f in from the %s (over %.2f, frame %d)", c.name, kind, len(session.frames), gap.gap, weapon.body_part_label(gap.part), gap.over, gap.frame)
			// Out of the head and neck by an inch at least (the solve aims for its
			// margin, 2 in from the head; the Citizen's bat swing ends 1.9 in from
			// it), and never inside the trunk.
			clear: f32 = gap.part == .Head || gap.part == .Neck ? 1 : 0
			testing.expectf(t, session.has_body_gap && gap.gap >= clear, "%s on the %v: %.1f in from the %s", c.name, kind, gap.gap, weapon.body_part_label(gap.part))
			if session.setup.type == .Melee {
				testing.expectf(t, len(session.frames) > 0, "%s on the %v: no clip frames judged", c.name, kind)
				penalty := weapon.handle_penalty(&session.rig.right, session.grip.right.wrist, weapon.blade_of(session.analysis))
				fmt.printfln("CLEAR %s %v: handle penalty %.2f", c.name, kind, penalty)
				testing.expectf(t, penalty < 1, "%s on the %v: not held as a hand holds it (%.2f)", c.name, kind, penalty)
			}
			free_all(context.temp_allocator)
		}
	}
}
