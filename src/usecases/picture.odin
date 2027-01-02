// One picture of a model from the front and the side, drawn without a window by
// the renderer the films are made with: the bones inside its skin and what they
// are called, a ragdoll's bodies, or the pieces a cut leaves. What the numbers of
// a rig do not say, such as a head that sits in the tail, is seen at once.
package usecases

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:path/filepath"
import "core:slice"
import "core:strings"

import "../domain"
import "../formats/model"
import "../formats/texture"
import "../formats/vmdl"
import "../gui/raster"

// A mesh as it is drawn: where to, and in which colour. Faces of a material of
// inside on are those a cut made.
@(private)
Picture_Part :: struct {
	mesh:   domain.Mesh,
	move:   [3]f32,
	color:  [3]f32,
	inside: int,
}

// A bone, a body or a piece with its name. from is -1 for one that hangs from
// nothing.
@(private)
Picture_Point :: struct {
	name: string,
	at:   [3]f32,
	from: int,
	side: domain.Side,
}

@(private)
Picture :: struct {
	title:             string,
	parts:             []Picture_Part,
	points:            []Picture_Point,
	up, forward, left: [3]f32,
	// How much of the skin is left to see: its points lie in it.
	skin:              f32,
}

@(private = "file")
WIDTH :: 1600
@(private = "file")
HEIGHT :: 900
@(private = "file")
LETTERS :: 15
@(private = "file")
FINER :: 2
@(private = "file")
BACK := [3]u8{54, 58, 66}
@(private = "file")
SIDE_COLORS := [domain.Side][3]u8{.None = {250, 226, 120}, .Left = {120, 200, 255}, .Right = {255, 158, 110}}

// Draws it and writes the PNG, with the folders it is to be in.
@(private)
picture_write :: proc(s: Services, p: Picture, path: string) -> (error: string) {
	if !strings.equal_fold(filepath.ext(path), ".png") {
		return fmt.aprintf("%s: the picture is a .png", path)
	}
	frame := model.Image{width = WIDTH, height = HEIGHT, pixels = make([]u8, WIDTH * HEIGHT * 4, context.temp_allocator)}
	for i := 0; i < len(frame.pixels); i += 4 {
		frame.pixels[i], frame.pixels[i + 1], frame.pixels[i + 2], frame.pixels[i + 3] = BACK.r, BACK.g, BACK.b, 255
	}
	picture_draw(p, frame)
	data := texture.encode_png(frame, allocator = context.temp_allocator, rgb = true)
	if !write_bytes(s, s.files.absolute_path(path, context.temp_allocator), data) {
		return fmt.aprintf("cannot write %s", path)
	}
	return ""
}

@(private = "file")
picture_draw :: proc(p: Picture, frame: model.Image) {
	context.allocator = context.temp_allocator
	corners, faces := 0, 0
	for part in p.parts {
		corners += len(part.mesh.positions)
		faces += len(part.mesh.indices) / 3
	}
	positions, normals := make([][3]f32, corners), make([][3]f32, corners)
	tints := make([][4]f32, corners)
	drawn := raster.Mesh {
		screen    = make([][3]f32, corners),
		color     = make([][4]f32, corners),
		uv        = make([][2]f32, corners),
		triangles = make([][3]i32, faces),
		material  = make([]u16, faces),
		materials = make([]raster.Material, 1),
	}
	drawn.materials[0].two_sided = true
	at, face := 0, 0
	for part in p.parts {
		m := part.mesh
		smooth_normals(m.positions, m.indices, normals[at:][:len(m.positions)])
		for q, i in m.positions {
			positions[at + i] = q + part.move
			tints[at + i] = {part.color.r, part.color.g, part.color.b, 1}
		}
		for i := 0; i + 2 < len(m.indices); i += 3 {
			drawn.triangles[face] = {i32(at) + i32(m.indices[i]), i32(at) + i32(m.indices[i + 1]), i32(at) + i32(m.indices[i + 2])}
			face += 1
		}
		for range in m.parts {
			if part.inside > 0 && range.material >= part.inside {
				for c in m.indices[min(range.first, len(m.indices)):min(range.first + range.count, len(m.indices))] {
					tints[at + int(c)] = {.55, .1, .09, 1}
				}
			}
		}
		at += len(m.positions)
	}

	// Both views at one scale, each between two columns of names.
	views := [2][3][3]f32{{p.left, p.up, p.forward}, {-p.forward, p.up, p.left}}
	low, high: [2][2]f32
	longest := 0
	for v in p.points {
		longest = max(longest, len(v.name))
	}
	column := f32(longest) * film_letter(LETTERS) + 34
	wide, tall: f32
	for rows, k in views {
		low[k], high[k] = max(f32), min(f32)
		for q in positions {
			on := [2]f32{linalg.dot(rows[0], q), linalg.dot(rows[1], q)}
			low[k], high[k] = linalg.min(low[k], on), linalg.max(high[k], on)
		}
		for v in p.points {
			on := [2]f32{linalg.dot(rows[0], v.at), linalg.dot(rows[1], v.at)}
			low[k], high[k] = linalg.min(low[k], on), linalg.max(high[k], on)
		}
		wide += high[k].x - low[k].x
		tall = max(tall, high[k].y - low[k].y)
	}
	scale := min((WIDTH - 4 * column - 40) / max(wide, 1e-6), (HEIGHT - 7 * LETTERS) / max(tall, 1e-6))
	spare := (WIDTH - 4 * column - wide * scale) / 2
	pool: raster.Pool
	raster.pool_init(&pool, runtime.heap_allocator())
	defer raster.pool_destroy(&pool)
	glyphs := film_glyphs()
	left := 0
	for rows, k in views {
		across := k == 0 ? int((high[k].x - low[k].x) * scale + 2 * column + spare) : WIDTH - left
		origin := [2]f32{f32(across) / 2 - (low[k].x + high[k].x) / 2 * scale, HEIGHT - 2.6 * LETTERS + low[k].y * scale}
		for q, i in positions {
			drawn.screen[i] = {(origin.x + linalg.dot(rows[0], q) * scale) * FINER, (origin.y - linalg.dot(rows[1], q) * scale) * FINER, linalg.dot(rows[2], q)}
			n := [3]f32{linalg.dot(rows[0], normals[i]), linalg.dot(rows[1], normals[i]), linalg.dot(rows[2], normals[i])}
			drawn.color[i] = studio_light(n.z < 0 ? -n : n, tints[i])
		}
		panel := raster.Target {
			width  = across * FINER,
			height = HEIGHT * FINER,
			color  = make([]u32, across * HEIGHT * FINER * FINER),
			depth  = make([]f32, across * HEIGHT * FINER * FINER),
		}
		raster.draw(&pool, panel, drawn)
		for y in 0 ..< HEIGHT {
			for x in 0 ..< across {
				sum: [4]u32
				for v in 0 ..< FINER {
					for u in 0 ..< FINER {
						c := panel.color[(y * FINER + v) * panel.width + x * FINER + u]
						sum += {c & 0xff, c >> 8 & 0xff, c >> 16 & 0xff, c >> 24}
					}
				}
				if sum.a > 0 {
					share := f32(sum.a) / (255 * FINER * FINER)
					film_mix(frame, left + x, y, {u8(min(f32(sum.r) / f32(sum.a) * 255, 255)), u8(min(f32(sum.g) / f32(sum.a) * 255, 255)), u8(min(f32(sum.b) / f32(sum.a) * 255, 255))}, share * p.skin)
				}
			}
		}
		picture_points(p, frame, glyphs, rows, origin, scale, left, across, side = k == 1)
		film_text(glyphs, frame, f32(left) + LETTERS / 2, HEIGHT - 1.5 * LETTERS, LETTERS, k == 0 ? "front" : "side", {170, 176, 186})
		if k > 0 {
			for y in 0 ..< HEIGHT {
				film_mix(frame, left, y, {20, 22, 26}, 1)
			}
		}
		left += across
	}
	film_text(glyphs, frame, LETTERS / 2, LETTERS / 2, LETTERS, p.title, {240, 242, 246})
}

// The points of a view, the lines between them and their names: those left of the
// middle in a column on the left, the others on the right. From the side, what is
// on the far side is drawn faint and has no name, as it lies behind its twin.
@(private = "file")
picture_points :: proc(p: Picture, frame: model.Image, glyphs: Film_Glyphs, rows: [3][3]f32, origin: [2]f32, scale: f32, left, across: int, side: bool) {
	places := make([][2]f32, len(p.points))
	middle: f32
	for v, i in p.points {
		places[i] = {f32(left) + origin.x + linalg.dot(rows[0], v.at) * scale, origin.y - linalg.dot(rows[1], v.at) * scale}
		middle += places[i].x / f32(len(p.points))
	}
	paired := false
	for v in p.points {
		paired ||= v.side == .Left
	}
	far :: proc(v: Picture_Point, side, paired: bool) -> bool {
		return side && paired && v.side == .Right
	}
	for pass in 0 ..< 2 {
		for v, i in p.points {
			if far(v, side, paired) == (pass == 0) && v.from >= 0 {
				picture_line(frame, places[v.from], places[i], 2.4, SIDE_COLORS[v.side], pass == 0 ? .35 : .9)
			}
		}
	}
	columns: [2][dynamic]int
	for v, i in p.points {
		if far(v, side, paired) {
			continue
		}
		film_ring(frame, places[i], 2, 4, SIDE_COLORS[v.side], left, left + across)
		if v.name != "" {
			append(&columns[places[i].x < middle ? 0 : 1], i)
		}
	}
	for &list, k in columns {
		if len(list) == 0 {
			continue
		}
		context.user_ptr = &places
		slice.sort_by(list[:], proc(a, b: int) -> bool {
			places := (^[][2]f32)(context.user_ptr)^
			return places[a].y < places[b].y
		})
		// As near to their points as they go without lying on each other.
		top, bottom := f32(2.2 * LETTERS), f32(HEIGHT - 3 * LETTERS)
		step := min((bottom - top) / f32(len(list)), 1.25 * LETTERS)
		heights := make([]f32, len(list))
		for i, n in list {
			heights[n] = max(places[i].y - LETTERS / 2, n > 0 ? heights[n - 1] + step : top)
		}
		for n := len(list) - 1; n >= 0; n -= 1 {
			heights[n] = min(heights[n], n < len(list) - 1 ? heights[n + 1] - step : bottom)
		}
		letters := min(LETTERS, max(int(step), 8))
		for i, n in list {
			v := p.points[i]
			long := film_letter(letters) * f32(len(v.name))
			x := k == 0 ? f32(left) + 10 : f32(left + across) - 10 - long
			edge := [2]f32{k == 0 ? x + long + 4 : x - 4, heights[n] + f32(letters) / 2}
			picture_line(frame, edge, places[i], 1, {170, 176, 186}, .45)
			film_text(glyphs, frame, x, heights[n], letters, v.name, SIDE_COLORS[v.side])
		}
	}
}

@(private = "file")
picture_line :: proc(frame: model.Image, a, b: [2]f32, width: f32, color: [3]u8, share: f32) {
	low, high := linalg.min(a, b) - width - 1, linalg.max(a, b) + width + 1
	way := b - a
	square := max(linalg.dot(way, way), 1e-6)
	for y in max(int(low.y), 0) ..= min(int(high.y), frame.height - 1) {
		for x in max(int(low.x), 0) ..= min(int(high.x), frame.width - 1) {
			d := [2]f32{f32(x), f32(y)} + .5 - a
			off := linalg.length(d - way * clamp(linalg.dot(d, way) / square, 0, 1)) - width / 2
			if off < 1 {
				film_mix(frame, x, y, color, clamp(1 - off, 0, 1) * share)
			}
		}
	}
}

// ---- what is drawn --------------------------------------------------------------

@(private = "file")
SKIN := [3]f32{.5, .52, .56}

// A rig as it was made, before or without saving it.
rig_picture :: proc(s: Services, w: ^domain.Rig_Wizard, path: string) -> (error: string) {
	context.allocator = context.temp_allocator
	c := w.rig.adjusted != nil ? w.rig.adjusted : w.character
	parts := make([dynamic]Picture_Part)
	for m in c.meshes {
		if m.hidden || len(m.triangles) == 0 {
			continue
		}
		append(&parts, Picture_Part{mesh = {positions = m.vertices, indices = transmute([]u32)m.triangles}, color = SKIN})
	}
	low, size := creature_frame(c)
	points := make([]Picture_Point, len(w.rig.bones))
	for b, i in w.rig.bones {
		off := b.position.x - (low.x + size.x / 2)
		points[i] = {b.name, b.position, b.parent, abs(off) < .02 * max(size.x, size.y, size.z) ? .None : off > 0 ? .Left : .Right}
	}
	title := fmt.tprintf("%s: %s, %d bones. Blue is its left, orange its right", filepath.base(w.character.source_path), w.profile.name, len(points))
	return picture_write(s, {title = title, parts = parts[:], points = points, up = {0, 1, 0}, forward = {0, 0, 1}, left = {1, 0, 0}, skin = .5}, path)
}

// A model's ragdoll as its file has it: a point for each body, where its joint
// is, and a line to the body it hangs from.
body_picture :: proc(s: Services, model_file, path: string) -> (error: string) {
	context.allocator = context.temp_allocator
	source: Retarget_Source
	if source, error = retarget_open(s, model_file, engine_path = "", images = false); error != "" {
		return
	}
	skeleton := source.skeleton
	mapping, _ := retarget_detect(s, skeleton, retarget_presets(s))
	rig := domain.analyze(skeleton)
	up, forward, left := drawn_axes(&source, retarget_profile(source, mapping))
	parts := make([dynamic]Picture_Part)
	for m in source.meshes {
		append(&parts, Picture_Part{mesh = m, color = SKIN})
	}
	bodies := make([]int, len(skeleton.bones))
	points := make([dynamic]Picture_Point)
	for b, i in skeleton.bones {
		bodies[i] = b.parent >= 0 ? bodies[b.parent] : -1
		name := vmdl.bone_name(b.name)
		for shape in source.physics.shapes {
			if shape.bone == name {
				append(&points, Picture_Point{b.name, rig.position[i], bodies[i], domain.side_of(rig, i)})
				bodies[i] = len(points) - 1
				break
			}
		}
	}
	if len(points) == 0 {
		return fmt.aprintf("%s has no bodies to draw", filepath.base(model_file))
	}
	title := fmt.tprintf("%s: %d ragdoll bodies, each at its joint", filepath.base(model_file), len(points))
	return picture_write(s, {title = title, parts = parts[:], points = points[:], up = up, forward = forward, left = left, skin = .5}, path)
}

// The pieces of a cut, each pushed out from the middle of the model.
gibs_picture_write :: proc(s: Services, session: Gibs_Session, result: Gibs_Result, path: string) -> (error: string) {
	context.allocator = context.temp_allocator
	pieces := result.cut.pieces
	centers := make([][3]f32, len(pieces))
	middle: [3]f32
	total: f32
	for p, i in pieces {
		centers[i] = (p.lo + p.hi) / 2
		middle += centers[i] * f32(p.volume)
		total += f32(p.volume)
	}
	middle /= max(total, 1e-6)
	parts, points := make([]Picture_Part, len(pieces)), make([]Picture_Point, len(pieces))
	for p, i in pieces {
		move := (centers[i] - middle) * .7
		hue := f32(i) * 2.399963
		color := [3]f32{.5, .5, .5} + .22 * [3]f32{math.cos(hue), math.cos(hue - 2.0944), math.cos(hue + 2.0944)}
		parts[i] = {p.mesh, move, color, len(session.source.materials)}
		name := p.section < len(result.cut.sections) ? result.cut.sections[p.section].name : ""
		if name == "" && result.character && p.section == 0 {
			name = "body"
		}
		// The middle of a bent piece may lie beside it.
		at := p.mesh.positions[0]
		for q in p.mesh.positions {
			if linalg.length2(q - centers[i]) < linalg.length2(at - centers[i]) {
				at = q
			}
		}
		points[i] = {name != "" ? fmt.tprintf("%d %s", i + 1, name) : fmt.tprintf("%d", i + 1), at + move, -1, .None}
	}
	title := fmt.tprintf("%s: %d pieces, pulled apart. Red is what a cut opened", filepath.base(session.source.path), len(pieces))
	return picture_write(s, {title = title, parts = parts, points = points, up = {0, 0, 1}, forward = {1, 0, 0}, left = {0, 1, 0}, skin = 1}, path)
}
