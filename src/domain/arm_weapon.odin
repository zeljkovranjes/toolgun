package domain

// The Arm Retargeter's weapons (Code/Target: WeaponAnimGraph.Classify,
// WeaponClipBuilder.Combine). A weapon's clips and the retargeted arms are
// written as one skeleton and one clip per sequence, so its graph plays both
// with one clock and a hands model bonemerges onto it with stock components.

import "core:strings"

Weapon_Action :: enum u8 {
	Idle,
	Fire,
	Reload,
	Reload_Empty,
	Deploy,
	Holster,
}

WEAPON_ACTION_NAMES := [Weapon_Action]string {
	.Idle         = "Idle",
	.Fire         = "Fire",
	.Reload       = "Reload",
	.Reload_Empty = "ReloadEmpty",
	.Deploy       = "Deploy",
	.Holster      = "Holster",
}

// The action a weapon clip plays, by name; additive clips play none.
classify_weapon_clip :: proc(name: string) -> (action: Weapon_Action, ok: bool) {
	value := strings.to_lower(name, context.temp_allocator)
	if strings.has_suffix(value, "_delta") || strings.contains(value, "additive") {
		return
	}
	switch {
	case strings.has_prefix(value, "reload"):
		return strings.contains(value, "empty") ? .Reload_Empty : .Reload, true
	case strings.has_prefix(value, "deploy"):
		return .Deploy, true
	case strings.has_prefix(value, "holster"):
		return .Holster, true
	case strings.has_prefix(value, "idle"):
		return .Idle, true
	case value == "fire" || value == "shoot" || value == "attack" || strings.has_prefix(value, "fire_") || strings.has_prefix(value, "shoot_") || strings.has_prefix(value, "attack_"):
		return .Fire, true
	}
	return
}

// The bones of a weapon's skeleton the arms own: every mapped bone, its
// ancestors and the arm's helpers.
arm_owned_bones :: proc(rig: Arm_Skeleton, mapping: Hand_Mapping, allocator := context.temp_allocator) -> []bool {
	out := make([]bool, len(rig.bones), allocator)
	mark :: proc(rig: Arm_Skeleton, out: []bool, bone: int) {
		if bone < 0 {
			return
		}
		out[bone] = true
		for p := rig.bones[bone].parent; p >= 0; p = rig.bones[p].parent {
			out[p] = true
		}
	}
	for h in mapping.hands {
		for b in ([4]int{h.wrist, h.clavicle, h.upper_arm, h.forearm}) {
			mark(rig, out, b)
		}
		for d in h.digits {
			for b in digit_bones(d) {
				mark(rig, out, b)
			}
		}
		for b in h.helpers {
			mark(rig, out, b)
		}
	}
	return out
}

// A weapon's skeleton with the target's arms in it: the weapon's bones, a
// target bone taking the place of the weapon's arm bone of its name, the
// target's roots moved by -offset (the source eye is the owner's origin).
// Grip bones (hr_grip_L/R) under weapon_root carry where each wrist is held.
Combined_Rig :: struct {
	skeleton:    Arm_Skeleton,
	// Per combined bone: its source bone, its target bone (-1 for none).
	from_source: []int,
	from_target: []int,
	// Per side: the grip bone and the target wrist it holds (-1 for none).
	grip:        [Hand_Side]int,
	grip_wrist:  [Hand_Side]int,
	offset:      [3]f32,
}

GRIP_BONE_NAMES := [Hand_Side]string {
	.Left  = "hr_grip_L",
	.Right = "hr_grip_R",
}

combine_rigs :: proc(source: Arm_Skeleton, source_map: Hand_Mapping, target: Arm_Skeleton, target_map: Hand_Mapping, offset: [3]f32, grips: bool, allocator := context.allocator) -> (c: Combined_Rig, error: string) {
	context.allocator = allocator
	owned := arm_owned_bones(source, source_map)
	target_names := make(map[string]int, len(target.bones), context.temp_allocator)
	for b, i in target.bones {
		target_names[b.name] = i
	}
	clashes := make([dynamic]string, context.temp_allocator)
	for b, i in source.bones {
		if _, clash := target_names[b.name]; clash && !owned[i] {
			append(&clashes, b.name)
		}
		for side in Hand_Side {
			if grips && b.name == GRIP_BONE_NAMES[side] {
				append(&clashes, b.name)
			}
		}
	}
	if len(clashes) > 0 {
		return {}, strings.concatenate({"These weapon bones have the names of target bones but are not arm bones, so the hands cannot bonemerge by name: ", strings.join(clashes[:], ", ", context.temp_allocator)})
	}
	names := make([dynamic]string, context.temp_allocator)
	parents := make([dynamic]string, context.temp_allocator)
	rests := make([dynamic]Arm_XForm, context.temp_allocator)
	sources := make([dynamic]int, context.temp_allocator)
	targets := make([dynamic]int, context.temp_allocator)
	put_target :: proc(target: Arm_Skeleton, t: int, offset: [3]f32, names, parents: ^[dynamic]string, rests: ^[dynamic]Arm_XForm) {
		b := target.bones[t]
		rest := b.rest
		if b.parent < 0 {
			rest.pos -= offset
		}
		append(names, b.name)
		append(parents, b.parent < 0 ? "" : target.bones[b.parent].name)
		append(rests, rest)
	}
	for b, i in source.bones {
		if t, replaced := target_names[b.name]; replaced {
			put_target(target, t, offset, &names, &parents, &rests)
			append(&sources, i)
			append(&targets, t)
			continue
		}
		append(&names, b.name)
		append(&parents, b.parent < 0 ? "" : source.bones[b.parent].name)
		append(&rests, b.rest)
		append(&sources, i)
		append(&targets, -1)
	}
	for b, t in target.bones {
		if arm_bone_index(source, b.name) >= 0 {
			continue
		}
		put_target(target, t, offset, &names, &parents, &rests)
		append(&sources, -1)
		append(&targets, t)
	}
	c.grip = {.Left = -1, .Right = -1}
	c.grip_wrist = {.Left = -1, .Right = -1}
	if grips {
		holder := arm_bone_index(source, "weapon_root")
		for hand in target_map.hands {
			parent := holder >= 0 ? source.bones[holder].name : ""
			append(&names, GRIP_BONE_NAMES[hand.side])
			append(&parents, parent)
			// At the wrist's rest, in its holder's frame.
			wrist := target.rest_world[hand.wrist]
			wrist.pos -= offset
			if holder >= 0 {
				wrist = arm_to_local(source.rest_world[holder], wrist)
			}
			append(&rests, wrist)
			append(&sources, -1)
			append(&targets, -1)
		}
	}
	skeleton: Arm_Skeleton
	if skeleton, error = arm_skeleton_make(names[:], parents[:], rests[:]); error != "" {
		return
	}
	c.skeleton = skeleton
	c.offset = offset
	c.from_source = make([]int, len(skeleton.bones))
	c.from_target = make([]int, len(skeleton.bones))
	for b, i in skeleton.bones {
		k := -1
		for name, j in names {
			if name == b.name {
				k = j
				break
			}
		}
		c.from_source[i] = sources[k]
		c.from_target[i] = targets[k]
	}
	if grips {
		for hand in target_map.hands {
			c.grip[hand.side] = arm_bone_index(skeleton, GRIP_BONE_NAMES[hand.side])
			c.grip_wrist[hand.side] = arm_bone_index(skeleton, target.bones[hand.wrist].name)
		}
	}
	return
}

// One frame of the combined rig: the weapon's own tracks, the retargeted
// arms (roots moved by -offset) and the grip bones where the wrists are.
combine_frame :: proc(c: Combined_Rig, source: Arm_Skeleton, source_locals: []Arm_XForm, target: Arm_Skeleton, target_locals: []Arm_XForm, out: []Arm_XForm) {
	for b, i in c.skeleton.bones {
		if t := c.from_target[i]; t >= 0 {
			out[i] = target_locals[t]
			if target.bones[t].parent < 0 {
				out[i].pos -= c.offset
			}
		} else if s := c.from_source[i]; s >= 0 {
			out[i] = source_locals[s]
		} else {
			out[i] = b.rest
		}
	}
	has_grip := false
	for side in Hand_Side {
		has_grip ||= c.grip[side] >= 0
	}
	if !has_grip {
		return
	}
	world := make([]Arm_XForm, len(c.skeleton.bones), context.temp_allocator)
	arm_to_world(c.skeleton, out, world)
	for side in Hand_Side {
		g := c.grip[side]
		if g < 0 {
			continue
		}
		parent := c.skeleton.bones[g].parent
		wrist := world[c.grip_wrist[side]]
		out[g] = parent < 0 ? wrist : arm_to_local(world[parent], wrist)
	}
}
