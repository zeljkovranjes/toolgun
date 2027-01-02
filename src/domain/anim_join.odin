package domain

import "core:math/linalg"
import "core:slice"

import "../formats/model"

// Many small models come out of a program where the feet are handles of their
// own: the leg ends above the hoof, and the hoof hangs on the model's root and
// is moved by itself. A tool that puts feet somewhere needs them on their
// legs; this hangs them there, and puts a pose made so back on the model's own
// bones.

Anim_Join :: struct {
	skeleton: Skeleton,
	// The model's bone of each bone here, and the other way round.
	from, to: []int,
}

// Finds the feet that are apart from their legs and makes them what the legs
// stand on.
@(private)
anim_loose_feet :: proc(body: ^Anim_Body, rest: []Transform) {
	bones := body.skeleton.bones
	n := len(bones)
	up := body.profile.up
	size := body.profile.height * .5
	skinned := make([]bool, n, context.temp_allocator)
	for p in body.outline {
		for b := p.bone; b >= 0; b = bones[b].parent {
			skinned[b] = true
		}
	}
	known := make([]bool, n, context.temp_allocator)
	for segment in body.profile.trunk {
		for b in segment.bones {
			known[b] = true
		}
	}
	for limb in body.profile.limbs {
		for b in limb.chain.bones {
			known[b] = true
		}
	}
	// What has skin, is no part of the trunk or of a limb, and hangs on the
	// bone that carries the body or on one above it.
	loose := make([dynamic]int, context.temp_allocator)
	for bone, i in bones {
		if skinned[i] && !known[i] && !anim_below(body.skeleton, body.hips, i) && (bone.parent < 0 || anim_below(body.skeleton, body.hips, bone.parent)) {
			append(&loose, i)
		}
	}
	if len(loose) == 0 {
		return
	}
	limbs := slice.clone(body.profile.limbs)
	for {
		// The nearest pair first, so that none takes another leg's foot.
		best, which, leg := .6 * size, -1, -1
		for c, k in loose {
			for limb, l in limbs {
				end := limb.chain.bones[len(limb.chain.bones) - 1]
				if c < 0 || limb.role != .Leg || !slice.contains(limb.chain.bones, limb.contact_bone) {
					continue
				}
				off := rest[c].translation - rest[end].translation
				high := linalg.dot(off, up)
				if away := linalg.length(off - up * high); high < 0 && away < best {
					best, which, leg = away, k, l
				}
			}
		}
		if which < 0 {
			break
		}
		limbs[leg].contact_bone, loose[which] = loose[which], -1
	}
	body.profile.limbs = limbs
}

// Hangs the feet that are apart from their legs on them. ok is false when
// every foot is on its leg already.
anim_join_feet :: proc(body: Anim_Body, allocator := context.allocator) -> (join: Anim_Join, ok: bool) {
	bones := body.skeleton.bones
	n := len(bones)
	parents := make([]int, n, context.temp_allocator)
	for bone, i in bones {
		parents[i] = bone.parent
	}
	for foot in body.feet {
		if foot.loose >= 0 {
			parents[foot.loose], ok = foot.bone, true
		}
	}
	if !ok {
		return
	}
	rest := make([]Transform, n, context.temp_allocator)
	model.rest_world(body.skeleton, rest)

	join.from, join.to = make([]int, n, allocator), make([]int, n, allocator)
	for &t in join.to {
		t = -1
	}
	join.skeleton = body.skeleton
	join.skeleton.bones = make([]Bone, n, allocator)
	// Parents before their children again.
	count := 0
	for count < n {
		for i in 0 ..< n {
			parent := parents[i]
			if join.to[i] >= 0 || (parent >= 0 && join.to[parent] < 0) {
				continue
			}
			bone := bones[i]
			if parent != bone.parent {
				bone.rest = model.transform_mul(model.transform_inverse(rest[parent]), rest[i])
			}
			bone.parent = parent < 0 ? -1 : join.to[parent]
			join.skeleton.bones[count], join.from[count], join.to[i] = bone, i, count
			count += 1
		}
	}
	return
}

// A skeleton of the same bones in another pose, hung the same way.
anim_join_pose :: proc(join: Anim_Join, pose: Skeleton, allocator := context.allocator) -> Skeleton {
	n := len(pose.bones)
	world := make([]Transform, n, context.temp_allocator)
	model.rest_world(pose, world)
	out := join.skeleton
	out.bones = make([]Bone, n, allocator)
	for bone, i in join.skeleton.bones {
		out.bones[i] = bone
		at := world[join.from[i]]
		out.bones[i].rest = bone.parent < 0 ? at : model.transform_mul(model.transform_inverse(world[join.from[bone.parent]]), at)
	}
	return out
}

// Meshes that hang on the joined bones.
anim_join_meshes :: proc(join: Anim_Join, meshes: []Mesh, allocator := context.allocator) -> []Mesh {
	out := make([]Mesh, len(meshes), allocator)
	for m, i in meshes {
		out[i] = m
		out[i].joints = make([][4]u16, len(m.joints), allocator)
		for joints, v in m.joints {
			for j, k in joints {
				out[i].joints[v][k] = int(j) < len(join.to) ? u16(join.to[j]) : j
			}
		}
	}
	return out
}

// A clip on the joined bones, on the model's own.
anim_unjoin :: proc(join: Anim_Join, skeleton: Skeleton, clip: Clip, allocator := context.allocator) -> Clip {
	out := clone_clip(clip, allocator)
	n := clip.bone_count
	world := make([]Transform, n, context.temp_allocator)
	local := make([]Transform, n, context.temp_allocator)
	for f in 0 ..< clip.frames {
		global_pose(join.skeleton, clip, f, world)
		for bone, i in skeleton.bones {
			at := f * n + join.to[i]
			local[i] = {clip.translations[at], clip.rotations[at], clip.scales[at]}
			above := join.skeleton.bones[join.to[i]].parent
			if above >= 0 && join.from[above] != bone.parent {
				local[i] = world[join.to[i]]
				if bone.parent >= 0 {
					local[i] = model.transform_mul(model.transform_inverse(world[join.to[bone.parent]]), local[i])
				}
			}
		}
		anim_set_frame(&out, f, local)
	}
	return out
}
