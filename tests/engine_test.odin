package tests

import "base:runtime"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:testing"

import "../src/adapters"
import "../src/domain"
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

@(private = "file")
variable_install: string

// With no saved choice, FACEPUNCH_ENGINE names the install every command
// uses (retarget's too), without a search of the disk.
@(test)
facepunch_engine_names_the_install_without_a_saved_choice :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	root := temp_folder(t)
	defer os.remove_all(root)
	variable_install = join(root, "sbox-public", "game")
	put_file(t, join(variable_install, "sbox"), "")
	put_file(t, join(variable_install, "bin", "managed", "Sandbox.Engine.dll"), "")

	s := adapters.os_services()
	s.env.get = proc(key: string, allocator: runtime.Allocator) -> (string, bool) {
		if key == domain.ENGINE_VARIABLE {
			return variable_install, true
		}
		return "", false
	}
	s.env.get_saved = proc(key: string, allocator: runtime.Allocator) -> (string, bool) {return "", false}
	s.env.config_directory = proc(allocator: runtime.Allocator) -> string {return ""}
	s.env.steam_roots = proc(allocator: runtime.Allocator) -> []string {return nil}
	s.env.search_roots = proc(allocator: runtime.Allocator) -> []string {return nil}
	s.processes.executables = proc(allocator: runtime.Allocator) -> []string {return nil}

	testing.expect_value(t, usecases.saved_engine(s), "")
	lookup := usecases.find_engines(s, "")
	testing.expect(t, !lookup.searched, "the disk was searched")
	if !testing.expect_value(t, len(lookup.installs), 1) {
		return
	}
	testing.expect_value(t, lookup.installs[0].source, domain.Engine_Source.Environment)
	testing.expect_value(t, lookup.installs[0].path, variable_install)
}

@(private = "file")
@(thread_local)
selection_config: string

@(test)
explicit_engine_never_falls_back_to_or_overwrites_a_saved_install :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	root := temp_folder(t)
	defer os.remove_all(root)
	selection_config = join(root, "cfg")
	defer selection_config = ""
	s := adapters.os_services()
	s.env.config_directory = proc(allocator: runtime.Allocator) -> string {return selection_config}
	first, other := join(root, "first"), join(root, "other")
	for path in ([]string{first, other}) {
		put_file(t, join(path, "sbox"), "")
		put_file(t, join(path, "bin", "managed", "Sandbox.Engine.dll"), "")
	}
	selected, problem, ok := usecases.use_engine(s, first)
	testing.expect(t, ok, problem)
	testing.expect_value(t, selected.path, first)
	_, _, ok = usecases.use_engine(s, root)
	testing.expect(t, !ok)
	bad := usecases.find_engines(s, root)
	testing.expect(t, !bad.searched && len(bad.installs) == 0)
	testing.expect_value(t, len(bad.looked), 1)
	explicit := usecases.find_engines(s, other)
	if testing.expect_value(t, len(explicit.installs), 1) {
		testing.expect_value(t, explicit.installs[0].path, other)
		testing.expect_value(t, explicit.installs[0].source, domain.Engine_Source.Flag)
	}
	saved := usecases.find_engines(s, "")
	if testing.expect_value(t, len(saved.installs), 1) {
		testing.expect_value(t, saved.installs[0].path, first)
		testing.expect_value(t, saved.installs[0].source, domain.Engine_Source.Saved)
	}
}

@(test)
project_creation_validates_and_rolls_back_before_retry :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	root := temp_folder(t)
	defer os.remove_all(root)
	s := adapters.os_services()
	s.env.config_directory = proc(allocator: runtime.Allocator) -> string {return ""}
	engine := join(root, "engine")
	template := join(engine, "templates", "game.basic")
	put_file(t, join(template, "$ident.sbproj"), `{"Type":"game","Schema":1,"Metadata":{"ProjectTemplate":{}}}`)
	put_file(t, join(template, "$ident", "title.json"), `{"title":"$title"}`)
	dest := join(root, "projects")
	_, _, _, created := usecases.create_project(s, engine, "A!!", "", dest)
	testing.expect(t, !created && !os.exists(join(dest, "a")))
	testing.expect(t, domain.title_problem("AB\U0001D11E") == "")
	testing.expect(t, domain.title_problem("123456789012345678901234567890123456789012345678901234567890123\U0001D11E") != "")

	failing := s
	failing.files.write_file = proc(path: string, data: []byte) -> bool {return false}
	title := `My "Game"`
	_, _, _, created = usecases.create_project(failing, engine, title, "", dest)
	testing.expect(t, !created && !os.exists(join(dest, "my__game")))
	when ODIN_OS != .Windows {
		testing.expect_value(t, os.symlink(template, join(template, "cycle")), nil)
	}
	sbproj, _, problem, ok := usecases.create_project(s, engine, title, "GAME.BASIC", dest)
	if !testing.expect(t, ok, problem) {
		return
	}
	game := join(dest, "my__game")
	testing.expect_value(t, read_text(join(game, "my__game", "title.json")), `{"title":"My \"Game\""}`)
	testing.expect(t, !os.exists(join(game, "cycle")))
	listed := usecases.list_projects(s, dest)
	if testing.expect_value(t, len(listed), 1) {
		testing.expect_value(t, listed[0].path, sbproj)
		testing.expect_value(t, listed[0].error, "")
		testing.expect_value(t, len(usecases.check_project(s, listed[0].project)), 0)
	}
	found, _, _ := usecases.find_project(s, join(game, "my__game"))
	testing.expect_value(t, found, sbproj)
}
