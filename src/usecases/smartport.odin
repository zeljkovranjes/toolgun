// Smart Port: bring a model's animation setup to another character, without
// changing either (humanoid-retargeter's SmartPortHeadless, with its dialog's
// second mode). The source is recovered from its compiled files; its clips
// are retargeted onto the target's skeleton on the way. Two modes:
//
//   Setup  the source's animations, events, rig settings, graph, attachments,
//          IK targets and constraints, with the target's mesh, materials and
//          collision;
//   Add    the target's own animations and graph stay the default; the
//          source's clips are added and chosen through a graph selector.
//
// Everything goes to a new model and folder in the target's project; nothing
// existing is overwritten.
package usecases

import "base:runtime"
import "core:fmt"
import "core:mem/virtual"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"

import "../domain"
import "../formats/dmx"
import "../formats/kv3"
import "../formats/model"
import "../formats/resource"
import "../formats/vmdl"
import "../jsondoc"

Smartport_Mode :: enum u8 {
	Setup,
	Add,
}

Smartport_Request :: struct {
	// The model whose animations are brought over: an asset path
	// (models/citizen/citizen.vmdl), or a .vmdl or .vmdl_c file with its
	// compiled file beside it.
	source:  string,
	// An editable project .vmdl, or a skinned character to import with Setup.
	target:  string,
	mode:    Smartport_Mode,
	// An asset folder in the target's project, and the new model's name.
	folder:  string,
	name:    string,
	// The source's graph (asset path): its AnimGraph1 .vanmgrph, or an
	// AnimGraph2 .ag (a model's AnimGraph2 graph is often assigned on its
	// renderer, not in the model); "" for the ones its model names.
	graph:   string,
	// Folders holding assets by asset path, searched before the source's and
	// target's own (their projects, the install's addons).
	roots:   []string,
	// Target lists kept beside the source's (Setup), e.g. GameDataList.
	keep:    []string,
	// Target bones for roles the mapping misses.
	roles:   map[domain.Role]string,
	engine:  string,
	// The clips an Add port takes (--only, --exclude), and whether it keeps
	// one of each set of duplicate clips (--dedupe).
	choice:  domain.Clip_Choice,
	dedupe:  bool,
	// On (--proportion-trick on): reference the source's clips when the
	// skeletons match instead of copying them. Off by default.
	proportions: Smartport_Proportions,
}

// The proportion trick: a target on the source's skeleton (bones matched by
// name, rests alike) plays the source's own clips, referenced, with its
// proportions layered over them (AnimGraph1: the source's animation list as
// prefabs with a proportions delta layered on each sequence; AnimGraph2: the
// source's .ag with an additive proportions pose over its output), instead of
// a copy of every clip.
Smartport_Proportions :: enum u8 {
	Off,
	On,
}

// A clip the duplicate check found holding the same motion as an earlier one.
Smartport_Duplicate :: struct {
	clip, of: string,
	kind:     domain.Dup_Kind,
}

Smartport_Stage :: enum u8 {
	Reading,
	Fitting,
	Clips,
	Graph,
	Writing,
	Done,
}

SMARTPORT_STAGE_TEXT := [Smartport_Stage]string {
	.Reading = "Reading the source and target",
	.Fitting = "Fitting the source's rig to the target",
	.Clips   = "Retargeting the source's clips",
	.Graph   = "Porting the animation graph",
	.Writing = "Writing the new model",
	.Done    = "Done",
}

// Where a port is, for a progress bar; cancelled stops it between clips.
Smartport_Progress :: struct {
	stage:     Smartport_Stage,
	done:      int,
	total:     int,
	cancelled: bool,
}

smartport_progress_read :: proc(p: ^Smartport_Progress) -> (stage: Smartport_Stage, done, total: int) {
	return sync.atomic_load(&p.stage), sync.atomic_load(&p.done), sync.atomic_load(&p.total)
}

Smartport_Pair :: struct {
	source, target: string,
}

Smartport_Result :: struct {
	// The new model's file and asset path, its graphs' asset paths ("" for a
	// graph system it does not use).
	model_file:   string,
	model_path:   string,
	graph_path:   string,
	graph2_path:  string,
	// Asset paths of every file written.
	files:        []string,
	sequences:    []string,
	// Source bone to the target bone that took its place.
	bone_map:     []Smartport_Pair,
	motion_scale: f32,
	// False when the skeletons matched and the clips were copied as they are.
	retargeted:   bool,
	// Add: the clips the selector offers and its parameter.
	clips:        []domain.Smartport_Clip,
	parameter:    string,
	// Clips played through the proportions layer, referenced (none copied),
	// and the layer's clip ("" when the trick was not used).
	referenced:   int,
	proportions:  string,
	// Clips holding the same motion as another, and those left out (by the
	// choice or --dedupe).
	duplicates:   []Smartport_Duplicate,
	left_out:     []string,
	warnings:     []string,
	// Wall time per stage, then the work each kind of step took summed over
	// every thread (more than the wall time when clips run in parallel).
	timings:      []Smartport_Timing,
}

Smartport_Timing :: struct {
	stage:   string,
	seconds: f64,
}

// The kinds of per-clip work a port times, summed over its threads.
Smartport_Work :: enum u8 {
	Decode,
	Take,
	Retarget,
	Write,
}

SMARTPORT_WORK_TEXT := [Smartport_Work]string {
	.Decode   = "decode clips (sum)",
	.Take     = "read source takes (sum)",
	.Retarget = "retarget (sum)",
	.Write    = "write DMX/.anim (sum)",
}

@(private)
Smartport_Clock :: struct {
	work: [Smartport_Work]i64,
}

@(private)
clock_add :: proc(c: ^Smartport_Clock, work: Smartport_Work, since: time.Tick) {
	if c != nil {
		sync.atomic_add(&c.work[work], i64(time.tick_since(since)))
	}
}

// What one clip job may hold at once: a source take's FBX parsed with its
// clip, or a long compiled clip sampled and retargeted.
@(private)
SMARTPORT_CLIP_BYTES :: 192 << 20

// What clip jobs running at once keep: their results go to the port's
// allocator, one job at a time.
@(private)
Smartport_Keep :: struct {
	lock:      sync.Mutex,
	allocator: runtime.Allocator,
}

@(private)
keep_string :: proc(k: ^Smartport_Keep, text: string) -> string {
	sync.guard(&k.lock)
	return strings.clone(text, k.allocator)
}

// Runs work on items 0..<count on the machine's threads (as many as the free
// memory holds at SMARTPORT_CLIP_BYTES each), each item with its own scratch
// as context.allocator and temp_allocator, gone when it returns: what an item
// keeps goes through a Smartport_Keep.
@(private)
smartport_parallel :: proc(s: Services, count: int, data: rawptr, work: proc(data: rawptr, item: int)) {
	threads := s.system.threads != nil ? s.system.threads() : 4
	available := s.system.available_memory != nil ? s.system.available_memory() : 0
	threads = clamp(domain.memory_threads(threads, available, SMARTPORT_CLIP_BYTES), 1, 32)
	Pool :: struct {
		data: rawptr,
		work: proc(data: rawptr, item: int),
	}
	pool := Pool{data, work}
	domain.parallel_for(count, domain.parallel_workers(count, threads, 1), &pool, proc(data: rawptr, worker, item: int) {
		p := (^Pool)(data)
		arena, temp: virtual.Arena
		if virtual.arena_init_growing(&arena) != nil || virtual.arena_init_growing(&temp) != nil {
			panic("out of memory")
		}
		defer virtual.arena_destroy(&arena)
		defer virtual.arena_destroy(&temp)
		context.allocator = virtual.arena_allocator(&arena)
		context.temp_allocator = virtual.arena_allocator(&temp)
		p.work(p.data, item)
	})
}

@(private)
Smartport_Files :: struct {
	s:     Services,
	roots: []string,
}

// An asset's editable source, by asset path.
@(private)
source_text :: proc(f: ^Smartport_Files, path: string) -> (text: string, ok: bool) {
	file := resolve(f.s, f.roots, path)
	if file == "" {
		return "", false
	}
	data, read := f.s.files.read_file(file, context.allocator)
	return string(data), read
}

// An asset's compiled file, by asset path (with or without _c).
@(private)
compiled_file :: proc(f: ^Smartport_Files, path: string) -> string {
	p := path
	if strings.has_suffix(strings.to_lower(p, context.temp_allocator), "_c") {
		p = p[:len(p) - 2]
	}
	return resolve(f.s, f.roots, strings.concatenate({p, "_c"}, context.temp_allocator))
}

@(private)
read_document :: proc(text, what: string) -> (doc: kv3.Document, error: string) {
	doc, error = kv3.parse_document(text)
	if error != "" {
		error = fmt.aprintf("%s: %s", what, error)
	}
	return
}

// The project Assets folder a file lies in, and its asset path there.
smartport_asset_path :: proc(file: string, allocator := context.allocator) -> (assets, path: string, ok: bool) {
	clean, _ := strings.replace_all(file, `\`, "/", allocator)
	folder := filepath.dir(clean)
	for _ in 0 ..< 32 {
		if strings.equal_fold(filepath.base(folder), "Assets") {
			relative := strings.trim_left(clean[len(folder):], "/")
			return folder, relative, true
		}
		parent := filepath.dir(folder)
		if parent == folder {
			break
		}
		folder = parent
	}
	return "", "", false
}

// The skeleton of a compiled model, as domain bones (engine space).
smartport_compiled_skeleton :: proc(m: resource.Model, allocator := context.allocator) -> domain.Skeleton {
	bones := make([]model.Bone, len(m.bones), allocator)
	for b, i in m.bones {
		bones[i] = {name = b.name, parent = b.parent, rest = {b.position, b.rotation, {1, 1, 1}}}
	}
	return {bones = bones, up_axis = .Z, unit_meters = 0.0254, unit_stated = true}
}

// A model's skeleton in s&box's engine space as it compiles: its compiled
// file's when there is one beside it, else read from its meshes and turned
// from their up axis onto Z.
smartport_target_skeleton :: proc(s: Services, file, engine: string, allocator := context.allocator) -> (skeleton: domain.Skeleton, error: string) {
	compiled := strings.concatenate({file, "_c"}, context.temp_allocator)
	if s.files.kind(compiled) == .File {
		data, ok := s.files.read_file(compiled, allocator)
		if !ok {
			return {}, fmt.aprintf("cannot read %s", compiled)
		}
		m, model_error := resource.read_model(data, allocator)
		if model_error != "" {
			return {}, fmt.aprintf("%s: %s", compiled, model_error)
		}
		return smartport_compiled_skeleton(m, allocator), ""
	}
	return smartport_mesh_skeleton(s, file, engine, allocator)
}

// A model's skeleton read from its meshes as it compiles: in engine units
// (its modifiers' and imports' scales applied), turned from their up axis
// onto Z, its bones named as the compiler names them.
smartport_mesh_skeleton :: proc(s: Services, file, engine: string, allocator := context.allocator) -> (skeleton: domain.Skeleton, error: string) {
	source, open_error := retarget_open(s, file, allocator, engine, images = false)
	if open_error != "" {
		return {}, open_error
	}
	skeleton = domain.engine_space(source.skeleton, allocator)
	bones := make([]model.Bone, len(skeleton.bones), allocator)
	for b, i in skeleton.bones {
		bones[i] = b
		bones[i].name = vmdl.compiled_node_name(b.name, allocator)
	}
	skeleton.bones = bones
	return skeleton, ""
}

// Where a port's new model goes, checked: a plain name, a folder inside the
// target project's Assets, nothing there yet.
@(private = "file")
Smartport_Output :: struct {
	assets, target_file, target_asset: string,
	folder, name:                       string,
	model_path, data_folder, graph_path: string,
	graph2_path:                        string,
	model_file:                         string,
}

@(private = "file")
smartport_output :: proc(s: Services, request: Smartport_Request, allocator := context.allocator) -> (o: Smartport_Output, error: string) {
	context.allocator = allocator
	o.name = strings.trim_space(request.name)
	if strings.has_suffix(strings.to_lower(o.name, context.temp_allocator), ".vmdl") {
		o.name = o.name[:len(o.name) - 5]
	}
	if o.name == "" || o.name == "." || o.name == ".." || strings.contains_any(o.name, `/\:*?"<>|`) {
		return {}, "Use a plain file name for the new model."
	}
	o.target_file = s.files.absolute_path(request.target, allocator)
	o.assets, o.target_asset, _ = smartport_asset_path(o.target_file)
	importing := !strings.equal_fold(filepath.ext(o.target_file), ".vmdl")
	if importing && request.mode == .Add {
		return {}, "This character has no graph to add clips to. Give it the whole setup of the other model."
	}
	o.folder, _ = strings.replace_all(strings.trim_space(request.folder), `\`, "/")
	if filepath.is_abs(o.folder) {
		root, folder, inside := smartport_asset_path(strings.concatenate({strings.trim_right(o.folder, "/"), "/model.vmdl"}))
		if !inside || !importing && root != o.assets {
			return {}, "Choose a folder inside the project's Assets."
		}
		o.assets, o.folder = root, filepath.dir(folder)
	}
	if o.assets == "" {
		return {}, "Choose an output folder inside a project's Assets. An editable VMDL must be in that project."
	}
	o.folder = strings.trim(o.folder, "/")
	if o.folder == "" {
		return {}, "Specify an output folder inside Assets."
	}
	for part in strings.split(o.folder, "/", context.temp_allocator) {
		if part == ".." || part == "." || part == "" {
			return {}, "The output folder must stay inside Assets."
		}
	}
	o.folder = asset_output_folder(s, o.assets, o.folder)
	o.model_path = fmt.aprintf("%s/%s.vmdl", o.folder, o.name)
	// In lower case: an imported character's materials are in it
	// (asset_output_folder).
	o.data_folder = fmt.aprintf("%s/%s_smart_port", o.folder, strings.to_lower(o.name, context.temp_allocator))
	o.graph_path = fmt.aprintf("%s/graphs/%s.vanmgrph", o.data_folder, o.name)
	o.graph2_path = fmt.aprintf("%s/graphs/%s.ag", o.data_folder, o.name)
	o.model_file = join({o.assets, o.model_path})
	if reason := protected(s, o.model_file, request.engine); reason != "" {
		return {}, reason
	}
	data_root := join({o.assets, o.data_folder}, context.temp_allocator)
	if s.files.kind(o.model_file) != .Missing || s.files.kind(strings.concatenate({o.model_file, "_c"}, context.temp_allocator)) != .Missing || s.files.kind(data_root) != .Missing {
		return {}, "That Smart Port output already exists. Choose another name; existing files are never overwritten."
	}
	return o, ""
}

// Why a port cannot start, in the words it would fail with; "" when it can.
// Only the inputs and the disk are looked at, not the models' contents.
smartport_problem :: proc(s: Services, request: Smartport_Request) -> string {
	context.allocator = context.temp_allocator
	if strings.trim_space(request.source) == "" {
		return "Choose the model with the animations."
	}
	target := strings.trim_space(request.target)
	if target == "" {
		return "Choose a character."
	}
	if s.files.kind(target) != .File {
		return fmt.tprintf("Cannot find the character file: %s", target)
	}
	_, error := smartport_output(s, request)
	return error
}

// Ports request.source onto request.target. progress may be nil.
smartport_port :: proc(s: Services, request: Smartport_Request, progress: ^Smartport_Progress = nil, allocator := context.allocator) -> (result: Smartport_Result, error: string) {
	context.allocator = allocator
	set_stage :: proc(p: ^Smartport_Progress, stage: Smartport_Stage, total := 0) {
		if p != nil {
			sync.atomic_store(&p.stage, stage)
			sync.atomic_store(&p.done, 0)
			sync.atomic_store(&p.total, total)
		}
	}
	set_stage(progress, .Reading)
	warnings := make([dynamic]string)
	timings := make([dynamic]Smartport_Timing)
	clock: Smartport_Clock
	phase := time.tick_now()
	lap :: proc(timings: ^[dynamic]Smartport_Timing, phase: ^time.Tick, stage: string) {
		append(timings, Smartport_Timing{stage, time.duration_seconds(time.tick_since(phase^))})
		phase^ = time.tick_now()
	}
	keep := Smartport_Keep{allocator = allocator}

	o, output_error := smartport_output(s, request)
	if output_error != "" {
		return {}, output_error
	}
	assets, target_file, target_asset := o.assets, o.target_file, o.target_asset
	model_path, data_folder, model_file := o.model_path, o.data_folder, o.model_file
	// A port that fails or is cancelled takes back what it wrote: its new
	// folder (nothing else is in it) and the model, if it got that far.
	started := false
	defer if error != "" && started {
		s.files.remove_tree(join({assets, data_folder}, context.temp_allocator))
		s.files.remove_tree(model_file)
	}

	// The source, compiled, and the folders assets resolve against.
	roots := make([dynamic]string)
	append(&roots, ..request.roots)
	append(&roots, ..content_roots(s, target_file, request.engine))
	source_file := request.source
	if s.files.kind(source_file) == .File {
		source_file = s.files.absolute_path(source_file, allocator)
		if !strings.has_suffix(strings.to_lower(source_file, context.temp_allocator), "_c") {
			source_file = strings.concatenate({source_file, "_c"})
		}
		append(&roots, ..content_roots(s, source_file, request.engine))
	}
	files := Smartport_Files{s, roots[:]}
	if s.files.kind(source_file) != .File {
		source_file = compiled_file(&files, request.source)
	}
	if source_file == "" {
		return {}, fmt.aprintf("The compiled source model %s is not in the content roots.", request.source)
	}
	source_data, read_ok := s.files.read_file(source_file, allocator)
	if !read_ok {
		return {}, fmt.aprintf("cannot read %s", source_file)
	}
	m, model_error := resource.read_model(source_data)
	if model_error != "" {
		return {}, fmt.aprintf("%s: %s", source_file, model_error)
	}
	source := smartport_compiled_skeleton(m)

	// Import directly into the new port's data folder. Only the final model
	// is a deliverable; it references the imported mesh and materials there.
	written := make([dynamic]string)
	if !strings.equal_fold(filepath.ext(target_file), ".vmdl") {
		started = true
		target_asset = fmt.aprintf("%s/character.vmdl", data_folder)
		staged := join({assets, target_asset})
		imported, import_error := retarget_export(s, target_file, staged, {no_clips = true}, request.engine)
		if import_error != "" {
			return {}, import_error
		}
		target_file = staged
		for file in imported.files {
			if file.kind != .Model {
				_, asset, _ := smartport_asset_path(file.path)
				append(&written, asset)
			}
		}
		append(&warnings, ..imported.notes)
	}
	target_bytes, target_ok := s.files.read_file(target_file, allocator)
	if !target_ok {
		return {}, fmt.aprintf("cannot read %s", target_file)
	}
	target_doc, target_error := read_document(string(target_bytes), target_asset)
	if target_error != "" {
		return {}, target_error
	}
	target, skeleton_error := smartport_target_skeleton(s, target_file, request.engine)
	if skeleton_error != "" {
		return {}, skeleton_error
	}
	if target_file != o.target_file {
		s.files.remove_tree(target_file)
	}
	// The target's modifiers scale everything its model holds into engine
	// units: what the port writes for it is divided by that scale first.
	units, units_error := domain.smartport_source_scale(target_doc)
	if units_error != "" {
		return {}, units_error
	}

	// The graphs: the source's (its AnimGraph2 .ag, when it has one, beside or
	// instead of its .vanmgrph) and, adding clips, the target's, whose graph
	// system the port follows.
	requested, _ := strings.replace_all(request.graph, `\`, "/")
	// A graph picked as a file is the asset its Assets folder holds.
	if requested != "" && s.files.kind(requested) == .File {
		if graph_assets, path, inside := smartport_asset_path(s.files.absolute_path(requested, context.temp_allocator)); inside {
			requested = path
			inject_at(&roots, 0, graph_assets)
			files.roots = roots[:]
		}
	}
	source_graph2 := ""
	graph_asset := ""
	if strings.has_suffix(strings.to_lower(requested, context.temp_allocator), ".ag") {
		source_graph2 = requested
	} else if requested != "" && request.mode == .Setup {
		graph_asset = requested
	}
	for r in m.resource.references {
		lower := strings.to_lower(r, context.temp_allocator)
		if source_graph2 == "" && strings.has_suffix(lower, ".ag") {
			source_graph2 = r
		}
		if request.mode == .Setup && graph_asset == "" && strings.has_suffix(lower, ".vanmgrph") {
			graph_asset = r
		}
	}
	target_graph2 := ""
	if request.mode == .Add {
		target_graph2 = kv3.text_of(domain.vmdl_root(&target_doc), domain.ANIMGRAPH2_VMDL_KEY)
		target_graph2, _ = strings.replace_all(target_graph2, `\`, "/")
		graph_asset = kv3.text_of(domain.vmdl_root(&target_doc), "anim_graph_name")
		if graph_asset == "" && target_graph2 == "" {
			return {}, "The target needs a working animation graph to extend; use the source's setup instead."
		}
	} else if graph_asset == "" && source_graph2 == "" {
		return {}, "The source has no animation graph (an AnimGraph1 .vanmgrph or an AnimGraph2 .ag)."
	}
	if len(m.animations) == 0 && source_graph2 == "" {
		return {}, "The source has no animations."
	}
	graph_asset, _ = strings.replace_all(graph_asset, `\`, "/")
	// The AnimGraph1 graph the port writes: the source's (Setup) or the
	// target's extended (Add), none for an AnimGraph2 target.
	has_graph := graph_asset != "" && (request.mode == .Setup || target_graph2 == "")
	graph: kv3.Document
	if has_graph {
		graph_owner := request.mode == .Setup ? "source" : "target"
		graph_text, graph_found := source_text(&files, graph_asset)
		if !graph_found {
			compiled := compiled_file(&files, graph_asset)
			if compiled == "" {
				return {}, fmt.aprintf("The %s's animation graph is not in the content roots: %s", graph_owner, graph_asset)
			}
			data, ok := s.files.read_file(compiled, allocator)
			if !ok {
				return {}, fmt.aprintf("cannot read %s", compiled)
			}
			r, read_error := resource.read(data)
			if read_error != "" {
				return {}, fmt.aprintf("%s: %s", compiled, read_error)
			}
			text, text_error := resource.data_text(r)
			if text_error != "" {
				return {}, fmt.aprintf("%s: %s", compiled, text_error)
			}
			graph_text = text
		}
		graph_error: string
		if graph, graph_error = read_document(graph_text, graph_asset); graph_error != "" {
			return {}, graph_error
		}
	}
	// AnimGraph2 compiles a graph only from its .ag source.
	graph2: jsondoc.Value
	if source_graph2 != "" {
		text, found := source_text(&files, source_graph2)
		if !found {
			return {}, fmt.aprintf("The source's AnimGraph2 graph %s has no editable .ag source, only its compiled file, so Smart Port can't port it.", source_graph2)
		}
		parse_error: string
		if graph2, parse_error = domain.animgraph2_parse(text); parse_error != "" {
			return {}, fmt.aprintf("%s: %s", source_graph2, parse_error)
		}
	}
	target_graph: jsondoc.Value
	if target_graph2 != "" {
		text, found := source_text(&files, target_graph2)
		if !found {
			return {}, fmt.aprintf("The target's AnimGraph2 graph %s has no editable .ag source, only its compiled file, so Smart Port can't extend it.", target_graph2)
		}
		parse_error: string
		if target_graph, parse_error = domain.animgraph2_parse(text); parse_error != "" {
			return {}, fmt.aprintf("%s: %s", target_graph2, parse_error)
		}
		if missing := ag2_target_source_error(&files, target_graph2, target_graph); missing != "" {
			return {}, missing
		}
	}

	// Subgraphs the graph reaches, for IK goals.
	subgraphs := make([dynamic]kv3.Document)
	if request.mode == .Setup && has_graph {
		seen := make(map[string]bool, context.temp_allocator)
		queue := make([dynamic]string, context.temp_allocator)
		append(&queue, ..domain.smartport_subgraph_references(&graph.root))
		for len(queue) > 0 {
			path := pop_front(&queue)
			key := strings.to_lower(path, context.temp_allocator)
			if seen[key] {
				continue
			}
			seen[key] = true
			text, ok := source_text(&files, path)
			if !ok {
				append(&warnings, fmt.aprintf("Subgraph %s has no editable source in the content roots; its IK goals are not fitted.", path))
				continue
			}
			doc, doc_error := read_document(text, path)
			if doc_error != "" {
				return {}, doc_error
			}
			append(&subgraphs, doc)
			append(&queue, ..domain.smartport_subgraph_references(&doc.root))
		}
	}

	// The rig, when the skeletons differ.
	lap(&timings, &phase, "read source and target")
	set_stage(progress, .Fitting)
	presets := retarget_presets(s)
	rig: ^domain.Smartport_Rig
	if domain.smartport_compatibility_error(target, source) != "" {
		goals := make(map[string]string)
		bone_names := make([]string, len(m.bones), context.temp_allocator)
		for b, i in m.bones {
			bone_names[i] = b.name
		}
		attachment_bones: [dynamic]string
		if request.mode == .Setup {
			// An AnimGraph2 source's IK goals are its .ag's.
			if source_graph2 != "" {
				if e := ag2_ik_goals(graph2, source, &goals); e != "" {
					return {}, e
				}
			} else {
				if e := domain.smartport_ik_targets(&m.keyvalues, bone_names, &graph.root, &goals); e != "" {
					return {}, e
				}
				for &sub in subgraphs {
					if e := domain.smartport_ik_targets(&m.keyvalues, bone_names, &sub.root, &goals); e != "" {
						return {}, e
					}
				}
			}
			attachment_bones = smartport_attachment_bones(m)
		}
		// Role bones as the target compiles them (mixamorig:Hips is mixamorig_Hips).
		roles := make(map[domain.Role]string, len(request.roles))
		for role, bone in request.roles {
			roles[role] = vmdl.compiled_node_name(bone)
		}
		made, rig_error := domain.smartport_rig_make({
			source           = source,
			target           = target,
			presets          = presets,
			goals            = goals,
			attachment_bones = attachment_bones[:],
			use_attachments  = request.mode == .Setup,
			target_roles     = roles,
		})
		if rig_error != "" {
			return {}, rig_error
		}
		rig = new_clone(made)
	}
	if sync_cancelled(progress) {
		return {}, "Cancelled."
	}
	lap(&timings, &phase, "fit rig")
	if request.mode == .Setup && (domain.clip_choice_any(request.choice) || request.dedupe) {
		return {}, "Use the source's setup ports every clip its graph plays: --only, --exclude and --dedupe choose the clips a port adds (--mode add)."
	}
	trick := smartport_trick(&files, request, source_file, string(target_bytes), &m, rig, source, target, source_graph2, graph2, &warnings)

	// Duplicates among the source's sequences, and the ones an Add port
	// leaves out: not chosen, or a later duplicate with --dedupe; never a
	// hidden helper or one another sequence names.
	duplicates := make([dynamic]Smartport_Duplicate)
	left_out := make([dynamic]string)
	hidden := make([]bool, len(m.animations), context.temp_allocator)
	for a, i in m.animations {
		hidden[i] = a.hidden || a.worldspace
	}
	sequence_of := smartport_duplicates(smartport_sequence_dups(s, &m, &source, &keep), &duplicates, hidden)
	lap(&timings, &phase, "duplicate check")
	recovered := resource.recover_model(&m)
	recovered_text := kv3.write_document(recovered.vmdl, .Six_Decimals)
	drop := make([]bool, len(m.animations))
	dropped := make(map[string]bool, 16, context.temp_allocator)
	if request.mode == .Add {
		seen := request.dedupe ? make([]bool, len(m.animations), context.temp_allocator) : nil
		for a, i in m.animations {
			if hidden[i] || (domain.clip_chosen(request.choice, a.name) && first_selected_clip(seen, i, sequence_of[i])) {
				continue
			}
			if strings.count(recovered_text, fmt.tprintf("\"%s\"", a.name)) <= 1 {
				drop[i] = true
				dropped[strings.to_lower(a.name, context.temp_allocator)] = true
				append(&left_out, a.name)
			}
		}
	}

	// The source's ModelDoc and its clips, retargeted, in the new folder, a
	// clip per thread; none when the trick references them.
	set_stage(progress, .Clips, len(m.animations))
	started = true
	rebase := make(map[string]string)
	clips := make([dynamic]domain.Smartport_Clip)
	sequence_additive := make([]bool, len(m.animations))
	sequence_assets := make([]string, len(m.animations))
	for _, i in m.animations {
		relative := recovered.files[i]
		if strings.to_lower(relative, context.temp_allocator) in rebase {
			return {}, fmt.aprintf("Recovery produced duplicate files: %s", relative)
		}
		sequence_assets[i] = fmt.aprintf("%s/source/%s", data_folder, relative)
		rebase[strings.to_lower(relative)] = sequence_assets[i]
	}
	Sequences :: struct {
		s:        Services,
		m:        ^resource.Model,
		rig:      ^domain.Smartport_Rig,
		units:    f32,
		assets:   string,
		files:    []string,
		out:      []Written_Clip,
		drop:     []bool,
		progress: ^Smartport_Progress,
		clock:    ^Smartport_Clock,
		keep:     ^Smartport_Keep,
	}
	job := Sequences{s, &m, rig, units, assets, sequence_assets, make([]Written_Clip, len(m.animations)), drop, progress, &clock, &keep}
	if !trick.ag1 {
		smartport_parallel(s, len(m.animations), &job, proc(data: rawptr, i: int) {
			j := (^Sequences)(data)
			if j.drop[i] {
				return
			}
			if sync_cancelled(j.progress) {
				j.out[i].error = "Cancelled."
				return
			}
			out := write_clip(j.s, j.m, j.m.animations[i], j.rig, j.units, join({j.assets, j.files[i]}), j.clock)
			if out.error != "" {
				out.error = keep_string(j.keep, out.error)
			}
			j.out[i] = out
			sync_add_done(j.progress)
		})
	}
	for a, i in m.animations {
		if drop[i] {
			continue
		}
		if trick.ag1 {
			sequence_additive[i] = a.delta
			append(&clips, domain.Smartport_Clip{a.name, a.looping, a.delta, hidden[i]})
			continue
		}
		if job.out[i].error != "" {
			return {}, job.out[i].error
		}
		sequence_additive[i] = job.out[i].additive
		append(&written, sequence_assets[i])
		append(&clips, domain.Smartport_Clip{a.name, a.looping, job.out[i].additive, hidden[i]})
	}
	lap(&timings, &phase, "sequences")
	// The recovered text as the library reads it back: six decimals.
	source_doc, source_doc_error := kv3.parse_document(recovered_text)
	if source_doc_error != "" {
		return {}, source_doc_error
	}
	if len(dropped) > 0 {
		smartport_drop_sequences(&source_doc, dropped)
	}
	domain.smartport_rebase(&source_doc.root, rebase, true)
	domain.smartport_to_source_units(&source_doc.root, units)
	reader := ag2_reader_make(&files, &keep, &clock)
	defer ag2_reader_destroy(&reader)
	if source_graph2 != "" {
		// The graph's clips in the duplicate check; an Add port leaves out
		// those not chosen and, with --dedupe, later duplicates.
		animations := domain.animgraph2_animations(graph2)
		of := smartport_duplicates(ag2_dups(&reader, animations), &duplicates)
		lap(&timings, &phase, "AnimGraph2 duplicate check")
		if request.mode == .Add {
			chosen := make([dynamic]string, context.temp_allocator)
			seen := request.dedupe ? make([]bool, len(animations), context.temp_allocator) : nil
			for animation, i in animations {
				stem := domain.animgraph2_animation_stem(animation)
				if domain.clip_chosen(request.choice, stem, animation) && first_selected_clip(seen, i, of[i]) {
					append(&chosen, animation)
				} else {
					append(&left_out, stem)
				}
			}
			// The clips an AnimGraph2 source's graph plays join its sequences.
			e := smartport_graph2_sequences(&reader, graph2, chosen[:], &source_doc, assets, data_folder, rig, source, rig != nil ? rig.target : target, units, &clips, &written, progress)
			if e != "" {
				return {}, e
			}
			lap(&timings, &phase, "AnimGraph2 clips")
		}
	}

	set_stage(progress, .Graph)
	graph_path := has_graph ? o.graph_path : ""
	graph2_path := ""
	with_skeleton, with_error := domain.smartport_with_skeleton(target_doc, target, units)
	if with_error != "" {
		return {}, with_error
	}
	vmdl: kv3.Document
	apply_error: string
	if rig == nil {
		vmdl, apply_error = domain.smartport_apply(with_skeleton, source_doc, o.graph_path)
	} else {
		vmdl, apply_error = domain.smartport_apply_retargeted(with_skeleton, source_doc, o.graph_path, rig, units)
	}
	if apply_error != "" {
		return {}, apply_error
	}
	outputs := make(map[string]kv3.Document)
	referenced := 0
	proportions := ""
	parameter := ""
	playable := make([dynamic]domain.Smartport_Clip)
	if request.mode == .Setup {
		if rig != nil {
			vmdl = domain.smartport_align_attachments(rig, vmdl, source_doc)
			vmdl = domain.smartport_align_influences(rig, vmdl, source_doc)
		}
		vmdl = domain.smartport_keep_target_entries(vmdl, target_doc, request.keep, &warnings)
		if has_graph {
			if rig != nil {
				subgraph_reader := domain.Subgraph_Reader{&files, proc(data: rawptr, path: string) -> (doc: kv3.Document, ok: bool) {
					text, found := source_text((^Smartport_Files)(data), path)
					if !found {
						return {}, false
					}
					parse_error: string
					doc, parse_error = kv3.parse_document(text)
					return doc, parse_error == ""
				}}
				copy := domain.smartport_rebase_graph(graph, rig.bone_names, subgraph_reader, fmt.tprintf("%s/graphs/subgraphs", data_folder))
				graph = copy.graph
				for path, doc in copy.subgraphs {
					outputs[path] = doc
				}
				for path in copy.unread {
					append(&warnings, fmt.aprintf("Subgraph %s has no editable source in the content roots; it still names the source's bones.", path))
				}
			}
			copied, copy_error := domain.stock_graph_copy_for_model(graph, model_path)
			if copy_error != "" {
				return {}, copy_error
			}
			outputs[graph_path] = copied
		}
		if source_graph2 != "" {
			lap(&timings, &phase, "model and graph")
			graph2_path = o.graph2_path
			if trick.ag2 {
				// The source's .ag and clips, referenced, with the target's
				// proportions layered over them.
				count, layer, e := smartport_reference_graph2(&files, graph2, assets, model_path, data_folder, graph2_path, target, &written)
				if e != "" {
					return {}, e
				}
				referenced += count
				proportions = layer
				lap(&timings, &phase, "AnimGraph2 proportions layer")
			} else {
				// The source's .ag, rebased onto a skeleton and clips made for the target.
				e := smartport_port_graph2(&reader, &m, graph2, &vmdl, assets, model_path, data_folder, o.name, graph2_path, rig, source, target, units, sequence_additive, &written, progress, &timings)
				if e != "" {
					return {}, e
				}
			}
			phase = time.tick_now()
			kv3.set(domain.vmdl_root(&vmdl), domain.ANIMGRAPH2_VMDL_KEY, kv3.make_string(graph2_path))
		}
		if trick.ag1 {
			// The sequences come back referenced, through the source's
			// animation list, once the model is written.
			if list := domain.vmdl_list(&vmdl, "AnimationList"); list != nil {
				kv3.set(list, "children", kv3.make_array())
			}
		}
		if !has_graph {
			// An AnimGraph2 source without an AnimGraph1 graph leaves none.
			kv3.set(domain.vmdl_root(&vmdl), "anim_graph_name", kv3.make_string(""))
		}
	} else {
		names: map[string]string
		merge_error: string
		// An AnimGraph2 target keeps its AnimGraph1 graph, if it has one,
		// beside the extended .ag.
		vmdl, names, merge_error = domain.smartport_merge_model(with_skeleton, vmdl, target_graph2 == "" ? graph_path : graph_asset)
		if merge_error != "" {
			return {}, merge_error
		}
		for c in clips {
			if !c.hidden {
				renamed := c
				renamed.name = names[c.name]
				append(&playable, renamed)
			}
		}
		if target_graph2 != "" {
			graph2_path = o.graph2_path
			kv3.set(domain.vmdl_root(&vmdl), domain.ANIMGRAPH2_VMDL_KEY, kv3.make_string(graph2_path))
			extend_error: string
			if parameter, extend_error = smartport_extend_graph2_files(&files, target_graph, &vmdl, assets, model_path, data_folder, graph2_path, playable[:], units, &written); extend_error != "" {
				return {}, extend_error
			}
		} else {
			extend_error: string
			ext: kv3.Document
			ext, parameter, extend_error = domain.smartport_extend_graph(graph, model_path, playable[:])
			if extend_error != "" {
				return {}, extend_error
			}
			outputs[graph_path] = ext
		}
	}

	set_stage(progress, .Writing)
	for path, doc in outputs {
		if !write_text_file(s, join({assets, path}), kv3.write_document(doc)) {
			return {}, fmt.aprintf("cannot write %s", path)
		}
		append(&written, path)
	}
	if request.mode == .Add && target_graph2 == "" {
		guide := fmt.aprintf("%s/clips.txt", data_folder)
		if !write_text_file(s, join({assets, guide}), domain.smartport_clip_guide(parameter, playable[:])) {
			return {}, fmt.aprintf("cannot write %s", guide)
		}
		append(&written, guide)
	}
	if !write_text_file(s, model_file, kv3.write_document(vmdl)) {
		return {}, fmt.aprintf("cannot write %s", model_file)
	}
	append(&written, model_path)
	lap(&timings, &phase, "model and graph")
	sequences := domain.smartport_sequences(vmdl)
	if trick.ag1 {
		count, layer, e := smartport_reference_sequences(s, assets, model_file, trick.source_vmdl, request.engine, &written)
		if e != "" {
			return {}, e
		}
		referenced += count
		if proportions == "" {
			proportions = layer
		}
		names := make([]string, len(m.animations))
		for a, i in m.animations {
			names[i] = a.name
		}
		sequences = names
		lap(&timings, &phase, "AnimGraph1 proportions layer")
	}
	slice.sort(written[:])
	for work in Smartport_Work {
		if ns := clock.work[work]; ns > 0 {
			append(&timings, Smartport_Timing{SMARTPORT_WORK_TEXT[work], time.duration_seconds(time.Duration(ns))})
		}
	}

	result = {
		model_file   = model_file,
		model_path   = model_path,
		graph_path   = request.mode == .Add && target_graph2 != "" ? "" : graph_path,
		graph2_path  = graph2_path,
		files        = written[:],
		sequences    = sequences,
		retargeted   = rig != nil,
		motion_scale = rig != nil ? rig.motion_scale : 1,
		clips        = playable[:],
		parameter    = parameter,
		referenced   = referenced,
		proportions  = proportions,
		duplicates   = duplicates[:],
		left_out     = left_out[:],
		warnings     = warnings[:],
		timings      = timings[:],
	}
	pairs := make([dynamic]Smartport_Pair)
	for b in m.bones {
		target_name := b.name
		if rig != nil {
			target_name = rig.bone_names[b.name]
		}
		append(&pairs, Smartport_Pair{b.name, target_name})
	}
	result.bone_map = pairs[:]
	set_stage(progress, .Done)
	return result, ""
}

// Whether a port was asked to stop.
@(private)
sync_cancelled :: proc(p: ^Smartport_Progress) -> bool {
	return p != nil && sync.atomic_load(&p.cancelled)
}

// Starts counting a stage's items anew.
@(private)
sync_store_total :: proc(p: ^Smartport_Progress, total: int) {
	if p != nil {
		sync.atomic_store(&p.done, 0)
		sync.atomic_store(&p.total, total)
	}
}

@(private)
sync_add_done :: proc(p: ^Smartport_Progress) {
	if p != nil {
		sync.atomic_add(&p.done, 1)
	}
}

@(private)
write_text_file :: proc(s: Services, path, text: string) -> bool {
	if !s.files.make_directory(filepath.dir(path)) {
		return false
	}
	return s.files.write_file(path, transmute([]byte)text)
}

// The source's attachment bones: every influence's bone the skeleton has
// (SmartPortAttachments.BoneNames).
smartport_attachment_bones :: proc(m: resource.Model, allocator := context.allocator) -> [dynamic]string {
	out := make([dynamic]string, allocator)
	for a in m.attachments {
		for inf in a.influences {
			i := resource.find_bone(m.bones, inf.bone)
			if i < 0 {
				continue
			}
			name := m.bones[i].name
			if !slice.contains(out[:], name) {
				append(&out, name)
			}
		}
	}
	return out
}

@(private)
Written_Clip :: struct {
	additive: bool,
	error:    string,
}

// Decodes one of the source's clips, retargets it with the rig (when there is
// one) and writes its DMX in the target's source units (engine units divided
// by units, which the target's modifiers scale back).
@(private)
write_clip :: proc(s: Services, m: ^resource.Model, a: resource.Animation, rig: ^domain.Smartport_Rig, units: f32, file: string, clock: ^Smartport_Clock = nil) -> (out: Written_Clip) {
	caller := context.allocator
	start := time.tick_now()
	arena, temp: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil || virtual.arena_init_growing(&temp) != nil {
		return {error = "out of memory"}
	}
	defer virtual.arena_destroy(&arena)
	defer virtual.arena_destroy(&temp)
	scratch := virtual.arena_allocator(&arena)
	// The retargeter's scratch, gone with the clip.
	context.temp_allocator = virtual.arena_allocator(&temp)
	ns := len(m.bones)
	nf := len(m.flex)
	frames := max(a.frames, 0)
	clip := model.Clip {
		name         = a.name,
		fps          = a.fps,
		frames       = frames,
		bone_count   = ns,
		translations = make([][3]f32, frames * ns, scratch),
		rotations    = make([]quaternion128, frames * ns, scratch),
		scales       = make([][3]f32, frames * ns, scratch),
	}
	weights := make([]f32, frames * nf, scratch)
	frame := resource.frame_make(m.bones, nf, scratch)
	for f in 0 ..< frames {
		resource.frame_clear(&frame, m.bones)
		resource.decode_frame(a, f, &frame)
		for b in 0 ..< ns {
			clip.translations[f * ns + b] = frame.positions[b]
			clip.rotations[f * ns + b] = frame.rotations[b]
			clip.scales[f * ns + b] = {1, 1, 1}
		}
		copy(weights[f * nf:], frame.datas)
	}
	clock_add(clock, .Decode, start)
	start = time.tick_now()
	skeleton := smartport_compiled_skeleton(m^, scratch)
	scale: f32 = 1
	if rig != nil {
		out.additive = a.delta || (frames > 0 && domain.smartport_is_delta_pose(rig, clip.translations[:ns]))
		context.allocator = scratch
		clip = domain.smartport_transfer(rig, clip, out.additive, scratch)
		skeleton = rig.target
		scale = rig.motion_scale
	} else {
		out.additive = a.delta
	}
	for &t in clip.translations {
		t /= units
	}
	if units != 1 {
		bones := make([]model.Bone, len(skeleton.bones), scratch)
		copy(bones, skeleton.bones)
		for &b in bones {
			b.rest.translation /= units
		}
		skeleton.bones = bones
	}
	motion: [][4]f32
	if len(a.movements) > 0 {
		motion = make([][4]f32, frames, scratch)
		for f in 0 ..< frames {
			position, angle := resource.movement_at(a, f32(f) / max(a.fps, 1))
			position *= scale / units
			motion[f] = {position.x, position.y, position.z, angle}
		}
	}
	clock_add(clock, .Retarget, start)
	start = time.tick_now()
	data := dmx.write_recovered_animation({
		skeleton  = skeleton,
		fps       = a.fps,
		frames    = frames,
		positions = clip.translations,
		rotations = clip.rotations,
		flex      = m.flex,
		weights   = weights,
		motion    = motion,
	}, filepath.stem(file), scratch)
	if !s.files.make_directory(filepath.dir(file)) || !s.files.write_file(file, data) {
		return {error = fmt.aprintf("cannot write %s", file, allocator = caller)}
	}
	clock_add(clock, .Write, start)
	return out
}
