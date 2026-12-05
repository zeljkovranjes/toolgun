package unity

// Unity terrains: a Terrain component (class 218) draws a TerrainData asset
// (class 156; binary in most projects, read_serialized), which holds the
// heightmap, the splat maps (RGBA Texture2Ds inside the asset, four layers
// each) and the layers: TerrainLayer assets (.terrainlayer, 2018.3 on) or,
// before, SplatPrototypes of its own. Read as UnityPy and AssetStudio read
// them.

CLASS_TERRAIN_DATA :: 156

Terrain_Layer :: struct {
	diffuse:     Ref,
	normal:      Ref,
	// HDRP and URP's mask map: metallic, AO, height, smoothness.
	mask:        Ref,
	// Metres one repeat of the textures covers, and its offset.
	tile_size:   [2]f32,
	tile_offset: [2]f32,
	metallic:    f32,
	smoothness:  f32,
	// The colour the diffuse is multiplied by (m_DiffuseRemapMax).
	tint:        [4]f32,
	normal_scale: f32,
}

Terrain_Data :: struct {
	name:        string,
	// Samples per side (Unity's are 2^n + 1), row by row along Z, X across.
	width:       int,
	height:      int,
	// Metres between samples (x, z) and the full height (y).
	scale:       [3]f32,
	// 0..32766 for 0..scale.y.
	heights:     []i16,
	// The layers: TerrainLayer assets, or (an old terrain) the layers it holds.
	layer_refs:  []Ref,
	layers:      []Terrain_Layer,
	// The splat maps: Texture2Ds, in this file (guid "") or elsewhere.
	alpha_maps:  []Ref,
	// Trees and detail (grass) the terrain paints.
	tree_count:  int,
	detail_layers: int,
}

// A TerrainData document's contents.
read_terrain_data :: proc(body: ^Node, allocator := context.allocator) -> (t: Terrain_Data) {
	context.allocator = allocator
	t.name = text_of(body, "m_Name")
	hm := get(body, "m_Heightmap")
	resolution := int_of(hm, "m_Resolution", 0)
	t.width = int_of(hm, "m_Width", resolution)
	t.height = int_of(hm, "m_Height", resolution)
	t.scale = vec3_of(hm, "m_Scale", {1, 1, 1})
	if heights := get(hm, "m_Heights"); heights != nil {
		switch heights.kind {
		case .Scalar:
			raw := hex_bytes(heights.text, context.temp_allocator)
			t.heights = make([]i16, len(raw) / 2)
			for &h, i in t.heights {
				h = i16(u16(raw[i * 2]) | u16(raw[i * 2 + 1]) << 8)
			}
		case .Seq:
			t.heights = make([]i16, len(heights.items))
			for item, i in heights.items {
				t.heights[i] = i16(as_int(item))
			}
		case .Map, .Null:
		}
	}
	splats := get(body, "m_SplatDatabase")
	layer_items := items_of(splats, "m_TerrainLayers")
	t.layer_refs = make([]Ref, len(layer_items))
	for item, i in layer_items {
		t.layer_refs[i] = as_ref(item)
	}
	old := items_of(splats, "m_Splats")
	t.layers = make([]Terrain_Layer, len(old))
	for item, i in old {
		l := &t.layers[i]
		l.diffuse = ref_of(item, "texture")
		l.normal = ref_of(item, "normalMap")
		l.tile_size = vec2_of(item, "tileSize", {15, 15})
		l.tile_offset = vec2_of(item, "tileOffset")
		l.metallic = f32_of(get(item, "specularMetallic"), "x", 0)
		l.smoothness = f32_of(item, "smoothness", 0)
		l.tint = {1, 1, 1, 1}
		l.normal_scale = 1
	}
	alpha := items_of(splats, "m_AlphaTextures")
	t.alpha_maps = make([]Ref, len(alpha))
	for item, i in alpha {
		t.alpha_maps[i] = as_ref(item)
	}
	t.tree_count = len(items_of(get(body, "m_DetailDatabase"), "m_TreeInstances"))
	t.detail_layers = len(items_of(get(body, "m_DetailDatabase"), "m_DetailPrototypes"))
	return
}

// A .terrainlayer's TerrainLayer.
read_terrain_layer :: proc(body: ^Node) -> (l: Terrain_Layer) {
	l.diffuse = ref_of(body, "m_DiffuseTexture")
	l.normal = ref_of(body, "m_NormalMapTexture")
	l.mask = ref_of(body, "m_MaskMapTexture")
	l.tile_size = vec2_of(body, "m_TileSize", {2, 2})
	l.tile_offset = vec2_of(body, "m_TileOffset")
	l.metallic = f32_of(body, "m_Metallic", 0)
	l.smoothness = f32_of(body, "m_Smoothness", 0)
	l.tint = get(body, "m_DiffuseRemapMax") != nil ? color_of(body, "m_DiffuseRemapMax") : {1, 1, 1, 1}
	l.normal_scale = f32_of(body, "m_NormalScale", 1)
	return
}

// A Texture2D held as data (a splat map): RGBA8 pixels, rows bottom up as
// Unity keeps them. ok is false for a format other than RGBA32, ARGB32,
// RGB24 or Alpha8, or data that does not fit.
read_texture_pixels :: proc(body: ^Node, allocator := context.allocator) -> (width, height: int, rgba: []byte, ok: bool) {
	width = int_of(body, "m_Width", 0)
	height = int_of(body, "m_Height", 0)
	format := int_of(body, "m_TextureFormat", 0)
	hex := text_of(body, "image data")
	if data := get(body, "_typelessdata"); data != nil {
		hex = data.text
	}
	raw := hex_bytes(hex, context.temp_allocator)
	n := width * height
	if n <= 0 {
		return
	}
	bpp: int
	switch format {
	case 1:
		bpp = 1
	case 3:
		bpp = 3
	case 4, 5:
		bpp = 4
	case:
		return
	}
	// The first (largest) mip.
	if len(raw) < n * bpp {
		return
	}
	rgba = make([]byte, n * 4, allocator)
	for i in 0 ..< n {
		p := raw[i * bpp:][:bpp]
		o := rgba[i * 4:][:4]
		switch format {
		case 1:
			o[0], o[1], o[2], o[3] = 0, 0, 0, p[0]
		case 3:
			o[0], o[1], o[2], o[3] = p[0], p[1], p[2], 255
		case 4:
			o[0], o[1], o[2], o[3] = p[0], p[1], p[2], p[3]
		case 5:
			o[0], o[1], o[2], o[3] = p[1], p[2], p[3], p[0]
		}
	}
	return width, height, rgba, true
}
