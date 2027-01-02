package main

import "core:fmt"
import "core:hash"
import "core:mem/virtual"
import "core:path/filepath"
import "core:slice"
import "core:strings"

import "../domain"
import "../usecases"
import clay "../vendor/clay"

// Stock clips: the animations that come with s&box, put on the user's own
// character. On the left what they do, in plain words, one row for the eight
// directions of a walk; a click plays it on the character, ticks are what the
// button adds. What it comes from is the model of an animation graph of the
// install (usecases.stock_animations), opened as the Retargeter's source, so
// the preview, the saving and the result are the Retargeter's own.

Stock_Picker :: struct {
	open:       bool,
	job:        ^Job,
	engine_for: string,
	list:       List,
	rows:       []domain.Stock_Row,
	arena:      virtual.Arena,
	// Of a row: whether it is ticked, and how many of its clips the character
	// has; of a clip of the catalog: whether it is ticked.
	on:         [dynamic]bool,
	have:       [dynamic]int,
	ticked:     [dynamic]bool,
	// What the rows were made of, to make them again when it is another.
	made:       Stock_Made,
	version:    int,
	count:      int,
	// The models the clips come from, and the one shown.
	sources:    [dynamic]Stock_Source,
	source:     int,
	source_set: bool,
	loops:      bool,
	parts:      bool,
	once:       bool,
	fine_shut:  bool,
	selected:   int,
	variant:    int,
	// The clip to play once its model is open.
	pending:    string,
	// What was open before, for closing without having taken anything, and what
	// was set for it.
	before:     string,
	aside:      Stock_Aside,
}

// What was set for an animation while stock clips are shown in its place. It
// gets it back when it is opened again.
Stock_Aside :: struct {
	path:    string,
	// Of its clips' and bones' names: a file that changed is another.
	names:   u64,
	picked:  []bool,
	clip:    int,
	time:    f32,
	edits:   []Clip_Edits,
	splits:  []Clip_Split,
	mapping: domain.Bone_Mapping,
	preset:  string,
	edited:  bool,
}

@(private = "file")
Stock_Source :: struct {
	name, graph, model, file: string,
}

@(private = "file")
Stock_Made :: struct {
	job, target:        ^Job,
	source:             int,
	loops, parts, once: bool,
}

stock_picker: Stock_Picker

stock_picker_shown :: proc() -> bool {
	return stock_picker.open
}

stock_picker_start :: proc() {
	p := &stock_picker
	s := &app.retarget
	p.open, p.selected, p.fine_shut = true, -1, true
	for name, group in domain.STOCK_GROUP_NAMES {
		list_fold(&p.list, name, group != .Walk)
	}
	delete(p.before, ui.ctx.allocator)
	p.before = strings.clone(s.rigs[.Source].path, ui.ctx.allocator)
	// Onto a model of the user's own they go into that model.
	if target := s.rigs[.Target].path; s.output_path == "" && s.target_index < 0 && !s.protected_target && !s.rigger_target && strings.equal_fold(filepath.ext(target), ".vmdl") {
		s.output_mode = .Existing
		retarget_dialog_answer(.Retarget_Output, target)
	}
	stock_picker_load()
	windows[.Retarget].again = true
}

stock_picker_close :: proc() {
	p := &stock_picker
	p.open = false
	ui.again = true
	// Nothing was taken: what was open is open again.
	if p.count == 0 && p.before != "" && p.before != app.retarget.rigs[.Source].path {
		retarget_open_source(p.before)
	}
}

// Everything it holds, with the window.
stock_picker_drop :: proc() {
	job_drop(&stock_picker.job)
	virtual.arena_destroy(&stock_picker.arena)
	stock_picker = {}
}

@(private = "file")
stock_picker_load :: proc(again := false) {
	p := &stock_picker
	engine_path := ""
	if engine, ok := app.engine.?; ok {
		engine_path = engine.path
	}
	if !again && p.job != nil && (engine_path == "" || p.engine_for == engine_path) {
		return
	}
	job_drop(&p.job)
	p.rows, p.made = nil, {}
	delete(p.pending, ui.ctx.allocator)
	p.pending = ""
	if p.engine_for != engine_path {
		clear(&p.ticked)
		delete(p.engine_for, ui.ctx.allocator)
		p.engine_for = strings.clone(engine_path, ui.ctx.allocator)
	}
	job := job_new(.Stock_List)
	job.engine = app.engine
	job.stock_once = p.once
	p.job = job_go(job)
}

// True while the list is still being read (for shots).
stock_picker_busy :: proc() -> bool {
	stock_shot_step()
	return stock_picker.open && stock_picker.job != nil && !job_done(stock_picker.job)
}

// The catalog once read.
@(private = "file")
stock_catalog :: proc() -> ^usecases.Stock_Catalog {
	p := &stock_picker
	if p.job == nil || !job_done(p.job) || !p.job.ok {
		return nil
	}
	return &p.job.stock
}

// The rows, made again when what they show is another.
@(private = "file")
stock_rows_make :: proc(c: ^usecases.Stock_Catalog) {
	p := &stock_picker
	s := &app.retarget
	target := &s.rigs[.Target]
	if p.made.job != p.job {
		clear(&p.sources)
		for a in c.animations {
			known := a.model_file == ""
			for source in p.sources {
				known ||= source.file == a.model_file
			}
			if !known {
				append(&p.sources, Stock_Source{stock_source_name(a), a.graphs[0], a.model, a.model_file})
			}
		}
		resize(&p.ticked, len(c.animations))
	}
	if !p.source_set {
		// By the body it goes on: the Citizen's for a Citizen, else the human's.
		citizen := strings.contains(strings.to_lower(target.path, context.temp_allocator), "models/citizen/")
		p.source = 0
		for source, i in p.sources {
			if source.name == (citizen ? "Citizen" : "Human") {
				p.source = i
			}
		}
	}
	p.source = clamp(p.source, 0, max(len(p.sources) - 1, 0))
	made := Stock_Made{p.job, target.shown, p.source, p.loops, p.parts, p.once}
	if made == p.made || len(p.sources) == 0 {
		return
	}
	p.made = made
	p.version += 1
	p.selected = -1
	names := make([]string, len(c.animations), context.temp_allocator)
	leave := make([]bool, len(c.animations), context.temp_allocator)
	for a, i in c.animations {
		names[i] = a.name
		leave[i] = a.model_file != p.sources[p.source].file || p.loops && !a.looping || !p.parts && (a.additive || domain.stock_is_part(a.name)) || p.once && a.duplicate >= 0
	}
	virtual.arena_free_all(&p.arena)
	p.rows = domain.stock_rows(names, leave, virtual.arena_allocator(&p.arena))
	resize(&p.on, len(p.rows))
	resize(&p.have, len(p.rows))
	there := make(map[string]bool, 0, context.temp_allocator)
	if source := rig_source(target); source != nil && s.target_index < 0 {
		for clip in source.clips {
			there[strings.to_lower(clip.name, context.temp_allocator)] = true
		}
	}
	for row, i in p.rows {
		p.on[i], p.have[i] = true, 0
		for clip in row.clips {
			if strings.to_lower(names[clip], context.temp_allocator) in there {
				p.have[i] += 1
				p.ticked[clip] = false
			}
			p.on[i] &&= p.ticked[clip]
		}
	}
	stock_picks()
}

// The rows that are ticked and not on the character yet.
stock_ticked :: proc() -> (n: int) {
	p := &stock_picker
	for row, i in p.rows {
		n += i < len(p.on) && p.on[i] && p.have[i] < len(row.clips) ? 1 : 0
	}
	return
}

// "Human" for the human's own graph, else the graph's name.
@(private = "file")
stock_source_name :: proc(a: usecases.Stock_Animation) -> string {
	model := strings.to_lower(a.model, context.temp_allocator)
	switch {
	case strings.contains(model, "citizen_human"):
		return "Human"
	case strings.contains(model, "models/citizen/"):
		return "Citizen"
	}
	return filepath.stem(filepath.base(a.graphs[0]))
}

// The ticked rows as the picked clips of the open source, those the character
// has left out.
@(private = "file")
stock_picks :: proc() {
	p := &stock_picker
	c := stock_catalog()
	if c == nil {
		return
	}
	p.count = 0
	rig := &app.retarget.rigs[.Source]
	picks := make(map[string]bool, 0, context.temp_allocator)
	for row, i in p.rows {
		for clip in row.clips {
			p.ticked[clip] = p.on[i]
			if p.on[i] && p.have[i] < len(row.clips) {
				picks[strings.to_lower(c.animations[clip].name, context.temp_allocator)] = true
			}
		}
	}
	p.count = len(picks)
	if rig.shown == nil || len(p.sources) == 0 || rig.shown.source.path != p.sources[p.source].file {
		if p.count > 0 {
			stock_source_open("")
		}
		return
	}
	for clip, k in rig.shown.source.clips {
		rig.picked[k] = strings.to_lower(clip.name, context.temp_allocator) in picks
	}
}

@(private = "file")
stock_names :: proc(source: ^usecases.Retarget_Source) -> (key: u64) {
	key = 1
	for clip in source.clips {
		key = hash.fnv64a(transmute([]u8)clip.name, (key ~ 1) * 1099511628211)
	}
	for bone in source.skeleton.bones {
		key = hash.fnv64a(transmute([]u8)bone.name, (key ~ 2) * 1099511628211)
	}
	return
}

// Keeps what is set for the open animation, which makes way for stock clips.
@(private = "file")
stock_set_aside :: proc(rig: ^Retarget_Rig) {
	p := &stock_picker
	s := &app.retarget
	if rig.shown == nil || rig.shown.path != p.before {
		return
	}
	for source in p.sources {
		if source.file == rig.shown.path {
			return
		}
	}
	context.allocator = ui.ctx.allocator
	a := Stock_Aside {
		path = strings.clone(p.before), names = stock_names(&rig.shown.source), picked = slice.clone(rig.picked[:]), clip = rig.clip, time = rig.time,
		mapping = rig.mapping, preset = strings.clone(rig.preset), edited = rig.edited,
	}
	if s.edits_for == rig.shown {
		a.edits = slice.clone(s.edits[:])
		for &e in a.edits {
			e.done = slice.clone_to_dynamic(e.done[:])
		}
	}
	if s.extras.splits_for == rig.shown {
		a.splits = slice.clone(s.extras.splits[:])
		for &split in a.splits {
			split.markers = slice.clone_to_dynamic(split.markers[:])
			split.names = slice.clone_to_dynamic(split.names[:])
			for &name in split.names {
				name.text = slice.clone_to_dynamic(name.text[:])
			}
		}
	}
	p.aside = a
}

// An animation opened: when it is the one that made way, what was set for it
// is set again. Gives the clip that was played and where, or -1.
stock_bring_back :: proc(rig: ^Retarget_Rig) -> (clip: int, time: f32) {
	p := &stock_picker
	s := &app.retarget
	a := p.aside
	clip = -1
	if p.open || a.path == "" {
		return
	}
	p.aside = {}
	if rig.shown.path != a.path || stock_names(&rig.shown.source) != a.names {
		return
	}
	copy(rig.picked[:], a.picked)
	rig.mapping, rig.preset, rig.edited = a.mapping, a.preset, a.edited
	clear(&s.edits)
	append(&s.edits, ..a.edits)
	clear(&s.extras.splits)
	append(&s.extras.splits, ..a.splits)
	s.edits_for, s.extras.splits_for = rig.shown, rig.shown
	return a.clip, a.time
}

// The model the clips are of, as the source; clip plays once it is open.
@(private = "file")
stock_source_open :: proc(clip: string) {
	p := &stock_picker
	rig := &app.retarget.rigs[.Source]
	file := p.sources[p.source].file
	if clip != "" {
		delete(p.pending, ui.ctx.allocator)
		p.pending = strings.clone(clip, ui.ctx.allocator)
	}
	switch {
	case rig.shown != nil && rig.shown.source.path == file && rig.loading == nil:
		stock_play(rig)
	case rig.path != file || rig.loading == nil && !rig.wait_for_install:
		stock_set_aside(rig)
		retarget_open_source(file)
	}
}

@(private = "file")
stock_play :: proc(rig: ^Retarget_Rig) {
	p := &stock_picker
	for clip, k in rig.shown.source.clips {
		if p.pending != "" && strings.equal_fold(clip.name, p.pending) {
			rig_preview_clip(rig, k)
			rig.time, rig.playing = 0, true
			onto := &app.retarget.rigs[.Target]
			onto.time, onto.playing = 0, true
			break
		}
	}
	delete(p.pending, ui.ctx.allocator)
	p.pending = ""
}

// A source model opened: the clip asked for plays, and the ticked ones are its
// picked clips.
stock_picker_rig_shown :: proc(rig: ^Retarget_Rig) {
	p := &stock_picker
	if !p.open || rig != &app.retarget.rigs[.Source] || rig.shown == nil || len(p.sources) == 0 || rig.shown.source.path != p.sources[p.source].file {
		return
	}
	stock_play(rig)
	stock_picks()
}

// Whether there is a character of the user's to put them on.
stock_has_character :: proc() -> bool {
	s := &app.retarget
	return rig_source(&s.rigs[.Target]) != nil && !s.target_default
}

// The character, or the clip as it is while the character's is being made.
stock_view :: proc() {
	s := &app.retarget
	ready := rig_source(&s.rigs[.Target]) != nil && s.preview == nil && s.preview_shown != nil && s.preview_shown.ok && s.rigs[.Source].clip_job == nil
	if ready || rig_source(&s.rigs[.Source]) == nil && rig_source(&s.rigs[.Target]) != nil {
		s.side = .Target
	} else {
		s.side = .Source
	}
}

// The list: on the left, or in the settings where there is no room for both.
stock_list :: proc() {
	p := &stock_picker
	stock_picker_load()
	if row() {
		heading("Stock clips")
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		if close_button("stock-close") || p.open && !ui.inert && act(.Close) {
			stock_picker_close()
			return
		}
	}
	muted("Free animations that come with s&box. Pick some and put them on your character.", SIZE_SMALL)
	c := stock_catalog()
	switch {
	case app.engine == nil && app.install.lookup == nil:
		work_status("They are in the s&box install, and none was found. Choose it in Settings.", .Warning)
		return
	case p.job != nil && !job_done(p.job):
		muted("Reading them…", SIZE_SMALL)
		progress_bar(-1)
		return
	case p.job != nil && !p.job.ok:
		work_status(p.job.error, .Error)
		return
	case c == nil:
		return
	}
	stock_rows_make(c)
	if len(p.rows) == 0 {
		muted(p.loops ? "None of them loops." : "There are none in this install.", SIZE_SMALL)
		return
	}
	starter := true
	for r, i in p.rows {
		starter &&= !r.starter || p.on[i] || p.have[i] == len(r.clips)
	}
	if !starter {
		if link("stock-starter", "Tick a starter set", size = SIZE_SMALL) {
			for r, i in p.rows {
				p.on[i] ||= r.starter && p.have[i] < len(r.clips)
			}
			stock_picks()
		}
		if hovered(clay.ID("stock-starter")) {
			tooltip("Standing, walking, running, a jump and crouching, in every direction there is.", .Regular)
		}
	}
	of := List_Of {
		count = len(p.rows), version = u64(p.version),
		name = proc(_: rawptr, i: int) -> string {return stock_picker.rows[i].title},
		words = proc(_: rawptr, i: int) -> string {return stock_picker.rows[i].words},
		group = proc(_: rawptr, i: int) -> string {return domain.STOCK_GROUP_NAMES[stock_picker.rows[i].group]},
		tick = proc(_: rawptr, i: int) -> ^bool {return &stock_picker.on[i]},
		one = "animation", many = "animations",
	}
	v, open := list_open("stock-clip", &p.list, of, &p.selected)
	if !open {
		return
	}
	for i in v.rows {
		if list_entry(&v, i) {
			r := &p.rows[i]
			note := domain.stock_row_count(r^, context.temp_allocator)
			if p.have[i] == len(r.clips) {
				note = "In it already"
			}
			list_name(&v, i, r.title, note)
			if hovered(clay.ID("stock-clip", u32(i) + 1)) {
				tooltip(stock_row_tip(c, r^), .Regular)
			}
		}
	}
	list_shut(&v)
	if list_chosen(&v, &p.selected) && p.selected >= 0 && !v.ticks {
		p.variant = 0
		stock_source_open(c.animations[p.rows[p.selected].clips[0]].name)
	}
	if v.ticks {
		stock_picks()
	}
}

@(private = "file")
stock_row_tip :: proc(c: ^usecases.Stock_Catalog, r: domain.Stock_Row) -> string {
	first := c.animations[r.clips[0]]
	more := len(r.clips) > 1 ? fmt.tprintf(" and %d more", len(r.clips) - 1) : ""
	length := first.error == "" ? fmt.tprintf(", %.1f s", first.seconds) : ""
	return fmt_tprint(first.name, more, length, first.looping ? ", loops" : "")
}

// What is chosen, whom it goes on, and the few choices there are.
stock_side :: proc() {
	p := &stock_picker
	s := &app.retarget
	c := stock_catalog()
	if property_row("Character") {
		if button("stock-character", stock_has_character() ? elide_middle(filepath.stem(s.rigs[.Target].path), .Regular, pxu(SIZE_BODY), px(150)) : "Open…") {
			dialog_open_file(.Retarget_Target)
		}
		tip("The model they are put on. Drop another one on the window to change it.")
	}
	if c != nil && p.selected >= 0 && p.selected < len(p.rows) {
		r := &p.rows[p.selected]
		if len(r.clips) > 1 {
			if property_row("Show") {
				names := make([]string, len(r.clips), context.temp_allocator)
				for v, i in r.variants {
					names[i] = v == "" ? "1" : v
				}
				at := clamp(p.variant, 0, len(r.clips) - 1)
				if choices("stock-variant", names, &at, 3) {
					p.variant = at
					stock_source_open(c.animations[r.clips[at]].name)
				}
			}
		}
	}
	if c != nil && disclosure("stock-fine", "Fine-tune", &p.fine_shut) {
		if property_row("Made for") {
			names := make([]string, len(p.sources), context.temp_allocator)
			for source, i in p.sources {
				names[i] = source.name
			}
			if choices("stock-source", names, &p.source, 2) {
				p.source_set = true
			}
			tip("The body they were made on. Chosen by itself: the one most like your character.")
		}
		_ = check("stock-loops", "Only ones that repeat", &p.loops)
		_ = check("stock-parts", "Also parts that go on top of others", &p.parts)
		if check("stock-once", "Leave out doubles", &p.once) {
			stock_picker_load(again = true)
		}
		tip("Compares every clip with the others, which takes a while.")
		if p.count > 0 && link("stock-smart-port", "Add them to its animation graph too…", size = SIZE_SMALL) {
			stock_to_smartport(c)
		}
	}
}

// The ticked clips' asset paths, for Smart Port.
@(private = "file")
stock_to_smartport :: proc(c: ^usecases.Stock_Catalog) {
	p := &stock_picker
	sp := &smart_port
	source := p.sources[p.source]
	smartport_clear_picks()
	for a, i in c.animations {
		if !p.ticked[i] || a.model_file != source.file {
			continue
		}
		for g in a.graphs {
			if g == source.graph {
				append(&sp.only, strings.clone(a.path))
				break
			}
		}
	}
	field_set(&sp.fields[.Source], source.model)
	field_set(&sp.fields[.Graph], source.graph)
	sp.mode = 1
	smartport_start()
}

// ---- shots ---------------------------------------------------------------------
//
//   --stock on           the picker open
//   --stock-search TEXT  its search
//   --stock-tick LIST    names ticked (comma list)
//   --stock-preview NAME that clip previewed once the list is read

@(private = "file")
stock_shot: struct {
	open, search, tick, preview: string,
	done:                        bool,
}

stock_shot_flag :: proc(flag, value: string) {
	switch flag {
	case "--stock":
		stock_shot.open = value
	case "--stock-search":
		stock_shot.search = value
	case "--stock-tick":
		stock_shot.tick = value
	case "--stock-preview":
		stock_shot.preview = value
	}
}

stock_shot_start :: proc() {
	if shot.window != .Retarget || stock_shot.open != "on" {
		return
	}
	if stock_shot.search != "" {
		field_set(&stock_picker.list.filter, stock_shot.search)
	}
	stock_picker_start()
}

// Once the list is read: the shot's ticks and preview.
@(private = "file")
stock_shot_step :: proc() {
	if stock_shot.open != "on" || stock_shot.done {
		return
	}
	c := stock_catalog()
	if c == nil {
		return
	}
	p := &stock_picker
	if len(p.rows) == 0 {
		return
	}
	stock_shot.done = true
	for r, i in p.rows {
		for clip in r.clips {
			name := c.animations[clip].name
			for wanted in strings.split(stock_shot.tick, ",", context.temp_allocator) {
				p.on[i] ||= wanted != "" && strings.equal_fold(name, strings.trim_space(wanted))
			}
			if stock_shot.preview != "" && strings.equal_fold(name, stock_shot.preview) {
				p.selected = i
				stock_source_open(name)
			}
		}
	}
	stock_picks()
}
