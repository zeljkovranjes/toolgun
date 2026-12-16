package domain

import "base:runtime"
import "core:fmt"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"

import "../jsondoc"
import "../keyvalues"

// How toolgun sets s&box up, or puts right an install that does not start.
Setup_Route :: enum {
	// s&box and its editor from Steam; on Linux the Windows build under Proton.
	Steam,
	// A checkout of sbox-public built here: the native Linux build.
	Source,
	// An install is there: what keeps it from running.
	Fix,
}

// A setup step: each has a check that says whether it is needed, and toolgun
// either does it or says what the user must do.
Setup_Step_Kind :: enum {
	Steam_Installed,
	Proton,
	Dotnet_Variables,
	Steam_Session,
	Vulkan,
	Install_Game,
	Install_Editor,
	Git,
	Clone,
	Dotnet_Sdk,
	Dotnet_Root,
	Build,
	Native_Runs,
	Rosetta,
	Mac_Unlocked,
	Mac_Memory,
	Wine,
	Wine_Prefix,
	Wine_Steam,
	Wine_Bootstrap,
	Web_Helper,
	Wine_Sign_In,
	Wine_Dotnet,
	Mac_Hook,
	Use_Install,
	Shader_Notice,
	Slow_Mount,
}

Setup_Kinds :: bit_set[Setup_Step_Kind]

// What a check found.
Setup_Check :: enum {
	Pass,
	Fail,
	// It cannot tell (a tool to check with is missing); setup goes on.
	Unknown,
	// Nothing to check: something to know.
	Info,
}

// Who acts when a check fails.
Setup_Actor :: enum {
	// toolgun does it.
	Toolgun,
	// The user does it: a command that needs root, or a choice in Steam.
	User,
	// Nobody can yet.
	Nobody,
}

Setup_Step :: struct {
	kind:    Setup_Step_Kind,
	title:   string,
	// Why the step is there.
	detail:  string,
	// What its check looks at.
	checks:  string,
	// What the check found when the plan was made.
	check:   Setup_Check,
	finding: string,
	// When the check fails: who acts, what they do, and the command run.
	actor:   Setup_Actor,
	action:  string,
	command: []string,
	// What the step is about, for a front end's own buttons: for Slow_Mount
	// the project folders on slow mounts, which toolgun project move takes.
	paths:   []string,
}

Setup_Plan :: struct {
	route: Setup_Route,
	host:  runtime.Odin_OS_Type,
	title: string,
	// Above the steps: what the route is and does.
	note:  string,
	steps: []Setup_Step,
}

// Whether a plan has anything to do: a step whose check fails.
setup_needed :: proc(plan: Setup_Plan) -> bool {
	for step in plan.steps {
		if step.check == .Fail {
			return true
		}
	}
	return false
}

Linux_Family :: enum {
	Unknown,
	Arch,
	Debian,
	Ubuntu,
	Fedora,
	Suse,
}

// The Linux distribution, from /etc/os-release: its family by ID and ID_LIKE,
// and its PRETTY_NAME.
Distro :: struct {
	family: Linux_Family,
	name:   string,
}

parse_os_release :: proc(text: string, allocator := context.allocator) -> (distro: Distro) {
	id, like: string
	rest := text
	for line in strings.split_lines_iterator(&rest) {
		key, _, value := strings.partition(strings.trim_space(line), "=")
		value = strings.trim(value, `"'`)
		switch key {
		case "ID":
			id = value
		case "ID_LIKE":
			like = value
		case "PRETTY_NAME":
			distro.name = strings.clone(value, allocator)
		}
	}
	names := strings.fields(strings.concatenate({id, " ", like}, context.temp_allocator), context.temp_allocator)
	for name in names {
		family := Linux_Family.Unknown
		switch name {
		case "arch", "cachyos", "manjaro", "endeavouros", "garuda":
			family = .Arch
		case "ubuntu", "linuxmint", "pop", "elementary", "zorin":
			family = .Ubuntu
		case "debian":
			family = .Debian
		case "fedora", "nobara", "rhel", "centos":
			family = .Fedora
		case "opensuse", "suse", "opensuse-tumbleweed", "opensuse-leap":
			family = .Suse
		}
		if family != .Unknown {
			distro.family = family
			return
		}
	}
	return
}

// The command that installs packages on a family, for the user to run (root).
package_command :: proc(family: Linux_Family, packages: ..string) -> []string {
	command: [dynamic]string
	switch family {
	case .Arch:
		append(&command, "sudo", "pacman", "-S", "--needed")
	case .Debian, .Ubuntu:
		append(&command, "sudo", "apt", "install")
	case .Fedora:
		append(&command, "sudo", "dnf", "install")
	case .Suse:
		append(&command, "sudo", "zypper", "install")
	case .Unknown:
		return nil
	}
	append(&command, ..packages)
	return command[:]
}

// Steam from Flathub for this user, which needs no root: the flathub remote
// added for the user when missing, then Steam.
FLATPAK_STEAM :: [?]string{"sh", "-c", "flatpak remote-add --user --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo && flatpak install --user --noninteractive flathub com.valvesoftware.Steam"}

// Where Flathub's Steam keeps its folder, from home.
FLATPAK_STEAM_ROOT :: [?]string{".var", "app", "com.valvesoftware.Steam", ".local", "share", "Steam"}

// How to install Steam on this machine, for the user to run (root), and what
// to know. With flatpak Linux takes Flathub's Steam, which toolgun installs
// itself: see setup_action.
steam_install_command :: proc(host: runtime.Odin_OS_Type, distro: Distro) -> (command: []string, note: string) {
	#partial switch host {
	case .Windows:
		return slice_of("winget", "install", "Valve.Steam"), "or download it from https://store.steampowered.com/about/"
	case .Darwin:
		return nil, "download it from https://store.steampowered.com/about/"
	}
	switch distro.family {
	case .Arch:
		return package_command(.Arch, "steam"), "Steam is in the multilib repository: enable it in /etc/pacman.conf first if pacman cannot find it"
	case .Ubuntu:
		return package_command(.Ubuntu, "steam-installer"), ""
	case .Debian:
		return package_command(.Debian, "steam-installer"), "Debian needs the contrib and non-free components and i386 packages first: sudo dpkg --add-architecture i386 && sudo apt update"
	case .Fedora:
		return package_command(.Fedora, "steam"), "Steam comes from RPM Fusion's nonfree repository: enable it first"
	case .Suse:
		return package_command(.Suse, "steam"), ""
	case .Unknown:
	}
	return nil, "install Steam with your distribution's package manager, or install flatpak and run the setup again"
}

// Steam's per-app choice of compat tool, in config/config.vdf; app "0" is the
// default for every title when Steam Play is on for all of them.
compat_tool_path :: proc(app_id: string, key := "name", allocator := context.allocator) -> []string {
	return slice_of_in(allocator, "InstallConfigStore", "Software", "Valve", "Steam", "CompatToolMapping", app_id, key)
}

// The compat tool that sets an app to it: priority 250 is a choice the user made.
COMPAT_TOOL_PRIORITY :: "250"

// What toolgun recommends: Proton Experimental, or a Proton-CachyOS installed.
PROTON_EXPERIMENTAL :: "proton_experimental"

Compat_Rating :: enum {
	None,
	Works,
	Fails,
	Unknown,
}

// Whether a compat tool runs s&box: it needs a Proton from 9 on (.NET 10 and
// its Vulkan renderer); Proton Experimental, Proton-CachyOS and GE-Proton 9+
// do. A Steam Linux Runtime is not a Proton.
compat_tool_rating :: proc(name: string) -> Compat_Rating {
	if name == "" {
		return .None
	}
	lower := strings.to_lower(name, context.temp_allocator)
	switch {
	case lower == PROTON_EXPERIMENTAL, strings.contains(lower, "cachyos"), strings.contains(lower, "experimental"):
		return .Works
	case strings.has_prefix(lower, "steamlinuxruntime"):
		return .Fails
	case strings.has_prefix(lower, "proton_"):
		// proton_9, proton_10; older ones are proton_8, proton_7, proton_63, proton_513.
		digits := lower[len("proton_"):]
		if len(digits) == 0 || digits[0] < '0' || digits[0] > '9' {
			return .Unknown
		}
		major := int(digits[0] - '0')
		if major == 1 && len(digits) > 1 && digits[1] >= '0' && digits[1] <= '9' {
			major = 10 + int(digits[1] - '0')
		}
		return major >= 9 ? .Works : .Fails
	case strings.has_prefix(lower, "ge-proton"), strings.has_prefix(lower, "proton-ge"):
		digits := strings.trim_left(lower, "ge-proton")
		end := 0
		for end < len(digits) && digits[end] >= '0' && digits[end] <= '9' {
			end += 1
		}
		major, ok := strconv.parse_int(digits[:end])
		if !ok {
			return .Unknown
		}
		return major >= 9 ? .Works : .Fails
	}
	return .Unknown
}

// The compat tool toolgun sets: a Proton-CachyOS installed, else Proton
// Experimental, which Steam downloads itself.
recommended_compat_tool :: proc(installed: []string) -> string {
	for name in installed {
		if strings.contains(strings.to_lower(name, context.temp_allocator), "cachyos") && compat_tool_rating(name) == .Works {
			return name
		}
	}
	return PROTON_EXPERIMENTAL
}

// The tools a compatibilitytool.vdf declares, by internal name.
compat_tools_declared :: proc(text: string, allocator := context.allocator) -> []string {
	root, ok := keyvalues.parse(text, context.temp_allocator)
	if !ok {
		return nil
	}
	tools: [dynamic]string
	tools.allocator = allocator
	outer, _ := keyvalues.find(root, "compatibilitytools")
	list, _ := keyvalues.find(outer, "compat_tools")
	for tool in list.children {
		append(&tools, strings.clone(tool.key, allocator))
	}
	return tools[:]
}

// Where a variable is set: a line of a file, or a running program's environment.
Variable_Source :: struct {
	name:  string,
	value: string,
	origin: string,
}

// The lines of a shell, fish, environment.d or pam file that set name, with
// the value each gives (quotes taken off). Comments do not count.
variable_assignments :: proc(text: string, name: string, allocator := context.allocator) -> (lines: []int, values: []string) {
	found_lines := make([dynamic]int, allocator)
	found_values := make([dynamic]string, allocator)
	rest := text
	number := 0
	for line in strings.split_lines_iterator(&rest) {
		number += 1
		value, ok := assignment_value(strings.trim_space(line), name)
		if ok {
			append(&found_lines, number)
			append(&found_values, strings.clone(value, allocator))
		}
	}
	return found_lines[:], found_values[:]
}

@(private = "file")
assignment_value :: proc(line: string, name: string) -> (value: string, ok: bool) {
	if strings.has_prefix(line, "#") {
		return
	}
	s := line
	for prefix in ([]string{"export ", "declare -x ", "setenv ", "set -gx ", "set -Ux ", "set -x ", "set --export --global ", "set -xg ", "SETUVAR --export "}) {
		if strings.has_prefix(s, prefix) {
			s = strings.trim_left_space(s[len(prefix):])
			break
		}
	}
	if !strings.has_prefix(s, name) || len(s) == len(name) {
		return
	}
	after := s[len(name):]
	switch after[0] {
	case '=', ':':
		// sh and environment.d; fish's universal variables file.
		after = after[1:]
	case ' ', '\t':
		// fish's set, csh's setenv, pam_environment's DEFAULT=/OVERRIDE=.
		after = strings.trim_left_space(after)
		after = strings.trim_prefix(after, "DEFAULT=")
		after = strings.trim_prefix(after, "OVERRIDE=")
	case:
		return
	}
	return strings.trim(strings.trim_space(after), `"'`), true
}

// The user's files where a login or shell sets variables, from home.
VARIABLE_FILES :: [?]string {
	".profile",
	".bash_profile",
	".bash_login",
	".bashrc",
	".zshenv",
	".zprofile",
	".zshrc",
	".config/fish/config.fish",
	".config/fish/fish_variables",
	".pam_environment",
}

// Folders whose files (*.conf, *.fish, *.sh) set variables: from home, then the system's.
VARIABLE_FOLDERS :: [?]string{".config/environment.d", ".config/fish/conf.d"}
SYSTEM_VARIABLE_FILES :: [?]string{"/etc/environment", "/etc/profile"}
SYSTEM_VARIABLE_FOLDERS :: [?]string{"/etc/profile.d", "/etc/environment.d"}

// Launch options that keep the .NET host variables from s&box under Proton:
// toolgun's run (which clears them) or env -u for each.
launch_options_clear_dotnet :: proc(options: string) -> bool {
	if launch_options_hooked(options) {
		return true
	}
	for name in DOTNET_LAUNCH_VARIABLES {
		if !strings.contains(options, strings.concatenate({"-u ", name, " "}, context.temp_allocator)) {
			return false
		}
	}
	return true
}

// The variables env -u takes out in the launch options. DOTNET_ROOT(x86) is not
// a name a shell can set.
DOTNET_LAUNCH_VARIABLES :: [?]string{"DOTNET_ROOT", "DOTNET_ROOT_X64"}

@(private = "file")
ENV_CLEAR :: "env -u DOTNET_ROOT -u DOTNET_ROOT_X64 "

// Launch options with env -u for the .NET host variables in front of the
// game's command, the user's own options kept around it.
dotnet_cleared_launch_options :: proc(options: string, toolgun: string, allocator := context.allocator) -> string {
	context.allocator = allocator
	if launch_options_clear_dotnet(options) {
		return strings.clone(options)
	}
	switch {
	case strings.trim_space(options) == "":
		return ENV_CLEAR + "%command%"
	case strings.contains(options, "%command%"):
		cleared, _ := strings.replace(options, "%command%", ENV_CLEAR + "%command%", 1)
		return cleared
	}
	return strings.concatenate({ENV_CLEAR, "%command% ", options})
}

// Variables a Steam started from a shell can carry into every game, and which
// a desktop session does not set: CI makes tools act as on a build server,
// LC_ALL overrides the user's locale, and the .NET ones break s&box under Proton.
STEAM_UNWANTED_VARIABLES :: [?]string{"CI", "LC_ALL", "DOTNET_ROOT", "DOTNET_ROOT_X64", "DOTNET_ROOT(x86)", "DOTNET_STARTUP_HOOKS", "MSBuildSDKsPath", "MSBUILD_EXE_PATH"}

// Variables Steam needs from the desktop session to open its windows.
STEAM_DISPLAY_VARIABLES :: [?]string{"DISPLAY", "XAUTHORITY", "WAYLAND_DISPLAY", "DBUS_SESSION_BUS_ADDRESS"}

// Programs whose environment is the desktop session's, the most telling first.
DESKTOP_PROGRAMS :: [?]string{"plasmashell", "gnome-shell", "xdg-desktop-portal", "kwin_wayland", "kwin_x11", "cinnamon", "xfce4-session", "mate-session", "budgie-panel", "lxqt-session", "sway", "Hyprland", "niri"}

// What is wrong with the running Steam's environment next to the session's:
// unwanted variables it has and the session does not, and display variables
// the session has and it lacks (XAUTHORITY missing: "Authorization required,
// Unable to open X11 display").
steam_environment_problems :: proc(steam, session: []string, allocator := context.allocator) -> []string {
	problems := make([dynamic]string, allocator)
	for name in STEAM_UNWANTED_VARIABLES {
		if value, has := env_value(steam, name); has {
			if session_value, in_session := env_value(session, name); !in_session || session_value != value {
				append(&problems, fmt.aprintf("%s=%s", name, value, allocator = allocator))
			}
		}
	}
	for name in STEAM_DISPLAY_VARIABLES {
		_, has := env_value(steam, name)
		if _, in_session := env_value(session, name); in_session && !has {
			append(&problems, fmt.aprintf("no %s", name, allocator = allocator))
		}
	}
	return problems[:]
}

// A variable's value in a KEY=VALUE list.
env_value :: proc(env: []string, name: string) -> (value: string, found: bool) {
	for entry in env {
		if len(entry) > len(name) && entry[len(name)] == '=' && strings.has_prefix(entry, name) {
			return entry[len(name) + 1:], true
		}
	}
	return "", false
}

// A command run with exactly env: env -i, then each KEY=VALUE, then the command.
with_environment :: proc(env: []string, command: []string, allocator := context.allocator) -> []string {
	full := make([dynamic]string, 0, len(env) + len(command) + 2, allocator)
	append(&full, "env", "-i")
	append(&full, ..env)
	append(&full, ..command)
	return full[:]
}

// From vulkaninfo --summary: each device's name, and whether one is a GPU (not
// a CPU renderer such as llvmpipe).
parse_vulkan_summary :: proc(text: string, allocator := context.allocator) -> (devices: []string, hardware: bool) {
	names := make([dynamic]string, allocator)
	rest := text
	for line in strings.split_lines_iterator(&rest) {
		key, _, value := strings.partition(strings.trim_space(line), "=")
		switch strings.trim_space(key) {
		case "deviceName":
			append(&names, strings.clone(strings.trim_space(value), allocator))
		case "deviceType":
			hardware ||= !strings.contains(value, "CPU")
		}
	}
	return names[:], hardware
}

// The .NET SDK sbox-public's Setup.sh asks for when it has no global.json.
DOTNET_CHANNEL :: "10.0"
DOTNET_INSTALL_SCRIPT_URL :: "https://dot.net/v1/dotnet-install.sh"

// The SDK version a global.json asks for, or DOTNET_CHANNEL.
global_json_sdk :: proc(text: string, allocator := context.allocator) -> string {
	value, _, ok := jsondoc.parse(text, context.temp_allocator)
	if ok {
		object, _ := value.(jsondoc.Object)
		sdk, _ := jsondoc.get(object, "sdk")
		if version, has := jsondoc.get(sdk.(jsondoc.Object) or_else nil, "version"); has {
			if sdk_version, is_text := version.(string); is_text && sdk_version != "" {
				return strings.clone(sdk_version, allocator)
			}
		}
	}
	return DOTNET_CHANNEL
}

// The major.minor of a version: the channel dotnet-install.sh takes.
dotnet_channel :: proc(version: string) -> string {
	first := strings.index_byte(version, '.')
	if first < 0 {
		return version
	}
	second := strings.index_byte(version[first + 1:], '.')
	return second < 0 ? version : version[:first + 1 + second]
}

// Whether an installed SDK serves the wanted version: the same major.minor, and
// no older than an exact version asked for (global.json rolls forward from it).
sdk_satisfies :: proc(installed: []string, wanted: string) -> bool {
	channel := dotnet_channel(wanted)
	for version in installed {
		if dotnet_channel(version) != channel {
			continue
		}
		if wanted == channel || compare_versions(version, wanted) >= 0 {
			return true
		}
	}
	return false
}

@(private = "file")
compare_versions :: proc(a, b: string) -> int {
	x, y := a, b
	for x != "" || y != "" {
		part_a, _, rest_a := strings.partition(x, ".")
		part_b, _, rest_b := strings.partition(y, ".")
		number_a, _ := strconv.parse_int(strings.trim_right(part_a, "-abcdefghijklmnopqrstuvwxyz"))
		number_b, _ := strconv.parse_int(strings.trim_right(part_b, "-abcdefghijklmnopqrstuvwxyz"))
		if number_a != number_b {
			return number_a < number_b ? -1 : 1
		}
		x, y = rest_a, rest_b
	}
	return 0
}

// The lines toolgun adds to ~/.profile so the native build's programs find the
// SDK in ~/.dotnet: from the next login on. Proton games do not get them, as
// their launch options clear them.
PROFILE_MARK :: "# toolgun: the .NET SDK for s&box's native build"

profile_dotnet_block :: proc(dotnet_home: string, allocator := context.allocator) -> string {
	return fmt.aprintf("\n%s\nexport DOTNET_ROOT=\"%s\"\nexport PATH=\"$DOTNET_ROOT:$PATH\"\n", PROFILE_MARK, dotnet_home, allocator = allocator)
}

// A program run with the SDK in ~/.dotnet on its PATH and as its DOTNET_ROOT.
with_dotnet :: proc(dotnet_home: string, path: string, command: []string, allocator := context.allocator) -> []string {
	context.allocator = allocator
	full := make([dynamic]string, 0, len(command) + 3)
	append(&full, "env", strings.concatenate({"PATH=", dotnet_home, path != "" ? ":" : "", path}), strings.concatenate({"DOTNET_ROOT=", dotnet_home}))
	append(&full, ..command)
	return full[:]
}

SBOX_PUBLIC_URL :: "https://github.com/" + UPSTREAM_REPOSITORY + ".git"

// A clone of sbox-public without the history's files, which git fetches when
// asked: git pull keeps working, and the download is the current tree.
clone_command :: proc(folder: string) -> []string {
	return slice_of("git", "clone", "--filter=blob:none", SBOX_PUBLIC_URL, folder)
}

// Rosetta 2, which runs x86-64 programs (Wine, the Windows build) on Apple
// silicon: running an x86-64 program shows it is there.
ROSETTA_CHECK :: [?]string{"/usr/bin/arch", "-x86_64", "/usr/bin/true"}
// macOS asks for an administrator's password in its own dialog: the one root
// command toolgun runs, as the user agrees to it there.
ROSETTA_INSTALL :: [?]string{"osascript", "-e", `do shell script "/usr/sbin/softwareupdate --install-rosetta --agree-to-license" with administrator privileges`}

MAC_NOTE :: "s&box has no macOS build: toolgun runs its Windows build under Wine (x86-64 through Rosetta 2, Vulkan through MoltenVK) with Windows Steam in the same Wine prefix, all in toolgun's settings folder. You sign in to that Steam once. About 8 GB to download."

// The web helper wrapper (WINE_WEBHELPER_WRAPPER), built once from
// mac/steamwebhelper-wrapper.c with MinGW and carried by toolgun, so a Mac
// needs neither Homebrew nor a compiler.
WEBHELPER_WRAPPER_EXE :: #load("../../mac/steamwebhelper-wrapper.exe")

// The Steam web helper a first run downloads: Steam's bootstrap is done when
// it is there.
WINE_STEAM_BOOTSTRAPPED :: [?]string{"bin", "cef", "cef.win64", "steamwebhelper.exe"}

// Below this much memory the editor and Steam's CPU-drawn window swap.
MAC_MEMORY_WANTED :: 16 << 30

// The .NET runtime installer s&box ships for Wine's prefix, in its _redist.
wine_dotnet_installer :: proc(names: []string) -> string {
	for name in names {
		if strings.has_prefix(name, "dotnet-runtime-10.") && strings.has_suffix(name, "-win-x64.exe") {
			return name
		}
	}
	return ""
}

// Steam's EAppState bit for an app whose files are all there.
APP_STATE_FULLY_INSTALLED :: 4

// Whether Steam has an app installed and nothing pending on it.
steam_app_installed :: proc(app: Steam_App) -> bool {
	return app.state_flags & APP_STATE_FULLY_INSTALLED != 0 && app.state_flags & APP_STATE_UPDATING == 0 && app.build_id != "0"
}

// What toolgun finds out about the machine to plan a setup. Only what the
// steps asked for is read.
Setup_Facts :: struct {
	host:             runtime.Odin_OS_Type,
	distro:           Distro,
	flatpak:          bool,
	home:             string,
	// The Steam client set up: one that has run (config/config.vdf), a Steam
	// launcher on the PATH, and whether a user logged in (userdata).
	steam_root:       string,
	steam_program:    string,
	steam_logged_in:  bool,
	steam_running:    bool,
	// The running Steam's environment, and the desktop session's with the
	// program it was read from.
	steam_env:        []string,
	session_env:      []string,
	session_program:  string,
	// The compat tool of each of HOOK_APPS, Steam Play's default for all
	// titles, and the tools installed.
	compat:           [len(HOOK_APPS)]string,
	compat_default:   string,
	compat_tools:     []string,
	// .NET host variables set to something, and where.
	dotnet_variables: []Variable_Source,
	// Every Steam user's launch options of each of HOOK_APPS.
	launch_options:   []string,
	// What Steam's manifest says of each of HOOK_APPS.
	apps:             [len(HOOK_APPS)]Maybe(Steam_App),
	vulkan_program:   string,
	vulkan_devices:   []string,
	vulkan_hardware:  bool,
	vulkan_error:     string,
	git:              string,
	// The checkout of sbox-public: where it goes or is, whether that folder
	// holds something else, and whether it is cloned.
	checkout:         string,
	checkout_taken:   bool,
	cloned:           bool,
	// The SDK asked for, the SDKs in ~/.dotnet and beside dotnet on the PATH,
	// the dotnet on the PATH, and DOTNET_ROOT as toolgun has it.
	dotnet_home:      string,
	sdk_wanted:       string,
	sdks:             []string,
	dotnet_on_path:   string,
	dotnet_root:      string,
	profile_dotnet:   bool,
	built:            bool,
	native_problem:   string,
	rosetta:          bool,
	// The Mac's screen is locked: a Wine started then has no display.
	screen_locked:    bool,
	memory:           i64,
	// toolgun's Wine on a Mac and what of it is in place: Wine, its prefix,
	// Windows Steam and its first-run download, the web helper wrapper, a
	// sign-in, .NET in the prefix (and s&box's installer for it), and the hook.
	wine:             Wine,
	wine_installed:   bool,
	wine_prefix:      bool,
	wine_steam:       bool,
	bootstrapped:     bool,
	web_helper:       bool,
	signed_in:        bool,
	wine_dotnet:      bool,
	dotnet_installer: string,
	hook_on:          bool,
	// The install found for the route, and the one saved as in use.
	engine:           Maybe(Engine),
	saved:            string,
	// Linux: the ntfs-3g mounts that hold the install or a project toolgun
	// knows, whether the kernel has ntfs3 (and windows_names, from 6.2), the
	// program that asks for root in a dialog (pkexec, with a desktop session),
	// and the time stamp of the fstab backup a fix makes.
	slow_mounts:      []Slow_Mount,
	ntfs3:            bool,
	windows_names:    bool,
	root_program:     string,
	stamp:            string,
}

// The steps of a route on a host. Fix takes the steps for the install's kind,
// and so does Steam on Linux: Steam installs the native build there, while an
// install that is the Windows build runs under Proton.
setup_kinds :: proc(route: Setup_Route, host: runtime.Odin_OS_Type, engine: Maybe(Engine)) -> []Setup_Step_Kind {
	@(static) steam_linux := [?]Setup_Step_Kind{.Steam_Installed, .Steam_Session, .Vulkan, .Install_Game, .Use_Install, .Shader_Notice}
	@(static) steam_proton := [?]Setup_Step_Kind{.Steam_Installed, .Proton, .Dotnet_Variables, .Steam_Session, .Vulkan, .Install_Game, .Install_Editor, .Use_Install, .Shader_Notice}
	@(static) steam_windows := [?]Setup_Step_Kind{.Steam_Installed, .Install_Game, .Install_Editor, .Use_Install}
	@(static) mac := [?]Setup_Step_Kind{.Mac_Memory, .Mac_Unlocked, .Rosetta, .Wine, .Wine_Prefix, .Wine_Steam, .Wine_Bootstrap, .Web_Helper, .Wine_Sign_In, .Install_Game, .Wine_Dotnet, .Mac_Hook, .Use_Install, .Shader_Notice}
	@(static) source := [?]Setup_Step_Kind{.Git, .Clone, .Dotnet_Sdk, .Dotnet_Root, .Build, .Native_Runs, .Vulkan, .Use_Install}
	@(static) fix_proton := [?]Setup_Step_Kind{.Proton, .Dotnet_Variables, .Steam_Session, .Vulkan, .Install_Editor, .Slow_Mount, .Shader_Notice}
	@(static) fix_steam_native := [?]Setup_Step_Kind{.Steam_Session, .Vulkan, .Slow_Mount}
	@(static) fix_native := [?]Setup_Step_Kind{.Dotnet_Sdk, .Dotnet_Root, .Native_Runs, .Vulkan, .Slow_Mount}
	@(static) fix_windows := [?]Setup_Step_Kind{.Install_Editor}

	if host == .Darwin {
		return mac[:]
	}
	installed, has_engine := engine.?
	switch route {
	case .Source:
		if host == .Linux {
			return source[:]
		}
	case .Fix:
		if !has_engine {
			break
		}
		if host == .Windows {
			return strings.contains(installed.path, "steamapps") ? fix_windows[:] : nil
		}
		switch engine_build(installed) {
		case .Windows:
			return fix_proton[:]
		case .Native_Steam:
			return fix_steam_native[:]
		case .Native_Source:
			return fix_native[:]
		}
	case .Steam:
	}
	switch {
	case host == .Windows:
		return steam_windows[:]
	case has_engine && is_windows_build(installed):
		return steam_proton[:]
	}
	return steam_linux[:]
}

// The plan for a route, its steps given (setup_kinds), from what the facts
// say now. hook: the launch options get toolgun's run rather than env -u.
setup_plan :: proc(facts: Setup_Facts, route: Setup_Route, kinds: []Setup_Step_Kind, hook: bool, allocator := context.allocator) -> (plan: Setup_Plan) {
	context.allocator = allocator
	plan.route = route
	plan.host = facts.host
	steps := make([]Setup_Step, len(kinds))
	for kind, i in kinds {
		steps[i] = setup_step(facts, kind, hook)
	}
	plan.steps = steps
	switch {
	case facts.host == .Darwin:
		plan.title = route == .Fix ? "Fix my setup" : "Set up s&box on this Mac"
		plan.note = MAC_NOTE
	case route == .Fix:
		plan.title = "Fix my setup"
		if engine, ok := facts.engine.?; ok {
			plan.note = fmt.aprintf("What keeps %s from running, each checked again after it is put right.", engine.path)
		}
	case route == .Source && facts.host == .Linux:
		plan.title = "Build s&box from source"
		plan.note = fmt.aprintf("Clones %s, installs the .NET SDK into ~/.dotnet if it is missing, and builds the native Linux engine with its Setup.sh: a large download and a long build.", UPSTREAM_REPOSITORY)
	case facts.host == .Windows:
		plan.title = "Install s&box through Steam"
		plan.note = "Steam installs s&box and its editor; toolgun follows the downloads and uses the install."
	case slice.contains(kinds, Setup_Step_Kind.Proton):
		plan.title = "Install s&box through Steam"
		plan.note = "s&box is installed here as the Windows build, which Steam runs with Proton. toolgun sets Proton for s&box and its editor, keeps .NET settings meant for Linux away from it, checks Vulkan, and follows Steam's downloads. Steam is closed while its settings change, and started again."
	case:
		plan.title = "Install s&box through Steam"
		plan.note = "Steam installs s&box's native Linux build. toolgun checks Vulkan and the environment Steam runs in, follows Steam's downloads and uses the install."
	}
	return
}

// One step: what it is, what its check finds, and what is done about it.
setup_step :: proc(facts: Setup_Facts, kind: Setup_Step_Kind, hook: bool, allocator := context.allocator) -> (step: Setup_Step) {
	context.allocator = allocator
	step.kind = kind
	step.title, step.detail, step.checks = setup_step_text(kind)
	step.check, step.finding = setup_check(facts, kind)
	step.actor, step.action, step.command = setup_action(facts, kind, hook)
	if kind == .Slow_Mount {
		projects := make([dynamic]string)
		for m in facts.slow_mounts {
			append(&projects, ..m.projects)
		}
		step.paths = projects[:]
	}
	return
}

// A step's title, why it is there, and what its check looks at.
setup_step_text :: proc(kind: Setup_Step_Kind) -> (title, detail, checks: string) {
	switch kind {
	case .Steam_Installed:
		return "Steam is installed and logged in", "Steam installs s&box and keeps it up to date.", "a Steam folder with a logged-in user (userdata), or a steam program"
	case .Proton:
		return "Proton for s&box and its editor", "This s&box is the Windows build, which Steam runs with Proton: it must be 9 or newer.", "CompatToolMapping of apps " + STEAM_APP_ID + " and " + STEAM_EDITOR_APP_ID + " in Steam's config.vdf"
	case .Dotnet_Variables:
		return ".NET settings stay out of s&box", "DOTNET_ROOT or DOTNET_ROOT_X64 set to a Linux folder (a .NET SDK in ~/.dotnet) reaches s&box under Proton, whose sbox-dev.exe then stops with \"You must install .NET Desktop Runtime\".", "where the variables are set, and the launch options of both apps"
	case .Steam_Session:
		return "Steam runs in the desktop session's environment", "A Steam started from a terminal passes that shell's variables (CI, LC_ALL, DOTNET_ROOT) to every game, and one started without XAUTHORITY fails with \"Authorization required … Unable to open X11 display\".", "the running Steam's environment against the desktop session's"
	case .Vulkan:
		return "Vulkan works", "s&box draws with Vulkan, also under Proton.", "vulkaninfo --summary lists a GPU"
	case .Install_Game:
		return "Install s&box (app " + STEAM_APP_ID + ")", "Steam installs the game; it asks where to put it.", "appmanifest_" + STEAM_APP_ID + ".acf says it is fully installed"
	case .Install_Editor:
		return "Install the s&box editor (app " + STEAM_EDITOR_APP_ID + ")", "The editor is a Steam app of its own that starts sbox-dev from s&box's folder.", "appmanifest_" + STEAM_EDITOR_APP_ID + ".acf says it is fully installed"
	case .Git:
		return "git is installed", "git clones sbox-public and keeps it up to date.", "git on the PATH"
	case .Clone:
		return "Clone sbox-public", "The engine's source, with Setup.sh that builds it.", "the folder is a git checkout with Setup.sh"
	case .Dotnet_Sdk:
		return "The .NET SDK sbox-public asks for", "Setup.sh builds the engine with the .NET SDK; Microsoft's dotnet-install.sh puts it in ~/.dotnet without root.", "an SDK of that version in ~/.dotnet or beside dotnet on the PATH"
	case .Dotnet_Root:
		return "DOTNET_ROOT points at the SDK", "The native build's programs find .NET through DOTNET_ROOT when it is in ~/.dotnet.", "DOTNET_ROOT, the PATH and ~/.profile"
	case .Build:
		return "Build the engine", "Setup.sh downloads the native binaries and builds the managed engine, shaders and content.", "the checkout's game folder has sbox and bin"
	case .Native_Runs:
		return "The native build runs", "Its libraries must load and its .NET programs must start.", "ldd finds every library of game/sbox, and sbox-cli starts"
	case .Rosetta:
		return "Rosetta 2 is installed", "Wine and the Windows build of s&box are x86-64 programs. macOS asks for your password to install it.", "an x86-64 program runs (arch -x86_64 true)"
	case .Mac_Unlocked:
		return "The Mac is unlocked", "A Wine started while the screen is locked gets no display, and s&box then stops with \"No displays available\".", "the session's screen is not locked (ioreg)"
	case .Mac_Memory:
		return "Memory", "s&box's editor and Steam's window, drawn without the GPU under Wine, take a lot of memory.", "16 GB or more"
	case .Wine:
		return "Wine for macOS", "Gcenx's Wine build (Homebrew's Wine casks are gone), with MoltenVK for Vulkan; 185 MB.", "its wine program is in toolgun's settings folder"
	case .Wine_Prefix:
		return "A Wine prefix", "The Windows folder s&box and Steam live in.", "the prefix has its system.reg"
	case .Wine_Steam:
		return "Windows Steam in the prefix", "s&box needs a Steam client of its own kind: SteamAPI_Init fails without one.", "the prefix has Steam's steam.exe"
	case .Wine_Bootstrap:
		return "Steam's first run", "Steam downloads the rest of itself (about 240 MB); under Wine it can stop halfway, and toolgun starts it again.", "Steam's web helper is downloaded"
	case .Web_Helper:
		return "Steam's window under Wine", "Steam's web helper paints a black window under Wine on macOS; toolgun carries a small wrapper that starts it with --disable-gpu --single-process.", WINE_WEBHELPER_WRAPPER + " is in toolgun's Wine folder"
	case .Wine_Sign_In:
		return "Sign in to Steam", "Steam's window opens: sign in once, with Remember me, while the account is not in use elsewhere. From then on toolgun starts this Steam offline, so it never takes over the account while it plays on another computer.", "loginusers.vdf has an account with Remember me"
	case .Wine_Dotnet:
		return ".NET 10 in the prefix", "s&box's programs are .NET programs; Steam installs the runtime with s&box, or toolgun runs its installer from s&box's _redist.", "the prefix has Microsoft.NETCore.App"
	case .Mac_Hook:
		return "toolgun's hook", "Under Wine and MoltenVK, s&box needs the fixes toolgun's hook makes in it (Vulkan limits, Wine's paths).", "the hook is in toolgun's folder and turned on"
	case .Use_Install:
		return "Use the install", "toolgun and the GUI use the install from now on.", "the install is found and saved in toolgun's settings"
	case .Shader_Notice:
		return "Before the first start: \"Processing Vulkan shaders\"", "Steam compiles s&box's shaders for your GPU before the first start, and after a driver or game update. Let it finish; skipped, s&box compiles them while it runs and stutters.", "nothing: this is to know"
	case .Slow_Mount:
		return "s&box and its projects on a fast file system", "An NTFS drive mounted with ntfs-3g is a FUSE file system served by one program: Wine's many small file operations there are 10–30 times slower than with the kernel's ntfs3 driver, which costs the editor tens of seconds a start. ntfs3 mounts a volume Windows left hibernated or dirty read-only: turn Fast Startup off in Windows.", "the mounts of the install and of toolgun's recent projects (/proc/self/mountinfo), their /etc/fstab lines, ntfs3 in the kernel, and who holds them"
	}
	return
}

// What a step's check finds in the facts.
setup_check :: proc(facts: Setup_Facts, kind: Setup_Step_Kind, allocator := context.allocator) -> (check: Setup_Check, finding: string) {
	context.allocator = allocator
	switch kind {
	case .Steam_Installed:
		switch {
		case facts.steam_root != "" && facts.steam_logged_in:
			return .Pass, fmt.aprintf("Steam at %s", facts.steam_root)
		case facts.steam_root != "" || facts.steam_program != "":
			return .Fail, "Steam is installed, but nobody has logged in to it yet"
		}
		return .Fail, "Steam is not installed"

	case .Proton:
		if facts.steam_root == "" {
			return .Fail, "no Steam to set it in"
		}
		names := [?]string{"s&box", "the editor"}
		parts := make([dynamic]string, context.temp_allocator)
		worst := Compat_Rating.Works
		for app, i in HOOK_APPS {
			_ = app
			tool := facts.compat[i] != "" ? facts.compat[i] : facts.compat_default
			rating := compat_tool_rating(tool)
			switch rating {
			case .None:
				append(&parts, fmt.tprintf("%s has no Proton set", names[i]))
			case .Fails:
				append(&parts, fmt.tprintf("%s uses %s, which cannot run it", names[i], tool))
			case .Unknown:
				append(&parts, fmt.tprintf("%s uses %s, which toolgun does not know", names[i], tool))
			case .Works:
				append(&parts, fmt.tprintf("%s uses %s", names[i], tool))
			}
			if rating == .None || rating == .Fails {
				worst = .Fails
			} else if rating == .Unknown && worst == .Works {
				worst = .Unknown
			}
		}
		text := strings.join(parts[:], "; ")
		switch worst {
		case .Works:
			return .Pass, text
		case .Unknown:
			return .Unknown, fmt.aprintf("%s; Proton Experimental and Proton-CachyOS are known to work", text)
		case .Fails, .None:
		}
		return .Fail, text

	case .Dotnet_Variables:
		if len(facts.dotnet_variables) == 0 {
			return .Pass, "no DOTNET_ROOT or DOTNET_ROOT_X64 is set"
		}
		origin := variable_sources_text(facts.dotnet_variables)
		cleared := len(facts.launch_options) > 0
		for options in facts.launch_options {
			cleared &&= launch_options_clear_dotnet(options)
		}
		if cleared {
			return .Pass, fmt.aprintf("%s; the launch options of both apps clear it", origin)
		}
		if facts.steam_root != "" && !facts.steam_logged_in {
			return .Fail, fmt.aprintf("%s, and no Steam user's launch options can be set yet", origin)
		}
		return .Fail, fmt.aprintf("%s, and it reaches s&box under Proton", origin)

	case .Steam_Session:
		if !facts.steam_running {
			return .Pass, "Steam is not running; toolgun starts it with the desktop session's environment"
		}
		if facts.session_program == "" {
			return .Unknown, "no desktop session program (plasmashell, gnome-shell, xdg-desktop-portal…) found to compare Steam's environment with"
		}
		if len(facts.steam_env) == 0 {
			return .Unknown, "the running Steam's environment cannot be read"
		}
		problems := steam_environment_problems(facts.steam_env, facts.session_env, context.temp_allocator)
		if len(problems) == 0 {
			return .Pass, fmt.aprintf("Steam's environment matches the desktop session's (%s)", facts.session_program)
		}
		return .Fail, fmt.aprintf("Steam has %s, unlike the desktop session (%s): it was started from a shell", strings.join(problems, ", ", context.temp_allocator), facts.session_program)

	case .Vulkan:
		switch {
		case facts.vulkan_program == "":
			return .Unknown, "vulkaninfo is not installed, so Vulkan cannot be checked; it comes with vulkan-tools"
		case facts.vulkan_error != "":
			return .Fail, facts.vulkan_error
		case !facts.vulkan_hardware:
			return .Fail, fmt.aprintf("Vulkan has no GPU, only %s: install your GPU's Vulkan driver", len(facts.vulkan_devices) > 0 ? strings.join(facts.vulkan_devices, ", ", context.temp_allocator) : "nothing")
		}
		return .Pass, strings.join(facts.vulkan_devices, ", ")

	case .Install_Game, .Install_Editor:
		index := kind == .Install_Game ? 0 : 1
		app, has := facts.apps[index].?
		switch {
		case has && steam_app_installed(app):
			return .Pass, fmt.aprintf("installed, build %s", app.build_id)
		case has:
			return .Fail, "Steam has started installing it"
		}
		return .Fail, "not installed"

	case .Git:
		if facts.git != "" {
			return .Pass, facts.git
		}
		return .Fail, "git is not installed"

	case .Clone:
		switch {
		case facts.cloned:
			return .Pass, facts.checkout
		case facts.checkout_taken:
			return .Fail, fmt.aprintf("%s holds something else: choose another folder", facts.checkout)
		}
		return .Fail, fmt.aprintf("not cloned into %s yet", facts.checkout)

	case .Dotnet_Sdk:
		if sdk_satisfies(facts.sdks, facts.sdk_wanted) {
			return .Pass, fmt.aprintf("SDK %s for %s", best_sdk(facts.sdks, facts.sdk_wanted), facts.sdk_wanted)
		}
		if len(facts.sdks) > 0 {
			return .Fail, fmt.aprintf("SDK %s is installed; sbox-public needs %s", strings.join(facts.sdks, ", ", context.temp_allocator), facts.sdk_wanted)
		}
		return .Fail, fmt.aprintf("no .NET SDK; sbox-public needs %s", facts.sdk_wanted)

	case .Dotnet_Root:
		switch {
		case facts.dotnet_root != "" && facts.dotnet_root != facts.dotnet_home && !(facts.dotnet_on_path != "" && filepath.dir(facts.dotnet_on_path) == facts.dotnet_root):
			return .Fail, fmt.aprintf("DOTNET_ROOT is %s, which is not where the SDK is (%s)", facts.dotnet_root, facts.dotnet_home)
		case facts.dotnet_root != "":
			return .Pass, fmt.aprintf("DOTNET_ROOT is %s", facts.dotnet_root)
		case facts.profile_dotnet:
			return .Pass, "~/.profile sets DOTNET_ROOT and PATH from the next login on"
		case facts.dotnet_on_path == "":
			return .Fail, "DOTNET_ROOT is not set and dotnet is not on the PATH"
		}
		return .Fail, fmt.aprintf("DOTNET_ROOT is not set, so programs built for .NET do not find the SDK beside %s", facts.dotnet_on_path)

	case .Build:
		if facts.built {
			return .Pass, fmt.aprintf("%s/game is built", facts.checkout)
		}
		return .Fail, "not built yet"

	case .Native_Runs:
		switch {
		case !facts.built:
			return .Fail, "not built yet"
		case facts.native_problem != "":
			return .Fail, facts.native_problem
		}
		return .Pass, "its libraries load and sbox-cli starts"

	case .Rosetta:
		if facts.rosetta {
			return .Pass, "installed"
		}
		return .Fail, "not installed"
	case .Mac_Unlocked:
		if facts.screen_locked {
			return .Fail, "the screen is locked"
		}
		return .Pass, "unlocked"
	case .Mac_Memory:
		if facts.memory >= MAC_MEMORY_WANTED {
			return .Pass, fmt.aprintf("%d GB", facts.memory >> 30)
		}
		return .Unknown, fmt.aprintf("%d GB: s&box runs, but the editor and Steam will swap", (facts.memory + (1 << 29)) >> 30)
	case .Wine_Bootstrap:
		if facts.bootstrapped {
			return .Pass, "done"
		}
		return .Fail, "Steam has not downloaded the rest of itself yet"
	case .Wine:
		if facts.wine_installed {
			return .Pass, facts.wine.wine
		}
		return .Fail, "not installed"
	case .Wine_Prefix:
		if facts.wine_prefix {
			return .Pass, facts.wine.prefix
		}
		return .Fail, "not made yet"
	case .Wine_Steam:
		if facts.wine_steam {
			return .Pass, facts.wine.steam
		}
		return .Fail, "not installed"
	case .Web_Helper:
		if facts.web_helper {
			return .Pass, "the wrapper is there"
		}
		return .Fail, "the wrapper is not there yet"
	case .Wine_Sign_In:
		if facts.signed_in {
			return .Pass, "Steam has signed in"
		}
		return .Fail, "Steam has not signed in yet"
	case .Wine_Dotnet:
		if facts.wine_dotnet {
			return .Pass, "installed"
		}
		return .Fail, "not installed"
	case .Mac_Hook:
		if facts.hook_on {
			return .Pass, "on"
		}
		return .Fail, "off"

	case .Use_Install:
		engine, found := facts.engine.?
		switch {
		case !found:
			return .Fail, "no install found yet"
		case facts.saved == engine.path:
			return .Pass, fmt.aprintf("%s is in use", engine.path)
		}
		return .Fail, fmt.aprintf("%s is there and not yet the one in use", engine.path)

	case .Shader_Notice:
		return .Info, ""

	case .Slow_Mount:
		if len(facts.slow_mounts) == 0 {
			return .Pass, "no s&box install or project toolgun knows is on an ntfs-3g (FUSE) mount"
		}
		fix := ntfs3_fix(facts.slow_mounts, facts.ntfs3, facts.windows_names, fstab_backup_path(facts.stamp, context.temp_allocator), context.temp_allocator)
		parts := make([dynamic]string, context.temp_allocator)
		for m in facts.slow_mounts {
			place := m.in_fstab ? fmt.tprintf("/etc/fstab line %d", m.fstab.line) : "not in /etc/fstab"
			append(&parts, fmt.tprintf("project on a slow mount: %s is mounted with ntfs-3g (%s on %s, %s) and holds %s", m.mount.mountpoint, m.mount.fstype, m.mount.source, place, strings.join(m.holds, ", ", context.temp_allocator)))
			if m.hiberfile {
				append(&parts, fmt.tprintf("%s has Windows' hiberfil.sys: turn Fast Startup off in Windows, or ntfs3 may mount it read-only", m.mount.mountpoint))
			}
		}
		append(&parts, ..fix.waiting)
		append(&parts, ..fix.unfixable)
		text := strings.join(parts[:], "; ")
		if len(fix.edits) + len(fix.remounts) + len(fix.unfixable) > 0 {
			return .Fail, text
		}
		return .Unknown, text
	}
	return
}

// toolgun project move for each project on a slow mount, the fix without root.
@(private = "file")
move_text :: proc(mounts: []Slow_Mount) -> string {
	commands := make([dynamic]string, context.temp_allocator)
	for m in mounts {
		for project in m.projects {
			append(&commands, fmt.tprintf("toolgun project move %s", project))
		}
	}
	if len(commands) == 0 {
		return ""
	}
	return fmt.aprintf("Or, without root, move the project to your home folder's disk and leave a link at the old path: %s", strings.join(commands[:], "; ", context.temp_allocator))
}

// The newest installed SDK of the wanted channel.
@(private = "file")
best_sdk :: proc(installed: []string, wanted: string) -> string {
	best := ""
	for version in installed {
		if dotnet_channel(version) == dotnet_channel(wanted) && (best == "" || compare_versions(version, best) > 0) {
			best = version
		}
	}
	return best
}

// Where variables are set, in a few words: DOTNET_ROOT=… in ~/.profile:3 and
// in Steam's environment.
variable_sources_text :: proc(sources: []Variable_Source, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	last := ""
	for source in sources {
		label := fmt.tprintf("%s=%s", source.name, source.value)
		if label != last {
			if last != "" {
				strings.write_string(&b, "; ")
			}
			fmt.sbprintf(&b, "%s in %s", label, source.origin)
			last = label
		} else {
			fmt.sbprintf(&b, ", %s", source.origin)
		}
	}
	return strings.to_string(b)
}

// Who puts a failing step right, what they do, and the command.
setup_action :: proc(facts: Setup_Facts, kind: Setup_Step_Kind, hook: bool, allocator := context.allocator) -> (actor: Setup_Actor, action: string, command: []string) {
	context.allocator = allocator
	if _, selected := facts.engine.?; selected && facts.steam_root == "" && kind in (Setup_Kinds{.Proton, .Dotnet_Variables, .Steam_Session, .Install_Editor}) {
		return .User, "Select the Steam install of s&box; no Steam client owns this folder", nil
	}
	// Steam comes first; the steps after it wait for it unless toolgun puts it there.
	steam_coming := facts.steam_program != "" || facts.host == .Linux && facts.flatpak || facts.host == .Darwin
	if facts.steam_root == "" && !steam_coming && kind in (Setup_Kinds{.Proton, .Dotnet_Variables, .Install_Game, .Install_Editor}) {
		return .User, "Steam comes first: install it, start it and log in", nil
	}
	switch kind {
	case .Steam_Installed:
		switch {
		case facts.steam_root != "" || facts.steam_program != "":
			return .Toolgun, "Start Steam and wait for you to sign in in its window", nil
		case facts.host == .Linux && facts.flatpak:
			flathub := FLATPAK_STEAM
			return .Toolgun, "Install Steam from Flathub for you (no root), start it and wait for you to sign in", slice_of(..flathub[:])
		}
		install, note := steam_install_command(facts.host, facts.distro)
		text := "Install Steam, start it and log in"
		if note != "" {
			text = fmt.aprintf("%s (%s)", text, note)
		}
		return .User, text, install
	case .Proton:
		return .Toolgun, fmt.aprintf("Set %s for apps %s and %s in %s/config/config.vdf, with Steam closed", recommended_compat_tool(facts.compat_tools), STEAM_APP_ID, STEAM_EDITOR_APP_ID, facts.steam_root != "" ? facts.steam_root : "Steam's folder"), nil
	case .Dotnet_Variables:
		if hook {
			return .Toolgun, "Put toolgun's run in front of the launch options of s&box and its editor (toolgun hook on), with Steam closed: it clears the variables for Proton", nil
		}
		return .Toolgun, "Put env -u DOTNET_ROOT -u DOTNET_ROOT_X64 in front of the launch options of s&box and its editor, with Steam closed", nil
	case .Steam_Session:
		program := facts.session_program != "" ? facts.session_program : "the desktop session"
		return .Toolgun, fmt.aprintf("Close Steam and start it again with the environment of %s (not while s&box runs)", program), nil
	case .Vulkan:
		if facts.vulkan_program == "" {
			return .User, "Install vulkan-tools to check Vulkan", package_command(facts.distro.family, "vulkan-tools")
		}
		return .User, "Install your GPU's Vulkan driver: Mesa's (vulkan-radeon or vulkan-intel on Arch; mesa-vulkan-drivers on Debian, Ubuntu and Fedora) or NVIDIA's", nil
	case .Install_Game, .Install_Editor:
		uri := kind == .Install_Game ? "steam://install/" + STEAM_APP_ID : "steam://install/" + STEAM_EDITOR_APP_ID
		return .Toolgun, "Ask Steam to install it (press Install in its window), then follow the download", steam_uri_command(facts.steam_root, uri, facts.host)
	case .Git:
		return .User, "Install git", package_command(facts.distro.family, "git")
	case .Clone:
		if facts.checkout_taken {
			return .User, "Choose an empty folder or a new one (--folder DIR)", nil
		}
		return .Toolgun, "Clone it", clone_command(facts.checkout)
	case .Dotnet_Sdk:
		return .Toolgun, fmt.aprintf("Download %s and install the SDK into %s", DOTNET_INSTALL_SCRIPT_URL, facts.dotnet_home), slice_of("bash", "dotnet-install.sh", "--channel", dotnet_channel(facts.sdk_wanted), "--install-dir", facts.dotnet_home)
	case .Dotnet_Root:
		if facts.dotnet_root != "" {
			return .User, fmt.aprintf("Set DOTNET_ROOT to %s where it is set, or unset it", facts.dotnet_home), nil
		}
		return .Toolgun, fmt.aprintf("Add DOTNET_ROOT=%s and the PATH to it to ~/.profile, for the next login (Proton games keep them out through their launch options)", facts.dotnet_home), nil
	case .Build:
		setup := slice_of("sh", "./Setup.sh")
		return .Toolgun, fmt.aprintf("Run Setup.sh in %s with the SDK", facts.checkout), with_dotnet(facts.dotnet_home, "$PATH", setup)
	case .Native_Runs:
		if !facts.built {
			return .Toolgun, "Checked once the engine is built", nil
		}
		return .User, "Fix what the check found", nil
	case .Rosetta:
		install := ROSETTA_INSTALL
		return .Toolgun, "Install Rosetta 2; macOS asks for your password", slice_of(..install[:])
	case .Mac_Unlocked:
		return .User, "Unlock the Mac", nil
	case .Mac_Memory:
		return .Nobody, "", nil
	case .Wine_Bootstrap:
		return .Toolgun, "Start Steam and wait for its first-run download; start it again if it stalls", wine_steam_command(facts.wine)
	case .Wine:
		return .Toolgun, fmt.aprintf("Download Wine and unpack it into %s", facts.wine.root), slice_of("sh", "-c", `curl -fL "$1" | tar -xJf - -C "$2"`, "sh", WINE_DOWNLOAD_URL, facts.wine.root)
	case .Wine_Prefix:
		command := make([dynamic]string)
		append(&command, "env")
		append(&command, ..wine_environment(facts.wine))
		append(&command, facts.wine.wine, "wineboot", "-i")
		return .Toolgun, "Make the prefix", command[:]
	case .Wine_Steam:
		setup, _ := filepath.join({facts.wine.root, "SteamSetup.exe"})
		command := make([dynamic]string)
		append(&command, "env")
		append(&command, ..wine_environment(facts.wine))
		append(&command, facts.wine.wine, setup, "/S")
		return .Toolgun, fmt.aprintf("Download %s and install Steam into the prefix", STEAM_SETUP_URL), command[:]
	case .Web_Helper:
		return .Toolgun, "Write the wrapper toolgun carries into its Wine folder", nil
	case .Wine_Sign_In:
		return .Toolgun, "Start Steam in Wine and wait up to 3 minutes for you to sign in in its window", wine_steam_command(facts.wine, "-silent")
	case .Wine_Dotnet:
		installer := facts.dotnet_installer
		if installer == "" {
			// Not there before s&box is: its _redist brings it.
			installer, _ = filepath.join({facts.wine.steam, "steamapps", "common", STEAM_INSTALL_DIR, "_redist", "dotnet-runtime-10.0.0-win-x64.exe"})
		}
		command := make([dynamic]string)
		append(&command, "env")
		append(&command, ..wine_environment(facts.wine))
		append(&command, facts.wine.wine, installer, "/quiet", "/install", "/norestart")
		return .Toolgun, "Run s&box's .NET installer in the prefix", command[:]
	case .Mac_Hook:
		return .Toolgun, "Copy the hook beside toolgun into its folder and turn it on (toolgun hook on)", nil
	case .Use_Install:
		return .Toolgun, "Save it as the install toolgun uses", nil
	case .Shader_Notice:
		return .Nobody, "", nil
	case .Slow_Mount:
		backup := fstab_backup_path(facts.stamp)
		fix := ntfs3_fix(facts.slow_mounts, facts.ntfs3, facts.windows_names, backup)
		move := move_text(facts.slow_mounts)
		with_move :: proc(text, move: string) -> string {
			return move == "" ? text : fmt.aprintf("%s. %s", text, move)
		}
		switch {
		case len(fix.edits) + len(fix.remounts) > 0 && facts.root_program != "":
			text := fmt.aprintf("%s; %s asks for your password", strings.join(fix.text, "; ", context.temp_allocator), filepath.base(facts.root_program))
			return .Toolgun, with_move(text, move), ntfs3_fix_command(fix, backup, facts.root_program)
		case len(fix.edits) + len(fix.remounts) > 0:
			return .User, with_move(fmt.aprintf("%s, as root", strings.join(fix.text, "; ", context.temp_allocator)), move), ntfs3_fix_command(fix, backup, "sudo")
		case len(fix.unfixable) > 0:
			return .User, with_move("Mount it with ntfs3 yourself", move), nil
		}
		return .User, with_move("Close those programs, then toolgun doctor --fix mounts it again with ntfs3; or restart the computer", move), nil
	}
	return
}

@(private = "file")
slice_of_in :: proc(allocator: runtime.Allocator, parts: ..string) -> []string {
	list := make([]string, len(parts), allocator)
	copy(list, parts)
	return list
}
