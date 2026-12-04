// Rig profiles (RigProfiles): the canonical humanoid bones, profile checks,
// and the three complete reference rigs built from an installed s&box
// model's skeleton and stock skin (ReferenceArmature, ReferenceSkin,
// CitizenProfiles).
package domain

import "core:math"
import "core:slice"
import "core:strings"

import "../formats/model"
import "../formats/resource"

// The profile name and its reference model, per kind (CitizenProfiles).
// Human Citizen Male and Female now share human.vmdl; each takes its own
// _REF.fbx beside it.
Rig_Reference_Source :: struct {
	name:  string,
	id:    string,
	// The model whose ModelDoc settings the rig carries, an s&box path.
	model: string,
	// The stock skinned reference beside it, an s&box path.
	skin:  string,
}

RIG_REFERENCE_SOURCES := [Rig_Profile_Kind]Rig_Reference_Source {
	.Citizen = {"Citizen (Complete)", "reference:models/citizen/citizen.vmdl", "models/citizen/citizen.vmdl", "models/citizen/citizen_REF.fbx"},
	.Human_Male = {"Human Citizen Male (Complete)", "reference:models/citizen_human/citizen_human_male.vmdl", "models/citizen_human/human.vmdl", "models/citizen_human/citizen_human_male_REF.fbx"},
	.Human_Female = {"Human Citizen Female (Complete)", "reference:models/citizen_human/citizen_human_female.vmdl", "models/citizen_human/human.vmdl", "models/citizen_human/citizen_human_female_REF.fbx"},
}

// The s&box names of the canonical roles (the library's "sbox-human" map).
@(private = "file")
citizen_name :: proc(role: string, allocator := context.allocator) -> string {
	base := role
	side := ""
	if dot := strings.index_byte(role, '.'); dot >= 0 {
		base, side = role[:dot], role[dot + 1:]
	}
	mapped := ""
	switch base {
	case "Root":
		mapped = "root"
	case "Pelvis":
		mapped = "pelvis"
	case "SpineLower":
		mapped = "spine_0"
	case "SpineMid":
		mapped = "spine_1"
	case "Chest":
		mapped = "spine_2"
	case "Neck":
		mapped = "neck_0"
	case "Head":
		mapped = "head"
	case "Clavicle":
		mapped = "clavicle"
	case "UpperArm":
		mapped = "arm_upper"
	case "LowerArm":
		mapped = "arm_lower"
	case "Hand":
		mapped = "hand"
	case "UpperLeg":
		mapped = "leg_upper"
	case "LowerLeg":
		mapped = "leg_lower"
	case "Foot":
		mapped = "ankle"
	case "Toe":
		mapped = "ball"
	}
	if side == "" {
		return mapped != "" ? mapped : base
	}
	if mapped == "" {
		finger := strings.to_lower(base[:len(base) - 1], context.temp_allocator)
		joint := int(base[len(base) - 1] - '0')
		digits := [4]string{"0", "1", "2", "3"}
		return strings.concatenate({"finger_", finger, "_", digits[joint - 1], "_", side}, allocator)
	}
	return strings.concatenate({mapped, "_", side}, allocator)
}

// Profiles.CanonicalBones: the canonical humanoid, named as s&box names it.
rig_canonical_bones :: proc(fingers := 5, allocator := context.allocator) -> []Rig_Bone_Definition {
	context.allocator = allocator
	bones := make([dynamic]Rig_Bone_Definition, 0, 64)
	add :: proc(bones: ^[dynamic]Rig_Bone_Definition, role, parent: string, required := true, deform := true) {
		append(bones, Rig_Bone_Definition{role = role, name = citizen_name(role), parent = parent, required = required, deform = deform})
	}
	add(&bones, "Root", "", true, false)
	add(&bones, "Pelvis", "Root")
	add(&bones, "SpineLower", "Pelvis")
	add(&bones, "SpineMid", "SpineLower")
	add(&bones, "Chest", "SpineMid")
	add(&bones, "Neck", "Chest")
	add(&bones, "Head", "Neck")
	for side in Rig_Side {
		r :: proc(s: string, side: Rig_Side) -> string {
			return rig_role(s, side)
		}
		add(&bones, r("Clavicle", side), "Chest")
		add(&bones, r("UpperArm", side), r("Clavicle", side))
		add(&bones, r("LowerArm", side), r("UpperArm", side))
		add(&bones, r("Hand", side), r("LowerArm", side))
		add(&bones, r("UpperLeg", side), "Pelvis")
		add(&bones, r("LowerLeg", side), r("UpperLeg", side))
		add(&bones, r("Foot", side), r("LowerLeg", side))
		add(&bones, r("Toe", side), r("Foot", side), false)
		digits := [4]string{"", "1", "2", "3"}
		for finger in RIG_FINGERS[:fingers] {
			for j in 1 ..= 3 {
				parent := j == 1 ? r("Hand", side) : r(strings.concatenate({finger, digits[j - 1]}, context.temp_allocator), side)
				add(&bones, r(strings.concatenate({finger, digits[j]}, context.temp_allocator), side), parent, false)
			}
		}
	}
	return bones[:]
}

// RigProfile.Validate: "" for a valid profile, else what is wrong.
rig_profile_validate :: proc(p: ^Rig_Profile) -> string {
	if p.version != 1 {
		return "Unsupported rig profile version."
	}
	if p.maximum_influences < 1 || p.maximum_influences > 8 {
		return "Influence limit must be between 1 and 8."
	}
	if len(p.bones) == 0 {
		return "A profile needs bones."
	}
	roles := make(map[string]bool, len(p.bones), context.temp_allocator)
	names := make(map[string]bool, len(p.bones), context.temp_allocator)
	for b in p.bones {
		lower := strings.to_lower(b.name, context.temp_allocator)
		if b.role in roles || strings.trim_space(b.name) == "" || lower in names {
			return "Duplicate or empty profile bone."
		}
		roles[b.role] = true
		names[lower] = true
		if b.parent != "" && !(b.parent in roles) {
			return "Profile parents must precede their children."
		}
		if b.parent == b.role || !rig_finite_f(b.roll) {
			return "Invalid bone frame."
		}
		if placement, ok := b.placement.?; ok && (!rig_finite_f(placement.fraction) || placement.fraction < 0 || placement.fraction > 1) {
			return "Invalid helper bone placement."
		}
	}
	if p.reference == nil {
		roots := 0
		for b in p.bones {
			if b.parent == "" {
				roots += 1
			}
		}
		if roots != 1 {
			return "A profile needs exactly one root."
		}
	} else if e := rig_reference_armature_validate(p.reference, p.bones); e != "" {
		return e
	}
	for b in p.bones {
		if placement, ok := b.placement.?; ok && (!(placement.start_role in roles) || !(placement.end_role in roles)) {
			return "Unknown helper bone anchor."
		}
	}
	return ""
}

// ReferenceArmature.Validate.
rig_reference_armature_validate :: proc(r: ^Rig_Reference_Armature, definitions: []Rig_Bone_Definition) -> string {
	if strings.trim_space(r.model_path) == "" || !rig_finite_f(r.model_scale) || r.model_scale <= 0 || len(r.bones) != len(definitions) {
		return "Invalid reference armature."
	}
	for b, i in r.bones {
		d := definitions[i]
		length_sq := rig_q_length_sq(b.rotation)
		parent_role := b.parent < 0 ? "" : r.bones[b.parent].role
		if b.parent >= i || b.parent < -1 || !rig_finite(b.position) || !rig_finite_f(length_sq) || abs(length_sq - 1) > 0.001 || b.name != d.name || b.role != d.role || b.deform != d.deform || d.parent != parent_role {
			return strings.concatenate({"Reference hierarchy or bind transform is invalid: ", b.name})
		}
	}
	for b in r.bones {
		if b.parent < 0 {
			return ""
		}
	}
	return "The reference has no root."
}

// ReferenceArmature.Create: roles from the canonical s&box names (root_IK is
// the Root, unknown bones "Reference:<name>"), the stock skin's joint
// profiles and surface.
rig_reference_armature_create :: proc(id, name, model_path: string, bones: []Rig_Bone, model_doc: string, scale: f32, joint_profiles: []Rig_Joint_Profile, surface: ^Rig_Reference_Surface, allocator := context.allocator) -> (profile: ^Rig_Profile, error: string) {
	context.allocator = allocator
	canonical := rig_canonical_bones(5, context.temp_allocator)
	mapped := make([]Rig_Bone, len(bones))
	for b, i in bones {
		mapped[i] = b
		role := ""
		for d in canonical {
			if strings.equal_fold(d.name, b.name) {
				// canonical is scratch memory; the profile outlives it.
				role = strings.clone(d.role)
				break
			}
		}
		if role == "" {
			role = b.name == "root_IK" ? "Root" : strings.concatenate({"Reference:", b.name})
		}
		mapped[i].role = role
	}
	reference := new(Rig_Reference_Armature)
	reference^ = {
		model_path     = model_path,
		model_doc      = model_doc,
		model_scale    = scale,
		bones          = mapped,
		joint_profiles = joint_profiles,
		surface        = surface,
	}
	definitions := make([]Rig_Bone_Definition, len(mapped))
	for b, i in mapped {
		definitions[i] = {role = b.role, name = b.name, parent = b.parent < 0 ? "" : mapped[b.parent].role, required = true, deform = b.deform}
	}
	profile = new(Rig_Profile)
	profile^ = {version = 1, id = id, name = name, rest_pose = .T_Pose, maximum_influences = 4, bones = definitions, reference = reference}
	if e := rig_profile_validate(profile); e != "" {
		return nil, e
	}
	return profile, ""
}

// The reference's bones from its compiled model, as CitizenProfiles reads
// them through Model: each bone's model-space bind transform (the source's
// Z-up inches, ScaleAndMirror applied by the compiler) turned into canonical
// Y-up centimetres, parents before children, deforming where the stock skin
// weights them. The skin's bind (each cluster's TransformLink, in the FBX's
// frame, link_factor to canonical centimetres) must sit where the model's
// bones rest: fitting moves helpers by their offsets in the reference, and
// an offset read in another pose puts them outside the body.
rig_reference_bones :: proc(compiled: []resource.Bone, skin: model.Skin_Data, link_factor, scale: f32, allocator := context.allocator) -> (bones: []Rig_Bone, error: string) {
	context.allocator = allocator
	weighted := rig_reference_skin_weighted_bones(skin)
	if len(weighted) == 0 {
		return nil, "The reference contains no skin clusters."
	}
	// Model.GetBoneTransform: the parent-relative bind composed down the chain.
	positions := make([][3]f32, len(compiled), context.temp_allocator)
	rotations := make([]quaternion128, len(compiled), context.temp_allocator)
	done := make([]bool, len(compiled), context.temp_allocator)
	world :: proc(compiled: []resource.Bone, i: int, positions: [][3]f32, rotations: []quaternion128, done: []bool) {
		if done[i] {
			return
		}
		b := compiled[i]
		positions[i], rotations[i] = b.position, b.rotation
		if p := b.parent; p >= 0 && p < len(compiled) && p != i {
			world(compiled, p, positions, rotations, done)
			positions[i] = positions[p] + rig_rotate(rotations[p], b.position)
			rotations[i] = rig_q_mul(rotations[p], b.rotation)
		}
		done[i] = true
	}
	// Parents before children (CitizenProfiles' Visit).
	order := make([dynamic]int, 0, len(compiled), context.temp_allocator)
	slot := make([]int, len(compiled), context.temp_allocator)
	slice.fill(slot, -1)
	visit :: proc(compiled: []resource.Bone, i: int, order: ^[dynamic]int, slot: []int) {
		if slot[i] >= 0 {
			return
		}
		if p := compiled[i].parent; p >= 0 && p < len(compiled) && p != i {
			visit(compiled, p, order, slot)
		}
		slot[i] = len(order)
		append(order, i)
	}
	for i in 0 ..< len(compiled) {
		world(compiled, i, positions, rotations, done)
		visit(compiled, i, &order, slot)
	}
	inverse_basis := rig_quat(-.5, -.5, -.5, .5)
	list := make([]Rig_Bone, len(order))
	for i, k in order {
		b := compiled[i]
		p := positions[i]
		parent := b.parent >= 0 && b.parent < len(compiled) ? slot[b.parent] : -1
		list[k] = {name = b.name, parent = parent, position = [3]f32{p.y, p.z, p.x} * 2.54, rotation = rig_q_normalize_raw(rig_q_mul(inverse_basis, rotations[i])), deform = weighted[b.name] or_else false}
	}
	for c in skin.clusters {
		if !c.is_model || !c.has_link {
			continue
		}
		k := -1
		for b, j in list {
			if strings.equal_fold(b.name, c.bone) {
				k = j
				break
			}
		}
		if k < 0 {
			if weighted[c.bone] or_else false {
				return nil, strings.concatenate({"The reference skin weights ", c.bone, ", which its model lacks."})
			}
			continue
		}
		if rig_distance(list[k].position, c.link * link_factor) > .1 * 2.54 * scale {
			return nil, strings.concatenate({"The reference's model rests away from its skin's bind pose at ", c.bone, "."})
		}
	}
	return list, ""
}

// ReferenceSkin.WeightedBones: the bones a cluster with positive weight
// moves (compared without case).
rig_reference_skin_weighted_bones :: proc(skin: model.Skin_Data, allocator := context.temp_allocator) -> map[string]bool {
	result := make(map[string]bool, 64, allocator)
	for c in skin.clusters {
		if !c.is_model || c.bone == "" {
			continue
		}
		positive := false
		for w in c.weights {
			if w > 0 {
				positive = true
				break
			}
		}
		if positive {
			result[c.bone] = true
		}
	}
	return result
}

// ReferenceSkin.Position: along a limb in lower-limb lengths from the joint,
// negative above.
rig_reference_skin_position :: proc(x, above, joint, below: [3]f32, length: f32) -> f32 {
	down := rig_normalize(below - joint)
	up := rig_normalize(joint - above)
	d := x - joint
	along := rig_dot(d, down)
	return along > 0 ? along / length : rig_dot(d, up) / length
}

// ReferenceSkin.JointProfiles: the stock knee, ankle and elbow weight
// sharing, measured on the reference mesh.
rig_reference_skin_joint_profiles :: proc(skin: model.Skin_Data, allocator := context.allocator) -> []Rig_Joint_Profile {
	context.allocator = allocator
	// Each bone's first cluster link (clusters in file order).
	Link :: struct {
		name:  string,
		point: [3]f32,
	}
	links := make([dynamic]Link, 0, 64, context.temp_allocator)
	for c in skin.clusters {
		if c.bone == "" || !c.has_link {
			continue
		}
		seen := false
		for l in links {
			if strings.equal_fold(l.name, c.bone) {
				seen = true
			}
		}
		if !seen {
			append(&links, Link{c.bone, c.link})
		}
	}
	link_of :: proc(links: []Link, name: string) -> (point: [3]f32, ok: bool) {
		for l in links {
			if strings.equal_fold(l.name, name) {
				return l.point, true
			}
		}
		return {}, false
	}
	Spec :: struct {
		name, above, joint, below, prefix, end: string,
	}
	result := make([dynamic]Rig_Joint_Profile, 0, 6)
	samples := 2 * RIG_JOINT_PROFILE_HALF + 1
	for side in ([2]string{"L", "R"}) {
		specs := [3]Spec {
			{"Knee", strings.concatenate({"leg_upper_", side, "_twist0"}), strings.concatenate({"leg_lower_", side, "_twist0"}), strings.concatenate({"ankle_", side}), "leg_", strings.concatenate({"ankle_", side})},
			{"Ankle", strings.concatenate({"leg_lower_", side, "_twist0"}), strings.concatenate({"ankle_", side}), "", "leg_lower_", strings.concatenate({"ankle_", side})},
			{"Elbow", strings.concatenate({"arm_upper_", side, "_twist0"}), strings.concatenate({"arm_lower_", side, "_twist0"}), strings.concatenate({"hand_", side}), "arm_", strings.concatenate({"hand_", side})},
		}
		for spec in specs {
			a, has_a := link_of(links[:], spec.above)
			j, has_j := link_of(links[:], spec.joint)
			if !has_a || !has_j {
				continue
			}
			b := j + (j - a)
			if spec.below != "" {
				if next, ok := link_of(links[:], spec.below); ok {
					b = next
				}
			}
			length := rig_distance(j, b)
			if length < 1e-4 {
				continue
			}
			member :: proc(n, end, prefix, side: string) -> bool {
				lower := strings.to_lower(n, context.temp_allocator)
				if lower == strings.to_lower(end, context.temp_allocator) {
					return true
				}
				if strings.has_prefix(prefix, "leg_") && strings.has_prefix(lower, strings.to_lower(strings.concatenate({"ball_", side}, context.temp_allocator), context.temp_allocator)) {
					return true
				}
				if strings.has_prefix(lower, prefix) && strings.has_suffix(lower, strings.to_lower(strings.concatenate({"_", side}, context.temp_allocator), context.temp_allocator)) {
					return true
				}
				return strings.has_prefix(lower, prefix) && strings.contains(lower, strings.to_lower(strings.concatenate({"_", side, "_"}, context.temp_allocator), context.temp_allocator))
			}
			members := make([dynamic]string, 0, 16, context.temp_allocator)
			for l in links {
				if member(l.name, spec.end, spec.prefix, side) {
					append(&members, l.name)
				}
			}
			slice.sort(members[:])
			sums := make([]f64, samples * len(members), context.temp_allocator)
			// Each skinned vertex's weight per member bone, keyed by geometry and vertex.
			Key :: struct {
				geometry, vertex: int,
			}
			rows := make(map[Key][]f64, 1024, context.temp_allocator)
			order := make([dynamic]Key, 0, 1024, context.temp_allocator)
			for c in skin.clusters {
				m := -1
				for name, k in members {
					if name == c.bone {
						m = k
						break
					}
				}
				if m < 0 || c.geometry < 0 {
					continue
				}
				for k in 0 ..< len(c.indexes) {
					key := Key{c.geometry, int(c.indexes[k])}
					row, ok := rows[key]
					if !ok {
						row = make([]f64, len(members), context.temp_allocator)
						rows[key] = row
						append(&order, key)
					}
					row[m] += c.weights[k]
				}
			}
			for key in order {
				row := rows[key]
				x := skin.geometries[key.geometry].points[key.vertex]
				if min(rig_distance(x, rig_closest_on_segment(x, a, j)), rig_distance(x, rig_closest_on_segment(x, j, b))) > length * 0.35 {
					continue
				}
				u := rig_reference_skin_position(x, a, j, b, length)
				sample := int(rig_round(u / RIG_JOINT_PROFILE_STEP)) + RIG_JOINT_PROFILE_HALF
				if sample < 0 || sample > 2 * RIG_JOINT_PROFILE_HALF {
					continue
				}
				for m in 0 ..< len(members) {
					sums[sample * len(members) + m] += row[m]
				}
			}
			shares := make([][]f32, samples)
			for s in 0 ..< samples {
				total: f64 = 0
				for m in 0 ..< len(members) {
					total += sums[s * len(members) + m]
				}
				shares[s] = make([]f32, len(members))
				for m in 0 ..< len(members) {
					shares[s][m] = total > 0 ? f32(sums[s * len(members) + m] / total) : 0
				}
			}
			sum_of :: proc(row: []f32) -> f32 {
				t: f32 = 0
				for x in row {
					t += x
				}
				return t
			}
			measured := make([]bool, samples, context.temp_allocator)
			for s in 0 ..< samples {
				measured[s] = sum_of(shares[s]) > 0
			}
			for s in 0 ..< samples {
				if measured[s] {
					continue
				}
				nearest, distance := -1, max(int)
				for t in 0 ..< samples {
					if measured[t] && abs(t - s) < distance {
						distance = abs(t - s)
						nearest = t
					}
				}
				if nearest >= 0 {
					shares[s] = shares[nearest]
				}
			}
			complete := true
			for s in shares {
				if !(sum_of(s) > 0) {
					complete = false
				}
			}
			if complete {
				append(&result, Rig_Joint_Profile{strings.concatenate({spec.name, ".", side}), spec.above, spec.joint, spec.below, slice.clone(members[:]), shares})
			}
		}
	}
	return result[:]
}

// ReferenceSkin.Surface: the stock mesh with each vertex's normalized
// weights on the armature's bones.
rig_reference_skin_surface :: proc(skin: model.Skin_Data, bones: []Rig_Bone, allocator := context.allocator) -> (surface: ^Rig_Reference_Surface, error: string) {
	context.allocator = allocator
	offsets := make([]int, len(skin.geometries), context.temp_allocator)
	vertex_count := 0
	for g, i in skin.geometries {
		offsets[i] = vertex_count
		vertex_count += len(g.points)
	}
	vertices := make([][3]f32, vertex_count)
	triangles := make([dynamic]i32, 0, vertex_count * 6)
	polygon := make([dynamic]i32, 0, 8, context.temp_allocator)
	for g, i in skin.geometries {
		copy(vertices[offsets[i]:], g.points)
		clear(&polygon)
		for raw in g.polygons {
			append(&polygon, i32(offsets[i]) + (raw < 0 ? ~raw : raw))
			if raw >= 0 {
				continue
			}
			for k := 1; k + 1 < len(polygon); k += 1 {
				append(&triangles, polygon[0], polygon[k], polygon[k + 1])
			}
			clear(&polygon)
		}
	}
	Entry :: struct {
		bone:   i32,
		weight: f32,
	}
	influences := make([][dynamic]Entry, vertex_count, context.temp_allocator)
	for c in skin.clusters {
		if c.geometry < 0 {
			continue
		}
		b := -1
		for bone, k in bones {
			if strings.equal_fold(bone.name, c.bone) {
				b = k
				break
			}
		}
		if b < 0 {
			continue
		}
		for k in 0 ..< len(c.indexes) {
			v := offsets[c.geometry] + int(c.indexes[k])
			if v >= vertex_count || !(c.weights[k] > 0) {
				continue
			}
			found := false
			for &e in influences[v] {
				if e.bone == i32(b) {
					e.weight += f32(c.weights[k])
					found = true
				}
			}
			if !found {
				if influences[v] == nil {
					influences[v] = make([dynamic]Entry, 0, 4, context.temp_allocator)
				}
				append(&influences[v], Entry{i32(b), f32(c.weights[k])})
			}
		}
	}
	weights := make([][]Rig_Influence, vertex_count)
	any := false
	for row, v in influences {
		// LINQ's Sum of floats accumulates in double.
		total_sum: f64 = 0
		for e in row {
			total_sum += f64(e.weight)
		}
		total := f32(total_sum)
		if total <= 0 {
			continue
		}
		out := make([]Rig_Influence, len(row))
		for e, k in row {
			out[k] = {e.bone, e.weight / total}
		}
		slice.stable_sort_by(out, proc(a, b: Rig_Influence) -> bool {return a.weight > b.weight})
		weights[v] = out
		any = true
	}
	if len(triangles) == 0 || !any {
		return nil, "The reference has no skinned surface."
	}
	surface = new(Rig_Reference_Surface)
	surface^ = {vertices, triangles[:], weights}
	return surface, ""
}

// Builds one of the three reference profiles from its sources
// (CitizenProfiles.Load): the bones of its compiled model, the weights of its
// _REF.fbx (link_factor: the FBX's units to canonical centimetres), and the
// ModelDoc settings and scale of the model.
rig_reference_profile :: proc(kind: Rig_Profile_Kind, compiled: []resource.Bone, skin: model.Skin_Data, link_factor: f32, model_doc: string, scale: f32, allocator := context.allocator) -> (profile: ^Rig_Profile, error: string) {
	context.allocator = allocator
	source := RIG_REFERENCE_SOURCES[kind]
	bones: []Rig_Bone
	if bones, error = rig_reference_bones(compiled, skin, link_factor, scale); error != "" {
		return
	}
	surface: ^Rig_Reference_Surface
	if surface, error = rig_reference_skin_surface(skin, bones); error != "" {
		return
	}
	_ = math.PI
	return rig_reference_armature_create(source.id, source.name, source.model, bones, model_doc, scale, rig_reference_skin_joint_profiles(skin), surface)
}
