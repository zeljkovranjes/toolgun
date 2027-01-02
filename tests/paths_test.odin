package tests

import "core:os"
import "core:path/filepath"
import "core:testing"

import "../src/adapters"
import "../src/formats/dmx"
import "../src/usecases"

// A file that is not there yet has the whole path it will have, through links
// and whatever folders are missing as well.
@(test)
paths_of_missing_files_are_whole :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	s := adapters.os_services()
	here := s.files.absolute_path(".", context.allocator)
	testing.expect(t, filepath.is_abs(here))
	for path in ([?]string{"no-such.vmdl", "./no-such.vmdl", "no-such-folder/../no-such.vmdl", "./././no-such.vmdl"}) {
		testing.expect_value(t, slashed(s.files.absolute_path(path, context.allocator)), slashed(join(here, "no-such.vmdl")))
	}
	testing.expect_value(t, slashed(s.files.absolute_path("../no-such/deep/er.vmdl", context.allocator)), slashed(join(filepath.dir(here), "no-such", "deep", "er.vmdl")))
	when ODIN_OS != .Windows {
		root := s.files.absolute_path(temp_folder(t), context.allocator)
		defer os.remove_all(root)
		testing.expect(t, os.make_directory_all(join(root, "real")) == nil)
		testing.expect_value(t, os.symlink(join(root, "real"), join(root, "link")), nil)
		testing.expect_value(t, s.files.absolute_path(join(root, "link", "new", "a.vmdl"), context.allocator), join(root, "real", "new", "a.vmdl"))
		testing.expect_value(t, s.files.absolute_path("/no-such/a", context.allocator), "/no-such/a")
	}
}

// A model named from the folder one is in finds its files as by its whole path.
@(test)
paths_of_a_model_may_be_relative :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	s := adapters.os_services()
	root := s.files.absolute_path(temp_folder(t), context.allocator)
	defer os.remove_all(root)
	skeleton, meshes := made_body(2)
	put_file(t, join(root, "Assets", "models", "thing.dmx"), string(dmx.write_model(skeleton, meshes, {"skin"}, "thing", .Text)))
	put_file(t, join(root, "Assets", "models", "thing.vmdl"), `<!-- kv3 encoding:text:version{e21c7f3c-8a33-41c5-9977-a76d3a32aa0d} format:modeldoc29:version{3cec427c-1b0e-4d48-a90a-0436f33a6041} -->
{ rootNode = { _class = "RootNode" children = [ { _class = "RenderMeshList" children = [ { _class = "RenderMeshFile" name = "body" filename = "models/thing.dmx" }, ] }, ] } }
`)
	here := s.files.absolute_path(".", context.allocator)
	relative, no_way := filepath.rel(here, join(root, "Assets", "models", "thing.vmdl"))
	if no_way != nil {
		return
	}
	source, error := usecases.retarget_open(s, relative, images = false)
	testing.expect_value(t, error, "")
	testing.expect_value(t, len(source.skeleton.bones), len(skeleton.bones))
	testing.expect_value(t, slashed(source.path), slashed(join(root, "Assets", "models", "thing.vmdl")))
}
