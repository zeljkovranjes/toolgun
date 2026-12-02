// WebP images decoded to RGBA8: lossy VP8, lossless VP8L and the ALPH chunk
// of an extended (VP8X) file, ported from libwebp's decoder (src/dec,
// src/dsp, src/utils). An animation shows its first frame.
package texture

import "base:intrinsics"

// Whether bytes are a WebP file.
is_webp :: proc(data: []byte) -> bool {
	return len(data) >= 12 && string(data[0:4]) == "RIFF" && string(data[8:12]) == "WEBP"
}

// A WebP file as RGBA8, row by row from the top.
decode_webp :: proc(data: []byte, allocator := context.allocator) -> (pixels: []u8, width, height: int, ok: bool) {
	if !is_webp(data) {
		return
	}
	end := min(len(data), 8 + int(le32(data[4:])))
	return webp_chunks(data[12:end], allocator)
}

@(private = "file")
le32 :: #force_inline proc(b: []byte) -> u32 {
	return u32(b[0]) | u32(b[1]) << 8 | u32(b[2]) << 16 | u32(b[3]) << 24
}

// Walks a chunk list for the image: an ALPH chunk goes with the VP8 chunk
// after it, and an animation frame (ANMF) holds a chunk list of its own.
@(private = "file")
webp_chunks :: proc(data: []byte, allocator := context.allocator) -> (pixels: []u8, width, height: int, ok: bool) {
	alpha: []byte
	pos := 0
	for pos + 8 <= len(data) {
		size := int(le32(data[pos + 4:]))
		start := pos + 8
		body := data[start:min(start + size, len(data))]
		switch string(data[pos:pos + 4]) {
		case "ALPH":
			alpha = body
		case "VP8L":
			return vp8l_decode(body, allocator)
		case "VP8 ":
			pixels, width, height, ok = vp8_decode(body, allocator)
			if ok && len(alpha) > 0 {
				// A broken alpha plane leaves the colour opaque.
				alph_decode(alpha, pixels, width, height)
			}
			return
		case "ANMF":
			if len(body) > 16 {
				return webp_chunks(body[16:], allocator)
			}
		}
		pos = start + size + (size & 1)
	}
	return
}

// ---------------------------------------------------------------------------
// VP8L: lossless (src/dec/vp8l_dec.c, src/dsp/lossless.c)

@(private = "file")
Lbits :: struct {
	data:   []byte,
	pos:    int,
	val:    u64,
	nbits:  uint,
	padded: uint, // zero bits added past the end
}

@(private = "file")
lfill :: #force_inline proc(br: ^Lbits) {
	for br.nbits <= 56 {
		if br.pos < len(br.data) {
			br.val |= u64(br.data[br.pos]) << br.nbits
			br.pos += 1
		} else {
			br.padded += 8
		}
		br.nbits += 8
	}
}

@(private = "file")
lread :: #force_inline proc(br: ^Lbits, n: uint) -> u32 {
	if br.nbits < n {
		lfill(br)
	}
	v := u32(br.val & (1 << n - 1))
	br.val >>= n
	br.nbits -= n
	return v
}

// Whether more bits were read than the stream has.
@(private = "file")
leos :: #force_inline proc(br: ^Lbits) -> bool {
	return br.padded > br.nbits
}

// A Huffman table entry: a code of `bits` bits for `value`, or in the root,
// with bits > 8, a second-level table of bits - 8 index bits at `value`.
@(private = "file")
HCode :: struct {
	bits:  u8,
	value: u16,
}

@(private = "file")
HUFF_ROOT :: 8

@(private = "file")
hsymbol :: #force_inline proc(br: ^Lbits, table: []HCode) -> int {
	if br.nbits < 15 {
		lfill(br)
	}
	bits := u32(br.val)
	e := table[bits & (1 << HUFF_ROOT - 1)]
	if e.bits > HUFF_ROOT {
		br.val >>= HUFF_ROOT
		br.nbits -= HUFF_ROOT
		bits >>= HUFF_ROOT
		e = table[int(e.value) + int(bits & (1 << (e.bits - HUFF_ROOT) - 1))]
	}
	br.val >>= uint(e.bits)
	br.nbits -= uint(e.bits)
	return int(e.value)
}

// Builds a canonical Huffman table read least significant bit first, as
// VP8LBuildHuffmanTable: a code with one symbol takes no bits.
@(private = "file")
hbuild :: proc(lengths: []u8, allocator := context.temp_allocator) -> (table: []HCode, ok: bool) {
	count: [16]int
	symbols := 0
	last := 0
	for l, s in lengths {
		count[l] += 1
		if l > 0 {
			symbols += 1
			last = s
		}
	}
	if symbols == 0 {
		return
	}
	if symbols == 1 {
		table = make([]HCode, 1 << HUFF_ROOT, allocator)
		for &e in table {
			e = {0, u16(last)}
		}
		return table, true
	}
	next: [16]u32
	code: u32 = 0
	count[0] = 0
	for l in 1 ..< 16 {
		code = (code + u32(count[l - 1])) << 1
		next[l] = code
	}
	// Each long code's root slot needs a second-level table big enough for
	// the longest code below it.
	sub_bits: [1 << HUFF_ROOT]u8
	codes := make([]u32, len(lengths), context.temp_allocator)
	for l, s in lengths {
		if l == 0 {
			continue
		}
		c := next[l]
		next[l] += 1
		if c >= 1 << l {
			return // over-subscribed
		}
		r := reverse_bits(c, uint(l))
		codes[s] = r
		if l > HUFF_ROOT {
			slot := r & (1 << HUFF_ROOT - 1)
			sub_bits[slot] = max(sub_bits[slot], l - HUFF_ROOT)
		}
	}
	size := 1 << HUFF_ROOT
	offsets: [1 << HUFF_ROOT]int
	for b, slot in sub_bits {
		if b > 0 {
			offsets[slot] = size
			size += 1 << b
		}
	}
	table = make([]HCode, size, allocator)
	for b, slot in sub_bits {
		if b > 0 {
			table[slot] = {HUFF_ROOT + b, u16(offsets[slot])}
		}
	}
	for l, s in lengths {
		if l == 0 {
			continue
		}
		r := codes[s]
		if l <= HUFF_ROOT {
			for i := int(r); i < 1 << HUFF_ROOT; i += 1 << l {
				table[i] = {l, u16(s)}
			}
		} else {
			slot := int(r & (1 << HUFF_ROOT - 1))
			sub := l - HUFF_ROOT
			for i := int(r >> HUFF_ROOT); i < 1 << sub_bits[slot]; i += 1 << sub {
				table[offsets[slot] + i] = {sub, u16(s)}
			}
		}
	}
	return table, true
}

@(private = "file")
reverse_bits :: #force_inline proc(c: u32, n: uint) -> u32 {
	return intrinsics.reverse_bits(c) >> (32 - n)
}

@(private = "file")
CODE_LENGTH_ORDER := [19]u8{17, 18, 0, 1, 2, 3, 4, 5, 16, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15}

@(private = "file", rodata)
CODE_TO_PLANE := [120]u8 {
	0x18, 0x07, 0x17, 0x19, 0x28, 0x06, 0x27, 0x29, 0x16, 0x1a, 0x26, 0x2a,
	0x38, 0x05, 0x37, 0x39, 0x15, 0x1b, 0x36, 0x3a, 0x25, 0x2b, 0x48, 0x04,
	0x47, 0x49, 0x14, 0x1c, 0x35, 0x3b, 0x46, 0x4a, 0x24, 0x2c, 0x58, 0x45,
	0x4b, 0x34, 0x3c, 0x03, 0x57, 0x59, 0x13, 0x1d, 0x56, 0x5a, 0x23, 0x2d,
	0x44, 0x4c, 0x55, 0x5b, 0x33, 0x3d, 0x68, 0x02, 0x67, 0x69, 0x12, 0x1e,
	0x66, 0x6a, 0x22, 0x2e, 0x54, 0x5c, 0x43, 0x4d, 0x65, 0x6b, 0x32, 0x3e,
	0x78, 0x01, 0x77, 0x79, 0x53, 0x5d, 0x11, 0x1f, 0x64, 0x6c, 0x42, 0x4e,
	0x76, 0x7a, 0x21, 0x2f, 0x75, 0x7b, 0x31, 0x3f, 0x63, 0x6d, 0x52, 0x5e,
	0x00, 0x74, 0x7c, 0x41, 0x4f, 0x10, 0x20, 0x62, 0x6e, 0x30, 0x73, 0x7d,
	0x51, 0x5f, 0x40, 0x72, 0x7e, 0x61, 0x6f, 0x50, 0x71, 0x7f, 0x60, 0x70,
}

// Reads one Huffman code of an alphabet (ReadHuffmanCode).
@(private = "file")
hread :: proc(br: ^Lbits, alphabet: int, scratch: []u8) -> (table: []HCode, ok: bool) {
	lengths := scratch[:alphabet]
	for &l in lengths {
		l = 0
	}
	if lread(br, 1) == 1 {
		// A simple code: one or two symbols.
		two := lread(br, 1) == 1
		s := int(lread(br, lread(br, 1) == 0 ? 1 : 8))
		if s >= alphabet {
			return
		}
		lengths[s] = 1
		if two {
			s = int(lread(br, 8))
			if s >= alphabet {
				return
			}
			lengths[s] = 1
		}
	} else {
		cl_lengths: [19]u8
		n := int(lread(br, 4)) + 4
		for i in 0 ..< n {
			cl_lengths[CODE_LENGTH_ORDER[i]] = u8(lread(br, 3))
		}
		cl := hbuild(cl_lengths[:], context.temp_allocator) or_return
		max_symbol := alphabet
		if lread(br, 1) == 1 {
			nbits := 2 + 2 * uint(lread(br, 3))
			max_symbol = 2 + int(lread(br, nbits))
			if max_symbol > alphabet {
				return
			}
		}
		prev: u8 = 8
		s := 0
		for s < alphabet {
			if max_symbol == 0 {
				break
			}
			max_symbol -= 1
			l := hsymbol(br, cl)
			if l < 16 {
				lengths[s] = u8(l)
				s += 1
				if l != 0 {
					prev = u8(l)
				}
			} else {
				slot := l - 16
				extra_bits := [3]uint{2, 3, 7}
				offsets := [3]int{3, 3, 11}
				repeat := int(lread(br, extra_bits[slot])) + offsets[slot]
				if s + repeat > alphabet {
					return
				}
				v := l == 16 ? prev : 0
				for _ in 0 ..< repeat {
					lengths[s] = v
					s += 1
				}
			}
			if leos(br) {
				return
			}
		}
	}
	if leos(br) {
		return
	}
	return hbuild(lengths)
}

@(private = "file")
Group :: struct {
	codes: [5][]HCode,
}

@(private = "file")
Transform :: struct {
	kind:         u32,
	bits:         uint,
	xsize, ysize: int,
	data:         []u32,
}

@(private = "file")
Lossless :: struct {
	br:         Lbits,
	transforms: [4]Transform,
	count:      int,
	seen:       u32,
}

@(private = "file")
subsample :: #force_inline proc(size: int, bits: uint) -> int {
	return (size + (1 << bits) - 1) >> bits
}

@(private = "file")
vp8l_decode :: proc(data: []byte, allocator := context.allocator) -> (pixels: []u8, width, height: int, ok: bool) {
	if len(data) < 5 || data[0] != 0x2f {
		return
	}
	d := Lossless {
		br = {data = data[1:]},
	}
	width = int(lread(&d.br, 14)) + 1
	height = int(lread(&d.br, 14)) + 1
	lread(&d.br, 1) // alpha is used: a hint only
	if lread(&d.br, 3) != 0 {
		return
	}
	argb := lossless_image(&d, width, height) or_return
	pixels = make([]u8, width * height * 4, allocator)
	for p, i in argb {
		pixels[i * 4 + 0] = u8(p >> 16)
		pixels[i * 4 + 1] = u8(p >> 8)
		pixels[i * 4 + 2] = u8(p)
		pixels[i * 4 + 3] = u8(p >> 24)
	}
	return pixels, width, height, true
}

// The main image of a VP8L stream with its transforms undone, as ARGB.
@(private = "file")
lossless_image :: proc(d: ^Lossless, width, height: int) -> (argb: []u32, ok: bool) {
	argb = lossless_stream(d, width, height, true) or_return
	for t := d.count - 1; t >= 0; t -= 1 {
		argb = inverse_transform(&d.transforms[t], argb)
	}
	return argb, true
}

// DecodeImageStream: the main image (level 0) reads transforms and a meta
// Huffman image first; its pixels come back still transformed.
@(private = "file")
lossless_stream :: proc(d: ^Lossless, xsize, ysize: int, level0: bool) -> (data: []u32, ok: bool) {
	br := &d.br
	xsize := xsize
	if level0 {
		for lread(br, 1) == 1 {
			read_transform(d, &xsize, ysize) or_return
		}
	}
	cache_bits: uint = 0
	if lread(br, 1) == 1 {
		cache_bits = uint(lread(br, 4))
		if cache_bits < 1 || cache_bits > 11 {
			return
		}
	}
	// The meta Huffman image: which group of codes each tile uses.
	huff_bits: uint = 0
	huff_image: []u32
	groups_max := 1
	if level0 && lread(br, 1) == 1 {
		huff_bits = uint(lread(br, 3)) + 2
		huff_image = lossless_stream(d, subsample(xsize, huff_bits), subsample(ysize, huff_bits), false) or_return
		for &p in huff_image {
			p = (p >> 8) & 0xffff
			groups_max = max(groups_max, int(p) + 1)
		}
	}
	if leos(br) {
		return
	}
	// Codes of groups no tile uses are read and dropped.
	mapping := make([]i32, groups_max, context.temp_allocator)
	for &m in mapping {
		m = -1
	}
	group_count := 0
	if huff_image == nil {
		mapping[0] = 0
		group_count = 1
	}
	for &p in huff_image {
		if mapping[p] < 0 {
			mapping[p] = i32(group_count)
			group_count += 1
		}
		p = u32(mapping[p])
	}
	cache_size := cache_bits > 0 ? 1 << cache_bits : 0
	alphabets := [5]int{256 + 24 + cache_size, 256, 256, 256, 40}
	lengths := make([]u8, alphabets[0], context.temp_allocator)
	groups := make([]Group, group_count, context.temp_allocator)
	for i in 0 ..< groups_max {
		for j in 0 ..< 5 {
			table := hread(br, alphabets[j], lengths) or_return
			if mapping[i] >= 0 {
				groups[mapping[i]].codes[j] = table
			}
		}
	}
	data = make([]u32, xsize * ysize, context.temp_allocator)
	lossless_pixels(br, data, xsize, groups, huff_image, huff_bits, cache_bits) or_return
	return data, true
}

@(private = "file")
copy_distance :: #force_inline proc(br: ^Lbits, symbol: int) -> int {
	if symbol < 4 {
		return symbol + 1
	}
	extra := uint(symbol - 2) >> 1
	offset := (2 + (symbol & 1)) << extra
	return offset + int(lread(br, extra)) + 1
}

// DecodeImageData: literals, backward copies and colour cache hits.
@(private = "file")
lossless_pixels :: proc(br: ^Lbits, data: []u32, width: int, groups: []Group, huff_image: []u32, huff_bits: uint, cache_bits: uint) -> bool {
	cache: []u32
	if cache_bits > 0 {
		cache = make([]u32, 1 << cache_bits, context.temp_allocator)
	}
	cache_shift := 32 - cache_bits
	huff_xsize := subsample(width, huff_bits)
	mask := huff_image == nil ? -1 : (1 << huff_bits) - 1
	total := len(data)
	src, x, y, cached := 0, 0, 0, 0
	group := &groups[0]
	stale := false
	for src < total {
		if huff_image != nil && ((x & mask) == 0 || stale) {
			group = &groups[huff_image[(y >> huff_bits) * huff_xsize + (x >> huff_bits)]]
			stale = false
		}
		code := hsymbol(br, group.codes[0])
		if code < 256 {
			r := hsymbol(br, group.codes[1])
			b := hsymbol(br, group.codes[2])
			a := hsymbol(br, group.codes[3])
			data[src] = u32(a) << 24 | u32(r) << 16 | u32(code) << 8 | u32(b)
			src += 1
			x += 1
			if x == width {
				x = 0
				y += 1
			}
		} else if code < 256 + 24 {
			length := copy_distance(br, code - 256)
			dist_code := copy_distance(br, hsymbol(br, group.codes[4]))
			dist: int
			if dist_code > 120 {
				dist = dist_code - 120
			} else {
				plane := int(CODE_TO_PLANE[dist_code - 1])
				dist = max((plane >> 4) * width + 8 - (plane & 0xf), 1)
			}
			if src < dist || total - src < length || leos(br) {
				return false
			}
			for i in src ..< src + length {
				data[i] = data[i - dist]
			}
			src += length
			x += length
			for x >= width {
				x -= width
				y += 1
			}
			stale = true
		} else {
			key := code - 256 - 24
			if key >= len(cache) {
				return false
			}
			for ; cached < src; cached += 1 {
				p := data[cached]
				cache[(0x1e35a7bd * p) >> cache_shift] = p
			}
			data[src] = cache[key]
			src += 1
			x += 1
			if x == width {
				x = 0
				y += 1
			}
		}
		if leos(br) {
			return false
		}
	}
	return true
}

@(private = "file")
read_transform :: proc(d: ^Lossless, xsize: ^int, ysize: int) -> bool {
	kind := lread(&d.br, 2)
	if d.seen & (1 << kind) != 0 {
		return false
	}
	d.seen |= 1 << kind
	t := &d.transforms[d.count]
	d.count += 1
	t^ = {
		kind  = kind,
		xsize = xsize^,
		ysize = ysize,
	}
	ok := true
	switch kind {
	case 0, 1:
		// Predictor and cross-colour: one code per tile.
		t.bits = uint(lread(&d.br, 3)) + 2
		t.data, ok = lossless_stream(d, subsample(t.xsize, t.bits), subsample(ysize, t.bits), false)
	case 3:
		// Colour indexing: a palette, several small indices packed per pixel.
		colors := int(lread(&d.br, 8)) + 1
		t.bits = colors > 16 ? 0 : colors > 4 ? 1 : colors > 2 ? 2 : 3
		xsize^ = subsample(t.xsize, t.bits)
		palette: []u32
		palette, ok = lossless_stream(d, colors, 1, false)
		if ok {
			// The palette is coded as differences, byte by byte.
			t.data = make([]u32, 1 << (8 >> t.bits), context.temp_allocator)
			t.data[0] = palette[0]
			for i in 1 ..< colors {
				t.data[i] = add_pixels(palette[i], t.data[i - 1])
			}
		}
	}
	return ok
}

@(private = "file")
add_pixels :: #force_inline proc(a, b: u32) -> u32 {
	ag := (a & 0xff00ff00) + (b & 0xff00ff00)
	rb := (a & 0x00ff00ff) + (b & 0x00ff00ff)
	return (ag & 0xff00ff00) | (rb & 0x00ff00ff)
}

@(private = "file")
average2 :: #force_inline proc(a, b: u32) -> u32 {
	return (((a ~ b) & 0xfefefefe) >> 1) + (a & b)
}

@(private = "file")
clip255 :: #force_inline proc(a: i32) -> u32 {
	return a < 0 ? 0 : a > 255 ? 255 : u32(a)
}

@(private = "file")
channel :: #force_inline proc(p: u32, shift: uint) -> i32 {
	return i32((p >> shift) & 0xff)
}

@(private = "file")
select_pred :: proc(a, b, c: u32) -> u32 {
	sum: i32 = 0
	for s in ([4]uint{24, 16, 8, 0}) {
		pb := channel(b, s) - channel(c, s)
		pa := channel(a, s) - channel(c, s)
		sum += abs(pb) - abs(pa)
	}
	return sum <= 0 ? a : b
}

@(private = "file")
add_subtract_full :: proc(c0, c1, c2: u32) -> u32 {
	out: u32 = 0
	for s in ([4]uint{24, 16, 8, 0}) {
		out |= clip255(channel(c0, s) + channel(c1, s) - channel(c2, s)) << s
	}
	return out
}

@(private = "file")
add_subtract_half :: proc(c0, c1, c2: u32) -> u32 {
	ave := average2(c0, c1)
	out: u32 = 0
	for s in ([4]uint{24, 16, 8, 0}) {
		a := channel(ave, s)
		out |= clip255(a + (a - channel(c2, s)) / 2) << s
	}
	return out
}

// The prediction of a pixel from its left and upper neighbours, by mode.
@(private = "file")
predict :: #force_inline proc(mode: u32, left, top, top_left, top_right: u32) -> u32 {
	switch mode {
	case 1:
		return left
	case 2:
		return top
	case 3:
		return top_right
	case 4:
		return top_left
	case 5:
		return average2(average2(left, top_right), top)
	case 6:
		return average2(left, top_left)
	case 7:
		return average2(left, top)
	case 8:
		return average2(top_left, top)
	case 9:
		return average2(top, top_right)
	case 10:
		return average2(average2(left, top_left), average2(top, top_right))
	case 11:
		return select_pred(top, left, top_left)
	case 12:
		return add_subtract_full(left, top, top_left)
	case 13:
		return add_subtract_half(left, top, top_left)
	}
	return 0xff000000
}

@(private = "file")
color_delta :: #force_inline proc(pred, color: u32) -> u32 {
	return u32((i32(i8(pred)) * i32(i8(color))) >> 5)
}

// VP8LInverseTransform over the whole image.
@(private = "file")
inverse_transform :: proc(t: ^Transform, data: []u32) -> []u32 {
	width := t.xsize
	switch t.kind {
	case 0:
		tiles := subsample(width, t.bits)
		data[0] = add_pixels(data[0], 0xff000000)
		for x in 1 ..< width {
			data[x] = add_pixels(data[x], data[x - 1])
		}
		for y in 1 ..< t.ysize {
			row := y * width
			modes := t.data[(y >> t.bits) * tiles:]
			data[row] = add_pixels(data[row], data[row - width])
			for x in 1 ..< width {
				i := row + x
				mode := (modes[x >> t.bits] >> 8) & 0xf
				data[i] = add_pixels(data[i], predict(mode, data[i - 1], data[i - width], data[i - width - 1], data[i - width + 1]))
			}
		}
	case 1:
		tiles := subsample(width, t.bits)
		for y in 0 ..< t.ysize {
			codes := t.data[(y >> t.bits) * tiles:]
			for x in 0 ..< width {
				m := codes[x >> t.bits]
				p := &data[y * width + x]
				green := p^ >> 8
				red := (p^ >> 16) + color_delta(m, green)
				blue := p^ + color_delta(m >> 8, green) + color_delta(m >> 16, red)
				p^ = (p^ & 0xff00ff00) | (red & 0xff) << 16 | (blue & 0xff)
			}
		}
	case 2:
		for &p in data {
			green := (p >> 8) & 0xff
			rb := ((p & 0x00ff00ff) + (green << 16 | green)) & 0x00ff00ff
			p = (p & 0xff00ff00) | rb
		}
	case 3:
		in_width := subsample(width, t.bits)
		out := make([]u32, width * t.ysize, context.temp_allocator)
		per := uint(8) >> t.bits
		bit_mask := u32(1 << per - 1)
		for y in 0 ..< t.ysize {
			for x in 0 ..< width {
				packed := (data[y * in_width + (x >> t.bits)] >> 8) & 0xff
				index := (packed >> (uint(x & (1 << t.bits - 1)) * per)) & bit_mask
				out[y * width + x] = t.data[index]
			}
		}
		return out
	}
	return data
}

// ---------------------------------------------------------------------------
// ALPH: the alpha plane of a lossy image (src/dec/alpha_dec.c, filters.c)

@(private = "file")
alph_decode :: proc(chunk: []byte, rgba: []u8, width, height: int) -> bool {
	if len(chunk) <= 1 {
		return false
	}
	method := chunk[0] & 3
	filter := (chunk[0] >> 2) & 3
	if method > 1 || chunk[0] >> 6 != 0 {
		return false
	}
	alpha := make([]u8, width * height, context.temp_allocator)
	if method == 0 {
		if len(chunk) - 1 < len(alpha) {
			return false
		}
		copy(alpha, chunk[1:])
	} else {
		d := Lossless {
			br = {data = chunk[1:]},
		}
		argb, ok := lossless_image(&d, width, height)
		if !ok {
			return false
		}
		for p, i in argb {
			alpha[i] = u8(p >> 8)
		}
	}
	// Unfiltering, row by row from the top.
	for y in 0 ..< height {
		row := alpha[y * width:][:width]
		if filter == 0 {
			break
		}
		if y == 0 || filter == 1 {
			pred: u8 = y == 0 ? 0 : alpha[(y - 1) * width]
			for &a in row {
				a += pred
				pred = a
			}
			continue
		}
		prev := alpha[(y - 1) * width:][:width]
		if filter == 2 {
			for &a, x in row {
				a += prev[x]
			}
		} else {
			left, top_left := prev[0], prev[0]
			for &a, x in row {
				top := prev[x]
				g := int(left) + int(top) - int(top_left)
				a += u8(clamp(g, 0, 255))
				left = a
				top_left = top
			}
		}
	}
	for a, i in alpha {
		rgba[i * 4 + 3] = a
	}
	return true
}

// ---------------------------------------------------------------------------
// VP8: lossy key frames (src/dec/vp8_dec.c, tree_dec.c, quant_dec.c,
// frame_dec.c, src/dsp/dec.c, upsampling.c, src/utils/bit_reader*)

// The boolean decoder, 56 bits at a time.
@(private = "file")
Bool_Reader :: struct {
	data:  []byte,
	pos:   int,
	value: u64,
	rng:   u32, // range - 1
	bits:  int, // bits left in value, past the 8 being decoded
	eof:   bool,
}

@(private = "file")
bool_init :: proc(br: ^Bool_Reader, data: []byte) {
	br^ = {
		data = data,
		rng  = 255 - 1,
		bits = -8,
	}
	bool_load(br)
}

@(private = "file")
bool_load :: #force_inline proc(br: ^Bool_Reader) {
	if br.pos + 8 <= len(br.data) {
		v: u64 = 0
		for i in 0 ..< 7 {
			v = v << 8 | u64(br.data[br.pos + i])
		}
		br.pos += 7
		br.value = v | br.value << 56
		br.bits += 56
	} else if br.pos < len(br.data) {
		br.bits += 8
		br.value = u64(br.data[br.pos]) | br.value << 8
		br.pos += 1
	} else if !br.eof {
		br.value <<= 8
		br.bits += 8
		br.eof = true
	} else {
		br.bits = 0
	}
}

@(private = "file")
get_bit :: #force_inline proc(br: ^Bool_Reader, prob: u8) -> bool {
	rng := br.rng
	if br.bits < 0 {
		bool_load(br)
	}
	pos := uint(br.bits)
	split := (rng * u32(prob)) >> 8
	value := u32(br.value >> pos)
	bit := value > split
	if bit {
		rng -= split
		br.value -= u64(split + 1) << pos
	} else {
		rng = split + 1
	}
	shift := 7 ~ (31 - int(intrinsics.count_leading_zeros(rng)))
	rng <<= uint(shift)
	br.bits -= shift
	br.rng = rng - 1
	return bit
}

@(private = "file")
get_signed :: #force_inline proc(br: ^Bool_Reader, v: int) -> int {
	if br.bits < 0 {
		bool_load(br)
	}
	pos := uint(br.bits)
	split := br.rng >> 1
	value := u32(br.value >> pos)
	mask := i32(split - value) >> 31
	br.bits -= 1
	br.rng = u32(i32(br.rng) + mask) | 1
	br.value -= u64((split + 1) & u32(mask)) << pos
	return (v ~ int(mask)) - int(mask)
}

@(private = "file")
get_value :: proc(br: ^Bool_Reader, bits: int) -> int {
	v := 0
	for b := bits - 1; b >= 0; b -= 1 {
		if get_bit(br, 0x80) {
			v |= 1 << uint(b)
		}
	}
	return v
}

@(private = "file")
get_flag :: #force_inline proc(br: ^Bool_Reader) -> bool {
	return get_value(br, 1) == 1
}

@(private = "file")
get_signed_value :: proc(br: ^Bool_Reader, bits: int) -> int {
	v := get_value(br, bits)
	return get_flag(br) ? -v : v
}

// Intra prediction modes.
@(private = "file")
B_DC_PRED :: 0
@(private = "file")
B_TM_PRED :: 1
@(private = "file")
B_VE_PRED :: 2
@(private = "file")
B_HE_PRED :: 3
@(private = "file")
B_RD_PRED :: 4
@(private = "file")
B_VR_PRED :: 5
@(private = "file")
B_LD_PRED :: 6
@(private = "file")
B_VL_PRED :: 7
@(private = "file")
B_HD_PRED :: 8
@(private = "file")
B_HU_PRED :: 9
@(private = "file")
DC_NOTOP :: 4
@(private = "file")
DC_NOLEFT :: 5
@(private = "file")
DC_NOTOPLEFT :: 6

@(private = "file", rodata)
DC_TABLE := [128]u8 {
	4, 5, 6, 7, 8, 9, 10, 10, 11, 12, 13, 14, 15, 16, 17, 17, 18, 19, 20, 20, 21, 21, 22, 22, 23, 23, 24, 25, 25, 26,
	27, 28, 29, 30, 31, 32, 33, 34, 35, 36, 37, 37, 38, 39, 40, 41, 42, 43, 44, 45, 46, 46, 47, 48, 49, 50, 51, 52, 53, 54,
	55, 56, 57, 58, 59, 60, 61, 62, 63, 64, 65, 66, 67, 68, 69, 70, 71, 72, 73, 74, 75, 76, 76, 77, 78, 79, 80, 81, 82, 83,
	84, 85, 86, 87, 88, 89, 91, 93, 95, 96, 98, 100, 101, 102, 104, 106, 108, 110, 112, 114, 116, 118, 122, 124, 126, 128, 130, 132, 134, 136,
	138, 140, 143, 145, 148, 151, 154, 157,
}

@(private = "file", rodata)
AC_TABLE := [128]u16 {
	4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32, 33,
	34, 35, 36, 37, 38, 39, 40, 41, 42, 43, 44, 45, 46, 47, 48, 49, 50, 51, 52, 53, 54, 55, 56, 57, 58, 60, 62, 64, 66, 68,
	70, 72, 74, 76, 78, 80, 82, 84, 86, 88, 90, 92, 94, 96, 98, 100, 102, 104, 106, 108, 110, 112, 114, 116, 119, 122, 125, 128, 131, 134,
	137, 140, 143, 146, 149, 152, 155, 158, 161, 164, 167, 170, 173, 177, 181, 185, 189, 193, 197, 201, 205, 209, 213, 217, 221, 225, 229, 234, 239, 245,
	249, 254, 259, 264, 269, 274, 279, 284,
}

@(private = "file", rodata)
BANDS := [17]u8{0, 1, 2, 3, 6, 4, 5, 6, 6, 6, 6, 6, 6, 6, 6, 7, 0}

@(private = "file", rodata)
ZIGZAG := [16]u8{0, 1, 4, 8, 5, 2, 3, 6, 9, 12, 13, 10, 7, 11, 14, 15}

@(private = "file")
CAT3456 := [4][]u8{{173, 148, 140}, {176, 155, 140, 135}, {180, 157, 141, 134, 130}, {254, 254, 243, 230, 196, 177, 153, 140, 133, 130, 129}}

@(private = "file")
Quant :: struct {
	y1, y2, uv: [2]int,
}

@(private = "file")
Filter_Info :: struct {
	limit, ilevel, hev: u8,
	inner:              bool,
}

@(private = "file")
MB_Data :: struct {
	coeffs:      [384]i16,
	imodes:      [16]u8,
	uvmode:      u8,
	segment:     u8,
	is_i4x4:     bool,
	skip:        bool,
	non_zero_y:  u32,
	non_zero_uv: u32,
}

// The non-zero flags of the blocks along a macroblock edge.
@(private = "file")
MB_Edge :: struct {
	nz, nz_dc: u8,
}

@(private = "file")
Vp8 :: struct {
	br:           Bool_Reader,
	parts:        [8]Bool_Reader,
	parts_mask:   int,
	mb_w, mb_h:   int,
	use_segment:  bool,
	update_map:   bool,
	absolute:     bool,
	seg_quant:    [4]int,
	seg_filter:   [4]int,
	seg_probs:    [3]u8,
	filter_type:  int,
	level:        int,
	sharpness:    int,
	use_lf_delta: bool,
	ref_lf_delta: [4]int,
	mode_lf_delta: [4]int,
	dqm:          [4]Quant,
	probas:       [4][8][3][11]u8,
	use_skip:     bool,
	skip_p:       u8,
	fstrengths:   [4][2]Filter_Info,
}

@(private = "file")
BPS :: 32
@(private = "file")
Y_OFF :: BPS * 1 + 8
@(private = "file")
U_OFF :: Y_OFF + BPS * 16 + BPS
@(private = "file")
V_OFF :: U_OFF + 16
@(private = "file")
YUV_SIZE :: BPS * 17 + BPS * 9

@(private = "file")
vp8_decode :: proc(data: []byte, allocator := context.allocator) -> (pixels: []u8, width, height: int, ok: bool) {
	if len(data) < 10 {
		return
	}
	bits := u32(data[0]) | u32(data[1]) << 8 | u32(data[2]) << 16
	key_frame := bits & 1 == 0
	partition_length := int(bits >> 5)
	if !key_frame || (bits >> 1) & 7 > 3 || (bits >> 4) & 1 == 0 {
		return
	}
	if data[3] != 0x9d || data[4] != 0x01 || data[5] != 0x2a {
		return
	}
	width = int((u32(data[7]) << 8 | u32(data[6])) & 0x3fff)
	height = int((u32(data[9]) << 8 | u32(data[8])) & 0x3fff)
	if width == 0 || height == 0 {
		return
	}
	buf := data[10:]
	if partition_length > len(buf) {
		return
	}
	dec := new(Vp8, context.temp_allocator)
	dec.mb_w = (width + 15) >> 4
	dec.mb_h = (height + 15) >> 4
	dec.seg_probs = {255, 255, 255}
	dec.absolute = true
	br := &dec.br
	bool_init(br, buf[:partition_length])
	buf = buf[partition_length:]
	get_flag(br) // colour space
	get_flag(br) // clamping type
	// Segments.
	dec.use_segment = get_flag(br)
	if dec.use_segment {
		dec.update_map = get_flag(br)
		if get_flag(br) {
			dec.absolute = get_flag(br)
			for s in 0 ..< 4 {
				dec.seg_quant[s] = get_flag(br) ? get_signed_value(br, 7) : 0
			}
			for s in 0 ..< 4 {
				dec.seg_filter[s] = get_flag(br) ? get_signed_value(br, 6) : 0
			}
		}
		if dec.update_map {
			for s in 0 ..< 3 {
				dec.seg_probs[s] = get_flag(br) ? u8(get_value(br, 8)) : 255
			}
		}
	}
	// The loop filter.
	simple := get_flag(br)
	dec.level = get_value(br, 6)
	dec.sharpness = get_value(br, 3)
	dec.use_lf_delta = get_flag(br)
	if dec.use_lf_delta && get_flag(br) {
		for i in 0 ..< 4 {
			if get_flag(br) {
				dec.ref_lf_delta[i] = get_signed_value(br, 6)
			}
		}
		for i in 0 ..< 4 {
			if get_flag(br) {
				dec.mode_lf_delta[i] = get_signed_value(br, 6)
			}
		}
	}
	dec.filter_type = dec.level == 0 ? 0 : simple ? 1 : 2
	if br.eof {
		return
	}
	// Token partitions.
	last_part := (1 << uint(get_value(br, 2))) - 1
	dec.parts_mask = last_part
	if len(buf) < 3 * last_part {
		return
	}
	sizes := buf
	part := buf[3 * last_part:]
	for p in 0 ..< last_part {
		size := min(int(sizes[0]) | int(sizes[1]) << 8 | int(sizes[2]) << 16, len(part))
		bool_init(&dec.parts[p], part[:size])
		part = part[size:]
		sizes = sizes[3:]
	}
	bool_init(&dec.parts[last_part], part)
	parse_quant(dec)
	get_flag(br) // update_proba: ignored
	for t in 0 ..< 4 {
		for b in 0 ..< 8 {
			for c in 0 ..< 3 {
				for p in 0 ..< 11 {
					dec.probas[t][b][c][p] = get_bit(br, VP8_COEFFS_UPDATE_PROBA[t][b][c][p]) ? u8(get_value(br, 8)) : VP8_COEFFS_PROBA0[t][b][c][p]
				}
			}
		}
	}
	dec.use_skip = get_flag(br)
	if dec.use_skip {
		dec.skip_p = u8(get_value(br, 8))
	}
	filter_strengths(dec)

	// Planes of whole macroblocks, filtered once they are all decoded.
	y_stride, uv_stride := dec.mb_w * 16, dec.mb_w * 8
	plane_y := make([]u8, y_stride * dec.mb_h * 16, context.temp_allocator)
	plane_u := make([]u8, uv_stride * dec.mb_h * 8, context.temp_allocator)
	plane_v := make([]u8, uv_stride * dec.mb_h * 8, context.temp_allocator)
	finfo := make([]Filter_Info, dec.mb_w * dec.mb_h, context.temp_allocator)
	intra_t := make([]u8, 4 * dec.mb_w, context.temp_allocator)
	mb_info := make([]MB_Edge, dec.mb_w + 1, context.temp_allocator) // [0] is the left edge
	mb_data := make([]MB_Data, dec.mb_w, context.temp_allocator)
	top_samples := make([][32]u8, dec.mb_w, context.temp_allocator) // y[16] u[8] v[8]
	yuv := new([YUV_SIZE]u8, context.temp_allocator)
	for mb_y in 0 ..< dec.mb_h {
		intra_l := [4]u8{}
		for mb_x in 0 ..< dec.mb_w {
			parse_intra_mode(dec, &mb_data[mb_x], intra_t[4 * mb_x:][:4], &intra_l)
		}
		if br.eof {
			return
		}
		token_br := &dec.parts[mb_y & dec.parts_mask]
		mb_info[0] = {}
		for mb_x in 0 ..< dec.mb_w {
			block := &mb_data[mb_x]
			mb := &mb_info[mb_x + 1]
			left := &mb_info[0]
			skip := dec.use_skip ? block.skip : false
			if !skip {
				skip = parse_residuals(dec, block, mb, left, token_br)
			} else {
				left.nz, mb.nz = 0, 0
				if !block.is_i4x4 {
					left.nz_dc, mb.nz_dc = 0, 0
				}
				block.non_zero_y, block.non_zero_uv = 0, 0
			}
			if dec.filter_type > 0 {
				f := dec.fstrengths[block.segment][block.is_i4x4 ? 1 : 0]
				f.inner = f.inner || !skip
				finfo[mb_y * dec.mb_w + mb_x] = f
			}
			if token_br.eof {
				return
			}
		}
		reconstruct_row(dec, mb_y, mb_data, top_samples, yuv, plane_y, plane_u, plane_v)
	}
	if dec.filter_type > 0 {
		for mb_y in 0 ..< dec.mb_h {
			for mb_x in 0 ..< dec.mb_w {
				do_filter(dec, finfo[mb_y * dec.mb_w + mb_x], mb_x, mb_y, plane_y, plane_u, plane_v)
			}
		}
	}
	pixels = make([]u8, width * height * 4, allocator)
	upsample(plane_y, plane_u, plane_v, y_stride, uv_stride, width, height, pixels)
	return pixels, width, height, true
}

@(private = "file")
parse_quant :: proc(dec: ^Vp8) {
	br := &dec.br
	base_q0 := get_value(br, 7)
	dqy1_dc := get_flag(br) ? get_signed_value(br, 4) : 0
	dqy2_dc := get_flag(br) ? get_signed_value(br, 4) : 0
	dqy2_ac := get_flag(br) ? get_signed_value(br, 4) : 0
	dquv_dc := get_flag(br) ? get_signed_value(br, 4) : 0
	dquv_ac := get_flag(br) ? get_signed_value(br, 4) : 0
	for i in 0 ..< 4 {
		q: int
		if dec.use_segment {
			q = dec.seg_quant[i]
			if !dec.absolute {
				q += base_q0
			}
		} else if i > 0 {
			dec.dqm[i] = dec.dqm[0]
			continue
		} else {
			q = base_q0
		}
		m := &dec.dqm[i]
		m.y1[0] = int(DC_TABLE[clamp(q + dqy1_dc, 0, 127)])
		m.y1[1] = int(AC_TABLE[clamp(q, 0, 127)])
		m.y2[0] = int(DC_TABLE[clamp(q + dqy2_dc, 0, 127)]) * 2
		m.y2[1] = max((int(AC_TABLE[clamp(q + dqy2_ac, 0, 127)]) * 101581) >> 16, 8)
		m.uv[0] = int(DC_TABLE[clamp(q + dquv_dc, 0, 117)])
		m.uv[1] = int(AC_TABLE[clamp(q + dquv_ac, 0, 127)])
	}
}

@(private = "file")
filter_strengths :: proc(dec: ^Vp8) {
	if dec.filter_type == 0 {
		return
	}
	for s in 0 ..< 4 {
		base := dec.level
		if dec.use_segment {
			base = dec.seg_filter[s]
			if !dec.absolute {
				base += dec.level
			}
		}
		for i4x4 in 0 ..= 1 {
			info := &dec.fstrengths[s][i4x4]
			level := base
			if dec.use_lf_delta {
				level += dec.ref_lf_delta[0]
				if i4x4 == 1 {
					level += dec.mode_lf_delta[0]
				}
			}
			level = clamp(level, 0, 63)
			if level > 0 {
				ilevel := level
				if dec.sharpness > 0 {
					ilevel >>= dec.sharpness > 4 ? uint(2) : uint(1)
					ilevel = min(ilevel, 9 - dec.sharpness)
				}
				ilevel = max(ilevel, 1)
				info.ilevel = u8(ilevel)
				info.limit = u8(2 * level + ilevel)
				info.hev = level >= 40 ? 2 : level >= 15 ? 1 : 0
			} else {
				info.limit = 0
			}
			info.inner = i4x4 == 1
		}
	}
}

@(private = "file")
parse_intra_mode :: proc(dec: ^Vp8, block: ^MB_Data, top: []u8, left: ^[4]u8) {
	br := &dec.br
	block.segment = 0
	if dec.update_map {
		block.segment = !get_bit(br, dec.seg_probs[0]) ? u8(get_bit(br, dec.seg_probs[1])) : u8(get_bit(br, dec.seg_probs[2])) + 2
	}
	if dec.use_skip {
		block.skip = get_bit(br, dec.skip_p)
	}
	block.is_i4x4 = !get_bit(br, 145)
	if !block.is_i4x4 {
		ymode: u8 = get_bit(br, 156) ? (get_bit(br, 128) ? B_TM_PRED : B_HE_PRED) : (get_bit(br, 163) ? B_VE_PRED : B_DC_PRED)
		block.imodes[0] = ymode
		for i in 0 ..< 4 {
			top[i] = ymode
			left[i] = ymode
		}
	} else {
		for y in 0 ..< 4 {
			ymode := left[y]
			for x in 0 ..< 4 {
				prob := &VP8_BMODES_PROBA[top[x]][ymode]
				switch {
				case !get_bit(br, prob[0]):
					ymode = B_DC_PRED
				case !get_bit(br, prob[1]):
					ymode = B_TM_PRED
				case !get_bit(br, prob[2]):
					ymode = B_VE_PRED
				case !get_bit(br, prob[3]):
					ymode = !get_bit(br, prob[4]) ? B_HE_PRED : (!get_bit(br, prob[5]) ? B_RD_PRED : B_VR_PRED)
				case:
					ymode = !get_bit(br, prob[6]) ? B_LD_PRED : (!get_bit(br, prob[7]) ? B_VL_PRED : (!get_bit(br, prob[8]) ? B_HD_PRED : B_HU_PRED))
				}
				top[x] = ymode
			}
			copy(block.imodes[4 * y:][:4], top)
			left[y] = ymode
		}
	}
	block.uvmode = !get_bit(br, 142) ? B_DC_PRED : !get_bit(br, 114) ? B_VE_PRED : get_bit(br, 183) ? B_TM_PRED : B_HE_PRED
}

@(private = "file")
large_value :: proc(br: ^Bool_Reader, p: ^[11]u8) -> int {
	v: int
	if !get_bit(br, p[3]) {
		if !get_bit(br, p[4]) {
			v = 2
		} else {
			v = 3 + int(get_bit(br, p[5]))
		}
	} else if !get_bit(br, p[6]) {
		if !get_bit(br, p[7]) {
			v = 5 + int(get_bit(br, 159))
		} else {
			v = 7 + 2 * int(get_bit(br, 165))
			v += int(get_bit(br, 145))
		}
	} else {
		bit1 := int(get_bit(br, p[8]))
		bit0 := int(get_bit(br, p[9 + bit1]))
		cat := 2 * bit1 + bit0
		v = 0
		for prob in CAT3456[cat] {
			v += v + int(get_bit(br, prob))
		}
		v += 3 + (8 << uint(cat))
	}
	return v
}

// The coefficients of one 4x4 block from position n; returns the position
// after the last non-zero one.
@(private = "file")
get_coeffs :: proc(br: ^Bool_Reader, prob: ^[8][3][11]u8, ctx: int, dq: [2]int, n: int, out: []i16) -> int {
	n := n
	p := &prob[BANDS[n]][ctx]
	for ; n < 16; n += 1 {
		if !get_bit(br, p[0]) {
			return n
		}
		for !get_bit(br, p[1]) {
			n += 1
			p = &prob[BANDS[n]][0]
			if n == 16 {
				return 16
			}
		}
		v: int
		if !get_bit(br, p[2]) {
			v = 1
			p = &prob[BANDS[n + 1]][1]
		} else {
			v = large_value(br, p)
			p = &prob[BANDS[n + 1]][2]
		}
		out[ZIGZAG[n]] = i16(get_signed(br, v) * dq[n > 0 ? 1 : 0])
	}
	return 16
}

@(private = "file")
nz_code_bits :: #force_inline proc(nz_coeffs: u32, nz: int, dc_nz: bool) -> u32 {
	return nz_coeffs << 2 | (nz > 3 ? 3 : nz > 1 ? 2 : u32(dc_nz))
}

// ParseResiduals: true when every coefficient is zero.
@(private = "file")
parse_residuals :: proc(dec: ^Vp8, block: ^MB_Data, mb, left: ^MB_Edge, br: ^Bool_Reader) -> bool {
	q := dec.dqm[block.segment]
	dst := block.coeffs[:]
	for &c in dst {
		c = 0
	}
	first: int
	ac: ^[8][3][11]u8
	if !block.is_i4x4 {
		dc: [16]i16
		ctx := int(mb.nz_dc + left.nz_dc)
		nz := get_coeffs(br, &dec.probas[1], ctx, q.y2, 0, dc[:])
		mb.nz_dc = u8(nz > 0)
		left.nz_dc = mb.nz_dc
		if nz > 1 {
			transform_wht(&dc, dst)
		} else {
			dc0 := (i32(dc[0]) + 3) >> 3
			for i := 0; i < 256; i += 16 {
				dst[i] = i16(dc0)
			}
		}
		first = 1
		ac = &dec.probas[0]
	} else {
		first = 0
		ac = &dec.probas[3]
	}
	non_zero_y, non_zero_uv: u32
	tnz := mb.nz & 0x0f
	lnz := left.nz & 0x0f
	off := 0
	for _ in 0 ..< 4 {
		l := lnz & 1
		nz_coeffs: u32 = 0
		for _ in 0 ..< 4 {
			ctx := int(l + (tnz & 1))
			nz := get_coeffs(br, ac, ctx, q.y1, first, dst[off:])
			l = u8(nz > first)
			tnz = (tnz >> 1) | (l << 7)
			nz_coeffs = nz_code_bits(nz_coeffs, nz, dst[off] != 0)
			off += 16
		}
		tnz >>= 4
		lnz = (lnz >> 1) | (l << 7)
		non_zero_y = (non_zero_y << 8) | nz_coeffs
	}
	out_t_nz := u32(tnz)
	out_l_nz := u32(lnz >> 4)
	for ch := uint(0); ch < 4; ch += 2 {
		nz_coeffs: u32 = 0
		tnz = mb.nz >> (4 + ch)
		lnz = left.nz >> (4 + ch)
		for _ in 0 ..< 2 {
			l := lnz & 1
			for _ in 0 ..< 2 {
				ctx := int(l + (tnz & 1))
				nz := get_coeffs(br, &dec.probas[2], ctx, q.uv, 0, dst[off:])
				l = u8(nz > 0)
				tnz = (tnz >> 1) | (l << 3)
				nz_coeffs = nz_code_bits(nz_coeffs, nz, dst[off] != 0)
				off += 16
			}
			tnz >>= 2
			lnz = (lnz >> 1) | (l << 5)
		}
		non_zero_uv |= nz_coeffs << (4 * ch)
		out_t_nz |= (u32(tnz) << 4) << ch
		out_l_nz |= u32(lnz & 0xf0) << ch
	}
	mb.nz = u8(out_t_nz)
	left.nz = u8(out_l_nz)
	block.non_zero_y = non_zero_y
	block.non_zero_uv = non_zero_uv
	return non_zero_y | non_zero_uv == 0
}

@(private = "file")
transform_wht :: proc(input: ^[16]i16, out: []i16) {
	tmp: [16]i32
	for i in 0 ..< 4 {
		a0 := i32(input[0 + i]) + i32(input[12 + i])
		a1 := i32(input[4 + i]) + i32(input[8 + i])
		a2 := i32(input[4 + i]) - i32(input[8 + i])
		a3 := i32(input[0 + i]) - i32(input[12 + i])
		tmp[0 + i] = a0 + a1
		tmp[8 + i] = a0 - a1
		tmp[4 + i] = a3 + a2
		tmp[12 + i] = a3 - a2
	}
	o := 0
	for i in 0 ..< 4 {
		dc := tmp[0 + i * 4] + 3
		a0 := dc + tmp[3 + i * 4]
		a1 := tmp[1 + i * 4] + tmp[2 + i * 4]
		a2 := tmp[1 + i * 4] - tmp[2 + i * 4]
		a3 := dc - tmp[3 + i * 4]
		out[o + 0] = i16((a0 + a1) >> 3)
		out[o + 16] = i16((a3 + a2) >> 3)
		out[o + 32] = i16((a0 - a1) >> 3)
		out[o + 48] = i16((a3 - a2) >> 3)
		o += 64
	}
}

@(private = "file")
mul1 :: #force_inline proc(a: i32) -> i32 {
	return ((a * 20091) >> 16) + a
}

@(private = "file")
mul2 :: #force_inline proc(a: i32) -> i32 {
	return (a * 35468) >> 16
}

@(private = "file")
clip_8b :: #force_inline proc(v: i32) -> u8 {
	return v & ~i32(0xff) == 0 ? u8(v) : v < 0 ? 0 : 255
}

@(private = "file")
store :: #force_inline proc(b: ^[YUV_SIZE]u8, d: int, v: i32) {
	b[d] = clip_8b(i32(b[d]) + (v >> 3))
}

@(private = "file")
transform_one :: proc(input: []i16, b: ^[YUV_SIZE]u8, d: int) #no_bounds_check {
	c: [16]i32
	for i in 0 ..< 4 {
		a := i32(input[i]) + i32(input[8 + i])
		bb := i32(input[i]) - i32(input[8 + i])
		cc := mul2(i32(input[4 + i])) - mul1(i32(input[12 + i]))
		dd := mul1(i32(input[4 + i])) + mul2(i32(input[12 + i]))
		c[i * 4 + 0] = a + dd
		c[i * 4 + 1] = bb + cc
		c[i * 4 + 2] = bb - cc
		c[i * 4 + 3] = a - dd
	}
	for i in 0 ..< 4 {
		dc := c[i] + 4
		a := dc + c[8 + i]
		bb := dc - c[8 + i]
		cc := mul2(c[4 + i]) - mul1(c[12 + i])
		dd := mul1(c[4 + i]) + mul2(c[12 + i])
		row := d + i * BPS
		store(b, row + 0, a + dd)
		store(b, row + 1, bb + cc)
		store(b, row + 2, bb - cc)
		store(b, row + 3, a - dd)
	}
}

@(private = "file")
transform_ac3 :: proc(input: []i16, b: ^[YUV_SIZE]u8, d: int) {
	a := i32(input[0]) + 4
	c4 := mul2(i32(input[4]))
	d4 := mul1(i32(input[4]))
	c1 := mul2(i32(input[1]))
	d1 := mul1(i32(input[1]))
	rows := [4]i32{a + d4, a + c4, a - c4, a - d4}
	for dc, y in rows {
		row := d + y * BPS
		store(b, row + 0, dc + d1)
		store(b, row + 1, dc + c1)
		store(b, row + 2, dc - c1)
		store(b, row + 3, dc - d1)
	}
}

@(private = "file")
transform_dc :: proc(input: []i16, b: ^[YUV_SIZE]u8, d: int) {
	dc := i32(input[0]) + 4
	for j in 0 ..< 4 {
		for i in 0 ..< 4 {
			store(b, d + i + j * BPS, dc)
		}
	}
}

@(private = "file")
do_transform :: proc(bits: u32, input: []i16, b: ^[YUV_SIZE]u8, d: int) {
	switch bits >> 30 {
	case 3:
		transform_one(input, b, d)
	case 2:
		transform_ac3(input, b, d)
	case 1:
		transform_dc(input, b, d)
	}
}

@(private = "file")
do_uv_transform :: proc(bits: u32, input: []i16, b: ^[YUV_SIZE]u8, d: int) {
	if bits & 0xff == 0 {
		return
	}
	offsets := [4]int{0, 4, 4 * BPS, 4 * BPS + 4}
	for o, i in offsets {
		block := input[i * 16:]
		if bits & 0xaa != 0 {
			transform_one(block, b, d + o)
		} else if block[0] != 0 {
			transform_dc(block, b, d + o)
		}
	}
}

@(private = "file")
fill :: #force_inline proc(b: ^[YUV_SIZE]u8, d, size: int, v: u8) {
	for j in 0 ..< size {
		for i in 0 ..< size {
			b[d + j * BPS + i] = v
		}
	}
}

@(private = "file")
true_motion :: proc(b: ^[YUV_SIZE]u8, d, size: int) {
	top_left := i32(b[d - BPS - 1])
	for y in 0 ..< size {
		left := i32(b[d + y * BPS - 1])
		for x in 0 ..< size {
			b[d + y * BPS + x] = clip_8b(left + i32(b[d - BPS + x]) - top_left)
		}
	}
}

// The 16x16 luma and 8x8 chroma predictions (DC with its edge variants).
@(private = "file")
predict_block :: proc(b: ^[YUV_SIZE]u8, d, size, mode: int) {
	shift := size == 16 ? uint(5) : uint(4)
	switch mode {
	case B_DC_PRED:
		dc := size
		for j in 0 ..< size {
			dc += int(b[d - 1 + j * BPS]) + int(b[d + j - BPS])
		}
		fill(b, d, size, u8(dc >> shift))
	case B_TM_PRED:
		true_motion(b, d, size)
	case B_VE_PRED:
		for j in 0 ..< size {
			copy(b[d + j * BPS:][:size], b[d - BPS:][:size])
		}
	case B_HE_PRED:
		for j in 0 ..< size {
			v := b[d + j * BPS - 1]
			for i in 0 ..< size {
				b[d + j * BPS + i] = v
			}
		}
	case DC_NOTOP:
		dc := size / 2
		for j in 0 ..< size {
			dc += int(b[d - 1 + j * BPS])
		}
		fill(b, d, size, u8(dc >> (shift - 1)))
	case DC_NOLEFT:
		dc := size / 2
		for i in 0 ..< size {
			dc += int(b[d + i - BPS])
		}
		fill(b, d, size, u8(dc >> (shift - 1)))
	case DC_NOTOPLEFT:
		fill(b, d, size, 0x80)
	}
}

@(private = "file")
avg3 :: #force_inline proc(a, b, c: int) -> u8 {
	return u8((a + 2 * b + c + 2) >> 2)
}

@(private = "file")
avg2 :: #force_inline proc(a, b: int) -> u8 {
	return u8((a + b + 1) >> 1)
}

// The ten 4x4 luma predictions.
@(private = "file")
predict4 :: proc(buf: ^[YUV_SIZE]u8, d: int, mode: u8) {
	at :: #force_inline proc(buf: ^[YUV_SIZE]u8, d, x, y: int) -> int {
		return int(buf[d + x + y * BPS])
	}
	put :: #force_inline proc(buf: ^[YUV_SIZE]u8, d, x, y: int, v: u8) {
		buf[d + x + y * BPS] = v
	}
	I, J, K, L := at(buf, d, -1, 0), at(buf, d, -1, 1), at(buf, d, -1, 2), at(buf, d, -1, 3)
	X := at(buf, d, -1, -1)
	A, B, C, D := at(buf, d, 0, -1), at(buf, d, 1, -1), at(buf, d, 2, -1), at(buf, d, 3, -1)
	E, F, G, H := at(buf, d, 4, -1), at(buf, d, 5, -1), at(buf, d, 6, -1), at(buf, d, 7, -1)
	switch mode {
	case B_DC_PRED:
		dc := 4 + A + B + C + D + I + J + K + L
		fill(buf, d, 4, u8(dc >> 3))
	case B_TM_PRED:
		true_motion(buf, d, 4)
	case B_VE_PRED:
		vals := [4]u8{avg3(X, A, B), avg3(A, B, C), avg3(B, C, D), avg3(C, D, E)}
		for y in 0 ..< 4 {
			for x in 0 ..< 4 {
				put(buf, d, x, y, vals[x])
			}
		}
	case B_HE_PRED:
		vals := [4]u8{avg3(X, I, J), avg3(I, J, K), avg3(J, K, L), avg3(K, L, L)}
		for y in 0 ..< 4 {
			for x in 0 ..< 4 {
				put(buf, d, x, y, vals[y])
			}
		}
	case B_RD_PRED:
		// Each diagonal x - y holds one value.
		vals := [7]u8{avg3(J, K, L), avg3(I, J, K), avg3(X, I, J), avg3(A, X, I), avg3(B, A, X), avg3(C, B, A), avg3(D, C, B)}
		for y in 0 ..< 4 {
			for x in 0 ..< 4 {
				put(buf, d, x, y, vals[x - y + 3])
			}
		}
	case B_LD_PRED:
		vals := [7]u8{avg3(A, B, C), avg3(B, C, D), avg3(C, D, E), avg3(D, E, F), avg3(E, F, G), avg3(F, G, H), avg3(G, H, H)}
		for y in 0 ..< 4 {
			for x in 0 ..< 4 {
				put(buf, d, x, y, vals[x + y])
			}
		}
	case B_VR_PRED:
		put(buf, d, 0, 0, avg2(X, A)); put(buf, d, 1, 2, avg2(X, A))
		put(buf, d, 1, 0, avg2(A, B)); put(buf, d, 2, 2, avg2(A, B))
		put(buf, d, 2, 0, avg2(B, C)); put(buf, d, 3, 2, avg2(B, C))
		put(buf, d, 3, 0, avg2(C, D))
		put(buf, d, 0, 3, avg3(K, J, I))
		put(buf, d, 0, 2, avg3(J, I, X))
		put(buf, d, 0, 1, avg3(I, X, A)); put(buf, d, 1, 3, avg3(I, X, A))
		put(buf, d, 1, 1, avg3(X, A, B)); put(buf, d, 2, 3, avg3(X, A, B))
		put(buf, d, 2, 1, avg3(A, B, C)); put(buf, d, 3, 3, avg3(A, B, C))
		put(buf, d, 3, 1, avg3(B, C, D))
	case B_VL_PRED:
		put(buf, d, 0, 0, avg2(A, B))
		put(buf, d, 1, 0, avg2(B, C)); put(buf, d, 0, 2, avg2(B, C))
		put(buf, d, 2, 0, avg2(C, D)); put(buf, d, 1, 2, avg2(C, D))
		put(buf, d, 3, 0, avg2(D, E)); put(buf, d, 2, 2, avg2(D, E))
		put(buf, d, 0, 1, avg3(A, B, C))
		put(buf, d, 1, 1, avg3(B, C, D)); put(buf, d, 0, 3, avg3(B, C, D))
		put(buf, d, 2, 1, avg3(C, D, E)); put(buf, d, 1, 3, avg3(C, D, E))
		put(buf, d, 3, 1, avg3(D, E, F)); put(buf, d, 2, 3, avg3(D, E, F))
		put(buf, d, 3, 2, avg3(E, F, G))
		put(buf, d, 3, 3, avg3(F, G, H))
	case B_HU_PRED:
		put(buf, d, 0, 0, avg2(I, J))
		put(buf, d, 2, 0, avg2(J, K)); put(buf, d, 0, 1, avg2(J, K))
		put(buf, d, 2, 1, avg2(K, L)); put(buf, d, 0, 2, avg2(K, L))
		put(buf, d, 1, 0, avg3(I, J, K))
		put(buf, d, 3, 0, avg3(J, K, L)); put(buf, d, 1, 1, avg3(J, K, L))
		put(buf, d, 3, 1, avg3(K, L, L)); put(buf, d, 1, 2, avg3(K, L, L))
		put(buf, d, 3, 2, u8(L)); put(buf, d, 2, 2, u8(L))
		put(buf, d, 0, 3, u8(L)); put(buf, d, 1, 3, u8(L)); put(buf, d, 2, 3, u8(L)); put(buf, d, 3, 3, u8(L))
	case B_HD_PRED:
		put(buf, d, 0, 0, avg2(I, X)); put(buf, d, 2, 1, avg2(I, X))
		put(buf, d, 0, 1, avg2(J, I)); put(buf, d, 2, 2, avg2(J, I))
		put(buf, d, 0, 2, avg2(K, J)); put(buf, d, 2, 3, avg2(K, J))
		put(buf, d, 0, 3, avg2(L, K))
		put(buf, d, 3, 0, avg3(A, B, C))
		put(buf, d, 2, 0, avg3(X, A, B))
		put(buf, d, 1, 0, avg3(I, X, A)); put(buf, d, 3, 1, avg3(I, X, A))
		put(buf, d, 1, 1, avg3(J, I, X)); put(buf, d, 3, 2, avg3(J, I, X))
		put(buf, d, 1, 2, avg3(K, J, I)); put(buf, d, 3, 3, avg3(K, J, I))
		put(buf, d, 1, 3, avg3(L, K, J))
	}
}

@(private = "file")
check_mode :: #force_inline proc(mb_x, mb_y: int, mode: u8) -> int {
	if mode == B_DC_PRED {
		if mb_x == 0 {
			return mb_y == 0 ? DC_NOTOPLEFT : DC_NOLEFT
		}
		return mb_y == 0 ? DC_NOTOP : B_DC_PRED
	}
	return int(mode)
}

@(private = "file", rodata)
SCAN := [16]int {
	0 + 0 * BPS, 4 + 0 * BPS, 8 + 0 * BPS, 12 + 0 * BPS,
	0 + 4 * BPS, 4 + 4 * BPS, 8 + 4 * BPS, 12 + 4 * BPS,
	0 + 8 * BPS, 4 + 8 * BPS, 8 + 8 * BPS, 12 + 8 * BPS,
	0 + 12 * BPS, 4 + 12 * BPS, 8 + 12 * BPS, 12 + 12 * BPS,
}

// ReconstructRow: predicts and adds the residuals of a macroblock row in a
// work block bordered by the samples left and above, then copies it out.
@(private = "file")
reconstruct_row :: proc(dec: ^Vp8, mb_y: int, mb_data: []MB_Data, top_samples: [][32]u8, b: ^[YUV_SIZE]u8, py, pu, pv: []u8) {
	for j in 0 ..< 16 {
		b[Y_OFF + j * BPS - 1] = 129
	}
	for j in 0 ..< 8 {
		b[U_OFF + j * BPS - 1] = 129
		b[V_OFF + j * BPS - 1] = 129
	}
	if mb_y > 0 {
		b[Y_OFF - 1 - BPS] = 129
		b[U_OFF - 1 - BPS] = 129
		b[V_OFF - 1 - BPS] = 129
	} else {
		for i in 0 ..< 16 + 4 + 1 {
			b[Y_OFF - BPS - 1 + i] = 127
		}
		for i in 0 ..< 8 + 1 {
			b[U_OFF - BPS - 1 + i] = 127
			b[V_OFF - BPS - 1 + i] = 127
		}
	}
	y_stride, uv_stride := dec.mb_w * 16, dec.mb_w * 8
	for mb_x in 0 ..< dec.mb_w {
		block := &mb_data[mb_x]
		if mb_x > 0 {
			for j in -1 ..< 16 {
				copy(b[Y_OFF + j * BPS - 4:][:4], b[Y_OFF + j * BPS + 12:][:4])
			}
			for j in -1 ..< 8 {
				copy(b[U_OFF + j * BPS - 4:][:4], b[U_OFF + j * BPS + 4:][:4])
				copy(b[V_OFF + j * BPS - 4:][:4], b[V_OFF + j * BPS + 4:][:4])
			}
		}
		top := &top_samples[mb_x]
		coeffs := block.coeffs[:]
		bits := block.non_zero_y
		if mb_y > 0 {
			copy(b[Y_OFF - BPS:][:16], top[0:16])
			copy(b[U_OFF - BPS:][:8], top[16:24])
			copy(b[V_OFF - BPS:][:8], top[24:32])
		}
		if block.is_i4x4 {
			top_right := Y_OFF - BPS + 16
			if mb_y > 0 {
				if mb_x >= dec.mb_w - 1 {
					for i in 0 ..< 4 {
						b[top_right + i] = top[15]
					}
				} else {
					copy(b[top_right:][:4], top_samples[mb_x + 1][0:4])
				}
			}
			for r in 1 ..= 3 {
				copy(b[top_right + r * 4 * BPS:][:4], b[top_right:][:4])
			}
			for n in 0 ..< 16 {
				d := Y_OFF + SCAN[n]
				predict4(b, d, block.imodes[n])
				do_transform(bits, coeffs[n * 16:], b, d)
				bits <<= 2
			}
		} else {
			predict_block(b, Y_OFF, 16, check_mode(mb_x, mb_y, block.imodes[0]))
			if bits != 0 {
				for n in 0 ..< 16 {
					do_transform(bits, coeffs[n * 16:], b, Y_OFF + SCAN[n])
					bits <<= 2
				}
			}
		}
		uv_mode := check_mode(mb_x, mb_y, block.uvmode)
		predict_block(b, U_OFF, 8, uv_mode)
		predict_block(b, V_OFF, 8, uv_mode)
		do_uv_transform(block.non_zero_uv >> 0, coeffs[16 * 16:], b, U_OFF)
		do_uv_transform(block.non_zero_uv >> 8, coeffs[20 * 16:], b, V_OFF)
		if mb_y < dec.mb_h - 1 {
			copy(top[0:16], b[Y_OFF + 15 * BPS:][:16])
			copy(top[16:24], b[U_OFF + 7 * BPS:][:8])
			copy(top[24:32], b[V_OFF + 7 * BPS:][:8])
		}
		for j in 0 ..< 16 {
			copy(py[(mb_y * 16 + j) * y_stride + mb_x * 16:][:16], b[Y_OFF + j * BPS:][:16])
		}
		for j in 0 ..< 8 {
			copy(pu[(mb_y * 8 + j) * uv_stride + mb_x * 8:][:8], b[U_OFF + j * BPS:][:8])
			copy(pv[(mb_y * 8 + j) * uv_stride + mb_x * 8:][:8], b[V_OFF + j * BPS:][:8])
		}
	}
}

// --- The loop filter (src/dsp/dec.c), on whole planes.

@(private = "file")
sclip1 :: #force_inline proc(v: int) -> int {
	return clamp(v, -128, 127)
}

@(private = "file")
sclip2 :: #force_inline proc(v: int) -> int {
	return clamp(v, -16, 15)
}

@(private = "file")
clip1 :: #force_inline proc(v: int) -> u8 {
	return u8(clamp(v, 0, 255))
}

@(private = "file")
do_filter2 :: #force_inline proc(p: []u8, i, step: int) {
	p1, p0, q0, q1 := int(p[i - 2 * step]), int(p[i - step]), int(p[i]), int(p[i + step])
	a := 3 * (q0 - p0) + sclip1(p1 - q1)
	a1 := sclip2((a + 4) >> 3)
	a2 := sclip2((a + 3) >> 3)
	p[i - step] = clip1(p0 + a2)
	p[i] = clip1(q0 - a1)
}

@(private = "file")
do_filter4 :: #force_inline proc(p: []u8, i, step: int) {
	p1, p0, q0, q1 := int(p[i - 2 * step]), int(p[i - step]), int(p[i]), int(p[i + step])
	a := 3 * (q0 - p0)
	a1 := sclip2((a + 4) >> 3)
	a2 := sclip2((a + 3) >> 3)
	a3 := (a1 + 1) >> 1
	p[i - 2 * step] = clip1(p1 + a3)
	p[i - step] = clip1(p0 + a2)
	p[i] = clip1(q0 - a1)
	p[i + step] = clip1(q1 - a3)
}

@(private = "file")
do_filter6 :: #force_inline proc(p: []u8, i, step: int) {
	p2, p1, p0 := int(p[i - 3 * step]), int(p[i - 2 * step]), int(p[i - step])
	q0, q1, q2 := int(p[i]), int(p[i + step]), int(p[i + 2 * step])
	a := sclip1(3 * (q0 - p0) + sclip1(p1 - q1))
	a1 := (27 * a + 63) >> 7
	a2 := (18 * a + 63) >> 7
	a3 := (9 * a + 63) >> 7
	p[i - 3 * step] = clip1(p2 + a3)
	p[i - 2 * step] = clip1(p1 + a2)
	p[i - step] = clip1(p0 + a1)
	p[i] = clip1(q0 - a1)
	p[i + step] = clip1(q1 - a2)
	p[i + 2 * step] = clip1(q2 - a3)
}

@(private = "file")
hev :: #force_inline proc(p: []u8, i, step, thresh: int) -> bool {
	p1, p0, q0, q1 := int(p[i - 2 * step]), int(p[i - step]), int(p[i]), int(p[i + step])
	return abs(p1 - p0) > thresh || abs(q1 - q0) > thresh
}

@(private = "file")
needs_filter :: #force_inline proc(p: []u8, i, step, t: int) -> bool {
	p1, p0, q0, q1 := int(p[i - 2 * step]), int(p[i - step]), int(p[i]), int(p[i + step])
	return 4 * abs(p0 - q0) + abs(p1 - q1) <= t
}

@(private = "file")
needs_filter2 :: #force_inline proc(p: []u8, i, step, t, it: int) -> bool {
	p3, p2, p1, p0 := int(p[i - 4 * step]), int(p[i - 3 * step]), int(p[i - 2 * step]), int(p[i - step])
	q0, q1, q2, q3 := int(p[i]), int(p[i + step]), int(p[i + 2 * step]), int(p[i + 3 * step])
	if 4 * abs(p0 - q0) + abs(p1 - q1) > t {
		return false
	}
	return abs(p3 - p2) <= it && abs(p2 - p1) <= it && abs(p1 - p0) <= it && abs(q3 - q2) <= it && abs(q2 - q1) <= it && abs(q1 - q0) <= it
}

// Filters `size` pixels across an edge: hstride steps across it, vstride along it.
@(private = "file")
simple_filter :: proc(p: []u8, i, hstride, vstride, thresh: int) {
	thresh2 := 2 * thresh + 1
	for k in 0 ..< 16 {
		at := i + k * vstride
		if needs_filter(p, at, hstride, thresh2) {
			do_filter2(p, at, hstride)
		}
	}
}

@(private = "file")
filter_loop :: proc(p: []u8, i, hstride, vstride, size, thresh, ithresh, hev_thresh: int, inner: bool) {
	thresh2 := 2 * thresh + 1
	for k in 0 ..< size {
		at := i + k * vstride
		if needs_filter2(p, at, hstride, thresh2, ithresh) {
			if hev(p, at, hstride, hev_thresh) {
				do_filter2(p, at, hstride)
			} else if inner {
				do_filter4(p, at, hstride)
			} else {
				do_filter6(p, at, hstride)
			}
		}
	}
}

@(private = "file")
do_filter :: proc(dec: ^Vp8, f: Filter_Info, mb_x, mb_y: int, py, pu, pv: []u8) {
	limit := int(f.limit)
	if limit == 0 {
		return
	}
	ys := dec.mb_w * 16
	y := mb_y * 16 * ys + mb_x * 16
	if dec.filter_type == 1 {
		if mb_x > 0 {
			simple_filter(py, y, 1, ys, limit + 4)
		}
		if f.inner {
			for k in 1 ..= 3 {
				simple_filter(py, y + 4 * k, 1, ys, limit)
			}
		}
		if mb_y > 0 {
			simple_filter(py, y, ys, 1, limit + 4)
		}
		if f.inner {
			for k in 1 ..= 3 {
				simple_filter(py, y + 4 * k * ys, ys, 1, limit)
			}
		}
		return
	}
	uvs := dec.mb_w * 8
	uv := mb_y * 8 * uvs + mb_x * 8
	il, hv := int(f.ilevel), int(f.hev)
	if mb_x > 0 {
		filter_loop(py, y, 1, ys, 16, limit + 4, il, hv, false)
		filter_loop(pu, uv, 1, uvs, 8, limit + 4, il, hv, false)
		filter_loop(pv, uv, 1, uvs, 8, limit + 4, il, hv, false)
	}
	if f.inner {
		for k in 1 ..= 3 {
			filter_loop(py, y + 4 * k, 1, ys, 16, limit, il, hv, true)
		}
		filter_loop(pu, uv + 4, 1, uvs, 8, limit, il, hv, true)
		filter_loop(pv, uv + 4, 1, uvs, 8, limit, il, hv, true)
	}
	if mb_y > 0 {
		filter_loop(py, y, ys, 1, 16, limit + 4, il, hv, false)
		filter_loop(pu, uv, uvs, 1, 8, limit + 4, il, hv, false)
		filter_loop(pv, uv, uvs, 1, 8, limit + 4, il, hv, false)
	}
	if f.inner {
		for k in 1 ..= 3 {
			filter_loop(py, y + 4 * k * ys, ys, 1, 16, limit, il, hv, true)
		}
		filter_loop(pu, uv + 4 * uvs, uvs, 1, 8, limit, il, hv, true)
		filter_loop(pv, uv + 4 * uvs, uvs, 1, 8, limit, il, hv, true)
	}
}

// --- YUV to RGB with libwebp's "fancy" chroma upsampling (src/dsp/upsampling.c, yuv.h)

@(private = "file")
yuv_clip8 :: #force_inline proc(v: int) -> u8 {
	return v & ~int(16383) == 0 ? u8(v >> 6) : v < 0 ? 0 : 255
}

@(private = "file")
yuv_to_rgba :: #force_inline proc(y, u, v: int, dst: []u8) {
	yy := (y * 19077) >> 8
	dst[0] = yuv_clip8(yy + ((v * 26149) >> 8) - 14234)
	dst[1] = yuv_clip8(yy - ((u * 6419) >> 8) - ((v * 13320) >> 8) + 8708)
	dst[2] = yuv_clip8(yy + ((u * 33050) >> 8) - 17685)
	dst[3] = 255
}

// UpsampleRgbaLinePair: two luma rows between two chroma rows.
@(private = "file")
upsample_pair :: proc(top_y, bottom_y: []u8, top_u, top_v, cur_u, cur_v: []u8, top_dst, bottom_dst: []u8, n: int) {
	last_pair := (n - 1) >> 1
	tl_u, tl_v := int(top_u[0]), int(top_v[0])
	l_u, l_v := int(cur_u[0]), int(cur_v[0])
	yuv_to_rgba(int(top_y[0]), (3 * tl_u + l_u + 2) >> 2, (3 * tl_v + l_v + 2) >> 2, top_dst)
	if bottom_y != nil {
		yuv_to_rgba(int(bottom_y[0]), (3 * l_u + tl_u + 2) >> 2, (3 * l_v + tl_v + 2) >> 2, bottom_dst)
	}
	for x in 1 ..= last_pair {
		t_u, t_v := int(top_u[x]), int(top_v[x])
		u, v := int(cur_u[x]), int(cur_v[x])
		avg_u := tl_u + t_u + l_u + u + 8
		avg_v := tl_v + t_v + l_v + v + 8
		d12_u := (avg_u + 2 * (t_u + l_u)) >> 3
		d12_v := (avg_v + 2 * (t_v + l_v)) >> 3
		d03_u := (avg_u + 2 * (tl_u + u)) >> 3
		d03_v := (avg_v + 2 * (tl_v + v)) >> 3
		yuv_to_rgba(int(top_y[2 * x - 1]), (d12_u + tl_u) >> 1, (d12_v + tl_v) >> 1, top_dst[(2 * x - 1) * 4:])
		yuv_to_rgba(int(top_y[2 * x]), (d03_u + t_u) >> 1, (d03_v + t_v) >> 1, top_dst[2 * x * 4:])
		if bottom_y != nil {
			yuv_to_rgba(int(bottom_y[2 * x - 1]), (d03_u + l_u) >> 1, (d03_v + l_v) >> 1, bottom_dst[(2 * x - 1) * 4:])
			yuv_to_rgba(int(bottom_y[2 * x]), (d12_u + u) >> 1, (d12_v + v) >> 1, bottom_dst[2 * x * 4:])
		}
		tl_u, tl_v = t_u, t_v
		l_u, l_v = u, v
	}
	if n & 1 == 0 {
		yuv_to_rgba(int(top_y[n - 1]), (3 * tl_u + l_u + 2) >> 2, (3 * tl_v + l_v + 2) >> 2, top_dst[(n - 1) * 4:])
		if bottom_y != nil {
			yuv_to_rgba(int(bottom_y[n - 1]), (3 * l_u + tl_u + 2) >> 2, (3 * l_v + tl_v + 2) >> 2, bottom_dst[(n - 1) * 4:])
		}
	}
}

@(private = "file")
upsample :: proc(py, pu, pv: []u8, ys, uvs, width, height: int, out: []u8) {
	row :: #force_inline proc(p: []u8, stride, y: int) -> []u8 {
		return p[y * stride:][:stride]
	}
	stride := width * 4
	upsample_pair(row(py, ys, 0), nil, row(pu, uvs, 0), row(pv, uvs, 0), row(pu, uvs, 0), row(pv, uvs, 0), row(out, stride, 0), nil, width)
	y := 1
	for ; y + 1 < height; y += 2 {
		t, c := (y - 1) >> 1, (y + 1) >> 1
		upsample_pair(row(py, ys, y), row(py, ys, y + 1), row(pu, uvs, t), row(pv, uvs, t), row(pu, uvs, c), row(pv, uvs, c), row(out, stride, y), row(out, stride, y + 1), width)
	}
	if y < height {
		c := (y - 1) >> 1
		upsample_pair(row(py, ys, y), nil, row(pu, uvs, c), row(pv, uvs, c), row(pu, uvs, c), row(pv, uvs, c), row(out, stride, y), nil, width)
	}
}
