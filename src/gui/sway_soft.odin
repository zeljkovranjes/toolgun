package main

import "core:fmt"
import "core:math/linalg"
import "core:mem"
import "core:mem/virtual"
import "core:strings"

import sdl "vendor:sdl3"

import "../domain"
import "../presenters"
import "../usecases"
import clay "../vendor/clay"

// Soft bones in Sway's window: a click on the chest, the belly or the butt
// puts a bone under it, on both sides of the body, that bounces. The model
// shown is then the one with those bones in it.

Sway_Soft :: struct {
	// The model with its soft bones, in its own memory; made says it is there.
	arena:   virtual.Arena,
	session: usecases.Sway_Session,
	made:    bool,
	// What was asked for, and what to go back and forward to.
	now:     usecases.Soft_Request,
	undo:    [dynamic]usecases.Soft_Request,
	redo:    [dynamic]usecases.Soft_Request,
	// The next click on the model says where.
	adding:  bool,
	// The size the next one starts with, model units; 0 for the body's.
	size:    f32,
	// Asked for something else since the model was made.
	stale:   bool,
	// The one just added is picked and shaken once it is there.
	show:    string,
	// A spot whose size is being dragged, and that size.
	sizing:  string,
	radius:  f32,
	// The file was written with them: they are its own once it is read again.
	written: bool,
	// How much each point of the view gives, and for which bones that is.
	shares:  []f32,
	shared:  string,
}

sway_soft_closed :: proc() {
	f := &app.sway.soft
	virtual.arena_destroy(&f.arena)
	delete(f.undo)
	delete(f.redo)
}

// Another model: nothing is asked for.
sway_soft_reset :: proc() {
	f := &app.sway.soft
	virtual.arena_free_all(&f.arena)
	clear(&f.undo)
	clear(&f.redo)
	f.session, f.made, f.now = {}, false, {}
	// In the last model's units.
	f.size = 0
	f.adding, f.stale, f.show, f.sizing, f.written = false, false, "", "", false
	f.shares, f.shared = nil, ""
}

// Takes other soft bones over, as one step to undo.
@(private = "file")
soft_use :: proc(next: usecases.Soft_Request) {
	f := &app.sway.soft
	if sway_soft_held() {
		return
	}
	if f.undo == nil {
		f.undo.allocator, f.redo.allocator = context.allocator, context.allocator
	}
	append(&f.undo, f.now)
	clear(&f.redo)
	f.now, f.stale = next, true
	windows[.Sway].again = true
}

@(private = "file")
soft_go :: proc(back: bool) {
	f := &app.sway.soft
	from, to := &f.undo, &f.redo
	if !back {
		from, to = to, from
	}
	if len(from) == 0 || sway_soft_held() {
		return
	}
	append(to, f.now)
	f.now, f.stale = pop(from), true
	windows[.Sway].again = true
}

@(private = "file")
soft_spots :: proc(extra := 0) -> [dynamic]domain.Soft_Spot {
	f := &app.sway.soft
	spots := make([dynamic]domain.Soft_Spot, 0, len(f.now.spots) + extra, ui.ctx.allocator)
	append(&spots, ..f.now.spots)
	return spots
}

// The spot a bone was made for, -1 for a soft bone the model came with.
@(private = "file")
soft_spot_of :: proc(bone: string) -> int {
	for s, i in app.sway.soft.now.spots {
		if bone == s.name || len(bone) == len(s.name) + 2 && strings.has_prefix(bone, s.name) && bone[len(s.name)] == '_' {
			return i
		}
	}
	return -1
}

// The model again with what is asked for now. The chains keep their settings:
// their bones have other numbers.
sway_soft_build :: proc() {
	s := &app.sway
	f := &s.soft
	f.stale = false
	if s.opened == nil || !s.opened.ok {
		return
	}
	old := sway_session()
	base := &s.opened.sway.session
	names := make([dynamic][]string, context.temp_allocator)
	name_of :: proc(skeleton: domain.Skeleton, bone: int) -> string {
		return bone >= 0 && bone < len(skeleton.bones) ? strings.clone(skeleton.bones[bone].name, context.temp_allocator) : ""
	}
	attached := make([]string, len(s.chains), context.temp_allocator)
	ends := make([]string, len(s.chains), context.temp_allocator)
	for c, i in s.chains {
		list := make([]string, len(c.bones), context.temp_allocator)
		for b, k in c.bones {
			list[k] = name_of(old.source.skeleton, b)
		}
		append(&names, list)
		attached[i] = name_of(old.source.skeleton, c.attach)
		ends[i] = c.end.name != "" ? name_of(old.source.skeleton, c.end.bone) : ""
	}
	virtual.arena_free_all(&f.arena)
	f.made = usecases.soft_asked(f.now)
	if f.made {
		f.session = usecases.soft_session(base^, f.now, virtual.arena_allocator(&f.arena))
	}
	session := sway_session()
	skeleton := session.source.skeleton
	index := make(map[string]int, len(skeleton.bones), context.temp_allocator)
	for b, i in skeleton.bones {
		index[b.name] = i
	}
	chains := make([dynamic]domain.Sway_Chain, virtual.arena_allocator(&s.arena))
	before := make(map[string]domain.Sway_Chain, context.temp_allocator)
	for c, i in s.chains {
		if len(names[i]) == 1 && domain.soft_is(names[i][0]) {
			// Measured again below: its size may be another.
			before[names[i][0]] = c
			before[soft_stem(names[i][0])] = c
			continue
		}
		moved := c
		whole := true
		for name, k in names[i] {
			at, found := index[name]
			whole &&= found
			moved.bones[k] = at
		}
		at, found := index[attached[i]]
		if !whole {
			continue
		}
		moved.attach = found ? at : -1
		moved.name = skeleton.bones[moved.bones[0]].name
		if ends[i] != "" {
			if end, has := index[ends[i]]; has {
				moved.end = {end, skeleton.bones[end].name}
			} else {
				moved.end = {}
			}
		}
		append(&chains, moved)
	}
	for b, i in skeleton.bones {
		if !domain.soft_is(b.name) {
			continue
		}
		chain, ok := domain.sway_chain_from(skeleton, session.source.meshes, chains[:], i, s.height, virtual.arena_allocator(&s.arena))
		if !ok {
			continue
		}
		chain.reason = "its name, a soft bone's"
		was, had := before[b.name]
		if !had {
			was, had = before[soft_stem(b.name)]
		}
		if had {
			chain.settings, chain.preset, chain.hold, chain.custom = was.settings, was.preset, was.hold, was.custom
			chain.label, chain.tint, chain.tinted = was.label, was.tint, was.tinted
		} else {
			domain.sway_set_preset(&chain, .Bounce, s.height)
		}
		append(&chains, chain)
	}
	picked := make([dynamic]string, context.temp_allocator)
	for p, i in s.picked {
		if p && i < len(names) && len(names[i]) > 0 {
			append(&picked, names[i][0])
		}
	}
	s.chains = chains
	sway_pick_none()
	for c, i in s.chains {
		again := false
		for name in picked {
			again ||= f.show == "" && name == c.name
		}
		if again || f.show != "" && soft_shown(c.name, f.show) {
			s.picked[i], s.cursor = true, i
			s.closed.chain, s.reveal = false, true
		}
	}
	sway_play_reset()
	s.view_of = nil
	s.posed = true
	f.shares, f.shared = nil, ""
	if f.show != "" {
		f.show = ""
		sway_shake()
	}
	windows[.Sway].again = true
}

@(private = "file")
soft_shown :: proc(bone, spot: string) -> bool {
	return bone == spot || strings.has_prefix(bone, spot) && len(bone) == len(spot) + 2 && bone[len(spot)] == '_'
}

// Whether the model is being written with its soft bones: it is read again
// after that, and what is changed until then would go.
sway_soft_held :: proc() -> bool {
	s := &app.sway
	return s.soft.made && s.writing != nil || s.soft.written
}

// The spot's name in a bone's: a pair keeps its settings when it becomes one.
@(private = "file")
soft_stem :: proc(bone: string) -> string {
	return strings.has_suffix(bone, "_l") || strings.has_suffix(bone, "_r") ? bone[:len(bone) - 2] : bone
}

sway_soft_keys :: proc() {
	f := &app.sway.soft
	if sway_session() == nil || ui.text_input || ui.work.editing != 0 {
		return
	}
	switch {
	case key_pressed(sdl.K_Z, CTRL):
		soft_go(true)
	case key_pressed(sdl.K_R, CTRL), key_pressed(sdl.K_Y, CTRL), key_pressed(sdl.K_Z, CTRL + SHIFT):
		soft_go(false)
	case f.adding && key_pressed(sdl.K_ESCAPE):
		f.adding = false
		windows[.Sway].again = true
	}
}

// The button over the view, and the way back.
sway_soft_strip :: proc() {
	f := &app.sway.soft
	if button("sway-soft-add", f.adding ? "Click the model…" : "Add soft bone", f.adding ? .Primary : .Normal, enabled = sway_session() != nil) {
		f.adding = !f.adding
		app.sway.camera.show_mesh = true
	}
	if hovered(clay.ID("sway-soft-add")) {
		tooltip("Makes a chest, a belly or a butt bounce on a model without bones there.", .Regular)
	}
	if len(f.undo) > 0 || len(f.redo) > 0 {
		if button("sway-soft-undo", "Undo", enabled = len(f.undo) > 0) {
			soft_go(true)
		}
		if hovered(clay.ID("sway-soft-undo")) {
			tooltip("Ctrl+Z", .Regular)
		}
		if button("sway-soft-redo", "Redo", enabled = len(f.redo) > 0) {
			soft_go(false)
		}
		if hovered(clay.ID("sway-soft-redo")) {
			tooltip("Ctrl+R", .Regular)
		}
	}
}

@(private = "file")
soft_default_size :: proc() -> f32 {
	return app.sway.soft.size > 0 ? app.sway.soft.size : app.sway.height * 0.06
}

// The place on the model's surface under the pointer, as it is at rest, and
// the way out of it.
@(private = "file")
soft_surface :: proc(box: clay.BoundingBox, at: [2]f32) -> (point, normal: [3]f32, found: bool) {
	s := &app.sway
	view := &s.view
	rows := camera_rows(view, s.camera)
	origin, scale := camera_fit(view, s.camera, box)
	near := -max(f32)
	for t in view.triangles {
		a, da := project(rows, origin, scale, view.look, view.positions[t[0]])
		b, db := project(rows, origin, scale, view.look, view.positions[t[1]])
		c, dc := project(rows, origin, scale, view.look, view.positions[t[2]])
		area := (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x)
		if abs(area) < 1e-6 {
			continue
		}
		u := ((b.x - at.x) * (c.y - at.y) - (b.y - at.y) * (c.x - at.x)) / area
		v := ((c.x - at.x) * (a.y - at.y) - (c.y - at.y) * (a.x - at.x)) / area
		w := 1 - u - v
		if u < 0 || v < 0 || w < 0 {
			continue
		}
		if depth := u * da + v * db + w * dc; depth > near {
			near, found = depth, true
			point = view.rest_positions[t[0]] * u + view.rest_positions[t[1]] * v + view.rest_positions[t[2]] * w
			normal = linalg.normalize0(view.rest_normals[t[0]] * u + view.rest_normals[t[1]] * v + view.rest_normals[t[2]] * w)
		}
	}
	return point, normal, found && normal != {}
}

// A click on the model while one is being added.
sway_soft_click :: proc(box: clay.BoundingBox) {
	s := &app.sway
	f := &s.soft
	session := sway_session()
	if session == nil {
		return
	}
	point, normal, found := soft_surface(box, ui.pointer)
	if !found {
		return
	}
	spot := domain.Soft_Spot {
		name   = domain.soft_name(session.source.skeleton, f.now.spots, ui.ctx.allocator),
		at     = point,
		normal = normal,
		radius = soft_default_size(),
	}
	if len(domain.soft_bones(session.source.skeleton, session.source.meshes, {spot}, context.temp_allocator)) == 0 {
		s.error = strings.clone("No bone moves the skin there. Click a part of the body that moves with the skeleton.", ui.ctx.allocator)
		return
	}
	s.error = ""
	spots := soft_spots(1)
	append(&spots, spot)
	soft_use({spots[:], f.now.out})
	f.adding, f.show = false, spot.name
}

// Settings of the soft bones among the picked chains, over the chain's own.
sway_soft_panel :: proc() {
	s := &app.sway
	f := &s.soft
	session := sway_session()
	if session == nil {
		return
	}
	bone := ""
	for p, i in s.picked {
		if p && i < len(s.chains) && domain.soft_is(s.chains[i].name) {
			bone = s.chains[i].name
			break
		}
	}
	if bone == "" {
		return
	}
	at := soft_spot_of(bone)
	if column(SPACE_2) {
		label("Soft bone", ui.theme.text, SIZE_SMALL, .Semibold)
		if at >= 0 {
			spot := f.now.spots[at]
			unit := session.unit_meters * 100
			size := (f.sizing == spot.name ? f.radius : spot.radius) * unit
			_ = scrub("sway-soft-size", "Size (cm)", &size, 0.5, 0.5, 200)
			radius := size / unit
			if abs(radius - spot.radius) > 1e-5 * spot.radius {
				f.sizing, f.radius = spot.name, radius
			}
			if f.sizing == spot.name && !(ui.scrubbing != 0 && ui.down) {
				if abs(f.radius - spot.radius) > 1e-5 * spot.radius {
					spots := soft_spots()
					spots[at].radius = f.radius
					soft_use({spots[:], f.now.out})
					f.size, f.show = f.radius, spot.name
				}
				f.sizing = ""
			}
			both := !spot.alone
			if switch_row("sway-soft-both", "On both sides", &both) {
				spots := soft_spots()
				spots[at].alone = !both
				soft_use({spots[:], f.now.out})
				f.show = spot.name
			}
			muted("The coloured skin moves. A bigger size reaches further.", SIZE_SMALL)
		} else {
			muted("It is part of the model. Remove it to give its skin back.", SIZE_SMALL)
		}
		if button("sway-soft-remove", "Remove soft bone") {
			if at >= 0 {
				spots := soft_spots()
				ordered_remove(&spots, at)
				soft_use({spots[:], f.now.out})
				return
			}
			out := make([dynamic]string, ui.ctx.allocator)
			append(&out, ..f.now.out)
			for p, i in s.picked {
				if p && i < len(s.chains) && domain.soft_is(s.chains[i].name) && soft_spot_of(s.chains[i].name) < 0 {
					append(&out, strings.clone(s.chains[i].name, ui.ctx.allocator))
				}
			}
			soft_use({f.now.spots, out[:]})
		}
	}
}

// How much of each point's skin the picked soft bones move, worked out when
// others are picked or the view is made anew.
sway_soft_shares :: proc() {
	s := &app.sway
	f := &s.soft
	session := sway_session()
	view := &s.view
	if session == nil || view.source == nil {
		return
	}
	bones := make([]bool, len(session.source.skeleton.bones), context.temp_allocator)
	key := strings.builder_make(context.temp_allocator)
	for p, i in s.picked {
		if p && i < len(s.chains) && domain.soft_is(s.chains[i].name) {
			bones[s.chains[i].bones[0]] = true
			fmt.sbprintf(&key, "%d ", s.chains[i].bones[0])
		}
	}
	if strings.to_string(key) == f.shared {
		return
	}
	if strings.builder_len(key) == 0 {
		f.shares, f.shared = nil, ""
		return
	}
	context.allocator = virtual.arena_allocator(&view.arena)
	f.shared = strings.clone(strings.to_string(key))
	if len(f.shares) != len(view.positions) {
		f.shares = make([]f32, len(view.positions))
	}
	base := 0
	for m in view.meshes {
		for _, v in m.positions {
			share: f32
			if v < len(m.joints) && v < len(m.weights) {
				for k in 0 ..< 4 {
					if j := int(m.joints[v][k]); j < len(bones) && bones[j] {
						share += m.weights[v][k]
					}
				}
			}
			f.shares[base + v] = share
		}
		base += len(m.positions)
	}
}

// That skin coloured over the model, on the side that faces the viewer.
@(private = "file")
soft_draw_skin :: proc(rows: [3][3]f32, origin: [2]f32, scale: f32) {
	s := &app.sway
	f := &s.soft
	view := &s.view
	if len(f.shares) != len(view.positions) || !s.camera.show_mesh {
		return
	}
	color := to_fcolor(ui.theme.accent)
	corners := make([dynamic]sdl.Vertex, context.temp_allocator)
	for t in view.triangles {
		if f.shares[t[0]] <= 0 && f.shares[t[1]] <= 0 && f.shares[t[2]] <= 0 || linalg.dot(view.normals[t[0]] + view.normals[t[1]] + view.normals[t[2]], rows[2]) <= 0 {
			continue
		}
		for v in t {
			at, _ := project(rows, origin, scale, view.look, view.positions[v])
			mark := color
			mark.a = 0.6 * min(f.shares[v], 1)
			append(&corners, sdl.Vertex{position = {at.x, at.y}, color = mark})
		}
	}
	if len(corners) > 0 {
		_ = sdl.RenderGeometry(ui.renderer, nil, raw_data(corners), i32(len(corners)), nil, 0)
	}
}

// The size around the pointer while one is added, and around a spot whose
// size is dragged.
sway_soft_draw :: proc(box: clay.BoundingBox) {
	s := &app.sway
	f := &s.soft
	view := &s.view
	color := to_fcolor(ui.theme.accent)
	dark := sdl.FColor{0, 0, 0, 0.55}
	rows := camera_rows(view, s.camera)
	origin, scale := camera_fit(view, s.camera, box)
	soft_draw_skin(rows, origin, scale)
	if f.adding && hovered(clay.ID("sway-canvas")) {
		if _, _, found := soft_surface(box, ui.pointer); found {
			ring(ui.pointer, soft_default_size() * scale, px(4), dark)
			ring(ui.pointer, soft_default_size() * scale, px(2), color)
			disc(ui.pointer, px(3), color)
		}
	}
	if f.sizing != "" {
		for b in domain.soft_bones(s.opened.sway.session.source.skeleton, s.opened.sway.session.source.meshes, f.now.spots, context.temp_allocator) {
			if soft_shown(b.name, f.sizing) {
				at, _ := project(rows, origin, scale, view.look, b.at)
				ring(at, f.radius * scale, px(4), dark)
				ring(at, f.radius * scale, px(2), color)
			}
		}
	}
}

// What is asked for, in a job's own memory: the window may close before it ends.
sway_soft_asked :: proc(allocator: mem.Allocator) -> (out: usecases.Soft_Request) {
	now := app.sway.soft.now
	out.spots = make([]domain.Soft_Spot, len(now.spots), allocator)
	for s, i in now.spots {
		out.spots[i] = s
		out.spots[i].name = strings.clone(s.name, allocator)
	}
	out.out = make([]string, len(now.out), allocator)
	for name, i in now.out {
		out.out[i] = strings.clone(name, allocator)
	}
	return
}

sway_soft_hint :: proc() -> string {
	return app.sway.soft.adding ? "Click where it should bounce: chest, belly, butt · Esc to stop" : ""
}

// What the command line is told of them.
sway_soft_command :: proc() -> string {
	return presenters.soft_command(app.sway.soft.now)
}
