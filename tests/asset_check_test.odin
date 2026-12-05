package tests

import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"

import "../src/adapters"
import ac "../src/domain/assetcheck"
import "../src/usecases"

// A small game: a scene naming a moved material, one with the wrong case
// and a sound through its .vsnd; an unused material with its sidecar.
@(private = "file")
broken_project :: proc(t: ^testing.T) -> string {
	dir := temp_folder(t)
	put_file(t, join(dir, "game.sbproj"), `{"Title": "Broken", "Type": "game", "Org": "local", "Ident": "broken", "Metadata": {"StartupScene": "scenes/main.scene"}}`)
	put_file(t, join(dir, "Assets", "scenes", "main.scene"), `{
  "__guid": "a",
  "GameObjects": [
    {"__guid": "b", "Name": "wall.vmat", "Components": [
      {"__type": "Sandbox.ModelRenderer", "MaterialOverride": "materials/wall.vmat"},
      {"__type": "Sandbox.ModelRenderer", "MaterialOverride": "Materials/Floor.vmat"},
      {"__type": "Sandbox.SoundPointComponent", "SoundEvent": "sounds/hit.sound"}
    ]}
  ]
}`)
	vmat := "\"Layer0\"\n{\n\t\"shader\" \"shaders/complex.shader\"\n}\n"
	put_file(t, join(dir, "Assets", "materials", "walls", "wall.vmat"), vmat)
	put_file(t, join(dir, "Assets", "materials", "floor.vmat"), vmat)
	put_file(t, join(dir, "Assets", "materials", "old.vmat"), vmat)
	put_file(t, join(dir, "Assets", "materials", "old.vmat.meta"), "{}")
	put_file(t, join(dir, "Assets", "sounds", "hit.sound"), `{"Sounds": ["sounds/hit.vsnd"], "__version": 2}`)
	put_file(t, join(dir, "Assets", "sounds", "hit.wav"), "RIFF")
	put_file(t, join(dir, "Assets", "sounds", "hit.vsnd_c"), "compiled")
	return dir
}

@(private = "file")
find :: proc(report: ^usecases.Asset_Check_Report, kind: ac.Kind, file: string) -> int {
	for f, i in report.findings {
		if f.kind == kind && f.file == file {
			return i
		}
	}
	return -1
}

@(test)
asset_check_finds_and_fixes_and_undoes :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	dir := broken_project(t)
	defer os.remove_all(dir)
	s := adapters.os_services()
	scene := join(dir, "Assets", "scenes", "main.scene")
	before := read_text(scene)

	report, error := usecases.asset_check(s, {path = dir, no_cache = true})
	testing.expect_value(t, error, "")
	defer usecases.asset_check_free(&report)
	missing := find(&report, .Missing_Reference, "Assets/scenes/main.scene")
	wrong_case := find(&report, .Case_Mismatch, "Assets/scenes/main.scene")
	unused := find(&report, .Unused, "Assets/materials/old.vmat")
	testing.expect(t, missing >= 0, "the moved material is missing")
	testing.expect(t, wrong_case >= 0, "the wrong case is found")
	testing.expect(t, unused >= 0, "the unused material is found")
	// The GameObject named after a material is no reference; the sound's
	// .vsnd reaches the .wav it is made from.
	testing.expect_value(t, find(&report, .Unused, "Assets/sounds/hit.wav"), -1)
	testing.expect_value(t, find(&report, .Unused, "Assets/materials/walls/wall.vmat"), -1)
	if missing < 0 || wrong_case < 0 || unused < 0 {
		return
	}

	fixed, fix_error := usecases.asset_check_fix(s, &report, {findings = {missing, wrong_case, unused}})
	testing.expect_value(t, fix_error, "")
	// Nothing else goes wrong; with no install the edited scene is not compiled.
	for e in fixed.errors {
		testing.expect_value(t, e, "no s&box install: nothing to compile with")
	}
	after := read_text(scene)
	testing.expect(t, strings.contains(after, `"materials/walls/wall.vmat"`), "repointed to the file found")
	testing.expect(t, strings.contains(after, `"materials/floor.vmat"`), "repointed to the file's own case")
	testing.expect(t, !os.exists(join(dir, "Assets", "materials", "old.vmat")), "moved to the quarantine")
	testing.expect(t, !os.exists(join(dir, "Assets", "materials", "old.vmat.meta")), "its sidecar moved too")

	undone, undo_error := usecases.asset_check_undo(s, dir)
	testing.expect_value(t, undo_error, "")
	testing.expect_value(t, len(undone.errors), 0)
	testing.expect_value(t, read_text(scene), before)
	testing.expect_value(t, read_text(join(dir, "Assets", "materials", "old.vmat")), "\"Layer0\"\n{\n\t\"shader\" \"shaders/complex.shader\"\n}\n")
	testing.expect_value(t, read_text(join(dir, "Assets", "materials", "old.vmat.meta")), "{}")
}

