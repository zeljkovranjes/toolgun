// Zstandard decompression (RFC 8878), as compiled s&box resources use it for
// binary KV3 (compression method 2). Frames without a dictionary; the content
// checksum is skipped. Follows the reference "educational decoder" closely.
package zstd

// Decompresses every frame in input into output, returning the bytes written.
// ok is false on a damaged or unsupported stream, or when output is too small.
decompress :: proc(input: []byte, output: []byte) -> (written: int, ok: bool) {
	at := 0
	out := 0
	for at < len(input) {
		if len(input) - at < 4 {
			return 0, false
		}
		magic := u32le(input[at:])
		at += 4
		if magic & 0xFFFFFFF0 == 0x184D2A50 {
			if len(input) - at < 4 {
				return 0, false
			}
			size := int(u32le(input[at:]))
			at += 4 + size
			if at > len(input) {
				return 0, false
			}
			continue
		}
		if magic != 0xFD2FB528 {
			return 0, false
		}
		out = frame(input, &at, output, out) or_return
	}
	return out, true
}

@(private)
u32le :: proc(b: []byte) -> u32 {
	return u32(b[0]) | u32(b[1]) << 8 | u32(b[2]) << 16 | u32(b[3]) << 24
}

// What carries over from one block to the next in a frame.
@(private)
Frame_State :: struct {
	huffman:      Huffman,
	has_huffman:  bool,
	ll, of, ml:   Fse,
	has_ll, has_of, has_ml: bool,
	repeats:      [3]u64,
}

@(private)
frame :: proc(input: []byte, at: ^int, output: []byte, start: int) -> (out: int, ok: bool) {
	if at^ >= len(input) {
		return 0, false
	}
	descriptor := input[at^]
	at^ += 1
	fcs_flag := int(descriptor >> 6)
	single := descriptor & 0x20 != 0
	checksum := descriptor & 0x04 != 0
	dict_flag := int(descriptor & 3)
	if descriptor & 0x08 != 0 {
		return 0, false
	}
	if !single {
		at^ += 1
	}
	dict_sizes := [4]int{0, 1, 2, 4}
	dict_size := dict_sizes[dict_flag]
	for i in 0 ..< dict_size {
		if at^ + i >= len(input) || input[at^ + i] != 0 {
			// A dictionary id: no dictionaries here.
			return 0, false
		}
	}
	at^ += dict_size
	fcs_sizes := [4]int{0, 2, 4, 8}
	fcs := fcs_sizes[fcs_flag]
	if fcs_flag == 0 && single {
		fcs = 1
	}
	at^ += fcs
	if at^ > len(input) {
		return 0, false
	}

	state: Frame_State
	state.repeats = {1, 4, 8}
	out = start
	for {
		if len(input) - at^ < 3 {
			return 0, false
		}
		header := int(input[at^]) | int(input[at^ + 1]) << 8 | int(input[at^ + 2]) << 16
		at^ += 3
		last := header & 1 != 0
		kind := (header >> 1) & 3
		size := header >> 3
		switch kind {
		case 0:
			if size > len(input) - at^ || size > len(output) - out {
				return 0, false
			}
			copy(output[out:], input[at^:][:size])
			at^ += size
			out += size
		case 1:
			if at^ >= len(input) || size > len(output) - out {
				return 0, false
			}
			b := input[at^]
			at^ += 1
			for i in 0 ..< size {
				output[out + i] = b
			}
			out += size
		case 2:
			if size > len(input) - at^ {
				return 0, false
			}
			out = block(input[at^:][:size], output, out, &state) or_return
			at^ += size
		case:
			return 0, false
		}
		if last {
			break
		}
	}
	if checksum {
		at^ += 4
		if at^ > len(input) {
			return 0, false
		}
	}
	return out, true
}

// ---- bit streams --------------------------------------------------------------

// Read forwards from the low bit of the first byte (table descriptions).
@(private)
Forward :: struct {
	data: []byte,
	bit:  int,
}

@(private)
forward_bits :: proc(f: ^Forward, n: int) -> u64 {
	v := bits_at(f.data, f.bit, n)
	f.bit += n
	return v
}

// Read backwards from the last byte's highest set bit (Huffman and FSE data).
// Reading past the start gives zeros and counts as overflow.
@(private)
Backward :: struct {
	data: []byte,
	// Bits still unread; negative once read past the start.
	bit:  int,
}

@(private)
backward_make :: proc(data: []byte) -> (b: Backward, ok: bool) {
	if len(data) == 0 || data[len(data) - 1] == 0 {
		return {}, false
	}
	last := data[len(data) - 1]
	high := 7
	for last >> uint(high) == 0 {
		high -= 1
	}
	return {data = data, bit = (len(data) - 1) * 8 + high}, true
}

@(private)
backward_bits :: proc(b: ^Backward, n: int) -> u64 {
	if n == 0 {
		return 0
	}
	b.bit -= n
	return bits_at(b.data, b.bit, n)
}

@(private)
backward_peek :: proc(b: ^Backward, n: int) -> u64 {
	return bits_at(b.data, b.bit - n, n)
}

// n bits (at most 57) starting at bit position pos, bit 0 the lowest of byte
// 0; bits outside the data read as zero.
@(private)
bits_at :: proc(data: []byte, pos, n: int) -> u64 {
	if n == 0 {
		return 0
	}
	if pos < 0 {
		if pos + n <= 0 {
			return 0
		}
		return bits_at(data, 0, pos + n) << uint(-pos)
	}
	first := pos >> 3
	v: u64
	for i in 0 ..< 8 {
		k := first + i
		if k >= len(data) {
			break
		}
		v |= u64(data[k]) << uint(8 * i)
	}
	v >>= uint(pos & 7)
	return v & ((u64(1) << uint(n)) - 1)
}

@(private)
highest_bit :: proc(v: u64) -> int {
	h := -1
	x := v
	for x != 0 {
		x >>= 1
		h += 1
	}
	return h
}

// ---- FSE ------------------------------------------------------------------------

@(private)
FSE_MAX_LOG :: 9

@(private)
Fse :: struct {
	log:     int,
	symbols: [1 << FSE_MAX_LOG]u8,
	bits:    [1 << FSE_MAX_LOG]u8,
	base:    [1 << FSE_MAX_LOG]u16,
}

@(private)
fse_build :: proc(t: ^Fse, frequencies: []i16, log: int) -> bool {
	size := 1 << uint(log)
	t.log = log
	next: [256]u16
	high := size
	for f, s in frequencies {
		if f == -1 {
			high -= 1
			t.symbols[high] = u8(s)
			next[s] = 1
		}
	}
	step := (size >> 1) + (size >> 3) + 3
	mask := size - 1
	pos := 0
	for f, s in frequencies {
		if f <= 0 {
			continue
		}
		next[s] = u16(f)
		for _ in 0 ..< int(f) {
			t.symbols[pos] = u8(s)
			for {
				pos = (pos + step) & mask
				if pos < high {
					break
				}
			}
		}
	}
	if pos != 0 {
		return false
	}
	for i in 0 ..< size {
		s := t.symbols[i]
		n := next[s]
		next[s] += 1
		bits := log - highest_bit(u64(n))
		t.bits[i] = u8(bits)
		t.base[i] = u16((int(n) << uint(bits)) - size)
	}
	return true
}

// A table description: reads probabilities, builds the table.
@(private)
fse_read :: proc(t: ^Fse, data: []byte, max_log, max_symbols: int) -> (used: int, ok: bool) {
	f := Forward {
		data = data,
	}
	if len(data) == 0 {
		return 0, false
	}
	log := 5 + int(forward_bits(&f, 4))
	if log > max_log {
		return 0, false
	}
	remaining := 1 << uint(log)
	frequencies: [256]i16
	symbol := 0
	for remaining > 0 && symbol < max_symbols {
		bits := highest_bit(u64(remaining + 1)) + 1
		value := int(forward_bits(&f, bits))
		lower := (1 << uint(bits - 1)) - 1
		threshold := (1 << uint(bits)) - 1 - (remaining + 1)
		if value & lower < threshold {
			f.bit -= 1
			value &= lower
		} else if value > lower {
			value -= threshold
		}
		proba := value - 1
		remaining -= proba < 0 ? -proba : proba
		frequencies[symbol] = i16(proba)
		symbol += 1
		if proba == 0 {
			repeat := int(forward_bits(&f, 2))
			for {
				for _ in 0 ..< repeat {
					if symbol >= max_symbols {
						break
					}
					frequencies[symbol] = 0
					symbol += 1
				}
				if repeat != 3 {
					break
				}
				repeat = int(forward_bits(&f, 2))
			}
		}
		if f.bit > len(data) * 8 {
			return 0, false
		}
	}
	if remaining != 0 {
		return 0, false
	}
	fse_build(t, frequencies[:symbol], log) or_return
	return (f.bit + 7) / 8, true
}

@(private)
fse_rle :: proc(t: ^Fse, symbol: u8) {
	t.log = 0
	t.symbols[0] = symbol
	t.bits[0] = 0
	t.base[0] = 0
}

// ---- Huffman ----------------------------------------------------------------------

@(private)
HUF_MAX_BITS :: 11

@(private)
Huffman :: struct {
	max_bits: int,
	symbols:  [1 << HUF_MAX_BITS]u8,
	bits:     [1 << HUF_MAX_BITS]u8,
}

@(private)
huffman_read :: proc(h: ^Huffman, data: []byte) -> (used: int, ok: bool) {
	if len(data) == 0 {
		return 0, false
	}
	header := int(data[0])
	weights: [256]u8
	count := 0
	if header >= 128 {
		count = header - 127
		bytes := (count + 1) / 2
		if 1 + bytes > len(data) {
			return 0, false
		}
		for i in 0 ..< count {
			b := data[1 + i / 2]
			weights[i] = i % 2 == 0 ? b >> 4 : b & 15
		}
		used = 1 + bytes
	} else {
		if 1 + header > len(data) {
			return 0, false
		}
		src := data[1:][:header]
		table: Fse
		n := fse_read(&table, src, 6, 256) or_return
		stream := backward_make(src[n:]) or_return
		s1 := int(backward_bits(&stream, table.log))
		s2 := int(backward_bits(&stream, table.log))
		for {
			if count >= 255 {
				return 0, false
			}
			weights[count] = table.symbols[s1]
			count += 1
			s1 = int(table.base[s1]) + int(backward_bits(&stream, int(table.bits[s1])))
			if stream.bit < 0 {
				weights[count] = table.symbols[s2]
				count += 1
				break
			}
			if count >= 255 {
				return 0, false
			}
			weights[count] = table.symbols[s2]
			count += 1
			s2 = int(table.base[s2]) + int(backward_bits(&stream, int(table.bits[s2])))
			if stream.bit < 0 {
				weights[count] = table.symbols[s1]
				count += 1
				break
			}
		}
		used = 1 + header
	}
	sum: u64
	for w in weights[:count] {
		if w > 0 {
			sum += u64(1) << uint(w - 1)
		}
	}
	if sum == 0 {
		return 0, false
	}
	max_bits := highest_bit(sum) + 1
	if max_bits > HUF_MAX_BITS {
		return 0, false
	}
	left := (u64(1) << uint(max_bits)) - sum
	if left & (left - 1) != 0 {
		return 0, false
	}
	weights[count] = u8(highest_bit(left) + 1)
	count += 1

	h.max_bits = max_bits
	ranks: [HUF_MAX_BITS + 1]int
	lengths: [256]int
	for i in 0 ..< count {
		lengths[i] = weights[i] > 0 ? max_bits + 1 - int(weights[i]) : 0
		ranks[lengths[i]] += 1
	}
	start: [HUF_MAX_BITS + 2]int
	start[max_bits] = 0
	for i := max_bits; i >= 1; i -= 1 {
		start[i - 1] = start[i] + ranks[i] * (1 << uint(max_bits - i))
		for k in start[i] ..< start[i - 1] {
			h.bits[k] = u8(i)
		}
	}
	for i in 0 ..< count {
		if lengths[i] == 0 {
			continue
		}
		span := 1 << uint(max_bits - lengths[i])
		code := start[lengths[i]]
		for k in code ..< code + span {
			h.symbols[k] = u8(i)
		}
		start[lengths[i]] += span
	}
	return used, true
}

@(private)
huffman_stream :: proc(h: ^Huffman, data: []byte, out: []byte) -> bool {
	stream := backward_make(data) or_return
	for i in 0 ..< len(out) {
		k := int(backward_peek(&stream, h.max_bits))
		out[i] = h.symbols[k]
		stream.bit -= int(h.bits[k])
	}
	return stream.bit == 0
}

// ---- blocks -------------------------------------------------------------------------

@(private)
LL_BASE := [36]u32{0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 18, 20, 22, 24, 28, 32, 40, 48, 64, 128, 256, 512, 1024, 2048, 4096, 8192, 16384, 32768, 65536}
@(private)
LL_BITS := [36]u8{0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 3, 3, 4, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16}
@(private)
ML_BASE := [53]u32{
	3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34,
	35, 37, 39, 41, 43, 47, 51, 59, 67, 83, 99, 131, 259, 515, 1027, 2051, 4099, 8195, 16387, 32771, 65539,
}
@(private)
ML_BITS := [53]u8{
	0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
	1, 1, 1, 1, 2, 2, 3, 3, 4, 4, 5, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16,
}
@(private)
LL_DEFAULT := [36]i16{4, 3, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 1, 1, 1, 2, 2, 2, 2, 2, 2, 2, 2, 2, 3, 2, 1, 1, 1, 1, 1, -1, -1, -1, -1}
@(private)
ML_DEFAULT := [53]i16{
	1, 4, 3, 2, 2, 2, 2, 2, 2, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
	1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, -1, -1, -1, -1, -1, -1, -1,
}
@(private)
OF_DEFAULT := [29]i16{1, 1, 1, 1, 1, 1, 2, 2, 2, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, -1, -1, -1, -1, -1}

@(private)
block :: proc(data: []byte, output: []byte, start: int, state: ^Frame_State) -> (out: int, ok: bool) {
	// Literals.
	if len(data) == 0 {
		return 0, false
	}
	at := 0
	kind := int(data[0] & 3)
	format := int(data[0] >> 2) & 3
	literals: []byte
	regen, compressed: int
	switch kind {
	case 0, 1:
		switch format {
		case 0, 2:
			regen = int(data[0] >> 3)
			at = 1
		case 1:
			if len(data) < 2 {
				return 0, false
			}
			regen = int(data[0] >> 4) + int(data[1]) << 4
			at = 2
		case 3:
			if len(data) < 3 {
				return 0, false
			}
			regen = int(data[0] >> 4) + int(data[1]) << 4 + int(data[2]) << 12
			at = 3
		}
		if kind == 0 {
			if regen > len(data) - at {
				return 0, false
			}
			literals = data[at:][:regen]
			at += regen
		} else {
			if at >= len(data) {
				return 0, false
			}
			literals = make([]byte, regen, context.temp_allocator)
			for i in 0 ..< regen {
				literals[i] = data[at]
			}
			at += 1
		}
	case 2, 3:
		streams := format == 0 ? 1 : 4
		header_sizes := [4]int{3, 3, 4, 5}
		header_size := header_sizes[format]
		if len(data) < header_size {
			return 0, false
		}
		h: u64
		for i in 0 ..< header_size {
			h |= u64(data[i]) << uint(8 * i)
		}
		all_size_bits := [4]uint{10, 10, 14, 18}
		size_bits := all_size_bits[format]
		mask := (u64(1) << size_bits) - 1
		regen = int((h >> 4) & mask)
		compressed = int((h >> (4 + size_bits)) & mask)
		at = header_size
		if compressed > len(data) - at {
			return 0, false
		}
		src := data[at:][:compressed]
		at += compressed
		if kind == 2 {
			n := huffman_read(&state.huffman, src) or_return
			state.has_huffman = true
			src = src[n:]
		} else if !state.has_huffman {
			return 0, false
		}
		literals = make([]byte, regen, context.temp_allocator)
		if streams == 1 {
			huffman_stream(&state.huffman, src, literals) or_return
		} else {
			if len(src) < 6 {
				return 0, false
			}
			sizes: [4]int
			sizes[0] = int(src[0]) | int(src[1]) << 8
			sizes[1] = int(src[2]) | int(src[3]) << 8
			sizes[2] = int(src[4]) | int(src[5]) << 8
			sizes[3] = len(src) - 6 - sizes[0] - sizes[1] - sizes[2]
			if sizes[3] < 0 {
				return 0, false
			}
			part := (regen + 3) / 4
			from := 6
			written := 0
			for i in 0 ..< 4 {
				n := i < 3 ? part : regen - 3 * part
				if n < 0 {
					return 0, false
				}
				huffman_stream(&state.huffman, src[from:][:sizes[i]], literals[written:][:n]) or_return
				from += sizes[i]
				written += n
			}
		}
	}

	// Sequences.
	out = start
	if at >= len(data) {
		return 0, false
	}
	count := int(data[at])
	at += 1
	if count >= 128 {
		if count < 255 {
			if at >= len(data) {
				return 0, false
			}
			count = ((count - 128) << 8) + int(data[at])
			at += 1
		} else {
			if at + 1 >= len(data) {
				return 0, false
			}
			count = int(data[at]) + int(data[at + 1]) << 8 + 0x7F00
			at += 2
		}
	}
	if count == 0 {
		if len(literals) > len(output) - out {
			return 0, false
		}
		copy(output[out:], literals)
		return out + len(literals), true
	}
	if at >= len(data) {
		return 0, false
	}
	modes := data[at]
	at += 1
	read_table :: proc(t: ^Fse, has: ^bool, mode: int, data: []byte, at: ^int, defaults: []i16, default_log, max_log, max_symbols: int) -> bool {
		switch mode {
		case 0:
			fse_build(t, defaults, default_log) or_return
		case 1:
			if at^ >= len(data) {
				return false
			}
			fse_rle(t, data[at^])
			at^ += 1
		case 2:
			n := fse_read(t, data[at^:], max_log, max_symbols) or_return
			at^ += n
		case 3:
			if !has^ {
				return false
			}
		}
		has^ = true
		return true
	}
	read_table(&state.ll, &state.has_ll, int(modes >> 6) & 3, data, &at, LL_DEFAULT[:], 6, 9, 36) or_return
	read_table(&state.of, &state.has_of, int(modes >> 4) & 3, data, &at, OF_DEFAULT[:], 5, 8, 32) or_return
	read_table(&state.ml, &state.has_ml, int(modes >> 2) & 3, data, &at, ML_DEFAULT[:], 6, 9, 53) or_return

	stream := backward_make(data[at:]) or_return
	ll := int(backward_bits(&stream, state.ll.log))
	of := int(backward_bits(&stream, state.of.log))
	ml := int(backward_bits(&stream, state.ml.log))
	lit := 0
	for i in 0 ..< count {
		of_code := int(state.of.symbols[of])
		ll_code := int(state.ll.symbols[ll])
		ml_code := int(state.ml.symbols[ml])
		if ll_code >= len(LL_BASE) || ml_code >= len(ML_BASE) || of_code > 31 {
			return 0, false
		}
		offset := (u64(1) << uint(of_code)) + backward_bits(&stream, of_code)
		match := int(ML_BASE[ml_code]) + int(backward_bits(&stream, int(ML_BITS[ml_code])))
		length := int(LL_BASE[ll_code]) + int(backward_bits(&stream, int(LL_BITS[ll_code])))
		if i != count - 1 {
			ll = int(state.ll.base[ll]) + int(backward_bits(&stream, int(state.ll.bits[ll])))
			ml = int(state.ml.base[ml]) + int(backward_bits(&stream, int(state.ml.bits[ml])))
			of = int(state.of.base[of]) + int(backward_bits(&stream, int(state.of.bits[of])))
		}
		// Repeat offsets.
		r := &state.repeats
		distance: u64
		if offset > 3 {
			distance = offset - 3
			r[2], r[1], r[0] = r[1], r[0], distance
		} else {
			index := int(offset) - 1 + (length == 0 ? 1 : 0)
			switch index {
			case 0:
				distance = r[0]
			case 1:
				distance = r[1]
				r[1], r[0] = r[0], distance
			case 2:
				distance = r[2]
				r[2], r[1], r[0] = r[1], r[0], distance
			case:
				distance = r[0] - 1
				r[2], r[1], r[0] = r[1], r[0], distance
			}
		}
		// The match may reach back into this sequence's own literals.
		if length > len(literals) - lit || length + match > len(output) - out || distance == 0 || distance > u64(out + length) {
			return 0, false
		}
		copy(output[out:], literals[lit:][:length])
		lit += length
		out += length
		d := int(distance)
		for _ in 0 ..< match {
			output[out] = output[out - d]
			out += 1
		}
	}
	if stream.bit != 0 {
		return 0, false
	}
	rest := len(literals) - lit
	if rest > len(output) - out {
		return 0, false
	}
	copy(output[out:], literals[lit:])
	return out + rest, true
}
