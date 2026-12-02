package domain

import "core:strconv"

import "../keyvalues"

// What Steam records about its s&box install in appmanifest_590830.acf.
Steam_App :: struct {
	build_id:        string,
	// The build Steam will update to; the installed build when none is pending.
	target_build_id: string,
	// The Steam branch: public, or a beta such as staging.
	branch:          string,
	// Unix seconds.
	last_updated:    i64,
	size_on_disk:    i64,
}

steam_app_from_manifest :: proc(manifest: keyvalues.Node) -> (app: Steam_App, ok: bool) {
	state := keyvalues.find(manifest, "AppState") or_return
	value :: proc(node: keyvalues.Node, key: string) -> string {
		child, _ := keyvalues.find(node, key)
		return child.value
	}
	app.build_id = value(state, "buildid")
	app.target_build_id = value(state, "TargetBuildID")
	app.last_updated, _ = strconv.parse_i64(value(state, "LastUpdated"), 10)
	app.size_on_disk, _ = strconv.parse_i64(value(state, "SizeOnDisk"), 10)
	config, _ := keyvalues.find(state, "UserConfig")
	app.branch = value(config, "BetaKey")
	if app.branch == "" {
		app.branch = "public"
	}
	return app, app.build_id != ""
}

// Whether Steam has a newer build waiting to install.
steam_update_pending :: proc(app: Steam_App) -> bool {
	return app.target_build_id != "" && app.target_build_id != "0" && app.target_build_id != app.build_id
}
