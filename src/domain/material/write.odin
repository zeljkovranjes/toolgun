package material

import "core:fmt"
import "core:math"
import "core:strings"

// The textures an s&box material file names, as asset paths ("" for none).
Slot :: enum u8 {
	Color,
	Normal,
	Roughness,
	Metalness,
	Occlusion,
	Height,
	Emissive,
	Translucency,
	// Roughness, metalness and occlusion in one (a decal's).
	Rma,
}

SLOT_SUFFIXES := [Slot]string {
	.Color        = "color",
	.Normal       = "normal",
	.Roughness    = "rough",
	.Metalness    = "metal",
	.Occlusion    = "ao",
	.Height       = "height",
	.Emissive     = "selfillum",
	.Translucency = "trans",
	.Rma          = "rma",
}

SLOT_NAMES := [Slot]string {
	.Color        = "Color",
	.Normal       = "Normal",
	.Roughness    = "Roughness",
	.Metalness    = "Metalness",
	.Occlusion    = "Ambient occlusion",
	.Height       = "Height",
	.Emissive     = "Self illum",
	.Translucency = "Translucency",
	.Rma          = "Rough, metal, AO",
}

// Three decimals, as the material editor writes numbers.
@(private)
f3 :: proc(v: f32) -> string {
	return fmt.tprintf("%.3f", v)
}

// A colour as the editor writes one: "[r g b a]" with six decimals.
@(private)
vec4 :: proc(c: [4]f32) -> string {
	return fmt.tprintf("[%.6f %.6f %.6f %.6f]", c[0], c[1], c[2], c[3])
}

@(private)
line :: proc(b: ^strings.Builder, key, value: string) {
	fmt.sbprintf(b, "\t%s \"%s\"\n", key, value)
}

@(private)
feature :: proc(b: ^strings.Builder, key: string) {
	fmt.sbprintf(b, "\t%s 1\n", key)
}

@(private)
group :: proc(b: ^strings.Builder, name: string) {
	fmt.sbprintf(b, "\n\t//---- %s ----\n", name)
}

// The sRGB "[r g b 0]" constant a texture input takes in place of a file.
@(private)
constant :: proc(rgb: [3]f32) -> string {
	return vec4({linear_to_srgb(rgb.r), linear_to_srgb(rgb.g), linear_to_srgb(rgb.b), 0})
}

@(private)
grey :: proc(v: f32) -> string {
	c := clamp(v, 0, 1)
	return vec4({c, c, c, 0})
}

// What a written material holds besides its textures.
Resolved :: struct {
	target: Target,
	blend:  Blend,
	slots:  [Slot]string,
}

// The self-illumination tint (sRGB, at most 1) and brightness (stops) for an
// emission colour and strength: s&box multiplies the mask by the tint and
// 2^brightness.
emission_of :: proc(color: [3]f32, strength: f32) -> (tint: [3]f32, brightness: f32) {
	peak := max(color.r, color.g, color.b)
	if peak <= 0 || strength <= 0 {
		return {}, 0
	}
	linear := color / peak
	return {linear_to_srgb(linear.r), linear_to_srgb(linear.g), linear_to_srgb(linear.b)}, f32(math.log2(f64(peak * strength)))
}

// A material's self-illumination tint and brightness, textured: whether its
// emissive texture was written. Unity's gamma-space emission is baked against
// the colour, scaled down by its most (gamma_emission_scale), or is one
// colour without a texture.
material_emission :: proc(m: Material, textured: bool) -> (tint: [3]f32, brightness: f32) {
	if !m.emissive_gamma {
		return emission_of(m.emissive_color, m.emissive_strength)
	}
	if textured {
		scale := gamma_emission_scale(m)
		return emission_of({scale, scale, scale}, 1)
	}
	return emission_of(gamma_emission({linear_to_srgb(m.color_factor.r), linear_to_srgb(m.color_factor.g), linear_to_srgb(m.color_factor.b)}, m.emissive_color * m.emissive_strength), 1)
}

// The .vmat for a complex, simple, glass or unlit material, grouped and
// formatted as the s&box material editor saves one.
vmat_text :: proc(m: Material, r: Resolved, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, "// THIS FILE IS AUTO-GENERATED\n")
	fmt.sbprintf(&b, "// Converted by toolgun's Material converter from %s (%s).\n", m.name, m.origin)
	strings.write_string(&b, "\nLayer0\n{\n")
	s := r.slots
	color := s[.Color] != "" ? s[.Color] : constant(m.color_factor.rgb)
	normal := s[.Normal] != "" ? s[.Normal] : "[0.501961 0.501961 1.000000 0.000000]"
	rough := s[.Roughness] != "" ? s[.Roughness] : grey(m.roughness_factor)
	// The colour factor is the tint a texture is multiplied by (linear in the
	// shader, sRGB in the file); without a texture it is the colour itself.
	tint := [4]f32{1, 1, 1, 0}
	// Specular-glossiness has it in its made colour already.
	if s[.Color] != "" && !m.spec_gloss {
		f := m.color_factor.rgb
		tint = {linear_to_srgb(f.r), linear_to_srgb(f.g), linear_to_srgb(f.b), 0}
	}
	switch r.target {
	case .Glass:
		strings.write_string(&b, "\tshader \"shaders/glass.shader\"\n")
		group(&b, "Fog")
		line(&b, "g_bFogEnabled", "1")
		group(&b, "Glass")
		blur := has(m.roughness) ? 0 : clamp(m.roughness_factor, 0, 1)
		line(&b, "g_flBlurAmount", f3(blur))
		line(&b, "g_flRefractionStrength", f3(1 + clamp((m.ior - 1) * 0.01, 0, 0.1)))
		group(&b, "Material")
		glass_tint := m.color_factor.rgb
		if s[.Color] == "" {
			glass_tint = 1
		}
		line(&b, "g_flTintColor", vec4({linear_to_srgb(glass_tint.r), linear_to_srgb(glass_tint.g), linear_to_srgb(glass_tint.b), 0}))
		line(&b, "TextureAmbientOcclusion", s[.Occlusion] != "" ? s[.Occlusion] : "materials/default/default_ao.tga")
		line(&b, "TextureColor", color)
		line(&b, "TextureMetalness", s[.Metalness] != "" ? s[.Metalness] : grey(m.metalness_factor))
		line(&b, "TextureNormal", normal)
		line(&b, "TextureRoughness", rough)
		opacity := m.color_factor.a * (1 - clamp(m.transmission, 0, 1))
		line(&b, "TextureTranslucency", s[.Translucency] != "" ? s[.Translucency] : grey(opacity))
		strings.write_string(&b, "}\n")
		return strings.to_string(b)
	case .Unlit:
		strings.write_string(&b, "\tshader \"shaders/unlit.shader\"\n")
		switch r.blend {
		case .Opaque:
		case .Mask:
			group(&b, "Translucent")
			feature(&b, "F_ALPHA_TEST")
		case .Translucent, .Additive:
			group(&b, "Translucent")
			feature(&b, "F_TRANSLUCENT")
		}
		group(&b, "Color")
		line(&b, "g_vColorTint", vec4(tint))
		line(&b, "TextureColor", color)
		if r.blend != .Opaque {
			group(&b, "Translucent")
			if r.blend == .Mask {
				line(&b, "g_flAlphaTestReference", f3(m.alpha_cutoff))
			}
			if s[.Translucency] != "" {
				line(&b, "TextureTranslucency", s[.Translucency])
			}
		}
		strings.write_string(&b, "}\n")
		return strings.to_string(b)
	case .Auto, .Complex, .Simple, .Terrain, .Decal:
	}
	complex := r.target != .Simple
	strings.write_string(&b, complex ? "\tshader \"shaders/complex.shader\"\n" : "\tshader \"shaders/simple.shader\"\n")
	emits := complex && (s[.Emissive] != "" || max(m.emissive_color.r, m.emissive_color.g, m.emissive_color.b) > 0) && m.emissive_strength > 0
	if s[.Metalness] != "" || emits {
		group(&b, "PBR")
		if s[.Metalness] != "" {
			feature(&b, "F_METALNESS_TEXTURE")
		}
		if emits {
			feature(&b, "F_SELF_ILLUM")
		}
	}
	if !complex && s[.Occlusion] != "" {
		group(&b, "Ambient Occlusion")
		feature(&b, "F_AMBIENT_OCCLUSION_TEXTURE")
	}
	switch r.blend {
	case .Opaque:
	case .Mask:
		group(&b, "Translucent")
		feature(&b, "F_ALPHA_TEST")
	case .Translucent:
		group(&b, "Translucent")
		feature(&b, "F_TRANSLUCENT")
	case .Additive:
		group(&b, "Translucent")
		feature(&b, "F_TRANSLUCENT")
		feature(&b, "F_ADDITIVE_BLEND")
	}
	if m.double_sided {
		group(&b, "Rendering")
		feature(&b, "F_RENDER_BACKFACES")
	}
	if s[.Occlusion] != "" {
		group(&b, "Ambient Occlusion")
		line(&b, "TextureAmbientOcclusion", s[.Occlusion])
	}
	group(&b, "Color")
	line(&b, "g_flModelTintAmount", "1.000")
	line(&b, "g_vColorTint", vec4(tint))
	line(&b, "TextureColor", color)
	group(&b, "Fog")
	line(&b, "g_bFogEnabled", "1")
	group(&b, "Metalness")
	if s[.Metalness] != "" {
		line(&b, "TextureMetalness", s[.Metalness])
	} else {
		line(&b, "g_flMetalness", f3(clamp(m.metalness_factor, 0, 1)))
	}
	group(&b, "Normal")
	line(&b, "TextureNormal", normal)
	group(&b, "Roughness")
	line(&b, "g_flRoughnessScaleFactor", "1.000")
	line(&b, "TextureRoughness", rough)
	if emits {
		group(&b, "Self Illum")
		etint, brightness := material_emission(m, s[.Emissive] != "")
		line(&b, "g_flSelfIllumAlbedoFactor", "0.000")
		line(&b, "g_flSelfIllumBrightness", f3(brightness))
		line(&b, "g_flSelfIllumScale", "1.000")
		line(&b, "g_vSelfIllumTint", vec4({etint.r, etint.g, etint.b, 1}))
		line(&b, "TextureSelfIllumMask", s[.Emissive] != "" ? s[.Emissive] : "[1.000000 1.000000 1.000000 0.000000]")
	}
	group(&b, "Texture Coordinates")
	line(&b, "g_vTexCoordOffset", fmt.tprintf("[%.3f %.3f]", m.uv_offset.x, m.uv_offset.y))
	line(&b, "g_vTexCoordScale", fmt.tprintf("[%.3f %.3f]", m.uv_scale.x, m.uv_scale.y))
	line(&b, "g_vTexCoordScrollSpeed", "[0.000 0.000]")
	if r.blend != .Opaque {
		group(&b, "Translucent")
		if r.blend == .Mask {
			line(&b, "g_flAlphaTestReference", f3(clamp(m.alpha_cutoff, 0.01, 0.99)))
			line(&b, "g_flAntiAliasedEdgeStrength", "1.000")
		} else if m.color_factor.a < 1 && s[.Translucency] == "" {
			line(&b, "g_flOpacityScale", f3(m.color_factor.a))
		}
		if s[.Translucency] != "" {
			line(&b, "TextureTranslucency", s[.Translucency])
		}
	}
	strings.write_string(&b, "}\n")
	return strings.to_string(b)
}

@(private)
json_string :: proc(s: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_byte(&b, '"')
	for c in s {
		switch c {
		case '"':
			strings.write_string(&b, "\\\"")
		case '\\':
			strings.write_string(&b, "\\\\")
		case:
			strings.write_rune(&b, c)
		}
	}
	strings.write_byte(&b, '"')
	return strings.to_string(b)
}

// What one repeat of a terrain texture covers: 2 m, in inches.
TERRAIN_TILE_UNITS :: 2 / 0.0254

// A Terrain Material (.tmat) as the editor saves one: source images by
// asset path, the defaults for what the material does not have.
tmat_text :: proc(m: Material, r: Resolved, allocator := context.allocator) -> string {
	s := r.slots
	or_default :: proc(v, fallback: string) -> string {
		return v != "" ? v : fallback
	}
	// The terrain shader tiles a layer every 32 units times UVScale (it
	// divides by it): 1 repeats a pack's texture every 0.8 m, a pattern seen
	// from afar. A scan or photo texture covers about 2 m (s&box's own
	// terrain materials sit at 3 to 20), and the source's tiling divides it.
	// Repeated as it is every 2 m, a scan reads as a lattice from afar, so
	// NoTiling is on, as on s&box's own terrain materials: the shader turns
	// and moves each repeat at random. The repeats then meet at seams, and a
	// normal map that leans one way lights each turned repeat differently:
	// the colour map's patches and the normal map's lean and broad slopes
	// are evened out (flatten_patches, flatten_slopes), so neither shows. A
	// world-aligned bake (a grid) spans one tile and repeats as it is.
	tiling := m.uv_scale.x > 0 ? m.uv_scale.x : 1
	scale := TERRAIN_TILE_UNITS / 32 / tiling
	return fmt.aprintf(
		`{{
  "AlbedoImage": %s,
  "RoughnessImage": %s,
  "NormalImage": %s,
  "HeightImage": %s,
  "AOImage": %s,
  "UVScale": %s,
  "Metalness": %s,
  "NormalStrength": 1,
  "HeightBlendStrength": 1,
  "DisplacementScale": 0,
  "NoTiling": %s,
  "Surface": null,
  "__references": [],
  "__version": 0
}}
`,
		json_string(or_default(s[.Color], "materials/default/default_color.tga")),
		json_string(or_default(s[.Roughness], "materials/default/default_rough.tga")),
		json_string(or_default(s[.Normal], "materials/default/default_normal.tga")),
		json_string(or_default(s[.Height], "materials/default/default_ao.tga")),
		json_string(or_default(s[.Occlusion], "materials/default/default_ao.tga")),
		fmt.tprintf("%g", scale),
		fmt.tprintf("%g", clamp(has(m.metalness) ? 0 : m.metalness_factor, 0, 1)),
		m.world_aligned ? "false" : "true",
		allocator = allocator,
	)
}

// The Width and Height of every converted .decal. s&box multiplies a Decal
// component's Size by them, so a scene gives Size in world units over this.
DECAL_SIZE :: f32(64)

// A Decal Definition (.decal) as s&box's own decals are written: each
// texture an image-file texture made on compile.
decal_text :: proc(m: Material, r: Resolved, width, height: f32, allocator := context.allocator) -> string {
	s := r.slots
	texture :: proc(path: string, lossless: bool) -> string {
		if path == "" {
			return "null"
		}
		return fmt.tprintf(
			`{{
    "$compiler": "texture",
    "$source": "imagefile",
    "data": {{
      "Lossless": %s,
      "FilePath": %s,
      "MaxSize": 4096,
      "ConvertHeightToNormals": false,
      "NormalScale": 1,
      "Rotate": 0,
      "FlipVertical": false,
      "FlipHorizontal": false,
      "Cropping": {{
        "Left": 0,
        "Top": 0,
        "Right": 0,
        "Bottom": 0
      }},
      "Padding": {{
        "Left": 0,
        "Top": 0,
        "Right": 0,
        "Bottom": 0
      }},
      "InvertColor": false,
      "Tint": "1,1,1,1",
      "Blur": 0,
      "Sharpen": 0,
      "Brightness": 1,
      "Contrast": 1,
      "Saturation": 1,
      "Hue": 0,
      "Colorize": false,
      "TargetColor": "1,1,1,1",
      "CacheToDisk": true
    }},
    "compiled": null
  }}`,
			lossless ? "true" : "false",
			json_string(path),
		)
	}
	c := m.color_factor
	_, brightness := material_emission(m, s[.Emissive] != "")
	return fmt.aprintf(
		`{{
  "ColorTexture": %s,
  "NormalTexture": %s,
  "RoughMetalOcclusionTexture": %s,
  "EmissiveTexture": %s,
  "EmissionEnergy": %s,
  "HeightTexture": %s,
  "ParallaxStrength": 1,
  "CoverageAmount": 1,
  "Tint": "%s",
  "BlendMode": "Alpha",
  "ColorMix": 1,
  "Width": %s,
  "Height": %s,
  "FilterMode": "Anisotropic",
  "__references": [],
  "__version": 0
}}
`,
		texture(s[.Color], false),
		texture(s[.Normal], true),
		texture(s[.Rma], true),
		texture(s[.Emissive], false),
		fmt.tprintf("%g", s[.Emissive] != "" ? f32(math.pow(2, f64(brightness))) : 1),
		texture(s[.Height], true),
		fmt.tprintf("%g,%g,%g,%g", linear_to_srgb(c.r), linear_to_srgb(c.g), linear_to_srgb(c.b), c.a),
		fmt.tprintf("%g", width),
		fmt.tprintf("%g", height),
		allocator = allocator,
	)
}
