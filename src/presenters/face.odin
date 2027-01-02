package presenters

import "core:fmt"
import "core:strings"

import "../domain"
import "../usecases"

// A length in model units in millimetres, as all lengths of this tool are.
face_length_text :: proc(units, unit_meters: f32, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("%.1f mm", units * unit_meters * 1000, allocator = allocator)
}

// One row per transferred shape: its name, how far it moves the target at
// most, and what is wrong with it.
face_shape_rows :: proc(target: usecases.Face_File, result: usecases.Face_Result, allocator := context.temp_allocator) -> [][]string {
	context.allocator = allocator
	rows := make([dynamic][]string)
	append(&rows, row("shape", "moves", "check"))
	for sh in result.transfer.shapes {
		words := domain.face_quality_words(sh.quality)
		append(&rows, row(sh.name, face_length_text(sh.largest, target.unit_meters), words == "" ? "ok" : words))
	}
	return rows[:]
}

// One row per marker: where it is on each head, or how it was not found.
face_marker_rows :: proc(transfer: domain.Face_Transfer, allocator := context.temp_allocator) -> [][]string {
	context.allocator = allocator
	rows := make([dynamic][]string)
	append(&rows, row("marker", "source", "target"))
	place :: proc(m: domain.Face_Marker) -> string {
		if !m.found {
			return "not found"
		}
		return fmt.aprintf("%.2f %.2f %.2f%s", m.position.x, m.position.y, m.position.z, m.manual ? " (by hand)" : "")
	}
	for l in domain.Face_Landmark {
		append(&rows, row(domain.FACE_LANDMARK_NAMES[l], place(transfer.source_markers[l]), place(transfer.target_markers[l])))
	}
	return rows[:]
}

// The viseme frames written, one line each: the frame and its morphs.
face_viseme_lines :: proc(result: usecases.Face_Result, allocator := context.temp_allocator) -> []string {
	context.allocator = allocator
	lines := make([dynamic]string)
	for v in result.visemes {
		parts := make([dynamic]string, context.temp_allocator)
		for w in v.weights {
			append(&parts, fmt.aprintf("%s %.2f", w.shape, w.weight))
		}
		append(&lines, fmt.aprintf("%s: %s", v.name, len(parts) == 0 ? "rest" : strings.join(parts[:], ", ")))
	}
	return lines[:]
}

// The parts a head was split into, in the CLI's words.
face_part_lines :: proc(head: domain.Face_Head, allocator := context.temp_allocator) -> []string {
	context.allocator = allocator
	lines := make([dynamic]string)
	for c in head.components {
		if c.part == .Other {
			continue
		}
		name := c.name
		if c.material != "" && c.material != c.name {
			name = fmt.aprintf("%s (%s)", c.name, c.material)
		}
		append(&lines, fmt.aprintf("%s: %s, %d triangles%s", domain.FACE_PART_NAMES[c.part], name, c.triangles, c.by_name ? "" : ", by its place"))
	}
	return lines[:]
}

// What `toolgun face transfer` is run with, for the window's command line.
Face_Command :: struct {
	source, target, to: string,
	// A marker file holding markers placed by hand ("" for none).
	markers:            string,
	source_front:       domain.Face_Front,
	target_front:       domain.Face_Front,
}

face_command :: proc(c: Face_Command, allocator := context.temp_allocator) -> string {
	context.allocator = allocator
	b := strings.builder_make()
	fmt.sbprintf(&b, "toolgun face transfer %s %s", shell_word(c.source != "" ? c.source : "SOURCE"), shell_word(c.target != "" ? c.target : "TARGET"))
	fmt.sbprintf(&b, " --to %s", shell_word(c.to != "" ? c.to : "NEW.vmdl"))
	if c.markers != "" {
		fmt.sbprintf(&b, " --markers %s", shell_word(c.markers))
	}
	if c.source_front != .Auto {
		fmt.sbprintf(&b, " --source-front %s", domain.FACE_FRONT_NAMES[c.source_front])
	}
	if c.target_front != .Auto {
		fmt.sbprintf(&b, " --target-front %s", domain.FACE_FRONT_NAMES[c.target_front])
	}
	return strings.to_string(b)
}
