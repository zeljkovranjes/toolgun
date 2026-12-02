#+build !windows
package adapters

import "base:runtime"
import "core:os"

import "../domain"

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
