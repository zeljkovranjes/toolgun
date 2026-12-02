package tests

import "core:mem/virtual"
import "core:testing"

import "../src/domain"
import "../src/keyvalues"

// toolgun edits Steam's own localconfig.vdf: only the one value may change, and
// turning the hook off must give back the user's launch options as they were.
@(test)
launch_options_are_hooked_in_place_and_given_back :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	config := `"UserLocalConfigStore"
{
	"Software"
	{
		"Valve"
		{
			"Steam"
			{
				"apps"
				{
					"590830"
					{
						"LastPlayed"		"1"
						"LaunchOptions"		"env -u DOTNET_ROOT %command%"
					}
					"220"
					{
						"LaunchOptions"		"-novid"
					}
				}
			}
		}
	}
	"friends"		"x"
}
`
	toolgun := `C:\tools\toolgun.exe`
	path := domain.launch_options_path("590830")
	options, _ := keyvalues.get_value(config, path)
	hooked := domain.hooked_launch_options(options, toolgun)
	testing.expect_value(t, hooked, `env -u DOTNET_ROOT "C:\tools\toolgun.exe" run -- %command%`)

	edited, ok := keyvalues.set_value(config, path, hooked)
	testing.expect(t, ok)
	read, _ := keyvalues.get_value(edited, path)
	testing.expect_value(t, read, hooked)
	other, _ := keyvalues.get_value(edited, domain.launch_options_path("220"))
	testing.expect_value(t, other, "-novid")

	// The editor's app has no block yet: it is made inside apps.
	editor := domain.launch_options_path(domain.STEAM_EDITOR_APP_ID)
	edited, ok = keyvalues.set_value(edited, editor, domain.hooked_launch_options("", toolgun))
	testing.expect(t, ok)
	read, _ = keyvalues.get_value(edited, editor)
	testing.expect_value(t, read, `"C:\tools\toolgun.exe" run -- %command%`)

	testing.expect_value(t, domain.unhooked_launch_options(hooked), "env -u DOTNET_ROOT %command%")
	testing.expect_value(t, domain.unhooked_launch_options(read), "")
	testing.expect_value(t, domain.hooked_launch_options("-dev", toolgun), `"C:\tools\toolgun.exe" run -- %command% -dev`)
}
