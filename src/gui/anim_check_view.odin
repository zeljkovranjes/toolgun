package main

import "core:math"
import "core:math/linalg"
import "core:mem/virtual"
import "core:slice"

import "../domain"
import clay "../vendor/clay"

// The Animation check window's model: playing the clip chosen, with what the
// chosen finding is about marked on it, the feet that stand, and its balance.

Anim_Draw :: struct {}

// A clip's balance frame by frame, for the view to draw.
Anim_Balance :: struct {
	// The middle of the whole weight.
	centre:  [][3]f32,
	// Where on the ground weight and motion press together.
	pressed: [][3]f32,
	// The corners of what the body stands on, in order round it; none in the air.
	stand:   [][][3]f32,
	// What stands cannot bear the weight.
	out:     []bool,
}

// What is marked on the skin: a finding's part, or the limb chosen under Body.
Anim_Marked :: struct {
	finding: domain.Anim_Kind,
	part:    string,
	limb:    int,
	// Which of them it is, and the color.
	is:      enum {
		None,
		Finding,
		Limb,
	},
	warning: bool,
	// The bone with the ring, -1 for none.
	at:      int,
	// The view it was put on.
	view:    ^Job,
}

// A clip's weighing as the view draws it.
anim_balance :: proc(body: domain.Anim_Body, report: domain.Anim_Weigh_Report, allocator := context.allocator) -> (b: Anim_Balance) {
	if report.skipped != "" {
		return
	}
	b.centre, b.pressed = report.centre, report.pressed
	b.stand = make([][][3]f32, len(report.support), allocator)
	b.out = make([]bool, len(report.support), allocator)
	most := domain.anim_limits(body.contract.limits).balance
	up := body.profile.up
	along, across := domain.anim_ground_axes(body)
	for touches, f in report.support {
		if report.air[f] || len(touches) == 0 {
			continue
		}
		points := make([][2]f32, len(touches), context.temp_allocator)
		for touch, i in touches {
			points[i] = {linalg.dot(touch.at, along), linalg.dot(touch.at, across)}
		}
		ground := up * linalg.dot(report.pressed[f], up)
		round := anim_outline(points)
		b.stand[f] = make([][3]f32, len(round), allocator)
		for p, i in round {
			b.stand[f][i] = along * p.x + across * p.y + ground
		}
		b.out[f] = report.lack[f] > most
	}
	return
}

// The corners round a set of points, in order, in scratch memory.
@(private = "file")
anim_outline :: proc(points: [][2]f32) -> [][2]f32 {
	if len(points) < 3 {
		return points
	}
	slice.sort_by(points, proc(a, b: [2]f32) -> bool {
		return a.x != b.x ? a.x < b.x : a.y < b.y
	})
	round := make([dynamic][2]f32, context.temp_allocator)
	// Along one side, then back along the other.
	for pass in 0 ..< 2 {
		from := len(round)
		for i in 0 ..< len(points) {
			p := points[pass == 0 ? i : len(points) - 1 - i]
			for len(round) >= from + 2 {
				a, b := round[len(round) - 2], round[len(round) - 1]
				if (b.x - a.x) * (p.y - a.y) - (b.y - a.y) * (p.x - a.x) > 0 {
					break
				}
				pop(&round)
			}
			append(&round, p)
		}
		pop(&round)
	}
	return round[:]
}

// ---- the pose ---------------------------------------------------------------------------------

// A model was read: its skin is built, standing still until a clip is.
anim_view_model :: proc() {
	s := &app.anim_check
	session := &s.opened.anim.session
	view_build(&s.view, &session.source)
	view_frame(&s.view, &session.source, session.body.profile)
	s.tints = slice.clone(s.view.tints, virtual.arena_allocator(&s.view.arena))
	s.skins = slice.clone(s.view.triangle_material, virtual.arena_allocator(&s.view.arena))
	s.view_of = s.opened
	s.canvas.shown = {}
}

// The clip chosen was read: the view is sized to hold all of it.
anim_view_clip :: proc() {
	s := &app.anim_check
	view := &s.view
	body := anim_session().body
	take := &s.shown.anim.take
	s.pose_of = nil
	s.time = clamp(s.time, 0, anim_length(take))
	if take.clip.bone_count != len(view.world) || take.clip.frames == 0 {
		return
	}
	if len(body.outline) > 0 {
		anim_frame(view, body, take)
	} else {
		frame_clip(view, view.source.skeleton.bones, take.clip, body.hips)
	}
	// The floor is the one the feet were judged against.
	view.ground = take.ground - linalg.dot(view.center, view.up)
}

// Sizes the view to the skin over the whole clip, as seen by a camera that goes
// along: bones without skin may stay behind and would make the model small.
@(private = "file")
anim_frame :: proc(view: ^Rig_View, body: domain.Anim_Body, take: ^domain.Anim_Take) {
	lo := [3]f32{max(f32), max(f32), max(f32)}
	hi := -lo
	n, k := len(body.skeleton.bones), len(body.outline)
	for f in 0 ..< take.clip.frames {
		went := take.world[f * n + body.hips].translation - view.frame_joints[body.hips]
		went -= view.up * linalg.dot(went, view.up)
		for p in take.skin[f * k:][:k] {
			q := p - went
			v := [3]f32{linalg.dot(q, view.left), linalg.dot(q, view.up), linalg.dot(q, view.forward)}
			lo, hi = linalg.min(lo, v), linalg.max(hi, v)
		}
	}
	lo.y = min(lo.y, take.ground)
	pad := (hi.y - lo.y) * .04
	lo, hi = lo - pad, hi + pad
	mid := (lo + hi) / 2
	view.center = view.left * mid.x + view.up * mid.y + view.forward * mid.z
	view.height = max(hi.y - lo.y, 1e-3)
	view.half = {max((hi.x - lo.x) / 2, 1e-3), max((hi.z - lo.z) / 2, 1e-3)}
}

anim_play :: proc(delta: f32) {
	s := &app.anim_check
	take := anim_take_shown()
	length := anim_length(take)
	if !s.playing || length <= 0 {
		return
	}
	s.time += min(delta, .1) * (s.slow == 1 ? .25 : 1)
	if s.time >= length {
		if s.once {
			s.time, s.playing = length, false
		} else {
			s.time = math.mod(s.time, length)
		}
	}
	ui.again = true
}

anim_view_pose :: proc() {
	s := &app.anim_check
	view := &s.view
	take := anim_take_shown()
	anim_mark()
	if take == nil || take.clip.bone_count != len(view.world) || s.pose_of == anim_seen() && s.pose_time == s.time {
		return
	}
	s.pose_of, s.pose_time = anim_seen(), s.time
	domain.clip_pose(take.clip, s.time, view.local)
	pose_world(view, view.source.skeleton.bones)
	view_skin(view)
	view.pose_version += 1
}

// Colors the skin of what is marked, and puts back what was before. Its texture
// is left off: a color shows on dark cloth as on bare skin.
@(private = "file")
anim_mark :: proc() {
	s := &app.anim_check
	view := &s.view
	session := anim_session()
	if session == nil || view.source == nil {
		return
	}
	want := Anim_Marked{at = -1, limb = -1, view = s.view_of}
	found := anim_findings(s.clip)
	if s.limb >= 0 && s.limb < len(session.body.profile.limbs) && !s.closed.body {
		want.is, want.limb = .Limb, s.limb
	} else if s.finding >= 0 && s.finding < len(found) {
		f := found[s.finding]
		want.is, want.finding, want.part, want.warning = .Finding, f.kind, f.part, f.severity != .Fault
	}
	now := s.marked
	if now.is == want.is && now.finding == want.finding && now.part == want.part && now.limb == want.limb && now.warning == want.warning && now.view == want.view {
		return
	}
	copy(view.tints, s.tints)
	copy(view.triangle_material, s.skins)
	marked: []bool
	t := ui.theme
	color := t.accent
	switch want.is {
	case .None:
	case .Finding:
		marked, want.at = domain.anim_finding_bones(session.body, {kind = want.finding, part = want.part}, context.temp_allocator)
		color = want.warning ? t.warning : t.error
	case .Limb:
		marked = make([]bool, len(session.body.skeleton.bones), context.temp_allocator)
		domain.anim_mark_limb(session.body, want.limb, marked)
		want.at = domain.anim_limb_bone(session.body, want.limb)
	}
	if marked != nil {
		ink := [4]f32{srgb_to_linear(color.r / 255), srgb_to_linear(color.g / 255), srgb_to_linear(color.b / 255), 1}
		inked := make([]bool, len(view.positions), context.temp_allocator)
		base := 0
		for mesh in view.meshes {
			count := len(mesh.positions)
			if len(mesh.joints) == count && len(mesh.weights) == count {
				for v in 0 ..< count {
					share: f32
					for w, k in mesh.weights[v] {
						if j := int(mesh.joints[v][k]); w > 0 && j < len(marked) && marked[j] {
							share += w
						}
					}
					inked[base + v] = share > .5
				}
			}
			base += count
		}
		for corners, i in view.triangles {
			if inked[corners[0]] && inked[corners[1]] && inked[corners[2]] {
				view.triangle_material[i] = u16(len(view.materials) - 1)
				for c in corners {
					view.tints[c] = ink
				}
			}
		}
	}
	s.marked = want
	view.pose_version += 1
	ui.again = true
}

// ---- the panel --------------------------------------------------------------------------------

anim_view_panel :: proc() {
	s := &app.anim_check
	t := ui.theme
	if clay.UI()(mesh_strip()) {
		angle := int(s.camera.angle)
		if segmented("anim-angle", PREVIEW_ANGLES[:], &angle) {
			s.camera.angle = View_Angle(angle)
		}
		_ = checkbox("anim-balance", &s.balance)
		label("Balance", t.text, SIZE_SMALL, wrap = .None)
		if hovered(clay.ID("anim-balance")) {
			tooltip("Where the weight presses, and what it stands on. Red: what stands cannot bear it.", .Regular)
		}
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		if link("anim-reset-view", "Reset view", size = SIZE_SMALL) {
			s.camera = CAMERA_DEFAULT
			s.camera.angle = .Free
		}
	}
	canvas := clay.ID("anim-canvas")
	camera_input(&s.camera, hovered(canvas))
	if ui.released && s.camera.dragging {
		if !s.camera.moved && !s.closed.body {
			if data := clay.GetElementData(canvas); data.found {
				s.limb = anim_limb_at(data.boundingBox)
			}
		}
		s.camera.dragging, s.camera.moved = false, false
	}
	draw := new(Custom_Draw, context.temp_allocator)
	draw^ = Anim_Draw{}
	if clay.UI(clay.ID("anim-viewport"))({
		layout = {sizing = {grow(), grow()}},
		backgroundColor = ui.dragging && !hovered(clay.ID("anim-clips")) ? t.selection : t.viewport,
		clip = {horizontal = true, vertical = true},
	}) {
		if clay.UI(canvas)({layout = {sizing = {grow(), grow()}}, custom = {customData = draw}}) {}
	}
}

// The limb whose bones are nearest the pointer on screen; -1 for none near.
@(private = "file")
anim_limb_at :: proc(box: clay.BoundingBox) -> int {
	s := &app.anim_check
	view := &s.view
	rows := camera_rows(view, s.camera)
	origin, scale := camera_fit(view, s.camera, box)
	best, near := -1, px(24)
	for limb, i in anim_session().body.profile.limbs {
		for b, k in limb.chain.bones {
			to, _ := project(rows, origin, scale, view.look, view.joints[b])
			from := to
			if k > 0 {
				from, _ = project(rows, origin, scale, view.look, view.joints[limb.chain.bones[k - 1]])
			}
			d := to - from
			along := linalg.dot(d, d) > 0 ? clamp(linalg.dot(ui.pointer - from, d) / linalg.dot(d, d), 0, 1) : 0
			if far := linalg.length(ui.pointer - from - d * along); far < near {
				best, near = i, far
			}
		}
	}
	return best
}

anim_draw :: proc(box: clay.BoundingBox) {
	s := &app.anim_check
	view := &s.view
	session := anim_session()
	if session == nil || view.source == nil || box.width <= 0 || box.height <= 0 {
		return
	}
	t := ui.theme
	rows := camera_rows(view, s.camera)
	origin, scale := camera_fit(view, s.camera, box)
	// The camera goes along with a clip that travels.
	view.look = view.center
	if hips := session.body.hips; hips < len(view.joints) {
		d := view.joints[hips] - view.frame_joints[hips]
		view.look += d - view.up * linalg.dot(d, view.up)
	}
	draw_floor(view, rows, origin, scale, to_fcolor(t.floor))
	take := anim_take_shown()
	frame := 0
	seen := anim_seen()
	if take != nil && s.pose_of == seen {
		frame = clamp(int(math.round(s.time * take.clip.fps)), 0, take.clip.frames - 1)
		if seen.anim.body_no == s.body_no {
			anim_draw_stands(session.body, take^, frame, rows, origin, scale)
		}
		if s.balance {
			anim_draw_ground(&seen.anim.balance, take.ground, frame, rows, origin, scale)
		}
	}
	if len(view.triangles) > 0 {
		mesh_canvas_model(&s.canvas, view, rows, origin, scale, box)
	}
	if take != nil && s.pose_of == seen {
		anim_draw_other(seen, frame, rows, origin, scale)
	}
	if take != nil && s.pose_of == seen && s.balance {
		anim_draw_weight(&seen.anim.balance, take.ground, frame, rows, origin, scale)
	}
	if s.marked.at >= 0 && s.marked.at < len(view.joints) {
		p, _ := project(rows, origin, scale, view.look, view.joints[s.marked.at])
		ring(p, px(13), px(3.5), to_fcolor(t.background))
		ring(p, px(13), px(2), to_fcolor(s.marked.is == .Limb ? t.focus : s.marked.warning ? t.warning : t.error))
	}
	studio_axes(box, rows)
}

// A ring on the floor under every foot that stands.
@(private = "file")
anim_draw_stands :: proc(body: domain.Anim_Body, take: domain.Anim_Take, frame: int, rows: [3][3]f32, origin: [2]f32, scale: f32) {
	view := &app.anim_check.view
	up := view.up
	color := to_fcolor(ui.theme.success)
	for foot, i in body.feet {
		stands := false
		for run in take.stands[i] {
			stands ||= frame >= run.first && frame <= run.last
		}
		if !stands {
			continue
		}
		count := max(len(foot.soles), 1)
		middle: [3]f32
		for k in 0 ..< count {
			middle += domain.anim_sole(body, take, foot, frame, k) / f32(count)
		}
		wide := .03 * body.size
		for k in 0 ..< count {
			d := domain.anim_sole(body, take, foot, frame, k) - middle
			wide = max(wide, linalg.length(d - up * linalg.dot(d, up)))
		}
		middle += up * (take.ground - linalg.dot(middle, up))
		SIDES :: 24
		last: [2]f32
		for k in 0 ..= SIDES {
			sin, cos := math.sincos(f32(k) * math.TAU / SIDES)
			p, _ := project(rows, origin, scale, view.look, middle + (view.left * cos + view.forward * sin) * wide * .8)
			if k > 0 {
				stroke(last, p, px(2), color)
			}
			last = p
		}
	}
}

// On the floor, under the model: the way the weight goes over the clip, and the
// outline of what stands.
@(private = "file")
anim_draw_ground :: proc(b: ^Anim_Balance, ground: f32, frame: int, rows: [3][3]f32, origin: [2]f32, scale: f32) {
	if len(b.centre) == 0 {
		return
	}
	s := &app.anim_check
	view := &s.view
	t := ui.theme
	faint := to_fcolor(t.text_muted)
	faint.a = .7
	last: [2]f32
	step := max(1, len(b.centre) / 400)
	for f := 0; f < len(b.centre); f += step {
		p, _ := project(rows, origin, scale, view.look, b.centre[f] + view.up * (ground - linalg.dot(b.centre[f], view.up)))
		if f > 0 {
			stroke(last, p, max(1, px(1)), faint)
		}
		last = p
	}
	edge := b.stand[frame]
	color := to_fcolor(b.out[frame] ? t.error : t.text)
	for p, i in edge {
		from, _ := project(rows, origin, scale, view.look, p)
		to, _ := project(rows, origin, scale, view.look, edge[(i + 1) % len(edge)])
		stroke(from, to, px(1.5), color)
	}
}

// Over the model: the middle of the weight, and a line down to its dot.
@(private = "file")
anim_draw_weight :: proc(b: ^Anim_Balance, ground: f32, frame: int, rows: [3][3]f32, origin: [2]f32, scale: f32) {
	if len(b.centre) == 0 {
		return
	}
	view := &app.anim_check.view
	t := ui.theme
	color := to_fcolor(b.out[frame] ? t.error : t.text)
	at := b.centre[frame]
	top, _ := project(rows, origin, scale, view.look, at)
	// In the air nothing is pressed on: only the centre and how high it is.
	stands := len(b.stand[frame]) > 0
	foot, _ := project(rows, origin, scale, view.look, stands ? b.pressed[frame] : at + view.up * (ground - linalg.dot(at, view.up)))
	stroke(top, foot, max(1, px(1)), color)
	if stands {
		disc(foot, px(6), to_fcolor(t.background))
		disc(foot, px(4.5), color)
	}
	ring(top, px(4), px(1.5), color)
}

// Over the model: the bones of the clip it is compared with, drawn or mended.
@(private = "file")
anim_draw_other :: proc(seen: ^Job, frame: int, rows: [3][3]f32, origin: [2]f32, scale: f32) {
	s := &app.anim_check
	other := seen == s.shown ? s.acts.mended : s.shown
	if s.acts.open != .Weight || s.acts.mended == nil || !s.acts.mended.anim.mended.changed || other == nil || frame >= other.anim.take.clip.frames {
		return
	}
	view := &s.view
	color := to_fcolor(ui.theme.active)
	bones := anim_session().body.skeleton.bones
	pose := other.anim.take.world[frame * len(bones):][:len(bones)]
	for bone, b in bones {
		if bone.parent < 0 || !view.weighted[b] || !view.weighted[bone.parent] {
			continue
		}
		from, _ := project(rows, origin, scale, view.look, pose[bone.parent].translation)
		to, _ := project(rows, origin, scale, view.look, pose[b].translation)
		stroke(from, to, px(1.5), color)
	}
}
