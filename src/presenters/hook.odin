package presenters

import "core:fmt"
import "core:path/filepath"

import "../domain"
import "../usecases"

// "s&box (Steam user 1582697137)": which app's launch options, of which Steam
// user (userdata/<id>/config/localconfig.vdf).
hook_launch_name :: proc(launch: usecases.Hook_Launch) -> string {
	app := launch.app_id == domain.STEAM_EDITOR_APP_ID ? "s&box editor" : "s&box"
	user := filepath.base(filepath.dir(filepath.dir(launch.config)))
	return fmt.tprintf("%s (Steam user %s)", app, user)
}
