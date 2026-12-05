package main

// The Godot importer in shot mode (toolgun-gui --screenshot … --window
// godot): a source opened, the browser filtered, assets chosen and an
// import run, so each state is shot without anyone at the window.
//
//   --godot-source PATH     the project, .pck or game opened
//   --godot-key HEX         an encrypted pack's key
//   --godot-kind LIST       kinds shown, as --kind
//   --godot-search TEXT     the search
//   --godot-folder PATH     the folder shown
//   --godot-sort KEY        name, type, tris, size or path (-KEY descending)
//   --godot-select LIST     assets chosen by name, ';' between; "all" for every row shown
//   --godot-cursor N        the row looked at, from 0
//   --godot-to PATH         where to import
//   --godot-import on       Import
@(private = "file")
godot_shot: struct {
	source, key, kind, search, folder, sort, select, cursor, to, import_: string,
	// 0 waiting for the source, 1 waiting for thumbnails and the import, 2 done.
	phase: int,
	// Frames in a row with no thumbnail asked for or made.
	quiet: int,
}

godot_shot_flag :: proc(flag, value: string) {
	switch flag {
	case "--godot-source":
		godot_shot.source = value
	case "--godot-key":
		godot_shot.key = value
	case "--godot-kind":
		godot_shot.kind = value
	case "--godot-search":
		godot_shot.search = value
	case "--godot-folder":
		godot_shot.folder = value
	case "--godot-sort":
		godot_shot.sort = value
	case "--godot-select":
		godot_shot.select = value
	case "--godot-cursor":
		godot_shot.cursor = value
	case "--godot-to":
		godot_shot.to = value
	case "--godot-import":
		godot_shot.import_ = value
	}
}

godot_shot_start :: proc() {
	if shot.window != .Godot {
		return
	}
	godot_open_window()
	s := &app.godot
	browser_shot_filter(&s.browser, godot_shot.kind, godot_shot.search, godot_shot.sort)
	if godot_shot.to != "" {
		field_set(&s.output, godot_shot.to)
	}
	if godot_shot.key != "" {
		field_set(&s.key, godot_shot.key)
	}
	if godot_shot.source == "" {
		godot_shot.phase = 2
		return
	}
	godot_open_source(godot_shot.source)
}

godot_shot_pending :: proc() -> bool {
	return shot.path != "" && shot.window == .Godot && godot_shot.phase < 2
}

// Moves the shot on once the source is open: the choice made, then every
// thumbnail in view drawn and the import done before the frame is saved.
godot_shot_drive :: proc() {
	if !godot_shot_pending() {
		return
	}
	s := &app.godot
	if s.opening != nil {
		return
	}
	src := godot_source()
	if godot_shot.phase == 0 {
		godot_shot.phase = 1
		if src != nil {
			browser_shot_choose(&s.browser, &src.catalog, godot_shot.folder, godot_shot.select, godot_shot.cursor)
			if godot_shot.import_ == "on" {
				godot_import_start()
			}
		}
		windows[.Godot].again = true
		return
	}
	if s.thumbing != nil || s.importing != nil {
		godot_shot.quiet = 0
	} else {
		godot_shot.quiet += 1
	}
	if godot_shot.quiet < 3 {
		windows[.Godot].again = true
		return
	}
	// The row looked at, in the order the rows ended in (measured triangles
	// move rows).
	browser_shot_cursor(&s.browser, godot_shot.cursor, len(s.shown))
	godot_shot.phase = 2
	windows[.Godot].again = true
}
