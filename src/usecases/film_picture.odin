// What a film's pictures are made of besides the model: the floor it stands
// on, its shadow, the letters and the rings drawn over it.
package usecases

import "core:math"
import "core:math/linalg"

import "../domain"
import "../formats/model"
import "../formats/texture"
import "../gui/raster"

// The printable ASCII letters of JetBrains Mono, sixteen a row, white on
// black: drawn once from the font at 40 pixels, as the command line has no
// font reader.
@(private = "file")
GLYPHS := #load("../../assets/fonts/film-glyphs.png")
@(private = "file")
GLYPH_WIDTH :: 24
@(private = "file")
GLYPH_HEIGHT :: 53

@(private)
Film_Glyphs :: model.Image

@(private)
film_glyphs :: proc(allocator := context.allocator) -> Film_Glyphs {
	image, _ := texture.decode(GLYPHS, "film-glyphs.png", allocator = allocator)
	return image
}

// How wide a letter of a height is, in pixels.
@(private)
film_letter :: proc(height: int) -> f32 {
	return f32(height) * GLYPH_WIDTH / GLYPH_HEIGHT
}

// Draws a line of text with its top left at a pixel, dark behind so that it
// reads on anything.
@(private)
film_text :: proc(glyphs: Film_Glyphs, frame: model.Image, x, y: f32, height: int, text: string, color: [3]u8) {
	step := f32(GLYPH_HEIGHT) / f32(height)
	shade := max(1, height / 14)
	for pass in 0 ..< 2 {
		move := pass == 0 ? shade : 0
		pen := x
		for letter in text {
			code := int(letter) - 32
			if code < 0 || code >= 95 {
				code = '?' - 32
			}
			corner := [2]f32{f32(code % 16 * GLYPH_WIDTH), f32(code / 16 * GLYPH_HEIGHT)}
			for row in 0 ..< height {
				for column in 0 ..< int(math.ceil(film_letter(height))) {
					// The mean of the letter's pixels this one covers.
					from := [2]int{int(f32(column) * step), int(f32(row) * step)}
					to := [2]int{min(max(int(f32(column + 1) * step), from.x + 1), GLYPH_WIDTH), min(max(int(f32(row + 1) * step), from.y + 1), GLYPH_HEIGHT)}
					sum, count := 0, 0
					for v in from.y ..< to.y {
						for u in from.x ..< to.x {
							sum += int(glyphs.pixels[((int(corner.y) + v) * glyphs.width + int(corner.x) + u) * 4])
							count += 1
						}
					}
					if sum > 0 {
						film_mix(frame, int(pen) + column + move, int(y) + row + move, pass == 0 ? {12, 14, 18} : color, f32(sum) / f32(count) / 255)
					}
				}
			}
			pen += film_letter(height)
		}
	}
}

@(private)
film_mix :: #force_inline proc(frame: model.Image, x, y: int, color: [3]u8, share: f32) {
	if x < 0 || y < 0 || x >= frame.width || y >= frame.height {
		return
	}
	p := frame.pixels[(y * frame.width + x) * 4:][:3]
	for &c, i in p {
		c = u8(f32(c) + (f32(color[i]) - f32(c)) * share + .5)
	}
}

// A ring about a pixel, between two columns of the frame.
@(private)
film_ring :: proc(frame: model.Image, at: [2]f32, radius, width: f32, color: [3]u8, left, right: int) {
	reach := radius + width
	for y in int(at.y - reach) ..= int(at.y + reach) + 1 {
		for x in max(int(at.x - reach), left) ..= min(int(at.x + reach) + 1, right - 1) {
			off := abs(linalg.length([2]f32{f32(x), f32(y)} + .5 - at) - radius) - width / 2
			if off < 1 {
				film_mix(frame, x, y, color, clamp(1 - off, 0, 1))
			}
		}
	}
}

// Planks a floor tile has, and its pixels: a foot that slides crosses their
// edges whichever way it goes.
@(private)
FILM_PLANKS :: 8
@(private = "file")
TILE :: 512

@(private)
film_planks :: proc(allocator := context.allocator) -> raster.Texture {
	pixels := make([]u8, TILE * TILE * 4, context.temp_allocator)
	WIDE :: TILE / FILM_PLANKS
	LONG :: TILE / 2
	for y in 0 ..< TILE {
		plank := y / WIDE
		// Each row begins elsewhere, so no edge runs on into the next.
		shift := plank * 3 % FILM_PLANKS * WIDE / 2
		for x in 0 ..< TILE {
			along := (x + shift) % TILE
			board := u32(plank * 2 + along / LONG)
			tone := 1 + (f32(board * 7919 % 16) / 15 - .5) * .22
			if y % WIDE < 3 || along % LONG < 3 {
				tone = .5
			}
			p := pixels[(y * TILE + x) * 4:][:4]
			p[0], p[1], p[2], p[3] = u8(148 * tone), u8(139 * tone), u8(127 * tone), 255
		}
	}
	return raster.texture_make(pixels, TILE, TILE, allocator)
}

// A shadow's pixels along each side.
@(private)
FILM_SHADOW :: 128

// The model's shadow straight down, darkest where it touches the floor: what
// tells a foot that stands from one that hangs a finger above.
@(private)
Film_Shadow :: struct {
	target:   raster.Target,
	screen:   [][3]f32,
	color:    [][4]f32,
	material: []u16,
	materials: [1]raster.Material,
	texels:   []u32,
	levels:   [1]raster.Level,
	texture:  raster.Texture,
}

@(private)
film_shadow_init :: proc(s: ^Film_Shadow, mesh: ^Drawn_Mesh, allocator := context.allocator) {
	context.allocator = allocator
	n := len(mesh.positions)
	s.target = {
		width  = FILM_SHADOW,
		height = FILM_SHADOW,
		color  = make([]u32, FILM_SHADOW * FILM_SHADOW),
		depth  = make([]f32, FILM_SHADOW * FILM_SHADOW),
	}
	s.screen, s.color, s.material = make([][3]f32, n), make([][4]f32, n), make([]u16, len(mesh.triangles))
	s.materials[0].two_sided = true
	s.texels = make([]u32, FILM_SHADOW * FILM_SHADOW)
	s.levels[0] = {FILM_SHADOW, FILM_SHADOW, FILM_SHADOW - 1, FILM_SHADOW - 1, s.texels}
	s.texture.levels = s.levels[:]
}

// Draws the shadow of the posed mesh on the square of the floor within half of
// middle.
@(private)
film_shadow_draw :: proc(s: ^Film_Shadow, pool: ^raster.Pool, mesh: ^Drawn_Mesh, up, left, forward, middle: [3]f32, half, size: f32) {
	for p, i in mesh.positions {
		d := p - middle
		height := max(linalg.dot(d, up), 0) / size
		s.screen[i] = {(linalg.dot(d, left) / half * .5 + .5) * FILM_SHADOW, (linalg.dot(d, forward) / half * .5 + .5) * FILM_SHADOW, -height}
		dark := .14 * max(1 - height / 1.5, 0) + .5 * math.exp(-height / .05)
		s.color[i] = {dark, dark, dark, 1}
	}
	raster.draw(pool, s.target, {screen = s.screen, color = s.color, uv = mesh.uvs, triangles = mesh.triangles, material = s.material, materials = s.materials[:]})
	// Softened: the mean of the pixels about each, along the rows and then down.
	// The border stays clear, as the texture comes round.
	AROUND :: 2
	rows: [FILM_SHADOW * FILM_SHADOW]u32 = ---
	for y in 0 ..< FILM_SHADOW {
		sum: u32
		for x in 0 ..< FILM_SHADOW {
			sum += s.target.color[y * FILM_SHADOW + x] & 0xff
			if x > 2 * AROUND {
				sum -= s.target.color[y * FILM_SHADOW + x - 2 * AROUND - 1] & 0xff
			}
			if x >= 2 * AROUND {
				rows[y * FILM_SHADOW + x - AROUND] = sum
			}
		}
	}
	for x in AROUND ..< FILM_SHADOW - AROUND {
		sum: u32
		for y in 0 ..< FILM_SHADOW {
			sum += rows[y * FILM_SHADOW + x]
			if y > 2 * AROUND {
				sum -= rows[(y - 2 * AROUND - 1) * FILM_SHADOW + x]
			}
			if y >= 2 * AROUND {
				s.texels[(y - AROUND) * FILM_SHADOW + x] = sum / ((2 * AROUND + 1) * (2 * AROUND + 1)) << 24
			}
		}
	}
}

// The bone a finding is about: the one it names, or the end of the limb it
// names, the part that is inside the other when it has two.
@(private)
film_bone_of :: proc(body: domain.Anim_Body, part: string) -> int {
	name := part
	if bone := domain.find_bone(body.skeleton, part); bone >= 0 {
		return bone
	}
	for c, i in part {
		if c == ' ' {
			name = part[:i]
			break
		}
	}
	for ends in ([2][]domain.Anim_Foot{body.feet, body.hands}) {
		for end in ends {
			if end.slot == name {
				return end.bone
			}
		}
	}
	for limb in body.profile.limbs {
		if limb.slot == name {
			return limb.chain.bones[len(limb.chain.bones) - 1]
		}
	}
	return body.hips
}
