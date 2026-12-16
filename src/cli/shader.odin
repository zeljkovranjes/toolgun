package main

import "core:fmt"
import "core:strings"

import sq "../domain/shaderq"
import "../presenters"
import "../usecases"

// toolgun shader quality FILE: the Shader quality tool.
shader_command :: proc(s: usecases.Services, args: []string) -> int {
	if len(args) == 0 {
		return usage_error("shader needs a command: quality")
	}
	switch args[0] {
	case "quality":
		return shader_quality_command(s, args[1:])
	}
	return usage_error(fmt.tprintf("unknown shader command '%s': choose quality", args[0]))
}

// toolgun shader quality FILE [options]: finds what makes a shader expensive
// and writes it with quality tiers, the sidecar of their values and the C#
// that picks a tier from the video settings.
shader_quality_command :: proc(s: usecases.Services, args: []string) -> int {
	parsed, problem, ok := parse_arguments(args, {"name", "mode", "follow", "to", "set", "project", "engine"}, 1, {"bench", "tune", "materials", "dry-run"})
	if !ok {
		return usage_error(problem)
	}
	if len(parsed.positional) == 0 {
		return usage_error("shader quality needs a Slang, VFX or Shader Graph file")
	}
	request := usecases.Shader_Quality_Request {
		path    = parsed.positional[0],
		name    = parsed.flags["name"],
		output  = parsed.flags["to"],
		project = parsed.flags["project"],
	}
	if v, has := parsed.flags["mode"]; has {
		m, mode_ok := sq.parse_mode(v)
		if !mode_ok {
			return usage_error(fmt.tprintf("unknown mode '%s': choose combo or attribute", v))
		}
		request.mode = m
	}
	if v, has := parsed.flags["follow"]; has {
		f, follow_ok := sq.parse_follow(v)
		if !follow_ok {
			return usage_error(fmt.tprintf("unknown setting '%s': choose postprocess, ao, texture, shadows, fog, water or project", v))
		}
		request.follow = f
	}
	if v, has := parsed.flags["set"]; has {
		sets := make([dynamic]usecases.Shader_Quality_Set, context.temp_allocator)
		for one in strings.split(v, ";", context.temp_allocator) {
			id, _, values := strings.partition(strings.trim_space(one), "=")
			if id == "" {
				continue
			}
			list, _ := strings.replace_all(values, ",", " ", context.temp_allocator)
			parsed_values, values_ok := sq.parse_values(list)
			if !values_ok {
				return usage_error(fmt.tprintf("--set %s: give four values, lowest to high (TAPS=2,3,4,6; a feature on or off)", one))
			}
			append(&sets, usecases.Shader_Quality_Set{strings.trim_space(id), parsed_values})
		}
		request.sets = sets[:]
	}
	_, request.bench = parsed.flags["bench"]
	_, request.tune = parsed.flags["tune"]
	_, request.materials = parsed.flags["materials"]
	_, dry := parsed.flags["dry-run"]
	request.write = !dry
	if dry && (request.bench || request.tune || request.materials) {
		return usage_error("--dry-run writes nothing: leave out --bench, --tune and --materials")
	}
	// The install's includes are read when there is one; a shader reads without them.
	if engine, _, found := resolve_engine(s, parsed.flags["engine"], interactive = false, report_missing = false); found {
		request.engine = engine.path
	}
	q, error := usecases.shader_quality(s, request)
	if error != "" {
		return failure(error)
	}
	fmt.print(presenters.shader_quality_text(&q))
	return EXIT_OK
}
