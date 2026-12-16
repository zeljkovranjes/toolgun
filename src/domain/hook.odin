package domain

import "base:runtime"
import "core:path/filepath"
import "core:strings"

// toolgun's hook: a .NET assembly that s&box's programs load at start through
// .NET's startup hooks, and that changes them in memory only.
HOOK_FILE :: "toolgun-hook.dll"
HOOK_VARIABLE :: "DOTNET_STARTUP_HOOKS"

// The Steam apps whose launches go through toolgun: s&box, and the s&box editor,
// a launcher that starts sbox-dev from s&box's folder with its own environment.
HOOK_APPS :: [?]string{STEAM_APP_ID, STEAM_EDITOR_APP_ID}

// Where Steam keeps an app's launch options in a user's localconfig.vdf.
launch_options_path :: proc(app_id: string, allocator := context.allocator) -> []string {
	path := []string{"UserLocalConfigStore", "Software", "Valve", "Steam", "apps", app_id, "LaunchOptions"}
	copied := make([]string, len(path), allocator)
	copy(copied, path)
	return copied
}

// What toolgun puts before the game's command in Steam's launch options:
// "toolgun" run -- %command%. Steam runs toolgun, which runs the game with the
// hook. The user's own options stay around it.
@(private = "file")
RUN_MARK :: `" run -- %command%`

// Launch options with toolgun's run in front of %command%, whatever was there
// before kept. Options that have it already get the new path to toolgun.
hooked_launch_options :: proc(options: string, toolgun: string, allocator := context.allocator) -> string {
	context.allocator = allocator
	plain := unhooked_launch_options(options, context.temp_allocator)
	run := strings.concatenate({`"`, toolgun, RUN_MARK})
	switch {
	case strings.trim_space(plain) == "":
		return run
	case strings.contains(plain, "%command%"):
		hooked, _ := strings.replace(plain, "%command%", run, 1)
		return hooked
	}
	// Without %command% Steam adds the options after the game's command.
	return strings.concatenate({run, " ", plain})
}

// Other launch wrappers can also take "run -- %command%". Only remove
// toolgun's wrapper, including an older build at another path.
@(private = "file")
hook_span :: proc(options: string) -> (start, end: int, found: bool) {
	for offset := 0; offset < len(options); {
		mark := strings.index(options[offset:], RUN_MARK)
		if mark < 0 {
			break
		}
		mark += offset
		open := strings.last_index_byte(options[:mark], '"')
		if open >= 0 {
			name := base_name(options[open + 1:mark])
			if strings.equal_fold(name, "toolgun") || strings.equal_fold(name, "toolgun.exe") || strings.has_prefix(name, "toolgun-") {
				return open, mark + len(RUN_MARK), true
			}
		}
		offset = mark + len(RUN_MARK)
	}
	return
}

// Launch options without toolgun's run, as they were before it.
unhooked_launch_options :: proc(options: string, allocator := context.allocator) -> string {
	context.allocator = allocator
	result := options
	for {
		start, end, found := hook_span(result)
		if !found {
			break
		}
		result = strings.concatenate({result[:start], "%command%", result[end:]})
	}
	if strings.trim_space(result) == "%command%" {
		return ""
	}
	return strings.clone(result)
}

launch_options_hooked :: proc(options: string) -> bool {
	_, _, found := hook_span(options)
	return found
}

// Whether a game command runs under Proton (Steam's command for a Windows game
// on Linux), so the program inside sees Windows paths.
runs_under_proton :: proc(command: []string) -> bool {
	for arg in command {
		if filepath.base(arg) == "proton" {
			return true
		}
	}
	return false
}

// Variables that point a Windows program's .NET host at a folder. Set to a Linux
// path (a .NET SDK in ~/.dotnet), they reach s&box under Proton, where its host
// finds no runtime there and stops with "You must install .NET Desktop Runtime".
PROTON_CLEARED_VARIABLES :: [?]string{"DOTNET_ROOT", "DOTNET_ROOT_X64", "DOTNET_ROOT(x86)"}

// Whether a value is a Linux or macOS path, which a program under Proton cannot use.
is_host_path :: proc(value: string) -> bool {
	return strings.has_prefix(value, "/")
}

// What toolgun sets for the games it runs with the hook, before the environment
// file, which can override it (DOTNET_gcServer=0 turns it off). Server GC collects
// on several threads at once, and with no heap count set .NET picks how many from
// the editor's load (DATAS) and keeps the young generation small. A fixed count
// turns that off: with 8 heaps picasso's editor allocated 1.2 GB between young
// collections instead of 0.5 GB, and with 8 GB of memory it read 16.5 GB back
// from swap instead of 8.6 GB. Either way its start paused about 12 s for
// collections, against 55 s with the default GC.
RUN_GC_VARIABLE :: "DOTNET_gcServer=1"

// The toolgun command line, for the hook in the programs toolgun runs: the editor's
// toolgun button and MCP tools run the toolgun that started it, and its window beside it.
RUN_TOOLGUN_VARIABLE :: "TOOLGUN_EXE"

// A file beside the hook with variables for the games toolgun runs, one KEY=VALUE
// per line (a bare KEY removes one): how .NET and Wine settings reach s&box under
// Steam, whose launch environment cannot be set from outside.
RUN_ENVIRONMENT_FILE :: "environment"

// The entries of an environment file, in order. Blank lines and lines starting
// with # are skipped, as are names with spaces or quotes, which no shell would
// have made.
parse_run_environment :: proc(text: string, allocator := context.allocator) -> []string {
	entries := make([dynamic]string, allocator)
	rest := text
	for line in strings.split_lines_iterator(&rest) {
		entry := strings.trim_space(line)
		if entry == "" || strings.has_prefix(entry, "#") {
			continue
		}
		name, _, _ := strings.partition(entry, "=")
		if name == "" || strings.contains_any(name, " \t\"'") {
			continue
		}
		append(&entries, strings.clone(entry, allocator))
	}
	return entries[:]
}

// Sets entry (KEY=VALUE, or a bare KEY that removes it) in env, replacing what env
// had for that name, so the last word on a variable is the one that counts.
set_run_variable :: proc(env: ^[dynamic]string, entry: string) {
	name, _, _ := strings.partition(entry, "=")
	for i := 0; i < len(env); {
		other, _, _ := strings.partition(env[i], "=")
		if other == name {
			ordered_remove(env, i)
		} else {
			i += 1
		}
	}
	append(env, entry)
}

// DOTNET_STARTUP_HOOKS for a program: the hook's path as the program sees it
// (Z:\… under Proton, where Wine's Z: drive is /), after any hooks already set.
hook_variable :: proc(hook_path: string, existing: string, proton: bool, host: runtime.Odin_OS_Type, allocator := context.allocator) -> string {
	context.allocator = allocator
	path := hook_path
	separator := host == .Windows ? ";" : ":"
	if proton {
		windows, _ := strings.replace_all(hook_path, "/", `\`, context.temp_allocator)
		path = strings.concatenate({"Z:", windows}, context.temp_allocator)
		separator = ";"
	}
	if existing == "" {
		return strings.concatenate({HOOK_VARIABLE, "=", path})
	}
	return strings.concatenate({HOOK_VARIABLE, "=", existing, separator, path})
}

// The toolgun CLI beside the running program: Steam's launch options call
// toolgun run, which the GUI (toolgun-gui) does not take.
toolgun_cli_path :: proc(executable: string, host: runtime.Odin_OS_Type, allocator := context.allocator) -> string {
	if !strings.has_prefix(filepath.base(executable), "toolgun-gui") {
		return strings.clone(executable, allocator)
	}
	path, _ := filepath.join({filepath.dir(executable), host == .Windows ? "toolgun.exe" : "toolgun"}, allocator)
	return path
}
