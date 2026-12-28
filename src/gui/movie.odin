package main

import "core:fmt"
import "core:strings"

import sdl "vendor:sdl3"

import "../usecases"
import clay "../vendor/clay"

// What the windows of the Movie Maker tools share: the project, the button in
// it, the characters of the movie that is open in s&box and what is asked of
// it, and the panel on the right with the next step at its top.

MOVIE_PANEL_WIDTH :: 312

// The project remembered for all of them.
HOLD_PROJECT_SETTING :: "hold_project"

Movie_Link :: struct {
	window:    Window,
	project:   Field,
	// The project of the field once it is one, and the button in it.
	root:      string,
	button:    usecases.Hold_Button,
	note:      string,
	// What s&box has open now, the text it was read from, and when it was
	// looked at. asked is the character it was asked for, since asked_at.
	live:      usecases.Hold_Live,
	live_text: string,
	// Why the last request was refused, or "".
	answer:    string,
	live_at:   u64,
	asked:     string,
	asked_at:  u64,
	// Kept when nothing came in time: a late answer still counts.
	request:   string,
	// The movie s&box was asked to open, or with joining the character it was
	// asked to add to the one that is open; and the list of the project's movies.
	movie:      string,
	joining:    bool,
	movie_open: bool,
	movie_list: Choice_Menu,
	// The projects opened in Toolgun that were seen.
	followed:  int,
	search:    Field,
	// Whether the ones that are not in the movie are listed.
	outside:   bool,
	timer:     sdl.TimerID,
	// Where the panel was scrolled to in the frame before.
	scrolled:  f32,
}

Movie_Answer :: enum {
	None,
	// Done, or refused in live.message.
	Answered,
	Silent,
	// The movie asked for is open: its characters are listed now.
	Switched,
	// The character is in the movie now.
	Added,
}

movie_open :: proc(m: ^Movie_Link, window: Window) {
	m.window = window
	m.followed = app.project.opened
	// Movie Maker writes at any time.
	m.timer = sdl.AddTimer(300, proc "c" (data: rawptr, id: sdl.TimerID, interval: u32) -> u32 {
		wake()
		return interval
	}, nil)
}

movie_close :: proc(m: ^Movie_Link) {
	if m.timer != 0 {
		_ = sdl.RemoveTimer(m.timer)
	}
}

// The project open in Toolgun, else the one worked on last.
movie_project_known :: proc() -> string {
	return project_for_tool(HOLD_PROJECT_SETTING)
}

// Another project was opened in Toolgun while the window was open and idle.
movie_project_follow :: proc(m: ^Movie_Link, busy: bool) -> (directory: string, changed: bool) {
	if busy || m.asked != "" || m.movie != "" {
		return "", false
	}
	directory, changed = project_follow(&m.followed)
	return directory, changed && directory != "" && usecases.hold_project(app.services, directory, context.temp_allocator) != m.root
}

// Reports whether it is a project.
movie_project_set :: proc(m: ^Movie_Link, path: string) -> bool {
	field_set(&m.project, path)
	root := usecases.hold_project(app.services, path, context.temp_allocator)
	if root != m.root {
		// What was asked for was in the other project.
		if m.request != "" {
			usecases.hold_ask_back(app.services, m.root, m.request)
		}
		for text in ([]^string{&m.request, &m.asked, &m.movie}) {
			hold_put_text(text, "", m.window)
		}
	}
	hold_put_text(&m.root, root, m.window)
	hold_put_text(&m.note, "", m.window)
	if m.root == "" {
		return false
	}
	gui_set(HOLD_PROJECT_SETTING, m.root)
	m.button = usecases.hold_button(app.services, m.root)
	return true
}

// Asks s&box for a character, or with send to show the clip that was sent to it.
movie_ask :: proc(m: ^Movie_Link, folder: string, send := false) -> bool {
	request, ok := usecases.hold_ask(app.services, folder, context.temp_allocator, send)
	hold_put_text(&m.request, ok ? request : "", m.window)
	hold_put_text(&m.asked, ok ? folder : "", m.window)
	m.asked_at = sdl.GetTicks()
	hold_put_text(&m.movie, "", m.window)
	return ok
}

// Asks s&box to open another movie of the project, or with adding to add a
// character of the scene to the one that is open.
@(private = "file")
movie_switch :: proc(m: ^Movie_Link, id: string, adding := false) {
	ask := adding ? usecases.hold_ask_add : usecases.hold_ask_movie
	request, ok := ask(app.services, m.root, id, context.temp_allocator)
	m.joining = adding
	hold_put_text(&m.request, ok ? request : "", m.window)
	hold_put_text(&m.movie, ok ? id : "", m.window)
	hold_put_text(&m.asked, "", m.window)
	m.asked_at = sdl.GetTicks()
	hold_put_text(&m.note, ok ? "" : "Cannot write into the project folder.", m.window)
}

// A scene can take a while to load.
@(private = "file")
MOVIE_SWITCH_PATIENCE :: 90_000

// Reads what s&box says, and whether it answered; Silent is said once, when it
// has not for patience milliseconds.
movie_look :: proc(m: ^Movie_Link, patience: u64) -> Movie_Answer {
	now := sdl.GetTicks()
	if m.root == "" || now - m.live_at < 700 {
		return .None
	}
	m.live_at = now
	allocator := windows[m.window].ctx.allocator
	if text := usecases.hold_live_text(app.services, m.root, context.temp_allocator); text != m.live_text {
		hold_put_text(&m.live_text, text, m.window)
		usecases.hold_live_delete(&m.live, allocator)
		m.live = usecases.hold_live_parse(m.root, text, allocator)
		ui.again = true
	}
	message, answered := usecases.hold_live_answer(&m.live, m.request)
	if answered {
		hold_put_text(&m.answer, message, m.window)
		if message != "" {
			// Another window may have been answered after this one.
			hold_put_text(&m.live.message, message, m.window)
		}
	}
	switch {
	case m.movie != "" && answered:
		hold_put_text(&m.movie, "", m.window)
		hold_put_text(&m.request, "", m.window)
		ui.again = true
		return m.answer != "" ? .None : m.joining ? .Added : .Switched
	case m.movie != "":
		if now - m.asked_at > MOVIE_SWITCH_PATIENCE {
			usecases.hold_ask_back(app.services, m.root, m.request)
			hold_put_text(&m.movie, "", m.window)
			hold_put_text(&m.request, "", m.window)
			hold_put_text(&m.note, "s&box did not answer. Look whether it is busy or closed.", m.window)
			ui.again = true
		}
	case answered:
		hold_put_text(&m.asked, "", m.window)
		hold_put_text(&m.request, "", m.window)
		ui.again = true
		return .Answered
	case m.asked != "" && now - m.asked_at > patience:
		usecases.hold_ask_back(app.services, m.root, m.request)
		hold_put_text(&m.asked, "", m.window)
		ui.again = true
		return .Silent
	}
	return .None
}

// Whether s&box has a character that can be used.
movie_ready :: proc(m: ^Movie_Link) -> bool {
	for c in m.live.characters {
		if c.folder != "" {
			return true
		}
	}
	return false
}

// What to do while no character is in the movie.
movie_first_step :: proc(m: ^Movie_Link) -> string {
	if m.live.message != "" {
		return m.live.message
	}
	return len(m.live.characters) > 0 ? "Click a character to add it to the movie." : "Drag a character into the scene in s&box."
}

// ---- the panel --------------------------------------------------------------------------------

// What to do next. With marks it can be clicked, which is reported.
movie_step_panel :: proc(text: string, level: Glyph, note: string, marks := 0) -> bool {
	t := ui.theme
	id := clay.ID("hold-step")
	fill := t.header
	#partial switch level {
	case .Error:
		fill = t.error_surface
	case .Warning:
		fill = t.warning_surface
	case .Success:
		fill = t.success_surface
	case .Info:
		fill = t.info_surface
	}
	inside := px(MOVIE_PANEL_WIDTH - 2 * SPACE_3 - 2 * SPACE_2)
	if clay.UI()({layout = {sizing = {grow(), fit()}, padding = pad(SPACE_3, SPACE_2), childGap = pxu(SPACE_1), layoutDirection = .TopToBottom}}) {
		if clay.UI(id)({
			layout = {sizing = {grow(), fit()}, padding = pad(SPACE_2, SPACE_2), childGap = pxu(2), layoutDirection = .TopToBottom},
			backgroundColor = marks > 0 && hovered(id) ? t.hover : fill,
			cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		}) {
			label(break_long_words(text, .Semibold, pxu(SIZE_BODY), inside), level == .Error ? t.error : t.text, SIZE_BODY, .Semibold)
			if marks > 0 {
				label("Click here to go to the next one.", t.text_muted, SIZE_SMALL)
			}
		}
		if note != "" {
			label(break_long_words(note, .Regular, pxu(SIZE_SMALL), inside), t.text_muted, SIZE_SMALL)
		}
	}
	return marks > 0 && clicked(id)
}

// Sliders and short lists take the wheel for themselves; over them it scrolls
// the panel ("hold-panel") too.
movie_panel_scroll :: proc(m: ^Movie_Link) {
	id := clay.ID("hold-panel")
	data := clay.GetScrollContainerData(id)
	if !data.found {
		return
	}
	if ui.wheel.y != 0 && data.scrollPosition.y == m.scrolled && hovered(id) {
		inner := false
		for inside in ([5]clay.ElementId{clay.ID("hold-list"), clay.ID("hold-clips"), clay.ID("hold-outside-list"), clay.ID("hold-moves"), clay.ID("hold-movies", 1)}) {
			list := clay.GetScrollContainerData(inside)
			inner ||= list.found && hovered(inside) && list.contentDimensions.height > list.scrollContainerDimensions.height + 1
		}
		if !inner {
			room := max(data.contentDimensions.height - data.scrollContainerDimensions.height, 0)
			data.scrollPosition.y = clamp(m.scrolled + ui.wheel.y * px(60), -room, 0)
			ui.again = true
		}
	}
	m.scrolled = data.scrollPosition.y
	// How much of the panel is seen, and where that is.
	panel := clay.GetElementData(id).boundingBox
	if tall := data.contentDimensions.height; tall > panel.height + 1 && panel.height > 0 {
		size := max(panel.height * panel.height / tall, px(24))
		down := clamp(-m.scrolled / (tall - panel.height), 0, 1) * (panel.height - size)
		if clay.UI()({
			layout = {sizing = {fixed(4), clay.SizingFixed(size)}},
			floating = {attachTo = .Root, offset = {panel.x + panel.width - px(6), panel.y + down}, zIndex = 5, pointerCaptureMode = .Passthrough},
			backgroundColor = ui.theme.border_strong,
			cornerRadius = clay.CornerRadiusAll(px(2)),
		}) {}
	}
}

// The project and its button for Movie Maker. Gives the path that was typed.
movie_project_panel :: proc(m: ^Movie_Link, browse: Dialog, hint: string) -> (typed: string, changed: bool) {
	if row() {
		if field("hold-project", &m.project, "Project folder", path = true) {
			typed, changed = strings.clone(field_text(&m.project), context.temp_allocator), true
		}
		if button("hold-browse", "Browse…") {
			dialog_open_folder(browse, m.root)
		}
	}
	if m.root == "" {
		muted(hint, SIZE_SMALL)
		return
	}
	switch m.button {
	case .Installed:
		label("Hold item is in this project's Movie Maker.", ui.theme.success, SIZE_SMALL)
		if button("hold-uninstall", "Remove from Movie Maker") {
			error := usecases.hold_button_remove(app.services, m.root)
			m.button = usecases.hold_button(app.services, m.root)
			hold_put_text(&m.note, error != "" ? error : "Removed. Your holds are kept.", m.window)
		}
	case .Missing, .Old:
		if button("hold-install", m.button == .Old ? "Update in Movie Maker" : "Add to Movie Maker", .Primary) {
			error := usecases.hold_button_install(app.services, m.root)
			m.button = usecases.hold_button(app.services, m.root)
			hold_put_text(&m.note, error != "" ? error : "Added. s&box now has a Toolgun menu. Restart s&box if you do not see it.", m.window)
		}
	}
	return
}

// A list longer than this scrolls and can be searched.
MOVIE_LIST_ROWS :: 8

// As high as its rows; a longer one shows half a row, so it is seen to scroll.
hold_list_box :: proc(rows: int) -> clay.ElementDeclaration {
	height := rows > MOVIE_LIST_ROWS ? MOVIE_LIST_ROWS + .5 : f32(rows)
	return {layout = {sizing = {grow(), clay.SizingFixed(px(height * ROW_HEIGHT))}, layoutDirection = .TopToBottom}, clip = {vertical = true, childOffset = clay.GetScrollOffset()}}
}

@(private = "file")
movie_matches :: proc(search: string, names: ..string) -> bool {
	for n in names {
		if strings.contains(strings.to_lower(n, context.temp_allocator), search) {
			return true
		}
	}
	return search == ""
}

// The clips of a file, the chosen one marked. Gives the one clicked, or -1.
movie_clip_list :: proc(names: []string, chosen: int, search: ^Field = nil) -> (picked: int) {
	picked = -1
	section_label("Clips")
	needle := ""
	if search != nil && len(names) > MOVIE_LIST_ROWS {
		field("hold-clip-search", search, fmt.tprintf("Search %d clips", len(names)))
		needle = strings.to_lower(strings.trim_space(field_text(search)), context.temp_allocator)
	}
	found := 0
	for name in names {
		found += movie_matches(needle, name) ? 1 : 0
	}
	if found == 0 {
		muted("No clip matches.", SIZE_SMALL)
		return
	}
	if clay.UI(clay.ID("hold-clips"))(hold_list_box(found)) {
		for name, i in names {
			if !movie_matches(needle, name) {
				continue
			}
			row_id := clay.ID("hold-clip", u32(i))
			if clicked(row_id) && hovered(clay.ID("hold-panel")) && i != chosen {
				picked = i
			}
			if clay.UI(row_id)(list_row(row_id, i == chosen)) {
				label(name, ui.theme.text, wrap = .None)
			}
		}
	}
	return
}

// The movie s&box shows, on a drop-down of all movies of the project with their
// scenes; choosing one opens it there. Nothing is shown while there is only one.
// Every Movie Maker tool has it above its characters.
movie_picker :: proc(m: ^Movie_Link) {
	movies := m.live.movies
	if len(movies) == 0 || len(movies) == 1 && movies[0].current {
		return
	}
	names := make([]string, len(movies), context.temp_allocator)
	scenes := make([]string, len(movies), context.temp_allocator)
	at := -1
	for movie, i in movies {
		names[i], scenes[i] = movie.name, movie.scene
		if m.movie != "" && !m.joining ? movie.id == m.movie : movie.current {
			at = i
		}
	}
	section_label("Movie")
	before := at
	if choice_menu(&m.movie_list, "hold-movies", &m.movie_open, names, &at, MOVIE_PANEL_WIDTH - 2 * SPACE_3, scenes, "Choose a movie") && at != before && m.movie == "" && m.asked == "" {
		movie_switch(m, movies[at].id)
	}
	switch {
	case m.movie != "" && !m.joining:
		muted("Opening it in s&box…", SIZE_SMALL)
	case at >= 0:
		muted(fmt.tprintf("In the scene %s. %d movies in this project.", scenes[at], len(movies)), SIZE_SMALL)
	}
}

// The characters of the movie in s&box, then the entries that are only here.
// chosen is marked, and the asked one says waiting. Gives the folder that was
// clicked and whether it is in the movie. said is not said here again.
movie_characters_panel :: proc(m: ^Movie_Link, entries: []usecases.Hold_Entry, chosen, waiting: string, said := "") -> (picked: string, in_movie: bool) {
	live := m.live_text != ""
	Row :: struct {
		name, holds, folder: string,
		live:                bool,
	}
	rows := make([dynamic]Row, context.temp_allocator)
	outside := make([dynamic]usecases.Hold_Live_Character, context.temp_allocator)
	why := ""
	for c in m.live.characters {
		if c.folder != "" {
			append(&rows, Row{c.name, c.holds, c.folder, true})
		} else {
			append(&outside, c)
			why = c.why
		}
	}
	// Characters opened before that are not in what is open now.
	for e in entries {
		listed := false
		for r in rows[:len(rows)] {
			listed ||= r.folder == e.folder
		}
		if !listed {
			append(&rows, Row{name = e.title, folder = e.folder})
		}
	}
	section_label(live ? "Characters in s&box" : "Characters")
	search := ""
	if len(rows) + len(outside) > MOVIE_LIST_ROWS {
		field("hold-search", &m.search, fmt.tprintf("Search %d characters", len(rows) + len(outside)))
		search = strings.to_lower(strings.trim_space(field_text(&m.search)), context.temp_allocator)
	}
	found := 0
	for r in rows {
		found += movie_matches(search, r.name, r.holds) ? 1 : 0
	}
	if found > 0 {
		if clay.UI(clay.ID("hold-list"))(hold_list_box(found)) {
			for r, i in rows {
				if !movie_matches(search, r.name, r.holds) {
					continue
				}
				row_id := clay.ID("hold-character", u32(i))
				// Rows scrolled out of the panel are not under the pointer.
				if clicked(row_id) && hovered(clay.ID("hold-panel")) && m.asked == "" && m.movie == "" && !m.movie_open && (r.live || r.folder != chosen) {
					picked, in_movie = r.folder, r.live
				}
				if clay.UI(row_id)(list_row(row_id, r.folder == chosen)) {
					label(r.name, ui.theme.text, wrap = .None)
					if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
					note := r.folder == m.asked ? waiting : r.live ? r.holds : live ? "Not open" : ""
					if note != "" {
						label(note, ui.theme.text_muted, SIZE_SMALL, wrap = .None)
					}
				}
			}
		}
	}
	missing := 0
	for c in outside {
		missing += movie_matches(search, c.name) ? 1 : 0
	}
	if missing > 0 {
		// Without one in the movie yet, the others are what there is to click.
		first := len(rows) == 0
		if !first && button("hold-outside", fmt.tprintf(m.outside ? "Hide the %d not in the movie" : "%d not in the movie", missing)) {
			m.outside = !m.outside
		}
		if m.outside || first || search != "" {
			muted(why, SIZE_SMALL)
			if clay.UI(clay.ID("hold-outside-list"))(hold_list_box(missing)) {
				for c, i in outside {
					if !movie_matches(search, c.name) {
						continue
					}
					row_id := clay.ID("hold-outside-character", u32(i))
					if clicked(row_id) && hovered(clay.ID("hold-panel")) && c.object != "" && m.movie == "" && m.asked == "" && !m.movie_open {
						movie_switch(m, c.object, adding = true)
					}
					if clay.UI(row_id)(list_row(row_id, false)) {
						label(c.name, ui.theme.text_muted, wrap = .None)
						if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
						if m.joining && m.movie == c.object && c.object != "" {
							label("Adding…", ui.theme.text_muted, SIZE_SMALL, wrap = .None)
						}
					}
				}
			}
		}
	}
	switch {
	case search != "" && found + missing == 0:
		muted("No character matches.", SIZE_SMALL)
	case m.live.message != "":
		if m.live.message != said {
			muted(m.live.message, SIZE_SMALL)
		}
	case live && len(rows) + len(outside) == 0:
		muted("No character with two arms in this scene.", SIZE_SMALL)
	case !live && len(rows) == 0 && m.button != .Installed:
		muted("The characters of your movie show here once Hold item is in Movie Maker.", SIZE_SMALL)
	case !live && m.button == .Installed:
		muted("Open this project in s&box to see the characters of your movie here.", SIZE_SMALL)
	}
	return
}
