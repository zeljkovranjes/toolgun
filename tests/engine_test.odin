package tests

import "base:runtime"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:testing"

import "../src/adapters"
import "../src/usecases"

@(private = "file")
search_root: string

@(test)
a_search_finds_every_install_when_nothing_else_does :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	search_root = temp_folder(t)
	defer os.remove_all(search_root)

	put_file(t, join(search_root, "projects", "sbox-public", "game", "sbox"), "")
	put_file(t, join(search_root, "projects", "sbox-public", "game", "bin", "managed", "Sandbox.Engine.dll"), "")
	put_file(t, join(search_root, "Games", "sbox", "sbox.exe"), "")
	put_file(t, join(search_root, "Games", "sbox", "bin", "win64", "engine2.dll"), "")
	put_file(t, join(search_root, "Games", "sbox", ".version"), "26.11.24a\n1\nmain\nme\n25/11/2026 20:31:31\n")
	put_file(t, join(search_root, "scripts", "sbox"), "") // a file named sbox, not an install

	s := adapters.os_services()
	s.env.get = proc(key: string, allocator: runtime.Allocator) -> (string, bool) {return "", false}
	s.env.get_saved = s.env.get
	s.env.config_directory = proc(allocator: runtime.Allocator) -> string {return ""}
	s.env.steam_roots = proc(allocator: runtime.Allocator) -> []string {return nil}
	s.env.search_roots = proc(allocator: runtime.Allocator) -> []string {return slice.clone([]string{search_root}, allocator)}
	s.processes.executables = proc(allocator: runtime.Allocator) -> []string {return nil}

	lookup := usecases.find_engines(s, "")
	testing.expect(t, lookup.searched)
	testing.expect_value(t, len(lookup.installs), 2)
	versions: [dynamic]string
	for install in lookup.installs {
		append(&versions, install.version)
	}
	slice.sort(versions[:])
	testing.expect_value(t, versions[0], "")
	testing.expect_value(t, versions[1], "26.11.24a")
}
