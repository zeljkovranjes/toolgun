package main

import "../usecases"

// --additive first|rest|CLIP:FRAME and --mirror, for export, append and convert.
@(private)
parse_variants :: proc(parsed: Arguments, variants: ^usecases.Clip_Variants) -> string {
	if value, has := parsed.flags["additive"]; has {
		if error := usecases.parse_additive(value, variants); error != "" {
			return error
		}
	}
	_, variants.mirror = parsed.flags["mirror"]
	return ""
}

// toolgun retarget mirror VMDL_OR_FILE --clip NAME [--as NAME]
// (--to NEW.vmdl | --append VMDL) [--engine DIR] [--dry-run]: a clip mirrored
// left for right, then the model read back.
retarget_mirror_command :: proc(s: usecases.Services, args: []string) -> int {
	parsed, error, ok := parse_arguments(args, {"clip", "as", "to", "append", "engine"}, 1, {"dry-run"})
	if !ok {
		return usage_error(error)
	}
	if len(parsed.positional) == 0 {
		return usage_error("retarget mirror needs a VMDL or rig FILE")
	}
	request := usecases.Mirror_Request {
		file      = parsed.positional[0],
		clip      = parsed.flags["clip"],
		as_name   = parsed.flags["as"],
		to        = parsed.flags["to"],
		append_to = parsed.flags["append"],
	}
	if (request.to == "") == (request.append_to == "") {
		return usage_error("retarget mirror takes --to NEW.vmdl or --append VMDL")
	}
	_, request.dry_run = parsed.flags["dry-run"]
	engine := engine_for(s, parsed)
	result, mirror_error := usecases.retarget_mirror(s, request, engine)
	if mirror_error != "" {
		return failure(mirror_error)
	}
	return report_output(s, result, engine, images = false)
}
