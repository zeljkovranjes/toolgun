package texture

import "core:math"
import "core:slice"

import "../model"

// GIF writing, for moving pictures: one palette for the whole film (median
// cut, then k-means), an ordered dither that stands still where the picture
// does, and frames that hold only what changed.

// Colours a palette may have; the next index says "as it was".
GIF_COLORS :: 255

// Bits of each channel the nearest colour is looked up by.
@(private = "file")
NEAR :: 6
@(private = "file")
HISTOGRAM :: 5

@(private = "file")
BAYER := [64]u8 {
	0, 32, 8, 40, 2, 34, 10, 42,
	48, 16, 56, 24, 50, 18, 58, 26,
	12, 44, 4, 36, 14, 46, 6, 38,
	60, 28, 52, 20, 62, 30, 54, 22,
	3, 35, 11, 43, 1, 33, 9, 41,
	51, 19, 59, 27, 49, 17, 57, 25,
	15, 47, 7, 39, 13, 45, 5, 37,
	63, 31, 55, 23, 61, 29, 53, 21,
}

Gif :: struct {
	width:   int,
	height:  int,
	// The file so far; gif_end finishes it.
	bytes:   [dynamic]byte,
	palette: [][3]u8,
	// The nearest palette colour of every colour of NEAR bits a channel.
	nearest: []u8,
	// How far the dither moves a channel each way at most.
	spread:  f32,
	// What the screen shows, by palette index, and the frame being made.
	shown:   []u8,
	next:    []u8,
	frames:  int,
	table:   Lzw,
}

// A palette of at most count colours for pictures like the samples.
gif_palette :: proc(samples: []model.Image, count: int, allocator := context.allocator) -> [][3]u8 {
	Bin :: struct {
		color:  [3]f32,
		weight: f32,
	}
	Box :: struct {
		first, last: int,
		// Its weight times how far its colours are spread along axis.
		spread:      f32,
		axis:        int,
	}
	SIDE :: 1 << HISTOGRAM
	sums := make([][4]f64, SIDE * SIDE * SIDE, context.temp_allocator)
	for s in samples {
		for i := 0; i + 3 < len(s.pixels); i += 4 {
			p := s.pixels[i:][:3]
			sum := &sums[int(p[0] >> (8 - HISTOGRAM)) << (2 * HISTOGRAM) | int(p[1] >> (8 - HISTOGRAM)) << HISTOGRAM | int(p[2] >> (8 - HISTOGRAM))]
			sum^ += {f64(p[0]), f64(p[1]), f64(p[2]), 1}
		}
	}
	bins := make([dynamic]Bin, context.temp_allocator)
	for s in sums {
		if s.w > 0 {
			// By the root of its count: a small bright thing keeps its colour
			// beside a wide floor.
			append(&bins, Bin{{f32(s.x / s.w), f32(s.y / s.w), f32(s.z / s.w)}, f32(math.sqrt(s.w))})
		}
	}
	measure :: proc(bins: []Bin, first, last: int) -> Box {
		mean, square: [3]f32
		total: f32
		for b in bins[first:last] {
			mean += b.color * b.weight
			square += b.color * b.color * b.weight
			total += b.weight
		}
		variance := square - mean * mean / total
		axis := variance.g >= variance.r && variance.g >= variance.b ? 1 : variance.r >= variance.b ? 0 : 2
		return {first, last, last - first > 1 ? variance[axis] : -1, axis}
	}
	boxes := make([dynamic]Box, context.temp_allocator)
	if len(bins) > 0 {
		append(&boxes, measure(bins[:], 0, len(bins)))
	}
	for len(boxes) < count {
		widest := 0
		for b, i in boxes {
			if b.spread > boxes[widest].spread {
				widest = i
			}
		}
		if len(boxes) == 0 || boxes[widest].spread < 0 {
			break
		}
		box := boxes[widest]
		part := bins[box.first:box.last]
		switch box.axis {
		case 0:
			slice.sort_by(part, proc(a, b: Bin) -> bool {return a.color.r < b.color.r})
		case 1:
			slice.sort_by(part, proc(a, b: Bin) -> bool {return a.color.g < b.color.g})
		case 2:
			slice.sort_by(part, proc(a, b: Bin) -> bool {return a.color.b < b.color.b})
		}
		half, total: f32
		for b in part {
			total += b.weight
		}
		at := 0
		for at < len(part) - 1 {
			half += part[at].weight
			at += 1
			if half * 2 >= total {
				break
			}
		}
		boxes[widest] = measure(bins[:], box.first, box.first + at)
		append(&boxes, measure(bins[:], box.first + at, box.last))
	}
	colors := make([][3]f32, max(len(boxes), 1), context.temp_allocator)
	for b, i in boxes {
		total: f32
		for bin in bins[b.first:b.last] {
			colors[i] += bin.color * bin.weight
			total += bin.weight
		}
		colors[i] /= total
	}
	means := make([][4]f32, len(colors), context.temp_allocator)
	for _ in 0 ..< 4 {
		slice.zero(means)
		for b in bins {
			at := closest(colors, b.color)
			means[at] += [4]f32{b.color.r, b.color.g, b.color.b, 1} * b.weight
		}
		for m, i in means {
			if m.w > 0 {
				colors[i] = m.xyz / m.w
			}
		}
	}
	palette := make([][3]u8, len(colors), allocator)
	for c, i in colors {
		palette[i] = {u8(c.r + .5), u8(c.g + .5), u8(c.b + .5)}
	}
	return palette
}

@(private = "file")
closest :: proc(colors: [][3]f32, c: [3]f32) -> (at: int) {
	best := max(f32)
	for p, i in colors {
		d := p - c
		// Green counts most to the eye and blue least.
		if far := d.r * d.r * 3 + d.g * d.g * 4 + d.b * d.b * 2; far < best {
			at, best = i, far
		}
	}
	return
}

// Begins a film that plays over and over.
gif_begin :: proc(width, height: int, palette: [][3]u8, allocator := context.allocator) -> (g: Gif) {
	context.allocator = allocator
	g.width, g.height, g.palette = width, height, palette
	g.shown, g.next = make([]u8, width * height), make([]u8, width * height)
	g.bytes = make([dynamic]byte)
	g.table = lzw_make()
	colors := make([][3]f32, len(palette), context.temp_allocator)
	for p, i in palette {
		colors[i] = {f32(p.r), f32(p.g), f32(p.b)}
	}
	SIDE :: 1 << NEAR
	g.nearest = make([]u8, SIDE * SIDE * SIDE)
	for &n, i in g.nearest {
		n = u8(closest(colors, ([3]f32{f32(i >> (2 * NEAR)), f32(i >> NEAR & (SIDE - 1)), f32(i & (SIDE - 1))} + .5) * 256 / SIDE))
	}
	// As far as a colour is from its neighbour, so a dither mixes those two.
	for a, i in colors {
		near := max(f32)
		for b, j in colors {
			if i != j {
				d := a - b
				near = min(near, d.r * d.r + d.g * d.g + d.b * d.b)
			}
		}
		g.spread += near < max(f32) ? math.sqrt(near / 3) / f32(len(colors)) : 0
	}

	append(&g.bytes, "GIF89a")
	put16(&g.bytes, width)
	put16(&g.bytes, height)
	bits := gif_bits(g)
	append(&g.bytes, 0xf0 | u8(bits - 1), 0, 0)
	for i in 0 ..< 1 << uint(bits) {
		c := i < len(palette) ? palette[i] : {}
		append(&g.bytes, c.r, c.g, c.b)
	}
	append(&g.bytes, 0x21, 0xff, 11)
	append(&g.bytes, "NETSCAPE2.0")
	append(&g.bytes, 3, 1, 0, 0, 0)
	return
}

gif_destroy :: proc(g: ^Gif) {
	delete(g.bytes)
	delete(g.nearest)
	delete(g.shown)
	delete(g.next)
	lzw_destroy(&g.table)
	g^ = {}
}

// Bits a palette index takes, the one for "as it was" among them.
@(private = "file")
gif_bits :: proc(g: Gif) -> int {
	bits := 2
	for 1 << uint(bits) < len(g.palette) + 1 {
		bits += 1
	}
	return bits
}

@(private = "file")
put16 :: proc(out: ^[dynamic]byte, v: int) {
	append(out, u8(v), u8(v >> 8))
}

@(private = "file")
gif_near :: #force_inline proc(g: ^Gif, c: [3]i32) -> u8 {
	return g.nearest[clamp(c.r, 0, 255) >> (8 - NEAR) << (2 * NEAR) | clamp(c.g, 0, 255) >> (8 - NEAR) << NEAR | clamp(c.b, 0, 255) >> (8 - NEAR)]
}

// Adds a frame (RGBA8, opaque) shown for so many hundredths of a second.
gif_frame :: proc(g: ^Gif, pixels: []u8, hundredths: int) {
	offsets: [64]i32
	for b, i in BAYER {
		offsets[i] = i32(math.round((f32(b) / 63 - .5) * g.spread))
	}
	plain := i32(g.spread * .5)
	keep := u8(len(g.palette))
	left, top, right, bottom := g.width, g.height, -1, -1
	for y in 0 ..< g.height {
		row := pixels[y * g.width * 4:][:g.width * 4]
		for x in 0 ..< g.width {
			p := [3]i32{i32(row[x * 4]), i32(row[x * 4 + 1]), i32(row[x * 4 + 2])}
			at := y * g.width + x
			index := gif_near(g, p)
			// A colour the palette has is not broken up: a wide plain wall
			// stays plain.
			c := g.palette[index]
			if abs(p.r - i32(c.r)) + abs(p.g - i32(c.g)) + abs(p.b - i32(c.b)) > plain {
				index = gif_near(g, p + offsets[(y & 7) << 3 | x & 7])
			}
			if g.frames > 0 && g.shown[at] == index {
				g.next[at] = keep
				continue
			}
			g.shown[at], g.next[at] = index, index
			left, right = min(left, x), max(right, x)
			top, bottom = min(top, y), y
		}
	}
	if right < 0 {
		// Nothing changed: a frame needs a pixel all the same.
		left, top, right, bottom = 0, 0, 0, 0
	}
	append(&g.bytes, 0x21, 0xf9, 4, 1 << 2 | 1)
	put16(&g.bytes, hundredths)
	append(&g.bytes, keep, 0, 0x2c)
	put16(&g.bytes, left)
	put16(&g.bytes, top)
	put16(&g.bytes, right - left + 1)
	put16(&g.bytes, bottom - top + 1)
	append(&g.bytes, 0)
	lzw_begin(&g.table, &g.bytes, gif_bits(g^))
	for y in top ..= bottom {
		lzw_row(&g.table, &g.bytes, g.next[y * g.width + left:][:right - left + 1])
	}
	lzw_end(&g.table, &g.bytes)
	g.frames += 1
}

gif_end :: proc(g: ^Gif) {
	append(&g.bytes, 0x3b)
}

// ---- LZW, as GIF has it -------------------------------------------------------

@(private = "file")
LZW_SLOTS :: 1 << 13

@(private = "file")
Lzw :: struct {
	// The codes made so far, found by the code before and the index after it:
	// keys holds both and one more, 0 for an empty slot.
	keys:   []u32,
	codes:  []u16,
	bits:   int,
	next:   int,
	size:   uint,
	before: int,
	// Bits not written yet, and the block they go into.
	held:   u32,
	count:  uint,
	block:  [255]byte,
	filled: int,
}

@(private = "file")
lzw_make :: proc() -> Lzw {
	return {keys = make([]u32, LZW_SLOTS), codes = make([]u16, LZW_SLOTS)}
}

@(private = "file")
lzw_destroy :: proc(l: ^Lzw) {
	delete(l.keys)
	delete(l.codes)
}

@(private = "file")
lzw_begin :: proc(l: ^Lzw, out: ^[dynamic]byte, bits: int) {
	append(out, u8(bits))
	l.bits, l.before = bits, -1
	l.held, l.count, l.filled = 0, 0, 0
	l.size = uint(bits) + 1
	lzw_clear(l, out)
}

@(private = "file")
lzw_clear :: proc(l: ^Lzw, out: ^[dynamic]byte) {
	lzw_put(l, out, 1 << uint(l.bits))
	slice.zero(l.keys)
	l.size = uint(l.bits) + 1
	l.next = 1 << uint(l.bits) + 2
}

@(private = "file")
lzw_put :: proc(l: ^Lzw, out: ^[dynamic]byte, code: int) {
	l.held |= u32(code) << l.count
	l.count += l.size
	for l.count >= 8 {
		lzw_byte(l, out, u8(l.held))
		l.held >>= 8
		l.count -= 8
	}
}

@(private = "file")
lzw_byte :: proc(l: ^Lzw, out: ^[dynamic]byte, b: u8) {
	l.block[l.filled] = b
	l.filled += 1
	if l.filled == len(l.block) {
		append(out, u8(l.filled))
		append(out, ..l.block[:])
		l.filled = 0
	}
}

@(private = "file")
lzw_row :: proc(l: ^Lzw, out: ^[dynamic]byte, row: []u8) {
	for index in row {
		if l.before < 0 {
			l.before = int(index)
			continue
		}
		key := u32(l.before) << 8 | u32(index) + 1 << 20
		slot := (key * 0x9e3779b1) >> (32 - 13)
		for l.keys[slot] != 0 && l.keys[slot] != key {
			slot = (slot + 1) & (LZW_SLOTS - 1)
		}
		if l.keys[slot] == key {
			l.before = int(l.codes[slot])
			continue
		}
		lzw_put(l, out, l.before)
		l.before = int(index)
		if l.next == 4096 {
			lzw_clear(l, out)
			continue
		}
		// A reader learns each code one later than it is made here.
		if l.next == 1 << l.size {
			l.size += 1
		}
		l.keys[slot], l.codes[slot] = key, u16(l.next)
		l.next += 1
	}
}

@(private = "file")
lzw_end :: proc(l: ^Lzw, out: ^[dynamic]byte) {
	lzw_put(l, out, l.before)
	// The reader has made its last code by now, which may need a bit more.
	if l.next == 1 << l.size && l.size < 12 {
		l.size += 1
	}
	lzw_put(l, out, 1 << uint(l.bits) + 1)
	if l.count > 0 {
		lzw_byte(l, out, u8(l.held))
	}
	if l.filled > 0 {
		append(out, u8(l.filled))
		append(out, ..l.block[:l.filled])
	}
	append(out, 0)
}
