package tests

import "core:os"
import "core:testing"

import "../src/adapters"
import "../src/domain"
import "../src/usecases"

@(test)
a_path_is_inside_its_own_project_only :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	Case :: struct {
		path, folder: string,
		any_case:     bool,
		inside:       bool,
	}
	for c in ([]Case {
		{"/games/my_game/Assets/crate.fbx", "/games/my_game", false, true},
		{"/games/my_game/Assets/crate.fbx", "/games/my_game/", false, true},
		// A sibling whose name starts the same.
		{"/games/my_game2/Assets/crate.fbx", "/games/my_game", false, false},
		{"/games/my_game", "/games/my_game", false, false},
		{"/downloads/crate.fbx", "/games/my_game", false, false},
		{"/games/my_game/../other/crate.fbx", "/games/my_game", false, false},
		{"/games/other/../my_game/crate.fbx", "/games/my_game", false, true},
		{`C:\Games\My_Game\Assets\crate.fbx`, "c:/games/my_game", true, true},
		{`C:\Games\My_Game2\Assets\crate.fbx`, "c:/games/my_game", true, false},
		// Linux keeps the two apart.
		{"/games/My_Game/Assets/crate.fbx", "/games/my_game", false, false},
		{"/games/My_Game/Assets/crate.fbx", "/games/my_game", true, true},
		{"/games/my_game/crate.fbx", "", false, false},
		{"", "/games/my_game", false, false},
		{"crate.fbx", "/games/my_game", false, false},
	}) {
		testing.expectf(t, domain.path_inside(c.path, c.folder, c.any_case) == c.inside, "%s in %s (any case %v): not %v", c.path, c.folder, c.any_case, c.inside)
	}
}

@(test)
a_new_model_goes_into_the_project_or_stays_beside_its_file :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	Case :: struct {
		project, source, name, output: string,
		any_case:                      bool,
	}
	for c in ([]Case {
		{"/games/my_game", "/downloads/Crate.fbx", "crate_sway", "/games/my_game/Assets/models/crate_sway/crate_sway.vmdl", false},
		{"/games/my_game/", "/downloads/Crate.fbx", "crate", "/games/my_game/Assets/models/crate/crate.vmdl", false},
		{"/games/my_game", "/games/my_game/Assets/props/crate.fbx", "crate_lod", "/games/my_game/Assets/props/crate_lod.vmdl", false},
		{"/games/my_game", "/games/my_game2/Assets/props/crate.fbx", "crate", "/games/my_game/Assets/models/crate/crate.vmdl", false},
		// In the project's folder, where s&box loads nothing from.
		{"/games/my_game", "/games/my_game/old/crate.fbx", "crate", "/games/my_game/Assets/models/crate/crate.vmdl", false},
		{"/games/my_game", "/games/my_game/crate.fbx", "crate", "/games/my_game/Assets/models/crate/crate.vmdl", false},
		{"/games/my_game", "/games/my_game/.sbox/cloud/models/crate.fbx", "crate", "/games/my_game/Assets/models/crate/crate.vmdl", false},
		{"/games/my_game", "/games/my_game/old/Assets/crate.fbx", "crate", "/games/my_game/Assets/models/crate/crate.vmdl", false},
		{"/games/my_game", "/games/my_game/AssetsOld/crate.fbx", "crate", "/games/my_game/Assets/models/crate/crate.vmdl", false},
		{"/games/my_game", "/games/my_game/Libraries/props/crate.fbx", "crate", "/games/my_game/Assets/models/crate/crate.vmdl", false},
		{"/games/my_game", "/games/my_game/Assets/crate.fbx", "crate_lod", "/games/my_game/Assets/crate_lod.vmdl", false},
		{"/games/my_game", "/games/my_game/Libraries/props/Assets/crate.fbx", "crate_lod", "/games/my_game/Libraries/props/Assets/crate_lod.vmdl", false},
		{"", "/downloads/Crate.fbx", "crate_sway", "/downloads/crate_sway.vmdl", false},
		{`C:\Games\my_game`, `D:\Downloads\Crate.fbx`, "crate", `C:\Games\my_game/Assets/models/crate/crate.vmdl`, true},
		{`C:\Games\my_game`, `c:\games\My_Game\Assets\props\Crate.fbx`, "crate_face", `c:\games\My_Game\Assets\props/crate_face.vmdl`, true},
	}) {
		testing.expect_value(t, domain.project_output(c.project, c.source, c.name, ".vmdl", c.any_case), c.output)
	}
}

@(test)
a_new_model_is_never_put_on_a_file_that_is_there :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	s := adapters.os_services()
	root := temp_folder(t)
	defer os.remove_all(root)
	project := join(root, "my_game")
	inside, outside := join(project, "Assets", "props", "crate.fbx"), join(root, "crate.fbx")
	put_file(t, inside, "fbx")
	put_file(t, outside, "fbx")

	into := join(project, "Assets/models/crate/crate.vmdl")
	testing.expect_value(t, usecases.project_output_path(s, project, outside, "crate", ".vmdl"), into)
	put_file(t, into, "someone's")
	testing.expect_value(t, usecases.project_output_path(s, project, outside, "crate", ".vmdl"), join(project, "Assets/models/crate_2/crate_2.vmdl"))
	// Compiled only, and in the way all the same.
	put_file(t, join(project, "Assets/models/crate_2/crate_2.vmdl_c"), "compiled")
	testing.expect_value(t, usecases.project_output_path(s, project, outside, "crate", ".vmdl"), join(project, "Assets/models/crate_3/crate_3.vmdl"))
	// The tool's own is written again.
	own :: proc(s: usecases.Services, path, source: string) -> bool {
		data, _ := s.files.read_file(path, context.temp_allocator)
		return string(data) == "someone's"
	}
	testing.expect_value(t, usecases.project_output_path(s, project, outside, "crate", ".vmdl", own = own), into)

	put_file(t, join(project, "Assets/props/crate_lod.vmdl"), "someone's")
	testing.expect_value(t, usecases.project_output_path(s, project, inside, "crate_lod", ".vmdl"), join(project, "Assets/props/crate_lod_2.vmdl"))
	testing.expect_value(t, usecases.project_output_path(s, project, outside, "crate_lod", ".vmdl", beside = true), join(root, "crate_lod.vmdl"))

	// Without a project a tool says itself that the file is there.
	testing.expect_value(t, slashed(usecases.project_output_path(s, "", inside, "crate_lod", ".vmdl")), slashed(join(project, "Assets/props/crate_lod.vmdl")))
	testing.expect_value(t, usecases.project_free_name(s, join(project, "Assets/props"), "crate_lod", ".vmdl"), "crate_lod_2")
	testing.expect_value(t, usecases.project_free_name(s, join(project, "Assets/none"), "crate_lod", ".vmdl"), "crate_lod")
}

@(test)
a_file_behind_a_link_is_in_its_project :: proc(t: ^testing.T) {
	when ODIN_OS != .Windows {
		context.allocator = context.temp_allocator
		s := adapters.os_services()
		root := temp_folder(t)
		defer os.remove_all(root)
		project := join(root, "my_game")
		put_file(t, join(project, "Assets", "crate.fbx"), "fbx")
		testing.expect_value(t, os.symlink(project, join(root, "link")), nil)
		testing.expect(t, usecases.project_holds(s, project, join(root, "link", "Assets", "crate.fbx")))
		testing.expect(t, !usecases.project_holds(s, project, join(root, "crate.fbx")))
		linked := join(root, "link", "Assets", "crate.fbx")
		testing.expect_value(t, usecases.project_output_path(s, project, linked, "crate_lod", ".vmdl"), join(root, "link", "Assets", "crate_lod.vmdl"))
	}
}

@(test)
a_tool_starts_with_a_model_it_can_read :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	s := adapters.os_services()
	root := temp_folder(t)
	defer os.remove_all(root)
	project := join(root, "my_game")
	hero, crate, other := join(project, "Assets", "hero.vmdl"), join(project, "Assets", "crate.OBJ"), join(root, "my_game2", "Assets", "hero.vmdl")
	for path in ([]string{hero, crate, other}) {
		put_file(t, path, "model")
	}
	kept :: proc(path: string, static := false) -> string {
		return domain.project_model_text({path, static})
	}
	rigged, any := []string{".vmdl", ".fbx"}, []string{".vmdl", ".obj"}
	testing.expect_value(t, usecases.project_model_for(s, project, kept(hero), rigged, true), hero)
	testing.expect_value(t, usecases.project_model_for(s, project, kept(crate, static = true), any, false), crate)
	// Not of its kind, without bones, in another project, gone, none kept.
	testing.expect_value(t, usecases.project_model_for(s, project, kept(crate), rigged, false), "")
	testing.expect_value(t, usecases.project_model_for(s, project, kept(hero, static = true), rigged, true), "")
	testing.expect_value(t, usecases.project_model_for(s, project, kept(other), rigged, false), "")
	testing.expect_value(t, usecases.project_model_for(s, project, kept(join(project, "Assets", "gone.vmdl")), rigged, false), "")
	testing.expect_value(t, usecases.project_model_for(s, project, "", rigged, false), "")
	testing.expect_value(t, usecases.project_model_for(s, "", kept(hero), rigged, false), "")
}

@(test)
the_rigger_saves_into_the_open_project :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	s := adapters.os_services()
	root := temp_folder(t)
	defer os.remove_all(root)
	project := join(root, "my_game")
	put_file(t, join(project, "my_game.sbproj"), "{}")
	put_file(t, join(project, "Assets", "hero.obj"), "obj")
	character := domain.Rig_Character{name = "hero"}
	outside, inside := join(root, "hero.obj"), join(project, "Assets", "hero.obj")

	r := usecases.rig_export_request_for(s, &character, outside, project)
	testing.expect_value(t, r.directory, join(project, "Assets/models/hero"))
	testing.expect_value(t, r.file_name, "hero")
	put_file(t, join(project, "Assets/models/hero/hero.vmdl"), "someone's")
	testing.expect_value(t, usecases.rig_export_request_for(s, &character, outside, project).file_name, "hero_1")

	r = usecases.rig_export_request_for(s, &character, inside, project)
	testing.expect_value(t, r.directory, join(project, "Assets", domain.RIG_EXPORT_FOLDER))
	put_file(t, join(project, "old", "hero.obj"), "obj")
	r = usecases.rig_export_request_for(s, &character, join(project, "old", "hero.obj"), project)
	testing.expect_value(t, r.directory, join(project, "Assets/models/hero"))
	r = usecases.rig_export_request_for(s, &character, outside, "")
	testing.expect_value(t, r.directory, root)
	testing.expect_value(t, r.file_name, "hero_rigged")
}

// A dialog on Windows gives the same file with other slashes and letters.
@(test)
two_paths_can_name_one_file :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	Case :: struct {
		a, b:     string,
		any_case: bool,
		same:     bool,
	}
	for c in ([]Case {
		{"/games/my_game/crate.vmdl", "/games/my_game/crate.vmdl", false, true},
		{`C:\Games\Crate.vmdl`, "c:/games/crate.vmdl", true, true},
		{`C:\Games\crate.vmdl`, "C:/Games/crates.vmdl", true, false},
		{"/games/./my_game//crate.vmdl", "/games/my_game/crate.vmdl", false, true},
		// Linux keeps the two apart.
		{"/games/Crate.vmdl", "/games/crate.vmdl", false, false},
		// No path is no file, also not the same one.
		{"", "", true, false},
		{"", "/games/crate.vmdl", true, false},
	}) {
		testing.expectf(t, domain.same_path(c.a, c.b, c.any_case) == c.same, "%q and %q (any case %v): not %v", c.a, c.b, c.any_case, c.same)
	}
}

// s&box asks for a model's materials in lower case, and Linux keeps the two
// apart.
@(test)
an_output_folder_is_the_one_on_disk_or_a_new_one_in_lower_case :: proc(t: ^testing.T) {
	when ODIN_OS == .Linux {
		context.allocator = context.temp_allocator
		s := adapters.os_services()
		assets := temp_folder(t)
		defer os.remove_all(assets)
		put_file(t, join(assets, "models/Heroes/knight.vmdl"), "")
		for c in ([][2]string {
			{"models/heroes", "models/Heroes"},
			{"Models/Heroes", "models/Heroes"},
			{"models/Heroes/Knight", "models/Heroes/knight"},
			{"/Weapons/Scar/", "weapons/scar"},
			{"", ""},
		}) {
			testing.expect_value(t, usecases.asset_output_folder(s, assets, c[0]), c[1])
		}
	}
}
