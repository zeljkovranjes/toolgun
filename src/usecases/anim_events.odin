// The sounds of a model's clips: finds where feet, bodies and parts strike
// and, when asked, writes them into the model as events.
package usecases

import "core:fmt"
import "core:path/filepath"
import "core:slice"
import "core:strings"

import "../domain"
import "../formats/vmdl"

// One clip with what was found in it.
Heard_Clip :: struct {
	name:   string,
	frames: int,
	fps:    f32,
	events: []domain.Anim_Event,
}

// The sound each kind plays, an s&box path; "" for none.
Event_Sounds :: [domain.Anim_Event_Kind]string

Events_Write_Result :: struct {
	path:   string,
	backup: string,
	// Events written, and attachments added for them.
	events: int,
	added:  []string,
	notes:  []string,
}

// Finds the events of the clips named (all without names), additive ones too:
// what they are added onto does not change when they strike.
anim_events_find :: proc(s: Services, session: Anim_Session, only: []string, allocator := context.allocator) -> (heard: []Heard_Clip, notes: []string, error: string) {
	takes: []domain.Anim_Take
	takes, notes, error = anim_takes(s, session, only, allocator, additive = true)
	heard = make([]Heard_Clip, len(takes), allocator)
	for take, i in takes {
		heard[i] = {take.clip.name, take.clip.frames, take.clip.fps, domain.anim_events(session.body, take, allocator)}
	}
	return
}

// Writes the events into the model's own VMDL, backed up first: a footstep for
// each step, and the kind's sound where it has one. What an earlier run wrote
// into these clips is replaced; the user's own events stay.
anim_events_write :: proc(s: Services, session: Anim_Session, heard: []Heard_Clip, sounds: Event_Sounds, engine_path: string, allocator := context.allocator) -> (result: Events_Write_Result, error: string) {
	context.allocator = allocator
	source := session.source
	if source.kind != .VMDL {
		return {}, fmt.aprintf("%s is no s&box model: make a .vmdl of it first (toolgun retarget export), then write its events", filepath.base(source.path))
	}
	path := s.files.absolute_path(source.path, allocator)
	if reason := protected(s, path, engine_path); reason != "" {
		return {}, reason
	}
	data, read := s.files.read_file(path, context.temp_allocator)
	if !read {
		return {}, fmt.aprintf("cannot read %s", path)
	}
	text := string(data)
	names := make([]string, len(heard))
	for h, i in heard {
		names[i] = h.name
	}
	places, places_error := vmdl.event_places(text, names)
	if places_error != "" {
		return {}, places_error
	}

	notes := make([dynamic]string)
	added := make([dynamic]vmdl.Attachment)
	clips := make([dynamic]vmdl.Clip_Events)
	silent: [domain.Anim_Event_Kind]int
	biped := session.body.profile.kind == .Humanoid || len(session.body.feet) == 2
	// The feet's own attachments may be among those added, so the sounds go
	// first: a second run then finds them as this one left them.
	sounding := make([][]vmdl.Sound_Event, len(heard))
	for h, i in heard {
		if !places.listed[i] {
			continue
		}
		plays := make([dynamic]vmdl.Sound_Event)
		for e in h.events {
			if sounds[e.kind] == "" {
				silent[e.kind] += 1
				continue
			}
			bone := session.body.skeleton.bones[e.bone].name
			append(&plays, vmdl.Sound_Event{e.frame, sounds[e.kind], event_attachment(places.attachments, source.attachments, &added, bone)})
		}
		sounding[i] = plays[:]
	}
	named := slice.clone_to_dynamic(source.attachments)
	for a in added {
		append(&named, a.name)
	}
	for h, i in heard {
		if !places.listed[i] {
			append(&notes, fmt.aprintf("%s is not in this model's own list of animations: nothing is written for it", h.name))
			continue
		}
		steps := make([dynamic]vmdl.Footstep)
		for e in h.events {
			if e.kind == .Step && !places.stepped[i] {
				side := domain.leg_side(e.slot)
				append(&steps, vmdl.Footstep {
					frame      = f32(e.frame),
					foot       = side,
					volume     = domain.DEFAULT_FOOT_CONTACTS.footstep_volume,
					attachment = foot_attachment(named[:], side, biped),
					leg        = biped ? "" : e.slot,
				})
			}
		}
		if places.stepped[i] {
			append(&notes, fmt.aprintf("%s has footsteps of its own: they stay, and no others are added", h.name))
		}
		append(&clips, vmdl.Clip_Events{h.name, steps[:], sounding[i]})
		result.events += len(steps) + len(sounding[i])
	}
	if silent[.Land] > 0 {
		append(&notes, fmt.aprintf("%d landings have no sound and are not written: give one with --sound land=PATH.sound", silent[.Land]))
	}
	if silent[.Hit] > 0 {
		append(&notes, fmt.aprintf("%d hits have no sound and are not written: give one with --sound hit=PATH.sound", silent[.Hit]))
	}
	result.path, result.notes = path, notes[:]
	result.added = make([]string, len(added))
	for a, i in added {
		result.added[i] = a.name
	}

	spliced, splice_error := vmdl.splice_events(text, clips[:], added[:])
	if splice_error != "" {
		return result, splice_error
	}
	if spliced == text {
		return
	}
	result.backup = backup_path(s, path, backup_stamp())
	if !s.files.copy_file(path, result.backup) {
		return result, fmt.aprintf("cannot back %s up to %s; the model is unchanged", path, result.backup)
	}
	if !write_bytes(s, path, transmute([]byte)spliced) {
		return result, fmt.aprintf("cannot write %s; its backup is %s", path, result.backup)
	}
	return
}

// The attachment a sound on a bone plays at: one the model has there, else a
// new one named after the bone. taken has the names of every attachment,
// those of prefabs too.
@(private = "file")
event_attachment :: proc(own: []vmdl.Attachment, taken: []string, added: ^[dynamic]vmdl.Attachment, bone: string) -> string {
	compiled := vmdl.compiled_node_name(bone)
	for list in ([2][]vmdl.Attachment{own, added[:]}) {
		for a in list {
			if strings.equal_fold(vmdl.compiled_node_name(a.bone, context.temp_allocator), compiled) {
				return a.name
			}
		}
	}
	name := compiled
	for n := 2; slice.contains(taken, name); n += 1 {
		name = fmt.aprintf("%s_%d", compiled, n)
	}
	append(added, vmdl.Attachment{name, compiled})
	return name
}
