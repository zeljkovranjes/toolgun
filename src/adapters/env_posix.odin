#+build !windows
package adapters

import "base:runtime"
import "core:os"
import "core:strings"

import "../domain"

// Whether someone is signed in to the Steam client, by the ActiveUser Steam
// keeps in its registry.vdf (0 at its sign-in window). known is false when
// there is no such file.
@(private)
steam_signed_in :: proc() -> (signed_in, known: bool) {
	home := home_directory(context.temp_allocator)
	if home == "" {
		return false, false
	}
	when ODIN_OS == .Darwin {
		files := [?]string{join_path(context.temp_allocator, home, "Library", "Application Support", "Steam", "registry.vdf")}
	} else {
		files := [?]string{join_path(context.temp_allocator, home, ".steam", "registry.vdf"), join_path(context.temp_allocator, home, ".var", "app", "com.valvesoftware.Steam", ".steam", "registry.vdf")}
	}
	for file in files {
		data, err := os.read_entire_file(file, context.temp_allocator)
		if err != nil {
			continue
		}
		text := string(data)
		at := strings.index(text, `"ActiveUser"`)
		if at < 0 {
			continue
		}
		rest := text[at + len(`"ActiveUser"`):]
		open := strings.index_byte(rest, '"')
		if open < 0 {
			continue
		}
		rest = rest[open + 1:]
		close := strings.index_byte(rest, '"')
		if close < 0 {
			continue
		}
		value := rest[:close]
		return value != "" && value != "0", true
	}
	return false, false
}

// Only Windows keeps user variables apart from the environment.
@(private)
get_saved_env :: proc(key: string, allocator: runtime.Allocator) -> (value: string, found: bool) {
	return "", false
}

@(private)
steam_roots :: proc(allocator: runtime.Allocator) -> []string {
	home := home_directory(context.temp_allocator)
	if home == "" {
		return nil
	}
	roots := make([dynamic]string, allocator)
	when ODIN_OS == .Darwin {
		append(&roots, join_path(allocator, home, "Library", "Application Support", "Steam"))
		if wine := wine_steam_root(allocator); wine != "" {
			append(&roots, wine)
		}
	} else {
		if data, ok := os.lookup_env("XDG_DATA_HOME", context.temp_allocator); ok && data != "" {
			append(&roots, join_path(allocator, data, "Steam"))
		}
		append(&roots, join_path(allocator, home, ".local", "share", "Steam"))
		// Also where Steam under FreeBSD's Linux emulation keeps it.
		append(&roots, join_path(allocator, home, ".steam", "steam"))
		append(&roots, join_path(allocator, home, ".var", "app", "com.valvesoftware.Steam", ".local", "share", "Steam"))
		append(&roots, join_path(allocator, home, "snap", "steam", "common", ".local", "share", "Steam"))
	}
	return roots[:]
}

// Windows Steam in toolgun's Wine, where s&box runs on a Mac.
@(private = "file")
wine_steam_root :: proc(allocator: runtime.Allocator) -> string {
	config, err := os.user_config_dir(context.temp_allocator)
	if err != nil {
		return ""
	}
	return domain.wine_layout(join_path(context.temp_allocator, config, "toolgun", domain.WINE_FOLDER), allocator).steam
}

@(private)
search_roots :: proc(allocator: runtime.Allocator) -> []string {
	roots := make([dynamic]string, allocator)
	if home := home_directory(allocator); home != "" {
		append(&roots, home)
	}
	when ODIN_OS == .Darwin {
		append(&roots, "/Applications", "/Volumes")
	} else {
		append(&roots, "/opt", "/mnt", "/media", "/run/media")
	}
	return roots[:]
}

@(private)
join_path :: proc(allocator: runtime.Allocator, parts: ..string) -> string {
	path, _ := os.join_path(parts, allocator)
	return path
}
