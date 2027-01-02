package main

import "core:fmt"
import "core:path/filepath"
import "core:strconv"
import "core:strings"

import "../domain"
import "../jsondoc"
import "../presenters"
import "../usecases"

// What is put behind a mended clip's name where the drawn one is beside it.
@(private = "file")
MENDED :: "_mended"

// toolgun anim duo MODEL_A [MODEL_B] [--clips A,B] [--offset X,Y,Z,DEG]
// [--contact HAND=PART,...] [--check | --fix] [--to-a FILE] [--to-b FILE]
// [--overwrite] [--json]: two bodies in one clip, looked at together.
anim_duo_command :: proc(s: usecases.Services, args: []string) -> int {
	parsed, error, ok := parse_arguments(args, {"clips", "offset", "to-a", "to-b", "contract-a", "contract-b", "engine"}, 2, {"check", "fix", "overwrite", "replace", "json"}, {"contact"})
	if !ok {
		return usage_error(error)
	}
	if len(parsed.positional) == 0 {
		return usage_error("anim duo needs MODEL_A and MODEL_B, or one MODEL that holds both clips")
	}
	_, check := parsed.flags["check"]
	_, fix := parsed.flags["fix"]
	_, overwrite := parsed.flags["overwrite"]
	_, replace := parsed.flags["replace"]
	_, as_json := parsed.flags["json"]
	to := [domain.Duo_Side]string{.A = parsed.flags["to-a"], .B = parsed.flags["to-b"]}
	if check && fix {
		return usage_error("--check looks and --fix changes: choose one")
	}
	if !fix && (to != {} || overwrite || replace) {
		return usage_error("--to-a, --to-b, --overwrite and --replace go with --fix")
	}
	if replace && to != {} {
		return usage_error(REPLACE_OR_TO)
	}
	models := [domain.Duo_Side]string{.A = parsed.positional[0], .B = parsed.positional[len(parsed.positional) - 1]}
	clips: [domain.Duo_Side]string
	if names, has := parsed.flags["clips"]; has {
		list := strings.split(names, ",", context.temp_allocator)
		if len(list) != 2 {
			return usage_error("--clips takes two: A's clip and B's")
		}
		clips = {.A = strings.trim_space(list[0]), .B = strings.trim_space(list[1])}
	}
	offset: [4]f32
	if text, has := parsed.flags["offset"]; has {
		list := strings.split(text, ",", context.temp_allocator)
		if len(list) < 3 || len(list) > 4 {
			return usage_error("--offset is X,Y,Z in metres (or with cm or in behind them) and degrees: where B is from A")
		}
		for part, i in list {
			value: f32
			if i < 3 {
				value, ok = domain.length_from(part)
			} else {
				value, ok = strconv.parse_f32(strings.trim_space(part))
				ok &&= value - value == 0
			}
			if !ok {
				return usage_error(fmt.tprintf("--offset: %s is no number", part))
			}
			offset[i] = value
		}
	}
	said := make([dynamic]domain.Pair_Said, context.temp_allocator)
	for list in parsed.repeated["contact"] {
		for text in strings.split(list, ",", context.temp_allocator) {
			what, equals, on := strings.partition(text, "=")
			if equals == "" || what == "" || on == "" {
				return usage_error("--contact takes HAND=PART, as hand-right=hand-left or b:hand-left=trunk")
			}
			side: domain.Duo_Side
			if len(what) > 2 && what[1] == ':' {
				side = what[0] == 'b' || what[0] == 'B' ? .B : .A
				what = what[2:]
			}
			append(&said, domain.Pair_Said{side, what, on})
		}
	}
	engine := engine_for(s, parsed)
	goes: [domain.Duo_Side]string
	for side in domain.Duo_Side {
		if goes[side] = replace ? models[side] : to[side]; goes[side] == "" {
			// One model for both has two files.
			goes[side] = usecases.anim_made_path(models[side], models[.A] == models[.B] ? fmt.tprintf("%s_%s", MENDED, side == .A ? "a" : "b") : MENDED)
		}
	}
	// A model takes both clips; any other file holds one of them.
	if s.files.absolute_path(goes[.A], context.temp_allocator) == s.files.absolute_path(goes[.B], context.temp_allocator) && !strings.equal_fold(filepath.ext(goes[.A]), ".vmdl") {
		return usage_error("--to-a and --to-b are one file: each of the two needs its own")
	}
	session, open_error := usecases.anim_duo_open(s, models, clips, {.A = parsed.flags["contract-a"], .B = parsed.flags["contract-b"]}, offset, said[:], engine)
	if open_error != "" {
		return could_not_run(open_error)
	}
	pair := session.pair
	mended: domain.Pair_Mended
	found: []domain.Pair_Finding
	written := make([dynamic]string)
	notes := make([dynamic]string)
	append(&notes, ..session.notes)
	if fix {
		mended = domain.pair_mend(pair)
		found = mended.after
		for side in domain.Duo_Side {
			if !mended.changed {
				break
			}
			files, said_there, write_error := usecases.anim_write_clips(s, session.sides[side], {mended.clips[side]}, goes[side], MENDED, overwrite, engine, replace)
			if write_error != "" {
				return could_not_run(write_error)
			}
			append(&written, ..files)
			append(&notes, ..said_there)
		}
	} else {
		found = domain.pair_check(pair, {.A = pair.sides[.A].take.clip, .B = pair.sides[.B].take.clip})
	}
	code := len(found) > 0 ? EXIT_FAILURE : EXIT_OK
	for list in mended.worse {
		for f in list {
			if f.severity == .Fault {
				code = EXIT_FAILURE
			}
		}
	}

	if as_json {
		strings_of :: proc(list: []string) -> (out: jsondoc.Array) {
			for text in list {
				append(&out, text)
			}
			return
		}
		doc: jsondoc.Object
		touches: jsondoc.Array
		for line in strings.split_lines(strings.trim_space(presenters.pair_touches_text(pair))) {
			if line != "" {
				append(&touches, strings.trim_space(line))
			}
		}
		jsondoc.set(&doc, "a", models[.A])
		jsondoc.set(&doc, "b", models[.B])
		jsondoc.set(&doc, "touches", touches)
		if fix {
			jsondoc.set(&doc, "changed", mended.changed)
			jsondoc.set(&doc, "before", presenters.pair_findings_json(mended.before, pair.fps))
			for side in domain.Duo_Side {
				about: jsondoc.Object
				jsondoc.set(&about, "body_moved_mm", jsondoc.Number(fmt.tprintf("%.1f", mended.moved[side])))
				jsondoc.set(&about, "feet_off_mm", jsondoc.Number(fmt.tprintf("%.3f", mended.feet[side])))
				worse: jsondoc.Array
				for f in mended.worse[side] {
					append(&worse, presenters.anim_finding_json(f, pair.fps))
				}
				jsondoc.set(&about, "new_findings", worse)
				jsondoc.set(&doc, side == .A ? "mended_a" : "mended_b", about)
			}
		}
		jsondoc.set(&doc, "findings", presenters.pair_findings_json(found, pair.fps))
		jsondoc.set(&doc, "files", strings_of(written[:]))
		jsondoc.set(&doc, "notes", strings_of(notes[:]))
		fmt.println(jsondoc.to_string(doc))
		return code
	}
	for side in domain.Duo_Side {
		fmt.printfln("%s    %s, %s (%.2f m tall)", presenters.DUO_SIDE_NAMES[side], filepath.base(models[side]), session.takes[side].clip.name, pair.sides[side].body.profile.height * pair.sides[side].body.meters)
	}
	fmt.printfln("%d hands on the other%s", len(pair.touches), len(pair.touches) > 0 ? ":" : "")
	fmt.print(presenters.pair_touches_text(pair))
	if fix {
		fmt.println(len(mended.before) > 0 ? "before:" : "nothing to mend")
		for f in mended.before {
			fmt.printfln("       %s", presenters.pair_finding_text(f, pair.fps))
		}
		if len(mended.before) > 0 {
			for side in domain.Duo_Side {
				if !mended.changed {
					break
				}
				fmt.printfln("%s's body goes %s from where it was at most, its feet %.1f mm", presenters.DUO_SIDE_NAMES[side], presenters.distance_text(mended.moved[side]), mended.feet[side])
				for f in mended.worse[side] {
					fmt.printfln("       new %s%s", f.severity == .Fault ? "fault: " : "warning: ", presenters.anim_finding_text(f, pair.fps))
				}
			}
			fmt.println(len(found) > 0 ? "left as it is:" : "nothing left")
		}
	}
	for f in found {
		fmt.printfln("%s   %s", fix ? "    " : "FAIL", presenters.pair_finding_text(f, pair.fps))
	}
	for n in notes {
		fmt.printfln("note: %s", n)
	}
	for f in written {
		fmt.printfln("wrote %s", f)
	}
	fmt.printfln("%d faults%s", len(found), fix ? fmt.tprintf(", %d before", len(mended.before)) : "")
	return code
}
