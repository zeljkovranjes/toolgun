package usecases

import "base:runtime"
import "core:fmt"
import "core:hash"
import "core:hash/xxhash"
import "core:mem/virtual"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

import "../domain"
import ac "../domain/assetcheck"
import "../formats/dmx"
import "../formats/fbx"
import "../formats/texture"
import mat "../domain/material"

// Asset check: an s&box project's files read in parallel (or taken from the
// cache of the last check where a file kept its size and time), their
// references resolved against the project, its libraries, its parent game,
// its cloud downloads and the install, and the domain's checks run on what
// was found. The engine's compiler can compile what is stale first.

Asset_Check_Compile :: enum u8 {
	// Compiled files are read as they are.
	Off,
	// What is stale or not compiled is compiled first.
	Changed,
	// Every asset is compiled.
	All,
}

Asset_Check_Request :: struct {
	// A .sbproj or project folder, or a .vmdl when checking a contract.
	path:     string,
	contract: string,
	// The install the project's mounts are read from ("" for none).
	engine:   string,
	options:  ac.Options,
	compile:  Asset_Check_Compile,
	// Read every file again, as if there were no cache.
	no_cache: bool,
	threads:  int,
}

Asset_Check_Report :: struct {
	sbproj:          string,
	model, contract: string,
	project_dir:     string,
	title:           string,
	index:           ^ac.Index,
	findings:        []ac.Finding,
	// Files indexed, read this time, taken from the cache; their bytes.
	files:           int,
	read:            int,
	cached:          int,
	bytes:           i64,
	// The compiler used (contentworker, editor) and how many it compiled.
	compiler:        string,
	compiled:        int,
	compile_seconds: f64,
	scan_seconds:    f64,
	analyze_seconds: f64,
	seconds:         f64,
	notes:           [dynamic]string,
	// Whether the quarantine was asked for in a shared project (its index's
	// shared says why it is one).
	quarantine_shared: bool,
	// What the lookups behind the index hold (the mounts' files).
	lookup:          ^Asset_Lookup,
	arena:           ^virtual.Arena,
	// The arenas the reading threads put facts in.
	fact_arenas:     []^virtual.Arena,
}

// The memory a report lives in, freed with it.
asset_check_free :: proc(report: ^Asset_Check_Report) {
	for a in report.fact_arenas {
		virtual.arena_destroy(a)
		free(a, runtime.heap_allocator())
	}
	if report.arena != nil {
		arena := report.arena
		virtual.arena_destroy(arena)
		free(arena, runtime.heap_allocator())
	}
	report^ = {}
}

// Checks a project.
asset_check :: proc(s: Services, request: Asset_Check_Request, progress: ^Progress = nil) -> (report: Asset_Check_Report, error: string) {
	arena := new(virtual.Arena, runtime.heap_allocator())
	if virtual.arena_init_growing(arena) != nil {
		free(arena, runtime.heap_allocator())
		return {}, "out of memory"
	}
	report.arena = arena
	context.allocator = virtual.arena_allocator(arena)
	start := time.tick_now()
	if request.contract != "" {
		error = asset_contract_check(s, request, &report, progress)
		report.seconds = time.duration_seconds(time.tick_since(start))
		return
	}

	scan, settings, walk_error := asset_index_walk(s, request, &report, code = true)
	if walk_error != "" {
		return report, walk_error
	}
	index, roots := report.index, report.index.roots
	if !asset_index_facts(s, &scan, request, &report, nil, progress) {
		return report, "Cancelled"
	}
	report.scan_seconds = time.duration_seconds(time.tick_since(start))

	lookup := new(Asset_Lookup)
	lookup.s = s
	lookup.index = index
	lookup.roots = roots
	lookup.listings = make(map[string][]Entry, 256)
	report.lookup = lookup
	index.lookup = {
		find         = lookup_find,
		named        = lookup_named,
		crc_of       = lookup_crc,
		hash_of      = lookup_hash,
		looks_normal = lookup_normal,
		data         = lookup,
	}

	analyze_start := time.tick_now()
	report.findings = ac.analyze(index, request.options)
	report.analyze_seconds = time.duration_seconds(time.tick_since(analyze_start))

	if request.compile != .Off {
		files := make([dynamic]string)
		for f in report.findings {
			if f.kind == .Not_Compiled || f.kind == .Stale_Compile || request.compile == .All {
				for file in f.fix.files {
					append(&files, file)
				}
			}
		}
		if request.compile == .All {
			clear(&files)
			for a in index.assets {
				if ac.compiles(index, a) {
					append(&files, a.file)
				}
			}
		}
		if len(files) > 0 {
			compile_start := time.tick_now()
			compiler, results, compile_error := asset_compile(s, request.engine, report.project_dir, settings, roots, files[:], request.threads, progress)
			report.compile_seconds = time.duration_seconds(time.tick_since(compile_start))
			report.compiler = compiler
			if compile_error != "" {
				append(&report.notes, compile_error)
			}
			for r in results {
				_, key := ac.normalize_reference(asset_key_of(index, r.file))
				index.compile_results[key] = r.result
				report.compiled += 1
			}
			// The compiled files as they are now.
			refresh_compiled(&scan, results)
			report.findings = ac.analyze(index, request.options)
		}
	}
	plan_image_references(&report)
	cache_save(s, &scan)
	report.seconds = time.duration_seconds(time.tick_since(start))
	return report, ""
}

// Walks a project's files into an index, without reading them: its own and
// its libraries' assets and, with code, what its code and settings name.
@(private)
asset_index_walk :: proc(s: Services, request: Asset_Check_Request, report: ^Asset_Check_Report, code: bool) -> (scan: Scan_State, settings: domain.Project_Settings, error: string) {
	sbproj, find_error, found := find_project(s, request.path)
	if !found {
		error = find_error
		return
	}
	project, load_error, loaded := load_project(s, sbproj)
	if !loaded {
		error = load_error
		return
	}
	settings = domain.project_settings(project)
	report.sbproj = sbproj
	report.project_dir = forward(project.directory)
	report.title = settings.title
	report.notes = make([dynamic]string)

	index := new(ac.Index)
	index.project_dir = report.project_dir
	index.by_key = make(map[string]int, 4096)
	index.by_name = make(map[string][dynamic]int, 4096)
	index.compiled_only = make(map[string]string, 256)
	index.compiled_extensions = make(map[string]bool, 16)
	index.project_type = strings.to_lower(settings.type)
	index.shared = asset_check_shared(s, report.project_dir, settings, request.engine)
	report.quarantine_shared = request.options.quarantine_shared
	index.extensions = make(map[string]bool, 16)
	index.compile_results = make(map[string]ac.Compile_Result, 16)
	index.assets = make([dynamic]ac.Asset, 0, 4096)
	index.code = make([dynamic]ac.Code_File, 0, 512)
	report.index = index

	roots := asset_check_roots(s, project, settings, request.engine)
	index.roots = roots[:]
	resources := domain.string_member(project.config, "Resources")
	globs := make([dynamic]string)
	for line in strings.split_lines(resources, context.temp_allocator) {
		for part in strings.split(line, ";", context.temp_allocator) {
			if p := strings.trim_space(part); p != "" {
				_, key := ac.normalize_reference(p)
				append(&globs, strings.clone(key))
			}
		}
	}
	index.resources = globs[:]

	// Every file of the project's own roots and its code.
	scan = {s = s, index = index}
	scan.walked = make([dynamic]string)
	scan.compiled = make(map[string]Compiled_File, 1024)
	scan.sidecars = make(map[string][dynamic]string, 1024)
	for root, i in roots {
		if root.kind == .Project || root.kind == .Library {
			walk_assets(&scan, i, root.folder, "")
			append(&scan.walked, root.folder)
		}
	}
	if code {
		for folder in code_folders(s, report.project_dir) {
			walk_code(&scan, folder)
			append(&scan.walked, folder)
		}
		// The project's settings name its startup scene; ProjectSettings' files
		// name what the game loads by its settings.
		add_code(&scan, forward(sbproj))
		if settings_dir := forward(join({report.project_dir, "ProjectSettings"})); s.files.kind(settings_dir) == .Directory {
			walk_code(&scan, settings_dir)
			append(&scan.walked, settings_dir)
		}
	}
	attach_compiled(&scan)
	return
}

// Reads the facts of the files wanted (nil for all) that changed since they
// were read last. False when it was cancelled.
@(private)
asset_index_facts :: proc(s: Services, scan: ^Scan_State, request: Asset_Check_Request, report: ^Asset_Check_Report, wanted: proc(f: ^Scanned_File) -> bool, progress: ^Progress) -> bool {
	if !request.no_cache {
		scan.cache = cache_load(s, asset_check_cache_path(s, report.project_dir), extensions_signature(scan.index))
	}
	scan.cache.path, scan.cache.signature = asset_check_cache_path(s, report.project_dir), extensions_signature(scan.index)
	files := make([dynamic]^Scanned_File, 0, len(scan.files))
	for &f in scan.files {
		append(&files, &f)
	}
	return asset_index_read(s, scan, files[:], request.threads, report, wanted, progress)
}

// Facts of files, from the cache while they kept their size and time.
@(private)
asset_index_read :: proc(s: Services, scan: ^Scan_State, files: []^Scanned_File, threads: int, report: ^Asset_Check_Report, wanted: proc(f: ^Scanned_File) -> bool, progress: ^Progress) -> bool {
	jobs := make([dynamic]Fact_Job, 0, len(files))
	for f in files {
		report.bytes += f.size
		if cached, ok := scan.cache.entries[f.file]; ok && cached.size == f.size && cached.modified == f.modified {
			f.facts^ = cached
			f.known = true
			report.cached += 1
			continue
		}
		if wanted != nil && !wanted(f) {
			continue
		}
		f.facts.size, f.facts.modified = f.size, f.modified
		append(&jobs, Fact_Job{file = f})
	}
	report.files += len(files)
	report.read += len(jobs)
	arenas := make([dynamic]^virtual.Arena)
	append(&arenas, ..report.fact_arenas)
	append(&arenas, ..read_facts(s, scan.index, jobs[:], threads, progress))
	report.fact_arenas = arenas[:]
	if progress_cancelled(progress) {
		return false
	}
	for job in jobs {
		job.file.known = !job.file.unread
	}
	return true
}

@(private)
forward :: proc(path: string) -> string {
	out, _ := strings.replace_all(path, "\\", "/")
	return strings.trim_right(out, "/")
}

@(private)
ENGINE_ASSET_ADDONS :: [?]string{"base", "citizen", "content", "menu"}

// The roots assets resolve against, in the engine's mount order: the
// install's content first, the project's own last (it wins), but listed
// project first so findings and fixes see it first.
@(private)
asset_check_roots :: proc(s: Services, project: domain.Project, settings: domain.Project_Settings, engine: string) -> [dynamic]ac.Root {
	roots := make([dynamic]ac.Root)
	dir := forward(project.directory)
	if assets := child_folder(s, dir, "Assets"); assets != "" {
		append(&roots, ac.Root{.Project, settings.ident != "" ? settings.ident : "project", assets})
	}
	libraries := join({dir, "Libraries"})
	if entries, ok := s.files.list_directory(libraries, context.temp_allocator); ok {
		slice.sort_by(entries, proc(a, b: Entry) -> bool {return a.name < b.name})
		for e in entries {
			if e.kind != .Directory {
				continue
			}
			if assets := child_folder(s, forward(join({libraries, e.name})), "Assets"); assets != "" {
				append(&roots, ac.Root{.Library, strings.clone(e.name), assets})
			}
		}
	}
	// Cloud packages the editor downloaded: the editor's and a content
	// build's folders.
	for name in ([?]string{"cloud", "transient", "build/cloud"}) {
		folder := forward(join({dir, ".sbox", name}))
		if s.files.kind(folder) == .Directory {
			append(&roots, ac.Root{.Cloud, strings.clone(name), folder})
		}
	}
	if engine != "" {
		game := forward(engine)
		// A parent game the install has (facepunch.sandbox is addons/sandbox).
		if parent := settings.parent_package; parent != "" {
			name := parent
			if dot := strings.index_byte(name, '.'); dot >= 0 {
				name = name[dot + 1:]
			}
			if hash_at := strings.index_byte(name, '#'); hash_at >= 0 {
				name = name[:hash_at]
			}
			if assets := child_folder(s, forward(join({game, "addons", name})), "Assets"); assets != "" {
				append(&roots, ac.Root{.Parent, strings.clone(parent), assets})
			}
		}
		add_engine :: proc(roots: ^[dynamic]ac.Root, name, folder: string) {
			// The install's own addon checked as a project is not mounted twice.
			for r in roots {
				if r.folder == folder {
					return
				}
			}
			append(roots, ac.Root{.Engine, name, folder})
		}
		if core := forward(join({game, "core"})); s.files.kind(core) == .Directory {
			add_engine(&roots, "core", core)
		}
		for name in ENGINE_ASSET_ADDONS {
			if assets := child_folder(s, forward(join({game, "addons", name})), "Assets"); assets != "" {
				add_engine(&roots, name, assets)
			}
		}
	}
	return roots
}

// Why other games load the project's files, "" when only it does: a part
// of the install (citizen, base, sandbox), a library (by its type, or in
// another project's Libraries folder), a content project, or an addon with
// no parent game (one games mount, as citizen is). An addon on a parent
// game (a sandbox addon) uses its files itself.
@(private = "file")
asset_check_shared :: proc(s: Services, dir: string, settings: domain.Project_Settings, engine: string) -> string {
	name := settings.title != "" ? settings.title : ac.base_of(dir)
	if engine != "" {
		addons := strings.to_lower(strings.concatenate({forward(engine), "/addons/"}, context.temp_allocator), context.temp_allocator)
		if strings.has_prefix(strings.to_lower(strings.concatenate({dir, "/"}, context.temp_allocator), context.temp_allocator), addons) {
			return fmt.aprintf("%s comes with s&box, and every game and addon can load its files", name)
		}
	}
	parent := ac.folder_of(dir)
	if strings.equal_fold(ac.base_of(parent), "Libraries") {
		owner := ac.folder_of(parent)
		if entries, ok := s.files.list_directory(owner, context.temp_allocator); ok {
			for e in entries {
				if e.kind == .File && strings.has_suffix(strings.to_lower(e.name, context.temp_allocator), ".sbproj") {
					return fmt.aprintf("%s is a library of %s, which loads its files", name, ac.base_of(owner))
				}
			}
		}
	}
	switch strings.to_lower(settings.type, context.temp_allocator) {
	case "library":
		return fmt.aprintf("%s is a library: the games that use it load its files", name)
	case "content":
		return fmt.aprintf("%s is a content project: the games that use it load its files", name)
	case "addon":
		if settings.parent_package == "" {
			return fmt.aprintf("%s is an addon with no parent game, for games to mount and load its files", name)
		}
	}
	return ""
}

// A child folder by name without regard to case (Assets, assets), "" when
// there is none.
@(private)
child_folder :: proc(s: Services, folder, name: string) -> string {
	entries, ok := s.files.list_directory(folder, context.temp_allocator)
	if !ok {
		return ""
	}
	for e in entries {
		if e.kind == .Directory && strings.equal_fold(e.name, name) {
			return forward(join({folder, e.name}))
		}
	}
	return ""
}

// The folders a project's code is in.
@(private = "file")
code_folders :: proc(s: Services, dir: string) -> []string {
	out := make([dynamic]string)
	for name in ([?]string{"Code", "Editor"}) {
		if f := child_folder(s, dir, name); f != "" {
			append(&out, f)
		}
	}
	libraries := join({dir, "Libraries"})
	if entries, ok := s.files.list_directory(libraries, context.temp_allocator); ok {
		for e in entries {
			if e.kind != .Directory {
				continue
			}
			for name in ([?]string{"Code", "Editor"}) {
				if f := child_folder(s, forward(join({libraries, e.name})), name); f != "" {
					append(&out, f)
				}
			}
		}
	}
	return out[:]
}

// ---- the walk -----------------------------------------------------------------------------

// A file the scan read or takes from the cache.
@(private)
Scanned_File :: struct {
	file:     string,
	size:     i64,
	modified: i64,
	facts:    ^ac.File_Facts,
	// How it is read: a source's text, an image's header, a mesh's
	// materials, a compiled file.
	ext:      string,
	format:   ac.Text_Format,
	role:     Scan_Role,
	// Its facts are read, or were in the cache.
	known:    bool,
	// It could not be opened: tried again next time, not kept.
	unread:   bool,
}

@(private)
Scan_Role :: enum u8 {
	Text,
	Image,
	Mesh,
	Compiled,
	Map,
	None,
}

@(private)
Compiled_File :: struct {
	file:     string,
	size:     i64,
	modified: i64,
	root:     int,
	// The path it stands for, as on disk (without _c).
	path:     string,
}

@(private)
Scan_State :: struct {
	s:        Services,
	index:    ^ac.Index,
	files:    [dynamic]Scanned_File,
	// Compiled files by the lower-case path of what they stand for.
	compiled: map[string]Compiled_File,
	// The editor's files beside an asset, by its lower-case path.
	sidecars: map[string][dynamic]string,
	// The folders whose every file was seen: what the cache has of others there
	// is of files that are gone.
	walked:   [dynamic]string,
	cache:    Fact_Cache,
}

@(private = "file")
walk_assets :: proc(scan: ^Scan_State, root: int, folder, prefix: string) {
	s := scan.s
	entries, ok := s.files.list_directory(folder, context.temp_allocator)
	if !ok {
		return
	}
	for e in entries {
		if e.link || strings.has_prefix(e.name, ".") {
			continue
		}
		path := prefix == "" ? strings.clone(e.name) : strings.concatenate({prefix, "/", e.name})
		file := strings.concatenate({folder, "/", e.name})
		if e.kind == .Directory {
			walk_assets(scan, root, file, path)
			continue
		}
		if e.kind != .File {
			continue
		}
		key := strings.to_lower(path)
		entry, _ := s.files.stat(file, context.temp_allocator)
		if ac.is_compiled_name(e.name) {
			source := path[:len(path) - 2]
			scan.compiled[key[:len(key) - 2]] = {file = file, size = entry.size, modified = entry.modified, root = root, path = source}
			continue
		}
		if ac.is_sidecar_name(e.name) {
			owner := key
			switch {
			case strings.has_suffix(owner, ".meta"):
				owner = owner[:len(owner) - 5]
			case strings.has_suffix(owner, "_c.png"):
				owner = owner[:len(owner) - 6]
			}
			list, has := &scan.sidecars[owner]
			if !has {
				scan.sidecars[owner] = make([dynamic]string)
				list = &scan.sidecars[owner]
			}
			append(list, file)
			continue
		}
		ext := ac.extension_of(e.name)
		info, known := ac.extension_info(ext)
		if known && info.type == .Code {
			add_code(scan, file)
			continue
		}
		type := info.type
		format := info.format
		if !known {
			if ac.is_plain_extension(ext) || ext == "" {
				type, format = .Other, .None
			} else {
				// A game's own resource (.weapon): JSON the game loads by type.
				type, format = .Game_Resource, .Json
				scan.index.extensions[strings.clone(ext)] = true
			}
		}
		role := Scan_Role.None
		switch {
		case format != .None:
			role = .Text
		case ext == "vmap":
			role = .Map
		case type == .Image:
			role = .Image
		case type == .Mesh:
			role = .Mesh
		}
		facts := new(ac.File_Facts)
		a := ac.Asset {
			path     = path,
			key      = key,
			root     = root,
			file     = file,
			ext      = strings.clone(ext),
			type     = type,
			facts    = facts,
			size     = entry.size,
			modified = entry.modified,
		}
		ac.index_add(scan.index, a)
		append(&scan.files, Scanned_File{file = file, size = entry.size, modified = entry.modified, facts = facts, ext = a.ext, format = format, role = role})
	}
}

@(private = "file")
walk_code :: proc(scan: ^Scan_State, folder: string) {
	entries, ok := scan.s.files.list_directory(folder, context.temp_allocator)
	if !ok {
		return
	}
	for e in entries {
		if e.link || strings.has_prefix(e.name, ".") || e.name == "obj" || e.name == "bin" {
			continue
		}
		file := strings.concatenate({folder, "/", e.name})
		if e.kind == .Directory {
			walk_code(scan, file)
			continue
		}
		ext := ac.extension_of(e.name)
		if info, known := ac.extension_info(ext); known && info.type == .Code || ext == "json" || ext == "config" {
			add_code(scan, file)
		}
	}
}

@(private = "file")
add_code :: proc(scan: ^Scan_State, file: string) {
	entry, ok := scan.s.files.stat(file, context.temp_allocator)
	if !ok {
		return
	}
	ext := ac.extension_of(file)
	info, _ := ac.extension_info(ext)
	format := info.format
	if ext == "json" || ext == "config" {
		format = .Json
	}
	facts := new(ac.File_Facts)
	rel := file
	if prefix := strings.concatenate({scan.index.project_dir, "/"}, context.temp_allocator); strings.has_prefix(rel, prefix) {
		rel = rel[len(prefix):]
	}
	append(&scan.index.code, ac.Code_File{path = rel, file = file, facts = facts})
	if ext == "sbproj" {
		scan.index.sbproj = facts
	}
	append(&scan.files, Scanned_File{file = file, size = entry.size, modified = entry.modified, facts = facts, ext = strings.clone(ext), format = format, role = .Text})
}

// Gives each asset its compiled file and the editor's files beside it;
// compiled files with no source (generated textures, cloud models) are
// kept for resolving references.
@(private = "file")
attach_compiled :: proc(scan: ^Scan_State) {
	index := scan.index
	for &a in index.assets {
		if list, ok := scan.sidecars[a.key]; ok {
			a.sidecars = list[:]
		}
		c, ok := scan.compiled[a.key]
		if !ok {
			continue
		}
		// A shader's compiled file is a shader container, not a resource.
		if a.ext == "shader" || a.ext == "shdrgrph" {
			a.compiled = new(ac.File_Facts)
			a.compiled_file = c.file
			continue
		}
		facts := new(ac.File_Facts)
		a.compiled = facts
		a.compiled_file = c.file
		sidecars := make([dynamic]string)
		append(&sidecars, c.file)
		for s in a.sidecars {
			append(&sidecars, s)
		}
		a.sidecars = sidecars[:]
		append(&scan.files, Scanned_File{file = c.file, size = c.size, modified = c.modified, facts = facts, ext = a.ext, role = .Compiled})
	}
	for key, c in scan.compiled {
		index.compiled_extensions[ac.extension_of(key)] = true
		if _, has := index.by_key[key]; has {
			continue
		}
		index.compiled_only[key] = c.file
		// A compiled texture made from an image is read for its header.
		if ac.extension_of(key) == "vtex" {
			facts := new(ac.File_Facts)
			a := ac.Asset {
				path          = c.path,
				key           = key,
				root          = c.root,
				file          = c.file,
				ext           = "vtex",
				type          = .Other,
				compiled      = facts,
				compiled_file = c.file,
				size          = c.size,
				modified      = c.modified,
			}
			ac.index_add(index, a)
			append(&scan.files, Scanned_File{file = c.file, size = c.size, modified = c.modified, facts = facts, ext = "vtex", role = .Compiled})
		}
	}
}

// ---- reading ------------------------------------------------------------------------------

@(private)
Fact_Job :: struct {
	file: ^Scanned_File,
}

@(private = "file")
Fact_Run :: struct {
	s:          Services,
	jobs:       []Fact_Job,
	next:       int,
	extensions: map[string]bool,
	progress:   ^Progress,
	lock:       sync.Mutex,
	arenas:     [dynamic]^virtual.Arena,
	allocator:  runtime.Allocator,
	// What a compiled model's bones are known by.
	presets:    []domain.Preset,
}

// Reads the files on threads, each into its own arena (kept with the report).
@(private = "file")
read_facts :: proc(s: Services, index: ^ac.Index, jobs: []Fact_Job, threads: int, progress: ^Progress) -> []^virtual.Arena {
	if len(jobs) == 0 {
		return nil
	}
	run := Fact_Run {
		s          = s,
		jobs       = jobs,
		extensions = index.extensions,
		progress   = progress,
		arenas     = make([dynamic]^virtual.Arena),
		allocator  = context.allocator,
	}
	for job in jobs {
		if job.file.role == .Compiled && job.file.ext == "vmdl" {
			run.presets = shipped_presets()
			break
		}
	}
	n := threads
	if n <= 0 {
		n = max(1, s.system.threads != nil ? s.system.threads() : 4)
	}
	n = clamp(n, 1, min(32, len(jobs)))
	worker :: proc(run: ^Fact_Run) {
		arena := new(virtual.Arena, runtime.heap_allocator())
		_ = virtual.arena_init_growing(arena)
		sync.mutex_lock(&run.lock)
		append(&run.arenas, arena)
		sync.mutex_unlock(&run.lock)
		allocator := virtual.arena_allocator(arena)
		for {
			if progress_cancelled(run.progress) {
				return
			}
			i := sync.atomic_add(&run.next, 1)
			if i >= len(run.jobs) {
				return
			}
			read_one(run.s, run.jobs[i].file, run.extensions, run.presets, allocator)
			free_all(context.temp_allocator)
			progress_step(run.progress)
		}
	}
	pool := make([]^thread.Thread, n, context.temp_allocator)
	for &t in pool {
		t = thread.create_and_start_with_poly_data(&run, worker, runtime.default_context())
	}
	for t in pool {
		thread.join(t)
		thread.destroy(t)
	}
	// The arenas live as long as the report: the facts point into them.
	return run.arenas[:]
}

@(private = "file")
read_one :: proc(s: Services, f: ^Scanned_File, extensions: map[string]bool, presets: []domain.Preset, allocator: runtime.Allocator) {
	facts := f.facts
	size, modified := facts.size, facts.modified
	facts^ = {}
	facts.size, facts.modified = size, modified
	switch f.role {
	case .Text:
		data, ok := s.files.read_file(f.file, context.temp_allocator)
		if !ok {
			f.unread = true
			facts.parse_error = strings.clone("cannot be read", allocator)
			return
		}
		info, known := ac.extension_info(f.ext)
		if !known && !looks_like_text(data) {
			// A game's own binary resource (.bclip): nothing to read in it.
			return
		}
		format := ac.text_format_of(string(data), f.format != .None ? f.format : info.format)
		ac.read_text_facts(string(data), format, f.ext, extensions, facts, allocator)
	case .Image:
		if f.ext == "svg" {
			return
		}
		data, _, ok := s.files.read_from(f.file, 0, 1 << 16, context.temp_allocator)
		f.unread = !ok
		if ok {
			facts.width, facts.height, _ = texture.image_size(data)
		}
	case .Mesh:
		read: bool
		facts.materials, read = mesh_materials(s, f.file, f.ext, allocator)
		f.unread = !read
	case .Compiled:
		data, ok := s.files.read_file(f.file, context.temp_allocator)
		if !ok {
			f.unread = true
			facts.compiled_error = strings.clone("cannot be read", allocator)
			return
		}
		skeleton: ac.Compiled_Skeleton
		ac.read_compiled(data, f.ext, facts, allocator, &skeleton)
		if len(skeleton.bones) > 1 {
			body := model_body(skeleton, presets)
			facts.model.human, facts.model.arms, facts.model.fingers = body.human, body.arms, body.fingers
		}
	case .Map:
		data, ok := s.files.read_file(f.file, context.temp_allocator)
		if !ok {
			f.unread = true
			facts.parse_error = strings.clone("cannot be read", allocator)
			return
		}
		values, error := dmx.string_values(data, context.temp_allocator)
		if error != "" {
			facts.parse_error = strings.clone(error, allocator)
			return
		}
		ac.read_map_facts(values, extensions, facts, allocator)
	case .None:
	}
}

// Text JSON or KV3: its start is a brace, a bracket or a KV3 header, and
// it holds no NUL byte.
@(private = "file")
looks_like_text :: proc(data: []byte) -> bool {
	head := data[:min(len(data), 4096)]
	for b in head {
		if b == 0 {
			return false
		}
	}
	t := strings.trim_left_space(strings.trim_prefix(string(head), "\uFEFF"))
	return strings.has_prefix(t, "{") || strings.has_prefix(t, "[") || strings.has_prefix(t, "<!--")
}

// The material names a mesh file gives its parts: ModelDoc finds a .vmat
// by them when the model does not remap them.
@(private = "file")
mesh_materials :: proc(s: Services, file, ext: string, allocator: runtime.Allocator) -> (materials: []string, read: bool) {
	data, ok := s.files.read_file(file, context.temp_allocator)
	if !ok {
		return nil, false
	}
	out := make([dynamic]string, allocator)
	switch ext {
	case "fbx":
		doc, error := fbx.read_materials(data, context.temp_allocator)
		if error == "" {
			for m in doc.materials {
				append(&out, strings.clone(m.name, allocator))
			}
		}
	case "obj":
		text := string(data)
		for line in strings.split_lines_iterator(&text) {
			if t := strings.trim_space(line); strings.has_prefix(t, "usemtl ") {
				append(&out, strings.clone(strings.trim_space(t[7:]), allocator))
			}
		}
	case:
		// DMX, glTF and SMD keep material names as text: every .vmat in it.
		text := string(data)
		for at := 0; at < len(text); {
			i := strings.index(text[at:], ".vmat")
			if i < 0 {
				break
			}
			end := at + i + 5
			start := end - 5
			for start > 0 && start > end - 260 && text[start - 1] > ' ' && text[start - 1] < 127 && text[start - 1] != '"' {
				start -= 1
			}
			append(&out, strings.clone(text[start:end], allocator))
			at = end
		}
	}
	return out[:], true
}

// The compiled files a compile wrote, read again.
@(private = "file")
refresh_compiled :: proc(scan: ^Scan_State, results: []Compile_Outcome) {
	s := scan.s
	presets := shipped_presets()
	for r in results {
		if !r.result.ok {
			continue
		}
		key := strings.to_lower(asset_key_of(scan.index, r.file), context.temp_allocator)
		i, ok := scan.index.by_key[key]
		if !ok {
			continue
		}
		a := &scan.index.assets[i]
		compiled := strings.concatenate({a.file, "_c"})
		entry, exists := s.files.stat(compiled, context.temp_allocator)
		if !exists {
			continue
		}
		if a.compiled == nil {
			a.compiled = new(ac.File_Facts)
			a.compiled_file = compiled
			append(&scan.files, Scanned_File{file = compiled, facts = a.compiled, ext = a.ext, role = .Compiled, known = true})
		}
		for &f in scan.files {
			if f.file == compiled {
				f.size, f.modified = entry.size, entry.modified
				a.compiled.size, a.compiled.modified = entry.size, entry.modified
				read_one(s, &f, scan.index.extensions, presets, context.allocator)
			}
		}
	}
}

// An asset's path relative to its root, from its absolute file.
@(private)
asset_key_of :: proc(index: ^ac.Index, file: string) -> string {
	f := forward(file)
	for root in index.roots {
		prefix := strings.concatenate({root.folder, "/"}, context.temp_allocator)
		if strings.has_prefix(f, prefix) {
			return f[len(prefix):]
		}
	}
	return f
}

// ---- lookups ------------------------------------------------------------------------------

// What the index does not hold: files in the mounts, read once and kept for
// the report, and CRCs and hashes of project files, read when asked.
Asset_Lookup :: struct {
	s:        Services,
	index:    ^ac.Index,
	roots:    []ac.Root,
	// Folder listings (absolute folder -> entries), for lookups without case.
	listings: map[string][]Entry,
	// Every mounted file by lower-case name, made when a name is asked for.
	names:    map[string][dynamic]ac.External_Hit,
	named_ready: bool,
}

@(private = "file")
listing :: proc(l: ^Asset_Lookup, folder: string) -> []Entry {
	if entries, ok := l.listings[folder]; ok {
		return entries
	}
	entries, _ := l.s.files.list_directory(folder, context.allocator)
	l.listings[strings.clone(folder)] = entries
	return entries
}

// An asset path (as a reference writes it, without _c) in the roots the
// project does not own, in mount order: exactly, then without regard to
// case, then compiled.
@(private = "file")
lookup_find :: proc(data: rawptr, path: string) -> ac.External_Hit {
	l := (^Asset_Lookup)(data)
	for root in l.roots {
		if root.kind == .Project || root.kind == .Library {
			continue
		}
		for candidate in ([?]string{path, strings.concatenate({path, "_c"}, context.temp_allocator)}) {
			// Folder by folder through the listings, without regard to case:
			// a stat would find a wrongly cased path on a case-insensitive
			// file system (macOS, Windows, NTFS mounts) and call it exact.
			folder := root.folder
			parts := strings.split(candidate, "/", context.temp_allocator)
			actual := make([dynamic]string, context.temp_allocator)
			found := true
			for part, i in parts {
				match := ""
				for e in listing(l, folder) {
					if strings.equal_fold(e.name, part) && (i == len(parts) - 1) == (e.kind == .File) {
						match = e.name
						if e.name == part {
							break
						}
					}
				}
				if match == "" {
					found = false
					break
				}
				append(&actual, match)
				folder = strings.concatenate({folder, "/", match}, context.temp_allocator)
			}
			if found {
				on_disk := strings.join(actual[:], "/", context.temp_allocator)
				if strings.has_suffix(candidate, "_c") {
					on_disk = on_disk[:len(on_disk) - 2]
				}
				return {found = true, exact_case = on_disk == path, path = strings.clone(on_disk), root = root.name, file = strings.clone(folder)}
			}
		}
	}
	return {}
}

// Every mounted file named name (lower case), read from the mounts once.
@(private = "file")
lookup_named :: proc(data: rawptr, name: string) -> []ac.External_Hit {
	l := (^Asset_Lookup)(data)
	if !l.named_ready {
		l.named_ready = true
		l.names = make(map[string][dynamic]ac.External_Hit, 1 << 14)
		for root in l.roots {
			if root.kind == .Project || root.kind == .Library {
				continue
			}
			index_names(l, root, root.folder, "")
		}
	}
	if list, ok := l.names[name]; ok {
		return list[:]
	}
	return nil
}

@(private = "file")
index_names :: proc(l: ^Asset_Lookup, root: ac.Root, folder, prefix: string) {
	entries, ok := l.s.files.list_directory(folder, context.temp_allocator)
	if !ok {
		return
	}
	for e in entries {
		if e.link || strings.has_prefix(e.name, ".") {
			continue
		}
		path := prefix == "" ? e.name : strings.concatenate({prefix, "/", e.name}, context.temp_allocator)
		if e.kind == .Directory {
			index_names(l, root, strings.concatenate({folder, "/", e.name}, context.temp_allocator), path)
			continue
		}
		if ac.is_sidecar_name(e.name) {
			continue
		}
		source := path
		lower := strings.to_lower(e.name, context.temp_allocator)
		if strings.has_suffix(lower, "_c") {
			source = path[:len(path) - 2]
			lower = lower[:len(lower) - 2]
		}
		list, has := &l.names[lower]
		if !has {
			l.names[strings.clone(lower)] = make([dynamic]ac.External_Hit)
			list = &l.names[lower]
		}
		// One hit for a source and its compiled file.
		duplicate := false
		for h in list {
			duplicate ||= h.root == root.name && h.path == source
		}
		if !duplicate {
			append(list, ac.External_Hit{found = true, exact_case = true, path = strings.clone(source), root = root.name, file = strings.concatenate({folder, "/", e.name})})
		}
	}
}

// What s&box records as a file's CRC where a compiled file lists its
// inputs: the low 32 bits of the contents' XXH3-64 (seed 0), not CRC-32.
@(private = "file")
lookup_crc :: proc(data: rawptr, asset: int) -> u32 {
	l := (^Asset_Lookup)(data)
	a := &l.index.assets[asset]
	if a.facts == nil {
		return 0
	}
	if a.facts.crc == 0 {
		if bytes, ok := l.s.files.read_file(a.file, context.temp_allocator); ok {
			a.facts.crc = u32(xxhash.XXH3_64_with_seed(bytes, 0))
		}
	}
	return a.facts.crc
}

@(private = "file")
lookup_hash :: proc(data: rawptr, asset: int) -> u128 {
	l := (^Asset_Lookup)(data)
	a := &l.index.assets[asset]
	if a.facts == nil {
		return 0
	}
	if a.facts.hash == 0 {
		if digest, ok := l.s.files.hash_file(a.file); ok {
			a.facts.hash = digest
		}
	}
	return a.facts.hash
}

// A normal map's pixels: red and green around the middle, blue high, and
// each pixel a vector near unit length.
@(private = "file")
lookup_normal :: proc(data: rawptr, asset: int) -> bool {
	l := (^Asset_Lookup)(data)
	a := l.index.assets[asset]
	bytes, ok := l.s.files.read_file(a.file, context.temp_allocator)
	if !ok {
		return false
	}
	img, decoded := texture.decode(bytes, a.file, 64, context.temp_allocator)
	if !decoded {
		return false
	}
	convention, confidence := mat.detect_normal_convention(img)
	_ = convention
	if confidence > 0.2 {
		return true
	}
	unit, count := 0, 0
	for p := 0; p + 3 < len(img.pixels); p += 4 {
		x := f32(img.pixels[p]) / 127.5 - 1
		y := f32(img.pixels[p + 1]) / 127.5 - 1
		z := f32(img.pixels[p + 2]) / 127.5 - 1
		length := x * x + y * y + z * z
		count += 1
		if z > 0.3 && length > 0.7 && length < 1.3 {
			unit += 1
		}
	}
	return count > 0 && f32(unit) / f32(count) > 0.9
}

// ---- the cache ----------------------------------------------------------------------------

@(private)
Fact_Cache :: struct {
	entries:         map[string]ac.File_Facts,
	path, signature: string,
	// The file it was loaded from: another one there now was written since.
	size, modified:  i64,
}

CACHE_VERSION :: 12

@(private = "file")
asset_check_cache_path :: proc(s: Services, project_dir: string) -> string {
	digest := hash.fnv64a(transmute([]byte)project_dir)
	return join({s.env.config_directory(context.temp_allocator), "asset-check", fmt.tprintf("%016x.bin", digest)})
}

// The game's own resource extensions decide which strings are references:
// a cache made with others is read again.
@(private = "file")
extensions_signature :: proc(index: ^ac.Index) -> string {
	list := make([dynamic]string, context.temp_allocator)
	for e in index.extensions {
		append(&list, e)
	}
	slice.sort(list[:])
	return strings.join(list[:], ",")
}
