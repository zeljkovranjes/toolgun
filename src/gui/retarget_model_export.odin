package main

import "core:fmt"
import "core:strings"

import sdl "vendor:sdl3"

import "../domain"
import "../presenters"
import "../usecases"
import clay "../vendor/clay"

Model_Pick :: enum {None, Slot, Clip, Bone, Mesh, Material, Override}

Model_Export :: struct {
	available, closed, browsing: bool,
	preset: string,
	slots, sockets, bodygroups, materials, overrides: Field,
	sway, fit_collision: bool,
	pick: Model_Pick,
	filter: Field,
	index: int,
	slot: string,
	slot_names: []string,
}

// A new source owns a new set of choices, even if it has the same bone
// count. Reuse the window's field buffers, not their contents.
model_export_reset :: proc(m: ^Model_Export, source: ^usecases.Retarget_Source) {
	m^ = {
		available = presenters.model_export_available(source), closed = m.closed,
		slots = m.slots, sockets = m.sockets, bodygroups = m.bodygroups, materials = m.materials, overrides = m.overrides, filter = m.filter,
	}
	field_set(&m.slots, "")
	field_set(&m.sockets, "")
	field_set(&m.bodygroups, "")
	field_set(&m.materials, "")
	field_set(&m.overrides, "")
}

model_export_ready :: proc() -> bool {
	s := &app.retarget
	rig := &s.rigs[.Source]
	return s.output_mode == .New_File && !s.rigger_target && s.model_export.available &&
	       !rig.wait_for_install && rig.loading == nil && rig.error == ""
}

model_export_options :: proc(m: ^Model_Export, job: ^Job) {
	a := job_allocator(job)
	o := &job.export_options
	if m.preset != "" {
		o.graph_preset = job_text(job, m.preset)
		o.graph_slots = presenters.model_export_entries(field_text(&m.slots), a)
	}
	o.attachments = presenters.model_export_entries(field_text(&m.sockets), a)
	o.bodygroups = presenters.model_export_entries(field_text(&m.bodygroups), a)
	o.material_groups = presenters.model_export_entries(field_text(&m.materials), a)
	o.material_overrides = presenters.model_export_entries(field_text(&m.overrides), a)
	o.sway, o.fit_collision = m.sway, m.fit_collision
}

// Large source rigs start with no clips picked. Opting into a graph needs
// motion, but must not replace a selection the user has already made.
model_export_preset :: proc(m: ^Model_Export, rig: ^Retarget_Rig, preset: string) {
	m.preset, m.slot_names, m.pick = preset, nil, .None
	field_set(&m.slots, "")
	if preset == "" {
		return
	}
	for picked in rig.picked {
		if picked {
			return
		}
	}
	for &picked in rig.picked {
		picked = true
	}
}

model_export_panel :: proc(m: ^Model_Export, rig: ^Retarget_Rig) {
	source := rig_source(rig)
	muted("Source only. No target or mapping needed.", SIZE_SMALL)
	if len(source.clips) > 0 {
		if panel_heading("Animation graph") {
			if link("model-graph-json", "Browse JSON…", size = SIZE_SMALL) {
				m.browsing = true
				dialog_open_file(.Retarget_Graph_Preset)
			}
		}
		presets := [?]string{"", "citizen", "npc-basic", "pet-locomotion"}
		selected := -1
		for preset, i in presets {
			if m.preset == preset {
				selected = i
				break
			}
		}
		if segmented("model-graph", {"Off", "Citizen", "NPC basic", "Pet locomotion"}, &selected) {
			model_export_preset(m, rig, presets[selected])
		}
		if selected < 0 {
			path_line("model-graph-path", m.preset, ui.theme.text)
		}
		if m.preset != "" {
			count := 0
			for picked in rig.picked {
				count += picked ? 1 : 0
			}
			if row() {
				muted(fmt.tprintf("Auto-match %d / %d clips", count, len(rig.picked)), SIZE_SMALL)
				if count < len(rig.picked) && link("model-clips-all", "Use all", size = SIZE_SMALL) {
					for &picked in rig.picked {
						picked = true
					}
				}
				if link("model-clips-edit", "Choose clips…", size = SIZE_SMALL) {
					app.retarget.tab, app.retarget.files_closed[0] = .Files, false
				}
			}
			if panel_heading("Overrides · slot=clip") {
				model_pick_button(m, .Slot, "Slot…")
				model_pick_button(m, .Clip, "Clip…")
			}
			_ = field("model-slots", &m.slots, "idle=Stand; walk=Walk Forward", path = true)
		}
	} else {
		muted("Animation graphs need a source with clips.", SIZE_SMALL)
	}
	muted("Separate entries with a semicolon (;).", SIZE_SMALL)
	if panel_heading("Sockets · name:bone") {
		model_pick_button(m, .Bone, "Bone…")
	}
	_ = field("model-sockets", &m.sockets, "grip:Hand; view:Head", path = true)
	if panel_heading("Bodygroups · use - for off") {
		model_pick_button(m, .Mesh, "Mesh…")
	}
	_ = field("model-bodygroups", &m.bodygroups, "group=mesh1,mesh2,-", path = true)
	if len(source.materials) > 0 {
		if panel_heading("Project materials") {
			model_pick_button(m, .Override, "Slot…")
		}
		_ = field("model-overrides", &m.overrides, "Coat=materials/coat.vmat", path = true)
	}
	if panel_heading("Material groups") {
		if len(source.materials) > 0 {
			model_pick_button(m, .Material, "Material…")
		}
	}
	_ = field("model-materials", &m.materials, "name=source:replacement,trim:gold", path = true)
	if row() {
		_ = toggle("model-sway", &m.sway)
		body("Sway")
		_ = toggle("model-collision", &m.fit_collision)
		body("Fit collision")
	}
	muted("Sway needs a bone-merged renderer. Fit collision adds one hull for traces and selection.", SIZE_SMALL)
}

@(private = "file")
model_pick_button :: proc(m: ^Model_Export, pick: Model_Pick, text: string) {
	if button("model-pick", text, index = u32(pick)) {
		m.pick, m.index, m.slot = m.pick == pick ? Model_Pick.None : pick, 0, ""
		field_set(&m.filter, "")
		if m.pick != .None {
			focus_on(clay.ID("model-filter"))
		}
	}
}

// Pick directly from the source, even when the viewport is on Target.
// Slots open the clip list in turn. Cancelling either leaves the field alone.
model_export_picker :: proc(m: ^Model_Export, rig: ^Retarget_Rig) {
	if m.pick == .None {
		return
	}
	id := clay.ID("model-picker")
	opener := clay.ID("model-pick", u32(m.pick))
	if clicked_outside(id, opener) || key_pressed(sdl.K_ESCAPE) {
		m.pick = .None
		return
	}
	source := rig_source(rig)
	if clay.UI(id)(popup_frame(opener)) {
		switch m.pick {
		case .None:
		case .Slot:
			if m.slot_names == nil {
				preset := m.preset
				if strings.has_suffix(strings.to_lower(preset, context.temp_allocator), ".json") {
					data, ok := app.services.files.read_file(preset, context.temp_allocator)
					if !ok {
						label("Cannot read the preset file.", ui.theme.error, SIZE_SMALL)
						return
					}
					preset = string(data)
				}
				names, problem := domain.preset_graph_slots(preset, job_allocator(rig.shown))
				if problem != "" {
					label(problem, ui.theme.error, SIZE_SMALL)
					return
				}
				m.slot_names = names
			}
			if name, _ := model_pick_name(m, "Choose a slot to override", m.slot_names); name != "" {
				m.pick, m.slot, m.index = .Clip, name, 0
				field_set(&m.filter, "")
				focus_on(clay.ID("model-filter"))
			}
		case .Clip:
			caption := m.slot == "" ? "Choose a clip to include" : fmt_tprint("Clip for ", m.slot)
			if name, i := model_pick_name(m, caption, source.clips); i >= 0 {
				rig.picked[i] = true
				model_assign(&m.slots, "model-slots", m.slot, "=", name, "slot")
				m.pick = .None
			}
		case .Bone:
			if name, _ := model_pick_name(m, "Choose a bone, then name the socket", source.skeleton.bones); name != "" {
				model_assign(&m.sockets, "model-sockets", "", ":", name, "socket")
				m.pick = .None
			}
		case .Mesh:
			if name, _ := model_pick_name(m, "Insert a mesh at the cursor", source.meshes); name != "" {
				model_insert(&m.bodygroups, "model-bodygroups", name)
				m.pick = .None
			}
		case .Override:
			if name, _ := model_pick_name(m, "Choose a slot, then enter a .vmat path", source.materials); name != "" {
				model_assign(&m.overrides, "model-overrides", name, "=", "", "")
				m.pick = .None
			}
		case .Material:
			if name, _ := model_pick_name(m, "Insert a material at the cursor", source.materials); name != "" {
				model_insert(&m.materials, "model-materials", name)
				m.pick = .None
			}
		}
	}
}

@(private = "file")
model_assign :: proc(f: ^Field, id, key, separator, name, placeholder: string) {
	value, anchor, cursor := presenters.model_export_assign(field_text(f), key, separator, name, placeholder)
	field_set(f, value)
	f.anchor, f.cursor = anchor, cursor
	focus_on(clay.ID(id))
}

@(private = "file")
model_insert :: proc(f: ^Field, id, name: string) {
	lo, hi := min(f.cursor, f.anchor), max(f.cursor, f.anchor)
	remove_range(&f.text, lo, hi)
	inject_at(&f.text, lo, name)
	f.anchor, f.cursor = lo + len(name), lo + len(name)
	focus_on(clay.ID(id))
}

@(private = "file")
model_pick_name :: proc(m: ^Model_Export, caption: string, items: []$T) -> (string, int) {
	heading(caption)
	changed := field("model-filter", &m.filter, "Search names")
	filter := strings.to_lower(strings.trim_space(field_text(&m.filter)), context.temp_allocator)
	list := clay.ID("model-options", u32(m.pick))
	before := m.index
	if changed {
		m.index = 0
	} else if key_pressed(sdl.K_DOWN) {
		m.index += 1
	} else if key_pressed(sdl.K_UP) {
		m.index = max(0, m.index - 1)
	}
	if clay.UI(list)({
		layout = {sizing = {grow(), clay.SizingFit({max = px(264)})}, layoutDirection = .TopToBottom},
		clip = {vertical = true, childOffset = clay.GetScrollOffset()},
	}) {
		count := 0
		for &item, i in items {
			name: string
			when T == string {
				name = item
			} else {
				name = item.name
			}
			if name == "" || filter != "" && !strings.contains(strings.to_lower(name, context.temp_allocator), filter) {
				continue
			}
			id := clay.ID("model-option", u32(i))
			selected := count == m.index
			if clicked(id) || selected && (key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_KP_ENTER)) {
				return name, i
			}
			decl := list_row(id, selected)
			decl.layout.sizing.height = fixed(24)
			if clay.UI(id)(decl) {
				shown := elide(name, .Regular, pxu(SIZE_BODY), px(280))
				label(shown, ui.theme.text, wrap = .None)
				if shown != name && hovered(id) {
					tooltip(name, .Regular)
				}
			}
			count += 1
		}
		if count == 0 {
			muted("No matching names.")
		}
		m.index = min(m.index, max(0, count - 1))
		if changed || before != m.index {
			retarget_reveal_row(list, m.index)
		}
	}
	return "", -1
}
