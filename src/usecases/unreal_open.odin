package usecases

import "base:runtime"
import "core:fmt"
import "core:hash"
import "core:path/filepath"
import "core:strings"
import "core:time"

import "../domain/importer"
import "../formats/model"
import "../formats/unreal"

// The Unreal importer's sources: an Unreal project or a folder of its
// content (uncooked .uasset and .umap), and a cooked game (its folder, or a
// .pak or .utoc). Both are read by toolgun-unreal, a .NET helper built on
// CUE4Parse (unreal/): it lists a source, and writes the assets an import
// asks for (meshes, textures, materials with their graphs, animations,
// levels) as plain files in toolgun's cache, which the importer converts.

// How the helper reads a source.
Unreal_Open_Options :: struct {
	// The engine version of a cooked game (5.0), when its executable does not say.
	engine:     string,
	// An engine's Engine folder, for the /Engine/ content an uncooked project uses.
	engine_dir: string,
	// AES keys ([GUID:]0xKEY) for encrypted containers.
	keys:       []string,
	// A .usmap for a cooked game's unversioned properties.
	mappings:   string,
}

Unreal_Source :: struct {
	// What was opened, and what the helper says it is.
	path:      string,
	name:      string,
	kind:      string,
	cooked:    bool,
	engine:    string,
	options:   Unreal_Open_Options,
	// The helper's files for this source: its catalog, thumbnails, exports.
	cache:     string,
	catalog:   importer.Catalog,
	// The helper's catalog entries, by the catalog's asset index.
	entries:   []unreal.Catalog_Asset,
	seconds:   f64,
	timings:   [dynamic]Unity_Timing,
	allocator: runtime.Allocator,
}

// The helper and the .NET that runs it.
Unreal_Helper :: struct {
	dotnet:  string,
	program: string,
}

UNREAL_HELPER_FILE :: "toolgun-unreal.dll"

// Finds the helper beside toolgun (build/unreal/) and .NET (on the PATH or
// in ~/.dotnet). error says what is missing and how to get it.
unreal_helper :: proc(s: Services, allocator := context.allocator) -> (h: Unreal_Helper, error: string) {
	exe_dir := filepath.dir(s.env.executable_path(context.temp_allocator))
	for candidate in ([]string{join({exe_dir, "unreal", UNREAL_HELPER_FILE}, context.temp_allocator), join({exe_dir, UNREAL_HELPER_FILE}, context.temp_allocator)}) {
		if s.files.kind(candidate) == .File {
			h.program = strings.clone(candidate, allocator)
			break
		}
	}
	if h.program == "" {
		return {}, fmt.aprintf("the Unreal importer's reader (unreal/%s) is not beside toolgun in %s: build it with ./build.sh unreal (it needs the .NET 10 SDK)", UNREAL_HELPER_FILE, exe_dir, allocator = allocator)
	}
	h.dotnet = find_program(s, "dotnet", allocator)
	if h.dotnet == "" {
		if root, found := s.env.get("DOTNET_ROOT", context.temp_allocator); found && root != "" {
			candidate := join({root, ODIN_OS == .Windows ? "dotnet.exe" : "dotnet"}, context.temp_allocator)
			if s.files.kind(candidate) == .File {
				h.dotnet = strings.clone(candidate, allocator)
			}
		}
	}
	if h.dotnet == "" {
		if home, found := s.env.get(ODIN_OS == .Windows ? "USERPROFILE" : "HOME", context.temp_allocator); found {
			candidate := join({home, ".dotnet", ODIN_OS == .Windows ? "dotnet.exe" : "dotnet"}, context.temp_allocator)
			if s.files.kind(candidate) == .File {
				h.dotnet = strings.clone(candidate, allocator)
			}
		}
	}
	if h.dotnet == "" {
		return {}, strings.clone("the Unreal importer needs the .NET 10 runtime (dotnet), on the PATH or in ~/.dotnet: get it from https://dot.net", allocator)
	}
	return h, ""
}

// The helper's command line for a source, before the command's own options.
@(private)
unreal_command :: proc(h: Unreal_Helper, verb, source: string, options: Unreal_Open_Options, out: string, tool_dir: string) -> [dynamic]string {
	c := make([dynamic]string, context.temp_allocator)
	append(&c, h.dotnet, h.program, verb, source, "--out", out, "--tool-dir", tool_dir)
	if options.engine != "" {
		append(&c, "--engine", options.engine)
	}
	if options.engine_dir != "" {
		append(&c, "--engine-dir", options.engine_dir)
	}
	for k in options.keys {
		append(&c, "--aes", k)
	}
	if options.mappings != "" {
		append(&c, "--mappings", options.mappings)
	}
	return c
}

// Where toolgun keeps what the helper writes for a source.
unreal_cache_folder :: proc(s: Services, source: string, allocator := context.allocator) -> string {
	key := fmt.tprintf("%s_%016x", unreal_slug(filepath.base(source)), hash.fnv64a(transmute([]byte)source))
	return join({s.env.config_directory(context.temp_allocator), "cache", "unreal", key}, allocator)
}

// A name s&box accepts for a folder or file: lower case, letters, digits and _.
unreal_slug :: proc(name: string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	for c in transmute([]byte)name {
		switch c {
		case 'a' ..= 'z', '0' ..= '9', '_':
			strings.write_byte(&b, c)
		case 'A' ..= 'Z':
			strings.write_byte(&b, c + 32)
		case:
			if strings.builder_len(b) > 0 && !strings.has_suffix(strings.to_string(b), "_") {
				strings.write_byte(&b, '_')
			}
		}
	}
	s := strings.trim(strings.to_string(b), "_")
	return s == "" ? "unnamed" : s
}

// Runs the helper; its error lines (or its exit) as error.
@(private)
unreal_run :: proc(s: Services, command: []string, on_line: Line_Handler, progress: ^Progress) -> (error: string) {
	Collect :: struct {
		errors:  strings.Builder,
		forward: Line_Handler,
	}
	c := Collect {
		errors  = strings.builder_make(context.temp_allocator),
		forward = on_line,
	}
	handler := Line_Handler {
		data = &c,
		procedure = proc(data: rawptr, line: string) {
			c := (^Collect)(data)
			if strings.has_prefix(line, "toolgun-unreal: ") && !strings.contains(line, " exported ") {
				if strings.builder_len(c.errors) > 0 {
					strings.write_string(&c.errors, "; ")
				}
				strings.write_string(&c.errors, line[len("toolgun-unreal: "):])
			}
			if c.forward.procedure != nil {
				c.forward.procedure(c.forward.data, line)
			}
		},
	}
	code, start_error := s.processes.run(command, "", handler, progress)
	if start_error != "" {
		return fmt.aprintf("could not start the Unreal reader: %s", start_error)
	}
	if progress_cancelled(progress) {
		return "Cancelled"
	}
	if code != 0 {
		if strings.builder_len(c.errors) > 0 {
			return strings.clone(strings.to_string(c.errors))
		}
		return fmt.aprintf("the Unreal reader stopped (exit %d)", code)
	}
	return ""
}

// The asset kind a class is browsed as.
unreal_kind :: proc(class: string) -> importer.Asset_Kind {
	switch class {
	case "StaticMesh", "SkeletalMesh":
		return .Model
	case "World":
		return .Scene
	case "Material", "MaterialInstanceConstant":
		return .Material
	case "Texture2D":
		return .Texture
	case "AnimSequence":
		return .Animation
	case "SoundWave", "SoundCue":
		return .Audio
	}
	return .Other
}

// Lists a source: runs the helper's list (with the editor's thumbnails)
// and fills the catalog.
unreal_open :: proc(s: Services, path: string, options := Unreal_Open_Options{}, on_line := Line_Handler{}, progress: ^Progress = nil, allocator := context.allocator) -> (src: Unreal_Source, error: string) {
	context.allocator = allocator
	start := time.tick_now()
	src.allocator = allocator
	src.timings = make([dynamic]Unity_Timing)
	src.path = s.files.absolute_path(path, allocator)
	if s.files.kind(src.path) == .Missing {
		return src, fmt.aprintf("%s does not exist", path)
	}
	src.options = options
	h, helper_error := unreal_helper(s)
	if helper_error != "" {
		return src, helper_error
	}
	src.cache = unreal_cache_folder(s, src.path)
	thumbs := join({src.cache, "thumbs"})
	catalog_file := join({src.cache, "catalog.json"})
	if !s.files.make_directory(src.cache) {
		return src, fmt.aprintf("cannot make %s", src.cache)
	}
	command := unreal_command(h, "list", src.path, options, catalog_file, unreal_tool_folder(s))
	append(&command, "--thumbs", thumbs)
	stage := time.tick_now()
	if run_error := unreal_run(s, command[:], on_line, progress); run_error != "" {
		return src, run_error
	}
	append(&src.timings, Unity_Timing{"listing", time.duration_seconds(time.tick_since(stage))})
	data, read := s.files.read_file(catalog_file, context.temp_allocator)
	if !read {
		return src, fmt.aprintf("the Unreal reader wrote no catalog (%s)", catalog_file)
	}
	file, read_error := unreal.read_catalog(data)
	if read_error != "" {
		return src, read_error
	}
	src.kind = file.kind
	src.cooked = file.cooked
	src.engine = file.engine
	src.name = filepath.base(strings.trim_right(src.path, "/\\"))
	if dot := strings.last_index_byte(src.name, '.'); dot > 0 {
		src.name = src.name[:dot]
	}
	c := &src.catalog
	c.source = src.path
	c.root = file.root
	c.kind = file.engine != "" ? fmt.aprintf("%s, Unreal Engine %s", file.kind, file.engine) : file.kind
	c.assets = make([dynamic]importer.Asset, 0, len(file.assets))
	c.notes = make([dynamic]string)
	for n in file.notes {
		append(&c.notes, n)
	}
	if file.needs_mappings && options.mappings == "" {
		append(&c.notes, "this game's packages have unversioned properties: give its mappings file (.usmap) with --mappings to read them")
	}
	for k in file.missing_keys {
		append(&c.notes, fmt.aprintf("encrypted with key %s: give it with --aes", k))
	}
	entries := make([dynamic]unreal.Catalog_Asset, 0, len(file.assets))
	for e in file.assets {
		id := e.path
		rel := strings.trim_prefix(id, "/")
		slash := strings.last_index_byte(rel, '/')
		a := importer.Asset {
			id        = id,
			name      = slash >= 0 ? rel[slash + 1:] : rel,
			path      = rel,
			folder    = slash >= 0 ? rel[:slash] : "",
			kind      = unreal_kind(e.class),
			format    = e.class != "" ? e.class : "Package",
			size      = e.size,
			triangles = e.class == "StaticMesh" || e.class == "SkeletalMesh" ? e.triangles : -1,
			width     = e.width,
			height    = e.height,
			frames    = e.frames,
			file      = id,
			preview   = e.thumb != "" ? join({thumbs, e.thumb}) : "",
		}
		append(&c.assets, a)
		append(&entries, e)
	}
	src.entries = entries[:]
	importer.catalog_finish(c)
	src.seconds = time.duration_seconds(time.tick_since(start))
	return src, ""
}

// Where the helper keeps the Oodle library it downloads.
@(private)
unreal_tool_folder :: proc(s: Services) -> string {
	return join({s.env.config_directory(context.temp_allocator), "tools", "unreal"}, context.temp_allocator)
}

// An asset's thumbnail: the one the editor saved in its package (uncooked
// sources), at most limit pixels on a side.
unreal_thumbnail_image :: proc(s: Services, a: importer.Asset, limit: int, allocator := context.allocator) -> (img: model.Image, ok: bool) {
	if a.preview == "" {
		return {}, false
	}
	session: Material_Session
	return material_preview_image(s, &session, a.preview, limit, allocator)
}
