package weapon

import "core:math"
import "core:slice"

// The glass of a sight that shows its magnified picture in its own lens: its
// shape, a round disc or the user's model, and what is drawn over the
// picture. The preview draws what lens_over gives; the game's shader
// (toolgun_scope.shader) works out the same.

Reticle :: enum u8 {
	// By the sight's effect: posts and fine lines, or a dot alone.
	Standard,
	Dot,
	Cross,
	Mil_Dots,
	Circle,
	Chevron,
	Image,
}

RETICLES := [Reticle][2]string {
	.Standard = {"standard", "Standard"},
	.Dot      = {"dot", "Dot"},
	.Cross    = {"cross", "Fine cross"},
	.Mil_Dots = {"mil-dots", "Mil dots"},
	.Circle   = {"circle", "Circle"},
	.Chevron  = {"chevron", "Chevron"},
	.Image    = {"image", "Own image"},
}

Lens_Look :: struct {
	reticle: Reticle,
	// The user's picture of a reticle, drawn where it is not transparent.
	image:   string,
	// Against the standard ones.
	size:    f32,
	line:    f32,
	// How dark the edge is: 0 clear, 1 as a scope's, up to 2 closing in.
	rim:     f32,
	// What the glass lets through of red, green and blue.
	tint:    Vec3,
}

LENS_LOOK :: Lens_Look{size = 1, line = 1, rim = 1, tint = {1, 1, 1}}

// The outline of a lens within its square: half its width and height against
// the greater of them, and how square it is, 2 for an ellipse.
Lens_Shape :: struct {
	half:   Vec2,
	square: f32,
}

LENS_ROUND :: Lens_Shape{{1, 1}, 2}

Lens_Model :: struct {
	// In the plane across the gun, an inch from its middle to its farthest
	// side, facing the eye behind it; the picture laid straight across it.
	mesh:  Tri_Mesh,
	shape: Lens_Shape,
}

@(private = "file")
lens_mesh :: proc(positions: []Vec3, indices: []i32, normals: []Vec3) -> Tri_Mesh {
	uvs := make([]Vec2, len(indices))
	for v, k in indices {
		p := positions[v]
		// Seen from behind the gun: left is +Y.
		uvs[k] = {0.5 - p.y * 0.5, 0.5 - p.z * 0.5}
	}
	mesh := Tri_Mesh {
		positions         = positions,
		indices           = indices,
		vertex_bone       = make([]i32, len(positions)),
		triangle_part     = make([]i32, len(indices) / 3),
		part_names        = slice.clone([]string{"lens"}),
		corner_normals    = normals,
		corner_uvs        = uvs,
		triangle_material = make([]i32, len(indices) / 3),
	}
	box := BOUNDS_EMPTY
	for p in positions {
		box = b_add(box, p)
	}
	mesh.bounds = box
	return mesh
}

lens_disc :: proc(allocator := context.allocator) -> Lens_Model {
	context.allocator = allocator
	SIDES :: 64
	positions := make([]Vec3, SIDES + 1)
	indices := make([]i32, SIDES * 3)
	normals := make([]Vec3, SIDES * 3)
	for i in 0 ..< SIDES {
		sin, cos := math.sincos(2 * math.PI * f32(i) / SIDES)
		positions[i + 1] = {0, cos, sin}
		for v, k in ([3]i32{0, i32((i + 1) % SIDES) + 1, i32(i) + 1}) {
			indices[i * 3 + k] = v
			normals[i * 3 + k] = {-1, 0, 0}
		}
	}
	return {lens_mesh(positions, indices, normals), LENS_ROUND}
}

// A user's model as a lens: its thinnest way along the gun, its farthest
// side an inch from its middle, every face towards the eye.
lens_from_mesh :: proc(mesh: Tri_Mesh, allocator := context.allocator) -> (lens: Lens_Model, error: string) {
	context.allocator = allocator
	used := BOUNDS_EMPTY
	for i in mesh.indices {
		used = b_add(used, mesh.positions[i])
	}
	if len(mesh.indices) < 3 {
		return {}, "it has no faces"
	}
	size := b_size(used)
	turn := QUAT_IDENTITY
	switch {
	case size.x <= size.y && size.x <= size.z:
	case size.y <= size.z:
		turn = axis_angle(UNIT_Z, -math.PI / 2)
	case:
		// Lying flat: its top towards the eye, its front upwards.
		turn = q_mul(axis_angle(UNIT_Y, -math.PI / 2), axis_angle(UNIT_Z, -math.PI / 2))
	}
	positions := make([]Vec3, len(mesh.positions))
	box := BOUNDS_EMPTY
	for p, i in mesh.positions {
		positions[i] = rotate(turn, p)
	}
	for i in mesh.indices {
		box = b_add(box, positions[i])
	}
	size = b_size(box)
	reach := max(size.y, size.z) * 0.5
	if reach < 1e-6 || min(size.y, size.z) < reach * 0.02 {
		return {}, "it has no width to show a picture on"
	}
	middle := b_center(box)
	middle.x = box.max.x
	for &p in positions {
		p = (p - middle) / reach
	}
	indices := make([]i32, len(mesh.indices))
	normals := make([]Vec3, len(mesh.indices))
	area: [2]f32
	for t in 0 ..< len(indices) / 3 {
		a, b, c := mesh.indices[t * 3], mesh.indices[t * 3 + 1], mesh.indices[t * 3 + 2]
		n := cross(positions[b] - positions[a], positions[c] - positions[a])
		area[n.x > 0 ? 1 : 0] += abs(n.x) * 0.5
		if n.x > 0 {
			b, c = c, b
			n = -n
		}
		n = length_sq(n) > 1e-16 ? normalize(n) : Vec3{-1, 0, 0}
		for v, k in ([3]i32{a, b, c}) {
			indices[t * 3 + k], normals[t * 3 + k] = v, n
		}
	}
	lens.mesh = lens_mesh(positions, indices, normals)
	half := Vec2{size.y, size.z} * 0.5 / reach
	lens.shape = {half, lens_squareness(max(area[0], area[1]) / (4 * half.x * half.y))}
	return
}

// The power of the rounded square that fills this share of its box: 2 for an
// ellipse's pi/4.
@(private = "file")
lens_squareness :: proc(filled: f32) -> f32 {
	fill :: proc(n: f32) -> f32 {
		return f32(math.pow(math.gamma(f64(1 + 1 / n)), 2) / math.gamma(f64(1 + 2 / n)))
	}
	if abs(filled - math.PI / 4) < 0.012 {
		return 2
	}
	low, high := f32(1), f32(16)
	for _ in 0 ..< 24 {
		middle := (low + high) * 0.5
		if fill(middle) < filled {
			low = middle
		} else {
			high = middle
		}
	}
	return (low + high) * 0.5
}

// How far out in the lens a point is, 1 at its edge.
lens_out :: proc(shape: Lens_Shape, p: Vec2) -> f32 {
	a := Vec2{abs(p.x) / shape.half.x, abs(p.y) / shape.half.y}
	if shape.square == 2 {
		return math.sqrt(a.x * a.x + a.y * a.y)
	}
	return math.pow(math.pow(a.x, shape.square) + math.pow(a.y, shape.square), 1 / shape.square)
}

// What is drawn over the picture at a point of the lens (its radii, right
// and down from the middle): a colour already weighed by its cover, and the
// cover. pixel is a pixel of the screen in the lens's radii.
lens_over_at :: proc(part: Attachment, shape: Lens_Shape, image: Picture, p: Vec2, pixel: f32) -> (over: [4]f32) {
	look := part.look
	size, line := max(look.size, 0.01), look.line
	edge :: proc(half, distance, pixel: f32) -> f32 {
		return clamp((half - distance) / pixel + 0.5, 0, 1)
	}
	put :: proc(over: ^[4]f32, color: Vec3, cover: f32) {
		over.rgb = over.rgb * (1 - cover) + color * cover
		over.a = over.a * (1 - cover) + cover
	}
	thin :: proc(half, line, pixel: f32) -> f32 {return max(half * line, pixel * 0.5)}
	a := Vec2{abs(p.x), abs(p.y)}
	along, across := max(a.x, a.y), min(a.x, a.y)
	out := math.sqrt(p.x * p.x + p.y * p.y)
	style := look.reticle
	black: f32
	color: f32
	spot := true
	switch style {
	case .Standard:
		if part.effect == .Cross && along >= 0.03 * size {
			black = edge(thin(along > 0.5 * size ? 0.014 : 0.0035, line, pixel), across, pixel)
		}
	case .Dot:
	case .Cross:
		if along >= 0.03 * size {
			black = edge(thin(0.0035, line, pixel), across, pixel)
		}
	case .Mil_Dots:
		if along >= 0.03 * size {
			black = edge(thin(along > 0.55 * size ? 0.014 : 0.0035, line, pixel), across, pixel)
		}
		step := math.round(along / (0.1 * size))
		if step >= 1 && step <= 5 {
			from := Vec2{along - step * 0.1 * size, across}
			black = max(black, edge(max(0.012 * line, pixel), math.sqrt(from.x * from.x + from.y * from.y), pixel))
		}
	case .Circle:
		color = edge(thin(0.008, line, pixel), abs(out - 0.35 * size), pixel)
	case .Chevron:
		spot = false
		if p.y > -0.02 * size && p.y < 0.17 * size {
			color = edge(thin(0.011, line, pixel), abs(a.x - p.y) * 0.7071, pixel)
		}
	case .Image:
		spot = false
		uv := p / size * 0.5 + 0.5
		if image.width > 0 && uv.x >= 0 && uv.x < 1 && uv.y >= 0 && uv.y < 1 {
			c := lens_sample(image, uv)
			put(&over, c.rgb, c.a)
		}
	}
	put(&over, {0, 0, 0}, black * 0.95)
	if spot {
		color = max(color, edge(max(0.014 * size, pixel), out, pixel))
	}
	put(&over, part.color, color)
	// The edge of what the eye sees.
	dark := clamp(look.rim, 0, 1)
	in_by := clamp(look.rim - 1, 0, 1) * 0.45
	far := lens_out(shape, p)
	shade := 1 - math.smoothstep(0.84 - in_by, 0.98 - in_by * 0.7, far)
	shade *= 1 - math.smoothstep(0.75 - in_by, 1 - in_by * 0.7, far)
	put(&over, {0, 0, 0}, (1 - shade) * dark)
	return
}

@(private = "file")
lens_sample :: proc(image: Picture, uv: Vec2) -> [4]f32 {
	at := uv * Vec2{f32(image.width), f32(image.height)} - 0.5
	x, y := math.floor(at.x), math.floor(at.y)
	fx, fy := at.x - x, at.y - y
	sum: [4]f32
	for dy in 0 ..< 2 {
		for dx in 0 ..< 2 {
			i := (clamp(int(y) + dy, 0, image.height - 1) * image.width + clamp(int(x) + dx, 0, image.width - 1)) * 4
			w := (dx == 0 ? 1 - fx : fx) * (dy == 0 ? 1 - fy : fy)
			alpha := f32(image.pixels[i + 3]) / 255
			sum += {f32(image.pixels[i]) / 255 * alpha, f32(image.pixels[i + 1]) / 255 * alpha, f32(image.pixels[i + 2]) / 255 * alpha, alpha} * w
		}
	}
	return sum.a > 0 ? {sum.r / sum.a, sum.g / sum.a, sum.b / sum.a, sum.a} : {}
}

// All of it as a picture, RGBA weighed by its cover, side by side pixels.
lens_over :: proc(part: Attachment, shape: Lens_Shape, image: Picture, side: int, pixel: f32, allocator := context.allocator) -> []u8 {
	out := make([]u8, side * side * 4, allocator)
	for y in 0 ..< side {
		for x in 0 ..< side {
			p := (Vec2{f32(x), f32(y)} + 0.5) / f32(side) * 2 - 1
			over := lens_over_at(part, shape, image, p, pixel)
			for k in 0 ..< 4 {
				out[(y * side + x) * 4 + k] = u8(clamp(over[k], 0, 1) * 255 + 0.5)
			}
		}
	}
	return out
}

// ---- night vision ---------------------------------------------------------------------------------

Night_Style :: enum u8 {
	Off,
	Green,
	White,
	Amber,
	// The user's own colour, or picture of a ramp from dark to bright.
	Own,
	Image,
}

NIGHT_STYLES := [Night_Style][2]string {
	.Off   = {"off", "Off"},
	.Green = {"green", "Green"},
	.White = {"white", "White"},
	.Amber = {"amber", "Amber"},
	.Own   = {"own", "Own colour"},
	.Image = {"image", "Own ramp"},
}

// How a lens brightens the dark: the picture's light, raised and drawn in
// one colour or along a ramp.
Night_Vision :: struct {
	style:      Night_Style,
	color:      Vec3,
	// Times the light there is.
	brightness: f32,
	// 1 as it is, more parts dark from bright.
	contrast:   f32,
	// 0 clean to 1.
	grain:      f32,
	image:      string,
}

// A style's own numbers.
night_style :: proc(style: Night_Style) -> Night_Vision {
	n := Night_Vision{style, {1, 1, 1}, 24, 1.15, 0.25, ""}
	#partial switch style {
	case .Off, .Green: n.color = {0.22, 1, 0.3}
	case .White: n.color, n.grain = {0.72, 0.9, 1}, 0.18
	case .Amber: n.color = {1, 0.62, 0.16}
	}
	return n
}

// Colour of light (linear) seen through night vision, noise from -0.5 to 0.5.
night_seen :: proc(n: Night_Vision, ramp: Picture, light: Vec3, noise: f32) -> Vec3 {
	if n.style == .Off {
		return light
	}
	lit := max(light.x * 0.2126 + light.y * 0.7152 + light.z * 0.0722, 0) * n.brightness
	v := math.sqrt(lit / (1 + lit))
	v = clamp((v - 0.5) * n.contrast + 0.5, 0, 1)
	v = clamp(v + noise * n.grain, 0, 1)
	if n.style == .Image && ramp.width > 0 {
		c := lens_sample(ramp, ramp.width >= ramp.height ? {v, 0.5} : {0.5, 1 - v})
		linear :: proc(x: f32) -> f32 {return x <= 0.04045 ? x / 12.92 : math.pow((x + 0.055) / 1.055, 2.4)}
		return {linear(c.r), linear(c.g), linear(c.b)}
	}
	return n.color * v * v
}
