package main

import "core:fmt"
import "core:strings"

import "../domain"
import "../usecases"
import clay "../vendor/clay"

// The mapping tab's Toyxyz Blender Retargeter files: both rigs' mappings read
// from or written to one of its bone mapping files.

// Import and Export of a Toyxyz bone mapping file, for both rigs at once.
toyxyz_mapping_row :: proc() {
	s := &app.retarget
	t := ui.theme
	both := rig_source(&s.rigs[.Source]) != nil && rig_source(&s.rigs[.Target]) != nil
	if row() {
		label("Blender mapping", t.text_muted, SIZE_SMALL, wrap = .None)
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		if button("retarget-toyxyz-import", "Import…", enabled = rig_source(&s.rigs[.Source]) != nil || rig_source(&s.rigs[.Target]) != nil) {
			dialog_open_file(.Retarget_Toyxyz_Import)
		}
		if button("retarget-toyxyz-export", "Export…", enabled = both) {
			dialog_save_file(.Retarget_Toyxyz_Export)
		}
	}
	muted("Both rigs' mappings as a Toyxyz Blender Retargeter bone mapping file (its Import and Export).", SIZE_SMALL)
}

// A chosen Toyxyz file: read onto the open rigs, or written from them.
toyxyz_dialog_answer :: proc(purpose: Dialog, path: string) {
	s := &app.retarget
	rigs := [2]^Retarget_Rig{&s.rigs[.Source], &s.rigs[.Target]}
	#partial switch purpose {
	case .Retarget_Toyxyz_Import:
		file, error := usecases.retarget_read_toyxyz(app.services, path, context.temp_allocator)
		if error != "" {
			toyxyz_message(error, true)
			return
		}
		sides := [2]domain.Toyxyz_Side{file.source, file.target}
		notes := make([dynamic]string, context.temp_allocator)
		for rig, k in rigs {
			source := rig_source(rig)
			if source == nil {
				continue
			}
			mapping, missing := domain.mapping_from_toyxyz(source.skeleton, sides[k], context.temp_allocator)
			rig.mapping = mapping
			rig.edited = true
			rig_derive(rig)
			side := k == 0 ? "source" : "target"
			append(&notes, fmt.tprintf("%s: %d core roles", side, domain.core_mapped(mapping)))
			if len(missing) > 0 {
				append(&notes, fmt.tprintf("%s lacks %s", side, strings.join(missing, ", ", context.temp_allocator)))
			}
		}
		toyxyz_message(fmt.tprintf("Imported the Blender mapping (%s).", strings.join(notes[:], "; ", context.temp_allocator)), false)
	case .Retarget_Toyxyz_Export:
		from, onto := rig_source(rigs[0]), rig_source(rigs[1])
		if from == nil || onto == nil {
			return
		}
		to := path
		if !strings.has_suffix(strings.to_lower(to, context.temp_allocator), ".json") {
			to = strings.concatenate({to, ".json"}, context.temp_allocator)
		}
		if error := usecases.retarget_write_toyxyz(app.services, to, from.skeleton, rigs[0].mapping, onto.skeleton, rigs[1].mapping); error != "" {
			toyxyz_message(error, true)
			return
		}
		toyxyz_message(fmt.tprintf("Wrote the Blender mapping to %s.", to), false)
	}
	ui.again = true
}

@(private = "file")
toyxyz_message :: proc(text: string, failed: bool) {
	s := &app.retarget
	s.save_message = strings.clone(text, ui.ctx.allocator)
	s.save_failed = failed
}
