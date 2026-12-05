package material

import "core:path/filepath"
import "core:slice"
import "core:strings"

// What a texture holds, read from its file name or the property feeding it.
Role :: enum u8 {
	None,
	Color,
	// Colour with opacity in alpha (Substance's Unity AlbedoTransparency).
	Color_Alpha,
	Normal,
	Bump,
	Roughness,
	Glossiness,
	Smoothness,
	Metalness,
	Occlusion,
	Height,
	Emissive,
	Opacity,
	Specular,
	// Occlusion, roughness, metalness in R, G, B (glTF, Unreal's ORM, ARM).
	Orm,
	// Metalness, roughness, occlusion in R, G, B.
	Mra,
	// Roughness, metalness, occlusion in R, G, B.
	Rma,
	// glTF's metallicRoughness: roughness in G, metalness in B (R unused).
	Metal_Rough,
	// Metalness in R and smoothness in A (Unity's metallic map).
	Metal_Smooth,
	// HDRP's mask map: metalness R, occlusion G, detail mask B, smoothness A.
	Mask_Map,
}

ROLE_NAMES := [Role]string {
	.None         = "",
	.Color        = "colour",
	.Color_Alpha  = "colour and opacity",
	.Normal       = "normal",
	.Bump         = "bump",
	.Roughness    = "roughness",
	.Glossiness   = "glossiness",
	.Smoothness   = "smoothness",
	.Metalness    = "metalness",
	.Occlusion    = "occlusion",
	.Height       = "height",
	.Emissive     = "emission",
	.Opacity      = "opacity",
	.Specular     = "specular",
	.Orm          = "ORM",
	.Mra          = "MRA",
	.Rma          = "RMA",
	.Metal_Rough  = "glTF metal-rough",
	.Metal_Smooth = "metallic and smoothness",
	.Mask_Map     = "HDRP mask",
}

// File-name suffixes by role, as tokens (lower case, joined by '_' where a
// suffix is several tokens). Unreal's T_X_BC, Poly Haven's x_diff_2k and
// x_nor_gl_2k, ambientCG's X_2K_NormalGL, Megascans' x_2K_Albedo,
// Substance's X_BaseColor and X_OcclusionRoughnessMetallic, and the usual
// _albedo/_d/_n/_r/_m/_ao/_e.
@(private)
SUFFIXES := [Role][]string {
	.None         = {},
	.Color        = {"basecolor", "base_color", "albedo", "diffuse", "diff", "color", "colour", "col", "alb", "bc", "d", "dif", "base", "basemap", "maintex", "c"},
	.Color_Alpha  = {"albedotransparency", "albedo_transparency", "basecoloralpha", "basecolor_alpha", "bca"},
	.Normal       = {"normal", "normalmap", "normal_map", "nrm", "nor", "norm", "nm", "n", "normalgl", "normaldx", "nor_gl", "nor_dx", "normal_gl", "normal_dx", "normal_opengl", "normal_directx", "normalopengl", "normaldirectx", "nrml", "normals", "bumpmap"},
	.Bump         = {"bump", "bmp"},
	.Roughness    = {"roughness", "rough", "rgh", "r", "roughnessmap"},
	.Glossiness   = {"gloss", "glossiness", "glossy", "gls"},
	.Smoothness   = {"smoothness", "smooth"},
	.Metalness    = {"metallic", "metalness", "metal", "mtl", "met", "m", "metallicmap"},
	.Occlusion    = {"ao", "ambientocclusion", "ambient_occlusion", "occlusion", "occ", "mixed_ao", "aomap"},
	.Height       = {"height", "displacement", "disp", "h", "parallax", "heightmap", "depth"},
	.Emissive     = {"emissive", "emission", "emit", "glow", "illum", "selfillum", "self_illum", "e", "emissivemap", "luminosity"},
	.Opacity      = {"opacity", "alpha", "transparency", "transparent", "cutout", "opacitymask", "opacity_mask", "trans"},
	.Specular     = {"specular", "spec", "s", "spc", "specularlevel", "refl", "reflection"},
	.Orm          = {"orm", "arm", "occlusionroughnessmetallic", "occlusion_roughness_metallic", "aorm"},
	.Mra          = {"mra", "mrao", "metallicroughnessao", "metallic_roughness_ao", "mro"},
	.Rma          = {"rma", "rmao", "roughnessmetallicao", "roughness_metallic_ao"},
	.Metal_Rough  = {"metalroughness", "metal_roughness", "metallicroughness", "metallic_roughness"},
	.Metal_Smooth = {"metallicsmoothness", "metallic_smoothness", "metalsmooth"},
	.Mask_Map     = {"maskmap", "mask_map", "hdrpmask"},
}

// Tokens of a size or resolution, which say nothing about the role.
@(private)
is_size_token :: proc(t: string) -> bool {
	switch t {
	case "128", "256", "512", "1024", "2048", "4096", "8192", "16384", "lowres", "hires", "highres", "png", "jpg", "tga":
		return true
	}
	if len(t) >= 2 && t[len(t) - 1] == 'k' {
		for c in t[:len(t) - 1] {
			if c < '0' || c > '9' {
				return false
			}
		}
		return true
	}
	return false
}

// A file name's lower-case tokens, split at separators and camelCase
// boundaries (BaseColor is base and color); runs of capitals stay whole.
tokens_of :: proc(name: string, allocator := context.temp_allocator) -> []string {
	out := make([dynamic]string, 0, 8, allocator)
	b := strings.builder_make(context.temp_allocator)
	flush :: proc(out: ^[dynamic]string, b: ^strings.Builder, allocator := context.temp_allocator) {
		if strings.builder_len(b^) > 0 {
			append(out, strings.to_lower(strings.to_string(b^), allocator))
			strings.builder_reset(b)
		}
	}
	prev: u8
	for i in 0 ..< len(name) {
		c := name[i]
		alnum := c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9'
		if !alnum {
			flush(&out, &b, allocator)
			prev = c
			continue
		}
		upper := c >= 'A' && c <= 'Z'
		if upper && prev >= 'a' && prev <= 'z' {
			flush(&out, &b, allocator)
		}
		strings.write_byte(&b, c)
		prev = c
	}
	flush(&out, &b, allocator)
	return out[:]
}

// The image file's stem without every image extension (T_x_D.tga.png is T_x_D).
image_stem :: proc(path: string) -> string {
	s := filepath.base(path)
	for {
		ext := filepath.ext(s)
		if ext == "" || !is_image_extension(ext) {
			return s
		}
		s = s[:len(s) - len(ext)]
	}
}

IMAGE_EXTENSIONS := [?]string{".png", ".jpg", ".jpeg", ".tga", ".bmp", ".webp", ".psd", ".tif", ".tiff", ".dds", ".exr", ".hdr", ".ktx2", ".gif", ".qoi"}

is_image_extension :: proc(ext: string) -> bool {
	lower := strings.to_lower(ext, context.temp_allocator)
	return slice.contains(IMAGE_EXTENSIONS[:], lower)
}

is_image_file :: proc(path: string) -> bool {
	return is_image_extension(filepath.ext(path))
}

// What a file name says: the role its last tokens name, the set's name
// before them (in the file's own case), and the normal convention a suffix
// gives (nor_gl, NormalDX).
Named :: struct {
	role:       Role,
	set:        string,
	convention: Normal_Convention,
}

role_from_name :: proc(path: string) -> Named {
	stem := image_stem(path)
	tokens := tokens_of(stem)
	// The original-case pieces, for the set's name.
	kept := make([dynamic]string, 0, len(tokens), context.temp_allocator)
	for t in tokens {
		if !is_size_token(t) {
			append(&kept, t)
		}
	}
	result: Named
	if len(kept) == 0 {
		return result
	}
	// The longest suffix of 1 to 3 tokens that names a role, joined with '_'
	// and also run together (normal_gl and normalgl).
	best_tokens := 0
	for n := min(3, len(kept)); n >= 1; n -= 1 {
		tail := kept[len(kept) - n:]
		joined := strings.join(tail, "_", context.temp_allocator)
		packed := strings.join(tail, "", context.temp_allocator)
		for suffixes, role in SUFFIXES {
			for s in suffixes {
				if s != joined && s != packed {
					continue
				}
				// A one-letter suffix needs a name before it (T_Rock_N).
				if len(s) <= 2 && len(kept) - n < 1 {
					continue
				}
				if n > best_tokens {
					best_tokens = n
					result.role = role
				}
			}
		}
		if best_tokens > 0 {
			break
		}
	}
	if best_tokens == 0 {
		return {set = stem}
	}
	// Run together, so NormalDirectX (normal, direct, x) reads as DirectX.
	tail := strings.join(kept[len(kept) - best_tokens:], "", context.temp_allocator)
	switch {
	case strings.contains(tail, "gl") && !strings.contains(tail, "gloss"):
		result.convention = .OpenGL
	case strings.contains(tail, "dx") || strings.contains(tail, "directx"):
		result.convention = .DirectX
	}
	result.set = set_name(stem, len(kept) - best_tokens, tokens)
	return result
}

// The part of stem before its first `count` non-size tokens end, as written.
@(private)
set_name :: proc(stem: string, count: int, tokens: []string) -> string {
	if count <= 0 {
		return stem
	}
	// Walk the stem's own characters token by token.
	seen := 0
	i := 0
	prev: u8
	end := len(stem)
	in_token := false
	token_start := 0
	for i <= len(stem) {
		c: u8 = i < len(stem) ? stem[i] : 0
		alnum := c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9'
		boundary := !alnum || (c >= 'A' && c <= 'Z' && prev >= 'a' && prev <= 'z')
		if in_token && boundary {
			t := strings.to_lower(stem[token_start:i], context.temp_allocator)
			if !is_size_token(t) {
				seen += 1
				if seen == count {
					end = i
					break
				}
			}
			in_token = false
		}
		if alnum && !in_token {
			in_token = true
			token_start = i
		}
		prev = c
		i += 1
	}
	return strings.trim_right(stem[:end], "_-. ")
}

// What a material property or shader parameter feeds, by its name: FBX's
// DiffuseColor and Maya|TEX_normal_map, Unreal's BaseColor and ORM, 3ds Max's
// base_color_map. The most specific words win (emissive colour is emission,
// specular roughness is roughness).
role_from_property :: proc(name: string) -> Role {
	lower := strings.to_lower(name, context.temp_allocator)
	has :: proc(s: string, words: ..string) -> bool {
		for w in words {
			if strings.contains(s, w) {
				return true
			}
		}
		return false
	}
	tokens := tokens_of(name)
	token :: proc(tokens: []string, words: ..string) -> bool {
		for t in tokens {
			for w in words {
				if t == w {
					return true
				}
			}
		}
		return false
	}
	switch {
	case has(lower, "occlusionroughnessmetal", "occlusion_roughness_metal") || token(tokens, "orm", "arm", "aorm"):
		return .Orm
	case token(tokens, "mra", "mrao"):
		return .Mra
	case token(tokens, "rma", "rmao"):
		return .Rma
	case has(lower, "metallicrough", "metallic_rough", "metalrough", "metal_rough"):
		return .Metal_Rough
	case has(lower, "maskmap", "mask_map"):
		return .Mask_Map
	case has(lower, "metallicgloss", "metallicsmooth"):
		return .Metal_Smooth
	case has(lower, "normal"):
		return .Normal
	case has(lower, "bump"):
		return .Bump
	case has(lower, "emissi", "emit", "glow", "illum", "luminance", "incandescence"):
		return .Emissive
	case has(lower, "rough"):
		return .Roughness
	case has(lower, "gloss"):
		return .Glossiness
	case has(lower, "smooth"):
		return .Smoothness
	case has(lower, "metal"):
		return .Metalness
	case has(lower, "occlusion", "ambient") || token(tokens, "ao"):
		return .Occlusion
	case has(lower, "opacity", "transparen", "cutout", "alpha"):
		return .Opacity
	case has(lower, "height", "displace", "parallax"):
		return .Height
	case has(lower, "spec", "reflection"):
		return .Specular
	case has(lower, "basecolor", "base_color", "albedo", "diffuse", "color", "colour") || token(tokens, "base", "bc", "tex"):
		return .Color
	}
	return .None
}
