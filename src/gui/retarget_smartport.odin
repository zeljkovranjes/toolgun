package main

import "core:fmt"
import "core:path/filepath"
import "core:strings"

import sdl "vendor:sdl3"

import "../domain"
import "../presenters"
import "../usecases"
import clay "../vendor/clay"

// Smart Port, over the retargeter's window as the clip editor is: a model
// with animations (the source) and a character (the target), how the two
// combine (the source's setup, or the target's with the source's clips
// added), where the new model goes, then Port with its progress, a Cancel and
// the outcome. The CLI's retarget smart-port does the same.

Smart_Port :: struct {
	open:   bool,
	mode:   int,
	fields: [Smartport_Field]Field,
	job:    ^Job,
	// Whether the port's outcome was taken note of.
	noted:  bool,
	// Output edits revalidate the destination without reopening either model.
	refresh:    bool,
	model_key:  string,
	output_key: string,
	problem:    string,
	systems:    [2]string,
	// The clips an Add port takes (ticked in the stock picker; every one
	// when empty), whether it keeps one of each duplicate, and whether the
	// proportion trick may reference the source's clips.
	only:        [dynamic]string,
	dedupe:      bool,
	trick:       bool,
}

Smartport_Field :: enum {
	Source,
	Graph,
	Target,
	Folder,
	Name,
}

@(private = "file")
SMARTPORT_FIELD_IDS := [Smartport_Field]string {
	.Source = "smart-port-source",
	.Graph  = "smart-port-graph",
	.Target = "smart-port-target",
	.Folder = "smart-port-folder",
	.Name   = "smart-port-name",
}

@(private = "file")
SMARTPORT_WIDTH :: 464
@(private = "file")
SMARTPORT_LABELS :: 80

@(private = "file")
SMARTPORT_MODES := [?]string{"Use source setup", "Add clips to target setup"}

@(private = "file")
SMARTPORT_MODE_TEXT := [?]string {
	"Use the source animations, events, rig settings and graph with the target mesh, materials and collision.",
	"Keep the target's graph and original animations. Select added clips with hr_smartport_clip.",
}

smart_port: Smart_Port

smartport_shown :: proc() -> bool {
	return smart_port.open
}

smartport_running :: proc() -> ^Job {
	return smart_port.job
}

smartport_busy :: proc() -> bool {
	return smart_port.job != nil && !job_done(smart_port.job)
}

// A new character must not inherit another model's graph, selection or result.
smartport_character :: proc(path: string) {
	p := &smart_port
	job_drop(&p.job)
	smartport_clear_picks()
	p.mode = 0
	field_set(&p.fields[.Source], "models/citizen/citizen.vmdl")
	field_set(&p.fields[.Graph], "")
	field_set(&p.fields[.Target], path)
	field_set(&p.fields[.Name], fmt.tprintf("%s_ported", filepath.stem(path)))
	field_set(&p.fields[.Folder], "models/smart_port")
}

// Opens Smart Port with the stock Citizen as the default source.
smartport_start :: proc() {
	p := &smart_port
	p.open = true
	if field_text(&p.fields[.Source]) == "" {
		field_set(&p.fields[.Source], "models/citizen/citizen.vmdl")
	}
	if field_text(&p.fields[.Target]) == "" {
		target := app.retarget.rigs[.Target].path
		if app.retarget.target_index >= 0 || target == "" {
			target = project_model(domain.MODEL_FILES[:], bones = true)
		}
		field_set(&p.fields[.Target], target)
	}
	if field_text(&p.fields[.Folder]) == "" {
		field_set(&p.fields[.Folder], "models/smart_port")
	}
	if field_text(&p.fields[.Name]) == "" {
		stem := filepath.stem(field_text(&p.fields[.Target]))
		field_set(&p.fields[.Name], stem != "" ? fmt.tprintf("%s_ported", stem) : "ported_character")
	}
	p.refresh = true
	focus_on(clay.ID(SMARTPORT_FIELD_IDS[.Target]))
}

// Another project was opened: a character of the one left stays there, with
// what was made of it.
smartport_follow :: proc(left: string) {
	p := &smart_port
	job_drop(&p.job)
	p.refresh = true
	if !usecases.project_holds(app.services, left, strings.trim_space(field_text(&p.fields[.Target]))) {
		return
	}
	target := project_model(domain.MODEL_FILES[:], bones = true)
	field_set(&p.fields[.Target], target)
	field_set(&p.fields[.Name], target != "" ? fmt.tprintf("%s_ported", filepath.stem(target)) : "ported_character")
}

@(private = "file")
smartport_close :: proc() {
	p := &smart_port
	if p.job != nil && !job_done(p.job) {
		return
	}
	job_drop(&p.job)
	p.open = false
	ui.again = true
}

// Stock picks are asset paths belonging to a particular source graph.
smartport_clear_picks :: proc() {
	for path in smart_port.only {
		delete(path)
	}
	clear(&smart_port.only)
}

// A file picked for the source or the target.
smartport_dialog_answer :: proc(purpose: Dialog, path: string) {
	p := &smart_port
	#partial switch purpose {
	case .Smartport_Source:
		smartport_clear_picks()
		field_set(&p.fields[.Source], path)
	case .Smartport_Graph:
		smartport_clear_picks()
		field_set(&p.fields[.Graph], path)
	case .Smartport_Folder:
		field_set(&p.fields[.Folder], path)
	case .Smartport_Target:
		field_set(&p.fields[.Target], path)
		if field_text(&p.fields[.Name]) == "" || strings.has_suffix(field_text(&p.fields[.Name]), "_ported") {
			field_set(&p.fields[.Name], fmt.tprintf("%s_ported", filepath.stem(path)))
		}
	}
	p.refresh = true
}

@(private = "file")
smartport_request :: proc() -> usecases.Smartport_Request {
	p := &smart_port
	engine := app.engine.? or_else {}
	target := strings.trim_space(field_text(&p.fields[.Target]))
	folder := strings.trim_space(field_text(&p.fields[.Folder]))
	if !strings.equal_fold(filepath.ext(target), ".vmdl") && folder != "" {
		folder = project_folder(folder)
	}
	return {
		source = strings.trim_space(field_text(&p.fields[.Source])),
		graph  = strings.trim_space(field_text(&p.fields[.Graph])),
		target = target,
		mode   = usecases.Smartport_Mode(p.mode),
		folder = folder,
		name   = strings.trim_space(field_text(&p.fields[.Name])),
		engine = engine.path,
		choice = p.mode == 1 ? domain.Clip_Choice{only = p.only[:]} : domain.Clip_Choice{},
		dedupe = p.mode == 1 && p.dedupe,
		proportions = p.trick ? .On : .Off,
	}
}

// Why Port cannot run yet, and the graph each side uses, found again only
// when an input changes.
@(private = "file")
smartport_problem :: proc() -> string {
	p := &smart_port
	r := smartport_request()
	model_key := fmt.tprintf("%q|%q|%q|%q", r.source, r.graph, r.target, r.engine)
	output_key := fmt.tprintf("%d|%q|%q", r.mode, r.folder, r.name)
	models_changed := p.refresh || model_key != p.model_key
	if models_changed {
		delete(p.model_key)
		delete(p.systems[0])
		delete(p.systems[1])
		p.model_key = strings.clone(model_key)
		p.systems[0], p.systems[1] = usecases.smartport_graph_systems(app.services, r)
		p.refresh = false
		ui.again = true
	}
	if models_changed || output_key != p.output_key {
		delete(p.output_key)
		delete(p.problem)
		p.output_key = strings.clone(output_key)
		p.problem = strings.clone(usecases.smartport_problem(app.services, r))
	}
	return p.problem
}

smartport_go :: proc() {
	p := &smart_port
	job_drop(&p.job)
	r := smartport_request()
	job := job_new(.Smart_Port)
	job.smartport_request = {
		source = job_text(job, r.source),
		graph  = job_text(job, r.graph),
		target = job_text(job, r.target),
		mode   = r.mode,
		folder = job_text(job, r.folder),
		name   = job_text(job, r.name),
		engine = job_text(job, r.engine),
		choice = {only = job_strings(job, r.choice.only)},
		dedupe = r.dedupe,
		proportions = r.proportions,
	}
	p.job, p.noted = job_go(job), false
}

// What the window shows of Smart Port, drawn over the retargeter.
smartport_frame :: proc() {
	p := &smart_port
	if !p.open {
		return
	}
	t := ui.theme
	running := smartport_busy()
	if job_done(p.job) && !p.noted {
		p.noted = true
		if p.job.ok {
			project_model_wrote(p.job.smartport_result.model_file, bones = true)
		}
	}
	if clay.UI(clay.ID("smart-port-overlay"))({
		layout = {sizing = {grow(), grow()}, childAlignment = {x = .Right}},
		floating = {attachTo = .Root, zIndex = 50},
	}) {
		if clay.UI(clay.ID("smart-port"))({
			layout = {sizing = {fixed(SMARTPORT_WIDTH), grow()}, padding = pad(SPACE_3, SPACE_3), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom},
			backgroundColor = t.surface,
			border = {color = t.border, width = {left = 1}},
		}) {
			heading("Smart Port")
			if clay.UI(clay.ID("smart-port-body"))({
				layout = {sizing = {grow(), grow()}, childGap = pxu(SPACE_2), layoutDirection = .TopToBottom},
				clip = {vertical = true, childOffset = clay.GetScrollOffset()},
			}) {
				smartport_outcome()
				smartport_models(running)
				divider()
				section_label("Transfer")
				mode := p.mode
				if segmented("smart-port-mode", SMARTPORT_MODES[:], &mode, enabled = !running) {
					p.mode = mode
				}
				muted(SMARTPORT_MODE_TEXT[p.mode], SIZE_SMALL)
				divider()
				section_label("Output")
				smartport_output(running)
			}
			divider()
			smartport_actions(running)
		}
	}
	if !running && key_pressed(sdl.K_ESCAPE) {
		smartport_close()
	}
}

// The outcome first: the progress of a port, what it made, or why it failed.
@(private = "file")
smartport_outcome :: proc() {
	p := &smart_port
	job := p.job
	if job == nil {
		return
	}
	if !job_done(job) {
		stage, done, total := usecases.smartport_progress_read(&job.smartport)
		if column(SPACE_1) {
			if stage == .Clips && total > 0 {
				body(fmt.tprintf("%s: %d of %d", usecases.SMARTPORT_STAGE_TEXT[stage], done, total))
				progress_bar(done * 1000 / total)
			} else {
				body(fmt.tprintf("%s…", usecases.SMARTPORT_STAGE_TEXT[stage]))
				progress_bar(-1)
			}
		}
		return
	}
	if job.error != "" {
		if banner(.Error) {
			glyph(.Error)
			banner_body("smart-port-error", fmt.tprintf("Smart Port did not finish: %s", job.error))
		}
		return
	}
	r := &job.smartport_result
	if banner(.Success) {
		glyph(.Success)
		banner_body("smart-port-created", fmt.tprintf("Created %s", r.model_path))
	}
	if button("smart-port-open", "Open VMDL") {
		retarget_open_source(r.model_file)
		app.retarget.side, app.retarget.tab = .Source, .Files
		stock_picker.open = false
		smartport_close()
		return
	}
	rows := make([dynamic][]string, context.temp_allocator)
	append(&rows, []string{"Model", r.model_file})
	if r.graph_path != "" {
		append(&rows, []string{"Graph", r.graph_path})
	}
	if r.graph2_path != "" {
		append(&rows, []string{"AnimGraph2", r.graph2_path})
	}
	clips_text := "copied (the skeletons match)"
	switch {
	case r.retargeted:
		clips_text = fmt.tprintf("retargeted, motion scaled by %.3f", r.motion_scale)
	case r.referenced > 0:
		clips_text = fmt.tprintf("%d referenced through the proportions layer, none copied", r.referenced)
	}
	append(&rows, []string{"Clips", clips_text})
	if r.proportions != "" {
		append(&rows, []string{"Proportions", r.proportions})
	}
	if len(r.left_out) > 0 {
		append(&rows, []string{"Left out", presenters.plural(len(r.left_out), "clip", "clips")})
	}
	append(&rows, []string{"Sequences", fmt.tprintf("%d", len(r.sequences))})
	append(&rows, []string{"Files", fmt.tprintf("%d", len(r.files))})
	if job.smartport_request.mode == .Add {
		append(&rows, []string{"Added clips", fmt.tprintf("%s, chosen with %s (0 plays the target's own)", presenters.plural(len(r.clips), "clip", "clips"), r.parameter)})
	}
	// A path is one word: whole, it would widen the panel past the window.
	for &pair in rows {
		pair[1] = break_long_words(pair[1], .Regular, pxu(SIZE_BODY), px(SMARTPORT_WIDTH - 2 * SPACE_3 - SMARTPORT_LABELS - SPACE_4))
	}
	key_values(rows[:], mono_values = false, label_width = SMARTPORT_LABELS)
	for w, i in r.warnings {
		if banner(.Warning) {
			glyph(.Warning)
			banner_body(fmt.tprintf("smart-port-warning-%d", i), w)
		}
	}
	if len(r.duplicates) > 0 {
		if banner(.Warning) {
			glyph(.Warning)
			if column(SPACE_1) {
				body(fmt.tprintf("%s hold the same motion as another clip:", presenters.plural(len(r.duplicates), "clip", "clips")))
				for d, k in r.duplicates {
					if k == 8 {
						muted(fmt.tprintf("and %d more", len(r.duplicates) - 8), SIZE_SMALL)
						break
					}
					muted(fmt.tprintf("%s is a %s of %s", d.clip, domain.DUP_KIND_TEXT[d.kind], d.of), SIZE_SMALL)
				}
			}
		}
	}
	if row() {
		if button("smart-port-show", "Show in file manager") {
			open_path(filepath.dir(r.model_file))
		}
		if button("smart-port-copy", "Copy path") {
			copy_text(r.model_file)
		}
	}
}

// The two models: a field each, with a picker, and the graph that drives each
// (the source's may be named: an AnimGraph2 .ag is often assigned on a
// renderer rather than in its model).
@(private = "file")
smartport_models :: proc(running: bool) {
	p := &smart_port
	picker :: proc(p: ^Smart_Port, which: Smartport_Field, placeholder: string, dialog: Dialog, running: bool) {
		if row() {
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
				if field(SMARTPORT_FIELD_IDS[which], &p.fields[which], placeholder, path = true) && (which == .Source || which == .Graph) {
					smartport_clear_picks()
				}
			}
			if button(fmt.tprintf("%s-choose", SMARTPORT_FIELD_IDS[which]), "Choose…", enabled = !running) {
				dialog_open_file(dialog)
			}
			if which == .Target && !running {
				if model := model_list_menu(.Retarget_Model, "smartport-models", "In this project", 168); model != nil {
					smartport_dialog_answer(.Smartport_Target, model.path)
				}
			}
		}
	}
	tile :: proc(p: ^Smart_Port, which: Smartport_Field, role, hint: string, dialog: Dialog, system: string, running: bool) {
		t := ui.theme
		if column(SPACE_1) {
			divider()
			section_label(fmt.tprintf("%s · %s", role, hint))
			picker(p, which, which == .Source ? "models/citizen/citizen.vmdl" : "Character VMDL or skinned file", dialog, running)
			if which == .Source {
				label("Graph (.vanmgrph or .ag)", t.text_muted, SIZE_SMALL, .Semibold, .None)
				picker(p, .Graph, "the graph its model names", .Smartport_Graph, running)
			}
			if system != "" {
				// A graph picked as a file shows as its asset path, so the
				// tile keeps its share of the row.
				shown := system
				if at := strings.index(system, " · "); at >= 0 {
					path, _ := strings.replace_all(system[at + len(" · "):], "\\", "/", context.temp_allocator)
					if assets := strings.last_index(path, "/Assets/"); assets >= 0 {
						path = path[assets + len("/Assets/"):]
					} else if filepath.is_abs(path) {
						path = filepath.base(path)
					}
					shown = fmt.tprintf("%s · %s", system[:at], path)
				}
				muted(fmt.tprintf("Driven by %s", shown), SIZE_SMALL)
			}
		}
	}
	tile(p, .Source, "Source", "Animation model", .Smartport_Source, p.systems[0], running)
	tile(p, .Target, "Target", "Character", .Smartport_Target, p.systems[1], running)
}

@(private = "file")
smartport_output :: proc(running: bool) {
	p := &smart_port
	if row(SPACE_3) {
		if clay.UI()({layout = {sizing = {fixed(96), fit()}}}) {
			muted("Folder")
		}
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
			_ = field(SMARTPORT_FIELD_IDS[.Folder], &p.fields[.Folder], "a folder inside Assets")
		}
		if button("smart-port-browse", "Browse…", enabled = !running) {
			dialog_open_folder(.Smartport_Folder)
		}
	}
	if row(SPACE_3) {
		if clay.UI()({layout = {sizing = {fixed(96), fit()}}}) {
			muted("Model name")
		}
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
			_ = field(SMARTPORT_FIELD_IDS[.Name], &p.fields[.Name], "ported_character")
		}
	}
	if row(SPACE_3) {
		_ = checkbox("smart-port-trick", &p.trick)
		muted("Reference the source's clips when the skeletons match (the proportion trick)", SIZE_SMALL)
	}
	if p.mode == 1 {
		if row(SPACE_3) {
			_ = checkbox("smart-port-dedupe", &p.dedupe)
			muted(len(p.only) > 0 ? fmt.tprintf("Keep one of each duplicate clip · %d clips ticked in the stock picker", len(p.only)) : "Keep one of each duplicate clip", SIZE_SMALL)
			if len(p.only) > 0 && !running && link("smart-port-clear-picks", "Use all", size = SIZE_SMALL) {
				smartport_clear_picks()
			}
		}
	}
	context.allocator = context.temp_allocator
	r := smartport_request()
	folder := r.folder
	if assets, _, ok := usecases.smartport_asset_path(r.target); ok && !filepath.is_abs(folder) {
		folder, _ = filepath.join({assets, folder})
	}
	if filepath.is_abs(folder) && r.name != "" {
		muted(break_long_words(fmt.tprintf("Creates %s/%s.vmdl with its data in %s_smart_port beside it. Originals are never overwritten.", folder, r.name, strings.to_lower(r.name)), .Regular, pxu(SIZE_SMALL), px(SMARTPORT_WIDTH - 2 * SPACE_3)), SIZE_SMALL)
	} else {
		muted("Choose a folder inside your project's Assets. Smart Port imports the character automatically.", SIZE_SMALL)
	}
	args := make([dynamic]string, context.temp_allocator)
	append(&args, "retarget", "smart-port", "--source", r.source)
	if r.graph != "" {
		append(&args, "--graph", r.graph)
	}
	append(&args, "--target", r.target, "--mode", r.mode == .Add ? "add" : "setup", "--to", r.folder, "--name", r.name)
	if len(r.choice.only) > 0 {
		append(&args, "--only", strings.join(r.choice.only, ","))
	}
	if r.dedupe {
		append(&args, "--dedupe")
	}
	if r.proportions == .On {
		append(&args, "--proportion-trick", "on")
	}
	command_line("smart-port-command", presenters.toolgun_command(..args[:]))
}

@(private = "file")
smartport_actions :: proc(running: bool) {
	p := &smart_port
	problem := running ? "" : smartport_problem()
	if !running && p.job != nil && p.job.ok {
		current, last := smartport_request(), &p.job.smartport_request
		if current.target == last.target && current.folder == last.folder && current.name == last.name {
			problem = "Exported. Choose a new name for another copy."
		}
	}
	if row() {
		enabled := !running && problem == ""
		if button("smart-port-go", "Export new VMDL", .Primary, enabled = enabled) || enabled && key_pressed(sdl.K_RETURN, CTRL) {
			smartport_go()
		}
		if running {
			if button("smart-port-cancel", "Cancel") {
				job_drop(&p.job)
			}
		} else if button("smart-port-close", "Close") {
			smartport_close()
		}
		if problem != "" {
			muted(problem, SIZE_SMALL)
		}
	}
}
