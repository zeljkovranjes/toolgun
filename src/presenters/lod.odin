package presenters

import "core:fmt"
import "core:math"
import "core:strings"

import "../domain"
import "../jsondoc"
import "../usecases"

// LODs and collision in the words the CLI and the window share.

// The screen a switch distance is given for: 1920 pixels wide through
// s&box's default 60 degree field of view.
LOD_SCREEN_WIDTH :: 1920
LOD_SCREEN_FOV :: 60

// How far from the camera a threshold switches its level in, in metres:
// ModelDoc switches once one pixel covers threshold/50 inches.
lod_switch_meters :: proc(threshold: f32) -> f32 {
	tan_half := math.tan(f32(LOD_SCREEN_FOV) * .5 * math.RAD_PER_DEG)
	inches := threshold / 50 * LOD_SCREEN_WIDTH / (2 * tan_half)
	return inches * domain.INCH_METERS
}

// A length in model units in metres, as all lengths of this tool are.
lod_length_text :: proc(units, unit_meters: f32, allocator := context.temp_allocator) -> string {
	m := units * unit_meters
	switch {
	case m >= 1:
		return fmt.aprintf("%.2f m", m, allocator = allocator)
	case m >= 0.01:
		return fmt.aprintf("%.3f m", m, allocator = allocator)
	}
	return fmt.aprintf("%.5f m", m, allocator = allocator)
}

lod_count_text :: proc(n: int, allocator := context.temp_allocator) -> string {
	switch {
	case n >= 1_000_000:
		return fmt.aprintf("%.2fM", f64(n) / 1e6, allocator = allocator)
	case n >= 10_000:
		return fmt.aprintf("%.1fk", f64(n) / 1e3, allocator = allocator)
	}
	return fmt.aprintf("%d", n, allocator = allocator)
}

// Level, share, triangles, vertices, error, threshold and where it switches.
lod_level_rows :: proc(session: usecases.Lod_Session, result: usecases.Lod_Result, allocator := context.temp_allocator) -> [][]string {
	context.allocator = allocator
	rows := make([dynamic][]string)
	append(&rows, row("level", "share", "triangles", "vertices", "error", "threshold", "switches at"))
	append(&rows, row("LOD0", "100%", fmt.aprintf("%d", session.triangles), fmt.aprintf("%d", session.vertices), "", "0", "0 m"))
	for l, i in result.levels {
		share := session.triangles > 0 ? f32(l.triangles) / f32(session.triangles) : 0
		append(&rows, row(fmt.aprintf("LOD%d", i + 1), fmt.aprintf("%.0f%%%s", share * 100, l.limited ? " (error limit)" : ""), fmt.aprintf("%d", l.triangles), fmt.aprintf("%d", l.vertices), lod_length_text(l.error, session.unit_meters), fmt.aprintf("%g", l.threshold), fmt.aprintf("%.1f m", lod_switch_meters(l.threshold))))
	}
	return rows[:]
}

lod_shape_kind :: proc(k: domain.Collision_Kind) -> string {
	switch k {
	case .Hull:
		return "hull"
	case .Box:
		return "box"
	case .Sphere:
		return "sphere"
	case .Capsule:
		return "capsule"
	}
	return ""
}

// "7 hulls", "1 box": the shapes counted (they are all of one kind).
lod_shapes_text :: proc(shapes: []domain.Collision_Shape) -> string {
	if len(shapes) == 0 {
		return "no collision"
	}
	kind := lod_shape_kind(shapes[0].kind)
	many := shapes[0].kind == .Box ? "boxes" : strings.concatenate({kind, "s"}, context.temp_allocator)
	return plural(len(shapes), kind, many)
}

// Shape, size, surface and the material it was guessed from.
lod_shape_rows :: proc(session: usecases.Lod_Session, result: usecases.Lod_Result, allocator := context.temp_allocator) -> [][]string {
	context.allocator = allocator
	rows := make([dynamic][]string)
	append(&rows, row("shape", "size", "surface", "from material"))
	for s, i in result.shapes {
		size: string
		switch s.kind {
		case .Hull:
			size = fmt.aprintf("%d vertices", len(s.points))
		case .Box:
			d := s.dimensions
			size = fmt.aprintf("%s x %s x %s", lod_length_text(d.x, session.unit_meters), lod_length_text(d.y, session.unit_meters), lod_length_text(d.z, session.unit_meters))
		case .Sphere, .Capsule:
			size = fmt.aprintf("r %s", lod_length_text(s.radius, session.unit_meters))
		}
		material := ""
		if s.material >= 0 && s.material < len(session.source.materials) {
			material = session.source.materials[s.material].name
		}
		append(&rows, row(fmt.aprintf("%s %d", lod_shape_kind(s.kind), i + 1), size, s.surface, material))
	}
	return rows[:]
}

lod_json :: proc(session: usecases.Lod_Session, result: usecases.Lod_Result, written: usecases.Lod_Write_Result, total: f64, allocator := context.temp_allocator) -> string {
	context.allocator = allocator
	num :: proc(v: f64) -> jsondoc.Value {
		return jsondoc.Number(fmt.tprintf("%.6g", v))
	}
	root := make(jsondoc.Object)
	jsondoc.set(&root, "model", session.source.path)
	jsondoc.set(&root, "skinned", session.skinned)
	jsondoc.set(&root, "triangles", num(f64(session.triangles)))
	jsondoc.set(&root, "vertices", num(f64(session.vertices)))
	jsondoc.set(&root, "unit_meters", num(f64(session.unit_meters)))
	levels := make(jsondoc.Array)
	for l, i in result.levels {
		o := make(jsondoc.Object)
		jsondoc.set(&o, "level", num(f64(i + 1)))
		jsondoc.set(&o, "ratio", num(f64(l.ratio)))
		jsondoc.set(&o, "triangles", num(f64(l.triangles)))
		jsondoc.set(&o, "vertices", num(f64(l.vertices)))
		jsondoc.set(&o, "error", num(f64(l.error)))
		jsondoc.set(&o, "threshold", num(f64(l.threshold)))
		jsondoc.set(&o, "switch_meters", num(f64(lod_switch_meters(l.threshold))))
		jsondoc.set(&o, "limited", l.limited)
		append(&levels, o)
	}
	jsondoc.set(&root, "levels", levels)
	shapes := make(jsondoc.Array)
	for s in result.shapes {
		o := make(jsondoc.Object)
		jsondoc.set(&o, "kind", lod_shape_kind(s.kind))
		jsondoc.set(&o, "surface", s.surface)
		jsondoc.set(&o, "vertices", num(f64(len(s.points))))
		jsondoc.set(&o, "volume", num(f64(s.volume)))
		append(&shapes, o)
	}
	jsondoc.set(&root, "shapes", shapes)
	if m := result.measures; m.has_before || m.has_after {
		cm := f64(session.unit_meters) * 100
		o := make(jsondoc.Object)
		jsondoc.set(&o, "within_cm", num(m.within * cm))
		if m.has_before {
			jsondoc.set(&o, "before", collide_measure_json(m.before, m.within, cm))
		}
		if m.has_after {
			jsondoc.set(&o, "after", collide_measure_json(m.after, m.within, cm))
		}
		jsondoc.set(&o, "kept", num(f64(result.kept)))
		jsondoc.set(&root, "off", o)
	}
	files := make(jsondoc.Array)
	for f in written.files {
		append(&files, f.path)
	}
	jsondoc.set(&root, "files", files)
	jsondoc.set(&root, "written", written.written)
	jsondoc.set(&root, "replaced_levels", num(f64(written.replaced_levels)))
	jsondoc.set(&root, "replaced_shapes", num(f64(written.replaced_shapes)))
	jsondoc.set(&root, "replaced_joints", num(f64(written.replaced_joints)))
	notes := make(jsondoc.Array)
	for n in session.notes {
		append(&notes, n)
	}
	for n in result.notes {
		append(&notes, n)
	}
	for n in written.notes {
		append(&notes, n)
	}
	jsondoc.set(&root, "notes", notes)
	t := make(jsondoc.Object)
	jsondoc.set(&t, "open", num(session.open_seconds))
	jsondoc.set(&t, "lods", num(result.lod_seconds))
	jsondoc.set(&t, "collision", num(result.collision_seconds))
	jsondoc.set(&t, "write", num(written.seconds))
	jsondoc.set(&t, "total", num(total))
	jsondoc.set(&root, "seconds", t)
	return jsondoc.to_string(root, allocator)
}

// What a write took the place of in the model, "" for nothing.
lod_replaced_text :: proc(written: usecases.Lod_Write_Result, allocator := context.temp_allocator) -> string {
	parts := make([dynamic]string, context.temp_allocator)
	if n := written.replaced_levels; n > 0 {
		append(&parts, plural(n, "level of detail", "levels of detail"))
	}
	if n := written.replaced_shapes; n > 0 {
		append(&parts, plural(n, "collision shape", "collision shapes"))
	}
	if n := written.replaced_joints; n > 0 {
		append(&parts, plural(n, "joint", "joints"))
	}
	if len(parts) == 0 {
		return ""
	}
	last := pop(&parts)
	list := len(parts) > 0 ? fmt.tprintf("%s and %s", strings.join(parts[:], ", ", context.temp_allocator), last) : last
	return fmt.aprintf("%s %s the model had.", written.written ? "Replaced" : "Would replace", list, allocator = allocator)
}

// The CLI command that writes what the window would; empty fields are left
// to their defaults.
Lod_Command :: struct {
	model:         string,
	to:            string,
	levels:        []f32,
	thresholds:    []f32,
	max_error:     f32,
	pixel_error:   f32,
	no_lods:       bool,
	collision:     domain.Collision_Mode,
	// Written only when it differs from the model's default
	// (usecases.lod_default_collision).
	default_collision: domain.Collision_Mode,
	replace_ragdoll:   bool,
	hulls:         int,
	hull_vertices: int,
	resolution:    int,
	// Follow's tolerance in centimetres, 0 for the model's own by its size.
	within:        f32,
	surface:       string,
}

lod_command :: proc(c: Lod_Command, allocator := context.temp_allocator) -> string {
	context.allocator = allocator
	b := strings.builder_make()
	strings.write_string(&b, "toolgun lod ")
	strings.write_string(&b, shell_word(c.model != "" ? c.model : "MODEL"))
	if c.to != "" {
		fmt.sbprintf(&b, " --to %s", shell_word(c.to))
	}
	if c.no_lods {
		strings.write_string(&b, " --no-lods")
	}
	if len(c.levels) > 0 && !c.no_lods {
		parts := make([dynamic]string, context.temp_allocator)
		for r in c.levels {
			append(&parts, fmt.tprintf("%g", r))
		}
		fmt.sbprintf(&b, " --levels %s", strings.join(parts[:], ",", context.temp_allocator))
	}
	if len(c.thresholds) > 0 && !c.no_lods {
		parts := make([dynamic]string, context.temp_allocator)
		for t in c.thresholds {
			append(&parts, fmt.tprintf("%g", t))
		}
		fmt.sbprintf(&b, " --thresholds %s", strings.join(parts[:], ",", context.temp_allocator))
	}
	if c.max_error > 0 {
		fmt.sbprintf(&b, " --max-error %g", c.max_error)
	}
	if c.pixel_error > 0 && c.pixel_error != usecases.LOD_PIXEL_ERROR {
		fmt.sbprintf(&b, " --pixel-error %g", c.pixel_error)
	}
	if c.collision != c.default_collision {
		fmt.sbprintf(&b, " --collision %s", domain.COLLISION_MODE_NAMES[c.collision])
	}
	if c.collision == .Follow && c.within > 0 {
		fmt.sbprintf(&b, " --within %g", c.within)
	}
	if (c.collision == .Hulls || c.collision == .Follow) && c.hulls > 0 && c.hulls != domain.collision_defaults(c.collision).max_hulls {
		fmt.sbprintf(&b, " --hulls %d", c.hulls)
	}
	if c.collision == .Hulls {
		if c.resolution > 0 && c.resolution != domain.COLLISION_DEFAULTS.resolution {
			fmt.sbprintf(&b, " --resolution %d", c.resolution)
		}
	}
	if (c.collision == .Hulls || c.collision == .Hull) && c.hull_vertices > 0 && c.hull_vertices != domain.COLLISION_DEFAULTS.max_vertices {
		fmt.sbprintf(&b, " --hull-vertices %d", c.hull_vertices)
	}
	if c.surface != "" && c.collision != .None {
		fmt.sbprintf(&b, " --surface %s", shell_word(c.surface))
	}
	if c.replace_ragdoll && c.collision != .None {
		strings.write_string(&b, " --replace-ragdoll")
	}
	return strings.to_string(b)
}
