package assetcheck

import "core:path/filepath"
import "core:strings"

// What each extension is, how its text is read, and whether the editor
// compiles it into a _c file beside it.
Extension_Info :: struct {
	ext:      string,
	type:     Asset_Type,
	format:   Text_Format,
	compiles: bool,
}

// Extensions s&box knows. A text file with another extension in Assets is
// a game's own resource (Game_Resource).
@(rodata)
EXTENSIONS := [?]Extension_Info {
	{"vmdl", .Model, .Kv3, true},
	{"fbx", .Mesh, .None, false},
	{"obj", .Mesh, .None, false},
	{"dmx", .Mesh, .None, false},
	{"smd", .Mesh, .None, false},
	{"glb", .Mesh, .None, false},
	{"gltf", .Mesh, .Json, false},
	{"vmat", .Material, .Kv1, true},
	{"tmat", .Terrain_Material, .Json, true},
	{"decal", .Decal, .Json, true},
	{"vtex", .Texture, .Json, true},
	{"png", .Image, .None, false},
	{"tga", .Image, .None, false},
	{"jpg", .Image, .None, false},
	{"jpeg", .Image, .None, false},
	{"psd", .Image, .None, false},
	{"tif", .Image, .None, false},
	{"tiff", .Image, .None, false},
	{"exr", .Image, .None, false},
	{"hdr", .Image, .None, false},
	{"dds", .Image, .None, false},
	{"webp", .Image, .None, false},
	{"bmp", .Image, .None, false},
	{"svg", .Image, .None, false},
	{"sound", .Sound, .Json, true},
	{"vsnd", .Audio, .None, true},
	{"wav", .Audio, .None, false},
	{"mp3", .Audio, .None, false},
	{"ogg", .Audio, .None, false},
	{"flac", .Audio, .None, false},
	{"prefab", .Prefab, .Json, true},
	{"scene", .Scene, .Json, true},
	{"vanmgrph", .Animgraph, .Kv3, true},
	{"ag", .Animgraph, .Json, true},
	{"anim", .Animation, .Json, true},
	{"skel", .Skeleton, .Json, true},
	{"terrain", .Terrain, .Json, true},
	{"surface", .Surface, .Json, true},
	{"clothing", .Clothing, .Json, true},
	{"vpcf", .Particle, .Kv3, true},
	{"vmdl_prefab", .Include, .Kv3, false},
	{"vsubgrph", .Include, .Kv3, false},
	{"vmap", .Map, .None, false},
	{"shader", .Shader, .None, true},
	// The editor saves a .shader from it, and that is what compiles.
	{"shdrgrph", .Shader, .Json, false},
	{"hlsl", .Shader, .None, false},
	{"ttf", .Font, .None, false},
	{"otf", .Font, .None, false},
	{"cs", .Code, .Code, false},
	{"csx", .Code, .Code, false},
	{"razor", .Code, .Code, false},
	{"scss", .Code, .Code, false},
	{"css", .Code, .Code, false},
	{"sbproj", .Project, .Json, false},
}

// Extensions never taken for a game's own resource: data and notes.
@(rodata)
PLAIN_EXTENSIONS := [?]string{"json", "txt", "md", "meta", "cache", "db", "py", "pyc", "bat", "sh", "ps1", "tsv", "csv", "xml", "yaml", "yml", "ini", "cfg", "config", "log", "editorconfig", "gitignore", "gitattributes", "zip", "7z", "blend", "blend1", "max", "ma", "mb", "spp", "sbsar", "vpk", "dll", "pdb", "exe", "so", "los", "navdata", "lock", "bak", "old", "tmp", "mtl", "mp4", "webm", "mov", "avi", "slang", "fib", "fxc", "rect", "input", "html", "htm", "js", "pdf", "rtf", "lang"}

// The lower-case extension of a path without its dot, "" for none. A
// compiled file's (.vmdl_c) is its source's.
extension_of :: proc(path: string) -> string {
	base := path
	if slash := strings.last_index_any(base, "/\\"); slash >= 0 {
		base = base[slash + 1:]
	}
	dot := strings.last_index_byte(base, '.')
	if dot < 0 {
		return ""
	}
	ext := base[dot + 1:]
	if strings.has_suffix(ext, "_c") || strings.has_suffix(ext, "_C") {
		ext = ext[:len(ext) - 2]
	}
	return strings.to_lower(ext, context.temp_allocator)
}

extension_info :: proc(ext: string) -> (info: Extension_Info, known: bool) {
	for e in EXTENSIONS {
		if e.ext == ext {
			return e, true
		}
	}
	return {ext = ext}, false
}

is_plain_extension :: proc(ext: string) -> bool {
	for e in PLAIN_EXTENSIONS {
		if e == ext {
			return true
		}
	}
	return false
}

// A compiled file (.vmdl_c, .generated.vtex_c).
is_compiled_name :: proc(name: string) -> bool {
	return strings.has_suffix(name, "_c") || strings.has_suffix(name, "_C")
}

// The editor's own files beside an asset: its .meta (guid), the thumbnail
// it renders of a compiled file (x.vmdl_c.png) and a scene's streamed data
// (x.scene_d).
is_sidecar_name :: proc(name: string) -> bool {
	lower := strings.to_lower(name, context.temp_allocator)
	return strings.has_suffix(lower, ".meta") || strings.has_suffix(lower, "_c.png") || strings.has_suffix(lower, "_d") || strings.has_suffix(lower, ".generated.vtex")
}

// A reference as s&box resolves it: forward slashes, no leading slash, no
// "./", lower case for lookups. An empty key is not a path.
normalize_reference :: proc(text: string, allocator := context.temp_allocator) -> (path: string, key: string) {
	p := strings.trim_space(text)
	p, _ = strings.replace_all(p, "\\", "/", allocator)
	for strings.has_prefix(p, "/") || strings.has_prefix(p, "./") {
		p = strings.has_prefix(p, "/") ? p[1:] : p[2:]
	}
	for strings.contains(p, "//") {
		p, _ = strings.replace_all(p, "//", "/", allocator)
	}
	return p, strings.to_lower(p, allocator)
}

// The files a material's shader name can stand for, as the engine reads it
// (Borealis's MaterialCompile.ShaderName and ShaderAliases): a bare name is in
// shaders/ whatever its extension, and the older general shaders are standard.
shader_files :: proc(name: string, allocator := context.temp_allocator) -> [2]string {
	path, _ := normalize_reference(name, allocator)
	if is_compiled_name(path) {
		path = path[:len(path) - 2]
	}
	slash := strings.last_index_byte(path, '/')
	folder, stem := path[:slash + 1], path[slash + 1:]
	if dot := strings.last_index_byte(stem, '.'); dot > 0 {
		stem = stem[:dot]
	}
	if folder == "" {
		folder = "shaders/"
	}
	aliased := stem
	if strings.equal_fold(base_of(folder[:len(folder) - 1]), "shaders") {
		for old in ([?]string{"complex", "simple", "generic"}) {
			if strings.equal_fold(stem, old) {
				aliased = "standard"
			}
		}
	}
	return {strings.concatenate({folder, stem, ".shader"}, allocator), strings.concatenate({folder, aliased, ".shader"}, allocator)}
}

// A path that only one machine has: a drive letter (C:\Users\...), a UNC
// share, or an absolute path of this or another Unix machine.
is_absolute_reference :: proc(text: string) -> bool {
	t := strings.trim_space(text)
	if len(t) >= 3 && t[1] == ':' && (t[2] == '\\' || t[2] == '/') && (t[0] >= 'A' && t[0] <= 'Z' || t[0] >= 'a' && t[0] <= 'z') {
		return true
	}
	if strings.has_prefix(t, "\\\\") {
		return true
	}
	for prefix in ([?]string{"/home/", "/Users/", "/mnt/", "/media/", "/tmp/", "/opt/", "/var/", "/root/", "/run/"}) {
		if strings.has_prefix(t, prefix) {
			return true
		}
	}
	return false
}

// Whether a string in a file names an asset: a path or file name ending in
// an extension s&box loads (or a game's own resource's), with a name before
// it, without URL, format or sentence syntax. extensions holds the game's
// own resource extensions.
looks_like_asset :: proc(text: string, extensions: map[string]bool) -> bool {
	t := strings.trim_space(text)
	if len(t) < 3 || len(t) > 400 || strings.contains(t, "://") || strings.contains_any(t, "\n\r\t{}<>|*?\"") {
		return false
	}
	ext := extension_of(t)
	if ext == "" {
		return false
	}
	// A name before the extension: ".vmdl" alone is a word about files.
	base := base_of(t)
	if strings.has_prefix(base, ".") || len(base) <= len(ext) + 1 {
		return false
	}
	// Words with spaces around are a sentence ("Paste a BVH or a .gltf").
	if strings.contains(t, ". ") || strings.contains(base, " .") || strings.has_prefix(t, " ") || strings.count(t, " ") > 3 {
		return false
	}
	if info, known := extension_info(ext); known {
		// "x.cs" in code is a file name in a message, not an asset.
		return info.type != .Code && info.type != .Project
	}
	return extensions[ext]
}

// The file name without its folder and extension, lower case: what an
// asset is found by when its folder moved.
stem_of :: proc(path: string) -> string {
	base := path
	if slash := strings.last_index_any(base, "/\\"); slash >= 0 {
		base = base[slash + 1:]
	}
	if dot := strings.last_index_byte(base, '.'); dot > 0 {
		base = base[:dot]
	}
	return strings.to_lower(base, context.temp_allocator)
}

base_of :: proc(path: string) -> string {
	if slash := strings.last_index_any(path, "/\\"); slash >= 0 {
		return path[slash + 1:]
	}
	return path
}

folder_of :: proc(path: string) -> string {
	if slash := strings.last_index_byte(path, '/'); slash >= 0 {
		return path[:slash]
	}
	return ""
}

// A path with its extension replaced (ext without the dot).
with_extension :: proc(path, ext: string, allocator := context.temp_allocator) -> string {
	return strings.concatenate({strings.trim_suffix(path, filepath.ext(path)), ".", ext}, allocator)
}

// Matches a lower-case path against a lower-case glob: * within a folder
// name, ** across folders, ? one character.
glob_match :: proc(pattern, path: string) -> bool {
	if pattern == "" {
		return path == ""
	}
	if strings.has_prefix(pattern, "**") {
		rest := strings.trim_prefix(pattern[2:], "/")
		for i := 0; i <= len(path); i += 1 {
			if (i == 0 || path[i - 1] == '/') && glob_match(rest, path[i:]) {
				return true
			}
		}
		return rest == ""
	}
	switch pattern[0] {
	case '*':
		for i := 0; i <= len(path); i += 1 {
			if glob_match(pattern[1:], path[i:]) {
				return true
			}
			if i < len(path) && path[i] == '/' {
				break
			}
		}
		return false
	case '?':
		return len(path) > 0 && path[0] != '/' && glob_match(pattern[1:], path[1:])
	}
	return len(path) > 0 && path[0] == pattern[0] && glob_match(pattern[1:], path[1:])
}
