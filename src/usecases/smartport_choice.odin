// Smart Port's choices beside the port itself: which clips an Add port
// takes (--only, --exclude, --dedupe), the duplicate check over the source's
// clips, and whether the proportion trick fits (the target plays the
// source's own clips, referenced, with its proportions layered over them).
package usecases

import "core:fmt"
import "core:path/filepath"
import "core:strings"
import "core:sync"

import "../domain"
import "../formats/dmx"
import "../formats/kv3"
import "../formats/model"
import "../formats/resource"
import "../formats/vmdl"
import "../jsondoc"

// Where the proportion trick applies to a port: its AnimGraph1 sequences
// (through the source's editable .vmdl) and its AnimGraph2 graph.
@(private)
Smartport_Trick :: struct {
	ag1, ag2:    bool,
	source_vmdl: string,
}

// Whether the target can play the source's own clips through a proportions
// layer: Use the source's setup, skeletons matching by bone names (no rig),
// rests alike; for the sequences, the source's .vmdl at hand and both models
// at one scale. Why not goes to warnings when the trick was otherwise on.
@(private)
smartport_trick :: proc(f: ^Smartport_Files, request: Smartport_Request, source_file, target_text: string, m: ^resource.Model, rig: ^domain.Smartport_Rig, source, target: domain.Skeleton, graph2_path: string, graph2: jsondoc.Value, warnings: ^[dynamic]string) -> (t: Smartport_Trick) {
	if request.mode != .Setup || rig != nil || request.proportions == .Off {
		return
	}
	s := f.s
	if graph2_path != "" {
		skeleton, reason := ag2_graph_skeleton(f, graph2)
		if reason == "" {
			reason = proportions_fit_skeletons(target, skeleton, "the target", filepath.base(graph2_path), 1, 1)
		}
		if reason == "" {
			t.ag2 = true
		} else {
			append(warnings, fmt.aprintf("AnimGraph2 clips are copied, not referenced: %s", reason))
		}
	}
	if len(m.animations) == 0 || (graph2_path != "" && !t.ag2) {
		return
	}
	vmdl_file := strings.trim_suffix(strings.trim_suffix(source_file, "_c"), "_C")
	if s.files.kind(vmdl_file) != .File {
		append(warnings, "Sequences are copied, not referenced: the source's .vmdl is not beside its compiled file.")
		return
	}
	data, ok := s.files.read_file(vmdl_file, context.temp_allocator)
	if !ok {
		return
	}
	content := Content{s, f.roots}
	source_doc, source_error := vmdl.read(string(data), {load_prefab, &content}, context.temp_allocator)
	target_doc, target_error := vmdl.read(target_text, {load_prefab, &content}, context.temp_allocator)
	if source_error != "" || target_error != "" {
		return
	}
	reason := proportions_fit_skeletons(target, source, "the target", filepath.base(vmdl_file), target_doc.scale, source_doc.scale)
	if list, _ := vmdl.animation_list_text(string(data)); reason == "" && list == "" {
		reason = fmt.aprintf("%s lists no animations of its own", filepath.base(vmdl_file))
	}
	if reason != "" {
		append(warnings, fmt.aprintf("Sequences are copied, not referenced: %s", reason))
		return
	}
	t.ag1 = true
	t.source_vmdl = strings.clone(vmdl_file)
	return
}

// An AnimGraph2 graph's compiled .skel as a domain skeleton without the
// engine's synthetic root.
@(private)
ag2_graph_skeleton :: proc(f: ^Smartport_Files, graph: jsondoc.Value, allocator := context.allocator) -> (skeleton: domain.Skeleton, error: string) {
	path, path_error := domain.animgraph2_skeleton_of(graph)
	if path_error != "" {
		return {}, path_error
	}
	file := compiled_file(f, path)
	if file == "" {
		return {}, fmt.aprintf("its skeleton %s has no compiled file", path)
	}
	data, ok := f.s.files.read_file(file, context.temp_allocator)
	if !ok {
		return {}, fmt.aprintf("cannot read %s", file)
	}
	compiled, read_error := resource.read_skeleton2(data, context.temp_allocator)
	if read_error != "" {
		return {}, fmt.aprintf("%s: %s", path, read_error)
	}
	first := compiled.synthetic_root ? 1 : 0
	bones := make([]domain.Bone, len(compiled.bones) - first, allocator)
	for b, i in compiled.bones[first:] {
		parent := b.parent - first
		bones[i] = {name = strings.clone(b.name, allocator), parent = parent < 0 ? -1 : parent, rest = {b.position, b.rotation, {1, 1, 1}}}
	}
	return {bones = bones, up_axis = .Z, unit_meters = 0.0254, unit_stated = true}, ""
}

// "Use the source's setup" for an AnimGraph2 source through the proportion
// trick: the source's .ag for the new model at graph_path, its .skel and
// every clip kept (referenced, none written), with the target's proportions
// layered over its output: a one-frame proportions clip (the .skel's rest
// with the target's bone offsets) as an additive .anim relative to the .skel.
// Returns how many clips the graph plays and the layer's .anim.
@(private)
smartport_reference_graph2 :: proc(f: ^Smartport_Files, graph: jsondoc.Value, assets, model_path, data_folder, graph_path: string, target: domain.Skeleton, written: ^[dynamic]string) -> (referenced: int, layer: string, error: string) {
	s := f.s
	skeleton_path, path_error := domain.animgraph2_skeleton_of(graph)
	if path_error != "" {
		return 0, "", path_error
	}
	skeleton, skeleton_error := ag2_graph_skeleton(f, graph, context.temp_allocator)
	if skeleton_error != "" {
		return 0, "", skeleton_error
	}
	// The .skel's units: its clips' takes are imported at its global scale.
	scale: f64 = 1
	if text, found := source_text(f, skeleton_path); found {
		if doc, e := kv3.parse_document(text); e == "" {
			if g, g_error := domain.animgraph2_global_scale(&doc.root); g_error == "" && g > 0 {
				scale = g
			}
		}
	}
	_, proportions := proportions_poses(target, skeleton, context.temp_allocator)
	file_skeleton, clip := file_units(skeleton, proportions, f32(scale))
	dmx_path := fmt.aprintf("%s/animgraph2/proportions.dmx", data_folder)
	anim_path := fmt.aprintf("%s/animgraph2/proportions.anim", data_folder)
	data := dmx.write_animation(file_skeleton, clip, PROPORTIONS_CLIP, allocator = context.temp_allocator)
	if !write_bytes(s, join({assets, dmx_path}, context.temp_allocator), data) {
		return 0, "", fmt.aprintf("cannot write %s", dmx_path)
	}
	append(written, dmx_path)
	if e := ag2_put_text(s, written, assets, anim_path, kv3.write_document(domain.animgraph2_proportions_clip(dmx_path, skeleton_path, 1))); e != "" {
		return 0, "", e
	}
	out, graph_error := domain.smartport_proportions_graph2(graph, model_path, anim_path)
	if graph_error != "" {
		return 0, "", graph_error
	}
	if e := ag2_put_text(s, written, assets, graph_path, jsondoc.to_string(out)); e != "" {
		return 0, "", e
	}
	return len(domain.animgraph2_animations(graph, context.temp_allocator, variations = false)), anim_path, ""
}

// The source's sequences decoded and reduced for the duplicate check, a
// sequence per thread, kept in keep's allocator.
@(private)
smartport_sequence_dups :: proc(s: Services, m: ^resource.Model, skeleton: ^domain.Skeleton, keep: ^Smartport_Keep) -> []domain.Dup_Clip {
	names := make([]string, len(m.bones), keep.allocator)
	for b, i in m.bones {
		names[i] = b.name
	}
	Job :: struct {
		m:        ^resource.Model,
		names:    []string,
		skeleton: ^domain.Skeleton,
		keep:     ^Smartport_Keep,
		out:      []domain.Dup_Clip,
	}
	job := Job{m, names, skeleton, keep, make([]domain.Dup_Clip, len(m.animations), keep.allocator)}
	smartport_parallel(s, len(m.animations), &job, proc(data: rawptr, i: int) {
		j := (^Job)(data)
		a := j.m.animations[i]
		ns := len(j.m.bones)
		frames := max(a.frames, 0)
		clip := model.Clip {
			name         = a.name,
			fps          = a.fps,
			frames       = frames,
			bone_count   = ns,
			translations = make([][3]f32, frames * ns),
			rotations    = make([]quaternion128, frames * ns),
		}
		frame := resource.frame_make(j.m.bones, len(j.m.flex))
		for f in 0 ..< frames {
			resource.frame_clear(&frame, j.m.bones)
			resource.decode_frame(a, f, &frame)
			copy(clip.translations[f * ns:], frame.positions[:ns])
			copy(clip.rotations[f * ns:], frame.rotations[:ns])
		}
		reduced := domain.dup_reduce({name = a.name, bones = j.names, clip = clip, additive = a.delta, skeleton = j.skeleton})
		sync.guard(&j.keep.lock)
		context.allocator = j.keep.allocator
		reduced.clip.translations = clone_slice(reduced.clip.translations)
		reduced.clip.rotations = clone_slice(reduced.clip.rotations)
		j.out[i] = reduced
	})
	return job.out
}

@(private = "file")
clone_slice :: proc(s: []$T) -> []T {
	out := make([]T, len(s))
	copy(out, s)
	return out
}

// The clips an AnimGraph2 graph plays (asset paths), decoded and reduced for
// the duplicate check, a clip per thread; a clip that does not decode takes
// no part (its hash stays 0 and its frames 0).
@(private)
ag2_dups :: proc(r: ^Ag2_Reader, animations: []string) -> []domain.Dup_Clip {
	Job :: struct {
		r:          ^Ag2_Reader,
		animations: []string,
		out:        []domain.Dup_Clip,
	}
	job := Job{r, animations, make([]domain.Dup_Clip, len(animations), r.keep.allocator)}
	smartport_parallel(r.files.s, len(animations), &job, proc(data: rawptr, i: int) {
		j := (^Job)(data)
		_, dup, e := stock_read_clip(j.r, j.animations[i], true)
		if e != "" {
			return
		}
		sync.guard(&j.r.keep.lock)
		context.allocator = j.r.keep.allocator
		dup.name = domain.animgraph2_animation_stem(j.animations[i])
		dup.origin = j.animations[i]
		dup.clip.translations = clone_slice(dup.clip.translations)
		dup.clip.rotations = clone_slice(dup.clip.rotations)
		j.out[i] = dup
	})
	return job.out
}

// Duplicates among dups (those that decoded), as Smart Port reports them,
// and for each clip the earlier one it duplicates, or -1.
@(private)
smartport_duplicates :: proc(dups: []domain.Dup_Clip, out: ^[dynamic]Smartport_Duplicate, hidden: []bool = nil) -> (of: []int) {
	index := make([dynamic]int, context.temp_allocator)
	set := make([dynamic]domain.Dup_Clip, context.temp_allocator)
	for d, i in dups {
		if d.clip.frames > 0 && (hidden == nil || !hidden[i]) {
			append(&index, i)
			append(&set, d)
		}
	}
	pairs := domain.find_duplicates(set[:], allocator = context.temp_allocator)
	of = make([]int, len(dups))
	for &o in of {
		o = -1
	}
	reduced := domain.duplicate_of(len(set), pairs, context.temp_allocator)
	for o, k in reduced {
		if o >= 0 {
			of[index[k]] = index[o]
		}
	}
	for p in pairs {
		append(out, Smartport_Duplicate{clip = dups[index[p.b]].name, of = dups[index[p.a]].name, kind = p.kind})
	}
	return
}

// Keep the first selected member of each duplicate group. Its original
// representative may have been excluded by a graph, folder or --only filter.
@(private)
first_selected_clip :: proc(seen: []bool, index, duplicate: int) -> bool {
	if seen == nil {
		return true
	}
	group := duplicate < 0 ? index : duplicate
	if seen[group] {
		return false
	}
	seen[group] = true
	return true
}

// Removes the AnimFile nodes named in names from a ModelDoc's AnimationList
// (at any depth); returns how many.
@(private)
smartport_drop_sequences :: proc(doc: ^kv3.Document, names: map[string]bool) -> int {
	list := domain.vmdl_list(doc, "AnimationList")
	if list == nil {
		return 0
	}
	count := 0
	visit :: proc(n: ^kv3.Node, names: map[string]bool, count: ^int) {
		children := kv3.member(n, "children")
		if children == nil || children.kind != .Array {
			return
		}
		kept := make([dynamic]kv3.Node, 0, len(children.items), children.items.allocator)
		for &c in children.items {
			if kv3.text_of(&c, "_class") == "AnimFile" && strings.to_lower(kv3.text_of(&c, "name"), context.temp_allocator) in names {
				count^ += 1
				continue
			}
			visit(&c, names, count)
			append(&kept, c)
		}
		children.items = kept
	}
	visit(list, names, &count)
	return count
}

// Smart Port's AnimGraph1 sequences through the proportion trick, once the
// new model is written without them: the source's animation list pulled in
// as prefabs, a reference and a proportions clip, the layer on each sequence
// (retarget convert --proportion-trick source's method). Adds what it wrote
// to written (asset paths).
@(private)
smartport_reference_sequences :: proc(s: Services, assets, model_file, source_vmdl, engine: string, written: ^[dynamic]string) -> (referenced: int, layer: string, error: string) {
	result, e := retarget_source_proportions(s, {target = model_file, source = source_vmdl, fresh = true}, engine)
	if e != "" {
		return 0, "", e
	}
	if result.unfit != "" {
		return 0, "", result.unfit
	}
	prefix := strings.concatenate({assets, "/"}, context.temp_allocator)
	for file in result.files {
		path, _ := strings.replace_all(file.path, `\`, "/", context.temp_allocator)
		if file.kind == .Model || !strings.has_prefix(path, prefix) {
			continue
		}
		asset := strings.clone(path[len(prefix):])
		append(written, asset)
		if file.kind == .Clip && file.note != "" && strings.has_suffix(asset, "proportions.dmx") {
			layer = asset
		}
	}
	return result.referenced, layer, ""
}
