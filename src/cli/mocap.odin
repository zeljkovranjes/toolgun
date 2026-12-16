package main

import "core:fmt"
import "core:strconv"

import "../usecases"

mocap_command :: proc(s: usecases.Services, args: []string) -> int {
	p, error, ok := parse_arguments(args, {"to", "models", "start", "end", "smooth", "camera"}, 1)
	if !ok {
		return usage_error(error)
	}
	if len(p.positional) != 1 {
		return usage_error("mocap needs install, a video, or a .hmotion file")
	}
	r := usecases.Mocap_Request{models = p.flags["models"], smooth = 0.8, camera = "auto"}
	if p.positional[0] == "install" {
		for flag in p.flags {
			if flag != "models" {
				return usage_error("mocap install takes only --models DIR")
			}
		}
		r.install = true
	} else {
		r.input, r.output = p.positional[0], p.flags["to"]
		if camera, found := p.flags["camera"]; found {
			r.camera = camera
		}
		values := [3]^f32{&r.start, &r.end, &r.smooth}
		for flag, i in ([3]string{"start", "end", "smooth"}) {
			if text, found := p.flags[flag]; found {
				value, valid := strconv.parse_f32(text)
				if !valid {
					return usage_error(fmt.tprintf("--%s needs a number", flag))
				}
				values[i]^ = value
			}
		}
	}
	if problem := usecases.mocap_problem(r); problem != "" {
		return usage_error(problem)
	}
	log := usecases.Line_Handler{procedure = proc(data: rawptr, line: string) {fmt.println(line)}}
	if err := usecases.mocap_run(s, r, log); err != "" {
		return failure(err)
	}
	return 0
}
