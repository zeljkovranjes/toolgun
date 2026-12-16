// Pure formatting and path rules for registering toolgun in the OS application
// menu (Linux freedesktop .desktop, macOS .app bundle, Windows Start Menu .lnk).
package domain

import "base:runtime"
import "core:fmt"
import "core:strings"

DESKTOP_APP_NAME :: "toolgun"
DESKTOP_COMMENT :: "Toolkit for s&box developers"
DESKTOP_MACOS_BUNDLE_ID :: "dev.toolgun.gui"
SBPROJ_MIME_TYPE :: "application/x-sbox-project"
SBPROJ_OPEN_DESKTOP_ID :: "toolgun-open.desktop"
SBPROJ_WINDOWS_PROG_ID :: "toolgun.sbproj"

Linux_Desktop_Paths :: struct {
	data_dir:          string,
	applications_dir:  string,
	desktop_file:      string,
	open_desktop_file: string,
	mime_dir:          string,
	mime_packages_dir: string,
	mime_xml:          string,
	config_dir:        string,
	mimeapps_file:     string,
	hicolor_dir:       string,
	icon_svg_dir:      string,
	icon_svg:          string,
	icon_64_dir:       string,
	icon_64:           string,
	icon_256_dir:      string,
	icon_256:          string,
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

// Where toolgun's Linux desktop entries, MIME type, mimeapps.list and hicolor
// icons live. Uses XDG_DATA_HOME / XDG_CONFIG_HOME when set, else $HOME/.local/share
// and $HOME/.config.
linux_desktop_paths :: proc(xdg_data_home, xdg_config_home, home: string, allocator := context.allocator) -> (paths: Linux_Desktop_Paths, ok: bool) {
	h := strings.trim_right(home, "/")
	data := strings.trim_right(xdg_data_home, "/")
	if data == "" {
		if h == "" {
			return {}, false
		}
		data = fmt.aprintf("%s/.local/share", h, allocator = allocator)
	} else {
		data = strings.clone(data, allocator)
	}
	cfg := strings.trim_right(xdg_config_home, "/")
	if cfg == "" {
		if h != "" {
			cfg = fmt.aprintf("%s/.config", h, allocator = allocator)
		}
	} else {
		cfg = strings.clone(cfg, allocator)
	}
	apps := fmt.aprintf("%s/applications", data, allocator = allocator)
	mime := fmt.aprintf("%s/mime", data, allocator = allocator)
	mime_pkgs := fmt.aprintf("%s/packages", mime, allocator = allocator)
	hicolor := fmt.aprintf("%s/icons/hicolor", data, allocator = allocator)
	svg_dir := fmt.aprintf("%s/scalable/apps", hicolor, allocator = allocator)
	dir_64 := fmt.aprintf("%s/64x64/apps", hicolor, allocator = allocator)
	dir_256 := fmt.aprintf("%s/256x256/apps", hicolor, allocator = allocator)
	mimeapps := cfg != "" ? fmt.aprintf("%s/mimeapps.list", cfg, allocator = allocator) : ""
	return {
		data_dir          = data,
		applications_dir  = apps,
		desktop_file      = fmt.aprintf("%s/toolgun.desktop", apps, allocator = allocator),
		open_desktop_file = fmt.aprintf("%s/%s", apps, SBPROJ_OPEN_DESKTOP_ID, allocator = allocator),
		mime_dir          = mime,
		mime_packages_dir = mime_pkgs,
		mime_xml          = fmt.aprintf("%s/toolgun-sbproj.xml", mime_pkgs, allocator = allocator),
		config_dir        = cfg,
		mimeapps_file     = mimeapps,
		hicolor_dir       = hicolor,
		icon_svg_dir      = svg_dir,
		icon_svg          = fmt.aprintf("%s/toolgun.svg", svg_dir, allocator = allocator),
		icon_64_dir       = dir_64,
		icon_64           = fmt.aprintf("%s/toolgun.png", dir_64, allocator = allocator),
		icon_256_dir      = dir_256,
		icon_256          = fmt.aprintf("%s/toolgun.png", dir_256, allocator = allocator),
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
			case '\n':
				strings.write_string(&b, "\\n")
			case '\r':
				strings.write_string(&b, "\\r")
			case '\t':
				strings.write_string(&b, "\\t")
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

// The toolgun CLI executable beside a toolgun-gui executable, respecting the
// target OS's path separator and .exe suffix so cross-OS tests work on any host.
desktop_cli_path :: proc(gui_exe: string, target_os: runtime.Odin_OS_Type, allocator := context.allocator) -> string {
	last := strings.last_index_any(gui_exe, "\\/")
	base := last >= 0 ? gui_exe[last + 1:] : gui_exe
	lower := strings.to_lower(base, context.temp_allocator)
	if !strings.has_prefix(lower, "toolgun-gui") {
		return strings.clone(gui_exe, allocator)
	}
	name := target_os == .Windows ? "toolgun.exe" : "toolgun"
	dir := windows_parent_dir(gui_exe, context.temp_allocator)
	if dir == "" {
		return strings.clone(name, allocator)
	}
	sep := path_separator_for(gui_exe)
	return join_with_sep(dir, sep, name, allocator = allocator)
}

// The contents of toolgun.desktop for the given executable path.
linux_desktop_entry :: proc(exe_path: string, allocator := context.allocator) -> string {
	exec_val := linux_desktop_exec_value(exe_path, context.temp_allocator)
	return fmt.aprintf(
		"[Desktop Entry]\n"+
		"Type=Application\n"+
		"Name=%s\n"+
		"Comment=%s\n"+
		"Exec=%s %%f\n"+
		"Icon=toolgun\n"+
		"StartupWMClass=toolgun\n"+
		"Terminal=false\n"+
		"Categories=Development;Utility;\n"+
		"MimeType=%s;\n"+
		"Keywords=toolgun;sbox;s&box;retarget;rig;\n",
		DESKTOP_APP_NAME,
		DESKTOP_COMMENT,
		exec_val,
		SBPROJ_MIME_TYPE,
		allocator = allocator,
	)
}

// Hidden desktop entry for double-clicking a .sbproj file: opens the project in
// s&box through toolgun (with the hook on).
linux_open_desktop_entry :: proc(cli_exe_path: string, allocator := context.allocator) -> string {
	exec_val := linux_desktop_exec_value(cli_exe_path, context.temp_allocator)
	return fmt.aprintf(
		"[Desktop Entry]\n"+
		"Type=Application\n"+
		"Name=Open in s&box (toolgun)\n"+
		"Comment=Open an s&box project through toolgun\n"+
		"Exec=%s project open %%f\n"+
		"Icon=toolgun\n"+
		"Terminal=false\n"+
		"NoDisplay=true\n"+
		"MimeType=%s;\n",
		exec_val,
		SBPROJ_MIME_TYPE,
		allocator = allocator,
	)
}

// Shared-MIME-Info package declaring *.sbproj as application/x-sbox-project.
linux_sbproj_mime_xml :: proc() -> string {
	return `<?xml version="1.0" encoding="UTF-8"?>
<mime-info xmlns="http://www.freedesktop.org/standards/shared-mime-info">
  <mime-type type="application/x-sbox-project">
    <comment>s&amp;box Project</comment>
    <glob pattern="*.sbproj"/>
  </mime-type>
</mime-info>
`
}

// Sets mime_type=desktop_id; under [Default Applications] in a freedesktop
// mimeapps.list, preserving every other section and entry.
linux_mimeapps_set_default :: proc(existing, mime_type, desktop_id: string, allocator := context.allocator) -> (result: string, changed: bool) {
	wanted := fmt.tprintf("%s=%s;", mime_type, desktop_id)
	prefix := fmt.tprintf("%s=", mime_type)
	if strings.trim_space(existing) == "" {
		return fmt.aprintf("[Default Applications]\n%s\n", wanted, allocator = allocator), true
	}

	b := strings.builder_make(0, len(existing) + len(wanted) + 32, allocator)
	in_defaults := false
	saw_defaults := false
	written := false
	rest := existing
	for {
		line, ok := strings.split_lines_iterator(&rest)
		if !ok {
			break
		}
		trimmed := strings.trim_space(line)
		if strings.has_prefix(trimmed, "[") && strings.has_suffix(trimmed, "]") {
			if in_defaults && !written {
				strings.write_string(&b, wanted)
				strings.write_byte(&b, '\n')
				written = true
			}
			in_defaults = trimmed == "[Default Applications]"
			if in_defaults {
				saw_defaults = true
			}
			strings.write_string(&b, line)
			strings.write_byte(&b, '\n')
			continue
		}
		if in_defaults && strings.has_prefix(trimmed, prefix) {
			if !written {
				strings.write_string(&b, wanted)
				strings.write_byte(&b, '\n')
				written = true
			}
			continue
		}
		strings.write_string(&b, line)
		strings.write_byte(&b, '\n')
	}
	if in_defaults && !written {
		strings.write_string(&b, wanted)
		strings.write_byte(&b, '\n')
		written = true
	}
	if !saw_defaults {
		if strings.builder_len(b) > 0 && b.buf[strings.builder_len(b) - 1] != '\n' {
			strings.write_byte(&b, '\n')
		}
		strings.write_string(&b, "\n[Default Applications]\n")
		strings.write_string(&b, wanted)
		strings.write_byte(&b, '\n')
	}
	out := strings.to_string(b)
	return out, out != existing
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

// The Info.plist XML for ~/Applications/toolgun.app, including .sbproj document type.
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
	<key>CFBundleDocumentTypes</key>
	<array>
		<dict>
			<key>CFBundleTypeName</key>
			<string>s&amp;box Project</string>
			<key>CFBundleTypeRole</key>
			<string>Editor</string>
			<key>CFBundleTypeIconFile</key>
			<string>toolgun</string>
			<key>CFBundleTypeExtensions</key>
			<array>
				<string>sbproj</string>
			</array>
		</dict>
	</array>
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
// launches skip all writes when the executable paths and format have not changed.
desktop_target_stamp :: proc(exe_path: string, cli_path := "", allocator := context.allocator) -> string {
	if cli_path != "" {
		return fmt.aprintf("v2\n%s\n%s\n", exe_path, cli_path, allocator = allocator)
	}
	return fmt.aprintf("v2\n%s\n", exe_path, allocator = allocator)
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
// Menu .lnk shortcut via WScript.Shell and associates .sbproj files under HKCU
// so double-clicking a project opens it through toolgun.
windows_shortcut_powershell_command :: proc(shortcut_file, exe_path, cli_exe_path, working_dir, icon_file: string, allocator := context.allocator) -> []string {
	q_lnk := powershell_single_quote(shortcut_file, context.temp_allocator)
	q_exe := powershell_single_quote(exe_path, context.temp_allocator)
	q_dir := powershell_single_quote(working_dir, context.temp_allocator)
	icon_loc := fmt.tprintf("%s,0", icon_file)
	q_icon := powershell_single_quote(icon_loc, context.temp_allocator)
	q_desc := powershell_single_quote(DESKTOP_COMMENT, context.temp_allocator)
	open_cmd := fmt.tprintf("\"%s\" project open \"%%1\"", cli_exe_path)
	q_open_cmd := powershell_single_quote(open_cmd, context.temp_allocator)
	gui_cmd := fmt.tprintf("\"%s\" \"%%1\"", exe_path)
	q_gui_cmd := powershell_single_quote(gui_cmd, context.temp_allocator)
	script := fmt.aprintf(
		"$ws = New-Object -ComObject WScript.Shell; "+
		"$s = $ws.CreateShortcut(%s); "+
		"$s.TargetPath = %s; "+
		"$s.WorkingDirectory = %s; "+
		"$s.IconLocation = %s; "+
		"$s.Description = %s; "+
		"$s.Save(); "+
		"New-Item -Path 'HKCU:\\Software\\Classes\\.sbproj' -Force | Out-Null; "+
		"Set-ItemProperty -Path 'HKCU:\\Software\\Classes\\.sbproj' -Name '(Default)' -Value '%s'; "+
		"New-Item -Path 'HKCU:\\Software\\Classes\\%s' -Force | Out-Null; "+
		"Set-ItemProperty -Path 'HKCU:\\Software\\Classes\\%s' -Name '(Default)' -Value 's&box Project'; "+
		"New-Item -Path 'HKCU:\\Software\\Classes\\%s\\DefaultIcon' -Force | Out-Null; "+
		"Set-ItemProperty -Path 'HKCU:\\Software\\Classes\\%s\\DefaultIcon' -Name '(Default)' -Value %s; "+
		"New-Item -Path 'HKCU:\\Software\\Classes\\%s\\shell\\open\\command' -Force | Out-Null; "+
		"Set-ItemProperty -Path 'HKCU:\\Software\\Classes\\%s\\shell\\open\\command' -Name '(Default)' -Value %s; "+
		"New-Item -Path 'HKCU:\\Software\\Classes\\%s\\shell\\toolgun' -Force | Out-Null; "+
		"Set-ItemProperty -Path 'HKCU:\\Software\\Classes\\%s\\shell\\toolgun' -Name '(Default)' -Value 'Open in toolgun'; "+
		"New-Item -Path 'HKCU:\\Software\\Classes\\%s\\shell\\toolgun\\command' -Force | Out-Null; "+
		"Set-ItemProperty -Path 'HKCU:\\Software\\Classes\\%s\\shell\\toolgun\\command' -Name '(Default)' -Value %s",
		q_lnk,
		q_exe,
		q_dir,
		q_icon,
		q_desc,
		SBPROJ_WINDOWS_PROG_ID,
		SBPROJ_WINDOWS_PROG_ID,
		SBPROJ_WINDOWS_PROG_ID,
		SBPROJ_WINDOWS_PROG_ID,
		SBPROJ_WINDOWS_PROG_ID,
		q_icon,
		SBPROJ_WINDOWS_PROG_ID,
		SBPROJ_WINDOWS_PROG_ID,
		q_open_cmd,
		SBPROJ_WINDOWS_PROG_ID,
		SBPROJ_WINDOWS_PROG_ID,
		SBPROJ_WINDOWS_PROG_ID,
		SBPROJ_WINDOWS_PROG_ID,
		q_gui_cmd,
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
