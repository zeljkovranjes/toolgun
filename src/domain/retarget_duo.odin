package domain

import "base:runtime"
import "core:math/linalg"
import "core:mem"
import "core:thread"

import "../formats/model"

// Two-character retargeting: two interacting characters (slots A and B), each
// a track of the source clip carried onto its own target, kept in one shared
// world so what they do to each other survives.
//
//   A. Slots          each slot runs the single-character passes up to foot
//                     pinning; both roots placed in one world (this file)
//   B. Contacts       inter-character contacts found on the source
//                     (retarget_duo_contacts.odin)
//   C. Point contacts brief touches met at one point with IK
//                     (retarget_duo_point.odin)
//   D. Interaction mesh  sustained contact solved over a Delaunay mesh of
//                     both bodies' joints (retarget_duo_mesh.odin)
//   E. Mode switch    C or D per clip from the contacts, or forced
//
// Then each slot's steps 3-5 run, the inter-character goals are held again,
// and the final check runs on both. A slot whose target is its source keeps
// its motion as it is but still takes part in B-D.

Duo_Side :: enum u8 {
	A,
	B,
}

// One character: its track of the source on its skeleton (job.source and
// job.source_clip) and its target.
Duo_Slot :: struct {
	job:      Retarget_Job,
	// The target is the source itself: its motion passes through unchanged.
	identity: bool,
}

// How both characters' roots share one world.
World_Options :: struct {
	// Scales the pair's shared motion (the point between the two hips); 0 for
	// the mean of the slots' root scales. 1 whenever a slot is its own target.
	scale:       f32,
	// Each character's offset from that point is scaled by its own root scale
	// (a smaller character stands closer); off scales it by the shared one.
	own_offsets: bool,
}

DEFAULT_WORLD :: World_Options {
	scale       = 0,
	own_offsets = true,
}

// How the contacts between the two are met: each at one point with IK
// (part C), or over the interaction mesh (part D); Auto chooses per clip
// (part E).
Duo_Mode :: enum u8 {
	Auto,
	Point,
	Mesh,
}

// When Auto meets the contacts at points: few and short ones (a clap, a
// high-five, a handshake); many or long ones (a hug, a carry, a grapple) go
// over the mesh.
Mode_Options :: struct {
	// At most this many contacts...
	max_contacts: int,
	// ...each at most this many seconds...
	max_seconds:  f32,
	// ...together in contact on at most this share of the clip's frames.
	max_share:    f32,
}

DEFAULT_MODE :: Mode_Options {
	max_contacts = 4,
	max_seconds  = 1.5,
	max_share    = 0.35,
}

// The mode for a clip's contacts: Point for few short ones, Mesh otherwise.
duo_choose_mode :: proc(contacts: []Duo_Contact, frames: int, fps: f32, options: Mode_Options) -> Duo_Mode {
	if len(contacts) > options.max_contacts {
		return .Mesh
	}
	rate := fps > 0 ? fps : 30
	touched := make([]bool, max(frames, 0), context.temp_allocator)
	for c in contacts {
		if f32(c.last - c.first + 1) / rate > options.max_seconds {
			return .Mesh
		}
		for f in max(c.first, 0) ..= min(c.last, frames - 1) {
			touched[f] = true
		}
	}
	count := 0
	for x in touched {
		count += x ? 1 : 0
	}
	return frames > 0 && f32(count) / f32(frames) > options.max_share ? .Mesh : .Point
}

// Every threshold, weight and blend length of the two-character passes.
Duo_Options :: struct {
	world:    World_Options,
	contacts: Duo_Contact_Options,
	mode:     Duo_Mode,
	choose:   Mode_Options,
	point:    Point_Options,
	mesh:     Mesh_Options,
	check:    Duo_Check_Options,
}

DEFAULT_DUO :: Duo_Options {
	world    = DEFAULT_WORLD,
	contacts = DEFAULT_DUO_CONTACTS,
	mode     = .Auto,
	choose   = DEFAULT_MODE,
	point    = DEFAULT_POINT,
	mesh     = DEFAULT_MESH,
	check    = DEFAULT_DUO_CHECK,
}

Duo_Job :: struct {
	slots:   [Duo_Side]Duo_Slot,
	options: Duo_Options,
}

World_Report :: struct {
	// The pair's shared motion scale and each slot's own root scale.
	scale:       f32,
	root_scales: [Duo_Side]f32,
	// The largest move the shared world gave each slot's hips, in its
	// skeleton's units (0 for a slot that is its own target).
	moved:       [Duo_Side]f32,
}

Duo_Report :: struct {
	slots:    [Duo_Side]Retarget_Report,
	world:    World_Report,
	// The contacts between the two characters on the source.
	contacts: []Duo_Contact,
	// The mode the contacts were met in, and whether Auto chose it.
	mode:     Duo_Mode,
	chosen:   bool,
	point:    Point_Report,
	mesh:     Mesh_Report,
	// No hand inside the other character, before and after separating them.
	check_before: Duo_Check,
	check:    Duo_Check,
}

// Retargets both slots: each up to foot pinning, both placed in one world,
// the contacts between them found and met (at points, or over the
// interaction mesh), each slot's steps 3-5 with the contacts held after
// them, hands pushed out of the other character, and the final checks. The
// clips' arrays come from allocator, scratch from the temp allocator.
duo_run :: proc(job: ^Duo_Job, allocator := context.allocator) -> (clips: [Duo_Side]Clip, report: Duo_Report) {
	for side in Duo_Side {
		slot := &job.slots[side]
		clips[side] = slot.identity ? clone_clip(slot.job.source_clip, allocator) : clip_for(slot.job.target, slot.job.source_clip, allocator)
	}
	duo_each(job, &clips, &report, duo_start)
	world := duo_world(job)
	report.world = {scale = world.scale, root_scales = world.roots}
	for side in Duo_Side {
		if !job.slots[side].identity {
			report.world.moved[side] = duo_place(job, world, side, &clips[side])
		}
	}
	duo_each(job, &clips, &report, duo_pin_feet)
	report.contacts = detect_duo_contacts(job, job.options.contacts, allocator)

	options := job.options
	scene := duo_scene(job, &clips, world, options.contacts.sizes, context.temp_allocator)
	report.mode = options.mode
	if report.mode == .Auto {
		report.mode, report.chosen = duo_choose_mode(report.contacts, scene.frames, scene.fps, options.choose), true
	}
	report.point.contacts = len(report.contacts)
	report.point.miss_before, _ = duo_contact_misses(&scene, report.contacts, options.contacts.sizes)
	goals := duo_point_goals(&scene, report.contacts, options.point, options.contacts.sizes, context.temp_allocator)
	#partial switch report.mode {
	case .Point:
		duo_apply_goals(&scene, &goals, options.point, &report.point)
	case .Mesh:
		report.mesh = duo_mesh_solve(&scene, &goals, options.mesh)
	}
	duo_each(job, &clips, &report, duo_steps_after)
	if options.point.hold {
		duo_apply_goals(&scene, &goals, options.point, &report.point)
	}
	report.check_before = duo_check(&scene, options.check)
	duo_separate(&scene, options.check, options.point, &report.point)
	report.point.miss_after, report.point.worst_after = duo_contact_misses(&scene, report.contacts, options.contacts.sizes)
	report.check = duo_check(&scene, options.check)
	duo_each(job, &clips, &report, duo_check_slot)
	return
}

// Runs step for both slots at once, slot A on a thread of its own. Each
// slot's caches are its own; allocations go through a lock.
@(private = "file")
duo_each :: proc(job: ^Duo_Job, clips: ^[Duo_Side]Clip, report: ^Duo_Report, step: proc(slot: ^Duo_Slot, clip: ^Clip, report: ^Retarget_Report)) {
	Work :: struct {
		slot:      ^Duo_Slot,
		clip:      ^Clip,
		report:    ^Retarget_Report,
		step:      proc(slot: ^Duo_Slot, clip: ^Clip, report: ^Retarget_Report),
		allocator: runtime.Allocator,
	}
	locked: mem.Mutex_Allocator
	mem.mutex_allocator_init(&locked, context.allocator)
	shared := mem.mutex_allocator(&locked)
	run :: proc(w: ^Work) {
		context.allocator = w.allocator
		w.step(w.slot, w.clip, w.report)
	}
	work: [Duo_Side]Work
	for side in Duo_Side {
		work[side] = {&job.slots[side], &clips[side], &report.slots[side], step, shared}
	}
	t := thread.create_and_start_with_poly_data(&work[.A], run)
	run(&work[.B])
	thread.join(t)
	thread.destroy(t)
}

// The passes before the foot contacts (the baseline, and patch matching when
// it comes first), or the pose provider in the baseline's place.
@(private = "file")
duo_start :: proc(slot: ^Duo_Slot, clip: ^Clip, report: ^Retarget_Report) {
	if slot.identity {
		return
	}
	job := &slot.job
	for pass in retarget_pass_order(job.options) {
		if pass == .Foot_Contacts {
			break
		}
		if pass not_in job.options.passes {
			continue
		}
		if pass == .Baseline && job.options.provider.start != nil && job.options.provider.start(job.options.provider.data, job, clip) {
			report.provided = true
			report.passes_run += {pass}
			continue
		}
		if run := RETARGET_PASSES[pass]; run != nil {
			run(job, clip, report)
			report.passes_run += {pass}
		}
	}
}

// Step 2 once both roots are in the shared world.
@(private = "file")
duo_pin_feet :: proc(slot: ^Duo_Slot, clip: ^Clip, report: ^Retarget_Report) {
	if slot.identity || .Foot_Contacts not_in slot.job.options.passes {
		return
	}
	foot_contacts_pass(&slot.job, clip, report)
	report.passes_run += {.Foot_Contacts}
}

// The passes after the foot contacts (steps 3-5, and patch matching's foot
// contacts when it ran first), the final check left out.
@(private = "file")
duo_steps_after :: proc(slot: ^Duo_Slot, clip: ^Clip, report: ^Retarget_Report) {
	if slot.identity {
		return
	}
	job := &slot.job
	order := retarget_pass_order(job.options)
	after := false
	for pass in order {
		if pass == .Foot_Contacts {
			after = true
			continue
		}
		if !after || pass == .Final_Check || pass not_in job.options.passes {
			continue
		}
		if run := RETARGET_PASSES[pass]; run != nil {
			run(job, clip, report)
			report.passes_run += {pass}
		}
	}
}

// The final check of one slot, as the pipeline's last pass.
duo_check_slot :: proc(slot: ^Duo_Slot, clip: ^Clip, report: ^Retarget_Report) {
	if slot.identity || .Final_Check not_in slot.job.options.passes {
		return
	}
	if run := RETARGET_PASSES[.Final_Check]; run != nil {
		run(&slot.job, clip, report)
		report.passes_run += {.Final_Check}
	}
}

// How the source's world maps into each target's: a target's hips go to
//
//   base + turn * flat((c - origin) * scale + (hips - c) * own) + up * own * height
//
// with c the point between the two source hips, flat the part along the
// ground, height the source hips' height above their own ground and own the slot's
// root scale (the shared scale without own_offsets). A slot that is its own
// target has no turn and a root scale of 1, so it lands where it was.
Duo_World :: struct {
	scale:         f32,
	roots:         [Duo_Side]f32,
	own:           [Duo_Side]f32,
	turn:          [Duo_Side]quaternion128,
	origin:        [3]f32,
	// Each source's ground under its hips at rest.
	ground:        [Duo_Side][3]f32,
	base:          [Duo_Side][3]f32,
	source_up:     [Duo_Side][3]f32,
	target_up:     [Duo_Side][3]f32,
	source_hips:   [Duo_Side]int,
	target_hips:   [Duo_Side]int,
}

// The shared world of a job's two slots.
duo_world :: proc(job: ^Duo_Job) -> (world: Duo_World) {
	identity := false
	origin_t: [Duo_Side][3]f32
	origin_s: [Duo_Side][3]f32
	for side in Duo_Side {
		slot := &job.slots[side]
		j := &slot.job
		identity ||= slot.identity
		world.source_hips[side] = duo_hips(j.source_mapping, j.source_profile)
		world.target_hips[side] = slot.identity ? world.source_hips[side] : duo_hips(j.target_mapping, j.target_profile)
		world.source_up[side] = linalg.normalize0(j.source_profile.up)
		world.target_up[side] = slot.identity ? world.source_up[side] : linalg.normalize0(j.target_profile.up)
		hs, os := hip_height(j.source_standing.bones != nil ? j.source_standing : j.source, world.source_hips[side], j.source_mapping, j.source_profile)
		origin_s[side] = os
		if slot.identity {
			world.turn[side], world.roots[side], origin_t[side] = 1, 1, os
			continue
		}
		ht, ot := hip_height(j.target_standing.bones != nil ? j.target_standing : j.target, world.target_hips[side], j.target_mapping, j.target_profile)
		origin_t[side] = ot
		world.turn[side] = frame_change(j.source_profile, j.target_profile)
		ratio := j.options.baseline.root_scale
		if ratio <= 0 {
			switch {
			case hs > 0 && ht > 0:
				ratio = ht / hs
			case j.source_profile.height > 0 && j.target_profile.height > 0:
				ratio = j.target_profile.height / j.source_profile.height
			case:
				ratio = 1
			}
		}
		world.roots[side] = ratio
	}
	options := job.options.world
	world.scale = options.scale > 0 ? options.scale : (world.roots[.A] + world.roots[.B]) / 2
	if identity {
		world.scale = 1
	}
	world.origin = origin_s[.A]
	world.ground = origin_s
	// A source whose rest is off the floor its clip walks on (a BVH resting
	// with its hips at the origin) has its ground where its feet come down.
	for side in Duo_Side {
		j := &job.slots[side].job
		if floor, ok := clip_floor(j.source, j.source_clip, j.source_mapping, world.source_up[side]); ok {
			up := world.source_up[side]
			if abs(floor - linalg.dot(origin_s[side], up)) > 0.1 * j.source_profile.height {
				world.ground[side] = origin_s[side] - up * (linalg.dot(origin_s[side], up) - floor)
				if job.slots[side].identity {
					origin_t[side] = world.ground[side]
				}
			}
		}
	}
	for side in Duo_Side {
		world.own[side] = options.own_offsets ? world.roots[side] : world.scale
		// The point the source's origin lands on: slot A's target origin, or
		// the origin itself turned when a slot is its own target.
		at := identity ? model.rotate(world.turn[side], world.origin) : origin_t[.A]
		up := world.target_up[side]
		world.base[side] = at - up * linalg.dot(at, up) + up * linalg.dot(origin_t[side], up)
	}
	return
}

// The lowest a clip's feet and toes come along up; false without feet.
clip_floor :: proc(skeleton: Skeleton, clip: Clip, mapping: Bone_Mapping, up: [3]f32) -> (floor: f32, ok: bool) {
	feet := [4]int{mapping.bones[.Foot_L], mapping.bones[.Foot_R], mapping.bones[.Toe_L], mapping.bones[.Toe_R]}
	world := make([]Transform, len(skeleton.bones), context.temp_allocator)
	floor = max(f32)
	for f in 0 ..< clip.frames {
		global_pose(skeleton, clip, f, world)
		for b in feet {
			if b >= 0 {
				floor = min(floor, linalg.dot(world[b].translation, up))
				ok = true
			}
		}
	}
	return
}

// A rig's hips: the mapped ones, else its trunk's first bone.
duo_hips :: proc(mapping: Bone_Mapping, profile: Body_Profile) -> int {
	if mapping.bones[.Hips] >= 0 {
		return mapping.bones[.Hips]
	}
	if len(profile.trunk) > 0 && len(profile.trunk[0].bones) > 0 {
		return profile.trunk[0].bones[0]
	}
	return -1
}

// Where side's target hips go at a frame, from both source hips.
duo_world_hips :: proc(world: Duo_World, side: Duo_Side, hips: [Duo_Side][3]f32) -> [3]f32 {
	up_s, up_t := world.source_up[side], world.target_up[side]
	c := (hips[.A] + hips[.B]) / 2
	flat := (c - world.origin) * world.scale + (hips[side] - c) * world.own[side]
	flat -= up_s * linalg.dot(flat, up_s)
	height := linalg.dot(hips[side] - world.ground[side], up_s) * world.roots[side]
	return world.base[side] + model.rotate(world.turn[side], flat) + up_t * height
}

// Moves side's target hips to their place in the shared world on every frame,
// their turn kept. The largest move, in the target's units.
duo_place :: proc(job: ^Duo_Job, world: Duo_World, side: Duo_Side, clip: ^Clip) -> (largest: f32) {
	hips := world.target_hips[side]
	if hips < 0 || world.source_hips[.A] < 0 || world.source_hips[.B] < 0 || clip.bone_count <= hips {
		return
	}
	target := job.slots[side].job.target
	parent := target.bones[hips].parent
	frames := clip.frames
	for s in Duo_Side {
		frames = min(frames, job.slots[s].job.source_clip.frames)
	}
	source_world: [Duo_Side][]Transform
	for s in Duo_Side {
		source_world[s] = make([]Transform, len(job.slots[s].job.source.bones), context.temp_allocator)
	}
	target_world := make([]Transform, len(target.bones), context.temp_allocator)
	for f in 0 ..< frames {
		at: [Duo_Side][3]f32
		for s in Duo_Side {
			j := &job.slots[s].job
			global_pose(j.source, j.source_clip, f, source_world[s])
			at[s] = source_world[s][world.source_hips[s]].translation
		}
		want := duo_world_hips(world, side, at)
		global_pose(target, clip^, f, target_world)
		largest = max(largest, linalg.length(want - target_world[hips].translation))
		local := want
		if parent >= 0 {
			local = model.transform_point(model.transform_inverse(target_world[parent]), want)
		}
		clip.translations[f * clip.bone_count + hips] = local
	}
	return
}

// A character of a file that holds several: the bone at its top and every
// bone it needs (those above it, which carry it, and those below), parents
// first, as indices into the file's skeleton.
Skeleton_Track :: struct {
	name:  string,
	root:  int,
	bones: []int,
}

// A track holds a body when its bones are at least this many and this share
// of the file's.
TRACK_MIN_BONES :: 12
TRACK_MIN_SHARE :: 0.2

// The characters of a skeleton: its roots, or the first bone down from a
// single root where two or more big subtrees part, each a track. A skeleton
// of one character is one track of every bone.
skeleton_tracks :: proc(skeleton: Skeleton, allocator := context.allocator) -> []Skeleton_Track {
	n := len(skeleton.bones)
	size := make([]int, n, context.temp_allocator)
	for i := n - 1; i >= 0; i -= 1 {
		size[i] += 1
		if p := skeleton.bones[i].parent; p >= 0 {
			size[p] += size[i]
		}
	}
	big :: proc(size, n: int) -> bool {
		return size >= TRACK_MIN_BONES && f32(size) >= TRACK_MIN_SHARE * f32(n)
	}
	children_of :: proc(skeleton: Skeleton, parent: int, size: []int, n: int, out: ^[dynamic]int) {
		clear(out)
		for b, i in skeleton.bones {
			if b.parent == parent && big(size[i], n) {
				append(out, i)
			}
		}
	}
	tops := make([dynamic]int, context.temp_allocator)
	children_of(skeleton, -1, size, n, &tops)
	// Down a single big chain until it parts.
	for len(tops) == 1 {
		next := make([dynamic]int, context.temp_allocator)
		children_of(skeleton, tops[0], size, n, &next)
		if len(next) != 1 {
			if len(next) >= 2 {
				tops = next
			}
			break
		}
		tops = next
	}
	if len(tops) < 2 {
		all := make([]int, n, allocator)
		for &b, i in all {
			b = i
		}
		one := make([]Skeleton_Track, 1, allocator)
		one[0] = {name = n > 0 ? skeleton.bones[0].name : "", root = 0, bones = all}
		return one
	}
	tracks := make([]Skeleton_Track, len(tops), allocator)
	keep := make([]bool, n, context.temp_allocator)
	for top, k in tops {
		for &x in keep {
			x = false
		}
		for b := top; b >= 0; b = skeleton.bones[b].parent {
			keep[b] = true
		}
		for b in top + 1 ..< n {
			if p := skeleton.bones[b].parent; p >= 0 && keep[p] && p >= top {
				keep[b] = true
			}
		}
		bones := make([dynamic]int, allocator)
		for x, i in keep {
			if x {
				append(&bones, i)
			}
		}
		tracks[k] = {name = skeleton.bones[top].name, root = top, bones = bones[:]}
	}
	return tracks
}

// A track's own skeleton: its bones in order, parents re-indexed.
track_skeleton :: proc(skeleton: Skeleton, track: Skeleton_Track, allocator := context.allocator) -> Skeleton {
	out := skeleton
	out.bones = make([]Bone, len(track.bones), allocator)
	index := make(map[int]int, len(track.bones), context.temp_allocator)
	for b, i in track.bones {
		index[b] = i
	}
	for b, i in track.bones {
		bone := skeleton.bones[b]
		if bone.parent >= 0 {
			bone.parent = index[bone.parent] or_else -1
		}
		out.bones[i] = bone
	}
	return out
}

// A clip on the whole skeleton cut down to one track's bones.
track_clip :: proc(clip: Clip, track: Skeleton_Track, allocator := context.allocator) -> Clip {
	n := len(track.bones)
	out := clip
	out.bone_count = n
	out.translations = make([][3]f32, clip.frames * n, allocator)
	out.rotations = make([]quaternion128, clip.frames * n, allocator)
	out.scales = make([][3]f32, clip.frames * n, allocator)
	for f in 0 ..< clip.frames {
		for b, i in track.bones {
			from, to := f * clip.bone_count + b, f * n + i
			out.translations[to] = clip.translations[from]
			out.rotations[to] = clip.rotations[from]
			out.scales[to] = clip.scales[from]
		}
	}
	return out
}

// Two skeletons with the same bones: names, parents and rests.
same_rig :: proc(a, b: Skeleton) -> bool {
	if len(a.bones) != len(b.bones) {
		return false
	}
	for x, i in a.bones {
		y := b.bones[i]
		if x.name != y.name || x.parent != y.parent || x.rest != y.rest {
			return false
		}
	}
	return true
}
