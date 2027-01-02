// A session's clips, read one after another: a model may hold hundreds, so each
// file is read once and a clip's poses go before the next one's come.
package usecases

import "base:runtime"
import "core:fmt"
import "core:mem/virtual"
import "core:path/filepath"
import "core:strings"

import "../domain"

Anim_Reader :: struct {
	s:        Services,
	session:  Anim_Session,
	clips:    []int,
	next:     int,
	additive: bool,
	files:    ^Clip_Files,
	own:      Clip_Files,
	// What the take read last is in, with room for what is worked out on it.
	room:     runtime.Allocator,
	arena:    virtual.Arena,
	// Why clips were left out, and those of them that could not be read.
	notes:    [dynamic]string,
	unread:   [dynamic]int,
}

// The clips meant: those named, or all. They are looked for in the files that
// were named besides the model, if there are any, else in the model. With
// making, what is put behind the names of the clips a command makes, all leaves
// out those it made before.
anim_chosen :: proc(session: Anim_Session, only: []string, making := "", allocator := context.allocator) -> (clips: []int, error: string) {
	all := session.source.clips
	first := session.more ? len(all) - session.added : 0
	list := make([dynamic]int, allocator)
	if len(only) == 0 {
		for i in first ..< len(all) {
			if note := session.source.clip_sources[i].note; making == "" || note != anim_made_note(making, context.temp_allocator) {
				append(&list, i)
			}
		}
		return list[:], ""
	}
	for name in only {
		known := false
		for c in all[first:] {
			known ||= strings.equal_fold(c.name, name)
		}
		if !known {
			what := session.more ? "the files named have" : "it has"
			return nil, fmt.aprintf("no clip named %s: %s %s", name, what, len(all) > first ? clip_list(all[first:]) : "none", allocator = allocator)
		}
	}
	for c, i in all[first:] {
		if anim_has_name(only, c.name) {
			append(&list, first + i)
		}
	}
	return list[:], ""
}

// Reads the clips at these places of the session's; anim_reader_end frees it.
// What is said of them is in the allocator. A clip that is added onto others is
// left out unless additive is set: then it is taken as its file has it. files
// are another reader's, which has them open already.
anim_reader_start :: proc(r: ^Anim_Reader, s: Services, session: Anim_Session, clips: []int, additive := false, files: ^Clip_Files = nil, allocator := context.allocator) {
	r^ = {s = s, session = session, clips = clips, additive = additive, files = files}
	if files == nil {
		r.files = &r.own
	}
	r.notes.allocator, r.unread.allocator = allocator, allocator
	_ = virtual.arena_init_growing(&r.arena)
	r.room = virtual.arena_allocator(&r.arena)
}

anim_reader_end :: proc(r: ^Anim_Reader) {
	clip_files_close(&r.own)
	virtual.arena_destroy(&r.arena)
}

// The next clip that can be read, and its place among the session's. It stays
// until the one after it is asked for.
anim_next :: proc(r: ^Anim_Reader) -> (take: domain.Anim_Take, index: int, ok: bool) {
	for r.next < len(r.clips) {
		index = r.clips[r.next]
		r.next += 1
		virtual.arena_free_all(&r.arena)
		context.allocator, context.temp_allocator = r.room, r.room
		note: string
		read: bool
		if take, note, read = anim_read(r.s, r.session, r.files, index, r.additive); note == "" {
			return take, index, true
		}
		append(&r.notes, strings.clone(note, r.notes.allocator))
		if !read {
			append(&r.unread, index)
		}
	}
	return {}, -1, false
}

// One clip, or why there is none; read is false when that is for want of its
// file.
@(private)
anim_read :: proc(s: Services, session: Anim_Session, files: ^Clip_Files, index: int, additive: bool) -> (take: domain.Anim_Take, note: string, read: bool) {
	name, from := session.source.clips[index].name, session.source.clip_sources[index]
	if from.additive && !additive {
		return {}, fmt.aprintf("%s is added onto other clips: not checked by itself", name), true
	}
	clip, clip_error := retarget_load_clip(s, session.source, index, files = files)
	if clip_error != "" {
		return {}, fmt.aprintf("%s: %s", name, clip_error), false
	}
	clip.name = name
	if from.fps > 0 {
		clip.fps = from.fps
	}
	if clip.fps <= 0 {
		clip.fps = 30
	}
	return domain.anim_take(session.body, clip, from.looping || domain.anim_comes_round(session.body, clip)), "", true
}

// Loads all clips of these names (all without names) of the model and of the
// files added to it, to be kept together.
anim_takes :: proc(s: Services, session: Anim_Session, only: []string, allocator := context.allocator, additive := false) -> (takes: []domain.Anim_Take, notes: []string, error: string) {
	context.allocator = allocator
	every := session
	every.more = false
	clips: []int
	if clips, error = anim_chosen(every, only, allocator = context.temp_allocator); error != "" {
		return nil, nil, strings.clone(error)
	}
	list := make([dynamic]domain.Anim_Take)
	said := make([dynamic]string)
	files: Clip_Files
	defer clip_files_close(&files)
	for i in clips {
		if take, note, _ := anim_read(s, session, &files, i, additive); note != "" {
			append(&said, note)
		} else {
			append(&list, take)
		}
	}
	return list[:], said[:], ""
}

// A take's poses alone, for what looks at clips beside each other: its skin is
// as large as all the rest.
anim_poses :: proc(take: domain.Anim_Take, allocator := context.allocator) -> domain.Anim_Take {
	poses := domain.Anim_Take {
		clip  = {name = take.clip.name, frames = take.clip.frames, fps = take.clip.fps},
		rule  = take.rule,
		loops = take.loops,
		world = make([]domain.Transform, len(take.world), allocator),
	}
	copy(poses.world, take.world)
	return poses
}

// A clip as it was checked.
Anim_Checked :: struct {
	name:   string,
	// The file it is from, "" for one of the model's own.
	file:   string,
	frames: int,
	fps:    f32,
	loops:  bool,
	rule:   domain.Anim_Rule,
	found:  []domain.Anim_Finding,
}

// What is wrong with the take a reader is at, by itself. The findings are in the
// allocator, what they say is not.
anim_check_clip :: proc(r: ^Anim_Reader, take: domain.Anim_Take, index: int, allocator := context.allocator) -> Anim_Checked {
	c := Anim_Checked{take.clip.name, anim_clip_file(r.session, index), take.clip.frames, take.clip.fps, take.loops, take.rule, nil}
	c.found = domain.anim_check(r.session.body, take, allocator)
	if from := r.session.source.clip_sources[index]; c.file == "" && r.session.source.kind == .VMDL && !from.additive {
		if said, is_said := take.rule.loops.?; is_said && said != from.looping {
			c.found = domain.anim_with_finding(c.found, {kind = .Seam, severity = .Warning, clip = c.name, last = c.frames - 1, other = from.looping ? "loops" : "once"}, allocator)
		}
	}
	return c
}

// Checks every clip of a reader by itself, then how they join each other and
// the clips their rules name. prove spoils them too, to see whether that is
// found.
anim_check_clips :: proc(r: ^Anim_Reader, prove: bool, allocator := context.allocator) -> (checked: []Anim_Checked, proofs: []domain.Anim_Proof) {
	context.allocator = allocator
	body := r.session.body
	list := make([dynamic]Anim_Checked)
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	kept := virtual.arena_allocator(&arena)
	poses := make([dynamic]domain.Anim_Take, kept)
	if prove {
		proofs = domain.anim_proofs()
	}
	for take, i in anim_next(r) {
		context.temp_allocator = r.room
		c := anim_check_clip(r, take, i, allocator)
		append(&list, c)
		append(&poses, anim_poses(take, kept))
		if prove {
			domain.anim_prove(body, take, c.found, proofs)
		}
	}
	// A clip a rule names is looked at beside them, and not judged itself.
	others: Anim_Reader
	wanted := make([dynamic]int, kept)
	search: for c, i in r.session.source.clips {
		for done in list {
			if strings.equal_fold(done.name, c.name) {
				continue search
			}
		}
		for done in list {
			if !done.loops && (strings.equal_fold(done.rule.starts, c.name) || strings.equal_fold(done.rule.ends, c.name)) {
				append(&wanted, i)
				continue search
			}
		}
	}
	anim_reader_start(&others, r.s, r.session, wanted[:], files = r.files, allocator = kept)
	defer anim_reader_end(&others)
	for take in anim_next(&others) {
		append(&poses, anim_poses(take, kept))
	}
	checked = list[:]
	for f in domain.anim_joins(body, poses[:], kept, len(checked)) {
		c := &checked[f.take]
		c.found = domain.anim_with_finding(c.found, f)
	}
	return
}

// What a clip's file is called beside the model; "" for its own.
anim_clip_file :: proc(session: Anim_Session, index: int) -> string {
	if index < len(session.source.clips) - session.added {
		return ""
	}
	return filepath.base(session.source.clip_sources[index].file)
}

// The frames at which each of the session's clips joins another, for what
// changes a clip and has to keep those poses. It reads all of them once, and
// leaves the take r is at as it is.
anim_joined_frames :: proc(r: ^Anim_Reader, allocator := context.allocator) -> (frames: [][]int) {
	frames = make([][]int, len(r.session.source.clips), allocator)
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	kept := virtual.arena_allocator(&arena)
	all := make([]int, len(r.session.source.clips), kept)
	for &i, k in all {
		i = k
	}
	poses := make([dynamic]domain.Anim_Take, kept)
	at := make([]int, len(all), kept)
	every: Anim_Reader
	anim_reader_start(&every, r.s, r.session, all, files = r.files, allocator = kept)
	defer anim_reader_end(&every)
	for take, i in anim_next(&every) {
		append(&poses, anim_poses(take, kept))
		at[i] = len(poses)
	}
	apart := domain.anim_all_poses(r.session.body, poses[:], kept)
	for place, i in at {
		if place > 0 {
			frames[i] = domain.anim_joined_frames(r.session.body, poses[:], apart, place - 1, allocator)
		}
	}
	return
}
