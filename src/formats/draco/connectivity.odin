package draco

// Corners are 3*face + 0..2; -1 is none.
@(private)
Corner_Table :: struct {
	corner_to_vertex: []i32,
	opposite:         []i32,
	// The left-most corner of each vertex.
	vertex_corners:   [dynamic]i32,
}

@(private)
next :: #force_inline proc(c: i32) -> i32 {
	if c < 0 {
		return c
	}
	return c % 3 == 2 ? c - 2 : c + 1
}

@(private)
previous :: #force_inline proc(c: i32) -> i32 {
	if c < 0 {
		return c
	}
	return c % 3 == 0 ? c + 2 : c - 1
}

@(private)
opposite :: #force_inline proc(t: ^Corner_Table, c: i32) -> i32 {
	return c < 0 ? -1 : t.opposite[c]
}

@(private)
vertex :: #force_inline proc(t: ^Corner_Table, c: i32) -> i32 {
	return c < 0 ? -1 : t.corner_to_vertex[c]
}

@(private)
swing_right :: #force_inline proc(t: ^Corner_Table, c: i32) -> i32 {
	return previous(opposite(t, previous(c)))
}

@(private)
swing_left :: #force_inline proc(t: ^Corner_Table, c: i32) -> i32 {
	return next(opposite(t, next(c)))
}

@(private)
left_corner :: #force_inline proc(t: ^Corner_Table, c: i32) -> i32 {
	return c < 0 ? -1 : opposite(t, previous(c))
}

@(private)
right_corner :: #force_inline proc(t: ^Corner_Table, c: i32) -> i32 {
	return c < 0 ? -1 : opposite(t, next(c))
}

@(private)
left_most :: #force_inline proc(t: ^Corner_Table, v: i32) -> i32 {
	return v < 0 || int(v) >= len(t.vertex_corners) ? -1 : t.vertex_corners[v]
}

@(private)
on_boundary :: proc(t: ^Corner_Table, v: i32) -> bool {
	c := left_most(t, v)
	return c < 0 || swing_left(t, c) < 0
}

@(private)
add_vertex :: proc(t: ^Corner_Table) -> i32 {
	append(&t.vertex_corners, -1)
	return i32(len(t.vertex_corners) - 1)
}

@(private)
set_opposites :: #force_inline proc(t: ^Corner_Table, a, b: i32) {
	t.opposite[a] = b
	t.opposite[b] = a
}

// An attribute's connectivity: the mesh's, cut along the attribute's seams,
// each side of a seam its own vertex.
@(private)
Attribute_Data :: struct {
	decoder:            int,
	connectivity_used:  bool,
	seam_corners:       [dynamic]i32,
	edge_on_seam:       []bool,
	vertex_on_seam:     []bool,
	table:              Corner_Table,
	encoding:           Encoding_Data,
}

// The order an attribute's values were encoded in.
@(private)
Encoding_Data :: struct {
	value_to_corner:  [dynamic]i32,
	vertex_to_value:  []i32,
	count:            int,
}

@(private)
Split :: struct {
	split_symbol:  u32,
	source_symbol: u32,
	source_edge:   u32,
}

@(private)
TOPOLOGY_C :: 0
@(private)
TOPOLOGY_S :: 1
@(private)
TOPOLOGY_L :: 3
@(private)
TOPOLOGY_R :: 5
@(private)
TOPOLOGY_E :: 7
@(private)
TOPOLOGY_INVALID :: 9

@(private)
Traversal :: enum u8 {
	Standard = 0,
	Predictive = 1,
	Valence = 2,
}

// Edgebreaker state: the corner table being built and the traversal's
// symbol sources.
@(private)
Edgebreaker :: struct {
	traversal:      Traversal,
	table:          Corner_Table,
	attributes:     []Attribute_Data,
	is_vertex_hole: []bool,
	splits:         [dynamic]Split,
	// Standard traversal.
	symbols:        Buffer,
	start_faces:    Bit_Decoder,
	seams:          []Bit_Decoder,
	// Valence traversal.
	valences:       []i32,
	contexts:       [][]u32,
	counters:       []int,
	active_context: int,
	last_symbol:    u32,
	// Positions and attributes without seams share this.
	pos_encoding:   Encoding_Data,
	pos_decoder:    int,
}

// Decodes an Edgebreaker mesh's connectivity into faces of points:
// corner_to_point and the point count.
@(private)
decode_edgebreaker :: proc(b: ^Buffer, e: ^Edgebreaker) -> (corner_to_point: []i32, points: int, ok: bool) {
	encoded_vertices := int(read_varint32(b) or_return)
	faces := int(read_varint32(b) or_return)
	if faces > (1 << 31 - 1) / 3 || encoded_vertices > faces * 3 {
		return
	}
	if u64(encoded_vertices) * u64(max(encoded_vertices - 1, 0)) / 2 < u64(3 * faces / 2) {
		return
	}
	attribute_count := int(read_u8(b) or_return)
	symbol_count := int(read_varint32(b) or_return)
	if faces < symbol_count {
		return
	}
	split_count := int(read_varint32(b) or_return)
	if split_count > symbol_count {
		return
	}
	e.table = {
		corner_to_vertex = make([]i32, faces * 3, context.temp_allocator),
		opposite         = make([]i32, faces * 3, context.temp_allocator),
		vertex_corners   = make([dynamic]i32, 0, encoded_vertices + split_count, context.temp_allocator),
	}
	for i in 0 ..< faces * 3 {
		e.table.corner_to_vertex[i] = -1
		e.table.opposite[i] = -1
	}
	e.attributes = make([]Attribute_Data, attribute_count, context.temp_allocator)
	for &a in e.attributes {
		a.decoder = -1
	}
	e.pos_decoder = -1
	e.is_vertex_hole = make([]bool, encoded_vertices + split_count, context.temp_allocator)
	for &h in e.is_vertex_hole {
		h = true
	}

	// Topology splits (holes are not coded since 2.1).
	splits := int(read_varint32(b) or_return)
	if splits > faces {
		return
	}
	e.splits = make([dynamic]Split, 0, splits, context.temp_allocator)
	last_source: u32
	for _ in 0 ..< splits {
		s: Split
		delta := read_varint32(b) or_return
		s.source_symbol = delta + last_source
		delta = read_varint32(b) or_return
		if delta > s.source_symbol {
			return
		}
		s.split_symbol = s.source_symbol - delta
		last_source = s.source_symbol
		append(&e.splits, s)
	}
	if splits > 0 {
		start_bits(b, false) or_return
		for &s in e.splits {
			s.source_edge = (read_bits(b, 1) or_return) & 1
		}
		end_bits(b)
	}

	// The traversal's own streams.
	switch e.traversal {
	case .Standard:
		e.symbols = b^
		size := start_bits(&e.symbols, true) or_return
		b.pos = e.symbols.pos
		if size > u64(len(b.data) - b.pos) {
			return
		}
		b.pos += int(size)
		start_bit_decoder(&e.start_faces, b) or_return
		start_seam_decoders(e, b) or_return
	case .Valence:
		start_bit_decoder(&e.start_faces, b) or_return
		start_seam_decoders(e, b) or_return
		e.valences = make([]i32, encoded_vertices + split_count, context.temp_allocator)
		e.contexts = make([][]u32, 6, context.temp_allocator)
		e.counters = make([]int, 6, context.temp_allocator)
		for i in 0 ..< 6 {
			n := int(read_varint32(b) or_return)
			if n > faces {
				return
			}
			if n > 0 {
				e.contexts[i] = make([]u32, n, context.temp_allocator)
				decode_symbols(b, n, 1, e.contexts[i]) or_return
				e.counters[i] = n
			}
		}
		e.active_context = -1
	case .Predictive:
		return
	}

	connectivity_vertices := decode_symbols_to_faces(e, symbol_count, attribute_count == 0)
	if connectivity_vertices < 0 {
		return
	}

	if attribute_count > 0 {
		for c := i32(0); int(c) < faces * 3; c += 3 {
			decode_face_seams(e, c) or_return
		}
	}
	for &a in e.attributes {
		init_attribute_table(e, &a) or_return
	}
	e.pos_encoding.vertex_to_value = make([]i32, len(e.table.vertex_corners), context.temp_allocator)
	for &a in e.attributes {
		a.encoding.vertex_to_value = make([]i32, max(len(a.table.vertex_corners), len(e.table.vertex_corners)), context.temp_allocator)
	}
	return assign_points(e)
}

@(private)
start_seam_decoders :: proc(e: ^Edgebreaker, b: ^Buffer) -> bool {
	e.seams = make([]Bit_Decoder, len(e.attributes), context.temp_allocator)
	for &s in e.seams {
		start_bit_decoder(&s, b) or_return
	}
	return true
}

@(private)
next_symbol :: proc(e: ^Edgebreaker) -> u32 {
	switch e.traversal {
	case .Standard:
		symbol, _ := read_bits(&e.symbols, 1)
		if symbol == TOPOLOGY_C {
			return symbol
		}
		suffix, _ := read_bits(&e.symbols, 2)
		return symbol | suffix << 1
	case .Valence:
		if e.active_context < 0 {
			e.last_symbol = TOPOLOGY_E
			return e.last_symbol
		}
		e.counters[e.active_context] -= 1
		at := e.counters[e.active_context]
		if at < 0 {
			return TOPOLOGY_INVALID
		}
		id := e.contexts[e.active_context][at]
		if id > 4 {
			return TOPOLOGY_INVALID
		}
		symbols := [5]u32{TOPOLOGY_C, TOPOLOGY_S, TOPOLOGY_L, TOPOLOGY_R, TOPOLOGY_E}
		e.last_symbol = symbols[id]
		return e.last_symbol
	case .Predictive:
	}
	return TOPOLOGY_INVALID
}

@(private)
new_active_corner :: proc(e: ^Edgebreaker, corner: i32) {
	if e.traversal != .Valence {
		return
	}
	t := &e.table
	n, p := next(corner), previous(corner)
	v := e.valences
	switch e.last_symbol {
	case TOPOLOGY_C, TOPOLOGY_S:
		v[vertex(t, n)] += 1
		v[vertex(t, p)] += 1
	case TOPOLOGY_R:
		v[vertex(t, corner)] += 1
		v[vertex(t, n)] += 1
		v[vertex(t, p)] += 2
	case TOPOLOGY_L:
		v[vertex(t, corner)] += 1
		v[vertex(t, n)] += 2
		v[vertex(t, p)] += 1
	case TOPOLOGY_E:
		v[vertex(t, corner)] += 2
		v[vertex(t, n)] += 2
		v[vertex(t, p)] += 2
	}
	e.active_context = int(clamp(v[vertex(t, n)], 2, 7) - 2)
}

// Replays the Edgebreaker symbols into faces; the number of vertices, -1 on
// a corrupt stream.
@(private)
decode_symbols_to_faces :: proc(e: ^Edgebreaker, symbol_count: int, remove_invalid: bool) -> int {
	t := &e.table
	stack := make([dynamic]i32, context.temp_allocator)
	split_corners := make(map[int]i32, 16, context.temp_allocator)
	invalid := make([dynamic]i32, context.temp_allocator)
	max_vertices := len(e.is_vertex_hole)
	faces := 0
	for symbol_id in 0 ..< symbol_count {
		face := i32(faces)
		faces += 1
		check_split := false
		corner := 3 * face
		symbol := next_symbol(e)
		switch symbol {
		case TOPOLOGY_C:
			if len(stack) == 0 {
				return -1
			}
			a := stack[len(stack) - 1]
			x := vertex(t, next(a))
			b := next(left_most(t, x))
			if a == b || opposite(t, a) >= 0 || opposite(t, b) >= 0 {
				return -1
			}
			set_opposites(t, a, corner + 1)
			set_opposites(t, b, corner + 2)
			a_prev := vertex(t, previous(a))
			b_next := vertex(t, next(b))
			if x == a_prev || x == b_next {
				return -1
			}
			t.corner_to_vertex[corner] = x
			t.corner_to_vertex[corner + 1] = b_next
			t.corner_to_vertex[corner + 2] = a_prev
			t.vertex_corners[a_prev] = corner + 2
			e.is_vertex_hole[x] = false
			stack[len(stack) - 1] = corner
		case TOPOLOGY_R, TOPOLOGY_L:
			if len(stack) == 0 {
				return -1
			}
			a := stack[len(stack) - 1]
			if opposite(t, a) >= 0 {
				return -1
			}
			opp, l, r: i32
			if symbol == TOPOLOGY_R {
				opp, l, r = corner + 2, corner + 1, corner
			} else {
				opp, l, r = corner + 1, corner, corner + 2
			}
			set_opposites(t, opp, a)
			v := add_vertex(t)
			if len(t.vertex_corners) > max_vertices {
				return -1
			}
			t.corner_to_vertex[opp] = v
			t.vertex_corners[v] = opp
			vr := vertex(t, previous(a))
			t.corner_to_vertex[r] = vr
			t.vertex_corners[vr] = r
			t.corner_to_vertex[l] = vertex(t, next(a))
			stack[len(stack) - 1] = corner
			check_split = true
		case TOPOLOGY_S:
			if len(stack) == 0 {
				return -1
			}
			b := pop(&stack)
			if c, found := split_corners[symbol_id]; found {
				append(&stack, c)
			}
			if len(stack) == 0 {
				return -1
			}
			a := stack[len(stack) - 1]
			if a == b || opposite(t, a) >= 0 || opposite(t, b) >= 0 {
				return -1
			}
			set_opposites(t, a, corner + 2)
			set_opposites(t, b, corner + 1)
			vp := vertex(t, previous(a))
			t.corner_to_vertex[corner] = vp
			t.corner_to_vertex[corner + 1] = vertex(t, next(a))
			b_prev := vertex(t, previous(b))
			t.corner_to_vertex[corner + 2] = b_prev
			t.vertex_corners[b_prev] = corner + 2
			cn := next(b)
			vn := vertex(t, cn)
			if e.traversal == .Valence {
				e.valences[vp] += e.valences[vn]
			}
			t.vertex_corners[vp] = t.vertex_corners[vn]
			first := cn
			for cn >= 0 {
				t.corner_to_vertex[cn] = vp
				cn = swing_left(t, cn)
				if cn == first {
					return -1
				}
			}
			t.vertex_corners[vn] = -1
			if remove_invalid {
				append(&invalid, vn)
			}
			stack[len(stack) - 1] = corner
		case TOPOLOGY_E:
			first := add_vertex(t)
			add_vertex(t)
			add_vertex(t)
			if len(t.vertex_corners) > max_vertices {
				return -1
			}
			t.corner_to_vertex[corner] = first
			t.corner_to_vertex[corner + 1] = first + 1
			t.corner_to_vertex[corner + 2] = first + 2
			t.vertex_corners[first] = corner
			t.vertex_corners[first + 1] = corner + 1
			t.vertex_corners[first + 2] = corner + 2
			append(&stack, corner)
			check_split = true
		case:
			return -1
		}
		new_active_corner(e, stack[len(stack) - 1])
		if check_split {
			encoder_symbol := u32(symbol_count - symbol_id - 1)
			for len(e.splits) > 0 {
				last := e.splits[len(e.splits) - 1]
				if last.source_symbol > encoder_symbol {
					return -1
				}
				if last.source_symbol != encoder_symbol {
					break
				}
				pop(&e.splits)
				top := stack[len(stack) - 1]
				corner_for_split := last.source_edge == 1 ? next(top) : previous(top)
				split_corners[symbol_count - int(last.split_symbol) - 1] = corner_for_split
			}
		}
	}
	if len(t.vertex_corners) > max_vertices {
		return -1
	}
	// Start faces: an interior face closes each remaining loop.
	face_count := len(t.corner_to_vertex) / 3
	for len(stack) > 0 {
		corner := pop(&stack)
		if !read_bit(&e.start_faces) {
			continue
		}
		if faces >= face_count {
			return -1
		}
		vn := vertex(t, next(corner))
		cb := next(left_most(t, vn))
		vx := vertex(t, next(cb))
		cc := next(left_most(t, vx))
		if corner == cb || corner == cc || cb == cc || opposite(t, corner) >= 0 || opposite(t, cb) >= 0 || opposite(t, cc) >= 0 {
			return -1
		}
		vp := vertex(t, next(cc))
		nc := i32(3 * faces)
		faces += 1
		set_opposites(t, nc, corner)
		set_opposites(t, nc + 1, cb)
		set_opposites(t, nc + 2, cc)
		t.corner_to_vertex[nc] = vx
		t.corner_to_vertex[nc + 1] = vp
		t.corner_to_vertex[nc + 2] = vn
		for k in 0 ..< i32(3) {
			e.is_vertex_hole[t.corner_to_vertex[nc + k]] = false
		}
	}
	if faces != face_count {
		return -1
	}
	// Vertices merged away by splits: fill their slots from the end.
	vertices := len(t.vertex_corners)
	for bad in invalid {
		src := i32(vertices - 1)
		for left_most(t, src) < 0 {
			vertices -= 1
			src = i32(vertices - 1)
		}
		if src < bad {
			continue
		}
		start := left_most(t, src)
		// Every corner around src, left then right.
		c := start
		left := true
		for c >= 0 {
			if t.corner_to_vertex[c] != src {
				return -1
			}
			t.corner_to_vertex[c] = bad
			if left {
				c = swing_left(t, c)
				if c < 0 {
					c = swing_right(t, start)
					left = false
				} else if c == start {
					c = -1
				}
			} else {
				c = swing_right(t, c)
			}
		}
		t.vertex_corners[bad] = start
		t.vertex_corners[src] = -1
		e.is_vertex_hole[bad] = e.is_vertex_hole[src]
		e.is_vertex_hole[src] = false
		vertices -= 1
	}
	return vertices
}

@(private)
decode_face_seams :: proc(e: ^Edgebreaker, corner: i32) -> bool {
	t := &e.table
	corners := [3]i32{corner, next(corner), previous(corner)}
	face := corner / 3
	for c in corners {
		opp := opposite(t, c)
		if opp < 0 {
			for &a in e.attributes {
				append(&a.seam_corners, c)
			}
			continue
		}
		if opp / 3 < face {
			continue
		}
		for &a, i in e.attributes {
			if read_bit(&e.seams[i]) {
				append(&a.seam_corners, c)
			}
		}
	}
	return true
}

// The attribute's corner table: the mesh's with seam edges cut.
@(private)
init_attribute_table :: proc(e: ^Edgebreaker, a: ^Attribute_Data) -> bool {
	t := &e.table
	corners := len(t.corner_to_vertex)
	a.edge_on_seam = make([]bool, corners, context.temp_allocator)
	a.vertex_on_seam = make([]bool, len(t.vertex_corners), context.temp_allocator)
	for c in a.seam_corners {
		a.edge_on_seam[c] = true
		a.vertex_on_seam[vertex(t, next(c))] = true
		a.vertex_on_seam[vertex(t, previous(c))] = true
		if opp := opposite(t, c); opp >= 0 {
			a.edge_on_seam[opp] = true
			a.vertex_on_seam[vertex(t, next(opp))] = true
			a.vertex_on_seam[vertex(t, previous(opp))] = true
		}
	}
	a.table = {
		corner_to_vertex = make([]i32, corners, context.temp_allocator),
		opposite         = make([]i32, corners, context.temp_allocator),
		vertex_corners   = make([dynamic]i32, 0, len(t.vertex_corners), context.temp_allocator),
	}
	for c in 0 ..< corners {
		a.table.corner_to_vertex[c] = -1
		a.table.opposite[c] = a.edge_on_seam[c] ? -1 : t.opposite[c]
	}
	at := &a.table
	for v in 0 ..< i32(len(t.vertex_corners)) {
		c := left_most(t, v)
		if c < 0 {
			continue
		}
		id := i32(len(at.vertex_corners))
		first := c
		if a.vertex_on_seam[v] {
			act := swing_left(at, first)
			for act >= 0 {
				first = act
				act = swing_left(at, act)
				if act == c {
					return false
				}
			}
		}
		at.corner_to_vertex[first] = id
		append(&at.vertex_corners, first)
		act := swing_right(t, first)
		for act >= 0 && act != first {
			if a.edge_on_seam[next(act)] {
				id = i32(len(at.vertex_corners))
				append(&at.vertex_corners, act)
			}
			at.corner_to_vertex[act] = id
			act = swing_right(t, act)
		}
	}
	return true
}

// Splits vertices into points wherever an attribute has a seam.
@(private)
assign_points :: proc(e: ^Edgebreaker) -> (corner_to_point: []i32, points: int, ok: bool) {
	t := &e.table
	corners := len(t.corner_to_vertex)
	corner_to_point = make([]i32, corners, context.temp_allocator)
	if len(e.attributes) == 0 {
		copy(corner_to_point, t.corner_to_vertex)
		return corner_to_point, len(t.vertex_corners), true
	}
	for v in 0 ..< i32(len(t.vertex_corners)) {
		c := left_most(t, v)
		if c < 0 {
			continue
		}
		first := c
		if !e.is_vertex_hole[v] {
			seam_search: for &a in e.attributes {
				if !a.vertex_on_seam[vertex(t, c)] {
					continue
				}
				id := vertex(&a.table, c)
				act := swing_right(t, c)
				for act != c {
					if act < 0 {
						return nil, 0, false
					}
					if vertex(&a.table, act) != id {
						first = act
						break seam_search
					}
					act = swing_right(t, act)
				}
			}
		}
		c = first
		corner_to_point[c] = i32(points)
		points += 1
		prev := c
		c = swing_right(t, c)
		for c >= 0 && c != first {
			seam := false
			for &a in e.attributes {
				if vertex(&a.table, c) != vertex(&a.table, prev) {
					seam = true
					break
				}
			}
			if seam {
				corner_to_point[c] = i32(points)
				points += 1
			} else {
				corner_to_point[c] = corner_to_point[prev]
			}
			prev = c
			c = swing_right(t, c)
		}
	}
	return corner_to_point, points, true
}
