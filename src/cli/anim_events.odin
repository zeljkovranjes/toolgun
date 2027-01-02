package main

import "core:fmt"
import "core:path/filepath"
import "core:slice"
import "core:strings"

import "../domain"
import "../jsondoc"
import "../presenters"
import "../usecases"

// A model, the files with more clips, and the clips asked for: what the anim
// commands read alike.
Anim_Arguments :: struct {
	files:  []string,
	only:   []string,
	engine: string,
	json:   bool,
}

anim_arguments :: proc(s: usecases.Services, parsed: Arguments) -> (a: Anim_Arguments) {
	_, a.json = parsed.flags["json"]
	if names, has := parsed.flags["clips"]; has {
		a.only = strings.split(strings.clone(names), ",")
	}
	a.files = make([]string, len(parsed.positional))
	for p, i in parsed.positional {
		a.files[i] = strings.clone(p)
	}
	a.engine = strings.clone(engine_for(s, parsed))
	return
}

// toolgun anim events MODEL [CLIPS...] [--clips A,B] [--sound KIND=PATH,...]
// [--write] [--json] [--engine DIR]: prints where a model's clips strike, and
// writes it into the model when asked.
anim_events_command :: proc(s: usecases.Services, args: []string) -> int {
	parsed, parse_error, ok := parse_arguments(args, {"clips", "sound", "contract", "engine"}, max(int), {"write", "json"})
	if !ok {
		return usage_error(parse_error)
	}
	if len(parsed.positional) == 0 {
		return usage_error("anim events needs a MODEL, and may take files or folders with more clips")
	}
	sounds: usecases.Event_Sounds
	if list, has := parsed.flags["sound"]; has {
		for item in strings.split(strings.clone(list), ",") {
			word, _, path := strings.partition(item, "=")
			known := false
			for name, kind in presenters.ANIM_EVENT_NAMES {
				if name == word {
					sounds[kind], known = path, true
				}
			}
			if !known || !strings.has_suffix(path, ".sound") {
				return usage_error("--sound takes step=PATH.sound, land=PATH.sound and hit=PATH.sound")
			}
		}
	}
	_, write := parsed.flags["write"]
	contract := strings.clone(parsed.flags["contract"])
	a := anim_arguments(s, parsed)
	session, open_error := usecases.anim_open(s, a.files[0], a.files[1:], contract, a.engine)
	if open_error != "" {
		return failure(open_error)
	}
	heard, notes, find_error := usecases.anim_events_find(s, session, a.only)
	if find_error != "" {
		return failure(find_error)
	}
	if len(heard) == 0 {
		return failure(fmt.tprintf("%s has no clips to listen to", filepath.base(a.files[0])))
	}
	written: usecases.Events_Write_Result
	if write {
		write_error: string
		written, write_error = usecases.anim_events_write(s, session, heard, sounds, a.engine)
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
			append(&clips, clip)
		}
		jsondoc.set(&doc, "clips", clips)
		if write {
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
		return EXIT_OK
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
	}
	anim_notes_print({session.notes, notes, written.notes})
	if write && written.backup == "" {
		fmt.printfln("%s has these events already", filepath.base(written.path))
	} else if write {
		fmt.printfln("wrote %d events into %s%s", written.events, written.path, len(written.added) > 0 ? fmt.tprintf(", with the attachments %s", strings.join(written.added, ", ", context.temp_allocator)) : "")
		fmt.printfln("backup: %s", written.backup)
	}
	return EXIT_OK
}

anim_notes_json :: proc(lists: [3][]string) -> jsondoc.Array {
	all: jsondoc.Array
	for list in lists {
		for n in list {
			append(&all, n)
		}
	}
	return all
}

anim_notes_print :: proc(lists: [3][]string) {
	for list in lists {
		for n in list {
			fmt.printfln("note: %s", n)
		}
	}
}
