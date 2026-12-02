package domain

import "core:fmt"

// The machine toolgun runs on.
System :: struct {
	os:         string,
	os_release: string,
	kernel:     string,
	arch:       string,
	cpu:        string,
	cores:      int,
	threads:    int,
	ram:        i64,
	gpus:       []string,
}

// A git checkout of sbox-public that an install was built from.
Checkout :: struct {
	path:   string,
	branch: string,
	commit: string,
}

// Everything toolgun doctor finds out.
Report :: struct {
	system:         System,
	engine:         Maybe(Engine),
	looked:         []Engine_Candidate,
	version:        Maybe(Engine_Version),
	steam:          Maybe(Steam_App),
	checkout:       Maybe(Checkout),
	// Unix seconds Sandbox.Engine.dll was last written: when the install's
	// engine code was built or updated.
	built:          i64,
	upstream:       Maybe(Upstream),
	// Why upstream was not read; empty when it was, or when it was not asked for.
	upstream_error: string,
}

// What in a report needs the user's attention.
report_problems :: proc(report: Report, allocator := context.allocator) -> []string {
	context.allocator = allocator
	problems: [dynamic]string

	for candidate in report.looked {
		if candidate.problem != "" {
			append(&problems, fmt.aprintf("%s %s %s", engine_source_name(candidate.source), candidate.path, candidate.problem))
		}
	}
	if _, found := report.engine.?; !found {
		append(&problems, "no s&box install found")
	}
	if app, ok := report.steam.?; ok && steam_update_pending(app) {
		append(&problems, fmt.aprintf("Steam has build %s ready to install over %s", app.target_build_id, app.build_id))
	}
	if report.upstream_error != "" {
		append(&problems, fmt.aprintf("upstream not checked: %s", report.upstream_error))
	}

	upstream, has_upstream := report.upstream.?
	if !has_upstream {
		return problems[:]
	}
	if version, ok := report.version.?; ok && len(upstream.releases) > 0 {
		release := release_of(version.version)
		if behind, known := releases_behind(upstream.releases, release); !known {
			append(&problems, fmt.aprintf("release %s is not one of %s's", release, UPSTREAM_REPOSITORY))
		} else if behind > 0 {
			append(&problems, fmt.aprintf("%d release(s) behind: %s is out, %s is installed", behind, upstream.releases[0], version.version))
		}
	}
	if behind, ok := upstream.behind_by.?; ok && behind > 0 {
		append(&problems, fmt.aprintf("the checkout is %d commit(s) behind %s %s", behind, UPSTREAM_REPOSITORY, UPSTREAM_BRANCH))
	}
	return problems[:]
}
