package usecases

import "core:fmt"
import "core:path/filepath"
import "core:strings"
import "core:sync"

import "../domain/importer"
import mat "../domain/material"
import ui "../domain/unityimport"
import uf "../formats/unity"

// A Unity terrain on its way to s&box: the terrain (heights and splat map),
// its storage asset, and its layers' material keys, whose .tmat files are
// known once the materials are converted (write_terrains).
@(private)
Unity_Terrain_Job :: struct {
	terrain: importer.Terrain,
	storage: string,
	layers:  []int,
	source:  string,
	offset:  [3]f32,
}

// The Terrain component's TerrainData as an s&box terrain (ui.Models.terrain).
@(private)
tree_terrain :: proc(data: rawptr, g: ^ui.Graph, object: int, ref: uf.Ref) -> (storage: string, terrain: importer.Terrain, offset: [3]f32, ok: bool) {
	im := (^Unity_Import)(data)
	key := fmt.tprintf("%s:%d", ref.guid, ref.file_id)
	sync.mutex_lock(&im.lock)
	if i, seen := im.terrain_of[key]; seen {
		j := im.terrains[i]
		sync.mutex_unlock(&im.lock)
		return j.storage, j.terrain, j.offset, true
	}
	sync.mutex_unlock(&im.lock)
	path, known := im.src.guids[ref.guid]
	if !known {
		note(im, "%s: its TerrainData (guid %s) is not in the source", im.current, ref.guid)
		return
	}
	file := yaml_of(im, ref.guid)
	if file == nil {
		return
	}
	body: ^uf.Node
	for d in file.docs {
		if d.class_id == uf.CLASS_TERRAIN_DATA && (body == nil || d.file_id == ref.file_id) {
			body = d.body
		}
	}
	if body == nil {
		note(im, "%s: %s holds no TerrainData", im.current, path)
		return
	}
	td := uf.read_terrain_data(body, im.src.allocator)
	// Layers: TerrainLayer assets, or the old terrain's own.
	layers := make([dynamic]uf.Terrain_Layer, context.temp_allocator)
	for r in td.layer_refs {
		layer: uf.Terrain_Layer
		if lf := yaml_of(im, r.guid); lf != nil && len(lf.docs) > 0 {
			layer = uf.read_terrain_layer(lf.docs[0].body)
		} else {
			note(im, "%s: a terrain layer (guid %s) is not in the source", path, r.guid)
		}
		append(&layers, layer)
	}
	for l in td.layers {
		append(&layers, l)
	}
	// Splat maps: Texture2Ds inside the TerrainData's file, four layers each.
	alpha := make([]ui.Alpha_Map, len(td.alpha_maps), context.temp_allocator)
	for r, k in td.alpha_maps {
		source := file
		if r.guid != "" {
			source = yaml_of(im, r.guid)
		}
		if source == nil {
			continue
		}
		if at, has := source.by_id[r.file_id]; has {
			w, h, rgba, read := uf.read_texture_pixels(source.docs[at].body, context.temp_allocator)
			if read {
				alpha[k] = {w, h, rgba}
			} else {
				note(im, "%s: splat map %d is in a texture format the import does not read", path, k)
			}
		}
	}
	keys := make([]int, len(layers), im.src.allocator)
	names := make([]string, len(layers), context.temp_allocator)
	for l, k in layers {
		lkey := fmt.aprintf("layer:%s:%d", ref.guid, k, allocator = im.src.allocator)
		sync.mutex_lock(&im.lock)
		im.terrain_layers[lkey] = l
		sync.mutex_unlock(&im.lock)
		keys[k] = material_index(im, lkey)
	}
	t, at, converted := ui.convert_terrain(&td, alpha, names, im.src.allocator)
	if !converted {
		note(im, "%s: the terrain's heightmap is empty", path)
		return
	}
	if td.tree_count > 0 || td.detail_layers > 0 {
		note(im, "%s: %d trees and %d detail (grass) layers are left out", path, td.tree_count, td.detail_layers)
	}
	storage = strings.concatenate({mirror_path(im, path), ".terrain"}, im.src.allocator)
	sync.mutex_lock(&im.lock)
	im.terrain_of[strings.clone(key, im.src.allocator)] = len(im.terrains)
	append(&im.terrains, Unity_Terrain_Job{terrain = t, storage = storage, layers = keys, source = strings.clone(path, im.src.allocator), offset = at})
	sync.mutex_unlock(&im.lock)
	return storage, t, at, true
}

// The terrains' storage, each layer with its .tmat.
@(private)
write_terrains :: proc(im: ^Unity_Import) {
	for &j in im.terrains {
		materials := make([]string, len(j.layers), context.temp_allocator)
		for k, i in j.layers {
			if k >= 0 && k < len(im.material_asset) {
				materials[i] = im.material_asset[k]
			}
			if !strings.has_suffix(materials[i], ".tmat") {
				note(im, "%s: layer %d did not convert to a terrain material", j.source, i)
			}
		}
		j.terrain.materials = materials
		text := importer.terrain_storage_text(j.terrain, context.temp_allocator)
		write_out(im, asset_file(im, j.storage), transmute([]byte)text)
	}
}

// A terrain layer as a terrain material: its diffuse (times its tint), its
// normal, and HDRP/URP's mask map (metallic R, occlusion G, height B,
// smoothness A); one repeat covers the layer's tile size.
@(private)
terrain_layer_material :: proc(im: ^Unity_Import, key: string) -> (m: mat.Material, ok: bool) {
	l, known := im.terrain_layers[key]
	if !known {
		return
	}
	m = mat.MATERIAL_DEFAULT
	m.notes = make([dynamic]string)
	m.format = .Unity
	m.origin = "Unity TerrainLayer"
	m.normal_convention = .OpenGL
	m.hint = .Terrain
	texture :: proc(im: ^Unity_Import, r: uf.Ref) -> (path: string, meta: uf.Texture_Meta) {
		p, found := im.src.guids[r.guid]
		if !found || !mat.is_image_file(p) {
			return
		}
		text, _ := im.s.files.read_file(strings.concatenate({p, ".meta"}, context.temp_allocator), context.temp_allocator)
		return p, uf.read_texture_meta(string(text))
	}
	if p, _ := texture(im, l.diffuse); p != "" {
		m.color = mat.map_of(p)
		m.name = filepath.stem(p)
	}
	m.color_factor = {mat.srgb_to_linear(l.tint.r), mat.srgb_to_linear(l.tint.g), mat.srgb_to_linear(l.tint.b), 1}
	if p, meta := texture(im, l.normal); p != "" {
		m.normal = mat.map_of(p)
		m.normal_scale = l.normal_scale
		if meta.flip_green {
			m.normal_convention = .DirectX
		}
	}
	m.metalness_factor = l.metallic
	m.roughness_factor = 1 - l.smoothness
	if p, _ := texture(im, l.mask); p != "" {
		m.roughness = {file = p, channel = .A, high = 1, invert = true}
		m.roughness_factor = 1
		m.occlusion = mat.map_of(p, .G)
		m.height = mat.map_of(p, .B)
	}
	// The terrain material repeats every 2 m over uv_scale (tmat_text).
	if l.tile_size.x > 0 {
		m.uv_scale = {2 / l.tile_size.x, 2 / max(l.tile_size.y, 0.001)}
	}
	if m.name == "" {
		m.name = fmt.aprintf("terrain_layer_%s", key[strings.last_index_byte(key, ':') + 1:])
	}
	return m, true
}
