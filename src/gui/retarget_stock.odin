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
	selected:        int,
	// The clip to preview once its model is open as the source.
	pending:         string,
}

stock_picker: Stock_Picker

// The most rows the list draws at once; the search narrows the rest.
@(private = "file")
STOCK_ROWS :: 250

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
	job_drop(&p.job)
	p.engine_for = strings.clone(engine_path, ui.ctx.allocator)
	p.selected = -1
	clear(&p.ticked)
	clear(&p.removed)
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
	rig := &app.retarget.rigs[.Source]
	if rig.shown != nil && rig.shown.source.path == a.model_file {
		for clip, k in rig.shown.source.clips {
			if strings.equal_fold(clip.name, a.name) {
				rig_preview_clip(rig, k)
				break
			}
		}
		return
	}
	delete(p.pending)
	p.pending = strings.clone(a.name)
	retarget_open_source(a.model_file)
}

// A source model opened: the clip the picker asked for plays, and the clips
// ticked for that model are its picked ones.
stock_picker_rig_shown :: proc(rig: ^Retarget_Rig) {
	p := &stock_picker
	if rig != &app.retarget.rigs[.Source] || rig.shown == nil {
		return
	}
	if p.pending != "" {
		for clip, k in rig.shown.source.clips {
			if strings.equal_fold(clip.name, p.pending) {
				rig_preview_clip(rig, k)
				break
			}
		}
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
	c := stock_catalog()
	rig := &app.retarget.rigs[.Source]
	if c == nil || rig.shown == nil {
		return
	}
	any := false
	for a, i in c.animations {
		any ||= p.ticked[i] && a.model_file == rig.shown.source.path
	}
	if !any {
		return
	}
	for clip, k in rig.shown.source.clips {
		if k >= len(rig.picked) {
			break
		}
		on := false
		for a, i in c.animations {
			if p.ticked[i] && a.model_file == rig.shown.source.path && strings.equal_fold(a.name, clip.name) {
				on = true
				break
			}
		}
		rig.picked[k] = on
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
	clear(&sp.only)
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
		label("Stock animations", t.text, SIZE_BODY, .Semibold, .None)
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
	_ = field("stock-search", &p.search, "Search names and paths")
	if row(SPACE_2) {
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
			_ = field("stock-graph", &p.graph, "Graph (human.ag, m4a1…)")
		}
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
			_ = field("stock-folder", &p.folder, "Folder")
		}
	}
	if row(SPACE_2) {
		muted("Loop", SIZE_SMALL)
		_ = segmented("stock-loop", STOCK_LOOP_CHOICES[:], &p.loop)
		muted("Kind", SIZE_SMALL)
		_ = segmented("stock-kind", STOCK_KIND_CHOICES[:], &p.kind)
	}
	if row(SPACE_2) {
		_ = checkbox("stock-hide-duplicates", &p.hide_duplicates)
		muted("Hide duplicates", SIZE_SMALL)
	}

	shown := usecases.stock_filter(c^, stock_filter_now(), context.temp_allocator)
	visible := make([dynamic]int, context.temp_allocator)
	for i in shown {
		if !p.removed[i] {
			append(&visible, i)
		}
	}
	ticked, duplicates := 0, 0
	for a, i in c.animations {
		ticked += p.ticked[i] && !p.removed[i] ? 1 : 0
		duplicates += a.duplicate >= 0 ? 1 : 0
	}
	if row(SPACE_2) {
		label(fmt.tprintf("%d of %d in %d graphs · %d ticked · %d duplicates", len(visible), len(c.animations), len(c.graphs), ticked, duplicates), t.text_muted, SIZE_SMALL, wrap = .None)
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
			for a, i in c.animations {
				if a.duplicate >= 0 && p.ticked[i] {
					p.ticked[i] = false
					p.ticked[a.duplicate] = true
				}
			}
			stock_sync_picks()
		}
	}
	stock_list(c, visible[:])
	paths, graph, _ := stock_ticked(c)
	if row(SPACE_2) {
		if button("stock-smart-port", "Add ticked with Smart Port…", .Primary, enabled = len(paths) > 0) {
			stock_to_smartport(c)
		}
		if len(paths) > 0 {
			muted(fmt.tprintf("%d of %s", len(paths), filepath.base(graph)), SIZE_SMALL)
		}
	}
	muted("A click plays the clip on the target, retargeted live, beside the stock character; ticked clips of the open model are the ones Convert writes.", SIZE_SMALL)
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
		for i, n in visible {
			if n == STOCK_ROWS {
				if clay.UI()({layout = {padding = pad(SPACE_2, SPACE_2)}}) {
					muted(fmt.tprintf("%d more: narrow the search to see them.", len(visible) - STOCK_ROWS), SIZE_SMALL)
				}
				break
			}
			a := c.animations[i]
			id := clay.ID("stock-row", u32(i))
			on_control := hovered(clay.ID("stock-tick", u32(i))) || hovered(clay.ID("stock-remove", u32(i))) || hovered(clay.ID("stock-keep", u32(i)))
			if clicked(id) && !on_control {
				stock_preview(c, i)
			}
			if clay.UI(id)(list_row(id, i == p.selected)) {
				if checkbox("stock-tick", &p.ticked[i], index = u32(i)) {
					stock_sync_picks()
				}
				if clay.UI()({layout = {sizing = {grow(), fit()}, layoutDirection = .TopToBottom}}) {
					label(a.name, t.text, SIZE_SMALL, .Mono, .None)
					flags := make([dynamic]string, context.temp_allocator)
					append(&flags, a.error != "" ? "length unknown" : fmt.tprintf("%.2f s · %d frames", a.seconds, a.frames))
					if a.looping {
						append(&flags, "loop")
					}
					if a.additive {
						append(&flags, "additive")
					}
					graphs := filepath.base(a.graphs[0])
					if len(a.graphs) > 1 {
						graphs = fmt.tprintf("%s +%d", graphs, len(a.graphs) - 1)
					}
					append(&flags, graphs)
					label(strings.join(flags[:], " · ", context.temp_allocator), t.text_muted, SIZE_SMALL, wrap = .None)
					label(a.source != "" ? a.source : a.path, t.text_muted, SIZE_SMALL, .Mono, .None)
					if a.duplicate >= 0 {
						kept := c.animations[a.duplicate]
						if row(SPACE_2) {
							severity(.Warning, fmt.tprintf("%s of %s", domain.DUP_KIND_TEXT[a.same_as], kept.name), SIZE_SMALL)
							if link("stock-keep", fmt.tprintf("Keep %s", kept.name), index = u32(i), size = SIZE_SMALL) {
								p.ticked[i] = false
								p.ticked[a.duplicate] = true
								stock_sync_picks()
							}
						}
					}
				}
				if link("stock-remove", "Remove", index = u32(i), size = SIZE_SMALL) {
					p.removed[i] = true
					p.ticked[i] = false
					stock_sync_picks()
				}
			}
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
