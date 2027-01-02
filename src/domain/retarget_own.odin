package domain

import "core:math"
import "core:math/linalg"

import "../formats/model"

// A clip taken onto the body it was made on, in another file or as a model of
// its own. There is nothing to mend: a hand on a knee, a shoulder in a roll or
// a foot that turns on its ball is how it was made, and the passes that mend a
// transfer would take it for a fault of theirs.

// How far a joint may rest from the source's, and the skin next to a joint lie
// further from it, as shares of how far the joints reach from their middle.
@(private = "file")
OWN_JOINT :: f32(.005)
@(private = "file")
OWN_SKIN :: f32(.015)

// Whether the target is the source's own body: every bone the passes work with
// is the source's of the same name and rests in the same place, whatever unit,
// axes or bone frames each file has, and the skin lies as close to them. A
// source without a mesh is taken to have the target's, as the contacts do.
@(private)
on_own_body :: proc(job: ^Retarget_Job) -> bool {
	ns, nt := len(job.source.bones), len(job.target.bones)
	if ns == 0 || nt == 0 {
		return false
	}
	from := make([]int, nt, context.temp_allocator)
	for b, t in job.target.bones {
		from[t] = find_bone(job.source, b.name)
	}
	// A bone neither has counts for neither; one mapped to a bone of another
	// name is moved by that one.
	shared := 0
	for t, role in job.target_mapping.bones {
		s := job.source_mapping.bones[role]
		if t < 0 && s < 0 {
			continue
		}
		if t < 0 || s < 0 || from[t] != s {
			return false
		}
		shared += 1
	}
	for limb in job.target_profile.limbs {
		for t in limb.chain.bones {
			if from[t] < 0 {
				return false
			}
			shared += 1
		}
	}
	if shared < 3 {
		return false
	}

	source := make([]Transform, ns, context.temp_allocator)
	target := make([]Transform, nt, context.temp_allocator)
	model.rest_world(job.source, source)
	model.rest_world(job.target, target)
	centre: [2][3]f32
	count: f32
	for s, t in from {
		if s >= 0 {
			centre += {source[s].translation, target[t].translation}
			count += 1
		}
	}
	centre /= count
	spread: [2]f32
	reach: f32
	for s, t in from {
		if s >= 0 {
			spread += {linalg.length(source[s].translation - centre[0]), linalg.length(target[t].translation - centre[1])}
			reach = max(reach, linalg.length(target[t].translation - centre[1]))
		}
	}
	if spread[0] <= 0 || spread[1] <= 0 {
		return false
	}
	size := spread[1] / spread[0]
	turn := frame_change(job.source_profile, job.target_profile)
	for s, t in from {
		if s >= 0 && linalg.length(size * model.rotate(turn, source[s].translation - centre[0]) - (target[t].translation - centre[1])) > OWN_JOINT * reach {
			return false
		}
	}

	// Not by what each bone moves: the same skin may be weighted anew.
	if !any_skin(job.source_meshes) || !any_skin(job.target_meshes) {
		return true
	}
	for s, t in from {
		if s >= 0 && abs(size * skin_near(job.source_meshes, source[s].translation) - skin_near(job.target_meshes, target[t].translation)) > OWN_SKIN * reach {
			return false
		}
	}
	return true
}

@(private = "file")
any_skin :: proc(meshes: []Mesh) -> bool {
	for m in meshes {
		if len(m.joints) > 0 {
			return true
		}
	}
	return false
}

// How far the skin next to a joint is from it.
@(private = "file")
skin_near :: proc(meshes: []Mesh, at: [3]f32) -> f32 {
	nearest := max(f32)
	for m in meshes {
		if len(m.joints) == 0 {
			continue
		}
		for p in m.positions {
			nearest = min(nearest, linalg.length2(p - at))
		}
	}
	return math.sqrt(nearest)
}
