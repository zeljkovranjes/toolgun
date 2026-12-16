package main

import "core:fmt"
import "core:math"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"

import sdl "vendor:sdl3"

import "../domain"
import "../presenters"
import "../usecases"
import clay "../vendor/clay"

// The clip editor, after humanoid-retargeter's trim dialog: one source clip
// over the retargeter's window (as the update window sits over toolgun's),
// with a preview of its own and a timeline of every frame of the clip as
// read. Frames are cut out and kept, the clip trimmed between an in and an
// out handle, and split into named clips at markers; every change can be
// undone. The preview plays the frames kept (the selection's alone when
// there is one), on the source or retargeted onto the target. Apply hands
// the result to the clip list, the preview and Convert as trims, cuts and a
// split (the CLI's --trim, --cut and --split); Cancel drops it.

Clip_Editor :: struct {
	open:      bool,
	// The source clip edited, and whether its frames are read.
	clip:      int,
	ready:     bool,
	frames:    int,
	fps:       f32,
	// Each frame of the clip as read, kept or cut; the split markers (the
	// frame each piece after the first starts at, in order) and a name per
	// piece (names[k + 1] for the piece markers[k] starts).
	kept:      [dynamic]bool,
	markers:   [dynamic]int,
	names:     [dynamic]Field,
	undo:      [dynamic]Editor_Step,
	redo:      [dynamic]Editor_Step,
	// The frames kept as a handle's drag found them, and whether the drag
	// has made its undo step.
	base:      [dynamic]bool,
	pushed:    bool,
	// The frame shown, and how far playback is into it.
	frame:     int,
	playing:   bool,
	loop:      bool,
	clock:     f32,
	// The frames selected (first and last), and where a selection grows from.
	selected:  bool,
	selection: [2]int,
	anchor:    int,
	// How many times the whole clip the timeline is magnified, and the first
	// frame in view.
	zoom:      f32,
	scroll:    f32,
	drag:      Editor_Drag,
	press_x:   f32,
	marker:    int,
	fields:    [Editor_Field]Field,
	side:      Retarget_Side,
	// The clip retargeted onto the target, untrimmed, for the target's view.
	target:    ^Job,
	// The rigs' time and play state before it opened, given back after.
	saved:     [Retarget_Side]Editor_Play,
}

Editor_Play :: struct {
	time:    f32,
	playing: bool,
}

// The frames kept, the markers and the piece names before a change.
Editor_Step :: struct {
	kept:    []bool,
	markers: []int,
	names:   []string,
}

Editor_Drag :: enum {
	None,
	// On the ruler: the playhead follows.
	Scrub,
	// On the track: a click moves the playhead, a drag selects.
	Pending,
	Select,
	In,
	Out,
	Marker,
}

Editor_Field :: enum {
	In,
	Out,
	From,
	To,
}

Editor_Op :: enum {
	Cut,
	Keep,
	Restore,
	In,
	Out,
	All,
}

@(private = "file")
editor: Clip_Editor

// A shot's editor: opened on the shot's clip once it is read, on a side.
@(private = "file")
editor_shot: struct {
	open: bool,
	side: Retarget_Side,
}

@(private = "file")
EDITOR_FIELD_IDS := [Editor_Field]string {
	.In   = "clip-editor-in",
	.Out  = "clip-editor-out",
	.From = "clip-editor-from",
	.To   = "clip-editor-to",
}

// Sizes before scaling: the timeline's ruler, track and selection strip, the
// list of clips written and a frame field.
@(private = "file")
RULER :: 24
@(private = "file")
TRACK :: 40
@(private = "file")
STRIP :: 8
@(private = "file")
TIMELINE_HEIGHT :: RULER + SPACE_1 + TRACK + SPACE_1 + STRIP + SPACE_1
@(private = "file")
RESULTS_WIDTH :: 280
@(private = "file")
NUMBER_WIDTH :: 72

@(private = "file")
KEYS_TEXT :: "Keys: Space play · ←/→ frame · Home/End first/last kept · Shift+←/→ select · I/O set in/out at the playhead · Delete cut · K keep · R restore · M marker · L loop · = and − zoom, 0 fit · Ctrl+Z undo · Ctrl+Y redo · Ctrl+R restore all · Ctrl+Shift+C copy the command · Enter apply · Esc cancel. Drag on the ruler to scrub, on the track to select; drag the in and out brackets, the selection's edges and the markers; the wheel zooms, Shift+wheel scrolls."

clip_editor_shown :: proc() -> bool {
	return editor.open
}

// The untrimmed retarget the target's view plays while the editor is open.
clip_editor_target :: proc() -> ^Job {
	return editor.target
}

// Opens the editor on clip i of the source, previewing that clip.
clip_editor_start :: proc(clip: int) {
	s := &app.retarget
	rig := &s.rigs[.Source]
	source := rig_source(rig)
	if source == nil || clip < 0 || clip >= len(source.clips) {
		return
	}
	editor_reset()
	rig_preview_clip(rig, clip)
	e := &editor
	e.open, e.clip, e.loop, e.zoom = true, clip, true, 1
	for side in Retarget_Side {
		e.saved[side] = {s.rigs[side].time, s.rigs[side].playing}
		s.rigs[side].playing = false
	}
	focus_on(clay.ID("clip-editor-timeline"))
	ui.again = true
}

// A shot's flags: --editor on opens the editor on the shot's clip, and
// --editor-side source|target picks what its preview shows.
clip_editor_shot_flag :: proc(flag, value: string) {
	switch flag {
	case "--editor":
		editor_shot.open = value == "on"
	case "--editor-side":
		editor_shot.side = value == "target" ? .Target : .Source
	}
}

// Opens the editor for a shot once the source's clip is read.
clip_editor_poll :: proc() {
	rig := &app.retarget.rigs[.Source]
	if !editor_shot.open || rig_clip(rig) == nil {
		return
	}
	editor_shot.open = false
	clip_editor_start(rig.clip)
	editor.side = editor_shot.side
}

// The editor over the retargeter, while it is open.
clip_editor :: proc(delta: f32) {
	e := &editor
	if !e.open {
		return
	}
	s := &app.retarget
	t := ui.theme
	rig := &s.rigs[.Source]
	source := rig_source(rig)
	if source == nil || e.clip >= len(source.clips) {
		editor_close()
		return
	}
	if clip := rig_clip(rig); !e.ready && rig.clip == e.clip && clip != nil {
		editor_load(clip)
	}
	if e.ready {
		if e.target == nil {
			e.target = retarget_preview_job(nil, nil)
		}
		editor_play(delta)
		if e.fps > 0 {
			for &r in s.rigs {
				r.time = f32(e.frame) / e.fps
			}
		}
	}
	command := ""
	if clay.UI(clay.ID("clip-editor-overlay"))({
		layout = {sizing = {grow(), grow()}},
		floating = {attachTo = .Root, zIndex = 50},
		backgroundColor = t.surface,
	}) {
		if clay.UI(clay.ID("clip-editor"))({
			layout = {sizing = {grow(), grow()}, childGap = pxu(SPACE_1), layoutDirection = .TopToBottom},
			backgroundColor = t.surface,
		}) {
			editor_header(source)
			if !e.ready {
				editor_loading(rig)
			} else {
				editor_body(source)
				if clay.UI()({
					layout = {sizing = {grow(), fit()}, padding = pad(SPACE_2, SPACE_2), childGap = pxu(SPACE_1), layoutDirection = .TopToBottom},
				}) {
					editor_transport()
					editor_timeline()
					editor_edit_row()
					editor_numbers()
					command = editor_command(source)
					editor_footer(source, command)
				}
			}
		}
	}
	if !e.open {
		return
	}
	if e.ready {
		editor_keys(command)
	} else if key_pressed(sdl.K_ESCAPE) {
		editor_close()
	}
}

// Closes the editor; what it changed was handed over by Apply or is dropped.
@(private = "file")
editor_close :: proc() {
	s := &app.retarget
	for side in Retarget_Side {
		s.rigs[side].time, s.rigs[side].playing = editor.saved[side].time, editor.saved[side].playing
		s.rigs[side].view.posed = false
	}
	editor_reset()
	focus_on(clay.ID("retarget-clips"))
}

@(private = "file")
editor_reset :: proc() {
	e := &editor
	editor_steps_clear(&e.undo)
	editor_steps_clear(&e.redo)
	delete(e.undo)
	delete(e.redo)
	delete(e.kept)
	delete(e.markers)
	delete(e.base)
	for &f in e.names {
		delete(f.text)
	}
	delete(e.names)
	for &f in e.fields {
		delete(f.text)
	}
	job_drop(&e.target)
	e^ = {}
	ui.again = true
}

// Takes the clip's frames, with its trims and cuts and split markers as
// they are, once it is read.
@(private = "file")
editor_load :: proc(clip: ^domain.Clip) {
	e := &editor
	e.frames, e.fps = clip.frames, clip.fps
	edits := clip_edits(e.clip)
	kept := domain.kept_frames(e.frames, edits != nil ? edits.done[:] : nil, context.temp_allocator)
	resize(&e.kept, e.frames)
	copy(e.kept[:], kept)
	append(&e.names, Field{})
	if split := clip_split(e.clip); split != nil {
		if len(split.names) > 0 {
			field_set(&e.names[0], field_text(&split.names[0]))
		}
		for m, k in split.markers {
			f := domain.kept_frame(kept, m)
			if f <= 0 || len(e.markers) > 0 && f <= e.markers[len(e.markers) - 1] {
				continue
			}
			append(&e.markers, f)
			name: Field
			if k + 1 < len(split.names) {
				field_set(&name, field_text(&split.names[k + 1]))
			}
			append(&e.names, name)
		}
	}
	e.frame, _ = editor_span()
	e.ready = true
}

// The trims and cuts as the export writes them, and the markers on the clip
// so trimmed, for the clip list, the preview and Convert.
@(private = "file")
editor_apply :: proc() {
	e := &editor
	if edits := clip_edits(e.clip); edits != nil {
		clear(&edits.done)
		append(&edits.done, ..domain.edits_for_kept(e.kept[:], context.temp_allocator))
	}
	if split := clip_split(e.clip); split != nil {
		mapped := domain.markers_on_kept(e.kept[:], e.markers[:], context.temp_allocator)
		for &f in split.names {
			delete(f.text)
		}
		clear(&split.names)
		clear(&split.markers)
		split.frames = count_kept(e.kept[:])
		first: Field
		field_set(&first, field_text(&e.names[0]))
		append(&split.names, first)
		for m, k in mapped {
			if m < 0 {
				continue
			}
			append(&split.markers, m)
			name: Field
			field_set(&name, field_text(&e.names[k + 1]))
			append(&split.names, name)
		}
	}
	editor_close()
}

@(private = "file")
count_kept :: proc(kept: []bool) -> (n: int) {
	for k in kept {
		n += k ? 1 : 0
	}
	return
}

// The first and last frame kept.
@(private = "file")
editor_span :: proc() -> (first, last: int) {
	first, last = -1, -1
	for k, f in editor.kept {
		if k {
			if first < 0 {
				first = f
			}
			last = f
		}
	}
	return
}

// What playback runs over: the selection's frames kept, else all kept.
@(private = "file")
editor_play_range :: proc() -> (first, last: int) {
	e := &editor
	first, last = editor_span()
	if !e.selected {
		return
	}
	a, b := -1, -1
	for f in e.selection[0] ..= e.selection[1] {
		if e.kept[f] {
			if a < 0 {
				a = f
			}
			b = f
		}
	}
	if a < 0 {
		return
	}
	return a, b
}

// Plays the frames kept at the preview's speed, skipping the ones cut, round
// again when it loops.
@(private = "file")
editor_play :: proc(delta: f32) {
	e := &editor
	if !e.playing || e.fps <= 0 {
		e.clock = 0
		return
	}
	first, last := editor_play_range()
	if e.frame < first || e.frame > last {
		e.frame, e.clock = first, 0
	}
	e.clock += min(delta, 0.1) * PLAY_SPEEDS[app.retarget.extras.speed]
	step := 1 / e.fps
	for e.clock >= step {
		e.clock -= step
		next := e.frame + 1
		for next <= last && !e.kept[next] {
			next += 1
		}
		if next > last {
			if !e.loop {
				e.playing, e.clock = false, 0
				break
			}
			next = first
		}
		e.frame = next
	}
	editor_follow()
	ui.again = true
}

@(private = "file")
editor_toggle_play :: proc() {
	e := &editor
	if !e.playing {
		first, last := editor_play_range()
		if e.frame < first || e.frame >= last || !e.kept[e.frame] {
			e.frame = first
		}
	}
	e.playing, e.clock = !e.playing, 0
}

@(private = "file")
editor_seek :: proc(frame: int) {
	e := &editor
	e.frame = clamp(frame, 0, e.frames - 1)
	e.playing, e.clock = false, 0
	editor_follow()
}

// Selects frames a to b, in either order.
@(private = "file")
editor_select :: proc(a, b: int) {
	e := &editor
	e.selected = true
	e.selection = {clamp(min(a, b), 0, e.frames - 1), clamp(max(a, b), 0, e.frames - 1)}
}

// Moves the playhead by a frame, the selection growing or shrinking with it.
@(private = "file")
editor_extend :: proc(by: int) {
	e := &editor
	if !e.selected {
		e.anchor = e.frame
	}
	editor_seek(e.frame + by)
	editor_select(e.anchor, e.frame)
}

@(private = "file")
editor_visible :: proc() -> f32 {
	return f32(editor.frames) / editor.zoom
}

@(private = "file")
editor_clamp_view :: proc() {
	e := &editor
	e.zoom = clamp(e.zoom, 1, max(1, f32(e.frames) / 8))
	e.scroll = clamp(e.scroll, 0, max(0, f32(e.frames) - editor_visible()))
}

// Zooms by factor, keeping frame anchor where it is on screen.
@(private = "file")
editor_zoom :: proc(factor, anchor: f32) {
	e := &editor
	at := (anchor - e.scroll) / editor_visible()
	e.zoom *= factor
	editor_clamp_view()
	e.scroll = anchor - at * editor_visible()
	editor_clamp_view()
}

// Scrolls the timeline so the playhead is in view.
@(private = "file")
editor_follow :: proc() {
	e := &editor
	if f32(e.frame) < e.scroll {
		e.scroll = f32(e.frame)
	}
	if f32(e.frame + 1) > e.scroll + editor_visible() {
		e.scroll = f32(e.frame + 1) - editor_visible()
	}
	editor_clamp_view()
}

// An edit of the frames kept: cut a to b, keep only a to b, bring a to b
// back, start the clip at a (in) or end it at a (out), or bring every frame
// back.
@(private = "file")
editor_apply_op :: proc(kept: []bool, op: Editor_Op, a, b: int) {
	switch op {
	case .Cut:
		for f in a ..= b {
			kept[f] = false
		}
	case .Keep:
		for f in 0 ..< len(kept) {
			if f < a || f > b {
				kept[f] = false
			}
		}
	case .Restore:
		for f in a ..= b {
			kept[f] = true
		}
	case .In:
		first, _ := slice.linear_search(kept, true)
		for f in 0 ..< len(kept) {
			if f < a {
				kept[f] = false
			} else if f < first {
				kept[f] = true
			}
		}
	case .Out:
		last := len(kept) - 1
		for last >= 0 && !kept[last] {
			last -= 1
		}
		for f in 0 ..< len(kept) {
			if f > a {
				kept[f] = false
			} else if f > last {
				kept[f] = true
			}
		}
	case .All:
		slice.fill(kept, true)
	}
}

// Makes an edit that can be undone; refused (false) when it would leave
// fewer than two frames or change nothing.
@(private = "file")
editor_change :: proc(op: Editor_Op, first: int, last := 0) -> bool {
	e := &editor
	next := slice.clone(e.kept[:], context.temp_allocator)
	editor_apply_op(next, op, clamp(first, 0, e.frames - 1), clamp(last, 0, e.frames - 1))
	if count_kept(next) < 2 || slice.equal(next, e.kept[:]) {
		return false
	}
	editor_push()
	copy(e.kept[:], next)
	return true
}

@(private = "file")
editor_cut :: proc() {
	e := &editor
	if e.selected && editor_change(.Cut, e.selection[0], e.selection[1]) {
		e.selected = false
	}
}

@(private = "file")
editor_keep :: proc() {
	e := &editor
	if e.selected && editor_change(.Keep, e.selection[0], e.selection[1]) {
		e.selected = false
	}
}

@(private = "file")
editor_restore :: proc() {
	e := &editor
	if e.selected {
		_ = editor_change(.Restore, e.selection[0], e.selection[1])
	}
}

// A handle dragged to frame at: the clip's in or out moves there, from where
// the drag began, and the preview shows the frame at the handle.
@(private = "file")
editor_drag_span :: proc(op: Editor_Op, at: int) {
	e := &editor
	next := slice.clone(e.base[:], context.temp_allocator)
	editor_apply_op(next, op, clamp(at, 0, e.frames - 1), 0)
	if count_kept(next) < 2 || slice.equal(next, e.kept[:]) {
		return
	}
	if !e.pushed {
		editor_push()
		e.pushed = true
	}
	copy(e.kept[:], next)
	first, last := editor_span()
	e.frame, e.playing = op == .In ? first : last, false
}

// The marker dragged to frame at, between its neighbours.
@(private = "file")
editor_drag_marker :: proc(at: int) {
	e := &editor
	k := e.marker
	low := k > 0 ? e.markers[k - 1] + 1 : 1
	high := k + 1 < len(e.markers) ? e.markers[k + 1] - 1 : e.frames - 1
	to := clamp(at, low, high)
	if low > high || to == e.markers[k] {
		return
	}
	if !e.pushed {
		editor_push()
		e.pushed = true
	}
	e.markers[k] = to
}

// Places a split marker at frame (a new clip starts there), or takes away
// the one there.
@(private = "file")
editor_toggle_marker :: proc(frame: int) {
	e := &editor
	if frame <= 0 || frame >= e.frames {
		return
	}
	editor_push()
	for m, k in e.markers {
		if m == frame {
			ordered_remove(&e.markers, k)
			delete(e.names[k + 1].text)
			ordered_remove(&e.names, k + 1)
			return
		}
	}
	at := len(e.markers)
	for m, k in e.markers {
		if m > frame {
			at = k
			break
		}
	}
	inject_at(&e.markers, at, frame)
	inject_at(&e.names, at + 1, Field{})
}

@(private = "file")
editor_clear_markers :: proc() {
	e := &editor
	editor_push()
	clear(&e.markers)
	for &f in e.names[1:] {
		delete(f.text)
	}
	resize(&e.names, 1)
}

@(private = "file")
editor_snapshot :: proc() -> Editor_Step {
	e := &editor
	names := make([]string, len(e.names))
	for &f, i in e.names {
		names[i] = strings.clone(field_text(&f))
	}
	return {slice.clone(e.kept[:]), slice.clone(e.markers[:]), names}
}

@(private = "file")
editor_step_free :: proc(step: Editor_Step) {
	delete(step.kept)
	delete(step.markers)
	for n in step.names {
		delete(n)
	}
	delete(step.names)
}

@(private = "file")
editor_steps_clear :: proc(steps: ^[dynamic]Editor_Step) {
	for step in steps^ {
		editor_step_free(step)
	}
	clear(steps)
}

@(private = "file")
editor_restore_step :: proc(step: Editor_Step) {
	e := &editor
	copy(e.kept[:], step.kept)
	clear(&e.markers)
	append(&e.markers, ..step.markers)
	for &f in e.names {
		delete(f.text)
	}
	clear(&e.names)
	for n in step.names {
		f: Field
		field_set(&f, n)
		append(&e.names, f)
	}
	e.selected = false
}

// Keeps how things are before a change, for undo; a change drops what was undone.
@(private = "file")
editor_push :: proc() {
	append(&editor.undo, editor_snapshot())
	editor_steps_clear(&editor.redo)
}

// Steps back (from undo to redo) or forward (from redo to undo).
@(private = "file")
editor_step :: proc(from, to: ^[dynamic]Editor_Step) {
	if len(from) == 0 {
		return
	}
	append(to, editor_snapshot())
	step := pop(from)
	editor_restore_step(step)
	editor_step_free(step)
}

// The clips the edited clip becomes: a piece per marker on the frames kept,
// and the index of each one's name.
@(private = "file")
editor_pieces :: proc(source: ^usecases.Retarget_Source) -> (pieces: []domain.Split_Piece, name_of: []int) {
	e := &editor
	mapped := domain.markers_on_kept(e.kept[:], e.markers[:], context.temp_allocator)
	starts := make([dynamic]int, 0, len(mapped), context.temp_allocator)
	which := make([dynamic]int, 0, len(mapped) + 1, context.temp_allocator)
	append(&which, 0)
	for m, k in mapped {
		if m >= 0 {
			append(&starts, m)
			append(&which, k + 1)
		}
	}
	names := make([]string, len(which), context.temp_allocator)
	for n, i in which {
		if text := strings.trim_space(field_text(&e.names[n])); text != "" {
			names[i] = domain.sanitize_clip_name(text, context.temp_allocator)
		}
	}
	base := domain.source_clip_name(source.clips[e.clip].name, filepath.stem(source.path), len(source.clips), context.temp_allocator)
	return domain.pieces_at_markers(count_kept(e.kept[:]), starts[:], names, base, context.temp_allocator), which[:]
}

// "40 frames · 1.33 s".
@(private = "file")
length_text :: proc(frames: int) -> string {
	if editor.fps <= 0 {
		return presenters.plural(frames, "frame", "frames")
	}
	return fmt.tprintf("%s · %.2f s", presenters.plural(frames, "frame", "frames"), f32(frames) / editor.fps)
}

// The title, the clip, and what the preview shows and from where.
@(private = "file")
editor_header :: proc(source: ^usecases.Retarget_Source) {
	e := &editor
	s := &app.retarget
	t := ui.theme
	if clay.UI()({
		layout = {sizing = {grow(), fixed(36)}, childGap = pxu(SPACE_2), padding = pad(SPACE_2, 0), childAlignment = {y = .Center}},
		border = {color = t.divider, width = {bottom = 1}},
	}) {
		heading("Edit clip")
		if clay.UI()({layout = {sizing = {grow(), fit()}}, clip = {horizontal = true}}) {
			label(source.clips[e.clip].name, t.text, SIZE_SMALL, .Mono, .None)
		}
		has_target := rig_source(&s.rigs[.Target]) != nil
		if !has_target {
			muted("Choose a target to preview the clip on it.", SIZE_SMALL)
		}
		side := int(e.side)
		if segmented("clip-editor-side", PREVIEW_SIDES[:], &side, enabled = has_target) {
			e.side = Retarget_Side(side)
		}
		angle := int(s.camera.angle)
		if segmented("clip-editor-angle", PREVIEW_ANGLES[:], &angle) {
			s.camera.angle = View_Angle(angle)
		}
		if link("clip-editor-reset-view", "Reset view", size = SIZE_SMALL) {
			kept := s.camera
			s.camera = CAMERA_DEFAULT
			s.camera.show_mesh, s.camera.show_bones = kept.show_mesh, kept.show_bones
		}
	}
}

// Until the clip is read: that it is being read, or why it cannot be.
@(private = "file")
editor_loading :: proc(rig: ^Retarget_Rig) {
	if job := rig.clip_job; job != nil && job_done(job) && !job.ok {
		if banner(.Error) {
			glyph(.Error)
			body(job.error)
		}
	} else {
		muted("Reading the clip…")
		progress_bar(-1)
	}
	if row() {
		if button("clip-editor-cancel", "Cancel") {
			editor_close()
		}
	}
}

@(private = "file")
editor_body :: proc(source: ^usecases.Retarget_Source) {
	if clay.UI()({layout = {sizing = {grow(), grow()}}}) {
		editor_preview()
		editor_results(source)
	}
}

// The preview: the source's clip, or the target with it retargeted; drag to
// orbit, the wheel zooms.
@(private = "file")
editor_preview :: proc() {
	e := &editor
	s := &app.retarget
	t := ui.theme
	rig := &s.rigs[e.side]
	canvas := clay.ID("clip-editor-canvas")
	camera_input(&s.camera, hovered(canvas))
	if ui.released {
		s.camera.dragging, s.camera.moved = false, false
	}
	s.camera.hover = -1
	view_pose(rig)
	draw: ^Custom_Draw
	if rig.view.source != nil {
		draw = new(Custom_Draw, context.temp_allocator)
		draw^ = Preview_Draw{rig}
	}
	why := ""
	if e.side == .Target {
		switch {
		case e.target == nil:
			why = "The target preview waits for both rigs and their mappings, and for bodies that fit."
		case !job_done(e.target):
			why = "Retargeting the clip onto the target…"
		case !e.target.ok:
			why = e.target.error
		}
	}
	if clay.UI(clay.ID("clip-editor-viewport"))({
		layout = {sizing = {grow(), grow()}},
		backgroundColor = t.viewport,
		clip = {horizontal = true, vertical = true},
	}) {
		if clay.UI(canvas)({layout = {sizing = {grow(), grow()}, childAlignment = {x = .Center, y = .Center}}, custom = {customData = draw}}) {
			if why != "" {
				muted(why)
			}
		}
	}
}

// The clips the edit writes: each piece's name, length and frames.
@(private = "file")
editor_results :: proc(source: ^usecases.Retarget_Source) {
	e := &editor
	t := ui.theme
	pieces, which := editor_pieces(source)
	kept := count_kept(e.kept[:])
	if clay.UI(clay.ID("clip-editor-results"))({
		layout = {sizing = {fixed(RESULTS_WIDTH), grow()}, padding = pad(SPACE_2, SPACE_2), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom},
		border = {color = t.border, width = {left = 1}},
		clip = {vertical = true, childOffset = clay.GetScrollOffset()},
	}) {
		if panel_heading(len(e.markers) > 0 ? fmt.tprintf("Clips written (%d)", len(pieces)) : "Clip written") {
			if len(e.markers) > 0 && link("clip-editor-clear-markers", "Clear markers", size = SIZE_SMALL) {
				editor_clear_markers()
			}
		}
		if len(e.markers) == 0 {
			if column(SPACE_1) {
				path_line("clip-editor-result-name", source.clips[e.clip].name, t.text)
				muted(length_text(kept), SIZE_SMALL)
			}
		} else {
			for p, k in pieces {
				if column(SPACE_1) {
					_ = field(fmt.tprintf("clip-editor-name-%d", k), &e.names[which[k]], p.name)
					muted(fmt.tprintf("%s · frames %d–%d", length_text(p.last - p.first + 1), domain.kept_frame(e.kept[:], p.first), domain.kept_frame(e.kept[:], p.last)), SIZE_SMALL)
				}
			}
		}
		if kept < e.frames {
			muted(fmt.tprintf("%d of %d frames cut.", e.frames - kept, e.frames), SIZE_SMALL)
		}
		closed := !editor_show_keys
		if disclosure("clip-editor-keys", "Shortcuts", &closed) {
			muted(KEYS_TEXT, SIZE_SMALL)
		}
		editor_show_keys = !closed
	}
}

@(private = "file")
editor_show_keys: bool

// Play, step and the frame shown.
@(private = "file")
editor_transport :: proc() {
	e := &editor
	t := ui.theme
	if row() {
		first, last := editor_span()
		if button("clip-editor-first", "First") {
			editor_seek(first)
		}
		if button("clip-editor-back", "◀ Frame") {
			editor_seek(e.frame - 1)
		}
		if button("clip-editor-play", e.playing ? "Pause" : "Play") {
			editor_toggle_play()
		}
		if button("clip-editor-next", "Frame ▶") {
			editor_seek(e.frame + 1)
		}
		if button("clip-editor-last", "Last") {
			editor_seek(last)
		}
		_ = checkbox("clip-editor-loop", &e.loop)
		label(e.selected ? "Loop range" : "Loop", t.text, SIZE_SMALL, wrap = .None)
		speed := app.retarget.extras.speed
		if segmented("clip-editor-speed", PLAY_SPEED_NAMES[:], &speed) {
			app.retarget.extras.speed = speed
		}
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		readout := fmt.tprintf("%d / %d", e.frame, e.frames - 1)
		if e.fps > 0 {
			readout = fmt.tprintf("%s · %.2f s", readout, f32(e.frame) / e.fps)
		}
		if !e.kept[e.frame] {
			readout = fmt_tprint(readout, " · cut")
		}
		label(readout, t.text, SIZE_SMALL, .Mono, .None)
	}
}

// What to do with the frames: the clip's in and out, the selection cut,
// kept alone or brought back, a marker, and undo.
@(private = "file")
editor_edit_row :: proc() {
	e := &editor
	if row() {
		if button("clip-editor-set-in", "Set in") {
			_ = editor_change(.In, e.frame)
		}
		if button("clip-editor-set-out", "Set out") {
			_ = editor_change(.Out, e.frame)
		}
		if button("clip-editor-cut", "Cut frames", enabled = e.selected) {
			editor_cut()
		}
		if button("clip-editor-keep", "Keep frames", enabled = e.selected) {
			editor_keep()
		}
		if button("clip-editor-restore", "Restore frames", enabled = e.selected) {
			editor_restore()
		}
		if button("clip-editor-marker", slice.contains(e.markers[:], e.frame) ? "Remove marker" : "Add marker", enabled = e.frame > 0) {
			editor_toggle_marker(e.frame)
		}
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		if button("clip-editor-undo", "Undo", enabled = len(e.undo) > 0) {
			editor_step(&e.undo, &e.redo)
		}
		if button("clip-editor-redo", "Redo", enabled = len(e.redo) > 0) {
			editor_step(&e.redo, &e.undo)
		}
		if button("clip-editor-restore-all", "Restore all", enabled = count_kept(e.kept[:]) < e.frames) {
			_ = editor_change(.All, 0)
		}
	}
}

// The in, out and selection as frame numbers to type, and the zoom.
@(private = "file")
editor_numbers :: proc() {
	e := &editor
	t := ui.theme
	if row() {
		editor_number(.In, "In")
		editor_number(.Out, "Out")
		if clay.UI()({layout = {sizing = {fixed(SPACE_4), fit()}}}) {}
		editor_number(.From, "Selection")
		label("to", t.text_muted, SIZE_SMALL, wrap = .None)
		editor_number(.To, "")
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		label(fmt.tprintf("Zoom %.1f×", e.zoom), t.text_muted, SIZE_SMALL, .Mono, .None)
		if button("clip-editor-zoom-out", "Zoom out", enabled = e.zoom > 1) {
			editor_zoom(1 / 1.5, f32(e.frame) + 0.5)
		}
		if button("clip-editor-zoom-in", "Zoom in", enabled = e.zoom < f32(e.frames) / 8) {
			editor_zoom(1.5, f32(e.frame) + 0.5)
		}
		if button("clip-editor-fit", "Fit", enabled = e.zoom > 1) {
			e.zoom = 1
			editor_clamp_view()
		}
	}
}

// A frame field: shows the value while it is not being typed in; Enter sets it.
@(private = "file")
editor_number :: proc(which: Editor_Field, name: string) {
	e := &editor
	t := ui.theme
	id := EDITOR_FIELD_IDS[which]
	f := &e.fields[which]
	if want := editor_field_value(which); ui.focus != clay.ID(id).id && field_text(f) != want {
		field_set(f, want)
	}
	if name != "" {
		label(name, t.text_muted, SIZE_SMALL, wrap = .None)
	}
	if clay.UI()({layout = {sizing = {fixed(NUMBER_WIDTH), fit()}}}) {
		_, valid := strconv.parse_int(strings.trim_space(field_text(f)))
		_ = field(id, f, which == .From ? "first" : which == .To ? "last" : "", invalid = field_text(f) != "" && !valid)
	}
}

@(private = "file")
editor_field_value :: proc(which: Editor_Field) -> string {
	e := &editor
	first, last := editor_span()
	switch which {
	case .In:
		return fmt.tprint(first)
	case .Out:
		return fmt.tprint(last)
	case .From:
		return e.selected ? fmt.tprint(e.selection[0]) : ""
	case .To:
		return e.selected ? fmt.tprint(e.selection[1]) : ""
	}
	return ""
}

@(private = "file")
editor_field_enter :: proc(which: Editor_Field) {
	e := &editor
	f := &e.fields[which]
	value, ok := strconv.parse_int(strings.trim_space(field_text(f)))
	if ok {
		switch which {
		case .In:
			_ = editor_change(.In, value)
		case .Out:
			_ = editor_change(.Out, value)
		case .From:
			editor_select(value, max(value, e.selected ? e.selection[1] : value))
		case .To:
			editor_select(min(value, e.selected ? e.selection[0] : value), value)
		}
	}
	field_set(f, editor_field_value(which))
}

// The command that writes the clip so, as Convert does, shown to copy.
@(private = "file")
editor_command :: proc(source: ^usecases.Retarget_Source) -> string {
	e := &editor
	s := &app.retarget
	pieces, _ := editor_pieces(source)
	args := make([dynamic]string, context.temp_allocator)
	append(&args, "retarget", "convert", fmt.tprintf("%s:%s", source.path, source.clips[e.clip].name))
	if rig_source(&s.rigs[.Target]) != nil {
		append(&args, "--target", s.rigs[.Target].path)
	}
	append(&args, ..retarget_output_args())
	append(&args, ..presenters.clip_edit_flags(domain.edits_for_kept(e.kept[:], context.temp_allocator), pieces))
	return presenters.toolgun_command(..args[:])
}

// Apply, Cancel, and what Apply hands over.
@(private = "file")
editor_footer :: proc(source: ^usecases.Retarget_Source, command: string) {
	e := &editor
	pieces, _ := editor_pieces(source)
	clips := len(e.markers) > 0 ? len(pieces) : 1
	summary := fmt.tprintf("Writes %s of %s.", presenters.plural(clips, "clip", "clips"), length_text(count_kept(e.kept[:])))
	if row() {
		if button("clip-editor-apply", "Apply edits", .Primary) {
			editor_apply()
			return
		}
		if button("clip-editor-cancel", "Cancel") {
			editor_close()
			return
		}
		muted(summary, SIZE_SMALL)
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		if button("clip-editor-command", "Copy command") {
			copy_text(command)
		}
	}
}

// The keys of the editor, after its controls have taken theirs; Ctrl+Shift+C
// copies its command.
@(private = "file")
editor_keys :: proc(command: string) {
	e := &editor
	for which in Editor_Field {
		if ui.focus == clay.ID(EDITOR_FIELD_IDS[which]).id && (key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_KP_ENTER)) {
			editor_field_enter(which)
		}
	}
	switch {
	case key_pressed(sdl.K_ESCAPE):
		if e.selected {
			e.selected = false
		} else {
			editor_close()
			return
		}
	case key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_KP_ENTER) || key_pressed(sdl.K_RETURN, CTRL):
		editor_apply()
		return
	case key_pressed(sdl.K_Z, CTRL):
		editor_step(&e.undo, &e.redo)
	case key_pressed(sdl.K_Y, CTRL) || key_pressed(sdl.K_Z, CTRL + SHIFT):
		editor_step(&e.redo, &e.undo)
	case key_pressed(sdl.K_R, CTRL):
		_ = editor_change(.All, 0)
	case key_pressed(sdl.K_C, CTRL + SHIFT):
		copy_text(command)
	}
	if ui.text_field {
		return
	}
	first, last := editor_span()
	switch {
	case key_pressed(sdl.K_SPACE):
		editor_toggle_play()
	case key_pressed(sdl.K_LEFT):
		editor_seek(e.frame - 1)
	case key_pressed(sdl.K_RIGHT):
		editor_seek(e.frame + 1)
	case key_pressed(sdl.K_LEFT, SHIFT):
		editor_extend(-1)
	case key_pressed(sdl.K_RIGHT, SHIFT):
		editor_extend(1)
	case key_pressed(sdl.K_HOME):
		editor_seek(first)
	case key_pressed(sdl.K_END):
		editor_seek(last)
	case key_pressed(sdl.K_DELETE) || key_pressed(sdl.K_BACKSPACE):
		editor_cut()
	case key_pressed(sdl.K_K):
		editor_keep()
	case key_pressed(sdl.K_R):
		editor_restore()
	case key_pressed(sdl.K_I):
		_ = editor_change(.In, e.frame)
	case key_pressed(sdl.K_O):
		_ = editor_change(.Out, e.frame)
	case key_pressed(sdl.K_M):
		editor_toggle_marker(e.frame)
	case key_pressed(sdl.K_L):
		e.loop = !e.loop
	case key_pressed(sdl.K_EQUALS) || key_pressed(sdl.K_PLUS) || key_pressed(sdl.K_KP_PLUS):
		editor_zoom(1.5, f32(e.frame) + 0.5)
	case key_pressed(sdl.K_MINUS) || key_pressed(sdl.K_KP_MINUS):
		editor_zoom(1 / 1.5, f32(e.frame) + 0.5)
	case key_pressed(sdl.K_0):
		e.zoom = 1
		editor_clamp_view()
	}
}

// Where frames sit on the timeline: the margin at each side (room for the
// handles at the clip's ends) and pixels per frame.
@(private = "file")
Timeline_Geometry :: struct {
	side: f32,
	ppf:  f32,
}

@(private = "file")
timeline_geometry :: proc(width: f32) -> Timeline_Geometry {
	side := px(SPACE_3)
	return {side, max(width - 2 * side, 1) / editor_visible()}
}

// The left edge of frame f (or the right edge of frame f - 1).
@(private = "file")
x_at :: proc(g: Timeline_Geometry, f: f32) -> f32 {
	return g.side + (f - editor.scroll) * g.ppf
}

@(private = "file")
frame_at :: proc(g: Timeline_Geometry, x: f32) -> int {
	return clamp(int(math.floor(editor.scroll + (x - g.side) / g.ppf)), 0, editor.frames - 1)
}

// The edge between frames nearest x.
@(private = "file")
edge_at :: proc(g: Timeline_Geometry, x: f32) -> int {
	return clamp(int(math.round(editor.scroll + (x - g.side) / g.ppf)), 0, editor.frames)
}

// The marker whose flag is under x on the ruler, or -1.
@(private = "file")
marker_at :: proc(g: Timeline_Geometry, x, grab: f32) -> int {
	best, distance := -1, grab
	for m, k in editor.markers {
		if d := abs(x - x_at(g, f32(m))); d <= distance {
			best, distance = k, d
		}
	}
	return best
}

// The timeline: the ruler, every frame of the clip with the ones cut out,
// the in and out brackets, the selection, the markers and the playhead. It
// takes the focus for the keys.
@(private = "file")
editor_timeline :: proc() {
	t := ui.theme
	id := clay.ID("clip-editor-timeline")
	focused := focusable(id)
	box: clay.BoundingBox
	if data := clay.GetElementData(id); data.found {
		box = data.boundingBox
	}
	editor_timeline_input(id, box)
	edge := clay.BorderElementConfig{color = t.border, width = clay.BorderOutside(1)}
	if focused {
		edge = {color = t.focus, width = clay.BorderOutside(pxu(FOCUS_RING))}
	}
	if clay.UI(id)({
		layout = {sizing = {grow(), fixed(TIMELINE_HEIGHT)}},
		backgroundColor = t.background,
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		border = edge,
		clip = {horizontal = true, vertical = true},
	}) {
		if box.width <= 0 {
			// Drawn once its width is known, next frame.
			ui.again = true
			return
		}
		editor_timeline_draw(box.width)
	}
}

// Presses, drags and the wheel on the timeline, where it was last laid out.
@(private = "file")
editor_timeline_input :: proc(id: clay.ElementId, box: clay.BoundingBox) {
	e := &editor
	if box.width <= 0 {
		return
	}
	g := timeline_geometry(box.width)
	x, y := ui.pointer.x - box.x, ui.pointer.y - box.y
	over := x >= 0 && y >= 0 && x < box.width && y < box.height
	ruler := px(RULER)
	shift := sdl.GetModState() & sdl.KMOD_SHIFT != {}
	if over && ui.wheel != {} {
		if ui.wheel.x != 0 || shift {
			e.scroll -= (ui.wheel.x != 0 ? ui.wheel.x : ui.wheel.y) * editor_visible() * 0.1
			editor_clamp_view()
		} else {
			editor_zoom(math.pow(f32(1.25), ui.wheel.y), e.scroll + (x - g.side) / g.ppf)
		}
		ui.wheel = {}
	}
	if ui.pressed && over {
		focus_on(id)
		e.press_x, e.pushed = x, false
		grab := px(6)
		first, last := editor_span()
		on_track := y >= ruler
		marker := marker_at(g, x, grab)
		switch {
		case !on_track && marker >= 0:
			e.drag, e.marker = .Marker, marker
		case on_track && abs(x - x_at(g, f32(first))) <= grab:
			e.drag = .In
		case on_track && abs(x - x_at(g, f32(last + 1))) <= grab:
			e.drag = .Out
		case on_track && e.selected && abs(x - x_at(g, f32(e.selection[0]))) <= grab:
			e.drag, e.anchor = .Select, e.selection[1]
		case on_track && e.selected && abs(x - x_at(g, f32(e.selection[1] + 1))) <= grab:
			e.drag, e.anchor = .Select, e.selection[0]
		case shift:
			e.drag, e.anchor = .Select, e.frame
			editor_select(e.frame, frame_at(g, x))
		case !on_track:
			e.drag = .Scrub
			editor_seek(frame_at(g, x))
		case:
			e.drag, e.anchor = .Pending, frame_at(g, x)
			editor_seek(e.anchor)
		}
		if e.drag == .In || e.drag == .Out {
			resize(&e.base, len(e.kept))
			copy(e.base[:], e.kept[:])
		}
	}
	if ui.down && e.drag != .None {
		switch e.drag {
		case .None:
		case .Scrub:
			editor_seek(frame_at(g, x))
		case .Pending:
			if abs(x - e.press_x) > px(4) {
				e.drag = .Select
				editor_select(e.anchor, frame_at(g, x))
			}
		case .Select:
			editor_select(e.anchor, frame_at(g, x))
		case .In:
			editor_drag_span(.In, edge_at(g, x))
		case .Out:
			editor_drag_span(.Out, edge_at(g, x) - 1)
		case .Marker:
			editor_drag_marker(edge_at(g, x))
		}
		ui.again = true
	}
	if ui.released && e.drag != .None {
		// A plain click on the track clears the selection.
		if e.drag == .Pending {
			e.selected = false
		}
		e.drag = .None
	}
}

@(private = "file")
editor_timeline_draw :: proc(width: f32) {
	e := &editor
	t := ui.theme
	g := timeline_geometry(width)
	ruler := px(RULER)
	track_y := ruler + px(SPACE_1)
	track_h := px(TRACK)
	strip_y := track_y + track_h + px(SPACE_1)
	strip_h := px(STRIP)
	bottom := strip_y + strip_h
	line := px(2)
	small := pxu(SIZE_SMALL)
	text_h := px(line_height(SIZE_SMALL))
	visible :: proc(a, b, width: f32) -> bool {
		return b >= 0 && a <= width
	}

	// The ruler: a tick and the frame and time about every 120 px; a label
	// that would run under the playhead's frame or off the end is left out.
	head := x_at(g, f32(e.frame) + 0.5)
	head_text := fmt.tprint(e.frame)
	head_w := text_width(head_text, .Mono, small) + 2 * px(SPACE_1)
	step := nice_step(px(120) / g.ppf)
	for f := int(e.scroll) / step * step; f <= e.frames; f += step {
		x := x_at(g, f32(f))
		if !visible(x, x, width) {
			continue
		}
		bar(x, ruler - px(SPACE_2), 1, px(SPACE_2), t.border_strong, 51)
		text := e.fps > 0 ? fmt.tprintf("%d · %.1f s", f, f32(f) / e.fps) : fmt.tprint(f)
		a := x + px(SPACE_1)
		b := a + text_width(text, .Mono, small)
		if b < width - px(SPACE_1) && (b < head - head_w / 2 - px(SPACE_1) || a > head + head_w / 2 + px(SPACE_1)) {
			tag(a, px(2), text, t.text_muted, 52, .Mono)
		}
	}

	// Every frame of the clip, and the runs cut out of it.
	if a, b := x_at(g, 0), x_at(g, f32(e.frames)); visible(a, b, width) {
		bar(a, track_y, b - a, track_h, t.raised, 51)
	}
	cut_w := text_width("cut", .Regular, small)
	for f := 0; f < e.frames; {
		if e.kept[f] {
			f += 1
			continue
		}
		start := f
		for f < e.frames && !e.kept[f] {
			f += 1
		}
		a, b := x_at(g, f32(start)), x_at(g, f32(f))
		if !visible(a, b, width) {
			continue
		}
		bar(a, track_y, b - a, track_h, t.error_surface, 52)
		bar(a, track_y, b - a, line, t.error, 52)
		bar(a, track_y + track_h - line, b - a, line, t.error, 52)
		shown_a, shown_b := max(a, 0), min(b, width)
		if shown_b - shown_a > cut_w + px(SPACE_2) {
			tag((shown_a + shown_b - cut_w) / 2, track_y + (track_h - text_h) / 2, "cut", t.text, 53)
		}
	}

	// The selection: a fill under the ruler, a bar under the track, and its edges.
	if e.selected {
		a, b := x_at(g, f32(e.selection[0])), x_at(g, f32(e.selection[1] + 1))
		if visible(a, b, width) {
			bar(a, 0, b - a, ruler, t.selection, 51)
			bar(a, strip_y, b - a, strip_h, t.accent_text, 54)
			bar(a - line / 2, 0, line, bottom, t.accent_text, 54)
			bar(b - line / 2, 0, line, bottom, t.accent_text, 54)
		}
	}

	// The split markers, each flagged with the number of the clip it starts.
	for m, k in e.markers {
		x := x_at(g, f32(m))
		if !visible(x - px(SPACE_6), x + px(SPACE_6), width) {
			continue
		}
		bar(x - line / 2, 0, line, track_y + track_h, t.warning, 55)
		tag(x + line, 0, fmt.tprint(k + 2), t.text, 56, .Semibold, t.warning_surface, t.warning)
	}

	// The in and out brackets at the first and last frame kept.
	first, last := editor_span()
	thick := px(3)
	arm := px(SPACE_2)
	for edge, i in ([2]f32{x_at(g, f32(first)), x_at(g, f32(last + 1))}) {
		if !visible(edge - arm, edge + arm, width) {
			continue
		}
		inward := i == 0 ? edge : edge - arm
		bar(edge - thick / 2, track_y - thick, thick, track_h + 2 * thick, t.text, 57)
		bar(inward, track_y - thick, arm, thick, t.text, 57)
		bar(inward, track_y + track_h, arm, thick, t.text, 57)
	}

	// The playhead and its frame.
	if visible(head, head, width) {
		bar(head - line / 2, 0, line, bottom, t.accent_text, 58)
		tag(head - head_w / 2, 0, head_text, t.text, 59, .Mono, t.raised, t.accent_text)
	}
}

// Frames between ruler labels: the first of the usual steps at least min apart.
@(private = "file")
nice_step :: proc(min_frames: f32) -> int {
	for step in ([?]int{1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 1200, 3000}) {
		if f32(step) >= min_frames {
			return step
		}
	}
	return 6000
}

// A rectangle on the timeline, x and y from its corner.
@(private = "file")
bar :: proc(x, y, w, h: f32, color: clay.Color, z: i16) {
	if clay.UI()({
		layout = {sizing = {clay.SizingFixed(max(math.round(w), 1)), clay.SizingFixed(max(math.round(h), 1))}},
		floating = {attachTo = .Parent, offset = {math.round(x), math.round(y)}, zIndex = z, clipTo = .AttachedParent, pointerCaptureMode = .Passthrough},
		backgroundColor = color,
	}) {}
}

// A line of small text on the timeline; with a fill, a tag with a border.
@(private = "file")
tag :: proc(x, y: f32, text: string, color: clay.Color, z: i16, font := Font.Regular, fill := clay.Color{}, edge := clay.Color{}) {
	if clay.UI()({
		layout = {sizing = {fit(), fit()}, padding = fill.a > 0 ? pad(SPACE_1, 0) : clay.Padding{}},
		floating = {attachTo = .Parent, offset = {math.round(x), math.round(y)}, zIndex = z, clipTo = .AttachedParent, pointerCaptureMode = .Passthrough},
		backgroundColor = fill,
		cornerRadius = clay.CornerRadiusAll(fill.a > 0 ? px(2) : 0),
		border = {color = edge, width = edge.a > 0 ? clay.BorderOutside(1) : {}},
	}) {
		label(text, color, SIZE_SMALL, font, .None)
	}
}
