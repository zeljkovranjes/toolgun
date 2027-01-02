package usecases

import "core:fmt"
import "core:math"
import "core:path/filepath"
import "core:strings"

Mocap_Request :: struct {
	install, prepared_weights, cuda, ffmpeg, status: bool,
	models, input, output, camera: string,
	start, end, smooth: f32,
	// The clip editor selects samples [first, after), without rounding video
	// timestamps to the CLI's seconds. Zero after means use seconds.
	first, after: int,
}

mocap_models :: proc(s: Services, allocator := context.allocator) -> string {
	if root, found := s.env.get("HUMANOID_MOCAP_MODELS", allocator); found && root != "" {
		return root
	}
	return join({s.env.config_directory(context.temp_allocator), "mocap", "models"}, allocator)
}

mocap_problem :: proc(r: Mocap_Request) -> string {
	if r.install || r.status {
		return ""
	}
	if r.input == "" {
		return "Choose an MP4, MOV or .hmotion recording."
	}
	if !strings.equal_fold(filepath.ext(r.output), ".fbx") {
		return "Choose a new output with the .fbx extension."
	}
	if math.is_nan(r.smooth) || r.smooth < 0 || r.smooth > 1 {
		return "Smoothing must be between 0 and 1."
	}
	if math.is_nan(r.start + r.end) || math.is_inf(r.start + r.end) || r.start < 0 || r.end != 0 && r.end <= r.start {
		return "Start must be nonnegative and before End (0 means the whole recording)."
	}
	if (r.first != 0 || r.after != 0) && (r.first < 0 || r.after <= r.first || r.start != 0 || r.end != 0) {
		return "Select a non-empty frame range."
	}
	if r.camera != "auto" && r.camera != "still" && r.camera != "moving" && r.camera != "raw" {
		return "Camera must be auto, still, moving or raw."
	}
	if strings.equal_fold(filepath.ext(r.input), ".hmotion") && (r.start != 0 || r.end != 0 || r.camera != "auto") {
		return "Range and camera settings only apply to video."
	}
	return ""
}

mocap_worker :: proc(s: Services) -> (exe, problem: string) {
	bin := filepath.dir(s.env.executable_path(context.temp_allocator))
	exe = join({bin, "mocap", ODIN_OS == .Windows ? "toolgun-mocap.exe" : "toolgun-mocap"}, context.temp_allocator)
	if s.files.kind(exe) != .File {
		return "", "Missing mocap worker. Unpack the full Toolgun release or run ./build.sh mocap."
	}
	return
}

// What captures cannot go without and is not there, "" when nothing is known to
// be missing. video is false for a capture that is only cleaned up.
mocap_missing :: proc(s: Services, video: bool) -> string {
	if _, problem := mocap_worker(s); problem != "" {
		return problem
	}
	if video && s.files.kind(mocap_models(s, context.temp_allocator)) != .Directory {
		return "the capture models are not on this computer: toolgun mocap install brings them"
	}
	return ""
}

// Probe in a worker process so driver initialization cannot block the editor.
mocap_cuda_status :: proc(s: Services, progress: ^Progress) -> (available, ready: bool) {
	exe, issue := mocap_worker(s)
	if issue != "" {
		return
	}
	Status :: enum {Unavailable, Install, Ready}
	status: Status
	handler := Line_Handler {
		data = &status,
		procedure = proc(data: rawptr, line: string) {
			if line == "install" || line == "ready" {
				(^Status)(data)^ = line == "ready" ? .Ready : .Install
			}
		},
	}
	code, error := s.processes.run({exe, "cuda-status"}, "", handler, progress)
	if code == 0 && error == "" {
		return status != .Unavailable, status == .Ready
	}
	return
}

mocap_run :: proc(s: Services, r: Mocap_Request, log: Line_Handler, progress: ^Progress = nil, allocator := context.allocator) -> string {
	if issue := mocap_problem(r); issue != "" {
		return issue
	}
	exe, problem := mocap_worker(s)
	if problem != "" {
		return problem
	}
	models := r.models != "" ? r.models : mocap_models(s, context.temp_allocator)
	cmd := []string{exe, "install", models}
	if r.status {
		cmd = []string{exe, "status"}
	} else if r.install && r.ffmpeg {
		cmd = []string{exe, "ffmpeg"}
	} else if r.install && r.cuda {
		cmd = []string{exe, "cuda"}
	} else if r.install && r.prepared_weights {
		cmd[1] = "weights"
	} else if !r.install && !s.files.make_directory(filepath.dir(r.output)) {
		return fmt.aprintf("Cannot make the folder %s.", filepath.dir(r.output), allocator = allocator)
	} else if r.after > 0 && !r.install {
		cmd = []string{exe, "capture-frames", models, r.input, r.output, fmt.tprint(r.first), fmt.tprint(r.after), fmt.tprint(r.smooth), r.camera}
	} else if !r.install {
		cmd = []string{exe, "capture", models, r.input, r.output, fmt.tprint(r.start), fmt.tprint(r.end), fmt.tprint(r.smooth), r.camera}
	}
	Sink :: struct {
		log: Line_Handler,
		last: string,
	}
	sink := Sink{log = log}
	handler := Line_Handler {
		data = &sink,
		procedure = proc(data: rawptr, line: string) {
			sink := (^Sink)(data)
			if strings.has_prefix(line, "toolgun-mocap: ") {
				sink.last = strings.clone(line[len("toolgun-mocap: "):], context.temp_allocator)
			} else if sink.log.procedure != nil {
				sink.log.procedure(sink.log.data, line)
			}
		},
	}
	code, error := s.processes.run(cmd, "", handler, progress)
	if error != "" {
		return fmt.aprintf("Could not start motion capture: %s", error, allocator = allocator)
	}
	if progress_cancelled(progress) {
		return "Cancelled"
	}
	if code != 0 {
		if sink.last != "" {
			return strings.clone(sink.last, allocator)
		}
		return fmt.aprintf("Motion capture stopped (exit %d). Check the worker log.", code, allocator = allocator)
	}
	return ""
}
