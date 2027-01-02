package main

import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:sync"

import "../domain"
import "../presenters"
import "../usecases"
import clay "../vendor/clay"

// What the Animation check window does with the clips, one panel at a time under
// the findings: a clip mended so that a body of its weight could do it, films of
// them, and their steps and blows as events in the model.

Anim_Act :: enum {
	None,
	Weight,
	Film,
	Sounds,
}

Anim_Acts :: struct {
	open:    Anim_Act,
	// The chosen clip mended, and whether it or the drawn one plays.
	strength: f32,
	kilos:   Field,
	carrier: int,
	bone:    Field,
	mending: ^Job,
	mended:  ^Job,
	see:     int,
	// It is being written, or what came of that.
	keeping: ^Job,
	// Every clip, not only the one chosen.
	all:     int,
	views:   bit_set[usecases.Film_View],
	outputs: bit_set[usecases.Film_Output],
	marks:   bool,
	// Films being made and made last, and the same of the events' writing.
	filming: ^Job,
	filmed:  ^Job,
	writing: ^Job,
	written: ^Job,
	sounds:  [domain.Anim_Event_Kind]Field,
}

@(private = "file")
ACT_NAMES := [Anim_Act]string{.None = "", .Weight = "Fix balance", .Film = "Film", .Sounds = "Sounds"}

@(private = "file")
ACT_TITLES := [Anim_Act]string{.None = "", .Weight = "Fix balance", .Film = "Make a film", .Sounds = "Steps and sounds"}

@(private = "file")
ACT_TIPS := [Anim_Act]string {
	.None   = "",
	.Weight = "Moves the body so that its feet can bear it. The drawn clip stays as it is.",
	.Film   = "Makes a video, a sheet of stills or a GIF of clips.",
	.Sounds = "Finds steps, landings and hits, and writes them into the model as events.",
}

@(private = "file")
VIEW_NAMES := [usecases.Film_View]string{.Front = "Front", .Side = "Side", .Top = "Top", .Quarter = "3/4"}

@(private = "file")
OUTPUT_NAMES := [usecases.Film_Output]string{.Mp4 = "Video", .Sheet = "Stills", .Gif = "GIF"}

@(private = "file")
EVENT_NAMES := [domain.Anim_Event_Kind]string{.Step = "Step", .Land = "Landing", .Hit = "Hit"}

anim_acts_start :: proc() {
	a := &app.anim_check.acts
	a.views, a.outputs = {.Front, .Side}, {.Mp4, .Sheet}
	a.strength = 1
}

anim_actions :: proc() {
	s := &app.anim_check
	if s.clip < 0 || s.acts.open != .None {
		return
	}
	names := [?]string{ACT_NAMES[.Weight], ACT_NAMES[.Film], ACT_NAMES[.Sounds]}
	if row(SPACE_2) {
		for name, k in names {
			if button("anim-act", name, index = u32(k + 1)) {
				s.acts.open = Anim_Act(k + 1)
				ui.work.page = 0
			}
			if hovered(clay.ID("anim-act", u32(k + 1))) {
				tooltip(ACT_TIPS[Anim_Act(k + 1)], .Regular)
			}
		}
	}
}

// The one that is open, over the findings.
anim_act_panel :: proc() {
	a := &app.anim_check.acts
	if row(SPACE_2) {
		heading(ACT_TITLES[a.open])
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		if close_button("anim-act-close") {
			a.open = .None
			return
		}
	}
	switch a.open {
	case .None:
	case .Weight:
		anim_weight_panel(a)
	case .Film:
		anim_film_panel(a)
	case .Sounds:
		anim_sounds_panel(a)
	}
	divider()
}

// The names of the clips an action is for; none for every clip.
@(private = "file")
anim_act_clips :: proc(job: ^Job, a: ^Anim_Acts) {
	clips := anim_session().source.clips
	if a.all == 0 {
		job.anim.names = job_strings(job, {clips[app.anim_check.clip].name})
	}
}

@(private = "file")
anim_weight_panel :: proc(a: ^Anim_Acts) {
	t := ui.theme
	body := anim_session().body
	if row() {
		label("Strength", t.text_muted, SIZE_SMALL, wrap = .None)
		if v, changed := slider("anim-strength", a.strength); changed {
			a.strength = v
		}
		label(fmt.tprintf("%3.0f %%", a.strength * 100), t.text_muted, SIZE_SMALL, .Regular, .None)
	}
	load, valid := anim_load_said(a)
	if row() {
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
			label("Carries", t.text_muted, SIZE_SMALL, wrap = .None)
		}
		_ = field("anim-load", &a.kilos, "0", invalid = !valid && load == "", width = 72)
		label("kg", t.text_muted, SIZE_SMALL, wrap = .None)
	}
	if strings.trim_space(field_text(&a.kilos)) != "" {
		choices := make([dynamic]string, context.temp_allocator)
		for hand in body.hands[:min(len(body.hands), ANIM_HANDS)] {
			append(&choices, hand.slot)
		}
		hands := len(choices)
		append(&choices, "Bone")
		if hands > 0 {
			_ = segmented("anim-carrier", choices[:], &a.carrier)
		}
		if a.carrier >= hands {
			_ = suggest_field("anim-carrier-bone", &a.bone, .Own, "The bone that carries it", anim_bone_names())
		}
	}
	if a.mended == nil {
		return
	}
	m := &a.mended.anim.mended
	switch {
	case !a.mended.ok:
		anim_act_said(a.mended)
		return
	case m.before.skipped != "":
		muted(fmt.tprintf("Not weighed: %s", m.before.skipped), SIZE_SMALL)
		return
	case !m.changed:
		if m.kept == .None {
			muted(len(m.before.findings) == 0 ? "Its weight is right as it is." : "No better pose was found near the drawn one.", SIZE_SMALL)
			return
		}
		muted(fmt.tprintf("Left as it was drawn: %s.", presenters.balance_kept_text(m.kept)), SIZE_SMALL)
		for f, i in m.worse {
			if i == 3 {
				muted(fmt.tprintf("and %d more", len(m.worse) - i), SIZE_SMALL)
				break
			}
			muted(presenters.anim_finding_text(f, m.clip.fps), SIZE_SMALL)
		}
		return
	}
	if segmented("anim-see", {"Drawn", "Mended"}, &a.see) {
		ui.again = true
	}
	muted(fmt.tprintf("Weight that nothing bears: %.0f %%, now %.0f %%", m.before.lack_p95 * 100, m.after.lack_p95 * 100), SIZE_SMALL)
	muted(fmt.tprintf("The body moves %s at most", presenters.distance_text(domain.anim_mm(body, m.moved))), SIZE_SMALL)
}

// Hands offered by name to carry something.
@(private = "file")
ANIM_HANDS :: 3

// What the body is said to carry, as the mending takes it; "" for nothing.
@(private = "file")
anim_load_said :: proc(a: ^Anim_Acts) -> (load: string, valid: bool) {
	text := strings.trim_space(field_text(&a.kilos))
	if text == "" {
		return "", true
	}
	if kilos, is_number := strconv.parse_f32(text); !is_number || kilos <= 0 {
		return "", false
	}
	body := anim_session().body
	hands := min(len(body.hands), ANIM_HANDS)
	a.carrier = min(a.carrier, hands)
	carrier := ""
	if a.carrier < hands {
		carrier = body.skeleton.bones[body.hands[a.carrier].bone].name
	} else {
		carrier = strings.trim_space(field_text(&a.bone))
		valid = domain.find_bone(body.skeleton, carrier) >= 0
		return fmt.tprintf("%s@%s", text, carrier), valid
	}
	return fmt.tprintf("%s@%s", text, carrier), true
}

// Under the settings of what is open: how far it is, what came of it, and its
// button.
anim_act_foot :: proc() {
	s := &app.anim_check
	a := &s.acts
	switch a.open {
	case .None:
	case .Weight:
		if kept := a.keeping; kept != nil && job_done(kept) {
			file := len(kept.anim.kept) > 0 ? kept.anim.kept[0] : ""
			name := kept.ok ? kept.reads[0].anim.mended.clip.name : ""
			if result_notice("anim-kept", kept.ok, kept.ok ? fmt.tprintf("Saved %s%s", name, usecases.ANIM_BALANCED) : kept.error, file, kept.anim.notes) {
				job_drop(&a.keeping)
			}
		}
		busy := a.keeping != nil && !job_done(a.keeping)
		foot_state(busy = a.mending != nil || busy)
		load, valid := anim_load_said(a)
		switch {
		case a.mending != nil:
			if foot_work("anim-mend-stop", "Looking for a better pose", 0, 0) {
				job_drop(&a.mending)
			}
		case a.mended != nil && a.mended.ok && a.mended.anim.load == load && a.mended.anim.strength == a.strength && a.mended.anim.mended.changed:
			if main_button("anim-keep", busy ? "Saving…" : "Keep", enabled = !busy && a.keeping == nil) {
				anim_keep_start()
			}
			tip(anim_session().source.kind == .VMDL ? "Adds it to the model beside the drawn one, with _balanced behind its name. The model is backed up." : "Writes it to a new file beside the model.")
		case:
			if main_button("anim-mend", "Try it", enabled = valid && !busy && anim_take_shown() != nil) {
				anim_mend_start(load)
			}
		}
	case .Film:
		if a.filming != nil {
			// What was made so far stays, and is told when the clip is through.
			names, stopping := a.filming.anim.names, usecases.progress_cancelled(&a.filming.progress)
			text := stopping ? "Stopping after this clip" : "Filming it"
			if len(names) > 1 {
				text = stopping ? "Stopping after clip" : "Filming clip"
			}
			if foot_work("anim-film-stop", text, sync.atomic_load(&a.filming.anim.done), len(names)) {
				usecases.progress_cancel(&a.filming.progress)
			}
			return
		}
		if filmed := a.filmed; filmed != nil {
			films := filmed.anim.films
			text := len(films) > 0 ? fmt.tprintf("%s saved", presenters.plural(len(films), "film", "films")) : filmed.error != "" ? filmed.error : "No film was made"
			if result_notice("anim-filmed", len(films) > 0, text, len(films) > 0 ? films[0].path : "", filmed.anim.notes) {
				job_drop(&a.filmed)
			}
		}
		if a.views == {} || a.outputs == {} {
			work_status(a.views == {} ? "Choose a side to film from." : "Choose what to save.")
		}
		foot_state()
		if main_button("anim-film-make", "Film into a folder…", enabled = a.views != {} && a.outputs != {}) {
			dialog_open_folder(.Anim_Check_Film)
		}
	case .Sounds:
		if written := a.written; written != nil {
			w := &written.anim.heard
			text := !written.ok ? written.error : w.backup == "" ? "The model has them already" : fmt.tprintf("Saved %s", presenters.plural(w.events, "event", "events"))
			notes := make([dynamic]string, context.temp_allocator)
			for name, kind in ([domain.Anim_Event_Kind][2]string{.Step = {"step", "steps"}, .Land = {"landing", "landings"}, .Hit = {"hit", "hits"}}) {
				if w.silent[kind] > 0 {
					append(&notes, fmt.tprintf("%s without a sound left out", presenters.plural(w.silent[kind], name[0], name[1])))
				}
			}
			append(&notes, ..written.anim.notes)
			if result_notice("anim-sounds-written", written.ok, text, written.ok ? written.path : "", notes[:]) {
				job_drop(&a.written)
			}
		}
		can := anim_session().source.kind == .VMDL
		valid := anim_sounds_valid(a)
		switch {
		case !can:
			work_status("They are written into a .vmdl: save the model as one first.")
		case !valid:
			work_status("A sound is a .sound file.", .Error)
		}
		foot_state(busy = a.writing != nil)
		if main_button("anim-sounds-write", a.writing == nil ? "Save in the model" : "Saving…", enabled = a.writing == nil && can && valid) {
			anim_sounds_start(a)
		}
	}
}

@(private = "file")
anim_sounds_valid :: proc(a: ^Anim_Acts) -> bool {
	for &f in a.sounds {
		path := strings.trim_space(field_text(&f))
		if path != "" && !strings.has_suffix(path, ".sound") {
			return false
		}
	}
	return true
}

@(private = "file")
anim_bone_names :: proc() -> []string {
	bones := anim_session().body.skeleton.bones
	names := make([]string, len(bones), context.temp_allocator)
	for b, i in bones {
		names[i] = b.name
	}
	return names
}

@(private = "file")
anim_mend_start :: proc(load: string) {
	s := &app.anim_check
	a := &s.acts
	anim_mended_drop()
	s.chosen = true
	job := job_new(.Anim_Mend)
	job.anim.clip, job.anim.body_no = s.clip, s.body_no
	job.anim.load, job.anim.strength = job_text(job, load), a.strength
	reads := [2]^Job{s.bodied, s.opened}
	a.mending = s.bodied != nil ? job_go_reading(job, ..reads[:]) : job_go_reading(job, s.opened)
}

@(private = "file")
anim_keep_start :: proc() {
	s := &app.anim_check
	a := &s.acts
	job_drop(&a.keeping)
	job := job_new(.Anim_Keep)
	job.path, job.engine = job_text(job, s.path), app.engine
	reads := [3]^Job{a.mended, s.bodied != nil ? s.bodied : s.opened, s.opened}
	a.keeping = job_go_reading(job, ..reads[:])
}

// A mended clip is of no use once another is chosen or the body is another.
anim_mended_drop :: proc() {
	s := &app.anim_check
	a := &s.acts
	if s.pose_of != nil && s.pose_of == a.mended {
		s.pose_of = nil
	}
	job_drop(&a.mending)
	job_drop(&a.mended)
	job_drop(&a.keeping)
	a.see = 0
}

@(private = "file")
anim_film_panel :: proc(a: ^Anim_Acts) {
	idle := a.filming == nil
	_ = choices("anim-act-clips", {"This clip", "All clips"}, &a.all, enabled = idle)
	if row(SPACE_2) {
		for name, view in VIEW_NAMES {
			on := view in a.views
			if check("anim-film-view", name, &on, enabled = idle, index = u32(view)) {
				a.views ~= {view}
			}
		}
	}
	if row(SPACE_2) {
		for name, output in OUTPUT_NAMES {
			on := output in a.outputs
			if check("anim-film-output", name, &on, enabled = idle, index = u32(output)) {
				a.outputs ~= {output}
			}
		}
	}
	if row(SPACE_2) {
		_ = check("anim-film-marks", "Show what is wrong on it", &a.marks, enabled = idle)
	}
}

@(private = "file")
anim_sounds_panel :: proc(a: ^Anim_Acts) {
	s := &app.anim_check
	t := ui.theme
	idle := a.writing == nil
	_ = choices("anim-act-clips", {"This clip", "All clips"}, &a.all, enabled = idle)
	if a.all == 0 && s.shown != nil && s.shown.anim.clip == s.clip {
		count: [domain.Anim_Event_Kind]int
		for e in s.shown.anim.events {
			count[e.kind] += 1
		}
		muted(fmt.tprintf("%s · %s · %s", presenters.plural(count[.Step], "step", "steps"), presenters.plural(count[.Land], "landing", "landings"), presenters.plural(count[.Hit], "hit", "hits")), SIZE_SMALL)
	}
	if anim_session().source.kind != .VMDL {
		return
	}
	for &f, kind in a.sounds {
		path := strings.trim_space(field_text(&f))
		good := path == "" || strings.has_suffix(path, ".sound")
		if row() {
			if clay.UI()({layout = {sizing = {fixed(56), fit()}}}) {
				label(EVENT_NAMES[kind], t.text_muted, SIZE_SMALL, wrap = .None)
			}
			id := fmt.tprintf("anim-sound-%d", int(kind))
			_ = suggest_field(id, &f, .Sound, kind == .Step ? "footstep of the ground" : "no sound", invalid = !good)
			if hovered(clay.ID(id)) {
				tooltip(kind == .Step ? "A .sound to play too. The footstep itself is always written." : "A .sound, as sounds/thud.sound. Without one it is not written.", .Regular)
			}
		}
	}
}

// What a job could not do, and what else it says.
@(private = "file")
anim_act_said :: proc(job: ^Job) {
	room := px(240)
	if job.error != "" {
		severity(.Error, "", SIZE_SMALL)
		label(break_long_words(job.error, .Regular, pxu(SIZE_SMALL), room), ui.theme.text, SIZE_SMALL)
	}
	// Many clips may say the same; a few lines are enough to see what it is.
	for note, i in job.anim.notes {
		if i == 4 {
			muted(fmt.tprintf("and %d more", len(job.anim.notes) - i), SIZE_SMALL)
			break
		}
		muted(break_long_words(note, .Regular, pxu(SIZE_SMALL), room), SIZE_SMALL)
	}
}

// Films into a folder, once it is chosen.
anim_film_start :: proc(folder: string) {
	s := &app.anim_check
	a := &s.acts
	if anim_session() == nil || s.clip < 0 || a.filming != nil {
		return
	}
	job_drop(&a.filmed)
	job := job_new(.Anim_Film)
	anim_act_clips(job, a)
	if len(job.anim.names) == 0 {
		clips := anim_session().source.clips
		names := make([]string, len(clips), context.temp_allocator)
		for c, i in clips {
			names[i] = c.name
		}
		job.anim.names = job_strings(job, names)
	}
	views := make([dynamic]usecases.Film_View, job_allocator(job))
	for view in a.views {
		append(&views, view)
	}
	job.anim.request = {
		to        = job_text(job, folder),
		views     = views[:],
		outputs   = a.outputs,
		width     = 1280,
		height    = 720,
		slow      = 4,
		most      = 20_000_000,
		say       = a.marks ? presenters.anim_finding_text : nil,
	}
	reads := [2]^Job{s.bodied, s.opened}
	a.filming = s.bodied != nil ? job_go_reading(job, ..reads[:]) : job_go_reading(job, s.opened)
}

@(private = "file")
anim_sounds_start :: proc(a: ^Anim_Acts) {
	s := &app.anim_check
	job_drop(&a.written)
	job := job_new(.Anim_Sounds)
	job.path, job.engine = job_text(job, s.path), app.engine
	job.anim.files = job_strings(job, s.files[:])
	anim_act_clips(job, a)
	for &f, kind in a.sounds {
		job.anim.sounds[kind] = job_text(job, strings.trim_space(field_text(&f)))
	}
	a.writing = job_go(job)
}

anim_acts_poll :: proc() {
	a := &app.anim_check.acts
	if job_done(a.mending) {
		a.mended, a.mending = a.mending, nil
		a.see = a.mended.ok && a.mended.anim.mended.changed ? 1 : 0
	}
	if job_done(a.filming) {
		a.filmed, a.filming = a.filming, nil
	}
	if job_done(a.writing) {
		a.written, a.writing = a.writing, nil
		if a.written.ok && anim_session() != nil && a.written.path == app.anim_check.path {
			// Events move nothing: the check holds, so the file is not news.
			anim_watch()
		}
	}
}

anim_act_run :: proc(job: ^Job, s: usecases.Services) {
	j := &job.anim
	notes := make([dynamic]string)
	#partial switch job.kind {
	case .Anim_Mend:
		session := job.reads[0].anim.session
		loads: [1]domain.Anim_Load
		if j.load != "" {
			loads[0], job.error = usecases.anim_load(session, j.load)
			if job.error != "" {
				return
			}
		}
		take, note, read := anim_take_of(s, session, j.clip)
		if !read {
			job.error = note
			return
		}
		// It has to go on joining the clips it joins.
		joined: [][]int
		if len(domain.anim_weight(session.body, take, j.load != "" ? loads[:] : nil, context.temp_allocator).findings) > 0 {
			reader: usecases.Anim_Reader
			usecases.anim_reader_start(&reader, s, session, {j.clip}, allocator = context.temp_allocator)
			defer usecases.anim_reader_end(&reader)
			joined = usecases.anim_joined_frames(&reader, context.temp_allocator)
		}
		j.mended = domain.anim_balance(session.body, take, j.load != "" ? loads[:] : nil, {j.strength}, joined = joined == nil ? nil : joined[j.clip])
		j.take = domain.anim_take(session.body, j.mended.clip, take.loops)
		j.balance = anim_balance(session.body, j.mended.after)
		job.ok = true
	case .Anim_Keep:
		session := job.reads[1].anim.session
		engine := job.engine.? or_else {}
		clip := job.reads[0].anim.mended.clip
		to := job.path
		if session.source.kind != .VMDL {
			// Beside the model and never over a file that is there.
			name := strings.concatenate({"_", usecases.convert_file_name(clip.name), usecases.ANIM_BALANCED})
			to = usecases.anim_made_path(job.path, name)
			for n := 2; s.files.kind(to) != .Missing; n += 1 {
				to = usecases.anim_made_path(job.path, fmt.tprintf("%s_%d", name, n))
			}
		}
		said: []string
		j.kept, said, job.error = usecases.anim_write_clips(s, session, {clip}, to, usecases.ANIM_BALANCED, false, engine.path)
		append(&notes, ..said)
		job.ok = job.error == ""
	case .Anim_Film:
		session := job.reads[0].anim.session
		film: ^usecases.Film
		film, job.error = usecases.film_open(s, &session, j.request)
		if job.error != "" {
			return
		}
		defer usecases.film_close(film)
		if .Mp4 in j.request.outputs && film.ffmpeg == "" {
			append(&notes, "No video was made: it needs ffmpeg, which Motion capture can get.")
		}
		films := make([dynamic]usecases.Film_File)
		for name, i in j.names {
			if usecases.progress_cancelled(&job.progress) {
				break
			}
			made, said, _ := usecases.film_clip(s, film, name)
			append(&films, ..made)
			append(&notes, ..said)
			sync.atomic_store(&j.done, i + 1)
		}
		j.films, job.ok = films[:], len(films) > 0
	case .Anim_Sounds:
		// Read anew, as another program or the last writing may have left it.
		engine := job.engine.? or_else {}
		session: usecases.Anim_Session
		session, job.error = usecases.anim_open(s, job.path, j.files, "", engine.path)
		if job.error != "" {
			return
		}
		heard: []usecases.Heard_Clip
		said: []string
		heard, said, job.error = usecases.anim_events_find(s, session, j.names)
		if job.error != "" {
			return
		}
		j.heard, job.error = usecases.anim_events_write(s, session, heard, j.sounds, engine.path)
		append(&notes, ..said)
		append(&notes, ..j.heard.notes)
		job.ok = job.error == ""
	}
	j.notes = notes[:]
}
