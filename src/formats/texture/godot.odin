package texture

import "core:encoding/endian"
import "core:math"

import "../model"

// Godot's imported textures: .ctex (Godot 4's CompressedTexture2D, "GST2")
// and .stex (Godot 3's StreamTexture, "GDST"). Each holds its first level
// as a PNG or WebP, or as raw Image data in one of Godot's formats, VRAM
// compressed (S3TC, RGTC, BPTC, ETC, ETC2, ASTC) or not. Normal maps stored
// as two channels (RGTC, or RG in BC3 or ETC2's red and alpha) get their
// third channel back.

is_godot_texture :: proc(data: []byte) -> bool {
	return len(data) >= 4 && (string(data[:4]) == "GST2" || string(data[:4]) == "GDST")
}

// A Godot texture's image at full size.
decode_godot :: proc(data: []byte, allocator := context.allocator) -> (img: model.Image, ok: bool) {
	if len(data) < 20 || string(data[:4]) == "GST2" && len(data) < 52 {
		return {}, false
	}
	if string(data[:4]) == "GST2" {
		// Header: version, width, height, data format flags, mipmap limit
		// and three reserved words; then the image block.
		at := 36
		data_format := endian.unchecked_get_u32le(data[at:])
		w := int(endian.unchecked_get_u16le(data[at + 4:]))
		h := int(endian.unchecked_get_u16le(data[at + 6:]))
		format := int(endian.unchecked_get_u32le(data[at + 12:]))
		at += 16
		switch data_format {
		case 1, 2:
			if at + 4 > len(data) {
				return {}, false
			}
			size := int(endian.unchecked_get_u32le(data[at:]))
			at += 4
			if size <= 0 || at + size > len(data) {
				return {}, false
			}
			img, ok = decode(data[at:][:size], "", max(int), allocator)
			if ok {
				// PNG can't hold the RG normal formats; WebP keeps what
				// was encoded.
				godot_swizzle(&img, format)
			}
			return
		case 0:
			return godot_raw(data[at:], w, h, format, 4, allocator)
		}
		// Basis Universal.
		return {}, false
	}
	// GDST: width, custom width, height, custom height, flags, data format.
	w := int(endian.unchecked_get_u16le(data[4:]))
	h := int(endian.unchecked_get_u16le(data[8:]))
	df := endian.unchecked_get_u32le(data[16:])
	at := 20
	PNG :: 1 << 20
	WEBP :: 1 << 21
	if df & (PNG | WEBP) != 0 {
		if at + 8 > len(data) {
			return {}, false
		}
		size := int(endian.unchecked_get_u32le(data[at + 4:]))
		at += 8
		if size <= 0 || at + size > len(data) {
			return {}, false
		}
		return decode(data[at:][:size], "", max(int), allocator)
	}
	return godot_raw(data[at:], w, h, int(df & ((1 << 20) - 1)), 3, allocator)
}

// Image data in Godot's format (its numbering in major 3 or 4).
@(private = "file")
godot_raw :: proc(data: []byte, w, h: int, format: int, major: int, allocator := context.allocator) -> (img: model.Image, ok: bool) {
	if w <= 0 || h <= 0 {
		return {}, false
	}
	f := format
	if major == 3 {
		// 3.x numbering: RGBA5551 where 4.x has RGB565, and four PVRTC
		// formats before ETC.
		switch {
		case f >= 25 && f <= 28:
			return {}, false
		case f >= 29:
			f -= 4
		}
	}
	img = {width = w, height = h}
	n := w * h
	pixels := make([]u8, n * 4, allocator)
	img.pixels = pixels
	raw :: proc(data: []byte, need: int) -> bool {return len(data) >= need}
	block :: proc(fmt: Block_Format, data: []byte, w, h: int, pixels: []u8, bw := 4, bh := 4) -> bool {
		decoded, ok := decode_blocks(fmt, data, w, h, bw, bh, context.temp_allocator)
		if ok {
			copy(pixels, decoded)
		}
		return ok
	}
	switch f {
	case 0, 2:
		// L8, R8.
		if !raw(data, n) {
			return {}, false
		}
		for k in 0 ..< n {
			v := data[k]
			pixels[k * 4], pixels[k * 4 + 1], pixels[k * 4 + 2], pixels[k * 4 + 3] = v, v, v, 255
		}
	case 1:
		// LA8.
		if !raw(data, n * 2) {
			return {}, false
		}
		for k in 0 ..< n {
			v := data[k * 2]
			pixels[k * 4], pixels[k * 4 + 1], pixels[k * 4 + 2], pixels[k * 4 + 3] = v, v, v, data[k * 2 + 1]
		}
	case 3:
		// RG8.
		if !raw(data, n * 2) {
			return {}, false
		}
		for k in 0 ..< n {
			pixels[k * 4], pixels[k * 4 + 1], pixels[k * 4 + 2], pixels[k * 4 + 3] = data[k * 2], data[k * 2 + 1], 0, 255
		}
	case 4:
		if !raw(data, n * 3) {
			return {}, false
		}
		for k in 0 ..< n {
			pixels[k * 4], pixels[k * 4 + 1], pixels[k * 4 + 2], pixels[k * 4 + 3] = data[k * 3], data[k * 3 + 1], data[k * 3 + 2], 255
		}
	case 5:
		if !raw(data, n * 4) {
			return {}, false
		}
		copy(pixels, data[:n * 4])
	case 6:
		// RGBA4444.
		if !raw(data, n * 2) {
			return {}, false
		}
		for k in 0 ..< n {
			v := endian.unchecked_get_u16le(data[k * 2:])
			pixels[k * 4] = u8((v >> 12) & 15) * 17
			pixels[k * 4 + 1] = u8((v >> 8) & 15) * 17
			pixels[k * 4 + 2] = u8((v >> 4) & 15) * 17
			pixels[k * 4 + 3] = u8(v & 15) * 17
		}
	case 7:
		if !raw(data, n * 2) {
			return {}, false
		}
		for k in 0 ..< n {
			v := u32(endian.unchecked_get_u16le(data[k * 2:]))
			if major == 3 {
				// RGBA5551.
				pixels[k * 4] = u8(((v >> 11) & 31) * 255 / 31)
				pixels[k * 4 + 1] = u8(((v >> 6) & 31) * 255 / 31)
				pixels[k * 4 + 2] = u8(((v >> 1) & 31) * 255 / 31)
				pixels[k * 4 + 3] = v & 1 != 0 ? 255 : 0
			} else {
				// RGB565.
				pixels[k * 4] = u8(((v >> 11) & 31) * 255 / 31)
				pixels[k * 4 + 1] = u8(((v >> 5) & 63) * 255 / 63)
				pixels[k * 4 + 2] = u8((v & 31) * 255 / 31)
				pixels[k * 4 + 3] = 255
			}
		}
	case 8, 9, 10, 11, 12, 13, 14, 15:
		// Float and half float, clamped to 0..1 and taken to 8 bits.
		channels := (f - 8) % 4 + 1
		half := f >= 12
		size := half ? 2 : 4
		if !raw(data, n * channels * size) {
			return {}, false
		}
		for k in 0 ..< n {
			c: [4]f32 = {0, 0, 0, 1}
			for ch in 0 ..< channels {
				at := (k * channels + ch) * size
				c[ch] = half ? f32(transmute(f16)endian.unchecked_get_u16le(data[at:])) : transmute(f32)endian.unchecked_get_u32le(data[at:])
			}
			if channels == 1 {
				c[1], c[2] = c[0], c[0]
			}
			for ch in 0 ..< 4 {
				v := ch < 3 ? linear_to_srgb(c[ch]) : c[ch]
				pixels[k * 4 + ch] = u8(clamp(v, 0, 1) * 255 + 0.5)
			}
		}
	case 17:
		ok = block(.BC1, data, w, h, pixels)
	case 18:
		ok = block(.BC2, data, w, h, pixels)
	case 19, 34:
		ok = block(.BC3, data, w, h, pixels)
	case 20:
		ok = block(.BC4, data, w, h, pixels)
	case 21:
		ok = block(.BC5, data, w, h, pixels)
	case 22:
		ok = block(.BC7, data, w, h, pixels)
	case 25:
		ok = block(.ETC1, data, w, h, pixels)
	case 26, 27:
		ok = block(.EAC_R11, data, w, h, pixels)
	case 28, 29:
		ok = block(.EAC_RG11, data, w, h, pixels)
	case 30:
		ok = block(.ETC2_RGB, data, w, h, pixels)
	case 31, 33:
		ok = block(.ETC2_RGBA, data, w, h, pixels)
	case 32:
		ok = block(.ETC2_RGB_A1, data, w, h, pixels)
	case 35, 36:
		ok = block(.ASTC, data, w, h, pixels, 4, 4)
	case 37, 38:
		ok = block(.ASTC, data, w, h, pixels, 8, 8)
	case 47, 48:
		ok = block(.ASTC, data, w, h, pixels, 6, 6)
	case:
		return {}, false
	}
	if f >= 17 && !ok {
		return {}, false
	}
	godot_swizzle(&img, f)
	return img, true
}

// Two-channel normal maps back to three: RGTC_RG (x, y), and the RA-as-RG
// formats (x in red, y in alpha).
@(private = "file")
godot_swizzle :: proc(img: ^model.Image, format: int) {
	p := img.pixels
	switch format {
	case 21, 28:
		for k := 0; k + 3 < len(p); k += 4 {
			p[k + 2] = normal_z(p[k], p[k + 1])
		}
	case 33, 34:
		for k := 0; k + 3 < len(p); k += 4 {
			p[k + 1] = p[k + 3]
			p[k + 3] = 255
			p[k + 2] = normal_z(p[k], p[k + 1])
		}
	}
}

@(private = "file")
normal_z :: proc(r, g: u8) -> u8 {
	x := f32(r) / 127.5 - 1
	y := f32(g) / 127.5 - 1
	z := math.sqrt(max(0, 1 - x * x - y * y))
	return u8(clamp(z * 127.5 + 127.5, 0, 255))
}

@(private = "file")
linear_to_srgb :: proc(v: f32) -> f32 {
	if v <= 0.0031308 {
		return v * 12.92
	}
	return 1.055 * math.pow(v, 1 / 2.4) - 0.055
}
