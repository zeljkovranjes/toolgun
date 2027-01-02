package usecases

import "core:encoding/json"
import "core:fmt"
import "core:path/filepath"
import "core:strings"
import "core:time"

import "../domain"

rig_load_creature :: proc(w: ^domain.Rig_Wizard, character: ^domain.Rig_Character, kind: domain.Creature_Kind, facing: domain.Creature_Facing = .Auto) -> string {
	next := w^
	next.creature_facing = facing
	if error := domain.rig_creature_detect(&next, character, kind); error != "" {
		return error
	}
	w^ = next
	return ""
}

// Unlike per-import quick repairs, a template belongs to an anatomy, not a
// file. Positions are relative to the normalized mesh, not its file origin.
// Rotations are x, y, z, w; a template of an older Toolgun has none.
@(private)
Creature_Template :: struct {
	version: int,
	profile: string,
	bones: []struct {
		name: string,
		parent: int,
		position: [3]f32,
		rotation: [4]f32,
	},
}

@(private)
creature_frame :: proc(c: ^domain.Rig_Character) -> (origin, size: [3]f32) {
	origin = domain.rig_character_minimum(c)
	size = domain.rig_character_maximum(c) - origin
	// On flat fins and cards keep the offsets in units of body length.
	span := max(size.x, size.y, size.z, .0001)
	for &d in size {
		if d < .0001 {
			d = span
		}
	}
	return
}

@(private)
read_creature_template :: proc(s: Services, path: string) -> (data: Creature_Template, error: string) {
	context.allocator = context.temp_allocator
	bytes, ok := s.files.read_file(path, context.allocator)
	if !ok || len(bytes) > 1024*1024 || json.unmarshal(bytes, &data) != nil || data.version != 1 || len(data.bones) < 2 || len(data.bones) > domain.CREATURE_BONE_LIMIT {
		return {}, "Expected a Toolgun creature template (.json)."
	}
	return
}

rig_save_creature_template :: proc(s: Services, w: ^domain.Rig_Wizard, path: string) -> string {
	context.allocator = context.temp_allocator
	if w.creature == .None || !strings.equal_fold(filepath.ext(path), ".json") {
		return "Select a creature and a .json template path."
	}
	if s.files.kind(path) != .Missing {
		if _, error := read_creature_template(s, path); error != "" {
			return "That path is not a creature template. Choose another name."
		}
	}
	origin, size := creature_frame(w.character)
	data := Creature_Template{version = 1, profile = domain.CREATURE_IDS[w.creature]}
	data.bones = make(type_of(data.bones), len(w.creature_bones))
	for b, i in w.creature_bones {
		q := b.rotation
		data.bones[i] = {b.name, b.parent, (w.anatomy.points[i].position-origin)/size, {q.x, q.y, q.z, q.w}}
	}
	encoded, err := json.marshal(data, {pretty = true})
	folder := filepath.dir(path)
	if err != nil || (folder != "" && !s.files.make_directory(folder)) {
		return "Cannot create the template."
	}
	tmp := fmt.tprintf("%s.%d.tmp", path, time.to_unix_nanoseconds(time.now()))
	if !s.files.write_file(tmp, encoded) || !s.files.rename(tmp, path) {
		_ = s.files.remove_all(tmp)
		return "Cannot save the creature template."
	}
	return ""
}

rig_apply_creature_template :: proc(s: Services, w: ^domain.Rig_Wizard, path: string) -> string {
	if w.creature == .None {
		return "Open a creature first."
	}
	data, error := read_creature_template(s, path)
	if error != "" {
		return error
	}
	kind := domain.Creature_Kind.None
	for k in domain.Creature_Kind {
		if domain.CREATURE_IDS[k] == data.profile {
			kind = k
		}
	}
	if kind == .None || kind == .Auto {
		return "Unknown template anatomy."
	}
	origin, size := creature_frame(w.character)
	bones := make([]domain.Rig_Bone, len(data.bones))
	for b, i in data.bones {
		name := strings.clone(b.name)
		r := b.rotation
		rotation: quaternion128 = quaternion(x = r.x, y = r.y, z = r.z, w = r.w)
		bones[i] = {role = name, name = name, parent = b.parent, position = origin + size*b.position, rotation = domain.rig_q_normalize(rotation), deform = true}
	}
	return domain.rig_creature_replace(w, kind, bones, true)
}

@(private)
rig_run_creature :: proc(s: Services, request: Rig_Request, c: ^domain.Rig_Character, w: ^domain.Rig_Wizard, timings: ^Rig_Timings) -> string {
	start := time.tick_now()
	if e := rig_load_creature(w, c, request.creature, request.facing); e != "" {
		return e
	}
	if request.template_path != "" {
		if e := rig_apply_creature_template(s, w, request.template_path); e != "" {
			return e
		}
	}
	for edit in request.bone_edits {
		if edit.remove {
			if e := domain.rig_creature_remove_bone(w, edit.value); e != "" {
				return e
			}
			continue
		}
		parent, sep, name := strings.partition(edit.value, "=")
		if sep == "" || name == "" {
			return "--add-bone needs PARENT=NAME"
		}
		if _, e := domain.rig_creature_add_bone(w, parent, name); e != "" {
			return e
		}
	}
	for p in request.points {
		if e := domain.rig_wizard_correct(w, p.role, p.position); e != "" {
			return fmt.aprintf("%s: %s", p.role, e)
		}
	}
	timings.body_seconds = seconds_since(start)
	bind := time.tick_now()
	if e := domain.rig_wizard_continue(w); e != "" {
		return e
	}
	var_error: string
	w.rig, var_error = domain.rig_attach_parts(c, w.rig, request.attachments)
	if var_error != "" {
		return var_error
	}
	timings.rig_seconds = seconds_since(bind)
	if request.save_template != "" {
		return rig_save_creature_template(s, w, request.save_template)
	}
	return ""
}
