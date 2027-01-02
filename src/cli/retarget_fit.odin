package main

import "core:fmt"
import "core:path/filepath"
import "core:strings"

import "../domain"
import "../jsondoc"
import "../presenters"
import "../usecases"

// What is put behind a fitted clip's name where the drawn one is beside it.
@(private = "file")
FITTED :: "_fitted"

// toolgun retarget fit MODEL [CLIPS...] --contact WHAT=KIND@HEIGHT[,...]
// [--clips A,B] [--to FILE] [--dry-run] [--force] [--overwrite] [--json]:
// moves what a clip's hands and feet hold to another height.
retarget_fit_command :: proc(s: usecases.Services, args: []string) -> int {
	parsed, error, ok := parse_arguments(args, {"clips", "to", "contract", "engine"}, max(int), {"dry-run", "force", "overwrite", "json"}, {"contact"})
	if !ok {
		return usage_error(error)
	}
	if len(parsed.positional) == 0 || len(parsed.repeated["contact"]) == 0 {
		return usage_error("retarget fit needs a MODEL and --contact, as --contact hands=rail@1.2")
	}
	contacts := make([dynamic]domain.Fit_Contact)
	for list in parsed.repeated["contact"] {
		for text in strings.split(list, ",", context.temp_allocator) {
			contact, contact_error := domain.fit_contact_from(text)
			if contact_error != "" {
				return usage_error(contact_error)
			}
			append(&contacts, contact)
		}
	}
	_, dry_run := parsed.flags["dry-run"]
	_, force := parsed.flags["force"]
	_, overwrite := parsed.flags["overwrite"]
	_, as_json := parsed.flags["json"]
	files := make([]string, len(parsed.positional))
	for p, i in parsed.positional {
		files[i] = strings.clone(p)
	}
	// What the flags hold is in the temporary allocator, emptied between clips.
	to := strings.clone(parsed.flags["to"])
	engine := strings.clone(engine_for(s, parsed))
	session, open_error := usecases.anim_open(s, files[0], files[1:], strings.clone(parsed.flags["contract"]), engine)
	if open_error != "" {
		return failure(open_error)
	}
	only: []string
	if names, has := parsed.flags["clips"]; has {
		only = strings.split(strings.clone(names), ",")
	} else if clips := session.source.clips; session.added > 0 {
		// The clips of the files named are meant, not the model's own.
		only = make([]string, session.added)
		for clip, i in clips[len(clips) - session.added:] {
			only[i] = clip.name
		}
	} else if len(clips) > 1 {
		return failure(fmt.tprintf("%s has %d clips: say which to fit with --clips", filepath.base(files[0]), len(clips)))
	}
	takes, notes, take_error := usecases.anim_takes(s, session, only)
	if take_error != "" {
		return failure(take_error)
	}
	if len(takes) == 0 {
		return failure(fmt.tprintf("%s has no clip to fit", filepath.base(files[0])))
	}

	list: jsondoc.Array
	lines := strings.builder_make()
	made := make([dynamic]domain.Clip)
	bad := 0
	for take in takes {
		result := domain.anim_fit(session.body, take, contacts[:])
		good := domain.fit_good(result)
		bad += int(!good)
		if result.problem == "" && (good || force) {
			append(&made, result.clip)
		}
		if as_json {
			append(&list, presenters.anim_fit_json(result, take.clip.name, take.clip.fps))
		} else {
			fmt.sbprintfln(&lines, "%s %s (%.2f s%s)%s", good ? "ok  " : "FAIL", take.clip.name, f32(take.clip.frames - 1) / take.clip.fps, take.loops ? ", loops" : "", good || result.problem != "" ? "" : force ? ": made all the same" : ": not made")
			fmt.sbprint(&lines, presenters.anim_fit_text(result, take.clip.fps, context.temp_allocator))
		}
		// The JSON's numbers live there until it is printed.
		if !as_json {
			free_all(context.temp_allocator)
		}
	}

	written, said: []string
	if !dry_run && len(made) > 0 {
		if to == "" {
			to = usecases.anim_made_path(files[0], FITTED)
		}
		write_error: string
		written, said, write_error = usecases.anim_write_clips(s, session, made[:], to, FITTED, overwrite, engine)
		if write_error != "" {
			return failure(write_error)
		}
	}
	code := bad > 0 && !force ? EXIT_FAILURE : EXIT_OK
	if as_json {
		strings_of :: proc(list: []string) -> (out: jsondoc.Array) {
			for text in list {
				append(&out, text)
			}
			return
		}
		doc: jsondoc.Object
		jsondoc.set(&doc, "model", files[0])
		jsondoc.set(&doc, "clips", list)
		jsondoc.set(&doc, "files", strings_of(written))
		jsondoc.set(&doc, "notes", strings_of(said))
		fmt.println(jsondoc.to_string(doc))
		return code
	}
	fmt.print(strings.to_string(lines))
	for n in ([3][]string{session.notes, notes, said}) {
		for text in n {
			fmt.printfln("note: %s", text)
		}
	}
	for f in written {
		fmt.printfln("wrote %s", f)
	}
	fmt.printfln("%d clips, %d fitted%s", len(takes), len(made), dry_run ? " (dry run: nothing written)" : "")
	return code
}
