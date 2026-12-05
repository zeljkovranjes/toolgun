package main

import "core:fmt"
import "core:path/filepath"
import "core:strconv"
import "core:strings"

import sdl "vendor:sdl3"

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
}

Shader_State :: struct {
	started:   bool,
	path:      Field,
	project:   Field,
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
	s.shown = 0
}

shader_window_closed :: proc() {
	shader_textures_free()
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
	return jobs_collect(s.reading, s.writing) || shader_shot_pending()
}

// The shader as last read (or written).
shader_result :: proc() -> ^usecases.Shader_Quality {
	s := &app.shader
	if s.read == nil || !job_done(s.read) || !s.read.ok {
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
		field_set(&s.path, paths[0])
		shader_read()
	case .Shader_Project:
		field_set(&s.project, paths[0])
		shader_read()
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
	r.sets = shader_sets(allocator)
	return r
}

// The parts whose values differ from what was read.
@(private = "file")
shader_sets :: proc(allocator := context.temp_allocator) -> []usecases.Shader_Quality_Set {
	s := &app.shader
	q := shader_result()
	out := make([dynamic]usecases.Shader_Quality_Set, allocator)
	if q == nil {
		return out[:]
	}
	for &v in s.values {
		values, ok := shader_values(&v)
		if !ok {
			continue
		}
		for p in q.plan.parts {
			if p.id == v.id && p.values != values {
				append(&out, usecases.Shader_Quality_Set{v.id, values})
			}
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

shader_read :: proc() {
	s := &app.shader
	job_drop(&s.reading)
	s.error = ""
	path := strings.trim_space(field_text(&s.path))
	if path == "" {
		return
	}
	job := job_new(.Shader_Read)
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
	shader_copy_request(job, &r)
	job.shader.request = r
	job_drop(&s.wrote)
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
			job_drop(&s.read)
			s.read, s.reading = s.reading, nil
			shader_take(&s.read.shader.result)
		} else {
			s.error = strings.clone(s.reading.error, ui.ctx.allocator)
			job_drop(&s.reading)
		}
	}
	if s.writing != nil && job_done(s.writing) {
		job_drop(&s.wrote)
		s.wrote, s.writing = s.writing, nil
		// What was written is what is shown now.
		if s.wrote.ok {
			job_drop(&s.read)
			s.read = s.wrote
			s.wrote = nil
			shader_take(&s.read.shader.result)
			s.wrote_ok = true
		}
	}
}

// The window's fields from a result: the plan's values and settings.
@(private = "file")
shader_take :: proc(q: ^usecases.Shader_Quality) {
	s := &app.shader
	clear(&s.values)
	for p in q.plan.parts {
		v := Shader_Value{id = strings.clone(p.id, ui.ctx.allocator), kind = p.kind}
		for value, t in p.values {
			field_set(&v.fields[t], fmt.tprintf("%d", value))
		}
		append(&s.values, v)
	}
	if !s.chosen {
		field_set(&s.name, q.plan.name)
		field_set(&s.output, q.plan.output)
		s.mode = int(q.plan.mode)
		s.follow = int(q.plan.follow)
	}
	if strings.trim_space(field_text(&s.project)) == "" && q.project != "" {
		field_set(&s.project, q.project)
	}
	shader_textures_free()
	s.shown = 0
}

@(private = "file")
shader_command :: proc() -> string {
	r := shader_request()
	return presenters.shader_quality_command(r)
}

@(private = "file")
shader_blocked :: proc() -> string {
	s := &app.shader
	q := shader_result()
	switch {
	case s.reading != nil:
		return "Reading the shader…"
	case strings.trim_space(field_text(&s.path)) == "":
		return "Choose a .shader or a Shader Graph first."
	case q == nil:
		return s.error != "" ? s.error : "Nothing read yet."
	case len(q.analysis.parts) == 0:
		return "Nothing in this shader changes by tier."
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
shader_plan :: proc(q: ^usecases.Shader_Quality) -> sq.Plan {
	s := &app.shader
	plan := q.plan
	parts := make([dynamic]sq.Plan_Part, context.temp_allocator)
	for p in q.plan.parts {
		pp := p
		for &v in s.values {
			if v.id == p.id {
				if values, ok := shader_values(&v); ok {
					pp.values = values
				}
			}
		}
		append(&parts, pp)
	}
	plan.parts = parts
	return plan
}

// ---- the window ---------------------------------------------------------------------------------

shader_frame :: proc() {
	shader_poll()
	shader_shot_drive()
	s := &app.shader
	if !ui.dragging && len(ui.drops) > 0 {
		field_set(&s.path, ui.drops[0])
		clear(&ui.drops)
		ui.dropped = ""
		shader_read()
	}
	switch {
	case key_pressed(sdl.K_W, CTRL):
		window_close(.Shader)
		return
	case key_pressed(sdl.K_O, CTRL):
		dialog_open_file(.Shader_File)
	case key_pressed(sdl.K_C, CTRL + SHIFT):
		copy_text(shader_command())
	case key_pressed(sdl.K_RETURN, CTRL):
		shader_write()
	case key_pressed(sdl.K_F5):
		shader_read()
	}
	t := ui.theme
	if clay.UI(clay.ID("shader-root"))({layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom}, backgroundColor = t.background}) {
		shader_header()
		if clay.UI()({layout = {sizing = {grow(), grow()}}}) {
			shader_main()
			shader_side()
		}
	}
}

@(private = "file")
shader_wide :: proc() -> bool {
	return ui.width / ui.scale >= WIDE_LAYOUT
}

@(private = "file")
shader_summary :: proc() -> string {
	q := shader_result()
	if q == nil {
		return "Finds what makes a shader expensive and gives it quality tiers the video settings pick."
	}
	follow := sq.FOLLOWS[q.plan.follow]
	return fmt.tprintf("%s shader · %s · follows %s · read in %.2f s", sq.SHADER_KIND_NAMES[q.analysis.kind], presenters.plural(len(q.plan.parts), "part", "parts"), follow.label, q.seconds)
}

@(private = "file")
shader_header :: proc() {
	s := &app.shader
	t := ui.theme
	blocked := shader_blocked()
	busy := s.writing != nil
	if clay.UI()({
		layout = {sizing = {grow(), fit()}, padding = pad(SPACE_4, SPACE_3), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom},
		backgroundColor = t.surface,
		border = {color = t.border, width = {bottom = 1}},
	}) {
		if row(SPACE_3) {
			title("Shader quality")
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
				label(shader_summary(), t.text_muted, SIZE_SMALL)
			}
			if blocked != "" && !busy {
				if clay.UI()({layout = {sizing = {clay.SizingFit({max = px(shader_wide() ? 300 : 180)}), fit()}}}) {
					muted(blocked, SIZE_SMALL)
				}
			}
			if button("shader-write", busy ? "Writing…" : "Write tiers", .Primary, enabled = blocked == "" && !busy) {
				shader_write()
			}
			label("Ctrl+Enter", t.text_muted, SIZE_SMALL, wrap = .None)
		}
		command_line("shader-copy-command", shader_command())
	}
}

@(private = "file")
shader_main :: proc() {
	s := &app.shader
	t := ui.theme
	if clay.UI(clay.ID("shader-main"))({
		layout = {sizing = {grow(), grow()}, padding = pad(SPACE_4, SPACE_3), childGap = pxu(SPACE_3), layoutDirection = .TopToBottom},
		clip = {vertical = true, childOffset = clay.GetScrollOffset()},
	}) {
		shader_source()
		shader_result_banner()
		if strings.trim_space(field_text(&s.path)) == "" {
			shader_empty()
			return
		}
		if s.error != "" {
			if banner(.Error) {
				glyph(.Error)
				banner_body("shader-error", s.error)
			}
		}
		q := shader_result()
		if q == nil {
			if s.reading != nil {
				progress_bar(-1)
				muted("Reading the shader and its includes…", SIZE_SMALL)
			}
			return
		}
		shader_overview(q)
		shader_parts(q)
		shader_measured(q)
		if len(q.analysis.others) > 0 {
			if column(SPACE_1) {
				label(fmt.tprintf("Left as they are (%d)", len(q.analysis.others)), t.text, SIZE_SMALL, .Semibold, .None)
				for o, i in q.analysis.others {
					if i >= 12 {
						muted(fmt.tprintf("and %d more", len(q.analysis.others) - 12), SIZE_SMALL)
						break
					}
					label(o, t.text_muted, SIZE_SMALL, .Mono)
				}
			}
		}
		for n in q.notes {
			label(n, t.text_muted, SIZE_SMALL)
		}
		for n in q.analysis.notes {
			label(n, t.text_muted, SIZE_SMALL)
		}
	}
}

@(private = "file")
shader_source :: proc() {
	s := &app.shader
	if column(SPACE_2) {
		if panel_heading("Shader") {
			if button("shader-choose", "Choose file…") {
				dialog_open_file(.Shader_File)
			}
			if button("shader-reread", "Read again", enabled = strings.trim_space(field_text(&s.path)) != "" && s.reading == nil) {
				shader_read()
			}
		}
		if row() {
			if field("shader-path", &s.path, ".shader, .hlsl or Shader Graph .shdrgrph", path = true) {
				// Read once the path names a file: Enter or Read again.
			}
		}
		if key_pressed(sdl.K_RETURN) && focusable(clay.ID("shader-path")) {
			shader_read()
		}
	}
}

@(private = "file")
shader_empty :: proc() {
	t := ui.theme
	if clay.UI(clay.ID("shader-drop"))({
		layout = {sizing = {grow(), fit()}, padding = pad(SPACE_4, SPACE_6), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom, childAlignment = {x = .Center}},
		backgroundColor = ui.dragging ? t.selection : t.background,
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		border = {color = ui.dragging ? t.focus : t.border_strong, width = clay.BorderOutside(1)},
	}) {
		heading("No shader yet")
		label("Drop a .shader (HLSL in the VFX wrapper) or a Shader Graph here, or use Choose file… (Ctrl+O). toolgun lists its sample loops, raymarch steps, blur kernels, octaves, parallax and optional features, and writes tiers the video settings pick.", t.text_muted, SIZE_SMALL)
		if button("shader-drop-choose", "Choose file…") {
			dialog_open_file(.Shader_File)
		}
	}
}

// What the last write made, or why it failed.
@(private = "file")
shader_result_banner :: proc() {
	s := &app.shader
	t := ui.theme
	if s.writing != nil {
		if row(SPACE_2) {
			progress_bar(-1)
			label("Writing the tiered shader, its sidecar and the C#…", t.text_muted, SIZE_SMALL, wrap = .None)
		}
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
			for w in q.written {
				label(elide(w, .Mono, pxu(SIZE_SMALL), px(640), from_start = true), t.text_muted, SIZE_SMALL, .Mono, .None)
			}
			for c in q.tuned {
				label(c, t.text, SIZE_SMALL)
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
				label(sq.graph_count_text(c), t.text_muted, SIZE_SMALL)
			}
		}
		if a.entry != "" {
			body(fmt.tprintf("As written, %s does %s and %s per %s.", a.entry, presenters.plural(a.taps, "texture read", "texture reads"), presenters.plural(a.iterations, "loop pass", "loop passes"), a.kind == .Compute ? "thread" : "pixel"))
		}
		for e in a.existing {
			label(fmt.tprintf("Already reads a quality value: %s.", e), t.text_muted, SIZE_SMALL)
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
	column_width: f32 = shader_wide() ? 76 : 60
	tier_header :: proc(width: f32) {
		for name in sq.TIER_NAMES {
			if clay.UI()({layout = {sizing = {fixed(width), fit()}, childAlignment = {x = .Right}}}) {
				label(name, ui.theme.text_muted, SIZE_SMALL, .Semibold, .None)
			}
		}
	}
	if row(SPACE_2) {
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
			label("Part", t.text_muted, SIZE_SMALL, .Semibold, .None)
		}
		tier_header(column_width)
	}
	// A count inside a feature that is off at a tier does nothing there: shown greyed, not editable.
	plan := shader_plan(q)
	dead_holders := make([dynamic]string, context.temp_allocator)
	if clay.UI(clay.ID("shader-parts"))({
		layout = {sizing = {grow(), fit()}, layoutDirection = .TopToBottom},
		border = list_frame(false),
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
	}) {
		for &v, i in s.values {
			id := clay.ID("shader-part", u32(i))
			if clay.UI(id)(list_row(id, false)) {
				if clay.UI()({layout = {sizing = {grow(), fit()}, layoutDirection = .TopToBottom}}) {
					label(fmt.tprintf("%s (%s)", v.id, sq.PART_KIND_NAMES[v.kind]), t.text, SIZE_BODY, .Mono, .None)
					label(presenters.shader_part_detail(q, v.id), t.text_muted, SIZE_SMALL, wrap = .None)
				}
				for &f, tier in v.fields {
					if clay.UI()({layout = {sizing = {fixed(column_width), fit()}, childAlignment = {x = .Right}}}) {
						switch v.kind {
						case .Feature, .Helper:
							on := field_text(&f) == "1"
							if checkbox(fmt.tprintf("shader-on-%d-%d", i, int(tier)), &on) {
								field_set(&f, on ? "1" : "0")
							}
						case .Samples, .Steps, .Octaves, .Blur_Kernel, .Parallax, .Iterations:
							if holder := sq.off_holder(&q.analysis, plan, v.id, tier); holder != "" {
								label(strings.trim_space(field_text(&f)), t.text_muted, SIZE_SMALL, .Mono, .None)
								found := false
								for h in dead_holders {
									found ||= h == holder
								}
								if !found {
									append(&dead_holders, holder)
								}
								break
							}
							_, ok := strconv.parse_int(strings.trim_space(field_text(&f)))
							_ = field(fmt.tprintf("shader-value-%d-%d", i, int(tier)), &f, "", invalid = !ok, width = column_width - 8)
						}
					}
				}
			}
		}
	}
	if len(dead_holders) > 0 {
		muted(fmt.tprintf("Greyed counts do nothing at their tier: they run inside %s, which is off there.", strings.join(dead_holders[:], ", ", context.temp_allocator)), SIZE_SMALL)
	}
	// The live numbers: what each tier costs a pixel as edited.
	costs := sq.tier_costs(&q.program, &q.analysis, plan)
	if q.analysis.entry != "" {
		numbers :: proc(name: string, values: [sq.Tier]int, width: f32) {
			if row(SPACE_2) {
				if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
					label(name, ui.theme.text, SIZE_SMALL, .Semibold, .None)
				}
				for v in values {
					if clay.UI()({layout = {sizing = {fixed(width), fit()}, childAlignment = {x = .Right}}}) {
						label(fmt.tprintf("%d", v), ui.theme.text, SIZE_SMALL, .Mono, .None)
					}
				}
			}
		}
		reads, passes: [sq.Tier]int
		for c, tier in costs {
			reads[tier], passes[tier] = c.taps, c.iterations
		}
		numbers("Texture reads per pixel", reads, column_width)
		numbers("Loop passes per pixel", passes, column_width)
	}
	muted("High is the shader as written. Counts are whole numbers; a feature or helper is on (ticked) or off.", SIZE_SMALL)
}

// The bench's numbers and pictures per tier.
@(private = "file")
shader_measured :: proc(q: ^usecases.Shader_Quality) {
	s := &app.shader
	t := ui.theme
	if column(SPACE_2) {
		if panel_heading("Measured in s&box") {
			if button("shader-tune", "Tune from bench", enabled = q.has_bench && s.writing == nil) {
				shader_write(tune = true)
			}
		}
		if !q.has_bench {
			muted(fmt.tprintf("Not measured yet. Write the tiers with Bench ticked, then in the s&box editor press Play and run Editor → toolgun → Measure %s tiers. Its results land in %s.", q.plan.shader, q.bench_folder), SIZE_SMALL)
			return
		}
		muted(fmt.tprintf("%s, %dx%d. %s Shader ms is the GPU time of those passes against the frame without the shader, sd its spread frame to frame; SSIM and PSNR compare each tier's picture with High's.", q.bench.when_, q.bench.width, q.bench.height, presenters.bench_passes_text(&q.bench)), SIZE_SMALL)
		headers := [?]string{"Tier", "Shader ms", "sd", "Frame ms", "Saves against High", "SSIM", "PSNR dB", "Changed"}
		widths := [?]f32{88, 76, 60, 72, 236, 64, 64, 64}
		if row(SPACE_2) {
			for h, k in headers {
				if clay.UI()({layout = {sizing = {fixed(widths[k]), fit()}}}) {
					label(h, t.text_muted, SIZE_SMALL, .Semibold, .None)
				}
			}
		}
		list := clay.ID("shader-cases")
		_, _ = list_keys(list, &s.shown, len(q.bench.cases))
		if clay.UI(list)({layout = {sizing = {fit(), fit()}, layoutDirection = .TopToBottom}, border = list_frame(false), cornerRadius = clay.CornerRadiusAll(px(CORNER))}) {
			for &c, i in q.bench.cases {
				id := clay.ID("shader-case", u32(i))
				if clicked(id) {
					s.shown = i
				}
				if clay.UI(id)(list_row(id, s.shown == i)) {
					cells := [?]string{c.name, fmt.tprintf("%.3f", sq.case_cost(&q.bench, &c)), fmt.tprintf("%.3f", c.effect.sd), fmt.tprintf("%.3f", c.frame.mean), presenters.saving_text(&q.bench, &c), presenters.ssim_text(c), presenters.psnr_text(c), presenters.changed_text(c)}
					for cell, k in cells {
						if clay.UI()({layout = {sizing = {fixed(widths[k]), fit()}}}) {
							label(cell, t.text, SIZE_SMALL, k == 0 ? .Regular : .Mono, .None)
						}
					}
				}
			}
		}
		for line in presenters.bench_verdicts(&q.bench) {
			muted(line, SIZE_SMALL)
		}
		if s.shown >= 0 && s.shown < len(q.bench.cases) {
			c := q.bench.cases[s.shown]
			if row(SPACE_3) {
				shader_picture(s.shown, false, fmt.tprintf("%s (%s)", c.name, c.image))
				if c.tier != 3 {
					shader_picture(s.shown, true, "Difference from High, 8× brighter")
				}
			}
		}
	}
}

@(private = "file")
shader_picture :: proc(index: int, diff: bool, caption: string) {
	t := ui.theme
	s := &app.shader
	read := s.read
	width: f32 = shader_wide() ? 360 : 240
	height := width * 9 / 16
	if read != nil && index < len(read.shader.pictures) {
		img := read.shader.pictures[index]
		if img.width > 0 {
			height = width * f32(img.height) / f32(img.width)
		}
	}
	draw := new(Custom_Draw, context.temp_allocator)
	draw^ = Shader_Draw{picture = index, diff = diff}
	if column(SPACE_1) {
		if clay.UI()({
			layout = {sizing = {fixed(width), fixed(height)}},
			backgroundColor = t.viewport,
			cornerRadius = clay.CornerRadiusAll(px(CORNER)),
			border = {color = t.border, width = clay.BorderOutside(1)},
		}) {
			if clay.UI()({layout = {sizing = {grow(), grow()}}, custom = {customData = draw}}) {}
		}
		label(caption, t.text_muted, SIZE_SMALL, wrap = .None)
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
	width: f32 = shader_wide() ? 360 : 260
	if clay.UI(clay.ID("shader-side"))({
		layout = {sizing = {fixed(width), grow()}, padding = pad(SPACE_4, SPACE_4), childGap = pxu(SPACE_3), layoutDirection = .TopToBottom},
		backgroundColor = t.surface,
		border = {color = t.border, width = {left = 1}},
		clip = {vertical = true, childOffset = clay.GetScrollOffset()},
	}) {
		if panel_heading("Tiers") {}
		label("Name", t.text, SIZE_SMALL, .Semibold, .None)
		if field("shader-name", &s.name, "HUD_GLOW") {
			s.chosen = true
		}
		n := sq.names_of(strings.to_upper(strings.trim_space(field_text(&s.name)), context.temp_allocator), context.temp_allocator)
		// A Slang surface (Shader Graph's code) has no dynamic combos: only the attribute.
		surface := false
		if q := shader_result(); q != nil {
			surface = len(q.program.units) > 0 ? sq.is_surface(&q.program.units[0]) : q.is_graph
		}
		if surface {
			label(fmt.tprintf("Attribute %s, convar %s", n.attribute, n.convar), t.text_muted, SIZE_SMALL, .Mono)
			label("How the shader gets the tier", t.text, SIZE_SMALL, .Semibold, .None)
			s.mode = int(sq.Mode.Attribute)
			muted("A Slang surface has no dynamic combos: its tier is an int attribute that is a specialization constant, so each tier still compiles to its own variant.", SIZE_SMALL)
		} else {
			label(fmt.tprintf("%s, attribute %s, convar %s", n.combo, n.attribute, n.convar), t.text_muted, SIZE_SMALL, .Mono)
			label("How the shader gets the tier", t.text, SIZE_SMALL, .Semibold, .None)
			if segmented("shader-mode", {"Combo", "Attribute"}, &s.mode) {
				s.chosen = true
			}
			muted(s.mode == 0 ? "DynamicCombo: one variant per tier, counts fixed when it compiles (loops unroll). Features can turn off." : "An int attribute read at run time: one variant, loops do not unroll, features stay as the material sets them.", SIZE_SMALL)
		}
		label("Follows the video setting", t.text, SIZE_SMALL, .Semibold, .None)
		if column(SPACE_1) {
			for start := 0; start < len(FOLLOW_CHOICES); start += 2 {
				end := min(start + 2, len(FOLLOW_CHOICES))
				local := s.follow >= start && s.follow < end ? s.follow - start : -1
				if segmented(fmt.tprintf("shader-follow-%d", start), FOLLOW_CHOICES[start:end], &local) {
					s.follow = start + local
					s.chosen = true
				}
			}
		}
		info := sq.FOLLOWS[sq.Follow(clamp(s.follow, 0, len(sq.Follow) - 1))]
		if info.convars != "" {
			muted(fmt.tprintf("Reads %s: %s.", info.convars, strings.join(info.tiers[:], ", ", context.temp_allocator)), SIZE_SMALL)
		}
		if info.note != "" {
			muted(info.note, SIZE_SMALL)
		}
		muted(fmt.tprintf("The convar %s forces a tier (0 to 3); -1 follows the setting.", n.convar), SIZE_SMALL)
		divider()
		if panel_heading("Write") {}
		label("Tiered shader", t.text, SIZE_SMALL, .Semibold, .None)
		if field("shader-output", &s.output, "name_quality.shader") {
			s.chosen = true
		}
		label("Project (for the C#)", t.text, SIZE_SMALL, .Semibold, .None)
		if row() {
			_ = field("shader-project", &s.project, "Found above the shader", path = true)
			if button("shader-project-choose", "Choose…") {
				dialog_open_folder(.Shader_Project, strings.trim_space(field_text(&s.project)))
			}
		}
		if row() {
			_ = checkbox("shader-bench", &s.bench)
			label("Bench: Editor → toolgun → Measure tiers", t.text, SIZE_SMALL, wrap = .None)
		}
		if row() {
			_ = checkbox("shader-materials", &s.materials)
			label("Point the project's materials at it", t.text, SIZE_SMALL, wrap = .None)
		}
		if q := shader_result(); q != nil && len(q.materials) > 0 {
			muted(fmt.tprintf("%s use %s.", presenters.plural(len(q.materials), "material", "materials"), filepath.base(q.shader)), SIZE_SMALL)
		}
	}
}
