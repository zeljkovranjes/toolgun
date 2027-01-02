package main

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"

import "../usecases"

// What a video capture's models allow, said before one is used.
MOCAP_TERMS :: "video capture: its models (GVHMR, SMPL-X, WiLoR) are for noncommercial research and education. Do not sell a game with clips made by it unless you have their makers' leave. https://github.com/zeljkovranjes/toolgun#license"

@(private = "file")
CLIP_KINDS :: []string{".fbx", ".bvh", ".glb", ".gltf", ".vrm", ".dmx"}

// toolgun character FILE --to NEW.vmdl [--profile P] [--clips FILES,...]
// [--videos FILES,...] [--face HEAD] [--sway] [--no-ragdoll] [--film DIR]
// [--dry-run]: from a mesh and some clips or videos to a character that plays
// them, by the tools that do each step, and a check of the whole at the end.
// Each step is the command of its own name, so what goes wrong in one can be
// done again by hand.
character_command :: proc(s: usecases.Services, args: []string) -> int {
	parsed, error, ok := parse_arguments(args, {"to", "profile", "clips", "videos", "face", "film", "engine"}, 1, {"sway", "no-ragdoll", "in-place", "allow-deformation-errors", "dry-run"})
	if !ok {
		return usage_error(error)
	}
	to := parsed.flags["to"]
	if len(parsed.positional) == 0 || to == "" {
		return usage_error("character needs a mesh FILE and --to NEW.vmdl")
	}
	if !strings.equal_fold(filepath.ext(to), ".vmdl") {
		return usage_error("character writes an s&box model: --to NEW.vmdl")
	}
	if s.files.kind(to) != .Missing {
		return failure(fmt.tprintf("%s is there already: choose a new name", to))
	}
	// Every step frees the temporary memory it used.
	file, to_path := strings.clone(parsed.positional[0]), strings.clone(to)
	profile := strings.clone(parsed.flags["profile"] or_else "human-male")
	engine := strings.clone(engine_for(s, parsed))
	head, film := strings.clone(parsed.flags["face"]), strings.clone(parsed.flags["film"])
	_, sway := parsed.flags["sway"]
	_, no_ragdoll := parsed.flags["no-ragdoll"]
	_, in_place := parsed.flags["in-place"]
	_, allow := parsed.flags["allow-deformation-errors"]
	_, dry := parsed.flags["dry-run"]
	clips := character_files(s, parsed.flags["clips"], CLIP_KINDS)
	videos := character_files(s, parsed.flags["videos"], {".mp4", ".mov", ".hmotion"})
	for path in slice.concatenate([][]string{{file}, clips, videos}) {
		if s.files.kind(path) != .File {
			return failure(fmt.tprintf("cannot find %s", path))
		}
	}
	if len(clips) + len(videos) == 0 && (parsed.flags["clips"] != "" || parsed.flags["videos"] != "") {
		return failure("no clips or videos in what you named")
	}
	human := profile == "human-male" || profile == "human-female" || profile == "citizen"
	if len(videos) > 0 && !human {
		return usage_error("videos are of people: they need --profile human-male, human-female or citizen")
	}

	steps := make([dynamic]string)
	append(&steps, fmt.aprintf("rig %s as %s", filepath.base(file), profile))
	if head != "" {
		append(&steps, fmt.aprintf("face shapes from %s", filepath.base(head)))
	}
	for v in videos {
		append(&steps, fmt.aprintf("capture %s and put it on the character", filepath.base(v)))
	}
	for c in clips {
		append(&steps, fmt.aprintf("put %s on the character", filepath.base(c)))
	}
	if sway {
		append(&steps, strings.clone("sway for its loose parts"))
	}
	append(&steps, strings.clone("check every clip"))
	if film != "" {
		append(&steps, fmt.aprintf("film them into %s", film))
	}
	for step, i in steps {
		fmt.printfln("%d. %s", i + 1, step)
	}
	if len(videos) > 0 {
		fmt.println(MOCAP_TERMS)
	}
	if dry {
		return EXIT_OK
	}

	// Copies of an older model of that name are not this run's to remove.
	kept_list := make([dynamic]string)
	if entries, listed := s.files.list_directory(filepath.dir(to_path), context.temp_allocator); listed {
		for e in entries {
			if strings.has_suffix(e.name, ".bak") {
				append(&kept_list, strings.clone(e.name))
			}
		}
	}
	kept := kept_list[:]
	work, work_error := os.make_directory_temp("", "toolgun-character-*", context.allocator)
	if work_error != nil {
		return failure("cannot make a temporary folder")
	}
	defer os.remove_all(work)
	at := 0
	begin :: proc(steps: []string, at: ^int) {
		fmt.printfln("\n== %d of %d: %s", at^ + 1, len(steps), steps[at^])
		at^ += 1
	}
	// Runs one step; what it says of itself is its own.
	run_step :: proc(s: usecases.Services, command: proc(s: usecases.Services, args: []string) -> int, args: []string, engine: string) -> bool {
		list := slice.clone_to_dynamic(args)
		if engine != "" {
			append(&list, "--engine", engine)
		}
		code := command(s, list[:])
		free_all(context.temp_allocator)
		return code == EXIT_OK
	}
	stopped :: proc(steps: []string, at: int, to: string, s: usecases.Services) -> int {
		there := s.files.kind(to) == .File
		return failure(fmt.tprintf("stopped at step %d, %s%s", at, steps[at - 1], there ? fmt.tprintf(": %s has the steps before it", to) : ""))
	}

	begin(steps[:], &at)
	rig_args := slice.clone_to_dynamic([]string{file, "--profile", profile})
	if allow {
		append(&rig_args, "--allow-deformation-errors")
	}
	if head != "" {
		// The face is made on the rigged mesh, and its model is the one that
		// stays: the ragdoll goes into that.
		rigged := fmt.aprintf("%s/rigged.fbx", work)
		append(&rig_args, "--to", rigged, "--no-ragdoll")
		if !run_step(s, rig_command, rig_args[:], engine) {
			return stopped(steps[:], at, to_path, s)
		}
		begin(steps[:], &at)
		if !run_step(s, face_command, {"transfer", head, rigged, "--to", to_path}, engine) {
			return stopped(steps[:], at, to_path, s)
		}
		if !no_ragdoll && !run_step(s, ragdoll_command, {to_path, "--no-backup"}, engine) {
			return stopped(steps[:], at, to_path, s)
		}
	} else {
		append(&rig_args, "--to", to_path, no_ragdoll ? "--no-ragdoll" : "--ragdoll")
		if !run_step(s, rig_command, rig_args[:], engine) {
			return stopped(steps[:], at, to_path, s)
		}
	}
	for v in videos {
		begin(steps[:], &at)
		made := fmt.aprintf("%s/%s.fbx", work, filepath.stem(v))
		if !run_step(s, mocap_command, {v, "--to", made}, "") {
			return stopped(steps[:], at, to_path, s)
		}
		if !character_add(s, run_step, made, to_path, in_place, engine) {
			return stopped(steps[:], at, to_path, s)
		}
	}
	for c in clips {
		begin(steps[:], &at)
		if !character_add(s, run_step, c, to_path, in_place, engine) {
			return stopped(steps[:], at, to_path, s)
		}
	}
	if sway {
		begin(steps[:], &at)
		if !run_step(s, sway_command, {to_path, "--no-backup"}, engine) {
			return stopped(steps[:], at, to_path, s)
		}
	}
	// Each step kept a copy of a model that is new: nobody's work is in them.
	entries, _ := s.files.list_directory(filepath.dir(to_path), context.temp_allocator)
	for e in entries {
		if strings.has_prefix(e.name, fmt.tprintf("%s.", filepath.base(to_path))) && strings.has_suffix(e.name, ".bak") && !slice.contains(kept, e.name) {
			os.remove(fmt.tprintf("%s/%s", filepath.dir(to_path), e.name))
		}
	}
	begin(steps[:], &at)
	good := true
	if len(clips) + len(videos) > 0 {
		good = run_step(s, anim_command, {"check", to_path}, engine)
	} else {
		fmt.println("no clips to check")
	}
	if film != "" {
		begin(steps[:], &at)
		if !run_step(s, anim_command, {"film", to_path, "--to", film}, engine) {
			return stopped(steps[:], at, to_path, s)
		}
	}
	fmt.printfln("\nmade %s%s", to_path, good ? "" : ": mend the clips named above")
	return good ? EXIT_OK : EXIT_FAILURE
}

@(private = "file")
character_add :: proc(s: usecases.Services, run_step: proc(s: usecases.Services, command: proc(s: usecases.Services, args: []string) -> int, args: []string, engine: string) -> bool, clip, to: string, in_place: bool, engine: string) -> bool {
	list := slice.clone_to_dynamic([]string{clip, "--append", to, "--loop", "auto"})
	if in_place {
		append(&list, "--in-place")
	}
	return run_step(s, retarget_convert_command, list[:], engine)
}

// The files of a comma-separated list, folders opened one level deep.
@(private = "file")
character_files :: proc(s: usecases.Services, text: string, kinds: []string) -> []string {
	files := make([dynamic]string)
	for part in strings.split(text, ",", context.temp_allocator) {
		path := strings.trim_space(part)
		if path == "" {
			continue
		}
		if s.files.kind(path) != .Directory {
			append(&files, strings.clone(path))
			continue
		}
		first := len(files)
		entries, _ := s.files.list_directory(path, context.temp_allocator)
		for e in entries {
			if slice.contains(kinds, strings.to_lower(filepath.ext(e.name), context.temp_allocator)) {
				append(&files, fmt.aprintf("%s/%s", path, e.name))
			}
		}
		slice.sort(files[first:])
	}
	return files[:]
}
