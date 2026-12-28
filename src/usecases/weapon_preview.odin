package usecases

import "core:fmt"
import "core:path/filepath"
import "core:strings"

import weapon "../domain/weapon"
import "../formats/model"
import "../formats/texture"
import "../formats/vmdl"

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
	// The arms model on a gun whose arms were added, and why it is not drawn.
	hands:         Retarget_Source,
	has_hands:     bool,
	hands_note:    string,
	parts:         Weapon_Parts,
	// The images of each skin, as images has the weapon's own.
	skins:         [][]model.Image,
}

// Attachments as they are drawn: their models, and for each the colour
// image of its materials.
Weapon_Parts :: struct {
	read:   []Weapon_Attachment,
	images: [][]model.Image,
}

weapon_parts_load :: proc(s: Services, list: []weapon.Attachment, mounts: weapon.Attach_Mounts, allocator := context.allocator) -> Weapon_Parts {
	return weapon_parts_of(s, weapon_attachments_read(s, list, mounts, allocator), allocator)
}

@(private = "file")
weapon_parts_of :: proc(s: Services, read: []Weapon_Attachment, allocator := context.allocator) -> (p: Weapon_Parts) {
	p.read = read
	p.images = make([][]model.Image, len(read), allocator)
	for &a, i in read {
		p.images[i] = weapon_images(s, &a.session, allocator)
	}
	return
}

// Reads what the preview needs; the engine path finds the character's
// model ("" leaves third person to the character's bones).
weapon_preview_load :: proc(s: Services, session: ^Weapon_Session, engine_path: string, allocator := context.allocator) -> (p: Weapon_Preview) {
	context.allocator = allocator
	if session.arms != nil {
		p.fp, p.has_fp = session.arms.rig, true
		path := join({engine_path, "addons/content/Assets", weapon.FIRST_PERSON_ARMS_MODEL}, context.temp_allocator)
		if engine_path == "" {
			p.hands_note = "No s&box install was found, so the arms are not drawn here."
		} else if hands, error := arm_model_reading(s, path, engine_path, allocator); error != "" {
			p.hands_note = strings.concatenate({"The arms are not drawn here: ", error})
		} else {
			p.hands, p.has_hands = hands, true
			// Their textures are not read: skin, not white.
			for &m in p.hands.materials {
				m.base_color, m.texture = {0.5, 0.34, 0.26, 1}, -1
			}
		}
	} else if session.analysis.arm_count > 0 {
		// The rig keeps slices of what it builds in the temporary
		// allocator (the bind pose's mesh), so both are the preview's.
		context.temp_allocator = allocator
		p.fp, p.has_fp = weapon.first_person_build(session.analysis)
	}
	p.images = weapon_images(s, session)
	p.skins = make([][]model.Image, len(session.skins))
	for &skin, i in session.skins {
		p.skins[i] = weapon_skin_images(s, session, &skin, p.images)
	}
	p.parts = weapon_parts_of(s, session.attachments)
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

// The colour image of each scene material, width 0 for one without.
weapon_images :: proc(s: Services, session: ^Weapon_Session, allocator := context.allocator) -> []model.Image {
	images := make([]model.Image, len(session.source_of), allocator)
	for src, k in session.source_of {
		if src < 0 || src >= len(session.materials.materials) {
			continue
		}
		if data, ok := weapon_texture_bytes(s, session, session.materials.materials[src].color_texture); ok {
			if img, decoded := texture.decode(data, session.materials.materials[src].color_texture, allocator = allocator); decoded {
				images[k] = img
			}
		}
	}
	return images
}

// The user's own picture for the weapon's thumbnail.
weapon_thumbnail_image :: proc(s: Services, path: string, allocator := context.allocator) -> (image: model.Image, error: string) {
	data, ok := s.files.read_file(path, context.temp_allocator)
	if !ok {
		return {}, fmt.aprintf("%s could not be read.", path, allocator = allocator)
	}
	decoded: bool
	image, decoded = texture.decode(data, filepath.base(path), 2048, allocator)
	if !decoded || image.width <= 0 || image.height <= 0 {
		return {}, fmt.aprintf("%s is not an image toolgun can read: choose a PNG or JPEG.", filepath.base(path), allocator = allocator)
	}
	return image, ""
}

// One of the weapon's pictures as its setup frames it; own is the user's
// picture, width 0 to draw the weapon.
weapon_thumbnail_draw :: proc(session: ^Weapon_Session, images: []model.Image, own: model.Image, kind: weapon.Thumbnail_Kind, allocator := context.allocator) -> model.Image {
	size := weapon.THUMBNAIL_SIZES[kind]
	view := session.setup.thumbnail.views[kind]
	picture: weapon.Picture
	if own.width > 0 {
		picture = weapon.thumbnail_fit({own.width, own.height, own.pixels}, view, size.x, size.y, allocator)
	} else {
		sources := make([]weapon.Picture, len(images), context.temp_allocator)
		for image, k in images {
			sources[k] = {image.width, image.height, image.pixels}
			src := k < len(session.source_of) ? session.source_of[k] : -1
			if image.width > 0 || src < 0 {
				continue
			}
			// A material that is a colour and no texture, as the bake has it.
			if tint, has := session.materials.materials[src].color_factor.?; has {
				pixels := make([]u8, 4, context.temp_allocator)
				for c, i in tint {
					pixels[i] = u8(vmdl.linear_to_srgb(clamp(c, 0, 1)) * 255 + 0.5)
				}
				pixels[3] = 255
				sources[k] = {1, 1, pixels}
			}
		}
		a := session.analysis
		picture = weapon.thumbnail_render(&a.asset.mesh, a.weapon_triangles, sources, view, size.x, size.y, allocator)
	}
	return {width = picture.width, height = picture.height, pixels = picture.pixels}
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
