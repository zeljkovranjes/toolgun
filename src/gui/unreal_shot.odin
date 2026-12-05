package main

import "core:strconv"
import "core:strings"

import "../domain/importer"
import "../presenters"

// The Unreal importer in shot mode (toolgun-gui --screenshot … --window
// unreal): a source opened, the browser filtered, assets chosen and an import
// run, so each state is shot without anyone at the window.
//
//   --unreal-source PATH     the project, game folder, .pak or .utoc opened
//   --unreal-engine VERSION  a cooked game's engine version (5.0)
//   --unreal-mappings PATH   a cooked game's .usmap
//   --unreal-kind LIST       kinds shown, as --kind
//   --unreal-search TEXT     the search
//   --unreal-folder PATH     the folder shown
//   --unreal-sort KEY        name, type, tris, size or path (-KEY descending)
//   --unreal-select LIST     assets chosen by name, ';' between; "all" for every row shown
//   --unreal-cursor N        the row looked at, from 0
//   --unreal-to PATH         where to import
//   --unreal-import on       Import
//   --unreal-engine-dir PATH a project's Engine folder
@(private = "file")
unreal_shot: struct {
	source, engine, engine_dir, mappings, kind, search, folder, sort, select, cursor, to, import_: string,
	// 0 waiting for the source, 1 waiting for thumbnails and the import, 2 done.
	phase: int,
	// Frames in a row with no thumbnail asked for or made.
	quiet: int,
}

unreal_shot_flag :: proc(flag, value: string) {
	switch flag {
	case "--unreal-source":
		unreal_shot.source = value
	case "--unreal-engine":
		unreal_shot.engine = value
	case "--unreal-engine-dir":
		unreal_shot.engine_dir = value
	case "--unreal-mappings":
		unreal_shot.mappings = value
	case "--unreal-kind":
		unreal_shot.kind = value
	case "--unreal-search":
		unreal_shot.search = value
	case "--unreal-folder":
		unreal_shot.folder = value
	case "--unreal-sort":
		unreal_shot.sort = value
	case "--unreal-select":
		unreal_shot.select = value
	case "--unreal-cursor":
		unreal_shot.cursor = value
	case "--unreal-to":
		unreal_shot.to = value
	case "--unreal-import":
		unreal_shot.import_ = value
	}
}

unreal_shot_start :: proc() {
	if shot.window != .Unreal {
		return
	}
	unreal_open_window()
	s := &app.unreal
	if kinds, ok := presenters.parse_asset_kinds(unreal_shot.kind); ok && unreal_shot.kind != "" {
		s.kinds = kinds
	}
	field_set(&s.search, unreal_shot.search)
	if key, ok := presenters.parse_sort_key(strings.trim_prefix(unreal_shot.sort, "-")); ok {
		s.sort, s.descending = key, strings.has_prefix(unreal_shot.sort, "-")
	}
	if unreal_shot.to != "" {
		field_set(&s.output, unreal_shot.to)
	}
	field_set(&s.engine, unreal_shot.engine)
	field_set(&s.engine_dir, unreal_shot.engine_dir)
	field_set(&s.mappings, unreal_shot.mappings)
	if unreal_shot.source == "" {
		unreal_shot.phase = 2
		return
	}
	unreal_open_source(unreal_shot.source)
}

unreal_shot_pending :: proc() -> bool {
	return shot.path != "" && shot.window == .Unreal && unreal_shot.phase < 2
}

// Moves the shot on once the source is open: the choice made, then every
// thumbnail in view drawn and the import done before the frame is saved.
unreal_shot_drive :: proc() {
	if !unreal_shot_pending() {
		return
	}
	s := &app.unreal
	if s.opening != nil {
		return
	}
	src := unreal_source()
	if unreal_shot.phase == 0 {
		unreal_shot.phase = 1
		if src != nil {
			// Opening shows every folder; the one asked for is set after.
			if unreal_shot.folder != "" {
				s.folder = strings.clone(unreal_shot.folder, ui.ctx.allocator)
			}
			shown := importer.filter_assets(&src.catalog, {kinds = s.kinds, search = unreal_shot.search, folder = s.folder, sort = s.sort, descending = s.descending}, context.temp_allocator)
			if unreal_shot.select == "all" {
				for i in shown {
					s.chosen[i] = src.catalog.assets[i].kind in importer.IMPORTABLE_KINDS
				}
			} else if unreal_shot.select != "" {
				for name in strings.split(unreal_shot.select, ";", context.temp_allocator) {
					for i in shown {
						if strings.equal_fold(src.catalog.assets[i].name, strings.trim_space(name)) {
							s.chosen[i] = true
						}
					}
				}
			}
			if row, ok := strconv.parse_int(unreal_shot.cursor); ok && row >= 0 && row < len(shown) {
				s.cursor = row
			}
			if unreal_shot.import_ == "on" {
				unreal_import_start()
			}
		}
		windows[.Unreal].again = true
		return
	}
	// Thumbnails of the rows in view (asked for by the frame drawn), and the
	// import: done once a few frames pass with nothing asked.
	if s.thumbing != nil || s.importing != nil {
		unreal_shot.quiet = 0
	} else {
		unreal_shot.quiet += 1
	}
	if unreal_shot.quiet < 3 {
		windows[.Unreal].again = true
		return
	}
	// The row looked at, in the order the rows ended in.
	if row, ok := strconv.parse_int(unreal_shot.cursor); ok && row >= 0 && row < len(s.shown) {
		s.cursor = row
	}
	unreal_shot.phase = 2
	windows[.Unreal].again = true
}
