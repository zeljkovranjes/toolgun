package material

import "core:math"
import "core:strings"

import "../../formats/fbx"
import "../../formats/gltf"
import "../../formats/model"
import "../../formats/unity"
import "../../formats/unreal"

// Puts a texture where its role says. A role already filled keeps its first
// texture; a packed map fills what is still empty.
assign :: proc(m: ^Material, role: Role, file: string, convention := Normal_Convention.Unknown) {
	if file == "" {
		return
	}
	set :: proc(slot: ^Map, file: string, channel: Channel, invert := false, high: f32 = 1) -> bool {
		if has(slot^) {
			return false
		}
		slot^ = {file = file, channel = channel, high = high, invert = invert}
		return true
	}
	switch role {
	case .None:
	case .Color:
		set(&m.color, file, .RGB)
	case .Color_Alpha:
		if set(&m.color, file, .RGB) {
			set(&m.opacity, file, .A)
		}
	case .Normal, .Bump:
		if set(&m.normal, file, .RGB) {
			m.normal_is_bump = role == .Bump
			if convention != .Unknown {
				m.normal_convention = convention
			}
		}
	case .Roughness:
		set(&m.roughness, file, .R)
	case .Glossiness, .Smoothness:
		set(&m.roughness, file, .R, true)
	case .Metalness:
		if set(&m.metalness, file, .R) {
			m.metalness_factor = 1
		}
	case .Occlusion:
		set(&m.occlusion, file, .R)
	case .Height:
		set(&m.height, file, .R)
	case .Emissive:
		if set(&m.emissive, file, .RGB) && m.emissive_color == {} {
			m.emissive_color = {1, 1, 1}
		}
	case .Opacity:
		set(&m.opacity, file, .R)
	case .Specular:
		set(&m.specular, file, .RGB)
	case .Orm:
		set(&m.occlusion, file, .R)
		set(&m.roughness, file, .G)
		if set(&m.metalness, file, .B) {
			m.metalness_factor = 1
		}
	case .Mra:
		if set(&m.metalness, file, .R) {
			m.metalness_factor = 1
		}
		set(&m.roughness, file, .G)
		set(&m.occlusion, file, .B)
	case .Rma:
		set(&m.roughness, file, .R)
		if set(&m.metalness, file, .G) {
			m.metalness_factor = 1
		}
		set(&m.occlusion, file, .B)
	case .Metal_Rough:
		set(&m.roughness, file, .G)
		if set(&m.metalness, file, .B) {
			m.metalness_factor = 1
		}
	case .Metal_Smooth:
		if set(&m.metalness, file, .R) {
			m.metalness_factor = 1
		}
		set(&m.roughness, file, .A, true)
	case .Mask_Map:
		if set(&m.metalness, file, .R) {
			m.metalness_factor = 1
		}
		set(&m.occlusion, file, .G)
		set(&m.roughness, file, .A, true)
	}
}

// Finishing touches every source shares: an old-style specular map with no
// roughness gives a roughness (shiny where it is bright), and a colour map
// that is the only texture keeps the source's opacity in its alpha.
@(private)
finish :: proc(m: ^Material) {
	if has(m.specular) && !has(m.roughness) && !m.spec_gloss {
		m.roughness = {file = m.specular.file, channel = .Luma, low = 0, high = 0.65, invert = true}
		append(&m.notes, "roughness made from the specular map (shiny where it is bright)")
	}
	if m.blend != .Opaque && !has(m.opacity) && has(m.color) {
		m.opacity = {file = m.color.file, channel = .A, high = 1}
	}
}

// ---- glTF ---------------------------------------------------------------------------------------

// A glTF material; file gives the path or key of each texture.
from_gltf :: proc(info: gltf.Material_Info, source: string, file: proc(data: rawptr, t: gltf.Texture_Info) -> string, data: rawptr) -> Material {
	m := MATERIAL_DEFAULT
	m.notes = make([dynamic]string)
	m.name = info.name
	m.source = source
	m.format = .Gltf
	m.origin = "glTF PBR"
	m.normal_convention = .OpenGL
	m.color_factor = info.base_color
	m.roughness_factor = info.roughness
	m.metalness_factor = info.metallic
	m.normal_scale = info.normal.amount
	m.occlusion_strength = info.occlusion.amount
	m.emissive_color = info.emissive
	m.emissive_strength = info.emissive_strength
	m.double_sided = info.double_sided
	m.alpha_cutoff = info.alpha_cutoff
	m.transmission = info.transmission
	m.ior = info.ior
	m.clearcoat = info.clearcoat
	m.unlit = info.unlit
	switch info.alpha_mode {
	case "MASK":
		m.blend = .Mask
	case "BLEND":
		m.blend = .Translucent
	}
	if info.spec_gloss {
		m.origin = "glTF specular-glossiness"
		m.spec_gloss = true
		m.color_factor = info.diffuse
		if info.diffuse_texture.present {
			m.color = map_of(file(data, info.diffuse_texture))
		}
		if info.spec_gloss_texture.present {
			sg := file(data, info.spec_gloss_texture)
			m.specular = map_of(sg)
			m.roughness = {file = sg, channel = .A, high = info.glossiness, invert = true}
		} else {
			m.roughness_factor = 1 - info.glossiness
		}
		m.specular_factor = info.specular_factor
		m.metalness_factor = 0
	} else {
		if info.base_color_texture.present {
			m.color = map_of(file(data, info.base_color_texture))
		}
		if info.metallic_roughness.present {
			packed := file(data, info.metallic_roughness)
			m.roughness = map_of(packed, .G)
			m.metalness = map_of(packed, .B)
		}
	}
	if info.normal.present {
		m.normal = map_of(file(data, info.normal))
	}
	if info.occlusion.present {
		m.occlusion = map_of(file(data, info.occlusion), .R)
	}
	if info.emissive_texture.present {
		m.emissive = map_of(file(data, info.emissive_texture))
		// The factor is the picture's: without it the whole surface would glow.
		if !has(m.emissive) {
			m.emissive_color = {}
		}
	}
	if m.transmission > 0 {
		m.hint = .Glass
		append(&m.notes, "KHR_materials_transmission: glass")
	}
	if m.unlit {
		m.hint = .Unlit
	}
	if m.clearcoat > 0 {
		append(&m.notes, "clearcoat has no s&box equivalent and is left out")
	}
	// The colour texture's transform stands for the material's (s&box has one).
	t := info.base_color_texture.present ? info.base_color_texture : info.normal
	if t.present {
		m.uv_scale = t.scale
		m.uv_offset = t.offset
		if t.rotation != 0 {
			append(&m.notes, "KHR_texture_transform rotation is left out")
		}
		if t.tex_coord != 0 {
			append(&m.notes, "textures on a second UV set are read on the first")
		}
	}
	finish(&m)
	return m
}

// ---- FBX ----------------------------------------------------------------------------------------

// An FBX material: Lambert and Phong slots, Maya's Stingray PBS (Maya|TEX_*),
// 3ds Max's Physical Material (3dsMax|Parameters|*) and Arnold inputs, by
// their property names. Blender writes roughness into the shininess slot and
// metalness into the reflection factor.
from_fbx :: proc(entry: fbx.Material_Entry, creator: string, source: string, file: proc(data: rawptr, t: fbx.Material_Texture) -> string, data: rawptr) -> Material {
	m := MATERIAL_DEFAULT
	m.notes = make([dynamic]string)
	m.name = entry.name
	m.source = source
	m.format = .Fbx
	blender := strings.contains(creator, "Blender")
	value :: proc(e: fbx.Material_Entry, names: ..string) -> (v: fbx.Material_Value, ok: bool) {
		for n in names {
			if v, ok = fbx.material_value(e, n); ok {
				return
			}
		}
		return
	}
	stingray := false
	physical := false
	for v in entry.values {
		stingray ||= strings.has_prefix(v.name, "Maya|TEX_") || v.name == "Maya|base_color"
		physical ||= strings.has_prefix(v.name, "3dsMax|Parameters|")
	}
	switch {
	case stingray:
		m.origin = "Stingray PBS"
	case physical:
		m.origin = "3ds Max Physical"
	case entry.shading != "":
		m.origin = strings.concatenate({"FBX ", entry.shading})
	case:
		m.origin = "FBX"
	}
	// Colour: the PBS base colour, else Diffuse times its factor.
	if v, ok := value(entry, "Maya|base_color", "3dsMax|Parameters|base_color", "Maya|baseColor"); ok && v.count >= 3 {
		m.color_factor = {f32(v.values[0]), f32(v.values[1]), f32(v.values[2]), 1}
	} else if v, ok = value(entry, "DiffuseColor", "Diffuse"); ok && v.count >= 3 {
		factor: f64 = 1
		if f, has_factor := value(entry, "DiffuseFactor"); has_factor && f.count >= 1 && v.name == "DiffuseColor" {
			factor = f.values[0]
		}
		m.color_factor = {f32(v.values[0] * factor), f32(v.values[1] * factor), f32(v.values[2] * factor), 1}
	}
	if v, ok := value(entry, "Maya|metallic", "3dsMax|Parameters|metalness", "Maya|metalness"); ok && v.count >= 1 {
		m.metalness_factor = f32(v.values[0])
	} else if v, ok = value(entry, "ReflectionFactor"); ok && blender && v.count >= 1 {
		m.metalness_factor = f32(v.values[0])
	}
	gloss_inverted := false
	if v, ok := value(entry, "3dsMax|Parameters|roughness_inv"); ok && v.count >= 1 && v.values[0] != 0 {
		gloss_inverted = true
	}
	if v, ok := value(entry, "Maya|roughness", "3dsMax|Parameters|roughness", "Maya|specularRoughness"); ok && v.count >= 1 {
		m.roughness_factor = gloss_inverted ? 1 - f32(v.values[0]) : f32(v.values[0])
	} else if v, ok = value(entry, "Shininess", "ShininessExponent"); ok && v.count >= 1 {
		s := f32(max(v.values[0], 0))
		// Blender writes (1 - roughness) * 128; Phong's exponent maps to GGX
		// roughness as sqrt(2 / (n + 2)).
		m.roughness_factor = blender ? clamp(1 - s / 128, 0, 1) : clamp(math.sqrt(2 / (s + 2)), 0.05, 1)
	}
	if v, ok := value(entry, "Maya|emissive", "3dsMax|Parameters|emit_color", "EmissiveColor"); ok && v.count >= 3 {
		m.emissive_color = {f32(v.values[0]), f32(v.values[1]), f32(v.values[2])}
		strength: f64 = 1
		if f, has_factor := value(entry, "Maya|emissive_intensity", "3dsMax|Parameters|emission", "EmissiveFactor"); has_factor && f.count >= 1 {
			strength = f.values[0]
		}
		m.emissive_strength = f32(strength)
	}
	if v, ok := value(entry, "Opacity"); ok && v.count >= 1 && v.values[0] < 0.999 && v.values[0] > 0 {
		m.color_factor.a = f32(v.values[0])
		m.blend = .Translucent
	}
	// Stingray's use_*_map switches say which linked textures count.
	used :: proc(e: fbx.Material_Entry, property: string) -> bool {
		if !strings.has_prefix(property, "Maya|TEX_") {
			return true
		}
		slot := strings.trim_suffix(property[len("Maya|TEX_"):], "_map")
		v, ok := fbx.material_value(e, strings.concatenate({"Maya|use_", slot, "_map"}, context.temp_allocator))
		return !ok || v.count == 0 || v.values[0] != 0
	}
	for t in entry.textures {
		if !used(entry, t.property) {
			continue
		}
		path := file(data, t)
		if path == "" {
			continue
		}
		role := role_from_property(t.property)
		switch t.property {
		case "ShininessExponent", "Shininess":
			role = blender ? .Roughness : .Glossiness
		case "ReflectionFactor":
			role = blender ? .Metalness : .None
		case "TransparentColor", "TransparencyFactor":
			role = .Opacity
		case "SpecularColor", "SpecularFactor":
			role = .Specular
		}
		if role == .Roughness && gloss_inverted {
			role = .Glossiness
		}
		if role == .Opacity && m.blend == .Opaque {
			m.blend = .Translucent
		}
		before := has(m.metalness)
		assign(&m, role, path)
		if role == .Metalness && !before && has(m.metalness) {
			m.metalness_factor = 1
		}
		if role == .Color && (t.scale != {1, 1} || t.offset != {}) {
			m.uv_scale = t.scale
			m.uv_offset = t.offset
		}
	}
	// A texture replaces the colour it would multiply in most exporters.
	if has(m.color) && !stingray && !physical {
		m.color_factor.rgb = 1
	}
	finish(&m)
	return m
}

// ---- the rigger's source materials (OBJ's MTL) ----------------------------------------------------

from_source_material :: proc(sm: model.Source_Material, source: string, format: Source_Format) -> Material {
	m := MATERIAL_DEFAULT
	m.notes = make([dynamic]string)
	m.name = sm.name
	m.source = source
	m.format = format
	m.roughness_factor = sm.roughness_factor
	m.metalness_factor = sm.metallic_factor
	m.origin = format == .Obj ? "OBJ MTL" : SOURCE_FORMAT_NAMES[format]
	if c, ok := sm.color_factor.?; ok {
		m.color_factor.rgb = c
	}
	m.color_factor.a = sm.opacity_factor
	if sm.color_texture != "" {
		m.color = map_of(sm.color_texture)
		m.color_factor.rgb = 1
	}
	if sm.normal_texture != "" {
		m.normal = map_of(sm.normal_texture)
	}
	if sm.roughness_texture != "" {
		m.roughness = map_of(sm.roughness_texture, .R)
	}
	if sm.metalness_texture != "" {
		m.metalness = map_of(sm.metalness_texture, .R)
		m.metalness_factor = 1
	}
	if sm.metallic_roughness_texture != "" {
		m.roughness = map_of(sm.metallic_roughness_texture, .G)
		m.metalness = map_of(sm.metallic_roughness_texture, .B)
	}
	if sm.occlusion_texture != "" {
		m.occlusion = map_of(sm.occlusion_texture, .R)
	}
	if sm.emissive_texture != "" {
		m.emissive = map_of(sm.emissive_texture)
		m.emissive_color = 1
	} else if sm.authored_emission {
		m.emissive_color = sm.emissive_factor
	}
	if sm.opacity_texture != "" {
		m.opacity = map_of(sm.opacity_texture, .R)
	}
	m.double_sided = sm.double_sided
	switch {
	case sm.alpha_test:
		m.blend = .Mask
	case sm.translucent:
		m.blend = .Translucent
	}
	m.alpha_cutoff = sm.alpha_cutoff
	finish(&m)
	return m
}

// ---- Unity --------------------------------------------------------------------------------------

// What a Unity texture slot resolves to.
Unity_Texture :: struct {
	path:      string,
	// The import settings: a normal map, and one Unity flips (DirectX).
	normal:    bool,
	flip:      bool,
	srgb:      bool,
}

// A Unity material by its property names, as AssetRipper and UnityPy read
// them: the built-in Standard shaders (_MainTex, _MetallicGlossMap,
// _BumpMap, ...), URP Lit (_BaseMap, _BaseColor, _Smoothness, _WorkflowMode,
// _Surface) and HDRP Lit (_BaseColorMap, _MaskMap, _NormalMap,
// _EmissiveColorMap, _SurfaceType). Colours are stored in gamma space (HDR
// emission too, past 1; HDRP's emission is linear). Unity's UV origin is the
// bottom left, s&box's the top left: offsets turn over. gamma: the project
// renders in gamma space (ProjectSettings' m_ActiveColorSpace 0), which
// changes what the emission is worth (gamma_emission).
from_unity :: proc(mat: unity.Material, shader: string, source: string, resolve: proc(data: rawptr, guid: string) -> Unity_Texture, data: rawptr, gamma := false) -> Material {
	m := MATERIAL_DEFAULT
	m.notes = make([dynamic]string)
	m.name = mat.name
	m.source = source
	m.format = .Unity
	m.normal_convention = .OpenGL
	m.origin = shader != "" ? strings.concatenate({"Unity ", shader}) : "Unity"
	number :: proc(mat: unity.Material, names: ..string) -> (f32, bool) {
		for n in names {
			if v, ok := mat.floats[n]; ok {
				return v, true
			}
		}
		return 0, false
	}
	color :: proc(mat: unity.Material, names: ..string) -> ([4]f32, bool) {
		for n in names {
			if v, ok := mat.colors[n]; ok {
				return v, true
			}
		}
		return {}, false
	}
	keyword :: proc(mat: unity.Material, k: string) -> bool {
		for w in mat.keywords {
			if w == k {
				return true
			}
		}
		return false
	}
	slot :: proc(mat: unity.Material, names: ..string) -> (unity.Texture_Slot, bool) {
		for n in names {
			for t in mat.textures {
				if t.name == n && t.guid != "" {
					return t, true
				}
			}
		}
		return {}, false
	}
	hdrp := false
	for t in mat.textures {
		hdrp ||= t.name == "_BaseColorMap" || t.name == "_MaskMap"
	}
	lower_shader := strings.to_lower(shader, context.temp_allocator)
	if c, ok := color(mat, "_BaseColor", "_Color"); ok {
		m.color_factor = {srgb_to_linear(c.r), srgb_to_linear(c.g), srgb_to_linear(c.b), c.a}
	}
	base, has_base := slot(mat, "_BaseColorMap", "_BaseMap", "_MainTex", "_Albedo", "_AlbedoMap", "_Diffuse", "_DiffuseMap")
	if has_base {
		t := resolve(data, base.guid)
		if t.path != "" {
			m.color = map_of(t.path)
		}
		m.uv_scale = base.scale
		m.uv_offset = {base.offset.x, 1 - base.scale.y - base.offset.y}
		m.uv_offset.y -= math.floor(m.uv_offset.y)
	}
	// Specular setup: Standard (Specular setup), URP's _WorkflowMode 0.
	specular_setup := strings.contains(lower_shader, "specular")
	if v, ok := number(mat, "_WorkflowMode"); ok && v == 0 {
		specular_setup = true
	}
	smoothness: f32 = 0.5
	if v, ok := number(mat, "_Smoothness", "_Glossiness"); ok {
		smoothness = v
	}
	gloss_scale: f32 = 1
	if v, ok := number(mat, "_GlossMapScale"); ok {
		gloss_scale = v
	}
	// Smoothness from the albedo's alpha (_SmoothnessTextureChannel 1) or the
	// metallic (or specular) map's.
	from_albedo := keyword(mat, "_SMOOTHNESS_TEXTURE_ALBEDO_CHANNEL_A")
	if v, ok := number(mat, "_SmoothnessTextureChannel"); ok {
		from_albedo = v == 1
	}
	metal: f32
	if v, ok := number(mat, "_Metallic"); ok {
		metal = v
	}
	m.metalness_factor = metal
	if hdrp {
		if mask, ok := slot(mat, "_MaskMap"); ok {
			t := resolve(data, mask.guid)
			if t.path != "" {
				low, high: f32 = 0, 1
				if v, has_v := number(mat, "_SmoothnessRemapMin"); has_v {
					low = v
				}
				if v, has_v := number(mat, "_SmoothnessRemapMax"); has_v {
					high = v
				}
				m.metalness = {file = t.path, channel = .R, high = 1}
				m.metalness_factor = 1
				if v, has_v := number(mat, "_MetallicRemapMax"); has_v {
					m.metalness.high = v
				}
				m.occlusion = {file = t.path, channel = .G, high = 1}
				if v, has_v := number(mat, "_AORemapMin"); has_v {
					m.occlusion.low = v
				}
				m.roughness = {file = t.path, channel = .A, low = low, high = high, invert = true}
			}
		} else {
			m.roughness_factor = 1 - smoothness
		}
	} else if specular_setup {
		m.spec_gloss = true
		m.metalness_factor = 0
		if c, ok := color(mat, "_SpecColor"); ok {
			m.specular_factor = {srgb_to_linear(c.r), srgb_to_linear(c.g), srgb_to_linear(c.b)}
		}
		if spec, ok := slot(mat, "_SpecGlossMap"); ok {
			t := resolve(data, spec.guid)
			if t.path != "" {
				m.specular = map_of(t.path)
				m.specular_factor = 1
				if !from_albedo {
					m.roughness = {file = t.path, channel = .A, high = gloss_scale, invert = true}
				}
			}
		}
	} else if mg, ok := slot(mat, "_MetallicGlossMap"); ok {
		t := resolve(data, mg.guid)
		if t.path != "" {
			m.metalness = map_of(t.path, .R)
			m.metalness_factor = 1
			if !from_albedo {
				m.roughness = {file = t.path, channel = .A, high = gloss_scale, invert = true}
			}
		}
	}
	if !has(m.roughness) {
		if from_albedo && has(m.color) {
			m.roughness = {file = m.color.file, channel = .A, high = gloss_scale, invert = true}
		} else {
			m.roughness_factor = 1 - smoothness
		}
	}
	if n, ok := slot(mat, "_NormalMap", "_BumpMap", "_Normal"); ok {
		t := resolve(data, n.guid)
		if t.path != "" {
			m.normal = map_of(t.path)
			if t.flip {
				m.normal_convention = .DirectX
			}
		}
		if v, has_v := number(mat, "_NormalScale", "_BumpScale"); has_v {
			m.normal_scale = v
		}
	}
	if occlusion, ok := slot(mat, "_OcclusionMap"); ok && !has(m.occlusion) {
		t := resolve(data, occlusion.guid)
		if t.path != "" {
			// Standard reads occlusion from green.
			m.occlusion = map_of(t.path, .G)
		}
		if v, has_v := number(mat, "_OcclusionStrength"); has_v {
			m.occlusion_strength = v
		}
	}
	if h, ok := slot(mat, "_ParallaxMap", "_HeightMap"); ok {
		t := resolve(data, h.guid)
		if t.path != "" {
			m.height = map_of(t.path, .G)
		}
	}
	emission_on := keyword(mat, "_EMISSION") || hdrp
	if e, ok := slot(mat, "_EmissiveColorMap", "_EmissionMap"); ok && emission_on {
		t := resolve(data, e.guid)
		if t.path != "" {
			m.emissive = map_of(t.path)
		}
	}
	if c, ok := color(mat, "_EmissiveColor", "_EmissionColor"); ok && emission_on {
		switch {
		case hdrp:
			m.emissive_color = c.rgb
		case gamma && !strings.contains(lower_shader, "universal"):
			m.emissive_color = c.rgb
			m.emissive_gamma = true
		case:
			m.emissive_color = {srgb_to_linear(c.r), srgb_to_linear(c.g), srgb_to_linear(c.b)}
		}
		if has(m.emissive) && c.rgb == {} {
			m.emissive = {}
		}
		m.emissive_gamma &&= max(c.r, c.g, c.b) > 0
	}
	// Surface: Standard's _Mode (1 cutout, 2 fade, 3 transparent), URP's
	// _Surface and _AlphaClip, HDRP's _SurfaceType and _AlphaCutoffEnable.
	mode, has_mode := number(mat, "_Mode")
	surface, _ := number(mat, "_Surface", "_SurfaceType")
	clip, _ := number(mat, "_AlphaClip", "_AlphaCutoffEnable")
	switch {
	case has_mode && mode == 1, clip == 1, keyword(mat, "_ALPHATEST_ON"):
		m.blend = .Mask
	case has_mode && (mode == 2 || mode == 3), surface == 1, keyword(mat, "_SURFACE_TYPE_TRANSPARENT"), keyword(mat, "_ALPHABLEND_ON"):
		m.blend = .Translucent
	}
	if v, ok := number(mat, "_Cutoff", "_AlphaCutoff"); ok {
		m.alpha_cutoff = v
	}
	if v, ok := number(mat, "_Cull", "_CullMode"); ok && v == 0 {
		m.double_sided = true
	}
	if v, ok := number(mat, "_DoubleSidedEnable"); ok && v == 1 {
		m.double_sided = true
	}
	if strings.contains(lower_shader, "decal") {
		m.hint = .Decal
	} else if strings.contains(lower_shader, "unlit") {
		m.hint = .Unlit
	} else if strings.contains(lower_shader, "terrain") {
		m.hint = .Terrain
	}
	if v, ok := number(mat, "_RefractionModel"); ok && v > 0 && m.blend == .Translucent {
		m.hint = .Glass
		if ior, has_ior := number(mat, "_Ior"); has_ior {
			m.ior = ior
		}
	}
	if !has_base && !has(m.color) && len(mat.textures) > 0 && shader != "" && !strings.contains(lower_shader, "lit") && !strings.contains(lower_shader, "standard") && !strings.contains(lower_shader, "diffuse") {
		append(&m.notes, "custom shader: textures matched by their property names")
		for t in mat.textures {
			if t.guid == "" {
				continue
			}
			r := resolve(data, t.guid)
			role := role_from_property(t.name)
			if r.normal && role != .Normal {
				role = .Normal
			}
			assign(&m, role, r.path)
		}
	}
	finish(&m)
	return m
}

srgb_to_linear :: proc(c: f32) -> f32 {
	return c <= 0.04045 ? c / 12.92 : math.pow((c + 0.055) / 1.055, 2.4)
}

linear_to_srgb :: proc(c: f32) -> f32 {
	v := clamp(c, 0, 1)
	return v <= 0.0031308 ? v * 12.92 : 1.055 * math.pow(v, 1 / 2.4) - 0.055
}

// The linear emission that makes, on a surface of albedo (gamma encoded) lit
// at full strength, the pixel Unity's gamma colour space makes by adding the
// gamma-encoded emission: lin(albedo + emission) - lin(albedo). A dim
// emission over a dark colour is worth several times its own linear value
// (NavyGrid's grid: 0.086 x 1.33 over navy, 0.045 against 0.011).
gamma_emission :: proc(albedo, emission: [3]f32) -> (e: [3]f32) {
	for i in 0 ..< 3 {
		a := clamp(albedo[i], 0, 1)
		e[i] = srgb_to_linear(a + max(emission[i], 0)) - srgb_to_linear(a)
	}
	return
}

// The most a gamma_emission bake of m can hold: its emission over the
// brightest albedo its colour factor allows (the difference grows with the
// albedo). The baked map holds the emission over this, the vmat's brightness
// brings it back.
gamma_emission_scale :: proc(m: Material) -> f32 {
	top := [3]f32{linear_to_srgb(m.color_factor.r), linear_to_srgb(m.color_factor.g), linear_to_srgb(m.color_factor.b)}
	e := gamma_emission(top, m.emissive_color * m.emissive_strength)
	return max(e.r, e.g, e.b, 1e-6)
}

// ---- Unreal -------------------------------------------------------------------------------------

// An Unreal material or instance: its texture parameters by name (BaseColor,
// Normal, ORM, ...), the textures named by Unreal's prefix and suffix
// convention when the parameter's name says nothing, its scalar and vector
// parameters, blend mode and domain. Unreal's normal maps are DirectX-style.
from_unreal :: proc(mat: unreal.Material, source: string, resolve: proc(data: rawptr, t: unreal.Texture_Parameter) -> string, data: rawptr) -> Material {
	m := MATERIAL_DEFAULT
	m.notes = make([dynamic]string)
	m.name = mat.name
	m.source = source
	m.format = .Unreal
	m.normal_convention = .DirectX
	m.origin = mat.class == "umodel" ? "Unreal (UModel)" : strings.concatenate({"Unreal ", mat.class})
	m.metalness_factor = 0
	for t in mat.textures {
		path := resolve(data, t)
		if path == "" {
			continue
		}
		role := Role.None
		if mat.class == "umodel" {
			switch t.name {
			case "Diffuse":
				role = .Color
			case "Normal":
				role = .Normal
			case "Specular":
				role = .Specular
			case "SpecPower":
				role = .Glossiness
			case "Opacity":
				role = .Opacity
			case "Emissive":
				role = .Emissive
			case "Mask":
				role = .None
			}
		} else {
			role = role_from_property(t.name)
		}
		// The texture's own name is the better guide for packed maps and
		// parameters named after their use (Layer1, Tex).
		named := role_from_name(t.texture)
		if named.role != .None && (role == .None || role == .Color && named.role != .Color || role == .Specular && named.role in PACKED_ROLES) {
			role = named.role
		}
		if role == .None {
			continue
		}
		assign(&m, role, path, named.convention)
	}
	scalar :: proc(mat: unreal.Material, words: ..string) -> (f32, bool) {
		for name, v in mat.scalars {
			lower := strings.to_lower(name, context.temp_allocator)
			for w in words {
				if strings.contains(lower, w) {
					return v, true
				}
			}
		}
		return 0, false
	}
	vector :: proc(mat: unreal.Material, words: ..string) -> ([4]f32, bool) {
		for name, v in mat.vectors {
			lower := strings.to_lower(name, context.temp_allocator)
			for w in words {
				if strings.contains(lower, w) {
					return v, true
				}
			}
		}
		return {}, false
	}
	if v, ok := scalar(mat, "metal"); ok && !has(m.metalness) {
		m.metalness_factor = v
	}
	if v, ok := scalar(mat, "rough"); ok && !has(m.roughness) {
		m.roughness_factor = v
	}
	if c, ok := vector(mat, "basecolor", "base color", "tint", "color", "diffuse"); ok {
		m.color_factor.rgb = c.rgb
	}
	// Without the graph the mask an emissive parameter is multiplied by is
	// unknown: a glow over the whole surface is kept only on a surface with no
	// colour map (a lamp's bulb), not over a textured one (Lyra's mannequin).
	if c, ok := vector(mat, "emissive", "emission"); ok && (has(m.emissive) || !has(m.color)) {
		m.emissive_color = c.rgb
		if v, has_strength := scalar(mat, "emissive", "emission", "glow"); has_strength {
			m.emissive_strength = v
		}
	} else if ok && c.rgb != {} {
		append(&m.notes, "its emissive parameter has no mask in a cooked material: left out rather than lighting the whole surface")
	} else if v, has_strength := scalar(mat, "emissive", "emission", "glow"); has_strength {
		m.emissive_strength = v
	}
	switch mat.blend_mode {
	case "BLEND_Masked":
		m.blend = .Mask
		m.alpha_cutoff = mat.opacity_mask_clip
	case "BLEND_Translucent", "BLEND_AlphaComposite", "BLEND_AlphaHoldout":
		m.blend = .Translucent
	case "BLEND_Additive":
		m.blend = .Additive
	}
	m.double_sided = mat.two_sided
	if strings.contains(mat.domain, "Decal") {
		m.hint = .Decal
	}
	if strings.contains(mat.shading, "Unlit") {
		m.hint = .Unlit
	}
	finish(&m)
	return m
}

PACKED_ROLES :: bit_set[Role]{.Orm, .Mra, .Rma, .Metal_Rough, .Metal_Smooth, .Mask_Map}

// ---- loose texture sets -------------------------------------------------------------------------

// A set of images sharing a name before their map suffix.
Texture_Set :: struct {
	name:   string,
	folder: string,
	files:  [dynamic]Set_File,
}

Set_File :: struct {
	path:       string,
	role:       Role,
	convention: Normal_Convention,
}

// The images grouped by folder and the name before their suffix; sets with
// a colour map or at least two maps.
group_texture_sets :: proc(images: []string, folder_of: proc(path: string) -> string, allocator := context.allocator) -> []Texture_Set {
	context.allocator = allocator
	sets := make([dynamic]Texture_Set)
	index := make(map[string]int, len(images), context.temp_allocator)
	for path in images {
		named := role_from_name(path)
		folder := folder_of(path)
		role := named.role
		set := named.set
		if role == .None {
			role = .Color
			set = image_stem(path)
		}
		// sleeve_col and sleeves_normal are one set: a plural 's' is dropped
		// from the key (not a double one: glass stays glass).
		lower := strings.to_lower(set, context.temp_allocator)
		if len(lower) > 3 && strings.has_suffix(lower, "s") && !strings.has_suffix(lower, "ss") {
			lower = lower[:len(lower) - 1]
		}
		key := strings.concatenate({folder, "|", lower}, context.temp_allocator)
		at, found := index[key]
		if !found {
			at = len(sets)
			index[key] = at
			append(&sets, Texture_Set{name = strings.clone(set), folder = folder, files = make([dynamic]Set_File)})
		}
		append(&sets[at].files, Set_File{path = path, role = role, convention = named.convention})
	}
	out := make([dynamic]Texture_Set)
	for s in sets {
		color := false
		for f in s.files {
			color ||= f.role == .Color || f.role == .Color_Alpha
		}
		if color || len(s.files) >= 2 {
			append(&out, s)
		}
	}
	return out[:]
}

// How the engine an image comes from reads it, as its import settings say.
Image_Use :: struct {
	// A normal map, and one whose green channel is turned round (DirectX).
	normal, flip: bool,
	// A picture of its own, whatever its name ends in.
	sprite:       bool,
	// Numbers, not colours (sRGB is off).
	data:         bool,
}

// A material from one image: its colour, or what its settings or its name say
// it is. Only a normal map is known by its name alone, as a colour texture may
// well be called door_metal or speed_bump. One letter is no name: letter_n is a
// picture of an N.
from_image :: proc(path, source, name: string, use: Image_Use = {}) -> Material {
	named := role_from_name(path)
	role, convention := Role.Color, named.convention
	switch {
	case use.normal:
		role = .Normal
		if convention == .Unknown {
			convention = use.flip ? .DirectX : .OpenGL
		}
	case use.sprite:
	case named.role == .Normal && !ends_in_n(path), use.data && named.role != .None:
		role = named.role
	}
	files := make([dynamic]Set_File)
	append(&files, Set_File{path = path, role = role, convention = role == .Normal || role == .Bump ? convention : .Unknown})
	return from_set({name = name, files = files}, source)
}

@(private = "file")
ends_in_n :: proc(path: string) -> bool {
	tokens := tokens_of(image_stem(path))
	return len(tokens) > 0 && strings.equal_fold(tokens[len(tokens) - 1], "n")
}

// A material from a texture set. Two normal maps (Poly Haven's GL and DX)
// keep the OpenGL one.
from_set :: proc(set: Texture_Set, source: string) -> Material {
	m := MATERIAL_DEFAULT
	m.notes = make([dynamic]string)
	m.name = set.name
	m.source = source
	m.format = .Loose
	m.origin = "texture set"
	order := [?]Normal_Convention{.OpenGL, .Unknown, .DirectX}
	for want in order {
		for f in set.files {
			if (f.role == .Normal || f.role == .Bump) && f.convention == want {
				assign(&m, f.role, f.path, f.convention)
			}
		}
	}
	// Separate maps before packed ones, so a packed map only fills gaps.
	for pass in 0 ..< 2 {
		for f in set.files {
			if f.role == .Normal || f.role == .Bump {
				continue
			}
			if (pass == 0) == (f.role in PACKED_ROLES) {
				continue
			}
			assign(&m, f.role, f.path, f.convention)
		}
	}
	if has(m.metalness) {
		m.metalness_factor = 1
	}
	if has(m.opacity) {
		m.blend = .Mask
		append(&m.notes, "an opacity map: alpha test (choose translucent for glass and smoke)")
	}
	lower := strings.to_lower(set.name, context.temp_allocator)
	if strings.contains(lower, "decal") {
		m.hint = .Decal
	}
	finish(&m)
	return m
}
