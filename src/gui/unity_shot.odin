package main

import "core:strconv"
import "core:strings"

import "../domain/importer"
import "../presenters"

// The Unity importer in shot mode (toolgun-gui --screenshot … --window
// unity): a source opened, the browser filtered, assets chosen and an import
// run, so each state is shot without anyone at the window.
//
//   --unity-source PATH     the package, project or game opened
//   --unity-kind LIST       kinds shown, as --kind
//   --unity-search TEXT     the search
//   --unity-folder PATH     the folder shown
//   --unity-sort KEY        name, type, tris, size or path (-KEY descending)
//   --unity-select LIST     assets chosen by name, ';' between; "all" for every row shown
//   --unity-cursor N        the row looked at, from 0
//   --unity-to PATH         where to import
//   --unity-import on       Import
@(private = "file")
unity_shot: struct {
	source, kind, search, folder, sort, select, cursor, to, import_: string,
	// 0 waiting for the source, 1 waiting for thumbnails and the import, 2 done.
	phase: int,
	// Frames in a row with no thumbnail asked for or made.
	quiet: int,
}

unity_shot_flag :: proc(flag, value: string) {
	switch flag {
	case "--unity-source":
		unity_shot.source = value
	case "--unity-kind":
		unity_shot.kind = value
	case "--unity-search":
		unity_shot.search = value
	case "--unity-folder":
		unity_shot.folder = value
	case "--unity-sort":
		unity_shot.sort = value
	case "--unity-select":
		unity_shot.select = value
	case "--unity-cursor":
		unity_shot.cursor = value
	case "--unity-to":
		unity_shot.to = value
	case "--unity-import":
		unity_shot.import_ = value
	}
}

unity_shot_start :: proc() {
	if shot.window != .Unity {
		return
	}
	unity_open_window()
	s := &app.unity
	if kinds, ok := presenters.parse_asset_kinds(unity_shot.kind); ok && unity_shot.kind != "" {
		s.kinds = kinds
	}
	field_set(&s.search, unity_shot.search)
	if key, ok := presenters.parse_sort_key(strings.trim_prefix(unity_shot.sort, "-")); ok {
		s.sort, s.descending = key, strings.has_prefix(unity_shot.sort, "-")
	}
	if unity_shot.to != "" {
		field_set(&s.output, unity_shot.to)
	}
	if unity_shot.source == "" {
		unity_shot.phase = 2
		return
	}
	unity_open_source(unity_shot.source)
}

unity_shot_pending :: proc() -> bool {
	return shot.path != "" && shot.window == .Unity && unity_shot.phase < 2
}

// Moves the shot on once the source is open: the choice made, then every
// thumbnail in view drawn and the import done before the frame is saved.
unity_shot_drive :: proc() {
	if !unity_shot_pending() {
		return
	}
	s := &app.unity
	if s.opening != nil {
		return
	}
	src := unity_source()
	if unity_shot.phase == 0 {
		unity_shot.phase = 1
		if src != nil {
			// Opening shows every folder; the one asked for is set after.
			if unity_shot.folder != "" {
				s.folder = strings.clone(unity_shot.folder, ui.ctx.allocator)
			}
			shown := importer.filter_assets(&src.catalog, {kinds = s.kinds, search = unity_shot.search, folder = s.folder, sort = s.sort, descending = s.descending}, context.temp_allocator)
			if unity_shot.select == "all" {
				for i in shown {
					s.chosen[i] = src.catalog.assets[i].kind in importer.IMPORTABLE_KINDS
				}
			} else if unity_shot.select != "" {
				for name in strings.split(unity_shot.select, ";", context.temp_allocator) {
					for i in shown {
						if strings.equal_fold(src.catalog.assets[i].name, strings.trim_space(name)) {
							s.chosen[i] = true
						}
					}
				}
			}
			if row, ok := strconv.parse_int(unity_shot.cursor); ok && row >= 0 && row < len(shown) {
				s.cursor = row
			}
			if unity_shot.import_ == "on" {
				unity_import_start()
			}
		}
		windows[.Unity].again = true
		return
	}
	// Thumbnails of the rows in view (asked for by the frame drawn), and the
	// import: done once a few frames pass with nothing asked.
	if s.thumbing != nil || s.importing != nil {
		unity_shot.quiet = 0
	} else {
		unity_shot.quiet += 1
	}
	if unity_shot.quiet < 3 {
		windows[.Unity].again = true
		return
	}
	// The row looked at, in the order the rows ended in (measured triangles
	// move rows).
	if row, ok := strconv.parse_int(unity_shot.cursor); ok && row >= 0 && row < len(s.shown) {
		s.cursor = row
	}
	unity_shot.phase = 2
	windows[.Unity].again = true
}
