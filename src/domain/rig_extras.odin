// What a skinned import keeps of its own rig. Its humanoid joints give way
// to the profile's skeleton, but:
//
// - the skin the artist painted is carried onto that skeleton, joint for
//   joint, instead of being solved again from the mesh;
// - bones the profile has no equivalent for (a tail, hair, a skirt, ears)
//   are kept under the profile bone that takes their parent's place, with
//   the weights their file gave them.
//
// New weights can still be asked for. The fit then sees the character
// without what the extra bones carry, which it would hang on a leg.
package domain

import "base:runtime"
import "core:fmt"
import "core:mem/virtual"
import "core:slice"
import "core:strings"
import "core:sync"

// The role of an extra bone in a generated rig: this, then its name.
RIG_EXTRA_PREFIX :: "Extra:"

Rig_Extra_Bone :: struct {
	name:     string,
	// Among the extra bones (parents first), -1 under a profile bone.
	parent:   int,
	// The role its nearest mapped ancestor plays.
	attach:   Role,
	position: [3]f32,
}

// Shared by the wizard's copies. Only fit is made later, under lock.
Rig_Extras :: struct {
	dense:       ^Rig_Character,
	fingerprint: u64,
	bones:       []Rig_Extra_Bone,
	// The file has usable paint. Only vertices without it need a fit.
	skinned:     bool,
	bare:        int,
	// Weighted joints with neither a role nor a mapped ancestor.
	unmapped:    int,
	// Per source bone: its extra bone or -1, the role whose profile bone
	// takes its weight otherwise, and whether it is a limb's twist helper.
	extra:       []int,
	fold:        []Role,
	twist:       []bool,
	// The pose the detection used, indexed by the character's vertices.
	origin:      ^Rig_Source_Pose,
	lock:        sync.Mutex,
	tried:       bool,
	// What a fit for new weights sees: the character without the
	// triangles extra bones carry, and the pose indexed by its vertices.
	fit:         ^Rig_Character,
	source:      ^Rig_Source_Pose,
	// Per mesh: each vertex's vertex in fit, -1 where it was left out; nil
	// where fit has the whole mesh.
	to_fit:      [][]i32,
	// Per mesh: all of it rides extra bones (an Accessory in fit).
	whole:       []bool,
	arena:       virtual.Arena,
}

@(private = "file")
extras_mutex: sync.Mutex
@(private = "file")
extras: [dynamic]^Rig_Extras

// What a character keeps of its file's rig, nil for one with nothing to
// keep (unskinned, or its skeleton was not the one the detection used).
rig_extras_of :: proc(character: ^Rig_Character) -> ^Rig_Extras {
	sync.mutex_lock(&extras_mutex)
	defer sync.mutex_unlock(&extras_mutex)
	for x in extras {
		if x.dense == character && x.fingerprint == rig_character_fingerprint(character) {
			return x
		}
	}
	return nil
}

rig_extras_release :: proc(character: ^Rig_Character) {
	sync.mutex_lock(&extras_mutex)
	found: ^Rig_Extras
	for x, i in extras {
		if x.dense == character {
			found = x
			unordered_remove(&extras, i)
			break
		}
	}
	sync.mutex_unlock(&extras_mutex)
	if found != nil {
		extras_free(found)
	}
}

@(private = "file")
extras_free :: proc(x: ^Rig_Extras) {
	if x.fit != nil {
		rig_sections_release(x.fit)
		rig_validation_release(x.fit)
		rig_geometry_release(x.fit)
		rig_proxy_release(x.fit)
		rig_trunk_release(x.fit)
	}
	virtual.arena_destroy(&x.arena)
	free(x, runtime.heap_allocator())
}

// Twist and muscle helpers ride a limb the profile already skins with
// helpers of its own. Their weight goes back to the limb.
@(private = "file")
helper_name :: proc(name: string) -> (helper, twist: bool) {
	lower := strings.to_lower(name, context.temp_allocator)
	if strings.contains(lower, "twist") {
		return true, true
	}
	if strings.contains(lower, "helper") || strings.contains(lower, "corrective") {
		return true, false
	}
	token := strings.builder_make(context.temp_allocator)
	for i := 0; i <= len(lower); i += 1 {
		if i < len(lower) && lower[i] >= 'a' && lower[i] <= 'z' {
			strings.write_byte(&token, lower[i])
			continue
		}
		switch strings.to_string(token) {
		case "roll":
			return true, true
		case "ulna", "wrist", "elbow", "bicep", "tricep", "deltoid", "trapezius", "pectoral", "latt", "knee", "quadricep":
			return true, false
		}
		strings.builder_reset(&token)
	}
	return false, false
}

// The joint after a limb segment's, for the segments a twist helper rides.
@(private = "file")
segment_end :: proc(role: Role) -> (next: Role, limb: bool) {
	#partial switch role {
	case .Upper_Arm_L:
		return .Forearm_L, true
	case .Forearm_L:
		return .Hand_L, true
	case .Upper_Arm_R:
		return .Forearm_R, true
	case .Forearm_R:
		return .Hand_R, true
	case .Thigh_L:
		return .Calf_L, true
	case .Calf_L:
		return .Foot_L, true
	case .Thigh_R:
		return .Calf_R, true
	case .Calf_R:
		return .Foot_R, true
	}
	return role, false
}

// A clothing armature may repeat part of the body hierarchy. Give its
// joints the same roles only where the entire bind chain back to a second
// pelvis agrees. Matching a name alone could steal a helper or a prop.
@(private = "file")
map_clothing_joints :: proc(bones: []Rig_Source_Bone, mapping: Bone_Mapping, role_of: []int) {
	hips := mapping.bones[.Hips]
	tolerance := rig_distance(bones[hips].position, bones[mapping.bones[.Head]].position) * .001
	same :: proc(a, b: Rig_Source_Bone, tolerance: f32) -> bool {
		return strings.equal_fold(a.name, b.name) && rig_distance_sq(a.position, b.position) <= tolerance * tolerance
	}
	duplicate := false
	for b, i in bones {
		if i != hips && same(b, bones[hips], tolerance) {
			duplicate = true
			break
		}
	}
	if !duplicate {
		return
	}
	for joint, role in mapping.bones {
		if joint < 0 {
			continue
		}
		for _, i in bones {
			if role_of[i] >= 0 {
				continue
			}
			a, b := joint, i
			for a >= 0 && b >= 0 && a != b && same(bones[a], bones[b], tolerance) {
				if a == hips {
					role_of[i] = int(role)
					break
				}
				a, b = bones[a].parent, bones[b].parent
			}
		}
	}
}

// A detached rig can put its pivot at the file origin. Match the part it
// actually carries to the nearest verified joint, not the pivot to a foot.
@(private = "file")
closest_source_role :: proc(center: [3]f32, mapping: ^Bone_Mapping, source: ^Rig_Source_Pose) -> Role {
	best := Role.Hips
	distance := rig_distance_sq(center, source.position[best])
	for b, role in mapping.bones {
		if b >= 0 {
			if d := rig_distance_sq(center, source.position[role]); d < distance {
				best, distance = role, d
			}
		}
	}
	return best
}

@(private = "file")
usable_paint :: #force_inline proc "contextless" (w: f32, joint, count: int) -> bool {
	return w > 0 && joint < count && rig_finite_f(w)
}

// Reads what a skinned import keeps: source is the pose the detection
// took from the file's own skeleton. False when there is nothing to keep.
rig_extras_prepare :: proc(character: ^Rig_Character, presets: []Preset, source: ^Rig_Source_Pose) -> bool {
	rig_extras_release(character)
	if source == nil || !character.has_existing_skin || len(character.existing_skin) != len(character.meshes) {
		return false
	}
	for rows, p in character.existing_skin {
		if len(rows) != 0 && len(rows) != len(character.meshes[p].vertices) {
			return false
		}
	}
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	mapping, _, ok := rig_source_mapping(character, presets)
	if !ok {
		return false
	}
	bones := character.existing_bones
	count := len(bones)
	role_of := make([]int, count, context.temp_allocator)
	slice.fill(role_of, -1)
	for b, role in mapping.bones {
		if b >= 0 {
			role_of[b] = int(role)
		}
	}
	map_clothing_joints(bones, mapping, role_of)
	// A bone above a mapped one is part of the body's own chain.
	above := make([]bool, count, context.temp_allocator)
	depth := make([]int, count, context.temp_allocator)
	attach := make([]int, count, context.temp_allocator)
	for _, i in bones {
		attach[i] = -1
		for j := bones[i].parent; j >= 0; j = bones[j].parent {
			depth[i] += 1
			if role_of[i] >= 0 {
				above[j] = true
			}
			if attach[i] < 0 && role_of[j] >= 0 {
				attach[i] = j
			}
		}
	}
	weight := make([]f64, count, context.temp_allocator)
	centers: [][3]f64
	vertices, bare := 0, 0
	for rows, p in character.existing_skin {
		points := character.meshes[p].vertices
		vertices += len(points)
		bare += len(points) - len(rows)
		for row, v in rows {
			painted := false
			for w, k in row.weights {
				if b := int(row.joints[k]); usable_paint(w, b, count) {
					weight[b] += f64(w)
					painted = true
					if role_of[b] < 0 && attach[b] < 0 {
						if centers == nil {
							centers = make([][3]f64, count, context.temp_allocator)
						}
						for value, axis in points[v] {
							centers[b][axis] += f64(w) * f64(value)
						}
					}
				}
			}
			bare += int(!painted)
		}
	}
	if bare == vertices {
		return false
	}
	candidate := make([]bool, count, context.temp_allocator)
	twist := make([]bool, count, context.temp_allocator)
	for b, i in bones {
		helper, twisting := helper_name(b.name)
		candidate[i] = role_of[i] < 0 && attach[i] >= 0 && !above[i] && !helper
		if twisting && role_of[i] < 0 && attach[i] >= 0 && attach[i] == b.parent {
			_, twist[i] = segment_end(Role(role_of[attach[i]]))
		}
	}
	order := make([]int, count, context.temp_allocator)
	at := 0
	for level := 0; at < count; level += 1 {
		for _, i in bones {
			if depth[i] == level {
				order[at] = i
				at += 1
			}
		}
	}
	// What a chain carries counts for the bones it hangs from.
	carried := make([]bool, count, context.temp_allocator)
	#reverse for i in order {
		if !candidate[i] {
			continue
		}
		if weight[i] > 1e-3 {
			carried[i] = true
		}
		if parent := bones[i].parent; carried[i] && parent >= 0 && candidate[parent] {
			carried[parent] = true
		}
	}
	// A lone bone on a limb's own axis is a twist helper under another name.
	chained := make([]bool, count, context.temp_allocator)
	for b, i in bones {
		if carried[i] && b.parent >= 0 {
			chained[b.parent] = true
		}
	}
	for b, i in bones {
		if !carried[i] || chained[i] || b.parent != attach[i] {
			continue
		}
		next, limb := segment_end(Role(role_of[b.parent]))
		if !limb {
			continue
		}
		from, to := bones[b.parent].position, bones[mapping.bones[next]].position
		if rig_distance(b.position, rig_closest_on_segment(b.position, from, to)) < rig_distance(from, to) * .05 {
			carried[i] = false
			twist[i] = true
		}
	}
	kept := 0
	for c in carried {
		kept += int(c)
	}
	x := new(Rig_Extras, runtime.heap_allocator())
	if virtual.arena_init_growing(&x.arena) != nil {
		free(x, runtime.heap_allocator())
		return false
	}
	context.allocator = virtual.arena_allocator(&x.arena)
	x.dense = character
	x.origin = source
	x.skinned = true
	x.bare = bare
	x.extra = make([]int, count)
	x.fold = make([]Role, count)
	x.twist = slice.clone(twist)
	x.bones = make([]Rig_Extra_Bone, kept)
	slice.fill(x.extra, -1)
	at = 0
	for i in order {
		switch {
		case role_of[i] >= 0:
			x.fold[i] = Role(role_of[i])
		case attach[i] >= 0:
			x.fold[i] = Role(role_of[attach[i]])
		case weight[i] > 0:
			center: [3]f32
			for value, axis in centers[i] {
				center[axis] = f32(value / weight[i])
			}
			x.fold[i] = closest_source_role(center, &mapping, source)
			x.unmapped += 1
		}
		if !carried[i] {
			continue
		}
		parent := -1
		for j := bones[i].parent; j >= 0 && role_of[j] < 0; j = bones[j].parent {
			if carried[j] {
				parent = x.extra[j]
				break
			}
		}
		x.extra[i] = at
		x.bones[at] = {strings.clone(bones[i].name), parent, x.fold[i], bones[i].position}
		at += 1
	}
	x.fingerprint = rig_character_fingerprint(character)
	sync.mutex_lock(&extras_mutex)
	defer sync.mutex_unlock(&extras_mutex)
	if extras == nil {
		extras = make([dynamic]^Rig_Extras, runtime.heap_allocator())
	}
	append(&extras, x)
	return true
}

// The character a fit for new weights sees, made on first use: nil when
// the extra bones carry nothing to leave out, or it could not be made.
rig_extras_fit :: proc(x: ^Rig_Extras) -> ^Rig_Character {
	sync.mutex_lock(&x.lock)
	defer sync.mutex_unlock(&x.lock)
	if x.tried || len(x.bones) == 0 {
		return x.fit
	}
	x.tried = true
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	context.allocator = virtual.arena_allocator(&x.arena)
	character := x.dense
	count := len(x.extra)
	meshes := len(character.meshes)
	x.to_fit = make([][]i32, meshes)
	x.whole = make([]bool, meshes)
	fit := new(Rig_Character)
	fit^ = character^
	fit.meshes = make([]Rig_Mesh_Part, meshes)
	fit.existing_skin = make(type_of(character.existing_skin), meshes)
	fit.expressions = nil
	fit.embedded_textures = nil
	for m, p in character.meshes {
		rows := character.existing_skin[p]
		fit.meshes[p] = {name = m.name, kind = m.kind, vertices = m.vertices, triangles = m.triangles}
		fit.existing_skin[p] = rows
		if len(rows) == 0 {
			continue
		}
		share := make([]f32, len(rows), context.temp_allocator)
		for row, v in rows {
			total: f32
			for w, k in row.weights {
				if b := int(row.joints[k]); usable_paint(w, b, count) {
					total += w
					if x.extra[b] >= 0 {
						share[v] += w
					}
				}
			}
			if total > 0 {
				share[v] /= total
			}
		}
		taken := 0
		faces := len(m.triangles) / 3
		for f in 0 ..< faces {
			taken += int(share[m.triangles[f * 3]] + share[m.triangles[f * 3 + 1]] + share[m.triangles[f * 3 + 2]] >= 1.5)
		}
		if taken == 0 {
			continue
		}
		if taken == faces {
			x.whole[p] = true
			fit.meshes[p].kind = .Accessory
			continue
		}
		index := make([]i32, len(m.vertices))
		slice.fill(index, -1)
		vertices := make([dynamic][3]f32, 0, len(m.vertices))
		skin := make([dynamic]type_of(rows[0]), 0, len(m.vertices))
		triangles := make([]i32, (faces - taken) * 3)
		corner := 0
		for f in 0 ..< faces {
			a, b, c := m.triangles[f * 3], m.triangles[f * 3 + 1], m.triangles[f * 3 + 2]
			if share[a] + share[b] + share[c] >= 1.5 {
				continue
			}
			for v in ([3]i32{a, b, c}) {
				if index[v] < 0 {
					index[v] = i32(len(vertices))
					append(&vertices, m.vertices[v])
					append(&skin, rows[v])
				}
				triangles[corner] = index[v]
				corner += 1
			}
		}
		x.to_fit[p] = index
		fit.meshes[p].vertices = vertices[:]
		fit.meshes[p].triangles = triangles
		fit.existing_skin[p] = skin[:]
	}
	source := new(Rig_Source_Pose)
	source^ = x.origin^
	if x.origin.head_share != nil && len(x.origin.head_share) == meshes {
		shares := make([][]f32, meshes)
		for original, p in x.origin.head_share {
			switch {
			case x.whole[p] || len(original) == 0:
			case x.to_fit[p] == nil:
				shares[p] = original
			case:
				shares[p] = make([]f32, len(fit.meshes[p].vertices))
				for to, v in x.to_fit[p] {
					if to >= 0 {
						shares[p][to] = original[v]
					}
				}
			}
		}
		source.head_share = shares
	}
	// A proxy splits a statue's base off into a mesh of its own, which
	// would leave to_fit a mesh behind. The original lost its base before.
	rig_proxy_prepare(fit)
	if len(fit.meshes) != meshes {
		rig_proxy_release(fit)
		return nil
	}
	rig_sections_register(fit)
	x.fit, x.source = fit, source
	return fit
}

@(private = "file")
role_name :: proc(role: Role) -> string {
	if role <= LAST_CORE_ROLE {
		return SOURCE_ROLES[role]
	}
	for roles, finger in FINGER_ROLES {
		for first, side in roles {
			if joint := int(role) - int(first); joint >= 0 && joint < 3 {
				return fmt.tprintf("%s%d.%s", RIG_FINGERS[finger], joint + 1, side == 0 ? "L" : "R")
			}
		}
	}
	return "Pelvis"
}

// The profile bone that plays a role, and the one that holds its skin in
// a generated rig: the role's own, the helper at its joint when the
// profile skins the limb with helpers, or the nearest deforming bone above.
@(private = "file")
role_bone :: proc(rig: ^Rig_Generated, role: Role) -> (bone, deforming: int) {
	bone = rig_bone_index(rig, role_name(role))
	if bone < 0 && role > LAST_CORE_ROLE {
		left := false
		for roles in FINGER_ROLES {
			left ||= role >= roles[0] && int(role) < int(roles[0]) + 3
		}
		bone = rig_bone_index(rig, left ? "Hand.L" : "Hand.R")
	}
	if bone < 0 {
		bone = max(rig_bone_index(rig, "Pelvis"), 0)
	}
	if rig.bones[bone].deform {
		return bone, bone
	}
	for b, i in rig.bones {
		if b.parent == bone && b.deform && rig_distance(b.position, rig.bones[bone].position) < 1e-3 {
			return bone, i
		}
	}
	for i := rig.bones[bone].parent; i >= 0; i = rig.bones[i].parent {
		if rig.bones[i].deform {
			return bone, i
		}
	}
	return bone, bone
}

@(private = "file")
Blend :: struct {
	rows:  [16]Rig_Influence,
	count: int,
}

@(private = "file")
blend_add :: proc "contextless" (b: ^Blend, bone: int, weight: f32) {
	if !(weight > 0) {
		return
	}
	for &row in b.rows[:b.count] {
		if int(row.bone) == bone {
			row.weight += weight
			return
		}
	}
	if b.count < len(b.rows) {
		b.rows[b.count] = {i32(bone), weight}
		b.count += 1
	}
}

// Importers propagate paint over connected triangles. Fit the remaining
// islands locally, without letting them change a single painted row.
@(private = "file")
Skin_Segment :: struct {
	bone:       int,
	start, end: [3]f32,
}

@(private = "file")
skin_segments :: proc(rig: ^Rig_Generated, targets: ^[Role]int, base: int) -> []Skin_Segment {
	// Use the same skin owners as the painted rows. A reference can mark
	// those joints as controls and deform its stock mesh with helpers.
	owner := make([]bool, base, context.temp_allocator)
	for i in targets^ {
		owner[i] = true
	}
	ends := rig_geometry_segment_ends(rig, context.temp_allocator)
	segments := make([dynamic]Skin_Segment, 0, len(rig.bones), context.temp_allocator)
	for b, i in rig.bones {
		if i >= base || owner[i] {
			append(&segments, Skin_Segment{i, b.position, ends[i]})
		}
	}
	return segments[:]
}

@(private = "file")
closest_skin_bone :: proc "contextless" (segments: []Skin_Segment, point: [3]f32) -> int {
	best := segments[0]
	distance := rig_distance_sq(point, rig_closest_on_segment(point, best.start, best.end))
	for s in segments[1:] {
		d := rig_distance_sq(point, rig_closest_on_segment(point, s.start, s.end))
		// At a shared endpoint, prefer the joint that starts there.
		if d < distance || d == distance && rig_distance_sq(point, s.start) < rig_distance_sq(point, best.start) {
			best, distance = s, d
		}
	}
	return best.bone
}

// A rig of the profile's bones made whole for the character.
//
// With no weights (a skeleton just created), the file's own skin is carried
// onto it: each joint's weight to the bone that plays its role, a limb's
// twist helper to the profile's. With the weights of a fit of
// rig_extras_fit, those stay wherever the fit ran.
//
// Either way the extra bones are appended with the weights their file gave
// them, unless drop leaves them out: what they carried then follows the
// profile bone each chain hung from. The result is in the context
// allocator and shares rig's rows.
rig_extras_finish :: proc(x: ^Rig_Extras, rig: ^Rig_Generated, drop := false) -> ^Rig_Generated {
	character := x.dense
	authored := rig.weights == nil
	out := new(Rig_Generated)
	out^ = rig^
	out.extra_bones, out.extras_dropped, out.authored = len(x.bones), drop, authored
	base := len(rig.bones)
	out.bones = make([]Rig_Bone, base + (drop ? 0 : len(x.bones)))
	copy(out.bones, rig.bones)
	parents, targets, twists: [Role]int
	for role in Role {
		parents[role], targets[role] = role_bone(rig, role)
		if authored {
			// The artist's joint, not the helper the stock skin uses.
			targets[role] = parents[role]
		}
		twists[role] = targets[role]
		if _, limb := segment_end(role); limb {
			far: f32
			for b, i in rig.bones {
				if d := rig_distance(b.position, rig.bones[parents[role]].position); b.parent == parents[role] && d > far && strings.contains(strings.to_lower(b.name, context.temp_allocator), "twist") && (authored || b.deform) {
					twists[role], far = i, d
				}
			}
		}
	}
	if !drop {
		names := make(map[string]bool, len(out.bones), context.temp_allocator)
		for b in rig.bones {
			names[strings.to_lower(b.name, context.temp_allocator)] = true
		}
		for e, i in x.bones {
			name := e.name
			for (strings.to_lower(name, context.temp_allocator) in names) {
				name = strings.concatenate({name, "_extra"}, context.temp_allocator)
			}
			names[strings.to_lower(name, context.temp_allocator)] = true
			out.bones[base + i] = {
				role     = strings.concatenate({RIG_EXTRA_PREFIX, name}),
				name     = strings.clone(name),
				parent   = e.parent >= 0 ? base + e.parent : parents[e.attach],
				position = e.position,
				rotation = 1,
				deform   = true,
			}
		}
		// Aim each along its chain, as the profile's own bones do.
		aimed := make([]bool, len(x.bones), context.temp_allocator)
		for e in x.bones {
			if e.parent >= 0 && !aimed[e.parent] && rig_distance(e.position, x.bones[e.parent].position) > 1e-4 {
				out.bones[base + e.parent].rotation = rig_skeleton_frame(e.position - x.bones[e.parent].position, .X, 0)
				aimed[e.parent] = true
			}
		}
		for e, i in x.bones {
			if from := out.bones[out.bones[base + i].parent]; !aimed[i] && rig_distance(e.position, from.position) > 1e-4 {
				out.bones[base + i].rotation = e.parent >= 0 ? from.rotation : rig_skeleton_frame(e.position - from.position, .X, 0)
			}
		}
	}
	// Snapshot before carrying paint can turn more joints into deformers.
	segments: []Skin_Segment
	if x.bare > 0 {
		segments = skin_segments(out, &targets, base)
	}
	maximum := max(rig.profile.maximum_influences, 1)
	out.weights = make(Rig_Weights, len(character.meshes))
	for mesh, p in character.meshes {
		skin := character.existing_skin[p]
		to_fit: []i32
		whole := false
		if !authored && x.fit != nil {
			to_fit, whole = x.to_fit[p], x.whole[p]
		}
		rows := make([][]Rig_Influence, len(mesh.vertices))
		block: []Rig_Influence
		for _, v in mesh.vertices {
			generated: []Rig_Influence
			if !authored && !whole {
				if to := to_fit != nil ? int(to_fit[v]) : v; to >= 0 {
					generated = rig.weights[p][to]
				}
			}
			// The file's own weights: on extra bones, and folded onto the
			// profile for everything else.
			kept, folded: Blend
			share, total: f32
			if len(skin) > 0 {
				for w, k in skin[v].weights {
					b := int(skin[v].joints[k])
					if !usable_paint(w, b, len(x.extra)) {
						continue
					}
					total += w
					switch e := x.extra[b]; {
					case e < 0:
						blend_add(&folded, x.twist[b] ? twists[x.fold[b]] : targets[x.fold[b]], w)
					case drop:
						blend_add(&folded, targets[x.bones[e].attach], w)
					case:
						blend_add(&kept, base + e, w)
						share += w
					}
				}
			}
			if total > 0 {
				share /= total
			}
			if generated != nil && share <= 1e-4 {
				rows[v] = generated
				continue
			}
			if block == nil {
				block = make([]Rig_Influence, len(mesh.vertices) * maximum)
			}
			mixed: Blend
			if generated != nil {
				for g in generated {
					blend_add(&mixed, int(g.bone), g.weight * (1 - share))
				}
			} else if folded.count > 0 {
				for f in folded.rows[:folded.count] {
					blend_add(&mixed, int(f.bone), f.weight / total)
				}
			} else if share <= 1e-4 {
				blend_add(&mixed, closest_skin_bone(segments, mesh.vertices[v]), 1)
			}
			for k in kept.rows[:kept.count] {
				blend_add(&mixed, int(k.bone), k.weight / total)
			}
			result := mixed.rows[:mixed.count]
			slice.sort_by(result, proc(a, b: Rig_Influence) -> bool {return a.weight > b.weight})
			result = result[:min(len(result), maximum)]
			sum: f32
			for r in result {
				sum += r.weight
			}
			row := block[v * maximum:][:len(result)]
			for r, i in result {
				row[i] = {r.bone, r.weight / sum}
				// The stock skin leaves some joints to their helpers. The
				// artist's did not.
				out.bones[r.bone].deform = true
			}
			rows[v] = row
		}
		out.weights[p] = rows
	}
	if authored {
		out.report = {authored = true}
		if x.bare > 0 || x.unmapped > 0 {
			add_issue(&out.report, "source-skin-recovery", fmt.aprintf("Kept the file's skin weights. Review the attachments fitted by proximity before export (unweighted vertices: %d, bones without a mapped ancestor: %d).", x.bare, x.unmapped), false)
		} else {
			add_issue(&out.report, "source-skin", "Used the file's own skin weights, carried onto the reference skeleton joint for joint.", false)
		}
	}
	if len(x.bones) == 0 {
		return out
	}
	roots := make([dynamic]string, 0, 8, context.temp_allocator)
	more := 0
	for e in x.bones {
		if e.parent >= 0 {
			continue
		}
		if len(roots) < 6 {
			append(&roots, e.name)
		} else {
			more += 1
		}
	}
	list := strings.join(roots[:], ", ", context.temp_allocator)
	if more > 0 {
		list = fmt.tprintf("%s and %d more", list, more)
	}
	if drop {
		add_issue(&out.report, "extra-bones", fmt.aprintf("Left out the file's %d extra bones (%s). What they moved follows the bone they hung from.", len(x.bones), list), false)
	} else {
		add_issue(&out.report, "extra-bones", fmt.aprintf("Kept %d bones the reference skeleton has no equivalent for, with their own skin: %s.", len(x.bones), list), false)
	}
	return out
}
