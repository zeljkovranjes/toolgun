package presenters

import "core:fmt"
import "core:strings"

import "../domain"
import "../usecases"

// A converted clip's quality as a row of graded cells (the GUI colours them,
// the CLI prints them), what the finish did, and a batch as text or JSON.

Grade :: enum u8 {
	Good,
	Fair,
	Poor,
}

GRADE_WORDS := [Grade]string {
	.Good = "good",
	.Fair = "fair",
	.Poor = "poor",
}

Quality_Measure :: enum u8 {
	Slide,
	Below,
	Self,
	Jumps,
	Length,
	Seam,
}

QUALITY_HEADINGS := [Quality_Measure]string {
	.Slide  = "Foot slide",
	.Below  = "Ground",
	.Self   = "Self-penetration",
	.Jumps  = "Joint jumps",
	.Length = "Bone length",
	.Seam   = "Loop seam",
}

// A measure's text, its short form for a table cell, and its grade.
// The table's column headings.
QUALITY_SHORT_HEADINGS := [Quality_Measure]string {
	.Slide  = "Slide",
	.Below  = "Ground",
	.Self   = "Self",
	.Jumps  = "Pops",
	.Length = "Bones",
	.Seam   = "Seam",
}

Quality_Cell :: struct {
	text:  string,
	short: string,
	grade: Grade,
}

// The limits a measure is good under, then fair under; poor above.
@(private = "file")
grade :: proc(value, good, fair: f32) -> Grade {
	return value <= good ? .Good : (value <= fair ? .Fair : .Poor)
}

// Each measure of a finished clip as text and grade: foot slide (mm per
// contact, mean and worst), depth below the ground, frames with a limb in the
// body or another limb in the final check, the largest joint jump, the worst
// bone stretch, and the loop seam (or "no loop").
quality_cells :: proc(q: domain.Clip_Quality) -> (cells: [Quality_Measure]Quality_Cell) {
	if q.contacts > 0 {
		cells[.Slide] = {fmt.tprintf("%.1f mm (worst %.1f, %d contacts)", q.slide, q.slide_worst, q.contacts), fmt.tprintf("%.1f mm", q.slide), grade(q.slide_worst, 5, 20)}
	} else {
		cells[.Slide] = {"no planted foot", "-", .Good}
	}
	if q.below_frames > 0 {
		cells[.Below] = {fmt.tprintf("%.1f mm below on %d frames", q.below, q.below_frames), fmt.tprintf("-%.1f mm", q.below), grade(q.below, 2, 10)}
	} else {
		cells[.Below] = {"on or above", "0 mm", .Good}
	}
	self := max(q.limb_body, q.limb_limb)
	if q.checked > 0 {
		cells[.Self] = {fmt.tprintf("%d of %d frames (body %d, limbs %d)", self, q.checked, q.limb_body, q.limb_limb), fmt.tprintf("%d fr", self), self == 0 ? .Good : (f32(self) <= 0.05 * f32(q.checked) ? .Fair : .Poor)}
	} else {
		cells[.Self] = {"not checked", "-", .Fair}
	}
	cells[.Jumps] = {fmt.tprintf("%.1f° (%s), %d frames over", q.jump, q.jump_bone != "" ? q.jump_bone : "-", q.jump_frames), fmt.tprintf("%.1f°", q.jump), grade(q.jump, 5, 10)}
	cells[.Length] = {fmt.tprintf("%.2f%% (%s)", q.length_error * 100, q.length_bone != "" ? q.length_bone : "-"), fmt.tprintf("%.1f%%", q.length_error * 100), grade(q.length_error, 0.01, 0.05)}
	if q.looping {
		cells[.Seam] = {fmt.tprintf("%.2f°, %.1f mm", q.seam_degrees, q.seam), fmt.tprintf("%.1f°", q.seam_degrees), grade(q.seam_degrees, 1, 5)}
	} else {
		cells[.Seam] = {"no loop", "-", .Good}
	}
	return
}

// The worst grade of a clip's measures.
quality_grade :: proc(q: domain.Clip_Quality) -> Grade {
	worst := Grade.Good
	for cell in quality_cells(q) {
		worst = max(worst, cell.grade)
	}
	return worst
}

ROOT_MOTION_WORDS := [domain.Root_Motion]string {
	.Auto     = "auto",
	.Keep     = "kept",
	.In_Place = "in place",
	.Extract  = "extracted",
}

// "walk N, 1.42 m/s" or "turn left 90°".
motion_text :: proc(m: domain.Motion_Summary) -> string {
	switch m.kind {
	case .Other, .Idle, .Jump:
		return fmt.tprintf("%s, %.2f m/s", domain.MOTION_NAMES[m.kind], m.speed)
	case .Turn:
		return fmt.tprintf("turn %s %.0f°", m.turn > 0 ? "left" : "right", abs(m.turn))
	case .Walk, .Run, .Sprint:
		return fmt.tprintf("%s %s, %.2f m/s", domain.MOTION_NAMES[m.kind], m.direction, m.speed)
	}
	return ""
}

// What the finish did: "120 → 60 frames at 30 fps, 2× faster, reversed;
// root motion extracted (turn too), looped (seam 3.1° → 0.0°), lifted 4.2 mm".
finish_text :: proc(r: domain.Finish_Report, unit_mm: f32) -> string {
	b := strings.builder_make(context.temp_allocator)
	if r.frames != r.frames_in || r.fps != r.fps_in {
		fmt.sbprintf(&b, "%d → %d frames at %g fps", r.frames_in, r.frames, r.fps)
	} else {
		fmt.sbprintf(&b, "%d frames at %g fps", r.frames, r.fps)
	}
	if r.speed != 1 && r.speed > 0 {
		fmt.sbprintf(&b, ", %g× speed", r.speed)
	}
	if r.reversed {
		strings.write_string(&b, ", reversed")
	}
	fmt.sbprintf(&b, "; root motion %s", ROOT_MOTION_WORDS[r.root_motion])
	if r.extract_turn {
		strings.write_string(&b, " (turn too)")
	}
	if r.travel > 0 {
		fmt.sbprintf(&b, ", travels %.0f mm", r.travel * unit_mm)
	}
	switch {
	case r.looping:
		fmt.sbprintf(&b, ", looped (seam %.1f° → %.1f°)", r.seam_degrees_before, r.seam_degrees)
	case r.loopable:
		strings.write_string(&b, ", loopable, not looped")
	case:
		fmt.sbprintf(&b, ", not a loop (ends %.0f° apart)", r.seam_degrees_before)
	}
	if r.ground_shift != 0 {
		fmt.sbprintf(&b, ", %s %.1f mm to the ground", r.ground_shift > 0 ? "lifted" : "lowered", abs(r.ground_shift) * unit_mm)
	}
	return strings.to_string(b)
}

// "keys 18% (2400 of 13200), DMX 812.4 KB → 160.2 KB", or the DMX size alone.
keys_text :: proc(c: usecases.Converted_Clip, out: usecases.Output_Clip) -> string {
	if c.keys_total > 0 {
		return fmt.tprintf("keys %.0f%% (%d of %d), DMX %s → %s", 100 * f32(c.keys_kept) / f32(c.keys_total), c.keys_kept, c.keys_total, size_text(out.full_bytes), size_text(out.bytes))
	}
	return fmt.tprintf("DMX %s", size_text(out.bytes))
}

size_text :: proc(bytes: int) -> string {
	switch {
	case bytes >= 1 << 20:
		return fmt.tprintf("%.1f MB", f64(bytes) / (1 << 20))
	case bytes >= 1 << 10:
		return fmt.tprintf("%.1f KB", f64(bytes) / (1 << 10))
	}
	return fmt.tprintf("%d B", bytes)
}

// "12 clips from 5 files in 3.21 s; 1 file failed".
batch_summary :: proc(r: usecases.Batch_Result) -> string {
	b := strings.builder_make(context.temp_allocator)
	grades: [Grade]int
	for item in r.items {
		for c in item.result.converted {
			if c.finished {
				grades[quality_grade(c.quality)] += 1
			}
		}
	}
	files := 0
	for item, i in r.items {
		files += i == 0 || item.source != r.items[i - 1].source ? 1 : 0
	}
	fmt.sbprintf(&b, "%s from %s in %.2f s", plural(r.clips, "clip", "clips"), plural(files, "file", "files"), r.seconds)
	if r.failed > 0 {
		fmt.sbprintf(&b, "; %s failed", plural(r.failed, "file", "files"))
	}
	fmt.sbprintf(&b, "; quality %d good, %d fair, %d poor", grades[.Good], grades[.Fair], grades[.Poor])
	return strings.to_string(b)
}

// The batch as JSON: the model, the graph, and each source with its error
// or its clips, each with its finish, motion, keys and quality.
batch_json :: proc(r: usecases.Batch_Result) -> string {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "{{\n  \"vmdl\": %q,\n  \"clips\": %d,\n  \"failed\": %d,\n  \"seconds\": %.3f,\n", r.vmdl, r.clips, r.failed, r.seconds)
	if r.graph.path != "" {
		fmt.sbprintf(&b, "  \"graph\": {{\"path\": %q, \"skeleton\": %q, \"parameter\": %q, \"clips\": [", r.graph.path, r.graph.skeleton, r.graph.parameter)
		for p, i in r.graph.picks {
			fmt.sbprintf(&b, "%s{{\"name\": %q, \"kind\": %q, \"speed\": %.1f, \"anim\": %q}}", i > 0 ? ", " : "", p.name, domain.MOTION_NAMES[p.kind], p.speed, p.anim)
		}
		strings.write_string(&b, "]},\n")
	} else if r.graph_error != "" {
		fmt.sbprintf(&b, "  \"graph_error\": %q,\n", r.graph_error)
	}
	strings.write_string(&b, "  \"sources\": [\n")
	for item, i in r.items {
		fmt.sbprintf(&b, "    {{\"source\": %q, \"seconds\": %.3f", item.source, item.seconds)
		if item.error != "" {
			fmt.sbprintf(&b, ", \"error\": %q}}", item.error)
		} else {
			strings.write_string(&b, ", \"clips\": [\n")
			written := item.result.written.clips
			for c, k in item.result.converted {
				out := k < len(written) ? written[k] : usecases.Output_Clip{}
				q := c.quality
				f := c.finish
				fmt.sbprintf(&b, "      {{\"name\": %q, \"from\": %q, \"frames\": %d, \"fps\": %g, \"retarget_ms\": %.2f, \"looping\": %v, \"extracted\": %q, \"footsteps\": %d, \"bytes\": %d, \"full_bytes\": %d, \"keys_kept\": %d, \"keys_total\": %d", out.name, c.name, out.frames, out.fps, c.seconds * 1000, out.looping, out.extracted, out.footsteps, out.bytes, out.full_bytes, c.keys_kept, c.keys_total)
				if c.finished {
					fmt.sbprintf(&b, ",\n        \"motion\": {{\"kind\": %q, \"direction\": %q, \"speed\": %.3f, \"turn\": %.1f}}", domain.MOTION_NAMES[c.motion.kind], c.motion.direction, c.motion.speed, c.motion.turn)
					fmt.sbprintf(&b, ",\n        \"finish\": {{\"frames_in\": %d, \"fps_in\": %g, \"root_motion\": %q, \"extract_turn\": %v, \"travel_mm\": %.1f, \"ground_shift_mm\": %.2f, \"loopable\": %v, \"seam_degrees_before\": %.2f, \"seam_degrees\": %.3f}}", f.frames_in, f.fps_in, ROOT_MOTION_WORDS[f.root_motion], f.extract_turn, f.travel * q.unit_mm, f.ground_shift * q.unit_mm, f.loopable, f.seam_degrees_before, f.seam_degrees)
					fmt.sbprintf(&b, ",\n        \"quality\": {{\"grade\": %q, \"contacts\": %d, \"slide_mm\": %.2f, \"slide_worst_mm\": %.2f, \"below_mm\": %.2f, \"below_frames\": %d, \"limb_body_frames\": %d, \"limb_limb_frames\": %d, \"ground_frames\": %d, \"checked_frames\": %d, \"jump_degrees\": %.2f, \"jump_bone\": %q, \"jump_frames\": %d, \"length_error\": %.5f, \"length_bone\": %q, \"seam_degrees\": %.3f, \"seam_mm\": %.2f}}", GRADE_WORDS[quality_grade(q)], q.contacts, q.slide, q.slide_worst, q.below, q.below_frames, q.limb_body, q.limb_limb, q.ground_frames, q.checked, q.jump, q.jump_bone, q.jump_frames, q.length_error, q.length_bone, q.seam_degrees, q.seam)
				}
				fmt.sbprintf(&b, "}}%s\n", k + 1 < len(item.result.converted) ? "," : "")
			}
			strings.write_string(&b, "    ]}")
		}
		fmt.sbprintf(&b, "%s\n", i + 1 < len(r.items) ? "," : "")
	}
	strings.write_string(&b, "  ]\n}\n")
	return strings.to_string(b)
}
