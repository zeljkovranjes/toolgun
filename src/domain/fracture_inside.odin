// What the inside of a broken model looks like when no material is chosen: a
// small texture that repeats, made from noise, with its bumps and how it
// shines. s&box ships no broken wood or stone to use instead.
package domain

import "core:math"
import "core:math/linalg"

Fracture_Inside :: enum u8 {
	Glass,
	Wood,
	Stone,
	Ceramic,
	Metal,
	Cardboard,
	Plastic,
	Foam,
	// Meat about a bone, laid out about the middle of a cut.
	Flesh,
	// Metal and cable ends, laid out so too.
	Machine,
	// A plain dark face, for a game without blood.
	Clean,
}

FRACTURE_INSIDE_NAMES := [Fracture_Inside]string {
	.Glass     = "glass",
	.Wood      = "wood",
	.Stone     = "stone",
	.Ceramic   = "ceramic",
	.Metal     = "metal",
	.Cardboard = "cardboard",
	.Plastic   = "plastic",
	.Foam      = "foam",
	.Flesh     = "flesh",
	.Machine   = "machine",
	.Clean     = "clean",
}

Fracture_Look :: struct {
	// sRGB, the two ends the noise runs between.
	low, high: [3]f32,
	metal:     f32,
	rough:     f32,
	// Lattice cells across and down the texture; wood's fibres run down it.
	cells:     [2]int,
	bump:      f32,
}

FRACTURE_LOOKS := [Fracture_Inside]Fracture_Look {
	.Glass     = {low = {0.62, 0.80, 0.74}, high = {0.72, 0.88, 0.82}, rough = 0.12, cells = {4, 4}},
	.Wood      = {low = {0.47, 0.31, 0.18}, high = {0.78, 0.60, 0.40}, rough = 0.85, cells = {32, 3}, bump = 1.6},
	.Stone     = {low = {0.40, 0.39, 0.37}, high = {0.68, 0.66, 0.63}, rough = 0.92, cells = {10, 10}, bump = 1.8},
	.Ceramic   = {low = {0.76, 0.72, 0.66}, high = {0.88, 0.85, 0.80}, rough = 0.8, cells = {14, 14}, bump = 0.6},
	.Metal     = {low = {0.42, 0.42, 0.43}, high = {0.60, 0.60, 0.61}, metal = 1, rough = 0.5, cells = {20, 4}, bump = 0.4},
	.Cardboard = {low = {0.52, 0.39, 0.26}, high = {0.68, 0.53, 0.37}, rough = 0.95, cells = {40, 6}, bump = 0.8},
	.Plastic   = {low = {0.30, 0.30, 0.30}, high = {0.37, 0.37, 0.37}, rough = 0.6, cells = {8, 8}, bump = 0.2},
	.Foam      = {low = {0.72, 0.64, 0.45}, high = {0.84, 0.77, 0.58}, rough = 0.95, cells = {24, 24}, bump = 1},
	.Flesh     = {low = {0.27, 0.03, 0.03}, high = {0.60, 0.11, 0.09}, rough = 0.38, cells = {14, 14}, bump = 1.4},
	.Machine   = {low = {0.12, 0.12, 0.13}, high = {0.26, 0.26, 0.28}, metal = 0.6, rough = 0.5, cells = {18, 18}, bump = 0.8},
	.Clean     = {low = {0.13, 0.12, 0.12}, high = {0.19, 0.18, 0.18}, rough = 0.85, cells = {8, 8}, bump = 0.3},
}

// The inside for a style on a surface: plates of plastic or card are not
// metal within.
fracture_inside :: proc(style: Fracture_Style, surface: string) -> Fracture_Inside {
	switch surface {
	case "cardboard":
		return .Cardboard
	case "plastic", "plastic.sheet", "rubber":
		return .Plastic
	case "fabric":
		return .Foam
	case "ceramic":
		return .Ceramic
	case "glass":
		return .Glass
	case "wood", "wood.sheet":
		return .Wood
	case "metal", "metal.sheet":
		return style == .Cuts ? .Machine : .Metal
	case "flesh":
		return .Flesh
	}
	switch style {
	case .Glass:
		return .Glass
	case .Wood:
		return .Wood
	case .Metal:
		return .Metal
	case .Auto, .Stone, .Parts, .Cuts:
	}
	return .Stone
}

FRACTURE_INSIDE_SIZE :: 256

// The colour and the normal map, tiling both ways.
fracture_inside_images :: proc(kind: Fracture_Inside, allocator := context.allocator) -> (color, normal: Image) {
	N :: FRACTURE_INSIDE_SIZE
	look := FRACTURE_LOOKS[kind]
	height := make([]f32, N * N, context.temp_allocator)
	lattice :: proc "contextless" (x, y, w, h, octave: int) -> f32 {
		r := Frac_Random{u64((x % w + w) % w) * 0x8da6b343 ~ u64((y % h + h) % h) * 0xd8163841 ~ u64(octave) * 0x9e3779b97f4a7c15}
		_ = frac_next(&r)
		return f32(frac_next(&r))
	}
	for y in 0 ..< N {
		for x in 0 ..< N {
			total, weight, reach: f32 = 0, 1, 0
			cells := look.cells
			for octave in 0 ..< 4 {
				u, v := f32(x) / N * f32(cells.x), f32(y) / N * f32(cells.y)
				i, j := int(u), int(v)
				s, t := u - f32(i), v - f32(j)
				s, t = s * s * (3 - 2 * s), t * t * (3 - 2 * t)
				a := math.lerp(lattice(i, j, cells.x, cells.y, octave), lattice(i + 1, j, cells.x, cells.y, octave), s)
				b := math.lerp(lattice(i, j + 1, cells.x, cells.y, octave), lattice(i + 1, j + 1, cells.x, cells.y, octave), s)
				total += weight * math.lerp(a, b, t)
				reach += weight
				weight *= 0.55
				cells *= 2
			}
			height[y * N + x] = clamp((total / reach - 0.5) * 1.7 + 0.5, 0, 1)
		}
	}
	paint := make([][3]f32, N * N, context.temp_allocator)
	for y in 0 ..< N {
		for x in 0 ..< N {
			at := y * N + x
			paint[at] = linalg.lerp(look.low, look.high, height[at])
			p := [2]f32{f32(x) + 0.5, f32(y) + 0.5} / N - 0.5
			#partial switch kind {
			case .Flesh:
				flesh_at(p, &paint[at], &height[at])
			case .Machine:
				machine_at(p, &paint[at], &height[at])
			}
		}
	}
	color = {name = FRACTURE_INSIDE_NAMES[kind], width = N, height = N, pixels = make([]u8, N * N * 4, allocator)}
	normal = {name = FRACTURE_INSIDE_NAMES[kind], width = N, height = N, pixels = make([]u8, N * N * 4, allocator)}
	for y in 0 ..< N {
		for x in 0 ..< N {
			at := y * N + x
			c := paint[at]
			dx := height[y * N + (x + 1) % N] - height[y * N + (x + N - 1) % N]
			dy := height[(y + 1) % N * N + x] - height[(y + N - 1) % N * N + x]
			n := linalg.normalize([3]f32{-dx * look.bump, dy * look.bump, 1}) * 0.5 + 0.5
			for k in 0 ..< 3 {
				color.pixels[at * 4 + k] = u8(clamp(c[k], 0, 1) * 255 + 0.5)
				normal.pixels[at * 4 + k] = u8(clamp(n[k], 0, 1) * 255 + 0.5)
			}
			color.pixels[at * 4 + 3], normal.pixels[at * 4 + 3] = 255, 255
		}
	}
	return
}

// A cut through a limb, p from its middle, half across at the edge: marrow in
// a ring of bone, muscle in bundles about it, and a rim of fat under the skin.
@(private = "file")
flesh_at :: proc(p: [2]f32, paint: ^[3]f32, height: ^f32) {
	noise := height^
	r := linalg.length(p) + (noise - 0.5) * 0.035
	mix :: proc(a, b: [3]f32, from, to, x: f32) -> [3]f32 {
		return linalg.lerp(a, b, linalg.smoothstep(from, to, x))
	}
	bone := linalg.lerp([3]f32{0.72, 0.62, 0.48}, [3]f32{0.90, 0.84, 0.72}, noise)
	marrow := linalg.lerp([3]f32{0.36, 0.07, 0.05}, [3]f32{0.62, 0.22, 0.15}, noise)
	fat := linalg.lerp([3]f32{0.62, 0.36, 0.20}, [3]f32{0.82, 0.62, 0.40}, noise)
	// The bundles: darker seams running outwards and around.
	turn := math.atan2(p.y, p.x)
	seam := abs(math.sin(turn * 4.5 + noise * 2.4)) * abs(math.cos(r * 21 + noise * 2))
	c := paint^ * (0.62 + 0.38 * linalg.smoothstep(f32(0.02), f32(0.35), seam))
	c = mix(c, fat, 0.40, 0.435, r)
	c = mix(c, {0.42, 0.09, 0.07}, 0.47, 0.50, r)
	c = mix(bone, c, 0.115, 0.13, r)
	c = mix(marrow, c, 0.06, 0.072, r)
	paint^ = c
	raised := 1 - linalg.smoothstep(f32(0.11), f32(0.135), r)
	sunk := 1 - linalg.smoothstep(f32(0.055), f32(0.075), r)
	height^ = noise * 0.55 + 0.45 * linalg.smoothstep(f32(0.02), f32(0.35), seam) + 1.6 * (raised - sunk)
}

// A cut through a machine's limb: a strut in the middle, cable ends around it.
@(private = "file")
machine_at :: proc(p: [2]f32, paint: ^[3]f32, height: ^f32) {
	CABLES :: 11
	colors := [?][3]f32{{0.62, 0.10, 0.08}, {0.10, 0.22, 0.55}, {0.75, 0.58, 0.12}, {0.12, 0.42, 0.20}, {0.55, 0.55, 0.57}}
	copper := [3]f32{0.72, 0.42, 0.22}
	r := linalg.length(p)
	if r < 0.115 {
		edge := linalg.smoothstep(f32(0.095), f32(0.115), r)
		hole := 1 - linalg.smoothstep(f32(0.045), f32(0.055), r)
		paint^ = linalg.lerp([3]f32{0.55, 0.55, 0.57} * (0.8 + 0.2 * height^), [3]f32{0.05, 0.05, 0.05}, max(edge, hole))
		height^ += 2 * (1 - edge) - 2 * hole
		return
	}
	for k in 0 ..< CABLES {
		turn := f32(k) * math.TAU / CABLES + 0.4 * math.sin(f32(k) * 2.4)
		out := f32(0.24) + 0.08 * math.sin(f32(k) * 5.1)
		size := f32(0.040) + 0.014 * math.cos(f32(k) * 3.7)
		d := linalg.length(p - [2]f32{math.cos(turn), math.sin(turn)} * out)
		if d < size {
			core := d < size * 0.52
			shade := 0.65 + 0.35 * math.sqrt(max(0, 1 - d * d / (size * size)))
			paint^ = (core ? copper : colors[k % len(colors)]) * shade
			height^ += (core ? f32(2.2) : 1.6) * shade
			return
		}
	}
	if r > 0.46 {
		paint^ = [3]f32{0.42, 0.42, 0.44} * (0.8 + 0.2 * height^)
		height^ += 1
	}
}

// Kilograms a cubic metre of what a surface is made of; 0 when it does not say.
fracture_density :: proc(surface: string) -> f32 {
	switch surface {
	case "glass":
		return 2500
	case "wood", "wood.sheet":
		return 600
	case "ceramic", "concrete":
		return 2300
	case "metal", "metal.sheet":
		return 7800
	case "plastic", "plastic.sheet", "flesh", "water":
		return 1000
	case "rubber":
		return 1200
	case "dirt", "grass":
		return 1500
	case "cardboard", "fabric":
		return 250
	}
	return 0
}

// The surface for a style when no material names one.
fracture_style_surface :: proc(style: Fracture_Style) -> string {
	switch style {
	case .Glass:
		return "glass"
	case .Wood:
		return "wood"
	case .Metal:
		return "metal"
	case .Stone:
		return "concrete"
	case .Auto, .Parts, .Cuts:
	}
	return "default"
}
