package main

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem/virtual"

import sdl "vendor:sdl3"

import "../domain"
import "../formats/model"
import clay "../vendor/clay"

// Edits belong to the loaded target, not the current take or its preview job.
Bone_Editor :: struct {
	open, mirror: bool,
	changes: [dynamic]Joint_Edit,
	twins: []int,
	mapping: int,
	revision: int,
	rings: [3]Joint_Ring,
	pivot: [2]f32,
	drawn: int,
	drag: Joint_Drag,
}

Joint_Edit :: struct {
	bone: int,
	degrees: [3]f32,
	turn: domain.Bone_Adjustment,
}

Joint_Ring :: struct {
	u, v: [2]f32,
}

Joint_Drag :: struct {
	active: bool,
	axis, bone, twin: int,
	before, other: [3]f32,
	start, tangent: [2]f32,
	ring: Joint_Ring,
}

@(private = "file")
JOINT_AXES := [3]string{"X", "Y", "Z"}

adjusting_bones :: proc() -> bool {
	s := &app.retarget
	return s.adjust.open && s.tab == .Options && !s.duo.on && !stock_picker_shown() && !clip_editor_shown()
}

adjust_open :: proc(selected: int) {
	i := selected
	s := &app.retarget
	rig := &s.rigs[.Target]
	a := &s.adjust
	if a.changes.allocator.procedure == nil {
		a.changes = make([dynamic]Joint_Edit, 0, 4, job_allocator(rig.shown))
		a.mirror = true
	}
	if i < 0 {
		i = rig.mapping.bones[.Clavicle_L]
		if i < 0 {
			i = rig.mapping.bones[.Upper_Arm_L]
		}
	}
	a.open, a.drawn, a.drag = true, -1, {}
	s.tab, s.side, s.camera.show_bones = .Options, .Target, true
	retarget_tree_select(&rig.tree, i)
	if scroll := clay.GetScrollContainerData(clay.ID("retarget-tab-body", u32(s.tab))); scroll.found {
		scroll.scrollPosition.y = 0
	}
	ui.again = true
}

@(private = "file")
adjust_angles :: proc(bone: int) -> [3]f32 {
	for edit in app.retarget.adjust.changes {
		if edit.bone == bone {
			return edit.degrees
		}
	}
	return {}
}

@(private = "file")
adjust_axes :: proc(rig: ^Retarget_Rig, bone: int) -> [3][3]f32 {
	source := &rig.shown.source
	frame := len(source.standing.bones) == len(source.skeleton.bones) ? source.standing : source.skeleton
	return domain.adjustment_axes(frame, bone, rig.view.up, rig.view.forward)
}

@(private = "file")
adjust_set :: proc(i: int, degrees: [3]f32) {
	s := &app.retarget
	a := &s.adjust
	rig := &s.rigs[.Target]
	at := -1
	for edit, k in a.changes {
		if edit.bone == i {
			at = k
			break
		}
	}
	if degrees == {} {
		if at < 0 {
			return
		}
		unordered_remove(&a.changes, at)
	} else {
		if at < 0 {
			at = len(a.changes)
			append(&a.changes, Joint_Edit{bone = i})
		}
		edit := &a.changes[at]
		edit.degrees = degrees
		edit.turn = {rig.shown.source.skeleton.bones[i].name, domain.adjustment_rotation(adjust_axes(rig, i), degrees)}
		s.source_proportions = false
	}
	adjust_refresh()
}

@(private = "file")
adjust_refresh :: proc() {
	s := &app.retarget
	s.adjust.revision += 1
	// Invalidate the sampled pose, not the expensive motion solve.
	view := &s.rigs[.Target].view
	view.posed, view.pose_clip = true, nil
	ui.again = true
}

@(private = "file")
adjust_twin :: proc(i: int) -> int {
	a := &app.retarget.adjust
	rig := &app.retarget.rigs[.Target]
	if a.twins == nil || a.mapping != rig.version {
		a.twins, _ = domain.mirror_twins(rig.shown.source.skeleton, rig.mapping, rig.profile, virtual.arena_allocator(&rig.derived))
		a.mapping = rig.version
	}
	return a.twins[i]
}

@(private = "file")
adjust_pair :: proc(i: int, degrees: [3]f32) {
	adjust_set(i, degrees)
	if app.retarget.adjust.mirror {
		if other := adjust_twin(i); other != i {
			adjust_set(other, domain.mirror_adjustment(degrees))
		}
	}
}

apply_adjustments :: proc(rig: ^Retarget_Rig) {
	if rig == &app.retarget.rigs[.Target] {
		for edit in app.retarget.adjust.changes {
			local := &rig.view.local[edit.bone]
			local.rotation = linalg.normalize(edit.turn.rotation * local.rotation)
		}
	}
}

// The target may be replaced while a background export is still writing.
adjustment_snapshot :: proc(job: ^Job) -> []domain.Bone_Adjustment {
	changes := app.retarget.adjust.changes
	out := make([]domain.Bone_Adjustment, len(changes), job_allocator(job))
	for change, k in changes {
		out[k] = {job_text(job, change.turn.name), change.turn.rotation}
	}
	return out
}

adjustment_panel :: proc() {
	s := &app.retarget
	rig := &s.rigs[.Target]
	a := &s.adjust
	if row() {
		active := a.open && s.side == .Target
		if button("adjust-bones", active ? "Done adjusting" : "Adjust bones", active ? .Primary : .Normal, enabled = rig.shown != nil) {
			if active {
				a.open = false
			} else {
				adjust_open(rig.tree.selected)
			}
		}
		if len(a.changes) > 0 {
			muted(fmt.tprintf("%d edited", len(a.changes)), SIZE_SMALL)
			if link("adjust-reset-all", "Reset all", size = SIZE_SMALL) {
				clear(&a.changes)
				adjust_refresh()
			}
		}
	}
	if !a.open || rig.shown == nil {
		return
	}
	if row(SPACE_1) {
		roles := [4]domain.Role{.Clavicle_L, .Clavicle_R, .Upper_Arm_L, .Upper_Arm_R}
		for caption, k in ([4]string{"Clavicle L", "Clavicle R", "Arm L", "Arm R"}) {
			bone := rig.mapping.bones[roles[k]]
			if button("adjust-joint", caption, bone >= 0 && rig.tree.selected == bone ? .Primary : .Normal, enabled = bone >= 0, index = u32(k)) {
				adjust_open(bone)
			}
		}
	}
	i := rig.tree.selected
	if i < 0 {
		muted("Select a joint on the target or in its hierarchy.", SIZE_SMALL)
		return
	}
	path_line("adjust-name", rig.shown.source.skeleton.bones[i].name, ui.theme.text)
	degrees := adjust_angles(i)
	if row(SPACE_1) {
		for axis, k in JOINT_AXES {
			if scrub("adjust-angle", axis, &degrees[k], 0.5, -180, 180, u32(3 * i + k)) {
				adjust_pair(i, degrees)
			}
		}
	}
	if row() {
		twin := adjust_twin(i)
		if twin != i {
			if check("adjust-mirror", "", &a.mirror) && a.mirror {
				adjust_set(twin, domain.mirror_adjustment(degrees))
			}
			label("Mirror", ui.theme.text, SIZE_SMALL, wrap = .None)
		}
		if rig.role_of[i] >= 0 {
			#partial switch domain.Role(rig.role_of[i]) {
			case .Clavicle_L, .Clavicle_R, .Upper_Arm_L, .Upper_Arm_R:
				for name, k in ([2]string{"Raise", "Lower"}) {
					if button("adjust-lift", name, index = u32(k)) {
						left := i == rig.mapping.bones[.Clavicle_L] || i == rig.mapping.bones[.Upper_Arm_L]
						sign := linalg.dot(rig.profile.left, rig.view.left) < 0 ? f32(-1) : f32(1)
						degrees.z = clamp(degrees.z + (left == (k == 0) ? 2 : -2) * sign, -180, 180)
						adjust_pair(i, degrees)
					}
				}
			}
		}
		if link("adjust-reset", "Reset", size = SIZE_SMALL) {
			adjust_pair(i, {})
		}
	}
	muted("Drag a ring or enter degrees. Convert applies these rotations to every selected clip.", SIZE_SMALL)
	divider()
}

// Project actual joint-space circles. Each Euler ring follows the axes
// applied after it, so its tangent is the direction the bone will move.
draw_adjustment :: proc(rig: ^Retarget_Rig, rows: [3][3]f32) {
	s := &app.retarget
	a := &s.adjust
	i := rig.tree.selected
	a.drawn = -1
	if !adjusting_bones() || i < 0 || !s.camera.show_bones {
		return
	}
	a.drawn, a.pivot = i, rig.view.screen[i]
	axes := adjust_axes(rig, i)
	angles := adjust_angles(i)
	parent: quaternion128 = 1
	for p := rig.shown.source.skeleton.bones[i].parent; p >= 0; p = rig.shown.source.skeleton.bones[p].parent {
		parent = rig.view.local[p].rotation * parent
	}
	for axis := 2; axis >= 0; axis -= 1 {
		u := model.rotate(parent, axes[(axis + 1) % 3])
		v := model.rotate(parent, axes[(axis + 2) % 3])
		r := px(52)
		a.rings[axis] = {{linalg.dot(rows[0], u) * r, -linalg.dot(rows[1], u) * r}, {linalg.dot(rows[0], v) * r, -linalg.dot(rows[1], v) * r}}
		parent *= linalg.quaternion_angle_axis_f32(math.to_radians(angles[axis]), axes[axis])
	}
	hot, _ := adjustment_hit(a)
	if a.drag.active {
		hot = a.drag.axis
	}
	for ring, k in a.rings {
		ink := to_fcolor(axis_color(JOINT_AXES[k]))
		last := a.pivot + ring.u
		for step in 1 ..= 64 {
			angle := f32(step) * (2 * math.PI / 64)
			p := a.pivot + ring.u * math.cos(angle) + ring.v * math.sin(angle)
			stroke(last, p, px(k == hot ? 3 : 1.5), ink)
			last = p
		}
	}
}

@(private = "file")
adjustment_hit :: proc(a: ^Bone_Editor) -> (axis: int, tangent: [2]f32) {
	axis = -1
	p := ui.pointer - a.pivot
	if linalg.length2(p) < px(10) * px(10) || linalg.length2(p) > px(60) * px(60) {
		return
	}
	best := px(6) * px(6)
	for ring, k in a.rings {
		last := ring.u
		for step in 1 ..= 32 {
			angle := f32(step) * (2 * math.PI / 32)
			next := ring.u * math.cos(angle) + ring.v * math.sin(angle)
			d := next - last
			t := clamp(linalg.dot(p - last, d) / max(1e-6, linalg.length2(d)), 0, 1)
			if distance := linalg.length2(p - last - d * t); distance < best {
				best, axis, tangent = distance, k, linalg.normalize0(d)
			}
			last = next
		}
	}
	return
}

// Unproject the mouse into the captured ring's plane. Edge-on rings have
// no unique inverse, so drag along the projected tangent instead.
adjustment_input :: proc(rig: ^Retarget_Rig, over: bool) -> bool {
	s := &app.retarget
	a := &s.adjust
	d := &a.drag
	i := rig.tree.selected
	if !adjusting_bones() || !s.camera.show_bones || i < 0 || ui.inert {
		d.active = false
		return false
	}
	if over && ui.pressed && a.drawn == i {
		if axis, tangent := adjustment_hit(a); axis >= 0 {
			twin := adjust_twin(i)
			d^ = {true, axis, i, twin, adjust_angles(i), adjust_angles(twin), ui.pointer, tangent, a.rings[axis]}
			s.rigs[.Source].playing, rig.playing = false, false
		}
	}
	if !d.active {
		return false
	}
	if key_pressed(sdl.K_ESCAPE) {
		adjust_set(d.bone, d.before)
		adjust_set(d.twin, d.other)
		d.active = false
		return true
	}
	u, v := d.ring.u, d.ring.v
	cross :: proc(a, b: [2]f32) -> f32 {return a.x * b.y - a.y * b.x}
	delta := linalg.dot(ui.pointer - d.start, d.tangent) / px(52)
	if abs(cross(u, v)) > px(52) * px(52) * 0.16 {
		start, now := d.start - a.pivot, ui.pointer - a.pivot
		x := [2]f32{cross(start, v), cross(u, start)}
		y := [2]f32{cross(now, v), cross(u, now)}
		delta = math.atan2(cross(x, y), linalg.dot(x, y))
	}
	degrees := d.before
	degrees[d.axis] = clamp(degrees[d.axis] + math.round(math.to_degrees(delta) * 10) / 10, -180, 180)
	if degrees != adjust_angles(d.bone) {
		adjust_pair(d.bone, degrees)
	}
	if !ui.down {
		d.active = false
	}
	return true
}
