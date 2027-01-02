package tests

import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"

import "../src/adapters"
import "../src/jsondoc"
import "../src/presenters"
import "../src/usecases"

@(private = "file")
settings_of :: proc(t: ^testing.T, text: string) -> jsondoc.Object {
	value, error, ok := jsondoc.parse(text)
	testing.expectf(t, ok, "%s", error)
	return value.(jsondoc.Object)
}

// As the window does it at start: carried over, written and read again.
@(private = "file")
carried :: proc(t: ^testing.T, text: string) -> jsondoc.Object {
	settings := settings_of(t, text)
	testing.expect(t, presenters.tools_carry_over(&settings))
	settings = settings_of(t, jsondoc.to_string(settings))
	testing.expect(t, !presenters.tools_carry_over(&settings), "the old settings are read once")
	return settings
}

// Collapsed categories are remembered by themselves, whatever else is saved.
@(test)
collapsed_tool_categories_are_remembered :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	settings := make(jsondoc.Object)
	jsondoc.set(&settings, "theme", string("dark"))
	testing.expect_value(t, presenters.tools_collapsed(settings), bit_set[presenters.Tool_Category]{})
	presenters.tools_set_collapsed(&settings, .Model, true)
	presenters.tools_set_collapsed(&settings, .Import, true)
	presenters.tools_set_collapsed(&settings, .Model, false)
	settings = settings_of(t, jsondoc.to_string(settings))
	testing.expect_value(t, presenters.tools_collapsed(settings), bit_set[presenters.Tool_Category]{.Import})
	theme, _ := jsondoc.get(settings, "theme")
	testing.expect_value(t, theme.(string), "dark")
}

// A merged tool is off only when every tool it is made of was, and opens with
// the one that was left on.
@(test)
tools_turned_off_stay_off :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	settings := carried(t, `{"theme": "light", "tools": {"ragdoll": false, "sway": true, "hold_item": false, "send_movie": false, "unity_importer": false, "godot_importer": false, "retargeter": false, "gibs": false, "lod": true}}`)
	all: bit_set[presenters.Tool]
	for tool in presenters.Tool {
		all += {tool}
	}
	testing.expect_value(t, presenters.tools_enabled(settings), all - {.Movie_Maker, .Gibs})
	testing.expect_value(t, presenters.tool_part(settings, .Physics), presenters.Tool_Part.Sway)
	testing.expect_value(t, presenters.tool_part(settings, .Import), presenters.Tool_Part.Unreal_Importer)
	testing.expect_value(t, presenters.tool_part(settings, .Retargeter), presenters.Tool_Part.Arm_Retargeter)
	testing.expect_value(t, presenters.tool_part(settings, .Convert), presenters.Tool_Part.Converter)
	_, old := jsondoc.get(settings, "tools")
	testing.expect(t, !old)
	theme, _ := jsondoc.get(settings, "theme")
	testing.expect_value(t, theme.(string), "light")

	// What is chosen from then on is kept.
	presenters.tools_set_enabled(&settings, .Gibs, true)
	presenters.tool_set_part(&settings, .Ragdoll)
	settings = settings_of(t, jsondoc.to_string(settings))
	testing.expect_value(t, presenters.tools_enabled(settings), all - {.Movie_Maker})
	testing.expect_value(t, presenters.tool_part(settings, .Physics), presenters.Tool_Part.Ragdoll)
}

// "animation" was a category before as well, without Movie Maker in it: what
// was saved under it then is not taken for the one of today.
@(test)
tool_categories_collapsed_stay_collapsed :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	settings := carried(t, `{"tools_collapsed": {"animation": true, "models": true, "characters": true, "importers": true, "project": false}}`)
	testing.expect_value(t, presenters.tools_collapsed(settings), bit_set[presenters.Tool_Category]{.Character, .Model})
	settings = carried(t, `{"tools_collapsed": {"animation": true, "movie_maker": true, "models": true, "importers": true, "weapons": true}}`)
	testing.expect_value(t, presenters.tools_collapsed(settings), bit_set[presenters.Tool_Category]{.Animation, .Model, .Import})
	// An older version that ran since does not undo what was chosen in this one.
	settings = carried(t, `{"tools_collapsed": {"project": true}, "collapsed_categories": {"model": true}}`)
	testing.expect_value(t, presenters.tools_collapsed(settings), bit_set[presenters.Tool_Category]{.Model})
}

// Scripts, projects with Hold item in them and hooks of older versions name a
// window or a tool as it was before tools were merged.
@(test)
old_names_lead_to_their_part :: proc(t: ^testing.T) {
	for c in ([]struct {
		window, key: string,
		part:        presenters.Tool_Part,
		tool:        presenters.Tool,
	} {
		{"retarget", "retargeter", .Retargeter, .Retargeter},
		{"rigger", "rigger", .Rigger, .Rigger},
		{"arm", "arm_retargeter", .Arm_Retargeter, .Retargeter},
		{"weapon", "weapon_importer", .Weapon_Importer, .Weapon},
		{"hold", "hold_item", .Hold_Item, .Movie_Maker},
		{"send", "send_movie", .Send_Movie, .Movie_Maker},
		{"ragdoll", "ragdoll", .Ragdoll, .Physics},
		{"sway", "sway", .Sway, .Physics},
		{"lod", "lod", .Lod, .Lod},
		{"gibs", "gibs", .Gibs, .Gibs},
		{"convert", "converter", .Converter, .Convert},
		{"material", "material", .Material, .Convert},
		{"unity", "unity_importer", .Unity_Importer, .Import},
		{"unreal", "unreal_importer", .Unreal_Importer, .Import},
		{"godot", "godot_importer", .Godot_Importer, .Import},
		{"check", "asset_check", .Asset_Check, .Project_Check},
		{"shader", "shader_quality", .Shader_Quality, .Project_Check},
		{"face", "face_shapes", .Face_Shapes, .Face_Shapes},
		{"publish", "publish", .Publish, .Publish},
	}) {
		want := presenters.Tool_Link{c.tool, c.part}
		by_window, window_known := presenters.tool_window_link(c.window)
		testing.expectf(t, window_known && by_window == want, "--window %s: %v", c.window, by_window)
		by_key, key_known := presenters.tool_link(c.key)
		testing.expectf(t, key_known && by_key == want, "--tool %s: %v", c.key, by_key)
		testing.expect_value(t, presenters.tool_link_key(want), c.key)
	}
	// A merged tool's own key names none of its parts.
	for key in ([]string{"import", "convert", "physics", "movie_maker", "project_check"}) {
		link, known := presenters.tool_link(key)
		testing.expectf(t, known && link.part == nil, "--tool %s: %v", key, link)
		testing.expect_value(t, presenters.tool_link_key(link), key)
	}
	_, known := presenters.tool_window_link("main")
	testing.expect(t, !known)
}

@(test)
old_names_find_the_merged_tool :: proc(t: ^testing.T) {
	for c in ([]struct {
		query: string,
		tool:  presenters.Tool,
		part:  Maybe(presenters.Tool_Part),
	} {
		{"Arm Retargeter", .Retargeter, .Arm_Retargeter},
		{"ragdoll and hitboxes", .Physics, .Ragdoll},
		{"sway", .Physics, .Sway},
		{"file converter", .Convert, .Converter},
		{"material converter", .Convert, .Material},
		{" Unreal importer ", .Import, .Unreal_Importer},
		{"send to movie maker", .Movie_Maker, .Send_Movie},
		{"hold item", .Movie_Maker, .Hold_Item},
		{"asset check", .Project_Check, .Asset_Check},
		{"shader quality", .Project_Check, .Shader_Quality},
		{"weapon importer", .Weapon, .Weapon_Importer},
		{"physics", .Physics, nil},
	}) {
		found, part := presenters.tool_found(c.tool, c.query)
		testing.expectf(t, found && part == c.part, "%s: %v %v", c.query, found, part)
	}
	found, _ := presenters.tool_found(.Gibs, "sway")
	testing.expect(t, !found)
}

// What is dropped on Import goes to the importer of the engine that made it.
@(test)
the_engine_of_a_project_is_found :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	root := temp_folder(t)
	defer os.remove_all(root)
	s := adapters.os_services()
	for file in ([]string {
		"unity/Assets/Models/crate.fbx",
		"unity/ProjectSettings/ProjectVersion.txt",
		"unity_game/Game_Data/globalgamemanagers",
		"unity_game/Game_Data/Plugins/web/locales/en.pak",
		"unreal/Shooter.uproject",
		"unreal/Content/Maps/start.umap",
		"cooked/Engine/Binaries/readme.txt",
		"cooked/Shooter/Content/Paks/Shooter.pak",
		// An Assets folder is no sign of Unity in a Godot project.
		"godot/project.godot",
		"godot/Assets/tree.glb",
		"godot_game/game.pck",
		"package/props.unitypackage",
		"nothing/notes.txt",
	}) {
		put_file(t, strings.concatenate({root, "/", file}), "x")
	}
	for c in ([]struct {
		path:   string,
		engine: usecases.Import_Engine,
		known:  bool,
	} {
		{"unity", .Unity, true},
		{"unity/Assets/Models", .Unity, true},
		{"unity_game", .Unity, true},
		{"unity_game/Game_Data", .Unity, true},
		{"package/props.unitypackage", .Unity, true},
		{"unreal", .Unreal, true},
		{"unreal/Content", .Unreal, true},
		{"unreal/Shooter.uproject", .Unreal, true},
		{"cooked", .Unreal, true},
		{"cooked/Shooter/Content/Paks/Shooter.pak", .Unreal, true},
		{"godot", .Godot, true},
		{"godot/project.godot", .Godot, true},
		{"godot/Assets", .Godot, true},
		{"godot_game", .Godot, true},
		{"godot_game/game.pck", .Godot, true},
		{"nothing", {}, false},
		{"nothing/notes.txt", {}, false},
	}) {
		path, _ := filepath.join({root, c.path}, context.temp_allocator)
		engine, known := usecases.import_engine(s, path)
		testing.expectf(t, known == c.known && (!known || engine == c.engine), "%s: %v %v", c.path, engine, known)
	}
}

// What is dropped on Convert: a texture among the files makes it a material.
@(test)
models_and_materials_are_told_apart :: proc(t: ^testing.T) {
	s := adapters.os_services()
	for path in ([]string{"walk.fbx", "dance.vmd", "fox.GLB", "run.bvh"}) {
		testing.expectf(t, !usecases.convert_is_material(s, {path}), "%s is a model or an animation", path)
	}
	for path in ([]string{"brick_albedo.PNG", "brick.mat", "scene.mtl"}) {
		testing.expectf(t, usecases.convert_is_material(s, {path}), "%s is for a material", path)
	}
	testing.expect(t, usecases.convert_is_material(s, {"crate.fbx", "crate_normal.tga"}))
}
