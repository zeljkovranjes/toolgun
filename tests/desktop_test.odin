package tests

import "base:runtime"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"

import "../src/adapters"
import "../src/domain"
import "../src/usecases"
@(private = "file")
@(thread_local)
desktop_fake: struct {
	env_xdg:       string,
	env_xdg_cfg:   string,
	env_home:      string,
	env_appdata:   string,
	env_skip:      string,
	config_dir:    string,
	exe_path:      string,
	writes:        int,
	starts:        [dynamic][]string,
	runs:          [dynamic][]string,
	run_exit_code: int,
	run_error:     string,
	create_lnk:    string,
	real_write:    proc(path: string, data: []byte) -> bool,
}

@(private = "file")
desktop_fake_services :: proc(allocator: runtime.Allocator) -> usecases.Services {
	s := adapters.os_services()
	desktop_fake.writes = 0
	desktop_fake.starts = make([dynamic][]string, allocator)
	desktop_fake.runs = make([dynamic][]string, allocator)
	desktop_fake.run_exit_code = 0
	desktop_fake.run_error = ""
	desktop_fake.create_lnk = ""
	desktop_fake.real_write = s.files.write_file

	s.files.write_file = proc(path: string, data: []byte) -> bool {
		desktop_fake.writes += 1
		return desktop_fake.real_write(path, data)
	}
	s.env.get = proc(key: string, allocator: runtime.Allocator) -> (string, bool) {
		switch key {
		case "XDG_DATA_HOME":
			if desktop_fake.env_xdg != "" {
				return strings.clone(desktop_fake.env_xdg, allocator), true
			}
		case "XDG_CONFIG_HOME":
			if desktop_fake.env_xdg_cfg != "" {
				return strings.clone(desktop_fake.env_xdg_cfg, allocator), true
			}
		case "HOME":
			if desktop_fake.env_home != "" {
				return strings.clone(desktop_fake.env_home, allocator), true
			}
		case "APPDATA":
			if desktop_fake.env_appdata != "" {
				return strings.clone(desktop_fake.env_appdata, allocator), true
			}
		case "TOOLGUN_NO_DESKTOP":
			if desktop_fake.env_skip != "" {
				return strings.clone(desktop_fake.env_skip, allocator), true
			}
		}
		return "", false
	}
	s.env.config_directory = proc(allocator: runtime.Allocator) -> string {
		return strings.clone(desktop_fake.config_dir, allocator)
	}
	s.env.executable_path = proc(allocator: runtime.Allocator) -> string {
		return strings.clone(desktop_fake.exe_path, allocator)
	}
	s.processes.start = proc(command: []string, working_directory: string, env: []string) -> string {
		_ = working_directory
		_ = env
		cloned := make([]string, len(command), desktop_fake.starts.allocator)
		for arg, i in command {
			cloned[i] = strings.clone(arg, desktop_fake.starts.allocator)
		}
		append(&desktop_fake.starts, cloned)
		return ""
	}
	s.processes.run = proc(command: []string, working_directory: string, on_line: usecases.Line_Handler, progress: ^usecases.Progress) -> (int, string) {
		_ = working_directory
		_ = on_line
		_ = progress
		cloned := make([]string, len(command), desktop_fake.runs.allocator)
		for arg, i in command {
			cloned[i] = strings.clone(arg, desktop_fake.runs.allocator)
		}
		append(&desktop_fake.runs, cloned)
		if desktop_fake.run_error == "" && desktop_fake.run_exit_code == 0 && desktop_fake.create_lnk != "" {
			_ = desktop_fake.real_write(desktop_fake.create_lnk, {'L', 0, 0, 0})
		}
		return desktop_fake.run_exit_code, desktop_fake.run_error
	}
	return s
}

// Linux registration writes hicolor icons and toolgun.desktop, is idempotent on
// repeat runs, and updates when the executable path changes.
@(test)
desktop_linux_registers_icons_and_is_idempotent :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	root := temp_folder(t)
	defer os.remove_all(root)
	xdg := join(root, "xdg-data")
	xdg_cfg := join(root, "xdg-cfg")
	// Seed an existing mimeapps.list to verify unrelated entries are preserved.
	put_file(t, join(xdg_cfg, "mimeapps.list"), "[Default Applications]\nx-scheme-handler/foo=foo.desktop\n")

	desktop_fake = {
		env_xdg     = xdg,
		env_xdg_cfg = xdg_cfg,
		env_home    = join(root, "home"),
		exe_path    = "/opt/toolgun/v1/toolgun-gui",
	}
	s := desktop_fake_services(context.allocator)

	testing.expect(t, usecases.ensure_desktop_entry_for_os(s, .Linux))
	testing.expect_value(t, desktop_fake.writes, 7)
	testing.expect_value(t, len(desktop_fake.starts), 3)
	testing.expect_value(t, desktop_fake.starts[0][0], "update-desktop-database")
	testing.expect_value(t, desktop_fake.starts[1][0], "update-mime-database")
	testing.expect_value(t, desktop_fake.starts[2][0], "gtk-update-icon-cache")

	paths, ok := domain.linux_desktop_paths(xdg, xdg_cfg, "")
	testing.expect(t, ok)
	desktop_bytes, err := os.read_entire_file(paths.desktop_file, context.allocator)
	testing.expect_value(t, err, nil)
	desktop_text := string(desktop_bytes)
	testing.expect(t, strings.contains(desktop_text, "Exec=/opt/toolgun/v1/toolgun-gui %f\n"))
	testing.expect(t, strings.contains(desktop_text, "Icon=toolgun\n"))
	testing.expect(t, strings.contains(desktop_text, "StartupWMClass=toolgun\n"))
	testing.expect(t, strings.contains(desktop_text, "MimeType=application/x-sbox-project;\n"))
	testing.expect(t, strings.contains(desktop_text, "Name=toolgun\n"))
	testing.expect(t, strings.contains(desktop_text, "Comment=Toolkit for s&box developers\n"))
	testing.expect(t, strings.contains(desktop_text, "Categories=Development;Utility;\n"))
	testing.expect(t, strings.contains(desktop_text, "Keywords=toolgun;sbox;s&box;retarget;rig;\n"))

	open_bytes, open_err := os.read_entire_file(paths.open_desktop_file, context.allocator)
	testing.expect_value(t, open_err, nil)
	open_text := string(open_bytes)
	testing.expect(t, strings.contains(open_text, "Exec=/opt/toolgun/v1/toolgun project open %f\n"))
	testing.expect(t, strings.contains(open_text, "NoDisplay=true\n"))
	testing.expect(t, strings.contains(open_text, "MimeType=application/x-sbox-project;\n"))

	mime_bytes, mime_err := os.read_entire_file(paths.mime_xml, context.allocator)
	testing.expect_value(t, mime_err, nil)
	testing.expect(t, strings.contains(string(mime_bytes), `pattern="*.sbproj"`))

	mimeapps_bytes, ma_err := os.read_entire_file(paths.mimeapps_file, context.allocator)
	testing.expect_value(t, ma_err, nil)
	mimeapps_text := string(mimeapps_bytes)
	testing.expect(t, strings.contains(mimeapps_text, "x-scheme-handler/foo=foo.desktop\n"))
	testing.expect(t, strings.contains(mimeapps_text, "application/x-sbox-project=toolgun-open.desktop;\n"))

	svg_bytes, svg_err := os.read_entire_file(paths.icon_svg, context.allocator)
	testing.expect_value(t, svg_err, nil)
	testing.expect(t, strings.contains(string(svg_bytes), "<svg"))
	png64_bytes, err64 := os.read_entire_file(paths.icon_64, context.allocator)
	testing.expect_value(t, err64, nil)
	testing.expect(t, len(png64_bytes) > 8 && png64_bytes[1] == 'P' && png64_bytes[2] == 'N' && png64_bytes[3] == 'G')
	png256_bytes, err256 := os.read_entire_file(paths.icon_256, context.allocator)
	testing.expect_value(t, err256, nil)
	testing.expect(t, len(png256_bytes) > 8 && png256_bytes[1] == 'P' && png256_bytes[2] == 'N' && png256_bytes[3] == 'G')

	// Second call: already up to date -> zero writes, zero subprocesses.
	desktop_fake.writes = 0
	clear(&desktop_fake.starts)
	testing.expect(t, !usecases.ensure_desktop_entry_for_os(s, .Linux))
	testing.expect_value(t, desktop_fake.writes, 0)
	testing.expect_value(t, len(desktop_fake.starts), 0)

	// Only an absent opener needs repair. A failed write must not set a
	// default handler for a missing desktop file or refresh the caches.
	testing.expect_value(t, os.remove(paths.open_desktop_file), nil)
	broken := s
	broken.files.write_file = proc(path: string, data: []byte) -> bool {return false}
	testing.expect(t, !usecases.ensure_desktop_entry_for_os(broken, .Linux))
	testing.expect_value(t, len(desktop_fake.starts), 0)
	testing.expect(t, usecases.ensure_desktop_entry_for_os(s, .Linux))
	testing.expect_value(t, desktop_fake.writes, 1)
	testing.expect_value(t, len(desktop_fake.starts), 1)
	testing.expect_value(t, read_text(paths.open_desktop_file), open_text)
	testing.expect_value(t, domain.linux_desktop_exec_value("/opt/a\nb/toolgun"), `"/opt/a\nb/toolgun"`)

	// Moving the executable updates both Exec= lines with proper quoting.
	desktop_fake.exe_path = "/opt/my toolgun/v2/toolgun-gui"
	testing.expect(t, usecases.ensure_desktop_entry_for_os(s, .Linux))
	testing.expect(t, desktop_fake.writes > 0)
	updated_bytes, err2 := os.read_entire_file(paths.desktop_file, context.allocator)
	testing.expect_value(t, err2, nil)
	testing.expect(t, strings.contains(string(updated_bytes), "Exec=\"/opt/my toolgun/v2/toolgun-gui\" %f\n"))
	updated_open, err3 := os.read_entire_file(paths.open_desktop_file, context.allocator)
	testing.expect_value(t, err3, nil)
	testing.expect(t, strings.contains(string(updated_open), "Exec=\"/opt/my toolgun/v2/toolgun\" project open %f\n"))
}

// macOS registration creates ~/Applications/toolgun.app with Info.plist, a
// properly escaped executable launcher, a valid ICNS file and an idempotent
// .target stamp.
@(test)
desktop_macos_creates_app_bundle_and_is_idempotent :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	root := temp_folder(t)
	defer os.remove_all(root)

	desktop_fake = {
		env_home = root,
		exe_path = "/Users/o'neil/My Apps/toolgun-gui",
	}
	s := desktop_fake_services(context.allocator)

	testing.expect(t, usecases.ensure_desktop_entry_for_os(s, .Darwin))
	testing.expect_value(t, desktop_fake.writes, 4)

	paths, ok := domain.macos_bundle_paths(root)
	testing.expect(t, ok)

	plist_bytes, plist_err := os.read_entire_file(paths.info_plist, context.allocator)
	testing.expect_value(t, plist_err, nil)
	plist := string(plist_bytes)
	testing.expect(t, strings.contains(plist, "<string>dev.toolgun.gui</string>"))
	testing.expect(t, strings.contains(plist, "<string>toolgun-launcher</string>"))
	testing.expect(t, strings.contains(plist, "<string>toolgun</string>"))
	testing.expect(t, strings.contains(plist, "<key>NSHighResolutionCapable</key>"))
	testing.expect(t, strings.contains(plist, "<key>CFBundleDocumentTypes</key>"))
	testing.expect(t, strings.contains(plist, "<string>sbproj</string>"))

	launcher_bytes, launcher_err := os.read_entire_file(paths.launcher, context.allocator)
	testing.expect_value(t, launcher_err, nil)
	testing.expect_value(t, string(launcher_bytes), "#!/bin/sh\nexec '/Users/o'\\''neil/My Apps/toolgun-gui' \"$@\"\n")

	when ODIN_OS != .Windows {
		stat_entry, stat_ok := s.files.stat(paths.launcher, context.allocator)
		testing.expect(t, stat_ok)
		testing.expect(t, (stat_entry.mode & 0o111) != 0)
	}

	icns_bytes, icns_err := os.read_entire_file(paths.icon_icns, context.allocator)
	testing.expect_value(t, icns_err, nil)
	testing.expect(t, domain.icns_header_valid(icns_bytes))

	stamp_bytes, stamp_err := os.read_entire_file(paths.target_stamp, context.allocator)
	testing.expect_value(t, stamp_err, nil)
	testing.expect_value(t, string(stamp_bytes), "v2\n/Users/o'neil/My Apps/toolgun-gui\n")

	// Second call: idempotent -> zero writes.
	desktop_fake.writes = 0
	testing.expect(t, !usecases.ensure_desktop_entry_for_os(s, .Darwin))
	testing.expect_value(t, desktop_fake.writes, 0)

	// Path change updates launcher and stamp.
	desktop_fake.exe_path = "/Users/o'neil/v2/toolgun-gui"
	testing.expect(t, usecases.ensure_desktop_entry_for_os(s, .Darwin))
	stamp2, _ := os.read_entire_file(paths.target_stamp, context.allocator)
	testing.expect_value(t, string(stamp2), "v2\n/Users/o'neil/v2/toolgun-gui\n")
}

// Windows registration writes a valid ICO, invokes PowerShell with properly
// escaped single-quoted paths, records the stamp only on success, and is
// idempotent once created.
@(test)
desktop_windows_ico_powershell_and_idempotency :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	// Pure Windows path + PowerShell escaping with spaces and apostrophes.
	win_paths, win_ok := domain.windows_shortcut_paths("C:\\Users\\O'Neil\\AppData\\Roaming", "C:\\Users\\O'Neil\\AppData\\Roaming\\toolgun")
	testing.expect(t, win_ok)
	testing.expect_value(t, win_paths.shortcut_file, "C:\\Users\\O'Neil\\AppData\\Roaming\\Microsoft\\Windows\\Start Menu\\Programs\\toolgun.lnk")
	testing.expect_value(t, win_paths.icon_file, "C:\\Users\\O'Neil\\AppData\\Roaming\\toolgun\\toolgun.ico")
	testing.expect_value(t, win_paths.stamp_file, "C:\\Users\\O'Neil\\AppData\\Roaming\\toolgun\\shortcut.txt")
	exe := "C:\\Users\\O'Neil\\My Apps\\toolgun-gui.exe"
	cli := domain.desktop_cli_path(exe, .Windows)
	testing.expect_value(t, cli, "C:\\Users\\O'Neil\\My Apps\\toolgun.exe")
	workdir := domain.windows_parent_dir(exe)
	testing.expect_value(t, workdir, "C:\\Users\\O'Neil\\My Apps")
	cmd := domain.windows_shortcut_powershell_command(win_paths.shortcut_file, exe, cli, workdir, win_paths.icon_file)
	testing.expect_value(t, cmd[0], "powershell.exe")
	testing.expect_value(t, cmd[5], "-Command")
	testing.expect(t, strings.contains(cmd[6], "'C:\\Users\\O''Neil\\My Apps\\toolgun-gui.exe'"))
	testing.expect(t, strings.contains(cmd[6], "'C:\\Users\\O''Neil\\My Apps'"))
	testing.expect(t, strings.contains(cmd[6], "'C:\\Users\\O''Neil\\AppData\\Roaming\\toolgun\\toolgun.ico,0'"))
	testing.expect(t, strings.contains(cmd[6], "'Toolkit for s&box developers'"))
	testing.expect(t, strings.contains(cmd[6], "HKCU:\\Software\\Classes\\.sbproj"))
	testing.expect(t, strings.contains(cmd[6], "'\"C:\\Users\\O''Neil\\My Apps\\toolgun.exe\" project open \"%1\"'"))
	testing.expect(t, strings.contains(cmd[6], "'\"C:\\Users\\O''Neil\\My Apps\\toolgun-gui.exe\" \"%1\"'"))
	root := temp_folder(t)
	defer os.remove_all(root)
	appdata := join(root, "appdata")
	cfg := join(root, "config")
	paths, ok := domain.windows_shortcut_paths(appdata, cfg)
	testing.expect(t, ok)

	desktop_fake = {
		env_appdata = appdata,
		config_dir  = cfg,
		exe_path    = exe,
	}
	s := desktop_fake_services(context.allocator)

	// Failed PowerShell call does not write the stamp so the next launch retries.
	desktop_fake.run_exit_code = 1
	testing.expect(t, !usecases.ensure_desktop_entry_for_os(s, .Windows))
	testing.expect_value(t, len(desktop_fake.runs), 1)
	testing.expect_value(t, s.files.kind(paths.stamp_file), usecases.Entry_Kind.Missing)

	// Valid ICO header written to config dir.
	ico_bytes, ico_err := os.read_entire_file(paths.icon_file, context.allocator)
	testing.expect_value(t, ico_err, nil)
	testing.expect(t, domain.ico_header_valid(ico_bytes))

	// Successful PowerShell call writes .lnk and stamp.
	desktop_fake.run_exit_code = 0
	desktop_fake.create_lnk = paths.shortcut_file
	desktop_fake.writes = 0
	clear(&desktop_fake.runs)
	testing.expect(t, usecases.ensure_desktop_entry_for_os(s, .Windows))
	testing.expect_value(t, len(desktop_fake.runs), 1)
	testing.expect_value(t, s.files.kind(paths.shortcut_file), usecases.Entry_Kind.File)
	testing.expect_value(t, s.files.kind(paths.stamp_file), usecases.Entry_Kind.File)

	// Second call: stamp, .lnk and .ico all match -> zero writes, zero processes.
	desktop_fake.writes = 0
	clear(&desktop_fake.runs)
	testing.expect(t, !usecases.ensure_desktop_entry_for_os(s, .Windows))
	testing.expect_value(t, desktop_fake.writes, 0)
	testing.expect_value(t, len(desktop_fake.runs), 0)
}

// TOOLGUN_NO_DESKTOP=1 skips registration on all operating systems.
@(test)
desktop_env_opt_out_skips_registration :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	root := temp_folder(t)
	defer os.remove_all(root)

	desktop_fake = {
		env_xdg     = join(root, "xdg"),
		env_home    = root,
		env_appdata = join(root, "appdata"),
		env_skip    = "1",
		config_dir  = join(root, "cfg"),
		exe_path    = "/opt/toolgun/toolgun-gui",
	}
	s := desktop_fake_services(context.allocator)

	testing.expect(t, !usecases.ensure_desktop_entry_for_os(s, .Linux))
	testing.expect(t, !usecases.ensure_desktop_entry_for_os(s, .Darwin))
	testing.expect(t, !usecases.ensure_desktop_entry_for_os(s, .Windows))
	testing.expect_value(t, desktop_fake.writes, 0)
	testing.expect_value(t, len(desktop_fake.starts), 0)
	testing.expect_value(t, len(desktop_fake.runs), 0)
}
