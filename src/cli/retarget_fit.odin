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
	parsed, error, ok := parse_arguments(args, {"clips", "to", "contract", "engine"}, max(int), {"dry-run", "force", "overwrite", "replace", "json"}, {"contact"})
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
	_, replace := parsed.flags["replace"]
	to := parsed.flags["to"]
	if replace && to != "" {
		return usage_error(REPLACE_OR_TO)
	}
	a := anim_arguments(s, parsed)
	session, open_error := usecases.anim_open(s, a.files[0], a.files[1:], parsed.flags["contract"], a.engine)
	if open_error != "" {
		return failure(open_error)
	}
	reader: usecases.Anim_Reader
	if problem := anim_read_start(s, &reader, session, a, FITTED); problem != "" {
		return failure(problem)
	}
	defer usecases.anim_reader_end(&reader)
	// A height is meant for some clips of a model and not for all.
	if len(a.only) == 0 && !session.more && len(reader.clips) > 1 {
		names := make([]string, len(reader.clips), context.temp_allocator)
		for index, i in reader.clips {
			names[i] = session.source.clips[index].name
		}
		return failure(fmt.tprintf("%s has %d clips: name those to fit with --clips A,B. It has %s", filepath.base(a.files[0]), len(names), strings.join(names, ", ", context.temp_allocator)))
	}

	kept := context.allocator
	list := make(jsondoc.Array)
	lines := strings.builder_make()
	made := make([dynamic]domain.Clip)
	bad, count := 0, 0
	for take, index in usecases.anim_next(&reader) {
		context.allocator, context.temp_allocator = reader.room, reader.room
		count += 1
		result := domain.anim_fit(session.body, take, contacts[:])
		good := domain.fit_good(result)
		bad += int(!good)
		if result.problem == "" && (good || force) {
			append(&made, domain.clone_clip(result.clip, kept))
		}
		if a.json {
			about := presenters.anim_fit_json(result, take.clip.name, take.clip.fps)
			if file := usecases.anim_clip_file(session, index); file != "" {
				jsondoc.set(&about, "file", file)
			}
			append(&list, jsondoc.clone(about, kept))
		} else {
			fmt.sbprintfln(&lines, "%s %s (%.2f s%s)%s", good ? "ok  " : "FAIL", take.clip.name, f32(take.clip.frames - 1) / take.clip.fps, take.loops ? ", loops" : "", good || result.problem != "" ? "" : force ? ": made all the same" : ": not made")
			fmt.sbprint(&lines, presenters.anim_fit_text(result, take.clip.fps, context.temp_allocator))
		}
	}
	if count == 0 {
		return anim_none_read(a, session, reader, "fit")
	}

	written, said: []string
	if !dry_run && len(made) > 0 {
		if replace {
			to = a.files[0]
		} else if to == "" {
			to = usecases.anim_made_path(a.files[0], FITTED)
		}
		write_error: string
		written, said, write_error = usecases.anim_write_clips(s, session, made[:], to, FITTED, overwrite, a.engine, replace)
		if write_error != "" {
			return failure(write_error)
		}
	}
	code := bad > 0 && !force ? EXIT_FAILURE : EXIT_OK
	if a.json {
		strings_of :: proc(list: []string) -> (out: jsondoc.Array) {
			for text in list {
				append(&out, text)
			}
			return
		}
		doc: jsondoc.Object
		jsondoc.set(&doc, "model", a.files[0])
		jsondoc.set(&doc, "clips", list)
		jsondoc.set(&doc, "files", strings_of(written))
		jsondoc.set(&doc, "notes", anim_notes_json({session.notes, reader.notes[:], said}))
		fmt.println(jsondoc.to_string(doc))
		return anim_read_all(a, session, reader, code)
	}
	fmt.print(strings.to_string(lines))
	anim_notes_print({session.notes, reader.notes[:], said})
	for f in written {
		fmt.printfln("wrote %s", f)
	}
	fmt.printfln("%d clips, %d fitted%s", count, len(made), dry_run ? " (dry run: nothing written)" : "")
	return anim_read_all(a, session, reader, code)
}
