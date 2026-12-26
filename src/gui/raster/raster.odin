// A software rasterizer for the retargeter's preview: textured, lit
// triangles with a depth buffer, back-face culling, cut-out and blended
// materials, mipmapped bilinear textures, drawn by several threads at once
// in bands of rows. The camera is orthographic, so every attribute is
// affine in screen space and interpolates exactly without perspective
// correction. Pixels are RGBA8 in memory order (SDL's RGBA32), colour
// premultiplied by alpha, so the image composites over what is behind it.
package raster

import "core:math"
import "core:mem"
import "core:os"
import "core:slice"
import "core:sync"
import "core:thread"

// A texture's mip levels, largest first, texels RGBA8 (sRGB colour, straight
// alpha) in memory order.
Texture :: struct {
	levels: []Level,
}

Level :: struct {
	width:  i32,
	height: i32,
	// width - 1 and height - 1 when they are powers of two (texel indices
	// wrap by masking), else 0.
	wrap_x: u32,
	wrap_y: u32,
	texels: []u32,
}

Blend :: enum u8 {
	Opaque,
	// Pixels under the cutoff alpha are not drawn.
	Mask,
	// Drawn over what is behind, after everything opaque, far to near.
	Blend,
}

Material :: struct {
	texture:   ^Texture,
	blend:     Blend,
	cutoff:    f32,
	two_sided: bool,
}

// One frame's triangles, all slices owned by the caller. screen holds each
// vertex's pixel position and its depth (larger is nearer); color is linear
// light times the material's tint, and alpha.
Mesh :: struct {
	screen:    [][3]f32,
	uv:        [][2]f32,
	color:     [][4]f32,
	triangles: [][3]i32,
	// Each triangle's index into materials.
	material:  []u16,
	materials: []Material,
}

// Where a frame is drawn: colour and depth, one per pixel, rows top-down.
Target :: struct {
	width:  int,
	height: int,
	color:  []u32,
	depth:  []f32,
	// Half-width of visible mesh edges in target pixels; zero for solid.
	wire:   f32,
	// Neutral studio renders retain the texture's alpha mask, not its albedo.
	graphite: bool,
}

// Rows each band of work covers.
BAND :: 16

// The threads that draw, and what they draw now.
Pool :: struct {
	threads: []^thread.Thread,
	start:   sync.Sema,
	done:    sync.Wait_Group,
	quit:    bool,
	// The frame being drawn (slices the caller owns).
	target:  Target,
	mesh:    Mesh,
	// Triangles of each band: opaque and cut-out ones in mesh order, then the
	// blended ones far to near; band b's are list[first[b]:first[b + 1]].
	first:   [dynamic]i32,
	list:    [dynamic]i32,
	keys:    [dynamic]Sort_Key,
	next:    int,
}

@(private)
Sort_Key :: struct {
	depth:    f32,
	triangle: i32,
}

// Starts a pool with one thread fewer than the machine has cores (the
// caller draws too), at most 15.
pool_init :: proc(pool: ^Pool, allocator := context.allocator) {
	count := clamp(os.get_processor_core_count() - 1, 0, 15)
	pool.threads = make([]^thread.Thread, count, allocator)
	pool.first = make([dynamic]i32, allocator)
	pool.list = make([dynamic]i32, allocator)
	pool.keys = make([dynamic]Sort_Key, allocator)
	for &t in pool.threads {
		t = thread.create_and_start_with_poly_data(pool, worker)
	}
}

pool_destroy :: proc(pool: ^Pool) {
	pool.quit = true
	sync.sema_post(&pool.start, len(pool.threads))
	for t in pool.threads {
		thread.join(t)
		thread.destroy(t)
	}
	delete(pool.threads)
	delete(pool.first)
	delete(pool.list)
	delete(pool.keys)
	pool^ = {}
}

@(private)
worker :: proc(pool: ^Pool) {
	for {
		sync.sema_wait(&pool.start)
		if pool.quit {
			return
		}
		run_bands(pool)
		sync.wait_group_done(&pool.done)
	}
}

// Draws a mesh into a target, clearing it first. Several threads draw
// bands of rows; this returns once all are done.
draw :: proc(pool: ^Pool, target: Target, mesh: Mesh) {
	pool.target, pool.mesh = target, mesh
	bands := (target.height + BAND - 1) / BAND
	bin(pool, &pool.target, &pool.mesh, bands)
	sync.atomic_store(&pool.next, 0)
	sync.wait_group_add(&pool.done, len(pool.threads))
	sync.sema_post(&pool.start, len(pool.threads))
	run_bands(pool)
	sync.wait_group_wait(&pool.done)
	pool.target, pool.mesh = {}, {}
}

// Sorts triangles into the bands of rows they touch: those that survive
// culling, opaque and cut-out first, then blended ones far to near.
@(private)
bin :: proc(pool: ^Pool, target: ^Target, mesh: ^Mesh, bands: int) {
	resize(&pool.first, bands + 1)
	slice.zero(pool.first[:])
	clear(&pool.keys)
	height := f32(target.height)
	width := f32(target.width)
	// Counts per band first, then fills; a triangle is in every band it spans.
	span :: #force_inline proc(mesh: ^Mesh, t: int, width, height: f32) -> (lo, hi: int, visible: bool) {
		c := mesh.triangles[t]
		a, b, d := mesh.screen[c[0]], mesh.screen[c[1]], mesh.screen[c[2]]
		top := min(a.y, b.y, d.y)
		bottom := max(a.y, b.y, d.y)
		left := min(a.x, b.x, d.x)
		right := max(a.x, b.x, d.x)
		if bottom < 0 || top >= height || right < 0 || left >= width {
			return
		}
		area := (b.x - a.x) * (d.y - a.y) - (b.y - a.y) * (d.x - a.x)
		// Screen y grows downwards: a front face (counter-clockwise seen
		// from the viewer) has a negative area here.
		material := mesh.materials[mesh.material[t]]
		if area == 0 || (area > 0 && !material.two_sided) {
			return
		}
		return int(max(top, 0)) / BAND, int(min(bottom, height - 1)) / BAND, true
	}
	for t in 0 ..< len(mesh.triangles) {
		lo, hi, visible := span(mesh, t, width, height)
		if !visible {
			continue
		}
		if mesh.materials[mesh.material[t]].blend == .Blend {
			c := mesh.triangles[t]
			append(&pool.keys, Sort_Key{mesh.screen[c[0]].z + mesh.screen[c[1]].z + mesh.screen[c[2]].z, i32(t)})
			continue
		}
		for b in lo ..= hi {
			pool.first[b + 1] += 1
		}
	}
	slice.sort_by(pool.keys[:], proc(a, b: Sort_Key) -> bool {return a.depth < b.depth})
	for k in pool.keys {
		lo, hi, _ := span(mesh, int(k.triangle), width, height)
		for b in lo ..= hi {
			pool.first[b + 1] += 1
		}
	}
	for b in 0 ..< bands {
		pool.first[b + 1] += pool.first[b]
	}
	resize(&pool.list, int(pool.first[bands]))
	// fill[b] walks band b's slots.
	fill := make([]i32, bands, context.temp_allocator)
	copy(fill, pool.first[:bands])
	for t in 0 ..< len(mesh.triangles) {
		lo, hi, visible := span(mesh, t, width, height)
		if !visible || mesh.materials[mesh.material[t]].blend == .Blend {
			continue
		}
		for b in lo ..= hi {
			pool.list[fill[b]] = i32(t)
			fill[b] += 1
		}
	}
	for k in pool.keys {
		lo, hi, _ := span(mesh, int(k.triangle), width, height)
		for b in lo ..= hi {
			pool.list[fill[b]] = k.triangle
			fill[b] += 1
		}
	}
}

@(private)
run_bands :: proc(pool: ^Pool) {
	target := &pool.target
	bands := len(pool.first) - 1
	for {
		b := sync.atomic_add(&pool.next, 1)
		if b >= bands {
			return
		}
		y0 := b * BAND
		y1 := min(y0 + BAND, target.height)
		row := target.color[y0 * target.width:y1 * target.width]
		slice.zero(row)
		depth := target.depth[y0 * target.width:y1 * target.width]
		for &d in depth {
			d = -math.F32_MAX
		}
		for t in pool.list[pool.first[b]:pool.first[b + 1]] {
			triangle(target, &pool.mesh, int(t), y0, y1)
		}
	}
}

// Linear light of each 8-bit sRGB value and the opacity of each alpha byte,
// out of ONE; and sRGB bytes of linear light in ONE steps.
@(private)
TO_LINEAR: [256]i32
@(private)
ALPHA: [256]i32
@(private)
TO_SRGB: [ONE + 1]u8

@(init, private)
make_tables :: proc "contextless" () {
	for i in 0 ..< 256 {
		c := f32(i) / 255
		TO_LINEAR[i] = i32((c <= 0.04045 ? c / 12.92 : math.pow((c + 0.055) / 1.055, 2.4)) * ONE + 0.5)
		ALPHA[i] = i32(c * ONE + 0.5)
	}
	for i in 0 ..= ONE {
		c := f32(i) / ONE
		s := c <= 0.0031308 ? c * 12.92 : 1.055 * math.pow(c, 1 / 2.4) - 0.055
		TO_SRGB[i] = u8(clamp(s * 255 + 0.5, 0, 255))
	}
}

@(private)
triangle :: proc(target: ^Target, mesh: ^Mesh, t: int, y0, y1: int) #no_bounds_check {
	c := mesh.triangles[t]
	a, b, d := mesh.screen[c[0]], mesh.screen[c[1]], mesh.screen[c[2]]
	area := (b.x - a.x) * (d.y - a.y) - (b.y - a.y) * (d.x - a.x)
	if area > 0 {
		// A back face of a two-sided material: drawn with its corners swapped.
		b, d = d, b
		c = {c[0], c[2], c[1]}
		area = -area
	}
	material := mesh.materials[mesh.material[t]]
	left := max(int(math.floor(min(a.x, b.x, d.x))), 0)
	right := min(int(math.ceil(max(a.x, b.x, d.x))), target.width - 1)
	top := max(int(math.floor(min(a.y, b.y, d.y))), y0)
	bottom := min(int(math.ceil(max(a.y, b.y, d.y))), y1 - 1)
	if left > right || top > bottom {
		return
	}
	// Edge functions, each positive inside (the triangle is clockwise on
	// screen now), and their steps along x and y.
	inverse := -1 / area
	e0x, e0y := (d.y - b.y), -(d.x - b.x) // across the edge b-d, weight of a
	e1x, e1y := (a.y - d.y), -(a.x - d.x) // across d-a, weight of b
	e2x, e2y := (b.y - a.y), -(b.x - a.x) // across a-b, weight of d
	px, py := f32(left) + 0.5, f32(top) + 0.5
	w0_row := ((px - b.x) * e0x + (py - b.y) * e0y) * inverse
	w1_row := ((px - d.x) * e1x + (py - d.y) * e1y) * inverse
	w2_row := ((px - a.x) * e2x + (py - a.y) * e2y) * inverse
	e0x, e0y, e1x, e1y, e2x, e2y = e0x * inverse, e0y * inverse, e1x * inverse, e1y * inverse, e2x * inverse, e2y * inverse
	// The edge gradients already measure barycentric change per pixel.
	// Compute a threshold once per edge, not a distance per fragment.
	wire: [3]f32
	if target.wire > 0 {
		wire = {max(abs(e0x), abs(e0y)), max(abs(e1x), abs(e1y)), max(abs(e2x), abs(e2y))}
		wire *= target.wire
	}
	// Pixels exactly on an edge belong to the triangle to its top or left.
	bias :: proc(ex, ey: f32) -> f32 {
		return (ey < 0 || (ey == 0 && ex > 0)) ? 0 : -1e-7
	}
	w0_row += bias(e0x, e0y)
	w1_row += bias(e1x, e1y)
	w2_row += bias(e2x, e2y)

	// Colours in fixed point: linear light times ONE, with 8 more bits for
	// the steps; the texture's texel coordinates in 1/65536ths of a texel.
	ca, cb, cd := mesh.color[c[0]], mesh.color[c[1]], mesh.color[c[2]]
	texture := material.texture
	level: ^Level
	ta, tb, td: [2]f32
	if texture != nil && len(texture.levels) > 0 && (!target.graphite || material.blend != .Opaque) {
		ua, ub, ud := mesh.uv[c[0]], mesh.uv[c[1]], mesh.uv[c[2]]
		// The mip level whose texels are closest to a pixel: the triangle's
		// texel area over its pixel area, exact for an affine mapping.
		base := texture.levels[0]
		uv_area := abs((ub.x - ua.x) * (ud.y - ua.y) - (ub.y - ua.y) * (ud.x - ua.x)) * f32(base.width) * f32(base.height)
		lod := 0.5 * math.log2(max(uv_area / max(-area, 1e-6), 1e-12))
		index := clamp(int(math.floor(lod + 0.3)), 0, len(texture.levels) - 1)
		level = &texture.levels[index]
		// Shifted by whole tiles to start near zero, and by one more so the
		// half-texel offset keeps them positive.
		shift := [2]f32{math.floor(min(ua.x, ub.x, ud.x)), math.floor(min(ua.y, ub.y, ud.y))} - 1
		scale := [2]f32{f32(level.width), f32(level.height)} * 65536
		ta = (ua - shift) * scale - 32768
		tb = (ub - shift) * scale - 32768
		td = (ud - shift) * scale - 32768
	}
	// Each attribute is a plane: its value at the first pixel of the box and
	// its steps along x and y, so a pixel costs additions only.
	z_row := w0_row * a.z + w1_row * b.z + w2_row * d.z
	zx, zy := e0x * a.z + e1x * b.z + e2x * d.z, e0y * a.z + e1y * b.z + e2y * d.z
	c_row := (w0_row * ca + w1_row * cb + w2_row * cd) * COLOR_SCALE
	cx, cy := (e0x * ca + e1x * cb + e2x * cd) * COLOR_SCALE, (e0y * ca + e1y * cb + e2y * cd) * COLOR_SCALE
	t_row := w0_row * ta + w1_row * tb + w2_row * td
	tx, ty := e0x * ta + e1x * tb + e2x * td, e0y * ta + e1y * tb + e2y * td
	color_dx := [4]i32{i32(cx.r), i32(cx.g), i32(cx.b), i32(cx.a)}
	texel_dx := [2]i64{i64(tx.x), i64(tx.y)}
	cutoff := i32(material.cutoff * ONE)
	blend := material.blend
	width := target.width
	depth := raw_data(target.depth)
	pixels := raw_data(target.color)
	for y in top ..= bottom {
		// The pixels of this row inside all three edges.
		first, last := f32(left), f32(right)
		edges := [3][2]f32{{w0_row, e0x}, {w1_row, e1x}, {w2_row, e2x}}
		for e in edges {
			switch {
			case e[1] > 0:
				first = max(first, f32(left) + math.ceil(-e[0] / e[1]))
			case e[1] < 0:
				last = min(last, f32(left) + math.floor(-e[0] / e[1]))
			case e[0] < 0:
				last = first - 1
			}
		}
		k := first - f32(left)
		w0, w1, w2 := w0_row + e0x * k, w1_row + e1x * k, w2_row + e2x * k
		z := z_row + zx * k
		start := c_row + cx * k
		color := [4]i32{i32(start.r), i32(start.g), i32(start.b), i32(start.a)}
		texel_start := t_row + tx * k
		texel := [2]i64{i64(texel_start.x), i64(texel_start.y)}
		at := y * width + int(first)
		for _ in int(first) ..= int(last) {
			// Rounding at the span's ends can leave a pixel just outside.
			if w0 >= 0 && w1 >= 0 && w2 >= 0 && z > depth[at] {
				shade := [4]i32{color.r >> 8, color.g >> 8, color.b >> 8, color.a >> 8}
				if level != nil {
					p := sample(level, texel)
					if !target.graphite {
						shade.r = shade.r * TO_LINEAR[p & 0xff] >> 12
						shade.g = shade.g * TO_LINEAR[(p >> 8) & 0xff] >> 12
						shade.b = shade.b * TO_LINEAR[(p >> 16) & 0xff] >> 12
					}
					shade.a = shade.a * ALPHA[p >> 24] >> 12
				}
				if target.wire > 0 && (w0 <= wire.x || w1 <= wire.y || w2 <= wire.z) {
					shade.r, shade.g, shade.b = 116, 897, 3810
				}
				switch blend {
				case .Opaque:
					depth[at] = z
					pixels[at] = pack_opaque(shade)
				case .Mask:
					if shade.a >= cutoff {
						depth[at] = z
						pixels[at] = pack_opaque(shade)
					}
				case .Blend:
					if shade.a > ONE / 255 {
						pixels[at] = over(pack_blended(shade), pixels[at])
					}
				}
			}
			w0 += e0x
			w1 += e1x
			w2 += e2x
			z += zx
			color += color_dx
			texel += texel_dx
			at += 1
		}
		w0_row += e0y
		w1_row += e1y
		w2_row += e2y
		z_row += zy
		c_row += cy
		t_row += ty
	}
}

// Full light, or full opacity, in the fixed-point colours: the size of the
// sRGB table.
@(private)
ONE :: 4096
@(private)
COLOR_SCALE :: ONE * 256

// A texture's bilinear sRGB texel at a position in 1/65536ths of a texel,
// wrapping around.
@(private)
sample :: #force_inline proc(level: ^Level, at: [2]i64) -> u32 #no_bounds_check {
	w, h := u32(level.width), u32(level.height)
	x0, y0 := u32(at.x >> 16), u32(at.y >> 16)
	if level.wrap_x != 0 {
		x0 &= level.wrap_x
	} else {
		x0 %= w
	}
	if level.wrap_y != 0 {
		y0 &= level.wrap_y
	} else {
		y0 %= h
	}
	x1 := x0 + 1 == w ? 0 : x0 + 1
	y1 := y0 + 1 == h ? 0 : y0 + 1
	fx, fy := u32(at.x >> 8) & 255, u32(at.y >> 8) & 255
	t := raw_data(level.texels)
	top := lerp_texel(t[y0 * w + x0], t[y0 * w + x1], fx)
	bottom := lerp_texel(t[y1 * w + x0], t[y1 * w + x1], fx)
	return lerp_texel(top, bottom, fy)
}

// Two packed texels mixed by t/256, two channels at a time.
@(private)
lerp_texel :: #force_inline proc(a, b, t: u32) -> u32 {
	MASK :: 0x00ff00ff
	s := 256 - t
	even := (((a & MASK) * s + (b & MASK) * t) >> 8) & MASK
	odd := ((((a >> 8) & MASK) * s + ((b >> 8) & MASK) * t) >> 8) & MASK
	return even | odd << 8
}

@(private)
pack_opaque :: #force_inline proc(c: [4]i32) -> u32 #no_bounds_check {
	r := TO_SRGB[clamp(c.r, 0, ONE)]
	g := TO_SRGB[clamp(c.g, 0, ONE)]
	b := TO_SRGB[clamp(c.b, 0, ONE)]
	return u32(r) | u32(g) << 8 | u32(b) << 16 | 0xff000000
}

// Premultiplied by its alpha, as sRGB: over mixes sRGB values, so light scaled
// before the curve would come out too bright.
@(private)
pack_blended :: #force_inline proc(c: [4]i32) -> u32 #no_bounds_check {
	a := u32(clamp(c.a, 0, ONE))
	r := u32(TO_SRGB[clamp(c.r, 0, ONE)]) * a / ONE
	g := u32(TO_SRGB[clamp(c.g, 0, ONE)]) * a / ONE
	b := u32(TO_SRGB[clamp(c.b, 0, ONE)]) * a / ONE
	return r | g << 8 | b << 16 | (a * 255 / ONE) << 24
}

// Premultiplied source over destination.
@(private)
over :: #force_inline proc(src, dst: u32) -> u32 {
	keep := 255 - (src >> 24)
	out: u32
	for shift := u32(0); shift < 32; shift += 8 {
		s := (src >> shift) & 0xff
		d := (dst >> shift) & 0xff
		out |= min(s + (d * keep + 127) / 255, 255) << shift
	}
	return out
}

// A texture from RGBA8 pixels with its mip chain, each level half the last,
// colour averaged by alpha so see-through texels do not darken their edges.
texture_make :: proc(pixels: []u8, width, height: int, allocator := context.allocator) -> (texture: Texture) {
	if width <= 0 || height <= 0 || len(pixels) < width * height * 4 {
		return
	}
	count := 1
	for w, h := width, height; w > 1 || h > 1; w, h = max(w / 2, 1), max(h / 2, 1) {
		count += 1
	}
	texture.levels = make([]Level, count, allocator)
	first := make([]u32, width * height, allocator)
	mem.copy(raw_data(first), raw_data(pixels), width * height * 4)
	texture.levels[0] = level_of(i32(width), i32(height), first)
	for l in 1 ..< count {
		above := texture.levels[l - 1]
		w, h := max(above.width / 2, 1), max(above.height / 2, 1)
		texels := make([]u32, int(w * h), allocator)
		for y in 0 ..< h {
			for x in 0 ..< w {
				sum: [4]u32
				for dy in i32(0) ..< 2 {
					for dx in i32(0) ..< 2 {
						sx := min(x * 2 + dx, above.width - 1)
						sy := min(y * 2 + dy, above.height - 1)
						p := above.texels[sy * above.width + sx]
						alpha := p >> 24
						sum.r += (p & 0xff) * alpha
						sum.g += ((p >> 8) & 0xff) * alpha
						sum.b += ((p >> 16) & 0xff) * alpha
						sum.a += alpha
					}
				}
				p: u32
				if sum.a > 0 {
					p = (sum.r / sum.a) | (sum.g / sum.a) << 8 | (sum.b / sum.a) << 16
				}
				texels[y * w + x] = p | ((sum.a + 2) / 4) << 24
			}
		}
		texture.levels[l] = level_of(w, h, texels)
	}
	return
}

@(private)
level_of :: proc(width, height: i32, texels: []u32) -> Level {
	power_of_two :: proc(n: i32) -> bool {
		return n > 1 && n & (n - 1) == 0
	}
	return {
		width = width,
		height = height,
		wrap_x = power_of_two(width) ? u32(width - 1) : 0,
		wrap_y = power_of_two(height) ? u32(height - 1) : 0,
		texels = texels,
	}
}
