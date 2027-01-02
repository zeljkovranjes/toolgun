// Converting many sources at once: files, folders and globs onto one target
// and into one model, each source's clips reported on their own and the
// whole summed up, and a starter AnimGraph2 graph for the model when asked.
package usecases

import "core:crypto"
import "core:encoding/json"
import "core:fmt"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:time"

import "../domain"
import "../formats/vmdl"

// One source of a batch: a file and its clips (every clip when none).
Batch_Source :: struct {
	path:    string,
	clips:   []Append_Clip,
	// Its mapping made by hand, and its preset; the request's preset (or a
	// detected mapping) when not given.
	mapping: Maybe(domain.Bone_Mapping),
	preset:  string,
	// A support hand held on its place in this source's clips (a
	// two-handed weapon's swing), in place of the request's.
	support: Maybe(domain.Support_Hand_Options),
}

Batch_Request :: struct {
	sources: []Batch_Source,
	// What every source is converted with: the target, the model (to or
	// append_to), the options and the finish; its source and clips unused.
	convert: Convert_Request,
	// Writes a starter AnimGraph2 graph beside the model: idle, walk and run
	// blended by ground speed, from the clips converted.
	graph:   bool,
	// Writes at most this many clips of a source at a time (0: all at once), so
	// what is done is kept when it is stopped, and a clip that fails is left out
	// alone.
	portion: int,
}

Batch_Item :: struct {
	source:  string,
	// The one clip it was of, when a single one was made.
	clip:    string,
	result:  Convert_Result,
	error:   string,
	seconds: f64,
}

Batch_Result :: struct {
	vmdl:        string,
	items:       []Batch_Item,
	// Clips written and sources that failed.
	clips:       int,
	failed:      int,
	stopped:     bool,
	seconds:     f64,
	graph:       Starter_Graph,
	graph_error: string,
}

// The formats a folder or glob gives clips from.
BATCH_EXTENSIONS :: [?]string{".fbx", ".glb", ".gltf", ".bvh", ".dmx", ".vmd", ".anm", ".an5", ".cba"}

// The files named: a file as it is, a folder's animation files (and its
// folders', sorted), and a name with * or ? in its last part matched against
// its folder's files. Each file once, in the order found.
retarget_expand_sources :: proc(s: Services, patterns: []string, allocator := context.allocator) -> (paths: []string, error: string) {
	context.allocator = allocator
	out := make([dynamic]string)
	add :: proc(out: ^[dynamic]string, path: string) {
		for p in out {
			if p == path {
				return
			}
		}
		append(out, path)
	}
	for pattern in patterns {
		path := s.files.absolute_path(pattern, allocator)
		switch s.files.kind(path) {
		case .File:
			add(&out, path)
			continue
		case .Directory:
			found := make([dynamic]string, context.temp_allocator)
			collect_animations(s, path, &found)
			slice.sort(found[:])
			for f in found {
				add(&out, strings.clone(f))
			}
			if len(found) == 0 {
				return nil, fmt.aprintf("%s holds no animation file (%s)", pattern, extension_list())
			}
			continue
		case .Missing, .Other:
		}
		folder, glob := filepath.dir(path), filepath.base(path)
		if !strings.contains_any(glob, "*?[") {
			return nil, fmt.aprintf("%s: no such file or folder", pattern)
		}
		entries, ok := s.files.list_directory(folder, context.temp_allocator)
		if !ok {
			return nil, fmt.aprintf("%s: cannot read %s", pattern, folder)
		}
		matched := make([dynamic]string, context.temp_allocator)
		for e in entries {
			if e.kind != .File {
				continue
			}
			if hit, _ := filepath.match(strings.to_lower(glob, context.temp_allocator), strings.to_lower(e.name, context.temp_allocator)); hit {
				append(&matched, join({folder, e.name}, context.temp_allocator))
			}
		}
		if len(matched) == 0 {
			return nil, fmt.aprintf("%s matches no file", pattern)
		}
		slice.sort(matched[:])
		for m in matched {
			add(&out, strings.clone(m))
		}
	}
	return out[:], ""
}

@(private)
batch_extension :: proc(extension: string) -> bool {
	extensions := BATCH_EXTENSIONS
	return slice.contains(extensions[:], extension)
}

@(private = "file")
collect_animations :: proc(s: Services, folder: string, found: ^[dynamic]string) {
	entries, ok := s.files.list_directory(folder, context.temp_allocator)
	if !ok {
		return
	}
	for e in entries {
		path := join({folder, e.name}, context.temp_allocator)
		switch e.kind {
		case .Directory:
			if !e.link {
				collect_animations(s, path, found)
			}
		case .File:
			if batch_extension(strings.to_lower(filepath.ext(e.name), context.temp_allocator)) {
				append(found, path)
			}
		case .Missing, .Other:
		}
	}
}

// Converts every source onto one target into one model: the first makes the
// model (or backs up the one added to), the rest add to it. The target is
// opened and mapped once. A source that fails is reported and the rest go on.
retarget_convert_batch :: proc(s: Services, request: Batch_Request, engine_path := "", allocator := context.allocator) -> (result: Batch_Result, error: string) {
	context.allocator = allocator
	started := time.tick_now()
	if len(request.sources) == 0 {
		return {}, "no source to convert"
	}
	cache := new(Convert_Cache)
	Part :: struct {
		source: Batch_Source,
		clips:  []Append_Clip,
	}
	// The parts still to make, the next one last.
	todo := make([dynamic]Part, context.temp_allocator)
	#reverse for source in request.sources {
		count := len(source.clips)
		portion := request.portion > 0 ? request.portion : max(count, 1)
		for last := count; last > portion; {
			first := (last - 1) / portion * portion
			append(&todo, Part{source, source.clips[first:last]})
			last = first
		}
		append(&todo, Part{source, source.clips[:min(count, portion)]})
	}
	items := make([dynamic]Batch_Item)
	model := ""
	target_graph := ""
	for len(todo) > 0 && !progress_cancelled(request.convert.progress) {
		part := pop(&todo)
		source := part.source
		item_started := time.tick_now()
		convert := request.convert
		convert.source, convert.clips, convert.cache, convert.source_mapping = source.path, part.clips, cache, source.mapping
		if source.preset != "" {
			convert.source_preset = source.preset
		}
		if support, has := source.support.?; has {
			convert.options.support = support
		}
		if model != "" {
			// The model exists now: made by this batch, or backed up already.
			convert.to, convert.append_to, convert.no_backup, convert.graph_of = "", model, true, target_graph
		}
		item := Batch_Item{source = source.path}
		if len(part.clips) == 1 {
			item.clip = part.clips[0].clip
		}
		item.result, item.error = retarget_convert(s, convert, engine_path, allocator)
		item.seconds = time.duration_seconds(time.tick_since(item_started))
		if item.error != "" {
			if model == "" && convert.to != "" && !convert.dry_run && s.files.kind(convert.to) == .File {
				// It was made before the clip failed: the others go into it.
				model = s.files.absolute_path(convert.to, allocator)
				if cache.target.kind == .VMDL {
					target_graph = cache.target.path
				}
			}
			if progress_cancelled(request.convert.progress) {
				break
			}
			if request.portion > 0 && len(part.clips) > 1 {
				// Which of them it was: each half by itself.
				half := len(part.clips) / 2
				append(&todo, Part{source, part.clips[half:]}, Part{source, part.clips[:half]})
				continue
			}
			result.failed += 1
			append(&items, item)
			continue
		}
		append(&items, item)
		written := item.result.written
		result.clips += len(written.clips)
		if written.written && model == "" {
			model = written.vmdl
			if request.convert.to != "" && cache.target.kind == .VMDL {
				target_graph = cache.target.path
			}
		}
		if result.vmdl == "" {
			result.vmdl = written.vmdl
		}
	}
	result.stopped = progress_cancelled(request.convert.progress)
	result.items = items[:]
	if request.graph && model != "" && !request.convert.dry_run {
		result.graph, result.graph_error = retarget_starter_graph(s, model, items[:], target_graph, engine_path, allocator)
	}
	result.seconds = time.duration_seconds(time.tick_since(started))
	if result.stopped && len(items) == 0 {
		return result, CONVERT_STOPPED
	}
	if result.failed == len(items) {
		return result, items[0].error
	}
	return
}

// A starter graph written beside a model, and the clips it blends.
Starter_Graph :: struct {
	path:      string,
	skeleton:  string,
	files:     []Output_File,
	picks:     []Starter_Pick,
	parameter: string,
}

// A clip the starter graph blends in at its ground speed (inches per second).
Starter_Pick :: struct {
	name:  string,
	kind:  domain.Motion_Kind,
	speed: f32,
	anim:  string,
}

// The ground-speed parameter s&box's CitizenAnimationHelper sets.
STARTER_PARAMETER :: "move_groundspeed"

// Writes <model>_starter.ag beside the model (a new name when one is taken,
// never over a file): an idle, a walk and a run of the clips converted,
// blended by ground speed, played on the model's AnimGraph2 skeleton (its
// graph's, graph_of's, or a .skel written for it) through .anim files (the
// convert's, or written here beside each clip's DMX).
retarget_starter_graph :: proc(s: Services, vmdl_path: string, items: []Batch_Item, graph_of: string, engine_path := "", allocator := context.allocator) -> (result: Starter_Graph, error: string) {
	context.allocator = allocator
	result.parameter = STARTER_PARAMETER
	// The clips: the slowest idle, and walks and runs, forward ones first.
	Candidate :: struct {
		pick:  Starter_Pick,
		dmx:   string,
		anim:  string,
		clip:  Output_Clip,
		ahead: bool,
		speed: f32, // Measured, even for an idle whose blend value is zero.
	}
	best: [domain.Motion_Kind]Maybe(Candidate)
	for item in items {
		if item.error != "" {
			continue
		}
		for c, k in item.result.converted {
			if !c.finished || k >= len(item.result.written.clips) {
				continue
			}
			kind := c.motion.kind
			if kind == .Sprint {
				kind = .Run
			}
			if kind != .Idle && kind != .Walk && kind != .Run {
				continue
			}
			written := item.result.written.clips[k]
			candidate := Candidate{
				pick = {name = written.name, kind = kind, speed = kind == .Idle ? 0 : c.motion.speed / 0.0254},
				clip = written, ahead = c.motion.direction == "N", speed = c.motion.speed,
			}
			for f in item.result.written.files {
				if f.kind == .Clip && f.note == written.name {
					candidate.dmx = f.path
				}
			}
			stem := filepath.stem(candidate.dmx)
			for f in item.result.written.files {
				if f.kind == .Anim && strings.has_suffix(f.path, ".anim") && filepath.stem(f.path) == stem {
					candidate.anim = f.path
				}
			}
			if candidate.dmx == "" {
				continue
			}
			if old, has := best[kind].?; has {
				better := kind == .Idle ? candidate.speed < old.speed : candidate.ahead && !old.ahead
				if !better {
					continue
				}
			}
			best[kind] = candidate
		}
	}
	picked := make([dynamic]Candidate, context.temp_allocator)
	for kind in ([?]domain.Motion_Kind{.Idle, .Walk, .Run}) {
		if c, has := best[kind].?; has {
			append(&picked, c)
		}
	}
	if len(picked) < 2 {
		return {}, "a starter graph blends at least two of an idle, a walk and a run, and the clips converted hold fewer"
	}
	slice.sort_by(picked[:], proc(a, b: Candidate) -> bool {return a.pick.speed < b.pick.speed})

	// The model and its AnimGraph2 skeleton.
	text, read := s.files.read_file(vmdl_path, context.temp_allocator)
	if !read {
		return {}, fmt.aprintf("cannot read %s", vmdl_path)
	}
	owner, open_error := retarget_open(s, vmdl_path, context.temp_allocator, engine_path, images = false)
	if open_error != "" {
		return {}, open_error
	}
	content := Content{s, owner.roots}
	doc, doc_error := vmdl.read(string(text), {load_prefab, &content}, context.temp_allocator)
	if doc_error != "" {
		return {}, doc_error
	}
	layout := output_layout(vmdl_path)
	folder := filepath.dir(vmdl_path)
	stem := strings.to_lower(filepath.stem(vmdl_path), context.temp_allocator)
	files := make([dynamic]Output_File)
	skeleton_path, skeleton_id := "", ""
	graphs := animation_graphs(s, &owner, doc)
	if len(graphs) == 0 && graph_of != "" {
		if graph_text, ok := s.files.read_file(graph_of, context.temp_allocator); ok {
			if graph_doc, graph_error := vmdl.read(string(graph_text), {load_prefab, &content}, context.temp_allocator); graph_error == "" {
				of := Retarget_Source{path = graph_of, roots = owner.roots}
				graphs = animation_graphs(s, &of, graph_doc)
			}
		}
	}
	skeleton_scale: f32 = 1
	for candidate in graphs {
		graph := candidate.graph
		if graph.skeleton == "" {
			continue
		}
		skeleton_path = strings.clone(graph.skeleton)
		if file := resolve(s, owner.roots, graph.skeleton); file != "" {
			skeleton_id = meta_guid(s, file)
			if skel_data, skel_ok := s.files.read_file(file, context.temp_allocator); skel_ok {
				if skel, skel_error := vmdl.read_skeleton(string(skel_data), context.temp_allocator); skel_error == "" && skel.scale > 0 {
					skeleton_scale = skel.scale
				}
			}
		}
		break
	}
	if skeleton_path == "" {
		// None: one of its own, on the model's first mesh file.
		if len(doc.meshes) == 0 {
			return {}, fmt.aprintf("%s has no mesh file for an AnimGraph2 skeleton", filepath.base(vmdl_path))
		}
		skel_file := free_file(s, folder, stem, ".skel")
		skeleton_path = sbox_path({layout.prefix, filepath.base(skel_file)})
		skeleton_scale = doc.scale
		if !write_bytes(s, skel_file, transmute([]byte)vmdl.write_skeleton_document(doc.meshes[0].filename, doc.scale, context.temp_allocator)) {
			return {}, fmt.aprintf("cannot write %s", skel_file)
		}
		append(&files, Output_File{path = skel_file, kind = .Anim, note = "AnimGraph2 skeleton"})
		skeleton_id = new_meta(s, skel_file, &files)
	}

	// Each clip's .anim: the convert's, or one written beside its DMX.
	clips := make([]vmdl.Graph_Clip, len(picked))
	picks := make([]Starter_Pick, len(picked))
	for &c, i in picked {
		if c.anim == "" {
			anim_file := free_file(s, filepath.dir(c.dmx), filepath.stem(c.dmx), ".anim")
			entry := vmdl.Anim_Entry{name = c.clip.name, source = sbox_path({layout.prefix, filepath.base(filepath.dir(c.dmx)), filepath.base(c.dmx)}), looping = c.clip.looping}
			// Carry the actual sequence markup, including turn extraction
			// and step events, just like a clip made for an existing graph.
			for sequence in doc.animations {
				if sequence.name == c.clip.name {
					entry.source = sequence.source
					entry.extract_motion = sequence.extract_motion
					entry.footsteps = sequence.footsteps
					break
				}
			}
			document := vmdl.write_clip_document({source = entry.source, skeleton = skeleton_path, scale = doc.scale / skeleton_scale, entry = entry}, context.temp_allocator)
			if !write_bytes(s, anim_file, transmute([]byte)document) {
				return {}, fmt.aprintf("cannot write %s", anim_file)
			}
			append(&files, Output_File{path = anim_file, kind = .Anim, note = skeleton_path})
			_ = new_meta(s, anim_file, &files)
			c.anim = anim_file
		}
		anim_path := sbox_path({layout.prefix, filepath.base(filepath.dir(c.anim)), filepath.base(c.anim)})
		clips[i] = {id = meta_guid(s, c.anim), path = anim_path, value = c.pick.speed, label = c.pick.name}
		picks[i] = c.pick
		picks[i].anim = anim_path
	}

	model_id := meta_guid(s, vmdl_path)
	if model_id == "" {
		model_id = new_meta(s, vmdl_path, &files)
	}
	top := clips[len(clips) - 1].value
	graph := vmdl.write_starter_graph({model_id = model_id, model_path = sbox_path({layout.prefix, filepath.base(vmdl_path)}), skeleton_id = skeleton_id, skeleton_path = skeleton_path, parameter = STARTER_PARAMETER, parameter_max = max(1000, top * 2), clips = clips}, context.temp_allocator)
	graph_file := free_file(s, folder, strings.concatenate({stem, "_starter"}, context.temp_allocator), ".ag")
	if !write_bytes(s, graph_file, transmute([]byte)graph) {
		return {}, fmt.aprintf("cannot write %s", graph_file)
	}
	append(&files, Output_File{path = graph_file, kind = .Graph, note = fmt.aprintf("%d clips blended by %s", len(clips), STARTER_PARAMETER)})
	_ = new_meta(s, graph_file, &files)
	return {path = graph_file, skeleton = skeleton_path, files = files[:], picks = picks, parameter = STARTER_PARAMETER}, ""
}

// folder/stem+extension, or with _2, _3... when that or its .meta exists.
@(private = "file")
free_file :: proc(s: Services, folder, stem, extension: string) -> string {
	for n := 1; ; n += 1 {
		name := n == 1 ? strings.concatenate({stem, extension}, context.temp_allocator) : fmt.tprintf("%s_%d%s", stem, n, extension)
		path := join({folder, name})
		if s.files.kind(path) == .Missing && s.files.kind(strings.concatenate({path, ".meta"}, context.temp_allocator)) == .Missing {
			return path
		}
	}
}

// The GUID a resource's .meta gives it; "" without one.
@(private = "file")
meta_guid :: proc(s: Services, path: string) -> string {
	data, ok := s.files.read_file(strings.concatenate({path, ".meta"}, context.temp_allocator), context.temp_allocator)
	if !ok {
		return ""
	}
	value, err := json.parse(data, .JSON5, true, context.temp_allocator)
	if err != nil {
		return ""
	}
	if object, is_object := value.(json.Object); is_object {
		if guid, is_string := object["guid"].(json.String); is_string {
			return strings.clone(guid)
		}
	}
	return ""
}

// Writes a .meta with a new GUID beside path (never over one) and returns it.
@(private = "file")
new_meta :: proc(s: Services, path: string, files: ^[dynamic]Output_File) -> string {
	meta := strings.concatenate({path, ".meta"})
	if s.files.kind(meta) != .Missing {
		return meta_guid(s, path)
	}
	random: [16]byte
	crypto.rand_bytes(random[:])
	guid := vmdl.guid_text(random)
	if write_bytes(s, meta, transmute([]byte)vmdl.write_resource_meta(guid, context.temp_allocator)) {
		append(files, Output_File{path = meta, kind = .Anim, note = guid})
	}
	return guid
}

@(private = "file")
extension_list :: proc() -> string {
	extensions := BATCH_EXTENSIONS
	return strings.join(extensions[:], ", ", context.temp_allocator)
}

// Everything a batch wrote as one export: the model, every source's files
// and clips in order, and their notes.
retarget_batch_written :: proc(r: Batch_Result, allocator := context.allocator) -> (all: Export_Result) {
	files := make([dynamic]Output_File, allocator)
	clips := make([dynamic]Output_Clip, allocator)
	notes := make([dynamic]string, allocator)
	for item in r.items {
		if item.error != "" {
			continue
		}
		w := item.result.written
		all.vmdl, all.written = w.vmdl, all.written || w.written
		all.graph_references += w.graph_references
		append(&files, ..w.files)
		append(&clips, ..w.clips)
		append(&notes, ..w.notes)
	}
	append(&files, ..r.graph.files)
	all.files, all.clips, all.notes = files[:], clips[:], notes[:]
	return
}
