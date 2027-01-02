package tests

import "core:fmt"
import "core:math"
import "core:mem/virtual"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:testing"

import "../src/adapters"
import "../src/domain"
import "../src/formats/model"
import "../src/usecases"

// Every file of a folder by its path, without the copies saves keep.
@(private = "file")
folder_texts :: proc(root: string) -> (texts: map[string]string) {
	walker := os.walker_create(root)
	defer os.walker_destroy(&walker)
	for info in os.walker_walk(&walker) {
		if info.type == .Regular && !strings.contains(slashed(info.fullpath), "/.toolgun/") && !strings.has_suffix(info.name, ".bak") {
			texts[strings.clone(info.fullpath)] = read_text(info.fullpath)
		}
	}
	return
}

@(private = "file")
same_texts :: proc(t: ^testing.T, want, got: map[string]string, loc := #caller_location) {
	for path, text in want {
		now, there := got[path]
		testing.expectf(t, there, "%s is gone", path, loc = loc)
		testing.expectf(t, !there || now == text, "%s is not what it was", path, loc = loc)
	}
	for path in got {
		testing.expectf(t, path in want, "%s stayed", path, loc = loc)
	}
}

// A bowl of triangles, open above.
@(private = "file")
bowl_obj :: proc() -> string {
	b := strings.builder_make()
	strings.write_string(&b, "mtllib bowl.mtl\nusemtl clay\n")
	RINGS, SIDES :: 14, 28
	for r in 0 ..= RINGS {
		polar := f32(r) / RINGS * math.PI * .8
		for side in 0 ..< SIDES {
			around := f32(side) / SIDES * math.TAU
			fmt.sbprintf(&b, "v %f %f %f\n", math.sin(polar) * math.cos(around) * 12, -math.cos(polar) * 12, math.sin(polar) * math.sin(around) * 12)
		}
	}
	for r in 0 ..< RINGS {
		for side in 0 ..< SIDES {
			a, c := r * SIDES + side + 1, r * SIDES + (side + 1) % SIDES + 1
			fmt.sbprintf(&b, "f %d %d %d\nf %d %d %d\n", a, a + SIDES, c, c, a + SIDES, c + SIDES)
		}
	}
	return strings.to_string(b)
}

// A second run of LOD writes its levels into the files of the first. All of it
// goes back, the meshes too, and the asset folders hold no more files than
// before.
@(test)
a_save_of_levels_goes_back_whole :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	root := temp_folder(t)
	defer os.remove_all(root)
	s := adapters.os_services()
	put_file(t, join(root, "game.sbproj"), "{}")
	source := join(root, "Assets", "sources", "bowl.obj")
	put_file(t, source, bowl_obj())
	put_file(t, join(root, "Assets", "sources", "bowl.mtl"), "newmtl clay\nKd 0.8 0.6 0.4\n")
	path := join(root, "Assets", "props", "bowl.vmdl")
	write :: proc(t: ^testing.T, s: usecases.Services, source, to: string, coarse: bool) -> (saved: usecases.Saved) {
		session, open_error := usecases.lod_open(s, source, "")
		testing.expect_value(t, open_error, "")
		options := usecases.Lod_Options{max_error = coarse ? usecases.LOD_MAX_ERROR * 4 : usecases.LOD_MAX_ERROR, collision = domain.COLLISION_DEFAULTS}
		_, error := usecases.lod_write(usecases.save_note(s, &saved), session, usecases.lod_build(session, options), {to = to}, "")
		usecases.save_noted(&saved)
		testing.expect_value(t, error, "")
		return
	}
	made := write(t, s, source, path, false)
	testing.expect(t, !usecases.saved_over(&made), "a new model has something to put back")
	first := folder_texts(root)
	again := write(t, s, path, "", true)
	second := folder_texts(root)
	meshes := 0
	for file, text in second {
		meshes += strings.has_suffix(file, ".dmx") && first[file] != text ? 1 : 0
	}
	testing.expect(t, meshes > 0, "no mesh was written over: the test tests nothing")
	testing.expect_value(t, len(second), len(first))
	entries, _ := filepath.glob(join(root, "Assets", "props", "bowl", "*.bak"), context.allocator)
	testing.expectf(t, len(entries) == 0, "copies pile up beside the meshes: %v", entries)
	testing.expect(t, usecases.saved_over(&again))
	if !testing.expect(t, usecases.save_put_back(s, &again), again.problem) {
		return
	}
	same_texts(t, first, folder_texts(root))

	// Changed by hand since, nothing is touched, and it is said.
	third := write(t, s, path, "", true)
	now := folder_texts(root)
	mesh := ""
	for f in third.files {
		if strings.has_suffix(f.path, ".dmx") {
			mesh = f.path
		}
	}
	put_file(t, mesh, "mine")
	now[mesh] = "mine"
	testing.expect(t, !usecases.save_put_back(s, &third), "a changed file was put back")
	testing.expect(t, strings.contains(third.problem, filepath.base(mesh)) && strings.contains(third.problem, "changed since"), third.problem)
	same_texts(t, now, folder_texts(root))
}

// Gibs writes over its pieces and takes some away.
@(test)
a_save_of_pieces_goes_back_whole :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	root := temp_folder(t)
	defer os.remove_all(root)
	s := adapters.os_services()
	put_file(t, join(root, "game.sbproj"), "{}")
	source := join(root, "Assets", "sources", "bowl.obj")
	put_file(t, source, bowl_obj())
	put_file(t, join(root, "Assets", "sources", "bowl.mtl"), "newmtl clay\nKd 0.8 0.6 0.4\n")
	path := join(root, "Assets", "props", "bowl.vmdl")
	write :: proc(t: ^testing.T, s: usecases.Services, source, to: string, count: int) -> (saved: usecases.Saved, written: usecases.Gibs_Written) {
		session, open_error := usecases.gibs_open(s, source, "")
		testing.expect_value(t, open_error, "")
		settings := session.settings
		settings.cut.count = count
		error: string
		written, error = usecases.gibs_write(usecases.save_note(s, &saved), session, settings, usecases.gibs_build(session, settings), {to = to}, "")
		usecases.save_noted(&saved)
		testing.expect_value(t, error, "")
		return
	}
	write(t, s, source, path, 9)
	// As s&box leaves it: what it compiled lies beside each piece.
	pieces, _ := filepath.glob(join(root, "Assets", "props", "gibs", "*.vmdl"), context.allocator)
	for piece in pieces {
		put_file(t, strings.concatenate({piece, "_c"}), "compiled")
	}
	first := folder_texts(root)
	saved, written := write(t, s, path, "", 4)
	testing.expect(t, len(written.removed) > 0, "no piece was taken away: the test tests nothing")
	// And compiled again since.
	for f in saved.files {
		if f.backup == "" && strings.has_suffix(f.path, ".vmdl") {
			put_file(t, strings.concatenate({f.path, "_c"}), "compiled")
		}
	}
	if !testing.expect(t, usecases.save_put_back(s, &saved), saved.problem) {
		return
	}
	same_texts(t, first, folder_texts(root))
}

// What was there is kept before the converter writes over it, and nothing but
// what was named.
@(test)
convert_keeps_what_it_replaces :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	root := temp_folder(t)
	defer os.remove_all(root)
	s := adapters.os_services()
	put_file(t, join(root, "walk.bvh"), "HIERARCHY\nROOT Hips\n{\n\tOFFSET 0 0 0\n\tCHANNELS 6 Xposition Yposition Zposition Zrotation Xrotation Yrotation\n\tEnd Site\n\t{\n\t\tOFFSET 0 10 0\n\t}\n}\nMOTION\nFrames: 2\nFrame Time: 0.033333\n0 90 0 0 0 0\n0 91 0 5 0 0\n")
	session, open_error := usecases.convert_open(s, join(root, "walk.bvh"))
	if !testing.expect_value(t, open_error, "") {
		return
	}
	to, other := join(root, "walk.gltf"), join(root, "other.fbx")
	buffer := join(root, "walk.bin")
	put_file(t, to, "my file")
	put_file(t, buffer, "my buffer")
	put_file(t, other, "my other")
	result, error := usecases.convert_write(s, &session, {to = to})
	testing.expect_value(t, len(result.existing), 2)
	testing.expect(t, strings.contains(error, "1 more"), error)
	_, error = usecases.convert_write(s, &session, {to = other, replace = result.existing})
	testing.expect(t, strings.has_suffix(error, " already exists."), error)
	testing.expect_value(t, read_text(other), "my other")
	result, error = usecases.convert_write(s, &session, {to = to, replace = result.existing})
	testing.expect_value(t, error, "")
	testing.expect(t, read_text(to) != "my file")
	for pair in ([2][2]string{{to, "my file"}, {buffer, "my buffer"}}) {
		file, was := pair[0], pair[1]
		copies, _ := filepath.glob(strings.concatenate({file, ".*.bak"}), context.allocator)
		if testing.expectf(t, len(copies) == 1, "%d copies of %s", len(copies), file) {
			testing.expect_value(t, read_text(copies[0]), was)
		}
	}
	// With --overwrite as well.
	_, error = usecases.convert_write(s, &session, {to = other, overwrite = true})
	testing.expect_value(t, error, "")
	copies, _ := filepath.glob(strings.concatenate({other, ".*.bak"}), context.allocator)
	testing.expect(t, len(copies) == 1 && read_text(copies[0]) == "my other", "the other file is lost")

	// A file for each clip: those that are there are asked about, and kept.
	session.clips = slice.clone([]model.Clip{session.clips[0], session.clips[0]})
	session.clips[0].name, session.clips[1].name = "walk", "run"
	each := join(root, "each.gltf")
	taken, side := join(root, "each_run.gltf"), join(root, "each_walk.bin")
	put_file(t, taken, "my run")
	put_file(t, side, "my walk")
	result, error = usecases.convert_write(s, &session, {to = each, split_clips = true})
	testing.expect(t, error != "" && len(result.existing) == 2, error)
	testing.expect(t, !os.exists(join(root, "each_walk.gltf")), "it began all the same")
	result, error = usecases.convert_write(s, &session, {to = each, split_clips = true, replace = result.existing})
	testing.expect_value(t, error, "")
	for pair in ([2][2]string{{taken, "my run"}, {side, "my walk"}}) {
		copies, _ = filepath.glob(strings.concatenate({pair[0], ".*.bak"}), context.allocator)
		testing.expectf(t, len(copies) == 1 && read_text(copies[0]) == pair[1] && read_text(pair[0]) != pair[1], "%s is not kept", pair[0])
	}
}
