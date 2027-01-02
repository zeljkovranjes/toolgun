package gltf

import "../model"

// Everything the weapon importer takes from one glTF or GLB, in one pass:
// the scene (animated nodes are bones beside skin joints; a static file
// makes every node a bone), every animation sampled, and the full
// materials, one per glTF material as the scene's are.
Weapon_Read :: struct {
	scene:     model.Scene,
	clips:     []model.Clip,
	materials: []model.Source_Material,
	embedded:  []model.Embedded_Texture,
}

read_weapon :: proc(data: []byte, source_path: string, loader: Loader, allocator := context.allocator) -> (w: Weapon_Read, error: string) {
	context.allocator = allocator
	d: Document
	d.weapon = true
	if error = load(&d, data, loader); error != "" {
		return
	}
	w.scene.skeleton = d.skeleton
	read_meshes(&d, &w.scene)
	w.scene.clips = make([]model.Clip_Info, len(d.animations))
	w.clips = make([]model.Clip, len(d.animations))
	for a, i in d.animations {
		w.clips[i] = sample(&d, a, fps = key_rate(&d, a))
		name := string_of(a, "name")
		if name == "" {
			name = "animation"
		}
		w.clips[i].name = name
		w.scene.clips[i] = {name = name, frames = w.clips[i].frames, fps = w.clips[i].fps}
	}
	w.materials, w.embedded, error = document_materials(&d, source_path, loader)
	return
}
