package texture

import "core:encoding/endian"

// Block-compressed texture formats GPUs read, decoded to RGBA8: BC1 to BC5
// and BC7 (after bcdec, iOrange), ETC1, ETC2 and EAC (after detex, Harm
// Hanemaaijer), and ASTC LDR (after Android's deqp decoder as basis_universal
// ships it). Godot's imported textures and DDS files carry them.

Block_Format :: enum u8 {
	BC1,
	BC2,
	BC3,
	BC4,
	BC5,
	BC7,
	ETC1,
	ETC2_RGB,
	ETC2_RGBA,
	ETC2_RGB_A1,
	EAC_R11,
	EAC_RG11,
	ASTC,
}

// Bytes of one block, and the block's size in pixels (ASTC's comes in).
block_bytes :: proc(f: Block_Format) -> int {
	#partial switch f {
	case .BC1, .BC4, .ETC1, .ETC2_RGB, .ETC2_RGB_A1, .EAC_R11:
		return 8
	}
	return 16
}

// Bytes a level of width x height takes.
blocks_size :: proc(f: Block_Format, width, height: int, block_w := 4, block_h := 4) -> int {
	return ((width + block_w - 1) / block_w) * ((height + block_h - 1) / block_h) * block_bytes(f)
}

// Decodes the first level of a block-compressed image. block_w and block_h
// are ASTC's block size; the rest are 4 x 4.
decode_blocks :: proc(f: Block_Format, data: []byte, width, height: int, block_w := 4, block_h := 4, allocator := context.allocator) -> (pixels: []u8, ok: bool) {
	if width <= 0 || height <= 0 || block_w <= 0 || block_h <= 0 || block_w > 12 || block_h > 12 {
		return nil, false
	}
	bw, bh := block_w, block_h
	if f != .ASTC {
		bw, bh = 4, 4
	}
	across := (width + bw - 1) / bw
	down := (height + bh - 1) / bh
	size := block_bytes(f)
	if len(data) < across * down * size {
		return nil, false
	}
	pixels = make([]u8, width * height * 4, allocator)
	block: [12 * 12 * 4]u8
	for by in 0 ..< down {
		for bx in 0 ..< across {
			src := data[(by * across + bx) * size:][:size]
			for k in 0 ..< bw * bh {
				block[k * 4 + 0], block[k * 4 + 1], block[k * 4 + 2], block[k * 4 + 3] = 0, 0, 0, 255
			}
			switch f {
			case .BC1:
				color_block_bc(src, block[:], false, true)
			case .BC2:
				color_block_bc(src[8:], block[:], true, false)
				for k in 0 ..< 16 {
					v := (endian.unchecked_get_u64le(src) >> uint(k * 4)) & 15
					block[k * 4 + 3] = u8(v * 17)
				}
			case .BC3:
				color_block_bc(src[8:], block[:], true, false)
				bc4_block(src, block[:], 3)
			case .BC4:
				bc4_block(src, block[:], 0)
				for k in 0 ..< 16 {
					block[k * 4 + 1], block[k * 4 + 2] = block[k * 4], block[k * 4]
				}
			case .BC5:
				bc4_block(src, block[:], 0)
				bc4_block(src[8:], block[:], 1)
				for k in 0 ..< 16 {
					block[k * 4 + 2] = 0
				}
			case .BC7:
				bc7_block(src, block[:])
			case .ETC1, .ETC2_RGB:
				etc2_block(src, block[:], f == .ETC1, false)
			case .ETC2_RGB_A1:
				etc2_block(src, block[:], false, true)
			case .ETC2_RGBA:
				etc2_block(src[8:], block[:], false, false)
				eac_alpha(src, block[:])
			case .EAC_R11:
				eac11(src, block[:], 0)
				for k in 0 ..< 16 {
					block[k * 4 + 1], block[k * 4 + 2] = block[k * 4], block[k * 4]
				}
			case .EAC_RG11:
				eac11(src, block[:], 0)
				eac11(src[8:], block[:], 1)
				for k in 0 ..< 16 {
					block[k * 4 + 2] = 0
				}
			case .ASTC:
				astc_block(src, block[:], bw, bh)
			}
			for y in 0 ..< bh {
				py := by * bh + y
				if py >= height {
					break
				}
				for x in 0 ..< bw {
					px := bx * bw + x
					if px >= width {
						break
					}
					o := (py * width + px) * 4
					s := (y * bw + x) * 4
					pixels[o], pixels[o + 1], pixels[o + 2], pixels[o + 3] = block[s], block[s + 1], block[s + 2], block[s + 3]
				}
			}
		}
	}
	return pixels, true
}

// ---- BC1 to BC5 --------------------------------------------------------------------------------

@(private = "file")
color_block_bc :: proc(src: []byte, out: []u8, opaque_only, punch: bool) {
	c0 := u32(endian.unchecked_get_u16le(src))
	c1 := u32(endian.unchecked_get_u16le(src[2:]))
	r0, g0, b0 := (c0 >> 11) & 31, (c0 >> 5) & 63, c0 & 31
	r1, g1, b1 := (c1 >> 11) & 31, (c1 >> 5) & 63, c1 & 31
	colors: [4][4]u8
	colors[0] = {u8((r0 * 527 + 23) >> 6), u8((g0 * 259 + 33) >> 6), u8((b0 * 527 + 23) >> 6), 255}
	colors[1] = {u8((r1 * 527 + 23) >> 6), u8((g1 * 259 + 33) >> 6), u8((b1 * 527 + 23) >> 6), 255}
	if c0 > c1 || opaque_only {
		colors[2] = {u8(((2 * r0 + r1) * 351 + 61) >> 7), u8(((2 * g0 + g1) * 2763 + 1039) >> 11), u8(((2 * b0 + b1) * 351 + 61) >> 7), 255}
		colors[3] = {u8(((r0 + 2 * r1) * 351 + 61) >> 7), u8(((g0 + 2 * g1) * 2763 + 1039) >> 11), u8(((b0 + 2 * b1) * 351 + 61) >> 7), 255}
	} else {
		colors[2] = {u8(((r0 + r1) * 1053 + 125) >> 8), u8(((g0 + g1) * 4145 + 1019) >> 11), u8(((b0 + b1) * 1053 + 125) >> 8), 255}
		colors[3] = punch ? {0, 0, 0, 0} : {0, 0, 0, 255}
	}
	indices := endian.unchecked_get_u32le(src[4:])
	for k in 0 ..< 16 {
		c := colors[(indices >> uint(k * 2)) & 3]
		out[k * 4], out[k * 4 + 1], out[k * 4 + 2] = c[0], c[1], c[2]
		if !opaque_only {
			out[k * 4 + 3] = c[3]
		}
	}
}

// BC4's (and BC3's alpha) block into one channel.
@(private = "file")
bc4_block :: proc(src: []byte, out: []u8, channel: int) {
	block := endian.unchecked_get_u64le(src)
	a0, a1 := int(block & 0xff), int((block >> 8) & 0xff)
	values: [8]int
	values[0], values[1] = a0, a1
	if a0 > a1 {
		for k in 1 ..= 6 {
			values[k + 1] = ((7 - k) * a0 + k * a1) / 7
		}
	} else {
		for k in 1 ..= 4 {
			values[k + 1] = ((5 - k) * a0 + k * a1) / 5
		}
		values[6], values[7] = 0, 255
	}
	indices := block >> 16
	for k in 0 ..< 16 {
		out[k * 4 + channel] = u8(values[(indices >> uint(k * 3)) & 7])
	}
}

// ---- BC7 ---------------------------------------------------------------------------------------

@(private = "file")
BC7_PARTITIONS := [2][64]string {
	{
		"0011001100110011", "0001000100010001", "0111011101110111", "0001001100110111", "0000000100010011", "0011011101111111", "0001001101111111", "0000000100110111",
		"0000000000010011", "0011011111111111", "0000000101111111", "0000000000010111", "0001011111111111", "0000000011111111", "0000111111111111", "0000000000001111",
		"0000100011101111", "0111000100000000", "0000000010001110", "0111001100010000", "0011000100000000", "0000100011001110", "0000000010001100", "0111001100110001",
		"0011000100010000", "0000100010001100", "0110011001100110", "0011011001101100", "0001011111101000", "0000111111110000", "0111000110001110", "0011100110011100",
		"0101010101010101", "0000111100001111", "0101101001011010", "0011001111001100", "0011110000111100", "0101010110101010", "0110100101101001", "0101101010100101",
		"0111001111001110", "0001001111001000", "0011001001001100", "0011101111011100", "0110100110010110", "0011110011000011", "0110011010011001", "0000011001100000",
		"0100111001000000", "0010011100100000", "0000001001110010", "0000010011100100", "0110110010010011", "0011011011001001", "0110001110011100", "0011100111000110",
		"0110110011001001", "0110001100111001", "0111111010000001", "0001100011100111", "0000111100110011", "0011001111110000", "0010001011101110", "0100010001110111",
	},
	{
		"0011001102212222", "0001001122112221", "0000200122112211", "0222002200110111", "0000000011221122", "0011001100220022", "0022002211111111", "0011001122112211",
		"0000000011112222", "0000111111112222", "0000111122222222", "0012001200120012", "0112011201120112", "0122012201220122", "0011011211221222", "0011200122002220",
		"0001001101121122", "0111001120012200", "0000112211221122", "0022002200221111", "0111011102220222", "0001000122212221", "0000001101220122", "0000110022102210",
		"0122012200110000", "0012001211222222", "0110122112210110", "0000011012211221", "0022110211020022", "0110011020022222", "0011012201220011", "0000200022112221",
		"0000000211221222", "0222002200120011", "0011001200220222", "0120012001200120", "0000111122220000", "0120120120120120", "0120201212010120", "0011220011220011",
		"0011112222000011", "0101010122222222", "0000000021212121", "0022112200221122", "0022001100220011", "0220122102201221", "0101222222220101", "0000212121212121",
		"0101010101012222", "0222011102220111", "0002111200021112", "0000211221122112", "0222011101110222", "0002111211120002", "0110011001102222", "0000000021122112",
		"0110011022222222", "0022001100110022", "0022112211220022", "0000000000002112", "0002000100020001", "0222122202221222", "0101222222222222", "0111201122012220",
	},
}

// The second subset's anchor in a two-subset partition.
@(private = "file")
BC7_ANCHOR_2 := [64]u8 {
	15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15,
	15, 2, 8, 2, 2, 8, 8, 15, 2, 8, 2, 2, 8, 8, 2, 2,
	15, 15, 6, 8, 2, 8, 15, 15, 2, 8, 2, 2, 2, 15, 15, 6,
	6, 2, 6, 8, 15, 15, 2, 2, 15, 15, 15, 15, 15, 2, 2, 15,
}

// The second and third subsets' anchors in a three-subset partition.
@(private = "file")
BC7_ANCHOR_3 := [64][2]u8 {
	{3, 15}, {3, 8}, {15, 8}, {15, 3}, {8, 15}, {3, 15}, {15, 3}, {15, 8}, {8, 15}, {8, 15}, {6, 15}, {6, 15}, {6, 15}, {5, 15}, {3, 15}, {3, 8},
	{3, 15}, {3, 8}, {8, 15}, {15, 3}, {3, 15}, {3, 8}, {6, 15}, {10, 8}, {5, 3}, {8, 15}, {8, 6}, {6, 10}, {8, 15}, {5, 15}, {15, 10}, {15, 8},
	{8, 15}, {15, 3}, {3, 15}, {5, 10}, {6, 10}, {10, 8}, {8, 9}, {15, 10}, {15, 6}, {3, 15}, {15, 8}, {5, 15}, {15, 3}, {15, 6}, {15, 6}, {15, 8},
	{3, 15}, {15, 3}, {5, 15}, {5, 15}, {5, 15}, {8, 15}, {5, 15}, {10, 15}, {5, 15}, {10, 15}, {8, 15}, {13, 15}, {15, 3}, {12, 15}, {3, 15}, {3, 8},
}

@(private = "file")
Bits128 :: struct {
	low, high: u64,
}

@(private = "file")
take :: proc(b: ^Bits128, n: uint) -> int {
	if n == 0 {
		return 0
	}
	mask := (u64(1) << n) - 1
	v := b.low & mask
	b.low = (b.low >> n) | ((b.high & mask) << (64 - n))
	b.high >>= n
	return int(v)
}

@(private = "file")
bc7_block :: proc(src: []byte, out: []u8) {
	BITS := [2][8]int{{4, 6, 5, 7, 5, 7, 7, 5}, {0, 0, 0, 0, 6, 8, 7, 5}}
	W2 := [4]int{0, 21, 43, 64}
	W3 := [8]int{0, 9, 18, 27, 37, 46, 55, 64}
	W4 := [16]int{0, 4, 9, 13, 17, 21, 26, 30, 34, 38, 43, 47, 51, 55, 60, 64}
	HAS_P :: 0b11001011
	b := Bits128{endian.unchecked_get_u64le(src), endian.unchecked_get_u64le(src[8:])}
	mode := 0
	for mode < 8 && take(&b, 1) == 0 {
		mode += 1
	}
	if mode >= 8 {
		for k in 0 ..< 64 {
			out[k] = 0
		}
		return
	}
	partition, subsets, rotation, selection := 0, 1, 0, 0
	if mode == 0 || mode == 1 || mode == 2 || mode == 3 || mode == 7 {
		subsets = (mode == 0 || mode == 2) ? 3 : 2
		partition = take(&b, mode == 0 ? 4 : 6)
	}
	ends := subsets * 2
	if mode == 4 || mode == 5 {
		rotation = take(&b, 2)
		if mode == 4 {
			selection = take(&b, 1)
		}
	}
	e: [6][4]int
	for c in 0 ..< 3 {
		for j in 0 ..< ends {
			e[j][c] = take(&b, uint(BITS[0][mode]))
		}
	}
	if BITS[1][mode] > 0 {
		for j in 0 ..< ends {
			e[j][3] = take(&b, uint(BITS[1][mode]))
		}
	}
	if mode == 0 || mode == 1 || mode == 3 || mode == 6 || mode == 7 {
		for j in 0 ..< ends {
			for c in 0 ..< 4 {
				e[j][c] <<= 1
			}
		}
		if mode == 1 {
			p0, p1 := take(&b, 1), take(&b, 1)
			for c in 0 ..< 3 {
				e[0][c] |= p0
				e[1][c] |= p0
				e[2][c] |= p1
				e[3][c] |= p1
			}
		} else if HAS_P & (1 << uint(mode)) != 0 {
			for j in 0 ..< ends {
				p := take(&b, 1)
				for c in 0 ..< 4 {
					e[j][c] |= p
				}
			}
		}
	}
	for j in 0 ..< ends {
		bits := BITS[0][mode] + ((HAS_P >> uint(mode)) & 1)
		for c in 0 ..< 3 {
			e[j][c] = e[j][c] << uint(8 - bits)
			e[j][c] |= e[j][c] >> uint(bits)
		}
		bits = BITS[1][mode] + ((HAS_P >> uint(mode)) & 1)
		e[j][3] = e[j][3] << uint(8 - bits)
		e[j][3] |= e[j][3] >> uint(bits)
	}
	if BITS[1][mode] == 0 {
		for j in 0 ..< ends {
			e[j][3] = 255
		}
	}
	index_bits := (mode == 0 || mode == 1) ? 3 : mode == 6 ? 4 : 2
	index_bits2 := mode == 4 ? 3 : mode == 5 ? 2 : 0
	weights := index_bits == 2 ? W2[:] : index_bits == 3 ? W3[:] : W4[:]
	weights2 := index_bits2 == 2 ? W2[:] : W3[:]
	subset_of :: proc(subsets, partition, k: int) -> int {
		if subsets == 1 {
			return 0
		}
		return int(BC7_PARTITIONS[subsets - 2][partition][k] - '0')
	}
	anchor :: proc(subsets, partition, k: int) -> bool {
		if k == 0 {
			return true
		}
		switch subsets {
		case 2:
			return int(BC7_ANCHOR_2[partition]) == k
		case 3:
			return int(BC7_ANCHOR_3[partition][0]) == k || int(BC7_ANCHOR_3[partition][1]) == k
		}
		return false
	}
	indices: [16]int
	for k in 0 ..< 16 {
		n := index_bits
		if anchor(subsets, partition, k) {
			n -= 1
		}
		indices[k] = take(&b, uint(n))
	}
	lerp :: proc(a, b: int, weights: []int, i: int) -> int {
		return (a * (64 - weights[i]) + b * weights[i] + 32) >> 6
	}
	for k in 0 ..< 16 {
		s := subset_of(subsets, partition, k)
		i := indices[k]
		c: [4]int
		if index_bits2 == 0 {
			for ch in 0 ..< 4 {
				c[ch] = lerp(e[s * 2][ch], e[s * 2 + 1][ch], weights, i)
			}
		} else {
			i2 := take(&b, uint(k == 0 ? index_bits2 - 1 : index_bits2))
			if selection == 0 {
				for ch in 0 ..< 3 {
					c[ch] = lerp(e[s * 2][ch], e[s * 2 + 1][ch], weights, i)
				}
				c[3] = lerp(e[s * 2][3], e[s * 2 + 1][3], weights2, i2)
			} else {
				for ch in 0 ..< 3 {
					c[ch] = lerp(e[s * 2][ch], e[s * 2 + 1][ch], weights2, i2)
				}
				c[3] = lerp(e[s * 2][3], e[s * 2 + 1][3], weights, i)
			}
		}
		switch rotation {
		case 1:
			c[0], c[3] = c[3], c[0]
		case 2:
			c[1], c[3] = c[3], c[1]
		case 3:
			c[2], c[3] = c[3], c[2]
		}
		for ch in 0 ..< 4 {
			out[k * 4 + ch] = u8(clamp(c[ch], 0, 255))
		}
	}
}

// ---- ETC1, ETC2 and EAC ---------------------------------------------------------------------

@(private = "file")
ETC_MODIFIERS := [8][4]int{{2, 8, -2, -8}, {5, 17, -5, -17}, {9, 29, -9, -29}, {13, 42, -13, -42}, {18, 60, -18, -60}, {24, 80, -24, -80}, {33, 106, -33, -106}, {47, 183, -47, -183}}

@(private = "file")
ETC_DISTANCES := [8]int{3, 6, 11, 16, 23, 32, 41, 64}

@(private = "file")
EAC_MODIFIERS := [16][8]int {
	{-3, -6, -9, -15, 2, 5, 8, 14},
	{-3, -7, -10, -13, 2, 6, 9, 12},
	{-2, -5, -8, -13, 1, 4, 7, 12},
	{-2, -4, -6, -13, 1, 3, 5, 12},
	{-3, -6, -8, -12, 2, 5, 7, 11},
	{-3, -7, -9, -11, 2, 6, 8, 10},
	{-4, -7, -8, -11, 3, 6, 7, 10},
	{-3, -5, -8, -11, 2, 4, 7, 10},
	{-2, -6, -8, -10, 1, 5, 7, 9},
	{-2, -5, -8, -10, 1, 4, 7, 9},
	{-2, -4, -8, -10, 1, 3, 7, 9},
	{-2, -5, -7, -10, 1, 4, 6, 9},
	{-3, -4, -7, -10, 2, 3, 6, 9},
	{-1, -2, -3, -10, 0, 1, 2, 9},
	{-4, -6, -8, -9, 3, 5, 7, 8},
	{-3, -5, -7, -9, 2, 4, 6, 8},
}

@(private = "file")
clamp255 :: #force_inline proc(v: int) -> u8 {
	return u8(clamp(v, 0, 255))
}

@(private = "file")
complement3 :: #force_inline proc(x: int) -> int {
	return x & 4 != 0 ? ((x & 3) - 4) << 3 : x << 3
}

// ETC's pixel k is column-major: x = k / 4, y = k % 4.
@(private = "file")
etc_put :: #force_inline proc(out: []u8, k: int, r, g, b: int, a: u8 = 255) {
	o := ((k & 3) * 4 + (k >> 2)) * 4
	out[o], out[o + 1], out[o + 2], out[o + 3] = clamp255(r), clamp255(g), clamp255(b), a
}

// An ETC1 or ETC2 colour block; punch is ETC2's punch-through alpha.
@(private = "file")
etc2_block :: proc(s: []byte, out: []u8, etc1_only, punch: bool) {
	differential := s[3] & 2 != 0
	word := u32(s[4]) << 24 | u32(s[5]) << 16 | u32(s[6]) << 8 | u32(s[7])
	index_of :: proc(word: u32, k: int) -> int {
		return int((word >> uint(k)) & 1) | int((word >> uint(16 + k - 1)) & 2)
	}
	if punch || differential {
		r := int(s[0] & 0xf8) + complement3(int(s[0] & 7))
		g := int(s[1] & 0xf8) + complement3(int(s[1] & 7))
		b := int(s[2] & 0xf8) + complement3(int(s[2] & 7))
		if !etc1_only {
			opaque := !punch || differential
			if r & 0xff07 != 0 || g & 0xff07 != 0 {
				// T and H modes.
				t := r & 0xff07 != 0
				c1, c2: [3]int
				distance: int
				if t {
					c1 = {(int(s[0] & 0x18) >> 1) | int(s[0] & 3), int(s[1] & 0xf0) >> 4, int(s[1] & 0x0f)}
					c2 = {int(s[2] & 0xf0) >> 4, int(s[2] & 0x0f), int(s[3] & 0xf0) >> 4}
					distance = ETC_DISTANCES[(int(s[3] & 0x0c) >> 1) | int(s[3] & 1)]
				} else {
					c1 = {int(s[0] & 0x78) >> 3, (int(s[0] & 7) << 1) | (int(s[1] & 0x10) >> 4), int(s[1] & 8) | (int(s[1] & 3) << 1) | (int(s[2] & 0x80) >> 7)}
					c2 = {int(s[2] & 0x78) >> 3, (int(s[2] & 7) << 1) | (int(s[3] & 0x80) >> 7), int(s[3] & 0x78) >> 3}
				}
				for c in 0 ..< 3 {
					c1[c] |= c1[c] << 4
					c2[c] |= c2[c] << 4
				}
				paint: [4][3]int
				if t {
					paint[0] = c1
					paint[2] = c2
					paint[1] = c2 + distance
					paint[3] = c2 - distance
				} else {
					v1 := (c1[0] << 16) + (c1[1] << 8) + c1[2]
					v2 := (c2[0] << 16) + (c2[1] << 8) + c2[2]
					bit := v1 >= v2 ? 1 : 0
					distance = ETC_DISTANCES[int(s[3] & 4) | (int(s[3] & 1) << 1) | bit]
					paint[0] = c1 + distance
					paint[1] = c1 - distance
					paint[2] = c2 + distance
					paint[3] = c2 - distance
				}
				for k in 0 ..< 16 {
					i := index_of(word, k)
					if !opaque && i == 2 {
						etc_put(out, k, 0, 0, 0, 0)
					} else {
						etc_put(out, k, paint[i][0], paint[i][1], paint[i][2])
					}
				}
				return
			}
			if b & 0xff07 != 0 {
				// Planar mode.
				ro := int(s[0] & 0x7e) >> 1
				go := (int(s[0] & 1) << 6) | (int(s[1] & 0x7e) >> 1)
				bo := (int(s[1] & 1) << 5) | int(s[2] & 0x18) | (int(s[2] & 3) << 1) | (int(s[3] & 0x80) >> 7)
				rh := (int(s[3] & 0x7c) >> 1) | int(s[3] & 1)
				gh := int(s[4] & 0xfe) >> 1
				bh := (int(s[4] & 1) << 5) | (int(s[5] & 0xf8) >> 3)
				rv := (int(s[5] & 7) << 3) | (int(s[6] & 0xe0) >> 5)
				gv := (int(s[6] & 0x1f) << 2) | (int(s[7] & 0xc0) >> 6)
				bv := int(s[7] & 0x3f)
				six :: proc(v: int) -> int {return (v << 2) | ((v & 0x30) >> 4)}
				seven :: proc(v: int) -> int {return (v << 1) | ((v & 0x40) >> 6)}
				ro, go, bo = six(ro), seven(go), six(bo)
				rh, gh, bh = six(rh), seven(gh), six(bh)
				rv, gv, bv = six(rv), seven(gv), six(bv)
				for y in 0 ..< 4 {
					for x in 0 ..< 4 {
						o := (y * 4 + x) * 4
						out[o] = clamp255((x * (rh - ro) + y * (rv - ro) + 4 * ro + 2) >> 2)
						out[o + 1] = clamp255((x * (gh - go) + y * (gv - go) + 4 * go + 2) >> 2)
						out[o + 2] = clamp255((x * (bh - bo) + y * (bv - bo) + 4 * bo + 2) >> 2)
						out[o + 3] = 255
					}
				}
				return
			}
		}
	}
	// ETC1's individual and differential modes.
	b1, b2: [3]int
	if differential || punch {
		for c in 0 ..< 3 {
			v := int(s[c] & 0xf8)
			b1[c] = v | (v >> 5)
			w := v + complement3(int(s[c] & 7))
			b2[c] = (w & 0xff) | ((w & 0xff) >> 5)
		}
	} else {
		for c in 0 ..< 3 {
			b1[c] = int(s[c] & 0xf0) | (int(s[c] & 0xf0) >> 4)
			b2[c] = int(s[c] & 0x0f) | (int(s[c] & 0x0f) << 4)
		}
	}
	table1 := int(s[3] & 0xe0) >> 5
	table2 := int(s[3] & 0x1c) >> 2
	flip := s[3] & 1 != 0
	transparent := punch && !differential
	for k in 0 ..< 16 {
		x, y := k >> 2, k & 3
		second := flip ? y >= 2 : x >= 2
		base := second ? b2 : b1
		table := second ? table2 : table1
		i := index_of(word, k)
		if transparent {
			if i == 2 {
				etc_put(out, k, 0, 0, 0, 0)
				continue
			}
			m := i == 0 ? 0 : ETC_MODIFIERS[table][i]
			etc_put(out, k, base[0] + m, base[1] + m, base[2] + m)
			continue
		}
		m := ETC_MODIFIERS[table][i]
		etc_put(out, k, base[0] + m, base[1] + m, base[2] + m)
	}
}

// ETC2's EAC alpha (8 bits) into the alpha channel.
@(private = "file")
eac_alpha :: proc(s: []byte, out: []u8) {
	base := int(s[0])
	table := EAC_MODIFIERS[s[1] & 0x0f]
	multiplier := int(s[1] & 0xf0) >> 4
	bits := u64(s[2]) << 40 | u64(s[3]) << 32 | u64(s[4]) << 24 | u64(s[5]) << 16 | u64(s[6]) << 8 | u64(s[7])
	for k in 0 ..< 16 {
		m := table[(bits >> uint(45 - k * 3)) & 7]
		out[((k & 3) * 4 + (k >> 2)) * 4 + 3] = clamp255(base + m * multiplier)
	}
}

// EAC R11 (unsigned) into one channel, its top 8 bits.
@(private = "file")
eac11 :: proc(s: []byte, out: []u8, channel: int) {
	q := endian.unchecked_get_u64be(s)
	base := int((q >> 56) & 0xff) * 8 + 4
	table := EAC_MODIFIERS[(q >> 48) & 0x0f]
	multiplier := int((q >> 52) & 0x0f) * 8
	if multiplier == 0 {
		multiplier = 1
	}
	for k in 0 ..< 16 {
		m := table[(q >> uint(45 - k * 3)) & 7]
		v := clamp(base + m * multiplier, 0, 2047)
		out[((k & 3) * 4 + (k >> 2)) * 4 + channel] = u8(v >> 3)
	}
}

// ---- ASTC (LDR) --------------------------------------------------------------------------------

@(private = "file")
Astc_Bits :: struct {
	words: [2]u64,
}

@(private = "file")
astc_bits :: proc(b: ^Astc_Bits, low, high: int) -> u32 {
	if high < low {
		return 0
	}
	n := high - low + 1
	value: u64
	if low >= 64 {
		value = b.words[1] >> uint(low - 64)
	} else if high < 64 {
		value = b.words[0] >> uint(low)
	} else {
		value = (b.words[0] >> uint(low)) | (b.words[1] << uint(64 - low))
	}
	if n < 64 {
		value &= (u64(1) << uint(n)) - 1
	}
	return u32(value)
}

@(private = "file")
Stream :: struct {
	b:       ^Astc_Bits,
	start:   int,
	length:  int,
	forward: bool,
	at:      int,
}

@(private = "file")
next_bits :: proc(s: ^Stream, n: int) -> u32 {
	if n == 0 || s.at >= s.length {
		return 0
	}
	end := s.at + n
	from_src := max(0, min(s.length, end) - s.at)
	low, high := s.at, s.at + from_src - 1
	s.at += n
	if s.forward {
		return astc_bits(s.b, s.start + low, s.start + high)
	}
	v := astc_bits(s.b, s.start - high, s.start - low)
	r: u32
	for i in 0 ..< from_src {
		r |= ((v >> uint(i)) & 1) << uint(from_src - 1 - i)
	}
	return r
}

@(private = "file")
Ise_Mode :: enum u8 {
	Trit,
	Quint,
	Bits,
}

@(private = "file")
Ise :: struct {
	mode: Ise_Mode,
	bits: int,
}

@(private = "file")
Ise_Value :: struct {
	m, tq, v: u32,
}

@(private = "file")
ise_bits :: proc(p: Ise, n: int) -> int {
	switch p.mode {
	case .Trit:
		return (n * 8 + 4) / 5 + n * p.bits
	case .Quint:
		return (n * 7 + 2) / 3 + n * p.bits
	case .Bits:
		return n * p.bits
	}
	return 0
}

@(private = "file")
max_range_ise :: proc(available, n: int) -> Ise {
	trit, quint, plain := 6, 5, 8
	for {
		tr := trit > 0 ? (3 << uint(trit)) - 1 : -1
		qr := quint > 0 ? (5 << uint(quint)) - 1 : -1
		pr := plain > 0 ? (1 << uint(plain)) - 1 : -1
		best := max(tr, qr, pr)
		if best < 0 {
			return {.Bits, 0}
		}
		if best == tr {
			if ise_bits({.Trit, trit}, n) <= available {
				return {.Trit, trit}
			}
			trit -= 1
		} else if best == qr {
			if ise_bits({.Quint, quint}, n) <= available {
				return {.Quint, quint}
			}
			quint -= 1
		} else {
			if ise_bits({.Bits, plain}, n) <= available {
				return {.Bits, plain}
			}
			plain -= 1
		}
	}
}

// The five trits in an 8-bit T, as the ASTC specification decodes them.
@(private = "file")
trits_of :: proc(t: u32) -> (out: [5]u32) {
	bit :: proc(v: u32, i: uint) -> u32 {return (v >> i) & 1}
	c: u32
	if (t >> 2) & 7 == 7 {
		c = ((t >> 5) & 7) << 2 | (t & 3)
		out[4], out[3] = 2, 2
	} else {
		c = t & 31
		if (t >> 5) & 3 == 3 {
			out[4] = 2
			out[3] = bit(t, 7)
		} else {
			out[4] = bit(t, 7)
			out[3] = (t >> 5) & 3
		}
	}
	if c & 3 == 3 {
		out[2] = 2
		out[1] = bit(c, 4)
		out[0] = bit(c, 3) << 1 | (bit(c, 2) & ~bit(c, 3) & 1)
	} else if (c >> 2) & 3 == 3 {
		out[2], out[1] = 2, 2
		out[0] = c & 3
	} else {
		out[2] = bit(c, 4)
		out[1] = (c >> 2) & 3
		out[0] = bit(c, 1) << 1 | (bit(c, 0) & ~bit(c, 1) & 1)
	}
	return
}

// The three quints in a 7-bit Q.
@(private = "file")
quints_of :: proc(q: u32) -> (out: [3]u32) {
	bit :: proc(v: u32, i: uint) -> u32 {return (v >> i) & 1}
	if (q >> 1) & 3 == 3 && (q >> 5) & 3 == 0 {
		out[2] = bit(q, 0) << 2 | (bit(q, 4) & ~bit(q, 0) & 1) << 1 | (bit(q, 3) & ~bit(q, 0) & 1)
		out[1], out[0] = 4, 4
		return
	}
	c: u32
	if (q >> 1) & 3 == 3 {
		out[2] = 4
		c = ((q >> 3) & 3) << 3 | (~(q >> 5) & 3) << 1 | bit(q, 0)
	} else {
		out[2] = (q >> 5) & 3
		c = q & 31
	}
	if c & 7 == 5 {
		out[1] = 4
		out[0] = (c >> 3) & 3
	} else {
		out[1] = (c >> 3) & 3
		out[0] = c & 7
	}
	return
}

@(private = "file")
decode_ise :: proc(dst: []Ise_Value, n: int, s: ^Stream, p: Ise) {
	switch p.mode {
	case .Trit:
		for block := 0; block * 5 < n; block += 1 {
			count := min(5, n - block * 5)
			m: [5]u32
			m[0] = next_bits(s, p.bits)
			t01 := next_bits(s, 2)
			m[1] = next_bits(s, p.bits)
			t23 := next_bits(s, 2)
			m[2] = next_bits(s, p.bits)
			t4 := next_bits(s, 1)
			m[3] = next_bits(s, p.bits)
			t56 := next_bits(s, 2)
			m[4] = next_bits(s, p.bits)
			t7 := next_bits(s, 1)
			if count < 2 {t23 = 0}
			if count < 3 {t4 = 0}
			if count < 4 {t56 = 0}
			if count < 5 {t7 = 0}
			trits := trits_of(t7 << 7 | t56 << 5 | t4 << 4 | t23 << 2 | t01)
			for i in 0 ..< count {
				dst[block * 5 + i] = {m[i], trits[i], trits[i] << uint(p.bits) + m[i]}
			}
		}
	case .Quint:
		for block := 0; block * 3 < n; block += 1 {
			count := min(3, n - block * 3)
			m: [3]u32
			m[0] = next_bits(s, p.bits)
			q012 := next_bits(s, 3)
			m[1] = next_bits(s, p.bits)
			q34 := next_bits(s, 2)
			m[2] = next_bits(s, p.bits)
			q56 := next_bits(s, 2)
			if count < 2 {q34 = 0}
			if count < 3 {q56 = 0}
			quints := quints_of(q56 << 5 | q34 << 3 | q012)
			for i in 0 ..< count {
				dst[block * 3 + i] = {m[i], quints[i], quints[i] << uint(p.bits) + m[i]}
			}
		}
	case .Bits:
		for i in 0 ..< n {
			v := next_bits(s, p.bits)
			dst[i] = {v, 0, v}
		}
	}
}

@(private = "file")
replicate :: proc(v: u32, from, to: int) -> u32 {
	if from <= 0 {
		return 0
	}
	out: u32
	for shift := to - from; shift > -from; shift -= from {
		out |= shift >= 0 ? v << uint(shift) : v >> uint(-shift)
	}
	return out
}

@(private = "file")
astc_error :: proc(out: []u8, n: int) {
	for k in 0 ..< n {
		out[k * 4], out[k * 4 + 1], out[k * 4 + 2], out[k * 4 + 3] = 255, 0, 255, 255
	}
}

@(private = "file")
astc_block :: proc(src: []byte, out: []u8, bw, bh: int) {
	b := Astc_Bits{{endian.unchecked_get_u64le(src), endian.unchecked_get_u64le(src[8:])}}
	texels := bw * bh
	mode := astc_bits(&b, 0, 10)
	bit :: proc(v: u32, i: uint) -> u32 {return (v >> i) & 1}
	field :: proc(v: u32, low, high: uint) -> u32 {return (v >> low) & ((1 << (high - low + 1)) - 1)}
	// Void extent: one colour.
	if field(mode, 0, 8) == 0x1fc {
		if bit(mode, 9) != 0 {
			astc_error(out, texels)
			return
		}
		for k in 0 ..< texels {
			for c in 0 ..< 4 {
				out[k * 4 + c] = u8(astc_bits(&b, 64 + c * 16 + 8, 64 + c * 16 + 15))
			}
		}
		return
	}
	if field(mode, 0, 1) == 0 && field(mode, 6, 8) == 7 || field(mode, 0, 3) == 0 {
		astc_error(out, texels)
		return
	}
	gw, gh: int
	r: u32
	if field(mode, 0, 1) == 0 {
		r = bit(mode, 3) << 2 | bit(mode, 2) << 1 | bit(mode, 4)
		i78 := field(mode, 7, 8)
		a := int(field(mode, 5, 6))
		switch i78 {
		case 0:
			gw, gh = 12, a + 2
		case 1:
			gw, gh = a + 2, 12
		case 2:
			gw, gh = a + 6, int(field(mode, 9, 10)) + 6
		case 3:
			if bit(mode, 5) != 0 {
				gw, gh = 10, 6
			} else {
				gw, gh = 6, 10
			}
		}
	} else {
		r = bit(mode, 1) << 2 | bit(mode, 0) << 1 | bit(mode, 4)
		i23 := field(mode, 2, 3)
		a := int(field(mode, 5, 6))
		if i23 == 3 {
			bb := int(bit(mode, 7))
			if bit(mode, 8) != 0 {
				gw, gh = bb + 2, a + 2
			} else {
				gw, gh = a + 2, bb + 6
			}
		} else {
			bb := int(field(mode, 7, 8))
			switch i23 {
			case 0:
				gw, gh = bb + 4, a + 2
			case 1:
				gw, gh = bb + 8, a + 2
			case 2:
				gw, gh = a + 2, bb + 8
			}
		}
	}
	zero_dh := field(mode, 0, 1) == 0 && field(mode, 7, 8) == 2
	high := zero_dh ? false : bit(mode, 9) != 0
	dual := zero_dh ? false : bit(mode, 10) != 0
	weight_ise := Ise{.Bits, 0}
	if high {
		switch r {
		case 2:
			weight_ise = {.Quint, 1}
		case 3:
			weight_ise = {.Trit, 2}
		case 4:
			weight_ise = {.Bits, 4}
		case 5:
			weight_ise = {.Quint, 2}
		case 6:
			weight_ise = {.Trit, 3}
		case 7:
			weight_ise = {.Bits, 5}
		}
	} else {
		switch r {
		case 2:
			weight_ise = {.Bits, 1}
		case 3:
			weight_ise = {.Trit, 0}
		case 4:
			weight_ise = {.Bits, 2}
		case 5:
			weight_ise = {.Quint, 0}
		case 6:
			weight_ise = {.Trit, 1}
		case 7:
			weight_ise = {.Bits, 3}
		}
	}
	planes := dual ? 2 : 1
	weight_count := gw * gh * planes
	weight_bits := ise_bits(weight_ise, weight_count)
	partitions := int(astc_bits(&b, 11, 12)) + 1
	if weight_count > 64 || weight_bits > 96 || weight_bits < 24 || gw > bw || gh > bh || partitions == 4 && dual {
		astc_error(out, texels)
		return
	}
	single_cem := partitions == 1 || astc_bits(&b, 23, 24) == 0
	config_bits := (partitions == 1 ? 17 : single_cem ? 29 : 25 + 3 * partitions) + (dual ? 2 : 0)
	endpoint_bits := 128 - weight_bits - config_bits
	extra_start := 127 - weight_bits - (single_cem ? -1 : partitions == 4 ? 7 : partitions == 3 ? 4 : partitions == 2 ? 1 : 0)
	cems: [4]u32
	if partitions == 1 {
		cems[0] = astc_bits(&b, 13, 16)
	} else {
		selector := astc_bits(&b, 23, 24)
		if selector == 0 {
			m := astc_bits(&b, 25, 28)
			for i in 0 ..< partitions {
				cems[i] = m
			}
		} else {
			for i in 0 ..< partitions {
				class := selector - (astc_bits(&b, 25 + i, 25 + i) != 0 ? 0 : 1)
				l0 := partitions + 2 * i
				l1 := l0 + 1
				low0 := astc_bits(&b, l0 < 4 ? 25 + l0 : extra_start + l0 - 4, l0 < 4 ? 25 + l0 : extra_start + l0 - 4)
				low1 := astc_bits(&b, l1 < 4 ? 25 + l1 : extra_start + l1 - 4, l1 < 4 ? 25 + l1 : extra_start + l1 - 4)
				cems[i] = class << 2 | low1 << 1 | low0
			}
		}
	}
	value_count := 0
	for i in 0 ..< partitions {
		value_count += int(cems[i] / 4 + 1) * 2
	}
	if value_count > 18 || endpoint_bits < (13 * value_count + 4) / 5 {
		astc_error(out, texels)
		return
	}
	// Endpoints.
	endpoint_ise := max_range_ise(endpoint_bits, value_count)
	values: [18]Ise_Value
	stream := Stream {
		b       = &b,
		start   = partitions == 1 ? 17 : 29,
		length  = endpoint_bits,
		forward = true,
	}
	decode_ise(values[:], value_count, &stream, endpoint_ise)
	unq: [18]u32
	if endpoint_ise.mode != .Bits {
		range_case := endpoint_ise.bits * 2 - (endpoint_ise.mode == .Trit ? 2 : 1)
		CA := [11]u32{204, 113, 93, 54, 44, 26, 22, 13, 11, 6, 5}
		c := CA[clamp(range_case, 0, 10)]
		for k in 0 ..< value_count {
			m := values[k].m
			a := bit(m, 0)
			bb, cc, d, e, f := bit(m, 1), bit(m, 2), bit(m, 3), bit(m, 4), bit(m, 5)
			A := a == 0 ? u32(0) : 0x1ff
			B: u32
			switch range_case {
			case 2:
				B = bb << 8 | bb << 4 | bb << 2 | bb << 1
			case 3:
				B = bb << 8 | bb << 3 | bb << 2
			case 4:
				B = cc << 8 | bb << 7 | cc << 3 | bb << 2 | cc << 1 | bb
			case 5:
				B = cc << 8 | bb << 7 | cc << 2 | bb << 1 | cc
			case 6:
				B = d << 8 | cc << 7 | bb << 6 | d << 2 | cc << 1 | bb
			case 7:
				B = d << 8 | cc << 7 | bb << 6 | d << 1 | cc
			case 8:
				B = e << 8 | d << 7 | cc << 6 | bb << 5 | e << 1 | d
			case 9:
				B = e << 8 | d << 7 | cc << 6 | bb << 5 | e
			case 10:
				B = f << 8 | e << 7 | d << 6 | cc << 5 | bb << 4 | f
			}
			unq[k] = (((values[k].tq * c + B) ~ A) >> 2) | (A & 0x80)
		}
	} else {
		for k in 0 ..< value_count {
			unq[k] = replicate(values[k].v, endpoint_ise.bits, 8)
		}
	}
	e0, e1: [4][4]int
	hdr: [4]bool
	at := 0
	transfer :: proc(a, b: ^int) {
		b^ >>= 1
		b^ |= a^ & 0x80
		a^ >>= 1
		a^ &= 0x3f
		if a^ & 0x20 != 0 {
			a^ -= 0x40
		}
	}
	blue :: proc(r, g, b, a: int) -> [4]int {return {(r + b) >> 1, (g + b) >> 1, b, a}}
	clamp4 :: proc(v: [4]int) -> [4]int {return {clamp(v[0], 0, 255), clamp(v[1], 0, 255), clamp(v[2], 0, 255), clamp(v[3], 0, 255)}}
	for p in 0 ..< partitions {
		v: [8]int
		n := int(cems[p] / 4 + 1) * 2
		for k in 0 ..< n {
			v[k] = int(unq[at + k])
		}
		at += n
		switch cems[p] {
		case 0:
			e0[p], e1[p] = {v[0], v[0], v[0], 255}, {v[1], v[1], v[1], 255}
		case 1:
			l0 := (v[0] >> 2) | ((v[1] >> 6) & 3) << 6
			l1 := min(255, l0 + (v[1] & 0x3f))
			e0[p], e1[p] = {l0, l0, l0, 255}, {l1, l1, l1, 255}
		case 4:
			e0[p], e1[p] = {v[0], v[0], v[0], v[2]}, {v[1], v[1], v[1], v[3]}
		case 5:
			transfer(&v[1], &v[0])
			transfer(&v[3], &v[2])
			e0[p] = clamp4({v[0], v[0], v[0], v[2]})
			e1[p] = clamp4({v[0] + v[1], v[0] + v[1], v[0] + v[1], v[2] + v[3]})
		case 6:
			e0[p] = {(v[0] * v[3]) >> 8, (v[1] * v[3]) >> 8, (v[2] * v[3]) >> 8, 255}
			e1[p] = {v[0], v[1], v[2], 255}
		case 8:
			if v[1] + v[3] + v[5] >= v[0] + v[2] + v[4] {
				e0[p], e1[p] = {v[0], v[2], v[4], 255}, {v[1], v[3], v[5], 255}
			} else {
				e0[p], e1[p] = blue(v[1], v[3], v[5], 255), blue(v[0], v[2], v[4], 255)
			}
		case 9:
			transfer(&v[1], &v[0])
			transfer(&v[3], &v[2])
			transfer(&v[5], &v[4])
			if v[1] + v[3] + v[5] >= 0 {
				e0[p] = clamp4({v[0], v[2], v[4], 255})
				e1[p] = clamp4({v[0] + v[1], v[2] + v[3], v[4] + v[5], 255})
			} else {
				e0[p] = clamp4(blue(v[0] + v[1], v[2] + v[3], v[4] + v[5], 255))
				e1[p] = clamp4(blue(v[0], v[2], v[4], 255))
			}
		case 10:
			e0[p] = {(v[0] * v[3]) >> 8, (v[1] * v[3]) >> 8, (v[2] * v[3]) >> 8, v[4]}
			e1[p] = {v[0], v[1], v[2], v[5]}
		case 12:
			if v[1] + v[3] + v[5] >= v[0] + v[2] + v[4] {
				e0[p], e1[p] = {v[0], v[2], v[4], v[6]}, {v[1], v[3], v[5], v[7]}
			} else {
				e0[p], e1[p] = clamp4(blue(v[1], v[3], v[5], v[7])), clamp4(blue(v[0], v[2], v[4], v[6]))
			}
		case 13:
			transfer(&v[1], &v[0])
			transfer(&v[3], &v[2])
			transfer(&v[5], &v[4])
			transfer(&v[7], &v[6])
			if v[1] + v[3] + v[5] >= 0 {
				e0[p] = clamp4({v[0], v[2], v[4], v[6]})
				e1[p] = clamp4({v[0] + v[1], v[2] + v[3], v[4] + v[5], v[6] + v[7]})
			} else {
				e0[p] = clamp4(blue(v[0] + v[1], v[2] + v[3], v[4] + v[5], v[6] + v[7]))
				e1[p] = clamp4(blue(v[0], v[2], v[4], v[6]))
			}
		case:
			// HDR endpoints: shown as errors, as an LDR decoder does.
			hdr[p] = true
		}
	}
	// Weights.
	grid: [64]Ise_Value
	wstream := Stream {
		b       = &b,
		start   = 127,
		length  = weight_bits,
		forward = false,
	}
	decode_ise(grid[:], weight_count, &wstream, weight_ise)
	weights: [64]u32
	if weight_ise.mode != .Bits {
		range_case := weight_ise.bits * 2 + (weight_ise.mode == .Quint ? 1 : 0)
		if range_case == 0 || range_case == 1 {
			MAP0 := [3]u32{0, 32, 63}
			MAP1 := [5]u32{0, 16, 32, 47, 63}
			for k in 0 ..< weight_count {
				weights[k] = range_case == 0 ? MAP0[min(grid[k].v, 2)] : MAP1[min(grid[k].v, 4)]
			}
		} else {
			CA := [5]u32{50, 28, 23, 13, 11}
			c := CA[clamp(range_case - 2, 0, 4)]
			for k in 0 ..< weight_count {
				m := grid[k].m
				a, bb, cc := bit(m, 0), bit(m, 1), bit(m, 2)
				A := a == 0 ? u32(0) : 0x7f
				B: u32
				switch range_case {
				case 4:
					B = bb << 6 | bb << 2 | bb
				case 5:
					B = bb << 6 | bb << 1
				case 6:
					B = cc << 6 | bb << 5 | cc << 1 | bb
				}
				weights[k] = (((grid[k].tq * c + B) ~ A) >> 2) | (A & 0x20)
			}
		}
	} else {
		for k in 0 ..< weight_count {
			weights[k] = replicate(grid[k].v, weight_ise.bits, 6)
		}
	}
	for k in 0 ..< weight_count {
		if weights[k] > 32 {
			weights[k] += 1
		}
	}
	ccs := dual ? int(astc_bits(&b, extra_start - 2, extra_start - 1)) : -1
	seed := partitions > 1 ? astc_bits(&b, 13, 22) : 0
	small := texels < 31
	scale_x := u32((1024 + bw / 2) / max(bw - 1, 1))
	scale_y := u32((1024 + bh / 2) / max(bh - 1, 1))
	for ty in 0 ..< bh {
		for tx in 0 ..< bw {
			texel := ty * bw + tx
			// The texel's weights from the grid, bilinearly.
			gx := (scale_x * u32(tx) * u32(gw - 1) + 32) >> 6
			gy := (scale_y * u32(ty) * u32(gh - 1) + 32) >> 6
			jx, jy := gx >> 4, gy >> 4
			fx, fy := gx & 15, gy & 15
			w11 := (fx * fy + 8) >> 4
			w10 := fy - w11
			w01 := fx - w11
			w00 := 16 - fx - fy + w11
			i00 := jy * u32(gw) + jx
			tw: [2]u32
			for plane in 0 ..< planes {
				get :: proc(weights: [64]u32, i: u32, planes, plane: int) -> u32 {
					return weights[(int(i) * planes + plane) & 0x3f]
				}
				p00 := get(weights, i00, planes, plane)
				p01 := get(weights, i00 + 1, planes, plane)
				p10 := get(weights, i00 + u32(gw), planes, plane)
				p11 := get(weights, i00 + u32(gw) + 1, planes, plane)
				tw[plane] = (p00 * w00 + p01 * w01 + p10 * w10 + p11 * w11 + 8) >> 4
			}
			part := partitions == 1 ? 0 : astc_partition(seed, u32(tx), u32(ty), partitions, small)
			if hdr[part] {
				out[texel * 4], out[texel * 4 + 1], out[texel * 4 + 2], out[texel * 4 + 3] = 255, 0, 255, 255
				continue
			}
			for c in 0 ..< 4 {
				c0 := u32(e0[part][c]) << 8 | u32(e0[part][c])
				c1 := u32(e1[part][c]) << 8 | u32(e1[part][c])
				w := tw[ccs == c ? 1 : 0]
				v := (c0 * (64 - w) + c1 * w + 32) / 64
				out[texel * 4 + c] = u8(v >> 8)
			}
		}
	}
}

@(private = "file")
astc_partition :: proc(seed_in, x_in, y_in: u32, partitions: int, small: bool) -> int {
	x := small ? x_in << 1 : x_in
	y := small ? y_in << 1 : y_in
	seed := seed_in + 1024 * u32(partitions - 1)
	p := seed
	p ~= p >> 15
	p -= p << 17
	p += p << 7
	p += p << 4
	p ~= p >> 5
	p += p << 16
	p ~= p >> 7
	p ~= p >> 3
	p ~= p << 6
	p ~= p >> 17
	rnum := p
	s: [13]u32
	s[1] = rnum & 0xf
	s[2] = (rnum >> 4) & 0xf
	s[3] = (rnum >> 8) & 0xf
	s[4] = (rnum >> 12) & 0xf
	s[5] = (rnum >> 16) & 0xf
	s[6] = (rnum >> 20) & 0xf
	s[7] = (rnum >> 24) & 0xf
	s[8] = (rnum >> 28) & 0xf
	s[9] = (rnum >> 18) & 0xf
	s[10] = (rnum >> 22) & 0xf
	s[11] = (rnum >> 26) & 0xf
	s[12] = ((rnum >> 30) | (rnum << 2)) & 0xf
	for k in 1 ..= 12 {
		s[k] = (s[k] * s[k]) & 0xff
	}
	sha: u32 = seed & 2 != 0 ? 4 : 5
	shb: u32 = partitions == 3 ? 6 : 5
	sh1 := seed & 1 != 0 ? sha : shb
	sh2 := seed & 1 != 0 ? shb : sha
	sh3 := seed & 0x10 != 0 ? sh1 : sh2
	for k in 1 ..= 8 {
		s[k] >>= k % 2 == 1 ? sh1 : sh2
	}
	for k in 9 ..= 12 {
		s[k] >>= sh3
	}
	a := int(0x3f & (s[1] * x + s[2] * y + (rnum >> 14)))
	b := int(0x3f & (s[3] * x + s[4] * y + (rnum >> 10)))
	c := partitions >= 3 ? int(0x3f & (s[5] * x + s[6] * y + (rnum >> 6))) : 0
	d := partitions >= 4 ? int(0x3f & (s[7] * x + s[8] * y + (rnum >> 2))) : 0
	switch {
	case a >= b && a >= c && a >= d:
		return 0
	case b >= c && b >= d:
		return 1
	case c >= d:
		return 2
	}
	return 3
}
