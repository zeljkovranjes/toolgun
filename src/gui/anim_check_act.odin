package main

import "core:fmt"
import "core:path/filepath"
import "core:strings"
import "core:sync"

import "../domain"
import "../presenters"
import "../usecases"
import clay "../vendor/clay"

// What the Animation check window does with the clips, one panel at a time under
// the findings: films of them, and their steps and blows as events in the model.

Anim_Act :: enum {
	None,
	Film,
	Sounds,
}

Anim_Acts :: struct {
	open:    Anim_Act,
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
ACT_NAMES := [Anim_Act]string{.None = "", .Film = "Film…", .Sounds = "Sound events…"}

@(private = "file")
ACT_TIPS := [Anim_Act]string {
	.None   = "",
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
}

anim_actions :: proc() {
	s := &app.anim_check
	if s.clip < 0 {
		return
	}
	a := &s.acts
	if row(SPACE_2) {
		for name, act in ACT_NAMES {
			if act == .None {
				continue
			}
			if button("anim-act", name, a.open == act ? .Primary : .Normal, index = u32(act)) {
				a.open = a.open == act ? .None : act
			}
			if hovered(clay.ID("anim-act", u32(act))) {
				tooltip(ACT_TIPS[act], .Regular)
			}
		}
	}
	switch a.open {
	case .None:
	case .Film:
		anim_film_panel(a)
	case .Sounds:
		anim_sounds_panel(a)
	}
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
anim_film_panel :: proc(a: ^Anim_Acts) {
	t := ui.theme
	idle := a.filming == nil
	_ = segmented("anim-act-clips", {"This clip", "All clips"}, &a.all, enabled = idle)
	if row(SPACE_2) {
		for name, view in VIEW_NAMES {
			on := view in a.views
			if checkbox("anim-film-view", &on, enabled = idle, index = u32(view)) {
				a.views ~= {view}
			}
			label(name, t.text, SIZE_SMALL, wrap = .None)
		}
	}
	if row(SPACE_2) {
		for name, output in OUTPUT_NAMES {
			on := output in a.outputs
			if checkbox("anim-film-output", &on, enabled = idle, index = u32(output)) {
				a.outputs ~= {output}
			}
			label(name, t.text, SIZE_SMALL, wrap = .None)
		}
	}
	if row(SPACE_2) {
		_ = checkbox("anim-film-marks", &a.marks, enabled = idle)
		label("Show what is wrong on it", t.text, SIZE_SMALL, wrap = .None)
	}
	if !idle {
		done, all := sync.atomic_load(&a.filming.anim.done), max(len(a.filming.anim.names), 1)
		progress_bar(done * 1000 / all)
		if row() {
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
				label(fmt.tprintf("Filming %d of %d", min(done + 1, all), all), t.text_muted, SIZE_SMALL, wrap = .None)
			}
			if link("anim-film-stop", "Stop", size = SIZE_SMALL) {
				// What was made so far stays, and is told when the clip is through.
				usecases.progress_cancel(&a.filming.progress)
			}
		}
		return
	}
	if button("anim-film-make", "Choose folder…", enabled = a.views != {} && a.outputs != {}) {
		dialog_open_folder(.Anim_Check_Film)
	}
	if a.filmed == nil {
		return
	}
	j := &a.filmed.anim
	if len(j.films) > 0 {
		if row() {
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
				severity(.Success, presenters.plural(len(j.films), "film made", "films made"), SIZE_SMALL)
			}
			if link("anim-film-show", "Open folder", size = SIZE_SMALL) {
				open_path(j.request.to)
			}
		}
	}
	anim_act_said(a.filmed)
}

@(private = "file")
anim_sounds_panel :: proc(a: ^Anim_Acts) {
	s := &app.anim_check
	t := ui.theme
	idle := a.writing == nil
	_ = segmented("anim-act-clips", {"This clip", "All clips"}, &a.all, enabled = idle)
	if a.all == 0 && s.shown != nil && s.shown.anim.clip == s.clip {
		count: [domain.Anim_Event_Kind]int
		for e in s.shown.anim.events {
			count[e.kind] += 1
		}
		muted(fmt.tprintf("%s · %s · %s", presenters.plural(count[.Step], "step", "steps"), presenters.plural(count[.Land], "landing", "landings"), presenters.plural(count[.Hit], "hit", "hits")), SIZE_SMALL)
	}
	if anim_session().source.kind != .VMDL {
		muted("Open the model's .vmdl to write them into it.", SIZE_SMALL)
		return
	}
	valid := true
	for &f, kind in a.sounds {
		path := strings.trim_space(field_text(&f))
		good := path == "" || strings.has_suffix(path, ".sound")
		valid &&= good
		if row() {
			if clay.UI()({layout = {sizing = {fixed(56), fit()}}}) {
				label(EVENT_NAMES[kind], t.text_muted, SIZE_SMALL, wrap = .None)
			}
			id := fmt.tprintf("anim-sound-%d", int(kind))
			_ = field(id, &f, kind == .Step ? "footstep of the ground" : "no sound", invalid = !good)
			if hovered(clay.ID(id)) {
				tooltip(kind == .Step ? "A .sound to play too. The footstep itself is always written." : "A .sound, as sounds/thud.sound. Without one it is not written.", .Regular)
			}
		}
	}
	if button("anim-sounds-write", idle ? "Write into the model" : "Writing…", enabled = idle && valid) {
		anim_sounds_start(a)
	}
	if a.written == nil {
		return
	}
	w := &a.written.anim.heard
	if a.written.ok {
		severity(.Success, w.backup == "" ? "The model has them already" : fmt.tprintf("%s written", presenters.plural(w.events, "event", "events")), SIZE_SMALL)
		if w.backup != "" {
			muted(fmt.tprintf("Backup: %s", break_long_words(filepath.base(w.backup), .Regular, pxu(SIZE_SMALL), px(200))), SIZE_SMALL)
		}
		if w.silent[.Land] > 0 {
			muted(fmt.tprintf("%s without a sound left out", presenters.plural(w.silent[.Land], "landing", "landings")), SIZE_SMALL)
		}
		if w.silent[.Hit] > 0 {
			muted(fmt.tprintf("%s without a sound left out", presenters.plural(w.silent[.Hit], "hit", "hits")), SIZE_SMALL)
		}
	}
	anim_act_said(a.written)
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
		gif_bytes = 20_000_000,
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
			made, said, clip_error := usecases.film_clip(s, film, name)
			append(&films, ..made)
			append(&notes, ..said)
			if clip_error != "" {
				append(&notes, clip_error)
			}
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
