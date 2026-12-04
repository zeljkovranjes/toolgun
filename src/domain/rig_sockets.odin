// Where an arm leaves the torso (ArmSocket) and a leg the pelvis
// (LegSocket), measured from the frontal silhouette and level cuts.
package domain

import "core:c/libc"
import "core:math"

// A measured arm socket: the armpit (apex of the open space under the arm),
// the joint on the arm's centerline, the arm's axis, radius and length.
Rig_Arm_Socket :: struct {
	armpit:     [3]f32,
	center:     [3]f32,
	axis:       [3]f32,
	radius:     f32,
	length:     f32,
	// The wrist, when the rig knows it.
	wrist:      Maybe([3]f32),
	// The upper arm's own radius along its shaft, 0 until measured.
	girth:      f32,
	height:     f32,
	silhouette: Rig_Silhouette,
}

@(private = "file")
v2_length :: #force_inline proc "contextless" (v: [2]f32) -> f32 {
	return math.sqrt(v.x * v.x + v.y * v.y)
}

@(private = "file")
v2_normalize :: #force_inline proc "contextless" (v: [2]f32) -> [2]f32 {
	return v / v2_length(v)
}

@(private = "file")
v2_dot :: #force_inline proc "contextless" (a, b: [2]f32) -> f32 {
	return a.x * b.x + a.y * b.y
}

@(private = "file")
sign_of :: #force_inline proc "contextless" (x: f32) -> f32 {
	return x > 0 ? 1 : x < 0 ? -1 : 0
}

// Distance from the arm's centerline: shoulder to elbow to past the wrist.
@(private = "file")
arm_from_chain :: proc(s: ^Rig_Arm_Socket, point: [3]f32) -> f32 {
	elbow := s.center + s.axis * s.length
	upper := rig_distance(point, rig_closest_on_segment(point, s.center, elbow))
	forearm := s.axis
	reach := s.length
	if wrist, ok := s.wrist.?; ok {
		if rig_distance_sq(wrist, elbow) > 1e-8 {
			forearm = rig_normalize(wrist - elbow)
		}
		reach = rig_distance(wrist, elbow) + s.radius * 4
	}
	return min(upper, rig_distance(point, rig_closest_on_segment(point, elbow, elbow + forearm * reach)))
}

@(private = "file")
arm_reach :: proc(s: ^Rig_Arm_Socket, point: [3]f32) -> f32 {
	return arm_from_chain(s, point) / max(s.radius, s.height * 0.025)
}

// Outward and level across the body.
@(private = "file")
arm_lateral :: proc(s: ^Rig_Arm_Socket) -> [3]f32 {
	flat := [3]f32{s.axis.x, 0, s.axis.z}
	if rig_length_sq(flat) > 0.04 {
		return rig_normalize(flat)
	}
	outward := abs(s.center.x - s.armpit.x) > 1e-6 ? s.center.x - s.armpit.x : s.axis.x
	return {outward < 0 ? -1 : 1, 0, 0}
}

// How far a point lies out from the joint (ArmSocket.Forward).
rig_arm_socket_forward :: proc(s: ^Rig_Arm_Socket, point: [3]f32) -> f32 {
	offset := point - s.center
	return min(rig_dot(offset, arm_lateral(s)), rig_dot(offset, s.axis) + s.radius * 1.5)
}

// How much of a point belongs to the arm (ArmSocket.Support).
rig_arm_socket_support :: proc(s: ^Rig_Arm_Socket, point: [3]f32, detached := false) -> f32 {
	offset := point - s.center
	along := rig_dot(offset, s.axis)
	beyond := rig_smooth((along / s.length - 0.7) / 0.3)
	if beyond > 0 && !detached {
		beyond *= 1 - rig_smooth((arm_reach(s, point) - 1.6) / 0.7)
	}
	if beyond >= 1 {
		return 1
	}
	radial := rig_length(offset - s.axis * along)
	breadth := max(s.radius, s.girth)
	support := rig_smooth((rig_arm_socket_forward(s, point) / breadth + 0.6) / 1.2) * (1 - rig_smooth((radial / s.radius - 1.6) / 0.7))
	support += (1 - support) * beyond
	if support <= 0 {
		return 0
	}
	lateral := [2]f32{s.axis.x, s.axis.y}
	if v2_dot(lateral, lateral) > 1e-6 {
		bisector := v2_normalize(lateral) - [2]f32{0, 1}
		if v2_dot(bisector, bisector) > 1e-6 {
			bisector = v2_normalize(bisector)
			outward := abs(s.axis.x) > 0.2 ? s.axis.x : s.center.x - s.armpit.x
			torso := [2]f32{bisector.y, -bisector.x}
			if torso.x * outward > 0 {
				torso = -torso
			}
			from_apex := [2]f32{point.x - s.armpit.x, point.y - s.armpit.y}
			inward := v2_dot(from_apex, torso)
			past := v2_dot(from_apex, bisector) + 0.5 * max(0, inward - s.radius * 0.3)
			flank := rig_smooth(past / (s.radius * 0.3)) * rig_smooth((inward / s.radius + 0.15) / 0.3)
			support *= 1 - flank * (1 - beyond)
			if support <= 0 {
				return 0
			}
		}
	}
	target := s.center + s.axis * max(along, 0)
	open := rig_silhouette_open_length(s.silhouette, {point.x, point.y}, {target.x, target.y})
	separated := rig_smooth((open / s.radius - 0.1) / 0.3) * (1 - beyond)
	return support * (1 - separated)
}

// How far a point lies out along the arm itself (ArmSocket.Beyond).
rig_arm_socket_beyond :: proc(s: ^Rig_Arm_Socket, point: [3]f32) -> f32 {
	along := rig_dot(point - s.center, s.axis)
	return rig_arm_socket_support(s, point) * rig_smooth((along / s.radius - 0.5) / 1.5) * (1 - rig_smooth((arm_reach(s, point) - 1.6) / 0.7))
}

// The shoulder girdle's share (ArmSocket.Girdle).
rig_arm_socket_girdle :: proc(s: ^Rig_Arm_Socket, point: [3]f32) -> f32 {
	along := rig_dot(point - s.center, s.axis)
	reach := min(1 - rig_smooth((along / s.radius - 0.5) / 1.5), 1 - rig_smooth((along / s.length - 0.12) / 0.23))
	return reach * rig_smooth((point.y - s.armpit.y) / s.radius + 0.25)
}

// ArmSocket.Level: shoulders are level; the lower of two sockets rises to
// the other when they differ by more than 3% of the height.
rig_arm_socket_level :: proc(left, right: Maybe(Rig_Arm_Socket), left_elbow, right_elbow: [3]f32, height: f32) -> (Maybe(Rig_Arm_Socket), Maybe(Rig_Arm_Socket)) {
	l, has_left := left.?
	r, has_right := right.?
	if !has_left || !has_right {
		return left, right
	}
	gap := l.center.y - r.center.y
	if abs(gap) <= height * 0.03 {
		return left, right
	}
	if gap > 0 {
		return left, arm_raise(r, gap, right_elbow)
	}
	return arm_raise(l, -gap, left_elbow), right
}

@(private = "file")
arm_raise :: proc(s: Rig_Arm_Socket, by: f32, elbow: [3]f32) -> Rig_Arm_Socket {
	center := s.center + [3]f32{0, by, 0}
	direction := elbow - center
	if rig_length_sq(direction) < 1e-8 {
		return s
	}
	out := s
	out.armpit = s.armpit + [3]f32{0, by, 0}
	out.center = center
	out.axis = rig_normalize(direction)
	out.length = rig_length(direction)
	return out
}

// ArmSocket.Measure: the armpit from the open space below the arm, the
// joint on the arm's centerline above it. nil when the silhouette shows none.
rig_arm_socket_measure :: proc(meshes: []Rig_Mesh_Part, shoulder, elbow: [3]f32, center_x, height: f32, allocator := context.allocator) -> Maybe(Rig_Arm_Socket) {
	sign := sign_of(shoulder.x - center_x)
	if sign == 0 || height <= 0 {
		return nil
	}
	cell := height / 360
	reach := abs(elbow.x - center_x)
	left := min(center_x, center_x + sign * (reach + height * 0.08))
	bottom := shoulder.y - height * 0.3
	window := rig_silhouette_make(meshes, left, bottom, reach + height * 0.08, height * 0.45, cell, allocator)
	nx := window.columns
	medial := sign > 0 ? -1 : 1
	limit := int(height * 0.3 / cell)
	member := make([]bool, window.columns * window.rows, context.temp_allocator)
	for y in 0 ..< window.rows {
		for x in 0 ..< window.columns {
			if rig_silhouette_filled(window, x, y) {
				continue
			}
			lateral := sign * (left + (f32(x) + 0.5) * cell - center_x)
			if lateral < height * 0.03 || lateral > reach {
				continue
			}
			inward := 1
			for inward <= limit && !rig_silhouette_filled(window, x + medial * inward, y) && sign * (left + (f32(x + medial * inward) + 0.5) * cell - center_x) > 0 {
				inward += 1
			}
			if !rig_silhouette_filled(window, x + medial * inward, y) {
				continue
			}
			upward := 1
			for upward <= limit && y + upward < window.rows && !rig_silhouette_filled(window, x, y + upward) {
				upward += 1
			}
			member[x + nx * y] = rig_silhouette_filled(window, x, y + upward)
		}
	}
	all := rig_silhouette_regions(window, member, context.temp_allocator)
	regions := make([dynamic][dynamic]i32, 0, len(all), context.temp_allocator)
	for r in all {
		if len(r) >= 40 {
			append(&regions, r)
		}
	}
	along := [2]f32{elbow.x - shoulder.x, elbow.y - shoulder.y}
	if v2_dot(along, along) < 1e-8 {
		return nil
	}
	opening := v2_normalize(along) - [2]f32{0, 1}
	if v2_dot(opening, opening) < 1e-4 {
		return nil
	}
	opening = v2_normalize(opening)
	apex_of :: proc(region: [dynamic]i32, nx: int, opening: [2]f32) -> int {
		best, value := -1, math.INF_F32
		for i in region {
			v := f32(int(i) % nx) * opening.x + f32(int(i) / nx) * opening.y
			if v < value {
				value = v
				best = int(i)
			}
		}
		return best
	}
	for i := len(regions) - 1; i >= 0; i -= 1 {
		if bottom + f32(apex_of(regions[i], nx, opening) / nx + 1) * cell > shoulder.y + height * 0.02 {
			ordered_remove(&regions, i)
		}
	}
	if len(regions) == 0 {
		return nil
	}
	owner := make([]i32, nx * window.rows, context.temp_allocator)
	for &o in owner {
		o = -1
	}
	for r, k in regions {
		for i in r {
			owner[i] = i32(k)
		}
	}
	gap := 0
	for r, k in regions {
		if len(r) > len(regions[gap]) {
			gap = k
		}
	}
	for _ in 0 ..< 4 {
		// The top filled-out row of each column, columns in first-seen order.
		columns := make([dynamic][2]int, 0, 32, context.temp_allocator)
		column_at := make(map[int]int, 32, context.temp_allocator)
		for i in regions[gap] {
			x, y := int(i) % nx, int(i) / nx
			if at, ok := column_at[x]; ok {
				columns[at].y = max(columns[at].y, y)
			} else {
				column_at[x] = len(columns)
				append(&columns, [2]int{x, y})
			}
		}
		votes := make([dynamic][2]int, 0, 4, context.temp_allocator) // region, count
		for c in columns {
			x, y := c.x, c.y
			up := y + 1
			for up < window.rows && rig_silhouette_filled(window, x, up) {
				up += 1
			}
			if up >= window.rows || up - y > limit {
				continue
			}
			above := int(owner[x + nx * up])
			if above >= 0 && above != gap {
				found := false
				for &v in votes {
					if v.x == above {
						v.y += 1
						found = true
					}
				}
				if !found {
					append(&votes, [2]int{above, 1})
				}
			}
		}
		if len(votes) == 0 {
			break
		}
		best := 0
		for v, k in votes {
			if v.y > votes[best].y {
				best = k
			}
		}
		gap = votes[best].x
	}
	apex := apex_of(regions[gap], nx, opening)
	armpit := [2]f32{left + (f32(apex % nx) + 0.5 + f32(medial) * 0.5) * cell, bottom + f32(apex / nx + 1) * cell}
	if sign * (armpit.x - center_x) < height * 0.04 || sign * (armpit.x - center_x) > height * 0.22 {
		return nil
	}
	center := armpit
	axis: [2]f32
	radius: f32
	target := [2]f32{elbow.x, elbow.y}
	for pass in 0 ..< 3 {
		axis = target - (pass == 0 ? [2]f32{shoulder.x, shoulder.y} : center)
		if v2_dot(axis, axis) < 1e-8 {
			return nil
		}
		axis = v2_normalize(axis)
		normal := [2]f32{-axis.y, axis.x}
		if v2_dot(normal, {sign, 1}) < 0 {
			normal = -normal
		}
		steps, open, last := 0, 0, 0
		for open < 3 && steps < limit {
			steps += 1
			if rig_silhouette_inside(window, armpit + normal * (f32(steps) * cell)) {
				open = 0
				last = steps
			} else {
				open += 1
			}
		}
		radius = f32(last) * cell * 0.5
		if radius < height * 0.0125 || radius > height * 0.1 {
			return nil
		}
		center = armpit + normal * radius
		for sign * (center.x - armpit.x) > 0 && axis.y < -0.05 {
			next := center - axis * cell
			if !rig_silhouette_inside(window, next) || !rig_silhouette_inside(window, next + [2]f32{0, 1} * radius * 0.9) {
				break
			}
			outer := 0
			for outer < limit && rig_silhouette_inside(window, next + normal * (f32(outer + 1) * cell)) {
				outer += 1
			}
			if outer < limit {
				next += normal * rig_clamp(f32(outer) * cell - radius, -cell, cell)
			}
			if !rig_silhouette_inside(window, next) || !rig_silhouette_inside(window, next + [2]f32{0, 1} * radius * 0.9) {
				break
			}
			center = next
		}
	}
	depth, has_depth := rig_silhouette_depth(window, center)
	if !has_depth {
		depth = shoulder.z
	}
	direction := elbow - [3]f32{center.x, center.y, depth}
	if rig_length_sq(direction) < 1e-8 {
		return nil
	}
	return Rig_Arm_Socket {
		armpit = {armpit.x, armpit.y, depth},
		center = {center.x, center.y, depth},
		axis = rig_normalize(direction),
		radius = radius,
		length = rig_length(direction),
		silhouette = window,
		height = height,
	}
}

// A measured leg socket: the crotch, the leg's axis, the thigh's radius, the
// side (+1 left) and the line between the knees (LegSocket).
Rig_Leg_Socket :: struct {
	crotch: [3]f32,
	axis:   [3]f32,
	radius: f32,
	side:   f32,
	divide: [2]f32,
}

LEG_RISE :: f32(50 * math.PI / 180)

@(private = "file")
leg_support :: proc(s: ^Rig_Leg_Socket, point: [3]f32) -> (support, depth: f32) {
	down := [2]f32{s.axis.x, s.axis.y}
	if v2_dot(down, down) < 1e-6 {
		return 1, 0
	}
	down = v2_normalize(down)
	outward := [2]f32{-down.y, down.x}
	if outward.x * s.side < 0 {
		outward = -outward
	}
	below := outward * libc.cos(LEG_RISE) + down * libc.sin(LEG_RISE)
	depth = v2_dot({point.x - s.crotch.x, point.y - s.crotch.y}, below)
	crest := 1 - rig_smooth(((point.y - s.crotch.y) / s.radius - 1.2) / 0.6)
	return rig_smooth(depth / s.radius + 0.5) * crest * rig_leg_socket_inner(s, point), depth
}

rig_leg_socket_support :: proc(s: ^Rig_Leg_Socket, point: [3]f32) -> f32 {
	support, _ := leg_support(s, point)
	return support
}

rig_leg_socket_beyond :: proc(s: ^Rig_Leg_Socket, point: [3]f32) -> f32 {
	support, depth := leg_support(s, point)
	return support * rig_smooth(depth / s.radius - 0.5)
}

rig_leg_socket_inner :: proc(s: ^Rig_Leg_Socket, point: [3]f32) -> f32 {
	offset := [2]f32{point.x - s.crotch.x, point.y - s.crotch.y}
	return rig_smooth(s.side * (s.divide.x * offset.y - s.divide.y * offset.x) / (s.radius * 0.3) + 0.5)
}

@(private = "file")
leg_between :: proc(crotch, knee, other_knee: [3]f32) -> [2]f32 {
	down := [2]f32{(knee.x + other_knee.x) * 0.5 - crotch.x, (knee.y + other_knee.y) * 0.5 - crotch.y}
	return v2_dot(down, down) < 1e-8 || down.y >= 0 ? [2]f32{0, -1} : v2_normalize(down)
}

// LegSocket.FromSections: touching thighs are two contours until they merge
// into the pelvis, and the crotch is where that happens.
rig_leg_socket_from_sections :: proc(surface: ^Rig_Character, hip, knee, other_knee: [3]f32, center_x, height: f32) -> Maybe(Rig_Leg_Socket) {
	side := sign_of(hip.x - center_x)
	if side == 0 || height <= 0 || hip.y <= knee.y {
		return nil
	}
	step := height * 0.005
	lowest := knee.y + (hip.y - knee.y) * 0.55
	mirrored := 2 * center_x - hip.x
	Pair :: struct {
		own, other: Rig_Section,
	}
	legs_at :: proc(surface: ^Rig_Character, y: f32, hip: [3]f32, center_x, height, mirrored, side: f32) -> Maybe(Pair) {
		all := rig_mesh_sections_cut(surface, {center_x, y, hip.z}, {0, 1, 0}, height * 0.45, height * 1e-5, context.temp_allocator)
		own, other: Rig_Section
		own_d, other_d := math.INF_F32, math.INF_F32
		own_i := -1
		for s, i in all {
			if !(s.area > height * height * 0.0012 && s.area < height * height * 0.062) {
				continue
			}
			d := abs(s.center.x - hip.x)
			if d < height * 0.08 && d < own_d {
				own_d = d
				own = s
				own_i = i
			}
		}
		if own_i < 0 {
			return nil
		}
		found := false
		for s, i in all {
			if !(s.area > height * height * 0.0012 && s.area < height * height * 0.062) || i == own_i {
				continue
			}
			d := abs(s.center.x - mirrored)
			if d < height * 0.08 && d < other_d {
				other_d = d
				other = s
				found = true
			}
		}
		if !found {
			return nil
		}
		apart := (own.center.x - other.center.x) * side
		widths := math.sqrt(own.area / math.PI) + math.sqrt(other.area / math.PI)
		if apart < widths * 0.6 {
			return nil
		}
		return Pair{own, other}
	}
	above: Maybe(Pair)
	merged := false
	for y := hip.y + height * 0.03; y >= lowest; y -= step {
		legs := legs_at(surface, y, hip, center_x, height, mirrored, side)
		found, has := legs.?
		if !has {
			merged = true
		} else if !merged {
			return nil
		}
		if _, had := above.?; has && had {
			own := math.sqrt(found.own.area / math.PI)
			other := math.sqrt(found.other.area / math.PI)
			x := (found.own.center.x - side * own + found.other.center.x + side * other) * 0.5
			crotch := [3]f32{x, y + step * 1.5, found.own.center.z}
			return Rig_Leg_Socket{crotch, rig_normalize(knee - hip), own, side, leg_between(crotch, knee, other_knee)}
		}
		above = legs
	}
	return nil
}

// LegSocket.Measure: the crotch from the top of the open space between the
// legs, the thigh's thickness just below it.
rig_leg_socket_measure :: proc(meshes: []Rig_Mesh_Part, hip, knee, other_knee: [3]f32, center_x, height: f32) -> Maybe(Rig_Leg_Socket) {
	side := sign_of(hip.x - center_x)
	if side == 0 || height <= 0 || hip.y <= knee.y {
		return nil
	}
	cell := height / 360
	reach := height * 0.3
	bottom := knee.y
	window := rig_silhouette_make(meshes, center_x - reach, bottom, reach * 2, hip.y + height * 0.1 - bottom, cell, context.temp_allocator)
	limit := int(reach / cell)
	member := make([]bool, window.columns * window.rows, context.temp_allocator)
	for y in 0 ..< window.rows {
		cells: for x in 0 ..< window.columns {
			if rig_silhouette_filled(window, x, y) || abs(window.left + (f32(x) + 0.5) * cell - center_x) > height * 0.12 {
				continue
			}
			for direction in ([2]int{-1, 1}) {
				steps := 1
				for steps <= limit && !rig_silhouette_filled(window, x + direction * steps, y) {
					steps += 1
				}
				if !rig_silhouette_filled(window, x + direction * steps, y) {
					continue cells
				}
			}
			upward := 1
			for upward <= limit && y + upward < window.rows && !rig_silhouette_filled(window, x, y + upward) {
				upward += 1
			}
			member[x + window.columns * y] = rig_silhouette_filled(window, x, y + upward)
		}
	}
	gaps := rig_silhouette_regions(window, member, context.temp_allocator)
	// Gaps of 20 cells or more, highest top first (stable).
	Gap :: struct {
		index, top: int,
	}
	ranked := make([dynamic]Gap, 0, len(gaps), context.temp_allocator)
	for g, i in gaps {
		if len(g) < 20 {
			continue
		}
		top := 0
		for c in g {
			top = max(top, int(c) / window.columns)
		}
		at := len(ranked)
		for at > 0 && ranked[at - 1].top < top {
			at -= 1
		}
		inject_at(&ranked, at, Gap{i, top})
	}
	found: Maybe([2]f32)
	for r in ranked {
		sum, n := 0, 0
		for c in gaps[r.index] {
			if int(c) / window.columns == r.top {
				sum += int(c) % window.columns
				n += 1
			}
		}
		candidate := [2]f32{window.left + (f32(f64(sum) / f64(n)) + 0.5) * cell, bottom + f32(r.top + 1) * cell}
		if candidate.y > hip.y + height * 0.06 || abs(candidate.x - center_x) > height * 0.06 {
			continue
		}
		if candidate.y >= knee.y + (hip.y - knee.y) * 0.55 {
			found = candidate
		}
		break
	}
	crotch, has := found.?
	if !has {
		return nil
	}
	start := [2]f32{crotch.x, crotch.y - height * 0.015}
	steps, open, first, last := 0, 0, 0, 0
	for steps < limit && !rig_silhouette_inside(window, start + [2]f32{side * f32(steps) * cell, 0}) {
		steps += 1
	}
	first = steps
	for open < 3 && steps < limit {
		if rig_silhouette_inside(window, start + [2]f32{side * f32(steps) * cell, 0}) {
			open = 0
			last = steps
		} else {
			open += 1
		}
		steps += 1
	}
	radius := f32(last - first + 1) * cell * 0.5
	if radius < height * 0.02 || radius > height * 0.14 {
		return nil
	}
	axis := knee - hip
	if rig_length_sq(axis) < 1e-8 {
		return nil
	}
	depth, has_depth := rig_silhouette_depth(window, start + [2]f32{side * radius, 0})
	if !has_depth {
		depth = hip.z
	}
	apex := [3]f32{crotch.x, crotch.y, depth}
	return Rig_Leg_Socket{apex, rig_normalize(axis), radius, side, leg_between(apex, knee, other_knee)}
}
