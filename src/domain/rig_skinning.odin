// Envelope skinning (Skinning): region-constrained geodesic envelopes seed a
// screened graph diffusion over the merged surface. Also the weight clean-up
// every solver shares (Cleanup, Limit), detached digits (SkinRegions),
// outward normals of closed shells (SkinningNormals), each bone's reach
// (SkinningLocality) and parts that ride on others (SurfaceHugging).
//
// The port keeps the library's arithmetic per vertex and bone, and runs it
// on every core: distances per vertex, geodesics and diffusion per bone. A
// bone's diffusion only visits the vertices its seeds can reach within the
// iteration count; elsewhere its field is exactly zero, as in the library.
package domain

import "core:c/libc"
import "base:runtime"
import "core:math"
import "core:slice"
import "core:strings"

// Skinning.Normalize: drops influences under a thousandth of the total and
// rescales the rest to one.
@(private = "file")
normalize_influences :: proc(valid: []Rig_Influence, allocator := context.allocator) -> []Rig_Influence {
	if len(valid) == 0 {
		return nil
	}
	sum64: f64 = 0
	for i in valid {
		sum64 += f64(i.weight)
	}
	sum := f32(sum64)
	retained: f64 = 0
	count := 0
	for i in valid {
		if i.weight / sum >= 0.001 {
			retained += f64(i.weight)
			count += 1
		}
	}
	result := make([]Rig_Influence, count, allocator)
	divisor := f32(retained)
	k := 0
	for i in valid {
		if i.weight / sum >= 0.001 {
			result[k] = {i.bone, i.weight / divisor}
			k += 1
		}
	}
	return result
}

// Skinning.Cleanup over influences: valid weights summed per bone (in first
// appearance order), strongest first (stable), at most maximum, normalized.
rig_skinning_cleanup :: proc(source: []Rig_Influence, bone_count, maximum: int, allocator := context.allocator) -> []Rig_Influence {
	if maximum <= 0 || len(source) == 0 {
		return nil
	}
	bones := make([dynamic]i32, 0, len(source), context.temp_allocator)
	sums := make([dynamic]f64, 0, len(source), context.temp_allocator)
	for influence in source {
		if influence.bone < 0 || int(influence.bone) >= bone_count || !rig_finite_f(influence.weight) || influence.weight <= 0 {
			continue
		}
		at := 0
		for at < len(bones) && bones[at] != influence.bone {
			at += 1
		}
		if at == len(bones) {
			append(&bones, influence.bone)
			append(&sums, 0)
		}
		sums[at] += f64(influence.weight)
	}
	ranked := make([]Rig_Influence, len(bones), context.temp_allocator)
	for i in 0 ..< len(bones) {
		value := Rig_Influence{bones[i], f32(sums[i])}
		at := i
		for at > 0 && value.weight > ranked[at - 1].weight {
			ranked[at] = ranked[at - 1]
			at -= 1
		}
		ranked[at] = value
	}
	return normalize_influences(ranked[:min(len(ranked), maximum)], allocator)
}

// Skinning.Cleanup over a dense row (one slot per bone).
rig_skinning_cleanup_dense :: proc(source: []f32, maximum: int, allocator := context.allocator) -> []Rig_Influence {
	out: [16]Rig_Influence
	n := cleanup_dense_into(source, maximum, out[:])
	return slice.clone(out[:n], allocator)
}

// cleanup_dense into out (at least maximum long); returns the count.
@(private)
cleanup_dense_into :: proc(source: []f32, maximum: int, out: []Rig_Influence) -> int {
	if maximum <= 0 {
		return 0
	}
	limit := min(maximum, len(source))
	bones: [16]i32
	values: [16]f32
	assert(limit <= 16)
	count := 0
	for value, bone in source {
		if !rig_finite_f(value) || value <= 0 {
			continue
		}
		at := count
		for at > 0 && value > values[at - 1] {
			at -= 1
		}
		if at >= limit {
			continue
		}
		end := min(count, limit - 1)
		for i := end; i > at; i -= 1 {
			bones[i] = bones[i - 1]
			values[i] = values[i - 1]
		}
		bones[at] = i32(bone)
		values[at] = value
		count = min(count + 1, limit)
	}
	if count == 0 {
		return 0
	}
	// Skinning.Normalize in place.
	sum64: f64 = 0
	for i in 0 ..< count {
		sum64 += f64(values[i])
	}
	sum := f32(sum64)
	retained: f64 = 0
	for i in 0 ..< count {
		if values[i] / sum >= 0.001 {
			retained += f64(values[i])
		}
	}
	divisor := f32(retained)
	k := 0
	for i in 0 ..< count {
		if values[i] / sum >= 0.001 {
			out[k] = {bones[i], values[i] / divisor}
			k += 1
		}
	}
	return k
}

// Skinning.Limit: past the strongest maximum weights, the last kept gives
// way to the first omitted (changes weights in place and returns them).
rig_skinning_limit :: proc(weights: []f32, maximum: int) -> []f32 {
	if maximum <= 0 || len(weights) <= maximum {
		return weights
	}
	strongest: [17]f32
	assert(maximum <= 16)
	count := 0
	for value in weights {
		if !rig_finite_f(value) || value <= 0 {
			continue
		}
		at := count
		for at > 0 && value > strongest[at - 1] {
			at -= 1
		}
		if at > maximum {
			continue
		}
		for i := min(count, maximum); i > at; i -= 1 {
			strongest[i] = strongest[i - 1]
		}
		strongest[at] = value
		count = min(count + 1, maximum + 1)
	}
	if count <= maximum || strongest[0] <= strongest[maximum] {
		return weights
	}
	omitted, last := strongest[maximum], strongest[maximum - 1]
	lowered := false
	for &w in weights {
		if !rig_finite_f(w) || w <= omitted {
			w = 0
		} else if !lowered && w == last {
			w = last - omitted
			lowered = true
		}
	}
	return weights
}

// SkinRegions.DetachedDigits: the finger ("Index.L") a small detached piece
// belongs to, "" for none.
rig_skin_regions_detached_digits :: proc(mesh: ^Rig_Mesh_Part, neighbors: Rig_Adjacency, anatomy: ^Rig_Anatomy, allocator := context.allocator) -> []string {
	n := len(mesh.vertices)
	result := make([]string, n, allocator)
	if anatomy == nil {
		return result
	}
	height := anatomy.height
	Chain :: struct {
		role:   string,
		points: [4][3]f32,
	}
	chains := make([dynamic]Chain, 0, 10, context.temp_allocator)
	joints := [4]string{"1", "2", "3", "Tip"}
	for side in Rig_Side {
		suffix := side == .L ? ".L" : ".R"
		for finger in RIG_FINGERS {
			c := Chain{role = strings.concatenate({finger, suffix}, allocator)}
			complete := true
			for j, k in joints {
				p, ok := rig_anatomy_find(anatomy, strings.concatenate({finger, j, suffix}, context.temp_allocator))
				if !ok {
					complete = false
					break
				}
				c.points[k] = p.position
			}
			if complete {
				append(&chains, c)
			}
		}
	}
	if len(chains) < 2 {
		return result
	}
	chain_distance :: proc(p: [3]f32, chain: [4][3]f32) -> f32 {
		best := math.INF_F32
		for j in 0 ..< 3 {
			best = min(best, rig_distance(p, rig_closest_on_segment(p, chain[j], chain[j + 1])))
		}
		return best
	}
	seen := make([]bool, n, context.temp_allocator)
	queue := make([dynamic]i32, 0, 256, context.temp_allocator)
	Ranked :: struct {
		chain:    int,
		distance: f32,
	}
	ranked := make([]Ranked, len(chains), context.temp_allocator)
	for start in 0 ..< n {
		if seen[start] {
			continue
		}
		clear(&queue)
		append(&queue, i32(start))
		seen[start] = true
		for head := 0; head < len(queue); head += 1 {
			for next in rig_neighbors_of(neighbors, int(queue[head])) {
				if !seen[next] {
					seen[next] = true
					append(&queue, next)
				}
			}
		}
		if len(queue) < 8 {
			continue
		}
		lo := [3]f32{math.INF_F32, math.INF_F32, math.INF_F32}
		hi := -lo
		center: [3]f32
		for v in queue {
			lo = rig_vmin(lo, mesh.vertices[v])
			hi = rig_vmax(hi, mesh.vertices[v])
			center += mesh.vertices[v]
		}
		if rig_length(hi - lo) > height * 0.08 {
			continue
		}
		center /= f32(len(queue))
		for c, k in chains {
			total: f64 = 0
			for v in queue {
				total += f64(chain_distance(mesh.vertices[v], c.points))
			}
			ranked[k] = {k, f32(total / f64(len(queue)))}
		}
		slice.stable_sort_by(ranked, proc(a, b: Ranked) -> bool {return a.distance < b.distance})
		best := ranked[0]
		if best.distance > height * 0.012 || ranked[1].distance - best.distance < height * 0.002 {
			continue
		}
		points := chains[best.chain].points
		forward := points[3] - points[0]
		if rig_length_sq(forward) < 1e-8 {
			continue
		}
		if rig_dot(center - points[0], rig_normalize(forward)) < -height * 0.003 {
			continue
		}
		owned := 0
		for v in queue {
			p := mesh.vertices[v]
			own := chain_distance(p, points)
			others := math.INF_F32
			for r in ranked[1:] {
				others = min(others, chain_distance(p, chains[r.chain].points))
			}
			if own + height * 0.001 < others {
				owned += 1
			}
		}
		if f32(owned) < f32(len(queue)) * 0.8 {
			continue
		}
		for v in queue {
			result[v] = chains[best.chain].role
		}
	}
	return result
}

// SkinRegions.Allows: a detached digit takes only its hand and its own
// finger bones.
rig_skin_regions_allows :: proc(digit, bone_role: string) -> bool {
	if digit == "" {
		return true
	}
	dot := strings.index_byte(digit, '.')
	finger, side := digit[:dot], digit[dot + 1:]
	if len(bone_role) == 6 + len(side) && strings.has_prefix(bone_role, "Hand.") && bone_role[5:] == side {
		return true
	}
	// finger + j + "." + side
	if len(bone_role) == len(finger) + 2 + len(side) && strings.has_prefix(bone_role, finger) {
		j := bone_role[len(finger)]
		return (j == '1' || j == '2' || j == '3') && bone_role[len(finger) + 1] == '.' && bone_role[len(finger) + 2:] == side
	}
	return false
}

// SkinningNormals.ClosedSurface: angle-weighted outward normals for
// consistently wound shells enclosing a clear volume, zero elsewhere.
rig_skinning_normals :: proc(points: [][3]f32, triangles: []i32, allocator := context.allocator) -> [][3]f32 {
	n := len(points)
	components := rig_components(rig_neighbors_raw(points, triangles, 0, context.temp_allocator), context.temp_allocator)
	count := 0
	for c in components {
		count = max(count, int(c) + 1)
	}
	origins := make([][3]f32, count, context.temp_allocator)
	assigned := make([]bool, count, context.temp_allocator)
	for v in 0 ..< n {
		if !assigned[components[v]] {
			origins[components[v]] = points[v]
			assigned[components[v]] = true
		}
	}
	volumes := make([]f64, count, context.temp_allocator)
	areas := make([]f64, count, context.temp_allocator)
	closed := make([]bool, count, context.temp_allocator)
	slice.fill(closed, true)
	normals := make([][3]f32, n, allocator)
	Edge :: struct {
		count, direction: i32,
	}
	edges := make(map[u64]Edge, len(triangles), context.temp_allocator)
	for t := 0; t + 2 < len(triangles); t += 3 {
		a, b, c := triangles[t], triangles[t + 1], triangles[t + 2]
		if a == b || a == c || b == c {
			continue
		}
		normal := rig_cross(points[b] - points[a], points[c] - points[a])
		area := rig_length(normal)
		if area < 1e-12 {
			closed[components[a]] = false
			continue
		}
		normal /= area
		areas[components[a]] += f64(area) * 0.5
		origin := origins[components[a]]
		volumes[components[a]] += f64(rig_dot(points[a] - origin, rig_cross(points[b] - origin, points[c] - origin)))
		for corner in 0 ..< 3 {
			v, nn, o := triangles[t + corner], triangles[t + (corner + 1) % 3], triangles[t + (corner + 2) % 3]
			x := points[nn] - points[v]
			y := points[o] - points[v]
			normals[v] += normal * libc.atan2(rig_length(rig_cross(x, y)), rig_dot(x, y))
			key := u64(u32(min(v, nn))) << 32 | u64(u32(max(v, nn)))
			e := edges[key]
			edges[key] = {e.count + 1, e.direction + (v < nn ? 1 : -1)}
		}
	}
	for key, e in edges {
		if e.count > 2 || e.count == 2 && e.direction != 0 {
			closed[components[i32(key >> 32)]] = false
		}
	}
	for v in 0 ..< n {
		component := components[v]
		length := rig_length(normals[v])
		if closed[component] && abs(volumes[component]) > 0.02 * libc.pow(areas[component], 1.5) && length > 1e-6 {
			sign: f32 = volumes[component] > 0 ? 1 : volumes[component] < 0 ? -1 : 0
			normals[v] = normals[v] * (sign / length)
		} else {
			normals[v] = {}
		}
	}
	return normals
}

// SkinningLocality: how far from a bone a point may still take its weight.
Rig_Skinning_Locality :: struct {
	ordinary, head_radius, head_minimum_y:                                      f32,
	head:                                                                       int,
	head_shells:                                                                map[[3]f32]bool,
	axial:                                                                      []bool,
	trunk_radius, trunk_bottom, trunk_top, trunk_half_width, trunk_center: f32,
}

// On a short character a disconnected hair shell or face card can hang
// past the shoulders. Follow the welded shell up to the skull instead of
// letting nearby arm bones pull its lower edge along with a raised arm.
@(private = "file")
chibi_head_shells :: proc(c: ^Rig_Character, head, neck: [3]f32, height: f32, allocator: runtime.Allocator) -> map[[3]f32]bool {
	surface, graph := rig_welded_surface(c, height * 1e-5)
	group := rig_welded_components(c, graph)
	count := 0
	for g in group {count = max(count, int(g) + 1)}
	if count < 2 {return nil}
	low := make([][3]f32, count, context.temp_allocator)
	high := make([][3]f32, count, context.temp_allocator)
	for i in 0 ..< count {
		low[i], high[i] = math.INF_F32, math.NEG_INF_F32
	}
	for v, i in surface.vertices {
		g := group[i]
		low[g], high[g] = rig_vmin(low[g], v), rig_vmax(high[g], v)
	}
	skull := make([]bool, count, context.temp_allocator)
	for lo, g in low {
		hi := high[g]
		center := (lo + hi) * .5
		skull[g] = lo.y > neck.y - .13 * height && hi.y > head.y + .06 * height &&
		           center.y > head.y + .03 * height && abs(center.x - head.x) < .12 * height &&
		           max(head.x - lo.x, hi.x - head.x) < .33 * height && abs(center.z - head.z) < .25 * height
	}
	if !slice.contains(skull, true) {return nil}
	points := make(map[[3]f32]bool, allocator)
	for v, i in surface.vertices {
		if skull[group[i]] {points[v] = true}
	}
	return points
}

rig_skinning_locality_make :: proc(character: ^Rig_Character, rig: ^Rig_Generated, ends: [][3]f32, allocator := context.allocator) -> Rig_Skinning_Locality {
	l: Rig_Skinning_Locality
	height := rig_character_anatomical_height(character)
	l.ordinary = height * 0.25
	l.head_radius = l.ordinary
	l.trunk_radius = l.ordinary
	l.head = -1
	measure_trunk(&l, character, rig, ends, height, allocator)
	if rig.anatomy == nil {
		return l
	}
	head_end, has_head_end := rig.anatomy.head_end.?
	_ = head_end
	neck, has_neck := rig_anatomy_find(rig.anatomy, "Neck")
	if !has_head_end || !has_neck {
		return l
	}
	l.head = rig_bone_index(rig, "Head")
	if l.head < 0 {
		return l
	}
	l.head_minimum_y = neck.position.y - height * 0.02
	bone := rig.bones[l.head]
	if root, ok := rig_anatomy_find(rig.anatomy, "Root"); ok && !rig_exact_active && bone.deform && neck.position.y - root.position.y < height * .7 {
		l.head_shells = chibi_head_shells(character, bone.position, neck.position, height, allocator)
	}
	for m in character.meshes {
		if m.kind != .Body {
			continue
		}
		for p in m.vertices {
			if p.y >= l.head_minimum_y || p in l.head_shells {
				l.head_radius = max(l.head_radius, rig_distance(p, rig_closest_on_segment(p, bone.position, ends[l.head])) * 1.1)
			}
		}
	}
	l.head_radius = min(l.head_radius, height * 0.5)
	return l
}

@(private = "file")
is_axial_role :: proc(role: string) -> bool {
	switch role {
	case "Pelvis", "SpineLower", "SpineMid", "SpineUpper", "Chest":
		return true
	}
	return false
}

@(private = "file")
measure_trunk :: proc(l: ^Rig_Skinning_Locality, character: ^Rig_Character, rig: ^Rig_Generated, ends: [][3]f32, height: f32, allocator := context.allocator) {
	axial := make([]bool, len(rig.bones), allocator)
	for b, i in rig.bones {
		axial[i] = b.deform && is_axial_role(b.role)
	}
	l.axial = axial
	pelvis, neck, left, right := rig_bone_index(rig, "Pelvis"), rig_bone_index(rig, "Neck"), rig_bone_index(rig, "UpperArm.L"), rig_bone_index(rig, "UpperArm.R")
	if pelvis < 0 || neck < 0 || left < 0 || right < 0 {
		l.axial = nil
		return
	}
	l.trunk_center = rig.bones[pelvis].position.x
	l.trunk_top = rig.bones[neck].position.y
	leg_l, leg_r := rig_bone_index(rig, "UpperLeg.L"), rig_bone_index(rig, "UpperLeg.R")
	pelvis_y := rig.bones[pelvis].position.y
	l.trunk_bottom = min(pelvis_y, min(leg_l >= 0 ? rig.bones[leg_l].position.y : pelvis_y, leg_r >= 0 ? rig.bones[leg_r].position.y : pelvis_y))
	l.trunk_half_width = max(abs(rig.bones[left].position.x - l.trunk_center), abs(rig.bones[right].position.x - l.trunk_center)) * 1.25
	chain := make([dynamic]int, 0, 8, context.temp_allocator)
	for a, b in axial {
		if a {
			append(&chain, b)
		}
	}
	if len(chain) == 0 || l.trunk_top <= l.trunk_bottom || l.trunk_half_width <= 0 {
		l.axial = nil
		return
	}
	for m in character.meshes {
		if m.kind != .Body {
			continue
		}
		for p in m.vertices {
			if p.y < l.trunk_bottom || p.y > l.trunk_top || abs(p.x - l.trunk_center) > l.trunk_half_width {
				continue
			}
			nearest := math.INF_F32
			for b in chain {
				nearest = min(nearest, rig_distance_sq(p, rig_closest_on_segment(p, rig.bones[b].position, ends[b])))
			}
			l.trunk_radius = max(l.trunk_radius, math.sqrt(nearest) * 1.1)
		}
	}
	l.trunk_radius = min(l.trunk_radius, height * 0.5)
}

rig_skinning_locality_limit :: proc(l: ^Rig_Skinning_Locality, bone: int, point: [3]f32) -> f32 {
	if bone == l.head && (point.y >= l.head_minimum_y || point in l.head_shells) {
		return l.head_radius
	}
	if bone < len(l.axial) && l.axial[bone] && point.y >= l.trunk_bottom && point.y <= l.trunk_top && abs(point.x - l.trunk_center) <= l.trunk_half_width {
		return l.trunk_radius
	}
	return l.ordinary
}

// SurfaceHugging: parts lying on a larger part copy its weights; small parts
// no bone passes through move rigidly with what they touch.
Rig_Surface_Hugging :: struct {
	// Per part, per vertex: the host part and vertex, part -1 for none.
	host:     [][][2]i32,
	clothing: [][]Clothing_Contact,
	rigid:    []bool,
	order:    []int,
	any:      bool,
}

rig_surface_hugging_make :: proc(character: ^Rig_Character, rig: ^Rig_Generated, allocator := context.allocator) -> Rig_Surface_Hugging {
	meshes := character.meshes
	height := rig_character_anatomical_height(character)
	cell := height * 0.012
	h := Rig_Surface_Hugging {
		host  = make([][][2]i32, len(meshes), allocator),
		rigid = make([]bool, len(meshes), allocator),
		order = make([]int, len(meshes), allocator),
	}
	for m, p in meshes {
		h.host[p] = make([][2]i32, len(m.vertices), allocator)
		for &x in h.host[p] {
			x = {-1, -1}
		}
		h.order[p] = p
	}
	context.user_ptr = &meshes
	slice.stable_sort_by(h.order, proc(a, b: int) -> bool {
		m := (^[]Rig_Mesh_Part)(context.user_ptr)^
		return len(m[a].vertices) > len(m[b].vertices)
	})
	if cell <= 0 || len(meshes) < 2 {
		return h
	}
	handled: []bool
	if !rig_exact_active {
		handled = clothing_contacts(&h, character, cell, allocator)
		if handled != nil && !slice.contains(handled, false) {
			return h
		}
	}
	key_of :: proc(p: [3]f32, cell: f32) -> [3]i64 {
		return {i64(math.floor(p.x / cell)), i64(math.floor(p.y / cell)), i64(math.floor(p.z / cell))}
	}
	cells := make(map[[3]i64][dynamic][2]i32, 1024, context.temp_allocator)
	for m, p in meshes {
		for v, i in m.vertices {
			key := key_of(v, cell)
			list, ok := &cells[key]
			if !ok {
				cells[key] = make([dynamic][2]i32, 0, 4, context.temp_allocator)
				list = &cells[key]
			}
			append(list, [2]i32{i32(p), i32(i)})
		}
	}
	ends := rig_geometry_segment_ends(rig, context.temp_allocator)
	for mesh, p in meshes {
		if len(mesh.vertices) == 0 || handled != nil && handled[p] {
			continue
		}
		found := make([][2]i32, len(mesh.vertices), allocator)
		hugging := 0
		for point, v in mesh.vertices {
			found[v] = {-1, -1}
			key := key_of(point, cell)
			best := cell * cell
			for x in i64(-1) ..= 1 {
				for y in i64(-1) ..= 1 {
					for z in i64(-1) ..= 1 {
						near, ok := cells[key + {x, y, z}]
						if !ok {
							continue
						}
						for item in near {
							q, w := int(item[0]), int(item[1])
							if q == p || len(meshes[q].vertices) <= len(mesh.vertices) {
								continue
							}
							d := rig_distance_sq(point, meshes[q].vertices[w])
							if d < best {
								best = d
								found[v] = item
							}
						}
					}
				}
			}
			if found[v][0] >= 0 {
				hugging += 1
			}
		}
		if f32(hugging) >= f32(len(mesh.vertices)) * 0.9 {
			h.host[p] = found
			continue
		}
		center := rig_mean(mesh.vertices)
		radius_sq: f32 = 0
		for q in mesh.vertices {
			radius_sq = max(radius_sq, rig_distance_sq(q, center))
		}
		radius := math.sqrt(radius_sq)
		if radius > height * 0.08 {
			continue
		}
		threaded := false
		for b in 0 ..< len(rig.bones) {
			if rig.bones[b].deform && rig_distance(center, rig_closest_on_segment(center, rig.bones[b].position, ends[b])) < radius {
				threaded = true
				break
			}
		}
		if threaded {
			continue
		}
		h.host[p] = found
		h.rigid[p] = true
	}
	for part in h.host {
		for x in part {
			if x[0] >= 0 {
				h.any = true
			}
		}
	}
	return h
}

// SurfaceHugging.Apply: hosts copied, larger parts first; a rigid part takes
// the mean of what it touches.
rig_surface_hugging_apply :: proc(h: ^Rig_Surface_Hugging, weights: Rig_Weights, bones, maximum_influences: int, allocator := context.allocator) -> Rig_Weights {
	if !h.any {
		return weights
	}
	result := make(Rig_Weights, len(weights), allocator)
	for part, p in weights {
		result[p] = slice.clone(part, allocator)
	}
	sum := make([]f32, bones, context.temp_allocator)
	for p in h.order {
		if h.clothing != nil && h.clothing[p] != nil {
			buffer := make([]Rig_Influence, len(result[p]) * maximum_influences, allocator)
			for hit, v in h.clothing[p] {
				if hit.part < 0 {
					continue
				}
				host := weights[hit.part]
				a, b, c := hit.corners[0], hit.corners[1], hit.corners[2]
				row := buffer[v * maximum_influences:][:maximum_influences]
				n := blend_rows(row, {host[a], host[b], host[c]}, hit.bary)
				result[p][v] = row[:n]
			}
			continue
		}
		if h.rigid[p] {
			slice.fill(sum, 0)
			count := 0
			for from in h.host[p] {
				if from[0] >= 0 {
					count += 1
					for w in result[from[0]][from[1]] {
						sum[w.bone] += w.weight
					}
				}
			}
			if count == 0 {
				for row in weights[p] {
					for w in row {
						sum[w.bone] += w.weight
					}
				}
			}
			row := rig_skinning_cleanup_dense(rig_skinning_limit(sum, maximum_influences), maximum_influences, allocator)
			for v in 0 ..< len(result[p]) {
				result[p][v] = slice.clone(row, allocator)
			}
			continue
		}
		for from, v in h.host[p] {
			if from[0] >= 0 {
				result[p][v] = slice.clone(result[from[0]][from[1]], allocator)
			}
		}
	}
	return result
}

// Skinning.SolveCache: what the envelope solves of one fitted skeleton share.
Rig_Skinning_Cache :: struct {
	character:      ^Rig_Character,
	surface:        Rig_Character,
	merged:         Rig_Mesh_Part,
	volume:         ^Rig_Volume_Evidence,
	volume_ok:      bool,
	// The last solve's field, for the seeding mode in field_regions: the
	// candidates solve both modes in turn, so one is kept, not both.
	field:          ^Rig_Graph_Field,
	field_regions:  bool,
	trunk:          ^Rig_Trunk_Region,
	trunk_vertices: []bool,
	locality:       Rig_Skinning_Locality,
	has_trunk:      bool,
	allocator:      runtime.Allocator,
}

// The geometry of one envelope solve (GraphField): edges with lengths and
// conductances, each bone's geodesic distance per vertex. The straight
// distances it starts from are measured again where needed, not kept; only
// those of vertices no geodesic reaches are (usually none).
Rig_Graph_Field :: struct {
	adjacency:    Rig_Adjacency,
	lengths:      []f32,
	conductances: []f32,
	denominators: []f32,
	nearest:      []f32,
	// Per bone (bone-major), nil for bones that do not deform.
	geodesic:     [][]f32,
	// Vertices without a finite geodesic, ascending, and their straight
	// distances (bone_count per vertex).
	unreached:    []i32,
	unreached_distances: []f32,
}

@(private = "file")
graph_field_free :: proc(f: ^Rig_Graph_Field) {
	context.allocator = runtime.heap_allocator()
	delete(f.lengths)
	delete(f.conductances)
	delete(f.denominators)
	delete(f.nearest)
	for g in f.geodesic {
		delete(g)
	}
	delete(f.geodesic)
	delete(f.unreached)
	delete(f.unreached_distances)
	free(f)
}

// Frees the field the cache keeps (the rest is on the cache's allocator).
rig_skinning_cache_release :: proc(cache: ^Rig_Skinning_Cache) {
	if cache.field != nil {
		graph_field_free(cache.field)
		cache.field = nil
	}
}

rig_skinning_cache_make :: proc(character: ^Rig_Character, allocator := context.allocator) -> ^Rig_Skinning_Cache {
	c := new(Rig_Skinning_Cache, allocator)
	c.allocator = allocator
	c.character = character
	c.merged = rig_merge(character.meshes, allocator)
	c.surface = {
		meshes = slice.clone([]Rig_Mesh_Part{c.merged}, allocator),
	}
	kept := make([dynamic]Rig_Mesh_Part, 0, len(character.meshes), context.temp_allocator)
	for m in character.meshes {
		if m.kind != .Accessory {
			append(&kept, m)
		}
	}
	c.volume, c.volume_ok = rig_volume_make(kept[:], 64, allocator)
	return c
}

// Skinning.Solve: envelope weights per mesh of the character. error is the
// library's exception message.
rig_skinning_solve :: proc(character: ^Rig_Character, rig: ^Rig_Generated, cache: ^Rig_Skinning_Cache, use_locality_prior := false, use_region_seeds := false, allocator := context.allocator) -> (weights: Rig_Weights, error: string) {
	if !cache.volume_ok {
		return nil, "The mesh proportions exceed the humanoid volume limit."
	}
	if !cache.has_trunk {
		cache.trunk = rig_trunk_region_make(character, rig)
		total := 0
		for part in cache.trunk.vertices {
			total += len(part)
		}
		cache.trunk_vertices = make([]bool, total, cache.allocator)
		k := 0
		for part in cache.trunk.vertices {
			copy(cache.trunk_vertices[k:], part)
			k += len(part)
		}
		cache.locality = rig_skinning_locality_make(character, rig, rig_geometry_segment_ends(rig, context.temp_allocator), cache.allocator)
		cache.has_trunk = true
	}
	merged: []Rig_Influence_Row
	merged, error = solve_surface(cache, rig, rig_character_anatomical_height(character), use_locality_prior, use_region_seeds, allocator)
	if error != "" {
		return
	}
	weights = make(Rig_Weights, len(character.meshes), allocator)
	offset := 0
	for m, p in character.meshes {
		weights[p] = merged[offset:offset + len(m.vertices)]
		offset += len(m.vertices)
	}
	return weights, ""
}

@(private = "file")
Rig_Influence_Row :: []Rig_Influence

// Each bone's geodesic seeds and fields over the surface.
@(private = "file")
Solve_Shared :: struct {
	mesh:             ^Rig_Mesh_Part,
	rig:              ^Rig_Generated,
	ends:             [][3]f32,
	owners:           []string,
	field:            ^Rig_Graph_Field,
	digits:           []string,
	normals:          [][3]f32,
	volume:           ^Rig_Volume_Evidence,
	height:           f32,
	pelvis:           [3]f32,
	regions:          []i32,
	region_count:     int,
	components:       []i32,
	component_count:  int,
	orphan:           []bool,
	use_region_seeds: bool,
	// Seeds, then the diffused field, per bone (bone-major), nil for bones
	// that do not deform.
	seeds:            [][]f32,
	cache:            ^Rig_Skinning_Cache,
	use_locality:     bool,
	iterations:       int,
	seed_share:       f32,
	neighbor_share:   f32,
	error:            string,
	results:          []Rig_Influence_Row,
	buffer:           []Rig_Influence,
	worker_scratch:   []Worker_Scratch,
}

@(private = "file")
Worker_Scratch :: struct {
	local_of: []i32,
	heap:     Rig_Heap,
	row:      []f32,
	claim:    []f32,
	fade:     []f32,
	// One bone's straight distances and facing factors (trace_bone).
	distance: []f32,
	facing:   []f32,
}

@(private = "file")
solve_surface :: proc(cache: ^Rig_Skinning_Cache, rig: ^Rig_Generated, height: f32, use_locality_prior, use_region_seeds: bool, allocator := context.allocator) -> (result: []Rig_Influence_Row, error: string) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator || cache.allocator == context.temp_allocator)
	mesh := &cache.merged
	bones := rig.bones
	count := len(mesh.vertices)
	bone_count := len(bones)
	ends := rig_geometry_segment_ends(rig, context.temp_allocator)
	pelvis := bones[rig_bone_index(rig, "Pelvis")].position
	workers := rig_work_workers(count)
	s := Solve_Shared {
		mesh             = mesh,
		rig              = rig,
		ends             = ends,
		height           = height,
		pelvis           = pelvis,
		volume           = cache.volume,
		cache            = cache,
		use_locality     = use_locality_prior,
		use_region_seeds = use_region_seeds,
	}
	s.owners = make([]string, bone_count, context.temp_allocator)
	for b in 0 ..< bone_count {
		s.owners[b] = rig_reference_owner(rig, b)
	}
	s.worker_scratch = make([]Worker_Scratch, max(workers, 1), context.temp_allocator)
	for &w in s.worker_scratch {
		w.local_of = make([]i32, count, context.temp_allocator)
		slice.fill(w.local_of, -1)
		w.heap = rig_heap_make(1024, runtime.heap_allocator())
		w.row = make([]f32, bone_count, context.temp_allocator)
		w.claim = make([]f32, bone_count, context.temp_allocator)
		w.fade = make([]f32, bone_count, context.temp_allocator)
	}
	defer for &w in s.worker_scratch {
		delete(w.heap.nodes)
		delete(w.heap.keys)
	}
	deforming := 0
	for b in bones {
		if b.deform {
			deforming += 1
		}
	}
	field := cache.field
	if field == nil || cache.field_regions != use_region_seeds {
		if field != nil {
			graph_field_free(field)
			cache.field = nil
		}
		rig_progress_stage(.Skinning, deforming)
		field = build_graph_field(&s, cache, height, use_region_seeds, workers)
		cache.field = field
		cache.field_regions = use_region_seeds
		if rig_cancelled() {
			return nil, RIG_CANCELLED
		}
	}
	s.field = field
	// Seeds per vertex, normalized across bones, written bone-major.
	s.seeds = make([][]f32, bone_count, context.temp_allocator)
	for b in 0 ..< bone_count {
		if bones[b].deform {
			s.seeds[b] = make([]f32, count, context.temp_allocator)
		}
	}
	CHUNK :: 2048
	rig_parallel_for((count + CHUNK - 1) / CHUNK, workers, &s, proc(data: rawptr, worker, item: int) {
		s := (^Solve_Shared)(data)
		scratch := &s.worker_scratch[worker]
		bones := s.rig.bones
		if rig_cancelled() {
			return
		}
		first, last := item * CHUNK, min((item + 1) * CHUNK, len(s.mesh.vertices))
		for v in first ..< last {
			p := s.mesh.vertices[v]
			weights := scratch.row
			slice.fill(weights, 0)
			reached := false
			for g in s.field.geodesic {
				if g != nil && rig_finite_f(g[v]) {
					reached = true
					break
				}
			}
			unreached := -1
			if !reached {
				unreached, _ = slice.binary_search(s.field.unreached, i32(v))
			}
			for b in 0 ..< len(bones) {
				if !bones[b].deform {
					continue
				}
				distance := reached ? s.field.geodesic[b][v] : s.field.unreached_distances[unreached * len(bones) + b]
				if s.use_locality && reached {
					distance = 0.5 * distance + 0.5 * rig_distance(p, rig_closest_on_segment(p, bones[b].position, s.ends[b]))
				}
				weights[b] = libc.exp(-max(0, distance - s.field.nearest[v]) / max(s.height * 0.03, 0.001))
			}
			rig_trunk_region_constrain(s.cache.trunk, p, s.cache.trunk_vertices[v], scratch.claim)
			for b in 0 ..< len(bones) {
				weights[b] *= scratch.claim[b]
			}
			faded: f32 = 0
			for b in 0 ..< len(bones) {
				scratch.fade[b] = 0
				if weights[b] <= 0 {
					continue
				}
				t := rig_clamp((rig_distance(p, rig_closest_on_segment(p, bones[b].position, s.ends[b])) / rig_skinning_locality_limit(&s.cache.locality, b, p) - 0.72) / 0.24, 0, 1)
				scratch.fade[b] = weights[b] * (1 - t * t * (3 - 2 * t))
				faded += scratch.fade[b]
			}
			if faded >= 1e-30 {
				copy(weights, scratch.fade)
			}
			// The library's float[].Sum() accumulates in double.
			sum: f64 = 0
			for w in weights {
				sum += f64(w)
			}
			total := f32(sum)
			if total < 1e-30 {
				s.error = strings.concatenate({"Mesh '", s.mesh.name, "' is too far from the body to skin safely."})
				return
			}
			for &w in weights {
				w /= total
			}
			rig_trunk_region_cap(s.cache.trunk, p, s.cache.trunk_vertices[v], weights, bones, s.ends)
			for b in 0 ..< len(bones) {
				if s.seeds[b] != nil {
					s.seeds[b][v] = weights[b]
				}
			}
		}
	})
	if s.error != "" {
		return nil, s.error
	}
	if rig_cancelled() {
		return nil, RIG_CANCELLED
	}
	// Diffusion: each pass keeps a share of the seed.
	edge_total: f64 = 0
	for l in field.lengths {
		edge_total += f64(l)
	}
	edge_count := len(field.lengths)
	hops: f32 = edge_count == 0 ? 0 : f32(f64(height) * 0.01 / (edge_total / f64(edge_count)))
	s.neighbor_share = max(0.55, 1 - 1 / max(hops, 1))
	s.seed_share = 1 - s.neighbor_share
	s.iterations = max(12, int(math.ceil(hops * 4)))
	rig_progress_stage(.Skinning, deforming)
	rig_parallel_for(bone_count, workers, &s, proc(data: rawptr, worker, b: int) {
		s := (^Solve_Shared)(data)
		if s.seeds[b] != nil && !rig_cancelled() {
			diffuse_bone(s, &s.worker_scratch[worker], b)
			rig_progress_advance()
		}
	})
	if rig_cancelled() {
		return nil, RIG_CANCELLED
	}
	// Rows: limited and cleaned.
	s.results = make([]Rig_Influence_Row, count, allocator)
	s.buffer = make([]Rig_Influence, count * rig.profile.maximum_influences, allocator)
	rig_parallel_for((count + CHUNK - 1) / CHUNK, workers, &s, proc(data: rawptr, worker, item: int) {
		s := (^Solve_Shared)(data)
		scratch := &s.worker_scratch[worker]
		maximum := s.rig.profile.maximum_influences
		first, last := item * CHUNK, min((item + 1) * CHUNK, len(s.mesh.vertices))
		for v in first ..< last {
			out := s.buffer[v * maximum:(v + 1) * maximum]
			if len(s.cache.locality.head_shells) > 0 && s.mesh.vertices[v] in s.cache.locality.head_shells {
				out[0] = {i32(s.cache.locality.head), 1}
				s.results[v] = out[:1]
				continue
			}
			for b in 0 ..< len(scratch.row) {
				scratch.row[b] = s.seeds[b] != nil ? s.seeds[b][v] : 0
			}
			s.results[v] = out[:cleanup_dense_into(rig_skinning_limit(scratch.row, maximum), maximum, out)]
		}
	})
	return s.results, ""
}

// Edges, distances and geodesics of the merged surface for one seeding mode.
@(private = "file")
build_graph_field :: proc(s: ^Solve_Shared, cache: ^Rig_Skinning_Cache, height: f32, use_region_seeds: bool, workers: int) -> ^Rig_Graph_Field {
	// The field is freed when the next solve needs the other mode.
	context.allocator = runtime.heap_allocator()
	mesh := s.mesh
	count := len(mesh.vertices)
	bones := s.rig.bones
	f := new(Rig_Graph_Field)
	f.adjacency = rig_merged_neighbors(cache.character, height * (use_region_seeds ? 1e-5 : 1e-6))
	edges := len(f.adjacency.items)
	f.lengths = make([]f32, edges)
	f.conductances = make([]f32, edges)
	f.denominators = make([]f32, count)
	for v in 0 ..< count {
		sum: f32 = 0
		for k in f.adjacency.offsets[v] ..< f.adjacency.offsets[v + 1] {
			length := rig_distance(mesh.vertices[v], mesh.vertices[f.adjacency.items[k]])
			f.lengths[k] = length
			f.conductances[k] = 1 / max(length, height * 0.001)
			sum += f.conductances[k]
		}
		f.denominators[v] = sum
	}
	s.field = f
	s.regions = rig_components(f.adjacency, context.temp_allocator)
	s.region_count = 0
	for r in s.regions {
		s.region_count = max(s.region_count, int(r) + 1)
	}
	if use_region_seeds {
		s.components = s.regions
		s.component_count = s.region_count
	} else {
		s.components = make([]i32, count, context.temp_allocator)
		s.component_count = 1
	}
	s.digits = rig_skin_regions_detached_digits(mesh, f.adjacency, s.rig.anatomy, context.temp_allocator)
	s.normals = rig_skinning_normals(mesh.vertices, mesh.triangles, context.temp_allocator)
	f.geodesic = make([][]f32, len(bones))
	for b in 0 ..< len(bones) {
		if bones[b].deform {
			f.geodesic[b] = make([]f32, count)
		}
	}
	for &w in s.worker_scratch {
		w.distance = make([]f32, count, context.temp_allocator)
		w.facing = make([]f32, count, context.temp_allocator)
	}
	f.nearest = make([]f32, count)
	CHUNK :: 1024
	rig_parallel_for((count + CHUNK - 1) / CHUNK, workers, s, proc(data: rawptr, worker, item: int) {
		s := (^Solve_Shared)(data)
		if rig_cancelled() {
			return
		}
		first, last := item * CHUNK, min((item + 1) * CHUNK, len(s.mesh.vertices))
		for v in first ..< last {
			nearest := math.INF_F32
			for b in 0 ..< len(s.rig.bones) {
				if s.rig.bones[b].deform {
					distance, _ := straight_distance(s, v, b)
					nearest = min(nearest, distance)
				}
			}
			s.field.nearest[v] = nearest
		}
	})
	rig_parallel_for(len(bones), workers, s, proc(data: rawptr, worker, b: int) {
		s := (^Solve_Shared)(data)
		if s.rig.bones[b].deform && !rig_cancelled() {
			trace_bone(s, &s.worker_scratch[worker], b)
			rig_progress_advance()
		}
	})
	if !use_region_seeds && !rig_cancelled() {
		reached := make([]bool, s.region_count, context.temp_allocator)
		for v in 0 ..< count {
			if reached[s.regions[v]] {
				continue
			}
			for g in f.geodesic {
				if g != nil && rig_finite_f(g[v]) {
					reached[s.regions[v]] = true
					break
				}
			}
		}
		orphaned := false
		for r in reached {
			if !r {
				orphaned = true
			}
		}
		if orphaned {
			s.orphan = make([]bool, s.region_count, context.temp_allocator)
			for r, i in reached {
				s.orphan[i] = !r
			}
			rig_parallel_for(len(bones), workers, s, proc(data: rawptr, worker, b: int) {
				s := (^Solve_Shared)(data)
				if s.rig.bones[b].deform && !rig_cancelled() {
					trace_bone(s, &s.worker_scratch[worker], b)
				}
			})
		}
	}
	if rig_cancelled() {
		return f
	}
	unreached := make([dynamic]i32, context.temp_allocator)
	for v in 0 ..< count {
		reached := false
		for g in f.geodesic {
			if g != nil && rig_finite_f(g[v]) {
				reached = true
				break
			}
		}
		if !reached {
			append(&unreached, i32(v))
		}
	}
	if len(unreached) > 0 {
		f.unreached = slice.clone(unreached[:])
		f.unreached_distances = make([]f32, len(unreached) * len(bones))
		for v, i in unreached {
			for b in 0 ..< len(bones) {
				if bones[b].deform {
					f.unreached_distances[i * len(bones) + b], _ = straight_distance(s, int(v), b)
				}
			}
		}
	}
	return f
}

// A bone's straight distance to a vertex, kept off digits and the far side
// it may not reach, lengthened outside the body and on surface facing away
// from the bone; facing is the factor applied.
@(private = "file")
straight_distance :: proc(s: ^Solve_Shared, v, b: int) -> (distance, facing: f32) {
	p := s.mesh.vertices[v]
	bone := s.rig.bones[b]
	role := s.owners[b]
	distance = math.INF_F32
	anchor := rig_closest_on_segment(p, bone.position, s.ends[b])
	left_side := strings.has_suffix(role, ".L")
	right_side := strings.has_suffix(role, ".R")
	if rig_skin_regions_allows(s.digits[v], role) && !(left_side && p.x < s.pelvis.x - s.height * 0.025) && !(right_side && p.x > s.pelvis.x + s.height * 0.025) {
		distance = rig_distance(p, anchor)
	}
	if rig_finite_f(distance) && s.volume.interior_cells > 0 {
		distance += 6 * rig_volume_exterior_length(s.volume, anchor, p)
	}
	facing = 1
	if rig_finite_f(distance) && distance > s.height * 1e-5 && s.normals[v] != {} {
		alignment := rig_dot(s.normals[v], (p - anchor) / distance)
		if rig_finite_f(alignment) {
			facing = 1 / max(0.05, (1 + alignment) * 0.5)
			distance *= facing
		}
	}
	return
}

// Skinning's TraceBone: geodesic distance from the bone's seeds over the
// surface, crossings onto outward-facing surface paying its facing factor.
@(private = "file")
trace_bone :: proc(s: ^Solve_Shared, scratch: ^Worker_Scratch, b: int) {
	STRETCHES :: 8
	count := len(s.mesh.vertices)
	f := s.field
	bone := s.rig.bones[b]
	values := f.geodesic[b]
	slice.fill(values, math.INF_F32)
	band := rig_clamp(rig_distance(bone.position, s.ends[b]) * 0.04, s.height * 0.001, s.height * 0.005)
	segment := s.ends[b] - bone.position
	segment_length := rig_length_sq(segment)
	stretch :: #force_inline proc(p, start, segment: [3]f32, segment_length: f32) -> int {
		return segment_length <= 0 ? 0 : clamp(int(rig_dot(p - start, segment) / segment_length * STRETCHES), 0, STRETCHES - 1)
	}
	// This bone's straight distances and facing, measured again here.
	distances := scratch.distance
	facing := scratch.facing
	for v in 0 ..< count {
		distances[v], facing[v] = straight_distance(s, v, b)
	}
	surface_distance := make([]f32, s.component_count * STRETCHES, context.temp_allocator)
	slice.fill(surface_distance, math.INF_F32)
	own: []f32
	if s.orphan != nil {
		own = make([]f32, s.region_count * STRETCHES, context.temp_allocator)
		slice.fill(own, math.INF_F32)
	}
	for v in 0 ..< count {
		eligible := distances[v] <= f.nearest[v] + band
		if !s.use_region_seeds || eligible {
			k := stretch(s.mesh.vertices[v], bone.position, segment, segment_length)
			at := int(s.components[v]) * STRETCHES + k
			surface_distance[at] = min(surface_distance[at], distances[v])
			if own != nil && s.orphan[s.regions[v]] && eligible {
				mine := int(s.regions[v]) * STRETCHES + k
				own[mine] = min(own[mine], distances[v])
			}
		}
	}
	heap := &scratch.heap
	rig_heap_clear(heap)
	for v in 0 ..< count {
		k := stretch(s.mesh.vertices[v], bone.position, segment, segment_length)
		baseline := own != nil && s.orphan[s.regions[v]] ? own[int(s.regions[v]) * STRETCHES + k] : surface_distance[int(s.components[v]) * STRETCHES + k]
		if rig_finite_f(distances[v]) && distances[v] <= f.nearest[v] + band && distances[v] <= baseline + s.height * 0.015 {
			values[v] = distances[v]
			rig_heap_push(heap, i32(v), values[v])
		}
	}
	for heap.count > 0 {
		v, distance := rig_heap_pop(heap)
		if distance > values[v] {
			continue
		}
		for k in f.adjacency.offsets[v] ..< f.adjacency.offsets[v + 1] {
			n := f.adjacency.items[k]
			next := distance + f.lengths[k] * facing[n]
			if next < values[n] {
				values[n] = next
				rig_heap_push(heap, n, next)
			}
		}
	}
}

// Diffuses one bone's seeds over the vertices they can reach in the
// iteration count; the field replaces the seeds.
@(private = "file")
diffuse_bone :: proc(s: ^Solve_Shared, scratch: ^Worker_Scratch, b: int) {
	context.allocator = runtime.heap_allocator()
	f := s.field
	seeds := s.seeds[b]
	local_of := scratch.local_of
	active := make([dynamic]i32, 0, 1024)
	defer delete(active)
	for value, v in seeds {
		if value != 0 {
			local_of[v] = i32(len(active))
			append(&active, i32(v))
		}
	}
	if len(active) == 0 {
		return
	}
	// Grow by one ring per iteration: farther vertices stay exactly zero.
	front := 0
	for _ in 0 ..< s.iterations {
		end := len(active)
		if front == end {
			break
		}
		for i in front ..< end {
			v := active[i]
			for k in f.adjacency.offsets[v] ..< f.adjacency.offsets[v + 1] {
				n := f.adjacency.items[k]
				if local_of[n] < 0 {
					local_of[n] = i32(len(active))
					append(&active, n)
				}
			}
		}
		front = end
	}
	n := len(active)
	field := make([]f32, n)
	next := make([]f32, n)
	seed := make([]f32, n)
	defer delete(field)
	defer delete(next)
	defer delete(seed)
	for v, i in active {
		seed[i] = seeds[v]
		field[i] = seeds[v]
	}
	seed_share, neighbor_share := s.seed_share, s.neighbor_share
	for _ in 0 ..< s.iterations {
		for v, i in active {
			sum: f32 = 0
			denominator := f.denominators[v]
			for k in f.adjacency.offsets[v] ..< f.adjacency.offsets[v + 1] {
				l := local_of[f.adjacency.items[k]]
				if l >= 0 {
					sum += field[l] * f.conductances[k]
				}
			}
			next[i] = seed_share * seed[i] + neighbor_share * (denominator > 0 ? sum / denominator : field[i])
		}
		field, next = next, field
	}
	for v, i in active {
		seeds[v] = field[i]
		local_of[v] = -1
	}
}
