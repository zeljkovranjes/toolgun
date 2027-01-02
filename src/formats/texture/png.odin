package texture

import "core:hash"
import "core:strings"

import "../model"

// PNG writing, for the textures an export makes (packed maps split, alpha
// masks, converted JPEG and WebP images): 8-bit RGBA or greyscale, each row
// filtered with the filter of least absolute sum, compressed with deflate's
// fixed codes over LZ77 matches (a hash chain over a 32 KiB window).

// An RGBA8 image as PNG; grey keeps only its red channel, as an 8-bit
// greyscale image, and rgb drops alpha (an opaque image). fast takes Paeth's
// filter for every row and a short match search: a few times faster to write
// and a little larger, for an image read back at once (a baked material's).
encode_png :: proc(img: model.Image, grey := false, allocator := context.allocator, rgb := false, fast := false) -> []byte {
	channels := grey ? 1 : rgb ? 3 : 4
	stride := img.width * channels
	raw := make([]byte, (stride + 1) * img.height, context.temp_allocator)
	row := make([]byte, stride, context.temp_allocator)
	previous := make([]byte, stride, context.temp_allocator)
	trial := make([]byte, stride, context.temp_allocator)
	best := make([]byte, stride, context.temp_allocator)
	for y in 0 ..< img.height {
		source := img.pixels[y * img.width * 4:][:img.width * 4]
		switch channels {
		case 1:
			for x in 0 ..< img.width {
				row[x] = source[x * 4]
			}
		case 3:
			for x in 0 ..< img.width {
				row[x * 3], row[x * 3 + 1], row[x * 3 + 2] = source[x * 4], source[x * 4 + 1], source[x * 4 + 2]
			}
		case:
			copy(row, source)
		}
		best_filter := byte(0)
		best_sum := max(int)
		for filter in byte(fast ? 4 : 0) ..= 4 {
			sum := 0
			for i in 0 ..< stride {
				left := i >= channels ? row[i - channels] : 0
				up := previous[i]
				corner := i >= channels ? previous[i - channels] : 0
				predicted: byte
				switch filter {
				case 1:
					predicted = left
				case 2:
					predicted = up
				case 3:
					predicted = byte((int(left) + int(up)) / 2)
				case 4:
					predicted = paeth(left, up, corner)
				}
				v := row[i] - predicted
				trial[i] = v
				sum += v < 128 ? int(v) : 256 - int(v)
			}
			if sum < best_sum {
				best_sum = sum
				best_filter = filter
				copy(best, trial)
			}
		}
		raw[y * (stride + 1)] = best_filter
		copy(raw[y * (stride + 1) + 1:], best)
		row, previous = previous, row
	}

	out := make([dynamic]byte, 0, len(raw) / 2 + 1024, allocator)
	append(&out, "\x89PNG\r\n\x1a\n")
	ihdr: [13]byte
	put_be32(ihdr[0:], u32(img.width))
	put_be32(ihdr[4:], u32(img.height))
	ihdr[8] = 8
	ihdr[9] = channels == 1 ? 0 : channels == 3 ? 2 : 6
	chunk(&out, "IHDR", ihdr[:])
	compressed := zlib_compress(raw, context.temp_allocator, fast ? FAST_CHAIN : CHAIN)
	chunk(&out, "IDAT", compressed)
	chunk(&out, "IEND", nil)
	return out[:]
}

@(private = "file")
paeth :: proc(a, b, c: byte) -> byte {
	p := int(a) + int(b) - int(c)
	pa, pb, pc := abs(p - int(a)), abs(p - int(b)), abs(p - int(c))
	if pa <= pb && pa <= pc {
		return a
	}
	return pb <= pc ? b : c
}

@(private = "file")
put_be32 :: proc(out: []byte, v: u32) {
	out[0], out[1], out[2], out[3] = byte(v >> 24), byte(v >> 16), byte(v >> 8), byte(v)
}

@(private = "file")
chunk :: proc(out: ^[dynamic]byte, type: string, data: []byte) {
	length: [4]byte
	put_be32(length[:], u32(len(data)))
	append(out, ..length[:])
	start := len(out)
	append(out, type)
	append(out, ..data)
	crc: [4]byte
	put_be32(crc[:], hash.crc32(out[start:]))
	append(out, ..crc[:])
}

// ---- deflate ------------------------------------------------------------------------

@(private = "file")
Bits :: struct {
	out:   ^[dynamic]byte,
	value: u64,
	count: uint,
}

@(private = "file")
put_bits :: #force_inline proc(b: ^Bits, value: u32, count: uint) {
	b.value |= u64(value) << b.count
	b.count += count
	for b.count >= 8 {
		append(b.out, byte(b.value))
		b.value >>= 8
		b.count -= 8
	}
}

// Huffman codes go most significant bit first.
@(private = "file")
put_code :: #force_inline proc(b: ^Bits, code: u32, length: uint) {
	reversed: u32
	for i in 0 ..< length {
		reversed |= ((code >> i) & 1) << (length - 1 - i)
	}
	put_bits(b, reversed, length)
}

// Each fixed literal/length code, bit reversed as it is written, and its
// length.
@(private = "file")
Literal_Code :: struct {
	bits:   u16,
	length: u8,
}

@(private = "file")
LITERAL_CODES: [288]Literal_Code

@(private = "file", init)
make_literal_codes :: proc "contextless" () {
	for symbol in 0 ..< 288 {
		code, length: u32
		switch {
		case symbol < 144:
			code, length = u32(0x30 + symbol), 8
		case symbol < 256:
			code, length = u32(0x190 + symbol - 144), 9
		case symbol < 280:
			code, length = u32(symbol - 256), 7
		case:
			code, length = u32(0xc0 + symbol - 280), 8
		}
		reversed: u32
		for i in 0 ..< length {
			reversed |= ((code >> i) & 1) << (length - 1 - i)
		}
		LITERAL_CODES[symbol] = {u16(reversed), u8(length)}
	}
}

@(private = "file")
literal :: #force_inline proc(b: ^Bits, symbol: int) {
	c := LITERAL_CODES[symbol]
	put_bits(b, u32(c.bits), uint(c.length))
}

@(private = "file")
LENGTH_BASE := [29]u16{3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258}
@(private = "file")
LENGTH_EXTRA := [29]u8{0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0}
@(private = "file")
DISTANCE_BASE := [30]u16{1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577}
@(private = "file")
DISTANCE_EXTRA := [30]u8{0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13}

@(private = "file")
match :: proc(b: ^Bits, length, distance: int) {
	l := 28
	for int(LENGTH_BASE[l]) > length {
		l -= 1
	}
	literal(b, 257 + l)
	put_bits(b, u32(length - int(LENGTH_BASE[l])), uint(LENGTH_EXTRA[l]))
	d := 29
	for int(DISTANCE_BASE[d]) > distance {
		d -= 1
	}
	put_code(b, u32(d), 5)
	put_bits(b, u32(distance - int(DISTANCE_BASE[d])), uint(DISTANCE_EXTRA[d]))
}

@(private = "file")
WINDOW :: 32768
@(private = "file")
HASH_BITS :: 15
@(private = "file")
CHAIN :: 24
// A fast encode's match search: a short chain finds most of an image's
// repeats.
@(private = "file")
FAST_CHAIN :: 4

@(private = "file")
zlib_compress :: proc(data: []byte, allocator := context.allocator, chain: int) -> []byte {
	out := make([dynamic]byte, 0, len(data) / 3 + 64, allocator)
	append(&out, 0x78, 0x01)
	deflate_into(&out, data, chain)
	adler := hash.adler32(data)
	append(&out, byte(adler >> 24), byte(adler >> 16), byte(adler >> 8), byte(adler))
	return out[:]
}

// Raw deflate (RFC 1951, no zlib header), as .NET's DeflateStream reads it.
deflate :: proc(data: []byte, allocator := context.allocator) -> []byte {
	out := make([dynamic]byte, 0, len(data) / 3 + 64, allocator)
	deflate_into(&out, data, CHAIN)
	return out[:]
}

@(private = "file")
deflate_into :: proc(out: ^[dynamic]byte, data: []byte, chain: int) {
	b := Bits {
		out = out,
	}
	put_bits(&b, 1, 1) // final block
	put_bits(&b, 1, 2) // fixed codes
	head := make([]i32, 1 << HASH_BITS, context.temp_allocator)
	for &h in head {
		h = -1
	}
	prev := make([]i32, WINDOW, context.temp_allocator)
	key :: #force_inline proc(data: []byte, i: int) -> int {
		return int((u32(data[i]) << 16 | u32(data[i + 1]) << 8 | u32(data[i + 2])) * 2654435761 >> (32 - HASH_BITS))
	}
	insert :: #force_inline proc(head, prev: []i32, data: []byte, i: int) {
		if i + 2 < len(data) {
			k := key(data, i)
			prev[i % WINDOW] = head[k]
			head[k] = i32(i)
		}
	}
	i := 0
	for i < len(data) {
		best_length, best_distance := 0, 0
		if i + 2 < len(data) {
			candidate := int(head[key(data, i)])
			limit := min(258, len(data) - i)
			for tries := 0; candidate >= 0 && i - candidate <= WINDOW - 1 && tries < chain; tries += 1 {
				if data[candidate + best_length] == data[i + best_length] {
					n := 0
					for n < limit && data[candidate + n] == data[i + n] {
						n += 1
					}
					if n > best_length {
						best_length, best_distance = n, i - candidate
						if n == limit {
							break
						}
					}
				}
				next := int(prev[candidate % WINDOW])
				if next >= candidate {
					break
				}
				candidate = next
			}
		}
		if best_length >= 3 {
			match(&b, best_length, best_distance)
			for k in 0 ..< best_length {
				insert(head, prev, data, i + k)
			}
			i += best_length
		} else {
			literal(&b, int(data[i]))
			insert(head, prev, data, i)
			i += 1
		}
	}
	literal(&b, 256)
	if b.count > 0 {
		put_bits(&b, 0, 8 - b.count)
	}
}

// A PNG with only the chunks its pixels need; nil for what is no whole PNG.
@(private)
png_pixels_only :: proc(data: []byte) -> []byte {
	SIGNATURE :: "\x89PNG\r\n\x1a\n"
	if !strings.has_prefix(string(data), SIGNATURE) {
		return nil
	}
	out := make([dynamic]byte, 0, len(data), context.temp_allocator)
	append(&out, SIGNATURE)
	for at := len(SIGNATURE); at + 12 <= len(data); {
		size := int(data[at]) << 24 | int(data[at + 1]) << 16 | int(data[at + 2]) << 8 | int(data[at + 3])
		end := at + 12 + size
		if end > len(data) {
			return nil
		}
		kind := string(data[at + 4:at + 8])
		switch kind {
		case "IHDR", "PLTE", "tRNS", "IDAT", "IEND":
			append(&out, ..data[at:end])
		}
		if kind == "IEND" {
			return out[:]
		}
		at = end
	}
	return nil
}
