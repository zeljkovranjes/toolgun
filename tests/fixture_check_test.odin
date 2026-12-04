package tests

import "core:mem/virtual"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:testing"

import "../src/adapters"
import "../src/usecases"

// Files whose textures were never shipped with them: they fail the check.
// (armret/mp5_bind holds only the MP5's model, mesh and compiled model.)
@(private = "file")
MISSING_TEXTURES :: []string{"char_m_01.fbx", "char_m_02.fbx", "char_f_01.fbx", "picasso_citizen.fbx", "v_mp5.vmdl", "v_mp5.fbx"}

// Files with no skeleton to read: unrigged meshes (spider.fbx has meshes, a
// lamp and a camera and no animation), and the KV3 models whose meshes,
// graph and animations are not beside them.
@(private = "file")
NO_SKELETON :: []string{"spider.fbx", "trex_unrigged.glb", "soma-robot.glb", "giraffe.glb", "citizen.vmdl", "citizen_human_male.vmdl"}

@(private = "file")
CHECKED_EXTENSIONS :: []string{".fbx", ".glb", ".gltf", ".vrm", ".bvh", ".vmdl", ".mdl", ".dmx", ".pmx", ".pmd", ".vmd", ".vpd", ".dff", ".anm", ".an5", ".cba"}

// The rigger's fixtures (rigger/): meshes it rigs, so without skeletons on
// purpose, and candidates it is tried on, not files the retargeter reads.
// The Weapon Importer's (weapons/): weapons whose files name their textures by
// the author's absolute Windows paths, matched by name only on import.
@(private = "file")
UNCHECKED_FOLDERS :: []string{"rigger", "weapons"}

@(private = "file")
collect :: proc(folder: string, out: ^[dynamic]string) {
	w := os.walker_create(folder)
	defer os.walker_destroy(&w)
	for info in os.walker_walk(&w) {
		if info.type == .Directory && slice.contains(UNCHECKED_FOLDERS, info.name) {
			os.walker_skip_dir(&w)
			continue
		}
		extension := strings.to_lower(filepath.ext(info.name), context.temp_allocator)
		if info.type == .Regular && slice.contains(CHECKED_EXTENSIONS, extension) {
			append(out, strings.clone(info.fullpath))
		}
	}
}

// `toolgun retarget check` over every fixture: each file reads and every
// mesh part finds its textures and rests where it is bound, except the files
// whose textures were never shipped, and the files without a skeleton, which
// every report turns away.
@(test)
every_fixture_passes_the_retarget_check :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	folder := "/tmp/toolgun-fixtures"
	if !os.exists(folder) {
		return
	}
	paths: [dynamic]string
	collect(folder, &paths)
	s := adapters.os_services()
	for path in paths {
		file_arena: virtual.Arena
		_ = virtual.arena_init_growing(&file_arena)
		check, error := usecases.retarget_check(s, path, virtual.arena_allocator(&file_arena))
		unrigged := slice.contains(NO_SKELETON, filepath.base(path))
		switch {
		case error != "":
			testing.expectf(t, unrigged && strings.contains(error, "no skeleton"), "%s: %s", path, error)
		case unrigged:
			testing.expectf(t, false, "%s reads, though it has no skeleton", path)
		case !check.passed:
			testing.expectf(t, slice.contains(MISSING_TEXTURES, filepath.base(path)), "%s fails the check", path)
		}
		virtual.arena_destroy(&file_arena)
		free_all(context.temp_allocator)
	}
}
