package main

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:slice"
import "core:strings"

import sdl "vendor:sdl3"

import "../domain"
import "../formats/model"
import "../presenters"
import "../usecases"
import clay "../vendor/clay"

// Sway's moving preview: the model shaken, or playing a clip (its own, or one
// of the s&box Human's when it has that skeleton), with every swayed bone
// worked out here as a spring of the chain's stiffness and damping that
// follows the bone it hangs from, kept to what its joint allows; a loose one
// hangs by its weight. It shows what the settings do; s&box runs its own
// physics on the bodies written.

Sway_Motion :: enum {
	None,
	Shake,
	Clip,
}

// A swayed bone's far end: where it is, how fast it moves and where the
// animation alone would have it.
Sway_Tip :: struct {
	at, speed, goal: [3]f32,
	// Where the bone itself was.
	root:            [3]f32,
	live:            bool,
}

Sway_Play :: struct {
	motion:      Sway_Motion,
	// When it began (SDL ticks); fixed, when not negative, is the moment
	// shown instead (a screenshot's).
	start:       u64,
	fixed:       f32,
	// The seconds worked out so far, and every bone's far end.
	clock:       f32,
	tips:        [dynamic]Sway_Tip,
	// The body's own parts a chain can lie on, as they are when it begins.
	parts:       [dynamic]domain.Sway_Part,
	// The s&box Human read for its clips, and the install it came from.
	stock:       ^Job,
	stock_for:   string,
	// Whether the model has the Human's bones, and for which model that
	// was found out.
	stock_fits:  bool,
	fits_for:    ^Job,
	// The clip being read, the one playing, and whether it is the model's own.
	loading:     ^Job,
	clip:        ^Job,
	own:         bool,
	name:        string,
	// A clip to play as soon as the list has one of that name.
	want:        string,
	filter:      Field,
	// Each of the clip's bones in the model (-1 for none), what the clip's
	// bones are at rest, and the model's size beside the clip's.
	bones:       [dynamic]int,
	ratio:       f32,
	// The bone the body hangs from, held in place while a clip plays.
	anchor:      int,
}

// How long the shake plays (seconds), how hard it pushes (radians a second)
// and the step the springs are worked out in.
@(private = "file")
SHAKE_SECONDS :: 3
@(private = "file")
SHAKE_SPEED :: 4
@(private = "file")
SWAY_STEP :: f32(1) / 240

// The most clips listed at once.
@(private = "file")
CLIPS_SHOWN :: 80

@(private = "file")
STOCK_HUMAN :: "addons/citizen/Assets/models/citizen_human/human.vmdl"

sway_play_closed :: proc() {
	p := &app.sway.play
	job_drop(&p.stock)
	job_drop(&p.loading)
	job_drop(&p.clip)
	delete(p.tips)
	delete(p.parts)
	delete(p.bones)
}

// A new model: nothing moves and no clip is held.
sway_play_reset :: proc() {
	p := &app.sway.play
	job_drop(&p.loading)
	job_drop(&p.clip)
	p.motion, p.name, p.fits_for = .None, "", nil
	p.fixed = -1
	clear(&p.tips)
}

sway_play_busy :: proc() -> bool {
	p := &app.sway.play
	return p.loading != nil || p.want != "" && p.stock != nil && !job_done(p.stock)
}

sway_play_job_run :: proc(job: ^Job, s: usecases.Services) {
	engine := job.engine.? or_else {}
	#partial switch job.kind {
	case .Sway_Stock:
		job.source, job.error = usecases.retarget_open(s, job.path, context.allocator, engine.path, false)
		job.ok = job.error == ""
	case .Sway_Clip:
		from := job.reads[0]
		source := from.kind == .Sway_Stock ? from.source : from.sway.session.source
		job.clip, job.error = usecases.retarget_load_clip(s, source, job.sway.clip)
		job.ok = job.error == ""
	}
}

// The Human's clips, once read and when the model has its bones.
@(private = "file")
sway_stock :: proc() -> ^usecases.Retarget_Source {
	s := &app.sway
	p := &s.play
	session := sway_session()
	if session == nil || p.stock == nil || !job_done(p.stock) || !p.stock.ok {
		return nil
	}
	if p.fits_for != s.opened {
		p.fits_for = s.opened
		matched := 0
		for b in p.stock.source.skeleton.bones {
			matched += int(model.find_bone(session.source.skeleton, b.name) >= 0)
		}
		p.stock_fits = matched >= 20
	}
	return p.stock_fits ? &p.stock.source : nil
}

sway_play_poll :: proc() {
	s := &app.sway
	p := &s.play
	session := sway_session()
	if engine, ok := app.engine.?; ok && session != nil && (p.stock == nil || p.stock_for != engine.path) {
		job_drop(&p.stock)
		p.stock_for = strings.clone(engine.path, ui.ctx.allocator)
		job := job_new(.Sway_Stock)
		job.path = job_text(job, fmt.tprintf("%s/%s", strings.trim_right(engine.path, "/\\"), STOCK_HUMAN))
		job.engine = app.engine
		p.stock = job_go(job)
	}
	if p.want != "" && session != nil && p.loading == nil && (p.stock == nil || job_done(p.stock)) {
		want := p.want
		p.want = ""
		sway_play_named(want)
	}
	if p.loading != nil && job_done(p.loading) {
		if !p.loading.ok {
			s.error = strings.clone(p.loading.error, ui.ctx.allocator)
			job_drop(&p.loading)
		} else {
			job_drop(&p.clip)
			p.clip, p.loading = p.loading, nil
			sway_clip_begin()
		}
		windows[.Sway].again = true
	}
}

// Starts the clip just read: its bones found in the model, and the springs
// set at rest.
@(private = "file")
sway_clip_begin :: proc() {
	s := &app.sway
	p := &s.play
	session := sway_session()
	if session == nil || p.clip == nil {
		return
	}
	skeleton := session.source.skeleton
	from := p.clip.reads[0]
	p.own = from.kind != .Sway_Stock
	clear(&p.bones)
	p.ratio = 1
	if p.own {
		// Soft bones put in or taken out leave the others other numbers.
		own := from.sway.session.source.skeleton.bones
		for i in 0 ..< p.clip.clip.bone_count {
			append(&p.bones, i < len(own) ? model.find_bone(skeleton, own[i].name) : -1)
		}
	} else {
		// The model's bones beside the Human's: how much longer they are.
		ours, theirs: f32
		for b in from.source.skeleton.bones {
			m := model.find_bone(skeleton, b.name)
			append(&p.bones, m)
			if m >= 0 && b.parent >= 0 && skeleton.bones[m].parent >= 0 {
				ours += linalg.length(skeleton.bones[m].rest.translation)
				theirs += linalg.length(b.rest.translation)
			}
		}
		if theirs > 0 && ours > 0 {
			p.ratio = ours / theirs
		}
	}
	// The body hangs from the bone with the most below it, a root's child
	// when that carries nearly all of it.
	below := make([]int, len(skeleton.bones), context.temp_allocator)
	for i := len(skeleton.bones) - 1; i >= 0; i -= 1 {
		below[i] += 1
		if parent := skeleton.bones[i].parent; parent >= 0 {
			below[parent] += below[i]
		}
	}
	p.anchor = 0
	for b, i in skeleton.bones {
		if b.parent < 0 && below[i] > below[p.anchor] {
			p.anchor = i
		}
	}
	for b, i in skeleton.bones {
		if b.parent >= 0 && skeleton.bones[b.parent].parent < 0 && below[i] * 5 >= below[b.parent] * 3 && (skeleton.bones[p.anchor].parent < 0 || below[i] > below[p.anchor]) {
			p.anchor = i
		}
	}
	sway_motion_begin(.Clip)
}

@(private = "file")
sway_motion_begin :: proc(motion: Sway_Motion) {
	p := &app.sway.play
	p.motion = motion
	p.start = sdl.GetTicks()
	p.clock = 0
	for &t in p.tips {
		t.live = false
	}
	clear(&p.parts)
	if session := sway_session(); session != nil {
		append(&p.parts, ..domain.sway_parts(session.source.skeleton, session.source.meshes, app.sway.chains[:], session.mapping, context.temp_allocator))
	}
	app.sway.posed = true
	windows[.Sway].again = true
}

sway_shake :: proc() {
	sway_motion_begin(.Shake)
}

sway_stop :: proc() {
	p := &app.sway.play
	p.motion = .None
	app.sway.posed = true
	windows[.Sway].again = true
}

// A clip the preview can play: the model's own, or the Human's.
@(private = "file")
Sway_Clip_Row :: struct {
	name:  string,
	own:   bool,
	index: int,
}

@(private = "file")
sway_clip_rows :: proc() -> []Sway_Clip_Row {
	rows := make([dynamic]Sway_Clip_Row, context.temp_allocator)
	session := sway_session()
	if session == nil {
		return nil
	}
	for c, i in session.source.clips {
		append(&rows, Sway_Clip_Row{c.name, true, i})
	}
	if stock := sway_stock(); stock != nil {
		for c, i in stock.clips {
			append(&rows, Sway_Clip_Row{c.name, false, i})
		}
	}
	return rows[:]
}

@(private = "file")
sway_play_row :: proc(row: Sway_Clip_Row) {
	s := &app.sway
	p := &s.play
	job_drop(&p.loading)
	job := job_new(.Sway_Clip)
	job.engine = app.engine
	job.sway.clip = row.index
	p.name = strings.clone(row.name, ui.ctx.allocator)
	p.loading = job_go_reading(job, row.own ? s.opened : p.stock)
	windows[.Sway].again = true
}

// Plays the first clip of that name (any case), else the first that starts
// with it, else the first that holds it.
sway_play_named :: proc(text: string) -> bool {
	rows := sway_clip_rows()
	needle := strings.to_lower(text, context.temp_allocator)
	for pass in 0 ..< 3 {
		for row in rows {
			name := strings.to_lower(row.name, context.temp_allocator)
			if pass == 0 && name == needle || pass == 1 && strings.has_prefix(name, needle) || pass == 2 && strings.contains(name, needle) {
				sway_play_row(row)
				return true
			}
		}
	}
	return false
}

// A screenshot's clip and moment.
sway_play_shot :: proc(clip: string, seconds: f32) {
	p := &app.sway.play
	p.fixed = seconds
	if clip != "" {
		p.want = strings.clone(clip, ui.ctx.allocator)
	} else {
		sway_shake()
	}
}

// The model's bones as the clip has them at a moment, each beside its parent;
// at rest where no clip plays.
@(private = "file")
sway_local :: proc(local: []domain.Transform, time: f32) {
	p := &app.sway.play
	session := sway_session()
	skeleton := session.source.skeleton
	for b, i in skeleton.bones {
		local[i] = b.rest
	}
	if p.motion != .Clip || p.clip == nil {
		return
	}
	clip := p.clip.clip
	if clip.frames == 0 || clip.fps <= 0 {
		return
	}
	length := f32(clip.frames - 1) / clip.fps
	pose := make([]domain.Transform, clip.bone_count, context.temp_allocator)
	model.clip_pose(clip, length > 0 ? math.mod(time, length) : 0, pose)
	stock := p.own ? nil : p.clip.reads[0].source.skeleton.bones
	for m, h in p.bones {
		if m < 0 || h >= len(pose) {
			continue
		}
		if p.own {
			local[m] = pose[h]
			continue
		}
		// A root keeps where the model has it: the body plays in place.
		if skeleton.bones[m].parent < 0 {
			continue
		}
		local[m].rotation = pose[h].rotation
		local[m].translation += (pose[h].translation - stock[h].rest.translation) * p.ratio
	}
}

// The bones in the world for one pose, the swayed ones as their springs leave
// them; step > 0 moves the springs on by that long first.
@(private = "file")
sway_step :: proc(local, posed, rest: []domain.Transform, chain, place: []int, ways: []Sway_Limit, rests: []domain.Sway_Part, step: f32) {
	s := &app.sway
	p := &s.play
	view := &s.view
	skeleton := sway_session().source.skeleton
	for b, i in skeleton.bones {
		posed[i] = b.parent < 0 ? local[i] : model.transform_mul(posed[b.parent], local[i])
	}
	// A clip plays in place: the body's travel over the floor is taken out.
	shift: [3]f32
	if p.motion == .Clip && p.anchor < len(skeleton.bones) {
		shift = posed[p.anchor].translation - rest[p.anchor].translation
		shift -= view.up * linalg.dot(shift, view.up)
	}
	stops := make([]Sway_Stop, len(rests), context.temp_allocator)
	for part, i in rests {
		to_body := model.transform_mul(posed[part.bone], model.transform_inverse(rest[part.bone]))
		stops[i] = {model.transform_point(to_body, part.from) - shift, model.transform_point(to_body, part.to) - shift, part.radius}
	}
	for b, i in skeleton.bones {
		target := local[i]
		if b.parent < 0 {
			target.translation -= shift
		} else {
			target = model.transform_mul(posed[b.parent], local[i])
		}
		posed[i] = target
		if chain[i] < 0 {
			continue
		}
		c := s.chains[chain[i]]
		// A worn part's bones do not slide, and nothing moves a free one.
		if c.hold.joint == .Prismatic || c.hold.joint == .Null {
			continue
		}
		k := place[i]
		far := rest[i].translation + c.tip_way * c.tip
		if k + 1 < len(c.bones) {
			far = rest[c.bones[k + 1]].translation
		}
		arm := model.rotate(linalg.quaternion_inverse(rest[i].rotation), far - rest[i].translation)
		length := linalg.length(arm)
		if length < 1e-5 {
			continue
		}
		goal := target.translation + model.rotate(target.rotation, arm)
		tip := &p.tips[i]
		if !tip.live {
			tip^ = {at = goal, goal = goal, root = target.translation, live = true}
			if p.motion == .Shake {
				// A hinge is pushed the way it swings.
				push := view.left
				if line := ways[chain[i]].line; line != {} {
					push = linalg.cross(line, linalg.normalize(goal - target.translation))
					if -c.hold.low > c.hold.high {
						push = -push
					}
				}
				tip.speed = push * length * SHAKE_SPEED
			}
		}
		if step > 0 {
			count := len(c.bones)
			taper := count > 1 ? 1 - domain.SWAY_TAPER * f32(k) / f32(count - 1) : 1
			w := 2 * math.PI * c.settings.stiffness * taper
			// Damped against the animation's own motion, so a steady walk
			// leaves the chain where it hangs.
			carried := (goal - tip.goal) / step
			if c.hold.loose {
				pull := view.up * (-9.81 / max(sway_session().unit_meters, 1e-6)) - SWAY_LOOSE_DRAG * c.settings.damping * (tip.speed - carried)
				tip.speed += pull * step
			} else {
				tip.speed = domain.sway_spring_speed(tip.at, tip.speed, goal, carried, w, c.settings.damping, step)
			}
			tip.at += tip.speed * step
			tip.goal = goal
		}
		way := tip.at - target.translation
		if linalg.length(way) < 1e-6 {
			way = goal - target.translation
		}
		way = linalg.normalize(way)
		home := linalg.normalize(goal - target.translation)
		if held := sway_held(c.hold, ways[chain[i]], target.rotation * linalg.quaternion_inverse(rest[i].rotation), home, way); held != way {
			// What runs into the limit stops there.
			away := way - held
			if out := linalg.length(away); out > 1e-6 {
				away /= out
				tip.speed -= away * max(linalg.dot(tip.speed, away), 0)
			}
			way = held
		}
		for stop, part in stops {
			if domain.sway_shares_joint(c, k, rests[part].bone) {
				continue
			}
			// What runs into the body lies on it.
			at := target.translation + way * length
			line := stop.to - stop.from
			along := linalg.dot(line, line) > 0 ? clamp(linalg.dot(at - stop.from, line) / linalg.dot(line, line), 0, 1) : 0
			off := at - (stop.from + line * along)
			far_off, room := linalg.length(off), stop.radius + c.radii[k]
			if far_off < room && far_off > 1e-6 {
				off /= far_off
				way = linalg.normalize(at + off * (room - far_off) - target.translation)
				tip.speed -= off * min(linalg.dot(tip.speed, off), 0)
			}
		}
		tip.at = target.translation + way * length
		if step > 0 {
			// The bone keeps its length: a fall along it is no swing.
			if c.hold.loose {
				tip.speed -= way * linalg.dot(tip.speed - (target.translation - tip.root) / step, way)
			}
			tip.root = target.translation
		}
		turn := linalg.quaternion_between_two_vector3_f32(home, way)
		posed[i].rotation = turn * target.rotation
	}
	for c in s.chains {
		if c.settings.on && domain.sway_end_name(c) != "" && c.hold.joint != .Prismatic {
			before := slice.clone(posed, context.temp_allocator)
			sway_reach_end(c, posed, rest, step)
			sway_follow_chain(c, before, posed)
		}
	}
}

// Takes what hangs from a chain along with where its end being held has moved
// its bones since before.
@(private = "file")
sway_follow_chain :: proc(c: domain.Sway_Chain, before, posed: []domain.Transform) {
	p := &app.sway.play
	moved := make([]bool, len(posed), context.temp_allocator)
	for b in c.bones {
		moved[b] = true
	}
	for bone, i in sway_session().source.skeleton.bones {
		if moved[i] || bone.parent < 0 || !moved[bone.parent] {
			continue
		}
		moved[i] = true
		by := model.transform_mul(posed[bone.parent], model.transform_inverse(before[bone.parent]))
		posed[i] = model.transform_mul(by, before[i])
		tip := &p.tips[i]
		tip.at, tip.root = model.transform_point(by, tip.at), model.transform_point(by, tip.root)
	}
}

// Brings a chain's far end back to the bone it is fastened to: from there and
// from its root in turn, each bone keeping its length.
@(private = "file")
sway_reach_end :: proc(c: domain.Sway_Chain, posed, rest: []domain.Transform, step: f32) {
	p := &app.sway.play
	count := len(c.bones)
	at := make([][3]f32, count + 1, context.temp_allocator)
	length := make([]f32, count, context.temp_allocator)
	last := c.bones[count - 1]
	for b, k in c.bones {
		at[k] = posed[b].translation
		at[k + 1] = p.tips[b].live ? p.tips[b].at : posed[b].translation
		length[k] = linalg.length(at[k + 1] - at[k])
	}
	from := make([][3]f32, count + 1, context.temp_allocator)
	copy(from, at)
	hook := rest[c.end.bone]
	held := posed[c.end.bone]
	goal := held.translation + model.rotate(held.rotation, model.rotate(linalg.quaternion_inverse(hook.rotation), rest[last].translation + c.tip_way * c.tip - hook.translation))
	for _ in 0 ..< 12 {
		at[count] = goal
		for k := count - 1; k >= 0; k -= 1 {
			if way := at[k] - at[k + 1]; linalg.length(way) > 1e-6 {
				at[k] = at[k + 1] + linalg.normalize(way) * length[k]
			}
		}
		at[0] = from[0]
		for k in 0 ..< count {
			if way := at[k + 1] - at[k]; linalg.length(way) > 1e-6 {
				at[k + 1] = at[k] + linalg.normalize(way) * length[k]
			}
		}
	}
	for b, k in c.bones {
		if length[k] < 1e-6 {
			continue
		}
		turn := linalg.quaternion_between_two_vector3_f32(linalg.normalize(from[k + 1] - from[k]), linalg.normalize(at[k + 1] - at[k]))
		posed[b].translation, posed[b].rotation = at[k], turn * posed[b].rotation
		tip := &p.tips[b]
		if step > 0 {
			tip.speed += (at[k + 1] - tip.at) / step
		}
		tip.at = at[k + 1]
		tip.root = at[k]
	}
}

// A part of the body as it stands now.
@(private = "file")
Sway_Stop :: struct {
	from, to: [3]f32,
	radius:   f32,
}

// The line a hinge turns about, in the model at rest; none for one about the
// bone itself, which does not swing.
@(private = "file")
Sway_Limit :: struct {
	line: [3]f32,
}

// How strongly the air slows a loose chain in the preview, at damping 1.
@(private = "file")
SWAY_LOOSE_DRAG :: 4

// Where a joint lets a bone point: way itself, or the nearest it allows. home
// is where the animation has it, turned how the bone's parent stands now.
@(private = "file")
sway_held :: proc(h: domain.Sway_Hold, limit: Sway_Limit, turned: quaternion128, home, way: [3]f32) -> [3]f32 {
	#partial switch h.joint {
	case .Conical:
		angle := math.acos(clamp(linalg.dot(home, way), -1, 1))
		most := h.swing * math.RAD_PER_DEG
		if angle <= most {
			return way
		}
		about := linalg.cross(home, way)
		if linalg.length(about) < 1e-6 {
			return home
		}
		return model.rotate(linalg.quaternion_angle_axis_f32(most, linalg.normalize(about)), home)
	case .Revolute:
		if limit.line == {} {
			return home
		}
		line := model.rotate(turned, limit.line)
		angle := math.atan2(linalg.dot(linalg.cross(home, way), line), linalg.dot(home, way) - linalg.dot(home, line) * linalg.dot(way, line))
		angle = clamp(angle, h.low * math.RAD_PER_DEG, h.high * math.RAD_PER_DEG)
		return model.rotate(linalg.quaternion_angle_axis_f32(angle, line), home)
	}
	return way
}

// Poses the model: at rest, or as the shake or the clip has it now.
sway_view_pose :: proc() {
	s := &app.sway
	p := &s.play
	session := sway_session()
	view := &s.view
	if session == nil || view.source == nil {
		return
	}
	skeleton := session.source.skeleton
	n := len(skeleton.bones)
	if len(view.world) != n {
		return
	}
	s.posed = false
	s.canvas.shown = {}
	rest := make([]domain.Transform, n, context.temp_allocator)
	model.rest_world(skeleton, rest)
	time: f32 = -1
	if p.motion != .None {
		time = p.fixed >= 0 ? p.fixed : f32(sdl.GetTicks() - p.start) / 1000
		if p.motion == .Shake && p.fixed < 0 && time > SHAKE_SECONDS {
			p.motion, time = .None, -1
		} else if p.fixed < 0 {
			windows[.Sway].again = true
		}
	}
	if time < 0 {
		for t, i in rest {
			view.world[i] = linalg.matrix4_from_trs_f32(t.translation, t.rotation, t.scale)
			view.joints[i] = t.translation
		}
		copy(view.positions, view.rest_positions)
		copy(view.normals, view.rest_normals)
		view.pose_version += 1
		return
	}
	chain := make([]int, n, context.temp_allocator)
	place := make([]int, n, context.temp_allocator)
	for &c in chain {
		c = -1
	}
	for c, i in s.chains {
		if !c.settings.on {
			continue
		}
		for b, k in c.bones {
			chain[b], place[b] = i, k
		}
	}
	ways := make([]Sway_Limit, len(s.chains), context.temp_allocator)
	rig: domain.Rig
	for c, i in s.chains {
		if !c.settings.on || c.hold.joint != .Revolute || c.hold.axis == .Bone {
			continue
		}
		if len(rig.world) == 0 {
			rig = domain.analyze(skeleton, context.temp_allocator)
		}
		along := domain.sway_along(c, rig.position)
		ways[i].line = domain.sway_joint_line(rig, c.hold, along, along)
	}
	if len(p.tips) != n {
		resize(&p.tips, n)
		for &t in p.tips {
			t = {}
		}
		p.clock = 0
	}
	// A long gap (the window was hidden) is not caught up with.
	if p.fixed < 0 && time - p.clock > 1 {
		p.clock = time - 1
	}
	local := make([]domain.Transform, n, context.temp_allocator)
	posed := make([]domain.Transform, n, context.temp_allocator)
	rests := domain.sway_rests(p.parts[:], s.chains[:], skeleton, s.height, context.temp_allocator)
	for p.clock + SWAY_STEP <= time {
		p.clock += SWAY_STEP
		sway_local(local, p.clock)
		sway_step(local, posed, rest, chain, place, ways, rests, SWAY_STEP)
	}
	sway_local(local, time)
	sway_step(local, posed, rest, chain, place, ways, rests, 0)
	for t, i in posed {
		view.world[i] = linalg.matrix4_from_trs_f32(t.translation, t.rotation, t.scale)
		view.joints[i] = t.translation
	}
	view_skin(view)
	view.pose_version += 1
}

// The preview's controls: the shake, and the clips to play.
sway_play_panel :: proc() {
	s := &app.sway
	p := &s.play
	t := ui.theme
	if column(SPACE_2) {
		if row() {
			if button("sway-shake", "Shake") {
				sway_shake()
			}
			if hovered(clay.ID("sway-shake")) {
				tooltip("Pushes every swayed chain sideways and lets it settle.", .Regular)
			}
			if button("sway-stop", "Stop", enabled = p.motion != .None) {
				sway_stop()
			}
		}
		rows := sway_clip_rows()
		switch {
		case p.loading != nil:
			muted(fmt.tprintf("Reading %s…", p.name), SIZE_SMALL)
		case p.motion == .Clip:
			label(fmt.tprintf("Playing %s", p.name), t.text, SIZE_SMALL)
		}
		if len(rows) == 0 {
			switch {
			case p.stock != nil && !job_done(p.stock):
				muted("Reading the s&box Human's animations…", SIZE_SMALL)
			case app.engine == nil:
				muted("With s&box found, a model on the Human skeleton plays the Human's animations here.", SIZE_SMALL)
			case:
				muted("The model has no animations of its own and is not on the s&box Human skeleton, whose animations would play here.", SIZE_SMALL)
			}
			return
		}
		// The usual ones, a click away.
		if row(SPACE_1) {
			for word, i in ([?]string{"Idle", "Walk", "Run"}) {
				if button("sway-quick", word, index = u32(i)) {
					sway_play_named(word)
				}
			}
		}
		list := clay.ID("sway-clips")
		if field("sway-clip-filter", &p.filter, "Filter animations", path = true) {
			if data := clay.GetScrollContainerData(list); data.found {
				data.scrollPosition.y = 0
			}
		}
		needle := strings.to_lower(strings.trim_space(field_text(&p.filter)), context.temp_allocator)
		shown, more := 0, 0
		if clay.UI(list)({
			layout = {sizing = {grow(), fixed(132)}, layoutDirection = .TopToBottom},
			clip = {vertical = true, childOffset = clay.GetScrollOffset()},
		}) {
			for r, n in rows {
				if needle != "" && !strings.contains(strings.to_lower(r.name, context.temp_allocator), needle) {
					continue
				}
				if shown >= CLIPS_SHOWN {
					more += 1
					continue
				}
				shown += 1
				id := clay.ID("sway-clip", u32(n))
				if clicked(id) {
					sway_play_row(r)
				}
				playing := p.motion == .Clip && p.clip != nil && p.name == r.name && p.own == r.own
				if clay.UI(id)(mesh_row(id, playing)) {
					label(elide(r.name, .Mono, pxu(SIZE_SMALL), px(220)), t.text, SIZE_SMALL, .Mono, .None)
				}
			}
			if shown == 0 {
				muted("No matching animations", SIZE_SMALL)
			}
		}
		if more > 0 {
			muted(fmt.tprintf("%s more: filter to find them", presenters.plural(more, "animation", "animations")), SIZE_SMALL)
		}
		muted("The preview works the sway out itself from the same settings, and stops chains only at the back, chest and legs. s&box runs its own physics on them, so expect small differences.", SIZE_SMALL)
	}
}
