package main

import "core:fmt"
import "core:mem/virtual"
import "core:slice"
import "core:strings"

import "../domain"
import "../presenters"
import "../usecases"

Rigger_Fixes :: struct {
	path: string,
	pending: usecases.Rig_Fixes,
	loaded_counts: bool,
	buffer: int,
	message, problem: string,
	parts: [dynamic]domain.Rig_Part,
	labels: [dynamic]string,
	menu: Choice_Menu,
	open, picking: bool,
	selected, first, count, shared: int,
	highlight: []bool,
	handle, delta: [3]f32,
	dragging: bool,
	base: ^domain.Rig_Generated,
	bindings: []domain.Rig_Attachment,
	undo: [dynamic][]domain.Rig_Attachment,
	blocked: string,
}

// Build the list once. Offer a material beneath a mesh only when selecting
// it would mean something different from selecting that entire mesh.
rigger_prepare_fixes :: proc(f: ^Rigger_Fixes, s: usecases.Services, w: ^domain.Rig_Wizard) {
	c := w.character
	f.selected = -1
	if w.creature == .None {
		f.path = usecases.rig_fixes_path(s, c)
		f.pending, f.problem = usecases.rig_load_fixes(s, f.path)
		if f.pending.version != 0 {
			f.bindings = f.pending.attachments
			if !usecases.rig_restore_points(w, f.pending) {
				f.problem = "A saved landmark is missing. Review the points before exporting."
			}
			f.message = "Loaded fixes for this model."
		}
	}
	seen := make(map[i32]bool, context.temp_allocator)
	for mesh, i in c.meshes {
		append(&f.parts, domain.Rig_Part{i, -1})
		hidden := mesh.hidden ? " (hidden)" : ""
		append(&f.labels, fmt.aprintf("%d · %s%s", i + 1, mesh.name, hidden))
		clear(&seen)
		for material in mesh.triangle_materials {
			seen[material] = true
		}
		if len(seen) > 1 {
			for material, slot in c.materials {
				if seen[i32(slot)] {
					append(&f.parts, domain.Rig_Part{i, slot})
					append(&f.labels, fmt.aprintf("  %d:%d · %s%s", i + 1, slot + 1, material.name, hidden))
				}
			}
		}
	}
}

rigger_fixes_continue :: proc(reset: bool) {
	s := &app.rigger
	w, f := s.wizard, &s.fixes
	context.allocator = virtual.arena_allocator(s.arena)
	if reset {
		f.pending, f.message, f.problem = {}, "", ""
	}
	if f.pending.version != 0 && (w.step == .Left_Hand || w.step == .Right_Hand) {
		if !usecases.rig_restore_points(w, f.pending) {
			f.problem = "A saved finger joint is missing. Check the finger counts."
		}
		if w.step == .Right_Hand {
			f.pending = {}
		}
	}
	if w.rig != nil {
		f.base = w.rig
		clear(&f.undo)
		if len(f.bindings) > 0 {
			w.rig, f.blocked = rigger_build_bindings(f.bindings)
			rigger_choose_part(f.bindings[0].part)
			if f.blocked == "" && f.bindings[0].role != "" {
				s.selected_bone = f.bindings[0].role
			}
		}
	}
}

rigger_choose_part :: proc(part: domain.Rig_Part) {
	s := &app.rigger
	f := &s.fixes
	c := s.wizard.character
	f.picking, f.open = false, false
	for p, i in f.parts {
		if p != part {
			continue
		}
		f.selected = i
		f.first = 0
		for mesh in c.meshes[:p.mesh] {
			f.first += len(mesh.vertices)
		}
		mask, count, shared := domain.rig_part_vertices(c, p, context.temp_allocator)
		f.count, f.shared = count, shared
		if f.highlight == nil {
			f.highlight = make([]bool, s.view.mesh.vertex_count, virtual.arena_allocator(s.arena))
		}
		for &on in f.highlight {
			on = false
		}
		f.handle = {}
		for &on, v in f.highlight[f.first:][:len(c.meshes[p.mesh].vertices)] {
			on = mask == nil || mask[v]
			if on {
				f.handle += c.meshes[p.mesh].vertices[v]
			}
		}
		f.handle /= f32(max(count, 1))
		s.view.version += 1
		ui.again = true
		return
	}
}

// The previous canvas has already projected the deformed mesh. Pick the
// nearest covering triangle, not the nearest bone or vertex behind it.
rigger_pick_part :: proc() {
	s := &app.rigger
	v := &s.view
	best := rigger_triangle_under()
	if best < 0 {
		return
	}
	vertex := int(v.mesh.corners[best][0])
	for mesh, i in s.wizard.character.meshes {
		if vertex < len(mesh.vertices) {
			part := domain.Rig_Part{i, int(v.mesh.triangle_material[best])}
			if !slice.contains(s.fixes.parts[:], part) {
				part.material = -1
			}
			rigger_choose_part(part)
			return
		}
		vertex -= len(mesh.vertices)
	}
}

// The triangle of the preview seen under the pointer, or -1.
rigger_triangle_under :: proc() -> int {
	s := &app.rigger
	v := &s.view
	p := (ui.pointer - v.center_screen + [2]f32{v.canvas.key.width, v.canvas.key.height} * .5) * f32(v.canvas.supersample)
	best, front := -1, -max(f32)
	for tri, i in v.mesh.triangles {
		a, b, c := v.projected[tri[0]], v.projected[tri[1]], v.projected[tri[2]]
		ab, ac, d := b.xy - a.xy, c.xy - a.xy, p - a.xy
		det := ab.x * ac.y - ab.y * ac.x
		if abs(det) < 1e-7 {
			continue
		}
		u, t := (d.x * ac.y - d.y * ac.x) / det, (ab.x * d.y - ab.y * d.x) / det
		z := a.z + u * (b.z - a.z) + t * (c.z - a.z)
		if u >= 0 && t >= 0 && u + t <= 1 && z > front {
			best, front = i, z
		}
	}
	return best
}

// Only keep two sets of edited vertices and row tables, even after many
// drags. Undo stores the small binding list, not a copy of the model.
@(private = "file")
rigger_build_bindings :: proc(next: []domain.Rig_Attachment) -> (^domain.Rig_Generated, string) {
	s := &app.rigger
	f := &s.fixes
	owner := s.kept[len(s.kept) - 1]
	if owner.rigger.edits == nil {
		owner.rigger.edits = new([2]virtual.Arena, job_allocator(owner))
	}
	index := 1 - f.buffer
	arena := &owner.rigger.edits[index]
	virtual.arena_free_all(arena)
	rig, error := domain.rig_attach_parts(s.wizard.character, f.base, next, virtual.arena_allocator(arena))
	if error == "" {
		f.buffer = index
	}
	return rig, error
}

// All snapshots refer to the generated rig, not the previous edit. Removing
// a binding restores exactly the artist's original blends. Keep the rows in
// the generation job, whose lifetime covers a cancelled export as well.
rigger_apply_bindings :: proc(next: []domain.Rig_Attachment, undo := false) {
	s := &app.rigger
	f := &s.fixes
	w := s.wizard
	context.allocator = virtual.arena_allocator(s.arena)
	rig, error := rigger_build_bindings(next)
	if error != "" {
		f.problem = strings.clone(error)
		return
	}
	if undo {
		pop(&f.undo)
	} else if f.blocked == "" {
		append(&f.undo, f.bindings)
	}
	f.bindings, f.problem, f.blocked, f.message = next, "", "", "Unsaved fixes"
	w.rig = rig
	s.allow_deformation_errors = false
	rigger_forget_save()
	rigger_view_changed()
}

rigger_selected_fix :: proc() -> domain.Rig_Attachment {
	f := &app.rigger.fixes
	p := f.parts[f.selected]
	for fix in f.bindings {
		if fix.part == p {
			return fix
		}
	}
	return {part = p}
}

rigger_can_move_part :: proc() -> bool {
	s := &app.rigger
	f := &s.fixes
	return showing_pose() && s.camera.show_mesh && f.selected >= 0 && f.count > 0 && f.count < s.view.mesh.vertex_count &&
	       !s.wizard.character.meshes[f.parts[f.selected].mesh].hidden && s.pose == .Original && len(s.bends) == 0 && !rigger_rig_stale()
}

rigger_part_handle :: proc() -> [2]f32 {
	f := &app.rigger.fixes
	return to_screen(f.handle + rigger_selected_fix().offset + f.delta)
}

rigger_bind :: proc(part: domain.Rig_Part, role: string, offset: [3]f32) {
	s := &app.rigger
	next := make([dynamic]domain.Rig_Attachment, 0, len(s.fixes.bindings) + 1, virtual.arena_allocator(s.arena))
	for fix in s.fixes.bindings {
		if fix.part != part {
			append(&next, fix)
		}
	}
	if role != "" || offset != {} {
		append(&next, domain.Rig_Attachment{part, role, offset})
	}
	rigger_apply_bindings(next[:])
}

rigger_save_fixes_row :: proc() {
	s := &app.rigger
	f := &s.fixes
	if f.problem != "" {
		error_banner(f.problem, .Warning)
	}
	if row() {
		if button("rigger-fixes-save", "Save fixes", enabled = !rigger_busy() && f.blocked == "" && !s.dock.invalid_line && hands_detected(s.wizard)) {
			if usecases.rig_save_fixes(app.services, f.path, s.wizard, f.bindings) {
				f.message, f.problem = "Saved on this device.", ""
				model_list_saved(.Rigger)
			} else {
				f.problem = "Cannot save fixes to the Toolgun settings folder."
			}
		}
		if f.message != "" {
			muted(f.message, SIZE_SMALL)
		}
	}
	muted("Remembers moved joints, finger counts and attachments when you reopen this model. Save rig exports the model.", SIZE_SMALL)
}

rigger_attachment_editor :: proc() {
	s := &app.rigger
	f := &s.fixes
	rig := s.wizard.rig
	idle := !rigger_busy() && !rigger_rig_stale()
	section_label("Fix attachments")
	if f.blocked != "" {
		error_banner(f.blocked, .Warning)
		if button("rigger-drop-bindings", "Clear incompatible bindings", enabled = idle) {
			rigger_apply_bindings(nil)
		}
	}
	if row() {
		if button("rigger-pick-part", f.picking ? "Cancel pick" : "Pick on model", enabled = idle && s.camera.show_mesh) {
			f.picking = !f.picking
		}
		if button("rigger-undo-part", "Undo fix", enabled = idle && len(f.undo) > 0) {
			rigger_apply_bindings(f.undo[len(f.undo) - 1], true)
		}
	}
	if f.picking {
		muted("Click the part to highlight it. Use the list for hidden parts.", SIZE_SMALL)
	}
	if choice_menu(&f.menu, "rigger-part", &f.open, f.labels[:], &f.selected, rigger_field_width(), face = "Choose mesh or material…") {
		rigger_choose_part(f.parts[f.selected])
	}
	if f.selected >= 0 {
		p := f.parts[f.selected]
		selected := rigger_selected_fix()
		current := selected.role
		info := fmt.tprintf("%s vertices", presenters.thousands(f.count))
		if f.shared > 0 {
			info = fmt.tprintf("%s · %d shared left unchanged", info, f.shared)
		}
		if current != "" {
			info = fmt.tprintf("%s · attached to %s", info, presenters.rig_role_label(current))
		}
		muted(info, SIZE_SMALL)
		if f.count == s.view.mesh.vertex_count {
			error_banner("This would lock the entire character. Choose a separate part.", .Warning)
		}
		can_bind := idle && f.count > 0 && f.count < s.view.mesh.vertex_count
		head_bone := domain.rig_bone_of_role(rig, "Head")
		has_head := head_bone >= 0 && rig.bones[head_bone].deform
		if row() {
			if has_head && button("rigger-attach-head", "Attach to head", enabled = can_bind && current != "Head") {
				s.selected_bone = "Head"
				rigger_bind(p, "Head", selected.offset)
			}
			if button("rigger-detach", "Restore", enabled = idle && (current != "" || selected.offset != {})) {
				rigger_bind(p, "", {})
			}
		}
		bone := domain.rig_bone_of_role(rig, s.selected_bone)
		if bone >= 0 && (!has_head || s.selected_bone != "Head") && rig.bones[bone].deform {
			caption := strings.concatenate({"Attach to ", presenters.rig_role_label(s.selected_bone)}, context.temp_allocator)
			if button("rigger-attach", elide(caption, .Regular, pxu(SIZE_SMALL), px(rigger_field_width() - 24)), enabled = can_bind && current != s.selected_bone) {
				rigger_bind(p, s.selected_bone, selected.offset)
			}
		}
		if rigger_can_move_part() {
			d := selected.offset + f.delta
			muted(fmt.tprintf("Drag the cross to move · %.2f, %.2f, %.2f cm", d.x, d.y, d.z), SIZE_SMALL)
		} else if can_bind && !s.wizard.character.meshes[p.mesh].hidden && (s.pose != .Original || len(s.bends) > 0) {
			if button("rigger-move-rest", "Reset pose to move part") {
				s.pose = .Original
				clear(&s.bends)
				rigger_view_changed()
			}
		}
		if link("rigger-hide-part", "Deselect part", size = SIZE_SMALL) {
			f.selected, f.picking = -1, false
			s.view.version += 1
		}
		muted("Choose a bone in the tree or on the model to attach rigidly. Bend it to check the result.", SIZE_SMALL)
	}
	if s.wizard != nil && s.wizard.creature == .None {
		rigger_save_fixes_row()
	}
}
