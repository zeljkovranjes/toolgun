package domain

import "core:fmt"
import "core:strings"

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
	// What toolgun can still take: free memory, or less under a container's
	// or scope's memory limit (0: unknown).
	ram_free:   i64,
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
	// The checks of the install's Fix plan that fail or cannot tell.
	setup:          []Setup_Step,
}

Problem_Kind :: enum {
	Passed_Over,
	No_Install,
	Steam_Update,
	Upstream_Unchecked,
	Unknown_Release,
	Releases_Behind,
	Checkout_Behind,
	// A check of the install's setup: toolgun doctor --fix puts it right.
	Setup,
}

// Something in a report that needs the user's attention, and what to do about it.
Problem :: struct {
	kind:     Problem_Kind,
	severity: Severity,
	message:  string,
	hint:     string,
	// The setup step a Setup problem is, and what it is about (Setup_Step.paths).
	step:     Setup_Step_Kind,
	paths:    []string,
}

// What in a report needs the user's attention.
report_problems :: proc(report: Report, allocator := context.allocator) -> []Problem {
	context.allocator = allocator
	problems: [dynamic]Problem
	add :: proc(problems: ^[dynamic]Problem, kind: Problem_Kind, severity: Severity, hint: string, format: string, args: ..any) {
		append(problems, Problem{kind = kind, severity = severity, message = fmt.aprintf(format, ..args), hint = hint})
	}

	for candidate in report.looked {
		if candidate.problem == "" {
			continue
		}
		hint := "Choose an install again: toolgun engine --choose"
		#partial switch candidate.source {
		case .Environment, .User_Environment:
			hint = "Set " + ENGINE_VARIABLE + " to the folder holding sbox or sbox.exe, or unset it"
		case .Flag:
			hint = "Name the folder holding sbox or sbox.exe"
		}
		add(&problems, .Passed_Over, .Warning, hint, "%s %s %s", engine_source_name(candidate.source), candidate.path, candidate.problem)
	}
	if _, found := report.engine.?; !found {
		add(&problems, .No_Install, .Error, "Let toolgun set it up: toolgun setup (--dry-run shows how). Or name its folder: toolgun engine --use DIR", "no s&box install found")
	}
	for step in report.setup {
		hint := step.action
		switch step.actor {
		case .Toolgun:
			hint = fmt.aprintf("toolgun doctor --fix: %s", step.action)
		case .User:
			// The ntfs3 fix's command is a script: --dry-run prints it to copy.
			if step.kind == .Slow_Mount && len(step.command) > 0 {
				hint = fmt.aprintf("%s; toolgun doctor --fix --dry-run prints the command", step.action)
			} else if len(step.command) > 0 {
				hint = fmt.aprintf("%s: %s", step.action, strings.join(step.command, " ", context.temp_allocator))
			}
		case .Nobody:
		}
		add(&problems, .Setup, step.check == .Fail ? .Error : .Warning, hint, "%s: %s", step.title, step.finding)
		problems[len(problems) - 1].step = step.kind
		problems[len(problems) - 1].paths = step.paths
	}
	if app, ok := report.steam.?; ok && steam_update_pending(app) {
		add(&problems, .Steam_Update, .Warning, "Let Steam update s&box: restart Steam, or start s&box once", "Steam has build %s ready to install over %s", app.target_build_id, app.build_id)
	}
	if report.upstream_error != "" {
		add(&problems, .Upstream_Unchecked, .Warning, "Check the network and try again; GitHub allows 60 requests an hour without a token", "upstream not checked: %s", report.upstream_error)
	}

	upstream, has_upstream := report.upstream.?
	if !has_upstream {
		return problems[:]
	}
	if version, ok := report.version.?; ok && len(upstream.releases) > 0 {
		release := release_of(version.version)
		if behind, known := releases_behind(upstream.releases, release); !known {
			add(&problems, .Unknown_Release, .Warning, "A staging or local build: compare it with the releases by hand", "release %s is not one of %s's", release, UPSTREAM_REPOSITORY)
		} else if behind > 0 {
			add(&problems, .Releases_Behind, .Warning, "Update s&box through Steam", "%d release(s) behind: %s is out, %s is installed", behind, upstream.releases[0], version.version)
		}
	}
	if behind, ok := upstream.behind_by.?; ok && behind > 0 {
		add(&problems, .Checkout_Behind, .Warning, "Pull " + UPSTREAM_REPOSITORY + " and build it again", "the checkout is %d commit(s) behind %s %s", behind, UPSTREAM_REPOSITORY, UPSTREAM_BRANCH)
	}
	return problems[:]
}

Update_State :: enum {
	// Upstream was not read, or there is nothing to compare with it.
	Unknown,
	Up_To_Date,
	// Releases behind for an installed release, commits for a checkout.
	Behind,
	// The installed version is not one of upstream's releases (staging, local).
	Not_Released,
}

// How an install compares with upstream: by release for an installed release,
// by commit for a source checkout. The same comparison as report_problems.
Update_Status :: struct {
	state:         Update_State,
	// The newest release, or master's commit for a checkout.
	latest:        string,
	behind:        int,
	// Whether behind counts commits rather than releases.
	commits:       bool,
	// Steam has a newer build to install.
	steam_pending: bool,
}

update_status :: proc(report: Report) -> (status: Update_Status) {
	if app, ok := report.steam.?; ok {
		status.steam_pending = steam_update_pending(app)
	}
	upstream, has_upstream := report.upstream.?
	if !has_upstream {
		return
	}
	if version, ok := report.version.?; ok && len(upstream.releases) > 0 {
		status.latest = upstream.releases[0]
		behind, known := releases_behind(upstream.releases, release_of(version.version))
		switch {
		case !known:
			status.state = .Not_Released
		case behind > 0:
			status.state, status.behind = .Behind, behind
		case:
			status.state = .Up_To_Date
		}
		return
	}
	if behind, ok := upstream.behind_by.?; ok {
		status.latest, status.commits, status.behind = upstream.master_commit, true, behind
		status.state = behind > 0 ? Update_State.Behind : Update_State.Up_To_Date
	}
	return
}
