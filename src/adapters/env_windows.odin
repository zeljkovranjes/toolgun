package adapters

import "base:runtime"
import "core:fmt"
import "core:os"
import win "core:sys/windows"

// A user variable as saved in HKCU\Environment, which a shell started before
// the launcher set it does not see.
@(private)
get_saved_env :: proc(key: string, allocator: runtime.Allocator) -> (value: string, found: bool) {
	return read_registry(win.HKEY_CURRENT_USER, "Environment", key, allocator)
}

// Steam's folder as Steam records it, then its default folder.
@(private)
steam_roots :: proc(allocator: runtime.Allocator) -> []string {
	roots := make([dynamic]string, allocator)
	if path, ok := read_registry(win.HKEY_CURRENT_USER, `Software\Valve\Steam`, "SteamPath", allocator); ok {
		append(&roots, path)
	}
	if path, ok := read_registry(win.HKEY_LOCAL_MACHINE, `SOFTWARE\WOW6432Node\Valve\Steam`, "InstallPath", allocator); ok {
		append(&roots, path)
	}
	program_files, ok := os.lookup_env("ProgramFiles(x86)", context.temp_allocator)
	if !ok {
		program_files = `C:\Program Files (x86)`
	}
	append(&roots, join_path(allocator, program_files, "Steam"))
	return roots[:]
}

// Every drive, and the home folder.
@(private)
search_roots :: proc(allocator: runtime.Allocator) -> []string {
	roots := make([dynamic]string, allocator)
	for letter in 'A' ..= 'Z' {
		if drive := fmt.tprintf("%c:\\", letter); os.is_dir(drive) {
			append(&roots, fmt.aprintf("%c:\\", letter, allocator = allocator))
		}
	}
	if home := home_directory(allocator); home != "" {
		append(&roots, home)
	}
	return roots[:]
}

@(private)
join_path :: proc(allocator: runtime.Allocator, parts: ..string) -> string {
	path, _ := os.join_path(parts, allocator)
	return path
}

// Whether someone is signed in to the Steam client, by the ActiveUser Steam
// keeps in the registry (0 at its sign-in window). known is false when Steam
// has not set it.
@(private)
steam_signed_in :: proc() -> (signed_in, known: bool) {
	value: win.DWORD
	size := win.DWORD(size_of(value))
	status := win.RegGetValueW(win.HKEY_CURRENT_USER, win.utf8_to_wstring(`Software\Valve\Steam\ActiveProcess`), win.utf8_to_wstring("ActiveUser"), win.RRF_RT_REG_DWORD, nil, &value, &size)
	if status != 0 {
		return false, false
	}
	return value != 0, true
}

@(private = "file")
read_registry :: proc(root: win.HKEY, key, name: string, allocator: runtime.Allocator) -> (value: string, found: bool) {
	buffer: [1024]u16
	size := win.DWORD(size_of(buffer))
	status := win.RegGetValueW(root, win.utf8_to_wstring(key), win.utf8_to_wstring(name), win.RRF_RT_REG_SZ | win.RRF_RT_REG_EXPAND_SZ, nil, raw_data(buffer[:]), &size)
	if status != 0 {
		return "", false
	}
	text, err := win.wstring_to_utf8(win.wstring(raw_data(buffer[:])), -1, allocator)
	return text, err == nil && text != ""
}
