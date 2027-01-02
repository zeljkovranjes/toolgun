package main

import "core:hash"
import "core:mem/virtual"
import "core:path/filepath"
import "core:strings"

import sdl "vendor:sdl3"

import "../domain"
import "../usecases"
import clay "../vendor/clay"

// A field for a name or a path. A few letters list what there is, the one
// picked with the arrows and Enter or Tab, or with a click. What was used last
// comes first while it is empty. A name that does not exist keeps standing as
// it was typed, with the nearest one under it to take with a click.
Suggest_Kind :: usecases.Suggest_Kind

@(private = "file")
SUGGEST_RECENT :: 6
// How many names a frame looks through at most.
@(private = "file")
SUGGEST_A_FRAME :: 12_000

@(private = "file")
Suggesting :: struct {
	// The field it is for, and what it was last typed into.
	field:     u32,
	window:    Window,
	arena:     virtual.Arena,
	search:    domain.Suggest_Search,
	typed:     string,
	// The index it goes through, and the window's own names of it.
	index:     ^domain.Suggest_Index,
	own:       domain.Suggest_Index,
	own_of:    u64,
	recent:    []string,
	at:        int,
	open:      bool,
	// The last change was a name taken, not typed.
	taken:     bool,
	// The line under it is there since the field was left.
	told:      bool,
}

@(private = "file")
state: Suggesting

// The names of the open project and the install, read by a job.
Suggest_Files :: struct {
	names:   usecases.Suggest_Names,
	others:  []string,
}

@(private = "file")
files: struct {
	shown, looking: ^Job,
	// What they were read of, and when.
	project, engine: string,
	beside:  string,
	version: int,
	at:      u64,
}

suggest_job_run :: proc(job: ^Job, s: usecases.Services) {
	engine := job.engine.? or_else {}
	job.suggest.names = usecases.suggest_names(s, job.folder, engine.path, job.suggest.others, &job.progress)
	job.ok = true
}

suggest_poll :: proc() {
	if job_done(files.looking) {
		job_drop(&files.shown)
		files.shown, files.looking = files.looking, nil
		files.version += 1
		state.field, state.index = 0, nil
		for &w in windows {
			w.again = true
		}
	}
}

// Reads the names again when they are of another project, another place or an
// older time. Only while a field that needs them has the keys.
@(private = "file")
suggest_read :: proc() {
	project := project_directory()
	engine, _ := app.engine.?
	beside := window_file_folder()
	same := project == files.project && engine.path == files.engine && beside == files.beside
	if files.looking != nil || same && files.shown != nil && sdl.GetTicks() - files.at < 60_000 {
		return
	}
	kept := windows[.Main].ctx.allocator
	if !same {
		files.project, files.engine, files.beside = strings.clone(project, kept), strings.clone(engine.path, kept), strings.clone(beside, kept)
	}
	files.at = sdl.GetTicks()
	job := job_new(.Suggest_Names)
	job.folder = job_text(job, project)
	job.engine = app.engine
	if beside != "" && (project == "" || !strings.has_prefix(beside, project)) {
		job.suggest.others = job_strings(job, {beside})
	}
	files.looking = job_go(job)
}

// The folder of the file the window has open: what is beside it is likely.
@(private = "file")
window_file_folder :: proc() -> string {
	path := ui.work.file
	return path == "" ? "" : filepath.dir(path)
}

// A save path is its folder, which is suggested, and its name, which stays.
@(private = "file")
suggest_split :: proc(kind: Suggest_Kind, text: string) -> (root, query, tail: string) {
	query = text
	if kind != .Save_Path && kind != .Folder {
		return
	}
	query, _ = strings.replace_all(text, "\\", "/", context.temp_allocator)
	if kind == .Save_Path {
		cut := strings.last_index_byte(query, '/') + 1
		query, tail = query[:cut], query[cut:]
	}
	query = strings.trim_suffix(query, "/")
	if project := project_directory(); project != "" {
		assets := fmt_tprint(project, "/Assets")
		plain, _ := strings.replace_all(assets, "\\", "/", context.temp_allocator)
		if query == plain {
			return fmt_tprint(assets, "/"), "", tail
		}
		if strings.has_prefix(query, plain) && query[len(plain)] == '/' {
			return fmt_tprint(assets, "/"), query[len(plain) + 1:], tail
		}
	}
	return
}

@(private = "file")
suggest_recent_key :: proc(kind: Suggest_Kind) -> string {
	@(static, rodata) keys := #partial [Suggest_Kind]string{.Save_Path = "recent.folder", .Folder = "recent.folder", .Surface = "recent.surface", .Sound = "recent.sound", .Material = "recent.material", .Model = "recent.model", .Prefab = "recent.prefab", .Animation = "recent.animation", .Video = "recent.video"}
	return keys[kind]
}

@(private = "file")
suggest_remember :: proc(kind: Suggest_Kind, name: string) {
	key := suggest_recent_key(kind)
	if key == "" || name == "" {
		return
	}
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, name)
	rest, count := gui_setting(key), 1
	for old in strings.split_iterator(&rest, "\n") {
		if old != name && count < SUGGEST_RECENT {
			strings.write_byte(&b, '\n')
			strings.write_string(&b, old)
			count += 1
		}
	}
	gui_set(key, strings.to_string(b))
}

// names are the window's own, for .Own; they are kept and indexed once for as
// long as they stay the same. needs says the name has to exist, so one that does not is marked.
suggest_field :: proc(id: string, f: ^Field, kind: Suggest_Kind, placeholder := "", names: []string = nil, needs := true, invalid := false) -> (changed: bool) {
	eid := clay.ID(id)
	s := &state
	before := len(f.text)
	s.taken = false
	// Its own tip is about the field, not about what stands under it.
	defer ui.explains = eid
	if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_1), layoutDirection = .TopToBottom}}) {
		changed = field(id, f, placeholder, invalid = invalid, path = kind != .Own && kind != .Surface)
		mine := s.field == eid.id && s.window == ui.kind
		if ui.focus != eid.id || ui.inert {
			if mine {
				s.open = false
			}
			text := strings.trim_space(field_text(f))
			if mine && needs && text != "" && suggest_line(id, f, kind, text) {
				changed = true
			}
			return
		}
		s.told = false
		if !mine || changed || kind == .Own && s.own_of != suggest_names_key(names) {
			suggest_begin(eid.id, f, kind, names, opens = mine || before != len(f.text) || ui.pressed)
		}
		if s.index != nil && !domain.suggest_step(s.index, &s.search, SUGGEST_A_FRAME) {
			ui.again = true
		}
		if suggest_list(eid, f, kind) {
			changed = true
		}
	}
	return
}

@(private = "file")
suggest_names_key :: proc(names: []string) -> (key: u64) {
	if len(names) == 0 {
		return
	}
	key = u64(len(names))
	for at in ([3]int{0, len(names) / 2, len(names) - 1}) {
		key = hash.fnv64a(transmute([]u8)names[at], key)
	}
	return
}

@(private = "file")
suggest_begin :: proc(field_id: u32, f: ^Field, kind: Suggest_Kind, names: []string, opens: bool) {
	s := &state
	if s.field != field_id || s.window != ui.kind || kind == .Own && s.own_of != suggest_names_key(names) {
		virtual.arena_free_all(&s.arena)
		s.own, s.own_of, s.index = {}, 0, nil
		s.field, s.window = field_id, ui.kind
		if kind == .Own {
			// What they are asked with lives for a frame, or as long as the job that read them.
			allocator := virtual.arena_allocator(&s.arena)
			own := make([]string, len(names), allocator)
			for name, i in names {
				own[i] = strings.clone(name, allocator)
			}
			s.own = domain.suggest_index(own, allocator)
			s.own_of = suggest_names_key(names)
		}
	}
	if kind != .Own {
		suggest_read()
	}
	switch {
	case kind == .Own:
		s.index = &s.own
	case files.shown != nil:
		s.index = &files.shown.suggest.names[kind]
	case:
		s.index = nil
	}
	context.allocator = virtual.arena_allocator(&s.arena)
	_, query, _ := suggest_split(kind, strings.trim_space(field_text(f)))
	s.typed = domain.suggest_plain(query)
	s.search = domain.suggest_start(s.typed)
	s.at = -1
	s.open = opens
	ui.again = true
}

@(private = "file")
suggest_take :: proc(f: ^Field, kind: Suggest_Kind, name: string) {
	root, _, tail := suggest_split(kind, strings.trim_space(field_text(f)))
	picked := name
	if kind == .Save_Path {
		picked = fmt_tprint(filepath.is_abs(name) ? "" : root, name, "/", tail)
	} else if kind == .Folder && !filepath.is_abs(name) {
		picked = fmt_tprint(root, name)
	}
	picked = strings.clone(picked, context.temp_allocator)
	field_set(f, picked)
	suggest_remember(kind, name)
	state.open, state.taken = false, true
	state.at = -1
	ui.again = true
}

// The list under the field, while it has the keys.
@(private = "file")
suggest_list :: proc(eid: clay.ElementId, f: ^Field, kind: Suggest_Kind) -> (changed: bool) {
	s := &state
	t := ui.theme
	if !s.open {
		if key_pressed(sdl.K_DOWN) {
			s.open = true
			ui.again = true
		}
		return
	}
	shown: [domain.SUGGEST_MOST + SUGGEST_RECENT]string
	count, recent := 0, 0
	if s.typed == "" {
		rest := gui_setting(suggest_recent_key(kind))
		for name in strings.split_iterator(&rest, "\n") {
			if name != "" && recent < SUGGEST_RECENT {
				shown[count] = name
				count += 1
				recent += 1
			}
		}
	}
	if s.index != nil {
		found: for m in s.search.best[:s.search.count] {
			name := s.index.names[m.index]
			for other in shown[:recent] {
				if other == name {
					continue found
				}
			}
			if count < domain.SUGGEST_MOST {
				shown[count] = name
				count += 1
			}
		}
	}
	// Nothing more to say once the name is the one there is.
	if count == 0 || count == 1 && s.typed != "" && domain.suggest_plain(shown[0], context.temp_allocator) == s.typed {
		s.at = -1
		return
	}
	s.at = min(s.at, count - 1)
	picked := -1
	switch {
	case key_pressed(sdl.K_DOWN):
		s.at = min(s.at + 1, count - 1)
	case key_pressed(sdl.K_UP):
		s.at = max(s.at - 1, -1)
	case s.at >= 0 && (key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_KP_ENTER) || key_pressed(sdl.K_TAB)):
		picked = s.at
	case key_pressed(sdl.K_ESCAPE):
		s.open = false
		return
	}
	panel := clay.ID("suggest-list")
	face := clay.GetElementData(eid).boundingBox
	tall := px(f32(count * ROW_HEIGHT + 2 * SPACE_1))
	above := face.y + face.height + tall > ui.height && face.y > tall
	width := max(face.width, px(200))
	right := face.x + width > ui.width
	attachment := clay.FloatingAttachPoints{element = above ? (right ? .RightBottom : .LeftBottom) : right ? .RightTop : .LeftTop, parent = above ? (right ? .RightTop : .LeftTop) : right ? .RightBottom : .LeftBottom}
	if clay.UI(panel)({
		layout = {sizing = {clay.SizingFixed(width), fit()}, padding = pad(0, SPACE_1), layoutDirection = .TopToBottom},
		floating = {attachTo = .ElementWithId, parentId = eid.id, attachment = attachment, offset = {0, above ? -px(2) : px(2)}, zIndex = 60},
		backgroundColor = t.raised,
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		border = {color = t.border_strong, width = clay.BorderOutside(1)},
	}) {
		for name, i in shown[:count] {
			row_id := clay.ID("suggest-row", u32(i))
			if clay.UI(row_id)(list_row(row_id, i == s.at)) {
				label(elide(name, .Regular, pxu(SIZE_SMALL), width - 2 * px(SPACE_2), from_start = true), t.text, SIZE_SMALL, wrap = .None)
			}
			// On the way down: the field loses the keys with it.
			if ui.pressed && hovered(row_id) {
				picked = i
			}
		}
	}
	if picked >= 0 {
		suggest_take(f, kind, shown[picked])
		ui.pressed, ui.released = false, false
		return true
	}
	return
}

// Under a field that was left with a name there is not: the nearest there is.
@(private = "file")
suggest_line :: proc(id: string, f: ^Field, kind: Suggest_Kind, text: string) -> (changed: bool) {
	s := &state
	_, query, _ := suggest_split(kind, text)
	if s.index == nil || len(s.index.names) == 0 || query == "" || domain.suggest_has(s.index, query) {
		return
	}
	plain := domain.suggest_plain(query, context.temp_allocator)
	if plain != s.typed {
		return
	}
	if !domain.suggest_step(s.index, &s.search, SUGGEST_A_FRAME) {
		ui.again = true
		return
	}
	if !s.told && ui.down {
		// The press that left the field is on something below it, which stays
		// under the pointer until the button is up.
		return
	}
	s.told = true
	// A new folder is made; only a slip in the name of one is told.
	near := s.search.closest
	if near < 0 && s.search.count > 0 && kind != .Save_Path && kind != .Folder {
		near = int(s.search.best[0].index)
	}
	if near < 0 {
		if kind != .Save_Path && kind != .Folder {
			muted("There is none by that name.", SIZE_SMALL)
		}
		return
	}
	name := s.index.names[near]
	room := element_width(clay.ID(id)) - text_width("Did you mean ", .Regular, pxu(SIZE_SMALL)) - px(SPACE_2)
	if row(0) {
		muted("Did you mean ", SIZE_SMALL)
		if link(id, elide(name, .Regular, pxu(SIZE_SMALL), max(room, px(60)), from_start = true), 7, SIZE_SMALL) {
			suggest_take(f, kind, name)
			changed = true
		}
		muted("?", SIZE_SMALL)
	}
	return
}

// Whether the field just drawn was given a whole name from its list, and is not
// only being typed in.
suggest_taken :: proc() -> bool {
	return state.taken
}

// Whether Tab is for the list: it takes the name picked there.
suggest_takes_tab :: proc() -> bool {
	return state.open && state.at >= 0 && state.window == ui.kind && state.field == ui.focus
}
