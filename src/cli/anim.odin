package main

import "core:fmt"
import "core:path/filepath"
import "core:strings"

import "../domain"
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
	return usage_error(fmt.tprintf("unknown anim command '%s'", args[0]))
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
	_, as_json := parsed.flags["json"]
	_, save := parsed.flags["save-contract"]
	_, prove := parsed.flags["prove"]
	only: []string
	if names, has := parsed.flags["clips"]; has {
		only = strings.split(strings.clone(names), ",")
	}
	files := make([]string, len(parsed.positional))
	for p, i in parsed.positional {
		files[i] = strings.clone(p)
	}
	contract := strings.clone(parsed.flags["contract"])
	session, open_error := usecases.anim_open(s, files[0], files[1:], contract, strings.clone(engine_for(s, parsed)))
	if open_error != "" {
		return failure(open_error)
	}
	takes, notes, take_error := usecases.anim_takes(s, session, only)
	if take_error != "" {
		return failure(take_error)
	}
	if len(takes) == 0 {
		return failure(fmt.tprintf("%s has no clips to check", filepath.base(files[0])))
	}
	if save {
		if !s.files.write_file(session.contract, transmute([]byte)usecases.anim_contract_text(session, takes)) {
			return failure(fmt.tprintf("cannot write %s", session.contract))
		}
	}
	found := usecases.anim_check_all(session, takes)
	proofs: []domain.Anim_Proof
	if prove {
		proofs = domain.anim_prove(session.body, takes)
	}
	faults, warnings, blind := 0, 0, 0
	for f in found {
		faults += int(f.severity == .Fault)
		warnings += int(f.severity == .Warning)
	}
	for p in proofs {
		blind += int(p.tried && !p.found)
	}
	failed := fail_on != "never" && faults > 0 || fail_on == "warning" && warnings > 0
	code := failed || blind > 0 ? EXIT_FAILURE : EXIT_OK

	if as_json {
		doc: jsondoc.Object
		jsondoc.set(&doc, "model", files[0])
		jsondoc.set(&doc, "contract", session.contract)
		list: jsondoc.Array
		clips: jsondoc.Array
		for take in takes {
			about: jsondoc.Object
			jsondoc.set(&about, "name", take.clip.name)
			jsondoc.set(&about, "frames", jsondoc.Number(fmt.tprint(take.clip.frames)))
			jsondoc.set(&about, "fps", jsondoc.Number(fmt.tprint(take.clip.fps)))
			jsondoc.set(&about, "loops", take.loops)
			append(&clips, about)
			for f in found {
				if f.clip == take.clip.name {
					append(&list, presenters.anim_finding_json(f, take.clip.fps))
				}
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
		fmt.println(jsondoc.to_string(doc))
		return code
	}

	body := session.body
	fmt.printfln("%s: %d feet, %d hands, %.1f kg, %.2f m tall%s", filepath.base(files[0]), len(body.feet), len(body.hands), body.kilos, body.profile.height * body.meters, session.found ? fmt.tprintf(", with %s", filepath.base(session.contract)) : "")
	for take in takes {
		count := 0
		for f in found {
			count += int(f.clip == take.clip.name && f.severity == .Fault)
		}
		fmt.printfln("%s %s (%.2f s%s)", count > 0 ? "FAIL" : "ok  ", take.clip.name, f32(take.clip.frames - 1) / take.clip.fps, take.loops ? ", loops" : "")
		for f in found {
			if f.clip == take.clip.name {
				word := f.severity == .Fault ? "" : f.severity == .Warning ? "warning: " : "note: "
				fmt.printfln("       %s%s", word, presenters.anim_finding_text(f, take.clip.fps))
			}
		}
	}
	for p in proofs {
		fmt.printfln("%s a made fault (%s)%s%s", !p.tried ? "--  " : p.found ? "ok  " : "FAIL", presenters.ANIM_KIND_NAMES[p.kind], p.tried ? fmt.tprintf(" in %s is ", p.clip) : ": no clip to make it in", !p.tried ? "" : p.found ? "found" : "NOT found")
	}
	for n in session.notes {
		fmt.printfln("note: %s", n)
	}
	for n in notes {
		fmt.printfln("note: %s", n)
	}
	if save {
		fmt.printfln("saved %s: correct it and check again", session.contract)
	}
	fmt.printfln("%d clips, %d faults, %d warnings", len(takes), faults, warnings)
	return code
}
