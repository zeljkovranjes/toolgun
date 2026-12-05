// The Material converter's rules: materials from glTF, FBX, OBJ, Unity,
// Unreal and loose texture sets in one shape, the textures each s&box target
// needs and how their pixels are made, and the .vmat, .tmat and .decal text.
// Files are the use case's; this package only sees names, bytes and pixels.
package material

// Which part of a texture a map reads.
Channel :: enum u8 {
	RGB,
	R,
	G,
	B,
	A,
	// Rec. 709 luma of RGB, for a grey map saved in colour.
	Luma,
}

// A texture input: the file (a path, or an embedded image's key), the channel
// read, a linear remap (value = low + (high - low) * sample) and an inversion
// after it (smoothness or gloss to roughness).
Map :: struct {
	file:    string,
	channel: Channel,
	low:     f32,
	high:    f32,
	invert:  bool,
}

map_of :: proc(file: string, channel := Channel.RGB) -> Map {
	return {file = file, channel = channel, high = 1}
}

has :: proc(m: Map) -> bool {
	return m.file != ""
}

// How a normal map's green channel points: up the texture (OpenGL: glTF,
// Unity, Blender, Source 2) or down (DirectX: Unreal, Substance's DirectX
// preset, Source 1).
Normal_Convention :: enum u8 {
	Unknown,
	OpenGL,
	DirectX,
}

NORMAL_CONVENTION_NAMES := [Normal_Convention]string {
	.Unknown = "unknown",
	.OpenGL  = "OpenGL",
	.DirectX = "DirectX",
}

Blend :: enum u8 {
	Opaque,
	// Cut out under alpha_cutoff.
	Mask,
	Translucent,
	Additive,
}

BLEND_NAMES := [Blend]string {
	.Opaque      = "opaque",
	.Mask        = "alpha test",
	.Translucent = "translucent",
	.Additive    = "additive",
}

// The s&box target a material becomes.
Target :: enum u8 {
	// Chosen from the material: decal, glass, unlit or complex.
	Auto,
	// shaders/complex.shader: every feature.
	Complex,
	// shaders/simple.shader: colour, normal, roughness, metalness, AO, alpha.
	Simple,
	// shaders/glass.shader.
	Glass,
	// shaders/unlit.shader.
	Unlit,
	// A Terrain Material (.tmat).
	Terrain,
	// A Decal Definition (.decal).
	Decal,
}

TARGET_NAMES := [Target]string {
	.Auto    = "auto",
	.Complex = "complex",
	.Simple  = "simple",
	.Glass   = "glass",
	.Unlit   = "unlit",
	.Terrain = "terrain",
	.Decal   = "decal",
}

Source_Format :: enum u8 {
	Loose,
	Gltf,
	Fbx,
	Obj,
	Unity,
	Unreal,
	Godot,
	Vmat,
}

SOURCE_FORMAT_NAMES := [Source_Format]string {
	.Loose  = "texture set",
	.Gltf   = "glTF",
	.Fbx    = "FBX",
	.Obj    = "OBJ",
	.Unity  = "Unity",
	.Unreal = "Unreal",
	.Godot  = "Godot",
	.Vmat   = "s&box",
}

// A material in one shape, whatever authored it. Colours are linear; maps
// read their files as the source meant them, before any conversion.
Material :: struct {
	name:               string,
	// The file it came from, and a word on what inside it (the shader).
	source:             string,
	format:             Source_Format,
	origin:             string,
	color:              Map,
	// Multiplies the colour map; alpha multiplies the opacity.
	color_factor:       [4]f32,
	normal:             Map,
	normal_scale:       f32,
	// What the source says its normal maps are; Unknown has them measured.
	normal_convention:  Normal_Convention,
	// A grey bump (height) map in the normal slot: turned into a normal map.
	normal_is_bump:     bool,
	roughness:          Map,
	// Multiplies the roughness map, or the roughness without one.
	roughness_factor:   f32,
	metalness:          Map,
	metalness_factor:   f32,
	occlusion:          Map,
	occlusion_strength: f32,
	height:             Map,
	emissive:           Map,
	emissive_color:     [3]f32,
	// A multiplier on emissive_color (glTF's emissive strength, Unity's HDR
	// intensity).
	emissive_strength:  f32,
	// Unity's gamma colour space: the emission (emissive_color, still gamma
	// encoded, times the emissive map) was added to the lit colour after it
	// was gamma encoded, so it is baked against the colour (gamma_emission).
	emissive_gamma:     bool,
	opacity:            Map,
	// Specular-glossiness: the specular colour map and factor; roughness then
	// holds the inverted glossiness.
	spec_gloss:         bool,
	specular:           Map,
	specular_factor:    [3]f32,
	blend:              Blend,
	alpha_cutoff:       f32,
	double_sided:       bool,
	transmission:       f32,
	ior:                f32,
	clearcoat:          f32,
	unlit:              bool,
	// The target the source asks for (a Unity decal shader, Unreal's decal
	// domain, glTF transmission); Auto when it says nothing.
	hint:               Target,
	uv_scale:           [2]f32,
	uv_offset:          [2]f32,
	// Its images are a world-aligned pattern baked over one terrain tile (a
	// grid): repeated as they are, never turned, moved or evened out.
	world_aligned:      bool,
	notes:              [dynamic]string,
	// Texture links the source names that were not found, and the links.
	missing_textures:   int,
	missing_links:      [dynamic]string,
}

MATERIAL_DEFAULT :: Material {
	color_factor       = {1, 1, 1, 1},
	normal_scale       = 1,
	roughness_factor   = 1,
	metalness_factor   = 0,
	occlusion_strength = 1,
	emissive_strength  = 1,
	specular_factor    = {1, 1, 1},
	alpha_cutoff       = 0.5,
	ior                = 1.5,
	uv_scale           = {1, 1},
}

// The longest side of written textures; 0 keeps each texture's own size.
SIZES := [?]int{0, 4096, 2048, 1024, 512}

size_name :: proc(size: int) -> string {
	switch size {
	case 0:
		return "original"
	case 4096:
		return "4k"
	case 2048:
		return "2k"
	case 1024:
		return "1k"
	case 512:
		return "512"
	}
	return "custom"
}

// What --normal does to normal maps: measure each (Auto), or take every one
// as OpenGL or DirectX, or keep the pixels as they are.
Normal_Mode :: enum u8 {
	Auto,
	OpenGL,
	DirectX,
	Keep,
	// Flip every map's green channel, whatever it is.
	Flip,
}

NORMAL_MODE_NAMES := [Normal_Mode]string {
	.Auto    = "auto",
	.OpenGL  = "opengl",
	.DirectX = "directx",
	.Keep    = "keep",
	.Flip    = "flip",
}

Image_Format :: enum u8 {
	Png,
	Tga,
}

// What a conversion is asked for, for every material unless one overrides it.
Options :: struct {
	target:     Target,
	size:       int,
	normal:     Normal_Mode,
	format:     Image_Format,
	// Write each texture again even when it could be copied as it is.
	reencode:   bool,
	// Turn alpha off: the colour's alpha is ignored and nothing is cut out.
	no_alpha:   bool,
}

// One material's own choices in place of the batch's.
Override :: struct {
	name:      string,
	target:    Maybe(Target),
	size:      Maybe(int),
	normal:    Maybe(Normal_Mode),
	blend:     Maybe(Blend),
}

// s&box's normal maps point green up the texture (OpenGL), as its stock
// textures and its height-to-normal conversion do.
SBOX_NORMAL :: Normal_Convention.OpenGL
