// Unreal Engine materials as exporters write them outside the engine:
// UModel's .mat text (`Diffuse=T_Rock_D` per line, as its MaterialExporter
// writes it) and the JSON FModel and CUE4Parse write for a material or
// material instance (its TextureParameterValues, ScalarParameterValues,
// VectorParameterValues, Parent and BasePropertyOverrides).
package unreal

import "core:encoding/json"
import "core:strings"

Texture_Parameter :: struct {
	// The parameter's name in the material (BaseColor, Normal, ORM, ...), or
	// UModel's slot (Diffuse, Normal, Specular, ...).
	name:    string,
	// The texture's object name without class or package (T_Rock_D).
	texture: string,
	// Its object path in the game (/Game/Props/Textures/T_Rock_D), "" when unknown.
	path:    string,
}

Material :: struct {
	name:        string,
	// Material, MaterialInstanceConstant, or "umodel" for a .mat text.
	class:       string,
	parent:      string,
	// The parent's package path (/Game/Materials/M_Base), "" when not given.
	parent_path: string,
	textures:    []Texture_Parameter,
	scalars:     map[string]f32,
	vectors:     map[string][4]f32,
	// Static switch parameters an instance sets.
	switches:    map[string]bool,
	// BLEND_Opaque, BLEND_Masked, BLEND_Translucent, BLEND_Additive, ...
	blend_mode:  string,
	two_sided:   bool,
	opacity_mask_clip: f32,
	// MD_Surface, MD_DeferredDecal, ...
	domain:      string,
	shading:     string,
}

// UModel's .mat: one `Slot=Texture` per line.
read_umodel :: proc(text: string, name: string, allocator := context.allocator) -> (m: Material, ok: bool) {
	context.allocator = allocator
	textures := make([dynamic]Texture_Parameter)
	m.scalars = make(map[string]f32)
	m.vectors = make(map[string][4]f32)
	m.name = strings.clone(name)
	m.class = "umodel"
	m.opacity_mask_clip = 0.3333
	lines := text
	for line in strings.split_lines_iterator(&lines) {
		l := strings.trim_space(line)
		eq := strings.index_byte(l, '=')
		if eq <= 0 {
			continue
		}
		key, value := strings.trim_space(l[:eq]), strings.trim_space(l[eq + 1:])
		if value == "" || strings.contains_any(key, " \t{}\"") {
			return {}, false
		}
		append(&textures, Texture_Parameter{name = strings.clone(key), texture = strings.clone(object_name(value)), path = strings.clone(value)})
	}
	m.textures = textures[:]
	return m, len(textures) > 0
}

// Every material and material instance in a FModel or CUE4Parse JSON export
// (an array of exports, or one export).
read_json :: proc(data: []byte, allocator := context.allocator) -> (materials: []Material, error: string) {
	context.allocator = allocator
	value, err := json.parse(data, json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
	if err != nil {
		return nil, "the JSON does not parse"
	}
	list := make([dynamic]Material)
	exports: json.Array
	#partial switch v in value {
	case json.Array:
		exports = v
	case json.Object:
		exports = make(json.Array, 1, context.temp_allocator)
		exports[0] = v
	}
	for e in exports {
		o, is_object := e.(json.Object)
		if !is_object {
			continue
		}
		type := text(o["Type"])
		if !strings.contains(type, "Material") || strings.contains(type, "Function") || strings.contains(type, "Parameter") {
			continue
		}
		m := Material {
			name              = strings.clone(text(o["Name"])),
			class             = strings.clone(type),
			scalars           = make(map[string]f32),
			vectors           = make(map[string][4]f32),
			opacity_mask_clip = 0.3333,
		}
		textures := make([dynamic]Texture_Parameter)
		properties := object(o["Properties"])
		if parent := object(properties["Parent"]); parent != nil {
			m.parent = strings.clone(object_name(text(parent["ObjectName"])))
			m.parent_path = strings.clone(object_path(text(parent["ObjectPath"])))
		}
		for p in array(properties["TextureParameterValues"]) {
			entry := object(p)
			info := object(entry["ParameterInfo"])
			texture := object(entry["ParameterValue"])
			name := text(info["Name"])
			if name == "" || texture == nil {
				continue
			}
			append(&textures, Texture_Parameter{name = strings.clone(name), texture = strings.clone(object_name(text(texture["ObjectName"]))), path = strings.clone(object_path(text(texture["ObjectPath"])))})
		}
		for p in array(properties["ScalarParameterValues"]) {
			entry := object(p)
			name := text(object(entry["ParameterInfo"])["Name"])
			if name != "" {
				m.scalars[strings.clone(name)] = number(entry["ParameterValue"], 0)
			}
		}
		for p in array(properties["VectorParameterValues"]) {
			entry := object(p)
			name := text(object(entry["ParameterInfo"])["Name"])
			v := object(entry["ParameterValue"])
			if name != "" && v != nil {
				m.vectors[strings.clone(name)] = {number(v["R"], 0), number(v["G"], 0), number(v["B"], 0), number(v["A"], 1)}
			}
		}
		m.switches = make(map[string]bool)
		for key in ([]string{"StaticParameters", "StaticParametersRuntime"}) {
			for p in array(object(properties[key])["StaticSwitchParameters"]) {
				entry := object(p)
				name := text(object(entry["ParameterInfo"])["Name"])
				if name != "" {
					m.switches[strings.clone(name)] = boolean(entry["Value"])
				}
			}
		}
		// A base material lists the textures its graph samples, without
		// parameter names: the names decide their roles.
		for key in ([]string{"CachedReferencedTextures", "ReferencedTextures"}) {
			for t in array(properties[key]) {
				texture := object(t)
				if texture == nil {
					continue
				}
				n := object_name(text(texture["ObjectName"]))
				if n != "" {
					append(&textures, Texture_Parameter{name = "", texture = strings.clone(n), path = strings.clone(object_path(text(texture["ObjectPath"])))})
				}
			}
		}
		read_overrides :: proc(m: ^Material, o: json.Object) {
			if b := text(o["BlendMode"]); b != "" {
				m.blend_mode = strings.clone(strings.trim_prefix(b, "EBlendMode::"))
			}
			if v, has := o["TwoSided"]; has {
				m.two_sided = boolean(v)
			}
			if v, has := o["OpacityMaskClipValue"]; has {
				m.opacity_mask_clip = number(v, 0.3333)
			}
			if s := text(o["ShadingModel"]); s != "" {
				m.shading = strings.clone(strings.trim_prefix(s, "EMaterialShadingModel::"))
			}
		}
		read_overrides(&m, properties)
		read_overrides(&m, object(properties["BasePropertyOverrides"]))
		if d := text(properties["MaterialDomain"]); d != "" {
			m.domain = strings.clone(strings.trim_prefix(d, "EMaterialDomain::"))
		}
		m.textures = textures[:]
		append(&list, m)
	}
	return list[:], ""
}

// Texture2D'/Game/A/T_Rock_D.T_Rock_D' or T_Rock_D.T_Rock_D to T_Rock_D.
object_name :: proc(s: string) -> string {
	n := s
	if q := strings.index_byte(n, '\''); q >= 0 {
		n = strings.trim_right(n[q + 1:], "'")
	}
	if slash := strings.last_index_any(n, "/\\"); slash >= 0 {
		n = n[slash + 1:]
	}
	if dot := strings.index_byte(n, '.'); dot >= 0 {
		n = n[:dot]
	}
	if colon := strings.index_byte(n, ':'); colon >= 0 {
		n = n[:colon]
	}
	return n
}

// /Game/A/T_Rock_D.0 to /Game/A/T_Rock_D.
object_path :: proc(s: string) -> string {
	p := s
	if dot := strings.last_index_byte(p, '.'); dot > strings.last_index_byte(p, '/') {
		p = p[:dot]
	}
	return p
}

@(private)
text :: proc(v: json.Value) -> string {
	s, _ := v.(json.String)
	return string(s)
}

@(private)
object :: proc(v: json.Value) -> json.Object {
	o, _ := v.(json.Object)
	return o
}

@(private)
array :: proc(v: json.Value) -> json.Array {
	a, _ := v.(json.Array)
	return a
}

@(private)
boolean :: proc(v: json.Value) -> bool {
	b, _ := v.(json.Boolean)
	return bool(b)
}

@(private)
number :: proc(v: json.Value, fallback: f32) -> f32 {
	#partial switch n in v {
	case json.Float:
		return f32(n)
	case json.Integer:
		return f32(n)
	}
	return fallback
}
