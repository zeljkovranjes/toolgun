package domain

import "core:path/filepath"
import "core:strings"

import "../keyvalues"

// s&box has no macOS build. On a Mac toolgun runs its Windows build under Wine:
// x86-64 code through Rosetta 2 and Vulkan through MoltenVK on Metal. Windows
// Steam runs in the same Wine prefix, since SteamAPI_Init needs a Steam client
// of the program's own kind. Wine, the prefix, its Steam and the s&box Steam
// installs there live in toolgun's settings folder, under WINE_FOLDER:
//
//     wine/Wine Stable.app        Gcenx's Wine build for macOS (MoltenVK inside)
//     wine/prefix                 the Wine prefix (WINEPREFIX)
//     wine/prefix/drive_c/Program Files (x86)/Steam
//                                 Windows Steam, s&box in its steamapps/common/sbox
//     wine/steamwebhelper-wrapper.exe
//                                 what Steam's web helper is swapped for (see WINE_WEBHELPER)
WINE_FOLDER :: "wine"
WINE_APP :: "Wine Stable.app"
WINE_PREFIX_FOLDER :: "prefix"

// Where the pieces come from. Homebrew's Wine casks are gone (disabled on
// 2026-09-01), so Wine is Gcenx's release tarball, which holds WINE_APP.
WINE_DOWNLOAD_URL :: "https://github.com/Gcenx/macOS_Wine_builds/releases/download/11.0_1/wine-stable-11.0_1-macos-x64.tar.xz"
STEAM_SETUP_URL :: "https://cdn.akamai.steamstatic.com/client/installer/SteamSetup.exe"

// Steam's web helper (Chromium) paints a black window under Wine on macOS
// unless it runs with --disable-gpu --single-process, which Steam does not pass
// on from its own options. So each bin/cef/cef.win*/steamwebhelper.exe is
// swapped for a wrapper that starts WINE_WEBHELPER_REAL, the real helper, with
// those flags first. A Steam update puts the real helper back.
WINE_WEBHELPER :: "steamwebhelper.exe"
WINE_WEBHELPER_REAL :: "steamwebhelper_real.exe"
WINE_WEBHELPER_WRAPPER :: "steamwebhelper-wrapper.exe"

// Whether a steamwebhelper.exe of this size is Steam's own (megabytes of
// Chromium) rather than a wrapper (a few hundred kilobytes), which must not
// be kept as the real one.
is_real_webhelper :: proc(size: i64) -> bool {
	return size > 1 << 20
}

// Windows Steam's options under Wine: Chromium's sandbox does not work there,
// and its file check rewrites the swapped web helper.
WINE_STEAM_OPTIONS :: [?]string{"-no-cef-sandbox", "-noverifyfiles"}

// DLLs Wine must not take from Steam: its own bcrypt and ncrypt (Steam's TLS
// fails with them otherwise), and no Steam overlay, which hangs Vulkan programs.
WINE_DLL_OVERRIDES :: "bcrypt=b;ncrypt=b;gameoverlayrenderer,gameoverlayrenderer64=d"

// toolgun's Wine on a Mac.
Wine :: struct {
	root:   string,
	// The wine program.
	wine:   string,
	// WINEPREFIX.
	prefix: string,
	// Windows Steam's folder in the prefix: a Steam root, as on Windows.
	steam:  string,
}

// The layout of the Wine in root (<toolgun settings>/wine).
wine_layout :: proc(root: string, allocator := context.allocator) -> Wine {
	context.allocator = allocator
	prefix, _ := filepath.join({root, WINE_PREFIX_FOLDER})
	wine, _ := filepath.join({root, WINE_APP, "Contents", "Resources", "wine", "bin", "wine"})
	steam, _ := filepath.join({prefix, "drive_c", "Program Files (x86)", "Steam"})
	return {root = strings.clone(root), wine = wine, prefix = prefix, steam = steam}
}

// The Wine whose prefix holds a Steam root, when the root is a Wine Steam laid
// out as wine_layout lays it out.
wine_of_steam_root :: proc(root: string, allocator := context.allocator) -> (wine: Wine, ok: bool) {
	marker := strings.concatenate({"/", WINE_PREFIX_FOLDER, "/drive_c/"}, context.temp_allocator)
	at := strings.last_index(root, marker)
	if at <= 0 {
		return {}, false
	}
	return wine_layout(root[:at], allocator), true
}

// Whether path is in the Wine's prefix.
in_wine_prefix :: proc(wine: Wine, path: string) -> bool {
	return wine.prefix != "" && len(path) > len(wine.prefix) && strings.has_prefix(path, wine.prefix) && path[len(wine.prefix)] == '/'
}

// .NET runs s&box's programs under Rosetta 2 in this Wine, which translates
// every method .NET compiles a second time. Dynamic PGO (DOTNET_TieredPGO) compiles
// each hot method once more, instrumented, before its optimized code: off, the
// editor on an M1 compiles some 12000 fewer methods and spends 8 s less in the
// JIT getting to its window, shows it about 2.5 s sooner and holds about
// 100 MB less, with the same frame rate. The GC settings tried with it
// (conserve memory, a small gen0 budget, no background GC) and MoltenVK's
// memory settings made no difference there.
WINE_DOTNET_ENVIRONMENT :: "DOTNET_TieredPGO=0"

// The environment a program in the Wine's prefix runs with.
wine_environment :: proc(wine: Wine, allocator := context.allocator) -> []string {
	context.allocator = allocator
	return slice_of(strings.concatenate({"WINEPREFIX=", wine.prefix}), "WINEDLLOVERRIDES=" + WINE_DLL_OVERRIDES, "WINEDEBUG=-all", WINE_DOTNET_ENVIRONMENT)
}

// The command that runs a Windows program (its path on the host) in a Wine
// prefix: env, the prefix's variables, the wine program, the program by its
// drive path. Arguments that are paths go in as wine_path.
wine_program_command :: proc(wine: Wine, program: string, allocator := context.allocator) -> []string {
	context.allocator = allocator
	env := wine_environment(wine)
	command := make([dynamic]string, 0, len(env) + 3)
	append(&command, "env")
	append(&command, ..env)
	append(&command, wine.wine, wine_drive_path(wine, program))
	return command[:]
}

// The Wine Proton runs a Steam app in: compatdata is the app's folder under
// steamapps/compatdata, config_info the file Proton leaves there, whose
// second line is the Proton's files/share/fonts/ folder. Its wine is in
// files/bin; the app's prefix is compatdata/pfx.
proton_wine :: proc(compatdata, config_info: string, allocator := context.allocator) -> (wine: Wine, ok: bool) {
	context.allocator = allocator
	lines := strings.split_lines(config_info, context.temp_allocator)
	if len(lines) < 2 {
		return {}, false
	}
	fonts := strings.trim_space(lines[1])
	at := strings.index(fonts, "/files/")
	if at <= 0 {
		return {}, false
	}
	wine.root = strings.clone(fonts[:at])
	wine.wine = strings.concatenate({fonts[:at], "/files/bin/wine"})
	wine.prefix = strings.concatenate({compatdata, "/pfx"})
	return wine, true
}

// A host path as a program under Wine sees it: on drive Z:, which is /.
wine_path :: proc(path: string, allocator := context.allocator) -> string {
	windows, _ := strings.replace_all(path, "/", `\`, context.temp_allocator)
	return strings.concatenate({"Z:", windows}, allocator)
}

// A path in the prefix's drive_c as C:\…, else as wine_path. Programs of the
// prefix start by their C: path: Wine shows a program's own path as its
// command line, and toolgun finds running Wine programs by a drive path there.
wine_drive_path :: proc(wine: Wine, path: string, allocator := context.allocator) -> string {
	drive_c := strings.concatenate({wine.prefix, "/drive_c/"}, context.temp_allocator)
	if !strings.has_prefix(path, drive_c) {
		return wine_path(path, allocator)
	}
	windows, _ := strings.replace_all(path[len(drive_c):], "/", `\`, context.temp_allocator)
	return strings.concatenate({`C:\`, windows}, allocator)
}

// The command that runs Windows Steam in the Wine with args, its prefix set by
// env so it works from any shell.
wine_steam_command :: proc(wine: Wine, args: ..string, allocator := context.allocator) -> []string {
	context.allocator = allocator
	steam, _ := filepath.join({wine.steam, "steam.exe"}, context.temp_allocator)
	env := wine_environment(wine)
	command := make([dynamic]string, 0, 3 + len(env) + len(WINE_STEAM_OPTIONS) + len(args))
	append(&command, "env")
	append(&command, ..env)
	append(&command, wine.wine, wine_drive_path(wine, steam))
	options := WINE_STEAM_OPTIONS
	append(&command, ..options[:])
	append(&command, ..args)
	return command[:]
}

// Steam's log of its sign-in, in its logs folder, and the line it writes there
// once a user is signed in, online or offline.
WINE_STEAM_LOGIN_LOG :: "steamui_login.txt"
WINE_STEAM_LOGGED_ON :: "SetLoginState: Success"

// Whether a line of Steam's sign-in log says a user is signed in.
steam_logged_on :: proc(line: string) -> bool {
	return strings.contains(line, WINE_STEAM_LOGGED_ON)
}

// Steam in toolgun's Wine starts in offline mode once it remembers an account.
// Signed in online, it loses its session ("Logged In Elsewhere") whenever the
// same account plays on another machine, s&box on Linux included, and the
// editor then stops; offline it keeps no session to lose, and SteamAPI_Init
// works the same. Offline Steam issues no web API tickets, so s&box's backend
// sign-in cannot work and the editor runs offline (the hook skips the 10 s it
// would wait for one, hook/Mac/OfflineSteam.cs). Online it fails the same way
// while the account is in a game elsewhere: Steam logs this client off as the
// editor starts, before s&box asks for its ticket.
//
// config/loginusers.vdf with each remembered account set to start offline
// without asking; changed is false when there was nothing to change. Steam
// rewrites the file, so it must be closed while it is edited.
steam_offline_login_users :: proc(text: string, allocator := context.allocator) -> (edited: string, changed: bool) {
	root, ok := keyvalues.parse(text, context.temp_allocator)
	users, has_users := keyvalues.find(root, "users")
	if !ok || !has_users {
		return text, false
	}
	edited = text
	for user in users.children {
		remembered, _ := keyvalues.find(user, "RememberPassword")
		if remembered.value != "1" {
			continue
		}
		for key in ([]string{"WantsOfflineMode", "SkipOfflineModeWarning"}) {
			if value, _ := keyvalues.get_value(edited, {"users", user.key, key}, context.temp_allocator); value == "1" {
				continue
			}
			if next, set := keyvalues.set_value(edited, {"users", user.key, key}, "1", context.temp_allocator); set {
				edited, changed = next, true
			}
		}
	}
	return strings.clone(edited, allocator), changed
}
