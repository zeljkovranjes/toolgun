// Registers toolgun in the OS application / Start menu with its icon on startup.
// Fast and idempotent: when the shortcut and icons already match the running
// executable, it does no writes and spawns no processes.
package usecases

import "base:runtime"

import "../domain"

@(private = "file")
DESKTOP_ICON_SVG :: #load("../../assets/toolgun.svg")
@(private = "file")
DESKTOP_ICON_64 :: #load("../../assets/toolgun-64.png")
@(private = "file")
DESKTOP_ICON_256 :: #load("../../assets/toolgun-256.png")
@(private = "file")
DESKTOP_ICON_ICO :: #load("../../assets/toolgun.ico")
@(private = "file")
DESKTOP_ICON_ICNS :: #load("../../assets/toolgun.icns")

// Ensures toolgun is registered in the host OS's Start Menu / Applications menu
// with its icon. Returns true when files were created or updated.
ensure_desktop_entry :: proc(s: Services) -> (updated: bool) {
	return ensure_desktop_entry_for_os(s, ODIN_OS)
}

// Target-parameterized entry point so all three OS flows are unit-tested on any host.
ensure_desktop_entry_for_os :: proc(s: Services, target_os: runtime.Odin_OS_Type) -> (updated: bool) {
	if s.env.get != nil {
		if skip, ok := s.env.get("TOOLGUN_NO_DESKTOP", context.temp_allocator); ok && skip != "" && skip != "0" {
			return false
		}
	}
	if s.env.executable_path == nil || s.files.kind == nil || s.files.read_file == nil || s.files.write_file == nil || s.files.make_directory == nil {
		return false
	}
	exe := s.env.executable_path(context.temp_allocator)
	if exe == "" {
		return false
	}
	#partial switch target_os {
	case .Linux:
		return ensure_linux_desktop(s, exe)
	case .Darwin:
		return ensure_macos_bundle(s, exe)
	case .Windows:
		return ensure_windows_shortcut(s, exe)
	}
	return false
}

@(private = "file")
ensure_linux_desktop :: proc(s: Services, exe: string) -> bool {
	xdg_data, _ := s.env.get("XDG_DATA_HOME", context.temp_allocator)
	xdg_cfg, _ := s.env.get("XDG_CONFIG_HOME", context.temp_allocator)
	home, _ := s.env.get("HOME", context.temp_allocator)
	paths, ok := domain.linux_desktop_paths(xdg_data, xdg_cfg, home, context.temp_allocator)
	if !ok {
		return false
	}
	cli_exe := domain.desktop_cli_path(exe, .Linux, context.temp_allocator)
	want_desktop := domain.linux_desktop_entry(exe, context.temp_allocator)
	want_open := domain.linux_open_desktop_entry(cli_exe, context.temp_allocator)
	want_mime := domain.linux_sbproj_mime_xml()

	mimeapps_existing := ""
	if paths.mimeapps_file != "" {
		if raw, read_ok := s.files.read_file(paths.mimeapps_file, context.temp_allocator); read_ok {
			mimeapps_existing = string(raw)
		}
	}
	want_mimeapps, mimeapps_changed := "", false
	if paths.mimeapps_file != "" {
		want_mimeapps, mimeapps_changed = domain.linux_mimeapps_set_default(mimeapps_existing, domain.SBPROJ_MIME_TYPE, domain.SBPROJ_OPEN_DESKTOP_ID, context.temp_allocator)
	}

	desktop_ok := false
	if existing, read_ok := s.files.read_file(paths.desktop_file, context.temp_allocator); read_ok && string(existing) == want_desktop {
		desktop_ok = true
	}
	open_ok := false
	if existing, read_ok := s.files.read_file(paths.open_desktop_file, context.temp_allocator); read_ok && string(existing) == want_open {
		open_ok = true
	}
	mime_ok := false
	if existing, read_ok := s.files.read_file(paths.mime_xml, context.temp_allocator); read_ok && string(existing) == want_mime {
		mime_ok = true
	}
	icons_ok := s.files.kind(paths.icon_svg) == .File && s.files.kind(paths.icon_64) == .File && s.files.kind(paths.icon_256) == .File
	if desktop_ok && open_ok && mime_ok && icons_ok && !mimeapps_changed {
		return false
	}

	if !icons_ok {
		s.files.make_directory(paths.icon_svg_dir) or_return
		s.files.make_directory(paths.icon_64_dir) or_return
		s.files.make_directory(paths.icon_256_dir) or_return
		s.files.write_file(paths.icon_svg, DESKTOP_ICON_SVG) or_return
		s.files.write_file(paths.icon_64, DESKTOP_ICON_64) or_return
		s.files.write_file(paths.icon_256, DESKTOP_ICON_256) or_return
	}
	if !desktop_ok || !open_ok {
		s.files.make_directory(paths.applications_dir) or_return
		if !desktop_ok {
			s.files.write_file(paths.desktop_file, transmute([]byte)want_desktop) or_return
		}
		if !open_ok {
			s.files.write_file(paths.open_desktop_file, transmute([]byte)want_open) or_return
		}
	}
	if !mime_ok {
		s.files.make_directory(paths.mime_packages_dir) or_return
		s.files.write_file(paths.mime_xml, transmute([]byte)want_mime) or_return
	}
	if mimeapps_changed {
		s.files.make_directory(paths.config_dir) or_return
		s.files.write_file(paths.mimeapps_file, transmute([]byte)want_mimeapps) or_return
	}
	if s.processes.start != nil {
		if !desktop_ok || !open_ok {
			_ = s.processes.start({"update-desktop-database", paths.applications_dir}, "", nil)
		}
		if !mime_ok {
			_ = s.processes.start({"update-mime-database", paths.mime_dir}, "", nil)
		}
		if !icons_ok {
			_ = s.processes.start({"gtk-update-icon-cache", "-q", "-t", "-f", paths.hicolor_dir}, "", nil)
		}
	}
	return true
}

@(private = "file")
ensure_macos_bundle :: proc(s: Services, exe: string) -> bool {
	home, _ := s.env.get("HOME", context.temp_allocator)
	paths, ok := domain.macos_bundle_paths(home, context.temp_allocator)
	if !ok {
		return false
	}
	want_stamp := domain.desktop_target_stamp(exe, "", context.temp_allocator)
	if existing, read_ok := s.files.read_file(paths.target_stamp, context.temp_allocator); read_ok && string(existing) == want_stamp {
		if s.files.kind(paths.info_plist) == .File && s.files.kind(paths.launcher) == .File && s.files.kind(paths.icon_icns) == .File {
			return false
		}
	}
	if !s.files.make_directory(paths.macos_dir) || !s.files.make_directory(paths.resources_dir) {
		return false
	}
	plist := domain.macos_info_plist()
	launcher := domain.macos_launcher_script(exe, context.temp_allocator)
	if !s.files.write_file(paths.info_plist, transmute([]byte)plist) {
		return false
	}
	if !s.files.write_file(paths.icon_icns, DESKTOP_ICON_ICNS) {
		return false
	}
	if !s.files.write_file(paths.launcher, transmute([]byte)launcher) {
		return false
	}
	if s.files.set_executable != nil && !s.files.set_executable(paths.launcher) {
		return false
	}
	_ = s.files.write_file(paths.target_stamp, transmute([]byte)want_stamp)
	return true
}

@(private = "file")
ensure_windows_shortcut :: proc(s: Services, exe: string) -> bool {
	if s.env.config_directory == nil || s.processes.run == nil {
		return false
	}
	appdata, _ := s.env.get("APPDATA", context.temp_allocator)
	config_dir := s.env.config_directory(context.temp_allocator)
	paths, ok := domain.windows_shortcut_paths(appdata, config_dir, context.temp_allocator)
	if !ok {
		return false
	}
	cli_exe := domain.desktop_cli_path(exe, .Windows, context.temp_allocator)
	want_stamp := domain.desktop_target_stamp(exe, cli_exe, context.temp_allocator)
	if existing, read_ok := s.files.read_file(paths.stamp_file, context.temp_allocator); read_ok && string(existing) == want_stamp {
		if s.files.kind(paths.shortcut_file) == .File && s.files.kind(paths.icon_file) == .File {
			return false
		}
	}
	if !s.files.make_directory(config_dir) || !s.files.make_directory(paths.programs_dir) {
		return false
	}
	if !s.files.write_file(paths.icon_file, DESKTOP_ICON_ICO) {
		return false
	}
	workdir := domain.windows_parent_dir(exe, context.temp_allocator)
	cmd := domain.windows_shortcut_powershell_command(paths.shortcut_file, exe, cli_exe, workdir, paths.icon_file, context.temp_allocator)
	exit_code, err := s.processes.run(cmd, "", {}, nil)
	if err != "" || exit_code != 0 {
		return false
	}
	_ = s.files.write_file(paths.stamp_file, transmute([]byte)want_stamp)
	return true
}
