package main

import "core:fmt"
import "core:path/filepath"
import "core:strings"
import "core:sync"

import sdl "vendor:sdl3"

import "../domain"
import "../formats/model"
import "../presenters"
import "../usecases"
import clay "../vendor/clay"

// The open project's models, listed in every tool that opens one. The project
// is read once for all of them (Model_Index), and each tool says what it takes
// (MODEL_LISTS). In an empty window the list fills the room of the preview;
// with a model open the Models button puts it into the left dock.

// Where a list is.
Model_List_Id :: enum u8 {
	Gibs,
	Lod,
	Ragdoll,
	Sway,
	Anim,
	Publish,
	Rigger,
	Converter,
	Retarget_Target,
	Retarget_Model,
	Arm_Target,
	Arm_Weapon,
	Arm_Output,
	Face_Source,
	Face_Target,
	Weapon,
	Shader,
	Hold,
}

Model_List_Info :: struct {
	window:  Window,
	using spec: domain.Model_List_Spec,
	title:   string,
	// The line under a list that fills the window, and what its button opens.
	drop:    string,
	open:    string,
	dialog:  Dialog,
	// Drawn over the rows.
	head:    proc(),
	// What was opened and written, and what was changed by hand, as any text:
	// that is lost when another model opens.
	of:      proc() -> domain.Hand_Edits_At,
	changes: proc() -> string,
}

@(private = "file")
RIGGER_LIST_READS := [?]string{".fbx", ".obj", ".gltf", ".glb"}
@(private = "file")
CONVERTER_LIST_READS := [?]string{".fbx", ".gltf", ".glb"}
@(private = "file")
SHADER_LIST_READS := [?]string{".shader", ".shdrgrph"}

MODEL_LISTS := [Model_List_Id]Model_List_Info {
	.Gibs = {
		window = .Gibs, title = "Props", drop = "Or drop a VMDL, FBX, glTF, GLB, OBJ or DMX here.", open = "Open model…", dialog = .Gibs_Model,
		kinds = {.Prop, .Weapon, .Character, .Other_Rig}, first = {.Prop}, shows = {.Breakable, .Collision}, missing = {.Breakable},
		of = gibs_list_jobs, changes = gibs_list_changes,
	},
	.Lod = {
		window = .Lod, title = "Models", drop = "Or drop a VMDL, FBX, glTF, GLB, OBJ or DMX here.", open = "Open model…", dialog = .Lod_Model,
		kinds = {.Prop, .Weapon, .Clothing, .Character, .Other_Rig}, shows = {.Lods, .Collision}, missing = {.Lods, .Collision}, triangles = true,
	},
	.Ragdoll = {
		window = .Ragdoll, title = "Models with bones", drop = "Or drop a VMDL, FBX, glTF, GLB, VRM or DMX with bones here.", open = "Open model…", dialog = .Ragdoll_Model,
		kinds = {.Character, .Other_Rig}, first = {.Character}, shows = {.Ragdoll, .Hitboxes}, missing = {.Ragdoll, .Hitboxes}, bones = true,
		of = ragdoll_list_jobs, changes = ragdoll_list_changes,
	},
	.Sway = {
		window = .Sway, title = "Models with bones", drop = "Or drop a VMDL, FBX, glTF, GLB, VRM or DMX with bones here.", open = "Open model…", dialog = .Sway_Model,
		kinds = {.Character, .Clothing, .Other_Rig}, shows = {.Sway, .Jiggle}, bones = true,
		of = sway_list_jobs, changes = sway_list_changes,
	},
	.Anim = {
		window = .Anim_Check, title = "Models with bones", drop = "Or drop a VMDL, FBX, glTF, GLB, VRM, DMX or BVH here.", open = "Open model…", dialog = .Anim_Check_Model,
		kinds = {.Character, .Other_Rig}, shows = {.Animations}, bones = true,
	},
	.Publish = {
		window = .Publish, title = "Models", drop = "Or drop a VMDL here.", open = "Open model…", dialog = .Publish_Model,
		kinds = {.Prop, .Character, .Arms, .Weapon, .Clothing, .Other_Rig}, shows = {.Collision, .Ragdoll, .Not_Compiled},
		of = publish_list_jobs, changes = publish_list_changes,
	},
	.Rigger = {
		window = .Rigger, title = "Mesh files no model uses yet", drop = "Or drop an FBX, OBJ, glTF, GLB, MDL or GMA here.", open = "Choose file…", dialog = .Rigger_File,
		kinds = {.Mesh_File}, reads = RIGGER_LIST_READS[:],
		of = rigger_list_jobs, changes = rigger_list_changes,
	},
	.Converter = {
		window = .Converter, title = "Mesh files no model uses yet", drop = "Or drop an FBX, BVH, glTF, GLB, PMX, PMD or VMD here.", open = "Open file…", dialog = .Converter_File,
		kinds = {.Mesh_File}, reads = CONVERTER_LIST_READS[:],
	},
	.Retarget_Target = {
		window = .Retarget, title = "In this project",
		kinds = {.Character, .Other_Rig}, first = {.Character}, shows = {.Animations}, bones = true,
		of = retarget_list_jobs, changes = retarget_list_changes,
	},
	.Retarget_Model = {
		window = .Retarget,
		kinds = {.Character, .Other_Rig}, first = {.Character}, bones = true,
	},
	.Arm_Target = {
		window = .Arm, title = "In this project",
		kinds = {.Arms, .Character}, first = {.Arms}, shows = {.Animations}, bones = true, compiled = true,
		of = arm_list_jobs, changes = arm_list_changes,
	},
	.Arm_Weapon = {
		window = .Arm,
		kinds = {.Weapon}, compiled = true,
	},
	.Arm_Output = {
		window = .Arm,
		kinds = {.Weapon, .Arms, .Character}, first = {.Weapon}, bones = true,
	},
	.Face_Source = {
		window = .Face, title = "Heads with shapes",
		kinds = {.Prop, .Character, .Arms, .Weapon, .Clothing, .Other_Rig}, first = {.Character}, has = {.Morphs},
		head = proc() {face_list_head(FACE_SOURCE)},
		of = proc() -> domain.Hand_Edits_At {return face_list_jobs(FACE_SOURCE)},
		changes = proc() -> string {return face_list_changes(FACE_SOURCE)},
	},
	.Face_Target = {
		window = .Face, title = "Characters",
		kinds = {.Character}, shows = {.Morphs}, missing = {.Morphs}, bones = true,
		head = proc() {face_list_head(FACE_TARGET)},
		of = proc() -> domain.Hand_Edits_At {return face_list_jobs(FACE_TARGET)},
		changes = proc() -> string {return face_list_changes(FACE_TARGET)},
	},
	.Weapon = {
		window = .Weapon, title = "Imported before", drop = "Or drop an FBX, GLB or glTF here.", open = "Open file…", dialog = .Weapon_File,
		kinds = {.Weapon_Setup},
		of = weapon_list_jobs, changes = weapon_list_changes,
	},
	.Shader = {
		window = .Shader, title = "Shaders", drop = "Or drop a shader or Shader Graph here.", open = "Open…", dialog = .Shader_File,
		kinds = {.Shader}, reads = SHADER_LIST_READS[:],
		of = shader_list_jobs, changes = shader_list_changes,
	},
	.Hold = {
		window = .Hold, title = "In this project",
		kinds = {.Prop, .Weapon}, first = {.Prop},
	},
}

Model_List :: struct {
	// In the left dock though a model is open.
	open:         bool,
	// Its tool has no model open.
	empty:        bool,
	search:       Field,
	needs:        bool,
	// Opened for lack of one mark (from the project's page).
	gap:          Maybe(domain.Model_Mark),
	by_triangles: bool,
	groups:       bit_set[domain.Model_List_Hidden],
	// The rows shown, of the index's version they were chosen from.
	shown:        [dynamic]int,
	hidden:       [domain.Model_List_Hidden]int,
	total:        int,
	working:      int,
	version:      int,
	// The row the keyboard is at and the one the pointer went down on, by
	// row_key.
	cursor:       string,
	pressed:      string,
	reveal:       bool,
	// Its drop-down, and the one of several that is open.
	menu:         Choice_Menu,
	menu_of:      string,
	edits:        domain.Hand_Edits,
	// The file that waits for the user's word, and whether it was given.
	waiting:      Model_Waiting,
	agreed:       bool,
}

Model_Waiting :: struct {
	path:    string,
	// What it would take the place of.
	current: string,
	open:    proc(path: string),
	// When it was asked about.
	at:      u64,
}

model_lists: [Model_List_Id]Model_List

// ---- the project's models ---------------------------------------------------------------------

Model_Index :: struct {
	// The rows of every tool's list are in the job they were read by.
	shown:     ^Job,
	looking:   ^Job,
	looked_at: u64,
	// Read again once the running one ends; a job wrote something.
	again:     bool,
	wrote:     bool,
	// The project's file and the install they are of.
	project:   string,
	engine:    string,
	// Counts what the lists are made of anew.
	version:   int,
	early:     bool,
	gaps:      [Model_Gap]int,
}

Model_Job :: struct {
	last:    u64,
	result:  usecases.Project_Models,
	// The names, before anything is known of them.
	early:   []domain.Project_Model_Row,
	named:   bool,
	// Pictures to make, and each one once ready.
	wanted:  []Model_Thumb_Wanted,
	images:  []model.Image,
	ready:   []bool,
}

model_job_run :: proc(job: ^Job, s: usecases.Services) {
	j := &job.models
	engine := job.engine.? or_else {}
	#partial switch job.kind {
	case .Project_Models:
		early :: proc(data: rawptr, rows: []domain.Project_Model_Row) {
			j := (^Model_Job)(data)
			j.early = rows
			sync.atomic_store(&j.named, true)
			wake()
		}
		j.result, job.error = usecases.project_models(s, job.path, engine.path, j.last, {early, j}, &job.progress)
		job.ok = job.error == ""
	case .Model_Thumbs:
		for w, k in j.wanted {
			if usecases.progress_cancelled(&job.progress) {
				return
			}
			img, kind, p := usecases.project_model_preview(s, w.thumb, w.file, engine.path, MODEL_THUMB_PIXELS)
			if kind == .Model {
				img = preview_render_model(p, MODEL_THUMB_PIXELS)
			}
			j.images[k] = img
			sync.atomic_store(&j.ready[k], true)
			wake()
		}
		job.ok = true
	}
}

// A Toolgun window is in front again.
model_index_focus :: proc() {
	s := &app.project.index
	if s.project != "" && sdl.GetTicks() - s.looked_at > 3000 {
		s.again = true
		windows[.Main].again = true
	}
}

// Gives up rows and all that still points into them.
@(private = "file")
model_index_drop :: proc(job: ^^Job) {
	if job^ == nil {
		return
	}
	job_drop(job)
	for &t in model_thumbs {
		clear(&t.wanted)
	}
}

model_index_poll :: proc() {
	s := &app.project.index
	changed := false
	if job := s.looking; job_done(job) {
		s.looking = nil
		if job.ok && !job.models.result.same {
			model_index_drop(&s.shown)
			s.shown = job
			changed = true
		} else {
			// The lists may show the names it found first.
			changed = s.early
			s.early = false
			model_index_drop(&job)
		}
	} else if job != nil && s.shown == nil && !s.early && sync.atomic_load(&job.models.named) {
		s.early, changed = true, true
	}
	s.again |= sync.atomic_exchange(&s.wrote, false)
	// The file, not its folder: that can have more than one.
	project := project_directory() == "" ? "" : project_file()
	engine, _ := app.engine.?
	if project != s.project {
		model_index_drop(&s.shown)
		model_index_drop(&s.looking)
		s.project = strings.clone(project, windows[.Main].ctx.allocator)
		s.again, changed = project != "", true
		s.early = false
		// What was searched for is not in this one.
		for &l in model_lists {
			model_search_clear(&l)
		}
	}
	if project != "" && s.looking == nil && project_model_ready() && (s.again || engine.path != s.engine) {
		s.again, s.early = false, false
		s.engine = strings.clone(engine.path, windows[.Main].ctx.allocator)
		s.looked_at = sdl.GetTicks()
		job := job_new(.Project_Models)
		job.path = job_text(job, project)
		job.engine = app.engine
		if s.shown != nil {
			job.models.last = s.shown.models.result.signature
		}
		s.looking = job_go(job)
	}
	if changed {
		s.version += 1
		model_gaps_count()
		for &w in windows {
			w.again = true
		}
	}
}

// The rows to list, and whether more than their names is known.
@(private = "file")
model_index_rows :: proc() -> (rows: []domain.Project_Model_Row, known: bool) {
	s := &app.project.index
	switch {
	case s.shown != nil:
		return s.shown.models.result.rows, true
	case s.early && s.looking != nil:
		return s.looking.models.early, false
	}
	return
}

// The open project's row of a file a tool has open.
model_row_of :: proc(path: string) -> ^domain.Project_Model_Row {
	rows, known := model_index_rows()
	if !known || path == "" {
		return nil
	}
	for &row in rows {
		if row.kind != .Weapon_Setup && domain.same_path(row.path, path) {
			return &row
		}
	}
	return nil
}

// The row of a weapon made before.
model_setup_row :: proc(asset: string) -> ^domain.Project_Model_Row {
	rows, _ := model_index_rows()
	for &row in rows {
		if row.kind == .Weapon_Setup && row.asset == asset {
			return &row
		}
	}
	return nil
}

@(private = "file")
row_key :: proc(row: domain.Project_Model_Row) -> string {
	return row.kind == .Weapon_Setup ? row.asset : row.path
}

// ---- what the project lacks -------------------------------------------------------------------

// The lines on the project's page.
Model_Gap :: enum u8 {
	Collision,
	Lods,
	Ragdoll,
	Hitboxes,
	Mesh_Files,
}

@(private = "file")
MODEL_GAPS := [Model_Gap]struct {
	list:      Model_List_Id,
	mark:      Maybe(domain.Model_Mark),
	one, many: string,
	link:      string,
	tool:      presenters.Tool_Part,
} {
	.Collision  = {.Lod, .Collision, "model without collision", "models without collision", "Make collision", .Lod},
	.Lods       = {.Lod, .Lods, "large model without LODs", "large models without LODs", "Make LODs", .Lod},
	.Ragdoll    = {.Ragdoll, .Ragdoll, "character without a ragdoll", "characters without a ragdoll", "Make ragdolls", .Ragdoll},
	.Hitboxes   = {.Ragdoll, .Hitboxes, "character without hitboxes", "characters without hitboxes", "Make hitboxes", .Ragdoll},
	.Mesh_Files = {.Rigger, nil, "mesh file no model uses yet", "mesh files no model uses yet", "Show them", .Rigger},
}

@(private = "file")
model_gaps_count :: proc() {
	s := &app.project.index
	s.gaps = {}
	rows, known := model_index_rows()
	if !known {
		return
	}
	for gap, g in MODEL_GAPS {
		shown, _, _, _ := domain.model_list(rows, MODEL_LISTS[gap.list], {needs_work = gap.mark != nil, gap = gap.mark}, context.temp_allocator)
		s.gaps[g] = len(shown)
	}
}

// On the project's page: what could be done, each line leading to its tool.
model_gaps_panel :: proc() {
	s := &app.project.index
	any := false
	for count in s.gaps {
		any ||= count > 0
	}
	if !any {
		return
	}
	if column(SPACE_2) {
		section_label("Models")
		for count, g in s.gaps {
			if count == 0 {
				continue
			}
			gap := MODEL_GAPS[g]
			if row(SPACE_3) {
				body(presenters.plural(count, gap.one, gap.many))
				if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
				if link("project-gap", gap.link, index = u32(g)) {
					model_list_show(gap.list, gap.mark, gap.tool)
				}
			}
		}
	}
}

// Opens a tool with its list on what lacks mark.
model_list_show :: proc(id: Model_List_Id, mark: Maybe(domain.Model_Mark), tool: presenters.Tool_Part) {
	tool_open(tool)
	w := &windows[MODEL_LISTS[id].window]
	if w.window == nil {
		return
	}
	l := &model_lists[id]
	l.open, l.needs, l.gap, l.version = true, mark != nil, mark, -1
	model_search_clear(l)
	w.hide_tree = false
	w.again = true
}

@(private = "file")
model_search_clear :: proc(l: ^Model_List) {
	l.search.cursor, l.search.anchor = 0, 0
	clear(&l.search.text)
}

// ---- pictures ---------------------------------------------------------------------------------

@(private = "file")
MODEL_THUMB :: 36
@(private = "file")
MODEL_THUMB_PIXELS :: 96
// Kept at most, those not on screen going first.
@(private = "file")
MODEL_THUMBS_KEPT :: 300

Model_Thumb_Wanted :: struct {
	key, thumb, file: string,
	modified:         i64,
}

Model_Thumb_Draw :: struct {
	texture: ^sdl.Texture,
}

@(private = "file")
Model_Thumb :: struct {
	texture:  ^sdl.Texture,
	asked:    bool,
	// The file's time it was made at.
	modified: i64,
	seen:     u64,
}

// A window's pictures: a texture belongs to its renderer.
@(private = "file")
Model_Thumbs :: struct {
	made:   map[string]Model_Thumb,
	making: ^Job,
	wanted: [dynamic]Model_Thumb_Wanted,
}

@(private = "file")
model_thumbs: [Window]Model_Thumbs

model_thumbs_busy :: proc(window: Window) -> bool {
	return jobs_busy(model_thumbs[window].making)
}

model_lists_release :: proc(window: Window) {
	s := &model_thumbs[window]
	for _, thumb in s.made {
		if thumb.texture != nil {
			sdl.DestroyTexture(thumb.texture)
		}
	}
	job_drop(&s.making)
	if window == .Main {
		return
	}
	s^ = {}
	for info, id in MODEL_LISTS {
		if info.window == window {
			model_lists[id] = {}
		}
	}
}

model_thumb :: proc(row: domain.Project_Model_Row) {
	s := &model_thumbs[ui.kind]
	key := row_key(row)
	thumb, there := &s.made[key]
	if !there {
		s.made[strings.clone(key)] = {}
		thumb = &s.made[key]
	}
	thumb.seen = ui.last_frame
	if !thumb.asked || thumb.modified != row.modified {
		file := row.compiled_only || row.missing ? "" : row.path
		append(&s.wanted, Model_Thumb_Wanted{key, row.thumb, file, row.modified})
	}
	t := ui.theme
	if clay.UI()({
		layout = {sizing = {fixed(MODEL_THUMB), fixed(MODEL_THUMB)}, childAlignment = {x = .Center, y = .Center}},
		backgroundColor = t.raised,
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
	}) {
		if thumb.texture != nil {
			draw := new(Custom_Draw, context.temp_allocator)
			draw^ = Model_Thumb_Draw{thumb.texture}
			if clay.UI()({layout = {sizing = {grow(), grow()}}, custom = {customData = draw}}) {}
		}
	}
}

// Takes the pictures that are ready and asks for those the rows in view miss.
// After the rows: what they are called by lasts no longer than the frame.
model_thumbs_poll :: proc() {
	s := &model_thumbs[ui.kind]
	if job := s.making; job != nil {
		// Asked before done: what is ready after that is seen next time.
		ended := job_done(job)
		for w, k in job.models.wanted {
			if !sync.atomic_load(&job.models.ready[k]) || job.models.wanted[k].key == "" {
				continue
			}
			job.models.wanted[k].key = ""
			thumb, there := &s.made[w.key]
			if !there {
				continue
			}
			img := job.models.images[k]
			texture: ^sdl.Texture
			if img.width > 0 {
				texture = sdl.CreateTexture(ui.renderer, .RGBA32, .STATIC, i32(img.width), i32(img.height))
				if texture != nil {
					_ = sdl.SetTextureScaleMode(texture, .LINEAR)
					_ = sdl.SetTextureBlendMode(texture, sdl.BLENDMODE_BLEND)
					_ = sdl.UpdateTexture(texture, nil, raw_data(img.pixels), i32(img.width * 4))
				}
			}
			if thumb.texture != nil {
				sdl.DestroyTexture(thumb.texture)
			}
			thumb.texture = texture
			ui.again = true
		}
		if !ended {
			clear(&s.wanted)
			return
		}
		job_drop(&s.making)
	}
	if len(s.wanted) == 0 {
		return
	}
	if len(s.made) > MODEL_THUMBS_KEPT {
		gone := make([dynamic]string, context.temp_allocator)
		for key, thumb in s.made {
			if ui.last_frame - thumb.seen > 1000 {
				append(&gone, key)
			}
		}
		for key in gone {
			if texture := s.made[key].texture; texture != nil {
				sdl.DestroyTexture(texture)
			}
			kept, _ := delete_key(&s.made, key)
			delete(kept)
		}
	}
	// A handful at a time: what is scrolled to next does not wait long.
	count := min(len(s.wanted), 8)
	job := job_new(.Model_Thumbs)
	allocator := job_allocator(job)
	job.engine = app.engine
	job.models.wanted = make([]Model_Thumb_Wanted, count, allocator)
	job.models.images = make([]model.Image, count, allocator)
	job.models.ready = make([]bool, count, allocator)
	for w, k in s.wanted[:count] {
		job.models.wanted[k] = {job_text(job, w.key), job_text(job, w.thumb), job_text(job, w.file), w.modified}
		if thumb, there := &s.made[w.key]; there {
			thumb.asked, thumb.modified = true, w.modified
		}
	}
	clear(&s.wanted)
	s.making = job_go(job)
}

// ---- hand edits -------------------------------------------------------------------------------

// Remembers what was changed by hand when a window's models were read and
// written: at the start of each of its frames, before it takes what finished.
model_lists_watch :: proc() {
	for &info, id in MODEL_LISTS {
		if info.window == ui.kind && info.of != nil {
			domain.hand_edits_watch(&model_lists[id].edits, info.of(), info.changes())
		}
	}
}

model_list_changed :: proc(id: Model_List_Id) -> bool {
	info := &MODEL_LISTS[id]
	return info.of != nil && domain.hand_edits_changed(model_lists[id].edits, info.changes())
}

// What is changed by hand is in a file of its own, or came from one.
model_list_saved :: proc(id: Model_List_Id) {
	domain.hand_edits_saved(&model_lists[id].edits, MODEL_LISTS[id].changes())
}

// Whether a file has to wait, as the changes made by hand to current would
// be lost. Every way to open one asks this first: a list, a dialog, a drop.
// open gets the path once more when the user says so, and is not held up then.
model_open_waits :: proc(id: Model_List_Id, path, current: string, open: proc(path: string)) -> bool {
	l := &model_lists[id]
	if l.agreed || !model_list_changed(id) {
		l.waiting = {}
		return false
	}
	w := &windows[MODEL_LISTS[id].window]
	l.waiting = {strings.clone(path, w.ctx.allocator), strings.clone(current, w.ctx.allocator), open, w.last_frame}
	w.again = true
	return true
}

// Whether a window stays open to ask first, as a tool in it holds changes made
// by hand that are not saved. Closed a second time it goes, once that could be
// read.
window_close_waits :: proc(w: ^Ui) -> bool {
	if w.closing != 0 {
		return sdl.GetTicks() - w.closing < ANSWER_AFTER_MS
	}
	for info, id in MODEL_LISTS {
		if windows[info.window].window == w.window && model_list_changed(id) {
			w.closing, w.again = max(sdl.GetTicks(), 1), true
			return true
		}
	}
	return false
}

// The tools that hold changes made by hand that are not saved.
@(private = "file")
tools_unsaved :: proc() -> bit_set[Window] {
	out: bit_set[Window]
	for info, id in MODEL_LISTS {
		if windows[info.window].window != nil && model_list_changed(id) {
			out += {info.window}
		}
	}
	return out
}

// Whether Toolgun goes on to ask first, as quitting closes every window with what
// is not saved in it. The main window asks, or one of those tools while that is
// closed. Told to quit a second time it does.
quit_waits :: proc() -> bool {
	unsaved := tools_unsaved()
	if unsaved == {} {
		return false
	}
	if asks, asked := app.quitting.?; asked {
		return sdl.GetTicks() - windows[asks].closing < ANSWER_AFTER_MS
	}
	asks := Window.Main
	if windows[.Main].window == nil {
		for kind in unsaved {
			// A part that is hidden is behind another of its tool.
			for &w in windows {
				if window_shown(&w) && w.window == windows[kind].window {
					asks = w.kind
				}
			}
		}
	}
	w := &windows[asks]
	app.quitting = asks
	w.closing, w.again = max(sdl.GetTicks(), 1), true
	if shot.path == "" {
		_ = sdl.RaiseWindow(w.window)
	}
	return true
}

@(private = "file")
window_close_ask :: proc() {
	if ui.closing == 0 {
		return
	}
	quitting := app.quitting == ui.kind
	question := "Close it? What you changed is not saved."
	if quitting {
		tools: bit_set[presenters.Tool]
		for kind in tools_unsaved() {
			tools += {presenters.TOOL_PARTS[window_part(kind).?].tool}
		}
		if tools == {} {
			// Saved or closed meanwhile.
			app.quitting, ui.closing = nil, 0
			return
		}
		question = presenters.quit_question(tools)
	}
	if clay.UI()({layout = {sizing = {grow(), fit()}, padding = pad(SPACE_2, SPACE_2)}, backgroundColor = ui.theme.surface}) {
		if banner(.Warning) {
			glyph(.Warning)
			banner_body("close-ask", question)
			if button("close-ask-close", quitting ? "Quit" : "Close it", .Primary) && answer_counts(ui.closing) {
				event := sdl.Event{window = {type = .WINDOW_CLOSE_REQUESTED, windowID = sdl.GetWindowID(ui.window)}}
				if quitting {
					event = {type = .QUIT}
				}
				_ = sdl.PushEvent(&event)
			}
			if button("close-ask-stay", "Keep working") || act_cancel() {
				ui.closing, ui.again = 0, true
				if quitting {
					app.quitting = nil
				}
			}
		}
	}
}

// Asks about the file that waits, over whatever the tool shows.
model_lists_ask :: proc() {
	window_close_ask()
	for &info, id in MODEL_LISTS {
		l := &model_lists[id]
		if info.window != ui.kind || l.waiting.open == nil {
			continue
		}
		if !model_list_changed(id) {
			// Written meanwhile: nothing is asked, and nothing opens by itself.
			l.waiting = {}
			continue
		}
		agreed := false
		if clay.UI()({layout = {sizing = {grow(), fit()}, padding = pad(SPACE_2, SPACE_2)}, backgroundColor = ui.theme.surface}) {
			if banner(.Warning) {
				glyph(.Warning)
				banner_body(fmt.tprintf("model-ask-%d", int(id)), model_question(l.waiting))
				agreed = button("model-ask-open", "Open it", .Primary, index = u32(id)) && answer_counts(l.waiting.at)
				if button("model-ask-stay", "Keep working", index = u32(id)) {
					l.waiting = {}
					ui.again = true
				}
			}
		}
		if agreed {
			waiting := l.waiting
			l.waiting = {}
			l.agreed = true
			waiting.open(waiting.path)
			l.agreed = false
			ui.again = true
		}
	}
}

@(private = "file")
model_question :: proc(w: Model_Waiting) -> string {
	// As the lists have it, else the file's.
	name_of :: proc(path: string) -> string {
		rows, _ := model_index_rows()
		for row in rows {
			if domain.same_path(row_key(row), path) {
				return row.name
			}
		}
		return strings.equal_fold(filepath.ext(path), ".vmdl") ? filepath.stem(path) : filepath.base(path)
	}
	name, current := name_of(w.path), name_of(w.current)
	if domain.same_path(w.path, w.current) {
		return fmt.tprintf("Open %s again? Your changes to it are lost.", name)
	}
	if name == current {
		name = fmt.tprintf("%s in %s", name, filepath.base(filepath.dir(w.path)))
		current = fmt.tprintf("the one in %s", filepath.base(filepath.dir(w.current)))
	}
	return fmt.tprintf("Open %s? Your changes to %s are lost.", name, current)
}

// What a tool opened, writes and wrote, by its jobs. One that failed wrote
// nothing.
model_list_at :: proc(opened, writing, written: ^Job) -> (at: domain.Hand_Edits_At) {
	if opened != nil {
		at.opened, at.again = opened.serial, opened.again
	}
	if writing != nil {
		at.writing = writing.serial
	}
	if written != nil && job_done(written) && written.ok {
		at.written = written.serial
	}
	return
}

// Sway's chains as the command would set them, and the bones in each.
@(private = "file")
sway_list_changes :: proc() -> string {
	b := strings.builder_make(context.temp_allocator)
	for c in app.sway.chains {
		fmt.sbprint(&b, c.edited ? presenters.sway_edit_text(c) : c.name, c.bones)
	}
	return strings.to_string(b)
}

@(private = "file")
sway_list_jobs :: proc() -> domain.Hand_Edits_At {
	return model_list_at(app.sway.opened, app.sway.writing, app.sway.written)
}

// ---- where the list is ------------------------------------------------------------------------

// Beside a tool's Open…: the list, with a model open. An empty window has it
// in the middle already.
model_list_button :: proc(id: Model_List_Id) {
	l := &model_lists[id]
	if project_directory() == "" {
		l.open = false
		return
	}
	// An open list can always be closed, also one with nothing left in it.
	if l.empty || !l.open && !model_list_any(id) {
		return
	}
	if button("model-list-button", "Models", l.open ? .Primary : .Normal) {
		l.open = !l.open
		if l.open {
			ui.hide_tree = false
			focus_on(clay.ID(MODEL_SEARCH[id]))
		}
	}
	if hovered(clay.ID("model-list-button")) {
		tooltip(l.open ? "Close the list" : fmt.tprintf("The models of %s", app.project.title), .Regular)
	}
}

// Room for the dock beside a tool's preview and settings.
@(private = "file")
MODEL_DOCK_FROM :: 944

model_list_docked :: proc(id: Model_List_Id) -> bool {
	return model_lists[id].open && project_directory() != "" && workspace_width() >= MODEL_DOCK_FROM
}

// The list in the left dock, in place of what the tool has there. empty: the
// tool has no model, and the list is in the middle.
model_list_dock :: proc(id: Model_List_Id, current: string, empty: bool) -> (picked: ^domain.Project_Model_Row, shown: bool) {
	if l := &model_lists[id]; l.empty != empty {
		l.empty = empty
		if !empty && workspace_width() < MODEL_DOCK_FROM {
			// It would cover the model that opens now.
			l.open = false
		}
		ui.again = true
	}
	if empty || !model_list_docked(id) {
		return
	}
	if clay.UI(clay.ID("model-dock"))({
		layout = {sizing = {fixed(280), grow()}, layoutDirection = .TopToBottom},
		backgroundColor = ui.theme.surface,
		border = {color = ui.theme.border, width = {right = 1}},
	}) {
		picked = model_list_draw(id, current)
	}
	return picked, true
}

// The list in the middle of a window: with no model open, or asked for where
// there is no room for the dock. shown is false when there is nothing to
// list, for the tool's own hint.
model_list_main :: proc(id: Model_List_Id, current: string, empty: bool) -> (picked: ^domain.Project_Model_Row, shown: bool) {
	if project_directory() == "" || !empty && (!model_lists[id].open || workspace_width() >= MODEL_DOCK_FROM) {
		return
	}
	if empty && !model_list_any(id) {
		return
	}
	info := &MODEL_LISTS[id]
	t := ui.theme
	if clay.UI(clay.ID("model-main", u32(id)))({
		layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom},
		backgroundColor = ui.dragging ? t.selection : t.background,
	}) {
		picked = model_list_draw(id, current)
		if picked != nil && !empty {
			// It covers the model that opens now.
			model_lists[id].open = false
		}
		if empty && info.drop != "" {
			if clay.UI()({
				layout = {sizing = {grow(), fit()}, padding = pad(SPACE_3, SPACE_2), childGap = pxu(SPACE_2), childAlignment = {y = .Center}},
				backgroundColor = t.surface,
				border = {color = t.border, width = {top = 1}},
			}) {
				if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
					muted(info.drop, SIZE_SMALL)
				}
				if button("model-main-open", info.open) {
					dialog_open_file(info.dialog)
				}
			}
		}
	}
	return picked, true
}

// Whether there is anything to list, or may be once it is read.
model_list_any :: proc(id: Model_List_Id) -> bool {
	model_list_refresh(id)
	l := &model_lists[id]
	_, known := model_index_rows()
	some := l.total > 0
	for count in l.hidden {
		some ||= count > 0
	}
	return some || !known && app.project.index.looking != nil
}

// The list among a panel's own rows, at most eight before it scrolls.
model_list_box :: proc(id: Model_List_Id, current: string) -> (picked: ^domain.Project_Model_Row) {
	if project_directory() == "" || !model_list_any(id) {
		return
	}
	if clay.UI(clay.ID("model-box", u32(id)))({
		layout = {sizing = {grow(), fit()}, layoutDirection = .TopToBottom},
		border = list_frame(false),
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
	}) {
		picked = model_list_draw(id, current, boxed = true)
	}
	return
}

// A drop-down's list, wider than a small button.
@(private = "file")
MODEL_MENU_WIDTH :: 280

// The same rows in a drop-down, where there is only room for a button.
model_list_menu :: proc(id: Model_List_Id, element, face: string, width: f32) -> (picked: ^domain.Project_Model_Row) {
	if project_directory() == "" {
		return
	}
	l := &model_lists[id]
	if MODEL_LISTS[id].compiled && l.groups == {} {
		l.groups, l.version = {.Compiled_Only}, -1
	}
	// It has no search or filter of its own; the shaders' list has.
	if field_text(&l.search) != "" || l.needs {
		field_set(&l.search, "")
		l.needs, l.version = false, -1
	}
	model_list_refresh(id)
	rows, known := model_index_rows()
	if !known || len(l.shown) == 0 {
		return
	}
	at, open := -1, l.menu_of == element
	names := make([]string, len(l.shown), context.temp_allocator)
	notes: []string
	for index, i in l.shown {
		names[i] = rows[index].name
	}
	if open {
		// Two of the same name can only be told apart by their folders.
		twice: []bool
		notes, twice = domain.model_folder_notes(rows, l.shown[:], context.temp_allocator)
		for index, i in l.shown {
			if rows[index].kind == .Shader && !twice[i] {
				notes[i] = model_uses_text(rows[index])
			}
		}
	}
	if choice_menu(&l.menu, element, &open, names, &at, width, notes, face, MODEL_MENU_WIDTH) && at >= 0 {
		picked = model_list_pick(&rows[l.shown[at]])
	}
	if face == "" && !open && hovered(clay.ID(element)) {
		tooltip("In this project", .Regular)
	}
	if open != (l.menu_of == element) {
		l.menu_of = open ? strings.clone(element) : ""
	}
	return
}

// The next model a tool has work on, after the ones it is done with.
model_list_next :: proc(id: Model_List_Id, done: ..string) -> ^domain.Project_Model_Row {
	rows, known := model_index_rows()
	if !known {
		return nil
	}
	shown, _, _, _ := domain.model_list(rows, MODEL_LISTS[id], {needs_work = true}, context.temp_allocator)
	next: for index in shown {
		for path in done {
			if domain.same_path(rows[index].path, path) {
				continue next
			}
		}
		return &rows[index]
	}
	return nil
}

// ---- the list ---------------------------------------------------------------------------------

@(private = "file")
MODEL_ROW_HEIGHT :: 44
@(private = "file")
MODEL_BOX_ROWS :: 8

@(private = "file")
MODEL_KIND_NAMES := [domain.Model_Kind]string {
	.Prop         = "Prop",
	.Character    = "Character",
	.Arms         = "Arms",
	.Weapon       = "Weapon",
	.Clothing     = "Clothing",
	.Other_Rig    = "Has bones",
	.Piece        = "Piece",
	.Mesh_File    = "Mesh file",
	.Shader       = "Shader",
	.Weapon_Setup = "Weapon",
}

// A mark a model has, and what is said when it needs it.
@(private = "file")
MODEL_MARK_NAMES := [domain.Model_Mark][2]string {
	.Collision    = {"Collision", "No collision"},
	.Lods         = {"LODs", "No LODs"},
	.Ragdoll      = {"Ragdoll", "No ragdoll"},
	.Hitboxes     = {"Hitboxes", "No hitboxes"},
	.Sway         = {"Sway", "No sway"},
	.Jiggle       = {"Jiggle bones", ""},
	.Breakable    = {"Breakable", "Not breakable"},
	.Morphs       = {"Face shapes", "No face shapes"},
	.Animations   = {"Animations", ""},
	.Not_Compiled = {"Not compiled yet", ""},
}

// Two lists can be in one window.
@(private = "file")
MODEL_SEARCH := #partial [Model_List_Id]string {
	.Gibs       = "gibs-models",
	.Lod             = "lod-models",
	.Ragdoll         = "ragdoll-models",
	.Sway            = "sway-models",
	.Anim            = "anim-models",
	.Publish         = "publish-models",
	.Rigger          = "rigger-models",
	.Converter       = "converter-models",
	.Retarget_Target = "retarget-models",
	.Arm_Target      = "arm-models",
	.Face_Source     = "face-source-models",
	.Face_Target     = "face-target-models",
	.Weapon          = "weapon-models",
	.Shader          = "shader-models",
}

// Chooses the rows again when the project was read or the user asked for
// others.
@(private = "file")
model_list_refresh :: proc(id: Model_List_Id) {
	l := &model_lists[id]
	if l.version == app.project.index.version {
		return
	}
	l.version = app.project.index.version
	rows, known := model_index_rows()
	info := &MODEL_LISTS[id]
	spec := info.spec
	if !known {
		// Only names yet: every model could be one.
		spec = {kinds = info.kinds & {.Mesh_File, .Shader, .Weapon_Setup} != {} ? info.kinds : {.Prop}, compiled = info.compiled, reads = info.reads}
		if info.has != {} {
			rows = nil
		}
	}
	view := domain.Model_List_View {
		search       = strings.trim_space(field_text(&l.search)),
		needs_work   = known && l.needs,
		gap          = l.gap,
		by_triangles = l.by_triangles,
		shown        = l.groups,
	}
	shown: []int
	shown, l.hidden, l.total, l.working = domain.model_list(rows, spec, view, context.temp_allocator)
	clear(&l.shown)
	append(&l.shown, ..shown)
}

@(private = "file")
model_uses_text :: proc(row: domain.Project_Model_Row) -> string {
	if row.kind == .Shader {
		return row.uses == 0 ? "" : presenters.plural(row.uses, "material", "materials")
	}
	return row.uses == 0 ? "" : row.uses == 1 ? "Placed once" : fmt.tprintf("Placed %d times", row.uses)
}

@(private = "file")
Mark_Text :: struct {
	text:  string,
	color: clay.Color,
	// Its column in a wide list.
	mark:  Maybe(domain.Model_Mark),
}

@(private = "file")
model_marks :: proc(row: domain.Project_Model_Row, info: ^Model_List_Info) -> []Mark_Text {
	t := ui.theme
	out := make([dynamic]Mark_Text, context.temp_allocator)
	needs := domain.model_needs(row, info)
	for mark in info.shows {
		switch {
		case mark in row.marks:
			append(&out, Mark_Text{MODEL_MARK_NAMES[mark][0], mark == .Not_Compiled ? t.text_muted : t.success, mark})
		case mark in needs:
			// A prop is often meant to stay whole.
			append(&out, Mark_Text{MODEL_MARK_NAMES[mark][1], mark == .Breakable ? t.text_muted : t.warning, mark})
		}
	}
	if .Not_Compiled in row.marks && .Not_Compiled not_in info.shows && info.bones {
		append(&out, Mark_Text{MODEL_MARK_NAMES[.Not_Compiled][0], t.text_muted, nil})
	}
	if row.compiled_only {
		append(&out, Mark_Text{"Compiled only", t.text_muted, nil})
	}
	if row.missing {
		append(&out, Mark_Text{"File not found", t.warning, nil})
	}
	return out[:]
}

// The width of a mark's column: that of the longer of its two texts.
@(private = "file")
model_mark_width :: proc(mark: domain.Model_Mark) -> (width: f32) {
	for text in MODEL_MARK_NAMES[mark] {
		width = max(width, text_width(text, .Regular, pxu(SIZE_SMALL)) / ui.scale)
	}
	return
}

@(private = "file")
model_can_open :: proc(row: domain.Project_Model_Row) -> bool {
	return !row.missing
}

@(private = "file")
model_list_draw :: proc(id: Model_List_Id, current: string, boxed := false) -> (picked: ^domain.Project_Model_Row) {
	info, l := &MODEL_LISTS[id], &model_lists[id]
	t := ui.theme
	defer model_thumbs_poll()
	model_list_refresh(id)
	rows, known := model_index_rows()
	slot := u32(id)
	list := clay.ID("model-list", slot)
	search_id := clay.ID(MODEL_SEARCH[id])
	area := clay.ID("model-area", slot)
	width := element_width(area) / ui.scale
	wide := width >= 640
	filters := info.missing != {}
	refresh := false

	// Clipped, so that rows as wide as the last frame's do not hold it open
	// when the window gets narrower.
	if clay.UI(area)({layout = {sizing = {grow(), boxed ? fit() : grow()}, layoutDirection = .TopToBottom}, clip = {horizontal = true}}) {
		if clay.UI()({
			layout = {sizing = {grow(), fit()}, padding = pad(boxed ? SPACE_2 : SPACE_3, SPACE_2), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom},
			backgroundColor = t.surface,
			border = {color = t.border, width = {bottom = 1}},
		}) {
			if row() {
				section_label(info.title)
				count := fmt.tprintf("%d", l.total)
				if len(l.shown) != l.total {
					count = fmt.tprintf("%d of %d", len(l.shown), l.total)
				}
				label(known ? count : "Reading…", t.text_muted, SIZE_SMALL, wrap = .None)
				if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
				if wide {
					refresh |= model_list_filters(id, filters)
					if clay.UI()({layout = {sizing = {fixed(240), fit()}}}) {
						refresh |= model_search(id)
					}
				}
			}
			if info.head != nil {
				info.head()
			}
			if !wide {
				if !boxed || l.total + l.hidden[.Libraries] + l.hidden[.Compiled_Only] > MODEL_BOX_ROWS || field_text(&l.search) != "" {
					refresh |= model_search(id)
				}
				if filters || info.triangles {
					if row() {
						refresh |= model_list_filters(id, filters)
					}
				}
			}
		}
		if refresh {
			l.version = -1
			model_list_refresh(id)
			if data := clay.GetScrollContainerData(list); data.found {
				data.scrollPosition.y = 0
			}
			ui.again = true
		}

		// The keyboard: Up and Down from the search on, Enter opens.
		at := -1
		for index, i in l.shown {
			if row_key(rows[index]) == l.cursor {
				at = i
				break
			}
		}
		if ui.focus == search_id.id && len(l.shown) > 0 {
			if key_pressed(sdl.K_DOWN) {
				at = max(at, 0)
				focus_on(list)
				model_list_cursor(l, rows, at)
			} else if key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_KP_ENTER) {
				picked = model_list_pick(&rows[l.shown[max(at, 0)]])
			}
		}
		focused, moved := list_keys(list, &at, len(l.shown))
		if focused && len(l.shown) > 0 {
			page := max(1, int(clay.GetElementData(list).boundingBox.height / px(MODEL_ROW_HEIGHT)) - 1)
			if key_pressed(sdl.K_PAGEDOWN) {
				at, moved = min(at + page, len(l.shown) - 1), true
			} else if key_pressed(sdl.K_PAGEUP) {
				at, moved = max(at - page, 0), true
			}
			if at >= 0 && (key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_KP_ENTER)) {
				picked = model_list_pick(&rows[l.shown[at]])
			}
		}
		if moved {
			model_list_cursor(l, rows, at)
		}
		if l.reveal && at >= 0 {
			browser_reveal(list, at, MODEL_ROW_HEIGHT)
			l.reveal = false
		}

		height := grow()
		if boxed {
			height = clay.SizingFixed(px(MODEL_ROW_HEIGHT * (len(l.shown) > MODEL_BOX_ROWS ? MODEL_BOX_ROWS + .5 : f32(len(l.shown)))))
		}
		if len(l.shown) == 0 {
			if clay.UI()({layout = {sizing = {grow(), boxed ? fit() : grow()}, padding = pad(SPACE_3, SPACE_3)}}) {
				text := "Nothing here matches."
				switch {
				case !known:
					text = "Looking through the project…"
				case field_text(&l.search) == "" && l.needs:
					text = "Nothing needs work."
				case l.total == 0:
					text = "None in this project."
				}
				muted(text, SIZE_SMALL)
			}
		} else if clay.UI(list)({
			layout = {sizing = {grow(), height}, layoutDirection = .TopToBottom},
			clip = {vertical = true, childOffset = clay.GetScrollOffset()},
			border = focused ? list_frame(true) : {},
		}) {
			tall := px(MODEL_ROW_HEIGHT)
			first, last := browser_visible(list, len(l.shown), tall)
			browser_skip_rows(first, tall)
			for index, i in l.shown[first:last] {
				item := &rows[index]
				if model_list_row(id, item, slot << 24 | u32(index), width, domain.same_path(row_key(item^), current) || domain.same_path(item.mesh, current), focused && first + i == at) {
					focus_on(list)
					model_list_cursor(l, rows, first + i, reveal = false)
					picked = model_list_pick(item)
				}
			}
			browser_skip_rows(len(l.shown) - last, tall)
		}
		model_list_groups(id, known)
	}
	return
}

@(private = "file")
model_search :: proc(id: Model_List_Id) -> bool {
	l := &model_lists[id]
	return browser_search(MODEL_SEARCH[id], &l.search, "Search name or folder")
}

@(private = "file")
model_list_cursor :: proc(l: ^Model_List, rows: []domain.Project_Model_Row, at: int, reveal := true) {
	l.cursor = strings.clone(row_key(rows[l.shown[at]]))
	l.reveal = reveal
	ui.again = true
}

// All of them or those that need work, and in which order.
@(private = "file")
model_list_filters :: proc(id: Model_List_Id, needs: bool) -> (changed: bool) {
	info, l := &MODEL_LISTS[id], &model_lists[id]
	if needs {
		gap, only := l.gap.?
		at := l.needs ? 1 : 0
		work := only ? MODEL_MARK_NAMES[gap][1] : fmt.tprintf("Needs work %d", l.working)
		if segmented(fmt.tprintf("model-filter-%d", int(id)), {"All", work}, &at) {
			l.needs, changed = at == 1, true
			if at == 0 {
				l.gap = nil
			}
		}
	}
	if info.triangles {
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		at := l.by_triangles ? 1 : 0
		if segmented(fmt.tprintf("model-sort-%d", int(id)), {"Most used", "Triangles"}, &at) {
			l.by_triangles, changed = at == 1, true
		}
	}
	return
}

// What is left out, and a way to it.
@(private = "file")
model_list_groups :: proc(id: Model_List_Id, known: bool) {
	l := &model_lists[id]
	any := false
	for count in l.hidden {
		any ||= count > 0
	}
	if !known || !any {
		return
	}
	NAMES := [domain.Model_List_Hidden][2]string {
		.Pieces        = {"break piece", "break pieces"},
		.Libraries     = {"from a library", "from libraries"},
		.Compiled_Only = {"only compiled", "only compiled"},
	}
	if clay.UI()({
		layout = {sizing = {grow(), fit()}, padding = pad(SPACE_3, SPACE_1), childGap = pxu(SPACE_1), layoutDirection = .TopToBottom},
		backgroundColor = ui.theme.surface,
		border = {color = ui.theme.border, width = {top = 1}},
	}) {
		for count, group in l.hidden {
			if count == 0 {
				continue
			}
			on := group in l.groups
			if link("model-group", fmt.tprintf("%s %s", on ? "Hide" : "Show", presenters.plural(count, NAMES[group][0], NAMES[group][1])), index = u32(id) << 8 | u32(group), size = SIZE_SMALL) {
				l.groups ~= {group}
				l.version = -1
				ui.again = true
			}
		}
	}
}

// One model: its picture, its name over its folder, and what it has. Reports
// a click on it.
@(private = "file")
model_list_row :: proc(id: Model_List_Id, row: ^domain.Project_Model_Row, index: u32, width: f32, open, cursor: bool) -> (activated: bool) {
	info, l := &MODEL_LISTS[id], &model_lists[id]
	t := ui.theme
	eid := clay.ID("model-row", index)
	if ui.pressed && hovered(eid) {
		l.pressed = strings.clone(row_key(row^), context.allocator)
	}
	// The rows can move between the press and the release: names come first.
	activated = clicked(eid) && l.pressed == row_key(row^)
	wide := width >= 640
	able := model_can_open(row^)
	marks := model_marks(row^, info)
	decl := list_row(eid, open)
	decl.layout.sizing.height = fixed(MODEL_ROW_HEIGHT)
	decl.layout.padding = pad(SPACE_2, 0)
	decl.layout.childGap = pxu(SPACE_2)
	decl.border = {color = t.divider, width = {bottom = 1}}
	if cursor || open {
		decl.border = {color = cursor ? t.focus : t.accent, width = {left = 2}}
	}
	ink := able ? t.text : t.text_muted
	if info.bones && row.bones == .Unknown {
		ink = t.text_muted
	}
	if clay.UI(eid)(decl) {
		pictured := info.kinds != {.Shader}
		if pictured {
			model_thumb(row^)
		}
		kind_width: f32 = 72
		uses_width: f32 = 96
		marks_width: f32 = 0
		if wide {
			for mark in info.shows {
				marks_width += model_mark_width(mark) + SPACE_2
			}
			for mark in marks {
				if mark.mark == nil {
					marks_width += text_width(mark.text, .Regular, pxu(SIZE_SMALL)) / ui.scale + SPACE_2
				}
			}
		}
		room := max(width - (pictured ? MODEL_THUMB + SPACE_2 : 0) - 3 * SPACE_2, 60)
		if wide {
			room -= marks_width + SPACE_2 + uses_width + SPACE_2 + (card(info.kinds) > 1 ? kind_width + SPACE_2 : 0) + (info.triangles ? 72 + SPACE_2 : 0)
		}
		// Nothing in a row is clipped: a clipped part would take the wheel from
		// the list.
		if clay.UI()({layout = {sizing = {fixed(room), fit()}, layoutDirection = .TopToBottom}}) {
			label(elide(row.name, .Regular, pxu(SIZE_BODY), px(room)), ink, wrap = .None)
			if wide || len(marks) == 0 && !info.triangles {
				label(elide(row.folder, .Regular, pxu(SIZE_SMALL), px(room), from_start = true), t.text_muted, SIZE_SMALL, wrap = .None)
			} else {
				if clay.UI()({layout = {childGap = pxu(SPACE_2)}}) {
					if info.triangles && row.triangles >= 0 {
						label(presenters.lod_count_text(row.triangles), t.text_muted, SIZE_SMALL, .Regular, .None)
					}
					for mark in marks {
						label(mark.text, mark.color, SIZE_SMALL, wrap = .None)
					}
				}
			}
		}
		if wide {
			cell :: proc(text: string, width: f32, font := Font.Regular) {
				if clay.UI()({layout = {sizing = {fixed(width), fit()}}}) {
					label(elide(text, font, pxu(SIZE_SMALL), px(width)), ui.theme.text_muted, SIZE_SMALL, font, .None)
				}
			}
			for mark in marks {
				if mark.mark == nil {
					label(mark.text, mark.color, SIZE_SMALL, wrap = .None)
				}
			}
			if card(info.kinds) > 1 {
				cell(MODEL_KIND_NAMES[row.kind], kind_width)
			}
			cell(model_uses_text(row^), uses_width)
			if info.triangles {
				cell(row.triangles >= 0 ? presenters.lod_count_text(row.triangles) : "", 72, .Regular)
			}
			for mark in info.shows {
				if clay.UI()({layout = {sizing = {fixed(model_mark_width(mark)), fit()}}}) {
					for m in marks {
						if m.mark == mark {
							label(m.text, m.color, SIZE_SMALL, wrap = .None)
						}
					}
				}
			}
		}
	}
	if hovered(eid) && !ui.down {
		lines := make([dynamic]string, context.temp_allocator)
		append(&lines, row.asset)
		if row.kind == .Weapon_Setup {
			append(&lines, row.path)
		} else if text := model_uses_text(row^); text != "" && !wide {
			append(&lines, text)
		}
		tooltip(strings.join(lines[:], "\n", context.temp_allocator))
	}
	return activated && able
}

// A row chosen: nil for one that cannot be opened.
@(private = "file")
model_list_pick :: proc(row: ^domain.Project_Model_Row) -> ^domain.Project_Model_Row {
	return model_can_open(row^) ? row : nil
}
