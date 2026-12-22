package texture

import "core:encoding/endian"

import "../model"

// Source 1's VTF 7.x, first frame of the full-size 2D image. Mips are
// stored smallest first, with every animation frame at each level.
decode_vtf :: proc(data: []byte, allocator := context.allocator) -> (img: model.Image, ok: bool) {
	if len(data) < 64 || string(data[:4]) != "VTF\x00" || endian.unchecked_get_u32le(data[4:]) != 7 {
		return {}, false
	}
	minor := endian.unchecked_get_u32le(data[8:])
	header := int(endian.unchecked_get_u32le(data[12:]))
	w := int(endian.unchecked_get_u16le(data[16:]))
	h := int(endian.unchecked_get_u16le(data[18:]))
	flags := endian.unchecked_get_u32le(data[20:])
	frames := int(endian.unchecked_get_u16le(data[24:]))
	format := endian.unchecked_get_u32le(data[52:])
	levels := int(data[56])
	if minor > 5 || header < 64 || header > len(data) || w == 0 || h == 0 || max(w, h) > 8192 ||
	   frames == 0 || levels == 0 || levels > 14 || max(w, h) >> uint(levels - 1) == 0 || flags & 0x4000 != 0 {
		return {}, false
	}
	if minor >= 2 && (header < 65 || endian.unchecked_get_u16le(data[63:]) > 1) {
		return {}, false
	}
	at := header
	if minor >= 3 {
		// The image resource's offset is absolute. Other resources (e.g.
		// the thumbnail and CRC) need not precede the image on disk.
		if header < 80 {
			return {}, false
		}
		count := int(endian.unchecked_get_u32le(data[68:]))
		if count > (header - 80) / 8 {
			return {}, false
		}
		at = 0
		for i in 0 ..< count {
			entry := data[80 + i * 8:]
			if endian.unchecked_get_u32le(entry) == 0x30 {
				at = int(endian.unchecked_get_u32le(entry[4:]))
				break
			}
		}
		if at < header {
			return {}, false
		}
	} else if data[61] != 0 || data[62] != 0 {
		if data[61] == 0 || data[62] == 0 || endian.unchecked_get_u32le(data[57:]) != 13 {
			return {}, false
		}
		at += blocks_size(.BC1, int(data[61]), int(data[62]))
	}

	block: Block_Format
	stride := 0
	switch format {
	case 13, 20: block = .BC1 // DXT1, DXT1 with one-bit alpha
	case 14:     block = .BC2 // DXT3
	case 15:     block = .BC3 // DXT5
	case 0, 1, 11, 12, 16: stride = 4
	case 2, 3, 9, 10:      stride = 3
	case 4, 6, 17, 18, 19, 21: stride = 2
	case 5, 8: stride = 1
	case: return {}, false
	}
	for level := levels - 1; level >= 0; level -= 1 {
		mw, mh := max(1, w >> uint(level)), max(1, h >> uint(level))
		size := stride == 0 ? blocks_size(block, mw, mh) : mw * mh * stride
		if at > len(data) || size > (len(data) - at) / frames {
			return {}, false
		}
		if level > 0 {
			at += size * frames
		}
	}
	img = {width = w, height = h}
	if stride == 0 {
		img.pixels, ok = decode_blocks(block, data[at:], w, h, allocator = allocator)
		return
	}
	img.pixels = make([]u8, w * h * 4, allocator)
	if format == 0 { // RGBA8888
		copy(img.pixels, data[at:])
		return img, true
	}
	for i in 0 ..< w * h {
		s, p := data[at + i * stride:], img.pixels[i * 4:]
		switch format {
		case 1:  p[0], p[1], p[2], p[3] = s[3], s[2], s[1], s[0] // ABGR
		case 11: p[0], p[1], p[2], p[3] = s[1], s[2], s[3], s[0] // ARGB
		case 12: p[0], p[1], p[2], p[3] = s[2], s[1], s[0], s[3] // BGRA
		case 2, 3, 9, 10, 16: // RGB, BGR, blue-screen variants and BGRX
			p[0], p[1], p[2], p[3] = s[0], s[1], s[2], 255
			if format != 2 && format != 9 {
				p[0], p[2] = p[2], p[0]
			}
			if (format == 9 || format == 10) && p[0] == 0 && p[1] == 0 && p[2] == 255 {
				p[2], p[3] = 0, 0
			}
		case 5, 6: // I8, IA88
			p[0], p[1], p[2], p[3] = s[0], s[0], s[0], format == 6 ? s[1] : 255
		case 8: p[0], p[1], p[2], p[3] = 255, 255, 255, s[0] // A8
		case 4, 17, 18, 19, 21:
			v := endian.unchecked_get_u16le(s)
			p[2], p[3] = u8((v & 31) * 255 / 31), 255
			switch format {
			case 4, 17: // RGB565, BGR565
				p[0], p[1] = u8((v >> 11) * 255 / 31), u8(((v >> 5) & 63) * 255 / 63)
				if format == 4 {
					p[0], p[2] = p[2], p[0]
				}
			case 18, 21: // BGRX5551, BGRA5551
				p[0], p[1] = u8(((v >> 10) & 31) * 255 / 31), u8(((v >> 5) & 31) * 255 / 31)
				if format == 21 && v & 0x8000 == 0 {
					p[3] = 0
				}
			case 19: // BGRA4444
				p[0], p[1], p[2], p[3] = (s[1] & 15) * 17, (s[0] >> 4) * 17, (s[0] & 15) * 17, (s[1] >> 4) * 17
			}
		}
	}
	return img, true
}
