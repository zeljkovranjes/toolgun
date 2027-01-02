package domain

import "core:math"
import "core:math/linalg"

// One impact, in clip seconds and model space. Side as in Footstep_Event.
Foot_Plant :: struct {
	seconds: f32,
	point:   [3]f32,
	side:    int,
}

// A foot rolls between its heel and toe without leaving the ground. Only a
// sustained lift of both arms a new impact. The two thresholds keep a noisy
// trace at the edge of contact from alternating between lift and landing.
@(private = "file")
Plant_Tracker :: struct {
	side:      int,
	bones:     [2]int,
	clearance: [2]f32,
	lifted:    int,
	low:       int,
	impact:    Foot_Plant,
}

// Find visible touchdowns once per shown clip. Unlike a foot pin for IK this
// needs a real lift and return, not a stationary ankle (possibly in midair),
// and permits horizontal motion on a treadmill. Evaluate only ancestors of
// the feet, on every key even when a long clip's camera bounds are subsampled.
// lowest is the clip's lowest joint along up; rest is the standing pose.
foot_plants :: proc(skeleton: Skeleton, clip: Clip, mapping: Bone_Mapping, profile: Body_Profile, rest: [][3]f32, lowest: f32, out: ^[dynamic]Foot_Plant) {
	clear(out)
	if clip.fps <= 0 || clip.frames < 2 || profile.height <= 0 {
		return
	}
	feet := make([dynamic]Plant_Tracker, context.temp_allocator)
	mapped: [2]bool
	if profile.kind != .Quadruped && profile.kind != .Multiped {
		for pair, side in ([2][2]Role{{.Foot_L, .Toe_L}, {.Foot_R, .Toe_R}}) {
			heel, toe := mapping.bones[pair[0]], mapping.bones[pair[1]]
			if heel >= 0 || toe >= 0 {
				append(&feet, Plant_Tracker{side = side, bones = {heel, toe}})
				mapped[side] = true
			}
		}
	}
	// Paws and hooves, or a leg the humanoid mapping didn't name.
	for leg in profile.limbs {
		if leg.role != .Leg || leg.contact_bone < 0 {
			continue
		}
		side := leg_side(leg.slot)
		if mapped[side] {
			continue
		}
		append(&feet, Plant_Tracker{side = side, bones = {leg.contact_bone, -1}})
	}
	if len(feet) == 0 {
		return
	}

	up, height := profile.up, profile.height
	floor := max(f32)
	for p in rest {
		floor = min(floor, linalg.dot(p, up))
	}
	needed := make([]bool, len(skeleton.bones), context.temp_allocator)
	for &foot in feet {
		for bone, k in foot.bones {
			if bone < 0 {
				continue
			}
			// A standing pose estimated from a clip can have one foot raised.
			cap := k == 0 ? f32(0.075) : f32(0.035)
			foot.clearance[k] = min(linalg.dot(rest[bone], up) - floor, cap * height)
			for b := bone; b >= 0 && !needed[b]; b = skeleton.bones[b].parent {
				needed[b] = true
			}
		}
	}
	chain := make([dynamic]int, context.temp_allocator)
	for used, i in needed {
		if used {
			append(&chain, i)
		}
	}
	world := make([]matrix[4, 4]f32, len(skeleton.bones), context.temp_allocator)
	hold := max(2, int(math.round(clip.fps * DEFAULT_FOOT_CONTACTS.min_contact)))
	for f in 0 ..< clip.frames {
		for i in chain {
			key := f * clip.bone_count + i
			m := linalg.matrix4_from_trs_f32(clip.translations[key], clip.rotations[key], clip.scales[key])
			if parent := skeleton.bones[i].parent; parent >= 0 {
				m = world[parent] * m
			}
			world[i] = m
		}
		for &foot in feet {
			gap := max(f32)
			point: [3]f32
			for bone, k in foot.bones {
				if bone < 0 {
					continue
				}
				p := world[bone][3].xyz
				if d := linalg.dot(p, up) - lowest - foot.clearance[k]; d < gap {
					gap, point = d, p
				}
			}
			if foot.lifted < hold {
				foot.lifted = gap > height * 0.022 ? foot.lifted + 1 : 0
				continue
			}
			if gap > height * 0.009 {
				foot.low = 0
				continue
			}
			if foot.low == 0 {
				foot.impact = {f32(f) / clip.fps, point, foot.side}
			}
			foot.low += 1
			if foot.low == hold {
				append(out, foot.impact)
				foot.lifted, foot.low = 0, 0
			}
		}
	}
	// Down as the clip ends: it stands on, or goes on at the beginning.
	for foot in feet {
		if foot.low > 0 {
			append(out, foot.impact)
		}
	}
}

// The same exposure at a given clip time whether playing, stepping or seeking
// backwards. No wrap at zero: the end of a travelling take is another place.
recent_foot_plants :: proc(plants: []Foot_Plant, seconds, duration: f32) -> []Foot_Plant {
	lo, hi := 0, len(plants)
	for lo < hi {
		mid := (lo + hi) / 2
		if plants[mid].seconds <= seconds - duration {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	for hi < len(plants) && plants[hi].seconds <= seconds {
		hi += 1
	}
	return plants[lo:hi]
}
