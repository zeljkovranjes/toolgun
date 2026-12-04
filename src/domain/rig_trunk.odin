// The trunk's surface separated from the limbs at their measured cross
// sections, and each limb's share of a point (TrunkRegion).
package domain

import "core:c/libc"
import "base:runtime"
import "core:math"
import "core:slice"
import "core:strings"
import "core:sync"

// A limb attachment (TrunkRegion.Attachment).
Rig_Trunk_Attachment :: struct {
	joint:          [3]f32,
	origin:         [3]f32,
	axis:           [3]f32,
	radius:         f32,
	direction:      f32,
	moving:         []bool,
	center_x:       f32,
	side:           f32,
	pelvis_anchors: ^map[[3]f32]bool,
	// The measured arm boundary, replacing the envelope.
	socket:         Maybe(Rig_Arm_Socket),
	// The bone inheriting what this attachment gives up, -1 for the axial
	// skeleton.
	receiver:       int,
	// The socket bounding a clavicle's envelope.
	girdle:         Maybe(Rig_Arm_Socket),
	// The measured leg boundary.
	hip:            Maybe(Rig_Leg_Socket),
}

Rig_Trunk_Region :: struct {
	vertices:    [][]bool,
	attachments: []Rig_Trunk_Attachment,
	axial:       []bool,
	bottom:      f32,
	lower:       f32,
	top:         f32,
	height:      f32,
}

// Attachment.Support: how much of a point the limb may take.
rig_trunk_attachment_support :: proc(a: ^Rig_Trunk_Attachment, point: [3]f32) -> f32 {
	if socket, ok := &a.socket.?; ok {
		return rig_arm_socket_support(socket, point)
	}
	if hip, ok := &a.hip.?; ok {
		return point in a.pelvis_anchors ? 0 : rig_leg_socket_support(hip, point)
	}
	if girdle, ok := &a.girdle.?; ok {
		return min(trunk_envelope(a, point), rig_arm_socket_girdle(girdle, point))
	}
	return trunk_envelope(a, point)
}

@(private = "file")
trunk_envelope :: proc(a: ^Rig_Trunk_Attachment, point: [3]f32) -> f32 {
	delta := point - a.joint
	along := rig_dot(delta, a.axis)
	if a.direction < 0 {
		return point in a.pelvis_anchors ? 0 : rig_smooth(along / a.radius)
	}
	support := rig_smooth((a.direction * (delta.y - max(along, 0) * a.axis.y) + a.radius * 1.5) / a.radius)
	if a.side != 0 {
		socket := abs(a.joint.x - a.center_x)
		span := min(a.radius, socket * 0.5)
		if span > 0 {
			support = min(support, rig_smooth((a.side * (point.x - a.center_x) - socket + span) / span))
		}
	}
	if a.side != 0 {
		support = min(support, rig_smooth(along / a.radius + 0.5))
	}
	return support
}

@(private = "file")
Limb :: struct {
	start, end, root: string,
	direction:        f32,
}

// TrunkRegion's constructor. The repairs ask for the region of the same
// skeleton many times, so each is measured once per character and skeleton
// (the bones' roles, parents, positions and deform flags) and shared,
// read-only, until rig_trunk_release.
rig_trunk_region_make :: proc(character: ^Rig_Character, rig: ^Rig_Generated) -> ^Rig_Trunk_Region {
	sync.mutex_lock(&trunk_mutex)
	defer sync.mutex_unlock(&trunk_mutex)
	context.allocator = runtime.heap_allocator()
	for entry, i in trunk_entries {
		if entry.character == character && entry.fingerprint == rig_character_fingerprint(character) && same_skeleton(entry.bones, rig.bones) {
			// Most recently used last.
			ordered_remove(&trunk_entries, i)
			append(&trunk_entries, entry)
			return entry.region
		}
	}
	entry := new(Trunk_Entry)
	entry.character = character
	entry.fingerprint = rig_character_fingerprint(character)
	arena := runtime.arena_allocator(&entry.arena)
	entry.bones = slice.clone(rig.bones, arena)
	for &b in entry.bones {
		b.role = strings.clone(b.role, arena)
		b.name = ""
	}
	entry.region = trunk_region_build(character, rig, arena)
	kept := 0
	for e in trunk_entries {
		if e.character == character {
			kept += 1
		}
	}
	// The oldest of a character's regions go beyond a few skeletons.
	for i := 0; kept >= TRUNK_REGIONS_KEPT && i < len(trunk_entries); {
		if e := trunk_entries[i]; e.character == character {
			trunk_entry_destroy(e)
			ordered_remove(&trunk_entries, i)
			kept -= 1
		} else {
			i += 1
		}
	}
	append(&trunk_entries, entry)
	return entry.region
}

// Frees the regions rig_trunk_region_make kept for a character; call before
// the character is freed or changed.
rig_trunk_release :: proc(character: ^Rig_Character) {
	sync.mutex_lock(&trunk_mutex)
	defer sync.mutex_unlock(&trunk_mutex)
	context.allocator = runtime.heap_allocator()
	for i := len(trunk_entries) - 1; i >= 0; i -= 1 {
		if e := trunk_entries[i]; e.character == character {
			trunk_entry_destroy(e)
			ordered_remove(&trunk_entries, i)
		}
	}
}

@(private = "file")
TRUNK_REGIONS_KEPT :: 8

@(private = "file")
Trunk_Entry :: struct {
	character:   ^Rig_Character,
	fingerprint: u64,
	bones:       []Rig_Bone,
	arena:       runtime.Arena,
	region:      ^Rig_Trunk_Region,
}

@(private = "file")
trunk_mutex: sync.Mutex
@(private = "file")
trunk_entries: [dynamic]^Trunk_Entry

@(private = "file")
trunk_entry_destroy :: proc(e: ^Trunk_Entry) {
	runtime.arena_destroy(&e.arena)
	free(e, runtime.heap_allocator())
}

@(private = "file")
same_skeleton :: proc(a, b: []Rig_Bone) -> bool {
	if len(a) != len(b) {
		return false
	}
	for x, i in a {
		y := b[i]
		if x.position != y.position || x.parent != y.parent || x.deform != y.deform || x.role != y.role {
			return false
		}
	}
	return true
}

@(private = "file")
trunk_region_build :: proc(character: ^Rig_Character, rig: ^Rig_Generated, allocator: runtime.Allocator) -> ^Rig_Trunk_Region {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	context.allocator = allocator
	t := new(Rig_Trunk_Region)
	t.height = rig_character_anatomical_height(character)
	height := t.height
	bone :: proc(rig: ^Rig_Generated, role: string) -> (^Rig_Bone, bool) {
		i := rig_bone_index(rig, role)
		return i >= 0 ? &rig.bones[i] : nil, i >= 0
	}
	pelvis_bone, has_pelvis := bone(rig, "Pelvis")
	t.bottom = has_pelvis ? pelvis_bone.position.y : 0
	if b, ok := bone(rig, "SpineLower"); ok {
		t.lower = b.position.y
	} else {
		t.lower = t.bottom
	}
	if b, ok := bone(rig, "Neck"); ok {
		t.top = b.position.y
	} else {
		t.top = t.bottom
	}
	t.axial = make([]bool, len(rig.bones))
	any_axial := false
	for b, i in rig.bones {
		switch b.role {
		case "Pelvis", "SpineLower", "SpineMid", "SpineUpper", "Chest":
			t.axial[i] = b.deform
		}
		any_axial ||= t.axial[i]
	}
	t.vertices = make([][]bool, len(character.meshes))
	for m, p in character.meshes {
		t.vertices[p] = make([]bool, len(m.vertices))
	}
	if t.top <= t.lower || t.lower <= t.bottom || !any_axial {
		return t
	}
	mesh := rig_merge(character.meshes, context.temp_allocator)
	graph := rig_merged_neighbors(character, height * 1e-5)
	removed := make([]bool, len(graph.items), context.temp_allocator)
	anchors := new(map[[3]f32]bool)
	anchors^ = make(map[[3]f32]bool, 64)
	left, has_left := bone(rig, "UpperLeg.L")
	right, has_right := bone(rig, "UpperLeg.R")
	if has_left && has_right {
		hip_y := (left.position.y + right.position.y) * 0.5
		center := pelvis_bone.position.x
		width := abs(left.position.x - right.position.x) * 0.1
		for v in 0 ..< rig_adjacency_count(graph) {
			point := mesh.vertices[v]
			if point.y > hip_y || abs(point.x - center) > width {
				continue
			}
			for n in rig_neighbors_of(graph, v) {
				if mesh.vertices[n].y >= t.lower && abs(mesh.vertices[n].x - center) <= width {
					anchors[point] = true
					break
				}
			}
		}
	}
	// Body and clothing as one surface.
	surface := new(Rig_Character, context.temp_allocator)
	parts := make([dynamic]Rig_Mesh_Part, 0, len(character.meshes), context.temp_allocator)
	for m in character.meshes {
		if m.kind == .Body || m.kind == .Clothing {
			part := m
			part.kind = .Body
			append(&parts, part)
		}
	}
	surface.meshes = parts[:]
	rig_sections_register(surface)
	defer rig_sections_release(surface)
	arm_sockets: [Rig_Side]Maybe(Rig_Arm_Socket)
	{
		chest_x: f32 = 0
		if b, ok := bone(rig, "Chest"); ok {
			chest_x = b.position.x
		}
		arm :: proc(rig: ^Rig_Generated, surface: ^Rig_Character, side: Rig_Side, chest_x, height: f32, allocator := context.allocator) -> Maybe(Rig_Arm_Socket) {
			a := rig_bone_index(rig, side == .L ? "UpperArm.L" : "UpperArm.R")
			b := rig_bone_index(rig, side == .L ? "LowerArm.L" : "LowerArm.R")
			if a < 0 || b < 0 || rig_distance(rig.bones[a].position, rig.bones[b].position) < height * 0.005 {
				return nil
			}
			return rig_arm_socket_measure(surface.meshes, rig.bones[a].position, rig.bones[b].position, chest_x, height, allocator)
		}
		elbow :: proc(rig: ^Rig_Generated, role: string) -> [3]f32 {
			i := rig_bone_index(rig, role)
			return i >= 0 ? rig.bones[i].position : {}
		}
		arm_sockets[.L], arm_sockets[.R] = rig_arm_socket_level(arm(rig, surface, .L, chest_x, height), arm(rig, surface, .R, chest_x, height), elbow(rig, "LowerArm.L"), elbow(rig, "LowerArm.R"), height)
	}
	attachments := make([dynamic]Rig_Trunk_Attachment, 0, 8)
	limbs := [5]Limb {
		{"UpperArm.L", "LowerArm.L", "Clavicle.L", 1},
		{"UpperArm.R", "LowerArm.R", "Clavicle.R", 1},
		{"UpperLeg.L", "LowerLeg.L", "UpperLeg.L", -1},
		{"UpperLeg.R", "LowerLeg.R", "UpperLeg.R", -1},
		{"Neck", "Head", "Neck", 1},
	}
	for limb in limbs {
		a, has_a := bone(rig, limb.start)
		b, has_b := bone(rig, limb.end)
		if !has_a || !has_b || rig_distance(a.position, b.position) < height * 0.005 {
			continue
		}
		axis := rig_normalize(b.position - a.position)
		origin: [3]f32
		sections := make([dynamic]Rig_Section, 0, 4, context.temp_allocator)
		fractions := limb.start == "Neck" ? []f32{0.3} : []f32{0.3, 0.4, 0.5, 0.6, 0.7, 0.8}
		for fraction in fractions {
			origin = rig_lerp(a.position, b.position, fraction)
			clear(&sections)
			for s in rig_mesh_sections_cut(surface, origin, axis, height * 0.15, height * 1e-5, context.temp_allocator) {
				if s.radius > height * 0.002 && s.radius < height * 0.1 && rig_distance(s.center, origin) < s.radius * 0.6 {
					append(&sections, s)
				}
			}
			if len(sections) > 0 {
				break
			}
		}
		center_x: f32 = 0
		if c, ok := bone(rig, limb.direction < 0 ? "Pelvis" : "Chest"); ok {
			center_x = c.position.x
		}
		socket: Maybe(Rig_Arm_Socket)
		limb_side, is_arm := Rig_Side.L, false
		if limb.start == "UpperArm.L" || limb.start == "UpperArm.R" {
			limb_side = limb.start == "UpperArm.L" ? .L : .R
			is_arm = true
			socket = arm_sockets[limb_side]
			if s, ok := &socket.?; ok {
				if hand, has_hand := bone(rig, limb_side == .L ? "Hand.L" : "Hand.R"); has_hand {
					s.wrist = hand.position
				}
			}
		}
		if len(sections) == 0 {
			if s, ok := socket.?; ok {
				origin = s.center + s.axis * s.radius
				append(&sections, Rig_Section{origin, math.PI * s.radius * s.radius, s.radius * 1.3, s.radius})
			}
		}
		if len(sections) == 0 {
			continue
		}
		section := sections[0]
		for s in sections {
			if rig_distance(s.center, origin) < rig_distance(section.center, origin) {
				section = s
			}
		}
		radius := math.NEG_INF_F32
		for s in sections {
			if rig_distance(s.center, section.center) < section.radius * 0.5 {
				radius = max(radius, s.radius)
			}
		}
		if s, ok := &socket.?; ok {
			s.girth = radius
		}
		moving := make([]bool, len(rig.bones))
		for bone_item, i in rig.bones {
			moving[i] = bone_item.role == limb.root || bone_item.role == limb.start || bone_item.parent >= 0 && moving[bone_item.parent]
		}
		side: f32 = 0
		if limb.start != "Neck" {
			d := a.position.x - center_x
			side = d > 0 ? 1 : d < 0 ? -1 : 0
		}
		if s, ok := socket.?; ok {
			arm := make([]bool, len(moving))
			for bone_item, i in rig.bones {
				arm[i] = bone_item.role == limb.start || bone_item.parent >= 0 && arm[bone_item.parent]
			}
			girdle := -1
			for bone_item, i in rig.bones {
				if bone_item.role == limb.root && bone_item.deform {
					girdle = i
					break
				}
			}
			if girdle >= 0 && arm[girdle] {
				girdle = -1
			}
			append(&attachments, Rig_Trunk_Attachment{joint = a.position, origin = origin, axis = axis, radius = radius, direction = limb.direction, moving = arm, center_x = center_x, side = side, pelvis_anchors = anchors, socket = s, receiver = girdle})
			rest := make([]bool, len(moving))
			for value, i in moving {
				rest[i] = value && !arm[i]
			}
			moving = rest
		}
		_ = is_arm
		hip: Maybe(Rig_Leg_Socket)
		if limb.start == "UpperLeg.L" || limb.start == "UpperLeg.R" {
			other_role := limb.end == "LowerLeg.L" ? "LowerLeg.R" : "LowerLeg.L"
			if other, ok := bone(rig, other_role); ok {
				hip = rig_leg_socket_measure(surface.meshes, a.position, b.position, other.position, center_x, height)
				if _, measured := hip.?; !measured {
					hip = rig_leg_socket_from_sections(surface, a.position, b.position, other.position, center_x, height)
				}
			}
		}
		any_moving := false
		for m in moving {
			any_moving ||= m
		}
		if any_moving {
			joint := a.position
			if s, ok := socket.?; ok {
				joint = s.center
			}
			append(&attachments, Rig_Trunk_Attachment{joint = joint, origin = origin, axis = axis, radius = radius, direction = limb.direction, moving = moving, center_x = center_x, side = side, pelvis_anchors = anchors, receiver = -1, girdle = socket, hip = hip})
		}
		for v in 0 ..< rig_adjacency_count(graph) {
			for k in graph.offsets[v] ..< graph.offsets[v + 1] {
				if removed[k] {
					continue
				}
				n := graph.items[k]
				x := rig_dot(mesh.vertices[v] - origin, axis)
				y := rig_dot(mesh.vertices[n] - origin, axis)
				if x * y >= 0 {
					continue
				}
				point := rig_lerp(mesh.vertices[v], mesh.vertices[n], x / (x - y))
				if rig_distance(point, section.center) <= radius + height * 1e-4 {
					removed[k] = true
				}
			}
		}
	}
	t.attachments = attachments[:]
	if len(t.attachments) == 0 {
		return t
	}
	// Components of what remains.
	count := rig_adjacency_count(graph)
	components := make([]i32, count, context.temp_allocator)
	slice.fill(components, -1)
	queue := make([dynamic]i32, 0, 1024, context.temp_allocator)
	component_count: i32 = 0
	for i in 0 ..< count {
		if components[i] >= 0 {
			continue
		}
		clear(&queue)
		append(&queue, i32(i))
		components[i] = component_count
		for head := 0; head < len(queue); head += 1 {
			v := queue[head]
			for k in graph.offsets[v] ..< graph.offsets[v + 1] {
				n := graph.items[k]
				if !removed[k] && components[n] < 0 {
					components[n] = component_count
					append(&queue, n)
				}
			}
		}
		component_count += 1
	}
	trunk := make([]bool, component_count, context.temp_allocator)
	ends := rig_geometry_segment_ends(rig, context.temp_allocator)
	near_axis :: proc(point: [3]f32, rig: ^Rig_Generated, ends: [][3]f32, axial: []bool) -> bool {
		axial_d, other := math.INF_F32, math.INF_F32
		for b in 0 ..< len(rig.bones) {
			if !rig.bones[b].deform {
				continue
			}
			distance := rig_distance_sq(point, rig_closest_on_segment(point, rig.bones[b].position, ends[b]))
			if axial[b] {
				axial_d = min(axial_d, distance)
			} else {
				other = min(other, distance)
			}
		}
		return axial_d < other * 0.5
	}
	minimum := make([][3]f32, component_count, context.temp_allocator)
	maximum := make([][3]f32, component_count, context.temp_allocator)
	for c in 0 ..< int(component_count) {
		minimum[c] = {math.INF_F32, math.INF_F32, math.INF_F32}
		maximum[c] = -minimum[c]
	}
	for point, v in mesh.vertices {
		c := components[v]
		minimum[c] = rig_vmin(minimum[c], point)
		maximum[c] = rig_vmax(maximum[c], point)
		if point.y <= t.top && !trunk[c] && near_axis(point, rig, ends, t.axial) {
			trunk[c] = true
		}
	}
	for c in 0 ..< int(component_count) {
		if !trunk[c] {
			center := (minimum[c] + maximum[c]) * 0.5
			if center.y <= t.top && near_axis(center, rig, ends, t.axial) {
				trunk[c] = true
			}
		}
	}
	offset := 0
	for m, p in character.meshes {
		if m.kind == .Body || m.kind == .Clothing {
			for v in 0 ..< len(t.vertices[p]) {
				t.vertices[p][v] = trunk[components[offset + v]] && mesh.vertices[offset + v].y <= t.top
			}
		}
		offset += len(m.vertices)
	}
	return t
}

// TrunkRegion.Share: a limb's share of a point, -1 where it says nothing.
@(private = "file")
trunk_share :: proc(limit: ^Rig_Trunk_Attachment, point: [3]f32, trunk: bool) -> f32 {
	_, has_socket := limit.socket.?
	_, has_girdle := limit.girdle.?
	_, has_hip := limit.hip.?
	if !trunk && !has_socket && !has_girdle && !has_hip {
		return -1
	}
	if socket, ok := &limit.socket.?; ok {
		return rig_arm_socket_support(socket, point, !trunk)
	}
	if trunk {
		return rig_trunk_attachment_support(limit, point)
	}
	if girdle, ok := &limit.girdle.?; ok {
		return rig_arm_socket_girdle(girdle, point)
	}
	hip := &limit.hip.?
	return rig_leg_socket_inner(hip, point)
}

// TrunkRegion.Constrain: each bone's claim on a point scaled by the limb
// boundaries.
rig_trunk_region_constrain :: proc(t: ^Rig_Trunk_Region, point: [3]f32, trunk: bool, claim: []f32) {
	slice.fill(claim, 1)
	for &limit in t.attachments {
		share := trunk_share(&limit, point, trunk)
		if share < 0 {
			continue
		}
		support := max(share, 1e-4)
		if support < 1 {
			for b in 0 ..< len(claim) {
				if limit.moving[b] {
					claim[b] *= support
				}
			}
		}
		beyond: f32 = 0
		if socket, ok := &limit.socket.?; ok {
			beyond = rig_arm_socket_beyond(socket, point)
		} else if hip, has_hip := &limit.hip.?; has_hip {
			beyond = rig_leg_socket_beyond(hip, point)
		}
		beyond = min(beyond, support)
		if beyond > 0 {
			for b in 0 ..< len(claim) {
				if t.axial[b] {
					claim[b] *= max(1 - beyond, 1e-4)
				}
			}
		}
	}
}

// TrunkRegion.Cap: each limb held to its share of a normalized row; what it
// gives up goes to its receiver, the axial bones on the trunk, or the
// remaining bones on a limb.
rig_trunk_region_cap :: proc(t: ^Rig_Trunk_Region, point: [3]f32, trunk: bool, weights: []f32, bones: []Rig_Bone, ends: [][3]f32) {
	gain_buffer: [256]f32
	gain := len(weights) <= len(gain_buffer) ? gain_buffer[:len(weights)] : make([]f32, len(weights), context.temp_allocator)
	for &limit in t.attachments {
		share := trunk_share(&limit, point, trunk)
		if share < 0 || share >= 1 {
			continue
		}
		held: f32 = 0
		for b in 0 ..< len(weights) {
			if limit.moving[b] {
				held += weights[b]
			}
		}
		if held <= share + 1e-6 {
			continue
		}
		factor := share / held
		removed := held - share
		for b in 0 ..< len(weights) {
			if limit.moving[b] {
				weights[b] *= factor
			}
		}
		if limit.receiver >= 0 {
			weights[limit.receiver] += removed
			continue
		}
		receives :: #force_inline proc(t: ^Rig_Trunk_Region, limit: ^Rig_Trunk_Attachment, bones: []Rig_Bone, b: int, trunk: bool) -> bool {
			return bones[b].deform && !limit.moving[b] && (!trunk || t.axial[b])
		}
		nearest := -1
		best := math.INF_F32
		for b in 0 ..< len(weights) {
			gain[b] = receives(t, &limit, bones, b, trunk) ? rig_distance(point, rig_closest_on_segment(point, bones[b].position, ends[b])) : math.INF_F32
			if gain[b] < best {
				best = gain[b]
				nearest = b
			}
		}
		if nearest < 0 {
			for b in 0 ..< len(weights) {
				if limit.moving[b] {
					weights[b] /= factor
				}
			}
			continue
		}
		total: f32 = 0
		for b in 0 ..< len(weights) {
			if receives(t, &limit, bones, b, trunk) {
				gain[b] = trunk ? libc.exp(-(gain[b] - best) / (t.height * 0.03)) : weights[b]
				total += gain[b]
			}
		}
		if total <= 1e-6 {
			slice.fill(gain, 0)
			gain[nearest] = 1
			total = 1
		}
		for b in 0 ..< len(weights) {
			if receives(t, &limit, bones, b, trunk) {
				weights[b] += removed * gain[b] / total
			}
		}
	}
}

// TrunkRegion.Blend.
rig_trunk_region_blend :: proc(t: ^Rig_Trunk_Region, point: [3]f32) -> f32 {
	value := rig_smooth((point.y - t.bottom) / (t.lower - t.bottom)) * rig_smooth((t.top - point.y) / (t.height * 0.025))
	for limit in t.attachments {
		if limit.receiver < 0 {
			value *= 1 - rig_smooth((rig_dot(point - limit.origin, limit.axis) / limit.radius + 1) / 1.5)
		}
	}
	return value
}

// TrunkRegion.HasBleeding: a limb weighting trunk surface it has no support on.
rig_trunk_region_has_bleeding :: proc(t: ^Rig_Trunk_Region, character: ^Rig_Character, rig: ^Rig_Generated) -> bool {
	for part, p in t.vertices {
		for inside, v in part {
			if !inside {
				continue
			}
			for &limit in t.attachments {
				if rig_trunk_attachment_support(&limit, character.meshes[p].vertices[v]) == 0 {
					for w in rig.weights[p][v] {
						if limit.moving[w.bone] && w.weight > 1e-6 {
							return true
						}
					}
				}
			}
		}
	}
	return false
}

// TrunkRegion.Allows: a limb's share of a trunk vertex within its support.
rig_trunk_region_allows :: proc(t: ^Rig_Trunk_Region, part, vertex: int, point: [3]f32, weights: []Rig_Influence) -> bool {
	if !t.vertices[part][vertex] {
		return true
	}
	for &a in t.attachments {
		share: f32 = 0
		for w in weights {
			if a.moving[w.bone] {
				share += w.weight
			}
		}
		if share <= 1e-6 {
			continue
		}
		support := rig_trunk_attachment_support(&a, point)
		if support <= 0 || share > support + 0.05 {
			return false
		}
	}
	return true
}
