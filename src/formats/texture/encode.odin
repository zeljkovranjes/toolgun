package texture

import "../model"

// TGA writing, for textures an export cannot copy as they are: uncompressed,
// rows top-down, which s&box's texture compiler reads.

// An RGBA8 image as a 32-bit TGA.
encode_tga :: proc(img: model.Image, allocator := context.allocator) -> []byte {
	out := make([]byte, 18 + img.width * img.height * 4, allocator)
	header(out, img.width, img.height, 2, 32, 0x28)
	pixels := out[18:]
	for i in 0 ..< img.width * img.height {
		// TGA keeps blue, green, red, alpha.
		pixels[i * 4 + 0] = img.pixels[i * 4 + 2]
		pixels[i * 4 + 1] = img.pixels[i * 4 + 1]
		pixels[i * 4 + 2] = img.pixels[i * 4 + 0]
		pixels[i * 4 + 3] = img.pixels[i * 4 + 3]
	}
	return out
}

// An image's alpha as an 8-bit greyscale TGA, the translucency mask s&box's
// complex shader reads.
encode_alpha_tga :: proc(img: model.Image, allocator := context.allocator) -> []byte {
	out := make([]byte, 18 + img.width * img.height, allocator)
	header(out, img.width, img.height, 3, 8, 0x20)
	pixels := out[18:]
	for i in 0 ..< img.width * img.height {
		pixels[i] = img.pixels[i * 4 + 3]
	}
	return out
}

// Whether any pixel is less than opaque.
has_alpha :: proc(img: model.Image) -> bool {
	for i := 3; i < len(img.pixels); i += 4 {
		if img.pixels[i] < 255 {
			return true
		}
	}
	return false
}

// The image stretched to the nearest powers of two at or above its size,
// bilinearly; itself when it already is. s&box filters an alpha-tested
// texture of any other size into the error material.
power_of_two :: proc(img: model.Image, allocator := context.allocator) -> model.Image {
	width, height := next_power(img.width), next_power(img.height)
	if width == img.width && height == img.height {
		return img
	}
	out := model.Image {
		name   = img.name,
		width  = width,
		height = height,
		pixels = make([]u8, width * height * 4, allocator),
	}
	sx := f32(img.width) / f32(width)
	sy := f32(img.height) / f32(height)
	for y in 0 ..< height {
		fy := max((f32(y) + 0.5) * sy - 0.5, 0)
		y0 := min(int(fy), img.height - 1)
		y1 := min(y0 + 1, img.height - 1)
		ty := fy - f32(y0)
		for x in 0 ..< width {
			fx := max((f32(x) + 0.5) * sx - 0.5, 0)
			x0 := min(int(fx), img.width - 1)
			x1 := min(x0 + 1, img.width - 1)
			tx := fx - f32(x0)
			for c in 0 ..< 4 {
				a := f32(img.pixels[(y0 * img.width + x0) * 4 + c])
				b := f32(img.pixels[(y0 * img.width + x1) * 4 + c])
				d := f32(img.pixels[(y1 * img.width + x0) * 4 + c])
				e := f32(img.pixels[(y1 * img.width + x1) * 4 + c])
				top := a + (b - a) * tx
				bottom := d + (e - d) * tx
				out.pixels[(y * width + x) * 4 + c] = u8(clamp(top + (bottom - top) * ty + 0.5, 0, 255))
			}
		}
	}
	return out
}

@(private = "file")
next_power :: proc(n: int) -> int {
	p := 1
	for p < n {
		p <<= 1
	}
	return p
}

@(private = "file")
header :: proc(out: []byte, width, height: int, type, bits, descriptor: byte) {
	out[2] = type
	out[12] = byte(width)
	out[13] = byte(width >> 8)
	out[14] = byte(height)
	out[15] = byte(height >> 8)
	out[16] = bits
	out[17] = descriptor
}

// An RGBA8 image's red channel as an 8-bit greyscale TGA (a grey map).
encode_grey_tga :: proc(img: model.Image, allocator := context.allocator) -> []byte {
	out := make([]byte, 18 + img.width * img.height, allocator)
	header(out, img.width, img.height, 3, 8, 0x20)
	pixels := out[18:]
	for i in 0 ..< img.width * img.height {
		pixels[i] = img.pixels[i * 4]
	}
	return out
}

// An RGBA8 image without its alpha as a 24-bit TGA.
encode_rgb_tga :: proc(img: model.Image, allocator := context.allocator) -> []byte {
	out := make([]byte, 18 + img.width * img.height * 3, allocator)
	header(out, img.width, img.height, 2, 24, 0x20)
	pixels := out[18:]
	for i in 0 ..< img.width * img.height {
		pixels[i * 3 + 0] = img.pixels[i * 4 + 2]
		pixels[i * 3 + 1] = img.pixels[i * 4 + 1]
		pixels[i * 3 + 2] = img.pixels[i * 4 + 0]
	}
	return out
}

// The size a PNG, JPEG, TGA or BMP file says it is, from its first bytes.
image_size :: proc(data: []byte) -> (width, height: int, ok: bool) {
	be16 :: proc(b: []byte) -> int {return int(b[0]) << 8 | int(b[1])}
	be32 :: proc(b: []byte) -> int {return int(b[0]) << 24 | int(b[1]) << 16 | int(b[2]) << 8 | int(b[3])}
	le16 :: proc(b: []byte) -> int {return int(b[0]) | int(b[1]) << 8}
	le32 :: proc(b: []byte) -> int {return int(b[0]) | int(b[1]) << 8 | int(b[2]) << 16 | int(b[3]) << 24}
	switch {
	case len(data) >= 24 && string(data[1:4]) == "PNG":
		return be32(data[16:]), be32(data[20:]), true
	case len(data) >= 4 && data[0] == 0xFF && data[1] == 0xD8:
		i := 2
		for i + 9 < len(data) {
			if data[i] != 0xFF {
				i += 1
				continue
			}
			marker := data[i + 1]
			if marker == 0xD8 || marker == 0x01 || marker >= 0xD0 && marker <= 0xD7 || marker == 0xFF {
				i += marker == 0xFF ? 1 : 2
				continue
			}
			length := be16(data[i + 2:])
			if marker >= 0xC0 && marker <= 0xCF && marker != 0xC4 && marker != 0xC8 && marker != 0xCC {
				return be16(data[i + 7:]), be16(data[i + 5:]), true
			}
			i += 2 + length
		}
	case len(data) >= 26 && string(data[:2]) == "BM":
		return le32(data[18:]), abs(le32(data[22:])), true
	case len(data) >= 18 && (data[2] == 2 || data[2] == 3 || data[2] == 10 || data[2] == 11) && data[1] == 0:
		return le16(data[12:]), le16(data[14:]), true
	}
	return 0, 0, false
}
