package usecases

import "base:runtime"
import "core:crypto"
import "core:encoding/endian"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:path/filepath"
import "core:strings"

import "../domain"
import "../formats/gltf"

// Use the user's upstream checkout for inference and rendering. Toolgun
// distributes neither the research model nor its inference code or weights.
Actionmesh_Request :: struct {
	input, asset, output, repo, python, blender, models: string,
	install: bool,
	start, stride, limit, seed: int,
	fps: f32,
	hosted, low_vram, save_frames, morph: bool,
	motion, mesh, static_mesh, blend, render: bool,
	standard: bool,
	anatomy: domain.Creature_Kind,
	azimuth, elevation: f32,
	size, samples: int,
}

actionmesh_defaults :: proc(s: Services) -> (r: Actionmesh_Request) {
	r = {stride = 1, seed = 42, motion = true, mesh = true, anatomy = .Auto, elevation = 10, size = 512, samples = 32}
	temp := context.temp_allocator
	r.repo, _ = s.env.get("ACTIONMESHV2_DIR", temp)
	r.models = join({s.env.config_directory(temp), "actionmesh", "models"}, temp)
	r.python, _ = s.env.get("TOOLGUN_PYTHON", temp)
	r.blender, _ = s.env.get("TOOLGUN_BLENDER", temp)
	if r.python == "" {
		r.python = find_program(s, ODIN_OS == .Windows ? "python" : "python3", temp)
	}
	if r.blender == "" {
		r.blender = find_program(s, "blender", temp)
		when ODIN_OS == .Darwin {
			if r.blender == "" && s.files.kind("/Applications/Blender.app/Contents/MacOS/Blender") == .File {
				r.blender = "/Applications/Blender.app/Contents/MacOS/Blender"
			}
		} else when ODIN_OS == .Windows {
			if r.blender == "" {
				programs, _ := s.env.get("ProgramFiles", temp)
				root := join({programs, "Blender Foundation"}, temp)
				entries, _ := s.files.list_directory(root, temp)
				for entry in entries {
					if entry.kind == .Directory && strings.has_prefix(entry.name, "Blender ") {
						path := join({root, entry.name, "blender.exe"}, temp)
						if path > r.blender && s.files.kind(path) == .File {
							r.blender = path
						}
					}
				}
			}
		}
	}
	return
}

@(private = "file")
existing_animation :: proc(r: Actionmesh_Request) -> bool {
	return strings.equal_fold(filepath.ext(r.input), ".glb")
}

actionmesh_result :: proc(r: Actionmesh_Request, allocator := context.temp_allocator) -> string {
	if existing_animation(r) {
		return strings.clone(r.input, allocator)
	}
	return join({r.output, "animated.glb"}, allocator)
}

actionmesh_problem :: proc(r: Actionmesh_Request) -> string {
	if r.install {
		if r.models == "" || r.python == "" {
			return "Choose a models folder and Python 3 to download and verify the weights."
		}
		return ""
	}
	if r.standard && r.anatomy == .Existing {
		return "Choose an anatomical profile to replace the deformation joints."
	}
	if r.input == "" || r.output == "" {
		return "Choose a video, a frame folder or an animated GLB, and an output folder."
	}
	if existing_animation(r) {
		if r.asset != "" || r.hosted || r.save_frames || r.morph || r.start != 0 || r.stride != 1 || r.limit != 0 || r.fps != 0 || r.low_vram {
			return "For an existing GLB, use export options only. Select a video to generate new motion."
		}
		if !r.standard && !r.motion && !r.mesh && !r.static_mesh && !r.blend && !r.render {
			return "Choose at least one output for this animated GLB."
		}
	} else {
		if r.asset != "" && !strings.equal_fold(filepath.ext(r.asset), ".glb") && !strings.equal_fold(filepath.ext(r.asset), ".obj") {
			return "Choose a Y-up GLB or OBJ matching the first video frame."
		}
		if r.start < 0 || r.stride < 1 || r.limit != 0 && r.limit < 16 || r.seed < 0 || r.seed > 0xffffffff {
			return "Use a nonnegative start, stride of at least 1, at least 16 frames (0 for all), and a 32-bit unsigned seed."
		}
		if !(r.fps >= 0 && r.fps <= 32767) {
			return "Choose a playback rate in 0–32767 FPS (0 uses the video rate)."
		}
		if r.morph && !r.standard && (r.motion || r.mesh) {
			return "Morph targets have no skeleton. Choose skinned GLB for animation or rigged mesh FBX."
		}
		if r.hosted && (r.start != 0 || r.fps != 0 || r.save_frames || r.low_vram || r.limit > 301 || r.stride > 4) {
			return "The Space supports up to 301 frames and stride 1–4. Start, FPS, low VRAM and per-frame meshes require local generation."
		}
		when ODIN_OS == .Darwin {
			if !r.hosted {return "Choose the hosted Space on macOS. Local inference needs CUDA or ROCm."}
		}
		if !r.hosted && r.models == "" {
			return "Choose a folder for the local model weights."
		}
		if r.python == "" {
			return "Choose Python with gradio_client for the Space or the ActionMeshV2 environment for local generation."
		}
	}
	if (r.render || !existing_animation(r) && !r.hosted) && r.repo == "" {
		return "Select your official ActionMeshV2 checkout or set ACTIONMESHV2_DIR."
	}
	if r.render && (r.size < 2 || r.size%2 != 0 || r.samples < 1 || math.is_nan(r.azimuth) || math.is_nan(r.elevation) || math.is_inf(r.azimuth) || math.is_inf(r.elevation)) {
		return "Use an even render size, positive sample count and finite camera angles."
	}
	if (r.blend || r.render) && r.blender == "" {
		return "Choose Blender for the .blend scene or MP4 render. FBX exports don't need it."
	}
	return ""
}

// Parse just the JSON chunk, not a potentially multi-GB vertex cache. Neither
// Blender nor the hosted worker should follow paths from a dropped file.
@(private = "file")
actionmesh_glb :: proc(s: Services, path: string, animated, require_skin: bool) -> string {
	temp := context.temp_allocator
	h, size, ok := s.files.read_from(path, 0, 20, temp)
	if !ok || len(h) != 20 || string(h[:4]) != "glTF" || endian.unchecked_get_u32le(h[4:]) != 2 || i64(endian.unchecked_get_u32le(h[8:])) != size || string(h[16:]) != "JSON" {
		return "Expected a complete binary glTF 2.0 mesh (.glb)."
	}
	n := int(endian.unchecked_get_u32le(h[12:]))
	if n > 64<<20 || i64(n)+20 > size {
		return "Invalid or oversized GLB metadata."
	}
	text, _, read := s.files.read_from(path, 20, n, temp)
	if !read || len(text) != n {
		return "Cannot read GLB metadata."
	}
	value, err := json.parse(text, .JSON, true, temp)
	root, object := value.(json.Object)
	if err != nil || !object {
		return "Invalid glTF JSON."
	}
	for key in ([]string{"buffers", "images"}) {
		items, _ := root[key].(json.Array)
		for item in items {
			entry, _ := item.(json.Object)
			uri, _ := entry["uri"].(json.String)
			if uri != "" && !strings.has_prefix(string(uri), "data:") {
				return "Use a self-contained GLB with embedded buffers and textures."
			}
		}
	}
	meshes, _ := root["meshes"].(json.Array)
	clips, _ := root["animations"].(json.Array)
	skins, _ := root["skins"].(json.Array)
	if len(meshes) == 0 || animated && len(clips) == 0 {
		return "No animated mesh found. Put a static GLB in the optional asset field and supply a video."
	}
	if require_skin && len(skins) == 0 {
		return "This GLB has no skin. Generate in skinned mode for separate motion and rigged mesh FBX, or export a static mesh or Blender scene."
	}
	return ""
}

@(private = "file")
actionmesh_process :: proc(s: Services, args: []string, cwd, stage: string, log: Line_Handler, progress: ^Progress, allocator: runtime.Allocator) -> string {
	if progress_cancelled(progress) {
		return "Cancelled"
	}
	if log.procedure != nil {
		log.procedure(log.data, stage)
	}
	Sink :: struct {log: Line_Handler, detail: [1024]byte, n: int}
	sink := Sink{log = log}
	handler := Line_Handler{data = &sink, procedure = proc(data: rawptr, line: string) {
		p := (^Sink)(data)
		if p.log.procedure != nil {
			p.log.procedure(p.log.data, line)
		}
		if line != "" && !strings.has_prefix(line, "Blender quit") && !strings.has_prefix(line, "Error: script failed") {
			p.n = copy(p.detail[:], transmute([]byte)line)
		}
	}}
	code, err := s.processes.run(args, cwd, handler, progress)
	if progress_cancelled(progress) {
		return "Cancelled"
	}
	if err != "" {
		return fmt.aprintf("Cannot start %s: %s", args[0], err, allocator = allocator)
	}
	if code != 0 {
		return fmt.aprintf("%s failed (exit %d): %s", stage, code, string(sink.detail[:sink.n]), allocator = allocator)
	}
	return ""
}

@(private = "file")
actionmesh_models :: proc(s: Services, r: Actionmesh_Request, log: Line_Handler, progress: ^Progress, allocator: runtime.Allocator) -> string {
	args := make([dynamic]string, 0, 9, context.temp_allocator)
	append(&args, r.python, "-X", "utf8", "-u", "-c", #load("actionmesh_models.py", string), r.models, #load("actionmesh_models.json", string))
	if !r.install {append(&args, r.asset == "" ? "--video-only" : "--with-asset")}
	return actionmesh_process(s, args[:], "", "ActionMeshV2 model verification", log, progress, allocator)
}

@(private = "file")
actionmesh_generate :: proc(s: Services, r: Actionmesh_Request, stage: string, log: Line_Handler, progress: ^Progress, allocator: runtime.Allocator) -> string {
	format := r.morph ? "morph" : "skinned"
	if r.hosted {
		return actionmesh_process(s, {r.python, "-X", "utf8", "-u", "-c", #load("actionmesh_space.py", string), r.input, r.asset, stage, fmt.tprint(r.seed), format, fmt.tprint(r.limit), fmt.tprint(r.stride)}, stage, "Hosted ActionMeshV2 generation", log, progress, allocator)
	}
	script := join({r.repo, "inference", "video_to_4d.py"}, context.temp_allocator)
	if s.files.kind(script) != .File {
		return "Missing inference/video_to_4d.py. Choose the root of your ActionMeshV2 installation."
	}
	if issue := actionmesh_models(s, r, log, progress, allocator); issue != "" {return issue}
	args := make([dynamic]string, 0, 32, context.temp_allocator)
	append(&args, r.python, "-X", "utf8", "-u", "-c", #load("actionmesh_local.py", string), "--weights", join({r.models, "facebook", "ActionMeshV2"}, context.temp_allocator),
		"--dinov2", join({r.models, "facebook", "dinov2-large"}, context.temp_allocator),
		"--triposg", join({r.models, "VAST-AI", "TripoSG"}, context.temp_allocator),
		"--rmbg", join({r.models, "briaai", "RMBG-1.4"}, context.temp_allocator))
	append(&args, "--input", r.input, "--output", stage, "--glb_format", format, "--start_frame", fmt.tprint(r.start), "--stride", fmt.tprint(r.stride), "--seed", fmt.tprint(r.seed))
	if r.asset != "" {append(&args, "--asset", r.asset)}
	if r.limit > 0 {append(&args, "--max_frames", fmt.tprint(r.limit))}
	if r.fps > 0 {append(&args, "--fps", fmt.tprint(r.fps))}
	if r.low_vram {append(&args, "--low_vram")}
	if r.save_frames {append(&args, "--save_frames")}
	return actionmesh_process(s, args[:], r.repo, "Local ActionMeshV2 generation", log, progress, allocator)
}

// Keep native deformation export lossless unless an anatomical fit is requested.
@(private = "file")
actionmesh_fbx :: proc(s: Services, r: Actionmesh_Request, glb, stage: string, log: Line_Handler, progress: ^Progress, allocator: runtime.Allocator) -> string {
	arena: runtime.Arena
	defer runtime.arena_destroy(&arena)
	context.allocator = runtime.arena_allocator(&arena)
	context.temp_allocator = context.allocator
	data, ok := s.files.read_file(glb, context.allocator)
	if !ok {return "Cannot read the generated GLB."}
	character: domain.Rig_Character
	rig: domain.Rig_Generated
	skeleton: domain.Skeleton
	clip: domain.Clip
	err: string
	if r.standard {
		character, rig, skeleton, clip, err = actionmesh_standard(s, r.anatomy, data, glb, log, progress)
		if err != "" {return strings.clone(err, allocator)}
		fbx, issue := domain.rig_animated_fbx(&character, &rig, skeleton, clip)
		if issue != "" {return strings.clone(issue, allocator)}
		if !s.files.write_file(join({stage, "standard.fbx"}), fbx) {
			return "Cannot write standard.fbx."
		}
	}
	if r.motion {
		if !r.standard {
			clip, skeleton, err = gltf.read_dense_clip(data)
			if err != "" {return strings.clone(err, allocator)}
		}
		fbx, issue := domain.actionmesh_animation_fbx(skeleton, clip)
		if issue != "" {return strings.clone(issue, allocator)}
		if !s.files.write_file(join({stage, "animation.fbx"}), fbx) {
			return "Cannot write animation.fbx."
		}
	}
	if (r.mesh || r.static_mesh) && !progress_cancelled(progress) {
		if !r.standard {
			character, rig, err = actionmesh_mesh(data, glb, r.mesh)
			if err != "" {return strings.clone(err, allocator)}
		}
		for skinned in ([]bool{true, false}) {
			if !(skinned ? r.mesh : r.static_mesh) {continue}
			name := skinned ? "mesh.fbx" : "static.fbx"
			fbx, issue := domain.rig_export_fbx(&character, skinned ? &rig : nil, character.materials)
			if issue != "" {return strings.clone(issue, allocator)}
			if !s.files.write_file(join({stage, name}), fbx) {
				return fmt.aprintf("Cannot write %s.", name, allocator = allocator)
			}
		}
	}
	return ""
}

// Check the entire batch before moving any files. Keep successful inference
// separate from extraction: a failed export never costs a GPU rerun.
@(private = "file")
actionmesh_save :: proc(s: Services, stage, output: string, names: []string, allocator: runtime.Allocator) -> string {
	temp := context.temp_allocator
	for name in names {
		entry, ok := s.files.stat(join({stage, name}, temp), temp)
		if !ok || (name == "frames" ? entry.kind != .Directory : entry.kind != .File || entry.size <= 0) {
			return fmt.aprintf("ActionMeshV2 did not produce %s.", name, allocator = allocator)
		}
	}
	for name in names {
		to := join({output, name}, temp)
		if _, exists := s.files.stat(to, temp); exists || !s.files.rename(join({stage, name}, temp), to) {
			return fmt.aprintf("Cannot save %s without replacing an existing file. Choose a writable, unused destination.", to, allocator = allocator)
		}
	}
	return ""
}

actionmesh_run :: proc(s: Services, request: Actionmesh_Request, log: Line_Handler, progress: ^Progress = nil, allocator := context.allocator) -> string {
	if problem := actionmesh_problem(request); problem != "" {
		return problem
	}
	r := request
	temp := context.temp_allocator
	// Don't realpath a venv's python symlink: that would run the system
	// interpreter without the selected environment's dependencies.
	for path in ([]^string{&r.input, &r.output, &r.asset, &r.repo, &r.python, &r.blender, &r.models}) {
		if path^ != "" && !filepath.is_abs(path^) {
			path^ = join({s.env.working_directory(temp), path^}, temp)
		}
	}
	if r.install {
		return actionmesh_models(s, r, log, progress, allocator)
	}
	generate := !existing_animation(r)
	if s.files.kind(r.input) != .File && !(generate && !r.hosted && s.files.kind(r.input) == .Directory) {
		return "Cannot read input. Frame folders require local generation."
	}
	if r.asset != "" {
		if s.files.kind(r.asset) != .File {
			return "The supplied mesh does not exist."
		}
		if strings.equal_fold(filepath.ext(r.asset), ".glb") {
			if problem := actionmesh_glb(s, r.asset, false, false); problem != "" {return problem}
		}
	}
	if r.hosted {
		switch strings.to_lower(filepath.ext(r.input), temp) {
		case ".mp4", ".mov", ".webm", ".mkv", ".avi", ".m4v":
		case: return "Select a video file to upload to the ActionMeshV2 Space."
		}
	}
	renderer := join({r.repo, "rendering", "render_mesh_blender.py"}, temp)
	if r.render && s.files.kind(renderer) != .File {
		return "Choose the official ActionMeshV2 checkout containing rendering/render_mesh_blender.py."
	}
	outputs := make([dynamic]string, 0, 8, temp)
	if generate {
		append(&outputs, "animated.glb")
		if !r.hosted {append(&outputs, "nodes.npz")}
		if r.save_frames {append(&outputs, "frames")}
	}
	generated := len(outputs)
	if r.standard {append(&outputs, "standard.fbx")}
	if r.motion {append(&outputs, "animation.fbx")}
	if r.mesh {append(&outputs, "mesh.fbx")}
	if r.static_mesh {append(&outputs, "static.fbx")}
	if r.blend {append(&outputs, "animated.blend")}
	if r.render {append(&outputs, "render.mp4")}
	if (r.blend || r.render) && s.files.kind(r.blender) != .File {
		return "Blender not found. Select its executable or deselect the .blend scene and MP4 render."
	}
	for name in outputs {
		if _, exists := s.files.stat(join({r.output, name}, temp), temp); exists {
			return fmt.aprintf("%s already exists. Choose another folder or deselect that output.", name, allocator = allocator)
		}
	}
	if progress_cancelled(progress) {return "Cancelled"}
	id: [8]byte
	crypto.rand_bytes(id[:])
	stage := join({r.output, fmt.tprintf(".toolgun-actionmesh-%x", transmute(u64)id)}, temp)
	if s.files.kind(stage) != .Missing || !s.files.make_directory(stage) {
		return "Cannot create the ActionMeshV2 output folder."
	}
	defer _ = s.files.remove_all(stage)
	glb := r.input
	if generate {
		if issue := actionmesh_generate(s, r, stage, log, progress, allocator); issue != "" {return issue}
		glb = join({stage, "animated.glb"}, temp)
	}
	if issue := actionmesh_glb(s, glb, true, !r.standard && (r.motion || r.mesh)); issue != "" {return issue}
	if generate {
		if issue := actionmesh_save(s, stage, r.output, outputs[:generated], allocator); issue != "" {return issue}
		glb = actionmesh_result(r)
		if log.procedure != nil {log.procedure(log.data, fmt.tprintf("Saved %s", glb))}
	}
	if r.standard || r.motion || r.mesh || r.static_mesh {
		if log.procedure != nil {log.procedure(log.data, r.standard ? "Binding anatomical joints and fitting the animation…" : "Writing native FBX exports…")}
		if issue := actionmesh_fbx(s, r, glb, stage, log, progress, allocator); issue != "" {
			if generate {return fmt.aprintf("Saved %s. FBX export failed: %s", glb, issue, allocator = allocator)}
			return issue
		}
	}
	if r.blend {
		args := []string{r.blender, "-b", "--factory-startup", "--disable-autoexec", "--python-exit-code", "1", "--python-expr", #load("actionmesh_blender.py", string), "--", glb, join({stage, "animated.blend"}, temp)}
		if issue := actionmesh_process(s, args, stage, "Blender scene", log, progress, allocator); issue != "" {return issue}
	}
	if r.render {
		args := []string{r.blender, "-b", "--factory-startup", "--disable-autoexec", "--python-exit-code", "1", "-P", renderer, "--", "--input", glb, "--output", join({stage,"render.mp4"}, temp), "--azimuth", fmt.tprint(r.azimuth), "--elevation", fmt.tprint(r.elevation), "--size", fmt.tprint(r.size), "--samples", fmt.tprint(r.samples)}
		if issue := actionmesh_process(s, args, stage, "ActionMeshV2 Cycles render", log, progress, allocator); issue != "" {return issue}
	}
	if progress_cancelled(progress) {return "Cancelled"}
	return actionmesh_save(s, stage, r.output, outputs[generated:], allocator)
}
