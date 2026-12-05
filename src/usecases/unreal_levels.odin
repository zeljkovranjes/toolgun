package usecases

import "core:fmt"
import "core:strings"

import "../domain/importer"
import ue "../domain/unrealimport"
import "../formats/unreal"

// Levels as s&box scenes (<level>.scene beside the level's mirror path), with
// each landscape as a Terrain and its storage (<level>_terrain.terrain).
@(private)
unreal_write_levels :: proc(im: ^Unreal_Import) {
	if len(im.levels) == 0 {
		return
	}
	assets := ue.Level_Assets {
		models    = make(map[string]string, len(im.jobs), context.temp_allocator),
		materials = make(map[string]string, len(im.material_keys), context.temp_allocator),
		clear     = make(map[string]bool, 8, context.temp_allocator),
	}
	for j in im.jobs {
		if j.error == "" {
			assets.models[j.path] = strings.concatenate({j.asset, ".vmdl"}, context.temp_allocator)
		}
	}
	for k, i in im.material_keys {
		if i < len(im.material_asset) && im.material_asset[i] != "" {
			assets.materials[k] = im.material_asset[i]
			if im.material_clear[i] {
				assets.clear[k] = true
			}
		}
	}
	for path in im.levels {
		data, ok := im.s.files.read_file(unreal_export_file(im, path, ".map.json"), context.temp_allocator)
		bin, ok_bin := im.s.files.read_file(unreal_export_file(im, path, ".map.bin"), context.temp_allocator)
		if !ok || !ok_bin {
			append(&im.result.errors, fmt.aprintf("%s: the reader wrote no level", path, allocator = im.allocator))
			continue
		}
		m, error := unreal.read_map(data, bin, context.temp_allocator)
		if error != "" {
			append(&im.result.errors, fmt.aprintf("%s: %s", path, error, allocator = im.allocator))
			continue
		}
		level := ue.convert_level(&m, assets, context.temp_allocator)
		base := unreal_mirror(im, path)
		for &t, k in level.terrains {
			file := k == 0 ? fmt.tprintf("%s_terrain.terrain", base) : fmt.tprintf("%s_terrain%d.terrain", base, k)
			// The landscape material as each layer's (Unreal blends its layers
			// inside one material, which bakes as one).
			tmat := assets.materials[t.material]
			layers := max(len(t.layers), 1)
			materials := make([dynamic]string, 0, layers, context.temp_allocator)
			if strings.has_suffix(tmat, ".tmat") {
				for _ in 0 ..< layers {
					append(&materials, tmat)
				}
			} else {
				unreal_note(im, "%s: the landscape material %s did not convert to a terrain material; the terrain has s&box's default", path, t.material)
			}
			if len(t.layers) > 1 {
				unreal_note(im, "%s: %d landscape layers (%s) are painted, each with the landscape's one material", path, len(t.layers), strings.join(t.layers, ", ", context.temp_allocator))
			}
			t.materials = materials[:]
			if !unreal_write_out(im, unreal_asset_file(im, file), transmute([]byte)importer.terrain_storage_text(t.storage, context.temp_allocator)) {
				continue
			}
			type, props := importer.terrain_component(t.storage, file)
			importer.add_component(&level.tree, t.object, type, props)
		}
		scene := strings.concatenate({base, ".scene"}, context.temp_allocator)
		text := importer.write_scene(&level.tree, path, m.name, context.temp_allocator)
		if unreal_write_out(im, unreal_asset_file(im, scene), transmute([]byte)text) {
			im.result.scenes += 1
		}
		unreal_note(im, "%s: %d renderers, %d lights (brightness x%.3g), %d cameras, %d decals, %d terrains from %d packages", path, level.renderers, level.lights, level.exposure, level.cameras, level.decals, len(level.terrains), m.packages)
		for l in level.left_out {
			unreal_note(im, "%s: %s", path, l)
		}
	}
}
