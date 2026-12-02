package tests

import "core:mem/virtual"
import "core:testing"

import "../src/domain"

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
