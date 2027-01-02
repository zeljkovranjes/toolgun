package domain

import "core:math/linalg"

import "../formats/model"

// Keeps a limb's end where it stands or holds while the body above it moves:
// the weight fix, a hand on a rail and a made walk all bend their limbs here,
// so that a foot which was put down stays down.

// Where a limb's end has to be on a frame, in model space.
Anim_Goal :: struct {
	// From where the limb joins the body to the bone that is held.
	chain:    []int,
	at:       [3]f32,
	rotation: quaternion128,
	// Which way the limb bends when it is straight and so cannot say.
	pole:     [3]f32,
}

// Joints a limb has at most.
@(private = "file")
MOST_JOINTS :: 16

// Bends each goal's limb until its end is there, starting from the pose as it
// is, so a limb goes on bending the way it does. local is the frame's pose
// (bone after bone, changed), world its model-space poses, made again here.
// Returns how far the worst end is from its goal: more than nothing when a
// limb is too short.
anim_hold :: proc(skeleton: Skeleton, local, world: []Transform, goals: []Anim_Goal) -> (miss: f32) {
	anim_world(skeleton, local, world)
	for goal in goals {
		count := len(goal.chain)
		if count < 2 || count > MOST_JOINTS {
			continue
		}
		joints: [MOST_JOINTS][3]f32
		lengths: [MOST_JOINTS]f32
		total: f32
		for b, i in goal.chain {
			joints[i] = world[b].translation
			if i > 0 {
				lengths[i - 1] = linalg.length(joints[i] - joints[i - 1])
				total += lengths[i - 1]
			}
		}
		if total < 1e-9 {
			continue
		}
		before := joints
		if count == 3 {
			bend := joints[1] - joints[0]
			joints[1], joints[2] = two_bone_soft(joints[0], goal.at, bend + goal.pole * (.02 * total), lengths[0], lengths[1], 0)
		} else {
			// A straight row of joints has no side to fold to. One that is bent
			// is left as it is: its end may be at the goal already.
			line := linalg.normalize0(joints[count - 1] - joints[0])
			bend: f32
			for i in 1 ..< count - 1 {
				off := joints[i] - joints[0]
				bend = max(bend, linalg.length(off - line * linalg.dot(off, line)))
			}
			if bend < .01 * total {
				for i in 1 ..< count - 1 {
					joints[i] += goal.pole * (.002 * total)
				}
			}
			fabrik(joints[:count], lengths[:count - 1], goal.at, 64, 1e-5 * total)
		}
		// Each bone turned from where it pointed to where it points now: the
		// shortest way, so it gets no twist it did not have.
		parent := skeleton.bones[goal.chain[0]].parent
		above := parent >= 0 ? world[parent] : TRANSFORM_IDENTITY
		for i in 0 ..< count - 1 {
			b := goal.chain[i]
			turned := world[b]
			turned.translation = joints[i]
			was, now := before[i + 1] - before[i], joints[i + 1] - joints[i]
			if linalg.length2(was) > 1e-16 && linalg.length2(now) > 1e-16 {
				turned.rotation = linalg.normalize(rotation_between(was, now) * world[b].rotation)
			}
			local[b].rotation = linalg.normalize(conj(above.rotation) * turned.rotation)
			above = turned
		}
		last := goal.chain[count - 1]
		local[last].rotation = linalg.normalize(conj(above.rotation) * goal.rotation)
		anim_world(skeleton, local, world)
		miss = max(miss, linalg.length(world[last].translation - goal.at))
	}
	return
}

// Model-space poses of a frame's local ones.
anim_world :: proc(skeleton: Skeleton, local, world: []Transform) {
	for bone, i in skeleton.bones {
		world[i] = bone.parent < 0 ? local[i] : model.transform_mul(world[bone.parent], local[i])
	}
}

// A frame of a clip as one row of local poses, and back.
anim_frame :: proc(clip: Clip, frame: int, local: []Transform) {
	at := frame * clip.bone_count
	for &t, i in local {
		t = {clip.translations[at + i], clip.rotations[at + i], clip.scales[at + i]}
	}
}

anim_set_frame :: proc(clip: ^Clip, frame: int, local: []Transform) {
	at := frame * clip.bone_count
	for t, i in local {
		clip.translations[at + i], clip.rotations[at + i], clip.scales[at + i] = t.translation, t.rotation, t.scale
	}
}

// Moves a bone by an offset in model space, everything on it with it.
anim_shift :: proc(skeleton: Skeleton, local, world: []Transform, bone: int, by: [3]f32) {
	parent := skeleton.bones[bone].parent
	if parent < 0 {
		local[bone].translation += by
		return
	}
	above := world[parent]
	inverse := [3]f32{1 / above.scale.x, 1 / above.scale.y, 1 / above.scale.z}
	local[bone].translation += inverse * model.rotate(conj(above.rotation), by)
}
