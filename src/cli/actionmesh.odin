package main

import "core:fmt"
import "core:strconv"
import "core:strings"

import "../presenters"
import "../usecases"

actionmesh_command :: proc(s: usecases.Services, args: []string) -> int {
	p, error, ok := parse_arguments(args,
		{"to", "asset", "repo", "blender", "python", "models", "start", "stride", "limit", "seed", "fps", "azimuth", "elevation", "size", "samples", "anatomy"}, 1,
		{"hosted", "low-vram", "save-frames", "morph", "standard-rig", "motion", "mesh", "static-mesh", "blend", "render", "glb-only"})
	if !ok {return usage_error(error)}
	if len(p.positional) != 1 {return usage_error("actionmesh needs a video, a frame folder or an animated GLB and --to DIR")}
	r := usecases.actionmesh_defaults(s)
	r.input, r.output, r.asset = p.positional[0], p.flags["to"], p.flags["asset"]
	if path, given := p.flags["models"]; given {r.models = path}
	if r.input == "install" {
		for key in p.flags {
			if key != "models" && key != "python" {return usage_error("actionmesh install takes only --models DIR and --python FILE")}
		}
		r.install = true
	}
	if path, given := p.flags["repo"]; given {r.repo = path}
	if path, given := p.flags["python"]; given {r.python = path}
	if path, given := p.flags["blender"]; given {r.blender = path}
	r.hosted = "hosted" in p.flags
	r.low_vram = "low-vram" in p.flags
	r.save_frames = "save-frames" in p.flags
	r.morph = "morph" in p.flags
	r.standard = "standard-rig" in p.flags
	if name, given := p.flags["anatomy"]; given {
		r.standard = true
		if strings.equal_fold(strings.trim_space(name), "humanoid") {
			r.anatomy = .None
		} else {
			kind, known := presenters.rig_creature_from_cli(name)
			if !known || kind == .None || kind == .Existing {
				return usage_error("--anatomy needs auto, humanoid, quadruped, winged-humanoid, bird, dragon, spider, insect, snake or generic")
			}
			r.anatomy = kind
		}
	}
	r.static_mesh = "static-mesh" in p.flags
	r.blend = "blend" in p.flags
	r.render = "render" in p.flags
	explicit := r.standard || "motion" in p.flags || "mesh" in p.flags || r.static_mesh || r.blend || r.render
	if explicit && "glb-only" in p.flags {
		return usage_error("--glb-only cannot be combined with --standard-rig, --anatomy or other exports")
	}
	if explicit || r.morph || "glb-only" in p.flags {
		r.motion, r.mesh = "motion" in p.flags, "mesh" in p.flags
	}
	ints := [6]^int{&r.start, &r.stride, &r.limit, &r.seed, &r.size, &r.samples}
	for flag, i in ([6]string{"start", "stride", "limit", "seed", "size", "samples"}) {
		if text, found := p.flags[flag]; found {
			value, valid := strconv.parse_int(text)
			if !valid {return usage_error(fmt.tprintf("--%s needs an integer", flag))}
			ints[i]^ = value
		}
	}
	floats := [3]^f32{&r.fps, &r.azimuth, &r.elevation}
	for flag, i in ([3]string{"fps", "azimuth", "elevation"}) {
		if text, found := p.flags[flag]; found {
			value, valid := strconv.parse_f32(text)
			if !valid {return usage_error(fmt.tprintf("--%s needs a number", flag))}
			floats[i]^ = value
		}
	}
	if problem := usecases.actionmesh_problem(r); problem != "" {return usage_error(problem)}
	fmt.println("ActionMeshV2 model and outputs: noncommercial research only. https://huggingface.co/facebook/ActionMeshV2/blob/main/LICENSE.txt")
	log := usecases.Line_Handler{procedure = proc(data: rawptr, line: string) {fmt.println(line)}}
	if err := usecases.actionmesh_run(s, r, log); err != "" {return failure(err)}
	if !r.install {fmt.println("Saved to", r.output)}
	return EXIT_OK
}
