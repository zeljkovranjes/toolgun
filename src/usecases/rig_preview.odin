package usecases

import "core:path/filepath"
import "core:strings"

import "../domain"
import "../formats/texture"

// Each material's colour texture decoded for a preview (at most
// texture.PREVIEW_SIZE across), one image per material of the character; an
// image with no pixels where a material has none or it cannot be read. The
// texture is one the file embeds (by name, without case), else a file beside
// the character.
rig_preview_images :: proc(s: Services, character: ^domain.Rig_Character, allocator := context.allocator) -> []domain.Image {
	context.allocator = allocator
	images := make([]domain.Image, len(character.materials))
	folder := filepath.dir(character.source_path)
	for m, i in character.materials {
		name := m.color_texture
		if name == "" {
			continue
		}
		data: []byte
		for e in character.embedded_textures {
			if strings.equal_fold(e.name, name) {
				data = e.data
				break
			}
		}
		if data == nil {
			path := name
			if !filepath.is_abs(name) {
				path, _ = filepath.join({folder, name}, context.temp_allocator)
			}
			ok: bool
			if data, ok = s.files.read_file(path, context.temp_allocator); !ok {
				continue
			}
		}
		if image, ok := texture.decode(data, name); ok {
			images[i] = image
		}
	}
	return images
}
