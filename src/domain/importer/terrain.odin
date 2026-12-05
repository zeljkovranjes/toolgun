package importer

import "core:encoding/base64"
import "core:fmt"
import "core:math"
import "core:mem"

import "../../formats/texture"
import "../../jsondoc"

// An s&box terrain on its way to a .terrain: a square heightmap (0..65535
// over height inches, row r at local y = r cells, x across), the splat map
// (per texel the strongest layer, the next, and the next's share), the
// materials by layer, and its size.
Terrain :: struct {
	resolution: int,
	size:       f32,
	height:     f32,
	heights:    []u16,
	splat:      []u32,
	materials:  []string,
}

// The smallest power of two at least n, as s&box's terrains are sized.
terrain_resolution :: proc(n: int) -> int {
	r := 1
	for r < n {
		r *= 2
	}
	return r
}

// One splat texel from per-layer weights: the strongest layer as the base,
// the next as the overlay, blended by its share (s&box keeps two).
splat_texel :: proc(weights: []f32) -> u32 {
	first, second := -1, -1
	for w, k in weights[:min(len(weights), 32)] {
		if first < 0 || w > weights[first] {
			second = first
			first = k
		} else if second < 0 || w > weights[second] {
			second = k
		}
	}
	if first < 0 {
		return 0
	}
	packed := u32(first)
	if second >= 0 {
		a, b := weights[first], weights[second]
		blend := a + b > 0 ? b / (a + b) : 0
		packed |= u32(second) << 5 | u32(math.round(blend * 255)) << 10
	}
	return packed
}

// A TerrainStorage in the format s&box upgrades from (version 2: the maps
// inline, deflated and in base64), so no binary sidecar is needed.
terrain_storage_text :: proc(t: Terrain, allocator := context.allocator) -> string {
	pack :: proc(data: []byte) -> string {
		return base64.encode(texture.deflate(data, context.temp_allocator), allocator = context.temp_allocator)
	}
	maps := make(jsondoc.Object, context.temp_allocator)
	jsondoc.set(&maps, "heightmap", pack(mem.slice_to_bytes(t.heights)))
	jsondoc.set(&maps, "splatmap", pack(mem.slice_to_bytes(t.splat)))
	doc := make(jsondoc.Object, context.temp_allocator)
	jsondoc.set(&doc, "Maps", maps)
	jsondoc.set(&doc, "Resolution", jsondoc.Number(fmt.tprint(t.resolution)))
	jsondoc.set(&doc, "TerrainSize", jsondoc.Number(num(t.size)))
	jsondoc.set(&doc, "TerrainHeight", jsondoc.Number(num(t.height)))
	list := make(jsondoc.Array, context.temp_allocator)
	for m in t.materials {
		append(&list, m)
	}
	jsondoc.set(&doc, "Materials", list)
	settings := make(jsondoc.Object, context.temp_allocator)
	jsondoc.set(&settings, "HeightBlendEnabled", true)
	jsondoc.set(&settings, "HeightBlendSharpness", jsondoc.Number("0.87"))
	jsondoc.set(&doc, "MaterialSettings", settings)
	jsondoc.set(&doc, "ResourceVersion", jsondoc.Number("2"))
	jsondoc.set(&doc, "__references", make(jsondoc.Array, context.temp_allocator))
	jsondoc.set(&doc, "__version", jsondoc.Number("2"))
	return jsondoc.to_string(doc, allocator)
}

// The Terrain component that draws storage (a .terrain asset path).
terrain_component :: proc(t: Terrain, storage: string) -> (string, jsondoc.Object) {
	props := make(jsondoc.Object)
	jsondoc.set(&props, "__version", jsondoc.Number("1"))
	jsondoc.set(&props, "ClipMapLodExtentTexels", jsondoc.Number("256"))
	jsondoc.set(&props, "ClipMapLodLevels", jsondoc.Number("6"))
	jsondoc.set(&props, "EnableCollision", true)
	jsondoc.set(&props, "IsTrigger", false)
	jsondoc.set(&props, "MaterialOverride", nil)
	jsondoc.set(&props, "RenderType", string("On"))
	jsondoc.set(&props, "Static", true)
	jsondoc.set(&props, "Storage", storage)
	jsondoc.set(&props, "SubdivisionFactor", jsondoc.Number("1"))
	jsondoc.set(&props, "TerrainHeight", jsondoc.Number(num(t.height)))
	jsondoc.set(&props, "TerrainSize", jsondoc.Number(num(t.size)))
	return "Sandbox.Terrain", props
}
