package material

import "core:math"

import "../../formats/model"

Image :: model.Image

@(private)
SRGB_TO_LINEAR: [256]f32

@(private)
LINEAR_TO_SRGB: [4097]u8

@(private)
tables_ready: bool

// Fills the sRGB tables; call once before using the pixel procedures from
// several threads.
init_tables :: proc() {
	if tables_ready {
		return
	}
	for i in 0 ..< 256 {
		SRGB_TO_LINEAR[i] = srgb_to_linear(f32(i) / 255)
	}
	for i in 0 ..< len(LINEAR_TO_SRGB) {
		LINEAR_TO_SRGB[i] = u8(math.round(linear_to_srgb(f32(i) / 4096) * 255))
	}
	tables_ready = true
}

@(private)
to_srgb_byte :: #force_inline proc(v: f32) -> u8 {
	return LINEAR_TO_SRGB[int(clamp(v, 0, 1) * 4096 + 0.5)]
}

@(private)
to_byte :: #force_inline proc(v: f32) -> u8 {
	return u8(clamp(v * 255 + 0.5, 0, 255))
}

new_image :: proc(width, height: int, allocator := context.allocator) -> Image {
	return {width = width, height = height, pixels = make([]u8, width * height * 4, allocator)}
}

// The size an image is written at: its own, or shrunk so the longer side is
// at most limit (0: no limit), keeping its aspect.
fitted_size :: proc(width, height, limit: int) -> (w, h: int) {
	if limit <= 0 || max(width, height) <= limit {
		return width, height
	}
	if width >= height {
		return limit, max(1, int(math.round(f64(height) * f64(limit) / f64(width))))
	}
	return max(1, int(math.round(f64(width) * f64(limit) / f64(height)))), limit
}

// One sample of a map, 0..1: its channel (raw, linear data), remapped and
// inverted as the map says.
@(private)
map_value :: #force_inline proc(m: Map, p: []u8) -> f32 {
	v: f32
	switch m.channel {
	case .R, .RGB:
		v = f32(p[0])
	case .G:
		v = f32(p[1])
	case .B:
		v = f32(p[2])
	case .A:
		v = f32(p[3])
	case .Luma:
		v = 0.2126 * f32(p[0]) + 0.7152 * f32(p[1]) + 0.0722 * f32(p[2])
	}
	v = m.low + (m.high - m.low) * v / 255
	return m.invert ? 1 - v : v
}

// The pixel of img standing for (x, y) of a width x height grid (nearest).
@(private)
at :: #force_inline proc(img: Image, x, y, width, height: int) -> []u8 {
	if img.width == width && img.height == height {
		return img.pixels[(y * width + x) * 4:][:4]
	}
	sx := min(img.width - 1, x * img.width / width)
	sy := min(img.height - 1, y * img.height / height)
	return img.pixels[(sy * img.width + sx) * 4:][:4]
}

// The size a texture made of several images is built at: the largest.
build_size :: proc(images: ..Image) -> (w, h: int) {
	for img in images {
		if img.width * img.height > w * h {
			w, h = img.width, img.height
		}
	}
	return max(w, 1), max(h, 1)
}

// ---- the textures s&box reads ------------------------------------------------------------------

// The colour map (sRGB) times the factor (linear), alpha the opacity map's
// times the factor's alpha when alpha is kept; opaque otherwise.
@(optimization_mode = "favor_size")
make_color :: proc(color: Image, color_map: Map, factor: [4]f32, opacity: Image, opacity_map: Map, keep_alpha: bool, allocator := context.allocator) -> Image {
	w, h := build_size(color, opacity)
	out := new_image(w, h, allocator)
	tint := factor.rgb != {1, 1, 1}
	for y in 0 ..< h {
		for x in 0 ..< w {
			o := out.pixels[(y * w + x) * 4:][:4]
			if color.pixels != nil {
				p := at(color, x, y, w, h)
				if tint {
					o[0] = to_srgb_byte(SRGB_TO_LINEAR[p[0]] * factor.r)
					o[1] = to_srgb_byte(SRGB_TO_LINEAR[p[1]] * factor.g)
					o[2] = to_srgb_byte(SRGB_TO_LINEAR[p[2]] * factor.b)
				} else {
					o[0], o[1], o[2] = p[0], p[1], p[2]
				}
			} else {
				o[0], o[1], o[2] = to_srgb_byte(factor.r), to_srgb_byte(factor.g), to_srgb_byte(factor.b)
			}
			a: f32 = 1
			if keep_alpha {
				a = factor.a
				if opacity.pixels != nil {
					a *= map_value(opacity_map, at(opacity, x, y, w, h))
				}
			}
			o[3] = to_byte(a)
		}
	}
	return out
}

// A grey map from one channel, remapped, times factor; for occlusion,
// strength fades it towards white.
@(optimization_mode = "favor_size")
make_grey :: proc(src: Image, m: Map, factor: f32, occlusion_strength: f32 = 1, allocator := context.allocator) -> Image {
	w, h := build_size(src)
	out := new_image(w, h, allocator)
	for i in 0 ..< w * h {
		v := map_value(m, src.pixels[i * 4:][:4]) * factor
		if occlusion_strength != 1 {
			v = 1 + occlusion_strength * (v - 1)
		}
		b := to_byte(v)
		o := out.pixels[i * 4:][:4]
		o[0], o[1], o[2], o[3] = b, b, b, 255
	}
	return out
}

// Roughness, metalness and occlusion packed in R, G and B (a decal's RMA).
@(optimization_mode = "favor_size")
make_rma :: proc(rough: Image, rough_map: Map, rough_factor: f32, metal: Image, metal_map: Map, metal_factor: f32, ao: Image, ao_map: Map, ao_strength: f32, allocator := context.allocator) -> Image {
	w, h := build_size(rough, metal, ao)
	out := new_image(w, h, allocator)
	for y in 0 ..< h {
		for x in 0 ..< w {
			o := out.pixels[(y * w + x) * 4:][:4]
			r := rough_factor
			if rough.pixels != nil {
				r *= map_value(rough_map, at(rough, x, y, w, h))
			}
			m := metal_factor
			if metal.pixels != nil {
				m *= map_value(metal_map, at(metal, x, y, w, h))
			}
			a: f32 = 1
			if ao.pixels != nil {
				a = 1 + ao_strength * (map_value(ao_map, at(ao, x, y, w, h)) - 1)
			}
			o[0], o[1], o[2], o[3] = to_byte(r), to_byte(m), to_byte(a), 255
		}
	}
	return out
}

// A normal map for s&box: green flipped when the source points the other
// way, its strength baked in (scale), renormalised. A grey bump map is
// turned into normals first (Sobel, green up).
@(optimization_mode = "favor_size")
make_normal :: proc(src: Image, flip_y: bool, scale: f32, bump: bool, allocator := context.allocator) -> Image {
	if bump {
		return bump_to_normal(src, 2 * scale, allocator)
	}
	out := new_image(src.width, src.height, allocator)
	for i in 0 ..< src.width * src.height {
		p := src.pixels[i * 4:][:4]
		n := [3]f32{f32(p[0]) / 127.5 - 1, f32(p[1]) / 127.5 - 1, f32(p[2]) / 127.5 - 1}
		if flip_y {
			n.y = -n.y
		}
		if scale != 1 {
			n.xy *= scale
		}
		// Maps that store only X and Y (BC5-style, blue empty) rebuild Z.
		if p[2] == 0 || n.z < 0 {
			n.z = math.sqrt(max(0, 1 - n.x * n.x - n.y * n.y))
		}
		length := math.sqrt(n.x * n.x + n.y * n.y + n.z * n.z)
		if length > 1e-6 {
			n /= length
		} else {
			n = {0, 0, 1}
		}
		o := out.pixels[i * 4:][:4]
		o[0], o[1], o[2], o[3] = to_byte(n.x * 0.5 + 0.5), to_byte(n.y * 0.5 + 0.5), to_byte(n.z * 0.5 + 0.5), 255
	}
	return out
}

// A height (bump) map's slopes as an OpenGL normal map; strength scales
// the slope of one full grey step per pixel. Edges wrap: textures tile.
@(optimization_mode = "favor_size")
bump_to_normal :: proc(src: Image, strength: f32, allocator := context.allocator) -> Image {
	w, h := src.width, src.height
	out := new_image(w, h, allocator)
	height :: #force_inline proc(src: Image, x, y: int) -> f32 {
		xx := (x + src.width) % src.width
		yy := (y + src.height) % src.height
		p := src.pixels[(yy * src.width + xx) * 4:]
		return (0.2126 * f32(p[0]) + 0.7152 * f32(p[1]) + 0.0722 * f32(p[2])) / 255
	}
	for y in 0 ..< h {
		for x in 0 ..< w {
			dx := (height(src, x + 1, y - 1) + 2 * height(src, x + 1, y) + height(src, x + 1, y + 1)) - (height(src, x - 1, y - 1) + 2 * height(src, x - 1, y) + height(src, x - 1, y + 1))
			dy := (height(src, x - 1, y + 1) + 2 * height(src, x, y + 1) + height(src, x + 1, y + 1)) - (height(src, x - 1, y - 1) + 2 * height(src, x, y - 1) + height(src, x + 1, y - 1))
			n := [3]f32{-dx * strength, dy * strength, 1}
			n /= math.sqrt(n.x * n.x + n.y * n.y + 1)
			o := out.pixels[(y * w + x) * 4:][:4]
			o[0], o[1], o[2], o[3] = to_byte(n.x * 0.5 + 0.5), to_byte(n.y * 0.5 + 0.5), to_byte(n.z * 0.5 + 0.5), 255
		}
	}
	return out
}

// Specular-glossiness baked to metal-roughness: the base colour (sRGB) and
// metalness, per pixel (the KHR_materials_pbrSpecularGlossiness conversion).
@(optimization_mode = "favor_size")
make_spec_gloss :: proc(diffuse: Image, specular: Image, m: Material, allocator := context.allocator) -> (color, metal: Image) {
	w, h := build_size(diffuse, specular)
	color = new_image(w, h, allocator)
	metal = new_image(w, h, allocator)
	source := model.Spec_Gloss_Material {
		diffuse_factor    = m.color_factor,
		specular_factor   = m.specular_factor,
		glossiness_factor = 1,
	}
	for y in 0 ..< h {
		for x in 0 ..< w {
			d: [4]f32 = 1
			if diffuse.pixels != nil {
				p := at(diffuse, x, y, w, h)
				d = {SRGB_TO_LINEAR[p[0]], SRGB_TO_LINEAR[p[1]], SRGB_TO_LINEAR[p[2]], f32(p[3]) / 255}
			}
			s: [4]f32 = 1
			if specular.pixels != nil {
				p := at(specular, x, y, w, h)
				s = {SRGB_TO_LINEAR[p[0]], SRGB_TO_LINEAR[p[1]], SRGB_TO_LINEAR[p[2]], f32(p[3]) / 255}
			}
			rgb, opacity, metallic, _ := model.spec_gloss_evaluate(source, d, s)
			i := (y * w + x) * 4
			color.pixels[i], color.pixels[i + 1], color.pixels[i + 2], color.pixels[i + 3] = to_srgb_byte(rgb.x), to_srgb_byte(rgb.y), to_srgb_byte(rgb.z), to_byte(opacity)
			b := to_byte(metallic)
			metal.pixels[i], metal.pixels[i + 1], metal.pixels[i + 2], metal.pixels[i + 3] = b, b, b, 255
		}
	}
	return
}

// Unity's gamma-space emission baked to linear (gamma_emission): per pixel
// the emission map (sRGB, white without one) times emission (gamma) over the
// colour map (sRGB, white without one) times color_factor (linear), as
// sRGB over scale.
@(optimization_mode = "favor_size")
make_gamma_emission :: proc(emissive: Image, color: Image, color_factor: [3]f32, emission: [3]f32, scale: f32, allocator := context.allocator) -> Image {
	w, h := build_size(emissive, color)
	out := new_image(w, h, allocator)
	for y in 0 ..< h {
		for x in 0 ..< w {
			albedo := color_factor
			if color.pixels != nil {
				p := at(color, x, y, w, h)
				albedo *= {SRGB_TO_LINEAR[p[0]], SRGB_TO_LINEAR[p[1]], SRGB_TO_LINEAR[p[2]]}
			}
			e := emission
			if emissive.pixels != nil {
				p := at(emissive, x, y, w, h)
				e *= {f32(p[0]), f32(p[1]), f32(p[2])} / 255
			}
			v := gamma_emission({linear_to_srgb(albedo.r), linear_to_srgb(albedo.g), linear_to_srgb(albedo.b)}, e) / scale
			o := out.pixels[(y * w + x) * 4:][:4]
			o[0], o[1], o[2], o[3] = to_srgb_byte(v.r), to_srgb_byte(v.g), to_srgb_byte(v.b), 255
		}
	}
	return out
}

// ---- measuring ---------------------------------------------------------------------------------

// Whether an image is grey (R, G and B equal within a little), sampled.
is_grey :: proc(img: Image) -> bool {
	n := img.width * img.height
	if n == 0 {
		return false
	}
	step := max(1, n / 65536)
	for i := 0; i < n; i += step {
		p := img.pixels[i * 4:]
		if abs(int(p[0]) - int(p[1])) > 3 || abs(int(p[1]) - int(p[2])) > 3 {
			return false
		}
	}
	return true
}

// Whether any pixel's alpha is under opaque.
has_alpha :: proc(img: Image) -> bool {
	for i := 3; i < len(img.pixels); i += 4 {
		if img.pixels[i] < 250 {
			return true
		}
	}
	return false
}

// Which way a normal map's green points, measured: the surface a normal
// map describes has no curl, so where X changes down the rows Y changes
// across the columns by the same amount, with the sign OpenGL and DirectX
// disagree on. confidence is the correlation's size, 0 to 1 (under about
// 0.1 says little: flat or noisy maps).
@(optimization_mode = "favor_size")
detect_normal_convention :: proc(img: Image) -> (convention: Normal_Convention, confidence: f32) {
	w, h := img.width, img.height
	if w < 8 || h < 8 {
		return .Unknown, 0
	}
	step := max(1, int(math.sqrt(f64(w * h) / 1_000_000)))
	sab, saa, sbb: f64
	value :: #force_inline proc(img: Image, x, y, c: int) -> f64 {
		xx := (x + img.width) % img.width
		yy := (y + img.height) % img.height
		return f64(img.pixels[(yy * img.width + xx) * 4 + c]) / 127.5 - 1
	}
	for y := 0; y < h; y += step {
		for x := 0; x < w; x += step {
			// d(nx)/d(row) and d(ny)/d(column).
			a := value(img, x, y + 1, 0) - value(img, x, y - 1, 0)
			b := value(img, x + 1, y, 1) - value(img, x - 1, y, 1)
			sab += a * b
			saa += a * a
			sbb += b * b
		}
	}
	if saa <= 0 || sbb <= 0 {
		return .Unknown, 0
	}
	corr := f32(sab / math.sqrt(saa * sbb))
	// OpenGL: ny = +dh/drow and nx = -dh/dcol, so the two differences have
	// opposite signs.
	return corr < 0 ? .OpenGL : .DirectX, abs(corr)
}

// How the opacity is used when the source does not say: cut out when nearly
// every see-through pixel is fully so, blended when many are partly so.
alpha_blend_of :: proc(img: Image, m: Map) -> Blend {
	clear, partial, total := 0, 0, 0
	n := img.width * img.height
	step := max(1, n / 262144)
	for i := 0; i < n; i += step {
		v := map_value(m, img.pixels[i * 4:][:4])
		total += 1
		switch {
		case v < 0.06:
			clear += 1
		case v < 0.94:
			partial += 1
		}
	}
	switch {
	case clear + partial == 0, partial * 2 > total:
		return .Opaque
	case partial * 3 > clear + partial:
		return .Translucent
	}
	return .Mask
}

// ---- resizing -----------------------------------------------------------------------------------

// What a texture's channels hold, for resizing: colour in sRGB is filtered
// in linear light, data as it is, normals renormalised after.
Pixel_Kind :: enum u8 {
	Srgb,
	Linear,
	Normal,
}

@(private)
Contribution :: struct {
	first:  int,
	count:  int,
	offset: int,
}

@(private)
contributions :: proc(src, dst: int, wrap: bool, allocator := context.temp_allocator) -> (list: []Contribution, weights: []f32) {
	scale := f64(src) / f64(dst)
	support := 3 * max(scale, 1)
	taps := int(math.ceil(support * 2)) + 1
	list = make([]Contribution, dst, allocator)
	weights = make([]f32, dst * taps, allocator)
	lanczos :: proc(t: f64) -> f64 {
		x := abs(t)
		if x < 1e-8 {
			return 1
		}
		if x >= 3 {
			return 0
		}
		px := math.PI * x
		return 3 * math.sin(px) * math.sin(px / 3) / (px * px)
	}
	for i in 0 ..< dst {
		center := (f64(i) + 0.5) * scale - 0.5
		first := int(math.floor(center - support)) + 1
		last := int(math.floor(center + support))
		count := min(last - first + 1, taps)
		sum: f64
		w := weights[i * taps:][:count]
		for k in 0 ..< count {
			v := lanczos((f64(first + k) - center) / max(scale, 1))
			w[k] = f32(v)
			sum += v
		}
		for k in 0 ..< count {
			w[k] = f32(f64(w[k]) / sum)
		}
		list[i] = {first = first, count = count, offset = i * taps}
	}
	return
}

// The image at width x height with a Lanczos-3 filter over the source
// pixels each output pixel covers (sharp, no aliasing), edges wrapping as a
// tiling texture's do. Colour is filtered in linear light and premultiplied
// by alpha so cut-out edges keep their colour; normals are renormalised.
@(optimization_mode = "favor_size")
resize :: proc(src: Image, width, height: int, kind: Pixel_Kind, allocator := context.allocator) -> Image {
	if src.width == width && src.height == height {
		return src
	}
	hx, wx := contributions(src.width, width, true)
	vy, wy := contributions(src.height, height, true)
	defer delete(hx, context.temp_allocator)
	defer delete(wx, context.temp_allocator)
	defer delete(vy, context.temp_allocator)
	defer delete(wy, context.temp_allocator)
	max_taps := 0
	for c in vy {
		max_taps = max(max_taps, c.count)
	}
	// A ring of horizontally filtered source rows, by source row.
	ring := make([]f32, max_taps * width * 4, context.temp_allocator)
	defer delete(ring, context.temp_allocator)
	ring_row := make([]int, max_taps, context.temp_allocator)
	defer delete(ring_row, context.temp_allocator)
	for &r in ring_row {
		r = min(int)
	}
	linear_row := make([]f32, src.width * 4, context.temp_allocator)
	defer delete(linear_row, context.temp_allocator)
	premultiply := kind == .Srgb && has_alpha(src)
	filtered :: proc(src: Image, row: int, kind: Pixel_Kind, premultiply: bool, linear_row: []f32, hx: []Contribution, wx: []f32, out: []f32) {
		y := ((row % src.height) + src.height) % src.height
		line := src.pixels[y * src.width * 4:][:src.width * 4]
		for x in 0 ..< src.width {
			p := line[x * 4:][:4]
			a := f32(p[3]) / 255
			if kind == .Srgb {
				m: f32 = premultiply ? a : 1
				linear_row[x * 4 + 0] = SRGB_TO_LINEAR[p[0]] * m
				linear_row[x * 4 + 1] = SRGB_TO_LINEAR[p[1]] * m
				linear_row[x * 4 + 2] = SRGB_TO_LINEAR[p[2]] * m
			} else {
				linear_row[x * 4 + 0] = f32(p[0]) / 255
				linear_row[x * 4 + 1] = f32(p[1]) / 255
				linear_row[x * 4 + 2] = f32(p[2]) / 255
			}
			linear_row[x * 4 + 3] = a
		}
		for c, i in hx {
			acc: [4]f32
			w := wx[c.offset:][:c.count]
			for k in 0 ..< c.count {
				sx := c.first + k
				if sx < 0 || sx >= src.width {
					sx = ((sx % src.width) + src.width) % src.width
				}
				v := linear_row[sx * 4:][:4]
				acc += [4]f32{v[0], v[1], v[2], v[3]} * w[k]
			}
			out[i * 4 + 0], out[i * 4 + 1], out[i * 4 + 2], out[i * 4 + 3] = acc[0], acc[1], acc[2], acc[3]
		}
	}
	out := new_image(width, height, allocator)
	for c, y in vy {
		acc_row := out.pixels[y * width * 4:][:width * 4]
		sums := make([]f32, width * 4, context.temp_allocator)
		w := wy[c.offset:][:c.count]
		for k in 0 ..< c.count {
			row := c.first + k
			slot := ((row % max_taps) + max_taps) % max_taps
			line := ring[slot * width * 4:][:width * 4]
			if ring_row[slot] != row {
				filtered(src, row, kind, premultiply, linear_row, hx, wx, line)
				ring_row[slot] = row
			}
			for i in 0 ..< width * 4 {
				sums[i] += line[i] * w[k]
			}
		}
		for x in 0 ..< width {
			v := sums[x * 4:][:4]
			a := clamp(v[3], 0, 1)
			o := acc_row[x * 4:][:4]
			switch kind {
			case .Srgb:
				d: f32 = premultiply ? (a > 1e-5 ? 1 / a : 0) : 1
				o[0], o[1], o[2] = to_srgb_byte(v[0] * d), to_srgb_byte(v[1] * d), to_srgb_byte(v[2] * d)
			case .Linear:
				o[0], o[1], o[2] = to_byte(v[0]), to_byte(v[1]), to_byte(v[2])
			case .Normal:
				n := [3]f32{v[0] * 2 - 1, v[1] * 2 - 1, v[2] * 2 - 1}
				l := math.sqrt(n.x * n.x + n.y * n.y + n.z * n.z)
				n = l > 1e-6 ? n / l : {0, 0, 1}
				o[0], o[1], o[2] = to_byte(n.x * 0.5 + 0.5), to_byte(n.y * 0.5 + 0.5), to_byte(n.z * 0.5 + 0.5)
			}
			o[3] = to_byte(a)
		}
		delete(sums, context.temp_allocator)
	}
	return out
}

// Takes the light and dark patches wider than about an eighth of the tile
// out of a tiling colour map, in place: each pixel's linear colour times the
// map's mean brightness over its neighbourhood's (a wrap-around blur, three
// box passes). A scan's patches line up into a grid when a terrain repeats
// it every few metres; the detail inside them stays.
@(optimization_mode = "favor_size")
flatten_patches :: proc(img: Image) {
	w, h := img.width, img.height
	if w < 8 || h < 8 {
		return
	}
	n := w * h
	lum := make([]f32, n, context.temp_allocator)
	defer delete(lum, context.temp_allocator)
	mean: f64
	for i in 0 ..< n {
		p := img.pixels[i * 4:][:3]
		lum[i] = 0.2126 * SRGB_TO_LINEAR[p[0]] + 0.7152 * SRGB_TO_LINEAR[p[1]] + 0.0722 * SRGB_TO_LINEAR[p[2]]
		mean += f64(lum[i])
	}
	mean /= f64(n)
	if mean <= 1e-4 {
		return
	}
	blur := make([]f32, n, context.temp_allocator)
	defer delete(blur, context.temp_allocator)
	copy(blur, lum)
	blur_wrapped(blur, w, h)
	for i in 0 ..< n {
		gain := clamp(f32(mean) / max(blur[i], 1e-4), 0.5, 2)
		p := img.pixels[i * 4:][:3]
		p[0] = to_srgb_byte(SRGB_TO_LINEAR[p[0]] * gain)
		p[1] = to_srgb_byte(SRGB_TO_LINEAR[p[1]] * gain)
		p[2] = to_srgb_byte(SRGB_TO_LINEAR[p[2]] * gain)
	}
}

// Takes the tilt and the slopes wider than about an eighth of the tile out
// of a tiling normal map, in place: each pixel's slopes (x/z, y/z) minus
// their wrap-around blur, as flatten_patches does for colour. A scan's
// normal map often leans one way on average (Poly Haven's rock_04 by about
// 15 degrees), which a tiling height can't: on a terrain with No Tiling,
// s&box turns each repeat its own way and the lean lights the repeats as
// light and dark squares. The bumps inside stay.
@(optimization_mode = "favor_size")
flatten_slopes :: proc(img: Image) {
	w, h := img.width, img.height
	if w < 8 || h < 8 {
		return
	}
	n := w * h
	sx := make([]f32, n, context.temp_allocator)
	sy := make([]f32, n, context.temp_allocator)
	bx := make([]f32, n, context.temp_allocator)
	by := make([]f32, n, context.temp_allocator)
	defer delete(sx, context.temp_allocator)
	defer delete(sy, context.temp_allocator)
	defer delete(bx, context.temp_allocator)
	defer delete(by, context.temp_allocator)
	for i in 0 ..< n {
		p := img.pixels[i * 4:][:3]
		z := max(f32(p[2]) / 127.5 - 1, 0.05)
		sx[i] = (f32(p[0]) / 127.5 - 1) / z
		sy[i] = (f32(p[1]) / 127.5 - 1) / z
	}
	copy(bx, sx)
	copy(by, sy)
	blur_wrapped(bx, w, h)
	blur_wrapped(by, w, h)
	for i in 0 ..< n {
		x, y := sx[i] - bx[i], sy[i] - by[i]
		l := math.sqrt(x * x + y * y + 1)
		p := img.pixels[i * 4:][:3]
		p[0], p[1], p[2] = to_byte(x / l * 0.5 + 0.5), to_byte(y / l * 0.5 + 0.5), to_byte(1 / l * 0.5 + 0.5)
	}
}

// Blurs a w by h grid of values in place, wrapping at the edges as a tile
// does: three box passes of 1/16 of the side, a blur of about 1/32 (its
// sigma). Coarser (1/16) left a 2 m repeat's seams and lattice visible.
@(private)
blur_wrapped :: proc(values: []f32, w, h: int) {
	tmp := make([]f32, max(w, h), context.temp_allocator)
	defer delete(tmp, context.temp_allocator)
	// One box pass along a row or column of count values stride apart.
	box :: proc(values: []f32, start, stride, count, radius: int, tmp: []f32) {
		sum: f32
		for k in -radius ..= radius {
			sum += values[start + ((k % count + count) % count) * stride]
		}
		scale := 1 / f32(2 * radius + 1)
		for i in 0 ..< count {
			tmp[i] = sum * scale
			sum += values[start + ((i + radius + 1) % count) * stride] - values[start + ((i - radius + count) % count) * stride]
		}
		for i in 0 ..< count {
			values[start + i * stride] = tmp[i]
		}
	}
	rx, ry := max(1, w / 32), max(1, h / 32)
	for _ in 0 ..< 3 {
		for y in 0 ..< h {
			box(values, y * w, 1, w, rx, tmp)
		}
		for x in 0 ..< w {
			box(values, x, w, h, ry, tmp)
		}
	}
}
