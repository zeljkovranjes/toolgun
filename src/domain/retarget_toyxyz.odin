package domain

// Bone mappings as the Toyxyz Blender Retargeter saves and loads them (its
// Bone Mapping Export and Import): per rig, every role's bone name, and the
// spine and neck chains from the hips up.

import "core:fmt"

TOYXYZ_MAPPING_FORMAT :: "toyxyz_live_retarget.bone_mapping"
TOYXYZ_MAPPING_VERSION :: 1

// One rig's side of such a file. bones lists every Toyxyz role in its order,
// with "" for none.
Toyxyz_Side :: struct {
	roles: []string,
	bones: []string,
	spine: []string,
	neck:  []string,
}

@(private = "file")
TOYXYZ_SIDES := [2]string{"Left", "Right"}
@(private = "file")
TOYXYZ_LIMB := [8]string{"Shoulder", "Arm", "ForeArm", "Hand", "Leg", "Shin", "Foot", "ToeBase"}
@(private = "file")
TOYXYZ_FINGERS := [5]string{"Thumb", "Index", "Middle", "Ring", "Pinky"}
@(private = "file")
TOYXYZ_TOES := [5]string{"BigToe", "SecondToe", "MiddleToe", "FourthToe", "LittleToe"}
@(private = "file")
LIMB_ROLES := [2][8]Role {
	{.Clavicle_L, .Upper_Arm_L, .Forearm_L, .Hand_L, .Thigh_L, .Calf_L, .Foot_L, .Toe_L},
	{.Clavicle_R, .Upper_Arm_R, .Forearm_R, .Hand_R, .Thigh_R, .Calf_R, .Foot_R, .Toe_R},
}

// Every Toyxyz role in the order its files list them, and the role each one
// plays here (ok false for one toolgun has none of: a fingertip, a toe digit).
toyxyz_roles :: proc(allocator := context.allocator) -> (names: []string, roles: []Role, known: []bool) {
	n := 2 + 2 * len(TOYXYZ_LIMB) + 2 * len(TOYXYZ_FINGERS) * 4 + 2 * len(TOYXYZ_TOES) * 3
	names = make([]string, n, allocator)
	roles = make([]Role, n, allocator)
	known = make([]bool, n, allocator)
	at := 0
	add :: proc(names: []string, roles: []Role, known: []bool, at: ^int, name: string, role: Role, ok: bool) {
		names[at^], roles[at^], known[at^] = name, role, ok
		at^ += 1
	}
	add(names, roles, known, &at, "Hips", .Hips, true)
	add(names, roles, known, &at, "Head", .Head, true)
	for side, s in TOYXYZ_SIDES {
		for part, p in TOYXYZ_LIMB {
			add(names, roles, known, &at, fmt.aprintf("%s%s", side, part, allocator = allocator), LIMB_ROLES[s][p], true)
		}
	}
	for side, s in TOYXYZ_SIDES {
		for finger, f in TOYXYZ_FINGERS {
			for segment in 1 ..= 4 {
				// Segments 1-3 are toolgun's; the fourth (a tip) has no role.
				role := Role(int(Role.Thumb_1_L) + s * 15 + f * 3 + min(segment, 3) - 1)
				add(names, roles, known, &at, fmt.aprintf("%s%s%d", side, finger, segment, allocator = allocator), role, segment <= 3)
			}
		}
	}
	for side in TOYXYZ_SIDES {
		for toe in TOYXYZ_TOES {
			for segment in 1 ..= 3 {
				add(names, roles, known, &at, fmt.aprintf("%s%s%d", side, toe, segment, allocator = allocator), .Hips, false)
			}
		}
	}
	return
}

// A mapping as one side of a Toyxyz file: its bones' names by role, and the
// mapped spine bones (hips first) and neck.
toyxyz_side_of :: proc(skeleton: Skeleton, mapping: Bone_Mapping, allocator := context.allocator) -> (side: Toyxyz_Side) {
	names, roles, known := toyxyz_roles(allocator)
	side.roles = names
	side.bones = make([]string, len(names), allocator)
	for role, i in roles {
		if known[i] {
			if b := mapping.bones[role]; b >= 0 {
				side.bones[i] = skeleton.bones[b].name
			}
		}
	}
	// The chain is positional. A missing middle role must not shift the
	// chest down one role when the file is read back.
	for role, i in ([3]Role{.Spine_3, .Spine_2, .Spine_1}) {
		if b := mapping.bones[role]; b >= 0 {
			if side.spine == nil {
				side.spine = make([]string, 3 - i, allocator)
			}
			side.spine[2 - i] = skeleton.bones[b].name
		}
	}
	if b := mapping.bones[.Neck]; b >= 0 {
		side.neck = make([]string, 1, allocator)
		side.neck[0] = skeleton.bones[b].name
	}
	return
}

// The mapping a Toyxyz side gives skeleton, by bone name; the names it gives
// that skeleton lacks are in missing. A spine of more than three bones keeps
// its first, middle and last; a neck chain its first.
mapping_from_toyxyz :: proc(skeleton: Skeleton, side: Toyxyz_Side, allocator := context.allocator) -> (mapping: Bone_Mapping, missing: []string) {
	mapping = mapping_empty()
	lost := make([dynamic]string, allocator)
	set_role :: proc(skeleton: Skeleton, mapping: ^Bone_Mapping, lost: ^[dynamic]string, role: Role, name: string) {
		if name == "" {
			return
		}
		b := find_bone(skeleton, name)
		if b < 0 {
			append(lost, name)
			return
		}
		mapping.bones[role] = b
		mapping.confidence[role] = 1
	}
	names, roles, known := toyxyz_roles(context.temp_allocator)
	for name, i in names {
		if !known[i] {
			continue
		}
		for r, k in side.roles {
			if r == name && k < len(side.bones) {
				set_role(skeleton, &mapping, &lost, roles[i], side.bones[k])
			}
		}
	}
	spine := side.spine
	switch {
	case len(spine) > 3:
		set_role(skeleton, &mapping, &lost, .Spine_1, spine[0])
		set_role(skeleton, &mapping, &lost, .Spine_2, spine[len(spine) / 2])
		set_role(skeleton, &mapping, &lost, .Spine_3, spine[len(spine) - 1])
	case:
		for name, k in spine {
			set_role(skeleton, &mapping, &lost, Role(int(Role.Spine_1) + k), name)
		}
	}
	if len(side.neck) > 0 {
		set_role(skeleton, &mapping, &lost, .Neck, side.neck[0])
	}
	return mapping, lost[:]
}
