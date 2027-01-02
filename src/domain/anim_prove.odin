package domain

import "core:math"
import "core:math/linalg"
import "core:slice"

// Spoils a clip on purpose, one fault at a time, and looks whether the check
// finds it: a check that finds nothing is none.

Anim_Proof :: struct {
	kind:  Anim_Kind,
	clip:  string,
	// Whether the clip had something to spoil (a foot that stands, a loop).
	tried: bool,
	found: bool,
}

// The faults that are made, none of them tried yet.
anim_proofs :: proc(allocator := context.allocator) -> []Anim_Proof {
	return slice.clone([]Anim_Proof{{kind = .Shake}, {kind = .Jolt}, {kind = .Flip}, {kind = .Slide}, {kind = .Float}, {kind = .Floor}, {kind = .Through}, {kind = .Seam}}, allocator)
}

// Makes in a take every fault that was not found in one before it. found is
// what the check says of the take as it is: a fault it has already proves
// nothing.
anim_prove :: proc(body: Anim_Body, take: Anim_Take, found: []Anim_Finding, proofs: []Anim_Proof) {
	if take.clip.frames < 12 {
		return
	}
	for &proof in proofs {
		if proof.found || anim_has(found, proof.kind) {
			continue
		}
		spoiled, ok := anim_spoil(body, take, proof.kind)
		if !ok {
			continue
		}
		proof.tried, proof.clip = true, take.clip.name
		again := anim_take(body, spoiled, take.loops, context.temp_allocator)
		again.loops = take.loops
		proof.found = anim_has(anim_check(body, again, context.temp_allocator), proof.kind)
	}
}

@(private = "file")
anim_has :: proc(found: []Anim_Finding, kind: Anim_Kind) -> bool {
	for f in found {
		if f.kind == kind {
			return true
		}
	}
	return false
}

@(private = "file")
anim_spoil :: proc(body: Anim_Body, take: Anim_Take, kind: Anim_Kind) -> (clip: Clip, ok: bool) {
	clip = clone_clip(take.clip, context.temp_allocator)
	n, frames := clip.bone_count, clip.frames
	up := body.profile.up
	// Across the bone: a turn about its own length moves little skin.
	turn :: proc(body: Anim_Body, clip: ^Clip, bone, frame: int, degrees: f32) {
		along := [3]f32{0, 0, 1}
		if len(body.children[bone]) > 0 {
			along = body.skeleton.bones[body.children[bone][0]].rest.translation
		}
		across := linalg.cross(along, abs(along.x) > abs(along.y) ? [3]f32{0, 1, 0} : [3]f32{1, 0, 0})
		q := &clip.rotations[frame * clip.bone_count + bone]
		q^ = linalg.normalize(q^ * linalg.quaternion_angle_axis_f32(degrees * math.RAD_PER_DEG, linalg.normalize0(across)))
	}
	// Everything moved in model space, whatever the roots are turned to.
	shift :: proc(body: Anim_Body, clip: ^Clip, frame: int, by: [3]f32) {
		for bone, b in body.skeleton.bones[:min(len(body.skeleton.bones), clip.bone_count)] {
			if bone.parent < 0 {
				clip.translations[frame * clip.bone_count + b] += by
			}
		}
	}
	// The bone that moves the most skin but is not the body itself.
	limb := -1
	for foot in ([2][]Anim_Foot{body.feet, body.hands}) {
		if limb < 0 && len(foot) > 0 {
			limb = foot[0].chain[0]
		}
	}
	if limb < 0 {
		limb = body.hips
	}
	// What a turn has to be to move the skin by a length.
	degrees :: proc(body: Anim_Body, bone: int, length: f32) -> f32 {
		return length * body.size / max(body.reach[bone], 1e-6) * math.DEG_PER_RAD
	}
	limits := anim_limits(body.contract.limits)
	switch kind {
	case .Shake:
		angle := degrees(body, limb, limits.shake * 1.5)
		// Where the limb is calmest: in the middle of a leap nobody sees it.
		calm, least := 1, max(f32)
		for from in 1 ..= max(frames - 11, 1) {
			motion: f32
			for f in from ..< min(from + 10, frames) {
				motion += rotation_degrees(clip.rotations[(f - 1) * n + limb], clip.rotations[f * n + limb])
			}
			if motion < least {
				calm, least = from, motion
			}
		}
		for f in calm ..< min(calm + 10, frames) {
			turn(body, &clip, limb, f, f % 2 == 0 ? angle : -angle)
		}
		return clip, true
	case .Jolt:
		// Away from a footfall, which may jolt a limb.
		free := -1
		for f in 8 ..< frames - 8 {
			near := false
			for runs in take.stands {
				for run in runs {
					near ||= abs(run.first - f) < 8 || abs(run.last - f) < 8
				}
			}
			if !near {
				free = f
				break
			}
		}
		if free < 0 {
			return
		}
		turn(body, &clip, limb, free, degrees(body, limb, max(limits.jolt * 8, .5)))
		return clip, true
	case .Flip:
		// Where it moves least, and turned over from there on.
		calm, least := frames / 2, max(f32)
		for f in 3 ..< frames - 3 {
			motion: f32
			for g in f - 3 ..< f + 3 {
				motion = max(motion, rotation_degrees(clip.rotations[g * n + limb], clip.rotations[(g + 1) * n + limb]))
			}
			if motion < least {
				calm, least = f, motion
			}
		}
		for f in calm ..< frames {
			turn(body, &clip, limb, f, 180)
		}
		return clip, clip.fps >= 15
	case .Slide, .Float:
		for run in slice.concatenate(take.stands, context.temp_allocator) {
			if run.last - run.first < 10 {
				continue
			}
			// Slid a little on every frame, or the one foot's leg lifted.
			for f in 0 ..< frames {
				along := kind == .Slide ? body.profile.forward * (limits.slide * 2.5 * body.size * f32(clamp(f - run.first, 0, run.last - run.first)) / f32(run.last - run.first)) : up * (limits.float * 1.6 * body.size)
				shift(body, &clip, f, along)
			}
			return clip, true
		}
	case .Floor:
		for f in 0 ..< frames {
			shift(body, &clip, f, -up * (limits.floor * 3 * body.size))
		}
		return clip, len(body.outline) > 0
	case .Through:
		if len(body.volumes.parts) < 3 || limb == body.hips {
			return
		}
		// A limb folded through the middle of the body.
		hips := take.world[(frames / 2) * n + body.hips].translation
		local := make([]Transform, n, context.temp_allocator)
		world := make([]Transform, n, context.temp_allocator)
		ends := len(body.hands) > 0 ? body.hands : body.feet
		for f in frames / 2 ..< min(frames / 2 + 6, frames) {
			anim_frame(clip, f, local)
			anim_world(body.skeleton, local, world)
			hips = world[body.hips].translation
			// A leg too short to reach the middle proves nothing.
			if anim_hold(body.skeleton, local, world, {{chain = ends[0].chain, at = hips, rotation = world[ends[0].bone].rotation, pole = body.profile.forward}}) > .05 * body.size {
				return
			}
			anim_set_frame(&clip, f, local)
		}
		return clip, true
	case .Seam:
		if !take.loops {
			return
		}
		for f in 0 ..< frames {
			turn(body, &clip, limb, f, degrees(body, limb, max(limits.seam * 8, .1)) * f32(f) / f32(frames - 1))
		}
		return clip, true
	case .Twist, .Join, .Balance, .Fall:
	}
	return
}
