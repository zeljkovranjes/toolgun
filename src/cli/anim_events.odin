package main

import "core:fmt"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"

import "../domain"
import "../jsondoc"
import "../presenters"
import "../usecases"

// toolgun anim events MODEL [CLIPS...] [--clips A,B] [--sound KIND=PATH,...]
// [--write] [--add CLIP:SECONDS=PATH[@BONE]] [--json] [--engine DIR]: prints
// where a model's clips strike, and writes it into the model when asked.
anim_events_command :: proc(s: usecases.Services, args: []string) -> int {
	parsed, parse_error, ok := parse_arguments(args, {"clips", "sound", "contract", "engine"}, max(int), {"write", "json"}, {"add"})
	if !ok {
		return usage_error(parse_error)
	}
	if len(parsed.positional) == 0 {
		return usage_error("anim events needs a MODEL, and may take files or folders with more clips")
	}
	sounds: usecases.Event_Sounds
	if list, has := parsed.flags["sound"]; has {
		for item in strings.split(strings.clone(list), ",") {
			word, _, path := strings.partition(strings.trim_space(item), "=")
			known := false
			for name, kind in presenters.ANIM_EVENT_NAMES {
				if name == word {
					sounds[kind], known = path, true
				}
			}
			if !known || !is_sound(path) {
				return usage_error("--sound takes step=PATH, land=PATH and hit=PATH, each a .sound or a .wav of the project")
			}
		}
	}
	_, write := parsed.flags["write"]
	adds := make([dynamic]usecases.Event_Add)
	for list in parsed.repeated["add"] {
		for item in strings.split(strings.clone(list), ",") {
			// A clip may have a colon in its name: the time is behind the last.
			at, _, what := strings.partition(strings.trim_space(item), "=")
			colon := strings.last_index_byte(at, ':')
			add := usecases.Event_Add{sound = what}
			if bone := strings.last_index_byte(what, '@'); bone >= 0 {
				add.sound, add.bone = what[:bone], what[bone + 1:]
			}
			valid := false
			if colon > 0 {
				add.clip = at[:colon]
				add.seconds, valid = strconv.parse_f32(strings.trim_suffix(at[colon + 1:], "s"))
				valid &&= add.seconds >= 0 && add.seconds < 1e6
			}
			if !valid || !is_sound(add.sound) {
				return usage_error("--add takes CLIP:SECONDS=PATH, as die:1.2=sounds/fall.sound, and may name a bone: die:1.2=sounds/fall.sound@spine")
			}
			append(&adds, add)
		}
	}
	contract := strings.clone(parsed.flags["contract"])
	a := anim_arguments(s, parsed)
	session, open_error := usecases.anim_open(s, a.files[0], a.files[1:], contract, a.engine)
	if open_error != "" {
		return failure(open_error)
	}
	reader: usecases.Anim_Reader
	if problem := anim_read_start(s, &reader, session, a, additive = true); problem != "" {
		return failure(problem)
	}
	defer usecases.anim_reader_end(&reader)
	heard := usecases.anim_events_hear(&reader)
	notes := reader.notes[:]
	if len(heard) == 0 {
		return anim_none_read(a, session, reader, "listen to")
	}
	written: usecases.Events_Write_Result
	if write || len(adds) > 0 {
		write_error: string
		written, write_error = usecases.anim_events_write(s, session, heard, sounds, a.engine, adds[:], !write)
		if write_error != "" {
			return failure(write_error)
		}
		said := slice.clone_to_dynamic(written.notes)
		if n := written.silent[.Land]; n > 0 {
			append(&said, fmt.tprintf("%d landings have no sound and are not written: give one with --sound land=PATH.sound", n))
		}
		if n := written.silent[.Hit]; n > 0 {
			append(&said, fmt.tprintf("%d hits have no sound and are not written: give one with --sound hit=PATH.sound", n))
		}
		written.notes = said[:]
	}
	bones := session.body.skeleton.bones

	if a.json {
		doc: jsondoc.Object
		jsondoc.set(&doc, "model", a.files[0])
		clips: jsondoc.Array
		for h in heard {
			clip: jsondoc.Object
			jsondoc.set(&clip, "name", h.name)
			jsondoc.set(&clip, "frames", jsondoc.Number(fmt.tprint(h.frames)))
			jsondoc.set(&clip, "fps", jsondoc.Number(fmt.tprint(h.fps)))
			events: jsondoc.Array
			for e in h.events {
				append(&events, presenters.anim_event_json(e, bones[e.bone].name, h.fps))
			}
			jsondoc.set(&clip, "events", events)
			near: jsondoc.Array
			for e in h.near {
				append(&near, presenters.anim_event_json(e, bones[e.bone].name, h.fps))
			}
			jsondoc.set(&clip, "almost", near)
			append(&clips, clip)
		}
		jsondoc.set(&doc, "clips", clips)
		if write || len(adds) > 0 {
			about: jsondoc.Object
			jsondoc.set(&about, "model", written.path)
			jsondoc.set(&about, "backup", written.backup)
			jsondoc.set(&about, "events", jsondoc.Number(fmt.tprint(written.events)))
			attachments: jsondoc.Array
			for name in written.added {
				append(&attachments, name)
			}
			jsondoc.set(&about, "attachments_added", attachments)
			jsondoc.set(&doc, "written", about)
		}
		jsondoc.set(&doc, "notes", anim_notes_json({session.notes, notes, written.notes}))
		fmt.println(jsondoc.to_string(doc))
		return anim_read_all(a, session, reader, EXIT_OK)
	}

	for h in heard {
		count: [domain.Anim_Event_Kind]int
		for e in h.events {
			count[e.kind] += 1
		}
		fmt.printfln("%s (%.2f s): %d steps, %d landings, %d hits", h.name, f32(h.frames - 1) / h.fps, count[.Step], count[.Land], count[.Hit])
		for e in h.events {
			fmt.printfln("  %s", presenters.anim_event_text(e, bones[e.bone].name, h.fps))
		}
		for e in h.near {
			fmt.printfln("  %s", presenters.anim_almost_text(e, h.name, bones[e.bone].name, h.fps))
		}
	}
	anim_notes_print({session.notes, notes, written.notes})
	writes := write || len(adds) > 0
	if writes && written.events == 0 && written.backup == "" {
		fmt.printfln("nothing to write into %s: no event was found that is heard", filepath.base(written.path))
	} else if writes && written.backup == "" {
		fmt.printfln("%s has these events already", filepath.base(written.path))
	} else if writes && written.events == 0 {
		fmt.printfln("took out of %s what an earlier run wrote into these clips, and wrote nothing", written.path)
		fmt.printfln("backup: %s", written.backup)
	} else if writes {
		fmt.printfln("wrote %d events into %s%s", written.events, written.path, len(written.added) > 0 ? fmt.tprintf(", with the attachments %s", strings.join(written.added, ", ", context.temp_allocator)) : "")
		fmt.printfln("backup: %s", written.backup)
	}
	return anim_read_all(a, session, reader, EXIT_OK)
}

@(private = "file")
is_sound :: proc(path: string) -> bool {
	extension := strings.to_lower(filepath.ext(path), context.temp_allocator)
	return extension == ".sound" || extension == ".wav"
}
