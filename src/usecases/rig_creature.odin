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

// Which end of a creature its rig takes for the head, and how to say that it is
// the other: nothing else goes wrong when a rig is the wrong way round.
@(private)
creature_head_note :: proc(w: ^domain.Rig_Wizard, c: ^domain.Rig_Character) -> string {
	low, size := creature_frame(c)
	at: [3]f32
	named := ""
	for p in w.anatomy.points {
		if strings.equal_fold(p.role, "head") || named == "" && strings.contains(strings.to_lower(p.role, context.temp_allocator), "head") {
			at, named = p.position, p.role
		}
	}
	other := domain.CREATURE_FACING_IDS[domain.rig_front_opposite(c)]
	if named == "" {
		sum, count := f32(0), 0
		for m in c.meshes {
			for v in m.vertices {
				if !m.hidden && v.z > low.z + .95*size.z {
					sum += v.y
					count += 1
				}
			}
		}
		return fmt.aprintf("It has no head bone. Its front is taken to be the end %.2f m up. If that is its rear, add --facing %s.", (sum/f32(max(count, 1))-low.y)/100, other)
	}
	return fmt.aprintf("Head: bone %s is %.2f m up, %.0f%% of the way from its rear end to its front end. If that is its tail, add --facing %s.", named, (at.y-low.y)/100, 100*(at.z-low.z)/size.z, other)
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
			return "--add-bone needs PARENT=NAME, or PARENT/CHILD=NAME for one between two"
		}
		// A bone of the file may have a slash in its own name.
		above, between, below := strings.partition(parent, "/")
		e: string
		if between != "" && !domain.rig_anatomy_has(w.anatomy, parent) {
			_, e = domain.rig_creature_insert_bone(w, above, below, name)
		} else {
			_, e = domain.rig_creature_add_bone(w, parent, name)
		}
		if e != "" {
			return fmt.aprintf("--add-bone %s: %s", edit.value, e)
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
	if request.creature == .Auto && w.creature == .Generic {
		append(&w.anatomy.warnings, "No animal it knows fits this shape, so its bones only follow its branches. If you know what it is, name it: --profile quadruped, bird, dragon, spider, insect, snake or winged-humanoid.")
	}
	append(&w.anatomy.warnings, creature_head_note(w, c))
	if request.save_template != "" {
		return rig_save_creature_template(s, w, request.save_template)
	}
	return ""
}
