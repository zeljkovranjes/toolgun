package tests

import "base:runtime"
import "core:mem/virtual"
import "core:os"
import "core:testing"

import "../src/adapters"
import "../src/domain"
import "../src/usecases"

@(test)
a_report_names_what_is_out_of_date :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	version, ok := domain.parse_engine_version("26.11.24a\n45695632283\nbuild-pr\nDevulTj\n25/11/2026 20:31:31\n")
	testing.expect(t, ok)
	testing.expect_value(t, version.built, "2026-11-25 20:31 UTC")

	report := domain.Report {
		engine   = domain.Engine{path = "/sbox", source = .Steam, executable = "sbox"},
		version  = version,
		steam    = domain.Steam_App{build_id = "1", target_build_id = "2"},
		upstream = domain.Upstream{releases = {"26.12.01", "26.11.24"}, behind_by = 3},
	}
	problems := domain.report_problems(report)
	testing.expect_value(t, len(problems), 3)
	testing.expect_value(t, problems[0].message, "Steam has build 2 ready to install over 1")
	testing.expect_value(t, problems[1].message, "1 release(s) behind: 26.12.01 is out, 26.11.24a is installed")
	testing.expect_value(t, problems[2].message, "the checkout is 3 commit(s) behind Facepunch/sbox-public master")
}

@(test)
offline_doctor_follows_shared_worktree_refs :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux {
		return
	}
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	root := temp_folder(t)
	defer os.remove_all(root)
	checkout := join(root, "editor")
	common := join(root, "main", ".git")
	worktree := join(common, "worktrees", "editor")
	put_file(t, join(checkout, ".git"), "gitdir: ../main/.git/worktrees/editor\n")
	put_file(t, join(worktree, "commondir"), "../..\n")
	put_file(t, join(worktree, "HEAD"), "ref: refs/heads/editor\n")
	put_file(t, join(common, "packed-refs"), "abcd1234 refs/heads/editor\n")
	engine := domain.Engine{path = join(checkout, "game"), executable = "sbox"}
	s := adapters.os_services()
	s.system.read = proc(allocator: runtime.Allocator) -> domain.System {return {}}
	s.env.config_directory = proc(allocator: runtime.Allocator) -> string {return ""}
	s.env.get = proc(key: string, allocator: runtime.Allocator) -> (string, bool) {return "", false}
	s.http.get_all = proc(urls: []string, allocator: runtime.Allocator) -> []usecases.Http_Response {
		panic("offline doctor contacted upstream")
	}
	report := usecases.doctor(s, engine, nil, true)
	packed, has := report.checkout.?
	testing.expect(t, has)
	testing.expect_value(t, packed.branch, "editor")
	testing.expect_value(t, packed.commit, "abcd1234")
	put_file(t, join(common, "refs", "heads", "editor"), "ffff4321\n")
	report = usecases.doctor(s, engine, nil, true)
	loose, _ := report.checkout.?
	testing.expect_value(t, loose.commit, "ffff4321")
}
