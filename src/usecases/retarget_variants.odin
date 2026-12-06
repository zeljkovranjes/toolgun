// What is written beside or instead of a clip: its mirror (<clip>_mirror),
// additive variants (<clip>_delta, a delta against a reference pose, as
// stock _delta clips are), and the Source engine proportion trick (a model
// referencing another model's animations and playing them with its own
// proportions through a reference/proportions delta layer).
package usecases

import "core:fmt"
import "core:math/linalg"
import "core:path/filepath"
import "core:strconv"
import "core:strings"

import "../domain"
import "../formats/dmx"
import "../formats/model"
import "../formats/vmdl"

// What an additive variant subtracts.
Additive_Reference :: enum u8 {
	None,
	// The clip's own first frame.
	First_Frame,
	// The model's rest pose (a bind pose sequence, added when it has none).
	Rest,
	// Frame reference_frame of the sequence reference_clip.
	Clip_Frame,
}

// Extra clips written for every clip: an additive variant <clip>_delta, and
// a mirror <clip>_mirror (with its own delta when additive is set).
Clip_Variants :: struct {
	additive:        Additive_Reference,
	reference_clip:  string,
	reference_frame: int,
	mirror:          bool,
}

MIRROR_SUFFIX :: "_mirror"
DELTA_SUFFIX :: "_delta"

// The CLI's --additive value: first, rest, or CLIP:FRAME.
parse_additive :: proc(text: string, variants: ^Clip_Variants) -> (error: string) {
	switch strings.to_lower(strings.trim_space(text), context.temp_allocator) {
	case "", "first":
		variants.additive = .First_Frame
		return ""
	case "rest":
		variants.additive = .Rest
		return ""
	}
	colon := strings.last_index_byte(text, ':')
	if colon <= 0 {
		return fmt.aprintf("--additive takes first, rest or CLIP:FRAME, not %s", text)
	}
	frame, ok := strconv.parse_int(text[colon + 1:])
	if !ok || frame < 0 {
		return fmt.aprintf("--additive %s: the frame must be a number from 0", text)
	}
	variants.additive, variants.reference_clip, variants.reference_frame = .Clip_Frame, strings.clone(text[:colon]), frame
	return ""
}

// One extra clip written for clip of: its mirror, or a delta of it or of its
// mirror.
@(private)
Variant :: struct {
	of:       int,
	mirrored: bool,
	delta:    bool,
	name:     string,
	// The mirror's own DMX and AnimGraph2 .anim; a delta plays its clip's
	// DMX and has an .anim of its own.
	dmx:      string,
	source:   string,
	anim:     string,
	anim_id:  string,
}

// What a delta subtracts, resolved on the model.
@(private)
Delta_Base :: struct {
	// The sequence and frame (AnimSubtract); "" for the clip's own frame 0.
	sequence:    string,
	frame:       int,
	// A rest-pose sequence (AnimBindPose) of that name to add first.
	add_rest:    string,
	// The .anim's additive mode and base.
	additive:    string,
	base_source: string,
	base_take:   int,
}

// The reference a delta subtracts, among the model's sequences (doc), its
// rest poses and the clips added (names, their DMX sources and frames).
@(private)
delta_base :: proc(variants: Clip_Variants, doc: vmdl.Model, added: []vmdl.Anim_Entry, added_from: []string, added_frames: []int, taken: ^[dynamic]string) -> (base: Delta_Base, error: string) {
	switch variants.additive {
	case .None:
	case .First_Frame:
		base.additive = "RelativeToFrame"
	case .Rest:
		base.additive = "RelativeToSkeleton"
		if len(doc.poses) > 0 {
			base.sequence = doc.poses[0]
		} else {
			name, _ := domain.unique_name("bindPose", taken[:])
			append(taken, name)
			base.sequence, base.add_rest = name, name
		}
	case .Clip_Frame:
		want := variants.reference_clip
		base.frame = variants.reference_frame
		for e, k in added {
			if strings.equal_fold(e.name, want) || strings.equal_fold(added_from[k], want) {
				if added_frames[k] > 0 && base.frame >= added_frames[k] {
					return {}, fmt.aprintf("--additive %s:%d: %s has %d frames", want, base.frame, e.name, added_frames[k])
				}
				base.sequence, base.additive, base.base_source = e.name, "RelativeToClip", e.source
				return
			}
		}
		for a in doc.animations {
			if strings.equal_fold(a.name, want) {
				if a.start >= 0 && a.end >= a.start && base.frame > a.end - a.start {
					return {}, fmt.aprintf("--additive %s:%d: %s has %d frames", want, base.frame, a.name, a.end - a.start + 1)
				}
				base.sequence, base.additive, base.base_source, base.base_take = a.name, "RelativeToClip", a.source, a.take
				// The .anim's base frame counts from the take's start.
				base.frame += max(a.start, 0)
				return
			}
		}
		for p in doc.poses {
			if strings.equal_fold(p, want) {
				base.sequence, base.additive, base.frame = p, "RelativeToSkeleton", 0
				return
			}
		}
		return {}, fmt.aprintf("--additive %s: the model has no sequence %s to subtract (an AnimFile or bind pose of its own, its prefabs', or a clip added)", want, want)
	}
	return
}

// A delta of the clip (or mirror) entry of plays: its file named name with
// the reference subtracted (its own first frame when the base names no
// sequence), without events or motion extraction, as a layer has none.
@(private)
delta_entry :: proc(of: vmdl.Anim_Entry, name: string, base: Delta_Base) -> vmdl.Anim_Entry {
	e := of
	e.name = name
	e.subtract, e.subtract_frame = base.sequence, base.frame
	if base.sequence == "" {
		e.subtract, e.subtract_frame = of.name, 0
	}
	e.footsteps, e.foot_phases, e.extract_motion = nil, nil, {}
	return e
}

// A delta's AnimGraph2 .anim document.
@(private)
variant_document :: proc(entry: vmdl.Anim_Entry, base: Delta_Base, skeleton: string, scale: f32) -> vmdl.Clip_Document {
	d := vmdl.Clip_Document {
		source   = entry.source,
		skeleton = skeleton,
		scale    = scale,
		entry    = entry,
		additive = base.additive,
	}
	if base.additive == "RelativeToClip" {
		d.base_source, d.base_take, d.base_frame = base.base_source, base.base_take, base.frame
	}
	return d
}

// A stem for a clip's files in folder that no file and no stem used has.
@(private)
free_stem :: proc(s: Services, folder, name: string, used: ^[dynamic]string) -> string {
	free :: proc(s: Services, folder, stem: string, used: []string) -> bool {
		for u in used {
			if u == stem {
				return false
			}
		}
		file := join({folder, stem}, context.temp_allocator)
		for extension in ([?]string{".dmx", ".anim", ".anim.meta"}) {
			if s.files.kind(strings.concatenate({file, extension}, context.temp_allocator)) != .Missing {
				return false
			}
		}
		return true
	}
	stem := strings.to_lower(name)
	for n := 2; !free(s, folder, stem, used[:]); n += 1 {
		stem = fmt.aprintf("%s_%d", strings.to_lower(name, context.temp_allocator), n)
	}
	append(used, stem)
	return stem
}

// A model's mirror: each bone's twin and the middle plane, from its mapping
// (detected, or a preset's) and body profile.
mirror_setup :: proc(s: Services, source: Retarget_Source, allocator := context.allocator) -> (twins: []int, plane: domain.Mirror_Plane) {
	mapping, _ := retarget_detect(s, source.skeleton, retarget_presets(s, context.temp_allocator))
	profile := retarget_profile(source, mapping, context.temp_allocator)
	return domain.mirror_twins(source.skeleton, mapping, profile, allocator)
}

// ---- retarget mirror -------------------------------------------------------

// A clip of a file mirrored left for right into a model: a new one (to, a
// copy of the file when it is a VMDL, else an export of it without clips) or
// one that exists (append_to).
Mirror_Request :: struct {
	file:      string,
	clip:      string,
	as_name:   string,
	to:        string,
	append_to: string,
	dry_run:   bool,
}

@(private = "file")
Mirror_Maker :: struct {
	twins:     []int,
	plane:     domain.Mirror_Plane,
	for_bones: []model.Bone,
}

retarget_mirror :: proc(s: Services, request: Mirror_Request, engine_path := "", allocator := context.allocator) -> (result: Export_Result, error: string) {
	context.allocator = allocator
	if (request.to == "") == (request.append_to == "") {
		return {}, "mirror writes either a new VMDL (--to) or adds to one (--append)"
	}
	source, open_error := retarget_open(s, request.file, allocator, engine_path, images = false)
	if open_error != "" {
		return {}, open_error
	}
	index := -1
	for c, i in source.clips {
		if request.clip == "" && len(source.clips) == 1 || strings.equal_fold(c.name, request.clip) || strings.equal_fold(domain.sanitize_clip_name(c.name, context.temp_allocator), request.clip) {
			index = i
			break
		}
	}
	if index < 0 {
		return {}, fmt.aprintf("%s has no clip named %s (it has %s)", filepath.base(source.path), request.clip, clip_list(source.clips))
	}
	name := request.as_name
	if name == "" {
		name = strings.concatenate({domain.clip_name_for(source.clips[index].name, filepath.stem(source.path), len(source.clips)), MIRROR_SUFFIX})
	}
	model_path := request.append_to
	made := false
	if request.to != "" {
		out := s.files.absolute_path(request.to, allocator)
		if !strings.has_suffix(strings.to_lower(out, context.temp_allocator), ".vmdl") {
			return {}, fmt.aprintf("%s: the model to write must be a .vmdl", filepath.base(out))
		}
		if reason := protected(s, out, engine_path); reason != "" {
			return {}, reason
		}
		if s.files.kind(out) != .Missing {
			return {}, fmt.aprintf("%s exists; mirror never overwrites a file: choose a new name, or add to it with --append", out)
		}
		model_path, made = out, true
		if request.dry_run {
			planned := make([]Output_Clip, 1)
			planned[0] = {name = name, from = source.clips[index].name}
			return {vmdl = out, clips = planned}, ""
		}
		if source.kind == .VMDL {
			text, ok := s.files.read_file(source.path, context.temp_allocator)
			if !ok || !write_bytes(s, out, text) {
				return {}, fmt.aprintf("cannot copy %s to %s", source.path, out)
			}
		} else if _, export_error := retarget_export(s, source.path, out, {no_clips = true}, engine_path, allocator); export_error != "" {
			return {}, export_error
		}
	}
	maker := new(Mirror_Maker, context.temp_allocator)
	return retarget_append(s, model_path, {file = source.path, clips = {{clip = source.clips[index].name, as_name = name}}, dry_run = request.dry_run, maker = {data = maker, make = mirror_make}, no_backup = made, graph_of = made && source.kind == .VMDL ? source.path : ""}, engine_path, allocator)
}

// The clip carried onto the model by bone name, then mirrored on it.
@(private = "file")
mirror_make :: proc(data: rawptr, s: Services, source: Retarget_Source, index: int, target: Retarget_Source, allocator := context.allocator) -> (clip: domain.Clip, error: string) {
	maker := (^Mirror_Maker)(data)
	if raw_data(maker.for_bones) != raw_data(target.skeleton.bones) {
		maker.twins, maker.plane = mirror_setup(s, target, context.allocator)
		maker.for_bones = target.skeleton.bones
	}
	loaded, load_error := retarget_load_clip(s, source, index, context.temp_allocator)
	if load_error != "" {
		return {}, load_error
	}
	carried, shared := carry_clip(loaded, source.skeleton, target.skeleton)
	if shared == 0 {
		return {}, fmt.aprintf("%s moves none of the model's bones", source.clips[index].name)
	}
	return domain.mirror_clip(target.skeleton, carried, maker.twins, maker.plane, allocator), ""
}

// ---- the Source engine proportion trick --------------------------------------

// A model (target) playing another model's (source's) animations with its
// own proportions, the way a Source playermodel plays the stock animations:
// the source's animation list is pulled in as prefabs (its animation files
// referenced, none copied), a "reference" clip holds the source's rest, a
// "proportions" clip the source's rest with the target's bone offsets made a
// delta against it, and that delta is layered onto every sequence pulled in.
Source_Proportions_Request :: struct {
	target:  string,
	source:  string,
	// A new model (a copy of target); "" changes target, keeping every other
	// byte of it.
	to:      string,
	// target was just written by the caller (Smart Port's new model):
	// changed in place without a backup.
	fresh:   bool,
	dry_run: bool,
}

Source_Proportions_Result :: struct {
	vmdl:       string,
	files:      []Output_File,
	// Sequences of the source played through the proportions layer.
	referenced: int,
	// Bytes of everything written.
	bytes:      int,
	notes:      []string,
	written:    bool,
	// Why the target cannot play the source's animations through the layer
	// (bones, rest or units unlike); nothing is written then.
	unfit:      string,
}

REFERENCE_CLIP :: "reference"
PROPORTIONS_CLIP :: "proportions"

retarget_source_proportions :: proc(s: Services, request: Source_Proportions_Request, engine_path := "", allocator := context.allocator) -> (result: Source_Proportions_Result, error: string) {
	context.allocator = allocator
	target_path := s.files.absolute_path(request.target, allocator)
	path := target_path
	if request.to != "" {
		path = s.files.absolute_path(request.to, allocator)
		if s.files.kind(path) != .Missing {
			return {}, fmt.aprintf("%s exists; never overwritten: choose a new name, or change the target itself", path)
		}
	}
	if reason := protected(s, path, engine_path); reason != "" {
		return {}, reason
	}
	target, target_error := retarget_open(s, target_path, allocator, engine_path, images = false)
	if target_error != "" {
		return {}, target_error
	}
	source, source_error := retarget_open(s, request.source, allocator, engine_path, images = false)
	if source_error != "" {
		return {}, source_error
	}
	if target.kind != .VMDL || source.kind != .VMDL {
		return {}, "the Source proportion trick works between s&box models: a target VMDL and the VMDL whose animations it plays"
	}
	target_data, _ := s.files.read_file(target_path, allocator)
	source_data, _ := s.files.read_file(source.path, allocator)
	target_text, source_text := string(target_data), string(source_data)
	content := Content{s, source.roots}
	target_doc, target_doc_error := vmdl.read(target_text, {load_prefab, &Content{s, target.roots}}, context.temp_allocator)
	source_doc, source_doc_error := vmdl.read(source_text, {load_prefab, &content}, context.temp_allocator)
	if target_doc_error != "" || source_doc_error != "" {
		return {}, target_doc_error != "" ? target_doc_error : source_doc_error
	}
	if reason := proportions_fit(target, source, target_doc.scale, source_doc.scale); reason != "" {
		return {unfit = reason}, ""
	}
	notes := make([dynamic]string)
	if source_doc.animation_graph != "" {
		append(&notes, fmt.aprintf("%s plays through AnimGraph2 (%s), whose clips the layer does not reach: its legacy sequences are layered", filepath.base(source.path), filepath.base(source_doc.animation_graph)))
	}

	// Names: the source's sequences come in as they are; the two clips and
	// the source's names must not meet the target's own.
	taken := make([dynamic]string, context.temp_allocator)
	for c in target.clips {
		append(&taken, c.name)
	}
	own, _ := vmdl.listed_animations(target_text, context.temp_allocator)
	for n in own {
		append(&taken, n.name)
	}
	for a in source_doc.animations {
		for t in taken {
			if strings.equal_fold(t, a.name) {
				return {}, fmt.aprintf("%s and %s both have a sequence %s: the source's cannot come in", filepath.base(path), filepath.base(source.path), a.name)
			}
		}
	}
	for a in source_doc.animations {
		append(&taken, a.name)
	}
	reference_name, _ := domain.unique_name(REFERENCE_CLIP, taken[:])
	append(&taken, reference_name)
	proportions_name, _ := domain.unique_name(PROPORTIONS_CLIP, taken[:])

	// Files: <model>_proportions/ beside the model, holding the two clips and
	// the source's animation list as prefabs with the layer in.
	layout := output_layout(path)
	stem := strings.to_lower(filepath.stem(path))
	folder_name := strings.concatenate({stem, "_proportions"})
	folder := join({filepath.dir(path), folder_name})
	prefix := sbox_path({layout.prefix, folder_name})
	list, list_error := vmdl.animation_list_text(source_text)
	if list_error != "" || list == "" {
		return {}, list_error != "" ? list_error : fmt.aprintf("%s lists no animations", filepath.base(source.path))
	}
	Copy :: struct {
		from, to, text: string,
	}
	copies := make([dynamic]Copy, context.temp_allocator)
	renamed := make(map[string]string, 16, context.temp_allocator)
	pending := make([dynamic]string, context.temp_allocator)
	index_text := vmdl.write_prefab({list}, context.temp_allocator)
	first, _ := vmdl.prefab_files(index_text, context.temp_allocator)
	append(&pending, ..first)
	for len(pending) > 0 {
		from := pop(&pending)
		if _, seen := renamed[from]; seen {
			continue
		}
		file := resolve(s, source.roots, from)
		if file == "" {
			return {}, fmt.aprintf("prefab %s of %s was not found", from, filepath.base(source.path))
		}
		text, _ := s.files.read_file(file, context.temp_allocator)
		renamed[from] = sbox_path({prefix, filepath.base(from)})
		append(&copies, Copy{from = from, to = join({folder, filepath.base(from)}), text = string(text)})
		nested, _ := vmdl.prefab_files(string(text), context.temp_allocator)
		append(&pending, ..nested)
	}
	files := make([dynamic]Output_File)
	index_file := join({folder, strings.concatenate({stem, "_animations.vmdl_prefab"}, context.temp_allocator)})
	reference_file := join({folder, "reference.dmx"})
	proportions_file := join({folder, "proportions.dmx"})
	outputs := make([dynamic]string, context.temp_allocator)
	layered_index, index_count, index_error := vmdl.layer_animations(index_text, proportions_name, renamed, context.temp_allocator)
	if index_error != "" {
		return {}, index_error
	}
	result.referenced = index_count
	append(&outputs, layered_index)
	append(&files, Output_File{path = index_file, kind = .Prefab, note = fmt.aprintf("%s's animation list", filepath.base(source.path))})
	for &c in copies {
		layered, count, layer_error := vmdl.layer_animations(c.text, proportions_name, renamed, context.temp_allocator)
		if layer_error != "" {
			return {}, fmt.aprintf("%s: %s", c.from, layer_error)
		}
		result.referenced += count
		append(&outputs, layered)
		append(&files, Output_File{path = c.to, kind = .Prefab, note = c.from})
	}
	append(&files, Output_File{path = reference_file, kind = .Clip, note = reference_name})
	append(&files, Output_File{path = proportions_file, kind = .Clip, note = proportions_name})
	backup := ""
	if request.to == "" && !request.fresh {
		backup = backup_path(s, path, backup_stamp())
		append(&files, Output_File{path = backup, kind = .Backup, note = filepath.base(path)})
	}
	append(&files, Output_File{path = path, kind = .Model, note = fmt.aprintf("%d sequences of %s layered", result.referenced, filepath.base(source.path))})
	for f in files[:len(files) - 1] {
		if f.kind != .Backup && s.files.kind(f.path) != .Missing {
			return {}, fmt.aprintf("%s exists; never overwritten", f.path)
		}
	}

	// The model: the prefab, the reference and the proportions delta spliced
	// into its own AnimationList, and the source's legacy graph when it has none.
	entries := [3]vmdl.Anim_Entry {
		{prefab = sbox_path({prefix, filepath.base(index_file)})},
		{name = reference_name, source = sbox_path({prefix, "reference.dmx"})},
		{name = proportions_name, source = sbox_path({prefix, "proportions.dmx"}), subtract = reference_name, delta = true},
	}
	root_bone := ""
	for b in target.skeleton.bones {
		if b.parent < 0 {
			root_bone = b.name
			break
		}
	}
	spliced, splice_error := vmdl.splice_animations(target_text, entries[:], "", root_bone, context.temp_allocator)
	if splice_error != "" {
		return {}, splice_error
	}
	if target_doc.anim_graph == "" && target_doc.animation_graph == "" && source_doc.anim_graph != "" {
		with_graph, graph_error := vmdl.set_root_string(spliced, "anim_graph_name", source_doc.anim_graph, context.temp_allocator)
		if graph_error == "" {
			spliced = with_graph
			append(&notes, fmt.aprintf("plays through %s's graph, %s", filepath.base(source.path), source_doc.anim_graph))
		}
	}
	result.vmdl = path
	result.files = files[:]
	result.notes = notes[:]
	if request.dry_run {
		return
	}

	reference, proportions := proportions_poses(target.skeleton, source.skeleton)
	ref_skeleton, ref_clip := file_units(source.skeleton, reference, source_doc.scale)
	_, prop_clip := file_units(source.skeleton, proportions, source_doc.scale)
	reference_bytes := dmx.write_animation(ref_skeleton, ref_clip, reference_name, allocator = context.temp_allocator)
	proportions_bytes := dmx.write_animation(ref_skeleton, prop_clip, proportions_name, allocator = context.temp_allocator)
	written := [?][]byte{reference_bytes, proportions_bytes}
	for data, k in written {
		file := k == 0 ? reference_file : proportions_file
		if !write_bytes(s, file, data) {
			return result, fmt.aprintf("cannot write %s", file)
		}
		result.bytes += len(data)
	}
	if !write_bytes(s, index_file, transmute([]byte)outputs[0]) {
		return result, fmt.aprintf("cannot write %s", index_file)
	}
	result.bytes += len(outputs[0])
	for c, k in copies {
		if !write_bytes(s, c.to, transmute([]byte)outputs[k + 1]) {
			return result, fmt.aprintf("cannot write %s", c.to)
		}
		result.bytes += len(outputs[k + 1])
	}
	if backup != "" {
		if !s.files.copy_file(path, backup) {
			return result, fmt.aprintf("cannot back %s up to %s; the model is unchanged", path, backup)
		}
	}
	if !write_bytes(s, path, transmute([]byte)spliced) {
		return result, fmt.aprintf("cannot write %s", path)
	}
	result.bytes += len(spliced)
	result.written = true
	return
}

// Why target cannot play source's animations through the proportions layer:
// they must share most bones by name, posed alike at rest (the delta carries
// offsets, not a turned skeleton), in the same units.
proportions_fit :: proc(target, source: Retarget_Source, target_scale, source_scale: f32) -> string {
	return proportions_fit_skeletons(target.skeleton, source.skeleton, filepath.base(target.path), filepath.base(source.path), target_scale, source_scale)
}

// proportions_fit on two skeletons, named for the reason.
proportions_fit_skeletons :: proc(target, source: domain.Skeleton, target_name, source_name: string, target_scale, source_scale: f32) -> string {
	shared, turned := 0, 0
	for b in source.bones {
		j := domain.find_bone(target, b.name)
		if j < 0 {
			continue
		}
		shared += 1
		q, r := b.rest.rotation, target.bones[j].rest.rotation
		dot := abs(real(q) * real(r) + imag(q) * imag(r) + jmag(q) * jmag(r) + kmag(q) * kmag(r))
		if 2 * linalg.acos(min(dot, 1)) * linalg.DEG_PER_RAD > 45 {
			turned += 1
		}
	}
	switch {
	case shared < len(source.bones) / 2:
		return fmt.aprintf("%s shares %d of %s's %d bones by name: it cannot play its animations as they are", target_name, shared, source_name, len(source.bones))
	case turned > shared / 4:
		return fmt.aprintf("%d of the %d bones %s shares with %s rest turned another way: their animations would twist it", turned, shared, target_name, source_name)
	case abs(target_scale - source_scale) > 0.01 * max(abs(source_scale), 1e-6):
		return fmt.aprintf("%s is scaled by %g and %s by %g: their animations would come in at the wrong size", target_name, target_scale, source_name, source_scale)
	}
	return ""
}

// One-frame clips on source's skeleton: its rest (the reference), and its
// rest with each bone it shares with target offset as target's is (the
// proportions): the target's offset where it points about the same way, the
// source's direction at the target's length where the rests differ.
proportions_poses :: proc(target, source: domain.Skeleton, allocator := context.allocator) -> (reference, proportions: domain.Clip) {
	n := len(source.bones)
	reference = {name = REFERENCE_CLIP, fps = 30, frames = 1, bone_count = n}
	reference.translations = make([][3]f32, n, allocator)
	reference.rotations = make([]quaternion128, n, allocator)
	reference.scales = make([][3]f32, n, allocator)
	proportions = reference
	proportions.name = PROPORTIONS_CLIP
	proportions.translations = make([][3]f32, n, allocator)
	for b, i in source.bones {
		reference.translations[i], reference.rotations[i], reference.scales[i] = b.rest.translation, b.rest.rotation, 1
		proportions.translations[i] = b.rest.translation
		j := domain.find_bone(target, b.name)
		if j < 0 || b.parent < 0 {
			continue
		}
		t, from := target.bones[j].rest.translation, b.rest.translation
		lt, lf := linalg.length(t), linalg.length(from)
		if lt < 1e-6 || lf < 1e-6 || linalg.dot(t, from) / (lt * lf) > 0.866 {
			proportions.translations[i] = t
		} else {
			proportions.translations[i] = from * (lt / lf)
		}
	}
	return
}
