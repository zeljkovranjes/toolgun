package main

import "core:fmt"
import "core:strings"

import "../domain"
import "../presenters"
import "../usecases"

// toolgun convert FILE --to NEW.(fbx|glb|gltf|bvh) [--model MODEL.pmx]
// [--clips NAME,...] [--split-clips] [--animation-only] [--overwrite] [--dry-run] [--json]: an FBX, BVH, glTF,
// GLB or MikuMikuDance file as another of them.
convert_command :: proc(s: usecases.Services, args: []string) -> int {
	parsed, error, ok := parse_arguments(args, {"to", "model", "clips"}, 1, {"split-clips", "animation-only", "overwrite", "dry-run", "json"})
	if !ok {
		return usage_error(error)
	}
	if len(parsed.positional) == 0 {
		return usage_error("convert needs a FILE: an .fbx, .bvh, .gltf, .glb, .pmx, .pmd or .vmd")
	}
	request: usecases.Conversion_Request
	request.to = parsed.flags["to"]
	if request.to == "" {
		return usage_error("convert needs --to NEW: an .fbx, .glb, .gltf or .bvh")
	}
	if _, known := domain.convert_format_of(request.to); !known {
		return usage_error("--to is an .fbx, .glb, .gltf or .bvh")
	}
	if text, has := parsed.flags["clips"]; has {
		names := make([dynamic]string, context.temp_allocator)
		for name in strings.split(text, ",", context.temp_allocator) {
			if trimmed := strings.trim_space(name); trimmed != "" {
				append(&names, trimmed)
			}
		}
		request.clips = names[:]
	}
	_, request.animation_only = parsed.flags["animation-only"]
	_, request.split_clips = parsed.flags["split-clips"]
	_, request.overwrite = parsed.flags["overwrite"]
	_, request.dry_run = parsed.flags["dry-run"]
	session, open_error := usecases.convert_open(s, parsed.positional[0], parsed.flags["model"])
	if open_error != "" {
		return failure(open_error)
	}
	written, write_error := usecases.convert_write(s, &session, request)
	if write_error != "" {
		return failure(write_error)
	}
	if _, as_json := parsed.flags["json"]; as_json {
		fmt.println(presenters.convert_json(&session, written))
		return EXIT_OK
	}
	fmt.printfln("read     %s (%s)", session.source.path, session.kind)
	fmt.printfln("has      %s", presenters.convert_contents(&session))
	fmt.printfln("%s    %s", written.written ? "wrote" : "would", presenters.convert_result(written))
	for f in written.files {
		fmt.printfln("  %s", f)
	}
	if len(written.left) > 0 {
		fmt.println("left out")
		for l in written.left {
			fmt.printfln("  %s", l)
		}
	}
	for n in written.notes {
		fmt.printfln("note: %s", n)
	}
	return EXIT_OK
}
