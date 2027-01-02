package main

import "core:fmt"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"

import "../domain"
import "../formats/texture"
import "../jsondoc"
import "../presenters"
import "../usecases"

// toolgun anim weight MODEL [CLIPS...] [--clips A,B] [--check | --fix] [--fail-on fault|warning|never]
// [--strength 0..1] [--load KG[@BONE]] [--picture DIR] [--to FILE] ...: whether
// a body of the model's weight could move as its clips do, and clips it could.
anim_weight_command :: proc(s: usecases.Services, args: []string) -> int {
	parsed, error, ok := parse_arguments(args, {"clips", "strength", "picture", "to", "contract", "fail-on", "engine"}, max(int), {"check", "fix", "overwrite", "replace", "json"}, {"load"})
	if !ok {
		return usage_error(error)
	}
	if len(parsed.positional) == 0 {
		return usage_error("anim weight needs a MODEL, and may take files or folders with more clips")
	}
	_, check := parsed.flags["check"]
	_, fix := parsed.flags["fix"]
	_, overwrite := parsed.flags["overwrite"]
	_, replace := parsed.flags["replace"]
	to, has_to := parsed.flags["to"]
	picture, has_picture := parsed.flags["picture"]
	strength_text, has_strength := parsed.flags["strength"]
	if check && fix {
		return usage_error("--check looks and --fix changes: choose one")
	}
	fail_on := parsed.flags["fail-on"]
	switch fail_on {
	case "", "fault", "warning", "never":
	case:
		return usage_error(fmt.tprintf("--fail-on takes fault, warning or never, not '%s'", fail_on))
	}
	if !fix && (has_to || has_strength || overwrite || replace) {
		return usage_error("--to, --strength, --overwrite and --replace go with --fix")
	}
	if replace && has_to {
		return usage_error(REPLACE_OR_TO)
	}
	strength := f32(1)
	if has_strength {
		if strength, ok = strconv.parse_f32(strength_text); !ok || !(strength >= 0 && strength <= 1) {
			return usage_error("--strength is from 0 to 1")
		}
	}
	a := anim_arguments(s, parsed)
	session, open_error := usecases.anim_open(s, a.files[0], a.files[1:], parsed.flags["contract"], a.engine)
	if open_error != "" {
		return could_not_run(open_error)
	}
	loads := make([dynamic]domain.Anim_Load)
	for text in parsed.repeated["load"] {
		load, load_error := usecases.anim_load(session, text)
		if load_error != "" {
			return could_not_run(load_error)
		}
		append(&loads, load)
	}
	reader: usecases.Anim_Reader
	if problem := anim_read_start(s, &reader, session, a, fix ? usecases.ANIM_BALANCED : ""); problem != "" {
		return could_not_run(problem)
	}
	defer usecases.anim_reader_end(&reader)
	body := session.body
	if has_picture && !s.files.make_directory(picture) {
		return could_not_run(fmt.tprintf("cannot make the folder %s", picture))
	}

	kept := context.allocator
	list := make(jsondoc.Array)
	lines := strings.builder_make()
	made := make([dynamic]domain.Clip)
	pictures := make([dynamic]string)
	over, count := 0, 0
	// Where clips join each other, known once one of them is to be mended.
	joined: [][]int
	for take, index in usecases.anim_next(&reader) {
		// Solving a long clip takes a lot of room that the next one can have.
		context.allocator, context.temp_allocator = reader.room, reader.room
		count += 1
		result: domain.Anim_Balanced
		report := domain.anim_weight(body, take, loads[:])
		if fix {
			if joined == nil && len(report.findings) > 0 {
				joined = usecases.anim_joined_frames(&reader, kept)
			}
			result = domain.anim_balance(body, take, loads[:], {strength}, joined = joined == nil ? nil : joined[index])
			report = result.after
		}
		if has_picture && report.skipped == "" {
			image := presenters.anim_weight_picture(body, take, report, result.changed ? &result.before : nil)
			name := fmt.aprintf("%s/%s_weight.png", picture, usecases.convert_file_name(take.clip.name), allocator = kept)
			for slice.contains(pictures[:], name) {
				name = fmt.aprintf("%s_2.png", strings.trim_suffix(name, ".png"), allocator = kept)
			}
			if !s.files.write_file(name, texture.encode_png(image, rgb = true)) {
				return could_not_run(fmt.tprintf("cannot write %s", name))
			}
			append(&pictures, name)
		}
		if result.changed {
			append(&made, domain.clone_clip(result.clip, kept))
		}
		over += int(len(report.findings) > 0)
		if a.json {
			about: jsondoc.Object
			jsondoc.set(&about, "name", take.clip.name)
			if file := usecases.anim_clip_file(session, index); file != "" {
				jsondoc.set(&about, "file", file)
			}
			jsondoc.set(&about, "fps", jsondoc.Number(fmt.tprint(take.clip.fps)))
			jsondoc.set(&about, "loops", take.loops)
			if fix {
				jsondoc.set(&about, "changed", result.changed)
				jsondoc.set(&about, "moved_mm", jsondoc.Number(fmt.tprintf("%.1f", domain.anim_mm(body, result.moved))))
				jsondoc.set(&about, "feet_moved_mm", jsondoc.Number(fmt.tprintf("%.3f", domain.anim_mm(body, result.slipped))))
				jsondoc.set(&about, "frames_left", jsondoc.Number(fmt.tprint(result.given_up)))
				jsondoc.set(&about, "before", presenters.anim_weight_json(body, result.before, take.clip.fps))
				jsondoc.set(&about, "after", presenters.anim_weight_json(body, result.after, take.clip.fps))
				left: jsondoc.Array
				for f in result.left {
					append(&left, presenters.anim_finding_json(f, take.clip.fps))
				}
				jsondoc.set(&about, "left", left)
				if result.kept != .None {
					jsondoc.set(&about, "kept_because", presenters.balance_kept_text(result.kept))
					worse: jsondoc.Array
					for f in result.worse {
						append(&worse, presenters.anim_finding_json(f, take.clip.fps))
					}
					jsondoc.set(&about, "would_bring", worse)
				}
			} else {
				jsondoc.set(&about, "weight", presenters.anim_weight_json(body, report, take.clip.fps))
			}
			append(&list, jsondoc.clone(about, kept))
		} else {
			fmt.sbprintfln(&lines, "%s %s (%.2f s%s)", report.skipped != "" ? "--  " : len(report.findings) > 0 ? "warn" : "ok  ", take.clip.name, f32(take.clip.frames - 1) / take.clip.fps, take.loops ? ", loops" : "")
			if result.changed {
				fmt.sbprintfln(&lines, "       as drawn it %s", presenters.anim_weight_text(result.before))
				fmt.sbprintfln(&lines, "       now it %s", presenters.anim_weight_text(result.after))
				fmt.sbprintfln(&lines, "       the body moved %s at most, feet and hands on the ground %.2f mm", presenters.distance_text(domain.anim_mm(body, result.moved)), domain.anim_mm(body, result.slipped))
			} else {
				fmt.sbprintfln(&lines, "       %s%s", fix ? "left as it is: " : "", presenters.anim_weight_text(report))
			}
			if result.kept != .None {
				fmt.sbprintfln(&lines, "       not mended: %s%s", presenters.balance_kept_text(result.kept), len(result.worse) > 0 ? ":" : "")
				for f in result.worse {
					fmt.sbprintfln(&lines, "         %s", presenters.anim_finding_text(f, take.clip.fps))
				}
			}
			if result.given_up > 0 {
				fmt.sbprintfln(&lines, "       %d frames are left as drawn: no pose near them could be held", result.given_up)
			}
			for f in (fix ? result.left : report.findings) {
				fmt.sbprintfln(&lines, "       warning: %s", presenters.anim_finding_text(f, take.clip.fps))
			}
		}
	}
	notes := reader.notes[:]
	if count == 0 {
		return anim_none_read(a, session, reader, "weigh")
	}

	written, said: []string
	if fix && len(made) > 0 {
		if replace {
			to = a.files[0]
		} else if to == "" {
			to = usecases.anim_made_path(a.files[0], usecases.ANIM_BALANCED)
		}
		write_error: string
		written, said, write_error = usecases.anim_write_clips(s, session, made[:], to, usecases.ANIM_BALANCED, overwrite, a.engine, replace)
		if write_error != "" {
			return could_not_run(write_error)
		}
	}
	// Out of balance is a warning at most.
	code := fail_on == "warning" && over > 0 ? EXIT_FAILURE : EXIT_OK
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
		jsondoc.set(&doc, "over_the_limit", jsondoc.Number(fmt.tprint(over)))
		jsondoc.set(&doc, "files", strings_of(written))
		jsondoc.set(&doc, "pictures", strings_of(pictures[:]))
		jsondoc.set(&doc, "notes", anim_notes_json({session.notes, notes, said}))
		fmt.println(jsondoc.to_string(doc))
		return anim_read_all(a, session, reader, code)
	}
	carried: f32
	for load in loads {
		carried += load.kilos
	}
	fmt.printfln("%s: %.1f kg%s, %d feet, %d hands", filepath.base(a.files[0]), body.kilos, carried > 0 ? fmt.tprintf(" and %.1f kg carried", carried) : "", len(body.feet), len(body.hands))
	fmt.print(strings.to_string(lines))
	anim_notes_print({session.notes, notes, said})
	for f in written {
		fmt.printfln("wrote %s", f)
	}
	for f in pictures {
		fmt.printfln("wrote %s", f)
	}
	fmt.printfln("%d clips, %d over the limit%s", count, over, fix ? fmt.tprintf(", %d changed", len(made)) : "")
	return anim_read_all(a, session, reader, code)
}
