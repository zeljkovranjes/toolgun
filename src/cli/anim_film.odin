package main

import "base:runtime"
import "core:fmt"
import "core:strconv"
import "core:strings"

import "../domain"
import "../jsondoc"
import "../presenters"
import "../usecases"

@(private = "file")
FILM_VIEWS := [usecases.Film_View]string {
	.Front   = "front",
	.Side    = "side",
	.Top     = "top",
	.Quarter = "quarter",
}

@(private = "file")
FILM_OUTPUTS := [usecases.Film_Output]string {
	.Mp4   = "mp4",
	.Sheet = "sheet",
	.Gif   = "gif",
}

// The fewest and most pixels a side of a film may have.
@(private = "file")
FILM_SIDE := [2]int{120, 3840}

// toolgun anim film MODEL [CLIPS...] [--clips A,B] --to DIR [--views LIST]
// [--slow N] [--max-mb N] [--only LIST] [--size WxH] [--marks] [--json]
// [--contract FILE] [--engine DIR]: makes films of a model's clips.
anim_film_command :: proc(s: usecases.Services, args: []string) -> int {
	parsed, parse_error, ok := parse_arguments(args, {"clips", "to", "views", "slow", "max-mb", "only", "size", "contract", "engine"}, max(int), {"marks", "json"})
	if !ok {
		return usage_error(parse_error)
	}
	if len(parsed.positional) == 0 || parsed.flags["to"] == "" {
		return usage_error("anim film needs a MODEL and --to DIR, and may take files or folders with more clips")
	}
	request := usecases.Film_Request {
		to        = strings.clone(parsed.flags["to"]),
		outputs   = {.Mp4, .Sheet, .Gif},
		width     = 1280,
		height    = 720,
		slow      = 4,
		most      = 20_000_000,
	}
	if _, marks := parsed.flags["marks"]; marks {
		request.say = proc(f: domain.Anim_Finding, fps: f32, allocator: runtime.Allocator) -> string {
			return presenters.anim_finding_text(f, fps, allocator)
		}
	}
	views := make([dynamic]usecases.Film_View)
	names, has_views := parsed.flags["views"]
	for name in strings.split(has_views ? names : "front,side", ",") {
		known := false
		for word, view in FILM_VIEWS {
			if word == strings.trim_space(name) {
				append(&views, view)
				known = true
			}
		}
		if !known {
			return usage_error("--views takes front, side, top and quarter")
		}
	}
	request.views = views[:]
	// All it can make without a word; what was named it has to.
	list, named := parsed.flags["only"]
	if named {
		request.outputs = {}
		for name in strings.split(list, ",") {
			known := false
			for word, output in FILM_OUTPUTS {
				if word == strings.trim_space(name) {
					request.outputs += {output}
					known = true
				}
			}
			if !known {
				return usage_error("--only takes mp4, sheet and gif")
			}
		}
	}
	if text, has := parsed.flags["slow"]; has {
		request.slow, ok = strconv.parse_f32(text)
		if !ok || !(request.slow >= 1 && request.slow <= 100) {
			return usage_error("--slow takes 1 to 100: how many times slower the second part plays")
		}
	}
	if text, has := parsed.flags["max-mb"]; has {
		most, valid := strconv.parse_f64(text)
		if !valid || !(most > 0 && most <= 1000) {
			return usage_error("--max-mb takes megabytes, up to 1000")
		}
		request.most = int(most * 1_000_000)
	}
	if text, has := parsed.flags["size"]; has {
		width, _, height := strings.partition(text, "x")
		wide, tall: bool
		request.width, wide = strconv.parse_int(width, 10)
		request.height, tall = strconv.parse_int(height, 10)
		for side in ([2]int{request.width, request.height}) {
			if !wide || !tall || side < FILM_SIDE[0] || side > FILM_SIDE[1] || side % 2 != 0 {
				return usage_error(fmt.tprintf("--size takes WxH, even numbers from %d to %d", FILM_SIDE[0], FILM_SIDE[1]))
			}
		}
	}
	contract := strings.clone(parsed.flags["contract"])
	a := anim_arguments(s, parsed)
	session, open_error := usecases.anim_open(s, a.files[0], a.files[1:], contract, a.engine, images = true)
	if open_error != "" {
		return failure(open_error)
	}
	wanted, chosen_error := usecases.anim_chosen(session, a.only)
	if chosen_error != "" {
		return failure(chosen_error)
	}
	if len(wanted) == 0 {
		return anim_none_read(a, session, {}, "film")
	}
	film, film_error := usecases.film_open(s, &session, request)
	if film_error != "" {
		return failure(film_error)
	}
	defer usecases.film_close(film)
	notes := make([dynamic]string)
	if .Mp4 in request.outputs && film.ffmpeg == "" {
		append(&notes, "no mp4 was made: it needs ffmpeg. Run toolgun mocap ffmpeg, or put ffmpeg on the PATH")
	}
	files: jsondoc.Array
	failed := false
	for index in wanted {
		name := session.source.clips[index].name
		made, said, all := usecases.film_clip(s, film, index)
		append(&notes, ..said)
		failed ||= !all
		for output in request.outputs {
			there := !named
			for f in made {
				there ||= f.output == output
			}
			failed ||= !there
		}
		for f in made {
			if !a.json {
				fmt.printfln("%-5s %s  %dx%d, %d %s, %.1f MB%s", FILM_OUTPUTS[f.output], f.path, f.width, f.height, f.frames, f.output == .Sheet ? "stills" : "frames", f64(f.bytes) / 1_000_000, f.given != "" ? fmt.tprintf(" (to be small: %s)", f.given) : "")
				continue
			}
			about: jsondoc.Object
			jsondoc.set(&about, "clip", name)
			if file := usecases.anim_clip_file(session, index); file != "" {
				jsondoc.set(&about, "file", file)
			}
			jsondoc.set(&about, "kind", FILM_OUTPUTS[f.output])
			jsondoc.set(&about, "path", f.path)
			jsondoc.set(&about, "width", jsondoc.Number(fmt.tprint(f.width)))
			jsondoc.set(&about, "height", jsondoc.Number(fmt.tprint(f.height)))
			jsondoc.set(&about, "frames", jsondoc.Number(fmt.tprint(f.frames)))
			jsondoc.set(&about, "seconds", jsondoc.Number(fmt.tprintf("%.2f", f.seconds)))
			jsondoc.set(&about, "bytes", jsondoc.Number(fmt.tprint(f.bytes)))
			jsondoc.set(&about, "given_up", f.given)
			append(&files, about)
		}
	}
	if a.json {
		doc: jsondoc.Object
		jsondoc.set(&doc, "model", a.files[0])
		jsondoc.set(&doc, "files", files)
		jsondoc.set(&doc, "notes", anim_notes_json({session.notes, notes[:], nil}))
		fmt.println(jsondoc.to_string(doc))
	} else {
		anim_notes_print({session.notes, notes[:], nil})
	}
	return failed ? EXIT_FAILURE : EXIT_OK
}
