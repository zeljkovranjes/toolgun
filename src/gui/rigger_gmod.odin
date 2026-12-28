package main

import "core:strings"
import "core:path/filepath"

import "../domain"
import "../presenters"

// A model out of an addon: a humanoid to give a rig of its own.
@(private = "file")
rigger_open_extracted :: proc(path: string) {
	s := &app.rigger
	if model_open_waits(.Rigger, path, rigger_current(), rigger_open_extracted) {
		return
	}
	s.creature, s.strip_rig, s.formats = .None, false, {.Vmdl}
	rigger_open_file(path)
}

rigger_gmod_panel :: proc() {
	s := &app.rigger
	heading("GMod addon")
	path_line("gmod-source", s.gmod_source, ui.theme.text)
	if s.gmod_job != nil {
		busy_line(s.gmod_job, s.gmod_mode == 0 ? "Extracting models and materials" : "Checking geometry")
		return
	}
	if strings.equal_fold(filepath.ext(s.gmod_source), ".gma") {
		@(static) modes := [?]string{"Extract", "Mount fix"}
		if segmented("gmod-mode", modes[:], &s.gmod_mode) {
			s.gmod_output, s.gmod_error, s.gmod_message = "", "", ""
			s.gmod_open = false
		}
	}
	if s.gmod_message != "" {body(break_long_words(s.gmod_message, .Regular, pxu(SIZE_BODY), px(rigger_field_width())))}
	if s.gmod_error != "" {error_banner(s.gmod_error)}
	if s.gmod_mode == 0 {
		if len(s.gmod_models) > 0 {
			heading("Re-rig a model")
			choice_menu(&s.gmod_menu, "gmod-model", &s.gmod_open, s.gmod_choices, &s.gmod_selected, rigger_field_width())
			muted("Review the joints, choose a Toolgun armature in Rig, then save as VMDL.", SIZE_SMALL)
			if button("gmod-rig", "Re-rig selected model", .Primary) {
				rigger_open_extracted(s.gmod_models[s.gmod_selected])
				return
			}
		}
		muted("Extract the original models, materials and textures into a new folder. Select extra formats to convert with the original skeleton.", SIZE_SMALL)
		for f in ([3]domain.Rig_Export_Format{.Fbx, .Glb, .Vmdl}) {
			if row() {
				on := f in s.gmod_formats
				if checkbox("gmod-format", &on, index = u32(f)) {s.gmod_formats ~= {f}}
				label(presenters.RIG_FORMATS[f].name, ui.theme.text, SIZE_SMALL)
			}
		}
		if .Vmdl in s.gmod_formats {muted("Choose a folder inside your s&box project's Assets. VMDL keeps switchable bodygroups and skins.", SIZE_SMALL)}
		if .Fbx in s.gmod_formats || .Glb in s.gmod_formats {muted("FBX and GLB keep bodygroup alternatives as separate meshes.", SIZE_SMALL)}
	} else {
		muted("For models the s&box GMod mount cannot read. Save a separate .gma with only the geometry that needs fixing.", SIZE_SMALL)
		muted("Put the new file in GarrysMod/garrysmod/ with a name like 00_sbox.gma. Keep the original addon. Remove the new file to undo.", SIZE_SMALL)
	}
	if button("gmod-another", "Choose another addon…") {dialog_open_file(.Rigger_Gmod_Source)}
	if button("gmod-back", "Back to rigging") {s.gmod_source = ""}
}
