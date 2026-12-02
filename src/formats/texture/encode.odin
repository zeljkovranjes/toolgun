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
