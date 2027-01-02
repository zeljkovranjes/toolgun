package main

import "base:runtime"
import "core:fmt"
import "core:mem/virtual"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"

import sdl "vendor:sdl3"

import "../domain"
import "../presenters"
import "../usecases"
import clay "../vendor/clay"

// The Animation check window: a model's clips with what `toolgun anim check`
// finds in each, the model playing the one chosen, and the clip's findings on a
// timeline and in words. Reading the model, the check and each clip played run
// on jobs of their own, so the window can be used while many clips are checked.

// A clip as the check left it. Its strings are the check job's own.
Anim_Row :: struct {
	findings: []domain.Anim_Finding,
	// Seconds from its first frame to its last.
	length:   f32,
	fps:      f32,
	// Why it was not checked, or "".
	note:     string,
	// Where it does not join others: there once the whole check is done.
	joins:    []domain.Anim_Finding,
}

// What an animation check job takes and gives.
Anim_Job :: struct {
	// Files with more clips, then the model read with them.
	files:    []string,
	session:  usecases.Anim_Session,
	// The check: done rows are whole but for their joins, one after another.
	rows:     []Anim_Row,
	done:     int,
	// A clip to play, by its place among the model's, and its balance.
	clip:     int,
	take:     domain.Anim_Take,
	balance:  Anim_Balance,
	// Which body it was read for: another one may have more feet or fewer.
	body_no:  int,
	// Where the clip played is heard.
	events:   []domain.Anim_Event,
	// Films and events written: of which clips (none for all), and how.
	names:    []string,
	request:  usecases.Film_Request,
	films:    []usecases.Film_File,
	sounds:   usecases.Event_Sounds,
	heard:    usecases.Events_Write_Result,
	// A clip mended for its weight, with what the body carries ("" nothing, or
	// KG@BONE) and how far the mending goes; then the files it was kept in.
	load:     string,
	strength: f32,
	mended:   domain.Anim_Balanced,
	kept:     []string,
	notes:    []string,
}

// A clip's findings summed up for the list.
Anim_Count :: struct {
	faults, warnings: int,
	// How many times over its limit the worst is.
	worst:            f32,
	// Not checked: added onto other clips, or not readable.
	skipped:          bool,
}

// A contract's text before a change, and whether the change was one the clips
// are checked again for.
// One thing of all clips: where anim_findings has it.
Anim_Find :: struct {
	clip, index: int,
	kind:        domain.Anim_Kind,
}

Anim_Undo :: struct {
	text:    string,
	recheck: bool,
}

Anim_Check_State :: struct {
	started:  bool,
	// The model and the files with more clips, as they were opened.
	path:     string,
	files:    [dynamic]string,
	// The model being read and the one shown; the same with another body, after
	// the user said what its limbs do; nil while it is as it was read.
	opening:  ^Job,
	opened:   ^Job,
	bodying:  ^Job,
	// Goes up with every other body of the model.
	body_no:  int,
	bodied:   ^Job,
	// The check under way, and the last whole one, shown where the other has
	// not come to.
	checking: ^Job,
	checked:  ^Job,
	// The clip being read and the one shown.
	clipping: ^Job,
	shown:    ^Job,
	error:    string,

	// The clip chosen (-1 for none), and whether the user chose it.
	clip:     int,
	chosen:   bool,
	// The list: clips in the order shown, and each one's count.
	counts:   [dynamic]Anim_Count,
	order:    [dynamic]int,
	// What they were made of: the check, how far it was, and the contract.
	made_of:  [3]u64,
	// The list holds still under the pointer and while clips are checked; it is
	// put in order after.
	unsorted: bool,
	// Goes up with the counts.
	counted:  int,
	list:       List,
	// Raised when the clips are put in another order.
	ordered:    int,
	// What is wrong in all clips, by what it is, and the counts and the order it
	// was made for.
	finds:      [dynamic]Anim_Find,
	finds_of:   [2]int,
	find_list:  List,
	more:       [domain.Anim_Kind]int,
	// Only clips with something wrong: 0 for all.
	problems: int,
	reveal:   bool,

	// What the user said about the model, read from its file.
	contract_arena: virtual.Arena,
	contract: domain.Anim_Contract,
	said:     u64,
	undo:     [dynamic]Anim_Undo,
	redo:     [dynamic]Anim_Undo,

	// The finding chosen, by its place in anim_findings' list (-1 for none), and
	// the kinds whose many findings are listed one by one.
	finding:  int,
	reveal_finding: bool,
	spread:   bit_set[domain.Anim_Kind],

	time:     f32,
	playing:  bool,
	once:     bool,
	slow:     int,
	last_tick: u64,
	camera:   Camera,
	balance:  bool,
	view:     Rig_View,
	view_of:  ^Job,
	// The skin's own colors, under what is marked.
	tints:    [][4]f32,
	skins:    []u16,
	canvas:   Mesh_Canvas,
	// The pose shown, and what is marked on the skin.
	pose_of:  ^Job,
	pose_time: f32,
	marked:   Anim_Marked,
	strip:    Anim_Strip,
	acts:     Anim_Acts,

	closed:   struct {
		clips, body, limits: bool,
	},
	// The limb chosen under Body (-1 for none).
	limb:     int,
	kilos:    Field,
	limits:   [domain.Anim_Kind]Field,
	// The field that was typed in and is not taken yet.
	typed:    u32,

	// The files the check was made of, what their times add up to, the
	// contract's, when they were looked at, and whether they changed.
	watched:  [dynamic]string,
	stamps:   [2]i64,
	// The contract's as this window last wrote it, 0 before it did.
	wrote:    i64,
	looked:   u64,
	changed:  bool,
	// The install the shown model was read with.
	engine_for: string,
}

anim_check_open_window :: proc() {
	s := &app.anim_check
	size := [2]i32{1240, 800}
	if shot.sized {
		size = {shot.width, shot.height}
	}
	if !window_open(.Anim_Check, "toolgun · Animation check", size, {860, 560}) {
		return
	}
	if windows[.Anim_Check].focus == 0 {
		windows[.Anim_Check].focus = clay.ID("anim-open").id
	}
	if s.started {
		return
	}
	s.started = true
	s.clip, s.finding, s.limb = -1, -1, -1
	s.closed.body, s.closed.limits = true, true
	anim_acts_start()
	s.camera = CAMERA_DEFAULT
	s.camera.angle = .Free
}

anim_check_window_closed :: proc() {
	s := &app.anim_check
	mesh_canvas_release(&s.canvas)
	for job in ([15]^^Job{&s.opening, &s.bodying, &s.checking, &s.clipping, &s.shown, &s.checked, &s.bodied, &s.opened, &s.acts.filming, &s.acts.filmed, &s.acts.writing, &s.acts.written, &s.acts.mending, &s.acts.mended, &s.acts.keeping}) {
		job_drop(job)
	}
	virtual.arena_destroy(&s.view.arena)
	virtual.arena_destroy(&s.contract_arena)
	s^ = {}
}

anim_check_busy :: proc() -> bool {
	s := &app.anim_check
	return jobs_busy(s.opening, s.bodying, s.checking, s.clipping, s.acts.filming, s.acts.writing, s.acts.mending, s.acts.keeping) && !anim_check_shot_enough() || anim_check_shot_pending()
}

// The model shown, once read, with the body the contract gives it.
anim_session :: proc() -> ^usecases.Anim_Session {
	s := &app.anim_check
	if s.bodied != nil {
		return &s.bodied.anim.session
	}
	return s.opened != nil ? &s.opened.anim.session : nil
}

// ---- opening ----------------------------------------------------------------------------------

@(private = "file")
ANIM_MODELS := [?]string{".vmdl", ".fbx", ".glb", ".gltf", ".vrm", ".dmx", ".bvh"}

anim_models := [2]sdl.DialogFileFilter{{name = "Models with clips (VMDL, FBX, glTF, GLB, VRM, DMX, BVH)", pattern = "vmdl;fbx;gltf;glb;vrm;dmx;bvh"}, {name = "All files", pattern = "*"}}
anim_clips := [2]sdl.DialogFileFilter{{name = "Clips (FBX, glTF, GLB, DMX, BVH)", pattern = "fbx;gltf;glb;dmx;bvh"}, {name = "All files", pattern = "*"}}

anim_check_open_file :: proc(path: string) {
	s := &app.anim_check
	if !slice.contains(ANIM_MODELS[:], strings.to_lower(filepath.ext(path), context.temp_allocator)) {
		s.error = fmt.aprintf("%s is not a model with clips: choose a .vmdl, .fbx, .glb, .gltf, .dmx or .bvh.", filepath.base(path), allocator = ui.ctx.allocator)
		return
	}
	anim_read(path, nil)
}

// More clips for the model that is open, from files or folders.
anim_check_add_clips :: proc(paths: []string) {
	s := &app.anim_check
	if s.opened == nil {
		return
	}
	files := slice.clone_to_dynamic(s.files[:], context.temp_allocator)
	for path in paths {
		if !slice.contains(files[:], path) {
			append(&files, path)
		}
	}
	anim_read(s.path, files[:], again = true)
}

// again: the model shown is read once more, and keeps the clip that is chosen.
@(private = "file")
anim_read :: proc(path: string, files: []string, again := false) {
	s := &app.anim_check
	// A check of the model that goes is of no more use.
	job_drop(&s.opening)
	job_drop(&s.bodying)
	if !again {
		job_drop(&s.checking)
	}
	job := job_new(.Anim_Open)
	job.path = job_text(job, path)
	job.anim.files = job_strings(job, files)
	job.again = again
	job.engine = app.engine
	engine, _ := app.engine.?
	s.engine_for = strings.clone(engine.path, ui.ctx.allocator)
	s.opening = job_go(job)
	s.error, s.changed = "", false
	windows[.Anim_Check].again = true
}

anim_check_job_run :: proc(job: ^Job, s: usecases.Services) {
	j := &job.anim
	#partial switch job.kind {
	case .Anim_Open:
		engine := job.engine.? or_else {}
		j.session, job.error = usecases.anim_open(s, job.path, j.files, "", engine.path, images = true)
		job.ok = job.error == ""
	case .Anim_Body:
		j.session = job.reads[0].anim.session
		contract: domain.Anim_Contract
		text, _ := s.files.read_file(j.session.contract, context.temp_allocator)
		if len(text) > 0 {
			contract, job.error = usecases.anim_contract_read(string(text))
		}
		if job.error == "" {
			usecases.anim_read_body(&j.session, contract)
			job.ok = true
		}
	case .Anim_Check:
		anim_check_run(job, s)
	case .Anim_Clip:
		session := job.reads[0].anim.session
		take, note, ok := anim_take_of(s, session, j.clip)
		if !ok {
			job.error = note
			return
		}
		j.take = take
		j.balance = anim_balance(session.body, domain.anim_weight(session.body, take))
		j.events = domain.anim_events(session.body, take)
		job.ok = true
	}
}

// One clip of the model, or why there is none. Clips of one name are told apart
// by their place.
anim_take_of :: proc(s: usecases.Services, session: usecases.Anim_Session, index: int) -> (take: domain.Anim_Take, note: string, ok: bool) {
	name := session.source.clips[index].name
	before := 0
	for c in session.source.clips[:index] {
		before += int(strings.equal_fold(c.name, name))
	}
	takes, notes, error := usecases.anim_takes(s, session, {name})
	if error != "" {
		return {}, error, false
	}
	if before >= len(takes) {
		return {}, len(notes) > 0 ? notes[0] : "", false
	}
	return takes[before], "", true
}

// Every clip by itself, each row ready as soon as its clip is done, then how
// they join. Nothing is left out for being meant: the window does that, so what
// the user says shows at once.
@(private = "file")
anim_check_run :: proc(job: ^Job, s: usecases.Services) {
	j := &job.anim
	session := job.reads[0].anim.session
	clips := session.source.clips
	j.rows = make([]Anim_Row, len(clips))
	out := context.allocator
	keep :: proc(findings: []domain.Anim_Finding, allocator: runtime.Allocator) -> []domain.Anim_Finding {
		out := slice.clone(findings, allocator)
		for &f in out {
			f.clip, f.part, f.other = strings.clone(f.clip, allocator), strings.clone(f.part, allocator), strings.clone(f.other, allocator)
		}
		return out
	}
	// The reader has one clip at a time; only the poses are kept, for the joins.
	poses: virtual.Arena
	_ = virtual.arena_init_growing(&poses)
	defer virtual.arena_destroy(&poses)
	takes := make([dynamic]domain.Anim_Take, 0, len(clips), virtual.arena_allocator(&poses))
	which := make([dynamic]int, 0, len(clips), virtual.arena_allocator(&poses))
	all := make([]int, len(clips), virtual.arena_allocator(&poses))
	for &i, k in all {
		i = k
	}
	reader: usecases.Anim_Reader
	usecases.anim_reader_start(&reader, s, session, all, allocator = out)
	defer usecases.anim_reader_end(&reader)
	for {
		if usecases.progress_cancelled(&job.progress) {
			return
		}
		take, at, more := usecases.anim_next(&reader)
		// Those it left out lie before it, a note for each.
		for i := j.done; i < (more ? at : len(clips)); i += 1 {
			j.rows[i].note = reader.notes[i - len(takes)]
		}
		if !more {
			break
		}
		take.rule.ignore = {}
		{
			context.allocator, context.temp_allocator = reader.room, reader.room
			checked := usecases.anim_check_clip(&reader, take, at)
			j.rows[at] = {findings = keep(checked.found, out), fps = checked.fps, length = f32(max(checked.frames - 1, 0)) / checked.fps}
			append(&takes, usecases.anim_poses(take, virtual.arena_allocator(&poses)))
			append(&which, at)
		}
		sync.atomic_store(&j.done, at + 1)
	}
	sync.atomic_store(&j.done, len(clips))
	// A clip's joins lie together.
	joins := keep(domain.anim_joins(session.body, takes[:], context.temp_allocator), out)
	for from := 0; from < len(joins); {
		to := from + 1
		for to < len(joins) && joins[to].take == joins[from].take {
			to += 1
		}
		j.rows[which[joins[from].take]].joins = joins[from:to]
		from = to
	}
	job.ok = true
}

// ---- what is said about the model -------------------------------------------------------------

@(private = "file")
anim_contract_load :: proc() {
	s := &app.anim_check
	virtual.arena_free_all(&s.contract_arena)
	s.contract = {}
	s.said += 1
	if session := anim_session(); session != nil {
		if text, ok := app.services.files.read_file(session.contract, context.temp_allocator); ok {
			contract, error := usecases.anim_contract_read(string(text), virtual.arena_allocator(&s.contract_arena))
			if error != "" {
				s.error = fmt.aprintf("%s: %s", filepath.base(session.contract), error, allocator = ui.ctx.allocator)
				return
			}
			s.contract = contract
		}
	}
	own := usecases.anim_contract_limits(s.contract)
	s.typed, s.finding = 0, -1
	field_set(&s.kilos, s.contract.kilos > 0 ? fmt.tprintf("%g", s.contract.kilos) : "")
	for kind in domain.Anim_Kind {
		field_set(&s.limits[kind], own[kind] > 0 ? fmt.tprintf("%g", own[kind]) : "")
	}
}

@(private = "file")
anim_contract_text :: proc() -> string {
	text, _ := app.services.files.read_file(anim_session().contract, context.temp_allocator)
	return string(text)
}

// Writes the contract and takes in what it says now.
@(private = "file")
anim_contract_put :: proc(text: string, recheck: bool) -> bool {
	s := &app.anim_check
	session := anim_session()
	// A copy of the user's own, not of each step made here.
	keep := s.wrote == 0 || anim_stamp({session.contract}) != s.wrote
	if _, error := usecases.anim_contract_write(app.services, session.contract, text, keep); error != "" {
		s.error = strings.clone(error, ui.ctx.allocator)
		return false
	}
	// Written here, so not changed by someone else.
	s.stamps[1] = anim_stamp({session.contract})
	s.wrote = s.stamps[1]
	s.error = ""
	anim_contract_load()
	if recheck {
		job_drop(&s.bodying)
		job := job_new(.Anim_Body)
		s.bodying = job_go_reading(job, s.opened)
	}
	ui.again = true
	return true
}

// One thing said about the model, which can be taken back.
anim_say :: proc(changes: ..usecases.Anim_Change) {
	s := &app.anim_check
	if anim_session() == nil || len(changes) == 0 {
		return
	}
	_, meant := changes[0].(usecases.Anim_Meant)
	before := strings.clone(anim_contract_text(), ui.ctx.allocator)
	after := before
	for change in changes {
		error: string
		after, error = usecases.anim_contract_change(after, change, context.temp_allocator)
		if error != "" {
			s.error = strings.clone(error, ui.ctx.allocator)
			return
		}
	}
	if anim_contract_put(after, !meant) {
		append(&s.undo, Anim_Undo{before, !meant})
		clear(&s.redo)
	}
}

anim_undo :: proc(from, to: ^[dynamic]Anim_Undo) {
	if len(from) == 0 || anim_session() == nil {
		return
	}
	step := from[len(from) - 1]
	now := strings.clone(anim_contract_text(), ui.ctx.allocator)
	if anim_contract_put(step.text, step.recheck) {
		pop(from)
		append(to, Anim_Undo{now, step.recheck})
	}
}

// The kinds the user said are meant in a clip.
anim_meant :: proc(clip: string) -> bit_set[domain.Anim_Kind] {
	for rule in app.anim_check.contract.clips {
		if strings.equal_fold(rule.name, clip) {
			return rule.ignore
		}
	}
	return {}
}

// ---- results ----------------------------------------------------------------------------------

// A clip as last checked; ok is false for one the check has not come to.
anim_row :: proc(clip: int) -> (row: ^Anim_Row, ok: bool) {
	s := &app.anim_check
	if s.checking != nil && clip < sync.atomic_load(&s.checking.anim.done) {
		return &s.checking.anim.rows[clip], true
	}
	if s.checked != nil && clip < len(s.checked.anim.rows) {
		return &s.checked.anim.rows[clip], true
	}
	return nil, false
}

// What is wrong with a clip and not meant, the worst first, in scratch memory.
anim_findings :: proc(clip: int) -> []domain.Anim_Finding {
	s := &app.anim_check
	session := anim_session()
	if session == nil || clip < 0 || clip >= len(session.source.clips) {
		return nil
	}
	name := session.source.clips[clip].name
	meant := anim_meant(name)
	found := make([dynamic]domain.Anim_Finding, context.temp_allocator)
	if row, ok := anim_row(clip); ok {
		for f in row.findings {
			if f.kind not_in meant {
				append(&found, f)
			}
		}
	}
	if s.checked != nil && .Join not_in meant && clip < len(s.checked.anim.rows) {
		append(&found, ..s.checked.anim.rows[clip].joins)
	}
	slice.stable_sort_by(found[:], proc(a, b: domain.Anim_Finding) -> bool {
		return a.severity != b.severity ? a.severity > b.severity : anim_over(a) > anim_over(b)
	})
	return found[:]
}

@(private = "file")
anim_over :: proc(f: domain.Anim_Finding) -> f32 {
	return f.limit > 0 ? f.value / f.limit : f.value
}

// Counts the clips' findings anew when the check came on or the user said
// something. Once all are checked it puts the list in order: what is wrong
// first, then as the model has them, and what could not be checked last.
@(private = "file")
anim_count :: proc() {
	s := &app.anim_check
	session := anim_session()
	if session == nil {
		clear(&s.counts)
		clear(&s.order)
		return
	}
	serial, done: u64
	if s.checking != nil {
		serial, done = s.checking.serial, u64(sync.atomic_load(&s.checking.anim.done))
	} else if s.checked != nil {
		serial, done = s.checked.serial, max(u64)
	}
	clips := session.source.clips
	of := [3]u64{serial, done, s.said}
	if of != s.made_of || len(s.counts) != len(clips) {
		s.made_of, s.unsorted = of, true
		s.counted += 1
		resize(&s.counts, len(clips))
		for c, i in clips {
			s.counts[i] = {}
			meant := anim_meant(c.name)
			if s.checked != nil && .Join not_in meant && i < len(s.checked.anim.rows) {
				for f in s.checked.anim.rows[i].joins {
					anim_count_add(&s.counts[i], f)
				}
			}
			if row, ok := anim_row(i); ok {
				s.counts[i].skipped = row.note != ""
				for f in row.findings {
					if f.kind not_in meant {
						anim_count_add(&s.counts[i], f)
					}
				}
			}
		}
	}
	if s.unsorted && (len(s.order) != len(clips) || s.checking == nil && !hovered(clay.ID("anim-clip"))) {
		s.unsorted = false
		s.ordered += 1
		resize(&s.order, len(clips))
		for &o, i in s.order {
			o = i
		}
		slice.stable_sort_by(s.order[:], proc(a, b: int) -> bool {
			x, y := app.anim_check.counts[a], app.anim_check.counts[b]
			if x.faults != y.faults {
				return x.faults > y.faults
			}
			if x.warnings != y.warnings {
				return x.warnings > y.warnings
			}
			return x.worst != y.worst ? x.worst > y.worst : !x.skipped && y.skipped
		})
	}
}

@(private = "file")
anim_count_add :: proc(c: ^Anim_Count, f: domain.Anim_Finding) {
	switch f.severity {
	case .Fault:
		c.faults += 1
	case .Warning:
		c.warnings += 1
	case .Note:
		return
	}
	c.worst = max(c.worst, anim_over(f))
}

// ---- choosing ---------------------------------------------------------------------------------

anim_choose_clip :: proc(clip: int) {
	s := &app.anim_check
	session := anim_session()
	if session == nil || clip < 0 || clip >= len(session.source.clips) {
		return
	}
	if clip != s.clip {
		s.clip, s.finding, s.time, s.spread = clip, -1, 0, {}
	}
	job_drop(&s.clipping)
	anim_mended_drop()
	job := job_new(.Anim_Clip)
	job.anim.clip, job.anim.body_no = clip, s.body_no
	reads := [2]^Job{s.bodied, s.opened}
	s.clipping = s.bodied != nil ? job_go_reading(job, ..reads[:]) : job_go_reading(job, s.opened)
	windows[.Anim_Check].again = true
}

// Goes to where a finding is worst, which can be between two frames, and stays.
anim_go_to :: proc(f: domain.Anim_Finding) {
	s := &app.anim_check
	if fps := anim_fps(); fps > 0 {
		s.time = f.frame / fps
		s.playing = false
		ui.again = true
	}
}

// Frames a second of the clip chosen, 0 before it is known.
anim_fps :: proc() -> f32 {
	s := &app.anim_check
	if s.shown != nil && s.shown.anim.clip == s.clip {
		return s.shown.anim.take.clip.fps
	}
	if row, ok := anim_row(s.clip); ok {
		return row.fps
	}
	return 0
}

// The clip that plays, once it is read.
anim_take_shown :: proc() -> ^domain.Anim_Take {
	job := anim_seen()
	return job != nil ? &job.anim.take : nil
}

// The reading of the chosen clip that plays: as it was drawn, or mended.
anim_seen :: proc() -> ^Job {
	s := &app.anim_check
	if s.shown == nil || s.shown.anim.clip != s.clip {
		return nil
	}
	a := &s.acts
	return a.open == .Weight && a.see == 1 && a.mended != nil && a.mended.ok ? a.mended : s.shown
}

anim_length :: proc(take: ^domain.Anim_Take) -> f32 {
	return take != nil && take.clip.fps > 0 ? f32(max(take.clip.frames - 1, 0)) / take.clip.fps : 0
}

// ---- each frame -------------------------------------------------------------------------------

// What the times of files add up to: another number when one was written.
@(private = "file")
anim_stamp :: proc(files: []string) -> (sum: i64) {
	for file in files {
		at, _ := app.services.files.modified(file)
		sum = sum * 31 + at
	}
	return
}

// The model, the files it is made of and those its clips are in.
anim_watch :: proc() {
	s := &app.anim_check
	source := anim_session().source
	clear(&s.watched)
	known := make(map[string]bool, context.temp_allocator)
	add :: proc(known: ^map[string]bool, path: string) {
		if path != "" && path not_in known {
			known[path] = true
			append(&app.anim_check.watched, path)
		}
	}
	add(&known, source.path)
	for m in source.mesh_origins {
		add(&known, m.file)
	}
	for c in source.clip_sources {
		add(&known, c.anim != "" ? c.anim : c.file)
	}
	s.stamps = {anim_stamp(s.watched[:]), anim_stamp({anim_session().contract})}
	s.looked, s.changed = sdl.GetTicks(), false
}

@(private = "file")
anim_poll :: proc() {
	s := &app.anim_check
	// A model read before the install was found is read again with it: its
	// s&box paths come from it.
	if s.path != "" && s.opening == nil {
		if engine, ok := app.engine.?; ok && engine.path != s.engine_for {
			anim_read(s.path, s.files[:], again = true)
		}
	}
	if job_done(s.opening) {
		job := s.opening
		s.opening = nil
		if job.ok {
			anim_take_in(job)
		} else {
			s.error = strings.clone(job.error, ui.ctx.allocator)
			project_model_failed(job.path)
			job_drop(&job)
		}
	}
	if job_done(s.bodying) {
		if s.bodying.ok {
			old := s.bodied
			s.bodied, s.bodying = s.bodying, nil
			job_drop(&old)
			s.body_no += 1
			s.marked = {}
			anim_check_start()
			anim_choose_clip(s.clip)
		} else {
			s.error = strings.clone(s.bodying.error, ui.ctx.allocator)
			job_drop(&s.bodying)
		}
	}
	if job_done(s.checking) {
		job_drop(&s.checked)
		s.checked, s.checking = s.checking, nil
		s.finding = -1
		if !s.chosen && !s.playing {
			// The worst of them, when the user has not looked at another.
			anim_count()
			if len(s.order) > 0 && s.counts[s.order[0]].faults + s.counts[s.order[0]].warnings > 0 {
				anim_choose_clip(s.order[0])
				s.reveal = true
			}
		}
	}
	if job_done(s.clipping) {
		job := s.clipping
		s.clipping = nil
		if job.ok {
			job_drop(&s.shown)
			s.shown = job
			anim_view_clip()
		} else {
			job_drop(&job)
			job_drop(&s.shown)
			s.pose_of = nil
		}
	}
	anim_acts_poll()
	if now := sdl.GetTicks(); s.opened != nil && s.opening == nil && now - s.looked > 1500 {
		s.looked = now
		s.changed = anim_stamp(s.watched[:]) != s.stamps[0] || anim_stamp({anim_session().contract}) != s.stamps[1]
	}
	anim_count()
}

// Shows a model that was read, and checks it.
@(private = "file")
anim_take_in :: proc(job: ^Job) {
	s := &app.anim_check
	again := s.opened != nil && job.again
	name := ""
	if session := anim_session(); again && session != nil && s.clip >= 0 {
		name = strings.clone(session.source.clips[s.clip].name, context.temp_allocator)
	}
	for old in ([6]^^Job{&s.checking, &s.checked, &s.clipping, &s.shown, &s.bodied, &s.opened}) {
		job_drop(old)
	}
	s.opened = job
	s.path = strings.clone(job.path, ui.ctx.allocator)
	clear(&s.files)
	for file in job.anim.files {
		append(&s.files, strings.clone(file, ui.ctx.allocator))
	}
	s.clip, s.finding, s.pose_of, s.marked = -1, -1, nil, {}
	s.made_of = {}
	clear(&s.order)
	// They name clips of the model before.
	clear(&s.finds)
	if !again {
		s.chosen, s.playing, s.limb = false, false, -1
		clear(&s.undo)
		clear(&s.redo)
		field_set(&s.list.filter, "")
		job_drop(&s.acts.filmed)
		job_drop(&s.acts.written)
	}
	anim_contract_load()
	anim_view_model()
	anim_watch()
	anim_check_start()
	first := 0
	for c, i in job.anim.session.source.clips {
		if c.name == name {
			first = i
		}
	}
	anim_choose_clip(first)
	project_model_opened(s.path, bones = true)
}

@(private = "file")
anim_check_start :: proc() {
	s := &app.anim_check
	job_drop(&s.checking)
	job := job_new(.Anim_Check)
	reads := [2]^Job{s.bodied, s.opened}
	s.checking = s.bodied != nil ? job_go_reading(job, ..reads[:]) : job_go_reading(job, s.opened)
}

@(private = "file")
anim_take_drops :: proc() {
	s := &app.anim_check
	if ui.dragging || len(ui.drops) == 0 {
		return
	}
	// On the list they are more clips for this model; anywhere else another
	// model.
	if s.opened != nil && (hovered(clay.ID("anim-clip")) || app.services.files.kind(ui.drops[0]) == .Directory) {
		anim_check_add_clips(ui.drops[:])
	} else {
		anim_check_open_file(ui.drops[0])
	}
	clear(&ui.drops)
	ui.dropped = ""
}

@(private = "file")
anim_keys :: proc() {
	s := &app.anim_check
	if act(.Open) {
		dialog_open_file(.Anim_Check_Model)
	}
	if act(.Copy_Command) {
		copy_text(presenters.anim_check_command(s.path, s.files[:]))
	}
	if act(.Again) && s.opened != nil {
		anim_read(s.path, s.files[:], again = true)
	}
	if ui.text_input {
		return
	}
	switch {
	case act(.Undo):
		anim_undo(&s.undo, &s.redo)
	case act(.Next):
		anim_next_problem()
	case act(.Before):
		anim_next_problem(-1)
	case act(.Redo):
		anim_undo(&s.redo, &s.undo)
	}
}

anim_check_window :: proc() {
	s := &app.anim_check
	anim_poll()
	anim_check_shot_drive()
	anim_take_drops()
	anim_keys()
	now := sdl.GetTicks()
	delta := s.last_tick == 0 ? 0 : f32(now - s.last_tick) / 1000
	s.last_tick = now
	anim_play(delta)
	anim_view_pose()
	t := ui.theme
	if clay.UI(clay.ID("anim-root"))({layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom}, backgroundColor = t.background}) {
		if workbar() {
			open_button("anim-open", .Anim_Check_Model, .Anim)
			work_file(s.path)
			if len(s.undo) > 0 || len(s.redo) > 0 {
				undo, redo := undo_buttons(len(s.undo) > 0, len(s.redo) > 0)
				if undo {
					anim_undo(&s.undo, &s.redo)
				} else if redo {
					anim_undo(&s.redo, &s.undo)
				}
			}
		}
		anim_status()
		if clay.UI()({layout = {sizing = {grow(), grow()}}}) {
			empty := s.opened == nil && s.opening == nil
			docked := s.opened != nil && work_docks()
			if row, shown := model_list_dock(.Anim, s.path, empty); shown {
				docked = false
				if row != nil {
					anim_check_open_file(row.path)
				}
			}
			if docked {
				work_tree_toggle()
				if !ui.hide_tree {
					if clay.UI(clay.ID("anim-tree"))(list_panel(false)) {
						anim_clips_panel()
					}
				}
			}
			anim_main(empty)
			if s.opened != nil {
				anim_side(docked)
			}
		}
	}
}

@(private = "file")
anim_status :: proc() {
	s := &app.anim_check
	if s.path != "" {
		work_command(presenters.anim_check_command(s.path, s.files[:]))
	}
	switch {
	case s.error != "":
		work_status(s.error, .Error)
		if anim_session() != nil {
			line_passes(&s.error)
		}
	case s.bodying != nil:
		work_status("Reading the body again…")
	case s.checking != nil:
		done, all := sync.atomic_load(&s.checking.anim.done), len(anim_session().source.clips)
		work_status(done < all ? fmt.tprintf("Checking %d of %d clips", done + 1, all) : "Looking how the clips join…")
	case s.checked != nil && !s.changed:
		faults, warnings := 0, 0
		for c in s.counts {
			faults += c.faults
			warnings += c.warnings
		}
		if faults + warnings == 0 {
			work_status("Nothing wrong in any clip", .Success)
		} else {
			work_status(fmt.tprintf("%s, %s in %s", presenters.plural(faults, "fault", "faults"), presenters.plural(warnings, "warning", "warnings"), presenters.plural(len(s.counts), "clip", "clips")), faults > 0 ? .Error : .Warning)
		}
	case s.changed:
		work_status("The model or its clips changed on disk.", .Warning)
	}
}

@(private = "file")
anim_main :: proc(empty: bool) {
	s := &app.anim_check
	t := ui.theme
	if clay.UI(clay.ID("anim-main"))({layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom}, backgroundColor = t.viewport}) {
		if row, shown := model_list_main(.Anim, s.path, empty); shown {
			if row != nil {
				anim_check_open_file(row.path)
			}
			return
		}
		if s.opened == nil {
			if s.opening != nil {
				view_says(fmt.tprintf("Reading %s…", filepath.base(s.opening.path)))
			} else {
				empty_view("anim-drop", s.error != "" ? s.error : "Drop a model with clips", "VMDL, FBX, glTF, GLB, VRM, DMX or BVH", .Anim_Check_Model)
			}
			return
		}
		anim_view_panel()
		anim_strip_panel()
	}
}

// Reads what is open once more, with what was changed in it.
anim_check_again :: proc() {
	s := &app.anim_check
	anim_read(s.path, s.files[:], again = true)
}
