package domain

import "base:runtime"
import "core:math"
import "core:math/linalg"
import "core:sync"

import "../formats/model"

// Step 5 by Retarget Guard (retarget_guard.odin): the target's pack is built
// from its skinned meshes, skin weights and skeleton, the source's from its
// own when it has a skinned mesh, and the clip after steps 1-2 (or 1-4) is
// run through Layer 1 offline with the full lookahead the method allows,
// a looping clip wrapping round. The source's contacts are kept as the
// method keeps them: from the source's own posed surface (its source_pose).

// Which step 5 the pipeline runs.
Penetration_Method :: enum u8 {
	// Retarget Guard's Layer 1 (this file).
	Guard,
	// The sphere-proxy post-pass (retarget_penetration.odin).
	Legacy,
}

Guard_Options :: struct {
	// Frames of lookahead, 0..5 (the reference's window).
	lookahead:       int,
	// The reference's settings; fps is taken from the clip.
	settings:        Guard_Settings,
	// The source's contacts as toolgun finds them pulled too (besides the
	// method's own rule: a hand resting on a surface for 12 frames).
	source_contacts: bool,
	// The old step 5 on the frames the guard leaves beyond its soft budget
	// by more than residual_depth (metres) or with a source contact open.
	residual:        bool,
	residual_depth:  f64,
	// Frames with a source contact open go to the residual too.
	residual_open:   bool,
}

// What the guard did with a clip.
Guard_Report :: struct {
	// Why it could not run ("" when it ran).
	failed:         string,
	// Whether the source's own surface gave its contacts (else the target's
	// own clip did).
	source_surface: bool,
	// Why the source's own surface could not be used ("" when it was).
	source_failed:  string,
	// Frames corrected, and the largest correction, in degrees.
	solved:         int,
	max_turn:       f32,
	// Frames it left beyond the budget, and with a source contact open,
	// for the residual.
	residual_frames:   int,
	residual_contacts: int,
}

DEFAULT_GUARD :: Guard_Options {
	lookahead       = GUARD_WINDOW - 1,
	settings        = GUARD_SETTINGS,
	source_contacts = true,
	residual        = true,
	residual_depth  = 0.003,
	residual_open   = true,
}

// Step 5 as the pipeline runs it: the method job.options.penetration_method
// names.
penetration_step :: proc(job: ^Retarget_Job, clip: ^Clip, report: ^Retarget_Report) {
	if job.options.penetration_method == .Legacy {
		penetration_pass(job, clip, report)
		return
	}
	guard_pass(job, clip, report)
}

// Toolgun's roles playing the reference's 22 body semantics, in its order.
GUARD_ROLES :: [22]Role{.Hips, .Thigh_L, .Thigh_R, .Spine_1, .Calf_L, .Calf_R, .Spine_2, .Foot_L, .Foot_R, .Spine_3, .Toe_L, .Toe_R, .Neck, .Clavicle_L, .Clavicle_R, .Head, .Upper_Arm_L, .Upper_Arm_R, .Forearm_L, .Forearm_R, .Hand_L, .Hand_R}

// A rig as the guard sees it: its bones, then a joint with no children or
// skin for each semantic the rig has no bone for (a spine of two bones, a
// foot without a toe), so every rig has the 22.
Guard_Rig :: struct {
	character: Guard_Character,
	// The rig's bones (the first joints), and its rest rotations.
	bones:     int,
	rest:      []quaternion128,
	// The skin's joint per mesh vertex start (meshes concatenated in order).
	ok:        bool,
}

guard_rig_free :: proc(rig: ^Guard_Rig, allocator := context.allocator) {
	context.allocator = allocator
	if rig.ok {
		guard_character_free(&rig.character)
	}
	delete(rig.rest)
	rig^ = {}
}

// Metres per unit of a rig: its stated unit, else what makes it as tall as
// a person (1.75 m) given its height in units.
guard_unit :: proc(skeleton: Skeleton, height: f32) -> f64 {
	if skeleton.unit_meters > 0 {
		return f64(skeleton.unit_meters)
	}
	return height > 0 ? 1.75 / f64(height) : 1
}

// Builds the guard's character for a rig from its skinned meshes; ok is
// false (with a reason) when the rig lacks a body role or the mesh gives no
// surface for a body part.
guard_rig_make :: proc(skeleton: Skeleton, meshes: []Mesh, mapping: Bone_Mapping, unit: f64, allocator := context.allocator) -> (rig: Guard_Rig, reason: string) {
	context.allocator = allocator
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = context.allocator == context.temp_allocator)
	n := len(skeleton.bones)
	rest := make([]Transform, n, context.temp_allocator)
	model.rest_world(skeleton, rest)
	roles := GUARD_ROLES
	for r in ([?]Role{.Hips, .Head, .Thigh_L, .Thigh_R, .Calf_L, .Calf_R, .Foot_L, .Foot_R, .Upper_Arm_L, .Upper_Arm_R, .Forearm_L, .Forearm_R, .Hand_L, .Hand_R}) {
		if b := mapping.bones[r]; b < 0 || b >= n {
			return {}, "the rig has no bone for a body role the guard needs"
		}
	}
	// Joints: the rig's bones, then the missing semantics.
	parents := make([dynamic]int, 0, n + 8, context.temp_allocator)
	joints := make([dynamic][3]f32, 0, n + 8, context.temp_allocator)
	basis := make([dynamic][9]f32, 0, n + 8, context.temp_allocator)
	for bone, i in skeleton.bones {
		append(&parents, bone.parent)
		p := rest[i].translation
		append(&joints, [3]f32{f32(f64(p.x) * unit), f32(f64(p.y) * unit), f32(f64(p.z) * unit)})
		m := linalg.matrix3_from_quaternion_f32(rest[i].rotation)
		append(&basis, [9]f32{m[0, 0], m[0, 1], m[0, 2], m[1, 0], m[1, 1], m[1, 2], m[2, 0], m[2, 1], m[2, 2]})
	}
	sem: [22]int
	for k in 0 ..< 22 {
		sem[k] = mapping.bones[roles[k]]
		if sem[k] >= n {
			sem[k] = -1
		}
	}
	virtual :: proc(parents: ^[dynamic]int, joints: ^[dynamic][3]f32, basis: ^[dynamic][9]f32, parent: int, at: [3]f32) -> int {
		append(parents, parent)
		append(joints, at)
		append(basis, basis[parent])
		return len(parents) - 1
	}
	// The trunk: a missing link sits between its nearest present neighbours,
	// a child of the one below.
	TRUNK :: [6]int{0, 3, 6, 9, 12, 15}
	trunk := TRUNK
	for t, ti in trunk {
		if sem[t] >= 0 {
			continue
		}
		below, above := ti - 1, ti + 1
		for sem[trunk[below]] < 0 {
			below -= 1
		}
		for sem[trunk[above]] < 0 {
			above += 1
		}
		a, b := joints[sem[trunk[below]]], joints[sem[trunk[above]]]
		u := f32(ti - below) / f32(above - below)
		sem[t] = virtual(&parents, &joints, &basis, sem[trunk[below]], a + u * (b - a))
	}
	for side in 0 ..< 2 {
		if sem[13 + side] < 0 {
			arm := sem[16 + side]
			parent := parents[arm] >= 0 ? parents[arm] : sem[9]
			sem[13 + side] = virtual(&parents, &joints, &basis, parent, joints[arm])
		}
		if sem[10 + side] < 0 {
			foot := sem[7 + side]
			sem[10 + side] = virtual(&parents, &joints, &basis, foot, joints[foot])
		}
	}
	// The skin: every skinned mesh, in metres.
	body: Guard_Body
	body.parents = parents[:]
	body.rest_joints = joints[:]
	body.rest_basis = basis[:]
	body.semantic = sem
	nv, nf := 0, 0
	for m in meshes {
		if len(m.joints) == len(m.positions) && len(m.weights) == len(m.positions) && len(m.positions) > 0 {
			nv += len(m.positions)
			nf += len(m.indices) / 3
		}
	}
	if nv == 0 {
		return {}, "the rig has no skinned mesh"
	}
	body.vertices = make([][3]f32, nv, context.temp_allocator)
	body.faces = make([][3]int, nf, context.temp_allocator)
	body.influence_start = make([]int, nv + 1, context.temp_allocator)
	body.influence_joint = make([]int, nv * 4, context.temp_allocator)
	body.influence_weight = make([]f64, nv * 4, context.temp_allocator)
	v, f, z := 0, 0, 0
	for m in meshes {
		if len(m.joints) != len(m.positions) || len(m.weights) != len(m.positions) || len(m.positions) == 0 {
			continue
		}
		base := v
		for p, i in m.positions {
			body.vertices[v] = {f32(f64(p.x) * unit), f32(f64(p.y) * unit), f32(f64(p.z) * unit)}
			body.influence_start[v] = z
			// Joints ascending, as the reference's dense rows are.
			order := [4]int{0, 1, 2, 3}
			for a in 1 ..< 4 {
				for b := a; b > 0 && m.joints[i][order[b]] < m.joints[i][order[b - 1]]; b -= 1 {
					order[b], order[b - 1] = order[b - 1], order[b]
				}
			}
			for k in order {
				j, w := int(m.joints[i][k]), m.weights[i][k]
				if w > 0 && j < n {
					body.influence_joint[z] = j
					body.influence_weight[z] = f64(w)
					z += 1
				}
			}
			v += 1
		}
		for t := 0; t + 2 < len(m.indices); t += 3 {
			body.faces[f] = {base + int(m.indices[t]), base + int(m.indices[t + 1]), base + int(m.indices[t + 2])}
			f += 1
		}
	}
	body.influence_start[nv] = z
	body.influence_joint = body.influence_joint[:z]
	body.influence_weight = body.influence_weight[:z]
	character, why, ok := guard_build_character(body, allocator)
	if !ok {
		return {}, why
	}
	rig.character = character
	rig.bones = n
	rig.rest = make([]quaternion128, n)
	for b, i in skeleton.bones {
		rig.rest[i] = b.rest.rotation
	}
	rig.ok = true
	return
}

@(private = "file")
q_to_m :: proc(q: quaternion256) -> (m: [9]f64) {
	r := linalg.matrix3_from_quaternion_f64(q)
	return {r[0, 0], r[0, 1], r[0, 2], r[1, 0], r[1, 1], r[1, 2], r[2, 0], r[2, 1], r[2, 2]}
}

@(private = "file")
q64_of :: proc(q: quaternion128) -> quaternion256 {
	return quaternion(w = f64(real(q)), x = f64(imag(q)), y = f64(jmag(q)), z = f64(kmag(q)))
}

// The guard's input poses for a clip on rig: each joint's rotation from its
// rest, frame after frame (the missing semantics' joints stay at rest).
guard_rig_poses :: proc(rig: Guard_Rig, clip: Clip, allocator := context.allocator) -> [][9]f64 {
	nj := rig.character.pack.nj
	out := make([][9]f64, clip.frames * nj, allocator)
	for f in 0 ..< clip.frames {
		for j in 0 ..< nj {
			if j >= rig.bones || j >= clip.bone_count {
				out[f * nj + j] = {1, 0, 0, 0, 1, 0, 0, 0, 1}
				continue
			}
			out[f * nj + j] = q_to_m(conj(q64_of(rig.rest[j])) * q64_of(clip.rotations[f * clip.bone_count + j]))
		}
	}
	return out
}

// What a clip run through the guard gives: each frame's 21 corrections
// (rotation vectors, radians) and corrected poses.
Guard_Result :: struct {
	deltas: [][GUARD_N]f64,
	poses:  [][9]f64,
	ok:     bool,
	// The reference's failure code, when ok is false.
	code:   int,
}

guard_result_free :: proc(r: ^Guard_Result, allocator := context.allocator) {
	delete(r.deltas, allocator)
	delete(r.poses, allocator)
	r^ = {}
}

// Runs a whole clip through Layer 1 as the reference's stream does, every
// frame seeing lookahead frames ahead (fewer at a clip's end, as flush
// gives them). A looping clip's window wraps round, and the clip runs twice
// so its first frame follows its last: the first lap only warms the stream.
// target and source are frames*nj local poses on each pack.
// pull, when given, is the host's source contacts per frame and pair.
guard_run_clip :: proc(target, source: ^Guard_Pack, target_poses, source_poses: [][9]f64, frames, lookahead: int, loop: bool, settings: Guard_Settings, pull: [][GUARD_PMAX]bool = nil, allocator := context.allocator) -> (result: Guard_Result) {
	result.deltas = make([][GUARD_N]f64, frames, allocator)
	result.poses = make([][9]f64, frames * target.nj, allocator)
	if frames == 0 {
		result.ok = true
		return
	}
	g := guard_create(target, source, settings, context.temp_allocator)
	if g == nil {
		result.code = -100
		return
	}
	defer guard_free(g)
	g.pull_input = pull
	L := clamp(lookahead, 0, GUARD_WINDOW - 1)
	tw := make([][9]f64, (L + 1) * target.nj, context.temp_allocator)
	sw := make([][9]f64, (L + 1) * source.nj, context.temp_allocator)
	pose := make([][9]f64, target.nj, context.temp_allocator)
	defer delete(tw, context.temp_allocator)
	defer delete(sw, context.temp_allocator)
	defer delete(pose, context.temp_allocator)
	stats: Guard_Stats
	out: [GUARD_N]f64
	laps := loop ? 2 : 1
	for lap in 0 ..< laps {
		for t in 0 ..< frames {
			h := loop ? L : min(L, frames - 1 - t)
			for o in 0 ..= h {
				f := (t + o) % frames
				copy(tw[o * target.nj:][:target.nj], target_poses[f * target.nj:][:target.nj])
				copy(sw[o * source.nj:][:source.nj], source_poses[f * source.nj:][:source.nj])
			}
			if rc := guard_step(g, tw, sw, h, &out, pose, &stats); rc != 0 {
				result.code = rc
				return
			}
			if lap == laps - 1 {
				result.deltas[t] = out
				copy(result.poses[t * target.nj:][:target.nj], pose)
			}
		}
	}
	result.ok = true
	return
}

// Writes a guard run's corrections into clip (the rig's local rotations):
// each corrected joint's rotation turned by Exp(delta) after it; joints
// with no correction keep their bits. The largest correction, in degrees,
// and the frames corrected.
guard_apply :: proc(rig: Guard_Rig, clip: ^Clip, result: Guard_Result) -> (max_turn: f32, solved: int) {
	p := rig.character.pack
	for f in 0 ..< clip.frames {
		touched := false
		for k in 0 ..< 21 {
			j := p.sem[k + 1]
			d := [3]f64{result.deltas[f][3 * k], result.deltas[f][3 * k + 1], result.deltas[f][3 * k + 2]}
			if j >= rig.bones || j >= clip.bone_count || (d[0] == 0 && d[1] == 0 && d[2] == 0) {
				continue
			}
			touched = true
			angle := math.sqrt(d[0] * d[0] + d[1] * d[1] + d[2] * d[2])
			max_turn = max(max_turn, f32(angle * math.DEG_PER_RAD))
			s := math.sin(angle / 2) / angle
			turn := quaternion(w = math.cos(angle / 2), x = d[0] * s, y = d[1] * s, z = d[2] * s)
			i := f * clip.bone_count + j
			q := linalg.normalize(q64_of(clip.rotations[i]) * turn)
			clip.rotations[i] = quaternion(w = f32(real(q)), x = f32(imag(q)), y = f32(jmag(q)), z = f32(kmag(q)))
		}
		solved += int(touched)
	}
	return
}

// One rig's guard character in a body cache.
Guard_Cache_Entry :: struct {
	bones:   rawptr,
	meshes:  rawptr,
	mapping: Bone_Mapping,
	unit:    f64,
	rig:     Guard_Rig,
	reason:  string,
}

// A rig's guard character from the cache, built into it on first use (a
// failure is kept too); without a cache, built into the temp allocator.
guard_rig_cached :: proc(cache: ^Body_Cache, skeleton: Skeleton, meshes: []Mesh, mapping: Bone_Mapping, unit: f64) -> (Guard_Rig, string) {
	if cache == nil {
		return guard_rig_make(skeleton, meshes, mapping, unit, context.temp_allocator)
	}
	sync.mutex_lock(&cache.mutex)
	defer sync.mutex_unlock(&cache.mutex)
	bones, mesh_data := raw_data(skeleton.bones), raw_data(meshes)
	for e in cache.guards {
		if e.bones == bones && e.meshes == mesh_data && e.mapping == mapping && e.unit == unit {
			return e.rig, e.reason
		}
	}
	rig, reason := guard_rig_make(skeleton, meshes, mapping, unit, cache.allocator)
	if cache.guards == nil {
		cache.guards = make([dynamic]Guard_Cache_Entry, cache.allocator)
	}
	append(&cache.guards, Guard_Cache_Entry{bones, mesh_data, mapping, unit, rig, reason})
	return rig, reason
}

// Step 5 by the guard: Layer 1 with the source's contacts as pulls, then
// the old step 5 on the frames it leaves beyond its budget or with a source
// contact open (Guard_Options.residual).
guard_pass :: proc(job: ^Retarget_Job, clip: ^Clip, report: ^Retarget_Report) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	context.allocator = context.temp_allocator
	setup, have_setup := contact_setup(job, job.options.body, context.temp_allocator)
	if have_setup && .Contacts not_in report.passes_run {
		report.check_before = penetration_check(setup.target, clip^, job.options.check, job.allocator.procedure != nil ? make([]bool, clip.frames, job.allocator) : nil, setup.contacts.hands)
	}
	target, why := guard_rig_cached(job.target_bodies, job.target, job.target_meshes, job.target_mapping, guard_unit(job.target, job.target_profile.height))
	if !target.ok {
		report.guard.failed = why
		return
	}
	pack := target.character.pack
	// The source's own surface when it has one; else the target's, posed by
	// the target's own clip (the reference's shared-skeleton case).
	source: Guard_Rig
	if len(job.source_meshes) > 0 {
		source, report.guard.source_failed = guard_rig_cached(job.source_bodies, job.source, job.source_meshes, job.source_mapping, guard_unit(job.source, job.source_profile.height))
	}
	target_poses := guard_rig_poses(target, clip^)
	source_pack := pack
	source_poses := target_poses
	if source.ok && job.source_clip.frames == clip.frames {
		source_pack = source.character.pack
		source_poses = guard_rig_poses(source, job.source_clip)
	}
	pull: [][GUARD_PMAX]bool
	if have_setup && job.options.guard.source_contacts {
		pull = guard_contact_pulls(setup, pack, clip.frames)
	}
	settings := job.options.guard.settings
	settings.fps = f64(clip.fps > 0 ? clip.fps : 30)
	loop := plays_round(job.target, clip^)
	result := guard_run_clip(pack, source_pack, target_poses, source_poses, clip.frames, job.options.guard.lookahead, loop, settings, pull)
	if !result.ok {
		report.guard.failed = "the guard's solve failed"
		return
	}
	report.guard.max_turn, report.guard.solved = guard_apply(target, clip, result)
	report.guard.source_surface = source_pack != pack
	report.penetration.solved = report.guard.solved
	report.penetration.max_turn = report.guard.max_turn
	if !have_setup || !job.options.guard.residual {
		return
	}
	// The residual: frames still beyond the soft budget, or with a source
	// contact open, to the old step 5 (eased in by its envelopes).
	only := make([]bool, clip.frames)
	beyond := guard_frames_beyond(pack, guard_rig_poses(target, clip^), clip.frames, settings, job.options.guard.residual_depth, only)
	open := job.options.guard.residual_open ? guard_frames_open(setup, clip^, job.options.source_contacts, only) : 0
	report.guard.residual_frames = beyond
	report.guard.residual_contacts = open
	for o in only {
		if o {
			report.penetration = retarget_penetration(&setup, clip, job.options.penetration, job.options.check, job.options.source_contacts, only)
			break
		}
	}
}

// Each joint's body part, as the pack builder gives it: its semantic's, else
// its closest mapped ancestor's.
@(private = "file")
joint_parts :: proc(p: ^Guard_Pack, allocator := context.allocator) -> []int {
	BODY := [22]int{0, 8, 9, 0, 10, 11, 0, 12, 13, 0, 12, 13, 1, 0, 0, 1, 2, 3, 4, 5, 6, 7}
	out := make([]int, p.nj, allocator)
	for j in 0 ..< p.nj {
		out[j] = p.par[j] >= 0 ? out[p.par[j]] : 0
		for k in 0 ..< 22 {
			if p.sem[k] == j {
				out[j] = BODY[k]
			}
		}
	}
	return out
}

// The source's contacts (toolgun's, at full weight) as the guard's pulls:
// on each frame, every pair from the touching forearm or hand's part to a
// part of what it touches.
guard_contact_pulls :: proc(setup: Contact_Setup, pack: ^Guard_Pack, frames: int, allocator := context.allocator) -> [][GUARD_PMAX]bool {
	pull := make([][GUARD_PMAX]bool, frames, allocator)
	contacts := setup.contacts
	if len(contacts.start) < frames + 1 {
		return pull
	}
	parts := joint_parts(pack, context.temp_allocator)
	body := setup.target
	sustained := contacts_sustained(contacts, frames, DEFAULT_SOURCE_CONTACTS.sustain)
	for f in 0 ..< frames {
		for c, ci in contacts.contacts[contacts.start[f]:contacts.start[f + 1]] {
			if c.weight < 1 || !sustained[int(contacts.start[f]) + ci] {
				continue
			}
			bone := body.segments[c.a].bone
			if bone < 0 || bone >= pack.nj {
				continue
			}
			a := parts[bone]
			touched: bit_set[0 ..< 14]
			for b in ([2]i32{c.b, c.also}) {
				if b < 0 {
					continue
				}
				for j in body.parts[b].bones {
					if j >= 0 && j < pack.nj {
						touched += {parts[j]}
					}
				}
			}
			for k in 0 ..< pack.np {
				if pack.pairs[k][0] == a && pack.pairs[k][1] in touched {
					pull[f][k] = true
				}
			}
		}
	}
	return pull
}

// Marks the frames where some pair is beyond its soft budget (and the
// method's allowance) by more than depth metres; how many.
guard_frames_beyond :: proc(pack: ^Guard_Pack, poses: [][9]f64, frames: int, settings: Guard_Settings, depth: f64, marked: []bool) -> (count: int) {
	probe := guard_probe_make(pack, context.temp_allocator)
	gap := make([]f64, pack.np, context.temp_allocator)
	clear := make([]f64, pack.np, context.temp_allocator)
	for f in 0 ..< frames {
		guard_probe(probe, pack, poses[f * pack.nj:][:pack.nj], {settings.rho, settings.rho_hand, settings.rho_forearm}, gap, clear)
		for k in 0 ..< pack.np {
			allow := pack.pairs[k][2] == 6 ? 0.04 : 0.0
			if clear[k] + allow < -depth {
				count += 1
				marked[f] = true
				break
			}
		}
	}
	return
}

// Marks the frames where a source contact at full weight ends farther apart
// than the final check keeps; how many.
guard_frames_open :: proc(setup: Contact_Setup, clip: Clip, options: Source_Contact_Options, marked: []bool) -> (count: int) {
	contacts := setup.contacts
	body := setup.target
	frames := min(clip.frames, len(contacts.start) - 1)
	if frames <= 0 {
		return
	}
	unit := body.skeleton.unit_meters > 0 ? body.skeleton.unit_meters : 1
	pose := body_pose_make(body, context.temp_allocator)
	sustained := contacts_sustained(contacts, frames, options.sustain)
	for f in 0 ..< frames {
		first, last := contacts.start[f], contacts.start[f + 1]
		if first == last {
			continue
		}
		body_pose_frame(body, clip, f, &pose)
		for c, ci in contacts.contacts[first:last] {
			if c.weight < 1 || !sustained[int(first) + ci] {
				continue
			}
			gap, _, _, _, _ := contact_nearest(body, &pose, c, 0.1 * body.height)
			if min(gap, 0.1 * body.height) * unit > options.keep {
				count += 1
				marked[f] = true
				break
			}
		}
	}
	return
}
