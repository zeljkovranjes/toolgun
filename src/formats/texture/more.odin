package texture

import "core:compress/deflate"

import "../model"

// Image formats asset packs ship that the core decoders leave out: Photoshop
// documents (their flattened composite), TIFF (8-bit; none, LZW, Deflate or
// PackBits, with or without the horizontal predictor), DDS (uncompressed,
// BC1 to BC5 and BC7) and Godot's imported textures (.ctex, .stex). Each
// decodes to RGBA8 at full size.
decode_more :: proc(data: []byte, name: string, allocator := context.allocator) -> (img: model.Image, ok: bool) {
	switch {
	case len(data) >= 26 && string(data[:4]) == "8BPS":
		img, ok = decode_psd(data, allocator)
	case len(data) >= 8 && (string(data[:4]) == "II*\x00" || string(data[:4]) == "MM\x00*"):
		img, ok = decode_tiff(data, allocator)
	case len(data) >= 128 && string(data[:4]) == "DDS ":
		img, ok = decode_dds(data, allocator)
	case is_godot_texture(data):
		img, ok = decode_godot(data, allocator)
	}
	img.name = name
	return
}

@(private = "file")
be16 :: proc(b: []byte) -> int {return int(b[0]) << 8 | int(b[1])}
@(private = "file")
be32 :: proc(b: []byte) -> int {return int(b[0]) << 24 | int(b[1]) << 16 | int(b[2]) << 8 | int(b[3])}
@(private = "file")
le16 :: proc(b: []byte) -> int {return int(b[0]) | int(b[1]) << 8}
@(private = "file")
le32 :: proc(b: []byte) -> int {return int(b[0]) | int(b[1]) << 8 | int(b[2]) << 16 | int(b[3]) << 24}

// ---- PSD ------------------------------------------------------------------------------------------

@(private = "file")
decode_psd :: proc(data: []byte, allocator := context.allocator) -> (img: model.Image, ok: bool) {
	channels := be16(data[12:])
	height := be32(data[14:])
	width := be32(data[18:])
	depth := be16(data[22:])
	mode := be16(data[24:])
	if depth != 8 && depth != 16 || width <= 0 || height <= 0 || !(mode == 1 || mode == 3) {
		return {}, false
	}
	at := 26
	// Colour mode data, image resources, layer and mask information.
	for _ in 0 ..< 3 {
		if at + 4 > len(data) {
			return {}, false
		}
		at += 4 + be32(data[at:])
	}
	if at + 2 > len(data) {
		return {}, false
	}
	compression := be16(data[at:])
	at += 2
	bpc := depth / 8
	plane := width * height * bpc
	planes := make([]byte, plane * channels, context.temp_allocator)
	switch compression {
	case 0:
		if at + len(planes) > len(data) {
			return {}, false
		}
		copy(planes, data[at:])
	case 1:
		if depth != 8 {
			return {}, false
		}
		rows := height * channels
		counts := at
		at += rows * 2
		out := 0
		for r in 0 ..< rows {
			if counts + r * 2 + 2 > len(data) {
				return {}, false
			}
			n := be16(data[counts + r * 2:])
			if at + n > len(data) {
				return {}, false
			}
			unpack_bits(data[at:][:n], planes[out:][:width])
			at += n
			out += width
		}
	case:
		return {}, false
	}
	img = {width = width, height = height, pixels = make([]u8, width * height * 4, allocator)}
	sample :: proc(planes: []byte, plane, bpc, c, i: int) -> u8 {
		return planes[c * plane + i * bpc]
	}
	for i in 0 ..< width * height {
		o := img.pixels[i * 4:][:4]
		if mode == 1 {
			g := sample(planes, plane, bpc, 0, i)
			o[0], o[1], o[2] = g, g, g
			o[3] = channels >= 2 ? sample(planes, plane, bpc, 1, i) : 255
		} else {
			o[0], o[1], o[2] = sample(planes, plane, bpc, 0, i), sample(planes, plane, bpc, min(1, channels - 1), i), sample(planes, plane, bpc, min(2, channels - 1), i)
			o[3] = channels >= 4 ? sample(planes, plane, bpc, 3, i) : 255
		}
	}
	return img, true
}

// PackBits, as PSD and TIFF use it.
@(private = "file")
unpack_bits :: proc(src: []byte, dst: []byte) -> int {
	i, o := 0, 0
	for i < len(src) && o < len(dst) {
		n := int(i8(src[i]))
		i += 1
		switch {
		case n >= 0:
			count := min(n + 1, len(dst) - o, len(src) - i)
			copy(dst[o:], src[i:][:count])
			i += n + 1
			o += count
		case n != -128:
			if i >= len(src) {
				return o
			}
			count := min(1 - n, len(dst) - o)
			for k in 0 ..< count {
				dst[o + k] = src[i]
			}
			i += 1
			o += count
		}
	}
	return o
}

// ---- TIFF -----------------------------------------------------------------------------------------

@(private = "file")
decode_tiff :: proc(data: []byte, allocator := context.allocator) -> (img: model.Image, ok: bool) {
	little := data[0] == 'I'
	u16_at :: proc(data: []byte, at: int, little: bool) -> int {
		if at + 2 > len(data) {
			return 0
		}
		return little ? le16(data[at:]) : be16(data[at:])
	}
	u32_at :: proc(data: []byte, at: int, little: bool) -> int {
		if at + 4 > len(data) {
			return 0
		}
		return little ? le32(data[at:]) : be32(data[at:])
	}
	ifd := u32_at(data, 4, little)
	count := u16_at(data, ifd, little)
	width, height, bits, samples, compression, photometric, predictor, rows_per_strip, planar := 0, 0, 8, 1, 1, 2, 1, 0, 1
	offsets, byte_counts: [dynamic]int
	offsets.allocator = context.temp_allocator
	byte_counts.allocator = context.temp_allocator
	values :: proc(data: []byte, entry: int, little: bool, out: ^[dynamic]int) {
		type := u16_at(data, entry + 2, little)
		n := u32_at(data, entry + 4, little)
		size := type == 3 ? 2 : 4
		at := n * size <= 4 ? entry + 8 : u32_at(data, entry + 8, little)
		for k in 0 ..< n {
			append(out, size == 2 ? u16_at(data, at + k * 2, little) : u32_at(data, at + k * 4, little))
		}
	}
	single :: proc(data: []byte, entry: int, little: bool) -> int {
		type := u16_at(data, entry + 2, little)
		return type == 3 ? u16_at(data, entry + 8, little) : u32_at(data, entry + 8, little)
	}
	for k in 0 ..< count {
		e := ifd + 2 + k * 12
		switch u16_at(data, e, little) {
		case 256:
			width = single(data, e, little)
		case 257:
			height = single(data, e, little)
		case 258:
			bits = single(data, e, little)
			if u32_at(data, e + 4, little) > 2 {
				list: [dynamic]int
				list.allocator = context.temp_allocator
				values(data, e, little, &list)
				bits = len(list) > 0 ? list[0] : 8
			}
		case 259:
			compression = single(data, e, little)
		case 262:
			photometric = single(data, e, little)
		case 273, 324:
			values(data, e, little, &offsets)
		case 277:
			samples = single(data, e, little)
		case 278:
			rows_per_strip = single(data, e, little)
		case 279, 325:
			values(data, e, little, &byte_counts)
		case 284:
			planar = single(data, e, little)
		case 317:
			predictor = single(data, e, little)
		}
	}
	if width <= 0 || height <= 0 || bits != 8 || planar != 1 || len(offsets) == 0 || len(offsets) != len(byte_counts) {
		return {}, false
	}
	if rows_per_strip <= 0 || rows_per_strip > height {
		rows_per_strip = height
	}
	stride := width * samples
	raw := make([]byte, stride * height, context.temp_allocator)
	out := 0
	for s, i in offsets {
		n := byte_counts[i]
		if s + n > len(data) {
			return {}, false
		}
		strip := data[s:][:n]
		want := min(rows_per_strip * stride, len(raw) - out)
		if want <= 0 {
			break
		}
		switch compression {
		case 1:
			copy(raw[out:][:want], strip)
		case 5:
			lzw_decode(strip, raw[out:][:want])
		case 8, 32946:
			inflated := make([dynamic]u8, 0, want, context.temp_allocator)
			if deflate.decompress_zlib(&inflated, strip, want, allocator = context.temp_allocator) != nil {
				return {}, false
			}
			copy(raw[out:][:want], inflated[:])
		case 32773:
			unpack_bits(strip, raw[out:][:want])
		case:
			return {}, false
		}
		out += want
	}
	if predictor == 2 {
		for y in 0 ..< height {
			row := raw[y * stride:][:stride]
			for x in samples ..< stride {
				row[x] += row[x - samples]
			}
		}
	}
	img = {width = width, height = height, pixels = make([]u8, width * height * 4, allocator)}
	for i in 0 ..< width * height {
		p := raw[i * samples:]
		o := img.pixels[i * 4:][:4]
		switch {
		case samples >= 3:
			o[0], o[1], o[2] = p[0], p[1], p[2]
			o[3] = samples >= 4 ? p[3] : 255
		case:
			g := photometric == 0 ? 255 - p[0] : p[0]
			o[0], o[1], o[2] = g, g, g
			o[3] = samples == 2 ? p[1] : 255
		}
	}
	return img, true
}

// TIFF's LZW: codes MSB first, 9 to 12 bits, clear 256, end 257, early change.
@(private = "file")
lzw_decode :: proc(src: []byte, dst: []byte) {
	Entry :: struct {
		prefix: i32,
		value:  u8,
		length: i32,
	}
	table := make([]Entry, 4096, context.temp_allocator)
	for i in 0 ..< 256 {
		table[i] = {-1, u8(i), 1}
	}
	next := 258
	width := 9
	bit := 0
	out := 0
	previous := -1
	read :: proc(src: []byte, bit: ^int, width: int) -> int {
		v := 0
		for k in 0 ..< width {
			byte_at := (bit^ + k) >> 3
			if byte_at >= len(src) {
				return 257
			}
			v = v << 1 | int(src[byte_at] >> (7 - uint((bit^ + k) & 7)) & 1)
		}
		bit^ += width
		return v
	}
	emit :: proc(table: []Entry, code: int, dst: []byte, out: ^int) -> u8 {
		length := int(table[code].length)
		at := out^ + length - 1
		c := code
		first: u8
		for c >= 0 {
			if at < len(dst) {
				dst[at] = table[c].value
			}
			first = table[c].value
			c = int(table[c].prefix)
			at -= 1
		}
		out^ += length
		return first
	}
	for out < len(dst) {
		code := read(src, &bit, width)
		if code == 257 {
			break
		}
		if code == 256 {
			next, width, previous = 258, 9, -1
			continue
		}
		if previous < 0 {
			emit(table, code, dst, &out)
			previous = code
			continue
		}
		if code < next {
			first := emit(table, code, dst, &out)
			if next < 4096 {
				table[next] = {i32(previous), first, table[previous].length + 1}
				next += 1
			}
		} else {
			// The code being defined: previous plus its own first byte.
			c := previous
			for table[c].prefix >= 0 {
				c = int(table[c].prefix)
			}
			if next < 4096 {
				table[next] = {i32(previous), table[c].value, table[previous].length + 1}
				next += 1
			}
			emit(table, next - 1, dst, &out)
		}
		previous = code
		if next + 1 >= 1 << uint(width) && width < 12 {
			width += 1
		}
	}
}

// ---- DDS ------------------------------------------------------------------------------------------

@(private = "file")
decode_dds :: proc(data: []byte, allocator := context.allocator) -> (img: model.Image, ok: bool) {
	height := le32(data[12:])
	width := le32(data[16:])
	flags := le32(data[80:])
	four := string(data[84:88])
	bit_count := le32(data[88:])
	masks := [4]u32{u32(le32(data[92:])), u32(le32(data[96:])), u32(le32(data[100:])), u32(le32(data[104:]))}
	at := 128
	format := ""
	if flags & 0x4 != 0 {
		format = four
		if four == "DX10" {
			if len(data) < 148 {
				return {}, false
			}
			switch le32(data[128:]) {
			case 70, 71, 72:
				format = "DXT1"
			case 73, 74, 75:
				format = "DXT3"
			case 76, 77, 78:
				format = "DXT5"
			case 79, 80, 81:
				format = "ATI1"
			case 82, 83, 84:
				format = "ATI2"
			case 27, 28, 29:
				format = "RGBA"
			case 87, 88, 91:
				format = "BGRA"
			case 97, 98, 99:
				format = "BC7"
			case:
				return {}, false
			}
			at = 148
		}
	}
	if width <= 0 || height <= 0 {
		return {}, false
	}
	img = {width = width, height = height, pixels = make([]u8, width * height * 4, allocator)}
	switch format {
	case "":
		// Uncompressed, by its channel masks.
		bpp := bit_count / 8
		if bpp < 1 || at + width * height * bpp > len(data) {
			return {}, false
		}
		extract :: proc(v, mask: u32) -> u8 {
			if mask == 0 {
				return 255
			}
			shift := u32(0)
			for (mask >> shift) & 1 == 0 {
				shift += 1
			}
			m := mask >> shift
			return u8((v >> shift & m) * 255 / m)
		}
		for i in 0 ..< width * height {
			v: u32
			for k in 0 ..< bpp {
				v |= u32(data[at + i * bpp + k]) << uint(8 * k)
			}
			o := img.pixels[i * 4:][:4]
			o[0], o[1], o[2] = extract(v, masks[0]), extract(v, masks[1]), extract(v, masks[2])
			o[3] = masks[3] != 0 && flags & 0x1 != 0 || masks[3] != 0 ? extract(v, masks[3]) : 255
		}
	case "RGBA", "BGRA":
		if at + width * height * 4 > len(data) {
			return {}, false
		}
		copy(img.pixels, data[at:][:width * height * 4])
		if format == "BGRA" {
			for i in 0 ..< width * height {
				img.pixels[i * 4], img.pixels[i * 4 + 2] = img.pixels[i * 4 + 2], img.pixels[i * 4]
			}
		}
	case "DXT1", "DXT2", "DXT3", "DXT4", "DXT5", "ATI1", "BC4U", "ATI2", "BC5U":
		block_size := format == "DXT1" || format == "ATI1" || format == "BC4U" ? 8 : 16
		bw, bh := (width + 3) / 4, (height + 3) / 4
		if at + bw * bh * block_size > len(data) {
			return {}, false
		}
		block: [16][4]u8
		for by in 0 ..< bh {
			for bx in 0 ..< bw {
				b := data[at + (by * bw + bx) * block_size:][:block_size]
				switch format {
				case "DXT1":
					color_block(b, &block, true)
				case "DXT2", "DXT3":
					color_block(b[8:], &block, false)
					for k in 0 ..< 16 {
						a := (b[k / 2] >> uint((k & 1) * 4)) & 0xF
						block[k][3] = a * 17
					}
				case "DXT4", "DXT5":
					color_block(b[8:], &block, false)
					alpha: [16]u8
					value_block(b, &alpha)
					for k in 0 ..< 16 {
						block[k][3] = alpha[k]
					}
				case "ATI1", "BC4U":
					v: [16]u8
					value_block(b, &v)
					for k in 0 ..< 16 {
						block[k] = {v[k], v[k], v[k], 255}
					}
				case "ATI2", "BC5U":
					r, g: [16]u8
					value_block(b, &r)
					value_block(b[8:], &g)
					for k in 0 ..< 16 {
						block[k] = {r[k], g[k], 255, 255}
					}
				}
				for k in 0 ..< 16 {
					x, y := bx * 4 + k % 4, by * 4 + k / 4
					if x < width && y < height {
						copy(img.pixels[(y * width + x) * 4:][:4], block[k][:])
					}
				}
			}
		}
	case "BC7":
		pixels, decoded := decode_blocks(.BC7, data[at:], width, height, allocator = allocator)
		if !decoded {
			return {}, false
		}
		delete(img.pixels, allocator)
		img.pixels = pixels
	case:
		return {}, false
	}
	return img, true
}

@(private = "file")
color_block :: proc(b: []byte, out: ^[16][4]u8, dxt1: bool) {
	c0, c1 := u16(le16(b[0:])), u16(le16(b[2:]))
	expand :: proc(c: u16) -> [4]u8 {
		r, g, bl := (c >> 11) & 31, (c >> 5) & 63, c & 31
		return {u8(r * 255 / 31), u8(g * 255 / 63), u8(bl * 255 / 31), 255}
	}
	colors: [4][4]u8
	colors[0], colors[1] = expand(c0), expand(c1)
	if c0 > c1 || !dxt1 {
		for k in 0 ..< 3 {
			colors[2][k] = u8((2 * int(colors[0][k]) + int(colors[1][k])) / 3)
			colors[3][k] = u8((int(colors[0][k]) + 2 * int(colors[1][k])) / 3)
		}
		colors[2][3], colors[3][3] = 255, 255
	} else {
		for k in 0 ..< 3 {
			colors[2][k] = u8((int(colors[0][k]) + int(colors[1][k])) / 2)
		}
		colors[2][3] = 255
		colors[3] = {0, 0, 0, 0}
	}
	bits := u32(le32(b[4:]))
	for k in 0 ..< 16 {
		out[k] = colors[(bits >> uint(k * 2)) & 3]
	}
}

// BC4's (and DXT5 alpha's) two endpoints and 3-bit indices.
@(private = "file")
value_block :: proc(b: []byte, out: ^[16]u8) {
	a0, a1 := int(b[0]), int(b[1])
	values: [8]int
	values[0], values[1] = a0, a1
	if a0 > a1 {
		for k in 1 ..< 7 {
			values[k + 1] = ((7 - k) * a0 + k * a1) / 7
		}
	} else {
		for k in 1 ..< 5 {
			values[k + 1] = ((5 - k) * a0 + k * a1) / 5
		}
		values[6], values[7] = 0, 255
	}
	bits: u64
	for k in 0 ..< 6 {
		bits |= u64(b[2 + k]) << uint(8 * k)
	}
	for k in 0 ..< 16 {
		out[k] = u8(values[(bits >> uint(k * 3)) & 7])
	}
}
