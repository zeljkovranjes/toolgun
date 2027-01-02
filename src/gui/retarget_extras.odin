package main

import "core:fmt"
import "core:path/filepath"
import "core:strconv"
import "core:strings"

import sdl "vendor:sdl3"

import "../domain"
import "../presenters"
import "../usecases"
import clay "../vendor/clay"

// The retargeter's batch (more files converted with the shown source), the
// Clips tab (what Convert does to each clip after retargeting: speed, frame
// rate, root motion, loop, ground, keys, names, a starter AnimGraph2 graph,
// split markers) with the quality table of the last convert, and how the
// preview plays (side by side, speed, frame steps).

Preview_Layout :: enum {
	// One rig, the side the toolbar picks.
	Single,
	// Source and target together, playing in step.
	Side_By_Side,
}

PLAY_SPEEDS := [?]f32{0.25, 0.5, 1, 1.5, 2}
PLAY_SPEED_NAMES := [?]string{"0.25×", "0.5×", "1×", "1.5×", "2×"}

Retarget_Extras :: struct {
	started: bool,
	finish:  domain.Finish_Options,
	naming:  usecases.Clip_Naming,
	graph:   bool,
	folded:  [6]bool,
	// Files converted after the shown source, into the same model.
	batch:   [dynamic]string,
	batch_list:   List,
	batch_error: string,
	// Split markers of each clip of the shown source, for the file they were
	// placed on.
	splits:  [dynamic]Clip_Split,
	splits_for: ^Job,
	layout:  Preview_Layout,
	speed:   int,
	speed_menu:   Choice_Menu,
	speed_open:   bool,
	// What the previewed target clip is, read once per preview.
	motion:  domain.Motion_Summary,
	motion_for: ^Job,
	// The convert whose quality table the Clips tab shows, and whether it
	// turned the tab to it.
	shown_convert: u64,
	// Markers a shot places once its clip is loaded, and the model it writes.
	shot_markers: [dynamic]int,
	shot_out:     string,
}

Finish_Field :: enum {
	Speed,
	Fps,
	Loop_Blend,
	Reduce_Degrees,
	Reduce_Distance,
}

// Where a clip is cut into named pieces: the frame each piece after the first
// starts at, on the clip as trimmed (frames long when they were placed), and
// each piece's name ("" for the clip's own, numbered).
Clip_Split :: struct {
	frames:  int,
	markers: [dynamic]int,
	names:   [dynamic]Field,
}

// Converted clips whose quality is told; the log has all.
@(private = "file")
QUALITY_SHOWN :: 20

@(private = "file")
extras_ready :: proc() -> ^Retarget_Extras {
	e := &app.retarget.extras
	if !e.started {
		e.started = true
		e.finish = domain.DEFAULT_FINISH
		e.speed = 2
		// The Clips tab opens with Playback alone unfolded.
		e.folded = {1 ..= 5 = true}
	}
	return e
}

// Plays the rigs at the chosen speed; side by side, the target follows the
// source's time.
extras_play :: proc(delta: f32) {
	s := &app.retarget
	e := extras_ready()
	extras_poll()
	step := min(delta, 0.1) * PLAY_SPEEDS[e.speed]
	from, onto := &s.rigs[.Source], &s.rigs[.Target]
	if e.layout == .Side_By_Side {
		if from.playing {
			from.time += step
			ui.again = true
		}
		onto.time, onto.playing = from.time, from.playing
		return
	}
	for &rig in s.rigs {
		if rig.playing {
			rig.time += step
			ui.again = true
		}
	}
}

// Files dropped on the window: on the target panel, the target; one file
// elsewhere, the source; several files, a folder, or anything dropped on the
// batch list, the batch (the first opened as the source when none is).
extras_take_drops :: proc() {
	if ui.dropped == "" && len(ui.drops) == 0 {
		return
	}
	defer {
		clear(&ui.drops)
		ui.dropped = ""
	}
	single := [1]string{ui.dropped}
	paths := len(ui.drops) > 0 ? ui.drops[:] : single[:]
	switch {
	case stock_picker_shown(), clay.PointerOver(clay.ID("retarget-target")):
		retarget_open_target(paths[0])
	case len(paths) == 1 && !clay.PointerOver(clay.ID("retarget-batch")) && app.services.files.kind(paths[0]) != .Directory:
		retarget_open_source(paths[0])
	case:
		for p in paths {
			extras_batch_add(p)
		}
	}
}

// Adds a file, or a folder's or glob's animation files, to the batch; with
// no source yet, the first becomes the source.
extras_batch_add :: proc(path: string) {
	s := &app.retarget
	e := extras_ready()
	found, error := usecases.retarget_expand_sources(app.services, {path}, context.temp_allocator)
	delete(e.batch_error, ui.ctx.allocator)
	e.batch_error = strings.clone(error, ui.ctx.allocator)
	source := &s.rigs[.Source]
	next: for f in found {
		if source.path == "" && source.loading == nil {
			retarget_open_source(f)
			continue
		}
		if f == source.path {
			continue
		}
		for b in e.batch {
			if b == f {
				continue next
			}
		}
		append(&e.batch, strings.clone(f, ui.ctx.allocator))
	}
	windows[.Retarget].again = true
}

// The batch under the source: the files converted after it, into the same
// model, each with all its clips.
batch_panel :: proc() {
	e := extras_ready()
	t := ui.theme
	if clay.UI(clay.ID("retarget-batch"))({
		layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_1), layoutDirection = .TopToBottom},
		backgroundColor = ui.dragging ? t.selection : clay.Color{},
	}) {
		if row() {
			label(len(e.batch) > 0 ? fmt.tprintf("And %s, all their clips", presenters.plural(len(e.batch), "file", "files")) : "More files at once", t.text, SIZE_SMALL, wrap = .None)
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			if link("retarget-batch-file", "File…", size = SIZE_SMALL) {
				dialog_open_file(.Retarget_Batch)
			}
			if link("retarget-batch-folder", "Folder…", size = SIZE_SMALL) {
				dialog_open_folder(.Retarget_Batch)
			}
			if len(e.batch) > 0 && link("retarget-batch-clear", "Clear", size = SIZE_SMALL) {
				for b in e.batch {
					delete(b, ui.ctx.allocator)
				}
				clear(&e.batch)
			}
		}
		remove := -1
		of := List_Of{count = len(e.batch), version = u64(len(e.batch)), name = proc(_: rawptr, i: int) -> string {return filepath.base(extras_ready().batch[i])}, one = "file", many = "files"}
		if v, open := list_open("retarget-batch-list", &e.batch_list, of, most = 6); open {
			for i in v.rows {
				if list_entry(&v, i) {
					list_name(&v, i, filepath.base(e.batch[i]))
					if remove_button("retarget-batch-remove", u32(i)) {
						remove = int(i)
					}
				}
			}
			list_shut(&v)
		}
		if remove >= 0 {
			delete(e.batch[remove], ui.ctx.allocator)
			ordered_remove(&e.batch, remove)
		}
		if e.batch_error != "" {
			label(e.batch_error, t.warning, SIZE_SMALL)
		}
	}
}

// The finish the preview plays and Convert writes (keys are reduced only in
// the file written).
extras_preview_finish :: proc() -> Maybe(domain.Finish_Options) {
	finish := extras_ready().finish
	finish.reduce = false
	return finish
}

extras_finish_request :: proc(request: ^usecases.Convert_Request) {
	e := extras_ready()
	request.finish, request.naming = e.finish, e.naming
}

// The batch Convert runs: the shown source first, then the batch's files,
// each with all its clips.
extras_batch_request :: proc(job: ^Job, first: usecases.Batch_Source, request: usecases.Convert_Request) -> usecases.Batch_Request {
	e := extras_ready()
	// The files under Files are not part of what the stock clips add.
	files := stock_picker_shown() ? nil : e.batch[:]
	sources := make([]usecases.Batch_Source, 1 + len(files), job_allocator(job))
	sources[0] = first
	for path, i in files {
		sources[1 + i] = {path = job_text(job, path)}
	}
	return {sources = sources, convert = request, graph = e.graph}
}

// The picked clips as Convert adds them: each with its trims, cuts and
// mirror, and a clip with split markers as one clip per piece.
extras_append_clips :: proc(job: ^Job, source: ^usecases.Retarget_Source, picked: []int) -> []usecases.Append_Clip {
	allocator := job_allocator(job)
	out := make([dynamic]usecases.Append_Clip, 0, len(picked), allocator)
	for i in picked {
		clip := usecases.Append_Clip{clip = job_text(job, source.clips[i].name)}
		edits := clip_edits(i)
		trims: []domain.Frame_Range
		if edits != nil {
			clip.mirror = edits.mirror
			trims = edits.done[:]
		}
		pieces := split_pieces(i, source)
		if len(pieces) == 0 {
			clip.trims = make([]domain.Frame_Range, len(trims), allocator)
			copy(clip.trims, trims)
			append(&out, clip)
			continue
		}
		for p in pieces {
			piece := clip
			piece.as_name = job_text(job, p.name)
			piece.trims = make([]domain.Frame_Range, len(trims) + 1, allocator)
			copy(piece.trims, trims)
			piece.trims[len(trims)] = {first = p.first, last = p.last}
			append(&out, piece)
		}
	}
	return out[:]
}

// The split of clip i of the shown source; nil without one.
clip_split :: proc(i: int) -> ^Clip_Split {
	s := &app.retarget
	e := extras_ready()
	rig := &s.rigs[.Source]
	source := rig_source(rig)
	if source == nil || i < 0 || i >= len(source.clips) {
		return nil
	}
	if e.splits_for != rig.shown {
		for &split in e.splits {
			delete(split.markers)
			for &f in split.names {
				delete(f.text)
			}
			delete(split.names)
			split = {}
		}
		clear(&e.splits)
		e.splits_for = rig.shown
	}
	if len(e.splits) != len(source.clips) {
		resize(&e.splits, len(source.clips))
	}
	return &e.splits[i]
}

// The pieces clip i is cut into; none without markers.
split_pieces :: proc(i: int, source: ^usecases.Retarget_Source) -> []domain.Split_Piece {
	split := clip_split(i)
	if split == nil || len(split.markers) == 0 {
		return nil
	}
	names := make([]string, len(split.markers) + 1, context.temp_allocator)
	for &f, k in split.names {
		if k < len(names) {
			names[k] = domain.sanitize_clip_name(strings.trim_space(field_text(&f)), context.temp_allocator)
			if strings.trim_space(field_text(&f)) == "" {
				names[k] = ""
			}
		}
	}
	base := domain.source_clip_name(source.clips[i].name, filepath.stem(source.path), len(source.clips), context.temp_allocator)
	return domain.pieces_at_markers(split.frames, split.markers[:], names, base, context.temp_allocator)
}

// A piece's name belongs to its starting marker, not its current row.
@(private = "file")
split_remove_marker :: proc(split: ^Clip_Split, index: int) {
	ordered_remove(&split.markers, index)
	delete(split.names[index + 1].text)
	ordered_remove(&split.names, index + 1)
}

// Places a split marker on the previewed clip at frame (a new piece starts
// there), or takes away the one there.
extras_toggle_marker :: proc(frame, frames: int) {
	rig := &app.retarget.rigs[.Source]
	split := clip_split(rig.clip)
	if split == nil || frame <= 0 || frame >= frames {
		return
	}
	split.frames = frames
	for m, k in split.markers {
		if m == frame {
			split_remove_marker(split, k)
			return
		}
	}
	at := len(split.markers)
	for m, k in split.markers {
		if m > frame {
			at = k
			break
		}
	}
	inject_at(&split.markers, at, frame)
	if len(split.names) == 0 {
		append(&split.names, Field{})
	}
	inject_at(&split.names, at + 1, Field{})
	windows[.Retarget].again = true
}

// The previewed clip's markers as fractions of its length, for the timeline.
extras_marker_fractions :: proc(frames: int) -> []f32 {
	rig := &app.retarget.rigs[.Source]
	split := clip_split(rig.clip)
	if split == nil || frames <= 0 {
		return nil
	}
	out := make([]f32, len(split.markers), context.temp_allocator)
	for m, k in split.markers {
		out[k] = f32(m) / f32(frames)
	}
	return out
}

// The preview's playback controls: the layout, the speed and frame steps.
extras_play_controls :: proc(clip: ^domain.Clip) {
	s := &app.retarget
	e := extras_ready()
	rig := &s.rigs[.Source]
	if s.side == .Target && e.layout == .Single {
		rig = &s.rigs[.Target]
	}
	frames := clip != nil ? clip.frames : 0
	step_frame :: proc(rig: ^Retarget_Rig, clip: ^domain.Clip, by: int) {
		if clip == nil || clip.fps <= 0 {
			return
		}
		frame := clamp(int(rig.time * clip.fps + 0.5) + by, 0, clip.frames - 1)
		rig.time, rig.playing = f32(frame) / clip.fps, false
		windows[.Retarget].again = true
	}
	if button("retarget-frame-back", "‹", enabled = frames > 0) || !ui.text_field && key_pressed(sdl.K_COMMA) {
		step_frame(rig, clip, -1)
	}
	if button("retarget-frame-next", "›", enabled = frames > 0) || !ui.text_field && key_pressed(sdl.K_PERIOD) {
		step_frame(rig, clip, 1)
	}
	if hovered(clay.ID("retarget-frame-back")) || hovered(clay.ID("retarget-frame-next")) {
		tooltip("One frame (, and .)", .Regular)
	}
	speed := e.speed
	if workspace_width() - work_dock_width() - (work_docks() ? LIST_WIDTH : 0) >= 660 {
		if segmented("retarget-speed", PLAY_SPEED_NAMES[:], &speed) {
			e.speed = speed
		}
	} else if choice_menu(&e.speed_menu, "retarget-speed", &e.speed_open, PLAY_SPEED_NAMES[:], &speed, 72) {
		e.speed = speed
	}
}

// The preview's layouts, as Preview_Layout orders them.
PREVIEW_LAYOUTS := [?]string{"One", "Side by side"}

// Side by side or one rig, for the preview's toolbar.
extras_layout_switch :: proc() {
	e := extras_ready()
	layout := int(e.layout)
	if segmented("retarget-layout", PREVIEW_LAYOUTS[:], &layout) {
		e.layout = Preview_Layout(layout)
		windows[.Retarget].again = true
	}
}

extras_side_by_side :: proc() -> bool {
	return extras_ready().layout == .Side_By_Side && !stock_picker_shown()
}

// The Clips tab: what Convert does to each clip after retargeting it, the
// previewed clip's split, and the last convert's quality.
clips_tab :: proc() {
	s := &app.retarget
	e := extras_ready()
	f := &e.finish
	changed := false

	if disclosure("retarget-finish-speed-group", "Playback", &e.folded[0]) {
		if row() {
			option_label("Speed", true)
			changed |= scrub("retarget-finish", "×", &f.speed, 0.01, 0.05, 20, u32(Finish_Field.Speed))
		}
		if row() {
			option_label("Frame rate", true)
			changed |= scrub("retarget-finish", "fps", &f.fps, 1, 0, 240, u32(Finish_Field.Fps))
		}
		if f.fps == 0 {
			muted("0 keeps the original frame rate.", SIZE_SMALL)
		}
		changed |= check("retarget-finish-reverse", "Reverse", &f.reverse)
	}
	if disclosure("retarget-motion-group", "Root motion", &e.folded[1]) {
		motion := int(f.root_motion)
		if segmented("retarget-root-motion", {"Auto", "Keep", "In place", "Extract"}, &motion) {
			f.root_motion = domain.Root_Motion(motion)
			changed = true
		}
		if f.root_motion == .Auto {
			muted("Extract when it travels, Keep when it stays in place.", SIZE_SMALL)
		}
	}
	if disclosure("retarget-loop-group", "Loop", &e.folded[2]) {
		loop := int(f.loop)
		if segmented("retarget-loop", {"Auto", "On", "Off"}, &loop) {
			f.loop = domain.Loop_Mode(loop)
			changed = true
		}
		if row() {
			option_label("Smooth over", true)
			changed |= scrub("retarget-finish", "s", &f.loop_blend, 0.01, 0, 5, u32(Finish_Field.Loop_Blend))
		}
		if f.loop == .Auto {
			muted(fmt.tprintf("Loops when its end and its beginning differ by at most %g°.", f.loop_degrees), SIZE_SMALL)
		}
		if p := s.preview_shown; p != nil && p.ok {
			muted(presenters.finish_text(p.finish_report, 25.4), SIZE_SMALL)
		}
	}
	if disclosure("retarget-ground-group", "Ground and keys", &e.folded[3]) {
		changed |= check("retarget-finish-ground", "Put it on the ground", &f.ground)
		changed |= check("retarget-finish-reduce", "Leave out keys that change nothing", &f.reduce)
		if f.reduce {
			if row() {
				option_label("Angle", true)
				_ = scrub("retarget-finish", "°", &f.reduce_degrees, 0.01, 0, 10, u32(Finish_Field.Reduce_Degrees))
			}
			if row() {
				option_label("Distance", true)
				_ = scrub("retarget-finish", "× height", &f.reduce_distance, 0.0001, 0, 0.05, u32(Finish_Field.Reduce_Distance))
			}
		}
	}
	if disclosure("retarget-names-group", "Names and graph", &e.folded[4]) {
		clip_naming(e, s)
	}
	if disclosure("retarget-split-group", "Split", &e.folded[5]) {
		split_section()
	}
	quality_section()
	if changed {
		options_changed()
	}
}

@(private = "file")
clip_naming :: proc(e: ^Retarget_Extras, s: ^Retarget_State) {
	t := ui.theme
	naming := int(e.naming)
	if segmented("retarget-naming", {"As in the file", "By the motion"}, &naming) {
		e.naming = usecases.Clip_Naming(naming)
	}
	if p := s.preview_shown; p != nil && p.ok {
		if e.motion_for != p {
			onto := &s.rigs[.Target]
			if source := rig_source(onto); source != nil {
				e.motion = domain.classify_motion(source.skeleton, onto.profile, onto.mapping.bones[.Hips], p.clip, s.options.contacts, standing = source.standing)
			}
			e.motion_for = p
		}
		name := domain.motion_name(e.motion, context.temp_allocator)
		label(fmt.tprintf("This one: %s%s", presenters.motion_text(e.motion), name != "" ? fmt_tprint(" → ", name) : ""), t.text_muted, SIZE_SMALL)
	}
	_ = check("retarget-finish-graph", "Starter graph", &e.graph)
	if e.graph {
		muted("A graph that goes from idle to walk to run, in <model>_starter.ag.", SIZE_SMALL)
	}
}

// The previewed clip's split markers and the names of its pieces.
@(private = "file")
split_section :: proc() {
	s := &app.retarget
	t := ui.theme
	rig := &s.rigs[.Source]
	source := rig_source(rig)
	clip, _ := shown_clip(rig)
	if source == nil || clip == nil || rig.clip < 0 {
		muted("Open an animation to split its clips at markers.", SIZE_SMALL)
		return
	}
	if row() {
		if button("retarget-split-edit", "Edit clip…") {
			clip_editor_start(rig.clip)
		}
		split := clip_split(rig.clip)
		if split != nil && len(split.markers) > 0 && link("retarget-split-clear", "Clear markers", size = SIZE_SMALL) {
			for &f in split.names[1:] {
				delete(f.text)
			}
			resize(&split.names, 1)
			clear(&split.markers)
		}
	}
	split := clip_split(rig.clip)
	if split == nil || len(split.markers) == 0 {
		return
	}
	pieces := split_pieces(rig.clip, source)
	for p, k in pieces {
		if row(SPACE_2) {
			label(fmt.tprintf("%d–%d", p.first, p.last), t.text_muted, SIZE_SMALL, .Regular, .None)
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
				_ = field(fmt.tprintf("retarget-split-name-%d", k), &split.names[k], p.name)
			}
			if k > 0 && link("retarget-split-remove", "Remove", u32(k), size = SIZE_SMALL) {
				split_remove_marker(split, k - 1)
				return
			}
		}
	}
}

// The last convert's clips: what each became and how good it is, each
// measure coloured by its grade.
@(private = "file")
quality_section :: proc() {
	s := &app.retarget
	t := ui.theme
	job := s.writing
	if job == nil || job.kind != .Retarget_Convert || !job_done(job) {
		return
	}
	section_label("What was saved")
	r := job.batch
	label(presenters.batch_summary(r), t.text_muted, SIZE_SMALL)
	count := 0
	for item in r.items {
		if item.error == "" {
			for c, k in item.result.converted {
				if c.finished && k < len(item.result.written.clips) {
					count += 1
				}
			}
		}
	}
	shown := 0
	for item in r.items {
		if item.error != "" {
			label(fmt.tprintf("%s: %s", filepath.base(item.source), item.error), t.error, SIZE_SMALL)
			continue
		}
		written := item.result.written.clips
		for c, k in item.result.converted {
			if !c.finished || k >= len(written) || shown >= QUALITY_SHOWN {
				continue
			}
			shown += 1
			label(elide_middle(written[k].name, .Semibold, pxu(SIZE_SMALL), px(work_dock_width() - 2 * SPACE_3)), t.text, SIZE_SMALL, .Semibold, .None)
			for q, measure in presenters.quality_cells(c.quality) {
				if row(SPACE_1) {
					option_label(presenters.QUALITY_HEADINGS[measure], true)
					glyph(q.grade == .Good ? .Success : (q.grade == .Fair ? .Warning : .Error), SIZE_SMALL)
					label(q.text, t.text, SIZE_SMALL, .Regular)
				}
			}
			label(fmt.tprintf("%s; %s; %s", presenters.motion_text(c.motion), presenters.finish_text(c.finish, c.quality.unit_mm), presenters.keys_text(c, written[k])), t.text_muted, SIZE_SMALL)
		}
	}
	if count > shown {
		muted(fmt.tprintf("And %d more clips.", count - shown), SIZE_SMALL)
	}
	if r.graph.path != "" {
		label("Starter graph", t.text, SIZE_SMALL, wrap = .None)
		path_line("retarget-graph-path", r.graph.path, t.text)
	} else if r.graph_error != "" {
		label(fmt_tprint("No starter graph: ", r.graph_error), t.warning, SIZE_SMALL)
	}
}

// Turns the right column to the Clips tab once, when a convert finishes.
extras_poll :: proc() {
	s := &app.retarget
	e := extras_ready()
	if job := s.writing; job != nil && job.kind == .Retarget_Convert && job_done(job) && e.shown_convert != job.serial {
		e.shown_convert = job.serial
	}
	if len(e.shot_markers) > 0 {
		if clip, _ := shown_clip(&s.rigs[.Source]); clip != nil {
			for m in e.shot_markers {
				extras_toggle_marker(m, clip.frames)
			}
			clear(&e.shot_markers)
		}
	}
}

// A shot's flags: --layout one|side, --tab NAME, --batch PATH,..., --markers
// FRAME,..., --out NEW.vmdl (a new model there), --speed 0.25..2 and --finish
// KEY=VALUE,... (speed, fps, reverse, root, loop, ground, reduce, names, graph).
extras_shot_flag :: proc(flag, value: string) {
	s := &app.retarget
	e := extras_ready()
	switch flag {
	case "--layout":
		e.layout = value == "side" ? .Side_By_Side : .Single
	case "--tab":
		for tab in Retarget_Tab {
			if strings.equal_fold(fmt.tprint(tab), value) {
				s.tab = tab
			}
		}
	case "--batch":
		for path in strings.split(value, ",", context.temp_allocator) {
			append(&e.batch, strings.clone(path, ui.ctx.allocator))
		}
	case "--markers":
		for item in strings.split(value, ",", context.temp_allocator) {
			if m, ok := strconv.parse_int(item); ok {
				append(&e.shot_markers, m)
			}
		}
	case "--out":
		e.shot_out = value
	case "--speed":
		x, _ := strconv.parse_f32(value)
		for speed, i in PLAY_SPEEDS {
			if speed == x {
				e.speed = i
			}
		}
	case "--finish":
		for item in strings.split(value, ",", context.temp_allocator) {
			key, _, v := strings.partition(item, "=")
			on := v == "on"
			number, _ := strconv.parse_f32(v)
			switch key {
			case "speed":
				e.finish.speed = number
			case "fps":
				e.finish.fps = number
			case "reverse":
				e.finish.reverse = on
			case "ground":
				e.finish.ground = on
			case "reduce":
				e.finish.reduce = on
			case "graph":
				e.graph = on
			case "names":
				e.naming = v == "motion" ? .Motion : .Source
			case "root":
				switch v {
				case "keep":
					e.finish.root_motion = .Keep
				case "in-place":
					e.finish.root_motion = .In_Place
				case "extract":
					e.finish.root_motion = .Extract
				case:
					e.finish.root_motion = .Auto
				}
			case "loop":
				e.finish.loop = v == "on" ? .On : (v == "off" ? .Off : .Auto)
			}
		}
	}
}

extras_shot_start :: proc() {
	s := &app.retarget
	e := extras_ready()
	if e.shot_out != "" {
		s.output_mode = .New_File
		field_set(&s.output_folder, filepath.dir(e.shot_out))
		field_set(&s.output_name, filepath.stem(e.shot_out))
	}
}

