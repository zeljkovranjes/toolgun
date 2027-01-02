package domain

import "core:strings"

// Where on the body a finding is, for a window to mark.

// What a limb is called: its place, and what it is where its place does not say.
anim_limb_name :: proc(limb: Limb, allocator := context.temp_allocator) -> string {
	role := limb_role_name(limb.role)
	if strings.contains(limb.slot, role) {
		return limb.slot
	}
	return strings.concatenate({limb.slot, " ", role}, allocator)
}

// The bone a limb is known by in NAME.anim.json: the one that stands or holds,
// else its last.
anim_limb_bone :: proc(body: Anim_Body, limb: int) -> int {
	for ends in ([2][]Anim_Foot{body.feet, body.hands}) {
		for end in ends {
			if end.limb == limb {
				return end.bone
			}
		}
	}
	bones := body.profile.limbs[limb].chain.bones
	return len(bones) > 0 ? bones[len(bones) - 1] : -1
}

// Marks a limb's bones and all that hangs on them.
anim_mark_limb :: proc(body: Anim_Body, limb: int, marked: []bool) {
	bones := body.profile.limbs[limb].chain.bones
	if len(bones) > 0 {
		for &m, b in marked {
			m ||= anim_below(body.skeleton, b, bones[0])
		}
	}
}

// The bones a finding is about, and the one to look at; -1 when it is about the
// whole body.
anim_finding_bones :: proc(body: Anim_Body, f: Anim_Finding, allocator := context.allocator) -> (marked: []bool, at: int) {
	marked = make([]bool, len(body.skeleton.bones), allocator)
	at = -1
	switch f.kind {
	case .Shake, .Jolt, .Flip, .Floor, .Seam, .Join:
		for b, i in body.skeleton.bones {
			if b.name == f.part {
				marked[i], at = true, i
				return
			}
		}
	case .Slide, .Float, .Twist:
		for foot in body.feet {
			if foot.slot == f.part {
				at = foot.bone
				anim_mark_limb(body, foot.limb, marked)
			}
		}
	case .Through:
		// "a part in another".
		for name, i in strings.split(f.part, " in ", context.temp_allocator) {
			if name == "trunk" {
				anim_mark_trunk(body, marked)
				continue
			}
			for limb, k in body.profile.limbs {
				if anim_limb_name(limb) == name {
					anim_mark_limb(body, k, marked)
					if i == 0 || at < 0 {
						at = anim_limb_bone(body, k)
					}
				}
			}
		}
	case .Balance, .Fall:
	}
	return
}

@(private = "file")
anim_mark_trunk :: proc(body: Anim_Body, marked: []bool) {
	limbs := make([]bool, len(marked), context.temp_allocator)
	for _, k in body.profile.limbs {
		anim_mark_limb(body, k, limbs)
	}
	for limb, b in limbs {
		marked[b] ||= !limb
	}
}
