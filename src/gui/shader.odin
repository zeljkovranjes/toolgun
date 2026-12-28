package main

import "core:fmt"
import "core:path/filepath"
import "core:strconv"
import "core:strings"

import sdl "vendor:sdl3"

import "../domain"
import sq "../domain/shaderq"
import "../presenters"
import "../usecases"
import clay "../vendor/clay"

// The Shader quality window: a shader's expensive parts with their counts,
// the four tiers as editable columns with the texture reads and loop passes
// each gives, the bench's GPU time, pictures and difference against High per
// tier, and the settings `toolgun shader quality` takes. Reading, writing and
// the pictures run on jobs.

// What a shader job takes and gives.
Shader_Job :: struct {
	request: usecases.Shader_Quality_Request,
	result:  usecases.Shader_Quality,
	// The bench's pictures (case by case, small) and each one's difference from High.
	pictures: []sq.Image,
	diffs:    []sq.Image,
}

// A part's values as edited in the window, one field per tier.
Shader_Value :: struct {
	id:     string,
	kind:   sq.Part_Kind,
	fields: [sq.Tier]Field,
	// The fields as last read, or as they were when the write under way began.
	before: [sq.Tier]string,
}

Shader_State :: struct {
	started:   bool,
	path:      Field,
	project:   Field,
	// The project as Toolgun filled it in, and the last one taken in
	// (project_follow).
	filled:    string,
	seen:      int,
	name:      Field,
	output:    Field,
	mode:      int,
	follow:    int,
	// Whether the name, mode and setting were chosen here (else the sidecar's).
	chosen:    bool,
	bench:     bool,
	materials: bool,
	reading:   ^Job,
	read:      ^Job,
	writing:   ^Job,
	wrote:     ^Job,
	error:     string,
	values:    [dynamic]Shader_Value,
	// The bench case shown large, and its picture's textures.
	shown:     int,
	textures:  [dynamic]^sdl.Texture,
	textures_of: ^Job,
	// The last write worked: its files are listed until dismissed.
	wrote_ok:  bool,
	mode_closed, follow_closed, output_closed, symbols_closed: bool,
	parts_closed, bench_closed, others_closed, notes_closed: bool,
}

// A custom element: a bench picture (or its difference from High).
Shader_Draw :: struct {
	picture: int,
	diff:    bool,
}

shader_open_window :: proc() {
	s := &app.shader
	size := [2]i32{1240, 800}
	if shot.sized {
		size = {shot.width, shot.height}
	}
	if !window_open(.Shader, "toolgun · Shader quality", size, {720, 480}) {
		return
	}
	if windows[.Shader].focus == 0 {
		windows[.Shader].focus = clay.ID("shader-choose").id
	}
	if s.started {
		return
	}
	s.started = true
	s.bench = true
	s.symbols_closed = true
	s.others_closed = true
	s.shown = 0
}

shader_window_closed :: proc() {
	s := &app.shader
	shader_textures_free()
	job_drop(&s.reading)
	job_drop(&s.read)
	job_drop(&s.writing)
	job_drop(&s.wrote)
	s^ = {}
}

@(private = "file")
shader_textures_free :: proc() {
	s := &app.shader
	for t in s.textures {
		if t != nil {
			sdl.DestroyTexture(t)
		}
	}
	clear(&s.textures)
	s.textures_of = nil
}

shader_busy :: proc() -> bool {
	s := &app.shader
	return jobs_busy(s.reading, s.writing) || shader_shot_pending()
}

// The shader as last read (or written).
shader_result :: proc() -> ^usecases.Shader_Quality {
	s := &app.shader
	if s.read == nil || !job_done(s.read) || !s.read.ok || s.error != "" || s.read.shader.request.path != strings.trim_space(field_text(&s.path)) {
		return nil
	}
	return &s.read.shader.result
}

shader_dialog_answer :: proc(purpose: Dialog, paths: []string) {
	s := &app.shader
	if len(paths) == 0 {
		return
	}
	#partial switch purpose {
	case .Shader_File:
		shader_open(paths[0])
	case .Shader_Project:
		field_set(&s.project, paths[0])
		shader_read(again = true)
	}
	windows[.Shader].again = true
}

// The request the window's settings make. Values edited here go as --set.
@(private = "file")
shader_request :: proc(allocator := context.temp_allocator) -> usecases.Shader_Quality_Request {
	s := &app.shader
	r := usecases.Shader_Quality_Request {
		path      = strings.trim_space(field_text(&s.path)),
		project   = strings.trim_space(field_text(&s.project)),
		bench     = s.bench,
		materials = s.materials,
		write     = true,
	}
	if s.chosen {
		r.name = strings.trim_space(field_text(&s.name))
		r.mode = sq.Mode(s.mode)
		r.follow = sq.Follow(s.follow)
		r.output = strings.trim_space(field_text(&s.output))
	}
	if engine, ok := app.engine.?; ok {
		r.engine = engine.path
	}
	r.sets = shader_sets(shader_result(), allocator)
	return r
}

// The parts whose values differ from what was read.
@(private = "file")
shader_sets :: proc(q: ^usecases.Shader_Quality, allocator := context.temp_allocator) -> []usecases.Shader_Quality_Set {
	s := &app.shader
	out := make([dynamic]usecases.Shader_Quality_Set, allocator)
	if q == nil {
		return out[:]
	}
	// shader_take keeps one editor per part, in plan order.
	for &v, i in s.values {
		if values, ok := shader_values(&v); ok && q.plan.parts[i].values != values {
			append(&out, usecases.Shader_Quality_Set{v.id, values})
		}
	}
	return out[:]
}

// A part's values from its fields; ok is false while one does not read.
@(private = "file")
shader_values :: proc(v: ^Shader_Value) -> (values: [sq.Tier]int, ok: bool) {
	for &f, t in v.fields {
		text := strings.trim_space(field_text(&f))
		switch v.kind {
		case .Feature, .Helper:
			values[t] = text == "1" ? 1 : 0
		case .Samples, .Steps, .Octaves, .Blur_Kernel, .Parallax, .Iterations:
			n, is_int := strconv.parse_int(text)
			if !is_int || n < 1 {
				return values, false
			}
			values[t] = n
		}
	}
	return values, true
}

// The project of a shader is the one its file is in, else the one open in
// Toolgun.
@(private = "file")
shader_project_fill :: proc() {
	s := &app.shader
	project := ""
	if path := strings.trim_space(field_text(&s.path)); path != "" {
		project = usecases.project_above(app.services, app.services.files.absolute_path(path, context.temp_allocator))
	}
	project_fill(&s.project, &s.filled, project != "" ? project : project_directory())
}

// Opens a shader, once the tiers set for the one before may go.
shader_open :: proc(path: string) {
	s := &app.shader
	// It can be the field's own text.
	file := strings.clone(strings.trim_space(path), context.temp_allocator)
	shown := s.read != nil ? s.read.shader.request.path : ""
	if model_open_waits(.Shader, file, shown, shader_open) {
		// The one before stays, also where another path was typed.
		field_set(&s.path, shown)
		return
	}
	field_set(&s.path, file)
	shader_read()
}

// again: the shader shown is read once more, and keeps the tiers set by hand.
shader_read :: proc(again := false) {
	s := &app.shader
	fresh := s.reading != nil && !s.reading.again
	job_drop(&s.reading)
	delete(s.error)
	s.error = ""
	path := strings.trim_space(field_text(&s.path))
	if path == "" {
		return
	}
	// A name, mode, setting and output chosen for the shader before are not
	// this one's: writing it would replace that one's files.
	if s.read != nil && s.read.shader.request.path != path {
		s.chosen = false
	}
	shader_project_fill()
	job := job_new(.Shader_Read)
	job.path = job_text(job, path)
	job.again = again && !fresh
	r := shader_request()
	r.write, r.bench, r.materials, r.sets = false, false, false, nil
	shader_copy_request(job, &r)
	job.shader.request = r
	s.reading = job_go(job)
	windows[.Shader].again = true
}

shader_write :: proc(tune := false) {
	s := &app.shader
	if s.writing != nil || shader_blocked() != "" {
		return
	}
	job := job_new(.Shader_Write)
	r := shader_request()
	r.tune = tune
	job.path = job_text(job, r.path)
	shader_copy_request(job, &r)
	job.shader.request = r
	job_drop(&s.wrote)
	for &v in s.values {
		for &f, t in v.fields {
			delete(v.before[t])
			v.before[t] = strings.clone(field_text(&f))
		}
	}
	s.writing = job_go(job)
	windows[.Shader].again = true
}

// The request's strings and sets in the job's own memory.
@(private = "file")
shader_copy_request :: proc(job: ^Job, r: ^usecases.Shader_Quality_Request) {
	r.path = job_text(job, r.path)
	r.project = job_text(job, r.project)
	r.name = job_text(job, r.name)
	r.output = job_text(job, r.output)
	r.engine = job_text(job, r.engine)
	sets := make([]usecases.Shader_Quality_Set, len(r.sets), job_allocator(job))
	for set, i in r.sets {
		sets[i] = {job_text(job, set.id), set.values}
	}
	r.sets = sets
}

shader_job_run :: proc(job: ^Job, s: usecases.Services) {
	j := &job.shader
	j.result, job.error = usecases.shader_quality(s, j.request)
	job.ok = job.error == ""
	if !job.ok || !j.result.has_bench {
		return
	}
	// The bench's pictures, small, and where each differs from High.
	cases := j.result.bench.cases[:]
	j.pictures = make([]sq.Image, len(cases))
	j.diffs = make([]sq.Image, len(cases))
	high: sq.Image
	for c, i in cases {
		img, ok := usecases.bench_image(s, j.result.bench_folder, c.image)
		if !ok {
			continue
		}
		j.pictures[i] = shrink(img, 480)
		if c.tier == 3 {
			high = img
		}
	}
	for c, i in cases {
		if high.width == 0 || c.tier == 3 {
			continue
		}
		if img, ok := usecases.bench_image(s, j.result.bench_folder, c.image, context.temp_allocator); ok {
			j.diffs[i] = shrink(sq.difference_image(high, img, allocator = context.temp_allocator), 480)
		}
	}
}

// An image halved until its longer side fits.
@(private = "file")
shrink :: proc(img: sq.Image, limit: int) -> sq.Image {
	out := img
	for max(out.width, out.height) > limit && out.width >= 2 && out.height >= 2 {
		w, h := out.width / 2, out.height / 2
		pixels := make([]u8, w * h * 4)
		for y in 0 ..< h {
			for x in 0 ..< w {
				for c in 0 ..< 4 {
					sum := 0
					for dy in 0 ..< 2 {
						for dx in 0 ..< 2 {
							sum += int(out.pixels[((y * 2 + dy) * out.width + x * 2 + dx) * 4 + c])
						}
					}
					pixels[(y * w + x) * 4 + c] = u8(sum / 4)
				}
			}
		}
		out = {w, h, pixels}
	}
	return out
}

@(private = "file")
shader_poll :: proc() {
	s := &app.shader
	if s.reading != nil && job_done(s.reading) {
		if s.reading.ok {
			sets: []usecases.Shader_Quality_Set
			if job_again(s.reading, s.read) {
				sets = shader_sets(&s.read.shader.result)
				for &set in sets {
					set.id = strings.clone(set.id, context.temp_allocator)
				}
			}
			job_drop(&s.read)
			s.read, s.reading = s.reading, nil
			shader_take(&s.read.shader.result)
			for set in sets {
				for &v in s.values {
					if v.id == set.id {
						for value, tier in set.values {
							field_set(&v.fields[tier], fmt.tprintf("%d", value))
						}
					}
				}
			}
		} else {
			s.error = strings.clone(s.reading.error, ui.ctx.allocator)
			job_drop(&s.reading)
		}
	}
	if s.writing != nil && job_done(s.writing) {
		job_drop(&s.wrote)
		s.wrote, s.writing = s.writing, nil
		// What was written is what is shown now, but for what was changed
		// since the write began and for another shader opened meanwhile.
		if s.wrote.ok && s.wrote.shader.request.path != strings.trim_space(field_text(&s.path)) {
			job_drop(&s.wrote)
		} else if s.wrote.ok {
			before := s.read
			s.read = s.wrote
			s.wrote = nil
			// Tiers changed since the write began are not in it.
			s.read.again = true
			shader_take(&s.read.shader.result, keep_edits = true)
			job_drop(&before)
			s.wrote_ok = true
		}
	}
	// Another project was opened in Toolgun.
	if !shader_busy() {
		if _, changed := project_follow(&s.seen); changed {
			shader_project_fill()
		}
	}
}

// The window's fields from a result: the plan's values and settings.
// keep_edits leaves the values that differ from Shader_Value.before.
@(private = "file")
shader_take :: proc(q: ^usecases.Shader_Quality, keep_edits := false) {
	s := &app.shader
	old := s.values
	s.values = make([dynamic]Shader_Value, 0, len(q.plan.parts))
	for p in q.plan.parts {
		v := Shader_Value{id = p.id, kind = p.kind}
		for value, t in p.values {
			field_set(&v.fields[t], fmt.tprintf("%d", value))
			v.before[t] = strings.clone(field_text(&v.fields[t]))
		}
		if keep_edits {
			for &o in old {
				if o.id != v.id {
					continue
				}
				for &f, t in o.fields {
					if field_text(&f) != o.before[t] {
						f, v.fields[t] = v.fields[t], f
					}
				}
			}
		}
		append(&s.values, v)
	}
	for &o in old {
		for &f, t in o.fields {
			delete(f.text)
			delete(o.before[t])
		}
	}
	delete(old)
	if !s.chosen {
		field_set(&s.name, q.plan.name)
		field_set(&s.output, q.plan.output)
		s.mode = int(q.plan.mode)
		s.follow = int(q.plan.follow)
	}
	shader_textures_free()
	s.shown = 0
}

@(private = "file")
shader_command :: proc() -> string {
	r := shader_request()
	return presenters.shader_quality_command(r)
}

// What another shader would lose, for the project's list: tiers set by hand,
// also while another path is typed.
shader_list_changes :: proc() -> string {
	s := &app.shader
	if s.read == nil || !s.read.ok || s.error != "" {
		return ""
	}
	sets := shader_sets(&s.read.shader.result)
	return len(sets) > 0 ? fmt.tprint(sets) : ""
}

shader_list_jobs :: proc() -> domain.Hand_Edits_At {
	return model_list_at(app.shader.read, nil, nil)
}

@(private = "file")
shader_blocked :: proc() -> string {
	s := &app.shader
	q := shader_result()
	switch {
	case s.reading != nil:
		return "Reading the shader…"
	case strings.trim_space(field_text(&s.path)) == "":
		return "Choose a shader or drop one here."
	case q == nil:
		return s.error != "" ? s.error : "Read the shader before writing tiers."
	case len(q.analysis.parts) == 0:
		return "Nothing in this shader changes by tier."
	case len(q.program.units) > 0 && !q.program.units[0].vfx && !sq.specialized(&q.program.units[0]):
		return "Open the main shader rather than an include or library to write tiers."
	}
	for &v in s.values {
		if _, ok := shader_values(&v); !ok {
			return fmt.tprintf("%s: every count is a whole number of at least 1.", v.id)
		}
	}
	return ""
}

// The plan with the window's edits, for the live numbers.
@(private = "file")
shader_plan :: proc(q: ^usecases.Shader_Quality) -> (plan: sq.Plan, changed: bool) {
	s := &app.shader
	plan = q.plan
	for &v, i in s.values {
		if values, ok := shader_values(&v); ok && q.plan.parts[i].values != values {
			if !changed {
				plan.parts = make([dynamic]sq.Plan_Part, len(q.plan.parts), context.temp_allocator)
				copy(plan.parts[:], q.plan.parts[:])
				changed = true
			}
			plan.parts[i].values = values
		}
	}
	return
}

// ---- the window ---------------------------------------------------------------------------------

shader_frame :: proc() {
	shader_poll()
	shader_shot_drive()
	s := &app.shader
	if !ui.dragging && len(ui.drops) > 0 {
		shader_open(ui.drops[0])
		clear(&ui.drops)
		ui.dropped = ""
	}
	switch {
	case key_pressed(sdl.K_O, CTRL):
		dialog_open_file(.Shader_File)
	case key_pressed(sdl.K_C, CTRL + SHIFT):
		copy_text(shader_command())
	case key_pressed(sdl.K_RETURN, CTRL):
		shader_write()
	case key_pressed(sdl.K_F5):
		shader_open(field_text(&s.path))
	}
	t := ui.theme
	if clay.UI(clay.ID("shader-root"))({layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom}, backgroundColor = t.background}) {
		shader_header()
		shader_source()
		if clay.UI()({layout = {sizing = {grow(), grow()}}}) {
			shader_main()
			shader_side()
		}
	}
}

@(private = "file")
SHADER_INSPECTOR :: 280

@(private = "file")
shader_room :: proc() -> f32 {
	return workspace_width() - SHADER_INSPECTOR - 24
}

@(private = "file")
shader_header :: proc() {
	s := &app.shader
	q := shader_result()
	blocked := shader_blocked()
	busy := s.writing != nil
	detail := ""
	if q != nil {
		info := sq.FOLLOWS[sq.Follow(s.follow)]
		detail = fmt.tprintf("%s · %s · %s · %.2f s", sq.SHADER_KIND_NAMES[q.analysis.kind], presenters.plural(len(q.plan.parts), "part", "parts"), info.label, q.seconds)
	}
	if workbar(q != nil ? q.path : "") {
		if button("shader-write", busy ? "Writing…" : "Write tiers", .Primary, enabled = blocked == "" && !busy) {
			shader_write()
		}
	}
	if busy {
		work_status("Writing shader, tier settings and C#…", detail)
	} else {
		work_status(blocked, detail, s.error != "" ? .Error : .None)
	}
	work_command(shader_command())
}

@(private = "file")
shader_main :: proc() {
	s := &app.shader
	t := ui.theme
	if clay.UI(clay.ID("shader-main"))({
		layout = {sizing = {grow(), grow()}, padding = pad(12, 8), childGap = pxu(8), layoutDirection = .TopToBottom},
		backgroundColor = ui.dragging ? t.selection : t.background,
		clip = {vertical = true, childOffset = clay.GetScrollOffset()},
	}) {
		shader_result_banner()
		if strings.trim_space(field_text(&s.path)) == "" {
			if row, shown := model_list_main(.Shader, "", true); shown {
				if row != nil {
					shader_open(row.path)
				}
				return
			}
			heading("Drop a shader or Shader Graph here")
			muted("Compare texture reads and loop counts across four quality tiers.", SIZE_SMALL)
			return
		}
		if s.error != "" {
			if banner(.Error) {
				glyph(.Error)
				banner_body("shader-error", s.error)
			}
		}
		if s.reading != nil {
			progress_bar(-1)
			return
		}
		q := shader_result()
		if q == nil {
			return
		}
		shader_overview(q)
		if disclosure("shader-tier-section", "Quality tiers", &s.parts_closed) {
			shader_parts(q)
		}
		if (q.has_bench || len(q.plan.parts) > 0) && disclosure("shader-measurements", "Benchmark", &s.bench_closed) {
			shader_measured(q)
		}
		if len(q.analysis.others) > 0 && disclosure("shader-others", fmt.tprintf("Unchanged (%d)", len(q.analysis.others)), &s.others_closed) {
			for o in q.analysis.others {
				label(break_long_words(o, .Mono, pxu(SIZE_SMALL), px(shader_room())), t.text_muted, SIZE_SMALL, .Mono)
			}
		}
		if len(q.notes) + len(q.analysis.notes) > 0 && disclosure("shader-notes", "Analysis notes", &s.notes_closed) {
			for n in q.notes {
				muted(break_long_words(n, .Regular, pxu(SIZE_SMALL), px(shader_room())), SIZE_SMALL)
			}
			for n in q.analysis.notes {
				muted(break_long_words(n, .Regular, pxu(SIZE_SMALL), px(shader_room())), SIZE_SMALL)
			}
		}
	}
}

@(private = "file")
shader_source :: proc() {
	s := &app.shader
	t := ui.theme
	if clay.UI()({
		layout = {sizing = {grow(), fit()}, padding = pad(12, 8), childGap = pxu(8), childAlignment = {y = .Center}},
		backgroundColor = t.surface,
		border = {color = t.divider, width = {bottom = 1}},
	}) {
		section_label("Source")
		_ = field("shader-path", &s.path, "Slang or VFX .shader, .slang, .hlsl or Shader Graph", path = true)
		if button("shader-choose", "Open…") {
			dialog_open_file(.Shader_File)
		}
		if strings.trim_space(field_text(&s.path)) != "" {
			if row := model_list_menu(.Shader, "shader-project-list", "Shaders of this project", 208); row != nil {
				shader_open(row.path)
			}
		}
		if button("shader-reread", shader_result() != nil ? "Reload" : "Read", enabled = strings.trim_space(field_text(&s.path)) != "" && s.reading == nil) || ui.focus == clay.ID("shader-path").id && key_pressed(sdl.K_RETURN) {
			shader_open(field_text(&s.path))
		}
	}
}

// What the last write made, or why it failed.
@(private = "file")
shader_result_banner :: proc() {
	s := &app.shader
	t := ui.theme
	if s.writing != nil {
		progress_bar(-1)
		return
	}
	if s.wrote != nil && !s.wrote.ok {
		if banner(.Error) {
			glyph(.Error)
			if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_2), layoutDirection = .TopToBottom}}) {
				banner_body("shader-write-error", s.wrote.error)
				if row() {
					if button("shader-write-copy", "Copy details") {
						copy_text(s.wrote.error)
					}
					if button("shader-write-dismiss", "Dismiss") {
						job_drop(&s.wrote)
					}
				}
			}
		}
		return
	}
	q := shader_result()
	if !s.wrote_ok || q == nil || len(q.written) == 0 {
		return
	}
	if banner(.Success) {
		glyph(.Success)
		if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_1), layoutDirection = .TopToBottom}}) {
			body(fmt.tprintf("Wrote %s in %.2f s.", presenters.plural(len(q.written), "file", "files"), q.seconds))
			for w, i in q.written {
				path_line(fmt.tprintf("shader-written-%d", i), w, t.text_muted)
			}
			for c in q.tuned {
				label(break_long_words(c, .Regular, pxu(SIZE_SMALL), px(shader_room() - 56)), t.text, SIZE_SMALL)
			}
			if row() {
				if button("shader-show", show_in_file_manager_label()) {
					open_path(filepath.dir(q.output))
				}
				if button("shader-dismiss", "Dismiss") {
					s.wrote_ok = false
				}
			}
		}
	}
}

@(private = "file")
shader_overview :: proc(q: ^usecases.Shader_Quality) {
	t := ui.theme
	a := &q.analysis
	if column(SPACE_1) {
		if q.is_graph {
			label(fmt.tprintf("Shader Graph: %s", presenters.plural(q.graph_taps, "texture read", "texture reads")), t.text, SIZE_SMALL, .Semibold)
			for c in q.graph_counts {
				muted(break_long_words(sq.graph_count_text(c), .Regular, pxu(SIZE_SMALL), px(shader_room())), SIZE_SMALL)
			}
		}
		if a.entry != "" {
			label(break_long_words(presenters.shader_total_text(a), .Regular, pxu(SIZE_SMALL), px(shader_room())), t.text_muted, SIZE_SMALL)
		}
		for e in a.existing {
			muted(break_long_words(fmt.tprintf("Already reads a quality value: %s.", e), .Regular, pxu(SIZE_SMALL), px(shader_room())), SIZE_SMALL)
		}
	}
}

// The parts in rows, the tiers in editable columns, and the live numbers.
@(private = "file")
shader_parts :: proc(q: ^usecases.Shader_Quality) {
	s := &app.shader
	t := ui.theme
	if len(q.plan.parts) == 0 {
		if column(SPACE_2) {
			heading("Nothing changes by tier")
			muted("No sample loop, raymarch, blur kernel, octaves, parallax or optional feature with texture reads was found in the shader or its own includes.", SIZE_SMALL)
		}
		return
	}
	column_width: f32 = shader_room() >= 600 ? 72 : 52
	part_width := px(shader_room() - 4 * (column_width + 4) - 4)
	if row(4) {
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
			if link("shader-reset-counts", "Reset edits", size = SIZE_SMALL) {
				for &v, i in s.values {
					for value, tier in q.plan.parts[i].values {
						field_set(&v.fields[tier], fmt.tprintf("%d", value))
					}
				}
			}
		}
		for name in sq.TIER_NAMES {
			if clay.UI()({layout = {sizing = {fixed(column_width), fit()}, childAlignment = {x = .Center}}}) {
				label(name, t.text_muted, SIZE_SMALL, .Semibold, .None)
			}
		}
	}
	plan, changed := shader_plan(q)
	dead_holders := make([dynamic]string, context.temp_allocator)
	if clay.UI(clay.ID("shader-parts"))({layout = {sizing = {grow(), fit()}, layoutDirection = .TopToBottom}}) {
		for &v, i in s.values {
			id := clay.ID("shader-part", u32(i))
			item := list_row(id, false)
			item.layout.padding = pad(0, 4)
			item.layout.childGap = pxu(4)
			item.border = {color = t.divider, width = {top = 1}}
			if clay.UI(id)(item) {
				if clay.UI()({layout = {sizing = {grow(), fit()}, layoutDirection = .TopToBottom}, clip = {horizontal = true}}) {
					entry := fmt.tprintf("%s (%s)", v.id, sq.PART_KIND_NAMES[v.kind])
					detail := presenters.shader_part_detail(q, v.id)
					short := elide(entry, .Mono, pxu(SIZE_SMALL), part_width)
					short_detail := elide(detail, .Regular, pxu(SIZE_SMALL), part_width)
					edited := plan.parts[i].values != q.plan.parts[i].values
					label(short, edited ? t.accent_text : t.text, SIZE_SMALL, .Mono, .None)
					label(short_detail, t.text_muted, SIZE_SMALL, wrap = .None)
					if hovered(id) && (entry != short || detail != short_detail) {
						tooltip(fmt.tprintf("%s: %s", entry, detail), .Regular)
					}
				}
				for &f, tier in v.fields {
					if clay.UI()({layout = {sizing = {fixed(column_width), fit()}, childAlignment = {x = .Center}}}) {
						switch v.kind {
						case .Feature, .Helper:
							on := field_text(&f) == "1"
							if toggle(fmt.tprintf("shader-on-%d-%d", i, int(tier)), &on) {
								field_set(&f, on ? "1" : "0")
							}
						case .Samples, .Steps, .Octaves, .Blur_Kernel, .Parallax, .Iterations:
							if holder := sq.off_holder(&q.analysis, plan, v.id, tier); holder != "" {
								label(elide(strings.trim_space(field_text(&f)), .Mono, pxu(SIZE_SMALL), px(column_width)), t.text_muted, SIZE_SMALL, .Mono, .None)
								found := false
								for h in dead_holders {
									found ||= h == holder
								}
								if !found {
									append(&dead_holders, holder)
								}
								break
							}
							n, ok := strconv.parse_int(strings.trim_space(field_text(&f)))
							_ = field(fmt.tprintf("shader-value-%d-%d", i, int(tier)), &f, "", invalid = !ok || n < 1, width = column_width)
						}
					}
				}
			}
		}
	}
	if q.analysis.entry != "" {
		// The analysis already computed the unedited plan's costs.
		costs := q.costs
		if changed {
			costs = sq.tier_costs(&q.program, &q.analysis, plan)
		}
		numbers :: proc(name: string, values: [sq.Tier]int, width: f32) {
			if row(4) {
				if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
					label(name, ui.theme.text, SIZE_SMALL, .Semibold)
				}
				for v in values {
					if clay.UI()({layout = {sizing = {fixed(width), fit()}, childAlignment = {x = .Center}}}) {
						label(fmt.tprintf("%d", v), ui.theme.text, SIZE_SMALL, .Mono, .None)
					}
				}
			}
		}
		reads, passes: [sq.Tier]int
		for c, tier in costs {
			reads[tier], passes[tier] = c.taps, c.iterations
		}
		numbers(q.analysis.kind == .Compute ? "Texture reads / thread" : "Texture reads / pixel", reads, column_width)
		numbers(q.analysis.kind == .Compute ? "Loop passes / thread" : "Loop passes / pixel", passes, column_width)
	}
	if len(dead_holders) > 0 {
		text := fmt.tprintf("Dimmed counts run inside %s, disabled at those tiers.", strings.join(dead_holders[:], ", ", context.temp_allocator))
		muted(break_long_words(text, .Regular, pxu(SIZE_SMALL), px(shader_room())), SIZE_SMALL)
	}
}

// The bench's numbers and pictures per tier.
@(private = "file")
shader_measured :: proc(q: ^usecases.Shader_Quality) {
	s := &app.shader
	t := ui.theme
	if column(SPACE_2) {
		if !q.has_bench {
			if s.bench {
				text := fmt.tprintf("After writing tiers, press Play in s&box and run Editor → toolgun → Measure %s tiers. Reload to compare results.", q.plan.shader)
				muted(break_long_words(text, .Regular, pxu(SIZE_SMALL), px(shader_room())), SIZE_SMALL)
				if q.bench_folder != "" {
					path_line("shader-bench-folder", q.bench_folder, t.text_muted)
				}
			} else {
				muted("Enable the editor benchmark in Output to measure GPU time and image quality.", SIZE_SMALL)
			}
			return
		}
		if row() {
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
				muted(fmt.tprintf("%s · %d × %d", q.bench.when_, q.bench.width, q.bench.height), SIZE_SMALL)
			}
			if button("shader-tune", "Tune from bench", enabled = s.writing == nil && shader_blocked() == "") {
				shader_write(tune = true)
			}
		}
		// Keep comparable columns aligned. On small windows the remaining
		// metrics move under the table, alongside the selected case.
		headers := [?]string{"Tier", "Shader ms", "Frame ms", "SSIM", "SD", "PSNR dB", "Changed", "Saved vs High"}
		widths := [?]f32{0, 72, 68, 56, 56, 64, 64, 272}
		n := shader_room() >= 820 ? 8 : shader_room() >= 540 ? 7 : 4
		if clay.UI()({layout = {sizing = {grow(), fit()}, padding = pad(8, 0), childGap = pxu(4)}}) {
			for h, k in headers[:n] {
				if clay.UI()({layout = {sizing = {k == 0 ? grow() : fixed(widths[k]), fit()}}}) {
					label(h, t.text_muted, SIZE_SMALL, .Semibold, .None)
				}
			}
		}
		list := clay.ID("shader-cases")
		_, _ = list_keys(list, &s.shown, len(q.bench.cases))
		if clay.UI(list)({layout = {sizing = {grow(), fit()}, layoutDirection = .TopToBottom}}) {
			for &c, i in q.bench.cases {
				id := clay.ID("shader-case", u32(i))
				if clicked(id) {
					s.shown = i
					focus_on(list)
				}
				item := list_row(id, s.shown == i)
				item.layout.padding = pad(8, 0)
				item.layout.childGap = pxu(4)
				item.layout.sizing.height = fixed(24)
				if clay.UI(id)(item) {
					cells: [8]string
					cells[0], cells[1] = c.name, fmt.tprintf("%.3f", sq.case_cost(&q.bench, &c))
					cells[2], cells[3] = fmt.tprintf("%.3f", c.frame.mean), presenters.ssim_text(c)
					if n >= 7 {
						cells[4], cells[5], cells[6] = fmt.tprintf("%.3f", c.effect.sd), presenters.psnr_text(c), presenters.changed_text(c)
					}
					if n == 8 {
						cells[7] = presenters.saving_text(&q.bench, &c)
					}
					for cell, k in cells[:n] {
						if clay.UI()({layout = {sizing = {k == 0 ? grow() : fixed(widths[k]), fit()}}, clip = {horizontal = true}}) {
							label(cell, t.text, SIZE_SMALL, k == 0 ? .Regular : .Mono, .None)
						}
					}
				}
			}
		}
		if s.shown >= 0 && s.shown < len(q.bench.cases) {
			c := &q.bench.cases[s.shown]
			if n == 4 {
				label(fmt.tprintf("SD %.3f ms · PSNR %s dB · Changed %s", c.effect.sd, presenters.psnr_text(c^), presenters.changed_text(c^)), t.text, SIZE_SMALL, .Mono)
			}
			if n < 8 && c.tier >= 0 && c.tier < 3 {
				label(fmt.tprintf("Saved vs High: %s", presenters.saving_text(&q.bench, c)), t.text, SIZE_SMALL)
			}
			caption := fmt.tprintf("%s (%s)", c.name, c.image)
			if c.tier == 3 {
				shader_picture(s.shown, false, caption, min(shader_room(), 480))
			} else if row(8) {
				width := min((shader_room() - 8) / 2, 480)
				shader_picture(s.shown, false, caption, width)
				shader_picture(s.shown, true, "Difference from High · 8×", width)
			}
		}
		muted(break_long_words(presenters.bench_passes_text(&q.bench), .Regular, pxu(SIZE_SMALL), px(shader_room())), SIZE_SMALL)
		muted("SD is the frame-to-frame spread. SSIM and PSNR compare each image with High.", SIZE_SMALL)
		for line in presenters.bench_verdicts(&q.bench) {
			muted(line, SIZE_SMALL)
		}
	}
}

@(private = "file")
shader_picture :: proc(index: int, diff: bool, caption: string, width: f32) {
	t := ui.theme
	read := app.shader.read
	if read == nil || index >= len(read.shader.pictures) {
		return
	}
	img := diff ? read.shader.diffs[index] : read.shader.pictures[index]
	if column(4) {
		if img.width > 0 {
			height := width * f32(img.height) / f32(img.width)
			draw := new(Custom_Draw, context.temp_allocator)
			draw^ = Shader_Draw{picture = index, diff = diff}
			if clay.UI()({
				layout = {sizing = {fixed(width), fixed(height)}},
				backgroundColor = t.viewport,
				custom = {customData = draw},
			}) {}
		} else {
			muted("Image unavailable", SIZE_SMALL)
		}
		label(break_long_words(caption, .Regular, pxu(SIZE_SMALL), px(width)), t.text_muted, SIZE_SMALL)
	}
}

// Draws a bench picture (or its difference) into its box.
shader_draw :: proc(box: clay.BoundingBox, d: Shader_Draw) {
	s := &app.shader
	read := s.read
	if read == nil || !job_done(read) || d.picture >= len(read.shader.pictures) {
		return
	}
	if s.textures_of != read {
		shader_textures_free()
		s.textures_of = read
	}
	slot := d.picture * 2 + (d.diff ? 1 : 0)
	for len(s.textures) <= slot {
		append(&s.textures, nil)
	}
	img := d.diff ? read.shader.diffs[d.picture] : read.shader.pictures[d.picture]
	if img.width == 0 {
		return
	}
	texture := s.textures[slot]
	if texture == nil {
		texture = sdl.CreateTexture(ui.renderer, .RGBA32, .STATIC, i32(img.width), i32(img.height))
		if texture == nil {
			return
		}
		_ = sdl.SetTextureScaleMode(texture, .LINEAR)
		_ = sdl.UpdateTexture(texture, nil, raw_data(img.pixels), i32(img.width * 4))
		s.textures[slot] = texture
	}
	to := sdl.FRect{box.x + 1, box.y + 1, box.width - 2, box.height - 2}
	_ = sdl.RenderTexture(ui.renderer, texture, nil, &to)
}

@(private = "file")
FOLLOW_CHOICES := [?]string{"Post processing", "Ambient occlusion", "Texture quality", "Shadow quality", "Volumetric fog", "Water quality", "Convar only"}

@(private = "file")
shader_side :: proc() {
	s := &app.shader
	t := ui.theme
	q := shader_result()
	slang := q != nil && (len(q.program.units) > 0 ? sq.specialized(&q.program.units[0]) : q.is_graph)
	if slang {
		s.mode = int(sq.Mode.Attribute)
	}
	if clay.UI(clay.ID("shader-side"))({
		layout = {sizing = {fixed(SHADER_INSPECTOR), grow()}, padding = pad(12, 8), childGap = pxu(8), layoutDirection = .TopToBottom},
		backgroundColor = t.surface,
		border = {color = t.divider, width = {left = 1}},
		clip = {vertical = true, childOffset = clay.GetScrollOffset()},
	}) {
		if disclosure("shader-tier-mode", "Tier selection", &s.mode_closed) {
			if row() {
				label("Name", t.text_muted, SIZE_SMALL)
				if field("shader-name", &s.name, "HUD_GLOW", path = true) {
					s.chosen = true
				}
			}
			if slang {
				muted("Slang uses a specialized attribute. Each tier keeps only its own branch.", SIZE_SMALL)
			} else {
				if segmented("shader-mode", {"Combo", "Attribute"}, &s.mode) {
					s.chosen = true
				}
				muted(s.mode == 0 ? "One variant per tier. Loops can unroll and features can switch off." : "One runtime variant. Loops stay intact and materials control features.", SIZE_SMALL)
			}
		}
		info := sq.FOLLOWS[sq.Follow(s.follow)]
		if disclosure("shader-video-settings", "Video setting", &s.follow_closed) {
			if choice_rows("shader-follow", FOLLOW_CHOICES[:], &s.follow, 2) {
				s.chosen = true
				info = sq.FOLLOWS[sq.Follow(s.follow)]
			}
			if info.note != "" {
				muted(info.note, SIZE_SMALL)
			}
		}
		if disclosure("shader-files", "Output", &s.output_closed) {
			label("Tiered shader", t.text_muted, SIZE_SMALL)
			if field("shader-output", &s.output, "name_quality.shader", path = true) {
				s.chosen = true
			}
			label("C# project", t.text_muted, SIZE_SMALL)
			if row() {
				_ = field("shader-project", &s.project, "Auto-detect", path = true)
				if button("shader-project-choose", "Choose…") {
					dialog_open_folder(.Shader_Project, strings.trim_space(field_text(&s.project)))
				}
			}
			if row() {
				_ = toggle("shader-bench", &s.bench)
				body("Write editor benchmark")
			}
			if row() {
				_ = toggle("shader-materials", &s.materials)
				body("Repoint project materials")
			}
			if q != nil && len(q.materials) > 0 {
				text := fmt.tprintf("%s use %s.", presenters.plural(len(q.materials), "material", "materials"), filepath.base(q.shader))
				muted(break_long_words(text, .Regular, pxu(SIZE_SMALL), px(SHADER_INSPECTOR - 24)), SIZE_SMALL)
			}
		}
		if disclosure("shader-symbols", "Shader symbols", &s.symbols_closed) {
			if name := strings.trim_space(field_text(&s.name)); name != "" {
				n := sq.names_of(strings.to_upper(name, context.temp_allocator), context.temp_allocator)
				if !slang {
					muted("Combo", SIZE_SMALL)
					path_line("shader-combo-name", n.combo, t.text)
				}
				muted("Attribute", SIZE_SMALL)
				path_line("shader-attribute-name", n.attribute, t.text)
				muted("Convar · 0–3 forces a tier, -1 follows settings", SIZE_SMALL)
				path_line("shader-convar-name", n.convar, t.text)
			}
			if info.convars != "" {
				label(break_long_words(info.convars, .Mono, pxu(SIZE_SMALL), px(SHADER_INSPECTOR - 24)), t.text, SIZE_SMALL, .Mono)
				muted(strings.join(info.tiers[:], ", ", context.temp_allocator), SIZE_SMALL)
			}
		}
	}
}
