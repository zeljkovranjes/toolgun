package tests

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:mem/virtual"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"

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
	first := session.clips[0]
	session.clips = slice.clone([]model.Clip{first, first})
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

	// Names that come to one file, and that are one on Windows and macOS: every
	// clip has its own, in every format.
	names := []string{"run left", "run_left", "Run:Left", "run_left_2", "jump"}
	session.clips = make([]model.Clip, len(names))
	for name, i in names {
		session.clips[i] = first
		session.clips[i].name = name
	}
	for extension in ([]string{".fbx", ".glb", ".gltf", ".bvh"}) {
		folder := join(root, strings.concatenate({"met", extension}))
		result, error = usecases.convert_write(s, &session, {to = join(folder, strings.concatenate({"each", extension})), split_clips = true})
		testing.expect_value(t, error, "")
		there := 0
		seen := make(map[string]bool)
		for path in folder_texts(folder) {
			there += strings.has_suffix(path, extension) ? 1 : 0
			seen[strings.to_lower(path)] = true
		}
		testing.expectf(t, there == len(names) && result.clips == there && len(result.files) == there, "%s: %d files, %d clips said", extension, there, result.clips)
		testing.expectf(t, len(seen) == len(folder_texts(folder)), "%s: two names only differ in case", extension)
	}
}

// The file another program has open, as far as the next test goes: what may be
// written differs from system to system.
@(private = "file")
locked_file: string

// The files of a computer where locked_file cannot be written.
@(private = "file")
services_with_a_lock :: proc() -> usecases.Services {
	s := adapters.os_services()
	s.files.write_file = proc(path: string, data: []byte) -> bool {
		return !domain.same_path(path, locked_file) && adapters.os_services().files.write_file(path, data)
	}
	s.files.copy_file = proc(from, to: string) -> bool {
		return !domain.same_path(to, locked_file) && adapters.os_services().files.copy_file(from, to)
	}
	return s
}

// One file that cannot be written: none is put back and nothing is lost, and it
// works once the file is free.
@(test)
a_save_goes_back_whole_or_not_at_all :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	root := temp_folder(t)
	defer os.remove_all(root)
	s := services_with_a_lock()
	put_file(t, join(root, "game.sbproj"), "{}")
	source := join(root, "Assets", "sources", "bowl.obj")
	put_file(t, source, bowl_obj())
	put_file(t, join(root, "Assets", "sources", "bowl.mtl"), "newmtl clay\nKd 0.8 0.6 0.4\n")
	path := join(root, "Assets", "props", "bowl.vmdl")
	write :: proc(t: ^testing.T, s: usecases.Services, source, to: string, loose: f32, levels: int) -> (saved: usecases.Saved, error: string) {
		session, open_error := usecases.lod_open(s, source, "")
		testing.expect_value(t, open_error, "")
		choices := usecases.LOD_DEFAULT_LEVELS
		options := usecases.Lod_Options{levels = choices[:levels], max_error = usecases.LOD_MAX_ERROR * loose, collision = domain.COLLISION_DEFAULTS}
		_, error = usecases.lod_write(usecases.save_note(s, &saved), session, usecases.lod_build(session, options), {to = to}, "")
		usecases.save_noted(&saved)
		return
	}
	_, error := write(t, s, source, path, 1, 1)
	testing.expect_value(t, error, "")
	first := folder_texts(root)
	saved: usecases.Saved
	saved, error = write(t, s, path, "", 4, 3)
	testing.expect_value(t, error, "")
	second := folder_texts(root)
	testing.expectf(t, len(second) > len(first), "no mesh was added: the test tests nothing")
	over := ""
	for f in saved.files {
		if f.backup != "" && strings.has_suffix(f.path, ".dmx") {
			over = f.path
		}
	}
	testing.expect(t, over != "", "no mesh was written over: the test tests nothing")
	for stuck in ([]string{path, over}) {
		locked_file = stuck
		testing.expect(t, !usecases.save_put_back(s, &saved), "it says it was put back")
		testing.expect(t, strings.contains(saved.problem, filepath.base(stuck)) && strings.contains(saved.problem, "Nothing was put back"), saved.problem)
		same_texts(t, second, folder_texts(root))
		locked_file = ""
	}
	// Somebody put one back by hand meanwhile.
	put_file(t, over, first[over])
	if testing.expect(t, usecases.save_put_back(s, &saved), saved.problem) {
		same_texts(t, first, folder_texts(root))
	}

	// A save that stops halfway has its way back as well.
	locked_file = path
	saved, error = write(t, s, path, "", 4, 3)
	locked_file = ""
	testing.expect(t, error != "" && usecases.saved_over(&saved), "it did not stop: the test tests nothing")
	testing.expect(t, usecases.save_put_back(s, &saved), saved.problem)
	same_texts(t, first, folder_texts(root))

	// Another model made of the added meshes keeps them.
	saved, error = write(t, s, path, "", 4, 3)
	testing.expect_value(t, error, "")
	copied := join(root, "Assets", "props", "bowl_copy.vmdl")
	put_file(t, copied, strings.to_upper(read_text(path)))
	second = folder_texts(root)
	testing.expect(t, usecases.save_put_back(s, &saved), saved.problem)
	now := folder_texts(root)
	testing.expect_value(t, now[path], first[path])
	for file in second {
		testing.expectf(t, file in now, "%s is gone, and the other model uses it", file)
	}
}

// Two Toolguns that save in one second: each has a folder for its copies.
@(test)
saves_at_once_keep_their_copies_apart :: proc(t: ^testing.T) {
	AT_ONCE :: 8
	Save :: struct {
		s:       usecases.Services,
		barrier: ^sync.Barrier,
		path:    string,
		folder:  string,
		ok:      bool,
	}
	context.allocator = context.temp_allocator
	root := temp_folder(t)
	defer os.remove_all(root)
	s := adapters.os_services()
	put_file(t, fmt.tprintf("%s/game.sbproj", root), "{}")
	paths: [AT_ONCE]string
	for &path, i in paths {
		path = fmt.tprintf("%s/Assets/%d/same.dmx", root, i)
	}
	for _ in 0 ..< 12 {
		barrier: sync.Barrier
		sync.barrier_init(&barrier, AT_ONCE)
		saves: [AT_ONCE]Save
		threads: [AT_ONCE]^thread.Thread
		for &save, i in saves {
			put_file(t, paths[i], "before")
			save = {s = s, barrier = &barrier, path = paths[i]}
			threads[i] = thread.create_and_start_with_poly_data(&save, proc(save: ^Save) {
				arena: virtual.Arena
				_ = virtual.arena_init_growing(&arena)
				defer virtual.arena_destroy(&arena)
				context.allocator = virtual.arena_allocator(&arena)
				context.temp_allocator = context.allocator
				saved: usecases.Saved
				s := usecases.save_note(save.s, &saved)
				sync.barrier_wait(save.barrier)
				save.ok = s.files.write_file(save.path, transmute([]byte)string("after"))
				usecases.save_noted(&saved)
				save.folder = strings.clone(saved.folder, runtime.heap_allocator())
			})
		}
		for th in threads {
			thread.join(th)
			thread.destroy(th)
		}
		for a, i in saves {
			testing.expect(t, a.ok && a.folder != "")
			for b in saves[:i] {
				testing.expectf(t, a.folder != b.folder, "two saves share %s", a.folder)
			}
		}
		for a in saves {
			delete(a.folder, runtime.heap_allocator())
		}
	}
}
