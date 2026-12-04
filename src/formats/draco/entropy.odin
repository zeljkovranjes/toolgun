package draco

import "base:intrinsics"

// A cursor over the bitstream; a read past the end fails and stays failed.
@(private)
Buffer :: struct {
	data: []byte,
	pos:  int,
	// Bit mode: bits are read least significant first from bit_start.
	bits: int,
	bit_mode: bool,
}

@(private)
read_u8 :: proc(b: ^Buffer) -> (v: u8, ok: bool) {
	if b.pos >= len(b.data) {
		return 0, false
	}
	v = b.data[b.pos]
	b.pos += 1
	return v, true
}

@(private)
read_i8 :: proc(b: ^Buffer) -> (v: i8, ok: bool) {
	u: u8
	u, ok = read_u8(b)
	return i8(u), ok
}

@(private)
read_le :: proc(b: ^Buffer, $T: typeid) -> (v: T, ok: bool) {
	if b.pos + size_of(T) > len(b.data) {
		return {}, false
	}
	v = intrinsics.unaligned_load((^T)(&b.data[b.pos]))
	b.pos += size_of(T)
	return v, true
}

@(private)
read_varint :: proc(b: ^Buffer) -> (v: u64, ok: bool) {
	shift: u64
	for _ in 0 ..< 10 {
		c := read_u8(b) or_return
		v |= u64(c & 0x7f) << shift
		if c & 0x80 == 0 {
			return v, true
		}
		shift += 7
	}
	return 0, false
}

@(private)
read_varint32 :: proc(b: ^Buffer) -> (v: u32, ok: bool) {
	w := read_varint(b) or_return
	if w > u64(max(u32)) {
		return 0, false
	}
	return u32(w), true
}

// Starts reading bits at the cursor; with decode_size, a varint byte count
// comes first.
@(private)
start_bits :: proc(b: ^Buffer, decode_size: bool) -> (size: u64, ok: bool) {
	if decode_size {
		size = read_varint(b) or_return
	}
	b.bit_mode = true
	b.bits = 0
	return size, true
}

@(private)
read_bits :: proc(b: ^Buffer, n: u32) -> (v: u32, ok: bool) {
	if !b.bit_mode || n > 32 {
		return 0, false
	}
	for i in 0 ..< n {
		at := b.pos + b.bits >> 3
		if at < len(b.data) {
			v |= u32(b.data[at] >> uint(b.bits & 7) & 1) << i
			b.bits += 1
		}
	}
	return v, true
}

@(private)
end_bits :: proc(b: ^Buffer) {
	b.bit_mode = false
	b.pos += (b.bits + 7) / 8
	b.bits = 0
}

@(private)
signed :: #force_inline proc(v: u32) -> i32 {
	return v & 1 == 0 ? i32(v >> 1) : -i32(v >> 1) - 1
}

// ---- binary rANS (one probability for zero) ----------------------------------

@(private)
Bit_Decoder :: struct {
	buf:       []byte,
	offset:    int,
	state:     u32,
	prob_zero: u8,
}

@(private)
ANS_L_BASE :: 4096
@(private)
ANS_IO_BASE :: 256

@(private)
start_bit_decoder :: proc(d: ^Bit_Decoder, b: ^Buffer) -> bool {
	d.prob_zero = read_u8(b) or_return
	size := int(read_varint32(b) or_return)
	if size > len(b.data) - b.pos {
		return false
	}
	buf := b.data[b.pos:][:size]
	b.pos += size
	return ans_init(&d.buf, &d.offset, &d.state, buf, ANS_L_BASE)
}

@(private)
ans_init :: proc(out_buf: ^[]byte, offset: ^int, state: ^u32, buf: []byte, l_base: u32) -> bool {
	n := len(buf)
	if n < 1 {
		return false
	}
	out_buf^ = buf
	switch buf[n - 1] >> 6 {
	case 0:
		offset^ = n - 1
		state^ = u32(buf[n - 1] & 0x3f)
	case 1:
		if n < 2 {
			return false
		}
		offset^ = n - 2
		state^ = (u32(buf[n - 1]) << 8 | u32(buf[n - 2])) & 0x3fff
	case 2:
		if n < 3 {
			return false
		}
		offset^ = n - 3
		state^ = (u32(buf[n - 1]) << 16 | u32(buf[n - 2]) << 8 | u32(buf[n - 3])) & 0x3fffff
	case 3:
		if n < 4 {
			return false
		}
		offset^ = n - 4
		state^ = (u32(buf[n - 1]) << 24 | u32(buf[n - 2]) << 16 | u32(buf[n - 3]) << 8 | u32(buf[n - 4])) & 0x3fffffff
	}
	state^ += l_base
	return state^ < l_base * ANS_IO_BASE
}

@(private)
read_bit :: proc(d: ^Bit_Decoder) -> bool {
	p := 256 - u32(d.prob_zero)
	if d.state < ANS_L_BASE && d.offset > 0 {
		d.offset -= 1
		d.state = d.state * ANS_IO_BASE + u32(d.buf[d.offset])
	}
	x := d.state
	quot, rem := x / 256, x % 256
	xn := quot * p
	if rem < p {
		d.state = xn + rem
		return true
	}
	d.state = x - xn - p
	return false
}

// ---- symbol rANS ---------------------------------------------------------------

@(private)
Rans_Symbol :: struct {
	prob: u32,
	cum:  u32,
}

@(private)
Symbol_Decoder :: struct {
	precision: u32,
	l_base:    u32,
	lut:       []u32,
	symbols:   []Rans_Symbol,
	buf:       []byte,
	offset:    int,
	state:     u32,
}

// The probability table for symbols of up to bit_length bits.
@(private)
create_symbol_decoder :: proc(d: ^Symbol_Decoder, b: ^Buffer, bit_length: int) -> bool {
	precision_bits := clamp(3 * bit_length / 2, 12, 20)
	d.precision = 1 << u32(precision_bits)
	d.l_base = d.precision * 4
	count := int(read_varint32(b) or_return)
	if count / 64 > len(b.data) - b.pos {
		return false
	}
	d.symbols = make([]Rans_Symbol, count, context.temp_allocator)
	for i := 0; i < count; i += 1 {
		data := read_u8(b) or_return
		token := data & 3
		if token == 3 {
			run := int(data >> 2)
			if i + run >= count {
				return false
			}
			i += run
			continue
		}
		prob := u32(data >> 2)
		for e in 0 ..< int(token) {
			extra := read_u8(b) or_return
			prob |= u32(extra) << u32(8 * (e + 1) - 2)
		}
		d.symbols[i].prob = prob
	}
	if count == 0 {
		return true
	}
	d.lut = make([]u32, d.precision, context.temp_allocator)
	cum: u32
	for &s, i in d.symbols {
		s.cum = cum
		next := cum + s.prob
		if next > d.precision {
			return false
		}
		for j in cum ..< next {
			d.lut[j] = u32(i)
		}
		cum = next
	}
	return cum == d.precision
}

@(private)
start_symbols :: proc(d: ^Symbol_Decoder, b: ^Buffer) -> bool {
	size := read_varint(b) or_return
	if size > u64(len(b.data) - b.pos) {
		return false
	}
	buf := b.data[b.pos:][:int(size)]
	b.pos += int(size)
	return ans_init(&d.buf, &d.offset, &d.state, buf, d.l_base)
}

@(private)
read_symbol :: proc(d: ^Symbol_Decoder) -> u32 {
	for d.state < d.l_base && d.offset > 0 {
		d.offset -= 1
		d.state = d.state * ANS_IO_BASE + u32(d.buf[d.offset])
	}
	quot, rem := d.state / d.precision, d.state % d.precision
	s := d.lut[rem]
	sym := d.symbols[s]
	d.state = quot * sym.prob + rem - sym.cum
	return s
}

// Draco's entropy-coded integers: tagged (a bit length per group of
// components, then raw bits) or raw (one rANS symbol each).
@(private)
decode_symbols :: proc(b: ^Buffer, count, components: int, out: []u32) -> bool {
	if count == 0 {
		return true
	}
	scheme := read_u8(b) or_return
	switch scheme {
	case 0:
		tags: Symbol_Decoder
		create_symbol_decoder(&tags, b, 5) or_return
		start_symbols(&tags, b) or_return
		if len(tags.symbols) == 0 {
			return false
		}
		start_bits(b, false) or_return
		at := 0
		for i := 0; i < count; i += components {
			bit_length := read_symbol(&tags)
			for _ in 0 ..< components {
				if at >= len(out) {
					return false
				}
				out[at] = read_bits(b, bit_length) or_return
				at += 1
			}
		}
		end_bits(b)
		return true
	case 1:
		bit_length := int(read_u8(b) or_return)
		if bit_length < 1 || bit_length > 18 {
			return false
		}
		d: Symbol_Decoder
		create_symbol_decoder(&d, b, bit_length) or_return
		if len(d.symbols) == 0 {
			return false
		}
		start_symbols(&d, b) or_return
		for i in 0 ..< count {
			out[i] = read_symbol(&d)
		}
		return true
	}
	return false
}
