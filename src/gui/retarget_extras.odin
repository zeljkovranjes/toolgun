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
	fields:  [Finish_Field]Field,
	// Files converted after the shown source, into the same model.
	batch:   [dynamic]string,
	batch_error: string,
	// Split markers of each clip of the shown source, for the file they were
	// placed on.
	splits:  [dynamic]Clip_Split,
	splits_for: ^Job,
	layout:  Preview_Layout,
	speed:   int,
	// What the previewed target clip is, read once per preview.
	motion:  domain.Motion_Summary,
	motion_for: ^Job,
	// The convert whose quality table the Clips tab shows, and whether it
	// turned the tab to it.
	shown_convert: ^Job,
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

@(private = "file")
extras_ready :: proc() -> ^Retarget_Extras {
	e := &app.retarget.extras
	if !e.started {
		e.started = true
		e.finish = domain.DEFAULT_FINISH
		e.speed = 2
		field_set(&e.fields[.Speed], "1")
		field_set(&e.fields[.Fps], "0")
		field_set(&e.fields[.Loop_Blend], fmt.tprintf("%g", e.finish.loop_blend))
		field_set(&e.fields[.Reduce_Degrees], fmt.tprintf("%g", e.finish.reduce_degrees))
		field_set(&e.fields[.Reduce_Distance], fmt.tprintf("%g", e.finish.reduce_distance))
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
	case clay.PointerOver(clay.ID("retarget-target")):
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
		layout = {sizing = {grow(), fit()}, padding = pad(SPACE_2, SPACE_2), childGap = pxu(SPACE_1), layoutDirection = .TopToBottom},
		backgroundColor = ui.dragging ? t.selection : clay.Color{},
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		border = {color = ui.dragging ? t.focus : t.border, width = clay.BorderOutside(1)},
	}) {
		if row() {
			label(len(e.batch) > 0 ? fmt.tprintf("Batch: %s more", presenters.plural(len(e.batch), "file", "files")) : "Batch", t.text, SIZE_SMALL, .Semibold, .None)
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			if link("retarget-batch-file", "Add file…", size = SIZE_SMALL) {
				dialog_open_file(.Retarget_Batch)
			}
			if link("retarget-batch-folder", "Add folder…", size = SIZE_SMALL) {
				dialog_open_folder(.Retarget_Batch)
			}
			if len(e.batch) > 0 && link("retarget-batch-clear", "Clear", size = SIZE_SMALL) {
				for b in e.batch {
					delete(b, ui.ctx.allocator)
				}
				clear(&e.batch)
			}
		}
		if len(e.batch) == 0 {
			label("Drop several files or a folder to convert them with the source, onto the same target, into the same model.", t.text_muted, SIZE_SMALL)
		}
		remove := -1
		for path, i in e.batch {
			if row(SPACE_2) {
				label(elide(filepath.base(path), .Mono, pxu(SIZE_SMALL), px(230)), t.text, SIZE_SMALL, .Mono, .None)
				if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
				if link("retarget-batch-remove", "Remove", u32(i), size = SIZE_SMALL) {
					remove = i
				}
			}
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
	sources := make([]usecases.Batch_Source, 1 + len(e.batch), job_allocator(job))
	sources[0] = first
	for path, i in e.batch {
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
@(private = "file")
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
@(private = "file")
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
			ordered_remove(&split.markers, k)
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
	for len(split.names) < len(split.markers) + 1 {
		append(&split.names, Field{})
	}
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
	speed := e.speed
	if segmented("retarget-speed", PLAY_SPEED_NAMES[:], &speed) {
		e.speed = speed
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
	if button("retarget-frame-back", "◀ Frame", enabled = frames > 0) || !ui.text_field && key_pressed(sdl.K_COMMA) {
		step_frame(rig, clip, -1)
	}
	if button("retarget-frame-next", "Frame ▶", enabled = frames > 0) || !ui.text_field && key_pressed(sdl.K_PERIOD) {
		step_frame(rig, clip, 1)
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
	return extras_ready().layout == .Side_By_Side
}

// The Clips tab: what Convert does to each clip after retargeting it, the
// previewed clip's split, and the last convert's quality.
clips_tab :: proc() {
	s := &app.retarget
	e := extras_ready()
	t := ui.theme
	f := &e.finish
	changed := false

	section("Speed and frames")
	if row() {
		extras_label("Speed")
		changed |= finish_number(.Speed, &f.speed, 0.05, 20)
		label("× (2 plays twice as fast)", t.text_muted, SIZE_SMALL, wrap = .None)
	}
	if row() {
		extras_label("Frame rate")
		changed |= finish_number(.Fps, &f.fps, 0, 240)
		label("fps written; 0 keeps the clip's", t.text_muted, SIZE_SMALL, wrap = .None)
	}
	if row() {
		extras_label("Reverse")
		changed |= checkbox("retarget-finish-reverse", &f.reverse)
		label("Play the clip backwards", t.text, SIZE_SMALL, wrap = .None)
	}

	section("Root motion")
	motion := int(f.root_motion)
	if segmented("retarget-root-motion", {"Auto", "Keep", "In place", "Extract"}, &motion) {
		f.root_motion = domain.Root_Motion(motion)
		changed = true
	}
	extras_help("Extract leaves the travel in the clip and has ModelDoc take it from the hips (ExtractMotion, as the Citizen's walks do), so the clip plays in place and moves the character. In place takes the travel out and keeps each stride's sway. Auto extracts clips whose hips travel.")

	section("Loop")
	loop := int(f.loop)
	if segmented("retarget-loop", {"Auto", "On", "Off"}, &loop) {
		f.loop = domain.Loop_Mode(loop)
		changed = true
	}
	if row() {
		extras_label("Blend")
		changed |= finish_number(.Loop_Blend, &f.loop_blend, 0, 5)
		label("seconds of the end blended into the start", t.text_muted, SIZE_SMALL, wrap = .None)
	}
	extras_help(fmt.tprintf("Auto loops a clip whose last pose is within %g° of its first, made seamless with its root motion kept going, and sets the VMDL's looping flag.", f.loop_degrees))
	if p := s.preview_shown; p != nil && p.ok {
		r := p.finish_report
		label(fmt_tprint("Previewed: ", presenters.finish_text(r, 25.4)), t.text_muted, SIZE_SMALL)
	}

	section("Ground and keys")
	if row() {
		extras_label("Ground")
		changed |= checkbox("retarget-finish-ground", &f.ground)
		label("Lift or lower a clip that floats or sinks", t.text, SIZE_SMALL, wrap = .None)
	}
	if row() {
		extras_label("Reduce keys")
		changed |= checkbox("retarget-finish-reduce", &f.reduce)
		label("Drop keys a straight blend gives back", t.text, SIZE_SMALL, wrap = .None)
	}
	if f.reduce {
		if row() {
			extras_label("Within")
			_ = finish_number(.Reduce_Degrees, &f.reduce_degrees, 0, 10)
			label("° and", t.text_muted, SIZE_SMALL, wrap = .None)
			_ = finish_number(.Reduce_Distance, &f.reduce_distance, 0, 0.05)
			label("× height", t.text_muted, SIZE_SMALL, wrap = .None)
		}
	}

	section("Names and graph")
	naming := int(e.naming)
	if segmented("retarget-naming", {"Source names", "Motion names"}, &naming) {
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
		label(fmt.tprintf("Previewed: %s%s", presenters.motion_text(e.motion), name != "" ? fmt_tprint(" → ", name) : ""), t.text_muted, SIZE_SMALL)
	}
	if row() {
		extras_label("Starter graph")
		_ = checkbox("retarget-finish-graph", &e.graph)
		label("Write an AnimGraph2 graph: idle, walk, run by speed", t.text, SIZE_SMALL, wrap = .None)
	}
	extras_help("Beside the model, as <model>_starter.ag, never over a graph that exists; it blends by move_groundspeed, which the CitizenAnimationHelper sets.")

	split_section()
	quality_section()
	if changed {
		options_changed()
	}
}

// The previewed clip's split markers and the names of its pieces.
@(private = "file")
split_section :: proc() {
	s := &app.retarget
	t := ui.theme
	section("Split")
	rig := &s.rigs[.Source]
	source := rig_source(rig)
	clip, _ := shown_clip(rig)
	if source == nil || clip == nil || rig.clip < 0 {
		extras_help("Open a source clip to cut it into named clips at markers.")
		return
	}
	frame := clip.fps > 0 ? min(int(rig.time * clip.fps + 0.5), clip.frames - 1) : 0
	if row() {
		if button("retarget-split-mark", fmt.tprintf("Marker at frame %d", frame), enabled = frame > 0) {
			extras_toggle_marker(frame, clip.frames)
		}
		split := clip_split(rig.clip)
		if split != nil && len(split.markers) > 0 && link("retarget-split-clear", "Clear markers", size = SIZE_SMALL) {
			clear(&split.markers)
		}
	}
	extras_help("M on the timeline places or takes away a marker at the frame shown; each piece becomes a clip of its own.")
	split := clip_split(rig.clip)
	if split == nil || len(split.markers) == 0 {
		return
	}
	pieces := split_pieces(rig.clip, source)
	for p, k in pieces {
		if row(SPACE_2) {
			label(fmt.tprintf("%d–%d", p.first, p.last), t.text_muted, SIZE_SMALL, .Mono, .None)
			if clay.UI()({layout = {sizing = {fixed(170), fit()}}}) {
				_ = field(fmt.tprintf("retarget-split-name-%d", k), &split.names[k], p.name)
			}
			if k > 0 && link("retarget-split-remove", "Remove", u32(k), size = SIZE_SMALL) {
				ordered_remove(&split.markers, k - 1)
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
	section("Last convert")
	r := job.batch
	label(presenters.batch_summary(r), t.text_muted, SIZE_SMALL)
	NAME_WIDTH :: 104
	CELL_WIDTH :: 46
	cell :: proc(text: string, width: f32, color, fill: clay.Color, font := Font.Regular) {
		if clay.UI()({layout = {sizing = {fixed(width), fit()}, padding = pad(SPACE_1, 2)}, backgroundColor = fill, cornerRadius = clay.CornerRadiusAll(px(2))}) {
			label(elide(text, font, pxu(SIZE_SMALL), px(width - 2 * SPACE_1)), color, SIZE_SMALL, font, .None)
		}
	}
	if row(2) {
		cell("Clip", NAME_WIDTH, t.text_muted, {}, .Semibold)
		for heading in presenters.QUALITY_SHORT_HEADINGS {
			cell(heading, CELL_WIDTH, t.text_muted, {}, .Semibold)
		}
	}
	for item in r.items {
		if item.error != "" {
			label(fmt.tprintf("%s: %s", filepath.base(item.source), item.error), t.error, SIZE_SMALL)
			continue
		}
		written := item.result.written.clips
		for c, k in item.result.converted {
			if !c.finished || k >= len(written) {
				continue
			}
			if row(2) {
				cell(written[k].name, NAME_WIDTH, t.text, {}, .Mono)
				for q in presenters.quality_cells(c.quality) {
					color, fill := t.success, t.success_surface
					switch q.grade {
					case .Good:
					case .Fair:
						color, fill = t.warning, t.warning_surface
					case .Poor:
						color, fill = t.error, t.error_surface
					}
					cell(q.short, CELL_WIDTH, color, fill)
				}
			}
			label(fmt.tprintf("%s; %s; %s", presenters.motion_text(c.motion), presenters.finish_text(c.finish, c.quality.unit_mm), presenters.keys_text(c, written[k])), t.text_muted, SIZE_SMALL)
		}
	}
	if r.graph.path != "" {
		label(fmt_tprint("Starter graph: ", r.graph.path), t.text, SIZE_SMALL)
	} else if r.graph_error != "" {
		label(fmt_tprint("No starter graph: ", r.graph_error), t.warning, SIZE_SMALL)
	}
}

// Turns the right column to the Clips tab once, when a convert finishes.
extras_poll :: proc() {
	s := &app.retarget
	e := extras_ready()
	if job := s.writing; job != nil && job.kind == .Retarget_Convert && job_done(job) && e.shown_convert != job {
		e.shown_convert = job
		if job.ok {
			s.tab = .Clips
		}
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
				field_set(&e.fields[.Speed], v)
			case "fps":
				e.finish.fps = number
				field_set(&e.fields[.Fps], v)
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

@(private = "file")
section :: proc(text: string) {
	divider()
	label(text, ui.theme.text, SIZE_SMALL, .Semibold, .None)
}

@(private = "file")
extras_label :: proc(text: string) {
	if clay.UI()({layout = {sizing = {fixed(96), fit()}}}) {
		label(text, ui.theme.text, SIZE_SMALL, wrap = .None)
	}
}

@(private = "file")
extras_help :: proc(text: string) {
	label(text, ui.theme.text_muted, SIZE_SMALL)
}

// A number field of the finish, the value set as it is typed when valid.
@(private = "file")
finish_number :: proc(which: Finish_Field, value: ^f32, low, high: f32) -> (changed: bool) {
	e := extras_ready()
	f := &e.fields[which]
	parsed, ok := strconv.parse_f32(strings.trim_space(field_text(f)))
	valid := ok && parsed >= low && parsed <= high
	if clay.UI()({layout = {sizing = {fixed(64), fit()}}}) {
		if field(fmt.tprintf("retarget-finish-%d", int(which)), f, "", invalid = !valid) {
			parsed, ok = strconv.parse_f32(strings.trim_space(field_text(f)))
			if ok && parsed >= low && parsed <= high && parsed != value^ {
				value^ = parsed
				changed = true
			}
		}
	}
	return
}
