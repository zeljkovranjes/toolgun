package gltf

import "core:encoding/json"
import "core:strings"

// A texture a glTF material samples: the image file (a URI beside the
// model, unescaped) or the embedded image's index, the UV set and its
// KHR_texture_transform.
Texture_Info :: struct {
	present:  bool,
	uri:      string,
	// Into Material_File.images when the image is embedded, else -1.
	embedded: int,
	tex_coord: int,
	offset:   [2]f32,
	scale:    [2]f32,
	rotation: f32,
	// normalTexture.scale, occlusionTexture.strength.
	amount:   f32,
}

// One material with every PBR input glTF 2.0 and its common extensions give.
Material_Info :: struct {
	name:                 string,
	base_color:           [4]f32,
	base_color_texture:   Texture_Info,
	metallic:             f32,
	roughness:            f32,
	metallic_roughness:   Texture_Info,
	normal:               Texture_Info,
	occlusion:            Texture_Info,
	emissive:             [3]f32,
	emissive_texture:     Texture_Info,
	// KHR_materials_emissive_strength.
	emissive_strength:    f32,
	// OPAQUE, MASK or BLEND.
	alpha_mode:           string,
	alpha_cutoff:         f32,
	double_sided:         bool,
	unlit:                bool,
	// KHR_materials_transmission, _volume and _ior.
	transmission:         f32,
	transmission_texture: Texture_Info,
	ior:                  f32,
	attenuation_color:    [3]f32,
	thickness:            f32,
	// KHR_materials_clearcoat.
	clearcoat:            f32,
	clearcoat_roughness:  f32,
	// KHR_materials_specular.
	specular:             f32,
	specular_color:       [3]f32,
	// KHR_materials_pbrSpecularGlossiness, when the material uses it.
	spec_gloss:           bool,
	diffuse:              [4]f32,
	diffuse_texture:      Texture_Info,
	specular_factor:      [3]f32,
	glossiness:           f32,
	spec_gloss_texture:   Texture_Info,
}

Embedded_Image :: struct {
	// gltf_image_N.png (or .jpg, .webp), unique in the file.
	name: string,
	data: []byte,
}

Material_File :: struct {
	materials: []Material_Info,
	images:    []Embedded_Image,
	// Each mesh's material per primitive, for model remaps.
	used:      []bool,
}

// Every material of a glTF or GLB with its textures, without reading meshes.
read_materials :: proc(data: []byte, loader: Loader, allocator := context.allocator) -> (f: Material_File, error: string) {
	context.allocator = allocator
	d: Document
	if error = load_document(&d, data, loader); error != "" {
		return
	}
	images := make([dynamic]Embedded_Image)
	image_of := make(map[int]int, 8, context.temp_allocator)
	list := array_of(d.root, "materials")
	out := make([]Material_Info, len(list))
	f32_of :: proc(v: json.Value, key: string, fallback: f32) -> f32 {
		return f32(number_of(v, key, f64(fallback)))
	}
	color :: proc(v: json.Value, key: string, fallback: [4]f32, n: int) -> [4]f32 {
		a := array_of(v, key)
		c := fallback
		for i in 0 ..< min(len(a), n) {
			c[i] = f32(number(a[i]))
		}
		return c
	}
	info :: proc(d: ^Document, images: ^[dynamic]Embedded_Image, image_of: ^map[int]int, v: json.Value, amount_key: string) -> Texture_Info {
		t := Texture_Info {
			embedded = -1,
			scale    = {1, 1},
			amount   = 1,
		}
		if _, ok := v.(json.Object); !ok {
			return t
		}
		textures := array_of(d.root, "textures")
		index := int(number_of(v, "index", -1))
		if index < 0 || index >= len(textures) {
			return t
		}
		texture := textures[index]
		source := int(number_of(texture, "source", -1))
		for ext in ([]string{"EXT_texture_webp", "KHR_texture_basisu", "MSFT_texture_dds"}) {
			if e := object_of(object_of(texture, "extensions"), ext); e != nil {
				if s := int(number_of(e, "source", -1)); s >= 0 && (source < 0 || ext == "EXT_texture_webp") {
					source = s
				}
			}
		}
		list := array_of(d.root, "images")
		if source < 0 || source >= len(list) {
			return t
		}
		t.present = true
		image := list[source]
		uri := string_of(image, "uri")
		if uri != "" && !strings.has_prefix(uri, "data:") {
			t.uri = strings.clone(unescape_uri(uri))
		} else if at, seen := image_of[source]; seen {
			t.embedded = at
		} else {
			bytes: []byte
			mime := string_of(image, "mimeType")
			if uri != "" {
				bytes = data_uri(uri)
				if end := strings.index_byte(uri, ';'); mime == "" && end > 5 {
					mime = uri[5:end]
				}
			} else if view, has := object_get(image, "bufferView"); has {
				vi := int(number(view))
				if vi >= 0 && vi < len(d.views) {
					bv := d.views[vi]
					buffer := int(number_of(bv, "buffer", 0))
					start := int(number_of(bv, "byteOffset", 0))
					length := int(number_of(bv, "byteLength", 0))
					if buffer < len(d.buffers) && start + length <= len(d.buffers[buffer]) {
						bytes = d.buffers[buffer][start:][:length]
					}
				}
			}
			extension := ".png"
			switch mime {
			case "image/jpeg":
				extension = ".jpg"
			case "image/webp":
				extension = ".webp"
			case "image/ktx2":
				extension = ".ktx2"
			}
			label := string_of(image, "name")
			name := strings.concatenate({"gltf_image_", int_text(source), extension})
			if label != "" {
				name = strings.concatenate({sanitize(label), "_", int_text(source), extension})
			}
			image_of[source] = len(images)
			t.embedded = len(images)
			append(images, Embedded_Image{name = name, data = bytes})
		}
		t.tex_coord = int(number_of(v, "texCoord", 0))
		transform := object_of(object_of(v, "extensions"), "KHR_texture_transform")
		if transform != nil {
			if o := array_of(transform, "offset"); len(o) >= 2 {
				t.offset = {f32(number(o[0])), f32(number(o[1]))}
			}
			if s := array_of(transform, "scale"); len(s) >= 2 {
				t.scale = {f32(number(s[0])), f32(number(s[1]))}
			}
			t.rotation = f32(number_of(transform, "rotation", 0))
			if c, has := object_get(transform, "texCoord"); has {
				t.tex_coord = int(number(c))
			}
		}
		if amount_key != "" {
			t.amount = f32(number_of(v, amount_key, 1))
		}
		return t
	}
	for m, i in list {
		r := &out[i]
		r.name = strings.clone(string_of(m, "name"))
		if r.name == "" {
			r.name = strings.concatenate({"material_", int_text(i)})
		}
		pbr := object_of(m, "pbrMetallicRoughness")
		extensions := object_of(m, "extensions")
		r.base_color = color(pbr, "baseColorFactor", {1, 1, 1, 1}, 4)
		r.base_color_texture = info(&d, &images, &image_of, object_of(pbr, "baseColorTexture"), "")
		r.metallic = f32_of(pbr, "metallicFactor", 1)
		r.roughness = f32_of(pbr, "roughnessFactor", 1)
		r.metallic_roughness = info(&d, &images, &image_of, object_of(pbr, "metallicRoughnessTexture"), "")
		r.normal = info(&d, &images, &image_of, object_of(m, "normalTexture"), "scale")
		r.occlusion = info(&d, &images, &image_of, object_of(m, "occlusionTexture"), "strength")
		r.emissive = color(m, "emissiveFactor", {}, 3).xyz
		r.emissive_texture = info(&d, &images, &image_of, object_of(m, "emissiveTexture"), "")
		r.emissive_strength = f32_of(object_of(extensions, "KHR_materials_emissive_strength"), "emissiveStrength", 1)
		r.alpha_mode = strings.clone(string_of(m, "alphaMode"))
		if r.alpha_mode == "" {
			r.alpha_mode = "OPAQUE"
		}
		r.alpha_cutoff = f32_of(m, "alphaCutoff", 0.5)
		r.double_sided = bool_of(m, "doubleSided")
		r.unlit = object_of(extensions, "KHR_materials_unlit") != nil
		transmission := object_of(extensions, "KHR_materials_transmission")
		r.transmission = f32_of(transmission, "transmissionFactor", 0)
		r.transmission_texture = info(&d, &images, &image_of, object_of(transmission, "transmissionTexture"), "")
		r.ior = f32_of(object_of(extensions, "KHR_materials_ior"), "ior", 1.5)
		volume := object_of(extensions, "KHR_materials_volume")
		r.attenuation_color = color(volume, "attenuationColor", {1, 1, 1, 1}, 3).xyz
		r.thickness = f32_of(volume, "thicknessFactor", 0)
		clearcoat := object_of(extensions, "KHR_materials_clearcoat")
		r.clearcoat = f32_of(clearcoat, "clearcoatFactor", 0)
		r.clearcoat_roughness = f32_of(clearcoat, "clearcoatRoughnessFactor", 0)
		specular := object_of(extensions, "KHR_materials_specular")
		r.specular = f32_of(specular, "specularFactor", 1)
		r.specular_color = color(specular, "specularColorFactor", {1, 1, 1, 1}, 3).xyz
		if sg := object_of(extensions, "KHR_materials_pbrSpecularGlossiness"); sg != nil {
			r.spec_gloss = true
			r.diffuse = color(sg, "diffuseFactor", {1, 1, 1, 1}, 4)
			r.diffuse_texture = info(&d, &images, &image_of, object_of(sg, "diffuseTexture"), "")
			r.specular_factor = color(sg, "specularFactor", {1, 1, 1, 1}, 3).xyz
			r.glossiness = f32_of(sg, "glossinessFactor", 1)
			r.spec_gloss_texture = info(&d, &images, &image_of, object_of(sg, "specularGlossinessTexture"), "")
		}
	}
	used := make([]bool, len(list))
	for mesh in array_of(d.root, "meshes") {
		for p in array_of(mesh, "primitives") {
			if k := int(number_of(p, "material", -1)); k >= 0 && k < len(used) {
				used[k] = true
			}
		}
	}
	return {materials = out, images = images[:], used = used}, ""
}

// A URI's %20 and the like as the characters they stand for.
unescape_uri :: proc(s: string) -> string {
	if !strings.contains_rune(s, '%') {
		return s
	}
	out := make([dynamic]byte, 0, len(s), context.temp_allocator)
	hex :: proc(c: byte) -> int {
		switch c {
		case '0' ..= '9':
			return int(c - '0')
		case 'a' ..= 'f':
			return int(c - 'a' + 10)
		case 'A' ..= 'F':
			return int(c - 'A' + 10)
		}
		return -1
	}
	for i := 0; i < len(s); i += 1 {
		if s[i] == '%' && i + 2 < len(s) && hex(s[i + 1]) >= 0 && hex(s[i + 2]) >= 0 {
			append(&out, byte(hex(s[i + 1]) * 16 + hex(s[i + 2])))
			i += 2
		} else {
			append(&out, s[i])
		}
	}
	return string(out[:])
}

@(private = "file")
sanitize :: proc(s: string) -> string {
	b := strings.builder_make()
	for r in s {
		switch r {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '_', '-':
			strings.write_rune(&b, r)
		case:
			strings.write_byte(&b, '_')
		}
	}
	name := strings.to_string(b)
	if dot := strings.last_index_byte(name, '.'); dot > 0 {
		return name[:dot]
	}
	return name
}
