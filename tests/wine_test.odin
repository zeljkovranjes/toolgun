package tests

import "core:mem/virtual"
import "core:slice"
import "core:testing"

import "../src/domain"
import "../src/keyvalues"

@(test)
a_mac_opens_the_windows_build_under_toolguns_wine :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows {
		return
	}
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	wine := domain.wine_layout("/Users/me/Library/Application Support/toolgun/wine")
	engine := domain.Engine {
		path       = "/Users/me/Library/Application Support/toolgun/wine/prefix/drive_c/Program Files (x86)/Steam/steamapps/common/sbox",
		executable = "sbox.exe",
	}
	command, problem := domain.editor_command(engine, "/Users/me/game/game.sbproj", .Darwin, wine)
	testing.expect_value(t, problem, "")
	testing.expect(t, slice.equal(command, []string {
		"env",
		"WINEPREFIX=/Users/me/Library/Application Support/toolgun/wine/prefix",
		"WINEDLLOVERRIDES=" + domain.WINE_DLL_OVERRIDES,
		"WINEDEBUG=-all",
		domain.WINE_DOTNET_ENVIRONMENT,
		"/Users/me/Library/Application Support/toolgun/wine/Wine Stable.app/Contents/Resources/wine/bin/wine",
		`C:\Program Files (x86)\Steam\steamapps\common\sbox\sbox-dev.exe`,
		"-project",
		`Z:\Users\me\game\game.sbproj`,
	}), "the editor runs from the prefix with the project on drive Z:")

	// Another copy of the Windows build has no Steam beside it to sign in to.
	elsewhere := domain.Engine{path = "/Users/me/sbox", executable = "sbox.exe"}
	_, problem = domain.editor_command(elsewhere, "/Users/me/game/game.sbproj", .Darwin, wine)
	testing.expect(t, problem != "", "a Windows build outside the Wine prefix is refused")

	// Steam commands for the Wine's Steam go to its steam.exe under that Wine.
	shutdown := domain.steam_client_command(wine.steam, .Darwin, "-shutdown")
	testing.expect_value(t, shutdown[len(shutdown) - 1], "-shutdown")
	testing.expect(t, slice.contains(shutdown, wine.wine), "Steam in the prefix runs under its Wine")
	testing.expect(t, slice.contains(shutdown, "WINEPREFIX=" + "/Users/me/Library/Application Support/toolgun/wine/prefix"), "with its prefix")
	native := domain.steam_client_command("/Users/me/Library/Application Support/Steam", .Darwin, "-shutdown")
	testing.expect_value(t, native[0], "/Applications/Steam.app/Contents/MacOS/steam_osx")
}

@(test)
a_remembered_wine_steam_account_starts_offline :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	users := "\"users\"\n{\n\t\"765\"\n\t{\n\t\t\"AccountName\"\t\t\"me\"\n\t\t\"RememberPassword\"\t\t\"1\"\n\t\t\"WantsOfflineMode\"\t\t\"0\"\n\t}\n\t\"766\"\n\t{\n\t\t\"AccountName\"\t\t\"other\"\n\t\t\"RememberPassword\"\t\t\"0\"\n\t}\n}\n"
	edited, changed := domain.steam_offline_login_users(users)
	testing.expect(t, changed)
	offline, _ := keyvalues.get_value(edited, {"users", "765", "WantsOfflineMode"})
	skip, _ := keyvalues.get_value(edited, {"users", "765", "SkipOfflineModeWarning"})
	testing.expect_value(t, offline, "1")
	testing.expect_value(t, skip, "1")
	_, other := keyvalues.get_value(edited, {"users", "766", "WantsOfflineMode"})
	testing.expect(t, !other, "an account Steam does not remember cannot start offline, so it is left alone")
	_, again := domain.steam_offline_login_users(edited)
	testing.expect(t, !again, "a second pass changes nothing")
}
