package usecases

import "core:path/filepath"
import "core:strings"

import "../domain/importer"
import mat "../domain/material"
import "../formats/fbx"
import "../formats/model"
import uf "../formats/unity"

// What the asset browser shows of an asset, worked out when a row comes
// into view: triangle counts, and the images thumbnails are drawn from.

// Measures an asset's triangles in the catalog; a model file with none
// (only a skeleton and takes, as Unity's animation FBX files are) is an
// animation.
unity_measure :: proc(s: Services, src: ^Unity_Source, index: int) {
	a := &src.catalog.assets[index]
	if a.kind != .Model || a.triangles >= 0 {
		return
	}
	a.triangles = unity_triangles(s, src, a^)
	if a.triangles == 0 && a.format == "FBX" {
		a.kind = .Animation
	}
}

// Triangles of a model asset; -1 for other kinds or a file that cannot be read.
unity_triangles :: proc(s: Services, src: ^Unity_Source, a: importer.Asset) -> int {
	if a.kind != .Model {
		return -1
	}
	switch a.format {
	case "FBX":
		data, ok := s.files.read_file(a.file, context.temp_allocator)
		if !ok {
			return -1
		}
		h, error := fbx.read_hierarchy(data, context.temp_allocator)
		if error != "" {
			return -1
		}
		total := 0
		for m in h.scene.meshes {
			total += len(m.indices) / 3
		}
		return total
	case "Mesh":
		data, ok := s.files.read_file(a.file, context.temp_allocator)
		if !ok {
			return -1
		}
		// The submeshes' index counts, without reading the vertices.
		total := 0
		rest := string(data)
		for line in strings.split_lines_iterator(&rest) {
			t := strings.trim_space(line)
			if strings.has_prefix(t, "indexCount: ") {
				n := 0
				for c in transmute([]byte)t[len("indexCount: "):] {
					if c < '0' || c > '9' {
						break
					}
					n = n * 10 + int(c - '0')
				}
				total += n / 3
			}
			if strings.has_prefix(t, "m_IndexBuffer") {
				break
			}
		}
		return total
	}
	return -1
}

// The image a thumbnail is drawn from: the package's own preview, the
// texture itself, a material's colour texture. ok false for what needs a
// render (models, prefabs) or has no image.
unity_thumbnail_image :: proc(s: Services, src: ^Unity_Source, a: importer.Asset, limit: int, allocator := context.allocator) -> (img: model.Image, ok: bool) {
	session: Material_Session
	if a.kind == .Texture {
		return material_preview_image(s, &session, a.file, limit, allocator)
	}
	if a.kind == .Material {
		if ball, made := unity_material_ball(s, src, a.file, limit, allocator); made {
			return ball, true
		}
	}
	if a.preview != "" {
		return material_preview_image(s, &session, a.preview, limit, allocator)
	}
	return {}, false
}

// A .mat on a lit ball, as s&box will draw it once converted: its colour,
// normal, roughness, metalness, occlusion and emission maps (the Material
// converter's preview_ball), so a flat colour still shows its texture.
unity_material_ball :: proc(s: Services, src: ^Unity_Source, file: string, size: int, allocator := context.allocator) -> (img: model.Image, ok: bool) {
	data, read := s.files.read_file(file, context.temp_allocator)
	if !read {
		return
	}
	u, error := uf.read_material(string(data), context.temp_allocator)
	if error != "" {
		return
	}
	shader := uf.builtin_shader_name(u.shader_guid, u.shader_file_id)
	m := mat.from_unity(u, shader, file, proc(data: rawptr, guid: string) -> mat.Unity_Texture {
		src := (^Unity_Source)(data)
		asset, found := src.guids[guid]
		if !found || !mat.is_image_file(asset) {
			return {}
		}
		return {path = asset, srgb = true}
	}, src, src.gamma)
	session: Material_Session
	decode :: proc(s: Services, session: ^Material_Session, m: mat.Map, limit: int) -> model.Image {
		if !mat.has(m) {
			return {}
		}
		img, _ := material_preview_image(s, session, m.file, limit, context.temp_allocator)
		return img
	}
	maps := mat.Preview_Maps {
		color     = decode(s, &session, m.color, 256),
		normal    = decode(s, &session, m.normal, 256),
		roughness = decode(s, &session, m.roughness, 256),
		metalness = decode(s, &session, m.metalness, 256),
		occlusion = decode(s, &session, m.occlusion, 256),
		emissive  = decode(s, &session, m.emissive, 256),
		specular  = decode(s, &session, m.specular, 256),
	}
	mat.init_tables()
	return mat.preview_ball(m, maps, false, size, {-0.5, 0.6, 0.8}, allocator), true
}

// The model a prefab draws with, for its thumbnail: the mesh asset its
// renderers (MeshFilter, SkinnedMeshRenderer) use most, else that of the
// first prefab it nests that has one. ok false for a prefab that draws
// nothing the catalog lists as a model.
unity_prefab_model :: proc(s: Services, src: ^Unity_Source, a: importer.Asset) -> (found: importer.Asset, ok: bool) {
	file := a.file
	// Nested prefabs, a few deep: a variant over its base.
	for _ in 0 ..< 4 {
		data, read := s.files.read_file(file, context.temp_allocator)
		if !read {
			return
		}
		y, error := uf.read_yaml(string(data), context.temp_allocator)
		if error != "" {
			return
		}
		uses := make(map[string]int, 8, context.temp_allocator)
		nested := ""
		for d in y.docs {
			switch d.class_id {
			case uf.CLASS_MESH_FILTER, uf.CLASS_SKINNED_MESH_RENDERER:
				if ref := uf.ref_of(d.body, "m_Mesh"); ref.guid != "" {
					uses[ref.guid] += 1
				}
			case uf.CLASS_PREFAB_INSTANCE:
				if ref := uf.ref_of(d.body, "m_SourcePrefab"); nested == "" && ref.guid != "" {
					nested = ref.guid
				}
			}
		}
		best := 0
		for guid, count in uses {
			if count <= best {
				continue
			}
			for m in src.catalog.assets {
				if m.id == guid && m.kind == .Model {
					found, ok, best = m, true, count
					break
				}
			}
		}
		if ok || nested == "" {
			return
		}
		next, known := src.guids[nested]
		if !known {
			return
		}
		file = next
	}
	return
}

// A .mat's colour texture (its file), "" for none.
unity_material_texture :: proc(s: Services, src: ^Unity_Source, file: string) -> string {
	data, ok := s.files.read_file(file, context.temp_allocator)
	if !ok {
		return ""
	}
	u, error := uf.read_material(string(data), context.temp_allocator)
	if error != "" {
		return ""
	}
	m := mat.from_unity(u, uf.builtin_shader_name(u.shader_guid, u.shader_file_id), file, proc(data: rawptr, guid: string) -> mat.Unity_Texture {
		src := (^Unity_Source)(data)
		if asset, found := src.guids[guid]; found && mat.is_image_file(asset) {
			return {path = asset, srgb = true}
		}
		return {}
	}, src)
	return mat.has(m.color) ? strings.clone(m.color.file) : ""
}

// A model asset's meshes and textures for a preview render (the Unity and
// Godot importers'), in the file's own frame: meshes in model space, each
// part's colour image when there is one.
Preview_Model :: struct {
	meshes: []model.Mesh,
	images: []model.Image,
	// Per material index in the meshes' parts, its image (-1 for none) and colour.
	material_image: []int,
	material_color: [][4]f32,
	up:             model.Up_Axis,
}

unity_preview_model :: proc(s: Services, src: ^Unity_Source, a: importer.Asset, texture_limit: int, allocator := context.allocator) -> (p: Preview_Model, ok: bool) {
	context.allocator = allocator
	switch a.format {
	case "FBX":
		data, read := s.files.read_file(a.file, context.temp_allocator)
		if !read {
			return
		}
		h, error := fbx.read_hierarchy(data)
		if error != "" {
			return
		}
		p.meshes = h.scene.meshes
		p.up = h.scene.skeleton.up_axis
		images := make([dynamic]model.Image)
		p.material_image = make([]int, len(h.scene.materials))
		p.material_color = make([][4]f32, len(h.scene.materials))
		meta := unity_meta(s, src, a.file)
		folder := filepath.dir(a.file)
		session: Material_Session
		for m, i in h.scene.materials {
			p.material_image[i] = -1
			p.material_color[i] = m.base_color
			file := ""
			// The project's .mat Unity would give it, by name.
			if meta.model.import_materials {
				for _, path in src.guids {
					if strings.equal_fold(filepath.base(path), strings.concatenate({m.name, ".mat"}, context.temp_allocator)) {
						file = unity_material_texture(s, src, path)
						break
					}
				}
			}
			if file == "" && m.texture >= 0 && m.texture < len(h.scene.textures) {
				t := h.scene.textures[m.texture]
				candidate, _ := filepath.join({folder, strings.trim_left(t.path, "/\\")}, context.temp_allocator)
				if s.files.kind(candidate) == .File {
					file = candidate
				} else {
					base := filepath.base(t.path)
					for _, path in src.guids {
						if strings.equal_fold(filepath.base(path), base) {
							file = path
							break
						}
					}
				}
			}
			if file != "" {
				if img, decoded := material_preview_image(s, &session, file, texture_limit); decoded {
					p.material_image[i] = len(images)
					append(&images, img)
					p.material_color[i] = {1, 1, 1, 1}
				}
			}
		}
		p.images = images[:]
		return p, len(p.meshes) > 0
	case "Mesh":
		data, read := s.files.read_file(a.file, context.temp_allocator)
		if !read {
			return
		}
		file, error := uf.read_yaml(string(data), context.temp_allocator)
		if error != "" {
			return
		}
		for d in file.docs {
			if d.class_id == uf.CLASS_MESH {
				um, mesh_error := uf.read_mesh(d.body, src.version)
				if mesh_error != "" {
					return
				}
				m := um.mesh
				for &uv in m.uvs {
					uv.y = 1 - uv.y
				}
				// Unity's left-handed X back to a right-handed frame.
				for &pos in m.positions {
					pos.x = -pos.x
				}
				for &n in m.normals {
					n.x = -n.x
				}
				meshes := make([]model.Mesh, 1)
				meshes[0] = m
				p.meshes = meshes
				p.material_image = make([]int, max(um.submeshes, 1))
				p.material_color = make([][4]f32, max(um.submeshes, 1))
				for i in 0 ..< len(p.material_image) {
					p.material_image[i] = -1
					p.material_color[i] = {0.75, 0.75, 0.75, 1}
				}
				return p, true
			}
		}
	}
	return
}
