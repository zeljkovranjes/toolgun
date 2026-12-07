// Pure formatting and path rules for registering toolgun in the OS application
// menu (Linux freedesktop .desktop, macOS .app bundle, Windows Start Menu .lnk).
package domain

import "base:runtime"
import "core:fmt"
import "core:strings"

DESKTOP_APP_NAME :: "toolgun"
DESKTOP_COMMENT :: "Toolkit for s&box developers"
DESKTOP_MACOS_BUNDLE_ID :: "dev.toolgun.gui"

Linux_Desktop_Paths :: struct {
	data_dir:         string,
	applications_dir: string,
	desktop_file:     string,
	hicolor_dir:      string,
	icon_svg_dir:     string,
	icon_svg:         string,
	icon_64_dir:      string,
	icon_64:          string,
	icon_256_dir:     string,
	icon_256:         string,
}

Macos_Bundle_Paths :: struct {
	bundle_dir:    string,
	contents_dir:  string,
	macos_dir:     string,
	resources_dir: string,
	info_plist:    string,
	launcher:      string,
	icon_icns:     string,
	target_stamp:  string,
}

Windows_Shortcut_Paths :: struct {
	programs_dir:  string,
	shortcut_file: string,
	icon_file:     string,
	stamp_file:    string,
}

// Where toolgun's Linux desktop entry and hicolor icons live. Uses XDG_DATA_HOME
// when set, else $HOME/.local/share.
linux_desktop_paths :: proc(xdg_data_home, home: string, allocator := context.allocator) -> (paths: Linux_Desktop_Paths, ok: bool) {
	data := strings.trim_right(xdg_data_home, "/")
	if data == "" {
		h := strings.trim_right(home, "/")
		if h == "" {
			return {}, false
		}
		data = fmt.aprintf("%s/.local/share", h, allocator = allocator)
	} else {
		data = strings.clone(data, allocator)
	}
	apps := fmt.aprintf("%s/applications", data, allocator = allocator)
	hicolor := fmt.aprintf("%s/icons/hicolor", data, allocator = allocator)
	svg_dir := fmt.aprintf("%s/scalable/apps", hicolor, allocator = allocator)
	dir_64 := fmt.aprintf("%s/64x64/apps", hicolor, allocator = allocator)
	dir_256 := fmt.aprintf("%s/256x256/apps", hicolor, allocator = allocator)
	return {
		data_dir         = data,
		applications_dir = apps,
		desktop_file     = fmt.aprintf("%s/toolgun.desktop", apps, allocator = allocator),
		hicolor_dir      = hicolor,
		icon_svg_dir     = svg_dir,
		icon_svg         = fmt.aprintf("%s/toolgun.svg", svg_dir, allocator = allocator),
		icon_64_dir      = dir_64,
		icon_64          = fmt.aprintf("%s/toolgun.png", dir_64, allocator = allocator),
		icon_256_dir     = dir_256,
		icon_256         = fmt.aprintf("%s/toolgun.png", dir_256, allocator = allocator),
	}, true
}

// Formats an executable path for a freedesktop Desktop Entry Exec= key.
// Quotes paths containing spaces or reserved characters, escapes characters
// special to both Exec quoting and desktop-entry string unescaping, and doubles
// '%' field-code prefixes.
linux_desktop_exec_value :: proc(exe_path: string, allocator := context.allocator) -> string {
	needs_quote := false
	for r in exe_path {
		switch r {
		case ' ', '\t', '\n', '\r', '"', '\'', '\\', '>', '<', '~', '|', '&', ';', '$', '*', '?', '#', '(', ')', '`':
			needs_quote = true
		}
		if needs_quote {
			break
		}
	}
	b := strings.builder_make(0, len(exe_path) + 8, allocator)
	if needs_quote {
		strings.write_byte(&b, '"')
	}
	for r in exe_path {
		if r == '%' {
			strings.write_string(&b, "%%")
			continue
		}
		if needs_quote {
			switch r {
			case '\\':
				strings.write_string(&b, "\\\\\\\\")
			case '"', '$', '`':
				strings.write_string(&b, "\\\\")
				strings.write_rune(&b, r)
			case:
				strings.write_rune(&b, r)
			}
		} else {
			strings.write_rune(&b, r)
		}
	}
	if needs_quote {
		strings.write_byte(&b, '"')
	}
	return strings.to_string(b)
}

// The contents of toolgun.desktop for the given executable path.
linux_desktop_entry :: proc(exe_path: string, allocator := context.allocator) -> string {
	exec_val := linux_desktop_exec_value(exe_path, context.temp_allocator)
	return fmt.aprintf(
		"[Desktop Entry]\n"+
		"Type=Application\n"+
		"Name=%s\n"+
		"Comment=%s\n"+
		"Exec=%s\n"+
		"Icon=toolgun\n"+
		"StartupWMClass=toolgun\n"+
		"Terminal=false\n"+
		"Categories=Development;Utility;\n"+
		"Keywords=toolgun;sbox;s&box;retarget;rig;\n",
		DESKTOP_APP_NAME,
		DESKTOP_COMMENT,
		exec_val,
		allocator = allocator,
	)
}

// Where toolgun's macOS launcher .app bundle lives under ~/Applications.
macos_bundle_paths :: proc(home: string, allocator := context.allocator) -> (paths: Macos_Bundle_Paths, ok: bool) {
	h := strings.trim_right(home, "/")
	if h == "" {
		return {}, false
	}
	bundle := fmt.aprintf("%s/Applications/toolgun.app", h, allocator = allocator)
	contents := fmt.aprintf("%s/Contents", bundle, allocator = allocator)
	macos := fmt.aprintf("%s/MacOS", contents, allocator = allocator)
	resources := fmt.aprintf("%s/Resources", contents, allocator = allocator)
	return {
		bundle_dir    = bundle,
		contents_dir  = contents,
		macos_dir     = macos,
		resources_dir = resources,
		info_plist    = fmt.aprintf("%s/Info.plist", contents, allocator = allocator),
		launcher      = fmt.aprintf("%s/toolgun-launcher", macos, allocator = allocator),
		icon_icns     = fmt.aprintf("%s/toolgun.icns", resources, allocator = allocator),
		target_stamp  = fmt.aprintf("%s/.target", resources, allocator = allocator),
	}, true
}

// The Info.plist XML for ~/Applications/toolgun.app.
macos_info_plist :: proc() -> string {
	return `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleName</key>
	<string>toolgun</string>
	<key>CFBundleDisplayName</key>
	<string>toolgun</string>
	<key>CFBundleIdentifier</key>
	<string>dev.toolgun.gui</string>
	<key>CFBundleExecutable</key>
	<string>toolgun-launcher</string>
	<key>CFBundleIconFile</key>
	<string>toolgun</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>NSHighResolutionCapable</key>
	<true/>
</dict>
</plist>
`
}

// The shell wrapper inside toolgun.app/Contents/MacOS/toolgun-launcher that
// execs the real toolgun-gui binary beside its bundled libSDL3.
macos_launcher_script :: proc(exe_path: string, allocator := context.allocator) -> string {
	b := strings.builder_make(0, len(exe_path) + 32, allocator)
	strings.write_string(&b, "#!/bin/sh\nexec '")
	for r in exe_path {
		if r == '\'' {
			strings.write_string(&b, "'\\''")
		} else {
			strings.write_rune(&b, r)
		}
	}
	strings.write_string(&b, "' \"$@\"\n")
	return strings.to_string(b)
}

// Stamp content recorded beside a macOS bundle or Windows shortcut so repeat
// launches skip all writes when the executable path has not changed.
desktop_target_stamp :: proc(exe_path: string, allocator := context.allocator) -> string {
	return fmt.aprintf("%s\n", exe_path, allocator = allocator)
}

@(private = "file")
path_separator_for :: proc(base: string) -> string {
	if strings.contains_rune(base, '\\') || !strings.contains_rune(base, '/') {
		return "\\"
	}
	return "/"
}

@(private = "file")
join_with_sep :: proc(base: string, sep: string, parts: ..string, allocator := context.allocator) -> string {
	b := strings.builder_make(0, len(base) + 64, allocator)
	strings.write_string(&b, strings.trim_right(base, "/\\"))
	for part in parts {
		strings.write_string(&b, sep)
		strings.write_string(&b, part)
	}
	return strings.to_string(b)
}

// Where toolgun's Windows Start Menu shortcut, icon and stamp live.
windows_shortcut_paths :: proc(appdata, config_dir: string, allocator := context.allocator) -> (paths: Windows_Shortcut_Paths, ok: bool) {
	if appdata == "" || config_dir == "" {
		return {}, false
	}
	app_sep := path_separator_for(appdata)
	cfg_sep := path_separator_for(config_dir)
	programs := join_with_sep(appdata, app_sep, "Microsoft", "Windows", "Start Menu", "Programs", allocator = allocator)
	return {
		programs_dir  = programs,
		shortcut_file = join_with_sep(programs, app_sep, "toolgun.lnk", allocator = allocator),
		icon_file     = join_with_sep(config_dir, cfg_sep, "toolgun.ico", allocator = allocator),
		stamp_file    = join_with_sep(config_dir, cfg_sep, "shortcut.txt", allocator = allocator),
	}, true
}

// The parent directory of a Windows (or POSIX) executable path, for a shortcut's
// WorkingDirectory.
windows_parent_dir :: proc(exe_path: string, allocator := context.allocator) -> string {
	last := strings.last_index_any(exe_path, "\\/")
	if last < 0 {
		return ""
	}
	if last == 2 && exe_path[1] == ':' {
		return strings.clone(exe_path[:3], allocator)
	}
	if last == 0 {
		return strings.clone(exe_path[:1], allocator)
	}
	return strings.clone(exe_path[:last], allocator)
}

// Escapes a value for a PowerShell single-quoted string literal ('...').
powershell_single_quote :: proc(value: string, allocator := context.allocator) -> string {
	b := strings.builder_make(0, len(value) + 4, allocator)
	strings.write_byte(&b, '\'')
	for r in value {
		if r == '\'' {
			strings.write_string(&b, "''")
		} else {
			strings.write_rune(&b, r)
		}
	}
	strings.write_byte(&b, '\'')
	return strings.to_string(b)
}

// Builds the PowerShell command that creates or updates toolgun's Windows Start
// Menu .lnk shortcut via WScript.Shell.
windows_shortcut_powershell_command :: proc(shortcut_file, exe_path, working_dir, icon_file: string, allocator := context.allocator) -> []string {
	q_lnk := powershell_single_quote(shortcut_file, context.temp_allocator)
	q_exe := powershell_single_quote(exe_path, context.temp_allocator)
	q_dir := powershell_single_quote(working_dir, context.temp_allocator)
	icon_loc := fmt.tprintf("%s,0", icon_file)
	q_icon := powershell_single_quote(icon_loc, context.temp_allocator)
	q_desc := powershell_single_quote(DESKTOP_COMMENT, context.temp_allocator)
	script := fmt.aprintf(
		"$ws = New-Object -ComObject WScript.Shell; "+
		"$s = $ws.CreateShortcut(%s); "+
		"$s.TargetPath = %s; "+
		"$s.WorkingDirectory = %s; "+
		"$s.IconLocation = %s; "+
		"$s.Description = %s; "+
		"$s.Save()",
		q_lnk,
		q_exe,
		q_dir,
		q_icon,
		q_desc,
		allocator = allocator,
	)
	cmd := make([]string, 7, allocator)
	cmd[0] = "powershell.exe"
	cmd[1] = "-NoProfile"
	cmd[2] = "-NonInteractive"
	cmd[3] = "-WindowStyle"
	cmd[4] = "Hidden"
	cmd[5] = "-Command"
	cmd[6] = script
	return cmd
}

// Sanity check for embedded Windows .ico bytes (ICONDIR header: reserved=0, type=1, count>=1).
ico_header_valid :: proc(data: []byte) -> bool {
	if len(data) < 6 {
		return false
	}
	return data[0] == 0 && data[1] == 0 && data[2] == 1 && data[3] == 0 && (data[4] != 0 || data[5] != 0)
}

// Sanity check for embedded macOS .icns bytes ('icns' magic + matching big-endian size).
icns_header_valid :: proc(data: []byte) -> bool {
	if len(data) < 8 {
		return false
	}
	if data[0] != 'i' || data[1] != 'c' || data[2] != 'n' || data[3] != 's' {
		return false
	}
	size := (u32(data[4]) << 24) | (u32(data[5]) << 16) | (u32(data[6]) << 8) | u32(data[7])
	return int(size) == len(data)
}

// Keep runtime import referenced on all targets if unused elsewhere.
_ :: runtime.Odin_OS_Type
