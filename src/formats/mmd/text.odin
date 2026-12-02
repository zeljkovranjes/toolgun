package mmd

import "base:intrinsics"
import "core:math"
import "core:strings"
import "core:unicode/utf8"

// A bounds-checked little-endian cursor: a read past the end or a corrupt
// count marks it bad and yields zeros, so a section is checked once at its end.
@(private)
Reader :: struct {
	data: []byte,
	at:   int,
	bad:  bool,
	// PMX text: UTF-16LE, or UTF-8.
	utf8: bool,
}

@(private)
take :: proc(r: ^Reader, n: int) -> []byte {
	if n < 0 || n > len(r.data) - r.at {
		r.bad = true
		r.at = len(r.data)
		return nil
	}
	b := r.data[r.at:][:n]
	r.at += n
	return b
}

@(private)
remaining :: proc(r: ^Reader) -> int {
	return len(r.data) - r.at
}

@(private)
read_u8 :: proc(r: ^Reader) -> u8 {
	b := take(r, 1)
	return len(b) == 1 ? b[0] : 0
}

@(private)
read_u16 :: proc(r: ^Reader) -> int {
	b := take(r, 2)
	return len(b) == 2 ? int(b[0]) | int(b[1]) << 8 : 0
}

@(private)
read_i32 :: proc(r: ^Reader) -> int {
	b := take(r, 4)
	return len(b) == 4 ? int(intrinsics.unaligned_load((^i32le)(raw_data(b)))) : 0
}

@(private)
read_f32 :: proc(r: ^Reader) -> f32 {
	b := take(r, 4)
	if len(b) != 4 {
		return 0
	}
	v := f32(intrinsics.unaligned_load((^f32le)(raw_data(b))))
	if math.is_nan(v) || math.is_inf(v) {
		r.bad = true
		return 0
	}
	return v
}

@(private)
read_vec3 :: proc(r: ^Reader) -> [3]f32 {
	return {read_f32(r), read_f32(r), read_f32(r)}
}

@(private)
read_vec4 :: proc(r: ^Reader) -> [4]f32 {
	return {read_f32(r), read_f32(r), read_f32(r), read_f32(r)}
}

// A quaternion as MMD stores it (x, y, z, w), normalized; identity when zero.
@(private)
read_quat :: proc(r: ^Reader) -> quaternion128 {
	v := read_vec4(r)
	length := math.sqrt(v.x * v.x + v.y * v.y + v.z * v.z + v.w * v.w)
	if length < 1e-6 {
		return 1
	}
	v /= length
	return quaternion(x = v.x, y = v.y, z = v.z, w = v.w)
}

// A PMX index of 1, 2 or 4 bytes: signed, -1 for none.
@(private)
read_index :: proc(r: ^Reader, size: int) -> int {
	switch size {
	case 1:
		return int(i8(read_u8(r)))
	case 2:
		return int(i16(u16(read_u16(r))))
	}
	return read_i32(r)
}

// A PMX vertex index: unsigned below 4 bytes.
@(private)
read_vertex_index :: proc(r: ^Reader, size: int) -> int {
	switch size {
	case 1:
		return int(read_u8(r))
	case 2:
		return read_u16(r)
	}
	return read_i32(r)
}

// An element count, at least minimum bytes each: a count the rest of the
// file cannot hold is corrupt.
@(private)
read_count :: proc(r: ^Reader, minimum := 1, maximum := 4_000_000) -> int {
	count := read_i32(r)
	if count < 0 || count > maximum || count > remaining(r) / max(minimum, 1) {
		r.bad = true
		r.at = len(r.data)
		return 0
	}
	return count
}

// PMX text: a byte length, then UTF-16LE or UTF-8.
@(private)
read_text :: proc(r: ^Reader) -> string {
	b := take(r, read_count(r))
	if r.utf8 {
		return strings.clone(string(b))
	}
	return utf16_to_utf8(b)
}

@(private)
utf16_to_utf8 :: proc(b: []byte) -> string {
	out := make([dynamic]byte, 0, len(b) * 3 / 2)
	for i := 0; i + 1 < len(b); i += 2 {
		c := rune(u16(b[i]) | u16(b[i + 1]) << 8)
		if c >= 0xd800 && c < 0xdc00 && i + 3 < len(b) {
			low := rune(u16(b[i + 2]) | u16(b[i + 3]) << 8)
			if low >= 0xdc00 && low < 0xe000 {
				c = 0x10000 + (c - 0xd800) << 10 + (low - 0xdc00)
				i += 2
			}
		}
		bytes, n := utf8.encode_rune(c)
		append(&out, ..bytes[:n])
	}
	return string(out[:])
}

// A fixed-size Shift-JIS (CP932) field, cut at its first zero.
@(private)
read_sjis :: proc(r: ^Reader, size: int) -> string {
	b := take(r, size)
	for c, i in b {
		if c == 0 {
			b = b[:i]
			break
		}
	}
	return sjis_to_utf8(b)
}

// CP932 pairs by lead row (81-9F, E0-FC) and trail column (40-7E, 80-FC);
// unmapped pairs hold U+FFFD.
@(private)
CP932 := #load("cp932.bin", []u16)

@(private)
sjis_to_utf8 :: proc(b: []byte) -> string {
	out := make([dynamic]byte, 0, len(b) * 2)
	for i := 0; i < len(b); i += 1 {
		v := b[i]
		c: rune
		switch {
		case v < 0x80:
			append(&out, v)
			continue
		case v >= 0xa1 && v <= 0xdf:
			// Half-width katakana.
			c = 0xff61 + rune(v - 0xa1)
		case (v >= 0x81 && v <= 0x9f) || (v >= 0xe0 && v <= 0xfc):
			if i + 1 >= len(b) || b[i + 1] < 0x40 || b[i + 1] > 0xfc || b[i + 1] == 0x7f {
				// A lead byte cut off by a fixed-size field.
				c = utf8.RUNE_ERROR
				break
			}
			i += 1
			trail := int(b[i])
			row := v <= 0x9f ? int(v) - 0x81 : int(v) - 0xe0 + 31
			column := trail < 0x7f ? trail - 0x40 : trail - 0x41
			c = rune(CP932[row * 188 + column])
		case:
			c = utf8.RUNE_ERROR
		}
		bytes, n := utf8.encode_rune(c)
		append(&out, ..bytes[:n])
	}
	return string(out[:])
}
