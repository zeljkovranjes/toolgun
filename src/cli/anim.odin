package main

import "core:fmt"
import "core:path/filepath"
import "core:strings"

import "../jsondoc"
import "../presenters"
import "../usecases"

anim_command :: proc(s: usecases.Services, args: []string) -> int {
	if len(args) == 0 {
		return usage_error("anim needs a command: check, duo, weight, film or events")
	}
	switch args[0] {
	case "check":
		return anim_check_command(s, args[1:])
	case "duo":
		return anim_duo_command(s, args[1:])
	case "film":
		return anim_film_command(s, args[1:])
	case "events":
		return anim_events_command(s, args[1:])
	case "weight":
		return anim_weight_command(s, args[1:])
	}
	return unknown_command(args[0])
}

// toolgun anim check MODEL [CLIPS...] [--clips A,B] [--contract FILE]
// [--save-contract] [--prove] [--fail-on fault|warning|never] [--json] [--engine DIR]: looks through a model's
// clips for what an eye would stop at, and exits 1 when something is wrong.
anim_check_command :: proc(s: usecases.Services, args: []string) -> int {
	parsed, error, ok := parse_arguments(args, {"clips", "contract", "fail-on", "engine"}, max(int), {"save-contract", "prove", "json"})
	if !ok {
		return usage_error(error)
	}
	if len(parsed.positional) == 0 {
		return usage_error("anim check needs a MODEL, and may take files or folders with more clips")
	}
	fail_on := parsed.flags["fail-on"]
	switch fail_on {
	case "", "fault", "warning", "never":
	case:
		return usage_error(fmt.tprintf("--fail-on takes fault, warning or never, not '%s'", fail_on))
	}
	_, save := parsed.flags["save-contract"]
	_, prove := parsed.flags["prove"]
	a := anim_arguments(s, parsed)
	session, open_error := usecases.anim_open(s, a.files[0], a.files[1:], parsed.flags["contract"], a.engine, new_contract = save)
	if open_error != "" {
		return could_not_run(open_error)
	}
	reader: usecases.Anim_Reader
	if problem := anim_read_start(s, &reader, session, a); problem != "" {
		return could_not_run(problem)
	}
	defer usecases.anim_reader_end(&reader)
	checked, proofs := usecases.anim_check_clips(&reader, prove)
	// What stands, what holds and the weight are known before there are clips.
	bare := save && len(session.source.clips) == 0
	if len(checked) == 0 && !bare {
		return anim_none_read(a, session, reader, "check")
	}
	backup := ""
	if save {
		save_error: string
		if backup, save_error = usecases.anim_contract_save(s, session, checked, a.engine); save_error != "" {
			return could_not_run(save_error)
		}
	}
	faults, warnings, blind := 0, 0, 0
	for c in checked {
		for f in c.found {
			faults += int(f.severity == .Fault)
			warnings += int(f.severity == .Warning)
		}
	}
	for p in proofs {
		blind += int(p.tried && !p.found)
	}
	failed := fail_on != "never" && faults > 0 || fail_on == "warning" && warnings > 0
	code := failed || blind > 0 ? EXIT_FAILURE : EXIT_OK

	if a.json {
		doc: jsondoc.Object
		jsondoc.set(&doc, "model", a.files[0])
		jsondoc.set(&doc, "contract", session.contract)
		if backup != "" {
			jsondoc.set(&doc, "backup", backup)
		}
		list: jsondoc.Array
		clips: jsondoc.Array
		for c in checked {
			about: jsondoc.Object
			jsondoc.set(&about, "name", c.name)
			if c.file != "" {
				jsondoc.set(&about, "file", c.file)
			}
			jsondoc.set(&about, "frames", jsondoc.Number(fmt.tprint(c.frames)))
			jsondoc.set(&about, "fps", jsondoc.Number(fmt.tprint(c.fps)))
			jsondoc.set(&about, "loops", c.loops)
			append(&clips, about)
			for f in c.found {
				append(&list, presenters.anim_finding_json(f, c.fps))
			}
		}
		jsondoc.set(&doc, "clips", clips)
		jsondoc.set(&doc, "findings", list)
		jsondoc.set(&doc, "faults", jsondoc.Number(fmt.tprint(faults)))
		jsondoc.set(&doc, "warnings", jsondoc.Number(fmt.tprint(warnings)))
		if prove {
			tried: jsondoc.Array
			for p in proofs {
				about: jsondoc.Object
				jsondoc.set(&about, "kind", strings.to_lower(fmt.tprint(p.kind)))
				jsondoc.set(&about, "clip", p.clip)
				jsondoc.set(&about, "tried", p.tried)
				jsondoc.set(&about, "found", p.found)
				append(&tried, about)
			}
			jsondoc.set(&doc, "proof", tried)
		}
		jsondoc.set(&doc, "notes", anim_notes_json({session.notes, reader.notes[:], nil}))
		fmt.println(jsondoc.to_string(doc))
		return anim_read_all(a, session, reader, code)
	}

	body := session.body
	fmt.printfln("%s: %d feet, %d hands, %.1f kg, %.2f m tall%s", filepath.base(a.files[0]), len(body.feet), len(body.hands), body.kilos, body.profile.height * body.meters, session.found ? fmt.tprintf(", with %s", filepath.base(session.contract)) : "")
	for c in checked {
		count := 0
		for f in c.found {
			count += int(f.severity == .Fault)
		}
		fmt.printfln("%s %s (%.2f s%s)%s", count > 0 ? "FAIL" : "ok  ", c.name, f32(c.frames - 1) / c.fps, c.loops ? ", loops" : "", c.file != "" ? fmt.tprintf(" of %s", c.file) : "")
		for f in c.found {
			word := f.severity == .Fault ? "" : f.severity == .Warning ? "warning: " : "note: "
			fmt.printfln("       %s%s", word, presenters.anim_finding_text(f, c.fps))
		}
	}
	for p in proofs {
		fmt.printfln("%s a made fault (%s)%s%s", !p.tried ? "--  " : p.found ? "ok  " : "FAIL", presenters.ANIM_KIND_NAMES[p.kind], p.tried ? fmt.tprintf(" in %s is ", p.clip) : ": no clip to make it in", !p.tried ? "" : p.found ? "found" : "NOT found")
	}
	anim_notes_print({session.notes, reader.notes[:], nil})
	if save {
		fmt.printfln("saved %s: correct it and check again", session.contract)
		if backup != "" {
			fmt.printfln("as it was: %s", backup)
		}
	}
	fmt.printfln("%d clips, %d faults, %d warnings", len(checked), faults, warnings)
	return anim_read_all(a, session, reader, code)
}

REPLACE_OR_TO :: "--replace puts the clip where the drawn one is in the model, and --to beside it: choose one"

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
		a.only = anim_clip_names(names)
	}
	a.files = make([]string, len(parsed.positional))
	for p, i in parsed.positional {
		a.files[i] = strings.clone(p)
	}
	a.engine = strings.clone(engine_for(s, parsed))
	return
}

// The clips of "Walk, Run".
anim_clip_names :: proc(text: string) -> []string {
	names := strings.split(strings.clone(text), ",")
	for &name in names {
		name = strings.trim_space(name)
	}
	return names
}

// Starts reading the clips that are meant; making is what is put behind the
// names of those the command makes.
anim_read_start :: proc(s: usecases.Services, reader: ^usecases.Anim_Reader, session: usecases.Anim_Session, a: Anim_Arguments, making := "", additive := false) -> (problem: string) {
	clips: []int
	clips, problem = usecases.anim_chosen(session, a.only, making)
	if problem == "" {
		usecases.anim_reader_start(reader, s, session, clips, additive)
	}
	return
}

// When there was no clip to look at: why, as far as that is known.
anim_none_read :: proc(a: Anim_Arguments, session: usecases.Anim_Session, reader: usecases.Anim_Reader, what: string) -> int {
	for list in ([2][]string{session.notes, reader.notes[:]}) {
		for n in list {
			fmt.eprintfln("note: %s", n)
		}
	}
	return could_not_run(fmt.tprintf("%s has no clips to %s%s", filepath.base(len(a.files) == 2 ? a.files[1] : a.files[0]), what, len(reader.unread) > 0 ? " that can be read" : ""))
}

// The exit code of a command that has said what it found: a clip that was asked
// for and could not be read is no pass.
anim_read_all :: proc(a: Anim_Arguments, session: usecases.Anim_Session, reader: usecases.Anim_Reader, code: int) -> int {
	if len(a.only) == 0 || len(reader.unread) == 0 {
		return code
	}
	names := make([]string, len(reader.unread), context.temp_allocator)
	for index, i in reader.unread {
		names[i] = session.source.clips[index].name
	}
	return could_not_run(fmt.tprintf("%s could not be read", strings.join(names, ", ", context.temp_allocator)))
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
