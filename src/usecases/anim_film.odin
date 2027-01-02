// Films of a model's clips, to be looked at without an editor: an mp4 at real
// speed and then slowly, a sheet of stills and a GIF that stays under a size.
// They are drawn by the app's own software renderer, without a window.
package usecases

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem/virtual"
import "core:os"
import "core:path/filepath"
import "core:strings"

import "../domain"
import "../formats/model"
import "../formats/texture"
import "../gui/raster"

Film_View :: enum {
	Front,
	Side,
	Top,
	Quarter,
}

Film_Output :: enum {
	Mp4,
	Sheet,
	Gif,
}

Film_Request :: struct {
	// The folder the films go to.
	to:        string,
	views:     []Film_View,
	outputs:   bit_set[Film_Output],
	width:     int,
	height:    int,
	// How many times slower the second part of an mp4 plays; 1 for none.
	slow:      f32,
	// The most bytes an mp4 or a GIF may have.
	most:      int,
	// Says what the check finds in words: it is then drawn on the frames it
	// lasts. nil draws none of it.
	say:       proc(f: domain.Anim_Finding, fps: f32, allocator: runtime.Allocator) -> string,
}

Film_File :: struct {
	output:  Film_Output,
	path:    string,
	width:   int,
	height:  int,
	frames:  int,
	seconds: f32,
	bytes:   int,
	// What it gave up to be small enough; "" for nothing.
	given:   string,
}

// A model ready to be filmed.
Film :: struct {
	session:      ^Anim_Session,
	request:      Film_Request,
	mesh:         Drawn_Mesh,
	rest_inverse: []matrix[4, 4]f32,
	local:        []domain.Transform,
	world:        []matrix[4, 4]f32,
	skin:         []matrix[4, 4]f32,
	up:           [3]f32,
	forward:      [3]f32,
	left:         [3]f32,
	// What the renderer is given: the mesh, then the floor and the shadow.
	drawn:        raster.Mesh,
	shadow:       Film_Shadow,
	floor:        raster.Texture,
	glyphs:       Film_Glyphs,
	pool:         raster.Pool,
	// The picture made last, and a panel of it before it is made smaller.
	picture:      model.Image,
	panel:        raster.Target,
	// The video encoder, "" for none, and what it makes an mp4 with.
	ffmpeg:       string,
	codec:        Film_Codec,
	// File names taken, so that two clips never share one.
	taken:        [dynamic]string,
	// The clips' files, open from one clip to the next.
	files:        Clip_Files,
}

// Times the renderer draws finer than the picture, each way.
@(private = "file")
FINER :: 2

// Corners the floor and the shadow take: a grid of four each way, and four.
@(private = "file")
FLOOR_CORNERS :: 16
@(private = "file")
FLOOR_TRIANGLES :: 18
@(private = "file")
SHADOW_CORNERS :: 4
@(private = "file")
SHADOW_TRIANGLES :: 2

@(private = "file")
BACKDROP := [3]u32{54, 58, 66}

// How far down the front and the side look, in radians: enough to see the
// planks a foot stands on.
@(private = "file")
LOOK_DOWN :: f32(.2)

// A clip as it is filmed.
@(private = "file")
Shot :: struct {
	take:    domain.Anim_Take,
	seconds: f32,
	// The point of the ground the camera looks at, frame after frame, and how
	// far on a loop is when it comes round.
	path:    [][3]f32,
	travel:  [3]f32,
	follows: bool,
	// Each view's axes (right, up, to the viewer) and what the model covers
	// along the first two over the clip, from that point.
	rows:    [Film_View][3][3]f32,
	low:     [Film_View][2]f32,
	high:    [Film_View][2]f32,
	// The farthest any of it is from that point along the ground.
	reach:   f32,
	marks:   []Mark,
}

@(private = "file")
Mark :: struct {
	first, last: f32,
	worst:       f32,
	bone:        int,
	text:        string,
	color:       [3]u8,
}

// Lays a model out for filming. The film keeps threads: film_close ends them.
film_open :: proc(s: Services, session: ^Anim_Session, request: Film_Request, allocator := context.allocator) -> (film: ^Film, error: string) {
	context.allocator = allocator
	if !s.files.make_directory(request.to) {
		return nil, fmt.aprintf("cannot make the folder %s", request.to)
	}
	film = new(Film)
	film.session, film.request = session, request
	bones := session.source.skeleton.bones
	n := len(bones)
	film.local = make([]domain.Transform, n)
	film.world, film.skin, film.rest_inverse = make([]matrix[4, 4]f32, n), make([]matrix[4, 4]f32, n), make([]matrix[4, 4]f32, n)
	for b, i in bones {
		film.local[i] = b.rest
	}
	film_world(film)
	joints := make([][3]f32, n)
	for m, i in film.world {
		film.rest_inverse[i] = linalg.matrix4_inverse_f32(m)
		joints[i] = m[3].xyz
	}
	film.up, film.forward, film.left = drawn_axes(&session.source, session.body.profile)
	film.mesh = drawn_mesh(&session.source, joints)
	film.floor = film_planks()
	film_shadow_init(&film.shadow, &film.mesh)
	film.glyphs = film_glyphs()

	// The mesh's own lists, with room behind them for the floor.
	m := &film.mesh
	corners, triangles, materials := len(m.positions), len(m.triangles), len(m.materials)
	d := &film.drawn
	d.screen = make([][3]f32, corners + FLOOR_CORNERS + SHADOW_CORNERS)
	d.color = make([][4]f32, len(d.screen))
	d.uv = make([][2]f32, len(d.screen))
	d.triangles = make([][3]i32, triangles + FLOOR_TRIANGLES + SHADOW_TRIANGLES)
	d.material = make([]u16, len(d.triangles))
	d.materials = make([]raster.Material, materials + 3)
	copy(d.uv, m.uvs)
	copy(d.triangles, m.triangles)
	copy(d.material, m.triangle_material)
	copy(d.materials, m.materials)
	m.projected, m.lit = d.screen[:corners], d.color[:corners]
	d.materials[materials] = {texture = &film.floor, two_sided = true}
	d.materials[materials + 1] = {texture = &film.floor, blend = .Blend, two_sided = true}
	d.materials[materials + 2] = {texture = &film.shadow.texture, blend = .Blend, two_sided = true}
	at := triangles
	for y in 0 ..< 3 {
		for x in 0 ..< 3 {
			a := i32(corners + y * 4 + x)
			d.triangles[at], d.triangles[at + 1] = {a, a + 1, a + 5}, {a, a + 5, a + 4}
			// Only its rim fades out: the shadow lies on the middle, and what
			// is see-through is drawn in no order within a height.
			kind := u16(materials + (x == 1 && y == 1 ? 0 : 1))
			d.material[at], d.material[at + 1] = kind, kind
			at += 2
		}
	}
	a := i32(corners + FLOOR_CORNERS)
	d.triangles[at], d.triangles[at + 1] = {a, a + 1, a + 2}, {a, a + 2, a + 3}
	d.material[at], d.material[at + 1] = u16(materials + 2), u16(materials + 2)

	raster.pool_init(&film.pool, runtime.heap_allocator())
	if .Mp4 in request.outputs {
		film.ffmpeg = film_ffmpeg(s)
		if film.ffmpeg != "" {
			film.codec = film_codec(s, film.ffmpeg)
		}
	}
	return
}

film_close :: proc(film: ^Film) {
	raster.pool_destroy(&film.pool)
	film_resize(film, 0, 0, 0)
	clip_files_close(&film.files)
}

// Films one clip and returns what was written and what there is to say; ok is
// false when a film asked for is not among it. What it takes to do so is freed
// again. The clip is one of the session's, by its place or its name.
film_clip :: proc {
	film_clip_named,
	film_clip_at,
}

film_clip_named :: proc(s: Services, film: ^Film, name: string, allocator := context.allocator) -> (files: []Film_File, notes: []string, ok: bool) {
	index := named_clip_index(film.session.source, name)
	if index < 0 {
		said := make([]string, 1, allocator)
		said[0] = fmt.aprintf("no clip named %s", name, allocator = allocator)
		return nil, said, false
	}
	return film_clip_at(s, film, index, allocator)
}

film_clip_at :: proc(s: Services, film: ^Film, index: int, allocator := context.allocator) -> (files: []Film_File, notes: []string, ok: bool) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	scratch := virtual.arena_allocator(&arena)
	take: domain.Anim_Take
	note: string
	{
		context.allocator = scratch
		take, note, _ = anim_read(s, film.session^, &film.files, index, true)
	}
	name := film.session.source.clips[index].name
	list := make([dynamic]Film_File, allocator)
	said := make([dynamic]string, allocator)
	if note != "" {
		append(&said, strings.clone(note, allocator))
		return nil, said[:], false
	}
	ok = true
	// One that fails is no reason to go without the others.
	add :: proc(list: ^[dynamic]Film_File, said: ^[dynamic]string, file: Film_File, error: string) -> bool {
		if error != "" {
			append(said, error)
			return false
		}
		append(list, file)
		return true
	}
	shot := shot_of(film, take, scratch)
	stem := film_name(film, name, allocator)
	r := film.request
	if .Mp4 in r.outputs && film.ffmpeg != "" {
		if shot.seconds > 0 {
			ok &= add(&list, &said, film_mp4(s, film, &shot, stem, allocator))
		} else {
			append(&said, fmt.aprintf("%s is one frame: it has a sheet only", name, allocator = allocator))
		}
	}
	if .Sheet in r.outputs {
		ok &= add(&list, &said, film_sheet(s, film, &shot, stem, allocator))
	}
	if .Gif in r.outputs && shot.seconds > 0 {
		ok &= add(&list, &said, film_gif(s, film, &shot, stem, allocator))
	}
	return list[:], said[:], ok
}

// MODEL-CLIP as a file may be named, and not as one before it is.
@(private = "file")
film_name :: proc(film: ^Film, clip: string, allocator := context.allocator) -> string {
	context.allocator = allocator
	name := transmute([]byte)strings.concatenate({filepath.stem(film.session.source.path), "-", clip})
	for &c in name {
		switch c {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '_', '-', '.', 128 ..= 255:
		case:
			c = '_'
		}
	}
	unique := string(name)
	for n := 2; ; n += 1 {
		known := false
		for t in film.taken {
			known ||= strings.equal_fold(t, unique)
		}
		if !known {
			break
		}
		unique = fmt.aprintf("%s_%d", string(name), n)
	}
	append(&film.taken, unique)
	return fmt.aprintf("%s/%s", film.request.to, unique)
}

// ---- the camera ---------------------------------------------------------------

@(private = "file")
shot_of :: proc(film: ^Film, take: domain.Anim_Take, allocator := context.allocator) -> (shot: Shot) {
	context.allocator = allocator
	body := &film.session.body
	n, k := len(body.skeleton.bones), len(body.outline)
	frames := take.clip.frames
	shot.take = take
	shot.seconds = f32(frames - 1) / take.clip.fps

	// Where the body is over the ground.
	hips := make([][3]f32, frames)
	low, high := [2]f32{max(f32), max(f32)}, [2]f32{min(f32), min(f32)}
	for &h, f in hips {
		p := take.world[f * n + body.hips].translation
		along := [2]f32{linalg.dot(p, film.left), linalg.dot(p, film.forward)}
		low, high = linalg.min(low, along), linalg.max(high, along)
		h = film.left * along.x + film.forward * along.y + film.up * take.ground
	}
	shot.path = make([][3]f32, frames)
	span := high - low
	shot.follows = max(span.x, span.y) > body.size
	if shot.follows {
		// Along with the body, but not with each step it sways by.
		last := frames - 1
		shot.travel = take.loops ? hips[last] - hips[0] : {}
		around := int(math.round(.3 * take.clip.fps))
		for &p, f in shot.path {
			sum: [3]f32
			for g in f - around ..= f + around {
				if !take.loops {
					sum += hips[clamp(g, 0, last)]
					continue
				}
				round := int(math.floor(f32(g) / f32(last)))
				sum += hips[g - round * last] + shot.travel * f32(round)
			}
			p = sum / f32(2 * around + 1)
		}
	} else {
		middle := (low + high) / 2
		for &p in shot.path {
			p = film.left * middle.x + film.forward * middle.y + film.up * take.ground
		}
	}

	for view in film.request.views {
		yaw, pitch: f32
		switch view {
		case .Front:
			pitch = LOOK_DOWN
		case .Side:
			yaw, pitch = math.PI / 2, LOOK_DOWN
		case .Top:
			pitch = math.PI / 2
		case .Quarter:
			yaw, pitch = math.PI / 4, .35
		}
		right := math.cos(yaw) * film.left - math.sin(yaw) * film.forward
		toward := math.sin(yaw) * film.left + math.cos(yaw) * film.forward
		shot.rows[view] = {right, math.cos(pitch) * film.up - math.sin(pitch) * toward, math.sin(pitch) * film.up + math.cos(pitch) * toward}
		shot.low[view], shot.high[view] = {max(f32), max(f32)}, {min(f32), min(f32)}
	}
	// A skeleton without skin is drawn a little wider than its joints.
	flesh := k == 0 ? body.size * .06 : 0
	for f in 0 ..< frames {
		for i in 0 ..< (k > 0 ? k : n) {
			p := (k > 0 ? take.skin[f * k + i] : take.world[f * n + i].translation) - shot.path[f]
			shot.reach = max(shot.reach, linalg.length(p - film.up * linalg.dot(p, film.up)) + flesh)
			for view in film.request.views {
				at := [2]f32{linalg.dot(p, shot.rows[view][0]), linalg.dot(p, shot.rows[view][1])}
				shot.low[view] = linalg.min(shot.low[view], at - flesh)
				shot.high[view] = linalg.max(shot.high[view], at + flesh)
			}
		}
	}
	// Seen from the same height, the views have their floor at one level.
	lowest, highest := max(f32), min(f32)
	for view in film.request.views {
		if view == .Front || view == .Side {
			lowest, highest = min(lowest, shot.low[view].y), max(highest, shot.high[view].y)
		}
	}
	for view in film.request.views {
		if view == .Front || view == .Side {
			shot.low[view].y, shot.high[view].y = lowest, highest
		}
	}

	if film.request.say != nil {
		marks := make([dynamic]Mark)
		for f in domain.anim_check(body^, take) {
			if f.severity == .Note {
				continue
			}
			// Long enough to be seen and read.
			short := max(.5 - f32(f.last - f.first) / take.clip.fps, 0) / 2
			append(&marks, Mark {
				first = f32(f.first) / take.clip.fps - short,
				last  = f32(f.last) / take.clip.fps + short,
				worst = clamp(f.frame / take.clip.fps, 0, shot.seconds),
				bone  = film_bone_of(body^, f.part),
				text  = film.request.say(f, take.clip.fps, allocator),
				color = f.severity == .Fault ? {255, 84, 64} : {255, 190, 60},
			})
		}
		shot.marks = marks[:]
	}
	return
}

// ---- drawing ------------------------------------------------------------------

@(private = "file")
film_world :: proc(film: ^Film) {
	for bone, i in film.session.source.skeleton.bones {
		t := film.local[i]
		film.world[i] = linalg.matrix4_from_trs_f32(t.translation, t.rotation, t.scale)
		if bone.parent >= 0 {
			film.world[i] = film.world[bone.parent] * film.world[i]
		}
	}
}

// Makes the picture a size, and the panels the widest of them needs.
@(private = "file")
film_resize :: proc(film: ^Film, width, height, widest: int) {
	heap := runtime.heap_allocator()
	if film.picture.width != width || film.picture.height != height {
		delete(film.picture.pixels, heap)
		film.picture = {width = width, height = height, pixels = make([]u8, width * height * 4, heap)}
	}
	if need := widest * height * FINER * FINER; len(film.panel.color) < need || need == 0 {
		delete(film.panel.color, heap)
		delete(film.panel.depth, heap)
		film.panel.color, film.panel.depth = make([]u32, need, heap), make([]f32, need, heap)
	}
}

// Draws the clip at a time into film.picture. round counts a loop's turns
// before it; pace says how fast it plays, "" for a still.
@(private = "file")
film_draw :: proc(film: ^Film, shot: ^Shot, width, height: int, time: f32, round: int, pace: string) {
	body := &film.session.body
	clip := shot.take.clip
	domain.clip_pose(clip, time, film.local)
	film_world(film)
	for m, i in film.world {
		film.skin[i] = m * film.rest_inverse[i]
	}
	drawn_skin(&film.mesh, film.skin)

	position := clamp(time * clip.fps, 0, f32(clip.frames - 1))
	frame := min(int(position), clip.frames - 1)
	look := linalg.lerp(shot.path[frame], shot.path[min(frame + 1, clip.frames - 1)], position - f32(frame))
	gone := shot.travel * f32(round)
	square := max(shot.reach * 1.1, body.size * .4)
	film_shadow_draw(&film.shadow, &film.pool, &film.mesh, film.up, film.left, film.forward, look, square, body.size)

	// Every view at one scale, each as wide as what it shows.
	views := film.request.views
	letters := max(height / 26, 12)
	margin := body.size * .12
	wide, tall: f32
	for view in views {
		size := shot.high[view] - shot.low[view] + 2 * margin
		wide += size.x
		tall = max(tall, size.y)
	}
	scale := min(f32(width) / wide, f32(height - 3 * letters) / tall)
	spare := (f32(width) - wide * scale) / f32(len(views))
	widths := make([]int, len(views), context.temp_allocator)
	left, widest := 0, 0
	for view, i in views {
		widths[i] = int((shot.high[view].x - shot.low[view].x + 2 * margin) * scale + spare)
		if i == len(views) - 1 {
			widths[i] = width - left
		}
		left += widths[i]
		widest = max(widest, widths[i])
	}
	film_resize(film, width, height, widest)

	left = 0
	corners := len(film.mesh.positions)
	for view, i in views {
		across := widths[i]
		rows := shot.rows[view]
		middle := (shot.low[view] + shot.high[view]) / 2
		origin := [2]f32{f32(across) / 2 - middle.x * scale, f32(height + 2 * letters) / 2 + middle.y * scale}
		drawn_project(&film.mesh, rows, origin * FINER, scale * FINER, look, {.42, .44, .47, 1})
		place :: proc(film: ^Film, at: int, rows: [3][3]f32, origin: [2]f32, scale: f32, off: [3]f32) {
			film.drawn.screen[at] = {origin.x + linalg.dot(rows[0], off) * scale, origin.y - linalg.dot(rows[1], off) * scale, linalg.dot(rows[2], off)}
		}
		tile := body.size * .15 * FILM_PLANKS
		rim := square + body.size * .7
		for y in 0 ..< 4 {
			for x in 0 ..< 4 {
				steps := [4]f32{-rim, -square, square, rim}
				off := film.left * steps[x] + film.forward * steps[y]
				at := corners + y * 4 + x
				place(film, at, rows, origin * FINER, scale * FINER, off)
				// The planks lie still in the world: what moves over them is
				// the model.
				world := look + gone + off
				film.drawn.uv[at] = {linalg.dot(world, film.left), linalg.dot(world, film.forward)} / tile
				inside := (x == 1 || x == 2) && (y == 1 || y == 2)
				film.drawn.color[at] = {.62, .62, .62, inside ? 1 : 0}
			}
		}
		for corner, c in ([4][2]f32{{-1, -1}, {1, -1}, {1, 1}, {-1, 1}}) {
			at := corners + FLOOR_CORNERS + c
			place(film, at, rows, origin * FINER, scale * FINER, (film.left * corner.x + film.forward * corner.y) * square + film.up * (.004 * body.size))
			film.drawn.uv[at] = corner * .5 + .5
			film.drawn.color[at] = {0, 0, 0, 1}
		}
		panel := raster.Target {
			width  = across * FINER,
			height = height * FINER,
			color  = film.panel.color[:across * height * FINER * FINER],
			depth  = film.panel.depth[:across * height * FINER * FINER],
		}
		raster.draw(&film.pool, panel, film.drawn)
		film_lay(film.picture, panel, left)

		for m in shot.marks {
			if time >= m.first && time <= m.last {
				d := film.world[m.bone][3].xyz - look
				at := origin + {linalg.dot(rows[0], d), -linalg.dot(rows[1], d)} * scale
				film_ring(film.picture, at + {f32(left), 0}, f32(height) / 24, max(f32(height) / 240, 1.5), m.color, left, left + across)
			}
		}
		if i > 0 {
			for y in 0 ..< height {
				film_mix(film.picture, left, y, {20, 22, 26}, 1)
			}
		}
		names := [Film_View]string{.Front = "front", .Side = "side", .Top = "top", .Quarter = "quarter"}
		film_text(film.glyphs, film.picture, f32(left) + f32(letters) / 2, f32(height) - 1.4 * f32(letters), letters, names[view], {170, 176, 186})
		left += across
	}

	edge := f32(letters) / 2
	white :: [3]u8{240, 242, 246}
	clock := fmt.tprintf("%.2f s", time)
	if shot.follows {
		clock = fmt.tprintf("%s  %.2f m", clock, linalg.length(look + gone - shot.path[0]) * body.meters)
	}
	right := f32(width) - edge - film_letter(letters) * f32(len(clock))
	film_text(film.glyphs, film.picture, right, edge, letters, clock, white)
	if pace != "" {
		film_text(film.glyphs, film.picture, f32(width) - edge - film_letter(letters) * f32(len(pace)), edge + 1.2 * f32(letters), letters, pace, {170, 176, 186})
	}
	film_text(film.glyphs, film.picture, edge, edge, letters, clip.name, white)
	line := f32(1)
	for m in shot.marks {
		if time >= m.first && time <= m.last && line < 7 {
			film_text(film.glyphs, film.picture, edge, edge + 1.2 * line * f32(letters), letters, m.text, m.color)
			line += 1
		}
	}
}

// Lays a panel over the backdrop, its pixels brought together. It is most of
// the work of a frame, so the rows are shared out.
@(private = "file")
film_lay :: proc(picture: model.Image, panel: raster.Target, left: int) {
	ROWS :: 24
	Lay :: struct {
		picture: model.Image,
		panel:   raster.Target,
		left:    int,
	}
	lay := Lay{picture, panel, left}
	strips := (picture.height + ROWS - 1) / ROWS
	workers := domain.parallel_workers(strips, clamp(os.get_processor_core_count() - 1, 0, 8), 2)
	domain.parallel_for(strips, workers, &lay, proc(data: rawptr, _, strip: int) {
		l := (^Lay)(data)
		for y in strip * ROWS ..< min((strip + 1) * ROWS, l.picture.height) {
			film_lay_row(l.picture, l.panel, l.left, y)
		}
	})
}

@(private = "file")
film_lay_row :: proc(picture: model.Image, panel: raster.Target, left, y: int) {
	width := panel.width / FINER
	out := picture.pixels[(y * picture.width + left) * 4:][:width * 4]
	for x in 0 ..< width {
		out[x * 4 + 3] = 255
		above, below := (y * panel.width + x) * FINER, ((y * FINER + 1) * panel.width) + x * FINER
		if panel.color[above] | panel.color[above + 1] | panel.color[below] | panel.color[below + 1] == 0 {
			// Most of a picture is its backdrop.
			out[x * 4], out[x * 4 + 1], out[x * 4 + 2] = u8(BACKDROP.r), u8(BACKDROP.g), u8(BACKDROP.b)
			continue
		}
		sum: [4]u32
		for v in 0 ..< FINER {
			for u in 0 ..< FINER {
				p := panel.color[(y * FINER + v) * panel.width + x * FINER + u]
				sum += {p & 0xff, p >> 8 & 0xff, p >> 16 & 0xff, p >> 24}
			}
		}
		sum /= FINER * FINER
		for c in 0 ..< 3 {
			out[x * 4 + c] = u8(min(sum[c] + BACKDROP[c] * (255 - sum.a) / 255, 255))
		}
	}
}

// ---- mp4 ----------------------------------------------------------------------

// The encoder on the PATH, or the one the video capture brought; "" for none.
@(private = "file")
film_ffmpeg :: proc(s: Services) -> string {
	name := ODIN_OS == .Windows ? "ffmpeg.exe" : "ffmpeg"
	path, _ := s.env.get("PATH", context.temp_allocator)
	for folder in strings.split(path, ODIN_OS == .Windows ? ";" : ":", context.temp_allocator) {
		if file := join({strings.trim(folder, `"`), name}); folder != "" && s.files.kind(file) == .File {
			return file
		}
	}
	// Where .NET, which fetched that one, keeps a user's data.
	data: string
	when ODIN_OS == .Windows {
		data, _ = s.env.get("LOCALAPPDATA", context.temp_allocator)
	} else {
		home, _ := s.env.get("HOME", context.temp_allocator)
		when ODIN_OS == .Darwin {
			data = join({home, "Library/Application Support"}, context.temp_allocator)
		} else {
			own, set := s.env.get("XDG_DATA_HOME", context.temp_allocator)
			data = set && own != "" ? own : join({home, ".local/share"}, context.temp_allocator)
		}
	}
	folder := join({data, "toolgun", "mocap"}, context.temp_allocator)
	entries, _ := s.files.list_directory(folder, context.temp_allocator)
	for e in entries {
		if file := join({folder, e.name, name}); strings.has_prefix(e.name, "ffmpeg-") && s.files.kind(file) == .File {
			return file
		}
	}
	return ""
}

// An encoder and the option and value of its good quality.
@(private)
Film_Codec :: struct {
	name, quality, value: string,
}

// H.264 where this ffmpeg has it: some systems' has not.
@(private = "file")
film_codec :: proc(s: Services, ffmpeg: string) -> Film_Codec {
	has := false
	_, _ = s.processes.run({ffmpeg, "-hide_banner", "-encoders"}, "", {data = &has, procedure = proc(data: rawptr, line: string) {
		if strings.contains(line, " libx264 ") {
			(^bool)(data)^ = true
		}
	}}, nil)
	return has ? {"libx264", "-crf", "18"} : {"mpeg4", "-q:v", "3"}
}

@(private = "file")
film_mp4 :: proc(s: Services, film: ^Film, shot: ^Shot, stem: string, allocator := context.allocator) -> (file: Film_File, error: string) {
	r := film.request
	// The clip's own frames where a player can show them.
	rate := shot.take.clip.fps
	for rate > 60 {
		rate /= 2
	}
	if rate < 20 {
		rate = 30
	}
	file = {output = .Mp4, path = fmt.aprintf("%s.mp4", stem, allocator = allocator), width = r.width, height = r.height}
	command := make([dynamic]string, context.temp_allocator)
	append(&command, film.ffmpeg, "-y", "-hide_banner", "-loglevel", "error", "-f", "rawvideo", "-pixel_format", "rgba")
	append(&command, "-video_size", fmt.tprintf("%dx%d", r.width, r.height), "-framerate", fmt.tprintf("%g", rate), "-i", "pipe:0")
	append(&command, "-c:v", film.codec.name, film.codec.quality, film.codec.value)
	append(&command, "-pix_fmt", "yuv420p", "-movflags", "+faststart", file.path)
	feed, start_error := s.processes.feed(command[:])
	if start_error != "" {
		return {}, fmt.aprintf("cannot start %s: %s", film.ffmpeg, start_error, allocator = allocator)
	}
	Part :: struct {
		rounds: int,
		slow:   f32,
		pace:   string,
	}
	parts := [2]Part{{shot.take.loops ? 3 : 1, 1, "real time"}, {1, r.slow, strings.clone(fmt.tprintf("1/%g speed", r.slow), allocator)}}
	going := true
	for part in parts[:r.slow > 1 ? 2 : 1] {
		count := int(math.round(shot.seconds * f32(part.rounds) * part.slow * rate))
		if !shot.take.loops {
			// Its last pose as well, held a moment.
			count += 1 + int(rate / 3)
		}
		for i in 0 ..< count {
			time := f32(i) / rate / part.slow
			round := shot.take.loops ? int(time / shot.seconds) : 0
			film_draw(film, shot, r.width, r.height, min(time - f32(round) * shot.seconds, shot.seconds), round, part.pace)
			going = going && feed.write(feed.data, film.picture.pixels)
			free_all(context.temp_allocator)
			if !going {
				break
			}
			file.frames += 1
		}
	}
	code, said := feed.close(feed.data, allocator)
	if code != 0 || !going {
		// Half a film does not play.
		s.files.remove_all(file.path)
		return {}, fmt.aprintf("ffmpeg could not write %s: %s", file.path, said, allocator = allocator)
	}
	file.seconds = f32(file.frames) / rate
	entry, _ := s.files.stat(file.path, context.temp_allocator)
	file.bytes = int(entry.size)
	if file.bytes > r.most {
		error = film_mp4_smaller(s, film, &file, rate, stem, allocator)
	}
	return
}

// The least bits a pixel of a frame is given before the picture is made
// smaller instead.
@(private = "file")
FEWEST_BITS :: f32(.02)

// Makes an mp4 again at the rate that fits, from itself: nothing is drawn
// twice. Two passes put the bits where the picture moves.
@(private = "file")
film_mp4_smaller :: proc(s: Services, film: ^Film, file: ^Film_File, rate: f32, stem: string, allocator := context.allocator) -> (error: string) {
	r := film.request
	good := fmt.tprintf("%s.large.mp4", stem)
	passes := fmt.tprintf("%s.pass", stem)
	if !s.files.rename(file.path, good) {
		return fmt.aprintf("cannot write %s", good, allocator = allocator)
	}
	defer {
		s.files.remove_all(good)
		s.files.remove_all(fmt.tprintf("%s-0.log", passes))
		s.files.remove_all(fmt.tprintf("%s-0.log.mbtree", passes))
	}
	// Room for the file's own tables: some bytes a frame.
	bits := (f32(r.most) * .97 - 24 * f32(file.frames)) * 8 / file.seconds
	sizes := [?]f32{1, .75, .5, .35, .25}
	for size, i in sizes {
		width, height := int(f32(r.width) * size) / 2 * 2, int(f32(r.height) * size) / 2 * 2
		if bits < 1000 || i < len(sizes) - 1 && bits < FEWEST_BITS * f32(width * height) * rate {
			continue
		}
		for pass in 1 ..= 2 {
			command := make([dynamic]string, context.temp_allocator)
			append(&command, film.ffmpeg, "-y", "-nostdin", "-hide_banner", "-loglevel", "error", "-i", good)
			append(&command, "-vf", fmt.tprintf("scale=%d:%d", width, height), "-c:v", film.codec.name, "-b:v", fmt.tprintf("%d", int(bits)))
			append(&command, "-pass", fmt.tprint(pass), "-passlogfile", passes, "-pix_fmt", "yuv420p")
			if pass == 1 {
				append(&command, "-f", "null", "-")
			} else {
				append(&command, "-movflags", "+faststart", file.path)
			}
			said := strings.builder_make(context.temp_allocator)
			code, start_error := s.processes.run(command[:], "", {data = &said, procedure = proc(data: rawptr, line: string) {
				b := (^strings.Builder)(data)
				strings.write_string(b, line)
				strings.write_byte(b, ' ')
			}}, nil)
			if code != 0 || start_error != "" {
				s.files.remove_all(file.path)
				return fmt.aprintf("ffmpeg could not write %s: %s%s", file.path, start_error, strings.to_string(said), allocator = allocator)
			}
		}
		entry, _ := s.files.stat(file.path, context.temp_allocator)
		if int(entry.size) > r.most {
			continue
		}
		was := f32(file.bytes) * 8 / file.seconds
		file.given = fmt.aprintf("%.2f Mbit/s, not %.2f", f32(entry.size) * 8 / file.seconds / 1_000_000, was / 1_000_000, allocator = allocator)
		if size != 1 {
			file.given = fmt.aprintf("%s; %dx%d, not %dx%d", file.given, width, height, r.width, r.height, allocator = allocator)
		}
		file.width, file.height, file.bytes = width, height, int(entry.size)
		return ""
	}
	s.files.remove_all(file.path)
	return fmt.aprintf("%s: no mp4 is small enough, even at a quarter of the size: give it more with --max-mb", filepath.base(file.path), allocator = allocator)
}

// ---- the sheet ----------------------------------------------------------------

@(private = "file")
film_sheet :: proc(s: Services, film: ^Film, shot: ^Shot, stem: string, allocator := context.allocator) -> (file: Film_File, error: string) {
	COLUMNS :: 4
	STILLS :: 12
	stills := min(STILLS, shot.take.clip.frames)
	times: [STILLS]f32
	for &t, i in times[:stills] {
		// A loop's end is its beginning.
		t = shot.seconds * f32(i) / f32(max(shot.take.loops ? stills : stills - 1, 1))
	}
	// What was found is on a still at its worst.
	for m in shot.marks {
		nearest := 0
		for t, i in times[:stills] {
			if abs(t - m.worst) < abs(times[nearest] - m.worst) {
				nearest = i
			}
		}
		times[nearest] = m.worst
	}
	width, height := film.request.width * 2 / 5, film.request.height * 2 / 5
	columns := min(COLUMNS, stills)
	lines := (stills + columns - 1) / columns
	GAP :: 4
	sheet := model.Image{width = columns * (width + GAP) - GAP, height = lines * (height + GAP) - GAP}
	heap := runtime.heap_allocator()
	sheet.pixels = make([]u8, sheet.width * sheet.height * 4, heap)
	defer delete(sheet.pixels, heap)
	for i in 3 ..< len(sheet.pixels) {
		sheet.pixels[i] = i % 4 == 3 ? 255 : 0
	}
	for t, i in times[:stills] {
		film_draw(film, shot, width, height, t, 0, "")
		for y in 0 ..< height {
			at := (i / columns * (height + GAP) + y) * sheet.width + i % columns * (width + GAP)
			copy(sheet.pixels[at * 4:], film.picture.pixels[y * width * 4:][:width * 4])
		}
		free_all(context.temp_allocator)
	}
	data := texture.encode_png(sheet, allocator = heap, rgb = true)
	defer delete(data, heap)
	file = {.Sheet, fmt.aprintf("%s.png", stem, allocator = allocator), sheet.width, sheet.height, stills, shot.seconds, len(data), ""}
	if !s.files.write_file(file.path, data) {
		return {}, fmt.aprintf("cannot write %s", file.path, allocator = allocator)
	}
	return
}

// ---- gif ----------------------------------------------------------------------

// One way to make a GIF. A frame is shown for whole hundredths of a second.
@(private = "file")
Gif_Way :: struct {
	colors:     int,
	hundredths: int,
	size:       f32,
}

// What is given up to be small, in the order it goes: colours, then frames,
// then size.
@(private = "file")
GIF_WAYS := [?]Gif_Way {
	{texture.GIF_COLORS, 4, 1},
	{127, 4, 1},
	{63, 4, 1},
	{63, 6, 1},
	{63, 8, 1},
	{63, 10, 1},
	{63, 10, .75},
	{63, 10, .6},
	{63, 10, .5},
	{63, 10, .4},
	{63, 10, .3},
	{63, 10, .2},
}

// Plays the clip once at real time, over and over.
@(private = "file")
film_gif :: proc(s: Services, film: ^Film, shot: ^Shot, stem: string, allocator := context.allocator) -> (file: Film_File, error: string) {
	heap := runtime.heap_allocator()
	limit := film.request.most
	// Pictures from all over the clip, for the palettes.
	samples: [12]model.Image
	defer {
		for image in samples {
			delete(image.pixels, heap)
		}
	}
	for &image, i in samples {
		film_draw(film, shot, film.request.width / 2, film.request.height / 2, shot.seconds * f32(i) / len(samples), 0, "")
		image = film.picture
		image.pixels = make([]u8, len(film.picture.pixels), heap)
		copy(image.pixels, film.picture.pixels)
		free_all(context.temp_allocator)
	}
	frame_of :: proc(film: ^Film, shot: ^Shot, way: Gif_Way, i: int) -> []u8 {
		r := film.request
		film_draw(film, shot, int(f32(r.width) * way.size) / 2 * 2, int(f32(r.height) * way.size) / 2 * 2, min(f32(i * way.hundredths) / 100, shot.seconds), 0, "")
		return film.picture.pixels
	}
	for way, step in GIF_WAYS {
		count := max(int(math.round(shot.seconds * 100 / f32(way.hundredths))), 1)
		if !shot.take.loops {
			count += 1
		}
		width, height := int(f32(film.request.width) * way.size) / 2 * 2, int(f32(film.request.height) * way.size) / 2 * 2
		palette := texture.gif_palette(samples[:], way.colors, heap)
		defer delete(palette, heap)

		// A few pairs of frames say how large the whole would be, so a way that
		// cannot do it is not tried to its end.
		PAIRS :: 8
		trial := texture.gif_begin(width, height, palette, heap)
		first, later := 0, 0
		for p in 0 ..< PAIRS {
			at := p * max(count - 1, 0) / PAIRS
			texture.gif_frame(&trial, frame_of(film, shot, way, at), way.hundredths)
			so_far := len(trial.bytes)
			if p == 0 {
				first = so_far
			}
			texture.gif_frame(&trial, frame_of(film, shot, way, at + 1), way.hundredths)
			later += len(trial.bytes) - so_far
			free_all(context.temp_allocator)
		}
		texture.gif_destroy(&trial)
		if step < len(GIF_WAYS) - 1 && first + later / PAIRS * (count - 1) > limit {
			continue
		}

		gif := texture.gif_begin(width, height, palette, heap)
		defer texture.gif_destroy(&gif)
		for i := 0; i < count && len(gif.bytes) < limit; i += 1 {
			// A clip that ends is held there before it plays again.
			held := !shot.take.loops && i == count - 1 ? 60 : way.hundredths
			texture.gif_frame(&gif, frame_of(film, shot, way, i), held)
			free_all(context.temp_allocator)
		}
		texture.gif_end(&gif)
		if len(gif.bytes) > limit {
			continue
		}
		file = {.Gif, fmt.aprintf("%s.gif", stem, allocator = allocator), width, height, count, shot.seconds, len(gif.bytes), ""}
		if !s.files.write_file(file.path, gif.bytes[:]) {
			return {}, fmt.aprintf("cannot write %s", file.path, allocator = allocator)
		}
		best := GIF_WAYS[0]
		given := make([dynamic]string, context.temp_allocator)
		if way.colors != best.colors {
			append(&given, fmt.tprintf("%d colours, not %d", way.colors, best.colors))
		}
		if way.hundredths != best.hundredths {
			append(&given, fmt.tprintf("%.1f frames a second, not %.0f", 100 / f32(way.hundredths), 100 / f32(best.hundredths)))
		}
		if way.size != best.size {
			append(&given, fmt.tprintf("%dx%d, not %dx%d", width, height, film.request.width, film.request.height))
		}
		file.given = strings.join(given[:], "; ", allocator)
		return
	}
	return {}, fmt.aprintf("%s: no GIF is small enough, even at a fifth of the size: give it more with --max-mb", shot.take.clip.name, allocator = allocator)
}
