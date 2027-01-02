package assetcheck

import "core:fmt"
import "core:math"
import "core:path/slashpath"
import "core:slice"
import "core:strings"

import "../../formats/gltf"

// Where assets are mounted from, in the engine's order: the project's own
// Assets and its libraries' (checked, fixed), then what it reads but does
// not own (its parent game, cloud downloads, the install's content).
Root_Kind :: enum u8 {
	Project,
	Library,
	Parent,
	Cloud,
	Engine,
}

Root :: struct {
	kind:   Root_Kind,
	name:   string,
	// Absolute, forward slashes, no trailing slash.
	folder: string,
}

// A file in a project-owned root.
Asset :: struct {
	// Relative to its root as it is on disk, and in lower case.
	path:          string,
	key:           string,
	root:          int,
	// Absolute.
	file:          string,
	ext:           string,
	type:          Asset_Type,
	// What was read of it (nil for a file not read), and of its compiled
	// file (nil when it has none).
	facts:         ^File_Facts,
	compiled:      ^File_Facts,
	compiled_file: string,
	// The editor's files that go where it goes (.meta, the compiled file,
	// its thumbnail), absolute.
	sidecars:      []string,
	size:          i64,
	modified:      i64,
}

// A code or settings file: its strings name assets, and keep them in use.
Code_File :: struct {
	// Relative to the project's folder, and absolute.
	path:  string,
	file:  string,
	facts: ^File_Facts,
}

// A file found outside the project's roots (the install, a parent game,
// cloud downloads).
External_Hit :: struct {
	found:      bool,
	exact_case: bool,
	// Relative to its root as on disk, the root's name, the file.
	path:       string,
	root:       string,
	file:       string,
}

// The use case's answers about files the index does not hold.
Lookup :: struct {
	// An asset path as a reference writes it (without _c), in the mounts:
	// exact_case says whether the file has the same capitals.
	find:        proc(data: rawptr, path: string) -> External_Hit,
	// Every mounted file with this lower-case name (for a moved file).
	named:       proc(data: rawptr, name: string) -> []External_Hit,
	// A project file's CRC as s&box records it (XXH3-64's low half) and its
	// XXH3-128, read when first asked.
	crc_of:      proc(data: rawptr, asset: int) -> u32,
	hash_of:     proc(data: rawptr, asset: int) -> u128,
	// Whether an image's pixels are a tangent-space normal map.
	looks_normal: proc(data: rawptr, asset: int) -> bool,
	data:        rawptr,
}

// What the engine's compiler said of an asset.
Compile_Result :: struct {
	ok:       bool,
	message:  string,
	line:     int,
	// "contentworker" or "editor".
	compiler: string,
}

Index :: struct {
	project_dir:     string,
	roots:           []Root,
	assets:          [dynamic]Asset,
	// Lower-case asset path to its index (the first root's).
	by_key:          map[string]int,
	// Lower-case file name to the assets with it.
	by_name:         map[string][dynamic]int,
	// Compiled files with no source in the project (cloud, generated), by
	// the lower-case path of what they stand for.
	compiled_only:   map[string]string,
	// Extensions any file of in the project has a compiled file of: a game's
	// own resource of one of them compiles.
	compiled_extensions: map[string]bool,
	// The project's type (game, addon, content, library...).
	project_type:    string,
	// Why other games load the project's files ("" when only it does): an
	// addon others mount, a library, a part of the install.
	shared:          string,
	code:            [dynamic]Code_File,
	// The .sbproj's own facts (its startup scene) and its Resources globs.
	sbproj:          ^File_Facts,
	resources:       []string,
	// A game's own resource extensions.
	extensions:      map[string]bool,
	lookup:          Lookup,
	// By the asset's lower-case path, from a compile this run.
	compile_results: map[string]Compile_Result,
}

index_add :: proc(index: ^Index, a: Asset) -> int {
	append(&index.assets, a)
	i := len(index.assets) - 1
	if _, taken := index.by_key[a.key]; !taken {
		index.by_key[a.key] = i
	}
	name := strings.to_lower(base_of(a.path), context.temp_allocator)
	list, has := &index.by_name[name]
	if !has {
		index.by_name[strings.clone(name, index.by_name.allocator)] = make([dynamic]int, index.by_name.allocator)
		list = &index.by_name[name]
	}
	append(list, i)
	return i
}

// ---- findings and fixes -------------------------------------------------------------------

Text_Edit :: struct {
	// Absolute; the bytes at offset that held old get new.
	file:   string,
	offset: int,
	length: int,
	old:    string,
	new:    string,
}

Fix_Kind :: enum u8 {
	None,
	// Text edits only.
	Edit,
	// Move files to the quarantine, after the edits.
	Quarantine,
	Compile,
	// Write the image at size (its longer side); a generator's MaxSize is an edit.
	Downscale,
	// The LOD tool on a model: levels, collision or both.
	Lod,
}

Fix :: struct {
	kind:        Fix_Kind,
	edits:       []Text_Edit,
	// Quarantine: absolute files to move; Compile: assets (absolute) to
	// compile; Downscale and Lod: the image or the model.
	files:       []string,
	size:        int,
	// A Downscale's pixels: "color", "linear" or "normal".
	pixels:      string,
	levels:      bool,
	collision:   bool,
	// What it does, for the list a confirmation shows.
	description: string,
}

Finding :: struct {
	kind:       Kind,
	severity:   Severity,
	// Relative to the project's folder (Assets/materials/x.vmat), absolute.
	file:       string,
	absolute:   string,
	line:       int,
	reason:     string,
	// The reference a finding is about, as written, and what was found.
	ref:        string,
	candidates: []string,
	fix:        Fix,
	// Bytes it concerns (an unused or duplicate file).
	bytes:      i64,
	// The asset to show a thumbnail of (absolute), "" for none.
	preview:    string,
}

Options :: struct {
	// Kinds to look for; empty for all.
	only:       bit_set[Kind],
	// Pixels per metre a model's texture needs (OVERSIZE_TARGET when 0).
	texel_density: f32,
	// Offer the quarantine in a project other games load files of.
	quarantine_shared: bool,
}

// A model texture needs this many pixels a metre: a 2 m door at 1024 is
// sharp at arm's length. First-person models get twice that.
OVERSIZE_TARGET :: f32(1024)
// Above this a scene is slow to load and save, and to send to clients.
HUGE_SCENE_BYTES :: 8 << 20
HUGE_SCENE_OBJECTS :: 5000
HUGE_SCENE_EMBEDDED :: 4 << 20
// A model with fewer triangles gains little from levels of detail.
LOD_TRIANGLES :: 5000

// The project-relative name of an asset, as findings show it.
display_path :: proc(index: ^Index, a: Asset) -> string {
	rel := a.file
	prefix := strings.concatenate({index.project_dir, "/"}, context.temp_allocator)
	if strings.has_prefix(rel, prefix) {
		rel = rel[len(prefix):]
	}
	return rel
}

// The s&box path an asset is referenced by (relative to its root).
asset_reference :: proc(index: ^Index, a: Asset) -> string {
	return a.path
}

Analysis :: struct {
	index:    ^Index,
	options:  Options,
	findings: [dynamic]Finding,
	// What each project asset is referenced from: [referrer, ref] pairs.
	incoming: [][dynamic]Incoming,
	reached:  []bool,
	// Project assets code names, and those it names other than by a path an
	// edit can repoint.
	code_named: []bool,
	code_built: []bool,
}

Incoming :: struct {
	// A project asset, or -1 - code file index.
	from: int,
	ref:  Raw_Ref,
	file: string,
}

// Where a reference lands.
Resolution :: struct {
	asset:      int,
	external:   External_Hit,
	found:      bool,
	exact_case: bool,
	// The file's own path as on disk, for a case fix.
	actual:     string,
}

resolve :: proc(index: ^Index, path, key: string) -> (r: Resolution) {
	r.asset = -1
	k := key
	p := path
	if strings.has_suffix(k, "_c") {
		k, p = k[:len(k) - 2], p[:len(p) - 2]
	}
	try_project :: proc(index: ^Index, r: ^Resolution, p, k: string) -> bool {
		if i, ok := index.by_key[k]; ok {
			r.asset, r.found = i, true
			r.actual = index.assets[i].path
			r.exact_case = index.assets[i].path == p
			return true
		}
		if file, ok := index.compiled_only[k]; ok {
			r.found, r.exact_case = true, true
			r.actual = p
			r.external = {found = true, exact_case = true, path = p, file = file, root = "project"}
			return true
		}
		return false
	}
	// A sound's .vsnd is compiled from the audio file of its name: that file,
	// before the .vsnd_c made from it, is what the reference uses.
	if strings.has_suffix(k, ".vsnd") {
		for audio in ([?]string{"wav", "mp3", "ogg", "flac"}) {
			if try_project(index, &r, with_extension(p, audio), with_extension(k, audio)) {
				return
			}
		}
	}
	if try_project(index, &r, p, k) {
		return
	}
	if index.lookup.find != nil {
		hit := index.lookup.find(index.lookup.data, p)
		if !hit.found && strings.has_suffix(k, ".vsnd") {
			for audio in ([?]string{"wav", "mp3", "ogg", "flac"}) {
				if hit = index.lookup.find(index.lookup.data, with_extension(p, audio)); hit.found {
					break
				}
			}
		}
		if hit.found {
			r.found, r.external = true, hit
			r.exact_case = hit.exact_case
			r.actual = hit.path
		}
	}
	return
}

// Looks for problems in an indexed project.
analyze :: proc(index: ^Index, options: Options, allocator := context.allocator) -> []Finding {
	context.allocator = allocator
	a := Analysis {
		index    = index,
		options  = options,
		findings = make([dynamic]Finding),
		incoming = make([][dynamic]Incoming, len(index.assets)),
		reached  = make([]bool, len(index.assets)),
		code_named = make([]bool, len(index.assets)),
		code_built = make([]bool, len(index.assets)),
	}
	check_references(&a)
	mark_code_named(&a)
	// A content or library project's assets are there for others to use.
	if wants(&a, .Unused) && index.project_type != "content" && index.project_type != "library" {
		check_unused(&a)
	}
	if wants(&a, .Duplicate) {
		check_duplicates(&a)
	}
	// Other games load a shared project's files: one it does not use itself
	// may be theirs, so nothing goes to the quarantine unless asked.
	if index.shared != "" && !options.quarantine_shared {
		for &f in a.findings {
			if f.fix.kind == .Quarantine {
				f.fix = {}
			}
		}
	}
	check_compiles(&a)
	check_textures(&a)
	check_models(&a)
	check_damping(&a)
	check_scenes(&a)
	check_parsing(&a)
	sort_findings(a.findings[:])
	return a.findings[:]
}

@(private = "file")
wants :: proc(a: ^Analysis, kind: Kind) -> bool {
	return a.options.only == {} || kind in a.options.only
}

@(private = "file")
add :: proc(a: ^Analysis, f: Finding) {
	if !wants(a, f.kind) {
		return
	}
	g := f
	if g.severity == .Unset {
		g.severity = KINDS[f.kind].severity
	}
	append(&a.findings, g)
}

sort_findings :: proc(findings: []Finding) {
	slice.sort_by(findings, proc(x, y: Finding) -> bool {
		if x.severity != y.severity {
			return x.severity < y.severity
		}
		if x.kind != y.kind {
			return x.kind < y.kind
		}
		if x.file != y.file {
			return x.file < y.file
		}
		return x.line < y.line
	})
}

// ---- references ---------------------------------------------------------------------------

@(private = "file")
check_references :: proc(a: ^Analysis) {
	index := a.index
	for &asset, i in index.assets {
		if asset.facts == nil {
			continue
		}
		for ref in asset.facts.refs {
			check_reference(a, i, display_path(index, asset), asset.file, asset.facts, ref)
		}
	}
	for c, i in index.code {
		if c.facts == nil {
			continue
		}
		for ref in c.facts.refs {
			check_reference(a, -1 - i, c.path, c.file, c.facts, ref)
		}
	}
}

@(private = "file")
check_reference :: proc(a: ^Analysis, from: int, shown, file: string, facts: ^File_Facts, ref: Raw_Ref) {
	index := a.index
	code := from < 0
	if is_absolute_reference(ref.text) {
		name := strings.to_lower(base_of(ref.text), context.temp_allocator)
		candidates := candidates_named(index, name, "")
		f := Finding {
			kind     = .Absolute_Path,
			severity = .Error,
			file     = shown,
			absolute = file,
			line     = ref.line,
			ref      = ref.text,
		}
		f.candidates = candidates
		if len(candidates) > 0 {
			f.reason = fmt.aprintf("%s is a path on one machine; s&box looks in its mounts, where %s is %s", ref.text, base_of(ref.text), candidates[0])
			f.fix = repoint_fix(file, ref, candidates[0])
			target := resolve_candidate(index, candidates[0])
			if target >= 0 {
				append(&a.incoming[target], Incoming{from, ref, file})
			}
		} else {
			f.reason = fmt.aprintf("%s is a path on one machine, and no %s is in the project or the install", ref.text, base_of(ref.text))
		}
		add(a, f)
		return
	}
	path, key := normalize_reference(ref.text)
	if extension_of(key) == "" {
		return
	}
	// A glTF names its buffer and images as URIs from its own folder. An asset
	// path in their place would break it, so none is offered.
	beside := !code && index.assets[from].ext == "gltf"
	if beside {
		path = slashpath.join({folder_of(index.assets[from].path), gltf.unescape_uri(path)}, context.temp_allocator)
		key = strings.to_lower(path, context.temp_allocator)
	}
	shader := strings.has_suffix(key, ".shader") || strings.has_suffix(key, ".shader_c") || strings.equal_fold(ref.key, "shader")
	r := resolve(index, path, key)
	if !r.found && shader && !code {
		for name in shader_files(path) {
			if r = resolve(index, name, strings.to_lower(name, context.temp_allocator)); r.found {
				// The engine finds it by this name: there is nothing to correct.
				r.exact_case = true
				break
			}
		}
	}
	if r.found {
		if r.asset >= 0 {
			append(&a.incoming[r.asset], Incoming{from, ref, file})
		}
		if !r.exact_case && r.actual != "" {
			// Resources load through the resource system, which ignores
			// case; a raw file (an image, a font, a style's url()) that code
			// reads goes through the file system, which on Linux does not.
			target_info, target_known := extension_info(extension_of(key))
			raw := !target_known || !target_info.compiles && target_info.type != .Mesh
			breaks := code && raw
			f := Finding {
				kind     = .Case_Mismatch,
				severity = breaks ? .Warning : .Info,
				file     = shown,
				absolute = file,
				line     = ref.line,
				ref      = ref.text,
			}
			if breaks {
				f.reason = fmt.aprintf("%s names %s with other capitals: code reads it through the file system, which on Linux finds no such file", ref.text, r.actual)
			} else {
				f.reason = fmt.aprintf("%s names %s with other capitals: it loads (s&box's compiler and resource system ignore case), but the path breaks anything that reads the file itself on Linux", ref.text, r.actual)
			}
			fixed := case_fixed(path, r.actual)
			if !beside {
				f.fix = repoint_fix(file, ref, fixed)
			}
			f.candidates = slice.clone([]string{fixed})
			if r.asset >= 0 {
				f.preview = index.assets[r.asset].file
			}
			add(a, f)
		}
		return
	}
	f := Finding {
		kind     = shader ? .Missing_Shader : .Missing_Reference,
		severity = .Error,
		file     = shown,
		absolute = file,
		line     = ref.line,
		ref      = ref.text,
	}
	// A file moved: the same name elsewhere, or the same contents (the
	// CRC its compiled file recorded of it).
	name := strings.trim_suffix(strings.to_lower(base_of(path), context.temp_allocator), "_c")
	candidates := candidates_named(index, name, path)
	if by_crc := candidate_by_crc(a, from, key); by_crc != "" {
		ordered := make([dynamic]string)
		append(&ordered, by_crc)
		for c in candidates {
			if c != by_crc {
				append(&ordered, c)
			}
		}
		candidates = ordered[:]
	}
	f.candidates = candidates
	where_text := code ? "code names" : "names"
	switch {
	case len(candidates) > 0:
		f.reason = fmt.aprintf("%s %s, which is not there; the file is at %s", where_text, path, candidates[0])
		if len(candidates) > 1 {
			f.reason = fmt.aprintf("%s %s, which is not there; %d files have its name, the likeliest %s", where_text, path, len(candidates), candidates[0])
		}
		if !beside {
			f.fix = repoint_fix(file, ref, candidates[0])
		}
		if target := resolve_candidate(index, candidates[0]); target >= 0 {
			append(&a.incoming[target], Incoming{from, ref, file})
		}
	case len(facts.packages) > 0:
		f.severity = .Warning
		f.reason = fmt.aprintf("%s %s, which is not in the project or the install; it may be in a cloud package the file uses (%s), which the editor downloads into .sbox/cloud", where_text, path, strings.join(facts.packages, ", ", context.temp_allocator))
	case:
		f.reason = fmt.aprintf("%s %s, which is not in the project, its libraries or the install, and no file has its name", where_text, path)
	}
	if code {
		// Code may make the file itself, or check for it first.
		f.severity = max(f.severity, Severity.Warning)
	}
	if shader && len(candidates) == 0 {
		f.reason = fmt.aprintf("uses the shader %s, which is not in the project or the install", path)
	}
	add(a, f)
}

// The project asset a candidate path is, or -1 (a mounted file).
@(private = "file")
resolve_candidate :: proc(index: ^Index, path: string) -> int {
	_, key := normalize_reference(path)
	if i, ok := index.by_key[key]; ok {
		return i
	}
	return -1
}

// Files named name, in the project first, then the mounts; those whose
// folders end like wanted's first. Asset paths, as references write them.
candidates_named :: proc(index: ^Index, name: string, wanted: string, allocator := context.allocator) -> []string {
	Candidate :: struct {
		path:  string,
		score: int,
	}
	list := make([dynamic]Candidate, context.temp_allocator)
	seen := make(map[string]bool, 8, context.temp_allocator)
	_, wanted_key := normalize_reference(wanted)
	score :: proc(path, wanted: string, own: bool) -> int {
		_, k := normalize_reference(path)
		// Shared trailing folders count most.
		a := strings.split(k, "/", context.temp_allocator)
		b := strings.split(wanted, "/", context.temp_allocator)
		shared := 0
		for shared < min(len(a), len(b)) && a[len(a) - 1 - shared] == b[len(b) - 1 - shared] {
			shared += 1
		}
		return shared * 10 + (own ? 5 : 0)
	}
	if ids, ok := index.by_name[name]; ok {
		for i in ids {
			asset := index.assets[i]
			if index.roots[asset.root].kind != .Project && index.roots[asset.root].kind != .Library {
				continue
			}
			if !seen[asset.key] {
				seen[asset.key] = true
				append(&list, Candidate{asset.path, score(asset.path, wanted_key, true)})
			}
		}
	}
	if index.lookup.named != nil {
		for hit in index.lookup.named(index.lookup.data, name) {
			_, k := normalize_reference(hit.path)
			if !seen[k] {
				seen[k] = true
				append(&list, Candidate{hit.path, score(hit.path, wanted_key, false)})
			}
		}
	}
	slice.sort_by(list[:], proc(x, y: Candidate) -> bool {
		if x.score != y.score {
			return x.score > y.score
		}
		return len(x.path) < len(y.path)
	})
	out := make([]string, len(list), allocator)
	for c, i in list {
		out[i] = strings.clone(c.path, allocator)
	}
	return out
}

// A project file whose CRC is the one the referrer's compiled file
// recorded for the missing path: the same file under another name.
@(private = "file")
candidate_by_crc :: proc(a: ^Analysis, from: int, key: string) -> string {
	index := a.index
	if from < 0 || index.lookup.crc_of == nil {
		return ""
	}
	compiled := index.assets[from].compiled
	if compiled == nil {
		return ""
	}
	want: u32
	for input in compiled.inputs {
		_, k := normalize_reference(input.path)
		if k == key {
			want = input.crc
		}
	}
	if want == 0 {
		return ""
	}
	ext := extension_of(key)
	info, _ := extension_info(ext)
	for asset, i in index.assets {
		if asset.type != info.type || index.roots[asset.root].kind != .Project {
			continue
		}
		if index.lookup.crc_of(index.lookup.data, i) == want {
			return asset.path
		}
	}
	return ""
}

repoint_fix :: proc(file: string, ref: Raw_Ref, to: string) -> Fix {
	if ref.offset < 0 {
		return {}
	}
	edits := make([]Text_Edit, 1)
	edits[0] = {file = file, offset = ref.offset, length = ref.length, old = ref.text, new = repointed(ref.text, "", to)}
	return {kind = .Edit, edits = edits, description = fmt.aprintf("Repoint %s to %s in %s", ref.text, to, base_of(file))}
}

// ---- unused -------------------------------------------------------------------------------

// Asset types that only reach the game through a reference: the ones an
// unreferenced copy of is unused. Scenes, a game's own resources, surfaces
// and clothing are loaded by type or by name; shaders and fonts by code.
@(rodata)
UNUSED_TYPES := bit_set[Asset_Type]{.Model, .Mesh, .Material, .Terrain_Material, .Decal, .Texture, .Image, .Sound, .Audio, .Prefab, .Animgraph, .Animation, .Skeleton, .Particle, .Terrain, .Include}

// The types ResourceLibrary.GetAll<T>() loads every one of.
@(private = "file")
type_of_class :: proc(class: string) -> (type: Asset_Type, ok: bool) {
	switch class {
	case "prefabfile":
		return .Prefab, true
	case "model":
		return .Model, true
	case "material":
		return .Material, true
	case "soundevent", "soundfile":
		return .Sound, true
	case "decaldefinition":
		return .Decal, true
	case "terrainmaterial":
		return .Terrain_Material, true
	case "animationgraph":
		return .Animgraph, true
	case "texture":
		return .Image, true
	}
	return {}, false
}

// Marks the project assets code names: by path, name, folder, the start of
// a name or a pattern, or every resource of its type (code_named, which
// keeps them in use), and those it names other than by a whole path an
// edit can repoint (code_built: code builds the path at run time, so no fix
// can repoint it).
@(private = "file")
mark_code_named :: proc(a: ^Analysis) {
	index := a.index
	// Code: every path, name, folder and pattern its strings make, and how
	// many of each are more than a reference's whole path.
	literals := make(map[string]bool, 1024, context.temp_allocator)
	loose := make(map[string]int, 1024, context.temp_allocator)
	// The start of a name code adds to ("materials/fx/picasso_fx_" + name),
	// by its folder.
	prefixes := make(map[string][dynamic]string, 64, context.temp_allocator)
	globs := make([dynamic]string, context.temp_allocator)
	types: bit_set[Asset_Type]
	for c in index.code {
		if c.facts == nil {
			continue
		}
		for l in c.facts.literals {
			literals[l] = true
			loose[l] += 1
			slash := strings.last_index_byte(l, '/')
			if slash > 0 && len(l) - slash - 1 >= 2 && extension_of(l) == "" {
				folder := l[:slash]
				list, has := &prefixes[folder]
				if !has {
					prefixes[folder] = make([dynamic]string, context.temp_allocator)
					list = &prefixes[folder]
				}
				append(list, l[slash + 1:])
			}
		}
		for ref in c.facts.refs {
			_, key := normalize_reference(ref.text)
			if n, has := loose[key]; has {
				loose[key] = n - 1
			}
		}
		for g in c.facts.globs {
			if strings.has_prefix(g, "type:") {
				if t, ok := type_of_class(g[5:]); ok {
					types += {t}
				}
				continue
			}
			append(&globs, g)
		}
	}
	built := make(map[string]bool, len(loose), context.temp_allocator)
	for l, n in loose {
		if n > 0 {
			built[l] = true
		}
	}
	for asset, i in index.assets {
		if index.roots[asset.root].kind == .Project {
			a.code_named[i] = asset.type in types || code_names(asset, literals, prefixes, globs[:])
			a.code_built[i] = a.code_named[i] && (asset.type in types || code_names(asset, built, prefixes, globs[:]))
		}
	}
}

@(private = "file")
check_unused :: proc(a: ^Analysis) {
	index := a.index
	queue := make([dynamic]int, context.temp_allocator)
	reach :: proc(a: ^Analysis, queue: ^[dynamic]int, i: int) {
		if i >= 0 && !a.reached[i] {
			a.reached[i] = true
			append(queue, i)
		}
	}
	for asset, i in index.assets {
		kind := index.roots[asset.root].kind
		if kind != .Project {
			// A library's assets are its own to keep.
			reach(a, &queue, i)
			continue
		}
		if asset.type not_in UNUSED_TYPES || a.code_named[i] || resource_glob(index, asset) {
			reach(a, &queue, i)
		}
	}
	// What the reached assets reference, and what code and the project
	// settings reference.
	for list, target in a.incoming {
		for inc in list {
			if inc.from < 0 {
				reach(a, &queue, target)
			}
		}
	}
	// Materials named by the meshes reached (ModelDoc finds a mesh's own
	// materials by name).
	stems := make(map[string][dynamic]int, 64, context.temp_allocator)
	for asset, i in index.assets {
		if asset.type == .Material {
			s := stem_of(asset.path)
			list, has := &stems[s]
			if !has {
				stems[s] = make([dynamic]int, context.temp_allocator)
				list = &stems[s]
			}
			append(list, i)
		}
	}
	outgoing := make([][dynamic]int, len(index.assets), context.temp_allocator)
	for list, target in a.incoming {
		for inc in list {
			if inc.from >= 0 {
				append(&outgoing[inc.from], target)
			}
		}
	}
	for len(queue) > 0 {
		i := pop(&queue)
		for t in outgoing[i] {
			reach(a, &queue, t)
		}
		asset := index.assets[i]
		if asset.type == .Mesh && asset.facts != nil {
			for m in asset.facts.materials {
				if list, ok := stems[stem_of(m)]; ok {
					for t in list {
						reach(a, &queue, t)
					}
				}
			}
		}
	}
	for asset, i in index.assets {
		if a.reached[i] {
			continue
		}
		files := make([dynamic]string)
		append(&files, asset.file)
		for s in asset.sidecars {
			append(&files, s)
		}
		f := Finding {
			kind     = .Unused,
			file     = display_path(index, asset),
			absolute = asset.file,
			bytes    = asset.size,
			preview  = asset.file,
			reason   = fmt.aprintf("nothing reaches this %s: no scene, prefab, resource or code names it", ASSET_TYPE_NAMES[asset.type]),
			fix      = {kind = .Quarantine, files = files[:], description = fmt.aprintf("Move %s to the quarantine", asset.path)},
		}
		if len(a.incoming[i]) > 0 {
			f.reason = fmt.aprintf("only unused assets name this %s (%s)", ASSET_TYPE_NAMES[asset.type], base_of(a.incoming[i][0].file))
		}
		add(a, f)
	}
}

// Whether code names an asset: its path, its path without the extension,
// its file name or stem, its folder, the start of its name, or a pattern
// that matches it.
@(private = "file")
code_names :: proc(asset: Asset, literals: map[string]bool, prefixes: map[string][dynamic]string, globs: []string) -> bool {
	key := asset.key
	no_ext := strings.trim_suffix(key, strings.concatenate({".", asset.ext}, context.temp_allocator))
	name := strings.to_lower(base_of(key), context.temp_allocator)
	stem := stem_of(key)
	folder := folder_of(key)
	if literals[key] || literals[no_ext] || literals[name] || literals[stem] || folder != "" && literals[folder] {
		return true
	}
	// A folder named with its trailing slash names what is under it.
	for f := folder; f != ""; f = folder_of(f) {
		if literals[strings.concatenate({f, "/"}, context.temp_allocator)] {
			return true
		}
	}
	if starts, ok := prefixes[folder]; ok {
		for p in starts {
			if strings.has_prefix(name, p) {
				return true
			}
		}
	}
	for g in globs {
		if glob_match(g, key) || glob_match(g, name) {
			return true
		}
	}
	return false
}

// Whether the project's Resources setting ships an asset as a file.
@(private = "file")
resource_glob :: proc(index: ^Index, asset: Asset) -> bool {
	for g in index.resources {
		if glob_match(g, asset.key) {
			return true
		}
	}
	return false
}

// ---- duplicates ---------------------------------------------------------------------------

@(private = "file")
check_duplicates :: proc(a: ^Analysis) {
	index := a.index
	if index.lookup.hash_of == nil {
		return
	}
	Key :: struct {
		size: i64,
		type: Asset_Type,
	}
	groups := make(map[Key][dynamic]int, 256, context.temp_allocator)
	for asset, i in index.assets {
		if index.roots[asset.root].kind != .Project || asset.type not_in UNUSED_TYPES || asset.type == .Prefab || asset.size < 256 {
			continue
		}
		k := Key{asset.size, asset.type}
		list, has := &groups[k]
		if !has {
			groups[k] = make([dynamic]int, context.temp_allocator)
			list = &groups[k]
		}
		append(list, i)
	}
	for _, list in groups {
		if len(list) < 2 {
			continue
		}
		by_hash := make(map[u128][dynamic]int, len(list), context.temp_allocator)
		for i in list {
			h := index.lookup.hash_of(index.lookup.data, i)
			if h == 0 {
				continue
			}
			same, has := &by_hash[h]
			if !has {
				by_hash[h] = make([dynamic]int, context.temp_allocator)
				same = &by_hash[h]
			}
			append(same, i)
		}
		for _, same in by_hash {
			if len(same) < 2 {
				continue
			}
			// A copy code names, one the project ships as a file (its
			// Resources: something loads it by path), or one with a reference
			// no edit reaches stays where it is: moving it breaks what loads
			// it. Keep such a copy, then the most referenced, then the
			// shortest path.
			pinned :: proc(a: ^Analysis, i: int) -> bool {
				if a.code_built[i] || resource_glob(a.index, a.index.assets[i]) {
					return true
				}
				for inc in a.incoming[i] {
					if inc.ref.offset < 0 {
						return true
					}
				}
				return false
			}
			keep := same[0]
			for i in same[1:] {
				pi, pk := pinned(a, i), pinned(a, keep)
				ni, nk := len(a.incoming[i]), len(a.incoming[keep])
				better := pi && !pk || pi == pk && (ni > nk || ni == nk && (len(index.assets[i].path) < len(index.assets[keep].path) || len(index.assets[i].path) == len(index.assets[keep].path) && index.assets[i].path < index.assets[keep].path))
				if better {
					keep = i
				}
			}
			kept := index.assets[keep]
			for i in same {
				if i == keep {
					continue
				}
				dup := index.assets[i]
				f := Finding {
					kind     = .Duplicate,
					file     = display_path(index, dup),
					absolute = dup.file,
					bytes    = dup.size,
					preview  = dup.file,
					reason   = fmt.aprintf("the same bytes as %s (%s); %s", kept.path, size_text(dup.size), references_text(len(a.incoming[i]))),
				}
				f.candidates = slice.clone([]string{kept.path})
				if pinned(a, i) {
					why := "a reference to it is not one an edit can change"
					if a.code_built[i] {
						why = "code names it or builds its path"
					} else if resource_glob(index, dup) {
						why = "the project ships it as a file (Resources), for code that loads it by path"
					}
					f.reason = len(a.incoming[i]) == 0 ? fmt.aprintf("the same bytes as %s (%s); no file names its path, but %s, so it stays where it is", kept.path, size_text(dup.size), why) : fmt.aprintf("%s; %s, so it stays where it is", f.reason, why)
					add(a, f)
					continue
				}
				// Every reference is repointed to the kept copy in the same
				// change, so nothing names the moved one.
				edits := make([dynamic]Text_Edit)
				for inc in a.incoming[i] {
					append(&edits, Text_Edit{file = inc.file, offset = inc.ref.offset, length = inc.ref.length, old = inc.ref.text, new = repointed(inc.ref.text, dup.path, kept.path)})
				}
				files := make([dynamic]string)
				append(&files, dup.file)
				for s in dup.sidecars {
					append(&files, s)
				}
				description := len(edits) == 0 ? fmt.aprintf("Move %s to the quarantine (the same bytes as %s)", dup.path, kept.path) : fmt.aprintf("Repoint %s to %s and move %s to the quarantine", references_text(len(edits)), kept.path, dup.path)
				f.fix = {kind = .Quarantine, edits = edits[:], files = files[:], description = description}
				add(a, f)
			}
		}
	}
}

// A reference rewritten from one asset path to another, keeping how it was
// written (a leading slash, the _c suffix).
@(private = "file")
repointed :: proc(text, from, to: string) -> string {
	lead := strings.has_prefix(text, "/") ? "/" : ""
	lower := strings.to_lower(text, context.temp_allocator)
	compiled := strings.has_suffix(lower, "_c") && !strings.has_suffix(strings.to_lower(from, context.temp_allocator), "_c") && !strings.has_suffix(strings.to_lower(to, context.temp_allocator), "_c")
	return strings.concatenate({lead, to, compiled ? "_c" : ""})
}

// The fix for a reference that names a file with other capitals: the file's
// own path, with the reference's extension where the file is its source (a
// sound's .vsnd made from a .wav).
@(private = "file")
case_fixed :: proc(reference, actual: string) -> string {
	plain := strings.trim_suffix(strings.trim_suffix(reference, "_c"), "_C")
	if extension_of(plain) == extension_of(actual) {
		return strings.clone(actual)
	}
	dot := strings.last_index_byte(plain, '.')
	return strings.concatenate({strings.trim_suffix(actual, actual[strings.last_index_byte(actual, '.'):]), strings.to_lower(plain[dot:], context.temp_allocator)})
}

@(private = "file")
references_text :: proc(n: int) -> string {
	switch n {
	case 0:
		return "nothing references it"
	case 1:
		return "1 reference"
	}
	return fmt.tprintf("%d references", n)
}

size_text :: proc(bytes: i64) -> string {
	switch {
	case bytes >= 1 << 30:
		return fmt.tprintf("%.1f GB", f64(bytes) / f64(1 << 30))
	case bytes >= 1 << 20:
		return fmt.tprintf("%.1f MB", f64(bytes) / f64(1 << 20))
	case bytes >= 1 << 10:
		return fmt.tprintf("%.0f KB", f64(bytes) / f64(1 << 10))
	}
	return fmt.tprintf("%d bytes", bytes)
}

// ---- compiles -----------------------------------------------------------------------------

// Whether the editor compiles a project asset into a _c file beside it:
// what s&box compiles, and a game's own resource where the project has
// compiled files of its extension. Audio compiles from the .sound naming it.
compiles :: proc(index: ^Index, asset: Asset) -> bool {
	if index.roots[asset.root].kind != .Project || asset.facts == nil {
		return false
	}
	info, known := extension_info(asset.ext)
	if known {
		return info.compiles && info.type != .Audio
	}
	return asset.type == .Game_Resource && index.compiled_extensions[asset.ext]
}

@(private = "file")
check_compiles :: proc(a: ^Analysis) {
	index := a.index
	// A project never opened in the editor (a fresh clone) has nothing
	// compiled: one finding for all of it.
	compilable, compiled := 0, 0
	for asset in index.assets {
		if compiles(index, asset) {
			compilable += 1
			compiled += asset.compiled != nil ? 1 : 0
		}
	}
	if compilable > 0 && compiled == 0 {
		files := make([dynamic]string)
		for asset in index.assets {
			if compiles(index, asset) {
				append(&files, asset.file)
			}
		}
		add(a, Finding {
			kind     = .Not_Compiled,
			file     = "Assets",
			absolute = index.project_dir,
			reason   = fmt.aprintf("none of the project's %d compiled assets has been compiled: the editor compiles them when the project opens", compilable),
			fix      = {kind = .Compile, files = files[:], description = fmt.aprintf("Compile %d assets", compilable)},
		})
	}
	for asset, i in index.assets {
		if !compiles(index, asset) {
			continue
		}
		shown := display_path(index, asset)
		if result, ran := index.compile_results[asset.key]; ran && !result.ok {
			add(a, Finding {
				kind     = .Compile_Failed,
				severity = .Error,
				file     = shown,
				absolute = asset.file,
				line     = result.line,
				preview  = asset.file,
				reason   = fmt.aprintf("%s could not compile it: %s", result.compiler, result.message),
				fix      = {kind = .Compile, files = slice.clone([]string{asset.file}), description = fmt.aprintf("Compile %s again", asset.path)},
			})
			continue
		}
		compile_fix := Fix{kind = .Compile, files = slice.clone([]string{asset.file}), description = fmt.aprintf("Compile %s", asset.path)}
		if asset.compiled == nil {
			if compiled == 0 {
				continue
			}
			add(a, Finding {
				kind     = .Not_Compiled,
				file     = shown,
				absolute = asset.file,
				preview  = asset.file,
				reason   = "has no compiled file beside it: the editor compiles it when the project opens, or it failed to compile",
				fix      = compile_fix,
			})
			continue
		}
		if asset.compiled.compiled_error != "" {
			add(a, Finding {
				kind     = .Stale_Compile,
				file     = shown,
				absolute = asset.file,
				reason   = fmt.aprintf("its compiled file cannot be read (%s)", asset.compiled.compiled_error),
				fix      = compile_fix,
			})
			continue
		}
		if changed := changed_input(a, i); changed != "" {
			add(a, Finding {
				kind     = .Stale_Compile,
				file     = shown,
				absolute = asset.file,
				preview  = asset.file,
				reason   = fmt.aprintf("its compiled file was made from an older %s", changed),
				fix      = compile_fix,
			})
		}
	}
}

// The first project file a compiled file was made from that changed since:
// newer than the compiled file, and its CRC not the one recorded.
@(private = "file")
changed_input :: proc(a: ^Analysis, i: int) -> string {
	index := a.index
	asset := index.assets[i]
	compiled := asset.compiled
	for input in compiled.inputs {
		_, k := normalize_reference(input.path)
		j, ok := index.by_key[k]
		if !ok || input.crc == 0 {
			continue
		}
		source := index.assets[j]
		if source.modified <= compiled.modified || index.lookup.crc_of == nil {
			continue
		}
		if index.lookup.crc_of(index.lookup.data, j) != input.crc {
			return source.path
		}
	}
	return ""
}

// ---- textures -----------------------------------------------------------------------------

// How an image is used: by materials (in which slots), by models through
// them, by UI code, by a texture generator.
@(private = "file")
Image_Use :: struct {
	slots:      [dynamic]string,
	materials:  [dynamic]int,
	ui:         bool,
	generators: [dynamic]Generator_Use,
	// The largest bounds of a model it is drawn on (inches), whether a
	// first-person or skinned model is among them, and whether its material
	// is shared (by three models or more, or a scene's meshes): tiled.
	model_size: f32,
	first_person: bool,
	shared:     bool,
	header:     Texture_Header,
	has_header: bool,
}

@(private = "file")
Generator_Use :: struct {
	asset:     int,
	generator: Texture_Generator,
}

@(private = "file")
is_color_slot :: proc(key: string) -> bool {
	k := strings.to_lower(key, context.temp_allocator)
	return k == "texturecolor" || k == "g_tcolor" || k == "albedoimage" || strings.has_suffix(k, "colortexture")
}

@(private = "file")
is_normal_slot :: proc(key: string) -> bool {
	k := strings.to_lower(key, context.temp_allocator)
	return strings.contains(k, "normal")
}

@(private = "file")
check_textures :: proc(a: ^Analysis) {
	index := a.index
	uses := make(map[int]^Image_Use, 64, context.temp_allocator)
	use_of :: proc(uses: ^map[int]^Image_Use, i: int) -> ^Image_Use {
		u := uses[i]
		if u == nil {
			u = new(Image_Use, context.temp_allocator)
			u.slots = make([dynamic]string, context.temp_allocator)
			u.materials = make([dynamic]int, context.temp_allocator)
			u.generators = make([dynamic]Generator_Use, context.temp_allocator)
			uses[i] = u
		}
		return u
	}
	for list, target in a.incoming {
		if index.assets[target].type != .Image {
			continue
		}
		for inc in list {
			u := use_of(&uses, target)
			if inc.from < 0 {
				u.ui = true
				continue
			}
			from := index.assets[inc.from]
			if from.type == .Material || from.type == .Terrain_Material {
				append(&u.slots, inc.ref.key)
				append(&u.materials, inc.from)
			}
		}
	}
	// Texture generators (.vtex, decals, clothing icons) and their images.
	for asset, i in index.assets {
		if asset.facts == nil {
			continue
		}
		for g in asset.facts.generators {
			_, k := normalize_reference(g.file_path)
			if j, ok := index.by_key[k]; ok {
				append(&use_of(&uses, j).generators, Generator_Use{i, g})
			}
		}
	}
	// Compiled textures: what each was made from.
	for asset in index.assets {
		if asset.compiled == nil || asset.compiled.texture.width == 0 {
			continue
		}
		for input in asset.compiled.inputs {
			_, k := normalize_reference(input.path)
			if j, ok := index.by_key[k]; ok && index.assets[j].type == .Image {
				u := use_of(&uses, j)
				u.header, u.has_header = asset.compiled.texture, true
			}
		}
	}
	// The models each material is drawn on, and the materials scenes and
	// prefabs draw meshes with directly (tiled over them).
	Material_Use :: struct {
		size:         f32,
		models:       int,
		first_person: bool,
		shared:       bool,
	}
	material_use := make(map[int]Material_Use, 64, context.temp_allocator)
	for list, target in a.incoming {
		if index.assets[target].type != .Material {
			continue
		}
		mu := Material_Use{}
		for inc in list {
			if inc.from < 0 {
				continue
			}
			from := index.assets[inc.from]
			if from.type == .Scene || from.type == .Prefab || from.type == .Map {
				mu.shared = true
				continue
			}
			if from.type != .Model || from.compiled == nil || !from.compiled.model.read {
				continue
			}
			mu.models += 1
			mu.size = max(mu.size, linear_size(from.compiled.model.size))
			lower := from.key
			mu.first_person ||= from.compiled.model.skinned || strings.contains(lower, "weapon") || strings.contains(lower, "viewmodel") || strings.contains(lower, "first_person") || strings.has_prefix(base_of(lower), "v_")
		}
		mu.shared ||= mu.models >= 3 || strings.contains(index.assets[target].key, "trim") || strings.contains(index.assets[target].key, "tile")
		material_use[target] = mu
	}
	for _, u in uses {
		for m in u.materials {
			mu := material_use[m]
			u.model_size = max(u.model_size, mu.size)
			u.first_person ||= mu.first_person
			u.shared ||= mu.shared
		}
	}
	keys := make([dynamic]int, 0, len(uses), context.temp_allocator)
	for k in uses {
		append(&keys, k)
	}
	slice.sort(keys[:])
	for i in keys {
		texture_findings(a, i, uses[i])
	}
}

// The surface a model's texture covers, as a box of its size: its square
// root, metres.
@(private = "file")
linear_size :: proc(size: [3]f32) -> f32 {
	m := size * 0.0254
	area := 2 * (m.x * m.y + m.y * m.z + m.z * m.x)
	return math.sqrt(max(area, 1e-6))
}

@(private = "file")
SIZES := [?]int{512, 1024, 2048, 4096}

@(private = "file")
texture_findings :: proc(a: ^Analysis, i: int, u: ^Image_Use) {
	index := a.index
	asset := index.assets[i]
	facts := asset.facts
	if facts == nil || facts.width == 0 {
		return
	}
	shown := display_path(index, asset)
	long := max(facts.width, facts.height)
	on_models := len(u.materials) > 0
	normal := false
	for s in u.slots {
		normal ||= is_normal_slot(s)
	}
	pixels := normal ? "normal" : "color"
	for s in u.slots {
		if !is_color_slot(s) && !is_normal_slot(s) {
			pixels = "linear"
		}
	}

	// Larger than its use needs.
	want := 0
	why := ""
	if on_models && u.model_size > 0 && !u.shared {
		target := a.options.texel_density > 0 ? a.options.texel_density : OVERSIZE_TARGET
		if u.first_person {
			target *= 2
		}
		// A typical unwrap fills 70% of the texture.
		need := target * u.model_size / math.sqrt(f32(0.7))
		want = 4096
		for s in SIZES {
			if f32(s) >= need {
				want = s
				break
			}
		}
		why = fmt.aprintf("%d x %d on a model about %.1f m across (%.0f px per metre at most); %d gives %.0f", facts.width, facts.height, u.model_size, f32(long) * math.sqrt(f32(0.7)) / u.model_size, want, f32(want) * math.sqrt(f32(0.7)) / u.model_size)
	} else if u.ui && !on_models {
		icon := strings.contains(asset.key, "icon")
		want = icon ? 512 : 2048
		why = fmt.aprintf("%d x %d used by the UI; %s", facts.width, facts.height, icon ? "an icon is drawn at most a few hundred pixels across" : "no screen shows more than 2048 of it")
	}
	// A model's 1K texture is never worth a finding; a UI image's is.
	smallest := on_models ? 2048 : 1024
	if want > 0 && long >= smallest && long >= want * 2 {
		f := Finding {
			kind     = .Oversized_Texture,
			file     = shown,
			absolute = asset.file,
			preview  = asset.file,
			bytes    = asset.size,
			reason   = why,
		}
		f.fix = downscale_fix(a, i, u, want, pixels)
		add(a, f)
	}

	// Kept uncompressed, or without mips.
	if !u.ui || on_models {
		for g in u.generators {
			gen_asset := index.assets[g.asset]
			if (g.generator.lossless || is_uncompressed_name(g.generator.format)) && long >= 1024 {
				w, h := facts.width, facts.height
				if limit := g.generator.max_size; limit > 0 && long > limit {
					w, h = w * limit / long, h * limit / long
				}
				// RGBA8 with its mips: four bytes a pixel, a third more.
				bytes := i64(w) * i64(h) * 4 * 4 / 3
				f := Finding {
					kind     = .Uncompressed_Texture,
					file     = display_path(index, gen_asset),
					absolute = gen_asset.file,
					preview  = asset.file,
					bytes    = bytes,
					reason   = fmt.aprintf("makes %s (%d x %d) %s: %s of video memory where BC7 takes a quarter", asset.path, w, h, g.generator.lossless ? "lossless" : g.generator.format, size_text(bytes)),
				}
				f.fix = generator_fix(gen_asset.file, g.generator, false)
				add(a, f)
			}
			if strings.has_prefix(strings.to_upper(g.generator.format, context.temp_allocator), "PNG") && long > 256 {
				f := Finding {
					kind     = .No_Mips,
					file     = display_path(index, gen_asset),
					absolute = gen_asset.file,
					preview  = asset.file,
					reason   = fmt.aprintf("makes %s as %s, which has one mip level: it shimmers at a distance and costs full bandwidth", asset.path, g.generator.format),
				}
				f.fix = generator_fix(gen_asset.file, g.generator, true)
				add(a, f)
			}
		}
		if u.has_header && len(u.generators) == 0 && on_models {
			h := u.header
			if texture_format_uncompressed(h.format) && max(h.width, h.height) >= 1024 {
				add(a, Finding {
					kind     = .Uncompressed_Texture,
					file     = shown,
					absolute = asset.file,
					preview  = asset.file,
					reason   = fmt.aprintf("compiled as %v (%d x %d): %s of video memory", h.format, h.width, h.height, size_text(i64(h.width) * i64(h.height) * 4 * 4 / 3)),
				})
			}
			if h.mips <= 1 && max(h.width, h.height) > 256 && h.flags & 0x30 == 0 {
				add(a, Finding {
					kind     = .No_Mips,
					file     = shown,
					absolute = asset.file,
					preview  = asset.file,
					reason   = fmt.aprintf("compiled with one mip level (%d x %d): it shimmers at a distance", h.width, h.height),
				})
			}
		}
	}

	// A normal map in a colour slot.
	if index.lookup.looks_normal != nil {
		for s, k in u.slots {
			if !is_color_slot(s) || !name_says_normal(asset.key) {
				continue
			}
			if !index.lookup.looks_normal(index.lookup.data, i) {
				continue
			}
			material := index.assets[u.materials[k]]
			f := Finding {
				kind     = .Normal_As_Color,
				file     = display_path(index, material),
				absolute = material.file,
				preview  = asset.file,
				ref      = asset.path,
				reason   = fmt.aprintf("puts %s, a normal map by its pixels, in %s: the surface shows its blue and purple instead of its bumps", asset.path, s),
			}
			f.fix = move_slot_fix(material, asset.key)
			add(a, f)
		}
	}
}

@(private = "file")
is_uncompressed_name :: proc(format: string) -> bool {
	f := strings.to_upper(format, context.temp_allocator)
	return f == "RGBA8888" || f == "BGRA8888" || f == "RGBA16161616F" || f == "RGBA16161616" || f == "RGBA32323232F" || strings.has_prefix(f, "PNG_RGBA")
}

@(private = "file")
name_says_normal :: proc(key: string) -> bool {
	stem := stem_of(key)
	return strings.contains(stem, "normal") || strings.contains(stem, "_nrm") || strings.has_suffix(stem, "_n") || strings.has_suffix(stem, "_nm")
}

// Downscaling an image: its texture generators' MaxSize where it has some,
// else the image itself.
@(private = "file")
downscale_fix :: proc(a: ^Analysis, i: int, u: ^Image_Use, size: int, pixels: string) -> Fix {
	asset := a.index.assets[i]
	if len(u.generators) > 0 && len(u.materials) == 0 {
		edits := make([dynamic]Text_Edit)
		for g in u.generators {
			gen := g.generator
			file := a.index.assets[g.asset].file
			if gen.max_size_span[0] >= 0 {
				append(&edits, Text_Edit{file = file, offset = gen.max_size_span[0], length = gen.max_size_span[1], old = fmt.aprintf("%d", gen.max_size), new = fmt.aprintf("%d", size)})
			} else {
				append(&edits, insert_member(file, gen, fmt.aprintf("\"MaxSize\": %d", size)))
			}
		}
		return {kind = .Edit, edits = edits[:], size = size, description = fmt.aprintf("Set MaxSize %d for %s", size, asset.path)}
	}
	return {kind = .Downscale, files = slice.clone([]string{asset.file}), size = size, pixels = strings.clone(pixels), description = fmt.aprintf("Downscale %s to %d", asset.path, size)}
}

// An edit that adds a member at the start of a generator's data object.
@(private = "file")
insert_member :: proc(file: string, gen: Texture_Generator, member: string) -> Text_Edit {
	return {file = file, offset = gen.data_offset + 1, length = 0, old = "", new = strings.concatenate({member, ","})}
}

// Compressing a generated texture (and giving it mips): no Lossless, no
// FormatOverride, so s&box picks a block-compressed format.
@(private = "file")
generator_fix :: proc(file: string, gen: Texture_Generator, mips: bool) -> Fix {
	edits := make([dynamic]Text_Edit)
	if gen.lossless && gen.lossless_span[0] >= 0 {
		append(&edits, Text_Edit{file = file, offset = gen.lossless_span[0], length = gen.lossless_span[1], old = "true", new = "false"})
	}
	if gen.format != "" && gen.format_span[0] >= 0 {
		append(&edits, Text_Edit{file = file, offset = gen.format_span[0], length = gen.format_span[1], old = strings.concatenate({"\"", gen.format, "\""}), new = "null"})
	}
	if len(edits) == 0 {
		return {}
	}
	return {kind = .Edit, edits = edits[:], description = fmt.aprintf("%s %s in %s", mips ? "Give mips to" : "Compress", base_of(gen.file_path), base_of(file))}
}

// Moving a normal map from a material's colour slot to its normal slot:
// the key is renamed, when the material has no normal map of its own.
@(private = "file")
move_slot_fix :: proc(material: Asset, image_key: string) -> Fix {
	if material.facts == nil {
		return {}
	}
	color: Raw_Ref
	found := false
	for ref in material.facts.refs {
		_, k := normalize_reference(ref.text)
		if is_normal_slot(ref.key) {
			return {}
		}
		if is_color_slot(ref.key) && k == image_key {
			color, found = ref, true
		}
	}
	if !found || color.key_offset < 0 {
		return {}
	}
	edits := make([]Text_Edit, 1)
	edits[0] = {file = material.file, offset = color.key_offset, length = len(color.key), old = color.key, new = "TextureNormal"}
	return {kind = .Edit, edits = edits, description = fmt.aprintf("Move %s to TextureNormal in %s", base_of(color.text), base_of(material.file))}
}

// ---- models -------------------------------------------------------------------------------

@(private = "file")
check_models :: proc(a: ^Analysis) {
	index := a.index
	for asset, i in index.assets {
		if asset.type != .Model || index.roots[asset.root].kind != .Project || asset.compiled == nil || !asset.compiled.model.read {
			continue
		}
		// Only what a scene, prefab or code places.
		if len(a.incoming[i]) == 0 {
			continue
		}
		m := asset.compiled.model
		shown := display_path(index, asset)
		if m.lods <= 1 && m.triangles >= LOD_TRIANGLES {
			add(a, Finding {
				kind     = .No_Lods,
				file     = shown,
				absolute = asset.file,
				preview  = asset.file,
				reason   = fmt.aprintf("%d triangles at every distance: levels of detail draw a fraction of them far away (toolgun lod)", m.triangles),
				fix      = {kind = .Lod, files = slice.clone([]string{asset.file}), levels = true, description = fmt.aprintf("Make levels of detail for %s", asset.path)},
			})
		}
		if !m.collision && !m.skinned {
			add(a, Finding {
				kind     = .No_Collision,
				file     = shown,
				absolute = asset.file,
				preview  = asset.file,
				reason   = "has no collision: players and physics pass through it (toolgun lod --no-lods)",
				fix      = {kind = .Lod, files = slice.clone([]string{asset.file}), collision = true, description = fmt.aprintf("Make collision for %s", asset.path)},
			})
		}
	}
}

// Bodies with a high linear_damping: a drag against the world, so a thrown one
// stops in the air and one lying on something that moves stays behind.
@(private = "file")
check_damping :: proc(a: ^Analysis) {
	index := a.index
	for asset in index.assets {
		if (asset.type != .Model && asset.type != .Include) || asset.facts == nil || index.roots[asset.root].kind != .Project {
			continue
		}
		dragged := asset.facts.source.dragged
		if len(dragged) == 0 {
			continue
		}
		names := make([dynamic]string, context.temp_allocator)
		edits := make([]Text_Edit, len(dragged))
		for b, i in dragged {
			if i < 3 {
				append(&names, fmt.tprintf("%s %s", b.key != "" ? b.key : "the whole model", b.text))
			}
			edits[i] = {file = asset.file, offset = b.offset, length = b.length, old = b.text, new = "0.0"}
		}
		if len(dragged) > len(names) {
			append(&names, fmt.tprintf("%d more", len(dragged) - len(names)))
		}
		add(a, Finding {
			kind     = .High_Damping,
			file     = display_path(index, asset),
			absolute = asset.file,
			preview  = asset.file,
			line     = dragged[0].line,
			reason   = fmt.aprintf("linear_damping slows its bodies against the world (%s): thrown they stop in the air, and lying on a moving platform they stay behind. s&box's own ragdolls have none", strings.join(names[:], ", ", context.temp_allocator)),
			fix      = {kind = .Edit, edits = edits, description = fmt.aprintf("Set linear_damping to 0 on %d %s of %s", len(dragged), len(dragged) == 1 ? "body" : "bodies", asset.path)},
		})
	}
}

// ---- scenes -------------------------------------------------------------------------------

@(private = "file")
check_scenes :: proc(a: ^Analysis) {
	index := a.index
	for asset in index.assets {
		if (asset.type != .Scene && asset.type != .Prefab) || asset.facts == nil || index.roots[asset.root].kind != .Project {
			continue
		}
		s := asset.facts.scene
		if asset.size < HUGE_SCENE_BYTES && s.objects < HUGE_SCENE_OBJECTS && s.embedded_bytes < HUGE_SCENE_EMBEDDED {
			continue
		}
		parts := make([dynamic]string, context.temp_allocator)
		append(&parts, fmt.tprintf("%s, %d objects, %d components", size_text(asset.size), s.objects, s.components))
		if s.embedded_bytes > 0 {
			append(&parts, fmt.tprintf("%s of it data written into the file (%d meshes); a model file each loads and saves faster", size_text(i64(s.embedded_bytes)), s.embedded_meshes))
		}
		if s.objects >= HUGE_SCENE_OBJECTS {
			append(&parts, "prefabs or a map would hold the repeated objects")
		}
		add(a, Finding {
			kind     = .Huge_Scene,
			file     = display_path(index, asset),
			absolute = asset.file,
			bytes    = asset.size,
			reason   = strings.join(parts[:], "; "),
		})
	}
}

// ---- parsing ------------------------------------------------------------------------------

@(private = "file")
check_parsing :: proc(a: ^Analysis) {
	index := a.index
	for asset in index.assets {
		if asset.facts == nil || asset.facts.parse_error == "" || index.roots[asset.root].kind != .Project {
			continue
		}
		f := Finding {
			kind     = .Parse_Error,
			severity = .Error,
			file     = display_path(index, asset),
			absolute = asset.file,
			line     = asset.facts.parse_line,
			reason   = strings.clone(asset.facts.parse_error),
		}
		if asset.facts.format == .Kv1 {
			// The engine's reader takes a material with unclosed blocks.
			f.severity = .Warning
			f.reason = fmt.aprintf("%s; s&box reads it anyway, other tools may not", asset.facts.parse_error)
		}
		add(a, f)
	}
	for c in index.code {
		if c.facts == nil || c.facts.parse_error == "" || c.facts.format != .Json {
			continue
		}
		add(a, Finding{kind = .Parse_Error, severity = .Error, file = c.path, absolute = c.file, line = c.facts.parse_line, reason = strings.clone(c.facts.parse_error)})
	}
}
