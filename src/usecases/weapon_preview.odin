package usecases

import "core:path/filepath"
import "core:strings"

import weapon "../domain/weapon"
import "../formats/model"
import "../formats/texture"

// What the Weapon Importer's preview draws besides the session: the file's
// own arms with the weapon as the viewmodel bakes them (first person), the
// character's model (third person), and the images their materials show.
Weapon_Preview :: struct {
	fp:            weapon.First_Person_Rig,
	has_fp:        bool,
	// One per scene material of the weapon file (as its triangles name
	// them): the colour image, width 0 without one.
	images:        []model.Image,
	// The character holding the weapon, as the retargeter reads its model.
	character:     Retarget_Source,
	has_character: bool,
	// Why the character is drawn as bones only; "" when its model was read.
	character_note: string,
}

// Reads what the preview needs; the engine path finds the character's
// model ("" leaves third person to the character's bones).
weapon_preview_load :: proc(s: Services, session: ^Weapon_Session, engine_path: string, allocator := context.allocator) -> (p: Weapon_Preview) {
	context.allocator = allocator
	if session.analysis.arm_count > 0 {
		// The rig keeps slices of what it builds in the temporary
		// allocator (the bind pose's mesh), so both are the preview's.
		context.temp_allocator = allocator
		p.fp, p.has_fp = weapon.first_person_build(session.analysis)
	}
	p.images = make([]model.Image, len(session.source_of))
	for src, k in session.source_of {
		if src < 0 || src >= len(session.materials.materials) {
			continue
		}
		if data, ok := weapon_texture_bytes(s, session, session.materials.materials[src].color_texture); ok {
			if img, decoded := texture.decode(data, session.materials.materials[src].color_texture); decoded {
				p.images[k] = img
			}
		}
	}
	if engine_path == "" {
		p.character_note = "No s&box install was found, so the character is drawn as its bones."
		return
	}
	relative := session.character.kind == .Human ? "addons/citizen/Assets/models/citizen_human/human.vmdl" : "addons/citizen/Assets/models/citizen/citizen.vmdl"
	path := join({engine_path, relative}, context.temp_allocator)
	if s.files.kind(path) != .File {
		p.character_note = strings.concatenate({path, " is not there, so the character is drawn as its bones."})
		return
	}
	character, error := retarget_open(s, path, allocator, engine_path)
	if error != "" {
		p.character_note = error
		return
	}
	p.character, p.has_character = character, true
	return
}

// The bytes of a texture a material links: embedded in the file, at its
// path (absolute or beside the file), or by name in the folders beside it.
weapon_texture_bytes :: proc(s: Services, session: ^Weapon_Session, link: string) -> (data: []byte, ok: bool) {
	if strings.trim_space(link) == "" {
		return
	}
	decoded, _ := strings.replace_all(strings.trim_space(link), "\\", "/", context.temp_allocator)
	for e in session.materials.embedded_textures {
		if strings.equal_fold(e.name, link) || strings.equal_fold(e.name, decoded) {
			return e.data, true
		}
	}
	folder := filepath.dir(session.path)
	direct := filepath.is_abs(decoded) ? decoded : join({folder, decoded}, context.temp_allocator)
	if s.files.kind(direct) == .File {
		return s.files.read_file(direct, context.temp_allocator)
	}
	base := filepath.base(decoded)
	for candidate in ([3]string{folder, join({folder, "textures"}, context.temp_allocator), join({filepath.dir(folder), "textures"}, context.temp_allocator)}) {
		path := join({candidate, base}, context.temp_allocator)
		if s.files.kind(path) == .File {
			return s.files.read_file(path, context.temp_allocator)
		}
	}
	return
}
