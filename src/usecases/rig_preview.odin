package usecases

import "core:path/filepath"
import "core:strings"

import "../domain"
import "../formats/texture"

@(private)
rig_texture_search :: proc(character: ^domain.Rig_Character, engine_path: string) -> Texture_Search {
	search := Texture_Search{model_path = character.source_path, engine_path = engine_path}
	if character.source_path != "" {
		search.folders = make([]string, 1, context.temp_allocator)
		search.folders[0] = filepath.dir(character.source_path)
	}
	return search
}

// Keep the original bytes for export. Only the preview resizes the image.
@(private)
rig_texture :: proc(s: Services, character: ^domain.Rig_Character, search: ^Texture_Search, path: string) -> ([]byte, string, string) {
	for e in character.embedded_textures {
		if strings.equal_fold(slashes(e.name), path) {
			return e.data, base_name(path), ""
		}
	}
	data, file, error := read_model_texture(s, search, path)
	return data, base_name(file), error
}

// Each material's colour texture decoded for a preview, or an empty image
// if the texture cannot be resolved. Save reports any missing or bad links.
rig_preview_images :: proc(s: Services, character: ^domain.Rig_Character, allocator := context.allocator, engine_path := "") -> []domain.Image {
	context.allocator = allocator
	images := make([]domain.Image, len(character.materials))
	search := rig_texture_search(character, engine_path)
	for m, i in character.materials {
		name := m.color_texture
		if name == "" {
			continue
		}
		data, file, error := rig_texture(s, character, &search, slashes(unescape(name)))
		if error != "" || file == "" {
			continue
		}
		if image, ok := texture.decode(data, name); ok {
			images[i] = image
		}
	}
	return images
}
