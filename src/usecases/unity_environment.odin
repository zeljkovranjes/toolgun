package usecases

import "core:path/filepath"

import "../domain/importer"
import ui "../domain/unityimport"
import uf "../formats/unity"

// A scene's RenderSettings (skybox, ambient light, fog) as s&box's sky,
// ambient light and fog on an Environment object.
@(private)
scene_environment :: proc(im: ^Unity_Import, file: ^uf.Yaml_File, tree: ^importer.Scene_Tree, scene: string) {
	settings: ^uf.Node
	for d in file.docs {
		if d.class_id == uf.CLASS_RENDER_SETTINGS {
			settings = d.body
		}
	}
	if settings == nil {
		return
	}
	sky: ui.Skybox
	ref := uf.ref_of(settings, "m_SkyboxMaterial")
	if path, known := im.src.guids[ref.guid]; known && ref.file_id != 0 {
		if text, read := im.s.files.read_file(path, context.temp_allocator); read {
			if m, error := uf.read_material(string(text), context.temp_allocator); error == "" {
				sky.found = true
				sky.name = filepath.stem(path)
				sky.procedural = uf.builtin_shader_name(m.shader_guid, m.shader_file_id) == "Skybox/Procedural"
				sky.exposure = m.floats["_Exposure"] or_else (sky.procedural ? ui.PROCEDURAL_DEFAULT_EXPOSURE : 1)
				sky.thickness = m.floats["_AtmosphereThickness"] or_else 1
				sky.tint = {0.5, 0.5, 0.5, 1}
				for name in ([]string{"_SkyTint", "_Tint"}) {
					if c, has := m.colors[name]; has {
						sky.tint = c
						break
					}
				}
			}
		}
	}
	for n in ui.convert_environment(tree, settings, sky, context.temp_allocator) {
		note(im, "%s: %s", scene, n)
	}
}
