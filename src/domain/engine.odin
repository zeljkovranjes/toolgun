package domain

import "base:runtime"
import "core:path/filepath"
import "core:strings"

// s&box's Steam app and the folder Steam installs it to.
STEAM_APP_ID :: "590830"
STEAM_INSTALL_DIR :: "sbox"

// The environment variable the launcher sets to the install it ran from.
ENGINE_VARIABLE :: "FACEPUNCH_ENGINE"

// The game executables that mark a folder as an install: sbox for a native
// build (Steam's on Linux, or sbox-public built from source), sbox.exe for the
// Windows build (on Windows, under Proton, or in toolgun's Wine on a Mac).
ENGINE_EXECUTABLES :: [?]string{"sbox", "sbox.exe"}

// The programs of an install that run from its folder, without .exe.
ENGINE_PROGRAMS :: [?]string{"sbox", "sbox-dev", "sbox-server", "sbox-launcher", "sbox-standalone"}

// How far a search goes below each folder it starts from, and how many folders
// it lists in all before it stops.
SEARCH_DEPTH :: 5
SEARCH_LIMIT :: 50_000

// Where an install was found, in the order toolgun tries them.
Engine_Source :: enum {
	Flag,
	Saved,
	Environment,
	User_Environment,
	Steam,
	Running,
	Search,
}

// An s&box install: the folder holding its game executable.
Engine :: struct {
	path:       string,
	source:     Engine_Source,
	executable: string,
	// The first line of its .version; empty for a source build.
	version:    string,
}

// A place an install was looked for. problem is empty when one was there.
Engine_Candidate :: struct {
	source:  Engine_Source,
	path:    string,
	problem: string,
}

engine_source_name :: proc(source: Engine_Source) -> string {
	switch source {
	case .Flag:
		return "--engine"
	case .Saved:
		return "saved choice"
	case .Environment:
		return ENGINE_VARIABLE
	case .User_Environment:
		return ENGINE_VARIABLE + " (user)"
	case .Steam:
		return "Steam"
	case .Running:
		return "running"
	case .Search:
		return "search"
	}
	return ""
}

// Whether an executable's file name is one of an install's programs.
is_engine_program :: proc(name: string) -> bool {
	base := name
	if len(base) > 4 && strings.equal_fold(base[len(base) - 4:], ".exe") {
		base = base[:len(base) - 4]
	}
	for program in ENGINE_PROGRAMS {
		if strings.equal_fold(base, program) {
			return true
		}
	}
	return false
}

// Whether a search leaves a folder alone: hidden and system folders, and
// folders that hold many files and never an install.
search_skips :: proc(name: string) -> bool {
	if strings.has_prefix(name, ".") || strings.has_prefix(name, "$") {
		return true
	}
	switch name {
	case "node_modules", "compatdata", "shadercache", "Windows", "System Volume Information", "proc", "sys", "dev":
		return true
	}
	return false
}

is_windows_build :: proc(engine: Engine) -> bool {
	return engine.executable == "sbox.exe"
}

// Which build an install is: it decides how its programs start and what
// setup and doctor check.
Engine_Build :: enum {
	// Steam's native Linux build: sbox and sbox-dev start on the .NET runtime in
	// bin/dotnet, whatever DOTNET_ROOT says.
	Native_Steam,
	// sbox-public built from source: a checkout's game folder, without .version.
	Native_Source,
	// sbox.exe: on Windows, under Proton on Linux, in toolgun's Wine on a Mac.
	Windows,
}

// A released build has a .version; a source build has none.
engine_build :: proc(engine: Engine) -> Engine_Build {
	switch {
	case is_windows_build(engine):
		return .Windows
	case engine.version != "":
		return .Native_Steam
	}
	return .Native_Source
}

engine_build_name :: proc(build: Engine_Build) -> string {
	switch build {
	case .Native_Steam:
		return "Steam's native Linux build"
	case .Native_Source:
		return "built from source"
	case .Windows:
		return "the Windows build"
	}
	return ""
}

// sbox-cli, the engine's MCP bridge, which ships with every install: a program
// of its own, or in Steam's native build a .NET assembly run with dotnet.
engine_cli_path :: proc(engine: Engine, allocator := context.allocator) -> string {
	name: string
	switch engine_build(engine) {
	case .Windows:
		name = "sbox-cli.exe"
	case .Native_Steam:
		name = "sbox-cli.dll"
	case .Native_Source:
		name = "sbox-cli"
	}
	path, _ := filepath.join({engine.path, "bin", "managed", name}, allocator)
	return path
}

engine_templates_path :: proc(engine_path: string, allocator := context.allocator) -> string {
	path, _ := filepath.join({engine_path, "templates"}, allocator)
	return path
}

// The Steam app of the s&box editor. Under Proton it starts the sbox-dev.exe of
// Steam's s&box install.
STEAM_EDITOR_APP_ID :: "2129370"

// The command that opens a project in an install's editor, or why there is none.
// A native install runs its sbox-dev; the Windows build runs its sbox-dev.exe on
// Windows; on macOS, under toolgun's Wine when it is in its prefix; elsewhere it
// starts through Steam and Proton. Wine and Proton see the host's files on drive Z:.
editor_command :: proc(engine: Engine, sbproj: string, host: runtime.Odin_OS_Type, wine: Wine, allocator := context.allocator) -> (command: []string, problem: string) {
	context.allocator = allocator
	program := editor_program(engine)
	if !is_windows_build(engine) || host == .Windows {
		return slice_of(program, "-project", sbproj), ""
	}
	if host == .Darwin {
		if !in_wine_prefix(wine, engine.path) {
			return nil, strings.concatenate({"s&box's Windows build runs on a Mac only in toolgun's Wine, from its Steam in ", wine.steam})
		}
		env := wine_environment(wine)
		command := make([dynamic]string, 0, len(env) + 5)
		append(&command, "env")
		append(&command, ..env)
		append(&command, wine.wine, wine_drive_path(wine, program), "-project", wine_path(sbproj))
		return command[:], ""
	}
	if !strings.contains(engine.path, "steamapps") {
		return nil, "a Windows build outside Steam cannot be started here; start it through Proton yourself"
	}
	return slice_of("steam", "-applaunch", STEAM_EDITOR_APP_ID, "-project", wine_path(sbproj)), ""
}

// The editor program of an install: sbox-dev, or sbox-dev.exe of the Windows build.
editor_program :: proc(engine: Engine, allocator := context.allocator) -> string {
	program, _ := filepath.join({engine.path, is_windows_build(engine) ? "sbox-dev.exe" : "sbox-dev"}, allocator)
	return program
}

@(private)
slice_of :: proc(parts: ..string) -> []string {
	list := make([]string, len(parts))
	copy(list, parts)
	return list
}
