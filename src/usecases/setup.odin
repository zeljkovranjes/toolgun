package usecases

import "core:fmt"
import "core:mem/virtual"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:time"

import "../domain"
import "../keyvalues"

// What a setup is for: the route, the launch options it writes, where a
// checkout goes, and the install a Fix is for.
Setup_Options :: struct {
	route:  domain.Setup_Route,
	// toolgun's run in Steam's launch options (the hook), else env -u.
	hook:   bool,
	// Where sbox-public is cloned; ~/sbox-public when empty.
	folder: string,
	engine: Maybe(domain.Engine),
}

Setup_Outcome :: enum {
	Pending,
	Running,
	Done,
	// The check could not tell; the setup went on.
	Warning,
	Failed,
}

// A setup's progress, shared with the thread that shows it: the step running
// and how each step ended, with the update's state and permille for the step
// running (a download, a build). Cancel through base.
Setup_Progress :: struct {
	using update: Update_Progress,
	step:         int,
	outcomes:     [len(domain.Setup_Step_Kind)]Setup_Outcome,
}

setup_outcome :: proc(p: ^Setup_Progress, index: int) -> Setup_Outcome {
	return sync.atomic_load(&p.outcomes[index])
}

setup_step_running :: proc(p: ^Setup_Progress) -> int {
	return sync.atomic_load(&p.step)
}

@(private = "file")
set_outcome :: proc(p: ^Setup_Progress, index: int, outcome: Setup_Outcome) {
	sync.atomic_store(&p.outcomes[index], outcome)
}

// The plan for a route on this machine, with what each step's check finds
// now. A Fix without an install is the Steam route, whose steps follow the
// build Steam installed, if it has.
setup_plan :: proc(s: Services, options: Setup_Options, allocator := context.allocator) -> domain.Setup_Plan {
	context.allocator = allocator
	route := options.route
	if _, has := options.engine.?; route == .Fix && !has {
		route = .Steam
	}
	installed := options.engine
	if route == .Steam && ODIN_OS == .Linux {
		installed = steam_engine(s)
	}
	list := domain.setup_kinds(route, ODIN_OS, installed)
	kinds: domain.Setup_Kinds
	for kind in list {
		kinds += {kind}
	}
	// The steps keep the facts' text: they live as long as the plan.
	facts := setup_facts(s, kinds, options)
	return domain.setup_plan(facts, route, list, options.hook && hook_built(s))
}

// The steps of the Fix plan for an install whose checks fail or cannot tell:
// what Doctor lists as problems.
setup_problems :: proc(s: Services, engine: domain.Engine, allocator := context.allocator) -> []domain.Setup_Step {
	plan := setup_plan(s, {route = .Fix, engine = engine, hook = true}, allocator)
	failing := make([dynamic]domain.Setup_Step, 0, len(plan.steps), allocator)
	for step in plan.steps {
		if step.check == .Fail || step.check == .Unknown {
			append(&failing, step)
		}
	}
	return failing[:]
}

// Carries a plan out step by step: each step's check runs again first, a step
// that passes is left alone, one toolgun can do is done and checked again,
// and the setup stops at the first that fails or that the user has to do
// (anything that needs root), saying why. Steam's files change only while it
// is closed; a Steam closed for that is started again at the end.
setup_run :: proc(s: Services, plan: domain.Setup_Plan, options: Setup_Options, log: Line_Handler, progress: ^Setup_Progress) -> (ok: bool, error: string) {
	set_state(progress, .Starting)
	hook := options.hook && hook_built(s)
	if ODIN_OS == .Linux && options.hook && !hook {
		say(log, "toolgun's hook is not built beside it, so Steam's launch options get env -u instead")
	}
	runner := Setup_Runner{s = s, options = options, hook = hook, log = log, progress = progress}
	defer if runner.closed_root != "" && !steam_running(s) {
		say(log, "Starting Steam again")
		if problem := steam_start(s, runner.closed_root); problem != "" {
			say(log, "Could not start Steam: %s", problem)
		}
	}

	pass := pass_arena()
	defer virtual.arena_destroy(&pass)
	for step, i in plan.steps {
		virtual.arena_free_all(&pass)
		context.temp_allocator = virtual.arena_allocator(&pass)
		sync.atomic_store(&progress.step, i)
		set_outcome(progress, i, .Running)
		set_state(progress, .Starting)
		fail :: proc(p: ^Setup_Progress, index: int, format: string, args: ..any) -> (bool, string) {
			set_outcome(p, index, .Failed)
			set_state(p, .Failed)
			return false, fmt.aprintf(format, ..args)
		}
		if progress_cancelled(progress) {
			return fail(progress, i, "cancelled before %s", step.title)
		}

		facts := setup_facts(s, {step.kind}, options, context.temp_allocator)
		check, finding := domain.setup_check(facts, step.kind, context.temp_allocator)
		switch check {
		case .Pass:
			say(log, "ok   %s: %s", step.title, finding)
			set_outcome(progress, i, .Done)
			continue
		case .Info:
			say(log, "note %s: %s", step.title, step.detail)
			set_outcome(progress, i, .Done)
			continue
		case .Unknown:
			say(log, "warn %s: %s", step.title, finding)
			set_outcome(progress, i, .Warning)
			continue
		case .Fail:
		}
		say(log, "todo %s: %s", step.title, finding)
		actor, action, command := domain.setup_action(facts, step.kind, hook, context.temp_allocator)
		if actor != .Toolgun {
			if len(command) > 0 {
				return fail(progress, i, "%s: %s. %s: %s, then run the setup again", step.title, finding, action, strings.join(command, " ", context.temp_allocator))
			}
			return fail(progress, i, "%s: %s. %s, then run the setup again", step.title, finding, action)
		}
		say(log, "     %s", action)
		if problem := setup_act(&runner, facts, step.kind, command); problem != "" {
			return fail(progress, i, "%s: %s", step.title, problem)
		}

		after := setup_facts(s, {step.kind}, options, context.temp_allocator)
		check, finding = domain.setup_check(after, step.kind, context.temp_allocator)
		if check == .Fail {
			return fail(progress, i, "%s: still %s", step.title, finding)
		}
		say(log, "ok   %s: %s", step.title, finding)
		set_outcome(progress, i, .Done)
	}
	set_state(progress, .Done, 1000)
	say(log, "Done: %s", plan.title)
	return true, ""
}

@(private = "file")
Setup_Runner :: struct {
	s:           Services,
	options:     Setup_Options,
	hook:        bool,
	log:         Line_Handler,
	progress:    ^Setup_Progress,
	// A Steam toolgun closed to change its files: started again at the end.
	closed_root: string,
}

// Does one step. Returns why it could not, or "".
@(private = "file")
setup_act :: proc(r: ^Setup_Runner, facts: domain.Setup_Facts, kind: domain.Setup_Step_Kind, command: []string) -> (error: string) {
	s, log, progress := r.s, r.log, r.progress
	switch kind {
	case .Proton:
		if problem := close_steam(r, facts.steam_root); problem != "" {
			return problem
		}
		config := join({facts.steam_root, "config", "config.vdf"}, context.temp_allocator)
		data, read := s.files.read_file(config, context.temp_allocator)
		if !read {
			return fmt.aprintf("could not read %s", config)
		}
		text := string(data)
		tool := domain.recommended_compat_tool(facts.compat_tools)
		for app_id, i in domain.HOOK_APPS {
			current := facts.compat[i] != "" ? facts.compat[i] : facts.compat_default
			if domain.compat_tool_rating(current) == .Works {
				continue
			}
			keys := [3]string{"name", "config", "priority"}
			values := [3]string{tool, "", domain.COMPAT_TOOL_PRIORITY}
			for name, k in keys {
				value := values[k]
				edited, set := keyvalues.set_value(text, domain.compat_tool_path(app_id, name, context.temp_allocator), value, context.temp_allocator)
				if !set {
					return fmt.aprintf("could not set the compat tool of app %s in %s", app_id, config)
				}
				text = edited
			}
			say(log, "     app %s: %s", app_id, tool)
		}
		if !s.files.write_file(config, transmute([]byte)text) {
			return fmt.aprintf("could not write %s", config)
		}

	case .Dotnet_Variables:
		if problem := close_steam(r, facts.steam_root); problem != "" {
			return problem
		}
		transform: Launch_Transform = domain.dotnet_cleared_launch_options
		if r.hook {
			if problem, installed := hook_install(s); installed {
				transform = domain.hooked_launch_options
			} else {
				say(log, "     %s; env -u instead", problem)
			}
		}
		roots := []string{facts.steam_root}
		return write_launch_options(s, steam_user_configs(s, roots, context.temp_allocator), transform)

	case .Steam_Session:
		if steam_running(s) {
			say(log, "     Closing Steam")
			if problem, closed := steam_close(s, {facts.steam_root}); !closed {
				return problem
			}
		}
		return start_steam(r, facts.steam_root)

	case .Install_Game, .Install_Editor:
		app_id, name := domain.STEAM_APP_ID, "s&box"
		if kind == .Install_Editor {
			app_id, name = domain.STEAM_EDITOR_APP_ID, "the s&box editor"
		}
		return steam_install(r, facts.steam_root, app_id, name, command)

	case .Clone:
		_ = s.files.make_directory(filepath.dir(facts.checkout))
		set_state(progress, .Pulling)
		return run_step(r, command, "")

	case .Dotnet_Sdk:
		set_state(progress, .Downloading)
		responses := s.http.get_all({domain.DOTNET_INSTALL_SCRIPT_URL}, context.temp_allocator)
		if responses[0].error != "" {
			return fmt.aprintf("could not download %s: %s", domain.DOTNET_INSTALL_SCRIPT_URL, responses[0].error)
		}
		folder := s.env.config_directory(context.temp_allocator)
		script := join({folder, "dotnet-install.sh"}, context.temp_allocator)
		if !s.files.make_directory(folder) || !s.files.write_file(script, responses[0].body) {
			return fmt.aprintf("could not write %s", script)
		}
		install := make([]string, len(command), context.temp_allocator)
		copy(install, command)
		install[1] = script
		set_state(progress, .Building)
		return run_step(r, install, "")

	case .Dotnet_Root:
		profile := join({facts.home, ".profile"}, context.temp_allocator)
		data, _ := s.files.read_file(profile, context.temp_allocator)
		text := strings.concatenate({string(data), domain.profile_dotnet_block(facts.dotnet_home, context.temp_allocator)}, context.temp_allocator)
		if !s.files.write_file(profile, transmute([]byte)text) {
			return fmt.aprintf("could not write %s", profile)
		}
		say(log, "     Added to %s; it counts from the next login", profile)

	case .Build:
		path, _ := s.env.get("PATH", context.temp_allocator)
		set_state(progress, .Building)
		return run_step(r, domain.with_dotnet(facts.dotnet_home, path, {"sh", "./Setup.sh"}, context.temp_allocator), facts.checkout)

	case .Use_Install:
		engine, _ := facts.engine.?
		if _, problem, saved := use_engine(s, engine.path, context.temp_allocator); !saved {
			return problem
		}

	case .Wine:
		_ = s.files.make_directory(facts.wine.root)
		set_state(progress, .Downloading)
		return run_step(r, command, "")

	case .Wine_Prefix:
		set_state(progress, .Building)
		return run_step(r, command, "")

	case .Wine_Steam:
		set_state(progress, .Downloading)
		responses := s.http.get_all({domain.STEAM_SETUP_URL}, context.temp_allocator)
		if responses[0].error != "" {
			return fmt.aprintf("could not download %s: %s", domain.STEAM_SETUP_URL, responses[0].error)
		}
		setup := join({facts.wine.root, "SteamSetup.exe"}, context.temp_allocator)
		if !s.files.write_file(setup, responses[0].body) {
			return fmt.aprintf("could not write %s", setup)
		}
		set_state(progress, .Building)
		return run_step(r, command, "")

	case .Rosetta:
		say(log, "     macOS asks for your password to install Rosetta 2")
		set_state(progress, .Downloading)
		return run_step(r, command, "")

	case .Wine_Bootstrap:
		// A first run can stop at 0% CPU after "Verification complete" without
		// its web helper: end the Wine session and start Steam again.
		set_state(progress, .Downloading)
		helper_parts := domain.WINE_STEAM_BOOTSTRAPPED
		helper := join({facts.wine.steam, join(helper_parts[:], context.temp_allocator)}, context.temp_allocator)
		for attempt in 1 ..= 3 {
			say(log, "$ %s", strings.join(command, " ", context.temp_allocator))
			if reason := s.processes.start(command, facts.wine.steam, nil); reason != "" {
				return fmt.aprintf("could not start Steam in toolgun's Wine: %s", reason)
			}
			for _ in 0 ..< 120 {
				if !pause(&progress.base, time.Second) {
					return "cancelled"
				}
				if s.files.kind(helper) == .File {
					break
				}
			}
			// Stopped either way: the sign-in starts Steam with the wrapper in place.
			stop_wine(r, facts.wine)
			if s.files.kind(helper) == .File {
				return ""
			}
			say(log, "     Steam stalled on its first run (start %d); starting it again", attempt)
		}
		return "Steam did not finish its first run after three starts; the console shows Steam's last words"

	case .Web_Helper:
		wrapper := join({facts.wine.root, domain.WINE_WEBHELPER_WRAPPER}, context.temp_allocator)
		if !s.files.write_file(wrapper, domain.WEBHELPER_WRAPPER_EXE) {
			return fmt.aprintf("could not write %s", wrapper)
		}

	case .Wine_Sign_In:
		set_state(progress, .Waiting_For_Steam)
		say(log, "     Sign in in Steam's window (tick Remember me); Steam may update itself first")
		problem := wine_steam_ready(s, facts.wine, &progress.base)
		if problem != "" && !progress_cancelled(progress) {
			stop_wine(r, facts.wine)
			// A first run can stop after updating itself: end the Wine session and start once more.
			say(log, "     %s; starting Steam once more", problem)
			kill := []string{"env", strings.concatenate({"WINEPREFIX=", facts.wine.prefix}, context.temp_allocator), join({filepath.dir(facts.wine.wine), "wineserver"}, context.temp_allocator), "-k"}
			_ = run_step(r, kill, "")
			problem = wine_steam_ready(s, facts.wine, &progress.base)
		}
		return problem

	case .Wine_Dotnet:
		if facts.dotnet_installer == "" {
			return "s&box's _redist has no dotnet-runtime-10 installer: install s&box first"
		}
		set_state(progress, .Building)
		return run_step(r, command, "")

	case .Mac_Hook:
		if problem, installed := hook_install(s); !installed {
			return problem
		}

	case .Native_Runs:
		// Nothing to do but check again: the build before it is done.
	case .Steam_Installed:
		root := facts.steam_root
		if root == "" && facts.steam_program == "" {
			// Flathub's Steam, for this user.
			set_state(progress, .Downloading)
			if problem := run_step(r, command, ""); problem != "" {
				return problem
			}
			parts := domain.FLATPAK_STEAM_ROOT
			root = join({facts.home, join(parts[:], context.temp_allocator)}, context.temp_allocator)
		}
		if !steam_running(s) {
			if problem := start_steam(r, root); problem != "" {
				return problem
			}
		}
		say(log, "     Sign in in Steam's window (tick Remember me); Steam may update itself first")
		set_state(progress, .Waiting_For_Steam)
		pass := pass_arena()
		defer virtual.arena_destroy(&pass)
		for _ in 0 ..< 600 {
			virtual.arena_free_all(&pass)
			context.temp_allocator = virtual.arena_allocator(&pass)
			if !pause(&progress.base, time.Second) {
				return "cancelled"
			}
			if now := setup_facts(s, {.Steam_Installed}, r.options, context.temp_allocator); now.steam_root != "" && now.steam_logged_in {
				return ""
			}
		}
		return "Steam did not sign in within 10 minutes; sign in in its window, then run the setup again"

	case .Slow_Mount:
		say(log, "     %s asks for your password", filepath.base(command[0]))
		say(log, "$ %s /bin/sh -c <toolgun's ntfs3 script> %s", command[0], strings.join(command[4:], " ", context.temp_allocator))
		code, problem := s.processes.run(command, "/", log, progress)
		switch {
		case problem != "":
			return fmt.aprintf("could not run %s: %s", command[0], problem)
		case code == 126 || code == 127:
			return fmt.aprintf("%s was refused or cancelled (exit code %d); nothing changed", command[0], code)
		case code != 0:
			return fmt.aprintf("the ntfs3 fix stopped with exit code %d; the console shows why", code)
		}

	case .Vulkan, .Git, .Mac_Unlocked, .Mac_Memory, .Shader_Notice:
		// The user's to do: setup_run stops before.
	}
	return ""
}

// Ends the Wine session of toolgun's prefix, and Steam in it.
@(private = "file")
stop_wine :: proc(r: ^Setup_Runner, wine: domain.Wine) {
	kill := []string{"env", strings.concatenate({"WINEPREFIX=", wine.prefix}, context.temp_allocator), join({filepath.dir(wine.wine), "wineserver"}, context.temp_allocator), "-k"}
	_ = run_step(r, kill, "")
}

// Runs a step's program with its output in the log. Returns why it failed, or "".
@(private = "file")
run_step :: proc(r: ^Setup_Runner, command: []string, folder: string) -> string {
	say(r.log, "$ %s", strings.join(command, " ", context.temp_allocator))
	code, problem := r.s.processes.run(command, folder, r.log, r.progress)
	switch {
	case progress_cancelled(r.progress):
		return "cancelled"
	case problem != "":
		return fmt.aprintf("could not run %s: %s", command[0], problem)
	case code != 0:
		return fmt.aprintf("%s failed with exit code %d; the console shows why", command[0], code)
	}
	return ""
}

// Closes Steam before its files change, once: it rewrites them as it exits.
// Returns why it could not, or "".
@(private = "file")
close_steam :: proc(r: ^Setup_Runner, root: string) -> (error: string) {
	if !steam_running(r.s) {
		return ""
	}
	say(r.log, "     Closing Steam: it rewrites its settings as it exits, so they change while it is closed")
	if problem, closed := steam_close(r.s, {root}); !closed {
		return problem
	}
	r.closed_root = root
	return ""
}

// Starts Steam in the desktop session's environment and waits up to a minute
// for its client to run. Returns why it could not, or "".
@(private = "file")
start_steam :: proc(r: ^Setup_Runner, root: string) -> (error: string) {
	say(r.log, "     Starting Steam with the desktop session's environment")
	if problem := steam_start(r.s, root); problem != "" {
		return fmt.aprintf("could not start Steam: %s", problem)
	}
	set_state(r.progress, .Waiting_For_Steam)
	steam := []string{"steam"}
	r.closed_root = ""
	for _ in 0 ..< 120 {
		if !pause(&r.progress.base, 500 * time.Millisecond) {
			return "cancelled"
		}
		if ODIN_OS != .Linux && steam_running(r.s) {
			return ""
		}
		// The client runs once its own process has an environment to read.
		if env, name := r.s.processes.environment(steam, context.temp_allocator); name != "" && len(env) > 0 {
			return ""
		}
	}
	say(r.log, "     Steam has not shown up within a minute; going on, it may still be starting")
	return ""
}

// Asks Steam to install an app and follows the download to its end.
@(private = "file")
steam_install :: proc(r: ^Setup_Runner, root: string, app_id: string, name: string, command: []string) -> (error: string) {
	s, log, progress := r.s, r.log, r.progress
	switch {
	case ODIN_OS == .Darwin:
		// Windows Steam in toolgun's Wine, with its web helper fixed and signed in.
		if problem := wine_steam_ready(s, toolgun_wine(s, context.temp_allocator), &progress.base); problem != "" {
			return problem
		}
	case !steam_running(s):
		if problem := start_steam(r, root); problem != "" {
			return problem
		}
	}
	follower := steam_follower(s, root, app_id, name, true)
	say(log, "$ %s", strings.join(command, " ", context.temp_allocator))
	if problem := s.processes.start(command, "", nil); problem != "" {
		return fmt.aprintf("could not ask Steam: %s", problem)
	}
	say(log, "Steam asks where to install %s: press Install in its window", name)
	set_state(progress, .Waiting_For_Steam)

	asked := time.now()
	reminded := false
	manifest_name := strings.concatenate({"appmanifest_", app_id, ".acf"}, context.allocator)
	pass := pass_arena()
	defer virtual.arena_destroy(&pass)
	for {
		virtual.arena_free_all(&pass)
		context.temp_allocator = virtual.arena_allocator(&pass)
		if !pause(progress, time.Second) {
			return "cancelled; Steam goes on with what it started"
		}
		follow_content_log(s, &follower, log)
		app, found := find_steam_app(s, root, manifest_name)
		if !found {
			if !reminded && time.since(asked) >= time.Minute {
				say(log, "Steam has not started on %s: press Install in its window (asked again)", name)
				_ = s.processes.start(command, "", nil)
				reminded = true
			}
			continue
		}
		phase, fraction := domain.steam_phase(app, app.target_build_id)
		if (phase == .Done || phase == .Up_To_Date) && !domain.steam_app_installed(app) {
			phase = .Waiting
		}
		if phase == .Waiting {
			follower.last_phase = phase
			continue
		}
		if ended, done, problem := follow_phase(&follower, phase, fraction, app, log, &progress.update); ended {
			return done ? "" : problem
		}
	}
}

// An app's manifest in any library of a Steam client.
@(private = "file")
find_steam_app :: proc(s: Services, root: string, manifest_name: string) -> (app: domain.Steam_App, found: bool) {
	libraries := make([dynamic]string, context.temp_allocator)
	append(&libraries, root)
	append(&libraries, ..root_libraries(s, root))
	for library in libraries {
		if app, found = read_steam_app(s, join({library, "steamapps", manifest_name}, context.temp_allocator), context.temp_allocator); found {
			return
		}
	}
	return
}

// What the checks of kinds need to know, read from the machine.
setup_facts :: proc(s: Services, kinds: domain.Setup_Kinds, options: Setup_Options, allocator := context.allocator) -> (f: domain.Setup_Facts) {
	context.allocator = allocator
	f.host = ODIN_OS
	if options.route == .Fix {
		f.engine = options.engine
	}
	f.home, _ = s.env.get(ODIN_OS == .Windows ? "USERPROFILE" : "HOME", allocator)
	if ODIN_OS == .Linux {
		if data, ok := s.files.read_file("/etc/os-release", context.temp_allocator); ok {
			f.distro = domain.parse_os_release(string(data))
		}
		f.flatpak = find_program(s, "flatpak") != ""
	}

	steam_kinds := domain.Setup_Kinds{.Steam_Installed, .Proton, .Dotnet_Variables, .Steam_Session, .Install_Game, .Install_Editor, .Use_Install}
	if kinds & steam_kinds != {} {
		steam_facts(s, &f)
	}
	if kinds & {.Proton} != {} && f.steam_root != "" {
		compat_facts(s, &f)
	}
	if kinds & {.Steam_Session, .Dotnet_Variables} != {} {
		steam := []string{"steam"}
		desktop := domain.DESKTOP_PROGRAMS
		if f.steam_running {
			f.steam_env, _ = s.processes.environment(steam, allocator)
		}
		f.session_env, f.session_program = s.processes.environment(desktop[:], allocator)
	}
	if .Dotnet_Variables in kinds {
		f.dotnet_variables = dotnet_variable_sources(s, f)
		if f.steam_root != "" {
			launches := make([dynamic]string)
			for config in steam_user_configs(s, {f.steam_root}, context.temp_allocator) {
				data, ok := s.files.read_file(config, context.temp_allocator)
				if !ok {
					continue
				}
				for app_id in domain.HOOK_APPS {
					options, _ := keyvalues.get_value(string(data), domain.launch_options_path(app_id, context.temp_allocator), context.temp_allocator)
					append(&launches, strings.clone(options))
				}
			}
			f.launch_options = launches[:]
		}
	}
	if .Vulkan in kinds {
		vulkan_facts(s, &f)
	}
	if .Git in kinds {
		f.git = find_program(s, "git")
	}

	source_kinds := domain.Setup_Kinds{.Clone, .Dotnet_Sdk, .Dotnet_Root, .Build, .Native_Runs, .Use_Install}
	if kinds & source_kinds != {} {
		checkout_facts(s, &f, options)
	}
	if kinds & {.Dotnet_Sdk, .Dotnet_Root, .Native_Runs} != {} {
		dotnet_facts(s, &f)
	}
	if .Native_Runs in kinds && f.built {
		f.native_problem = native_problem(s, f)
	}
	if .Slow_Mount in kinds && ODIN_OS == .Linux {
		slow_mount_facts(s, &f)
	}
	if ODIN_OS == .Darwin {
		mac_facts(s, &f, kinds)
	}
	if .Use_Install in kinds {
		f.saved = saved_engine(s)
		f.engine = setup_engine(s, f, options)
	}
	return
}

// The Steam client to set up: one with s&box in a library, else the first that
// has run; whether a user logged in to it, and whether Steam runs.
@(private = "file")
steam_facts :: proc(s: Services, f: ^domain.Setup_Facts) {
	if engine, selected := f.engine.?; selected && ODIN_OS != .Darwin {
		f.steam_root = steam_root_for_engine(s, engine.path)
	} else {
		for install in steam_installs(s) {
			if root, found := steam_root_of(s, filepath.dir(filepath.dir(filepath.dir(install)))); found {
				f.steam_root = root
				break
			}
		}
		if f.steam_root == "" {
			for root in s.env.steam_roots(context.temp_allocator) {
				if s.files.kind(join({root, "config", "config.vdf"}, context.temp_allocator)) == .File {
					f.steam_root = strings.clone(root)
					break
				}
			}
		}
	}
	#partial switch ODIN_OS {
	case .Windows:
		if f.steam_root != "" && s.files.kind(join({f.steam_root, "steam.exe"}, context.temp_allocator)) == .File {
			f.steam_program = join({f.steam_root, "steam.exe"})
		}
	case .Darwin:
		// s&box runs with Windows Steam in toolgun's Wine, not the Mac's own Steam.
		wine := toolgun_wine(s)
		// Where toolgun puts it, so the plan names it before it is there.
		f.steam_root = wine.steam
		if s.files.kind(join({wine.steam, "steam.exe"}, context.temp_allocator)) == .File {
			f.steam_program = join({wine.steam, "steam.exe"})
		}
	case:
		f.steam_program = find_program(s, "steam")
	}
	f.steam_logged_in = f.steam_root != "" && len(steam_user_configs(s, {f.steam_root}, context.temp_allocator)) > 0
	f.steam_running = steam_running(s)
	for app_id, i in domain.HOOK_APPS {
		if f.steam_root == "" {
			break
		}
		manifest_name := strings.concatenate({"appmanifest_", app_id, ".acf"}, context.temp_allocator)
		if app, found := find_steam_app(s, f.steam_root, manifest_name); found {
			app.app_id = strings.clone(app.app_id)
			app.build_id = strings.clone(app.build_id)
			app.target_build_id = strings.clone(app.target_build_id)
			app.branch = strings.clone(app.branch)
			f.apps[i] = app
		}
	}
}

// The compat tool each app has in config.vdf, Steam Play's default, and the
// compat tools installed.
@(private = "file")
compat_facts :: proc(s: Services, f: ^domain.Setup_Facts) {
	if data, ok := s.files.read_file(join({f.steam_root, "config", "config.vdf"}, context.temp_allocator), context.temp_allocator); ok {
		for app_id, i in domain.HOOK_APPS {
			name, _ := keyvalues.get_value(string(data), domain.compat_tool_path(app_id, "name", context.temp_allocator), context.temp_allocator)
			f.compat[i] = strings.clone(name)
		}
		name, _ := keyvalues.get_value(string(data), domain.compat_tool_path("0", "name", context.temp_allocator), context.temp_allocator)
		f.compat_default = strings.clone(name)
	}
	tools := make([dynamic]string)
	// Flathub's Steam sees its own folder only, not the system's tools.
	system := strings.contains(f.steam_root, "/.var/app/com.valvesoftware.Steam/") ? "" : "/usr/share/steam/compatibilitytools.d"
	for folder in ([]string{join({f.steam_root, "compatibilitytools.d"}, context.temp_allocator), system}) {
		if folder == "" {
			continue
		}
		entries, _ := s.files.list_directory(folder, context.temp_allocator)
		for entry in entries {
			if data, ok := s.files.read_file(join({folder, entry.name, "compatibilitytool.vdf"}, context.temp_allocator), context.temp_allocator); ok {
				append(&tools, ..domain.compat_tools_declared(string(data)))
			}
		}
	}
	f.compat_tools = tools[:]
}

// Where DOTNET_ROOT and its kin are set: the user's and the system's shell
// files, toolgun's environment, the desktop session's and the running Steam's.
@(private = "file")
dotnet_variable_sources :: proc(s: Services, f: domain.Setup_Facts) -> []domain.Variable_Source {
	files := make([dynamic]string, context.temp_allocator)
	for name in domain.VARIABLE_FILES {
		append(&files, join({f.home, name}, context.temp_allocator))
	}
	for name in domain.SYSTEM_VARIABLE_FILES {
		append(&files, name)
	}
	folders := make([dynamic]string, context.temp_allocator)
	for name in domain.VARIABLE_FOLDERS {
		append(&folders, join({f.home, name}, context.temp_allocator))
	}
	for name in domain.SYSTEM_VARIABLE_FOLDERS {
		append(&folders, name)
	}
	for folder in folders {
		entries, _ := s.files.list_directory(folder, context.temp_allocator)
		for entry in entries {
			if entry.kind == .File {
				append(&files, join({folder, entry.name}, context.temp_allocator))
			}
		}
	}
	texts := make([]string, len(files), context.temp_allocator)
	for path, i in files {
		data, _ := s.files.read_file(path, context.temp_allocator)
		texts[i] = string(data)
	}

	sources: [dynamic]domain.Variable_Source
	for name in domain.PROTON_CLEARED_VARIABLES {
		for text, i in texts {
			if !strings.contains(text, name) {
				continue
			}
			lines, values := domain.variable_assignments(text, name, context.temp_allocator)
			for line, j in lines {
				if values[j] == "" {
					continue
				}
				shown := files[i]
				if f.home != "" && strings.has_prefix(shown, f.home) {
					shown = strings.concatenate({"~", shown[len(f.home):]}, context.temp_allocator)
				}
				append(&sources, domain.Variable_Source{name, strings.clone(values[j]), fmt.aprintf("%s:%d", shown, line)})
			}
		}
		environments := [?]struct {
			env:   []string,
			label: string,
		}{{f.session_env, fmt.tprintf("the desktop session (%s)", f.session_program)}, {f.steam_env, "the running Steam's environment"}}
		for environment in environments {
			if value, found := domain.env_value(environment.env, name); found && domain.is_host_path(value) {
				append(&sources, domain.Variable_Source{name, strings.clone(value), strings.clone(environment.label)})
			}
		}
		if value, found := s.env.get(name, context.temp_allocator); found && domain.is_host_path(value) {
			append(&sources, domain.Variable_Source{name, strings.clone(value), "toolgun's environment"})
		}
	}
	return sources[:]
}

// What vulkaninfo --summary says of the GPUs.
@(private = "file")
vulkan_facts :: proc(s: Services, f: ^domain.Setup_Facts) {
	if ODIN_OS != .Linux {
		return
	}
	f.vulkan_program = find_program(s, "vulkaninfo")
	if f.vulkan_program == "" {
		return
	}
	// Without a display to draw on it lists the devices only: with one it also
	// tries a window, which fails outside the session.
	output, code, problem := run_collect(s, {"env", "-u", "DISPLAY", "-u", "WAYLAND_DISPLAY", f.vulkan_program, "--summary"}, "")
	if problem != "" {
		f.vulkan_error = fmt.aprintf("vulkaninfo could not start: %s", problem)
		return
	}
	f.vulkan_devices, f.vulkan_hardware = domain.parse_vulkan_summary(output)
	if code != 0 && len(f.vulkan_devices) == 0 {
		f.vulkan_error = fmt.aprintf("vulkaninfo --summary failed with exit code %d: %s", code, last_line(output))
	}
}

// The checkout of a source build toolgun knows of (the one given with --engine,
// else the saved, Steam's and running installs): where setup --source sets
// s&box up again rather than cloning a second copy. "" when there is none.
known_checkout :: proc(s: Services, explicit: string, allocator := context.allocator) -> string {
	installs := explicit != "" ? find_engines(s, explicit, false, false, nil, context.temp_allocator).installs : every_engine(s, context.temp_allocator)
	for install in installs {
		if domain.is_windows_build(install) || filepath.base(install.path) != "game" {
			continue
		}
		folder := filepath.dir(install.path)
		if s.files.kind(join({folder, "Setup.sh"}, context.temp_allocator)) == .File && s.files.kind(join({folder, ".git"}, context.temp_allocator)) != .Missing {
			return strings.clone(folder, allocator)
		}
	}
	return ""
}

// Where the checkout goes or is, and whether it is cloned and built.
@(private = "file")
checkout_facts :: proc(s: Services, f: ^domain.Setup_Facts, options: Setup_Options) {
	switch {
	case options.folder != "":
		f.checkout = s.files.absolute_path(options.folder, context.allocator)
	case:
		if engine, ok := options.engine.?; ok && options.route == .Fix && !domain.is_windows_build(engine) {
			f.checkout = strings.clone(filepath.dir(engine.path))
		} else {
			f.checkout = join({f.home, "sbox-public"})
		}
	}
	f.cloned = s.files.kind(join({f.checkout, ".git"}, context.temp_allocator)) != .Missing && s.files.kind(join({f.checkout, "Setup.sh"}, context.temp_allocator)) == .File
	if !f.cloned {
		switch s.files.kind(f.checkout) {
		case .Directory:
			entries, _ := s.files.list_directory(f.checkout, context.temp_allocator)
			f.checkout_taken = len(entries) > 0
		case .File, .Other:
			f.checkout_taken = true
		case .Missing:
		}
	}
	executable, problem := inspect_engine(s, join({f.checkout, "game"}, context.temp_allocator))
	f.built = problem == "" && executable == "sbox"
}

// The SDK asked for and the SDKs there are, dotnet on the PATH, DOTNET_ROOT,
// and whether ~/.profile has toolgun's lines.
@(private = "file")
dotnet_facts :: proc(s: Services, f: ^domain.Setup_Facts) {
	f.dotnet_home = join({f.home, ".dotnet"})
	f.sdk_wanted = domain.DOTNET_CHANNEL
	if f.checkout != "" {
		if data, ok := s.files.read_file(join({f.checkout, "global.json"}, context.temp_allocator), context.temp_allocator); ok {
			f.sdk_wanted = domain.global_json_sdk(string(data))
		}
	}
	f.dotnet_on_path = find_program(s, "dotnet")
	f.dotnet_root, _ = s.env.get("DOTNET_ROOT", context.allocator)
	sdks := make([dynamic]string)
	roots := []string{f.dotnet_home, filepath.dir(f.dotnet_on_path), "/usr/share/dotnet", "/usr/lib/dotnet"}
	for root, i in roots {
		if root == "" || root == "." || i == 1 && f.dotnet_on_path == "" {
			continue
		}
		entries, _ := s.files.list_directory(join({root, "sdk"}, context.temp_allocator), context.temp_allocator)
		for entry in entries {
			if entry.kind == .Directory && len(entry.name) > 0 && entry.name[0] >= '0' && entry.name[0] <= '9' {
				append(&sdks, strings.clone(entry.name))
			}
		}
	}
	f.sdks = sdks[:]
	if data, ok := s.files.read_file(join({f.home, ".profile"}, context.temp_allocator), context.temp_allocator); ok {
		f.profile_dotnet = strings.contains(string(data), domain.PROFILE_MARK)
	}
}

// Why the native build does not run: a library ldd cannot find, or sbox-cli
// not starting with the DOTNET_ROOT its programs get. "" when it runs.
@(private = "file")
native_problem :: proc(s: Services, f: domain.Setup_Facts) -> string {
	game := join({f.checkout, "game"}, context.temp_allocator)
	if output, _, problem := run_collect(s, {"ldd", join({game, "sbox"}, context.temp_allocator)}, game); problem == "" {
		missing := make([dynamic]string, context.temp_allocator)
		rest := output
		for line in strings.split_lines_iterator(&rest) {
			if strings.contains(line, "not found") {
				library, _, _ := strings.partition(strings.trim_space(line), " ")
				append(&missing, library)
			}
		}
		if len(missing) > 0 {
			return fmt.aprintf("game/sbox cannot load %s", strings.join(missing[:], ", ", context.temp_allocator))
		}
	}
	cli := join({game, "bin", "managed", "sbox-cli"}, context.temp_allocator)
	if s.files.kind(cli) != .File {
		return ""
	}
	root := f.dotnet_root != "" ? f.dotnet_root : f.dotnet_home
	command := []string{"env", strings.concatenate({"DOTNET_ROOT=", root}, context.temp_allocator), cli, "--help"}
	output, code, problem := run_collect(s, command, game)
	switch {
	case problem != "":
		return fmt.aprintf("sbox-cli could not start: %s", problem)
	case code != 0:
		first := strings.trim_space(output)
		if line, _, _ := strings.partition(first, "\n"); line != "" {
			first = line
		}
		return fmt.aprintf("sbox-cli stops with DOTNET_ROOT=%s: %s", root, first)
	}
	return ""
}

// The install the route ends with: Steam's s&box, the checkout's game folder,
// or the install being fixed.
@(private = "file")
setup_engine :: proc(s: Services, f: domain.Setup_Facts, options: Setup_Options) -> Maybe(domain.Engine) {
	if engine, ok := options.engine.?; ok && options.route == .Fix {
		return engine
	}
	if options.route == .Source {
		lookup := find_engines(s, join({f.checkout, "game"}, context.temp_allocator), false, false)
		if len(lookup.installs) > 0 {
			return lookup.installs[0]
		}
		return nil
	}
	return steam_engine(s)
}

// s&box as Steam installed it, if it has.
@(private = "file")
steam_engine :: proc(s: Services) -> Maybe(domain.Engine) {
	for install in steam_installs(s) {
		lookup := find_engines(s, install, false, false)
		if len(lookup.installs) > 0 {
			return lookup.installs[0]
		}
	}
	return nil
}

// A program's path on the PATH, or "".
find_program :: proc(s: Services, name: string, allocator := context.allocator) -> string {
	path, _ := s.env.get("PATH", context.temp_allocator)
	separator := ODIN_OS == .Windows ? ";" : ":"
	file := ODIN_OS == .Windows ? strings.concatenate({name, ".exe"}, context.temp_allocator) : name
	for folder in strings.split_iterator(&path, separator) {
		if folder == "" {
			continue
		}
		candidate := join({folder, file}, context.temp_allocator)
		if s.files.kind(candidate) == .File {
			return strings.clone(candidate, allocator)
		}
	}
	return ""
}

// Runs a program and keeps up to 64 KiB of its output.
@(private)
run_collect :: proc(s: Services, command: []string, folder: string) -> (output: string, exit_code: int, error: string) {
	b := strings.builder_make(context.temp_allocator)
	collect := Line_Handler {
		procedure = proc(data: rawptr, line: string) {
			b := (^strings.Builder)(data)
			if strings.builder_len(b^) < 1 << 16 {
				strings.write_string(b, line)
				strings.write_byte(b, '\n')
			}
		},
		data = &b,
	}
	exit_code, error = s.processes.run(command, folder, collect, nil)
	return strings.to_string(b), exit_code, error
}

@(private = "file")
last_line :: proc(text: string) -> string {
	trimmed := strings.trim_space(text)
	if index := strings.last_index_byte(trimmed, '\n'); index >= 0 {
		return trimmed[index + 1:]
	}
	return trimmed
}

// What of toolgun's Wine is in place on a Mac, for the Mac's steps.
@(private = "file")
mac_facts :: proc(s: Services, f: ^domain.Setup_Facts, kinds: domain.Setup_Kinds) {
	w := toolgun_wine(s)
	f.wine = w
	if .Rosetta in kinds {
		check := domain.ROSETTA_CHECK
		_, code, problem := run_collect(s, check[:], "")
		f.rosetta = problem == "" && code == 0
	}
	if .Mac_Unlocked in kinds {
		// <key>CGSSessionScreenIsLocked</key> then <true/> while locked.
		output, _, _ := run_collect(s, {"ioreg", "-n", "Root", "-d1", "-a"}, "")
		if at := strings.index(output, "CGSSessionScreenIsLocked"); at >= 0 {
			f.screen_locked = strings.has_prefix(strings.trim_left_space(output[at + strings.index(output[at:], ">") + 1:]), "<true/>")
		}
	}
	if .Mac_Memory in kinds {
		f.memory = s.system.read(context.temp_allocator).ram
	}
	f.wine_installed = s.files.kind(w.wine) == .File
	f.wine_prefix = s.files.kind(join({w.prefix, "system.reg"}, context.temp_allocator)) == .File
	f.wine_steam = s.files.kind(join({w.steam, "steam.exe"}, context.temp_allocator)) == .File
	if .Wine_Bootstrap in kinds {
		helper := domain.WINE_STEAM_BOOTSTRAPPED
		f.bootstrapped = s.files.kind(join({w.steam, join(helper[:], context.temp_allocator)}, context.temp_allocator)) == .File
	}
	if .Web_Helper in kinds {
		f.web_helper = s.files.kind(join({w.root, domain.WINE_WEBHELPER_WRAPPER}, context.temp_allocator)) == .File
	}
	if .Wine_Sign_In in kinds {
		// Steam keeps the accounts that signed in with Remember me; with one,
		// toolgun's Steam starts offline and never races a session elsewhere.
		if data, ok := s.files.read_file(join({w.steam, "config", "loginusers.vdf"}, context.temp_allocator), context.temp_allocator); ok {
			if root, parsed := keyvalues.parse(string(data), context.temp_allocator); parsed {
				users, _ := keyvalues.find(root, "users")
				for user in users.children {
					remember, _ := keyvalues.find(user, "RememberPassword")
					f.signed_in ||= remember.value == "1"
				}
			}
		}
	}
	if .Wine_Dotnet in kinds {
		f.wine_dotnet = s.files.kind(join({w.prefix, "drive_c", "Program Files", "dotnet", "shared", "Microsoft.NETCore.App"}, context.temp_allocator)) == .Directory
		redist := join({w.steam, "steamapps", "common", domain.STEAM_INSTALL_DIR, "_redist"}, context.temp_allocator)
		entries, _ := s.files.list_directory(redist, context.temp_allocator)
		names := make([]string, len(entries), context.temp_allocator)
		for entry, i in entries {
			names[i] = entry.name
		}
		if name := domain.wine_dotnet_installer(names); name != "" {
			f.dotnet_installer = join({redist, name})
		}
	}
	if .Mac_Hook in kinds {
		f.hook_on = hook_enabled(s) && s.files.kind(hook_path(s, context.temp_allocator)) == .File
	}
}

