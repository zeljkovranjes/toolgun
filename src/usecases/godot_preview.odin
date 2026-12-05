package usecases

import "core:path/filepath"
import "core:strings"

import gi "../domain/godotimport"
import "../domain/importer"
import "../formats/fbx"
import gd "../formats/godot"
import "../formats/gltf"
import "../formats/model"
import "../formats/texture"

// Thumbnails for the Godot importer's browser. A model file, mesh resource
// or prefab is drawn from what the import reads: Godot's imported scene (or
// the scene itself) built as one model, a mesh resource's surfaces, or a
// glTF or FBX Godot never imported, read with toolgun's readers. Parts take
// their material's albedo colour and texture.

godot_preview_model :: proc(s: Services, src: ^Godot_Source, a: importer.Asset, texture_limit: int, allocator := context.allocator) -> (p: Preview_Model, ok: bool) {
	context.allocator = allocator
	p.up = .Y
	data := Godot_Loader_Data{s, src}
	loader := godot_loader(&data)
	file: ^gi.File
	if a.kind == .Model && gi.is_model_path(a.id) {
		ms := godot_model_scene(s, src, a.id)
		if ms.file == nil || has_source_meshes(ms.file) {
			return godot_preview_raw(s, src, a, texture_limit)
		}
		file = ms.file
	} else {
		file = godot_file(s, src, a.id)
	}
	if file == nil {
		return
	}
	session: Material_Session
	images := make([dynamic]model.Image)
	if a.kind == .Model && !gi.is_model_path(a.id) {
		// A mesh resource: its surfaces, each with its own material.
		surfaces, error := gd.read_mesh(gi.res_resource({file, -1}), file.doc.major)
		if error != "" || len(surfaces) == 0 {
			return
		}
		meshes := make([]model.Mesh, len(surfaces))
		p.material_image = make([]int, len(surfaces))
		p.material_color = make([][4]f32, len(surfaces))
		for surface, k in surfaces {
			parts := make([]model.Mesh_Part, 1)
			parts[0] = {first = 0, count = len(surface.indices), material = k}
			meshes[k] = {positions = surface.positions, normals = surface.normals, uvs = surface.uvs, indices = surface.indices, parts = parts}
			r, resolved := gi.resolve(loader, file, surface.material)
			p.material_image[k], p.material_color[k] = godot_preview_material(s, src, loader, &session, &images, r, resolved, texture_limit)
		}
		p.meshes = meshes
		p.images = images[:]
		return p, true
	}
	tree, root := gi.instance_scene(loader, file, context.temp_allocator)
	if root < 0 {
		return
	}
	m := gi.build_model(loader, &tree, root, file.doc.major)
	if len(m.meshes) == 0 {
		// A prefab around a model kept whole (a character): that model.
		for n in tree.nodes {
			if n.model != "" && n.model != a.id {
				return godot_preview_model(s, src, {kind = .Model, id = n.model}, texture_limit, allocator)
			}
		}
		return
	}
	p.meshes = m.meshes[:]
	p.material_image = make([]int, len(m.materials))
	p.material_color = make([][4]f32, len(m.materials))
	for slot, k in m.materials {
		p.material_image[k], p.material_color[k] = godot_preview_material(s, src, loader, &session, &images, slot.res, slot.res.file != nil, texture_limit)
	}
	p.images = images[:]
	return p, true
}

// A material's albedo colour and its texture's image (appended to images;
// -1 for none). No material: a light grey.
@(private = "file")
godot_preview_material :: proc(s: Services, src: ^Godot_Source, loader: gi.Loader, session: ^Material_Session, images: ^[dynamic]model.Image, r: gi.Res, resolved: bool, limit: int) -> (image: int, color: [4]f32) {
	if !resolved || r.file == nil {
		return -1, {0.75, 0.75, 0.75, 1}
	}
	props := gi.res_resource(r).props
	color = gd.color_of(props, "albedo_color", {1, 1, 1, 1})
	v, has := gd.get(props, "albedo_texture")
	if !has {
		return -1, color
	}
	path := godot_preview_texture(s, src, loader, r.file, v)
	if path == "" {
		return -1, color
	}
	img, decoded := material_preview_image(s, session, path, limit)
	if !decoded {
		return -1, color
	}
	append(images, img)
	return len(images) - 1, color
}

// The file a texture value draws from: the image Godot imported (when the
// project has it), else Godot's imported copy, else a texture resource's
// load_path.
@(private = "file")
godot_preview_texture :: proc(s: Services, src: ^Godot_Source, loader: gi.Loader, file: ^gi.File, v: gd.Value) -> string {
	res := gi.ext_path(file, v)
	if res == "" {
		return ""
	}
	if disk := godot_disk_path(src, res, context.temp_allocator); s.files.kind(disk) == .File && texture_readable(disk) {
		return disk
	}
	if imported := godot_disk_path(src, godot_read_path(src, res), context.temp_allocator); s.files.kind(imported) == .File && !strings.has_suffix(imported, ".tres") && !strings.has_suffix(imported, ".res") {
		return imported
	}
	if f := godot_file(s, src, res); f != nil {
		if p := gd.text_of(gi.res_resource({f, -1}).props, "load_path"); p != "" {
			return godot_disk_path(src, p, context.temp_allocator)
		}
	}
	return ""
}

// A glTF or FBX Godot never imported, read as the import reads it.
@(private = "file")
godot_preview_raw :: proc(s: Services, src: ^Godot_Source, a: importer.Asset, limit: int) -> (p: Preview_Model, ok: bool) {
	p.up = .Y
	disk := godot_disk_path(src, a.id, context.temp_allocator)
	data, read := s.files.read_file(disk, context.temp_allocator)
	if !read {
		return
	}
	scene: model.Scene
	error: string
	switch strings.to_lower(filepath.ext(a.id), context.temp_allocator) {
	case ".fbx":
		scene, error = fbx.read(data, allow_static = true)
		if error != "" {
			return
		}
		fbx_to_godot(&scene, nil)
	case ".glb", ".gltf":
		Files :: struct {
			s:      Services,
			folder: string,
		}
		files := Files{s, filepath.dir(disk)}
		loader := gltf.Loader {
			data = &files,
			procedure = proc(data: rawptr, uri: string) -> ([]byte, bool) {
				f := (^Files)(data)
				return f.s.files.read_file(join({f.folder, uri}, context.temp_allocator), context.allocator)
			},
		}
		scene, error = gltf.read(data, loader, allow_static = true)
		if error != "" {
			return
		}
	case:
		return
	}
	if len(scene.meshes) == 0 {
		return
	}
	p.meshes = scene.meshes
	p.material_image = make([]int, len(scene.materials))
	p.material_color = make([][4]f32, len(scene.materials))
	images := make([dynamic]model.Image)
	session: Material_Session
	for m, i in scene.materials {
		p.material_image[i] = -1
		p.material_color[i] = m.base_color
		if m.texture < 0 || m.texture >= len(scene.textures) {
			continue
		}
		t := scene.textures[m.texture]
		img: model.Image
		decoded := false
		if t.image.width > 0 {
			img, decoded = t.image, true
		} else if len(t.data) > 0 {
			img, decoded = texture.decode(t.data, t.path, limit)
		} else if t.path != "" {
			img, decoded = material_preview_image(s, &session, join({filepath.dir(disk), t.path}, context.temp_allocator), limit)
		}
		if decoded {
			p.material_image[i] = len(images)
			append(&images, img)
			p.material_color[i] = {1, 1, 1, m.base_color.a}
		}
	}
	p.images = images[:]
	return p, true
}

// A texture asset's image: the source image, or Godot's imported copy.
godot_thumbnail_image :: proc(s: Services, src: ^Godot_Source, a: importer.Asset, size: int, allocator := context.allocator) -> (img: model.Image, ok: bool) {
	if a.kind != .Texture {
		return
	}
	session: Material_Session
	if disk := godot_disk_path(src, a.id, context.temp_allocator); s.files.kind(disk) == .File && texture_readable(disk) {
		return material_preview_image(s, &session, disk, size, allocator)
	}
	return material_preview_image(s, &session, a.file, size, allocator)
}
