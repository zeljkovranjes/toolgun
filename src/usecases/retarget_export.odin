// Writing for s&box without retargeting: a rig file with a mesh becomes a new
// model (VMDL, a model DMX, a DMX per clip, a .vmat per material and its
// textures), and clips are added to a model that exists, never overwriting
// what is in it, the way humanoid-retargeter writes them.
package usecases

import "base:runtime"
import "core:fmt"
import "core:mem/virtual"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:crypto"
import "core:time"

import "../domain"
import mat "../domain/material"
import "../formats/dmx"
import "../formats/model"
import "../formats/texture"
import "../formats/vmdl"

Output_File_Kind :: enum u8 {
	Model,
	Mesh,
	Clip,
	// An AnimGraph2 clip (.anim) naming a clip's DMX.
	Anim,
	Material,
	Texture,
	// An AnimGraph2 graph pointed at a replacement.
	Graph,
	Backup,
	// A ModelDoc prefab: another model's animation list, layered.
	Prefab,
}

// A file an export or append writes, or would write.
Output_File :: struct {
	path: string,
	kind: Output_File_Kind,
	// What it holds or where it comes from: a clip's or material's name, the
	// texture file it is copied or converted from.
	note: string,
}

Output_Clip :: struct {
	// The sequence name it gets, and the clip it is made from.
	name:     string,
	from:     string,
	frames:   int,
	fps:      f32,
	looping:  bool,
	// It had to take another name, as its own is taken.
	renamed:  bool,
	// It takes the place of the clip of its name.
	replaced: bool,
	// Footstep events written, and the bone its root motion is extracted
	// from ("" for none).
	footsteps: int,
	extracted: string,
	// The clip's DMX in bytes, and when its keys were reduced, what it would
	// be with a key on every frame (0 otherwise).
	bytes:      int,
	full_bytes: int,
}

Export_Result :: struct {
	vmdl:    string,
	files:   []Output_File,
	clips:   []Output_Clip,
	notes:   []string,
	// False for a plan (dry_run): what would be written.
	written: bool,
	// Clip and pose nodes of an AnimGraph2 graph pointed at a replacement.
	graph_references: int,
}

// A range kept or cut from a clip; clip "" for every clip.
Clip_Trim :: struct {
	clip:  string,
	range: domain.Frame_Range,
}

Export_Options :: struct {
	// The clips written, by name; every clip when empty, unless no_clips
	// asks for the model alone.
	clips:    []string,
	no_clips: bool,
	// Clips (by name written or taken) mirrored as well, beside variants.mirror.
	mirror_clips: []string,
	trims:   []Clip_Trim,
	// Plan only: what would be written, nothing is.
	dry_run: bool,
	// Mirrored and additive variants written beside every clip.
	variants: Clip_Variants,
	// The file may be a prop without bones (LODs and collision's).
	static_meshes: bool,
	// Keep the authored rig; preset is a built-in name or a JSON file.
	graph_preset: string,
	graph_slots, attachments, bodygroups, material_groups, material_overrides: []string,
	sway, fit_collision: bool,
	// Soft bones put into the skin as it is written.
	soft: Soft_Request,
}

// Makes vmdl_path, a model that must not exist yet, from source_path's
// skeleton, meshes, materials and clips. Beside it, in a folder of its name:
// the model DMX, animations/<clip>.dmx, materials/<material>.vmat and the
// textures (copied when s&box reads them as they are, else converted to TGA).
retarget_export :: proc(s: Services, source_path, vmdl_path: string, options: Export_Options, engine_path := "", allocator := context.allocator) -> (result: Export_Result, error: string) {
	context.allocator = allocator
	out := s.files.absolute_path(vmdl_path, allocator)
	if !strings.has_suffix(strings.to_lower(out, context.temp_allocator), ".vmdl") {
		return {}, fmt.aprintf("%s: the model to write must be a .vmdl", filepath.base(out))
	}
	if reason := retarget_write_problem(s, out, engine_path); reason != "" {
		return {}, reason
	}
	if s.files.kind(out) != .Missing {
		return {}, fmt.aprintf("%s exists; export never overwrites a file: choose a new name, or add clips to it with retarget append", out)
	}
	source, open_error := retarget_open(s, source_path, allocator, engine_path, static_meshes = options.static_meshes)
	if open_error != "" {
		return {}, open_error
	}
	if soft_asked(options.soft) {
		source = soft_session({source = source}, options.soft).source
	}
	if source.kind == .VMDL {
		return {}, fmt.aprintf("%s is an s&box model already: add its clips to another with retarget append", filepath.base(source.path))
	}
	if len(source.meshes) == 0 && len(source.clips) == 0 {
		return {}, fmt.aprintf("%s has neither a mesh nor a clip to make a model of", filepath.base(source.path))
	}

	layout := output_layout(out)
	stem := strings.to_lower(filepath.stem(out))
	folder := join({filepath.dir(out), stem})
	prefix := sbox_path({layout.prefix, stem})
	notes := make([dynamic]string)
	if len(source.meshes) == 0 {
		append(&notes, fmt.aprintf("%s has no mesh: the model has its skeleton and clips only", filepath.base(source.path)))
	}
	for n in source.notes {
		append(&notes, n)
	}
	files := make([dynamic]Output_File)
	result.vmdl = out

	skeleton := source.skeleton
	scaled := domain.skeleton_scaled(skeleton)
	if scaled {
		skeleton = domain.rigid_skeleton(skeleton)
	}
	// As retarget_open settled it; a file it leaves without one (DMX) is
	// sized by the same rule here, and the note says so.
	unit := source.skeleton.unit_meters
	if unit <= 0 {
		extent := domain.model_extent(source.skeleton, source.meshes)
		size := max(extent.x, extent.y, extent.z)
		unit = domain.body_unit(source.skeleton, size)
		append(&notes, fmt.aprintf("%s does not say its units: taken as %s, %.2f m across", filepath.base(source.path), domain.unit_name(unit, context.temp_allocator), size * unit))
	}

	// Clips: the ones asked for, under names ModelDoc takes and no two alike.
	picked := make([dynamic]int, context.temp_allocator)
	file_stem := filepath.stem(source.path)
	switch {
	case options.no_clips:
	case len(options.clips) == 0:
		for _, i in source.clips {
			append(&picked, i)
		}
	case:
		for want in options.clips {
			found := named_clip_index(source, want)
			if found < 0 {
				return {}, fmt.aprintf("%s has no clip named %s (it has %s)", filepath.base(source.path), want, clip_list(source.clips))
			}
			append(&picked, found)
		}
	}
	// A motion-only target still supplies a skeleton. Convert, mirror and
	// duo export it without its takes before appending the finished clips.
	taken := make([dynamic]string, context.temp_allocator)
	clips := make([dynamic]Output_Clip)
	entries := make([dynamic]vmdl.Anim_Entry)
	clip_files := make([dynamic]string, context.temp_allocator)
	for i in picked {
		info := source.clips[i]
		name, renamed := domain.unique_name(domain.sanitize_clip_name(domain.clip_name_for(info.name, file_stem, len(source.clips)), context.temp_allocator), taken[:])
		append(&taken, name)
		file_name := strings.concatenate({strings.to_lower(name, context.temp_allocator), ".dmx"})
		append(&clip_files, join({folder, "animations", file_name}))
		append(&clips, Output_Clip{name = name, from = info.name, frames = info.frames, fps = info.fps, renamed = renamed})
		append(&entries, vmdl.Anim_Entry{name = name, source = sbox_path({prefix, "animations", file_name})})
		append(&files, Output_File{path = clip_files[len(clip_files) - 1], kind = .Clip, note = name})
	}
	// Variants: mirrors with files of their own, deltas playing their clip's.
	variants := make([dynamic]Variant, context.temp_allocator)
	delta: Delta_Base
	picked_count := len(entries)
	mirror_of := make([]bool, picked_count, context.temp_allocator)
	for c, k in clips {
		mirror_of[k] = options.variants.mirror
		for name in options.mirror_clips {
			mirror_of[k] ||= strings.equal_fold(name, c.name) || strings.equal_fold(name, c.from)
		}
	}
	if want := options.variants; want.additive != .None || slice.contains(mirror_of, true) {
		froms := make([]string, picked_count, context.temp_allocator)
		frames := make([]int, picked_count, context.temp_allocator)
		for c, k in clips {
			froms[k], frames[k] = c.from, c.frames
		}
		if want.additive != .None {
			delta, error = delta_base(want, {}, entries[:], froms, frames, &taken)
			if error != "" {
				return {}, error
			}
		}
		for k in 0 ..< picked_count {
			mirror_source := ""
			for mirrored in ([2]bool{false, true}) {
				for is_delta in ([2]bool{false, true}) {
					if (mirrored && !mirror_of[k]) || (is_delta && want.additive == .None) || (!mirrored && !is_delta) {
						continue
					}
					suffix := is_delta ? (mirrored ? strings.concatenate({MIRROR_SUFFIX, DELTA_SUFFIX}, context.temp_allocator) : DELTA_SUFFIX) : MIRROR_SUFFIX
					name, _ := domain.unique_name(domain.sanitize_clip_name(strings.concatenate({clips[k].name, suffix}, context.temp_allocator), context.temp_allocator), taken[:])
					append(&taken, name)
					v := Variant{of = k, mirrored = mirrored, delta = is_delta, name = name, source = mirrored ? mirror_source : entries[k].source}
					if mirrored && !is_delta {
						file_name := strings.concatenate({strings.to_lower(name, context.temp_allocator), ".dmx"})
						v.dmx = join({folder, "animations", file_name})
						v.source = sbox_path({prefix, "animations", file_name})
						mirror_source = v.source
						append(&files, Output_File{path = v.dmx, kind = .Clip, note = name})
					}
					append(&variants, v)
					append(&clips, Output_Clip{name = name, from = clips[k].name, frames = clips[k].frames, fps = clips[k].fps})
				}
			}
		}
	}
	variant_entries := make([]vmdl.Anim_Entry, len(variants), context.temp_allocator)
	twins: []int
	plane: domain.Mirror_Plane
	if slice.contains(mirror_of, true) {
		rigid := source
		rigid.skeleton, rigid.standing = skeleton, {}
		twins, plane = mirror_setup(s, rigid)
	}
	for t in options.trims {
		if t.clip == "" {
			continue
		}
		known := false
		for c in clips {
			known ||= strings.equal_fold(c.name, t.clip) || strings.equal_fold(c.from, t.clip)
		}
		if !known {
			return {}, fmt.aprintf("--trim/--cut names %s, which is not among the clips written", t.clip)
		}
	}

	with_graph := options.graph_preset != ""
	if !with_graph && len(options.graph_slots) != 0 {
		return {}, "--slot needs a graph preset"
	}
	overrides, override_error := export_material_paths(s, source, options.material_overrides, out, layout.root, engine_path)
	if override_error != "" {
		return {}, override_error
	}
	materials := plan_materials(s, source, folder, prefix, options.static_meshes || with_graph || len(options.material_groups) > 0, overrides)
	parts, parts_error := export_parts(source, materials.bindings, options.attachments, options.bodygroups, options.material_groups)
	if parts_error != "" {
		return {}, parts_error
	}
	authored := source
	authored.skeleton = skeleton
	authored.skeleton.unit_meters = unit
	append(&notes, ..materials.notes)
	hull, sway, physics_error := export_physics(s, authored, options, stem, &notes)
	if physics_error != "" {
		return {}, physics_error
	}
	for m in materials.files {
		append(&files, m)
	}
	mesh_file := join({folder, strings.concatenate({stem, ".dmx"}, context.temp_allocator)})
	append(&files, Output_File{path = mesh_file, kind = .Mesh, note = fmt.aprintf("%d meshes, %d bones", len(source.meshes), len(skeleton.bones))})
	append(&files, Output_File{path = out, kind = .Model})
	graph: Export_Graph
	if with_graph {
		graph, error = plan_export_graph(s, authored, out, layout.prefix, options.graph_preset, clips[:picked_count], clip_files[:], &files)
		if error != "" {
			return {}, error
		}
	}
	for f in files {
		if s.files.kind(f.path) != .Missing {
			return {}, fmt.aprintf("%s exists; export never overwrites a file: choose a new model name", f.path)
		}
	}
	result.files = files[:]
	result.clips = clips[:]
	result.notes = notes[:]
	if options.dry_run && !with_graph {
		return
	}

	// A graph can only be resolved after measuring the clips. Hold just
	// their encoded bytes until all overrides and dependencies validate.
	Staged_Clip :: struct {
		path: string,
		data: []byte,
	}
	staged: [dynamic]Staged_Clip
	stage: virtual.Arena
	if with_graph && !options.dry_run {
		if virtual.arena_init_growing(&stage) != nil {
			return result, "out of memory"
		}
		staged.allocator = virtual.arena_allocator(&stage)
	}
	defer if with_graph && !options.dry_run {
		virtual.arena_destroy(&stage)
	}
	// Each clip's frames live in a scratch arena, emptied after it is written.
	scratch: virtual.Arena
	if virtual.arena_init_growing(&scratch) != nil {
		return result, "out of memory"
	}
	defer virtual.arena_destroy(&scratch)
	for i, k in picked {
		context.temp_allocator = virtual.arena_allocator(&scratch)
		defer free_all(context.temp_allocator)
		clip, clip_error := retarget_load_clip(s, source, i, context.temp_allocator)
		if clip_error != "" {
			return result, fmt.aprintf("%s: %s", source.clips[i].name, clip_error)
		}
		trimmed, trim_error := apply_trims(clip, clips[k], options.trims)
		if trim_error != "" {
			return result, trim_error
		}
		if scaled {
			trimmed = domain.rigid_clip(source.skeleton, trimmed, context.temp_allocator)
		}
		clips[k].frames, clips[k].fps = trimmed.frames, trimmed.fps
		clips[k].looping = domain.clip_loops(skeleton, trimmed)
		entries[k].looping = clips[k].looping
		if with_graph {
			export_graph_motion(&graph, k, trimmed, &entries[k])
			clips[k].extracted = entries[k].extract_motion.bone
			if options.dry_run {
				continue
			}
		}
		encoded := with_graph ? staged.allocator : context.temp_allocator
		bytes := dmx.write_animation(skeleton, trimmed, clips[k].name, allocator = encoded)
		if with_graph {
			append(&staged, Staged_Clip{path = clip_files[k], data = bytes})
		} else if !write_bytes(s, clip_files[k], bytes) {
			return result, fmt.aprintf("cannot write %s", clip_files[k])
		}
		mirror_entry: vmdl.Anim_Entry
		for v, at in variants {
			if v.of != k {
				continue
			}
			if v.mirrored && !v.delta {
				mirrored := domain.mirror_clip(skeleton, trimmed, twins, plane, context.temp_allocator)
				mirror_data := dmx.write_animation(skeleton, mirrored, v.name, allocator = encoded)
				if with_graph {
					append(&staged, Staged_Clip{path = v.dmx, data = mirror_data})
				} else if !write_bytes(s, v.dmx, mirror_data) {
					return result, fmt.aprintf("cannot write %s", v.dmx)
				}
				mirror_entry = entries[k]
				mirror_entry.name, mirror_entry.source = v.name, v.source
				variant_entries[at] = mirror_entry
			} else {
				variant_entries[at] = delta_entry(v.mirrored ? mirror_entry : entries[k], v.name, delta)
			}
			c := &clips[picked_count + at]
			c.frames, c.fps, c.looping = trimmed.frames, trimmed.fps, entries[k].looping
		}
	}
	mesh_path := sbox_path({prefix, filepath.base(mesh_file)})
	scale := domain.inch_scale(unit)
	if with_graph {
		graph_text, graph_notes, additives, graph_error := domain.build_preset_graph(graph.preset, graph.model_id, graph.model_path, graph.skel_id, graph.skel_path, graph.clips, options.graph_slots)
		if graph_error != "" {
			return result, graph_error
		}
		append(&notes, ..graph_notes)
		result.notes = notes[:]
		if options.dry_run {
			return
		}
		for file in staged {
			if !write_bytes(s, file.path, file.data) {
				return result, fmt.aprintf("cannot write %s", file.path)
			}
		}
		if problem := write_export_graph(s, graph, graph_text, mesh_path, scale, entries[:], additives, files[:]); problem != "" {
			return result, problem
		}
	}
	if write_error := write_materials(s, source, materials, &result.files, &result.notes); write_error != "" {
		return result, write_error
	}
	frames := domain.model_face_frames(source.meshes, source.expressions)
	meshes := export_part_meshes(domain.face_export_meshes(source.meshes, frames), parts)
	if !write_bytes(s, mesh_file, dmx.write_model(skeleton, meshes, materials.names, stem, allocator = context.temp_allocator, unassigned = materials.unassigned)) {
		return result, fmt.aprintf("cannot write %s", mesh_file)
	}
	root_bone := ""
	for b in skeleton.bones {
		if b.parent < 0 {
			root_bone = b.name
			break
		}
	}
	if delta.add_rest != "" {
		append(&entries, vmdl.Anim_Entry{name = delta.add_rest, bind_pose = true})
	}
	append(&entries, ..variant_entries)
	text := vmdl.write_model({
		mesh_file  = mesh_path,
		mesh_name  = stem,
		parts      = parts,
		graph      = graph.path,
		scale      = scale,
		remaps     = materials.remaps,
		animations = entries[:],
		root_bone  = root_bone,
		morph_frames = frames,
	})
	if options.fit_collision {
		text, error = vmdl.splice_physics(text, hull, {.Shapes})
		if error != "" {
			return result, error
		}
	}
	if !vmdl.sway_empty(sway) {
		text, error = vmdl.splice_sway(text, sway)
		if error != "" {
			return result, error
		}
	}
	if !write_bytes(s, out, transmute([]byte)text) {
		return result, fmt.aprintf("cannot write %s", out)
	}
	result.written = true
	return
}

// A clip of the file to add, under its own name or as_name, trimmed and cut
// in order.
Append_Clip :: struct {
	// Its name in the file; "" when the file holds one.
	clip:    string,
	as_name: string,
	trims:   []domain.Frame_Range,
	// Also written mirrored, as <name>_mirror.
	mirror:  bool,
	// Written mirrored in place of itself (a Unity clip's Mirror).
	mirrored: bool,
	// Placed as a Unity clip's root settings place it, after the mirror.
	root:     Maybe(Root_Placement),
}

// Where a clip's root goes (a Unity humanoid clip's Root Transform
// settings, domain.place_root): the body faces facing degrees
// counter-clockwise from the model's forward at the first frame, its hips
// over the origin, or turned by facing and left in place (original_turn,
// original_place); with free_turn its later turning is root motion (Bake
// Into Pose off).
Root_Placement :: struct {
	facing:         f32,
	original_turn:  bool,
	original_place: bool,
	free_turn:      bool,
}

// Clips of one file to add to a model.
Append_Request :: struct {
	file:      string,
	clips:     []Append_Clip,
	// The model's clip the one clip added takes the place of; "" to add them
	// beside the rest.
	replace:   string,
	// Plan only: what would be written, nothing is.
	dry_run:   bool,
	// Makes each clip on the model's skeleton (a retarget); without one, a
	// clip is carried there by bone name.
	maker:     Clip_Maker,
	// The clips are the maker's own (a walk), under as_name: file is the model
	// and need not hold any.
	made:      bool,
	// Whether the clips loop; else the model's contract says it where it names
	// them (NAME.anim.json), and then how they move.
	loop:      Maybe(bool),
	// Each clip takes the place of the model's own AnimFile of its name: that
	// plays the new frames, and its loop setting, its events and all else on it
	// stay. The frames are as many and as fast as before. swap_suffix is put
	// behind the name of the file they go to.
	swap:      bool,
	swap_suffix: string,
	// What made the clips, as their note says it: clips an earlier run of the
	// same made are replaced, never one of the user's. "" adds them always.
	note:      string,
	// The rig the maker mapped, for the standing pose, mirrors and events.
	target_rig: ^Retarget_Rig,
	// The model was made by this run (a convert's copy): no backup of it.
	no_backup: bool,
	// The model whose AnimGraph2 graph the clips get .anim files for, when
	// not this one (a convert's copy plays in its target's graph).
	graph_of:  string,
	// Step 2's options, for the footstep events written (detected on each
	// clip as written); the defaults when not given.
	contacts:  Maybe(domain.Foot_Contact_Options),
	// Leave a clip whose root travels with its motion in it: no ExtractMotion.
	no_motion_extraction: bool,
	// Mirrored and additive variants written beside every clip.
	variants:  Clip_Variants,
	// The clip DMX files' forward parity: the model's mesh files' (1 for
	// toolgun's s&box-space models), as files of one model that differ in it
	// compile a quarter turn apart; 0 for fbx2dmx's 2.
	forward_parity: i32,
}

// Makes clip index of source on model's skeleton, in model's space; finish,
// when set, makes what is written of clip k after its trims (the convert's
// loop, root motion and keys) and decides its looping and motion extraction.
Clip_Maker :: struct {
	data:   rawptr,
	make:   proc(data: rawptr, s: Services, source: Retarget_Source, index: int, model: Retarget_Source, allocator := context.allocator) -> (clip: domain.Clip, error: string),
	finish: proc(data: rawptr, k: int, clip: domain.Clip, model: Retarget_Source, allocator := context.allocator) -> Finished_Clip,
}

// A clip as a maker's finish leaves it: the frames to write, whether it
// loops, the motion ModelDoc extracts from it, and the frames each DMX
// channel keeps (dmx.write_animation's keys; nil for every frame).
Finished_Clip :: struct {
	clip:    domain.Clip,
	looping: bool,
	extract: vmdl.Extract_Motion,
	keys:    [][]i32,
	// When its feet come down, where the maker knows; nil finds it.
	steps:   []domain.Footstep_Event,
}

// What there is to say of clips that move only some of a model's bones, which
// go by their names, and the problem when they move none.
@(private)
clips_move :: proc(clips: model.Skeleton, file: string, onto: model.Skeleton, path: string) -> (note: string, problem: string) {
	shared := 0
	for b in clips.bones {
		shared += model.find_bone(onto, b.name) >= 0 ? 1 : 0
	}
	if shared == 0 {
		return "", fmt.aprintf("%s moves none of %s's bones: clips on another skeleton need retargeting (toolgun retarget convert)", filepath.base(file), filepath.base(path))
	}
	if shared < len(onto.bones) / 2 {
		return fmt.aprintf("the clips move %d of the model's %d bones; the rest hold their rest pose", shared, len(onto.bones)), ""
	}
	return
}

// Adds clips to vmdl_path, which must exist: a DMX each on the model's
// skeleton in a <model>_animations folder beside it and an AnimFile each in its
// AnimationList, spliced in so every other byte stays; for a model AnimGraph2
// drives, an .anim each on the graph's skeleton too. A taken name gets a
// numbered suffix. Nothing is overwritten unless request.replace names a
// clip: then that clip alone is swapped (its AnimFile, or the graph's nodes
// playing it); or request.note does, which says what its own earlier clips
// are. The model (and a graph changed) is first copied to
// <file>.<UTC time>.bak (backup_copy).
retarget_append :: proc(s: Services, vmdl_path: string, request: Append_Request, engine_path := "", allocator := context.allocator) -> (result: Export_Result, error: string) {
	context.allocator = allocator
	path := s.files.absolute_path(vmdl_path, allocator)
	if reason := retarget_write_problem(s, path, engine_path); reason != "" {
		return {}, reason
	}
	if len(request.clips) == 0 {
		return {}, "no clip to add"
	}
	if request.replace != "" && len(request.clips) != 1 {
		return {}, "a replacement takes one clip"
	}
	data, read := s.files.read_file(path, allocator)
	if !read {
		return {}, fmt.aprintf("cannot read %s", path)
	}
	text := string(data)
	// Only the skeleton and the AnimationList are needed: no texture decoded.
	target, open_error := retarget_open(s, path, allocator, engine_path, images = false)
	if open_error != "" {
		return {}, open_error
	}
	content := Content{s, target.roots}
	doc, doc_error := vmdl.read(text, {load_prefab, &content}, context.temp_allocator)
	if doc_error != "" {
		return {}, doc_error
	}
	own, own_error := vmdl.listed_animations(text, context.temp_allocator)
	if own_error != "" {
		return {}, own_error
	}

	// The clips' file, which must share bones with the model.
	source, source_error := retarget_open(s, request.file, allocator, engine_path, images = false)
	if source_error != "" {
		return {}, source_error
	}
	if len(source.clips) == 0 && !request.made {
		return {}, fmt.aprintf("%s holds no animation", filepath.base(source.path))
	}
	notes := make([dynamic]string)
	if request.maker.make == nil {
		note, problem := clips_move(source.skeleton, source.path, target.skeleton, path)
		if problem != "" {
			return {}, problem
		}
		if note != "" {
			append(&notes, note)
		}
	}
	// Of a model itself its caller knows them.
	for n in request.made ? nil : source.notes {
		append(&notes, n)
	}
	indices := make([]int, len(request.clips), context.temp_allocator)
	for want, k in request.clips {
		if request.made {
			indices[k] = k
			continue
		}
		indices[k], error = requested_clip(source, want.clip)
		if error != "" {
			return {}, error
		}
	}

	rules, rules_error := anim_rules_said(s, path)
	if rules_error != "" {
		append(&notes, fmt.aprintf("%s: whether the clips loop is not taken from it", rules_error))
	}
	// Names: the replaced clip's, or each clip's own made unique among the
	// model's and those added before it.
	Replacing :: enum {
		None,
		// An AnimFile the model lists itself.
		Own,
		// A clip its AnimGraph2 graph plays.
		Graph,
	}
	replacing := Replacing.None
	taken := make([dynamic]string, context.temp_allocator)
	for c in target.clips {
		append(&taken, c.name)
	}
	for n in own {
		append(&taken, n.name)
	}
	replaced_name := ""
	if request.replace != "" {
		for n in own {
			if n.class == "AnimFile" && strings.equal_fold(n.name, request.replace) {
				replacing, replaced_name = .Own, n.name
			} else if strings.equal_fold(n.name, request.replace) {
				return {}, fmt.aprintf("%s is a %s in %s, not a clip", n.name, n.class, filepath.base(path))
			}
		}
		if replacing == .None {
			for c, i in target.clips {
				if !strings.equal_fold(c.name, request.replace) {
					continue
				}
				if target.clip_sources[i].anim == "" {
					return {}, fmt.aprintf("%s comes from a prefab %s pulls in: replace swaps clips the model lists itself or its AnimGraph2 graph plays", c.name, filepath.base(path))
				}
				replacing = .Graph
			}
		}
		if replacing == .None {
			return {}, fmt.aprintf("%s has no clip named %s", filepath.base(path), request.replace)
		}
	}

	// Where they go: <model>_animations beside the model, under file names
	// no file has.
	layout := output_layout(path)
	folder_name := strings.concatenate({strings.to_lower(filepath.stem(path), context.temp_allocator), "_animations"})
	folder := join({filepath.dir(path), folder_name})
	graph_path, graph_skeleton := "", ""
	skel_scale: f32 = 1
	graphs: []Model_Graph
	if request.graph_of != "" {
		if graph_text, graph_read := s.files.read_file(request.graph_of, context.temp_allocator); graph_read {
			if graph_doc, graph_doc_error := vmdl.read(string(graph_text), {load_prefab, &content}, context.temp_allocator); graph_doc_error == "" {
				owner := Retarget_Source{path = request.graph_of, roots = target.roots}
				graphs = animation_graphs(s, &owner, graph_doc)
			}
		}
	}
	if len(graphs) == 0 {
		graphs = animation_graphs(s, &target, doc)
	}
	for candidate in graphs {
		graph := candidate.graph
		if graph.skeleton == "" {
			continue
		}
		if candidate.inherited && replacing == .Graph {
			return {}, fmt.aprintf("%s belongs to the original model. Add the clip under a new name instead of replacing %s.", filepath.base(candidate.path), request.replace)
		}
		graph_path, graph_skeleton = strings.clone(candidate.path), strings.clone(graph.skeleton)
		if skel_file := resolve(s, target.roots, graph.skeleton); skel_file != "" {
			if skel_data, skel_ok := s.files.read_file(skel_file, context.temp_allocator); skel_ok {
				if skel, skel_error := vmdl.read_skeleton(string(skel_data), context.temp_allocator); skel_error == "" && skel.scale > 0 {
					skel_scale = skel.scale
				}
			}
		}
		break
	}
	// How each clip is marked up: its footsteps and motion extraction.
	contact_options := request.contacts.? or_else domain.DEFAULT_FOOT_CONTACTS
	markup: Clip_Markup
	if rig := request.target_rig; rig != nil && same_bones(target.skeleton, rig.source.skeleton) {
		if rig.source.standing.bones != nil {
			target.standing = rig.source.standing
			if rig.source.kind != .VMDL {
				// A newly exported target has rigid DMX joints and the
				// VMDL import scale applied. Carry its reference along.
				target.standing = domain.rigid_skeleton(target.standing, context.temp_allocator)
				target.standing.unit_meters = target.skeleton.unit_meters
				for &bone in target.standing.bones {
					bone.rest.translation *= target.model_scale
				}
			}
		}
		markup = {skeleton = target.skeleton, standing = target.standing, mapping = rig.mapping, profile = retarget_profile(target, rig.mapping, context.temp_allocator), attachments = target.attachments}
	} else {
		markup = clip_markup_for(target, retarget_presets(s, context.temp_allocator), context.temp_allocator)
	}
	hips := clip_markup_hips(&markup)
	files := make([dynamic]Output_File)
	clips := make([]Output_Clip, len(request.clips))
	entries := make([]vmdl.Anim_Entry, len(request.clips))
	dmx_files := make([]string, len(request.clips), context.temp_allocator)
	anim_files := make([]string, len(request.clips), context.temp_allocator)
	// Each .anim's GUID, given by a .meta beside it, by which the graph
	// references it.
	anim_ids := make([]string, len(request.clips), context.temp_allocator)
	used_files := make([dynamic]string, context.temp_allocator)
	for want, k in request.clips {
		info := request.made ? Clip_Info{name = want.as_name} : source.clips[indices[k]]
		name, renamed := replaced_name, false
		// The file of the clip an earlier run made, if this one remakes it.
		before := ""
		if request.swap {
			for n in own {
				if n.class == "AnimFile" && strings.equal_fold(n.name, want.as_name) {
					name = n.name
				}
			}
			if name == "" {
				return {}, fmt.aprintf("%s lists no clip named %s itself: there is none to replace", filepath.base(path), want.as_name)
			}
			entries[k].swapped = true
		} else if replacing != .Own {
			wanted := want.as_name != "" ? want.as_name : domain.clip_name_for(info.name, filepath.stem(source.path), len(source.clips))
			wanted = domain.sanitize_clip_name(wanted, context.temp_allocator)
			others := make([dynamic]string, context.temp_allocator)
			for t in taken {
				ours := false
				for n in own {
					ours ||= request.note != "" && n.class == "AnimFile" && n.note == request.note && strings.equal_fold(n.name, t)
				}
				for c in clips[:k] {
					ours &&= !strings.equal_fold(c.name, t)
				}
				if !ours {
					append(&others, t)
				}
			}
			name, renamed = domain.unique_name(wanted, others[:])
			for n in own {
				if strings.equal_fold(n.name, name) {
					before, entries[k].remade = n.source, true
				}
			}
			append(&taken, name)
		}
		stem := ""
		if before != "" {
			// Its own file takes the new clip, unless something else plays it too.
			stem = strings.clone(filepath.stem(before))
			if !strings.equal_fold(before, sbox_path({layout.prefix, folder_name, strings.concatenate({stem, ".dmx"}, context.temp_allocator)})) || strings.count(text, before) != 1 {
				stem = ""
			} else {
				append(&used_files, stem)
			}
		}
		if stem == "" {
			stem = free_stem(s, folder, strings.concatenate({name, request.swap_suffix}, context.temp_allocator), &used_files)
		}
		dmx_files[k] = join({folder, strings.concatenate({stem, ".dmx"}, context.temp_allocator)})
		entries[k].name, entries[k].note = name, request.note
		entries[k].source = sbox_path({layout.prefix, folder_name, strings.concatenate({stem, ".dmx"}, context.temp_allocator)})
		clips[k] = {name = name, from = info.name, frames = info.frames, fps = info.fps, renamed = renamed, replaced = replacing != .None || entries[k].remade || entries[k].swapped}
		append(&files, Output_File{path = dmx_files[k], kind = .Clip, note = name})
		if graph_path != "" && !request.swap {
			anim_files[k] = join({folder, strings.concatenate({stem, ".anim"}, context.temp_allocator)})
			random: [16]byte
			crypto.rand_bytes(random[:])
			anim_ids[k] = vmdl.guid_text(random)
			append(&files, Output_File{path = anim_files[k], kind = .Anim, note = graph_skeleton})
			// The graph goes by the GUID it has: one that is there stays.
			if meta := strings.concatenate({anim_files[k], ".meta"}); s.files.kind(meta) == .Missing {
				append(&files, Output_File{path = meta, kind = .Anim, note = anim_ids[k]})
			}
		}
	}

	// Variants of each clip: its mirror, and deltas of it and of its mirror,
	// named as stock clips are (<clip>_delta) and renamed on collision.
	variants := make([dynamic]Variant, context.temp_allocator)
	all_clips := make([dynamic]Output_Clip)
	append(&all_clips, ..clips)
	delta: Delta_Base
	mirror_of := make([]bool, len(clips), context.temp_allocator)
	for want, k in request.clips {
		mirror_of[k] = request.variants.mirror || want.mirror
	}
	if want := request.variants; want.additive != .None || slice.contains(mirror_of, true) {
		froms := make([]string, len(clips), context.temp_allocator)
		frames := make([]int, len(clips), context.temp_allocator)
		for c, k in clips {
			froms[k], frames[k] = c.from, c.frames
		}
		if want.additive != .None {
			delta, error = delta_base(want, doc, entries, froms, frames, &taken)
			if error != "" {
				return {}, error
			}
		}
		for k in 0 ..< len(clips) {
			mirror_source := ""
			for mirrored in ([2]bool{false, true}) {
				for is_delta in ([2]bool{false, true}) {
					if (mirrored && !mirror_of[k]) || (is_delta && want.additive == .None) || (!mirrored && !is_delta) {
						continue
					}
					suffix := is_delta ? (mirrored ? strings.concatenate({MIRROR_SUFFIX, DELTA_SUFFIX}, context.temp_allocator) : DELTA_SUFFIX) : MIRROR_SUFFIX
					name, _ := domain.unique_name(domain.sanitize_clip_name(strings.concatenate({clips[k].name, suffix}, context.temp_allocator), context.temp_allocator), taken[:])
					append(&taken, name)
					v := Variant{of = k, mirrored = mirrored, delta = is_delta, name = name, source = mirrored ? mirror_source : entries[k].source}
					stem := free_stem(s, folder, name, &used_files)
					if mirrored && !is_delta {
						v.dmx = join({folder, strings.concatenate({stem, ".dmx"}, context.temp_allocator)})
						v.source = sbox_path({layout.prefix, folder_name, strings.concatenate({stem, ".dmx"}, context.temp_allocator)})
						mirror_source = v.source
						append(&files, Output_File{path = v.dmx, kind = .Clip, note = name})
					}
					if graph_path != "" {
						v.anim = join({folder, strings.concatenate({stem, ".anim"}, context.temp_allocator)})
						random: [16]byte
						crypto.rand_bytes(random[:])
						v.anim_id = vmdl.guid_text(random)
						append(&files, Output_File{path = v.anim, kind = .Anim, note = graph_skeleton})
						append(&files, Output_File{path = strings.concatenate({v.anim, ".meta"}), kind = .Anim, note = v.anim_id})
					}
					append(&variants, v)
					append(&all_clips, Output_Clip{name = name, from = clips[k].name, frames = clips[k].frames, fps = clips[k].fps})
				}
			}
		}
	}
	variant_entries := make([]vmdl.Anim_Entry, len(variants), context.temp_allocator)
	twins: []int
	plane: domain.Mirror_Plane
	mirrors_any := false
	for c in request.clips {
		mirrors_any ||= c.mirrored
	}
	if slice.contains(mirror_of, true) || mirrors_any {
		twins, plane = domain.mirror_twins(target.skeleton, markup.mapping, markup.profile, context.temp_allocator)
	}

	// A clip the AnimGraph2 graph plays: its nodes play the new .anim.
	graph_file, graph_text, graph_new: string
	if replacing == .Graph {
		if graph_path == "" {
			return {}, fmt.aprintf("%s's AnimGraph2 graph that plays %s was not found", filepath.base(path), request.replace)
		}
		if reason := protected(s, graph_path, engine_path); reason != "" {
			return {}, fmt.aprintf("%s plays %s, and %s", filepath.base(graph_path), request.replace, reason)
		}
		graph_data, _ := s.files.read_file(graph_path, allocator)
		anim_path := sbox_path({layout.prefix, folder_name, filepath.base(anim_files[0])})
		graph_new, result.graph_references = vmdl.repoint_graph(string(graph_data), request.replace, anim_path, anim_ids[0])
		if result.graph_references == 0 {
			return {}, fmt.aprintf("%s plays no clip named %s", filepath.base(graph_path), request.replace)
		}
		graph_file, graph_text = graph_path, string(graph_data)
	}
	stamp := backup_stamp()
	backup := ""
	if !request.no_backup {
		backup = backup_path(s, path, stamp)
		append(&files, Output_File{path = backup, kind = .Backup, note = filepath.base(path)})
	}
	graph_backup := ""
	if graph_file != "" {
		graph_backup = backup_path(s, graph_file, stamp)
		append(&files, Output_File{path = graph_backup, kind = .Backup, note = filepath.base(graph_file)})
		append(&files, Output_File{path = graph_file, kind = .Graph, note = fmt.aprintf("%d nodes play %s", result.graph_references, entries[0].name)})
	}
	if request.swap && graph_path != "" {
		append(&notes, fmt.aprintf("%s plays the clips by files of its own: there the drawn ones stay", filepath.base(graph_path)))
	}
	remade, swapped := 0, 0
	for e in entries {
		remade += int(e.remade)
		swapped += int(e.swapped)
	}
	note := fmt.aprintf("%d clips added", len(entries) + len(variants) - remade)
	switch {
	case replacing == .Own:
		note = fmt.aprintf("%s replaced", replaced_name)
	case swapped > 0:
		note = fmt.aprintf("%d clips replaced", swapped)
	case remade == len(entries):
		note = fmt.aprintf("%d clips made again", remade)
	case remade > 0:
		note = fmt.aprintf("%s, %d made again", note, remade)
	}
	append(&files, Output_File{path = path, kind = .Model, note = note})
	result.vmdl = path
	result.files = files[:]
	result.clips = all_clips[:]
	result.notes = notes[:]
	if request.dry_run {
		return
	}

	// Each clip carried onto the model's skeleton by bone name, in the model's
	// file units (its ScaleAndMirror scales it again) and frame, bones without
	// scale; its frames in a scratch arena emptied after it is written.
	scratch: virtual.Arena
	if virtual.arena_init_growing(&scratch) != nil {
		return result, "out of memory"
	}
	defer virtual.arena_destroy(&scratch)
	opened: Clip_Files
	defer clip_files_close(&opened)
	for want, k in request.clips {
		context.temp_allocator = virtual.arena_allocator(&scratch)
		defer free_all(context.temp_allocator)
		carried: model.Clip
		if request.maker.make != nil {
			made, make_error := request.maker.make(request.maker.data, s, source, indices[k], target, context.temp_allocator)
			if make_error != "" {
				return result, fmt.aprintf("%s: %s", clips[k].from, make_error)
			}
			carried = made
		} else {
			loaded, clip_error := retarget_load_clip(s, source, indices[k], context.temp_allocator, files = &opened)
			if clip_error != "" {
				return result, fmt.aprintf("%s: %s", clips[k].from, clip_error)
			}
			carried, _ = carry_clip(loaded, source.skeleton, target.skeleton)
		}
		for range in want.trims {
			trimmed, ok := domain.trim_clip(carried, range, context.temp_allocator)
			if !ok {
				return result, fmt.aprintf("frames %d-%d leave nothing of %s (%d frames)", range.first, range.last, clips[k].from, carried.frames)
			}
			carried = trimmed
		}
		if want.mirrored {
			carried = domain.mirror_clip(target.skeleton, carried, twins, plane, context.temp_allocator)
		}
		if root, placed := want.root.?; placed {
			carried = domain.place_root(target.skeleton, carried, markup.mapping, markup.profile, root.facing, root.original_turn, root.original_place, context.temp_allocator)
		}
		finished := Finished_Clip{clip = carried}
		if request.maker.finish != nil {
			finished = request.maker.finish(request.maker.data, k, carried, target, context.temp_allocator)
			carried = finished.clip
		} else {
			finished.looping = domain.clip_loops(target.skeleton, carried)
			if !request.no_motion_extraction && domain.clip_travels(target.skeleton, carried, hips, markup.profile) {
				finished.extract = {bone = target.skeleton.bones[hips].name, tx = true, ty = true}
			}
			if root, placed := want.root.?; placed && root.free_turn && hips >= 0 && !request.no_motion_extraction {
				finished.extract.bone = target.skeleton.bones[hips].name
				finished.extract.rz = true
			}
		}
		if want_loop, said := request.loop.?; said {
			finished.looping = want_loop
		} else if yes, in_contract := anim_rule_loops(rules, {clips[k].name}).?; in_contract {
			finished.looping = yes
		}
		clips[k].frames, clips[k].fps = carried.frames, carried.fps
		clips[k].looping, entries[k].looping = finished.looping, finished.looping
		entries[k].footsteps, entries[k].foot_phases = clip_events(&markup, carried, contact_options, known = finished.steps)
		clips[k].footsteps = len(entries[k].footsteps)
		entries[k].extract_motion = finished.extract
		clips[k].extracted = finished.extract.bone
		skeleton, clip := file_units(target.skeleton, carried, doc.scale)
		written := dmx.write_animation(skeleton, clip, entries[k].name, keys = finished.keys, options = {forward_parity = request.forward_parity}, allocator = context.temp_allocator)
		if !write_bytes(s, dmx_files[k], written) {
			return result, fmt.aprintf("cannot write %s", dmx_files[k])
		}
		clips[k].bytes = len(written)
		if finished.keys != nil {
			clips[k].full_bytes = len(dmx.write_animation(skeleton, clip, entries[k].name, options = {forward_parity = request.forward_parity}, allocator = context.temp_allocator))
		}
		if anim_files[k] != "" {
			if !write_bytes(s, anim_files[k], transmute([]byte)vmdl.write_clip_document({source = entries[k].source, skeleton = graph_skeleton, scale = doc.scale / skel_scale, entry = entries[k]}, context.temp_allocator)) {
				return result, fmt.aprintf("cannot write %s", anim_files[k])
			}
			meta := strings.concatenate({anim_files[k], ".meta"}, context.temp_allocator)
			if s.files.kind(meta) == .Missing && !write_bytes(s, meta, transmute([]byte)vmdl.write_resource_meta(anim_ids[k], context.temp_allocator)) {
				return result, fmt.aprintf("cannot write %s", meta)
			}
		}
		// Its variants: the mirror made and marked up as the clip is, the
		// deltas playing its file (or the mirror's) against the reference.
		mirror_entry: vmdl.Anim_Entry
		for v, i in variants {
			if v.of != k {
				continue
			}
			e: vmdl.Anim_Entry
			switch {
			case v.mirrored && !v.delta:
				mirrored := domain.mirror_clip(target.skeleton, carried, twins, plane, context.temp_allocator)
				e = entries[k]
				e.name, e.source = v.name, v.source
				e.footsteps, e.foot_phases = clip_events(&markup, mirrored, contact_options)
				mirror_skeleton, mirror_clip := file_units(target.skeleton, mirrored, doc.scale)
				if !write_bytes(s, v.dmx, dmx.write_animation(mirror_skeleton, mirror_clip, v.name, options = {forward_parity = request.forward_parity}, allocator = context.temp_allocator)) {
					return result, fmt.aprintf("cannot write %s", v.dmx)
				}
				mirror_entry = e
			case:
				e = delta_entry(v.mirrored ? mirror_entry : entries[k], v.name, delta)
			}
			variant_entries[i] = e
			c := &all_clips[len(clips) + i]
			c.frames, c.fps, c.looping, c.footsteps = carried.frames, carried.fps, e.looping, len(e.footsteps)
			c.extracted = e.extract_motion.bone
			if v.anim == "" {
				continue
			}
			document := v.delta ? variant_document(e, delta, graph_skeleton, doc.scale / skel_scale) : vmdl.Clip_Document{source = e.source, skeleton = graph_skeleton, scale = doc.scale / skel_scale, entry = e}
			meta := strings.concatenate({v.anim, ".meta"}, context.temp_allocator)
			if !write_bytes(s, v.anim, transmute([]byte)vmdl.write_clip_document(document, context.temp_allocator)) || !write_bytes(s, meta, transmute([]byte)vmdl.write_resource_meta(v.anim_id, context.temp_allocator)) {
				return result, fmt.aprintf("cannot write %s", v.anim)
			}
		}
	}
	// The clips as written lead the report, their variants after.
	copy(all_clips[:len(clips)], clips)

	// The model's text with the clips spliced in, every other byte as it was.
	root_bone := ""
	for b in target.skeleton.bones {
		if b.parent < 0 {
			root_bone = b.name
			break
		}
	}
	spliced_entries := make([dynamic]vmdl.Anim_Entry, context.temp_allocator)
	append(&spliced_entries, ..entries)
	if delta.add_rest != "" {
		append(&spliced_entries, vmdl.Anim_Entry{name = delta.add_rest, bind_pose = true})
	}
	append(&spliced_entries, ..variant_entries)
	spliced, splice_error := vmdl.splice_animations(text, spliced_entries[:], replacing == .Own ? replaced_name : "", root_bone)
	if splice_error != "" {
		return result, splice_error
	}
	if backup != "" && !backup_copy(s, path, backup) {
		return result, fmt.aprintf("cannot back %s up to %s; the model is unchanged", path, backup)
	}
	if graph_file != "" {
		if !backup_copy(s, graph_file, graph_backup) || !write_bytes(s, graph_file, transmute([]byte)graph_new) {
			return result, fmt.aprintf("cannot write %s; the model is unchanged", graph_file)
		}
	}
	if !write_bytes(s, path, transmute([]byte)spliced) {
		return result, fmt.aprintf("cannot write %s; its backup is %s", path, backup)
	}
	result.written = true
	return
}

// What toolgun's own reader finds in a written model: its skeleton, meshes and
// materials with their textures, and the clips it should have.
Output_Check :: struct {
	bones:     int,
	meshes:    int,
	triangles: int,
	materials: int,
	textured:  int,
	clips:     int,
	checked:   []Checked_Clip,
	notes:     []string,
}

Checked_Clip :: struct {
	name:   string,
	found:  bool,
	frames: int,
	fps:    f32,
	error:  string,
	// The footstep events and motion extraction it is marked up with: its
	// AnimFile's, or its .anim's for a clip only the AnimGraph2 graph plays.
	footsteps: []vmdl.Footstep,
	extracted: string,
	additive:  bool,
}

// images false reads the model without decoding its textures (an append, which
// writes none): then a material counts as textured when it names a texture.
retarget_check_output :: proc(s: Services, vmdl_path: string, expect: []string, engine_path := "", images := true, allocator := context.allocator) -> (check: Output_Check, error: string) {
	context.allocator = allocator
	source, open_error := retarget_open(s, vmdl_path, allocator, engine_path, images)
	if open_error != "" {
		return {}, open_error
	}
	check.bones = len(source.skeleton.bones)
	check.meshes = len(source.meshes)
	for m in source.meshes {
		check.triangles += len(m.indices) / 3
	}
	check.materials = len(source.materials)
	for m in source.materials {
		check.textured += m.texture >= 0 ? 1 : 0
	}
	check.clips = len(source.clips)
	check.notes = source.notes
	check.checked = make([]Checked_Clip, len(expect))
	for name, k in expect {
		c := &check.checked[k]
		c.name = name
		for info, i in source.clips {
			if !strings.equal_fold(info.name, name) {
				continue
			}
			c.found = true
			clip, clip_error := retarget_load_clip(s, source, i, context.temp_allocator)
			c.error = clip_error != "" ? strings.clone(clip_error) : ""
			c.frames, c.fps = clip.frames, clip.fps
			from := source.clip_sources[i]
			c.footsteps, c.extracted, c.additive = from.footsteps, from.extracted, from.additive
			if from.anim != "" {
				if text, read := s.files.read_file(from.anim, context.temp_allocator); read {
					if anim, _, anim_error := vmdl.read_clip(string(text), name); anim_error == "" {
						c.footsteps, c.extracted, c.additive = anim.footsteps, anim.extract_motion.bone, anim.additive
					}
				}
			}
			break
		}
	}
	return
}

// ---- materials and textures ---------------------------------------------------

@(private)
Planned_Texture :: struct {
	// The image the source's textures list holds, and the file it was found as.
	index:  int,
	file:   string,
	out:    string,
	// Copied byte for byte, or decoded (power of two for alpha) and written as TGA.
	copy:   bool,
	pot:    bool,
	// The alpha mask beside it ("" for none).
	alpha:  string,
}

@(private)
Planned_Materials :: struct {
	// Input slots in the DMX and their editable ModelDoc destinations.
	names:      []string,
	unassigned: []string,
	remaps:     []vmdl.Material_Remap,
	// All source materials, including alternates not on the base mesh.
	bindings:   []vmdl.Material_Remap,
	specs:      []vmdl.Material_Spec,
	vmats:      []string,
	textures:   []Planned_Texture,
	files:      []Output_File,
	// The maps besides the colour, made by the Material converter's rules.
	maps:       mat.Batch,
	session:    Material_Session,
	// The job making each map of a material, -1 for none.
	map_jobs:   [][mat.Slot]int,
	// Maps the materials name that are nowhere.
	notes:      []string,
}

// The model file's own materials with all their maps, one per material of
// source: nil where the file's reader has the whole of it. notes names the maps
// that are nowhere.
@(private = "file")
materials_with_maps :: proc(s: Services, source: Retarget_Source) -> (session: Material_Session, found: []^mat.Material, notes: []string) {
	found = make([]^mat.Material, len(source.materials), context.temp_allocator)
	#partial switch source.kind {
	case .FBX, .GLTF, .OBJ:
	case:
		return
	}
	if len(source.materials) == 0 {
		return
	}
	error: string
	session, error = material_scan(s, {source.path}, linked_only = true)
	if error != "" || len(session.models) == 0 {
		return
	}
	scanned := session.models[0]
	said := make([dynamic]string)
	for m, i in source.materials {
		at := -1
		for name, k in scanned.names {
			if m.id > 0 && k < len(scanned.ids) ? scanned.ids[k] == m.id : name == m.name {
				at = k
				break
			}
		}
		if at < 0 {
			continue
		}
		full := &session.materials[scanned.materials[at]]
		links: for link in full.missing_links {
			name := base_name(link)
			for note in source.notes {
				if strings.contains(note, name) {
					continue links
				}
			}
			note := fmt.aprintf("texture %s was not found", name)
			if !slice.contains(said[:], note) {
				append(&said, note)
			}
		}
		glows := mat.has(full.emissive) || full.format == .Gltf && full.emissive_color != {} && full.emissive_strength > 0
		if mat.has(full.normal) || mat.has(full.roughness) || mat.has(full.metalness) || mat.has(full.occlusion) || glows || full.spec_gloss {
			found[i] = full
		}
	}
	notes = said[:]
	return
}

// s&box takes red for blue in a JPEG of 16 pixels (one of 32 is right): a
// smaller one is written as another format.
@(private)
JPEG_SMALLEST :: 32

// names_only leaves the maps besides the colour out, for one who writes no material.
@(private)
plan_materials :: proc(s: Services, source: Retarget_Source, folder, prefix: string, keep_colors := false, overrides: []string = nil, names_only := false) -> (p: Planned_Materials) {
	n := len(source.materials)
	bindings := make([]vmdl.Material_Remap, n, context.temp_allocator)
	p.specs = make([]vmdl.Material_Spec, n)
	p.vmats = make([]string, n)
	textures := make([dynamic]Planned_Texture)
	files := make([dynamic]Output_File)
	taken := make([dynamic]string, context.temp_allocator)
	texture_names := make([dynamic]string, context.temp_allocator)
	p.maps = mat.batch_make()
	full := make([]^mat.Material, n, context.temp_allocator)
	p.map_jobs = make([][mat.Slot]int, n)
	for &jobs in p.map_jobs {
		for &job in jobs {
			job = -1
		}
	}
	if !names_only {
		p.session, full, p.notes = materials_with_maps(s, source)
	}
	for m, i in source.materials {
		bindings[i].from = m.name
		if len(overrides) > 0 && overrides[i] != "" {
			bindings[i].to = overrides[i]
			continue
		}
		textured := m.texture >= 0 && m.texture < len(source.images) && len(source.images[m.texture].pixels) > 0
		if !textured && !keep_colors && full[i] == nil && m.alpha != .Blend && domain.material_blank(m.base_color.rgb) {
			continue
		}
		safe, _ := domain.unique_name(strings.to_lower(domain.sanitize_clip_name(m.name != "" ? m.name : "material", context.temp_allocator)), taken[:])
		append(&taken, safe)
		vmat_name := strings.concatenate({safe, ".vmat"})
		p.vmats[i] = join({folder, "materials", vmat_name})
		bindings[i].to = sbox_path({prefix, "materials", vmat_name})
		alpha := m.alpha == .Mask || m.alpha == .Blend
		spec := vmdl.Material_Spec {
			tint         = 1,
			alpha_test   = m.alpha == .Mask,
			cutoff       = m.alpha_cutoff,
			translucent  = m.alpha == .Blend,
			opacity      = m.base_color.a,
			double_sided = m.double_sided,
			note         = fmt.aprintf("Written by toolgun from %s's material %s.", filepath.base(source.path), m.name),
		}
		if keep_colors || !textured {
			spec.tint = m.base_color.xyz
			spec.metal_rough = m.metal_rough
		}
		if full[i] != nil {
			plan_maps(s, &p, i, m, full[i]^, folder, prefix, &spec, &files)
		}
		if textured && spec.color == "" {
			// One file per image and treatment, shared by the materials using
			// it, also where two of the file's textures name the same picture.
			file := ""
			if i < len(source.material_reports) {
				file = source.material_reports[i].color.file
			}
			shared := -1
			for t, k in textures {
				if (t.index == m.texture || file != "" && t.file == file) && t.pot == alpha {
					shared = k
				}
			}
			if shared < 0 {
				written := file != "" ? filepath.stem(file) : (source.images[m.texture].name != "" ? filepath.stem(base_name(source.images[m.texture].name)) : strings.concatenate({safe, "_color"}))
				stem, _ := domain.unique_name(strings.to_lower(domain.sanitize_clip_name(written, context.temp_allocator)), texture_names[:])
				append(&texture_names, stem)
				t := Planned_Texture {
					index = m.texture,
					file  = file,
					pot   = alpha,
				}
				extension := strings.to_lower(filepath.ext(file), context.temp_allocator)
				// An image the model file embeds goes by what its bytes are.
				if file == "" && m.texture < len(source.textures) {
					data := source.textures[m.texture].data
					switch {
					case len(data) > 8 && string(data[1:4]) == "PNG":
						extension = ".png"
					case len(data) > 3 && data[0] == 0xff && data[1] == 0xd8:
						extension = ".jpg"
					}
				}
				image := source.images[m.texture]
				jpeg := extension == ".jpg" || extension == ".jpeg"
				t.copy = !alpha && (extension == ".png" || extension == ".tga" || jpeg && min(image.width, image.height) >= JPEG_SMALLEST)
				if extension == ".jpeg" {
					extension = ".jpg"
				}
				t.out = join({folder, "materials", strings.concatenate({stem, t.copy ? extension : ".tga"}, context.temp_allocator)})
				append(&files, Output_File{path = t.out, kind = .Texture, note = file != "" ? fmt.aprintf("%s %s", t.copy ? "copied from" : "converted from", file) : "converted from the model file"})
				if alpha {
					t.alpha = join({folder, "materials", strings.concatenate({stem, "_alpha.tga"}, context.temp_allocator)})
					append(&files, Output_File{path = t.alpha, kind = .Texture, note = "alpha mask"})
				}
				shared = len(textures)
				append(&textures, t)
			}
			t := textures[shared]
			spec.color = sbox_path({prefix, "materials", filepath.base(t.out)})
			if t.alpha != "" {
				spec.translucency = sbox_path({prefix, "materials", filepath.base(t.alpha)})
			}
		}
		p.specs[i] = spec
		append(&files, Output_File{path = p.vmats[i], kind = .Material, note = m.name})
	}
	p.bindings = bindings
	p.names, p.unassigned, p.remaps = domain.model_material_slots(source.meshes, bindings)
	p.textures = textures[:]
	p.files = files[:]
	return
}

// A material's maps besides its colour, into its folder's textures: what the
// Material converter makes of them. A specular-glossiness material's colour is
// made here too, as its metal parts have theirs in the specular map.
@(private = "file")
plan_maps :: proc(s: Services, p: ^Planned_Materials, index: int, own: model.Material, full: mat.Material, folder, prefix: string, spec: ^vmdl.Material_Spec, files: ^[dynamic]Output_File) {
	m := full
	if !m.spec_gloss {
		m.color, m.opacity = {}, {}
	}
	size_of :: proc(data: rawptr, file: string) -> (int, int) {
		s := (^Services)(data)
		head, _, ok := s.files.read_from(file, 0, 65536, context.temp_allocator)
		if !ok {
			return 0, 0
		}
		w, h, _ := texture.image_size(head)
		return w, h
	}
	s := s
	before := len(p.maps.jobs)
	mat.add_material(&p.maps, m, {}, {target = .Complex}, join({folder, "materials"}, context.temp_allocator), "", size_of, &s)
	plan := p.maps.plans[len(p.maps.plans) - 1]
	p.map_jobs[index] = plan.jobs
	for j in p.maps.jobs[before:] {
		append(files, Output_File{path = j.file, kind = .Texture, note = fmt.aprintf("%s map", strings.to_lower(mat.SLOT_NAMES[j.slot], context.temp_allocator))})
	}
	asset :: proc(p: ^Planned_Materials, plan: mat.Plan, slot: mat.Slot, prefix: string) -> string {
		at := plan.jobs[slot]
		return at < 0 ? "" : sbox_path({prefix, "materials", "textures", filepath.base(p.maps.jobs[at].file)})
	}
	spec.normal = asset(p, plan, .Normal, prefix)
	spec.roughness = asset(p, plan, .Roughness, prefix)
	spec.metalness = asset(p, plan, .Metalness, prefix)
	spec.occlusion = asset(p, plan, .Occlusion, prefix)
	spec.glow = asset(p, plan, .Emissive, prefix)
	// An FBX file's shininess says little of its roughness: only glTF's
	// numbers count, and not those beside a map that is nowhere.
	if m.format == .Gltf {
		spec.metal_rough = own.metal_rough
		if m.spec_gloss || mat.has(m.roughness) {
			spec.metal_rough = [2]f32{m.metalness_factor, m.roughness_factor}
		}
	}
	if spec.glow != "" || m.format == .Gltf {
		spec.glow_tint, spec.glow_stops = mat.material_emission(m, spec.glow != "")
	}
	if m.spec_gloss {
		spec.color = asset(p, plan, .Color, prefix)
		spec.translucency = asset(p, plan, .Translucency, prefix)
		// The made textures have the factors in them.
		spec.tint = spec.color != "" ? 1 : m.color_factor.rgb
		spec.opacity = spec.translucency != "" ? 1 : m.color_factor.a
	}
}

// A map that cannot be read is left out, not the model: files loses what was
// to be written of it and notes says so.
@(private)
write_materials :: proc(s: Services, source: Retarget_Source, p: Planned_Materials, files: ^[]Output_File = nil, notes: ^[]string = nil) -> (error: string) {
	scratch: virtual.Arena
	if virtual.arena_init_growing(&scratch) != nil {
		return "out of memory"
	}
	defer virtual.arena_destroy(&scratch)
	if len(p.maps.jobs) > 0 {
		batch, session := p.maps, p.session
		material_run_jobs(s, &session, &batch, .Png, 0, false, nil)
		said := make([dynamic]string)
		if notes != nil {
			append(&said, ..notes^)
		}
		lost := make([]bool, len(batch.jobs), context.temp_allocator)
		for &j, k in batch.jobs {
			if j.result.error == "" {
				continue
			}
			if j.result.unreadable {
				lost[k] = true
				note := fmt.aprintf("%s: the %s map is left out", j.result.error, strings.to_lower(mat.SLOT_NAMES[j.slot], context.temp_allocator))
				append(&said, note)
			} else if error == "" {
				error = strings.clone(j.result.error)
			}
			delete(j.result.error, runtime.heap_allocator())
			j.result.error = ""
		}
		if error != "" {
			return
		}
		if notes != nil {
			notes^ = said[:]
		}
		if files != nil && slice.contains(lost, true) {
			kept := make([dynamic]Output_File, 0, len(files))
			file: for f in files^ {
				for j, k in batch.jobs {
					if lost[k] && j.file == f.path {
						continue file
					}
				}
				append(&kept, f)
			}
			files^ = kept[:]
		}
		for &spec, i in p.specs {
			for job, slot in p.map_jobs[i] {
				if job < 0 || !lost[job] {
					continue
				}
				#partial switch slot {
				case .Color:
					spec.color, spec.tint = "", batch.jobs[job].factor.rgb
				case .Translucency:
					spec.translucency = ""
				case .Normal:
					spec.normal = ""
				case .Roughness:
					spec.roughness, spec.metal_rough = "", nil
				case .Metalness:
					spec.metalness, spec.metal_rough = "", nil
				case .Occlusion:
					spec.occlusion = ""
				case .Emissive:
					spec.glow, spec.glow_tint = "", {}
				}
			}
		}
	}
	for t in p.textures {
		context.temp_allocator = virtual.arena_allocator(&scratch)
		defer free_all(context.temp_allocator)
		data: []byte
		if t.file != "" {
			data, _ = s.files.read_file(t.file, context.temp_allocator)
		} else if t.index < len(source.textures) {
			data = source.textures[t.index].data
		}
		if t.copy && len(data) > 0 {
			if !write_bytes(s, t.out, data) {
				return fmt.aprintf("cannot write %s", t.out)
			}
			continue
		}
		// Full size from the file when there is one; else the decoded image.
		img := source.images[t.index]
		if len(data) > 0 {
			if full, ok := texture.decode(data, img.name, max(int), context.temp_allocator); ok {
				if t.alpha != "" && !texture.has_alpha(full) && texture.has_alpha(img) {
					// The alpha came from a translucency map: keep the decoded one's.
					full = img
				}
				img = full
			}
		}
		if t.pot {
			img = texture.power_of_two(img, context.temp_allocator)
		}
		if !write_bytes(s, t.out, texture.encode_tga(img, context.temp_allocator)) {
			return fmt.aprintf("cannot write %s", t.out)
		}
		if t.alpha != "" && !write_bytes(s, t.alpha, texture.encode_alpha_tga(img, context.temp_allocator)) {
			return fmt.aprintf("cannot write %s", t.alpha)
		}
	}
	for spec, i in p.specs {
		if p.vmats[i] == "" {
			continue
		}
		if !write_bytes(s, p.vmats[i], transmute([]byte)vmdl.write_material(spec, context.temp_allocator)) {
			return fmt.aprintf("cannot write %s", p.vmats[i])
		}
	}
	return ""
}

// ---- clips ----------------------------------------------------------------------

// A clip on one skeleton carried onto another by bone name: the files' frames
// and sizes laid onto each other from the bones both rests share, then each
// shared bone moved from the model's rest by as much as the clip moves it.
// shared counts the bones both have.
@(private)
carry_clip :: proc(clip: model.Clip, from, onto: model.Skeleton) -> (out: model.Clip, shared: int) {
	for b in from.bones {
		if model.find_bone(onto, b.name) >= 0 {
			shared += 1
		}
	}
	if shared == 0 {
		return
	}
	align, found := frame_alignment(onto.bones, from, 1)
	if align == model.TRANSFORM_IDENTITY && from.unit_meters > 0 && onto.unit_meters > 0 {
		align.scale = from.unit_meters / onto.unit_meters
	}
	// Both files keep their roots about their own origin: the shift that best
	// lays one body on the other comes from their proportions, not from where
	// the clip moves.
	align.translation = 0
	own := from
	if found {
		own.up_axis, own.front = onto.up_axis, onto.front
	}
	own.bones = make([]model.Bone, len(from.bones), context.temp_allocator)
	moved := clip
	moved.translations = make([][3]f32, len(clip.translations), context.temp_allocator)
	copy(moved.translations, clip.translations)
	moved.rotations = make([]quaternion128, len(clip.rotations), context.temp_allocator)
	copy(moved.rotations, clip.rotations)
	for b, i in from.bones {
		own.bones[i] = b
		root := b.parent < 0
		if root {
			own.bones[i].rest.translation = model.transform_point(align, b.rest.translation)
			own.bones[i].rest.rotation = align.rotation * b.rest.rotation
		} else {
			own.bones[i].rest.translation *= align.scale
		}
		for f in 0 ..< clip.frames {
			o := f * clip.bone_count + i
			if root {
				moved.translations[o] = model.transform_point(align, clip.translations[o])
				moved.rotations[o] = align.rotation * clip.rotations[o]
			} else {
				moved.translations[o] *= align.scale
			}
		}
	}
	return fit_clip(moved, own, onto, {start = -1, end = -1, scale = 1}), shared
}

@(private)
apply_trims :: proc(clip: model.Clip, out: Output_Clip, trims: []Clip_Trim) -> (result: model.Clip, error: string) {
	result = clip
	for t in trims {
		if t.clip != "" && !strings.equal_fold(t.clip, out.name) && !strings.equal_fold(t.clip, out.from) {
			continue
		}
		trimmed, ok := domain.trim_clip(result, t.range, context.temp_allocator)
		if !ok {
			return {}, fmt.aprintf("frames %d-%d leave nothing of %s (%d frames)", t.range.first, t.range.last, out.name, result.frames)
		}
		result = trimmed
	}
	return
}

// A skeleton and clip in a model's space brought back into its files' units
// (dividing by the model's ScaleAndMirror scale), bones without scale.
@(private)
file_units :: proc(skeleton: model.Skeleton, clip: model.Clip, scale: f32) -> (model.Skeleton, model.Clip) {
	out_skeleton := skeleton
	out_clip := clip
	if domain.skeleton_scaled(skeleton) {
		out_clip = domain.rigid_clip(skeleton, clip, context.temp_allocator)
		out_skeleton = domain.rigid_skeleton(skeleton, context.temp_allocator)
	}
	if scale <= 0 || scale == 1 {
		return out_skeleton, out_clip
	}
	bones := make([]model.Bone, len(out_skeleton.bones), context.temp_allocator)
	for b, i in out_skeleton.bones {
		bones[i] = b
		bones[i].rest.translation /= scale
	}
	out_skeleton.bones = bones
	translations := make([][3]f32, len(out_clip.translations), context.temp_allocator)
	for t, i in out_clip.translations {
		translations[i] = t / scale
	}
	out_clip.translations = translations
	return out_skeleton, out_clip
}

// An exact take outranks an earlier take whose case or ModelDoc-safe
// spelling happens to match it. Only try aliases when no real name fits.
@(private)
named_clip_index :: proc(source: Retarget_Source, name: string) -> int {
	folded := -1
	for c, i in source.clips {
		if c.name == name {
			return i
		}
		if folded < 0 && strings.equal_fold(c.name, name) {
			folded = i
		}
	}
	if folded >= 0 {
		return folded
	}
	for c, i in source.clips {
		if strings.equal_fold(domain.sanitize_clip_name(c.name, context.temp_allocator), name) {
			return i
		}
	}
	if len(source.clips) == 1 {
		alias := domain.clip_name_for(source.clips[0].name, filepath.stem(source.path), 1)
		if strings.equal_fold(domain.sanitize_clip_name(alias, context.temp_allocator), name) {
			return 0
		}
	}
	return -1
}

@(private)
requested_clip :: proc(source: Retarget_Source, name: string) -> (index: int, error: string) {
	if name == "" {
		if len(source.clips) == 1 {
			return 0, ""
		}
		return -1, fmt.aprintf("%s holds %d clips; name one as FILE:CLIP (%s)", filepath.base(source.path), len(source.clips), clip_list(source.clips))
	}
	if i := named_clip_index(source, name); i >= 0 {
		return i, ""
	}
	return -1, fmt.aprintf("%s has no clip named %s (it has %s)", filepath.base(source.path), name, clip_list(source.clips))
}

@(private)
clip_list :: proc(clips: []Clip_Info) -> string {
	b := strings.builder_make(context.temp_allocator)
	for c, i in clips {
		if i == 8 {
			fmt.sbprintf(&b, ", … %d more", len(clips) - 8)
			break
		}
		if i > 0 {
			strings.write_string(&b, ", ")
		}
		strings.write_string(&b, c.name)
	}
	return strings.to_string(b)
}

// ---- where files go -------------------------------------------------------------

// Where a model's s&box paths start: the Assets folder holding it, else its
// own folder; prefix is the model's folder as an s&box path from there.
@(private)
Output_Layout :: struct {
	root:   string,
	prefix: string,
}

@(private)
output_layout :: proc(path: string) -> Output_Layout {
	folder := filepath.dir(path)
	at := folder
	for _ in 0 ..< 32 {
		if strings.equal_fold(filepath.base(at), "Assets") {
			relative := strings.trim_prefix(folder[len(at):], "/")
			relative, _ = strings.replace_all(relative, `\`, "/")
			return {root = strings.clone(at), prefix = strings.clone(strings.trim_prefix(relative, "/"))}
		}
		parent := filepath.dir(at)
		if parent == at {
			break
		}
		at = parent
	}
	return {root = strings.clone(folder), prefix = ""}
}

// Parts of an s&box path joined with /, empty parts left out.
@(private)
sbox_path :: proc(parts: []string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	for p in parts {
		if p == "" {
			continue
		}
		if strings.builder_len(b) > 0 {
			strings.write_byte(&b, '/')
		}
		strings.write_string(&b, strings.trim(p, "/"))
	}
	return strings.to_string(b)
}

// ModelDoc registers the Assets-relative path, not the absolute filename.
// A project copy at the stock path also shadows the original model's .meta.
retarget_write_problem :: proc(s: Services, path, engine_path: string) -> string {
	out := s.files.absolute_path(path, context.temp_allocator)
	if reason := protected(s, out, engine_path); reason != "" {
		return reason
	}
	if engine_path == "" {
		return ""
	}
	allocator := context.allocator
	context.allocator = context.temp_allocator
	layout := output_layout(out)
	if !strings.equal_fold(filepath.base(layout.root), "Assets") {
		return ""
	}
	asset := sbox_path({layout.prefix, filepath.base(out)})
	roots: [1 + len(ENGINE_ASSET_ADDONS)]string
	roots[0] = join({engine_path, "core"})
	for addon, i in ENGINE_ASSET_ADDONS {
		roots[i + 1] = join({engine_path, "addons", addon, "Assets"})
	}
	for ext in ([?]string{"", "_c", ".meta"}) {
		if resolve(s, roots[:], strings.concatenate({asset, ext})) != "" {
			context.allocator = allocator
			return fmt.aprintf("s&box already mounts %s. Choose New VMDL with a different folder or model name under your project's Assets, then Convert.", asset)
		}
	}
	return ""
}

// Why a path may not be written: it lies in an s&box install, whose content
// the engine owns.
@(private)
protected :: proc(s: Services, path, engine_path: string) -> string {
	if engine_path != "" {
		engine := s.files.absolute_path(engine_path, context.temp_allocator)
		root := strings.trim_right(engine, "/\\")
		if len(path) > len(root) && (path[len(root)] == '/' || path[len(root)] == '\\') && strings.equal_fold(path[:len(root)], root) {
			return fmt.aprintf("%s lies in the s&box install, which toolgun never changes: copy it into your project first", path)
		}
	}
	at := filepath.dir(path)
	for _ in 0 ..< 32 {
		if s.files.kind(join({at, "sbox-dev.exe"}, context.temp_allocator)) == .File || s.files.kind(join({at, "bin", "managed", "sbox-cli.dll"}, context.temp_allocator)) == .File {
			return fmt.aprintf("%s lies in the s&box install, which toolgun never changes: copy it into your project first", path)
		}
		parent := filepath.dir(at)
		if parent == at {
			break
		}
		at = parent
	}
	return ""
}

@(private)
backup_stamp :: proc() -> string {
	now := time.now()
	year, month, day := time.date(now)
	hour, minute, second := time.clock_from_time(now)
	return fmt.tprintf("%04d%02d%02d-%02d%02d%02d", year, int(month), day, hour, minute, second)
}

// A copy of a file beside it: <file>.<stamp>.bak, with a number when a second has
// several.
@(private = "file")
Backup :: struct {
	name, stamp: string,
	number:      int,
}

// The copies of a file, oldest first.
@(private = "file")
backups_of :: proc(s: Services, file: string) -> []Backup {
	copies := make([dynamic]Backup, context.temp_allocator)
	entries, _ := s.files.list_directory(filepath.dir(file), context.temp_allocator)
	before := strings.concatenate({filepath.base(file), "."}, context.temp_allocator)
	for e in entries {
		if e.kind != .File || !strings.has_prefix(e.name, before) || !strings.has_suffix(e.name, ".bak") || len(e.name) < len(before) + len(".bak") {
			continue
		}
		said := e.name[len(before):len(e.name) - len(".bak")]
		day, _, rest := strings.partition(said, "-")
		time, _, again := strings.partition(rest, "-")
		_, dated := strconv.parse_int(day, 10)
		_, timed := strconv.parse_int(time, 10)
		number, counted := strconv.parse_int(again, 10)
		if len(day) == 8 && len(time) == 6 && dated && timed && (again == "" || counted) {
			append(&copies, Backup{e.name, said[:len(day) + 1 + len(time)], number})
		}
	}
	slice.sort_by(copies[:], proc(a, b: Backup) -> bool {
		return a.stamp != b.stamp ? a.stamp < b.stamp : a.number < b.number
	})
	return copies[:]
}

// Where the next copy of a file goes, after those there are.
@(private)
backup_path :: proc(s: Services, file, stamp: string) -> string {
	number := 0
	for c in backups_of(s, file) {
		if c.stamp == stamp {
			number = max(c.number + 1, 2)
		}
	}
	if number > 0 {
		return fmt.aprintf("%s.%s-%d.bak", file, stamp, number)
	}
	return fmt.aprintf("%s.%s.bak", file, stamp)
}

// Copies of a file that stay beside it: the first, which has it as it was
// before any tool, and the newest.
BACKUPS_LAST :: 3

// Makes the copy backup_path named, and takes away what is neither the first
// nor one of the newest.
@(private)
backup_copy :: proc(s: Services, file, backup: string) -> bool {
	if !s.files.copy_file(file, backup) {
		return false
	}
	copies := backups_of(s, file)
	for i in 1 ..< len(copies) - BACKUPS_LAST {
		_ = s.files.remove_all(join({filepath.dir(file), copies[i].name}, context.temp_allocator))
	}
	return true
}

@(private)
write_bytes :: proc(s: Services, path: string, data: []byte) -> bool {
	return s.files.make_directory(filepath.dir(path)) && s.files.write_file(path, data)
}
