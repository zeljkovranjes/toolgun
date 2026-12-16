package godotimport

import "core:fmt"
import "core:strings"

import gd "../../formats/godot"
import mat "../material"

// Godot's materials in the Material converter's shape: StandardMaterial3D
// and ORMMaterial3D (SpatialMaterial in 3.x) property by property, and a
// ShaderMaterial by its parameters' names. Colours Godot keeps in sRGB
// (albedo, emission) come out linear; normal maps are OpenGL's (Y up).

// Gives the file the converter reads for a texture value (an image file,
// or Godot's imported .ctex), "" when there is none.
Texture_Resolver :: struct {
	data:      rawptr,
	procedure: proc(data: rawptr, file: ^File, v: gd.Value) -> string,
}

@(private)
linear_color :: proc(c: [4]f32) -> [4]f32 {
	return {srgb_to_linear(c.r), srgb_to_linear(c.g), srgb_to_linear(c.b), c.a}
}

@(private)
CHANNELS := [5]mat.Channel{.R, .G, .B, .A, .Luma}

from_godot :: proc(r: Res, name: string, textures: Texture_Resolver) -> mat.Material {
	res := res_resource(r)
	props := res.props
	m := mat.MATERIAL_DEFAULT
	m.notes = make([dynamic]string)
	m.missing_links = make([dynamic]string)
	m.name = name
	m.source = r.file.path
	m.format = .Godot
	m.origin = res.type
	m.normal_convention = .OpenGL
	texture :: proc(textures: Texture_Resolver, r: Res, props: []gd.Prop, key: string, m: ^mat.Material) -> string {
		v, has := gd.get(props, key)
		if !has || v.kind == .Nil {
			return ""
		}
		file := textures.procedure(textures.data, r.file, v)
		if file == "" {
			m.missing_textures += 1
			append(&m.missing_links, strings.clone(key))
		}
		return file
	}
	switch res.type {
	case "ShaderMaterial":
		return from_shader(r, m, textures)
	case "StandardMaterial3D", "ORMMaterial3D", "SpatialMaterial", "Material":
	case:
		append(&m.notes, fmt.aprintf("%s is read as a plain material", res.type))
	}
	old := r.file.doc.major < 4
	m.color_factor = linear_color(gd.color_of(props, "albedo_color", {1, 1, 1, 1}))
	if f := texture(textures, r, props, "albedo_texture", &m); f != "" {
		m.color = mat.map_of(f)
	}
	m.metalness_factor = gd.f32_of(props, "metallic", 0)
	m.roughness_factor = gd.f32_of(props, "roughness", 1)
	if res.type == "ORMMaterial3D" {
		if f := texture(textures, r, props, "orm_texture", &m); f != "" {
			m.occlusion = mat.map_of(f, .R)
			m.roughness = mat.map_of(f, .G)
			m.metalness = mat.map_of(f, .B)
			// ORM samples the packed channels directly, not the default
			// StandardMaterial3D metallic value (zero).
			m.metalness_factor = 1
			m.roughness_factor = 1
		}
	} else {
		if f := texture(textures, r, props, "metallic_texture", &m); f != "" {
			m.metalness = mat.map_of(f, CHANNELS[clamp(gd.int_of(props, "metallic_texture_channel", 0), 0, 4)])
		}
		if f := texture(textures, r, props, "roughness_texture", &m); f != "" {
			m.roughness = mat.map_of(f, CHANNELS[clamp(gd.int_of(props, "roughness_texture_channel", 0), 0, 4)])
		}
		if gd.bool_of(props, "ao_enabled", false) {
			if f := texture(textures, r, props, "ao_texture", &m); f != "" {
				m.occlusion = mat.map_of(f, CHANNELS[clamp(gd.int_of(props, "ao_texture_channel", 0), 0, 4)])
			}
		}
	}
	if gd.bool_of(props, "normal_enabled", false) {
		if f := texture(textures, r, props, "normal_texture", &m); f != "" {
			m.normal = mat.map_of(f)
			m.normal_scale = gd.f32_of(props, "normal_scale", 1)
		}
	}
	if gd.bool_of(props, "emission_enabled", false) {
		e := linear_color(gd.color_of(props, "emission", {0, 0, 0, 1}))
		m.emissive_color = e.rgb
		m.emissive_strength = gd.f32_of(props, old ? "emission_energy" : "emission_energy_multiplier", 1)
		if f := texture(textures, r, props, "emission_texture", &m); f != "" {
			m.emissive = mat.map_of(f)
			if gd.int_of(props, "emission_operator", 0) == 0 && m.emissive_color == {0, 0, 0} {
				m.emissive_color = {1, 1, 1}
			}
		}
	}
	if gd.bool_of(props, old ? "depth_enabled" : "heightmap_enabled", false) {
		if f := texture(textures, r, props, old ? "depth_texture" : "heightmap_texture", &m); f != "" {
			m.height = mat.map_of(f)
		}
	}
	// Transparency.
	if old {
		if gd.bool_of(props, "params_use_alpha_scissor", false) {
			m.blend = .Mask
			m.alpha_cutoff = gd.f32_of(props, "params_alpha_scissor_threshold", 0.5)
		} else if gd.bool_of(props, "flags_transparent", false) {
			m.blend = .Translucent
		}
		m.double_sided = gd.int_of(props, "params_cull_mode", 0) == 2
		m.unlit = gd.bool_of(props, "flags_unshaded", false)
	} else {
		switch gd.int_of(props, "transparency", 0) {
		case 1, 4:
			m.blend = .Translucent
		case 2, 3:
			m.blend = .Mask
			m.alpha_cutoff = gd.f32_of(props, "alpha_scissor_threshold", 0.5)
		}
		m.double_sided = gd.int_of(props, "cull_mode", 0) == 2
		m.unlit = gd.int_of(props, "shading_mode", 1) == 0
	}
	if gd.int_of(props, old ? "params_blend_mode" : "blend_mode", 0) == 1 {
		m.blend = .Additive
	}
	if m.blend != .Opaque && mat.has(m.color) {
		m.opacity = mat.map_of(m.color.file, .A)
	}
	if m.unlit {
		m.hint = .Unlit
	}
	if m.blend == .Translucent && m.color_factor.a > 0 && m.color_factor.a < 1 && !mat.has(m.color) {
		append(&m.notes, "albedo alpha below 1: translucent")
	}
	scale := gd.vec3_of(props, "uv1_scale", {1, 1, 1})
	offset := gd.vec3_of(props, "uv1_offset", {})
	m.uv_scale = {scale.x, scale.y}
	m.uv_offset = {offset.x, offset.y}
	if gd.bool_of(props, "uv1_triplanar", false) {
		append(&m.notes, "triplanar mapping has no s&box equivalent: the mesh's own UVs are used")
	}
	if gd.bool_of(props, "vertex_color_use_as_albedo", false) {
		append(&m.notes, "vertex colours as albedo are left out")
	}
	if gd.bool_of(props, "refraction_enabled", false) {
		m.hint = .Glass
	}
	return m
}

// A ShaderMaterial: its shader is Godot's own language, so only parameters
// with the usual names are taken (an albedo texture and colour, a normal
// map, roughness and metallic).
@(private)
from_shader :: proc(r: Res, base: mat.Material, textures: Texture_Resolver) -> mat.Material {
	m := base
	m.origin = "ShaderMaterial"
	res := res_resource(r)
	took := 0
	metal_factor := false
	for p in res.props {
		if !strings.has_prefix(p.name, "shader_parameter/") && !strings.has_prefix(p.name, "shader_param/") {
			continue
		}
		key := strings.to_lower(p.name[strings.index_byte(p.name, '/') + 1:], context.temp_allocator)
		is_texture := p.value.kind == .Ext || p.value.kind == .Sub || p.value.kind == .Resource_Path
		is_number := p.value.kind == .Float || p.value.kind == .Int
		switch {
		case is_texture && (strings.contains(key, "normal")):
			if f := textures.procedure(textures.data, r.file, p.value); f != "" {
				m.normal = mat.map_of(f)
				took += 1
			}
		case is_texture && (strings.contains(key, "rough")):
			if f := textures.procedure(textures.data, r.file, p.value); f != "" {
				m.roughness = mat.map_of(f, .R)
				took += 1
			}
		case is_texture && (strings.contains(key, "metal")):
			if f := textures.procedure(textures.data, r.file, p.value); f != "" {
				m.metalness = mat.map_of(f, .R)
				took += 1
			}
		case is_texture && (strings.contains(key, "emission") || strings.contains(key, "emissive")):
			if f := textures.procedure(textures.data, r.file, p.value); f != "" {
				m.emissive = mat.map_of(f)
				m.emissive_color = {1, 1, 1}
				took += 1
			}
		case is_texture && !mat.has(m.color) && (strings.contains(key, "albedo") || strings.contains(key, "diffuse") || strings.contains(key, "color") || strings.contains(key, "main") || strings.contains(key, "base") || strings.contains(key, "texture")):
			if f := textures.procedure(textures.data, r.file, p.value); f != "" {
				m.color = mat.map_of(f)
				took += 1
			}
		case p.value.kind == .Math && p.value.type == "Color" && (strings.contains(key, "albedo") || strings.contains(key, "color") || strings.contains(key, "tint")):
			m.color_factor = linear_color(gd.color(p.value, {1, 1, 1, 1}))
			took += 1
		case is_number && strings.contains(key, "rough"):
			m.roughness_factor = f32(gd.as_f64(p.value))
			took += 1
		case is_number && strings.contains(key, "metal"):
			m.metalness_factor = f32(gd.as_f64(p.value))
			metal_factor = true
			took += 1
		}
	}
	if !metal_factor && mat.has(m.metalness) {
		m.metalness_factor = 1
	}
	shader := ""
	if v, has := gd.get(res.props, "shader"); has {
		shader = ext_path(r.file, v)
	}
	append(&m.notes, fmt.aprintf("a custom shader (%s): %d of its parameters taken by their names", shader != "" ? shader : "built in", took))
	return m
}
