package domain

import "core:strconv"

import "../keyvalues"

// What Steam records about an installed app in its appmanifest_<appid>.acf.
Steam_App :: struct {
	app_id:            string,
	build_id:          string,
	// The build Steam will update to; the installed build when none is pending.
	target_build_id:   string,
	// The Steam branch: public, or a beta such as staging.
	branch:            string,
	// Unix seconds.
	last_updated:      i64,
	size_on_disk:      i64,
	// Steam's EAppState bits, and the bytes of the update in progress: Steam
	// downloads, then stages (writes) them into the install.
	state_flags:       u32,
	bytes_to_download: i64,
	bytes_downloaded:  i64,
	bytes_to_stage:    i64,
	bytes_staged:      i64,
	// Steam's EResult of the last update; 0 when it went well.
	update_result:     int,
}

steam_app_from_manifest :: proc(manifest: keyvalues.Node) -> (app: Steam_App, ok: bool) {
	state := keyvalues.find(manifest, "AppState") or_return
	value :: proc(node: keyvalues.Node, key: string) -> string {
		child, _ := keyvalues.find(node, key)
		return child.value
	}
	app.app_id = value(state, "appid")
	app.build_id = value(state, "buildid")
	app.target_build_id = value(state, "TargetBuildID")
	app.last_updated, _ = strconv.parse_i64(value(state, "LastUpdated"), 10)
	app.size_on_disk, _ = strconv.parse_i64(value(state, "SizeOnDisk"), 10)
	flags, _ := strconv.parse_u64(value(state, "StateFlags"), 10)
	app.state_flags = u32(flags)
	app.bytes_to_download, _ = strconv.parse_i64(value(state, "BytesToDownload"), 10)
	app.bytes_downloaded, _ = strconv.parse_i64(value(state, "BytesDownloaded"), 10)
	app.bytes_to_stage, _ = strconv.parse_i64(value(state, "BytesToStage"), 10)
	app.bytes_staged, _ = strconv.parse_i64(value(state, "BytesStaged"), 10)
	app.update_result, _ = strconv.parse_int(value(state, "UpdateResult"), 10)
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
