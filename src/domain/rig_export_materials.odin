// The materials a rig export writes: texture name matching and the .vmat
// text (Engine/Materials/MaterialAssets.cs, Core/TextureNames.cs), and the
// pixel work that prepares textures for each format (MaterialAssets.Formats.cs,
// MaterialAssets.SpecularGlossiness.cs). File work is the use case's.
package domain

import "core:c/libc"
import "base:runtime"
import "core:math"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:unicode"

import "../formats/kv3"
import "../formats/model"
import "../formats/vmdl"

// TextureNames.Tokens: lower-case tokens split at separators and camelCase
// boundaries, without the generic prefixes mi, m, t and tex.
rig_texture_tokens :: proc(name: string, allocator := context.temp_allocator) -> map[string]bool {
	tokens := make(map[string]bool, 8, allocator)
	current := strings.builder_make(context.temp_allocator)
	commit :: proc(tokens: ^map[string]bool, current: ^strings.Builder, allocator: runtime.Allocator) {
		if strings.builder_len(current^) == 0 {
			return
		}
		token := strings.to_lower(strings.to_string(current^), allocator)
		switch token {
		case "mi", "m", "t", "tex":
		case:
			tokens[token] = true
		}
		strings.builder_reset(current)
	}
	previous: rune
	for r, i in name {
		if !(unicode.is_letter(r) || unicode.is_digit(r)) {
			commit(&tokens, &current, allocator)
			previous = r
			continue
		}
		if unicode.is_upper(r) && strings.builder_len(current) > 0 && i > 0 && unicode.is_lower(previous) {
			commit(&tokens, &current, allocator)
		}
		strings.write_rune(&current, r)
		previous = r
	}
	commit(&tokens, &current, allocator)
	return tokens
}

@(private = "file")
stem :: proc(path: string) -> string {
	return filepath.stem(filepath.base(path))
}

// TextureNames.SingleColor: the one image that is not a normal, roughness,
// gloss, metal or occlusion map, when exactly one is.
rig_texture_single_color :: proc(candidates: []string) -> string {
	found := ""
	count := 0
	for c in candidates {
		plausible := true
		for token in rig_texture_tokens(stem(c)) {
			switch token {
			case "n", "nrm", "normal", "bump", "rough", "roughness", "gloss", "metal", "metallic", "metalness", "ao", "occlusion":
				plausible = false
			}
		}
		if plausible {
			count += 1
			if count == 1 {
				found = c
			} else {
				return ""
			}
		}
	}
	return count == 1 ? found : ""
}

// Tokens most of the texture set shares (the character's base name), which
// never decide a match alone.
rig_texture_ubiquitous :: proc(textures: []string, allocator := context.temp_allocator) -> map[string]bool {
	counts := make(map[string]int, 32, context.temp_allocator)
	for t in textures {
		for token in rig_texture_tokens(stem(t)) {
			counts[token] += 1
		}
	}
	out := make(map[string]bool, 8, allocator)
	for token, n in counts {
		if n >= 2 && n * 2 >= len(textures) {
			out[token] = true
		}
	}
	return out
}

// How bright an image's centre is, for picking among layer variants; -1
// when it cannot be read.
Rig_Center_Brightness :: proc(data: rawptr, path: string) -> f32

// MaterialAssets.BestTextureMatch: the candidate with a known suffix sharing
// the most distinctive tokens with the material; base-name-only overlap only
// when unambiguous, numbered layer variants decided by centre brightness.
rig_texture_best_match :: proc(material: string, candidates: []string, suffixes: []string, ubiquitous: map[string]bool, brightness: Rig_Center_Brightness, brightness_data: rawptr) -> string {
	material_tokens := rig_texture_tokens(material)
	Scored :: struct {
		path:  string,
		score: int,
	}
	scored := make([dynamic]Scored, 0, len(candidates), context.temp_allocator)
	for candidate in candidates {
		s := stem(candidate)
		no_digits := strings.trim_right(s, "0123456789")
		matched := false
		for suffix in suffixes {
			if has_suffix_fold(s, suffix) || has_suffix_fold(no_digits, suffix) {
				matched = true
				break
			}
		}
		if !matched {
			continue
		}
		shared, distinctive := 0, 0
		for token in rig_texture_tokens(s) {
			if token in material_tokens {
				shared += 1
				if !(token in ubiquitous) {
					distinctive += 1
				}
			}
		}
		append(&scored, Scored{candidate, distinctive * 10 + shared})
	}
	if len(scored) == 0 {
		return ""
	}
	best := -1
	for s in scored {
		best = max(best, s.score)
	}
	top := make([dynamic]string, 0, 4, context.temp_allocator)
	for s in scored {
		if s.score == best {
			append(&top, s.path)
		}
	}
	family :: proc(p: string) -> string {
		return strings.to_lower(strings.trim_right(stem(p), "0123456789"), context.temp_allocator)
	}
	variant_set := true
	for t in top {
		variant_set &&= family(t) == family(top[0])
	}
	if best == 0 || (best < 10 && !variant_set) {
		return ""
	}
	if variant_set && len(top) > 1 && brightness != nil {
		chosen := top[0]
		bright := brightness(brightness_data, top[0])
		for t in top[1:] {
			if b := brightness(brightness_data, t); b > bright {
				chosen, bright = t, b
			}
		}
		return chosen
	}
	return top[0]
}

@(private)
has_suffix_fold :: proc(s, suffix: string) -> bool {
	return len(s) >= len(suffix) && strings.equal_fold(s[len(s) - len(suffix):], suffix)
}

RIG_COLOR_SUFFIXES := [?]string{"_d", "_dm", "_dif", "_diff", "_diffuse", "diffuse", "_alb", "_albedo", "albedo", "_basecolor", "_base_color", "basecolor", "_bc", "_col", "_color", "_colour", "color", "_clr", "_base"}
RIG_STAND_IN_SUFFIXES := [?]string{"_s", "_spec", "_specular", "_m", "_metal", "_metallic", "_metalness", "_ao", "_occlusion", "_mask", "_e", "_emissive", "_emission", "_glow"}
RIG_NORMAL_SUFFIXES := [?]string{"_n", "_nrm", "_nm", "_nor", "_norm", "_normal", "normal", "_normalmap", "_bump"}
RIG_ROUGH_SUFFIXES := [?]string{"_r", "_rough", "_roughness", "roughness", "_g", "_gloss", "_glossiness"}
RIG_METAL_SUFFIXES := [?]string{"_m", "_metal", "_metallic", "_metalness", "metallic"}
RIG_OCCLUSION_SUFFIXES := [?]string{"_ao", "_occlusion", "_ambientocclusion"}
RIG_EMISSIVE_SUFFIXES := [?]string{"_e", "_emissive", "_emission", "_glow"}
RIG_OPACITY_SUFFIXES := [?]string{"_a", "_alpha", "_opacity", "_trans", "_transparency"}

// Whether a material's name says its geometry is cards or strands authored
// for alpha testing (lashes, hair, brows, fur, feathers, "masked").
rig_material_wants_alpha_test :: proc(name: string) -> bool {
	for token in rig_texture_tokens(name) {
		switch token {
		case "mask", "masked", "lash", "lashes", "eyelash", "eyelashes", "hair", "hairs", "brow", "brows", "eyebrow", "eyebrows", "fur", "feather", "feathers":
			return true
		}
	}
	return false
}

// The textures a .vmat uses, as paths relative to the project's Assets
// ("" for none), and its alpha modes.
Rig_Vmat :: struct {
	color, normal, rough, metal, occlusion, emissive, opacity: string,
	alpha_test, translucent:                                  bool,
	secondary_uv:                                             bool,
}

RIG_VMAT_HEADER :: "// Auto-generated by sbox-humanoid-rigger from the target model's material list."

@(private = "file")
r_text :: proc(b: ^strings.Builder, v: f32) {
	buffer: [64]byte
	// .NET's "R" for a float: the shortest digits that read back the same.
	strings.write_string(b, kv3.dotnet_number(buffer[:], f64(v), 32))
}

// Whether a flat colour (linear) is one exporters write when none was set,
// a light grey or white: such a slot stays white, to be given a material in
// ModelDoc.
material_blank :: proc(color: [3]f32) -> bool {
	low, high := min(color.r, color.g, color.b), max(color.r, color.g, color.b)
	return high - low < 0.02 && low > 0.48
}

// The .vmat text for a material (MaterialAssets.GenerateVmats' body).
rig_vmat_text :: proc(m: Rig_Source_Material, v: Rig_Vmat, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, RIG_VMAT_HEADER)
	strings.write_string(&b, "\n// Regenerated on conversion while this header stays - DELETE THE LINE ABOVE to make manual edits permanent.\nLayer0\n{\n")
	if m.unlit {
		strings.write_string(&b, "\tshader \"shaders/unlit.shader\"\n")
	} else if m.vertex_colors && v.color == "" {
		strings.write_string(&b, "\tshader \"shaders/vertex_color.shader\"\n")
	} else {
		strings.write_string(&b, "\tshader \"shaders/complex.shader\"\n")
		// The model compiler drops TEXCOORD1 unless the material requests
		// it. AO otherwise defaults to that stream, even for UV0 textures.
		if v.secondary_uv {
			strings.write_string(&b, "\tF_SECONDARY_UV 1\n")
			secondary := m.texture_uv[.Color] == 1 ? 0 : 1
			if m.texture_uv[.Occlusion] != secondary {
				strings.write_string(&b, "\tg_bUseSecondaryUvForAmbientOcclusion 0\n")
			}
			if v.emissive != "" && m.texture_uv[.Emission] == secondary {
				strings.write_string(&b, "\tg_bUseSecondaryUvForSelfIllum 1\n")
			}
		}
	}
	if v.alpha_test {
		strings.write_string(&b, "\tF_ALPHA_TEST 1\n\tg_flAlphaTestReference \"")
		// "0.###": up to three decimals, no trailing zeros.
		buffer: [32]byte
		text := strconv.write_float(buffer[:], math.round(f64(m.alpha_cutoff) * 1000) / 1000, 'f', 3, 64, {})
		text = strings.trim_right(text, "0")
		text = strings.trim_right(text, ".")
		if text == "" || text == "-" {
			text = "0"
		}
		strings.write_string(&b, text)
		strings.write_string(&b, "\"\n")
	}
	if v.translucent {
		strings.write_string(&b, "\tF_TRANSLUCENT 1\n")
	}
	if m.opacity_factor != 1 {
		strings.write_string(&b, "\tg_flOpacityScale \"")
		r_text(&b, m.opacity_factor)
		strings.write_string(&b, "\"\n")
	}
	if m.double_sided {
		strings.write_string(&b, "\tF_RENDER_BACKFACES 1\n")
	}
	// The colour is linear, and gamma encoded in the file. Without a texture
	// it takes its place: tinting the default one, a grey, is too dark.
	color, colored := m.color_factor.?
	if v.color != "" || !colored {
		strings.write_string(&b, "\tTextureColor \"")
		strings.write_string(&b, v.color != "" ? v.color : "materials/default/default_color.tga")
		strings.write_string(&b, "\"\n")
	}
	if colored && (v.color == "" || m.authored_pbr) {
		strings.write_string(&b, v.color == "" ? "\tTextureColor \"[" : "\tg_vColorTint \"[")
		for c in color {
			r_text(&b, vmdl.linear_to_srgb(c))
			strings.write_byte(&b, ' ')
		}
		strings.write_string(&b, "1]\"\n")
	}
	if v.opacity != "" {
		strings.write_string(&b, "\tTextureTranslucency \"")
		strings.write_string(&b, v.opacity)
		strings.write_string(&b, "\"\n")
	}
	strings.write_string(&b, "\tTextureNormal \"")
	strings.write_string(&b, v.normal != "" ? v.normal : "materials/default/default_normal.tga")
	strings.write_string(&b, "\"\n\tTextureRoughness \"")
	strings.write_string(&b, v.rough != "" ? v.rough : "materials/default/default_rough.tga")
	strings.write_string(&b, "\"\n")
	if v.metal != "" {
		strings.write_string(&b, "\tF_METALNESS_TEXTURE 1\n\tTextureMetalness \"")
		strings.write_string(&b, v.metal)
		strings.write_string(&b, "\"\n")
	}
	if v.occlusion != "" {
		strings.write_string(&b, "\tTextureAmbientOcclusion \"")
		strings.write_string(&b, v.occlusion)
		strings.write_string(&b, "\"\n")
	}
	if v.emissive != "" {
		strings.write_string(&b, "\tF_SELF_ILLUM 1\n\tTextureSelfIllumMask \"")
		strings.write_string(&b, v.emissive)
		strings.write_string(&b, "\"\n")
		if m.authored_pbr || m.authored_emission {
			strings.write_string(&b, "\tg_flSelfIllumAlbedoFactor 0\n\tg_flSelfIllumBrightness ")
			r_text(&b, m.emissive_strength)
			strings.write_string(&b, "\n\tg_vSelfIllumTint \"[")
			r_text(&b, m.emissive_factor.x)
			strings.write_byte(&b, ' ')
			r_text(&b, m.emissive_factor.y)
			strings.write_byte(&b, ' ')
			r_text(&b, m.emissive_factor.z)
			strings.write_string(&b, " 1]\"\n")
		}
	}
	strings.write_string(&b, "}\n")
	return strings.to_string(b)
}

// The .vmat file name of material index (material_<i>_<safe name>.vmat).
rig_vmat_name :: proc(index: int, name: string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, "material_")
	buffer: [24]byte
	strings.write_string(&b, itoa(buffer[:], index))
	strings.write_byte(&b, '_')
	safe := 0
	for r in name {
		if is_letter_or_digit(r) || r == '_' {
			strings.write_rune(&b, r)
		} else {
			strings.write_byte(&b, '_')
		}
		safe += 1
	}
	if safe == 0 {
		strings.write_string(&b, "material")
	}
	strings.write_string(&b, ".vmat")
	return strings.to_string(b)
}

// ---- pixel work ---------------------------------------------------------------------

// The image's pixel at x, y of a width x height grid (nearest), or fallback.
@(private = "file")
sample :: proc(img: model.Image, x, y, width, height: int, fallback: [4]u8) -> [4]u8 {
	if img.pixels == nil {
		return fallback
	}
	sx := min(img.width - 1, x * img.width / width)
	sy := min(img.height - 1, y * img.height / height)
	i := (sy * img.width + sx) * 4
	return {img.pixels[i], img.pixels[i + 1], img.pixels[i + 2], img.pixels[i + 3]}
}

@(private = "file")
channel :: proc(v: f32) -> u8 {
	return u8(clamp(int(math.round(v)), 0, 255))
}

@(private = "file")
new_image :: proc(width, height: int, allocator := context.allocator) -> model.Image {
	return {width = width, height = height, pixels = make([]u8, width * height * 4, allocator)}
}

// Spec-gloss baked to metal-rough (MaterialAssets.ConvertSpecularGlossiness):
// the base colour with opacity in alpha and a packed map, metalness in blue
// and roughness in green.
rig_spec_gloss_bake :: proc(source: Rig_Spec_Gloss_Material, diffuse, specular: model.Image, allocator := context.allocator) -> (color, packed: model.Image) {
	width := max(diffuse.pixels != nil ? diffuse.width : 1, specular.pixels != nil ? specular.width : 1)
	height := max(diffuse.pixels != nil ? diffuse.height : 1, specular.pixels != nil ? specular.height : 1)
	color = new_image(width, height, allocator)
	packed = new_image(width, height, allocator)
	linear :: proc(c: u8) -> f32 {
		v := f32(c) / 255
		return v <= .04045 ? v / 12.92 : libc.pow((v + .055) / 1.055, 2.4)
	}
	srgb :: proc(v: f32) -> u8 {
		return channel((v <= .0031308 ? v * 12.92 : 1.055 * libc.pow(v, 1 / 2.4) - .055) * 255)
	}
	sample_linear :: proc(img: model.Image, x, y, width, height: int) -> [4]f32 {
		if img.pixels == nil {
			return 1
		}
		c := sample(img, x, y, width, height, 255)
		return {linear(c.r), linear(c.g), linear(c.b), f32(c.a) / 255}
	}
	for y in 0 ..< height {
		for x in 0 ..< width {
			rgb, opacity, metallic, roughness := model.spec_gloss_evaluate(source, sample_linear(diffuse, x, y, width, height), sample_linear(specular, x, y, width, height))
			i := (y * width + x) * 4
			color.pixels[i], color.pixels[i + 1], color.pixels[i + 2], color.pixels[i + 3] = srgb(rgb.x), srgb(rgb.y), srgb(rgb.z), channel(opacity * 255)
			packed.pixels[i], packed.pixels[i + 1], packed.pixels[i + 2], packed.pixels[i + 3] = 255, channel(roughness * 255), channel(metallic * 255), 255
		}
	}
	return
}

// A packed metal-rough image split into grey roughness (green times factor)
// and metalness (blue times factor) maps; a missing image is white.
rig_split_metal_rough :: proc(packed: model.Image, roughness_factor, metallic_factor: f32, allocator := context.allocator) -> (roughness, metalness: model.Image) {
	w := packed.pixels != nil ? packed.width : 1
	h := packed.pixels != nil ? packed.height : 1
	roughness = new_image(w, h, allocator)
	metalness = new_image(w, h, allocator)
	for i in 0 ..< w * h {
		g, b: f32 = 255, 255
		if packed.pixels != nil {
			g, b = f32(packed.pixels[i * 4 + 1]), f32(packed.pixels[i * 4 + 2])
		}
		r := channel(g * roughness_factor)
		m := channel(b * metallic_factor)
		roughness.pixels[i * 4], roughness.pixels[i * 4 + 1], roughness.pixels[i * 4 + 2], roughness.pixels[i * 4 + 3] = r, r, r, 255
		metalness.pixels[i * 4], metalness.pixels[i * 4 + 1], metalness.pixels[i * 4 + 2], metalness.pixels[i * 4 + 3] = m, m, m, 255
	}
	return
}

// Grey roughness and metalness maps packed for glTF: roughness in green,
// metalness in blue.
rig_pack_metal_rough :: proc(rough, metal: model.Image, allocator := context.allocator) -> model.Image {
	w := max(rough.pixels != nil ? rough.width : 1, metal.pixels != nil ? metal.width : 1)
	h := max(rough.pixels != nil ? rough.height : 1, metal.pixels != nil ? metal.height : 1)
	out := new_image(w, h, allocator)
	for y in 0 ..< h {
		for x in 0 ..< w {
			i := (y * w + x) * 4
			out.pixels[i], out.pixels[i + 1], out.pixels[i + 2], out.pixels[i + 3] = 255, sample(rough, x, y, w, h, 255).r, sample(metal, x, y, w, h, {0, 0, 0, 255}).r, 255
		}
	}
	return out
}

// A normal map's strength baked in.
rig_scale_normal_map :: proc(normal: model.Image, strength: f32, allocator := context.allocator) -> model.Image {
	out := new_image(normal.width, normal.height, allocator)
	for i in 0 ..< normal.width * normal.height {
		p := normal.pixels[i * 4:]
		n := [3]f32{(f32(p[0]) / 255 * 2 - 1) * strength, (f32(p[1]) / 255 * 2 - 1) * strength, f32(p[2]) / 255 * 2 - 1}
		n = rig_length_sq(n) > 1e-12 ? rig_normalize(n) : {0, 0, 1}
		out.pixels[i * 4], out.pixels[i * 4 + 1], out.pixels[i * 4 + 2], out.pixels[i * 4 + 3] = channel((n.x * .5 + .5) * 255), channel((n.y * .5 + .5) * 255), channel((n.z * .5 + .5) * 255), p[3]
	}
	return out
}

// glTF occlusion (red only) as a grey map with its strength baked in.
rig_occlusion_map :: proc(occlusion: model.Image, strength: f32, allocator := context.allocator) -> model.Image {
	out := new_image(occlusion.width, occlusion.height, allocator)
	for i in 0 ..< occlusion.width * occlusion.height {
		v := channel(255 + strength * (f32(occlusion.pixels[i * 4]) - 255))
		out.pixels[i * 4], out.pixels[i * 4 + 1], out.pixels[i * 4 + 2], out.pixels[i * 4 + 3] = v, v, v, 255
	}
	return out
}

// Colour with opacity folded into alpha, for glTF: a packed alpha keeps the
// colour image's own, a separate mask multiplies it by its red.
rig_color_with_opacity :: proc(color, opacity: model.Image, packed_alpha: bool, allocator := context.allocator) -> model.Image {
	w := max(color.pixels != nil ? color.width : 1, opacity.width)
	h := max(color.pixels != nil ? color.height : 1, opacity.height)
	out := new_image(w, h, allocator)
	for y in 0 ..< h {
		for x in 0 ..< w {
			c := sample(color, x, y, w, h, 255)
			a := sample(opacity, x, y, w, h, 255)
			i := (y * w + x) * 4
			out.pixels[i], out.pixels[i + 1], out.pixels[i + 2] = c.r, c.g, c.b
			out.pixels[i + 3] = packed_alpha ? a.a : channel(f32(c.a) * f32(a.r) / 255)
		}
	}
	return out
}

// An image's alpha as a grey image; ok false when every pixel is opaque.
rig_alpha_mask :: proc(img: model.Image, allocator := context.allocator) -> (mask: model.Image, ok: bool) {
	opaque := true
	for i := 3; i < len(img.pixels); i += 4 {
		if img.pixels[i] < 255 {
			opaque = false
			break
		}
	}
	if opaque || img.width == 0 || img.height == 0 {
		return {}, false
	}
	mask = new_image(img.width, img.height, allocator)
	for i in 0 ..< img.width * img.height {
		a := img.pixels[i * 4 + 3]
		mask.pixels[i * 4], mask.pixels[i * 4 + 1], mask.pixels[i * 4 + 2], mask.pixels[i * 4 + 3] = a, a, a, 255
	}
	return mask, true
}

// MaterialAssets.CenterBrightness: the mean luminance (times alpha) of the
// image's central half, sampled on a 32 x 32 grid.
rig_center_brightness :: proc(img: model.Image) -> f32 {
	if img.width == 0 || img.height == 0 {
		return -1
	}
	sum: f32
	samples := 0
	step_x := max(1, img.width / 32)
	step_y := max(1, img.height / 32)
	for y := img.height / 4; y < img.height * 3 / 4; y += step_y {
		for x := img.width / 4; x < img.width * 3 / 4; x += step_x {
			p := img.pixels[(y * img.width + x) * 4:]
			sum += (0.299 * f32(p[0]) + 0.587 * f32(p[1]) + 0.114 * f32(p[2])) * (f32(p[3]) / 255) / 255
			samples += 1
		}
	}
	return samples > 0 ? sum / f32(samples) : -1
}

// A single white pixel, the emission mask of a material glowing all over.
rig_white_pixel :: proc(allocator := context.allocator) -> model.Image {
	img := new_image(1, 1, allocator)
	for &p in img.pixels {
		p = 255
	}
	return img
}
