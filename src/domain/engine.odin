package domain

import "core:path/filepath"

// s&box's Steam app and the folder Steam installs it to.
STEAM_APP_ID :: "590830"
STEAM_INSTALL_DIR :: "sbox"

// The environment variable the launcher sets to the install it ran from.
ENGINE_VARIABLE :: "FACEPUNCH_ENGINE"

// The game executables that mark a folder as an install. Steam's install on
// Linux is the Windows build, run under Proton.
ENGINE_EXECUTABLES :: [?]string{"sbox", "sbox.exe"}

Engine_Source :: enum {
	Flag,
	Environment,
	Steam,
}

// An s&box install: the folder holding its game executable.
Engine :: struct {
	path:       string,
	source:     Engine_Source,
	executable: string,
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
	case .Environment:
		return ENGINE_VARIABLE
	case .Steam:
		return "Steam"
	}
	return ""
}

is_windows_build :: proc(engine: Engine) -> bool {
	return engine.executable == "sbox.exe"
}

// sbox-cli, the engine's MCP bridge, which ships with every install.
engine_cli_path :: proc(engine: Engine, allocator := context.allocator) -> string {
	name := is_windows_build(engine) ? "sbox-cli.exe" : "sbox-cli"
	path, _ := filepath.join({engine.path, "bin", "managed", name}, allocator)
	return path
}

engine_templates_path :: proc(engine_path: string, allocator := context.allocator) -> string {
	path, _ := filepath.join({engine_path, "templates"}, allocator)
	return path
}
