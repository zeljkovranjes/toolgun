package main

import "core:fmt"
import "core:slice"
import "core:strconv"
import "core:strings"

import "../domain"
import "../presenters"
import "../usecases"

// retarget convert's sources (files, folders, globs), its clip edits (trims,
// several cuts, splits), its finish (speed, frame rate, root motion, loop,
// ground, keys, names, starter graph) and its report, text or JSON.

// The flags these add to retarget convert.
CONVERT_FINISH_FLAGS :: [?]string{"trim", "cut", "split", "speed", "fps", "root-motion", "loop", "loop-blend", "ground", "reduce", "names", "report"}
CONVERT_FINISH_SWITCHES :: [?]string{"reverse", "graph"}

// The finish and naming the flags ask for, on the defaults.
@(private)
parse_finish :: proc(parsed: Arguments) -> (finish: domain.Finish_Options, naming: usecases.Clip_Naming, error: string) {
	finish = domain.DEFAULT_FINISH
	number :: proc(parsed: Arguments, flag: string, least: f32, value: ^f32) -> string {
		if text, has := parsed.flags[flag]; has {
			x, ok := strconv.parse_f32(text)
			if !ok || x < least {
				return fmt.tprintf("--%s takes a number of at least %g", flag, least)
			}
			value^ = x
		}
		return ""
	}
	if error = number(parsed, "speed", 0.01, &finish.speed); error != "" {
		return
	}
	if error = number(parsed, "fps", 1, &finish.fps); error != "" {
		return
	}
	if error = number(parsed, "loop-blend", 0, &finish.loop_blend); error != "" {
		return
	}
	_, finish.reverse = parsed.flags["reverse"]
	if value, has := parsed.flags["root-motion"]; has {
		switch value {
		case "auto":
			finish.root_motion = .Auto
		case "keep":
			finish.root_motion = .Keep
		case "in-place":
			finish.root_motion = .In_Place
		case "extract":
			finish.root_motion = .Extract
		case:
			return {}, {}, "--root-motion takes auto, keep, in-place or extract"
		}
	}
	if value, has := parsed.flags["loop"]; has {
		switch value {
		case "auto":
			finish.loop = .Auto
		case "on":
			finish.loop = .On
		case "off":
			finish.loop = .Off
		case:
			return {}, {}, "--loop takes auto, on or off"
		}
	}
	if value, has := parsed.flags["ground"]; has {
		switch value {
		case "on":
			finish.ground, finish.ground_own = true, true
		case "off":
			finish.ground = false
		case:
			return {}, {}, "--ground takes on or off"
		}
	}
	if value, has := parsed.flags["reduce"]; has {
		finish.reduce = true
		if value != "on" {
			degrees, _, distance := strings.partition(value, ",")
			d, d_ok := strconv.parse_f32(degrees)
			m, m_ok := strconv.parse_f32(distance)
			if !d_ok || !m_ok || d < 0 || m < 0 {
				return {}, {}, "--reduce takes on, or DEGREES,SHARE (a turn in degrees and a share of the height, as 0.1,0.0002)"
			}
			finish.reduce_degrees, finish.reduce_distance = d, m
		}
	}
	if value, has := parsed.flags["names"]; has {
		switch value {
		case "source":
			naming = .Source
		case "motion":
			naming = .Motion
		case:
			return {}, {}, "--names takes source or motion"
		}
	}
	return
}

// Each positional as a source: FILE[:CLIP,...] for a file, or a folder or a
// glob for every animation file it gives. Trims and cuts (and split pieces,
// cut from the clip as trimmed) go to the clips they name, or to a file's one
// clip when they name none.
@(private)
parse_sources :: proc(s: usecases.Services, parsed: Arguments, trims: []usecases.Clip_Trim) -> (sources: []usecases.Batch_Source, error: string) {
	pieces: []domain.Split_Piece
	if value, has := parsed.flags["split"]; has {
		if pieces, error = parse_split(value); error != "" {
			return
		}
	}
	list := make([dynamic]usecases.Batch_Source, context.temp_allocator)
	for positional in parsed.positional {
		file, clip_list := split_clip(positional)
		paths: []string
		if s.files.kind(s.files.absolute_path(file, context.temp_allocator)) == .File {
			paths = {file}
		} else {
			if clip_list != "" {
				return nil, fmt.tprintf("%s: clips are named on a file, not a folder or glob", positional)
			}
			if paths, error = usecases.retarget_expand_sources(s, {file}, context.temp_allocator); error != "" {
				return
			}
		}
		names := clip_list != "" ? strings.split(clip_list, ",", context.temp_allocator) : nil
		for path in paths {
			append(&list, usecases.Batch_Source{path = path, clips = source_clips(names, trims, pieces)})
		}
	}
	return list[:], ""
}

// The clips asked of one file: those named (or its one clip, "", when trims,
// cuts or a split ask for edits, else none for all of them), each with the
// trims and cuts for it, then cut into the split's pieces.
@(private = "file")
source_clips :: proc(names: []string, trims: []usecases.Clip_Trim, pieces: []domain.Split_Piece) -> []usecases.Append_Clip {
	wanted := names
	if len(wanted) == 0 {
		if len(trims) == 0 && len(pieces) == 0 {
			return nil
		}
		wanted = {""}
	}
	out := make([dynamic]usecases.Append_Clip, context.temp_allocator)
	for name in wanted {
		edits := make([dynamic]domain.Frame_Range, context.temp_allocator)
		for t in trims {
			if t.clip == "" || strings.equal_fold(t.clip, name) {
				append(&edits, t.range)
			}
		}
		if len(pieces) == 0 {
			append(&out, usecases.Append_Clip{clip = name, trims = edits[:]})
			continue
		}
		for p in pieces {
			piece := make([]domain.Frame_Range, len(edits) + 1, context.temp_allocator)
			copy(piece, edits[:])
			piece[len(edits)] = {first = p.first, last = p.last}
			append(&out, usecases.Append_Clip{clip = name, as_name = p.name, trims = piece})
		}
	}
	return out[:]
}

// --split FIRST-LAST:NAME,...
@(private = "file")
parse_split :: proc(value: string) -> (pieces: []domain.Split_Piece, error: string) {
	items := strings.split(value, ",", context.temp_allocator)
	pieces = make([]domain.Split_Piece, len(items), context.temp_allocator)
	for item, i in items {
		range, colon, name := strings.partition(item, ":")
		first_text, dash, last_text := strings.partition(range, "-")
		first, first_ok := strconv.parse_int(strings.trim_space(first_text))
		last, last_ok := strconv.parse_int(strings.trim_space(last_text))
		name = strings.trim_space(name)
		if colon == "" || dash == "" || !first_ok || !last_ok || first < 0 || last < first || name == "" {
			return nil, fmt.tprintf("--split takes FIRST-LAST:NAME,..., as 0-120:Walk_N,121-200:Turn_L; not %s", item)
		}
		pieces[i] = {first = first, last = last, name = domain.sanitize_clip_name(name, context.temp_allocator)}
	}
	return pieces, ""
}

// The trims as given, then each clip's cuts in the order that keeps every
// cut on the frames it names (domain.ordered_cuts).
@(private)
order_cuts :: proc(list: []usecases.Clip_Trim) -> []usecases.Clip_Trim {
	out := make([dynamic]usecases.Clip_Trim, 0, len(list), context.temp_allocator)
	clips := make([dynamic]string, context.temp_allocator)
	for t in list {
		if !t.range.cut {
			append(&out, t)
		} else if !slice.contains(clips[:], t.clip) {
			append(&clips, t.clip)
		}
	}
	for clip in clips {
		ranges := make([dynamic]domain.Frame_Range, context.temp_allocator)
		for t in list {
			if t.range.cut && t.clip == clip {
				append(&ranges, t.range)
			}
		}
		for r in domain.ordered_cuts(ranges[:], context.temp_allocator) {
			append(&out, usecases.Clip_Trim{clip = clip, range = r})
		}
	}
	return out[:]
}

// Each source's clips with their finish, motion, keys and quality, the
// graph, and the summary; or all of it as JSON.
@(private)
print_batch :: proc(result: usecases.Batch_Result, json: bool) {
	if json {
		fmt.print(presenters.batch_json(result))
		return
	}
	for item in result.items {
		fmt.printfln("source   %s", item.source)
		if item.error != "" {
			fmt.printfln("  failed: %s", item.error)
			continue
		}
		written := item.result.written.clips
		for c, k in item.result.converted {
			out := k < len(written) ? written[k] : usecases.Output_Clip{}
			fmt.printfln("  clip   %s ← %s, retargeted in %.1f ms%s", out.name, c.name, c.seconds * 1000, c.shared ? " (shared with the clip before)" : "")
			if !c.finished {
				continue
			}
			fmt.printfln("         %s; %s", presenters.motion_text(c.motion), presenters.finish_text(c.finish, c.quality.unit_mm))
			fmt.printfln("         %s", presenters.keys_text(c, out))
			cells := presenters.quality_cells(c.quality)
			for cell, measure in cells {
				fmt.printfln("         %-17s %-5s %s", presenters.QUALITY_HEADINGS[measure], presenters.GRADE_WORDS[cell.grade], cell.text)
			}
		}
	}
	if result.graph.path != "" {
		fmt.printfln("graph    %s (%s blends %s)", result.graph.path, result.graph.parameter, graph_picks(result.graph))
		for f in result.graph.files {
			fmt.printfln("  wrote  %s", f.path)
		}
	} else if result.graph_error != "" {
		fmt.printfln("graph    not written: %s", result.graph_error)
	}
	fmt.printfln("batch    %s", presenters.batch_summary(result))
}

@(private = "file")
graph_picks :: proc(g: usecases.Starter_Graph) -> string {
	parts := make([]string, len(g.picks), context.temp_allocator)
	for p, i in g.picks {
		parts[i] = fmt.tprintf("%s at %.0f", p.name, p.speed)
	}
	return strings.join(parts, ", ", context.temp_allocator)
}
