package main

import "core:fmt"
import "core:path/filepath"
import "core:strings"

import "../domain"
import "../usecases"
import clay "../vendor/clay"

// The stock AnimGraph2 animation picker, in the retargeter's left column:
// every animation the install's .ag graphs play (`retarget stock` lists the
// same), with a search, filters by graph and folder, loop and additive, and
// the duplicate check's badges. A click previews a clip: its graph's model
// opens as the source and the clip plays on the target beside the stock
// character, retargeted live, on the scrubbable timeline. Ticked clips are
// what Convert takes from that model and what Smart Port adds (its --only
// list); Remove takes a row off the list.

Stock_Picker :: struct {
	open:            bool,
	job:             ^Job,
	engine_for:      string,
	search:          Field,
	graph:           Field,
	folder:          Field,
	// 0 any; loop: 1 loops, 2 plays once; kind: 1 additive, 2 full poses.
	loop:            int,
	kind:            int,
	hide_duplicates: bool,
	ticked:          [dynamic]bool,
	removed:         [dynamic]bool,
	visible:         [dynamic]int,
	refilter:        bool,
	duplicates:      int,
	tick_count:      int,
	port_count:      int,
	port_graph:      string, // Borrowed from the current catalog.
	recount:         bool,
	// The picker owns this source's picks until the last tick is cleared.
	synced:          bool,
	selected:        int,
	// The clip to preview once its model is open as the source.
	pending:         string,
}

stock_picker: Stock_Picker

// Fixed stride lets a large catalog scroll without laying out offscreen clips.
@(private = "file")
STOCK_HEIGHT :: 56

@(private = "file")
STOCK_LOOP_CHOICES := [?]string{"Any", "Loops", "Once"}
@(private = "file")
STOCK_KIND_CHOICES := [?]string{"Any", "Additive", "Full pose"}

stock_picker_shown :: proc() -> bool {
	return stock_picker.open
}

// Opens the picker, listing the install's stock animations once.
stock_picker_start :: proc() {
	p := &stock_picker
	p.open = true
	p.selected = -1
	stock_picker_load()
	windows[.Retarget].again = true
}

@(private = "file")
stock_picker_load :: proc() {
	p := &stock_picker
	engine_path := ""
	if engine, ok := app.engine.?; ok {
		engine_path = engine.path
	}
	if p.job != nil && (engine_path == "" || p.engine_for == engine_path) {
		return
	}
	p.port_graph, p.port_count, p.synced = "", 0, false
	delete(p.pending)
	p.pending = ""
	job_drop(&p.job)
	delete(p.engine_for, ui.ctx.allocator)
	p.engine_for = strings.clone(engine_path, ui.ctx.allocator)
	p.selected = -1
	clear(&p.ticked)
	clear(&p.removed)
	clear(&p.visible)
	p.refilter, p.recount, p.duplicates = true, true, 0
	job := job_new(.Stock_List)
	job.engine = app.engine
	p.job = job_go(job)
}

// True while the list is still being read (for shots).
stock_picker_busy :: proc() -> bool {
	stock_shot_step()
	return stock_picker.open && stock_picker.job != nil && !job_done(stock_picker.job)
}

// The catalog once read, with a tick and a removed mark per animation.
@(private = "file")
stock_catalog :: proc() -> ^usecases.Stock_Catalog {
	p := &stock_picker
	if p.job == nil || !job_done(p.job) || !p.job.ok {
		return nil
	}
	c := &p.job.stock
	if len(p.ticked) != len(c.animations) {
		resize(&p.ticked, len(c.animations))
		resize(&p.removed, len(c.animations))
		for a in c.animations {
			p.duplicates += a.duplicate >= 0 ? 1 : 0
		}
	}
	return c
}

@(private = "file")
stock_filter_now :: proc() -> usecases.Stock_Filter {
	p := &stock_picker
	f := usecases.Stock_Filter {
		search = strings.trim_space(field_text(&p.search)),
		graph  = strings.trim_space(field_text(&p.graph)),
		folder = strings.trim_space(field_text(&p.folder)),
		dedupe = p.hide_duplicates,
		removed = p.removed[:],
	}
	if p.loop > 0 {
		f.looping = p.loop == 1
	}
	if p.kind > 0 {
		f.additive = p.kind == 1
	}
	return f
}

// Previews animation i: its model opens as the source (unless it is open)
// and the clip plays there and, retargeted, on the target.
@(private = "file")
stock_preview :: proc(c: ^usecases.Stock_Catalog, i: int) {
	p := &stock_picker
	p.selected = i
	a := c.animations[i]
	if a.model_file == "" {
		return
	}
	s := &app.retarget
	rig := &s.rigs[.Source]
	s.side = s.rigger_target ? .Target : .Source
	if rig.shown != nil && rig.shown.source.path == a.model_file {
		job_drop(&rig.loading)
		rig.path = rig.shown.source.path
		rig.wait_for_install = false
		rig.error = ""
		delete(p.pending)
		p.pending = ""
		stock_play(rig, a.name)
		return
	}
	delete(p.pending)
	p.pending = strings.clone(a.name)
	retarget_open_source(a.model_file)
}

@(private = "file")
stock_play :: proc(rig: ^Retarget_Rig, name: string) {
	for clip, k in rig.shown.source.clips {
		if strings.equal_fold(clip.name, name) {
			rig_preview_clip(rig, k)
			rig.playing = true
			if app.retarget.rigger_target {
				app.retarget.rigs[.Target].playing = true
				// A single preview is exportable until explicit ticks take over.
				if !stock_picker.synced {
					for &picked, i in rig.picked {
						picked = i == k
					}
				}
			}
			break
		}
	}
}

// A source model opened: the clip the picker asked for plays, and the clips
// ticked for that model are its picked ones.
stock_picker_rig_shown :: proc(rig: ^Retarget_Rig) {
	p := &stock_picker
	if rig != &app.retarget.rigs[.Source] || rig.shown == nil {
		return
	}
	p.synced = false
	if p.pending != "" {
		stock_play(rig, p.pending)
		delete(p.pending)
		p.pending = ""
	}
	stock_sync_picks()
}

// The source's picked clips follow the ticks of the animations its model's
// graphs play.
@(private = "file")
stock_sync_picks :: proc() {
	p := &stock_picker
	p.recount = true
	c := stock_catalog()
	rig := &app.retarget.rigs[.Source]
	if c == nil || rig.shown == nil {
		return
	}
	picks := make(map[string]bool, 0, context.temp_allocator)
	for a, i in c.animations {
		if p.ticked[i] && !p.removed[i] && a.model_file == rig.shown.source.path {
			picks[strings.to_lower(a.name, context.temp_allocator)] = true
		}
	}
	if len(picks) == 0 && !p.synced {
		return
	}
	p.synced = len(picks) > 0
	for clip, k in rig.shown.source.clips {
		rig.picked[k] = strings.to_lower(clip.name, context.temp_allocator) in picks
	}
}

// The ticked animations' asset paths (Smart Port's --only list) of the graph
// the first ticked one is played by, and that graph and its model.
@(private = "file")
stock_ticked :: proc(c: ^usecases.Stock_Catalog) -> (paths: []string, graph, model: string) {
	p := &stock_picker
	out := make([dynamic]string, context.temp_allocator)
	for a, i in c.animations {
		if !p.ticked[i] || p.removed[i] {
			continue
		}
		if graph == "" {
			graph, model = a.graphs[0], a.model
		}
		played := false
		for g in a.graphs {
			played ||= g == graph
		}
		if played {
			append(&out, a.path)
		}
	}
	return out[:], graph, model
}

// Smart Port opened to add the ticked clips of one graph to the target.
@(private = "file")
stock_to_smartport :: proc(c: ^usecases.Stock_Catalog) {
	paths, graph, model := stock_ticked(c)
	if len(paths) == 0 {
		return
	}
	sp := &smart_port
	smartport_clear_picks()
	for path in paths {
		append(&sp.only, strings.clone(path))
	}
	field_set(&sp.fields[.Source], model)
	field_set(&sp.fields[.Graph], graph)
	sp.mode = 1
	smartport_start()
}

// The picker's column.
stock_picker_panel :: proc() {
	p := &stock_picker
	stock_picker_load()
	t := ui.theme
	if row() {
		section_label("Stock animations")
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		if link("stock-close", "Close", size = SIZE_SMALL) {
			p.open = false
			ui.again = true
		}
	}
	if p.job != nil && !job_done(p.job) {
		muted("Reading the install's AnimGraph2 graphs and clips…")
		progress_bar(-1)
		return
	}
	if p.job != nil && !p.job.ok {
		if banner(.Error) {
			glyph(.Error)
			body(p.job.error)
		}
		return
	}
	c := stock_catalog()
	if c == nil {
		return
	}
	changed := field("stock-search", &p.search, "Search names and paths")
	if row(SPACE_2) {
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
			changed |= field("stock-graph", &p.graph, "Graph (human.ag, m4a1…)")
		}
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
			changed |= field("stock-folder", &p.folder, "Folder")
		}
	}
	if row(SPACE_2) {
		muted("Loop", SIZE_SMALL)
		changed |= segmented("stock-loop", STOCK_LOOP_CHOICES[:], &p.loop)
	}
	if row(SPACE_2) {
		muted("Kind", SIZE_SMALL)
		changed |= segmented("stock-kind", STOCK_KIND_CHOICES[:], &p.kind)
	}
	if row(SPACE_2) {
		changed |= toggle("stock-hide-duplicates", &p.hide_duplicates)
		muted("Hide duplicates", SIZE_SMALL)
	}

	if changed {
		if data := clay.GetScrollContainerData(clay.ID("stock-list")); data.found {
			data.scrollPosition.y = 0
		}
	}
	if changed || p.refilter {
		clear(&p.visible)
		append(&p.visible, ..usecases.stock_filter(c^, stock_filter_now(), context.temp_allocator))
		p.refilter = false
	}
	if p.recount {
		p.tick_count = 0
		for on, i in p.ticked {
			p.tick_count += on && !p.removed[i] ? 1 : 0
		}
		p.port_count, p.port_graph = 0, ""
		if p.tick_count > 0 {
			paths, graph, _ := stock_ticked(c)
			p.port_count, p.port_graph = len(paths), graph
		}
		p.recount = false
	}
	visible := p.visible[:]
	muted(fmt.tprintf("%d of %d clips · %d graphs · %d duplicates", len(visible), len(c.animations), len(c.graphs), p.duplicates), SIZE_SMALL)
	if row(SPACE_2) {
		label(fmt.tprintf("%d selected", p.tick_count), t.text, SIZE_SMALL, .Mono, .None)
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		if link("stock-all", "All", size = SIZE_SMALL) {
			for i in visible {
				p.ticked[i] = true
			}
			stock_sync_picks()
		}
		if link("stock-none", "None", size = SIZE_SMALL) {
			for i in visible {
				p.ticked[i] = false
			}
			stock_sync_picks()
		}
		if link("stock-keep-one", "Keep one of each", size = SIZE_SMALL) {
			// Do not replace a chosen clip with an unticked clip from a
			// different graph (or a row the user explicitly removed).
			excluded := make([]bool, len(p.ticked), context.temp_allocator)
			for on, i in p.ticked {
				excluded[i] = !on || p.removed[i]
				p.ticked[i] = false
			}
			for i in usecases.stock_filter(c^, {dedupe = true, removed = excluded}, context.temp_allocator) {
				p.ticked[i] = true
			}
			stock_sync_picks()
		}
	}
	stock_list(c, visible)
	if row(SPACE_2) {
		if app.retarget.rigger_target {
			if button("stock-export", "Export clips…", .Primary, enabled = len(app.retarget.rigs[.Source].picked) > 0) {
				app.retarget.tab = .Export
				p.open = false
			}
			if button("stock-smart-port", "Smart Port…") {
				smartport_start()
			}
		} else if button("stock-smart-port", "Smart Port…", .Primary, enabled = p.port_count > 0) {
			stock_to_smartport(c)
		}
		if p.port_count > 0 && !app.retarget.rigger_target {
			muted(fmt.tprintf("%d of %s", p.port_count, filepath.base(p.port_graph)), SIZE_SMALL)
		}
	}
}

// The rows: tick, name, length, loop and additive, graph and file, the clip
// it duplicates with Keep, and Remove.
@(private = "file")
stock_list :: proc(c: ^usecases.Stock_Catalog, visible: []int) {
	p := &stock_picker
	t := ui.theme
	list_id := clay.ID("stock-list")
	if clay.UI(list_id)({
		layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom},
		border = list_frame(false),
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		clip = {vertical = true, childOffset = clay.GetScrollOffset()},
	}) {
		first, height := 0, ui.height
		if data := clay.GetScrollContainerData(list_id); data.found && data.scrollContainerDimensions.height > 0 {
			height = data.scrollContainerDimensions.height
			first = clamp(int(-data.scrollPosition.y / px(STOCK_HEIGHT)) - 1, 0, max(0, len(visible) - int(height / px(STOCK_HEIGHT)) - 2))
		}
		last := min(len(visible), first + int(height / px(STOCK_HEIGHT)) + 4)
		if first > 0 {
			if clay.UI()({layout = {sizing = {grow(), fixed(f32(first) * STOCK_HEIGHT)}}}) {}
		}
		for i in visible[first:last] {
			a := c.animations[i]
			id := clay.ID("stock-row", u32(i))
			on_control := hovered(clay.ID("stock-tick", u32(i))) || hovered(clay.ID("stock-remove", u32(i))) || hovered(clay.ID("stock-keep", u32(i)))
			if clicked(id) && !on_control {
				stock_preview(c, i)
			}
			decl := list_row(id, i == p.selected)
			decl.layout.sizing.height = fixed(STOCK_HEIGHT)
			if clay.UI(id)(decl) {
				if checkbox("stock-tick", &p.ticked[i], index = u32(i)) {
					if p.ticked[i] && app.retarget.rigger_target {
						stock_preview(c, i)
					}
					stock_sync_picks()
				}
				if clay.UI()({layout = {sizing = {grow(), fit()}, layoutDirection = .TopToBottom}}) {
					label(elide(a.name, .Regular, pxu(SIZE_SMALL), px(196)), t.text, SIZE_SMALL, .Regular, .None)
					length := a.error != "" ? "length unknown" : fmt.tprintf("%.2f s · %d frames", a.seconds, a.frames)
					flags := fmt.tprintf("%s%s%s · %s", length, a.looping ? " · loop" : "", a.additive ? " · additive" : "", filepath.base(a.graphs[0]))
					label(elide(flags, .Regular, pxu(SIZE_SMALL), px(208)), t.text_muted, SIZE_SMALL, .Regular, .None)
					path := a.source != "" ? a.source : a.path
					if a.duplicate < 0 {
						label(elide(path, .Mono, pxu(SIZE_SMALL), px(208), from_start = true), t.text_muted, SIZE_SMALL, .Mono, .None)
					}
					if hovered(id) && !on_control {
						tooltip(fmt.tprintf("%s\n%s\n%s", a.name, strings.join(a.graphs[:], ", ", context.temp_allocator), path))
					}
					if a.duplicate >= 0 {
						kept := c.animations[a.duplicate]
						if row(SPACE_2) {
							glyph(.Warning, SIZE_SMALL)
							label(domain.DUP_KIND_TEXT[a.same_as], t.warning, SIZE_SMALL)
							if !p.removed[a.duplicate] && link("stock-keep", elide(fmt.tprintf("Keep %s", kept.name), .Regular, pxu(SIZE_SMALL), px(100)), index = u32(i), size = SIZE_SMALL) {
								p.ticked[i] = false
								p.ticked[a.duplicate] = true
								stock_sync_picks()
							}
						}
					}
				}
				if link("stock-remove", "Remove", index = u32(i), size = SIZE_SMALL) {
					p.removed[i], p.refilter = true, true
					p.ticked[i] = false
					stock_sync_picks()
				}
			}
		}
		if last < len(visible) {
			if clay.UI()({layout = {sizing = {grow(), fixed(f32(len(visible) - last) * STOCK_HEIGHT)}}}) {}
		}
	}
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
		field_set(&stock_picker.search, stock_shot.search)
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
	stock_shot.done = true
	for name in strings.split(stock_shot.tick, ",", context.temp_allocator) {
		for a, i in c.animations {
			if name != "" && strings.equal_fold(a.name, strings.trim_space(name)) {
				stock_picker.ticked[i] = true
				stock_picker.recount = true
			}
		}
	}
	for a, i in c.animations {
		if stock_shot.preview != "" && strings.equal_fold(a.name, stock_shot.preview) {
			stock_preview(c, i)
			break
		}
	}
}
