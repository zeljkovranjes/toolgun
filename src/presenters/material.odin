package presenters

import "core:fmt"
import "core:path/filepath"
import "core:strings"

import mat "../domain/material"
import "../usecases"

parse_material_target :: proc(text: string) -> (t: mat.Target, ok: bool) {
	for name, k in mat.TARGET_NAMES {
		if strings.equal_fold(text, name) {
			return k, true
		}
	}
	return .Auto, false
}

parse_material_size :: proc(text: string) -> (size: int, ok: bool) {
	switch strings.to_lower(text, context.temp_allocator) {
	case "original", "0", "full":
		return 0, true
	case "4k", "4096":
		return 4096, true
	case "2k", "2048":
		return 2048, true
	case "1k", "1024":
		return 1024, true
	case "512", "0.5k":
		return 512, true
	}
	return 0, false
}

parse_material_normal :: proc(text: string) -> (m: mat.Normal_Mode, ok: bool) {
	for name, k in mat.NORMAL_MODE_NAMES {
		if strings.equal_fold(text, name) {
			return k, true
		}
	}
	switch strings.to_lower(text, context.temp_allocator) {
	case "gl":
		return .OpenGL, true
	case "dx":
		return .DirectX, true
	}
	return .Auto, false
}

parse_material_blend :: proc(text: string) -> (b: mat.Blend, ok: bool) {
	switch strings.to_lower(text, context.temp_allocator) {
	case "opaque":
		return .Opaque, true
	case "mask", "alpha-test", "alphatest", "cutout":
		return .Mask, true
	case "translucent", "blend":
		return .Translucent, true
	case "additive":
		return .Additive, true
	}
	return .Opaque, false
}

// NAME:target=glass,size=1k,normal=flip,blend=mask.
parse_material_override :: proc(text: string) -> (o: mat.Override, error: string) {
	colon := strings.last_index_byte(text, ':')
	if colon <= 0 {
		return {}, fmt.tprintf("--set takes NAME:KEY=VALUE,..., not '%s'", text)
	}
	o.name = text[:colon]
	for pair in strings.split(text[colon + 1:], ",", context.temp_allocator) {
		key, _, value := strings.partition(strings.trim_space(pair), "=")
		switch key {
		case "target", "shader":
			t, ok := parse_material_target(value)
			if !ok {
				return {}, fmt.tprintf("unknown target '%s': choose auto, complex, simple, glass, unlit, terrain or decal", value)
			}
			o.target = t
		case "size":
			s, ok := parse_material_size(value)
			if !ok {
				return {}, fmt.tprintf("unknown size '%s': choose original, 4k, 2k, 1k or 512", value)
			}
			o.size = s
		case "normal":
			n, ok := parse_material_normal(value)
			if !ok {
				return {}, fmt.tprintf("unknown normal mode '%s': choose auto, opengl, directx, keep or flip", value)
			}
			o.normal = n
		case "blend", "alpha":
			b, ok := parse_material_blend(value)
			if !ok {
				return {}, fmt.tprintf("unknown blend '%s': choose opaque, mask, translucent or additive", value)
			}
			o.blend = b
		case:
			return {}, fmt.tprintf("--set knows target, size, normal and blend, not '%s'", key)
		}
	}
	return o, ""
}

// The maps a material has, in a few letters: C(olour) N(ormal) R(oughness)
// M(etalness) O(cclusion) H(eight) E(mission) A (opacity) S(pecular).
material_maps_text :: proc(m: mat.Material) -> string {
	b := strings.builder_make(context.temp_allocator)
	letters := [?]struct {
		present: bool,
		letter:  string,
	}{{mat.has(m.color), "C"}, {mat.has(m.normal), "N"}, {mat.has(m.roughness), "R"}, {mat.has(m.metalness), "M"}, {mat.has(m.occlusion), "O"}, {mat.has(m.height), "H"}, {mat.has(m.emissive), "E"}, {mat.has(m.opacity), "A"}, {mat.has(m.specular), "S"}}
	for l in letters {
		strings.write_string(&b, l.present ? l.letter : "-")
	}
	return strings.to_string(b)
}

// The maps a material has, in words.
material_maps_words :: proc(m: mat.Material) -> string {
	b := strings.builder_make(context.temp_allocator)
	maps := [?]struct {
		present: bool,
		name:    string,
	}{{mat.has(m.color), "color"}, {mat.has(m.normal), "normal"}, {mat.has(m.roughness), "roughness"}, {mat.has(m.metalness), "metal"}, {mat.has(m.occlusion), "shadow"}, {mat.has(m.height), "height"}, {mat.has(m.emissive), "glow"}, {mat.has(m.opacity), "opacity"}, {mat.has(m.specular), "shine"}}
	for map_ in maps {
		if map_.present {
			if strings.builder_len(b) > 0 {
				strings.write_string(&b, ", ")
			}
			strings.write_string(&b, map_.name)
		}
	}
	return strings.builder_len(b) > 0 ? strings.to_string(b) : "no images"
}

// How its normal map is read.
material_normal_text :: proc(m: mat.Material) -> string {
	switch {
	case !mat.has(m.normal):
		return "No normal map."
	case m.normal_is_bump:
		return "Its bump map becomes a normal map."
	case m.normal_convention == .Unknown:
		return "The direction of its normal map is measured."
	}
	return strings.concatenate({"Its normal map is ", mat.NORMAL_CONVENTION_NAMES[m.normal_convention], "."}, context.temp_allocator)
}

material_scan_rows :: proc(session: ^usecases.Material_Session, options: mat.Options) -> [][]string {
	rows := make([dynamic][]string, context.temp_allocator)
	append(&rows, row("Material", "From", "Becomes", "Maps", "Alpha", "Normal map"))
	for m in session.materials {
		target := mat.target_of(m, options, {})
		normal := "-"
		if mat.has(m.normal) {
			normal = m.normal_convention == .Unknown ? "measured" : mat.NORMAL_CONVENTION_NAMES[m.normal_convention]
			if m.normal_is_bump {
				normal = "bump"
			}
		}
		append(&rows, row(m.name, m.origin, mat.TARGET_NAMES[target], material_maps_text(m), mat.BLEND_NAMES[mat.blend_of(m, options, {})], normal))
	}
	return rows[:]
}

material_result_rows :: proc(result: ^usecases.Material_Result) -> [][]string {
	rows := make([dynamic][]string, context.temp_allocator)
	append(&rows, row("Material", "Becomes", "Textures", "File"))
	for p in result.batch.plans {
		count := 0
		for j in p.jobs {
			count += j >= 0 ? 1 : 0
		}
		append(&rows, row(p.material.name, mat.TARGET_NAMES[p.resolved.target], fmt.tprint(count), p.asset))
	}
	return rows[:]
}

// What happened to each normal map: measured, flipped or kept.
material_normal_rows :: proc(result: ^usecases.Material_Result) -> [][]string {
	rows := make([dynamic][]string, context.temp_allocator)
	append(&rows, row("Normal map", "Source says", "Measured", "Written"))
	for j in result.batch.jobs {
		if j.slot != .Normal {
			continue
		}
		measured := "-"
		if j.result.detected != .Unknown {
			measured = fmt.tprintf("%s (%.2f)", mat.NORMAL_CONVENTION_NAMES[j.result.detected], j.result.confidence)
		}
		written := j.result.copied ? "copied" : j.result.flipped ? "green flipped" : "kept"
		append(&rows, row(filepath.base(j.inputs[0]), mat.NORMAL_CONVENTION_NAMES[j.convention], measured, written))
	}
	return rows[:]
}

// The command that converts what a window shows.
material_command :: proc(sources: []string, request: usecases.Material_Request) -> string {
	args := make([dynamic]string, context.temp_allocator)
	append(&args, "material", "convert")
	append(&args, ..sources)
	append(&args, "--to", request.to != "" ? request.to : "DIR")
	o := request.options
	if o.target != .Auto {
		append(&args, "--target", mat.TARGET_NAMES[o.target])
	}
	if o.size != 0 {
		append(&args, "--size", mat.size_name(o.size))
	}
	if o.normal != .Auto {
		append(&args, "--normal", mat.NORMAL_MODE_NAMES[o.normal])
	}
	if o.format == .Tga {
		append(&args, "--format", "tga")
	}
	if o.no_alpha {
		append(&args, "--no-alpha")
	}
	if o.reencode {
		append(&args, "--reencode")
	}
	if request.models {
		append(&args, "--models")
	}
	for ov in request.overrides {
		parts := make([dynamic]string, context.temp_allocator)
		if t, ok := ov.target.?; ok {
			append(&parts, fmt.tprintf("target=%s", mat.TARGET_NAMES[t]))
		}
		if s, ok := ov.size.?; ok {
			append(&parts, fmt.tprintf("size=%s", mat.size_name(s)))
		}
		if n, ok := ov.normal.?; ok {
			append(&parts, fmt.tprintf("normal=%s", mat.NORMAL_MODE_NAMES[n]))
		}
		if b, ok := ov.blend.?; ok {
			blend := "opaque"
			switch b {
			case .Opaque:
			case .Mask:
				blend = "mask"
			case .Translucent:
				blend = "translucent"
			case .Additive:
				blend = "additive"
			}
			append(&parts, fmt.tprintf("blend=%s", blend))
		}
		if len(parts) > 0 {
			append(&args, "--set", fmt.tprintf("%s:%s", ov.name, strings.join(parts[:], ",", context.temp_allocator)))
		}
	}
	return toolgun_command(..args[:])
}

@(private = "file")
json_text :: proc(s: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_byte(&b, '"')
	for c in s {
		switch c {
		case '"':
			strings.write_string(&b, `\"`)
		case '\\':
			strings.write_string(&b, `\\`)
		case '\n':
			strings.write_string(&b, `\n`)
		case:
			strings.write_rune(&b, c)
		}
	}
	strings.write_byte(&b, '"')
	return strings.to_string(b)
}

material_scan_json :: proc(session: ^usecases.Material_Session, options: mat.Options) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "{\"materials\": [")
	for m, i in session.materials {
		if i > 0 {
			strings.write_string(&b, ", ")
		}
		fmt.sbprintf(&b, "{{\"name\": %s, \"source\": %s, \"origin\": %s, \"target\": %s, \"blend\": %s, \"maps\": {{", json_text(m.name), json_text(m.source), json_text(m.origin), json_text(mat.TARGET_NAMES[mat.target_of(m, options, {})]), json_text(mat.BLEND_NAMES[mat.blend_of(m, options, {})]))
		maps := [?]struct {
			name: string,
			m:    mat.Map,
		}{{"color", m.color}, {"normal", m.normal}, {"roughness", m.roughness}, {"metalness", m.metalness}, {"occlusion", m.occlusion}, {"height", m.height}, {"emissive", m.emissive}, {"opacity", m.opacity}, {"specular", m.specular}}
		first := true
		for e in maps {
			if !mat.has(e.m) {
				continue
			}
			if !first {
				strings.write_string(&b, ", ")
			}
			first = false
			fmt.sbprintf(&b, "%s: {{\"file\": %s, \"channel\": \"%v\", \"invert\": %v}}", json_text(e.name), json_text(e.m.file), e.m.channel, e.m.invert)
		}
		strings.write_string(&b, "}, \"notes\": [")
		for n, k in m.notes {
			if k > 0 {
				strings.write_string(&b, ", ")
			}
			strings.write_string(&b, json_text(n))
		}
		strings.write_string(&b, "]}")
	}
	fmt.sbprintf(&b, "], \"models\": %d, \"seconds\": %.3f}}", len(session.models), session.seconds)
	return strings.to_string(b)
}
