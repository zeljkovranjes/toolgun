package weapon

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:slice"
import "core:strconv"
import "core:strings"

// The weapon's two pictures in a game: the spawn menu's, and the icon of the
// inventory and the kill feed. Each is the weapon drawn from its side, or a
// picture of the user's own, framed by hand.

Thumbnail_Kind :: enum u8 {
	Menu,
	Icon,
}

// Pixels: the spawn menu's square, and the 2:1 of s&box's weapon icons.
THUMBNAIL_SIZES := [Thumbnail_Kind][2]int{.Menu = {512, 512}, .Icon = {512, 256}}

Thumbnail_Value :: enum u8 {
	Turn,
	Tilt,
	Roll,
	Zoom,
	Across,
	Up,
	Light,
	White,
}

Thumbnail_View :: [Thumbnail_Value]f32

Thumbnail_Info :: struct {
	key, label, unit: string,
	low, high:        f32,
	// It turns the weapon, which a picture of one's own does not have.
	weapon:           bool,
}

THUMBNAIL_VALUES := [Thumbnail_Value]Thumbnail_Info {
	.Turn   = {"turn", "Turn", "°", -180, 180, true},
	.Tilt   = {"tilt", "Tilt", "°", -85, 85, true},
	.Roll   = {"roll", "Roll", "°", -180, 180, false},
	.Zoom   = {"zoom", "Zoom", "×", 0.25, 4, false},
	.Across = {"across", "Slide right", "", -1, 1, false},
	.Up     = {"up", "Slide up", "", -1, 1, false},
	.Light  = {"light", "Brightness", "×", 0.2, 3, false},
	// White line art, as s&box's own weapon icons are.
	.White  = {"white", "White, like s&box's icons", "", 0, 1, true},
}

// Seen from the weapon's left, its muzzle to the left, as s&box's own are.
THUMBNAIL_DEFAULTS := [Thumbnail_Kind]Thumbnail_View {
	.Menu = {.Turn = 62, .Tilt = 12, .Roll = 30, .Zoom = 1, .Across = 0, .Up = 0, .Light = 1, .White = 0},
	.Icon = {.Turn = 90, .Tilt = 0, .Roll = 0, .Zoom = 1, .Across = 0, .Up = 0, .Light = 1, .White = 1},
}

Thumbnail :: struct {
	// The user's own picture; "" draws the weapon.
	image: string,
	views: [Thumbnail_Kind]Thumbnail_View,
}

THUMBNAIL_AUTO := Thumbnail{"", THUMBNAIL_DEFAULTS}

// RGBA, straight alpha, rows from the top.
Picture :: struct {
	width, height: int,
	pixels:        []u8,
}

thumbnail_clean :: proc(value: Thumbnail_Value, v: f32) -> f32 {
	info := THUMBNAIL_VALUES[value]
	return value == .White ? math.round(clamp(v, 0, 1)) : clamp(v, info.low, info.high)
}

// "turn=90,zoom=1.2": a picture's framing, as the command line takes it.
thumbnail_parse :: proc(text: string, view: ^Thumbnail_View) -> (error: string) {
	next: for part in strings.split(text, ",", context.temp_allocator) {
		at := strings.index_byte(part, '=')
		if at > 0 {
			key, given := strings.trim_space(part[:at]), strings.trim_space(part[at + 1:])
			for info, value in THUMBNAIL_VALUES {
				if !strings.equal_fold(info.key, key) {
					continue
				}
				v, ok := strconv.parse_f32(given)
				if value == .White && (given == "on" || given == "off") {
					v, ok = given == "on" ? 1 : 0, true
				}
				if !ok || v < info.low || v > info.high {
					return fmt.tprintf("%s is a number from %v to %v, not '%s'", info.key, info.low, info.high, given)
				}
				view[value] = thumbnail_clean(value, v)
				continue next
			}
		}
		names := make([dynamic]string, context.temp_allocator)
		for info in THUMBNAIL_VALUES {
			append(&names, info.key)
		}
		return fmt.tprintf("'%s' is not one of %s and its value", strings.trim_space(part), strings.join(names[:], ", ", context.temp_allocator))
	}
	return ""
}

// The camera's axes for a view: where it looks, its right and its up.
thumbnail_axes :: proc(view: Thumbnail_View) -> (forward, right, up: Vec3) {
	turn, tilt, roll := rad(view[.Turn]), rad(view[.Tilt]), rad(view[.Roll])
	forward = -Vec3{math.cos(tilt) * math.cos(turn), math.cos(tilt) * math.sin(turn), math.sin(tilt)}
	level := linalg.normalize(linalg.cross(forward, Vec3{0, 0, 1}))
	above := linalg.cross(level, forward)
	return forward, level * math.cos(roll) + above * math.sin(roll), above * math.cos(roll) - level * math.sin(roll)
}

// That camera as a rotation in the engine: X ahead, Y left, Z up.
thumbnail_rotation :: proc(view: Thumbnail_View) -> Quat {
	forward, right, up := thumbnail_axes(view)
	m: matrix[3, 3]f32
	m[0], m[1], m[2] = forward, -right, up
	q := linalg.quaternion_from_matrix3_f32(m)
	return q_normalize(quat(imag(q), jmag(q), kmag(q), real(q)))
}

@(private = "file")
SAMPLES :: 3
// Left free around the weapon, as a share of the picture.
THUMBNAIL_PADDING :: f32(0.06)

// The weapon drawn: its triangles with their materials' colour images (one
// per scene material, width 0 without), lit from above the camera.
thumbnail_render :: proc(mesh: ^Tri_Mesh, triangles: []int, images: []Picture, view: Thumbnail_View, width, height: int, allocator := context.allocator) -> Picture {
	w, h := width * SAMPLES, height * SAMPLES
	forward, right, up := thumbnail_axes(view)
	low, high := [2]f32{F32_MAX, F32_MAX}, [2]f32{-F32_MAX, -F32_MAX}
	for t in triangles {
		for k in 0 ..< 3 {
			p := mesh.positions[mesh.indices[t * 3 + k]]
			at := [2]f32{linalg.dot(p, right), linalg.dot(p, up)}
			low, high = linalg.min(low, at), linalg.max(high, at)
		}
	}
	color := make([][4]f32, w * h, context.temp_allocator)
	depth := make([]f32, w * h, context.temp_allocator)
	normals := make([]Vec3, w * h, context.temp_allocator)
	slice.fill(depth, F32_MAX)
	if low.x > high.x {
		return {width, height, make([]u8, width * height * 4, allocator)}
	}
	size := linalg.max(high - low, [2]f32{1e-3, 1e-3})
	room := [2]f32{f32(w), f32(h)} * (1 - 2 * THUMBNAIL_PADDING)
	scale := min(room.x / size.x, room.y / size.y) * view[.Zoom]
	middle := (low + high) * 0.5
	origin := [2]f32{f32(w) * (0.5 + view[.Across]), f32(h) * (0.5 - view[.Up])}
	key := linalg.normalize(-forward * 0.55 + up * 0.75 - right * 0.35)
	for t in triangles {
		corner: [3][2]f32
		away: [3]f32
		p: [3]Vec3
		for k in 0 ..< 3 {
			p[k] = mesh.positions[mesh.indices[t * 3 + k]]
			corner[k] = origin + {(linalg.dot(p[k], right) - middle.x) * scale, -(linalg.dot(p[k], up) - middle.y) * scale}
			away[k] = linalg.dot(p[k], forward)
		}
		area := (corner[1].x - corner[0].x) * (corner[2].y - corner[0].y) - (corner[2].x - corner[0].x) * (corner[1].y - corner[0].y)
		if abs(area) < 1e-9 {
			continue
		}
		flat := linalg.normalize0(linalg.cross(p[1] - p[0], p[2] - p[0]))
		image: ^Picture
		if mesh.triangle_material != nil {
			// One pixel is a plain colour, which needs no coordinates.
			if m := int(mesh.triangle_material[t]); m >= 0 && m < len(images) && images[m].width > 0 && (mesh.corner_uvs != nil || images[m].width * images[m].height == 1) {
				image = &images[m]
			}
		}
		x0 := max(int(math.floor(min(corner[0].x, corner[1].x, corner[2].x))), 0)
		x1 := min(int(math.ceil(max(corner[0].x, corner[1].x, corner[2].x))), w - 1)
		y0 := max(int(math.floor(min(corner[0].y, corner[1].y, corner[2].y))), 0)
		y1 := min(int(math.ceil(max(corner[0].y, corner[1].y, corner[2].y))), h - 1)
		for y in y0 ..= y1 {
			for x in x0 ..= x1 {
				at := [2]f32{f32(x) + 0.5, f32(y) + 0.5}
				b := ((at.x - corner[0].x) * (corner[2].y - corner[0].y) - (corner[2].x - corner[0].x) * (at.y - corner[0].y)) / area
				c := ((corner[1].x - corner[0].x) * (at.y - corner[0].y) - (at.x - corner[0].x) * (corner[1].y - corner[0].y)) / area
				a := 1 - b - c
				if a < 0 || b < 0 || c < 0 {
					continue
				}
				i := y * w + x
				z := a * away[0] + b * away[1] + c * away[2]
				if z >= depth[i] {
					continue
				}
				base := [3]f32{0.2, 0.2, 0.21}
				if image != nil {
					uv: [2]f32
					if mesh.corner_uvs != nil {
						uv = a * mesh.corner_uvs[t * 3] + b * mesh.corner_uvs[t * 3 + 1] + c * mesh.corner_uvs[t * 3 + 2]
					}
					texel := picture_at(image, uv)
					// A cut-out's hole; paint with see-through edges stays.
					if texel.a < 0.1 {
						continue
					}
					base = texel.rgb * texel.rgb
				}
				n := flat
				if mesh.corner_normals != nil {
					n = linalg.normalize0(a * mesh.corner_normals[t * 3] + b * mesh.corner_normals[t * 3 + 1] + c * mesh.corner_normals[t * 3 + 2])
					if n == {} {
						n = flat
					}
				}
				// Either side of a thin sheet faces the camera.
				if linalg.dot(n, forward) > 0 {
					n = -n
				}
				depth[i], normals[i] = z, n
				lit := 0.45 + 1.4 * max(linalg.dot(n, key), 0) + 0.25 * math.pow(max(linalg.dot(n, linalg.normalize(key - forward)), 0), 24)
				color[i] = {base.r * lit, base.g * lit, base.b * lit, 1}
			}
		}
	}
	if view[.White] > 0 {
		sketch(color, depth, normals, forward, up, w, h, scale)
	}
	return thumbnail_reduce(color, view[.Light], width, height, allocator)
}

// White line art out of the drawn weapon: its outline and creases, its
// surfaces towards the light filled, those half in it hatched.
@(private = "file")
sketch :: proc(color: [][4]f32, depth: []f32, normals: []Vec3, forward, up: Vec3, w, h: int, scale: f32) {
	light := linalg.normalize(up * 0.9 - forward * 0.35)
	lit := make([]f32, len(color), context.temp_allocator)
	order := make([dynamic]f32, 0, len(color) / 4, context.temp_allocator)
	for c, i in color {
		if c.a > 0 {
			lit[i] = linalg.dot(normals[i], light)
			append(&order, lit[i])
		}
	}
	if len(order) == 0 {
		return
	}
	slice.sort(order[:])
	bright, half := order[len(order) * 72 / 100], order[len(order) * 42 / 100]
	white := make([]bool, len(color), context.temp_allocator)
	EDGE :: 2
	OUTLINE :: 5
	for y in 0 ..< h {
		for x in 0 ..< w {
			i := y * w + x
			if color[i].a == 0 {
				continue
			}
			switch {
			case lit[i] > bright + 1e-4:
				white[i] = true
			case lit[i] > half + 1e-4:
				white[i] = (x + y * 5) % 30 < 11
			}
			// A crease, or one part in front of another.
			for o in ([2][2]int{{EDGE, 0}, {0, EDGE}}) {
				if x + o.x >= w || y + o.y >= h {
					continue
				}
				j := (y + o.y) * w + x + o.x
				if color[j].a > 0 && (abs(depth[i] - depth[j]) * scale > 14 || linalg.dot(normals[i], normals[j]) < 0.6) {
					white[i], white[j] = true, true
				}
			}
		}
	}
	covered := make([]bool, len(color), context.temp_allocator)
	for c, i in color {
		covered[i] = c.a > 0
	}
	for y in 0 ..< h {
		for x in 0 ..< w {
			i := y * w + x
			if !covered[i] {
				continue
			}
			rim := false
			for o in ([4][2]int{{1, 0}, {-1, 0}, {0, 1}, {0, -1}}) {
				a, b := x + o.x, y + o.y
				rim ||= a < 0 || b < 0 || a >= w || b >= h || !covered[b * w + a]
			}
			if !rim {
				continue
			}
			for dy in -OUTLINE ..= OUTLINE {
				for dx in -OUTLINE ..= OUTLINE {
					a, b := x + dx, y + dy
					if dx * dx + dy * dy <= OUTLINE * OUTLINE && a >= 0 && b >= 0 && a < w && b < h {
						white[b * w + a] = true
					}
				}
			}
		}
	}
	for on, i in white {
		color[i] = on ? {1, 1, 1, 1} : {}
	}
}

// A picture of the user's own, whole in the frame at zoom 1.
thumbnail_fit :: proc(source: Picture, view: Thumbnail_View, width, height: int, allocator := context.allocator) -> Picture {
	source := source
	w, h := width * SAMPLES, height * SAMPLES
	color := make([][4]f32, w * h, context.temp_allocator)
	scale := min(f32(w) / f32(source.width), f32(h) / f32(source.height)) * view[.Zoom]
	origin := [2]f32{f32(w) * (0.5 + view[.Across]), f32(h) * (0.5 - view[.Up])}
	cos, sin := math.cos(rad(view[.Roll])), math.sin(rad(view[.Roll]))
	for y in 0 ..< h {
		for x in 0 ..< w {
			d := ([2]f32{f32(x) + 0.5, f32(y) + 0.5} - origin) / scale
			at := [2]f32{d.x * cos - d.y * sin, d.x * sin + d.y * cos} / {f32(source.width), f32(source.height)} + 0.5
			if at.x < 0 || at.y < 0 || at.x >= 1 || at.y >= 1 {
				continue
			}
			c := picture_at(&source, at)
			color[y * w + x] = {c.r * c.r * c.a, c.g * c.g * c.a, c.b * c.b * c.a, c.a}
		}
	}
	return thumbnail_reduce(color, view[.Light], width, height, allocator)
}

// The samples averaged into the picture: linear, premultiplied colour in.
@(private = "file")
thumbnail_reduce :: proc(color: [][4]f32, light: f32, width, height: int, allocator := context.allocator) -> Picture {
	out := Picture{width, height, make([]u8, width * height * 4, allocator)}
	w := width * SAMPLES
	for y in 0 ..< height {
		for x in 0 ..< width {
			sum: [4]f32
			for dy in 0 ..< SAMPLES {
				for dx in 0 ..< SAMPLES {
					sum += color[(y * SAMPLES + dy) * w + x * SAMPLES + dx]
				}
			}
			if sum.a <= 0 {
				continue
			}
			at := (y * width + x) * 4
			for c in 0 ..< 3 {
				out.pixels[at + c] = u8(clamp(math.sqrt(sum[c] / sum.a * light) * 255 + 0.5, 0, 255))
			}
			out.pixels[at + 3] = u8(clamp(sum.a / (SAMPLES * SAMPLES) * 255 + 0.5, 0, 255))
		}
	}
	return out
}

@(private = "file")
picture_at :: #force_inline proc(p: ^Picture, uv: [2]f32) -> [4]f32 {
	x := clamp(int((uv.x - math.floor(uv.x)) * f32(p.width)), 0, p.width - 1)
	y := clamp(int((uv.y - math.floor(uv.y)) * f32(p.height)), 0, p.height - 1)
	at := (y * p.width + x) * 4
	return {f32(p.pixels[at]), f32(p.pixels[at + 1]), f32(p.pixels[at + 2]), f32(p.pixels[at + 3])} / 255
}

// ---- the category -----------------------------------------------------------------------------

// Where Facepunch's sandbox lists weapons in its spawn menu.
CATEGORIES := [3]string{"Weapon", "Weapon/Melee", "Weapon/Utility"}

category_stock :: proc(t: Weapon_Type) -> string {
	return t == .Melee || t == .Unarmed ? "Weapon/Melee" : "Weapon"
}

setup_category :: proc(s: ^Weapon_Setup) -> string {
	return s.category != "" ? s.category : category_stock(s.type)
}

// A category as the spawn menu reads it: parts between slashes, none empty.
category_clean :: proc(text: string, allocator := context.allocator) -> string {
	parts := make([dynamic]string, context.temp_allocator)
	for part in strings.split(text, "/", context.temp_allocator) {
		if p := strings.trim_space(part); p != "" {
			append(&parts, p)
		}
	}
	return strings.join(parts[:], "/", allocator)
}

// The inventory's slot, the place in it and the worth of s&box's own weapon
// of the type: which group of the inventory bar it sits in.
inventory_place :: proc(t: Weapon_Type) -> (slot, order, value: int) {
	switch t {
	case .Pistol: return 1, 2, 2
	case .Revolver: return 1, 3, 2
	case .Smg: return 2, 0, 10
	case .Shotgun: return 3, 0, 10
	case .Sniper: return 3, 1, 5
	case .Launcher: return 4, 1, 2
	case .Melee: return 0, 0, 1
	case .Throwable: return 4, 0, 2
	case .Unarmed: return 0, 1, 0
	case .Rifle, .Item, .Custom:
	}
	return 2, 1, 10
}
