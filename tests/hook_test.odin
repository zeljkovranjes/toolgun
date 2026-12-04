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

// The environment file beside the hook is how settings reach s&box under Steam:
// its last word on a variable wins over what toolgun set, and a bare name unsets.
@(test)
run_environment_file_overrides_in_order :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	text := "# s&box under Proton\r\nDOTNET_GCgen0size=0x4000000\n\n  WINEDEBUG=-all  \nbad name=1\n=x\nDOTNET_TieredPGO=1\nDOTNET_ROOT\nDOTNET_TieredPGO=0\n"
	entries := domain.parse_run_environment(text)
	testing.expect_value(t, len(entries), 5)
	testing.expect_value(t, entries[1], "WINEDEBUG=-all")

	env := make([dynamic]string)
	append(&env, `DOTNET_STARTUP_HOOKS=Z:\hook.dll`, "DOTNET_ROOT")
	for entry in entries {
		domain.set_run_variable(&env, entry)
	}
	testing.expect_value(t, len(env), 5)
	testing.expect_value(t, env[0], `DOTNET_STARTUP_HOOKS=Z:\hook.dll`)
	testing.expect_value(t, env[1], "DOTNET_GCgen0size=0x4000000")
	testing.expect_value(t, env[3], "DOTNET_ROOT")
	testing.expect_value(t, env[4], "DOTNET_TieredPGO=0")
}

// Server GC gets half the logical processors as heaps, written in hexadecimal
// as .NET reads it, and at least one heap.
@(test)
run_gc_variables_count_heaps_in_hex :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	testing.expect_value(t, domain.run_gc_variables(16)[0], "DOTNET_gcServer=1")
	testing.expect_value(t, domain.run_gc_variables(16)[1], "DOTNET_GCHeapCount=8")
	testing.expect_value(t, domain.run_gc_variables(24)[1], "DOTNET_GCHeapCount=c")
	testing.expect_value(t, domain.run_gc_variables(1)[1], "DOTNET_GCHeapCount=1")
}
