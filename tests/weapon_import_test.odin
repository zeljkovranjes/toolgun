package tests

import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:testing"

import "../src/adapters"
import "../src/domain/weapon"
import "../src/usecases"

@(private = "file")
SWB :: "/tmp/toolgun-fixtures/weapons/swb/"

// The library's Editor/Core on the same files (its parity run): the type,
// the length in inches and the clips it recognises.
@(private = "file")
Expected :: struct {
	file:   string,
	type:   weapon.Weapon_Type,
	length: f32,
	roles:  int,
}

// Each Simple Weapon Base weapon reads, analyses as the library does and
// bakes a model, an action graph (remington has no idle clip: it rests on
// its shoot clip's end) and a first-person viewmodel.
@(test)
the_swb_weapons_import_as_the_library_does :: proc(t: ^testing.T) {
	if !os.exists(SWB) {
		return
	}
	project := "/tmp/toolgun-weapon-test"
	_ = os.make_directory_all("/tmp/toolgun-weapon-test/Assets")
	defer os.remove_all(project)
	cases := []Expected{
		{"colt/models/colt.fbx", .Revolver, 13.1, 4},
		{"remington/models/remington.fbx", .Shotgun, 48.93, 6},
		{"scarh/models/scar.fbx", .Rifle, 29.26, 6},
	}
	s := adapters.os_services()
	for c in cases {
		arena: virtual.Arena
		_ = virtual.arena_init_growing(&arena)
		defer virtual.arena_destroy(&arena)
		allocator := virtual.arena_allocator(&arena)
		session, error := usecases.weapon_open(s, {path = fmt.tprint(SWB, c.file, sep = "")}, allocator)
		if !testing.expectf(t, error == "", "%s: %s", c.file, error) {
			continue
		}
		testing.expectf(t, session.setup.type == c.type, "%s: type %v, want %v", c.file, session.setup.type, c.type)
		length := weapon.analysis_length(session.analysis)
		testing.expectf(t, abs(length - c.length) < 0.05, "%s: %.2f in, want %.2f", c.file, length, c.length)
		testing.expectf(t, len(session.setup.weapon_animations) == c.roles, "%s: %d roles, want %d", c.file, len(session.setup.weapon_animations), c.roles)
		bake, bake_error := usecases.weapon_bake(s, session, {project = project, dry_run = true}, allocator)
		testing.expectf(t, bake_error == "", "%s: %s", c.file, bake_error)
		testing.expectf(t, bake.graph != "", "%s: no action graph", c.file)
		testing.expectf(t, bake.fp_model != "", "%s: no first-person viewmodel", c.file)
		free_all(context.temp_allocator)
	}
}
