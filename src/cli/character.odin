package main

import "core:fmt"
import "core:hash"
import "core:mem/virtual"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"

import "../domain"
import "../jsondoc"
import "../presenters"
import "../usecases"

// What a video capture's models allow, said before one is used.
MOCAP_TERMS :: "video capture: its models (GVHMR, SMPL-X, WiLoR) are for noncommercial research and education. Do not sell a game with clips made by it unless you have their makers' leave. https://github.com/zeljkovranjes/toolgun#license"

@(private = "file")
CLIP_KINDS :: []string{".fbx", ".bvh", ".glb", ".gltf", ".vrm", ".dmx"}

@(private = "file")
Character_Step_Kind :: enum u8 {
	Rig,
	Face,
	Ragdoll,
	Video,
	Clip,
	Sway,
}

@(private = "file")
Character_Step :: struct {
	kind: Character_Step_Kind,
	// The head, video or clip it reads.
	file: string,
	says: string,
	// What it makes and of what: a step done before is the same one when this is.
	key:  string,
}

// What the steps are to do, as the user asked for it.
@(private = "file")
Character_Request :: struct {
	file, to, profile, engine:     string,
	head, film:                    string,
	clips, videos:                 []string,
	sway, no_ragdoll, in_place:    bool,
	allow:                         bool,
	// The profile was left to toolgun.
	guessed:                       bool,
	// The mesh's, not that of the clips.
	unit:                          domain.Unit_Said,
}

// A character that was begun: its folder holds which steps are done and what
// they made on the way, until it is whole.
@(private = "file")
Character_Begun :: struct {
	folder: string,
	done:   [dynamic]string,
}

// toolgun character FILE --to NEW.vmdl [--profile P] [--clips FILES,...]
// [--videos FILES,...] [--face HEAD] [--sway] [--no-ragdoll] [--film DIR]
// [--dry-run]: from a mesh and some clips or videos to a character that plays
// them, by the tools that do each step, and a check of the whole at the end.
// Each step is the command of its own name, so what goes wrong in one can be
// done again by hand; run again, it goes on from there.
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
	profile, chosen := parsed.flags["profile"]
	_, human := presenters.rig_profile_from_cli(profile)
	if creature, _ := presenters.rig_creature_from_cli(profile); chosen && !human && creature == .None {
		return usage_error(unknown_word("profile", profile, presenters.rig_profile_words(context.temp_allocator), every = true))
	}
	s := s
	unit := s.unit
	s.unit = {}
	// Every step frees the temporary memory it used.
	r := Character_Request {
		unit    = unit,
		file    = s.files.absolute_path(parsed.positional[0], context.allocator),
		to      = s.files.absolute_path(to, context.allocator),
		profile = strings.clone(profile),
		guessed = !chosen,
		engine  = strings.clone(engine_for(s, parsed)),
		head    = strings.clone(parsed.flags["face"]),
		film    = strings.clone(parsed.flags["film"]),
		clips   = character_files(s, parsed.flags["clips"], CLIP_KINDS),
		videos  = character_files(s, parsed.flags["videos"], {".mp4", ".mov", ".hmotion"}),
	}
	_, r.sway = parsed.flags["sway"]
	_, r.no_ragdoll = parsed.flags["no-ragdoll"]
	_, r.in_place = parsed.flags["in-place"]
	_, r.allow = parsed.flags["allow-deformation-errors"]
	_, dry := parsed.flags["dry-run"]
	if len(r.clips) + len(r.videos) == 0 && (parsed.flags["clips"] != "" || parsed.flags["videos"] != "") {
		return could_not_run("no clips or videos in what you named")
	}
	problems := character_problems(s, &r)
	for p in problems {
		fmt.eprintfln("toolgun: %s", p)
	}
	if len(problems) > 0 {
		return could_not_run("nothing was made")
	}

	steps := character_steps(s, r)
	begun, was := character_begun(s, r.to)
	there := s.files.kind(r.to) != .Missing
	from := 0
	for from < min(len(begun.done), len(steps)) && begun.done[from] == steps[from].key {
		from += 1
	}
	rigged := fmt.aprintf("%s/rigged.fbx", begun.folder)
	switch {
	case there && !was:
		return could_not_run(fmt.tprintf("%s is there already: choose a new name", r.to))
	case there && from < len(begun.done):
		return could_not_run(fmt.tprintf("%s was begun with other files or settings: run it as it was begun to go on, or remove the model to begin again", r.to))
	case !there && !(from > 0 && r.head != "" && s.files.kind(rigged) == .File):
		from = 0
	case !there:
		from = 1
	}
	resize(&begun.done, from)

	says := make([dynamic]string)
	for step in steps {
		append(&says, step.says)
	}
	append(&says, "check every clip")
	if r.film != "" {
		append(&says, fmt.aprintf("film them into %s", r.film))
	}
	for step, i in says {
		fmt.printfln("%d. %s%s", i + 1, step, i < from ? " (done before)" : "")
	}
	if len(r.videos) > 0 {
		fmt.println(MOCAP_TERMS)
	}
	if dry {
		return EXIT_OK
	}

	if from == 0 {
		// What an earlier try left of a model that is gone.
		_ = s.files.remove_all(begun.folder)
	}
	if !s.files.make_directory(begun.folder) || !character_note(s, begun, r.to) {
		return could_not_run(fmt.tprintf("cannot write in %s", begun.folder))
	}
	begin :: proc(says: []string, at: int) {
		fmt.printfln("\n== %d of %d: %s", at + 1, len(says), says[at])
	}
	stopped :: proc(says: []string, at: int) -> int {
		return could_not_run(fmt.tprintf("stopped at step %d, %s. Mend that and run the same command again: it goes on from there", at + 1, says[at]))
	}
	for step, i in steps {
		if i < from {
			continue
		}
		begin(says[:], i)
		kept := character_backups(s, r.to)
		made := character_step(s, r, step, begun.folder, rigged)
		// Each step keeps a copy of a model that is new: nobody's work is in it,
		// unless it was made in an earlier run and worked on since.
		for name in character_backups(s, r.to) {
			if from == 0 && !slice.contains(kept, name) {
				_ = s.files.remove_all(fmt.tprintf("%s/%s", filepath.dir(r.to), name))
			}
		}
		if !made {
			return stopped(says[:], i)
		}
		append(&begun.done, step.key)
		if !character_note(s, begun, r.to) {
			return could_not_run(fmt.tprintf("cannot write in %s", begun.folder))
		}
	}
	at := len(steps)
	begin(says[:], at)
	good := true
	if len(r.clips) + len(r.videos) > 0 {
		switch run_step(s, anim_command, {"check", r.to}, r.engine) {
		case EXIT_OK:
		case EXIT_FAILURE:
			good = false
		case:
			return stopped(says[:], at)
		}
	} else {
		fmt.println("no clips to check")
	}
	if r.film != "" {
		at += 1
		begin(says[:], at)
		if run_step(s, anim_command, {"film", r.to, "--to", r.film}, r.engine) != EXIT_OK {
			return stopped(says[:], at)
		}
	}
	_ = s.files.remove_all(begun.folder)
	fmt.printfln("\nmade %s%s", r.to, good ? "" : ": mend the clips named above, then run toolgun anim check on it")
	return good ? EXIT_OK : EXIT_FAILURE
}

// Runs one step's command; what it says of itself is its own.
@(private = "file")
run_step :: proc(s: usecases.Services, command: proc(s: usecases.Services, args: []string) -> int, args: []string, engine: string) -> int {
	list := slice.clone_to_dynamic(args)
	if engine != "" {
		append(&list, "--engine", engine)
	}
	code := command(s, list[:])
	free_all(context.temp_allocator)
	return code
}

@(private = "file")
character_step :: proc(s: usecases.Services, r: Character_Request, step: Character_Step, folder, rigged: string) -> bool {
	switch step.kind {
	case .Rig:
		// The face is made on the rigged mesh, and its model is the one that stays.
		list := slice.clone_to_dynamic([]string{r.file, "--profile", r.profile, "--to", r.head != "" ? rigged : r.to, "--no-ragdoll"})
		if r.allow {
			append(&list, "--allow-deformation-errors")
		}
		_ = s.files.remove_all(rigged)
		s := s
		s.unit = r.unit
		return run_step(s, rig_command, list[:], r.engine) == EXIT_OK
	case .Face:
		return run_step(s, face_command, {"transfer", r.head, rigged, "--to", r.to}, r.engine) == EXIT_OK
	case .Ragdoll:
		return run_step(s, ragdoll_command, {r.to, "--no-backup"}, r.engine) == EXIT_OK
	case .Sway:
		return run_step(s, sway_command, {r.to, "--no-backup"}, r.engine) == EXIT_OK
	case .Video:
		// A capture takes long: one that is whole is not made again.
		kept := fmt.aprintf("%s/%016x", folder, hash.fnv64a(transmute([]byte)step.key))
		if s.files.kind(kept) != .Directory {
			part := fmt.aprintf("%s.part", kept)
			_ = s.files.remove_all(part)
			if run_step(s, mocap_command, {step.file, "--to", fmt.aprintf("%s/%s.fbx", part, filepath.stem(step.file))}, "") != EXIT_OK || !s.files.rename(part, kept) {
				return false
			}
		}
		return character_add(s, r, fmt.aprintf("%s/%s.fbx", kept, filepath.stem(step.file)))
	case .Clip:
		return character_add(s, r, step.file)
	}
	return false
}

@(private = "file")
character_add :: proc(s: usecases.Services, r: Character_Request, clip: string) -> bool {
	list := slice.clone_to_dynamic([]string{clip, "--append", r.to, "--loop", "auto"})
	if r.in_place {
		append(&list, "--in-place")
	}
	return run_step(s, retarget_convert_command, list[:], r.engine) == EXIT_OK
}

// What stands in the way, looked for before anything is made, and the profile
// when it was left to toolgun.
@(private = "file")
character_problems :: proc(s: usecases.Services, r: ^Character_Request) -> []string {
	problems := make([dynamic]string)
	outer := context.allocator
	// The files are only looked at here: what they took is given back.
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	say :: proc(problems: ^[dynamic]string, text: string) {
		append(problems, strings.clone(text, problems.allocator))
	}

	if reason := usecases.retarget_write_problem(s, r.to, r.engine); reason != "" {
		say(&problems, reason)
	}
	looks, guess_error := usecases.rig_looks(s, r.file, r.engine)
	if guess_error != "" {
		say(&problems, guess_error)
	} else if r.guessed {
		r.profile = looks.person ? "human-male" : "auto"
	} else if strings.equal_fold(r.profile, domain.CREATURE_IDS[.Existing]) && looks.bones == 0 {
		say(&problems, fmt.tprintf("%s has no skeleton to keep: leave out --profile existing", filepath.base(r.file)))
	}
	if kind, human := presenters.rig_profile_from_cli(r.profile); human {
		if _, profile_error := usecases.rig_load_profile(s, kind, r.engine); profile_error != "" {
			say(&problems, profile_error)
		}
	} else if len(r.videos) > 0 && r.profile != "" {
		say(&problems, "videos are of people: they need --profile human-male, human-female or citizen")
	}
	if r.head != "" {
		head, head_error := usecases.face_open(s, r.head, r.engine, images = false)
		if head_error != "" {
			say(&problems, fmt.tprintf("the head: %s", head_error))
		} else if len(head.shapes) == 0 {
			say(&problems, fmt.tprintf("the head: %s has no face shapes to copy", filepath.base(r.head)))
		}
	}
	for clip in r.clips {
		source, clip_error := usecases.retarget_open(s, clip, engine_path = r.engine, images = false)
		if clip_error != "" {
			say(&problems, clip_error)
		} else if len(source.clips) == 0 {
			say(&problems, fmt.tprintf("%s has no clip in it", clip))
		} else {
			for c, i in source.clips {
				if _, load_error := usecases.retarget_load_clip(s, source, i); load_error != "" {
					say(&problems, fmt.tprintf("%s, %s: %s", filepath.base(clip), c.name, load_error))
				}
			}
		}
	}
	captures := false
	for video in r.videos {
		if s.files.kind(video) != .File {
			say(&problems, fmt.tprintf("cannot read %s", video))
		}
		captures ||= !strings.equal_fold(filepath.ext(video), ".hmotion")
	}
	if len(r.videos) > 0 {
		if missing := usecases.mocap_missing(s, captures); missing != "" {
			say(&problems, missing)
		}
	}
	if r.film != "" && s.files.kind(r.film) == .File {
		say(&problems, fmt.tprintf("%s is a file: --film takes a folder", r.film))
	}
	context.allocator = outer
	r.profile = strings.clone(r.profile)
	return problems[:]
}

@(private = "file")
character_steps :: proc(s: usecases.Services, r: Character_Request) -> []Character_Step {
	// A file as it is now: one that changed since is another.
	state :: proc(s: usecases.Services, path: string) -> string {
		at := s.files.absolute_path(path, context.temp_allocator)
		entry, _ := s.files.stat(at, context.temp_allocator)
		written, _ := s.files.modified(at)
		return fmt.tprintf("%s %d %d", at, entry.size, written)
	}
	steps := make([dynamic]Character_Step)
	why := r.guessed && r.profile == "auto" ? ": it does not look like a person (--profile human-male if it is one)" : ""
	append(&steps, Character_Step{.Rig, "", fmt.aprintf("rig %s as %s%s", filepath.base(r.file), r.profile, why), fmt.aprintf("rig %s %s%s%s%s", r.profile, state(s, r.file), r.allow ? " allow" : "", r.head != "" ? " for a face" : "", r.unit == {} ? "" : fmt.tprintf(" %v", r.unit))})
	if r.head != "" {
		append(&steps, Character_Step{.Face, "", fmt.aprintf("face shapes from %s", filepath.base(r.head)), fmt.aprintf("face %s", s.files.kind(r.head) == .File ? state(s, r.head) : r.head)})
	}
	if !r.no_ragdoll {
		append(&steps, Character_Step{.Ragdoll, "", "ragdoll and hitboxes", "ragdoll"})
	}
	for v in r.videos {
		append(&steps, Character_Step{.Video, v, fmt.aprintf("capture %s and put it on the character", filepath.base(v)), fmt.aprintf("video %s%s", state(s, v), r.in_place ? " in place" : "")})
	}
	for c in r.clips {
		append(&steps, Character_Step{.Clip, c, fmt.aprintf("put %s on the character", filepath.base(c)), fmt.aprintf("clip %s%s", state(s, c), r.in_place ? " in place" : "")})
	}
	if r.sway {
		append(&steps, Character_Step{.Sway, "", "sway for its loose parts", "sway"})
	}
	return steps[:]
}

// What is known of a model that was begun; found is false for one that was not.
@(private = "file")
character_begun :: proc(s: usecases.Services, to: string) -> (begun: Character_Begun, found: bool) {
	settings := s.env.config_directory(context.temp_allocator)
	if settings == "" {
		settings, _ = os.temp_directory(context.temp_allocator)
	}
	begun.folder = fmt.aprintf("%s/unfinished/%016x", settings, hash.fnv64a(transmute([]byte)to))
	data, ok := s.files.read_file(fmt.tprintf("%s/character.json", begun.folder), context.temp_allocator)
	if !ok {
		return
	}
	value, _, _ := jsondoc.parse(string(data), context.temp_allocator)
	doc, _ := value.(jsondoc.Object)
	model, _ := jsondoc.get(doc, "model")
	if (model.(string) or_else "") != to {
		return
	}
	done, _ := jsondoc.get(doc, "done")
	for step in done.(jsondoc.Array) or_else nil {
		append(&begun.done, strings.clone(step.(string) or_else ""))
	}
	return begun, true
}

@(private = "file")
character_note :: proc(s: usecases.Services, begun: Character_Begun, to: string) -> bool {
	context.allocator = context.temp_allocator
	doc: jsondoc.Object
	done: jsondoc.Array
	for step in begun.done {
		append(&done, step)
	}
	jsondoc.set(&doc, "model", to)
	jsondoc.set(&doc, "done", done)
	return s.files.write_file(fmt.tprintf("%s/character.json", begun.folder), transmute([]byte)jsondoc.to_string(doc))
}

// The names of a model's backups.
@(private = "file")
character_backups :: proc(s: usecases.Services, to: string) -> []string {
	names := make([dynamic]string)
	entries, _ := s.files.list_directory(filepath.dir(to), context.temp_allocator)
	for e in entries {
		if strings.has_prefix(e.name, fmt.tprintf("%s.", filepath.base(to))) && strings.has_suffix(e.name, ".bak") {
			append(&names, strings.clone(e.name))
		}
	}
	return names[:]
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
