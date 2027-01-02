package main

import "core:fmt"
import "core:mem/virtual"
import "core:path/filepath"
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
	parsed, error, ok := parse_arguments(args, {"clips", "strength", "picture", "to", "contract", "fail-on", "engine"}, max(int), {"check", "fix", "overwrite", "json"}, {"load"})
	if !ok {
		return usage_error(error)
	}
	if len(parsed.positional) == 0 {
		return usage_error("anim weight needs a MODEL, and may take files or folders with more clips")
	}
	_, check := parsed.flags["check"]
	_, fix := parsed.flags["fix"]
	_, overwrite := parsed.flags["overwrite"]
	_, as_json := parsed.flags["json"]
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
	if !fix && (has_to || has_strength || overwrite) {
		return usage_error("--to, --strength and --overwrite go with --fix")
	}
	strength := f32(1)
	if has_strength {
		if strength, ok = strconv.parse_f32(strength_text); !ok || !(strength >= 0 && strength <= 1) {
			return usage_error("--strength is from 0 to 1")
		}
	}
	engine := engine_for(s, parsed)
	only: []string
	if names, has := parsed.flags["clips"]; has {
		only = strings.split(names, ",")
	}
	files := parsed.positional[:]
	session, open_error := usecases.anim_open(s, files[0], files[1:], parsed.flags["contract"], engine)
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
	takes, notes, take_error := usecases.anim_takes(s, session, only)
	if take_error != "" {
		return could_not_run(take_error)
	}
	if len(takes) == 0 {
		return could_not_run(fmt.tprintf("%s has no clips to weigh", filepath.base(files[0])))
	}
	body := session.body
	if has_picture && !s.files.make_directory(picture) {
		return could_not_run(fmt.tprintf("cannot make the folder %s", picture))
	}

	list: jsondoc.Array
	lines := strings.builder_make()
	made := make([dynamic]domain.Clip)
	pictures := make([dynamic]string)
	over := 0
	for take in takes {
		// Solving a long clip takes a lot of room that the next one can have.
		arena: virtual.Arena
		_ = virtual.arena_init_growing(&arena)
		defer virtual.arena_destroy(&arena)
		result: domain.Anim_Balanced
		report: domain.Anim_Weigh_Report
		{
			context.temp_allocator = virtual.arena_allocator(&arena)
			if fix {
				result = domain.anim_balance(body, take, loads[:], {strength})
				report = result.after
			} else {
				report = domain.anim_weight(body, take, loads[:])
			}
			if has_picture && report.skipped == "" {
				image := presenters.anim_weight_picture(body, take, report, result.changed ? &result.before : nil, context.temp_allocator)
				name := fmt.aprintf("%s/%s_weight.png", picture, usecases.convert_file_name(take.clip.name))
				if !s.files.write_file(name, texture.encode_png(image, allocator = context.temp_allocator, rgb = true)) {
					return could_not_run(fmt.tprintf("cannot write %s", name))
				}
				append(&pictures, name)
			}
		}
		if result.changed {
			append(&made, result.clip)
		}
		over += int(len(report.findings) > 0)
		if as_json {
			about: jsondoc.Object
			jsondoc.set(&about, "name", take.clip.name)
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
			} else {
				jsondoc.set(&about, "weight", presenters.anim_weight_json(body, report, take.clip.fps))
			}
			append(&list, about)
		} else {
			fmt.sbprintfln(&lines, "%s %s (%.2f s%s)", report.skipped != "" ? "--  " : len(report.findings) > 0 ? "warn" : "ok  ", take.clip.name, f32(take.clip.frames - 1) / take.clip.fps, take.loops ? ", loops" : "")
			if result.changed {
				fmt.sbprintfln(&lines, "       as drawn it %s", presenters.anim_weight_text(result.before))
				fmt.sbprintfln(&lines, "       now it %s", presenters.anim_weight_text(result.after))
				fmt.sbprintfln(&lines, "       the body moved %.0f mm at most, feet and hands on the ground %.2f mm", domain.anim_mm(body, result.moved), domain.anim_mm(body, result.slipped))
			} else {
				fmt.sbprintfln(&lines, "       %s%s", fix ? "left as it is: " : "", presenters.anim_weight_text(report))
			}
			if result.given_up > 0 {
				fmt.sbprintfln(&lines, "       %d frames are left as drawn: no pose near them could be held", result.given_up)
			}
			for f in (fix ? result.left : report.findings) {
				fmt.sbprintfln(&lines, "       warning: %s", presenters.anim_finding_text(f, take.clip.fps))
			}
		}
	}

	written, said: []string
	if fix && len(made) > 0 {
		if to == "" {
			to = usecases.anim_made_path(files[0], usecases.ANIM_BALANCED)
		}
		write_error: string
		written, said, write_error = usecases.anim_write_clips(s, session, made[:], to, usecases.ANIM_BALANCED, overwrite, engine)
		if write_error != "" {
			return could_not_run(write_error)
		}
	}
	// Out of balance is a warning at most.
	code := fail_on == "warning" && over > 0 ? EXIT_FAILURE : EXIT_OK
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
		jsondoc.set(&doc, "over_the_limit", jsondoc.Number(fmt.tprint(over)))
		jsondoc.set(&doc, "files", strings_of(written))
		jsondoc.set(&doc, "pictures", strings_of(pictures[:]))
		jsondoc.set(&doc, "notes", strings_of(said))
		fmt.println(jsondoc.to_string(doc))
		return code
	}
	carried: f32
	for load in loads {
		carried += load.kilos
	}
	fmt.printfln("%s: %.1f kg%s, %d feet, %d hands", filepath.base(files[0]), body.kilos, carried > 0 ? fmt.tprintf(" and %.1f kg carried", carried) : "", len(body.feet), len(body.hands))
	fmt.print(strings.to_string(lines))
	for n in ([3][]string{session.notes, notes, said}) {
		for text in n {
			fmt.printfln("note: %s", text)
		}
	}
	for f in written {
		fmt.printfln("wrote %s", f)
	}
	for f in pictures {
		fmt.printfln("wrote %s", f)
	}
	fmt.printfln("%d clips, %d over the limit%s", len(takes), over, fix ? fmt.tprintf(", %d changed", len(made)) : "")
	return code
}
