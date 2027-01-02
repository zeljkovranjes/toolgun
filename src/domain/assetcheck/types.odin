// Asset check's rules: what an s&box project's files reference, which of
// them are missing, unused, broken, stale or wasteful, and the change that
// fixes each. Files, processes and pixels are the use case's; this package
// sees paths, text, the facts read from each file and the answers of the
// engine's compiler.
package assetcheck

Severity :: enum u8 {
	// A finding's kind decides (KINDS).
	Unset,
	// The engine fails on it: a missing file, a file it cannot read, a
	// compile that fails.
	Error,
	// It works, but costs memory, time or breaks somewhere (another OS).
	Warning,
	// Worth knowing: nothing uses it, the editor compiles it on open.
	Info,
}

SEVERITY_NAMES := [Severity]string {
	.Unset   = "",
	.Error   = "error",
	.Warning = "warning",
	.Info    = "info",
}

Kind :: enum u8 {
	Missing_Reference,
	Case_Mismatch,
	Absolute_Path,
	Missing_Shader,
	Parse_Error,
	Compile_Failed,
	Stale_Compile,
	Not_Compiled,
	Oversized_Texture,
	Uncompressed_Texture,
	No_Mips,
	Normal_As_Color,
	No_Lods,
	No_Collision,
	High_Damping,
	Huge_Scene,
	Duplicate,
	Unused,
	// Model contracts are a separate check, not project --only/--fix kinds.
	Contract_Parameter,
	Contract_Attachment,
	Contract_Bounds,
	Contract_Collision,
	Contract_Attribute,
	Contract_Material,
	Obsolete_Node,
}

Kind_Info :: struct {
	// The word the CLI takes (--only, --fix) and prints.
	name:     string,
	// A group's heading in the report.
	title:    string,
	severity: Severity,
	// What its fix does, in a few words; "" when it has none.
	fix:      string,
}

KINDS := [Kind]Kind_Info {
	.Missing_Reference    = {"missing", "Missing references", .Error, "Repoint to the file found"},
	.Case_Mismatch        = {"case", "Case-mismatched paths", .Warning, "Repoint to the file's own case"},
	.Absolute_Path        = {"absolute", "Absolute and Windows paths", .Error, "Repoint to the file in the project"},
	.Missing_Shader       = {"shader", "Materials with missing shaders", .Error, "Repoint to the shader found"},
	.Parse_Error          = {"broken", "Files that do not parse", .Error, ""},
	.Compile_Failed       = {"compile-failed", "Failed compiles", .Error, "Compile again"},
	.Stale_Compile        = {"stale", "Stale compiled files", .Warning, "Compile"},
	.Not_Compiled         = {"not-compiled", "Not compiled yet", .Info, "Compile"},
	.Oversized_Texture    = {"oversized", "Oversized textures", .Warning, "Downscale"},
	.Uncompressed_Texture = {"uncompressed", "Uncompressed textures", .Warning, "Compress"},
	.No_Mips              = {"no-mips", "Textures without mips", .Warning, "Make mips"},
	.Normal_As_Color      = {"normal-as-color", "Normal maps in a colour slot", .Warning, "Move to the normal slot"},
	.No_Lods              = {"no-lods", "Models without LODs", .Info, "Make LODs (LOD tool)"},
	.No_Collision         = {"no-collision", "Models without collision", .Info, "Make collision (LOD tool)"},
	.High_Damping         = {"damping", "Bodies held back in the air", .Warning, "Take the damping out"},
	.Huge_Scene           = {"huge-scene", "Huge scenes", .Warning, ""},
	.Duplicate            = {"duplicate", "Duplicate assets", .Info, "Keep one, repoint the rest"},
	.Unused               = {"unused", "Unused assets", .Info, "Move to quarantine"},
	.Contract_Parameter   = {"parameter", "Exposed graph parameters", .Error, ""},
	.Contract_Attachment  = {"attachment", "Model attachments", .Error, ""},
	.Contract_Bounds      = {"bounds", "Render bounds", .Error, ""},
	.Contract_Collision   = {"collision", "Collision geometry", .Error, ""},
	.Contract_Attribute   = {"attribute", "Shader attributes", .Error, ""},
	.Contract_Material    = {"material", "Model materials", .Error, ""},
	.Obsolete_Node        = {"obsolete-node", "Obsolete ModelDoc nodes", .Error, ""},
}

kind_from_name :: proc(name: string) -> (kind: Kind, ok: bool) {
	for info, k in KINDS {
		if k < .Contract_Parameter && info.name == name {
			return k, true
		}
	}
	return {}, false
}

// What an asset is, from its extension.
Asset_Type :: enum u8 {
	Other,
	Model,
	Mesh,
	Material,
	Terrain_Material,
	Decal,
	Texture,
	Image,
	Sound,
	Audio,
	Prefab,
	Scene,
	Animgraph,
	Animation,
	Skeleton,
	Terrain,
	Surface,
	Clothing,
	Particle,
	Shader,
	Font,
	// A ModelDoc prefab or an animgraph's subgraph: part of another asset.
	Include,
	// A Hammer map: loaded by name.
	Map,
	// A game's own resource type (.weapon, .fighter): loaded by type, so
	// always in use.
	Game_Resource,
	Code,
	Project,
}

ASSET_TYPE_NAMES := [Asset_Type]string {
	.Other            = "other",
	.Model            = "model",
	.Mesh             = "mesh",
	.Material         = "material",
	.Terrain_Material = "terrain material",
	.Decal            = "decal",
	.Texture          = "texture",
	.Image            = "image",
	.Sound            = "sound",
	.Audio            = "audio",
	.Prefab           = "prefab",
	.Scene            = "scene",
	.Animgraph        = "animgraph",
	.Animation        = "animation",
	.Skeleton         = "skeleton",
	.Terrain          = "terrain",
	.Surface          = "surface",
	.Clothing         = "clothing",
	.Particle         = "particle",
	.Shader           = "shader",
	.Font             = "font",
	.Include          = "include",
	.Map              = "map",
	.Game_Resource    = "game resource",
	.Code             = "code",
	.Project          = "project",
}

// How a file's text is read for its references.
Text_Format :: enum u8 {
	// Not read as text (images, meshes, audio).
	None,
	Json,
	Kv3,
	// KeyValues 1: a .vmat.
	Kv1,
	// C#, Razor and styles: string literals.
	Code,
}

// A string in a file that names an asset: where it is, so a fix can replace
// it, and what it says.
Raw_Ref :: struct {
	// As written (unescaped), and its bytes in the file (escaped); offset is
	// -1 for one that cannot be edited in place (an escaped code literal).
	text:       string,
	offset:     int,
	length:     int,
	line:       int,
	// The key it is the value of ("TextureColor", "Model"), when there is
	// one, and where that key's text starts (-1 when unknown).
	key:        string,
	key_offset: int,
}

// A texture an s&box JSON resource makes from an image ("$compiler":
// "texture"): a .vtex, a decal's or a clothing icon's. The spans are of
// the values in the file, -1 when the setting is not written.
Texture_Generator :: struct {
	file_path:        string,
	max_size:         int,
	lossless:         bool,
	format:           string,
	// The "data" object's span, for writing settings that are not there.
	data_offset:      int,
	data_length:      int,
	max_size_span:    [2]int,
	lossless_span:    [2]int,
	format_span:      [2]int,
}

// What a scene or prefab holds, for the huge-scene check.
Scene_Facts :: struct {
	objects:         int,
	components:      int,
	// Bytes of mesh data written into the file (MeshComponent's Topology
	// and the like), and how many such meshes.
	embedded_bytes:  int,
	embedded_meshes: int,
	// A component of it is a weapon's: the models it shows are weapons.
	weapon:          bool,
	// Models its objects show.
	placed:          []Placed_Model,
}

// A model that objects of a file show: how many draw it with a ModelRenderer
// and no Prop beside it, and how often an object names it once more (a Prop
// and its renderer both do).
Placed_Model :: struct {
	model: string,
	bare:  int,
	again: int,
}

// What a .vmdl or .vmdl_prefab itself holds, its disabled nodes and what its
// prefabs bring left out.
Model_Source :: struct {
	// Collision shapes, and joints that let a ragdoll bend, those of loose
	// bones (Sway's folder) counted apart.
	shapes:      int,
	joints:      int,
	hitboxes:    int,
	// Levels of detail, the model itself among them.
	lods:        int,
	loose_bones: int,
	// ModelDoc's own jiggle bones and soft bodies.
	jiggle:      int,
	morphs:      int,
	animations:  int,
	// The first mesh it draws, the prefabs and the base model it pulls in and
	// the models it breaks into, by their s&box paths.
	mesh:        string,
	prefabs:     []string,
	pieces:      []string,
	breaks:      bool,
	// Bodies with more drag than vmdl.BODY_DRAG_LIMIT: the number as written,
	// with the body's bone as its key.
	dragged:     []Raw_Ref,
}

// A compiled file's record of what it was made from (its RED2 block).
Compiled_Input :: struct {
	path: string,
	crc:  u32,
}

// A compiled texture's header (a .vtex_c's DATA).
Texture_Header :: struct {
	width:  int,
	height: int,
	format: Texture_Format,
	mips:   int,
	flags:  u16,
}

// VTEX_Format_t, as s&box writes it.
Texture_Format :: enum u8 {
	Unknown       = 0,
	DXT1          = 1,
	DXT5          = 2,
	I8            = 3,
	RGBA8888      = 4,
	R16           = 5,
	RG1616        = 6,
	RGBA16161616  = 7,
	R16F          = 8,
	RG1616F       = 9,
	RGBA16161616F = 10,
	R32F          = 11,
	RG3232F       = 12,
	RGB323232F    = 13,
	RGBA32323232F = 14,
	JPEG_RGBA8888 = 15,
	PNG_RGBA8888  = 16,
	JPEG_DXT5     = 17,
	PNG_DXT5      = 18,
	BC6H          = 19,
	BC7           = 20,
	ATI2N         = 21,
	IA88          = 22,
	ETC2          = 23,
	ETC2_EAC      = 24,
	R11_EAC       = 25,
	RG11_EAC      = 26,
	ATI1N         = 27,
	BGRA8888      = 28,
}

// Formats a texture keeps every pixel's bytes in, as it is on disk and in
// video memory.
texture_format_uncompressed :: proc(f: Texture_Format) -> bool {
	#partial switch f {
	case .RGBA8888, .RGBA16161616, .RGBA16161616F, .RGBA32323232F, .RGB323232F, .BGRA8888, .PNG_RGBA8888, .JPEG_RGBA8888:
		return true
	}
	return false
}

// What a compiled model says about itself (its .vmdl_c), or its source.
Model_Facts :: struct {
	read:       bool,
	triangles:  int,
	// Levels of detail the model has (1 for none).
	lods:       int,
	collision:  bool,
	skinned:    bool,
	// Its bounds' size in inches.
	size:       [3]f32,
	// Known without its meshes: its bones, whether they are a whole person's
	// or a pair of arms', whether its meshes hang on the fingers, and whether
	// it has morphs or clips.
	bones:      int,
	human:      bool,
	arms:       bool,
	fingers:    bool,
	morphs:     bool,
	animations: bool,
}

// Everything read from one file, kept between scans while the file keeps
// its size and time.
File_Facts :: struct {
	size:        i64,
	modified:    i64,
	format:      Text_Format,
	parse_error: string,
	parse_line:  int,
	refs:        []Raw_Ref,
	// Code only: string literals that may name assets by stem or folder,
	// and glob patterns made of interpolated strings.
	literals:    []string,
	globs:       []string,
	// JSON resources: package idents in "__references" (cloud assets).
	packages:    []string,
	generators:  []Texture_Generator,
	scene:       Scene_Facts,
	source:      Model_Source,
	// Images: their size from the header.
	width:       int,
	height:      int,
	// Meshes: their material names.
	materials:   []string,
	// Compiled files: what they were made from, a texture's header, a
	// model's facts; error when the file could not be read.
	inputs:      []Compiled_Input,
	texture:     Texture_Header,
	model:       Model_Facts,
	compiled_error: string,
	// s&box's CRC of the contents (XXH3-64's low half; 0 until needed) and XXH3-128 (0 until needed).
	crc:         u32,
	hash:        u128,
}
