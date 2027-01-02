package domain

import "core:fmt"
import "core:math/linalg"
import "core:slice"
import "core:strings"

import "../formats/model"

// How many collision spheres the trunk and each limb get (step 3's 40 for a
// humanoid: 8 torso, 8 per limb).
TRUNK_SPHERES :: 8
LIMB_SPHERES :: 8

// A limb whose end comes within this fraction of the body's height of the
// ground (its last bone's tip included) touches it.
GROUND_TOUCH :: 0.25

// Builds a rig's body profile: the trunk from the hips to the head (the
// mapping's when it has them, else the longest middle chain), every chain off
// it as a limb, tagged leg when its end touches the ground at rest, then arm,
// tail, wing, antenna or other; slots name where each limb sits.
//
// A skeleton the mapping names throughout as a humanoid (a preset's) is one,
// standing in its preset's T or A pose whatever pose its file binds (a clip's
// dab or fall): its axes come from its named sides, its legs and arms from the
// mapping. One whose pose and names show no body is read by its tree when it
// is a humanoid's (topology_mapping).
build_profile :: proc(skeleton: Skeleton, mapping: Bone_Mapping, allocator := context.allocator) -> (profile: Body_Profile) {
	if model.deformation_cloud(skeleton) {
		profile.up = up_vector(skeleton.up_axis)
		profile.forward = skeleton.up_axis == .Z ? {1, 0, 0} : {0, 0, 1}
		profile.left = linalg.cross(profile.up, profile.forward)
		profile.height = linalg.dot(model_extent(skeleton, nil), profile.up)
		return
	}
	known := named_humanoid(mapping)
	profile = profile_of(skeleton, mapping, known, allocator)
	if !known && profile.kind == .Other && leg_count(profile) < 2 && len(skeleton.bones) > 0 && !creature_blocks_topology(skeleton, profile) {
		if tree, ok := topology_mapping(analyze(skeleton, context.temp_allocator, standing_up(skeleton, mapping))); ok {
			profile = profile_of(skeleton, tree, true, allocator)
		}
	}
	profile.creature = retarget_creature_kind(skeleton, profile)
	if profile.creature == .Snake {
		// A curved axial chain has no bilateral tail, regardless of
		// the side its tip happens to be on in the bind pose.
		for &limb in profile.limbs {
			if limb.role == .Tail {
				limb.slot = "tail"
			}
		}
	}
	return
}

// The profile, with the mapping taken as a named humanoid's or not.
@(private)
profile_of :: proc(skeleton: Skeleton, mapping: Bone_Mapping, known: bool, allocator := context.allocator) -> (profile: Body_Profile) {
	up, left := standing_up(skeleton, mapping), [3]f32{}
	if known {
		up, left = known_frame(skeleton, mapping, up)
	}
	rig := analyze(skeleton, context.temp_allocator, up, left)
	cnames := creature_analyze_skeleton(skeleton, context.temp_allocator)
	creature_refine_rig(&rig, cnames, known)
	context.allocator = allocator
	profile.up = rig.up
	profile.left = rig.left
	profile.forward = rig.forward
	profile.height = rig.height
	if len(skeleton.bones) == 0 {
		return
	}

	hips := mapping.bones[.Hips]
	if hips < 0 {
		hips = find_hips(rig)
	}
	if !known && mapping.bones[.Hips] < 0 {
		hips = creature_pick_hips(rig, cnames, hips)
	}
	if !known && hips >= 0 && mapping.confidence[.Hips] < 1 {
		hips_side_limbs := 0
		for c in rig.children[hips] {
			if !is_central(rig, c) && !rig.names[c].helper && rig.count[c] >= 2 {
				hips_side_limbs += 1
			}
		}
		if hips_side_limbs == 0 {
			for c in rig.children[hips] {
				if !is_central(rig, c) || rig.names[c].helper {
					continue
				}
				child_side_limbs := 0
				for d in rig.children[c] {
					if !is_central(rig, d) && !rig.names[d].helper && rig.count[d] >= 2 {
						child_side_limbs += 1
					}
				}
				if child_side_limbs >= 4 {
					hips = c
					break
				}
			}
		}
	}
	if hips < 0 {
		hips = 0
	}
	trunk_mapping := mapping
	if !known && trunk_mapping.bones[.Head] >= 0 && trunk_mapping.confidence[.Head] < 1 {
		hb := trunk_mapping.bones[.Head]
		bad_part := cnames[hb].part != .None && cnames[hb].part != .Head && cnames[hb].part != .Jaw
		has_central_head := false
		for b in 0 ..< len(skeleton.bones) {
			if cnames[b].part == .Head && is_central(rig, b) {
				has_central_head = true
				break
			}
		}
		if bad_part || (!is_central(rig, hb) && has_central_head) {
			trunk_mapping.bones[.Head] = -1
			if trunk_mapping.bones[.Neck] >= 0 && trunk_mapping.confidence[.Neck] < 1 && !is_central(rig, trunk_mapping.bones[.Neck]) {
				trunk_mapping.bones[.Neck] = -1
			}
		}
	}
	trunk := mapped_trunk(skeleton, trunk_mapping, hips, context.temp_allocator)
	if trunk == nil || (!known && len(trunk) == 1 && len(rig.children[hips]) > 0) {
		trunk = creature_trunk_path(rig, cnames, hips, context.temp_allocator)
	}

	// Trunk segments: the body up to the chest, then the neck and head.
	split := len(trunk)
	if neck := trunk_mapping.bones[.Neck]; neck >= 0 {
		if k, found := slice.linear_search(trunk, neck); found && k > 0 {
			split = k
		}
	} else if !known {
		for b, k in trunk {
			if k > 0 && (cnames[b].part == .Neck || rig.names[b].kind == .Neck) {
				split = k
				break
			}
		}
	}
	upright := is_upright(rig, trunk[:split])
	// A body with both arms mapped stands when its trunk rises from the hips
	// to the head, though its body segment lean (a mech's chest set back from
	// its hips); a bird's neck rises too, but its wings are no arms.
	armed := mapping.bones[.Upper_Arm_L] >= 0 && mapping.bones[.Upper_Arm_R] >= 0
	if !known && armed && creature_arms_are_nonhuman(rig, cnames, mapping, trunk, split) {
		armed = false
	}
	standing := upright || (armed && is_upright(rig, {trunk[0], trunk[len(trunk) - 1]}))
	head_at := -1
	if k, found := slice.linear_search(trunk, trunk_mapping.bones[.Head]); found {
		head_at = k
	} else if !known && len(trunk) > 0 && (cnames[trunk[len(trunk) - 1]].part == .Head || rig.names[trunk[len(trunk) - 1]].kind == .Head) {
		head_at = len(trunk) - 1
	}
	// Behind the hips, the back half of a body with legs all along it.
	rear: []int
	if !known {
		rear = rear_body(rig, trunk)
	}
	segments := make([dynamic]Chain)
	if rear != nil {
		back := slice.clone(rear)
		slice.reverse(back)
		append(&segments, Chain{bones = back})
	}
	append(&segments, Chain{bones = slice.clone(trunk[:split])})
	if split < len(trunk) {
		append(&segments, Chain{bones = slice.clone(trunk[split:])})
	}
	profile.trunk = segments[:]
	place_trunk_spheres(rig, profile.trunk)

	// Limbs: chains leaving the trunk that are more than a twist bone or a
	// marker; those of the back half and, on a body no mapping names whole, of
	// the middle bones above the hips (a pelvis over a biped's spine, with the
	// tail) leave as from the hips, and a middle bone off the trunk that
	// carries a mirrored pair (a pelvis under the hips, both thighs on it)
	// passes them on as the trunk bone would.
	Attach :: struct {
		bone, at: int,
	}
	attachments := make([dynamic]Attach, context.temp_allocator)
	for b in rear {
		append(&attachments, Attach{b, 0})
	}
	for p := skeleton.bones[trunk[0]].parent; !known && p >= 0 && is_central(rig, p) && !rig.names[p].helper; p = skeleton.bones[p].parent {
		append(&attachments, Attach{p, 0})
	}
	for b, k in trunk {
		append(&attachments, Attach{b, k})
	}
	limbs := make([dynamic]Limb)
	for i := 0; i < len(attachments); i += 1 {
		attach := attachments[i]
		for c in rig.children[attach.bone] {
			if slice.contains(trunk, c) || slice.contains(rear, c) || rig.names[c].helper || is_ancestor(skeleton, c, trunk[0]) {
				continue
			}
			if (head_at < 0 || attach.at < head_at) && carries_pair(rig, cnames, c, known) {
				append(&attachments, Attach{c, attach.at})
				continue
			}
			chain := limb_chain(rig, c)
			// A limb ends at its hand or paw: the fingers or toes are its parts.
			for j in 1 ..< len(chain) {
				if fingers_of(rig, chain[j]) >= 3 {
					chain = chain[:j + 1]
					break
				}
			}
			// A lone bone is a limb when the mapping makes it one, or as a tail
			// down the middle: tail feathers either side are the tail's.
			lone := known ? mapped_limb_role(rig, cnames, mapping, chain) != .Other : (rig.names[c].kind == .Tail && rig.names[c].side == .None) || (cnames[c].part == .Tail && cnames[c].side == .None)
			if len(chain) < 2 && !lone {
				continue
			}
			limb := Limb {
				chain        = Chain{bones = slice.clone(chain)},
				contact_bone = -1,
			}
			if known {
				limb.role = mapped_limb_role(rig, cnames, mapping, chain)
			} else {
				base_role := limb_role(rig, attach.bone, attach.at, head_at, len(trunk), len(trunk) + len(rear), chain, upright)
				limb.role = creature_limb_role(rig, cnames, attach.bone, attach.at, head_at, chain, upright, base_role)
				// With both arms mapped, another chain off the chest is no arm
				// but hair, a skirt or a strap.
				if limb.role == .Arm && armed && !slice.contains(chain, mapping.bones[.Upper_Arm_L]) && !slice.contains(chain, mapping.bones[.Upper_Arm_R]) {
					limb.role = .Other
				}
			}
			append(&limbs, limb)
		}
	}
	if !known {
		find_wings(rig, limbs[:], upright)
		find_folded_legs(rig, limbs[:], upright)
		find_raised_legs(rig, limbs[:], upright)
		find_flight_wings(rig, limbs[:], standing)
		creature_find_dragon_wings(rig, cnames, limbs[:], upright)
		creature_harmonize_pairs(rig, cnames, limbs[:], upright)
	}
	name_slots(rig, cnames, limbs[:], known)
	for &limb in limbs {
		radius: f32 = 0.02
		#partial switch limb.role {
		case .Leg:
			radius = 0.045
			// Never the hip itself: a spider's body may hang as low as its feet.
			limb.contact_bone = lowest_bone(rig, limb.chain.bones[len(limb.chain.bones) > 1 ? 1 : 0:])
			limb.contact = DEFAULT_CONTACT
		case .Arm:
			radius = 0.035
		case .Tail, .Wing:
			radius = 0.03
		}
		limb.chain.spheres = place_spheres(rig, limb.chain.bones, LIMB_SPHERES, radius * rig.height)
	}
	profile.limbs = limbs[:]
	profile.kind = rig_kind(profile.limbs, upright, standing, known)
	return
}

// Whether a mapping names a whole humanoid surely, as a preset does: the
// hips, the head and every bone of both arms and legs down to the feet.
@(private)
named_humanoid :: proc(mapping: Bone_Mapping) -> bool {
	for role in ([?]Role{.Hips, .Head, .Upper_Arm_L, .Forearm_L, .Hand_L, .Upper_Arm_R, .Forearm_R, .Hand_R, .Thigh_L, .Calf_L, .Foot_L, .Thigh_R, .Calf_R, .Foot_R}) {
		if mapping.bones[role] < 0 || mapping.confidence[role] < 1 {
			return false
		}
	}
	return true
}

// The frame a named humanoid stands in, whatever its pose: up from its feet
// to its hips when they say so (standing), else along its spine to the
// nearest axis; left from its right thigh to its left, else from its right
// upper arm to its left (a dab's arms cross the body, its legs do not).
@(private)
known_frame :: proc(skeleton: Skeleton, mapping: Bone_Mapping, standing: [3]f32) -> (up, left: [3]f32) {
	world := make([]Transform, len(skeleton.bones), context.temp_allocator)
	model.rest_world(skeleton, world)
	up = standing
	if up == {} {
		spine := world[mapping.bones[.Head]].translation - world[mapping.bones[.Hips]].translation
		axis := 0
		for c in 1 ..< 3 {
			if abs(spine[c]) > abs(spine[axis]) {
				axis = c
			}
		}
		if spine[axis] != 0 {
			up[axis] = spine[axis] > 0 ? 1 : -1
		}
	}
	for pair in ([2][2]Role{{.Thigh_L, .Thigh_R}, {.Upper_Arm_L, .Upper_Arm_R}}) {
		d := world[mapping.bones[pair[0]]].translation - world[mapping.bones[pair[1]]].translation
		d -= up * linalg.dot(d, up)
		if linalg.length(d) > 1e-6 {
			return up, d
		}
	}
	return up, {}
}

// A named humanoid's limb by the mapping: the chain with a leg's bones is a
// leg, with an arm's an arm; a tail, wing or antenna is one by its name; any
// other chain is hair, a skirt's hem or a prop's bone.
@(private)
mapped_limb_role :: proc(rig: Rig, cnames: []Creature_Name, mapping: Bone_Mapping, chain: []int) -> Limb_Role {
	for b in chain {
		for r in ([?]Role{.Thigh_L, .Calf_L, .Foot_L, .Thigh_R, .Calf_R, .Foot_R}) {
			if mapping.bones[r] == b {
				return .Leg
			}
		}
		for r in ([?]Role{.Clavicle_L, .Upper_Arm_L, .Forearm_L, .Hand_L, .Clavicle_R, .Upper_Arm_R, .Forearm_R, .Hand_R}) {
			if mapping.bones[r] == b {
				return .Arm
			}
		}
	}
	for b in chain {
		#partial switch cnames[b].part {
		case .Hair, .Ear, .Jaw, .Horn, .Branch:
			return .Other
		case .Tail:
			return .Tail
		case .Wing:
			return .Wing
		case .Antenna:
			return .Antenna
		}
		#partial switch rig.names[b].kind {
		case .Tail:
			return .Tail
		case .Wing:
			return .Wing
		case .Antenna:
			return .Antenna
		}
	}
	return .Other
}

// The back half of a body with legs all along it (a centipede's): the middle
// chain leaving the hips that carries pairs of side limbs, followed down the
// middle; nil when the hips have none, as a tail carries none.
@(private)
rear_body :: proc(rig: Rig, trunk: []int) -> []int {
	best: []int
	for c in rig.children[trunk[0]] {
		if slice.contains(trunk, c) || rig.names[c].helper || !is_central(rig, c) {
			continue
		}
		path := make([dynamic]int, context.temp_allocator)
		pairs := 0
		for at := c; at >= 0; {
			append(&path, at)
			next, most := -1, 0
			left, right := 0, 0
			for d in rig.children[at] {
				if rig.names[d].helper {
					continue
				}
				if is_central(rig, d) {
					if rig.count[d] > most {
						next, most = d, rig.count[d]
					}
					continue
				}
				if rig.count[d] < 2 {
					continue
				}
				side := rig.names[d].side
				if side == .None {
					side = linalg.dot(rig.position[d] - rig.lateral * rig.center, rig.left) > 0 ? .Left : .Right
				}
				if side == .Left {
					left += 1
				} else {
					right += 1
				}
			}
			pairs += min(left, right)
			at = next
		}
		if pairs >= 1 && len(path) > len(best) {
			best = path[:]
		}
	}
	return best
}

// Whether a bone on the middle line carries a mirrored pair of chains.
@(private)
carries_pair :: proc(rig: Rig, cnames: []Creature_Name, bone: int, known: bool) -> bool {
	if !is_central(rig, bone) {
		return false
	}
	pairs := 0
	for c in rig.children[bone] {
		mirror := has_mirror(rig, c) || (!known && creature_has_mirror(rig, cnames, c))
		if rig.count[c] >= 2 && !rig.names[c].helper && mirror {
			pairs += 1
		}
	}
	return pairs >= 2
}

// Which way a body mapped by name stands, from its feet up to its hips, snapped
// to the nearest axis when close to one: files rest in any orientation
// whatever they declare. Zero unless hips and feet are sure (named) and the
// spine rises the same way, so a rig whose rest is no standing pose (LaFAN1's
// BVH: legs along +X, spine along -Y) keeps its file's axis.
standing_up :: proc(skeleton: Skeleton, mapping: Bone_Mapping) -> [3]f32 {
	hips, left, right, head := mapping.bones[.Hips], mapping.bones[.Foot_L], mapping.bones[.Foot_R], mapping.bones[.Head]
	if hips < 0 || left < 0 || right < 0 || head < 0 || mapping.confidence[.Hips] < 1 || mapping.confidence[.Foot_L] < 1 || mapping.confidence[.Foot_R] < 1 {
		return {}
	}
	world := make([]Transform, len(skeleton.bones), context.temp_allocator)
	model.rest_world(skeleton, world)
	v := linalg.normalize0(world[hips].translation - 0.5 * (world[left].translation + world[right].translation))
	if linalg.dot(linalg.normalize0(world[head].translation - world[hips].translation), v) < 0.7 {
		return {}
	}
	for c in 0 ..< 3 {
		if abs(v[c]) > 0.9 {
			axis: [3]f32
			axis[c] = v[c] > 0 ? 1 : -1
			return axis
		}
	}
	return v
}

// Whether a rig's rest pose stands: its feet in the lower part of the body
// along its up axis (IK targets on the ground may sit lower) and well below
// its hips. A rest that lies down or folds (LaFAN1's BVH: every bone along
// one line, feet above the arms) shows no body; a clip's first frame does.
// Without feet to tell by, a body below the hips that lies flat, its height
// a sliver of its length, shows none either (a BVH whose rest lays every
// limb along one axis).
rest_stands :: proc(skeleton: Skeleton, mapping: Bone_Mapping) -> bool {
	hips, left, right := mapping.bones[.Hips], mapping.bones[.Foot_L], mapping.bones[.Foot_R]
	if hips < 0 || len(skeleton.bones) == 0 {
		return true
	}
	world := make([]Transform, len(skeleton.bones), context.temp_allocator)
	model.rest_world(skeleton, world)
	if left < 0 && right < 0 {
		up := up_vector(skeleton.up_axis)
		least, most := world[hips].translation, world[hips].translation
		for w, b in world {
			if is_ancestor(skeleton, hips, b) {
				least, most = linalg.min(least, w.translation), linalg.max(most, w.translation)
			}
		}
		extent := most - least
		along := linalg.dot(extent, up)
		return along >= 0.25 * linalg.length(extent - up * along)
	}
	up := standing_up(skeleton, mapping)
	if up == {} {
		up = up_vector(skeleton.up_axis)
	}
	low, high := max(f32), min(f32)
	for w in world {
		h := linalg.dot(w.translation, up)
		low, high = min(low, h), max(high, h)
	}
	feet := max(f32)
	for foot in ([2]int{left, right}) {
		if foot >= 0 {
			feet = min(feet, linalg.dot(world[foot].translation, up))
		}
	}
	height := max(high - low, 1e-6)
	return feet - low < 0.35 * height && linalg.dot(world[hips].translation, up) - feet > 0.3 * height
}

// A skeleton whose rest is a clip's frame: what a profile reads when the rest
// does not stand. The clip is on the skeleton's bones.
posed_skeleton :: proc(skeleton: Skeleton, clip: Clip, frame: int, allocator := context.allocator) -> Skeleton {
	if clip.bone_count != len(skeleton.bones) || frame < 0 || frame >= clip.frames {
		return skeleton
	}
	posed := skeleton
	posed.bones = make([]Bone, len(skeleton.bones), allocator)
	at := frame * clip.bone_count
	for b, i in skeleton.bones {
		posed.bones[i] = b
		posed.bones[i].rest = {clip.translations[at + i], clip.rotations[at + i], clip.scales[at + i]}
	}
	return posed
}

// The bones from the hips up to the mapping's head, the hips first: down the
// tree, or for MMD's split body the hips beside the upper body's chain from
// the first spine bone. nil when the head is joined to the hips neither way.
mapped_trunk :: proc(skeleton: Skeleton, mapping: Bone_Mapping, hips: int, allocator := context.allocator) -> []int {
	head, spine := mapping.bones[.Head], mapping.bones[.Spine_1]
	switch {
	case hips < 0 || head < 0:
		return nil
	case is_ancestor(skeleton, hips, head):
		return path_between(skeleton, hips, head, allocator)
	case spine >= 0 && skeleton.bones[spine].parent == skeleton.bones[hips].parent && is_ancestor(skeleton, spine, head):
		upper := path_between(skeleton, spine, head, context.temp_allocator)
		joined := make([]int, len(upper) + 1, allocator)
		joined[0] = hips
		copy(joined[1:], upper)
		return joined
	}
	return nil
}

// The bones from an ancestor down to a bone, both included.
path_between :: proc(skeleton: Skeleton, top, bottom: int, allocator := context.allocator) -> []int {
	path := make([dynamic]int, allocator)
	for b := bottom; b >= 0; b = skeleton.bones[b].parent {
		append(&path, b)
		if b == top {
			break
		}
	}
	slice.reverse(path[:])
	return path[:]
}

// Whether a trunk stands: its body segment points within about 30 degrees of up.
@(private)
is_upright :: proc(rig: Rig, body: []int) -> bool {
	if len(body) < 2 {
		return false
	}
	along := rig.position[body[len(body) - 1]] - rig.position[body[0]]
	length := linalg.length(along)
	return length > 0 && linalg.dot(along, rig.up) / length > 0.85
}

@(private)
limb_role :: proc(rig: Rig, from, at, head_at, trunk_length, body_length: int, chain: []int, upright: bool) -> Limb_Role {
	tip := chain[len(chain) - 1]
	low := rig.lowest[chain[0]] - rig.ground
	off_head := at > 0 && at == head_at
	for b in chain {
		#partial switch rig.names[b].kind {
		case .Tail:
			// No tail hangs from the head: a ponytail does.
			return off_head ? .Other : .Tail
		case .Wing:
			return .Wing
		case .Antenna:
			return .Antenna
		case .Jaw, .Ear, .Head, .Hair:
			// A part of the head, the head itself off a trunk that missed it,
			// or hair.
			return .Other
		}
	}
	// Wing bones past the hand, a wyvern's.
	if kind_below(rig, tip, .Wing) {
		return .Wing
	}
	// Middle chains may lean a little out of line by their far end (a tail);
	// none is named for a side.
	central := is_central(rig, chain[0]) && abs(across(rig, tip)) < 0.12 * rig.height && rig.names[chain[0]].side == .None
	// On a standing body, what leaves the trunk above the hips is an arm
	// however low it hangs, or down the middle hair or a cape, never a leg.
	if upright && at > 0 && !central && rig.names[chain[0]].kind != .Thigh {
		return .Arm
	}
	// Nothing off the mapped head is a leg, however low it hangs (an
	// elephant's trunk).
	if off_head {
		return .Other
	}
	// Behind the hips and not running forward again: a tail, on a body that
	// does not stand even where it hangs to the ground (a giraffe's).
	behind := at == 0 && linalg.dot(rig.position[tip] - rig.position[from], rig.forward) < 0 && linalg.dot(rig.position[tip] - rig.position[chain[0]], rig.forward) < 0.1 * rig.height
	// A leg reaches down from where it starts (a crab's claw resting on the
	// ground rises from it), and not far along the ground: a chain many times
	// longer than the body is tall is a rod's.
	descends := low < height_of(rig, chain[0]) - 0.02 * rig.height && chain_length(rig, chain) < 3 * rig.height
	if descends && low < GROUND_TOUCH * rig.height && !(central && (upright ? at > 0 : behind)) {
		return .Leg
	}
	// On a body that does not stand, a side limb hanging from the trunk most
	// of the way to the ground is a leg whose foot is left to an IK target (a
	// wolf's forelegs).
	if !upright && !central && descends && low < 0.5 * height_of(rig, from) && height_of(rig, tip) < height_of(rig, chain[0]) {
		return .Leg
	}
	if central {
		return behind ? .Tail : .Other
	}
	// A body of one bone has no arms or tail.
	if body_length < 2 {
		return .Other
	}
	// Off the trunk above the hips, below its end (the head, unless the trunk
	// is too short to reach one), reaching away: an arm.
	if at > 0 && (at < trunk_length - 1 || trunk_length < 3) && rig.count[chain[0]] >= 3 {
		return .Arm
	}
	if at > 0 && at == trunk_length - 1 {
		return .Other
	}
	// Off the hips, hanging back near the middle: a tail that leans aside,
	// unless its mirror twin hangs beside it (the two halves of a skirt) or
	// its name gives it a side.
	if at == 0 && linalg.dot(rig.position[tip] - rig.position[from], rig.forward) < 0 && abs(across(rig, tip)) < 0.2 * rig.height && !has_mirror(rig, chain[0]) && rig.names[chain[0]].side == .None {
		return .Tail
	}
	return .Arm
}

// Whether a bone below this one (itself excluded) is named for a kind.
@(private)
kind_below :: proc(rig: Rig, bone: int, kind: Role_Kind) -> bool {
	for c in rig.children[bone] {
		if rig.names[c].kind == kind || kind_below(rig, c, kind) {
			return true
		}
	}
	return false
}

// Wings on a body that does not stand: of a single pair of legs, when the
// body has another, much shorter pair of side limbs hanging lower than its
// trunk and nearer its middle, the long pair are the wings and the short pair
// the legs (a bird resting with its wings down).
@(private)
find_wings :: proc(rig: Rig, limbs: []Limb, upright: bool) {
	if upright {
		return
	}
	legs := make([dynamic]int, context.temp_allocator)
	others := make([dynamic]int, context.temp_allocator)
	for limb, i in limbs {
		#partial switch limb.role {
		case .Leg:
			append(&legs, i)
		case .Arm, .Other:
			if !is_central(rig, limb.chain.bones[0]) {
				append(&others, i)
			}
		}
	}
	if len(legs) != 2 || len(others) < 2 {
		return
	}
	long, reach := max(f32), max(f32)
	for i in legs {
		long = min(long, chain_length(rig, limbs[i].chain.bones))
		reach = min(reach, max_across(rig, limbs[i].chain.bones))
	}
	short := make([dynamic]int, context.temp_allocator)
	for i in others {
		bones := limbs[i].chain.bones
		if chain_length(rig, bones) * 1.5 <= long && max_across(rig, bones) * 2 <= reach && abs(across(rig, bones[len(bones) - 1])) > 0.04 * rig.height && height_of(rig, bones[len(bones) - 1]) < height_of(rig, bones[0]) {
			append(&short, i)
		}
	}
	if len(short) < 2 {
		return
	}
	for i in legs {
		limbs[i].role = .Wing
	}
	for i in short {
		limbs[i].role = .Leg
	}
}

// Hind legs folded at rest: on a body that does not stand, with one pair of
// legs, a mirrored pair of side limbs about as long, hanging down from the
// other end of the trunk, are legs too (a rat on its haunches, its feet left
// to IK targets on the ground).
@(private)
find_folded_legs :: proc(rig: Rig, limbs: []Limb, upright: bool) {
	if upright {
		return
	}
	legs := make([dynamic]int, context.temp_allocator)
	others := make([dynamic]int, context.temp_allocator)
	for limb, i in limbs {
		#partial switch limb.role {
		case .Leg:
			append(&legs, i)
		case .Arm, .Other:
			if !is_central(rig, limb.chain.bones[0]) {
				append(&others, i)
			}
		}
	}
	if len(legs) != 2 || len(others) != 2 {
		return
	}
	tip :: proc(limb: Limb) -> int {
		return limb.chain.bones[len(limb.chain.bones) - 1]
	}
	a, b := limbs[others[0]], limbs[others[1]]
	side_a, side_b := side_of(rig, tip(a)), side_of(rig, tip(b))
	if side_a == .None || side_b == .None || side_a == side_b {
		return
	}
	leg_length := min(chain_length(rig, limbs[legs[0]].chain.bones), chain_length(rig, limbs[legs[1]].chain.bones))
	for limb in ([2]Limb{a, b}) {
		length := chain_length(rig, limb.chain.bones)
		if length < 0.5 * leg_length || length > 2 * leg_length || height_of(rig, tip(limb)) >= height_of(rig, limb.chain.bones[0]) {
			return
		}
	}
	legs_at := 0.5 * (forward_of(rig, limbs[legs[0]]) + forward_of(rig, limbs[legs[1]]))
	others_at := 0.5 * (forward_of(rig, a) + forward_of(rig, b))
	if abs(legs_at - others_at) < 0.2 * rig.height {
		return
	}
	for i in others {
		limbs[i].role = .Leg
	}
}

// Legs held up: on a body that does not stand with two pairs of legs or more,
// a side limb named for a leg's parts is a leg, and one named for an arm's
// that hangs below where it leaves the trunk (a centipede rearing, its front
// legs off the ground, named as a biped's arms). A crab's claws rise from
// its body.
@(private)
find_raised_legs :: proc(rig: Rig, limbs: []Limb, upright: bool) {
	if upright {
		return
	}
	legs := 0
	for limb in limbs {
		legs += int(limb.role == .Leg)
	}
	if legs < 4 {
		return
	}
	for &limb in limbs {
		bones := limb.chain.bones
		if (limb.role != .Arm && limb.role != .Other) || (is_central(rig, bones[0]) && rig.names[bones[0]].side == .None) || chain_length(rig, bones) < 0.05 * rig.height {
			continue
		}
		from := rig.skeleton.bones[bones[0]].parent
		hangs := from >= 0 && rig.lowest[bones[0]] < linalg.dot(rig.position[from], rig.up)
		for b in bones {
			#partial switch rig.names[b].kind {
			case .Thigh, .Calf, .Foot, .Toe:
				limb.role = .Leg
			case .Clavicle, .Upper_Arm, .Forearm, .Hand:
				if hangs {
					limb.role = .Leg
				}
			}
		}
	}
}

// Wings: on a body with two legs that does not stand (a bird, a pterosaur),
// its pair of arms, unless they hang most of the way to the ground; on one
// that stands (a bat), arms longer than its legs reach down, held up, the
// hands above the shoulders (a rest in a T or A pose holds them level or low).
@(private)
find_flight_wings :: proc(rig: Rig, limbs: []Limb, standing: bool) {
	legs := make([dynamic]int, context.temp_allocator)
	arms := make([dynamic]int, context.temp_allocator)
	for limb, i in limbs {
		#partial switch limb.role {
		case .Leg:
			append(&legs, i)
		case .Arm:
			append(&arms, i)
		case .Wing:
			return
		}
	}
	if len(legs) != 2 || len(arms) != 2 {
		return
	}
	for i in arms {
		bones := limbs[i].chain.bones
		if standing {
			raised := len(bones) >= 2 && height_of(rig, bones[len(bones) - 1]) > height_of(rig, bones[1]) + 0.04 * rig.height
			if !raised {
				return
			}
			for l in legs {
				leg := limbs[l].chain.bones[0]
				if chain_length(rig, bones) <= 1.1 * (height_of(rig, leg) - (rig.lowest[leg] - rig.ground)) {
					return
				}
			}
		} else if from := rig.skeleton.bones[bones[0]].parent; from >= 0 && rig.lowest[bones[0]] - rig.ground < 0.5 * height_of(rig, from) {
			return
		}
	}
	for i in arms {
		limbs[i].role = .Wing
	}
}

@(private)
chain_length :: proc(rig: Rig, bones: []int) -> (length: f32) {
	for k in 1 ..< len(bones) {
		length += linalg.length(rig.position[bones[k]] - rig.position[bones[k - 1]])
	}
	return
}

@(private)
max_across :: proc(rig: Rig, bones: []int) -> (reach: f32) {
	for b in bones {
		reach = max(reach, abs(across(rig, b)))
	}
	return
}

@(private)
lowest_bone :: proc(rig: Rig, chain: []int) -> int {
	best, low := chain[len(chain) - 1], max(f32)
	for b in chain {
		h := height_of(rig, b)
		// The farthest of bones equally low.
		if h <= low + 0.005 * rig.height {
			best, low = b, min(h, low)
		}
	}
	return best
}

// Slots, the same on every rig with the body plan. Each kind of limb is paired
// across the body by mirror symmetry (each left one with the right one nearest
// it along the trunk), the pairs ordered front to back: one pair is left and
// right, two are front-left ... back-right, three or more leg-1-left,
// leg-1-right, leg-2-left, ... Limbs on the middle line are the tail, center,
// or for legs middle; numbered front to back when there are several.
@(private)
name_slots :: proc(rig: Rig, cnames: []Creature_Name, limbs: []Limb, known: bool) {
	Tier :: struct {
		left, right: int,
		at:          f32,
	}
	limb_forward :: proc(rig: Rig, cnames: []Creature_Name, limb: Limb, known: bool) -> f32 {
		return known ? forward_of(rig, limb) : creature_limb_forward(rig, cnames, limb)
	}
	for role in Limb_Role {
		lefts := make([dynamic]int, context.temp_allocator)
		rights := make([dynamic]int, context.temp_allocator)
		middles := make([dynamic]int, context.temp_allocator)
		for limb, i in limbs {
			if limb.role != role {
				continue
			}
			bones := limb.chain.bones
			side := side_of(rig, bones[len(bones) - 1])
			// A tail starting where the trunk does across it is the tail, wherever its end curls.
			if parent := rig.skeleton.bones[bones[0]].parent; role == .Tail && parent >= 0 && abs(across(rig, bones[0]) - across(rig, parent)) < 0.06 * rig.height {
				side = .None
			} else if side == .None && (has_mirror(rig, bones[0]) || (!known && creature_has_mirror(rig, cnames, bones[0]))) {
				// Slim limbs whose ends stay near the middle: the side their twin is not on.
				side = linalg.dot(rig.position[bones[0]] - rig.lateral * rig.center, rig.left) > 0 ? .Left : .Right
			} else if side == .None {
				side = rig.names[bones[0]].side
				if side == .None && !known {
					side = cnames[bones[0]].side
				}
			}
			switch side {
			case .Left:
				append(&lefts, i)
			case .Right:
				append(&rights, i)
			case .None:
				append(&middles, i)
			}
		}
		tiers := make([dynamic]Tier, context.temp_allocator)
		paired := make([]bool, len(rights), context.temp_allocator)
		for l in lefts {
			at := limb_forward(rig, cnames, limbs[l], known)
			best, gap := -1, max(f32)
			for r, k in rights {
				if d := abs(limb_forward(rig, cnames, limbs[r], known) - at); !paired[k] && d < gap {
					best, gap = k, d
				}
			}
			if best < 0 {
				append(&tiers, Tier{l, -1, at})
				continue
			}
			paired[best] = true
			append(&tiers, Tier{l, rights[best], 0.5 * (at + limb_forward(rig, cnames, limbs[rights[best]], known))})
		}
		for r, k in rights {
			if !paired[k] {
				append(&tiers, Tier{-1, r, limb_forward(rig, cnames, limbs[r], known)})
			}
		}
		slice.sort_by(tiers[:], proc(a, b: Tier) -> bool {return a.at > b.at})
		for tier, rank in tiers {
			for i, k in ([2]int{tier.left, tier.right}) {
				if i < 0 {
					continue
				}
				side_name := k == 0 ? "left" : "right"
				switch len(tiers) {
				case 1:
					limbs[i].slot = side_name
				case 2:
					limbs[i].slot = strings.concatenate({rank == 0 ? "front-" : "back-", side_name})
				case:
					limbs[i].slot = fmt.aprintf("%s-%d-%s", limb_role_name(role), rank + 1, side_name)
				}
			}
		}
		for a in 0 ..< len(middles) {
			for b in a + 1 ..< len(middles) {
				if limb_forward(rig, cnames, limbs[middles[b]], known) > limb_forward(rig, cnames, limbs[middles[a]], known) {
					middles[a], middles[b] = middles[b], middles[a]
				}
			}
		}
		base := role == .Tail ? "tail" : role == .Leg ? "middle" : "center"
		for i, rank in middles {
			limbs[i].slot = len(middles) > 1 ? fmt.aprintf("%s-%d", base, rank + 1) : base
		}
	}
}

@(private)
forward_of :: proc(rig: Rig, limb: Limb) -> f32 {
	return linalg.dot(rig.position[limb.chain.bones[0]], rig.forward)
}

@(private)
rig_kind :: proc(limbs: []Limb, upright, standing, known: bool) -> Rig_Kind {
	if known {
		return .Humanoid
	}
	legs, arms, wings := 0, 0, 0
	for limb in limbs {
		#partial switch limb.role {
		case .Leg:
			legs += 1
		case .Arm:
			arms += 1
		case .Wing:
			wings += 1
		}
	}
	switch {
	case standing && legs <= 2 && (arms >= 1 || (legs >= 1 && wings == 0)) && (known || legs > 0 || arms <= 2):
		return .Humanoid
	case legs == 4 && !upright:
		return .Quadruped
	case legs > 4 && !upright:
		return .Multiped
	}
	return .Other
}

// Spheres spread evenly along a chain by length: sphere k sits at (k+0.5)/count
// of the way, on the bone that part of the chain belongs to.
@(private)
place_spheres :: proc(rig: Rig, bones: []int, count: int, radius: f32) -> []Sphere {
	spheres := make([]Sphere, count)
	if len(bones) == 0 {
		return nil
	}
	lengths := make([]f32, len(bones), context.temp_allocator)
	total: f32
	for b, k in bones {
		// The last bone's length: as long as the one before it, or a sphere's width.
		if k + 1 < len(bones) {
			lengths[k] = linalg.length(rig.position[bones[k + 1]] - rig.position[b])
		} else {
			lengths[k] = k > 0 ? lengths[k - 1] : radius * 2
		}
		total += lengths[k]
	}
	for &s, i in spheres {
		at := (f32(i) + 0.5) / f32(count) * total
		k := 0
		for k < len(bones) - 1 && at > lengths[k] {
			at -= lengths[k]
			k += 1
		}
		s = {
			bone   = bones[k],
			along  = lengths[k] > 0 ? clamp(at / lengths[k], 0, 1) : 0,
			radius = radius,
		}
	}
	return spheres
}

// The trunk's spheres, shared between its segments by their lengths.
@(private)
place_trunk_spheres :: proc(rig: Rig, segments: []Chain) {
	lengths := make([]f32, len(segments), context.temp_allocator)
	total: f32
	for seg, i in segments {
		for k in 1 ..< len(seg.bones) {
			lengths[i] += linalg.length(rig.position[seg.bones[k]] - rig.position[seg.bones[k - 1]])
		}
		total += lengths[i]
	}
	left := TRUNK_SPHERES
	for &seg, i in segments {
		n := i == len(segments) - 1 ? left : max(1, int(f32(TRUNK_SPHERES) * lengths[i] / max(total, 1e-6) + 0.5))
		n = min(n, left - (len(segments) - 1 - i))
		left -= n
		seg.spheres = place_spheres(rig, seg.bones, n, 0.09 * rig.height)
	}
}

// ---- compatibility ------------------------------------------------------------

// Whether a source's motion fits a target: the same body plan with the same
// limb slots fits; limbs or roles the target lacks are lost; a different body
// plan does not fit (patch matching, step 6, is meant for it).
compatibility :: proc(source, target: Body_Profile, source_mapping, target_mapping: Bone_Mapping, allocator := context.allocator) -> (result: Compatibility) {
	context.allocator = allocator
	reasons := make([dynamic]string)
	affected := make([dynamic]string)
	if source.kind != target.kind {
		result.verdict = .Incompatible
		append(&reasons, fmt.aprintf("The source is %s and the target %s: their limbs do not correspond, so the motion has nowhere to go. Patch matching (step 6) will retarget between different body plans.", kind_name(source.kind), kind_name(target.kind)))
		for limb in source.limbs {
			append(&affected, limb_name(limb))
		}
		result.reasons, result.affected = reasons[:], affected[:]
		return
	}
	if source.creature != .None || target.creature != .None {
		if (source.creature == .Snake) != (target.creature == .Snake) {
			result.verdict = .Incompatible
			append(&reasons, "One rig is a limbless snake or worm and the other has a different anatomy. Patch matching (step 6) is meant for different body plans.")
			for limb in source.limbs {
				append(&affected, limb_name(limb))
			}
			if len(affected) == 0 {
				append(&affected, "trunk")
			}
			result.reasons, result.affected = reasons[:], affected[:]
			return
		}
		if (source.creature == .Generic) != (target.creature == .Generic) && source.kind == .Other && target.kind == .Other && leg_count(source) == 0 && leg_count(target) == 0 {
			result.verdict = .Incompatible
			append(&reasons, "One rig is an arbitrary branching creature and the other has a different body plan. Patch matching (step 6) is meant for different anatomies.")
			for limb in source.limbs {
				append(&affected, limb_name(limb))
			}
			if len(affected) == 0 {
				append(&affected, "trunk")
			}
			result.reasons, result.affected = reasons[:], affected[:]
			return
		}
	}
	// Legs carry the body: a different number of them is a different plan.
	if source_legs, target_legs := leg_count(source), leg_count(target); source_legs != target_legs {
		result.verdict = .Incompatible
		append(&reasons, fmt.aprintf("The source has %d legs and the target %d: their legs do not correspond one to one. Patch matching (step 6) will retarget between different leg layouts.", source_legs, target_legs))
		for limb in source.limbs {
			if limb.role == .Leg {
				append(&affected, limb_name(limb))
			}
		}
		result.reasons, result.affected = reasons[:], affected[:]
		return
	}
	include_other := source.creature == .Generic && target.creature == .Generic
	shared := 0
	missing_on_source := make([dynamic]string, context.temp_allocator)
	matches, used := pair_limbs(source, target)
	for limb, i in source.limbs {
		if limb.role == .Other && !include_other {
			continue
		}
		if used[i] {
			shared += 1
		} else {
			append(&affected, limb_name(limb))
		}
	}
	for limb, i in target.limbs {
		if matches[i] < 0 && (limb.role != .Other || include_other) {
			append(&missing_on_source, limb_name(limb))
		}
	}
	if len(affected) > 0 {
		append(&reasons, fmt.aprintf("The target has no %s: that motion is dropped.", strings.join(affected[:], ", ")))
	}
	if len(missing_on_source) > 0 {
		append(&reasons, fmt.aprintf("The source has no %s: on the target it stays at rest.", strings.join(missing_on_source[:], ", ")))
	}
	if source.kind == .Humanoid {
		fingers, roles := 0, make([dynamic]string, context.temp_allocator)
		for role in Role {
			if source_mapping.bones[role] >= 0 && target_mapping.bones[role] < 0 {
				if role_is_core(role) {
					append(&roles, ROLE_NAMES[role])
				} else {
					fingers += 1
				}
			}
		}
		if fingers > 0 {
			append(&reasons, fmt.aprintf("The target has fewer finger bones than the source: %d finger roles are dropped.", fingers))
			append(&affected, "fingers")
		}
		if len(roles) > 0 {
			append(&reasons, fmt.aprintf("The target lacks %s: their motion goes to the bones around them.", strings.join(roles[:], ", ")))
			append(&affected, ..roles[:])
		}
	}
	switch {
	case (source.creature != .None || target.creature != .None) && source.creature == .Snake && target.creature == .Snake:
		result.verdict = len(affected) > 0 ? .Compatible_With_Losses : .Compatible
	case shared == 0 && len(source.limbs) > 0:
		result.verdict = .Incompatible
		append(&reasons, "No limb of the source has a match on the target.")
	case len(affected) > 0:
		result.verdict = .Compatible_With_Losses
	case:
		result.verdict = .Compatible
	}
	result.reasons, result.affected = reasons[:], affected[:]
	return
}

// The compatibility preview and the motion solver must agree on which
// branches move. Reserve exact slots first; a generic shape may then
// match remaining branches on the same side, never across the midline.
@(private)
pair_limbs :: proc(source, target: Body_Profile) -> (matches: []int, used: []bool) {
	matches = make([]int, len(target.limbs), context.temp_allocator)
	used = make([]bool, len(source.limbs), context.temp_allocator)
	for limb, i in target.limbs {
		matches[i] = -1
		for from, k in source.limbs {
			if !used[k] && from.role == limb.role && from.slot == limb.slot {
				matches[i], used[k] = k, true
				break
			}
		}
	}
	if source.creature != .Generic || target.creature != .Generic {
		return
	}
	side :: proc(slot: string) -> Side {
		if strings.has_suffix(slot, "left") {
			return .Left
		}
		return strings.has_suffix(slot, "right") ? .Right : .None
	}
	for limb, i in target.limbs {
		if matches[i] >= 0 || limb.role != .Other {
			continue
		}
		for from, k in source.limbs {
			if !used[k] && from.role == .Other && side(from.slot) == side(limb.slot) {
				matches[i], used[k] = k, true
				break
			}
		}
	}
	return
}

leg_count :: proc(profile: Body_Profile) -> (legs: int) {
	for limb in profile.limbs {
		legs += limb.role == .Leg ? 1 : 0
	}
	return
}

// A limb in words: "left leg", "front-right leg", "tail".
limb_name :: proc(limb: Limb, allocator := context.allocator) -> string {
	role := limb_role_name(limb.role)
	if limb.slot == role || limb.slot == "" || strings.has_prefix(limb.slot, strings.concatenate({role, "-"}, context.temp_allocator)) {
		if limb.slot != "" && limb.slot != role {
			return strings.clone(limb.slot, allocator)
		}
		return fmt.aprintf("%s", role, allocator = allocator)
	}
	return fmt.aprintf("%s %s", limb.slot, role, allocator = allocator)
}

limb_role_name :: proc(role: Limb_Role) -> string {
	switch role {
	case .Leg:
		return "leg"
	case .Arm:
		return "arm"
	case .Wing:
		return "wing"
	case .Tail:
		return "tail"
	case .Antenna:
		return "antenna"
	case .Other:
	}
	return "other"
}

kind_name :: proc(kind: Rig_Kind) -> string {
	switch kind {
	case .Humanoid:
		return "a humanoid"
	case .Quadruped:
		return "a quadruped"
	case .Multiped:
		return "a many-legged body"
	case .Other:
	}
	return "another body plan"
}

verdict_name :: proc(verdict: Verdict) -> string {
	switch verdict {
	case .Compatible:
		return "compatible"
	case .Compatible_With_Losses:
		return "compatible with losses"
	case .Incompatible:
	}
	return "incompatible"
}

// Whether a rig stands in a T or an A pose: the upper arms' angle below the
// horizontal, under 25 degrees for a T.
rest_pose_of :: proc(skeleton: Skeleton, mapping: Bone_Mapping) -> Rest_Pose {
	rig := analyze(skeleton, context.temp_allocator, standing_up(skeleton, mapping))
	total, count: f32 = 0, 0
	pairs := [2][2]Role{{.Upper_Arm_L, .Forearm_L}, {.Upper_Arm_R, .Forearm_R}}
	for pair in pairs {
		a, b := mapping.bones[pair[0]], mapping.bones[pair[1]]
		if a < 0 || b < 0 {
			continue
		}
		d := linalg.normalize0(rig.position[b] - rig.position[a])
		total += -linalg.dot(d, rig.up)
		count += 1
	}
	if count == 0 {
		return .Unknown
	}
	// sin 25 degrees.
	return total / count < 0.42 ? .T : .A
}
