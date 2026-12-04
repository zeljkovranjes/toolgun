package draco

import "base:intrinsics"
import "core:math"

// ---- traversal ----------------------------------------------------------------

// Visits the group's table face by face as the encoder did, numbering each
// vertex's value on first sight and recording the point it stands for.
@(private)
traverse :: proc(d: ^Decoder, g: ^Group) {
	t := g.table
	enc := g.encoding
	faces := len(t.corner_to_vertex) / 3
	vertices := len(t.vertex_corners)
	enc.value_to_corner = make([dynamic]i32, 0, vertices, context.temp_allocator)
	enc.count = 0
	points := make([dynamic]i32, 0, vertices, context.temp_allocator)
	face_seen := make([]bool, faces, context.temp_allocator)
	vertex_seen := make([]bool, vertices, context.temp_allocator)
	visit :: proc(d: ^Decoder, enc: ^Encoding_Data, points: ^[dynamic]i32, seen: []bool, v, corner: i32) {
		if v < 0 || seen[v] {
			return
		}
		seen[v] = true
		append(points, d.corner_to_point[corner])
		append(&enc.value_to_corner, corner)
		enc.vertex_to_value[v] = i32(enc.count)
		enc.count += 1
	}
	face_done :: proc(seen: []bool, c: i32) -> bool {
		return c < 0 || seen[c / 3]
	}
	if g.traversal == 0 {
		stack := make([dynamic]i32, context.temp_allocator)
		for f in 0 ..< faces {
			start := i32(3 * f)
			if face_seen[f] {
				continue
			}
			clear(&stack)
			append(&stack, start)
			visit(d, enc, &points, vertex_seen, vertex(t, next(start)), next(start))
			visit(d, enc, &points, vertex_seen, vertex(t, previous(start)), previous(start))
			for len(stack) > 0 {
				c := stack[len(stack) - 1]
				if face_done(face_seen, c) {
					pop(&stack)
					continue
				}
				for {
					face_seen[c / 3] = true
					v := vertex(t, c)
					if !vertex_seen[v] {
						boundary := on_boundary(t, v)
						visit(d, enc, &points, vertex_seen, v, c)
						if !boundary {
							c = right_corner(t, c)
							continue
						}
					}
					r, l := right_corner(t, c), left_corner(t, c)
					if face_done(face_seen, r) {
						if face_done(face_seen, l) {
							pop(&stack)
							break
						}
						c = l
					} else if face_done(face_seen, l) {
						c = r
					} else {
						stack[len(stack) - 1] = l
						append(&stack, r)
						break
					}
				}
			}
		}
	} else {
		// Max prediction degree: corners whose tip has more known
		// neighbours go first.
		degree := make([]i32, vertices, context.temp_allocator)
		stacks: [3][dynamic]i32
		for &s in stacks {
			s = make([dynamic]i32, context.temp_allocator)
		}
		best := 0
		priority :: proc(t: ^Corner_Table, seen: []bool, degree: []i32, c: i32) -> int {
			v := vertex(t, c)
			if seen[v] {
				return 0
			}
			degree[v] += 1
			return degree[v] > 1 ? 1 : 2
		}
		for f in 0 ..< faces {
			start := i32(3 * f)
			append(&stacks[0], start)
			best = 0
			visit(d, enc, &points, vertex_seen, vertex(t, next(start)), next(start))
			visit(d, enc, &points, vertex_seen, vertex(t, previous(start)), previous(start))
			visit(d, enc, &points, vertex_seen, vertex(t, start), start)
			for {
				c: i32 = -1
				for i in best ..< 3 {
					if len(stacks[i]) > 0 {
						c = pop(&stacks[i])
						best = i
						break
					}
				}
				if c < 0 {
					break
				}
				if face_seen[c / 3] {
					continue
				}
				for {
					face_seen[c / 3] = true
					visit(d, enc, &points, vertex_seen, vertex(t, c), c)
					r, l := right_corner(t, c), left_corner(t, c)
					r_done, l_done := face_done(face_seen, r), face_done(face_seen, l)
					if !l_done {
						p := priority(t, vertex_seen, degree, l)
						if r_done && p <= best {
							c = l
							continue
						}
						append(&stacks[p], l)
						best = min(best, p)
					}
					if !r_done {
						p := priority(t, vertex_seen, degree, r)
						if p <= best {
							c = r
							continue
						}
						append(&stacks[p], r)
						best = min(best, p)
					}
					break
				}
			}
		}
	}
	g.point_ids = points[:]
}

// ---- values -------------------------------------------------------------------

@(private)
Transform :: struct {
	octahedral: bool,
	// Wrap.
	minimum:    i32,
	maximum:    i32,
	span:       i32,
	// Octahedral.
	oct:        Octahedron,
}

@(private)
Scheme :: struct {
	method:      i8,
	transform:   Transform,
	// Constrained multi-parallelogram: crease flags by parallelogram count.
	creases:     [4][]bool,
	// Portable texture coordinates.
	orientations: [dynamic]bool,
	// Geometric normals.
	flips:       Bit_Decoder,
}

@(private)
PREDICTION_NONE :: -2
@(private)
PREDICTION_DIFFERENCE :: 0
@(private)
PREDICTION_PARALLELOGRAM :: 1
@(private)
PREDICTION_MULTI_PARALLELOGRAM :: 2
@(private)
PREDICTION_TEX_COORDS_DEPRECATED :: 3
@(private)
PREDICTION_CONSTRAINED_MULTI_PARALLELOGRAM :: 4
@(private)
PREDICTION_TEX_COORDS_PORTABLE :: 5
@(private)
PREDICTION_GEOMETRIC_NORMAL :: 6

@(private)
decode_values :: proc(d: ^Decoder, g: ^Group, k: int) -> string {
	a := &d.attributes[k]
	b := d.buffer
	n := len(g.point_ids)
	a.value_count = n
	if a.coding == 0 {
		// Raw values of the attribute's type.
		size := type_size(a.data_type)
		if size == 0 || b.pos + n * a.components * size > len(b.data) {
			return "Draco: the stream ends in raw attribute values"
		}
		a.values = make([]f32, n * a.components, context.temp_allocator)
		for &v in a.values {
			v = raw_value(b.data[b.pos:], a.data_type)
			b.pos += size
		}
		return ""
	}
	bad :: "Draco: corrupt attribute values"
	method, ok := read_i8(b)
	if !ok || method < PREDICTION_NONE || method > PREDICTION_GEOMETRIC_NORMAL || method == -1 {
		return bad
	}
	scheme := Scheme {
		method = method,
	}
	if method != PREDICTION_NONE {
		transform, t_ok := read_i8(b)
		if !t_ok {
			return bad
		}
		switch {
		case a.coding == 3 && transform == 3:
			scheme.transform.octahedral = true
		case a.coding == 3:
			return "Draco: normals use the legacy octahedron transform (bitstreams before 2.0), which is not read"
		case transform != 1:
			return bad
		}
		if method == PREDICTION_TEX_COORDS_DEPRECATED {
			return "Draco: the deprecated texture-coordinate prediction (bitstreams before 2.0) is not read"
		}
		// Mesh schemes need a mesh; an octahedral transform pairs only with
		// geometric normals; anything else falls back to differences.
		mesh_scheme := method >= PREDICTION_PARALLELOGRAM && d.edgebreaker != nil
		if !mesh_scheme || (scheme.transform.octahedral && method != PREDICTION_GEOMETRIC_NORMAL) {
			scheme.method = PREDICTION_DIFFERENCE
		}
	}
	components := a.coding == 3 ? 2 : a.components
	count := n * components
	a.portable = make([]i32, count, context.temp_allocator)
	compressed, c_ok := read_u8(b)
	if !c_ok {
		return bad
	}
	raw := transmute([]u32)a.portable
	if compressed > 0 {
		if !decode_symbols(b, count, components, raw) {
			return bad
		}
	} else {
		size, s_ok := read_u8(b)
		if !s_ok || size == 0 || size > 4 || b.pos + count * int(size) > len(b.data) {
			return bad
		}
		for &v in raw {
			v = 0
			for byte_index in 0 ..< int(size) {
				v |= u32(b.data[b.pos + byte_index]) << u32(8 * byte_index)
			}
			b.pos += int(size)
		}
	}
	if count > 0 && !(scheme.method != PREDICTION_NONE && scheme.transform.octahedral) {
		for &v in a.portable {
			v = signed(u32(v))
		}
	}
	if scheme.method == PREDICTION_NONE {
		return ""
	}
	if !decode_prediction_data(b, &scheme, len(d.corner_to_point), n) {
		return bad
	}
	if count > 0 && !predict(d, g, a, &scheme, components) {
		return "Draco: attribute prediction failed"
	}
	return ""
}

@(private)
type_size :: proc(t: Data_Type) -> int {
	switch t {
	case .Int8, .Uint8, .Bool:
		return 1
	case .Int16, .Uint16:
		return 2
	case .Int32, .Uint32, .Float32:
		return 4
	case .Int64, .Uint64, .Float64:
		return 8
	case .Invalid:
	}
	return 0
}

@(private)
raw_value :: proc(p: []byte, t: Data_Type) -> f32 {
	load :: #force_inline proc(p: []byte, $T: typeid) -> T {
		return intrinsics.unaligned_load((^T)(raw_data(p)))
	}
	switch t {
	case .Int8:
		return f32(i8(p[0]))
	case .Uint8, .Bool:
		return f32(p[0])
	case .Int16:
		return f32(load(p, i16le))
	case .Uint16:
		return f32(load(p, u16le))
	case .Int32:
		return f32(load(p, i32le))
	case .Uint32:
		return f32(load(p, u32le))
	case .Int64:
		return f32(load(p, i64le))
	case .Uint64:
		return f32(load(p, u64le))
	case .Float32:
		return f32(load(p, f32le))
	case .Float64:
		return f32(load(p, f64le))
	case .Invalid:
	}
	return 0
}

@(private)
decode_transform :: proc(b: ^Buffer, t: ^Transform) -> bool {
	if t.octahedral {
		max_value := read_le(b, i32le) or_return
		read_le(b, i32le) or_return // centre
		if max_value <= 0 || max_value % 2 == 0 {
			return false
		}
		bits := 32 - int(intrinsics.count_leading_zeros(u32(max_value)))
		if bits < 2 || bits > 30 {
			return false
		}
		t.oct = octahedron(bits)
		return true
	}
	t.minimum = i32(read_le(b, i32le) or_return)
	t.maximum = i32(read_le(b, i32le) or_return)
	if t.minimum > t.maximum || i64(t.maximum) - i64(t.minimum) >= i64(max(i32)) {
		return false
	}
	t.span = t.maximum - t.minimum + 1
	return true
}

@(private)
decode_prediction_data :: proc(b: ^Buffer, s: ^Scheme, corners, values: int) -> bool {
	switch s.method {
	case PREDICTION_CONSTRAINED_MULTI_PARALLELOGRAM:
		for i in 0 ..< 4 {
			n := int(read_varint32(b) or_return)
			if n > corners {
				return false
			}
			if n > 0 {
				s.creases[i] = make([]bool, n, context.temp_allocator)
				bits: Bit_Decoder
				start_bit_decoder(&bits, b) or_return
				for &c in s.creases[i] {
					c = read_bit(&bits)
				}
			}
		}
	case PREDICTION_TEX_COORDS_PORTABLE:
		n := int(read_le(b, i32le) or_return)
		if n < 0 || n > values * 2 {
			return false
		}
		s.orientations = make([dynamic]bool, n, context.temp_allocator)
		bits: Bit_Decoder
		start_bit_decoder(&bits, b) or_return
		last := true
		for i in 0 ..< n {
			if !read_bit(&bits) {
				last = !last
			}
			s.orientations[i] = last
		}
	}
	decode_transform(b, &s.transform) or_return
	if s.method == PREDICTION_GEOMETRIC_NORMAL {
		start_bit_decoder(&s.flips, b) or_return
	}
	return true
}

// pred + corr, wrapped or turned back onto the octahedron.
@(private)
original :: proc(t: ^Transform, pred, corr, out: []i32) {
	if t.octahedral {
		out[0], out[1] = octahedral_original(t.oct, {pred[0], pred[1]}, {corr[0], corr[1]})
		return
	}
	for i in 0 ..< len(out) {
		p := clamp(pred[i], t.minimum, t.maximum)
		v := i64(p) + i64(corr[i])
		if v > i64(t.maximum) {
			v -= i64(t.span)
		} else if v < i64(t.minimum) {
			v += i64(t.span)
		}
		out[i] = i32(v)
	}
}

// Runs a prediction scheme over the portable values in place: each entry
// holds its correction until its value is computed from earlier ones.
@(private)
predict :: proc(d: ^Decoder, g: ^Group, a: ^Attr, s: ^Scheme, nc: int) -> bool {
	data := a.portable
	n := len(data) / nc
	t := &s.transform
	zero: [16]i32
	pred: [16]i32
	if s.method == PREDICTION_DIFFERENCE {
		original(t, zero[:nc], data[:nc], data[:nc])
		for i in 1 ..< n {
			original(t, data[(i - 1) * nc:][:nc], data[i * nc:][:nc], data[i * nc:][:nc])
		}
		return true
	}
	e := d.edgebreaker
	table := &e.table
	enc := &e.pos_encoding
	for &ad in e.attributes {
		if ad.decoder == a.group {
			enc = &ad.encoding
			if ad.connectivity_used {
				table = &ad.table
			}
			break
		}
	}
	value_to_corner := enc.value_to_corner[:]
	vertex_to_value := enc.vertex_to_value
	if len(value_to_corner) * nc > len(data) {
		return false
	}
	// A parallelogram over the opposite face: next + previous - opposite,
	// when all three come before entry.
	parallelogram :: proc(table: ^Corner_Table, vertex_to_value: []i32, data: []i32, nc: int, entry: int, c: i32, out: []i32) -> bool {
		oc := opposite(table, c)
		if oc < 0 {
			return false
		}
		vo := int(vertex_to_value[vertex(table, oc)])
		vn := int(vertex_to_value[vertex(table, next(oc))])
		vp := int(vertex_to_value[vertex(table, previous(oc))])
		if vo >= entry || vn >= entry || vp >= entry {
			return false
		}
		for k in 0 ..< nc {
			out[k] = i32(i64(data[vn * nc + k]) + i64(data[vp * nc + k]) - i64(data[vo * nc + k]))
		}
		return true
	}
	switch s.method {
	case PREDICTION_PARALLELOGRAM:
		original(t, zero[:nc], data[:nc], data[:nc])
		for p in 1 ..< len(value_to_corner) {
			dst := data[p * nc:][:nc]
			if parallelogram(table, vertex_to_value, data, nc, p, value_to_corner[p], pred[:nc]) {
				original(t, pred[:nc], dst, dst)
			} else {
				original(t, data[(p - 1) * nc:][:nc], dst, dst)
			}
		}
	case PREDICTION_MULTI_PARALLELOGRAM:
		original(t, zero[:nc], data[:nc], data[:nc])
		one: [16]i32
		for p in 1 ..< len(value_to_corner) {
			start := value_to_corner[p]
			c := start
			used := 0
			sum: [16]u32
			for c >= 0 {
				if parallelogram(table, vertex_to_value, data, nc, p, c, one[:nc]) {
					for k in 0 ..< nc {
						sum[k] += u32(one[k])
					}
					used += 1
				}
				c = swing_right(table, c)
				if c == start {
					break
				}
			}
			dst := data[p * nc:][:nc]
			if used == 0 {
				original(t, data[(p - 1) * nc:][:nc], dst, dst)
			} else {
				for k in 0 ..< nc {
					pred[k] = i32(sum[k]) / i32(used)
				}
				original(t, pred[:nc], dst, dst)
			}
		}
	case PREDICTION_CONSTRAINED_MULTI_PARALLELOGRAM:
		original(t, zero[:nc], data[:nc], data[:nc])
		preds: [4][16]i32
		crease_at: [4]int
		for p in 1 ..< len(value_to_corner) {
			start := value_to_corner[p]
			c := start
			count := 0
			first_pass := true
			for c >= 0 {
				if parallelogram(table, vertex_to_value, data, nc, p, c, preds[count][:nc]) {
					count += 1
					if count == 4 {
						break
					}
				}
				c = first_pass ? swing_left(table, c) : swing_right(table, c)
				if c == start {
					break
				}
				if c < 0 && first_pass {
					first_pass = false
					c = swing_right(table, start)
				}
			}
			used := 0
			sum: [16]u32
			if count > 0 {
				ctx := count - 1
				for i in 0 ..< count {
					at := crease_at[ctx]
					crease_at[ctx] += 1
					if at >= len(s.creases[ctx]) {
						return false
					}
					if !s.creases[ctx][at] {
						used += 1
						for k in 0 ..< nc {
							sum[k] += u32(preds[i][k])
						}
					}
				}
			}
			dst := data[p * nc:][:nc]
			if used == 0 {
				original(t, data[(p - 1) * nc:][:nc], dst, dst)
			} else {
				for k in 0 ..< nc {
					pred[k] = i32(sum[k]) / i32(used)
				}
				original(t, pred[:nc], dst, dst)
			}
		}
	case PREDICTION_TEX_COORDS_PORTABLE:
		if nc != 2 {
			return false
		}
		position := position_attribute(d)
		if position == nil {
			return false
		}
		for p in 0 ..< len(value_to_corner) {
			if !predict_uv(table, vertex_to_value, value_to_corner[p], data, p, g.point_ids, position, &s.orientations, pred[:2]) {
				return false
			}
			dst := data[p * 2:][:2]
			original(t, pred[:2], dst, dst)
		}
	case PREDICTION_GEOMETRIC_NORMAL:
		if nc != 2 || !t.octahedral {
			return false
		}
		position := position_attribute(d)
		if position == nil {
			return false
		}
		for p in 0 ..< len(value_to_corner) {
			normal := predict_normal(table, vertex_to_value, value_to_corner[p], g.point_ids, position)
			normal = canonicalize(t.oct, normal)
			if read_bit(&s.flips) {
				normal = -normal
			}
			ps, pt := integer_to_octahedral(t.oct, normal)
			pred[0], pred[1] = ps, pt
			dst := data[p * 2:][:2]
			original(t, pred[:2], dst, dst)
		}
	case:
		return false
	}
	return true
}

// The first position attribute, decoded already.
@(private)
position_attribute :: proc(d: ^Decoder) -> ^Attr {
	for &a in d.attributes {
		if a.type == .Position {
			return a.portable != nil && a.components == 3 ? &a : nil
		}
	}
	return nil
}

@(private)
position_of :: #force_inline proc(position: ^Attr, point: i32) -> [3]i64 {
	v := int(position.mapping[point]) * 3
	return {i64(position.portable[v]), i64(position.portable[v + 1]), i64(position.portable[v + 2])}
}

@(private)
predict_uv :: proc(table: ^Corner_Table, vertex_to_value: []i32, c: i32, data: []i32, entry: int, point_ids: []i32, position: ^Attr, orientations: ^[dynamic]bool, out: []i32) -> bool {
	next_id := int(vertex_to_value[vertex(table, next(c))])
	prev_id := int(vertex_to_value[vertex(table, previous(c))])
	if prev_id < entry && next_id < entry {
		n_uv := [2]i64{i64(data[next_id * 2]), i64(data[next_id * 2 + 1])}
		p_uv := [2]i64{i64(data[prev_id * 2]), i64(data[prev_id * 2 + 1])}
		if p_uv == n_uv {
			out[0], out[1] = i32(p_uv[0]), i32(p_uv[1])
			return true
		}
		tip := position_of(position, point_ids[entry])
		next_pos := position_of(position, point_ids[next_id])
		prev_pos := position_of(position, point_ids[prev_id])
		pn := prev_pos - next_pos
		pn_norm2 := u64(pn.x * pn.x + pn.y * pn.y + pn.z * pn.z)
		if pn_norm2 != 0 {
			cn := tip - next_pos
			cn_dot_pn := pn.x * cn.x + pn.y * cn.y + pn.z * cn.z
			pn_uv := p_uv - n_uv
			n_uv_max := max(abs(n_uv[0]), abs(n_uv[1]))
			if u64(n_uv_max) > u64(max(i64)) / pn_norm2 {
				return false
			}
			pn_uv_max := max(abs(pn_uv[0]), abs(pn_uv[1]))
			if pn_uv_max != 0 && abs(cn_dot_pn) > max(i64) / pn_uv_max {
				return false
			}
			x_uv := [2]i64 {
				i64(u64(n_uv[0]) * pn_norm2 + u64(pn_uv[0]) * u64(cn_dot_pn)),
				i64(u64(n_uv[1]) * pn_norm2 + u64(pn_uv[1]) * u64(cn_dot_pn)),
			}
			pn_max := max(abs(pn.x), abs(pn.y), abs(pn.z))
			if pn_max != 0 && abs(cn_dot_pn) > max(i64) / pn_max {
				return false
			}
			norm2 := i64(pn_norm2)
			x_pos := next_pos + (pn * cn_dot_pn) / norm2
			cx := tip - x_pos
			cx_norm2 := u64(cx.x * cx.x + cx.y * cx.y + cx.z * cx.z)
			cx_uv := [2]i64{pn_uv[1], -pn_uv[0]}
			root := i64(int_sqrt(cx_norm2 * pn_norm2))
			cx_uv *= root
			if len(orientations) == 0 {
				return false
			}
			orientation := pop(orientations)
			predicted: [2]i64
			if orientation {
				predicted = {i64(u64(x_uv[0]) + u64(cx_uv[0])), i64(u64(x_uv[1]) + u64(cx_uv[1]))}
			} else {
				predicted = {i64(u64(x_uv[0]) - u64(cx_uv[0])), i64(u64(x_uv[1]) - u64(cx_uv[1]))}
			}
			predicted /= norm2
			out[0], out[1] = i32(predicted[0]), i32(predicted[1])
			return true
		}
	}
	offset := 0
	if prev_id < entry {
		offset = prev_id * 2
	}
	if next_id < entry {
		offset = next_id * 2
	} else if entry > 0 {
		offset = (entry - 1) * 2
	} else {
		out[0], out[1] = 0, 0
		return true
	}
	out[0], out[1] = data[offset], data[offset + 1]
	return true
}

@(private)
int_sqrt :: proc(number: u64) -> u64 {
	if number == 0 {
		return 0
	}
	act := number
	root: u64 = 1
	for act >= 2 {
		root *= 2
		act /= 4
	}
	for {
		root = (root + number / root) / 2
		if root * root <= number {
			break
		}
	}
	return root
}

// The area-weighted normal of the faces around a corner's vertex.
@(private)
predict_normal :: proc(table: ^Corner_Table, vertex_to_value: []i32, c: i32, point_ids: []i32, position: ^Attr) -> [3]i32 {
	pos :: proc(table: ^Corner_Table, vertex_to_value: []i32, point_ids: []i32, position: ^Attr, c: i32) -> [3]i64 {
		return position_of(position, point_ids[vertex_to_value[vertex(table, c)]])
	}
	centre := pos(table, vertex_to_value, point_ids, position, c)
	normal: [3]u64
	start := c
	at := c
	left := true
	for at >= 0 {
		dn := pos(table, vertex_to_value, point_ids, position, next(at)) - centre
		dp := pos(table, vertex_to_value, point_ids, position, previous(at)) - centre
		cross := [3]i64{dn.y * dp.z - dn.z * dp.y, dn.z * dp.x - dn.x * dp.z, dn.x * dp.y - dn.y * dp.x}
		normal += {u64(cross.x), u64(cross.y), u64(cross.z)}
		if left {
			at = swing_left(table, at)
			if at < 0 {
				at = swing_right(table, start)
				left = false
			} else if at == start {
				at = -1
			}
		} else {
			at = swing_right(table, at)
		}
	}
	n := [3]i64{i64(normal.x), i64(normal.y), i64(normal.z)}
	upper :: i64(1) << 29
	if sum := abs(n.x) + abs(n.y) + abs(n.z); sum > upper {
		n /= sum / upper
	}
	return {i32(n.x), i32(n.y), i32(n.z)}
}

// ---- octahedral normals -------------------------------------------------------

@(private)
Octahedron :: struct {
	bits:          int,
	max_quantized: i32,
	max_value:     i32,
	center:        i32,
	scale:         f32,
}

@(private)
octahedron :: proc(bits: int) -> Octahedron {
	o := Octahedron {
		bits          = bits,
		max_quantized = i32((u32(1) << u32(bits)) - 1),
	}
	o.max_value = o.max_quantized - 1
	o.center = o.max_value / 2
	o.scale = 2 / f32(o.max_value)
	return o
}

@(private)
unit_vector :: proc(o: Octahedron, s, t: i32) -> [3]f32 {
	y := f32(s) * o.scale - 1
	z := f32(t) * o.scale - 1
	x := 1 - abs(y) - abs(z)
	offset := max(-x, 0)
	y += y < 0 ? offset : -offset
	z += z < 0 ? offset : -offset
	norm2 := x * x + y * y + z * z
	if norm2 < 1e-6 {
		return {}
	}
	inv := 1 / math.sqrt(norm2)
	return {x * inv, y * inv, z * inv}
}

@(private)
canonicalize :: proc(o: Octahedron, v: [3]i32) -> [3]i32 {
	sum := i64(abs(v.x)) + i64(abs(v.y)) + i64(abs(v.z))
	if sum == 0 {
		return {o.center, 0, 0}
	}
	out: [3]i32
	out.x = i32(i64(v.x) * i64(o.center) / sum)
	out.y = i32(i64(v.y) * i64(o.center) / sum)
	rest := o.center - abs(out.x) - abs(out.y)
	out.z = v.z >= 0 ? rest : -rest
	return out
}

@(private)
integer_to_octahedral :: proc(o: Octahedron, v: [3]i32) -> (s, t: i32) {
	if v.x >= 0 {
		s = v.y + o.center
		t = v.z + o.center
	} else {
		s = v.y < 0 ? abs(v.z) : o.max_value - abs(v.z)
		t = v.z < 0 ? abs(v.y) : o.max_value - abs(v.y)
	}
	// Canonical coordinates on the square's edges.
	m, c := o.max_value, o.center
	switch {
	case (s == 0 && t == 0) || (s == 0 && t == m) || (s == m && t == 0):
		s, t = m, m
	case s == 0 && t > c:
		t = c - (t - c)
	case s == m && t < c:
		t = c + (c - t)
	case t == m && s < c:
		s = c + (c - s)
	case t == 0 && s > c:
		s = c - (s - c)
	}
	return
}

@(private)
invert_diamond :: proc(o: Octahedron, p: [2]i32) -> [2]i32 {
	sign_s, sign_t: i32
	switch {
	case p.x >= 0 && p.y >= 0:
		sign_s, sign_t = 1, 1
	case p.x <= 0 && p.y <= 0:
		sign_s, sign_t = -1, -1
	case:
		sign_s = p.x > 0 ? 1 : -1
		sign_t = p.y > 0 ? 1 : -1
	}
	corner_s := u32(sign_s * o.center)
	corner_t := u32(sign_t * o.center)
	us, ut := u32(p.x), u32(p.y)
	us = us + us - corner_s
	ut = ut + ut - corner_t
	if sign_s * sign_t >= 0 {
		us, ut = -ut, -us
	} else {
		us, ut = ut, us
	}
	us += corner_s
	ut += corner_t
	return {i32(us) / 2, i32(ut) / 2}
}

@(private)
mod_max :: #force_inline proc(o: Octahedron, x: i32) -> i32 {
	if x > o.center {
		return x - o.max_quantized
	}
	if x < -o.center {
		return x + o.max_quantized
	}
	return x
}

@(private)
rotate :: proc(p: [2]i32, count: i32) -> [2]i32 {
	switch count {
	case 1:
		return {p.y, -p.x}
	case 2:
		return {-p.x, -p.y}
	case 3:
		return {-p.y, p.x}
	}
	return p
}

@(private)
octahedral_original :: proc(o: Octahedron, pred_in, corr: [2]i32) -> (s, t: i32) {
	c := [2]i32{o.center, o.center}
	pred := pred_in - c
	in_diamond := u32(abs(pred.x)) + u32(abs(pred.y)) <= u32(o.center)
	if !in_diamond {
		pred = invert_diamond(o, pred)
	}
	bottom_left := (pred.x == 0 && pred.y == 0) || (pred.x < 0 && pred.y <= 0)
	rotation: i32
	switch {
	case pred.x == 0:
		rotation = pred.y == 0 ? 0 : (pred.y > 0 ? 3 : 1)
	case pred.x > 0:
		rotation = pred.y >= 0 ? 2 : 1
	case:
		rotation = pred.y <= 0 ? 0 : 3
	}
	if !bottom_left {
		pred = rotate(pred, rotation)
	}
	orig := [2]i32{mod_max(o, i32(u32(pred.x) + u32(corr.x))), mod_max(o, i32(u32(pred.y) + u32(corr.y)))}
	if !bottom_left {
		orig = rotate(orig, (4 - rotation) % 4)
	}
	if !in_diamond {
		orig = invert_diamond(o, orig)
	}
	orig += c
	return orig.x, orig.y
}
