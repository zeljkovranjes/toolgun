// The stock AnimGraph2 animations: every clip the install's .ag graphs play
// (the Human's human.ag, sandbox_player.ag, the weapons' graphs), read from
// the graphs and their .anim and .anim_c files, for the Retargeter's picker
// and `retarget stock`. Each comes with the graphs that play it, its length,
// whether a graph loops it and whether it is additive, the file its take
// comes from, and the clip it duplicates, if any.
package usecases

import "core:fmt"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"

import "../domain"
import "../formats/kv3"
import "../formats/model"
import "../formats/resource"
import "../jsondoc"

Stock_Animation :: struct {
	// The clip's name: its .anim's stem.
	name:      string,
	// Asset paths: its .anim, the folder it is in, the graphs that play it
	// (the first one listed it), and the first graph's model and skeleton.
	path:      string,
	folder:    string,
	graphs:    []string,
	model:     string,
	// The model's file in the install ("" when it is not there), for the
	// picker's preview.
	model_file: string,
	skeleton:  string,
	// The take's file its .anim reads (m_sourceFilename), "" when it comes
	// compiled only.
	source:    string,
	frames:    int,
	fps:       f32,
	seconds:   f32,
	// A graph's clip node loops it.
	looping:   bool,
	additive:  bool,
	// Why its compiled file could not be read ("" when it was).
	error:     string,
	// The clip it duplicates and is kept in its place, or -1, and how.
	duplicate: int,
	same_as:   domain.Dup_Kind,
}

Stock_Catalog :: struct {
	animations: []Stock_Animation,
	// Every graph read, by asset path.
	graphs:     []string,
	duplicates: []domain.Duplicate,
	notes:      []string,
}

Stock_Options :: struct {
	engine:     string,
	// Further folders holding assets by asset path (sbox-public's addons).
	roots:      []string,
	// Look for duplicate clips (decodes every clip).
	duplicates: bool,
}

// Every stock AnimGraph2 animation in the install at options.engine.
stock_animations :: proc(s: Services, options: Stock_Options, allocator := context.allocator) -> (catalog: Stock_Catalog, error: string) {
	context.allocator = allocator
	roots := make([dynamic]string)
	append(&roots, ..options.roots)
	if options.engine != "" {
		addon_roots(s, options.engine, &roots)
	}
	if len(roots) == 0 {
		return {}, "No s&box install: choose one with toolgun engine --use DIR, or give --engine DIR."
	}
	files := Smartport_Files{s, roots[:]}
	notes := make([dynamic]string)

	// The graphs, each once (an asset in two roots is the first root's).
	found := make([dynamic]Stock_Graph_File, context.temp_allocator)
	seen_graph := make(map[string]bool, 64, context.temp_allocator)
	for root in roots {
		stock_find_graphs(s, root, "", 0, &found, &seen_graph)
	}
	slice.sort_by(found[:], proc(a, b: Stock_Graph_File) -> bool {return a.path < b.path})
	graphs := make([dynamic]string)
	rows := make([dynamic]Stock_Animation)
	by_path := make(map[string]int, 256, context.temp_allocator)
	for g in found {
		data, ok := s.files.read_file(g.file, context.temp_allocator)
		if !ok {
			continue
		}
		graph, parse_error := domain.animgraph2_parse(string(data), context.temp_allocator)
		if parse_error != "" {
			append(&notes, fmt.aprintf("%s: %s", g.path, parse_error))
			continue
		}
		append(&graphs, strings.clone(g.path))
		skeleton, _ := domain.animgraph2_skeleton_of(graph)
		model_path := stock_graph_model(graph)
		model_file := model_path != "" ? resolve(s, roots[:], model_path) : ""
		loops := ag2_looping(graph, context.temp_allocator)
		for animation in domain.animgraph2_animations(graph, context.temp_allocator) {
			key := strings.to_lower(animation, context.temp_allocator)
			if k, has := by_path[key]; has {
				row := &rows[k]
				row.graphs = stock_append(row.graphs, g.path)
				row.looping ||= key in loops
				continue
			}
			clean := strings.clone(animation)
			by_path[strings.clone(key, context.temp_allocator)] = len(rows)
			append(&rows, Stock_Animation {
				name = strings.clone(domain.animgraph2_animation_stem(clean)),
				path = clean,
				folder = filepath.dir(clean),
				graphs = stock_append(nil, g.path),
				model = strings.clone(model_path),
				model_file = model_file,
				skeleton = strings.clone(skeleton),
				looping = key in loops,
				duplicate = -1,
			})
		}
	}

	// Each clip's length and kind from its compiled file, its take from its
	// .anim, and its tracks for the duplicate check: a clip per thread.
	keep := Smartport_Keep{allocator = allocator}
	reader := ag2_reader_make(&files, &keep, nil)
	defer ag2_reader_destroy(&reader)
	Job :: struct {
		r:          ^Ag2_Reader,
		rows:       []Stock_Animation,
		dups:       []domain.Dup_Clip,
		duplicates: bool,
	}
	job := Job{&reader, rows[:], make([]domain.Dup_Clip, len(rows)), options.duplicates}
	smartport_parallel(s, len(rows), &job, proc(data: rawptr, i: int) {
		j := (^Job)(data)
		row := &j.rows[i]
		source := ""
		if text, found := source_text(j.r.files, row.path); found {
			if doc, e := kv3.parse_document(text); e == "" {
				source = kv3.text_of(&doc.root, "m_sourceFilename")
			}
		}
		info, dup, e := stock_read_clip(j.r, row.path, j.duplicates)
		sync.guard(&j.r.keep.lock)
		context.allocator = j.r.keep.allocator
		row.source = strings.clone(source)
		if e != "" {
			row.error = strings.clone(e)
			return
		}
		row.frames, row.fps, row.additive = info.frames, info.fps, info.additive
		row.seconds = domain.clip_seconds({frames = info.frames, fps = info.fps})
		if j.duplicates {
			// The bone names and skeleton are the reader's, shared.
			j.dups[i] = dup
			j.dups[i].name, j.dups[i].origin = row.name, row.path
			j.dups[i].clip = clone_clip(dup.clip)
		}
	})
	if options.duplicates {
		// Clips that did not read take no part.
		index := make([dynamic]int, context.temp_allocator)
		set := make([dynamic]domain.Dup_Clip, context.temp_allocator)
		for row, i in rows {
			if row.error == "" {
				append(&index, i)
				append(&set, job.dups[i])
			}
		}
		pairs := domain.find_duplicates(set[:])
		of := domain.duplicate_of(len(set), pairs, context.temp_allocator)
		for d in pairs {
			if of[d.b] >= 0 && rows[index[d.b]].duplicate < 0 {
				rows[index[d.b]].same_as = d.kind
			}
		}
		for o, k in of {
			if o >= 0 {
				rows[index[k]].duplicate = index[o]
			}
		}
		for &d in pairs {
			d.a, d.b = index[d.a], index[d.b]
		}
		catalog.duplicates = pairs
	}
	catalog.animations = rows[:]
	catalog.graphs = graphs[:]
	catalog.notes = notes[:]
	return catalog, ""
}

// What the picker shows: a search over names and paths, filters by graph and
// folder (text within their asset paths), loop and additive, the --only and
// --exclude choice, and with dedupe one visible clip per duplicate group.
Stock_Filter :: struct {
	search, graph, folder: string,
	looping, additive:     Maybe(bool),
	choice:                domain.Clip_Choice,
	dedupe:                bool,
	removed:               []bool,
}

// The indices of the catalog's animations filter shows, in order.
stock_filter :: proc(catalog: Stock_Catalog, filter: Stock_Filter, allocator := context.allocator) -> []int {
	out := make([dynamic]int, allocator)
	seen := filter.dedupe ? make([]bool, len(catalog.animations), context.temp_allocator) : nil
	contains :: proc(text, part: string) -> bool {
		return part == "" || strings.contains(strings.to_lower(text, context.temp_allocator), strings.to_lower(part, context.temp_allocator))
	}
	for a, i in catalog.animations {
		if filter.removed != nil && filter.removed[i] {
			continue
		}
		if filter.search != "" && !contains(a.name, filter.search) && !contains(a.path, filter.search) {
			continue
		}
		if filter.graph != "" {
			found := false
			for g in a.graphs {
				found ||= contains(g, filter.graph)
			}
			if !found {
				continue
			}
		}
		if !contains(a.folder, filter.folder) {
			continue
		}
		if want, set := filter.looping.?; set && a.looping != want {
			continue
		}
		if want, set := filter.additive.?; set && a.additive != want {
			continue
		}
		if !domain.clip_chosen(filter.choice, a.name, a.path) || !first_selected_clip(seen, i, a.duplicate) {
			continue
		}
		append(&out, i)
	}
	return out[:]
}

@(private = "file")
Stock_Graph_File :: struct {
	path, file: string,
}

// The .ag files under folder (asset path prefix), at most eight folders deep;
// a graph variation's compiled name (graph.ag+variation.ag) is no graph.
@(private = "file")
stock_find_graphs :: proc(s: Services, folder, prefix: string, depth: int, found: ^[dynamic]Stock_Graph_File, seen: ^map[string]bool) {
	if depth > 8 {
		return
	}
	entries, ok := s.files.list_directory(folder, context.temp_allocator)
	if !ok {
		return
	}
	for e in entries {
		path := prefix == "" ? e.name : strings.concatenate({prefix, "/", e.name}, context.temp_allocator)
		switch e.kind {
		case .Directory:
			if !strings.has_prefix(e.name, ".") {
				stock_find_graphs(s, join({folder, e.name}, context.temp_allocator), path, depth + 1, found, seen)
			}
		case .File:
			lower := strings.to_lower(e.name, context.temp_allocator)
			key := strings.to_lower(path, context.temp_allocator)
			if strings.has_suffix(lower, ".ag") && !strings.contains(lower, ".ag+") && !(key in seen) {
				seen[strings.clone(key, seen.allocator)] = true
				append(found, Stock_Graph_File{strings.clone(path, found.allocator), join({folder, e.name}, found.allocator)})
			}
		case .Missing, .Other:
		}
	}
}

// The model a graph is made for ("" when it names none).
@(private = "file")
stock_graph_model :: proc(graph: jsondoc.Value) -> string {
	root, ok := graph.(jsondoc.Object)
	if !ok {
		return ""
	}
	for m in root {
		if m.key == "Model" {
			return domain.animgraph2_reference_path(m.value)
		}
	}
	return ""
}

@(private = "file")
stock_append :: proc(list: []string, item: string) -> []string {
	out := make([]string, len(list) + 1)
	copy(out, list)
	out[len(list)] = strings.clone(item)
	return out
}

@(private = "file")
clone_clip :: proc(c: model.Clip) -> model.Clip {
	out := c
	out.name = strings.clone(c.name)
	out.translations = slice.clone(c.translations)
	out.rotations = slice.clone(c.rotations)
	out.scales = slice.clone(c.scales)
	return out
}

Stock_Clip_Info :: struct {
	frames:   int,
	fps:      f32,
	additive: bool,
}

// An AnimGraph2 clip's length and kind from its compiled file, and, with
// tracks, its tracks on its skeleton's bones reduced for the duplicate check
// (the skeleton kept in r's allocator, the rest in context.allocator).
@(private)
stock_read_clip :: proc(r: ^Ag2_Reader, animation: string, tracks: bool) -> (info: Stock_Clip_Info, dup: domain.Dup_Clip, error: string) {
	file := compiled_file(r.files, animation)
	if file == "" {
		return {}, {}, "no compiled file"
	}
	data, ok := r.files.s.files.read_file(file, context.allocator)
	if !ok {
		return {}, {}, fmt.aprintf("cannot read %s", file)
	}
	c, read_error := resource.read_clip2(data)
	if read_error != "" {
		return {}, {}, read_error
	}
	info = {c.frames, resource.clip2_fps(c), c.additive}
	if !tracks {
		return
	}
	stock, skeleton_error := stock_skeleton(r, c.skeleton)
	if skeleton_error != "" {
		return info, {}, skeleton_error
	}
	if c.tracks != len(stock.names) {
		return info, {}, fmt.aprintf("its %d tracks don't match its skeleton's %d bones", c.tracks, len(stock.names))
	}
	whole := domain.Dup_Clip {
		bones = stock.names,
		clip = {frames = c.frames, fps = resource.clip2_fps(c), bone_count = c.tracks, translations = c.translations, rotations = c.rotations},
		additive = c.additive,
		skeleton = &stock.skeleton,
	}
	return info, domain.dup_reduce(whole), ""
}

// A compiled AnimGraph2 skeleton as a domain skeleton (its bones' rests and
// parents) with its bone names, the track order of its clips.
@(private)
Stock_Skeleton :: struct {
	skeleton: domain.Skeleton,
	names:    []string,
}

// A compiled skeleton as a Stock_Skeleton, by asset path, made once.
@(private = "file")
stock_skeleton :: proc(r: ^Ag2_Reader, path: string) -> (skeleton: ^Stock_Skeleton, error: string) {
	compiled, e := ag2_compiled_skeleton(r, path)
	if e != "" {
		return nil, e
	}
	sync.guard(&r.keep.lock)
	key := strings.to_lower(path, context.temp_allocator)
	if found, ok := r.stock[key]; ok {
		return found, ""
	}
	context.allocator = r.keep.allocator
	bones := make([]domain.Bone, len(compiled.bones))
	names := make([]string, len(compiled.bones))
	for b, i in compiled.bones {
		bones[i] = {name = b.name, parent = b.parent, rest = {translation = b.position, rotation = b.rotation, scale = 1}}
		names[i] = b.name
	}
	skeleton = new_clone(Stock_Skeleton{domain.Skeleton{bones = bones}, names})
	r.stock[strings.clone(key)] = skeleton
	return skeleton, ""
}
