package domain

import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:mem/virtual"
import "core:simd"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"

import "../formats/model"

// Step 6, patch matching (Chen 2025, Motion2Motion): motion between body plans
// whose limbs do not correspond. The source clip is projected onto the
// target's dimensions through a few bone pairs, the dimensions no pair drives
// are filled with seeded noise, and the result is rebuilt from the target's own
// example clips: each sliding window of frames is replaced by the example
// window nearest it, overlaps are averaged, and the whole repeats. Every frame
// of the result comes from the examples, so it moves as the target moves.
//
// A frame is the 6D rotation of every bone below the hips, the hips' rotation
// with its heading taken out, and the hips' turn rate and velocity in their
// own heading frame (body heights per second): what the clip does, not where
// it faces.

// A source bone whose motion drives a target bone.
Bone_Pair :: struct {
	source: int,
	target: int,
}

// What a pair's motion is measured from: the bone's mean pose over its clips
// (robust to rest poses that differ, a T-posed arm onto a hanging leg) or its
// rest.
Patch_Reference :: enum u8 {
	Mean,
	Rest,
}

Patch_Options :: struct {
	// Frames in a window, and frames between the starts of consecutive ones.
	patch_frames:    int,
	stride:          int,
	// Times the whole clip is rebuilt, each from the last.
	iterations:      int,
	// Shares of the distance between windows: the dimensions a pair drives,
	// and the rest.
	mapped_weight:   f32,
	unmapped_weight: f32,
	// Spread of the starting noise in undriven dimensions, as a multiple of
	// each dimension's spread over the examples; 0 starts them at its mean.
	noise_scale:     f32,
	seed:            u64,
	// How much the hips' velocity (body heights per second) and turn rate
	// (radians per second) count against the rotations' 6D components.
	velocity_scale:  f32,
	turn_scale:      f32,
	reference:       Patch_Reference,
	// An example whose last pose is within this many of its average
	// frame-to-frame steps of its first is a loop: its windows run on round
	// its end. 0 never wraps.
	loop_tolerance:  f32,
	// Threads besides the caller's that search windows; 0 searches on the
	// caller's alone.
	threads:         int,
	// Bone pairs a user picked (source bone, target bone), ahead of those
	// patch_correspondences finds: a user's pair wins for its target bone.
	pairs:           []Bone_Pair,
	// Target bones no found pair may drive (pairs a user removed); a pair
	// the user picked still may.
	unpaired:        []int,
}

PATCH_DEFAULTS :: Patch_Options {
	patch_frames    = 11,
	stride          = 1,
	iterations      = 3,
	mapped_weight   = 0.85,
	unmapped_weight = 0.15,
	noise_scale     = 1,
	seed            = 1,
	velocity_scale  = 1,
	turn_scale      = 1,
	reference       = .Mean,
	loop_tolerance  = 2,
	threads         = 0,
}

Patch_Input :: struct {
	source:         Skeleton,
	source_profile: Body_Profile,
	// On the source skeleton; the result has its frames and frame rate.
	clip:           Clip,
	target:         Skeleton,
	target_profile: Body_Profile,
	// On the target skeleton, at any frame rate.
	examples:       []Clip,
	pairs:          []Bone_Pair,
}

// How the matching went, for review.
Patch_Report :: struct {
	// Dimensions per frame, those driven by a pair, and the window used.
	dimensions:     int,
	mapped:         int,
	pairs:          int,
	window:         int,
	example_frames: int,
	// Mean weighted distance of each window to its match in the last round.
	distance:       f32,
	// Why the pass left the clip as it was; "" when it ran.
	error:          string,
}

// The pipeline's Patch_Match pass: rebuilds the clip from job.source_clip and
// the target's examples (job.examples), through the pairs patch_pairs gives.
// With no examples it leaves the clip as it is and says why.
patch_match_pass :: proc(job: ^Retarget_Job, clip: ^Clip, report: ^Retarget_Report) {
	found := patch_correspondences(job.source, job.source_profile, job.source_mapping, job.target, job.target_profile, job.target_mapping, context.temp_allocator)
	pairs := patch_pairs(found, job.options.patch_match, context.temp_allocator)
	input := Patch_Input {
		source         = job.source,
		source_profile = job.source_profile,
		clip           = job.source_clip,
		target         = job.target,
		target_profile = job.target_profile,
		examples       = job.examples,
		pairs          = pairs,
	}
	result, r, error := patch_match(input, job.options.patch_match, context.temp_allocator)
	r.error = error
	report.patch_match = r
	if error != "" || result.frames != clip.frames || result.bone_count != clip.bone_count {
		return
	}
	copy(clip.translations, result.translations)
	copy(clip.rotations, result.rotations)
	copy(clip.scales, result.scales)
}

// The pairs patch matching uses: the user's (options.pairs), then those found
// whose target bone the user neither paired nor unpaired.
patch_pairs :: proc(found: []Bone_Pair, options: Patch_Options, allocator := context.allocator) -> []Bone_Pair {
	pairs := make([dynamic]Bone_Pair, 0, len(options.pairs) + len(found), allocator)
	append(&pairs, ..options.pairs)
	next: for p in found {
		for q in options.pairs {
			if q.target == p.target {
				continue next
			}
		}
		for t in options.unpaired {
			if t == p.target {
				continue next
			}
		}
		append(&pairs, p)
	}
	return pairs[:]
}

// Rebuilds input.clip on the target from its examples (see above). Every
// bone below the hips takes rotations from the examples and keeps its rest
// offset (or, where the examples move it, theirs), so bone lengths hold;
// bones above the hips stay at rest.
patch_match :: proc(input: Patch_Input, options: Patch_Options, allocator := context.allocator) -> (result: Clip, report: Patch_Report, error: string) {
	n := input.clip.frames
	nt, ns := len(input.target.bones), len(input.source.bones)
	if n <= 0 || input.clip.bone_count <= 0 || nt == 0 || ns == 0 {
		return {}, {}, "patch matching needs a source clip with frames and two skeletons"
	}
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {
		return {}, {}, "out of memory"
	}
	defer virtual.arena_destroy(&arena)
	scratch := virtual.arena_allocator(&arena)
	context.allocator = scratch

	fps := input.clip.fps > 0 ? input.clip.fps : 30
	examples := make([dynamic]Clip)
	total, longest := 0, 0
	for e in input.examples {
		if e.frames > 0 && e.bone_count > 0 {
			r := resample(e, fps)
			append(&examples, r)
			total += r.frames
			longest = max(longest, r.frames)
		}
	}
	if total == 0 {
		return {}, {}, "patch matching needs at least one example clip on the target"
	}
	window := clamp(options.patch_frames, 1, min(n, longest))
	stride := max(options.stride, 1)
	scale_velocity, scale_turn := options.velocity_scale, options.turn_scale

	tf, sf := frame_of(input.target_profile), frame_of(input.source_profile)
	t_hips, s_hips := hips_of(input.target, input.target_profile), hips_of(input.source, input.source_profile)
	t_height, s_height := body_height(input.target_profile), body_height(input.source_profile)
	t_rest, s_rest := make([]Transform, nt), make([]Transform, ns)
	model.rest_world(input.target, t_rest)
	model.rest_world(input.source, s_rest)

	// Columns: the hips' ten first, then six per bone below them.
	column := make([]int, nt)
	slice.fill(column, -1)
	above := make([]bool, nt)
	for b := t_hips; b >= 0; b = input.target.bones[b].parent {
		above[b] = true
	}
	dims := ROOT_DIMS
	for b in 0 ..< nt {
		if !above[b] {
			column[b] = dims
			dims += 6
		}
	}
	width := (dims + LANES - 1) / LANES * LANES

	source_of := make([]int, nt)
	slice.fill(source_of, -1)
	for p in input.pairs {
		if p.source >= 0 && p.source < ns && p.target >= 0 && p.target < nt && source_of[p.target] < 0 {
			source_of[p.target] = p.source
		}
	}
	mapped := make([]bool, dims)
	// The source's hips always give the turn rate and velocity.
	for d in 6 ..< ROOT_DIMS {
		mapped[d] = true
	}
	if source_of[t_hips] >= 0 {
		for d in 0 ..< 6 {
			mapped[d] = true
		}
	}
	for b in 0 ..< nt {
		if column[b] >= 0 && source_of[b] >= 0 {
			for d in 0 ..< 6 {
				mapped[column[b] + d] = true
			}
		}
	}

	// ---- the examples' frames ----
	// Bones below the hips whose offsets the examples move (a leg's root
	// swaying on the hips) carry them as the examples do; the rest keep
	// their rest offset.
	carry := CARRY_BONES
	moving := make([]int, nt)
	slice.fill(moving, -1)
	for b in 0 ..< nt {
		if column[b] < 0 {
			continue
		}
		rest := input.target.bones[b].rest.translation
		moves := false
		for e in examples {
			for f in 0 ..< e.frames {
				if b < e.bone_count && linalg.length(e.translations[f * e.bone_count + b] - rest) > 1e-4 * t_height {
					moves = true
					break
				}
			}
		}
		if moves {
			moving[b] = carry
			carry += 3
		}
	}
	// Room for each loop's first window - 1 frames again after its end.
	capacity := total + len(examples) * (window - 1)
	features := make_aligned(capacity * width)
	carried := make([]f32, capacity * carry)
	t_ref := make([]quaternion128, nt)
	world := make([]Transform, max(nt, ns))
	headings := make([]f32, max(longest, n))
	positions := make([][3]f32, max(longest, n))
	ends := make([]int, capacity)
	at := 0
	for e in examples {
		last: f32 = 0
		for f in 0 ..< e.frames {
			global_pose(input.target, e, f, world[:nt])
			angle, ok := heading(world[t_hips].rotation, t_rest[t_hips].rotation, tf)
			headings[f] = ok ? angle : last
			last = headings[f]
			positions[f] = world[t_hips].translation
			unturn := conj(yaw(headings[f], tf.up))
			if options.reference == .Mean {
				for b in 0 ..< nt {
					accumulate(&t_ref[b], unturn * world[b].rotation)
				}
			}
			row := features[(at + f) * width:]
			put_6d(row, unturn * world[t_hips].rotation)
			base := f * e.bone_count
			for b in 0 ..< nt {
				if c := column[b]; c >= 0 {
					put_6d(row[c:], b < e.bone_count ? e.rotations[base + b] : input.target.bones[b].rest.rotation)
				}
			}
		}
		for f in 0 ..< e.frames {
			turn, velocity := motion(headings[:e.frames], positions[:e.frames], f, fps, tf)
			row := features[(at + f) * width:]
			row[6] = turn * scale_turn
			row[7], row[8], row[9] = velocity.x / t_height * scale_velocity, velocity.y / t_height * scale_velocity, velocity.z / t_height * scale_velocity
			kept := carried[(at + f) * carry:][:carry]
			kept[CARRY_HEIGHT], kept[CARRY_TURN], kept[CARRY_FORWARD], kept[CARRY_LEFT] = linalg.dot(positions[f], tf.up), turn, velocity.x, velocity.y
			for b in 0 ..< nt {
				if o := moving[b]; o >= 0 {
					offset := b < e.bone_count ? e.translations[f * e.bone_count + b] : input.target.bones[b].rest.translation
					kept[o], kept[o + 1], kept[o + 2] = offset.x, offset.y, offset.z
				}
			}
		}
		frames := e.frames
		if from, loops := loop_start(features[at * width:], e.frames, width, dims, options.loop_tolerance); loops {
			extra := min(window - 1, e.frames - from)
			for k in 0 ..< extra {
				copy(features[(at + frames + k) * width:][:width], features[(at + from + k) * width:][:width])
				copy(carried[(at + frames + k) * carry:][:carry], carried[(at + from + k) * carry:][:carry])
			}
			frames += extra
		}
		for f in 0 ..< frames {
			ends[at + f] = at + frames
		}
		at += frames
	}
	example_frames := total
	total = at
	for b in 0 ..< nt {
		t_ref[b] = options.reference == .Mean ? mean_or(t_ref[b], t_rest[b].rotation) : t_rest[b].rotation
	}

	// ---- the source projected onto the target ----
	s_tilde := make([]quaternion128, n * ns)
	s_ref := make([]quaternion128, ns)
	{
		last: f32 = 0
		for f in 0 ..< n {
			global_pose(input.source, input.clip, f, world[:ns])
			angle, ok := heading(world[s_hips].rotation, s_rest[s_hips].rotation, sf)
			headings[f] = ok ? angle : last
			last = headings[f]
			positions[f] = world[s_hips].translation
			unturn := conj(yaw(headings[f], sf.up))
			for b in 0 ..< ns {
				q := unturn * world[b].rotation
				s_tilde[f * ns + b] = q
				if options.reference == .Mean {
					accumulate(&s_ref[b], q)
				}
			}
		}
		for b in 0 ..< ns {
			s_ref[b] = options.reference == .Mean ? mean_or(s_ref[b], s_rest[b].rotation) : s_rest[b].rotation
		}
	}
	align := alignment(sf, tf)
	query := make([]f32, n * width)
	poses := make([]quaternion128, nt)
	for f in 0 ..< n {
		for b in 0 ..< nt {
			parent := input.target.bones[b].parent
			if s := source_of[b]; s >= 0 {
				delta := s_tilde[f * ns + s] * conj(s_ref[s])
				poses[b] = align * delta * conj(align) * t_ref[b]
			} else if parent < 0 {
				poses[b] = t_ref[b]
			} else {
				poses[b] = poses[parent] * conj(t_ref[parent]) * t_ref[b]
			}
		}
		row := query[f * width:]
		hips := poses[t_hips]
		if angle, ok := heading(hips, t_rest[t_hips].rotation, tf); ok {
			hips = conj(yaw(angle, tf.up)) * hips
		}
		put_6d(row, hips)
		for b in 0 ..< nt {
			if c := column[b]; c >= 0 {
				parent := input.target.bones[b].parent
				put_6d(row[c:], parent < 0 ? poses[b] : conj(poses[parent]) * poses[b])
			}
		}
		turn, velocity := motion(headings[:n], positions[:n], f, fps, sf)
		row[6] = turn * scale_turn
		row[7], row[8], row[9] = velocity.x / s_height * scale_velocity, velocity.y / s_height * scale_velocity, velocity.z / s_height * scale_velocity
	}
	start_heading := headings[0]
	start_position := [2]f32{linalg.dot(positions[0], sf.forward), linalg.dot(positions[0], sf.left)} * (t_height / s_height)

	// ---- weights, and the examples weighted once ----
	mapped_count := 0
	for m in mapped {
		mapped_count += int(m)
	}
	free_count := dims - mapped_count
	weight := make([]f32, width)
	for d in 0 ..< dims {
		w := mapped[d] ? options.mapped_weight / f32(max(mapped_count, 1)) : options.unmapped_weight / f32(max(free_count, 1))
		weight[d] = math.sqrt(max(w, 0))
	}
	weighted := make_aligned(total * width)
	norms := make([]f32, total)
	for j in 0 ..< total {
		row, out := features[j * width:][:width], weighted[j * width:][:width]
		sum: f32 = 0
		for d in 0 ..< width {
			out[d] = row[d] * weight[d]
			sum += out[d] * out[d]
		}
		norms[j] = sum
	}
	positions_count := total - window + 1
	window_norms := make([]f32, positions_count)
	for j in 0 ..< positions_count {
		if j + window > ends[j] {
			window_norms[j] = math.INF_F32
			continue
		}
		sum: f32 = 0
		for p in 0 ..< window {
			sum += norms[j + p]
		}
		window_norms[j] = sum
	}

	// ---- the starting guess: the source where pairs drive, noise elsewhere ----
	current := make([]f32, n * width)
	{
		mean, spread := make([]f32, dims), make([]f32, dims)
		for j in 0 ..< total {
			for d in 0 ..< dims {
				mean[d] += features[j * width + d]
			}
		}
		for d in 0 ..< dims {
			mean[d] /= f32(total)
		}
		for j in 0 ..< total {
			for d in 0 ..< dims {
				x := features[j * width + d] - mean[d]
				spread[d] += x * x
			}
		}
		rng := Rng{options.seed}
		for f in 0 ..< n {
			for d in 0 ..< dims {
				if !mapped[d] {
					current[f * width + d] = mean[d] + options.noise_scale * math.sqrt(spread[d] / f32(total)) * gaussian(&rng)
				}
			}
		}
	}

	// ---- rounds of matching ----
	starts := make([dynamic]int)
	for i := 0; i + window <= n; i += stride {
		append(&starts, i)
	}
	if starts[len(starts) - 1] != n - window {
		append(&starts, n - window)
	}
	workers := max(options.threads, 0)
	blocks := (len(starts) + BLOCK - 1) / BLOCK
	workers = min(workers, blocks - 1)
	rows := (BLOCK - 1) * stride + window
	search := Search {
		query          = make_aligned(n * width),
		examples       = weighted,
		width          = width,
		total          = total,
		window         = window,
		starts         = starts[:],
		window_norms   = window_norms,
		best           = make([]int, len(starts)),
		distance       = make([]f32, len(starts)),
		gram           = make([][]f32, workers + 1),
		sums           = make([][]f32, workers + 1),
	}
	for w in 0 ..< workers + 1 {
		search.gram[w] = make([]f32, rows * total)
		search.sums[w] = make([]f32, positions_count)
	}
	sum_rows := make([]f32, n * width)
	sum_carried := make([]f32, n * carry)
	out_carried := make([]f32, n * carry)
	counts := make([]f32, n)
	threads := make([]^thread.Thread, workers)
	for _ in 0 ..< max(options.iterations, 1) {
		for f in 0 ..< n {
			for d in 0 ..< dims {
				i := f * width + d
				search.query[i] = (mapped[d] ? query[i] : current[i]) * weight[d]
			}
		}
		search.next, search.worker = 0, 0
		for &t in threads {
			t = thread.create_and_start_with_poly_data(&search, search_windows)
		}
		search_windows(&search)
		for t in threads {
			thread.join(t)
			thread.destroy(t)
		}
		slice.zero(sum_rows)
		slice.zero(sum_carried)
		slice.zero(counts)
		for i, k in starts {
			j := search.best[k]
			for p in 0 ..< window {
				to, from := sum_rows[(i + p) * width:][:dims], features[(j + p) * width:][:dims]
				for d in 0 ..< dims {
					to[d] += from[d]
				}
				to_kept, from_kept := sum_carried[(i + p) * carry:][:carry], carried[(j + p) * carry:][:carry]
				for d in 0 ..< carry {
					to_kept[d] += from_kept[d]
				}
				counts[i + p] += 1
			}
		}
		for f in 0 ..< n {
			inverse := 1 / counts[f]
			for d in 0 ..< dims {
				current[f * width + d] = sum_rows[f * width + d] * inverse
			}
			for d in 0 ..< carry {
				out_carried[f * carry + d] = sum_carried[f * carry + d] * inverse
			}
		}
	}
	for k in 0 ..< len(starts) {
		report.distance += search.distance[k]
	}
	report.distance /= f32(len(starts))
	report.dimensions, report.mapped, report.window, report.example_frames = dims, mapped_count, window, example_frames
	for s in source_of {
		report.pairs += int(s >= 0)
	}

	// ---- the clip ----
	context.allocator = allocator
	result = Clip {
		name         = input.clip.name,
		fps          = fps,
		frames       = n,
		bone_count   = nt,
		translations = make([][3]f32, n * nt),
		rotations    = make([]quaternion128, n * nt),
		scales       = make([][3]f32, n * nt),
	}
	hips_parent := input.target.bones[t_hips].parent
	unparent := hips_parent >= 0 ? model.transform_inverse(t_rest[hips_parent]) : TRANSFORM_IDENTITY
	turned := start_heading
	ground := tf.forward * start_position.x + tf.left * start_position.y
	for f in 0 ..< n {
		row := current[f * width:]
		base := f * nt
		for bone, b in input.target.bones {
			result.translations[base + b], result.rotations[base + b], result.scales[base + b] = bone.rest.translation, bone.rest.rotation, bone.rest.scale
			if c := column[b]; c >= 0 {
				result.rotations[base + b] = from_6d(row[c:])
			}
			if o := moving[b]; o >= 0 {
				result.translations[base + b] = {out_carried[f * carry + o], out_carried[f * carry + o + 1], out_carried[f * carry + o + 2]}
			}
		}
		c := out_carried[f * carry:][:carry]
		hips := Transform{ground + tf.up * c[CARRY_HEIGHT], yaw(turned, tf.up) * from_6d(row[:6]), t_rest[t_hips].scale}
		local := model.transform_mul(unparent, hips)
		result.translations[base + t_hips], result.rotations[base + t_hips] = local.translation, linalg.normalize(local.rotation)
		ground += model.rotate(yaw(turned, tf.up), tf.forward * c[CARRY_FORWARD] + tf.left * c[CARRY_LEFT]) / fps
		turned += c[CARRY_TURN] / fps
	}
	return result, report, ""
}

// Bone pairs between two body plans: bones playing the same humanoid role
// first, then the trunks spread over each other, then limbs of the same role
// and side one to one from the rear (a humanoid's legs onto a quadruped's back
// legs; its front legs and the humanoid's arms stay unpaired, so the examples
// alone set their phase), bone by bone from the limb's root. A shoulder
// girdle (a clavicle) on one side only is skipped. Users add other pairs
// (arms onto front legs) ahead of these.
patch_correspondences :: proc(source: Skeleton, source_profile: Body_Profile, source_mapping: Bone_Mapping, target: Skeleton, target_profile: Body_Profile, target_mapping: Bone_Mapping, allocator := context.allocator) -> []Bone_Pair {
	ns, nt := len(source.bones), len(target.bones)
	from := make([]int, nt, context.temp_allocator)
	slice.fill(from, -1)
	for role in Role {
		s, t := source_mapping.bones[role], target_mapping.bones[role]
		if s >= 0 && s < ns && t >= 0 && t < nt && from[t] < 0 {
			from[t] = s
		}
	}
	source_trunk, target_trunk := trunk_bones(source_profile), trunk_bones(target_profile)
	spread(source_trunk, target_trunk, from)
	source_limbs := ordered_limbs(source, source_profile, source_trunk)
	target_limbs := ordered_limbs(target, target_profile, target_trunk)
	for t, rank_t in target_limbs {
		group := limb_group(target_profile.limbs[t])
		if group < 0 {
			continue
		}
		ranks, rank := 0, 0
		for other, k in target_limbs {
			if limb_group(target_profile.limbs[other]) == group {
				if k < rank_t {
					rank += 1
				}
				ranks += 1
			}
		}
		candidates := make([dynamic]int, context.temp_allocator)
		for s in source_limbs {
			if limb_group(source_profile.limbs[s]) == group {
				append(&candidates, s)
			}
		}
		if rank >= len(candidates) {
			continue
		}
		pick := rank
		s_chain, t_chain := source_profile.limbs[candidates[pick]].chain.bones, target_profile.limbs[t].chain.bones
		if len(s_chain) == 0 || len(t_chain) == 0 {
			continue
		}
		s_girdle, t_girdle := is_girdle(source_mapping, s_chain[0]), is_girdle(target_mapping, t_chain[0])
		if s_girdle && !t_girdle {
			s_chain = s_chain[1:]
		} else if t_girdle && !s_girdle {
			t_chain = t_chain[1:]
		}
		for k in 0 ..< min(len(s_chain), len(t_chain)) {
			if s_chain[k] < ns && t_chain[k] < nt && from[t_chain[k]] < 0 {
				from[t_chain[k]] = s_chain[k]
			}
		}
	}
	pairs := make([dynamic]Bone_Pair, allocator)
	for s, t in from {
		if s >= 0 {
			append(&pairs, Bone_Pair{s, t})
		}
	}
	return pairs[:]
}

// ---- internals ----

@(private = "file")
ROOT_DIMS :: 10

@(private = "file")
LANES :: 8

@(private = "file")
V :: #simd[LANES]f32

// Windows one worker searches at a time: their frames' dot products with every
// example frame are computed once for the block.
@(private = "file")
BLOCK :: 32

// What the examples' frames carry into the result rather than match on: the
// hips' height above the ground, turn rate (radians per second) and velocity
// in the heading frame (skeleton units per second), then the offsets of the
// bones the examples move.
@(private = "file")
CARRY_HEIGHT :: 0
@(private = "file")
CARRY_TURN :: 1
@(private = "file")
CARRY_FORWARD :: 2
@(private = "file")
CARRY_LEFT :: 3
@(private = "file")
CARRY_BONES :: 4

@(private = "file")
Search :: struct {
	// Weighted frames, width floats each, 32-byte aligned.
	query:        []f32,
	examples:     []f32,
	width:        int,
	total:        int,
	window:       int,
	starts:       []int,
	// Sum of the squared weighted frames of each example window; infinite
	// for windows across two clips.
	window_norms: []f32,
	best:         []int,
	distance:     []f32,
	// Per worker: dot products of a block's frames with every example frame,
	// and the window sums of one query window.
	gram:         [][]f32,
	sums:         [][]f32,
	next:         int,
	worker:       int,
}

@(private = "file")
search_windows :: proc(s: ^Search) {
	id := sync.atomic_add(&s.worker, 1)
	gram, sums := s.gram[id], s.sums[id]
	count := len(s.window_norms)
	for {
		block := sync.atomic_add(&s.next, 1)
		first := block * BLOCK
		if first >= len(s.starts) {
			return
		}
		last := min(first + BLOCK, len(s.starts))
		r0, r1 := s.starts[first], s.starts[last - 1] + s.window
		dot_rows(s.query[r0 * s.width:r1 * s.width], r1 - r0, s.examples, s.total, s.width, gram)
		for k in first ..< last {
			i := s.starts[k]
			slice.zero(sums)
			for p in 0 ..< s.window {
				row := gram[(i - r0 + p) * s.total + p:][:count]
				for j in 0 ..< count {
					sums[j] += row[j]
				}
			}
			best, nearest := 0, math.INF_F32
			for j in 0 ..< count {
				d := s.window_norms[j] - 2 * sums[j]
				if d < nearest {
					best, nearest = j, d
				}
			}
			query_norm: f32 = 0
			for x in s.query[i * s.width:(i + s.window) * s.width] {
				query_norm += x * x
			}
			s.best[k], s.distance[k] = best, max(nearest + query_norm, 0)
		}
	}
}

// out[r * count + j] = dot(query row r, example row j), four query rows at a
// time so each example vector loaded serves four.
@(private = "file")
dot_rows :: proc(query: []f32, rows: int, examples: []f32, count, width: int, out: []f32) {
	lanes := width / LANES
	q, e := ([^]V)(raw_data(query)), ([^]V)(raw_data(examples))
	r := 0
	for ; r + 4 <= rows; r += 4 {
		q0, q1, q2, q3 := q[r * lanes:], q[(r + 1) * lanes:], q[(r + 2) * lanes:], q[(r + 3) * lanes:]
		o0, o1, o2, o3 := out[r * count:], out[(r + 1) * count:], out[(r + 2) * count:], out[(r + 3) * count:]
		for j in 0 ..< count {
			x := e[j * lanes:]
			a0, a1, a2, a3: V
			for k in 0 ..< lanes {
				v := x[k]
				a0 += q0[k] * v
				a1 += q1[k] * v
				a2 += q2[k] * v
				a3 += q3[k] * v
			}
			o0[j], o1[j], o2[j], o3[j] = simd.reduce_add_pairs(a0), simd.reduce_add_pairs(a1), simd.reduce_add_pairs(a2), simd.reduce_add_pairs(a3)
		}
	}
	for ; r < rows; r += 1 {
		qr, o := q[r * lanes:], out[r * count:]
		for j in 0 ..< count {
			x := e[j * lanes:]
			a: V
			for k in 0 ..< lanes {
				a += qr[k] * x[k]
			}
			o[j] = simd.reduce_add_pairs(a)
		}
	}
}

@(private = "file")
make_aligned :: proc(count: int) -> []f32 {
	data, _ := mem.make_aligned([]f32, count, 32)
	return data
}

// Up, forward and left (up x forward) as an orthonormal frame.
@(private = "file")
Frame :: struct {
	up, forward, left: [3]f32,
}

@(private = "file")
frame_of :: proc(profile: Body_Profile) -> Frame {
	up := linalg.normalize0(profile.up)
	if up == 0 {
		up = {0, 1, 0}
	}
	forward := linalg.normalize0(profile.forward - up * linalg.dot(profile.forward, up))
	if forward == 0 {
		forward = linalg.normalize0(linalg.cross(up, [3]f32{1, 0, 0}))
		if forward == 0 {
			forward = linalg.normalize0(linalg.cross(up, [3]f32{0, 0, 1}))
		}
	}
	return {up, forward, linalg.cross(up, forward)}
}

// The rotation carrying one frame onto the other.
@(private = "file")
alignment :: proc(from, to: Frame) -> quaternion128 {
	a := matrix[3, 3]f32{
		to.forward.x, to.left.x, to.up.x,
		to.forward.y, to.left.y, to.up.y,
		to.forward.z, to.left.z, to.up.z,
	}
	b := matrix[3, 3]f32{
		from.forward.x, from.forward.y, from.forward.z,
		from.left.x, from.left.y, from.left.z,
		from.up.x, from.up.y, from.up.z,
	}
	return linalg.normalize(linalg.quaternion_from_matrix3_f32(a * b))
}

@(private = "file")
hips_of :: proc(skeleton: Skeleton, profile: Body_Profile) -> int {
	if len(profile.trunk) > 0 && len(profile.trunk[0].bones) > 0 {
		if b := profile.trunk[0].bones[0]; b >= 0 && b < len(skeleton.bones) {
			return b
		}
	}
	return 0
}

@(private = "file")
body_height :: proc(profile: Body_Profile) -> f32 {
	return profile.height > 1e-6 ? profile.height : 1
}

// The angle about up from the rest heading to where a bone faces now; false
// when it faces straight up or down.
@(private = "file")
heading :: proc(rotation, rest: quaternion128, frame: Frame) -> (angle: f32, ok: bool) {
	d := model.rotate(rotation * conj(rest), frame.forward)
	x, y := linalg.dot(d, frame.forward), linalg.dot(d, frame.left)
	if x * x + y * y < 1e-6 {
		return 0, false
	}
	return math.atan2(y, x), true
}

@(private = "file")
yaw :: proc(angle: f32, up: [3]f32) -> quaternion128 {
	return linalg.quaternion_angle_axis_f32(angle, up)
}

// Turn rate and velocity (forward, left, up) in the heading frame of frame
// f, from f to the next frame (the last frame repeats the one before).
@(private = "file")
motion :: proc(headings: []f32, positions: [][3]f32, f: int, fps: f32, frame: Frame) -> (turn: f32, velocity: [3]f32) {
	if len(headings) < 2 {
		return
	}
	g := min(f, len(headings) - 2)
	a := headings[g + 1] - headings[g]
	turn = (a - math.TAU * math.round(a / math.TAU)) * fps
	v := model.rotate(conj(yaw(headings[g], frame.up)), (positions[g + 1] - positions[g]) * fps)
	return turn, {linalg.dot(v, frame.forward), linalg.dot(v, frame.left), linalg.dot(v, frame.up)}
}

// A rotation's first two matrix columns.
@(private = "file")
put_6d :: #force_inline proc(row: []f32, q: quaternion128) {
	x, y := model.rotate(q, {1, 0, 0}), model.rotate(q, {0, 1, 0})
	row[0], row[1], row[2], row[3], row[4], row[5] = x.x, x.y, x.z, y.x, y.y, y.z
}

@(private = "file")
from_6d :: proc(v: []f32) -> quaternion128 {
	a := linalg.normalize0([3]f32{v[0], v[1], v[2]})
	c1 := [3]f32{v[3], v[4], v[5]}
	b := linalg.normalize0(c1 - a * linalg.dot(a, c1))
	if a == 0 || b == 0 {
		return 1
	}
	c := linalg.cross(a, b)
	m := matrix[3, 3]f32{
		a.x, b.x, c.x,
		a.y, b.y, c.y,
		a.z, b.z, c.z,
	}
	return linalg.normalize(linalg.quaternion_from_matrix3_f32(m))
}

// Adds q to a running sum on the sum's side of the double cover.
@(private = "file")
accumulate :: #force_inline proc(sum: ^quaternion128, q: quaternion128) {
	if sum.x * q.x + sum.y * q.y + sum.z * q.z + sum.w * q.w < 0 {
		sum^ -= q
	} else {
		sum^ += q
	}
}

@(private = "file")
mean_or :: proc(sum, fallback: quaternion128) -> quaternion128 {
	length := math.sqrt(sum.x * sum.x + sum.y * sum.y + sum.z * sum.z + sum.w * sum.w)
	return length > 1e-6 ? sum / quaternion128(length) : fallback
}

// A clip at another frame rate, its frames blended from the nearest two.
@(private = "file")
resample :: proc(clip: Clip, fps: f32) -> Clip {
	if clip.fps <= 0 || abs(clip.fps - fps) < 1e-3 {
		return clip
	}
	frames := max(int(math.round(f32(clip.frames - 1) * fps / clip.fps)) + 1, 1)
	nb := clip.bone_count
	out := Clip {
		name         = clip.name,
		fps          = fps,
		frames       = frames,
		bone_count   = nb,
		translations = make([][3]f32, frames * nb),
		rotations    = make([]quaternion128, frames * nb),
		scales       = make([][3]f32, frames * nb),
	}
	pose := make([]Transform, nb)
	for f in 0 ..< frames {
		model.clip_pose(clip, f32(f) / fps, pose)
		for p, b in pose {
			out.translations[f * nb + b], out.rotations[f * nb + b], out.scales[f * nb + b] = p.translation, p.rotation, p.scale
		}
	}
	return out
}

// SplitMix64 with Box-Muller: the same noise from a seed on every platform.
@(private = "file")
Rng :: struct {
	state: u64,
}

@(private = "file")
gaussian :: proc(r: ^Rng) -> f32 {
	next :: proc(r: ^Rng) -> f64 {
		r.state += 0x9E3779B97F4A7C15
		z := r.state
		z = (z ~ (z >> 30)) * 0xBF58476D1CE4E5B9
		z = (z ~ (z >> 27)) * 0x94D049BB133111EB
		return f64((z ~ (z >> 31)) >> 11) * (1.0 / 9007199254740992.0)
	}
	u := 1 - next(r)
	v := next(r)
	return f32(math.sqrt(-2 * math.ln(u)) * math.cos(math.TAU * v))
}

// The trunk's bones from the hips to the head.
@(private = "file")
trunk_bones :: proc(profile: Body_Profile) -> []int {
	bones := make([dynamic]int, context.temp_allocator)
	for chain in profile.trunk {
		append(&bones, ..chain.bones)
	}
	return bones[:]
}

// Pairs every target bone with the source bone at the same fraction along.
@(private = "file")
spread :: proc(source, target: []int, from: []int) {
	if len(source) == 0 {
		return
	}
	for t, k in target {
		s := len(target) == 1 ? 0 : int(math.round(f32(k * (len(source) - 1)) / f32(len(target) - 1)))
		if t >= 0 && t < len(from) && from[t] < 0 {
			from[t] = source[s]
		}
	}
}

// Limb indices ordered from the hips end of the trunk to the head, by the
// trunk bone each leaves from.
@(private = "file")
ordered_limbs :: proc(skeleton: Skeleton, profile: Body_Profile, trunk: []int) -> []int {
	Entry :: struct {
		limb:   int,
		attach: int,
	}
	entries := make([]Entry, len(profile.limbs), context.temp_allocator)
	for limb, i in profile.limbs {
		attach := -1
		if len(limb.chain.bones) > 0 {
			for b := limb.chain.bones[0]; b >= 0 && b < len(skeleton.bones) && attach < 0; b = skeleton.bones[b].parent {
				if k, found := slice.linear_search(trunk, b); found {
					attach = k
				}
			}
		}
		entries[i] = {i, attach}
	}
	slice.stable_sort_by(entries, proc(a, b: Entry) -> bool {return a.attach < b.attach})
	order := make([]int, len(entries), context.temp_allocator)
	for e, i in entries {
		order[i] = e.limb
	}
	return order
}

// Limbs that may stand in for each other: the same role and side (left,
// right or middle). -1 for limbs never paired.
@(private = "file")
limb_group :: proc(limb: Limb) -> int {
	if limb.role == .Other {
		return -1
	}
	side := strings.contains(limb.slot, "left") ? 0 : strings.contains(limb.slot, "right") ? 1 : 2
	return side * len(Limb_Role) + int(limb.role)
}

@(private = "file")
is_girdle :: proc(mapping: Bone_Mapping, bone: int) -> bool {
	return bone >= 0 && (mapping.bones[.Clavicle_L] == bone || mapping.bones[.Clavicle_R] == bone)
}

// Where a looping example goes on after its last frame: frame 1 when its last
// pose repeats its first, frame 0 when it is one step short of it; false for
// a clip that does not loop (or stands still). Poses are compared on their
// rotations, not the hips' velocity and turn.
@(private = "file")
loop_start :: proc(rows: []f32, frames, width, dims: int, tolerance: f32) -> (from: int, loops: bool) {
	if tolerance <= 0 || frames < 3 {
		return 0, false
	}
	distance :: proc(rows: []f32, a, b, width, dims: int) -> (sum: f32) {
		for d in 0 ..< dims {
			if d < 6 || d >= ROOT_DIMS {
				x := rows[a * width + d] - rows[b * width + d]
				sum += x * x
			}
		}
		return math.sqrt(sum)
	}
	step: f32 = 0
	for f in 1 ..< frames {
		step += distance(rows, f - 1, f, width, dims)
	}
	step /= f32(frames - 1)
	closing := distance(rows, frames - 1, 0, width, dims)
	switch {
	case step <= 1e-6:
		return 0, false
	case closing < 0.25 * step:
		return 1, true
	case closing < tolerance * step:
		return 0, true
	}
	return 0, false
}
