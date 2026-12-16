package main

import "core:fmt"
import "core:strconv"
import "core:strings"

import mat "../domain/material"
import "../formats/texture"
import "../presenters"
import "../usecases"

// toolgun material scan|convert|normals: the Material converter.
material_command :: proc(s: usecases.Services, args: []string) -> int {
	if len(args) == 0 {
		return usage_error("material needs a command: scan, convert or normals")
	}
	switch args[0] {
	case "scan", "list":
		return material_scan_command(s, args[1:])
	case "convert":
		return material_convert_command(s, args[1:])
	case "normals":
		return material_normals_command(s, args[1:])
	}
	return usage_error(fmt.tprintf("unknown material command '%s': choose scan, convert or normals", args[0]))
}

// Reads --target, --size, --normal, --format, --no-alpha and --reencode.
@(private = "file")
material_options :: proc(parsed: Arguments) -> (o: mat.Options, error: string) {
	if v, has := parsed.flags["target"]; has {
		t, ok := presenters.parse_material_target(v)
		if !ok {
			return o, fmt.tprintf("unknown target '%s': choose auto, complex, simple, glass, unlit, terrain or decal", v)
		}
		o.target = t
	}
	if v, has := parsed.flags["size"]; has {
		size, ok := presenters.parse_material_size(v)
		if !ok {
			return o, fmt.tprintf("unknown size '%s': choose original, 4k, 2k, 1k or 512", v)
		}
		o.size = size
	}
	if v, has := parsed.flags["normal"]; has {
		n, ok := presenters.parse_material_normal(v)
		if !ok {
			return o, fmt.tprintf("unknown normal mode '%s': choose auto, opengl, directx, keep or flip", v)
		}
		o.normal = n
	}
	switch parsed.flags["format"] {
	case "", "png":
	case "tga":
		o.format = .Tga
	case:
		return o, fmt.tprintf("unknown format '%s': choose png or tga", parsed.flags["format"])
	}
	_, o.no_alpha = parsed.flags["no-alpha"]
	_, o.reencode = parsed.flags["reencode"]
	return o, ""
}

// toolgun material scan SOURCE... [--target T] [--json]: what each material
// is read as, without writing.
material_scan_command :: proc(s: usecases.Services, args: []string) -> int {
	parsed, error, ok := parse_arguments(args, {"target", "size", "normal", "format"}, 1 << 16, {"json", "no-alpha", "reencode"})
	if !ok {
		return usage_error(error)
	}
	if len(parsed.positional) == 0 {
		return usage_error("material scan needs a SOURCE: a folder, a pack, a model or a material file")
	}
	options, option_error := material_options(parsed)
	if option_error != "" {
		return usage_error(option_error)
	}
	session, scan_error := usecases.material_scan(s, parsed.positional[:])
	if scan_error != "" {
		return failure(scan_error)
	}
	if _, as_json := parsed.flags["json"]; as_json {
		fmt.println(presenters.material_scan_json(&session, options))
		return EXIT_OK
	}
	if len(session.materials) == 0 {
		fmt.printfln("No materials or texture sets in %s.", strings.join(parsed.positional[:], ", ", context.temp_allocator))
		return EXIT_FAILURE
	}
	fmt.print(presenters.format_table(presenters.material_scan_rows(&session, options)))
	fmt.println()
	fmt.printfln("%d materials from %d models, %d images, in %.2f s. Maps: C colour, N normal, R roughness, M metalness, O occlusion, H height, E emission, A opacity, S specular.", len(session.materials), len(session.models), len(session.images), session.seconds)
	for m in session.materials {
		for n in m.notes {
			fmt.printfln("note: %s: %s", m.name, n)
		}
	}
	for n in session.notes {
		fmt.printfln("note: %s", n)
	}
	return EXIT_OK
}

// toolgun material convert SOURCE... --to DIR [options]: writes s&box
// materials and their textures.
material_convert_command :: proc(s: usecases.Services, args: []string) -> int {
	overrides := make([dynamic]mat.Override, context.temp_allocator)
	rest := make([dynamic]string, context.temp_allocator)
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		value := ""
		switch {
		case arg == "--set":
			if i + 1 >= len(args) {
				return usage_error("--set needs a value")
			}
			i += 1
			value = args[i]
		case strings.has_prefix(arg, "--set="):
			value = arg[len("--set="):]
		case:
			append(&rest, arg)
			continue
		}
		o, error := presenters.parse_material_override(value)
		if error != "" {
			return usage_error(error)
		}
		append(&overrides, o)
	}
	parsed, error, ok := parse_arguments(rest[:], {"to", "target", "size", "normal", "format", "threads"}, 1 << 16, {"models", "no-alpha", "reencode", "dry-run", "timing", "json"})
	if !ok {
		return usage_error(error)
	}
	if len(parsed.positional) == 0 {
		return usage_error("material convert needs a SOURCE: a folder, a pack, a model or a material file")
	}
	request: usecases.Material_Request
	request.to = parsed.flags["to"]
	if request.to == "" {
		return usage_error("material convert needs --to: a folder in a project's Assets, or the project")
	}
	option_error: string
	if request.options, option_error = material_options(parsed); option_error != "" {
		return usage_error(option_error)
	}
	request.overrides = overrides[:]
	_, request.models = parsed.flags["models"]
	_, request.dry_run = parsed.flags["dry-run"]
	if v, has := parsed.flags["threads"]; has {
		n, n_ok := strconv.parse_int(v)
		if !n_ok || n < 1 || n > 64 {
			return usage_error("--threads takes a number from 1 to 64")
		}
		request.threads = n
	}
	_, timing := parsed.flags["timing"]
	session, scan_error := usecases.material_scan(s, parsed.positional[:])
	if scan_error != "" {
		return failure(scan_error)
	}
	if len(session.materials) == 0 {
		return failure(fmt.tprintf("no materials or texture sets in %s", strings.join(parsed.positional[:], ", ", context.temp_allocator)))
	}
	result, convert_error := usecases.material_convert(s, &session, request)
	if convert_error != "" {
		return failure(convert_error)
	}
	fmt.print(presenters.format_table(presenters.material_result_rows(&result)))
	normals := presenters.material_normal_rows(&result)
	if len(normals) > 1 {
		fmt.println()
		fmt.print(presenters.format_table(normals))
	}
	for p in result.batch.plans {
		for n in p.material.notes {
			fmt.printfln("note: %s: %s", p.material.name, n)
		}
	}
	for n in session.notes {
		fmt.printfln("note: %s", n)
	}
	fmt.println()
	verb := request.dry_run ? "Would write" : "Wrote"
	materials := len(result.files) - result.copied - result.encoded - 2 * len(result.models)
	fmt.printfln("%s %d materials and %d textures (%d copied as they were, %d converted) to %s.", verb, materials, result.copied + result.encoded, result.copied, result.encoded, result.folder)
	if len(result.models) > 0 {
		fmt.printfln("%s %d models with their materials remapped:", verb, len(result.models))
		for m in result.models {
			fmt.printfln("  %s", m)
		}
	}
	for e in result.errors {
		fmt.eprintfln("error: %s", e)
	}
	if timing {
		fmt.printfln("scan %.3f s, convert %.3f s (%.1f megapixels written), %d materials, %d models", session.seconds, result.seconds, result.megapixels, len(session.materials), len(session.models))
	}
	return len(result.errors) > 0 ? EXIT_FAILURE : EXIT_OK
}

// toolgun material normals IMAGE...: which way each normal map's green
// points, measured from its pixels.
material_normals_command :: proc(s: usecases.Services, args: []string) -> int {
	parsed, error, ok := parse_arguments(args, {}, 1 << 16, {})
	if !ok {
		return usage_error(error)
	}
	if len(parsed.positional) == 0 {
		return usage_error("material normals needs one or more images")
	}
	mat.init_tables()
	rows := make([dynamic][]string, context.temp_allocator)
	append(&rows, presenters.row("Image", "Green points", "Confidence"))
	status := EXIT_OK
	for path in parsed.positional {
		data, read := s.files.read_file(path, context.temp_allocator)
		if !read {
			append(&rows, presenters.row(path, "cannot read", "-"))
			status = EXIT_FAILURE
			continue
		}
		img, decoded := texture.decode(data, path, max(int), context.temp_allocator)
		if !decoded {
			img, decoded = texture.decode_more(data, path, context.temp_allocator)
		}
		if !decoded {
			append(&rows, presenters.row(path, "cannot decode", "-"))
			status = EXIT_FAILURE
			continue
		}
		convention, confidence := mat.detect_normal_convention(img)
		direction := convention == .OpenGL ? "up (OpenGL)" : convention == .DirectX ? "down (DirectX)" : "unknown"
		append(&rows, presenters.row(path, direction, fmt.tprintf("%.3f", confidence)))
	}
	fmt.print(presenters.format_table(rows[:]))
	return status
}
