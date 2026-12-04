package tests

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem/virtual"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:testing"
import "core:time"

import "../src/adapters"
import "../src/domain"
import "../src/usecases"

// Every clip of every rigged humanoid in /tmp/toolgun-fixtures that the
// retargeter finds compatible with the Human and the Citizen, carried onto
// each through all steps: no frame penetrates, and what steps 3-5 add (each
// bone's local turn off steps 1-2's) changes by at most CORPUS_STEP degrees a
// frame and accelerates by at most CORPUS_ACCEL, round the seam for clips
// that play round; where the motion itself turns the bone faster than that
// (steps 1-2's own turn between those frames), by at most that turn plus
// the bound. Until every clip does, at most CORPUS_OVER of them may miss the
// bounds and CORPUS_PENETRATING may penetrate: the gap left to close, lowered
// as it closes, never raised. It takes minutes, so it runs only with
// -define:RETARGET_CORPUS=true (and -define:RETARGET_SWEEP=true prints the
// table, worst first; RETARGET_SHARD=i/n in the environment runs every n-th
// file from the i-th, for n processes to share it, and RETARGET_FILE one
// file, both leaving the bounds to the merged table). Skipped without the fixtures or an s&box install.
@(test)
corpus_corrections_change_smoothly :: proc(t: ^testing.T) {
	when !#config(RETARGET_CORPUS, false) {
		return
	}
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	s := adapters.os_services()
	engine := engine_with_citizen(s)
	if engine == "" || !os.exists(CORPUS) {
		return
	}
	targets := []string{"addons/citizen/Assets/models/citizen_human/human.vmdl", "addons/citizen/Assets/models/citizen/citizen.vmdl"}
	ontos := make([]usecases.Retarget_Rig, len(targets))
	for target, k in targets {
		source, error := usecases.retarget_open(s, join(engine, target), context.allocator, engine, images = false)
		if !testing.expectf(t, error == "", "%s: %s", target, error) {
			return
		}
		map_error: string
		ontos[k], map_error = usecases.retarget_rig(source, usecases.retarget_presets(s))
		if !testing.expectf(t, map_error == "", "%s: %s", target, map_error) {
			return
		}
	}
	files := make([dynamic]string)
	corpus_files(CORPUS, &files)
	slice.sort(files[:])
	// A shard of the files ("i/n" in RETARGET_SHARD: every n-th from the
	// i-th), for several processes to share the sweep; the bounds are then
	// the merged table's to check (as for one file).
	shard, shards := 0, 1
	if spec := os.get_env("RETARGET_SHARD", context.allocator); spec != "" {
		if slash := strings.index_byte(spec, '/'); slash > 0 {
			shard, _ = strconv.parse_int(spec[:slash])
			shards, _ = strconv.parse_int(spec[slash + 1:])
			shards = max(shards, 1)
		}
	}
	// Or one file (RETARGET_FILE, its path or its path in the corpus), for a
	// driver that runs each in a process of its own under a time limit.
	only := os.get_env("RETARGET_FILE", context.allocator)
	kept := make([dynamic]string, 0, len(files) / shards + 1)
	for path, k in files {
		if only != "" ? strings.has_suffix(path, only) && strings.has_suffix(path, strings.concatenate({"/", strings.trim_prefix(only, "/")}, context.temp_allocator)) : k % shards == shard {
			append(&kept, path)
		}
	}
	files = kept
	rows := make([dynamic]Corpus_Row)
	keep := context.allocator
	for path in files {
		// Each file's rig and clips in an arena of their own, freed after
		// it: the corpus holds hundreds of clips, all of them at once
		// passed 6 GB.
		file_arena: virtual.Arena
		_ = virtual.arena_init_growing(&file_arena)
		defer virtual.arena_destroy(&file_arena)
		context.allocator = virtual.arena_allocator(&file_arena)
		when #config(RETARGET_SWEEP, false) {
			fmt.eprintfln("%s", path)
		}
		source, error := usecases.retarget_open(s, path, context.allocator, engine, images = false)
		if error != "" {
			continue
		}
		from, map_error := usecases.retarget_rig(source, usecases.retarget_presets(s))
		if map_error != "" {
			continue
		}
		for info, index in from.source.clips {
			clip, clip_error := usecases.retarget_load_clip(s, from.source, index)
			if clip_error != "" || clip.frames < 3 {
				continue
			}
			for &onto, k in ontos {
				if usecases.retarget_compatibility(from.profile, onto.profile, from.mapping, onto.mapping).verdict == .Incompatible {
					continue
				}
				start := time.now()
				row := corpus_row(from, onto, clip)
				row.path, row.clip, row.target = path, strings.clone(info.name, keep), filepath.stem(targets[k])
				row.ms = time.duration_milliseconds(time.since(start))
				when #config(RETARGET_SWEEP, false) {
					fmt.eprintfln("%s %s: %d frames, %.0f ms", corpus_name(row), row.target, row.frames, row.ms)
				}
				row.step_bone = strings.clone(row.step_bone, keep)
				row.accel_bone = strings.clone(row.accel_bone, keep)
				append(&rows, row)
				free_all(context.temp_allocator)
			}
		}
	}
	context.allocator = keep
	slice.sort_by(rows[:], proc(a, b: Corpus_Row) -> bool {
		return a.excess > b.excess
	})
	when #config(RETARGET_SWEEP, false) {
		fmt.printfln("%-70s %-8s %6s %14s %14s %4s %8s", "clip", "target", "frames", "change", "accel", "pen", "lost")
		for r in rows {
			fmt.printfln("%-70s %-8s %6d %5.1f (%4.1f) @%-4d %-16s %5.1f (%4.1f) @%-4d %-16s %4d %4d/%-4d", corpus_name(r), r.target, r.frames, r.step, r.step_allow, r.step_frame, r.step_bone, r.accel, r.accel_allow, r.accel_frame, r.accel_bone, r.penetrating, r.lost, r.contacts)
		}
	}
	over, penetrating := 0, 0
	for r in rows {
		penetrating += int(r.penetrating > 0)
		if !slice.contains(CORPUS_BROKEN, corpus_name(r)) {
			over += int(r.step > r.step_allow || r.accel > r.accel_allow)
		}
	}
	if shards > 1 || only != "" {
		return
	}
	testing.expectf(t, over <= CORPUS_OVER, "%d of %d clips and targets miss the bounds (at most %d)", over, len(rows), CORPUS_OVER)
	testing.expectf(t, penetrating <= CORPUS_PENETRATING, "%d of %d clips and targets penetrate (at most %d)", penetrating, len(rows), CORPUS_PENETRATING)
}

@(private = "file")
CORPUS :: "/tmp/toolgun-fixtures"

// The bounds, in degrees.
@(private = "file")
CORPUS_STEP :: 3
@(private = "file")
CORPUS_ACCEL :: 3

// How many clips and targets still miss the bounds, and penetrate, of the
// 930 the corpus held on 2026-12-02.
@(private = "file")
CORPUS_OVER :: 523
@(private = "file")
CORPUS_PENETRATING :: 120

// Clips whose own motion pops (a broken source), by corpus_name.
@(private = "file")
CORPUS_BROKEN := []string{}

@(private = "file")
Corpus_Row :: struct {
	path, clip, target:       string,
	frames:                   int,
	using steps:              Correction_Steps,
	penetrating, lost:        int,
	contacts:                 int,
	// How long it took.
	ms:                       f64,
}

// How what later steps add to a clip changes over frames: each bone's local
// turn off the early clip's (a correction), its largest change into a frame
// and acceleration at one past what they are allowed there (CORPUS_STEP and
// CORPUS_ACCEL degrees, or the motion's own turn plus that where the motion
// turns faster; at least step_bound and accel_bound), round the seam when the
// clip plays round.
Correction_Steps :: struct {
	step, accel:              f32,
	step_allow, accel_allow:  f32,
	step_frame, accel_frame:  int,
	step_bone, accel_bone:    string,
	// The larger of the two excesses (negative when both are within).
	excess:                   f32,
}

@(private = "file")
corpus_name :: proc(r: Corpus_Row) -> string {
	return fmt.tprintf("%s:%s", strings.trim_prefix(r.path, CORPUS + "/"), r.clip)
}

@(private = "file")
corpus_files :: proc(dir: string, files: ^[dynamic]string) {
	handle, error := os.open(dir)
	if error != nil {
		return
	}
	defer os.close(handle)
	entries, _ := os.read_dir(handle, -1, context.allocator)
	for entry in entries {
		// The rigger's fixtures: meshes it rigs and copies of other
		// fixtures it is tried on.
		if entry.type == .Directory && entry.name != "rigger" {
			corpus_files(entry.fullpath, files)
			continue
		}
		switch strings.to_lower(filepath.ext(entry.name), context.temp_allocator) {
		case ".fbx", ".glb", ".gltf", ".bvh", ".dae", ".smd":
			append(files, entry.fullpath)
		}
	}
}

@(private = "file")
corpus_row :: proc(from, onto: usecases.Retarget_Rig, clip: domain.Clip) -> (row: Corpus_Row) {
	options := domain.DEFAULT_RETARGET_OPTIONS
	options.passes = {.Baseline, .Foot_Contacts}
	early, _ := usecases.retarget_clip(from, onto, clip, options)
	late, report := usecases.retarget_clip(from, onto, clip, domain.DEFAULT_RETARGET_OPTIONS)
	row.frames = late.frames
	row.penetrating = report.check.penetrating
	row.lost, row.contacts = report.contacts.lost, report.contacts.contacts
	row.steps = correction_steps(onto.source.skeleton, early, late, CORPUS_STEP, CORPUS_ACCEL)
	return
}

correction_steps :: proc(skeleton: domain.Skeleton, early, late: domain.Clip, step_bound, accel_bound: f32) -> (row: Correction_Steps) {
	frames := late.frames
	if early.frames != frames || frames < 3 {
		return
	}
	n := len(skeleton.bones)
	loop := domain.plays_round(skeleton, early)
	turn :: proc(a, b: quaternion128) -> [3]f32 {
		d := a * conj(b)
		if real(d) < 0 {
			d = -d
		}
		v := [3]f32{imag(d), jmag(d), kmag(d)}
		if l := linalg.length(v); l > 1e-9 {
			v *= 2 * math.atan2(l, real(d)) / l * math.DEG_PER_RAD
		}
		return v
	}
	// Each bone's correction as a rotation, and its change between frames
	// as the turn from one to the next (so a correction near half a turn
	// does not seem to jump when its axis flips).
	c := make([]quaternion128, frames * n, context.temp_allocator)
	for i in 0 ..< frames * n {
		c[i] = late.rotations[i] * conj(early.rotations[i])
	}
	worst_step, worst_accel := -max(f32), -max(f32)
	for b in 0 ..< n {
		for f in 0 ..< frames {
			before, after := (f + frames - 1) % frames, (f + 1) % frames
			// The motion's own turn of the bone into and out of the frame.
			own_in := linalg.length(turn(early.rotations[f * n + b], early.rotations[before * n + b]))
			own_out := linalg.length(turn(early.rotations[after * n + b], early.rotations[f * n + b]))
			into := turn(c[f * n + b], c[before * n + b])
			if loop || f > 0 {
				step := linalg.length(into)
				step_allow := max(own_in > CORPUS_STEP ? own_in + CORPUS_STEP : CORPUS_STEP, step_bound)
				if step - step_allow > worst_step {
					worst_step = step - step_allow
					row.step, row.step_allow, row.step_frame, row.step_bone = step, step_allow, f, skeleton.bones[b].name
				}
			}
			if loop || (f > 0 && f < frames - 1) {
				accel := linalg.length(turn(c[after * n + b], c[f * n + b]) - into)
				own := max(own_in, own_out)
				accel_allow := max(own > CORPUS_ACCEL ? own + CORPUS_ACCEL : CORPUS_ACCEL, accel_bound)
				if accel - accel_allow > worst_accel {
					worst_accel = accel - accel_allow
					row.accel, row.accel_allow, row.accel_frame, row.accel_bone = accel, accel_allow, f, skeleton.bones[b].name
				}
			}
		}
	}
	row.excess = max(worst_step, worst_accel)
	return
}
