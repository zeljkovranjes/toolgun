// Texture images (PNG, JPEG, TGA, BMP, WebP) decoded to RGBA8 for a preview,
// shrunk so the longer side is at most a limit: a preview needs no 4K skin.
package texture

import "core:image"
import _ "core:image/bmp"
import _ "core:image/jpeg"
import _ "core:image/png"
import _ "core:image/tga"

import "../model"

// The longest side a preview texture keeps.
PREVIEW_SIZE :: 1024

decode :: proc(data: []byte, name: string, limit := PREVIEW_SIZE, allocator := context.allocator) -> (result: model.Image, ok: bool) {
	pixels: []u8
	img_width, img_height, channels, depth: int
	if is_webp(data) {
		pixels, img_width, img_height = decode_webp(data, context.temp_allocator) or_return
		channels, depth = 4, 8
	} else {
		img, err := image.load_from_bytes(data, {.alpha_add_if_missing}, context.temp_allocator)
		if err != nil {
			// The reader refuses a picture for a remark in the wrong place:
			// Blender puts one behind the pixels.
			if bare := png_pixels_only(data); bare != nil {
				img, err = image.load_from_bytes(bare, {.alpha_add_if_missing}, context.temp_allocator)
			}
		}
		if err != nil || img == nil || img.width <= 0 || img.height <= 0 {
			return {}, false
		}
		// Every channel as 8 bits: 16-bit images keep their high byte.
		pixels, img_width, img_height, channels, depth = img.pixels[:], img.width, img.height, img.channels, img.depth
	}
	step := 1
	for max(img_width, img_height) / step > limit {
		step *= 2
	}
	width, height := img_width / step, img_height / step
	out := make([]u8, width * height * 4, allocator)
	sample :: #force_inline proc(pixels: []u8, depth, channels, width, x, y, c: int) -> u32 {
		i := (y * width + x) * channels + c
		if depth == 16 {
			return u32(pixels[i * 2 + 1])
		}
		return u32(pixels[i])
	}
	for y in 0 ..< height {
		for x in 0 ..< width {
			// A box filter over the step x step pixels this one stands for.
			sum: [4]u32
			for dy in 0 ..< step {
				for dx in 0 ..< step {
					sx, sy := x * step + dx, y * step + dy
					switch channels {
					case 1, 2:
						g := sample(pixels, depth, channels, img_width, sx, sy, 0)
						sum += {g, g, g, channels == 2 ? sample(pixels, depth, channels, img_width, sx, sy, 1) : 255}
					case:
						for c in 0 ..< 3 {
							sum[c] += sample(pixels, depth, channels, img_width, sx, sy, c)
						}
						sum[3] += channels >= 4 ? sample(pixels, depth, channels, img_width, sx, sy, 3) : 255
					}
				}
			}
			area := u32(step * step)
			o := (y * width + x) * 4
			for c in 0 ..< 4 {
				out[o + c] = u8(sum[c] / area)
			}
		}
	}
	return {name = name, width = width, height = height, pixels = out}, true
}

// An opaque white image, for a material whose only texture is its alpha.
white :: proc(width, height: int, allocator := context.allocator) -> model.Image {
	pixels := make([]u8, width * height * 4, allocator)
	for &p in pixels {
		p = 255
	}
	return {name = "white", width = width, height = height, pixels = pixels}
}

// Sets an image's alpha to another image's brightness (an s&box translucency
// map), sampled at the same place when their sizes differ.
apply_alpha :: proc(color: model.Image, alpha: model.Image) {
	if alpha.width <= 0 || alpha.height <= 0 {
		return
	}
	for y in 0 ..< color.height {
		ay := y * alpha.height / color.height
		for x in 0 ..< color.width {
			ax := x * alpha.width / color.width
			a := alpha.pixels[(ay * alpha.width + ax) * 4:][:3]
			// Rec. 709 weights in 8-bit fixed point.
			color.pixels[(y * color.width + x) * 4 + 3] = u8((54 * u32(a[0]) + 183 * u32(a[1]) + 19 * u32(a[2])) >> 8)
		}
	}
}

// How an image's alpha should be drawn when its file does not say: opaque
// when every pixel is, cut out when nearly all see-through pixels are fully
// see-through (hair cards, lashes, leaves), blended when many are partly so.
// An alpha that is partly see-through over most of the image is a mask for
// something else (gloss, emission) packed into the colour texture: opaque.
alpha_mode :: proc(image: model.Image) -> model.Alpha_Mode {
	clear, partial := 0, 0
	for i := 3; i < len(image.pixels); i += 4 {
		switch image.pixels[i] {
		case 0 ..< 16:
			clear += 1
		case 16 ..< 240:
			partial += 1
		}
	}
	switch {
	case clear + partial == 0, partial * 2 > len(image.pixels) / 4:
		return .Opaque
	case partial * 3 > clear + partial:
		return .Blend
	}
	return .Mask
}
