// Reference rigs: the stock skin copied onto the fitted knees, ankles and
// elbows (SkinTransfer), and the stock joint weight sharing where it could
// not be copied (JointBlend). Each joint type is kept only when it validates
// at least as well as before.
package domain

import "core:c/libc"
import "core:math"
import "core:slice"
import "core:strings"

RIG_SKIN_TRANSFER_REACH :: f32(0.65)
RIG_SKIN_TRANSFER_FADE :: f32(0.2)

// The outcome of the last transfer and blend, for diagnostics.
rig_skin_transfer_last_outcome: string
rig_joint_blend_last_outcome: string

@(private = "file")
Limb :: struct {
	upper, joint, below: int,
	roles:               []string,
}

// SkinTransfer.Coordinates: along the limb in lower-segment lengths, the
// angle around the segment's bone axis and the distance from it.
@(private = "file")
limb_coordinates :: proc(x: [3]f32, bones: []Rig_Bone, limb: Limb) -> (u, angle, radius: f32) {
	a := bones[limb.upper].position
	j := bones[limb.joint].position
	b := limb.below >= 0 ? bones[limb.below].position : j + (j - a)
	length := rig_distance(j, b)
	u = rig_reference_skin_position(x, a, j, b, length)
	bone, child := limb.upper, j
	if u >= 0 {
		bone, child = limb.joint, b
	}
	inverse := rig_q_inverse(bones[bone].rotation)
	origin := bones[bone].position
	local := rig_rotate(inverse, x - origin)
	axis := rig_normalize(rig_rotate(inverse, child - origin))
	perpendicular := local - axis * rig_dot(local, axis)
	e1 := rig_normalize(rig_cross(axis, abs(axis.x) < 0.9 ? [3]f32{1, 0, 0} : [3]f32{0, 1, 0}))
	e2 := rig_cross(axis, e1)
	return u, libc.atan2(rig_dot(perpendicular, e2), rig_dot(perpendicular, e1)), rig_length(perpendicular) / length
}

@(private = "file")
dominant :: proc(row: []Rig_Influence) -> int {
	best, weight := -1, math.NEG_INF_F32
	for w in row {
		if w.weight > weight {
			weight = w.weight
			best = int(w.bone)
		}
	}
	return best
}

@(private = "file")
folds :: proc(r: Rig_Validation_Report) -> int {
	n := 0
	for t in r.stress_tests {
		n += t.reversed_triangles
	}
	return n
}

@(private = "file")
bad_joints :: proc(character: ^Rig_Character, rig: ^Rig_Generated, geometry: ^Rig_Validation_Geometry) -> int {
	n := 0
	for c in rig_joint_coverage_measure(character, rig, geometry, context.temp_allocator) {
		if rig_joint_coverage_bad(c.result) {
			n += 1
		}
	}
	return n
}

// SkinTransfer.Apply: kept lists the joint types that validated.
rig_skin_transfer_apply :: proc(character: ^Rig_Character, rig_in: ^Rig_Generated) -> (rig: ^Rig_Generated, kept: []string) {
	rig = rig_in
	reference := rig.profile.reference
	if reference == nil || reference.surface == nil || rig.weights == nil || !rig_report_passed(rig.report) {
		rig_skin_transfer_last_outcome = "skipped"
		return rig, nil
	}
	done := make([dynamic]string, 0, 3)
	outcomes := make([dynamic]string, 0, 3, context.temp_allocator)
	for group in ([3]string{"Knee", "Ankle", "Elbow"}) {
		next, outcome := transfer(character, rig, group)
		append(&outcomes, strings.concatenate({group, ": ", outcome}, context.temp_allocator))
		if next != rig {
			append(&done, group)
		}
		rig = next
	}
	rig_skin_transfer_last_outcome = strings.join(outcomes[:], " | ")
	return rig, done[:]
}

@(private = "file")
Stock_Sample :: struct {
	u, angle: f32,
	weights:  []Rig_Influence,
}

@(private = "file")
transfer :: proc(character: ^Rig_Character, rig: ^Rig_Generated, group: string) -> (result: ^Rig_Generated, outcome: string) {
	reference := rig.profile.reference
	surface := reference.surface
	stock := reference.bones
	owner := make([]string, len(rig.bones), context.temp_allocator)
	for b in 0 ..< len(rig.bones) {
		owner[b] = rig_reference_owner(rig, b)
	}
	limbs := make([dynamic]Limb, 0, 2, context.temp_allocator)
	for side in Rig_Side {
		upper, joint, below: string
		switch group {
		case "Knee":
			upper, joint, below = rig_role("UpperLeg", side), rig_role("LowerLeg", side), rig_role("Foot", side)
		case "Ankle":
			upper, joint, below = rig_role("LowerLeg", side), rig_role("Foot", side), rig_role("Toe", side)
		case:
			upper, joint, below = rig_role("UpperArm", side), rig_role("LowerArm", side), rig_role("Hand", side)
		}
		u, j, b := rig_bone_index(rig, upper), rig_bone_index(rig, joint), rig_bone_index(rig, below)
		if u < 0 || j < 0 {
			continue
		}
		roles := group == "Ankle" ? slice.clone([]string{upper, joint, below}) : slice.clone([]string{upper, joint})
		append(&limbs, Limb{u, j, b, roles})
	}
	contains :: proc(roles: []string, role: string) -> bool {
		for r in roles {
			if r == role {
				return true
			}
		}
		return false
	}
	weights := make(Rig_Weights, len(rig.weights))
	for part, p in rig.weights {
		weights[p] = make([][]Rig_Influence, len(part))
		for row, v in part {
			weights[p][v] = slice.clone(row)
		}
	}
	matched, eligible := 0, 0
	Near :: struct {
		distance: f32,
		order:    int,
		weights:  []Rig_Influence,
	}
	for limb in limbs {
		buckets := make(map[int][dynamic]Stock_Sample, 64, context.temp_allocator)
		for v in 0 ..< len(surface.vertices) {
			d := dominant(surface.weights[v])
			if d < 0 || !contains(limb.roles, owner[d]) {
				continue
			}
			u, angle, radius := limb_coordinates(surface.vertices[v], stock, limb)
			if abs(u) > RIG_SKIN_TRANSFER_REACH + 0.05 || radius > 0.8 {
				continue
			}
			key := int(math.floor(u / 0.02))
			list, ok := &buckets[key]
			if !ok {
				buckets[key] = make([dynamic]Stock_Sample, 0, 16, context.temp_allocator)
				list = &buckets[key]
			}
			append(list, Stock_Sample{u, angle, surface.weights[v]})
		}
		if len(buckets) == 0 {
			continue
		}
		nearest := make([dynamic]Near, 0, 64, context.temp_allocator)
		blended := make([dynamic]Rig_Influence, 0, 16, context.temp_allocator)
		for part, p in character.meshes {
			for x, v in part.vertices {
				d := dominant(rig.weights[p][v])
				if d < 0 || !contains(limb.roles, owner[d]) {
					continue
				}
				u, angle, radius := limb_coordinates(x, rig.bones, limb)
				if radius > 0.8 {
					continue
				}
				fade := rig_clamp((RIG_SKIN_TRANSFER_REACH - abs(u)) / RIG_SKIN_TRANSFER_FADE, 0, 1)
				if fade <= 0 {
					continue
				}
				eligible += 1
				clear(&nearest)
				key := int(math.floor(u / 0.02))
				for k in key - 3 ..= key + 3 {
					list, ok := buckets[k]
					if !ok {
						continue
					}
					for s in list {
						du := (s.u - u) / 0.03
						da := f32(ieee_remainder(f64(s.angle - angle), 2 * math.PI)) / 0.25
						append(&nearest, Near{du * du + da * da, len(nearest), s.weights})
					}
				}
				if len(nearest) == 0 {
					continue
				}
				slice.sort_by(nearest[:], proc(a, b: Near) -> bool {return a.distance < b.distance || a.distance == b.distance && a.order < b.order})
				clear(&blended)
				total: f32 = 0
				add :: proc(blended: ^[dynamic]Rig_Influence, bone: i32, weight: f32) {
					for &b in blended {
						if b.bone == bone {
							b.weight += weight
							return
						}
					}
					append(blended, Rig_Influence{bone, weight})
				}
				for n in nearest[:min(4, len(nearest))] {
					w := 1 / (n.distance + 1e-3)
					total += w
					for i in n.weights {
						add(&blended, i.bone, i.weight * w)
					}
				}
				non_deform := false
				for b in blended {
					if !rig.bones[b.bone].deform {
						non_deform = true
					}
				}
				if non_deform {
					continue
				}
				for &b in blended {
					b.weight = b.weight / total * fade
				}
				if fade < 1 {
					for w in rig.weights[p][v] {
						add(&blended, w.bone, w.weight * (1 - fade))
					}
				}
				positive := make([dynamic]Rig_Influence, 0, len(blended), context.temp_allocator)
				for b in blended {
					if b.weight > 0 {
						append(&positive, b)
					}
				}
				weights[p][v] = rig_skinning_cleanup(positive[:], len(rig.bones), rig.profile.maximum_influences)
				matched += 1
			}
		}
	}
	if matched == 0 {
		return rig, "no matches"
	}
	candidate := new(Rig_Generated)
	candidate^ = {profile = rig.profile, bones = rig.bones, anatomy = rig.anatomy, weights = weights}
	candidate.report = rig_validator_validate_and_repair(character, candidate)
	geometry := rig_validation_geometry_make(character)
	bad_after := bad_joints(character, candidate, geometry)
	bad_before := bad_joints(character, rig, geometry)
	keep := rig_report_passed(candidate.report) && folds(candidate.report) <= folds(rig.report) && bad_after <= bad_before
	outcome = strings.concatenate({keep ? "kept" : "rejected"})
	if !keep {
		return rig, outcome
	}
	append(&candidate.report.joint_stress_tests, ..rig.report.joint_stress_tests[:])
	candidate.report.repairs = rig.report.repairs
	candidate.report.repair_passes = rig.report.repair_passes
	return candidate, outcome
}

// Math.IEEERemainder: x - y * round-half-even(x / y).
@(private = "file")
ieee_remainder :: proc(x, y: f64) -> f64 {
	q := x / y
	r := math.floor(q + 0.5)
	if r - q == 0.5 && math.mod(r, 2) != 0 {
		r -= 1
	}
	return x - y * r
}

// JointBlend.Apply: the stock joint profiles applied joint by joint, both
// sides together, skipping the joints the transfer kept.
rig_joint_blend_apply :: proc(character: ^Rig_Character, rig_in: ^Rig_Generated, skip: []string = nil) -> ^Rig_Generated {
	rig := rig_in
	reference := rig.profile.reference
	if reference == nil || len(reference.joint_profiles) == 0 || rig.weights == nil || !rig_report_passed(rig.report) {
		rig_joint_blend_last_outcome = "skipped"
		return rig
	}
	// Groups by joint name, in first-seen order.
	groups := make([dynamic]string, 0, 3, context.temp_allocator)
	for p in reference.joint_profiles {
		name := p.name[:strings.index_byte(p.name, '.')]
		seen := false
		for g in groups {
			if g == name {
				seen = true
			}
		}
		if !seen {
			append(&groups, name)
		}
	}
	outcomes := make([dynamic]string, 0, 3, context.temp_allocator)
	for group in groups {
		skipped := false
		for s in skip {
			if s == group {
				skipped = true
			}
		}
		if skipped {
			continue
		}
		profiles := make([dynamic]Rig_Joint_Profile, 0, 2, context.temp_allocator)
		for p in reference.joint_profiles {
			if strings.has_prefix(p.name, group) && p.name[len(group)] == '.' {
				append(&profiles, p)
			}
		}
		candidate, changed := blend(character, rig, profiles[:])
		if candidate == nil {
			append(&outcomes, strings.concatenate({group, ": no joint vertices"}, context.temp_allocator))
			continue
		}
		_ = changed
		geometry := rig_validation_geometry_make(character)
		bad_after := bad_joints(character, candidate, geometry)
		bad_before := bad_joints(character, rig, geometry)
		keep := rig_report_passed(candidate.report) && folds(candidate.report) <= folds(rig.report) && bad_after <= bad_before
		append(&outcomes, strings.concatenate({group, keep ? ": kept" : ": rejected"}, context.temp_allocator))
		if !keep {
			continue
		}
		append(&candidate.report.joint_stress_tests, ..rig.report.joint_stress_tests[:])
		candidate.report.repairs = rig.report.repairs
		candidate.report.repair_passes = rig.report.repair_passes
		rig = candidate
	}
	rig_joint_blend_last_outcome = strings.join(outcomes[:], " | ")
	return rig
}

@(private = "file")
blend :: proc(character: ^Rig_Character, rig: ^Rig_Generated, profiles: []Rig_Joint_Profile) -> (candidate: ^Rig_Generated, changed: int) {
	bone_named :: proc(rig: ^Rig_Generated, name: string) -> int {
		for b, i in rig.bones {
			if strings.equal_fold(b.name, name) {
				return i
			}
		}
		return -1
	}
	weights := make(Rig_Weights, len(rig.weights))
	for part, p in rig.weights {
		weights[p] = make([][]Rig_Influence, len(part))
		for row, v in part {
			weights[p][v] = slice.clone(row)
		}
	}
	member := make([]int, len(rig.bones), context.temp_allocator)
	next := make([dynamic]Rig_Influence, 0, 16, context.temp_allocator)
	for profile in profiles {
		above, joint := bone_named(rig, profile.above), bone_named(rig, profile.joint)
		below := len(profile.below) > 0 ? bone_named(rig, profile.below) : -1
		members := make([]int, len(profile.bones), context.temp_allocator)
		valid := above >= 0 && joint >= 0
		for name, m in profile.bones {
			members[m] = bone_named(rig, name)
			if members[m] < 0 || !rig.bones[members[m]].deform {
				valid = false
			}
		}
		if !valid {
			continue
		}
		a, j := rig.bones[above].position, rig.bones[joint].position
		b := below >= 0 ? rig.bones[below].position : j + (j - a)
		length := rig_distance(j, b)
		if length < 1e-4 {
			continue
		}
		slice.fill(member, -1)
		for m, k in members {
			member[m] = k
		}
		reach := f32(RIG_JOINT_PROFILE_HALF) * RIG_JOINT_PROFILE_STEP
		for part, p in weights {
			for v in 0 ..< len(part) {
				x := character.meshes[p].vertices[v]
				if min(rig_distance(x, rig_closest_on_segment(x, a, j)), rig_distance(x, rig_closest_on_segment(x, j, b))) > length * 0.35 {
					continue
				}
				u := rig_reference_skin_position(x, a, j, b, length)
				if abs(u) > reach {
					continue
				}
				row := part[v]
				// LINQ's Sum of floats accumulates in double.
				total_sum: f64 = 0
				for w in row {
					if member[w.bone] >= 0 {
						total_sum += f64(w.weight)
					}
				}
				total := f32(total_sum)
				if total < 0.5 {
					continue
				}
				fraction := rig_clamp((reach - abs(u)) / (reach * 0.4), 0, 1)
				share := rig_joint_profile_at(profile, u, context.temp_allocator)
				clear(&next)
				add :: proc(next: ^[dynamic]Rig_Influence, bone: i32, weight: f32) {
					for &n in next {
						if n.bone == bone {
							n.weight += weight
							return
						}
					}
					append(next, Rig_Influence{bone, weight})
				}
				for w in row {
					add(&next, w.bone, member[w.bone] >= 0 ? w.weight * (1 - fraction) : w.weight)
				}
				for m in 0 ..< len(members) {
					if share[m] > 0 {
						add(&next, i32(members[m]), share[m] * total * fraction)
					}
				}
				positive := make([dynamic]Rig_Influence, 0, len(next), context.temp_allocator)
				for n in next {
					if rig_finite_f(n.weight) && n.weight > 0 {
						append(&positive, n)
					}
				}
				part[v] = rig_skinning_cleanup(positive[:], len(rig.bones), rig.profile.maximum_influences)
				changed += 1
			}
		}
	}
	if changed == 0 {
		return nil, 0
	}
	candidate = new(Rig_Generated)
	candidate^ = {profile = rig.profile, bones = rig.bones, anatomy = rig.anatomy, weights = weights}
	candidate.report = rig_validator_validate(character, candidate)
	return candidate, changed
}
